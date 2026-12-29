"""Run native, offline speech inference on the CI fixture, never on a microphone."""

import hashlib
import os
from pathlib import Path
import platform
import re
import shutil
import statistics
import struct
import subprocess
import sys
import tempfile
import time

import pack


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def check(directory, sample):
    binary = "pz-voice.exe" if os.name == "nt" else "pz-voice"
    names = {*pack.ASSETS, binary, "THIRD_PARTY_NOTICES.txt"}
    require({p.name for p in directory.iterdir()} == names | {"SHA256SUMS"}, "unexpected files")
    manifest = (directory / "SHA256SUMS").read_bytes()
    require(pack.checksums(directory, names).encode() == manifest, "bad manifest")
    for name in pack.ASSETS:
        pack.asset(name, directory)
    notices = (directory / "THIRD_PARTY_NOTICES.txt").read_text(encoding="utf-8")
    require("lct-engine" in notices and "dasp_sample" in notices, "missing notices")
    code = (directory / binary).read_bytes()
    for private in (pack.ROOT, Path.home()):
        for path in {str(private), private.as_posix()}:
            for enc in ("utf-8", "utf-16le"):
                require(path.encode(enc) not in code, "local build path in helper")
    if os.name == "nt":
        offset = struct.unpack_from("<I", code, 60)[0]
        machine = struct.unpack_from("<H", code, offset + 4)[0]
        arch = os.environ.get("RUNNER_ARCH", platform.machine()).upper()
        require(machine == {"X64": 0x8664, "AMD64": 0x8664, "ARM64": 0xAA64}[arch], "wrong PE target")
    print("Helper", len(code), "bytes", hashlib.sha256(code).hexdigest())
    print("Complete pack", sum(f.stat().st_size for f in directory.iterdir()), "bytes")

    # Spaces in the installed path must work. Alter only the isolated copy.
    with tempfile.TemporaryDirectory(prefix="voice probe ") as tmp:
        kit = Path(tmp) / "local voice"
        shutil.copytree(directory, kit)

        def decode():
            return subprocess.run([kit / binary, "--wav", sample], cwd=tmp,
                                  env=dict(os.environ, PZ_VOICE_DIR=str(Path(tmp) / "settings")),
                                  stdin=subprocess.DEVNULL, capture_output=True, timeout=120)

        timings = []
        for _ in range(5):
            start = time.monotonic()
            result = decode()
            timings.append(round((time.monotonic() - start) * 1000))
            lines = result.stdout.decode().splitlines()
            require(result.returncode == 0 and len(lines) == 2 and lines[0] in
                    ("DECODING", "DECODING SLOW") and lines[1].startswith("TEXT "), "bad response")
            # One synthetic phrase. Allow small pronunciation and CPU differences.
            words = set(re.findall("[a-z]+", lines[1].lower()))
            require(len(words & {"open", "file", "run", "tests"}) >= 3, "unrecognizable speech")
        print("Speech time including startup (ms)", timings, "median", statistics.median(timings))
        damaged = kit / "spm-en-1024-v1.model"
        data = damaged.read_bytes()
        damaged.write_bytes(data[:-1] + bytes([data[-1] ^ 1]))
        result = decode()
        require(result.returncode != 0 and result.stdout.splitlines()[-1:] == [b"ERROR model"]
                and b"TEXT " not in result.stdout, "accepted a corrupt model")


if __name__ == "__main__":
    check(Path(sys.argv[1]).resolve(strict=True), Path(sys.argv[2]).resolve(strict=True))
