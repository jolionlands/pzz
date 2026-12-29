#!/bin/sh
# Round-2 coverage run: tools/ux/run_r2.sh  (sequential, one process at a time)
#
#   sh tools/ux/run_r2.sh            # everything
#   sh tools/ux/run_r2.sh quick      # default-mode scenarios only, 120x40
#
# Default mode: every scenario on both apps at 120x40, plus narrow/unicode at 60x20 and
# session300 (stub speed 0).  Inline mode: md, long, slash, keys and narrow again with
# pz `--tui-mode regular` and Pi's own `tuiMode: "regular"` setting (UX_TUI_MODE=regular,
# written into the isolated settings.json by setup_profile.py).
#
# Results land in .ux-run/out/<app>-<scenario>-<COLSxROWS>[-inline]/ and one
# .ux-run/log-<app>-<scenario>-<COLSxROWS>[-inline].log per capture.
cd "$(dirname "$0")/../.." || exit 1
mkdir -p .ux-run/out
[ -d .ux-run/work ] || python3 tools/ux/setup_profile.py
QUICK="$1"

run() { # scen app cols rows mode [stub-speed]
  scen="$1"; app="$2"; cols="$3"; rows="$4"; mode="$5"; speed="${6:-1}"
  dir=".ux-run/out/$app-$scen-${cols}x${rows}"
  args=""
  modev=""
  [ "$mode" = inline ] && dir="$dir-inline"
  [ "$mode" = inline ] && modev=regular
  [ "$app" = pz ] && [ "$mode" = inline ] && args="--tui-mode regular"
  echo "== $scen $app ${cols}x${rows} ${mode}"
  # shellcheck disable=SC2086
  STUB_SPEED="$speed" UX_TUI_MODE="$modev" \
    tools/ux/capture.sh "$app" "tools/ux/scenarios/$scen.txt" "$dir" "$cols" "$rows" $args \
    >".ux-run/log-$app-$scen-${cols}x${rows}$([ "$mode" = inline ] && echo -inline).log" 2>&1
}

for app in pz pi; do
  for f in tools/ux/scenarios/*.txt; do
    s=$(basename "$f" .txt)
    [ "$s" = session300 ] && continue
    run "$s" "$app" 120 40
  done
  run narrow "$app" 60 20
  run unicode "$app" 60 20
  [ -n "$QUICK" ] || run session300 "$app" 120 40 default 0
done

[ -n "$QUICK" ] && exit 0

for app in pz pi; do
  for s in md long slash keys; do run "$s" "$app" 120 40 inline; done
  run narrow "$app" 60 20 inline
done

python3 tools/ux/summary.py 2>/dev/null | head -60
