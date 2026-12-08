# Offline thinking-history oracle

H0 is the lossless session document prerequisite. `h0-session.mjs` runs actual
installed Pi 0.85.1 `buildSessionContext` and Node 25.9.0 JSON.parse/stringify on
six synthetic assistant messages. It opens no profile, persistent session,
child process, provider or network connection. `h0-session-reference.json` is
its recorded stdout, not hand-written expected values. Strings are compared as
UTF-16 units; complete serialized JSONL is base64 to keep the reference itself
readable by strict non-JavaScript fixture parsers.

Executed on native Windows x64 Buildbox:

```
C:/pz/oracle-tools/node-v25.9.0-win-x64/node.exe --permission --allow-fs-read=C:/pz/pi-oracle/node_modules --allow-fs-read=C:/pz/oracle-tools/thinking-history-h0-20261026 C:/pz/oracle-tools/thinking-history-h0-20261026/h0-session.mjs C:/pz/pi-oracle/node_modules/@earendil-works/pi-coding-agent
```

Node pin SHA-256: `98843732431bad6c2c165908bb7dde6fe2a221ddbc491a955d548a2e6ab9ebff`.
Script SHA-256: `31311ffff1e3f083824665d34c18f0da36b76ca0a460864253975b1c885554fe`.
Reference SHA-256: `d1a052cdaf6e0f3beafe3dbe2e236b324271e0d301473c35aaee8d0d923b85a6`.
The reference includes the actual loaded session-manager.js source path/hash.
Package version and runtime version are asserted by the script.

The six rows cover lone high/low units, scalar pairs, mixed and repeated units,
controls, surrogate-bearing object keys and opaque empty-signed content. The
Zig session test embeds these exact bytes as a literal because its scoped
package root cannot embed a file under tools; the reference remains canonical.

Numeric lexeme/insertion-order/raw-entry preservation tests are source-derived
pz retention controls. Node JSON.stringify intentionally normalizes numbers and
index keys, so those controls are not represented as Pi oracle outputs. Their
purpose is to preserve the existing raw-document contract while admitting all
JavaScript UTF-16 strings.

The approved later thinking stream/transform/request/selected-context scenarios
remain future work. These six executed H0 rows do not claim that live thinking
metadata, signatures or redaction already reach subsequent model requests.

## Typed interop numbers (2026-10-26)

`interop-numbers.mjs` calls installed Pi 0.85.1 `buildSessionContext`,
`convertToLlm`, `calculateContextTokens` and `estimateContextTokens` on 17
bash-exit and 12 usage rows. It asserts Node 25.9.0 and the package version,
records loaded-source hashes, and opens no profile, persistent session, child
process or network connection. Run from the worktree root:

```
.parity-notes/oracle/node tools/thinking_history_oracle/interop-numbers.mjs > tools/thinking_history_oracle/interop-numbers-reference.json
```

The committed JSON is actual stdout. Binary64 bits distinguish `-0` and retain
Infinity (JSON.stringify alone would lose both). Pi diagnoses nonzero decimal,
fractional, huge and overflowed exits; signed zero, underflow to zero, null and
absent exits get no exit diagnostic. The numeric replay test copies all 17
recorded exit classifications and checks retained document bytes are unchanged.

Pi also retains fractional, negative and huge usage. pz's event/carrier counters
are u64: integral representable binary64 usage is accepted, while unsupported
usage is explicitly `InvalidUsage`, not silently clamped, truncated or zeroed.
This is a representation limitation, not a claim of malformed-usage parity.
The numeric tests cover all five counters, complete carriers, raw lexemes,
checked float bounds, direct/save/reload integer agreement above 2^53,
wide-counter export and deterministic allocation rollback.

## H0c correction (2026-10-26)

Branch: `hub/sa-eb629-6b9bc`, base `607877b` (corrected H0 / jj `2ec195b6`).
Implementation commit: `b01b070d3e0550ade7d179ccef8c5cd643b62dbf`.
The six owned codec/test Zig files, H0 oracle files, and only `loadCheckpoint`
in `compact.zig` changed. `pi_interop.zig`, native event projection, and provider
files were not edited. The compact exception was necessary for whitespace-only
post-publication appends, which physical endpoint provenance cannot distinguish.

### Actual Pi evidence

`h0c-session.mjs` calls the installed Pi `migrateSessionEntries` and
`buildSessionContext` with the owner's Node 25.9.0. Its captured stdout is
`h0c-session-reference.json`; the session tests read that file from the repository
root instead of hand-authoring expected Pi values. No profile, network, provider,
child, or persistent Pi session is opened. Random migration IDs are represented
by their resulting entry ordinal, and derived message timestamps are omitted.
The source hash matches the original H0 session-manager authority above.

Reproduce without overwriting the recording:

```sh
.parity-notes/oracle/node tools/thinking_history_oracle/h0c-session.mjs --check
```

Executed successfully: captured output matches byte-for-byte. The recording
shows `3.0`/`3e0` read as version 3, `2.0`/`2e0` migrate to the second entry and
select the same kept message, and JSON.parse numeric rounding/underflow. Only
typed reads use binary64; retained numeric lexemes never change. Typed integer
accessors return null outside the signed-i64 integral domain.

### Per-item disposition and public regression tests

Test locations below are in `src/core/session/pi_json_test.zig` unless noted.
P/F/S means completed passed/failed/skipped tests, not compile status.

| Item | Disposition / correction | Regression and evidence | RED / GREEN |
|---|---|---|---|
| 1 | **FIXED**: `pi_format.zig:747–771` overlays actual typed edits, not absent/null defaults. | `H0c item1` at lines 14/28 checks exact physical write and append for both captured headers. Existing F1 mutation and v1 controls remain unchanged. | `h0c-red-1-2` 0/4/0; `h0c-green-1-3` 7/0/0 |
| 2 | **FIXED**: version and entry typed reads share checked numeric interpretation, without replacing number_string storage (`pi_format.zig:438–442,1206–1222`). | `H0c item2` at 44/59/91 replays captured versions, index migration, selected context, numeric rounding and retained lexemes. | `h0c-red-1-2` 0/4/0; `h0c-green-1-3` 7/0/0; final session 35/0/0 |
| 3 | **FIXED**: `Entry.intField` delegates to `getInt`; finite, integral, inclusive -2^63 / exclusive +2^63 guard precedes every float cast. | `H0c item3` at 81 reproduces finite 1e300 through public newCompaction/compactionTokensBefore; also checks negative overflow, NaN, infinity, fractions. Item2 checks valid boundary controls. | `h0c-red-3`: 0 completed, 1 ABRT at unchecked cast; `h0c-green-1-3` 7/0/0 |
| 4 | **FIXED in owned codec**: shared remaining budget across header and entries, including the writer's configured limit (`pi_format.zig:489–518,679–681`). **OPEN elsewhere/report-only**: `pi_interop.zig:72–78` still refreshes checkValue for each entry. | `H0c item4` at 114 uses two entries sharing a 34-slot DAG and 1 KiB string; each expanded entry fits, their session does not. Failure diagnostic identifies the second entry. This is a single quota boundary fixture, not a load generator. | `h0c-red-4-5-7-8` 1/4/0; `h0c-green-4-5-7-8b` 6/0/0 |
| 5 | **FIXED**: public scalar caps input validation work at the session byte ceiling before inspecting string/number bytes (`pi_json.zig:24–32`). Tree writing still enforces exact escaped output size. | `H0c item5` at 139 uses one max+1 allocation with an invalid first byte; RED returns InvalidNumber instead of size refusal. Short malformed and refusing-writer controls pin error identity. | same RED/GREEN as item4 |
| 6 | **FIXED**: validation charged before scanning; trim charged before whitespace fallback; all parsing/repair work shares that Work (`pi_stream_json.zig:106–145,384–391,469–485`). Session document limits allow the added validation pass (`json_depth.zig:15–24`). | Two `H0c item6` tests at `pi_stream_json_test.zig:11–39` exercise zero/small/exact quotas for blank, nonblank and invalid-encoding input through streaming and all three strict APIs. | `h0c-red-6` 0/2/0; `h0c-green-6` 20/0/0 |
| 7 | **FIXED source precision**, **REJECTED as a reproduced public failure**: baseline catch maps only malformed input; resource errors propagate, and WriteFailed is a named ReadError (`pi_format.zig:326–344,415–422`). | `H0c item7` at 154 sweeps all allocation failures and pins malformed classification. It was already GREEN before the fix: valueSize validates first, allocation failure occurs before the catch, the subsequent writer allocates nothing and has an exactly measured fixed buffer (`pi_format.zig:415–418`, `pi_json.zig:52–83`). No supported public input reproduced lost OOM/resource errors, so no fabricated failing test or injection seam was added. | item7 alone passed in `h0c-red-4-5-7-8` (that run overall 1/4/0); same GREEN as item4 |
| 8 | **FIXED**: a physical tail is retained only if its source endpoint remains in the view (`pi_format.zig:679–728`); checkpoint reconstruction also clears the later tail (`compact.zig:293–298`, only function edited). A blank-only append leaves the same endpoint, so this narrow consumer exception is necessary. | Three `H0c item8` tests at 170/183/195 cover direct truncated views, later entries plus blanks, and blank-only appends through public compact.loadCheckpoint. Both appended shapes incorrectly changed 199 bytes to 204. Full-document and existing append-tail controls still preserve bytes. | initial RED/GREEN as item4; additional `h0c-red-8-blankonly` 0/1/0; `h0c-green-final-session` 35/0/0 |
| 9 | **REJECTED as an unintended native change**: the H0 plan line 61 explicitly says no normalized/recomputed raw prefix, and line 55 keeps native event sanitization unchanged. Physical retention is intended; do not restore compaction of accepted old pz lines. | `H0c item9` at 207 drives public native Writer → ReplayReader, preserving a whitespace/CRLF-rich pz.events prefix while new lone-unit native text still sanitizes to `???` (`schema.zig:290–314`, `utf8.zig:32–62`). | Intended-behavior control, not a defect RED; final session 35/0/0 |
| 10 | **REJECTED as H0 regression; reported only**. Native-v1 rejection and stale dormant goldens both predate H0. | `H0c item10` at 251 pins public replay rejection of golden rows. At parent `7e2752a`: `pi_format.zig:368–374` already rejects them, `reader.zig:132–141` tests rejection, `golden.zig:7–11,16,45,67–69` already expects incompatible success. Golden/reader/session.zig are unchanged by H0. `session.zig:17` is only a lazy export; current `tests.zig:18–19,72–79` and `build.zig:194–200,230–235` do not register/run golden. Historical standalone execution is not established. | Intended-behavior control, not a defect RED; final session 35/0/0 |

### Runs and changed expectations

All labels have the required `h0c-` prefix. Logs/receipts are in `.pz-runs/`
(uncommitted). Compiles were serialized. Native macOS results:

| Label | P/F/S | Notes |
|---|---|---|
| `h0c-red-1-2` | 0/4/0 | Two physical-header failures, UnsupportedVersion, skipped index migration |
| `h0c-red-3` | 0 completed; 1 crash | ABRT in intField on finite 1e300 |
| `h0c-red-4-5-7-8` | 1/4/0 | Item7 control passes; aggregate quota, scalar bound and both tail tests fail |
| `h0c-red-6` | 0/2/0 | Blank fallback bypasses quota; strict validation precedes quota |
| `h0c-red-8-blankonly` | 0/1/0 | Independent review's blank-only checkpoint append: expected 199, found 204 |
| `h0c-green-1-3` | 7/0/0 | Includes existing header mutation and v1 controls |
| `h0c-green-4-5-7-8b` | 6/0/0 | Includes existing physical-tail/mutation control |
| `h0c-green-6` | 20/0/0 | Includes pinned 103 cases / 206 public calls / zero mismatches |
| `h0c-green-session` | 33/0/0 | Initial H0 session coverage before the extra blank-only case |
| `h0c-green-final-session` | 35/0/0 | All 34 H0 session tests plus existing checkpoint publication integration |
| `h0c-green-format` | 20/0/0 | Existing format/migration/graph/size/depth controls |
| `h0c-green-checkpoint` | 1/0/0 | Existing checkpoint publication-after-append integration |

Setup/correction runs, not evidence of product RED:
`h0c-green-4-5-7-8` compiled no tests (0/0/0; error-set narrowing needed an
else capture). `h0c-controls-9-10` and `h0c-controls-9-10c` compiled no tests
(0/0/0; OhSnap instance and StopReason enum corrections). The `b` and `d`
control runs each had 1/1/0 (seed lacked the assistant required for first
publication; new test initially expected U+FFFD rather than the existing `???`
sanitizer). All corrected controls pass in `h0c-green-session`.

Added 16 public behavior tests (14 session, 2 streaming). Only one existing
expectation changed: `CORE06 JSON global number fallback has a cumulative work
bound` now gives `{}` six work bytes instead of two, because validation,
trimming and the strict attempt each scan two bytes. No existing snapshots or
native event expectations changed. The other old tests run unchanged.

### Windows handoff (execution still required)

Both ARM64 and x64 **compile-only checks passed** for each set below:
`h0c-win-session-arm64`, `h0c-win-session-x64`, `h0c-win-stream-arm64`,
`h0c-win-stream-x64`, `h0c-win-format-arm64`, `h0c-win-format-x64`.
The session binaries were recompiled after the blank-only correction as
`h0c-win-final-session-arm64` and `h0c-win-final-session-x64` (both passed).
These `--emit` checks execute zero tests (P/F/S 0/0/0); they are not Windows
runtime qualification. No new Windows-only tests were added.

Lead: run these exact roots and OR-ed filters on **Windows ARM64 and x64**,
from the repository root so the captured H0c JSON fixture is readable:

1. `src/core/session/pi_json_test.zig`: `H0`, plus
   `Pi compaction checkpoint publication does not depend on a sidecar`.
2. `src/core/pi_stream_json_test.zig`: `H0c item6`, `CORE06 JSON`, `H0 review`.
3. `src/core/session/pi_format.zig`: `pi session`, `canonical`, `a v1 session`,
   `a v2 session`, `a session that is already`, `compaction drops`,
   `retainedTail compaction`, `session depth:`.

Independent read-only review initially found the blank-only checkpoint gap;
that counterexample was reproduced RED, fixed within loadCheckpoint, and
re-reviewed PASS for every item 1–8. The verifier read the full newly touched
compact.zig and confirmed publication puts the marker last (`compact.zig:962–968`),
so pre-existing blanks precede it rather than belong to its checkpoint tail.

All owned corrections are implemented. Remaining outside-lane work is the
reported pi_interop aggregate budget and dormant golden maintenance; Windows
runtime execution remains for the lead. Lesson: test typed interpretation and
physical provenance independently, include blank-only appends, and never invent
a failing public test for an unreachable post-preflight error branch.

## H0c R2 correction

Follow-up to `c1385cdd594aad919df09f9166c43d220da9037f`, on the same branch.
The original section above records the first correction, not the stronger R2
bounds/header guarantees below. The lead subsequently executed its Windows
session (35/0/0), stream (20/0/0), and format (19/0/1) sets on both architectures;
the format skip was the correctly gated macOS-only filesystem test. Those
results do not qualify these new R2 bytes.

### Changes and per-blocker disposition

| R2 blocker | Disposition and code | Public test / RED evidence |
|---|---|---|
| 1: scalar ceiling measures input, not escaped output | **FIXED**, `src/core/session/pi_json.zig:24–76`: `scalar` now preflights exact quoted/escaped string size before any output, including control and WTF-8 escapes. Oversized input still refuses before validation. | `H0c R2 scalar quotes count toward the public output ceiling` and `H0c R2 scalar control escapes count toward the public output ceiling` (`pi_json_test.zig:7–29`). Empty fixed writers previously returned WriteFailed; now SessionTooLarge. Exactly fitting strings still reach the writer and return WriteFailed. |
| 2: preflight measures superseded raw header, not emitted header | **FIXED**, `pi_format.zig:580–608,779–801`: validators and writer resolve one header and measure that same tree; the writer also uses it for measurement/emission. | `H0c R2 edited header preflight measures replacement not superseded raw cwd` at line 31 and `H0c R2 validators bound the edited typed header rather than the old raw header` at line 66. The first previously refused an in-budget replacement plus entry; the second accepted an over-budget typed replacement. Bounded fixtures use 22 MiB of escaped NULs plus a 17-level DAG, and 44.7 MiB of NULs, rather than several simultaneous 200 MiB source copies. |
| 3: raw modeled-header edits silently overwritten | **FIXED**, `pi_format.zig:272–340,375–391,562,847–897,982`: retain detached creation-time typed/raw field state, preserve one-route edits, combine identical/disjoint edits, and return ConflictingSessionHeader for divergent edits. Invalid resolved type/id/version refuses rather than being silently repaired. Strings/number tokens are copied; rare compound defaults use bounded serialized snapshots, so raw in-place mutations cannot alter provenance. | Raw/typed/conflicting/merge tests at `pi_json_test.zig:78,101,125,140`. Independent review found the raw null/default alias: seven vectors at 164 all silently wrote in `h0c-r2-red-null-conflicts`. An eighth vector reproduced the borrowed-string alias in `h0c-r2-red-borrowed-strings`. All eight now refuse. Controls at 206/250 prove unchanged absent/null/compound defaults allow typed replacements, identical `3e0`/null edits retain raw form, and every allocation failure propagates cleanly. Existing fork/header/migration/OOM controls remain unchanged. |
| 4: parseLeaky catch maps resource errors to malformed JSON | **FIXED source precision**, **not a reproduced session-level runtime failure**, `pi_format.zig:420–440,500–503`: name LimitExceeded in ReadError; map only InvalidUtf8/Syntax/UnexpectedEndOfInput to MalformedSessionLine and propagate the resource remainder. | `H0c R2 public parser resource and malformed input classifications stay distinct` at line 254 was already passing in RED: public parseLeaky quota refusals and session malformed-line diagnostics. Both passes receive identical bytes/limits. For line length n, limits are n+1 nodes and 3n work bytes; parsing consumes at most 2n plus disjoint numeric-lexeme copies totaling at most n. No supported session API exposes a smaller second quota. No synthetic failing seam or unreachable-input claim was introduced. |

Only `pi_format.zig`, `pi_json.zig`, `pi_json_test.zig`, and this report changed in
R2. `validateJson` / `validateJsonDiagnostic` now return the named ReadError
because resolving a mutable header can allocate or refuse conflicting edits.
No consumer, native event codec, provider, or policy file changed.

Added **12** focused public-behavior tests. **No existing test expectation changed
in R2** (the earlier cumulative-work expectation change is documented above).
Boundary fixtures are single quota checks, not a benchmark or load generator.
The final sealed session run took 53.38 seconds, principally boundary scans.
Both scalar bytes and compound raw fields have detached baselines; the eighth
conflict vector exercises an in-place write to parse-owned string storage.

### R2 native runs

P/F/S counts are actual completed tests. Compiles/runs were serialized; logs
and receipts are in `.pz-runs/` and are not committed.

| Label | P/F/S | Notes |
|---|---|---|
| `h0c-r2-red` | 0/4/0 completed, then 1 ABRT | First four behavioral failures reproduced; test5's optional unwrap hid subsequent cases. Corrected the test fixture/unwrap before the evidence run below; not a complete RED run. |
| `h0c-r2-red-b` | **2/6/0** | Eight supported existing-API tests: six product failures, typed/opaque and resource-classification controls already pass. |
| `h0c-r2-green` | **8/0/0** | Same eight tests after implementation. |
| `h0c-r2-green-session` | **44/0/0** | Initial R2 session coverage before exact-state follow-up. |
| `h0c-r2-green-format` | **20/0/0** | Initial R2 unchanged format/header/migration/depth/size controls. |
| `h0c-r2-green-stream` | **20/0/0** | Initial R2 shared parser controls. |
| `h0c-r2-green-opaque` | **1/0/0** | Initial R2 mutable opaque projection/publication rejection. |
| `h0c-r2-green-fork` | **2/0/0** | Initial R2 raw metadata retention and parent-link edits. |
| `h0c-r2-red-null-conflicts` | **0/1/0** | All seven presence/type/compound vectors silently wrote instead of refusing. |
| `h0c-r2-green-null-conflicts` | **1/0/0** | Same seven public vectors after exact-state snapshot fix. |
| `h0c-r2-green-header-state` | **5/0/0** | Conflict/merge/unchanged/identical raw-state controls and compound allocation-failure sweep. |
| `h0c-r2-final-session` | **47/0/0** | Final all-H0 session coverage, new exact-state controls, existing checkpoint integration and all allocation-failure sweeps. |
| `h0c-r2-final-format` | **20/0/0** | Final unchanged format/header/migration/depth/size controls. |
| `h0c-r2-final-stream` | **20/0/0** | Final parser controls, pinned 103 cases / 206 public calls / zero mismatches. |
| `h0c-r2-final-opaque` | **1/0/0** | Final existing mutable opaque projection/publication rejection. |
| `h0c-r2-final-fork` | **2/0/0** | Pre-seal existing raw metadata retention and parent-link edits. |
| `h0c-r2-red-borrowed-strings` | **0/1/0** | Seven exact-state vectors refuse; eighth in-place raw string vector silently writes. |
| `h0c-r2-green-borrowed-strings` | **0/0/0** | Setup compile error: capture shadowed helper text(); renamed helper stringValue(). Not runtime evidence. |
| `h0c-r2-green-borrowed-strings-b` | **3/0/0** | Eight-vector conflict test, default/identical controls, all-allocation-failure sweep. |
| `h0c-r2-seal-session` | **47/0/0** | Final detached-snapshot all-H0 session/checkpoint/OOM coverage. |
| `h0c-r2-seal-format` | **20/0/0** | Final unchanged format/header/migration/depth/size controls. |
| `h0c-r2-seal-stream` | **20/0/0** | Final parser controls; 103 cases / 206 public calls / zero mismatches. |
| `h0c-r2-seal-opaque` | **1/0/0** | Final mutable opaque publication/projection rejection. |
| `h0c-r2-seal-fork` | **2/0/0** | Final raw metadata and parent-link edit consumers. |

The `h0c-r2-final-*` native runs preceded the detached scalar-byte correction;
`h0c-r2-seal-*` results above qualify the actual committed implementation.

### R2 Windows handoff

All ten final `--emit` checks **passed**, executing zero tests (P/F/S 0/0/0):
`h0c-r2-seal-win-session-arm64`, `h0c-r2-seal-win-session-x64`,
`h0c-r2-seal-win-stream-arm64`, `h0c-r2-seal-win-stream-x64`,
`h0c-r2-seal-win-format-arm64`, `h0c-r2-seal-win-format-x64`,
`h0c-r2-seal-win-opaque-arm64`, `h0c-r2-seal-win-opaque-x64`,
`h0c-r2-seal-win-fork-arm64`, `h0c-r2-seal-win-fork-x64`.
The earlier `h0c-r2-win-{session,stream,format,opaque,fork}-{arm64,x64}` and
`h0c-r2-final-win-{session,stream,format,opaque,fork}-{arm64,x64}` compile-only
runs also passed, before the exact-state and detached scalar corrections
respectively. These checks are not Windows runtime qualification; no new
Windows-only tests were added.

Lead: execute these exact roots and OR-ed filters on **Windows ARM64 and x64**
from the repository root (the captured H0c fixture is repository-relative):

| Test root | Filters (OR) |
|---|---|
| `src/core/session/pi_json_test.zig` | `H0`; `Pi compaction checkpoint publication does not depend on a sidecar` |
| `src/core/pi_stream_json_test.zig` | `H0c item6`; `CORE06 JSON`; `H0 review` |
| `src/core/session/pi_format.zig` | `pi session`; `canonical`; `a v1 session`; `a v2 session`; `a session that is already`; `compaction drops`; `retainedTail compaction`; `session depth:` |
| `src/core/session/regress.zig` | `session depth: projection and publication reject mutable opaque values` |
| `src/core/session/fork.zig` | `fork retains raw branches and plugin metadata`; `fork copies the complete source and records the parent link` |

All four owned R2 changes are implemented; Windows runtime execution remains
for the lead. Outside-lane numeric consumers are still **not fixed**:
`pi_interop.zig:312` reads imported exitCode, `:408` projects usage through its
old local integer helper, and `:903` still has an unchecked float cast. Route
those to H2/H3; this codec does not claim to repair their interpretation.
The earlier interop aggregate-budget and dormant-golden findings also stand.

Independent read-only review finished **PASS on all four R2 criteria**, after
reproducing and fixing its null/default counterexample and strengthening the
borrowed-string case. It confirmed detached snapshots precede migration and
init return, and arena cleanup covers capture failures. Residual limitation:
raw-only edits are emitted correctly but do not refresh the in-memory typed
`session.header`; simultaneous divergent routes explicitly refuse. Detached
snapshots add bounded header memory overhead. No new swallowed errors,
catch-unreachable, or warning-as-success shortcuts were introduced.

R2 lesson: preflight the exact resolved representation that will be emitted,
including quotes/escapes, and keep detached creation-state provenance separate
from mutable raw/typed views. A const slice is not proof of immutable backing
storage; test in-place nested and byte edits as well as replacing Values.

## H0c R3 Windows allocation blocker — unresolved

The lead executed `93083b8f8036920410e29e6425b98402f5986c9f` on both
Windows x64 Buildbox and the ARM64 laptop. Both session runs reported
**46/1/0**, failing the unchanged `H0 existing session surrogate parse write
reload propagates every allocation failure` with `NondeterministicMemoryUsage`;
the lead reports deterministic reruns. Both stream sets passed **20/0/0**,
format **19/0/1**, opaque **1/0/0**, and fork **2/0/0**. The same lead reports
`c1385cdd594aad919df09f9166c43d220da9037f` passed on both machines. Windows
run labels were not supplied in this worktree; none are invented here.
These results supersede the R2 statement that runtime execution merely remained
pending. **R2 is not Windows-qualified.**

### Retained change and unsatisfied request

`src/core/session/pi_json_test.zig:886–905` adds
`H0c R3 surrogate roundtrip allocation failures survive declined resize and remap`.
It retains the original fixture and parse/write/reload assertion, but places
`checkAllAllocationFailures` over an outer `FailingAllocator` configured with
`.resize_fail_index = 0`. The original sweep at lines 868–884 remains unchanged.
No existing expectations changed, and no production change from R3 is retained.

A fresh source audit did **not** find the proposed reachable
AllocatingWriter/toOwnedSlice callsite:

- `pi_format.zig:779–811` already measures output, allocates exactly once, and
  emits through a fixed writer.
- Parse baselines at `pi_format.zig:511–518` and compound snapshots at
  `pi_format.zig:288–301` already use the same measured/fixed-buffer pattern.
- `pi_stream_json.zig:699–749` grows string ArrayLists but returns their items,
  not an owned-slice conversion.
- R2 does add arena-backed snapshot copies through
  `parseSessionWithDiagnostic:562 → rememberHeader:382 → HeaderField.capture:303–304`,
  and resolved-header construction during validation at `pi_format.zig:605`.
  Those can alter backing allocator state, but neither has been established as
  the exact Windows operation whose growth outcome changes between iterations.

An attempted production candidate measured all header provenance first and used
one exact owner allocation with fixed slices instead of arena dupes. Its focused
checks passed, but the full native session selection then failed the **different,
unchanged** F1/F2 allocation sweep at `pi_json_test.zig:625`. The candidate and its
structural allocation-count test were completely reverted. Its focused GREEN
is not evidence of a working fix. Independent static review found the candidate's
ownership/cleanup sound, but explicitly did not establish Windows correctness;
a separate read-only diagnosis likewise could not identify a proven root fix.

**Not done:** the requested production repair and exact failing growth callsite.
The remaining evidence needed is a non-allocating trace from the failing Windows
sweep: baseline versus unexpectedly successful iteration, failure index,
parse/write/reload phase, allocation/resize/remap sizes, outcomes, and caller
addresses. Native macOS cannot execute the failing Windows test. No access was
requested and no test was gated, skipped, caught, or weakened to hide the failure.

### R3 runs

P/F/S are completed tests; labels containing `red` are not automatically RED
proof. Logs remain under `.pz-runs/` and are not committed.

| Label | P/F/S | Disposition |
|---|---|---|
| `h0c-r3-red` | **2/0/0** | Both original and new declined-growth sweeps already pass on macOS; no reproduced product RED. |
| `h0c-r3-red-scratch` | **2/1/0** | Removed diagnostic test had a snapshot type-name mismatch; measured zero header-scratch resize/remap calls. Setup failure, not product RED. |
| `h0c-r3-red-exact-capture` | **2/1/0** | Removed structural test expected one exact owner allocation; baseline had zero. Not a reproduction of the Windows failure. |
| `h0c-r3-green-exact-capture` | **5/0/0** | Reverted exact-owner-allocation candidate, focused checks only. |
| `h0c-r3-green-session` | **48/1/0** | Candidate rejected: unchanged F1/F2 sweep reports NondeterministicMemoryUsage. Subsequent chained roots were not run. |
| `h0c-r3-restored-session` | **48/0/0** | Restored `93083b8f` production plus only the new declined-growth regression; full H0/checkpoint selection. Does not fix the reported Windows failure. |
| `h0c-r3-win-session-arm64` | **0/0/0** | Restored code plus new regression: compile-only passed. |
| `h0c-r3-win-session-x64` | **0/0/0** | Restored code plus new regression: compile-only passed. |

### Exact Windows handoff

On **both ARM64 and x64**, from the repository root, run:

- Root `src/core/session/pi_json_test.zig`; OR-ed filters `H0` and
  `Pi compaction checkpoint publication does not depend on a sidecar`.
  This now selects 48 tests, including the unchanged original sweep, unchanged
  F1/F2 sweep, and the added declined-growth sweep.
- To isolate allocation behavior at that same root, the exact OR-ed filters are
  `H0 existing session surrogate parse write reload propagates every allocation failure`,
  `H0 review F1 F2 stable ownership raw baseline and actual growth propagate every allocation failure`,
  and `H0c R3 surrogate roundtrip allocation failures survive declined resize and remap`.

The other four R2 test roots/filters in the table above remain unchanged. They
were not rerun for this test-only R3 increment. **Do not merge R3 as a production
fix or treat the Mac result or either --emit result as Windows GREEN.**

R3 lesson: neither NondeterministicMemoryUsage nor allocator-state changes name
a failing callsite. Preserve the reported sweep and capture the divergent growth
operation before choosing a production allocation strategy; reject a candidate
when it merely shifts the failure to another unchanged allocation sweep.

## H0c allocation diagnostic (separate from a production repair)

`src/core/session/pi_json_test.zig` registers the new test-only helper
`pi_json_diag.zig` and adds **`H0c diag divergent allocation trace`**. Fixture setup
and the callback's parse/write/reload/assertion body are copied exactly from the
unchanged original surrogate sweep. No production code or existing expectations
change. The diagnostic runs on macOS as well as Windows; it is deliberately not
hidden behind a Windows-only skip, so the recorder/report path can be exercised
on this host before the lead executes it on Windows.

### Instrument

The layers are callback → Trial → FailingAllocator → Recorder → test allocator.
Recorder is between the failing allocator and its backing allocator; the thin
Trial wrapper adds intentionally rejected requests that never reach Recorder.
It forwards normal growth decisions without sabotage. Counting and failing
passes invoke the same callback from the same non-inlined callsite.

Each alloc/resize/remap/free event retains operation, old/requested size, new
size, alignment, outcome, input/output pointers, the supplied caller address,
`@returnAddress()`, and up to eight frames from Zig 0.17's
`std.debug.captureCurrentStackTrace`. Two fixed 512-event buffers are reused;
there are at most 512 failing passes. Trace exhaustion is a named error, not a
silent truncated success or a fabricated allocation failure. The recorder never
prints or symbolizes during an allocator callback.

After a callback and its cleanup complete, the diagnostic compares both
sequences up to the first injected failure, including the rejected request's
identity but excluding its intentionally changed outcome. Expected OOM cleanup
is recorded but not compared. Real pointer addresses and outer harness frames
are not compared. Changed growth outcomes, a shorter successful execution,
unreached/swallowed injections, wrong errors, and byte imbalance cause a stderr
report and **`error.DivergentAllocationTrace`**. Both sequences print 20 operations
before/after the first difference (or all available operations near an endpoint),
raw stack addresses first, then best-effort symbolization via `dumpStackTrace`.
Instrumenting a run changes its address layout: a captured growth difference is
evidence to investigate, not by itself proof of the Windows regression's cause.

Four deterministic helper tests cover normal OOM versus real remap differences,
request changes exactly at injection, all four forwarded allocator operations,
an unforwarded injected allocation, stable failure sweeping, trace overflow,
and the actual stderr/raw/symbolized reporting path. The report selftest clearly
labels its synthetic divergence and catches its expected diagnostic error; the
real diagnostic never catches that error. Multi-field forwarding output uses
an ohsnap snapshot. Existing test expectations are unchanged.

### Runs

| Label | P/F/S | Meaning |
|---|---|---|
| `h0c-diag-red` | **0/1/0** | Comparator initially missed a changed remap outcome. Genuine diagnostic-helper RED. |
| `h0c-diag-green-initial` | **0/0/0** | Compile setup errors: pinned Zig 0.17 changed stack API and error-union handling. |
| `h0c-diag-api-probe`, `h0c-diag-api-probe-b`, `h0c-diag-api-probe-c` | **0/0/0** each | Temporary comptime API probes only; removed before commit. No runtime tests. |
| `h0c-diag-green-b` | **2/1/0** | Comparator/report helpers pass; real diagnostic detects a backing resize divergence and deliberately fails. |
| `h0c-diag-green-helpers` | **4/0/0** | Final deterministic recorder/comparator/forwarding/sweep/report coverage. |
| `h0c-diag-mac-trace` | **0/1/0** | Exact real diagnostic executes, prints both symbolized sequences, then deliberately fails on the detected divergence. |
| `h0c-diag-existing-sweeps` | **3/0/0** | Both unchanged original allocation sweeps and the existing R3 declined-growth sweep still pass. |
| `h0c-diag-win-arm64-initial`, `h0c-diag-win-x64-initial` | **0/0/0** each | Initial diagnostic/report helper Windows compile-only checks passed. |
| `h0c-diag-win-arm64`, `h0c-diag-win-x64` | **0/0/0** each | Final isolated diagnostic Windows compile-only checks passed. |
| `h0c-diag-win-helpers-arm64`, `h0c-diag-win-helpers-x64` | **0/0/0** each | All four deterministic helper tests compile for both Windows targets, before final reporting corrections. |
| `h0c-diag-seal-helpers` | **4/0/0** | Final helper GREEN after distinct overflow errors, boundary/cleanup comparisons, and failure counters. |
| `h0c-diag-seal-mac-trace` | **0/1/0** | Final exact-body diagnostic prints the real divergence and deliberately fails. Induced OOM; allocated/freed bytes both 11604. |
| `h0c-diag-seal-win-arm64`, `h0c-diag-seal-win-x64` | **0/0/0** each | Final isolated diagnostic compiles on both Windows targets. |
| `h0c-diag-seal-win-helpers-arm64`, `h0c-diag-seal-win-helpers-x64` | **0/0/0** each | All four final deterministic helpers compile on both Windows targets. |

All Windows rows are compile-only (`--emit`), not runtime qualification. The
sealed rows include the review correction: failing-pass trace exhaustion now
returns **DiagnosticEventLimit**, not DivergentAllocationTrace, after printing.

The isolated macOS trace has counting allocations **23**, first differing
operation **30**, failure index **3**: counting resize **9382 → 9640** succeeds,
but the same failing-pass resize declines. The latter attempts allocation
**14292** at operation **31**, where its intended OOM is injected. These are
real forwarded growth decisions, not the synthetic report selftest. This shows
the requested instrument operating; it is not a product GREEN or a Windows fix.
Full output is in `.pz-runs/h0c-diag-seal-mac-trace.log` (not committed).

### Windows execution

Lead: on **Windows ARM64 and x64**, from the repository root, use:

- **Root:** `src/core/session/pi_json_test.zig`
- **Filter:** `H0c diag divergent allocation trace`

Send the complete stderr log, including both COUNTING PASS and FAILING PASS
sections. A failure with DivergentAllocationTrace is the intended result when a
real divergence is found; a stable run instead prints its allocation/operation
counts and passes. No retries, sleeps, background loops, or load generation are
present. The original sweep and all production code remain unchanged, and the
production repair remains **not done**, pending the Windows evidence.

Recorder selfchecks use the same root with OR-ed filters `H0c diag comparator`,
`H0c diag recorder`, and `H0c diag stable` (four tests). The sealed helper emits
contain only these selfchecks; the sealed main emits contain only the requested
real diagnostic, not the synthetic reporting selftest.

Independent read-only review: **PASS for the diagnostic instrument**, after the
overflow-error correction. It confirmed exact callback fidelity, normal raw
forwarding, injection-boundary comparison, bounded recording, and honest test
classification. It did not execute Windows or qualify a production repair.

## H0c R3 production repair (2026-10-27)

The lead's Windows x64 and ARM64 diagnostic traces identified the divergent
callsite. This section supersedes the "unresolved" and "not done" statements
above; the diagnostic instrument and its selfchecks are unchanged.

### Root cause

The first divergence was operation 6 of the counting trace on both Windows
targets: `resize len=1932 new_len=2190 success=true` in the counting pass and
the identical request with `success=false` in the failing pass. The caller stack
was `pi_stream_json.zig:744` (`out.append(self.a, c)` in the decoded-string
builder), which reached `std.heap.ArenaAllocator`'s grow path through
`array_list.ensureTotalCapacityPrecise`. The session arena's single buffer was
always exactly full after each allocation, so every arena request asked the
backing allocator to extend that buffer in place. Whether the extension
succeeds is a property of the backing allocator and the address layout; the
counting pass succeeded, the fail-index-4 pass declined, took the new-node
branch, and performed one extra allocation. `FailingAllocator` counts
allocations separately from resize/remap, so every later injection index moved.
The local macOS trace showed the same class at operation 30 (`9382 -> 9640`
succeeded while counting, declined in the failing pass), which is why the
instrumented native run reproduced it even though the uninstrumented native
sweep passed. The same mechanism applies to `ArrayList` growth on the caller's
allocator (`session.entries.append`) and to any arena allocation in the parse
path, not only to the first string.

### Fix

- `src/core/session/pi_format.zig:354-441`: `StableArena` replaces
  `std.heap.ArenaAllocator` as `Session.arena` (`:477`). A request is either a
  bump inside the current block or exactly one fresh block of
  `max(needed, 4096)` bytes; the child's resize/remap is never called. Its own
  `resize`/`remap` may only adjust the newest allocation inside the block that
  already owns it, so block boundaries and the child allocation sequence are a
  pure function of the request stream.
- `src/core/session/pi_format.zig:590`: `ensureEntryCapacity` grows the entry
  list with an explicit doubling schedule using one exact `alloc` plus a copy
  and `free`, never ArrayList's remap. It is used by the parser (`:696`) and
  by public `appendEntry` (`:1139`), so the entry list cannot reintroduce
  backend-dependent growth.
- `src/core/pi_stream_json.zig:681-800`: `StringSink`/`stringBody`/`string`
  measure the exact decoded WTF-8 length with the same scan that emits it, make
  one exact allocation, then fill it through a fixed slice. The string builder
  no longer appends byte by byte to an `ArrayList`, and the removed
  `codepoint` helper no longer grows arena storage. Sink state clears a pending
  high surrogate on every literal byte, preserving the previous behavior for
  inputs such as `A\uD800B\uDC00C`.
- `src/core/session/pi_json_test.zig`: new `H0c R3 session allocation order does
  not depend on backing resize support` runs the public reader under normal and
  resize-declining backings and compares every recorded operation. New
  `pi session stable arena keeps blocks and adjusts only the newest slice`
  covers block reuse, alignment, in-place growth of only the newest slice, and
  zero-length allocation.

No test, expectation, snapshot, or production API was weakened or removed.

### RED and GREEN

All labels use the `h0c-r3fix-` prefix. P/F/S are completed tests. Compiles were
serialized. The original sweep and the R3 declined-growth sweep are unchanged.

| Label | P/F/S | Evidence |
|---|---|---|
| `h0c-r3fix-red-a` | **0/1/0** | Real diagnostic on macOS: DivergentAllocationTrace, fail_index 3, first difference operation 30 |
| `h0c-r3fix-red-b2` | **0/1/0** | New trace test RED: `expected .resize, found .alloc` |
| `h0c-r3fix-green-arena-a` | **1/0/0** | New trace test GREEN after the arena and decoder changes |
| `h0c-r3fix-green-arena-b` | **1/0/0** | Same after the required remap vtable entry |
| `h0c-r3fix-green-diag-a` | **1/0/0** | Diagnostic: `no divergence; counting allocations=21, operations=42, resize=0, remap=0; 21 failing passes propagated OutOfMemory with balanced cleanup` |
| `h0c-r3fix-green-sweeps-a` | **9/0/0** | Original sweep, F1/F2 sweep, R3 decline sweep, trace test, five diagnostic tests |
| `h0c-r3fix-green-sweeps-b` | **9/0/0** | Final source after the entries-growth change; real diagnostic still 21/42/0/0 |
| `h0c-r3fix-green-session-a` | **52/2/0** | Intermediate: the first decoder split combined escaped surrogate units across an intervening literal byte; the six Pi row test caught it |
| `h0c-r3fix-green-session-b` | **54/0/0** | Full H0 selection after the sink-state correction |
| `h0c-r3fix-green-session-c` | **54/0/0** | Final full H0 selection after the entries-growth change |
| `h0c-r3fix-green-stream-a` | **20/0/0** | `H0c item6`, `CORE06 JSON`, `H0 review`; 103 cases / 206 public calls / zero mismatches |
| `h0c-r3fix-green-stream-b` | **20/0/0** | Final source |
| `h0c-r3fix-green-format-a` | **20/0/0** | Pre-arena-unit-test format selection |
| `h0c-r3fix-green-format-c` | **21/0/0** | Includes the new stable-arena unit test |
| `h0c-r3fix-green-format-d` | **21/0/0** | Final source |
| `h0c-r3fix-green-regress-a` | **171/3/0** | Broad `session` filter; the three failures are dormant `schema.zig` ohsnap drift, a file this lane does not touch and that imports none of the changed modules |
| `h0c-r3fix-green-regress-b` | **30/0/0** | `session persistence regression` plus `session depth:` |
| `h0c-r3fix-green-regress-c` | **30/0/0** | Final source |
| `h0c-r3fix-green-fork-a`, `h0c-r3fix-green-fork-b` | **6/0/0** each | Fork selection |
| `h0c-r3fix-green-plan-control-a` | **1/0/0** | The plan-control test that calls `session.arena.allocator()` compiles and passes with the new arena type |

Setup failures (`h0c-r3fix-green-arena-b` before the remap entry,
`h0c-r3fix-green-format-b` before the test slice-length correction) compiled no
tests and are not counted as product RED.

### Windows handoff (execution still required)

Both targets were cross-compiled successfully; every `--emit` row executes zero
tests and is **not** runtime qualification. Lead: on Windows ARM64 and x64, run
the emitted binaries from the repository root (the H0c JSON fixture is read from
there):

| Root | OR-ed filters | ARM64 / x64 binary |
|---|---|---|
| `src/core/session/pi_json_test.zig` | `H0`, `Pi compaction checkpoint publication does not depend on a sidecar` (the `H0` substring also selects all five `H0c diag` tests and the new `H0c R3 session allocation order...` test) | `h0c-r3fix-win-session-arm64.exe` / `h0c-r3fix-win-session-x64.exe` |
| `src/core/pi_stream_json_test.zig` | `H0c item6`, `CORE06 JSON`, `H0 review` | `h0c-r3fix-win-stream-arm64.exe` / `h0c-r3fix-win-stream-x64.exe` |
| `src/core/session/pi_format.zig` | `pi session`, `canonical`, `a v1 session`, `a v2 session`, `a session that is already`, `compaction drops`, `retainedTail compaction`, `session depth:` | `h0c-r3fix-win-format-arm64.exe` / `h0c-r3fix-win-format-x64.exe` |
| `src/core/session/regress.zig` | `session persistence regression`, `session depth:` | `h0c-r3fix-win-regress-arm64.exe` / `h0c-r3fix-win-regress-x64.exe` |
| `src/core/session/fork.zig` | `fork` | `h0c-r3fix-win-fork-arm64.exe` / `h0c-r3fix-win-fork-x64.exe` |

Emit SHA-256 values: session ARM64 `9b89039d6d13816848fe3393bb4fd2adbb6bf23bb98b9a7fc0bd05e5e050c63e`,
X64 `f20656c2b98b08d6460d1a9d6172a1b9237cd2b65d6065b80b0b04b7e11a2bfe`;
stream ARM64 `35f47f4b4909901120b32818fbba535971c4aeccaa5ad90b0c7c6e856e1ed3f1`,
X64 `3db03dcb870a601b8b464bbcc20f795add6120b732ee52a4e7c4db286ff1a269`;
format ARM64 `2fa782ab6dd485d6033f16e04053531d275d604b9d2f8d6af87b25feaa14f4a4`,
X64 `5ea547c9946829d2a9eb5fb11c1089d555750b8a8e4263501f0b4c7c6aea1a3b`;
regress ARM64 `de8bf0c35a7a75570d4816056f87c6f60bb048d33808b6cc724f1abd79f53dde`,
X64 `7907872dcd60197670f2587cec93e56c51383fdee9ce02b66ac30026f1f7345c`;
fork ARM64 `8c771d067a3c67f74957321892a31ab4d82266b304f1f8eaf21d65452ebf7233`,
X64 `65271aa58c8d636130bbb739cac8eef4d152a4e442ee7f058552445e48d1a6e4`.

The expected Windows result is the original surrogate sweep passing together
with the R3 decline sweep and the trace test; the diagnostic must print
`no divergence` with zero resize and zero remap operations. A residual
NondeterministicMemoryUsage means a session allocation site outside these owned
files still depends on backing growth; the diagnostic will name its first
divergent operation.

R3 repair lesson: the divergent operation is the *arena's* in-place buffer
growth, not the `ArrayList` API surface alone. Any allocation in a swept path
that asks a backing allocator to resize an earlier block can change the
allocation count. Measure scalar output exactly, allocate once, and give owned
storage a block policy whose boundaries never depend on whether the backing
allocator can extend.
