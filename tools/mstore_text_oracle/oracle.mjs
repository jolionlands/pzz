// Offline native-Node text observations for P05/P13 step2. No plugin factory,
// daemon, profile, backend, model, credential or network operation is invoked.
import fs from 'node:fs';
import path from 'node:path';
import vm from 'node:vm';
import {stripTypeScriptTypes} from 'node:module';
import {createHash} from 'node:crypto';
import {spawnSync} from 'node:child_process';
const sha=b=>createHash('sha256').update(b).digest('hex');
if(process.version!=='v25.9.0')throw Error('Node pin mismatch');
const nodeSha256=sha(fs.readFileSync(process.execPath));
if(nodeSha256!=='98843732431bad6c2c165908bb7dde6fe2a221ddbc491a955d548a2e6ab9ebff')throw Error('Node binary pin mismatch');
// Captured from this exact binary via process.binding('natives').path in the
// source-inspection receipt. process.binding is denied under --permission.
const pathSourceSha256='bef8c4f1b23e4c302998b4095183d1b971b93bc0f6ec2c3c1f0ec8c6a1cb80c9';
const sourceRoot=process.argv[2];
const pins={'memory.ts':'6423ab48185d99415f2cae7cc4363439071fe3b626a56ba9d4dd137322ddfa11','sleep_time.ts':'b934b3d7381215362723ce87dd102ca2cfc038e2bf0961c726b9a52a0e3cb901'};
const sources={};for(const [name,pin]of Object.entries(pins)){const b=fs.readFileSync(path.join(sourceRoot,name));if(sha(b)!==pin)throw Error('source pin mismatch '+name);sources[name]=b.toString('utf8')}
const units=s=>Array.from({length:s.length},(_,i)=>s.charCodeAt(i));
const bits=n=>{const b=Buffer.alloc(8);b.writeDoubleBE(n);return b.toString('hex')};
const fromBits=s=>Buffer.from(s,'hex').readDoubleBE();
function fn(source,start,end,name,globals={}){const text=source.slice(source.indexOf(start),source.indexOf(end,source.indexOf(start)));if(!text.startsWith('function '))throw Error('source extraction');return {text,call:vm.runInNewContext(stripTypeScriptTypes(text)+';'+name,globals)}}
const build=fn(sources['memory.ts'],'function buildArgs(', '\nexport default','buildArgs');
let pidInput='';const read=fn(sources['sleep_time.ts'],'function readPid(', '/** Check whether','readPid',{fs:{readFileSync:()=>pidInput},PID_FILE:'offline'});
const numbers=[0,-0,0.0625,-0.0625,1.005,2.55,2.35,1.25,-1.25,9.995,0.1,-0.0001,1.5,1e-7,1e-21,Number.MIN_VALUE,Number.MAX_VALUE,NaN,Infinity,-Infinity,1e20,1e21,9007199254740991,9007199254740992,1000000000000000128];
for(const n of [0.0625,0.5,1.005,1e21,1e-6]){const b=Buffer.alloc(8);b.writeDoubleBE(n);const u=b.readBigUInt64BE();for(const d of [-2n,-1n,1n,2n])numbers.push(fromBits((u+d).toString(16).padStart(16,'0')))}
const fixed=[];for(const n of numbers)for(const digits of [0,1,2,3,6,20,50,100,101]){let row={bits:bits(n),digits};try{row.text=n.toFixed(digits)}catch(e){row.error=e.name}fixed.push(row)}
const pids=['',' ','\t\r\n123 ','+7','-5','0','-0','-0000','abc','12abc','0x10','1e3','12.5','+ 7','--7','2147483647','2147483648','9007199254740993','99999999999999999999','1000000000000000128','\ufeff42','\u180e42','\u00a0+23','\ud80012','12\u0000x','１２','9'.repeat(309),'1'+'0'.repeat(308),'0'.repeat(400)+'123','0'.repeat(4096),...'0123456789'.split('').map(x=>x+'suffix')];
const parse=pids.map(text=>{pidInput=text;const n=parseInt(text,10);return {input:units(text),bits:Number.isNaN(n)?null:bits(n),pid:read.call()===null?null:bits(read.call())}});
const values=[null,true,false,0,-0,NaN,Infinity,-Infinity,0.1,1e21,1e-7,'','a\ud800b','\udc00','\ud800\udc00',[],[null,null],[1,null,true,['x',null,[]]],{},JSON.parse('{"__proto__":{"x":1}}'),{valueOf:3},{toString:3},{toString:null},[{toString:false}]];
const snap=v=>v===null?['null']:typeof v==='number'?['number',bits(v)]:typeof v==='string'?['string',units(v)]:typeof v==='boolean'?['bool',v]:Array.isArray(v)?['array',v.map(snap)]:['object',Object.entries(v).map(([k,x])=>[units(k),snap(x)])];
const strings=values.map(v=>{const row={input:snap(v)};try{const args=build.call({action:'consolidate',threshold:v});row.skipped=args.length===1;row.text=units(String(v));row.sourceArg=row.skipped?null:units(args[2])}catch(e){row.error=e.name;row.message=units(e.message)}return row});
const texts=['','abc','a\ud83d\ude00b','\ud800x','x\udc00','\ud800\udc00','\ud800\ud800\udc00','\ufeff x ','x'.repeat(299)+'\ud83d\ude00z'];
const prefixes=[];for(const text of texts)for(const count of [0,1,2,3,4,50,60,240,299,300,301,1000]){const prefix=text.slice(0,count);prefixes.push({input:units(text),count,units:units(prefix),utf8:[...Buffer.from(prefix,'utf8')]})}
const argv=[];for(const text of ['\ud800','\udc00','\ud800\udc00','a\ud800b','\ud800\ud800\udc00','x'.repeat(299)+'\ud83d']){const child=spawnSync(process.execPath,['--permission','-e','process.stdout.write(JSON.stringify(Array.from({length:process.argv[1].length},(_,i)=>process.argv[1].charCodeAt(i))))',text],{encoding:'utf8',windowsHide:true,stdio:['ignore','pipe','pipe'],timeout:10000});if(child.status!==0||child.error)throw Error('argv probe failed '+child.stderr);argv.push({input:units(text),observed:JSON.parse(child.stdout),utf8:[...Buffer.from(text,'utf8')]})}
const homes=['','C:\\Users\\fixture','C:/Users/fixture','C:\\Users\\fixture\\','C:relative','c:/a/../b','\\\\server\\share\\dir','//server/share/dir','///server/share','\\rooted','relative','/tmp/fixture','/','.', '..','a/../../b','C:\\','C:','\\\\?\\C:\\a','\\\\.\\pipe\\x','\ud800'];
const paths=[];for(const flavor of ['win32','posix'])for(const home of homes)for(const parts of [[home,'.pi','agent','memory','mstore','daemon.pid'],[home,'','a','..','b/'],['',home,'//tail']])paths.push({flavor,parts:parts.map(units),out:units(path[flavor].join(...parts))});

// Additional Node25.9 path branches discovered by reading its pinned source:
// reserved-device colon handling, drive ambiguity guards, UNC roots and empty
// normalization. These remain pure strings, never filesystem lookups.
const edgeParts=[[],[''],['',''],['.'],['..'],['./'],['a','..'],['a/../'],
 ['//'],['///'],['//server'],['//server','share'],['//server/share'],
 ['//server/share/..'],['//server/share/a','..','..'],['//?/C:/a','..'],
 ['\\\\?\\C:\\a','..'],['//./pipe/x','..'],['C:'],['C:','..'],['C:/'],
 ['a','C:'],['a/../C:/x'],['foo:/bar'],['foo:'],['CON:','a','..'],
 ['con:','a/../b'],['COM1:','..'],['LPT\u00b9:','a'],['CONx'],['PRNx'],
 ['a/CON:/b','..'],['a\\CON:\\b','..'],['..','C:foo'],['a','../../..'],
 ['a//b/./c/../'],['/a','/b'],['C:relative','/root'],['\\root','..'],
 ['//server','//share','tail/'],['a\ud800','..','b']];
for(const flavor of ['win32','posix'])for(const parts of edgeParts)paths.push({flavor,parts:parts.map(units),out:units(path[flavor].join(...parts))});

for(const flavor of ['win32','posix'])for(const home of ['//./COM1:','//?/COM1:','\\\\.\\COM1:']){const parts=[home,'a','..'];paths.push({flavor,parts:parts.map(units),out:units(path[flavor].join(...parts))})}
for(const flavor of ['win32','posix']){const parts=[':'];paths.push({flavor,parts:parts.map(units),out:units(path[flavor].join(...parts))})}
const representations=[];
for(const [kind,lexemes]of [['integer',['0','1','-1','9007199254740991','9007199254740993','9223372036854775807','-9223372036854775808']],['number_string',['0','-0','0.0625','1e21','1e-7','1e309','-1e309','1e-400','9007199254740993']]])for(const lexeme of lexemes){const value=JSON.parse(lexeme);representations.push({kind,lexeme,text:units(String(value)),sourceArg:units(build.call({action:'consolidate',threshold:value})[2])})}
const observations={format:1,runtime:{version:process.version,platform:process.platform,arch:process.arch,nodeSha256:sha(fs.readFileSync(process.execPath))},pins,sourceOperations:{buildArgsSha256:sha(build.text),readPidSha256:sha(read.text),pathSourceSha256},fixed,parse,strings,prefixes,argv,paths,representations};
const output=JSON.stringify(observations)+'\n';
if(process.argv[3]==='--check'){if(fs.readFileSync(process.argv[4],'utf8')!==output)process.exit(1);console.log('exact oracle match')}else process.stdout.write(output);
