#!/bin/sh
# tools/ux/long_cmp.sh pz|pi N TAG  -> capture long_resume on .ux-run/sN.jsonl, print summary
cd "$(dirname "$0")/../.." || exit 1
sh tools/ux/capture_args.sh "$1" tools/ux/scenarios/long_resume.txt ".ux-run/$3" 120 40 -- --session ".ux-run/s$2.jsonl" > ".ux-run/$3.out" 2>&1
python3 tools/ux/summ.py ".ux-run/$3/metrics.json"
tail -3 ".ux-run/$3.out"
