# CORE-05b Round 3 — final source handoff

Branch: `hub/sa-f7ad1-6bbd4`; review base
`84de1d51b04e151685e026a9dfc6be1462ce5f5f`. Round3 follows `5ea72d0` and
supersedes Round2's **uncommitted/undefined RetainedWalk** warning. The filesystem
implementation is now integrated and compiling. This is not a Windows runtime
acceptance claim. [runs-r3.md](runs-r3.md) records every Round3 receipt, final
source hashes, and the 26 final Windows executable hashes. Implementation commit:
`ed411f1d2de98e157dea0e6ae7f97c5788bdfd15`. The fresh final static review is
recorded in [NOTES-review-r3.md](NOTES-review-r3.md).

## Changes / finding disposition

| Finding | Implementation and tests | Disposition |
|---|---|---|
| 05 | `path_guard_win.zig:324–373,938–997`: AccessRoot accepts a validated drive/UNC root with an empty relative target; a root-only file open still reports IsDir. `core05b_test.zig:178` drive-root junction roundtrip creates/probes only its own temp fixture, and exercises Pi write/read/edit plus native refusal. | Implemented; Windows execution pending. |
| 08 | `path_guard_win.zig:235–319,845–1042`: open and create in **both modes** use RetainedWalk. It reopens the root without DELETE sharing and owns every ancestor, link spelling, target-root and target-directory handle. It snapshots identity, attributes, final path and exact reparse data, and checks every mutation volume/device transition. One operation-wide 32-link budget spans split chains. Finish order: lock, after-open hook, recheck, cancellation, truncation. FileOp keeps **all** pins through edit computation and mutation (`edit.zig:46–99`, `write.zig:48–80`) and rechecks again before publication. `path_guard.zig:134–163,200–218` routes both modes through these APIs. | Implemented; Windows execution pending. |
| 09 | `path_guard_win.zig:971–997`: following a link forces OPEN and disables mkdir for its target, including the target leaf. Ordinary missing descendants after a valid directory link can still be created. `core05b_test.zig:146–176` asserts write propagates **error.NotFound**, read/edit return failed.not_found, and missing target stays absent. | Implemented; Windows execution pending. |
| 06 | `file_url_host.zig:9–47`, `file_url.zig:4,74–99`: removed incomplete ACE decoding. Non-ASCII bytes and any case-insensitive xn-- label (including percent-encoded forms) return **UnsupportedFileUrlAuthority**. ASCII/IP parsing still uses the checked WHATWG parser; authority input stays bounded at 4096 bytes. `pi_exec.zig:171–212`, `read.zig:10,89–93`, `write.zig:10,31–35`, `edit.zig:11,35–39` preserve the name through direct handlers. `loop.zig:1615–1619,2106–2116` reports **tool-failed:UnsupportedFileUrlAuthority** before file dispatch; no NoCwd/Io masking or literal retry. | Explicit named refusal/divergence, **not complete UTS #46 parity**. |

New Windows witnesses in `core05b_test.zig` also cover linear and split 32/33-link
boundaries, hardlinks for all three file tools/both modes, cancellation in the
after-open hook before truncation, and ancestor rename/replacement with both
original and outside bytes checked. Existing lock-failure tests remain selected.
`core05b_test.zig:510` now attempts ancestor replacement **after open returns**,
during edit computation, in both modes; the rename must be blocked and only the
original leaf changes. Its late-cancellation witness at line 396 exercises both
handlers and preserves original bytes. Direct handler refusal coverage is at
line 37; `pi_exec_guard_test.zig:69` drives 24 real loop calls and observes zero
file-dispatch calls for unsupported authorities.

A 32768-byte relative spelling is refused before any walking/mkdir. Sixteen old
Windows tests in `path_guard_win.zig` now use direct builtin platform gates instead
of a runtime-only helper so macOS can compile and report SKIP correctly; their
Windows assertions did not change.

### Expectations changed (not relaxed)

- Dangling write: `.failed` Result was incorrect. The handler propagates mapped
  `error.NotFound`; read/edit keep their existing not-found result shapes.
  Installed Pi write.js recursive mkdir rejects before writeFile. The new oracle
  runs its actual write executor: macOS reports ENOTDIR, Windows expects ENOENT;
  neither creates the missing target.
- The old successful xn--bcher-kva URL vector is now a named refusal. Its allocation
  failure witness uses HOST.EXAMPLE instead, because refused ACE input no longer
  reaches allocations. The explicit refusal replaces a knowingly incomplete IDNA
  implementation; it is not advertised as Node equivalence.
- The production target regression no longer expects NoCwd for unsupported
  authorities. That expectation hid the refusal as Io; it now requires the
  exact named error, and new direct-handler/real-loop witnesses cover its full
  propagation without reaching file dispatch.

### Retained hardening floor / divergences

Both modes refuse DOS/device namespaces, reserved names, streams, trailing dots
or spaces, hardlinked files, case-sensitive directories and unknown reparse tags.
Native still refuses links and confines paths to cwd. Pi follows recognized
same-volume links without a cwd wall; reads may cross volumes, but mutations
refuse **each** cross-volume/device transition, including cross-and-return chains.
Inputs/targets/link count are bounded; malformed reparse data fails closed.
Pi can allow cases refused by this floor. Unicode/ACE file URL authorities are
also explicitly unsupported until full UTS #46 handling exists; no literal-path
fallback is used. Resource limits remain deliberate, not WHATWG DNS validation.

No changes to loop approvals/wrapping, file_args, session, pi_profile, pi_skills or
pi_package_skills. CB3, `OPENAI_API_KEY=synthetic-secret`, environment passthrough,
markers, Git order, native scrub/scanner/texts, print statuses and 100 ms byte-
rearmed exit grace are preserved. Prior 01–04 and 07/home work is documented in
[process-r2.md](process-r2.md) and [home-cwd-r2.md](home-cwd-r2.md).

## RED / GREEN evidence (pass/fail/skip)

| Selection | RED | GREEN |
|---|---|---|
| Named authority refusal, both explicit URL flavors | `c05b-r3-red-authorities` **0/2/0**; `c05b-r3-red-authorities-win-flavor` **0/2/0** | `c05b-r3-green-authorities` **6/0/0** |
| Oversized relative input | `c05b-r3-red-08-bounds-valid` **0/1/0** (missing bound) | `c05b-r3-green-08-bounds` **1/0/0** |
| Named authority through target | `c05b-r3-red-authority-target` **0/1/0** (NoCwd masking) | `c05b-r3-green-authority-target` **1/0/0** |
| Production normalization + Round2 paths | Round2 REDs retained in runs-r2.md | `c05b-r3-green-paths-final-mac` **17/0/1** |
| Filesystem Windows witnesses | `c05b-r3-red-floor` **0/0/4**; `c05b-r3-red-floor-arm` / `-x64` emit only (unexecuted) | `c05b-r3-green-files-final-mac` **0/0/13**; final files/guard emits unexecuted |
| Edit publication-lifetime pins | `c05b-r3-red-edit-pins-arm` / `-x64` emitted, unexecuted | `c05b-r3-green-edit-pins-arm` and final files ARM64/x64 emitted, unexecuted |
| Direct authority handlers | `c05b-r3-red-authority-tools-arm` emitted, unexecuted | final files ARM64/x64 emitted, unexecuted |
| Late handler cancellation | `c05b-r3-red-late-handler-cancel-arm` emitted, unexecuted (Cancelled mapped to Io) | final files ARM64/x64 emitted, unexecuted |
| Loop authority refusal + preserved CB3 | initial loop RED was a test-signature compile failure, not behavioral RED | `c05b-r3-green-cb3-final-mac` **0/0/2**; `c05b-r3-green-authority-loop-arm` and final cb3 ARM64/x64 emitted, unexecuted |
| Pure guard checks + correct platform gates | `c05b-r3-green-guard-mac` compile failure from old runtime-only skip helper, not behavioral RED | `c05b-r3-green-guard-final-mac` **3/0/15** |
| Shell controls | prior Round2 behavioral REDs | `c05b-r3-green-shell-final-mac` **9/0/1** |
| Print controls | unchanged | `c05b-r3-green-print-final-mac` **3/0/0** |

`c05b-r3-red-08-bounds` was a misplaced test doc-comment compile failure, not the
valid RED. `c05b-r3-red-authority-tools` selected zero tests (wrong filter), and
`c05b-r3-red-authority-loop-arm` failed on the test observer's removed Zig params
reflection; neither is behavioral RED. The early Windows floor RED artifacts
predate the corrected NotFound assertion; use final source for execution.
No Windows runtime counts are claimed.
Pinned Node 25.9.0: `authorities-r3.mjs` **7/0**, `dangling-r3.mjs` **2/0**.
The initial dangling oracle incorrectly expected ENOENT on macOS and failed; its
platform-specific error assertion was corrected to ENOTDIR, not hidden.

## Exact Windows lead roots / filters — ARM64 AND x64

The final emit labels are `c05b-r3-final-<group>-arm` and `-x64`. All 13 selections
must execute on **both** matching Windows architectures; compilation is not a
pass. Extra filters are OR selections, supplied separately.

| Group | Root | Filter | Extra filters |
|---|---|---|---|
| shell | `src/core/pi_shell.zig` | `c05b` | none |
| bash | `src/core/tools/bash.zig` | `c05b` | `CA1B bash`; `bash handler` |
| bridge | `src/core/event_loop.zig` | `c05b-r2 process bridge:` | `bridged pipe`; `windows reaper: WAIT_FAILED` |
| paths | `src/core/tools/core05b_paths_test.zig` | `c05b-r2-` | `c05b-r3` |
| url | `src/core/tools/file_url.zig` | `c05b-r2-paths WHATWG` | `c05b-r3-authorities` |
| runtime | `src/app/runtime.zig` | `c05b-r2 runtime Pi turn` | `c05b runtime Pi print`; `MW03C owned snapshot copies` |
| cli | `src/app/cli.zig` | `c05b` | `scrubEnv removes sensitive keys and preserves others`; `TC01 Pi write refuses junction parents before creating nested directories` |
| pimode | `src/app/pi_mode.zig` | `c05b-r2 home personal` | `CA1M skills: sources follow` |
| config | `src/app/config.zig` | `c05b` | none |
| files | `src/core/tools/core05b_test.zig` | `c05b` | `windows secure open`; `windows checked create`; `windows verifyUnder` |
| guard | `src/core/tools/path_guard_win.zig` | `c05b` | `windows secure open`; `windows checked create`; `windows verifyUnder` |
| cb3 | `src/core/tools/pi_exec_guard_test.zig` | `CB3 Pi mode: outside paths succeed` | `c05b-r3-authorities:` |
| print | `src/modes/print/pi_result.zig` | `c05b` | none |

## Still NOT done / qualification gates

- **Windows runtime:** execute all rows above on ARM64 and x64, especially actual
  process children, final-output abort/EOF interleaving, bridge teardown and every
  filesystem witness. A macOS skip/Windows emit is not evidence of behavior.
- **Two-volume floor:** same-volume junctions and `sameVolume` pure vectors at
  `path_guard_win.zig:1156–1176` do not qualify a real cross-volume/cross-and-return
  mutation. The lead must run a synthetic two-volume Windows fixture.
- **Product EQUAL captures:** real bash env/cwd/markers, outside-cwd write and abort
  request bodies remain uncaptured. Component fixtures do not replace them.
- **Real CTRL_BREAK helper:** keep the four existing native tests named in
  `process-r2.md:96–103`, supplying the real build option. The scoped runner cannot
  provide it. Never fabricate a helper path to manufacture compilation.
- **UTS #46:** intentionally not implemented; the explicit named refusal above is
  the delivered alternative. No Unicode/ACE authority parity claim.
- There is no Pi PowerShell builtin executor in this base; a future executor must
  use the existing shared environment mode/helper.
