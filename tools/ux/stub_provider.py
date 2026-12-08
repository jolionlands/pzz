#!/usr/bin/env python3
"""Stub OpenAI chat-completions (SSE) server for the Pi-vs-pz UX audit.

Both Pi 1.4.0 and pz use it as a custom provider (see tools/ux/setup_profile.py).
The scenario is picked by a keyword in the LAST user message:

  md     streamed markdown answer (headings, bullets, numbered list, bold, italic,
         inline code, fenced code, table, link, a long paragraph that must wrap)
  tool   bash `ls -la`, then read on a file, then a final answer
  think  reasoning deltas (reasoning_content), then text
  long   200 lines
  err    attempt 1: HTTP 500; attempt 2: HTTP 429 + retry-after; attempt 3+: success
  slow   one token every 50 ms for 5 s
  (none) a one-line answer

Deltas are sent in small chunks with delays so streaming is observable.
  --speed F     multiply all delays by F (0 = no delays)
  --first-byte  seconds before the first delta (default 0.30)
Every request is appended to --log (jsonl) with the scenario and step.
POST /__reset clears the err attempt counters.
"""
import argparse
import hashlib
import json
import re
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

LOREM = (
    "This is a deliberately long paragraph that has to wrap across several terminal rows "
    "so that the wrapping logic of the renderer is exercised at both one hundred and twenty "
    "columns and at eighty columns: it keeps going with ordinary prose, a few commas, "
    "a semicolon; some parenthetical remarks (like this one), and a very-long-hyphenated-compound-word-"
    "that-should-not-be-split-in-the-middle-if-it-can-be-avoided, followed by a URL "
    "https://example.com/a/very/long/path/that/keeps/going/and/going/for/a/while?with=query&and=more "
    "and finally a sentence that ends the paragraph."
)

MD_ANSWER = f"""# Streaming demo

Here is a **bold** statement, some *italic* text, a ~~struck~~ word and `inline_code()` in one line.

## Bullets

- first bullet with **bold**
- second bullet with `code`
  - nested bullet one
  - nested bullet two
- third bullet

## Numbered

1. step one
2. step two
3. step three

## Code

```python
def fib(n: int) -> int:
    if n < 2:
        return n
    return fib(n - 1) + fib(n - 2)

print([fib(i) for i in range(10)])
```

## Table

| Name  | Qty | Notes            |
|-------|----:|------------------|
| alpha |   1 | first            |
| beta  |  22 | second, longer   |
| gamma | 333 | third            |

## Link and quote

See [the Zig site](https://ziglang.org) for details.

> A block quote that
> spans two lines.

## Long paragraph

{LOREM}

Done.
"""

THINK_REASONING = (
    "Let me think about this carefully. First I consider the shape of the request, "
    "then I weigh two or three approaches, and finally I pick the simplest one that works. "
    "The tradeoffs are mostly about readability versus speed, and readability wins here."
)
THINK_ANSWER = "After thinking it through, the answer is **42**. Here is the short justification:\n\n- it is the simplest option\n- it is easy to verify\n"

LONG_LINES = [f"Line {i:03d}: the quick brown fox jumps over the lazy dog ({i * 7 % 97})" for i in range(1, 201)]
LONG_ANSWER = "\n".join(LONG_LINES) + "\n"

TOOL_FINAL = "I listed the directory and read the file. Both worked: the directory has a few entries and the file is short.\n"

KEYWORDS = ["md", "tool", "think", "long", "err", "slow", "wide"]


class State:
    def __init__(self, args):
        self.args = args
        self.lock = threading.Lock()
        self.attempts = {}
        self.call_seq = 0


def text_of(content):
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        return "".join(p.get("text", "") for p in content if isinstance(p, dict))
    return ""


def pick_scenario(messages):
    """Return (scenario, user_text, tool_steps_after_user)."""
    last_user = -1
    for i, m in enumerate(messages):
        if m.get("role") == "user":
            last_user = i
    if last_user < 0:
        return "none", "", 0
    text = text_of(messages[last_user].get("content"))
    words = re.findall(r"[a-z]+", text.lower())
    scen = "none"
    for w in words:
        if w in KEYWORDS:
            scen = w
            break
    steps = sum(1 for m in messages[last_user + 1:] if m.get("role") == "tool")
    return scen, text, steps


def chunks_of(s, n):
    """Split s into pieces of roughly n chars, preferring to keep newlines inside a piece."""
    i = 0
    while i < len(s):
        yield s[i:i + n]
        i += n


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "stub/1"

    def log_message(self, fmt, *a):
        pass

    # --- plumbing -------------------------------------------------------
    def _json(self, code, obj, extra=None):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def _chunk(self, data: bytes):
        self.wfile.write(b"%x\r\n" % len(data) + data + b"\r\n")
        self.wfile.flush()

    def _sse(self, obj):
        self._chunk(b"data: " + (obj if isinstance(obj, str) else json.dumps(obj)).encode() + b"\n\n")

    def _begin_sse(self):
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Transfer-Encoding", "chunked")
        self.end_headers()
        self.wfile.flush()

    def _end_sse(self):
        self._sse("[DONE]")
        self.wfile.write(b"0\r\n\r\n")
        self.wfile.flush()

    # --- routes ---------------------------------------------------------
    def do_GET(self):
        if self.path.rstrip("/").endswith("/models"):
            return self._json(200, {"object": "list", "data": [{"id": "stub-1", "object": "model"}]})
        return self._json(200, {"ok": True})

    def do_POST(self):
        st: State = self.server.st
        n = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(n) if n else b""
        if self.path.startswith("/__reset"):
            with st.lock:
                st.attempts.clear()
            return self._json(200, {"reset": True})
        try:
            req = json.loads(raw or b"{}")
        except Exception:
            return self._json(400, {"error": {"message": "bad json"}})
        messages = req.get("messages") or []
        scen, user_text, steps = pick_scenario(messages)
        with st.lock:
            st.call_seq += 1
            seq = st.call_seq
            key = hashlib.sha1((user_text + "|" + str(len(messages))).encode()).hexdigest()
            attempt = st.attempts.get(key, 0) + 1
            st.attempts[key] = attempt
        if st.args.log:
            with st.lock, open(st.args.log, "a") as f:
                f.write(json.dumps({"t": time.time(), "seq": seq, "scenario": scen, "step": steps,
                                    "attempt": attempt, "nmsg": len(messages), "model": req.get("model"),
                                    "stream": req.get("stream"), "user": user_text[:80]}) + "\n")
        sp = st.args.speed

        def sleep(s):
            if sp > 0 and s > 0:
                time.sleep(s * sp)

        try:
            if scen == "err" and attempt == 1:
                return self._json(500, {"error": {"message": "stub: internal server error (attempt 1)", "type": "server_error"}})
            if scen == "err" and attempt == 2:
                return self._json(429, {"error": {"message": "stub: rate limited, retry after 2s", "type": "rate_limit"}},
                                  {"Retry-After": "2"})
            self._begin_sse()
            cid = f"chatcmpl-stub{seq}"
            base = {"id": cid, "object": "chat.completion.chunk", "created": int(time.time()), "model": req.get("model", "stub-1")}

            def delta(d, finish=None):
                self._sse({**base, "choices": [{"index": 0, "delta": d, "finish_reason": finish}]})

            delta({"role": "assistant", "content": ""})
            sleep(st.args.first_byte)
            out_tokens = 0
            if scen == "tool":
                if steps == 0:
                    self._tool_call(delta, "call_ls", "bash", {"command": "ls -la"}, sleep)
                    finish = "tool_calls"
                elif steps == 1:
                    self._tool_call(delta, "call_read", "read", {"path": "notes.txt"}, sleep)
                    finish = "tool_calls"
                else:
                    out_tokens = self._text(delta, TOOL_FINAL, 6, 0.03, sleep)
                    finish = "stop"
            elif scen == "think":
                self._text(delta, THINK_REASONING, 8, 0.03, sleep, field="reasoning_content")
                sleep(0.3)
                out_tokens = self._text(delta, THINK_ANSWER, 6, 0.03, sleep)
                finish = "stop"
            elif scen == "md":
                out_tokens = self._text(delta, MD_ANSWER, 7, 0.025, sleep)
                finish = "stop"
            elif scen == "long":
                out_tokens = 0
                for line in LONG_LINES:
                    delta({"content": line + "\n"})
                    out_tokens += 12
                    sleep(0.01)
                finish = "stop"
            elif scen == "wide":
                txt = "".join("x" * (w - 1) + "世\n" for w in (59, 79, 119)) + "emoji 😀👍🏽 cjk 你好世界 end\n"
                out_tokens = self._text(delta, txt, 20, 0.01, sleep)
                finish = "stop"
            elif scen == "slow":
                # one token every 50 ms for 5 s = 100 tokens
                for i in range(100):
                    delta({"content": f"tok{i:03d} " + ("\n" if i % 10 == 9 else "")})
                    out_tokens += 1
                    sleep(0.05)
                finish = "stop"
            elif scen == "err":
                out_tokens = self._text(delta, "Recovered after the transient errors: this is the successful answer.\n", 6, 0.03, sleep)
                finish = "stop"
            else:
                out_tokens = self._text(delta, "Stub reply: ok.\n", 6, 0.02, sleep)
                finish = "stop"
            delta({}, finish)
            if (req.get("stream_options") or {}).get("include_usage", True):
                self._sse({**base, "choices": [], "usage": {"prompt_tokens": 100 + 40 * len(messages),
                                                          "completion_tokens": max(out_tokens, 8),
                                                          "total_tokens": 100 + 40 * len(messages) + max(out_tokens, 8)}})
            self._end_sse()
        except (BrokenPipeError, ConnectionResetError):
            pass  # the client aborted (Esc / Ctrl+C): expected

    def _text(self, delta, text, size, per, sleep, field="content"):
        n = 0
        for piece in chunks_of(text, size):
            delta({field: piece})
            n += 1
            sleep(per)
        return n

    def _tool_call(self, delta, cid, name, args, sleep):
        js = json.dumps(args)
        delta({"tool_calls": [{"index": 0, "id": cid, "type": "function", "function": {"name": name, "arguments": ""}}]})
        for piece in chunks_of(js, 6):
            delta({"tool_calls": [{"index": 0, "function": {"arguments": piece}}]})
            sleep(0.03)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--port", type=int, default=18080)
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--speed", type=float, default=1.0)
    ap.add_argument("--first-byte", type=float, default=0.30)
    ap.add_argument("--log", default="")
    args = ap.parse_args()
    srv = ThreadingHTTPServer((args.host, args.port), Handler)
    srv.daemon_threads = True
    srv.st = State(args)
    print(f"stub provider on http://{args.host}:{args.port}/v1", file=sys.stderr, flush=True)
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
