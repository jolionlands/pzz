"""Check that a refused model connection can be cancelled during its retry countdown."""
import importlib.util
import json
import os
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

spec = importlib.util.spec_from_file_location("term", Path(__file__).with_name("live-center-conpty.py"))
term = importlib.util.module_from_spec(spec)
spec.loader.exec_module(term)


class Reply(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        self.server.prompts.append(json.dumps(body["messages"][-1]))
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        chunk = {"id": "test", "choices": [{"index": 0, "delta": {"content": "RECOVERED"}, "finish_reason": "stop"}]}
        self.wfile.write(b"data: " + json.dumps(chunk).encode() + b"\n\ndata: [DONE]\n\n")


def check(exe, remap):
    with tempfile.TemporaryDirectory() as tmp, ThreadingHTTPServer(("127.0.0.1", 0), Reply, bind_and_activate=False) as server:
        server.server_bind()  # Reserve the address without accepting connections.
        server.prompts = []
        provider = {"baseUrl": f"http://127.0.0.1:{server.server_port}/v1", "api": "openai-completions",
                    "apiKey": "fixture", "models": [{"id": "stub", "name": "stub", "contextWindow": 32000, "maxTokens": 1024}]}
        profile = Path(tmp, "profile")
        profile.mkdir()
        (profile / "models.json").write_text(json.dumps({"providers": {"fixture": provider}}))
        (profile / "settings.json").write_text(json.dumps({"retry": {"enabled": True, "maxRetries": 3, "baseDelayMs": 30000}}))
        if remap:
            (profile / "pz-keybindings.json").write_text(json.dumps({"stop_turn": "f6", "command_center": "left"}))
        env = {k: v for k, v in os.environ.items() if not k.startswith(("PI_", "PZ_", "HUB_"))}
        env.update(USERPROFILE=tmp, HOME=tmp, PI_CODING_AGENT_DIR=str(profile), TERM="xterm-256color",
                   NO_PROXY="127.0.0.1", PI_SKIP_VERSION_CHECK="1", PZ_SKIP_VERSION_CHECK="1")
        args = ["--pi-profile", str(profile), "--no-session", "--no-mcp", "--no-skills", "--no-context-files", "--model", "fixture/stub"]
        with term.terminal(exe, args, tmp, env) as pty:
            pty.send(b"first turn\r")
            label = "F6" if remap else "escape"
            assert pty.probe(lambda s: "Retrying (1/3)" in s.text(), 12), "missing countdown"
            assert label + " to cancel" in pty.screen.text(), "countdown advertised the wrong key"
            pty.send(b"\x1b[17~" if remap else b"\x1b")
            assert pty.probe(lambda s: "Retrying (1/3)" not in s.text(), 3), "countdown did not stop"
            server.server_activate()
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            try:
                pty.send(b"fresh turn\r")
                assert pty.probe(lambda s: "RECOVERED" in s.text(), 5), "composer did not recover"
                assert len(server.prompts) == 1 and "fresh turn" in server.prompts[0]
            finally:
                server.shutdown()
                thread.join()
        print("PASS refused connection, countdown label and cancellation with", label)


if __name__ == "__main__":
    for remapped in (False, True):
        check(str(Path(sys.argv[1]).resolve()), remapped)
