"""Exercise live shortcut rebinding, persistence and cancellation through Windows ConPTY."""
import importlib.util
import io
import json
import os
import sys
import tempfile
import threading
from http.server import ThreadingHTTPServer
from pathlib import Path


def fixture(name):
    path = Path(__file__).with_name(name + ".py")
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


sys.dont_write_bytecode = True
term = fixture("live-center-conpty")
cancel = fixture("turn-cancel-conpty")


class Handler(cancel.Handler):
    def do_POST(self):
        data = self.rfile.read(int(self.headers["Content-Length"]))
        self.server.request_model = json.loads(data)["model"]
        self.rfile = io.BytesIO(data)
        super().do_POST()


def expect(pty, text):
    term.wait_for(pty, lambda screen: text in screen.text(), text)


def escape(pty):
    pty.send(b"\x1b")
    pty.settle(.18)


def stop_and_continue(pty, server):
    assert server.first.wait(6), "fixture did not receive turn"
    assert server.request_model == "stub", f"unexpected model {server.request_model}"
    escape(pty)
    assert not server.disconnected.wait(.3), "old cancellation binding still active"
    pty.send(b"\x1b[17~")
    assert server.disconnected.wait(4), "F6 did not cancel the stalled request"
    pty.send(b"fresh turn\r")
    expect(pty, "SECOND_REPLY")


def exercise(exe):
    # Both rebound actions must fit in the visible part of the /hotkeys table.
    term.conpty.ROWS = 64
    with tempfile.TemporaryDirectory(prefix="pz-keys-") as directory, ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        server.phase = "head"
        server.first = threading.Event()
        server.disconnected = threading.Event()
        server.release = threading.Event()
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        root = Path(directory)
        profile = root / "profile"
        profile.mkdir()
        config = profile / "pz-keybindings.json"
        provider = {"baseUrl": f"http://127.0.0.1:{server.server_port}/v1", "api": "openai-completions",
                    "apiKey": "fixture", "models": [{"id": name, "name": name, "contextWindow": 32000, "maxTokens": 1024}
                                                      for name in ("stub", "alternate")]}
        (profile / "models.json").write_text(json.dumps({"providers": {"fixture": provider}}))
        env = {k: v for k, v in os.environ.items() if k.upper() in {
            "PATH", "PATHEXT", "WINDIR", "SYSTEMROOT", "SYSTEMDRIVE", "TEMP", "TMP", "COMSPEC"}}
        env.update(HOME=directory, USERPROFILE=directory, APPDATA=directory, LOCALAPPDATA=directory,
                   PI_CODING_AGENT_DIR=str(profile), PI_SKIP_VERSION_CHECK="1", PZ_SKIP_VERSION_CHECK="1",
                   TERM="xterm-256color", NO_PROXY="localhost,127.0.0.1")
        args = ["--pi-profile", str(profile), "--no-session", "--no-mcp", "--no-context-files", "--no-skills",
                "--models", "fixture/stub,fixture/alternate", "--model", "fixture/stub"]
        try:
            with term.terminal(exe, args, directory, env) as pty:
                pty.send(b"\x10")
                expect(pty, "Switched to alternate")
                pty.send(b"\x10")
                expect(pty, "Switched to stub")
                pty.send(b"/keys\r")
                expect(pty, "Keyboard shortcuts")
                pty.send(b"\r")
                expect(pty, "Press F5-F8")
                pty.send(b"\x10")  # Reserved Ctrl+P must not change the model behind capture.
                pty.send(b"\x1b[15~")
                expect(pty, "Saved")
                assert json.loads(config.read_text())["command_center"] == "f5"
                pty.send(b"\x1b[B\r")
                expect(pty, "Press F5-F8")
                pty.send(b"\x1b[15~")
                expect(pty, "Already assigned")
                pty.send(b"\x1b[17~")
                expect(pty, "Saved")
                escape(pty)
                pty.send(b"\x1b[D")
                pty.settle(.25)
                assert "Agent command center" not in pty.screen.text(), "old center binding still active"
                pty.send(b"\x1b[15~")
                expect(pty, "Agent command center")
                escape(pty)
                pty.send(b"first turn\r")
                stop_and_continue(pty, server)
            server.first.clear()
            server.disconnected.clear()
            with term.terminal(exe, args + ["command-line initial turn"], directory, env) as pty:
                stop_and_continue(pty, server)
                pty.send(b"/hotkeys\r")
                for key, action in (("F5", "Open command center"), ("F6", "Stop running turn")):
                    term.wait_for(pty, lambda screen: any(key in row and action in row for row in screen.lines()),
                                  f"/hotkeys did not show {key} for {action}")
                pty.send(b"\x1b[15~")
                expect(pty, "Agent command center")
                escape(pty)
                pty.send(b"/settings keys\r")
                if not pty.probe(lambda s: "Keyboard shortcuts" in s.text(), .5):
                    pty.send(b"\r")
                expect(pty, "Keyboard shortcuts")
                pty.send(b"r")
                expect(pty, "Saved")
                pty.send(b"\x1b[Br")
                term.wait_for(pty, lambda _: json.loads(config.read_text()) == {
                    "command_center": "left", "stop_turn": "escape"}, "reset did not persist")
            print("PASS shortcut capture, active hotkey labels, typed and initial prompt cancellation, follow-up and restart")
        finally:
            server.release.set()
            server.shutdown()
            thread.join()


if __name__ == "__main__":
    exercise(str(Path(sys.argv[1]).resolve()))
