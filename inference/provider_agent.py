#!/usr/bin/env python3
"""Standby provider agent — Provider #0's serving-side agent.

This is the inference service's gateway-facing half (TRD §1 principle
#4, §3.1, §4.3, §4.4). It integrates with the Standby gateway ONLY
through the provider pull protocol:

    POST /internal/heartbeat            {provider_id, models, telemetry...}
    POST /internal/pull                 {provider_id, models} -> job | 204
    POST /internal/jobs/{id}/chunk      {text}   (gateway meters the stream)
    POST /internal/jobs/{id}/complete   {reported_tokens}  (advisory only)
    GET  /internal/metrics

and with the local serving backend (SGLang preferred, or vLLM) through
its OpenAI-compatible API. No shared database, no gateway internals.

Job payload reality (gateway milestone 1-3 + fix pass 1): a pulled
job is {job_id, model, queue, prompt, max_tokens}. The `prompt` field
carries either a raw prompt string (async /v1/jobs submissions) or,
for chat completions, the gateway's canonical serialization of the
client's FULL messages array (gateway Fix C):
[{"role": "...", "content": "..."}, ...]. The agent forwards a
serialized array to the backend AS the messages array — roles and
contents byte-faithful, no system prompt injected, no re-templating,
no reordering (§4.4 session & prefix discipline: byte-stable prompts
are what make the backend's prefix cache pay off) — and a raw prompt
as a single user message.

Failure behavior (TRD §2.7, §11 risk 5):
- Backend dies mid-job   -> stop forwarding, NEVER complete. The job
  stays leased at the gateway; gateway-side recovery returns it to
  QUEUED (today: on gateway restart — the gateway has no lease-expiry
  yet; see inference/README.md "Protocol notes").
- Gateway unreachable mid-job -> abandon the job cleanly, keep
  heartbeating and reconnecting. The loop never dies on one job.

Backend usage is ADVISORY (TRD §2.6): the gateway counts tokens from
the stream itself. We still report our backend's completion-token count
on /complete, and per-job prompt/cached token counts in this agent's
log + heartbeat aggregates, cross-checkable against canary probes.

Config (env):
    STANDBY_GATEWAY_URL     default http://127.0.0.1:8795
    STANDBY_BACKEND_URL     OpenAI-compatible base of the local backend,
                            e.g. http://127.0.0.1:30000/v1 (SGLang) —
                            no default; the agent refuses to pull
                            without a healthy backend anyway
    STANDBY_PROVIDER_ID     default "provider-0"
    STANDBY_MODEL_MAP       JSON {gateway_model: backend_model},
                            default {"deepseek-flash": "deepseek-v4.1-flash-1214"}
    STANDBY_HEARTBEAT_SECS  default 5
    STANDBY_MAX_CONCURRENCY default 2 (local admission: pull only when
                            a slot is free — TRD §3.1 "pull = claim")
    STANDBY_POLL_SECS       idle delay between empty pulls, default 0.5
    STANDBY_LOG_HEARTBEATS  "1" (default) logs one compact telemetry
                            line per heartbeat; "0" silences them

Python 3 stdlib only — this runs beside SGLang/vLLM on the GPU box.
"""

import http.client
import json
import os
import signal
import sys
import threading
import time
import urllib.parse
import urllib.request
import urllib.error


def env(name, default=None):
    v = os.environ.get(name)
    return default if v is None or v == "" else v


GATEWAY_URL = env("STANDBY_GATEWAY_URL", "http://127.0.0.1:8795").rstrip("/")
BACKEND_URL = env("STANDBY_BACKEND_URL", "http://127.0.0.1:30000/v1").rstrip("/")
PROVIDER_ID = env("STANDBY_PROVIDER_ID", "provider-0")
# Shared secret for the gateway's /internal/* gate (gateway Fix E):
# when set, every gateway call carries X-Provider-Secret. Must match
# the gateway's STANDBY_PROVIDER_SECRET; unset = no header (the gate
# is off on the gateway side too, by design).
PROVIDER_SECRET = env("STANDBY_PROVIDER_SECRET", "")
HEARTBEAT_SECS = float(env("STANDBY_HEARTBEAT_SECS", "5"))
MAX_CONCURRENCY = int(env("STANDBY_MAX_CONCURRENCY", "2"))
POLL_SECS = float(env("STANDBY_POLL_SECS", "0.5"))
LOG_HEARTBEATS = env("STANDBY_LOG_HEARTBEATS", "1") == "1"

try:
    MODEL_MAP = json.loads(env("STANDBY_MODEL_MAP",
                               '{"deepseek-flash": "deepseek-v4.1-flash-1214"}'))
except json.JSONDecodeError as e:
    print(f"FATAL: STANDBY_MODEL_MAP is not valid JSON: {e}", file=sys.stderr)
    sys.exit(2)
GATEWAY_MODELS = sorted(MODEL_MAP.keys())

BACKEND_ROOT = BACKEND_URL[:-3] if BACKEND_URL.endswith("/v1") else BACKEND_URL


def log(event, **fields):
    rec = {"ts": round(time.time(), 3), "event": event, "provider": PROVIDER_ID}
    rec.update(fields)
    print(json.dumps(rec), flush=True)


def count_words(text):
    """Whitespace token count — the same tokenizer the gateway uses
    (core.blood count_tokens), used only for the advisory fallback when
    a backend stream ends without a usage block."""
    n = 0
    in_word = False
    for ch in text:
        if ch in " \n\r\t":
            in_word = False
        elif not in_word:
            in_word = True
            n += 1
    return n


# ---------------------------------------------------------------- stats

class Stats:
    def __init__(self):
        self.lock = threading.Lock()
        self.active = 0                # jobs executing right now
        self.completed = 0
        self.abandoned = 0
        self.streamed_tokens = 0       # tokens forwarded to the gateway
        self.toks_ewma = 0.0           # delivered tok/s, EWMA (§3.2 layer 2)
        self._last_chunk_at = None
        self.cache_prompt_tokens = 0   # advisory aggregates (§4.4)
        self.cache_cached_tokens = 0
        self.draining = False

    def chunk_forwarded(self, tokens):
        now = time.monotonic()
        with self.lock:
            self.streamed_tokens += tokens
            if self._last_chunk_at is not None:
                dt = now - self._last_chunk_at
                if dt > 0.001:
                    inst = tokens / dt
                    self.toks_ewma = inst if self.toks_ewma == 0 else \
                        0.8 * self.toks_ewma + 0.2 * inst
            self._last_chunk_at = now

    def snapshot(self):
        with self.lock:
            return {
                "active_requests": self.active,
                # Pull = claim: the agent never holds a local queue of
                # leased-but-unstarted jobs, so local waiting is 0 by
                # construction (TRD §3.1 local admission).
                "local_waiting": 0,
                "delivered_tok_s_ewma": round(self.toks_ewma, 2),
                "jobs_completed": self.completed,
                "jobs_abandoned": self.abandoned,
                "streamed_tokens": self.streamed_tokens,
                "cache_advisory_totals": {
                    "prompt_tokens": self.cache_prompt_tokens,
                    "cached_tokens": self.cache_cached_tokens,
                },
                "draining": self.draining,
            }


STATS = Stats()


# ---------------------------------------------------------------- http

def gateway_call(method, path, payload=None, timeout=15):
    """One short-lived HTTP call to the gateway. Returns (status, obj).
    Raises OSError/http.client.HTTPException on transport failure."""
    parts = urllib.parse.urlsplit(GATEWAY_URL)
    conn = http.client.HTTPConnection(parts.hostname, parts.port or 80,
                                      timeout=timeout)
    try:
        body = json.dumps(payload) if payload is not None else None
        headers = {"Content-Type": "application/json"} if body else {}
        if PROVIDER_SECRET:
            headers["X-Provider-Secret"] = PROVIDER_SECRET
        conn.request(method, path, body=body, headers=headers)
        resp = conn.getresponse()
        raw = resp.read().decode("utf-8", "replace")
        obj = None
        if raw:
            try:
                obj = json.loads(raw)
            except json.JSONDecodeError:
                obj = None
        return resp.status, obj
    finally:
        conn.close()


def backend_get(path, timeout=5):
    req = urllib.request.Request(BACKEND_URL + path, method="GET")
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return resp.status, resp.read().decode("utf-8", "replace")


# ------------------------------------------------------- backend health

_health_lock = threading.Lock()
_health_cache = {"at": 0.0, "ok": False, "models": []}


def backend_health(force=False):
    """Liveness + residency: GET {backend}/models. Cached for 2s so a
    pool of workers doesn't stampede the backend. Healthy only if every
    mapped backend model is actually being served."""
    now = time.monotonic()
    with _health_lock:
        if not force and now - _health_cache["at"] < 2.0:
            return _health_cache["ok"], list(_health_cache["models"])
    ok, models = False, []
    try:
        status, raw = backend_get("/models", timeout=3)
        if status == 200:
            data = json.loads(raw).get("data", [])
            models = [m.get("id", "") for m in data]
            wanted = set(MODEL_MAP.values())
            ok = wanted.issubset(set(models))
    except Exception:
        ok, models = False, []
    with _health_lock:
        _health_cache.update(at=now, ok=ok, models=models)
    return ok, models


def backend_cache_stats():
    """Best-effort prefix-cache counters from the backend's Prometheus
    /metrics (vLLM: vllm:prefix_cache_{hits,queries}_total; SGLang:
    sglang:cache_hit_rate and friends). Raw values, uninterpreted —
    names differ across engines/versions, so we sum any metric whose
    name carries the markers. Returns None when unavailable."""
    hits = queries = rate = None
    try:
        req = urllib.request.Request(BACKEND_ROOT + "/metrics", method="GET")
        with urllib.request.urlopen(req, timeout=3) as resp:
            text = resp.read().decode("utf-8", "replace")
    except Exception:
        return None
    for line in text.splitlines():
        if line.startswith("#") or " " not in line:
            continue
        name, _, val = line.partition(" ")
        try:
            val = float(val.strip())
        except ValueError:
            continue
        lname = name.lower()
        if "prefix_cache_hits" in lname or "cache_hits_total" in lname:
            hits = (hits or 0.0) + val
        elif "prefix_cache_queries" in lname or "cache_queries_total" in lname:
            queries = (queries or 0.0) + val
        elif "cache_hit_rate" in lname:
            rate = val
    if hits is None and queries is None and rate is None:
        return None
    out = {}
    if hits is not None:
        out["hits"] = hits
    if queries is not None:
        out["queries"] = queries
    if rate is not None:
        out["hit_rate"] = rate
    return out


# ---------------------------------------------------------------- usage

def extract_usage(usage):
    """Normalize an OpenAI-style usage block across engines.

    Returns (prompt_tokens, completion_tokens, cached_tokens|None).

    Cached-token locations seen in the wild:
    - OpenAI / vLLM / SGLang (recent): usage.prompt_tokens_details.cached_tokens
    - DeepSeek API shape:              usage.prompt_cache_hit_tokens
    - some SGLang versions:           usage.cached_tokens (top level)
    """
    if not usage:
        return None, None, None
    prompt = usage.get("prompt_tokens")
    completion = usage.get("completion_tokens")
    cached = None
    details = usage.get("prompt_tokens_details") or {}
    if isinstance(details, dict) and details.get("cached_tokens") is not None:
        cached = details.get("cached_tokens")
    elif usage.get("prompt_cache_hit_tokens") is not None:
        cached = usage.get("prompt_cache_hit_tokens")
    elif usage.get("cached_tokens") is not None:
        cached = usage.get("cached_tokens")
    return prompt, completion, cached


# ------------------------------------------------------------ job exec

def job_messages(prompt):
    """Build the backend messages array for a pulled job (see the
    header note): the gateway's canonical serialization of a chat
    request's messages array is forwarded as-is; anything else is a
    raw prompt and becomes a single user message."""
    try:
        parsed = json.loads(prompt)
    except (json.JSONDecodeError, TypeError):
        parsed = None
    if (isinstance(parsed, list) and parsed
            and all(isinstance(m, dict) and "role" in m and "content" in m
                    for m in parsed)):
        return [{"role": m["role"], "content": m["content"]} for m in parsed]
    return [{"role": "user", "content": prompt}]


class JobAbandoned(Exception):
    def __init__(self, reason):
        super().__init__(reason)
        self.reason = reason


def run_job(job):
    """Execute one pulled job against the backend, forwarding each
    streamed chunk to the gateway as it arrives. Completes the job at
    the gateway only on a cleanly finished backend stream. Raises
    JobAbandoned otherwise — the caller records it and moves on."""
    job_id = job["job_id"]
    gw_model = job["model"]
    backend_model = MODEL_MAP.get(gw_model)
    if backend_model is None:
        raise JobAbandoned(f"no backend mapping for model {gw_model}")

    # §4.4 discipline: the conversation goes through byte-for-byte —
    # a serialized messages array is forwarded as the messages array,
    # a raw prompt as one user message. No system prompt, no wrapping,
    # no reordering — the backend's prefix cache keys on exactly this.
    payload = {
        "model": backend_model,
        "messages": job_messages(job["prompt"]),
        "max_tokens": job.get("max_tokens") or 1024,
        "stream": True,
        "stream_options": {"include_usage": True},
    }
    parts = urllib.parse.urlsplit(BACKEND_URL)
    conn = http.client.HTTPConnection(parts.hostname, parts.port or 80,
                                      timeout=120)
    try:
        conn.request("POST", parts.path.rstrip("/") + "/chat/completions",
                     body=json.dumps(payload),
                     headers={"Content-Type": "application/json"})
        resp = conn.getresponse()
    except Exception as e:
        conn.close()
        raise JobAbandoned(f"backend unreachable at job start: {e}")

    if resp.status != 200:
        try:
            detail = resp.read().decode("utf-8", "replace")[:200]
        except Exception:
            detail = ""
        conn.close()
        raise JobAbandoned(f"backend HTTP {resp.status}: {detail}")

    streamed_text = []
    usage = None
    saw_done = False
    saw_finish = False
    try:
        while True:
            line = resp.readline()
            if not line:
                break  # EOF — clean only if we saw [DONE]/finish
            line = line.strip()
            if not line.startswith(b"data:"):
                continue
            data = line[5:].strip()
            if data == b"[DONE]":
                saw_done = True
                break
            try:
                chunk = json.loads(data.decode("utf-8", "replace"))
            except json.JSONDecodeError:
                continue
            if chunk.get("usage"):
                usage = chunk["usage"]
            for choice in chunk.get("choices", []):
                delta = choice.get("delta") or {}
                text = delta.get("content")
                if choice.get("finish_reason"):
                    saw_finish = True
                if text:
                    # Forward first, record second: if the gateway is
                    # gone, this raises and the job is abandoned rather
                    # than half-delivered.
                    status, _ = gateway_call(
                        "POST", f"/internal/jobs/{job_id}/chunk",
                        {"text": text}, timeout=15)
                    if status != 200:
                        raise JobAbandoned(
                            f"gateway chunk POST returned {status}")
                    streamed_text.append(text)
                    STATS.chunk_forwarded(count_words(text))
    except JobAbandoned:
        raise
    except Exception as e:
        # Backend died mid-stream (reset, truncated body, timeout) or
        # the gateway vanished mid-job. Either way: do NOT complete.
        raise JobAbandoned(f"stream interrupted: {e}")
    finally:
        conn.close()

    if not (saw_done or saw_finish):
        raise JobAbandoned("backend stream ended without [DONE]/finish_reason")

    prompt_tokens, completion_tokens, cached_tokens = extract_usage(usage)
    if completion_tokens is None:
        # Advisory fallback: count what we actually streamed, with the
        # gateway's own tokenizer, and say so in the log.
        completion_tokens = count_words("".join(streamed_text))
        usage_source = "local_count_fallback"
    else:
        usage_source = "backend_usage"

    with STATS.lock:
        if prompt_tokens is not None:
            STATS.cache_prompt_tokens += prompt_tokens
        if cached_tokens is not None:
            STATS.cache_cached_tokens += cached_tokens

    try:
        status, resp_obj = gateway_call(
            "POST", f"/internal/jobs/{job_id}/complete",
            {"reported_tokens": completion_tokens,
             # Advisory KV-cache claim (TRD §4.4): the gateway caps it
             # at the job's gateway-counted prompt_tokens and prices
             # the capped count at 0.1x list (Fix D). 0 when the
             # backend reported no cache usage.
             "cached_tokens": cached_tokens or 0}, timeout=15)
    except Exception as e:
        raise JobAbandoned(f"gateway unreachable at complete: {e}")
    if status != 200:
        # e.g. our lease expired (the job was requeued and may be
        # re-run by another provider) or the gateway restarted and
        # failed the job under ZDR recovery — either way it is no
        # longer ours to complete.
        raise JobAbandoned(f"gateway complete returned {status}")

    log("job_complete", job_id=job_id, model=gw_model,
        queue=job.get("queue"), prompt_tokens=prompt_tokens,
        cached_tokens=cached_tokens, completion_tokens=completion_tokens,
        reported_tokens=completion_tokens, usage_source=usage_source,
        gateway_tokens=(resp_obj or {}).get("gateway_tokens"))


# ---------------------------------------------------------------- loops

def heartbeat_loop(stop):
    while not stop.is_set():
        try:
            healthy, resident = backend_health()
            payload = {
                "provider_id": PROVIDER_ID,
                "models": GATEWAY_MODELS,
                "telemetry": {
                    **STATS.snapshot(),
                    "backend_healthy": healthy,
                    "resident_models": resident,
                    "backend_cache": backend_cache_stats(),
                },
            }
            status, _ = gateway_call("POST", "/internal/heartbeat",
                                     payload, timeout=5)
            if LOG_HEARTBEATS:
                log("heartbeat", status=status, **payload["telemetry"])
        except Exception as e:
            # Gateway down (e.g. restarting): keep heartbeating. This
            # is the reconnect path e2e phase (e) exercises.
            if LOG_HEARTBEATS:
                log("heartbeat_failed", error=str(e))
        stop.wait(HEARTBEAT_SECS)


def worker_loop(stop, slot):
    while not stop.is_set():
        if STATS.draining:
            return
        healthy, _ = backend_health()
        if not healthy:
            stop.wait(1.0)
            continue
        try:
            status, job = gateway_call(
                "POST", "/internal/pull",
                {"provider_id": PROVIDER_ID, "models": GATEWAY_MODELS},
                timeout=15)
        except Exception:
            stop.wait(POLL_SECS)  # gateway unreachable; heartbeat loop reports it
            continue
        if status == 204 or not job:
            stop.wait(POLL_SECS)
            continue
        if status != 200:
            stop.wait(POLL_SECS)
            continue
        with STATS.lock:
            STATS.active += 1
        try:
            run_job(job)
            with STATS.lock:
                STATS.completed += 1
        except JobAbandoned as e:
            with STATS.lock:
                STATS.abandoned += 1
            log("job_abandoned", job_id=job.get("job_id"),
                model=job.get("model"), reason=e.reason)
        except Exception as e:  # a single job must never kill the loop
            with STATS.lock:
                STATS.abandoned += 1
            log("job_error", job_id=job.get("job_id"), error=repr(e))
        finally:
            with STATS.lock:
                STATS.active -= 1


def main():
    stop = threading.Event()

    def on_signal(signum, _frame):
        # Graceful drain (TRD §3.1): stop pulling, let in-flight jobs
        # finish, keep heartbeating with draining=true until they do.
        if not STATS.draining:
            log("drain_started", signal=signum)
        STATS.draining = True

    signal.signal(signal.SIGTERM, on_signal)
    signal.signal(signal.SIGINT, on_signal)

    log("agent_start", gateway=GATEWAY_URL, backend=BACKEND_URL,
        models=MODEL_MAP, heartbeat_secs=HEARTBEAT_SECS,
        max_concurrency=MAX_CONCURRENCY)

    hb = threading.Thread(target=heartbeat_loop, args=(stop,),
                          name="heartbeat", daemon=True)
    hb.start()
    workers = []
    for i in range(MAX_CONCURRENCY):
        t = threading.Thread(target=worker_loop, args=(stop, i),
                             name=f"worker-{i}", daemon=True)
        t.start()
        workers.append(t)

    while not STATS.draining:
        time.sleep(0.25)
    # Draining: wait (bounded) for in-flight jobs, then stop.
    deadline = time.monotonic() + 30
    while time.monotonic() < deadline:
        with STATS.lock:
            if STATS.active == 0:
                break
        time.sleep(0.25)
    stop.set()
    log("agent_stop", completed=STATS.completed, abandoned=STATS.abandoned)
    return 0


if __name__ == "__main__":
    sys.exit(main())
