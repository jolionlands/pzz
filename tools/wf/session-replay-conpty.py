"""Restore same-shaped saved conversations on Windows with real keyboard input.

Run with python tools/wf/session-replay-conpty.py path/to/pz.exe.
"""

import importlib.util
import json
import re
import sys
import tempfile
from pathlib import Path

sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("resize", Path(__file__).with_name("resize-conpty.py"))
resize = importlib.util.module_from_spec(spec)
spec.loader.exec_module(resize)


def seed(store, project, sid):
    # Both transcripts have the same entry types, IDs, lengths and timestamps.
    events = [
        {"type": "session", "id": sid, "version": 3, "cwd": str(project)},
        {"type": "message", "id": "u1", "parentId": None,
         "message": {"role": "user", "content": [{"type": "text", "text": sid + "-question"}]}},
        {"type": "message", "id": "a1", "parentId": "u1", "message": {"role": "assistant",
         "content": [{"type": "text", "text": sid + "-response"}], "stopReason": "stop"}},
        {"type": "session_info", "id": "s1", "parentId": "a1", "name": sid + "-desk"},
    ]
    for n, event in enumerate(events):
        event["timestamp"] = f"2026-11-01T00:00:0{n}.000Z"
    (store / (sid + ".jsonl")).write_text("".join(json.dumps(e) + "\n" for e in events), encoding="utf8")


def exercise(exe, root, profile, layout, env):
    store = root / (profile + "-" + layout)
    store.mkdir()
    for sid in ("alpha", "bravo"):
        seed(store, root, sid)
    modes = ["--native"] if profile == "native" else ["--pi-profile", str(root / "profile")]
    args = modes + ["--session-dir", str(store), "--tui-mode", layout,
                    "--no-mcp", "--no-skills", "--no-context-files", "--provider", "fixture", "--model", "stub"]
    failures = []
    source = store / "alpha.jsonl"
    with resize.live.terminal(exe, args + ["--session", str(source)], str(root), env) as pty:
        def check_replay(sid, old, action):
            def checks(screen):
                text = screen.text()
                titles = re.findall(rb"\x1b\](?:0|2);([^\x07\x1b]*)(?:\x07|\x1b\\)", pty.log)
                return {
                    "saved user and assistant messages": all(sid + "-" + k in text for k in ("question", "response")),
                    "old transcript cleared": all(old + "-" + k not in text for k in ("question", "response")),
                    "saved session name in footer": any(sid + "-desk" in row and "──" in row for row in screen.lines()),
                    "saved session name in window title": bool(titles) and (sid + "-desk").encode() in titles[-1],
                }
            if not pty.probe(lambda screen: all(checks(screen).values()), 2):
                missing = [label for label, ok in checks(pty.screen).items() if not ok]
                failures.append(f"{action} -> {sid}: " + ", ".join(missing))

        check_replay("alpha", "bravo", "startup")
        pty.send(b"\x1b[D")
        resize.live.wait_for(pty, lambda s: "Agent command center" in s.text(), "Left did not open the command center")
        pty.send(b"/bravo")
        resize.live.wait_for(pty, lambda s: "All 1" in s.text() and "bravo" in s.text()
                             and "This session" not in s.text(), "Peer search did not select the saved session")
        pty.send(b"\r")
        resize.live.wait_for(pty, lambda s: "Agent command center" not in s.text(), "Enter did not open the session")
        check_replay("bravo", "alpha", "command center")
        pty.send(b"/resume alpha\r")
        check_replay("alpha", "bravo", "/resume")
    for selection in (["--session-id", "alpha"], ["--fork", str(source)]):
        with resize.live.terminal(exe, args + selection, str(root), env) as pty:
            if not pty.probe(lambda s: all(marker in s.text() for marker in ("alpha-question", "alpha-response")), 3):
                failures.append(selection[0] + " did not restore saved history")
    return [f"{profile}/{layout}: {failure}" for failure in failures]


def main(exe):
    with tempfile.TemporaryDirectory(prefix="pz-replay-") as name:
        root = Path(name)
        _, env = resize.setup(name, 9)
        native = root / ".pz"
        native.mkdir()
        providers = json.loads((root / "profile" / "models.json").read_text())["providers"]
        (native / "models.json").write_text(json.dumps(providers), encoding="utf8")
        failures = []
        for profile in ("native", "pi"):
            for layout in ("regular", "fullscreen"):
                failures.extend(exercise(exe, root, profile, layout, env))
        if failures:
            raise SystemExit("\n".join(failures))
    print("PASS restored transcripts, footer names and terminal titles in native and Pi, regular and fullscreen")


if __name__ == "__main__":
    main(str(Path(sys.argv[1]).resolve()))
