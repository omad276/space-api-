-- =============================================================================
-- Test helpers (plain SQL, no pgTAP dependency). Installed into schema `tests`.
-- Each test file runs inside BEGIN ... ROLLBACK, so nothing persists.
-- =============================================================================
drop schema if exists tests cascade;
create schema tests;
grant usage on schema tests to anon, authenticated, service_role;

-- Impersonation -----------------------------------------------------------------
create function tests.as_user(p_user uuid) returns void
language plpgsql as $$
begin
  perform set_config('role', 'none', true);
  perform set_config('request.jwt.claims',
                     json_build_object('sub', p_user, 'role', 'authenticated')::text, true);
  perform set_config('request.headers', '{"x-forwarded-for": "203.0.113.7, 10.0.0.1"}', true);
  perform set_config('role', 'authenticated', true);
end $$;

create function tests.as_anon() returns void
language plpgsql as $$
begin
  perform set_config('role', 'none', true);
  perform set_config('request.jwt.claims', '{"role": "anon"}', true);
  perform set_config('role', 'anon', true);
end $$;

create function tests.as_service() returns void
language plpgsql as $$
begin
  perform set_config('role', 'none', true);
  perform set_config('request.jwt.claims', '{"role": "service_role"}', true);
  perform set_config('role', 'service_role', true);
end $$;

-- back to the migration owner (system context, no auth.uid())
create function tests.as_system() returns void
language plpgsql as $$
begin
  perform set_config('role', 'none', true);
  perform set_config('request.jwt.claims', '', true);
end $$;

-- Fixtures ----------------------------------------------------------------------
create function tests.create_user(p_email text) returns uuid
language plpgsql security definer set search_path = '' as $$
declare
  v_id uuid := gen_random_uuid();
begin
  insert into auth.users (id, email, raw_user_meta_data)
  values (v_id, p_email, jsonb_build_object('display_name', split_part(p_email, '@', 1)));
  return v_id;
end $$;

create function tests.make_admin(p_user uuid) returns void
language sql security definer set search_path = '' as $$
  insert into identity.platform_roles (user_id, role) values (p_user, 'admin')
$$;

-- Assertions --------------------------------------------------------------------
-- Every passing assertion prints "ok - ..." and bumps the tests.passed counter,
-- which tests.finish() reports (used where NOTICEs are not visible, e.g. when a
-- file is executed through the Supabase SQL API instead of psql).
create function tests._pass(p_msg text) returns void
language plpgsql as $$
begin
  perform set_config('tests.passed', (coalesce(nullif(current_setting('tests.passed', true), ''), '0')::int + 1)::text, true);
  raise notice 'ok - %', p_msg;
end $$;

-- Ends a file by aborting its transaction with a summary line. Rolls back every
-- change the file made, like ROLLBACK, but carries the assertion count out.
create function tests.finish(p_file text) returns void
language plpgsql as $$
begin
  raise exception 'RESULT % passed=% failed=0', p_file, coalesce(nullif(current_setting('tests.passed', true), ''), '0')
    using errcode = 'P0T01';
end $$;

create function tests.ok(p_cond boolean, p_msg text) returns void
language plpgsql as $$
begin
  if p_cond is distinct from true then
    raise exception 'not ok - %', p_msg;
  end if;
  perform tests._pass(p_msg);
end $$;

create function tests.eq(p_got anyelement, p_want anyelement, p_msg text) returns void
language plpgsql as $$
begin
  if p_got is distinct from p_want then
    raise exception 'not ok - % (got %, want %)', p_msg, p_got, p_want;
  end if;
  perform tests._pass(p_msg);
end $$;

-- Asserts that p_sql raises; optionally checks SQLSTATE and a message substring.
create function tests.throws(p_sql text, p_sqlstate text, p_msg text, p_like text default null) returns void
language plpgsql as $$
declare
  v_state text;
  v_text  text;
begin
  begin
    execute p_sql;
  exception when others then
    get stacked diagnostics v_state = returned_sqlstate, v_text = message_text;
    if p_sqlstate is not null and v_state <> p_sqlstate then
      raise exception 'not ok - % (expected SQLSTATE %, got %: %)', p_msg, p_sqlstate, v_state, v_text;
    end if;
    if p_like is not null and v_text not ilike '%' || p_like || '%' then
      raise exception 'not ok - % (message "%" does not contain "%")', p_msg, v_text, p_like;
    end if;
    perform tests._pass(format('%s [%s %s]', p_msg, v_state, v_text));
    return;
  end;
  raise exception 'not ok - % (statement succeeded but should have failed)', p_msg;
end $$;

create function tests.lives(p_sql text, p_msg text) returns void
language plpgsql as $$
declare
  v_text text;
begin
  execute p_sql;
  perform tests._pass(p_msg);
exception when others then
  get stacked diagnostics v_text = message_text;
  raise exception 'not ok - % (raised: %)', p_msg, v_text;
end $$;

-- Number of rows the current role can see.
create function tests.visible(p_sql text) returns bigint
language plpgsql as $$
declare
  v bigint;
begin
  execute format('select count(*) from (%s) q', p_sql) into v;
  return v;
end $$;

grant execute on all functions in schema tests to anon, authenticated, service_role;
