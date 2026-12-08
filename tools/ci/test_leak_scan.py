#!/usr/bin/env python3
"""Tests for leak_scan.py. All secrets and names here are synthetic and are
assembled at run time so this file does not trip the scan itself."""
import io
import os
import subprocess
import sys
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import leak_scan  # noqa: E402

TERM = "zor" + "bo"


def make_repo(files):
    d = tempfile.mkdtemp()
    subprocess.run(["git", "-C", d, "init", "-q"], check=True)
    for rel, text in files.items():
        p = os.path.join(d, rel)
        os.makedirs(os.path.dirname(p), exist_ok=True)
        with open(p, "w", encoding="utf-8", newline="") as f:
            f.write(text)
    subprocess.run(["git", "-C", d, "add", "-A"], check=True)
    return d


def run(root, env, extra=()):
    old = dict(os.environ)
    for k in ("PZ_LEAK_TERMS", "PZ_LEAK_TERMS_FILE"):
        os.environ.pop(k, None)
    os.environ.update(env)
    out, err = io.StringIO(), io.StringIO()
    try:
        with redirect_stdout(out), redirect_stderr(err):
            code = leak_scan.main(["--root", root, *extra])
    finally:
        os.environ.clear()
        os.environ.update(old)
    return code, out.getvalue(), err.getvalue()


class LeakScan(unittest.TestCase):
    def test_no_terms_fails_loudly(self):
        d = make_repo({"a.txt": "hello\n"})
        code, _, err = run(d, {})
        self.assertEqual(code, 2)
        self.assertIn("NO private terms", err)

    def test_clean_tree_passes(self):
        d = make_repo({"a.txt": "hello world\n"})
        self.assertEqual(run(d, {"PZ_LEAK_TERMS": TERM})[0], 0)

    def test_term_whole_token_case_insensitive_and_never_printed(self):
        d = make_repo({
            "a.txt": "x\nmail me at Bob@%s.example\nhome C:\\Users\\user\\x\n" % TERM.upper(),
            "b.txt": "%ssuffix is not a token hit\n" % TERM,
        })
        code, out, _ = run(d, {"PZ_LEAK_TERMS": TERM})
        self.assertEqual(code, 1)
        self.assertEqual(out.strip(), "a.txt:2:term")
        self.assertNotIn(TERM, out.lower())

    def test_terms_file_and_path_hit(self):
        d = make_repo({TERM + "/f.txt": "ok\n"})
        tf = os.path.join(d, "..", "terms-%d.txt" % os.getpid())
        with open(tf, "w") as f:
            f.write("# c\n%s\n" % TERM)
        code, out, _ = run(d, {"PZ_LEAK_TERMS_FILE": tf})
        os.remove(tf)
        self.assertEqual(code, 1)
        self.assertIn("path-term", out)

    def test_secret_shapes(self):
        lines = [
            "ghp_" + "a" * 24,
            "sk-" + "b" * 30,
            "sk-ant-" + "c" * 20,
            "hf_" + "d" * 32,
            "xoxb-" + "1" * 12,
            "AKIA" + "A" * 16,
            "-----BEGIN RSA " + "PRIVATE KEY-----",
            "Authorization: Bearer " + "e" * 30,
            "eyJ" + "a" * 10 + ".eyJ" + "b" * 10 + ".sig",
        ]
        d = make_repo({"s.txt": "\n".join(lines) + "\n"})
        code, out, _ = run(d, {"PZ_LEAK_TERMS": TERM})
        self.assertEqual(code, 1)
        self.assertEqual(len(out.strip().splitlines()), len(lines))

    def test_ips(self):
        ips = ["10." + "1.2.3", "172." + "16.0.9", "192." + "168.1.1", "100." + "64.0.1", "100." + "127.1.1"]
        ok = ["8.8.8.8", "100.128.0.1", "172.32.0.1", "1.2.3.4.5", "v10.1.2.3"]
        d = make_repo({"i.txt": "\n".join("ip " + i for i in ips + ok) + "\n"})
        code, out, _ = run(d, {"PZ_LEAK_TERMS": TERM})
        self.assertEqual(code, 1)
        self.assertEqual([l.split(":")[1] for l in out.strip().splitlines()], ["1", "2", "3", "4", "5"])

    def test_user_paths(self):
        bad = ["C:\\Users\\" + "al", "C:/Users/" + "al", "/Users/" + "al" + "/x", "/home/" + "al" + "/x", "C:\\\\Users\\\\" + "al"]
        good = ["C:\\Users\\user", "/home/runner/work", "/home/user/x", "/Users/user/", "C:\\Users\\Public", "/home/$USER/x"]
        d = make_repo({"p.txt": "\n".join(bad + good) + "\n"})
        code, out, _ = run(d, {"PZ_LEAK_TERMS": TERM})
        self.assertEqual(code, 1)
        self.assertEqual([l.split(":")[1] for l in out.strip().splitlines()], ["1", "2", "3", "4", "5"])

    def test_allow_entry_dies_when_line_changes(self):
        line = "reviewed %s line" % TERM
        d = make_repo({"a.txt": line + "\n"})
        allow = os.path.join(d, "allow.txt")
        h = leak_scan.line_hash(line)
        with open(allow, "w") as f:
            f.write("a.txt\tterm\t%s\n" % h)
        self.assertEqual(run(d, {"PZ_LEAK_TERMS": TERM}, ["--allow", allow])[0], 0)
        with open(os.path.join(d, "a.txt"), "w") as f:
            f.write(line + " changed\n")
        code, out, err = run(d, {"PZ_LEAK_TERMS": TERM}, ["--allow", allow])
        self.assertEqual(code, 1)
        self.assertIn("a.txt:1:term", out)

    def test_binary_content_skipped_but_path_scanned(self):
        d = make_repo({"bin.dat": "\0\0" + TERM + "\n"})
        self.assertEqual(run(d, {"PZ_LEAK_TERMS": TERM})[0], 0)


if __name__ == "__main__":
    unittest.main()
