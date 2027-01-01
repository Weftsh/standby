#!/usr/bin/env bash
# Standby gateway verify entry point — the one command that runs every
# deterministic check, in order, and fails loudly (non-zero exit) on the
# first failure. See BUILDING.md ("fix it twice").
#
#   gateway/check.sh
#
# Steps: local Postgres (ensure + fresh test DB) -> blood check ->
# blood test -> blood build -> tools/smoke.sh
# Runnable from a clean checkout; prerequisites are the Blood toolchain
# (~/.blood/bin/blood, v0.0.29), bash, curl, python3 — and Postgres,
# which step 1 installs/starts via db/setup-local.sh if needed.
set -euo pipefail
cd "$(dirname "$0")"

if command -v blood >/dev/null 2>&1; then
  BLOOD=blood
elif [ -x "$HOME/.blood/bin/blood" ]; then
  BLOOD="$HOME/.blood/bin/blood"
else
  echo "CHECK FAIL: blood toolchain not found (expected ~/.blood/bin/blood)" >&2
  exit 1
fi

echo "== [1/5] local Postgres: ensure running + fresh standby_test =="
bash ../db/setup-local.sh
export STANDBY_TEST_DATABASE_URL="postgresql://standby:standby@127.0.0.1:5432/standby_test"
export STANDBY_REQUIRE_DB=1
PGPASSWORD=standby psql -h 127.0.0.1 -U standby -d postgres -v ON_ERROR_STOP=1 -q \
  -c "DROP DATABASE IF EXISTS standby_test WITH (FORCE)" \
  -c "CREATE DATABASE standby_test"
PGPASSWORD=standby psql -h 127.0.0.1 -U standby -d standby_test -v ON_ERROR_STOP=1 -q -f ../db/schema.sql

echo "== source integrity: no redaction placeholders in tracked sources =="
# Regression guard (integration, 2027-01-01): tool-output redaction once
# corrupted two lines of main.blood with a placeholder string during a
# merge port. Fail loudly if that placeholder ever lands in a source file
# again. The pattern is built by concatenation so this script itself does
# not match.
REDACT_PAT='<red''acted>'
if grep -rn "$REDACT_PAT" --include='*.blood' --include='*.sh' --include='*.py' . ../db >/dev/null 2>&1; then
  echo "CHECK FAIL: redaction placeholder found in sources:" >&2
  grep -rn "$REDACT_PAT" --include='*.blood' --include='*.sh' --include='*.py' . ../db >&2 || true
  exit 1
fi

echo "== [2/5] blood check =="
"$BLOOD" load .
"$BLOOD" check

echo "== [3/5] blood test =="
"$BLOOD" test

echo "== [4/5] blood build =="
"$BLOOD" build

echo "== [5/5] smoke test (provisioning, auth, round trip, kill -9 restart recovery, Stripe webhook, Postgres) =="
bash tools/smoke.sh

echo "ALL CHECKS PASSED"
