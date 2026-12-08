import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { spawnSync } from 'node:child_process';
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, writeFileSync } from 'node:fs';
import { dirname, join, relative, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { createRequire } from 'node:module';

// The controller only reads the installed sources and writes owned fixture paths.
// All oracle evaluation runs in a separate, read-only, network-denied Node process.
const here = dirname(fileURLToPath(import.meta.url));
const root = resolve(here, '../..');
const check = process.argv.includes('--check');
assert.ok(process.argv.slice(2).every(arg => arg === '--check'), 'usage: generate.mjs [--check]');
assert.equal(process.version, 'v25.9.0', 'use .parity-notes/oracle/node');
const hash = bytes => createHash('sha256').update(bytes).digest('hex');
const piPackage = readFileSync(join(root, '.parity-notes/pi/pi-coding-agent/package.json'));
assert.equal(JSON.parse(piPackage).version, '0.85.1');
const sourcePaths = {
  'hn.ts': '.parity-notes/plugins/extensions/hn.ts',
  'reddit.ts': '.parity-notes/plugins/extensions/reddit.ts',
  'validation.js': '.parity-notes/pi/pi-ai/dist/utils/validation.js',
  'sanitize-unicode.js': '.parity-notes/pi/pi-ai/dist/utils/sanitize-unicode.js',
  'event-stream.js': '.parity-notes/pi/pi-ai/dist/utils/event-stream.js',
  'agent-loop.js': '.parity-notes/pi/pi-agent-core/dist/agent-loop.js',
  'stream-fn.js': '.parity-notes/pi/pi-agent-core/dist/stream-fn.js',
};
const pins = {
  'hn.ts': '4a8d8e09b5d3e261f4df840c38029f5417c0c444247ea626106f77c045fb7203',
  'reddit.ts': 'f086f6c26e420550c5e0573842752c33f42e0af6d236180baaa3904fea965880',
};
const sources = {};
const sourceBytes = {};
for (const [name, path] of Object.entries(sourcePaths)) {
  const bytes = readFileSync(join(root, path));
  sources[name] = { path, sha256: hash(bytes), bytes: bytes.length };
  sourceBytes[name] = bytes;
  if (pins[name]) assert.equal(sources[name].sha256, pins[name], `installed ${name} pin`);
}
const installedRequire = createRequire(join(root, '.parity-notes/oracle/node_modules', JSON.parse(piPackage).name, 'package.json'));
const typeboxEntry = installedRequire.resolve('typebox');
let typeboxRoot = dirname(typeboxEntry);
let packageBytes;
for (let depth = 0; depth < 8; depth++) {
  const path = join(typeboxRoot, 'package.json');
  if (existsSync(path)) {
    const bytes = readFileSync(path);
    if (JSON.parse(bytes).name === 'typebox') { packageBytes = bytes; break; }
  }
  typeboxRoot = dirname(typeboxRoot);
}
assert.ok(packageBytes, 'cannot identify installed Pi TypeBox package');
const typeboxPackage = JSON.parse(packageBytes);
assert.equal(typeboxPackage.version, '1.3.7');
function importTarget(value) {
  if (typeof value === 'string') return value;
  for (const condition of ['node', 'import', 'default']) {
    if (value?.[condition]) { const target = importTarget(value[condition]); if (target) return target; }
  }
  return undefined;
}
const imports = {};
const typebox = { version: typeboxPackage.version, package_sha256: hash(packageBytes), entrypoints: {} };
for (const [specifier, key] of [['typebox', '.'], ['typebox/compile', './compile'], ['typebox/value', './value']]) {
  const target = importTarget(typeboxPackage.exports[key]);
  assert.ok(target?.startsWith('./'), `TypeBox export ${key}`);
  imports[specifier] = join(typeboxRoot, target);
  typebox.entrypoints[specifier] = { path: target, sha256: hash(readFileSync(imports[specifier])) };
}
const scratch = mkdtempSync(join(here, '.scratch-'));
for (const [name, bytes] of Object.entries(sourceBytes)) writeFileSync(join(scratch, name), bytes);
for (const name of ['runtime.mjs', 'cases-reddit.mjs', 'cases-builtins.mjs', 'tui.mjs', 'pi-ai-surface.mjs']) {
  writeFileSync(join(scratch, name), readFileSync(join(here, name)));
}
writeFileSync(join(scratch, 'package.json'), '{"type":"module"}\n');
writeFileSync(join(scratch, 'config.json'), JSON.stringify({sources, imports, piVersion:'0.85.1', piPackageSha256:hash(piPackage), typeboxVersion:typeboxPackage.version, typebox}));
for (const name of [...Object.keys(sourceBytes), 'runtime.mjs', 'cases-reddit.mjs', 'cases-builtins.mjs', 'tui.mjs', 'pi-ai-surface.mjs', 'package.json', 'config.json']) chmodSync(join(scratch, name), 0o444);
const node = join(root, '.parity-notes/oracle/node');
const args = ['--permission', `--allow-fs-read=${scratch}`, `--allow-fs-read=${typeboxRoot}`, join(scratch, 'runtime.mjs')];
function evaluate(TZ, LANG) {
  const quote = value => `'${value.replaceAll("'", "'\\''")}'`;
  const result = spawnSync('sh', ['-c', [node,...args].map(quote).join(' ')], {cwd: root, env: {PATH:process.env.PATH, HOME:process.env.HOME, TZ, LANG, LC_ALL:LANG, NODE_NO_WARNINGS:'1'}, maxBuffer:64*1024*1024, timeout:180000});
  if (result.error) throw result.error;
  assert.equal(result.status, 0, `oracle ${TZ}/${LANG}: ${result.stderr.toString()}`);
  assert.equal(result.stderr.length, 0, `unexpected oracle stderr: ${result.stderr}`);
  return result.stdout;
}
const utc = evaluate('UTC', 'C');
const kiritimati = evaluate('Pacific/Kiritimati', 'de_DE');
assert.ok(utc.equals(kiritimati), 'timezone/locale outputs differ');
const output = JSON.parse(utc);
const outputs = {
  'src/core/tools/plugins/reddit_reference.json': output.reddit,
  'src/core/jsjson_reference.json': output.jsjson,
  'src/core/plugins/common/js_helpers_reference.json': output.helpers,
  'tools/p12_oracle/loop_probes.json': output.loops,
};
const manifest = {
  formatVersion:1, scope:'P12 S0 offline oracle; X1/T5 evidence only, not X2/T6 or host parity',
  provenance:output.reddit.provenance, seed:0x12c0ffee,
  determinism:{runs:[{TZ:'UTC',LANG:'C'},{TZ:'Pacific/Kiritimati',LANG:'de_DE'}], byteIdentical:true},
  transport:{networkPermission:false, fsWritePermission:false, childPermission:false, unmatched:0, redirect:'follow', redirectTransport:'not exercised by stub', origins:['https://www.reddit.com']},
  fixtures:{}, generator:{},
};
function publish(path, bytes) {
  assert.ok(bytes.length < 4*1024*1024, `${path}: ${bytes.length} exceeds 4 MiB`);
  if (check) {
    assert.ok(existsSync(join(root, path)), `missing generated fixture ${path}`);
    assert.ok(bytes.equals(readFileSync(join(root, path))), `stale generated fixture ${path}`);
  } else {
    mkdirSync(dirname(join(root, path)), {recursive:true});
    writeFileSync(join(root, path), bytes);
  }
}
for (const [path, data] of Object.entries(outputs)) {
  const bytes = Buffer.from(JSON.stringify(data)+'\n');
  manifest.fixtures[path] = {bytes:bytes.length, sha256:hash(bytes), counts:data.counts, exactFalseIds:data.cases.filter(c => c.exact === false).map(c => c.id)};
  publish(path, bytes);
}
const installedPath = 'src/core/tools/plugins/reddit_installed_source.txt';
manifest.fixtures[installedPath] = {bytes:sourceBytes['reddit.ts'].length, sha256:hash(sourceBytes['reddit.ts'])};
publish(installedPath, sourceBytes['reddit.ts']);
for (const name of ['generate.mjs','runtime.mjs','cases-reddit.mjs','cases-builtins.mjs','tui.mjs','pi-ai-surface.mjs']) {
  manifest.generator[name] = hash(readFileSync(join(here, name)));
}
publish('tools/p12_oracle/manifest.json', Buffer.from(JSON.stringify(manifest)+'\n'));
console.log(JSON.stringify({label:check?'p12-oracle-check':'p12-oracle-generate', check, byteIdentical:true, fixtures:Object.fromEntries(Object.entries(manifest.fixtures).map(([path, entry])=>[path,{bytes:entry.bytes,total:entry.counts?.total}])), scratch:relative(root,scratch)}));
