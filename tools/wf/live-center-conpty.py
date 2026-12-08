"""Two real Windows PZ TUIs, a localhost model, and an isolated session store.

Run with python tools/wf/live-center-conpty.py path/to/pz.exe.
"""

import importlib.util
import ctypes
from ctypes import wintypes
import json
import os
import re
import sys
import tempfile
import threading
from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path


sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("conpty", Path(__file__).with_name("w1-ctrlp-conpty.py"))
conpty = importlib.util.module_from_spec(spec)
spec.loader.exec_module(conpty)


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def event(self, delta, finish=None):
        chunk = {"id": "live-fixture", "object": "chat.completion.chunk", "model": "stub",
                 "choices": [{"index": 0, "delta": delta, "finish_reason": finish}]}
        self.wfile.write(b"data: " + json.dumps(chunk).encode() + b"\n\n")
        self.wfile.flush()

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Connection", "close")
        self.end_headers()
        if any(message["role"] == "tool" for message in body["messages"]):
            self.event({"role": "assistant", "content": "ANSWER_RECEIVED"})
            self.event({}, "stop")
        else:
            self.server.turn_started.set()
            if not self.server.allow_question.wait(25):
                return
            args = {"questions": [{"id": "color", "header": "Pick a color", "question": "Choose a color",
                                   "allow_other": False, "options": [{"label": "Blue"}, {"label": "Green"}]}]}
            self.event({"role": "assistant", "tool_calls": [{"index": 0, "id": "ask-color", "type": "function",
                        "function": {"name": "ask", "arguments": json.dumps(args)}}]})
            self.event({}, "tool_calls")
        self.wfile.write(b"data: [DONE]\n\n")


def wait_for(pty, predicate, description, timeout=8):
    if not pty.probe(predicate, timeout):
        raise AssertionError(f"{description}\n{pty.screen.text()}")


@contextmanager
def terminal(exe, args, root, env):
    pty = conpty.Pty(exe, args, root, env)
    try:
        wait_for(pty, lambda s: "stub" in s.text(), "Editor failed to start")
        yield pty
    finally:
        if not pty.exited(0):
            pty.send(b"\x1b")
            pty.settle(.15)
            pty.send(b"/quit\r")
            if not pty.exited(3):
                conpty.TerminateProcess(pty.proc, 1)
        pty.close()
        conpty.CloseHandle(pty.proc)


def counts(pty, ready, working, needs):
    pattern = re.compile(rf"Needs you {needs}\s+Working {working}\s+Ready {ready}(?=\s)")
    wait_for(pty, lambda s: any(pattern.search(row) for row in s.lines()),
             f"Expected {ready} ready, {working} working, {needs} needing input")


def exercise(exe):
    with tempfile.TemporaryDirectory(prefix="pz-live-") as root, ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        server.turn_started = threading.Event()
        server.allow_question = threading.Event()
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        profile = Path(root, ".pz")
        profile.mkdir()
        provider = {"baseUrl": f"http://127.0.0.1:{server.server_port}/v1", "api": "openai-completions",
                    "apiKey": "fixture", "models": [{"id": "stub", "name": "stub", "contextWindow": 128000,
                                                      "maxTokens": 2048}]}
        (profile / "models.json").write_text(json.dumps({"fixture": provider}))
        env = {k: v for k, v in os.environ.items() if not k.startswith(("PI_", "PZ_", "HUB_"))}
        env.update(HOME=root, USERPROFILE=root, TERM="xterm-256color", NO_PROXY="127.0.0.1",
                   PI_CODING_AGENT_DIR=str(profile), PI_SKIP_VERSION_CHECK="1", PI_TELEMETRY="0")
        args = ["--native", "--tools", "ask", "--no-mcp", "--no-skills", "--no-context-files",
                "--provider", "fixture", "--model", "stub"]
        try:
            with terminal(exe, args + ["--session-id", "observer"], root, env) as observer:
                observer.send(b"\x1b[D")
                counts(observer, ready=1, working=0, needs=0)
                with terminal(exe, args + ["--session-id", "peer"], root, env) as peer:
                    counts(observer, ready=2, working=0, needs=0)
                    peer.send(b"choose a color\r")
                    assert server.turn_started.wait(6), "Peer failed to contact the localhost provider"
                    counts(observer, ready=1, working=1, needs=0)
                    server.allow_question.set()
                    wait_for(peer, lambda s: "Submit answers" in s.text(), "Peer did not ask a question")
                    counts(observer, ready=1, working=0, needs=1)
                    observer.send(b"\t")
                    wait_for(observer, lambda s: "peer" in s.text().lower() and "This session" not in s.text(),
                             "Needs you filter failed to select the peer")
                    peer.send(b"\r\x1b[B\x1b[B\r")
                    wait_for(peer, lambda s: "ANSWER_RECEIVED" in s.text(), "Peer answer did not complete")
                    counts(observer, ready=2, working=0, needs=0)
                    wait_for(observer, lambda s: "No sessions in this view" in s.text(), "Resolved question still listed")
                    observer.send(b"\x1b[Z\x1b[F")
                    wait_for(observer, lambda s: "peer" in s.text().lower() and "This session" not in s.text(),
                             "All filter failed to select the peer before exit")
                    peer.send(b"/quit\r")
                    assert peer.exited(4), "Peer failed to exit cleanly"
                counts(observer, ready=1, working=0, needs=0)
                wait_for(observer, lambda s: re.search(r"Saved [1-9]", s.text()), "Exited peer transcript was not indexed while dashboard stayed open")
                wait_for(observer, lambda s: any(line.partition("│")[2].strip() == "Saved" for line in s.lines()),
                         "Saved peer lost focus during the index refresh")
                with terminal(exe, args + ["--session-id", "peer"], root, env) as peer:
                    counts(observer, ready=2, working=0, needs=0)
                    observer.send(b"\t\t\t\x1b[F")
                    wait_for(observer, lambda s: "This session" not in s.text() and "Session details" in s.text(),
                             "Ready filter failed to select the reopened peer")
                    # A private headless ConPTY has no activatable terminal window.
                    get_pid = ctypes.windll.kernel32.GetProcessId
                    get_pid.argtypes = [wintypes.HANDLE]
                    get_pid.restype = wintypes.DWORD
                    peer_pid = get_pid(peer.proc)
                    observer.send(b"\r")
                    wait_for(observer, lambda s: re.search(rf"PID[\s░█]+{peer_pid}\)", s.text()) and "terminal tab titled" in s.text()
                             and Path(root).name in s.text(), "Enter failed to identify the owning tab and process")
                other = Path(root, "second-project")
                other.mkdir()
                with terminal(exe, args + ["--session-id", "other-project", "--session-dir", str(other / "store")],
                              str(other), env):
                    observer.send(b"\x1b[D")
                    counts(observer, ready=1, working=0, needs=0)
                    observer.send(b"g")
                    counts(observer, ready=2, working=0, needs=0)
                    wait_for(observer, lambda s: "other-project" in s.text(), "All projects failed to identify a cold peer in another store")
                    observer.send(b"g")
                    counts(observer, ready=1, working=0, needs=0)
            print("PASS: two PZ terminals reported ready, working, a real pending ask, answer and clean exit")
        finally:
            server.allow_question.set()
            server.shutdown()
            thread.join()


if __name__ == "__main__":
    exercise(str(Path(sys.argv[1]).resolve()))
