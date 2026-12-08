#!/usr/bin/env python3
"""One line per captured run: exit status, first output, frames, failures, key metrics."""
import glob
import json
import os

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
for d in sorted(glob.glob(f"{ROOT}/.ux-run/out/*")):
    try:
        m = json.load(open(d + "/metrics.json"))
    except Exception as e:  # noqa: BLE001
        print(os.path.basename(d), "NO METRICS", e)
        continue
    t = m["_terminal"]
    extra = {k: (v.get("first_text_s"), v["distinct_frames"], v["full_repaint_frames"], v["ed2_clears"],
                 v["blank_flicker_frames"]) for k, v in m.items() if not k.startswith("_")}
    print(os.path.basename(d), "exit", t["exit_status"], "t0", round(t["first_output_s"] or -1, 2),
          "frames", t["total_frames"], "fffd", t["replacement_chars"], "fail", t["failures"], extra,
          "unh", dict(list(t["unhandled"].items())[:3]))
