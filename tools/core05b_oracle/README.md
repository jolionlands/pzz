# CORE-05b implementation and verification

This is the **round 1 historical report**, not current acceptance evidence.
Round 2 corrections and current Windows handoff are in [ROUND2.md](ROUND2.md).

Pi-profile-only owner rulings T3/T4/T6 plus A1F 6/7/13. Native confinement,
scrubbing, scanner, and result texts remain on their existing paths.

## Changes

- `src/core/pi_shell.zig`: shared `EnvMode`, inherited environment/PATH/markers,
  explicit-policy scanner predicate, Pi Git Bash search, WSL stdin transport,
  null-exit/abort normalization and byte-rearmed 100 ms exit grace.
- `src/core/tools/{bash,builtin}.zig`, `tools.zig`: carry selected profile/bin and
  environment policy, use verbatim cwd, pump bounded stdin without blocking output,
  kill the Pi process tree on abort.
- `src/core/tools/{path_guard,path_guard_win,read,write,edit}.zig`: one trusted
  cwd-wall flag, absolute root selection, bounded reparse traversal with volume/device
  validation before following mutation targets; Pi file abort error results.
- `src/app/{config,cli}.zig`: borrowed profile home selection, USERPROFILE before HOME.
- `src/modes/print/{errors,pi_result}.zig`, `src/app/{runtime.zig,../app.zig}`:
  buffer final Pi assistant text, suppress failed partial stdout, raw stderr and
  error/abort status 1; length status 0. Native streaming stays unchanged.
- `core05b_test.zig`, embedded tests and test discovery add coverage. The existing
  CB3 outside-cwd assertions now expect success; approval/Plan assertions are unchanged.

## Retained hardening divergence

Windows file access still refuses device namespaces and reserved names (including
CON/PRN/AUX/NUL/CONIN$/CONOUT$, COM/LPT digit and superscript variants), ADS,
trailing dots/spaces, oversized/invalid components, unknown reparse tags and links
past 32 traversals. Pi follows supported same-volume symlinks/junctions outside cwd.
Write/edit refuse any reparse transition to another volume/device, including a
cross-and-return chain; a direct absolute path on another drive is not a transition
from cwd and is allowed. Checks compare handle serial plus NT device/share identity.
Floor failures keep pz's Denied/tool-failed:Denied behavior, not Node ENOENT.
Native additionally retains all cwd, reparse and hardlink restrictions.

## Pi source contract

Paths below are relative to installed `pi-coding-agent/dist/`:
`core/tools/path-utils.js:42-43`; `core/tools/read.js:45,51`, `write.js:41`,
`edit.js:103` (Operation aborted); `core/tools/bash.js:253,263`
(Command aborted, null exit success); `modes/print-mode.js:110-125`
(final assistant only, error/abort 1, length 0); `utils/child-process.js:3,60-103`
(100 ms idle grace); `utils/shell.js:8-13,68-96,132-144`
(WSL transport, Git order, inherited PATH).

## Recorded native RED / GREEN evidence

Counts are pass/fail/skip; Windows compile-only is NOT a test pass.

| Labels | RED | GREEN |
|---|---:|---:|
| c05b-red-shell / c05b-green-shell-final | 0/3/1 | 5/0/1 |
| c05b-red-status (included in shell-final GREEN) | 0/1/0 | included above |
| c05b-red-wsl (included in shell-final GREEN) | 0/1/0 | included above |
| c05b-red-home / c05b-green-home | 0/1/0 | 1/0/0 |
| c05b-red-print / c05b-green-print | 0/1/0 | 1/0/0 |
| c05b-red-print-buffer / c05b-green-print-buffer | 1/2/0 | 3/0/0 |
| c05b-red-reparse / c05b-green-floor-final | 0/1/0 | 2/0/0 |

`c05b-red-files` was a fixture compile error; `c05b-red-files-2` hit the existing
macOS statx linker limitation, neither is a valid behavior RED. Windows RED
candidates `c05b-red-files-win-arm`, `c05b-red-links-win-arm`,
`c05b-red-stdin-win-arm`, `c05b-red-dangling-win-arm` are emitted but UNEXECUTED.
Earlier GREEN attempts `c05b-green-files-win-arm`, `c05b-green-stdin-win-arm`,
`c05b-green-bash-win-arm` were compile errors, corrected in later labels.
Final native runs: `c05b-green-files-mac-final` 0/0/5;
`c05b-green-print-final` 3/0/0; oracle final 10/0/0. The first added dangling
oracle assertion expected ENOENT but Node macOS returned ENOTDIR: 2 checks passed,
1 failed; this was an oracle expectation correction, not a product RED.
Receipts/logs remain uncommitted under `.pz-runs/`.

## Exact Windows lead test roots and filters (both ARM64 and x64)

Use the scoped runner with each of these combinations, then execute each emitted
binary on the matching Windows architecture:

1. `src/app/cli.zig`, filter `c05b`, extra filters
   `scrubEnv removes sensitive keys and preserves others` and
   `TC01 Pi write refuses junction parents before creating nested directories`.
   Final labels: `c05b-green-cli-win-arm`, `c05b-green-cli-win-x64`.
2. `src/core/tools/core05b_test.zig`, filter `c05b`, extra filters
   `windows secure open`, `windows checked create`, `windows verifyUnder`.
   Final labels: `c05b-green-files-final-win-arm`, `c05b-green-files-final-win-x64`.
3. `src/core/tools/pi_exec_guard_test.zig`, filter
   `CB3 Pi mode: outside paths succeed`.
   Labels: `c05b-green-guard-win-arm`, `c05b-green-guard-win-x64`.

Also execute these explicit roots with filter `c05b` on both architectures (do
not depend on lazy import discovery): `src/core/pi_shell.zig` (6 tests),
`src/core/tools/bash.zig` (3 process tests), `src/app/runtime.zig` (filter
`c05b runtime`, 1 sink test), `src/modes/print/pi_result.zig` (3 print tests), and
`src/core/tools/path_guard_win.zig` (2 identity/decoder tests). CLI adds one
end-to-end distinct-home test; config has the home selector test.
The process fixtures cover real stdin/backpressure and grandchild-abort cleanup.
No real Git install or user profile is needed. Run the oracle with
`.parity-notes/oracle/node tools/core05b_oracle/oracle.mjs` (distinct synthetic homes).

## Not yet qualified

- No Windows binaries were executed here. Windows runtime RED/GREEN counts remain pending.
- Cross-volume/cross-and-return mutation refusal and synchronized ancestor races
  lack a live multi-volume fixture test. Pure identity tests and same-volume/dangling
  junction fixtures do not replace that acceptance gate.
- Required product EQUAL captures (env/cwd/markers, outside-cwd write, abort) are pending.
- PowerShell is not an implemented Pi builtin in this base; the shared environment
  mode/helper is available, but its future executor must use it.
- Before oracle isolation was corrected, an early run replaced `process.env` rather
  than mutating its native map; Pi tilde expansion may have written `home.txt` under
  the original home. No outside-worktree inspection or cleanup was attempted. The
  oracle now asserts isolated os.homedir() before all file operations.
