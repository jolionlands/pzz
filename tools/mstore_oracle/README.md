# Offline Mstore plugin oracle

This package captures the unmodified Pi `memory` and `sleep_time` extensions and
the installed Pi 0.85.1 host loop. It contains 730 observations in 13 groups,
reference JSON, SHA-256 sidecars, an index, and source provenance. It supplies
evidence for the native pz port; it does not implement or qualify that port.

From the repository root, with the established offline dependency tree present:

```sh
.parity-notes/oracle/node tools/mstore_oracle/run.mjs
.parity-notes/oracle/node tools/mstore_oracle/run.mjs --check
.parity-notes/oracle/node tools/mstore_oracle/verify.mjs
.parity-notes/oracle/node tools/mstore_oracle/controls.mjs
```

Focused fidelity regressions (run serially with no other oracle invocation):

```sh
.parity-notes/oracle/node --test tools/mstore_oracle/fidelity.test.mjs
.parity-notes/oracle/node tools/mstore_oracle/run.mjs --groups M6,S5 --out tools/mstore_oracle/.fidelity-output
```

The focused tests cover own `__proto__` data versus prototype mutation, actual
S5 unset/absolute `MSTORE_BIN` environments and spawn commands, and observed PID
suffix normalization (including absent/wrong on-disk PID-file controls). The
case normalizer is shared with the generator, not duplicated in the tests.
After helper changes, regenerate references only with the pinned generator's
actual plugin observations, then run `--check` and `verify.mjs` as above; never
hand-edit expected values or digest sidecars. The subset output is diagnostic,
not a replacement for the full 730-case reference set.

The runtime is Node v25.9.0, installed Pi 0.85.1, and Pi's TypeBox 1.3.7.
Dependencies are resolved from `.parity-notes/oracle/node_modules`; that recovered
directory is intentionally not shipped. No install or network request occurs.
The `@mariozechner/*` imports map to the established `@earendil-works/*` tree;
`provenance.json` records the mappings, runtime hashes, and harness hashes.
Node type stripping loads these exact source pins:

| Source | SHA-256 | Bytes / lines |
|---|---|---|
| `src/memory.ts` | `6423ab48185d99415f2cae7cc4363439071fe3b626a56ba9d4dd137322ddfa11` | 21756 / 575 |
| `src/sleep_time.ts` | `b934b3d7381215362723ce87dd102ca2cfc038e2bf0961c726b9a52a0e3cb901` | 5926 / 176 |

`run.mjs` generates references; `--check` compares every generated document and
sidecar byte without overwriting references. `--out DIR` selects a separate
destination; `--groups M1,H` generates a subset there. A subset is not comparable
to the full reference directory. Unknown groups, source/runtime pin mismatches,
duplicate case IDs, and counts below plan fail. Counts above plan remain visible
in the index; [COVERAGE.md](COVERAGE.md) maps behaviors and limits explicitly.

`verify.mjs` validates artifact integrity and selected behavioral invariants
without launching a child. `controls.mjs` runs two negative controls: a changed
reference must fail `--check`, and a changed plugin must fail the pin gate. It
restores the exact source bytes in `finally`, confirms their hash, and cleans its
verified scratch directory. Run this package serially: the sandbox has a fixed
path and concurrent invocations are unsupported.

The real process boundary uses the Node fixture in `lib/fixture.mjs`, copied to
an executable with the pinned Node shebang. It replays bytes and records argv,
cwd, stdin, and PIDs. This is a POSIX/macOS fixture, not the future ARM64/x64 Zig
fixture described in the brief. Every plugin spawn delegates to real Node
`child_process`; the wrapper constrains executable paths to the sandbox and
records spawn options and listener/unref order. The harness clears inherited
environment variables, supplies synthetic HOME and fixture-only PATH, reaps
fixture children, and removes `.sandbox` even on comparison failure. Relative
HOME tests run with cwd inside `.sandbox/work`. Local `/bin/sleep` helpers are
tracked and stopped. No live profile, Mstore store, daemon, model, service, real
credential, or network endpoint is used. The remote-config token is a literal
dummy; the fake Python executable ignores its synthetic loopback URL.

Only checkout/sandbox/Node paths and registered OS-assigned PIDs are normalized.
Large memory outputs retain exact length/digest/head/tail instead of megabytes
of text. Fixed PID probes and liveness results are host observations. The
checked-in references were generated on macOS ARM64; Windows resolution,
permissions, Win32 path joining, error wording, and detached-process survival
require separate platform qualification. A byte mismatch on another platform
must be investigated, not regenerated silently.

The owner T15 rulings remain requirements for the future native implementation:
spawn `mstore` or `python mstore_remote.py` exactly as Pi does (D1); keep the sole
deliberate model-input divergence, `dir != null`, behind one constant (D3); and
exclude metadata-only `extensions/mstore/mcp.json` from prepared MCP exposure
(D22). These source captures preserve Pi behavior and do not apply that native
divergence. Remaining groups are M3, M5, M7, M8, M9, M10, and optional P. S7's
actual resource-loader reload/session-replacement checks and native product/UI
qualification also remain open. No P05/P13 completion claim follows from counts.
