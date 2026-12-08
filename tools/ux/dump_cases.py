#!/usr/bin/env python3
"""Print the captured CLI audit cases in a readable form."""
import os
import sys

root = sys.argv[1] if len(sys.argv) > 1 else ".tmp/ux-audit3"
only = sys.argv[2:] if len(sys.argv) > 2 else None
limit = 2500

for case in sorted(os.listdir(root)):
    path = os.path.join(root, case)
    if not os.path.isdir(path) or case == "sandbox":
        continue
    if only and not any(o in case for o in only):
        continue
    for binary in ("pi", "pz"):
        d = os.path.join(path, binary)
        if not os.path.isdir(d):
            continue
        code = open(os.path.join(d, binary + ".code")).read().strip()
        out = open(os.path.join(d, binary + ".out"), encoding="utf-8", errors="replace").read()
        err = open(os.path.join(d, binary + ".err"), encoding="utf-8", errors="replace").read()
        print("=" * 70)
        print("%s / %s   exit=%s" % (case, binary, code))
        print("--- stdout (%d bytes)" % len(out))
        print(out[:limit])
        print("--- stderr (%d bytes)" % len(err))
        print(err[:limit])
