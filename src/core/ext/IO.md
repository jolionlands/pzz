# X2a: Pi-profile extension I/O foundation

Status: **partial; not full X2 acceptance**. These injectable I/O ports now
compose with the isolated X0a component Host. Product/runtime X0b/X3 wiring is
absent. The default detached-spawn backend is deliberately unavailable. No
production native-pz import or behavior was changed. The original producer's
only existing-file edit was test registration; the integration also cuts over
the component host/event/Laguna consumers to one X2 Env/Yield contract.

## Surface and ownership

- `io.zig`: `Ports`, `Yield`, `Cancel`, `Env`, `Home`, `Clock`, `Fs`.
- `io_proc.zig`: `Proc.resolve`, direct argv execution, concurrent stdout/stderr
  drains, wait/watch coordination, timeout/abort and output ownership. Readers
  stay active during graceful termination; ordinary and interrupted exits share
  the activity-rearmed 100 ms idle grace.
- `io_http.zig`: `Http`, bounded GET/POST bodies, total deadline/abort, explicit
  redirect refusal, per-target proxy selection and NO_PROXY matching. Reuses
  the existing WHATWG parser for the connection and matching target, including
  encoded ASCII hostnames and canonical IPv4/IPv6; no URL parser was copied.
- `io_test.zig`, `io_http_test.zig`, `io_http_extra_test.zig`,
  `io_http_cancel_test.zig`: focused tests, including a one-shot allocation sweep.
- `src/test/ext_io_child.zig`: tiny real Zig subprocess fixture. It is self-hosted
  by the test executable, so native Windows execution needs no second compile.
  Its entry test must be first. Keep the `io_test.zig` import first in the
  aggregate root; both the focused and filtered aggregate roots were executed.

All returned strings/results are owned by the supplied allocator. Call
`Result.deinit`, `Response.deinit`, `Snapshot.deinit`, or free scalar strings.
`Env.freeze` is an owned factory-time snapshot; `Ports.getenv` and `homePath`
perform a new read per call. Proc accepts a complete environment override, or
inherits the current process environment without native secret scrubbing.

Trace callback error text also has one ownership rule: every non-null result
is allocated by the supplied allocator, including injected constant messages.
Ports.appendTrace frees a discarded stale result. Ctx owns a returned diagnostic
until synchronous sink reporting finishes, then frees it; retaining sinks copy
the borrowed ExtError.message before returning. File append/error formatting
behavior is unchanged; only the former ambiguous Trace ownership seam changed.

Proc drains allocate only from private thread-safe storage. After all drain
tasks join, results are copied sequentially into the caller's allocator. Caller
arenas need no thread-safety guarantee. Shared output activity preserves the
maximum timestamp, including out-of-order chunk/exit observations.

## Host integration contract (X0/X3 owner)

1. Instantiate `Ports` only for Pi-profile sessions/factories. Give Fs its session
   cwd and Proc each invocation's cwd. No app/loop/runtime/provider wiring is in
   this change.
2. Hand extension handlers the `Ports` wrapper methods, **not** the raw backend
   callbacks. The public callback fields are trusted dependency-injection seams;
   direct calls bypass wrapper Yield/offline checks. Zig struct fields do not
   provide an encapsulation boundary.
3. Enter `Yield.handler()` on the actual loop/handler thread and always end its
   token. Supply a `Yield` lease while holding the host exec lock. Its callbacks
   release/reacquire that same lock on that same thread. All potentially waiting
   wrapper calls reacquire on success/error and return `Stale` after generation
   replacement. A handler without a lease gets `YieldRequired` before I/O.
   This is a host-lock protocol seam, not an implementation of X3 scheduling.
4. Factory ports permit Fs/Proc/Http/Env/Home/Clock. Session actions must call the
   phase gate (`NotInitialized`; message constant in `Ports`). Bind a fresh lease
   at runtime. T7 offline skips factory networking only; runtime network calls
   are not silently blocked. Registration/discard/error-sink semantics belong
   to X0, not these ports.
5. Translate named host errors at the host boundary. `missingText` is available
   for consumers requiring `spawn <command> ENOENT`; `pi.exec` itself resolves
   code 1 with empty output instead of returning that text in stderr.
6. A future detached backend must return an owned handle, support explicit
   wait/kill, and clean up stale results. It must implement actual POSIX session
   detachment / Windows DETACHED_PROCESS, not shell `start`, a process group,
   taskkill, or a detached reaper thread.

## Installed Pi evidence

Paths below are relative to `.parity-notes/pi/`. No oracle is present on this
machine; these are source citations, not oracle receipts.

| Contract | Source |
|---|---|
| Direct spawn, shell false, ignored stdin and two pipes | `pi-coding-agent/dist/core/exec.js:4,12-16` |
| Abort/timeout sets killed (even pre-aborted missing spawn), sends SIGTERM, schedules force kill | `pi-coding-agent/dist/core/exec.js:21-47,65-72` |
| Buffer-to-string decoding on each chunk | `pi-coding-agent/dist/core/exec.js:48-53` |
| Success uses `code ?? 0`; spawn failure resolves code 1; listener/timer cleanup | `pi-coding-agent/dist/core/exec.js:56-72` |
| After exit, rearm 100 ms idle grace on every chunk; finalize on both ends; destroy streams and remove listeners | `pi-coding-agent/dist/utils/child-process.js:3,12-21,31-70,71-104` |
| Browser launch uses no shell, ignored stdio, detached true and unref | `pi-coding-agent/dist/utils/open-browser.js:5-7,9-20` |
| Actions throw during factory initialization | `pi-coding-agent/dist/core/extensions/loader.js:135-164` |
| Factory is awaited; throw discards registrations | `pi-coding-agent/dist/core/extensions/loader.js:458-471` |
| Sleep uses a timer, rejects an already-aborted signal, clears timer on abort | `pi-coding-agent/dist/utils/sleep.js:4-14` |
| Pi imports Node fs and os.homedir rather than a separate extension filesystem/home implementation | `pi-coding-agent/dist/config.js:1-3` |
| Proxy env lowercase then uppercase; normalize target with new URL; parse NO_PROXY domain/port/IPv6 and JS whitespace | `pi-ai/dist/utils/node-http-proxy.js:10-28,30-97,98-105` |
| Per-protocol then ALL_PROXY, scheme insertion, default-port fallback (including explicit zero) | `pi-ai/dist/utils/node-http-proxy.js:98-113` |
| Invalid/unsupported proxy is an error, not direct-network fallback | `pi-ai/dist/utils/node-http-proxy.js:115-131` |

POST selection, a 30-second default deadline and redirect refusal are the X2
HTTP-port policy, **not** claims that every Node fetch call in Pi has that
policy. Node home/timer platform details are native adaptations; the Pi source
above establishes the facilities it calls, not libuv's implementation.
Owner T11/D10 deliberately excludes cwd and relative PATH entries, unlike
libuv/CreateProcess lookup. Only absolute executable paths are spawned. On
Windows only native EXE/COM suffixes are executable, never CMD/BAT shims.

## Limits / deliberate errors

Environment snapshots: 1 MiB; command/cwd/argument strings: 32767 bytes, 4096
arguments, 1 MiB total argv; stdout plus stderr: at most 16 MiB decoded text.
Fs and HTTP bodies: at most 16 MiB. HTTP URLs: 32768 bytes; 128 outgoing headers
and 65536 header bytes. Embedded NUL, invalid header tokens/controls, overlarge
inputs and deadline overflow return named errors before the relevant side
effect. Caps are host limits rather than silent truncation or Pi-wide limits.

Fs writes reuse `fs_secure.atomicWriteAt`; process termination reuses the direct
PID helper `agent_win.terminateProcess`. No private bash process helper was
copied. No process-tree kill or shell was added to pi.exec.

## Native Windows receipts

Every label has `.pz-runs/<label>.log` and `.json` in this worktree. These files
are runner artifacts and are **not committed**. Counts below are passed / failed
/ skipped; `n/a` means no test execution, not a passing run.

| Label | Root / filter | Counts | Result / reason |
|---|---|---|---|
| `x2a-io-red` | `src/core/ext/io_test.zig` / literal quoted EH | n/a | First new-module RED: io.zig absent |
| `x2a-io-check` | same / EH | n/a | Compile errors: mutable HTTP body and optional error-union coercion |
| `x2a-io-check2` | same / EH | 14 / 1 / 0 | Fixture test-runner prefix leaked into stderr; fixed in fixture adapter, not Proc |
| `x2a-exit-red` | same / EH30 | 4 / 2 / 0 | Fixture prefix plus killed exit -1 instead of Windows 1 |
| `x2a-io-green` | same / EH | 15 / 0 / 0 | Initial ports and process tests |
| `x2a-http-red` | `src/core/ext/io_http_extra_test.zig` / EHIO | 0 / 1 panic / 0 | Invalid proxy fixture expected GET before CONNECT; remaining 2 tests unreached, not a valid product RED |
| `x2a-304-red` | same / 304 | 0 / 1 / 0 | 304 was incorrectly treated as a redirect |
| `x2a-ports-red` | `src/core/ext/io_test.zig` / EHIO | n/a | Missing getenv wrapper (compile-time API RED, not behavioral evidence) |
| `x2a-ports-green` | same / EH | 21 / 0 / 0 | Per-call Env/Home, factory/yield and HTTP tests |
| `x2a-input-red` | same / EHIO | 15 / 1 / 0 | Invalid header reached networking rather than InvalidHttpInput |
| `x2a-input-green` | same / literal quoted EH | n/a | Invalid run: quoting selected zero tests |
| `x2a-input-green2` | same / EH | n/a | Zig 0.17 access error set lacks NotDir; use stat for exists |
| `x2a-input-green3` | same / EH | 22 / 0 / 1 | Header/Fs fixes; POSIX resolver test skips Windows |
| `x2a-unicode-red` | `src/core/ext/io_http_test.zig` / Unicode | 0 / 1 / 0 | NO_PROXY failed to split ECMAScript whitespace |
| `x2a-cancel-red` | `src/core/ext/io_http_cancel_test.zig` / EH | 0 / 2 / 0 | Temporary 1-second watcher-delay sabotage; both calls waited for peer close. Sabotage removed |
| `x2a-edge-red` | `src/core/ext/io_test.zig` / EH | 23 / 2 / 1 | Absolute extensionless Windows executable and NO_PROXY port zero failed. Unexpected proxy allocation also exposed a test-only negative-assert cleanup leak, fixed |
| `x2a-final-green` | same / EH | 27 / 0 / 1 | All 28 selected; includes cancellation, bounds and allocation sweep |
| `x2a-arm64-check` | same / EH, aarch64-windows --emit | n/a | Compile-only PASS; no ARM64 execution claim |
| `x2a-registration-green` | `src/tests.zig` / EH | 28 / 0 / 1 | Same 28 tests plus existing unnamed `test.helpers.test_0`; fixture entry executes first |
| `x2a-final-green-r2` | `src/core/ext/io_test.zig` / EH | 27 / 0 / 1 | Final wall/monotonic-clock and Darwin account-layout audit edits; 19.67 s |
| `x2a-arm64-check-r2` | same / EH, aarch64-windows --emit | n/a | Compile-only PASS; 17.74 s |
| `x2a-preabort-red` | same / EH30 | 6 / 1 / 1 | Missing command with pre-aborted signal returned killed=false instead of true |
| `x2a-review-red` | same / EH | 28 / 2 / 2 | Active inherited output truncated to readyxxxx instead of readyxxxxxxxx; encoded-target NO_PROXY failed. New POSIX TERM-output test skips here |
| `x2a-review-green` | same / EH | 30 / 0 / 2 | Both reviewer regressions and pre-aborted spawn now pass; 16.30 s |
| `x2a-final-green-r3` | same / EH | 30 / 0 / 2 | Final code, 32 selected; deadline span validated once before spawn; 16.15 s |
| `x2a-registration-green-r2` | `src/tests.zig` / EH | 31 / 0 / 2 | Same 32 tests plus existing unnamed helper; fixture still first; 18.35 s |
| `x2a-arm64-check-r3` | `src/core/ext/io_test.zig` / EH, aarch64-windows --emit | n/a | Final code compile-only PASS; 12.48 s |

The failed transport requests before `x2a-review-red` / `x2a-review-green`
reported runner_timeout with may_have_run=false and produced no receipts;
they are not RED/GREEN evidence. The successful final requests above execute
natively, except the explicitly compile-only ARM64 check.

Final focused root SHA256 (also in its runner receipt):
`baf19e9c4ba9fefb1d717bd4a7d2417d24d5ae259b736accac45b116beba99a1`.
Final aggregate root SHA256:
`813b3e45f1503e60aec4365997784ac577981fbd69eefb63053d513de8b14764`.
Final ARM64 executable SHA256 (not executed):
`ef06577a1f9113c92fd040b8fc61d80f8ae596f649ef42e8589d64bc65514ada`.
Root hashes identify the roots, not a digest of their transitive imports; the
Git commit is the immutable source identity.

No pre-existing test expectation was changed. New tests were corrected to
expect Windows terminated exit 1 / POSIX signal exit 0, and not to assume wall
time is monotonic. Multi-field process results and trace summaries use ohsnap.

## Acceptance boundary / test map

The X2 row at `.parity-notes/sdd/ext-host-brief.md:777` is only partially
implemented; EH30's isolated process requirements are at `:703`.

| Isolated surface | Implementation | New tests |
|---|---|---|
| Fs, owned Env/Home, wall/monotonic Clock | `io.zig:51-201` | `io_test.zig:14-51,112-124,268-338,340-380` |
| Yield reacquisition/stale checks and factory/offline phase gates | `io.zig:20-49,205-284` | `io_test.zig:80-110,268-308,382-391` |
| Absolute PATH resolution; ENOENT/pre-abort; drain, exit, timeout/abort and caps | `io_proc.zig:43-296` | `io_test.zig:145-266,321-338` |
| HTTP POST/proxy/NO_PROXY, limits/redirects, joined deadline/abort | `io_http.zig:28-230` | `io_http_test.zig:7-156`, `io_http_extra_test.zig:7-111`, `io_http_cancel_test.zig:78-84` |
| Tiny real process fixture | `src/test/ext_io_child.zig:14-87` | self-hosted entry at `io_test.zig:10-12`; selected first in both native receipts |
| Detached process backend / actual host integration | **not implemented** | refusal/reacquisition only, not successful detachment or host scheduling |

## Remaining qualification / integration gaps

- **Detached spawn not implemented:** `io_proc.zig` defaults `detached_fn` to
  `unavailableDetached`. The private `winTaskkillTree` at
  `src/core/tools/bash.zig:699-728` is not a general owned detached backend;
  `spawnWindowsGroup` and its argv quoting at `:1236-1330,1332-1355` are also private.
  The lane may neither edit bash.zig nor duplicate process helpers. A shared
  platform-helper export/extension needs its owner's change. The existing
  refusal/reacquisition test is explicitly **not** successful-detachment proof.
- No product factory/session host, X3 lock/mailbox scheduler, app TLS/proxy
  configuration, or runtime/tool integration is wired here. In particular the
  handler token/lease protocol must be connected on the real loop thread;
  callbacks alone do not qualify thread-dispatch invariants or TLA obligations.
- The producer did not execute Linux/macOS. The POSIX executable-permission test skips
  on Windows; POSIX termination/account lookup are not certified by these runs.
  Darwin account layout includes pw_fields. Producer ARM64 evidence is compile-only;
  see the integration report for subsequent Linux and native Windows ARM64 results.
- The new inherited-descendant test proves active output continues beyond the
  old fixed 100 ms cutoff. The POSIX TERM handler's 128 KiB output/exit-23 test
  is present but skips here. Still add a silent inherited-descendant idle-grace
  test, a SIGTERM-ignoring child, and broader asynchronous allocation-failure /
  race fixtures. The idle-cutoff and force-kill branches are not independently
  qualified by those scenarios. HTTPS/custom CA has no loopback TLS fixture.
- Internationalized target hosts remain a parity gap: `io_http.zig:148-153`
  uses `src/core/whatwg_url.zig`, whose `:4-5,308` explicitly rejects decoded
  non-ASCII hosts. For example, http://b%C3%BCcher.example/ is InvalidUrl here,
  whereas Node's new URL canonicalizes it to xn--bcher-kva.example. Shared
  IDNA support belongs to that parser's owner; this lane neither edits it nor
  adds a competing parser. The ASCII/IP normalization tests do not certify IDNA.
- A fresh read-only verifier reported FAIL for detached support and identified
  the raw-callback integration boundary. A follow-up found no remaining concrete
  process defect after the drain fixes, but confirmed the IDNA gap above. Full
  X2 remains FAIL. This is a partial foundation handoff, not approval to merge
  a fully accepted X2/extension host.

## Lead commands (one compile at a time)

Run from the lead's worktree root, using its own absolute path for WORKTREE:

```text
python .parity-notes/rs_buildbox.py WORKTREE x2a-lead-native src/core/ext/io_test.zig EH
python .parity-notes/rs_buildbox.py WORKTREE x2a-lead-registration src/tests.zig EH
python .parity-notes/rs_buildbox.py WORKTREE x2a-lead-arm64-compile src/core/ext/io_test.zig EH --target aarch64-windows --emit
```

The first two commands execute tests on a native Windows machine (including
Windows ARM64 when run there). The third is compile-only on this x64 host.
The focused root/filter to run on Linux/macOS is also
`src/core/ext/io_test.zig` / `EH`; no full suite or external network is needed.

Lesson: make loopback cancellation tests prove return **before the peer
closes**, not merely a final timeout error after the blocking I/O completes.
Keep the real-child test entry before aggregate imports, and delimit test
runner stderr only in the fixture adapter, never in production process output.

## X0a component integration

The single X2 Yield lease binds the component Host's existing loop-thread check,
exec mutex and saved depth. The generation is checked before releasing and after
reacquiring that same mutex. The handler marker covers nested dispatch. Env
results are owned, and Laguna reads use guarded Ports.getenv. Trace retains the
reviewed X0a file-length query, positional write and filesystem error mapping;
Ports.appendTrace reacquires before consuming its result, with Stale priority.
Independent external-writer append atomicity remains the existing X0b boundary.

R4 makes each Park context Host-owned: one of the same sixteen slots already
bounded by Host.inflight. Each dispatch receives a never-reused nonzero token;
expiry, session generation and token reuse are checked before releasing the
mutex. Captured Ports safely return Stale after dispatch return or replacement,
even when the slot is reused. Host must remain at a stable address and outlive
all copied Ports; use after Host.deinit is outside this borrowed-host contract.
Token exhaustion returns ExtGenerationLimit rather than wrapping.

R5 checks thread-local execution ownership and slot membership before reading
mutable lease state. Synchronous action gates validate the lease while retaining
the mutex. After each handler, the Host checks the dispatch generation before
accepting a replacement or calling another handler, even if the handler caught
Stale. A caught Trace diagnostic applies only to ExtensionFailed; a later error
keeps its own diagnostic, with Stale taking priority.

Process drains count received chunks as pending through decoding and append.
Idle checks take a synchronized snapshot of pending work and the monotonic
activity timestamp. A queued idle candidate is rechecked before finalization
and rearmed if output has arrived. Deterministic loopback gates exercise both
the receive-before-append and queued-idle interleavings with real child output.
Overlong executable candidates are lookup misses, so an unusable earlier PATH
entry cannot hide a later executable; lookup allocation, resource and I/O errors
propagate. This is a qualified host contract, not unqualified error propagation
or a claim that Pi always turns ENAMETOOLONG into code one (see decision below).
The HTTP fixture joins its first thread if spawning its rescue thread fails.

The fixture entry is unnamed, as Zig 0.17 always selects unnamed tests under
--test-filter. A separate environment guard prevents a fixture child from
spawning another test process if dispatch regresses. Both narrow-filter behavior
and pre-connect HTTP cleanup have bounded regression controls in the R4 report.

New regressions cover owned Env return across real nested dispatch, successful
and failing I/O superseded by generation replacement, subsequent host reuse, and
idempotent Guard.end after success/Stale. A coherent API control without Host
lease binding executes both host regressions and fails before the binding fix.
Source/RED/GREEN identities and platform receipts are retained in
artifacts/pi-parity-20261021/x2-union-codex-20261026/report.md at the integration
controller. The native detached backend, IDNA and broader scheduling/TLS/race
limits above remain; this composition does not claim complete X2 acceptance.

### R6 discovery, completion and cleanup boundaries

R7 discovery uses a short registry mutex for instance-pointer publication and
scanning, independently of execution ownership. Instance.on release-publishes
per-Kind atomic presence only after successful registration, including after
binding; has acquire-loads those flags without reading handler arrays. Factory
callbacks and array growth/allocation/free occur outside registry ownership.
Failed factories are never published; failed appends preserve earlier instances.
Dispatch still uses its original execution mutex and loop-thread checks.
A thread-local list tracks every execution mutex held across synchronous native
A ? B ? A calls; reentry uses the existing per-Host depth budget. Yield removes
only its Host from that list and reacquisition restores it, preserving ownership
of another nested Host. Hosts remain stable and outlive borrowed Ports.

The R7 watchdog adds concurrent A/B cross-discovery while both threads execute.
It preserves the existing sixteen in-flight limit and adds no admission bound.
Separate controls retain post-bind first registration, concurrent publication,
failed-registration/partial-load publication, and foreign-thread dispatch refusal.
Proxy fixture cleanup owns a cancellable accept Future and joins it directly;
listener/stack lifetime no longer depends on a successful rescue connection.

A process chunk becomes observable when Activity.received publishes it under the
activity mutex. Idle acceptance takes that same mutex and marks finalization;
reads not yet published can then be discarded, matching pinned Pi's data-callback
and settled-listener boundary. This does not promise atomic observation of a
physical kernel read before callback publication. Published chunks remain pending
through decode/append. Accepted idle completion joins both drains and preserves
any real drain error (including OutOfMemory and OutputLimit); only cancellation
from shutting down idle pipes is discarded. The monotonic activity timestamp and
private thread-safe drain allocation remain intact.

POSIX access permission/path misses can continue executable lookup; resource and
I/O errors propagate. The grace-race fixture owns a cancellable accept Future and
joins it directly during cleanup, without a fallible wake connection. Event gates
and a child watchdog qualify these boundaries without a fixed-sleep polling loop.

### R8 triage contract decision: executable NameTooLong

Options considered: (1) propagate every NameTooLong, including an earlier PATH
candidate; (2) retain path/name lookup misses but propagate lookup allocation,
resource, cancellation and I/O failures; (3) collapse every lookup failure to
code one. **Adopt option 2.** Option 1 makes an unusable PATH entry hide a later
eligible absolute executable. Option 3 masks real host failures. Exhausted
lookup (including an overlong absolute command) returns owned empty output,
code one; invalid input limits still return InvalidProcessInput. Actual OS
spawn errors remain code one except OutOfMemory. No production change is needed
to implement this decision: the resolver already has this classification.

Pi evidence under `.parity-notes/pi/pi-coding-agent/dist/`: `core/exec.js:10-16`
calls Node spawn directly inside a Promise executor (no preflight). Its `:65-71`
maps asynchronous child errors to code one, via `utils/child-process.js:79-84,101`.
A synchronous spawn throw instead rejects the executor's Promise. The pinned
Node v25.9.0 Darwin witness `src/test/x2_lookup_oracle.mjs` observes a synchronous
ENAMETOOLONG for a 300-byte absolute component. Thus this retained lookup policy
is an explicit native-host divergence for that Pi rejection, not a parity fix.
Windows/Linux Pi behavior is not established by that Darwin witness. Direct Pi
module execution here was blocked by its unavailable cross-spawn dependency;
the raw Node witness does not claim full execCommand execution.

T11 (`owner-rulings-2026-10-25.md:15`) decides absolute PATH lookup, never cwd;
it does not decide error classification. The contract test pins NAMETOOLONG as
a miss through both Proc.resolve and Ports.exec, alongside NOMEM/IO propagation,
the overlong absolute code-one test and the bad-entry-before-valid-PATH control.
