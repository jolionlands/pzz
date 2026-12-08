#!/usr/bin/env python3
"""Tiny OpenAI chat-completions SSE stub for the pz/pi CLI audit.

The stub speaks just enough of the OpenAI "chat completions" streaming API for
`pi` and `pz` to run a turn against it:

  POST /v1/chat/completions   -> SSE stream of chat.completion.chunk records
  GET  /v1/models             -> a small model catalog

The model id selects the behaviour, so one server can serve every audit case:

  stub-chat        a normal SSE answer
  stub-401        HTTP 401 with an OpenAI-shaped error body
  stub-429        HTTP 429 with an OpenAI-shaped error body
  stub-500        HTTP 500 with an OpenAI-shaped error body
  stub-slow       a normal answer, but the first chunk is delayed (Ctrl-C case)

Usage:
  python3 cli_stub.py --port 8731 [--log requests.log] [--delay 30]

The server prints the port it bound to on stdout as "PORT <n>" so a wrapper
script can pick it up.
"""

import argparse
import json
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

LOG_PATH = None
DELAY = 0.0

ANSWER = "Hello from the stub."


def log(message):
    if not LOG_PATH:
        return
    with open(LOG_PATH, "a", encoding="utf-8") as handle:
        handle.write(message + "\n")


def error_body(code, message):
    return json.dumps({"error": {"message": message, "type": "stub_error", "code": code}}).encode()


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):  # keep the stub quiet
        pass

    def _send(self, code, body, content_type="application/json"):
        self.send_response(code)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path.rstrip("/").endswith("/models"):
            body = json.dumps(
                {
                    "object": "list",
                    "data": [
                        {"id": "stub-chat", "object": "model", "owned_by": "stub"},
                        {"id": "stub-401", "object": "model", "owned_by": "stub"},
                        {"id": "stub-429", "object": "model", "owned_by": "stub"},
                        {"id": "stub-500", "object": "model", "owned_by": "stub"},
                    ],
                }
            ).encode()
            self._send(200, body)
            return
        self._send(404, error_body("not_found", "no such path: %s" % self.path))

    def do_POST(self):
        length = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(length) if length else b""
        try:
            payload = json.loads(raw.decode("utf-8")) if raw else {}
        except ValueError:
            payload = {}
        model = payload.get("model") or ""
        log("POST %s model=%s auth=%s" % (self.path, model, self.headers.get("Authorization")))

        if not self.path.rstrip("/").endswith("/chat/completions"):
            self._send(404, error_body("not_found", "no such path: %s" % self.path))
            return

        for code, text in (("401", "invalid api key"), ("429", "rate limit exceeded"), ("500", "internal server error")):
            if code in model:
                status = int(code)
                self._send(status, error_body(code, text))
                return

        stream = payload.get("stream", True)
        if not stream:
            body = json.dumps(
                {
                    "id": "chatcmpl-stub",
                    "object": "chat.completion",
                    "created": 0,
                    "model": model,
                    "choices": [
                        {"index": 0, "message": {"role": "assistant", "content": ANSWER}, "finish_reason": "stop"}
                    ],
                    "usage": {"prompt_tokens": 1, "completion_tokens": 1, "total_tokens": 2},
                }
            ).encode()
            self._send(200, body)
            return

        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Connection", "keep-alive")
        self.send_header("Transfer-Encoding", "chunked")
        self.end_headers()

        def chunk(payload_bytes):
            self.wfile.write(b"%x\r\n" % len(payload_bytes))
            self.wfile.write(payload_bytes)
            self.wfile.write(b"\r\n")
            self.wfile.flush()

        def event(obj):
            chunk(b"data: " + json.dumps(obj).encode() + b"\n\n")

        if "slow" in model:
            time.sleep(DELAY)

        base = {
            "id": "chatcmpl-stub",
            "object": "chat.completion.chunk",
            "created": 0,
            "model": model,
        }
        first = dict(base)
        first["choices"] = [{"index": 0, "delta": {"role": "assistant"}, "finish_reason": None}]
        event(first)
        for word in ANSWER.split(" "):
            piece = dict(base)
            piece["choices"] = [{"index": 0, "delta": {"content": word + " "}, "finish_reason": None}]
            event(piece)
        last = dict(base)
        last["choices"] = [{"index": 0, "delta": {}, "finish_reason": "stop"}]
        last["usage"] = {"prompt_tokens": 1, "completion_tokens": 1, "total_tokens": 2}
        event(last)
        chunk(b"data: [DONE]\n\n")
        chunk(b"")


def main():
    global LOG_PATH, DELAY
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, default=0)
    parser.add_argument("--log", default=None)
    parser.add_argument("--delay", type=float, default=30.0)
    args = parser.parse_args()
    LOG_PATH = args.log
    DELAY = args.delay

    server = ThreadingHTTPServer(("127.0.0.1", args.port), Handler)
    server.daemon_threads = True
    print("PORT %d" % server.server_address[1], flush=True)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        while True:
            time.sleep(3600)
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
