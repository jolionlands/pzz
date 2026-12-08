"""Exercise the MCP picker, failed-server retry and profile changes through Windows ConPTY."""
import importlib.util
import json
import os
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("live_center", Path(__file__).with_name("live-center-conpty.py"))
fixture = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fixture)


class Server(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_GET(self):
        if not self.path.startswith("/.well-known/"):
            return self.send_error(404)
        # Stall discovery before a browser launches and observe the child socket
        # closing when the TUI exits with sign-in still pending.
        self.server.discovering.set()
        self.connection.settimeout(12)
        try:
            if not self.connection.recv(1):
                self.server.auth_closed.set()
        except ConnectionResetError:
            self.server.auth_closed.set()

    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if self.path != "/mcp":
            self.server.model_requests.append(request)
            first = len(self.server.model_requests) == 1
            if first:
                self.server.first_started.set()
                self.server.release_first.wait(12)
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.end_headers()
            data = {"choices": [{"index": 0, "delta": {"role": "assistant", "content": "first-received" if first else "followup-received"}, "finish_reason": "stop"}]}
            self.wfile.write(b"data: " + json.dumps(data).encode() + b"\n\ndata: [DONE]\n\n")
            return
        if not self.server.accept.is_set():
            self.send_error(503)
            return
        if request.get("method") == "initialize":
            self.server.finish_retry.wait(10)
        if "id" not in request:
            self.send_response(202)
            self.end_headers()
            return
        result = {}
        if request["method"] == "initialize":
            result = {"protocolVersion": request["params"]["protocolVersion"],
                      "capabilities": {"tools": {}}, "serverInfo": {"name": "local", "version": "1"}}
        if request["method"] == "tools/list":
            result = {"tools": [{"name": "fixture_echo", "description": "Echo",
                                 "inputSchema": {"type": "object", "properties": {}}}]}
        body = json.dumps({"jsonrpc": "2.0", "id": request["id"], "result": result}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def expect(pty, label):
    fixture.wait_for(pty, lambda screen: label in screen.text(), label)


def command(pty, text):
    pty.send(text.encode() + b"\r")


def exercise(exe, layout):
    with tempfile.TemporaryDirectory(prefix="pz-mcp-") as directory, ThreadingHTTPServer(("127.0.0.1", 0), Server) as server:
        server.accept = threading.Event()
        server.finish_retry = threading.Event()
        server.discovering = threading.Event()
        server.auth_closed = threading.Event()
        server.model_requests = []
        server.first_started = threading.Event()
        server.release_first = threading.Event()
        threading.Thread(target=server.serve_forever, daemon=True).start()
        root = Path(directory)
        profile = root / "profile"
        profile.mkdir()
        url = f"http://127.0.0.1:{server.server_port}"
        models = {"providers": {"fixture": {"baseUrl": url + "/v1", "api": "openai-completions", "apiKey": "fixture",
                   "models": [{"id": "stub", "name": "stub", "contextWindow": 32000, "maxTokens": 1024}]}}}
        (profile / "models.json").write_text(json.dumps(models))
        config = profile / "mcp.json"
        config.write_text(json.dumps({"mcpServers": {"local": {"url": url + "/mcp"}}}))
        env = {k: v for k, v in os.environ.items() if k.upper() in {
            "PATH", "PATHEXT", "WINDIR", "SYSTEMROOT", "SYSTEMDRIVE", "TEMP", "TMP", "COMSPEC"}}
        env.update(HOME=directory, USERPROFILE=directory, APPDATA=directory, LOCALAPPDATA=directory,
                   PI_CODING_AGENT_DIR=str(profile), PI_SKIP_VERSION_CHECK="1", PZ_SKIP_VERSION_CHECK="1",
                   TERM="xterm-256color", NO_PROXY="localhost,127.0.0.1")
        args = ["--tui-mode", layout, "--pi-profile", str(profile), "--no-context-files", "--no-skills", "--model", "fixture/stub"]
        try:
            with fixture.terminal(exe, args, directory, env) as pty:
                command(pty, "/mcp")
                expect(pty, "MCP servers")
                expect(pty, "failed")
                pty.send(b"\r")
                expect(pty, "Reconnect failed server")
                for close in (b"\x1b", b"\x1b[27u", b"\x1b[27;1:1u", b"q"):
                    pty.send(close)
                    fixture.wait_for(pty, lambda screen: "Manage local" not in screen.text() and "Add server" not in screen.text(),
                                     "One key from the management submenu should restore the composer")
                    command(pty, "/mcp")
                    expect(pty, "Add server")
                    pty.send(b"\r")
                    expect(pty, "Manage local")
                pty.send(b"\x1b[D")
                expect(pty, "Add server")
                pty.send(b"\x1b")
                pty.settle(.25)
                command(pty, "status-check")
                fixture.wait_for(pty, lambda _: server.first_started.is_set(), "first model request")
                command(pty, "/mcp local")
                expect(pty, "MCP tools")
                pty.send(b"\x1b[200~mcp-modal-paste\x1b[201~\x1b")
                fixture.wait_for(pty, lambda s: "MCP tools" not in s.text(), "Esc closed tools during turn")
                assert "mcp-modal-paste" not in pty.screen.text(), "MCP detail paste leaked to the composer"
                server.release_first.set()
                expect(pty, "first-received")
                pty.settle(.5)
                assert "1 failed: local" not in pty.screen.text(), "Failed MCP status was copied or revived after submission"
                command(pty, "/mcp")
                expect(pty, "Add server")
                pty.send(b"\r")
                expect(pty, "Reconnect failed server")
                # A preauthorized synthetic profile exercises the sign-in child and its
                # completion notification without opening a browser or using real credentials.
                auth_file = profile / "mcp-auth.json"
                auth_file.write_text(json.dumps({"mcp__local|" + url + "/mcp": {"tokens": {"access_token": "local-fixture"}}}))
                pty.send(b"\x1b[B\x1b[B\r")
                expect(pty, "MCP sign-in complete")
                command(pty, "/mcp")
                expect(pty, "MCP servers")
                pty.send(b"\r")
                expect(pty, "Reconnect failed server")
                server.accept.set()
                pty.send(b"\x1b[B\r")
                expect(pty, "econnect")
                command(pty, "/mcp")
                expect(pty, "Add server")
                server.finish_retry.set()
                expect(pty, "connected (1 tool)")
                pty.send(b"\x1b")
                fixture.wait_for(pty, lambda s: "─MCP servers─" not in s.text() and "─Manage local─" not in s.text(),
                                 "Standalone Escape did not dismiss the server list")
                command(pty, "/mcp local")
                expect(pty, "fixture_echo")
                pty.send(b"\x1b")
                fixture.wait_for(pty, lambda s: "fixture_echo" not in s.text(), "Esc left server tools in the transcript")
                command(pty, "/mcp")
                expect(pty, "Add server")
                pty.send(b"\r\r")
                expect(pty, "fixture_echo")
                pty.send(b"\x1b[D")
                expect(pty, "Manage local")
                pty.send(b"\r")
                expect(pty, "fixture_echo")
                pty.send(b"\x1b")
                fixture.wait_for(pty, lambda s: "fixture_echo" not in s.text() and "Manage local" not in s.text(), "Esc left selected tools on screen")
                command(pty, "/mcp")
                expect(pty, "Add server")
                pty.send(b"\x1b[B\r")
                expect(pty, "/mcp add ")
                command(pty, "second --url " + url + "/mcp --header X-Test=private-marker")
                expect(pty, "configuration saved")
                assert "second" in config.read_text()
                pty.send(b"\x1b[A")
                pty.settle(.15)
                assert "private-marker" not in pty.screen.text(), "management command entered prompt history"
                pty.send(b"\x03")
                command(pty, "/mcp remove second")
                fixture.wait_for(pty, lambda _: "second" not in config.read_text(), "remove persisted")
                command(pty, "/mcp")
                expect(pty, "Add server")
                pty.send(b"\r\x1b[B\x1b[B\x1b[B\r")
                expect(pty, "Remove profile configuration for local")
                pty.send(b"\r")
                expect(pty, "Manage local")
                assert "local" in config.read_text(), "default confirmation removed server"
                pty.send(b"\x1b[D")
                expect(pty, "MCP servers")
                # Navigate once, then send a complete Windows Escape immediately followed
                # by typing in the composer. Send the Win32 input reports and
                # the text in one write so they can occupy the same console read.
                native_escape = b"\x1b[27;1;27;1;0;1_\x1b[27;1;27;0;0;1_"
                pty.send(b"\x1b[B" + native_escape + b"followup-message\r")
                expect(pty, "followup-received")
                # Model text can arrive before the turn releases its connection controls.
                pty.send(b"\x1b[D")
                fixture.counts(pty, ready=1, working=0, needs=0)
                # After the first Win32 key report, ConPTY no longer forwards a
                # lone ESC byte. Continue using complete Windows Escape reports.
                pty.send(native_escape)
                fixture.wait_for(pty, lambda s: "Needs you 0" not in s.text(), "closed the session dashboard")
                assert len(server.model_requests) == 2
                user = [m for m in server.model_requests[-1]["messages"] if m["role"] == "user"]
                assert "followup-message" in json.dumps(user) and "/mcp" not in json.dumps(user)
                for transcript in root.rglob("*.jsonl"):
                    assert "private-marker" not in transcript.read_text(encoding="utf8")
                auth_file.unlink()
                command(pty, "/mcp login local")
                fixture.wait_for(pty, lambda _: server.discovering.is_set(), "sign-in discovery did not start")
                command(pty, "/mcp")
                expect(pty, "Add server")
                pty.send(native_escape)
                fixture.wait_for(pty, lambda s: "Add server" not in s.text(), "closed MCP during sign-in")
                command(pty, "/quit")
                assert pty.exited(5), "quit blocked on the pending sign-in"
                assert server.auth_closed.wait(3), "sign-in helper connection outlived PZ"
            print(f"PASS {layout} MCP picker, live-turn Esc, status retirement, reconnect, sign-in and clean model history")
        finally:
            server.release_first.set()
            server.shutdown()


if __name__ == "__main__":
    for layout in sys.argv[2:] or ("regular", "fullscreen"):
        exercise(str(Path(sys.argv[1]).resolve()), layout)
