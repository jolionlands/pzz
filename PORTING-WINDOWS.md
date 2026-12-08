# pz Windows Port — Plan & Ground Truth (2026-10-14)

## Goal
Build pz (Zig 0.15.1 TUI agent harness, 138 files / ~29k LoC) for
`x86_64-windows` and `aarch64-windows` while keeping `x86_64-linux-gnu` green.
Host: ARM64 Windows laptop; x64 exes run under Prism emulation.

## Toolchain
- Phases 1–4 build with zig **0.15.1** (pz's pinned minimum):
  `C:\zig\z151\zig-x86_64-windows-0.15.1\zig.exe` and
  `https://ziglang.org/download/0.15.1/zig-aarch64-windows-0.15.1.zip`.
  Rationale: the Windows port and two majors of std drift must not be debugged at once —
  0.15.1-green is the regression baseline that isolates drift failures.
- **Phase 5 (toolchain modernization, runs after phase 4): bump to zig 0.17.0** — released
  2026-10-01, toolchains already staged at `C:\zig\zig-x86_64-windows-0.17.0\` and
  `C:\zig\zig-aarch64-windows-0.17.0\`. Known drift from 0.15→0.17: `std.process.argsAlloc`
  removed (src/main.zig uses it), zcheck dep may need hash/build.zig updates, plus whatever
  0.16/0.17 release notes list. Phase 5 must end with BOTH windows targets + linux-gnu
  building green on 0.17.0 and the smoke tests re-passing. 0.15.1 stays the fallback.
- build.zig.zon: zcheck dep hash was stale upstream — already patched in this tree to
  `zcheck-0.1.0-Px1biqfWAACMYPXbbytGNG8-bE6dy3Qa0rF9Xgzyk0pe` (correct for both 0.15.1 AND 0.16).
- ReleaseFast builds need `-Dgit-hash=$(git rev-parse --short HEAD)` (build.zig requirement).

## Verified blockers (0.15.1, x86_64-windows, in order)
1. ~~stale zcheck hash~~ (fixed)
2. `update.zig:1051` `std.c.getpid()` → libc not linked: add `exe.linkLibC()` after ALL
   five `b.addExecutable` blocks in build.zig (exe, agent_exit_harness, agent_child_harness, +2).
3. `runtime.zig:1698` `TuiHooks.stdin_fd: std.posix.fd_t = std.posix.STDIN_FILENO` — POSIX-only types.
4. `event_loop.zig:10` unconditional `@compileError("unsupported OS: need kqueue or epoll")` — THE core port.
5. Likely more POSIX sites behind these (lazy compilation hides them).

## Survey inventory (ground truth)
- event_loop.zig = 665 lines, kqueue/epoll backends. Multiplexes: sockets, wake pipe
  (pipe2 NONBLOCK|CLOEXEC), timerfd timers (timer_fds array), SIGCHLD (signalfd /
  kqueue EVFILT_SIGNAL). Callers: `src/app/bg.zig`, `src/app/runtime.zig`,
  `src/core/agent.zig`, `src/core/providers/http_client.zig`, `src/core/tools/bash.zig`,
  `src/core/tools/web.zig`, `src/tests.zig`.
- POSIX surface counts across src/: fd_t 65, close 57, socket_t 56, write 35,
  posix.system 28, SOCK 25, read 24, POLL 22, pipe 21, getenv 18, errno 16, SIG 15,
  Kevent 14, kill 13, IPPROTO 13, socket 12, poll 12, pollfd 11, F 11, pid_t 9.
  std.c: W 5, sigprocmask 3, getpid 3, SO 2.
- Files ALREADY carrying `builtin.os.tag == .windows` branches (author anticipated Windows
  in the periphery): bg.zig, config.zig, agent.zig, context.zig, fs_secure.zig,
  auth_load.zig, models.zig, proc_transport.zig, retry_state.zig, session_file.zig.
  fs_secure.zig has real windows paths plus some `error.Unsupported` spots to finish.
- Process spawn already uses `std.process.Child` (cross-platform) — no fork/posix_spawn port needed.
- TUI raw mode lives in `src/modes/tui/term.zig` (termios) — needs SetConsoleMode +
  ENABLE_VIRTUAL_TERMINAL_PROCESSING + SetConsoleCtrlHandler + resize handling.

## Windows event-loop design (phase 2 contract)
- Preserve the PUBLIC API of EventLoop so callers compile unchanged; if the API must change,
  document exact call sites in this file instead of editing callers (phase 4 integrates).
- **Single wait mechanism (mandatory, advisor-reviewed): WSAPoll for everything.** Do NOT mix
  WaitForMultipleObjects with WSAPoll — they are different wait primitives and cannot block atomically.
  - Sockets: WSAPoll directly.
  - Wake pipe: replace with a self-connected loopback UDP socketpair (classic Windows trick);
    reader threads for anonymous pipes (blocking ReadFile) and console input drain their queues
    INTO the wake socketpair's writer — the main loop stays fd-oriented, preserving the API.
  - Timers: min-heap of deadlines folded into the WSAPoll timeout parameter. No waitable-timer
    handles (strictly simpler, one fewer primitive).
  - SIGCHLD: per-process reaping thread or process-exit callbacks (bg.zig onExit hook at :619).
  - Console input is RECORD-based, not a byte stream: reader thread uses ReadConsoleInput and
    translates KEY_EVENT records into VT sequences the TUI understands; resize arrives as
    WINDOW_BUFFER_SIZE_EVENT records (Windows has no SIGWINCH).
- Console raw mode: SetConsoleMode + ENABLE_VIRTUAL_TERMINAL_PROCESSING; ctrl-c via SetConsoleCtrlHandler.
- Process groups: bg.zig kill(-pgid) has no Windows equivalent — use Job Objects
  (CreateJobObject, AssignProcessToJobObject, TerminateJobObject) plus the reaping thread.
## Rules (all phases)
- Branch `windows-port`. Commit after every green compile. Never leave linux build broken:
  `zig build -Dtarget=x86_64-linux-gnu` must succeed after each commit (debug ok; add -Dgit-hash for ReleaseFast).
- Ownership to avoid write conflicts: phase 1 = build.zig + everything EXCEPT event_loop.zig,
  http_client.zig, term.zig, proc_transport.zig. Phase 2 = event_loop.zig + http_client.zig only.
  Phase 3 = term.zig, proc_transport.zig, bg.zig, fs_secure.zig, config.zig, session paths.
  Phase 4 = everything (integration).
- Smoke test headless only: `pz --version`, `pz --help`, `pz --print` with a STUB provider via
  PZ_PROVIDER_CMD (echo script). NO real API keys — Hub base-url support is a separate follow-up.
- Interactive TUI rendering is a MANUAL verification item on this host (record-based console input
  is hard to script); a scripted VT check (pipe canned input, assert rendered output) is a bonus.
- Linux regression target: `zig build -Dtarget=x86_64-linux-gnu` with linkLibC is UNVERIFIED from
  a Windows host — if glibc cross-linking fails, fall back to `x86_64-linux-musl` and record that
  choice here.
- **Phase 2 gate: before phase 4 may start, event_loop must have a standalone test harness
  (src/tests or a test step) covering: timer fires, wake socketpair wakes, socket-readable event,
  child-exit reaping — passing on BOTH x86_64-linux-gnu and x86_64-windows targets.**
- Package: zip zig-out/bin/pz.exe for both targets + final status in this file.

## Phase-2 addendum (from phase 1, commit 9a721e7)

Phase 1 (build hygiene) is done for all phase-1-owned files. Both gates were
re-run after the commit; every remaining compile error lives in phase-2/3
files. Two linux-gate blockers are in YOUR files — they are pre-existing
latent defects from upstream 83aa0ae (verified: the linux-gnu build was
already red at the branch base before phase 1 touched anything), and one of
them is *exposed* by phase 1's linkLibC change, so phase 2 must fix them to
make the linux half of the dual-target gate green:

1. `src/core/event_loop.zig:245` and `:524` — `sigaddset(&mask, posix.SIG.CHLD)`
   with `mask: posix.sigset_t`. With libc now linked (build.zig does this on
   every target), `posix.sigset_t` on linux-gnu is glibc's `[16]c_ulong`, but
   the code calls the raw-kernel `std.os.linux.sigaddset(set: *const [1]c_ulong, ...)`
   → `[16]c_ulong` vs `[1]c_ulong` pointer-cast error at both sites. Fix
   options for phase 2: use the libc `std.c.sigaddset` (matches
   `std.c.sigprocmask` already used at :244), or mask/cast to the kernel
   `[1]c_ulong` set — verify which arity is semantically correct for 0.15.1
   (glibc sigset is 128 bytes, kernel set is 64 bits). This is libc-linkage
   dependent, so it appears on linux-gnu only after phase 1's linkLibC.
2. `src/core/providers/http_client.zig:319` — `rdr.takeDelimiter('\n')` does
   not exist in zig 0.15.1 std.Io.Reader (only takeDelimiterInclusive /
   takeDelimiterExclusive). Fix mirrors the one phase 1 applied to the
   identical call in `src/core/agent.zig` recvDeadline (commit 9a721e7):
   `takeDelimiterExclusive('\n')` + map `error.EndOfStream` to the old
   null-at-EOF path, keep ReadFailed/StreamTooLong handling identical.

Phase 1 also added `src/core/wake_pair.zig` (pipe2 on POSIX, self-connected
loopback UDP socketpair on windows; signal/drain/close + asFd/asSocket
helpers, nonblocking + close-on-exec). Phase 2 may reuse or absorb it for the
event-loop wake socketpair — its call.

Phase-1 gate evidence (zig 0.15.1):
- Baseline linux-gnu at 83aa0ae (before phase 1): 6 errors — std.c libc
  linkage ×2 (update.zig getpid, sigprocmask refs), agent.zig:765 fcntl
  c_int/usize, http_client.zig:319 takeDelimiter ×2, sandbox.zig:43
  macOS-only compileError.
- After 9a721e7, `zig build -Dtarget=x86_64-windows`: 4 errors, all
  phase-2/3-owned — event_loop.zig:10/94/103 and std posix.fchmod via
  fs_secure.zig:30 `Dir.chmod` (phase 3: `has_executable_bit` is comptime
  false on windows, so guard the chmod like bash.zig:1048 does).
- After 9a721e7, `zig build -Dtarget=x86_64-linux-gnu` and
  `zig build check -Dtarget=x86_64-linux-gnu` (full test graph): 4 errors,
  all phase-2-owned (event_loop.zig:245/524, http_client.zig:319 ×2 compile
  units). Zero errors from phase-1 files on both targets.
- glibc cross-link was never reached (source errors precede linking); musl
  fallback not needed so far.

## Phase-3 addendum (console, process transport, bg job objects, paths)

Phase 3 complete. Owned files: term.zig, proc_transport.zig, bg.zig,
fs_secure.zig, config.zig (session/state env fallbacks).

### What landed

- **term.zig**: windows console backend. `size()` accepts a console HANDLE
  (also tolerates comptime STDxxx_FILENO ints so ask.zig keeps compiling);
  raw mode via SetConsoleMode (drops LINE_INPUT/ECHO/PROCESSED_INPUT, keeps
  WINDOW_INPUT|EXTENDED_FLAGS) + ENABLE_VIRTUAL_TERMINAL_PROCESSING on
  stdout; ctrl-c via SetConsoleCtrlHandler (claims CTRL_C_EVENT only while
  raw mode is active; close/break keep default handling); resize via
  GetConsoleScreenBufferInfo polling in pollResize (first call primes, later
  calls report real size changes). POSIX paths byte-identical.
- **proc_transport.zig**: windows shell resolution
  `resolveShellWindows` (pub, reused by bg.zig): bash.exe on PATH, then
  Git-for-Windows defaults (ProgramFiles/ProgramFiles(x86)/LocalAppData
  Programs), then PowerShell fallback (`-NoProfile -NonInteractive -Command`).
  PZ_PROVIDER_CMD Windows behavior documented in-code: command string is
  handed verbatim to the resolved shell; bash keeps POSIX `bash -lc`
  semantics, the PowerShell fallback breaks POSIX-isms (documented). killAndWait:
  Windows = Child.kill (TerminateProcess) + wait; kill(-pgid) group semantics
  are bg.zig's Job Objects. POSIX path unchanged.
- **bg.zig**: Manager wake pipe -> phase-1 wake_pair (pipe2 is void-O on
  windows); Job Objects replace kill(-pgid): CreateJobObjectW +
  KILL_ON_JOB_CLOSE + AssignProcessToJobObject at spawn, TerminateJobObject
  in stop/deinit (fallback: TerminateProcess on the direct child handle),
  GetProcessId for the journal pid; recoverStale Windows = OpenProcess +
  TerminateProcess + WaitForSingleObject (KILL_ON_JOB_CLOSE makes stale
  entries from previous runs already-dead); waitWake polls the wake socket
  via wake_pair.asSocket (WSAPoll needs WSAStartup - done by wake_pair.make);
  child pid via GetProcessId (Child.id is a HANDLE on windows); spawn argv
  via buildShellArgv (bash/PowerShell); spawn-dependent bg tests gated
  `if (builtin.os.tag == .windows) return;` (POSIX shell semantics); non-spawn
  tests run on windows.
- **fs_secure.zig**: ensureDirAt/ensureDirPath chmod gated behind comptime
  windows branch (fchmod is a compile error there; ACL hardening = follow-up);
  ensureDirPath windows branch uses makePath directly (handles drive-letter
  absolute paths) + openDirAbsolute verification. createConfined windows
  branch documented (createFileAt semantics, no O_NOFOLLOW/nlink checks).
- **config.zig**: Env.fromProcess windows fallbacks: HOME -> USERPROFILE,
  TMPDIR -> TEMP -> TMP, XDG_STATE_HOME -> LOCALAPPDATA (journal state lands
  in %LOCALAPPDATA%/pz/jobs - same .pz layout as POSIX XDG_STATE_HOME).
  POSIX behavior unchanged.
- **proc_transport/bg windows runtime-validated on this host** via a throwaway
  probe (since removed): bg.Manager start -> bash -lc printf -> wake poll ->
  drainDone(exited, code 0, log file written) -> stop -> TerminateJobObject ->
  sent -> reaped (code 1) -> clean deinit; term.zig 3/3 unit tests pass
  natively; fs_secure.zig 13/13 unit tests pass natively.

### Latent windows errors surfaced (NOT phase-3 files - for phase 4)

With fs_secure's fchmod poison and phase-2's event_loop errors fixed, lazy
analysis now reaches two pre-existing latent windows errors in unowned files:

1. `src/core/tools/bash.zig:396` - `std.posix.O{ .NONBLOCK = true }`:
   std.posix.O is void on windows (libc target); setNonblock needs a windows
   branch (e.g. ioctlsocket FIONBIO via ws2_32) or a comptime gate.
2. `src/core/context.zig:157` - switch on path_guard.openFileInDir's inferred
   error set lists SymLinkLoop/NotDir which std.fs.Dir.openFile does not
   produce on windows; needs an error-set-aware switch or explicit error set
   on openFileInDir.

### Gate results (zig 0.15.1, private cache dirs)

- `zig build check -Dtarget=x86_64-windows`: only bash.zig:396 +
  context.zig:157 remain (both unowned, see above). ZERO errors from
  term.zig / proc_transport.zig / bg.zig / fs_secure.zig / config.zig.
- `zig build -Dtarget=x86_64-linux-gnu`: green (0 errors).
- `zig build check -Dtarget=x86_64-linux-gnu`: green (0 errors).

## Final status (phase 4 — integration, smoke, packaging)

Phase 4 landed on top of 9a721e7 / 7740bc2 / 948ab29 (phases 1-3). Commits:
27964a8 (gate 1), f155ca8 (gate 2), 8544109 (gate 3), f5cca5a (gate 4),
1d4a22d (gate 5), c52e356 (windows test-graph compile fixes), final = docs + package.

### Phase-4 ported surface
- bash.zig windows child lifecycle: pollChild/reapChild via
  WaitForSingleObject/GetExitCodeProcess (waitpid equivalents), signalChild via
  TerminateProcess (TERM == KILL; AccessDenied -> ProcessNotFound, mirroring
  std Child.killWindows), statusToFinal windows exit-code semantics (DWORD;
  0xFFFFFFFF sentinel = "bash terminated"), child/thread handle close at
  runChild exit, setNonblock no-op on windows (event-loop bridge owns pipe
  async), readFd drains via EventLoop.bridgeRead (posix.read passthrough on
  POSIX - single code path). SIG.KILL escalation is posix-only.
- context.zig:157: openFileInDir's inferred error set differs per OS (windows
  is the fail-closed AccessDenied stub), so the switch is now an anyerror
  name-match helper (absentContextFile); windows denial maps to "absent"
  (matches hasSecureFile). POSIX semantics unchanged.
- oauth_callback.zig setRecvTimeout: windows branch (fd_t HANDLE -> SOCKET
  cast, SO_RCVTIMEO as DWORD ms, best-effort like POSIX).
- env.zig (new): cross-platform getenv. std.posix.getenv is a compile error on
  windows (WTF-16 env); image.zig, color_detect.zig, theme.zig, runtime.zig
  (version-check + editor env) and version.zig now route through it. POSIX
  behavior unchanged (zero-copy getenv).
- Test-graph windows compile fixes: web.zig socket nonblocking via
  ws2_32.ioctlsocket(FIONBIO) + wake_pair.asFd fd comparison; syslog test
  mocks return typed dummy SOCKETs; input.zig Reader test sentinel
  INVALID_HANDLE_VALUE + notify-pipe tests SkipZigTest (posix.pipe2 harness);
  runtime wake-pipe pollfd asSocket + pipe2 TUI retry test gated;
  agent fd-inheritance test and pty_harness import gated POSIX-only;
  bash chmod test gated by std.fs.has_executable_bit.

### Gate results (zig 0.15.1, x64 host)
1. `zig build -Dtarget=x86_64-windows` (Debug): GREEN (exe).
2. Harness: `zig build test-eventloop` (windows host run): 6/6 scenarios
   pass. `zig build eventloop-harness -Dtarget=x86_64-linux-gnu`: compiles
   clean (linux execution impossible on this host - no WSL/QEMU/Docker;
   compile-only evidence, same as phase 2).
3. `zig build -Doptimize=ReleaseFast -Dtarget=x86_64-windows -Dgit-hash=...`:
   GREEN. `--version` -> `pz 0.1.8 (<hash>)` exit 0; `--help` exit 0.
4. aarch64 toolchain staged at C:\zig\zig-aarch64-windows-0.15.1;
   `zig build -Doptimize=ReleaseFast -Dtarget=aarch64-windows -Dgit-hash=...`:
   GREEN. aarch64 pz.exe --version exit 0 (Prism emulation).
5. Smoke (x86_64, ReleaseFast, stub provider via PZ_PROVIDER_CMD, bash.exe
   resolved by proc_transport, --no-config):
   - `--print "..."` -> stub text rendered, exit 0 (full agent loop:
     transport spawn, event-loop IO, stream parse, render).
   - `--mode json` -> JSONL session/provider events, exit 0.
   - TUI entrypoint: starts and renders VT frames with redirected stdio;
     with --no-config and no credentials it enters the login flow and waits
     (killed by 30s timeout, exit 124) - no crash, no graceful-exit path
     needed. Side effect observed: app migrated ~/.pi/agent/auth.json to
     ~/.pz/auth.json (app-owned behavior on this host; no keys in repo).
6. Package: pz-windows-0.1.8.zip at repo root (pz-x86_64-windows.exe
   3,024,384 B sha256 07485cd9...; pz-aarch64-windows.exe 2,596,352 B sha256
   1a7fe84a...; README.txt). PE headers verified (0x8664 / 0xAA64).
   Note: zig-out/bin/pz (78 MB, no extension) is a stale artifact from an
   earlier phase build, gitignored, NOT in the zip.

### Additional hygiene commit (c52e356) - windows test graph
`zig build check -Dtarget=x86_64-windows` after the fixes: the only remaining
errors are dependency-internal (zcheck 0.1.0, see gaps below). All in-repo
windows test-code errors are fixed.

### Known gaps
- zcheck dep: std.Io.Timestamp + Writer format string are 0.16+-era std API,
  absent from 0.15.1 std on ALL targets (verified with a standalone probe).
  Property tests that reach zcheck (runtime/update/agent/audit/providers/fuzz)
  do not compile on windows (and are reached on linux only after the pretty
  crash below). Fix = upstream dep update or vendored patch; deferred.
- `zig build check -Dtarget=x86_64-linux-gnu`: fails inside the pretty dep
  (comptime assert `pretty.Filter ... 8 != 24`, @enumFromInt values vary per
  build seed). VERIFIED pre-existing at 7740bc2 (before phase 4) by checking
  out that tree - dep-internal, not a phase-4 regression. The linux EXE build
  is green.
- Linux tests are compile-only evidence on this host (no WSL/QEMU/Docker).
- Sandbox-exec bash tool stays fail-closed on windows/non-macOS (phase-1
  decision); bash sandbox snapshot tests are macOS-flavored runtime tests.
- path_guard on windows (wave 5): real secure open in
  src/core/tools/path_guard_win.zig. Each component is opened with NtCreateFile
  relative to its pinned parent handle (OBJ_DONT_REPARSE +
  FILE_OPEN_REPARSE_POINT); every reparse point is refused, hardlinked files are
  refused, the final path must lie under the root, and ':', rooted/UNC/device
  prefixes, "..", Win32 device names and trailing dot/space are rejected as
  text. fs_secure openConfined/createConfined and grep/find recursion use the
  same walk on windows.
  - Error parity with POSIX: a reparse point (symlink, junction, cloud
    placeholder, dedup file) is SymLinkLoop, which is what O_NOFOLLOW gives on
    POSIX. A hard-linked file is AccessDenied on both. Context files read as
    absent on a link and as an error on a hard link, on both platforms.
  - Sharing: held handles omit FILE_SHARE_DELETE, so the checked name cannot
    move during the open. The same rule means a rename or delete over a path
    that is still open fails with a sharing violation. Close handles before a
    rename over the file: session compaction (src/core/session/compact.zig)
    closes its reader and output before it renames the compacted file.
  - Policy, untested: every reparse point is refused, including OneDrive and
    other cloud placeholders and dedup files. A workspace or ~/.pz inside a
    sync folder whose files are online-only fails closed with SymLinkLoop or
    AccessDenied. Keep the workspace and state dir outside redirected folders,
    or mark the files as always kept on device. No test covers this case,
    because it needs a placeholder fixture.
  - Confinement scope: openFileInDir and createFileInDir confine the leaf to
    the handle they receive, as openat does on POSIX. They do not compare that
    handle with the workspace root. Recursion (grep, find) therefore goes
    through path_guard.openSubDirInDir, which refuses a link instead of
    entering it.
  - Tests: path_guard_win.zig (junction, symlink, hardlink with truncate, ADS,
    device names, drive/UNC classes, pinned leaf, verifyUnder, listed junction),
    grep and find junction tests, and the fs_secure and context symlink and
    hardlink tests. Symlink tests skip without SeCreateSymbolicLinkPrivilege or
    Developer Mode. Windows-only tests in path_guard.zig return SkipZigTest, so
    they show as skipped on Windows, not passed.
  - Not covered: resolveConfined still fails closed on windows. The lock
    options (flags.lock, lock_nonblocking) use std File.lock and File.tryLock
    and have no test.
- openExtEditor: EDITOR/VISUAL env respected on windows; the /usr/bin/vi
  fallback resolves nothing -> EditorNotFound (graceful).
- TUI interactive input (keyboard/mouse via console records) is implemented
  (phase 3 term.zig, unit-tested) but not manually exercised end-to-end here
  (no interactive TTY in this environment).
- bash.zig windows cancel path: TerminateProcess has no TERM grace period;
  status 0xFFFFFFFF maps to "bash terminated" (code unknown). Error-path
  handle leak (child/thread HANDLE) mirrors the posix error-path pid leak.

### Linux regression target
x86_64-linux-gnu (glibc) with linkLibC, zig 0.15.1 x64 host. Exe build green
at every commit. musl fallback not needed. The linux TEST graph (`zig build
check`) is blocked by the pretty dep crash documented above - verified
pre-existing at 7740bc2.

### Upstream-PR feasibility
- Cleanly upstreamable (POSIX behavior byte-identical, comptime-gated):
  bash.zig windows lifecycle, context.zig error mapping, env.zig + getenv
  call sites, oauth_callback setRecvTimeout, web ioctlsocket, syslog/input/
  runtime/agent/audit_e2e/provider_mock/tests test-graph fixes.
- Needs upstream discussion: zcheck std-version bump (or vendoring), pretty
  dep comptime crash (upstream muad_diff), whether windows gets a real
  path_guard secure-open and a sandbox story (current: fail-closed).
- Windows-specific runtime pieces (event_loop bridge/reaper, wake_pair,
  term console backend, bg Job Objects, proc_transport shell resolution,
  bash child lifecycle) are self-contained behind builtin.os.tag gates and
  portable as-is.

## Phase 5: zig 0.17.0

Branch zig-017-wip. Toolchain: C:\zig\zig-x86_64-windows-0.17.0, minimum_zig_version
0.17.0 in build.zig.zon. The 5 transitive deps are vendored under vendor/ as .path deps
(ohsnap, zcheck, mvzr, pretty, muad_diff; each keeps its build.zig so the
lazyDependency/module flow auto-wires their zon deps).

### Gate results (zig 0.17.0, x64 host)
1. x86_64-windows Debug: GREEN; ReleaseFast + --version: GREEN
   (pz 0.1.8 (<hash>), exit 0).
2. event-loop harness on x86_64-windows: all 6 scenarios pass (timer, wake-wake,
   pipe-bridge with EOF, child-exit reaping). eventloop-harness
   -Dtarget=x86_64-linux-gnu: compiles clean (compile-only evidence; no WSL).
3. ReleaseFast aarch64-windows: GREEN; --version exit 0 under Prism emulation.
4. x86_64-linux-gnu + aarch64-linux-gnu ReleaseFast: GREEN (glibc cross-link OK,
   no musl fallback needed).
5. Headless smoke re-pass on 0.17 (stub provider via PZ_PROVIDER_CMD, --no-config):
   --print renders "stub-ok" exit 0 (full agent loop: transport spawn, event-loop
   IO, stream parse, render); --mode json emits JSONL session/provider events
   exit 0; TUI entrypoint renders VT frames and exits gracefully (EmptyPrompt)
   on stdin EOF - no crash.
6. Package: pz-windows-0.1.8-zig0.17.zip at repo root (pz-x86_64-windows.exe
   3,163,648 B sha256 5e744a5467450bf685d3e5394d4319ce631c2a24bf7183b45685038f8dcb356e; pz-aarch64-windows.exe 2,692,608 B sha256
   05e6f094da9d23538df36f54598d07f9f5824572b28a0c913973580976441791; README.txt). PE headers verified (0x8664 / 0xAA64).

### 0.17 migration surface (major API removals handled)
- std.fs is a deprecated stub: Dir/File moved to std.Io with io threaded through
  every op. pz uses a process-global facade src/iog.zig (init from
  std.process.Init.io in main; get() panics if unset; helpers cwd/stdout/
  stdoutWrite/fileRead/fileWriteAll/environMap/unixMilli/unixMicro/random).
  ~750 call sites migrated (std.fs.*, fixedBufferStream -> Reader.fixed/
  Writer.fixed, AnyWriter/AnyReader -> */Io.Writer/Reader, .writer()/.reader()
  call forms, readFileAlloc(io, path, alloc, .limited(n)) arg order, Dir handle
  (not .fd), Dir.CreateFileOptions/OpenFileOptions, File.setLength/setEndPos
  removal, writevAll-append -> length+writePositionalAll, dir.iterate(io),
  statFile(io,...), close(io), sync(io)).
- std.process: argsAlloc/Init.Minimal -> main(std.process.Init) +
  minimal.args.toSlice(arena); getEnvMap/EnvMap -> Environ.Map (+putPosixBlock);
  getCwdAlloc -> currentPathAlloc; Child.run/spawn/init REMOVED ->
  std.process.spawn(io, SpawnOptions{.argv,.stdin/.stdout/.stderr,.pgid}) +
  child.wait(io)/child.kill(io) (kill terminates+reaps+nulls id - a following
  wait() asserts; pz killAndWait windows branch drops the wait).
- posix removed on 0.17: socket/connect/bind/listen/accept/getsockname (libc
  std.c.* externs; wake_pair sockets via std.c.socket/bind/connect + ws2_32 on
  windows), posix.write (std.c.write(fd, buf, len) - isize, no error union),
  posix.flock (std.c.flock + posix.errno mapping), posix.poll on WINDOWS
  (@compileError - per-file WSAPoll shims with comptime-gated pollPosix helpers
  and @ptrCast for the PollFd/pollfd layout difference), posix.getenv/getEnvVarOwned.
- std.Io surface: readStreaming signals EOF via error.EndOfStream (never 0) -
  proc_transport.next maps EndOfStream -> EOF; spawned-child pipes are QUEUE-mode
  named pipes with .flags.nonblocking = true - manually constructed File values
  must mirror the real fd mode or Threaded read/write hits unreachable (agent
  rpc_file flags fix); Child.id is ?HANDLE (.? unwrap at winapi call sites);
  Environ.Map.get/put; http.Client needs .allocator AND .io at init and
  initDefaultProxies(client, arena, *Environ.Map) 3-arg form.
- Windows kernel32 surface shrunk: win.TRUE/FALSE/WAIT_*/INFINITE/TerminateProcess/
  WaitForSingleObject/CancelIoEx/GetConsoleMode gone from std.os.windows.kernel32 -
  local extern "kernel32" bindings with c_int returns (win.BOOL rejects
  comptime_int) in term.zig/bg.zig/event_loop.zig/runtime.zig.
- Misc: binary ** whitespace tightening (45 sites); std.crypto.random ->
  iog.get().random(); std.time.milliTimestamp/microTimestamp -> iog.unixMilli/
  unixMicro; ArrayListUnmanaged = .empty (+ .pointer_stability for explicit
  fields); trimLeft/trimRight -> trimStart/trimEnd; sigaction handler_fn takes
  posix.SIG (enum) not c_int; linux.E.init(rc) -> std.os.linux.errno(rc);
  posix.SIG.UNBLOCK/CHLD are comptime-int consts on linux-gnu (no @intFromEnum);
  fmt.format(buf.writer(alloc),...) -> buf.print(alloc,...).
- Known 0.17 smoke fixes (commit 6829397): proc_transport readStreaming
  EndOfStream->EOF mapping, killAndWait wait-after-kill assert, print/json
  stdout flush (buffered stdoutWriter needs explicit flush - 0.15
  deprecatedWriter wrote unbuffered).
- Test graph: unit test steps still reference zcheck (std.Io.Timestamp) - same
  dep-internal gap as phase 4, deferred; the eventloop harness passes 6/6.

## Post-port audit (independent review, 2026-10-15)

Two max-reasoning reviewer agents audited the committed port (a84a14d) at
frozen worktrees: core event-loop scope and console/process/paths/integration
scope. Verdict on both: APPROVE WITH NOTES, zero P0 findings. Gates were
re-verified independently (zig test event_loop 8/8 windows + linux-gnu
compile-only, build test-eventloop 6/6, zip PE headers 0x8664/0xAA64,
--version/--help on this host).

P1 fixes applied to both branches (zig-017-wip e905e2c, windows-port e623acb):

1. proc_transport.zig ProcChunk.init: the spawn-success path never stored
   `shell_path`, leaking the resolveShellWindows allocation on every Windows
   provider spawn. Fixed: `.shell_path = if (sh_res) |r| r.path else null`.
2. bg.zig Manager.deinit: terminate() closed the job handle without nulling
   job.jobh, then the release loop releaseJob()'d the same (dangling) value -
   double-CloseHandle, a handle-reuse hazard at shutdown. Fixed: terminate()
   takes *?HANDLE and nulls it after close; deinit loop iterates |*job|.
3. config.zig validateHome: std.fs.path.isAbsolute on Windows accepts
   slash-rooted paths (git-bash HOME=/c/Users/x), so .pz would resolve against
   the current drive root (C:\c\Users\...). Fixed: homeStrictAbsolute()
   requires a drive-letter or UNC root on Windows, POSIX keeps isAbsolute;
   USERPROFILE fallback now actually triggers for POSIX-rooted HOME.

Known P2 notes (accepted, unfixed):
- event_loop winIsSocket maps every WSAPoll failure (incl. WSAENOTSOCK) to
  error.Unexpected; std dumps a stack trace per non-socket registration in
  Debug. Fix: call ws2_32.WSAPoll directly, compare WSAGetLastError.
- EOF'd/failed console bridge is level-triggered forever; callers must
  unregister (in-tree consumers do). Auto-clear readiness or document.
- event_loop Bridge.stopBridge duplicates free-function winStopBridge.
- reaper thread dies silently on WAIT_FAILED (no surfaced error to waitWindows).
- stopBridge CancelIoEx can race the reader re-arming b.ov (<=50ms join lag).
- WSL System32\bash.exe can shadow Git-bash in resolveShellWindows (fail-closed).
- oauth_callback windows read maps WSAETIMEDOUT to error.Unexpected instead of
  OAuthReadTimeout retry; fs_secure.windows openConfined skips validateLeaf.
