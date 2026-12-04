# Staging test report: space-platform-staging

| | |
|---|---|
| Project | `space-platform-staging` (ref `efvbekslgrtqfzrbjpoq`, ap-south-1) |
| Database | PostgreSQL 17.12 (Supabase), with Supabase's own `auth`, `storage` and `supabase_realtime` |
| Source | commit `2b252f1d7c5eccda2ac942e0287efa088e796e12` (branch `ccr-13350859-21s2c6`) |
| Date | 2026-12-04 |

## How it was run

The cloud session that ran this has no route to Postgres: its egress is an HTTPS proxy that
terminates TLS, so neither `psql` nor the Supabase CLI could open a database connection. So
the suite ran through the Supabase SQL API (the Supabase connector), as the `postgres` role on
the staging database:

1. A temporary `ci` schema on staging fetched each file from GitHub at the pinned commit
   (`extensions.http_get` on raw.githubusercontent.com), recorded its sha256, and ran it.
   All 11 sha256 values (10 migrations + seed) match the committed files.
2. **Reset equivalent of `supabase db reset`**: on the empty project, each migration ran in
   its own transaction in filename order and was recorded in
   `supabase_migrations.schema_migrations` under its file version, then `seed.sql` ran.
3. **Tests**: `support/helpers.sql` + `support/fixtures.sql` were installed. Then each
   `NN_*_test.sql` ran in one transaction, with its `BEGIN`/`ROLLBACK` replaced by
   `tests.finish()`, which rolls everything back and reports `RESULT <file> passed=N`.
   (`build_sql_bundles.sh` produces the same scripts for the SQL editor.)

To run the same suite with psql from a machine that can reach the database:

```bash
DATABASE_URL='postgresql://postgres:<DB_PASSWORD>@db.efvbekslgrtqfzrbjpoq.supabase.co:5432/postgres' \
  bash supabase/tests/run.sh
# reset first with:  supabase link --project-ref efvbekslgrtqfzrbjpoq && supabase db reset --linked
```

`run.sh` reads `DATABASE_URL` (no `--fresh` flag against Supabase). Against a real database it
counts a file with 0 assertions as a failure.

## Reset

All 10 migrations and the seed applied with no errors and no warnings returned:

```
20261203000100_foundation.sql        18507 bytes  ok
20261203000200_identity.sql          20761 bytes  ok
20261203000300_projects.sql          14030 bytes  ok
20261203000400_marketplace.sql       26598 bytes  ok
20261203000500_matching.sql          11611 bytes  ok
20261203000600_collaboration.sql     23023 bytes  ok
20261203000700_legal.sql             18955 bytes  ok
20261203000800_trust.sql              9745 bytes  ok
20261203000900_rls_and_grants.sql    37849 bytes  ok
20261204000100_storage_owner_read.sql  852 bytes  ok
seed.sql                             10629 bytes  ok
```

## Results

| File | What it covers | Assertions | Result |
|---|---|---:|---|
| 01_schema_test.sql | RLS on all 52 domain tables, standard columns, UUIDv7, timestamptz, append-only guards, state machines, exclusion constraint, seed | 140 | PASS |
| 02_bookings_test.sql | overlapping booking rejected (23P01, incl. service role), availability/blackouts/capacity, booking state machine and who may drive it, optimistic locking, audit + outbox, expiry job | 36 | PASS |
| 03_rls_test.sql | anon visibility, cross-tenant spaces/projects/profiles, audit/outbox privacy, admin read-all, service_role | 36 | PASS |
| 04_matching_rooms_test.sql | no match without an open role, decision flow, acceptance side effects, room preconditions, message privacy | 30 | PASS |
| 05_legal_test.sql | frozen agreement versions, append-only (UPDATE/DELETE/TRUNCATE) for agreement_versions and audit_log, signature preconditions, auto-activation, consents, disputes | 40 | PASS |
| 06_contributions_trust_audit_test.sql | contribution approval + immutability, review eligibility/moderation, orgs, verifications, audit + outbox sweep | 71 | PASS |
| 07_supabase_platform_test.sql | auth.users bridge (12), Storage rules on all 4 buckets (39), Realtime publication + per-subscriber RLS (15) | 66 | PASS |
| **Total: 7 files** | | **419** | **7 passed, 0 failed** |

Raw result line from each run, as returned by staging:

```
RESULT 01_schema_test.sql passed=140 failed=0
RESULT 02_bookings_test.sql passed=36 failed=0
RESULT 03_rls_test.sql passed=36 failed=0
RESULT 04_matching_rooms_test.sql passed=30 failed=0
RESULT 05_legal_test.sql passed=40 failed=0
RESULT 06_contributions_trust_audit_test.sql passed=71 failed=0
RESULT 07_supabase_platform_test.sql passed=66 failed=0
```

No failures, so there are no failure logs. After the runs: 0 rows in `auth.users`,
`identity.users`, `storage.objects`, `marketplace.bookings`, `infra.audit_log` and
`infra.outbox_events`, which shows every file rolled back.

### Limit: Realtime

Realtime was tested at the database level: the four tables are in `supabase_realtime`, nothing
from identity/legal/trust/private or the audit log is published, and each subscriber role sees
exactly the rows it should. Postgres-changes delivery is gated by those same policies. No live
websocket subscription was opened, because the session could not reach the Realtime endpoint.

## Final state after the second reset

After the green run, staging was torn down (platform schemas, storage buckets and policies,
auth triggers, migration history) and rebuilt from the same files. Then the `ci` runner schema
and the `http` extension were dropped.

- 52 domain tables, 0 tables without RLS, 204 table policies, 5 storage policies
- buckets: avatars, documents, space-media, verification
- realtime: collaboration.messages, collaboration.tasks, infra.notifications, marketplace.bookings
- auth.users triggers: on_auth_user_created, on_auth_user_updated
- migration history: the 10 file versions above
- seed: 15 sectors, 27 skills, 20 amenities, 22 locations (UAE, Dubai, 20 districts)
- 0 users, 0 storage objects, 0 audit/outbox rows, no `tests` or `ci` schema
- Supabase security check: 1 INFO (`private.state_machine_transitions` has RLS with no
  policies; intended, as only SECURITY DEFINER functions read it)

---

# Run 2: space-platform (ref `ptyktmznnqkldcapyvtm`), 2026-12-04

The same process and the same pinned commit (`2b252f1`) ran on space-platform after it was
restored. That project had all migrations applied earlier through the connector, recorded
under the connector's own timestamps (20261203233335 … 20261204000858).

1. **Reset:** every object the migrations create was removed: the 9 schemas, storage buckets
   and `platform:` policies, auth.users triggers, and the connector's migration history.
   Checked empty: 0 schemas, 0 buckets, 0 storage policies, 0 auth triggers, 0 realtime
   tables, 0 history rows.
2. **Apply:** the 10 migrations and the seed applied with no errors or warnings. All 11 sha256
   values match the committed files (identical to run 1).
3. **Tests:**

```
RESULT 01_schema_test.sql passed=140 failed=0
RESULT 02_bookings_test.sql passed=36 failed=0
RESULT 03_rls_test.sql passed=36 failed=0
RESULT 04_matching_rooms_test.sql passed=30 failed=0
RESULT 05_legal_test.sql passed=40 failed=0
RESULT 06_contributions_trust_audit_test.sql passed=71 failed=0
RESULT 07_supabase_platform_test.sql passed=66 failed=0
```

**7 files, 419 assertions, 7 passed, 0 failed.** No failure logs.

4. **Second reset:** wiped again and rebuilt from the same files. Then the `ci` runner
   schema and the `http` extension were dropped.

Final state of space-platform:

- 52 domain tables, 0 without RLS, 204 table policies, 5 storage policies (incl. the owner-read fix)
- buckets: avatars, documents, space-media, verification
- realtime: collaboration.messages, collaboration.tasks, infra.notifications, marketplace.bookings
- auth.users triggers: 2
- migration history: 20261203000100 … 20261204000100 (the 10 file versions; the connector
  timestamps are gone, so `supabase link` needs no `migration repair`)
- seed: 15 sectors, 27 skills, 20 amenities, 22 locations
- 0 auth users, 0 storage objects, 0 audit/outbox rows, no `tests`/`ci` schema, no `http` extension
