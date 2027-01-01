#!/usr/bin/env bash
# Standby inference service verify entry point — the definition of done
# for Provider #0's agent. Boots the REAL gateway (Blood, on a real
# Postgres), the mock backend, and the provider agent, then drives the
# whole path over real HTTP:
#
#   (a) streaming chat completion through gateway -> agent -> backend,
#       text assembled == the backend's deterministic output, and the
#       gateway's own ledger/usage carries the gateway-counted tokens
#   (b) non-streaming completion through the same path
#   (c) a repeated long prefix shows cached-token advisory telemetry
#       from the agent (cold job: 0; warm job: the shared prefix)
#   (d) backend killed mid-job -> the agent does NOT complete it; after
#       backend restart + gateway restart, the gateway's ZDR recovery
#       FAILS the in-flight job (its prompt was never persisted, so it
#       can never be re-served) and charges nothing; a fresh
#       resubmission of the same work completes, charged exactly once
#   (e) gateway killed -9 and restarted -> the agent reconnects on its
#       own and resumes pulling; a fresh job completes
#
# The gateway runs with STANDBY_PROVIDER_SECRET set for the whole run:
# every agent -> gateway call must carry X-Provider-Secret (Fix E).
#
# Every assertion is named; the script exits non-zero on the first
# mismatch. Logs: tools/e2e-evidence.log (this script), plus
# .e2e-{gateway,mock,agent}.log for the three processes.
set -u
cd "$(dirname "$0")"
LOG=tools/e2e-evidence.log
: > "$LOG"
GW_LOG=tools/.e2e-gateway.log
MOCK_LOG=tools/.e2e-mock.log
AGENT_LOG=tools/.e2e-agent.log
: > "$GW_LOG"; : > "$MOCK_LOG"; : > "$AGENT_LOG"

say() { echo "$@" | tee -a "$LOG"; }
fail() { echo "E2E FAIL: $1" | tee -a "$LOG"; exit 1; }
assert_eq() { # actual expected label
  [ "$1" = "$2" ] || fail "$3: expected [$2], got [$1]"
}
assert_ge() { # actual min label
  [ "$1" -ge "$2" ] 2>/dev/null || fail "$3: expected >= $2, got [$1]"
}
json_field() { python3 -c "import sys,json;d=json.load(sys.stdin);print(eval(sys.argv[1]))" "$1"; }
agent_job_field() { # job_id field -> last matching job_complete/job_abandoned value
  python3 - "$AGENT_LOG" "$1" "$2" <<'PYEOF'
import json, sys
path, jid, field = sys.argv[1], int(sys.argv[2]), sys.argv[3]
val = ""
for line in open(path):
    try:
        rec = json.loads(line)
    except json.JSONDecodeError:
        continue
    if rec.get("job_id") == jid and rec.get("event") in ("job_complete", "job_abandoned"):
        val = rec.get(field, "")
print(val)
PYEOF
}

GW_PORT=8895
GW=http://127.0.0.1:$GW_PORT
MOCK_PORT=8399
MOCK=http://127.0.0.1:$MOCK_PORT
DB_URL="postgresql://standby:standby@127.0.0.1:5432/standby_inference"
ADMIN="Authorization: Bearer e2e-admin-token"
GW_PID=""; MOCK_PID=""; AGENT_PID=""

# The whole run is provider-secret gated (gateway Fix E): the gateway
# boots with STANDBY_PROVIDER_SECRET set (exported here, inherited by
# every start_gateway), and the agent — launched with the same
# environment — must present X-Provider-Secret on every /internal/*
# call. If the agent's header wiring regresses, phase 1 never sees a
# provider register and the run fails there.
PROV_SECRET="e2e-provider-secret"
export STANDBY_PROVIDER_SECRET="$PROV_SECRET"

cleanup() {
  for pid in "$AGENT_PID" "$MOCK_PID" "$GW_PID"; do
    [ -n "$pid" ] && { kill "$pid" 2>/dev/null || /bin/kill "$pid" 2>/dev/null || true; }
  done
}
trap cleanup EXIT
kill9() { # pid
  /bin/kill -9 "$1" 2>/dev/null || kill -9 "$1" 2>/dev/null || true
  wait "$1" 2>/dev/null || true
  sleep 0.3
}
wait_http() { # url timeout_secs label
  local deadline=$(( $(date +%s) + $2 ))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    if curl -s --max-time 2 "$1" >/dev/null 2>&1; then return 0; fi
    sleep 0.25
  done
  fail "$3: $1 did not answer within $2s"
}

start_gateway() {
  STANDBY_PORT=$GW_PORT STANDBY_HOLD_SECS=30 STANDBY_KEEPALIVE_SECS=1 \
    STANDBY_TICK_SECS=3600 STANDBY_DATABASE_URL="$DB_URL" \
    STANDBY_ADMIN_TOKEN=e2e-admin-token \
    ../gateway/standby_gateway >>"$GW_LOG" 2>&1 &
  GW_PID=$!
  wait_http "$GW/health" 15 "gateway boot"
}
start_mock() {
  MOCK_PORT=$MOCK_PORT python3 mock_backend.py >>"$MOCK_LOG" 2>&1 &
  MOCK_PID=$!
  wait_http "$MOCK/health" 10 "mock backend boot"
}
metrics_field() { curl -s -H "X-Provider-Secret: $PROV_SECRET" "$GW/internal/metrics" | json_field "d['$1']"; }

say "== 0. setup: python syntax, Postgres, gateway build =="
python3 -m py_compile provider_agent.py mock_backend.py tools/e2e_client.py \
  || fail "python syntax"
# Regression check (integration 2): a chat job's prompt is the
# gateway's serialized messages array (Fix C) and must reach the
# backend AS a messages array — wrapping it in one user message again
# broke phase (a) on the first merged run.
python3 - <<'PYEOF' || fail "job_messages unit check"
import provider_agent as pa
arr = '[{"role": "system", "content": "be terse"}, {"role": "user", "content": "hi"}]'
msgs = pa.job_messages(arr)
assert msgs == [{"role": "system", "content": "be terse"},
                {"role": "user", "content": "hi"}], msgs
assert pa.job_messages("plain prompt") == [{"role": "user", "content": "plain prompt"}]
assert pa.job_messages('{"not": "messages"}') == [{"role": "user", "content": '{"not": "messages"}'}]
assert pa.job_messages('[1, 2]') == [{"role": "user", "content": "[1, 2]"}]
print("job_messages ok")
PYEOF
bash ../db/setup-local.sh >>"$LOG" 2>&1 || fail "db/setup-local.sh"
PGPASSWORD=standby psql -h 127.0.0.1 -U standby -d postgres -v ON_ERROR_STOP=1 -q \
  -c "DROP DATABASE IF EXISTS standby_inference WITH (FORCE)" \
  -c "CREATE DATABASE standby_inference" >>"$LOG" 2>&1 \
  || fail "could not create the standby_inference database"
PGPASSWORD=standby psql -h 127.0.0.1 -U standby -d standby_inference \
  -v ON_ERROR_STOP=1 -q -f ../db/schema.sql >>"$LOG" 2>&1 \
  || fail "could not apply db/schema.sql"
if command -v blood >/dev/null 2>&1; then BLOOD=blood;
elif [ -x "$HOME/.blood/bin/blood" ]; then BLOOD="$HOME/.blood/bin/blood";
else fail "blood toolchain not found"; fi
( cd ../gateway && "$BLOOD" load . >>"../inference/$LOG" 2>&1 && "$BLOOD" build >>"../inference/$LOG" 2>&1 ) \
  || fail "gateway build"
[ -x ../gateway/standby_gateway ] || fail "gateway binary missing after build"
say "setup ok"

say "== 1. boot gateway + mock backend + provider agent =="
start_gateway
CODE=$(curl -s -o /dev/null -w "%{http_code}" "$GW/internal/metrics")
assert_eq "$CODE" "401" "metrics without the provider secret is refused (gateway Fix E)"
CODE=$(curl -s -o /dev/null -w "%{http_code}" -H "X-Provider-Secret: wrong-secret" "$GW/internal/metrics")
assert_eq "$CODE" "401" "metrics with the wrong provider secret is refused"
start_mock
STANDBY_GATEWAY_URL=$GW STANDBY_BACKEND_URL=$MOCK/v1 \
  STANDBY_PROVIDER_ID=provider-0-e2e STANDBY_HEARTBEAT_SECS=1 \
  STANDBY_MAX_CONCURRENCY=2 \
  python3 provider_agent.py >>"$AGENT_LOG" 2>&1 &
AGENT_PID=$!
PROVIDERS=""
for i in $(seq 1 40); do
  PROVIDERS=$(metrics_field providers 2>/dev/null || echo 0)
  [ "${PROVIDERS:-0}" -ge 1 ] 2>/dev/null && break
  sleep 0.5
done
assert_ge "${PROVIDERS:-0}" 1 "heartbeat: agent registered with the gateway"
say "agent heartbeating (providers=$PROVIDERS)"

APIKEY=$(curl -s -X POST "$GW/admin/queues" -H "$ADMIN" \
  -H "Content-Type: application/json" -d '{"id": "e2e"}' | json_field "d['api_key']")
[ -n "$APIKEY" ] || fail "provisioning the e2e queue returned no api_key"
KEY="Authorization: Bearer $APIKEY"
say "queue e2e provisioned"

LEDGER0=$(metrics_field ledger_entries)

say "== (a) streaming completion: text + gateway-side metering =="
PROMPT_A="alpha streaming request about gateway metering and honest token counts"
OUT=$(python3 tools/e2e_client.py stream "$GW" "$APIKEY" deepseek-flash "$PROMPT_A" e2e-stream-1) \
  || fail "streaming client: $OUT"
say "$OUT"
TEXT_A=$(echo "$OUT" | json_field "d['text']")
WORDS_A=$(echo "$OUT" | json_field "d['words']")
EXPECTED_A=$(python3 tools/e2e_client.py expected "$MOCK/v1" deepseek-v4.1-flash-1214 "$PROMPT_A" 1024 \
  | json_field "d['content']")
assert_eq "$TEXT_A" "$EXPECTED_A" "streamed text assembled == backend output"
LEDGER1=$(metrics_field ledger_entries)
assert_eq "$LEDGER1" "$((LEDGER0 + 1))" "ledger gained exactly one entry"
say "streamed words=$WORDS_A ledger=$LEDGER0->$LEDGER1"

say "== (b) non-streaming completion =="
say "NOTE: the client sends an explicit Idempotency-Key — the gateway's no-key fingerprint path crashes it (README protocol note #3)"
PROMPT_B="bravo non streaming request that must return one json completion"
OUT=$(python3 tools/e2e_client.py chat "$GW" "$APIKEY" deepseek-flash "$PROMPT_B") \
  || fail "non-streaming client: $OUT"
say "$OUT"
CONTENT_B=$(echo "$OUT" | json_field "d['choices'][0]['message']['content']")
GTOK_B=$(echo "$OUT" | json_field "d['usage']['completion_tokens']")
EXPECTED_B=$(python3 tools/e2e_client.py expected "$MOCK/v1" deepseek-v4.1-flash-1214 "$PROMPT_B" 1024 \
  | json_field "d['content']")
assert_eq "$CONTENT_B" "$EXPECTED_B" "non-streaming content == backend output"
assert_eq "$GTOK_B" "$(echo "$EXPECTED_B" | wc -w | tr -d ' ')" \
  "gateway-counted completion_tokens == words in the text"

say "== (c) prefix cache: advisory cached tokens on the repeat =="
PREFIX=$(python3 -c "print(' '.join('shared%03d' % i for i in range(200)))")
JOB1=$(python3 tools/e2e_client.py submit "$GW" "$APIKEY" deepseek-flash "$PREFIX alpha tail one" 16 \
  | json_field "d['id']")
python3 tools/e2e_client.py waitjob "$GW" "$APIKEY" "$JOB1" 30 >/dev/null \
  || fail "prefix job 1 did not complete"
JOB2=$(python3 tools/e2e_client.py submit "$GW" "$APIKEY" deepseek-flash "$PREFIX beta tail two" 16 \
  | json_field "d['id']")
python3 tools/e2e_client.py waitjob "$GW" "$APIKEY" "$JOB2" 30 >/dev/null \
  || fail "prefix job 2 did not complete"
CACHED1=$(agent_job_field "$JOB1" cached_tokens)
CACHED2=$(agent_job_field "$JOB2" cached_tokens)
say "job $JOB1 cached_tokens=$CACHED1; job $JOB2 cached_tokens=$CACHED2"
assert_eq "$CACHED1" "0" "cold prefix: first job reports 0 cached tokens"
assert_ge "$CACHED2" 176 "warm prefix: second job reports the shared prefix as cached (>= 11 blocks x 16)"
# The claim must also reach the GATEWAY's ledger view (cached_tokens
# on /complete -> metrics cached_tokens_total): the agent once logged
# the number without sending it, and the 0.1x cache pricing silently
# never applied.
CTOTAL=$(metrics_field cached_tokens_total)
assert_ge "${CTOTAL:-0}" "$CACHED2" "gateway ingested the advisory cached tokens on /complete"

say "== (d) backend dies mid-job: no completion; ZDR recovery fails it; resubmission completes =="
LEDGER_D0=$(metrics_field ledger_entries)
curl -s -X POST "$MOCK/control/kill_after" -H "Content-Type: application/json" \
  -d '{"tokens": 3}' >/dev/null || fail "arming the mock kill switch"
PROMPT_D="delta job whose backend dies mid generation and must not be charged"
JOBD=$(python3 tools/e2e_client.py submit "$GW" "$APIKEY" deepseek-flash "$PROMPT_D" 24 \
  | json_field "d['id']")
ABANDONED=""
for i in $(seq 1 50); do
  if grep -q "\"event\": \"job_abandoned\".*\"job_id\": $JOBD," "$AGENT_LOG" 2>/dev/null; then
    ABANDONED=1; break
  fi
  sleep 0.4
done
[ -n "$ABANDONED" ] || fail "agent did not abandon job $JOBD after the backend died"
STATUS_D=$(python3 tools/e2e_client.py job "$GW" "$APIKEY" "$JOBD" | json_field "d['status']")
assert_eq "$STATUS_D" "running" "backend death: job is stranded leased, NOT completed"
LEDGER_D1=$(metrics_field ledger_entries)
assert_eq "$LEDGER_D1" "$LEDGER_D0" "backend death: no ledger entry for the dead job"
say "job $JOBD abandoned by the agent, uncharged, still leased at the gateway"
start_mock   # fresh backend (kill switch cleared with the dead process)
kill9 "$GW_PID"
start_gateway
say "gateway restarted: ZDR recovery FAILS in-flight jobs (prompts are never persisted)"
STATUS_D2=$(python3 tools/e2e_client.py job "$GW" "$APIKEY" "$JOBD" | json_field "d['status']")
assert_eq "$STATUS_D2" "failed" "recovery fails the in-flight job by design (ZDR)"
LEDGER_D2=$(metrics_field ledger_entries)
assert_eq "$LEDGER_D2" "$LEDGER_D0" "the failed job was never charged"
OUT=$(python3 tools/e2e_client.py job "$GW" "$APIKEY" "$JOBD"); say "$OUT"
assert_eq "$(echo "$OUT" | json_field "d['value_cents']")" "0" "failed job carries zero value"
# A fresh resubmission of the same work is a NEW job: it completes
# through the (restarted) backend and is charged exactly once.
JOBD2=$(python3 tools/e2e_client.py submit "$GW" "$APIKEY" deepseek-flash "$PROMPT_D" 24 \
  | json_field "d['id']")
[ -n "$JOBD2" ] && [ "$JOBD2" != "$JOBD" ] || fail "resubmission did not create a fresh job"
OUT=$(python3 tools/e2e_client.py waitjob "$GW" "$APIKEY" "$JOBD2" 40) \
  || fail "resubmitted job $JOBD2 did not complete: $OUT"
say "$OUT"
GTOK_D=$(echo "$OUT" | json_field "d['gateway_tokens']")
assert_eq "$GTOK_D" "24" "resubmitted job charged exactly the clean run (24), not 24 + the 3 partial tokens"
RESULT_D=$(echo "$OUT" | json_field "d['result']")
EXPECTED_D=$(python3 tools/e2e_client.py expected "$MOCK/v1" deepseek-v4.1-flash-1214 "$PROMPT_D" 24 \
  | json_field "d['content']")
assert_eq "$RESULT_D" "$EXPECTED_D" "resubmitted job result == backend output"
LEDGER_D3=$(metrics_field ledger_entries)
assert_eq "$LEDGER_D3" "$((LEDGER_D0 + 1))" "exactly one ledger entry across death + failure + resubmission"

say "== (e) gateway kill -9: agent reconnects and resumes on its own =="
kill9 "$GW_PID"
start_gateway
PROVIDERS=""
for i in $(seq 1 40); do
  PROVIDERS=$(metrics_field providers 2>/dev/null || echo 0)
  [ "${PROVIDERS:-0}" -ge 1 ] 2>/dev/null && break
  sleep 0.5
done
assert_ge "${PROVIDERS:-0}" 1 "agent reconnected after gateway restart"
JOBE=$(python3 tools/e2e_client.py submit "$GW" "$APIKEY" deepseek-flash \
  "echo job proving the agent resumed pulling after the gateway restart" 16 \
  | json_field "d['id']")
OUT=$(python3 tools/e2e_client.py waitjob "$GW" "$APIKEY" "$JOBE" 40) \
  || fail "post-restart job $JOBE did not complete: $OUT"
say "$OUT"
assert_eq "$(echo "$OUT" | json_field "d['gateway_tokens']")" "16" \
  "post-restart job metered correctly"

say "== e2e done: ALL ASSERTIONS PASSED =="
