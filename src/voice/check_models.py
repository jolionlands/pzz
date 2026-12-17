"""Check a packaged registry, model downloads, offline selections and WAV synthesis.

Use temporary settings, fixed text and a synthetic clip. Never open an audio device.
"""
import hashlib
import io
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import time
import wave

from check_pack import require


def check(directory, sample):
    source = directory / ("pz-voice.exe" if os.name == "nt" else "pz-voice")
    prompt = b"Hello, world. The code was changed. Two warnings remain."
    with tempfile.TemporaryDirectory(prefix="voice controls ") as tmp:
        root = Path(tmp).resolve()
        settings = root / "model selections"
        env = dict(os.environ, PZ_VOICE_DIR=str(settings))
        env.pop("PZ_VOICE_ORT", None)
        shutil.copytree(directory, root / "voice")
        binary = root / "voice" / source.name

        def invoke(*args, data=b"", success=True, reason=None):
            result = subprocess.run([binary, *args], env=env, input=data, capture_output=True,
                                    cwd=root, timeout=240)
            require(result.returncode == (0 if success else 1), "unexpected result for " + args[0] +
                    " " + result.stderr[:160].decode(errors="replace"))
            if not success:
                require(not result.stdout and b"Voice operation failed." in result.stderr,
                        "missing diagnostic or nonempty output on failure")
                if reason:
                    require(reason in result.stderr, "wrong diagnostic for " + args[0])
            return result.stdout

        def models(*args, **kw):
            return invoke("--models", *args, **kw).decode().strip()

        def listing():
            rows = [line.split("\t") for line in models("list").splitlines()]
            require(len(rows) >= 6 and all(len(r) == 7 and re.fullmatch("[0-9a-f]{64}", r[6])
                                           for r in rows), "bad catalog")
            return {r[1]: r for r in rows}

        initial = listing()
        require(initial["system"][2] == initial["miskal-en"][2] == "active", "wrong default")
        require(initial["chotu-heart"][2] == "available", "voices must be opt-in")
        require(invoke("--manage-v1", data=b"list\n").startswith(b"OK\tstt\t"), "management failed")
        models("use", "miskal-fast")
        require(listing()["miskal-fast"][2] == "active", "STT not persisted")
        require(b"TEXT " in invoke("--wav", sample), "fast model did not transcribe")
        models("use", "chotu-heart", success=False)
        for cmd in ("install chotu-heart", "registry https://example.org/models.json"):
            response = invoke("--manage-v1", data=f"offline {cmd}\n".encode())
            require(response.startswith(b"ERR\toffline: voice"), "offline mode attempted a download")
        models("install", "chotu-heart", "0" * 64, success=False)
        for attempt in range(3):
            try:
                models("install", "chotu-heart", initial["chotu-heart"][6])
                break
            except RuntimeError:
                if attempt == 2:
                    raise
                time.sleep(2 ** attempt)
        rows = listing()
        require(rows["chotu-heart"][2] == rows["miskal-fast"][2] == "active", "lost independent selection")
        invoke("--render", data=prompt, success=False, reason=b"Install the Chotu voice-runtime pack")
        shutil.copytree(directory.parent / "voice-runtime", root / "voice-runtime")

        # A publisher can offer a new ID without recompiling or replacing the installed app.
        catalog = json.loads(Path(__file__).with_name("catalog.json").read_bytes())
        example = next(m for m in catalog["models"] if m["id"] == "chotu-heart")
        example.update(id="new-voice", name="New reader")
        custom = root / "future voices.json"
        custom.write_text(json.dumps({"version": 1, "models": [example]}), encoding="utf-8")
        models("registry", str(custom))
        picker = invoke("--manage-v1", data=b"list\n")
        require(b"registry\tlocal file\n" in picker and b"future voices" not in picker,
                "registry indicator missing or leaked a file path")
        rows = listing()
        require(rows["new-voice"][2] == "installed", "cache not shared")
        models("refresh")
        custom.unlink()
        models("refresh", success=False)
        models("use", "new-voice", rows["new-voice"][6])
        models("registry", "default")
        require(listing()["new-voice"][2] == "active", "lost a saved selection")
        started = time.monotonic()
        wav = invoke("--render", data=prompt)
        elapsed = round((time.monotonic() - started) * 1000)
        with wave.open(io.BytesIO(wav), "rb") as reader:
            frames = reader.getnframes()
            require((reader.getframerate(), reader.getnchannels(), reader.getsampwidth()) == (24000, 1, 2)
                    and 24000 < frames < 24000 * 30, "wrong PCM output")
            pcm = reader.readframes(frames)
            require(len(pcm) == frames * 2 and len(set(pcm)) > 64, "missing speech")
        # Damage a pinned weight without changing its size. Do not use a device.
        asset = next(a for a in example["assets"] if a["role"] == "voice")
        path = settings / asset["sha256"]
        actual = path.read_bytes()
        require(hashlib.sha256(actual).hexdigest() == asset["sha256"], "missing verified weight")
        path.write_bytes(bytes([actual[0] ^ 1]) + actual[1:])
        invoke("--render", data=prompt, success=False, reason=b"Model files missing or corrupt")
        models("reset")
        rows = listing()
        require(rows["system"][2] == rows["miskal-en"][2] == "active", "reset failed")
        print("Voice registry OK, custom selection persisted, corrupt voice rejected")
        print("Chotu mono 24000 Hz", frames, "frames", elapsed, "ms", hashlib.sha256(wav).hexdigest())


if __name__ == "__main__":
    check(Path(sys.argv[1]).resolve(strict=True), Path(sys.argv[2]).resolve(strict=True))
