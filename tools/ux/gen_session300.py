#!/usr/bin/env python3
"""Generate scenarios/session300.txt: 150 turns (300 messages) then scroll checks. Run with STUB_SPEED=0."""
import os
L = ["waitidle 0.7 15"]
for i in range(150):
    L += [f'type "turn {i}"', "key enter", "sleep 0.15", "waitidle 0.3 10"]
L += ["snap 00-after-300", "mark scroll", "key pgup", "sleep 0.3", "snap 01-pgup",
      "key pgup pgup pgup", "sleep 0.3", "snap 02-pgup3", "key pgdn", "sleep 0.3", "snap 03-pgdn",
      "key ctrl+home", "sleep 0.5", "snap 04-ctrl-home", "key ctrl+end", "sleep 0.5", "snap 05-ctrl-end",
      "wheel up 5", "sleep 0.3", "snap 06-wheel", "endmark", 'type "typing after long"', "sleep 0.3", "snap 07-type"]
open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "scenarios", "session300.txt"), "w").write("\n".join(L) + "\n")
