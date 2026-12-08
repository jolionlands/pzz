"""Submit and dismiss questions between two real PZ terminals on Windows.

Run with python tools/wf/center-answer-conpty.py path/to/pz.exe.
"""
import importlib.util
import io
import json
import os
import sys
import tempfile
import threading
from http.server import ThreadingHTTPServer
from pathlib import Path

sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("live_center", Path(__file__).with_name("live-center-conpty.py"))
fixture = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fixture)


class Handler(fixture.Handler):
    def do_POST(self):
        data = self.rfile.read(int(self.headers["Content-Length"]))
        request = json.loads(data)
        self.server.requests.append(request)
        messages = request["messages"]
        for message in messages:
            if message["role"] == "tool":
                self.server.results.append(message["content"])
        if self.server.approval and not any(m["role"] == "tool" for m in messages):
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Connection", "close")
            self.end_headers()
            self.event({"role": "assistant", "tool_calls": [{"index": 0, "id": "policy-test", "type": "function",
                        "function": {"name": "bash", "arguments": json.dumps({"cmd": "echo fixture"})}}]})
            self.event({}, "tool_calls")
            self.wfile.write(b"data: [DONE]\n\n")
            return
        self.rfile = io.BytesIO(data)
        super().do_POST()


def question(pty):
    fixture.wait_for(pty, lambda s: "Submit answers" in s.text() and "Pick a color" in s.text(), "Question editor did not open")


def run(exe, *, pi_profile=False, tools_ask=True, inspect_request=None):
    with tempfile.TemporaryDirectory(prefix="pz-answer-") as root, ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        server.requests = []
        server.approval = False
        server.results = []
        server.allow_question = threading.Event()
        server.allow_question.set()
        server.turn_started = threading.Event()
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            profile = Path(root, "profile" if pi_profile else ".pz")
            profile.mkdir()
            provider = {"baseUrl": f"http://127.0.0.1:{server.server_port}/v1", "api": "openai-completions",
                        "apiKey": "fixture", "models": [{"id": "stub", "name": "stub", "contextWindow": 32000, "maxTokens": 1024}]}
            providers = {"fixture": provider}
            (profile / "models.json").write_text(json.dumps({"providers": providers} if pi_profile else providers))
            env = {k: v for k, v in os.environ.items() if k.upper() in
                   {"PATH", "PATHEXT", "SYSTEMROOT", "SYSTEMDRIVE", "WINDIR", "TEMP", "TMP", "COMSPEC"}}
            env.update(HOME=root, USERPROFILE=root, TERM="xterm-256color", NO_PROXY="localhost,127.0.0.1",
                       PI_CODING_AGENT_DIR=str(profile), PI_SKIP_VERSION_CHECK="1", PZ_SKIP_VERSION_CHECK="1")
            args = ["--pi-profile", str(profile)] if pi_profile else ["--native"]
            args += ["--no-mcp", "--no-skills", "--no-context-files", "--provider", "fixture", "--model", "stub"]
            if tools_ask:
                args += ["--tools", "ask"]
            for index, from_peer in enumerate((True, False)):
                with fixture.terminal(exe, args + ["--session-id", f"owner{index}"], root, env) as owner, \
                     fixture.terminal(exe, args + ["--session-id", f"observer{index}"], root, env) as observer:
                    owner.send(b"choose a color\r")
                    question(owner)
                    observer.send(b"\x1b[D")
                    fixture.counts(observer, ready=1, working=0, needs=1)
                    observer.send(b"\t\r")
                    question(observer)
                    if from_peer and pi_profile:
                        observer.resize(observer.screen.cols + 19, observer.screen.rows + 3)
                        fixture.wait_for(observer, lambda s: "Submit answers" in s.text() and any(
                            len(row) == s.cols and row.count("\u2500") >= s.cols - 4 for row in s.lines()
                        ), "Peer question did not fill the resized terminal")
                    if from_peer:
                        observer.send(b"\x1b")
                        fixture.wait_for(observer, lambda s: "Agent command center" in s.text(), "Esc did not return to dashboard")
                        question(owner)
                        observer.send(b"\r")
                        question(observer)
                        observer.send(b"\x1b[B\r\x1b[B\r")  # Green, then Submit answers
                    else:
                        owner.send(b"\r\x1b[B\x1b[B\r")  # Blue
                    fixture.wait_for(owner, lambda s: "ANSWER_RECEIVED" in s.text(), "Owner did not resume after answering")
                    fixture.wait_for(observer, lambda s: "Submit answers" not in s.text(), "Stale peer editor stayed open")
                    assert len(server.results) == index + 1, server.results
                    result = json.dumps(server.results[-1])
                    assert ("Green" if from_peer else "Blue") in result and "cancelled" in result, result
                    registry = Path(root, ".pz", "presence", "active")
                    assert not list(registry.glob("*.ask")) and not list(registry.glob("*.answer"))
            if not pi_profile:
                server.approval = True
                safe_args = args[:args.index("--tools")] if "--tools" in args else args[:]
                safe_args += ["--tools", "bash"]
                with fixture.terminal(exe, safe_args + ["--session-id", "approval-owner"], root, env) as owner, \
                     fixture.terminal(exe, safe_args + ["--session-id", "approval-observer"], root, env) as observer:
                    owner.send(b"exercise local approval\r")
                    fixture.wait_for(owner, lambda s: "Approval required" in s.text(), "Owner did not receive policy approval")
                    observer.send(b"\x1b[D")
                    fixture.counts(observer, ready=1, working=0, needs=1)
                    registry = Path(root, ".pz", "presence", "active")
                    records = [json.loads(p.read_bytes()) for p in registry.iterdir() if len(p.name) == 64]
                    record = next(r for r in records if r["sid"] == "approval-owner")
                    assert record["state"] == "needs_you" and record.get("question_id") is None
                    assert not list(registry.glob("*.ask"))
                    observer.send(b"\t\r")
                    fixture.wait_for(observer, lambda s: f"PID {record['pid']}" in s.text(), "Approval did not direct operator to owner")
                    assert "Approve" not in observer.screen.text()
                    fixture.wait_for(owner, lambda s: "Approval required" in s.text(), "Dashboard changed owner approval")
                    owner.send(b"\x1b")  # Cancel locally and inspect the actual tool result.
                    fixture.wait_for(owner, lambda s: "ANSWER_RECEIVED" in s.text(), "Local cancellation did not resume the owner")
                    assert "denied" in json.dumps(server.results[-1]).lower()
            if inspect_request:
                for request in server.requests:
                    inspect_request(request)
            print("PASS dashboard dismissal, cross-terminal answer, owner wins stale editor and question cleanup")
        finally:
            server.shutdown()
            thread.join()


if __name__ == "__main__":
    run(str(Path(sys.argv[1]).resolve()))
