# P12 S0–S1 / pure helper handoff

## Scope and files changed

All production modules below are **new and unwired**. The only existing-source
edit is `src/tests.zig:58`, importing `core/plugins/reddit_test.zig`. No existing
test expectations changed, and no native pz path changed. No registry, profile,
provider, runtime, host policy, HTTP, real-network or real `.pi` I/O was added.

| New files | Approx. lines | Change |
| --- | ---: | --- |
| `src/core/jsjson.zig` | 714 | `parse` (:44), JS value/property/truthiness/nullish semantics (:62–94), `toStr`/`stringify` (:96–105), `toNumber` (:110); iterative decoder/parser/serialization, ownership, raw-body/depth bounds |
| `src/core/jsjson_test.zig` | 527 | 24 named tests: numbers, object ordering, surrogates, BOM/invalid UTF-8, coercion failures, bounds, ownership, allocation failures and seeded crap-and-mutate |
| `src/core/plugins/common/text.zig` | 359 | UTF-16 slices, wire sanitation, whitespace, component/form encoders, ordered FormBuilder, relative ages, HTML cascade, Reddit Markdown/body/preview handling |
| `src/core/plugins/common/text_test.zig` | 116 | 9 tests, including surrogate cuts, HTML-vs-Markdown differences, invalid WTF-8 and allocation failures |
| `src/core/plugins/reddit/request{,_test}.zig` | 86 + 40 | Pure ID extraction, caps, query order, dot normalization and component encoding; 3 tests |
| `src/core/plugins/reddit/render{,_test}.zig` | 209 + 142 | Pure search/thread text/details, iterative comment flattening, injected clock, returned plugin-error flags; 6 tests |
| `src/core/plugins/oracle_test.zig` | 270 | 3 corpus replays; immutable SHA/count/group/category pins, exact request URLs, sanitized text, details, flags and clock counts |
| `src/core/plugins/reddit_test.zig` | 8 | Platform-independent aggregate; selects 45 named tests plus the JSON import test |
| `tools/p12_oracle/{generate,runtime,cases-reddit,cases-builtins,tui,pi-ai-surface}.mjs` | 127 + 234 + 181 + 447 + 11 + 4 | Sandboxed installed-source execution, synthetic fetch, deterministic corpus generation and `--check`; construction-only TUI and provider-refusing pi-ai adapters |
| `tools/p12_oracle/{README,SCHEMA,REPORT}.md`, `.gitignore`, `manifest.json`, `loop_probes.json` | docs / generated | Reproduction, schema, scope, receipts and provenance |
| `src/core/jsjson_reference.json`, `src/core/plugins/common/js_helpers_reference.json`, `src/core/tools/plugins/reddit_{reference.json,installed_source.txt}` | generated | Frozen observations and verbatim installed Reddit source |

The unused, task-created `tools/p12_oracle/cases-hn.mjs` draft is **excluded from
the commit**. The runner refused deleting it; it remains untracked and is not
imported, generated, pinned or qualified. Scratch directories are ignored.

## Frozen provenance and evidence boundary

Oracle/fixture commit: `17151998863a24a03a8d3b8ba125784bcfdeb3bb`.

Node **25.9.0**, Pi **0.85.1**, TypeBox **1.3.7**; seed `0x12c0ffee`;
epoch `1760000000000` ms, step `1500` ms. `generate.mjs:70–90` evaluates fresh
read-only scratch copies under UTC/C and Pacific/Kiritimati/de_DE. Both produce
identical bytes; a later `--check` in another scratch directory reproduced all
committed fixture bytes and the manifest. Source/package hashes and only
relative source paths are embedded. A relocated checkout was not executed.

The sandbox denies network, filesystem writes and child execution
(`runtime.mjs:10–14`). Synthetic fetch guards URL, method, ordered headers,
redirect mode and signal identity (`:64–109`). Installed sources are copied
unmodified and hash-checked. TUI records construction, not rendering/PTY layout.
Actual Request/Response body decoding runs; redirect *transport* does not.

| Fixture | Bytes | SHA-256 |
| --- | ---: | --- |
| `reddit_reference.json` | 2398884 | `029a71bab605da1a38a2b40556a886a062a91f58615fd11a6962c8385b84ed24` |
| `jsjson_reference.json` | 425935 | `c06ce9a360180302909295c81a180e9db8f8136ed3371d3f16d97d3f50531099` |
| `js_helpers_reference.json` | 75729 | `544c48703ce1a058652f66a478bc40de6f0c0ae38b503feb2b8e0803902fb274` |
| `loop_probes.json` | 56530 | `2618e0951d9f10ed1281e9e015ea2519f82ff35d3470adf46c3de53e3bbec06c` |
| `reddit_installed_source.txt` | 11372 | `f086f6c26e420550c5e0573842752c33f42e0af6d236180baaa3904fea965880` |

Corpus coverage (category counts are pinned, not just printed):

- **807 Reddit**: 748 exact URLs; 729 exact renderings/details/error flags/clock
  counts; 16 validation-only, 44 HTTP-only, 14 invalid-JSON outcomes, 4 URI errors.
  These render categories sum to 807; request coverage overlaps them. All 66
  `exact:false` IDs remain pinned; they do not weaken rendered-text comparisons.
- **1200 JSON**: 530 exact successful stringify results, 666 malformed
  classifications with native `InvalidJson`, 4 explicit depth-limit outcomes.
- **440 helpers**: every exact result or native URI/coercion error replayed.
- **8 loop probes**: raw installed-loop observations only; not a native host test.
  T5 returned plugin failures are not host errors. Thrown/loop-synthesized errors
  belong to X1. T7 offline skips startup networking, not tool availability.

## Test receipts

All Zig runs used the prescribed `rs_mac.py`, serially. Receipts are
`.pz-runs/<label>.json` and `.log` (not committed). Counts below are
**pass / fail / skip**. Compile/setup failures and zero selected tests are NOT
behavioral RED. An abort is reported separately, not disguised as a skip.

| Label | Counts | Result / reason |
| --- | --- | --- |
| `p12-json-red` | 1 / 10 / 0 | Behavioral RED: parser/coercion stubs |
| `p12-text-red` | 0 / 0 / 0 | Setup failure: ohsnap receiver; no execution |
| `p12-text-red2` | 0 / 6 / 0 | Behavioral RED: text/encoding/age stubs |
| `p12-text-green` | 0 / 0 / 0 | Compile failure: Zig 0.17 ArrayList requires `.empty` |
| `p12-text-green2` | 6 / 0 / 0 | GREEN |
| `p12-request-red` | 1 / 3 / 0 | Behavioral RED: ID/URL construction stubs |
| `p12-request-green` | 4 / 0 / 0 | GREEN |
| `p12-render-red` | 1 / 3 / 0 | Behavioral RED: pure output stubs |
| `p12-render-green` | 4 / 0 / 0 | GREEN |
| `p12-pure-green` | 34 / 1 / 0 | Allocation harness reported NondeterministicMemoryUsage: arena growth is address-dependent |
| `p12-slice-red` | 0 / 1 / 0 | Behavioral RED: negative UTF-16 low-surrogate slice |
| `p12-pure-green2` | 36 / 0 / 0 | GREEN after bounded failing-allocator sweep and slice support |
| `p12-review-red` | 1 / 2 / 0 | Behavioral RED: decoded expansion re-capped; own toString coercion incorrectly accepted |
| `p12-expansion-green` | 3 / 0 / 0 | GREEN: cap is on raw body only |
| `p12-coercion-red` | 0 / 0 / 0 | Invalid selection: no tests; not RED |
| `p12-coercion-red2` | 2 / 2 / 0 | Behavioral RED: shadowed toString, including nested arrays |
| `p12-coercion-green` | 43 / 0 / 0 | GREEN |
| `p12-oracle-red` | 0 / 0 / 0 | Replay compile failure: optional error-union conversion |
| `p12-oracle-red2` | 0 / 2 / 0; 1 abort, 1 not reached | JSON repeated BOM mismatch; helper harness mishandled expected coercion errors; deep indent narrowed before multiply |
| `p12-oracle-green` | 43 / 0 / 0; 1 abort, 2 not reached | Harness-only temporary property storage escaped its lifetime |
| `p12-oracle-green2` | 4 / 0 / 0 | All three corpora GREEN after fixes |
| `p12-final-green` | **46 / 0 / 0** | Aggregate GREEN with final hashes/counts/category snapshots |
| `p12-final-arm64` | 0 / 0 / 0 | Windows ARM64 emit PASS, no execution |
| `p12-final-x64` | 0 / 0 / 0 | Windows x64 emit PASS, no execution |

`p12-oracle-check`: `.parity-notes/oracle/node tools/p12_oracle/generate.mjs --check`
exited 0; all five generated artifacts plus manifest byte-equal, both clock/
locale runs identical, zero unmatched fetches. Node case counts are fixture
observations, not Zig test totals.

The new tests' early expectations were strengthened/corrected, not legacy ones:
Response.json strips **two** leading BOMs on pinned Node; transformed strings do
not inherit the raw 8 MiB cap; primitive-conversion errors propagate through
multiitem arrays even when Number's final answer would be NaN. Clock sampling
precedes timestamp coercion. Saturate depth before multiplying the 12-space
indent. No shortcuts relax final exact corpus comparisons.

## Windows lead gate

Exact root **`src/core/plugins/reddit_test.zig`**, filter **`P12 `** (trailing
space), on both **aarch64-windows** and **x86_64-windows**. No runtime/builtin
roots or Windows-only skips are present. Both emitted selections contain 46
tests; actual Windows execution remains required, not claimed here.

```
python3 .parity-notes/rs_mac.py "$PWD" p12-final-arm64 src/core/plugins/reddit_test.zig "P12 " --target aarch64-windows --emit
python3 .parity-notes/rs_mac.py "$PWD" p12-final-x64 src/core/plugins/reddit_test.zig "P12 " --target x86_64-windows --emit
```

Emitted binary hashes (receipts, not published product binaries):

- `.pz-runs/p12-final-arm64.exe`:
  `7ab842fd817c298d972a3c5e52666afa51869416b54d72034c96fd2bdf3d7300`
- `.pz-runs/p12-final-x64.exe`:
  `137bfed185fe5ce892e5f868876ea1c1f3f6fb8cbc5070e6239167d36beb44b3`

## Done vs deferred

- **Done in this scoped increment**: S0 Reddit/JSON/helper freeze and offline
  reproducibility (`generate.mjs:15–127`); S1 executable RED/GREEN replay and pins
  (`oracle_test.zig:58,152,240`); pure helper portion of S2, plus unwired pure
  request/render preparation (`request.zig:1`, `render.zig:1`).
- **Not full S2**: shared `Ctx.clock` and Request/Response changes are deliberately
  absent; this is an injected pure clock only (`render.zig:10`).
- **Not full S0 for P03**: no HN execution corpus/traversal; only supplemental
  registration in raw loop metadata (`runtime.mjs:233`).
- **Deferred**: host normalization/X1, HTTP/X2 and malformed-body wording/S7
  (`oracle_test.zig:187–223` counts these rather than implementing them);
  V8 diagnostic text and depth >1024 (`jsjson.zig:10–14`); registry/enablement/S4,
  provider payloads, actual TUI/PTY, real-network qualification and product
  acceptance. Nothing here enables Reddit, including offline.

## Lessons from this increment

- Check the actual pinned Response reader rather than infer JSON.parse/BOM
  semantics; keep decoded-text observations separately.
- Keep the raw-body budget separate from decoded/output expansion. Propagate OOM
  rather than translating every failure into a plugin TypeError.
- JS Number of a comma-containing array must still visit every element: a later
  non-callable own toString can throw before the eventual NaN result.
- Compiler/setup failures, zero selection, partial aborts and cross-emission are
  different receipts. Do not relabel any of them as a passing behavioral run.
