#!/usr/bin/env bash
# Standby smoke test (milestones 1+2+2.5+3, unified): provision -> queue -> pull ->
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
assert_contains "$OUT" '"status": "queued"' "queued job still queued after restart"
OUT=$(curl -s "$BASE/v1/jobs/$PULLED" -H "$KEY"); say "$OUT"
assert_contains "$OUT" '"status": "queued"' "in-flight job requeued after restart (not lost, not stuck running)"

say "== 12. reattach to a pre-crash completed job still answers =="
OUT=$(curl -s -X POST "$BASE/v1/chat/completions" -H "$KEY" \
  -H "Idempotency-Key: smoke-ns-1" -H "Content-Type: application/json" \
  -d '{"model": "deepseek-flash", "messages": [{"role": "user", "content": "say hi"}], "stream": false}')
say "$OUT"
assert_contains "$OUT" '"id": "chatcmpl-1"' "reattach after restart lands on job 1"
assert_contains "$OUT" '"completion_tokens": 7' "completed result survives restart"

say "== 13. the two crash-surviving jobs now complete, charged once each =="
OUT=$(python3 tools/stub_provider.py "$BASE" 2) || fail "stub provider run 4"
say "$OUT"
for J in $JOB4 $JOB5; do
  OUT=$(curl -s "$BASE/v1/jobs/$J" -H "$KEY"); say "$OUT"
  assert_contains "$OUT" '"status": "completed"' "job $J completes after restart"
  assert_contains "$OUT" '"gateway_tokens": 7' "job $J metered once"
done
OUT=$(curl -s "$BASE/internal/metrics"); say "$OUT"
assert_contains "$OUT" '"ledger_entries": 5' "ledger has exactly one entry per completed job"
OUT=$(curl -s "$BASE/v1/queue/status" -H "$KEY"); say "$OUT"
assert_contains "$OUT" '"jobs_done": 5' "jobs_done after recovery completions"

say "== 14. snapshot path: tiny snapshot cadence, kill -9, reboot =="
kill_server
start_server 3
JOB6=$(curl -s -X POST "$BASE/v1/jobs" -H "$KEY" -H "Content-Type: application/json" \
  -d '{"model": "deepseek-flash", "prompt": "snapshot me", "max_tokens": 64}' | json_field "['id']")
[ "$JOB6" = "6" ] || fail "expected job 6 after restarts (next_id persisted), got $JOB6"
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
OUT=$(curl -s "$BASE/v1/jobs/$JOB6" -H "$KEY"); say "$OUT"
assert_contains "$OUT" '"status": "completed"' "job 6 restored from snapshot"
assert_contains "$OUT" '"gateway_tokens": 7' "job 6 result restored from snapshot"
OUT=$(curl -s "$BASE/internal/metrics"); say "$OUT"
assert_contains "$OUT" '"jobs": 6' "metrics jobs after snapshot reboot"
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

say "== 29. advisory cached_tokens: metrics show the claim, accounting ignores it =="
SERVED_BEFORE=$(curl -s "$BASE/v1/queue/status" -H "$KEY" | json_field "['served_cents']")
JOBC=$(curl -s -X POST "$BASE/v1/jobs" -H "$KEY" -H "Content-Type: application/json" \
  -d '{"model": "deepseek-flash", "prompt": "cache honest", "max_tokens": 64}' | json_field "['id']")
PULLED=$(curl -s -X POST "$BASE/internal/pull" -H "Content-Type: application/json" \
  -d '{"provider_id": "cache-honest", "models": ["deepseek-flash", "glm-5.3", "kimi-pro"]}' | json_field "['job_id']")
[ "$PULLED" = "$JOBC" ] || fail "cache-honest pull leased job $PULLED, expected $JOBC"
OUT=$(curl -s -X POST "$BASE/internal/jobs/$JOBC/chunk" -H "Content-Type: application/json" -d '{"text": "alpha beta gamma"}')
assert_contains "$OUT" '"counted_total": 3' "honest cache job chunk"
OUT=$(curl -s -X POST "$BASE/internal/jobs/$JOBC/complete" -H "Content-Type: application/json" -d '{"reported_tokens": 3, "cached_tokens": 1234}')
say "$OUT"
assert_contains "$OUT" '"gateway_tokens": 3' "honest cache job completes on gateway count"
OUT=$(curl -s "$BASE/internal/metrics"); say "$OUT"
assert_contains "$OUT" '"cached_tokens_total": 1234' "metrics expose the advisory cached total"
assert_contains "$OUT" '"smoke": 1234' "metrics expose the advisory cached total per queue"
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
OUT=$(curl -s "$BASE/internal/metrics"); say "$OUT"
assert_contains "$OUT" '"cached_tokens_total": 1000001233' "advisory total is the sum of claims, nothing more"
SERVED_AFTER=$(curl -s "$BASE/v1/queue/status" -H "$KEY" | json_field "['served_cents']")
[ "$SERVED_AFTER" = "$SERVED_BEFORE" ] || fail "served_cents moved under cached claims: $SERVED_BEFORE -> $SERVED_AFTER (both jobs are sub-cent at gateway value; the exact f64 invariant is pinned by the unit test)"

say "== smoke done: ALL ASSERTIONS PASSED =="
