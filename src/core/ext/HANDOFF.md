# X0a component handoff

Branch: `hub/sa-5252a-6b792`; base: `1c29e67329b72290bcf6ff3a8d409a9fc7feabaa`.
Scope: NEW files in this directory plus the test import in `src/tests.zig:14`.
No runtime, loop, provider, existing plugin registry, or native-mode code was changed.
**This does not close X0/P04 product integration.**

## Changed files and acceptance evidence

| Files (new unless noted) | Approximate lines / functions | Evidence |
|---|---|---|
| `kinds.zig` | 71; full 36-kind `policy`, `check`, `require`; only request hook wired | EH1 runtime-negative table; EH4 refuses tool_call registration. Comptime `Api.on` calls `require`. |
| `host.zig`, `inst.zig`, `api.zig`, `event.zig`, `ext.zig` | 306; Host load/dispatch/rewrite, arena state, typed on/state, explicit trace yield | EH2/EH3 H0 replay; EH3 rebinding/error-sink tests; EH5 no-handler zero allocations; EH6 yielded depth; EH9 fresh state and factory discard. |
| `err.zig` | 56; pure mode renderers, `Report.render/exitCode` | EH3 four-mode texts/escaping; EH9 doubled startup error, hint, exit1/reload0; EH10 load-action guard. Allocating writer failure maps to OOM. |
| `load.zig` | 119; Ext/Pin/Loaded, CLI-first resolver, exact package/file pins and pending reasons | EH11 dedup/order/no-extensions/package-version/file-set/hash checks; EH34 profile=false with failing allocator. Tool selection deliberately is not a resolver input. |
| `value.zig`, `io.zig` | 143; bounded JSON spread/serialization, Env/Trace ports and filesystem error messages | H0 and Laguna byte replays; real two-line append + missing-parent text test; OOM sweeps. |
| `ports/laguna.zig` | 91; factory, temperature, transform, traceLine/onRequest | 71 installed-source oracle cases cover exact gate, Number strings/range/default, existing-key positions, kwargs object/array spread, cap spelling, tools count, trace/error ordering. |
| `host_test.zig`, `oracle_test.zig`, `ports/laguna_test.zig`, `test.zig` | about 560; 22 tests | 17 host + 1 H0 replay (8 cases) + 4 Laguna tests (71 cases); four allocation-failure scenarios. |
| `host_oracle.mjs`, `ports/laguna_oracle.mjs` | 105; pinned H0 subset extraction and real installed Laguna handler capture | Both `--check` commands pass under the owner's Node 25.9.0. No live profile or provider used. |
| `host_reference.json`, `ports/laguna_reference.json` | 2730 generated lines | Pinned SHA256 and counts in Zig tests. |
| `src/tests.zig` (existing) | +2 lines at 13-14 | Registers the scoped component test root. Existing test expectations changed: **none**. |
| `HANDOFF.md` | this report | Scope, receipts, remaining gates and implementation lessons. |

H0 subset SHA256: `fba88cada3ccbd078f11950625b6f09a398b53511192ac5251803f8a6e851269`.
Its original H0 source digests/counts are also pinned by the extractor (order46, err52, mut14).
Laguna fixture SHA256: `d43f246727e6d348b446467211f5b05d312a5d3858a70eb927eb803ca677b361`.
Laguna source pin: `16346caebe7387b5bfa63dce699e370c2c113dec88953ca8438636a5efb0e017`.
The supplemental fixture was corrected to record the *effective* `process.env` string:
Node truncates an assigned value at NUL. No pre-existing expectation was changed.

## Verification ledger

Receipts are `.pz-runs/<label>.log` and `.json` (not committed). P/F/S are executed tests,
not compile-only selections. A label containing “green” is **not** evidence of success by itself.
Roots: H=`src/core/ext/host_test.zig`; L=`src/core/ext/ports/laguna_test.zig`;
O=`src/core/ext/oracle_test.zig`; A=`src/core/ext/test.zig`. Every filter is `EH`.

| Label | Root | P/F/S | Result / reason |
|---|---|---|---|
| `x0a-host-new-red` | H | 0/0/0 | First new-module missing imports; no executed behavioral evidence. |
| `x0a-core-compile` | H | 0/0/0 | Compile failure: ohsnap receiver and optional error-union coercion; fixed. |
| `x0a-host-first-green` | H | 6/1/0 | New snapshot incorrectly escaped raw quotes; corrected. |
| `x0a-laguna-red` | L | 0/2/0 | Behavioral RED: temperature stub always returned 0.7. |
| `x0a-laguna-temperature-green` | L | 1/0/0 + 1 aborted | Invalid scalar coercion could retain a string; unsafe union access panicked. Fixed with explicit outcome-tag check. Not GREEN. |
| `x0a-temperature-green` | L | 2/0/0 | Number-string/default/range regressions GREEN. |
| `x0a-laguna-replay` | L | 0/0/0 | Compile failure in previously uninstantiated ObjectMap construction; converted to Zig 0.17 allocator-at-put idiom. |
| `x0a-laguna-replay-red` | L | 3/1/0 | Fixture recorded pre-assignment NUL string rather than the environment value actually read; corrected oracle input boundary. |
| `x0a-laguna-replay-green` | L | 4/0/0 | All 71 Laguna cases and OOM sweep GREEN. |
| `x0a-host-behavior-red` | H | 11/1/0 | Behavioral RED: event.payload rebinding incorrectly changed current payload on keep/throw. |
| `x0a-host-behavior-green` | H | 12/0/0 | Fresh invocation binding preserves nested aliases but ignores rebinding. |
| `x0a-h0-replay` | O | 1/0/0 | Eight H0 request cases pass. |
| `x0a-h0-replay-red` | O | 0/1/0 | Intentional one-line null-is-undefined sabotage; fails the null replacement case; sabotage removed. |
| `x0a-yield-red` | H | 14/1/0 | Behavioral RED: yielding reset depth and admitted a 17th suspended frame. Fixed by bounding inflight frames too. |
| `x0a-components-green` | A | 21/1/0 | OOM sweep found startup diagnostic Writer failure returned WriteFailed rather than OutOfMemory. Fixed. |
| `x0a-components-green2` | A | 22/0/0 | Entire component selection GREEN. |
| `x0a-windows-arm64`, `x0a-windows-x64` | A | 0/0/0 each | Successful Windows compile-only emits; not execution evidence. |
| `x0a-final-green` | A | **22/0/0** | Final macOS component execution GREEN after review/cleanup. |
| `x0a-final-arm64`, `x0a-final-x64` | A | 0/0/0 each | Final Windows compile-only emits, both successful; lead must execute. |

Final emitted binaries (ignored artifacts):
- `.pz-runs/x0a-final-arm64.exe`, SHA256 `9456700fefeccd2c2c5a51c58c5bfb6012e1dac9ce05820bc7a92f520580168f`.
- `.pz-runs/x0a-final-x64.exe`, SHA256 `9620e185ccbd086e7531bed135503c0e25ca79aa65cb7ae30e9a6aef1997fd02`.

Fresh read-only verifier returned PASS for X0a components (22-test receipt reviewed;
not an independent execution). Opus was unavailable to the requested review lane;
the available secondary lane performed the review. It identified the external-writer
append limitation below. No merge/rebase/push was performed.

## Exact Windows test gate

Lead must execute **root `src/core/ext/test.zig`, filter `EH`** on Windows ARM64 and x64.
Expected selection: **22 tests**, with no Windows-only skips. The component root imports
no runtime/event_loop/sandbox/bash module. Alternatively execute the emitted binaries above
on their matching Windows architectures. Neither emitted binary was executed on macOS.

For reproducible oracle checks, from the worktree root:

```
.parity-notes/oracle/node src/core/ext/host_oracle.mjs --check
.parity-notes/oracle/node src/core/ext/ports/laguna_oracle.mjs --check
```

## X0b handoff — NOT implemented here

Anchors below refer to the unchanged base files. This lane did not modify them.

1. `src/core/providers/api.zig:13` (`Request`): add optional host/hooks capability, default null.
   `src/core/loop.zig:417` (`Opts`, pi_turns at 422) and `:880` (provider.start): thread it only
   for real Pi agent-turn requests. Leave compaction/summary/helper requests unhooked.
2. `src/core/providers/pi_wire.zig:153` (`Wire`): retain provider/model identity from Spec.
   `:1127` (`Fields`, currently private), `:1301` (`writeBody`), `:1305` (`writeBodyInner`),
   `:1354-1356` (after sampling, before serialization): expose the adapter seam and add
   `writeBodyWith` without changing the null-hook writer's bytes.
   Use `Host.beforeRequest` (`host.zig:125`) with a request-arena Value and exact Model identity;
   or the convenience `Host.rewrite` (`host.zig:165`). `rewrite` borrows its input unchanged when
   empty and otherwise allocates into the caller's **request arena**; it is not a general
   allocator-owned/deinit API. Avoid freeing a returned borrowed input or leaking intermediate maps.
3. `src/core/providers/openai_compat.zig:265-267` (`Client.chatBody`): connect only the Pi branch.
   Body construction is once at `:284`, before the HTTP retry loop at `:289`; do not hook the
   inner resend. `Client.init` is at `:165`; there is no `initPi` symbol in this base.
4. All five `src/app/runtime.zig` `.pi_turns` entry points remain untouched:
   **3507, 3682, 3933, 4211, 5435** (print/json/TUI/RPC paths). Construct/load the host from
   profile-resolved resources only, keep native allocation-free, install the mode sink, and
   thread its lifetime through every entry. Call `bindLoopThread` (`host.zig:37`) on the
   actual dispatch thread before dispatch if startup constructed it on another thread.
5. `load.zig:83` accepts the already-resolved, filtered Pi resource walk (CLI/settings provenance,
   canonical resource identity, raw display path, complete frozen package source manifest).
   It does no filesystem discovery, profile inspection or old `plugin.Set` replacement.
   Startup callers must render `Report`, honor `exitCode(.startup) == 1`, and print the hint;
   reload callers must report and continue. Pure renderers at `err.zig:23,48` do not write to modes.
6. Full EH4 tool_call result/throw semantics remain unwired (`kinds.zig:51`); the X0a test only
   proves registration refusal. EH10 flag/default and duplicate tool/flag diagnostics belong to
   registry/flag increments. EH11 real CLI tool-filter/inspect integration is not tested here.
7. EH16 body-writer CA2 null-hook byte controls/full P04 writer groups; EH17 compaction exclusion,
   CORE-06 retry vs inner HTTP retry and exactly-once mode reporting; EH34 product request/session
   negative controls; per-entry runtime tests and print/json loopback product capture remain X0b.
   Existing provider writer tests should run with root `src/core/providers/pi_wire_test.zig`,
   filter `CA2`, once wiring exists. No runtime/loop tests were claimed executed on macOS.
8. `io.zig:38-42` currently serializes trace writes across cooperating in-process hosts using
   stat + positional write. **Atomic append against unrelated external processes is not provided**;
   external writers can race that offset. Native atomic-append support / explicit ownership
   contract remains an integration gate; the two-append test covers only non-truncation and text.
9. Minimal yield/generation checks are component-tested, not full dialog/T-main concurrency or
   captured-context invalidation. Full lifecycle, mailbox, thread model/TLA, UI and PTY acceptance
   remain their planned later increments. TUI renderer deliberately omits JS stack frames (A7).
   This host does not claim Pi's RPC protocol or execute tools in parallel.

## Implementation lessons (kept inside the owned scope)

- Pi scalar-root `prepare` can return a valid *original string* when numeric coercion fails its
  range check. Inspect the tag before reading `.float`; never treat .valid as proof of coercion.
- A handler's event object is fresh per invocation. Retain nested aliases across throws, not an
  assignable alias to the host's payload binding.
- Yielding releases lock ownership, not suspended stack frames; bound both active and parked calls.
- Convert Allocating Writer's WriteFailed back to OutOfMemory and sweep diagnostic error paths too.
- Record what an oracle actually read (notably process.env NUL truncation), not what setup intended.
