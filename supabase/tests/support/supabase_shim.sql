-- =============================================================================
-- Minimal stand-in for the parts of Supabase the migrations depend on, so the
-- schema can be verified on a vanilla PostgreSQL (CI, local without Docker).
-- NEVER run this against a real Supabase project: it already has these objects.
-- =============================================================================
do $$
begin
  if exists (select 1 from pg_namespace where nspname = 'auth') then
    raise exception 'auth schema already exists: this database looks like Supabase; do not apply the shim';
  end if;
end $$;

do $$
begin
  if not exists (select 1 from pg_roles where rolname = 'anon') then
    create role anon nologin noinherit;
  end if;
  if not exists (select 1 from pg_roles where rolname = 'authenticated') then
    create role authenticated nologin noinherit;
  end if;
  if not exists (select 1 from pg_roles where rolname = 'service_role') then
    create role service_role nologin noinherit bypassrls;
  end if;
end $$;

create schema auth;
grant usage on schema auth to anon, authenticated, service_role;

create table auth.users (
  id                  uuid primary key default gen_random_uuid(),
  email               text,
  phone               text,
  raw_user_meta_data  jsonb not null default '{}'::jsonb,
  created_at          timestamptz not null default now()
);

-- Same semantics as Supabase's auth.uid() / auth.jwt()
create function auth.uid() returns uuid
language sql stable
as $$
  select nullif(coalesce(nullif(current_setting('request.jwt.claim.sub', true), ''),
                         nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'sub'), '')::uuid
$$;

create function auth.jwt() returns jsonb
language sql stable
as $$ select coalesce(nullif(current_setting('request.jwt.claims', true), ''), '{}')::jsonb $$;

grant execute on function auth.uid(), auth.jwt() to anon, authenticated, service_role;
