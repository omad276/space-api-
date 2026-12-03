-- =============================================================================
-- 0200 IDENTITY
-- users, profiles, identities, verifications, skills, sectors, organizations,
-- locations, platform roles (admin) and the auth.users -> identity.users bridge.
-- =============================================================================

create type identity.user_status         as enum ('active', 'suspended', 'deactivated');
create type identity.platform_role       as enum ('admin', 'moderator', 'support');
create type identity.skill_level         as enum ('beginner', 'intermediate', 'advanced', 'expert');
create type identity.org_type            as enum ('company', 'sole_proprietorship', 'freelancer', 'government', 'ngo', 'academic', 'other');
create type identity.org_status          as enum ('pending', 'verified', 'suspended', 'closed');
create type identity.org_member_role     as enum ('owner', 'admin', 'manager', 'member');
create type identity.membership_status   as enum ('invited', 'active', 'suspended', 'left', 'removed');
create type identity.location_kind       as enum ('country', 'city', 'district');
create type identity.verification_subject as enum ('user', 'organization', 'space');
create type identity.verification_type   as enum ('email', 'phone', 'identity_document', 'business_license', 'address', 'ownership', 'professional_credential');
create type identity.verification_status as enum ('pending', 'approved', 'rejected', 'revoked');

-- -----------------------------------------------------------------------------
-- locations: country > city > district hierarchy. Profiles reference a city,
-- spaces/projects reference any level. Multi-city expansion = new rows only.
-- -----------------------------------------------------------------------------
create table identity.locations (
  id          uuid primary key default private.uuid_generate_v7(),
  parent_id   uuid references identity.locations (id),
  kind        identity.location_kind not null,
  slug        text not null,
  country     text not null check (country ~ '^[A-Z]{2}$'),  -- ISO 3166-1 alpha-2
  city        text,
  district    text,
  name_ar     text,
  name_en     text not null,
  lat         double precision check (lat between -90 and 90),
  lng         double precision check (lng between -180 and 180),
  geohash     text,
  timezone    private.timezone_name,
  is_active   boolean not null default true,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  version     int not null default 1,
  constraint locations_slug_uniq unique (slug),
  constraint locations_shape_chk check (
       (kind = 'country'  and city is null and district is null and parent_id is null)
    or (kind = 'city'     and city is not null and district is null and parent_id is not null)
    or (kind = 'district' and city is not null and district is not null and parent_id is not null)),
  constraint locations_latlng_pair_chk check ((lat is null) = (lng is null))
);
create index locations_parent_idx  on identity.locations (parent_id);
create index locations_geohash_idx on identity.locations (geohash text_pattern_ops);
select private.attach_touch('identity.locations');

create or replace function private.locations_set_geohash()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  new.geohash := case when new.lat is null then null else private.geohash_encode(new.lat, new.lng, 9) end;
  return new;
end;
$$;
create trigger b_set_geohash before insert or update of lat, lng on identity.locations
  for each row execute function private.locations_set_geohash();

-- -----------------------------------------------------------------------------
-- users: 1:1 with auth.users (same id). Created by trigger on auth.users.
-- -----------------------------------------------------------------------------
create table identity.users (
  id            uuid primary key,   -- = auth.users.id (FK added below when auth schema exists)
  email         text,
  phone         text,
  status        identity.user_status not null default 'active',
  last_seen_at  timestamptz,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now(),
  version       int not null default 1,
  deleted_at    timestamptz,
  constraint users_email_format_chk check (email is null or email ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$')
);
create unique index users_email_uniq on identity.users (lower(email)) where email is not null and deleted_at is null;
create unique index users_phone_uniq on identity.users (phone) where phone is not null and deleted_at is null;
select private.attach_touch('identity.users');

-- Platform-level roles. "admin" sees everything (see RLS migration).
create table identity.platform_roles (
  user_id     uuid not null references identity.users (id),
  role        identity.platform_role not null,
  granted_by  uuid references identity.users (id),
  granted_at  timestamptz not null default now(),
  primary key (user_id, role)
);

create or replace function private.has_platform_role(p_role identity.platform_role)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1
      from identity.platform_roles r
      join identity.users u on u.id = r.user_id
     where r.user_id = auth.uid()
       and r.role = p_role
       and u.status = 'active'
       and u.deleted_at is null)
$$;

create or replace function private.is_admin()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$ select private.has_platform_role('admin') $$;

create or replace function private.is_moderator()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$ select private.has_platform_role('admin') or private.has_platform_role('moderator') $$;

-- Now that private.is_admin exists, wire infra FKs to users.
alter table infra.files         add constraint files_owner_fk         foreign key (owner_id) references identity.users (id);
alter table infra.notifications add constraint notifications_user_fk foreign key (user_id)  references identity.users (id);

create table identity.profiles (
  user_id         uuid primary key references identity.users (id),
  display_name    text not null check (char_length(display_name) between 1 and 120),
  headline        text check (char_length(headline) <= 200),
  bio             text check (char_length(bio) <= 5000),
  city_id         uuid references identity.locations (id),
  avatar_file_id  uuid references infra.files (id),
  locale          text not null default 'en' check (locale in ('en', 'ar')),
  timezone        private.timezone_name not null default 'Asia/Dubai',
  is_public       boolean not null default true,
  created_at      timestamptz not null default now(),
  updated_at      timestamptz not null default now(),
  version         int not null default 1,
  deleted_at      timestamptz
);
create index profiles_city_idx on identity.profiles (city_id);
select private.attach_touch('identity.profiles');

create table identity.user_identities (
  id                uuid primary key default private.uuid_generate_v7(),
  user_id           uuid not null references identity.users (id),
  provider          text not null,     -- email | phone | google | apple | uae_pass | ...
  provider_subject  text not null,
  verified_at       timestamptz,
  created_at        timestamptz not null default now(),
  updated_at        timestamptz not null default now(),
  version           int not null default 1,
  constraint user_identities_provider_subject_uniq unique (provider, provider_subject)
);
create index user_identities_user_idx on identity.user_identities (user_id);
select private.attach_touch('identity.user_identities');

-- -----------------------------------------------------------------------------
-- Reference taxonomies
-- -----------------------------------------------------------------------------
create table identity.sectors (
  id          uuid primary key default private.uuid_generate_v7(),
  slug        text not null unique check (slug ~ '^[a-z0-9_-]+$'),
  name_ar     text not null,
  name_en     text not null,
  is_active   boolean not null default true,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  version     int not null default 1
);
select private.attach_touch('identity.sectors');

create table identity.skills (
  id          uuid primary key default private.uuid_generate_v7(),
  slug        text not null unique check (slug ~ '^[a-z0-9_-]+$'),
  name_ar     text not null,
  name_en     text not null,
  category    text not null,
  is_active   boolean not null default true,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  version     int not null default 1
);
create index skills_category_idx on identity.skills (category);
select private.attach_touch('identity.skills');

create table identity.user_skills (
  user_id     uuid not null references identity.users (id),
  skill_id    uuid not null references identity.skills (id),
  level       identity.skill_level not null default 'intermediate',
  verified    boolean not null default false,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  version     int not null default 1,
  primary key (user_id, skill_id)
);
create index user_skills_skill_idx on identity.user_skills (skill_id);
select private.attach_touch('identity.user_skills');
create trigger b_protect_columns before update on identity.user_skills
  for each row execute function private.protect_columns('verified', 'user_id', 'skill_id');

create table identity.user_sectors (
  user_id     uuid not null references identity.users (id),
  sector_id   uuid not null references identity.sectors (id),
  created_at  timestamptz not null default now(),
  primary key (user_id, sector_id)
);
create index user_sectors_sector_idx on identity.user_sectors (sector_id);

-- -----------------------------------------------------------------------------
-- Organizations
-- -----------------------------------------------------------------------------
create table identity.organizations (
  id           uuid primary key default private.uuid_generate_v7(),
  name         text not null check (char_length(name) between 1 and 200),
  type         identity.org_type not null,
  license_no   text,
  status       identity.org_status not null default 'pending',
  location_id  uuid references identity.locations (id),
  created_by   uuid not null references identity.users (id),
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now(),
  version      int not null default 1,
  deleted_at   timestamptz
);
create unique index organizations_license_uniq on identity.organizations (license_no) where license_no is not null and deleted_at is null;
select private.attach_touch('identity.organizations');
create trigger b_protect_columns before update on identity.organizations
  for each row execute function private.protect_columns('status', 'created_by');

create table identity.org_members (
  id          uuid primary key default private.uuid_generate_v7(),
  org_id      uuid not null references identity.organizations (id),
  user_id     uuid not null references identity.users (id),
  role        identity.org_member_role not null default 'member',
  status      identity.membership_status not null default 'invited',
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  version     int not null default 1,
  constraint org_members_uniq unique (org_id, user_id)
);
create index org_members_user_idx on identity.org_members (user_id);
select private.attach_touch('identity.org_members');

-- -----------------------------------------------------------------------------
-- Verifications (polymorphic subject)
-- -----------------------------------------------------------------------------
create table identity.verifications (
  id                uuid primary key default private.uuid_generate_v7(),
  subject_type      identity.verification_subject not null,
  subject_id        uuid not null,
  type              identity.verification_type not null,
  status            identity.verification_status not null default 'pending',
  evidence_file_id  uuid references infra.files (id),
  submitted_by      uuid not null references identity.users (id),
  reviewed_by       uuid references identity.users (id),
  reviewed_at       timestamptz,
  review_note       text,
  expires_at        timestamptz,
  created_at        timestamptz not null default now(),
  updated_at        timestamptz not null default now(),
  version           int not null default 1,
  constraint verifications_review_chk check ((status = 'pending') = (reviewed_at is null))
);
create index verifications_subject_idx on identity.verifications (subject_type, subject_id);
create unique index verifications_one_pending_uniq on identity.verifications (subject_type, subject_id, type) where status = 'pending';
select private.attach_touch('identity.verifications');

-- -----------------------------------------------------------------------------
-- State machine: verification
-- -----------------------------------------------------------------------------
insert into private.state_machine_transitions (machine, from_state, to_state) values
  ('verification', null,       'pending'),
  ('verification', 'pending',  'approved'),
  ('verification', 'pending',  'rejected'),
  ('verification', 'approved', 'revoked');
select private.attach_state_machine('identity.verifications', 'verification');

-- -----------------------------------------------------------------------------
-- Membership helpers used by RLS and triggers (SECURITY DEFINER => no RLS recursion)
-- -----------------------------------------------------------------------------
create or replace function private.is_org_member(p_org uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (select 1 from identity.org_members m
                  where m.org_id = p_org and m.user_id = auth.uid() and m.status = 'active')
$$;

create or replace function private.is_org_manager(p_org uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (select 1 from identity.org_members m
                  where m.org_id = p_org and m.user_id = auth.uid() and m.status = 'active'
                    and m.role in ('owner', 'admin', 'manager'))
$$;

-- Creator of an organization becomes its active owner.
create or replace function private.organizations_after_insert()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  insert into identity.org_members (org_id, user_id, role, status)
  values (new.id, new.created_by, 'owner', 'active');
  return null;
end;
$$;
create trigger c_add_owner after insert on identity.organizations
  for each row execute function private.organizations_after_insert();

create or replace function private.organizations_before_insert()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
begin
  if not private.is_system_context() then
    new.created_by := auth.uid();
    if not private.is_admin() then
      new.status := 'pending';
    end if;
  end if;
  return new;
end;
$$;
create trigger a_before_insert before insert on identity.organizations
  for each row execute function private.organizations_before_insert();

-- Org members: only org managers (or the system) may change roles; an owner row must always exist.
create or replace function private.org_members_guard()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
begin
  if tg_op = 'UPDATE' and old.role = 'owner' and (new.role <> 'owner' or new.status <> 'active') then
    if not exists (select 1 from identity.org_members m
                    where m.org_id = old.org_id and m.id <> old.id and m.role = 'owner' and m.status = 'active') then
      raise exception 'organization must keep at least one active owner' using errcode = '23514';
    end if;
  end if;
  if tg_op = 'UPDATE' and (new.org_id <> old.org_id or new.user_id <> old.user_id) then
    raise exception 'org membership cannot be re-pointed' using errcode = '42501';
  end if;
  -- A user may accept/leave their own invitation but not promote themselves.
  if tg_op = 'UPDATE' and not private.is_system_context() and not private.is_admin()
     and new.user_id = auth.uid() and not private.is_org_manager(new.org_id) then
    if new.role <> old.role or new.status not in ('active', 'left') or old.status not in ('invited', 'active') then
      raise exception 'members may only accept or leave their own membership' using errcode = '42501';
    end if;
  end if;
  return new;
end;
$$;
create trigger b_guard before update on identity.org_members
  for each row execute function private.org_members_guard();

-- Verifications: submitter is the caller; review fields are set by the reviewer.
create or replace function private.verifications_guard()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
begin
  if tg_op = 'INSERT' then
    if not private.is_system_context() then
      new.submitted_by := auth.uid();
      new.status := 'pending';
      new.reviewed_by := null;
      new.reviewed_at := null;
    end if;
    return new;
  end if;

  if new.subject_type <> old.subject_type or new.subject_id <> old.subject_id or new.type <> old.type
     or new.submitted_by <> old.submitted_by then
    raise exception 'verification subject is immutable' using errcode = '42501';
  end if;

  if new.status <> old.status then
    if not private.is_system_context() and not private.is_admin() then
      raise exception 'only platform admins can review verifications' using errcode = '42501';
    end if;
    new.reviewed_by := coalesce(auth.uid(), new.reviewed_by);
    new.reviewed_at := now();
  end if;
  return new;
end;
$$;
create trigger a_guard before insert or update on identity.verifications
  for each row execute function private.verifications_guard();

-- users: status is platform-controlled; email mirrors auth.users.
create trigger b_protect_columns before update on identity.users
  for each row execute function private.protect_columns('id', 'status', 'email', 'phone', 'deleted_at');

-- -----------------------------------------------------------------------------
-- auth.users -> identity.users + identity.profiles
-- -----------------------------------------------------------------------------
create or replace function private.handle_auth_user_change()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if tg_op = 'INSERT' then
    insert into identity.users (id, email, phone)
    values (new.id, new.email, nullif(new.phone, ''))
    on conflict (id) do nothing;

    insert into identity.profiles (user_id, display_name)
    values (new.id,
            coalesce(nullif(new.raw_user_meta_data ->> 'display_name', ''),
                     nullif(new.raw_user_meta_data ->> 'full_name', ''),
                     split_part(coalesce(new.email, 'user'), '@', 1)))
    on conflict (user_id) do nothing;
  else
    update identity.users u
       set email = new.email, phone = nullif(new.phone, '')
     where u.id = new.id
       and (u.email is distinct from new.email or u.phone is distinct from nullif(new.phone, ''));
  end if;
  return null;
end;
$$;

do $$
begin
  if to_regclass('auth.users') is not null then
    alter table identity.users
      add constraint users_auth_fk foreign key (id) references auth.users (id);
    create trigger on_auth_user_created after insert on auth.users
      for each row execute function private.handle_auth_user_change();
    create trigger on_auth_user_updated after update of email, phone on auth.users
      for each row execute function private.handle_auth_user_change();
  else
    raise notice 'auth.users not found: skipping auth bridge (non-Supabase database)';
  end if;
end $$;

-- -----------------------------------------------------------------------------
-- Audit wiring for identity
-- -----------------------------------------------------------------------------
select private.attach_audit('identity.users',          'user');
select private.attach_audit('identity.platform_roles', 'platform_role', 'user_id', 'role');
select private.attach_audit('identity.organizations',  'organization');
select private.attach_audit('identity.org_members',    'org_member');
select private.attach_audit('identity.verifications',  'verification');
select private.attach_audit('identity.user_identities','user_identity');
