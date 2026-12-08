#!/usr/bin/env python3
"""Print pz and pi snapshots for a scenario/snapshot (trimmed).  show.py SCEN SNAP [SIZE] [--md]"""
import os
import sys

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
args = [a for a in sys.argv[1:] if not a.startswith("--")]
md = "--md" in sys.argv
scen, snap = args[0], args[1]
size = args[2] if len(args) > 2 else "120x40"
only = [a.split("=")[1] for a in sys.argv if a.startswith("--app=")]
tail = [int(a.split("=")[1]) for a in sys.argv if a.startswith("--tail=")]
for app in (only or ("pz", "pi")):
    p = f"{ROOT}/.ux-run/out/{app}-{scen}-{size}/{snap}.txt"
    if not os.path.exists(p):
        print(f"[{app}] missing {p}")
        continue
    lines = open(p).read().split("\n")
    head, body = lines[0], lines[1:]
    while body and not body[-1].strip():
        body.pop()
    while body and not body[0].strip():
        body.pop(0)
    body = [l[:120].rstrip() for l in body]
    out, blank = [], 0
    for l in body:
        blank = blank + 1 if not l.strip() else 0
        if blank <= 1:
            out.append(l)
    out = [l for l in out if l.strip(" \u2591\u2588") or not l.strip()]  # drop scrollbar-only rows
    if tail:
        out = out[-tail[0]:]
    elif len(out) > 30 and not md:
        out = out[:8] + ["   [...]"] + out[-20:]
    head = head.replace(ROOT, "")
    print(f"--- {app}: {head}" if not md else f"{app} ({head})")
    print("\n".join(out))
