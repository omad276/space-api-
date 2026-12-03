-- Row Level Security: cross-tenant isolation for spaces, projects, profiles,
-- messages, audit/outbox; anon visibility; admin read-everything.
begin;
select tests.build_fixtures();

do $$
declare
  v_space  uuid := tests.fx('space');
  v_space2 uuid := tests.fx('space2');
  v_project uuid := tests.fx('project');
begin
  -- ------------------------------------------------------------ anon
  perform tests.as_anon();
  perform tests.eq(tests.visible('select 1 from marketplace.spaces'), 1::bigint, 'anon sees only the published space');
  perform tests.eq(tests.visible(format('select 1 from marketplace.space_units where space_id = %L', v_space2)), 0::bigint,
                   'anon cannot see units of a draft space');
  perform tests.eq(tests.visible('select 1 from identity.locations'), 22::bigint, 'anon can read reference locations');
  perform tests.eq(tests.visible('select 1 from projects.projects'), 0::bigint, 'anon cannot see a private project');
  perform tests.throws('select 1 from marketplace.bookings', '42501', 'anon has no access to bookings');
  perform tests.throws('select 1 from identity.users', '42501', 'anon has no access to users');
  perform tests.throws('insert into identity.sectors (slug, name_ar, name_en) values (''x'', ''x'', ''x'')', '42501',
                       'anon cannot write reference data');

  -- ------------------------------------------------------------ cross-tenant spaces
  perform tests.as_user(tests.fx('host'));
  perform tests.eq(tests.visible(format('select 1 from marketplace.spaces where id = %L', v_space2)), 0::bigint,
                   'host cannot see another owner''s draft space');
  update marketplace.spaces set title = 'pwned' where id = v_space2;
  perform tests.throws(format($q$insert into marketplace.space_units (space_id, name, unit_type) values (%L, 'evil', 'desk')$q$, v_space2),
                       '42501', 'host cannot add units to another owner''s space');
  perform tests.throws(format($q$insert into marketplace.space_blackouts (space_unit_id, starts_at, ends_at) values (%L, now(), now() + interval '1 day')$q$, tests.fx('unit2')),
                       '42501', 'host cannot black out another owner''s unit');

  perform tests.as_user(tests.fx('host2'));
  perform tests.eq((select title from marketplace.spaces where id = v_space2), 'Secret Draft Studio',
                   'cross-tenant update silently matched zero rows');
  update marketplace.spaces set title = 'pwned' where id = v_space;
  perform tests.throws(format($q$update marketplace.spaces set owner_user_id = %L where id = %L$q$, tests.fx('host'), v_space2),
                       '42501', 'owner_user_id cannot be reassigned by a user');
  perform tests.as_system();
  perform tests.eq((select title from marketplace.spaces where id = v_space), 'Marina Hub', 'published space untouched by another tenant');

  -- ------------------------------------------------------------ projects
  perform tests.as_user(tests.fx('outsider'));
  perform tests.eq(tests.visible(format('select 1 from projects.projects where id = %L', v_project)), 0::bigint,
                   'outsider cannot see a private project');
  perform tests.eq(tests.visible(format('select 1 from projects.project_roles where project_id = %L', v_project)), 0::bigint,
                   'outsider cannot see roles of a private project');
  perform tests.eq(tests.visible(format('select 1 from projects.project_members where project_id = %L', v_project)), 0::bigint,
                   'outsider cannot see project members');
  perform tests.throws(format($q$insert into projects.project_members (project_id, user_id) values (%L, %L)$q$, v_project, tests.fx('outsider')),
                       '42501', 'outsider cannot add themselves to a project');
  perform tests.throws(format($q$insert into matching.match_candidates (match_run_id, project_id, role_id, user_id, score)
                                 values (gen_random_uuid(), %L, %L, %L, 0.9)$q$, v_project, tests.fx('role'), tests.fx('outsider')),
                       '42501', 'outsider cannot propose themselves as a candidate');

  perform tests.as_user(tests.fx('founder'));
  perform tests.eq(tests.visible(format('select 1 from projects.project_members where project_id = %L', v_project)), 1::bigint,
                   'founder sees their membership');
  update projects.projects set visibility = 'public' where id = v_project;
  perform tests.as_anon();
  perform tests.eq(tests.visible(format('select 1 from projects.projects where id = %L', v_project)), 1::bigint,
                   'a public, active project is listed to anon');
  perform tests.as_user(tests.fx('outsider'));
  perform tests.eq(tests.visible(format('select 1 from projects.project_members where project_id = %L', v_project)), 0::bigint,
                   'public project still hides its member list from outsiders');

  -- ------------------------------------------------------------ profiles
  perform tests.as_user(tests.fx('talent'));
  update identity.profiles set is_public = false, headline = 'stealth' where user_id = tests.fx('talent');
  perform tests.as_user(tests.fx('outsider'));
  perform tests.eq(tests.visible(format('select 1 from identity.profiles where user_id = %L', tests.fx('talent'))), 0::bigint,
                   'private profile hidden from strangers');
  perform tests.eq(tests.visible(format('select 1 from identity.profiles where user_id = %L', tests.fx('host'))), 1::bigint,
                   'public profile visible');
  perform tests.eq(tests.visible('select 1 from identity.users'), 1::bigint, 'users table only exposes your own row');
  update identity.profiles set headline = 'pwned' where user_id = tests.fx('host');
  perform tests.throws(format($q$update identity.users set status = 'suspended' where id = %L$q$, tests.fx('outsider')),
                       '42501', 'users cannot change their own account status');

  perform tests.as_system();
  perform tests.ok((select headline is null from identity.profiles where user_id = tests.fx('host')),
                   'cannot edit someone else''s profile');

  -- ------------------------------------------------------------ audit / outbox / platform roles
  perform tests.as_user(tests.fx('outsider'));
  perform tests.eq(tests.visible('select 1 from infra.audit_log'), 0::bigint, 'regular users cannot read audit_log');
  perform tests.eq(tests.visible('select 1 from infra.outbox_events'), 0::bigint, 'regular users cannot read the outbox');
  perform tests.throws($q$insert into infra.outbox_events (aggregate_type, event_type) values ('x', 'y')$q$, '42501',
                       'regular users cannot write to the outbox');
  perform tests.throws(format($q$insert into identity.platform_roles (user_id, role) values (%L, 'admin')$q$, tests.fx('outsider')),
                       '42501', 'users cannot grant themselves admin');
  perform tests.throws('select infra.claim_outbox_events(10)', '42501', 'users cannot call the outbox dispatcher');

  -- ------------------------------------------------------------ admin
  perform tests.as_user(tests.fx('admin'));
  perform tests.eq(tests.visible('select 1 from marketplace.spaces'), 2::bigint, 'admin sees every space, drafts included');
  perform tests.ok(tests.visible('select 1 from infra.audit_log') > 0, 'admin can read audit_log');
  perform tests.ok(tests.visible('select 1 from projects.project_members') >= 1, 'admin can read memberships');

  -- ------------------------------------------------------------ service role
  perform tests.as_service();
  perform tests.ok(tests.visible('select 1 from infra.outbox_events') > 0, 'service_role reads the outbox');
  perform tests.ok((select count(*) from infra.claim_outbox_events(5)) between 1 and 5, 'service_role can claim outbox events');
end $$;

rollback;
