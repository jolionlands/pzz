#!/usr/bin/env python3
"""A synthetic Pi session v3 corpus shaped like the owner's /resume corpus.

Only the shape comes from the owner's machine (file count, folder count, total
bytes, the largest file); every byte here is generated. The owner's session
files are never read.

Writes <agent>/sessions/--<cwd>--/<timestamp>_<uuid>.jsonl, the layout pz and
Pi 1.4.0 use (`sessionDirNameAlloc`, `sessionFileNameAlloc`). One folder is the
"current folder" of the run (`--cwd`); the rest are other projects. A few files
are over 100 MB; most are small, the way real session stores are.

Line kinds: the session header, model_change, thinking_level_change, user and
assistant messages (text, tool calls, usage, a numeric message timestamp),
tool results (from a few hundred bytes to several MB), base64 image blocks,
session_info names (early and late), compactions, forks (`parentSession`), and
pz's own custom entries.

Deterministic for a seed. Example (about 1.7 GB):
    python3 gen.py --agent /root/pzfix/c5/agent --cwd /root/pzfix/c5/home
"""
import argparse
import base64
import datetime
import json
import os
import random
import sys
import uuid

WORDS = (
    "the build failed again on the arm runner because the cache was cold and "
    "the linker ran out of memory while the test binary was still being "
    "compiled so we moved the job to the bigger host and pinned the zig "
    "version then the session picker took a long time to open which nobody "
    "expected because the list only shows a title a count and an age "
    "résumé naïve café — quoted \"strings\" and back\\slashes stay escaped "
    "tool output follows with paths like C:\\Users\\dev\\project\\src and "
    "/home/dev/project/src plus a table | a | b | and a fenced block"
).split()


def iso(ms):
    t = datetime.datetime.fromtimestamp(ms / 1000.0, tz=datetime.timezone.utc)
    return t.strftime("%Y-%m-%dT%H:%M:%S.") + "%03dZ" % (ms % 1000)


def file_stamp(ms):
    return iso(ms).replace(":", "-").replace(".", "-")


def dir_name(cwd):
    start = 1 if cwd[:1] in ("/", "\\") else 0
    out = "".join("-" if c in "/\\:" else c for c in cwd[start:])
    return "--" + out + "--"


class Text:
    """Cheap varied text: slices of one large block of words."""

    def __init__(self, rng):
        self.rng = rng
        parts = []
        n = 0
        while n < 4 * 1024 * 1024:
            line_len = rng.randint(6, 18)
            line = " ".join(rng.choice(WORDS) for _ in range(line_len))
            parts.append(line)
            n += len(line) + 1
        self.block = "\n".join(parts)

    def take(self, size):
        if size <= 0:
            return ""
        out = []
        left = size
        while left > 0:
            start = self.rng.randrange(0, len(self.block) - 1024)
            piece = self.block[start:start + min(left, len(self.block) - start)]
            out.append(piece)
            left -= len(piece)
        return "".join(out)[:size]


def image_block(rng, size):
    raw = rng.randbytes(size * 3 // 4)
    return {"type": "image", "data": base64.b64encode(raw).decode("ascii"), "mimeType": "image/png"}


class Session:
    def __init__(self, rng, text, cwd, start_ms, target, tag, parent_path):
        self.rng = rng
        self.text = text
        self.cwd = cwd
        self.ms = start_ms
        self.target = target
        self.tag = tag
        self.parent_path = parent_path
        self.id = str(uuid.UUID(int=rng.getrandbits(128), version=4))
        self.last = None
        self.n = 0
        self.size = 0
        self.lines = []

    def tick(self, lo, hi):
        self.ms += self.rng.randint(lo, hi)
        return self.ms

    def eid(self):
        self.n += 1
        return "%08x" % (self.rng.getrandbits(32) ^ self.n)

    def emit(self, obj):
        line = json.dumps(obj, ensure_ascii=False, separators=(",", ":"))
        self.lines.append(line)
        self.size += len(line.encode("utf-8")) + 1

    def entry(self, kind, **fields):
        e = {"type": kind, "id": self.eid(), "parentId": self.last, "timestamp": iso(self.tick(5, 4000))}
        e.update(fields)
        self.last = e["id"]
        self.emit(e)

    def header(self):
        h = {"type": "session", "version": 3, "id": self.id, "timestamp": iso(self.ms), "cwd": self.cwd}
        if self.parent_path:
            h["parentSession"] = self.parent_path
        self.emit(h)
        self.entry("model_change", provider="hub01", modelId="qwen4-35b-a3b")
        self.entry("thinking_level_change", thinkingLevel="high")

    def left(self):
        # No entry overshoots the file's target by much: a small session stays
        # small, and the corpus total stays near the owner's.
        return max(300, self.target - self.size)

    def scale(self):
        # Bigger files get bigger tool output, so a 158 MB file has some
        # thousands of lines rather than millions.
        return max(1.0, self.target / (4 * 1024 * 1024))

    def user(self, first):
        rng = self.rng
        words = self.text.take(rng.randint(40, 1600))
        if first:
            words = "%s %s" % (self.tag, words)
        content = [{"type": "text", "text": words}]
        roll = rng.random()
        if roll < 0.04:
            content[0]["text"] += "\n" + self.text.take(min(self.left(), rng.randint(20_000, 300_000)))
        elif roll < 0.06 and self.left() > 700_000:
            content.append(image_block(rng, rng.randint(60_000, 700_000)))
        msg = {"role": "user", "content": content if rng.random() < 0.85 else content[0]["text"], "timestamp": self.ms}
        self.entry("message", message=msg)

    def assistant(self):
        rng = self.rng
        blocks = [{"type": "thinking", "thinking": self.text.take(rng.randint(100, 3000))}]
        blocks.append({"type": "text", "text": self.text.take(rng.randint(80, 2500))})
        calls = []
        for _ in range(rng.choice((0, 1, 1, 1, 2, 3))):
            cid = "call_%x" % rng.getrandbits(48)
            calls.append(cid)
            blocks.append({"type": "toolCall", "id": cid, "name": rng.choice(("bash", "read", "edit", "grep")),
                           "arguments": {"command": self.text.take(rng.randint(10, 400))}})
        inp = rng.randint(1_000, 120_000)
        out = rng.randint(50, 6_000)
        msg = {
            "role": "assistant", "content": blocks, "api": "openai-completions", "provider": "hub01",
            "model": "qwen4-35b-a3b",
            "usage": {"input": inp, "output": out, "cacheRead": 0, "cacheWrite": 0, "totalTokens": inp + out,
                      "cost": {"input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0, "total": 0}},
            "stopReason": "toolUse" if calls else "stop", "timestamp": self.tick(500, 90_000),
        }
        self.entry("message", message=msg)
        return calls

    def tool_result(self, cid):
        rng = self.rng
        s = self.scale()
        roll = rng.random()
        if roll < 0.70:
            size = int(rng.randint(200, 12_000) * s)
        elif roll < 0.95:
            size = int(rng.randint(12_000, 80_000) * s)
        elif roll < 0.99:
            size = int(rng.randint(200_000, 2_000_000) * min(s, 3.0))
        else:
            size = int(rng.randint(2_000_000, 6_000_000) * min(s, 2.0))
        content = [{"type": "text", "text": self.text.take(min(size, self.left()))}]
        if rng.random() < 0.01 and self.left() > 900_000:
            content.append(image_block(rng, rng.randint(100_000, 900_000)))
        msg = {"role": "toolResult", "toolCallId": cid, "toolName": "bash", "content": content, "isError": rng.random() < 0.05,
               "timestamp": self.tick(50, 30_000)}
        self.entry("message", message=msg)

    def build(self):
        rng = self.rng
        self.header()
        named_early = rng.random() < 0.10
        named_late = rng.random() < 0.05
        if named_early:
            self.entry("session_info", name="%s early name" % self.tag)
        first = True
        renamed = False
        while self.size < self.target:
            self.user(first)
            first = False
            for _ in range(rng.randint(1, 6)):
                calls = self.assistant()
                if not calls:
                    break
                for cid in calls:
                    self.tool_result(cid)
            r = rng.random()
            if r < 0.01:
                self.entry("compaction", summary=self.text.take(rng.randint(500, 6000)), firstKeptEntryId=self.last,
                           tokensBefore=rng.randint(50_000, 400_000))
            elif r < 0.02:
                self.entry("custom", customType="pz.cursor", data={"version": 1})
            if named_late and not renamed and self.size > self.target // 2:
                self.entry("session_info", name="%s late name" % self.tag)
                renamed = True
        return self


def sizes_for(rng, files, total, giants):
    rest = total - sum(giants)
    n = files - len(giants)
    raw = [rng.lognormvariate(11.0, 1.6) for _ in range(n)]  # median ~60 KB
    raw = [min(x, 60 * 1024 * 1024) for x in raw]
    k = rest / sum(raw)
    out = [max(600, int(x * k)) for x in raw]
    return out


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--agent", required=True, help="the agent dir; sessions go under <agent>/sessions")
    ap.add_argument("--cwd", required=True, help="the working directory whose folder is the current one")
    ap.add_argument("--files", type=int, default=2420)
    ap.add_argument("--dirs", type=int, default=177)
    ap.add_argument("--total-mb", type=float, default=1670.0)
    ap.add_argument("--giants-mb", default="158,121,104", help="sizes of the files over 100 MB")
    ap.add_argument("--current-share", type=float, default=0.30, help="share of the files in the current folder")
    ap.add_argument("--giants-current", type=int, default=2, help="how many giants live in the current folder")
    ap.add_argument("--seed", type=int, default=1205)
    args = ap.parse_args()

    rng = random.Random(args.seed)
    text = Text(rng)
    mb = 1024 * 1024
    giants = [int(float(x) * mb) for x in args.giants_mb.split(",") if x]
    sizes = sizes_for(rng, args.files, int(args.total_mb * mb), giants)

    root = os.path.join(args.agent, "sessions")
    current = os.path.join(root, dir_name(args.cwd))
    others = [("/work/proj-%03d" % i) for i in range(args.dirs - 1)]
    os.makedirs(current, exist_ok=True)

    # (folder, cwd, target size, tag)
    plan = []
    for i, size in enumerate(giants):
        if i < args.giants_current:
            plan.append((current, args.cwd, size, "GIANT-%d" % (size // mb)))
        else:
            cwd = others[i % len(others)]
            plan.append((os.path.join(root, dir_name(cwd)), cwd, size, "GIANT-%d" % (size // mb)))
    n_current = int(args.files * args.current_share) - args.giants_current
    for i, size in enumerate(sizes):
        if i < n_current:
            plan.append((current, args.cwd, size, "SYN-%04d" % i))
        else:
            cwd = others[rng.randrange(len(others))]
            plan.append((os.path.join(root, dir_name(cwd)), cwd, size, "SYN-%04d" % i))

    now = 1796500000000  # 2026-12-05 about 00:26 UTC
    written = 0
    per_dir_last = {}
    for idx, (folder, cwd, size, tag) in enumerate(plan):
        os.makedirs(folder, exist_ok=True)
        start = now - rng.randint(60_000, 120 * 86_400_000)
        parent = None
        if folder in per_dir_last and rng.random() < 0.05:
            parent = per_dir_last[folder]
        s = Session(rng, text, cwd, start, size, tag, parent).build()
        name = "%s_%s.jsonl" % (file_stamp(start), s.id)
        path = os.path.join(folder, name)
        with open(path, "w", encoding="utf-8", newline="\n") as f:
            f.write("\n".join(s.lines))
            f.write("\n")
        per_dir_last[folder] = path
        written += s.size
        if idx % 200 == 0:
            print("%d/%d files, %.0f MB" % (idx + 1, len(plan), written / mb), file=sys.stderr, flush=True)
    dirs = len([d for d in os.listdir(root) if os.path.isdir(os.path.join(root, d))])
    print(json.dumps({"files": len(plan), "dirs": dirs, "mb": round(written / mb, 1), "current": current}))


if __name__ == "__main__":
    main()
