// Offline probe of installed Pi exports. Expected outputs are never embedded.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { createHash } from 'node:crypto';
import { pathToFileURL } from 'node:url';
const root = process.argv[2];
assert.equal(process.version, 'v25.9.0');
const ai = `${root}/node_modules/@earendil-works/pi-ai`;
const pkg = JSON.parse(await readFile(`${root}/package.json`, 'utf8'));
assert.equal(pkg.version, '0.85.1');
assert.equal(JSON.parse(await readFile(`${ai}/package.json`, 'utf8')).version, '0.85.1');
const { stream, convertMessages } = await import(pathToFileURL(`${ai}/dist/api/openai-completions.js`));
const { transformMessages } = await import(pathToFileURL(`${ai}/dist/api/transform-messages.js`));
const { buildSessionContext, buildContextEntries } = await import(pathToFileURL(`${root}/dist/core/session-manager.js`));

// Tagged UTF16/f64 encoding preserves live NaN/Infinity/-0 and all string units.
// Object entries remain ordered and undefined is distinguished from absence.
function encode(v) {
  if (typeof v === 'string') return { s: Array.from({ length: v.length }, (_, i) => v.charCodeAt(i)) };
  if (typeof v === 'number') {
    const b = Buffer.alloc(8); b.writeDoubleBE(v); return { f64: b.toString('hex') };
  }
  if (v === undefined) return { undefined: true };
  if (v === null || typeof v === 'boolean') return v;
  if (Array.isArray(v)) return v.map(encode);
  return { object: Object.entries(v).map(([k, value]) => [encode(k), encode(value)]) };
}
const rows = [];
const model = { id: 'fixture', name: 'fixture', api: 'openai-completions', provider: 'fixture',
  baseUrl: 'https://offline.invalid/v1', reasoning: true, input: ['text'],
  contextWindow: 100000, maxTokens: 1000,
  cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
  compat: { supportsFinishReason: true, supportsUsageInStreaming: false, supportsStore: false } };
const usage = { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0,
  cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 } };
function assistant(content, extra = {}) {
  return { role: 'assistant', content, api: model.api, provider: model.provider, model: model.id,
    usage: structuredClone(usage), stopReason: 'stop', timestamp: 0, ...extra };
}
const text = value => ({ type: 'text', text: value });
const thought = (value, sig, extra = {}) => ({ type: 'thinking', thinking: value,
  ...(sig === undefined ? {} : { thinkingSignature: sig }), ...extra });
const tool = (extra = {}) => ({ type: 'toolCall', id: 'c', name: 'read', arguments: { path: 'safe' }, ...extra });
const detail = (type, value, extra = {}) => ({ type, [type === 'reasoning.text' ? 'text' : type === 'reasoning.summary' ? 'summary' : 'data']: value, ...extra });
const delta = value => ({ choices: [{ delta: value }] });
const finish = value => ({ choices: [{ delta: {}, finish_reason: value }] });
const savedNow = Date.now;
Date.now = () => 0;

async function runStream(group, id, chunks, options = {}) {
  const target = { ...model, ...(options.model ?? {}) };
  const controller = new AbortController();
  let requests = 0;
  let payload;
  const events = [];
  const fetch = async (_url, init) => {
    requests++;
    payload = JSON.parse(init.body);
    let index = 0;
    const body = new ReadableStream({
      async pull(out) {
        if (index < chunks.length) {
          const chunk = chunks[index++];
          out.enqueue(new TextEncoder().encode(`data: ${JSON.stringify(chunk)}\n\n`));
          return;
        }
        if (options.fail || options.cancel) {
          // Give the SDK/consumer time to observe the preceding valid chunks.
          await new Promise(resolve => setTimeout(resolve, 10));
          if (options.cancel) controller.abort();
          out.error(new Error(options.cancel ? 'fixture cancelled' : 'fixture stream failure'));
        } else {
          out.enqueue(new TextEncoder().encode('data: [DONE]\n\n'));
          out.close();
        }
      },
    });
    return new Response(body, { status: 200, headers: { 'content-type': 'text/event-stream' } });
  };
  const s = stream(target, { messages: [{ role: 'user', content: 'fixture', timestamp: 0 }] },
    { apiKey: 'offline-fixture-only', fetch, maxRetries: 0, signal: controller.signal, env: {} });
  let final;
  for await (const event of s) {
    if (event.type === 'done') final = event.message;
    if (event.type === 'error') final = event.error;
    const publicEvent = { type: event.type };
    for (const key of ['contentIndex', 'delta', 'content', 'reason'])
      if (event[key] !== undefined) publicEvent[key] = event[key];
    events.push(publicEvent);
  }
  assert.equal(requests, 1);
  assert.ok(final);
  rows.push({ group, id, input: encode({ model: target, chunks, fail: !!options.fail, cancel: !!options.cancel }),
    result: encode({ final, events, request: payload }) });
}

try {
  await runStream('stream', 'reasoning-priority', [delta({ reasoning_content: 'A', reasoning: 'duplicate', reasoning_text: 'other' }), finish('stop')]);
  await runStream('stream', 'first-field-signature', [delta({ reasoning: 'A' }), delta({ reasoning_content: 'B' }), delta({ reasoning_text: 'C' }), finish('stop')]);
  await runStream('stream', 'opencode-go-remap', [delta({ reasoning: 'A' }), finish('stop')], { model: { provider: 'opencode-go' } });
  await runStream('stream', 'creation-order-text-thinking-text', [delta({ content: 'A' }), delta({ reasoning_text: 'B' }), delta({ content: 'C' }), finish('stop')]);
  await runStream('stream', 'tool-creation-order-live-args', [delta({ tool_calls: [{ index: 0, id: 'c', function: { name: 'read', arguments: '{"x":1e400,"z":-0,' } }] }), delta({ reasoning: '\ud800' }), delta({ tool_calls: [{ index: 0, function: { arguments: '"s":"\\udfff"}' } }] }), finish('tool_calls')]);
  await runStream('stream', 'detail-merge-and-encryption', [delta({ reasoning_details: [detail('reasoning.text', 'A', { id: null, format: '' }), detail('reasoning.text', 'B', { id: 'id', format: 'fmt', index: 2, signature: 'sig' })] }), delta({ reasoning_details: [detail('reasoning.summary', 'C'), detail('reasoning.summary', 'D', { id: 'sum' }), detail('reasoning.encrypted', '\ud800', { id: 'enc' }), detail('reasoning.encrypted', '\udfff', { id: 'enc2' })] }), finish('stop')]);
  await runStream('stream', 'invalid-detail-filter', [delta({ reasoning_details: [null, [], {}, detail('reasoning.text', 'bad', { index: '0' }), detail('reasoning.summary', 'bad', { format: null }), detail('reasoning.encrypted', 'valid', { id: null }), detail('reasoning.text', 'valid', { signature: null })] }), finish('stop')]);
  await runStream('stream', 'detail-undefined-field-insertion-order', [delta({ reasoning_details: [detail('reasoning.text', 'A'), detail('reasoning.text', 'B')] }), delta({ reasoning_details: [detail('reasoning.text', 'C', { format: 'fmt' })] }), delta({ reasoning_details: [detail('reasoning.text', 'D', { signature: 'sig', id: 'id', index: 1 })] }), finish('stop')]);
  await runStream('stream', 'detail-finalize-after-stream-error', [delta({ reasoning_details: [detail('reasoning.text', 'partial', { signature: 'sig' })] })], { fail: true });

  const shapes = [
    ['plain', thought('first', undefined)], ['unsigned-blank', thought(' \n', undefined)],
    ['signed-empty', thought('', 'reasoning')], ['signed-space', thought(' \t', 'reasoning_content')],
    ['redacted', thought('opaque', 'encrypted', { redacted: true })], ['utf16', thought('\ud800', 'reasoning_text')],
  ];
  for (const [origin, changed] of [['same', {}], ['api', { api: 'other-api' }], ['provider', { provider: 'other-provider' }], ['model', { model: 'other-model' }]]) {
    for (const [shape, block] of shapes) {
      const input = [assistant([text('before'), block, text('after')], changed)];
      const before = encode(input);
      const result = transformMessages(input, model);
      assert.deepEqual(encode(input), before, 'transform must not mutate original content');
      rows.push({ group: 'transform', id: `${origin}-${shape}`, input: encode({ messages: input, model }), result: encode(result) });
    }
  }

  const valid = JSON.stringify([detail('reasoning.text', 'hidden', { signature: 'sig', id: 'id', index: 0 })]);
  const encrypted = JSON.stringify([detail('reasoning.encrypted', '\ud800', { id: 'enc' })]);
  const legacy = JSON.stringify(detail('reasoning.encrypted', 'opaque', { id: 'legacy' }));
  const wires = [
    ['valid-details', [thought('raw', valid), text('answer')], {}],
    ['signed-empty-summary', [thought('', JSON.stringify([detail('reasoning.summary', 'sum')])), text('answer')], {}],
    ['encrypted-utf16', [thought('', encrypted), text('answer')], {}],
    ['invalid-common-index', [thought('raw', JSON.stringify([detail('reasoning.text', 'bad', { index: '0' })])), text('answer')], {}],
    ['invalid-common-format', [thought('raw', JSON.stringify([detail('reasoning.summary', 'bad', { format: null })])), text('answer')], {}],
    ['raw-reasoning-utf16', [thought('\ud800', 'reasoning_text'), text('answer')], {}],
    ['multiple-raw-blocks', [thought('A', 'reasoning'), text('middle'), thought('B', 'reasoning_text'), text('answer')], {}],
    ['thinking-as-text', [thought('A\ud800', 'reasoning'), text('middle'), thought('B', 'reasoning'), text('answer')], { requiresThinkingAsText: true }],
    ['details-with-thinking-as-text', [thought('A', valid), text('answer')], { requiresThinkingAsText: true }],
    ['legacy-fallback', [text('answer'), tool({ thoughtSignature: legacy })], {}],
    ['signed-over-legacy', [thought('', valid), text('answer'), tool({ thoughtSignature: legacy })], {}],
    ['required-empty-and-metadata-only-omission', [thought('', encrypted)], { requiresReasoningContentOnAssistantMessages: true }],
  ];
  for (const [id, content, compat] of wires) {
    const messages = [assistant(content)];
    if (id === 'required-empty-and-metadata-only-omission') messages.push(assistant([text('answer')]));
    const input = { messages };
    rows.push({ group: 'wire', id, input: encode({ model, context: input, compat }), result: encode(convertMessages(model, input, compat)) });
  }

  for (const [id, reason, opts] of [['stop', 'stop', {}], ['length', 'length', {}], ['tool', 'tool_calls', {}], ['error', 'content_filter', {}], ['stopless', null, {}], ['cancel', null, { cancel: true }]]) {
    const chunks = [delta({ reasoning_content: 'partial', reasoning_details: [detail('reasoning.encrypted', 'cipher', { id: 'e' })] }), delta({ content: 'answer' })];
    if (reason !== null) chunks.push(finish(reason));
    await runStream('terminal', id, chunks, opts);
  }

  const entry = (id, parentId, message) => ({ type: 'message', id, parentId, timestamp: '2026-10-26T00:00:00.000Z', message });
  const entries = [entry('u1', null, { role: 'user', content: 'question', timestamp: 0 }),
    entry('a1', 'u1', assistant([thought('\ud800', 'reasoning'), text('first')])),
    entry('u2', 'a1', { role: 'user', content: 'next', timestamp: 0 }),
    entry('a2', 'u2', assistant([thought('', encrypted, { redacted: true }), text('second')])),
    entry('alt', 'u1', assistant([thought('failed', 'reasoning')], { stopReason: 'error', errorMessage: 'fixture' })),
    { type: 'compaction', id: 'compact', parentId: 'a2', timestamp: '2026-10-26T00:00:00.000Z', summary: 'summary', firstKeptEntryId: 'u2', tokensBefore: 10 },
    entry('u3', 'compact', { role: 'user', content: 'after compact', timestamp: 0 })];
  for (const [id, leaf] of [['selected-first', 'a1'], ['selected-redacted', 'a2'], ['selected-failed-branch', 'alt'], ['selected-compacted', 'compact'], ['after-compaction', 'u3'], ['default-leaf', undefined]]) {
    const reloaded = entries.map(value => JSON.parse(JSON.stringify(value)));
    rows.push({ group: 'session', id, input: encode({ entries: reloaded, leaf }), result: encode({ context: buildSessionContext(reloaded, leaf), entries: buildContextEntries(reloaded, leaf) }) });
  }
  assert.equal(rows.length, 57);
  const authority = [];
  for (const path of [`${ai}/dist/api/openai-completions.js`, `${ai}/dist/api/transform-messages.js`, `${root}/dist/core/session-manager.js`])
    authority.push({ path, sha256: createHash('sha256').update(await readFile(path)).digest('hex') });
  console.log(JSON.stringify({ runtime: process.version, package: pkg.version, encoding: 'tagged-utf16-ordered-objects-f64be', authority, rows }));
} finally { Date.now = savedNow; }
