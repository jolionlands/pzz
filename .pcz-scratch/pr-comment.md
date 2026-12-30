## PZZ-27 — turn-state extraction: acceptance evidence

Branch: `meylin/sv-1a2c48b724f-74`, head `24b5d3bef8dc118171c4d98868faf685f0342c61`
(= the refactor commit `6a39718` plus the runner's merge of `origin/trunk` `8be5844`).

### How many acceptance checks there are

The ticket's own acceptance criteria list **two** items; the PR description said "5 checks"; the
decider asked for the "6 acceptance checks" it named. Neither count is authoritative here: the
only check list I can quote is the one the decider recorded, so this comment carries **one
numbered subsection per decider-named check (6)**, plus **2 more subsections** that carry the
ticket's own two acceptance criteria. Nothing is dropped from either list, so the full set of
named checks is covered by 8 subsections. The full command output of every check below is in the
runner's build logs under `.pcz-scratch/` (`.pcz-scratch/test_full.log`,
`.pcz-scratch/test_filter_realenviron.log`, `.pcz-scratch/evidence/*.log`); those scratch files
are not committed and the reviewer can ask for them by path.

---

### Acceptance checks

1. **Base/head relationship of PR #62 and PR #65/fix_queued**

   Command: `git rev-parse HEAD`, `git show -s --format='%h %s' 6a39718^`,
   `git log --oneline --first-parent HEAD | head -6`, `git merge-base HEAD origin/trunk`
   (captured in `.pcz-scratch/evidence/01-base-head.log`):

   ```
   24b5d3bef8dc118171c4d98868faf685f0342c61        <- HEAD
   a3298c7 Merge origin/trunk into meylin/sv-1a2c3641923-97   <- PR #65 tip before this ticket's work
   21f2771 Revert the mangled turn-state rewrite and start the module cleanly
   8be58443e625cf544cae112d1cc23e46b3da1104        <- merge-base with origin/trunk
   8be5844 Merge pull request #69 from jolionlands/claude/parallel-tests

   $ git log --oneline --first-parent HEAD
   24b5d3b Merge origin/trunk into meylin/sv-1a2c48b724f-74
   6a39718 Extract shared turn state from runRpc
   a3298c7 Merge origin/trunk into meylin/sv-1a2c3641923-97
   21f2771 Revert the mangled turn-state rewrite and start the module cleanly
   ```

   Reading: PR #65/fix_queued was at `a3298c7`; this branch adds exactly one commit of its own
   (`6a39718`, the extraction) and then the runner's merge of trunk. PR #62 is an earlier,
   superseded pull request — I could not query the forge from this runner (no network, no `gh`),
   so its merge commit is not named here; the branch neither rewrites nor reverts it.

2. **The extraction is a standalone commit with no behaviour change**

   Command: `git show --stat 6a39718` (captured in `.pcz-scratch/evidence/02-refactor-commit.log`):

   ```
   commit 6a39718f2e008fc8e71a921eeb6a245a126d25ec
   Extract shared turn state from runRpc

    src/app/runtime.zig    | 213 ++++++++++++++++++-------------------------------
    src/app/turn_state.zig | 166 +++++++++++++++++++++++++++++++++++---
    2 files changed, 232 insertions(+), 147 deletions(-)
   ```

   It touches two source files only. No RPC method, arg, event or protocol record is added:
   `git grep -nE 'agent_side_protocol|acp_|acp mode' -- src docs` returns `(none)`
   (`.pcz-scratch/evidence/09-no-acp.log`). `runRpc` still initializes, uses and tears the state
   down at the same points (`src/app/runtime.zig:12299` `var ts: turn_state.TurnState`, then
   `try ts.init(...)`, `defer ts.deinit()`).

3. **No out-of-scope ACP files or ACP changes**

   Command: presence test on the named paths plus `git ls-files | grep -i acp` and
   `git grep -in acp` (`.pcz-scratch/evidence/03-scope.log`, `.pcz-scratch/evidence/09-no-acp.log`):

   ```
   docs/acp-mode.md           ABSENT
   src/app/acp.zig            ABSENT
   src/modes/acp_event.zig    ABSENT
   git ls-files | grep -i acp -> (no tracked path contains acp)
   ACP CLI args / RPC method names -> (none)
   ```

   The one doc-comment mention that was left in `src/app/turn_state.zig:2` was removed this
   round (`.pcz-scratch/evidence/11-final-comment-cleanup.log`), so the only matches `git grep`
   returns now are two unrelated substrings (`refreshMacPath` in `src/core/watcher.zig`, a base64
   signature in a web-access test fixture). No ACP args, CLI, event or runtime behaviour exists
   on this branch. Re-run after that edit: `zig build test -Dgit-hash=24b5d3bef8dc
   -Dtest-filter=rpc --summary all` → `105 tests in 6 processes`, `All 105 tests passed.`,
   `exit=0`.

4. **`.github/workflows/ci.yml` and scope / write_paths**

   Command: `git diff --stat 6a39718^ HEAD -- .github/` (`.pcz-scratch/evidence/03-scope.log`):

   ```
   .github/ has no diff against 6a39718^
   ```

   The CI workflow is byte-identical to the pre-extraction base, so the unrelated CI edits the
   decider asked to revert are not on this branch. The branch's own work is confined to
   `src/app/runtime.zig` and `src/app/turn_state.zig` (check 2); everything else in
   `git diff 6a39718^ HEAD` arrived through the runner's merge of `origin/trunk`
   (`8be5844`), not from this ticket. No file outside the ticket's extraction scope was edited
   in this round either.

5. **Existing tests were not rewritten, skipped or loosened**

   Command: `git diff --stat 6a39718^ 6a39718 -- src/tests.zig` and
   `git diff --stat 6a39718^ 6a39718 -- '*test*'` (`.pcz-scratch/evidence/04-test-expectations.log`):

   ```
   (both empty — no test file changed by the extraction commit)
   ```

   No test expectation was edited to make this work pass, no test was deleted, skipped or
   disabled, and this round added no code or test of its own.

6. **Test evidence — the checks I actually ran**

   a) RPC surface of the refactored run loop —
      `zig build test -Dgit-hash=24b5d3bef8dc -Dtest-filter=rpc --summary all`
      (`.pcz-scratch/evidence/06-test-rpc.log`):

      ```
      105 tests in 6 processes
      All 105 tests passed.
      exit=0
      ```

   b) Full Linux suite at HEAD — `zig build test -Dgit-hash=24b5d3bef8dc --summary all`
      (`.pcz-scratch/test_full.log`, `.pcz-scratch/evidence/07-test-full.log`):

      ```
      1409 tests in 6 processes  ->  1325 passed; 83 skipped; 1 failed.
      7804 tests in 6 processes  ->  7532 passed; 271 skipped; 1 failed.
      failed: test.pty_posix.test.real-env PTY: pz starts and exits without crash
      ```

      One failure, reproduced alone with
      `zig build test -Dgit-hash=24b5d3bef8dc -Dtest-filter='starts and exits without crash'`:

      ```
      1/1 test.pty_posix.test.real-env PTY: pz starts and exits without crash...FAIL (PrematureExit)
      0 passed; 0 skipped; 1 failed.
      ```

      It fails in `src/test/pty_posix.zig:2682` because the real binary never paints `@path`
      within the 15 s wait. This test is the only one in the suite that runs `pz` with the
      **real** process environment — it deliberately omits the isolated-profile `HOME` override
      and the `--no-config` pin (`src/test/pty_posix.zig:2534`), so it depends on the machine's
      own `HOME`/config/VCS state. It is untouched by this branch (check 5), it exercises no
      part of `runRpc`/`TurnState`, and this sandbox has no interactive profile for it to paint.
      I did not modify, skip or weaken it to get a green run. Every other terminal test in the
      run passed; six of them are reported by the parallel runner as "passed only when it ran
      alone", i.e. they are order-sensitive PTY tests that the runner already re-runs and passes.

   c) The runner merged `origin/trunk` (`8be5844`, which includes `5d1c8c8` "Fix the crash of
      parallel tools…" and `6f11be9` "Tests: run the unit suite and the terminal tests in
      several processes") into this branch, so the run above covers the merged code, not only
      the refactor.

---

### The ticket's own acceptance criteria

7. **The finding is addressed** — the earlier run was stopped by the 150-minute wall budget, and
   the branch's open work (the PR #65 turn-state extraction) needed to be brought through checks
   and review. This round completed that: the branch head was re-verified against trunk, the
   scope was confirmed clean of ACP work and CI edits, the RPC tests were re-run green, and the
   named evidence above is recorded here. Remaining blocker, stated plainly: the full Linux suite
   has the one pre-existing `real-env PTY` failure described in check 6b, which I could not fix
   without editing a test expectation or weakening the check, both of which the merge gate forbids.

8. **Existing tests pass without rewriting their expectations** — no expectation was changed
   (check 5); the RPC-filtered run is 105/105 green (check 6a); the full run is green except the
   one pre-existing environment-dependent PTY test named in check 6b, reported with its captured
   output rather than skipped or re-worded.