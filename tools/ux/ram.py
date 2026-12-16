#!/usr/bin/env python3
"""Linux /proc comparison using fresh profiles and a synthetic local SSE endpoint.

Each sample uses a fresh process tree. Memory arrays are [tree RSS MiB, tree
PSS MiB, number of processes, root RSS MiB]. CLI ms includes process startup.
Interactive ms is time from sending Return to receipt of the POST body.
For Pi pass the Node executable and the Pi JS entrypoint. For Codex pass
the native executable. Use the same build mode for both pz executables.
Select --mode saved --turns 34 separately for streamed, persisted PZ turns.
"""

import argparse
import fcntl
import json
import os
import pty
import re
import select
import struct
import subprocess as sp
import tempfile
import termios
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path


def normalize(file):
    p = Path(file).resolve(strict=True)
    if not p.is_file():
        raise argparse.ArgumentTypeError("Expected a file")
    return p


def options():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pz", type=normalize, required=True)
    parser.add_argument("--before", type=normalize)
    parser.add_argument("--private", type=normalize, help="optional second PZ build")
    parser.add_argument("--pi", type=normalize, help="path to Pi's JavaScript entrypoint")
    parser.add_argument("--node", type=normalize)
    parser.add_argument("--codex", type=normalize, help="native codex binary")
    parser.add_argument("--runs", type=int, default=5)
    parser.add_argument("--turns", type=int, default=5)
    parser.add_argument("--mode", choices=["all", "TUI", "CLI", "tall", "async", "saved"], default="all")
    params = parser.parse_args()
    if params.pi and not params.node:
        parser.error("--pi needs --node")
    if params.runs < 1 or params.turns < 1:
        parser.error("runs and turns must be positive")
    return params


params = options()
path_parts = []
if params.node:
    path_parts.append(params.node.parent)
if params.codex:
    vendor = params.codex.parent.parent
    path_parts += [vendor / "codex-resources", vendor / "codex-path"]
path = os.pathsep.join(map(str, [*path_parts, "/usr/bin", "/bin"]))


def env(h):
    return dict(
        HOME=str(h),
        PATH=path,
        TMPDIR=str(tmp),
        NO_UPDATE_NOTIFIER="1",
        CODEX_HOME=str(h / ".codex"),
        PI_CODING_AGENT_DIR=str(h / "profile"),
        TERM="xterm-256color",
        LANG="C.UTF-8",
        LC_ALL="C.UTF-8",
        COLUMNS="112",
        LINES="36",
        PZ_NO_UPDATE="1",
        PZ_DISABLE_BROWSER_OPEN="1",
        PI_OFFLINE="1",
        GIT_ALLOW_PROTOCOL="file",
        PI_SKIP_VERSION_CHECK="1",
        BENCH_KEY="fictional",
        NO_PROXY="127.0.0.1,localhost",
    )


def fixture(home, port):
    for name in (".codex", "profile", "workspace", ".pz", ".config"):
        (home / name).mkdir(parents=True, exist_ok=True)
    work = home / "workspace"
    (home / "profile/models.json").write_text(
        json.dumps(
            {
                "providers": {
                    "bench": {
                        "baseUrl": "http://127.0.0.1:%d/v1" % port,
                        "api": "openai-completions",
                        "apiKey": "synthetic-key",
                        "models": [
                            {
                                "id": "gpt-5.2",
                                "name": "Benchmark",
                                "input": ["text"],
                                "contextWindow": 1000000,
                                "maxTokens": 4096,
                                "reasoning": False,
                            }
                        ],
                    }
                }
            }
        )
    )
    (home / "profile/settings.json").write_text(
        json.dumps(
            dict(
                defaultProvider="bench",
                defaultModel="gpt-5.2",
                defaultThinkingLevel="off",
                compaction={"enabled": False},
                retry={"enabled": False},
                quietStartup=True,
            )
        )
    )
    (home / ".codex/config.toml").write_text(
        """model_provider = "bench"
model = "gpt-5.2"
check_for_update_on_startup = false
approval_policy = "never"
sandbox_mode = "read-only"
[features]
plugins = false
[analytics]
enabled = false
[model_providers.bench]
name = "Local benchmark"
base_url = "http://127.0.0.1:%d/v1"
wire_api = "responses"
env_key = "BENCH_KEY"
[projects."%s"]
trust_level = "trusted"
"""
        % (port, work)
    )
    return work


def saved_reply(path, _body, i):
    if not path.endswith("/chat/completions"):
        raise ValueError("saved fixture needs chat completions")
    words = ["alpha", "bravo", "charlie", "delta", "echo"]
    frames = [dict(role="assistant", reasoning_content=words[j % 5] + " ") for j in range(30)]
    frames += [dict(content=words[j % 5] + str(i) + " ") for j in range(119)]
    frames.append(dict(content="LocalAnswer71" + str(i)))
    return reply(path, frames=frames)


def reply(path, content="LocalAnswer71", frames=None):
    if path.endswith("/chat/completions"):
        frames = frames or [{"role": "assistant", "content": content}]
        return (
            "".join(
                "data: "
                + json.dumps(
                    dict(
                        id="c",
                        object="chat.completion.chunk",
                        created=1,
                        model="gpt-5.2",
                        choices=[dict(index=0, delta=d, finish_reason=f)],
                    )
                )
                + "\n\n"
                for d, f in [(d, None) for d in frames] + [({}, "stop")]
            )
            + "data: [DONE]\n\n"
        ).encode()

    def e(name, **k):
        return "event: " + name + "\ndata: " + json.dumps(dict(type=name, **k)) + "\n\n"

    item = dict(
        type="message",
        id="msg_71",
        role="assistant",
        status="completed",
        content=[{"type": "output_text", "text": content, "annotations": []}],
    )
    return (
        e("response.created", response=dict(id="resp_71", status="in_progress"))
        + e(
            "response.output_item.added",
            output_index=0,
            item={**item, "content": [], "status": "in_progress"},
        )
        + e("response.output_text.delta", item_id=item["id"], output_index=0, content_index=0, delta=content)
        + e("response.output_item.done", output_index=0, item=item)
        + e(
            "response.completed",
            response=dict(
                id="resp_71",
                status="completed",
                model="gpt-5.2",
                output=[item],
                usage=dict(input_tokens=240, output_tokens=4, total_tokens=244),
            ),
        )
    ).encode()


class Endpoint(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def do_GET(self):
        self.send_error(404)

    def do_POST(self):
        n = int(self.headers.get("Content-Length", 0))
        b = self.rfile.read(n)
        s = self.server
        evt = threading.Event()
        s.seen.append((self.path, n, time.monotonic(), evt, b))
        result = s.generate(self.path, b, len(s.seen)) if hasattr(s, "generate") else reply(self.path)
        if s.stall:
            evt.wait(13)
        try:
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Content-Length", str(len(result)))
            self.end_headers()
            self.wfile.write(result)
            self.wfile.flush()
        except OSError:
            pass


def serve():
    s = ThreadingHTTPServer(("127.0.0.1", 0), Endpoint)
    s.seen = []
    s.stall = True
    t = threading.Thread(target=s.serve_forever, kwargs=dict(poll_interval=0.03), daemon=True)
    t.start()
    return s


def args(app, home, tui=False):
    if app == "codex":
        return [str(params.codex), "--no-daemon"] + (
            ["--no-alt-screen"]
            if tui
            else ["exec", "--skip-git-repo-check", "--ephemeral", "--color", "never"]
        )
    session = ["--no-session"]
    if params.mode == "saved":
        (home / "sessions").mkdir()
        session = ["--session-dir", str(home / "sessions")]
    common = ["--provider", "bench", "--model", "gpt-5.2"] + session + ([] if tui else ["--print"])
    if app == "pi":
        return [str(params.node), str(params.pi)] + common
    return (
        [str(getattr(params, app)), "--pi-profile", str(home / "profile")]
        + common
        + (["--tui-mode", "regular"] if tui else [])
    )


def mem(pid, pss=False):
    p = Path("/proc", str(pid))
    try:
        s = p.joinpath("status").read_text()
        # The kernel can detach a helper's address space before marking it
        # a zombie. The caller separately requires a live, measurable root.
        rss = re.search(r"^VmRSS:\s+(\d+)", s, re.M)
        peak = re.search(r"^VmHWM:\s+(\d+)", s, re.M)
        if not rss or not peak or re.search(r"^State:\s+[ZX]", s, re.M):
            return 0, 0, 0
        prop = 0
        if pss:
            data = p.joinpath("smaps_rollup").read_text()
            match = re.search(r"^Pss:\s+(\d+)", data, re.M)
            if not match:
                raise RuntimeError("missing Pss in smaps_rollup")
            prop = int(match[1])
        return int(rss[1]), int(peak[1]), prop
    except (FileNotFoundError, ProcessLookupError):
        return 0, 0, 0


def descendants(pid):
    seen = set()

    def collect(cur):
        if cur in seen:
            return
        seen.add(cur)
        try:
            tasks = list(Path("/proc", str(cur), "task").iterdir())
        except (FileNotFoundError, ProcessLookupError):
            return
        for task in tasks:
            try:
                ids = (task / "children").read_text().split()
            except (FileNotFoundError, ProcessLookupError):
                continue
            for child in ids:
                collect(int(child))

    collect(pid)
    return sorted(seen)


def tree(pid):
    ids = descendants(pid)
    m = [mem(q, True) for q in ids]
    if not m or m[ids.index(pid)][2] <= 0:
        raise RuntimeError("missing smaps_rollup or process exited")
    return [
        round(sum(e[0] for e in m) / 1024, 2),
        round(sum(e[2] for e in m) / 1024, 2),
        sum(1 for e in m if e[0]),
        round(m[ids.index(pid)][0] / 1024, 2),
    ]


def finish(p):
    if p.poll() is None:
        p.terminate()
        try:
            p.wait(timeout=4)
        except sp.TimeoutExpired:
            p.kill()
            p.wait(4)


def one(app):
    s = serve()
    with tempfile.TemporaryDirectory(dir=d) as temp:
        home = Path(temp)
        work = fixture(home, s.server_port)
        marker = "SyntheticReplyCheck134"
        opts = args(app, home) + [marker]
        start = time.monotonic()
        with (home / "out").open("w") as output, (home / "err").open("w") as logs:
            p = sp.Popen(
                opts,
                cwd=work,
                env=env(home),
                stdin=sp.DEVNULL,
                stdout=output,
                stderr=logs,
                start_new_session=True,
            )
            try:
                peak = 0
                at = None
                measured = None
                while p.poll() is None and time.monotonic() - start < 19:
                    peak = max(peak, mem(p.pid)[1])
                    if s.seen and not at and time.monotonic() - s.seen[0][2] > 0.55:
                        measured = tree(p.pid)
                        at = round((s.seen[0][2] - start) * 1000, 2)
                        for row in s.seen:
                            row[3].set()
                    time.sleep(0.008)
                text = (home / "out").read_text(errors="replace")
                ok = (
                    measured is not None
                    and p.returncode == 0
                    and "LocalAnswer71" in text
                    and len(s.seen) == 1
                    and marker.encode() in s.seen[0][4]
                )
                row = dict(
                    app=app,
                    ok=ok,
                    elapsed=round(time.monotonic() - start, 3),
                    ms=at,
                    tree=measured,
                    hwm=round(peak / 1024, 2),
                    payload=[q[1] for q in s.seen],
                )
                return row
            finally:
                for row in s.seen:
                    row[3].set()
                finish(p)
                s.shutdown()
                s.server_close()


def plugin(home):
    profile = home / "profile"
    settings = json.loads((profile / "settings.json").read_text())
    settings["packages"] = ["npm:pi-subagents"]
    (profile / "settings.json").write_text(json.dumps(settings))
    pkg = profile / "npm/node_modules/pi-subagents"
    pkg.mkdir(parents=True)
    (pkg / "package.json").write_text(
        '{"name":"pi-subagents","version":"0.73.1","pi":{"extensions":["./index.js"]}}'
    )
    (pkg / "index.js").write_text("// fixture")
    ag = profile / "agents"
    ag.mkdir()
    ag2 = home / "workspace/.agents"
    ag2.mkdir()
    for a in ["worker", "scout", "helper"]:
        (ag / (a + ".md")).write_text(
            "---\nname: " + a + "\ndescription: Test agent\n---\nYou are a test " + a + ".\n"
        )


def clearansi(b):
    return re.sub(
        r"\033\][\s\S]*?(?:\x07|\033\\)|\033\[[0-?]*[ -/]*[@-~]|\033.|[\x00-\x09\x0b-\x1f]",
        "",
        b.decode("utf8", "replace"),
    )


class Tui:
    def __init__(self, app, children=False):
        self.tmp = tempfile.TemporaryDirectory(dir=d)
        home = self.home = Path(self.tmp.name)
        self.app = app
        self.s = s = serve()
        work = fixture(home, s.server_port)
        if children:
            plugin(home)
        cmd = args(app, home, True)
        cols, rows = 112, 36
        a, c = pty.openpty()
        self.fd = a
        self.rx = bytearray()
        fcntl.ioctl(c, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))

        def control():
            os.setsid()
            fcntl.ioctl(0, termios.TIOCSCTTY, 0)

        self.start = time.monotonic()
        e = env(home)
        e.update(COLUMNS=str(cols), LINES=str(rows))
        self.p = sp.Popen(cmd, cwd=work, env=e, stdin=c, stdout=c, stderr=c, preexec_fn=control)
        os.close(c)

    def send(self, data):
        if isinstance(data, str):
            data = data.encode()
        if self.p.poll() is None:
            os.write(self.fd, data)

    def pump(self, sec, until=None):
        t = time.monotonic() + sec
        start = len(self.rx)
        while time.monotonic() < t:
            if until and until():
                break
            if self.p.poll() is not None:
                break
            if not select.select([self.fd], [], [], min(0.04, max(0, t - time.monotonic())))[0]:
                continue
            try:
                b = os.read(self.fd, 65536)
            except OSError:
                break
            self.rx += b
            if b"\x1b[6n" in b:
                self.send(b"\x1b[1;1R")
            if b"\x1b]11;?" in b:
                self.send(b"\x1b]11;rgb:0000/0000/0000\x1b\\")
            if b"\x1b[?u" in b:
                self.send(b"\x1b[?0u")
            if b"\x1b[c" in b:
                self.send(b"\x1b[?1;2c")
        return clearansi(self.rx[start:])

    def release(self):
        for e in self.s.seen:
            e[3].set()

    def close(self):
        self.release()
        self.send(b"\x03")
        self.pump(0.08)
        self.send(b"\x03")
        self.pump(0.25)
        finish(self.p)
        os.close(self.fd)
        self.s.shutdown()
        self.s.server_close()
        self.tmp.cleanup()

    def stats(self):
        return tree(self.p.pid)


def wait_saved(q, reply, timeout=10):
    """A visible marker can precede the atomic replacement of the session."""
    marker = reply.encode()
    deadline = time.monotonic() + timeout
    while True:
        if any(marker in f.read_bytes() for f in (q.home / "sessions").rglob("*.jsonl")):
            return
        if q.p.poll() is not None or time.monotonic() >= deadline:
            raise RuntimeError(f"answer was not saved: {reply}")
        q.pump(0.1)


def mix(q, msg):
    start = len(q.s.seen)
    marker = msg.encode()
    q.send(marker)
    q.pump(0.35)
    sent = time.monotonic()
    q.send(b"\r")
    idx = None
    t = sent + 6
    while time.monotonic() < t and not idx:
        q.pump(0.025)
        for ev in q.s.seen[start:]:
            if (
                marker in ev[4]
                and ev[0].endswith(("/chat/completions", "/responses"))
                and (q.app != "codex" or json.loads(ev[4]).get("tools"))
            ):
                if not idx:
                    idx = ev
            else:
                ev[3].set()
    if not idx:
        raise RuntimeError(
            ("unseen", q.app, msg, [(ev[0], ev[1]) for ev in q.s.seen[start:]], clearansi(q.rx)[-240:])
        )
    at = round((idx[2] - sent) * 1000, 1)
    q.pump(0.56)
    stat = q.stats()
    q.release()
    now = len(q.rx)
    received = "LocalAnswer71" + str(q.s.seen.index(idx) + 1)
    reply = q.pump(5, lambda: received in clearansi(q.rx[now:]))
    q.release()
    reply += q.pump(0.8)
    if received not in reply:
        if received not in clearansi(q.rx[now:]):
            raise RuntimeError(("reply_missing", q.app, msg, repr(reply[-90:])))
    if params.mode == "saved":
        wait_saved(q, received)
    return (stat, at, q.stats(), idx[1])


def uiwork(app):
    q = Tui(app)
    try:
        q.pump(3.0)
        if app == "codex":
            # The editor can paint before the workspace has an active model.
            # A prompt sent then may be queued before the timed Enter.
            def ready():
                return "gpt-5.2 default" in clearansi(q.rx)

            q.pump(25, ready)
            if not ready():
                raise RuntimeError("Codex did not show the configured model in the workspace")
        idle = q.stats()
        q.s.generate = lambda path, b, i: reply(path, "LocalAnswer71" + str(i))
        if params.mode == "saved":
            q.s.generate = saved_reply
        turns = [mix(q, "LocalRunTrial" + str(j)) for j in range(params.turns)]
        q.release()
        q.pump(0.82)
        stats = dict(
            name=app,
            mode="TUI",
            idle=idle,
            turns=turns,
            held=q.stats(),
            requests=len(q.s.seen),
            maxrss=round(mem(q.p.pid)[1] / 1024, 2),
            ok=True,
        )
        if params.mode == "saved":
            logs = list((q.home / "sessions").rglob("*.jsonl"))
            marker = ("LocalAnswer71" + str(len(q.s.seen))).encode()
            if not any(marker in f.read_bytes() for f in logs):
                raise RuntimeError("last answer was not saved")
            stats["session_bytes"] = sum(f.stat().st_size for f in logs)
        return stats
    finally:
        q.close()


def docwork(app, n=4096):
    q = Tui(app)
    try:
        q.pump(1.4)
        idle = q.stats()
        doc = "".join("row %04d\n" % i for i in range(n)) + "FinalLineSentinel71"
        q.s.generate = lambda path, b, i: reply(path, doc)
        q.send(b"DocumentTrial71\r")
        q.pump(5, lambda: len(q.s.seen) > 0)
        q.pump(0.55)
        before = q.stats()
        now = len(q.rx)
        q.release()
        b = q.pump(12, lambda: b"FinalLineSentinel71" in q.rx[now:])
        q.pump(1.4)
        if "FinalLineSentinel71" not in b:
            raise RuntimeError(("missing last", app, len(b), b[-360:]))
        after = q.stats()
        peak = round(mem(q.p.pid)[1] / 1024, 2)
        fcntl.ioctl(q.fd, termios.TIOCSWINSZ, struct.pack("HHHH", 36, 96, 0, 0))
        text = q.pump(2.0)
        resized = q.stats()
        new_at = len(q.rx)
        q.send("/new\r")
        fresh = q.pump(5, lambda: b"New session started" in q.rx[new_at:])
        if "New session started" not in fresh:
            raise RuntimeError(f"{app}: /new did not confirm a fresh session")
        q.pump(1.25)
        stats = dict(
            name=app,
            mode="tall",
            idle=idle,
            asked=before,
            held=after,
            resized=resized,
            afterNew=q.stats(),
            rows=n + 1,
            peak=peak,
            maxrss=round(mem(q.p.pid)[1] / 1024, 2),
            resizeOK="FinalLineSentinel71" in text,
            ok="row 0000" in b,
        )
        return stats
    finally:
        q.close()


def bgwork(app, n=3):
    q = Tui(app, True)
    try:
        q.pump(1.3)
        idle = q.stats()
        q.s.generate = lambda path, b, i: reply(path, "SubagentReturn71" + str(i))
        active = []
        for i in range(n):
            name = ["worker", "scout", "helper"][i % 3]
            marker = "SynthAgent71" + str(i)
            q.send("/run " + name + " " + marker + " --bg\r")
            q.pump(2.5, lambda: len(q.s.seen) > i)
            q.pump(0.56)
            if len(q.s.seen) != i + 1 or marker.encode() not in q.s.seen[-1][4]:
                raise RuntimeError(f"Missing child request {i + 1} for {app}")
            active.append(q.stats())
        q.release()
        q.pump(1.5)
        post = q.stats()
        q.send("/subagents-fleet\r")
        view = q.pump(0.9)
        for i in range(n - 1):
            q.send("j")
            view += q.pump(0.4)
        results = sum(("SubagentReturn71" + str(i + 1)) in view for i in range(n))
        stats = dict(
            name=app,
            mode="async",
            idle=idle,
            live=active,
            post=post,
            fleet=q.stats(),
            n=n,
            results=results,
            ok=results == n and active[-1][2] >= n + 1,
        )
        return stats
    finally:
        q.close()


def run():
    apps = [a for a in ("before", "pz", "private", "pi", "codex") if getattr(params, a)]
    for i in range(params.runs):
        # Rotate the order so one client does not always run first.
        for app in apps[i % len(apps) :] + apps[: i % len(apps)]:
            jobs = [("CLI", one), ("TUI", uiwork), ("tall", docwork), ("async", bgwork)]
            if params.mode == "saved":
                jobs = [("saved", uiwork)]
            for mode, work in jobs:
                if params.mode not in ("all", mode):
                    continue
                if mode in ("tall", "async", "saved") and app in ("pi", "codex"):
                    continue
                row = work(app)
                if not row["ok"] or not row.get("resizeOK", True):
                    raise RuntimeError(f"{app} {mode} did not complete workload {i + 1}")
                row.update(name=app, mode=mode, sample=i + 1)
                print(json.dumps(row), flush=True)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="pz-ram-") as root:
        d = tmp = Path(root)
        run()
