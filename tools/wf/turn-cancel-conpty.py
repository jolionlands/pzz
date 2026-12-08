"""Windows regression for Escape during the HTTP response head and the SSE body.

Run with python tools/wf/turn-cancel-conpty.py path/to/pz.exe.
"""
import importlib.util
import json
import os
from pathlib import Path
import select
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

spec = importlib.util.spec_from_file_location("conpty", Path(__file__).with_name("w1-ctrlp-conpty.py"))
conpty = importlib.util.module_from_spec(spec)
spec.loader.exec_module(conpty)


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def headers_for_stream(self, status=200):
        self.send_response(status)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Connection", "close")
        self.end_headers()

    def chunk(self, text, finish=None):
        choice = {"index": 0, "delta": {"role": "assistant", "content": text}, "finish_reason": finish}
        data = {"id": "fixture", "model": "stub", "object": "chat.completion.chunk", "choices": [choice]}
        self.wfile.write(b"data: " + json.dumps(data).encode() + b"\n\n")
        self.wfile.flush()

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        latest = next(message for message in reversed(body["messages"]) if message["role"] == "user")
        content = latest["content"]
        if isinstance(content, list):
            content = "".join(block.get("text", "") for block in content)
        if self.server.first.is_set():
            self.headers_for_stream()
            self.chunk("SECOND_REPLY" if content == "fresh turn" else "WRONG_REQUEST")
            self.chunk("", "stop")
            self.wfile.write(b"data: [DONE]\n\n")
            return
        if self.server.phase == "body":
            self.headers_for_stream()
            self.chunk("FIRST_TOKEN")
        elif self.server.phase == "error-body":
            self.headers_for_stream(403)
            self.wfile.write(b"partial error body")
            self.wfile.flush()
        self.server.first.set()
        if select.select([self.connection], [], [], 9)[0]:
            try:
                if self.connection.recv(1):
                    return
            except ConnectionResetError:
                pass
            self.server.disconnected.set()
            self.server.release.wait(12)


def exercise(exe, phase):
    with tempfile.TemporaryDirectory(prefix="pz-esc-") as root, ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        server.phase = phase
        server.first = threading.Event()
        server.disconnected = threading.Event()
        server.release = threading.Event()
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        profile = Path(root, "profile")
        profile.mkdir()
        provider = {
            "baseUrl": f"http://127.0.0.1:{server.server_port}/v1",
            "api": "openai-completions", "apiKey": "fixture",
            "models": [{"id": "stub", "name": "stub", "contextWindow": 128000, "maxTokens": 2048}],
        }
        (profile / "models.json").write_text(json.dumps({"providers": {"fixture": provider}}))
        env = {k: v for k, v in os.environ.items() if not k.startswith(("PI_", "PZ_", "HUB_"))}
        env.update(HOME=root, USERPROFILE=root, TERM="xterm-256color", NO_PROXY="127.0.0.1",
                   PI_CODING_AGENT_DIR=str(profile), PI_SKIP_VERSION_CHECK="1", PI_TELEMETRY="0")
        args = ["--pi-profile", str(profile), "--no-mcp", "--no-skills", "--no-context-files", "--model", "fixture/stub"]
        pty = conpty.Pty(exe, args, root, env)
        try:
            assert pty.probe(lambda screen: "stub" in screen.text(), 10), "editor did not appear"
            pty.send(b"first turn\r")
            assert server.first.wait(5), "provider did not receive the prompt"
            if phase == "body":
                assert pty.probe(lambda screen: "FIRST_TOKEN" in screen.text(), 4), "SSE token did not render"
            pty.send(b"\x1b")
            assert server.disconnected.wait(3), f"Escape left the {phase} connection open"
            pty.send(b"fresh turn\r")
            assert pty.probe(lambda screen: "SECOND_REPLY" in screen.text(), 4), "fresh turn did not complete"
            print(f"PASS: Escape released stalled {phase} and the next turn completed")
        finally:
            server.release.set()
            pty.send(b"/quit\r")
            pty.settle(.2)
            pty.close()
            conpty.CloseHandle(pty.proc)
            server.shutdown()
            thread.join()


if __name__ == "__main__":
    for phase in ("head", "body", "error-body"):
        exercise(str(Path(sys.argv[1]).resolve()), phase)
