// Pi 0.85.1 / pi-apply-patch 0.1.1, synthetic inputs only. See README.md.
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from 'node:fs';
import { registerHooks } from 'node:module';
import { homedir } from 'node:os';
import { dirname, join, relative, resolve, sep } from 'node:path';
import { spawnSync } from 'node:child_process';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { assertSourcePath } from './source_path.mjs';

const here = dirname(fileURLToPath(import.meta.url));
const root = resolve(here, '../..');
const refs = join(root, 'src/core/ext/p22_reference');
// The supplied read-only context may be symlinked. Resolve only these declared context
// aliases for Node's permission model; serialize the logical worktree-relative names.
const contexts = ['.parity-notes/oracle/node_modules', '.parity-notes/plugins'].map(name =>
  ({ name, path: realpathSync(join(root, name)) }));
const sha = bytes => createHash('sha256').update(bytes).digest('hex');
const args = new Set(process.argv.slice(2));
assert.ok([...args].every(a => ['--check', '--write', '--worker', '--negative-control'].includes(a)));
assert.notEqual(args.has('--check'), args.has('--write'), 'choose --check or --write');
assert.ok(!args.has('--negative-control') || args.has('--check'));

// Run exactly this Node executable. No network/child-process authority in the worker.
// All writable state is in a fresh, owned directory INSIDE the worktree, never the owner's home.
if (!args.has('--worker')) {
  assert.equal(process.versions.node, '25.9.0', 'use .parity-notes/oracle/node');
  mkdirSync(join(root, '.pz-runs'), { recursive: true });
  if (args.has('--write')) mkdirSync(refs, { recursive: true });
  const sandbox = mkdtempSync(join(root, '.pz-runs/p22-oracle-'));
  const home = join(sandbox, 'home');
  mkdirSync(home);
  const env = { ...process.env, HOME: home, USERPROFILE: home, APPDATA: join(home, 'appdata'),
    XDG_CONFIG_HOME: join(home, 'config'), XDG_CACHE_HOME: join(home, 'cache'),
    PI_CODING_AGENT_DIR: join(home, 'isolated'), TEMP: sandbox, TMP: sandbox, TMPDIR: sandbox,
    JITI_FS_CACHE: 'false', P22_SANDBOX: sandbox };
  delete env.NODE_OPTIONS;
  const permissions = ['--permission', `--allow-fs-read=${root}`, ...contexts.map(c => `--allow-fs-read=${c.path}`), `--allow-fs-write=${sandbox}`];
  if (args.has('--write')) permissions.push(`--allow-fs-write=${refs}`);
  try {
    const result = spawnSync(process.execPath, [...permissions, fileURLToPath(import.meta.url), ...args, '--worker'],
      { env, cwd: root, encoding: 'utf8', maxBuffer: 4 * 1024 * 1024 });
    if (result.error) throw result.error;
    process.stdout.write(result.stdout);
    process.stderr.write(result.stderr);
    process.exitCode = result.status ?? 1;
  } finally {
    rmSync(sandbox, { recursive: true });
  }
} else {
  const sandbox = process.env.P22_SANDBOX;
  assert.ok(sandbox && sandbox.startsWith(join(root, '.pz-runs') + sep));
  assert.equal(homedir(), join(sandbox, 'home'));
  const cfgPath = join(homedir(), '.pi/agent/pi-apply-patch.json');
  mkdirSync(dirname(cfgPath), { recursive: true });
  const sourceMap = new Map();
  const source = path => {
    assertSourcePath(path);
    const alias = contexts.find(c => path.startsWith(c.path + sep));
    const name = alias ? join(alias.name, relative(alias.path, path)) : relative(root, path);
    assert.ok(!name.startsWith('..'), 'dependency escaped declared context');
    sourceMap.set(name.split(sep).join('/'), sha(readFileSync(path)));
  };
  // Hash every native-loaded dependency, including every Pi module used by the real loader.
  // jiti reads TS itself, so all seven transitive installed plugin sources are pinned below too.
  registerHooks({ load(url, context, next) {
    if (url.startsWith('file:')) source(fileURLToPath(url));
    return next(url, context);
  } });
  const piRoot = join(root, '.parity-notes/oracle/node_modules/@earendil-works/pi-coding-agent');
  const load = async path => import(pathToFileURL(join(piRoot, 'dist', path)).href);
  const { loadExtensions, createExtensionRuntime } = await load('core/extensions/loader.js');
  const { createEventBus } = await load('core/event-bus.js');
  const eventBus = createEventBus();
  let gate;
  eventBus.on('p22:gate', value => { gate = value; });
  const runtime = createExtensionRuntime();
  let active = [];
  const calls = [];
  runtime.getActiveTools = () => [...active];
  runtime.setActiveTools = names => { calls.push([...names]); active = [...names]; };
  const apRoot = join(root, '.parity-notes/plugins/npm/pi-apply-patch');
  const loaded = await loadExtensions([join(apRoot, 'src/index.ts'), join(here, 'probe.ts')], sandbox, eventBus, runtime);
  assert.deepEqual(loaded.errors, []);
  assert.ok(gate, 'probe did not receive installed gate exports');
  const extension = loaded.extensions[0];
  const registered = [...extension.tools.values()].map(t => t.definition);
  assert.equal(registered.length, 1);
  assert.deepEqual([...extension.handlers.keys()], ['session_start', 'model_select', 'tool_call', 'session_shutdown']);
  const emit = async (name, event, model = null) => {
    const results = [];
    for (const handler of extension.handlers.get(name) ?? []) results.push(await handler(event, { model, cwd: sandbox, hasUI: false }));
    return results[0];
  };
  function putConfig(input) {
    if (existsSync(cfgPath)) rmSync(cfgPath, { recursive: true });
    if (input.kind === 'directory') mkdirSync(cfgPath);
    if (input.kind === 'bytes') writeFileSync(cfgPath, input.text);
    if (input.kind === 'hex') writeFileSync(cfgPath, Buffer.from(input.hex, 'hex'));
    if (input.kind === 'megabyte') writeFileSync(cfgPath, '{"mode":"off"}' + ' '.repeat(1024 * 1024 - 14));
    gate.resetConfigCache();
  }
  const jsonConfig = value => ({ kind: 'bytes', text: JSON.stringify(value) });
  const record = (name, input, output) => ({ name, input, expected: JSON.stringify(output) });
  const configState = config => ({ mode: config.mode,
    patterns: config.gptIdPatterns.map(p => ({ source: p.source, flags: p.flags })),
    usedDefaults: config.gptIdPatterns === gate.DEFAULT_GPT_ID_PATTERNS });
  const groups = {};
  const cfg = [
    ['absent', { kind: 'absent' }], ['empty', { kind: 'bytes', text: '' }],
    ['whitespace', { kind: 'bytes', text: ' \t\r\n' }], ['object', jsonConfig({})],
    ['null', jsonConfig(null)], ['number', jsonConfig(5)], ['array', jsonConfig([])], ['string', jsonConfig('s')],
    ['invalid', { kind: 'bytes', text: '{' }], ['bom', { kind: 'bytes', text: '\uFEFF{"mode":"off"}' }],
    ['trailing-comma', { kind: 'bytes', text: '{"mode":"off",}' }],
    ['duplicate-keys', { kind: 'bytes', text: '{"mode":"off","mode":"on"}' }],
    ['directory', { kind: 'directory' }], ['one-MiB', { kind: 'megabyte' }],
    ...['auto', 'on', 'off', 'ON', 1, null].map(mode => [`mode-${mode}`, jsonConfig({ mode })]),
    ...[undefined, [], null, 's', {}, ['^claude'], ['('], [1, null, '^glm', '(']].map((patterns, i) =>
      [`patterns-${i}`, jsonConfig(patterns === undefined ? { mode: 'auto' } : { gptIdPatterns: patterns })]),
  ];
  groups['AP-cfg'] = cfg.map(([name, input]) => { putConfig(input); return record(name, input, configState(gate.loadConfig())); });
  // Supplemental regression: readFileSync('utf8') REPLACES bad bytes. An ignored field
  // must not discard a valid explicit mode. Keep the five specified groups at 605 cases.
  const utf8 = [
    ['invalid-byte-in-ignored-field', '7b226d6f6465223a226f6666222c2278223a22ff227d'],
    ['incomplete-in-ignored-field', '7b226d6f6465223a226f6666222c2278223a22e282227d'],
    ['overlong-in-ignored-field', '7b226d6f6465223a226f6666222c2278223a22c0af227d'],
    ['surrogate-bytes-in-ignored-field', '7b226d6f6465223a226f6666222c2278223a22eda080227d'],
    ['invalid-byte-outside-json', 'ff7b226d6f6465223a226f6666227d'],
    ['invalid-byte-in-mode', '7b226d6f6465223a226fff6666227d'],
  ];
  groups['AP-utf8'] = utf8.map(([name, hex]) => {
    const input = { kind: 'hex', hex };
    putConfig(input);
    return record(name, input, configState(gate.loadConfig()));
  });
  const model = (id, api = 'openai-completions', provider = 'synthetic') => ({ id, api, provider });
  const models = [
    null, {}, model(''), model('gpt'), model('GPT-5'), model('gptx'), model('gPt-4.1'), model('gpt-4o'),
    model('o1'), model('O3'), model('o4-mini'), model('o9x'), model('o'), model('o-model'), model('omega1'),
    model('o\u0661'), model('router/gpt-6'), model('openai/gpt-5'), model('azure/gpt-5'), model('claude-sonnet-4'),
    model('Claude'), model('gemini-2.5-pro'), model('glm-4.6'), model('codex-mini-latest'),
    model('codex-mini-latest', 'openai-codex-responses'), model('', 'openai-codex-responses'),
    { api: 'openai-codex-responses' }, model('claude', 'openai-codex-responses'), model(' gpt-5'),
    model('Gpt'), model('o0'), model('O9Z'), model('GPT'), model('gpt\nnext'),
    model('not-gpt', 'openai-responses', 'openai'), model('gpt-5', 'anthropic-messages', 'not-openai'),
  ];
  const patternSets = [null, ['^claude'], ['^GPT']];
  groups['AP-pred'] = [];
  for (let p = 0; p < patternSets.length; p++) for (let m = 0; m < models.length; m++) {
    const input = { model: models[m], patterns: patternSets[p] };
    const patterns = input.patterns === null ? gate.DEFAULT_GPT_ID_PATTERNS : input.patterns.map(s => new RegExp(s));
    groups['AP-pred'].push(record(`p${p}-m${m}`, input, gate.isGptModel(input.model, patterns)));
  }
  const gateModels = [null, model(''), model('gpt-5'), model('GPT'), model('o1'), model('O4-mini'),
    model('claude-sonnet-4'), model('glm-4.6'), model('router/gpt-5'), model('o-model'),
    model('codex-mini-latest'), model('', 'openai-codex-responses')];
  const sets = [
    ['read', 'bash', 'edit', 'write'], ['read', 'bash', 'edit', 'write', 'apply_patch', 'todo_write', 'todo_read', 'web_fetch'],
    ['read', 'bash'], ['apply_patch'], [], ['read', 'read', 'edit', 'edit', 'write', 'apply_patch', 'apply_patch'],
    ['alien', 'Ω', '😀', '\uE000', 'read', 'edit'], ['edit'],
  ];
  const full = ['read', 'bash', 'edit', 'write', 'apply_patch', 'todo_write', 'todo_read', 'web_fetch', 'grep', 'find', 'ls'];
  const registries = [full, full.filter(n => !['edit', 'write'].includes(n)), full.filter(n => n !== 'apply_patch')];
  groups['AP-gate'] = [];
  groups['AP-veto'] = [];
  for (let m = 0; m < gateModels.length; m++) for (const mode of ['auto', 'on', 'off']) {
    putConfig(jsonConfig({ mode }));
    for (let s = 0; s < sets.length; s++) {
      const input = { model: gateModels[m], mode, current: sets[s] };
      const next = gate.desiredActiveTools(input.model, input.current);
      const final = registries.map(registry => next === null ? input.current : next.filter(n => registry.includes(n)));
      groups['AP-gate'].push(record(`m${m}-${mode}-s${s}`, input, { next, final }));
    }
    // Use the REAL registered handler (not a reimplementation of the veto).
    // session_start invalidates the factory instance's separate jiti config cache.
    await emit('session_start', { type: 'session_start', reason: 'startup' }, gateModels[m]);
    for (const toolName of ['edit', 'write', 'apply_patch', 'read', 'bash']) {
      const input = { model: gateModels[m], mode, toolName };
      const result = await emit('tool_call', { type: 'tool_call', toolName, input: {}, toolCallId: 'synthetic' }, input.model);
      groups['AP-veto'].push(record(`m${m}-${mode}-${toolName}`, input, result ?? null));
    }
  }
  const tool = registered[0];
  const definition = { name: tool.name, label: tool.label, description: tool.description,
    descriptionSha256: sha(tool.description), promptSnippet: tool.promptSnippet,
    promptGuidelines: tool.promptGuidelines, parameters: tool.parameters };
  groups['AP-def'] = [record('registered-definition', {}, definition)];

  // Mandatory negative controls and cache/reset/lifecycle proofs use real code.
  putConfig(jsonConfig({ mode: 'off' }));
  assert.equal(gate.loadConfig().mode, 'off');
  writeFileSync(cfgPath, '{"mode":"on"}');
  assert.equal(gate.loadConfig().mode, 'off');
  gate.resetConfigCache();
  assert.equal(gate.loadConfig().mode, 'on');
  assert.equal(gate.shouldBlockEditWrite(null), true);
  assert.notEqual(groups['AP-pred'][3].expected, JSON.stringify(false));
  assert.ok(groups['AP-veto'].some(c => c.expected.includes('*** Begin Patch')));
  assert.ok(groups['AP-gate'].some(c => JSON.parse(c.expected).next === null));
  await emit('session_shutdown', { type: 'session_shutdown' });

  for (const name of ['index.ts', 'gate.ts', 'tool.ts', 'prompt.ts', 'parse.ts', 'runner.ts', 'engine.ts']) source(join(apRoot, 'src', name));
  source(join(apRoot, 'package.json'));
  for (const name of ['probe.ts', 'ap_oracle.mjs', 'source_path.mjs']) source(join(here, name));
  const manifest = { node: process.versions.node, pi: '0.85.1', plugin: '0.1.1',
    sources: Object.fromEntries([...sourceMap].sort(([a], [b]) => a.localeCompare(b, 'en'))),
    references: {} };
  const counts = { 'AP-cfg': 28, 'AP-pred': 108, 'AP-gate': 288, 'AP-veto': 180, 'AP-def': 1, 'AP-utf8': 6 };
  const outputs = new Map();
  for (const [group, cases] of Object.entries(groups)) {
    assert.equal(cases.length, counts[group]);
    // Normalize before serialization or ANY layout/width/padding operation (none is used here).
    const bytes = `{\n  "group":${JSON.stringify(group)},\n  "count":${cases.length},\n  "cases":[\n${cases.map(c => '    ' + JSON.stringify(c)).join(',\n')}\n  ]\n}\n`;
    assert.ok(!bytes.includes(root) && !bytes.includes(sandbox), 'absolute path leaked');
    const file = `${group}.json`;
    outputs.set(file, bytes);
    manifest.references[file] = { count: cases.length, sha256: sha(bytes) };
  }
  outputs.set('apply_patch_description.txt', tool.description);
  manifest.references['apply_patch_description.txt'] = { sha256: sha(tool.description) };
  outputs.set('manifest.json', JSON.stringify(manifest, null, 2) + '\n');
  if (args.has('--negative-control')) outputs.set('AP-pred.json', outputs.get('AP-pred.json').replace('"expected":"false"', '"expected":"true"'));
  let failed = 0;
  if (args.has('--write')) mkdirSync(refs, { recursive: true });
  for (const [file, bytes] of outputs) {
    if (args.has('--write')) writeFileSync(join(refs, file), bytes);
    else if (!readFileSync(join(refs, file)).equals(Buffer.from(bytes))) { failed++; console.error(`FAIL ${file}: bytes differ`); }
  }
  for (const [group, count] of Object.entries(counts)) console.log(`${group}: ${count} cases`);
  console.log(`${args.has('--write') ? 'WRITE' : 'CHECK'}: ${outputs.size - failed} pass, ${failed} fail, 0 skip; 611 cases (605 required + 6 UTF-8)`);
  if (failed) process.exitCode = 1;
}
