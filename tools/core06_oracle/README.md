# CORE-06 offline Node oracles — increment 0 recorded

## Status and inventory

Recorded with the provisioned **Node v25.9.0 / ICU 78.2 / V8 14.1.146.11-node.25**,
**Pi 0.85.1** (all three packages), **openai 6.40.0**. Runtime/package/source evidence
is in every `*.json.provenance.json` sidecar (for example,
`src/core/providers/core06_provider_reference.json.provenance.json:9-41`).

**255 cases total: 232 installed-Pi observations and 23 explicitly source-derived delay
formula vectors.** R=17, L=22 and F=194 complete increment 0; P-FIN/P-EOF=22 are the
requested early subset of increment 0b. This follows
`.parity-notes/sdd/core-06-brief.md:770-855,944-950`; it does not claim the other P or S groups.
No pz behavior or `.zig` file changed. No `.parity-notes/` writes or `dist/bundle/` reads.

All fixtures are under **`src/core/providers/`**, the requested fallback location
(the brief names consumers at `.parity-notes/sdd/core-06-brief.md:880-888` but no JSON paths).
Each has an adjacent `<filename>.provenance.json` with case counts and the fixture-byte SHA-256.

| Generator under `tools/core06_oracle/` | Fixture | Groups / counts |
|---|---|---|
| `turn_oracle.mjs` | `core06_turn_reference.json` | R-EXCL 7, R-KEEP 3, R-ORPHAN 2, R-EST 4, R-CONT 1; L-STOP 8, L-ERR 11, L-ABORT-TOOL 3 (**39**) |
| `provider_oracle.mjs` | `core06_provider_reference.json` | P-FIN 12, P-EOF 10 (**22**) |
| `vectors.mjs` | `core06_vectors_reference.json` | F-RETRY 100, F-OVERFLOW 71, F-DELAY 23 (**194**) |

Fixture SHA-256s (also independently audited against the exact bytes by `fixtures.test.mjs`):

```text
710fced89ea9b2b51c007b660488adae59fc0ed5dbc747d3e23ffd6718a23bea  src/core/providers/core06_turn_reference.json
a91c9743953070c099eb56e67f650416561d04d99d2900da09fc3f10dfdfa370  src/core/providers/core06_provider_reference.json
c0dcaedd249e99f6fcffe1b860b2583492ba0c7656f8181cb97971db73deec22  src/core/providers/core06_vectors_reference.json
```

## Rerun

From the worktree root, **only** the provisioned runtime and installed dependencies are used:

```sh
.parity-notes/oracle/node --test tools/core06_oracle/harness.test.mjs tools/core06_oracle/fixtures.test.mjs
.parity-notes/oracle/node tools/core06_oracle/turn_oracle.mjs --check
.parity-notes/oracle/node tools/core06_oracle/provider_oracle.mjs --check
.parity-notes/oracle/node tools/core06_oracle/vectors.mjs --check
```

These commands passed: **16 tests**, and all three independent regenerations compared both
fixture and provenance **byte-for-byte** without updates. The tests audit inventory, recorder
mechanics, source hashes and recorded sentinel outcomes; `--check` is the live installed-Pi
comparison, not merely a JSON hash test (`common.mjs:123-150`). To deliberately re-record,
omit `--check` from the three generator commands. Optional `--out-dir tools/core06_oracle/recording`
keeps trial output inside the worktree. There is no npm install, npx, network, system Node,
`PI_NODE_MODULES` override, snapshot-code import or alternative-install fallback.

The only Pi import root is `.parity-notes/oracle/node_modules`. Its coding-agent package
contains the nested pi-ai/pi-agent-core installation (`common.mjs:15-17,45-53`). `init()`
asserts the exact runtime and package versions, computes 14 source-file SHA-256s and checks
available read-only evidence copies; the fixture audit additionally checks **all 14** hashes
against those copies (`common.mjs:23-27,55-118`, `fixtures.test.mjs:19-47`).

The sidecars preserve these **owner-supplied dist manifest hashes**, not hashes re-derived
using an invented manifest serialization (no bundle/tree traversal):

- pi-coding-agent/dist: `c1bd9d8de38500c6ac8c19049041cc3dd19feb76e1bb03261bc7c363066ca154`
- pi-ai/dist: `e4f220591b83a9482dd49e3ec80eea0c440c16313fed770a7b9b6b7eb9575217`
- pi-agent-core/dist: `554bc8894285b1679104acd6799d1c8f640aa34edda487afcb972e3727af5af1`

## Determinism and harness review

`init()` runs before Pi imports: fresh synthetic HOME/USERPROFILE/APPDATA/TEMP/TMP/TMPDIR/
PI_CODING_AGENT_DIR under ignored `.scratch-*/`, no real profile/auth file, explicit fake API
keys, credential environment variables cleared, UTC, `Date.now() = 0`, and `node:test` mocked
**setTimeout only** (`common.mjs:55-97`). There is no real backoff wait or load generator.
All HTTP responses are bounded scripted WHATWG `Response`s. Global fetch and net/tls/http/
https/dgram client entry points throw; only the explicitly passed fake fetch can return a
response (`common.mjs:72-81`, `provider_oracle.mjs:46-62`, `turn_oracle.mjs:58-79`).

The midstream abort holds the body open until Agent consumes its text delta, then closes it
on abort; no wall-clock sleep or read-ahead race (`turn_oracle.mjs:62-75,83-85`). JSON object
keys are sorted; timestamps/responseIds are zeroed; event/message/block arrays, error/text/
thinking bytes and serialized argument **strings** retain Pi's contents and order
(`common.mjs:33-44`). Request-body hashes use compact sorted-key JSON, not raw HTTP bytes.

Review of predecessor commit `669bcc9` found and repaired harness issues, **not Pi/brief
behavior discrepancies**:

- The installed dependencies are nested under coding-agent, not three top-level packages;
  resolution is now fixed to the permitted import root (`common.mjs:45-48`). SDK metadata is
  read directly from this install, with version asserted (`common.mjs:100-104`).
- Agent contexts contain tool `execute` functions. `structuredClone(context)` threw before
  fake fetch, so both replay/loop recorders now snapshot tool descriptors without executors,
  leaving Pi's real context untouched (`turn_oracle.mjs:18-22,56,160`). A regression test checks
  cloning and identical JSON serialization (`harness.test.mjs:65-74`).
- Loop driver exceptions now fail the recording rather than becoming reference data
  (`turn_oracle.mjs:179-181`). Script/fetch counts are bounded and asserted; P requires exactly
  one fetch and a terminal event, R requires every non-preaborted fetch (`provider_oracle.mjs:47-62`,
  `turn_oracle.mjs:54-55,93-101`).

## Observed behavior versus the brief

**No contradictory Pi behavior found within the recorded surfaces.** These are the observed
results and the exact source anchors (all Pi paths below are relative to `.parity-notes/pi/`):

| Recorded cases | Observation | Pi source / brief prediction |
|---|---|---|
| R-EXCL 7 | Failed/aborted partial text, thinking and calls remain in Agent state but are absent from later wire bodies; neighboring users remain separate. Failed calls never execute. | `pi-ai/dist/api/transform-messages.js:152-177`; `pi-agent-core/dist/agent-loop.js:124-128`; brief `:266-285` |
| R-KEEP 3; L-STOP 8 | `length` and its exact fixed failure tool results remain; none of its tools execute. `stop` with a call still executes. | `pi-agent-core/dist/agent-loop.js:130-145,261-280`; brief `:125-142` |
| R-ORPHAN 2 | Kept unanswered calls get `No result provided`, even before a skipped empty assistant. | `pi-ai/dist/api/transform-messages.js:130-161,174-184`; brief `:239-250,270-278` |
| R-EST 4 | Failed partial text still affects pre-filter estimation: 5701 tokens / request cap 203 versus control 1201 / 4096. Failed usage=9900 is ignored; prior successful usage=1200 anchors all four. | `pi-ai/dist/utils/estimate.js:47-81`; `pi-ai/dist/api/simple-options.js:4-17`; brief `:279-283` |
| R-CONT 1 | `Agent.continue()` rejects a trailing assistant with `Cannot continue from message role: assistant`. | `pi-agent-core/dist/agent.js:238-253`; brief `:817-818` |
| L-ERR 11; L-ABORT-TOOL 3 | Error/abort calls do not run. Agent normalizes thrown failures to a single empty-text block. Sequential abort leaves the second call unanswered; parallel prepared second call gets `Operation aborted`; next scripted stream sees an aborted signal. | `pi-agent-core/dist/agent-loop.js:124-128,321-323,353-377`; `pi-agent-core/dist/agent.js:349-364`; brief `:239-259` |
| P-FIN 12 | stop/end -> stop; length -> length; tool_calls/function_call -> toolUse; content_filter/network_error/eos -> error with `Provider finish_reason: <reason>`. Network error is retryable; filter/eos are not. Later finish overwrites earlier; finish-chunk text and trailing usage are retained. | `pi-ai/dist/api/openai-completions.js:378-409,1208-1230`; `pi-ai/dist/utils/retry.js:41,167-174`; brief `:114-124,164-169` |
| P-EOF 10 (+ P-FIN empty reason) | Missing/null/empty reason, DONE alone, empty/non-SSE body -> error `Stream ended without finish_reason`, retryable. With supportsFinishReason=false: call -> toolUse, otherwise stop. | `pi-ai/dist/api/openai-completions.js:485-528`; brief `:144-163` |
| F-RETRY 100 | 41 pattern matches, 41 near-misses, 8 quota/billing exclusions overriding transient text, 10 edges; **45 true / 55 false**. | `pi-ai/dist/utils/retry.js:1-77,167-174`; brief `:843-848` |
| F-OVERFLOW 71 | **30 overflow true / 41 false**, one recoverable-length true. Equality is not silent overflow; 99% plus output=0 is length overflow; rate-limit exclusions win. | `pi-ai/dist/utils/overflow.js:35-75,130-170`; brief `:849-851` |

These observations are audited in `fixtures.test.mjs:49-145`. F-RETRY-094/095/096 pin legacy
JavaScript regex behavior: dot cannot cross newline, one optional dot cannot consume an
astral character's two UTF-16 units, and `/i` without `/u` does not fold Kelvin sign/long s
into ASCII. F-RETRY-098 is true for `500` inside a JSON body despite a 400 status. These are
clarifications of the brief's named edge vectors, not new policy or contradictions.

**Important surface distinction:** R-ORPHAN-01's pre-aborted request goes directly through
pi-ai, yielding `aborted` / `Request aborted` and **no fetch**. This is **not** a recording of
coding-agent `ModelRuntime` row 16b's predicted `error` / abort-reason text (brief `:220-231`).
The L follow-on abort response and lazyStream-shaped empty error are scripted inputs, not
measurements of ModelRuntime/lazyStream (`turn_oracle.mjs:123,208-213`). No inferred headless
or TUI behavior is substituted for those unrecorded surfaces.

## Not recorded / deliberately deferred

- Remaining **P=54**: P-TOOL 8, P-ERR 10, P-HTTP 15, P-NET 7, P-ABT 6, P-RETRY 8. These belong
  to increment 0b, outside the requested P-FIN/P-EOF subset (brief `:783-792,947`). R includes
  real midstream abort/exclusion but is not full HTTP/transport/provider-backoff coverage.
- **S=33 AgentSession** retry counts/events, actual timers/sleeps, persistence/session entries,
  compaction, willRetry, retry cancellation, ModelRuntime row 16b are increment 0c (brief
  `:820-839,948`). R records Agent **in-memory state**, not coding-agent session-file writes.
- **F-DELAY=23** is recorded as **formula arithmetic**, exactly as brief `:852-853` requests:
  agent `baseDelayMs * 2 ** (attempt - 1)` (`pi-coding-agent/dist/core/agent-session.js:2297`),
  provider ceiling and algebraic jitter bounds (`pi-ai/dist/utils/provider-retry.js:42-43`).
  No random draw, actual provider retry or AgentSession retry is observed. The mock-timer
  harness test is not evidence that Pi's AgentSession sleep/AbortSignal integration works.
- **F-JSON** remains increment 2b; other dialect decoders are increment 7 (brief `:854-855,956`).
- TUI rendering/abort-message overwrite, print exit codes and real-socket/undici error texts
  are not observable in these scripted harnesses; no network was used to fill those gaps
  (brief `:859-864`). No Zig replay tests/builds were run: this lane records their inputs only.

## Continuation index

- [Increments 0b / 0c: complete P and AgentSession S oracles](bc/README.md) —
  `bc/run.mjs [--b|--c] [--check]`; new `core06b_*` / `core06c_*` fixtures.
  Completes the remaining 54 P and 33 S cases deferred above, plus 16 boundary/
  real-Agent disposition controls. Includes consecutive and renamed-copy byte checks;
  increment-0 generators and fixtures remain unchanged.
