#!/usr/bin/env python3
"""Measure two real RPC prompts against generated Pi v3 history on Linux.

python3 tools/ux/session_ram.py --pz zig-out/bin/pz [--steps 20] [--check-writes]

The default history has nine compactions and over a million small deltas. Only
the child is measured. Linux rchar/wchar include cached and pipe I/O. The
high-water mark and I/O counters are cumulative. Each request is sampled
before returning the stream. Each prompt is sampled when agent_settled arrives.

With --check-writes the session must keep its file identity. Each prompt may
write at most 1 MiB and less than the original history size. The first prompt
includes startup. The guard runs after the content and replay checks.
"""

import argparse
import hashlib
import json
import os
import queue
import subprocess
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

CHUNKS = [f"x{i:03d}" for i in range(260)]


def encode(value):
    return json.dumps(value, separators=(",", ":")).encode()


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def history(path, steps):
    """Emit bounded batches, including the native records for each tool pair."""
    date = "2025-01-01T00:00:00.000Z"
    stamp = 1735689600000
    parent = None
    entries = events = native_bytes = 0
    digest = hashlib.sha256()

    def line(record):
        raw = encode(record) + b"\n"
        stream.write(raw)
        digest.update(raw)
        return len(raw)

    def add(kind, **fields):
        nonlocal parent, entries, native_bytes
        entries += 1
        key = f"{entries:08x}"
        size = line(dict(type=kind, id=key, parentId=parent, timestamp=date, **fields))
        if kind == "custom":
            native_bytes += size
        parent = key
        return key

    def event(**data):
        return dict(version=1, at_ms=stamp, data=data)

    def batch(key, items, **fields):
        nonlocal events
        events += len(items)
        fields.setdefault("openAssistantId", None)
        data = dict(version=1, entryIds=[key], events=items, **fields)
        add("custom", customType="pz.events", data=data)

    def message(role, content, **fields):
        return add("message", message=dict(role=role, content=content, timestamp=stamp, **fields))

    def prompt(text):
        key = message("user", text)
        batch(key, [event(prompt=dict(text=text))])
        return key

    cuts = {steps * n // 10: n for n in range(1, 10)}
    thinking = "plan"
    text = "Read the next item. "
    arguments = {"path": "item.txt"}
    with path.open("xb") as stream:
        line(dict(type="session", version=3, id=path.stem, timestamp=date, cwd="."))
        add("model_change", provider="bench", modelId="gpt-5.2")
        add("thinking_level_change", thinkingLevel="off")
        prompt("ArchivedPrompt71")
        for i in range(steps):
            if i in cuts:
                n = cuts[i]
                kept = prompt(f"KeptPrompt71-{n}")
                add("compaction", summary=f"Checkpoint71-{n} " + "item " * (45 * steps),
                    firstKeptEntryId=kept, tokensBefore=120000)
            elif i and i % 33 == 0:
                prompt(f"Continue {i}")
            stamp += 1000
            call = f"read_{i}"
            blocks = [
                dict(type="thinking", thinking=thinking * 550),
                dict(type="text", text=text * 16),
                dict(type="toolCall", id=call, name="read", arguments=arguments),
            ]
            key = message("assistant", blocks, api="openai-completions", provider="bench",
                          model="gpt-5.2", stopReason="toolUse", usage={})
            delta = event(thinking=dict(text=thinking))
            # A stream splits at 256 deltas, a tool call, its stop and the result.
            for _ in range(2):
                batch(key, [delta] * 256, openAssistantId=key, responsePending=True)
            invoke = event(tool_call=dict(id=call, name="read", args=encode(arguments).decode()))
            batch(key, [delta] * 38 + [event(text=dict(text=text))] * 16 + [invoke],
                  openAssistantId=key, responsePending=True)
            batch(key, [event(usage={}), event(stop=dict(reason="tool"))], piAssistantId=key)
            output = f"HistoryResult71-{i} " + "row " * 1096
            result = message("toolResult", [dict(type="text", text=output)],
                             toolCallId=call, toolName="read", isError=False)
            batch(result, [event(tool_result=dict(id=call, output=output, is_err=False))])
        fork = parent
        prompt("SiblingPrompt71")
        parent = fork
        prompt("SelectedPrompt71")
    return dict(entries=entries, bytes=path.stat().st_size, native_bytes=native_bytes,
                events=events, thinking=steps * 550, compactions=len(cuts)), digest.digest()


def profile(home, port):
    agent = home / "profile"
    package = agent / "npm/node_modules/pi-blackhole"
    package.mkdir(parents=True)
    (package / "package.json").write_bytes(encode(dict(
        name="pi-blackhole", version="0.5.16", pi=dict(extensions=["./index.ts"]))))
    (package / "index.ts").write_text("// fixture")
    (agent / "settings.json").write_bytes(encode(dict(
        defaultProvider="bench", defaultModel="gpt-5.2", defaultThinkingLevel="off",
        compaction=dict(enabled=False), retry=dict(enabled=False), packages=["npm:pi-blackhole"])))
    model = dict(id="gpt-5.2", name="Local", input=["text"], contextWindow=1000000,
                 maxTokens=4096, reasoning=False)
    provider = dict(baseUrl=f"http://127.0.0.1:{port}/v1", api="openai-completions",
                    apiKey="synthetic-key", models=[model])
    (agent / "models.json").write_bytes(encode(dict(providers=dict(bench=provider))))
    # Run the real hooks but keep model-based background work below threshold.
    memory = agent / "pi-blackhole"
    memory.mkdir()
    (memory / "pi-blackhole-config.json").write_bytes(encode(dict(
        memory=True, observeAfterTokens=1000000000, reflectAfterTokens=1000000000)))
    return agent


class Endpoint(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        s = self.server
        length = int(self.headers.get("content-length", 0))
        if self.path != "/v1/chat/completions" or not 0 < length < 32 << 20:
            self.send_error(400)
            return
        body = self.rfile.read(length)
        sample = dict(at_s=round(time.monotonic() - s.start, 3), bytes=length, **counters(s.pid))
        s.samples.append(sample)
        s.requests.append(body)
        number = len(s.requests)
        if number == 1:
            fn = dict(name="read", arguments=encode(dict(path="item.txt")).decode())
            call = dict(index=0, id="read_live", type="function", function=fn)
            # Cross the 256-event boundary while the same assistant is open.
            deltas = [dict(role="assistant")]
            deltas.extend(dict(reasoning_content=text) for text in CHUNKS)
            deltas.append(dict(tool_calls=[call]))
            reason = "tool_calls"
        else:
            deltas = [dict(role="assistant", content=f"SavedAnswer71-{number}")]
            reason = "stop"
        frames = [(d, None) for d in deltas] + [({}, reason)]
        reply = bytearray()
        for delta, stop in frames:
            choice = dict(index=0, delta=delta, finish_reason=stop)
            chunk = dict(id="c", object="chat.completion.chunk", created=1,
                         model="gpt-5.2", choices=[choice])
            reply += b"data: " + encode(chunk) + b"\n\n"
        reply += b"data: [DONE]\n\n"
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(reply)))
        self.end_headers()
        self.wfile.write(reply)


def validate(requests, steps):
    require(len(requests) == 3, f"expected 3 provider requests, got {len(requests)}")
    expected = ["Checkpoint71-9", "KeptPrompt71-9", f"HistoryResult71-{steps-1} ",
                "SelectedPrompt71", "ProbePrompt71-1"]
    for n, body in enumerate(requests, 1):
        messages = json.loads(body)["messages"]
        if n == 2:
            expected.append("LiveResult71")
        if n == 3:
            expected.extend(["SavedAnswer71-2", "ProbePrompt71-2"])
        raw = encode(messages)
        for marker in expected:
            require(raw.count(marker.encode()) == 1, f"request {n}: missing or duplicated {marker}")
        for marker in ("SiblingPrompt71", "ArchivedPrompt71", "HistoryResult71-0 ", "Checkpoint71-8"):
            require(marker.encode() not in raw, f"request {n}: unexpected {marker}")
        if n > 1:
            require(any(m["role"] == "tool" and b"LiveResult71" in encode(m) for m in messages),
                    "live tool result did not reach the model")


def counters(pid):
    proc = Path("/proc", str(pid))

    def read(name, keys):
        rows = (proc / name).read_text().splitlines()
        return {k: int(row.split()[1]) for k in keys for row in rows if row.startswith(k + ":")}

    memory = read("status", ["VmRSS", "VmHWM"])
    io = read("io", ["rchar", "wchar"])
    return dict(peak_kib=memory["VmHWM"], rss_kib=memory["VmRSS"],
                rchar=io["rchar"], wchar=io["wchar"])


def settled(lines, timeout, answer):
    deadline = time.monotonic() + timeout
    answered = False
    while True:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise TimeoutError(f"waiting for {answer}")
        try:
            line = lines.get(timeout=remaining)
        except queue.Empty as e:
            raise TimeoutError(f"waiting for {answer}") from e
        require(line, "RPC ended before agent_settled")
        record = json.loads(line)
        kind = record["type"]
        require(kind not in ("session_write_err", "rpc_error") and record.get("success", True),
                f"RPC error: {line[:240]!r}")
        if kind == "message_end":
            require(record["message"].get("stopReason") != "error", f"provider error: {line[:320]!r}")
            answered |= answer.encode() in line
        if kind == "agent_settled":
            require(answered and not record["aborted"], f"missing answer: {answer}")
            return


def saved(path, offset, count):
    with path.open("rb") as stream:
        stream.seek(offset)
        tail = [json.loads(line) for line in stream]
    messages = [r["message"] for r in tail if r["type"] == "message"]
    expected = [("toolResult", "LiveResult71")]
    for n in range(1, count + 1):
        expected.extend([("user", f"ProbePrompt71-{n}"), ("assistant", f"SavedAnswer71-{n+1}")])
    for role, marker in expected:
        hits = [m for m in messages if m["role"] == role and marker.encode() in encode(m)]
        require(len(hits) == 1, f"missing or duplicated saved {marker}")
    calls = [m for m in messages if m.get("stopReason") == "toolUse"]
    require(len(calls) == 1, "split or missing tool call")
    blocks = calls[0]["content"]
    require([b["id"] for b in blocks if b["type"] == "toolCall"] == ["read_live"],
            "wrong tool call persisted")
    text = "".join(b["thinking"] for b in blocks if b["type"] == "thinking")
    require(text == "".join(CHUNKS), "lost or duplicated deltas across a save")
    return path.stat().st_size - offset


def check_writes(turns, initial, final):
    # The byte limit catches even two replacements that reuse the original inode.
    limit = min(1 << 20, initial.st_size - 1)
    previous = 0
    for n, row in enumerate(turns, 1):
        total = row["wchar"] if "wchar" in row else row["write_bytes"]
        written = total - previous
        previous = total
        row.update(written=written, write_limit=limit)
        require(row["same_file"] and 0 < written <= limit,
                f"prompt {n} write regression: {written} bytes, limit {limit}, "
                f"history {initial.st_size} bytes, session replaced={not row['same_file']}")
    require(os.path.samestat(initial, final), "session file replaced on exit")


def drive(args, home, s):
    agent = profile(home, s.server_port)
    work = home / "work"
    work.mkdir()
    (work / "item.txt").write_text("LiveResult71\n")
    path = home / "sessions/trace.jsonl"
    path.parent.mkdir()
    shape, checksum = history(path, args.steps)
    initial = path.stat() if args.check_writes else None
    env = dict(HOME=str(home), TMPDIR=str(home), PATH="/usr/bin:/bin", LANG="C.UTF-8",
               PI_CODING_AGENT_DIR=str(agent), PZ_NO_UPDATE="1", PI_OFFLINE="1",
               PI_SKIP_VERSION_CHECK="1", GIT_ALLOW_PROTOCOL="file", NO_PROXY="127.0.0.1")
    cmd = [args.pz, "--mode", "rpc", "--pi-profile", agent, "--provider", "bench",
           "--model", "gpt-5.2", "--no-mcp", "--tools", "read",
           "--session-dir", path.parent, "--session", path]
    turns = []
    lines = queue.Queue()

    def collect():
        for line in proc.stdout:
            lines.put(line)
        lines.put(None)

    with tempfile.TemporaryFile(dir=home) as err:
        s.start = time.monotonic()
        proc = subprocess.Popen(cmd, env=env, cwd=work, stdin=subprocess.PIPE,
                                stdout=subprocess.PIPE, stderr=err)
        try:
            s.pid = proc.pid
            threading.Thread(target=collect, daemon=True).start()
            previous = None
            for n in (1, 2):
                t = time.monotonic()
                req = dict(type="prompt", id=str(n), message=f"ProbePrompt71-{n}")
                proc.stdin.write(encode(req) + b"\n")
                proc.stdin.flush()
                answer = f"SavedAnswer71-{n+1}"
                settled(lines, args.timeout, answer)
                elapsed = time.monotonic() - t
                require(len(s.requests) == n + 1, "unexpected provider request count")
                row = counters(proc.pid)
                state = list((agent / "pi-blackhole").glob("state-*/p17-state.json"))
                require(len(state) == 1, "missing Blackhole state")
                current = state[0].stat().st_mtime_ns
                require(previous is None or current > previous, "Blackhole state was not refreshed")
                previous = current
                growth = saved(path, shape["bytes"], n)
                if initial is not None:
                    row["same_file"] = os.path.samestat(initial, path.stat())
                turns.append(dict(row, elapsed_s=round(elapsed, 3), growth=growth))
            proc.stdin.close()
            require(proc.wait(timeout=15) == 0, "PZZ exited with an error")
        except BaseException as exc:
            if proc.poll() is None:
                proc.kill()
            proc.wait()
            err.seek(0)
            exc.add_note(f"PZZ stderr: {err.read(500)!r}")
            raise
    validate(s.requests, args.steps)
    saved(path, shape["bytes"], 2)
    with path.open("rb") as stream:
        check = hashlib.sha256()
        remaining = shape["bytes"]
        while remaining:
            block = stream.read(min(remaining, 1 << 20))
            require(block, "truncated session")
            check.update(block)
            remaining -= len(block)
        require(check.digest() == checksum, "saved history prefix changed")
    if initial is not None:
        check_writes(turns, initial, path.stat())
    return dict(history=shape, requests=s.samples, turns=turns)


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--pz", required=True, type=Path)
    parser.add_argument("--steps", type=int, default=2076)
    parser.add_argument("--check-writes", action="store_true",
                        help="reject session replacements and excessive writes per prompt")
    parser.add_argument("--timeout", type=int, default=600, help="seconds per prompt")
    args = parser.parse_args()
    args.pz = args.pz.resolve(strict=True)
    if not 10 <= args.steps <= 4096 or args.timeout <= 0:
        parser.error("use 10 to 4096 steps and a positive timeout")
    with tempfile.TemporaryDirectory() as root, ThreadingHTTPServer(("127.0.0.1", 0), Endpoint) as s:
        s.requests = []
        s.samples = []
        threading.Thread(target=s.serve_forever, daemon=True).start()
        try:
            result = drive(args, Path(root), s)
        finally:
            s.shutdown()
    print(json.dumps(result))


if __name__ == "__main__":
    main()
