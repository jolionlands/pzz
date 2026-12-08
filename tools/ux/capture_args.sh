#!/bin/sh
# Like capture.sh but forwards extra args to the app (after `--`).  Args starting with `.ux-run/` are
# made absolute (the app runs in .ux-run/work).
#   tools/ux/capture_args.sh pz|pi STEPS.txt OUTDIR COLS ROWS -- --session .ux-run/s300.jsonl
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
APP="$1"; STEPS="$2"; OUT="$3"; COLS="$4"; ROWS="$5"; shift 5
[ "$1" = "--" ] && shift
for a in "$@"; do
  shift
  case "$a" in .ux-run/*) a="$ROOT/$a" ;; esac
  set -- "$@" "$a"
done
python3 "$ROOT/tools/ux/setup_profile.py" >/dev/null
mkdir -p "$ROOT/.ux-run"
python3 "$ROOT/tools/ux/stub_provider.py" --speed "${STUB_SPEED:-1}" --log "$ROOT/.ux-run/stub.log" >"$ROOT/.ux-run/stub.out" 2>&1 &
STUB=$!
sleep 0.7
python3 "$ROOT/tools/ux/tuicap.py" --cols "$COLS" --rows "$ROWS" --out "$OUT" --cwd "$ROOT/.ux-run/work" \
  "$STEPS" -- "$ROOT/tools/ux/run_$APP.sh" "$@"
kill $STUB 2>/dev/null
wait $STUB 2>/dev/null
exit 0
