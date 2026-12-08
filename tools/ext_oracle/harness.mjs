// Bootstrap imports only node builtins. run.sh sets synthetic process paths before ANY Pi import.
import assert from 'node:assert/strict';
import { readFileSync, writeFileSync, mkdirSync } from 'node:fs';
import { join } from 'node:path';
import { mock } from 'node:test';
import { base, sandbox, modules, piRoot, manifest, sha, Trace, installFactoryObserver } from './lib.mjs';

assert.equal(process.version, 'v25.9.0', 'Use .parity-notes/oracle/node, not the Node on PATH');
assert.ok(process.permission, 'Use sh tools/ext_oracle/run.sh (permissions required)');
assert.equal(process.permission.has('net'), false, 'Network must be denied');
assert.equal(process.permission.has('child'), false, 'Child processes must be denied');
assert.equal(process.env.HOME, join(sandbox, 'home'), 'Use the synthetic HOME launcher');
const keep = new Set(['HOME', 'USERPROFILE', 'APPDATA', 'LOCALAPPDATA', 'XDG_CONFIG_HOME', 'TEMP', 'TMPDIR', 'PI_CODING_AGENT_DIR', 'TZ', 'JITI_FS_CACHE', 'NO_COLOR', 'TERM']);
for (const key of Object.keys(process.env)) if (!keep.has(key)) delete process.env[key];
process.env.PATH = '';
let fetchAttempts = 0;
globalThis.fetch = async () => { fetchAttempts++; throw new Error('Oracle network disabled'); };
mock.timers.enable({ apis: ['setTimeout', 'Date'], now: Date.UTC(2026, 0, 2, 3, 4, 5) }); // setTimeout: retry backoff is ticked, never waited
const pkg = JSON.parse(readFileSync(join(piRoot, 'package.json'), 'utf8'));
assert.equal(pkg.version, '0.85.1');
installFactoryObserver();
const args = process.argv.slice(2);
const check = args.includes('--check');
const only = args.find(arg => arg.startsWith('--group='))?.slice(8);
assert.ok(args.every(a => a === '--check' || a.startsWith('--group=')), 'Usage: run.sh [--check] [--group=host-order]');
const { scenarios, negativeControl } = await import('./scenarios.mjs');
const groups = [...new Set(scenarios.map(s => s.group))];
if (only) assert.ok(groups.includes(only), `Unknown group ${only}`);

const packages = ['pi-coding-agent', 'pi-agent-core', 'pi-ai', 'pi-tui'];
const piFiles = packages.flatMap(name => {
  const packageRoot = join(name === 'pi-coding-agent' ? modules : join(piRoot, 'node_modules'), '@earendil-works', name);
  return [{ path: `${name}/package.json`, sha256: sha(readFileSync(join(packageRoot, 'package.json'))) },
    ...manifest(join(packageRoot, 'dist'), `${name}/dist/`)];
});
const provenance = {
  schema: 'pi-extension-oracle/provenance-v1', node: process.version,
  versions: { icu: process.versions.icu, cldr: process.versions.cldr, unicode: process.versions.unicode, tz: process.versions.tz },
  pi: { name: pkg.name, version: pkg.version,
    ownerDistManifestSha256: 'c1bd9d8de38500c6ac8c19049041cc3dd19feb76e1bb03261bc7c363066ca154',
    // The owner supplied the above install pin, not its serialization algorithm.
    // This independent manifest is verifiable here; it never descends into bundle/.
    nonBundleManifestSha256: sha(JSON.stringify(piFiles)), files: piFiles },
  fixtures: manifest(join(base, 'fixtures')),
  harness: ['harness.mjs', 'lib.mjs', 'scenarios.mjs', 'scenarios-x3.mjs', 'modes.mjs', 'run.sh', 'trace.schema.json'].map(path => ({ path, sha256: sha(readFileSync(join(base, path))) })),
  clock: '2026-01-02T03:04:05.000Z', network: 'fetch stub + Node permission deny',
  instrumentation: { factory: 'in-memory observer at loader.js:462; original files hashed; API proxy preserves return/promise identity', dispatch: 'real runner methods, observed only' },
};
const serialize = object => JSON.stringify(object, null, 2) + '\n';
const output = check ? join(base, '.actual') : join(base, 'reference');
mkdirSync(output, { recursive: true });
function compare(actual, expected, label) {
  actual = Buffer.from(actual); expected = Buffer.from(expected);
  if (actual.equals(expected)) return;
  let at = 0;
  while (at < actual.length && actual[at] === expected[at]) at++;
  throw new Error(`${label}: byte mismatch at ${at}; regenerated files are in tools/ext_oracle/.actual/`);
}
function save(name, text) {
  writeFileSync(join(output, name), text);
  if (check) compare(text, readFileSync(join(base, 'reference', name)), name);
}
const provenanceText = serialize(provenance);
save('provenance.json', provenanceText);
const index = { schema: 'pi-extension-oracle/index-v1', provenanceSha256: sha(provenanceText), groups: [] };
for (const group of groups) {
  if (only && group !== only) continue;
  const selected = scenarios.filter(s => s.group === group);
  const cases = [];
  for (const scenario of selected) {
    const trace = new Trace(scenario.id);
    trace.add('state', { operation: 'scenario_start', layer: scenario.layer, input: scenario.input });
    try { await scenario.run(trace); }
    catch (error) { throw new Error(`${group}/${scenario.id}: ${error.message}`, { cause: error }); }
    await trace.finish(); // Settle observed detached calls, then freeze; completed cases cannot be altered silently.
    cases.push({ id: scenario.id, layer: scenario.layer, input: trace.normalize(scenario.input), trace: trace.records });
  }
  const control = negativeControl(group, cases, compare); // The SAME byte comparator must reject a semantic deviation.
  const text = serialize({ schema: 'pi-extension-oracle/trace-v1', group,
    provenanceSha256: sha(provenanceText), caseCount: cases.length, negativeControl: control, cases });
  save(`${group}.json`, text);
  save(`${group}.sha256`, `${sha(text)}  ${group}.json\n`);
  index.groups.push({ group, cases: cases.length, sha256: sha(text) });
  console.log(`${check ? 'checked' : 'generated'} ${group}: ${cases.length} cases`);
}
assert.equal(fetchAttempts, 0, 'A scenario attempted a network fetch');
if (!only) save('index.json', serialize(index));
mock.timers.reset();
