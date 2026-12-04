-- Supabase platform integration: the auth.users bridge, Storage bucket rules
-- and the Realtime publication. These objects exist only on a real Supabase
-- database; on plain PostgreSQL (run.sh --fresh) the file reports a skip.
begin;

do $$
begin
  if to_regclass('storage.objects') is null or to_regclass('auth.identities') is null then
    raise notice 'SKIP 07_supabase_platform: not a Supabase database';
  end if;
end $$;

select tests.build_fixtures() where to_regclass('storage.objects') is not null;

-- ============================================================================
-- 1. auth.users -> identity.users / identity.profiles
-- ============================================================================
do $$
declare
  v uuid := gen_random_uuid();
begin
  if to_regclass('storage.objects') is null then return; end if;

  perform tests.ok(exists (select 1 from pg_trigger where tgrelid = 'auth.users'::regclass and tgname = 'on_auth_user_created'),
                   'auth bridge: insert trigger installed on auth.users');
  perform tests.ok(exists (select 1 from pg_trigger where tgrelid = 'auth.users'::regclass and tgname = 'on_auth_user_updated'),
                   'auth bridge: update trigger installed on auth.users');
  perform tests.ok(exists (select 1 from pg_constraint where conname = 'users_auth_fk'
                                                       and conrelid = 'identity.users'::regclass
                                                       and confrelid = 'auth.users'::regclass),
                   'identity.users.id references auth.users.id');

  perform tests.as_system();
  insert into auth.users (id, email, phone, raw_user_meta_data)
  values (v, 'bridge@example.test', null, '{"full_name": "Bridge Person"}');

  perform tests.eq((select email from identity.users where id = v), 'bridge@example.test', 'signup creates identity.users with email');
  perform tests.eq((select display_name from identity.profiles where user_id = v), 'Bridge Person', 'signup creates profile from metadata');

  update auth.users set email = 'bridge2@example.test' where id = v;
  perform tests.eq((select email from identity.users where id = v), 'bridge2@example.test', 'email change in auth mirrors to identity.users');

  perform tests.as_user(v);
  perform tests.eq(auth.uid(), v, 'auth.uid() resolves the JWT subject on Supabase');
  perform tests.eq(tests.visible('select 1 from identity.users'), 1::bigint, 'a user sees only their own identity.users row');
  perform tests.throws(format($q$update identity.users set email = 'evil@example.test' where id = %L$q$, v),
                       '42501', 'users cannot rewrite their mirrored email');
  perform tests.throws(format($q$insert into identity.users (id, email) values (%L, 'x@example.test')$q$, gen_random_uuid()),
                       '42501', 'users cannot insert identity rows directly');
  perform tests.lives($q$update identity.profiles set bio = 'hello' where user_id = auth.uid()$q$, 'user can edit own profile');

  perform tests.as_user(tests.fx('outsider'));
  perform tests.eq(tests.visible(format('select 1 from identity.users where id = %L', v)), 0::bigint,
                   'another user cannot read identity.users of someone else');
  perform tests.as_system();
end $$;

-- ============================================================================
-- 2. Storage buckets and storage.objects policies
-- ============================================================================
do $$
declare
  b text;
  v_guest uuid := tests.fx('guest');
  v_outsider uuid := tests.fx('outsider');
  v_doc text;
  v_n bigint;
begin
  if to_regclass('storage.objects') is null then return; end if;
  perform tests.as_system();

  perform tests.eq((select count(*) from storage.buckets where id in ('avatars','space-media','documents','verification')),
                   4::bigint, 'storage: the 4 platform buckets exist');
  perform tests.ok((select public from storage.buckets where id = 'avatars') and (select public from storage.buckets where id = 'space-media'),
                   'storage: avatars and space-media are public buckets');
  perform tests.ok(not (select public from storage.buckets where id = 'documents') and not (select public from storage.buckets where id = 'verification'),
                   'storage: documents and verification are private buckets');

  foreach b in array array['avatars', 'space-media', 'documents', 'verification'] loop
    perform tests.as_user(v_guest);
    perform tests.lives(format($q$insert into storage.objects (bucket_id, name) values (%L, %L)$q$, b, v_guest || '/own.bin'),
                        format('storage[%s]: owner can upload under their own prefix', b));
    perform tests.eq(tests.visible(format($q$select 1 from storage.objects where bucket_id = %L and name = %L$q$, b, v_guest || '/own.bin')),
                     1::bigint, format('storage[%s]: owner can read their own object', b));
    perform tests.throws(format($q$insert into storage.objects (bucket_id, name) values (%L, %L)$q$, b, v_outsider || '/planted.bin'),
                         '42501', format('storage[%s]: cannot upload under another user''s prefix', b));
    perform tests.throws(format($q$insert into storage.objects (bucket_id, name) values (%L, 'root.bin')$q$, b),
                         '42501', format('storage[%s]: cannot upload outside a user prefix', b));
    perform tests.lives(format($q$update storage.objects set metadata = '{"v": 2}' where bucket_id = %L and name = %L$q$, b, v_guest || '/own.bin'),
                        format('storage[%s]: owner can update their object', b));

    perform tests.as_user(v_outsider);
    perform tests.eq(tests.visible(format($q$select 1 from storage.objects where bucket_id = %L and name = %L$q$, b, v_guest || '/own.bin')),
                     0::bigint, format('storage[%s]: other users cannot list someone else''s object', b));
    with u as (
      update storage.objects set metadata = '{"pwned": true}' where bucket_id = b and name = v_guest || '/own.bin' returning 1)
    select count(*) into v_n from u;
    perform tests.eq(v_n, 0::bigint, format('storage[%s]: other users cannot overwrite someone else''s object', b));

    perform tests.as_anon();
    perform tests.throws(format($q$insert into storage.objects (bucket_id, name) values (%L, 'anon/x.bin')$q$, b),
                         '42501', format('storage[%s]: anonymous uploads rejected', b));
  end loop;

  -- private bucket read access follows infra.files RLS
  v_doc := v_guest || '/contract.pdf';
  perform tests.as_user(v_guest);
  insert into storage.objects (bucket_id, name) values ('documents', v_doc);
  insert into infra.files (owner_id, bucket, path, mime, size, visibility)
  values (v_guest, 'documents', v_doc, 'application/pdf', 1024, 'private');
  perform tests.as_user(v_outsider);
  perform tests.eq(tests.visible(format($q$select 1 from storage.objects where bucket_id = 'documents' and name = %L$q$, v_doc)),
                   0::bigint, 'storage: private document hidden while its infra.files row is private');
  perform tests.as_user(v_guest);
  update infra.files set visibility = 'public' where bucket = 'documents' and path = v_doc;
  perform tests.as_user(v_outsider);
  perform tests.eq(tests.visible(format($q$select 1 from storage.objects where bucket_id = 'documents' and name = %L$q$, v_doc)),
                   1::bigint, 'storage: private-bucket read follows infra.files visibility');

  -- deletes (storage may guard direct deletes; the API sets this flag itself)
  perform set_config('storage.allow_delete_query', 'true', true);
  perform tests.as_user(v_outsider);
  with d as (delete from storage.objects where bucket_id = 'avatars' and name = v_guest || '/own.bin' returning 1)
  select count(*) into v_n from d;
  perform tests.eq(v_n, 0::bigint, 'storage: other users cannot delete someone else''s object');
  perform tests.as_user(v_guest);
  with d as (delete from storage.objects where bucket_id = 'avatars' and name = v_guest || '/own.bin' returning 1)
  select count(*) into v_n from d;
  perform tests.eq(v_n, 1::bigint, 'storage: owner can delete their own object');
  perform tests.as_system();
end $$;

-- ============================================================================
-- 3. Realtime: publication membership + subscriber authorization (RLS)
--    postgres_changes delivers a row to a subscriber only if that subscriber's
--    JWT can SELECT it, so visibility per role is what gates the stream.
-- ============================================================================
do $$
declare
  t text;
  v_unit uuid := tests.fx('unit');
  v_booking uuid;
  v_room uuid;
  s timestamptz := tests.slot_start(20, 10);
begin
  if to_regclass('storage.objects') is null then return; end if;
  perform tests.as_system();

  foreach t in array array['collaboration.messages', 'infra.notifications', 'collaboration.tasks', 'marketplace.bookings'] loop
    perform tests.ok(exists (select 1 from pg_publication_tables
                              where pubname = 'supabase_realtime' and schemaname || '.' || tablename = t),
                     format('realtime: %s is in the supabase_realtime publication', t));
  end loop;
  perform tests.eq((select count(*) from pg_publication_tables
                     where pubname = 'supabase_realtime'
                       and schemaname in ('identity','legal','trust','private') ), 0::bigint,
                   'realtime: no identity/legal/trust/private tables are broadcast');
  perform tests.eq((select count(*) from pg_publication_tables
                     where pubname = 'supabase_realtime' and schemaname || '.' || tablename = 'infra.audit_log'), 0::bigint,
                   'realtime: audit_log is not broadcast');

  -- bookings stream
  perform tests.as_user(tests.fx('guest'));
  insert into marketplace.bookings (space_unit_id, requested_by, status, starts_at, ends_at)
  values (v_unit, tests.fx('guest'), 'pending_owner', s, s + interval '2 hours') returning id into v_booking;
  perform tests.as_user(tests.fx('host'));
  perform tests.eq(tests.visible(format('select 1 from marketplace.bookings where id = %L', v_booking)), 1::bigint,
                   'realtime[bookings]: host receives booking changes for their unit');
  update marketplace.bookings set status = 'confirmed' where id = v_booking;
  perform tests.as_user(tests.fx('outsider'));
  perform tests.eq(tests.visible(format('select 1 from marketplace.bookings where id = %L', v_booking)), 0::bigint,
                   'realtime[bookings]: unrelated user receives nothing');

  -- room for messages/tasks
  perform tests.as_user(tests.fx('guest'));
  insert into collaboration.rooms (type, booking_id) values ('booking', v_booking) returning id into v_room;
  insert into collaboration.messages (room_id, sender_id, body) values (v_room, tests.fx('guest'), 'arriving at 10');
  insert into collaboration.tasks (room_id, title) values (v_room, 'bring projector cable');
  perform tests.as_user(tests.fx('host'));
  perform tests.eq(tests.visible(format('select 1 from collaboration.messages where room_id = %L', v_room)), 1::bigint,
                   'realtime[messages]: room member receives messages');
  perform tests.eq(tests.visible(format('select 1 from collaboration.tasks where room_id = %L', v_room)), 1::bigint,
                   'realtime[tasks]: room member receives tasks');
  perform tests.as_user(tests.fx('outsider'));
  perform tests.eq(tests.visible(format('select 1 from collaboration.messages where room_id = %L', v_room)), 0::bigint,
                   'realtime[messages]: non-member receives nothing');
  perform tests.eq(tests.visible(format('select 1 from collaboration.tasks where room_id = %L', v_room)), 0::bigint,
                   'realtime[tasks]: non-member receives nothing');

  -- notifications stream
  perform tests.as_system();
  insert into infra.notifications (user_id, type, payload) values (tests.fx('guest'), 'booking.confirmed', '{}');
  perform tests.as_user(tests.fx('guest'));
  perform tests.eq(tests.visible('select 1 from infra.notifications'), 1::bigint,
                   'realtime[notifications]: recipient receives their notification');
  perform tests.as_user(tests.fx('outsider'));
  perform tests.eq(tests.visible('select 1 from infra.notifications'), 0::bigint,
                   'realtime[notifications]: other users receive nothing');
  perform tests.as_anon();
  perform tests.throws('select 1 from infra.notifications', '42501', 'realtime[notifications]: anon cannot subscribe');
  perform tests.as_system();
end $$;

rollback;
