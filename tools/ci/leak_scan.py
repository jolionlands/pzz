#!/usr/bin/env python3
"""Scan the tracked files of a git tree for leaked personal data.

Generic rules live in this file (secret shapes, private IPv4 ranges, user
home paths).  Private terms (owner names, machine names, ...) are NEVER kept
in the repository: they come from $PZ_LEAK_TERMS_FILE (path to a file with one
term per line) or $PZ_LEAK_TERMS (newline separated list).  Without terms the
scan refuses to run, so a missing secret can never look like a clean pass.

Output is `path:line:category` only.  The matched text is never printed.

Reviewed false positives go in tools/ci/leak_allow.txt, one per line:

    <path> TAB <category> TAB <sha256 of the line, utf-8, no line ending>

An entry stops matching as soon as the line changes.

Usage: leak_scan.py [--root DIR] [--allow FILE] [--suggest-allow]
Exit: 0 clean, 1 hits, 2 usage / missing terms.
"""
import argparse
import hashlib
import os
import re
import subprocess
import sys

NEUTRAL_USERS = {
    "user", "runner", "public", "default", "all users", "username", "name", "you", "me",
    "alice", "bob", "anna", "dev", "u", "x", "fixture", "oracle", "test",
}

SECRET_PATTERNS = [
    ("secret-github", r"\bgh[pousr]_[A-Za-z0-9]{20,}|\bgithub_pat_[A-Za-z0-9_]{20,}"),
    ("secret-openai", r"\bsk-(?!ant-)(?:proj-|svcacct-|live-)?[A-Za-z0-9_-]{20,}"),
    ("secret-anthropic", r"\bsk-ant-[A-Za-z0-9_-]{16,}"),
    ("secret-hf", r"\bhf_[A-Za-z0-9]{30,}"),
    ("secret-slack", r"\bxox[abprs]-[A-Za-z0-9-]{10,}"),
    ("secret-aws", r"\b(?:AKIA|ASIA)[0-9A-Z]{16}\b"),
    ("secret-privkey", r"-----BEGIN [A-Z ]*PRIVATE KEY"),
    ("secret-bearer", r"\bBearer\s+[A-Za-z0-9._~+/=-]{24,}"),
    ("secret-jwt", r"\beyJ[A-Za-z0-9_-]{8,}\.eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]*"),
]

# Octet = 0..255 without a regex per value: range checks happen in code.
IPV4 = re.compile(r"(?<![\w.])(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})(?![\w]|\.\d)")
WIN_HOME = re.compile(r"[A-Za-z]:[\\/]+Users[\\/]+([A-Za-z0-9_][^\\/\s\"'<>*$%{}()\[\]|,;:`]*)", re.I)
MAC_HOME = re.compile(r"(?<![\w.-])/Users/([A-Za-z0-9_][^\\/\s\"'<>*$%{}()\[\]|,;:`]*)")
LIN_HOME = re.compile(r"(?<![\w.-])/home/([A-Za-z0-9_][^\\/\s\"'<>*$%{}()\[\]|,;:`]*)")


def private_ip(m):
    o = [int(g) for g in m.groups()]
    if any(x > 255 for x in o):
        return False
    a, b = o[0], o[1]
    return (
        a == 10
        or (a == 172 and 16 <= b <= 31)
        or (a == 192 and b == 168)
        or (a == 100 and 64 <= b <= 127)
        or (a == 169 and b == 254)
    )


def load_terms(env=os.environ):
    raw = ""
    path = env.get("PZ_LEAK_TERMS_FILE", "")
    if path:
        with open(path, encoding="utf-8") as f:
            raw += f.read() + "\n"
    raw += env.get("PZ_LEAK_TERMS", "")
    terms = []
    for line in raw.splitlines():
        t = line.strip()
        if t and not t.startswith("#"):
            terms.append(t)
    return sorted(set(terms), key=lambda s: (-len(s), s))


class Terms:
    """Whole-token, case-insensitive term matcher.

    Plain alphanumeric terms are looked up in the set of alphanumeric tokens of
    the line (fast on very long lines).  Terms with other characters (dots,
    spaces, dashes) use a substring prefilter and then a boundary regex."""

    def __init__(self, terms):
        self.simple = {t.lower() for t in terms if t.isalnum()}
        odd = [t for t in terms if not t.isalnum()]
        self.odd = [t.lower() for t in odd]
        self.odd_re = (
            re.compile(r"(?<![A-Za-z0-9])(?:%s)(?![A-Za-z0-9])" % "|".join(re.escape(t) for t in odd), re.I)
            if odd
            else None
        )

    def search(self, line):
        low = line.lower()
        if self.simple and not self.simple.isdisjoint(TOKEN.findall(low)):
            return True
        if self.odd_re and any(t in low for t in self.odd) and self.odd_re.search(line):
            return True
        return False


TOKEN = re.compile(r"[a-z0-9]+")


def term_regex(terms):
    return Terms(terms)


def line_hash(line):
    return hashlib.sha256(line.encode("utf-8", "replace")).hexdigest()


def scan_line(line, term_re, secret_res):
    """Return the set of categories that match this line."""
    cats = set()
    if term_re.search(line):
        cats.add("term")
    for name, rx in secret_res:
        if rx.search(line):
            cats.add(name)
    if "." in line and any(private_ip(m) for m in IPV4.finditer(line)):
        cats.add("ip-private")
    low = line.lower()
    if "users" in low or "/home/" in low:
        for rx in (WIN_HOME, MAC_HOME, LIN_HOME):
            for m in rx.finditer(line):
                if m.group(1).lower() not in NEUTRAL_USERS:
                    cats.add("user-path")
    return cats


def tracked_files(root):
    out = subprocess.run(["git", "-C", root, "ls-files", "-z"], capture_output=True, check=True).stdout
    return [f for f in out.decode("utf-8", "replace").split("\0") if f]


def load_allow(path):
    allow = {}
    if path and os.path.exists(path):
        with open(path, encoding="utf-8") as f:
            for n, line in enumerate(f, 1):
                line = line.rstrip("\r\n")
                if not line or line.startswith("#"):
                    continue
                parts = line.split("\t")
                if len(parts) != 3:
                    print("leak_allow:%d:malformed" % n, file=sys.stderr)
                    continue
                allow[tuple(parts)] = n
    return allow


def scan(root, terms, allow, only=None):
    term_re = term_regex(terms)
    secret_res = [(n, re.compile(p)) for n, p in SECRET_PATTERNS]
    hits = []  # (path, line, category, hash)
    used = set()
    skip = {"tools/ci/leak_allow.txt"}
    for rel in tracked_files(root):
        if rel in skip or (only and rel not in only):
            continue
        for cat in sorted(scan_line(rel, term_re, secret_res)):
            hits.append((rel, 0, "path-" + cat, line_hash(rel)))
        full = os.path.join(root, rel)
        try:
            with open(full, "rb") as f:
                data = f.read()
        except OSError:
            continue
        if b"\0" in data[:8192]:
            continue  # binary: only its path was scanned
        text = data.decode("utf-8", "replace")
        for n, line in enumerate(text.split("\n"), 1):
            line = line.rstrip("\r")
            if not line:
                continue
            for cat in sorted(scan_line(line, term_re, secret_res)):
                h = line_hash(line)
                key = (rel, cat, h)
                if key in allow:
                    used.add(key)
                    continue
                hits.append((rel, n, cat, h))
    stale = [(k, v) for k, v in allow.items() if k not in used]
    return hits, stale


def main(argv=None):
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", default=".")
    ap.add_argument("--allow", default=None)
    ap.add_argument("--files-from", default=None, help="scan only the tracked paths listed in this file")
    ap.add_argument("--suggest-allow", action="store_true", help="print allow-file lines for the hits (hashes only)")
    a = ap.parse_args(argv)
    root = os.path.abspath(a.root)
    allow_path = a.allow or os.path.join(root, "tools", "ci", "leak_allow.txt")
    terms = load_terms()
    if not terms:
        print("leak_scan: NO private terms: set PZ_LEAK_TERMS_FILE or PZ_LEAK_TERMS. Refusing to pass.", file=sys.stderr)
        return 2
    hits, stale = scan(root, terms, load_allow(allow_path), set(open(a.files_from, encoding="utf-8").read().splitlines()) if a.files_from else None)
    for (rel, n, cat, h) in sorted(hits):
        if a.suggest_allow:
            print("%s\t%s\t%s" % (rel, cat, h))
        else:
            print("%s:%d:%s" % (rel, n, cat))
    for (k, n) in stale:
        print("leak_allow.txt:%d:stale-allow-entry" % n, file=sys.stderr)
    print("leak_scan: %d hit(s), %d private term(s) loaded" % (len(hits), len(terms)), file=sys.stderr)
    return 1 if hits else 0


if __name__ == "__main__":
    sys.exit(main())
