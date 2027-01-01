#!/usr/bin/env python3
"""Client-side helper for inference/check.sh — speaks to the gateway
exactly as a customer / operator would, over real HTTP.

Subcommands (all print one JSON object on stdout):
    stream   BASE KEY MODEL PROMPT IDEM   streaming chat completion;
                                          prints {text, words}
    chat     BASE KEY MODEL PROMPT        non-streaming completion;
                                          prints the gateway's JSON
    submit   BASE KEY MODEL PROMPT MAXTOKENS
                                          POST /v1/jobs; prints {id,...}
    job      BASE KEY ID                  GET /v1/jobs/ID; prints JSON
    waitjob  BASE KEY ID TIMEOUT_SECS     poll until completed/failed
    expected BACKEND_BASE MODEL PROMPT MAXTOKENS
                                          direct non-streaming call to
                                          the mock backend; prints
                                          {content, usage}
"""
import http.client
import json
import sys
import time
import urllib.parse


def full_path(base, path):
    """Join a base URL (which may carry a path prefix like /v1, as
    STANDBY_BACKEND_URL does) with a route path. Dropping the prefix
    was a real bug here — every backend call 404'd — so all helpers
    funnel through this one join."""
    prefix = urllib.parse.urlsplit(base).path.rstrip("/")
    return prefix + path


def post_json(base, path, payload, headers=None, timeout=60):
    p = urllib.parse.urlsplit(base)
    conn = http.client.HTTPConnection(p.hostname, p.port or 80,
                                      timeout=timeout)
    try:
        h = {"Content-Type": "application/json"}
        if headers:
            h.update(headers)
        conn.request("POST", full_path(base, path),
                     body=json.dumps(payload), headers=h)
        resp = conn.getresponse()
        raw = resp.read().decode("utf-8", "replace")
        return resp.status, (json.loads(raw) if raw else {})
    finally:
        conn.close()


def get_json(base, path, headers=None):
    p = urllib.parse.urlsplit(base)
    conn = http.client.HTTPConnection(p.hostname, p.port or 80, timeout=15)
    try:
        conn.request("GET", full_path(base, path), headers=headers or {})
        resp = conn.getresponse()
        raw = resp.read().decode("utf-8", "replace")
        return resp.status, (json.loads(raw) if raw else {})
    finally:
        conn.close()


def cmd_stream(base, key, model, prompt, idem):
    p = urllib.parse.urlsplit(base)
    conn = http.client.HTTPConnection(p.hostname, p.port or 80, timeout=60)
    payload = {"model": model,
               "messages": [{"role": "user", "content": prompt}],
               "stream": True, "max_tokens": 1024}
    try:
        conn.request("POST", full_path(base, "/v1/chat/completions"),
                     body=json.dumps(payload),
                     headers={"Content-Type": "application/json",
                              "Authorization": f"Bearer {key}",
                              "Idempotency-Key": idem})
        resp = conn.getresponse()
        if resp.status != 200:
            print(json.dumps({"error": f"HTTP {resp.status}",
                              "body": resp.read().decode("utf-8", "replace")}))
            return 1
        text = []
        while True:
            line = resp.readline()
            if not line:
                break
            line = line.strip()
            if not line.startswith(b"data:"):
                continue
            data = line[5:].strip()
            if data == b"[DONE]":
                break
            try:
                chunk = json.loads(data.decode("utf-8", "replace"))
            except json.JSONDecodeError:
                continue
            for choice in chunk.get("choices", []):
                content = (choice.get("delta") or {}).get("content")
                if content:
                    text.append(content)
        assembled = "".join(text)
        print(json.dumps({"text": assembled,
                          "words": len(assembled.split())}))
        return 0
    finally:
        conn.close()


def main(argv):
    cmd = argv[1]
    if cmd == "stream":
        return cmd_stream(argv[2], argv[3], argv[4], argv[5], argv[6])
    if cmd == "chat":
        base, key, model, prompt = argv[2:6]
        # NOTE: an explicit Idempotency-Key is sent because the
        # gateway's no-key fingerprint path currently CRASHES the
        # gateway (integer_overflow trap in fingerprint, main.blood —
        # see inference/README.md "Protocol notes" #3). Stock OpenAI
        # clients do not send this header; until the gateway is fixed
        # they would take the gateway down with one request.
        import hashlib
        idem = "e2e-chat-" + hashlib.sha256(prompt.encode()).hexdigest()[:16]
        status, obj = post_json(
            base, "/v1/chat/completions",
            {"model": model,
             "messages": [{"role": "user", "content": prompt}],
             "stream": False, "max_tokens": 1024},
            headers={"Authorization": f"Bearer {key}",
                     "Idempotency-Key": idem}, timeout=45)
        print(json.dumps({"status": status, **obj}))
        return 0 if status == 200 else 1
    if cmd == "submit":
        base, key, model, prompt, maxtok = argv[2:7]
        status, obj = post_json(
            base, "/v1/jobs",
            {"model": model, "prompt": prompt,
             "max_tokens": int(maxtok)},
            headers={"Authorization": f"Bearer {key}"})
        print(json.dumps({"status": status, **obj}))
        return 0 if status == 202 else 1
    if cmd == "job":
        base, key, jid = argv[2:5]
        status, obj = get_json(base, f"/v1/jobs/{jid}",
                               headers={"Authorization": f"Bearer {key}"})
        print(json.dumps({"status": status, **obj}))
        return 0
    if cmd == "waitjob":
        base, key, jid, timeout = argv[2], argv[3], argv[4], float(argv[5])
        deadline = time.time() + timeout
        last = {}
        while time.time() < deadline:
            _, obj = get_json(base, f"/v1/jobs/{jid}",
                              headers={"Authorization": f"Bearer {key}"})
            last = obj
            if obj.get("status") in ("completed", "failed"):
                print(json.dumps(obj))
                return 0 if obj.get("status") == "completed" else 1
            time.sleep(0.4)
        print(json.dumps({"error": "timeout", "last": last}))
        return 1
    if cmd == "expected":
        base, model, prompt, maxtok = argv[2:6]
        status, obj = post_json(
            base, "/chat/completions",
            {"model": model,
             "messages": [{"role": "user", "content": prompt}],
             "stream": False, "max_tokens": int(maxtok)})
        content = obj["choices"][0]["message"]["content"]
        print(json.dumps({"content": content, "usage": obj.get("usage")}))
        return 0 if status == 200 else 1
    print(f"unknown subcommand {cmd}", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
