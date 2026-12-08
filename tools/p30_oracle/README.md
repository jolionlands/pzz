# P-30a oracle: the classifier, decision and system-one adapters

`oracle.mjs` drives pi-ai 1.4.0's own classifier adapters — `openai-decisions`,
`llama-cpp-classify`, `typesafe-system-one` and
`cloudflare-workers-ai-system-one` — with a stub `fetch`, and writes
`src/core/providers/p30_classifier_reference.json`. That fixture is what
`src/core/providers/p30_classifier_test.zig` replays: every recorded request is
compared byte for byte with the body pz's writer builds, and every recorded reply
is decoded through pz's writer and compared with pi's own `answers` JSON.

## Running it

The harness needs pi-ai 1.4.0 on disk, which the worktree does not carry. Copy
the two packages out of the `integ-1.4` ref (`git show`, never a checkout), then
run node against the directory that holds `node_modules`:

```sh
root=.p30ref
for pkg in pi-ai pi-telemetry; do
  git ls-tree -r --name-only integ-1.4 ".pi-ref/1.4.0/$pkg" | while read -r f; do
    rel=${f#.pi-ref/1.4.0/$pkg/}
    mkdir -p "$root/node_modules/@earendil-works/$pkg/$(dirname "$rel")"
    git show "integ-1.4:$f" > "$root/node_modules/@earendil-works/$pkg/$rel"
  done
done
node tools/p30_oracle/oracle.mjs "$root" src/core/providers/p30_classifier_reference.json
```

pi-ai's classifier modules reach `utils/identity.js`, `utils/headers.js`,
`utils/provider-retry.js`, `utils/error-body.js` and `models.js`; everything that
chain imports is inside pi-ai except `@earendil-works/pi-telemetry`, which the ref
ships. No stub is used, and the fixture's `stubs` list is empty.

The output is reproducible: the same pi-ai bytes and the same node version write
the same file, byte for byte (the timestamp of pi's `classify` output is dropped
for exactly that reason).
