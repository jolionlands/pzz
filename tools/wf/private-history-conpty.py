"""Check provider history across two ordinary interactive turns with and without persistence."""
import importlib.util
import json
import subprocess
import sys
import tempfile
import threading
import time
from http.server import ThreadingHTTPServer
from pathlib import Path

sys.dont_write_bytecode = True


def sibling(name):
    spec = importlib.util.spec_from_file_location(name, Path(__file__).with_name(name + ".py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


resize = sibling("resize-conpty")
fork = sibling("session-fork-conpty")


def check_rpc_queue(exe):
    class HeldProvider(fork.Handler):
        def do_POST(self):
            if not self.server.histories:
                self.server.started.set()
                if not self.server.release.wait(10):
                    raise TimeoutError("first turn was never released")
            super().do_POST()

    with tempfile.TemporaryDirectory(prefix="pz-private-rpc-") as root, ThreadingHTTPServer(("127.0.0.1", 0), HeldProvider) as server:
        server.started, server.release = threading.Event(), threading.Event()
        server.histories = []
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            flags, env = resize.setup(root, server.server_port)
            env.update(APPDATA=root, LOCALAPPDATA=root)
            output = Path(root, "responses.jsonl")
            with output.open("wb") as stdout, subprocess.Popen(
                [exe, *flags, "--mode", "rpc"], cwd=root, env=env, stdin=subprocess.PIPE,
                stdout=stdout, creationflags=subprocess.CREATE_NO_WINDOW,
            ) as rpc:
                def send(*commands):
                    rpc.stdin.write(b"".join(json.dumps(cmd).encode() + b"\n" for cmd in commands))
                    rpc.stdin.flush()

                def wait_for(check, description):
                    deadline = time.monotonic() + 10
                    while time.monotonic() < deadline:
                        records = [json.loads(line) for line in output.read_bytes().split(b"\n")[:-1] if line]
                        if check(records):
                            return
                        if rpc.poll() is not None:
                            break
                        time.sleep(.02)
                    raise AssertionError(description + ": " + str(records[-4:]))

                try:
                    send({"id": "1", "type": "prompt", "message": "original conversation"})
                    assert server.started.wait(8), "first RPC request missing"
                    send({"id": "2", "type": "follow_up", "message": "old follow-up"},
                         {"id": "3", "type": "new_session"})
                    # The RPC reader uses the in-flight turn to collect both commands.
                    time.sleep(.25)
                    server.release.set()
                    wait_for(lambda rows: any(r.get("id") == "3" and r.get("success") is False for r in rows),
                             "queued session switch was not refused")
                    wait_for(lambda rows: sum(r.get("type") == "agent_end" for r in rows) >= 2, "follow-up did not finish")
                    assert server.histories[1] == [("user", "original conversation"), ("assistant", "ForkAck1"),
                                                   ("user", "old follow-up")], server.histories
                    send({"id": "4", "type": "new_session"})
                    wait_for(lambda rows: any(r.get("id") == "4" and r.get("success") is True for r in rows),
                             "new session was refused after drain")
                    send({"id": "5", "type": "prompt", "message": "fresh text"})
                    wait_for(lambda rows: sum(r.get("type") == "agent_end" for r in rows) >= 3, "fresh turn did not finish")
                    assert server.histories[2] == [("user", "fresh text")], server.histories
                finally:
                    server.release.set()
                    rpc.stdin.close()
                    try:
                        rpc.wait(timeout=3)
                    except subprocess.TimeoutExpired:
                        rpc.kill()
        finally:
            server.shutdown()
            thread.join()


def check(exe, profile, private):
    with tempfile.TemporaryDirectory(prefix="pz-history-") as directory, ThreadingHTTPServer(("127.0.0.1", 0), fork.Handler) as server:
        root = Path(directory)
        server.histories = []
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            _, env = resize.setup(directory, server.server_port)
            env.update(APPDATA=directory, LOCALAPPDATA=directory)
            native = root / ".pz"
            native.mkdir()
            config = json.loads((root / "profile" / "models.json").read_text())
            (native / "models.json").write_text(json.dumps(config["providers"]))
            mode = ["--native"] if profile == "native" else ["--pi-profile", str(root / "profile")]
            flags = mode + ["--session-dir", str(root / "sessions"), "--no-tools", "--no-context-files",
                            "--no-mcp", "--no-skills", "--provider", "fixture", "--model", "stub"]
            if private:
                flags.append("--no-session")
            with resize.live.terminal(exe, flags, directory, env) as pty:
                for index, prompt in enumerate(("first ordinary turn", "second ordinary turn"), 1):
                    pty.send(prompt.encode() + b"\r")
                    resize.live.wait_for(pty, lambda s: f"ForkAck{index}" in s.text(), "reply missing")
                if private:
                    pty.send(b"/new\r")
                    resize.live.wait_for(pty, lambda s: "new session" in s.text().lower(), "/new did not finish")
                    pty.send(b"fresh conversation\r")
                    resize.live.wait_for(pty, lambda s: "ForkAck3" in s.text(), "post-reset reply missing")
            expected = [("user", "first ordinary turn"), ("assistant", "ForkAck1"), ("user", "second ordinary turn")]
            files = list((root / "sessions").glob("*.jsonl"))
            assert bool(files) == (not private), f"unexpected session files {files!r}"
            assert len(server.histories) == (3 if private else 2) and server.histories[1] == expected, server.histories
            if private:
                assert server.histories[2] == [("user", "fresh conversation")], server.histories[2]
        finally:
            server.shutdown()
            thread.join()


if __name__ == "__main__":
    exe = str(Path(sys.argv[1]).resolve(strict=True))
    failures = []
    for profile in ("native", "pi"):
        for private in (False, True):
            label = f"{profile} {'private' if private else 'saved'}"
            try:
                check(exe, profile, private)
            except AssertionError as error:
                failures.append(f"FAIL {label}: {error}")
            else:
                print(f"PASS {label}")
    if failures:
        sys.exit("\n".join(failures))
    check_rpc_queue(exe)
    print("PASS private RPC queued messages stay with their original session")
