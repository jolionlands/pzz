#!/bin/sh
# Build pz (or run a filtered test) with the shared zig toolchain and cache lock.
#   tools/ux/build.sh            -> zig build
cd "$(dirname "$0")/../.." || exit 1
export PATH=/home/user/tools/zig-x86_64-linux-0.17.0:$PATH ZIG_GLOBAL_CACHE_DIR=/home/user/zig-gcache
exec flock /tmp/pz-lock2 nice -n 10 timeout 1800 zig build -Dgit-hash=dev -j4 "$@"
