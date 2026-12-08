"""Render a recorded token breakdown from the keyboard, without a model request."""
import importlib.util
import json
import os
import sys
import tempfile
from pathlib import Path

spec = importlib.util.spec_from_file_location("term", Path(__file__).with_name("live-center-conpty.py"))
term = importlib.util.module_from_spec(spec)
spec.loader.exec_module(term)


def check(exe):
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        store, profile = root / "sessions", root / "profile"
        store.mkdir()
        profile.mkdir()
        provider = {"baseUrl": "http://127.0.0.1:9/v1", "api": "openai-completions", "apiKey": "fixture",
                    "models": [{"id": "stub", "name": "stub", "contextWindow": 32000, "maxTokens": 1024}]}
        (profile / "models.json").write_text(json.dumps({"providers": {"fixture": provider}}))
        native = root / ".pz"
        native.mkdir()
        (native / "models.json").write_text(json.dumps({"fixture": provider}))
        sid = "chart"
        events = [
            {"type": "session", "id": sid, "cwd": tmp, "version": 3},
            {"type": "message", "id": "one", "parentId": None, "message": {"role": "assistant", "content": [{"type": "text", "text": "hello"}],
             "usage": {"input": 60, "output": 10, "cacheRead": 25, "cacheWrite": 5}}},
        ]
        (store / (sid + ".jsonl")).write_text("".join(json.dumps(event) + "\n" for event in events))
        env = {k: v for k, v in os.environ.items() if not k.startswith(("PZ_", "PI_", "HUB_"))}
        env.update(HOME=tmp, USERPROFILE=tmp, PI_CODING_AGENT_DIR=str(profile), PZ_SKIP_VERSION_CHECK="1",
                   PI_SKIP_VERSION_CHECK="1", TERM="xterm-256color")
        for mode in (["--pi-profile", str(profile)], ["--native"]):
            args = mode + ["--session-dir", str(store), "--session-id", sid, "--provider", "fixture", "--model", "stub",
                           "--no-mcp", "--no-context-files", "--no-skills"]
            with term.terminal(exe, args, tmp, env) as pty:
                pty.send(b"/session chart\r")
                term.wait_for(pty, lambda s: "Session token usage" in s.text() and "100 tokens" in s.text(),
                              "Session usage chart did not show saved counters")
                for label, share in [("Uncached input", "60.0%"), ("Cache read", "25.0%"), ("Cache write", "5.0%"), ("Output", "10.0%")]:
                    assert any(label in row and share in row and "\u2588" in row for row in pty.screen.lines()), label
            print("PASS saved-session chart", mode[0])


if __name__ == "__main__":
    check(str(Path(sys.argv[1]).resolve()))
