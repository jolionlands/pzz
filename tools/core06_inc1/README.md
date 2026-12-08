# CORE-06 increment 1 handoff

Branch: `hub/sa-8d409-6b777`. Base: `70253517ed4ed0ec5d0daf102b691b53d7971f64`.
Contract: `.parity-notes/sdd/core-06-brief.md` §4.5 and §8 increment 1.
CORE-05 Rulings remain in effect; this increment does not undo CORE-05a.

## Changes

- `src/core/providers/api.zig:48`: `Msg.failed`, default false; no persisted field.
- `src/core/loop.zig:420-425,533-545,699-778,818`: Pi-only history failure marking
  from live/replayed error and canceled stops, and an error while responding. Reverse scan
  skips tool results/images and stops at a real prompt, clear or different assistant response.
- `src/core/loop.zig:571-600,754,1051`: distinguish synthetic image-result users from real
  prompts; preserve Pi response number/responding across those images. Native boundaries unchanged.
- `src/core/loop.zig:919,1123-1146,1275-1383`: thread `pi_keep_failed`, mark cancellation
  in live Pi history, omit failed items by default, or pass their metadata/content to the Pi writer.
- `src/core/providers/pi_wire.zig:496,571,682-697,784-792`: combine failed chunk flags;
  ignore failed usage anchors while still estimating their blocks; flush earlier pending calls
  before skipping the failed assistant, without adding its calls to pending state.
- `src/app/runtime.zig:363-374,492-494,3400-3415,3475-3704,3956,4235,5460,14222-14331`:
  derive retention from the selected client's actual Pi chat writer, not provider name or OAuth;
  wire print/JSON/TUI sync/TUI live/RPC and refresh after route selection.
- `src/core/loop.zig:3059-3392`: nine new C06 tests (live/replay, imported Pi history,
  cancellation despite unavailable replay, native controls, default-drop/opt-in projection,
  allocation failures, clear boundary, image-result error/cancel/err-only matrix). Projection
  and its allocation sweep also exercise an image-bearing tool result.
- `src/core/providers/pi_wire_test.zig:237-330,478-535`: two new C06 replays; Builder now
  keeps failed usage, marks every assistant chunk, preserves an empty assistant, and numbers
  plain assistant responses too. Replays 17 R cases / 31 requests / 4 estimates in each shape
  (62 body and 8 estimate comparisons). R-CONT contributes to inventory but makes no request.
- `src/app/runtime.zig:28447-28569`: five new runtime tests through actual entry points and
  loopback HTTP, with resumed error/canceled history and the pre-filter estimate rule.
  The live test uses the existing notification seam and actual worker completion/join path.
- `src/app/runtime.zig:10464-10489`: strengthen existing CA2 route-selection test with
  not-ready/native/Pi retention checks. Other changed existing tests only gain signature arguments;
  **no existing expected value changed**. Corrections were to new snapshots' ohsnap type rendering.
- `LESSONS.md:3-27`: record pre-transform sizing, image-result boundaries, route propagation and allocation-test lessons.
- `tools/core06_inc1/audit.mjs`: read-only src call-site / immutable R-fixture inventory helper.

The existing CORE-06 fixtures and oracle generators were not edited or regenerated.
Pinned `core06_turn_reference.json` SHA-256:
`710fced89ea9b2b51c007b660488adae59fc0ed5dbc747d3e23ffd6718a23bea`.

## Executed evidence (macOS)

Counts below are **pass / fail / skip**. Logs and runner metadata are in `.pz-runs/` (not committed).
No full suite, direct Zig invocation, benchmark or stress run.

| Label | Root; filters | Counts | Meaning |
|---|---|---|---|
| `c06-1-hist-red` | `src/core/loop.zig`; `C06` | 1 / 3 / 0 | Asserted missing live/replay/imported failure marks and cancellation mark. Imported snapshot also needed the ohsnap bool type labels corrected. |
| `c06-1-wire-red` | `src/core/providers/pi_wire_test.zig`; `C06` | 0 / 2 / 0 | Leaked failed text/thinking/calls; used failed usage (9901 instead of 5701). |
| `c06-1-hist-green` | loop; `C06`, `CA2`, request/image regressions | 11 / 0 / 0 | Initial history implementation. |
| `c06-1-wire-green` | wire test; `C06`, `CA2` | 20 / 2 / 0 | Body/estimate checks passed; new inventory struct snapshot rendered a local type name. Replaced with a string snapshot. |
| `c06-1-wire-green2` | wire test; `C06`, `CA2` | 22 / 0 / 0 | Final wire selection. |
| `c06-1-projection-green` | loop; `C06`, `CA2`, `C05a` | 15 / 1 / 0 | Allocation-sweep diagnostic writer returned WriteFailed for injected OOM; changed diagnostic to fixed buffer. |
| `c06-1-projection-green2` | same | 0 executed | Compile error: fixed Writer uses buffered(), not written(); not behavioral RED. |
| `c06-1-projection-green3` | same | 16 / 0 / 0 | Projection and allocation controls green. |
| `c06-1-final-loop-green` | loop; exact final filters below | 20 / 0 / 0 | Before the review's image-result regression. |
| `c06-1-api-green` | API; exact final filters below | 9 / 0 / 0 | Existing native ownership/guard/stop controls. |
| `c06-1-runtime-red-skip` | runtime; `C06 runtime` | 0 / 0 / 5 | Pre-wiring runtime tests are Windows-only, not behavioral RED here. |
| `c06-1-final-runtime-skip` | runtime; `C06 runtime` | 0 / 0 / 5 | Pre-review gate confirmation, not runtime GREEN. |
| `c06-1-images-red` | loop; image projection + image-result regression | 0 executed | Compile error: ambiguous mock dispatch `run`; not behavioral RED. |
| `c06-1-images-red2` | same | 0 / 2 / 0 | Projection exposes the leak; actual-loop fixture had invalid read args and did not return an image. Corrected the fixture, not product code. |
| `c06-1-images-red3` | same | 0 / 2 / 0 | Valid image result: live/replay Pi assistant chunks remain unmarked for err/cancel/err-only; native controls match. |
| `c06-1-images-green` | loop; exact final filters below | 21 / 0 / 0 | Image boundary fix plus all final loop controls. |
| `c06-1-final2-wire-green` | wire test; `C06`, `CA2` | 22 / 0 / 0 | Refreshed final immutable fixture/body/estimate comparisons. |
| `c06-1-final2-api-green` | API; exact final filters below | 9 / 0 / 0 | Refreshed final native API controls. |
| `c06-1-final2-runtime-skip` | runtime; `C06 runtime` | 0 / 0 / 5 | Final gate confirmation, not runtime GREEN. |

Final executed component selections: **52 passed, 0 failed, 0 skipped**; five runtime tests skipped.
The Windows runtime red candidates (`c06-1-runtime-red-arm64` / `-x64`), intermediate
`c06-1-runtime-green-arm64`, and eight `c06-1-final-*` emits are compile-only,
superseded by the eight **final2** artifacts below. All executed runs finished without timeout.
The ownership sweep is bounded `checkAllAllocationFailures`, not a load/stress test.

## Required lead execution on BOTH Windows ARM64 and Windows x64

Exact roots and OR filters (the scope runner's repeated `--extra-filter` arguments):

| Root | Filters |
|---|---|
| `src/core/loop.zig` | `C06`; `CA2`; `C05a`; `buildReqMsgs`; `session-undo: replayed Pi images` |
| `src/core/providers/pi_wire_test.zig` | `C06`; `CA2` |
| `src/core/providers/api.zig` | `StopReason`; `wrapUntrusted`; `native patch provider result` |
| `src/app/runtime.zig` | `C06 runtime`; `C05a`; `CA2`; `CB3U`; `MW03C actual print` |

`pi_wire.zig` is exercised through `pi_wire_test.zig`; the latter is its test root.
Execute all five new `C06 runtime ... excludes failures after estimating them` tests,
not just the direct TurnCtx tests. Expected resumed request has distinct `old` and `seed`
user messages, successful `good`, and user `next`; no failed content; reply cap 203.
The earlier successful usage is 1200; the failed 18000-character partial still adds 4500
and `next` adds 1 to the estimate (5701); the failed usage 9900 is not an anchor.

### Final emitted test binaries (compile-only)

Each label below compiled successfully with the exact corresponding selection above;
0 tests executed, pass/fail/skip counts N/A. Binaries are `.pz-runs/<label>.exe`.

| Label | SHA-256 |
|---|---|
| `c06-1-final2-runtime-arm64` | `98459089d2c0ae2c13d4565dcc4fc173e1732bf075223d0f385f2e79176ef3c3` |
| `c06-1-final2-runtime-x64` | `f5cf99c13cec4fd1b22c0d22590165c0ab01d5f015651bedeccf8f80e4ef4894` |
| `c06-1-final2-loop-arm64` | `f68aa02a3934d7e0bc3b824cf097b71bef5bf46c01e66840e2931e9aeb47aa5c` |
| `c06-1-final2-loop-x64` | `c025028a1ee677aa52b38029c2e7709ed79c666db11d17b9c42d400208e6111f` |
| `c06-1-final2-wire-arm64` | `5a175c502868a799fd604b28672cb8015bd87df9487461c9fcffa05b5042b871` |
| `c06-1-final2-wire-x64` | `71fe75461700f88698c98b8691eeed704e0cb6e166a1f2fd5b22022df4923b85` |
| `c06-1-final2-api-arm64` | `a6027884a2d37a43f8872f3dea638ecbc2863d23181e701d57c5ab10d3c1efb1` |
| `c06-1-final2-api-x64` | `ed0dee9d9a60e7efed666679a112e2b4d13fc3d17b613f3e8814414cda2726a1` |

## Done / not done

Implemented increment-1 source criteria at the references above; local component behavior is green.
Windows runtime behavior is **not yet verified** (`src/app/runtime.zig:28474` platform gate).
Native runtime controls, actual builtin behavior and model switches also need the emitted Windows runs.

Deliberately deferred, not claimed fixed:
- `src/core/loop.zig:1036` still dispatches tool calls eagerly. A later error does not undo tools
  that already ran or remove their results (increment 2 owns dispatch/decoder changes).
- `src/core/providers/openai_compat.zig:761-774` still has its existing stream-end/finish handling;
  this increment only excludes responses already identified as err/canceled (increment 2).
- `src/core/providers/http_client.zig:58-60` keeps native/provider HTTP retries; no Pi agent retry
  machine, overflow handling, error-text normalization or new settings (increments 3-5).
- Session persistence/export shape and other dialect decoders remain unchanged (increments 6-7).
- No new product-binary/PTY/real-Windows capture; runtime tests use existing test I/O seams.

## Independent source verification

Requested fresh Opus review could not start (no configured API key); no Opus PASS is claimed.
The initial default-lane review (`sa-f7686-6b7a1`) found the image-result boundary leak.
Added the valid-image RED regressions above, fixed both live/replay call sites, and reran GREEN.
Fresh read-only default-lane review `sa-ca11-6b7c5` returned **SOURCE PASS** after completing
full reads of all five changed Zig files (including all 29311 runtime lines), LESSONS and tools.
It confirmed no new `catch {}`, `catch return null`, warning-only substitutes or `unreachable`,
and no existing expected-value weakening. No source changes requested.

**Windows behavioral acceptance remains UNVERIFIED**, not covered by that source PASS.
The lead must execute the exact selections above on both architectures; emits are not GREEN.
