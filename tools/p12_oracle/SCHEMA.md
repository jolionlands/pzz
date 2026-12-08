# P12 offline oracle schema (v1)

All published JSON is minified UTF-8 with one final newline. Each envelope is
`{version:1,provenance:{...},counts:{total,groups},cases:[...]}`. Provenance records
runtime/package/source hashes, seed and clock constants, never checkout paths
or run timestamps. `manifest.json` hashes the exact fixture and script bytes.

## `src/core/jsjson_reference.json` — 1200 cases

Each case has `{id,group,input,wireHex?,ok,stringify?|error?,jsonParse?}`.

- The primary oracle is **`new Response(bytes).json()`**, not `JSON.parse(input)`.
- `input` is `new TextDecoder().decode(bytes)`, a JSON source string. `wireHex`
  carries the original bytes exactly when UTF-8 re-encoding `input` would change
  them (BOM or malformed UTF-8). Replay uses `wireHex` when present.
- On success, `stringify` is native `JSON.stringify(value)`; on parse failure,
  `error` is the native diagnostic. Stringify failures are not parse failures.
- `jsonParse:{ok,stringify?|error?}` is a separate decoded-text observation on
  byte-probe rows. It does not replace the primary response-byte result. On the
  pinned Node, Response.json removes two leading BOMs; TextDecoder removes one.
- The `semantics` header documents these rules. Zig pins all 11 groups and
  reports 530 exact successes, 666 native-error classifications, and 4 explicit
  1024-container depth-limit outcomes. Native V8 diagnostic wording is deferred.

## `src/core/plugins/common/js_helpers_reference.json` — 440 cases

Each case has `{id,group,op,input,output}` or `{id,group,op,input,error:{name,message}}`.
`input` is JSON source for an argument array; `output` is JSON source for the
result. This preserves lone surrogate escapes without putting WTF-8 into a JSON
file. Five operations are generated from engine builtins:

| op / group | count | input arguments | output value |
| --- | ---: | --- | --- |
| encodeURIComponent | 150 | `[value]` | encoded string |
| urlSearchParams | 150 | `[[[name,value],...]]` | ordered `.set` serialization |
| normalizeRedditUrl | 60 | `[subreddit]` | normalized encoded-path URL |
| collapseWhitespace | 40 | `[text]` | `.replace(/\s+/g,' ').trim()` |
| utf16Slice | 40 | `[text,start,end]` | `{length:text.length,text:text.slice(start,end)}` |

Coercion is exercised by URI/form arguments, not standalone String/Number ops.
No undefined/function/Symbol inputs. Every output or thrown URI/coercion error
is replayed exactly in Zig; no cases are discarded.

## `src/core/tools/plugins/reddit_reference.json` — 807 cases

The envelope also has `surface:{name,label,description,parameters,keys}` where
`parameters` is serialized public schema JSON and `keys` is the installed
registration's ordered own-key list. No Zig registry is added by this lane.

Each case records:

- `id`, `group`, `params`, `direct`, `exact`, `validation:{ok,value?|error?}`;
- `responses:[{status?,headers?,text?|bytes?|reject?|bodyError?,abortHonor?}]`,
  `expectedUrl`, `signal` (`none`, `live`, `aborted`);
- `clock:{epoch_ms,step_ms}`, `clockCalls`, and ordered `requests`;
- optional `result`, `thrown:{name,message}`, `sanitized`, `isError`, `errorPrefix`;
- `renderCall`, `renderResult:{collapsed,expanded}`, optional `renderProbe`.

A request records input spelling and normalized href, ordered headers, method,
redirect mode, signal presence/state, response rule/index, and `bodyReads`.
Actual Request/Response objects are used, but the router never makes a network
request or follows a redirect. JSON response setup is frozen as raw `text`.

`validation` always comes from installed Pi. `direct:true` intentionally executes
pre-validation args too; other validation failures do not call the extension.
If params, validation, results or construction snapshots contain lone surrogates,
`<field>_json` holds JSON source instead of `<field>`. `sanitized` uses the actual
installed sanitizer. `isError` is the raw **returned plugin flag**, not the host
flag. 66 `exact:false` IDs are pinned in the manifest; all 729 renderable cases
still compare exact text/details/flags/clock counts in this pure Zig lane.
Transport, malformed-body diagnostics and validation-only rows are counted
explicitly rather than claimed as native implementation coverage.

## `tools/p12_oracle/loop_probes.json` — 8 probes

Raw events/messages from installed `runAgentLoop` with an injected two-message
stream; each row has execution/stream counts, requests, `isErrorLoop`, and
`isErrorDirect` when executed. Includes HN registration metadata only. T5:
returned plugin failures are stored as non-errors; validation/pre-abort
loop-synthesized failures are stored as errors. X1 owns host normalization.
No provider payload, real renderer/PTY, HN execution, or HTTP parity is claimed.
