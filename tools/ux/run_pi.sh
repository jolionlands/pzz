#!/bin/sh
# Run Pi 1.4.0 with an isolated agent dir + HOME inside the worktree.  Args are passed to pi.
ROOT="$(cd "$(dirname "$0")/../.." && pwd)" || exit 1
export HOME="$ROOT/.ux-run/home" PI_CODING_AGENT_DIR="$ROOT/.ux-run/pi-agent"
export PI_OFFLINE=1 PI_SKIP_VERSION_CHECK=1 PI_TELEMETRY=0
mkdir -p "$HOME" "$PI_CODING_AGENT_DIR" || exit 1
exec "${PI_BIN:-pi}" "$@"
