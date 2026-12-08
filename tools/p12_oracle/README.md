# P12 S0–S1: offline references and pure helpers

This increment does **not** register or enable Reddit. Native pz, registry,
profile discovery, runtime, providers, HTTP and host policy are unchanged. The
only existing-source edit is the test-root import in `src/tests.zig`.

## Reproduce

From the worktree root, with the provisioned runtime and read-only snapshot:

```
.parity-notes/oracle/node tools/p12_oracle/generate.mjs
.parity-notes/oracle/node tools/p12_oracle/generate.mjs --check
python3 .parity-notes/rs_mac.py "$PWD" p12-final-green src/core/plugins/reddit_test.zig "P12 "
```

`--check` regenerates observations in memory and requires byte equality with
all published fixtures and the manifest. It never updates fixtures. Each run
uses fresh, ignored `.scratch-*` directories. Evaluation runs twice, under
`UTC/C` and `Pacific/Kiritimati/de_DE`, in Node's permission sandbox with **no
network, filesystem-write, or child-process permission**. The controller only
copies the listed sources and publishes owned fixture paths. No live requests,
real `.pi` profile reads, or environment-derived tool arguments are used.

The installed extension bytes execute unmodified with a registration capture,
synthetic fetch queues, actual `Request`/`Response` body decoding, installed Pi
argument validation, installed Unicode sanitation, and an injected clock.
Unexpected fetch URLs, headers, method, redirect mode, or signal identity fail
the run. Responses with redirects are synthetic responses, **not** redirect
transport tests. The tiny TUI adapter captures component construction, not real
terminal layout or PTY behavior. The pi-ai adapter exposes installed validation
and event-stream code; it refuses provider streaming.

## Frozen provenance

`manifest.json` pins every generated file and generator script, the installed
source hashes, Pi package metadata, TypeBox package and entrypoint hashes,
counts, and diagnostic-relaxation IDs. Fixtures contain only relative source
paths, not checkout/scratch paths or run timestamps.

- Node **25.9.0**, Pi **0.85.1**, TypeBox **1.3.7** (asserted, not substituted).
- Seed `0x12c0ffee`, epoch `1760000000000` ms, stepping clock `1500` ms.
- Reddit installed-source SHA-256:
  `f086f6c26e420550c5e0573842752c33f42e0af6d236180baaa3904fea965880`.
- **807 Reddit**, **1200 JSON**, **440 builtin helper** cases; **8 additional
  agent-loop probes**. Each file is below 4 MiB. Unmatched fetches: **0**.
- The HN source registration is captured as supplemental metadata only; no HN
  execution or traversal parity is claimed.

## Zig replay boundary

`src/core/plugins/reddit_test.zig` imports all new tests, including JSON, text,
request construction, pure rendering, and `oracle_test.zig`. Corpus SHA-256,
case totals, all group counts, 66 `exact:false` flags, and replay categories are
pinned. No cases are silently discarded:

| Corpus | Qualified here | Explicitly deferred/bounded |
| --- | --- | --- |
| Reddit 807 | 748 exact constructed URLs; 729 exact sanitized renderings/details/error flags/clock counts; 4 URI errors | 16 validation-only; 44 HTTP/body/abort-only; 14 malformed JSON diagnostic cases |
| JSON 1200 | 530 exact success/stringify values; 666 invalid classifications | Native `InvalidJson`, not V8 wording; 4 cases exceed the explicit 1024-container limit |
| Helpers 440 | Every output or URI/coercion error exactly replayed | None |

All **729** rendered Reddit cases compare exact text, including hostile shapes;
`exact:false` does not weaken those comparisons. JSON input is raw response
bytes (8 MiB inclusive). Node 25.9.0 `Response.json()` strips **two** leading
BOMs; the independent `JSON.parse(decodedText)` observations are retained in the
JSON corpus. Transformed text/output has no second raw-body cap. UTF-16 slicing
preserves lone surrogates internally; sanitation happens only at the text wire
boundary. All traversal is bounded/iterative; FormBuilder permits at most 1024
unique names (Reddit uses at most five).

Returned `Output.is_error` is the **plugin's returned flag**, not a host flag.
The raw installed-loop probes establish the T5 distinction: returned failures
become non-errors, whereas validation/pre-abort loop failures are errors. X1
must implement host normalization; this lane does not. T7 means offline skips
startup networking only: future Reddit enablement must remain available while
offline. No offline policy is added here.

## Lead execution gate

Run the aggregate root with filter `P12 ` on **Windows ARM64 and x64**:

```
python3 .parity-notes/rs_mac.py "$PWD" p12-final-arm64 src/core/plugins/reddit_test.zig "P12 " --target aarch64-windows --emit
python3 .parity-notes/rs_mac.py "$PWD" p12-final-x64 src/core/plugins/reddit_test.zig "P12 " --target x86_64-windows --emit
```

These commands emit executables on macOS; they are **not Windows execution**.
The lead must execute both emitted selections (46 tests, no platform skips).
See `REPORT.md` for actual receipts and known setup/harness failures. Host/X1,
HTTP/X2, registration/enablement/S4, V8 diagnostics/S7, HN execution, real-network
qualification, and product acceptance remain open.
