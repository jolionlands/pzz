"""Resize two real PZ layouts with a live draft, a dashboard and a waiting question.

Run on Windows with python tools/wf/resize-conpty.py path/to/pz.exe.
"""

import importlib.util
import json
import os
import sys
import tempfile
import threading
from http.server import ThreadingHTTPServer
from pathlib import Path
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("live", Path(__file__).with_name("live-center-conpty.py"))
live = importlib.util.module_from_spec(spec)
spec.loader.exec_module(live)


def setup(root, port):
    profile = Path(root, "profile")
    profile.mkdir()
    provider = {
        "baseUrl": f"http://127.0.0.1:{port}/v1", "api": "openai-completions", "apiKey": "fixture",
        "models": [{"id": "stub", "name": "stub", "contextWindow": 32000, "maxTokens": 1024}],
    }
    (profile / "models.json").write_text(json.dumps({"providers": {"fixture": provider}}))
    inherit = {"PATH", "PATHEXT", "SYSTEMROOT", "SYSTEMDRIVE", "WINDIR", "TEMP", "TMP", "COMSPEC"}
    env = {key: value for key, value in os.environ.items() if key.upper() in inherit}
    env.update(HOME=root, USERPROFILE=root, PI_CODING_AGENT_DIR=str(profile), TERM="xterm-256color",
               PI_SKIP_VERSION_CHECK="1", PZ_SKIP_VERSION_CHECK="1", NO_PROXY="localhost,127.0.0.1")
    args = ["--pi-profile", str(profile), "--no-session", "--no-mcp", "--no-skills", "--no-context-files",
            "--model", "fixture/stub", "--tools", "ask"]
    return args, env


def check(p, predicate, label):
    live.wait_for(p, predicate, label, 3)

def full_rule(screen):
    return any(len(row) == screen.cols and row.count("\u2500") >= screen.cols - 4 for row in screen.lines())

def exercise(exe, mode, root, args, env):
    with live.terminal(exe, args + ["--tui-mode", mode], root, env) as p:
        p.send(b"draft-keep")
        check(p, lambda s: "draft-keep" in s.text(), "Draft missing")
        p.pump()
        before_resize = len(p.log)
        p.resize(101, 29)
        check(p, lambda s: full_rule(s) and "draft-keep" in s.text(), "Draft did not expand")
        if mode == "regular":
            assert b"\x1b[3J" not in p.log[before_resize:], "Short session resize erased shell scrollback"
        p.resize(47, 16)
        p.send(b"\x1b[D!")
        check(p, lambda s: "draft-kee!p" in s.text(), "Cursor moved within the draft during resize")
        p.send(b"\x03")  # clear the draft
        p.send(b"\x1b[D")
        check(p, lambda s: "Agent command center" in s.text(), "Dashboard did not open")
        p.send(b"/missing-demo-query")
        check(p, lambda s: "missing-demo-query" in s.text(), "Dashboard search missing")
        p.resize(120, 32)
        check(p, lambda s: "Group: Project" in s.text() and "missing-demo-query" in s.text(),
              "Dashboard did not restore wide layout and its query")
        p.send(b"\x1b")
        p.settle(.15)
        p.send(b"\x1b")
        check(p, lambda s: "Agent command center" not in s.text(), "Dashboard did not close")

        p.send(b"choose a color\r")
        check(p, lambda s: "Submit answers" in s.text(), "Question editor did not open")
        p.resize(45, 18)
        check(p, lambda s: "Pick a color" in s.text() and "Submit answers" in s.text() and full_rule(s),
              "Question editor did not shrink while waiting")
        p.resize(115, 28)
        check(p, lambda s: "Pick a color" in s.text() and "Submit answers" in s.text() and full_rule(s),
              "Question editor did not expand while waiting")
        p.send(b"\x1b[B\r\x1b[B\r")
        check(p, lambda s: "ANSWER_RECEIVED" in s.text(), "Answer did not reach provider after resize")
        print("PASS", mode, "resize, draft and cursor, dashboard search, waiting question and submission")

def run(exe):
    live.conpty.COLS, live.conpty.ROWS = 62, 20
    with tempfile.TemporaryDirectory(prefix="pz-resize-") as root, \
         ThreadingHTTPServer(("127.0.0.1", 0), live.Handler) as server:
        server.turn_started = threading.Event()
        server.allow_question = threading.Event()
        server.allow_question.set()
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            args, env = setup(root, server.server_port)
            for mode in ("fullscreen", "regular"):
                exercise(exe, mode, root, args, env)
        finally:
            server.shutdown()
            thread.join()

if __name__ == "__main__":
    run(str(Path(sys.argv[1]).resolve()))
