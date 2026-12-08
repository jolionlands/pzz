// Offline compaction oracle. Runs installed Pi 0.85.1 compaction code on fixture sessions.
// No provider, network, profile or persistent session: the model call is a recording stub
// that is handed to Pi's own `compact()` as `streamFn`, so the summarization REQUEST Pi
// would send is captured instead of executed. stdout is the reference.
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { readFile } from 'node:fs/promises';
import { resolve } from 'node:path';
import { pathToFileURL } from 'node:url';

const root = '.parity-notes/oracle/node_modules/@earendil-works/pi-coding-agent';
const ai = `${root}/node_modules/@earendil-works/pi-ai`;
assert.equal(process.version, 'v25.9.0');
for (const path of [root, ai]) assert.equal(JSON.parse(await readFile(`${path}/package.json`, 'utf8')).version, '0.85.1');
const paths = {
  compaction: `${root}/dist/core/compaction/compaction.js`,
  utils: `${root}/dist/core/compaction/utils.js`,
  messages: `${root}/dist/core/messages.js`,
  session: `${root}/dist/core/session-manager.js`,
  agent: `${root}/dist/core/agent-session.js`,
  openai: `${ai}/dist/api/openai-completions.js`,
};
const authority = await Promise.all(Object.values(paths).map(async path => ({ path, sha256: createHash('sha256').update(await readFile(path)).digest('hex') })));
const load = path => import(pathToFileURL(resolve(path)));
const C = await load(paths.compaction);
const U = await load(paths.utils);
const M = await load(paths.messages);
const S = await load(paths.session);
const { AgentSession } = await load(paths.agent);
const OC = await load(`${ai}/dist/api/openai-completions.js`);

// ---------------------------------------------------------------- fixtures
const MODEL = { id: 'fixture', name: 'fixture', api: 'openai-completions', provider: 'fixture',
  baseUrl: 'https://offline.invalid/v1', reasoning: true, input: ['text'], contextWindow: 10000, maxTokens: 4096,
  cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 } };
const ZERO_COST = { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 };
const usage = (extra = {}) => ({ input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0, cost: ZERO_COST, ...extra });
const T0 = Date.UTC(2026, 9, 1, 0, 0, 0);
let clock = 0;
const iso = ms => new Date(ms).toISOString();
const rep = (s, n) => s.repeat(n);

function builder() {
  const entries = [];
  let n = 0;
  let parent = null;
  const push = (type, extra, ts) => {
    const id = `e${String(++n).padStart(2, '0')}`;
    const timestamp = ts ?? T0 + 1000 * ++clock;
    const entry = { type, id, parentId: parent, timestamp: iso(timestamp), ...extra };
    entries.push(entry);
    parent = id;
    return { entry, ts: timestamp };
  };
  const api = {
    entries,
    user(content) { const { ts } = (() => { const t = T0 + 1000 * ++clock; return { ts: t }; })(); return push('message', { message: { role: 'user', content, timestamp: ts } }, ts); },
    assistant(content, extra = {}) {
      const ts = T0 + 1000 * ++clock;
      return push('message', { message: { role: 'assistant', content, api: MODEL.api, provider: MODEL.provider, model: MODEL.id,
        usage: usage(), stopReason: 'stop', timestamp: ts, ...extra } }, ts);
    },
    result(callId, name, text, isError = false) {
      const ts = T0 + 1000 * ++clock;
      return push('message', { message: { role: 'toolResult', toolCallId: callId, toolName: name, content: [{ type: 'text', text }], isError, timestamp: ts } }, ts);
    },
    bash(command, output, exitCode = 0) {
      const ts = T0 + 1000 * ++clock;
      return push('message', { message: { role: 'bashExecution', command, output, exitCode, cancelled: false, truncated: false, timestamp: ts } }, ts);
    },
    custom(content) { return push('custom_message', { customType: 'note', content, display: true }); },
    branch(summary) { return push('branch_summary', { fromId: 'e01', summary }); },
    model() { return push('model_change', { provider: 'fixture', modelId: 'fixture' }); },
    thinking() { return push('thinking_level_change', { thinkingLevel: 'medium' }); },
    compaction(summary, firstKeptEntryId, tokensBefore, details) { return push('compaction', { summary, firstKeptEntryId, tokensBefore, ...(details ? { details } : {}) }); },
    leaf() { return parent; },
  };
  return api;
}
const call = (id, name, args) => ({ type: 'toolCall', id, name, arguments: args });
const text = t => ({ type: 'text', text: t });

const fixtures = [];
function fixture(id, settings, build, extra = {}) {
  clock = 0;
  const b = builder();
  build(b);
  fixtures.push({ id, settings: { enabled: true, reserveTokens: 1000, keepRecentTokens: 300, ...settings }, entries: b.entries, ...extra });
}

fixture('short', { keepRecentTokens: 20000 }, b => {
  b.user('hello'); b.assistant([text('hi there')]); b.user('thanks'); b.assistant([text('welcome')]);
});
fixture('long', { keepRecentTokens: 200 }, b => {
  for (let i = 1; i <= 6; i++) { b.user(`question ${i} ${rep('q', 400)}`); b.assistant([text(`answer ${i} ${rep('a', 400)}`)]); }
});
fixture('long-split-at-assistant', {}, b => {
  for (let i = 1; i <= 6; i++) { b.user(`question ${i} ${rep('q', 400)}`); b.assistant([text(`answer ${i} ${rep('a', 400)}`)]); }
});
fixture('long-custom-instructions', { keepRecentTokens: 200 }, b => {
  for (let i = 1; i <= 4; i++) { b.user(`question ${i} ${rep('q', 400)}`); b.assistant([text(`answer ${i} ${rep('a', 400)}`)]); }
}, { customInstructions: 'focus on the parser' });
fixture('tools', {}, b => {
  b.user(`please fix the bug ${rep('x', 200)}`);
  b.assistant([text('reading'), call('c1', 'read', { path: 'src/a.zig' }), call('c2', 'read', { path: 'src/b.zig', offset: 3 })], { stopReason: 'toolUse' });
  b.result('c1', 'read', rep('line of a\n', 60)); b.result('c2', 'read', rep('line of b\n', 300));
  b.assistant([call('c3', 'edit', { path: 'src/a.zig', edits: [{ oldText: 'a', newText: 'b' }] }), call('c4', 'write', { path: 'src/new.zig', content: 'const x = 1;' }), call('c5', 'bash', { command: 'zig build test' })], { stopReason: 'toolUse' });
  b.result('c3', 'edit', 'ok'); b.result('c4', 'write', 'ok'); b.result('c5', 'bash', rep('compiling...\n', 100), true);
  b.assistant([text(`done with the first part ${rep('d', 300)}`)]);
  b.user(`now the second part ${rep('y', 300)}`);
  b.assistant([call('c6', 'read', { path: 'src/a.zig' })], { stopReason: 'toolUse' });
  b.result('c6', 'read', rep('z', 500));
  b.assistant([text(`final ${rep('f', 300)}`)]);
});
fixture('thinking', { keepRecentTokens: 100 }, b => {
  b.user(`think about it ${rep('t', 300)}`);
  b.assistant([{ type: 'thinking', thinking: `reasoning ${rep('r', 500)}`, thinkingSignature: 'reasoning_content' }, text(`answer ${rep('a', 200)}`)]);
  b.user(`and again ${rep('u', 300)}`);
  b.assistant([{ type: 'thinking', thinking: rep('s', 100) }, { type: 'thinking', thinking: rep('v', 100) }, text('short answer')]);
  b.user(`last ${rep('l', 300)}`);
  b.assistant([text('last answer')]);
});
fixture('split-turn', { keepRecentTokens: 250 }, b => {
  b.user(`first small ${rep('s', 100)}`);
  b.assistant([text(`ok ${rep('o', 100)}`)]);
  b.user(`one huge turn ${rep('h', 200)}`);
  b.assistant([text(`step 1 ${rep('1', 300)}`), call('s1', 'read', { path: 'big.txt' })], { stopReason: 'toolUse' });
  b.result('s1', 'read', rep('r', 800));
  b.assistant([text(`step 2 ${rep('2', 300)}`), call('s2', 'edit', { path: 'big.txt', edits: [] })], { stopReason: 'toolUse' });
  b.result('s2', 'edit', 'ok');
  b.assistant([text(`step 3 ${rep('3', 300)}`)]);
});
fixture('earlier-compaction', {}, b => {
  b.user(`old question ${rep('o', 300)}`);
  b.assistant([call('p1', 'read', { path: 'old.zig' })], { stopReason: 'toolUse' });
  b.result('p1', 'read', 'old content');
  b.assistant([text(`old answer ${rep('a', 300)}`)]);
  const keep = b.user(`kept question ${rep('k', 300)}`);
  b.assistant([text(`kept answer ${rep('c', 300)}`)]);
  b.compaction('## Goal\nprevious goal\n\n<read-files>\nold.zig\n</read-files>\n\n<modified-files>\nm.zig\n</modified-files>', keep.entry.id, 1234, { readFiles: ['old.zig'], modifiedFiles: ['m.zig'] });
  b.user(`new question ${rep('n', 300)}`);
  b.assistant([call('p2', 'edit', { path: 'new.zig', edits: [] })], { stopReason: 'toolUse' });
  b.result('p2', 'edit', 'ok');
  b.assistant([text(`new answer ${rep('w', 300)}`)]);
  b.user(`newest question ${rep('m', 300)}`);
  b.assistant([text(`newest answer ${rep('z', 300)}`)]);
});
fixture('earlier-compaction-empty-summary', {}, b => {
  b.user(`old question ${rep('o', 300)}`);
  b.assistant([text(`old answer ${rep('a', 300)}`)]);
  const keep = b.user(`kept question ${rep('k', 300)}`);
  b.assistant([text(`kept answer ${rep('c', 300)}`)]);
  b.compaction('', keep.entry.id, 1234, { readFiles: [], modifiedFiles: [] });
  b.user(`new question ${rep('n', 300)}`);
  b.assistant([text(`new answer ${rep('w', 300)}`)]);
  b.user(`newest question ${rep('m', 300)}`);
  b.assistant([text(`newest answer ${rep('z', 300)}`)]);
});
fixture('already-compacted', {}, b => {
  b.user(rep('a', 400)); b.assistant([text(rep('b', 400))]);
  b.compaction('summary', 'e01', 100);
});
fixture('meta-scanback', { keepRecentTokens: 80 }, b => {
  b.user(`early ${rep('e', 200)}`); b.assistant([text(`early reply ${rep('r', 200)}`)]);
  b.model(); b.thinking();
  b.user(`later ${rep('l', 340)}`); b.assistant([text('later reply')]);
});
fixture('mixed-entries', { keepRecentTokens: 200 }, b => {
  b.model(); b.thinking();
  b.user([text(`with image ${rep('i', 100)}`), { type: 'image', data: 'AAAA', mimeType: 'image/png' }]);
  b.assistant([text(`saw it \u{1F600}\u{1F600}\u{1F600} ${rep('é', 100)}`)]);
  b.bash('ls -la', rep('file\n', 100));
  b.custom([text(`custom ${rep('c', 100)}`)]);
  b.branch(`branch summary ${rep('b', 200)}`);
  b.model();
  b.thinking();
  b.user(`after metadata ${rep('m', 300)}`);
  b.assistant([text(`reply ${rep('r', 100)}`)]);
  b.model();
});

// ---------------------------------------------------------------- recording stub
function stripTs(message) { const { timestamp, ...rest } = message; return rest; }
function makeStream(reply) {
  const requests = [];
  const streamFn = async (model, context, options) => {
    const index = requests.length;
    requests.push({
      model: model.id,
      systemPrompt: context.systemPrompt,
      messages: context.messages.map(stripTs),
      tools: context.tools ?? null,
      options: {
        maxTokens: options.maxTokens ?? null,
        reasoning: options.reasoning ?? null,
        cacheRetention: options.cacheRetention ?? null,
        sessionIdIsUuid: /^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/.test(options.sessionId ?? ''),
        apiKey: options.apiKey ?? null,
      },
    });
    const response = reply(index);
    const n = index + 1;
    const stubUsage = { input: 5 * n, output: 7 * n, cacheRead: 2 * n, cacheWrite: 3 * n, reasoning: 0, totalTokens: 100 * n, cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 } };
    return { result: async () => ({ role: 'assistant', api: model.api, provider: model.provider, model: model.id, usage: stubUsage, stopReason: 'stop', timestamp: 0, ...response }) };
  };
  return { requests, streamFn };
}
const okReply = i => ({ content: [{ type: 'text', text: `SUMMARY-${i + 1}` }] });

function describePreparation(prep) {
  if (!prep) return null;
  return {
    firstKeptEntryId: prep.firstKeptEntryId,
    isSplitTurn: prep.isSplitTurn,
    tokensBefore: prep.tokensBefore,
    previousSummary: prep.previousSummary ?? null,
    messagesToSummarizeRoles: prep.messagesToSummarize.map(m => m.role),
    messagesToSummarizeTokens: prep.messagesToSummarize.map(C.estimateTokens),
    turnPrefixRoles: prep.turnPrefixMessages.map(m => m.role),
    fileOps: { read: [...prep.fileOps.read].sort(), written: [...prep.fileOps.written].sort(), edited: [...prep.fileOps.edited].sort() },
    settings: prep.settings,
  };
}

const sum = (a) => a.reduce((x, y) => x + y, 0);
async function runFixture(f) {
  const branch = f.entries;
  const leaf = branch[branch.length - 1].id;
  const context = S.buildSessionContext(branch, leaf);
  const perMessage = context.messages.map(m => ({ role: m.role, tokens: C.estimateTokens(m) }));
  const cut = C.findCutPoint(branch, (() => {
    // boundary exactly as prepareCompaction computes it
    let prev = -1;
    for (let i = branch.length - 1; i >= 0; i--) if (branch[i].type === 'compaction') { prev = i; break; }
    if (prev < 0) return 0;
    const idx = branch.findIndex(e => e.id === branch[prev].firstKeptEntryId);
    return idx >= 0 ? idx : prev + 1;
  })(), branch.length, f.settings.keepRecentTokens);
  const prep = C.prepareCompaction(branch, f.settings);
  const row = {
    id: f.id,
    settings: f.settings,
    customInstructions: f.customInstructions ?? null,
    entries: f.entries,
    contextEstimate: { ...C.estimateContextTokens(context.messages) },
    perMessage,
    cutPoint: cut,
    preparation: describePreparation(prep),
    compaction: null,
  };
  if (!prep) return row;
  const rec = makeStream(okReply);
  const result = await C.compact(prep, MODEL, 'key', undefined, f.customInstructions, undefined, 'medium', rec.streamFn);
  // The context Pi builds for the NEXT request after this compaction (agent-session.js _runAutoCompaction).
  const tsAfter = T0 + 1000 * 900;
  const withCompaction = [...branch, { type: 'compaction', id: 'cmp1', parentId: leaf, timestamp: iso(tsAfter), summary: result.summary,
    firstKeptEntryId: result.firstKeptEntryId, tokensBefore: result.tokensBefore, details: result.details }];
  const userAfter = { type: 'message', id: 'nx1', parentId: 'cmp1', timestamp: iso(tsAfter + 1000), message: { role: 'user', content: 'next question', timestamp: tsAfter + 1000 } };
  const after = S.buildSessionContext([...withCompaction, userAfter], 'nx1');
  const afterJustCompacted = S.buildSessionContext(withCompaction, 'cmp1');
  row.compaction = {
    requests: rec.requests,
    result: { summary: result.summary, firstKeptEntryId: result.firstKeptEntryId, tokensBefore: result.tokensBefore, details: result.details, usage: result.usage },
    entry: (() => {
      const sm = S.SessionManager.inMemory('/');
      sm.appendCompaction(result.summary, result.firstKeptEntryId, result.tokensBefore, result.details, false, result.usage);
      const e = sm.getEntries().at(-1);
      return { keys: Object.keys(e), entry: { ...e, id: '<id>', parentId: '<parent>', timestamp: '<timestamp>' } };
    })(),
    nextRequest: {
      llmMessages: M.convertToLlm(after.messages).map(stripTs),
      contextRolesJustAfterCompaction: afterJustCompacted.messages.map(m => m.role),
      estimatedTokensAfter: sum(afterJustCompacted.messages.map(C.estimateTokens)),
    },
  };
  return row;
}

const cases = [];
for (const f of fixtures) cases.push(await runFixture(f));

// ------------------------------------------------ summarization failure modes
async function failure(name, reply) {
  const f = fixtures.find(x => x.id === 'long');
  const prep = C.prepareCompaction(f.entries, f.settings);
  const rec = makeStream(reply);
  try {
    const result = await C.compact(prep, MODEL, 'key', undefined, undefined, undefined, 'off', rec.streamFn);
    return { name, ok: true, summary: result.summary, requestOptions: rec.requests.map(r => r.options) };
  } catch (error) {
    return { name, ok: false, message: error.message, requests: rec.requests.length };
  }
}
const failures = [
  await failure('stop-empty-text', () => ({ content: [] })),
  await failure('length', () => ({ stopReason: 'length', content: [{ type: 'text', text: 'partial' }] })),
  await failure('error-message', () => ({ stopReason: 'error', errorMessage: 'boom', content: [] })),
  await failure('error-no-message', () => ({ stopReason: 'error', content: [] })),
  await failure('tool-call', () => ({ content: [{ type: 'toolCall', id: 'x', name: 'read', arguments: {} }] })),
  await failure('multi-text-blocks', () => ({ content: [{ type: 'text', text: 'one' }, { type: 'thinking', thinking: 'hidden' }, { type: 'text', text: 'two' }] })),
];

// ------------------------------------------------ reserveTokens / maxTokens / thinking options
async function optionsRow(name, model, reserve, level) {
  const f = fixtures.find(x => x.id === 'long');
  const settings = { ...f.settings, reserveTokens: reserve };
  const prep = C.prepareCompaction(f.entries, settings);
  const rec = makeStream(okReply);
  await C.compact(prep, model, 'key', undefined, undefined, undefined, level, rec.streamFn);
  return { name, reserveTokens: reserve, modelMaxTokens: model.maxTokens, reasoningModel: model.reasoning, thinkingLevel: level, options: rec.requests.map(r => r.options) };
}
const optionRows = [
  await optionsRow('reserve-16384-default', MODEL, 16384, 'medium'),
  await optionsRow('reserve-1000-medium', MODEL, 1000, 'medium'),
  await optionsRow('model-max-clamps', { ...MODEL, maxTokens: 500 }, 16384, 'off'),
  await optionsRow('model-max-zero-no-clamp', { ...MODEL, maxTokens: 0 }, 1000, 'high'),
  await optionsRow('non-reasoning-model', { ...MODEL, reasoning: false }, 1000, 'high'),
  await optionsRow('reserve-odd', MODEL, 1001, 'low'),
];

// ------------------------------------------------ the summarization request body on the wire
const wireModels = [
  { name: 'openai-direct', provider: 'openai', id: 'gpt-fixture', baseUrl: 'https://api.openai.com/v1', reasoning: false },
  { name: 'openrouter-anthropic', provider: 'openrouter', id: 'anthropic/claude-fixture', baseUrl: 'https://openrouter.ai/api/v1', reasoning: false },
].map(m => ({ api: 'openai-completions', name: m.id, input: ['text'], contextWindow: 10000, maxTokens: 4096, cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 }, ...m }));
async function capturePayload(model, run) {
  let payload;
  const onPayload = params => { payload = JSON.parse(JSON.stringify(params)); throw new Error('captured'); };
  await run(model, onPayload);
  return payload;
}
const wireRows = [];
for (const model of wireModels) {
  const f = fixtures.find(x => x.id === 'long');
  const prep = C.prepareCompaction(f.entries, f.settings);
  // Pi's compact(): the options it builds (cacheRetention none, fresh sessionId) reach the real provider.
  const viaCompact = await capturePayload(model, async (m, onPayload) => {
    const streamFn = async (mm, context, options) => OC.streamSimple(mm, context, { ...options, onPayload });
    try { await C.compact(prep, m, 'key', undefined, undefined, undefined, 'off', streamFn); } catch { /* the payload hook aborts the request */ }
  });
  // Control: the same context with Pi's default retention and a session id (cache key / markers present).
  const control = await capturePayload(model, async (m, onPayload) => {
    const context = { systemPrompt: U.SUMMARIZATION_SYSTEM_PROMPT, messages: [{ role: 'user', content: [{ type: 'text', text: 'hi' }], timestamp: 0 }] };
    await OC.streamSimple(m, context, { apiKey: 'key', maxTokens: 800, sessionId: 'sess-123', onPayload }).result();
  });
  wireRows.push({ name: model.name, model, summarization: viaCompact, controlWithCache: control });
}

// ------------------------------------------------ threshold + usage arithmetic
const shouldCompactRows = [];
for (const enabled of [true, false]) {
  for (const [tokens, window, reserve] of [[8999, 10000, 1000], [9000, 10000, 1000], [9001, 10000, 1000], [0, 10000, 1000], [5, 0, 1000], [100, 50, 16384]]) {
    shouldCompactRows.push({ enabled, tokens, window, reserve, result: C.shouldCompact(tokens, window, { enabled, reserveTokens: reserve, keepRecentTokens: 1 }) });
  }
}
const usageRows = [
  { total: 700, input: 1, output: 1, cacheRead: 1, cacheWrite: 1 },
  { total: 0, input: 10, output: 2, cacheRead: 3, cacheWrite: 4 },
].map(u => ({ ...u, result: C.calculateContextTokens({ input: u.input, output: u.output, cacheRead: u.cacheRead, cacheWrite: u.cacheWrite, totalTokens: u.total }) }));

// estimateContextTokens with a trailing tail after the last valid usage
const asst = (extra = {}) => ({ role: 'assistant', api: MODEL.api, provider: MODEL.provider, model: MODEL.id, content: [text('x')], usage: usage({ input: 100, output: 50, totalTokens: 150 }), stopReason: 'stop', timestamp: 1, ...extra });
const trailing = [
  { id: 'usage-then-trailing', messages: [{ role: 'user', content: 'aaaa', timestamp: 1 }, asst(), { role: 'user', content: rep('b', 40), timestamp: 2 }] },
  { id: 'error-skipped', messages: [asst(), asst({ stopReason: 'error', usage: usage({ totalTokens: 9999 }) }), { role: 'user', content: rep('b', 8), timestamp: 2 }] },
  { id: 'aborted-skipped-no-anchor', messages: [asst({ stopReason: 'aborted' }), { role: 'user', content: rep('b', 8), timestamp: 2 }] },
  { id: 'zero-usage-skipped', messages: [asst({ usage: usage() }), { role: 'user', content: rep('b', 8), timestamp: 2 }] },
  { id: 'no-assistant', messages: [{ role: 'user', content: rep('b', 9), timestamp: 2 }] },
].map(r => ({ id: r.id, estimate: { ...C.estimateContextTokens(r.messages) } }));

// estimateTokens by shape
const estimateShapes = [
  ['user-string', { role: 'user', content: 'abcde' }],
  ['user-image', { role: 'user', content: [text('ab'), { type: 'image', data: 'x', mimeType: 'image/png' }] }],
  ['assistant-all-blocks', { role: 'assistant', content: [text('abc'), { type: 'thinking', thinking: 'defg' }, call('i', 'read', { path: 'ab' })] }],
  ['assistant-astral', { role: 'assistant', content: [text('\u{1F600}')] }],
  ['toolResult', { role: 'toolResult', content: [text('abcd'), { type: 'image', data: 'x', mimeType: 'image/png' }] }],
  ['bashExecution', { role: 'bashExecution', command: 'ls', output: 'abc' }],
  ['custom-string', { role: 'custom', content: 'abcdefghi' }],
  ['branchSummary', { role: 'branchSummary', summary: 'abcd' }],
  ['compactionSummary', { role: 'compactionSummary', summary: 'abcdefghij' }],
].map(([id, message]) => ({ id, message, tokens: C.estimateTokens(message) }));

// ------------------------------------------------ auto-compaction decision (AgentSession._checkCompaction)
function makeSession({ settings, model = MODEL, branch = [], messages = [], attempted = false }) {
  const s = Object.create(AgentSession.prototype);
  const log = { runAuto: [], emitted: [], failed: [] };
  Object.defineProperty(s, 'agent', { value: { state: { model, messages: messages.slice(), thinkingLevel: 'medium' } }, writable: true });
  Object.defineProperty(s, 'settingsManager', { value: { getCompactionSettings: () => settings } });
  Object.defineProperty(s, 'sessionManager', { value: { getBranch: () => branch } });
  s._overflowRecoveryAttempted = attempted;
  s._runAutoCompaction = async (reason, willRetry) => { log.runAuto.push({ reason, willRetry }); return true; };
  s._emit = event => { log.emitted.push(event); };
  s._emitSessionCompactFailed = async event => { log.failed.push(event); };
  return { s, log };
}
const roles = ms => ms.map(m => m.role);
async function checkCase(id, opts, assistantMessage, skipAbortedCheck) {
  const { s, log } = makeSession(opts);
  const result = skipAbortedCheck === undefined ? await s._checkCompaction(assistantMessage) : await s._checkCompaction(assistantMessage, skipAbortedCheck);
  return { id, settings: opts.settings, contextWindow: (opts.model ?? MODEL).contextWindow, modelMaxTokens: (opts.model ?? MODEL).maxTokens, message: assistantMessage,
    skipAbortedCheck: skipAbortedCheck === undefined ? true : skipAbortedCheck,
    branch: opts.branch ?? [], agentMessages: opts.messages ?? [],
    attemptedBefore: !!opts.attempted, result, runAuto: log.runAuto, emitted: log.emitted, failed: log.failed.length,
    rolesAfter: roles(s.agent.state.messages), attemptedAfter: s._overflowRecoveryAttempted };
}
const S_ON = { enabled: true, reserveTokens: 1000, keepRecentTokens: 300 };
const msgsTail = [{ role: 'user', content: 'q', timestamp: 1 }, asst({ timestamp: 2 })];
const OVERFLOW_TEXT = 'prompt is too long: 213462 tokens > 200000 maximum';
const compEntry = { type: 'compaction', id: 'c', parentId: null, timestamp: iso(5000), summary: 's', firstKeptEntryId: 'x', tokensBefore: 1 };
const checks = [
  await checkCase('disabled', { settings: { ...S_ON, enabled: false }, messages: msgsTail }, asst({ usage: usage({ totalTokens: 99999 }) })),
  await checkCase('aborted-skipped', { settings: S_ON, messages: msgsTail }, asst({ stopReason: 'aborted', usage: usage({ totalTokens: 99999 }) })),
  await checkCase('aborted-included-when-flag-false', { settings: S_ON, messages: msgsTail }, asst({ stopReason: 'aborted', usage: usage({ totalTokens: 99999 }) }), false),
  await checkCase('overflow-error-retry', { settings: S_ON, messages: msgsTail }, asst({ stopReason: 'error', errorMessage: OVERFLOW_TEXT, usage: usage() })),
  await checkCase('overflow-error-second-attempt', { settings: S_ON, messages: msgsTail, attempted: true }, asst({ stopReason: 'error', errorMessage: OVERFLOW_TEXT, usage: usage() })),
  await checkCase('overflow-stop-input-exceeds-window', { settings: S_ON, messages: msgsTail }, asst({ stopReason: 'stop', usage: usage({ input: 10001, totalTokens: 10001 }) })),
  await checkCase('overflow-stop-cache-read-counts', { settings: S_ON, messages: msgsTail }, asst({ stopReason: 'stop', usage: usage({ input: 5000, cacheRead: 5001, totalTokens: 10001 }) })),
  await checkCase('overflow-stop-input-equals-window', { settings: S_ON, messages: msgsTail }, asst({ stopReason: 'stop', usage: usage({ input: 10000, totalTokens: 10000 }) })),
  await checkCase('length-zero-output-near-window', { settings: S_ON, messages: msgsTail }, asst({ stopReason: 'length', usage: usage({ input: 9900, output: 0, totalTokens: 9900 }) })),
  await checkCase('recoverable-length', { settings: S_ON, messages: msgsTail }, asst({ stopReason: 'length', usage: usage({ input: 100, output: 50, totalTokens: 150 }) })),
  await checkCase('length-output-at-model-max-not-recoverable', { settings: S_ON, messages: msgsTail }, asst({ stopReason: 'length', usage: usage({ input: 100, output: 4096, totalTokens: 4196 }) })),
  await checkCase('different-model-skips-overflow', { settings: S_ON, messages: msgsTail }, asst({ model: 'other', stopReason: 'error', errorMessage: OVERFLOW_TEXT, usage: usage() })),
  await checkCase('threshold-below', { settings: S_ON, messages: msgsTail }, asst({ usage: usage({ totalTokens: 9000 }) })),
  await checkCase('threshold-above', { settings: S_ON, messages: msgsTail }, asst({ usage: usage({ totalTokens: 9001 }) })),
  await checkCase('threshold-components-when-total-zero', { settings: S_ON, messages: msgsTail }, asst({ usage: usage({ input: 4000, output: 4000, cacheRead: 1000, cacheWrite: 1, totalTokens: 0 }) })),
  await checkCase('error-nonoverflow-estimates-messages', { settings: { ...S_ON, reserveTokens: 9990 }, messages: [{ role: 'user', content: rep('q', 40), timestamp: 1 }] }, asst({ stopReason: 'error', errorMessage: '503 service unavailable', usage: usage() })),
  await checkCase('zero-usage-estimates-with-anchor', { settings: { ...S_ON, reserveTokens: 100 }, messages: [asst({ timestamp: 2, usage: usage({ totalTokens: 9950 }) }), { role: 'user', content: 'q', timestamp: 3 }] }, asst({ timestamp: 4, usage: usage() })),
  await checkCase('stale-pre-compaction-message-skipped', { settings: S_ON, branch: [compEntry], messages: msgsTail }, asst({ timestamp: 4000, usage: usage({ totalTokens: 99999 }) })),
  await checkCase('stale-anchor-after-compaction-skipped', { settings: { ...S_ON, reserveTokens: 100 }, branch: [compEntry], messages: [asst({ timestamp: 4000, usage: usage({ totalTokens: 9950 }) }), { role: 'user', content: 'q', timestamp: 6000 }] }, asst({ timestamp: 7000, stopReason: 'error', errorMessage: '503 service unavailable', usage: usage() })),
  await checkCase('post-compaction-message-checked', { settings: S_ON, branch: [compEntry], messages: msgsTail }, asst({ timestamp: 6000, usage: usage({ totalTokens: 9500 }) })),
];

// pre-send check (AgentSession._compactBeforeNextAssistantResponse)
async function preSend(id, opts, contextMessages) {
  const { s, log } = makeSession({ ...opts, messages: ['kept'].map(() => ({ role: 'user', content: 'rebuilt', timestamp: 1 })) });
  const context = { messages: contextMessages, systemPrompt: 's' };
  const out = await s._compactBeforeNextAssistantResponse(context);
  return { id, settings: opts.settings, contextWindow: (opts.model ?? MODEL).contextWindow, contextMessages, estimate: C.estimateContextTokens(contextMessages).tokens,
    runAuto: log.runAuto, replaced: out.messages !== contextMessages, outMessages: out.messages.map(stripTs) };
}
const preSendRows = [
  await preSend('below', { settings: S_ON }, [asst({ usage: usage({ totalTokens: 9000 }) })]),
  await preSend('above', { settings: S_ON }, [asst({ usage: usage({ totalTokens: 9001 }) })]),
  await preSend('above-by-trailing-estimate', { settings: S_ON }, [asst({ usage: usage({ totalTokens: 8990 }) }), { role: 'user', content: rep('t', 80), timestamp: 3 }]),
  await preSend('disabled', { settings: { ...S_ON, enabled: false } }, [asst({ usage: usage({ totalTokens: 99999 }) })]),
  await preSend('zero-window', { settings: S_ON, model: { ...MODEL, contextWindow: 0 } }, [asst({ usage: usage({ totalTokens: 99999 }) })]),
];

// ------------------------------------------------ constants Pi uses
const constants = {
  defaults: C.DEFAULT_COMPACTION_SETTINGS,
  summarizationSystemPrompt: U.SUMMARIZATION_SYSTEM_PROMPT,
  compactionSummaryPrefix: M.COMPACTION_SUMMARY_PREFIX,
  compactionSummarySuffix: M.COMPACTION_SUMMARY_SUFFIX,
  branchSummaryPrefix: M.BRANCH_SUMMARY_PREFIX,
  branchSummarySuffix: M.BRANCH_SUMMARY_SUFFIX,
};

// ------------------------------------------------ serializeConversation unit rows
const serialize = [
  ['user-and-assistant', [{ role: 'user', content: 'hello' }, { role: 'assistant', content: [text('hi')] }]],
  ['thinking-then-text-then-calls', [{ role: 'assistant', content: [{ type: 'thinking', thinking: 'a' }, { type: 'thinking', thinking: 'b' }, text('t1'), text('t2'), call('i', 'read', { path: 'x', n: 2, nested: { k: [1, 'z'] }, u: 'é\u{1F600}\n' }), call('j', 'bash', {})] }]],
  ['tool-result-truncated', [{ role: 'toolResult', content: [text(rep('r', 2001))] }, { role: 'toolResult', content: [text(rep('s', 2000))] }, { role: 'toolResult', content: [] }]],
  ['empty-user-skipped', [{ role: 'user', content: '' }, { role: 'user', content: [{ type: 'image', data: 'x', mimeType: 'image/png' }] }]],
  ['user-multi-block-joined-by-empty', [{ role: 'user', content: [text('a'), text('b'), { type: 'image', data: 'x', mimeType: 'image/png' }, text('c')] }]],
  ['assistant-empty-text-block', [{ role: 'assistant', content: [text('')] }]],
].map(([id, messages]) => ({ id, messages, text: U.serializeConversation(messages) }));

const convertRows = [
  ['bash-output', { role: 'bashExecution', command: 'ls', output: 'a-b', exitCode: 0, cancelled: false, truncated: false }],
  ['bash-no-output', { role: 'bashExecution', command: 'true', output: '', exitCode: 0, cancelled: false, truncated: false }],
  ['bash-cancelled', { role: 'bashExecution', command: 'sleep 9', output: 'x', cancelled: true, truncated: false }],
  ['bash-exit-code', { role: 'bashExecution', command: 'false', output: 'e', exitCode: 3, cancelled: false, truncated: false }],
  ['bash-truncated', { role: 'bashExecution', command: 'big', output: 'tail', exitCode: 0, cancelled: false, truncated: true, fullOutputPath: '/tmp/full.txt' }],
  ['bash-excluded', { role: 'bashExecution', command: 'secret', output: 'x', exitCode: 0, cancelled: false, truncated: false, excludeFromContext: true }],
  ['custom-string', { role: 'custom', customType: 'n', content: 'plain', display: true }],
  ['custom-blocks', { role: 'custom', customType: 'n', content: [text('p'), text('q')], display: true }],
  ['branch-summary', { role: 'branchSummary', summary: 'went elsewhere', fromId: 'e01' }],
  ['compaction-summary', { role: 'compactionSummary', summary: 'S', tokensBefore: 10 }],
].map(([id, message]) => { const llm = M.convertToLlm([{ ...message, timestamp: 1 }]).map(stripTs); return { id, message, llm, serialized: U.serializeConversation(llm) }; });

const fileFormat = [
  { read: [], modified: [] }, { read: ['a', 'b'], modified: [] }, { read: [], modified: ['m'] }, { read: ['a'], modified: ['m', 'n'] },
].map(r => ({ ...r, text: U.formatFileOperations(r.read, r.modified) }));
const fileLists = (() => {
  const ops = U.createFileOps();
  for (const p of ['b', 'a', 'c']) ops.read.add(p);
  ops.edited.add('c'); ops.written.add('z'); ops.written.add('a');
  return { read: [...ops.read], edited: [...ops.edited], written: [...ops.written], lists: U.computeFileLists(ops) };
})();

const output = { runtime: process.version, package: '0.85.1', authority, model: MODEL, constants, cases, failures, wireRows, optionRows,
  shouldCompactRows, usageRows, trailing, estimateShapes, checks, preSendRows, serialize, convertRows, fileFormat, fileLists };
const text0 = JSON.stringify(output, null, 2);
if (process.argv.includes('--check')) {
  const want = JSON.parse(await readFile('tools/compaction_oracle/compaction-reference.json', 'utf8'));
  assert.deepEqual(JSON.parse(text0), want);
  const copy = JSON.parse(await readFile('src/core/session/compaction_reference.json', 'utf8'));
  assert.deepEqual(copy, want);
  console.log(`compaction: actual Pi output matches (${cases.length} sessions, ${failures.length} failures, ${checks.length} auto-compaction checks, ${preSendRows.length} pre-send rows)`);
} else {
  console.log(text0);
}
