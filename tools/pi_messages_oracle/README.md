# pi-messages oracle (P-29)

Captures the request Pi 1.4.0's `pi-messages` writer builds, so
`src/core/providers/p29_pi_messages_reference.json` is Pi's own bytes and not a
hand-written expectation.

```sh
PI_REF_ROOT=/path/to/repo node tools/pi_messages_oracle/oracle.mjs \
  > src/core/providers/p29_pi_messages_reference.json
sha256sum src/core/providers/p29_pi_messages_reference.json   # update the provenance sibling
```

`PI_REF_ROOT` is the checkout that holds `.pi-ref/1.4.0`; it defaults to the
repository this script lives in. The script imports
`.pi-ref/1.4.0/pi-ai/dist/api/pi-messages.js` **unchanged** and calls
`stream(model, context, options)` once per case with `fetch` overridden, so the
url, the header record and the body are exactly what the shipped module handed
to `fetch`.

Only one import is stubbed, through a module-resolution hook: `partial-json`,
which `utils/json-parse.js` uses for the streaming argument repair that never
runs while the payload is built or sent.

## What the cases are

| case | what it pins |
|---|---|
| `full` | the whole payload: sectioned system message with tools, user text + image, assistant thinking/text/toolCall with usage, toolResult with details, all six options |
| `declare-tools` | the tool-only head `declareToolChanges` inserts (tools after `timestamp`) |
| `env-cache-retention` | `resolveCacheRetention`'s `PI_CACHE_RETENTION=long` opt-in |
| `identity-short` | `getIdentityHeaders` with `userAgent: "short"`, plus a caller header overriding `User-Agent` case-insensitively (`providerHeadersToRecord`) |
| `identity-attribution` | `getAttributionHeaders` on an OpenRouter target, and `?debug=1` |
| `failed-turn` | `createErrorEvent`'s assistant message (stop reason `error`, `errorMessage`) staying in the transcript |

## What is pinned to Pi's construction order

`JSON.stringify` keeps insertion order, so the fixture records the order of the
pi 1.4.0 creation sites: `utils/transcript.js` `createInitialSystemMessage`,
`pi-agent-core/dist/agent-loop.js` `declareToolChanges`/`withToolChanges` and
`createToolResultMessage`, `pi-ai/dist/api/pi-messages.js`
`createEventConverter`/`createErrorEvent`,
`pi-coding-agent/dist/core/agent-session.js` `_preparePromptAndToolLoadout`, and
`pi-agent-core/dist/agent.js` `normalizePromptInput`. Timestamps are fixture
inputs; the usage `cost` half is Pi's `createEmptyUsage` zeros, because pz has no
price model (`providers.Usage` carries counters only).

The one field a replay cannot compare byte for byte is the detailed
`User-Agent`: Pi names `node/<version>` where pz names its Zig toolchain. The
test compares product, platform and arch and requires pz's own runtime slot.
