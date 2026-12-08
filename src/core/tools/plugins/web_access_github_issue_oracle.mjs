import fs from 'node:fs';
import childProcess from 'node:child_process';
import { syncBuiltinESMExports } from 'node:module';
import { pathToFileURL } from 'node:url';
const scenario=JSON.parse(fs.readFileSync(process.argv[2],'utf8'));
const output=process.argv[3];
const configPath='/public-fixture-profile/web-search.json';
const realRead=fs.readFileSync,realExists=fs.existsSync;
fs.existsSync=p=>String(p)===configPath?scenario.config!==undefined:realExists(p);
fs.readFileSync=(p,...args)=>String(p)===configPath?JSON.stringify(scenario.config):realRead(p,...args);
globalThis.__githubConfigPath=configPath;
const trace=[];
const controller=new AbortController();
if(scenario.aborted)controller.abort();
let commandIndex=0,httpIndex=0;
childProcess.execFile=(exe,args,options,callback)=>{
 const entry=scenario.commands?.[commandIndex++];
 trace.push({kind:'proc',argv:[exe,...args],timeout:options.timeout,maxBuffer:options.maxBuffer,
  env:options.env?{GH_PROMPT_DISABLED:options.env.GH_PROMPT_DISABLED,GIT_TERMINAL_PROMPT:options.env.GIT_TERMINAL_PROMPT}:null});
 queueMicrotask(()=>{
  if(!entry||JSON.stringify(entry.argv)!==JSON.stringify([exe,...args])){
   callback(Object.assign(new Error('Unexpected public fixture command'),{code:97}),'','Unexpected public fixture command');
   return;
  }
  if(scenario.abortAfterCommand===commandIndex)controller.abort();
  const err=entry.ok===false?Object.assign(new Error(entry.error??'public fixture command failed'),{code:entry.code??1}):null;
  callback(err,entry.stdout??'',entry.stderr??'');
 });
 return {kill(){}};
};
globalThis.__githubHttp=async(url,options,policy)=>{
 trace.push({kind:'http',url:String(url),headers:options.headers,policy});
 const entry=scenario.http?.[httpIndex++];
 if(!entry||entry.url!==String(url))throw new Error('Unexpected public fixture HTTP request');
 if(entry.error)throw new Error(entry.error);
 return new Response(typeof entry.body==='string'?entry.body:JSON.stringify(entry.body),{status:entry.status??200,headers:entry.headers??{}});
};
syncBuiltinESMExports();
const mod=await import(pathToFileURL(new URL('./source/github-issue-pr.ts',import.meta.url).pathname));
let result;
try {
 if(scenario.mode==='parse')result=scenario.urls.map(url=>mod.parseGitHubIssuePrUrl(url));
 else if(scenario.mode==='render')result=mod.renderGitHubPrIssue(scenario.data);
 else result=await mod.extractGitHubIssuePr(scenario.url,controller.signal);
} catch(err) {result={thrown:err.message};}
fs.writeFileSync(output,JSON.stringify({result,trace},null,2)+'\n');
fs.writeFileSync(output+'.snap','[]u8\n  "'+JSON.stringify(result)+'"\n');
