# PZZ-7 hand-in: a max-output stop is not a context overflow

Branch `meylin/sv-1a2bf7c48ec-23f`, HEAD `861747f` (runner merge of `origin/trunk`
into the PR #42 line). All commands below were run by this worker on runner host
`intrepid-fall` (posix, Zig 0.17.0) from the worktree
`/home/swarm/pcz-repos/jolionlands/pzz.worktrees/meylin-sv-1a2bf7c48ec-23f`.
Scratch logs live under `.pcz-scratch/` (git-ignored, not committed).

## Acceptance-check results (the 6 checks listed in the issue)

| # | Acceptance check | Result | Evidence (test / command / artifact) |
|---|---|---|---|
| 1 | Note names the PR #42 branch/head and carried-over commits | PASS | Section 1 below; `git merge-base remotes/origin/pcz/pzz-7 HEAD` = `fabb7312f562fd21211bfef7c177f62a99eb6476`; `git log --oneline HEAD ^remotes/origin/trunk` |
| 2 | Low-usage `length`/`max_out` stop (~10 % room) does not compact | PASS | Section 2; test `runtime tui low-usage max_out continues without compacting` (`src/app/runtime.zig:38190`), `zig build test -Dgit-hash=861747f -Dtest-filter='runtime tui low-usage max_out continues without compacting' --summary all` -> EXIT 0, `34/34 steps succeeded; 8/8 tests passed` (`.pcz-scratch/r5-low-usage-tui.log`) |
| 3 | Real context overflow (provider overflow error, or usage >= threshold) still compacts and retries | PASS | Section 3; tests `runtime tui near-full max_out compacts and retries once` (`src/app/runtime.zig:38420`) and `shouldRetryOverflowState property: max_out retries only near full context` (`src/app/runtime.zig:47167`); both runs EXIT 0, `34/34 steps succeeded; 8/8 tests passed` and `5/5 tests passed` (`.pcz-scratch/r5-near-full-tui.log`, `.pcz-scratch/r5-prop-nearfull.log`) |
| 4 | Full existing-test command, its output, and a check that existing expectations were not rewritten | PASS (with one pre-existing host failure, proven unrelated) | Section 4; `zig build test -Dgit-hash=861747f --summary all` -> `8763/9119 tests passed (354 skipped, 2 failed)`; both failures are the same host-environment PTY test `test.pty_posix.test.real-env PTY: pz starts and exits without crash`, which fails identically with trunk's `runtime.zig` (`.pcz-scratch/round5-full-suite.log`, `.pcz-scratch/round5-realenv-trunk.log`); expectation diff check in section 4 |
| 5 | Low-usage max-output follow-up + short user note | PASS | Section 5; test `runtime tui low-usage max_out continues without compacting` pins the note `[output limit reached: continuing the reply]` and the continuation prompt; `src/app/runtime.zig:10750-10786` and `:29226` |
| 6 | `git diff --name-only` proves the change stays in runtime/compaction scope; unrelated files reverted | PASS | Section 6; `git diff --name-only remotes/origin/trunk` -> `src/app/runtime.zig` only (`LESSONS.md` reverted this round) |

---

## 1. Branch continuation from PR #42

Work continued on the existing PR #42 branch line; no branch was replaced and no
history was rewritten (only new commits on top, plus the runner's own merge).

```
$ git merge-base remotes/origin/pcz/pzz-7 HEAD
fabb7312f562fd21211bfef7c177f62a99eb6476

$ git log --oneline HEAD ^remotes/origin/trunk
861747f Merge origin/trunk into meylin/sv-1a2bf7c48ec-23f
fabb731 Merge origin/trunk into meylin/sv-1a27f775867-259, keep both LESSONS entries
2f40ebb Record PZZ-7 output-limit lesson and verification
7c788fd Fix overflow property tests for output-limit continuation
afb8fd4 [issue] checkpoint: issue left 1 uncommitted file
```

- PR #42 remote ref: `remotes/origin/pcz/pzz-7`; this branch's merge-base with it
  is the task base commit `fabb7312f562fd21211bfef7c177f62a99eb6476`.
- Carried-over commits still present: `fabb731`, `2f40ebb`, `7c788fd`, `afb8fd4`.
- `861747f` is the runner's merge of `origin/trunk` (`bcd64df`) into this branch.

## 2. Low-usage `length`/`max_out` no-compaction

Tests:

- `test "runtime tui low-usage max_out continues without compacting"` —
  `src/app/runtime.zig:38190`. Stub provider answers `max_out` with no usage
  event and an unknown context window (model `"m"`), in a session seeded with an
  old turn plus a 90 KB tail, so a real compaction would have something to
  summarise. The ohsnap pins `retry_ct: u8 = 2`, `summary_start: u8 = 0` (no
  summary request was ever started), `saw_notice = true` and `events` ending in
  `prompt:ping`, `prompt:Continue from where your previous response stopped. Do
  not repeat what you already wrote.`, `text:retry-ok`.
- `test "low-usage max_out continues without compacting and overflow still compacts"`
  — `src/app/runtime.zig:47074`. Unit test on the decision helpers with
  `OverflowUsage{ .used_tokens = 52_400, .context_window = 524_000,
  .requested_output = 1024, .has_usage = true }` (10 % of the window). Pins
  `!shouldRetryOverflowState(..., low)` and
  `shouldContinueOutputLimitState(..., low)` plus
  `!shouldContinueOutputLimitState(..., retried = true)`.

Command and output:

```
$ zig build test -Dgit-hash=861747f \
    -Dtest-filter='runtime tui low-usage max_out continues without compacting' --summary all
EXIT=0
Build Summary: 34/34 steps succeeded; 8/8 tests passed

$ zig build test -Dgit-hash=861747f \
    -Dtest-filter='low-usage max_out continues without compacting and overflow still compacts' --summary all
EXIT=0
Build Summary: 34/34 steps succeeded; 5/5 tests passed
```

Not vacuous: `-Dtest-filter='zzz-no-such-test-xyzzy'` (matches nothing) reports
`34/34 steps succeeded; 4/4 tests passed` (`.pcz-scratch/round5-neg-control.log`),
so the 5/5 and 8/8 counts carry 1 and 4 extra tests respectively. Both filter
texts occur in exactly one test name in `src/`.

Logs: `.pcz-scratch/r5-low-usage-tui.log`, `.pcz-scratch/r5-unit-low-usage.log`.

## 3. Real context overflow still compacts and retries

Tests:

- `test "runtime tui near-full max_out compacts and retries once"` —
  `src/app/runtime.zig:38420`. The stub reports
  `usage.in_tok = 943_718` against the 1 048 576-token window of
  `gemini-2.5-m` (90 %, at/above the 80 % `compact_threshold_pct`) and stops
  `max_out`. The ohsnap pins `retry_ct: u8 = 3`, `summary_start: u8 = 2` (start
  #2 carried the summarisation prompt), the transcript notice
  `overflow detected:` + `retrying`, and the retried `text:retry-ok` reply.
- `test "shouldRetryOverflowState property: max_out retries only near full context"`
  — `src/app/runtime.zig:47167`. 300-iteration zcheck property: with near-full
  usage (`419_200 / 524_000`) a `max_out` stop always retries; a second
  300-iteration property asserts that with low usage the result equals
  `isOverflowError(err_text)`. Direct assertions pin both cases.
- Provider overflow error path is pinned in
  `test "low-usage max_out continues without compacting and overflow still compacts"`
  (`src/app/runtime.zig:47074`): `{"error":{"code":"context_length_exceeded"}}`
  compacts even with low usage, and `shouldContinueOutputLimitState` returns
  false for it. The same file also pins the tight-window case
  (`used 10_000 + requested 8_192 > window 16_000`).

Commands and output:

```
$ zig build test -Dgit-hash=861747f \
    -Dtest-filter='runtime tui near-full max_out compacts and retries once' --summary all
EXIT=0
Build Summary: 34/34 steps succeeded; 8/8 tests passed

$ zig build test -Dgit-hash=861747f \
    -Dtest-filter='shouldRetryOverflowState property: max_out retries only near full context' --summary all
EXIT=0
Build Summary: 34/34 steps succeeded; 5/5 tests passed
```

Implementation: `maxOutputNeedsOverflow` (`src/app/runtime.zig:29153`) and the
reordered `shouldRetryOverflowState` (`:29173`), where the provider overflow
error is checked before the `max_out` gate.

Logs: `.pcz-scratch/r5-near-full-tui.log`, `.pcz-scratch/r5-prop-nearfull.log`.

## 4. Full existing-test command, output, and expectation check

Command (unfiltered; runs all three test binaries: exe, suite, pty):

```
$ zig build test -Dgit-hash=861747f --summary all
```

Output (`.pcz-scratch/round5-full-suite.log`, 658 s):

```
+- run test 1303 pass, 83 skip, 1 fail (1387 total)
+- run test 7460 pass, 271 skip, 1 fail (7732 total)
error: 'test.pty_posix.test.real-env PTY: pz starts and exits without crash' failed:
       src/test/pty_posix.zig:2682:95 in runExecutable (tests_pty.zig) -> error.PrematureExit
Build Summary: 31/34 steps succeeded (2 failed); 8763/9119 tests passed (354 skipped, 2 failed)
```

Both failures are the same test, `real-env PTY: pz starts and exits without
crash`, which spawns the real `pz` with the runner user's real `HOME` and waits
for `@path` on screen. It is pre-existing on this host and unrelated to the
compaction change:

```
$ git show remotes/origin/trunk:src/app/runtime.zig > src/app/runtime.zig   # trunk content, then restored
$ zig build test -Dgit-hash=bcd64df -Dtest-filter='real-env PTY: pz starts and exits without crash' --summary all
EXIT=1
Build Summary: 32/34 steps succeeded (1 failed); 4/5 tests passed (1 failed)
+- run test 0 pass, 1 fail (1 total)
```

The same single test also fails with an empty `HOME` (`.pcz-scratch/round5-realenv-fakehome.log`).
With the branch's `runtime.zig` restored it fails identically
(`.pcz-scratch/round5-realenv-1.log`). Every other test in the unfiltered run
passed (8763), and the `max_out` filter across the whole tree is green:

```
$ zig build test -Dgit-hash=861747f -Dtest-filter='max_out' --summary all
EXIT=0
Build Summary: 34/34 steps succeeded
```

Check that existing test expectations were not rewritten — every removed line
in the diff against trunk (`git diff remotes/origin/trunk -- src/app/runtime.zig
| grep -E '^-[^-]'`):

```
-                        const retry_overflow = ... shouldRetryOverflow(alloc, &live_turn, model, retried_overflow);
-                        if (!retry_overflow) settings_turn.finishJoined(&live_turn);
-    return shouldRetryOverflowState(alloc, live.last_model, live.last_stop, live.last_err, model, retried);
-    if (last_stop == .max_out) return true;
-        return core.providers.types.isOverflowError(alloc, err_text);
-    try std.testing.expect(shouldRetryOverflowState(a, "m", .max_out, null, "m", false));
-test "runtime tui overflow retries once with injected live stdin" {
-    // Pi's overflow path is overflow -> compact -> retry once, and it compacts
-    // ... (5 comment lines about the seeded session)
-        \\app.runtime.test.runtime tui overflow retries once with injected live stdin.Snap
-    const a = shouldRetryOverflow(alloc, &lt, "m-1", false);
-    const b = shouldRetryOverflow(alloc, &lt, "m-2", false);
-    const c = shouldRetryOverflow(alloc, &lt, "m-1", true);
-    const d = shouldRetryOverflow(alloc, &lt, "m-1", false);
-    const e = shouldRetryOverflow(alloc, &lt, "m-1", false);
-test "shouldRetryOverflowState property: max_out forces retry in same model" {
-    try std.testing.expect(!shouldRetryOverflow(a, &live, "m", false));
```

No expected value was changed: every `-` line is either the new `OverflowUsage`
argument being threaded into `shouldRetryOverflow(State)`, the one semantic line
the ticket changes (`if (last_stop == .max_out) return true;`), a comment, or a
test/snapshot name. The `+` counterparts keep the same expectations:

- `shouldRetryOverflow gates retry to real overflow in same model once`
  (`src/app/runtime.zig:47093`): same five assertions (a/b/c/d/e), same models
  and error strings, only the extra usage argument. Its near-full usage
  (`900 / 1000`) keeps a/b/c/d/e at `true/true/false/true/false` as before.
- `shouldRetryOverflowState property: retried disables retry` (`:47127`) and
  `... model mismatch disables retry` (`:47147`): same property, same
  `expect`, same 300 iterations; only the usage argument was added.
- `... max_out forces retry in same model` was retitled `... max_out retries only
  near full context` (`:47167`) because the ticket redefines that behaviour: its
  original "every max_out retries" property is still there unchanged apart from
  passing near-full usage (`419_200 / 524_000`), and the new low-usage property
  asserts `shouldRetryOverflowState(...) == isOverflowError(...)`.
- `runtime tui overflow retries once with injected live stdin` became
  `runtime tui near-full max_out compacts and retries once` (`:38420`): its
  snap values (`retry_ct = 3`, `summary_start = 2`, `events` with
  `prompt:ping` twice) and its `saw_notice` check (`overflow detected:` +
  `retrying`) are byte-identical to trunk; the only additions are the stub's
  `.usage` event and the known-window model `gemini-2.5-m`, which are what make
  the turn a real near-full overflow now that an unknown usage is no longer
  treated as one.
- `src/core/c06_held_tools_test.zig` is untouched:
  `git diff remotes/origin/trunk --stat -- src/core/c06_held_tools_test.zig` is empty.

## 5. Low-usage max-output follow-up and user note

`src/app/runtime.zig:10750-10786` (the `if (continue_limit)` block in `runTui`):

- note shown to the user:
  `try ui.tr.infoText("[output limit reached: continuing the reply]");` (`:10759`)
- follow-up prompt: `output_limit_continuation` (`src/app/runtime.zig:29226`):
  `"Continue from where your previous response stopped. Do not repeat what you already wrote."`
- the follow-up reuses the stopped turn's `provider_opts`
  (`.provider_opts = cont_req.provider_opts`, `:10765`), so the output allowance
  is the model's original `max_out` and never grows past it;
- `retried_overflow = true` (`:10782`) makes the continuation happen once, so a
  second `max_out` cannot loop.

Test pinning both (note and continuation): `runtime tui low-usage max_out
continues without compacting` (`src/app/runtime.zig:38190`), whose ohsnap
asserts `saw_notice: bool = true`
(`std.mem.indexOf(u8, plain_out, "[output limit reached: continuing the reply]") != null`)
and `events` containing
`prompt:Continue from where your previous response stopped. Do not repeat what you already wrote.`
then `text:retry-ok`.

```
$ zig build test -Dgit-hash=861747f \
    -Dtest-filter='runtime tui low-usage max_out continues without compacting' --summary all
EXIT=0
Build Summary: 34/34 steps succeeded; 8/8 tests passed
```

Log: `.pcz-scratch/r5-low-usage-tui.log`.

## 6. Scope: unrelated files reverted

```
$ git diff --name-only remotes/origin/trunk
src/app/runtime.zig

$ git diff --stat remotes/origin/trunk
 src/app/runtime.zig | 418 +++++++++++++++++++++++++++++++++++++++++++++++++---
 1 file changed, 397 insertions(+), 21 deletions(-)
```

- `LESSONS.md` was the one remaining unrelated edit on this branch and is
  reverted to trunk in this round's commit:
  `git show remotes/origin/trunk:LESSONS.md > LESSONS.md`, after which
  `git diff remotes/origin/trunk -- LESSONS.md` is empty.
- `.gitattributes`, `.github/workflows/ci.yml`, `.github/workflows/release.yml`,
  `CHANGELOG.md`, `README.md`, `build.zig`, `build.zig.zon`,
  `docs/keybindings.md`, `docs/voice.md` are identical to `origin/trunk` on this
  branch (none of them appears in `git diff --name-only remotes/origin/trunk`).
- The single file that differs, `src/app/runtime.zig`, holds only the
  runtime/compaction logic (`OverflowUsage`, `maxOutputNeedsOverflow`,
  `shouldRetryOverflowState`, `shouldContinueOutputLimitState`,
  `output_limit_continuation`, the `continue_limit` block in `runTui`) and its
  tests.
