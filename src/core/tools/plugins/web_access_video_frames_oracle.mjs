// Run verbatim public source. Only external commands/backends are replaced.
import fs from 'node:fs';
import cp from 'node:child_process';
import {syncBuiltinESMExports} from 'node:module';
const input=JSON.parse(fs.readFileSync(process.argv[2],'utf8'));
const trace=[]; let next=0;
cp.execFileSync=(program,args,opts)=>{
  trace.push({program,args,timeout_ms:opts.timeout,stdout_limit:opts.maxBuffer??1024*1024,stderr_limit:opts.maxBuffer??1024*1024});
  const r=input.replies[next++]; if(!r) throw new Error('Unexpected public fixture subprocess');
  const bytes=r.stdoutBase64!==undefined?Buffer.from(r.stdoutBase64,'base64'):Buffer.from(r.stdout??'');
  const stderr=r.stderrBase64!==undefined?Buffer.from(r.stderrBase64,'base64'):Buffer.from(r.stderr??'');
  if(r.throw){ const e=new Error(r.message); e.code=r.throw; throw e; }
  if(r.exit){ const e=new Error('public fixture process failed'); e.status=r.exit; e.stderr=stderr; throw e; }
  return opts.encoding?bytes.toString('utf8'):bytes;
};
syncBuiltinESMExports();
const yt=await import('./source/youtube-extract.ts');
const video=await import('./source/video-extract.ts');
let result;
if(input.op==='info')result=await yt.getYouTubeStreamInfo('abcdefghijk');
else if(input.op==='youtube_frame')result=await yt.extractYouTubeFrame('abcdefghijk',input.seconds,input.info);
else if(input.op==='youtube_frames')result=await yt.extractYouTubeFrames('abcdefghijk',input.timestamps,input.info);
else if(input.op==='local_frame')result=await video.extractVideoFrame(input.path,input.seconds);
else if(input.op==='duration')result=await video.getLocalVideoDuration(input.path);
else throw new Error(input.op);
if(next!==input.replies.length)throw new Error('Unused public fixture replies');
fs.writeFileSync(process.argv[3],JSON.stringify({result,trace})+'\n');
