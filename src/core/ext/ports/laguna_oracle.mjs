// X0a supplemental oracle: execute the unmodified installed Laguna factory/pure handler.
// Shared host behavior remains pinned to H0 by oracle_test.zig and run.sh --check.
import { readFileSync, writeFileSync, mkdirSync, rmSync } from 'node:fs';
import { createHash } from 'node:crypto';
import { resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
const sha = x => createHash('sha256').update(x).digest('hex');
if (process.argv.includes('--inspect')) {
  for (const group of ['host-order', 'host-err', 'host-mut']) {
    const data = JSON.parse(readFileSync(`tools/ext_oracle/reference/${group}.json`));
    for (const c of data.cases) {
      if (c.id.includes('before_provider_request') || c.id.startsWith('payload-') || c.id.includes('mode-sink') || c.id.includes('factory')) {
        console.log(JSON.stringify({group, id:c.id, input:c.input,
          trace:c.trace.filter(r => ['event','err'].includes(r.t) || (r.t==='handler' && r.event==='before_provider_request') || (r.t==='state' && ['L1.setup','scenario_end'].includes(r.operation)))}));
      }
    }
  }
  process.exit(0);
}
const dir = 'tools/ext_oracle/.sandbox/laguna-x0a';
mkdirSync(dir, {recursive:true});
// These are the only environment variables this plugin reads; no real profile is consulted.
delete process.env.PI_LAGUNA_TEMPERATURE;
delete process.env.PI_LAGUNA_TRACE_FILE;
const source = '.parity-notes/plugins/extensions/laguna-sampling.ts';
const {default: factory} = await import(pathToFileURL(resolve(source)).href);
let handler;
factory({on(kind, fn) { if (kind !== 'before_provider_request' || handler) throw Error('unexpected registration'); handler=fn; }});
const model = {provider:'laguna-lan', id:'laguna-s-2.1-int4'};
const cases = [];
const traceFile = `${dir}/trace.jsonl`;
async function add(id, payload, env={}, identity=model, trace='none') {
  delete process.env.PI_LAGUNA_TEMPERATURE;
  delete process.env.PI_LAGUNA_TRACE_FILE;
  if (env.temperature !== undefined) process.env.PI_LAGUNA_TEMPERATURE=env.temperature;
  if (trace !== 'none') process.env.PI_LAGUNA_TRACE_FILE=trace==='fail' ? `${dir}/missing-parent/trace.jsonl` : traceFile;
  rmSync(traceFile, {force:true});
  const original=structuredClone(payload);
  let result, error;
  try { result=await handler({type:'before_provider_request',payload}, {model:identity}); }
  catch(e) { error=e.message; }
  if (JSON.stringify(payload)!==JSON.stringify(original)) throw Error('Laguna mutated original');
  const record={id,input:{payload:original,model:identity??null,temperature:process.env.PI_LAGUNA_TEMPERATURE??null,trace},
    output:result===undefined?original:result, replaced:result!==undefined};
  if (error) record.error=error;
  if (trace==='ok' && !error && result!==undefined) record.traceLine=readFileSync(traceFile,'utf8');
  cases.push(record);
}
const base={model:model.id,messages:[],stream:true,max_tokens:16384};
await add('base',base);
for (const temp of ['', ' ', '\ufeff\u00a0', '0', '-0', '+0', '.5', '5.', '2', ' 1 ', '0x1', '0X2', '0o1', '0b10', '1e0', '2e-99999999','0e99999999', '-0e99999999','1.0000000000000001', '2.0000000000000001','1e-999999999', 'NaN', 'Infinity', '-Infinity', '+Infinity', '2.01','-0.01','true','false','1n','01n','0x','-0x1','+0x1','0b2','1_0','1e','.', '1 0','０','1\u0000']) await add(`temperature-${JSON.stringify(temp)}`,base,{temperature:temp});
for (const kwargs of [null,false,0,'str',[],['a',{nested:1}],{}, {enable_thinking:false,preserve_thinking:false,nested:{a:1}}, {'10':false,'2':2,'01':1,z:0,enable_thinking:false}]) await add(`kwargs-${JSON.stringify(kwargs)}`,{...base,chat_template_kwargs:kwargs});
for (const extra of [{},{max_tokens:null},{max_completion_tokens:0},{max_tokens:1,max_completion_tokens:null},{temperature:0,top_p:0,top_k:1,parallel_tool_calls:true},{tools:[]},{tools:[{},{}]},{tools:{length:10}},{chat_template_kwargs:[0,1]}]) await add(`extra-${JSON.stringify(extra)}`,{model:model.id,...extra},{},model,'ok');
for (const payload of [null,false,0,'x',[]]) await add(`payload-${JSON.stringify(payload)}`,payload,{temperature:'bad'},model,'ok');
for (const identity of [undefined, {provider:'other',id:model.id},{provider:model.provider,id:'other'},{provider:'LAGUNA-LAN',id:model.id}]) await add(`gate-${JSON.stringify(identity)}`,base,{temperature:'bad'},identity??null,'fail');
await add('trace-failed',base,{},model,'fail');
await add('bad-temp-before-trace',base,{temperature:'bad'},model,'fail');
const output=JSON.stringify({schema:'pz-laguna-oracle/v1',node:process.version,source,sourceSha256:sha(readFileSync(source)),caseCount:cases.length,cases},null,2)+'\n';
const path='src/core/ext/ports/laguna_reference.json';
if (process.argv.includes('--check')) {
  if (readFileSync(path,'utf8')!==output) throw Error('Laguna oracle differs');
} else writeFileSync(path,output);
console.log(`Laguna: ${cases.length} cases; sha256 ${sha(output)}`);
