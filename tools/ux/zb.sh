#!/bin/sh
# zig build helper under the shared host lock.   tools/ux/zb.sh [zig build args...]
cd "$(dirname "$0")/../.." || exit 1
export PATH=/home/user/tools/zig-x86_64-linux-0.17.0:$PATH ZIG_GLOBAL_CACHE_DIR=/home/user/zig-gcache
exec flock /tmp/pz-lock nice -n 10 timeout 900 zig build "$@" -Dgit-hash=dev -j4
