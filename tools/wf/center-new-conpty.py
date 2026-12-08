"""Create sessions from the command center over real Windows ConPTY. Pass pz.exe."""

import importlib.util
import json
import os
import sys
import tempfile
import threading
import time
from http.server import ThreadingHTTPServer
from pathlib import Path

sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("live_center", Path(__file__).with_name("live-center-conpty.py"))
fixture = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fixture)

PROMPTS = ("original turn", "after cancel", "same folder turn", "child folder turn", "outside folder turn", "slash new turn")


class Handler(fixture.Handler):
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        users = [message["content"] for message in body["messages"] if message["role"] == "user"]
        users = [value if isinstance(value, str) else "".join(block.get("text", "") for block in value)
                 for value in users]
        expected = ([PROMPTS[0]], list(PROMPTS[:2]), *([prompt] for prompt in PROMPTS[2:]))
        reply = f"FolderAck{expected.index(users)}" if users in expected else "WRONG_HISTORY"
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Connection", "close")
        self.end_headers()
        if users == [PROMPTS[0]]:
            self.server.turn_started.set()
            if not self.server.release_turn.wait(30):
                return
        self.event({"role": "assistant", "content": reply})
        self.event({}, "stop")
        self.wfile.write(b"data: [DONE]\n\n")


def find_session(store, turn):
    for path in store.rglob("*.jsonl"):
        # PZ publishes completed turns atomically.
        events = [json.loads(line) for line in path.read_text(encoding="utf-8").splitlines() if line]
        replies = [event["message"]["content"] for event in events
                   if event.get("type") == "message" and event["message"]["role"] == "assistant"]
        if any(f"FolderAck{turn}" in json.dumps(reply) for reply in replies):
            return path, events[0]
    return None


def run_editor(exe, project, child, outside, store, env, server):
    args = ["--native", "--session-dir", str(store), "--session-id", "original", "--no-mcp", "--no-skills",
            "--no-context-files", "--tools", "bash", "--provider", "fixture", "--model", "stub"]
    with fixture.terminal(exe, args, str(project), env) as pty:
        def wait(check, message):
            fixture.wait_for(pty, lambda s: check(s.text()), message)

        def open_picker():
            pty.send(b"\x1b[D")
            wait(lambda t: "Agent command center" in t, "Left did not open the command center")
            pty.send(b"n")
            wait(lambda t: "Start session here" in t, "n did not open the folder picker")

        def composer(folder=None):
            def ready(text):
                if "stub" not in text or "Agent command center" in text or "Start session here" in text:
                    return False
                return folder is None or ("New session started in " in text and folder.name in text)
            wait(ready, f"The composer did not confirm the chosen folder {folder}")

        def turn(index, cwd):
            pty.send(PROMPTS[index].encode("ascii") + b"\r")
            if index == 0:
                try:
                    assert server.turn_started.wait(8), "The first turn did not reach the local provider"
                    open_picker()
                    pty.send(b"\r")
                    wait(lambda t: "Finish the current turn" in t, "A live turn did not block the switch")
                finally:
                    server.release_turn.set()
            wait(lambda t: f"FolderAck{index}" in t, f"Turn {index} did not receive a fresh response")
            fixture.wait_for(pty, lambda _: find_session(store, index), f"Turn {index} was not persisted")
            path, header = find_session(store, index)
            assert Path(header["cwd"]).samefile(cwd), (header["cwd"], cwd)
            return path, header["id"]

        def check_shell(marker):
            pty.send(b"""!!python -c "print(open('folder-check.txt').read())"\r""")
            wait(lambda t: marker in t, "The shell did not read the marker in the selected folder")

        check_shell("OriginalFolderMarker")
        original_path, original_id = turn(0, project)
        assert original_id == "original", original_id
        open_picker()
        pty.send(b"\x1b")
        wait(lambda t: "Agent command center" in t and "Start session here" not in t, "Esc did not cancel")
        pty.send(b"\x1b")
        composer()
        assert turn(1, project) == (original_path, original_id), "Cancel changed the active session"

        pty.send(b"/bg run python folder_job.py\r")
        try:
            wait(lambda t: "bg started id=1 " in t, "The local background job did not start")
            fixture.wait_for(pty, lambda _: (project / "job-ready").is_file(), "The job did not reach its release gate")
            pty.send(b"/ new\r")
            wait(lambda t: "A background job is running" in t, "/new switched away from a running background job")
            pty.send(b"/clear\r")
            wait(lambda t: "A background job is running" not in t and "stub" in t, "Previous refusal stayed on screen")
            open_picker()
            pty.send(b"\r")
            wait(lambda t: "A background job is running" in t, "A running background job did not block the switch")
        finally:
            (project / "job-release").touch()
        fixture.wait_for(pty, lambda _: (project / "job-finished").is_file(), "The original job failed to finish")
        deadline = time.monotonic() + 8
        while time.monotonic() < deadline:
            pty.send(b"/bg show 1\r")
            if pty.probe(lambda s: "state=exited" in s.text() and "code=0" in s.text(), .5):
                break
        else:
            raise AssertionError(f"The background job did not exit cleanly\n{pty.screen.text()}")
        original_bytes = original_path.read_bytes()

        open_picker()
        pty.send(b"\r")
        composer(project)
        same_path, same_id = turn(2, project)
        same_bytes = same_path.read_bytes()

        open_picker()
        wait(lambda t: child.name in t, "The child folder was not listed")
        pty.send(b"\x1b[B\x1b[B\r")
        wait(lambda t: "Start session here" in t and "under-the-berries" in t,
             "Could not browse into the child directory")
        pty.send(b"\r")
        composer(child)
        check_shell("ChildFolderMarker")
        child_path, child_id = turn(3, child)
        child_bytes = child_path.read_bytes()

        open_picker()
        pty.send(b"p")
        wait(lambda t: "Folder path" in t, "Direct path entry did not open")
        invalid = str(outside / "missing")
        pty.send(b"\x1b[200~" + invalid.encode("utf8") + b"\x1b[201~\r")
        wait(lambda t: "Folder path" in t and "Cannot open folder" in t,
             "A missing folder did not produce a recoverable error")
        pty.send(b"\x1b")
        wait(lambda t: "Start session here" in t and "Folder path" not in t, "Esc did not return to the folder list")
        pty.send(b"p")
        wait(lambda t: "Folder path" in t, "Could not reopen path entry")
        pty.send(b"\x1b[200~" + str(outside).encode("utf8") + b"\x1b[201~\r")
        wait(lambda t: "Start session here" in t and "distant-orchard" in t, "The absolute path did not open")
        pty.send(b"\r")
        composer(outside)
        check_shell("OutsideFolderMarker")
        outside_path, outside_id = turn(4, outside)
        outside_bytes = outside_path.read_bytes()
        pty.send(b"/new\r")
        wait(lambda t: "new session " in t and "FolderAck4" not in t and "OutsideFolderMarker" not in t,
             "/new did not clear the previous session from the composer")
        slash_path, slash_id = turn(5, outside)
        assert outside_bytes == outside_path.read_bytes()
        assert len({original_id, same_id, child_id, outside_id, slash_id}) == 5
        assert len({original_path, same_path, child_path, outside_path, slash_path}) == 5
        for path, previous in ((original_path, original_bytes), (same_path, same_bytes), (child_path, child_bytes)):
            assert path.read_bytes() == previous, f"Starting a session changed a previously saved transcript: {path}"


def exercise(exe):
    with tempfile.TemporaryDirectory(prefix="pz-center-new-") as directory:
        root = Path(directory)
        project, store, profile = root / "orchard", root / "sessions", root / ".pz"
        child = project / "berry patch"
        outside = root / "other project"
        (child / "under-the-berries").mkdir(parents=True)
        (outside / "distant-orchard").mkdir(parents=True)
        (project / "folder-check.txt").write_text("OriginalFolderMarker", encoding="ascii")
        (child / "folder-check.txt").write_text("ChildFolderMarker", encoding="ascii")
        (outside / "folder-check.txt").write_text("OutsideFolderMarker", encoding="ascii")
        (project / "folder_job.py").write_text(
            "from pathlib import Path\n"
            "import time\n"
            "Path('job-ready').touch()\n"
            "deadline = time.monotonic() + 30\n"
            "while not Path('job-release').exists():\n"
            "    if time.monotonic() >= deadline: raise SystemExit(1)\n"
            "    time.sleep(.03)\n"
            "Path('job-finished').touch()\n",
            encoding="ascii")
        store.mkdir()
        profile.mkdir()
        with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
            server.turn_started = threading.Event()
            server.release_turn = threading.Event()
            provider = {"baseUrl": f"http://127.0.0.1:{server.server_port}/v1", "api": "openai-completions",
                        "apiKey": "fixture", "models": [{"id": "stub", "name": "stub", "contextWindow": 32000,
                                                         "maxTokens": 512}]}
            (profile / "models.json").write_text(json.dumps({"fixture": provider}), encoding="utf-8")
            env = {k: v for k, v in os.environ.items() if not k.startswith(("PI_", "PZ_", "HUB_"))}
            env.update(HOME=directory, USERPROFILE=directory, LOCALAPPDATA=directory, APPDATA=directory,
                       TERM="xterm-256color", PI_CODING_AGENT_DIR=str(profile), NO_PROXY="127.0.0.1",
                       PI_SKIP_VERSION_CHECK="1", PZ_SKIP_VERSION_CHECK="1", PI_TELEMETRY="0")
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            try:
                run_editor(exe, project, child, outside, store, env, server)
            finally:
                server.shutdown()
                thread.join()
    print("PASS active turn and background job guards, cancel, current/child/absolute folders, shell cwd and saved history")


if __name__ == "__main__":
    exercise(str(Path(sys.argv[1]).resolve()))
