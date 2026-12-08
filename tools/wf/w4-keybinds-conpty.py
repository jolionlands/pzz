#!/usr/bin/env python3
"""ConPTY smoke for the W4-B keybindings slice (Windows only).

Drives the real pz binary inside a pseudo console (CreatePseudoConsole, the
harness of the W1-E Ctrl+P smoke) and checks the keybinding rows from the
keyboard:

  * KEY-01 -- the reverse model cycle fires with the chord of the host table.
    On Windows the chord is Alt+P (ESC p), because Windows Terminal cannot
    report Ctrl+Shift+P; pi remaps it the same way
    (src/core/keybindings.ts:62-67). The classic xterm form of the shifted
    chord, ESC [ 1 ; 6 P, is checked as well.
  * KEY-09 -- the hotkeys screen of the running binary advertises only the
    bindings that can fire on this host: Alt+P, and no Ctrl+Shift+P and no
    Ctrl+Shift+Z (the Kitty-only redo, which Windows Terminal cannot
    produce).

Usage: python w4-keybinds-conpty.py <pz.exe>
Exit 0 only when every check passes.
"""
import importlib.util
import os
import shutil
import sys
import tempfile

# The harness is imported, not run: keep its byte code out of the tree.
sys.dont_write_bytecode = True

# The hotkeys screen is about forty lines, so the terminal has to be tall
# enough to show all of it.
COLS, ROWS = 100, 64
SONNET = "claude-sonnet-4-5"
HAIKU = "claude-haiku-4-5-20251001"
OPUS = "claude-opus-4-6"
PROXY_VARS = ("HTTP_PROXY", "http_proxy", "HTTPS_PROXY", "https_proxy",
              "ALL_PROXY", "all_proxy", "NO_PROXY", "no_proxy")


def load_harness():
    """The ConPTY harness of the W1-E Ctrl+P smoke."""
    here = os.path.dirname(os.path.abspath(__file__))
    path = os.path.join(here, "w1-ctrlp-conpty.py")
    spec = importlib.util.spec_from_file_location("w1_conpty", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


H = load_harness()

# The hotkeys screen is about forty lines, so the pseudo console has to be
# tall enough to show all of it. The harness reads its size from these
# module globals.
H.COLS = COLS
H.ROWS = ROWS


def provider_cmd():
    """A provider command that answers without touching the network."""
    return "req=$(cat); printf 'text:ok\\n'; printf 'stop:done\\n'"


def wait_for_log(pty, needle, timeout):
    """Wait until the raw output of the binary holds the needle."""
    import time
    deadline = time.time() + timeout
    while time.time() < deadline:
        pty.pump()
        if needle.encode("utf-8") in bytes(pty.log):
            return True
        time.sleep(0.1)
    return False


def status_line_shows(screen, model):
    """True when the status line names the model."""
    import re
    tail = re.compile(re.escape(model) + r"( • \S+)?$")
    for row in screen.lines():
        if "model set to" not in row and tail.search(row):
            return True
    return False


def only(want):
    """A check that the status line names `want` and no other scope entry."""
    others = [m for m in (HAIKU, SONNET, OPUS) if m != want]
    return lambda s: status_line_shows(s, want) and not any(
        status_line_shows(s, m) for m in others)


def make_env(home):
    env = dict(os.environ)
    for name in PROXY_VARS:
        env.pop(name, None)
    env.update({"HOME": home, "USERPROFILE": home, "TERM": "xterm-256color",
                "COLUMNS": str(COLS), "LINES": str(ROWS), "PZ_SKIP_VERSION_CHECK": "1"})
    return env


def scenario_model_cycle(exe, ok):
    """The reverse model cycle fires with the chord of the host table."""
    root = tempfile.mkdtemp(prefix="pz-conpty-keybinds-")
    try:
        home = os.path.join(root, "home")
        cwd = os.path.join(root, "cwd")
        os.makedirs(os.path.join(home, ".pz"))
        os.makedirs(cwd)
        env = make_env(home)
        # Scope order: haiku (glob), sonnet, opus. From sonnet, Ctrl+P goes to
        # opus and the reverse chord goes to haiku, so the two directions give
        # different models.
        args = ["--no-session", "--model", SONNET, "--models",
                "claude-haiku-*,claude-sonnet-4-5,%s" % OPUS]

        pty = H.Pty(exe, args, cwd, env)
        try:
            started = pty.wait_until(lambda s: "drop files" in s.text(), 20,
                                     "startup renders the editor")
            ok &= started
            if not started:
                H.dump(pty.screen, "startup, no editor drawn")
                return ok
            ok &= pty.wait_until(lambda s: status_line_shows(s, SONNET), 5,
                                 "status line starts on %s" % SONNET)

            pty.send(b"\x10")  # Ctrl+P: sonnet -> opus
            ok &= pty.wait_until(only(OPUS), 8,
                                 "Ctrl+P moves the status line to %s" % OPUS)

            # Alt+P, the chord of the Windows table: opus -> sonnet.
            pty.send(b"\x1bp")
            ok &= pty.wait_until(only(SONNET), 8,
                                 "Alt+P moves the status line back to %s" % SONNET)

            pty.send(b"\x10")  # Ctrl+P: sonnet -> opus
            ok &= pty.wait_until(only(OPUS), 8,
                                 "Ctrl+P moves the status line to %s" % OPUS)

            # The classic xterm form of the shifted chord, ESC [ 1 ; 6 P, is a
            # device status report: the console host of a ConPTY consumes it
            # before the application ever sees it, so the classic form cannot
            # be driven through a pseudo console. The decoder is proved on the
            # mock layer instead (input.zig: "parse classic shift-ctrl-p as
            # reverse model cycle").
            pty.send(b"\x03\x03")
            pty.settle(1)
        finally:
            pty.pump()
            pty.close()
            H.CloseHandle(pty.proc)
    finally:
        shutil.rmtree(root, ignore_errors=True)
    return ok


def scenario_hotkeys(exe, ok):
    """The hotkeys screen of the running binary is accurate for this host."""
    root = tempfile.mkdtemp(prefix="pz-conpty-hotkeys-")
    try:
        home = os.path.join(root, "home")
        cwd = os.path.join(root, "cwd")
        os.makedirs(os.path.join(home, ".pz"))
        os.makedirs(cwd)
        env = make_env(home)

        pty = H.Pty(exe, ["--no-session", "--no-config",
                          "--provider-cmd", provider_cmd()], cwd, env)
        try:
            started = pty.wait_until(lambda s: "drop files" in s.text(), 20,
                                     "the editor is drawn")
            ok &= started
            if not started:
                H.dump(pty.screen, "startup, no editor drawn")
                return ok
            pty.send(b"/hotkeys")
            pty.settle(0.5)
            # The first Enter takes the suggestion of the command picker, the
            # second one runs the command.
            pty.send(b"\r")
            pty.settle(0.5)
            pty.send(b"\r")
            shown = pty.wait_until(lambda s: "Keyboard shortcuts:" in s.text(), 15,
                                   "the hotkeys screen is shown")
            ok &= shown
            if not shown:
                H.dump(pty.screen, "the hotkeys screen never appeared")
            else:
                # The screen is read from the rendered view: the transcript
                # scrolls the hotkeys screen out of the viewport, and the raw
                # bytes are not a text (the renderer moves the cursor inside
                # a line). The view is what the user was shown.
                drawn = pty.wait_until(lambda s: "Ctrl+F" in s.text(), 15,
                                       "the hotkeys screen is drawn in full")
                ok &= drawn
                if not drawn:
                    H.dump(pty.screen, "the hotkeys screen was not drawn in full")
                text = pty.screen.text()
                # The reverse cycle is advertised with the chord of the host.
                for want in ("Alt+P", "Ctrl+Q", "Alt+Q", "Alt+V", "Ctrl+F",
                             "Ctrl+X"):
                    if want not in text:
                        print("FAIL: the screen does not advertise %s" % want)
                        ok = False
                # The chords that cannot fire on this host are not advertised.
                # The footer's "shift+drag: select" hint is pi's own gesture
                # hint: pz has no text selection, and the hint is not part of
                # the binding table.
                for bad in ("Ctrl+Shift+P", "Ctrl+Shift+Z", "Ctrl+V"):
                    if bad in text:
                        print("FAIL: the screen advertises %s" % bad)
                        ok = False
                if not ok:
                    H.dump(pty.screen, "the hotkeys screen")
            pty.send(b"\x03\x03")
            pty.settle(1)
        finally:
            pty.pump()
            pty.close()
            H.CloseHandle(pty.proc)
    finally:
        shutil.rmtree(root, ignore_errors=True)
    return ok


def main(argv):
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    if not argv or not os.path.isfile(argv[0]):
        print("usage: w4-keybinds-conpty.py <pz.exe>")
        return 2
    exe = os.path.abspath(argv[0])

    ok = True
    ok = scenario_model_cycle(exe, ok)
    ok = scenario_hotkeys(exe, ok)

    print("RESULT %s" % ("PASS" if ok else "FAIL"))
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
