# Phase-2 porting notes — EventLoop + http_client (Windows backend)

Scope: `src/core/event_loop.zig` (full Windows backend), `src/core/providers/http_client.zig`
(phase-2 addendum blockers), `src/test/event_loop_harness.zig` + `build.zig` test-eventloop step,
this file. Everything else is owned by other phases.

## What landed

### event_loop.zig — single-file, comptime-gated Windows backend
- `is_windows` branch alongside kqueue/epoll; the `@compileError` guard now accepts
  windows, so callers on Windows no longer fail compilation.
- fd sentinel: file-scope `INVALID_FD` = `win.INVALID_HANDLE_VALUE` on Windows, `-1`
  on POSIX. Windows `posix.fd_t` is a HANDLE pointer, so `-1` defaults and `fd >= 0`
  comparisons are illegal there.
- Wake channel is `wake_pair.make()` on every target (pipe2 on POSIX, loopback UDP
  socketpair on Windows). `wake_pair` is re-exported (`pub const wake_pair`) for
  harness/callers.
- **WSAPoll is the only wait mechanism.** Socket fds are registered directly into the
  pollfds array. Non-socket HANDLEs (pipes, console, files) are classified at
  `register()` time by a WSAPoll probe (events=0, timeout=0): WSAENOTSOCK-classified
  errors route the fd to a reader-thread **Bridge**; sockets poll directly.
- **Bridge** (per non-socket fd): blocking reader thread. Overlapped `ReadFile` first;
  `ERROR_INVALID_PARAMETER`/`ACCESS_DENIED` flip to sync mode for that bridge's
  lifetime. `hEvent = null`, so the file HANDLE itself signals completion; the reader
  waits on it in 50ms slices honoring `stop`. Synchronous-completion reads take the
  byte count from `OVERLAPPED.InternalHigh` (lpNumberOfBytesRead must be null for
  overlapped IO — returning the DWORD param gives a silent 0-byte "EOF" when data was
  already buffered; this was a real bug caught by the harness pipe-bridge test).
  Console fds use `GetNumberOfConsoleInputEvents` + `ReadConsoleInputW` polling.
  Bridges enqueue into a mutex-guarded ring (`std.ArrayList`) and signal the wake
  socket. Stop = CancelIoEx + CancelSynchronousIo + join.
- **Reaper** (SIGCHLD-equivalent): lazy single thread per EventLoop.
  `WaitForMultipleObjectsEx(INFINITE)` over `[wake_event, child HANDLEs...]`; the
  manual-reset wake event (CreateEventExW, SYNCHRONIZE|EVENT_MODIFY_STATE) is SetEvent'd
  by watchChild/unwatch/deinit to break the wait synchronously (no 50ms latency). On a
  child firing: swap-remove handle, set `child_pending`, signal wake socket. `wait()`
  consumes the flag and invokes the sigchld handler with `(-1, true, false)`, matching
  the signalfd path. The reaper does NOT own child handles (caller keeps Child until
  `child.wait()`).
- **Timers**: min-heap of QPC-based ns deadlines (u128 intermediate math), one-shot,
  `cancelTimer` = linear find + swap-remove + sift both directions.
- `wait()` windows path: WSAPoll with timeout = min(user timeout, next timer deadline),
  overridden to 0 when bridges/reaper already have pending work; readable aggregation
  includes IN|HUP|ERR|NVAL, writable OUT|HUP|ERR; wake socket (slot 0) drained
  internally, no user-visible event.
- New additive APIs (posix passthrough / windows bridge):
  - `bridgeRead(fd, buf) !usize` — 0 = EOF, `error.WouldBlock` = empty.
    **bash.zig's `readFd` (posix.read on pipe handles) must switch to this on Windows
    in phase 3/4** — posix.read fails on std Child's OVERLAPPED stdout/stderr pipes.
  - `bridgeTakeConsoleRecords(fd, out: []ConsoleInputRecord) usize` — raw INPUT_RECORDs
    for term.zig VT translation (phase 3 consumes this).
  - `bridgeConsoleFailed(fd) bool`.
  - `watchChild(pid: posix.pid_t) !void` — posix no-op (signalfd covers it); windows
    registers the process HANDLE (posix.pid_t IS HANDLE on windows) into the reaper.
- Public API surface unchanged otherwise: init/deinit, addTimer, cancelTimer,
  addTimerWithHandler, dispatch, watchSigchld, register/registerHandler/unregister,
  wait, wake; types Interest/Event/Handler/TimerHandler; `max_events` const.
- In-file unit tests now use wake_pair instead of posix.pipe2 and INVALID_FD instead of
  `-1`, so they compile on Windows (8/8 pass on the windows host).

### Linux blockers fixed (phase-2 addendum scope)
- `event_loop.zig` epoll branch: the sigset mixing (libc 1024-bit `posix.sigset_t` vs
  kernel 64-bit `std.os.linux.sigset_t`) is resolved by using the raw kernel pair
  `std.os.linux.sigaddset` + `std.os.linux.sigprocmask` on a `linux.sigset_t` mask —
  the signalfd reads the kernel mask, so this is also semantically exact. (The phase-1
  addendum suggested ptrCast-ing the libc set; using the linux-native calls is cleaner
  and avoids the glibc 128-byte overread question entirely.)
- `event_loop.zig` timerfd calls: `timerfd_create` takes `linux.timerfd_clockid_t`
  (not `CLOCK.MONOTONIC`), `timerfd_settime` flags take `TFD_TIMER` (pass `.{}`), and
  `itimerspec` fields are `it_interval`/`it_value`. These were latent (lazy analysis
  hid them from `zig build` because nothing in the main exe graph referenced
  addTimer until the harness module forced analysis).
- `http_client.zig`: `takeDelimiter` → `takeDelimiterExclusive('\n')` with
  EndOfStream → done+null (mirrors agent.zig:677); `RealSleeper.selfPipeFd` static
  self-pipe replaced by `wake_pair.make()` (pipe2 does not compile on Windows);
  `cancel_fd` sentinel via `invalid_fd`/`fdIsValid`; pollfd fd uses
  `wake_pair.asSocket(fd)`.

### Harness + build
- `src/test/event_loop_harness.zig`: standalone exe, wired as `eventloop-harness`
  (compile-only; use for cross targets) and `test-eventloop` (runs on host) in
  build.zig. Scenarios: timer-fires, timer-cancel, wake-wakes, socket-readable,
  child-exit-reaped (both targets; posix path uses watchSigchld + waitpid), and
  windows-only pipe-bridge (spawns `cmd /c echo`, bridges the child's OVERLAPPED
  stdout pipe, asserts data + EOF via `bridgeRead`). EventLoop is imported via a
  build-provided module (`addImport("event_loop", ...)`) because src/test/ files
  cannot `@import("../core/...")` (module-path restriction); wake_pair is reached
  through `el_mod.wake_pair` (a file can only live in one module).
- `std.net.tcpConnectToAddress` HANGS indefinitely on this host (ARM64 Prism x64
  emulation) even for loopback with a live listener — the harness socket test uses
  wake_pair's connected UDP socketpair instead (same EventLoop coverage: a real,
  pollable socket fd). Do not use std.net TCP in tests on this host.

## Verification (this host = windows x64 native, linux cross-compile only)
- `zig test src/core/event_loop.zig -lc -target x86_64-windows` — 8/8 pass.
- `zig build test-eventloop` (runs harness exe) — 6/6 scenarios pass on windows.
- `zig build eventloop-harness -Dtarget=x86_64-linux-gnu` — compiles clean.
- `zig build -Dtarget=x86_64-linux-gnu` — fully green.
- `zig build -Dtarget=x86_64-windows` — zero errors from event_loop.zig /
  http_client.zig / harness. Remaining errors are the two latent unowned files
  phase 3 documented for phase 4: `src/core/tools/bash.zig:396` (posix.O on
  windows: "type 'void' has no members" — latent, was masked by event_loop's old
  compileError) and `src/core/context.zig:157` (path_guard error-set switch).
- Linux harness *execution* is impossible on this host (no WSL/QEMU/Docker) —
  cross-compile-only, as acknowledged in PORTING-WINDOWS.md.

## Notes for phase 3/4 consumers
- bash.zig on Windows: replace `posix.read` on registered pipe handles with
  `el.bridgeRead`; fd readiness events for bridged fds are level-triggered until
  drained.
- term.zig: `el.bridgeTakeConsoleRecords(fd, &recs)` returns raw
  `ConsoleInputRecord`s (key/mouse/resize/focus constants exported); VT translation
  is yours.
- `readChunkOverlapped` lesson (again): for overlapped ReadFile, ALWAYS take the
  byte count from `InternalHigh` on the synchronous-completion branch.
