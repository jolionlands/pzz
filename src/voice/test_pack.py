"""Exercise packaging with tiny fixtures. No microphone, network or model needed."""

import hashlib
from pathlib import Path
import tempfile
import unittest
import zipfile
from unittest import mock

import pack
import runtime_pack


class Packaging(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.source = self.root / "local models"
        self.source.mkdir()
        self.out = self.root / "new voice"
        self.binary = self.root / "pz-voice"
        self.binary.write_bytes(b"test helper")
        self.assets = {"LICENSE": b"terms", "model": b"weights"}
        for name, data in self.assets.items():
            (self.source / name).write_bytes(data)
        pins = {n: (len(b), hashlib.sha256(b).hexdigest()) for n, b in self.assets.items()}
        patch = mock.patch.object(pack, "ASSETS", pins)
        patch.start()
        self.addCleanup(patch.stop)

    def install(self):
        pack.install(self.out, self.binary, self.source, "test notices\n")

    def test_pin_checks_length_and_hash_before_replacing_an_existing_pack(self):
        self.install()
        self.binary.write_bytes(b"new helper")
        for damage in [b"corrupt", b"weights!", b"weight"]:
            with self.subTest(damage=damage):
                (self.source / "model").write_bytes(damage)
                with self.assertRaises(ValueError):
                    self.install()
                self.assertEqual((self.out / "model").read_bytes(), b"weights")
                self.assertEqual((self.out / "pz-voice").read_bytes(), b"test helper")
        (self.source / "model").write_bytes(b"weights")
        self.install()
        self.assertEqual((self.out / "pz-voice").read_bytes(), b"new helper")
        entries = (self.out / "SHA256SUMS").read_text().splitlines()
        self.assertEqual(4, len(entries))
        for entry in entries:
            digest, name = entry.split("  ")
            self.assertEqual(hashlib.sha256((self.out / name).read_bytes()).hexdigest(), digest)

    def test_failed_swap_rolls_back_only_the_verified_pack(self):
        self.install()
        self.binary.write_bytes(b"replacement")
        real_rename = Path.rename

        def fail_staged(path, dest):
            if path.name == "new":
                raise OSError("cannot rename")
            return real_rename(path, dest)

        with mock.patch.object(Path, "rename", fail_staged):
            with self.assertRaises(OSError):
                self.install()
        self.assertEqual((self.out / "pz-voice").read_bytes(), b"test helper")
        self.assertEqual((self.out / "model").read_bytes(), b"weights")

    def test_does_not_remove_the_backup_if_rollback_is_blocked(self):
        self.install()
        self.binary.write_bytes(b"replacement")
        real_rename = Path.rename

        def fail_swap_and_rollback(path, dest):
            if dest == self.out:
                raise OSError("destination busy")
            return real_rename(path, dest)

        with mock.patch.object(Path, "rename", fail_swap_and_rollback):
            with self.assertRaises(OSError):
                self.install()
        backups = list(self.root.glob(".voice-*.previous/pz-voice"))
        self.assertEqual([p.read_bytes() for p in backups], [b"test helper"])

    def test_unrelated_files_are_preserved(self):
        self.out.mkdir()
        extra = self.out / "keep"
        extra.write_text("other work")
        with self.assertRaises(ValueError):
            self.install()
        self.assertEqual(extra.read_text(), "other work")
        self.assertFalse((self.out / "pz-voice").exists())

    def test_tampered_directory_cannot_be_overwritten(self):
        self.install()
        (self.out / "model").write_bytes(b"edited")
        with self.assertRaises(ValueError):
            self.install()
        self.assertEqual((self.out / "model").read_bytes(), b"edited")

    def test_missing_local_file_never_falls_back_to_network(self):
        (self.source / "LICENSE").unlink()
        with mock.patch("urllib.request.urlopen", side_effect=AssertionError("network")):
            with self.assertRaises(FileNotFoundError):
                self.install()
        self.assertFalse(self.out.exists())

    def test_rejects_redirects_away_from_https_and_limits_reads(self):
        import io

        class Response(io.BytesIO):
            url = "http://example.invalid/model"

            def geturl(self):
                return self.url

            def read(self, size=-1):
                assert size == 8
                return super().read(size)

        with mock.patch("urllib.request.urlopen", return_value=Response(b"weights")):
            with self.assertRaises(ValueError):
                pack.asset("model", None)
        reply = Response(b"weights" + b"x" * 100)
        reply.url = "https://example.invalid/model"
        with mock.patch("urllib.request.urlopen", return_value=reply):
            with self.assertRaises(ValueError):
                pack.asset("model", None)

    def test_unsupported_targets_fail_closed(self):
        self.assertEqual("aarch64-pc-windows-msvc", pack.target("windows", "aarch64"))
        for os_name, arch in [("linux", "x86"), ("wasi", "wasm32"), ("linux", "arm")]:
            with self.assertRaises(ValueError):
                pack.target(os_name, arch)


class RuntimePackaging(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.out = self.root / "voice-runtime"
        self.source = self.root / "tiny.zip"
        self.target = ("windows", "aarch64")
        self.files = ["LICENSE", "Privacy.md", "ThirdPartyNotices.txt",
                      "lib/onnxruntime.dll", "lib/onnxruntime_providers_shared.dll"]
        with zipfile.ZipFile(self.source, "w") as z:
            for name in self.files + ["../unlisted.dll", "bin/unrelated.exe"]:
                z.writestr("test/" + name, b"pinned content")
        self.good = self.source.read_bytes()
        pin = ("test.zip", len(self.good), hashlib.sha256(self.good).hexdigest())
        patch = mock.patch.dict(runtime_pack.ARCHIVES, {self.target: pin})
        patch.start()
        self.addCleanup(patch.stop)

    def test_uses_only_known_files_in_a_verified_archive(self):
        runtime_pack.install(self.out, self.target, self.source)
        self.assertEqual({p.name for p in self.out.iterdir()},
                         {Path(name).name for name in self.files} | {"SHA256SUMS"})
        self.assertEqual({self.out, self.source}, set(self.root.iterdir()))
        self.assertIn("onnxruntime.dll", (self.out / "SHA256SUMS").read_text())
        runtime_pack.install(self.out, self.target, self.source)

    def test_rejects_tampering_before_archive_access(self):
        for damaged in [self.good + b"1", self.good[:-1], self.good[:-1] + b"x"]:
            self.source.write_bytes(damaged)
            with self.assertRaisesRegex(ValueError, "SHA-256"):
                runtime_pack.install(self.out, self.target, self.source)
            self.assertFalse(self.out.exists())

    def test_refuses_unknown_platform_or_downgrade(self):
        with self.assertRaises(ValueError):
            runtime_pack.acquire(("linux", "mips"))
        with self.assertRaises(ValueError):
            runtime_pack.SecureRedirect().redirect_request(
                None, None, 302, "Found", {}, "http://example.org/runtime.zip")

    def test_keeps_existing_directory_intact(self):
        self.out.mkdir()
        extra = self.out / "other"
        extra.write_bytes(b"user data")
        with self.assertRaises(ValueError):
            runtime_pack.install(self.out, self.target, self.source)
        self.assertEqual(extra.read_bytes(), b"user data")
        self.assertEqual([extra], list(self.out.iterdir()))


if __name__ == "__main__":
    unittest.main()
