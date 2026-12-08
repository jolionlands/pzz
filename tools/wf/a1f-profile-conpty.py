#!/usr/bin/env python3
r"""Offline A1F qualification through real Windows ConPTY, not test hooks.

Usage: python tools/wf/a1f-profile-conpty.py C:\exact\pz.exe --output-dir C:\runs\a1f-pty
Requires Windows 10+ ConPTY, Python 3 stdlib, and sibling w1-ctrlp-conpty.py.
No builds, shells, packages, real profiles, credentials, or public endpoints.
Each case has a 75s parent watchdog and a kill-on-close job containing its worker
and pz. Exit 0 requires all four cases, clean pz exits, and retained evidence.
"""
import argparse
import ctypes
import ctypes.wintypes as wt
import hashlib
import html
import http.server
import importlib.util
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import threading
import time

sys.dont_write_bytecode = True
CASES = ("missing", "malformed", "overbound", "readable")
MODEL, PROVIDER = "a1f-model", "a1f-loopback"
SKILL = "a1f-probe"
BODY = "A1F_DISCOVERY_BODY_MUST_NOT_BE_SENT_ON_FAILURE"
COMMAND = "/skill:a1f-probe  original args"
MAX_CAPTURE = 8 * 1024 * 1024


def require(condition, message):
    if not condition:
        raise AssertionError(message)


def save_json(path, data):
    path.write_text(json.dumps(data, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")


def load_harness():
    path = Path(__file__).with_name("w1-ctrlp-conpty.py")
    spec = importlib.util.spec_from_file_location("a1f_w1_conpty", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)

    class BoundedReader(module.Reader):
        def __init__(self, handle):
            super().__init__(handle)
            self.overflow = False

        def run(self):
            buf = ctypes.create_string_buffer(65536)
            got = wt.DWORD()
            while module.ReadFile(self.handle, ctypes.addressof(buf), len(buf), ctypes.byref(got), None) and got.value:
                with self.lock:
                    chunk = buf.raw[:got.value]
                    room = max(0, MAX_CAPTURE - len(self.raw))
                    self.overflow |= len(chunk) > room
                    self.raw += chunk[:room]
                    self.pending += chunk[:room]
            self.eof = True

    # Replace only the imported module's reader, never the existing harness file.
    module.Reader = BoundedReader
    return module


def contain_worker():
    """Worker joins a kill-on-close job BEFORE spawning anything (Win10+ nesting)."""
    k = ctypes.WinDLL("kernel32", use_last_error=True)

    class Basic(ctypes.Structure):
        _fields_ = [("process_time", ctypes.c_longlong), ("job_time", ctypes.c_longlong),
                    ("flags", wt.DWORD), ("min_ws", ctypes.c_size_t), ("max_ws", ctypes.c_size_t),
                    ("active", wt.DWORD), ("affinity", ctypes.c_size_t),
                    ("priority", wt.DWORD), ("scheduling", wt.DWORD)]

    class IO(ctypes.Structure):
        _fields_ = [(name, ctypes.c_ulonglong) for name in
                    ("read_ops", "write_ops", "other_ops", "read_bytes", "write_bytes", "other_bytes")]

    class Extended(ctypes.Structure):
        _fields_ = [("basic", Basic), ("io", IO), ("process_memory", ctypes.c_size_t),
                    ("job_memory", ctypes.c_size_t), ("peak_process", ctypes.c_size_t),
                    ("peak_job", ctypes.c_size_t)]

    k.CreateJobObjectW.argtypes = [ctypes.c_void_p, wt.LPCWSTR]
    k.CreateJobObjectW.restype = wt.HANDLE
    k.SetInformationJobObject.argtypes = [wt.HANDLE, ctypes.c_int, ctypes.c_void_p, wt.DWORD]
    k.AssignProcessToJobObject.argtypes = [wt.HANDLE, wt.HANDLE]
    k.GetCurrentProcess.restype = wt.HANDLE
    job = k.CreateJobObjectW(None, None)
    if not job:
        raise ctypes.WinError(ctypes.get_last_error())
    limits = Extended()
    limits.basic.flags = 0x2000  # JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
    if not k.SetInformationJobObject(job, 9, ctypes.byref(limits), ctypes.sizeof(limits)):
        raise ctypes.WinError(ctypes.get_last_error())
    if not k.AssignProcessToJobObject(job, k.GetCurrentProcess()):
        raise ctypes.WinError(ctypes.get_last_error())
    # Deliberately retained until worker process exit. Closing now kills this worker.
    return job


class Mock(http.server.ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = False

    def __init__(self, directory):
        super().__init__(("127.0.0.1", 0), Handler)
        self.directory = directory
        self.records = []
        self.errors = []
        self.lock = threading.Lock()

    def snapshot(self):
        with self.lock:
            return list(self.records), list(self.errors)


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_):
        pass

    def do_POST(self):
        try:
            self.connection.settimeout(4)
            size = int(self.headers.get("Content-Length", "0"))
            require(self.path == "/v1/chat/completions", "unexpected mock route: " + self.path)
            require(0 < size <= 1024 * 1024, "missing or excessive request Content-Length")
            raw = self.rfile.read(size)
            require(len(raw) == size, "short request")
            body = json.loads(raw)
            with self.server.lock:
                require(len(self.server.records) < 2, "more than two provider requests")
                self.server.records.append(body)
                ordinal = len(self.server.records)
                (self.server.directory / ("request-%d.json" % ordinal)).write_bytes(raw)
            # Alphanumeric ACK: Markdown rendering must not consume delimiter
            # characters before the exact same token is checked in screen cells.
            delta = {"id": "a1f-local", "object": "chat.completion.chunk", "created": 0,
                     "model": MODEL, "choices": [{"index": 0, "delta": {
                         "role": "assistant", "content": "A1FACK%d" % ordinal}, "finish_reason": None}]}
            finish = {"id": "a1f-local", "object": "chat.completion.chunk", "created": 0,
                      "model": MODEL, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]}
            payload = ("data: " + json.dumps(delta) + "\n\ndata: " + json.dumps(finish)
                       + "\n\ndata: [DONE]\n\n").encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Content-Length", str(len(payload)))
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(payload)
            self.wfile.flush()
            self.close_connection = True
        except Exception as exc:
            with self.server.lock:
                self.server.errors.append(repr(exc))
            self.close_connection = True

    def do_GET(self):
        with self.server.lock:
            self.server.errors.append("unexpected GET " + self.path)
        self.send_error(405)


def text_content(message):
    content = message.get("content")
    if isinstance(content, str):
        return content
    require(isinstance(content, list) and all(part.get("type") == "text" for part in content),
            "expected text-only message")
    require(len(content) == 1, "expected exactly one text part")
    return content[0]["text"]


def user_text(request):
    users = [m for m in request["messages"] if m.get("role") == "user"]
    require(bool(users), "no user message in actual provider request")
    return text_content(users[-1])


def visible(screen):
    # Reconstruct adjacent visible rows, removing only layout pad/scrollbar.
    return "".join(row.strip(" ").rstrip("\u2591\u2588").rstrip(" ") for row in screen.lines())


def pi_editor_ready(screen):
    """Pi startup, not the native-mode 'drop files' editor placeholder.

    harness.zig::Ui.draw lays out border/editor/border/footer(2) at height 32;
    panels.zig::renderFooter puts the selected model on the last row.
    All markers must coexist in reconstructed terminal cells. A subsequent
    recorded request is still required to prove actual keyboard submission.
    """
    rows = screen.lines()
    if len(rows) < 6:
        return False
    text = visible(screen)
    registered = ("[Skills]" in text and
                  "a1f-probe [global] - Isolated A1F ConPTY probe" in text)
    model = re.search(r"(?<!\S)" + re.escape(MODEL) + r"(?: • \S+)?$", rows[-1]) is not None
    borders = all(rows[index].count("─") >= screen.cols // 2 for index in (-5, -3))
    empty_editor = not rows[-4].strip()
    return registered and model and borders and empty_editor


def child_env(root, raw_home, os_home):
    # Allowlist, not a copy of the caller's credentials/proxies/provider config.
    windows = os.environ.get("SystemRoot", r"C:\Windows")
    env = {"SystemRoot": windows, "WINDIR": windows,
           "PATH": str(Path(windows) / "System32"), "COMSPEC": str(Path(windows) / "System32/cmd.exe"),
           "HOME": str(raw_home), "USERPROFILE": str(os_home),
           "APPDATA": str(root / "appdata"), "LOCALAPPDATA": str(root / "localappdata"),
           "TEMP": str(root / "tmp"), "TMP": str(root / "tmp"),
           "TERM": "xterm-256color", "COLUMNS": "100", "LINES": "32",
           "PZ_SKIP_VERSION_CHECK": "1", "PI_OFFLINE": "1", "PZ_OFFLINE": "1",
           "NO_PROXY": "127.0.0.1,localhost", "no_proxy": "127.0.0.1,localhost"}
    return env


def scenario(exe, case, directory):
    job = contain_worker()  # Held throughout this function and until process exit.
    require(bool(job), "no containment job")
    H = load_harness()
    raw_home, os_home = directory / "raw-home", directory / "os-home"
    profile, cwd = directory / "profile", directory / "project"
    for path in (raw_home, os_home, profile, cwd, directory / "appdata",
                 directory / "localappdata", directory / "tmp"):
        path.mkdir(parents=True, exist_ok=True)
    skill = raw_home / ".agents/skills/a1f-probe/SKILL.md"
    skill.parent.mkdir(parents=True)
    skill.write_text("---\nname: %s\ndescription: Isolated A1F ConPTY probe\n---\n%s\n" % (SKILL, BODY), encoding="utf-8")
    os_skill = os_home / ".agents/skills/os-only/SKILL.md"
    os_skill.parent.mkdir(parents=True)
    os_skill.write_text("---\nname: os-only\ndescription: Must not be selected\n---\nOS_ONLY_BODY\n", encoding="utf-8")
    save_json(profile / "settings.json", {"packages": [], "defaultTools": ["read"], "quietStartup": False})
    server = Mock(directory)
    thread = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True)
    thread.start()
    save_json(profile / "models.json", {"providers": {PROVIDER: {
        "api": "openai-completions", "baseUrl": "http://127.0.0.1:%d/v1" % server.server_port,
        "apiKey": "a1f-local-not-a-secret", "models": [{"id": MODEL, "name": MODEL,
        "reasoning": False, "input": ["text"], "contextWindow": 32768, "maxTokens": 1024}]}}})
    args = ["--pi-profile", str(profile), "--offline", "--no-session", "--no-extensions",
            "--no-context-files", "--no-prompt-templates", "--tools", "read",
            "--provider", PROVIDER, "--model", MODEL]
    result = {"case": case, "exe": exe, "args": args, "cwd": str(cwd),
              "raw_home": str(raw_home), "os_home": str(os_home), "pass": False}
    pty = None
    try:
        pty = H.Pty(exe, args, str(cwd), child_env(directory, raw_home, os_home))

        def wait(check, seconds, label):
            deadline = time.monotonic() + seconds
            while time.monotonic() < deadline:
                pty.pump()
                require(not pty.reader.overflow, "ConPTY capture exceeded 8 MiB")
                _, errors = server.snapshot()
                require(not errors, "mock failure: " + repr(errors))
                if check():
                    return
                require(not pty.exited(0), "pz exited while waiting for " + label)
                time.sleep(0.02)
            raise AssertionError("timeout waiting for " + label)

        def enter(line):
            # Actual editor bytes followed by actual Enter, never -p or test hooks.
            pty.send(line.encode("utf-8"))
            pty.settle(0.15)
            pty.send(b"\r")

        wait(lambda: pi_editor_ready(pty.screen), 20, "Pi skill list, model status and blank bordered editor")
        (directory / "startup-screen.txt").write_text(pty.screen.text(), encoding="utf-8")
        require(not server.snapshot()[0], "provider request arrived before keyboard discovery probe")
        enter("a1f-discovery-probe")
        wait(lambda: "A1FACK1" in visible(pty.screen), 12, "discovery probe response")
        records, _ = server.snapshot()
        require(len(records) == 1, "discovery must make exactly one request")
        require(user_text(records[0]) == "a1f-discovery-probe", "probe text changed")
        system = "\n".join(text_content(m) for m in records[0]["messages"] if m.get("role") == "system")
        require("<name>a1f-probe</name>" in system and "<name>os-only</name>" not in system,
                "discovery must select raw HOME, not synthetic OS home")
        match = re.search(r"<skill>\s*<name>a1f-probe</name>.*?<location>(.*?)</location>", system, re.S)
        require(match is not None, "no registered skill location in actual system prompt")
        location = html.unescape(match.group(1))
        require(os.path.normcase(os.path.normpath(location)) == os.path.normcase(str(skill)), "unexpected skill location")
        # core/pi_prompt.zig::appendCwd emits each cwd byte unchanged EXCEPT
        # backslash -> slash; it does not realpath or perform MSYS translation.
        expected_cwd = "Current working directory: " + str(cwd).replace("\\", "/")
        require(expected_cwd in system, "prompt did not use supplied lexical cwd")
        result["expected_prompt_cwd"] = expected_cwd
        (directory / "discovery-screen.txt").write_text(pty.screen.text(), encoding="utf-8")
        # Barrier: discovery has finished and an actual model request proved it.
        if case == "missing":
            skill.unlink()
        elif case == "malformed":
            skill.write_text("---\nname: a1f-probe\ndescription: One\ndescription: Two\n---\nCHANGED_BODY\n", encoding="utf-8")
        elif case == "overbound":
            skill.write_bytes(b"x" * (4 * 1024 * 1024 + 1))
        enter(COMMAND)
        wait(lambda: "A1FACK2" in visible(pty.screen), 12, "submitted command response")
        records, errors = server.snapshot()
        require(not errors and len(records) == 2, "expected exactly two successful local requests")
        submitted = user_text(records[1])
        shown = visible(pty.screen)
        if case == "readable":
            expected = '<skill name="%s" location="%s">\nReferences are relative to %s.\n\n%s\n</skill>\n\noriginal args' % (
                SKILL, location, os.path.dirname(location), BODY)
            require(submitted == expected, "readable control did not send exact skill expansion")
            require("skill_expansion" not in shown, "readable control displayed an expansion failure")
        else:
            cause = {"missing": "FileNotFound", "malformed": "InvalidYaml", "overbound": "StreamTooLong"}[case]
            require(submitted == COMMAND, "failure did not send byte-exact original command")
            require(BODY not in submitted and "CHANGED_BODY" not in submitted, "stale/malformed body submitted")
            require("Error (" in shown and location in shown and "skill_expansion" in shown and cause in shown,
                    "visible named diagnostic must include full path, event and cause")
        result.update({"pass": True, "submitted": submitted, "registered_location": location,
                       "request_count": len(records), "discovery_before_mutation": True})
        pty.send(b"\x03\x03")
        require(pty.exited(5), "pz did not exit after Ctrl+C")
        require(H.exit_code(pty) == 0, "pz exited nonzero: %d" % H.exit_code(pty))
    except Exception as exc:
        result.update({"pass": False, "error": repr(exc)})
    finally:
        if pty is not None:
            pty.pump()
            (directory / "screen.txt").write_text(pty.screen.text(), encoding="utf-8")
            (directory / "pty-output.bin").write_bytes(bytes(pty.log))
            if not pty.exited(0):
                H.TerminateProcess(pty.proc, 1)
                pty.exited(3)
            pty.close()  # Parent watchdog also bounds ClosePseudoConsole.
            H.CloseHandle(pty.proc)
            H.CloseHandle(pty.in_write)
            H.CloseHandle(pty.reader.handle)
        server.shutdown()
        server.server_close()
        thread.join(1)
        records, errors = server.snapshot()
        result["final_request_count"] = len(records)
        result["mock_errors"] = errors
        if errors or len(records) != 2:
            result["pass"] = False
        save_json(directory / "receipt.json", result)
    print(json.dumps(result, ensure_ascii=False), flush=True)
    return 0 if result["pass"] else 1


def sha256(path):
    digest = hashlib.sha256()
    with open(path, "rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("exe", type=Path)
    parser.add_argument("--output-dir", type=Path, required=True)
    parser.add_argument("--worker", choices=CASES, help=argparse.SUPPRESS)
    args = parser.parse_args()
    require(os.name == "nt", "Windows ConPTY is required; this is not a pipe-pair fallback")
    exe = os.path.abspath(args.exe)
    require(os.path.isfile(exe), "exact pz.exe does not exist")
    output = args.output_dir.absolute()
    if args.worker:
        return scenario(exe, args.worker, output)
    output.mkdir(parents=True, exist_ok=False)  # Never overwrite qualification evidence.
    receipt = {"exe": exe, "exe_sha256": sha256(exe), "script_sha256": sha256(__file__),
               "harness_sha256": sha256(Path(__file__).with_name("w1-ctrlp-conpty.py")),
               "python": sys.version, "cases": {}, "pass": False}
    for case in CASES:
        directory = output / case
        directory.mkdir()
        command = [sys.executable, "-I", os.path.abspath(__file__), exe, "--output-dir", str(directory), "--worker", case]
        with open(directory / "worker.log", "wb") as log:
            try:
                child = subprocess.run(command, stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT,
                                       timeout=75, creationflags=subprocess.CREATE_NO_WINDOW, check=False)
                passed = child.returncode == 0
            except subprocess.TimeoutExpired:
                passed = False
                log.write(b"\nFAIL: 75s worker watchdog (job kills pz on worker exit)\n")
        result_path = directory / "receipt.json"
        result = json.loads(result_path.read_text(encoding="utf-8")) if result_path.exists() else {"pass": False, "error": "no worker receipt"}
        passed = passed and result.get("pass") is True
        receipt["cases"][case] = {"pass": passed, "receipt": str(result_path)}
        print(("PASS " if passed else "FAIL ") + case, flush=True)
    receipt["pass"] = all(case["pass"] for case in receipt["cases"].values())
    save_json(output / "receipt.json", receipt)
    print("RESULT " + ("PASS" if receipt["pass"] else "FAIL") + " evidence=" + str(output))
    return 0 if receipt["pass"] else 1


if __name__ == "__main__":
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    raise SystemExit(main())
