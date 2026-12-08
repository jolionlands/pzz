"""Exercise live Pi-profile settings on Windows: python settings-conpty.py path/to/pz.exe."""

import importlib.util
import json
import os
import re
import sys
import tempfile
from contextlib import contextmanager
from pathlib import Path

spec = importlib.util.spec_from_file_location("conpty", Path(__file__).with_name("w1-ctrlp-conpty.py"))
conpty = importlib.util.module_from_spec(spec)
spec.loader.exec_module(conpty)


@contextmanager
def launch(exe, profile):
    root = str(profile.parent)
    env = {k: v for k, v in os.environ.items() if not k.startswith(("PI_", "PZ_", "HUB_"))}
    env.update(HOME=root, USERPROFILE=root, PI_CODING_AGENT_DIR=str(profile),
               PI_SKIP_VERSION_CHECK="1", PI_TELEMETRY="0", TERM="xterm-256color")
    args = ["--pi-profile", str(profile), "--no-session", "--no-mcp", "--no-skills",
            "--no-context-files", "--model", "fixture/stub"]
    pty = conpty.Pty(exe, args, root, env)
    try:
        assert pty.probe(lambda s: "stub" in s.text(), 10), "editor did not appear"
        yield pty
    finally:
        pty.send(b"\x1b")
        pty.settle(.12)
        pty.send(b"/quit\r")
        if not pty.exited(3):
            conpty.TerminateProcess(pty.proc, 1)
        pty.close()
        conpty.CloseHandle(pty.proc)


def filtered_row(pty, query, label):
    search = re.compile(r"^\s*│?\s*>\s*" + re.escape(query) + r"\b")
    return pty.probe(lambda s: any(search.match(line) for line in s.lines())
                     and label in s.text() and "Auto-compact" not in s.text(), 3)


def setting_row(pty, query, label):
    pty.send(f"/settings {query}\r".encode())
    assert filtered_row(pty, query, label), f"/settings {query} did not filter to {label}"


def leave_settings(pty):
    pty.send(b"\x1b")
    def in_editor(screen):
        text = screen.text()
        return "Type to search" not in text and "→ " not in text and "stub" in text
    assert pty.probe(in_editor, 3), "Esc did not return to the editor"


def cursor_visible(pty):
    pty.settle(.15)
    # ConPTY publishes DECTCEM changes while it draws. Its final mode is the
    # cursor the user sees, including frames that transiently hide it.
    modes = re.findall(rb"\x1b\[\?25([hl])", pty.log)
    assert modes, "terminal did not receive any hardware cursor visibility state"
    return modes[-1] == b"h"


def paste_filter(pty):
    pty.send(b"/settings\r")
    assert pty.probe(lambda s: "Auto-compact" in s.text(), 3), "plain settings list did not open"
    pty.send(b"zzzzz")
    assert pty.probe(lambda s: "No matching settings" in s.text(), 3)
    pty.send(b"\r")
    pty.send(b"\x7f" * 5)
    assert pty.probe(lambda s: "Auto-compact" in s.text(), 3), "Enter dismissed the empty picker"
    pty.send(b"\x1b[200~cursor\x1b[201~")
    assert filtered_row(pty, "cursor", "Show hardware cursor"), "paste did not enter the settings search"
    leave_settings(pty)
    marker = "composer-check"
    pty.send(marker.encode())
    assert pty.probe(lambda s: marker in s.text(), 3), "composer did not regain focus"
    assert all("cursor" not in row.lower() for row in pty.screen.lines() if marker in row), "paste leaked into the composer"
    pty.send(b"\x7f" * len(marker))


def has_scrollbar(screen):
    return any(row[-1] == "┃" for row in screen.grid)


def fullscreen_scrollbar(exe, profile):
    settings = profile / "settings.json"
    settings.write_text(json.dumps({"tuiMode": "fullscreen", "fullscreenScrollbar": "hidden"}), encoding="utf-8")
    with launch(exe, profile) as pty:
        assert not has_scrollbar(pty.screen), "hidden scrollbar appeared at startup"
        setting_row(pty, "scrollbar", "Fullscreen scrollbar")
        for expected in ("auto", "always"):
            pty.send(b"\r")
            assert pty.probe(lambda s: any("Fullscreen scrollbar" in row and expected in row
                                           for row in s.lines()), 3), f"scrollbar did not change to {expected}"
        leave_settings(pty)
        assert pty.probe(has_scrollbar, 3), "always scrollbar did not appear in the viewport"
        assert json.loads(settings.read_text(encoding="utf-8"))["fullscreenScrollbar"] == "always"
    with launch(exe, profile) as pty:
        assert pty.probe(has_scrollbar, 3), "relaunch did not apply the saved fullscreen scrollbar"
        setting_row(pty, "scrollbar", "Fullscreen scrollbar")
        pty.send(b"\r")
        assert pty.probe(lambda s: any("Fullscreen scrollbar" in row and "hidden" in row for row in s.lines()), 3)
        leave_settings(pty)
        assert pty.probe(lambda s: not has_scrollbar(s), 3), "hidden scrollbar is still visible"
    print("PASS: fullscreen scrollbar appears and disappears immediately and survives relaunch")


def exercise(exe, profile):
    settings = profile / "settings.json"
    initial = json.dumps({"theme": "dark", "showHardwareCursor": False, "tuiMode": "regular"})
    settings.write_text(initial, encoding="utf-8")
    with launch(exe, profile) as pty:
        assert not cursor_visible(pty), "fixture cursor did not start hidden"
        setting_row(pty, "theme", "Theme")
        leave_settings(pty)
        paste_filter(pty)
        assert settings.read_text(encoding="utf-8") == initial, "opening and dismissing the selector edited the profile"
        setting_row(pty, "cursor", "Show hardware cursor")
        pty.send(b"\r")
        assert pty.probe(lambda s: any("Show hardware cursor" in row and "true" in row for row in s.lines()), 3), (
            "Enter did not change the selected cursor row"
        )
        assert json.loads(settings.read_text(encoding="utf-8"))["showHardwareCursor"] is True
        leave_settings(pty)
        assert cursor_visible(pty), "cursor is still hidden after applying Show hardware cursor"
    with launch(exe, profile) as pty:
        assert cursor_visible(pty), "relaunch did not apply the saved hardware cursor setting"
        setting_row(pty, "cursor", "Show hardware cursor")
        pty.send(b"\r")
        assert pty.probe(lambda s: any("Show hardware cursor" in row and "false" in row for row in s.lines()), 3)
        leave_settings(pty)
        assert not cursor_visible(pty), "cursor is still visible after switching the setting off"
    print("PASS: prefiltered settings, paste search, Esc without edits, live hardware cursor and persistence")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="pz-settings-") as tmp:
        profile = Path(tmp) / "profile"
        profile.mkdir()
        provider = {"baseUrl": "http://127.0.0.1:1/v1", "api": "openai-completions", "apiKey": "fixture",
                    "models": [{"id": "stub", "name": "stub", "contextWindow": 128000, "maxTokens": 1024}]}
        (profile / "models.json").write_text(json.dumps({"providers": {"fixture": provider}}), encoding="utf-8")
        exe = str(Path(sys.argv[1]).resolve())
        exercise(exe, profile)
        fullscreen_scrollbar(exe, profile)
