# Round 2: c05b-01/02/03/04 process ownership and completion

## Changes

- **01** `pi_shell.zig:169-209`, `tools/bash.zig:663-741`: signal the process
  group first, then the immutable owned PID on **any** group error. Propagate a
  PID error (apart from an already absent process at the outer cleanup boundary).
  Windows starts trusted `GetSystemDirectoryW()/taskkill.exe /F /T /PID` with
  `CreateProcessW`, detached/hidden; creation errors propagate, its handles are
  closed, and there is no synchronous taskkill wait. Capture PID before a wait can
  clear `child.id`. Cleanup still signals descendants after the shell is reaped.
- **02** `event_loop.zig:203-204,280-365,461-543,1187-1196`: recheck stop after
  pending-read publication; retry targeted synchronous and overlapped cancellation
  across the check-to-ReadFile race; join only an already signaled thread. A
  terminal `GetOverlappedResult` owns release of the OVERLAPPED and stack buffer.
  `ERROR_NOT_FOUND`, cancellation success and `IO_INCOMPLETE` are not terminal
  receipts. Both unregister/deinit use this path. Checked wait/query/cancel errors
  fail closed; a 2000 ms stop watchdog panics without freeing live reader state.
  This watchdog is not Pi's unchanged 100 ms byte-rearmed idle-drain grace.
- **03** `bash.zig:517-519,791-801,812-837,870-982,1040-1073`: pre-abort after
  timeout validation but before environment/shell/cwd/spawn; live abort/deadline
  checks after shell exit and before **every** EOF/grace completion decision.
  Callbacks run before the clock sample; a new exit returns immediately to loop
  head. Pi reads yield after at most 64 KiB, native still drains ready input.
  Post-spawn sink/OOM/setup failures retain ownership and kill/reap the child;
  registration/unregistration errors propagate. `waitFinal` remains used by the
  actual loop, not just by its portable regression.
- **04** `bash.zig:1353-1435`, `pi_shell.zig:90-118`: status is `?u32`, pending is
  a separate tagged case, and every signaled DWORD including 259, `0x80000000`
  and `0xffffffff` survives. Only an unavailable code takes Pi's success branch.
  Production conversion and display use the portable tested helpers; numeric
  failures render unsigned on Windows. Native termination policy/texts stay on
  their own path.

Pi source (relative to `.parity-notes/pi/pi-coding-agent/dist/`):
`utils/shell.js:184-209` (async taskkill and group/PID fallback),
`core/tools/bash.js:40-44,65-109,253-263` (pre-abort, live stop, final texts/status),
`utils/child-process.js:3,60-103` (100 ms byte-rearmed idle grace).

## Tests

- Portable: absent-group fallback; non-ESRCH group failure and PID-error
  propagation; post-exit abort/deadline ordering; missing/zero/high/full DWORD
  conversion plus rendered statuses.
- Seven Windows bridge tests (`event_loop.zig:1588-1834`): delayed terminal
  cancellation, cancel-before-issue, checked error/watchdog ownership, sync quiet
  reader, immediate unregister with a two-lifecycle handle-count control,
  overlapped unregister/deinit, and an exited child with a quiet inherited writer.
  These are bounded fixtures, not a load or stress test.
- Windows `bash.zig:3211-3555`: all DWORD bits plus actual cmd.exe children;
  pre-aborted invalid executable/cwd; 68 KiB finite Pi/native read-budget control;
  acknowledged two-write sink/OOM failures observed with an independent process
  handle; final-output callback abort/deadline after independently observed shell
  exit. The latter uses two named events and a synthetic PID file to force
  `pollChild` before the final read; a native control must still succeed. A
  callback delay crosses the deadline, not a busy loop or background generator.
- Existing Pi stdin/tree tests, native handler controls, Git ordering, environment
  secrets/markers/scanner, exit grace and abort texts retain their expectations.
  New snapshots use ohsnap; no existing result expectation was relaxed.

## RED / GREEN evidence (pass/fail/skip)

| Label | Counts | Result |
|---|---:|---|
| `c05b-r2-red-process-pid-fallback` | 0/1/0 | absent group incorrectly ended signaling |
| `c05b-r2-red-process-all-group-errors` | 0/1/0 | non-ESRCH group error skipped owned PID |
| `c05b-r2-process-cancel-red2` | 0/1/0 | exit prematurely disabled live abort |
| `c05b-r2-red-dword-sentinel` | 0/1/0 | full-bit numeric exit incorrectly became success |
| `c05b-r2-green-shell-dword-final` | 9/0/1 | final portable process + preserved shell group |

`c05b-r2-process-cancel-red` was a compile error before the valid `red2` run.
`c05b-r2-process-bridge-red-arm64/x64` were expected **compile failures** for
missing ownership helpers, not executed REDs. Subsequent `bridge-green1/2` and
`process-witness/final/final2` receipts were compile-only. Latest receipts:

- `c05b-r2-green-process-drain-arm-final` / `-x64-final`: emitted successfully.
- `c05b-r2-green-bridge-final-arm` / `-x64`: emitted successfully.

`c05b-r2-green-process-drain-arm` selected the external CTRL_BREAK fixture via an
accidentally broad `bash` filter; missing `ctrl_break_child_path` made it a fixture
compile failure, not a test failure. The final filter narrows to self-contained
native handler controls. No helper path or runner file was fabricated.

**All Windows counts remain unexecuted (not 0-failure runtime claims).** The new
actual-loop witness compiles on both targets but requires Windows execution.

## Exact lead roots / filters (both Windows ARM64 and x64)

1. `src/core/pi_shell.zig`: `c05b`.
2. `src/core/tools/bash.zig`: `c05b`, extra filters `CA1B bash`, `bash handler`.
3. `src/core/event_loop.zig`: `c05b-r2 process bridge:`, extra filters
   `bridged pipe`, `windows reaper: WAIT_FAILED`.

With the lead's existing CTRL_BREAK helper build option, also retain native tests
`bash runChild on windows: CTRL_BREAK reaches the child before TerminateProcess`,
`bash post-spawn sink failure reaps its actual no-window child before returning`,
`bash post-spawn allocation failure preserves OOM and reaps its actual no-window child`,
and `plan backend actual no-window child cancels and is reaped`. The in-worktree
scoped runner cannot supply that helper; this is an explicit execution gate, not a
reason to weaken those tests or edit build_options.
