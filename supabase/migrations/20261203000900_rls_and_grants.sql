-- =============================================================================
-- 0900 ROW LEVEL SECURITY, GRANTS, REALTIME, STORAGE
--
-- Model
--   anon            : reference data, published spaces (+children), public profiles,
--                     public projects, published reviews.
--   authenticated   : row access decided by the policies below; column-level
--                     integrity is enforced by the BEFORE triggers in each domain.
--   admin           : a user with identity.platform_roles(role='admin'); SELECT on every
--                     table plus write policies where the platform must act (moderation,
--                     verification review, reference data). Append-only tables stay
--                     append-only even for admins.
--   service_role    : BYPASSRLS (Supabase default) for workers / edge functions.
--                     State machines, append-only and integrity triggers still apply.
-- =============================================================================

-- -----------------------------------------------------------------------------
-- Additional RLS helpers
-- -----------------------------------------------------------------------------
create or replace function private.can_view_project(p_project uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (select 1 from projects.projects p
                  where p.id = p_project and p.deleted_at is null
                    and p.status <> 'draft'
                    and (p.visibility = 'public'
                         or (p.visibility = 'unlisted' and auth.uid() is not null)))
      or private.is_project_member(p_project)
      or private.is_project_manager(p_project)
      or private.is_match_candidate_for(p_project)
      or private.is_admin()
$$;

create or replace function private.can_view_unit(p_unit uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$ select private.can_view_space((select u.space_id from marketplace.space_units u where u.id = p_unit)) $$;

create or replace function private.role_project(p_role uuid)
returns uuid
language sql
stable
security definer
set search_path = ''
as $$ select r.project_id from projects.project_roles r where r.id = p_role $$;

create or replace function private.shares_project_with(p_user uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (select 1 from projects.project_members a
                   join projects.project_members b on a.project_id = b.project_id
                  where a.user_id = auth.uid() and a.status = 'active'
                    and b.user_id = p_user and b.status = 'active')
$$;

create or replace function private.owns_verification_subject(p_type identity.verification_subject, p_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select case p_type
    when 'user'         then p_id = auth.uid()
    when 'organization' then private.is_org_manager(p_id)
    when 'space'        then private.is_space_manager(p_id)
  end
$$;

-- Column guards for tables whose ownership columns must never move.
create trigger b_protect_columns before update on infra.files
  for each row execute function private.protect_columns('owner_id', 'bucket', 'path', 'mime', 'size', 'hash');
create trigger b_protect_columns before update on infra.notifications
  for each row execute function private.protect_columns('user_id', 'type', 'payload', 'created_at');
create trigger b_protect_columns before update on identity.profiles
  for each row execute function private.protect_columns('user_id');

create or replace function private.files_before_insert()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
begin
  if not private.is_system_context() then
    new.owner_id := auth.uid();
  end if;
  return new;
end;
$$;
create trigger a_before_insert before insert on infra.files
  for each row execute function private.files_before_insert();

-- -----------------------------------------------------------------------------
-- Schema / function privileges
-- -----------------------------------------------------------------------------
grant usage on schema identity, marketplace, projects, matching, collaboration, legal, trust, infra, private
  to anon, authenticated, service_role;

do $$
declare
  s text;
begin
  foreach s in array array['identity','marketplace','projects','matching','collaboration','legal','trust','infra','private'] loop
    execute format('revoke all on all tables in schema %I from anon, authenticated', s);
    execute format('grant all on all tables in schema %I to service_role', s);
    execute format('revoke execute on all functions in schema %I from public', s);
    execute format('grant execute on all functions in schema %I to service_role', s);
  end loop;
end $$;

-- Helpers used by policies, defaults and SECURITY INVOKER triggers.
grant execute on all functions in schema private to anon, authenticated;
revoke execute on function
  private.attach_touch(regclass),
  private.attach_append_only(regclass),
  private.attach_state_machine(regclass, text, text),
  private.attach_audit(regclass, text, text, text)
  from anon, authenticated, service_role;

-- Public RPCs
grant execute on function
  marketplace.unit_open_windows(uuid, timestamptz, timestamptz),
  marketplace.is_unit_available(uuid, timestamptz, timestamptz, uuid),
  marketplace.quote_booking(uuid, timestamptz, timestamptz)
  to anon, authenticated;
-- Worker-only RPCs (service_role keeps its grant from above):
--   marketplace.expire_stale_bookings(), matching.expire_stale_candidates(),
--   infra.claim_outbox_events(int), infra.complete_outbox_event(uuid, text, int)

-- -----------------------------------------------------------------------------
-- Enable RLS on every table and give admins read access everywhere
-- -----------------------------------------------------------------------------
do $$
declare
  t record;
begin
  for t in
    select n.nspname, c.relname
      from pg_class c join pg_namespace n on n.oid = c.relnamespace
     where c.relkind in ('r', 'p')
       and n.nspname in ('identity','marketplace','projects','matching','collaboration','legal','trust','infra','private')
  loop
    execute format('alter table %I.%I enable row level security', t.nspname, t.relname);
    if t.nspname <> 'private' then
      execute format('grant select on %I.%I to authenticated', t.nspname, t.relname);
      execute format(
        'create policy admin_select on %I.%I for select to authenticated using ((select private.is_admin()))',
        t.nspname, t.relname);
    end if;
  end loop;
end $$;

-- =============================================================================
-- Reference data: identity.locations / sectors / skills, marketplace.amenities
-- =============================================================================
do $$
declare
  t text;
begin
  foreach t in array array['identity.locations','identity.sectors','identity.skills','marketplace.amenities'] loop
    execute format('grant select on %s to anon', t);
    execute format('grant insert, update on %s to authenticated', t);
    execute format('create policy public_read on %s for select to anon, authenticated using (true)', t);
    execute format('create policy admin_insert on %s for insert to authenticated with check ((select private.is_admin()))', t);
    execute format('create policy admin_update on %s for update to authenticated using ((select private.is_admin())) with check ((select private.is_admin()))', t);
  end loop;
end $$;

-- =============================================================================
-- identity
-- =============================================================================
grant update on identity.users to authenticated;
create policy users_select_own on identity.users for select to authenticated
  using (id = (select auth.uid()));
create policy users_update_own on identity.users for update to authenticated
  using (id = (select auth.uid())) with check (id = (select auth.uid()));
create policy users_admin_update on identity.users for update to authenticated
  using ((select private.is_admin())) with check ((select private.is_admin()));

grant insert, delete on identity.platform_roles to authenticated;
create policy platform_roles_select_own on identity.platform_roles for select to authenticated
  using (user_id = (select auth.uid()));
create policy platform_roles_admin_insert on identity.platform_roles for insert to authenticated
  with check ((select private.is_admin()));
create policy platform_roles_admin_delete on identity.platform_roles for delete to authenticated
  using ((select private.is_admin()));

grant select on identity.profiles to anon;
grant insert, update on identity.profiles to authenticated;
create policy profiles_select_public on identity.profiles for select to anon
  using (is_public and deleted_at is null);
create policy profiles_select on identity.profiles for select to authenticated
  using (user_id = (select auth.uid())
         or (is_public and deleted_at is null)
         or private.shares_project_with(user_id));
create policy profiles_insert_own on identity.profiles for insert to authenticated
  with check (user_id = (select auth.uid()));
create policy profiles_update_own on identity.profiles for update to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));

create policy user_identities_select_own on identity.user_identities for select to authenticated
  using (user_id = (select auth.uid()));

grant insert, update, delete on identity.user_skills to authenticated;
create policy user_skills_select on identity.user_skills for select to authenticated using (true);
create policy user_skills_insert_own on identity.user_skills for insert to authenticated
  with check (user_id = (select auth.uid()) and verified = false);
create policy user_skills_update_own on identity.user_skills for update to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));
create policy user_skills_admin_update on identity.user_skills for update to authenticated
  using ((select private.is_admin())) with check ((select private.is_admin()));
create policy user_skills_delete_own on identity.user_skills for delete to authenticated
  using (user_id = (select auth.uid()));

grant insert, delete on identity.user_sectors to authenticated;
create policy user_sectors_select on identity.user_sectors for select to authenticated using (true);
create policy user_sectors_insert_own on identity.user_sectors for insert to authenticated
  with check (user_id = (select auth.uid()));
create policy user_sectors_delete_own on identity.user_sectors for delete to authenticated
  using (user_id = (select auth.uid()));

grant select on identity.organizations to anon;
grant insert, update on identity.organizations to authenticated;
create policy organizations_select_public on identity.organizations for select to anon
  using (status = 'verified' and deleted_at is null);
create policy organizations_select on identity.organizations for select to authenticated
  using ((status = 'verified' and deleted_at is null) or private.is_org_member(id) or created_by = (select auth.uid()));
create policy organizations_insert on identity.organizations for insert to authenticated
  with check (created_by = (select auth.uid()));
create policy organizations_update on identity.organizations for update to authenticated
  using (private.is_org_manager(id) or (select private.is_admin()))
  with check (private.is_org_manager(id) or (select private.is_admin()));

grant insert, update on identity.org_members to authenticated;
create policy org_members_select on identity.org_members for select to authenticated
  using (user_id = (select auth.uid()) or private.is_org_member(org_id));
create policy org_members_insert on identity.org_members for insert to authenticated
  with check (private.is_org_manager(org_id) and role <> 'owner');
create policy org_members_update on identity.org_members for update to authenticated
  using (private.is_org_manager(org_id) or user_id = (select auth.uid()))
  with check (private.is_org_manager(org_id) or user_id = (select auth.uid()));

grant insert, update on identity.verifications to authenticated;
create policy verifications_select on identity.verifications for select to authenticated
  using (submitted_by = (select auth.uid()) or private.owns_verification_subject(subject_type, subject_id));
create policy verifications_insert on identity.verifications for insert to authenticated
  with check (submitted_by = (select auth.uid()) and private.owns_verification_subject(subject_type, subject_id));
create policy verifications_admin_update on identity.verifications for update to authenticated
  using ((select private.is_admin())) with check ((select private.is_admin()));

-- =============================================================================
-- marketplace
-- =============================================================================
grant select on marketplace.spaces, marketplace.space_units, marketplace.space_media, marketplace.space_amenities,
                marketplace.space_availability_rules, marketplace.space_blackouts, marketplace.pricing_rules to anon;

grant insert, update on marketplace.spaces to authenticated;
create policy spaces_select_public on marketplace.spaces for select to anon
  using (status = 'published' and deleted_at is null);
create policy spaces_select on marketplace.spaces for select to authenticated
  using ((status = 'published' and deleted_at is null)
         or owner_user_id = (select auth.uid())      -- column check: visible to RETURNING on insert
         or private.is_space_manager(id));
create policy spaces_insert on marketplace.spaces for insert to authenticated
  with check (owner_user_id = (select auth.uid()));
create policy spaces_update on marketplace.spaces for update to authenticated
  using (private.is_space_manager(id)) with check (private.is_space_manager(id));

grant insert, update on marketplace.space_units to authenticated;
create policy space_units_select on marketplace.space_units for select to anon, authenticated
  using (private.can_view_space(space_id));
create policy space_units_insert on marketplace.space_units for insert to authenticated
  with check (private.is_space_manager(space_id));
create policy space_units_update on marketplace.space_units for update to authenticated
  using (private.is_space_manager(space_id)) with check (private.is_space_manager(space_id));

do $$
declare
  t text;
begin
  -- space-scoped children
  foreach t in array array['marketplace.space_media', 'marketplace.space_amenities'] loop
    execute format('grant insert, update, delete on %s to authenticated', t);
    execute format('create policy child_select on %s for select to anon, authenticated using (private.can_view_space(space_id))', t);
    execute format('create policy child_insert on %s for insert to authenticated with check (private.is_space_manager(space_id))', t);
    execute format('create policy child_update on %s for update to authenticated using (private.is_space_manager(space_id)) with check (private.is_space_manager(space_id))', t);
    execute format('create policy child_delete on %s for delete to authenticated using (private.is_space_manager(space_id))', t);
  end loop;
  -- unit-scoped children
  foreach t in array array['marketplace.space_availability_rules', 'marketplace.space_blackouts', 'marketplace.pricing_rules'] loop
    execute format('grant insert, update, delete on %s to authenticated', t);
    execute format('create policy child_select on %s for select to anon, authenticated using (private.can_view_unit(space_unit_id))', t);
    execute format('create policy child_insert on %s for insert to authenticated with check (private.is_unit_manager(space_unit_id))', t);
    execute format('create policy child_update on %s for update to authenticated using (private.is_unit_manager(space_unit_id)) with check (private.is_unit_manager(space_unit_id))', t);
    execute format('create policy child_delete on %s for delete to authenticated using (private.is_unit_manager(space_unit_id))', t);
  end loop;
end $$;

grant insert, update on marketplace.bookings to authenticated;
create policy bookings_select on marketplace.bookings for select to authenticated
  using (requested_by = (select auth.uid())
         or private.is_unit_manager(space_unit_id)
         or (project_id is not null and private.is_project_member(project_id)));
create policy bookings_insert on marketplace.bookings for insert to authenticated
  with check (requested_by = (select auth.uid()));
create policy bookings_update on marketplace.bookings for update to authenticated
  using (requested_by = (select auth.uid()) or private.is_unit_manager(space_unit_id))
  with check (requested_by = (select auth.uid()) or private.is_unit_manager(space_unit_id));

create policy booking_status_history_select on marketplace.booking_status_history for select to authenticated
  using (private.is_booking_party(booking_id));

-- =============================================================================
-- projects
-- =============================================================================
grant select on projects.projects, projects.project_roles, projects.project_role_skills to anon;

grant insert, update on projects.projects to authenticated;
create policy projects_select_public on projects.projects for select to anon
  using (visibility = 'public' and status <> 'draft' and deleted_at is null);
create policy projects_select on projects.projects for select to authenticated
  using (owner_user_id = (select auth.uid()) or private.can_view_project(id));
create policy projects_insert on projects.projects for insert to authenticated
  with check (owner_user_id = (select auth.uid()));
create policy projects_update on projects.projects for update to authenticated
  using (private.is_project_manager(id)) with check (private.is_project_manager(id));

grant insert, update on projects.project_roles to authenticated;
create policy project_roles_select on projects.project_roles for select to anon, authenticated
  using (private.can_view_project(project_id));
create policy project_roles_insert on projects.project_roles for insert to authenticated
  with check (private.is_project_manager(project_id));
create policy project_roles_update on projects.project_roles for update to authenticated
  using (private.is_project_manager(project_id)) with check (private.is_project_manager(project_id));

grant insert, delete on projects.project_role_skills to authenticated;
create policy project_role_skills_select on projects.project_role_skills for select to anon, authenticated
  using (private.can_view_project(private.role_project(role_id)));
create policy project_role_skills_insert on projects.project_role_skills for insert to authenticated
  with check (private.is_project_manager(private.role_project(role_id)));
create policy project_role_skills_delete on projects.project_role_skills for delete to authenticated
  using (private.is_project_manager(private.role_project(role_id)));

grant insert, update on projects.project_members to authenticated;
create policy project_members_select on projects.project_members for select to authenticated
  using (user_id = (select auth.uid()) or private.is_project_member(project_id) or private.is_project_manager(project_id));
create policy project_members_insert on projects.project_members for insert to authenticated
  with check (private.is_project_manager(project_id));
create policy project_members_update on projects.project_members for update to authenticated
  using (private.is_project_manager(project_id) or user_id = (select auth.uid()))
  with check (private.is_project_manager(project_id) or user_id = (select auth.uid()));

grant insert, update, delete on projects.project_milestones to authenticated;
create policy project_milestones_select on projects.project_milestones for select to authenticated
  using (private.is_project_member(project_id));
create policy project_milestones_insert on projects.project_milestones for insert to authenticated
  with check (private.is_project_manager(project_id));
create policy project_milestones_update on projects.project_milestones for update to authenticated
  using (private.is_project_manager(project_id)) with check (private.is_project_manager(project_id));
create policy project_milestones_delete on projects.project_milestones for delete to authenticated
  using (private.is_project_manager(project_id));

create policy project_events_select on projects.project_events for select to authenticated
  using (private.is_project_member(project_id));

-- =============================================================================
-- matching
-- =============================================================================
grant insert on matching.match_runs to authenticated;
create policy match_runs_select on matching.match_runs for select to authenticated
  using (private.is_project_manager(project_id));
create policy match_runs_insert on matching.match_runs for insert to authenticated
  with check (private.is_project_manager(project_id) and created_by = (select auth.uid()));

grant insert on matching.match_candidates to authenticated;   -- no UPDATE: status changes go through match_decisions
create policy match_candidates_select on matching.match_candidates for select to authenticated
  using (user_id = (select auth.uid()) or private.is_project_manager(project_id));
create policy match_candidates_insert on matching.match_candidates for insert to authenticated
  with check (private.is_project_manager(project_id) and status = 'proposed');

grant insert on matching.match_decisions to authenticated;
create policy match_decisions_select on matching.match_decisions for select to authenticated
  using (exists (select 1 from matching.match_candidates c where c.id = candidate_id));   -- inherits candidate RLS
create policy match_decisions_insert on matching.match_decisions for insert to authenticated
  with check (actor_id = (select auth.uid())
              and exists (select 1 from matching.match_candidates c where c.id = candidate_id));

grant insert, update on matching.match_feedback to authenticated;
create policy match_feedback_select on matching.match_feedback for select to authenticated
  using (actor_id = (select auth.uid())
         or exists (select 1 from matching.match_candidates c
                     where c.id = candidate_id and private.is_project_manager(c.project_id)));
create policy match_feedback_insert on matching.match_feedback for insert to authenticated
  with check (actor_id = (select auth.uid())
              and exists (select 1 from matching.match_candidates c where c.id = candidate_id));
create policy match_feedback_update on matching.match_feedback for update to authenticated
  using (actor_id = (select auth.uid())) with check (actor_id = (select auth.uid()));

-- =============================================================================
-- collaboration
-- =============================================================================
grant insert, update on collaboration.rooms to authenticated;
create policy rooms_select on collaboration.rooms for select to authenticated
  using (private.is_room_member(id) or created_by = (select auth.uid()));
create policy rooms_insert on collaboration.rooms for insert to authenticated
  with check ((type = 'project' and private.is_project_manager(project_id))
           or (type = 'booking' and private.is_booking_party(booking_id)));
create policy rooms_update on collaboration.rooms for update to authenticated
  using (private.is_room_moderator(id)) with check (private.is_room_moderator(id));

grant insert, update on collaboration.room_members to authenticated;
create policy room_members_select on collaboration.room_members for select to authenticated
  using (private.is_room_member(room_id) or user_id = (select auth.uid()));
create policy room_members_insert on collaboration.room_members for insert to authenticated
  with check (private.is_room_moderator(room_id));
create policy room_members_update on collaboration.room_members for update to authenticated
  using (private.is_room_moderator(room_id) or user_id = (select auth.uid()))
  with check (private.is_room_moderator(room_id) or user_id = (select auth.uid()));

grant insert, update on collaboration.messages to authenticated;
create policy messages_select on collaboration.messages for select to authenticated
  using (private.is_room_member(room_id));
create policy messages_insert on collaboration.messages for insert to authenticated
  with check (sender_id = (select auth.uid()) and private.is_room_member(room_id));
create policy messages_update_own on collaboration.messages for update to authenticated
  using (sender_id = (select auth.uid()) and private.is_room_member(room_id))
  with check (sender_id = (select auth.uid()) and private.is_room_member(room_id));

grant insert, update on collaboration.tasks to authenticated;
create policy tasks_select on collaboration.tasks for select to authenticated
  using ((room_id is not null and private.is_room_member(room_id))
      or (project_id is not null and private.is_project_member(project_id)));
create policy tasks_insert on collaboration.tasks for insert to authenticated
  with check ((room_id is not null and private.is_room_member(room_id))
           or (room_id is null and private.is_project_member(project_id)));
create policy tasks_update on collaboration.tasks for update to authenticated
  using ((room_id is not null and private.is_room_member(room_id))
      or (project_id is not null and private.is_project_member(project_id)))
  with check ((room_id is not null and private.is_room_member(room_id))
           or (project_id is not null and private.is_project_member(project_id)));

create policy task_events_select on collaboration.task_events for select to authenticated
  using (exists (select 1 from collaboration.tasks t where t.id = task_id));   -- inherits task RLS

grant insert, update on collaboration.documents to authenticated;
create policy documents_select on collaboration.documents for select to authenticated
  using (uploader_id = (select auth.uid())
      or (visibility = 'room'     and private.is_room_member(room_id))
      or (visibility = 'project'  and (private.is_project_member(project_id) or private.is_room_member(room_id)))
      or (visibility = 'managers' and (private.is_project_manager(project_id) or private.is_room_moderator(room_id))));
create policy documents_insert on collaboration.documents for insert to authenticated
  with check (uploader_id = (select auth.uid())
              and ((room_id is not null and private.is_room_member(room_id))
                or (project_id is not null and private.is_project_member(project_id))));
create policy documents_update on collaboration.documents for update to authenticated
  using (uploader_id = (select auth.uid()) or private.is_project_manager(project_id) or private.is_room_moderator(room_id))
  with check (uploader_id = (select auth.uid()) or private.is_project_manager(project_id) or private.is_room_moderator(room_id));

grant insert, update, delete on collaboration.contributions to authenticated;
create policy contributions_select on collaboration.contributions for select to authenticated
  using (user_id = (select auth.uid()) or private.is_project_member(project_id));
create policy contributions_insert on collaboration.contributions for insert to authenticated
  with check (user_id = (select auth.uid()) and private.is_project_member(project_id));
create policy contributions_update on collaboration.contributions for update to authenticated
  using (user_id = (select auth.uid()) or private.is_project_manager(project_id))
  with check (user_id = (select auth.uid()) or private.is_project_manager(project_id));
create policy contributions_delete_own_pending on collaboration.contributions for delete to authenticated
  using (user_id = (select auth.uid()) and status = 'pending');

-- =============================================================================
-- legal
-- =============================================================================
grant insert, update on legal.agreements to authenticated;
create policy agreements_select on legal.agreements for select to authenticated
  using ((project_id is not null and private.is_project_member(project_id))
      or (booking_id is not null and private.is_booking_party(booking_id))
      or private.can_view_agreement(id));
create policy agreements_insert on legal.agreements for insert to authenticated
  with check (created_by = (select auth.uid())
              and ((project_id is not null and private.is_project_manager(project_id))
                or (booking_id is not null and private.is_booking_party(booking_id))));
create policy agreements_update on legal.agreements for update to authenticated
  using (private.is_agreement_manager(id)) with check (private.is_agreement_manager(id));

grant insert on legal.agreement_versions to authenticated;
create policy agreement_versions_select on legal.agreement_versions for select to authenticated
  using (private.can_view_agreement(agreement_id));
create policy agreement_versions_insert on legal.agreement_versions for insert to authenticated
  with check (private.is_agreement_manager(agreement_id));

grant insert, update, delete on legal.agreement_parties to authenticated;
create policy agreement_parties_select on legal.agreement_parties for select to authenticated
  using (private.can_view_agreement(agreement_id));
create policy agreement_parties_insert on legal.agreement_parties for insert to authenticated
  with check (private.is_agreement_manager(agreement_id));
create policy agreement_parties_update on legal.agreement_parties for update to authenticated
  using (private.is_agreement_manager(agreement_id)) with check (private.is_agreement_manager(agreement_id));
create policy agreement_parties_delete on legal.agreement_parties for delete to authenticated
  using (private.is_agreement_manager(agreement_id));

grant insert on legal.signatures to authenticated;
create policy signatures_select on legal.signatures for select to authenticated
  using (user_id = (select auth.uid())
      or exists (select 1 from legal.agreement_versions v
                  where v.id = agreement_version_id and private.can_view_agreement(v.agreement_id)));
create policy signatures_insert on legal.signatures for insert to authenticated
  with check (user_id = (select auth.uid()));

grant insert, update on legal.consents to authenticated;
create policy consents_select_own on legal.consents for select to authenticated
  using (user_id = (select auth.uid()));
create policy consents_insert_own on legal.consents for insert to authenticated
  with check (user_id = (select auth.uid()));
create policy consents_update_own on legal.consents for update to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));

grant insert, update on legal.disputes to authenticated;
create policy disputes_select on legal.disputes for select to authenticated
  using (opened_by = (select auth.uid())
      or private.can_access_dispute_subject(subject_type, subject_id)
      or (select private.is_moderator()));
create policy disputes_insert on legal.disputes for insert to authenticated
  with check (opened_by = (select auth.uid()));
create policy disputes_update on legal.disputes for update to authenticated
  using (opened_by = (select auth.uid()) or (select private.is_moderator()))
  with check (opened_by = (select auth.uid()) or (select private.is_moderator()));

-- =============================================================================
-- trust
-- =============================================================================
grant select on trust.reviews, trust.review_dimensions to anon;

grant insert, update on trust.reviews to authenticated;
create policy reviews_select_public on trust.reviews for select to anon
  using (status = 'published' and deleted_at is null);
create policy reviews_select on trust.reviews for select to authenticated
  using ((status = 'published' and deleted_at is null)
      or author_id = (select auth.uid())
      or (select private.is_moderator()));
create policy reviews_insert on trust.reviews for insert to authenticated
  with check (author_id = (select auth.uid()));
create policy reviews_update on trust.reviews for update to authenticated
  using (author_id = (select auth.uid()) or (select private.is_moderator()))
  with check (author_id = (select auth.uid()) or (select private.is_moderator()));

grant insert, delete on trust.review_dimensions to authenticated;
create policy review_dimensions_select on trust.review_dimensions for select to anon, authenticated
  using (exists (select 1 from trust.reviews r where r.id = review_id));   -- inherits review RLS
create policy review_dimensions_insert on trust.review_dimensions for insert to authenticated
  with check (exists (select 1 from trust.reviews r where r.id = review_id and r.author_id = (select auth.uid())));
create policy review_dimensions_delete on trust.review_dimensions for delete to authenticated
  using (exists (select 1 from trust.reviews r where r.id = review_id and r.author_id = (select auth.uid())));

grant insert, update on trust.reports to authenticated;
create policy reports_select on trust.reports for select to authenticated
  using (reporter_id = (select auth.uid()) or (select private.is_moderator()));
create policy reports_insert on trust.reports for insert to authenticated
  with check (reporter_id = (select auth.uid()));
create policy reports_update on trust.reports for update to authenticated
  using ((select private.is_moderator())) with check ((select private.is_moderator()));

-- =============================================================================
-- infra
-- =============================================================================
grant select on infra.files to anon;
grant insert, update on infra.files to authenticated;
create policy files_select_public on infra.files for select to anon
  using (visibility = 'public' and deleted_at is null);
create policy files_select on infra.files for select to authenticated
  using (owner_id = (select auth.uid())
      or (visibility = 'public' and deleted_at is null)
      or exists (select 1 from collaboration.documents d where d.file_id = files.id)      -- inherits document RLS
      or exists (select 1 from marketplace.space_media m where m.file_id = files.id));  -- inherits space RLS
create policy files_insert on infra.files for insert to authenticated
  with check (owner_id = (select auth.uid()));
create policy files_update_own on infra.files for update to authenticated
  using (owner_id = (select auth.uid())) with check (owner_id = (select auth.uid()));

grant update on infra.notifications to authenticated;
create policy notifications_select_own on infra.notifications for select to authenticated
  using (user_id = (select auth.uid()));
create policy notifications_update_own on infra.notifications for update to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));

-- infra.outbox_events : service_role only (no authenticated policies besides admin_select)
-- infra.audit_log     : admin_select only

-- =============================================================================
-- Supabase Realtime + Storage (skipped automatically on plain PostgreSQL)
-- =============================================================================
do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    alter publication supabase_realtime add table collaboration.messages, infra.notifications,
      collaboration.tasks, marketplace.bookings;
  end if;
end $$;

do $$
begin
  if to_regclass('storage.buckets') is null then
    raise notice 'storage schema not found: skipping bucket setup';
    return;
  end if;

  insert into storage.buckets (id, name, public) values
    ('avatars',      'avatars',      true),
    ('space-media',  'space-media',  true),
    ('documents',    'documents',    false),
    ('verification', 'verification', false)
  on conflict (id) do nothing;

  -- Objects live under "<user_id>/..." in every bucket; owners write their own prefix.
  execute $p$
    create policy "platform: owners write own prefix" on storage.objects for insert to authenticated
      with check (bucket_id in ('avatars','space-media','documents','verification')
                  and (storage.foldername(name))[1] = (select auth.uid())::text)
  $p$;
  execute $p$
    create policy "platform: owners update own prefix" on storage.objects for update to authenticated
      using (bucket_id in ('avatars','space-media','documents','verification')
             and (storage.foldername(name))[1] = (select auth.uid())::text)
  $p$;
  execute $p$
    create policy "platform: owners delete own prefix" on storage.objects for delete to authenticated
      using (bucket_id in ('avatars','space-media','documents','verification')
             and (storage.foldername(name))[1] = (select auth.uid())::text)
  $p$;
  -- Private buckets: readable when the matching infra.files row is readable (inherits its RLS).
  execute $p$
    create policy "platform: read private via infra.files" on storage.objects for select to authenticated
      using (bucket_id in ('documents','verification')
             and exists (select 1 from infra.files f where f.bucket = bucket_id and f.path = name))
  $p$;
end $$;
