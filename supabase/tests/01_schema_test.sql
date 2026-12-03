-- Structural checks: every table has RLS, mutable tables carry the standard
-- columns, PKs default to UUIDv7, state machines and append-only guards exist.
begin;

do $$
declare
  r record;
  v_immutable text[] := array[
    'infra.audit_log', 'legal.agreement_versions', 'legal.signatures',
    'marketplace.booking_status_history', 'projects.project_events',
    'matching.match_decisions', 'collaboration.task_events',
    -- link / reference rows without independent lifecycle
    'identity.user_sectors', 'identity.platform_roles', 'marketplace.space_amenities',
    'projects.project_role_skills', 'trust.review_dimensions', 'matching.match_runs',
    -- consents.version is the policy version; consents are immutable apart from revocation
    'legal.consents'];
  v_tables int := 0;
begin
  for r in
    select n.nspname as s, c.relname as t, c.relrowsecurity as rls
      from pg_class c join pg_namespace n on n.oid = c.relnamespace
     where c.relkind = 'r'
       and n.nspname in ('identity','marketplace','projects','matching','collaboration','legal','trust','infra')
  loop
    v_tables := v_tables + 1;
    perform tests.ok(r.rls, format('RLS enabled on %s.%s', r.s, r.t));

    if not (r.s || '.' || r.t) = any (v_immutable) then
      perform tests.ok(
        (select count(*) = 3 from information_schema.columns
          where table_schema = r.s and table_name = r.t
            and (column_name, data_type) in (('created_at', 'timestamp with time zone'),
                                             ('updated_at', 'timestamp with time zone'),
                                             ('version', 'integer'))),
        format('%s.%s has created_at/updated_at timestamptz and version int', r.s, r.t));
      perform tests.ok(
        exists (select 1 from pg_trigger where tgrelid = format('%I.%I', r.s, r.t)::regclass and tgname = 'zz_touch_row'),
        format('%s.%s has the touch/optimistic-lock trigger', r.s, r.t));
    end if;
  end loop;
  perform tests.ok(v_tables >= 52, format('all domain tables created (%s)', v_tables));

  -- every timestamp column is timestamptz
  perform tests.eq(
    (select count(*) from information_schema.columns
      where table_schema in ('identity','marketplace','projects','matching','collaboration','legal','trust','infra')
        and data_type = 'timestamp without time zone'), 0::bigint,
    'no timestamp-without-time-zone columns');

  -- uuid primary keys default to uuidv7
  perform tests.eq(
    (select count(*) from information_schema.columns c
       join information_schema.table_constraints tc
         on tc.table_schema = c.table_schema and tc.table_name = c.table_name and tc.constraint_type = 'PRIMARY KEY'
       join information_schema.key_column_usage k
         on k.constraint_name = tc.constraint_name and k.table_schema = c.table_schema and k.column_name = c.column_name
      where c.table_schema in ('identity','marketplace','projects','matching','collaboration','legal','trust','infra')
        and c.column_name = 'id'
        and coalesce(c.column_default, '') not like '%uuid_generate_v7%'
        and not (c.table_schema = 'identity' and c.table_name = 'users')),   -- users.id = auth.users.id
    0::bigint, 'all id primary keys default to private.uuid_generate_v7()');

  perform tests.eq(substr(private.uuid_generate_v7()::text, 15, 1), '7', 'uuid_generate_v7 sets version nibble 7');
  perform tests.eq(private.geohash_encode(57.64911, 10.40744, 11), 'u4pruydqqvj', 'geohash reference vector');

  -- append-only guards
  perform tests.ok(
    (select count(distinct tgrelid) from pg_trigger where tgname = 'a_append_only') = 7,
    'append-only trigger on the 7 log tables');

  -- state machines
  perform tests.ok(
    (select array_agg(distinct machine order by machine) from private.state_machine_transitions)
      @> array['agreement','booking','match','project','space'],
    'core state machines registered');

  perform tests.ok(
    exists (select 1 from pg_constraint where conname = 'bookings_no_overlap' and contype = 'x'),
    'bookings_no_overlap exclusion constraint exists');

  -- reference seed
  perform tests.ok((select count(*) from identity.locations where kind = 'district' and city = 'Dubai') >= 20, 'Dubai districts seeded');
  perform tests.ok((select count(*) from identity.sectors) >= 10, 'sectors seeded');
  perform tests.ok((select count(*) from identity.skills) >= 20, 'skills seeded');
  perform tests.ok((select count(*) from marketplace.amenities) >= 15, 'amenities seeded');
end $$;

rollback;
