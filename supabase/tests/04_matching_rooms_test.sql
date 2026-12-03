-- Matching (open role required, decision flow, acceptance side effects),
-- room creation rules, automatic room membership, message privacy.
begin;
select tests.build_fixtures();

do $$
declare
  v_project uuid := tests.fx('project');
  v_role    uuid := tests.fx('role');
  v_draft_role uuid;
  v_run     uuid;
  v_cand    uuid;
  v_cand2   uuid;
  v_room    uuid;
  v_booking uuid;
  v_broom   uuid;
  v_msg     uuid;
begin
  perform tests.as_user(tests.fx('founder'));
  insert into projects.project_roles (project_id, title, status) values (v_project, 'CMO', 'draft')
  returning id into v_draft_role;
  insert into matching.match_runs (project_id, algorithm_version, created_by)
  values (v_project, 'manual-v1', tests.fx('founder')) returning id into v_run;

  -- -------------------------------------------------------- no match without an open role
  perform tests.throws(format($q$insert into matching.match_candidates (match_run_id, project_id, role_id, user_id, score)
                                 values (%L, %L, %L, %L, 0.8)$q$, v_run, v_project, v_draft_role, tests.fx('talent')),
                       '23514', 'candidate for a draft (not open) role is rejected', 'open project role');
  perform tests.throws(format($q$insert into matching.match_candidates (match_run_id, project_id, role_id, user_id, score)
                                 values (%L, %L, %L, %L, 0.8)$q$, v_run, v_project, gen_random_uuid(), tests.fx('talent')),
                       '23514', 'candidate for a non-existent role is rejected', 'open project role');

  -- -------------------------------------------------------- room before any accepted match
  perform tests.throws(format($q$insert into collaboration.rooms (type, project_id) values ('project', %L)$q$, v_project),
                       '23514', 'project room without an accepted match is rejected', 'accepted match');

  insert into matching.match_candidates (match_run_id, project_id, role_id, user_id, score, breakdown)
  values (v_run, v_project, v_role, tests.fx('talent'), 0.91, '{"skills": 0.95, "location": 0.8}')
  returning id into v_cand;
  insert into matching.match_candidates (match_run_id, project_id, role_id, user_id, score)
  values (v_run, v_project, v_role, tests.fx('outsider'), 0.55)
  returning id into v_cand2;
  perform tests.throws(format($q$insert into matching.match_candidates (match_run_id, project_id, role_id, user_id, score)
                                 values (%L, %L, %L, %L, 0.5)$q$, v_run, v_project, v_role, tests.fx('talent')),
                       '23505', 'UNIQUE (match_run_id, project_id, user_id)');

  -- -------------------------------------------------------- decisions
  perform tests.throws(format($q$insert into matching.match_decisions (candidate_id, decision) values (%L, 'accept')$q$, v_cand),
                       '23514', 'cannot accept straight from proposed (state machine)');
  perform tests.throws(format($q$insert into matching.match_decisions (candidate_id, decision) values (%L, 'interested')$q$, v_cand),
                       '42501', 'manager cannot express interest on the candidate''s behalf');

  perform tests.as_user(tests.fx('talent'));
  perform tests.eq(tests.visible(format('select 1 from projects.projects where id = %L', v_project)), 1::bigint,
                   'a proposed candidate can see the private project');
  perform tests.eq(tests.visible(format('select 1 from matching.match_candidates where project_id = %L', v_project)), 1::bigint,
                   'candidate sees only their own candidacy');
  perform tests.throws(format($q$update matching.match_candidates set status = 'accepted' where id = %L$q$, v_cand),
                       '42501', 'candidates cannot update match status directly');
  insert into matching.match_decisions (candidate_id, decision) values (v_cand, 'interested');
  perform tests.throws(format($q$insert into matching.match_decisions (candidate_id, decision) values (%L, 'accept')$q$, v_cand),
                       '42501', 'candidate cannot accept themselves');

  perform tests.as_user(tests.fx('outsider'));
  insert into matching.match_decisions (candidate_id, decision) values (v_cand2, 'interested');

  perform tests.as_user(tests.fx('founder'));
  insert into matching.match_decisions (candidate_id, decision, reason) values (v_cand, 'accept', 'great fit');

  perform tests.eq((select status::text from matching.match_candidates where id = v_cand), 'accepted', 'candidate accepted');
  perform tests.ok(exists (select 1 from projects.project_members
                            where project_id = v_project and user_id = tests.fx('talent') and role_id = v_role and status = 'active'),
                   'accepted candidate becomes an active project member');
  perform tests.eq((select status::text from projects.project_roles where id = v_role), 'filled', 'single-seat role is filled');
  perform tests.eq((select status::text from matching.match_candidates where id = v_cand2), 'expired',
                   'competing candidate lapses when the role fills');
  perform tests.eq((select status::text from projects.projects where id = v_project), 'matched', 'project moves active -> matched');
  perform tests.throws(format($q$insert into matching.match_candidates (match_run_id, project_id, role_id, user_id, score)
                                 values (%L, %L, %L, %L, 0.7)$q$, v_run, v_project, v_role, tests.fx('guest')),
                       '23514', 'no new match once the role is filled', 'open project role');
  perform tests.throws(format($q$update projects.projects set status = 'completed' where id = %L$q$, v_project),
                       '23514', 'project state machine rejects matched -> completed');

  -- -------------------------------------------------------- project room
  insert into collaboration.rooms (type, project_id, name) values ('project', v_project, 'core team')
  returning id into v_room;
  perform tests.eq((select count(*) from collaboration.room_members where room_id = v_room and status = 'active'), 2::bigint,
                   'project room seeded with active project members (founder + talent)');

  perform tests.as_user(tests.fx('talent'));
  insert into collaboration.messages (room_id, sender_id, body) values (v_room, tests.fx('founder'), 'hello team')
  returning id into v_msg;
  perform tests.eq((select sender_id from collaboration.messages where id = v_msg), tests.fx('talent'), 'sender_id forced to caller');

  perform tests.as_user(tests.fx('outsider'));
  perform tests.eq(tests.visible(format('select 1 from collaboration.messages where room_id = %L', v_room)), 0::bigint,
                   'non-members cannot read room messages');
  perform tests.throws(format($q$insert into collaboration.messages (room_id, sender_id, body) values (%L, %L, 'spam')$q$, v_room, tests.fx('outsider')),
                       '42501', 'non-members cannot post');
  perform tests.throws(format($q$insert into collaboration.room_members (room_id, user_id) values (%L, %L)$q$, v_room, tests.fx('outsider')),
                       '42501', 'non-members cannot join a room by themselves');

  -- member leaves the project -> loses room access
  perform tests.as_user(tests.fx('talent'));
  update projects.project_members set status = 'left' where project_id = v_project and user_id = tests.fx('talent');
  perform tests.eq(tests.visible(format('select 1 from collaboration.messages where room_id = %L', v_room)), 0::bigint,
                   'leaving the project removes room access');
  perform tests.as_user(tests.fx('founder'));
  perform tests.eq(tests.visible(format('select 1 from collaboration.messages where room_id = %L', v_room)), 1::bigint,
                   'remaining members still read messages');

  -- -------------------------------------------------------- booking room needs a confirmed booking
  perform tests.as_user(tests.fx('guest'));
  insert into marketplace.bookings (space_unit_id, requested_by, status, starts_at, ends_at)
  values (tests.fx('unit'), tests.fx('guest'), 'pending_owner', tests.slot_start(20, 10), tests.slot_start(20, 12))
  returning id into v_booking;
  perform tests.throws(format($q$insert into collaboration.rooms (type, booking_id) values ('booking', %L)$q$, v_booking),
                       '23514', 'booking room for an unconfirmed booking is rejected', 'confirmed booking');
  perform tests.as_user(tests.fx('host'));
  update marketplace.bookings set status = 'confirmed' where id = v_booking;
  perform tests.as_user(tests.fx('guest'));
  insert into collaboration.rooms (type, booking_id) values ('booking', v_booking) returning id into v_broom;
  perform tests.eq((select count(*) from collaboration.room_members where room_id = v_broom), 2::bigint,
                   'booking room seeded with guest and host');
  perform tests.as_user(tests.fx('founder'));
  perform tests.eq(tests.visible(format('select 1 from collaboration.rooms where id = %L', v_broom)), 0::bigint,
                   'unrelated user cannot see the booking room');

  -- -------------------------------------------------------- audit trail for matching
  perform tests.as_system();
  perform tests.ok(exists (select 1 from infra.outbox_events where aggregate_id = v_cand and event_type = 'match.status_changed'
                                                     and payload ->> 'to' = 'accepted'),
                   'outbox has match.status_changed -> accepted');
  perform tests.ok(exists (select 1 from infra.audit_log where entity_type = 'projects.project_members' and action = 'project_member.created'
                                                  and after ->> 'user_id' = tests.fx('talent')::text),
                   'audit_log has the membership created by acceptance');
  perform tests.ok(exists (select 1 from projects.project_events where project_id = v_project and event_type = 'project.status_changed'),
                   'project_events timeline records the status change');
end $$;

rollback;
