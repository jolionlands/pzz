// Offline Bundle B numeric/null-usage probe. No profile, persistent session,
// child process or network. stdout is the reference; expected values are not inputs.
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { readFile } from 'node:fs/promises';
import { resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
const root = '.parity-notes/oracle/node_modules/@earendil-works/pi-coding-agent';
const ai = `${root}/node_modules/@earendil-works/pi-ai`;
assert.equal(process.version, 'v25.9.0');
for (const path of [root, ai]) assert.equal(JSON.parse(await readFile(`${path}/package.json`, 'utf8')).version, '0.85.1');
const paths = [
  `${root}/dist/core/session-manager.js`, `${root}/dist/core/messages.js`,
  `${root}/dist/core/compaction/compaction.js`, `${ai}/dist/utils/estimate.js`,
  `${ai}/dist/api/simple-options.js`, `${ai}/dist/api/openai-completions.js`,
];
const authority = await Promise.all(paths.map(async path => ({ path, sha256: createHash('sha256').update(await readFile(path)).digest('hex') })));
const load = path => import(pathToFileURL(resolve(path)));
const { buildSessionContext } = await load(paths[0]);
const { convertToLlm } = await load(paths[1]);
const compaction = await load(paths[2]);
const provider = await load(paths[3]);
const { clampMaxTokensToContext } = await load(paths[4]);
const { convertMessages } = await load(paths[5]);
const model = { id: 'fixture', name: 'fixture', api: 'openai-completions', provider: 'fixture',
  baseUrl: 'https://offline.invalid/v1', reasoning: true, input: ['text'], contextWindow: 5000, maxTokens: 1000,
  cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 } };
const compat = { supportsDeveloperRole: false, supportsStore: false, supportsUsageInStreaming: false };
const usage = (extra = {}) => ({ input: 10, output: 2, cacheRead: 3, cacheWrite: 4, totalTokens: 0, ...extra });
const assistant = (extra = {}) => ({ role: 'assistant', api: model.api, provider: model.provider, model: model.id,
  content: [{ type: 'text', text: 'answer' }], usage: usage(), stopReason: 'stop', timestamp: 0, ...extra });
const user = { role: 'user', content: 'z', timestamp: 0 };
const wide = JSON.parse('18446744073709549568');
function number(value) {
  if (typeof value !== 'number') return value === undefined ? { absent: true } : value;
  const bits = Buffer.alloc(8); bits.writeDoubleBE(value);
  return { text: String(value), f64: bits.toString('hex') };
}
function attempt(fn) {
  try { return { ok: true, result: fn() }; }
  catch (error) { return { ok: false, name: error.name, message: error.message }; }
}
function estimates(messages) {
  const describe = estimate => ({ ...estimate, tokens: number(estimate.tokens), usageTokens: number(estimate.usageTokens), trailingTokens: number(estimate.trailingTokens) });
  return {
    compaction: attempt(() => describe(compaction.estimateContextTokens(messages))),
    provider: attempt(() => describe(provider.estimateContextTokens({ messages }))),
    replyLimit: attempt(() => number(clampMaxTokensToContext(model, { messages }, model.maxTokens))),
    wire: attempt(() => convertMessages(model, { messages }, compat)),
  };
}
const withoutTotal = usage(); delete withoutTotal.totalTokens;
const rows = [
  ['total-authoritative', [assistant({ usage: usage({ totalTokens: 700 }) }), user]],
  ['zero-total-fallback', [assistant(), user]],
  ['missing-total-fallback', [assistant({ usage: withoutTotal }), user]],
  ['total-avoids-component-overflow', [assistant({ usage: usage({ input: wide, output: wide, totalTokens: 700 }) }), user]],
];
for (const stopReason of ['error', 'aborted']) {
  const failed = assistant({ stopReason, content: [{ type: 'thinking', thinking: 'abcd', thinkingSignature: 'reasoning' }],
    usage: usage({ input: wide, output: wide, totalTokens: 0 }), errorMessage: 'fixture failure' });
  rows.push([`${stopReason}-overflow-after-anchor`, [assistant({ usage: usage({ input: 17, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 17 }) }), failed, user]]);
  rows.push([`${stopReason}-overflow-without-anchor`, [failed, user]]);
}
const numeric = rows.map(([id, messages]) => ({ id, input: messages, ...estimates(messages) }));
const nullUsage = ['stop', 'length', 'error', 'aborted'].map(stopReason => {
  const source = assistant({ usage: null, stopReason, errorMessage: 'retained diagnostic', content: [
    { type: 'text', text: 'answer' }, { type: 'thinking', thinking: 'thought', thinkingSignature: 'reasoning' },
    { type: 'toolCall', id: 'c', name: 'read', arguments: { path: 'safe' } },
  ] });
  const entry = { type: 'message', id: 'a', parentId: null, timestamp: '', message: source };
  const context = buildSessionContext([JSON.parse(JSON.stringify(entry))], 'a');
  return { stopReason, context, llm: convertToLlm(context.messages), ...estimates(context.messages) };
});
const u64max = ['18446744073709549568', '18446744073709551615'].map(lexeme => ({ lexeme, parsed: number(JSON.parse(lexeme)), stringified: JSON.stringify(JSON.parse(lexeme)) }));
const output = { runtime: process.version, package: '0.85.1', authority, model, numeric, nullUsage, u64max };
if (process.argv.includes('--check')) {
  assert.deepEqual(JSON.parse(await readFile('tools/thinking_history_oracle/bundle-b-numbers-reference.json', 'utf8')), output);
  console.log('bundle-b-numbers: actual Pi stdout matches (8 numeric, 4 null usage, 2 u64 boundary rows)');
} else {
  console.log(JSON.stringify(output, null, 2));
}
