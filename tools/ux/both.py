#!/usr/bin/env python3
"""both.py SCEN SNAP... [--size 120x40] [--tail N]: print pz and Pi snapshots (non-blank rows, trimmed)."""
import os, sys
a = sys.argv[1:]
size, tail = "120x40", 14
if "--squash" in a:
    a.remove("--squash")
if "--size" in a:
    i = a.index("--size"); size = a[i + 1]; del a[i:i + 2]
if "--tail" in a:
    i = a.index("--tail"); tail = int(a[i + 1]); del a[i:i + 2]
scen, snaps = a[0], a[1:]
root = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", ".ux-run", "out")
for s in snaps:
    for app in ("pz", "pi"):
        p = os.path.join(root, f"{app}-{scen}-{size}", s + ".txt")
        print(f"##### {app} {scen} {s}")
        try:
            L = open(p).read().split("\n")
        except OSError:
            print("(missing)"); continue
        print(L[0][:100])
        body = [" ".join(x.split()) if len(a) and "--squash" in sys.argv else x.rstrip()[:120] for x in L[1:] if x.strip()]
        print("\n".join(body[-tail:]))
