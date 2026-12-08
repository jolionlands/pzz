# P22 I9/I1: installed gate oracle and isolated Zig gate

## Scope and changes

This increment is **not product enablement**. It adds only new files plus the two
imports at `src/tests.zig:6-7`. Native pz and Pi-profile runtime behavior are untouched.
No owner configuration was read or copied; every config in this oracle is synthetic.

- `ap_oracle.mjs:25-89`: Node 25.9.0 permission sandbox, fresh worktree-local home,
  installed Pi 0.85.1 loader, unmodified pi-apply-patch 0.1.1 factory. `probe.ts`
  is only an export bridge through Pi's event bus. No network/child authority in
  the worker. Read-only context aliases may resolve outside the worktree; only
  the supplied aliases are admitted, and the manifest uses their logical names.
- `ap_oracle.mjs:105-234`: five required AP groups, six supplemental raw-UTF8
  cases, real registered `tool_call` handler, cache/reset assertions, source
  hashes, exact-byte checks and negative control. Registry finals are an explicit
  Pi-style filtering simulation, **not a real AgentSession integration test**.
- `source_path.mjs:5-9`: normalize path components/separators/case before source
  reads, rejecting `dist/bundle` on POSIX and Windows. Its nine tests never read
  any such path.
- `src/core/ext/apply_patch_gate.zig:33-145`: bounded supplied-read-outcome config
  parsing, explicit diagnostics, last duplicate JSON key wins, cache/reset, pure
  default GPT predicate, mode short-circuits. Reuses the existing pure
  `pi_exec.Utf8Decoder` so malformed bytes in ignored fields do not erase `off`.
- `apply_patch_gate.zig:156-233`: keep unmanaged names/order/duplicates, append
  `[apply_patch,edit,write]` or `[edit,write]`, compare JS UTF16-sorted/NUL-joined
  values, preserve no-op `null`, exact veto. Edit/write stay advertised (T8).
- `src/core/ext/apply_patch_def.zig:3-26`: installed static tool definition,
  embedded evaluated description, schema and JSON serialization. Does not
  publish, dispatch, wrap or execute a tool.
- `apply_patch_gate_test.zig:77-216`: eight replay/pin/T8 tests.
  `apply_patch_gate_extra_test.zig:14-169`: six diagnostic, cache, short-circuit,
  bounds, all-allocation-failure and 64-seed crap/mutate/idempotence tests.
- `src/core/ext/p22_reference/`: eight generated files, 611 vectors in six JSON
  groups, resolved description without a trailing newline, source manifest.

### Deliberate boundaries (not full parity)

- T8 pz `Config{}` / `load` / `parse` / `Cache.load` default to **on**; installed
  missing/bad-file default is **auto**. `loadDefault(...,.auto)` is an explicit
  oracle-comparison entrypoint, not a hidden runtime fallback.
- I1/D-8 defers custom regexes. Any string in `gptIdPatterns`, even `"("`, is
  classified custom; no partial ECMAScript compiler or invented invalid-pattern
  fallback. `requireSupported` and a predicate that actually needs patterns
  return `UnsupportedApplyPatchPatterns`. On/off and null/Codex/empty-ID
  short-circuits do not consult patterns. Invalid-only arrays therefore remain
  an explicit divergence from installed code, which skips invalid regexes.
- The five required groups contain **605** vectors: **544 exact serialized output
  comparisons and 61 named refusals**, not 605 equality passes. Breakdown:

  | Group | Cases | Exact | Named refusal |
  |---|---:|---:|---:|
  | AP-cfg | 28 | 25 | 3 |
  | AP-pred | 108 | 50 | 58 |
  | AP-gate | 288 | 288 | 0 |
  | AP-veto | 180 | 180 | 0 |
  | AP-def | 1 | 1 | 0 |
  | AP-utf8 (supplemental) | 6 | 6 | 0 |

  Total with supplement: **611 / 550 exact / 61 refused**. All six groups are
  extracted from installed code and byte/hash/count pinned; refused cases are
  retained unchanged in the fixtures, not rewritten to pz expectations.
- Config raw **and decoded** byte budgets are 1 MiB, lexical depth 64. Decode
  capacity is checked `raw.len * 3` (at most 3 MiB), avoiding growth-dependent
  allocation-sweep behavior. Tool count is 1024, each name/id/api 4096 bytes,
  aggregate names plus delimiters 1 MiB. Non-UTF8 model/tool names are refused.
  These are pz safety boundaries; Node has larger limits. Zig JSON's unpaired
  surrogate-escape rejection remains outside the supported scalar-string domain;
  no unpaired-UTF16 parity claim is made.
- `Config` has no borrowed/owned allocations. `desired` returns an owned outer
  array whose names borrow `current` or static data; caller frees the outer
  array. OOM propagates and never publishes a cache entry.
- Withheld: filesystem config reader and real lifecycle reset wiring
  (`apply_patch_gate.zig:18,33`), X1/X3/X4 host/registry/choke points
  (`apply_patch_def.zig:1`), I2 engine flavor, AP-parse/AP-run, O2 sessions, P24,
  prompt rebuilds, tool wrapping/validation precedence, product captures. I9
  architecture acceptance is pending **real Windows execution**. No full suite,
  benchmark or direct Zig invocation was run.

No existing test expectations changed. New-test corrections during RED/GREEN:
AP-pred's estimated 48/60 split became 50/58 because two empty-ID cases return
before custom matching; oracle expected bytes did not change. The new invalid
UTF8 diagnostic snapshot changed `on` to `off` after installed-code regression
proof: byte replacement must retain the explicit mode.

## Reproduce (worktree root only)

```sh
.parity-notes/oracle/node tools/p22_oracle/source_path_test.mjs
.parity-notes/oracle/node tools/p22_oracle/ap_oracle.mjs --check
.parity-notes/oracle/node tools/p22_oracle/ap_oracle.mjs --check --negative-control
# The negative control must exit 1 and differ only in AP-pred.json.
# Refresh only intentionally, never from an owner's home:
.parity-notes/oracle/node tools/p22_oracle/ap_oracle.mjs --write

python3 .parity-notes/rs_mac.py "$PWD" p22-lead-gate src/core/ext/apply_patch_gate_test.zig "P22G "
python3 .parity-notes/rs_mac.py "$PWD" p22-lead-bounds src/core/ext/apply_patch_gate_extra_test.zig "P22G "
```

The oracle uses no width/padding operations. Path-bearing manifest keys are
normalized to logical worktree-relative slash paths before serialization. Source
hashes cover every native-loaded dependency, the seven transitive plugin TS
sources (jiti reads these itself), package metadata, probe, oracle and guard.

## Run ledger

Counts are **pass/fail/skip**. Zig native runs execute on ARM64 macOS, not Windows.
Their logs and machine-readable target/command/test-root-hash receipts are in
`.pz-runs/<label>.{log,json}` (uncommitted). The prescribed native runner does not
return an executable hash (`exe: null`); no outside-worktree cache lookup was
attempted. Node labels below identify captured invocations, not rs_mac log files.

| Label | P/F/S | Evidence / reason |
|---|---|---|
| p22-gate-red | 1/6/0 | Initial stub; included static definition key-order correction |
| p22-gate-red2 | 2/5/0 | Clean behavioral RED: config/predicate/desired/veto/T8 stubs |
| p22-bounds-red | 0 executed | Invalid setup: zcheck callback must return bool; not RED |
| p22-bounds-red2 | 1/5/0 | Clean behavioral RED: diagnostics/cache/blocks/limits/ownership |
| p22-gate-green | 6/1/0 | All compared bytes match; estimated refusal count was wrong |
| p22-gate-green2 | 7/0/0 | Original five-group replay GREEN |
| p22-bounds-green | 6/0/0 | Original boundary tests GREEN |
| p22-utf8-red | 0/1/0 | Installed `off` incorrectly became `auto` |
| p22-utf8-green | 1/0/0 | Six supplemental UTF8 cases in one replay test |
| p22-gate-final | 8/0/0 | Replay after UTF8 fix |
| p22-bounds-final | 5/1/0 | Expanded OOM sweep: NondeterministicMemoryUsage during dynamic decode-buffer growth |
| p22-alloc-green | 1/0/0 | Checked worst-case pre-sizing; decoder/cache OOM sweep GREEN |
| **p22-gate-final2** | **8/0/0** | Final replay GREEN, current sources |
| **p22-bounds-final2** | **6/0/0** | Final safety/property/OOM GREEN, current sources |
| p22-source-red | 3/6/0 | Six forbidden-path spellings accepted by test-first helper stub |
| p22-source-green | 9/0/0 | Final path-admission tests, no filesystem reads |
| p22-oracle-write (initial) | 7/0/0 files | 605 required vectors extracted |
| p22-oracle-red (initial/recheck) | 6/1/0 files | Intentional predicate byte flip; exits 1 |
| p22-oracle-green (initial/recheck) | 7/0/0 files | Exact installed extraction stable |
| p22-oracle-write (final) | 8/0/0 files | Added 6 UTF8 vectors; 611 total |
| **p22-oracle-red (final)** | **7/1/0 files** | Intentional predicate byte flip; exits 1 |
| **p22-oracle-green (final)** | **8/0/0 files** | Final exact extraction and manifest match |

All compile-only emits succeeded (0 tests executed, no pass/skip claim): early
`p22-{gate,bounds}-{arm64,x64}` artifacts are superseded by the four final emits
below. Only one compile ran at a time. No Windows-only tests were added or skipped.

## Windows handoff — execution still required

Exact roots and compile-time filters, **on both architectures**:

| Root | Filter | Expected executed tests |
|---|---|---:|
| `src/core/ext/apply_patch_gate_test.zig` | `P22G ` (trailing space) | 8 |
| `src/core/ext/apply_patch_gate_extra_test.zig` | `P22G ` (trailing space) | 6 |

Final native-macOS cross-compiles used these exact invocations:

```sh
python3 .parity-notes/rs_mac.py "$PWD" p22-gate-final-arm64 src/core/ext/apply_patch_gate_test.zig "P22G " --target aarch64-windows --emit
python3 .parity-notes/rs_mac.py "$PWD" p22-gate-final-x64 src/core/ext/apply_patch_gate_test.zig "P22G " --target x86_64-windows --emit
python3 .parity-notes/rs_mac.py "$PWD" p22-bounds-final-arm64 src/core/ext/apply_patch_gate_extra_test.zig "P22G " --target aarch64-windows --emit
python3 .parity-notes/rs_mac.py "$PWD" p22-bounds-final-x64 src/core/ext/apply_patch_gate_extra_test.zig "P22G " --target x86_64-windows --emit
```

Transfer `.pz-runs/<label>.exe` and matching receipts to the lead. Execute both
`*-arm64.exe` binaries natively on Windows ARM64 and both `*-x64.exe` binaries on
Windows x64/Prism. Filters are already compiled in; invoke the binaries without
arguments. Record architecture, selected names/counts, P/F/S, hashes and exit code.

| Final label | exe SHA256 |
|---|---|
| p22-gate-final-arm64 | `2d90b57589e4ec8f335e73e82bf3d2973aab7bc1ce06e3138161339677161cc5` |
| p22-gate-final-x64 | `0becba5da9b3d72264a2f6159a4aadb466a9a8aa7ef82c333404229e3c27fd04` |
| p22-bounds-final-arm64 | `c6ba20e19d5ca65b7f07a6fcc6532321e36d41af5f8318dd90495f5a0d7ee4bc` |
| p22-bounds-final-x64 | `d8d72e27eaac765fe2b25530501c18c4eceafe9a06a1a02bdeda71d528b0fbc1` |

## Source and reference SHA256

Hashes describe the final executable/test sources, not a product binary.
Generated fixture hashes/counts are independently pinned in the Zig test.

| File | SHA256 |
|---|---|
| src/core/ext/apply_patch_gate.zig | `fbd88f6b5adb1d627adac0a2635ad1ec9f5f5f4fbd6ff4252b4c1bf4f0aa1f92` |
| src/core/ext/apply_patch_def.zig | `aab3d3c2f3e0baf1747ea13163603c506fe173b1f3ad1e2501b58eaf30f808c4` |
| src/core/ext/apply_patch_gate_test.zig | `5fe56b571a62983616f42988095b8fe5f55ebccda991bf07ebc1df8c4dd89721` |
| src/core/ext/apply_patch_gate_extra_test.zig | `06544fc0b2d852ad6fdc10df3c6498d35bc491c85fa28a07de06b5a56e969d45` |
| src/tests.zig | `cf79dc4fdf4f6ce298d6241facfa77cf19c83618d8c3769bd560e5065f186382` |
| tools/p22_oracle/ap_oracle.mjs | `19f19f12322aa5c14b1833ef38ed331ae6ca27bd2cf99f62b963e063a2fc79c2` |
| tools/p22_oracle/probe.ts | `501f0a253ebea2c07a43659067f211b39ba7cbb7e15b03ec6a9d983d7e6ff9f5` |
| tools/p22_oracle/source_path.mjs | `44b99960025d4f5f1f37e2602bc67313aa02932bb738125b62aa76d67d8a65ea` |
| tools/p22_oracle/source_path_test.mjs | `a6e8ea87c3708f8ceb89b99861aea8c2790e5b477cbf919a542933703507a418` |
| p22_reference/manifest.json | `988bc1fd6bb72f31d999036bffd7d522ad9364e85efe7a39bc2c16ade381c205` |
| p22_reference/AP-cfg.json | `39dd384cb3d552d3c413905cb5ab2a40401ae18205572a777667c19f919679c7` |
| p22_reference/AP-pred.json | `d3e07fb64e0b3391935bc5bac76e5a5cf341828cade1d128c6875a6dd8f2256d` |
| p22_reference/AP-gate.json | `521bdd521afd232a0fcdb10c4f83d520b00d49c376192f7a78bf16766045fd3a` |
| p22_reference/AP-veto.json | `78dd7d8aefbd52b214439bb877435ffd8ee5b50b247ace45c06e90898fe76370` |
| p22_reference/AP-def.json | `05ccd9c54e323518740319414efd6b975521a879ac42c734a003e3df904a3b8d` |
| p22_reference/AP-utf8.json | `4cc122ddadcc76f551953de9fb653bf6d1a5f40b233ee1ac08cc99ca8b662683` |
| p22_reference/apply_patch_description.txt | `8f7b6d37c05486bee3dc67bdaf3d9222905d354e9f76ecf57fb614023da9fcdc` |

Lessons kept here to respect this lane's new-files-only scope: normalize source
paths before exclusion checks, distinguish malformed UTF8 replacement from JSON
parse failure, pre-size bounded decoder output for deterministic OOM sweeps, and
never promote a successful Windows emit to a behavioral result.
