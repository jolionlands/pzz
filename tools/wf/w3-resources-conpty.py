#!/usr/bin/env python3
"""ConPTY smoke for the W3-B resources slice (Windows only).

Drives the real pz binary inside a pseudo console (CreatePseudoConsole, the
harness of the W1-E Ctrl+P smoke) and checks the resource rows from the
keyboard:

  * CTX-07 / CLI2-06 -- a theme of the user theme directory and a light and
    dark pair are both accepted, and the TUI comes up in them,
  * TUI2-03 / CTX-08 -- a prompt template of the project prompt directory is
    a `/name` command, and the model receives the expanded text,
  * TUI2-04 / CTX2-02 -- a skill is a `/skill:<name>` command, and the model
    receives the body of the skill.

The model is a local provider command: it reads the request and answers with
`text:PROMPT-EXPANDED=yes` when the request holds the text the command
expanded to. The answer is on the screen, so the screen is the evidence.

Usage: python w3-resources-conpty.py <pz.exe>
Exit 0 only when every check passes.
"""
import importlib.util
import os
import shutil
import sys
import tempfile

# The harness is imported, not run: keep its byte code out of the tree.
sys.dont_write_bytecode = True

COLS, ROWS = 100, 32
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


def provider_cmd(needle):
    """A provider command that reports whether the request holds `needle`.

    The command runs through a shell (bash on Windows), so it uses single
    quotes only: a double quote would be eaten by the argument quoting.
    """
    return ("req=$(cat); case $req in *'%s'*) printf 'text:PROMPT-EXPANDED=yes\\n' ;; "
            "*) printf 'text:PROMPT-EXPANDED=no\\n' ;; esac; printf 'stop:done\\n'" % needle)


def make_env(home):
    env = dict(os.environ)
    for name in PROXY_VARS:
        env.pop(name, None)
    env.update({"HOME": home, "USERPROFILE": home, "TERM": "xterm-256color",
                "COLUMNS": str(COLS), "LINES": str(ROWS), "PZ_SKIP_VERSION_CHECK": "1"})
    return env


def write(path, data):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as fh:
        fh.write(data)


def scenario_theme(exe, ok):
    """A theme of the user theme directory, and a light and dark pair."""
    root = tempfile.mkdtemp(prefix="pz-conpty-theme-")
    try:
        home = os.path.join(root, "home")
        cwd = os.path.join(root, "cwd")
        os.makedirs(os.path.join(home, ".pz", "themes"))
        os.makedirs(cwd)
        write(os.path.join(home, ".pz", "themes", "mine.json"),
              '{"name":"mine","colors":{"accent":"#112233","userMessageBg":"#112233"}}')
        env = make_env(home)

        # The theme of the user theme directory: a name that resolves to
        # nothing stops the run, so the editor on the screen is the proof.
        pty = H.Pty(exe, ["--no-session", "--no-config", "--use-theme", "mine"], cwd, env)
        try:
            started = pty.wait_until(lambda s: "drop files" in s.text(), 20,
                                     "the user theme directory theme is used")
            ok &= started
            if not started:
                H.dump(pty.screen, "user theme, no editor drawn")
            pty.send(b"\x03\x03")
            pty.settle(1)
        finally:
            pty.pump()
            pty.close()
            H.CloseHandle(pty.proc)

        # The light and dark pair: one value, two themes.
        pty = H.Pty(exe, ["--no-session", "--no-config", "--use-theme", "light/dark"], cwd, env)
        try:
            started = pty.wait_until(lambda s: "drop files" in s.text(), 20,
                                     "a light and dark pair is accepted")
            ok &= started
            if not started:
                H.dump(pty.screen, "light/dark pair, no editor drawn")
            pty.send(b"\x03\x03")
            pty.settle(1)
        finally:
            pty.pump()
            pty.close()
            H.CloseHandle(pty.proc)
    finally:
        shutil.rmtree(root, ignore_errors=True)
    return ok


def scenario_command(exe, ok, label, setup, typed, needle):
    """A resource command, typed at the keyboard, reaches the model expanded."""
    root = tempfile.mkdtemp(prefix="pz-conpty-cmd-")
    try:
        home = os.path.join(root, "home")
        cwd = os.path.join(root, "cwd")
        os.makedirs(os.path.join(home, ".pz"))
        os.makedirs(cwd)
        setup(home, cwd)
        env = make_env(home)

        argv = ["--no-session", "--no-config", "--provider-cmd", provider_cmd(needle)]
        pty = H.Pty(exe, argv, cwd, env)
        try:
            started = pty.wait_until(lambda s: "drop files" in s.text(), 20,
                                     "the editor is drawn")
            ok &= started
            if not started:
                H.dump(pty.screen, "%s, no editor drawn" % label)
                return ok
            pty.send(typed.encode("utf-8"))
            pty.settle(0.5)
            pty.send(b"\r")
            found = pty.wait_until(lambda s: "PROMPT-EXPANDED=yes" in s.text(), 25,
                                   "%s reaches the model expanded" % label)
            ok &= found
            if not found:
                H.dump(pty.screen, "%s, the expanded text never reached the model" % label)
            pty.send(b"\x03\x03")
            pty.settle(1)
        finally:
            pty.pump()
            pty.close()
            H.CloseHandle(pty.proc)
    finally:
        shutil.rmtree(root, ignore_errors=True)
    return ok


def setup_template(home, cwd):
    write(os.path.join(cwd, ".pz", "prompts", "review.md"),
          "---\ndescription: Review a change\n---\nReview $1 with $@\n")


def setup_skill(home, cwd):
    write(os.path.join(cwd, ".pz", "skills", "mine", "SKILL.md"),
          "---\nname: mine\ndescription: The mine skill\n---\nThe body of the mine skill.\n")


def main(argv):
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    if not argv or not os.path.isfile(argv[0]):
        print("usage: w3-resources-conpty.py <pz.exe>")
        return 2
    exe = os.path.abspath(argv[0])

    ok = True
    ok = scenario_theme(exe, ok)
    ok = scenario_command(exe, ok, "a prompt template", setup_template,
                          "/review a b", "Review a with a b")
    ok = scenario_command(exe, ok, "a skill", setup_skill,
                          "/skill:mine", "The body of the mine skill.")

    print("RESULT %s" % ("PASS" if ok else "FAIL"))
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
