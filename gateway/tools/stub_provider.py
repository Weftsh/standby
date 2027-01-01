#!/usr/bin/env python3
"""Stub Standby provider for the milestone-1 smoke test.

Speaks the pull protocol: heartbeat, pull a job, stream the canned
completion back in chunks (the gateway meters the stream itself), then
complete with a wildly inflated reported_tokens value — the ledger must
record only the gateway-counted tokens.

Usage: stub_provider.py [base_url] [jobs_to_complete]

When STANDBY_PROVIDER_SECRET is set in the environment, every call
carries the X-Provider-Secret header (Fix E) — the same env var the
inference agent will read; the gateway enforces it on /internal/*.
"""
import json
import os
import sys
import time
import urllib.request

BASE = sys.argv[1] if len(sys.argv) > 1 else "http://127.0.0.1:8795"
WANT = int(sys.argv[2]) if len(sys.argv) > 2 else 1
PROVIDER = "stub-provider-1"
CHUNKS = ["The queue ", "wait is over: ", "generation complete."]
REPORTED_LIE = 999999  # the fraud-signal canary: must NOT reach the ledger
SECRET = os.environ.get("STANDBY_PROVIDER_SECRET", "")


def call(method, path, payload=None):
    data = json.dumps(payload).encode() if payload is not None else None
    req = urllib.request.Request(BASE + path, data=data, method=method)
    if data:
        req.add_header("Content-Type", "application/json")
    if SECRET:
        req.add_header("X-Provider-Secret", SECRET)
    try:
        with urllib.request.urlopen(req, timeout=10) as resp:
            raw = resp.read().decode()
            return resp.status, (json.loads(raw) if raw else {})
    except urllib.error.HTTPError as e:
        raw = e.read().decode()
        return e.code, (json.loads(raw) if raw else {})


def main():
    status, _ = call("POST", "/internal/heartbeat",
                     {"provider_id": PROVIDER,
                      "models": ["deepseek-flash", "glm-5.3", "kimi-pro"]})
    print(f"heartbeat -> {status}")
    done = 0
    deadline = time.time() + 60
    while done < WANT and time.time() < deadline:
        status, job = call("POST", "/internal/pull",
                           {"provider_id": PROVIDER,
                            "models": ["deepseek-flash", "glm-5.3", "kimi-pro"]})
        if status == 204:
            time.sleep(0.5)
            continue
        jid = job["job_id"]
        print(f"pulled job {jid} model={job['model']} queue={job['queue']}")
        for chunk in CHUNKS:
            status, resp = call("POST", f"/internal/jobs/{jid}/chunk",
                                {"text": chunk})
            print(f"  chunk {chunk!r} -> gateway counted_total={resp['counted_total']}")
        status, resp = call("POST", f"/internal/jobs/{jid}/complete",
                            {"reported_tokens": REPORTED_LIE})
        print(f"  complete (reported_tokens={REPORTED_LIE}) -> {resp}")
        done += 1
    print(f"stub provider finished: {done} job(s)")
    return 0 if done == WANT else 1


if __name__ == "__main__":
    sys.exit(main())
