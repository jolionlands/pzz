#!/bin/sh
# Capture one scenario on one app, starting (and stopping) the stub provider around it.
#   tools/ux/capture.sh pz|pi STEPS.txt OUTDIR [COLS ROWS] [APP ARG...]
# e.g. tools/ux/capture.sh pz tools/ux/scenarios/md.txt .ux-run/out/pz-md 120 40
#      tools/ux/capture.sh pz tools/ux/scenarios/slash.txt .ux-run/out/pz-slash-inline 120 40 \
#        --tui-mode regular
#
# Every capture starts from a clean session store (both apps write sessions into the
# isolated profile dir), so a startup snapshot is the same whatever ran before.
# For Pi's inline layout set UX_TUI_MODE=regular, which setup_profile.py writes into
# the isolated settings.json as `tuiMode` (Pi's own setting, settings-manager.js:987).
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
APP="$1"; STEPS="$2"; OUT="$3"; COLS="${4:-120}"; ROWS="${5:-40}"
[ -n "$OUT" ] || { echo "usage: capture.sh pz|pi STEPS.txt OUTDIR [COLS ROWS [ARG...]]"; exit 2; }
shift 5 2>/dev/null || shift $#
rm -rf "$ROOT/.ux-run/pi-agent/sessions" "$ROOT/.ux-run/home/.pz"
python3 "$ROOT/tools/ux/setup_profile.py" >/dev/null
mkdir -p "$ROOT/.ux-run"
rm -rf "$OUT"
python3 "$ROOT/tools/ux/stub_provider.py" --speed "${STUB_SPEED:-1}" --log "$ROOT/.ux-run/stub.log" >"$ROOT/.ux-run/stub.out" 2>&1 &
STUB=$!
sleep 0.7
python3 "$ROOT/tools/ux/tuicap.py" --cols "$COLS" --rows "$ROWS" --out "$OUT" --cwd "$ROOT/.ux-run/work" \
  "$STEPS" -- "$ROOT/tools/ux/run_$APP.sh" "$@"
kill $STUB 2>/dev/null
wait $STUB 2>/dev/null
exit 0
