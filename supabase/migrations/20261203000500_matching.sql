-- =============================================================================
-- 0500 MATCHING
-- Flow: a match_run (algorithm or manual) proposes match_candidates for an
-- OPEN project_role. People act by inserting immutable match_decisions; a
-- trigger applies the decision to the candidate's state machine.
--   candidate user : interested | not_interested
--   project manager: accept     | reject
-- Accepting a candidate adds them to project_members, fills the role when its
-- seats are taken, and moves an `active` project to `matched`.
-- =============================================================================

create type matching.candidate_status as enum ('proposed', 'interested', 'accepted', 'rejected', 'expired');
create type matching.decision_type    as enum ('interested', 'not_interested', 'accept', 'reject');

create table matching.match_runs (
  id                 uuid primary key default private.uuid_generate_v7(),
  project_id         uuid not null references projects.projects (id),
  algorithm_version  text not null,
  parameters         jsonb not null default '{}'::jsonb,
  created_by         uuid references identity.users (id),   -- NULL = system/scheduled run
  created_at         timestamptz not null default now(),
  constraint match_runs_id_project_uniq unique (id, project_id)
);
create index match_runs_project_idx on matching.match_runs (project_id, created_at desc);

create table matching.match_candidates (
  id            uuid primary key default private.uuid_generate_v7(),
  match_run_id  uuid not null,
  project_id    uuid not null,
  role_id       uuid not null,
  user_id       uuid not null references identity.users (id),
  score         numeric(6, 5) not null check (score between 0 and 1),
  breakdown     jsonb not null default '{}'::jsonb,
  status        matching.candidate_status not null default 'proposed',
  expires_at    timestamptz not null default (now() + interval '14 days'),
  decided_at    timestamptz,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now(),
  version       int not null default 1,
  constraint match_candidates_run_fk  foreign key (match_run_id, project_id) references matching.match_runs (id, project_id),
  constraint match_candidates_role_fk foreign key (role_id, project_id) references projects.project_roles (id, project_id),
  constraint match_candidates_uniq unique (match_run_id, project_id, user_id)
);
create index match_candidates_user_idx    on matching.match_candidates (user_id, status);
create index match_candidates_project_idx on matching.match_candidates (project_id, status);
create index match_candidates_expiry_idx  on matching.match_candidates (expires_at) where status in ('proposed', 'interested');
-- a person can only be in one live negotiation per role
create unique index match_candidates_live_uniq on matching.match_candidates (role_id, user_id)
  where status in ('proposed', 'interested');
select private.attach_touch('matching.match_candidates');

create table matching.match_decisions (
  id            uuid primary key default private.uuid_generate_v7(),
  candidate_id  uuid not null references matching.match_candidates (id),
  actor_id      uuid references identity.users (id),     -- NULL = system
  decision      matching.decision_type not null,
  reason        text,
  created_at    timestamptz not null default now()
);
create index match_decisions_candidate_idx on matching.match_decisions (candidate_id, created_at);
select private.attach_append_only('matching.match_decisions');

create table matching.match_feedback (
  id            uuid primary key default private.uuid_generate_v7(),
  candidate_id  uuid not null references matching.match_candidates (id),
  actor_id      uuid not null references identity.users (id),
  rating        smallint not null check (rating between 1 and 5),
  comment       text,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now(),
  version       int not null default 1,
  constraint match_feedback_uniq unique (candidate_id, actor_id)
);
select private.attach_touch('matching.match_feedback');

-- -----------------------------------------------------------------------------
-- State machine: proposed -> interested -> accepted | rejected | expired
-- -----------------------------------------------------------------------------
insert into private.state_machine_transitions (machine, from_state, to_state) values
  ('match', null,         'proposed'),
  ('match', 'proposed',   'interested'),
  ('match', 'interested', 'accepted'),
  ('match', 'proposed',   'rejected'),
  ('match', 'interested', 'rejected'),
  ('match', 'proposed',   'expired'),
  ('match', 'interested', 'expired');
select private.attach_state_machine('matching.match_candidates', 'match');

-- -----------------------------------------------------------------------------
-- Rule: no match without an open project_role (and a live project)
-- -----------------------------------------------------------------------------
create or replace function private.match_candidates_guard()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_role_status    projects.role_status;
  v_project_status projects.project_status;
begin
  if tg_op = 'UPDATE' then
    if (new.match_run_id, new.project_id, new.role_id, new.user_id)
       is distinct from (old.match_run_id, old.project_id, old.role_id, old.user_id) then
      raise exception 'match candidate identity is immutable' using errcode = '42501';
    end if;
    if new.status <> old.status then
      new.decided_at := now();
    end if;
    if new.status <> 'accepted' then
      return new;
    end if;
  end if;

  select r.status into v_role_status from projects.project_roles r where r.id = new.role_id for share;
  select p.status into v_project_status from projects.projects p where p.id = new.project_id;

  if v_role_status is distinct from 'open' then
    raise exception 'no match without an open project role (role % is %)', new.role_id, v_role_status
      using errcode = '23514';
  end if;
  if v_project_status not in ('active', 'matched', 'in_progress') then
    raise exception 'project % is % and cannot take matches', new.project_id, v_project_status
      using errcode = '23514';
  end if;
  if tg_op = 'INSERT' and exists (
       select 1 from projects.project_members m
        where m.project_id = new.project_id and m.user_id = new.user_id and m.status = 'active') then
    raise exception 'user is already an active member of this project' using errcode = '23514';
  end if;
  return new;
end;
$$;
create trigger a_guard before insert or update on matching.match_candidates
  for each row execute function private.match_candidates_guard();

-- Acceptance side effects.
create or replace function private.match_candidates_after_accept()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_seats  int;
  v_filled int;
begin
  insert into projects.project_members (project_id, user_id, role_id, member_role, status, joined_at)
  values (new.project_id, new.user_id, new.role_id, 'member', 'active', now());

  select seats into v_seats from projects.project_roles where id = new.role_id;
  select count(*) into v_filled from projects.project_members
   where role_id = new.role_id and status = 'active';

  if v_filled >= v_seats then
    update projects.project_roles set status = 'filled' where id = new.role_id and status = 'open';
    -- other live candidates for the filled role lapse
    update matching.match_candidates set status = 'expired'
     where role_id = new.role_id and id <> new.id and status in ('proposed', 'interested');
  end if;

  update projects.projects set status = 'matched' where id = new.project_id and status = 'active';
  return null;
end;
$$;
create trigger c_after_accept after update of status on matching.match_candidates
  for each row when (new.status = 'accepted' and old.status <> 'accepted')
  execute function private.match_candidates_after_accept();

-- -----------------------------------------------------------------------------
-- Decisions drive the candidate state machine
-- -----------------------------------------------------------------------------
create or replace function private.match_decisions_before_insert()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
begin
  if not private.is_system_context() then
    new.actor_id := auth.uid();
  end if;
  return new;
end;
$$;
create trigger a_set_actor before insert on matching.match_decisions
  for each row execute function private.match_decisions_before_insert();

create or replace function private.match_decisions_apply()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  c          matching.match_candidates;
  v_is_cand  boolean;
  v_is_mgr   boolean;
  v_target   matching.candidate_status;
begin
  select * into c from matching.match_candidates where id = new.candidate_id for update;

  if c.expires_at <= now() and c.status in ('proposed', 'interested') then
    raise exception 'match candidate % has expired', c.id using errcode = '23514';
  end if;

  v_is_cand := new.actor_id = c.user_id;
  v_is_mgr  := new.actor_id is not null and exists (
                 select 1 from projects.projects p where p.id = c.project_id and p.owner_user_id = new.actor_id
                 union all
                 select 1 from projects.project_members m
                  where m.project_id = c.project_id and m.user_id = new.actor_id
                    and m.status = 'active' and m.member_role in ('owner', 'admin'));

  if new.decision in ('interested', 'not_interested') and not (v_is_cand or new.actor_id is null) then
    raise exception 'only the candidate can express interest' using errcode = '42501';
  end if;
  if new.decision in ('accept', 'reject') and not (v_is_mgr or new.actor_id is null) then
    raise exception 'only a project manager can accept or reject a candidate' using errcode = '42501';
  end if;

  v_target := case new.decision
                when 'interested'     then 'interested'
                when 'not_interested' then 'rejected'
                when 'accept'         then 'accepted'
                when 'reject'         then 'rejected'
              end;

  update matching.match_candidates set status = v_target where id = c.id;   -- state machine validates
  return null;
end;
$$;
create trigger c_apply after insert on matching.match_decisions
  for each row execute function private.match_decisions_apply();

-- Scheduler entry point: lapse old candidates.
create or replace function matching.expire_stale_candidates()
returns int
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_count int;
begin
  update matching.match_candidates set status = 'expired'
   where status in ('proposed', 'interested') and expires_at <= now();
  get diagnostics v_count = row_count;
  return v_count;
end;
$$;

create or replace function private.is_match_candidate_for(p_project uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (select 1 from matching.match_candidates c
                  where c.project_id = p_project and c.user_id = auth.uid()
                    and c.status in ('proposed', 'interested', 'accepted'))
$$;

select private.attach_audit('matching.match_runs',       'match_run');
select private.attach_audit('matching.match_candidates', 'match');
select private.attach_audit('matching.match_decisions',  'match_decision');
