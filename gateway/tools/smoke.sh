#!/usr/bin/env bash
# Milestone-1 smoke test: submit -> queue -> pull -> stream -> ledger.
# This is a deterministic CHECK, not a demo: every step asserts its
# expected evidence and the script exits non-zero on the first mismatch.
# (Hardened after the first run: a bare `wait` blocked on the server
# process itself, the EXIT trap's kill was not found in the restricted
# shell, and a process-substitution tee lost the final section of the
# log. All three failure modes are designed out below and the asserts
# would have caught the run's claims being wrong.)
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

PORT=8795
BASE=http://127.0.0.1:$PORT
KEY="Authorization: Bearer sk-standby-dev"

STANDBY_PORT=$PORT STANDBY_HOLD_SECS=3 STANDBY_KEEPALIVE_SECS=1 \
  STANDBY_TICK_SECS=3600 ./standby_gateway >>"$LOG" 2>&1 &
SERVER_PID=$!
cleanup() {
  kill "$SERVER_PID" 2>/dev/null || /bin/kill "$SERVER_PID" 2>/dev/null || true
}
trap cleanup EXIT

READY=""
for i in $(seq 1 50); do
  if curl -s --max-time 2 "$BASE/health" >/dev/null 2>&1; then READY=1; break; fi
  sleep 0.2
done
[ -n "$READY" ] || fail "server did not come up on $BASE"
say "== health =="
OUT=$(curl -s "$BASE/health"); say "$OUT"
assert_contains "$OUT" '"ok": true' "health"

say "== 1. non-streaming chat completion, no provider yet: bounded hold -> 429 =="
OUT=$(curl -s -i -X POST "$BASE/v1/chat/completions" -H "$KEY" \
  -H "Idempotency-Key: smoke-ns-1" -H "Content-Type: application/json" \
  -d '{"model": "deepseek-flash", "messages": [{"role": "user", "content": "say hi"}], "stream": false}')
say "$OUT"
assert_contains "$OUT" "429 Too Many Requests" "bounded hold status"
assert_contains "$OUT" "Retry-After:" "bounded hold header"
assert_contains "$OUT" '"job_id": 1' "bounded hold body"

say "== 2. stub provider pulls the queued job and streams it =="
OUT=$(python3 tools/stub_provider.py "$BASE" 1) || fail "stub provider run 1"
say "$OUT"
assert_contains "$OUT" "pulled job 1" "provider pull"
assert_contains "$OUT" "counted_total=7" "gateway-side counting"
assert_contains "$OUT" "'gateway_tokens': 7" "completion metering"

say "== 3. retry with the same Idempotency-Key: reattaches, completes =="
OUT=$(curl -s -X POST "$BASE/v1/chat/completions" -H "$KEY" \
  -H "Idempotency-Key: smoke-ns-1" -H "Content-Type: application/json" \
  -d '{"model": "deepseek-flash", "messages": [{"role": "user", "content": "say hi"}], "stream": false}')
say "$OUT"
assert_contains "$OUT" '"id": "chatcmpl-1"' "reattach lands on job 1"
assert_contains "$OUT" "The queue wait is over: generation complete." "reattached result"
assert_contains "$OUT" '"completion_tokens": 7' "reattached usage"

say "== 4. async job: submit (202), provider runs, poll to completion =="
JOB=$(curl -s -X POST "$BASE/v1/jobs" -H "$KEY" -H "Content-Type: application/json" \
  -d '{"model": "glm-5.3", "prompt": "async hello", "max_tokens": 64}' \
  | python3 -c "import sys,json;print(json.load(sys.stdin)['id'])")
[ "$JOB" = "2" ] || fail "async submit: expected job 2, got $JOB"
OUT=$(curl -s "$BASE/v1/jobs/$JOB" -H "$KEY"); say "$OUT"
assert_contains "$OUT" '"status": "queued"' "async job starts queued"
OUT=$(python3 tools/stub_provider.py "$BASE" 1) || fail "stub provider run 2"
say "$OUT"
OUT=$(curl -s "$BASE/v1/jobs/$JOB" -H "$KEY"); say "$OUT"
assert_contains "$OUT" '"status": "completed"' "async job completes"
assert_contains "$OUT" '"gateway_tokens": 7' "ledger uses gateway count"
assert_contains "$OUT" '"reported_tokens": 999999' "provider claim kept as fraud signal only"

say "== 5. streaming completion, provider serving concurrently =="
python3 tools/stub_provider.py "$BASE" 1 >>"$LOG" 2>&1 &
PROVIDER_PID=$!
OUT=$(curl -s -N --max-time 30 -X POST "$BASE/v1/chat/completions" -H "$KEY" \
  -H "Idempotency-Key: smoke-s-1" -H "Content-Type: application/json" \
  -d '{"model": "deepseek-flash", "messages": [{"role": "user", "content": "stream please"}], "stream": true}')
say "$OUT"
assert_contains "$OUT" ": standby queue keepalive" "SSE keepalive while queued"
assert_contains "$OUT" "data: [DONE]" "SSE stream terminates"
wait "$PROVIDER_PID" || fail "stub provider run 3"

say "== 6. queue status + metrics =="
OUT=$(curl -s "$BASE/v1/queue/status" -H "$KEY"); say "$OUT"
assert_contains "$OUT" '"jobs_done": 3' "queue jobs_done"
OUT=$(curl -s "$BASE/internal/metrics"); say "$OUT"
assert_contains "$OUT" '"jobs": 3' "metrics jobs"
assert_contains "$OUT" '"ledger_entries": 3' "metrics ledger"
assert_contains "$OUT" '"providers": 1' "metrics providers (one stub, heartbeats upsert)"

say "== smoke done: ALL ASSERTIONS PASSED =="
