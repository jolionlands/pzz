# pi-ai 1.4.0 `openai-responses` oracle

`responses_oracle.mjs` captures the request bodies pi-ai 1.4.0 puts on the wire for the
Responses dialect. It drives pi-ai's own shipped `dist/api/openai-responses.js` `stream()`
with a stub `openai` client that records the params object `buildParams` produced and stops
the transport before any socket work (exactly how `tools/pi_wire_oracle/extra_oracle.mjs`
drives `streamSimple` with a stub fetch). `bodyText` is `JSON.stringify(params)`.

Output: `src/core/providers/openai_responses_reference.json`, replayed byte for byte by
test `PI140-P20-responses-oracle` in `src/core/providers/openai.zig`. The sibling
`*.provenance.json` records the module hashes, the case count and the stubs.

## Building the run tree

The pi-ai JavaScript is not in the worktree; it lives on the `integ-1.4` branch under
`.pi-ref/1.4.0/pi-ai/dist`. Materialize it next to the stubs:

```sh
root=/tmp/pi-responses-oracle
mkdir -p "$root/node_modules/@earendil-works/pi-ai/dist"

git ls-tree -r --name-only integ-1.4 .pi-ref/1.4.0/pi-ai/dist |
while read -r f; do
  dest="$root/node_modules/@earendil-works/pi-ai/dist/${f#.pi-ref/1.4.0/pi-ai/dist/}"
  mkdir -p "$(dirname "$dest")"
  git show "integ-1.4:$f" > "$dest"
done

printf '{"name":"@earendil-works/pi-ai","version":"1.4.0","type":"module"}' \
  > "$root/node_modules/@earendil-works/pi-ai/package.json"

cp -r tools/pi_responses_oracle/stubs/openai            "$root/node_modules/"
cp -r tools/pi_responses_oracle/stubs/partial-json      "$root/node_modules/"
mkdir -p "$root/node_modules/@earendil-works"
cp -r tools/pi_responses_oracle/stubs/pi-telemetry \
  "$root/node_modules/@earendil-works/pi-telemetry"
```

The `openai`, `partial-json` and `@earendil-works/pi-telemetry` packages are not in the
reference tree, so the run needs the stubs above (no network access and no npm install).
`PI_CACHE_RETENTION` is cleared by the script so the bodies do not depend on the machine.

## Running

```sh
node tools/pi_responses_oracle/responses_oracle.mjs \
  "$root/node_modules/@earendil-works/pi-ai/dist" \
  src/core/providers/openai_responses_reference.json
```

It prints the case count. Re-generating must reproduce the checked-in fixture byte for
byte; the provenance file carries its sha256.
