// Offline actual Pi/Node source oracle; no profile, persistence, child or network.
import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { pathToFileURL } from 'node:url';
const root = process.argv[2];
if (!root) throw new Error('explicit installed Pi root required');
const managerPath = `${root}/dist/core/session-manager.js`;
const { buildSessionContext } = await import(pathToFileURL(managerPath));
const pkg = JSON.parse(readFileSync(`${root}/package.json`, 'utf8'));
if (process.version !== 'v25.9.0' || pkg.version !== '0.85.1') throw new Error('unqualified runtime/package');
const unit = s => Array.from({length:s.length}, (_,i) => s.charCodeAt(i));
const inputs = [
  ['high-low', '\ud800', '\udc00'],
  ['low-high', '\udfff', '\udbff'],
  ['pair', '\ud800\udc00', '\ud83d\ude42'],
  ['mixed', 'A\ud800B\udc00C', '\ud800\ud800\udc00\udc00'],
  ['controls', '\u0000\n\r\t"\\', 'opaque:\ud800'],
  ['empty-signed', '', '[{"type":"reasoning.encrypted","data":"\ud800"}]'],
];
const header = {type:'session',version:3,id:'h0',timestamp:'2026-10-26T00:00:00.000Z',cwd:'C:/fixture'};
const rows = inputs.map(([id,text,signature]) => {
  const message = {role:'assistant',content:[{type:'thinking',thinking:text,thinkingSignature:signature},{type:'text',text:'answer'}],api:'openai-completions',provider:'fixture',model:'fixture',stopReason:'stop',timestamp:0};
  const entry = {type:'message',id:'a',parentId:null,timestamp:header.timestamp,message,opaque:{[signature]:text}};
  const raw = JSON.stringify(header)+'\n'+JSON.stringify(entry)+'\n';
  const parsed = raw.trimEnd().split('\n').map(line=>JSON.parse(line));
  const selected = buildSessionContext(parsed.slice(1),'a').messages;
  const block = selected[0].content[0];
  if (selected.length !== 1 || block.type !== 'thinking') throw new Error('actual Pi projection mismatch');
  return {id,textUnits:unit(block.thinking),signatureUnits:unit(block.thinkingSignature),rawBase64:Buffer.from(raw).toString('base64')};
});
console.log(JSON.stringify({runtime:process.version,package:pkg.version,authority:{path:managerPath,sha256:createHash('sha256').update(readFileSync(managerPath)).digest('hex')},rows}));
