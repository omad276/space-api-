#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# Database test runner.
#
#   Fresh throwaway database on any PostgreSQL 15+ server (no Supabase needed):
#     PGHOST=... PGPORT=... PGUSER=postgres supabase/tests/run.sh --fresh
#
#   Existing Supabase database (after `supabase db reset`):
#     DATABASE_URL=postgresql://postgres:postgres@127.0.0.1:54322/postgres supabase/tests/run.sh
#
# Every test file runs in a transaction that is rolled back.
# -----------------------------------------------------------------------------
set -euo pipefail
export PGOPTIONS="${PGOPTIONS:--c client_min_messages=warning}"

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
PSQL=(psql -X -q -v ON_ERROR_STOP=1 --no-psqlrc)

if [[ "${1:-}" == "--fresh" ]]; then
  DB="platform_test_$$"
  createdb "$DB"
  trap 'dropdb --if-exists "$DB" >/dev/null 2>&1 || true' EXIT
  TARGET=(-d "$DB")
  echo "==> created throwaway database $DB"
  "${PSQL[@]}" "${TARGET[@]}" -f "$HERE/support/supabase_shim.sql"
  for f in "$ROOT"/migrations/*.sql; do
    echo "==> migrate $(basename "$f")"
    "${PSQL[@]}" "${TARGET[@]}" -f "$f" >/dev/null
  done
  echo "==> seed"
  "${PSQL[@]}" "${TARGET[@]}" -f "$ROOT/seed.sql" >/dev/null
else
  TARGET=(-d "${DATABASE_URL:?set DATABASE_URL or pass --fresh}")
fi

"${PSQL[@]}" "${TARGET[@]}" -f "$HERE/support/helpers.sql" >/dev/null
"${PSQL[@]}" "${TARGET[@]}" -f "$HERE/support/fixtures.sql" >/dev/null

pass=0; fail=0
for t in "$HERE"/[0-9]*_test.sql; do
  name="$(basename "$t")"
  if out="$(PGOPTIONS="-c client_min_messages=notice" "${PSQL[@]}" "${TARGET[@]}" -f "$t" 2>&1)"; then
    n="$(grep -c 'ok - ' <<<"$out" || true)"
    if [[ "$n" -eq 0 && "${1:-}" != "--fresh" ]]; then
      # Against a real Supabase database every file must assert something:
      # a file that skipped (e.g. no storage schema) is a failure, not a pass.
      echo "FAIL $name (0 assertions: the file skipped)"
      grep 'SKIP' <<<"$out" | sed 's/^/    /'
      fail=$((fail + 1)); continue
    fi
    echo "PASS $name ($n assertions)"
    [[ -n "${VERBOSE:-}" ]] && grep 'ok - ' <<<"$out" | sed 's/^.*NOTICE:  /    /'
    pass=$((pass + 1))
  else
    echo "FAIL $name"
    grep -E 'not ok|ERROR' <<<"$out" | sed 's/^/    /'
    fail=$((fail + 1))
  fi
done

"${PSQL[@]}" "${TARGET[@]}" -c 'drop schema if exists tests cascade' >/dev/null
echo "==> $pass passed, $fail failed"
[[ $fail -eq 0 ]]
