#!/usr/bin/env python3
"""Print one line per mark from a capture's metrics.json."""
import json, sys
m = json.load(open(sys.argv[1]))
for k, v in m.items():
    ft = v.get("first_text_s", {})
    print(f"{k:9s} dur={v.get('duration_s', 0):.3f}s bytes={v.get('bytes')} frames={v.get('distinct_frames')} rows_mean={v.get('rows_changed_mean')} first={list(ft.values())}")
