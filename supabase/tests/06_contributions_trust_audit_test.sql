-- Contributions approval rules, state machines for project/space, reviews
-- eligibility & moderation, verifications, organizations, and a sweep proving
-- every sensitive table writes audit_log + outbox_events.
begin;
select tests.build_fixtures();

do $$
declare
  v_run uuid; v_cand uuid;
begin
  perform tests.as_user(tests.fx('founder'));
  insert into matching.match_runs (project_id, algorithm_version, created_by)
  values (tests.fx('project'), 'manual-v1', tests.fx('founder')) returning id into v_run;
  insert into matching.match_candidates (match_run_id, project_id, role_id, user_id, score)
  values (v_run, tests.fx('project'), tests.fx('role'), tests.fx('talent'), 0.9) returning id into v_cand;
  perform tests.as_user(tests.fx('talent'));
  insert into matching.match_decisions (candidate_id, decision) values (v_cand, 'interested');
  perform tests.as_user(tests.fx('founder'));
  insert into matching.match_decisions (candidate_id, decision) values (v_cand, 'accept');
end $$;

do $$
declare
  v_project uuid := tests.fx('project');
  v_c1 uuid; v_c2 uuid; v_c3 uuid;
  v_org uuid; v_ver uuid; v_review uuid; v_report uuid; v_booking uuid;
  r record;
begin
  -- ------------------------------------------------------- contributions
  perform tests.as_user(tests.fx('outsider'));
  perform tests.throws(format($q$insert into collaboration.contributions (project_id, user_id, type, quantity, unit, occurred_at)
                                 values (%L, auth.uid(), 'time', 5, 'hours', now())$q$, v_project),
                       null, 'non-members cannot log contributions');

  perform tests.as_user(tests.fx('talent'));
  perform tests.throws(format($q$insert into collaboration.contributions (project_id, user_id, type, quantity, unit, occurred_at, status, verified_by)
                                 values (%L, auth.uid(), 'time', 12, 'hours', now(), 'approved', auth.uid())$q$, v_project),
                       '23514', 'a contribution cannot be created already approved', 'initial');
  insert into collaboration.contributions (project_id, user_id, type, quantity, unit, occurred_at, verified_by)
  values (v_project, tests.fx('outsider'), 'time', 12, 'hours', now(), tests.fx('talent'))
  returning id into v_c1;
  perform tests.eq((select user_id::text || '/' || (verified_by is null)::text from collaboration.contributions where id = v_c1),
                   tests.fx('talent')::text || '/true', 'contributor and verifier are set by the DB, not the client');
  perform tests.throws(format($q$update collaboration.contributions set status = 'approved' where id = %L$q$, v_c1),
                       '42501', 'contributor cannot approve their own contribution');
  update collaboration.contributions set quantity = 14, description = 'API design' where id = v_c1;
  insert into collaboration.contributions (project_id, user_id, type, quantity, unit, occurred_at)
  values (v_project, tests.fx('talent'), 'deliverable', 1, 'items', now()) returning id into v_c2;
  insert into collaboration.contributions (project_id, user_id, type, quantity, unit, occurred_at)
  values (v_project, tests.fx('talent'), 'capital', 5000, 'AED', now()) returning id into v_c3;

  perform tests.as_user(tests.fx('founder'));
  perform tests.throws(format($q$update collaboration.contributions set quantity = 100 where id = %L$q$, v_c1),
                       '42501', 'a manager cannot edit someone else''s pending contribution');
  update collaboration.contributions set status = 'approved' where id = v_c1;
  update collaboration.contributions set status = 'rejected', review_note = 'not agreed' where id = v_c2;
  perform tests.eq((select verified_by from collaboration.contributions where id = v_c1), tests.fx('founder'),
                   'approval records verified_by = approving manager');
  perform tests.ok((select verified_at is not null from collaboration.contributions where id = v_c1), 'approval timestamped');

  perform tests.as_user(tests.fx('talent'));
  delete from collaboration.contributions where id = v_c1;   -- RLS: only pending rows are deletable
  perform tests.eq((select count(*) from collaboration.contributions where id = v_c1), 1::bigint,
                   'contributor cannot delete an approved contribution');
  perform tests.throws(format($q$update collaboration.contributions set description = 'edit' where id = %L$q$, v_c1),
                       '42501', 'approved contribution cannot be edited', 'immutable');
  delete from collaboration.contributions where id = v_c3;
  perform tests.eq((select count(*) from collaboration.contributions where id = v_c3), 0::bigint, 'pending contribution can be withdrawn');

  perform tests.as_system();
  perform tests.throws(format($q$delete from collaboration.contributions where id = %L$q$, v_c1),
                       '42501', 'approved contribution cannot be deleted even by the system', 'approved');
  perform tests.throws(format($q$update collaboration.contributions set status = 'pending' where id = %L$q$, v_c2),
                       '23514', 'rejected -> pending is not a valid transition');

  -- ------------------------------------------------------- state machines (project, space)
  perform tests.as_user(tests.fx('founder'));
  update projects.projects set status = 'in_progress' where id = v_project;
  update projects.projects set status = 'completed' where id = v_project;
  perform tests.throws(format($q$update projects.projects set status = 'active' where id = %L$q$, v_project),
                       '23514', 'completed project is terminal');
  perform tests.throws($q$insert into projects.projects (owner_user_id, title, status) values (auth.uid(), 'x', 'active')$q$,
                       '23514', 'projects must start in draft');

  perform tests.as_user(tests.fx('host'));
  perform tests.throws(format($q$update marketplace.spaces set status = 'draft' where id = %L$q$, tests.fx('space')),
                       '23514', 'space published -> draft is invalid');
  update marketplace.spaces set status = 'paused' where id = tests.fx('space');
  update marketplace.spaces set status = 'published' where id = tests.fx('space');
  perform tests.as_user(tests.fx('host2'));
  update marketplace.space_units set status = 'retired' where id = tests.fx('unit2');
  perform tests.throws(format($q$update marketplace.spaces set status = 'published' where id = %L$q$, tests.fx('space2')),
                       '23514', 'a space without an active unit cannot be published', 'active unit');
  update marketplace.spaces set status = 'archived' where id = tests.fx('space2');
  perform tests.throws(format($q$update marketplace.spaces set status = 'published' where id = %L$q$, tests.fx('space2')),
                       '23514', 'archived space is terminal');

  -- ------------------------------------------------------- reviews
  perform tests.as_user(tests.fx('guest'));
  perform tests.throws(format($q$insert into trust.reviews (subject_type, subject_id, author_id, rating) values ('space', %L, auth.uid(), 5)$q$, tests.fx('space')),
                       '42501', 'cannot review a space without a completed booking', 'completed relationship');
  insert into marketplace.bookings (space_unit_id, requested_by, status, starts_at, ends_at)
  values (tests.fx('unit'), tests.fx('guest'), 'pending_owner', tests.slot_start(30, 10), tests.slot_start(30, 12))
  returning id into v_booking;
  perform tests.as_user(tests.fx('host'));
  update marketplace.bookings set status = 'confirmed' where id = v_booking;
  update marketplace.bookings set status = 'checked_in' where id = v_booking;
  update marketplace.bookings set status = 'completed' where id = v_booking;

  perform tests.as_user(tests.fx('guest'));
  insert into trust.reviews (subject_type, subject_id, author_id, rating, comment)
  values ('space', tests.fx('space'), tests.fx('outsider'), 4, 'great light') returning id into v_review;
  perform tests.eq((select status::text || '/' || (author_id = tests.fx('guest'))::text from trust.reviews where id = v_review),
                   'published/true', 'reviews publish on creation, authored by the caller');
  insert into trust.review_dimensions (review_id, dimension, score) values (v_review, 'cleanliness', 5), (v_review, 'value', 3);
  perform tests.throws(format($q$insert into trust.reviews (subject_type, subject_id, author_id, rating) values ('space', %L, auth.uid(), 1)$q$, tests.fx('space')),
                       '23505', 'one review per author per subject');
  perform tests.throws(format($q$insert into trust.reviews (subject_type, subject_id, author_id, rating) values ('user', %L, auth.uid(), 5)$q$, tests.fx('guest')),
                       '42501', 'cannot review yourself');
  insert into trust.reviews (subject_type, subject_id, author_id, rating) values ('user', tests.fx('host'), tests.fx('guest'), 5);
  perform tests.throws(format($q$update trust.reviews set status = 'hidden' where id = %L$q$, v_review),
                       '42501', 'authors cannot moderate');

  perform tests.as_user(tests.fx('outsider'));
  insert into trust.reports (reporter_id, subject_type, subject_id, reason) values (tests.fx('outsider'), 'review', v_review, 'misleading')
  returning id into v_report;
  update trust.reports set status = 'dismissed' where id = v_report;   -- RLS: matches 0 rows
  perform tests.eq((select status::text from trust.reports where id = v_report), 'open', 'reporters cannot handle reports');

  perform tests.as_user(tests.fx('admin'));
  update trust.reports set status = 'reviewing' where id = v_report;
  update trust.reviews set status = 'hidden' where id = v_review;
  update trust.reports set status = 'actioned', resolution = 'hidden' where id = v_report;
  perform tests.eq((select moderated_by from trust.reviews where id = v_review), tests.fx('admin'), 'moderator recorded');

  perform tests.as_anon();
  perform tests.eq(tests.visible(format('select 1 from trust.reviews where id = %L', v_review)), 0::bigint, 'hidden reviews are not public');
  perform tests.eq(tests.visible(format('select 1 from trust.review_dimensions where review_id = %L', v_review)), 0::bigint,
                   'dimensions of hidden reviews are not public');
  perform tests.eq(tests.visible(format('select 1 from trust.reviews where subject_id = %L', tests.fx('host'))), 1::bigint, 'published reviews are public');

  -- ------------------------------------------------------- organizations + verifications
  perform tests.as_user(tests.fx('host'));
  insert into identity.organizations (name, type, license_no, status, created_by)
  values ('Marina Hub LLC', 'company', 'DED-123456', 'verified', tests.fx('outsider')) returning id into v_org;
  perform tests.eq((select status::text from identity.organizations where id = v_org), 'pending', 'org status forced to pending');
  perform tests.eq((select role::text from identity.org_members where org_id = v_org and user_id = tests.fx('host')), 'owner',
                   'creator becomes org owner');
  perform tests.throws(format($q$update identity.org_members set role = 'member' where org_id = %L$q$, v_org),
                       '23514', 'an org must keep an owner', 'owner');

  perform tests.throws(format($q$insert into identity.verifications (subject_type, subject_id, type, status) values ('organization', %L, 'business_license', 'approved')$q$, v_org),
                       '23514', 'a verification cannot be created already approved', 'initial');
  insert into identity.verifications (subject_type, subject_id, type, submitted_by)
  values ('organization', v_org, 'business_license', tests.fx('outsider')) returning id into v_ver;
  perform tests.eq((select status::text || '/' || (submitted_by = tests.fx('host'))::text from identity.verifications where id = v_ver),
                   'pending/true', 'verification starts pending and is attributed to the caller');
  update identity.verifications set status = 'approved' where id = v_ver;   -- RLS: admins only
  perform tests.eq((select status::text from identity.verifications where id = v_ver), 'pending',
                   'subject owner cannot approve their own verification');
  perform tests.as_user(tests.fx('outsider'));
  perform tests.throws(format($q$insert into identity.verifications (subject_type, subject_id, type) values ('organization', %L, 'business_license')$q$, v_org),
                       '42501', 'cannot submit verification for someone else''s org');
  perform tests.as_user(tests.fx('admin'));
  update identity.verifications set status = 'approved', review_note = 'license checked' where id = v_ver;
  update identity.organizations set status = 'verified' where id = v_org;
  perform tests.eq((select reviewed_by from identity.verifications where id = v_ver), tests.fx('admin'), 'reviewer recorded');

  -- ------------------------------------------------------- audit + outbox sweep
  perform tests.as_system();
  for r in
    select distinct tgrelid::regclass::text as tbl from pg_trigger where tgname = 'zz_audit_and_emit'
  loop
    continue when not exists (select 1 from infra.audit_log where entity_type = r.tbl)
                  and r.tbl in ('identity.user_identities', 'marketplace.space_units', 'legal.agreement_parties',
                                'legal.agreement_versions', 'legal.signatures', 'legal.consents', 'legal.disputes',
                                'collaboration.rooms', 'collaboration.room_members', 'collaboration.documents',
                                'trust.reports');   -- not exercised in this file
    perform tests.ok(
      (select count(*) from infra.audit_log where entity_type = r.tbl)
        = (select count(*) from infra.outbox_events where aggregate_type = r.tbl),
      format('%s: one outbox event per audit row', r.tbl));
  end loop;

  for r in select unnest(array[
    'identity.organizations', 'identity.org_members', 'identity.verifications', 'identity.platform_roles',
    'marketplace.spaces', 'marketplace.pricing_rules', 'marketplace.bookings',
    'projects.projects', 'projects.project_roles', 'projects.project_members',
    'matching.match_runs', 'matching.match_candidates', 'matching.match_decisions',
    'collaboration.contributions', 'trust.reviews', 'trust.reports']) as tbl
  loop
    perform tests.ok(exists (select 1 from infra.audit_log where entity_type = r.tbl)
                     and exists (select 1 from infra.outbox_events where aggregate_type = r.tbl),
                     format('%s writes audit_log + outbox_events', r.tbl));
  end loop;

  perform tests.ok(exists (select 1 from infra.audit_log
                            where entity_type = 'collaboration.contributions' and action = 'contribution.status_changed'
                              and before ->> 'status' = 'pending' and after ->> 'status' = 'approved'
                              and actor_id = tests.fx('founder')),
                   'audit_log keeps before/after snapshots and the actor for an approval');
end $$;

rollback;
