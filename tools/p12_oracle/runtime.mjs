import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { createHash } from 'node:crypto';
import { registerHooks } from 'node:module';
import { pathToFileURL } from 'node:url';
import { NOW, GROUPS, redditCases } from './cases-reddit.mjs';
import { jsonCases, helperCases, jsonGroups, helperGroups, jsonSemantics, seed } from './cases-builtins.mjs';

// Executed only by generate.mjs inside Node's deny-by-default permission model.
const config = JSON.parse(readFileSync(new URL('./config.json', import.meta.url), 'utf8'));
assert.equal(process.version, 'v25.9.0');
assert.equal(process.permission.has('net'), false);
assert.equal(process.permission.has('fs.write'), false);
assert.equal(process.permission.has('child'), false);
for (const [name, pin] of Object.entries(config.sources)) {
  const bytes = readFileSync(new URL(`./${name}`, import.meta.url));
  assert.equal(createHash('sha256').update(bytes).digest('hex'), pin.sha256, `scratch source ${name}`);
}
registerHooks({resolve(specifier, context, nextResolve) {
  if (config.imports[specifier]) return {url:pathToFileURL(config.imports[specifier]).href, shortCircuit:true};
  if (specifier === '@mariozechner/pi-tui') return {url:new URL('./tui.mjs',import.meta.url).href,shortCircuit:true};
  if (specifier === '@earendil-works/pi-ai') return {url:new URL('./pi-ai-surface.mjs',import.meta.url).href,shortCircuit:true};
  return nextResolve(specifier,context);
}});
const originalNow = Date.now;
let clockCalls = 0;
let clock = 'fixed';
Date.now = () => NOW + (clock === 'step' ? clockCalls++ * 1500 : (clockCalls++,0));
const tools = [];
const hnTools = [];
await (await import('./reddit.ts')).default({registerTool:tool=>tools.push(tool)});
await (await import('./hn.ts')).default({registerTool:tool=>hnTools.push(tool)});
assert.equal(tools.length,1);
assert.equal(hnTools.length,1);
let tool = tools[0];
const { validateToolArguments } = await import('./validation.js');
const { sanitizeSurrogates } = await import('./sanitize-unicode.js');
const { runAgentLoop } = await import('./agent-loop.js');

let UA = 'pi-coding-agent/reddit (+https://github.com/badlogic/pi-mono)';
const errorRecord = error => ({name:error?.name ?? 'Error',message:error?.message ?? String(error)});
const hasLone = value => typeof value === 'string' ? /[\uD800-\uDBFF](?![\uDC00-\uDFFF])|(?<![\uD800-\uDBFF])[\uDC00-\uDFFF]/u.test(value) : value && typeof value === 'object' ? Object.entries(value).some(([key,item])=>hasLone(key)||hasLone(item)) : false;
function safeField(object,key,value) {
  if (hasLone(value)) object[`${key}_json`] = JSON.stringify(value);
  else object[key] = value;
}
function sanitize(value) {
  if (typeof value === 'string') return sanitizeSurrogates(value);
  if (Array.isArray(value)) return value.map(sanitize);
  if (value && typeof value === 'object') return Object.fromEntries(Object.entries(value).map(([key,item])=>[sanitizeSurrogates(key),sanitize(item)]));
  return value;
}
const theme = {fg:(name,text)=>`<${name}>${text}</${name}>`,bold:text=>`<bold>${text}</bold>`};
function render(method,...args) {
  try { return {value:tool[method](...args)}; }
  catch (error) { return {error:errorRecord(error)}; }
}
function makeSignal(kind) {
  if (kind === 'none') return {signal:undefined,abort() {assert.fail('cannot abort absent signal');}};
  const controller = new AbortController();
  if (kind === 'aborted') controller.abort();
  return {signal:controller.signal,abort:()=>controller.abort()};
}
function installFetch(spec,control) {
  const {signal} = control;
  const requests = [];
  const guardErrors = [];
  const rules = spec.plan ?? [{href:spec.expectedUrl,replies:spec.responses}];
  const consumed = rules.map(()=>0);
  const abortAfter = spec.abortAfterFetches ?? spec.signal?.abortAfterFetches;
  const fail = message => { guardErrors.push(message); throw new TypeError('fetch failed'); };
  globalThis.fetch = async (input,init = {}) => {
    const req = new Request(input,init);
    const url = input instanceof URL ? input.href : input instanceof Request ? input.url : String(input);
    const headersExact = Object.entries(init.headers ?? {});
    const capture = {inputType:input instanceof URL?'URL':input instanceof Request?'Request':typeof input,url,requestHref:req.url,headersExact,method:req.method,redirect:req.redirect,signalPresent:init.signal !== undefined,signalAborted:!!init.signal?.aborted,rule:0,bodyReads:[]};
    requests.push(capture);
    const rule = rules.findIndex(rule=>rule.href === url && rule.href === req.url);
    capture.rule = rule;
    if (rule < 0) {capture.unmatched=true;return fail(`${spec.id}: unmatched fetch ${url}`);}
    if (!['https://hn.algolia.com','https://hacker-news.firebaseio.com','https://www.reddit.com'].includes(req.url && new URL(req.url).origin)) return fail(`${spec.id}: unexpected origin`);
    if (req.method !== 'GET' || req.redirect !== 'follow') return fail(`${spec.id}: unexpected method/redirect`);
    if (JSON.stringify(headersExact) !== JSON.stringify([['User-Agent',UA],['Accept','application/json']])) return fail(`${spec.id}: unexpected headers`);
    if (init.signal !== signal) return fail(`${spec.id}: signal not forwarded`);
    const replies = rules[rule].replies;
    capture.reply = Math.min(consumed[rule]++,replies.length-1);
    const reply = replies[capture.reply];
    if (!reply) return fail(`${spec.id}: empty response queue`);
    try {
      if (reply.abortHonor !== false && signal?.aborted) throw signal.reason;
      if (reply.reject) { const error = new Error(reply.reject.message); error.name=reply.reject.name; throw error; }
      let body = reply.bytes ? Uint8Array.from(reply.bytes) : Object.hasOwn(reply,'json') ? JSON.stringify(reply.json) : reply.text ?? '';
      const status = reply.status ?? 200;
      // Fetch forbids bodies for these statuses. A body failure is modeled on an
      // actual ReadableStream, not by replacing Response.json/text behavior.
      if ([204,205,304].includes(status)) body = null;
      else if (reply.bodyError) body = new ReadableStream({start(controller) {controller.error(new TypeError(reply.bodyError));}});
      const response = new Response(body,{status,headers:reply.headers});
      for (const method of ['json','text']) {
        const native = response[method].bind(response);
        response[method] = async () => { capture.bodyReads.push(method); return native(); };
      }
      return response;
    } finally {
      if (requests.length === abortAfter) control.abort();
    }
  };
  return {requests,verify() { assert.deepEqual(guardErrors,[],guardErrors.join('\n')); }};
}
function validationFor(spec) {
  try { return {ok:true,value:validateToolArguments(tool,{id:spec.id,name:tool.name,arguments:spec.params})}; }
  catch (error) { return {ok:false,error:errorRecord(error)}; }
}
function wireReply(response) {
  const copy={...response};
  if (Object.hasOwn(copy,'json')) {copy.text=JSON.stringify(copy.json);delete copy.json;}
  return copy;
}
function textRecord(text) {
  const lonePositions=[];
  for (let i=0;i<text.length;i++) {
    const unit=text.charCodeAt(i);
    if (unit>=0xd800 && unit<=0xdbff) {
      const low=text.charCodeAt(i+1);
      if (low>=0xdc00 && low<=0xdfff) i++; else lonePositions.push(i);
    } else if (unit>=0xdc00 && unit<=0xdfff) lonePositions.push(i);
  }
  const sanitized=sanitizeSurrogates(text);
  const record={utf16Length:text.length,lonePositions};
  if (text.length<=2048) {safeField(record,'text',text);record.sanitized=sanitized;}
  else {record.cleanLength=sanitized.length;record.cleanSha256=createHash('sha256').update(sanitized).digest('hex');}
  return record;
}
async function executeCase(spec) {
  clock=spec.clock ?? 'fixed'; clockCalls=0;
  const control=makeSignal(spec.signal);
  const {signal}=control;
  const transport=installFetch(spec,control);
  const validation=validationFor(spec);
  const record={id:spec.id,group:spec.group};
  safeField(record,'params',spec.params);
  // JSON wire is source text, never an outer fixture value with lone surrogates.
  if (spec.plan) record.plan=spec.plan.map(rule=>({href:rule.href,replies:rule.replies.map(wireReply)}));
  else {
    record.responses=spec.responses.map(wireReply);
    record.expectedUrl=spec.expectedUrl;
  }
  record.signal=spec.signal;
  if (spec.abortAfterFetches !== undefined) record.abortAfterFetches=spec.abortAfterFetches;
  record.direct=spec.direct ?? false;
  record.exact=spec.exact;
  record.clock={epoch_ms:NOW,step_ms:clock==='step'?1500:0};
  safeField(record,'validation',validation);
  let result;
  if (validation.ok || spec.direct) {
    try {result=await tool.execute(spec.id,spec.direct?spec.params:validation.value,signal);safeField(record,'result',result);}
    catch (error) {record.thrown=errorRecord(error);}
  }
  transport.verify();
  record.clockCalls=clockCalls;
  record.requests=transport.requests;
  if (result) {
    record.sanitized=sanitize(result);
    record.isError=!!result.isError;
    // Exact=false relaxes only implementation-specific JS error diagnostics;
    // successful results and all non-error fields remain exact in replay.
    if (!spec.exact && result.isError) record.errorPrefix=`reddit ${spec.params.action} failed: `;
  }
  safeField(record,'renderCall',render('renderCall',spec.params,theme));
  if (result) {
    safeField(record,'renderResult',{
      collapsed:render('renderResult',result,{expanded:false},theme),
      expanded:render('renderResult',result,{expanded:true},theme),
    });
  }
  if (spec.renderProbe) safeField(record,'renderProbe',{input:spec.renderProbe,collapsed:render('renderResult',spec.renderProbe,{expanded:false},theme),expanded:render('renderResult',spec.renderProbe,{expanded:true},theme)});
  return record;
}
async function loopProbe(spec) {
  const control=makeSignal(spec.signal);
  const {signal}=control;
  const transport=installFetch(spec,control);
  clock='fixed';clockCalls=0;
  const events=[];
  let streamCalls=0;
  let executeCalls=0;
  const usage={input:0,output:0,cacheRead:0,cacheWrite:0,totalTokens:0,cost:{input:0,output:0,cacheRead:0,cacheWrite:0,total:0}};
  const model={id:'offline-fixture',name:'offline-fixture',api:'offline-fixture',provider:'offline-fixture'};
  const streamFn=async()=>{
    const first=streamCalls++===0;
    assert.ok(streamCalls<=2,'synthetic stream must terminate');
    const message={role:'assistant',content:first?[{type:'toolCall',id:spec.id,name:'reddit',arguments:spec.params}]:[{type:'text',text:'done'}],api:model.api,provider:model.provider,model:model.id,usage,stopReason:first?'toolUse':'stop',timestamp:NOW};
    return {async *[Symbol.asyncIterator](){yield {type:'done',reason:message.stopReason,message};},async result(){return message;}};
  };
  const wrapped={...tool,async execute(...args) {executeCalls++;return tool.execute(...args);}};
  const messages=await runAgentLoop([{role:'user',content:'offline probe',timestamp:NOW}],{systemPrompt:'offline',messages:[],tools:[wrapped]},{model,convertToLlm:messages=>messages,toolExecution:'sequential'},event=>events.push(structuredClone(event)),signal,streamFn);
  transport.verify();
  const ends=events.filter(event=>event.type==='tool_execution_end');
  assert.equal(ends.length,1);
  const hostMessage=messages.find(message=>message.role==='toolResult');
  assert.ok(hostMessage);
  const expectedHostError=spec.signal==='aborted'||!validationFor(spec).ok;
  assert.equal(ends[0].isError,expectedHostError);
  assert.equal(hostMessage.isError,expectedHostError);
  const record={id:spec.id,group:'loop-probe',scope:'X1/T5 only; not X2/T6',executeCalls,streamCalls,requests:transport.requests,events,messages,isErrorLoop:hostMessage.isError};
  if (executeCalls) record.isErrorDirect=!!ends[0].result.isError;
  return record;
}
const specs=redditCases();
const cases=[];
for (const spec of specs) cases.push(await executeCase(spec));
const loops=[];
for (const spec of specs.filter(spec=>spec.loop)) loops.push(await loopProbe(spec));
Date.now=originalNow;
const counts = records => ({total:records.length,groups:records.reduce((groups,record)=>(groups[record.group]=(groups[record.group]??0)+1,groups),{})});
assert.deepEqual(counts(cases),{total:807,groups:GROUPS});
const json=await jsonCases();
const helpers=await helperCases();
assert.deepEqual(counts(json),{total:1200,groups:jsonGroups});
assert.deepEqual(counts(helpers),{total:440,groups:helperGroups});
assert.deepEqual(counts(loops),{total:8,groups:{'loop-probe':8}});
assert.deepEqual(cases.filter(c=>c.group==='stepclock').map(c=>c.clockCalls),[1,1,2,2,3,3,5,5,10,10]);
assert.deepEqual(Object.keys(tool),['name','label','description','parameters','execute','renderCall','renderResult']);
// Pinned Node's Response reader strips a BOM before TextDecoder strips another.
await assert.rejects(new Response(Uint8Array.from([239,187,191,239,187,191,239,187,191,110,117,108,108])).json(),SyntaxError);
const provenance={node:process.version,pi:config.piVersion,piPackageSha256:config.piPackageSha256,typebox:config.typebox,seed,epoch_ms:NOW,step_ms:1500,permission_model:true,network_permission:false,sources:config.sources};
const surface=tool=>({name:tool.name,label:tool.label,description:tool.description,parameters:JSON.stringify(tool.parameters),keys:Object.keys(tool)});
const output={
  reddit:{version:1,provenance,surface:surface(tool),counts:counts(cases),cases},
  jsjson:{version:1,provenance,semantics:{...jsonSemantics,nodeResponseLeadingBoms:2},counts:counts(json),cases:json},
  helpers:{version:1,provenance,counts:counts(helpers),cases:helpers},
  loops:{version:1,provenance,scope:'Raw installed agent-loop evidence; X1/T5 only. No host/X2/T6 claim.',hnSurface:surface(hnTools[0]),counts:counts(loops),cases:loops},
};
process.stdout.write(JSON.stringify(output));
