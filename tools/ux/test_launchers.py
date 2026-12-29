#!/usr/bin/env python3
"""Exercise the UX wrappers in a disposable checkout with stand-in tools."""

import gc
import os
from pathlib import Path
import runpy
import shutil
import subprocess
import tempfile
import unittest
import warnings
from unittest.mock import patch


UX = Path(__file__).resolve().parent


@unittest.skipUnless(os.name == "posix" and shutil.which("flock"), "Linux UX tools")
class Launchers(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="launcher tests ")
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.ux = self.root / "tools" / "ux"
        self.ux.mkdir(parents=True)
        for name in ["build.sh", "zb.sh", "red_check.py", "run_pi.sh", "run_cli_cases.py"]:
            shutil.copy2(UX / name, self.ux)
        self.bin = self.root / "test tools"
        self.bin.mkdir()
        self.env = {
            "PATH": str(self.bin) + os.pathsep + os.defpath,
            "HOME": str(self.root),
            "ZIG_GLOBAL_CACHE_DIR": str(self.root / "cache directory"),
        }
        for cmd in ("zig", "pi", "other zig", "other pi"):
            exe = self.bin / cmd
            exe.write_text(
                '#!/bin/sh\nprintf "%s\\n" "$0" "$HOME" "$PI_CODING_AGENT_DIR" '
                '"$ZIG_GLOBAL_CACHE_DIR" "$@"\n',
                encoding="utf-8",
            )
            exe.chmod(0o755)

    def shell(self, name, *args):
        return subprocess.run(
            ["sh", str(self.ux / name), *args], env=self.env, cwd=self.bin,
            text=True, capture_output=True, check=True, timeout=30,
        ).stdout.splitlines()

    def test_zig_launchers_use_the_selected_tool_and_cache(self):
        for name in ("build.sh", "zb.sh"):
            for explicit in (False, True):
                with self.subTest(name=name, explicit=explicit):
                    cmd = self.bin / ("other zig" if explicit else "zig")
                    if explicit:
                        self.env["ZIG"] = str(cmd)
                    else:
                        self.env.pop("ZIG", None)
                    lines = self.shell(name, "test", "-Dtest-filter=two words")
                    self.assertEqual(lines[0], str(cmd))
                    self.assertEqual(lines[3], self.env["ZIG_GLOBAL_CACHE_DIR"])
                    self.assertIn("-Dtest-filter=two words", lines)
                    self.assertIn("test", lines)

    def test_red_check_uses_the_same_build_helper(self):
        self.env["ZIG"] = str(self.bin / "other zig")
        with patch.dict(os.environ, self.env, clear=True):
            run_tests = runpy.run_path(str(self.ux / "red_check.py"))["run_tests"]
            code, output = run_tests("two words")
        self.assertEqual(code, 0, output)
        self.assertEqual(output.splitlines()[0], self.env["ZIG"])
        self.assertIn(self.env["ZIG_GLOBAL_CACHE_DIR"], output.splitlines())
        self.assertIn("-Dtest-filter=two words", output.splitlines())

    def test_pi_uses_caller_path_and_isolated_home(self):
        expected = self.root / ".ux-run"
        for explicit in (False, True):
            with self.subTest(explicit=explicit):
                cmd = self.bin / ("other pi" if explicit else "pi")
                if explicit:
                    self.env["PI_BIN"] = str(cmd)
                lines = self.shell("run_pi.sh", "two words")
                self.assertEqual(lines[:3], [str(cmd), str(expected / "home"), str(expected / "pi-agent")])
                self.assertEqual(lines[-1], "two words")
                with patch.dict(os.environ, self.env, clear=True):
                    cli = runpy.run_path(str(self.ux / "run_cli_cases.py"))
                    env = cli["build_env"](str(expected / "home"), str(expected / "pi-agent"))
                    self.assertEqual(env["PATH"], self.env["PATH"])
                    with warnings.catch_warnings(record=True) as seen:
                        warnings.simplefilter("always", ResourceWarning)
                        result = cli["run_process"](
                            "pi", ["two words"], env, self.bin, self.root, None, 10, None,
                        )
                        gc.collect()
                    self.assertEqual([str(w.message) for w in seen if w.category is ResourceWarning], [])
                self.assertEqual(result["exit"], 0)
                self.assertEqual(result["stdout"].splitlines(), lines)

    def test_scripts_called_directly_have_execute_permissions(self):
        for name in ("build.sh", "zb.sh", "run_pi.sh", "run_pz.sh", "capture.sh", "capture_args.sh"):
            with self.subTest(name=name):
                self.assertTrue(os.access(UX / name, os.X_OK), name)


if __name__ == "__main__":
    unittest.main()
