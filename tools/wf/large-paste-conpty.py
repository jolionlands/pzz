"""Check that a split bracketed paste keeps its entire payload and the editor stays responsive."""
import importlib.util
from pathlib import Path
import sys
import tempfile
import threading
from http.server import ThreadingHTTPServer

sys.dont_write_bytecode = True


def sibling(name):
    spec = importlib.util.spec_from_file_location(name, Path(__file__).with_name(name + ".py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


resize = sibling("resize-conpty")
fork = sibling("session-fork-conpty")


class Handler(fork.Handler):
    def event(self, delta, finish=None):
        if self.server.hold.is_set():
            self.server.started.set()
            if not self.server.release.wait(12):
                raise TimeoutError("fixture turn never released")
            self.server.hold.clear()
        super().event(delta, finish)


def check(exe, mode):
    with tempfile.TemporaryDirectory(prefix="pz-large-paste-") as root, ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        server.histories = []
        server.started = threading.Event()
        server.release = threading.Event()
        server.hold = threading.Event()
        server.hold.set()
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            args, env = resize.setup(root, server.server_port)
            with resize.live.terminal(exe, args + ["--tui-mode", mode], root, env) as pty:
                pty.send(b"hold\r")
                assert server.started.wait(5), "local turn did not start"
                pty.send(b"prefix-")
                resize.live.wait_for(pty, lambda s: "prefix-" in s.text(), "draft missing")
                pty.send(b"\x1b[200~first")
                pty.settle(.1)
                pty.resize(pty.screen.cols + 29, 30)
                resized_before_end = pty.probe(resize.full_rule, 2)
                server.release.set()
                reply_before_end = pty.probe(lambda s: "ForkAck1" in s.text(), 2)
                body = b"abcdefghij" * 7300 + " at the end \u754c".encode()
                for pos in range(0, len(body), 2048):
                    pty.send(body[pos:pos + 2048])
                pty.send(b"\x1b[201~-suffix")
                resize.live.wait_for(pty, lambda s: "-suffix" in s.text(), "paste never reached the editor", 15)
                assert len(server.histories) == 1, "paste submitted before Enter"
                pty.send(b"\r")
                resize.live.wait_for(pty, lambda _: len(server.histories) == 2, "paste was never submitted", 15)
                expected = "prefix-first" + body.decode() + "-suffix"
                received = [text for role, text in server.histories[-1] if role == "user"]
                assert received and received[-1] == expected, f"expected {len(expected)} characters in second prompt, received {[len(s) for s in received]}"
                assert resized_before_end, "editor stopped repainting until the end marker arrived"
                assert reply_before_end, "provider reply stayed hidden during paste"
                print(f"PASS {mode}: resize, live reply and {len(expected)} pasted/typed characters intact")
        finally:
            server.release.set()
            server.shutdown()


if __name__ == "__main__":
    for layout in ("regular", "fullscreen"):
        check(str(Path(sys.argv[1]).resolve()), layout)
