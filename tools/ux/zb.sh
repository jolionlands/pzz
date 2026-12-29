#!/bin/sh
# zig build helper under the shared host lock.   tools/ux/zb.sh [zig build args...]
cd "$(dirname "$0")/../.." || exit 1
exec flock /tmp/pz-lock nice -n 10 timeout 900 "${ZIG:-zig}" build "$@" -Dgit-hash=dev -j4
