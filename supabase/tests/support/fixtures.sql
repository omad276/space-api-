-- =============================================================================
-- Shared scenario builder. Creates (as system):
--   host      : owns a published space "Marina Hub" with unit "Room A" (cap 6)
--   host2     : owns a draft space (another tenant)
--   guest     : a regular user
--   outsider  : a regular user with no relationships
--   founder   : owns an active, private project with an open role "CTO" (1 seat)
--   talent    : a user to be matched
--   admin     : platform admin
-- IDs are exposed through tests.fx(name).
-- =============================================================================
create table tests.fixture_ids (name text primary key, id uuid not null);
grant select on tests.fixture_ids to anon, authenticated, service_role;

create function tests.fx(p_name text) returns uuid
language sql stable security definer set search_path = '' as $$
  select id from tests.fixture_ids where name = p_name
$$;
grant execute on function tests.fx(text) to anon, authenticated, service_role;

create function tests.build_fixtures() returns void
language plpgsql as $$
declare
  v_host uuid; v_host2 uuid; v_guest uuid; v_outsider uuid; v_founder uuid; v_talent uuid; v_admin uuid;
  v_space uuid; v_unit uuid; v_space2 uuid; v_unit2 uuid; v_project uuid; v_role uuid;
  v_loc uuid := (select id from identity.locations where slug = 'ae-dubai-dubai-marina');
begin
  perform tests.as_system();
  v_host     := tests.create_user('host@example.test');
  v_host2    := tests.create_user('host2@example.test');
  v_guest    := tests.create_user('guest@example.test');
  v_outsider := tests.create_user('outsider@example.test');
  v_founder  := tests.create_user('founder@example.test');
  v_talent   := tests.create_user('talent@example.test');
  v_admin    := tests.create_user('admin@example.test');
  perform tests.make_admin(v_admin);

  -- host creates and publishes a space through the API path (RLS + triggers)
  perform tests.as_user(v_host);
  insert into marketplace.spaces (owner_user_id, title, type, location_id, capacity)
  values (v_host, 'Marina Hub', 'coworking', v_loc, 40) returning id into v_space;
  insert into marketplace.space_units (space_id, name, unit_type, capacity)
  values (v_space, 'Room A', 'meeting_room', 6) returning id into v_unit;
  insert into marketplace.pricing_rules (space_unit_id, unit, hourly_price, daily_price)
  values (v_unit, 'hour', 100, 600);
  update marketplace.spaces set status = 'published' where id = v_space;

  perform tests.as_user(v_host2);
  insert into marketplace.spaces (owner_user_id, title, type, location_id)
  values (v_host2, 'Secret Draft Studio', 'studio', v_loc) returning id into v_space2;
  insert into marketplace.space_units (space_id, name, unit_type, capacity)
  values (v_space2, 'Studio 1', 'studio', 3) returning id into v_unit2;

  perform tests.as_user(v_founder);
  insert into projects.projects (owner_user_id, title, summary, currency)
  values (v_founder, 'Desert Bloom', 'Agri-tech marketplace', 'AED') returning id into v_project;
  insert into projects.project_roles (project_id, title, seats, status)
  values (v_project, 'CTO', 1, 'open') returning id into v_role;
  update projects.projects set status = 'active' where id = v_project;

  perform tests.as_system();
  insert into tests.fixture_ids values
    ('host', v_host), ('host2', v_host2), ('guest', v_guest), ('outsider', v_outsider),
    ('founder', v_founder), ('talent', v_talent), ('admin', v_admin),
    ('space', v_space), ('unit', v_unit), ('space2', v_space2), ('unit2', v_unit2),
    ('project', v_project), ('role', v_role);
end $$;

-- A slot N days ahead, at local hour H (Dubai), lasting D hours.
create function tests.slot_start(p_days int, p_hour int) returns timestamptz
language sql stable as $$
  select ((date_trunc('day', now() at time zone 'Asia/Dubai') + make_interval(days => p_days, hours => p_hour))
          at time zone 'Asia/Dubai')
$$;
grant execute on all functions in schema tests to anon, authenticated, service_role;
