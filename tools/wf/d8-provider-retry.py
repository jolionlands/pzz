#!/usr/bin/env python3
"""Offline D8 startup matrix against an exact application executable.

Windows TUI uses the separately pinned, read-only A1F real ConPTY driver.
An optional deterministic sync executable may be supplied separately; this
driver never labels redirected stdin as TUI. No builds or real credentials.
"""
import argparse
import hashlib
import http.server
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import threading
import time

ACK = "D8ACK"
PROMPT = "d8 isolated startup probe"
MODEL, PROVIDER = "d8-model", "d8-loopback"
UNSUPPORTED = "UnsupportedPiProviderRetries"
INVALID = "InvalidPiProviderRetrySettings"


def require(value, message):
    if not value:
        raise AssertionError(message)


def save(path, value):
    path.write_text(json.dumps(value, indent=2) + "\n", encoding="utf-8")


def budget(value):
    return {"retry": {"provider": {"maxRetries": value}}}


class Server(http.server.ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self, directory):
        self.lock = threading.Lock()
        self.accepted = 0
        self.records = []
        self.errors = []
        self.directory = directory
        super().__init__(("127.0.0.1", 0), Handler)

    def get_request(self):
        connection, address = super().get_request()
        with self.lock:
            self.accepted += 1
        connection.settimeout(4)
        return connection, address

    def snapshot(self):
        with self.lock:
            return dict(accepted_sockets=self.accepted, http_requests=len(self.records), errors=list(self.errors))

    def handle_error(self, *_):
        with self.lock:
            self.errors.append("HTTP handler exception")


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        try:
            size = int(self.headers.get("Content-Length", "0"))
            require(self.path == "/v1/chat/completions", "unexpected endpoint: " + self.path)
            require(0 < size <= 1024 * 1024, "invalid request length")
            raw = self.rfile.read(size)
            require(len(raw) == size, "short HTTP body")
            body = json.loads(raw)
            with self.server.lock:
                self.server.records.append(body)
                ordinal = len(self.server.records)
            (self.server.directory / ("request-%d.json" % ordinal)).write_bytes(raw)
            chunks = [dict(id="d8", object="chat.completion.chunk", created=0, model=MODEL,
                           choices=[dict(index=0, delta=dict(role="assistant", content=ACK), finish_reason=None)]),
                      dict(id="d8", object="chat.completion.chunk", created=0, model=MODEL,
                           choices=[dict(index=0, delta={}, finish_reason="stop")])]
            payload = ("".join("data: " + json.dumps(c) + "\n\n" for c in chunks) + "data: [DONE]\n\n").encode()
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
            self.server.errors.append("unexpected GET: " + self.path)
        self.send_error(405)


def scenarios():
    yield dict(name="profile-positive", profile=budget(1), error=UNSUPPORTED)
    yield dict(name="global-positive", global_settings=budget(1), error=UNSUPPORTED)
    yield dict(name="project-positive", project=budget(1), error=UNSUPPORTED)
    yield dict(name="explicit-positive", explicit=budget(1), error=UNSUPPORTED)
    yield dict(name="profile-fraction", profile=budget(0.5), error=INVALID)
    yield dict(name="negative-fraction", profile=budget(-0.5), error=INVALID)
    yield dict(name="wrong-leaf", profile=budget("SECRET_MUST_NOT_BE_ECHOED"), error=INVALID)
    yield dict(name="wrong-container", profile={"retry": []}, error=INVALID)
    yield dict(name="outer-disabled", profile={"retry": {"enabled": False, "maxRetries": 0, "provider": {"maxRetries": 2}}}, error=UNSUPPORTED)
    yield dict(name="timeout-preserves-positive", profile=budget(1), project={"retry": {"provider": {"timeoutMs": 7}}}, error=UNSUPPORTED)
    yield dict(name="config-off-profile-positive", profile=budget(1), global_settings=budget(0), flags=["--no-config"], error=UNSUPPORTED)
    yield dict(name="missing-settings")
    yield dict(name="absent-retry", profile={})
    yield dict(name="absent-provider", profile={"retry": {}})
    yield dict(name="absent-leaf", profile={"retry": {"provider": {}}})
    yield dict(name="null-leaf", profile=budget(None))
    yield dict(name="zero", profile=budget(0))
    yield dict(name="negative-zero", profile_raw='{"retry":{"provider":{"maxRetries":-0}}}')
    yield dict(name="negative", profile=budget(-1))
    yield dict(name="positive-overflow", profile_raw='{"retry":{"provider":{"maxRetries":1e309}}}', error=UNSUPPORTED)
    yield dict(name="negative-overflow", profile_raw='{"retry":{"provider":{"maxRetries":-1e309}}}')
    yield dict(name="underflow", profile_raw='{"retry":{"provider":{"maxRetries":1e-999}}}')
    yield dict(name="higher-zero", profile=budget(2), global_settings=budget(2), project=budget(0))
    yield dict(name="higher-null-leaf", profile=budget(2), project=budget(None))
    yield dict(name="higher-null-provider", profile=budget(2), project={"retry": {"provider": None}})
    yield dict(name="higher-null-retry", profile=budget(2), project={"retry": None})
    yield dict(name="wrong-lower-shadowed", profile=budget("SECRET_MUST_NOT_BE_ECHOED"), project=budget(0))
    yield dict(name="config-off-native-scope", global_settings=budget(2), project=budget(2), flags=["--no-config"])
    yield dict(name="native-positive", native=True, global_settings=budget(2))
    yield dict(name="native-fraction", native=True, global_settings=budget(0.5))
    yield dict(name="native-wrong-type", native=True, global_settings=budget("SECRET_MUST_NOT_BE_ECHOED"))
    yield dict(name="malformed-profile", profile_raw="{", error="InvalidJson")
    yield dict(name="duplicate-profile", profile_raw='{"retry":{},"retry":null}', error="DuplicateKey")
    yield dict(name="overbound-profile", profile_raw=" " * (4 * 1024 * 1024 + 1), error="TooLarge")


def environment(root):
    windows = os.environ.get("SystemRoot", r"C:\Windows")
    return {"SystemRoot": windows, "WINDIR": windows, "PATH": str(Path(windows) / "System32"),
            "COMSPEC": str(Path(windows) / "System32/cmd.exe"), "HOME": str(root / "home"),
            "USERPROFILE": str(root / "home"), "APPDATA": str(root / "appdata"),
            "LOCALAPPDATA": str(root / "localappdata"), "TEMP": str(root / "tmp"), "TMP": str(root / "tmp"),
            "TERM": "xterm-256color", "COLUMNS": "100", "LINES": "32", "PZ_SKIP_VERSION_CHECK": "1",
            "PI_OFFLINE": "1", "PZ_OFFLINE": "1", "NO_PROXY": "127.0.0.1,localhost", "no_proxy": "127.0.0.1,localhost"}


def case(exe, H, entry, fixture, root, rpc_queued=True):
    root.mkdir(parents=True, exist_ok=False)
    for path in ("home/.pz", "profile", "project/.pz", "appdata", "localappdata", "tmp"):
        (root / path).mkdir(parents=True, exist_ok=True)
    server = Server(root)
    thread = threading.Thread(target=server.serve_forever, kwargs=dict(poll_interval=0.02), daemon=True)
    thread.start()
    child = pty = None
    record = dict(entry=entry, fixture=fixture["name"], executable=str(exe), rpc_queued=rpc_queued, passed=False)
    try:
        models = {"providers": {PROVIDER: dict(api="openai-completions", baseUrl="http://127.0.0.1:%d/v1" % server.server_port,
                  apiKey="d8-local-dummy", models=[dict(id=MODEL, name=MODEL, reasoning=False, input=["text"], contextWindow=32768, maxTokens=1024)])}}
        for path in (root / "profile/models.json", root / "home/.pz/models.json"):
            save(path, models)
        for key, path in (("profile", "profile/settings.json"), ("global_settings", "home/.pz/settings.json"),
                          ("project", "project/.pz/settings.json"), ("explicit", "project/selected.json")):
            if key in fixture:
                save(root / path, fixture[key])
        if "profile_raw" in fixture:
            (root / "profile/settings.json").write_text(fixture["profile_raw"], encoding="utf-8")
        args = [] if fixture.get("native") else ["--pi-profile", str(root / "profile")]
        args += ["--offline", "--no-session", "--no-tools", "--no-skills", "--no-extensions", "--no-themes",
                 "--no-context-files", "--no-prompt-templates", "--provider", PROVIDER, "--model", MODEL]
        if "explicit" in fixture:
            args += ["--config", "selected.json"]
        args += fixture.get("flags", [])
        args += ["--mode", "tui" if entry.startswith("tui-") else entry]
        if entry in ("print", "json"):
            args += [PROMPT]
        record.update(args=args, cwd=str(root / "project"), environment=environment(root))
        if entry.startswith("tui-"):
            require(H is not None, "real ConPTY required")
            pty = H.Pty(str(exe), args, str(root / "project"), environment(root))

            def wait(predicate, label, seconds=15):
                deadline = time.monotonic() + seconds
                while time.monotonic() < deadline:
                    pty.pump()
                    if predicate():
                        return
                    require(not pty.exited(0), "child exited waiting for " + label)
                    time.sleep(0.02)
                raise AssertionError("timeout waiting for " + label)

            if fixture.get("error"):
                deadline = time.monotonic() + 15
                while not pty.exited(0) and time.monotonic() < deadline:
                    pty.pump()
                    time.sleep(0.02)
                require(pty.exited(0), "startup refusal did not exit")
            else:
                if entry == "tui-sync":
                    # Sync intentionally keeps cooked console input. Unlike live,
                    # it does not change the console output code page, so UTF-8
                    # border/indicator glyphs may wrap on an OEM console. Require
                    # the ASCII model in the frame. The separately hash-pinned
                    # executable has one runtime call with live=false. ConPTY can
                    # coalesce its earlier selector line with the first redraw.
                    wait(lambda: MODEL in pty.screen.text(), "deterministic sync selected model")
                    record["selector"] = "source-pinned existing TuiHooks.live=false; console input retained"
                    record["startup_selector_line_captured"] = b"TuiHooks.live=false" in pty.reader.raw
                else:
                    wait(lambda: H.status_line_shows(pty.screen, MODEL), "selected model and TUI editor")
                (root / "startup-screen.txt").write_text(pty.screen.text(), encoding="utf-8")
                require(server.snapshot()["http_requests"] == 0, "request before actual keyboard input")
                pty.send(PROMPT.encode())
                pty.settle(0.1)
                pty.send(b"\r")
                wait(lambda: ACK in pty.screen.text(), "actual keyboard turn ACK")
                (root / "ack-screen.txt").write_text(pty.screen.text(), encoding="utf-8")
                pty.send(b"/quit")
                pty.settle(0.1)
                pty.send(b"\r")
                deadline = time.monotonic() + 10
                while not pty.exited(0) and time.monotonic() < deadline:
                    pty.pump()
                    time.sleep(0.02)
                require(pty.exited(0), "TUI quit did not exit")
            pty.settle(0.1)
            code = H.exit_code(pty)
            stdout, stderr = bytes(pty.reader.raw), b""
            (root / "terminal-screen.txt").write_text(pty.screen.text(), encoding="utf-8")
            record["terminal"] = "real ConPTY; actual text and Enter for allowed control"
        else:
            stdin = b""
            if entry == "rpc" and rpc_queued:
                stdin = (json.dumps(dict(cmd="prompt", text=PROMPT)) + "\n" + json.dumps(dict(cmd="quit")) + "\n").encode()
            child = subprocess.Popen([str(exe)] + args, cwd=root / "project", env=environment(root), stdin=subprocess.PIPE,
                                     stdout=subprocess.PIPE, stderr=subprocess.PIPE, creationflags=subprocess.CREATE_NO_WINDOW)
            stdout, stderr = child.communicate(stdin, timeout=20)
            code = child.returncode
        (root / "stdout.raw").write_bytes(stdout)
        (root / "stderr.raw").write_bytes(stderr)
        # Keep the listener alive through actual child exit and a bounded drain.
        time.sleep(0.15)
        counters = server.snapshot()
        record.update(returncode=code, counters=counters)
        require(not counters["errors"], "loopback server errors: " + repr(counters["errors"]))
        expected = 0 if fixture.get("error") else 1
        require(counters["accepted_sockets"] == expected, "accepted socket count mismatch")
        require(counters["http_requests"] == expected, "HTTP request count mismatch")
        combined = (stdout + stderr).decode("utf-8", "replace")
        if fixture.get("error"):
            require(code == 1, "startup refusal exit must be 1")
            require("error code: " + fixture["error"] in combined, "wrong named startup error")
            require(ACK not in combined, "assistant output during startup refusal")
            require("SECRET_MUST_NOT_BE_ECHOED" not in combined, "settings value leaked")
            if not entry.startswith("tui-"):
                require(stdout == b"", "startup refusal fabricated stdout protocol/output")
        else:
            require(code == 0, "allowed control exit must be 0")
            require(ACK in combined, "allowed control must reach real one-turn ACK")
            require(UNSUPPORTED not in combined and INVALID not in combined, "allowed control refused")
        record["passed"] = True
    except Exception as exc:
        record["failure"] = repr(exc)
        record["counters"] = server.snapshot()
        raise
    finally:
        if child is not None and child.poll() is None:
            child.kill()
            child.wait()
        if pty is not None:
            (root / "stdout.raw").write_bytes(bytes(pty.reader.raw))
            (root / "terminal-screen.txt").write_text(pty.screen.text(), encoding="utf-8")
            pty.close()
        server.shutdown()
        server.server_close()
        thread.join()
        save(root / "result.json", record)
    return record


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("exe", type=Path)
    ap.add_argument("--conpty", type=Path, required=True, help="pinned read-only A1F a1f-profile-conpty.py")
    ap.add_argument("--tui-sync-exe", type=Path)
    ap.add_argument("--output-dir", type=Path, required=True)
    ap.add_argument("--entries", default="print,json,tui-live,rpc")
    ap.add_argument("--cases", default="", help="comma separated names; empty selects all")
    args = ap.parse_args()
    args.output_dir.mkdir(parents=True, exist_ok=False)
    require(hashlib.sha256(args.conpty.read_bytes()).hexdigest() == "0772818cccadca7d0021e38a9a366e1354caa3c9721516c5f98879808c465743", "A1F driver identity mismatch")
    sibling = args.conpty.with_name("w1-ctrlp-conpty.py")
    require(hashlib.sha256(sibling.read_bytes()).hexdigest() == "52624f5e0adfaf185d177552615dda25baa1bfc5498ad87837d470af9683bd1c", "ConPTY helper identity mismatch")
    spec = importlib.util.spec_from_file_location("d8_readonly_a1f", args.conpty.resolve())
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    job = module.contain_worker()
    require(bool(job), "child containment job missing")
    H = module.load_harness()
    result = dict(executable=str(args.exe.resolve()), executable_sha256=hashlib.sha256(args.exe.read_bytes()).hexdigest(),
                  conpty_sha256=hashlib.sha256(args.conpty.read_bytes()).hexdigest(),
                  conpty_helper_sha256=hashlib.sha256(sibling.read_bytes()).hexdigest(),
                  entries=args.entries.split(","), cases=[], passed=False)
    if args.tui_sync_exe:
        result["tui_sync_executable"] = str(args.tui_sync_exe.resolve())
        result["tui_sync_executable_sha256"] = hashlib.sha256(args.tui_sync_exe.read_bytes()).hexdigest()
    selected = args.cases.split(",") if args.cases else None
    try:
        fixtures = [c for c in scenarios() if selected is None or c["name"] in selected]
        require(bool(fixtures), "no fixtures selected")
        for entry in result["entries"]:
            require(entry in ("print", "json", "tui-live", "tui-sync", "rpc"), "unknown entry")
            exe = args.exe.resolve()
            if entry == "tui-sync":
                require(args.tui_sync_exe is not None, "sync requires explicit deterministic-selector executable")
                exe = args.tui_sync_exe.resolve()
            for fixture in fixtures:
                modes = (False, True) if entry == "rpc" and fixture.get("error") else (True,)
                for queued in modes:
                    name = entry + "-" + fixture["name"] + ("-queued" if entry == "rpc" and queued else "")
                    row = case(exe, H, entry, fixture, args.output_dir / name, queued)
                    result["cases"].append(row)
                    print("PASS", name, row["counters"], flush=True)
        result["passed"] = True
    finally:
        save(args.output_dir / "summary.json", result)


if __name__ == "__main__":
    main()
