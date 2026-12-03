-- =============================================================================
-- 0300 PROJECTS
-- =============================================================================

create type projects.project_stage      as enum ('idea', 'validation', 'mvp', 'early_revenue', 'growth', 'scale');
create type projects.project_status     as enum ('draft', 'active', 'matched', 'in_progress', 'completed', 'cancelled');
create type projects.project_visibility as enum ('private', 'unlisted', 'public');
create type projects.role_commitment    as enum ('full_time', 'part_time', 'advisory', 'project_based');
create type projects.role_status        as enum ('draft', 'open', 'filled', 'closed');
create type projects.member_role        as enum ('owner', 'admin', 'member', 'observer');
create type projects.milestone_status   as enum ('planned', 'in_progress', 'done', 'missed', 'cancelled');

create table projects.projects (
  id             uuid primary key default private.uuid_generate_v7(),
  owner_user_id  uuid not null references identity.users (id),
  org_id         uuid references identity.organizations (id),
  title          text not null check (char_length(title) between 1 and 200),
  summary        text check (char_length(summary) <= 500),
  description    text,
  sector_id      uuid references identity.sectors (id),
  location_id    uuid references identity.locations (id),
  stage          projects.project_stage not null default 'idea',
  status         projects.project_status not null default 'draft',
  visibility     projects.project_visibility not null default 'private',
  currency       private.currency_code not null default 'AED',
  budget_min     private.money_amount,
  budget_max     private.money_amount,
  starts_on      date,
  ends_on        date,
  created_at     timestamptz not null default now(),
  updated_at     timestamptz not null default now(),
  version        int not null default 1,
  deleted_at     timestamptz,
  constraint projects_budget_chk check (budget_min is null or budget_max is null or budget_min <= budget_max),
  constraint projects_dates_chk  check (starts_on is null or ends_on is null or starts_on <= ends_on)
);
create index projects_owner_idx  on projects.projects (owner_user_id);
create index projects_org_idx    on projects.projects (org_id);
create index projects_listing_idx on projects.projects (status, sector_id, location_id) where deleted_at is null and visibility = 'public';
select private.attach_touch('projects.projects');
create trigger b_protect_columns before update on projects.projects
  for each row execute function private.protect_columns('owner_user_id');

create table projects.project_roles (
  id           uuid primary key default private.uuid_generate_v7(),
  project_id   uuid not null references projects.projects (id),
  title        text not null check (char_length(title) between 1 and 200),
  description  text,
  seats        int not null default 1 check (seats between 1 and 100),
  commitment   projects.role_commitment not null default 'part_time',
  equity_min   numeric(5, 2) check (equity_min between 0 and 100),
  equity_max   numeric(5, 2) check (equity_max between 0 and 100),
  status       projects.role_status not null default 'draft',
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now(),
  version      int not null default 1,
  constraint project_roles_equity_chk check (equity_min is null or equity_max is null or equity_min <= equity_max),
  constraint project_roles_id_project_uniq unique (id, project_id)   -- target for composite FKs
);
create index project_roles_project_idx on projects.project_roles (project_id);
select private.attach_touch('projects.project_roles');

create table projects.project_role_skills (
  role_id     uuid not null references projects.project_roles (id) on delete cascade,
  skill_id    uuid not null references identity.skills (id),
  weight      numeric(4, 3) not null default 1 check (weight > 0 and weight <= 1),
  created_at  timestamptz not null default now(),
  primary key (role_id, skill_id)
);
create index project_role_skills_skill_idx on projects.project_role_skills (skill_id);

create table projects.project_members (
  id           uuid primary key default private.uuid_generate_v7(),
  project_id   uuid not null references projects.projects (id),
  user_id      uuid not null references identity.users (id),
  role_id      uuid,
  member_role  projects.member_role not null default 'member',
  status       identity.membership_status not null default 'active',
  joined_at    timestamptz,
  left_at      timestamptz,
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now(),
  version      int not null default 1,
  constraint project_members_role_fk foreign key (role_id, project_id) references projects.project_roles (id, project_id),
  constraint project_members_left_chk check (left_at is null or joined_at is null or left_at >= joined_at)
);
create unique index project_members_one_live_uniq on projects.project_members (project_id, user_id)
  where status in ('invited', 'active');
create index project_members_user_idx on projects.project_members (user_id) where status = 'active';
create index project_members_role_idx on projects.project_members (role_id) where status = 'active';
select private.attach_touch('projects.project_members');

create table projects.project_milestones (
  id          uuid primary key default private.uuid_generate_v7(),
  project_id  uuid not null references projects.projects (id),
  title       text not null check (char_length(title) between 1 and 200),
  description text,
  due_at      timestamptz,
  status      projects.milestone_status not null default 'planned',
  completed_at timestamptz,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  version     int not null default 1
);
create index project_milestones_project_idx on projects.project_milestones (project_id, due_at);
select private.attach_touch('projects.project_milestones');

-- Immutable project timeline.
create table projects.project_events (
  id          uuid primary key default private.uuid_generate_v7(),
  project_id  uuid not null references projects.projects (id),
  event_type  text not null,
  payload     jsonb not null default '{}'::jsonb,
  actor_id    uuid references identity.users (id),
  created_at  timestamptz not null default now()
);
create index project_events_project_idx on projects.project_events (project_id, created_at desc);
select private.attach_append_only('projects.project_events');

-- -----------------------------------------------------------------------------
-- State machines
-- Project: draft -> active -> matched -> in_progress -> completed | cancelled
-- -----------------------------------------------------------------------------
insert into private.state_machine_transitions (machine, from_state, to_state) values
  ('project', null,          'draft'),
  ('project', 'draft',       'active'),
  ('project', 'active',      'matched'),
  ('project', 'matched',     'in_progress'),
  ('project', 'in_progress', 'completed'),
  ('project', 'draft',       'cancelled'),
  ('project', 'active',      'cancelled'),
  ('project', 'matched',     'cancelled'),
  ('project', 'in_progress', 'cancelled'),
  ('project_role', null,     'draft'),
  ('project_role', null,     'open'),
  ('project_role', 'draft',  'open'),
  ('project_role', 'open',   'filled'),
  ('project_role', 'open',   'closed'),
  ('project_role', 'filled', 'open'),
  ('project_role', 'filled', 'closed'),
  ('project_role', 'draft',  'closed');
select private.attach_state_machine('projects.projects', 'project');
select private.attach_state_machine('projects.project_roles', 'project_role');

-- -----------------------------------------------------------------------------
-- Membership helpers
-- -----------------------------------------------------------------------------
create or replace function private.is_project_member(p_project uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (select 1 from projects.project_members m
                  where m.project_id = p_project and m.user_id = auth.uid() and m.status = 'active')
$$;

create or replace function private.is_project_manager(p_project uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (select 1 from projects.projects p
                  where p.id = p_project and p.owner_user_id = auth.uid())
      or exists (select 1 from projects.project_members m
                  where m.project_id = p_project and m.user_id = auth.uid()
                    and m.status = 'active' and m.member_role in ('owner', 'admin'))
$$;

-- -----------------------------------------------------------------------------
-- Triggers
-- -----------------------------------------------------------------------------
create or replace function private.projects_before_insert()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
begin
  if not private.is_system_context() then
    new.owner_user_id := auth.uid();
    if new.org_id is not null and not private.is_org_member(new.org_id) then
      raise exception 'you are not an active member of organization %', new.org_id using errcode = '42501';
    end if;
  end if;
  return new;
end;
$$;
create trigger a_before_insert before insert on projects.projects
  for each row execute function private.projects_before_insert();

-- The owner is always an active member with member_role = owner.
create or replace function private.projects_after_write()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if tg_op = 'INSERT' then
    insert into projects.project_members (project_id, user_id, member_role, status, joined_at)
    values (new.id, new.owner_user_id, 'owner', 'active', now());
    insert into projects.project_events (project_id, event_type, payload, actor_id)
    values (new.id, 'project.created', jsonb_build_object('status', new.status), auth.uid());
  elsif new.status is distinct from old.status then
    insert into projects.project_events (project_id, event_type, payload, actor_id)
    values (new.id, 'project.status_changed', jsonb_build_object('from', old.status, 'to', new.status), auth.uid());
  end if;
  return null;
end;
$$;
create trigger c_after_write after insert or update of status on projects.projects
  for each row execute function private.projects_after_write();

create or replace function private.project_members_guard()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
begin
  if tg_op = 'INSERT' then
    if new.status = 'active' and new.joined_at is null then
      new.joined_at := now();
    end if;
    if not private.is_system_context() and not private.is_admin() and new.member_role = 'owner' then
      raise exception 'owner membership is managed by the platform' using errcode = '42501';
    end if;
    return new;
  end if;

  if new.project_id <> old.project_id or new.user_id <> old.user_id then
    raise exception 'project membership cannot be re-pointed' using errcode = '42501';
  end if;
  if old.member_role = 'owner' and (new.member_role <> 'owner' or new.status <> 'active')
     and not private.is_system_context() then
    raise exception 'the project owner membership cannot be changed directly' using errcode = '42501';
  end if;
  -- A plain member may only leave.
  if not private.is_system_context() and not private.is_admin()
     and not private.is_project_manager(new.project_id) then
    if new.user_id <> auth.uid() or new.status <> 'left' or new.member_role <> old.member_role or new.role_id is distinct from old.role_id then
      raise exception 'members may only leave a project' using errcode = '42501';
    end if;
  end if;
  if new.status in ('left', 'removed') and old.status not in ('left', 'removed') then
    new.left_at := coalesce(new.left_at, now());
  end if;
  if new.status = 'active' and old.status <> 'active' then
    new.joined_at := coalesce(new.joined_at, now());
  end if;
  return new;
end;
$$;
create trigger a_guard before insert or update on projects.project_members
  for each row execute function private.project_members_guard();

create or replace function private.project_members_after_write()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if tg_op = 'INSERT' and new.member_role = 'owner' then
    return null;  -- covered by project.created
  end if;
  if tg_op = 'INSERT' or new.status is distinct from old.status or new.member_role is distinct from old.member_role then
    insert into projects.project_events (project_id, event_type, payload, actor_id)
    values (new.project_id,
            case when tg_op = 'INSERT' then 'member.added' else 'member.changed' end,
            jsonb_build_object('user_id', new.user_id, 'role_id', new.role_id,
                               'member_role', new.member_role, 'status', new.status),
            auth.uid());
  end if;
  return null;
end;
$$;
create trigger c_after_write after insert or update on projects.project_members
  for each row execute function private.project_members_after_write();

create or replace function private.project_milestones_guard()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.status = 'done' and (tg_op = 'INSERT' or old.status <> 'done') then
    new.completed_at := coalesce(new.completed_at, now());
  elsif new.status <> 'done' then
    new.completed_at := null;
  end if;
  return new;
end;
$$;
create trigger a_guard before insert or update on projects.project_milestones
  for each row execute function private.project_milestones_guard();

select private.attach_audit('projects.projects',        'project');
select private.attach_audit('projects.project_roles',   'project_role');
select private.attach_audit('projects.project_members', 'project_member');
