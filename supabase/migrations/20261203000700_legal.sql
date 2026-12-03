-- =============================================================================
-- 0700 LEGAL: agreements, immutable versions, parties, signatures, consents, disputes
-- Rules:
--   * agreement_versions are frozen at insert (content hash computed by the DB)
--     and reject UPDATE / DELETE / TRUNCATE.
--   * a signature is only possible on the agreement's current frozen version,
--     while the agreement is pending_signature, by a listed party.
--   * when every required party has signed, the agreement becomes active.
-- =============================================================================

create type legal.agreement_type    as enum ('partnership', 'nda', 'space_rental', 'service', 'equity', 'other');
create type legal.agreement_status  as enum ('draft', 'pending_signature', 'active', 'terminated', 'expired');
create type legal.party_role        as enum ('owner', 'partner', 'space_owner', 'guest', 'witness', 'other');
create type legal.signature_method  as enum ('click_wrap', 'typed_name', 'drawn', 'otp', 'external_provider');
create type legal.consent_type      as enum ('terms_of_service', 'privacy_policy', 'marketing', 'data_processing', 'cookies', 'matching_profile');
create type legal.dispute_subject   as enum ('booking', 'project', 'agreement', 'contribution', 'review');
create type legal.dispute_status    as enum ('open', 'under_review', 'resolved', 'dismissed', 'withdrawn');

create table legal.agreements (
  id                  uuid primary key default private.uuid_generate_v7(),
  project_id          uuid references projects.projects (id),
  booking_id          uuid references marketplace.bookings (id),
  type                legal.agreement_type not null,
  title               text,
  status              legal.agreement_status not null default 'draft',
  current_version_id  uuid,
  created_by          uuid references identity.users (id),
  effective_at        timestamptz,
  expires_at          timestamptz,
  terminated_at       timestamptz,
  created_at          timestamptz not null default now(),
  updated_at          timestamptz not null default now(),
  version             int not null default 1,
  constraint agreements_scope_chk check (project_id is not null or booking_id is not null)
);
create index agreements_project_idx on legal.agreements (project_id);
create index agreements_booking_idx on legal.agreements (booking_id);
select private.attach_touch('legal.agreements');

create table legal.agreement_versions (
  id             uuid primary key default private.uuid_generate_v7(),
  agreement_id   uuid not null references legal.agreements (id),
  version        int not null check (version > 0),   -- document version number (immutable table: no optimistic lock column)
  content_json   jsonb not null,
  content_hash   text not null,                       -- sha256 hex of content_json::text, computed by the DB
  created_by     uuid references identity.users (id),
  created_at     timestamptz not null default now(),
  constraint agreement_versions_number_uniq unique (agreement_id, version),
  constraint agreement_versions_id_agreement_uniq unique (id, agreement_id)
);
select private.attach_append_only('legal.agreement_versions');

alter table legal.agreements
  add constraint agreements_current_version_fk
  foreign key (current_version_id, id) references legal.agreement_versions (id, agreement_id)
  deferrable initially deferred;

create table legal.agreement_parties (
  id            uuid primary key default private.uuid_generate_v7(),
  agreement_id  uuid not null references legal.agreements (id),
  user_id       uuid not null references identity.users (id),
  org_id        uuid references identity.organizations (id),   -- signing on behalf of
  role          legal.party_role not null default 'partner',
  required      boolean not null default true,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now(),
  version       int not null default 1,
  constraint agreement_parties_uniq unique (agreement_id, user_id)
);
create index agreement_parties_user_idx on legal.agreement_parties (user_id);
select private.attach_touch('legal.agreement_parties');

create table legal.signatures (
  id                    uuid primary key default private.uuid_generate_v7(),
  agreement_version_id  uuid not null references legal.agreement_versions (id),
  user_id               uuid not null references identity.users (id),
  method                legal.signature_method not null,
  signed_at             timestamptz not null default now(),
  ip                    inet,
  evidence              jsonb not null default '{}'::jsonb,   -- user agent, OTP ref, provider envelope id, ...
  content_hash          text not null,                        -- copy of the signed version's hash
  constraint signatures_uniq unique (agreement_version_id, user_id)
);
create index signatures_user_idx on legal.signatures (user_id);
select private.attach_append_only('legal.signatures');

create table legal.consents (
  id          uuid primary key default private.uuid_generate_v7(),
  user_id     uuid not null references identity.users (id),
  type        legal.consent_type not null,
  version     text not null,            -- version of the policy text consented to
  granted_at  timestamptz not null default now(),
  revoked_at  timestamptz,
  ip          inet,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  constraint consents_revoke_chk check (revoked_at is null or revoked_at >= granted_at)
);
-- NOTE: `version` here is the policy version, so consents uses updated_at only
-- and is otherwise immutable (only revoked_at can be set, once).
create unique index consents_active_uniq on legal.consents (user_id, type, version) where revoked_at is null;

create table legal.disputes (
  id            uuid primary key default private.uuid_generate_v7(),
  subject_type  legal.dispute_subject not null,
  subject_id    uuid not null,
  opened_by     uuid not null references identity.users (id),
  status        legal.dispute_status not null default 'open',
  description   text not null,
  resolution    text,
  resolved_by   uuid references identity.users (id),
  resolved_at   timestamptz,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now(),
  version       int not null default 1
);
create index disputes_subject_idx on legal.disputes (subject_type, subject_id);
create index disputes_opened_by_idx on legal.disputes (opened_by);
select private.attach_touch('legal.disputes');

-- -----------------------------------------------------------------------------
-- State machines
-- Agreement: draft -> pending_signature -> active -> terminated | expired
-- -----------------------------------------------------------------------------
insert into private.state_machine_transitions (machine, from_state, to_state) values
  ('agreement', null,                'draft'),
  ('agreement', 'draft',             'pending_signature'),
  ('agreement', 'pending_signature', 'active'),
  ('agreement', 'pending_signature', 'expired'),
  ('agreement', 'active',            'terminated'),
  ('agreement', 'active',            'expired'),

  ('dispute', null,           'open'),
  ('dispute', 'open',         'under_review'),
  ('dispute', 'open',         'withdrawn'),
  ('dispute', 'under_review', 'resolved'),
  ('dispute', 'under_review', 'dismissed');
select private.attach_state_machine('legal.agreements', 'agreement');
select private.attach_state_machine('legal.disputes', 'dispute');

-- -----------------------------------------------------------------------------
-- Helpers
-- -----------------------------------------------------------------------------
create or replace function private.is_agreement_manager(p_agreement uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from legal.agreements a
     where a.id = p_agreement
       and ((a.project_id is not null and private.is_project_manager(a.project_id))
         or (a.booking_id is not null and private.is_booking_party(a.booking_id))))
$$;

create or replace function private.can_view_agreement(p_agreement uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select private.is_agreement_manager(p_agreement)
      or exists (select 1 from legal.agreement_parties p
                  where p.agreement_id = p_agreement and p.user_id = auth.uid())
      or exists (select 1 from legal.agreements a
                  where a.id = p_agreement and a.project_id is not null and private.is_project_member(a.project_id))
      or private.is_admin()
$$;

-- -----------------------------------------------------------------------------
-- Agreements
-- -----------------------------------------------------------------------------
create or replace function private.agreements_guard()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
begin
  if tg_op = 'INSERT' then
    if not private.is_system_context() then
      new.created_by := auth.uid();
      if new.project_id is not null and not private.is_project_manager(new.project_id) then
        raise exception 'only project managers can create project agreements' using errcode = '42501';
      end if;
      if new.booking_id is not null and not private.is_booking_party(new.booking_id) then
        raise exception 'only booking parties can create booking agreements' using errcode = '42501';
      end if;
    end if;
    if new.current_version_id is not null then
      raise exception 'create the agreement first, then add versions' using errcode = '23514';
    end if;
    return new;
  end if;

  if (new.project_id, new.booking_id, new.type) is distinct from (old.project_id, old.booking_id, old.type) then
    raise exception 'agreement scope is immutable' using errcode = '42501';
  end if;
  if new.current_version_id is distinct from old.current_version_id and old.status <> 'draft' then
    raise exception 'the agreement text is frozen once it leaves draft' using errcode = '23514';
  end if;

  if new.status <> old.status then
    if new.status = 'pending_signature' then
      if new.current_version_id is null then
        raise exception 'an agreement needs a current version before it can be sent for signature' using errcode = '23514';
      end if;
      if not exists (select 1 from legal.agreement_parties p where p.agreement_id = new.id and p.required) then
        raise exception 'an agreement needs at least one required party before it can be sent for signature' using errcode = '23514';
      end if;
    elsif new.status = 'active' then
      if exists (select 1 from legal.agreement_parties p
                  where p.agreement_id = new.id and p.required
                    and not exists (select 1 from legal.signatures s
                                     where s.agreement_version_id = new.current_version_id and s.user_id = p.user_id)) then
        raise exception 'all required parties must sign before the agreement becomes active' using errcode = '23514';
      end if;
      new.effective_at := coalesce(new.effective_at, now());
    elsif new.status = 'terminated' then
      new.terminated_at := now();
    end if;
  end if;
  return new;
end;
$$;
create trigger a_guard before insert or update on legal.agreements
  for each row execute function private.agreements_guard();

create or replace function private.agreement_versions_before_insert()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_status legal.agreement_status;
begin
  select a.status into v_status from legal.agreements a where a.id = new.agreement_id for update;
  if v_status <> 'draft' then
    raise exception 'versions can only be added while the agreement is draft (it is %)', v_status using errcode = '23514';
  end if;
  new.created_by   := coalesce(auth.uid(), new.created_by);
  new.created_at   := now();
  new.version      := coalesce((select max(v.version) from legal.agreement_versions v where v.agreement_id = new.agreement_id), 0) + 1;
  new.content_hash := encode(sha256(convert_to(new.content_json::text, 'UTF8')), 'hex');
  return new;
end;
$$;
create trigger a_freeze before insert on legal.agreement_versions
  for each row execute function private.agreement_versions_before_insert();

create or replace function private.agreement_parties_guard()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_status legal.agreement_status;
begin
  select a.status into v_status from legal.agreements a where a.id = coalesce(new.agreement_id, old.agreement_id);
  if v_status <> 'draft' then
    raise exception 'parties can only be changed while the agreement is draft' using errcode = '23514';
  end if;
  return coalesce(new, old);
end;
$$;
create trigger a_guard before insert or update or delete on legal.agreement_parties
  for each row execute function private.agreement_parties_guard();

-- -----------------------------------------------------------------------------
-- Signatures: only on the frozen current version, by a party, while pending
-- -----------------------------------------------------------------------------
create or replace function private.signatures_before_insert()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_version legal.agreement_versions;
  v_agr     legal.agreements;
begin
  if auth.uid() is not null then
    new.user_id := auth.uid();       -- end users can only sign as themselves
    new.ip      := coalesce(private.request_ip(), new.ip);
  end if;
  new.signed_at := now();

  select * into v_version from legal.agreement_versions where id = new.agreement_version_id;
  if not found then
    raise exception 'no signature without a frozen agreement version' using errcode = '23514';
  end if;
  select * into v_agr from legal.agreements where id = v_version.agreement_id for update;

  if v_agr.status <> 'pending_signature' then
    raise exception 'agreement is % and cannot be signed', v_agr.status using errcode = '23514';
  end if;
  if v_agr.current_version_id is distinct from v_version.id then
    raise exception 'only the current agreement version can be signed' using errcode = '23514';
  end if;
  if not exists (select 1 from legal.agreement_parties p where p.agreement_id = v_agr.id and p.user_id = new.user_id) then
    raise exception 'signer is not a party to this agreement' using errcode = '42501';
  end if;
  new.content_hash := v_version.content_hash;
  return new;
end;
$$;
create trigger a_validate before insert on legal.signatures
  for each row execute function private.signatures_before_insert();

create or replace function private.signatures_after_insert()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_agreement uuid;
begin
  select v.agreement_id into v_agreement from legal.agreement_versions v where v.id = new.agreement_version_id;
  if not exists (
       select 1 from legal.agreement_parties p
        where p.agreement_id = v_agreement and p.required
          and not exists (select 1 from legal.signatures s
                           where s.agreement_version_id = new.agreement_version_id and s.user_id = p.user_id)) then
    update legal.agreements set status = 'active' where id = v_agreement and status = 'pending_signature';
  end if;
  return null;
end;
$$;
create trigger c_activate after insert on legal.signatures
  for each row execute function private.signatures_after_insert();

-- -----------------------------------------------------------------------------
-- Consents: insert + one-way revoke only
-- -----------------------------------------------------------------------------
create or replace function private.consents_guard()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
begin
  if tg_op = 'INSERT' then
    if not private.is_system_context() then
      new.user_id := auth.uid();
      new.granted_at := now();
      new.revoked_at := null;
      new.ip := private.request_ip();
    end if;
    return new;
  end if;
  if tg_op = 'DELETE' then
    raise exception 'consents cannot be deleted; revoke them instead' using errcode = '42501';
  end if;
  if old.revoked_at is not null
     or (to_jsonb(new) - 'revoked_at' - 'updated_at') <> (to_jsonb(old) - 'revoked_at' - 'updated_at') then
    raise exception 'consents are immutable except for a single revocation' using errcode = '42501';
  end if;
  new.updated_at := now();
  return new;
end;
$$;
create trigger a_guard before insert or update or delete on legal.consents
  for each row execute function private.consents_guard();

-- -----------------------------------------------------------------------------
-- Disputes
-- -----------------------------------------------------------------------------
-- private.can_access_dispute_subject() is defined in the trust migration (it needs trust.reviews).

create or replace function private.disputes_guard()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
begin
  if tg_op = 'INSERT' then
    if not private.is_system_context() then
      new.opened_by := auth.uid();
      new.resolution := null;
      new.resolved_by := null;
      new.resolved_at := null;
      if not private.can_access_dispute_subject(new.subject_type, new.subject_id) then
        raise exception 'you can only open disputes on things you are a party to' using errcode = '42501';
      end if;
    end if;
    return new;
  end if;

  if (new.subject_type, new.subject_id, new.opened_by) is distinct from (old.subject_type, old.subject_id, old.opened_by) then
    raise exception 'dispute subject is immutable' using errcode = '42501';
  end if;
  if not private.is_system_context() and not private.is_moderator() then
    if not (new.opened_by = auth.uid() and new.status = 'withdrawn' and new.resolution is not distinct from old.resolution) then
      raise exception 'only the platform can progress a dispute; the opener may withdraw it' using errcode = '42501';
    end if;
  end if;
  if new.status in ('resolved', 'dismissed') and old.status not in ('resolved', 'dismissed') then
    new.resolved_by := coalesce(auth.uid(), new.resolved_by);
    new.resolved_at := now();
  end if;
  return new;
end;
$$;
create trigger a_guard before insert or update on legal.disputes
  for each row execute function private.disputes_guard();

select private.attach_audit('legal.agreements',         'agreement');
select private.attach_audit('legal.agreement_versions', 'agreement_version');
select private.attach_audit('legal.agreement_parties',  'agreement_party');
select private.attach_audit('legal.signatures',         'signature');
select private.attach_audit('legal.consents',           'consent');
select private.attach_audit('legal.disputes',           'dispute');
