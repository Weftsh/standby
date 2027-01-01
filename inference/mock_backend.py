#!/usr/bin/env python3
"""Deterministic OpenAI-compatible streaming backend — the dev stand-in
for SGLang/vLLM on this GPU-less VM. Used ONLY by inference/check.sh
e2e phases; never a production component.

What it models, deliberately:
- Streaming chat completions (SSE) with per-word chunks, an explicit
  [DONE], and a final usage chunk when stream_options.include_usage
  is set — the shapes vLLM and SGLang emit.
- A block prefix cache (TRD §4.4): prompts are tokenized on whitespace
  (the gateway's tokenizer), split into hash-chained 16-token blocks;
  the cached-token count of a request is its longest block-aligned
  prefix already in the cache. First touch of a prefix reports 0; a
  repeat reports the full shared prefix. Simulated prefill delay is
  proportional to UNCACHED tokens, so a cache hit also shows up as
  lower TTFT, like the real engines.
- Deterministic generation: the output words are a pure function of
  the prompt (SHA-256 seeded), so the same prompt yields byte-identical
  text streamed or not, run after run — the e2e check compares the
  gateway-assembled text against a direct call.
- Usage in the OpenAI/vLLM/SGLang shape:
  {prompt_tokens, completion_tokens, total_tokens,
   prompt_tokens_details: {cached_tokens}}.
- GET /metrics with vLLM-style prefix-cache counters
  (token-denominated in this mock; real vLLM counters vary by version).

Test controls (not OpenAI surface):
    POST /control/kill_after  {"tokens": N}  — the NEXT streaming
        request kills the whole process (os._exit) after N content
        chunks: a backend dying mid-generation, for real.
    POST /control/reset_cache {}             — empty the prefix cache.
    GET  /control/state                      — cache + request stats.

Config (env): MOCK_PORT (default 30000), MOCK_MODEL_ID (default
"deepseek-v4.1-flash-1214"), MOCK_TOKENS_PER_SEC (default 5000),
MOCK_PREFILL_MS_PER_TOKEN (default 0.5), MOCK_MAX_OUTPUT (default 40).
"""

import hashlib
import json
import os
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = int(os.environ.get("MOCK_PORT", "30000"))
MODEL_ID = os.environ.get("MOCK_MODEL_ID", "deepseek-v4.1-flash-1214")
TOKENS_PER_SEC = float(os.environ.get("MOCK_TOKENS_PER_SEC", "5000"))
PREFILL_MS_PER_TOKEN = float(os.environ.get("MOCK_PREFILL_MS_PER_TOKEN", "0.5"))
MAX_OUTPUT = int(os.environ.get("MOCK_MAX_OUTPUT", "40"))
BLOCK = 16  # tokens per prefix-cache block (cf. §13.9's 128-token blocks;
            # 16 keeps e2e prefixes short while exercising the same shape)

VOCAB = ("agent queue token stream cache prefix model serving latency "
         "standby gateway provider budget throttle floor burst priority "
         "session prompt context window compute idle capacity meter "
         "ledger job pull heartbeat checkpoint weight resident evict "
         "prefetch radix block hash chain node fleet margin solvent").split()


def tokenize(text):
    return text.split()


def block_hashes(tokens):
    """Hash-chained block digests: block i's hash covers blocks 0..i,
    so a shared prefix yields identical leading hashes (radix shape)."""
    out = []
    h = b""
    for i in range(0, len(tokens) - BLOCK + 1, BLOCK):
        h = hashlib.sha256(h + " ".join(tokens[i:i + BLOCK]).encode()).digest()
        out.append(h)
    return out


def generate(prompt, max_tokens):
    """Deterministic canned generation derived from the prompt."""
    n = max_tokens if max_tokens and max_tokens > 0 else MAX_OUTPUT
    n = min(n, MAX_OUTPUT)
    if n <= 0:
        n = 1
    seed = hashlib.sha256(prompt.encode()).digest()
    words = []
    for i in range(n):
        d = hashlib.sha256(seed + i.to_bytes(4, "big")).digest()
        words.append(VOCAB[int.from_bytes(d[:4], "big") % len(VOCAB)])
    return words


class State:
    def __init__(self):
        self.lock = threading.Lock()
        self.cache = set()          # block digests resident in the "KV cache"
        self.kill_after = None      # one-shot mid-stream process kill
        self.requests = 0
        self.prompt_tokens_total = 0
        self.cached_tokens_total = 0


STATE = State()


def cache_lookup(tokens):
    """Returns (cached_tokens, all_block_hashes). Caller inserts after."""
    hashes = block_hashes(tokens)
    cached_blocks = 0
    with STATE.lock:
        for h in hashes:
            if h in STATE.cache:
                cached_blocks += 1
            else:
                break
    return cached_blocks * BLOCK, hashes


def cache_insert(hashes):
    with STATE.lock:
        STATE.cache.update(hashes)


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):  # keep the e2e log readable
        pass

    # -- helpers ------------------------------------------------------
    def _json(self, code, obj):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _body(self):
        n = int(self.headers.get("Content-Length") or 0)
        return self.rfile.read(n) if n else b""

    # -- routes -------------------------------------------------------
    def do_GET(self):
        if self.path == "/health":
            self._json(200, {"status": "ok"})
        elif self.path == "/v1/models":
            self._json(200, {"object": "list", "data": [
                {"id": MODEL_ID, "object": "model", "owned_by": "standby-mock"}]})
        elif self.path == "/metrics":
            with STATE.lock:
                q, h = STATE.prompt_tokens_total, STATE.cached_tokens_total
            body = ("# mock prefix-cache counters (token-denominated)\n"
                    f"vllm:prefix_cache_queries_total {q}\n"
                    f"vllm:prefix_cache_hits_total {h}\n").encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/plain")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        elif self.path == "/control/state":
            with STATE.lock:
                self._json(200, {"cache_blocks": len(STATE.cache),
                                 "requests": STATE.requests,
                                 "prompt_tokens_total": STATE.prompt_tokens_total,
                                 "cached_tokens_total": STATE.cached_tokens_total,
                                 "kill_after": STATE.kill_after})
        else:
            self._json(404, {"error": {"message": "unknown route"}})

    def do_POST(self):
        if self.path == "/control/kill_after":
            body = json.loads(self._body() or b"{}")
            with STATE.lock:
                STATE.kill_after = body.get("tokens")
            self._json(200, {"kill_after": STATE.kill_after})
            return
        if self.path == "/control/reset_cache":
            with STATE.lock:
                STATE.cache.clear()
            self._json(200, {"ok": True})
            return
        if self.path != "/v1/chat/completions":
            self._json(404, {"error": {"message": "unknown route"}})
            return
        self._chat()

    # -- the completion itself ----------------------------------------
    def _chat(self):
        req = json.loads(self._body() or b"{}")
        model = req.get("model") or MODEL_ID
        messages = req.get("messages") or []
        prompt = ""
        for m in messages:
            if m.get("role") == "user":
                prompt = m.get("content") or prompt
        if not prompt and req.get("prompt"):
            prompt = req["prompt"]
        tokens_in = tokenize(prompt)
        cached_tokens, hashes = cache_lookup(tokens_in)
        words = generate(prompt, req.get("max_tokens") or 0)
        full_text = " ".join(words)
        usage = {
            "prompt_tokens": len(tokens_in),
            "completion_tokens": len(words),
            "total_tokens": len(tokens_in) + len(words),
            "prompt_tokens_details": {"cached_tokens": cached_tokens},
        }
        with STATE.lock:
            STATE.requests += 1
            STATE.prompt_tokens_total += len(tokens_in)
            STATE.cached_tokens_total += cached_tokens
        cache_insert(hashes)

        # Simulated prefill: uncached tokens cost time, cached ~free.
        uncached = len(tokens_in) - cached_tokens
        time.sleep(PREFILL_MS_PER_TOKEN * uncached / 1000.0)

        if not req.get("stream"):
            self._json(200, {
                "id": "chatcmpl-mock", "object": "chat.completion",
                "created": 0, "model": model,
                "choices": [{"index": 0,
                             "message": {"role": "assistant",
                                         "content": full_text},
                             "finish_reason": "stop"}],
                "usage": usage})
            return

        # Streaming: SSE, connection-close terminated (no chunked
        # encoding in BaseHTTPRequestHandler); the agent reads to
        # [DONE] and treats EOF-before-[DONE] as a dead backend.
        self.close_connection = True
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache")
        self.end_headers()

        def send(obj):
            self.wfile.write(b"data: " + json.dumps(obj).encode() + b"\n\n")
            self.wfile.flush()

        def chunk(delta, finish=None, usage_field=None):
            c = {"id": "chatcmpl-mock", "object": "chat.completion.chunk",
                 "created": 0, "model": model,
                 "choices": [{"index": 0, "delta": delta,
                              "finish_reason": finish}]}
            if usage_field is not None:
                c["usage"] = usage_field
            return c

        with STATE.lock:
            kill_after, STATE.kill_after = STATE.kill_after, None
        send(chunk({"role": "assistant", "content": ""}))
        gap = 1.0 / TOKENS_PER_SEC if TOKENS_PER_SEC > 0 else 0
        for i, w in enumerate(words):
            send(chunk({"content": w if i == 0 else " " + w}))
            if kill_after is not None and i + 1 >= kill_after:
                self.wfile.flush()
                # Die mid-generation, for real: no finish chunk, no
                # [DONE], socket torn down with the process.
                os._exit(70)
            if gap:
                time.sleep(gap)
        include_usage = (req.get("stream_options") or {}).get("include_usage")
        send(chunk({}, finish="stop",
                   usage_field=usage if include_usage else None))
        self.wfile.write(b"data: [DONE]\n\n")
        self.wfile.flush()


def main():
    server = ThreadingHTTPServer(("127.0.0.1", PORT), Handler)
    print(json.dumps({"event": "mock_backend_start", "port": PORT,
                      "model": MODEL_ID}), flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
