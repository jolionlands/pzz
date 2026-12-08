# Round3 fresh review follow-up

The first fresh read-only review found two real gaps after the initial 26-emit
matrix: edit released retained ancestors before publication, and production
masked UnsupportedFileUrlAuthority as NoCwd/Io. Both were fixed before the final
matrix was refreshed. The requested Opus lane was unavailable (no configured API
key); fresh available reviewers inspected the full changed files, including a
completed full-file loop.zig follow-up. No reviewer edited or ran builds.

## Final static verdict: PASS; runtime qualification OPEN

- **05:** `path_guard_win.zig:329–331,996`; test at `core05b_test.zig:178`
  accepts a same-volume drive-root junction while touching only its own fixture.
- **08:** `path_guard_win.zig:237–248,926,992,1000–1022`, `edit.zig:46–99`,
  `write.zig:48–80`; FileOp retains all ancestor/link pins through mutation and
  rechecks at publication. Test at `core05b_test.zig:510` attempts replacement
  after initial open, during edit computation, in native and Pi modes.
- **32:** `path_guard_win.zig:921–923`; the operation-wide link counter is tested
  at `core05b_test.zig:262` with linear and split 32/33-link boundaries.
- **09:** `path_guard_win.zig:994–995`, test `core05b_test.zig:146,164–175`;
  dangling write propagates error.NotFound and does not create its target.
- **06:** explicit-refusal alternative, NOT UTS #46 parity.
  `file_url_host.zig:24–44`, `pi_exec.zig:202–211`, `loop.zig:1615–1619`;
  `pi_exec_guard_test.zig:69` exercises 24 real loop calls, asserts the exact
  UnsupportedFileUrlAuthority text and zero file-dispatch calls. Direct handler
  coverage is at `core05b_test.zig:37`.

No new swallowed operational errors were found. The root-frame unreachable at
`path_guard_win.zig:1022` is supported by frame construction (round 5 replaced it with
`error.RetainedWalkCorrupt`). Approvals/wrapping,
CB3, synthetic-secret environment witness, native scrub/scanner/texts, Git order,
markers, print statuses and byte-rearmed 100 ms grace were preserved.

Adding cancellation to the lower-level edit open exposed one further mapping
bug: Cancelled could become Io. A tests-first late-handler cancellation fixture
was added at `core05b_test.zig:396`, and edit now preserves Cancelled before
filesystem error mapping.

All **26 final Windows emits** were rebuilt sequentially AFTER the last source
change; the bounded reporter verified source freshness, filters and architecture.
Final native results (pass/fail/skip): paths **17/0/1**, authorities **6/0/0**,
guard **3/0/15**, files **0/0/13**, CB3+loop refusal **0/0/2**, shell **9/0/1**,
print **3/0/0**. The direct target regression is RED **0/1/0** then GREEN **1/0/0**.
Exact labels, historical invalid runs and source hashes are in `runs-r3.md`.

Outstanding: execute the exact `ROUND3.md` selections on both Windows ARM64 and
x64; qualify a real synthetic two-volume crossing/cross-and-return fixture; run
product EQUAL captures; retain the real CTRL_BREAK helper gate in `process-r2.md`.
Compile success and macOS skips are not behavioral passes. Unicode/ACE authority
mapping remains deliberately unsupported, with a named refusal and no fallback.
