-- =============================================================================
-- 0800 TRUST: reviews, review dimensions, reports
-- A review requires a real relationship with its subject:
--   space        -> author completed a booking at that space
--   organization -> author completed a booking at one of its spaces, or was a member of one of its projects
--   project      -> author is/was a project member
--   user         -> author shared a project with them, or a completed booking (guest <-> host)
-- =============================================================================

create type trust.review_subject as enum ('space', 'user', 'project', 'organization');
create type trust.review_status  as enum ('published', 'hidden', 'removed');
create type trust.report_subject as enum ('user', 'space', 'project', 'organization', 'message', 'review', 'document');
create type trust.report_reason  as enum ('spam', 'fraud', 'harassment', 'inappropriate', 'misleading', 'safety', 'ip_violation', 'other');
create type trust.report_status  as enum ('open', 'reviewing', 'actioned', 'dismissed');

create table trust.reviews (
  id            uuid primary key default private.uuid_generate_v7(),
  subject_type  trust.review_subject not null,
  subject_id    uuid not null,
  author_id     uuid not null references identity.users (id),
  booking_id    uuid references marketplace.bookings (id),   -- optional context
  project_id    uuid references projects.projects (id),      -- optional context
  rating        smallint not null check (rating between 1 and 5),
  comment       text check (char_length(comment) <= 5000),
  status        trust.review_status not null default 'published',
  moderated_by  uuid references identity.users (id),
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now(),
  version       int not null default 1,
  deleted_at    timestamptz,
  constraint reviews_one_per_author_uniq unique (subject_type, subject_id, author_id)
);
create index reviews_subject_idx on trust.reviews (subject_type, subject_id) where status = 'published';
create index reviews_author_idx  on trust.reviews (author_id);
select private.attach_touch('trust.reviews');

create table trust.review_dimensions (
  review_id   uuid not null references trust.reviews (id) on delete cascade,
  dimension   text not null check (dimension ~ '^[a-z_]+$'),   -- cleanliness, communication, value, accuracy, reliability, skill ...
  score       smallint not null check (score between 1 and 5),
  created_at  timestamptz not null default now(),
  primary key (review_id, dimension)
);

create table trust.reports (
  id            uuid primary key default private.uuid_generate_v7(),
  reporter_id   uuid not null references identity.users (id),
  subject_type  trust.report_subject not null,
  subject_id    uuid not null,
  reason        trust.report_reason not null,
  details       text,
  status        trust.report_status not null default 'open',
  handled_by    uuid references identity.users (id),
  handled_at    timestamptz,
  resolution    text,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now(),
  version       int not null default 1
);
create index reports_subject_idx on trust.reports (subject_type, subject_id);
create index reports_queue_idx   on trust.reports (status, created_at) where status in ('open', 'reviewing');
create unique index reports_one_open_per_reporter on trust.reports (reporter_id, subject_type, subject_id) where status in ('open', 'reviewing');
select private.attach_touch('trust.reports');

insert into private.state_machine_transitions (machine, from_state, to_state) values
  ('review', null,        'published'),
  ('review', 'published', 'hidden'),
  ('review', 'hidden',    'published'),
  ('review', 'published', 'removed'),
  ('review', 'hidden',    'removed'),
  ('report', null,        'open'),
  ('report', 'open',      'reviewing'),
  ('report', 'open',      'dismissed'),
  ('report', 'reviewing', 'actioned'),
  ('report', 'reviewing', 'dismissed');
select private.attach_state_machine('trust.reviews', 'review');
select private.attach_state_machine('trust.reports', 'report');

-- -----------------------------------------------------------------------------
-- Review eligibility
-- -----------------------------------------------------------------------------
create or replace function private.can_review(p_author uuid, p_type trust.review_subject, p_subject uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select case p_type
    when 'space' then exists (
      select 1 from marketplace.bookings b join marketplace.space_units u on u.id = b.space_unit_id
       where u.space_id = p_subject and b.requested_by = p_author and b.status = 'completed')
    when 'organization' then exists (
      select 1 from marketplace.bookings b
        join marketplace.space_units u on u.id = b.space_unit_id
        join marketplace.spaces s on s.id = u.space_id
       where s.org_id = p_subject and b.requested_by = p_author and b.status = 'completed')
      or exists (
      select 1 from projects.projects p join projects.project_members m on m.project_id = p.id
       where p.org_id = p_subject and m.user_id = p_author and m.status in ('active', 'left'))
    when 'project' then exists (
      select 1 from projects.project_members m
       where m.project_id = p_subject and m.user_id = p_author and m.status in ('active', 'left')
         and m.member_role <> 'owner')
    when 'user' then p_author <> p_subject and (
      exists (
        select 1 from projects.project_members a join projects.project_members b on a.project_id = b.project_id
         where a.user_id = p_author and b.user_id = p_subject
           and a.status in ('active', 'left') and b.status in ('active', 'left'))
      or exists (
        select 1 from marketplace.bookings bk
          join marketplace.space_units u on u.id = bk.space_unit_id
          join marketplace.spaces s on s.id = u.space_id
         where bk.status = 'completed'
           and ((bk.requested_by = p_author and s.owner_user_id = p_subject)
             or (bk.requested_by = p_subject and s.owner_user_id = p_author))))
  end
$$;

create or replace function private.reviews_guard()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
begin
  if tg_op = 'INSERT' then
    if not private.is_system_context() then
      new.author_id := auth.uid();
      new.status := 'published';
      new.moderated_by := null;
      if not private.can_review(new.author_id, new.subject_type, new.subject_id) then
        raise exception 'you have no completed relationship with this % to review', new.subject_type
          using errcode = '42501';
      end if;
    end if;
    return new;
  end if;

  if (new.subject_type, new.subject_id, new.author_id) is distinct from (old.subject_type, old.subject_id, old.author_id) then
    raise exception 'review subject and author are immutable' using errcode = '42501';
  end if;
  if new.status <> old.status then
    if not private.is_system_context() and not private.is_moderator() then
      raise exception 'only moderators can change review visibility' using errcode = '42501';
    end if;
    new.moderated_by := auth.uid();
  elsif not private.is_system_context() and not private.is_moderator() and old.author_id <> auth.uid() then
    raise exception 'only the author can edit a review' using errcode = '42501';
  end if;
  return new;
end;
$$;
create trigger a_guard before insert or update on trust.reviews
  for each row execute function private.reviews_guard();

create or replace function private.reports_guard()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
begin
  if tg_op = 'INSERT' then
    if not private.is_system_context() then
      new.reporter_id := auth.uid();
      new.status := 'open';
      new.handled_by := null;
      new.handled_at := null;
      new.resolution := null;
    end if;
    return new;
  end if;
  if not private.is_system_context() and not private.is_moderator() then
    raise exception 'only moderators can handle reports' using errcode = '42501';
  end if;
  if (new.reporter_id, new.subject_type, new.subject_id) is distinct from (old.reporter_id, old.subject_type, old.subject_id) then
    raise exception 'report subject is immutable' using errcode = '42501';
  end if;
  if new.status <> old.status then
    new.handled_by := coalesce(auth.uid(), new.handled_by);
    new.handled_at := now();
  end if;
  return new;
end;
$$;
create trigger a_guard before insert or update on trust.reports
  for each row execute function private.reports_guard();

-- Used by legal.disputes (defined here because it needs trust.reviews).
create or replace function private.can_access_dispute_subject(p_type legal.dispute_subject, p_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select case p_type
    when 'booking'      then private.is_booking_party(p_id)
    when 'project'      then private.is_project_member(p_id)
    when 'agreement'    then private.can_view_agreement(p_id)
    when 'contribution' then exists (select 1 from collaboration.contributions c
                                      where c.id = p_id and (c.user_id = auth.uid() or private.is_project_member(c.project_id)))
    when 'review'       then exists (select 1 from trust.reviews r
                                      where r.id = p_id and (r.author_id = auth.uid() or (r.subject_type = 'user' and r.subject_id = auth.uid())))
  end
$$;

select private.attach_audit('trust.reviews', 'review');
select private.attach_audit('trust.reports', 'report');
