#!/usr/bin/env python3
"""Stage the optional, pinned CPU runtime for Chotu. Catalogs never supply native code."""
import argparse
import hashlib
import io
import os
from pathlib import Path
import tarfile
import tempfile
import time
import urllib.request
import zipfile

import pack

VERSION = "1.27.0"
BASE = f"https://github.com/microsoft/onnxruntime/releases/download/v{VERSION}/"
ARCHIVES = {
    ("linux", "x86_64"): (
        "onnxruntime-linux-x64-1.27.0.tgz", 8831605,
        "547e40a48f1fe73e3f812d7c88a948612c23f896b91e4e2ee1e232d7b468246f"),
    ("macos", "aarch64"): (
        "onnxruntime-osx-arm64-1.27.0.tgz", 32485368,
        "545e81c58152353acb0d1e8bd6ce4b62f830c0961f5b3acfedc790ffd76e477a"),
    ("windows", "aarch64"): (
        "onnxruntime-win-arm64-1.27.0.zip", 78593089,
        "a32f2650575b3c20df462e337519fd1cc4105356130d11dba9771c6f374d952f"),
    ("windows", "x86_64"): (
        "onnxruntime-win-x64-1.27.0.zip", 77086915,
        "c5c81710938e68079ff1a192b04897faabe4b43830d48f39f27ecd4e16138bfc"),
}


class SecureRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, url):
        if not url.startswith("https://"):
            raise ValueError("insecure runtime redirect")
        return super().redirect_request(req, fp, code, msg, headers, url)


def acquire(target, source=None):
    if target not in ARCHIVES:
        raise ValueError("unsupported runtime platform (set PZ_VOICE_ORT for a local library)")
    name, size, digest = ARCHIVES[target]
    if source is not None:
        with Path(source).open("rb") as f:
            data = f.read(size + 1)
    else:
        opener = urllib.request.build_opener(SecureRedirect())
        for attempt in range(3):
            try:
                with opener.open(BASE + name, timeout=120) as f:
                    data = f.read(size + 1)
                break
            except OSError:
                if attempt == 2:
                    raise
                time.sleep(2 ** attempt)
    if len(data) != size or hashlib.sha256(data).hexdigest() != digest:
        raise ValueError("wrong ONNX Runtime archive length or SHA-256")
    return data


def files(target, archive):
    platform, _ = target
    folder = ARCHIVES[target][0].rsplit(".", 1)[0]
    copy = {"LICENSE": "LICENSE", "Privacy.md": "Privacy.md", "ThirdPartyNotices.txt": "ThirdPartyNotices.txt"}
    if platform == "windows":
        copy.update({"lib/onnxruntime.dll": "onnxruntime.dll",
                     "lib/onnxruntime_providers_shared.dll": "onnxruntime_providers_shared.dll"})
        with zipfile.ZipFile(io.BytesIO(archive)) as source:
            return {dst: source.read(folder + "/" + src) for src, dst in copy.items()}
    if platform == "macos":
        folder = "./" + folder
        copy[f"lib/libonnxruntime.{VERSION}.dylib"] = "libonnxruntime.dylib"
    else:
        copy[f"lib/libonnxruntime.so.{VERSION}"] = "libonnxruntime.so"
    with tarfile.open(fileobj=io.BytesIO(archive), mode="r:gz") as source:
        result = {}
        for src, dst in copy.items():
            member = source.getmember(folder + "/" + src)
            if not member.isfile():
                raise ValueError("unexpected linked runtime file")
            with source.extractfile(member) as f:
                result[dst] = f.read()
        return result


def install(out, target, source=None):
    payload = files(target, acquire(target, source))
    pack.prepare(out)
    with tempfile.TemporaryDirectory(prefix=".voice-runtime-", dir=out.parent) as tmp:
        stage = Path(tmp) / "new"
        stage.mkdir()
        for name, data in payload.items():
            (stage / name).write_bytes(data)
        pack.publish(out, stage, tmp, set(payload))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--os", required=True)
    parser.add_argument("--arch", required=True)
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    install(args.out, (args.os, args.arch), os.environ.get("PZ_VOICE_ORT_ARCHIVE"))
    print("Installed optional ONNX Runtime CPU", VERSION)


if __name__ == "__main__":
    main()
