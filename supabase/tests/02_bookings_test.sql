-- Bookings: overlap exclusion, availability/blackouts/capacity, the booking
-- state machine and who may drive it, history, quotes, optimistic locking.
begin;
select tests.build_fixtures();

do $$
declare
  v_unit uuid := tests.fx('unit');
  v_b1 uuid; v_b2 uuid; v_b3 uuid;
  s timestamptz := tests.slot_start(10, 10);   -- 10 days ahead, 10:00 Dubai
begin
  -- ---------------------------------------------------------------- creation
  perform tests.as_user(tests.fx('guest'));
  insert into marketplace.bookings (space_unit_id, requested_by, status, starts_at, ends_at, guest_count)
  values (v_unit, tests.fx('outsider'), 'pending_owner', s, s + interval '2 hours', 4)
  returning id into v_b1;

  perform tests.eq((select requested_by from marketplace.bookings where id = v_b1), tests.fx('guest'),
                   'requested_by is forced to the caller');
  perform tests.eq((select total_amount from marketplace.bookings where id = v_b1), 200.00::private.money_amount,
                   'total_amount quoted by the DB (2h x 100)');

  -- ---------------------------------------------------------------- overlap
  perform tests.throws(format(
    $q$insert into marketplace.bookings (space_unit_id, requested_by, status, starts_at, ends_at)
       values (%L, %L, 'pending_owner', %L, %L)$q$,
    v_unit, tests.fx('guest'), s + interval '1 hour', s + interval '3 hours'),
    '23P01', 'overlapping pending_owner booking is rejected by the exclusion constraint', 'bookings_no_overlap');

  perform tests.as_system();
  perform tests.throws(format(
    $q$insert into marketplace.bookings (space_unit_id, requested_by, status, starts_at, ends_at)
       values (%L, %L, 'pending_owner', %L, %L)$q$,
    v_unit, tests.fx('outsider'), s, s + interval '30 minutes'),
    '23P01', 'overlap is rejected even for the system / service role', 'bookings_no_overlap');

  perform tests.as_user(tests.fx('outsider'));
  perform tests.lives(format(
    $q$insert into marketplace.bookings (space_unit_id, requested_by, status, starts_at, ends_at)
       values (%L, %L, 'pending_owner', %L, %L)$q$,
    v_unit, tests.fx('outsider'), s + interval '2 hours', s + interval '3 hours'),
    'back-to-back booking is allowed ([) ranges)');

  insert into marketplace.bookings (space_unit_id, requested_by, status, starts_at, ends_at)
  values (v_unit, tests.fx('outsider'), 'requested', s, s + interval '2 hours')
  returning id into v_b2;
  perform tests.ok(v_b2 is not null, 'a plain "requested" hold does not reserve the slot');

  perform tests.throws(format($q$update marketplace.bookings set status = 'pending_owner' where id = %L$q$, v_b2),
    '23P01', 'promoting the overlapping request to pending_owner is rejected');

  -- ---------------------------------------------------------------- transitions / actors
  perform tests.as_user(tests.fx('guest'));
  perform tests.throws(format($q$update marketplace.bookings set status = 'confirmed' where id = %L$q$, v_b1),
    '42501', 'requester cannot confirm their own booking');

  perform tests.as_user(tests.fx('host'));
  perform tests.throws(format($q$update marketplace.bookings set status = 'checked_in' where id = %L$q$, v_b1),
    '23514', 'state machine rejects pending_owner -> checked_in');
  perform tests.throws(format($q$update marketplace.bookings set total_amount = 1 where id = %L$q$, v_b1),
    '42501', 'host cannot rewrite the price');
  update marketplace.bookings set status = 'confirmed', status_reason = 'see you there' where id = v_b1;
  perform tests.eq((select status::text from marketplace.bookings where id = v_b1), 'confirmed', 'host confirms');

  perform tests.throws(format($q$update marketplace.bookings set status = 'requested' where id = %L$q$, v_b1),
    '23514', 'state machine rejects confirmed -> requested');

  perform tests.as_user(tests.fx('outsider'));
  perform tests.eq(tests.visible(format('select 1 from marketplace.bookings where id = %L', v_b1)), 0::bigint,
                   'an unrelated user cannot see the booking');
  update marketplace.bookings set status = 'cancelled' where id = v_b1;   -- RLS: matches 0 rows
  perform tests.as_system();
  perform tests.eq((select status::text from marketplace.bookings where id = v_b1), 'confirmed',
                   'an unrelated user cannot change the booking');

  -- cancellation frees the slot
  perform tests.as_user(tests.fx('guest'));
  update marketplace.bookings set status = 'cancelled', status_reason = 'plans changed' where id = v_b1;
  perform tests.as_user(tests.fx('outsider'));
  update marketplace.bookings set status = 'pending_owner' where id = v_b2;
  perform tests.eq((select status::text from marketplace.bookings where id = v_b2), 'pending_owner',
                   'cancelled booking releases the slot');

  -- history
  perform tests.as_user(tests.fx('guest'));
  perform tests.eq(
    (select string_agg(coalesce(from_status::text, '-') || '>' || to_status::text, ',' order by created_at, id)
       from marketplace.booking_status_history where booking_id = v_b1),
    '->pending_owner,pending_owner>confirmed,confirmed>cancelled', 'booking_status_history records every transition');
  perform tests.eq(
    (select reason from marketplace.booking_status_history where booking_id = v_b1 and to_status = 'cancelled'),
    'plans changed', 'history keeps the status reason');
  perform tests.throws(format($q$update marketplace.booking_status_history set reason = 'x' where booking_id = %L$q$, v_b1),
    '42501', 'history is not updatable by users');

  -- ---------------------------------------------------------------- availability rules / blackouts / capacity
  perform tests.as_user(tests.fx('host'));
  insert into marketplace.space_availability_rules (space_unit_id, weekday, start_time, end_time)
  select v_unit, wd, '09:00', '18:00' from generate_series(1, 7) wd;
  insert into marketplace.space_blackouts (space_unit_id, starts_at, ends_at, reason)
  values (v_unit, tests.slot_start(12, 0), tests.slot_start(13, 0), 'maintenance');

  perform tests.as_user(tests.fx('guest'));
  perform tests.throws(format(
    $q$insert into marketplace.bookings (space_unit_id, requested_by, status, starts_at, ends_at)
       values (%L, %L, 'pending_owner', %L, %L)$q$,
    v_unit, tests.fx('guest'), tests.slot_start(11, 17), tests.slot_start(11, 20)),
    '23514', 'booking outside opening hours is rejected', 'opening hours');
  perform tests.throws(format(
    $q$insert into marketplace.bookings (space_unit_id, requested_by, status, starts_at, ends_at)
       values (%L, %L, 'pending_owner', %L, %L)$q$,
    v_unit, tests.fx('guest'), tests.slot_start(12, 10), tests.slot_start(12, 11)),
    '23514', 'booking during a blackout is rejected', 'blackout');
  perform tests.throws(format(
    $q$insert into marketplace.bookings (space_unit_id, requested_by, status, starts_at, ends_at, guest_count)
       values (%L, %L, 'pending_owner', %L, %L, 7)$q$,
    v_unit, tests.fx('guest'), tests.slot_start(11, 10), tests.slot_start(11, 11)),
    '23514', 'guest_count above unit capacity is rejected', 'capacity');
  perform tests.throws(format(
    $q$insert into marketplace.bookings (space_unit_id, requested_by, status, starts_at, ends_at)
       values (%L, %L, 'pending_owner', now() - interval '1 day', now() - interval '23 hours')$q$,
    v_unit, tests.fx('guest')),
    '23514', 'bookings in the past are rejected', 'future');
  perform tests.throws(format(
    $q$insert into marketplace.bookings (space_unit_id, requested_by, status, starts_at, ends_at)
       values (%L, %L, 'pending_owner', %L, %L)$q$,
    tests.fx('unit2'), tests.fx('guest'), tests.slot_start(11, 10), tests.slot_start(11, 11)),
    null, 'unpublished space cannot be booked');

  insert into marketplace.bookings (space_unit_id, requested_by, status, starts_at, ends_at)
  values (v_unit, tests.fx('guest'), 'pending_owner', tests.slot_start(11, 9), tests.slot_start(11, 18))
  returning id into v_b3;
  perform tests.ok(v_b3 is not null, 'booking inside opening hours succeeds');
  perform tests.eq((select total_amount from marketplace.bookings where id = v_b3), 600.00::private.money_amount,
                   'quote caps a full day at the daily price');
  perform tests.ok(marketplace.is_unit_available(v_unit, tests.slot_start(11, 9), tests.slot_start(11, 10)) = false,
                   'is_unit_available() reports the held slot as busy');
  perform tests.ok(marketplace.is_unit_available(v_unit, tests.slot_start(14, 9), tests.slot_start(14, 10)),
                   'is_unit_available() reports a free slot as available');

  -- ---------------------------------------------------------------- optimistic locking
  perform tests.throws(format($q$update marketplace.bookings set notes = 'x', version = 99 where id = %L$q$, v_b3),
    '40001', 'stale version is rejected (optimistic lock)');
  update marketplace.bookings set notes = 'bring projector', version = 1 where id = v_b3;
  perform tests.eq((select version from marketplace.bookings where id = v_b3), 2, 'matching version bumps to 2');

  -- ---------------------------------------------------------------- audit + outbox
  perform tests.as_system();
  perform tests.eq(
    (select count(*) from infra.audit_log where entity_type = 'marketplace.bookings' and entity_id = v_b1), 3::bigint,
    'audit_log has created + 2 status changes for the booking');
  perform tests.eq(
    (select count(*) from infra.outbox_events where aggregate_type = 'marketplace.bookings' and aggregate_id = v_b1
        and event_type = 'booking.status_changed'), 2::bigint,
    'outbox has a booking.status_changed event per transition');
  perform tests.eq(
    (select payload ->> 'to' from infra.outbox_events where aggregate_id = v_b1 order by id desc limit 1), 'cancelled',
    'outbox payload carries from/to');
  perform tests.eq(
    (select actor_id from infra.audit_log where entity_id = v_b1 and action = 'booking.status_changed' order by id limit 1),
    tests.fx('host'), 'audit_log records the acting user');
  perform tests.eq(
    (select host(ip) from infra.audit_log where entity_id = v_b1 order by id limit 1), '203.0.113.7',
    'audit_log records the client IP from x-forwarded-for');

  -- ---------------------------------------------------------------- expiry job
  update marketplace.bookings set expires_at = now() - interval '1 minute' where id = v_b2;
  perform tests.eq(marketplace.expire_stale_bookings(), 1, 'expire_stale_bookings() expires overdue requests');
  perform tests.eq((select status::text from marketplace.bookings where id = v_b2), 'expired', 'booking is expired');
end $$;

rollback;
