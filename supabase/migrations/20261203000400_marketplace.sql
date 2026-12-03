-- =============================================================================
-- 0400 MARKETPLACE: spaces, units, availability, pricing, bookings
-- =============================================================================

create type marketplace.space_type         as enum ('coworking', 'private_office', 'meeting_room', 'event_hall', 'studio', 'workshop', 'kitchen', 'retail', 'warehouse', 'lab', 'other');
create type marketplace.space_status       as enum ('draft', 'published', 'paused', 'archived');
create type marketplace.unit_type          as enum ('desk', 'hot_desk', 'office', 'meeting_room', 'hall', 'studio', 'bay', 'whole_space', 'other');
create type marketplace.unit_status        as enum ('active', 'inactive', 'maintenance', 'retired');
create type marketplace.media_type         as enum ('image', 'video', 'floor_plan', 'document', 'virtual_tour');
create type marketplace.pricing_unit       as enum ('hour', 'day', 'week');
create type marketplace.booking_status     as enum ('requested', 'pending_owner', 'confirmed', 'checked_in', 'completed', 'cancelled', 'expired', 'no_show');
create type marketplace.payment_status     as enum ('not_required', 'unpaid', 'authorized', 'paid', 'partially_refunded', 'refunded', 'failed');

create table marketplace.spaces (
  id             uuid primary key default private.uuid_generate_v7(),
  owner_user_id  uuid not null references identity.users (id),
  org_id         uuid references identity.organizations (id),
  title          text not null check (char_length(title) between 1 and 200),
  description    text,
  type           marketplace.space_type not null,
  location_id    uuid references identity.locations (id),
  address        text,
  lat            double precision check (lat between -90 and 90),
  lng            double precision check (lng between -180 and 180),
  status         marketplace.space_status not null default 'draft',
  timezone       private.timezone_name not null default 'Asia/Dubai',
  capacity       int check (capacity > 0),
  currency       private.currency_code not null default 'AED',
  published_at   timestamptz,
  created_at     timestamptz not null default now(),
  updated_at     timestamptz not null default now(),
  version        int not null default 1,
  deleted_at     timestamptz,
  constraint spaces_latlng_pair_chk check ((lat is null) = (lng is null))
);
create index spaces_owner_idx    on marketplace.spaces (owner_user_id);
create index spaces_org_idx      on marketplace.spaces (org_id);
create index spaces_listing_idx  on marketplace.spaces (location_id, type) where status = 'published' and deleted_at is null;
select private.attach_touch('marketplace.spaces');
create trigger b_protect_columns before update on marketplace.spaces
  for each row execute function private.protect_columns('owner_user_id');

create table marketplace.space_units (
  id          uuid primary key default private.uuid_generate_v7(),
  space_id    uuid not null references marketplace.spaces (id),
  name        text not null check (char_length(name) between 1 and 120),
  unit_type   marketplace.unit_type not null,
  capacity    int not null default 1 check (capacity > 0),
  status      marketplace.unit_status not null default 'active',
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  version     int not null default 1,
  deleted_at  timestamptz,
  constraint space_units_name_uniq unique (space_id, name)
);
create index space_units_space_idx on marketplace.space_units (space_id);
select private.attach_touch('marketplace.space_units');
create trigger b_protect_columns before update on marketplace.space_units
  for each row execute function private.protect_columns('space_id');

create table marketplace.space_media (
  id          uuid primary key default private.uuid_generate_v7(),
  space_id    uuid not null references marketplace.spaces (id),
  file_id     uuid not null references infra.files (id),
  type        marketplace.media_type not null default 'image',
  sort_order  int not null default 0,
  caption     text,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  version     int not null default 1,
  constraint space_media_file_uniq unique (space_id, file_id)
);
create index space_media_space_idx on marketplace.space_media (space_id, sort_order);
select private.attach_touch('marketplace.space_media');

create table marketplace.amenities (
  id          uuid primary key default private.uuid_generate_v7(),
  slug        text not null unique check (slug ~ '^[a-z0-9_-]+$'),
  name_ar     text not null,
  name_en     text not null,
  is_active   boolean not null default true,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  version     int not null default 1
);
select private.attach_touch('marketplace.amenities');

create table marketplace.space_amenities (
  space_id    uuid not null references marketplace.spaces (id) on delete cascade,
  amenity_id  uuid not null references marketplace.amenities (id),
  created_at  timestamptz not null default now(),
  primary key (space_id, amenity_id)
);
create index space_amenities_amenity_idx on marketplace.space_amenities (amenity_id);

-- Weekly opening windows, interpreted in the space's timezone.
-- weekday: ISO 8601, 1 = Monday ... 7 = Sunday. end_time may be 24:00.
-- A unit with no rules at all is treated as always available (subject to blackouts).
create table marketplace.space_availability_rules (
  id             uuid primary key default private.uuid_generate_v7(),
  space_unit_id  uuid not null references marketplace.space_units (id) on delete cascade,
  weekday        smallint not null check (weekday between 1 and 7),
  start_time     time not null,
  end_time       time not null,
  valid_from     date,
  valid_to       date,
  created_at     timestamptz not null default now(),
  updated_at     timestamptz not null default now(),
  version        int not null default 1,
  constraint availability_time_chk  check (end_time > start_time),
  constraint availability_valid_chk check (valid_from is null or valid_to is null or valid_from <= valid_to)
);
create index availability_unit_idx on marketplace.space_availability_rules (space_unit_id, weekday);
select private.attach_touch('marketplace.space_availability_rules');

create table marketplace.space_blackouts (
  id             uuid primary key default private.uuid_generate_v7(),
  space_unit_id  uuid not null references marketplace.space_units (id) on delete cascade,
  starts_at      timestamptz not null,
  ends_at        timestamptz not null,
  reason         text,
  created_at     timestamptz not null default now(),
  updated_at     timestamptz not null default now(),
  version        int not null default 1,
  constraint blackouts_range_chk check (ends_at > starts_at)
);
create index blackouts_unit_range_idx on marketplace.space_blackouts using gist (space_unit_id, tstzrange(starts_at, ends_at, '[)'));
select private.attach_touch('marketplace.space_blackouts');

create table marketplace.pricing_rules (
  id             uuid primary key default private.uuid_generate_v7(),
  space_unit_id  uuid not null references marketplace.space_units (id) on delete cascade,
  unit           marketplace.pricing_unit not null default 'hour',  -- primary billing unit shown to guests
  hourly_price   private.money_amount,
  daily_price    private.money_amount,
  weekly_price   private.money_amount,
  currency       private.currency_code not null default 'AED',
  valid_from     timestamptz not null default '-infinity',
  valid_to       timestamptz not null default 'infinity',
  created_at     timestamptz not null default now(),
  updated_at     timestamptz not null default now(),
  version        int not null default 1,
  constraint pricing_has_price_chk check (coalesce(hourly_price, daily_price, weekly_price) is not null),
  constraint pricing_primary_unit_chk check (
       (unit = 'hour' and hourly_price is not null)
    or (unit = 'day'  and daily_price  is not null)
    or (unit = 'week' and weekly_price is not null)),
  constraint pricing_valid_chk check (valid_to > valid_from),
  -- one price list per unit at any instant
  constraint pricing_no_overlap exclude using gist (
    space_unit_id with =,
    tstzrange(valid_from, valid_to, '[)') with &&)
);
select private.attach_touch('marketplace.pricing_rules');

create table marketplace.bookings (
  id              uuid primary key default private.uuid_generate_v7(),
  space_unit_id   uuid not null references marketplace.space_units (id),
  project_id      uuid references projects.projects (id),
  requested_by    uuid not null references identity.users (id),
  status          marketplace.booking_status not null default 'requested',
  status_reason   text,                                -- copied into booking_status_history
  starts_at       timestamptz not null,
  ends_at         timestamptz not null,
  guest_count     int not null default 1 check (guest_count > 0),
  total_amount    private.money_amount,
  currency        private.currency_code not null default 'AED',
  payment_status  marketplace.payment_status not null default 'unpaid',
  expires_at      timestamptz,                         -- auto-expiry deadline for requested/pending_owner
  notes           text,
  created_at      timestamptz not null default now(),
  updated_at      timestamptz not null default now(),
  version         int not null default 1,
  constraint bookings_range_chk check (ends_at > starts_at),
  -- CRITICAL: no double booking of a unit, enforced by the database.
  constraint bookings_no_overlap exclude using gist (
    space_unit_id with =,
    tstzrange(starts_at, ends_at, '[)') with &&
  ) where (status in ('pending_owner', 'confirmed', 'checked_in'))
);
create index bookings_requested_by_idx on marketplace.bookings (requested_by, starts_at desc);
create index bookings_project_idx      on marketplace.bookings (project_id) where project_id is not null;
create index bookings_unit_time_idx    on marketplace.bookings (space_unit_id, starts_at);
create index bookings_expiry_idx       on marketplace.bookings (expires_at) where status in ('requested', 'pending_owner');
select private.attach_touch('marketplace.bookings');

create table marketplace.booking_status_history (
  id           uuid primary key default private.uuid_generate_v7(),
  booking_id   uuid not null references marketplace.bookings (id),
  from_status  marketplace.booking_status,
  to_status    marketplace.booking_status not null,
  actor_id     uuid references identity.users (id),
  reason       text,
  created_at   timestamptz not null default now()
);
create index booking_status_history_booking_idx on marketplace.booking_status_history (booking_id, created_at);
select private.attach_append_only('marketplace.booking_status_history');

-- -----------------------------------------------------------------------------
-- State machines
-- Space:   draft -> published -> paused -> archived
-- Booking: requested -> pending_owner -> confirmed -> checked_in -> completed
--          | cancelled | expired | no_show
-- -----------------------------------------------------------------------------
insert into private.state_machine_transitions (machine, from_state, to_state) values
  ('space', null,        'draft'),
  ('space', 'draft',     'published'),
  ('space', 'published', 'paused'),
  ('space', 'paused',    'published'),
  ('space', 'draft',     'archived'),
  ('space', 'published', 'archived'),
  ('space', 'paused',    'archived'),

  ('booking', null,            'requested'),
  ('booking', null,            'pending_owner'),
  ('booking', 'requested',     'pending_owner'),
  ('booking', 'pending_owner', 'confirmed'),
  ('booking', 'confirmed',     'checked_in'),
  ('booking', 'checked_in',    'completed'),
  ('booking', 'requested',     'cancelled'),
  ('booking', 'pending_owner', 'cancelled'),
  ('booking', 'confirmed',     'cancelled'),
  ('booking', 'requested',     'expired'),
  ('booking', 'pending_owner', 'expired'),
  ('booking', 'confirmed',     'no_show');
select private.attach_state_machine('marketplace.spaces', 'space');
select private.attach_state_machine('marketplace.bookings', 'booking');

-- -----------------------------------------------------------------------------
-- Ownership helpers
-- -----------------------------------------------------------------------------
create or replace function private.is_space_manager(p_space uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from marketplace.spaces s
     where s.id = p_space
       and (s.owner_user_id = auth.uid()
            or (s.org_id is not null and exists (
                  select 1 from identity.org_members m
                   where m.org_id = s.org_id and m.user_id = auth.uid() and m.status = 'active'
                     and m.role in ('owner', 'admin', 'manager')))))
$$;

create or replace function private.is_unit_manager(p_unit uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select private.is_space_manager((select u.space_id from marketplace.space_units u where u.id = p_unit))
$$;

create or replace function private.can_view_space(p_space uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (select 1 from marketplace.spaces s
                  where s.id = p_space and s.status = 'published' and s.deleted_at is null)
      or private.is_space_manager(p_space)
      or private.is_admin()
$$;

create or replace function private.is_booking_party(p_booking uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from marketplace.bookings b
     where b.id = p_booking
       and (b.requested_by = auth.uid()
            or private.is_unit_manager(b.space_unit_id)
            or (b.project_id is not null and private.is_project_member(b.project_id))))
$$;

-- -----------------------------------------------------------------------------
-- Availability & pricing
-- -----------------------------------------------------------------------------

-- Opening windows of a unit between two instants, as a multirange.
create or replace function marketplace.unit_open_windows(p_unit uuid, p_from timestamptz, p_to timestamptz)
returns tstzmultirange
language sql
stable
set search_path = ''
as $$
  with tz as (
    select s.timezone::text as tz
      from marketplace.space_units u join marketplace.spaces s on s.id = u.space_id
     where u.id = p_unit),
  days as (
    select d::date as d, tz.tz
      from tz, generate_series((p_from at time zone tz.tz)::date - 1,
                               (p_to   at time zone tz.tz)::date,
                               interval '1 day') d)
  select coalesce(
           range_agg(tstzrange((days.d + r.start_time) at time zone days.tz,
                               (days.d + r.end_time)   at time zone days.tz, '[)')),
           '{}'::tstzmultirange)
    from days
    join marketplace.space_availability_rules r
      on r.space_unit_id = p_unit
     and r.weekday = extract(isodow from days.d)::int
     and days.d >= coalesce(r.valid_from, '-infinity'::date)
     and days.d <= coalesce(r.valid_to,   'infinity'::date)
$$;

create or replace function marketplace.is_unit_available(p_unit uuid, p_from timestamptz, p_to timestamptz, p_ignore_booking uuid default null)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select
    -- opening hours (no rules => always open)
    (not exists (select 1 from marketplace.space_availability_rules r where r.space_unit_id = p_unit)
       or tstzrange(p_from, p_to, '[)') <@ marketplace.unit_open_windows(p_unit, p_from, p_to))
    -- blackouts
    and not exists (select 1 from marketplace.space_blackouts b
                     where b.space_unit_id = p_unit
                       and tstzrange(b.starts_at, b.ends_at, '[)') && tstzrange(p_from, p_to, '[)'))
    -- holding bookings
    and not exists (select 1 from marketplace.bookings k
                     where k.space_unit_id = p_unit
                       and k.status in ('pending_owner', 'confirmed', 'checked_in')
                       and k.id is distinct from p_ignore_booking
                       and tstzrange(k.starts_at, k.ends_at, '[)') && tstzrange(p_from, p_to, '[)'))
$$;

-- Indicative quote: whole weeks, then whole days, then hours, each at the
-- price list valid at the booking start. Returns NULL when no price applies.
-- (Payments, discounts, taxes and deposits are deliberately deferred.)
create or replace function marketplace.quote_booking(p_unit uuid, p_from timestamptz, p_to timestamptz)
returns numeric
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  r        marketplace.pricing_rules;
  v_hours  numeric := ceil(extract(epoch from (p_to - p_from)) / 3600.0);
  v_weeks  int := 0;
  v_days   int := 0;
  v_total  numeric := 0;
begin
  select * into r from marketplace.pricing_rules p
   where p.space_unit_id = p_unit and p_from >= p.valid_from and p_from < p.valid_to;
  if not found then
    return null;
  end if;

  if r.weekly_price is not null then
    v_weeks := floor(v_hours / 168);
    v_hours := v_hours - v_weeks * 168;
  end if;
  if r.daily_price is not null then
    v_days := floor(v_hours / 24);
    v_hours := v_hours - v_days * 24;
  end if;
  v_total := v_weeks * coalesce(r.weekly_price, 0) + v_days * coalesce(r.daily_price, 0);

  if v_hours > 0 then
    if r.hourly_price is not null then
      v_total := v_total + least(v_hours * r.hourly_price, coalesce(r.daily_price, v_hours * r.hourly_price));
    elsif r.daily_price is not null then
      v_total := v_total + r.daily_price;
    else
      v_total := v_total + r.weekly_price;
    end if;
  end if;
  return round(v_total, 2);
end;
$$;

-- -----------------------------------------------------------------------------
-- Space / unit triggers
-- -----------------------------------------------------------------------------
create or replace function private.spaces_guard()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
begin
  if tg_op = 'INSERT' and not private.is_system_context() then
    new.owner_user_id := auth.uid();
    if new.org_id is not null and not private.is_org_manager(new.org_id) then
      raise exception 'you cannot list spaces for organization %', new.org_id using errcode = '42501';
    end if;
  end if;
  if new.status = 'published' and (tg_op = 'INSERT' or old.status <> 'published') then
    if not exists (select 1 from marketplace.space_units u where u.space_id = new.id and u.status = 'active' and u.deleted_at is null) then
      raise exception 'a space needs at least one active unit before it can be published' using errcode = '23514';
    end if;
    new.published_at := coalesce(new.published_at, now());
  end if;
  return new;
end;
$$;
create trigger a_guard before insert or update on marketplace.spaces
  for each row execute function private.spaces_guard();

-- -----------------------------------------------------------------------------
-- Booking triggers
-- -----------------------------------------------------------------------------
create or replace function private.bookings_guard()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_system     boolean := private.is_system_context() or private.is_admin();
  v_uid        uuid    := auth.uid();
  v_is_req     boolean;
  v_is_owner   boolean;
  v_unit       record;
  v_holding    boolean := new.status in ('pending_owner', 'confirmed', 'checked_in');
  v_recheck    boolean;
begin
  select u.status as unit_status, u.capacity, u.deleted_at as unit_deleted,
         s.status as space_status, s.currency, s.deleted_at as space_deleted
    into v_unit
    from marketplace.space_units u join marketplace.spaces s on s.id = u.space_id
   where u.id = new.space_unit_id;

  if tg_op = 'INSERT' then
    if not v_system then
      new.requested_by   := v_uid;
      new.payment_status := 'unpaid';
      new.total_amount   := marketplace.quote_booking(new.space_unit_id, new.starts_at, new.ends_at);
      new.currency       := v_unit.currency;
      if new.starts_at <= now() then
        raise exception 'bookings must start in the future' using errcode = '23514';
      end if;
      if new.project_id is not null and not private.is_project_member(new.project_id) then
        raise exception 'you are not a member of project %', new.project_id using errcode = '42501';
      end if;
    end if;
    new.expires_at := coalesce(new.expires_at, least(new.starts_at, now() + interval '48 hours'));
    v_recheck := true;
  else
    -- immutable identity of a booking
    if new.space_unit_id <> old.space_unit_id or new.requested_by <> old.requested_by then
      raise exception 'booking unit and requester are immutable' using errcode = '42501';
    end if;

    if not v_system then
      v_is_req   := old.requested_by = v_uid;
      v_is_owner := private.is_unit_manager(old.space_unit_id);

      if new.total_amount is distinct from old.total_amount
         or new.currency is distinct from old.currency
         or new.payment_status is distinct from old.payment_status
         or new.expires_at is distinct from old.expires_at then
        raise exception 'pricing and payment fields are managed by the platform' using errcode = '42501';
      end if;

      if (new.starts_at, new.ends_at, new.guest_count, new.project_id)
         is distinct from (old.starts_at, old.ends_at, old.guest_count, old.project_id) then
        if not v_is_req or old.status <> 'requested' then
          raise exception 'booking details can only be edited by the requester while status is requested' using errcode = '42501';
        end if;
        if new.project_id is not null and not private.is_project_member(new.project_id) then
          raise exception 'you are not a member of project %', new.project_id using errcode = '42501';
        end if;
        new.total_amount := marketplace.quote_booking(new.space_unit_id, new.starts_at, new.ends_at);
      end if;

      if new.status <> old.status then
        if not (
             (v_is_req and (old.status, new.status) in (('requested', 'pending_owner'),
                                                       ('requested', 'cancelled'),
                                                       ('pending_owner', 'cancelled'),
                                                       ('confirmed', 'cancelled')))
          or (v_is_owner and (old.status, new.status) in (('pending_owner', 'confirmed'),
                                                         ('pending_owner', 'cancelled'),
                                                         ('confirmed', 'cancelled'),
                                                         ('confirmed', 'checked_in'),
                                                         ('confirmed', 'no_show'),
                                                         ('checked_in', 'completed')))
        ) then
          raise exception 'you are not allowed to move this booking from % to %', old.status, new.status
            using errcode = '42501';
        end if;
      end if;
    end if;

    v_recheck := v_holding and (
         old.status not in ('pending_owner', 'confirmed', 'checked_in')
      or new.starts_at <> old.starts_at or new.ends_at <> old.ends_at or new.guest_count <> old.guest_count);
  end if;

  if v_recheck and new.status not in ('cancelled', 'expired', 'completed', 'no_show') then
    if v_unit.unit_status <> 'active' or v_unit.unit_deleted is not null then
      raise exception 'space unit is not bookable (status %)', v_unit.unit_status using errcode = '23514';
    end if;
    if v_unit.space_status <> 'published' or v_unit.space_deleted is not null then
      raise exception 'space is not published' using errcode = '23514';
    end if;
    if new.guest_count > v_unit.capacity then
      raise exception 'guest_count % exceeds unit capacity %', new.guest_count, v_unit.capacity using errcode = '23514';
    end if;
    if exists (select 1 from marketplace.space_availability_rules r where r.space_unit_id = new.space_unit_id)
       and not tstzrange(new.starts_at, new.ends_at, '[)') <@ marketplace.unit_open_windows(new.space_unit_id, new.starts_at, new.ends_at) then
      raise exception 'requested time is outside the unit''s opening hours' using errcode = '23514';
    end if;
    if exists (select 1 from marketplace.space_blackouts b
                where b.space_unit_id = new.space_unit_id
                  and tstzrange(b.starts_at, b.ends_at, '[)') && tstzrange(new.starts_at, new.ends_at, '[)')) then
      raise exception 'requested time overlaps a blackout period' using errcode = '23514';
    end if;
    -- Overlap with other holding bookings is enforced by the bookings_no_overlap exclusion constraint.
  end if;

  return new;
end;
$$;
create trigger a_guard before insert or update on marketplace.bookings
  for each row execute function private.bookings_guard();

create or replace function private.bookings_history()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if tg_op = 'INSERT' or new.status is distinct from old.status then
    insert into marketplace.booking_status_history (booking_id, from_status, to_status, actor_id, reason)
    values (new.id, case when tg_op = 'UPDATE' then old.status end, new.status, auth.uid(), new.status_reason);
  end if;
  return null;
end;
$$;
create trigger c_history after insert or update of status on marketplace.bookings
  for each row execute function private.bookings_history();

-- Scheduler entry point (pg_cron / worker, service_role): expire stale requests.
create or replace function marketplace.expire_stale_bookings()
returns int
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_count int;
begin
  update marketplace.bookings
     set status = 'expired', status_reason = 'auto-expired'
   where status in ('requested', 'pending_owner') and expires_at <= now();
  get diagnostics v_count = row_count;
  return v_count;
end;
$$;

select private.attach_audit('marketplace.spaces',        'space');
select private.attach_audit('marketplace.space_units',   'space_unit');
select private.attach_audit('marketplace.pricing_rules', 'pricing_rule');
select private.attach_audit('marketplace.bookings',      'booking');
