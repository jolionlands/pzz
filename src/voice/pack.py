#!/usr/bin/env python3
"""Build a side-by-side, offline English voice pack. Used only by builders."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import time
import urllib.request

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
MODEL = "271217b2bbaed53051548071d0fa56e4de30f47c"
BASE = "https://huggingface.co/freyavoice/miskal-en/resolve/" + MODEL + "/"
ASSETS = {
    "miskal-en.lct2": (5854208, "4e33219daf775b16fc2ea7decd5d8c689e833d67d9ad525382e9876e75b1030e"),
    "miskal-en-lm.tlm": (1881486, "f1fb40d83faffa30197b8da262674967e274bce09cd88d2cea32729e2ae0053f"),
    "spm-en-1024-v1.model": (15934, "277660be595c3c99abecbcc7b5375507920cf76a6a6d7f765389cd3331f74d4f"),
    "LICENSE": (11358, "cfc7749b96f63bd31c3c42b5c471bf756814053e847c10f3eb003417bc523d30"),
}


def target(os_name, arch):
    triples = {"windows": "pc-windows-msvc", "macos": "apple-darwin", "linux": "unknown-linux-gnu"}
    if arch not in ("aarch64", "x86_64") or os_name not in triples:
        raise ValueError(f"unsupported voice target {arch}-{os_name}")
    return arch + "-" + triples[os_name]


def asset(name, source):
    size, digest = ASSETS[name]
    if source is not None:
        with (source / name).open("rb") as f:
            data = f.read(size + 1)
    else:
        for attempt in range(3):
            try:
                with urllib.request.urlopen(BASE + name, timeout=60) as f:
                    if not f.geturl().startswith("https://"):
                        raise ValueError("insecure redirect")
                    data = f.read(size + 1)
                break
            except OSError:
                if attempt == 2:
                    raise
                time.sleep(2 ** attempt)
    if len(data) != size or hashlib.sha256(data).hexdigest() != digest:
        raise ValueError("wrong length or SHA-256 for " + name)
    return data


def notices(packages):
    # Include all shipped license variants and additional terms such as Unicode.
    texts = {}
    for pkg in sorted(packages, key=lambda r: (r["name"], r["version"])):
        name = pkg["name"]
        folder = Path(pkg["manifest_path"]).parent
        files = sorted(p for p in folder.iterdir() if p.is_file() and
                       re.match(r"(licen[sc]e|notice|copyright|copying|unlicense)", p.name, re.I))
        if name == "pz-voice":
            files = [ROOT / "LICENSE"]
        elif name == "dasp_sample":
            files = [HERE / "licenses/dasp_sample.txt"]
        elif name.startswith("objc2") or name in ("block2", "dispatch2"):
            files = files or [HERE / "licenses/objc2.md"]
        if not files:
            raise ValueError("missing license for " + name)
        for path in files:
            license_text = path.read_text(encoding="utf-8").strip()
            texts.setdefault(license_text, []).append(
                f"{name} {pkg['version']} ({pkg['license'] or 'see license'})")
    blocks = [
        "pz-voice and dependencies",
        "English speech model and language model, Freya Voice AI (Apache-2.0, see LICENSE)\n"
        "https://huggingface.co/freyavoice/miskal-en/tree/" + MODEL,
        "Miskal speech engine (Apache-2.0)\n" +
        (HERE / "vendor/miskal/ORIGIN.md").read_text(encoding="utf-8").strip(),
    ]
    for body, packages in texts.items():
        blocks.append("\n".join(packages) + "\n\n" + body)
    return "\n\n".join(blocks) + "\n"


def checksums(directory, names):
    return "".join(f"{hashlib.sha256((directory / n).read_bytes()).hexdigest()}  {n}\n"
                   for n in sorted(names))


def prepare(out):
    out.parent.mkdir(parents=True, exist_ok=True)
    if out.is_symlink() or out.resolve() != out.parent.resolve() / out.name:
        raise ValueError("refusing a linked voice directory")


def publish(out, stage, tmp, files):
    (stage / "SHA256SUMS").write_bytes(checksums(stage, files).encode("ascii"))
    # Stage first. Never replace an unrelated directory or edited pack.
    old = None
    if out.exists():
        entries = list(out.iterdir())
        if entries and (set(p.name for p in entries) != files | {"SHA256SUMS"} or
                        any(p.is_symlink() or not p.is_file() for p in entries) or
                        (out / "SHA256SUMS").read_bytes() != checksums(out, files).encode("ascii")):
            raise ValueError("voice folder has unrelated or modified files")
        # Outside the temporary tree so even a failed rollback leaves
        # the last known good installation available for recovery.
        old = Path(tmp + ".previous")
        if old.exists() or old.is_symlink():
            raise FileExistsError(old)
        out.rename(old)
    try:
        stage.rename(out)
    except BaseException:
        if old is not None:
            old.rename(out)
        raise
    if old is not None:
        for entry in entries:
            (old / entry.name).unlink()
        old.rmdir()


def install(out, binary, source, licenses):
    prepare(out)
    files = set(ASSETS) | {binary.name, "THIRD_PARTY_NOTICES.txt"}
    with tempfile.TemporaryDirectory(prefix=".voice-", dir=out.parent) as tmp:
        stage = Path(tmp) / "new"
        stage.mkdir()
        shutil.copy2(binary, stage / binary.name)
        for name in ASSETS:
            (stage / name).write_bytes(asset(name, source))
        (stage / "THIRD_PARTY_NOTICES.txt").write_bytes(licenses.encode("utf-8"))
        publish(out, stage, tmp, files)


def build(triple):
    env = os.environ.copy()
    target_dir = Path(env.get("CARGO_TARGET_DIR", HERE / "target")).resolve()
    env["CARGO_TARGET_DIR"] = str(target_dir)
    paths = {
        Path.home(): "/build/user",
        ROOT: "/build/pz",
        Path(env.get("CARGO_HOME", Path.home() / ".cargo")).resolve(): "/cargo",
        target_dir: "/build/target",
    }
    flags = []
    for path, to in sorted(paths.items(), key=lambda pair: len(str(pair[0]))):
        for spelling in sorted({str(path), path.as_posix()}):
            flags.append(f"--remap-path-prefix={spelling}={to}")
    if triple.endswith("windows-msvc"):
        flags.extend(["-Ctarget-feature=+crt-static", "-Clink-arg=/Brepro"])
    env["CARGO_ENCODED_RUSTFLAGS"] = "\x1f".join(flags)
    subprocess.run(["cargo", "build", "--release", "--locked", "--target", triple],
                   check=True, env=env, cwd=HERE)
    metadata = json.loads(subprocess.check_output(
        ["cargo", "metadata", "--locked", "--offline", "--format-version", "1",
         "--filter-platform", triple], env=env, cwd=HERE))
    binary = "pz-voice.exe" if triple.endswith("windows-msvc") else "pz-voice"
    return target_dir / triple / "release" / binary, notices(metadata["packages"])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--os", required=True)
    parser.add_argument("--arch", required=True)
    args = parser.parse_args()
    binary, licenses = build(target(args.os, args.arch))
    source = os.environ.get("PZ_VOICE_MODEL_DIR")
    install(args.out, binary, Path(source) if source else None, licenses)
    print(f"Installed {binary.name} and offline English dictation assets ({MODEL[:12]})")


if __name__ == "__main__":
    main()
