#!/bin/sh
# Build pz (or run a filtered test) with the shared zig toolchain and cache lock.
#   tools/ux/build.sh            -> zig build
cd "$(dirname "$0")/../.." || exit 1
exec flock /tmp/pz-lock2 nice -n 10 timeout 1800 "${ZIG:-zig}" build -Dgit-hash=dev -j4 "$@"
