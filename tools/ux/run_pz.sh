#!/bin/sh
# Run pz in Pi-profile mode against the isolated profile dir in the worktree.  Args go to pz.
#
# The binary is $ROOT/zig-out/bin/pz, or a copy kept at .ux-run/bin/pz: this host's reaper wipes
# zig-out/ (and .zig-cache/) a minute or two after a build, far sooner than a capture run takes,
# so build.sh is followed by a copy and the copy wins when it is newer than zig-out.
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
export HOME="$ROOT/.ux-run/home" PI_CODING_AGENT_DIR="$ROOT/.ux-run/pi-agent"
mkdir -p "$HOME"
BIN="$ROOT/zig-out/bin/pz"
if [ -x "$ROOT/.ux-run/bin/pz" ] && { [ ! -x "$BIN" ] || [ "$ROOT/.ux-run/bin/pz" -nt "$BIN" ]; }; then
  BIN="$ROOT/.ux-run/bin/pz"
fi
exec "$BIN" --pi-profile "$PI_CODING_AGENT_DIR" "$@"
