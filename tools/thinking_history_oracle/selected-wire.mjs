// Offline actual-Pi wire continuation for the existing six selected-entry rows.
// The input reference is recorded Pi stdout. This probe recomputes selection and
// invokes installed convertMessages, not pz, for every wire expectation.
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { readFile } from 'node:fs/promises';
import { resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
const root = '.parity-notes/oracle/node_modules/@earendil-works/pi-coding-agent';
const ai = `${root}/node_modules/@earendil-works/pi-ai`;
assert.equal(process.version, 'v25.9.0');
for (const path of [root, ai]) assert.equal(JSON.parse(await readFile(`${path}/package.json`, 'utf8')).version, '0.85.1');
const paths = [`${root}/dist/core/session-manager.js`, `${root}/dist/core/messages.js`, `${ai}/dist/api/openai-completions.js`, `${ai}/dist/api/transform-messages.js`];
const authority = await Promise.all(paths.map(async path => ({ path, sha256: createHash('sha256').update(await readFile(path)).digest('hex') })));
const load = path => import(pathToFileURL(resolve(path)));
const { buildSessionContext, buildContextEntries } = await load(paths[0]);
const { convertToLlm } = await load(paths[1]);
const { convertMessages } = await load(paths[2]);
const inputPath = 'tools/thinking_history_oracle/thinking-history-reference.json';
const inputBytes = await readFile(inputPath);
const inputSha256 = createHash('sha256').update(inputBytes).digest('hex');
assert.equal(inputSha256, '96099c7a729af7688933c2e431fb30d24cca1a59318c618405992d1c46aee804');
function decode(value) {
  if (Array.isArray(value)) return value.map(decode);
  if (value === null || typeof value !== 'object') return value;
  if ('s' in value) return String.fromCharCode(...value.s);
  if ('f64' in value) return Buffer.from(value.f64, 'hex').readDoubleBE();
  if ('undefined' in value) return undefined;
  if ('object' in value) return Object.fromEntries(value.object.map(([key, child]) => [decode(key), decode(child)]));
  throw new Error('Invalid tagged input');
}
const model = { id: 'fixture', name: 'fixture', api: 'openai-completions', provider: 'fixture',
  baseUrl: 'https://offline.invalid/v1', reasoning: true, input: ['text'], contextWindow: 100000, maxTokens: 1000,
  cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 } };
const compat = { supportsDeveloperRole: false, supportsStore: false, supportsUsageInStreaming: false };
const rows = JSON.parse(inputBytes).rows.filter(row => row.group === 'session').map(row => {
  const input = decode(row.input);
  const reloaded = input.entries.map(entry => JSON.parse(JSON.stringify(entry)));
  const selected = buildContextEntries(reloaded, input.leaf);
  const context = buildSessionContext(reloaded, input.leaf);
  const llm = convertToLlm(context.messages);
  const assistants = llm.filter(message => message.role === 'assistant');
  return { id: row.id, selectedIds: selected.map(entry => entry.id), assistantCount: assistants.length,
    // Comparable to detached carrier replay in the Zig selected test. Full
    // context is also retained below, but compaction-summary prompt formatting
    // remains a separate qualification rather than a self-writer comparison.
    assistantWire: convertMessages(model, { messages: assistants }, compat),
    fullContextWire: convertMessages(model, { messages: llm }, compat) };
});
assert.equal(rows.length, 6);
// This exact compact line is copied into the scoped Zig test root; its hash
// and the complete stdout provenance remain here, under tools.
const comparisonJson = JSON.stringify(rows.map(({ id, assistantCount, assistantWire }) => ({ id, assistantCount, assistantWire })));
const comparisonSha256 = createHash('sha256').update(comparisonJson).digest('hex');
const plainContextComparisonJson = JSON.stringify(rows.filter(row => !row.selectedIds.includes('compact')).map(({ id, fullContextWire }) => ({ id, fullContextWire })));
const plainContextComparisonSha256 = createHash('sha256').update(plainContextComparisonJson).digest('hex');
const output = { runtime: process.version, package: '0.85.1', authority, inputPath, inputSha256, model, compat, rows,
  comparisonJson, comparisonSha256, plainContextComparisonJson, plainContextComparisonSha256 };
if (process.argv.includes('--check')) {
  assert.deepEqual(JSON.parse(await readFile('tools/thinking_history_oracle/selected-wire-reference.json', 'utf8')), output);
  const zig = await readFile('src/core/session/c06_selected_thinking_test.zig', 'utf8');
  // Full-context evidence stays recorded, but generic user string-vs-parts
  // shape is deferred outside selected thinking-history qualification.
  for (const [name, expected] of [['bundle_b_selected_wire', comparisonJson]]) {
    const prefix = `const ${name} =\n    ` + '\\\\';
    const start = zig.indexOf(prefix);
    assert.notEqual(start, -1, `Missing Zig literal ${name}`);
    const literal = zig.slice(start + prefix.length, zig.indexOf('\n;', start));
    assert.equal(literal, expected, `Zig literal differs from actual installed Pi stdout: ${name}`);
  }
  console.log('selected-wire: actual Pi stdout and scoped Zig literal match (6 assistant rows; full-context evidence retained, generic user shape deferred)');
} else {
  console.log(JSON.stringify(output, null, 2));
}
