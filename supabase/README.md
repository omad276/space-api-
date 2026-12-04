# Core data foundation (PostgreSQL / Supabase)

This is the database core for the space-sharing and project-partnership platform.
Every non-negotiable rule is enforced **inside PostgreSQL** with constraints, triggers and RLS.
The rules do not depend on application code, so later API, UI, payments or contracts work can't bypass them.

> Status: schema, constraints, state machines, RLS, audit/outbox and seed data are in place.
> UI work should wait until this core has been reviewed.

```
supabase/
├── migrations/                       # run in filename order, from an empty database
│   ├── 20261203000100_foundation.sql       schemas, UUIDv7, locking, state-machine engine, infra (files/audit/outbox/notifications)
│   ├── 20261203000200_identity.sql         users, profiles, orgs, skills, sectors, locations, verifications, admin roles, auth bridge
│   ├── 20261203000300_projects.sql         projects, roles, members, milestones, events
│   ├── 20261203000400_marketplace.sql      spaces, units, availability, pricing, bookings (+ no-overlap constraint)
│   ├── 20261203000500_matching.sql         match runs, candidates, decisions, feedback
│   ├── 20261203000600_collaboration.sql    rooms, messages, tasks, documents, contributions
│   ├── 20261203000700_legal.sql            agreements, immutable versions, parties, signatures, consents, disputes
│   ├── 20261203000800_trust.sql            reviews, review dimensions, reports
│   ├── 20261203000900_rls_and_grants.sql   RLS policies, grants, Realtime publication, Storage buckets/policies
│   ├── 20261204000100_storage_owner_read.sql  Storage: owners can read their own prefix (needed for update/delete/upsert)
│   └── 20261204000200_cron_jobs.sql        pg_cron: expire stale bookings (5 min) and match candidates (hourly)
├── seed.sql                          sectors, skills, amenities, UAE > Dubai > 20 districts (idempotent)
└── tests/
    ├── run.sh                        test runner (psql)
    ├── build_sql_bundles.sh          the same suite as standalone SQL scripts, for the Supabase SQL API / SQL editor
    ├── 0N_*_test.sql                 acceptance tests (each runs in a rolled-back transaction)
    │                                 07 covers Supabase-only parts (auth bridge, Storage, Realtime); it skips on plain
    │                                 PostgreSQL, and run.sh treats a skipped file as a failure against a real database
    └── support/                      helpers, fixtures, and a minimal Supabase shim for plain PostgreSQL
```

---

## 1. Running it

### With the Supabase CLI (recommended)

```bash
supabase init                # once, in the repo root: creates supabase/config.toml and keeps the existing migrations/seed
supabase start
supabase db reset            # applies every migration from scratch, then seed.sql
DATABASE_URL=postgresql://postgres:postgres@127.0.0.1:54322/postgres supabase/tests/run.sh
```

### Against the hosted project (space-platform, ref `ptyktmznnqkldcapyvtm`)

Needs the Supabase CLI (logged in with `supabase login`) and `psql` 15+, run from the repo root on
this branch. `supabase db reset --linked` **wipes the hosted database** and rebuilds it from
`supabase/migrations/` (11 files) and `supabase/seed.sql`.

```bash
supabase init        # only if supabase/config.toml does not exist yet; answer N to the editor prompts
supabase link --project-ref ptyktmznnqkldcapyvtm
supabase db reset --linked
DATABASE_URL='postgresql://postgres:<DB_PASSWORD>@db.ptyktmznnqkldcapyvtm.supabase.co:5432/postgres' bash supabase/tests/run.sh
```

No `supabase migration repair` is needed: the project's migration history is recorded under the
same 11 file versions as `supabase/migrations/` (20261203000100 … 20261204000200).
Expected result: 7 files, 419 assertions, 0 failures. Against a real database `run.sh` fails any
file that makes 0 assertions, so the Supabase-only file cannot pass by skipping.

Expose the domain schemas to the Data API in `supabase/config.toml` (or Dashboard → API settings).
Do **not** expose `private`:

```toml
[api]
schemas = ["public", "graphql_public", "identity", "marketplace", "projects", "matching", "collaboration", "legal", "trust", "infra"]
```

To deploy to a hosted project, run `supabase link --project-ref <ref>` and then `supabase db push`.

### Without Supabase (any PostgreSQL 15+)

```bash
PGHOST=localhost PGUSER=postgres supabase/tests/run.sh --fresh
```

`--fresh` creates a throwaway database and installs `tests/support/supabase_shim.sql`.
The shim provides the `auth` schema, `auth.uid()`, and the roles `anon`, `authenticated` and `service_role`.
It then applies all migrations and the seed, runs the tests, and drops the database.
The shim refuses to run on a database that already has an `auth` schema.

Current result: **6 suites, 353 assertions, all passing** (on PostgreSQL 16).

### Scheduled jobs (pg_cron or a worker using service_role)

Migration `20261204000200_cron_jobs.sql` enables pg_cron and schedules both jobs.

- **Guard:** if pg_cron is not available (plain PostgreSQL, e.g. `run.sh --fresh`), the migration
  raises a NOTICE `pg_cron not available: skipping scheduled jobs` and creates nothing. It does
  not fail, so on a non-Supabase database a missing job is silent apart from that notice. Check
  `select jobname from cron.job` after deploying anywhere that should run the jobs.
- **On Supabase** pg_cron is available, so the migration always creates the jobs, and it is
  recorded in `supabase_migrations.schema_migrations` under its file version `20261204000200`.
  Re-running it updates the two jobs by name rather than duplicating them.

The equivalent manual statements:

```sql
select cron.schedule('expire-bookings',   '*/5 * * * *', 'select marketplace.expire_stale_bookings()');
select cron.schedule('expire-candidates', '0 * * * *',   'select matching.expire_stale_candidates()');
```

The outbox dispatcher (service_role only):

```sql
select * from infra.claim_outbox_events(100);            -- FOR UPDATE SKIP LOCKED: safe with many workers
select infra.complete_outbox_event(id);                  -- success
select infra.complete_outbox_event(id, 'smtp timeout');  -- failure: exponential backoff, 'dead' after 10 attempts
```

---

## 2. Conventions

| Concern | Implementation |
|---|---|
| Primary keys | `uuid default private.uuid_generate_v7()` (RFC 9562, time-ordered). `identity.users.id` = `auth.users.id`. |
| Time | Every timestamp is `timestamptz`, and a test enforces this. Opening hours use `time` and are read in the space's timezone. |
| Mutable rows | `created_at`, `updated_at`, `version int`. The `zz_touch_row` trigger maintains them. |
| Optimistic locking | The client sends back the `version` it read. If the row has changed since, the update fails with **SQLSTATE `40001`**. If `version` is omitted, the update is applied. The API layer should always send it. |
| Soft delete | `deleted_at` on users, profiles, organizations, spaces, units, projects, messages, tasks, documents, reviews and files. Logs are never soft-deleted. |
| Append-only | `audit_log`, `agreement_versions`, `signatures`, `booking_status_history`, `project_events`, `match_decisions` and `task_events` reject UPDATE, DELETE and TRUNCATE for every role, including service_role. |
| Money | `numeric(14,2) >= 0` plus an ISO-4217 `currency` on every priced row (default `AED`). |
| Errors | `23514` rule/state violation · `23P01` booking overlap · `42501` not allowed · `40001` stale version · `23505` duplicate |

Naming notes:
- `collaboration.documents.revision` holds the document's content version (the brief's `documents.version`), because `version` is the locking column.
- `legal.agreement_versions.version` and `legal.consents.version` keep their business meaning. Both tables are immutable, so they don't need a locking column.

---

## 3. Schemas

| Schema | Tables |
|---|---|
| `identity` | users, profiles, user_identities, verifications, skills, user_skills, sectors, user_sectors, organizations, org_members, locations, **platform_roles** |
| `marketplace` | spaces, space_units, space_media, amenities, space_amenities, space_availability_rules, space_blackouts, pricing_rules, bookings, booking_status_history |
| `projects` | projects, project_roles, project_role_skills, project_members, project_milestones, project_events |
| `matching` | match_runs, match_candidates, match_decisions, match_feedback |
| `collaboration` | rooms, room_members, messages, tasks, task_events, documents, contributions |
| `legal` | agreements, agreement_versions, **agreement_parties**, signatures, consents, disputes |
| `trust` | reviews, review_dimensions, reports |
| `infra` | files, notifications, outbox_events, audit_log |
| `private` | helper functions and `state_machine_transitions`. **Never exposed via the API.** |

Additions beyond the brief, each needed to enforce a rule:
- `identity.platform_roles` implements the separate admin role.
- `legal.agreement_parties` records who must sign before an agreement can become active.
- `match_candidates.role_id` enforces "no match without an open role".
- `locations.parent_id/kind/slug` form a country > city > district hierarchy, so a new city only needs new rows.

---

## 4. State machines

The transitions are data in `private.state_machine_transitions`, and one generic trigger enforces them on INSERT and UPDATE.
A row with `from_state IS NULL` lists an allowed initial state.

| Machine | Transitions |
|---|---|
| **project** | `draft → active → matched → in_progress → completed`; `cancelled` from any non-terminal state |
| **match** | `proposed → interested → accepted`; `proposed\|interested → rejected\|expired` |
| **booking** | `requested → pending_owner → confirmed → checked_in → completed`; `requested\|pending_owner\|confirmed → cancelled`; `requested\|pending_owner → expired`; `confirmed → no_show`. A booking may be created directly as `pending_owner`. |
| **agreement** | `draft → pending_signature → active → terminated\|expired`; `pending_signature → expired` |
| **space** | `draft → published ⇄ paused`; `draft\|published\|paused → archived` |
| project_role | `draft → open ⇄ filled`; `→ closed` |
| verification | `pending → approved\|rejected`; `approved → revoked` |
| contribution | `pending → approved\|rejected` (both final) |
| dispute | `open → under_review → resolved\|dismissed`; `open → withdrawn` |
| review / report / room | `published ⇄ hidden → removed` / `open → reviewing → actioned\|dismissed` / `active ⇄ archived` |

On top of the machine, guard triggers decide **who** may make each move:
- **Booking.** The requester submits and cancels. The space manager confirms, checks in, completes and marks no-show. Only the system expires bookings.
- **Match.** The candidate says `interested` or `not_interested`. A project manager says `accept` or `reject`. People never update `match_candidates` directly; they insert an immutable `match_decisions` row, and a trigger applies it.
- **Agreement.** It moves to `pending_signature` only with a current version and at least one required party. It becomes `active` automatically once every required party has signed.

---

## 5. Database-level rules → where they live

| Rule | Enforcement |
|---|---|
| No overlapping bookings per unit | `bookings_no_overlap` EXCLUDE USING gist on `(space_unit_id, tstzrange(starts_at, ends_at,'[)'))` for `pending_owner, confirmed, checked_in`. Back-to-back bookings are allowed. |
| Booking validity | `bookings_guard`: start must be in the future, unit active, space published, guest_count ≤ capacity, inside weekly opening hours (in the space's timezone), no blackout. Price and payment fields are system-only. The quote is computed by `marketplace.quote_booking()`. |
| No match without an open project_role | `match_candidates_guard` checks the role status (row-locked) and the project status. A composite FK ties role, run and project together. Acceptance fills the role when its seats are taken, expires competing candidates, adds the person to `project_members`, and moves the project from `active` to `matched`. |
| No room without an accepted match or confirmed booking | `rooms_guard`. Membership is seeded automatically and stays in sync with `project_members`, so leaving the project removes room access. |
| No signature without a frozen agreement_version | `signatures_before_insert`. The signed version must exist and be the agreement's current version, the agreement must be `pending_signature`, and the signer must be a party. The signature pins the version's `content_hash`, which the DB computes as sha256. Versions can only be added, and the current version only changed, while the agreement is `draft`. |
| No UPDATE/DELETE on agreement_versions or audit_log | `private.forbid_mutation` row and TRUNCATE triggers, plus no grants. |
| Contributions approved by an authorized party; undeletable after approval | `contributions_guard`: only a project manager who is not the contributor can review. `verified_by/verified_at` are set by the DB. Approved rows are frozen against UPDATE and DELETE, even for service_role. |
| Every sensitive operation → audit_log + outbox_event | `private.audit_and_emit()` runs AFTER each row change on 28 tables. In the **same transaction** it writes an `audit_log` row (actor = `auth.uid()`, JWT role, before/after JSON, client IP from `x-forwarded-for`) and an `outbox_events` row (`<entity>.created \| updated \| status_changed \| deleted`, with from/to for status changes). |

---

## 6. RLS model and assumptions

- RLS is **enabled on every table** (a test checks this). Tables in custom schemas get no grants by default; privileges are granted explicitly per table and operation.
- **anon** can read reference data, published spaces and their children, public profiles, public non-draft projects, published reviews and public files.
- **authenticated**:
  - **Spaces.** A space owner, or an org owner/admin/manager, manages the space, its units, media, availability, pricing and the bookings for it.
  - **Bookings.** Visible only to the requester, the space managers, and members of the booking's project.
  - **Projects.** Private projects are visible only to members and to people with a live match candidacy. `public` projects are listed to everyone. `unlisted` projects are visible to signed-in users but not listed.
  - **Rooms.** Only **active room members** can read messages, rooms and room documents.
  - **Profiles.** Users see their own profile, public profiles, and the profiles of people they share an active project with.
  - **Users.** `identity.users` (email, phone) is visible only to its owner.
- **admin** is a user with `identity.platform_roles.role = 'admin'`. Admins get SELECT on every table, plus write policies where the platform must act: verification review, moderation, reference data and platform roles. Moderators (`moderator`) handle reviews, reports and disputes.
- **service_role** bypasses RLS (Supabase default) for workers and edge functions. State machines, append-only rules, the overlap constraint and contribution freezing **still apply**.
- **System context.** Guard triggers treat any role other than `anon`/`authenticated` (migrations, service_role, SECURITY DEFINER internals) as the system. They force identity columns such as `requested_by`, `owner_user_id`, `sender_id`, `author_id`, `opened_by` and signature `user_id`/`ip` to `auth.uid()` for end users, so a client cannot impersonate someone.
- Helper predicates (`private.is_project_member`, `is_space_manager`, `is_room_member`, …) are `SECURITY DEFINER` with `search_path = ''` to avoid RLS recursion. Policies wrap `auth.uid()` and `is_admin()` in `(select …)` so they are evaluated once per statement.
- **Storage.** The migration creates the buckets `avatars` and `space-media` (public) and `documents` and `verification` (private). Users write only under `<their uid>/…`. Private objects are readable only when the matching `infra.files` row is readable, so they inherit document and room RLS.
- **Realtime.** `messages`, `notifications`, `tasks` and `bookings` are added to `supabase_realtime`. The RLS rules above apply to subscriptions too.
- **Deleting users.** `identity.users` has a FK to `auth.users` without cascade. Deleting an auth user who has activity is blocked on purpose; use `status = 'deactivated'` or `deleted_at` and anonymize.

---

## 7. Deferred, without breaking the design

These have columns and statuses in place, with no business logic yet:

| Area | Already in place |
|---|---|
| Payments | `bookings.payment_status` (`unpaid … refunded/failed`), `total_amount`, `currency`. Writes are system-only. |
| Wallet / equity splitting | `project_roles.equity_min/max`, approved `contributions` as the ledger source, `agreements.type = 'equity'` |
| Advanced e-signature | `signature_method = 'external_provider'` and `signatures.evidence jsonb` for provider envelope IDs |
| Multi-city | the `locations` hierarchy, per-space `timezone`, per-row `currency` |
| Notifications fan-out | `outbox_events`, consumed by a worker that writes `infra.notifications` and sends push/email |
| Pricing | `quote_booking()` gives a weeks→days→hours quote at the rate valid at the start time. Taxes, discounts and deposits are deferred. |

---

## 8. Acceptance criteria → tests

| Criterion | Test |
|---|---|
| Migrations from an empty DB | `run.sh --fresh` (every run) and `01_schema_test` (RLS on all 52 domain tables, standard columns, UUIDv7, timestamptz) |
| Overlapping booking rejected | `02_bookings_test`: rejected for both users and the system role (`23P01`); back-to-back allowed; cancelling frees the slot |
| RLS prevents cross-tenant access | `03_rls_test`, plus room/message/agreement checks in `04` and `05` |
| Audit + outbox for sensitive actions | `02`, `04`, `05`, and the sweep in `06` (one outbox event per audit row; before/after, actor and IP captured) |
| agreement_versions reject UPDATE/DELETE | `05_legal_test`: as a user and as the system; TRUNCATE also checked |
| State transitions validated in the DB | `02` (booking), `04` (match, project), `05` (agreement), `06` (project, space, contribution) |
