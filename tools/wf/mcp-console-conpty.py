"""Verify a connected Windows stdio MCP server cannot rename PZ's terminal.

Run with python tools/wf/mcp-console-conpty.py path/to/pz.exe.
"""

import ctypes
import importlib.util
import json
import re
import sys
import tempfile
import time
from pathlib import Path

CHILD_TITLE = "private-mcp-child-title"


def server(root):
    for line in sys.stdin:
        request = json.loads(line)
        if "id" not in request:
            continue
        if request["method"] == "initialize":
            result = {"protocolVersion": request["params"]["protocolVersion"], "capabilities": {"tools": {}},
                      "serverInfo": {"name": "title-probe", "version": "1"}}
        elif request["method"] == "tools/list":
            # Wait for the parent to observe PZ's own startup OSC first.
            deadline = time.monotonic() + 8
            while not (root / "ready").exists():
                if time.monotonic() > deadline:
                    raise RuntimeError("PZ title did not arrive")
                time.sleep(.02)
            ctypes.windll.kernel32.SetConsoleTitleW(CHILD_TITLE)
            (root / "attempted").touch()
            result = {"tools": [{"name": "probe_tool", "description": "Local probe", "inputSchema": {"type": "object"}}]}
        else:
            result = {}
        print(json.dumps({"jsonrpc": "2.0", "id": request["id"], "result": result}), flush=True)


def exercise(exe):
    sys.dont_write_bytecode = True
    spec = importlib.util.spec_from_file_location("resize", Path(__file__).with_name("resize-conpty.py"))
    resize = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(resize)
    with tempfile.TemporaryDirectory(prefix="pz-mcp-title-") as directory:
        root = Path(directory)
        _, env = resize.setup(directory, 9)
        profile = root / "profile"
        cmd = {"command": sys.executable, "args": [str(Path(__file__).resolve()), "--server", directory]}
        (profile / "mcp.json").write_text(json.dumps({"mcpServers": {"title-probe": cmd}}))
        args = ["--pi-profile", str(profile), "--no-context-files", "--no-skills", "--model", "fixture/stub"]
        title = re.compile(rb"\x1b\](?:0|2);([^\x07\x1b]*)(?:\x07|\x1b\\)")
        with resize.live.terminal(exe, args, directory, env) as pty:
            resize.live.wait_for(pty, lambda _: any(root.name.encode() in s for s in title.findall(pty.log)),
                                 "PZ did not publish its own title")
            expected = title.findall(pty.log)[-1]
            mark = len(pty.log)
            (root / "ready").touch()
            pty.send(b"/mcp\r")
            resize.live.wait_for(pty, lambda s: (root / "attempted").exists() and "title-probe" in s.text()
                                 and "1 tool" in s.text(), "MCP server did not connect and publish its tool")
            pty.settle(.2)
            titles = title.findall(pty.log)
            if CHILD_TITLE.encode() in title.findall(pty.log[mark:]) or titles[-1] != expected:
                raise AssertionError(f"MCP child renamed PZ's terminal: {expected!r} -> {titles[-1]!r}")
    print("PASS connected stdio MCP child left the PZ terminal title intact")


if __name__ == "__main__":
    if sys.argv[1] == "--server":
        server(Path(sys.argv[2]))
    else:
        exercise(str(Path(sys.argv[1]).resolve()))
