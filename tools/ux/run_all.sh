#!/bin/sh
# Run every scenario on pz and pi at 120x40 and 80x24 -> .ux-run/out/<app>-<scenario>-<COLSxROWS>/
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
for size in "120 40" "80 24"; do
  set -- $size
  for app in pz pi; do
    for f in "$ROOT"/tools/ux/scenarios/*.txt; do
      n=$(basename "$f" .txt)
      rm -rf "$ROOT/.ux-run/home/.pz" "$ROOT/.ux-run/pi-agent/sessions"
      "$ROOT/tools/ux/capture.sh" $app "$f" "$ROOT/.ux-run/out/$app-$n-$1x$2" $1 $2 > "$ROOT/.ux-run/out-$app-$n-$1x$2.log" 2>&1
    done
  done
done
