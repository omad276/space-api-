-- Legal: frozen agreement versions, signature preconditions, auto-activation,
-- consents, disputes.
begin;
select tests.build_fixtures();

-- give the project a second member to sign with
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
  v_agr  uuid;
  v_v1   uuid;
  v_v2   uuid;
  v_hash text;
  v_disp uuid;
begin
  perform tests.as_user(tests.fx('outsider'));
  perform tests.throws(format($q$insert into legal.agreements (project_id, type, created_by) values (%L, 'partnership', %L)$q$,
                              v_project, tests.fx('outsider')),
                       '42501', 'outsiders cannot create agreements on a project');

  perform tests.as_user(tests.fx('founder'));
  insert into legal.agreements (project_id, type, title, created_by)
  values (v_project, 'partnership', 'Founders agreement', tests.fx('founder')) returning id into v_agr;

  insert into legal.agreement_versions (agreement_id, version, content_json, content_hash)
  values (v_agr, 42, '{"clauses": ["equity 60/40"]}', 'client-supplied-hash') returning id into v_v1;
  select content_hash into v_hash from legal.agreement_versions where id = v_v1;
  perform tests.eq((select version from legal.agreement_versions where id = v_v1), 1, 'version number assigned by DB');
  perform tests.eq(v_hash, encode(sha256(convert_to('{"clauses": ["equity 60/40"]}'::jsonb::text, 'UTF8')), 'hex'),
                   'content_hash computed by DB (client value ignored)');

  insert into legal.agreement_versions (agreement_id, content_json, content_hash)
  values (v_agr, '{"clauses": ["equity 55/45"]}', '') returning id into v_v2;
  perform tests.eq((select version from legal.agreement_versions where id = v_v2), 2, 'second version is 2');

  -- --------------------------------------------------------- immutability
  perform tests.throws(format($q$update legal.agreement_versions set content_json = '{}' where id = %L$q$, v_v1),
                       '42501', 'agreement_versions reject UPDATE (users have no grant)');
  perform tests.throws(format($q$delete from legal.agreement_versions where id = %L$q$, v_v1),
                       '42501', 'agreement_versions reject DELETE');
  perform tests.as_system();
  perform tests.throws(format($q$update legal.agreement_versions set content_json = '{}' where id = %L$q$, v_v1),
                       '42501', 'agreement_versions reject UPDATE even for the system role', 'append-only');
  perform tests.throws(format($q$delete from legal.agreement_versions where id = %L$q$, v_v1),
                       '42501', 'agreement_versions reject DELETE even for the system role', 'append-only');
  perform tests.throws('truncate legal.agreement_versions', null, 'agreement_versions reject TRUNCATE');
  perform tests.throws('truncate infra.audit_log', '42501', 'audit_log rejects TRUNCATE', 'append-only');
  perform tests.throws('update infra.audit_log set action = ''x''', '42501', 'audit_log rejects UPDATE', 'append-only');
  perform tests.throws('delete from infra.audit_log', '42501', 'audit_log rejects DELETE', 'append-only');

  -- --------------------------------------------------------- signature preconditions
  perform tests.as_user(tests.fx('founder'));
  perform tests.throws(format($q$update legal.agreements set status = 'pending_signature' where id = %L$q$, v_agr),
                       '23514', 'cannot send for signature without a current version', 'current version');
  update legal.agreements set current_version_id = v_v2 where id = v_agr;
  perform tests.throws(format($q$update legal.agreements set status = 'pending_signature' where id = %L$q$, v_agr),
                       '23514', 'cannot send for signature without parties', 'party');
  insert into legal.agreement_parties (agreement_id, user_id, role) values
    (v_agr, tests.fx('founder'), 'owner'), (v_agr, tests.fx('talent'), 'partner');

  perform tests.throws(format($q$insert into legal.signatures (agreement_version_id, user_id, method) values (%L, %L, 'click_wrap')$q$,
                              v_v2, tests.fx('founder')),
                       '23514', 'no signature while the agreement is still draft', 'cannot be signed');
  perform tests.throws(format($q$insert into legal.signatures (agreement_version_id, user_id, method) values (%L, %L, 'click_wrap')$q$,
                              gen_random_uuid(), tests.fx('founder')),
                       '23514', 'no signature without a frozen agreement version', 'frozen agreement version');

  update legal.agreements set status = 'pending_signature' where id = v_agr;
  perform tests.throws(format($q$update legal.agreements set current_version_id = %L where id = %L$q$, v_v1, v_agr),
                       '23514', 'current version is frozen once out of draft', 'frozen');
  perform tests.throws(format($q$insert into legal.agreement_versions (agreement_id, content_json, content_hash) values (%L, '{}', '')$q$, v_agr),
                       '23514', 'no new versions once out of draft', 'draft');
  perform tests.throws(format($q$insert into legal.signatures (agreement_version_id, user_id, method) values (%L, %L, 'click_wrap')$q$,
                              v_v1, tests.fx('founder')),
                       '23514', 'superseded version cannot be signed', 'current agreement version');
  perform tests.throws(format($q$update legal.agreements set status = 'active' where id = %L$q$, v_agr),
                       '23514', 'cannot activate before everyone signs', 'sign');

  insert into legal.signatures (agreement_version_id, user_id, method, evidence)
  values (v_v2, tests.fx('talent'), 'typed_name', '{"typed": "Founder"}');
  perform tests.eq((select user_id from legal.signatures where agreement_version_id = v_v2), tests.fx('founder'),
                   'signature user_id forced to the caller');
  perform tests.eq((select content_hash from legal.signatures where agreement_version_id = v_v2), (select content_hash from legal.agreement_versions where id = v_v2),
                   'signature pins the signed content hash');
  perform tests.eq((select host(ip) from legal.signatures where agreement_version_id = v_v2), '203.0.113.7', 'signature captures client IP');
  perform tests.eq((select status::text from legal.agreements where id = v_agr), 'pending_signature', 'still pending with one of two signatures');
  perform tests.throws(format($q$delete from legal.signatures where agreement_version_id = %L$q$, v_v2), '42501', 'signatures cannot be deleted');

  perform tests.as_user(tests.fx('outsider'));
  perform tests.throws(format($q$insert into legal.signatures (agreement_version_id, user_id, method) values (%L, %L, 'click_wrap')$q$,
                              v_v2, tests.fx('outsider')),
                       '42501', 'a non-party cannot sign', 'not a party');
  perform tests.eq(tests.visible(format('select 1 from legal.agreements where id = %L', v_agr)), 0::bigint, 'outsider cannot see the agreement');
  perform tests.eq(tests.visible(format('select 1 from legal.agreement_versions where agreement_id = %L', v_agr)), 0::bigint, 'outsider cannot read agreement text');

  perform tests.as_user(tests.fx('talent'));
  perform tests.eq(tests.visible(format('select 1 from legal.agreement_versions where agreement_id = %L', v_agr)), 2::bigint, 'party can read agreement text');
  insert into legal.signatures (agreement_version_id, user_id, method) values (v_v2, tests.fx('talent'), 'click_wrap');
  perform tests.eq((select status::text from legal.agreements where id = v_agr), 'active', 'agreement auto-activates when all required parties signed');
  perform tests.ok((select effective_at is not null from legal.agreements where id = v_agr), 'effective_at stamped');
  perform tests.as_user(tests.fx('founder'));
  perform tests.throws(format($q$update legal.agreements set status = 'draft' where id = %L$q$, v_agr),
                       '23514', 'active agreement cannot go back to draft');
  perform tests.as_user(tests.fx('talent'));

  -- --------------------------------------------------------- consents
  insert into legal.consents (user_id, type, version) values (tests.fx('talent'), 'terms_of_service', '2026-01');
  perform tests.throws($q$insert into legal.consents (user_id, type, version) values (auth.uid(), 'terms_of_service', '2026-01')$q$,
                       '23505', 'duplicate active consent rejected');
  perform tests.throws($q$update legal.consents set version = '2099' where type = 'terms_of_service'$q$,
                       '42501', 'consent terms are immutable', 'immutable');
  update legal.consents set revoked_at = now() where type = 'terms_of_service';
  perform tests.throws($q$update legal.consents set revoked_at = null where type = 'terms_of_service'$q$,
                       '42501', 'revocation is one-way');

  -- --------------------------------------------------------- disputes
  insert into legal.disputes (subject_type, subject_id, opened_by, description)
  values ('agreement', v_agr, tests.fx('talent'), 'equity split not honored') returning id into v_disp;
  perform tests.throws(format($q$update legal.disputes set status = 'under_review' where id = %L$q$, v_disp),
                       '42501', 'opener cannot progress their own dispute');
  perform tests.as_user(tests.fx('outsider'));
  perform tests.throws(format($q$insert into legal.disputes (subject_type, subject_id, opened_by, description) values ('agreement', %L, auth.uid(), 'x')$q$, v_agr),
                       '42501', 'outsider cannot open a dispute on someone else''s agreement');
  perform tests.as_user(tests.fx('admin'));
  update legal.disputes set status = 'under_review' where id = v_disp;
  update legal.disputes set status = 'resolved', resolution = 'mediated' where id = v_disp;
  perform tests.eq((select resolved_by from legal.disputes where id = v_disp), tests.fx('admin'), 'resolver recorded');

  perform tests.as_system();
  perform tests.eq((select count(*) from infra.outbox_events where aggregate_type = 'legal.signatures'), 2::bigint,
                   'every signature emits an outbox event');
  perform tests.ok(exists (select 1 from infra.outbox_events where aggregate_id = v_agr and event_type = 'agreement.status_changed'
                                                     and payload ->> 'to' = 'active'),
                   'activation emits agreement.status_changed');
end $$;

rollback;
