#!/usr/bin/env python3
"""Generate a reproducible Pi-format (v3) session JSONL with N messages (UX-33 fixture).

  gen_pi_session.py N OUT.jsonl [--cwd DIR]

Messages cycle through: user prompt, assistant markdown (headings, lists, a table, inline code),
assistant code block, assistant tool call (bash/read), tool result (multi-line output), assistant
summary.  Deterministic: no clock, no randomness (timestamps count up from a fixed epoch).
"""
import argparse
import json

EPOCH = 1_762_000_000_000  # ms
MD = """## Findings for step {i}

The quick brown fox jumps over the lazy dog while `parse_{i}()` walks the tree. This paragraph is
deliberately long enough to wrap on an 80 column terminal, with **bold** and *italic* runs and a
[link](https://example.com/{i}) in the middle of it.

- first bullet about item {i}
- second bullet with `inline code`
- third bullet that goes on and on about nothing in particular to force a wrap at narrow widths

| name | value | note |
|------|-------|------|
| a{i} | {i} | first |
| b{i} | {j} | second |
"""
CODE = """Here is the patch for step {i}:

```zig
const std = @import("std");

pub fn step{i}(alloc: std.mem.Allocator, n: usize) !void {{
    var list = std.ArrayList(u32).empty;
    defer list.deinit(alloc);
    for (0..n) |k| try list.append(alloc, @intCast(k * {i}));
    std.debug.print("len={{d}}\\n", .{{list.items.len}});
}}
```

That should do it.
"""


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("n", type=int)
    ap.add_argument("out")
    ap.add_argument("--cwd", default="/tmp/pz-ux-work")
    a = ap.parse_args()
    ents = [{"type": "session", "version": 3, "id": f"fixture-{a.n}", "timestamp": "2025-11-01T12:00:00.000Z", "cwd": a.cwd}]
    prev = None
    t = EPOCH

    def add(msg):
        nonlocal prev, t
        t += 1000
        eid = f"{len(ents):08x}"
        msg["timestamp"] = t
        ents.append({"type": "message", "id": eid, "parentId": prev,
                     "timestamp": "2025-11-01T12:%02d:%02d.000Z" % ((len(ents) // 60) % 60, len(ents) % 60), "message": msg})
        prev = eid

    def asst(content, stop="stop"):
        return {"role": "assistant", "content": content, "api": "openai-completions", "provider": "stub",
                "model": "stub-1", "stopReason": stop,
                "usage": {"input": 100, "output": 50, "cacheRead": 0, "cacheWrite": 0, "totalTokens": 150,
                          "cost": {"input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0, "total": 0}}}

    i = 0
    while len(ents) - 1 < a.n:
        k = i % 6
        step = i // 6
        if k == 0:
            add({"role": "user", "content": [{"type": "text", "text": f"please do step {step}: refactor the parser and explain it"}]})
        elif k == 1:
            add(asst([{"type": "text", "text": MD.format(i=step, j=step * 7)}]))
        elif k == 2:
            add(asst([{"type": "text", "text": CODE.format(i=step)}]))
        elif k == 3:
            cid = f"call_{step}"
            add(asst([{"type": "text", "text": "Let me check the file."},
                      {"type": "toolCall", "id": cid, "name": "bash", "arguments": {"command": f"grep -rn step{step} src | head -40"}}],
                     stop="toolUse"))
        elif k == 4:
            out = "\n".join(f"src/mod{step}/file{m}.zig:{m * 3}: pub fn step{step}() void {{}}" for m in range(30))
            add({"role": "toolResult", "toolCallId": f"call_{step}", "toolName": "bash",
                 "content": [{"type": "text", "text": out}], "isError": False})
        else:
            add(asst([{"type": "text", "text": f"Done with step {step}. All 30 matches look right; moving on."}]))
        i += 1
    with open(a.out, "w") as f:
        for e in ents:
            f.write(json.dumps(e) + "\n")


if __name__ == "__main__":
    main()
