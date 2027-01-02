#!/usr/bin/env bash
# Standby smoke test (milestones 1+2+2.5+3 + PRD fix pass 1 + portal wiring + global floor + canary/trust + recurring billing,
# unified, 54 phases): provision -> queue -> pull ->
# stream -> ledger, then kill -9 and prove restart recovery — all
# against a real Postgres database (standby_smoke, dropped and
# recreated fresh below; the gateway has no other store).
# This is a deterministic CHECK, not a demo: every step asserts its
# expected evidence and the script exits non-zero on the first mismatch.
# (Hardened in milestone 1: a bare `wait` blocked on the server process
# itself, the EXIT trap's kill was not found in the restricted shell,
# and a process-substitution tee lost the final section of the log.
# All three failure modes are designed out below.)
set -u
cd "$(dirname "$0")/.."
LOG=tools/smoke-evidence.log
: > "$LOG"

say() { echo "$@" | tee -a "$LOG"; }
fail() { echo "SMOKE FAIL: $1" | tee -a "$LOG"; exit 1; }
assert_contains() { # haystack needle label
  case "$1" in
    *"$2"*) ;;
    *) fail "$3: expected to find [$2] in: $1" ;;
  esac
}
assert_quiet() { # haystack needle label — like assert_contains, but the
  # haystack is never printed (phase 32's canary must stay out of this
  # log as well as out of the durable record)
  case "$1" in
    *"$2"*) ;;
    *) fail "$3 (content withheld from the log by design)" ;;
  esac
}
expect_code() { # expected actual label
  [ "$1" = "$2" ] || fail "$3: expected HTTP $1, got $2"
}
http_code() { curl -s -o /dev/null -w "%{http_code}" "$@"; }
json_field() { python3 -c "import sys,json;print(json.load(sys.stdin)$1)"; }

PORT=8795
BASE=http://127.0.0.1:$PORT
SMOKE_URL="postgresql://standby:standby@127.0.0.1:5432/standby_smoke"
ADMIN="Authorization: Bearer smoke-admin-token"
SERVER_PID=""
DATA="$PWD/tools/.smoke-data"

# OAuth e2e (phases 20-24) runs against a mock provider on its own
# port; the gateway is configured with mock client ids and endpoint
# overrides, so no real provider is ever contacted.
MOCK_PID=""
MOCK_PORT=8796
MOCK_BASE=http://127.0.0.1:$MOCK_PORT
export STANDBY_OAUTH_GITHUB_CLIENT_ID=mock-gh-id
export STANDBY_OAUTH_GITHUB_CLIENT_SECRET=mock-secret
export STANDBY_OAUTH_GITHUB_AUTHORIZE_URL=$MOCK_BASE/github/authorize
export STANDBY_OAUTH_GITHUB_TOKEN_URL=$MOCK_BASE/github/token
export STANDBY_OAUTH_GITHUB_USERINFO_URL=$MOCK_BASE/github/userinfo
export STANDBY_OAUTH_GOOGLE_CLIENT_ID=mock-gg-id
export STANDBY_OAUTH_GOOGLE_CLIENT_SECRET=mock-secret
export STANDBY_OAUTH_GOOGLE_AUTHORIZE_URL=$MOCK_BASE/google/authorize
export STANDBY_OAUTH_GOOGLE_TOKEN_URL=$MOCK_BASE/google/token
export STANDBY_OAUTH_GOOGLE_USERINFO_URL=$MOCK_BASE/google/userinfo
export STANDBY_PUBLIC_URL=$BASE

hdr_loc() { grep -i '^location:' | tail -1 | sed 's/^[Ll]ocation:[[:space:]]*//' | tr -d '\r'; }
set_persona() { # json body for the mock's /control/persona
  curl -s -X POST "$MOCK_BASE/control/persona" -H "Content-Type: application/json" -d "$1" >/dev/null || fail "set_persona failed"
}
FLOW_FILE="$PWD/tools/.smoke-flow"
oauth_login_flow() { # jar provider -> /portal/me JSON on stdout; last code/state in $FLOW_FILE
  local jar="$1" prov="$2" loc1 loc2 code3 fcode fstate
  loc1=$(curl -s -i -c "$jar" -b "$jar" "$BASE/auth/$prov/start" | hdr_loc)
  case "$loc1" in *"/$prov/authorize"*) ;; *) fail "oauth start ($prov) did not redirect to the mock: $loc1" ;; esac
  loc2=$(curl -s -i "$loc1" | hdr_loc)
  case "$loc2" in "$BASE/auth/$prov/callback?"*) ;; *) fail "mock authorize ($prov) did not redirect to the gateway callback: $loc2" ;; esac
  fcode=$(printf '%s' "$loc2" | sed -n 's/.*[?&]code=\([^&]*\).*/\1/p')
  fstate=$(printf '%s' "$loc2" | sed -n 's/.*[?&]state=\([^&]*\).*/\1/p')
  [ -n "$fcode" ] && [ -n "$fstate" ] || fail "mock callback URL missing code/state: $loc2"
  # Via a file, not shell vars: this function runs inside $(...) subshells.
  printf '%s\n%s\n' "$fcode" "$fstate" > "$FLOW_FILE"
  code3=$(http_code -b "$jar" -c "$jar" "$loc2")
  [ "$code3" = "302" ] || fail "gateway callback ($prov) expected 302 to the portal, got $code3"
  curl -s -b "$jar" "$BASE/portal/me"
}

psql_admin() { PGPASSWORD=standby psql -h 127.0.0.1 -U standby -d postgres -v ON_ERROR_STOP=1 "$@"; }
psql_smoke() { PGPASSWORD=standby psql -h 127.0.0.1 -U standby -d standby_smoke -v ON_ERROR_STOP=1 "$@"; }
reset_smoke_db() {
  psql_admin -q -c "DROP DATABASE IF EXISTS standby_smoke WITH (FORCE)" -c "CREATE DATABASE standby_smoke" >/dev/null     || fail "could not create the standby_smoke database (is Postgres up? run db/setup-local.sh)"
}

start_server() { # [snapshot_every]
  local snap="$1"
  if [ -n "$snap" ]; then
    STANDBY_PORT=$PORT STANDBY_HOLD_SECS=3 STANDBY_KEEPALIVE_SECS=1 \
      STANDBY_TICK_SECS=3600 STANDBY_DATABASE_URL="$SMOKE_URL" \
      STANDBY_ADMIN_TOKEN=smoke-admin-token STANDBY_SNAPSHOT_EVERY="$snap" \
      ./standby_gateway >>"$LOG" 2>&1 &
  else
    STANDBY_PORT=$PORT STANDBY_HOLD_SECS=3 STANDBY_KEEPALIVE_SECS=1 \
      STANDBY_TICK_SECS=3600 STANDBY_DATABASE_URL="$SMOKE_URL" \
      STANDBY_ADMIN_TOKEN=smoke-admin-token \
      ./standby_gateway >>"$LOG" 2>&1 &
  fi
  SERVER_PID=$!
  local ready=""
  for i in $(seq 1 50); do
    if curl -s --max-time 2 "$BASE/health" >/dev/null 2>&1; then ready=1; break; fi
    sleep 0.2
  done
  [ -n "$ready" ] || fail "server did not come up on $BASE"
}
WH_SECRET="whsec_smoke_test_secret"
start_server_wh() { # start_server, plus the Stripe webhook secret + outbox data dir
  local snap="$1"
  if [ -n "$snap" ]; then
    STANDBY_PORT=$PORT STANDBY_HOLD_SECS=3 STANDBY_KEEPALIVE_SECS=1 \
      STANDBY_TICK_SECS=3600 STANDBY_DATABASE_URL="$SMOKE_URL" \
      STANDBY_ADMIN_TOKEN=smoke-admin-token STANDBY_SNAPSHOT_EVERY="$snap" \
      STANDBY_STRIPE_WEBHOOK_SECRET="$WH_SECRET" STANDBY_DATA_DIR="$DATA" \
      ./standby_gateway >>"$LOG" 2>&1 &
  else
    STANDBY_PORT=$PORT STANDBY_HOLD_SECS=3 STANDBY_KEEPALIVE_SECS=1 \
      STANDBY_TICK_SECS=3600 STANDBY_DATABASE_URL="$SMOKE_URL" \
      STANDBY_ADMIN_TOKEN=smoke-admin-token \
      STANDBY_STRIPE_WEBHOOK_SECRET="$WH_SECRET" STANDBY_DATA_DIR="$DATA" \
      ./standby_gateway >>"$LOG" 2>&1 &
  fi
  SERVER_PID=$!
  local ready=""
  for i in $(seq 1 50); do
    if curl -s --max-time 2 "$BASE/health" >/dev/null 2>&1; then ready=1; break; fi
    sleep 0.2
  done
  [ -n "$ready" ] || fail "server (webhook variant) did not come up on $BASE"
}

PROV_SECRET="smoke-provider-secret"
start_server_prov() { # webhook secret + provider secret + outbox data dir (phases 33-35)
  STANDBY_PORT=$PORT STANDBY_HOLD_SECS=3 STANDBY_KEEPALIVE_SECS=1 \
    STANDBY_TICK_SECS=3600 STANDBY_DATABASE_URL="$SMOKE_URL" \
    STANDBY_ADMIN_TOKEN=smoke-admin-token \
    STANDBY_STRIPE_WEBHOOK_SECRET="$WH_SECRET" STANDBY_DATA_DIR="$DATA" \
    STANDBY_PROVIDER_SECRET="$PROV_SECRET" \
    ./standby_gateway >>"$LOG" 2>&1 &
  SERVER_PID=$!
  local ready=""
  for i in $(seq 1 50); do
    if curl -s --max-time 2 "$BASE/health" >/dev/null 2>&1; then ready=1; break; fi
    sleep 0.2
  done
  [ -n "$ready" ] || fail "server (provider-secret variant) did not come up on $BASE"
}

start_server_fastlease() { # start_server, with a 3s provider job lease (phases 27-29)
  STANDBY_PORT=$PORT STANDBY_HOLD_SECS=3 STANDBY_KEEPALIVE_SECS=1 \
    STANDBY_TICK_SECS=3600 STANDBY_DATABASE_URL="$SMOKE_URL" \
    STANDBY_ADMIN_TOKEN=smoke-admin-token STANDBY_LEASE_SECS=3 \
    ./standby_gateway >>"$LOG" 2>&1 &
  SERVER_PID=$!
  local ready=""
  for i in $(seq 1 50); do
    if curl -s --max-time 2 "$BASE/health" >/dev/null 2>&1; then ready=1; break; fi
    sleep 0.2
  done
  [ -n "$ready" ] || fail "server (fast-lease variant) did not come up on $BASE"
}

start_server_canary() { # start_server, with the canary prober on a 1s cadence (phases 44-48)
  STANDBY_PORT=$PORT STANDBY_HOLD_SECS=3 STANDBY_KEEPALIVE_SECS=1 \
    STANDBY_TICK_SECS=3600 STANDBY_DATABASE_URL="$SMOKE_URL" \
    STANDBY_ADMIN_TOKEN=smoke-admin-token STANDBY_CANARY_INTERVAL_SECS=1 \
    ./standby_gateway >>"$LOG" 2>&1 &
  SERVER_PID=$!
  local ready=""
  for i in $(seq 1 50); do
    if curl -s --max-time 2 "$BASE/health" >/dev/null 2>&1; then ready=1; break; fi
    sleep 0.2
  done
  [ -n "$ready" ] || fail "server (canary variant) did not come up on $BASE"
}

trust_field() { # provider model field -> the field's value from /internal/metrics, or NONE
  curl -s "$BASE/internal/metrics" | python3 -c "
import sys, json
d = json.load(sys.stdin)
for t in d.get('trust', []):
    if t['provider'] == '$1' and t['model'] == '$2':
        print(t['$3']); break
else:
    print('NONE')"
}

kill_server() { # hard kill: recovery must not depend on graceful shutdown
  /bin/kill -9 "$SERVER_PID" 2>/dev/null || kill -9 "$SERVER_PID" 2>/dev/null || true
  wait "$SERVER_PID" 2>/dev/null || true
  sleep 0.3
}
cleanup() {
  [ -n "$SERVER_PID" ] && { kill "$SERVER_PID" 2>/dev/null || /bin/kill "$SERVER_PID" 2>/dev/null || true; }
  [ -n "$MOCK_PID" ] && { kill "$MOCK_PID" 2>/dev/null || /bin/kill "$MOCK_PID" 2>/dev/null || true; }
}
trap cleanup EXIT

reset_smoke_db
rm -rf "$DATA"; mkdir -p "$DATA"
start_server ""
say "== health =="
OUT=$(curl -s "$BASE/health"); say "$OUT"
assert_contains "$OUT" '"ok": true' "health"

say "== 1. auth: no key, bad key, and admin guard rails =="
CODE=$(http_code -X POST "$BASE/v1/jobs" -H "Content-Type: application/json" -d '{"model": "deepseek-flash", "prompt": "x"}')
expect_code 401 "$CODE" "no API key"
CODE=$(http_code -X POST "$BASE/v1/jobs" -H "Authorization: Bearer sk-standby-bogus" -H "Content-Type: application/json" -d '{"model": "deepseek-flash", "prompt": "x"}')
expect_code 401 "$CODE" "bad API key"
CODE=$(http_code -X POST "$BASE/admin/queues" -H "Content-Type: application/json" -d '{"id": "smoke"}')
expect_code 401 "$CODE" "admin without token"
CODE=$(http_code -X POST "$BASE/admin/queues" -H "Authorization: Bearer wrong-token" -H "Content-Type: application/json" -d '{"id": "smoke"}')
expect_code 401 "$CODE" "admin with wrong token"
CODE=$(http_code -X POST "$BASE/v1/jobs" -H "Authorization: Bearer smoke-admin-token" -H "Content-Type: application/json" -d '{"model": "deepseek-flash", "prompt": "x"}')
expect_code 401 "$CODE" "admin token is not a queue key"

say "== 2. provisioning: keys are generated, shown once, per queue =="
APIKEY=$(curl -s -X POST "$BASE/admin/queues" -H "$ADMIN" -H "Content-Type: application/json" -d '{"id": "smoke"}' | json_field "['api_key']")
[ -n "$APIKEY" ] || fail "provisioning smoke queue returned no api_key"
case "$APIKEY" in sk-standby-*) ;; *) fail "api_key has unexpected shape: $APIKEY" ;; esac
say "provisioned queue smoke (key shown once, hash-only at rest)"
KEY2=$(curl -s -X POST "$BASE/admin/queues" -H "$ADMIN" -H "Content-Type: application/json" -d '{"id": "other"}' | json_field "['api_key']")
[ -n "$KEY2" ] && [ "$KEY2" != "$APIKEY" ] || fail "provisioning other queue failed or reused a key"
KEY="Authorization: Bearer $APIKEY"
CODE=$(http_code -X POST "$BASE/admin/queues" -H "$ADMIN" -H "Content-Type: application/json" -d '{"id": "smoke"}')
expect_code 409 "$CODE" "duplicate queue id rejected"

say "== 3. non-streaming chat completion, no provider yet: bounded hold -> 429 =="
OUT=$(curl -s -i -X POST "$BASE/v1/chat/completions" -H "$KEY" \
  -H "Idempotency-Key: smoke-ns-1" -H "Content-Type: application/json" \
  -d '{"model": "deepseek-flash", "messages": [{"role": "user", "content": "say hi"}], "stream": false}')
say "$OUT"
assert_contains "$OUT" "429 Too Many Requests" "bounded hold status"
assert_contains "$OUT" "Retry-After:" "bounded hold header"
assert_contains "$OUT" '"job_id": 1' "bounded hold body"

say "== 4. stub provider pulls the queued job and streams it =="
OUT=$(python3 tools/stub_provider.py "$BASE" 1) || fail "stub provider run 1"
say "$OUT"
assert_contains "$OUT" "pulled job 1" "provider pull"
assert_contains "$OUT" "counted_total=7" "gateway-side counting"
assert_contains "$OUT" "'gateway_tokens': 7" "completion metering"

say "== 5. retry with the same Idempotency-Key: reattaches, completes =="
OUT=$(curl -s -X POST "$BASE/v1/chat/completions" -H "$KEY" \
  -H "Idempotency-Key: smoke-ns-1" -H "Content-Type: application/json" \
  -d '{"model": "deepseek-flash", "messages": [{"role": "user", "content": "say hi"}], "stream": false}')
say "$OUT"
assert_contains "$OUT" '"id": "chatcmpl-1"' "reattach lands on job 1"
assert_contains "$OUT" "The queue wait is over: generation complete." "reattached result"
assert_contains "$OUT" '"completion_tokens": 7' "reattached usage"

say "== 6. async job: submit (202), provider runs, poll to completion =="
JOB=$(curl -s -X POST "$BASE/v1/jobs" -H "$KEY" -H "Content-Type: application/json" \
  -d '{"model": "glm-5.3", "prompt": "async hello", "max_tokens": 64}' \
  | json_field "['id']")
[ "$JOB" = "2" ] || fail "async submit: expected job 2, got $JOB"
OUT=$(curl -s "$BASE/v1/jobs/$JOB" -H "$KEY"); say "$OUT"
assert_contains "$OUT" '"status": "queued"' "async job starts queued"
OUT=$(python3 tools/stub_provider.py "$BASE" 1) || fail "stub provider run 2"
say "$OUT"
OUT=$(curl -s "$BASE/v1/jobs/$JOB" -H "$KEY"); say "$OUT"
assert_contains "$OUT" '"status": "completed"' "async job completes"
assert_contains "$OUT" '"gateway_tokens": 7' "ledger uses gateway count"
assert_contains "$OUT" '"reported_tokens": 999999' "provider claim kept as fraud signal only"

say "== 7. streaming completion, provider serving concurrently =="
python3 tools/stub_provider.py "$BASE" 1 >>"$LOG" 2>&1 &
PROVIDER_PID=$!
OUT=$(curl -s -N --max-time 30 -X POST "$BASE/v1/chat/completions" -H "$KEY" \
  -H "Idempotency-Key: smoke-s-1" -H "Content-Type: application/json" \
  -d '{"model": "deepseek-flash", "messages": [{"role": "user", "content": "stream please"}], "stream": true}')
say "$OUT"
assert_contains "$OUT" ": standby queue keepalive" "SSE keepalive while queued"
assert_contains "$OUT" "data: [DONE]" "SSE stream terminates"
wait "$PROVIDER_PID" || fail "stub provider run 3"

say "== 8. cross-queue isolation + revocation =="
CODE=$(http_code "$BASE/v1/jobs/2" -H "Authorization: Bearer $KEY2")
expect_code 404 "$CODE" "queue B's key cannot read queue A's job"
OUT=$(curl -s -X POST "$BASE/admin/queues/other/revoke" -H "$ADMIN"); say "$OUT"
assert_contains "$OUT" '"ok": true' "revoke response"
CODE=$(http_code "$BASE/v1/queue/status" -H "Authorization: Bearer $KEY2")
expect_code 401 "$CODE" "revoked key rejected"

say "== 9. queue status + metrics (pre-kill snapshot of truth) =="
OUT=$(curl -s "$BASE/v1/queue/status" -H "$KEY"); say "$OUT"
assert_contains "$OUT" '"jobs_done": 3' "queue jobs_done"
assert_contains "$OUT" '"budget_cents": 35265' "standard-tier budget in cents (B = 0.8 x 242.45 / 0.55)"
SERVED_CENTS=$(echo "$OUT" | json_field "['served_cents']")
OUT=$(curl -s "$BASE/internal/metrics"); say "$OUT"
assert_contains "$OUT" '"jobs": 3' "metrics jobs"
assert_contains "$OUT" '"ledger_entries": 3' "metrics ledger"
assert_contains "$OUT" '"providers": 1' "metrics providers (one stub, heartbeats upsert)"

say "== 10. leave one job queued and one in-flight, then kill -9 =="
JOB4=$(curl -s -X POST "$BASE/v1/jobs" -H "$KEY" -H "Content-Type: application/json" \
  -d '{"model": "deepseek-flash", "prompt": "queued across the crash", "max_tokens": 64}' | json_field "['id']")
JOB5=$(curl -s -X POST "$BASE/v1/jobs" -H "$KEY" -H "Content-Type: application/json" \
  -d '{"model": "deepseek-flash", "prompt": "in flight across the crash", "max_tokens": 64}' | json_field "['id']")
[ "$JOB4" = "4" ] && [ "$JOB5" = "5" ] || fail "expected jobs 4 and 5, got $JOB4 and $JOB5"
PULLED=$(curl -s -X POST "$BASE/internal/pull" -H "Content-Type: application/json" \
  -d '{"provider_id": "smoke-manual", "models": ["deepseek-flash", "glm-5.3", "kimi-pro"]}' | json_field "['job_id']")
{ [ "$PULLED" = "4" ] || [ "$PULLED" = "5" ]; } || fail "manual pull leased an unexpected job: $PULLED"
OUT=$(curl -s "$BASE/v1/jobs/$PULLED" -H "$KEY"); say "$OUT"
assert_contains "$OUT" '"status": "running"' "pulled job is running pre-kill"
kill_server
say "server killed (pid was $SERVER_PID)"

say "== 11. restart: state, ledger, keys and revocation all survive =="
start_server ""
OUT=$(curl -s "$BASE/v1/queue/status" -H "$KEY"); say "$OUT"
assert_contains "$OUT" '"jobs_done": 3' "jobs_done survives restart"
AFTER_CENTS=$(echo "$OUT" | json_field "['served_cents']")
[ "$AFTER_CENTS" = "$SERVED_CENTS" ] || fail "served_cents changed across restart: $SERVED_CENTS -> $AFTER_CENTS"
CODE=$(http_code "$BASE/v1/queue/status" -H "Authorization: Bearer $KEY2")
expect_code 401 "$CODE" "revocation survives restart"
OUT=$(curl -s "$BASE/internal/metrics"); say "$OUT"
assert_contains "$OUT" '"jobs": 5' "all jobs survive restart"
assert_contains "$OUT" '"ledger_entries": 3' "ledger survives restart"
OUT=$(curl -s "$BASE/v1/jobs/$JOB4" -H "$KEY"); say "$OUT"
assert_contains "$OUT" '"status": "failed"' "unfinished job $JOB4 FAILS on recovery (its prompt was never persisted — ZDR)"
OUT=$(curl -s "$BASE/v1/jobs/$PULLED" -H "$KEY"); say "$OUT"
assert_contains "$OUT" '"status": "failed"' "the pulled job FAILS on recovery too (not requeued: re-serving is impossible without the prompt)"

say "== 12. reattach to a pre-crash completed job: 410, the result is gone by design =="
# CHANGED EXPECTATION (Fix A): the pre-fix smoke expected the result
# text to survive the restart. It cannot — content is never persisted
# (that was the ZDR violation). The job's metadata survives; the
# reattach gets a definitive 410 instead of the text.
OUT=$(curl -s -i -X POST "$BASE/v1/chat/completions" -H "$KEY" \
  -H "Idempotency-Key: smoke-ns-1" -H "Content-Type: application/json" \
  -d '{"model": "deepseek-flash", "messages": [{"role": "user", "content": "say hi"}], "stream": false}')
say "$OUT"
assert_contains "$OUT" "410 Gone" "reattach after restart: result no longer retained"
assert_contains "$OUT" "no longer retained" "410 explains the zero-retention policy"

say "== 13. the failed jobs stay uncharged; fresh resubmissions complete, charged once each =="
for J in $JOB4 $JOB5; do
  OUT=$(curl -s "$BASE/v1/jobs/$J" -H "$KEY"); say "$OUT"
  assert_contains "$OUT" '"value_cents": 0' "crashed job $J was never charged"
done
JOB6=$(curl -s -X POST "$BASE/v1/jobs" -H "$KEY" -H "Content-Type: application/json" \
  -d '{"model": "deepseek-flash", "prompt": "queued across the crash", "max_tokens": 64}' | json_field "['id']")
JOB7=$(curl -s -X POST "$BASE/v1/jobs" -H "$KEY" -H "Content-Type: application/json" \
  -d '{"model": "deepseek-flash", "prompt": "in flight across the crash", "max_tokens": 64}' | json_field "['id']")
[ "$JOB6" = "6" ] && [ "$JOB7" = "7" ] || fail "expected fresh jobs 6 and 7, got $JOB6 and $JOB7"
OUT=$(python3 tools/stub_provider.py "$BASE" 2) || fail "stub provider run 4"
say "$OUT"
for J in $JOB6 $JOB7; do
  OUT=$(curl -s "$BASE/v1/jobs/$J" -H "$KEY"); say "$OUT"
  assert_contains "$OUT" '"status": "completed"' "resubmitted job $J completes after restart"
  assert_contains "$OUT" '"gateway_tokens": 7' "resubmitted job $J metered once"
done
OUT=$(curl -s "$BASE/internal/metrics"); say "$OUT"
assert_contains "$OUT" '"ledger_entries": 5' "ledger has exactly one entry per completed job (the failed two have none)"
OUT=$(curl -s "$BASE/v1/queue/status" -H "$KEY"); say "$OUT"
assert_contains "$OUT" '"jobs_done": 5' "jobs_done after recovery completions"

say "== 14. snapshot path: tiny snapshot cadence, kill -9, reboot =="
kill_server
start_server 3
JOB8=$(curl -s -X POST "$BASE/v1/jobs" -H "$KEY" -H "Content-Type: application/json" \
  -d '{"model": "deepseek-flash", "prompt": "snapshot me", "max_tokens": 64}' | json_field "['id']")
[ "$JOB8" = "8" ] || fail "expected job 8 after restarts (next_id persisted), got $JOB8"
OUT=$(python3 tools/stub_provider.py "$BASE" 1) || fail "stub provider run 5"
say "$OUT"
SNAP_ROWS=$(psql_smoke -tAc "SELECT count(*) FROM standby_snapshots") || fail "could not read standby_snapshots"
[ "$SNAP_ROWS" -ge 1 ] || fail "no snapshot row was written at the tiny cadence"
EV_LEFT=$(psql_smoke -tAc "SELECT count(*) FROM standby_events WHERE seq <= (SELECT max(seq) FROM standby_snapshots)") || fail "could not read standby_events"
[ "$EV_LEFT" = "0" ] || fail "snapshot did not prune covered events ($EV_LEFT left)"
say "standby_snapshots rows: $SNAP_ROWS; covered events pruned by the snapshot"
kill_server
start_server ""
OUT=$(curl -s "$BASE/v1/queue/status" -H "$KEY"); say "$OUT"
assert_contains "$OUT" '"jobs_done": 6' "jobs_done survives snapshot reboot"
OUT=$(curl -s "$BASE/v1/jobs/$JOB8" -H "$KEY"); say "$OUT"
assert_contains "$OUT" '"status": "completed"' "job 8 restored from snapshot"
assert_contains "$OUT" '"gateway_tokens": 7' "job 8 metering restored from snapshot"
assert_contains "$OUT" '"result": null' "job 8 result text is NOT in the snapshot (ZDR: counts + hashes only)"
OUT=$(curl -s "$BASE/internal/metrics"); say "$OUT"
assert_contains "$OUT" '"jobs": 8' "metrics jobs after snapshot reboot"
assert_contains "$OUT" '"ledger_entries": 6' "metrics ledger after snapshot reboot"

say "== 15. stripe webhook: disabled without the secret -> 404 =="
OUT=$(python3 tools/stripe_fixture.py --url "$BASE/webhooks/stripe" --secret anything --event-id evt_smoke_0)
say "$OUT"
assert_contains "$OUT" "HTTP 404" "webhook route is 404 when STANDBY_STRIPE_WEBHOOK_SECRET is unset"
[ ! -e "$DATA/outbox.jsonl" ] || fail "outbox exists before any deposit"

say "== 16. stripe webhook: a signed deposit provisions a queue end-to-end =="
kill_server
start_server_wh ""
OUT=$(python3 tools/stripe_fixture.py --url "$BASE/webhooks/stripe" --secret "$WH_SECRET" \
  --event-id evt_smoke_1 --email buyer@example.com --ref angle-a)
say "$OUT"
assert_contains "$OUT" "HTTP 200" "valid signed deposit accepted"
assert_contains "$OUT" '"received": true' "deposit acknowledged"
WQ=$(echo "$OUT" | tail -1 | json_field "['queue']")
[ -n "$WQ" ] || fail "webhook response carried no queue id"
[ -f "$DATA/outbox.jsonl" ] || fail "outbox.jsonl was not written"
MODE=$(stat -c %a "$DATA/outbox.jsonl")
[ "$MODE" = "600" ] || fail "outbox.jsonl mode is $MODE, expected 600"
OLINES=$(wc -l < "$DATA/outbox.jsonl")
[ "$OLINES" = "1" ] || fail "outbox has $OLINES lines, expected 1"
OKEY=$(head -1 "$DATA/outbox.jsonl" | json_field "['api_key']")
OQ=$(head -1 "$DATA/outbox.jsonl" | json_field "['queue']")
[ "$OQ" = "$WQ" ] || fail "outbox queue $OQ != response queue $WQ"
case "$OKEY" in sk-standby-*) ;; *) fail "outbox key has unexpected shape: $OKEY" ;; esac
assert_contains "$(cat "$DATA/outbox.jsonl")" "buyer@example.com" "outbox records the buyer email"
assert_contains "$(cat "$DATA/outbox.jsonl")" "angle-a" "outbox records the angle tag"
say "deposit provisioned queue $WQ; key delivered via outbox (0600)"
OUT=$(curl -s "$BASE/v1/queue/status" -H "Authorization: Bearer $OKEY"); say "$OUT"
assert_contains "$OUT" "\"queue\": \"$WQ\"" "outbox key authenticates as the provisioned queue"
assert_contains "$OUT" '"budget_cents": 28204' "deposit queue is FOUNDING tier (B = 0.8 x 193.90 / 0.55), not standard"
OUT=$(curl -s "$BASE/internal/metrics"); say "$OUT"
assert_contains "$OUT" '"deposits": 1' "one deposit recorded"
assert_contains "$OUT" '"queues": 3' "queues: smoke + other + the deposit queue"

say "== 17. stripe webhook: redelivery of the same event provisions nothing twice =="
OUT=$(python3 tools/stripe_fixture.py --url "$BASE/webhooks/stripe" --secret "$WH_SECRET" \
  --event-id evt_smoke_1 --email buyer@example.com --ref angle-a)
say "$OUT"
assert_contains "$OUT" "HTTP 200" "redelivery acknowledged"
assert_contains "$OUT" '"duplicate": true' "redelivery recognised as duplicate"
OLINES=$(wc -l < "$DATA/outbox.jsonl")
[ "$OLINES" = "1" ] || fail "redelivery wrote a second outbox line"
OUT=$(curl -s "$BASE/internal/metrics"); say "$OUT"
assert_contains "$OUT" '"deposits": 1' "redelivery recorded no second deposit"
assert_contains "$OUT" '"queues": 3' "redelivery provisioned no second queue"

say "== 18. stripe webhook: bad signature / stale / wrong product / other type =="
OUT=$(python3 tools/stripe_fixture.py --url "$BASE/webhooks/stripe" --secret "$WH_SECRET" --event-id evt_smoke_2 --tamper-body)
say "$OUT"
assert_contains "$OUT" "HTTP 400" "body tampered after signing -> 400"
OUT=$(python3 tools/stripe_fixture.py --url "$BASE/webhooks/stripe" --secret "$WH_SECRET" --event-id evt_smoke_2 --tamper-sig)
say "$OUT"
assert_contains "$OUT" "HTTP 400" "tampered signature -> 400"
OUT=$(python3 tools/stripe_fixture.py --url "$BASE/webhooks/stripe" --secret whsec_wrong_secret --event-id evt_smoke_2)
say "$OUT"
assert_contains "$OUT" "HTTP 400" "wrong secret -> 400"
OUT=$(python3 tools/stripe_fixture.py --url "$BASE/webhooks/stripe" --secret "$WH_SECRET" --event-id evt_smoke_2 --age 3600)
say "$OUT"
assert_contains "$OUT" "HTTP 400" "timestamp an hour old -> 400 (replay window closed)"
OUT=$(python3 tools/stripe_fixture.py --url "$BASE/webhooks/stripe" --secret "$WH_SECRET" --event-id evt_smoke_3 --product prod_someone_else)
say "$OUT"
assert_contains "$OUT" "HTTP 200" "wrong product is acknowledged, not retried"
assert_contains "$OUT" '"ignored": "product"' "wrong product ignored"
OUT=$(python3 tools/stripe_fixture.py --url "$BASE/webhooks/stripe" --secret "$WH_SECRET" --event-id evt_smoke_4 --type payment_intent.succeeded)
say "$OUT"
assert_contains "$OUT" "HTTP 200" "other event types are acknowledged"
OUT=$(curl -s "$BASE/internal/metrics"); say "$OUT"
assert_contains "$OUT" '"deposits": 1' "no negative case recorded a deposit"
assert_contains "$OUT" '"queues": 3' "no negative case provisioned a queue"
OLINES=$(wc -l < "$DATA/outbox.jsonl")
[ "$OLINES" = "1" ] || fail "a negative case wrote to the outbox"

say "== 19. stripe webhook: deposits survive kill -9; redelivery stays deduped =="
kill_server
start_server_wh ""
OUT=$(curl -s "$BASE/internal/metrics"); say "$OUT"
assert_contains "$OUT" '"deposits": 1' "deposit record survives restart"
OUT=$(python3 tools/stripe_fixture.py --url "$BASE/webhooks/stripe" --secret "$WH_SECRET" \
  --event-id evt_smoke_1 --email buyer@example.com --ref angle-a)
say "$OUT"
assert_contains "$OUT" '"duplicate": true' "redelivery after restart still deduped (seen marker persisted)"
OLINES=$(wc -l < "$DATA/outbox.jsonl")
[ "$OLINES" = "1" ] || fail "redelivery after restart wrote a second outbox line"
OUT=$(curl -s "$BASE/v1/queue/status" -H "Authorization: Bearer $OKEY"); say "$OUT"
assert_contains "$OUT" "\"queue\": \"$WQ\"" "deposit queue key still authenticates after restart"
OUT=$(python3 tools/stripe_fixture.py --url "$BASE/webhooks/stripe" --secret "$WH_SECRET" \
  --event-id evt_smoke_5 --session-id cs_test_smoke_5 --email second@example.com --ref angle-b)
say "$OUT"
assert_contains "$OUT" "HTTP 200" "a fresh deposit still provisions after restart"
OLINES=$(wc -l < "$DATA/outbox.jsonl")
[ "$OLINES" = "2" ] || fail "second deposit did not append its outbox line"
OUT=$(curl -s "$BASE/internal/metrics"); say "$OUT"
assert_contains "$OUT" '"deposits": 2' "second deposit recorded after restart"
assert_contains "$OUT" '"queues": 4' "second deposit provisioned its queue"

python3 tools/mock_oauth.py $MOCK_PORT >>"$LOG" 2>&1 &
MOCK_PID=$!
MOCK_READY=""
for i in $(seq 1 50); do
  if curl -s --max-time 2 "$MOCK_BASE/health" >/dev/null 2>&1; then MOCK_READY=1; break; fi
  sleep 0.2
done
[ -n "$MOCK_READY" ] || fail "mock oauth provider did not come up on $MOCK_BASE"
say "== mock oauth provider up on $MOCK_BASE =="

say "== 20. OAuth e2e: GitHub login through the mock provider =="
CODE=$(http_code "$BASE/portal/me")
expect_code 401 "$CODE" "portal/me without a session"
CODE=$(http_code "$BASE/portal/me" -H "Authorization: Bearer $APIKEY")
expect_code 401 "$CODE" "an API key does not open the portal"
JAR1=$(mktemp); JAR2=$(mktemp); JAR3=$(mktemp); JAR4=$(mktemp); JAR5=$(mktemp)
set_persona '{"provider": "github", "subject": "424242", "email": "dev@example.com", "email_verified": true, "name": "Dev One"}'
ME=$(oauth_login_flow "$JAR1" github); say "$ME"
assert_contains "$ME" '"email": "dev@example.com"' "github login lands on the verified email"
assert_contains "$ME" '"provider": "github"' "github identity recorded"
UID1=$(printf '%s' "$ME" | json_field "['user']['id']")
[ -n "$UID1" ] && [ "$UID1" != "0" ] || fail "portal/me returned no user id"
CODE=$(http_code "$BASE/v1/queue/status" -b "$JAR1")
expect_code 401 "$CODE" "a session cookie does not authorize the API"
CODE=$(http_code "$BASE/portal/me" -H "Cookie: standby_session=deadbeefdeadbeef")
expect_code 401 "$CODE" "unknown session token rejected"

say "== 21. OAuth negatives: state mismatch and code replay are hard 403s =="
loc1=$(curl -s -i -c "$JAR2" -b "$JAR2" "$BASE/auth/github/start" | hdr_loc)
loc2=$(curl -s -i "$loc1" | hdr_loc)
bad=$(printf '%s' "$loc2" | sed 's/state=[^&]*/state=bogusstate/')
CODE=$(http_code -b "$JAR2" -c "$JAR2" "$bad")
expect_code 403 "$CODE" "state mismatch refused"
CODE=$(http_code "$BASE/portal/me" -b "$JAR2")
expect_code 401 "$CODE" "state mismatch created no session"
REPLAY_CODE=$(sed -n '1p' "$FLOW_FILE")
[ -n "$REPLAY_CODE" ] || fail "no exchanged code recorded for the replay test"
loc1=$(curl -s -i -c "$JAR3" -b "$JAR3" "$BASE/auth/github/start" | hdr_loc)
loc2=$(curl -s -i "$loc1" | hdr_loc)
replay=$(printf '%s' "$loc2" | sed "s/code=[^&]*/code=$REPLAY_CODE/")
CODE=$(http_code -b "$JAR3" -c "$JAR3" "$replay")
expect_code 403 "$CODE" "replayed code refused"
CODE=$(http_code "$BASE/portal/me" -b "$JAR3")
expect_code 401 "$CODE" "code replay created no session"

say "== 22. OAuth linking: verified email links, unverified never does =="
set_persona '{"provider": "google", "subject": "g-777", "email": "dev@example.com", "email_verified": true, "name": "Dev One"}'
ME=$(oauth_login_flow "$JAR4" google); say "$ME"
UID2=$(printf '%s' "$ME" | json_field "['user']['id']")
[ "$UID2" = "$UID1" ] || fail "verified-email login should link to user $UID1, got $UID2"
assert_contains "$ME" '"provider": "google"' "google identity linked onto the same user"
set_persona '{"provider": "google", "subject": "g-888", "email": "dev@example.com", "email_verified": false, "name": "Copy Cat"}'
ME=$(oauth_login_flow "$JAR5" google); say "$ME"
UID3=$(printf '%s' "$ME" | json_field "['user']['id']")
[ "$UID3" != "$UID1" ] || fail "unverified email must not link to user $UID1"
assert_contains "$ME" '"email": ""' "unverified email is not stored on the user"

say "== 23. queue membership: provisioning with an OAuth owner =="
CODE=$(http_code -X POST "$BASE/admin/queues" -H "$ADMIN" -H "Content-Type: application/json" -d '{"id": "owned-bad", "owner_user_id": 999999}')
expect_code 400 "$CODE" "unknown owner_user_id rejected"
OUT=$(curl -s -X POST "$BASE/admin/queues" -H "$ADMIN" -H "Content-Type: application/json" -d "{\"id\": \"portalq\", \"owner_user_id\": $UID1}"); say "$OUT"
assert_contains "$OUT" '"owner_user_id":' "provisioning echoes the owner"
ME=$(curl -s -b "$JAR1" "$BASE/portal/me"); say "$ME"
assert_contains "$ME" '"queue": "portalq"' "owner sees the queue in portal/me"
assert_contains "$ME" '"role": "owner"' "owner role recorded"

say "== 24. OAuth session survives kill -9; logout revokes =="
kill_server
start_server ""
ME=$(curl -s -b "$JAR1" "$BASE/portal/me"); say "$ME"
assert_contains "$ME" "\"id\": $UID1" "session survives restart (Postgres section-2 tables)"
CODE=$(http_code -X POST -b "$JAR1" -c "$JAR1" "$BASE/auth/logout")
expect_code 200 "$CODE" "logout"
CODE=$(http_code "$BASE/portal/me" -b "$JAR1")
expect_code 401 "$CODE" "revoked session rejected after logout"
rm -f "$JAR1" "$JAR2" "$JAR3" "$JAR4" "$JAR5"

say "== 25. portal pages are served same-origin by the gateway =="
for page in login.html dashboard.html settings.html; do
  CODE=$(http_code "$BASE/portal/$page")
  expect_code 200 "$CODE" "portal page $page"
done
CODE=$(http_code "$BASE/portal/portal.css")
expect_code 200 "$CODE" "portal stylesheet"
BODY=$(curl -s "$BASE/portal/login.html")
assert_contains "$BODY" "/auth/github/start" "login page links the real GitHub route"
assert_contains "$BODY" "/auth/google/start" "login page links the real Google route"
CODE=$(http_code --path-as-is "$BASE/portal/../gateway/main.blood")
expect_code 404 "$CODE" "portal allowlist refuses path escapes"

say "== 26. no-Idempotency-Key chat: fingerprint path serves, reattaches (fix 1) =="
# Regression for the reactor crash: every smoke chat call above sent an
# explicit Idempotency-Key, so the fingerprint fallback was never
# exercised. A stock OpenAI client sends no key — these requests do not
# either, and the server must stay alive and answer.
python3 tools/stub_provider.py "$BASE" 1 >>"$LOG" 2>&1 &
PROVIDER_PID=$!
OUT=$(curl -s --max-time 30 -X POST "$BASE/v1/chat/completions" -H "$KEY" \
  -H "Content-Type: application/json" \
  -d '{"model": "deepseek-flash", "messages": [{"role": "user", "content": "no key needed"}], "stream": false}')
say "$OUT"
assert_contains "$OUT" '"completion_tokens": 7' "no-key non-streaming completion, gateway-metered"
NOKEY_ID=$(echo "$OUT" | json_field "['id']")
[ -n "$NOKEY_ID" ] || fail "no-key completion carried no chatcmpl id"
wait "$PROVIDER_PID" || fail "stub provider run (no-key non-streaming)"
OUT=$(curl -s "$BASE/health"); say "$OUT"
assert_contains "$OUT" '"ok": true' "server survived the fingerprint path"
OUT=$(curl -s -X POST "$BASE/v1/chat/completions" -H "$KEY" \
  -H "Content-Type: application/json" \
  -d '{"model": "deepseek-flash", "messages": [{"role": "user", "content": "no key needed"}], "stream": false}')
say "$OUT"
assert_contains "$OUT" "\"id\": \"$NOKEY_ID\"" "identical no-key request reattaches to the same job (fingerprint)"
python3 tools/stub_provider.py "$BASE" 1 >>"$LOG" 2>&1 &
PROVIDER_PID=$!
OUT=$(curl -s -N --max-time 30 -X POST "$BASE/v1/chat/completions" -H "$KEY" \
  -H "Content-Type: application/json" \
  -d '{"model": "deepseek-flash", "messages": [{"role": "user", "content": "no key, streaming"}], "stream": true}')
say "$OUT"
assert_contains "$OUT" "data: [DONE]" "no-key streaming completion terminates"
wait "$PROVIDER_PID" || fail "stub provider run (no-key streaming)"

say "== 27. lease expiry: a vanished provider's job is reclaimed without a restart =="
kill_server
start_server_fastlease
JOBL=$(curl -s -X POST "$BASE/v1/jobs" -H "$KEY" -H "Content-Type: application/json" \
  -d '{"model": "deepseek-flash", "prompt": "lease me", "max_tokens": 64}' | json_field "['id']")
GHOST=$(curl -s -X POST "$BASE/internal/pull" -H "Content-Type: application/json" \
  -d '{"provider_id": "ghost", "models": ["deepseek-flash", "glm-5.3", "kimi-pro"]}' | json_field "['job_id']")
[ "$GHOST" = "$JOBL" ] || fail "ghost pull leased job $GHOST, expected $JOBL"
OUT=$(curl -s "$BASE/v1/jobs/$JOBL" -H "$KEY"); say "$OUT"
assert_contains "$OUT" '"status": "running"' "job is running under the ghost's lease"
LEDGER_BEFORE=$(curl -s "$BASE/internal/metrics" | json_field "['ledger_entries']")
say "ghost provider vanishes; waiting out the 3s lease (+ sweep margin)"
sleep 6
OUT=$(curl -s "$BASE/v1/jobs/$JOBL" -H "$KEY"); say "$OUT"
assert_contains "$OUT" '"status": "queued"' "lease expiry requeued the job (no restart)"
OUT=$(python3 tools/stub_provider.py "$BASE" 1) || fail "stub provider run (lease reclaim)"
say "$OUT"
OUT=$(curl -s "$BASE/v1/jobs/$JOBL" -H "$KEY"); say "$OUT"
assert_contains "$OUT" '"status": "completed"' "reclaimed job completes under a second provider"
assert_contains "$OUT" '"gateway_tokens": 7' "reclaimed job metered on the completing run only"
OUT=$(curl -s "$BASE/internal/metrics"); say "$OUT"
assert_contains "$OUT" "\"ledger_entries\": $((LEDGER_BEFORE + 1))" "exactly one ledger entry for the reclaimed job"

say "== 28. lease extension: a slow-but-alive provider keeps its job past the nominal lease =="
JOBX=$(curl -s -X POST "$BASE/v1/jobs" -H "$KEY" -H "Content-Type: application/json" \
  -d '{"model": "deepseek-flash", "prompt": "slow job", "max_tokens": 64}' | json_field "['id']")
SLOW=$(curl -s -X POST "$BASE/internal/pull" -H "Content-Type: application/json" \
  -d '{"provider_id": "slowpoke", "models": ["deepseek-flash", "glm-5.3", "kimi-pro"]}' | json_field "['job_id']")
[ "$SLOW" = "$JOBX" ] || fail "slowpoke pull leased job $SLOW, expected $JOBX"
OUT=$(curl -s -X POST "$BASE/internal/jobs/$JOBX/chunk" -H "Content-Type: application/json" -d '{"text": "The queue "}')
say "$OUT"
assert_contains "$OUT" '"counted_total": 2' "slow provider chunk 1"
sleep 2
OUT=$(curl -s -X POST "$BASE/internal/jobs/$JOBX/chunk" -H "Content-Type: application/json" -d '{"text": "wait is over: "}')
say "$OUT"
assert_contains "$OUT" '"counted_total": 5' "slow provider chunk 2 (lease extended)"
sleep 2
OUT=$(curl -s "$BASE/v1/jobs/$JOBX" -H "$KEY"); say "$OUT"
assert_contains "$OUT" '"status": "running"' "job still running past the nominal 3s lease (chunks extended it)"
OUT=$(curl -s -X POST "$BASE/internal/jobs/$JOBX/chunk" -H "Content-Type: application/json" -d '{"text": "generation complete."}')
assert_contains "$OUT" '"counted_total": 7' "slow provider chunk 3"
OUT=$(curl -s -X POST "$BASE/internal/jobs/$JOBX/complete" -H "Content-Type: application/json" -d '{"reported_tokens": 7}')
say "$OUT"
assert_contains "$OUT" '"ok": true' "slow provider completes normally"
assert_contains "$OUT" '"gateway_tokens": 7' "slow provider job metered in full"

say "== 29. cached_tokens: priced at 10% of list, claim CAPPED at prompt_tokens =="
# CHANGED EXPECTATIONS (Fix D / TRD 4.4): cached_tokens used to be a
# raw advisory claim that accounting ignored entirely. Now the
# EFFECTIVE count — the claim capped at the job's gateway-counted
# prompt_tokens — is priced at 10% of list and is what metrics sum.
# The honest job therefore needs a prompt at least as large as its
# claim: 2000 gateway-counted tokens, claim 1234.
SERVED_BEFORE=$(curl -s "$BASE/v1/queue/status" -H "$KEY" | json_field "['served_cents']")
python3 -c "import json; print(json.dumps({'model': 'deepseek-flash', 'prompt': ' '.join(['w'] * 2000), 'max_tokens': 64}))" > "$DATA/bigprompt.json"
JOBC=$(curl -s -X POST "$BASE/v1/jobs" -H "$KEY" -H "Content-Type: application/json" -d @"$DATA/bigprompt.json" | json_field "['id']")
PULLED=$(curl -s -X POST "$BASE/internal/pull" -H "Content-Type: application/json" \
  -d '{"provider_id": "cache-honest", "models": ["deepseek-flash", "glm-5.3", "kimi-pro"]}' | json_field "['job_id']")
[ "$PULLED" = "$JOBC" ] || fail "cache-honest pull leased job $PULLED, expected $JOBC"
OUT=$(curl -s -X POST "$BASE/internal/jobs/$JOBC/chunk" -H "Content-Type: application/json" -d '{"text": "alpha beta gamma"}')
assert_contains "$OUT" '"counted_total": 3' "honest cache job chunk"
OUT=$(curl -s -X POST "$BASE/internal/jobs/$JOBC/complete" -H "Content-Type: application/json" -d '{"reported_tokens": 3, "cached_tokens": 1234}')
say "$OUT"
assert_contains "$OUT" '"gateway_tokens": 3' "honest cache job completes on gateway count"
OUT=$(curl -s "$BASE/v1/jobs/$JOBC" -H "$KEY"); say "$OUT"
assert_contains "$OUT" '"prompt_tokens": 2000' "gateway counted the 2000-token prompt at submission"
assert_contains "$OUT" '"cached_tokens": 1234' "honest claim recorded in full (it fits the prompt)"
OUT=$(curl -s "$BASE/internal/metrics"); say "$OUT"
assert_contains "$OUT" '"cached_tokens_total": 1234' "metrics expose the effective cached total"
assert_contains "$OUT" '"smoke": 1234' "metrics expose the effective cached total per queue"
JOBD=$(curl -s -X POST "$BASE/v1/jobs" -H "$KEY" -H "Content-Type: application/json" \
  -d '{"model": "deepseek-flash", "prompt": "cache liar", "max_tokens": 64}' | json_field "['id']")
PULLED=$(curl -s -X POST "$BASE/internal/pull" -H "Content-Type: application/json" \
  -d '{"provider_id": "cache-liar", "models": ["deepseek-flash", "glm-5.3", "kimi-pro"]}' | json_field "['job_id']")
[ "$PULLED" = "$JOBD" ] || fail "cache-liar pull leased job $PULLED, expected $JOBD"
OUT=$(curl -s -X POST "$BASE/internal/jobs/$JOBD/chunk" -H "Content-Type: application/json" -d '{"text": "delta epsilon"}')
assert_contains "$OUT" '"counted_total": 2' "liar cache job chunk"
OUT=$(curl -s -X POST "$BASE/internal/jobs/$JOBD/complete" -H "Content-Type: application/json" -d '{"reported_tokens": 999999, "cached_tokens": 999999999}')
say "$OUT"
assert_contains "$OUT" '"gateway_tokens": 2' "absurd cached claim does not change gateway metering"
OUT=$(curl -s "$BASE/v1/jobs/$JOBD" -H "$KEY"); say "$OUT"
assert_contains "$OUT" '"prompt_tokens": 2' "liar job prompt counted by the gateway"
assert_contains "$OUT" '"cached_tokens": 2' "absurd claim CAPPED at the job's 2 prompt tokens"
OUT=$(curl -s "$BASE/internal/metrics"); say "$OUT"
assert_contains "$OUT" '"cached_tokens_total": 1236' "effective total is 1234 + capped 2 — the raw 999999999 claim appears nowhere"
SERVED_AFTER=$(curl -s "$BASE/v1/queue/status" -H "$KEY" | json_field "['served_cents']")
[ "$SERVED_AFTER" = "$SERVED_BEFORE" ] || fail "served_cents moved unexpectedly: $SERVED_BEFORE -> $SERVED_AFTER (both jobs are sub-cent at gateway value; the exact f64 invariants are pinned by the unit tests)"

say "== 30. chat completions: a 4-message conversation reaches the provider whole (Fix C) =="
# The pre-fix handler kept only the first "content" field: the provider
# would have seen just "be terse". The pull response below must carry
# the canonical serialization of ALL FOUR messages, in order.
curl -s --max-time 30 -X POST "$BASE/v1/chat/completions" -H "$KEY" \
  -H "Idempotency-Key: smoke-mt-1" -H "Content-Type: application/json" \
  -d '{"model": "deepseek-flash", "messages": [{"role": "system", "content": "be terse"}, {"role": "user", "content": "first question"}, {"role": "assistant", "content": "first answer"}, {"role": "user", "content": "second question"}], "stream": false}' > "$DATA/chat30.json" &
CHAT_PID=$!
sleep 1
PULL=$(curl -s -X POST "$BASE/internal/pull" -H "Content-Type: application/json" \
  -d '{"provider_id": "smoke-manual", "models": ["deepseek-flash", "glm-5.3", "kimi-pro"]}')
say "$PULL"
GOT_PROMPT=$(printf '%s' "$PULL" | json_field "['prompt']")
EXPECT_PROMPT='[{"role": "system", "content": "be terse"}, {"role": "user", "content": "first question"}, {"role": "assistant", "content": "first answer"}, {"role": "user", "content": "second question"}]'
[ "$GOT_PROMPT" = "$EXPECT_PROMPT" ] || fail "provider received a truncated or reordered conversation: $GOT_PROMPT"
JOBM=$(printf '%s' "$PULL" | json_field "['job_id']")
OUT=$(curl -s -X POST "$BASE/internal/jobs/$JOBM/chunk" -H "Content-Type: application/json" -d '{"text": "all four turns seen"}')
assert_contains "$OUT" '"counted_total": 4' "multi-turn job chunk"
OUT=$(curl -s -X POST "$BASE/internal/jobs/$JOBM/complete" -H "Content-Type: application/json" -d '{"reported_tokens": 4}')
assert_contains "$OUT" '"ok": true' "multi-turn job completes"
wait "$CHAT_PID" || fail "multi-turn chat request failed"
OUT=$(cat "$DATA/chat30.json"); say "$OUT"
assert_contains "$OUT" '"completion_tokens": 4' "multi-turn chat answers the client"
assert_contains "$OUT" "all four turns seen" "multi-turn result delivered"

say "== 31. input tokens are priced: a big-prompt job's value includes the prompt (Fix D) =="
python3 -c "import json; print(json.dumps({'model': 'kimi-pro', 'prompt': ' '.join(['w'] * 20000), 'max_tokens': 64}))" > "$DATA/bigprompt31.json"
JOBP=$(curl -s -X POST "$BASE/v1/jobs" -H "$KEY" -H "Content-Type: application/json" -d @"$DATA/bigprompt31.json" | json_field "['id']")
PULLED=$(curl -s -X POST "$BASE/internal/pull" -H "Content-Type: application/json" \
  -d '{"provider_id": "smoke-manual", "models": ["deepseek-flash", "glm-5.3", "kimi-pro"]}' | json_field "['job_id']")
[ "$PULLED" = "$JOBP" ] || fail "big-prompt pull leased job $PULLED, expected $JOBP"
OUT=$(curl -s -X POST "$BASE/internal/jobs/$JOBP/chunk" -H "Content-Type: application/json" -d '{"text": "one two three four five six seven"}')
assert_contains "$OUT" '"counted_total": 7' "big-prompt job chunk"
OUT=$(curl -s -X POST "$BASE/internal/jobs/$JOBP/complete" -H "Content-Type: application/json" -d '{"reported_tokens": 7, "cached_tokens": 5000}')
assert_contains "$OUT" '"ok": true' "big-prompt job completes"
OUT=$(curl -s "$BASE/v1/jobs/$JOBP" -H "$KEY"); say "$OUT"
assert_contains "$OUT" '"prompt_tokens": 20000' "gateway counted the 20000-token prompt"
assert_contains "$OUT" '"cached_tokens": 5000' "cached claim within the prompt recorded in full"
# weighted = (20000-5000) + 7 + 0.1*5000 = 15507 tokens at kimi-pro
# $9/1M = $0.139563 -> 14 cents. Completion alone would be 0 cents:
# the 14 cents ARE the input pricing.
assert_contains "$OUT" '"value_cents": 14' "job value prices prompt + completion + 10% cached (15507 weighted kimi tokens)"

say "== 32. zero data retention: a canary prompt/result appears NOWHERE durable (Fix A) =="
CANARY="ZDRCANARY-7f3a91-unique"
JOBZ=$(curl -s -X POST "$BASE/v1/jobs" -H "$KEY" -H "Content-Type: application/json" \
  -d "{\"model\": \"deepseek-flash\", \"prompt\": \"please echo $CANARY back\", \"max_tokens\": 64}" | json_field "['id']")
# The pull response is deliberately NOT printed: it carries the prompt
# (in memory only, by design) and this evidence log must stay
# canary-free too — the assertions below never echo content either.
PULLED=$(curl -s -X POST "$BASE/internal/pull" -H "Content-Type: application/json" \
  -d '{"provider_id": "smoke-manual", "models": ["deepseek-flash", "glm-5.3", "kimi-pro"]}' | json_field "['job_id']")
[ "$PULLED" = "$JOBZ" ] || fail "canary pull leased job $PULLED, expected $JOBZ"
OUT=$(curl -s -X POST "$BASE/internal/jobs/$JOBZ/chunk" -H "Content-Type: application/json" -d "{\"text\": \"echo $CANARY done\"}")
assert_contains "$OUT" '"counted_total": 3' "canary job chunk"
OUT=$(curl -s -X POST "$BASE/internal/jobs/$JOBZ/complete" -H "Content-Type: application/json" -d '{"reported_tokens": 3}')
assert_contains "$OUT" '"ok": true' "canary job completes"
# While the result is inside its retention TTL it IS served — from memory
OUT=$(curl -s "$BASE/v1/jobs/$JOBZ" -H "$KEY")
assert_quiet "$OUT" "$CANARY" "in-memory result is served before pruning"
# A snapshot cycle + restart must leave the canary NOWHERE durable
kill_server
start_server 1
EV_HITS=$(psql_smoke -tAc "SELECT count(*) FROM standby_events WHERE body LIKE '%$CANARY%'")
[ "$EV_HITS" = "0" ] || fail "canary found in standby_events ($EV_HITS rows)"
SN_HITS=$(psql_smoke -tAc "SELECT count(*) FROM standby_snapshots WHERE state LIKE '%$CANARY%'")
[ "$SN_HITS" = "0" ] || fail "canary found in standby_snapshots ($SN_HITS rows)"
for d in "$DATA" ./data; do
  if [ -d "$d" ] && grep -rqs "$CANARY" "$d"; then fail "canary found in gateway data files ($d)"; fi
done
say "canary absent from standby_events, standby_snapshots and gateway data files"
OUT=$(curl -s "$BASE/v1/jobs/$JOBZ" -H "$KEY"); say "$OUT"
assert_contains "$OUT" '"status": "completed"' "canary job metadata survives restart"
assert_contains "$OUT" '"result": null' "canary job result is null after restart (content gone by design)"
# And unfinished jobs at kill time FAIL on recovery (the documented
# semantics: their prompts are gone by design, so they cannot be
# re-served — the client sees a failure and retries fresh)
JOBQ=$(curl -s -X POST "$BASE/v1/jobs" -H "$KEY" -H "Content-Type: application/json" \
  -d '{"model": "deepseek-flash", "prompt": "still queued at the kill", "max_tokens": 64}' | json_field "['id']")
JOBR=$(curl -s -X POST "$BASE/v1/jobs" -H "$KEY" -H "Content-Type: application/json" \
  -d '{"model": "deepseek-flash", "prompt": "in flight at the kill", "max_tokens": 64}' | json_field "['id']")
PULLED=$(curl -s -X POST "$BASE/internal/pull" -H "Content-Type: application/json" \
  -d '{"provider_id": "smoke-manual", "models": ["deepseek-flash", "glm-5.3", "kimi-pro"]}' | json_field "['job_id']")
{ [ "$PULLED" = "$JOBQ" ] || [ "$PULLED" = "$JOBR" ]; } || fail "pre-kill pull leased an unexpected job: $PULLED"
kill_server
start_server ""
for J in $JOBQ $JOBR; do
  OUT=$(curl -s "$BASE/v1/jobs/$J" -H "$KEY"); say "$OUT"
  assert_contains "$OUT" '"status": "failed"' "job $J unfinished at kill -9 FAILS on recovery"
done

say "== 33. provider secret: /internal/* requires X-Provider-Secret when configured (Fix E) =="
kill_server
start_server_prov
CODE=$(http_code -X POST "$BASE/internal/pull" -H "Content-Type: application/json" -d '{"provider_id": "p", "models": ["deepseek-flash"]}')
expect_code 401 "$CODE" "pull without the provider secret"
CODE=$(http_code -X POST "$BASE/internal/pull" -H "Content-Type: application/json" -H "X-Provider-Secret: wrong-secret" -d '{"provider_id": "p", "models": ["deepseek-flash"]}')
expect_code 401 "$CODE" "pull with the wrong provider secret"
CODE=$(http_code "$BASE/internal/metrics")
expect_code 401 "$CODE" "metrics without the provider secret"
CODE=$(http_code "$BASE/internal/metrics" -H "X-Provider-Secret: $PROV_SECRET")
expect_code 200 "$CODE" "metrics with the provider secret"
JOBE=$(curl -s -X POST "$BASE/v1/jobs" -H "$KEY" -H "Content-Type: application/json" \
  -d '{"model": "deepseek-flash", "prompt": "secret handshake job", "max_tokens": 64}' | json_field "['id']")
OUT=$(STANDBY_PROVIDER_SECRET="$PROV_SECRET" python3 tools/stub_provider.py "$BASE" 1) || fail "stub provider run (provider secret)"
say "$OUT"
assert_contains "$OUT" "pulled job $JOBE" "stub carrying the secret pulls the job"
OUT=$(curl -s "$BASE/v1/jobs/$JOBE" -H "$KEY"); say "$OUT"
assert_contains "$OUT" '"status": "completed"' "job completes behind the provider-secret gate"

say "== 34. refunds revoke: charge.refunded kills the deposit queue's key (Fix F) =="
OUT=$(python3 tools/stripe_fixture.py --url "$BASE/webhooks/stripe" --secret "$WH_SECRET" \
  --event-id evt_smoke_6 --session-id cs_test_smoke_6 --payment-intent pi_smoke_6 --email third@example.com --ref angle-c)
say "$OUT"
assert_contains "$OUT" "HTTP 200" "third deposit accepted"
OKEY3=$(tail -1 "$DATA/outbox.jsonl" | json_field "['api_key']")
[ -n "$OKEY3" ] || fail "third deposit wrote no outbox key"
CODE=$(http_code "$BASE/v1/queue/status" -H "Authorization: Bearer $OKEY3")
expect_code 200 "$CODE" "third deposit key works before the refund"
OUT=$(curl -s "$BASE/internal/metrics" -H "X-Provider-Secret: $PROV_SECRET"); say "$OUT"
assert_contains "$OUT" '"deposits": 3' "third deposit recorded"
OUT=$(python3 tools/stripe_fixture.py --url "$BASE/webhooks/stripe" --secret "$WH_SECRET" \
  --type charge.refunded --event-id evt_smoke_7 --charge-id ch_smoke_6 --payment-intent pi_smoke_6)
say "$OUT"
assert_contains "$OUT" "HTTP 200" "refund event accepted"
assert_contains "$OUT" '"refunded":' "refund matched the deposit and names the revoked queue"
CODE=$(http_code "$BASE/v1/queue/status" -H "Authorization: Bearer $OKEY3")
expect_code 401 "$CODE" "refunded deposit's key is revoked"
OUT=$(python3 tools/stripe_fixture.py --url "$BASE/webhooks/stripe" --secret "$WH_SECRET" \
  --type charge.refunded --event-id evt_smoke_7 --charge-id ch_smoke_6 --payment-intent pi_smoke_6)
say "$OUT"
assert_contains "$OUT" '"duplicate": true' "refund redelivery is a seen-duplicate no-op"
CODE=$(http_code "$BASE/v1/queue/status" -H "Authorization: Bearer $OKEY3")
expect_code 401 "$CODE" "key stays revoked after refund redelivery"
OUT=$(python3 tools/stripe_fixture.py --url "$BASE/webhooks/stripe" --secret "$WH_SECRET" \
  --type charge.refunded --event-id evt_smoke_8 --charge-id ch_other --payment-intent pi_unknown_9)
say "$OUT"
assert_contains "$OUT" '"ignored": "refund unmatched"' "a refund for an unknown payment intent is acknowledged and ignored"

say "== 35. admin provisioning tiers: founding gets the founding budget, default is standard (Fix B) =="
OUT=$(curl -s -X POST "$BASE/admin/queues" -H "$ADMIN" -H "Content-Type: application/json" -d '{"id": "founding-q", "tier": "founding"}'); say "$OUT"
assert_contains "$OUT" '"tier": "founding"' "admin founding provisioning echoes the tier"
FKEY=$(echo "$OUT" | json_field "['api_key']")
OUT=$(curl -s "$BASE/v1/queue/status" -H "Authorization: Bearer $FKEY"); say "$OUT"
assert_contains "$OUT" '"budget_cents": 28204' "admin founding queue budget is the founding B"
OUT=$(curl -s -X POST "$BASE/admin/queues" -H "$ADMIN" -H "Content-Type: application/json" -d '{"id": "standard-q"}'); say "$OUT"
assert_contains "$OUT" '"tier": "standard"' "admin default tier is standard"
SKEY=$(echo "$OUT" | json_field "['api_key']")
OUT=$(curl -s "$BASE/v1/queue/status" -H "Authorization: Bearer $SKEY"); say "$OUT"
assert_contains "$OUT" '"budget_cents": 35265' "admin standard queue budget is the standard B"

# The portal phases (36-43) run against the plain server variant (no
# provider secret configured): the gate itself was proven in phases
# 33-35, and the portal flow drives the stub provider and a raw
# telemetry heartbeat, which are unauthenticated by design when no
# secret is set. All state (users, queues, deposits, memberships)
# persists in Postgres across this restart.
kill_server
start_server ""

say "== 36. portal API: mock-OAuth login, /portal/api/me, credential separation =="
JAR6=$(mktemp); JAR7=$(mktemp); JAR8=$(mktemp)
set_persona '{"provider": "github", "subject": "424242", "email": "dev@example.com", "email_verified": true, "name": "Dev One"}'
ME=$(oauth_login_flow "$JAR6" github); say "$ME"
OUT=$(curl -s -b "$JAR6" "$BASE/portal/api/me"); say "$OUT"
assert_contains "$OUT" "\"user\": {\"id\": $UID1" "portal api me is the mock user"
assert_contains "$OUT" '"email": "dev@example.com"' "portal api me email"
assert_contains "$OUT" '"provider": "github", "linked": true' "github identity linked in portal api"
assert_contains "$OUT" '"provider": "google", "linked": true' "google identity linked in portal api (phase 22)"
assert_contains "$OUT" '"current": true' "current session flagged"
CODE=$(http_code "$BASE/portal/api/me" -H "$KEY")
expect_code 401 "$CODE" "an API key does not open the portal API"
CODE=$(http_code "$BASE/portal/api/queues")
expect_code 401 "$CODE" "portal API without any credential"
CODE=$(http_code "$BASE/v1/queue/status" -b "$JAR6")
expect_code 401 "$CODE" "a session cookie does not authorize the API (portal jar)"

say "== 37. portal API: queue creation returns the key once; listing is honest =="
OUT=$(curl -s -b "$JAR6" -X POST "$BASE/portal/api/queues" -H "Content-Type: application/json" -d '{"name": "portal-main"}'); say "$OUT"
assert_contains "$OUT" '"name": "portal-main"' "portal-created queue echoes its name"
assert_contains "$OUT" '"role": "owner"' "creator is the owner"
PKEY=$(printf '%s' "$OUT" | json_field "['api_key']")
[ -n "$PKEY" ] && [ "$PKEY" != "None" ] || fail "portal queue creation returned no api_key"
PKEYH="Authorization: Bearer $PKEY"
SUFFIX=$(printf '%s' "$PKEY" | tail -c 4)
QUEUES=$(curl -s -b "$JAR6" "$BASE/portal/api/queues"); say "$QUEUES"
assert_contains "$QUEUES" '"id": "portal-main"' "portal-created queue listed"
assert_contains "$QUEUES" '"id": "portalq"' "admin-provisioned owned queue (phase 23) listed too"
assert_contains "$QUEUES" "\"suffix\": \"$SUFFIX\"" "listed key suffix matches the issued key's last 4"
assert_contains "$QUEUES" '"tokens_served_this_month": 0' "fresh queue has served 0 tokens this month"
assert_contains "$QUEUES" '"status": "serving"' "fresh queue is serving"
assert_contains "$QUEUES" '"priority_score": 100' "fresh queue priority score"
assert_contains "$QUEUES" '"concurrent_streams": {"cap": 4, "in_flight": 0}' "stream cap + in-flight"
assert_contains "$QUEUES" '"revoked": false' "fresh key is not revoked"
case "$QUEUES" in *"sk-standby-"*) fail "portal API leaked a full API key";; esac
CODE=$(http_code -b "$JAR6" -X POST "$BASE/portal/api/queues" -H "Content-Type: application/json" -d '{"name": "Bad Name!"}')
expect_code 400 "$CODE" "invalid queue name rejected"
CODE=$(http_code -b "$JAR6" -X POST "$BASE/portal/api/queues" -H "Content-Type: application/json" -d '{"name": "portal-main"}')
expect_code 409 "$CODE" "duplicate queue name rejected"
CODE=$(http_code "$BASE/v1/queue/status" -H "$PKEYH")
expect_code 200 "$CODE" "portal-issued key authenticates on /v1"

say "== 38. portal API: a real completion moves tokens by exactly the gateway count =="
JOBP=$(curl -s -X POST "$BASE/v1/jobs" -H "$PKEYH" -H "Content-Type: application/json" -d '{"model": "deepseek-flash", "prompt": "portal wire test", "max_tokens": 64}' | json_field "['id']")
[ -n "$JOBP" ] && [ "$JOBP" != "None" ] || fail "portal queue job submit failed"
python3 tools/stub_provider.py "$BASE" 1 >>"$LOG" 2>&1 &
PROVIDER_PID=$!
wait "$PROVIDER_PID" || fail "stub provider run (portal queue job)"
OUT=$(curl -s "$BASE/v1/jobs/$JOBP" -H "$PKEYH"); say "$OUT"
assert_contains "$OUT" '"status": "completed"' "portal queue job completed"
assert_contains "$OUT" '"gateway_tokens": 7' "portal queue job metered at 7"
QUEUES=$(curl -s -b "$JAR6" "$BASE/portal/api/queues"); say "$QUEUES"
TOK=$(printf '%s' "$QUEUES" | python3 -c "import sys,json; d=json.load(sys.stdin); print([q['tokens_served_this_month'] for q in d['queues'] if q['id']=='portal-main'][0])")
[ "$TOK" = "7" ] || fail "portal-main tokens_served_this_month is $TOK, expected exactly 7"
STATUS=$(curl -s -b "$JAR6" "$BASE/portal/api/status"); say "$STATUS"
assert_contains "$STATUS" '"floor_tok_per_sec": 91' "status floor is the hero model's guaranteed rate"
assert_contains "$STATUS" '"burst_tok_per_sec": null' "stub heartbeat carries no telemetry: burst stays null, not 0"
MED=$(printf '%s' "$STATUS" | json_field "['median_wait_secs']")
[ "$MED" != "None" ] || fail "median wait must be a real number after a completion"
OUT=$(curl -s -X POST "$BASE/internal/heartbeat" -H "Content-Type: application/json" -d '{"provider_id": "portal-tele", "models": ["deepseek-flash"], "telemetry": {"deepseek-flash": {"delivered_tok_s_ewma": 812.7}}}'); say "$OUT"
STATUS=$(curl -s -b "$JAR6" "$BASE/portal/api/status"); say "$STATUS"
assert_contains "$STATUS" '"burst_tok_per_sec": 813' "burst is the reported telemetry rate, rounded"
QUEUES=$(curl -s -b "$JAR6" "$BASE/portal/api/queues")
assert_contains "$QUEUES" '"tok_per_sec": 813, "mode": "burst"' "queue speed_now shows the fleet burst"

say "== 39. portal API: a second user sees none of the first user's queues =="
set_persona '{"provider": "github", "subject": "555555", "email": "second@example.com", "email_verified": true, "name": "Second User"}'
ME=$(oauth_login_flow "$JAR7" github); say "$ME"
UIDB=$(printf '%s' "$ME" | json_field "['user']['id']")
[ -n "$UIDB" ] && [ "$UIDB" != "$UID1" ] || fail "second mock user did not get a distinct account"
OUT=$(curl -s -b "$JAR7" "$BASE/portal/api/queues"); say "$OUT"
assert_contains "$OUT" '"queues": []' "second user has no queues"
case "$OUT" in *portal-main*) fail "second user can see the first user's queue";; esac
STATUS=$(curl -s -b "$JAR7" "$BASE/portal/api/status"); say "$STATUS"
assert_contains "$STATUS" '"median_wait_secs": null' "no completions for this user: median wait is null, not invented"
assert_contains "$STATUS" '"queues": 0' "status counts zero queues for the second user"
CODE=$(http_code -b "$JAR7" -X POST "$BASE/portal/api/queues/portal-main/keys/1/revoke")
expect_code 404 "$CODE" "non-member revoke is a 404 (no existence leak)"

say "== 40. portal API: viewer gets 403 on revoke; owner's revoke kills the key =="
psql_smoke -q -c "INSERT INTO queue_members (queue_id, user_id, role) VALUES ('portal-main', $UIDB, 'viewer')" || fail "could not insert the viewer membership fixture"
kill_server
start_server ""
OUT=$(curl -s -b "$JAR7" "$BASE/portal/api/queues"); say "$OUT"
assert_contains "$OUT" '"id": "portal-main"' "viewer sees the shared queue after restart (memberships load at boot)"
assert_contains "$OUT" '"role": "viewer"' "viewer role reported"
CODE=$(http_code -b "$JAR7" -X POST "$BASE/portal/api/queues/portal-main/keys/1/revoke")
expect_code 403 "$CODE" "viewer cannot revoke keys"
CODE=$(http_code "$BASE/v1/queue/status" -H "$PKEYH")
expect_code 200 "$CODE" "key still alive after the viewer's attempt"
OUT=$(curl -s -b "$JAR6" -X POST "$BASE/portal/api/queues/portal-main/keys/1/revoke"); say "$OUT"
assert_contains "$OUT" '"revoked": true' "owner revoke succeeds"
CODE=$(http_code "$BASE/v1/queue/status" -H "$PKEYH")
expect_code 401 "$CODE" "revoked key fails /v1 auth"
QUEUES=$(curl -s -b "$JAR6" "$BASE/portal/api/queues"); say "$QUEUES"
assert_contains "$QUEUES" '"revoked": true' "queue listing shows the key revoked"
TOK=$(printf '%s' "$QUEUES" | python3 -c "import sys,json; d=json.load(sys.stdin); print([q['tokens_served_this_month'] for q in d['queues'] if q['id']=='portal-main'][0])")
[ "$TOK" = "7" ] || fail "tokens_served_this_month did not survive the restart: $TOK"

say "== 41. portal API: session revocation is scoped to the owner =="
ME=$(oauth_login_flow "$JAR8" github); say "$ME"
ME7=$(curl -s -b "$JAR7" "$BASE/portal/api/me")
SID_OTHER=$(printf '%s' "$ME7" | python3 -c "import sys,json; d=json.load(sys.stdin); print([s['id'] for s in d['sessions'] if not s['current']][0])")
SID_CUR=$(printf '%s' "$ME7" | python3 -c "import sys,json; d=json.load(sys.stdin); print([s['id'] for s in d['sessions'] if s['current']][0])")
OUT=$(curl -s -b "$JAR7" -X POST "$BASE/portal/api/sessions/$SID_OTHER/revoke"); say "$OUT"
assert_contains "$OUT" '"ok": true' "revoking an own other session works"
CODE=$(http_code -b "$JAR8" "$BASE/portal/api/me")
expect_code 401 "$CODE" "the revoked session is dead"
MEA=$(curl -s -b "$JAR6" "$BASE/portal/api/me")
SID_A=$(printf '%s' "$MEA" | python3 -c "import sys,json; d=json.load(sys.stdin); print([s['id'] for s in d['sessions'] if s['current']][0])")
CODE=$(http_code -b "$JAR7" -X POST "$BASE/portal/api/sessions/$SID_A/revoke")
expect_code 404 "$CODE" "another user's session is a 404, not revocable"
CODE=$(http_code -b "$JAR7" -X POST "$BASE/portal/api/sessions/$SID_CUR/revoke")
expect_code 400 "$CODE" "the current session cannot be revoked here (logout exists)"
CODE=$(http_code -b "$JAR7" "$BASE/portal/api/me")
expect_code 200 "$CODE" "own current session untouched"

say "== 42. portal pages: wired shells, no sample data =="
BODY=$(curl -s "$BASE/portal/dashboard.html")
assert_contains "$BODY" "portal.js" "dashboard loads the data plane"
case "$BODY" in *"Sample data"*|*"agents-main"*|*"SAMPLE"*) fail "dashboard still carries sample data";; esac
BODY=$(curl -s "$BASE/portal/settings.html")
case "$BODY" in *"Sample data"*|*"alex@northwind"*) fail "settings still carries sample data";; esac
BODY=$(curl -s "$BASE/portal/portal.js")
assert_contains "$BODY" "/portal/api/queues" "portal.js reads the queues API"
assert_contains "$BODY" "/portal/api/status" "portal.js reads the status API"
rm -f "$JAR6" "$JAR7" "$JAR8"

say "== 43. global floor: a founding queue's portal floor matches the standard figure =="
# The phase-16 deposit queue ($WQ) is FOUNDING tier (budget_cents
# 28204, asserted in phase 16). Give the portal user ownership of it
# (SQL fixture, the phase-40 pattern: memberships load at boot, so
# restart afterwards), and create a fresh STANDARD queue for the same
# owner. Then drive BOTH queues' scores into the floor-only band with
# real served value and compare the portal floor figures. A queue's
# portal floor is quoted on its most recent job's model
# (store_queue_model), so after the kimi-pro burn both queues quote
# the kimi-pro conversion of the floor rate: since the Jan 1, 2027
# global-floor amendment they must be IDENTICAL (15 = standard B /
# 720h at kimi-pro's $9/M list) — under the old per-queue derivation
# the founding queue showed 12 (its own smaller B at the same price).
# The hero-model figure (91) is pinned by the status ticket below.
psql_smoke -q -c "INSERT INTO queue_members (queue_id, user_id, role) VALUES ('$WQ', $UID1, 'owner') ON CONFLICT DO NOTHING" || fail "could not insert the deposit-queue membership fixture"
kill_server
start_server ""
JAR9=$(mktemp)
set_persona '{"provider": "github", "subject": "424242", "email": "dev@example.com", "email_verified": true, "name": "Dev One"}'
ME=$(oauth_login_flow "$JAR9" github); say "$ME"
assert_contains "$ME" "\"id\": $UID1" "phase 43 login is the same portal user"
OUT=$(curl -s -X POST "$BASE/admin/queues" -H "$ADMIN" -H "Content-Type: application/json" -d "{\"id\": \"floor-std\", \"owner_user_id\": $UID1}"); say "$OUT"
assert_contains "$OUT" '"tier": "standard"' "floor-std is standard tier"
SKEYF=$(printf '%s' "$OUT" | json_field "['api_key']")
[ -n "$SKEYF" ] && [ "$SKEYF" != "None" ] || fail "floor-std provisioning returned no api_key"
# Nine ~500k-token kimi-pro jobs per queue: prompt tokens are
# gateway-counted at submission (Fix D), so each completed job is
# ~$4.50 of list value and burns ~11.25 score points — nine of them
# take a fresh score of 100 into the floor-only band (< 10), while
# served (~$40) stays far below either tier's budget, so the status
# is "at floor", not "maintenance". Serving uses raw pull/chunk/
# complete calls; a pull may return the OTHER burn queue's job, so
# completions are counted per queue.
serve_one_burn() { # -> queue id of the job just completed, "" when nothing dispatchable
  local code jid q
  code=$(curl -s -o "$DATA/pull.json" -w "%{http_code}" -X POST "$BASE/internal/pull" -H "Content-Type: application/json" -d '{"provider_id": "floor-burner", "models": ["kimi-pro"]}')
  [ "$code" = "200" ] || { printf ''; return; }
  jid=$(json_field "['job_id']" < "$DATA/pull.json")
  q=$(json_field "['queue']" < "$DATA/pull.json")
  curl -s -X POST "$BASE/internal/jobs/$jid/chunk" -H "Content-Type: application/json" -d '{"text": "done"}' >/dev/null
  curl -s -X POST "$BASE/internal/jobs/$jid/complete" -H "Content-Type: application/json" -d '{"reported_tokens": 1}' >/dev/null
  printf '%s' "$q"
}
burn_to_floor() { # api-key queue-id
  local key="$1" qid="$2" done_n=0 guard=0 got
  python3 -c 'import json,sys; json.dump({"model": "kimi-pro", "prompt": "w " * 500000, "max_tokens": 64}, sys.stdout)' > "$DATA/burn.json"
  while [ "$done_n" -lt 9 ] && [ "$guard" -lt 90 ]; do
    guard=$((guard+1))
    curl -s -X POST "$BASE/v1/jobs" -H "Authorization: Bearer $key" -H "Content-Type: application/json" --data-binary @"$DATA/burn.json" >/dev/null || fail "burn submit ($qid)"
    got=$(serve_one_burn)
    [ "$got" = "$qid" ] && done_n=$((done_n+1))
  done
  [ "$done_n" -ge 9 ] || fail "could not drive $qid into the floor band (served $done_n burn jobs)"
  say "burned $qid into the floor band with $done_n kimi-pro jobs"
}
burn_to_floor "$OKEY" "$WQ"
burn_to_floor "$SKEYF" "floor-std"
QUEUES=$(curl -s -b "$JAR9" "$BASE/portal/api/queues"); say "$QUEUES"
floor_of() { # queue-id -> "<tok_per_sec> <mode>" from the portal listing
  printf '%s' "$QUEUES" | python3 -c "import sys,json; d=json.load(sys.stdin); q=[x for x in d['queues'] if x['id']=='$1'][0]; print(q['speed_now']['tok_per_sec'], q['speed_now']['mode'])"
}
FF=$(floor_of "$WQ")
SF=$(floor_of "floor-std")
[ "$FF" = "15 floor" ] || fail "founding (deposit) queue floor is [$FF], expected [15 floor] under the global rate"
[ "$SF" = "15 floor" ] || fail "standard queue floor is [$SF], expected [15 floor]"
[ "$FF" = "$SF" ] || fail "founding floor [$FF] != standard floor [$SF]"
STATUS=$(curl -s -b "$JAR9" "$BASE/portal/api/status"); say "$STATUS"
assert_contains "$STATUS" '"floor_tok_per_sec": 91' "status ticket floor matches the per-queue floors"
rm -f "$JAR9"


say "== 44. canary: an honest provider earns trust and eligibility; probes never bill a queue =="
kill_server
start_server_canary
K43=$(curl -s -X POST "$BASE/admin/queues" -H "$ADMIN" -H "Content-Type: application/json" -d '{"id": "canaryq43"}' | json_field "['api_key']")
[ -n "$K43" ] && [ "$K43" != "None" ] || fail "provisioning canaryq43 failed"
KEY43="Authorization: Bearer $K43"
JOB43=$(curl -s -X POST "$BASE/v1/jobs" -H "$KEY43" -H "Content-Type: application/json" -d '{"model": "deepseek-flash", "prompt": "canary phase customer job", "max_tokens": 64}' | json_field "['id']")
[ -n "$JOB43" ] && [ "$JOB43" != "None" ] || fail "phase 44 customer submit failed"
LEDGER_BEFORE=$(curl -s "$BASE/internal/metrics" | json_field "['ledger_entries']")
# 4 jobs: the probe round (cache x2 + needle) outranks the queued
# customer job, which the provider may only serve once trusted
CANARY_CACHE=honest python3 tools/canary_provider.py "$BASE" 4 canary-honest >>"$LOG" 2>&1 || fail "honest canary provider run"
OUT=$(curl -s "$BASE/internal/metrics"); say "$OUT"
assert_contains "$OUT" '"provider": "canary-honest"' "metrics carries the honest provider's trust record"
[ "$(trust_field canary-honest deepseek-flash last_cache_verdict)" = "pass" ] || fail "honest provider cache verdict is not pass"
[ "$(trust_field canary-honest deepseek-flash last_verdict)" = "pass" ] || fail "honest provider needle verdict is not pass"
[ "$(trust_field canary-honest deepseek-flash eligible)" = "1" ] || fail "honest provider is not eligible after a clean round"
[ "$(trust_field canary-honest deepseek-flash probes_passed)" = "2" ] || fail "honest provider should have exactly 2 passed probes"
SCORE43=$(trust_field canary-honest deepseek-flash score)
python3 -c "import sys; sys.exit(0 if float('$SCORE43') >= 0.6 else 1)" || fail "honest provider score $SCORE43 is under the serve threshold"
TTFT43=$(trust_field canary-honest deepseek-flash ttft_ewma_ns)
python3 -c "import sys; sys.exit(0 if float('$TTFT43') > 0 else 1)" || fail "honest provider has no measured TTFT profile"
LEDGER_AFTER=$(curl -s "$BASE/internal/metrics" | json_field "['ledger_entries']")
[ "$LEDGER_AFTER" = "$((LEDGER_BEFORE + 1))" ] || fail "ledger moved by $((LEDGER_AFTER - LEDGER_BEFORE)) entries across 3 probes + 1 customer job, expected exactly 1 (probes bill nothing)"
OUT=$(curl -s "$BASE/v1/jobs/$JOB43" -H "$KEY43"); say "$OUT"
assert_contains "$OUT" '"status": "completed"' "customer job completed once the provider was eligible"

say "== 45. canary: a cache liar is caught by measurement and drained, but keeps receiving canaries =="
K44=$(curl -s -X POST "$BASE/admin/queues" -H "$ADMIN" -H "Content-Type: application/json" -d '{"id": "canaryq44"}' | json_field "['api_key']")
[ -n "$K44" ] && [ "$K44" != "None" ] || fail "provisioning canaryq44 failed"
KEY44="Authorization: Bearer $K44"
JOB44=$(curl -s -X POST "$BASE/v1/jobs" -H "$KEY44" -H "Content-Type: application/json" -d '{"model": "deepseek-flash", "prompt": "liar phase customer job", "max_tokens": 64}' | json_field "['id']")
[ -n "$JOB44" ] && [ "$JOB44" != "None" ] || fail "phase 45 customer submit failed"
# the liar claims full cache hits but pays full prefill every time:
# its claims are perfect, its measured profile is the §13.9 lie
CANARY_CACHE=liar python3 tools/canary_provider.py "$BASE" 3 canary-liar >>"$LOG" 2>&1 || fail "liar canary provider run"
[ "$(trust_field canary-liar deepseek-flash last_cache_verdict)" = "hard_fail" ] || fail "liar was not hard-failed by the cache probe"
[ "$(trust_field canary-liar deepseek-flash eligible)" = "0" ] || fail "liar is still eligible for customer traffic"
SCORE44=$(trust_field canary-liar deepseek-flash score)
python3 -c "import sys; sys.exit(0 if float('$SCORE44') < 0.6 else 1)" || fail "liar score $SCORE44 is not under the serve threshold"
OUT=$(curl -s "$BASE/v1/jobs/$JOB44" -H "$KEY44"); say "$OUT"
assert_contains "$OUT" '"status": "queued"' "the liar must not serve the customer job"
# the already-trusted honest provider drains the queue instead (it
# may first run a fresh probe round, so allow up to 4 jobs)
CANARY_CACHE=honest python3 tools/canary_provider.py "$BASE" 4 canary-honest >>"$LOG" 2>&1 || fail "honest provider drain run"
OUT=$(curl -s "$BASE/v1/jobs/$JOB44" -H "$KEY44"); say "$OUT"
assert_contains "$OUT" '"status": "completed"' "honest provider completed the job the liar was denied"
# drained is not banned: the liar still receives canary traffic —
# that is its only path back
sleep 1.2
CANARY_CACHE=liar python3 tools/canary_provider.py "$BASE" 1 canary-liar >>"$LOG" 2>&1 || fail "liar no longer receives canary traffic"

say "== 46. canary: a needle-failing provider loses trust =="
CANARY_CACHE=honest CANARY_NEEDLE=fail python3 tools/canary_provider.py "$BASE" 3 canary-needlefail >>"$LOG" 2>&1 || fail "needle-fail provider run"
[ "$(trust_field canary-needlefail deepseek-flash last_verdict)" = "hard_fail" ] || fail "needle failure was not a hard fail"
[ "$(trust_field canary-needlefail deepseek-flash eligible)" = "0" ] || fail "needle-failing provider is still eligible"
SCORE45=$(trust_field canary-needlefail deepseek-flash score)
python3 -c "import sys; sys.exit(0 if float('$SCORE45') <= 0.2 + 1e-9 else 1)" || fail "needle-failing provider score $SCORE45 is above the hard-fail cap"

say "== 47. canary: sustained over-claiming is penalized by the cross-check; recovery restores eligibility =="
K46=$(curl -s -X POST "$BASE/admin/queues" -H "$ADMIN" -H "Content-Type: application/json" -d '{"id": "canaryq46"}' | json_field "['api_key']")
[ -n "$K46" ] && [ "$K46" != "None" ] || fail "provisioning canaryq46 failed"
KEY46="Authorization: Bearer $K46"
BF="$PWD/tools/.canary-behavior-46.json"
printf '{"cache": "honest", "needle": "honest", "claim": "inflate"}' > "$BF"
export CANARY_BEHAVIOR_FILE="$BF"
python3 tools/canary_provider.py "$BASE" 3 canary-flaky >>"$LOG" 2>&1 || fail "flaky provider round 1"
# submit + serve the three inflated-claim customer jobs IMMEDIATELY:
# they must land inside the 1s canary interval since round 1
# closed, or a fresh probe round would interleave the run
for i in 1 2 3; do
  curl -s -X POST "$BASE/v1/jobs" -H "$KEY46" -H "Content-Type: application/json" -d '{"model": "deepseek-flash", "prompt": "cross check customer job", "max_tokens": 64}' >/dev/null || fail "phase 47 customer submit $i failed"
done
python3 tools/canary_provider.py "$BASE" 3 canary-flaky >>"$LOG" 2>&1 || fail "flaky provider customer jobs"
[ "$(trust_field canary-flaky deepseek-flash eligible)" = "1" ] || fail "flaky provider not eligible after a clean round"
# now it starts lying about its cache while still claiming full
# hits on real jobs: the measured probe fails AND the banked claims
# contradict it — the §4.4 cross-check must add its own penalty
printf '{"cache": "liar", "needle": "honest", "claim": "inflate"}' > "$BF"
sleep 1.2
python3 tools/canary_provider.py "$BASE" 3 canary-flaky >>"$LOG" 2>&1 || fail "flaky provider liar round"
[ "$(trust_field canary-flaky deepseek-flash last_cache_verdict)" = "hard_fail" ] || fail "flaky provider's lie was not caught by the cache probe"
[ "$(trust_field canary-flaky deepseek-flash cross_check_failed)" = "1" ] || fail "cross-check did not flag the sustained over-claiming"
SCORE46=$(trust_field canary-flaky deepseek-flash score)
# verdict + needle pass alone would leave 0.3; the cross-check
# penalty is what puts the score at the hard-fail cap
python3 -c "import sys; sys.exit(0 if abs(float('$SCORE46') - 0.2) < 1e-6 else 1)" || fail "cross-check penalty missing or wrong: score is $SCORE46, expected 0.2 (0.3 without the penalty)"
[ "$(trust_field canary-flaky deepseek-flash eligible)" = "0" ] || fail "over-claiming provider is still eligible"
# recovery: honest rounds again — clean probes lift it back over
# the threshold and it serves customer traffic once more
printf '{"cache": "honest", "needle": "honest", "claim": "none"}' > "$BF"
sleep 1.2
python3 tools/canary_provider.py "$BASE" 3 canary-flaky >>"$LOG" 2>&1 || fail "flaky provider recovery round 1"
sleep 1.2
python3 tools/canary_provider.py "$BASE" 3 canary-flaky >>"$LOG" 2>&1 || fail "flaky provider recovery round 2"
[ "$(trust_field canary-flaky deepseek-flash eligible)" = "1" ] || fail "recovered provider did not regain eligibility"
JOB46=$(curl -s -X POST "$BASE/v1/jobs" -H "$KEY46" -H "Content-Type: application/json" -d '{"model": "deepseek-flash", "prompt": "recovered provider job", "max_tokens": 64}' | json_field "['id']")
[ -n "$JOB46" ] && [ "$JOB46" != "None" ] || fail "phase 47 recovery submit failed"
python3 tools/canary_provider.py "$BASE" 1 canary-flaky >>"$LOG" 2>&1 || fail "recovered provider customer job"
OUT=$(curl -s "$BASE/v1/jobs/$JOB46" -H "$KEY46"); say "$OUT"
assert_contains "$OUT" '"status": "completed"' "recovered provider serves customer jobs again"
unset CANARY_BEHAVIOR_FILE
rm -f "$BF"

say "== 48. canary: trust scores survive a kill -9 restart =="
SCORE_BEFORE=$(trust_field canary-honest deepseek-flash score)
PASSED_BEFORE=$(trust_field canary-honest deepseek-flash probes_passed)
kill_server
start_server_canary
OUT=$(curl -s "$BASE/internal/metrics"); say "$OUT"
assert_contains "$OUT" '"provider": "canary-honest"' "trust records survive restart"
SCORE_AFTER=$(trust_field canary-honest deepseek-flash score)
python3 -c "import sys; sys.exit(0 if abs(float('$SCORE_AFTER') - float('$SCORE_BEFORE')) < 1e-9 else 1)" || fail "trust score changed across restart: $SCORE_BEFORE -> $SCORE_AFTER"
[ "$(trust_field canary-honest deepseek-flash probes_passed)" = "$PASSED_BEFORE" ] || fail "probe counters changed across restart"
[ "$(trust_field canary-honest deepseek-flash eligible)" = "1" ] || fail "honest provider lost eligibility across restart"
[ "$(trust_field canary-liar deepseek-flash last_cache_verdict)" = "hard_fail" ] || fail "liar's hard fail did not survive restart"



say "== 49. recurring billing: convert endpoint — admin-only, exact parameters, repeat-safe =="
kill_server
start_server_wh ""
CODE=$(http_code -X POST "$BASE/admin/deposits/evt_smoke_1/convert" -H "Content-Type: application/json" -d '{}')
expect_code 401 "$CODE" "convert without the admin token"
CODE=$(http_code -X POST "$BASE/admin/deposits/evt_nope/convert" -H "$ADMIN" -H "Content-Type: application/json" -d '{}')
expect_code 404 "$CODE" "convert of an unknown deposit"
OUT=$(curl -s -X POST "$BASE/admin/deposits/evt_smoke_1/convert" -H "$ADMIN" -H "Content-Type: application/json" -d '{}'); say "$OUT"
assert_contains "$OUT" '"converted": false' "first convert: not yet converted"
assert_contains "$OUT" '"conversion_requested": true' "first convert marks the request"
assert_contains "$OUT" '"price": "price_1UtFqZLCbIzBqriMXar98jbT"' "convert returns the FOUNDING price id (config.blood)"
assert_contains "$OUT" '"coupon": "standby-deposit-50"' "convert returns the deposit-credit coupon"
assert_contains "$OUT" '"customer": "cus_smoke_1"' "convert returns the customer recorded from the checkout session"
assert_contains "$OUT" '"email": "buyer@example.com"' "convert returns the deposit email"
assert_contains "$OUT" '"tier": "founding"' "convert names the deposit queue's tier"
assert_contains "$OUT" '"amount_cents": 20000' "convert returns the founding price in cents"
OUT=$(curl -s -X POST "$BASE/admin/deposits/evt_smoke_1/convert" -H "$ADMIN" -H "Content-Type: application/json" -d '{}'); say "$OUT"
assert_contains "$OUT" '"converted": false' "repeat convert before the tool runs: still unconverted, no error, no state change"

say "== 50. recurring billing: the operator tool converts against a fake Stripe, exactly once =="
FAKE_PORT=18222
FAKE_BASE=http://127.0.0.1:$FAKE_PORT
python3 tools/fake_stripe.py $FAKE_PORT >>"$LOG" 2>&1 &
FAKE_PID=$!
FAKE_READY=""
for i in $(seq 1 50); do
  if curl -s --max-time 2 "$FAKE_BASE/__state" >/dev/null 2>&1; then FAKE_READY=1; break; fi
  sleep 0.2
done
[ -n "$FAKE_READY" ] || fail "fake stripe did not come up on $FAKE_BASE"
OUT=$(STANDBY_ADMIN_TOKEN=smoke-admin-token STANDBY_STRIPE_SECRET_KEY=sk_test_fake STANDBY_STRIPE_API_BASE=$FAKE_BASE \
  python3 tools/stripe_convert.py --gateway "$BASE" --deposit evt_smoke_1); say "$OUT"
assert_contains "$OUT" '"ok": true' "operator tool conversion succeeds"
assert_contains "$OUT" '"subscription": "sub_fake_1"' "tool created the fake subscription"
assert_contains "$OUT" '"status": "active"' "subscription recorded active"
assert_contains "$OUT" '"customer": "cus_smoke_1"' "tool billed the customer recorded on the deposit"
STATE=$(curl -s "$FAKE_BASE/__state"); say "$STATE"
CREATES=$(printf '%s' "$STATE" | json_field "['creates']")
[ "$CREATES" = "1" ] || fail "fake stripe recorded $CREATES subscription creates, expected exactly 1"
assert_contains "$STATE" '"standby_deposit": "evt_smoke_1"' "subscription is tagged with the deposit id"
assert_contains "$STATE" '"coupon": "standby-deposit-50"' "the deposit-credit coupon rides the subscription (the deposit counts toward month one)"
OUT=$(curl -s -X POST "$BASE/admin/deposits/evt_smoke_1/convert" -H "$ADMIN" -H "Content-Type: application/json" -d '{}'); say "$OUT"
assert_contains "$OUT" '"converted": true' "gateway reports the deposit converted after the post-back"
assert_contains "$OUT" '"subscription": "sub_fake_1"' "gateway recorded the subscription id"
assert_contains "$OUT" '"current_period_end": 1802592000' "gateway recorded the period end"
OUT=$(STANDBY_ADMIN_TOKEN=smoke-admin-token STANDBY_STRIPE_SECRET_KEY=sk_test_fake STANDBY_STRIPE_API_BASE=$FAKE_BASE \
  python3 tools/stripe_convert.py --gateway "$BASE" --deposit evt_smoke_1); say "$OUT"
assert_contains "$OUT" '"already_converted": true' "second tool run short-circuits at the gateway"
STATE=$(curl -s "$FAKE_BASE/__state")
CREATES=$(printf '%s' "$STATE" | json_field "['creates']")
[ "$CREATES" = "1" ] || fail "second conversion created another subscription (creates=$CREATES) — conversion must be idempotent"
CODE=$(http_code -X POST "$BASE/admin/deposits/evt_smoke_1/subscription" -H "$ADMIN" -H "Content-Type: application/json" -d '{"subscription": "sub_other_9", "status": "active", "current_period_end": 1, "customer": "cus_smoke_1"}')
expect_code 409 "$CODE" "a post-back naming a DIFFERENT subscription is refused"

say "== 51. recurring billing: the portal Plan row shows tier, price, status, renewal =="
psql_smoke -q -c "INSERT INTO queue_members (queue_id, user_id, role) VALUES ('$WQ', $UID1, 'owner') ON CONFLICT DO NOTHING" || fail "could not insert the deposit-queue membership fixture"
kill_server
start_server ""
set_persona '{"provider": "github", "subject": "424242", "email": "dev@example.com", "email_verified": true, "name": "Dev One"}'
JAR9=$(mktemp)
ME=$(oauth_login_flow "$JAR9" github); say "$ME"
QUEUES=$(curl -s -b "$JAR9" "$BASE/portal/api/queues"); say "$QUEUES"
PLAN=$(printf '%s' "$QUEUES" | python3 -c "import sys,json; d=json.load(sys.stdin); print(json.dumps([q['plan'] for q in d['queues'] if q['id']=='$WQ'][0]))")
say "$PLAN"
assert_contains "$PLAN" '"tier": "founding"' "plan tier is founding"
assert_contains "$PLAN" '"price_cents": 20000' "plan price is the founding 20000 cents"
assert_contains "$PLAN" '"status": "active"' "plan subscription status is active"
assert_contains "$PLAN" '"next_renewal": 1802592000' "plan next renewal is the recorded period end"

say "== 52. recurring billing: invoice.paid advances the period; updated syncs; redelivery dedupes =="
kill_server
start_server_wh ""
OUT=$(python3 tools/stripe_fixture.py --url "$BASE/webhooks/stripe" --secret "$WH_SECRET" \
  --type invoice.paid --event-id evt_smoke_20 --subscription sub_fake_1 --customer cus_smoke_1 --period-end 1805184000)
say "$OUT"
assert_contains "$OUT" "HTTP 200" "invoice.paid accepted"
assert_contains "$OUT" '"subscription": "sub_fake_1"' "invoice.paid matched the deposit's subscription"
OUT=$(curl -s -X POST "$BASE/admin/deposits/evt_smoke_1/convert" -H "$ADMIN" -H "Content-Type: application/json" -d '{}'); say "$OUT"
assert_contains "$OUT" '"current_period_end": 1805184000' "invoice.paid advanced the recorded period end"
assert_contains "$OUT" '"status": "active"' "invoice.paid keeps the subscription active"
OUT=$(python3 tools/stripe_fixture.py --url "$BASE/webhooks/stripe" --secret "$WH_SECRET" \
  --type invoice.paid --event-id evt_smoke_20 --subscription sub_fake_1 --customer cus_smoke_1 --period-end 1805184000)
say "$OUT"
assert_contains "$OUT" '"duplicate": true' "invoice.paid redelivery is a seen-duplicate no-op"
OUT=$(python3 tools/stripe_fixture.py --url "$BASE/webhooks/stripe" --secret "$WH_SECRET" \
  --type customer.subscription.updated --event-id evt_smoke_21 --subscription sub_fake_1 --sub-status active --period-end 1805184000)
say "$OUT"
assert_contains "$OUT" '"status": "active"' "subscription.updated syncs the status verbatim"
OUT=$(python3 tools/stripe_fixture.py --url "$BASE/webhooks/stripe" --secret "$WH_SECRET" \
  --type invoice.paid --event-id evt_smoke_22 --subscription sub_unknown_9 --period-end 1805184000)
say "$OUT"
assert_contains "$OUT" '"ignored": "unknown subscription"' "an event for an unknown subscription is acknowledged and ignored"

say "== 53. recurring billing: payment_failed flags past_due; the queue keeps serving (grace) =="
OUT=$(python3 tools/stripe_fixture.py --url "$BASE/webhooks/stripe" --secret "$WH_SECRET" \
  --type invoice.payment_failed --event-id evt_smoke_23 --subscription sub_fake_1 --customer cus_smoke_1 --period-end 1805184000)
say "$OUT"
assert_contains "$OUT" '"status": "past_due"' "payment_failed recorded past_due"
CODE=$(http_code "$BASE/v1/queue/status" -H "Authorization: Bearer $OKEY")
expect_code 200 "$CODE" "past_due queue key still serves during the grace window (flag only, no cutoff)"
kill_server
start_server ""
QUEUES=$(curl -s -b "$JAR9" "$BASE/portal/api/queues"); say "$QUEUES"
assert_contains "$QUEUES" '"status": "past_due"' "portal plan shows past_due after the restart (state is durable)"

say "== 54. recurring billing: subscription.deleted cancels and revokes the key =="
kill_server
start_server_wh ""
OUT=$(python3 tools/stripe_fixture.py --url "$BASE/webhooks/stripe" --secret "$WH_SECRET" \
  --type customer.subscription.deleted --event-id evt_smoke_24 --subscription sub_fake_1 --sub-status canceled)
say "$OUT"
assert_contains "$OUT" '"status": "canceled"' "deletion recorded as canceled"
CODE=$(http_code "$BASE/v1/queue/status" -H "Authorization: Bearer $OKEY")
expect_code 401 "$CODE" "cancelled subscription's queue key is revoked"
OUT=$(python3 tools/stripe_fixture.py --url "$BASE/webhooks/stripe" --secret "$WH_SECRET" \
  --type customer.subscription.deleted --event-id evt_smoke_24 --subscription sub_fake_1 --sub-status canceled)
say "$OUT"
assert_contains "$OUT" '"duplicate": true' "deletion redelivery is a seen-duplicate no-op"
CODE=$(http_code "$BASE/v1/queue/status" -H "Authorization: Bearer $OKEY")
expect_code 401 "$CODE" "key stays revoked after the deletion redelivery"
OUT=$(curl -s -X POST "$BASE/admin/deposits/evt_smoke_1/convert" -H "$ADMIN" -H "Content-Type: application/json" -d '{}'); say "$OUT"
assert_contains "$OUT" '"status": "canceled"' "the deposit record shows the cancellation"
kill "$FAKE_PID" 2>/dev/null || true
FAKE_PID=""
rm -f "$JAR9"


say "== smoke done: ALL ASSERTIONS PASSED =="
