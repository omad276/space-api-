-- =============================================================================
-- 0600 COLLABORATION: rooms, messages, tasks, documents, contributions
-- Rule: no room without an accepted match (project room) or a confirmed
-- booking (booking room).
-- =============================================================================

create type collaboration.room_type          as enum ('project', 'booking');
create type collaboration.room_status        as enum ('active', 'archived');
create type collaboration.room_member_role   as enum ('owner', 'moderator', 'member');
create type collaboration.task_status        as enum ('todo', 'in_progress', 'blocked', 'done', 'cancelled');
create type collaboration.task_priority      as enum ('low', 'medium', 'high', 'urgent');
create type collaboration.document_type      as enum ('general', 'plan', 'design', 'contract_draft', 'report', 'invoice', 'other');
create type collaboration.document_visibility as enum ('room', 'project', 'managers');
create type collaboration.contribution_type  as enum ('time', 'deliverable', 'capital', 'equipment', 'space', 'network', 'other');
create type collaboration.contribution_status as enum ('pending', 'approved', 'rejected');

create table collaboration.rooms (
  id          uuid primary key default private.uuid_generate_v7(),
  project_id  uuid references projects.projects (id),
  booking_id  uuid references marketplace.bookings (id),
  type        collaboration.room_type not null,
  name        text,
  status      collaboration.room_status not null default 'active',
  created_by  uuid references identity.users (id),
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  version     int not null default 1,
  constraint rooms_shape_chk check (
       (type = 'project' and project_id is not null and booking_id is null)
    or (type = 'booking' and booking_id is not null))
);
create unique index rooms_booking_uniq on collaboration.rooms (booking_id) where booking_id is not null;
create index rooms_project_idx on collaboration.rooms (project_id);
select private.attach_touch('collaboration.rooms');

create table collaboration.room_members (
  id          uuid primary key default private.uuid_generate_v7(),
  room_id     uuid not null references collaboration.rooms (id),
  user_id     uuid not null references identity.users (id),
  role        collaboration.room_member_role not null default 'member',
  status      identity.membership_status not null default 'active',
  last_read_at timestamptz,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  version     int not null default 1,
  constraint room_members_uniq unique (room_id, user_id)
);
create index room_members_user_idx on collaboration.room_members (user_id) where status = 'active';
select private.attach_touch('collaboration.room_members');

create table collaboration.messages (
  id           uuid primary key default private.uuid_generate_v7(),
  room_id      uuid not null references collaboration.rooms (id),
  sender_id    uuid not null references identity.users (id),
  body         text not null check (char_length(body) between 1 and 10000),
  attachments  jsonb not null default '[]'::jsonb check (jsonb_typeof(attachments) = 'array'),
  reply_to_id  uuid references collaboration.messages (id),
  edited_at    timestamptz,
  deleted_at   timestamptz,
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now(),
  version      int not null default 1
);
create index messages_room_idx on collaboration.messages (room_id, created_at desc);
select private.attach_touch('collaboration.messages');

create table collaboration.tasks (
  id           uuid primary key default private.uuid_generate_v7(),
  room_id      uuid references collaboration.rooms (id),
  project_id   uuid references projects.projects (id),
  title        text not null check (char_length(title) between 1 and 300),
  description  text,
  assignee_id  uuid references identity.users (id),
  created_by   uuid references identity.users (id),
  status       collaboration.task_status not null default 'todo',
  due_at       timestamptz,
  priority     collaboration.task_priority not null default 'medium',
  completed_at timestamptz,
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now(),
  version      int not null default 1,
  deleted_at   timestamptz,
  constraint tasks_scope_chk check (room_id is not null or project_id is not null)
);
create index tasks_room_idx     on collaboration.tasks (room_id, status);
create index tasks_project_idx  on collaboration.tasks (project_id, status);
create index tasks_assignee_idx on collaboration.tasks (assignee_id, status);
select private.attach_touch('collaboration.tasks');

create table collaboration.task_events (
  id          uuid primary key default private.uuid_generate_v7(),
  task_id     uuid not null references collaboration.tasks (id),
  actor_id    uuid references identity.users (id),
  event_type  text not null,
  payload     jsonb not null default '{}'::jsonb,
  created_at  timestamptz not null default now()
);
create index task_events_task_idx on collaboration.task_events (task_id, created_at);
select private.attach_append_only('collaboration.task_events');

-- NOTE: `revision` is the document's content revision (the spec's documents.version);
-- `version` is the optimistic-locking counter shared by every mutable table.
create table collaboration.documents (
  id           uuid primary key default private.uuid_generate_v7(),
  room_id      uuid references collaboration.rooms (id),
  project_id   uuid references projects.projects (id),
  uploader_id  uuid not null references identity.users (id),
  file_id      uuid not null references infra.files (id),
  title        text,
  type         collaboration.document_type not null default 'general',
  visibility   collaboration.document_visibility not null default 'room',
  revision     int not null default 1 check (revision > 0),
  supersedes_id uuid references collaboration.documents (id),
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now(),
  version      int not null default 1,
  deleted_at   timestamptz,
  constraint documents_scope_chk check (room_id is not null or project_id is not null),
  constraint documents_visibility_chk check (visibility <> 'room' or room_id is not null)
);
create index documents_room_idx    on collaboration.documents (room_id);
create index documents_project_idx on collaboration.documents (project_id);
create index documents_file_idx    on collaboration.documents (file_id);
select private.attach_touch('collaboration.documents');

create table collaboration.contributions (
  id           uuid primary key default private.uuid_generate_v7(),
  project_id   uuid not null references projects.projects (id),
  room_id      uuid references collaboration.rooms (id),
  user_id      uuid not null references identity.users (id),
  type         collaboration.contribution_type not null,
  quantity     numeric(14, 2) not null check (quantity > 0),
  unit         text not null,            -- hours, AED, items, sqm-days, ...
  description  text,
  occurred_at  timestamptz not null,
  status       collaboration.contribution_status not null default 'pending',
  verified_by  uuid references identity.users (id),
  verified_at  timestamptz,
  review_note  text,
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now(),
  version      int not null default 1,
  constraint contributions_verification_chk check (
       (status = 'pending' and verified_by is null and verified_at is null)
    or (status <> 'pending' and verified_at is not null))
);
create index contributions_project_idx on collaboration.contributions (project_id, status);
create index contributions_user_idx    on collaboration.contributions (user_id);
select private.attach_touch('collaboration.contributions');

-- -----------------------------------------------------------------------------
-- State machines
-- -----------------------------------------------------------------------------
insert into private.state_machine_transitions (machine, from_state, to_state) values
  ('room', null,       'active'),
  ('room', 'active',   'archived'),
  ('room', 'archived', 'active'),
  ('contribution', null,      'pending'),
  ('contribution', 'pending', 'approved'),
  ('contribution', 'pending', 'rejected');
select private.attach_state_machine('collaboration.rooms', 'room');
select private.attach_state_machine('collaboration.contributions', 'contribution');

-- -----------------------------------------------------------------------------
-- Helpers
-- -----------------------------------------------------------------------------
create or replace function private.is_room_member(p_room uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (select 1 from collaboration.room_members m
                  where m.room_id = p_room and m.user_id = auth.uid() and m.status = 'active')
$$;

create or replace function private.is_room_moderator(p_room uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (select 1 from collaboration.room_members m
                  where m.room_id = p_room and m.user_id = auth.uid() and m.status = 'active'
                    and m.role in ('owner', 'moderator'))
$$;

-- -----------------------------------------------------------------------------
-- Rooms: creation rule + automatic membership
-- -----------------------------------------------------------------------------
create or replace function private.rooms_guard()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_booking marketplace.bookings;
begin
  if tg_op = 'UPDATE' then
    if (new.type, new.project_id, new.booking_id) is distinct from (old.type, old.project_id, old.booking_id) then
      raise exception 'room scope is immutable' using errcode = '42501';
    end if;
    return new;
  end if;

  new.created_by := coalesce(auth.uid(), new.created_by);

  if new.type = 'project' then
    if not exists (select 1 from matching.match_candidates c
                    where c.project_id = new.project_id and c.status = 'accepted') then
      raise exception 'no room without an accepted match: project % has none', new.project_id
        using errcode = '23514';
    end if;
  else
    select * into v_booking from marketplace.bookings where id = new.booking_id;
    if v_booking.status not in ('confirmed', 'checked_in', 'completed') then
      raise exception 'no room without a confirmed booking: booking % is %', new.booking_id, v_booking.status
        using errcode = '23514';
    end if;
    new.project_id := v_booking.project_id;
  end if;
  return new;
end;
$$;
create trigger a_guard before insert or update on collaboration.rooms
  for each row execute function private.rooms_guard();

create or replace function private.rooms_seed_members()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if new.type = 'project' then
    insert into collaboration.room_members (room_id, user_id, role)
    select new.id, m.user_id,
           case when m.member_role in ('owner', 'admin') then 'owner'::collaboration.room_member_role
                else 'member'::collaboration.room_member_role end
      from projects.project_members m
     where m.project_id = new.project_id and m.status = 'active'
    on conflict (room_id, user_id) do nothing;
  else
    insert into collaboration.room_members (room_id, user_id, role)
    select new.id, x.user_id, x.role
      from marketplace.bookings b
      join marketplace.space_units u on u.id = b.space_unit_id
      join marketplace.spaces s on s.id = u.space_id
      cross join lateral (values (s.owner_user_id, 'owner'::collaboration.room_member_role),
                                 (b.requested_by,  'member'::collaboration.room_member_role)) as x(user_id, role)
     where b.id = new.booking_id
    on conflict (room_id, user_id) do nothing;
  end if;
  if new.created_by is not null then
    insert into collaboration.room_members (room_id, user_id, role)
    values (new.id, new.created_by, 'owner')
    on conflict (room_id, user_id) do nothing;
  end if;
  return null;
end;
$$;
create trigger c_seed_members after insert on collaboration.rooms
  for each row execute function private.rooms_seed_members();

-- Project membership changes flow into project rooms.
create or replace function private.project_members_sync_rooms()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if new.status = 'active' then
    insert into collaboration.room_members (room_id, user_id, role)
    select r.id, new.user_id, 'member'
      from collaboration.rooms r
     where r.project_id = new.project_id and r.type = 'project' and r.status = 'active'
    on conflict (room_id, user_id) do update set status = 'active'
      where collaboration.room_members.status <> 'active';
  elsif tg_op = 'UPDATE' and old.status = 'active' then
    update collaboration.room_members rm set status = 'removed'
      from collaboration.rooms r
     where rm.room_id = r.id and r.project_id = new.project_id and r.type = 'project'
       and rm.user_id = new.user_id and rm.status = 'active';
  end if;
  return null;
end;
$$;
create trigger d_sync_rooms after insert or update of status on projects.project_members
  for each row execute function private.project_members_sync_rooms();

create or replace function private.room_members_guard()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
begin
  if tg_op = 'UPDATE' and (new.room_id <> old.room_id or new.user_id <> old.user_id) then
    raise exception 'room membership cannot be re-pointed' using errcode = '42501';
  end if;
  if tg_op = 'UPDATE' and not private.is_system_context() and not private.is_admin()
     and not private.is_room_moderator(new.room_id) then
    -- a regular member may only update their own read marker or leave
    if new.user_id <> auth.uid() or new.role <> old.role or new.status not in (old.status, 'left') then
      raise exception 'members may only update their read marker or leave the room' using errcode = '42501';
    end if;
  end if;
  return new;
end;
$$;
create trigger a_guard before update on collaboration.room_members
  for each row execute function private.room_members_guard();

-- -----------------------------------------------------------------------------
-- Messages
-- -----------------------------------------------------------------------------
create or replace function private.is_room_active(p_room uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$ select exists (select 1 from collaboration.rooms r where r.id = p_room and r.status = 'active') $$;

create or replace function private.messages_guard()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
begin
  if tg_op = 'INSERT' then
    if not private.is_system_context() then
      new.sender_id := auth.uid();
      new.edited_at := null;
      new.deleted_at := null;
    end if;
    if not private.is_room_active(new.room_id) then
      raise exception 'room % is not active', new.room_id using errcode = '23514';
    end if;
    return new;
  end if;

  if new.room_id <> old.room_id or new.sender_id <> old.sender_id or new.created_at <> old.created_at then
    raise exception 'message routing fields are immutable' using errcode = '42501';
  end if;
  if old.deleted_at is not null then
    raise exception 'deleted messages cannot be changed' using errcode = '42501';
  end if;
  if new.body <> old.body or new.attachments <> old.attachments then
    new.edited_at := now();
  end if;
  return new;
end;
$$;
create trigger a_guard before insert or update on collaboration.messages
  for each row execute function private.messages_guard();

-- -----------------------------------------------------------------------------
-- Tasks + task events
-- -----------------------------------------------------------------------------
create or replace function private.tasks_guard()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if tg_op = 'INSERT' then
    new.created_by := coalesce(auth.uid(), new.created_by);
    if new.room_id is not null then
      select coalesce(new.project_id, r.project_id) into new.project_id from collaboration.rooms r where r.id = new.room_id;
    end if;
  end if;
  if new.assignee_id is not null and (tg_op = 'INSERT' or new.assignee_id is distinct from old.assignee_id) then
    if not (
         (new.room_id is not null and exists (select 1 from collaboration.room_members m
                                              where m.room_id = new.room_id and m.user_id = new.assignee_id and m.status = 'active'))
      or (new.project_id is not null and exists (select 1 from projects.project_members m
                                                 where m.project_id = new.project_id and m.user_id = new.assignee_id and m.status = 'active'))) then
      raise exception 'assignee must be an active member of the task''s room or project' using errcode = '23514';
    end if;
  end if;
  if new.status = 'done' and (tg_op = 'INSERT' or old.status <> 'done') then
    new.completed_at := now();
  elsif new.status <> 'done' then
    new.completed_at := null;
  end if;
  return new;
end;
$$;
create trigger a_guard before insert or update on collaboration.tasks
  for each row execute function private.tasks_guard();

create or replace function private.tasks_events()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if tg_op = 'INSERT' then
    insert into collaboration.task_events (task_id, actor_id, event_type, payload)
    values (new.id, auth.uid(), 'created', jsonb_build_object('status', new.status, 'assignee_id', new.assignee_id));
  else
    if new.status is distinct from old.status then
      insert into collaboration.task_events (task_id, actor_id, event_type, payload)
      values (new.id, auth.uid(), 'status_changed', jsonb_build_object('from', old.status, 'to', new.status));
    end if;
    if new.assignee_id is distinct from old.assignee_id then
      insert into collaboration.task_events (task_id, actor_id, event_type, payload)
      values (new.id, auth.uid(), 'assigned', jsonb_build_object('from', old.assignee_id, 'to', new.assignee_id));
    end if;
    if new.deleted_at is not null and old.deleted_at is null then
      insert into collaboration.task_events (task_id, actor_id, event_type) values (new.id, auth.uid(), 'deleted');
    end if;
  end if;
  return null;
end;
$$;
create trigger c_events after insert or update on collaboration.tasks
  for each row execute function private.tasks_events();

-- -----------------------------------------------------------------------------
-- Documents
-- -----------------------------------------------------------------------------
create or replace function private.documents_guard()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
begin
  if tg_op = 'INSERT' then
    if not private.is_system_context() then
      new.uploader_id := auth.uid();
      if not exists (select 1 from infra.files f where f.id = new.file_id and f.owner_id = auth.uid()) then
        raise exception 'you can only attach files you uploaded' using errcode = '42501';
      end if;
    end if;
    if new.supersedes_id is not null then
      select d.revision + 1 into new.revision from collaboration.documents d where d.id = new.supersedes_id;
    end if;
    return new;
  end if;
  if (new.file_id, new.uploader_id, new.revision, new.room_id, new.project_id)
     is distinct from (old.file_id, old.uploader_id, old.revision, old.room_id, old.project_id) then
    raise exception 'document content is immutable; upload a new revision (supersedes_id) instead' using errcode = '42501';
  end if;
  return new;
end;
$$;
create trigger a_guard before insert or update on collaboration.documents
  for each row execute function private.documents_guard();

-- -----------------------------------------------------------------------------
-- Contributions: approved only by an authorized party, frozen after approval
-- -----------------------------------------------------------------------------
create or replace function private.contributions_guard()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_system boolean := private.is_system_context();
begin
  if tg_op = 'DELETE' then
    if old.status = 'approved' then
      raise exception 'approved contributions cannot be deleted' using errcode = '42501';
    end if;
    return old;
  end if;

  if tg_op = 'INSERT' then
    if not v_system then
      new.user_id := auth.uid();
      new.status := 'pending';
      new.verified_by := null;
      new.verified_at := null;
    end if;
    if not exists (select 1 from projects.project_members m
                    where m.project_id = new.project_id and m.user_id = new.user_id and m.status = 'active') then
      raise exception 'contributor must be an active project member' using errcode = '23514';
    end if;
    return new;
  end if;

  -- UPDATE
  if old.status = 'approved' then
    raise exception 'approved contributions are immutable' using errcode = '42501';
  end if;
  if new.project_id <> old.project_id or new.user_id <> old.user_id then
    raise exception 'contribution owner and project are immutable' using errcode = '42501';
  end if;

  if new.status <> old.status then
    if not v_system then
      if not (private.is_project_manager(new.project_id) or private.is_admin()) then
        raise exception 'only a project manager can review contributions' using errcode = '42501';
      end if;
      if new.user_id = auth.uid() then
        raise exception 'contributors cannot approve their own contributions' using errcode = '42501';
      end if;
      new.verified_by := auth.uid();
    end if;
    if new.verified_by is null then
      raise exception 'verified_by is required to review a contribution' using errcode = '23514';
    end if;
    new.verified_at := now();
  elsif not v_system and old.user_id <> auth.uid() then
    raise exception 'only the contributor can edit a pending contribution' using errcode = '42501';
  end if;
  return new;
end;
$$;
create trigger a_guard before insert or update or delete on collaboration.contributions
  for each row execute function private.contributions_guard();

select private.attach_audit('collaboration.rooms',         'room');
select private.attach_audit('collaboration.room_members',  'room_member');
select private.attach_audit('collaboration.documents',     'document');
select private.attach_audit('collaboration.contributions', 'contribution');
