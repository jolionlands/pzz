#!/bin/sh
# Materialize the pi-ai 1.4.0 dist tree from the reference commit into a scratch
# directory so the azure oracle can import the real writer modules with node.
#
# usage: sh tools/azure_oracle/materialize.sh <out_dir> [ref]
#
# The scratch directory is throw-away: it is never committed (see .gitignore).
set -eu
out=${1:?usage: materialize.sh <out_dir> [ref]}
ref=${2:-integ-1.4}
root=$(cd "$(dirname "$0")/../.." && pwd)
cd "$root"
mkdir -p "$out"
git ls-tree -r --name-only "$ref" .pi-ref/1.4.0/pi-ai/dist |
while read -r f; do
    case "$f" in
        *.js | *.json | *.d.ts) ;;
        *) continue ;;
    esac
    mkdir -p "$out/$(dirname "$f")"
    git show "$ref:$f" >"$out/$f"
done
