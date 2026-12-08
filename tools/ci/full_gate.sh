#!/usr/bin/env bash
# Full gate with a record (plan P2.2), POSIX side. The Windows twin is full_gate.ps1.
#
# Runs the whole test suite once at the commit that is checked out and writes a gate record:
# a small JSON file that says what was tested (the git tree), where, how many tests ran, and
# whether the gate is green. The install script (tools/install/install-laptop.ps1) refuses a
# commit without a green record from each gate host.
#
# The gate is red when
#   - the build exits with anything but 0, or a test failed, crashed or leaked;
#   - the run did not end within --timeout and was ended;
#   - the log has no "Build Summary" line with a test count, or its counts do not add up;
#   - fewer tests ran than in the baseline and no --reason says why;
#   - there is no baseline to compare with.
#
#   tools/ci/full_gate.sh --zig /opt/zig-0.17.0/zig --git-hash 77dbc86
#   tools/ci/full_gate.sh --from-log run.log --exit 0 --tree <40 hex> --git-hash 77dbc86
#
# Options
#   --zig PATH             the compiler (default: zig on PATH)
#   --git-hash HASH        passed to the build as -Dgit-hash (default: the short commit)
#   --timeout SECONDS      end the run, with every process under it, after this long and record
#                          it red (default 2400, as full_gate.ps1 -TimeoutSec)
#   --nice N               niceness of the run (default 10)
#   --log FILE             where the run's output goes (default: a new temporary file)
#   --out DIR              where the record is written (default: docs/gates in the tree)
#   --baseline FILE        the record to compare with (default: the newest green record of this
#                          platform in --out)
#   --baseline-executed N  compare with this number of executed tests instead of a record
#   --reason TEXT          why fewer tests ran than in the baseline; repeatable
#   --from-log FILE        write the record for a run that already happened; needs --exit (the
#                          build's exit code, or the word timeout) and --tree, takes --commit,
#                          --platform, --host, --zig-version, --started, --finished
#
# Exit: 0 green, 1 red (the record is written either way), 2 the gate could not be run.
set -u
set -o pipefail

die() {
    echo "full_gate: $*" >&2
    exit 2
}

# One line of text as a JSON string. `plain` has refused control characters before this runs.
json_string() {
    local text=$1
    text=${text//\\/\\\\}
    text=${text//\"/\\\"}
    printf '"%s"' "$text"
}

json_list() {
    local first=1 item
    printf '['
    for item in "$@"; do
        if [[ $first == 1 ]]; then first=0; else printf ', '; fi
        json_string "$item"
    done
    printf ']'
}

# The value of a whole-number key of a record, or nothing.
record_number() {
    sed -n "s/.*\"$2\"[[:space:]]*:[[:space:]]*\\([0-9][0-9]*\\).*/\\1/p" "$1" | head -n 1
}

is_green() {
    grep -q '"verdict"[[:space:]]*:[[:space:]]*"green"' "$1"
}

# Text that goes into the record has to be one printable line.
plain() {
    if [[ $2 =~ [[:cntrl:]] ]]; then die "$1 may not hold control characters"; fi
}

sha256_of() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | cut -d' ' -f1
    else
        shasum -a 256 "$1" | cut -d' ' -f1
    fi
}

zig=zig
git_hash=
timeout_s=2400
niceness=10
log=
out=
baseline=
baseline_executed=
reasons=()
from_log=
exit_code=
tree=
commit=
platform=
host=
zig_version=
started=
finished=

while [[ $# -gt 0 ]]; do
    option=$1
    case $option in
        --zig|--git-hash|--timeout|--nice|--log|--out|--baseline|--baseline-executed|--reason|--from-log|--exit|--tree|--commit|--platform|--host|--zig-version|--started|--finished)
            [[ $# -ge 2 ]] || die "$option needs a value"
            value=$2
            shift 2
            ;;
        -h|--help)
            sed -n '2,35p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *) die "unknown option: $option" ;;
    esac
    case $option in
        --zig) zig=$value ;;
        --git-hash) git_hash=$value ;;
        --timeout) timeout_s=$value ;;
        --nice) niceness=$value ;;
        --log) log=$value ;;
        --out) out=$value ;;
        --baseline) baseline=$value ;;
        --baseline-executed) baseline_executed=$value ;;
        --reason) reasons+=("$value") ;;
        --from-log) from_log=$value ;;
        --exit) exit_code=$value ;;
        --tree) tree=$value ;;
        --commit) commit=$value ;;
        --platform) platform=$value ;;
        --host) host=$value ;;
        --zig-version) zig_version=$value ;;
        --started) started=$value ;;
        --finished) finished=$value ;;
    esac
done

now() { date -u +%Y-%m-%dT%H:%M:%SZ; }

[[ -n $platform ]] || platform=$(uname -s | tr '[:upper:]' '[:lower:]')-$(uname -m)
[[ -n $host ]] || host=$(hostname)
[[ -z $baseline || -z $baseline_executed ]] || die "give --baseline or --baseline-executed, not both"
[[ -z $baseline_executed || $baseline_executed =~ ^[0-9]+$ ]] || die "--baseline-executed needs a whole number"
[[ $timeout_s =~ ^[0-9]+$ && $timeout_s -gt 0 ]] || die "--timeout needs a whole number of seconds above 0"

# Every process under $1, the parent before its children.
tree_of() {
    local child
    echo "$1"
    command -v pgrep >/dev/null 2>&1 || return 0
    for child in $(pgrep -P "$1"); do tree_of "$child"; done
}

# The build while it runs (`run_build`), or nothing.
build_pid=

# Ends the build: its process group, and every process listed under it, for a child that left
# the group (a PTY test's pz starts a session of its own).
end_build() {
    [[ -n $build_pid ]] || return 0
    local pids
    pids=$(tree_of "$build_pid")
    kill -KILL -- "-$build_pid" 2>/dev/null
    # shellcheck disable=SC2086 # one process id per word
    kill -KILL $pids 2>/dev/null
    wait "$build_pid" 2>/dev/null
    build_pid=
}

# The build runs in a process group of its own, so the terminal's Ctrl-C does not reach it: a
# gate that is interrupted, stopped or hung up on ends it before it exits, and a gate that exits
# any other way while it runs ends it too.
trap 'end_build; exit 130' INT
trap 'end_build; exit 143' TERM
trap 'end_build; exit 129' HUP
trap 'end_build' EXIT

# Runs the build under the time limit, as a job of its own process group (`set -m`), so that
# the group can be ended (`end_build`). Sets exit_code, and timed_out when the run was ended.
run_build() {
    set -m
    nice -n "$niceness" "$zig" build test "-Dgit-hash=$git_hash" --summary all >"$log" 2>&1 &
    build_pid=$!
    set +m
    local deadline=$((SECONDS + timeout_s))
    while kill -0 "$build_pid" 2>/dev/null; do
        if [[ $SECONDS -ge $deadline ]]; then
            echo "full_gate: the run did not end within $timeout_s s; ending it" >&2
            end_build
            timed_out=1
            exit_code=-1
            return
        fi
        sleep 1
    done
    wait "$build_pid"
    exit_code=$?
    build_pid=
}

timed_out=0
if [[ -n $from_log ]]; then
    [[ -f $from_log ]] || die "no such log: $from_log"
    if [[ $exit_code == timeout ]]; then
        timed_out=1
        exit_code=-1
    fi
    [[ $exit_code =~ ^-?[0-9]+$ ]] || die "--from-log needs --exit with the build's exit code, or the word timeout"
    [[ $tree =~ ^[0-9a-f]{40}$ ]] || die "--from-log needs --tree with the 40-digit git tree"
    log=$from_log
    [[ -n $out ]] || die "--from-log needs --out"
    [[ -n $finished ]] || finished=$(now)
    [[ -n $started ]] || started=$finished
    command_line="zig build test -Dgit-hash=$git_hash --summary all"
else
    root=$(git rev-parse --show-toplevel 2>/dev/null) || die "not in a git tree (use --from-log for a run without one)"
    cd "$root" || die "cannot enter $root"
    dirty=$(git status --porcelain --untracked-files=no | wc -l)
    [[ $dirty -eq 0 ]] || die "the tree has $dirty changed files; a record names a commit, so commit or drop them first"
    tree=$(git rev-parse 'HEAD^{tree}')
    commit=$(git rev-parse HEAD)
    [[ -n $git_hash ]] || git_hash=$(git rev-parse --short HEAD)
    [[ -n $out ]] || out=$root/docs/gates
    [[ -n $log ]] || log=$(mktemp "${TMPDIR:-/tmp}/full_gate.XXXXXX.log")
    zig_version=$("$zig" version 2>/dev/null) || die "cannot run $zig"
    command_line="zig build test -Dgit-hash=$git_hash --summary all"
    started=$(now)
    echo "full_gate: $command_line at tree $tree, log $log, at most $timeout_s s" >&2
    run_build
    finished=$(now)
fi
[[ -z $commit || $commit =~ ^[0-9a-f]{40}$ ]] || die "--commit needs the 40-digit commit"
plain --platform "$platform"
plain --host "$host"
plain --git-hash "$git_hash"
plain --zig-version "$zig_version"
plain --started "$started"
plain --finished "$finished"
[[ $platform != */* && $platform != *' '* ]] || die "--platform may not hold a slash or a space"
for reason in ${reasons[@]+"${reasons[@]}"}; do
    plain --reason "$reason"
    [[ -n ${reason// /} ]] || die "--reason may not be empty"
done
mkdir -p "$out" || die "cannot create $out"

# --- what the log says ---------------------------------------------------------------------

summary=$(grep -a '^Build Summary:' "$log" | tail -n 1 | tr -d '\r')
have_summary=0
passed=0
total=0
skipped=0
failed=0
# What the summary counts besides passed and skipped, in its own words: "1 failed", "1 crashed".
not_ok=()
if [[ $summary =~ ([0-9]+)/([0-9]+)\ tests\ passed(.*)$ ]]; then
    have_summary=1
    passed=${BASH_REMATCH[1]}
    total=${BASH_REMATCH[2]}
    rest=${BASH_REMATCH[3]}
    rest=${rest#*\(}
    rest=${rest%\)*}
    IFS=',' read -r -a parts <<<"$rest"
    for part in ${parts[@]+"${parts[@]}"}; do
        if [[ $part =~ ^\ *([0-9]+)\ (.+)$ ]]; then
            count=${BASH_REMATCH[1]}
            word=${BASH_REMATCH[2]}
            case $word in
                skipped) skipped=$count ;;
                # A test that leaked has also passed or failed: it is named, not added.
                leaked) not_ok+=("$count tests leaked") ;;
                *)
                    failed=$((failed + count))
                    not_ok+=("$count tests $word")
                    ;;
            esac
        fi
    done
fi
executed=$((total - skipped))

# The step tree follows the summary line; a failing run also prints its test lines before it.
binaries=
binaries_pass=0
binaries_total=0
while IFS= read -r line; do
    p=0; s=0; f=0; t=0
    if [[ $line =~ ([0-9]+)\ pass ]]; then p=${BASH_REMATCH[1]}; fi
    if [[ $line =~ ([0-9]+)\ skip ]]; then s=${BASH_REMATCH[1]}; fi
    if [[ $line =~ ([0-9]+)\ fail ]]; then f=${BASH_REMATCH[1]}; fi
    if [[ $line =~ \(([0-9]+)\ total\) ]]; then t=${BASH_REMATCH[1]}; fi
    # Whatever is neither passed nor skipped (failed, crashed, ...) counts as failed.
    if [[ $t -gt 0 ]]; then f=$((t - p - s)); fi
    [[ -z $binaries ]] || binaries+=", "
    binaries+="{\"pass\": $p, \"skip\": $s, \"fail\": $f, \"total\": $t}"
    binaries_pass=$((binaries_pass + p))
    binaries_total=$((binaries_total + t))
done < <(awk '/^Build Summary:/ { seen = NR } { lines[NR] = $0 } END { for (i = seen + 1; i <= NR && seen; i++) print lines[i] }' "$log" | tr -d '\r' | grep -a 'run test.*[0-9] pass')

# --- the baseline --------------------------------------------------------------------------

baseline_record=
if [[ -z $baseline && -z $baseline_executed ]]; then
    # Record names carry the finish time, so the last name is the newest record.
    shopt -s nullglob
    candidates=("$out"/"$platform"-*.json)
    shopt -u nullglob
    for ((i = ${#candidates[@]} - 1; i >= 0; i--)); do
        if is_green "${candidates[i]}"; then
            baseline=${candidates[i]}
            break
        fi
    done
fi
if [[ -n $baseline ]]; then
    [[ -f $baseline ]] || die "no such baseline record: $baseline"
    is_green "$baseline" || die "the baseline record is not green: $baseline"
    baseline_executed=$(record_number "$baseline" tests_executed)
    [[ -n $baseline_executed ]] || die "the baseline record has no tests_executed: $baseline"
    baseline_record=$(basename "$baseline")
fi

# --- the verdict ---------------------------------------------------------------------------

problems=()
if [[ $timed_out == 1 ]]; then
    problems+=("the run did not end in its time and was ended")
elif [[ $exit_code != 0 ]]; then
    problems+=("the build exited with $exit_code")
fi
if [[ $have_summary == 0 ]]; then
    problems+=("the log has no Build Summary line with a test count")
else
    for entry in ${not_ok[@]+"${not_ok[@]}"}; do problems+=("$entry"); done
    [[ $((passed + skipped + failed)) == "$total" ]] || problems+=("the summary does not add up: $passed passed, $skipped skipped, $failed failed of $total")
    [[ $binaries_total == "$total" && $binaries_pass == "$passed" ]] || problems+=("the test binaries add up to $binaries_pass passed of $binaries_total, the summary says $passed of $total")
    if [[ -z $baseline_executed ]]; then
        problems+=("no baseline: pass --baseline or --baseline-executed")
    elif [[ $executed -lt $baseline_executed && ${#reasons[@]} -eq 0 ]]; then
        problems+=("$((baseline_executed - executed)) fewer tests ran than in the baseline ($executed against $baseline_executed) and no --reason says why")
    fi
fi
if [[ ${#problems[@]} -eq 0 ]]; then verdict=green; else verdict=red; fi

log_sha256=$(sha256_of "$log")
stamp=$(printf '%s' "$finished" | tr -d ':-')
record=$out/$platform-$stamp-${tree:0:12}.json
{
    printf '{\n'
    printf '  "schema": 1,\n'
    printf '  "verdict": "%s",\n' "$verdict"
    printf '  "platform": %s,\n' "$(json_string "$platform")"
    printf '  "host": %s,\n' "$(json_string "$host")"
    printf '  "tree": "%s",\n' "$tree"
    printf '  "commit": "%s",\n' "$commit"
    printf '  "git_hash": %s,\n' "$(json_string "$git_hash")"
    printf '  "archive_sha256": "",\n'
    printf '  "zig": %s,\n' "$(json_string "$zig_version")"
    printf '  "command": %s,\n' "$(json_string "$command_line")"
    printf '  "started": %s,\n' "$(json_string "$started")"
    printf '  "finished": %s,\n' "$(json_string "$finished")"
    printf '  "exit": %s,\n' "$exit_code"
    printf '  "tests_passed": %s,\n' "$passed"
    printf '  "tests_skipped": %s,\n' "$skipped"
    printf '  "tests_failed": %s,\n' "$failed"
    printf '  "tests_total": %s,\n' "$total"
    printf '  "tests_executed": %s,\n' "$executed"
    printf '  "binaries": [%s],\n' "$binaries"
    printf '  "baseline_record": %s,\n' "$(json_string "$baseline_record")"
    printf '  "baseline_executed": %s,\n' "${baseline_executed:-null}"
    printf '  "reasons": %s,\n' "$(json_list ${reasons[@]+"${reasons[@]}"})"
    printf '  "problems": %s,\n' "$(json_list ${problems[@]+"${problems[@]}"})"
    printf '  "log_sha256": "%s"\n' "$log_sha256"
    printf '}\n'
} >"$record" || die "cannot write $record"

echo "full_gate: $verdict: $passed passed, $skipped skipped, $failed failed of $total; baseline executed ${baseline_executed:-none}; record $record"
for problem in ${problems[@]+"${problems[@]}"}; do
    echo "full_gate: red: $problem"
done
[[ $verdict == green ]]
