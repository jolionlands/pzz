#!/usr/bin/env python3
"""Open /resume in a real pz under a PTY and measure it (Linux only).

Reports one JSON line: the time from typing `/resume` to the first frame of
the picker, to the end of its load, the process's peak RSS (VmHWM), its CPU
seconds, and optionally the same for resuming the session whose first message
carries `--resume-tag` (a 158 MB-class session of gen.py's corpus).

The run is killed when its RSS passes `--rss-cap-mb`, so a build that grows
without bound cannot take the host down; the report says so.

With `--hub-delay S` a stub hub answers the live catalog fetch S
seconds late, so the background refresh of a run on a Hub model lands
while the picker is open. The agent dir must then hold a Hub profile:
`extensions/` with the Hub extension's files, `settings.json` with
`defaultProvider` "hub", and HUB_HOME's `config/providers.json` and
`config/model_limits.json`; pz finds the hub through HUB_BASE_URL, which
this script sets to the stub.

The end of a load is the moment pz stops using the CPU (`idle`): the renderer
rewrites only the cells that change, so a header's final text never reaches
the byte stream as one string.
"""
import argparse
import fcntl
import http.server
import json
import os
import pty
import re
import select
import signal
import socketserver
import struct
import termios
import threading
import time

CLK = os.sysconf("SC_CLK_TCK")

LIVE = (
    '{"providers":[{"name":"hub01","has_key":true,"fallback":false,"default_model":"qwen3.8-27b-nvfp4",'
    '"models":["qwen4-35b-a3b"],"disabled_models":[],"models_detailed":[{"id":"qwen3.8-27b-nvfp4","context_length":131072},'
    '{"id":"qwen4-35b-a3b","context_length":524288,"reasoning":true,"tools":true}]}],"count":1}'
)


def proc_stats(pid):
    rss = hwm = 0
    try:
        with open("/proc/%d/status" % pid) as f:
            for line in f:
                if line.startswith("VmRSS:"):
                    rss = int(line.split()[1]) // 1024
                elif line.startswith("VmHWM:"):
                    hwm = int(line.split()[1]) // 1024
        with open("/proc/%d/stat" % pid) as f:
            parts = f.read().rsplit(")", 1)[1].split()
            cpu = (int(parts[11]) + int(parts[12])) / CLK
            threads = int(parts[17])
    except (FileNotFoundError, ProcessLookupError):
        return None
    return {"rss": rss, "hwm": hwm, "cpu": cpu, "threads": threads}


class Hub(http.server.BaseHTTPRequestHandler):
    delay = 0.0
    hits = []

    def do_GET(self):
        Hub.hits.append((time.monotonic(), self.path))
        if self.path.startswith("/api/router/providers"):
            time.sleep(Hub.delay)
            body = LIVE.encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        else:
            self.send_response(404)
            self.end_headers()

    def log_message(self, *a):
        pass


class Chat(http.server.BaseHTTPRequestHandler):
    """A stub OpenAI-compatible endpoint: one short streamed answer."""
    hits = []

    def do_POST(self):
        n = int(self.headers.get("Content-Length") or 0)
        self.rfile.read(n)
        Chat.hits.append(time.monotonic())
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Connection", "close")
        self.end_headers()
        chunk = '{"id":"c","object":"chat.completion.chunk","choices":[{"index":0,"delta":{"content":"ok"},"finish_reason":null}]}'
        done = '{"id":"c","object":"chat.completion.chunk","choices":[{"index":0,"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":5,"completion_tokens":1,"total_tokens":6}}'
        self.wfile.write(("data: " + chunk + BS_N + BS_N + "data: " + done + BS_N + BS_N + "data: [DONE]" + BS_N + BS_N).encode())
        self.wfile.flush()
        self.close_connection = True

    def log_message(self, *a):
        pass


BS_N = chr(10)


class Run:
    def __init__(self, args, env):
        self.args = args
        self.out = bytearray()
        self.t0 = time.monotonic()
        argv = [args.pz] + args.pz_args
        pid, fd = pty.fork()
        if pid == 0:
            os.chdir(args.cwd)
            os.execve(args.pz, argv, env)
        self.pid = pid
        self.fd = fd
        fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 120, 0, 0))
        self.peak = {"rss": 0, "hwm": 0, "cpu": 0.0, "threads": 0}
        self.killed = None
        self.samples = []

    def pump(self, secs):
        end = time.monotonic() + secs
        while True:
            left = end - time.monotonic()
            if left <= 0:
                return
            r, _, _ = select.select([self.fd], [], [], min(left, 0.05))
            if r:
                try:
                    data = os.read(self.fd, 65536)
                except OSError:
                    data = b""
                if not data:
                    raise EOFError
                self.out += data
                # The harness's terminal answers a cursor position request.
                if b"\x1b[6n" in data:
                    os.write(self.fd, b"\x1b[40;1R")
            self.sample()

    def sample(self):
        s = proc_stats(self.pid)
        if s is None:
            return
        for k in ("rss", "hwm", "threads"):
            self.peak[k] = max(self.peak[k], s[k])
        self.peak["cpu"] = s["cpu"]
        self.samples.append((round(time.monotonic() - self.t0, 2), s["rss"], round(s["cpu"], 2)))
        if s["rss"] > self.args.rss_cap_mb and self.killed is None:
            self.killed = {"at_s": round(time.monotonic() - self.t0, 2), "rss": s["rss"]}
            os.kill(self.pid, signal.SIGKILL)
            raise EOFError

    def wait_for(self, needle, since, timeout):
        end = time.monotonic() + timeout
        while time.monotonic() < end:
            if self.out.find(needle, since) >= 0:
                return time.monotonic()
            self.pump(0.05)
        return None

    def idle(self, quiet_s, timeout):
        """Until the CPU time stops moving for `quiet_s`."""
        end = time.monotonic() + timeout
        last_cpu = None
        last_move = time.monotonic()
        while time.monotonic() < end:
            self.pump(0.1)
            s = proc_stats(self.pid)
            if s is None:
                return None
            if last_cpu is None or s["cpu"] - last_cpu > 0.02:
                last_cpu = s["cpu"]
                last_move = time.monotonic()
            elif time.monotonic() - last_move >= quiet_s:
                return last_move
        return None

    def send(self, data):
        os.write(self.fd, data)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--pz", required=True)
    ap.add_argument("--cwd", required=True)
    ap.add_argument("--home", required=True)
    ap.add_argument("--label", default="run")
    ap.add_argument("--timeout", type=float, default=240.0)
    ap.add_argument("--rss-cap-mb", type=int, default=5000)
    ap.add_argument("--resume-tag", default="", help="search text of the session to resume after the load")
    ap.add_argument("--tab", action="store_true", help="also switch to the All scope and time its load")
    ap.add_argument("--hub-delay", type=float, default=-1.0, help="start a stub hub that answers this late")
    ap.add_argument("--ready", default="startup help")
    ap.add_argument("--first-turn", action="store_true", help="after the resume, send a prompt to a stub endpoint on 127.0.0.1:9 and measure the turn")
    ap.add_argument("--probe", default="", help="center | sessions | tree: send the keys of that view, time its first output and its end")
    ap.add_argument("pz_args", nargs=argparse.REMAINDER)
    args = ap.parse_args()
    if args.pz_args and args.pz_args[0] == "--":
        args.pz_args = args.pz_args[1:]

    env = {k: v for k, v in os.environ.items() if not k.startswith(("PZ_", "PI_", "HUB_"))}
    env.update({"HOME": args.home, "TERM": "xterm-256color", "COLUMNS": "120", "LINES": "40",
                "PZ_SKIP_VERSION_CHECK": "1", "PZ_NO_ANIM": "1"})
    hub = None
    if args.hub_delay >= 0:
        Hub.delay = args.hub_delay
        hub = socketserver.ThreadingTCPServer(("127.0.0.1", 0), Hub)
        hub.daemon_threads = True
        threading.Thread(target=hub.serve_forever, daemon=True).start()
        base = "http://127.0.0.1:%d/v1" % hub.server_address[1]
        env.update({"HUB_HOME": os.path.join(args.home, "hub"), "HUB_BASE_URL": base,
                    "HUB_MCP_TOKEN": "hubcat-fake-hub-token-0123456789"})
        cache = {"schema": 1, "base_url": base, "fetched_at_ms": 1, "models": 2}
        os.makedirs(os.path.join(args.home, ".pz"), exist_ok=True)
        with open(os.path.join(args.home, ".pz", "hub-catalog.json"), "w") as f:
            f.write(json.dumps(cache) + "\n" + LIVE)

    chat = None
    if args.first_turn:
        socketserver.ThreadingTCPServer.allow_reuse_address = True
        chat = socketserver.ThreadingTCPServer(("127.0.0.1", 9), Chat)
        chat.daemon_threads = True
        threading.Thread(target=chat.serve_forever, daemon=True).start()

    rep = {"label": args.label, "pz": args.pz}
    run = Run(args, env)
    try:
        t = run.wait_for(args.ready.encode(), 0, 60)
        if t is None:
            rep["error"] = "no ready text"
            raise EOFError
        run.idle(0.5, 10)
        base = proc_stats(run.pid)
        rep["start_rss_mb"] = base["rss"]
        if args.probe:
            keys = {"center": b"\x1b[D", "sessions": b"/sessions\r", "tree": b"/tree\r"}[args.probe]
            mark = len(run.out)
            t_cmd = time.monotonic()
            run.send(keys)
            # The first frame of the view: its title, not the echo of the keys.
            needles = {"center": (b"Saved", b"Ready", b"Working"), "sessions": (b"Resume Session", b"Sessions"), "tree": (b"Tree", b"tree")}[args.probe]
            t_first = None
            while t_first is None and time.monotonic() - t_cmd < args.timeout:
                run.pump(0.01)
                tail = bytes(run.out[mark:])
                if any(n in tail for n in needles):
                    t_first = time.monotonic()
            rep["first_frame_s"] = round(t_first - t_cmd, 3) if t_first else None
            t_done = run.idle(1.0, args.timeout)
            rep["loaded_s"] = round(t_done - t_cmd, 3) if t_done else None
            s = proc_stats(run.pid)
            rep["probe_cpu_s"] = round(s["cpu"] - base["cpu"], 2)
            rep["probe_peak_mb"] = s["hwm"]
            rep["rss_after_mb"] = s["rss"]
            if args.probe == "tree":
                t_fold = time.monotonic()
                for k in (b"\x1b[1;5D", b"\x1b[1;5C", b"\x1b[1;5D", b"\x1b[1;5C", b"T", b"T"):
                    run.send(k)
                    run.idle(0.3, 30)
                rep["fold_keys_s"] = round(time.monotonic() - t_fold, 3)
                s = proc_stats(run.pid)
                rep["after_fold_rss_mb"] = s["rss"]
                rep["after_fold_cpu_s"] = round(s["cpu"] - base["cpu"], 2)
            raise EOFError
        mark = len(run.out)
        t_cmd = time.monotonic()
        run.send(b"/resume\r")
        t_frame = run.wait_for(b"Resume Session", mark, args.timeout)
        if t_frame is None:
            rep["error"] = "no picker frame within %ds" % args.timeout
            raise EOFError
        rep["first_frame_s"] = round(t_frame - t_cmd, 3)
        s = proc_stats(run.pid)
        rep["rss_at_frame_mb"] = s["rss"]
        # The load is done when pz stops using the CPU: the renderer rewrites
        # only the cells that changed, so the header's final text is not in
        # the byte stream as one string.
        t_done = run.idle(1.0, args.timeout)
        rep["loaded_s"] = round(t_done - t_cmd, 3) if t_done else None
        rep["loading_shown"] = b"Loading " in bytes(run.out[mark:])
        s = proc_stats(run.pid)
        rep["picker_cpu_s"] = round(s["cpu"] - base["cpu"], 2)
        rep["picker_peak_mb"] = s["hwm"]
        rep["rss_after_load_mb"] = s["rss"]
        rep["rows_seen"] = len(set(re.findall(rb"(?:SYN-\d{4}|GIANT-\d+)", bytes(run.out[mark:]))))
        if hub is not None:
            rep["hub_hits"] = [(round(t - run.t0, 2), p) for t, p in Hub.hits]
        if args.tab:
            mark2 = len(run.out)
            t_tab = time.monotonic()
            run.send(b"\t")
            t_all = run.idle(1.0, args.timeout)
            rep["all_loaded_s"] = round(t_all - t_tab, 3) if t_all else None
            s = proc_stats(run.pid)
            rep["all_peak_mb"] = s["hwm"]
            rep["rss_after_all_mb"] = s["rss"]
            run.send(b"\t")
            run.idle(1.0, args.timeout)
        if args.resume_tag:
            run.send(args.resume_tag.encode())
            run.idle(1.0, 30)
            before = proc_stats(run.pid)
            t_enter = time.monotonic()
            mark3 = len(run.out)
            run.send(b"\r")
            t_quiet = run.idle(2.0, args.timeout)
            s = proc_stats(run.pid)
            rep["resume_s"] = round(t_quiet - t_enter, 3) if t_quiet else None
            rep["resume_cpu_s"] = round(s["cpu"] - before["cpu"], 2)
            rep["resume_peak_mb"] = s["hwm"]
            rep["rss_after_resume_mb"] = s["rss"]
            rep["resume_failed"] = b"resume restore failed" in bytes(run.out[mark3:])
            if args.first_turn:
                before = proc_stats(run.pid)
                t_send = time.monotonic()
                Chat.hits.clear()
                run.send(b"hi" + chr(13).encode())
                t_quiet = run.idle(3.0, args.timeout)
                s = proc_stats(run.pid)
                rep["turn_s"] = round(t_quiet - t_send, 3) if t_quiet else None
                rep["turn_cpu_s"] = round(s["cpu"] - before["cpu"], 2)
                rep["turn_peak_mb"] = s["hwm"]
                rep["turn_rss_mb"] = s["rss"]
                rep["turn_request_s"] = round(Chat.hits[0] - t_send, 3) if Chat.hits else None
        run.send(b"\x03\x03")
        run.pump(1.0)
    except EOFError:
        pass
    finally:
        rep["peak_rss_mb"] = run.peak["hwm"]
        rep["max_threads"] = run.peak["threads"]
        rep["cpu_s"] = round(run.peak["cpu"], 2)
        if run.killed:
            rep["killed"] = run.killed
        try:
            os.kill(run.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        try:
            os.waitpid(run.pid, 0)
        except ChildProcessError:
            pass
        if hub is not None:
            hub.shutdown()
        tail = re.sub(rb"\x1b\[[0-9;?]*[A-Za-z]", b"", bytes(run.out[-1500:]))
        rep["tail"] = tail.decode("utf-8", "replace")[-400:]
        with open("/tmp/c5-%s.samples" % args.label, "w") as f:
            for row in run.samples[::5]:
                f.write("%s %s %s\n" % row)
    print(json.dumps(rep))


if __name__ == "__main__":
    main()
