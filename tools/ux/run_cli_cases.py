#!/usr/bin/env python3
"""Run the non-interactive CLI audit cases against pi 1.4.0 and pz.

Every case runs twice: once with the real `pi` binary and once with the pz
binary in Pi-profile mode (`--pi-profile <agent-dir>`). Both runs share the
same isolated agent dir (models.json with a custom provider), the same HOME,
and the same working directory, so the only difference is the binary.

Usage:
  python3 tools/ux/run_cli_cases.py --out artifacts/ux/cli-audit

The captures land in <out>/<case>/<pi|pz>.{out,err,code} and a summary lands
in <out>/cases.json.
"""

import argparse
import json
import os
import shutil
import signal
import subprocess
import sys
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, "..", ".."))

PI_BIN = "/home/user/.npm-global/bin/pi"
PZ_BIN = os.path.join(ROOT, "zig-out", "bin", "pz")
NODE_BIN_DIR = "/home/user/tools/node-v24.14.1-linux-x64/bin"

STUB = os.path.join(HERE, "cli_stub.py")


def models_json(port):
    return {
        "providers": {
            "stub": {
                "baseUrl": "http://127.0.0.1:%d/v1" % port,
                "api": "openai-completions",
                "apiKey": "stub-key",
                "models": [
                    {"id": "stub-chat", "name": "Stub Chat", "reasoning": True,
                     "input": ["text"], "cost": {"input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0},
                     "contextWindow": 128000, "maxTokens": 8192},
                    {"id": "stub-401", "name": "Stub 401"},
                    {"id": "stub-429", "name": "Stub 429"},
                    {"id": "stub-500", "name": "Stub 500"},
                    {"id": "stub-slow", "name": "Stub Slow"},
                ],
            }
        }
    }


# One entry per audit case. `setup` runs first (same cwd/env) and is not
# captured. `stdin` is fed to the process; `sigint_after` sends SIGINT.
CASES = [
    dict(id="01-help", argv=["--help"]),
    dict(id="02-version", argv=["--version"]),
    dict(id="03-unknown-flag", argv=["--not-a-flag"]),
    dict(id="04-missing-flag-value", argv=["--model"]),
    dict(id="05-list-models", argv=["--list-models"]),
    dict(id="06-list-models-pattern", argv=["--list-models", "stub"]),
    dict(id="07-print-mode", argv=["-p", "hi", "--model", "stub/stub-chat"]),
    dict(id="08-print-mode-no-model", argv=["-p", "hi"]),
    dict(id="09-stdin-piped", argv=[], stdin="hello from stdin\n"),
    dict(id="10-stdin-piped-with-prompt", argv=["-p", "say hi"], stdin="extra context\n"),
    dict(id="11-at-file", argv=["-p", "@notes.txt", "--model", "stub/stub-chat"]),
    dict(id="12-at-file-missing", argv=["-p", "@missing.txt", "--model", "stub/stub-chat"]),
    dict(id="13-mode-json", argv=["--mode", "json", "hi", "--model", "stub/stub-chat"]),
    dict(id="14-mode-rpc", argv=["--mode", "rpc", "--model", "stub/stub-chat"],
         stdin='{"id":"1","type":"prompt","message":"hi"}\n'),
    dict(id="15-model-unknown", argv=["-p", "hi", "--model", "nosuchmodel"]),
    dict(id="16-model-provider-id", argv=["-p", "hi", "--model", "stub/stub-chat"]),
    dict(id="17-thinking-off", argv=["-p", "hi", "--model", "stub/stub-chat", "--thinking", "off"]),
    dict(id="18-thinking-low", argv=["-p", "hi", "--model", "stub/stub-chat", "--thinking", "low"]),
    dict(id="19-thinking-high", argv=["-p", "hi", "--model", "stub/stub-chat", "--thinking", "high"]),
    dict(id="20-thinking-bogus", argv=["-p", "hi", "--model", "stub/stub-chat", "--thinking", "bogus"]),
    dict(id="21-continue", argv=["-c", "--model", "stub/stub-chat"],
         setup=["-p", "first turn", "--model", "stub/stub-chat"]),
    dict(id="22-resume-picker", argv=["-r", "--model", "stub/stub-chat"],
         setup=["-p", "first turn", "--model", "stub/stub-chat"]),
    dict(id="23-session-by-path", argv=["--session", "SESSION_FILE", "--model", "stub/stub-chat"],
         setup=["-p", "first turn", "--model", "stub/stub-chat"]),
    dict(id="24-no-session", argv=["-p", "hi", "--model", "stub/stub-chat", "--no-session"]),
    dict(id="25-no-models-no-auth", argv=["-p", "hi"], agent="empty"),
    dict(id="26-http-401", argv=["-p", "hi", "--model", "stub/stub-401"]),
    dict(id="27-http-429", argv=["-p", "hi", "--model", "stub/stub-429"]),
    dict(id="28-http-500", argv=["-p", "hi", "--model", "stub/stub-500"]),
    dict(id="29-sigint-during-print", argv=["-p", "hi", "--model", "stub/stub-slow"], sigint_after=2.0),
]


def start_stub(log_path):
    proc = subprocess.Popen(
        [sys.executable, STUB, "--port", "0", "--log", log_path],
        stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
    )
    line = proc.stdout.readline().strip()
    if not line.startswith("PORT "):
        raise SystemExit("stub did not start: %r" % line)
    return proc, int(line.split()[1])


def build_env(home, agent_dir):
    env = dict(os.environ)
    env["HOME"] = home
    env["PI_CODING_AGENT_DIR"] = agent_dir
    env["PATH"] = NODE_BIN_DIR + os.pathsep + env.get("PATH", "")
    env["TERM"] = "dumb"
    env["NO_COLOR"] = "1"
    env["CI"] = "1"
    env.pop("OPENAI_API_KEY", None)
    env.pop("ANTHROPIC_API_KEY", None)
    return env


def run_case(binary, case, sandbox, agent_dir, out_dir):
    work = os.path.join(sandbox, "work", binary)
    os.makedirs(work, exist_ok=True)
    with open(os.path.join(work, "notes.txt"), "w", encoding="utf-8") as handle:
        handle.write("note line one\nnote line two\n")

    env = build_env(os.path.join(sandbox, "home"), agent_dir)

    if binary == "pi":
        argv = list(case["argv"])
    else:
        argv = ["--pi-profile", agent_dir] + list(case["argv"])

    # The session-by-path case needs the file the setup run wrote.
    def expand(items, hint):
        out = []
        for item in items:
            if item == "SESSION_FILE":
                out.append(hint or "")
            else:
                out.append(item)
        return out

    setup = case.get("setup")
    if setup:
        run_process(binary, expand(setup, None), env, work, out_dir, None, 120, None)

    hint = find_session_file(sandbox, binary)
    return run_process(binary, expand(argv, hint), env, work, out_dir, case.get("stdin"),
                       case.get("timeout", 60), case.get("sigint_after"))


def run_process(binary, argv, env, cwd, out_dir, stdin_text, timeout, sigint_after):
    case_dir = out_dir
    os.makedirs(case_dir, exist_ok=True)
    exe = PI_BIN if binary == "pi" else PZ_BIN
    # A pipe, not a file: pi reads a regular file on stdin as a stream and
    # dies with EBADF, which is its own bug and not what a shell pipe does.
    stdin_pipe = None
    if stdin_text is not None:
        stdin_pipe = subprocess.PIPE
    proc = subprocess.Popen(
        [exe] + list(argv), cwd=cwd, env=env,
        stdin=stdin_pipe if stdin_pipe is not None else subprocess.DEVNULL,
        stdout=subprocess.PIPE, stderr=subprocess.PIPE,
    )
    if stdin_pipe is not None:
        try:
            proc.stdin.write(stdin_text.encode())
            proc.stdin.flush()
            proc.stdin.close()
        except (BrokenPipeError, OSError):
            pass

    out_chunks = []
    err_chunks = []
    out_thread = threading.Thread(target=lambda: out_chunks.append(proc.stdout.read()))
    err_thread = threading.Thread(target=lambda: err_chunks.append(proc.stderr.read()))
    out_thread.start()
    err_thread.start()

    signalled = False
    started = time.time()
    code = None
    try:
        if sigint_after:
            time.sleep(sigint_after)
            if proc.poll() is None:
                proc.send_signal(signal.SIGINT)
                signalled = True
        code = proc.wait(timeout=timeout)
    except subprocess.TimeoutExpired:
        proc.kill()
        code = proc.wait()
    out_thread.join(timeout=10)
    err_thread.join(timeout=10)
    out = out_chunks[0] if out_chunks else b""
    err = err_chunks[0] if err_chunks else b""
    with open(os.path.join(case_dir, binary + ".out"), "wb") as handle:
        handle.write(out)
    with open(os.path.join(case_dir, binary + ".err"), "wb") as handle:
        handle.write(err)
    with open(os.path.join(case_dir, binary + ".code"), "w", encoding="utf-8") as handle:
        handle.write("%d\n" % code)
    return {
        "argv": argv,
        "exit": code,
        "stdout": out.decode("utf-8", "replace"),
        "stderr": err.decode("utf-8", "replace"),
        "seconds": round(time.time() - started, 2),
        "signalled": signalled,
    }


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--out", default=os.path.join(ROOT, "artifacts", "ux", "cli-audit"))
    parser.add_argument("--only", default=None, help="run one case id")
    args = parser.parse_args()

    out_root = os.path.abspath(args.out)
    os.makedirs(out_root, exist_ok=True)
    sandbox = os.path.join(out_root, "sandbox")
    if os.path.isdir(sandbox):
        shutil.rmtree(sandbox)
    os.makedirs(os.path.join(sandbox, "home"), exist_ok=True)
    os.makedirs(os.path.join(sandbox, "work"), exist_ok=True)

    stub_log = os.path.join(out_root, "stub-requests.log")
    stub, port = start_stub(stub_log)

    agents = {}
    for binary in ("pi", "pz"):
        agent_dir = os.path.join(sandbox, "agent-" + binary)
        os.makedirs(agent_dir, exist_ok=True)
        with open(os.path.join(agent_dir, "models.json"), "w", encoding="utf-8") as handle:
            json.dump(models_json(port), handle, indent=2)
        agents[binary] = agent_dir
    empty_agent = os.path.join(sandbox, "agent-empty")
    os.makedirs(empty_agent, exist_ok=True)

    summary = []
    try:
        for case in CASES:
            if args.only and case["id"] != args.only:
                continue
            entry = {"id": case["id"], "argv": case["argv"]}
            for binary in ("pi", "pz"):
                case_dir = os.path.join(out_root, case["id"], binary)
                chosen_agent = empty_agent if case.get("agent") == "empty" else agents[binary]
                entry[binary] = run_case(binary, case, sandbox, chosen_agent, case_dir)
            summary.append(entry)
            print("== %s" % case["id"], flush=True)
            for binary in ("pi", "pz"):
                got = entry[binary]
                print("  %-3s exit=%s stdout=%dB stderr=%dB" % (
                    binary, got["exit"], len(got["stdout"]), len(got["stderr"])), flush=True)
    finally:
        stub.terminate()

    with open(os.path.join(out_root, "cases.json"), "w", encoding="utf-8") as handle:
        json.dump(summary, handle, indent=2)
    print("wrote %s" % os.path.join(out_root, "cases.json"))


def find_session_file(sandbox, binary):
    """The newest session file a previous run wrote, for --session <path>."""
    roots = [
        os.path.join(sandbox, "agent-" + binary, "sessions"),
        os.path.join(sandbox, "work", binary, ".pi", "sessions"),
        os.path.join(sandbox, "work", binary, ".pz", "sessions"),
        os.path.join(sandbox, "work", binary, ".pi", "agent", "sessions"),
    ]
    newest = None
    newest_time = 0
    for root in roots:
        for dirpath, _dirnames, filenames in os.walk(root):
            for name in filenames:
                if not name.endswith(".json"):
                    continue
                path = os.path.join(dirpath, name)
                try:
                    stamp = os.path.getmtime(path)
                except OSError:
                    continue
                if stamp >= newest_time:
                    newest_time = stamp
                    newest = path
    return newest


if __name__ == "__main__":
    main()
