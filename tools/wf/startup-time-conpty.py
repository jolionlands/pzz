"""Measure Windows PZ startup through its rendered composer. Pass --profile
and --cwd for an installed profile, or omit --profile for a small local fixture.
Pass two executables to alternate their run order within each round. To measure
the normal PowerShell launcher with MCP enabled, pass pz.ps1 in place of an exe.
"""
import argparse
import importlib.util
import json
import os
from pathlib import Path
import statistics
import sys
import tempfile
import time
import uuid

sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("pty_driver", Path(__file__).with_name("w1-ctrlp-conpty.py"))
pty_driver = importlib.util.module_from_spec(spec)
spec.loader.exec_module(pty_driver)


def composer(screen, text):
    # The empty editor has top and bottom rules. Match typed text between
    # those same rules so console echo and an earlier header cannot pass.
    rows = screen.lines()
    rule = "\u2500" * 8
    return any(rule in above and text in line and rule in below
               for above, line, below in zip(rows, rows[1:], rows[2:]))


def wait_for(pty, predicate, timeout):
    until = time.perf_counter() + timeout
    while time.perf_counter() < until:
        pty.pump()
        if predicate(pty.screen):
            return time.perf_counter()
        if pty.exited(0):
            raise RuntimeError("PZ exited before the composer checkpoint")
        time.sleep(.005)
    raise TimeoutError("PZ did not reach the composer checkpoint")


def measure(exe, cwd, args, env, timeout):
    marker = "probe" + uuid.uuid4().hex[:8]
    pty = pty_driver.Pty(str(exe), args, str(cwd), env)
    start = pty.launch_time
    spawned = time.perf_counter()
    try:
        ready = wait_for(pty, lambda s: composer(s, ""), timeout)
        pty.send(marker.encode("ascii"))
        echo = wait_for(pty, lambda s: composer(s, marker), timeout)
        # Neither the marker nor a command is submitted to the model.
        pty.send(b"\x03")
        time.sleep(.08)
        pty.send(b"\x03")
        if not pty.exited(8) or pty_driver.exit_code(pty) != 0:
            raise RuntimeError("PZ did not exit cleanly")
    finally:
        if not pty.exited(0):
            pty_driver.TerminateProcess(pty.proc, 1)
        pty.close()
        for handle in (pty.in_write, pty.reader.handle, pty.proc):
            pty_driver.CloseHandle(handle)
    return {key: round(seconds * 1000, 1) for key, seconds in (
        ("spawn_ms", spawned - start), ("composer_ms", ready - start),
        ("input_ms", echo - start), ("echo_ms", echo - ready))}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("exe", type=Path, nargs="+")
    parser.add_argument("--profile", type=Path)
    parser.add_argument("--cwd", type=Path)
    parser.add_argument("--rounds", type=int, default=3)
    parser.add_argument("--timeout", type=float, default=45)
    opts = parser.parse_args()
    if opts.rounds < 1 or opts.timeout <= 0:
        parser.error("rounds and timeout must be positive")
    launchers = [p.suffix.lower() == ".ps1" for p in opts.exe]
    if any(launchers) and (not all(launchers) or opts.profile):
        parser.error("measure launchers separately; each launcher selects its own profile")
    with tempfile.TemporaryDirectory(prefix="pz-startup-") as tmp:
        args = ["--no-session", "--no-mcp"]
        env = dict(os.environ, PI_SKIP_VERSION_CHECK="1", PZ_SKIP_VERSION_CHECK="1", PI_TELEMETRY="0")
        if all(launchers):
            cwd = (opts.cwd or Path.cwd()).resolve()
            commands = [(Path(os.environ["SystemRoot"]) / "System32/WindowsPowerShell/v1.0/powershell.exe",
                         ["-NoLogo", "-NoProfile", "-File", str(p.resolve()), "--no-session"]) for p in opts.exe]
            env = dict(os.environ)
        elif opts.profile:
            if not opts.profile.is_dir():
                parser.error("profile directory does not exist")
            profile = opts.profile.resolve()
            cwd = (opts.cwd or Path.cwd()).resolve()
        else:
            profile = Path(tmp, "profile")
            profile.mkdir()
            provider = {"baseUrl": "http://127.0.0.1:9/v1", "api": "openai-completions", "apiKey": "fixture",
                        "models": [{"id": "stub", "name": "stub", "contextWindow": 32000, "maxTokens": 1024}]}
            (profile / "models.json").write_text(json.dumps({"providers": {"fixture": provider}}), encoding="utf-8")
            args.extend(["--offline", "--model", "fixture/stub", "--no-context-files", "--no-skills"])
            env.update(HOME=tmp, USERPROFILE=tmp, APPDATA=tmp, LOCALAPPDATA=tmp)
            cwd = (opts.cwd or Path(tmp)).resolve()
        if not all(launchers):
            env["PI_CODING_AGENT_DIR"] = str(profile)
            args += ["--pi-profile", str(profile)]
            commands = [(p.resolve(), args) for p in opts.exe]
        samples = [[] for _ in opts.exe]
        for trial in range(opts.rounds):
            order = range(len(opts.exe)) if trial % 2 == 0 else reversed(range(len(opts.exe)))
            for i in order:
                exe, run_args = commands[i]
                result = measure(exe, cwd, run_args, env, opts.timeout)
                print(json.dumps(dict(binary=i + 1, trial=trial + 1, **result)), flush=True)
                samples[i].append(result)
        for i, rows in enumerate(samples):
            print(json.dumps(dict(binary=i + 1, median={k: statistics.median(r[k] for r in rows) for k in rows[0]})))


if __name__ == "__main__":
    main()
