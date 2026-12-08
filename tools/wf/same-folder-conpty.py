"""Check in-place same-folder sessions and the existing MCP child on Windows."""
import importlib.util
import json
import os
import sys
import tempfile
from pathlib import Path


def sibling(name):
    path = Path(__file__).with_name(name + "-conpty.py")
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def exercise(exe):
    resize = sibling("resize")
    with tempfile.TemporaryDirectory(prefix="pz-same-folder-") as directory:
        root = Path(directory)
        _, env = resize.setup(directory, 9)
        env.update(APPDATA=directory, LOCALAPPDATA=directory)
        profile = root / "profile"
        store = root / "sessions"
        args = ["--pi-profile", str(profile), "--session-dir", str(store),
                "--no-context-files", "--no-skills", "--model", "fixture/stub"]
        cmd = {"command": sys.executable, "args": [str(Path(__file__).resolve()), "--server", directory]}
        (profile / "mcp.json").write_text(json.dumps({"mcpServers": {"probe": cmd}}))
        (root / "ready").touch()

        def documents():
            return {p.name: [json.loads(line) for line in p.read_text(encoding="utf8").splitlines()]
                    for p in store.glob("*.jsonl")}

        def starts():
            return {p.name for p in root.glob("mcp-child-*.pid")}

        def ready(pt):
            resize.live.wait_for(pt, lambda s: "1 MCP server" in s.text() and (root / "attempted").exists(), "MCP server did not finish startup")

        def center_new(pt):
            pt.send(b"\x1b[D")
            resize.live.wait_for(pt, lambda s: "Agent command center" in s.text(), "command center missing")
            pt.send(b"n")
            resize.live.wait_for(pt, lambda s: "Start session here" in s.text(), "folder picker missing")
            pt.send(b"\r")
            resize.live.wait_for(pt, lambda s: "Start session here" not in s.text() and
                                 "New session started in" in s.text(), "same folder did not open")

        with resize.live.terminal(exe, args, directory, env) as pt:
            ready(pt)
            initial = starts()
            assert len(initial) == 1 and not documents(), "untouched startup created a saved session or duplicate MCP child"
            center_new(pt)
            pt.send(b"/mcp\r")
            resize.live.wait_for(pt, lambda s: "probe" in s.text() and "connected (1 tool)" in s.text(),
                                 "same-folder tools unavailable")
            pt.send(b"q")
            resize.live.wait_for(pt, lambda s: "Enter: open" not in s.text(), "MCP list did not close")
            assert initial == starts(), "same-folder New restarted the tool process"
            assert len(documents()) == 2, "the original empty session and its new sibling must both be saved"
            pt.send(b"/name Sunrise\r")
            resize.live.wait_for(pt, lambda s: "Session name set: Sunrise" in s.text(), "first name missing")
            # A second live console in this directory should keep its own lease and history.
            with resize.live.terminal(exe, args + ["--no-mcp"], directory, env) as peer:
                peer.send(b"/name Neighbor\r")
                resize.live.wait_for(peer, lambda s: "Session name set: Neighbor" in s.text(), "peer name missing")
                center_new(pt)
                pt.send(b"/new\r")
                resize.live.wait_for(pt, lambda s: "New session started" in s.text() and
                                     "New session started in" not in s.text(), "slash new did not change sessions")
                pt.send(b"\x1b[D")
                resize.live.wait_for(pt, lambda s: "Sunrise" in s.text() and "Neighbor" in s.text(),
                                     "previously named sessions missing from command center")
                assert initial == starts(), "tool process changed during same-project navigation"
                saved = documents()
                ids = [rows[0]["id"] for rows in saved.values()]
                assert len(ids) == len(set(ids)) == 5, ids
                assert all(Path(rows[0]["cwd"]).samefile(root) for rows in saved.values()), "incorrect project"
                for name in ("Sunrise", "Neighbor"):
                    assert sum(any(row.get("name") == name for row in rows) for rows in saved.values()) == 1
                peer.send(b"/name\r")
                resize.live.wait_for(peer, lambda s: "Session name: Neighbor" in s.text(), "sibling session switched")
                pt.send(b"\x1b")
                resize.live.wait_for(pt, lambda s: "Agent command center" not in s.text(), "dashboard did not close")

    print("PASS untouched startup, repeated same-folder New, distinct empty and named sessions, peer isolation and MCP reuse")


if __name__ == "__main__":
    sys.dont_write_bytecode = True
    if sys.argv[1] == "--server":
        root = Path(sys.argv[2])
        (root / ("mcp-child-" + str(os.getpid()) + ".pid")).touch()
        sibling("mcp-console").server(root)
    else:
        exercise(str(Path(sys.argv[1]).resolve()))
