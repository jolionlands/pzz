"""Measure steady send-to-render latency and check typed bursts across resizes on Windows."""
import argparse
import importlib.util
import json
import math
import os
from pathlib import Path
import statistics
import sys
import tempfile
import time

sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("resize", Path(__file__).with_name("resize-conpty.py"))
resize = importlib.util.module_from_spec(spec)
spec.loader.exec_module(resize)


def draft(screen, expected):
    rows = screen.lines()
    rule = "\u2500" * 8
    return any(rule in a and b.strip() == expected and rule in c for a, b, c in zip(rows, rows[1:], rows[2:]))


def rendered(pty, expected, mark_read=None, timeout=5):
    deadline = time.perf_counter() + timeout
    while True:
        pty.pump()
        if mark_read is not None:
            mark_read()
        if draft(pty.screen, expected):
            return time.perf_counter()
        if pty.exited(0) or time.perf_counter() > deadline:
            raise AssertionError(f"Draft {expected!r} missing:\n{pty.screen.text()}")
        time.sleep(.0005)


def measure(exe, mode, root, flags, env, diagnostics):
    pty = resize.live.conpty.Pty(exe, flags + ["--tui-mode", mode], root, env)
    try:
        rendered(pty, "", timeout=45)
        pty.settle(1)
        text = ""
        samples = []
        read_samples = []
        post_read = []
        trace = Path(env["TEMP"], "pz-input-trace.log") if diagnostics else None
        for i, ch in enumerate("abcdefghijklmnopqrstuvwxyz0123456789"):
            # Vary inter-key spacing independently of renderer and input poll timing.
            time.sleep((17 + (i * 13) % 47) / 1000)
            pty.pump()
            text += ch
            previous = trace.stat().st_size if trace and trace.exists() else 0
            arrival = None

            def mark_read():
                nonlocal arrival
                if arrival is None and trace.exists() and trace.stat().st_size > previous:
                    with trace.open("rb") as stream:
                        stream.seek(previous)
                        recent = stream.read()
                    if b"ReadConsoleW completed units=" in recent or b"ReadFile ret rc=1 n=" in recent:
                        arrival = time.perf_counter()

            start = time.perf_counter()
            pty.send(ch.encode("ascii"))
            echo = rendered(pty, text, mark_read if diagnostics else None)
            samples.append((echo - start) * 1000)
            if diagnostics:
                assert arrival is not None, "No PZ input-read trace for the rendered character"
                read_samples.append((arrival - start) * 1000)
                post_read.append((echo - arrival) * 1000)

        fragments = [f"-{index:02}" for index in range(20)]
        start = time.perf_counter()
        for i, part in enumerate(fragments):
            if i % 4 == 0:
                pty.resize(41 if i % 8 == 0 else 109, 19 if i % 8 == 0 else 31)
            pty.send(part.encode("ascii"))
            time.sleep(.003)
        pty.resize(130, 32)
        resized = time.perf_counter()
        expected = text + "".join(fragments)
        end = rendered(pty, expected)
        # Confirm the editor's cursor is really at the end of the preserved draft.
        pty.send(b"\x1b[D!")
        rendered(pty, expected[:-1] + "!" + expected[-1])
        print(json.dumps(dict(mode=mode, samples=len(samples), p50_ms=round(statistics.median(samples), 2),
                              p95_ms=round(sorted(samples)[math.ceil(len(samples)*.95)-1], 2),
                              max_ms=round(max(samples), 2), burst_ms=round((end-start)*1000, 2),
                              after_final_resize_ms=round((end-resized)*1000, 2),
                              draft_chars=len(expected), samples_ms=[round(n, 2) for n in samples],
                              **({"send_to_read_p50_ms": round(statistics.median(read_samples), 2),
                                  "read_to_render_p50_ms": round(statistics.median(post_read), 2)}
                                 if diagnostics else {}))), flush=True)
    finally:
        if not pty.exited(0):
            pty.send(b"\x03")
            time.sleep(.08)
            pty.send(b"\x03")
            if not pty.exited(4):
                resize.live.conpty.TerminateProcess(pty.proc, 1)
        pty.close()
        for handle in (pty.in_write, pty.reader.handle, pty.proc):
            resize.live.conpty.CloseHandle(handle)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("exe", type=Path)
    parser.add_argument("--profile", type=Path, help="measure an existing Pi profile with MCP enabled")
    parser.add_argument("--cwd", type=Path)
    parser.add_argument("--trace-input", action="store_true", help="time the release binary's console-read trace")
    options = parser.parse_args()
    if sys.version_info < (3, 11):
        parser.error("use Python 3.11+ on Windows for high-resolution sleep (py -3.12)")
    with tempfile.TemporaryDirectory(prefix="pz-typing-") as root:
        command = str(options.exe.resolve(strict=True))
        if options.exe.suffix.lower() == ".ps1":
            if options.profile:
                parser.error("the PowerShell launcher selects its own profile")
            flags = ["-NoLogo", "-NoProfile", "-File", command, "--no-session"]
            command = str(Path(os.environ["SystemRoot"], "System32/WindowsPowerShell/v1.0/powershell.exe"))
            env = dict(os.environ)
        elif options.profile:
            profile = str(options.profile.resolve(strict=True))
            env = dict(os.environ, PI_CODING_AGENT_DIR=profile, PI_SKIP_VERSION_CHECK="1", PI_TELEMETRY="0",
                       PZ_SKIP_VERSION_CHECK="1")
            flags = ["--pi-profile", profile, "--no-session"]
        else:
            flags, env = resize.setup(root, 9)
            flags += ["--offline"]
        for layout in ("regular", "fullscreen"):
            if options.trace_input:
                trace_dir = Path(root, "trace-" + layout)
                trace_dir.mkdir()
                env.update(PZ_INPUT_DEBUG="1", TEMP=str(trace_dir), TMP=str(trace_dir))
            measure(command, layout, str(options.cwd.resolve() if options.cwd else root),
                    flags, env, options.trace_input)
