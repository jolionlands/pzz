#!/usr/bin/env python3
"""ConPTY smoke for the W4-A session slice (Windows only).

Drives the real pz binary inside a pseudo console (CreatePseudoConsole, the
harness of the W1-E Ctrl+P smoke) and checks the session lifecycle from the
keyboard and from the command line:

  * OPT-09 -- `--resume` opens the interactive session picker and `--continue`
    takes the most recent session without a picker,
  * CLI2-04 -- `--fork` next to `--continue` is refused, the run stops,
  * CLI2-05 -- a `--session-id` that is not a session id is refused,
  * SLASH-04 -- `/tree` shows the fork of a session as a branch, and Ctrl+Left
    folds the branch away.

The model is a local provider command, so the run needs no network.

Usage: python w4-session-conpty.py <pz.exe>
Exit 0 only when every check passes.
"""
import importlib.util
import os
import shutil
import subprocess
import sys
import tempfile

# The harness is imported, not run: keep its byte code out of the tree.
sys.dont_write_bytecode = True

COLS, ROWS = 100, 32
PROXY_VARS = ("HTTP_PROXY", "http_proxy", "HTTPS_PROXY", "https_proxy",
              "ALL_PROXY", "all_proxy", "NO_PROXY", "no_proxy")

# A session log of pz: a prompt and the answer.
SESSION = ('{"version":1,"at_ms":1,"data":{"prompt":{"text":"%s"}}}\n'
           '{"version":1,"at_ms":2,"data":{"text":{"text":"ok"}}}\n')
# A session log of a fork: the parent id is in the log.
FORK = ('{"version":1,"at_ms":3,"parent":"100","data":{"noop":{}}}\n'
        '{"version":1,"at_ms":4,"data":{"prompt":{"text":"%s"}}}\n')


def load_harness():
    """The ConPTY harness of the W1-E Ctrl+P smoke."""
    here = os.path.dirname(os.path.abspath(__file__))
    path = os.path.join(here, "w1-ctrlp-conpty.py")
    spec = importlib.util.spec_from_file_location("w1_conpty", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


H = load_harness()


def provider_cmd():
    """A provider command that answers with a fixed text."""
    return "printf 'text:ok\\n'; printf 'stop:done\\n'"


def make_env(home):
    env = dict(os.environ)
    for name in PROXY_VARS:
        env.pop(name, None)
    env.update({"HOME": home, "USERPROFILE": home, "TERM": "xterm-256color",
                "COLUMNS": str(COLS), "LINES": str(ROWS),
                "PZ_SKIP_VERSION_CHECK": "1"})
    return env


def write(path, data):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as fh:
        fh.write(data)


def make_root(prefix):
    """A home with two sessions: a root and a fork of it."""
    root = tempfile.mkdtemp(prefix=prefix)
    home = os.path.join(root, "home")
    cwd = os.path.join(root, "cwd")
    sessions = os.path.join(cwd, ".pz", "sessions")
    os.makedirs(sessions, exist_ok=True)
    os.makedirs(cwd, exist_ok=True)
    write(os.path.join(sessions, "100.jsonl"), SESSION % "root question")
    write(os.path.join(sessions, "200.jsonl"), FORK % "fork question")
    return root, home, cwd


def scenario_picker(exe, ok):
    """OPT-09: `--resume` opens the picker, `--continue` does not."""
    root, home, cwd = make_root("pz-conpty-resume-")
    try:
        env = make_env(home)
        argv = ["--no-config", "--provider-cmd", provider_cmd()]

        pty = H.Pty(exe, argv + ["--resume"], cwd, env)
        try:
            opened = pty.wait_until(lambda s: "Resume Session" in s.text(), 20,
                                    "--resume opens the session picker")
            ok &= opened
            if not opened:
                H.dump(pty.screen, "--resume, the session picker never opened")
            pty.send(b"\x03\x03")
            pty.settle(1)
        finally:
            pty.pump()
            pty.close()
            H.CloseHandle(pty.proc)

        pty = H.Pty(exe, argv + ["--continue"], cwd, env)
        try:
            # `--continue` takes the most recent session: the run comes up
            # and the picker is not on the screen.
            started = pty.wait_until(lambda s: "Resume Session" not in s.text()
                                     and len(s.text().strip()) > 0, 20,
                                     "--continue comes up without the picker")
            ok &= started
            if not started:
                H.dump(pty.screen, "--continue, no editor drawn")
            else:
                plain = "Resume Session" not in pty.screen.text()
                ok &= plain
                if not plain:
                    H.dump(pty.screen, "--continue, the picker opened anyway")
            pty.send(b"\x03\x03")
            pty.settle(1)
        finally:
            pty.pump()
            pty.close()
            H.CloseHandle(pty.proc)
    finally:
        shutil.rmtree(root, ignore_errors=True)
    return ok


def scenario_tree(exe, ok):
    """SLASH-04: `/tree` shows the fork, and Ctrl+Left folds it away."""
    root, home, cwd = make_root("pz-conpty-tree-")
    try:
        env = make_env(home)
        argv = ["--no-config", "--provider-cmd", provider_cmd()]
        pty = H.Pty(exe, argv, cwd, env)
        try:
            started = pty.wait_until(lambda s: "drop files" in s.text(), 20,
                                     "the editor is drawn")
            ok &= started
            if not started:
                H.dump(pty.screen, "the editor was never drawn")
                return ok

            pty.send(b"/tree")
            pty.settle(1.0)
            pty.send(b"\r")
            pty.settle(1.5)
            opened = pty.wait_until(lambda s: "Session Tree" in s.text(), 10,
                                    "/tree opens the session tree")
            if not opened:
                # The first Enter can be eaten by the command palette.
                pty.send(b"\r")
                pty.settle(1.5)
                opened = pty.wait_until(lambda s: "Session Tree" in s.text(), 10,
                                        "/tree opens the session tree")
            ok &= opened
            if not opened:
                H.dump(pty.screen, "/tree, the tree never opened")
                return ok

            both = "root question" in pty.screen.text() and "fork question" in pty.screen.text()
            ok &= both
            if not both:
                H.dump(pty.screen, "/tree, the fork is not a branch of the tree")

            # Ctrl+Left folds the branch of the selected node away.
            pty.send(b"\x1b[1;5D")
            pty.settle(1.5)
            folded = "fork question" not in pty.screen.text()
            ok &= folded
            if not folded:
                H.dump(pty.screen, "Ctrl+Left, the branch was not folded")

            pty.send(b"\x03\x03")
            pty.settle(1)
        finally:
            pty.pump()
            pty.close()
            H.CloseHandle(pty.proc)
    finally:
        shutil.rmtree(root, ignore_errors=True)
    return ok


def scenario_flags(exe, ok):
    """CLI2-04 and CLI2-05: the conflicting session flags are refused."""
    root, home, cwd = make_root("pz-conpty-flags-")
    try:
        env = make_env(home)
        env["PZ_SESSION_DIR"] = os.path.join(home, ".pz", "sessions")
        base = [exe, "--no-config", "--provider-cmd", provider_cmd()]

        cases = [
            (["--fork", "100", "--continue"], "ForkSessionConflict"),
            (["--fork", "100", "--no-session"], "ForkSessionConflict"),
            (["--session-id", "new-1", "--continue"], "SessionIdConflict"),
            (["--session-id", "-bad"], "InvalidSessionId"),
        ]
        for argv, needle in cases:
            proc = subprocess.run(base + argv, cwd=cwd, env=env,
                                  capture_output=True, text=True, timeout=60)
            failed = proc.returncode != 0 and needle in (proc.stdout + proc.stderr)
            ok &= failed
            if not failed:
                print("FAIL: %s was not refused (exit %s)" % (" ".join(argv), proc.returncode))
                print((proc.stdout + proc.stderr)[:800])
    finally:
        shutil.rmtree(root, ignore_errors=True)
    return ok


def main(argv):
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    if not argv or not os.path.isfile(argv[0]):
        print("usage: w4-session-conpty.py <pz.exe>")
        return 2
    exe = os.path.abspath(argv[0])

    ok = True
    ok = scenario_flags(exe, ok)
    ok = scenario_picker(exe, ok)
    ok = scenario_tree(exe, ok)

    print("RESULT %s" % ("PASS" if ok else "FAIL"))
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
