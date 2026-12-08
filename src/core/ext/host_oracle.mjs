// Extract only X0's implemented request-hook cases from the byte-pinned H0 oracle.
// This is not a second dispatcher or an edit to H0's shared fixtures.
import {readFileSync, writeFileSync} from 'node:fs';
import {createHash} from 'node:crypto';
const sha = s => createHash('sha256').update(s).digest('hex');
const pins = {
  'host-order':['2fe12eac2c865c472e6efb211bb620167b6beded165c91e3c1861d6e68a20442',46],
  'host-err':['228f03484c232341e20a75f2e7c3b87edf1224d06512aa239413c09b0c4ab1b4',52],
  'host-mut':['9452679b8587399cfcf6428b6c3fe7845ff1d1792d449ad18778d2c853146e35',14],
};
const cases=[];
for (const [group,[hash,count]] of Object.entries(pins)) {
  const source=readFileSync(`tools/ext_oracle/reference/${group}.json`,'utf8');
  const data=JSON.parse(source);
  if (sha(source)!==hash || data.cases.length!==count) throw Error(`H0 pin changed: ${group}`);
  if (process.argv.includes('--list')) {
    console.log(group, data.cases.map(c=>c.id));
    continue;
  }
  for (const c of data.cases) {
    if (!(c.id==='ordered-before_provider_request' || c.id==='throw-before_provider_request' || c.id.startsWith('payload-'))) continue;
    const call=c.trace.find(r=>r.t==='event' && r.method==='emitBeforeProviderRequest' && r.phase==='call');
    if (!call) continue;
    const setup=c.trace.find(r=>r.t==='state' && r.operation==='L1.setup').input;
    const result=c.trace.find(r=>r.t==='event' && r.method==='emitBeforeProviderRequest' && r.phase==='return');
    if (!result) throw Error(`Missing return: ${group}/${c.id}`);
    cases.push({group,id:c.id,paths:setup.paths,plans:setup.plans,payload:call.args[0],result:result.result,
      calls:c.trace.filter(r=>r.t==='handler' && r.event==='before_provider_request' && r.phase==='call')
        .map(r=>({path:r.ext,order:r.order,before:r.before.payload})),
      errors:c.trace.filter(r=>r.t==='err' && r.source==='runner')
        .map(r=>({path:r.extensionPath,event:r.event,message:r.error})),
    });
  }
}
if (!process.argv.includes('--list')) {
  const output=JSON.stringify({schema:'pz-x0-h0-subset/v1',sources:pins,caseCount:cases.length,cases},null,2)+'\n';
  const path='src/core/ext/host_reference.json';
  if (process.argv.includes('--check')) {
    if (readFileSync(path,'utf8')!==output) throw Error('X0 H0 subset differs');
  } else writeFileSync(path,output);
  console.log(`H0 X0 subset: ${cases.length} cases; sha256 ${sha(output)}`);
}
