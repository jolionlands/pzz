#!/usr/bin/env python3
"""Create the isolated Pi agent dir (also used as pz's --pi-profile) and a scratch cwd.

  setup_profile.py [--port 18080] [--tui-mode regular|fullscreen]

Writes .ux-run/pi-agent/{models.json,settings.json} and .ux-run/work/notes.txt (read by the
stub's `tool` scenario).  Nothing outside the worktree is touched.

`--tui-mode` (or the UX_TUI_MODE environment variable) sets Pi's own `tuiMode` setting in the
isolated settings.json; Pi's `getTuiMode()` (core/settings-manager.js:987-989) reads it and pz's
Pi-profile run follows the same file.  Unset means both apps keep their default (fullscreen).
"""
import argparse
import json
import os

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=18080)
    ap.add_argument("--tui-mode", default=os.environ.get("UX_TUI_MODE", ""),
                    choices=["", "regular", "fullscreen"])
    a = ap.parse_args()
    agent = os.path.join(ROOT, ".ux-run", "pi-agent")
    work = os.path.join(ROOT, ".ux-run", "work")
    os.makedirs(agent, exist_ok=True)
    os.makedirs(work, exist_ok=True)
    os.makedirs(os.path.join(ROOT, ".ux-run", "home"), exist_ok=True)
    models = {"providers": {"stub": {
        "baseUrl": f"http://127.0.0.1:{a.port}/v1", "api": "openai-completions", "apiKey": "not-needed",
        "models": [{"id": "stub-1", "name": "Stub 1", "reasoning": True,
                    "input": ["text"], "contextWindow": 128000, "maxTokens": 8192,
                    "cost": {"input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0}},
                   {"id": "stub-2", "name": "Stub 2", "reasoning": False, "input": ["text"],
                    "contextWindow": 32000, "maxTokens": 4096,
                    "cost": {"input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0}}]}}}
    settings = {"defaultProvider": "stub", "defaultModel": "stub-1", "defaultThinkingLevel": "off",
                "lastChangelogVersion": "1.4.0", "enableInstallTelemetry": False,
                "collapseChangelog": True}
    if a.tui_mode:
        settings["tuiMode"] = a.tui_mode
    json.dump(models, open(os.path.join(agent, "models.json"), "w"), indent=2)
    json.dump(settings, open(os.path.join(agent, "settings.json"), "w"), indent=2)
    with open(os.path.join(work, "notes.txt"), "w") as f:
        f.write("".join(f"note line {i}: the quick brown fox\n" for i in range(1, 13)))
    import base64
    with open(os.path.join(work, "pic.png"), "wb") as f:
        f.write(base64.b64decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="))
    with open(os.path.join(work, "readme_demo.md"), "w") as f:
        f.write("# demo\n")
    print("agent dir:", agent, "\nwork dir:", work)


if __name__ == "__main__":
    main()
