#!/bin/sh
# Run from the worktree root. Never use the Node on PATH.
set -eu
# Empty repository boundary prevents Pi's resource discovery walking above the fixture cwd.
mkdir -p tools/ext_oracle/.sandbox/home tools/ext_oracle/.sandbox/agent tools/ext_oracle/.sandbox/tmp 'tools/ext_oracle/.sandbox/cwd with space/.git'
export HOME="$PWD/tools/ext_oracle/.sandbox/home" USERPROFILE="$PWD/tools/ext_oracle/.sandbox/home"
export APPDATA="$HOME/appdata" LOCALAPPDATA="$HOME/localappdata" XDG_CONFIG_HOME="$HOME/config"
export TEMP="$PWD/tools/ext_oracle/.sandbox/tmp" TMPDIR="$PWD/tools/ext_oracle/.sandbox/tmp"
export PI_CODING_AGENT_DIR="$PWD/tools/ext_oracle/.sandbox/agent" TZ=UTC
export JITI_FS_CACHE=0 NO_COLOR=1 TERM=dumb
exec .parity-notes/oracle/node --permission --preserve-symlinks --preserve-symlinks-main \
  --allow-fs-read=.parity-notes/oracle/node_modules --allow-fs-read=tools/ext_oracle \
  --allow-fs-write=tools/ext_oracle \
  tools/ext_oracle/harness.mjs "$@"
