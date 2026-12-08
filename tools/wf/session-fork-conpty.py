"""Exercise Pi /fork in both Windows terminal layouts: python session-fork-conpty.py path/to/pz.exe."""
import importlib.util
import json
import os
import sys
import tempfile
import threading
from http.server import ThreadingHTTPServer
from pathlib import Path

sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("fixture", Path(__file__).with_name("live-center-conpty.py"))
fixture = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fixture)

FIRST, SECOND, EDIT = "orchard first prompt", "orchard second prompt", " on the fork"


def message_text(message):
    value = message["content"]
    return value if isinstance(value, str) else "".join(part.get("text", "") for part in value)


class Handler(fixture.Handler):
    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        history = [(m["role"], message_text(m)) for m in request["messages"] if m["role"] in ("user", "assistant")]
        self.server.histories.append(history)
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Connection", "close")
        self.end_headers()
        self.event({"role": "assistant", "content": f"ForkAck{len(self.server.histories)}"})
        self.event({}, "stop")
        self.wfile.write(b"data: [DONE]\n\n")


def has_answer(path, answer):
    for line in path.read_text(encoding="utf-8").splitlines():
        event = json.loads(line)
        if event.get("type") == "message" and event["message"]["role"] == "assistant":
            if message_text(event["message"]) == answer:
                return True
    return False


def fork_turn(exe, mode, root, server):
    profile, store = Path(root, "profile"), Path(root, "sessions")
    profile.mkdir()
    store.mkdir()
    provider = {"baseUrl": f"http://127.0.0.1:{server.server_port}/v1", "api": "openai-completions",
                "apiKey": "fixture", "models": [{"id": "stub", "name": "stub", "contextWindow": 32000, "maxTokens": 512}]}
    (profile / "models.json").write_text(json.dumps({"providers": {"fixture": provider}}), encoding="utf-8")
    env = {k: v for k, v in os.environ.items() if k.upper() in
           {"PATH", "PATHEXT", "SYSTEMROOT", "SYSTEMDRIVE", "WINDIR", "TEMP", "TMP", "COMSPEC"}}
    env.update(HOME=root, USERPROFILE=root, APPDATA=root, LOCALAPPDATA=root, TERM="xterm-256color",
               PI_CODING_AGENT_DIR=str(profile), PI_SKIP_VERSION_CHECK="1", PZ_SKIP_VERSION_CHECK="1",
               PI_TELEMETRY="0", NO_PROXY="127.0.0.1")
    flags = ["--pi-profile", str(profile), "--tui-mode", mode, "--session-dir", str(store), "--no-mcp",
             "--no-skills", "--no-context-files", "--no-tools", "--provider", "fixture", "--model", "stub"]
    with fixture.terminal(exe, flags, root, env) as pty:
        def submit(text, answer):
            pty.send(text.encode("ascii") + b"\r")
            fixture.wait_for(pty, lambda s: answer in s.text(), f"{answer} missing on screen")
            fixture.wait_for(pty, lambda _: any(has_answer(p, answer) for p in store.glob("*.jsonl")),
                             f"{answer} missing from saved turns")

        submit(FIRST, "ForkAck1")
        submit(SECOND, "ForkAck2")
        original, = store.glob("*.jsonl")
        before = original.read_bytes()
        pty.send(b"/fork\r")
        fixture.wait_for(pty, lambda s: "Fork from Message" in s.text() and SECOND in s.text(), "missing Pi fork picker")
        pty.send(b"\r")  # The most recent user message is selected and becomes editable.
        fixture.wait_for(pty, lambda s: "Fork from Message" not in s.text() and "[forked session]" in s.text(),
                         "fork did not return to the composer")
        fork, = (p for p in store.glob("*.jsonl") if p != original)
        submit(EDIT, "ForkAck3")
        original_unchanged = original.read_bytes() == before
        saved_to_fork = has_answer(fork, "ForkAck3")
        expected = [("user", FIRST), ("assistant", "ForkAck1"), ("user", SECOND + EDIT)]
        assert len(server.histories) == 3 and server.histories[-1] == expected and original_unchanged and saved_to_fork, (
            f"original unchanged={original_unchanged}, answer saved to fork={saved_to_fork}, "
            f"provider histories={server.histories!r}")


def exercise(exe, mode):
    with tempfile.TemporaryDirectory(prefix="pz-fork-") as root, ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        server.histories = []
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            fork_turn(exe, mode, root, server)
        finally:
            server.shutdown()
            thread.join()


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    failures = []
    for mode in ("regular", "fullscreen"):
        try:
            exercise(str(Path(sys.argv[1]).resolve(strict=True)), mode)
        except AssertionError as exc:
            failures.append(f"FAIL {mode}: {exc}")
        else:
            print(f"PASS {mode}: subsequent turn used the selected fork")
    if failures:
        sys.exit("\n".join(failures))
