"""Verify TUI startup Git/jj subprocess selection on Windows.

Usage: python startup-vcs-conpty.py pz.exe path/to/stub-cli.exe
The recording executable is built from src/test/stub_cli.zig by zig build test.
"""
import argparse
import importlib.util
import json
import os
from pathlib import Path
import shutil
import sys
import tempfile

sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("startup", Path(__file__).with_name("startup-time-conpty.py"))
startup = importlib.util.module_from_spec(spec)
spec.loader.exec_module(startup)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("exe", type=Path)
    parser.add_argument("stub", type=Path)
    opts = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="pz-vcs-") as tmp:
        root = Path(tmp)
        project, profile, bin_dir = root / "project", root / "profile", root / "bin"
        cwd = project / "nested"
        cwd.mkdir(parents=True)
        profile.mkdir()
        bin_dir.mkdir()
        # The plain-folder case needs a genuinely clean ancestry.
        for ancestor in (cwd, *cwd.parents):
            if any((ancestor / name).exists() for name in (".git", ".jj", "HEAD")):
                raise RuntimeError("Test TEMP must be outside repository markers")
        model = {"baseUrl": "http://127.0.0.1:9/v1", "api": "openai-completions", "apiKey": "fixture",
                 "models": [{"id": "stub", "name": "stub", "contextWindow": 32000, "maxTokens": 1024}]}
        (profile / "models.json").write_text(json.dumps({"providers": {"fixture": model}}), encoding="utf-8")
        for tool in ("git", "jj"):
            shutil.copyfile(opts.stub, bin_dir / (tool + ".exe"))
            (bin_dir / (tool + ".conf")).write_text(
                f"log={bin_dir / (tool + '.log')}\nformat=joined\nexit=1\n", encoding="utf-8")
        env = {k: v for k, v in os.environ.items()
               if k.upper() in ("PATH", "PATHEXT", "SYSTEMROOT", "SYSTEMDRIVE", "WINDIR", "COMSPEC", "TEMP", "TMP")}
        env.update(PATH=str(bin_dir) + os.pathsep + os.environ["PATH"], HOME=tmp, USERPROFILE=tmp,
                   APPDATA=tmp, LOCALAPPDATA=tmp, PI_CODING_AGENT_DIR=str(profile), PI_TELEMETRY="0",
                   PI_SKIP_VERSION_CHECK="1", PZ_SKIP_VERSION_CHECK="1")
        args = ["--no-session", "--no-mcp", "--offline", "--pi-profile", str(profile),
                "--model", "fixture/stub", "--no-context-files", "--no-skills"]
        for case in ("plain", "gitfile", "override"):
            if case == "gitfile":
                (project / ".git").write_text("gitdir: elsewhere\n", encoding="utf-8")
            elif case == "override":
                (project / ".git").unlink()
                env["GIT_DIR"] = str(root / "explicit.git")
            for tool in ("git", "jj"):
                (bin_dir / (tool + ".log")).unlink(missing_ok=True)
            startup.measure(opts.exe.resolve(), cwd, args, env, 30)
            git_log = bin_dir / "git.log"
            git_calls = git_log.read_text(encoding="utf-8") if git_log.exists() else ""
            if (bin_dir / "jj.log").exists():
                raise AssertionError(f"{case}: unexpected jj subprocess")
            if case == "plain" and git_calls:
                raise AssertionError("plain directory launched Git")
            if case != "plain" and ("branch --show-current" not in git_calls or
                                    "rev-parse --show-toplevel" not in git_calls):
                raise AssertionError(f"{case}: missing branch or approval-root subprocess")
            print(f"PASS VCS startup subprocesses, {case}", flush=True)


if __name__ == "__main__":
    main()
