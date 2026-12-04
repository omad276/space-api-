#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# Builds the test suite as standalone SQL scripts for environments where psql
# cannot reach the database and SQL goes through the Supabase SQL API instead
# (dashboard SQL editor, Management API, MCP execute_sql). NOTICEs are not
# returned there, so every file ends with tests.finish(), which aborts the
# transaction (undoing all changes) with:
#     RESULT <file> passed=<n> failed=0
# A failing assertion aborts earlier with "not ok - <description> ...".
#
#   supabase/tests/build_sql_bundles.sh <out-dir>
#   then run, in order: 00_setup.sql, each NN_*_test.sql, 99_teardown.sql
# -----------------------------------------------------------------------------
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT="${1:?usage: build_sql_bundles.sh <out-dir>}"
mkdir -p "$OUT"
cat "$HERE/support/helpers.sql" "$HERE/support/fixtures.sql" > "$OUT/00_setup.sql"
for t in "$HERE"/[0-9]*_test.sql; do
  name="$(basename "$t")"
  # the final ROLLBACK becomes tests.finish(), which rolls back via an exception
  python3 - "$t" "$OUT/$name" "$name" <<'PY'
import sys, re
src, dst, name = sys.argv[1:]
s = open(src).read()
s, n = re.subn(r'\nrollback;\s*$', f"\nselect tests.finish('{name}');\n", s)
assert n == 1, f'{name}: expected one trailing rollback'
open(dst, 'w').write(s)
PY
done
echo 'drop schema if exists tests cascade;' > "$OUT/99_teardown.sql"
ls "$OUT"
