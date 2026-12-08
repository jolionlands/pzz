// H0c offline numeric/header probe. Actual installed Pi; no profile or network.
import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
const root = resolve('.parity-notes/oracle/node_modules/@earendil-works/pi-coding-agent');
const manager = `${root}/dist/core/session-manager.js`;
const { migrateSessionEntries, buildSessionContext } = await import(pathToFileURL(manager));
const pkg = JSON.parse(readFileSync(`${root}/package.json`, 'utf8'));
if (process.version !== 'v25.9.0' || pkg.version !== '0.85.1') throw new Error('unqualified runtime/package');
const headers = [
  '{"type":"session","version":3,"id":"s"}',
  '{ "type":"session", "version":3, "id":"s", "timestamp":"t", "cwd":"c", "parentSession":null }',
  '{"type":"session","version":3.0,"id":"s"}',
  '{"type":"session","version":3e0,"id":"s"}',
].map(raw => {
  const entries = [JSON.parse(raw)];
  migrateSessionEntries(entries);
  return { raw, header: entries[0] };
});
const migrations = ['2.0', '2e0'].map(index => {
  const raw = '{"type":"session","version":1e0,"id":"s"}\n' +
    '{"type":"message","message":{"role":"user","content":"discard"}}\n' +
    '{"type":"message","message":{"role":"user","content":"keep"}}\n' +
    `{"type":"compaction","summary":"summary","firstKeptEntryIndex":${index},"tokensBefore":12.0}\n`;
  const entries = raw.trimEnd().split('\n').map(line => JSON.parse(line));
  migrateSessionEntries(entries);
  const compaction = entries.at(-1);
  return {
    raw,
    version: entries[0].version,
    keptEntryOrdinal: entries.findIndex(e => e.id === compaction.firstKeptEntryId),
    hasIndex: Object.hasOwn(compaction, 'firstKeptEntryIndex'),
    tokensBefore: compaction.tokensBefore,
    messages: buildSessionContext(entries.slice(1), compaction.id).messages,
  };
});
const numbers = ['2.0', '2e0', '2.5', '-2.0', '1e300', '9007199254740993', '9223372036854775807', '1e-400'].map(raw => {
  const value = JSON.parse(raw);
  return { raw, value, integral: Number.isInteger(value) };
});
// Message timestamps in Pi's derived compaction summaries are not deterministic
// for a missing timestamp. Inputs above therefore supply no assertion on them.
for (const row of migrations) for (const message of row.messages) delete message.timestamp;
const output = JSON.stringify({ runtime: process.version, package: pkg.version,
  authority: { path: '.parity-notes/oracle/node_modules/@earendil-works/pi-coding-agent/dist/core/session-manager.js',
    sha256: createHash('sha256').update(readFileSync(manager)).digest('hex') }, headers, migrations, numbers }, null, 2) + '\n';
if (process.argv.includes('--check')) {
  if (output !== readFileSync(new URL('./h0c-session-reference.json', import.meta.url), 'utf8')) throw new Error('H0c oracle differs');
  console.log('H0c oracle matches captured output');
} else {
  process.stdout.write(output);
}
