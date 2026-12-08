// Offline actual Pi probe: no profile, persisted session, process or network.
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { readFile } from 'node:fs/promises';
import { pathToFileURL } from 'node:url';
import { resolve } from 'node:path';
const root = '.parity-notes/oracle/node_modules/@earendil-works/pi-coding-agent';
assert.equal(process.version, 'v25.9.0');
const pkg = JSON.parse(await readFile(`${root}/package.json`, 'utf8'));
assert.equal(pkg.version, '0.85.1');
const modules = ['session-manager.js', 'messages.js', 'compaction/compaction.js'];
const authority = [];
for (const module of modules) {
  const path = `${root}/dist/core/${module}`;
  authority.push({ path, sha256: createHash('sha256').update(await readFile(path)).digest('hex') });
}
const load = module => import(pathToFileURL(resolve(`${root}/dist/core/${module}`)));
const { buildSessionContext } = await load(modules[0]);
const { convertToLlm } = await load(modules[1]);
const { calculateContextTokens, estimateContextTokens } = await load(modules[2]);
function number(value) {
  if (typeof value !== 'number') return value === undefined ? { absent: true } : value;
  const bytes = Buffer.alloc(8);
  bytes.writeDoubleBE(value);
  return { text: String(value), f64: bytes.toString('hex'), integral: Number.isInteger(value) };
}
function entry(message) {
  return JSON.parse('{"type":"message","id":"a","parentId":null,"timestamp":"2026-10-26T00:00:00.000Z","message":' + message + '}');
}
const bash = ['0', '-0', '0.0', '-0.0', '0e0', '1', '1.0', '1e0', '1.2e1', '1.5', '1e300', '-1e300', '1e309', '5e-324', '1e-9999', 'null', undefined].map(lexeme => {
  const raw = '{"role":"bashExecution","command":"synthetic","output":"fixture","cancelled":false,"timestamp":0' + (lexeme === undefined ? '' : ',"exitCode":' + lexeme) + '}';
  const source = entry(raw);
  const context = buildSessionContext([source], 'a').messages;
  assert.equal(context.length, 1);
  const llm = convertToLlm(context);
  assert.equal(llm.length, 1);
  const text = llm[0].content[0].text;
  return { lexeme: lexeme ?? '<absent>', rawMessage: raw, parsed: number(context[0].exitCode), llmText: text, hasExitDiagnostic: text.includes('\n\nCommand exited with code ') };
});
const usage = ['12', '12.0', '1.2e1', '1.5', '1e300', '-0', '-1', '1e309', '9007199254740993', '9223372036854775807', '18446744073709551615', '18446744073709549568'].map(lexeme => {
  const raw = '{"role":"assistant","api":"openai-completions","provider":"fixture","model":"fixture","content":[{"type":"text","text":"answer"}],"stopReason":"stop","timestamp":0,"usage":{"input":' + lexeme + ',"output":' + lexeme + ',"cacheRead":' + lexeme + ',"cacheWrite":' + lexeme + ',"totalTokens":' + lexeme + '}}';
  const source = entry(raw);
  const context = buildSessionContext([source], 'a').messages;
  const llm = convertToLlm(context);
  const estimate = estimateContextTokens(context);
  return { lexeme, rawMessage: raw, retained: number(llm[0].usage.input), contextTokens: number(calculateContextTokens(llm[0].usage)), estimate: { tokens: number(estimate.tokens), usageTokens: number(estimate.usageTokens), lastUsageIndex: estimate.lastUsageIndex } };
});
console.log(JSON.stringify({ runtime: process.version, package: pkg.version, authority, bash, usage }, null, 2));
