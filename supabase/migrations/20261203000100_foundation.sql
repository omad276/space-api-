-- =============================================================================
-- 0100 FOUNDATION
-- Extensions, schemas, shared domains, and the generic machinery every other
-- migration builds on:
--   * private.uuid_generate_v7()        time-ordered primary keys
--   * private.touch_row()               updated_at + optimistic locking (version)
--   * private.forbid_mutation()         append-only tables
--   * private.state_machine_*           data-driven state machines
--   * private.protect_columns()         columns only admins/the system may change
--   * infra.files / audit_log / outbox_events / notifications
--   * private.audit_and_emit()          audit_log + outbox_events in one trigger
-- =============================================================================

create schema if not exists extensions;
create extension if not exists btree_gist with schema extensions;

create schema if not exists private;      -- helpers; never exposed through the API
create schema if not exists identity;
create schema if not exists marketplace;
create schema if not exists projects;
create schema if not exists matching;
create schema if not exists collaboration;
create schema if not exists legal;
create schema if not exists trust;
create schema if not exists infra;

comment on schema private is 'Internal helper functions and configuration. Not exposed via the Data API.';

-- -----------------------------------------------------------------------------
-- UUIDv7 (RFC 9562). Native uuidv7() only exists from PostgreSQL 18.
-- -----------------------------------------------------------------------------
create or replace function private.uuid_generate_v7()
returns uuid
language plpgsql
volatile
parallel safe
set search_path = ''
as $$
declare
  v_ms    bigint := floor(extract(epoch from clock_timestamp()) * 1000)::bigint;
  v_bytes bytea  := uuid_send(gen_random_uuid());
begin
  -- 48-bit big-endian unix-ms timestamp
  v_bytes := overlay(v_bytes placing substring(int8send(v_ms) from 3) from 1 for 6);
  -- version 7
  v_bytes := set_byte(v_bytes, 6, (get_byte(v_bytes, 6) & 15) | 112);
  -- RFC 4122 variant
  v_bytes := set_byte(v_bytes, 8, (get_byte(v_bytes, 8) & 63) | 128);
  return encode(v_bytes, 'hex')::uuid;
end;
$$;

-- -----------------------------------------------------------------------------
-- Shared domains
-- -----------------------------------------------------------------------------
create domain private.currency_code as text
  check (value ~ '^[A-Z]{3}$');

create or replace function private.is_valid_timezone(p_tz text)
returns boolean
language sql
stable
set search_path = ''
as $$ select exists (select 1 from pg_catalog.pg_timezone_names where name = p_tz) $$;

create domain private.timezone_name as text
  check (private.is_valid_timezone(value));

create domain private.money_amount as numeric(14, 2)
  check (value >= 0);

-- -----------------------------------------------------------------------------
-- Request context helpers
-- -----------------------------------------------------------------------------

-- Returns true when the current statement runs as the platform itself:
-- migrations, seeds, the service_role key, or a SECURITY DEFINER system routine.
-- End users always run as `anon` / `authenticated` (PostgREST SET ROLE).
-- SECURITY INVOKER on purpose: it must observe the caller's current_user.
create or replace function private.is_system_context()
returns boolean
language sql
stable
security invoker
set search_path = ''
as $$ select current_user not in ('anon', 'authenticated') $$;

create or replace function private.request_ip()
returns inet
language plpgsql
stable
set search_path = ''
as $$
declare
  v_raw text;
begin
  v_raw := nullif(current_setting('request.headers', true), '');
  if v_raw is null then
    return null;
  end if;
  v_raw := trim(split_part(coalesce(v_raw::jsonb ->> 'x-forwarded-for', v_raw::jsonb ->> 'x-real-ip', ''), ',', 1));
  return nullif(v_raw, '')::inet;
exception when others then
  return null;
end;
$$;

-- -----------------------------------------------------------------------------
-- updated_at + optimistic locking.
-- Clients send back the `version` they read; if it no longer matches the row
-- the update fails with SQLSTATE 40001. Omitting `version` leaves it unchanged
-- and the update is applied (last-writer-wins) -- the API layer should always send it.
-- -----------------------------------------------------------------------------
create or replace function private.touch_row()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.version is distinct from old.version then
    raise exception 'optimistic lock conflict on %.%: row is at version %, update was based on version %',
      tg_table_schema, tg_table_name, old.version, new.version
      using errcode = '40001';
  end if;
  new.version    := old.version + 1;
  new.updated_at := now();
  new.created_at := old.created_at;
  return new;
end;
$$;

create or replace function private.attach_touch(p_table regclass)
returns void
language plpgsql
set search_path = ''
as $$
begin
  execute format(
    'create trigger zz_touch_row before update on %s for each row execute function private.touch_row()',
    p_table);
end;
$$;

-- -----------------------------------------------------------------------------
-- Append-only tables
-- -----------------------------------------------------------------------------
create or replace function private.forbid_mutation()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  raise exception '%.% is append-only: % is not allowed', tg_table_schema, tg_table_name, tg_op
    using errcode = '42501';
end;
$$;

create or replace function private.attach_append_only(p_table regclass)
returns void
language plpgsql
set search_path = ''
as $$
begin
  execute format(
    'create trigger a_append_only before update or delete on %s for each row execute function private.forbid_mutation()',
    p_table);
  execute format(
    'create trigger a_append_only_truncate before truncate on %s for each statement execute function private.forbid_mutation()',
    p_table);
end;
$$;

-- -----------------------------------------------------------------------------
-- Column protection: listed columns may only be changed by the system or a
-- platform admin. (private.is_admin() is defined in the identity migration;
-- plpgsql resolves it lazily at run time.)
-- -----------------------------------------------------------------------------
create or replace function private.protect_columns()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_col text;
  v_old jsonb := to_jsonb(old);
  v_new jsonb := to_jsonb(new);
begin
  if private.is_system_context() or private.is_admin() then
    return new;
  end if;
  foreach v_col in array tg_argv loop
    if (v_old -> v_col) is distinct from (v_new -> v_col) then
      raise exception 'column %.%.% can only be changed by the platform', tg_table_schema, tg_table_name, v_col
        using errcode = '42501';
    end if;
  end loop;
  return new;
end;
$$;

-- -----------------------------------------------------------------------------
-- Data-driven state machines.
-- A row with from_state IS NULL lists an allowed initial state.
-- -----------------------------------------------------------------------------
create table private.state_machine_transitions (
  machine    text not null,
  from_state text,
  to_state   text not null,
  constraint state_machine_transitions_uniq unique nulls not distinct (machine, from_state, to_state)
);

comment on table private.state_machine_transitions is
  'Allowed transitions per state machine. from_state NULL = allowed initial state.';

create or replace function private.enforce_state_machine()
returns trigger
language plpgsql
security definer   -- reads private.state_machine_transitions, which end users cannot
set search_path = ''
as $$
declare
  v_machine text := tg_argv[0];
  v_column  text := coalesce(tg_argv[1], 'status');
  v_from    text;
  v_to      text;
begin
  v_to := to_jsonb(new) ->> v_column;
  if tg_op = 'UPDATE' then
    v_from := to_jsonb(old) ->> v_column;
    if v_from is not distinct from v_to then
      return new;
    end if;
  end if;

  if not exists (
    select 1 from private.state_machine_transitions t
    where t.machine = v_machine
      and t.from_state is not distinct from v_from
      and t.to_state = v_to
  ) then
    if v_from is null then
      raise exception 'invalid initial % state "%"', v_machine, v_to using errcode = '23514';
    else
      raise exception 'invalid % transition "%" -> "%"', v_machine, v_from, v_to using errcode = '23514';
    end if;
  end if;
  return new;
end;
$$;

create or replace function private.attach_state_machine(p_table regclass, p_machine text, p_column text default 'status')
returns void
language plpgsql
set search_path = ''
as $$
begin
  execute format(
    'create trigger a0_state_machine_%1$s before insert or update of %2$I on %3$s
       for each row execute function private.enforce_state_machine(%4$L, %5$L)',
    p_column, p_column, p_table, p_machine, p_column);
end;
$$;

-- -----------------------------------------------------------------------------
-- Geohash (for locations; avoids a PostGIS dependency in the core)
-- -----------------------------------------------------------------------------
create or replace function private.geohash_encode(p_lat double precision, p_lng double precision, p_precision int default 9)
returns text
language plpgsql
immutable
strict
parallel safe
set search_path = ''
as $$
declare
  c_base32 constant text := '0123456789bcdefghjkmnpqrstuvwxyz';
  v_lat_min float8 := -90;  v_lat_max float8 := 90;
  v_lng_min float8 := -180; v_lng_max float8 := 180;
  v_mid float8;
  v_bits int := 0;
  v_ch   int := 0;
  v_even boolean := true;
  v_out  text := '';
begin
  while length(v_out) < p_precision loop
    if v_even then
      v_mid := (v_lng_min + v_lng_max) / 2;
      if p_lng >= v_mid then v_ch := v_ch * 2 + 1; v_lng_min := v_mid; else v_ch := v_ch * 2; v_lng_max := v_mid; end if;
    else
      v_mid := (v_lat_min + v_lat_max) / 2;
      if p_lat >= v_mid then v_ch := v_ch * 2 + 1; v_lat_min := v_mid; else v_ch := v_ch * 2; v_lat_max := v_mid; end if;
    end if;
    v_even := not v_even;
    v_bits := v_bits + 1;
    if v_bits = 5 then
      v_out := v_out || substr(c_base32, v_ch + 1, 1);
      v_bits := 0;
      v_ch := 0;
    end if;
  end loop;
  return v_out;
end;
$$;

-- =============================================================================
-- infra schema: files, audit_log, outbox_events, notifications
-- (created first because every domain references files / writes audit+outbox)
-- =============================================================================

create type infra.file_visibility as enum ('public', 'private', 'restricted');
create type infra.outbox_status   as enum ('pending', 'processing', 'published', 'failed', 'dead');

create table infra.files (
  id          uuid primary key default private.uuid_generate_v7(),
  owner_id    uuid not null,                     -- FK to identity.users added in identity migration
  bucket      text not null,
  path        text not null,
  mime        text not null,
  size        bigint not null check (size >= 0),
  hash        text check (hash ~ '^[0-9a-f]{64}$'),  -- sha256 hex
  visibility  infra.file_visibility not null default 'private',
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  version     int not null default 1,
  deleted_at  timestamptz,
  constraint files_bucket_path_uniq unique (bucket, path)
);
create index files_owner_idx on infra.files (owner_id);
select private.attach_touch('infra.files');

create table infra.audit_log (
  id           uuid primary key default private.uuid_generate_v7(),
  occurred_at  timestamptz not null default now(),
  actor_id     uuid,                -- auth.uid(); NULL for system actions. No FK: logs outlive users.
  actor_role   text,                -- database role / JWT role at the time
  action       text not null,       -- e.g. booking.status_changed
  entity_type  text not null,       -- schema.table
  entity_id    uuid,
  before       jsonb,
  after        jsonb,
  ip           inet,
  txid         bigint not null default txid_current()
);
create index audit_log_entity_idx on infra.audit_log (entity_type, entity_id, occurred_at desc);
create index audit_log_actor_idx  on infra.audit_log (actor_id, occurred_at desc);
select private.attach_append_only('infra.audit_log');

create table infra.outbox_events (
  id              uuid primary key default private.uuid_generate_v7(),
  aggregate_type  text not null,
  aggregate_id    uuid,
  event_type      text not null,
  payload         jsonb not null default '{}'::jsonb,
  status          infra.outbox_status not null default 'pending',
  attempts        int not null default 0 check (attempts >= 0),
  available_at    timestamptz not null default now(),
  published_at    timestamptz,
  last_error      text,
  created_at      timestamptz not null default now(),
  updated_at      timestamptz not null default now(),
  version         int not null default 1
);
create index outbox_events_dispatch_idx on infra.outbox_events (available_at, id) where status in ('pending', 'failed');
create index outbox_events_aggregate_idx on infra.outbox_events (aggregate_type, aggregate_id, created_at);
select private.attach_touch('infra.outbox_events');

create table infra.notifications (
  id          uuid primary key default private.uuid_generate_v7(),
  user_id     uuid not null,                    -- FK added in identity migration
  type        text not null,
  payload     jsonb not null default '{}'::jsonb,
  read_at     timestamptz,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  version     int not null default 1
);
create index notifications_user_unread_idx on infra.notifications (user_id, created_at desc) where read_at is null;
select private.attach_touch('infra.notifications');

-- Outbox dispatcher API (service_role only). Uses SKIP LOCKED so many workers can run.
create or replace function infra.claim_outbox_events(p_batch int default 100)
returns setof infra.outbox_events
language sql
volatile
security definer
set search_path = ''
as $$
  update infra.outbox_events e
     set status = 'processing', attempts = e.attempts + 1
   where e.id in (
     select id from infra.outbox_events
      where status in ('pending', 'failed') and available_at <= now()
      order by available_at, id
      limit p_batch
      for update skip locked)
  returning e.*;
$$;

create or replace function infra.complete_outbox_event(p_id uuid, p_error text default null, p_max_attempts int default 10)
returns void
language sql
volatile
security definer
set search_path = ''
as $$
  update infra.outbox_events e
     set status       = case when p_error is null then 'published'::infra.outbox_status
                             when e.attempts >= p_max_attempts then 'dead'::infra.outbox_status
                             else 'failed'::infra.outbox_status end,
         published_at = case when p_error is null then now() end,
         last_error   = p_error,
         available_at = case when p_error is null then e.available_at
                             else now() + make_interval(secs => least(3600, power(2, e.attempts)::int)) end
   where e.id = p_id and e.status = 'processing';
$$;

-- -----------------------------------------------------------------------------
-- audit_log + outbox_events writer.
-- Trigger args: (entity_name, id_column default 'id', status_column default 'status')
-- Event types: <entity>.created | .updated | .status_changed | .deleted
-- -----------------------------------------------------------------------------
create or replace function private.audit_and_emit()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_entity     text := tg_argv[0];
  v_id_col     text := coalesce(tg_argv[1], 'id');
  v_status_col text := coalesce(tg_argv[2], 'status');
  v_old        jsonb;
  v_new        jsonb;
  v_entity_id  uuid;
  v_event      text;
  v_payload    jsonb;
  v_actor      uuid := auth.uid();
  v_role       text := coalesce(nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'role', session_user::text);
begin
  if tg_op in ('UPDATE', 'DELETE') then v_old := to_jsonb(old); end if;
  if tg_op in ('INSERT', 'UPDATE') then v_new := to_jsonb(new); end if;

  if tg_op = 'UPDATE' and (v_old - 'updated_at' - 'version') = (v_new - 'updated_at' - 'version') then
    return null;  -- nothing material changed
  end if;

  v_entity_id := coalesce(v_new ->> v_id_col, v_old ->> v_id_col)::uuid;

  if tg_op = 'INSERT' then
    v_event := v_entity || '.created';
  elsif tg_op = 'DELETE' then
    v_event := v_entity || '.deleted';
  elsif v_new ? v_status_col and (v_old -> v_status_col) is distinct from (v_new -> v_status_col) then
    v_event := v_entity || '.status_changed';
  elsif v_new ? 'deleted_at' and v_old ->> 'deleted_at' is null and v_new ->> 'deleted_at' is not null then
    v_event := v_entity || '.deleted';
  else
    v_event := v_entity || '.updated';
  end if;

  insert into infra.audit_log (actor_id, actor_role, action, entity_type, entity_id, before, after, ip)
  values (v_actor, v_role, v_event, tg_table_schema || '.' || tg_table_name, v_entity_id, v_old, v_new, private.request_ip());

  v_payload := jsonb_build_object('id', v_entity_id, 'op', lower(tg_op), 'actor_id', v_actor, 'data', coalesce(v_new, v_old));
  if v_event like '%.status_changed' then
    v_payload := v_payload || jsonb_build_object('from', v_old -> v_status_col, 'to', v_new -> v_status_col);
  end if;

  insert into infra.outbox_events (aggregate_type, aggregate_id, event_type, payload)
  values (tg_table_schema || '.' || tg_table_name, v_entity_id, v_event, v_payload);

  return null;
end;
$$;

create or replace function private.attach_audit(p_table regclass, p_entity text, p_id_column text default 'id', p_status_column text default 'status')
returns void
language plpgsql
set search_path = ''
as $$
begin
  execute format(
    'create trigger zz_audit_and_emit after insert or update or delete on %s
       for each row execute function private.audit_and_emit(%L, %L, %L)',
    p_table, p_entity, p_id_column, p_status_column);
end;
$$;
