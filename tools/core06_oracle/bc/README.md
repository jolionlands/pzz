# CORE-06 increments 0b / 0c — installed-Pi continuations

**Done:** full P=76 and S=33 from `core-06-brief.md` §5.1/5.2, plus 16
boundary/disposition controls. **125 recorded cases**, including 22 P cases
already recorded by increment 0 (thus **103 new distinct cases**, not 125).
No Zig, pz behavior, increment-0 generator, or increment-0 fixture changed.

## Run (worktree root)

```sh
.parity-notes/oracle/node --test tools/core06_oracle/bc/oracles.test.mjs tools/core06_oracle/bc/fixtures.test.mjs
.parity-notes/oracle/node tools/core06_oracle/bc/run.mjs --check
.parity-notes/oracle/node tools/core06_oracle/bc/run.mjs --check
.parity-notes/oracle/node tools/core06_oracle/bc/relocate.mjs
```

`run.mjs` records both fixtures when `--check` is omitted. `--b` / `--c`
select one fixture; no alternative runtime, dependency root, network or model
is supported. `--check` regenerates through installed Pi and compares **both
fixture and provenance bytes**, without rewriting either. A negative test
proves regenerated drift is rejected and leaves the reference hash unchanged.

`relocate.mjs` copies the **whole oracle directory**, excluding ignored scratch
and trial recordings, into
`bc/.scratch-relocation-*/renamed-core06-oracle-with-a-longer-name/`, then
runs that copy's `bc/run.mjs --check` twice. It changes both the directory name
and nesting depth, not merely cwd. Scratch directories are worktree-local,
ignored, and never committed. The import root remains only
`.parity-notes/oracle/node_modules`; `.parity-notes/pi` supplies read-only hash
evidence, never imported oracle implementation code.

## Cases and fixture format

| Fixture | Groups | Count |
|---|---|---:|
| `src/core/providers/core06b_provider_reference.json` | P-FIN 12, P-EOF 10 (unchanged prefix); P-TOOL 8, P-ERR 10, P-HTTP 15, P-NET 7, P-ABT 6, P-RETRY 8 | 76 |
| same | P-HTTP-EDGE: string/empty error, JSON array/number, object message, 4000-UTF16 truncation cutting an astral pair, raw-metadata deduplication, whitespace text | 8 |
| same | B-LOOP: stop/call positive control; length/repaired call; length/two complete calls; length/text/complete call; EOF/repaired call; EOF/two calls; supportsFinishReason=false positive control; error after tool finish | 8 |
| `src/core/providers/core06c_session_reference.json` | S-BASIC 9, S-CLASS 12, S-STATE 8, S-PERSIST 4 | 33 |

Fixtures use `core06bc-oracle-fixture-v1`. Every case retains its scripted
transport input; `input.scripts[].wireBody` is the **exact UTF-8 SSE/HTTP text**
passed to Response, not SSE regenerated from sorted fixture keys. Gated/error
bodies additionally retain the script action and triggering Pi event. Object
keys are sorted in JSON; wire strings, text, array/event order, and argument
strings are not sorted or whitespace-normalized.

P outputs contain the final real provider message, event type sequence, fetch
count, normalized request-body hashes, classification and **observed** provider
sleep values. B-LOOP outputs contain real Agent event snapshots, tool execution
records, messages after each action, and full normalized request bodies/hashes.
S outputs contain the same session events (including retry vocabulary,
`agent_end.willRetry`, compaction), actual requested agent/provider sleeps,
request bodies/hashes, stream contexts/signals, SessionManager entries,
action-boundary state and final Agent messages.

Pinned fixture-byte SHA-256 (also hard-pinned by `fixtures.test.mjs`):

```text
c67f649ecc6ae3808fe010466af70333b1f8511236a68fed819c1eb18aa77d6c  core06b_provider_reference.json
359faa2ae8f4091857444f745c1002b403ecf657198609bb647684a102766258  core06c_session_reference.json
```

Each adjacent `.provenance.json` pins Node **25.9.0**, ICU **78.2**, V8
**14.1.146.11-node.25**, all three Pi packages **0.85.1**, OpenAI SDK **6.40.0**,
27 source-file hashes and the owner-supplied dist manifest hashes. All 24 Pi
file hashes are checked against the read-only evidence copies; three SDK
source hashes are from the installed SDK. There is no bundle traversal.

## Real paths, determinism and safety

- P calls installed `pi-ai/api/openai-completions.stream`; B-LOOP calls real
  `Agent` with installed `streamSimple`, so the real agent loop and
  `transformMessages` decide execution and later requests. The 22 inherited
  cases are re-observed, not copied from their old fixture; all old messages,
  event types, classifications and request hashes are independently compared.
- S uses real `createAgentSession`, `ModelRuntime`, `Agent`,
  `SettingsManager.inMemory`, `SessionManager.inMemory` and
  `createExtensionRuntime`. Only an empty resource loader, fake API key,
  recording read/write tools, scripted global fetch and clock are injected.
  The runtime stream wrapper is a passthrough observer, including the
  **pre-aborted ModelRuntime/lazyStream** path. No retry, persistence,
  compaction or transform method is stubbed.
- No real profile/auth/settings/resources are loaded: synthetic HOME,
  USERPROFILE, APPDATA, LOCALAPPDATA and Pi directory; credentials/cloud-path
  environment cleared; PI_OFFLINE set; `modelsPath:null`; explicit in-memory
  auth. All socket client entry points are denied. Each fetch validates its
  exact destination. Script overruns are also asserted **outside** Pi's
  provider catches, so a swallowed harness error cannot become reference data.
- Normalize path prefixes **before hashing or serialization**. No harness
  width, padding or terminal-layout computation uses physical paths (H0).
  Scratch and worktree prefixes become `<oracle>` / `<worktree>`.
  Timestamps/responseIds are zeroed; random session-entry IDs are mapped in
  order, preserving parent and compaction-boundary links, not tool-call IDs.
- `Date.now()` **and** zero-argument `new Date()` use one causal clock (starts
  at zero, advances 1ms per model stream and by driven backoffs). This avoids
  real session-entry times changing compaction-boundary decisions. Only
  **setTimeout** is enabled in `node:test` mock timers. Sleeps are observed at
  their real Pi call sites; SDK header deadlines are separated and never
  deliberately fired. Each action has at most 128 event-loop handoffs; no
  wall-clock backoff, socket server, load generator or model is involved.
- Provider jitter is actually observed with fixed `Math.random()=0.5`:
  437.5/875/1750 ms. Agent defaults are actually observed as 2000/4000/8000 ms.
  Abort-backoff cases cancel only **after sleep installation**, not prematurely
  in `auto_retry_start`. Gated streams advance on consumed Pi deltas, never
  on timing guesses or WHATWG read-ahead.

## Findings and Zig consumers

- **Increment 2 / CE4, CE11:** consume P-FIN/P-EOF/P-TOOL/P-ERR raw bodies,
  terminal messages and event order; B-LOOP-02..06/08 prove no tool side effects
  on length/error/stopless responses, including **valid complete arguments**.
  Length generates the exact `Tool call "<name>" was not executed: ...` error
  with `details:{}` for each call, keeps the repaired call in the next request,
  then continues. Stopless/error calls are excluded with no results.
- **Increment 2b:** P-TOOL supplies eight end-to-end argument-parser/assembly
  regression cases (truncation, control char, bad escape, empty args, missing
  ID, interleaved index and ID-only deltas). This is **not** the deferred
  ~60-vector F-JSON corpus; that remains increment 2b's generator work.
- **Increment 3 / CE5:** consume P-HTTP/P-NET/P-ABT and HTTP-EDGE exact messages,
  HTTP/error strings, UTF16 truncation and raw-metadata append behavior.
  `error` as a string in SSE becomes a **quoted JSON string**; malformed SSE
  here gives `Unexpected end of JSON input`; a null body gives
  `Attempted to iterate over a response with no body`.
- **Increment 4 / CE6, CE9, CE12:** S pins all counts/events/delays and
  persistence-versus-Agent-state changes. Provider retries remain a separate
  layer (P-RETRY and S-STATE-05); these observations do **not** decide D8.
- **S-STATE-08 decides row 16b (sequential tools):** the already-aborted follow-on runtime stream
  makes **no fetch**, yields `error`, `content:[]`,
  `This operation was aborted`, is not retried and stays in session entries.
  Next prompt keeps the successful tool-call assistant and first result,
  synthesizes `No result provided` for the second call and drops that error.
  S-STATE-07 confirms aborted-during-retry emits `auto_retry_end.success:true`.
- **S-CLASS-10** performs real overflow compaction with a scripted summary
  request and a real continuation, persists the compaction entry and original
  error, and emits `compaction_end.willRetry:true` without ordinary retry sleep.

Not covered: real undici/socket failure texts (**P-NET is explicitly stubbed**),
TUI overwrite/rendering, print exit codes, durable filesystem session writes,
other dialects, arbitrary malformed-JSON/V8 classes, F-JSON, or any Zig behavior.
No Windows-only tests or platform skips were added. **Windows Zig roots/filters
for this lane: none**; future CE4/5/6/9/11/12 replay tests are owned by their
implementation increments, not asserted to exist here.

## Verification ledger (pass / fail / skip)

| Label | Result | Meaning |
|---|---|---|
| `c06-0bc-inventory-red` | 0 / 2 / 0 | Assertions fail on empty preimplementation 0b/0c definitions |
| `c06-0bc-inventory-green` | 2 / 0 / 0 | Exact planned inventories implemented |
| `c06-0bc-provider-record` | 92 / 0 / 0 | First successful provider/loop recording |
| `c06-0bc-session-record` | 0 executed; harness failure | Missing ExtensionRuntime in synthetic loader; invalid evidence, fixed by real `createExtensionRuntime()` |
| `c06-0bc-session-record2` | 33 / 0 / 0 | First successful session recording |
| `c06-0bc-record-final` | 125 / 0 / 0 | Causal clock, transport bytes and outside-catch guards included |
| `c06-0bc-audit-green` (initial) | 15 / 3 / 0 | Audit mistakes only: raw SSE keys are unsorted, installed logger is silent, null-body text includes “a response”; no Pi-output expectations changed |
| `c06-0bc-audit-green2` | 19 / 0 / 0 | Corrected audits plus negative check-mode test |
| `c06-0bc-regression-green` | 35 / 0 / 0 | All 16 unchanged increment-0 and 19 new tests together |
| `c06-0bc-final-green` | 35 / 0 / 0 | Same scoped regression, with both fixture and provenance drift negative controls |
| `c06-0bc-clock-red` | 19 / 1 / 0 | New harness control exposes swallowed `Promise.reject(undefined)` |
| `c06-0bc-clock-green` | 36 / 0 / 0 | Propagate rejection by an explicit flag; 16 unchanged plus 20 new tests |
| `c06-0bc-check-1`, `c06-0bc-check-2` | **125 / 0 / 0 each** | Consecutive live fixture **and sidecar** byte checks |
| `c06-0bc-relocated-check-1`, `c06-0bc-relocated-check-2` | **125 / 0 / 0 each** | Same checks from renamed, differently nested complete oracle copy |
| `c06-0bc-final-check-1`, `c06-0bc-final-check-2` | **125 / 0 / 0 each** | Consecutive checks after the bounded-driver rejection fix |
| `c06-0bc-final-relocated-check-1`, `c06-0bc-final-relocated-check-2` | **125 / 0 / 0 each** | Renamed/nested copy checks after the rejection fix |
| `c06-0bc-wire-red` | 20 / 1 / 0 | Fresh review exposed nine gated `wireBody` strings claiming a nonexistent DONE marker; the regression reads actual Response bytes |
| `c06-0bc-wire-record`, `c06-0bc-wire-output-stability` | **125 / 0 / 0 each** | Re-record correct gated inputs; independently prove every case's non-input fields are unchanged |
| `c06-0bc-wire-green` | **37 / 0 / 0** | 16 unchanged increment-0 plus 21 new tests, including actual emitted-byte fidelity |
| `c06-0bc-wire-check-1`, `c06-0bc-wire-check-2` | **125 / 0 / 0 each** | Final consecutive fixture and sidecar byte checks using the hashes above |
| `c06-0bc-wire-relocated-check-1`, `c06-0bc-wire-relocated-check-2` | **125 / 0 / 0 each** | Final renamed/deeper-copy checks with corrected raw-byte recording |

Fresh review caught and fixed the recorder defect above before commit. One
shared payload builder now supplies both Response and `wireBody`; a regression
reads each real gated Response's emitted byte chunk rather than deriving an
expectation from the recorder. Historical checks before `wire-record` used the
superseded raw-input hashes; the final four checks use the pinned hashes above.
All 125 Pi outcomes/events/states were unchanged by this recording correction.
A fresh read-only verifier closed its wire-byte blocker and independently reran
37/0/0 tests, two 125/0/0 live checks and two 125/0/0 renamed-copy checks. Its
optional historical-output reconstruction was runner-blocked; that claim rests
on the separate `wire-output-stability` run, not the verifier's current checks.

Existing increment-0 test expectations changed: **none**. The only preexisting
file change is an appended link in the parent README index. Lane lessons are
kept here rather than editing unrelated `LESSONS.md`: model `new Date()` as
well as Date.now, cancel after real sleep registration, and retain raw transport
strings separately from sorted JSON objects.
