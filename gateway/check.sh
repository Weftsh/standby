#!/usr/bin/env bash
# Standby gateway verify entry point — the one command that runs every
# deterministic check, in order, and fails loudly (non-zero exit) on the
# first failure. See BUILDING.md ("fix it twice").
#
#   gateway/check.sh
#
# Steps: blood check -> blood test -> blood build -> tools/smoke.sh
# Runnable from a clean checkout; the only prerequisites are the Blood
# toolchain (~/.blood/bin/blood, v0.0.29), bash, curl and python3.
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

echo "== [1/4] blood check =="
"$BLOOD" load .
"$BLOOD" check

echo "== [2/4] blood test =="
"$BLOOD" test

echo "== [3/4] blood build =="
"$BLOOD" build

echo "== [4/4] smoke test (provisioning, auth, round trip, kill -9 restart recovery, OAuth e2e vs mock provider) =="
bash tools/smoke.sh

echo "ALL CHECKS PASSED"
