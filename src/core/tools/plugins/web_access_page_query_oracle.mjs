// The primary helpers are verbatim public pinned source. Only the registry and
// config path are fixtures; no provider/network/private profile is accessed.
import fs from 'node:fs';
import path from 'node:path';
const [inputPath, outputPath] = process.argv.slice(2);
const data = JSON.parse(fs.readFileSync(inputPath,'utf8'));
globalThis.__pageConfigPath=path.resolve(path.dirname(inputPath),'profile','web-search.json');
fs.mkdirSync(path.dirname(globalThis.__pageConfigPath),{recursive:true});
if(data.configRaw!==undefined)fs.writeFileSync(globalThis.__pageConfigPath,data.configRaw);
else if(data.config!==undefined)fs.writeFileSync(globalThis.__pageConfigPath,JSON.stringify(data.config));
else if(fs.existsSync(globalThis.__pageConfigPath))fs.unlinkSync(globalThis.__pageConfigPath);
const trace=[];
const controller=new AbortController();
if(data.aborted)controller.abort();
const registry={
  getAvailable(){trace.push({kind:'available'});return data.available??[];},
  find(provider,id){trace.push({kind:'find',provider,id});return(data.models??[]).find(m=>m.provider===provider&&m.id===id);},
  async getApiKeyAndHeaders(model){
    trace.push({kind:'auth',provider:model.provider,id:model.id});
    if(data.abortAfterAuth)controller.abort();
    return data.auth??{ok:true,apiKey:'public-fixture',headers:{'x-public':'fixture'}};
  },
  async complete(model,context,options){
    const headers=options.transformHeaders?.({'x-public':'fixture','x-opencode-client':'before'})??{'x-public':'fixture','x-opencode-client':'before'};
    trace.push({kind:'complete',model:`${model.provider}/${model.id}`,systemPrompt:context.systemPrompt,
      prompt:context.messages[0].content[0].text,maxTokens:options.maxTokens,headers,
      aborted:options.signal?.aborted??false});
    if(data.completeError)throw new Error(data.completeError);
    return data.response;
  }
};
const ctx={model:data.current??undefined,modelRegistry:registry,
  scopedModels:(data.scope??[]).map(model=>({model})),sessionManager:{getSessionId:()=>data.sessionId}};
const {answerFromPage}=await import('./source/page-query.ts');
let result;
try{result={answer:await answerFromPage(data.input,ctx,controller.signal)};}
catch(err){result={thrown:err.message};}
// Only replace the isolated path; diagnostic suffixes remain actual Node text.
const output=JSON.stringify({result,trace}).split(globalThis.__pageConfigPath).join('/public-fixture-profile/web-search.json');
fs.writeFileSync(outputPath,output+'\n');
fs.writeFileSync(outputPath+'.native.json',JSON.stringify({result,trace:trace.filter(v=>v.kind==='auth'||v.kind==='complete')}).split(globalThis.__pageConfigPath).join('/public-fixture-profile/web-search.json')+'\n');
