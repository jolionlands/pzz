"""Exercise command-center search on Windows. Pass the path to pz.exe."""

import importlib.util
import json
import os
import sys
import tempfile
from pathlib import Path

sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("live_center", Path(__file__).with_name("live-center-conpty.py"))
fixture = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fixture)


def session(store, project, sid, title, preview):
    events = [
        {"type": "session", "id": sid, "cwd": str(project)},
        {"type": "message", "message": {"role": "user", "content": title}},
        {"type": "message", "message": {"role": "assistant", "content": preview}},
    ]
    (store / (sid + ".jsonl")).write_text("\n".join(map(json.dumps, events)) + "\n", encoding="utf8")


def exercise(exe):
    with tempfile.TemporaryDirectory(prefix="pz-center-search-") as directory:
        root = Path(directory)
        project = root / "orchard"
        store = root / "sessions"
        profile = root / ".pz"
        for path in (store, project, profile):
            path.mkdir()
        session(store, project, "apple", "Apple renderer", "Before tail")
        apple = store / "apple.jsonl"
        with apple.open("ab") as out:
            out.write((json.dumps({"type": "custom", "data": "x" * 17000}) + "\n").encode())
            tail = json.dumps({"type": "message", "message": {"role": "assistant", "content": "Repair a violet pixel"}})
            out.write((tail + "\n{}" + " " * (8192 - len(tail) - 4) + "\n").encode())
        session(store, project, "pear", "Pear console", [{"type": "text", "text": " "},
                                                        {"type": "text", "text": "Dispatch events"}])
        (profile / "models.json").write_text(json.dumps({"fixture": {
            "baseUrl": "http://127.0.0.1:9/v1", "api": "openai-completions", "apiKey": "fixture",
            "models": [{"id": "stub", "name": "stub", "contextWindow": 4096, "maxTokens": 256}],
        }}))
        env = {k: v for k, v in os.environ.items() if not k.startswith(("PI_", "PZ_", "HUB_"))}
        env.update(HOME=directory, USERPROFILE=directory, TERM="xterm-256color", PI_SKIP_VERSION_CHECK="1",
                   PZ_SKIP_VERSION_CHECK="1", PI_CODING_AGENT_DIR=str(profile), PI_TELEMETRY="0")
        args = ["--native", "--session-dir", str(store), "--session-id", "observer", "--provider", "fixture",
                "--model", "stub", "--no-mcp", "--no-context-files", "--no-skills"]
        with fixture.terminal(exe, args, str(project), env) as pty:
            def expect(check, label):
                fixture.wait_for(pty, lambda screen: check(screen.text()), label)

            pty.send(b"\x1b[D")
            expect(lambda text: "Pear console" in text and "Apple renderer" in text, "saved transcripts missing")
            pty.send(b"?")
            expect(lambda text: "Dashboard shortcuts" in text and "Search sessions" in text, "help did not open")
            pty.send(b"\x1b[200~ignored\x1b[201~\x1b")
            expect(lambda text: "Pear console" in text and "Dashboard shortcuts" not in text and "ignored" not in text,
                   "help changed the session filter")
            pty.send(b"vio")
            expect(lambda text: "Search: vio" in text and "Apple renderer" in text and "Pear console" not in text,
                   "typing failed to filter by message preview")
            pty.send(b"\x1b[200~let\nORCHARD\x1b[201~")
            expect(lambda text: "Search: violet ORCHARD" in text and "All 1" in text, "pasted terms did not combine")
            pty.send(b"\t")
            expect(lambda text: "No matching sessions" in text, "status filter ignored query")
            pty.send(b"\x1b[Z\x07")
            expect(lambda text: "this project" in text and "Apple renderer" in text and "Search: violet ORCHARD" in text,
                   "scope change lost filtered selection")
            pty.send(b"\x1b")
            expect(lambda text: "Search:" not in text and "Pear console" in text, "Esc did not clear the query")
            pty.send(b"\x1b[C")
            expect(lambda text: "Session details" in text and "PgDn" in text and "Pear console" not in text,
                   "Right did not expand the selected session")
            pty.send(b"\x1b[D")
            expect(lambda text: "Pear console" in text and "Apple renderer" in text, "Left did not restore the list")
            pty.send(b"/dispatch")
            expect(lambda text: "Search: dispatch" in text and "Pear console" in text and "Apple renderer" not in text,
                   "search missed text following a blank message part")
            pty.send(b"\x1b")
            expect(lambda text: "Search:" not in text, "query did not clear")
            pty.send(b"/PEAR")
            expect(lambda text: "Search: PEAR" in text and "Pear console" in text and "Apple renderer" not in text,
                   "title search failed")
            pty.send(b"\x1b")
            expect(lambda text: "Search:" not in text, "title query did not clear")
            pty.send(b"\x1b")
            expect(lambda text: "Agent command center" not in text and "PEAR" not in text, "query leaked into composer")
            # The first frame uses the previous directory listing. The background
            # scan must then replace that snapshot with changes made while closed.
            session(store, project, "pear", "Quince renderer", "New preview")
            start = len(pty.log)
            pty.send(b"\x1b[D")
            expect(lambda text: "Quince renderer" in text and "Pear console" not in text,
                   "reopened dashboard did not refresh the saved session")
            assert b"Pear console" in pty.log[start:], "first frame dropped the previously indexed sessions"
            pty.send(b"\x1b[27u")
            expect(lambda text: "Agent command center" not in text, "reopened dashboard did not close")
    print("PASS command-center search, filters, selection, cached first frame and refreshed titles")


if __name__ == "__main__":
    exercise(str(Path(sys.argv[1]).resolve()))
