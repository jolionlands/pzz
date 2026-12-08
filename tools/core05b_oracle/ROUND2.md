# CORE-05b Round 2 handoff

**Historical Round2 record.** [ROUND3.md](ROUND3.md) supersedes the filesystem
integration status and URL authority behavior below, and provides final-source
Windows compile evidence and the updated lead execution matrix.

**Partial delivery:** [FINAL-STATUS-r2.md](FINAL-STATUS-r2.md) supersedes completion
claims below: 05/08/09 remain unintegrated, and 06 still lacks complete UTS #46
Unicode authority handling. Unfinished filesystem worktree edits are excluded.

Review base: `84de1d51b04e151685e026a9dfc6be1462ce5f5f`. Labels use
`c05b-r2-`. All runtime tests below ran only on macOS unless explicitly stated.
Windows emit success is compilation, **not a runtime pass**.
The complete label/count inventory (including failed setup attempts) is
[runs-r2.md](runs-r2.md); its reporter only reads receipts and never executes them.

## Findings and source changes

| Finding | Changes | Detailed evidence |
|---|---|---|
| c05b-01 | Owned-PID fallback after any POSIX group error; immutable PID; trusted asynchronous Windows taskkill | [process-r2.md](process-r2.md) |
| c05b-02 | Checked bounded Windows bridge stop; terminal overlapped completion before storage release | [process-r2.md](process-r2.md) |
| c05b-03 | Pre-abort, live post-exit abort/deadline, bounded Pi reads, post-spawn error ownership | [process-r2.md](process-r2.md) |
| c05b-04 | Missing status separate from every DWORD; production unsigned rendering | [process-r2.md](process-r2.md) |
| c05b-05 | Drive-root junction handling | Filesystem lane integration pending |
| c05b-06 | Node file URLs and tilde join; ordered screenshot/NFD/apostrophe read variants | [paths-r2.md](paths-r2.md) |
| c05b-07 | Pi literal cwd captured at both real app dispatch boundaries, native realpath retained | [home-cwd-r2.md](home-cwd-r2.md) |
| c05b-08 | Shared pinned walker with the cwd wall as policy | Filesystem lane integration pending |
| c05b-09 | Dangling mutation returns NotFound rather than creating a missing directory target | Filesystem lane integration pending |

Lead ruling (a) is also implemented: personal skills use nonempty raw HOME then
homedir; PI_PACKAGE_DIR and tool tilde use homedir. Three separate Windows CLI
fixtures replace the round-1 combined fixture's incorrect personal-skills
expectation. See [home-cwd-r2.md](home-cwd-r2.md).

No changes to loop approval/wrapping, file_args.zig, session code, pi_profile.zig,
pi_skills.zig or pi_package_skills.zig. Native path wall, scanner, environment
scrub, shell selection, texts and termination policy stay on their native paths.
Pi environment secret/marker and Git order controls are unchanged, as are the
100 ms byte-rearmed exit grace and print abort/error/length statuses. The
synthetic environment test still contains `OPENAI_API_KEY=synthetic-secret`.

## Executed RED / GREEN counts

Counts are **pass/fail/skip**, not compiler diagnostic counts. Detailed reports
also identify failed setup/snapshot-format attempts; those are not behavioral
REDs. Windows-only RED candidates are unexecuted.

| Surface | RED label / counts | Final GREEN label / counts |
|---|---|---|
| Owned PID, absent group | `c05b-r2-red-process-pid-fallback` 0/1/0 | `c05b-r2-green-shell-dword-final` 9/0/1 (shared final group) |
| Any group error | `c05b-r2-red-process-all-group-errors` 0/1/0 | same final group |
| Post-exit abort/deadline | `c05b-r2-process-cancel-red2` 0/1/0 | same final group |
| Full DWORD rendering | `c05b-r2-red-dword-sentinel` 0/1/0 | same final group |
| URL/tilde | `c05b-r2-red-paths-mac` 0/2/1 | `c05b-r2-green-paths-final-2` 10/0/1 (shared final group) |
| Ordered read variants | `c05b-r2-red-fallback-behavior` 1/5/0 | same final group |
| Platform-independent URL drive root | `c05b-r2-red-url-drive-root-isolated` 0/1/0 | `c05b-r2-green-url-drive-root-isolated` 1/0/0 |
| Personal HOME | `c05b-r2-red-home-personal` 0/1/0 | `c05b-r2-green-home-personal-final` 2/0/0 |
| Home capture allocation ownership | `c05b-r2-red-home-env-oom-valid` 0/1/0 | `c05b-r2-green-home-env-oom` 2/0/0 |
| Print preservation | unchanged controls | `c05b-r2-green-print-preserved` 3/0/0 |

Installed-Pi/Node-25.9.0 synthetic oracles: `home-r2.mjs` 3/0,
`urls-r2.mjs` 18/0, `paths-r2.mjs --oracle` PASS. The new canonical NFD data
has 2,081 records / 20,539 bytes and pinned SHA256 in `paths-r2.md`.

## Exact Windows roots and filters: ARM64 AND x64

Execute each selected test binary on its matching Windows architecture. These
are scoped combinations, not a request for the full suite.

| Root | Filter | Extra filters |
|---|---|---|
| `src/core/pi_shell.zig` | `c05b` | none |
| `src/core/tools/bash.zig` | `c05b` | `CA1B bash`; `bash handler` |
| `src/core/event_loop.zig` | `c05b-r2 process bridge:` | `bridged pipe`; `windows reaper: WAIT_FAILED` |
| `src/core/tools/core05b_paths_test.zig` | `c05b-r2-` | none |
| `src/core/tools/file_url.zig` | `c05b-r2-paths WHATWG` | none |
| `src/app/runtime.zig` | `c05b-r2 runtime Pi turn` | `c05b runtime Pi print`; `MW03C owned snapshot copies` |
| `src/app/cli.zig` | `c05b` | `scrubEnv removes sensitive keys and preserves others`; `TC01 Pi write refuses junction parents before creating nested directories` |
| `src/app/pi_mode.zig` | `c05b-r2 home personal` | `CA1M skills: sources follow` |
| `src/app/config.zig` | `c05b` | none |
| `src/core/tools/core05b_test.zig` | `c05b` | `windows secure open`; `windows checked create`; `windows verifyUnder` |
| `src/core/tools/path_guard_win.zig` | `c05b` | `windows secure open`; `windows checked create`; `windows verifyUnder` |
| `src/core/tools/pi_exec_guard_test.zig` | `CB3 Pi mode: outside paths succeed` | none |
| `src/modes/print/pi_result.zig` | `c05b` | none |

The lead's existing native CTRL_BREAK fixture tests additionally require its real
helper build option; exact test names and scoped-runner limitation are listed in
`process-r2.md`. Do not insert a fake helper path to manufacture a compile pass.

Latest Windows compile-only labels are listed in each detailed report. The
process final-callback witness and all seven bridge witnesses compile on both
architectures, including the native controls. Runtime dispatch/home tests and
path vectors also have two-architecture emit receipts.

## Acceptance still pending

- Execute Windows RED candidates and GREEN groups above on ARM64 and x64. No
  Windows runtime pass is claimed here. In particular the final callback/EOF,
  bridge cancellation races and actual DWORD children need execution.
- Qualify cross-volume/cross-and-return mutations on a real synthetic two-volume
  Windows fixture. Same-volume fixtures and pure identity checks are insufficient.
- Run product request captures (bash env/cwd/markers, outside-cwd write, aborted
  command) and require EQUAL request bodies. These are not component-test claims.
- There is still no Pi PowerShell builtin executor in this base; a future one must
  use the existing shared environment mode/helper.
