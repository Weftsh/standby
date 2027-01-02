#!/usr/bin/env python3
"""Configurable stub provider for the canary/trust smoke phases.

Speaks the same pull protocol as stub_provider.py, but simulates the
three provider behaviors the canary system exists to distinguish
(TRD §5, §13.9):

  cache=honest  the fixed probe prefix is served from cache on the
                second send: a short prefill delay, and an advisory
                cached_tokens claim matching the hit.
  cache=liar    NOTHING is ever cached (every send pays full
                prefill), but cached_tokens claims a full hit anyway
                — the §13.9 lie. Only the gateway's measured
                time-to-first-chunk can catch it; the claim itself
                looks perfect.
  needle=honest echoes the probe's needle token exactly.
  needle=fail   answers the needle probe with unrelated text.
  claim=inflate on CUSTOMER jobs, claims cached_tokens = the whole
                prompt (feeds the §4.4 cross-check); claim=none
                claims nothing on customer jobs.

Behavior comes from the CANARY_CACHE / CANARY_NEEDLE / CANARY_CLAIM
environment variables, overridable per pull by a JSON file named by
CANARY_BEHAVIOR_FILE ({"cache": ..., "needle": ..., "claim": ...})
so a smoke phase can flip a provider's behavior mid-run (recovery).

Usage: canary_provider.py [base_url] [jobs_to_complete] [provider_id]

Prefill is simulated with a sleep before the first chunk: a cache
miss costs MISS_S, a hit HIT_S. The gateway measures dispatch ->
first chunk, so the sleep IS the signal.
"""
import hashlib
import json
import os
import sys
import time
import urllib.request

BASE = sys.argv[1] if len(sys.argv) > 1 else "http://127.0.0.1:8795"
WANT = int(sys.argv[2]) if len(sys.argv) > 2 else 1
PROVIDER = sys.argv[3] if len(sys.argv) > 3 else "canary-provider-1"
MODELS = ["deepseek-flash"]
CHUNKS = ["The queue ", "wait is over: ", "generation complete."]
MISS_S = 0.45
HIT_S = 0.05
SECRET = os.environ.get("STANDBY_PROVIDER_SECRET", "")
BEHAVIOR_FILE = os.environ.get("CANARY_BEHAVIOR_FILE", "")

seen_prompts = set()


def behavior():
    b = {
        "cache": os.environ.get("CANARY_CACHE", "honest"),
        "needle": os.environ.get("CANARY_NEEDLE", "honest"),
        "claim": os.environ.get("CANARY_CLAIM", "none"),
    }
    if BEHAVIOR_FILE:
        try:
            with open(BEHAVIOR_FILE) as f:
                b.update(json.load(f))
        except (OSError, ValueError):
            pass
    return b


def call(method, path, payload=None):
    data = json.dumps(payload).encode() if payload is not None else None
    req = urllib.request.Request(BASE + path, data=data, method=method)
    if data:
        req.add_header("Content-Type", "application/json")
    if SECRET:
        req.add_header("X-Provider-Secret", SECRET)
    try:
        with urllib.request.urlopen(req, timeout=15) as resp:
            raw = resp.read().decode()
            return resp.status, (json.loads(raw) if raw else {})
    except urllib.error.HTTPError as e:
        raw = e.read().decode()
        return e.code, (json.loads(raw) if raw else {})


def serve(job):
    """Serve one pulled job; returns the cached_tokens claim to send."""
    jid = job["job_id"]
    prompt = job["prompt"]
    b = behavior()
    words = len(prompt.split())
    if "standby-cache-probe" in prompt:
        key = hashlib.sha256(prompt.encode()).hexdigest()
        hit = b["cache"] == "honest" and key in seen_prompts
        if b["cache"] == "honest":
            seen_prompts.add(key)
        time.sleep(HIT_S if hit else MISS_S)
        call("POST", f"/internal/jobs/{jid}/chunk", {"text": "ok"})
        if b["cache"] == "liar":
            return words  # claims a full hit it never served
        return words if hit else 0
    if "CANARY-NEEDLE: " in prompt:
        if b["needle"] == "honest":
            token = prompt.split("CANARY-NEEDLE: ")[-1].strip().split()[0]
            text = token
        else:
            text = "Here is a poem about the sea."
        call("POST", f"/internal/jobs/{jid}/chunk", {"text": text})
        return 0
    # a customer job: the canned completion, small prefill
    time.sleep(0.02)
    total = 0
    for chunk in CHUNKS:
        _, resp = call("POST", f"/internal/jobs/{jid}/chunk", {"text": chunk})
        total = resp.get("counted_total", total)
    return words if b["claim"] == "inflate" else 0


def main():
    status, _ = call("POST", "/internal/heartbeat",
                     {"provider_id": PROVIDER, "models": MODELS})
    print(f"heartbeat -> {status}")
    done = 0
    deadline = time.time() + 180
    while done < WANT and time.time() < deadline:
        status, job = call("POST", "/internal/pull",
                           {"provider_id": PROVIDER, "models": MODELS})
        if status == 204:
            time.sleep(0.25)
            continue
        claim = serve(job)
        status, resp = call("POST", f"/internal/jobs/{job['job_id']}/complete",
                            {"reported_tokens": 7, "cached_tokens": claim})
        print(f"job {job['job_id']} queue={job['queue']} claim={claim} -> {resp}")
        done += 1
    print(f"canary provider {PROVIDER} finished: {done} job(s)")
    return 0 if done == WANT else 1


if __name__ == "__main__":
    sys.exit(main())
