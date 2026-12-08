#!/usr/bin/env python3
"""Run a TUI in a pty, feed its output to a VT emulator and execute a step list.

  tuicap.py [--cols 120 --rows 40] [--out DIR] [--cwd DIR] [--env K=V ...] STEPS.txt -- CMD ARGS...
  tuicap.py ... --step 'wait "ready" 10' --step 'snap a' -- CMD ARGS...

Step language (one per line in STEPS.txt, `#` comments, shlex quoting):
  key NAME [NAME...]      enter esc ctrl+c ctrl+<x> alt+<x> up down left right tab shift+tab home end
                          pgup pgdn backspace delete space shift+enter (CSI-u) shift+enter-mok
                          alt+enter ctrl+enter f1..f12
  type "text"             literal text, written at once
  typeslow "text" [ms]    one char at a time (default 15 ms), like a human
  paste "text" | @file    bracketed paste when the app enabled ?2004, else raw (\\n in text -> newline)
  raw "\\x1b[200~"         literal bytes (python escapes)
  wait "text" [timeout]   wait until text is on the screen (default 15 s); on timeout a snapshot
                          `timeout-N` is taken and the failure is recorded, the run continues
  waitgone "text" [timeout]
  waitidle [quiet=0.5] [timeout=20]   wait until the screen was unchanged for `quiet` seconds
  sleep SECONDS
  snap NAME [--scroll N]  write NAME.txt (screen) NAME.attr.txt (attributes) and cursor; --scroll
                          also writes NAME.scroll.txt with the last N scrollback lines
  resize COLS ROWS
  mark NAME               start a metrics window (time origin = now; frame counters reset)
  first "text" [timeout]  record time from the mark until text first appears on the screen
  endmark                 close the window, store its metrics under the mark name
  expectexit [timeout]    wait for the child to exit; records its status
  wheel up|down [n]       mouse wheel report (SGR) at screen centre (only if the app enabled mouse)

Outputs in --out: snapshots, metrics.json, raw.bin (all child output), steps.log.
Frames: after every read burst the screen is fingerprinted (not while inside a synchronized-output
block); a "distinct frame" is a fingerprint that differs from the previous one.  Per window we
report frames, first-text latency, rows changed per frame, blank frames (flicker), full clears.
"""
import argparse
import fcntl
import json
import os
import pty
import select
import shlex
import signal
import struct
import sys
import termios
import threading
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from vt import VT  # noqa: E402

KEYS = {
    "enter": "\r", "return": "\r", "esc": "\x1b", "escape": "\x1b", "tab": "\t", "space": " ",
    "backspace": "\x7f", "delete": "\x1b[3~", "del": "\x1b[3~", "insert": "\x1b[2~",
    "up": "\x1b[A", "down": "\x1b[B", "right": "\x1b[C", "left": "\x1b[D",
    "home": "\x1b[H", "end": "\x1b[F", "pgup": "\x1b[5~", "pgdn": "\x1b[6~",
    "shift+tab": "\x1b[Z", "shift+enter": "\x1b[13;2u", "shift+enter-mok": "\x1b[27;2;13~",
    "alt+enter": "\x1b\r", "ctrl+enter": "\x1b[13;5u",
    "ctrl+left": "\x1b[1;5D", "ctrl+right": "\x1b[1;5C", "alt+left": "\x1b[1;3D", "alt+right": "\x1b[1;3C",
    "shift+up": "\x1b[1;2A", "shift+down": "\x1b[1;2B", "ctrl+home": "\x1b[1;5H", "ctrl+end": "\x1b[1;5F",
    "ctrl+shift+p": "\x1b[112;6u", "ctrl+shift+p-mok": "\x1b[27;6;112~", "alt+up": "\x1b[1;3A",
    "alt+backspace": "\x1b\x7f", "alt+d": "\x1bd",
}
for _i in range(1, 13):
    KEYS[f"f{_i}"] = ["\x1bOP", "\x1bOQ", "\x1bOR", "\x1bOS", "\x1b[15~", "\x1b[17~", "\x1b[18~", "\x1b[19~",
                      "\x1b[20~", "\x1b[21~", "\x1b[23~", "\x1b[24~"][_i - 1]


def key_bytes(name):
    n = name.lower()
    if n in KEYS:
        return KEYS[n]
    if n.startswith("ctrl+") and len(n) == 6:
        return chr(ord(n[5]) & 0x1F)
    if n.startswith("alt+") and len(n) == 5:
        return "\x1b" + n[4]
    raise ValueError(f"unknown key {name!r}")


class Cap:
    def __init__(self, cmd, cols, rows, out, cwd=None, env=None, replies=True):
        self.cmd, self.cols, self.rows, self.out = cmd, cols, rows, out
        os.makedirs(out, exist_ok=True)
        self.vt = VT(cols, rows, reply=self._reply if replies else None)
        self.lock = threading.RLock()
        self.t0 = time.time()
        self.raw = open(os.path.join(out, "raw.bin"), "wb")
        self.steplog = open(os.path.join(out, "steps.log"), "w")
        self.frames = []          # (t, fingerprint, rows_changed, nonblank_rows, bytes)
        self.last_fp = None
        self.last_rows = None
        self.last_change = time.time()
        self.first_output_t = None
        self.exit_status = None
        self.exited_at = None
        self.metrics = {}
        self.failures = []
        self.win = None
        self.snapn = 0
        self.timeouts = 0
        self.eof = False
        self.pending_bytes = 0
        env = dict(os.environ, **(env or {}))
        pid, fd = pty.fork()
        if pid == 0:
            try:
                if cwd:
                    os.chdir(cwd)
                os.execvpe(cmd[0], cmd, env)
            except Exception as e:  # noqa: BLE001
                os.write(2, f"exec failed: {e}\n".encode())
                os._exit(127)
        self.pid, self.fd = pid, fd
        self._winsz(cols, rows)
        self.th = threading.Thread(target=self._pump, daemon=True)
        self.th.start()

    # ---- pty plumbing ---------------------------------------------------------------------
    def _winsz(self, cols, rows):
        fcntl.ioctl(self.fd, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))

    def _reply(self, b):
        try:
            os.write(self.fd, b)
        except OSError:
            pass

    def _pump(self):
        while True:
            try:
                r, _, _ = select.select([self.fd], [], [], 0.05)
            except (OSError, ValueError):
                break
            if not r:
                self._reap()
                continue
            try:
                data = os.read(self.fd, 65536)
            except OSError:
                data = b""
            if not data:
                self.eof = True
                self._reap(block=True)
                break
            now = time.time()
            self.raw.write(data)
            with self.lock:
                if self.first_output_t is None:
                    self.first_output_t = now - self.t0
                self.vt.feed(data)
                self.pending_bytes += len(data)
                if not self.vt.sync:
                    self._frame(now)

    def _reap(self, block=False):
        if self.exit_status is not None:
            return
        try:
            pid, st = os.waitpid(self.pid, 0 if block else os.WNOHANG)
        except ChildProcessError:
            self.exit_status = "gone"
            return
        if pid:
            self.exit_status = os.waitstatus_to_exitcode(st)
            self.exited_at = time.time() - self.t0

    def _frame(self, now):
        rows = self.vt.row_tuples()
        fp = hash(tuple(rows))
        if fp == self.last_fp:
            return
        prev = self.last_rows
        changed = self.vt.rows if prev is None or len(prev) != len(rows) else sum(1 for a, b in zip(prev, rows) if a != b)
        blank = [1 for r in rows if all(ch == " " for ch, _ in r)]
        nonblank = len(rows) - len(blank)
        self.frames.append((now - self.t0, fp, changed, nonblank, self.pending_bytes))
        self.pending_bytes = 0
        self.last_fp, self.last_rows = fp, rows
        self.last_change = now

    # ---- input ----------------------------------------------------------------------------
    def send(self, s):
        if isinstance(s, str):
            s = s.encode()
        mv = memoryview(s)
        while mv:
            try:
                n = os.write(self.fd, mv)
            except OSError:
                break
            mv = mv[n:]

    # ---- screen helpers -----------------------------------------------------------------------
    def screen(self):
        with self.lock:
            return "\n".join(self.vt.screen_text())

    def has(self, text):
        return text in self.screen()

    def wait(self, text, timeout, gone=False):
        end = time.time() + timeout
        while time.time() < end:
            if self.has(text) != gone:
                return True
            if self.eof and self.exit_status is not None:
                break
            time.sleep(0.01)
        return self.has(text) != gone

    # ---- snapshots ------------------------------------------------------------------------
    def snap(self, name, scroll=0):
        with self.lock:
            vt = self.vt
            lines = vt.screen_text()
            cur = (vt.r + 1, vt.c + 1)
            t = time.time() - self.t0
            head = (f"# {name}  {vt.cols}x{vt.rows}  t={t:.2f}s  cursor=r{cur[0]}c{cur[1]} "
                    f"{'visible' if vt.cursor_visible else 'hidden'}  alt={vt.alt}  scrollback={len(vt.scrollback)}"
                    f"  title={vt.title!r}")
            with open(os.path.join(self.out, name + ".txt"), "w") as f:
                f.write(head + "\n")
                for i, ln in enumerate(lines):
                    f.write(ln + "\n")
            with open(os.path.join(self.out, name + ".attr.txt"), "w") as f:
                f.write(head + "\n")
                for i, row in enumerate(vt.buf):
                    runs = vt.attr_runs(row)
                    if runs:
                        f.write(f"r{i + 1:02d} " + " | ".join(f"c{a + 1}-{b + 1} {d}" for a, b, d in runs) + "\n")
            # Inline (non alt-screen) layouts scroll their transcript into scrollback; always
            # keep a tail of it next to the screen snapshot so those runs are reviewable.
            if scroll or vt.scrollback:
                with open(os.path.join(self.out, name + ".scroll.txt"), "w") as f:
                    f.write(f"# scrollback tail of {len(vt.scrollback)} lines\n")
                    for row in vt.scrollback[-(scroll or 400):]:
                        f.write(vt.line_text(row) + "\n")
        self.log(f"snap {name} cursor={cur} hidden={not self.vt.cursor_visible}")

    def log(self, s):
        self.steplog.write(f"[{time.time() - self.t0:7.2f}] {s}\n")
        self.steplog.flush()

    # ---- metrics windows ----------------------------------------------------------------------
    def mark(self, name):
        with self.lock:
            self.win = {"name": name, "t": time.time(), "nframes0": len(self.frames), "first": {},
                        "stats0": dict(self.vt.stats), "bytes0": self.vt.stats["bytes"],
                        "scrollback0": len(self.vt.scrollback)}

    def first(self, text, timeout):
        w = self.win
        if not w:
            return
        ok = self.wait(text, timeout)
        dt = time.time() - w["t"]
        # refine: first frame in the window that contains the text is not tracked; the wait poll is 10 ms
        w["first"][text] = round(dt, 3) if ok else None
        if not ok:
            self.failures.append(f"first {text!r} not seen in {timeout}s")

    def endmark(self):
        w = self.win
        if not w:
            return
        with self.lock:
            fr = self.frames[w["nframes0"]:]
            dur = time.time() - w["t"]
            st = self.vt.stats
            m = {
                "duration_s": round(dur, 3),
                "first_text_s": w["first"],
                "distinct_frames": len(fr),
                "frames_per_s": round(len(fr) / dur, 1) if dur > 0 else None,
                "rows_changed_mean": round(sum(f[2] for f in fr) / len(fr), 1) if fr else 0,
                "rows_changed_max": max((f[2] for f in fr), default=0),
                "full_repaint_frames": sum(1 for f in fr if f[2] >= self.vt.rows - 1),
                "blank_flicker_frames": sum(1 for a, b in zip([None] + fr, fr)
                                            if a is not None and b[3] <= max(1, a[3] // 3) and a[3] > 6),
                "bytes": st["bytes"] - w["bytes0"],
                "ed2_clears": st.get("ed2", 0) - w["stats0"].get("ed2", 0),
                "ed3_clears": st.get("ed3", 0) - w["stats0"].get("ed3", 0),
                "cup_moves": st.get("cup", 0) - w["stats0"].get("cup", 0),
                "scrolled_lines": len(self.vt.scrollback) - w["scrollback0"] if len(self.vt.scrollback) >= w["scrollback0"] else None,
            }
            self.metrics[w["name"]] = m
            self.win = None
        self.log(f"endmark {w['name']} {m}")

    # ---- lifecycle ----------------------------------------------------------------------------
    def resize(self, cols, rows):
        with self.lock:
            self.vt.resize(cols, rows)
            self.cols, self.rows = cols, rows
        self._winsz(cols, rows)
        try:
            os.killpg(self.pid, signal.SIGWINCH)
        except (ProcessLookupError, PermissionError):
            pass

    def alive(self):
        self._reap()
        return self.exit_status is None

    def close(self):
        if self.alive():
            for sig in (signal.SIGHUP, signal.SIGTERM, signal.SIGKILL):
                try:
                    os.killpg(self.pid, sig)
                except (ProcessLookupError, PermissionError):
                    break
                time.sleep(0.3)
                if not self.alive():
                    break
        try:
            os.close(self.fd)
        except OSError:
            pass
        self.raw.close()
        with self.lock:
            st = dict(self.vt.stats)
            self.metrics["_terminal"] = {
                "exit_status": self.exit_status, "first_output_s": self.first_output_t,
                "total_frames": len(self.frames), "stats": st, "unhandled": dict(self.vt.unhandled),
                "replacement_chars": st.get("fffd", 0), "title": self.vt.title,
                "modes_last_set": {str(k): v for k, v in self.vt.modes.items()},
                "failures": self.failures,
            }
        with open(os.path.join(self.out, "metrics.json"), "w") as f:
            json.dump(self.metrics, f, indent=1, default=str)
        self.steplog.close()


def parse_steps(text):
    steps = []
    for ln in text.splitlines():
        ln = ln.strip()
        if not ln or ln.startswith("#"):
            continue
        steps.append(shlex.split(ln))
    return steps


def run_steps(cap, steps):
    for st in steps:
        op, args = st[0].lower(), st[1:]
        cap.log("step " + " ".join(shlex.quote(a) for a in st))
        if op == "key":
            for k in args:
                cap.send(key_bytes(k))
                time.sleep(0.03)
        elif op == "type":
            cap.send(" ".join(args))
        elif op == "typeslow":
            ms = float(args[1]) if len(args) > 1 else 15
            for ch in args[0]:
                cap.send(ch)
                time.sleep(ms / 1000)
        elif op == "paste":
            txt = args[0]
            if txt.startswith("@"):
                txt = open(txt[1:]).read()
            else:
                txt = txt.encode().decode("unicode_escape")
            if cap.vt.modes.get(2004):
                cap.send("\x1b[200~" + txt + "\x1b[201~")
            else:
                cap.send(txt.replace("\n", "\r"))
                cap.log("paste: app did not enable bracketed paste, sent raw")
        elif op == "raw":
            cap.send(args[0].encode().decode("unicode_escape").encode("latin-1"))
        elif op in ("wait", "waitgone"):
            to = float(args[1]) if len(args) > 1 else 15.0
            ok = cap.wait(args[0], to, gone=(op == "waitgone"))
            if not ok:
                cap.timeouts += 1
                msg = f"{op} {args[0]!r} timed out after {to}s"
                cap.failures.append(msg)
                cap.log("FAIL " + msg)
                cap.snap(f"timeout-{cap.timeouts}")
        elif op == "waitidle":
            quiet = float(args[0]) if args else 0.5
            to = float(args[1]) if len(args) > 1 else 20.0
            end = time.time() + to
            while time.time() < end and time.time() - cap.last_change < quiet:
                time.sleep(0.02)
            if time.time() >= end:
                cap.failures.append(f"waitidle {quiet} never idle in {to}s")
                cap.log("FAIL waitidle")
        elif op == "sleep":
            time.sleep(float(args[0]))
        elif op == "snap":
            sc = 0
            if "--scroll" in args:
                sc = int(args[args.index("--scroll") + 1])
            cap.snap(args[0], sc)
        elif op == "resize":
            cap.resize(int(args[0]), int(args[1]))
        elif op == "mark":
            cap.mark(args[0])
        elif op == "first":
            cap.first(args[0], float(args[1]) if len(args) > 1 else 15.0)
        elif op == "endmark":
            cap.endmark()
        elif op == "expectexit":
            to = float(args[0]) if args else 5.0
            end = time.time() + to
            while time.time() < end and cap.alive():
                time.sleep(0.05)
            cap.log(f"exit status after expectexit: {cap.exit_status}")
            if cap.alive():
                cap.failures.append("process did not exit")
            cap.metrics.setdefault("_exit", {})["status"] = cap.exit_status
        elif op == "wheel":
            d = 64 if args[0] == "up" else 65
            for _ in range(int(args[1]) if len(args) > 1 else 1):
                cap.send(f"\x1b[<{d};{cap.vt.cols // 2};{cap.vt.rows // 2}M")
                time.sleep(0.02)
        else:
            raise SystemExit(f"unknown step {op!r}")
        if not cap.alive() and op not in ("expectexit", "snap", "sleep"):
            cap.log("(child already exited)")


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--cols", type=int, default=120)
    ap.add_argument("--rows", type=int, default=40)
    ap.add_argument("--out", default="tuicap-out")
    ap.add_argument("--cwd")
    ap.add_argument("--env", action="append", default=[], metavar="K=V")
    ap.add_argument("--step", action="append", default=[], help="one step (repeatable)")
    ap.add_argument("--no-replies", action="store_true", help="never answer DA1/DSR queries")
    ap.add_argument("--hold", type=float, default=0.3, help="seconds to keep capturing after the last step")
    ap.add_argument("steps", nargs="?", help="steps file")
    argv = list(sys.argv[1:] if argv is None else argv)
    cmd = []
    if "--" in argv:
        i = argv.index("--")
        argv, cmd = argv[:i], argv[i + 1:]
    a = ap.parse_args(argv)
    steps_file = a.steps
    if not cmd:
        raise SystemExit("usage: tuicap.py [opts] [STEPS.txt] -- CMD ARGS...")
    steps = []
    if steps_file:
        steps += parse_steps(open(steps_file).read())
    for s in a.step:
        steps += parse_steps(s)
    env = dict(kv.split("=", 1) for kv in a.env)
    env.setdefault("TERM", "xterm-256color")
    env.setdefault("COLORTERM", "truecolor")
    env.setdefault("LANG", "C.UTF-8")
    env.setdefault("WT_SESSION", "00000000-0000-0000-0000-000000000000")  # look like Windows Terminal
    cap = Cap(cmd, a.cols, a.rows, a.out, cwd=a.cwd, env=env, replies=not a.no_replies)
    try:
        run_steps(cap, steps)
        time.sleep(a.hold)
        cap.snap("final")
    finally:
        cap.close()
    m = cap.metrics
    print(json.dumps({k: v for k, v in m.items() if k != "_terminal"}, indent=1, default=str))
    t = m["_terminal"]
    print(f"exit={t['exit_status']} first_output={t['first_output_s']} frames={t['total_frames']} "
          f"fffd={t['replacement_chars']} failures={len(t['failures'])}")
    for f in t["failures"]:
        print("FAIL:", f)


if __name__ == "__main__":
    main()
