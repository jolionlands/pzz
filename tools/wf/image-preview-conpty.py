"""Exercise the local image inspector on Windows, in both terminal layouts."""
import importlib.util
import json
import struct
import sys
import tempfile
import threading
import zlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("resize", Path(__file__).with_name("resize-conpty.py"))
resize = importlib.util.module_from_spec(spec)
spec.loader.exec_module(resize)


def fixture_png():
    def chunk(kind, body):
        return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body))
    header = struct.pack(">IIBBBBB", 2, 2, 8, 2, 0, 0, 0)
    pixels = b"\0\xff\0\0\xff\0\0\0\0\xff\0\0\xff\0"
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header) + chunk(b"IDAT", zlib.compress(pixels)) + chunk(b"IEND", b"")


class LocalProvider(BaseHTTPRequestHandler):
    def do_POST(self):
        self.server.calls += 1
        self.send_error(500)

    def log_message(self, *args):
        pass


def exercise(exe, mode, root, args, env, provider):
    with resize.live.terminal(exe, args + ["--tui-mode", mode], root, env) as p:
        p.send(b'/image "two colors.png"\r')
        preview = lambda s: "Image preview" in s.text() and "2 x 2 px" in s.text() and "\u2580" in s.text()
        resize.check(p, preview, "Local preview did not render")
        old_rows = p.screen.text().count("\u2580")
        p.resize(42, 16)
        resize.check(p, lambda s: preview(s) and 0 < s.text().count("\u2580") < old_rows, "Preview did not fit the smaller terminal")
        p.send(b"\x1b[200~unwanted input\x1b[201~\x1b")
        resize.check(p, lambda s: "Image preview" not in s.text() and "stub" in s.text(), "Escape did not restore the composer")
        p.send(b"draft stays local")
        resize.check(p, lambda s: "draft stays local" in s.text() and "unwanted input" not in s.text(), "Modal input changed the composer")
        p.send(b"\x03")
        p.settle(.2)
        p.send(b"/image broken.png\r")
        resize.check(p, lambda s: "Preview supports PNG" in s.text(), "Bad image did not produce a local error")
        assert provider.calls == 0, "Image command reached a model provider"
        print("PASS", mode, "local image preview, resize, dismissal and invalid file")


def main(exe):
    with tempfile.TemporaryDirectory(prefix="pz-image-preview-") as tmp, ThreadingHTTPServer(("127.0.0.1", 0), LocalProvider) as server:
        root = Path(tmp)
        server.calls = 0
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            args, env = resize.setup(tmp, server.server_port)
            (root / "two colors.png").write_bytes(fixture_png())
            (root / "broken.png").write_bytes(b"wrong file")
            resize.live.conpty.COLS, resize.live.conpty.ROWS = 90, 27
            exercise(exe, "regular", tmp, args, env, server)
            native = root / ".pz"
            native.mkdir(exist_ok=True)
            profile = json.loads((root / "profile/models.json").read_text())
            (native / "models.json").write_text(json.dumps(profile["providers"]))
            native_args = ["--native", "--no-session", "--no-mcp", "--no-skills", "--no-context-files", "--provider", "fixture", "--model", "stub"]
            exercise(exe, "fullscreen", tmp, native_args, env, server)
        finally:
            server.shutdown()
            thread.join()


if __name__ == "__main__":
    main(str(Path(sys.argv[1]).resolve()))
