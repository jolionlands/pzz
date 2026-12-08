"""Source-hashed frame oracle, Node 22 strip-types, fake public process boundary."""
import argparse, hashlib, json, os, shutil, subprocess, sys
from pathlib import Path
p=argparse.ArgumentParser(description=__doc__);p.add_argument('--node',type=Path,required=True);p.add_argument('--pin',type=Path,required=True);p.add_argument('--work',type=Path,required=True)
args=p.parse_args();here=Path(__file__).resolve().parent;work=args.work.resolve();(work/'source').mkdir(parents=True,exist_ok=True);(work/'home').mkdir(exist_ok=True)
SOURCE={'youtube-extract.ts':'7ac867dc1f343cf10929331e80a0d6c85df267ec2572685441e879797c4d762a','video-extract.ts':'c5eea57652efe02c70a7ebaf9e32cce72ebe9a41c06573061cd94211ec73e843','utils.ts':'d03d47004f4fea08012ecb8f419febff02d0a983adbff8693d6d1d4c2d7b6c6d'}
for name,want in SOURCE.items():
    src=args.pin/name;assert hashlib.sha256(src.read_bytes()).hexdigest()==want,name;shutil.copyfile(src,work/'source'/name)
stubs={'activity.ts':'export const activityMonitor={logStart(){return 0},logComplete(){},logError(){}};',
'feature-config.ts':'export function canAttachImages(){return false;}',
'gemini-web.ts':'export async function isGeminiWebAvailable(){return null;} export async function queryWithCookies(){throw new Error("unused public stub")}',
'gemini-api.ts':'export function isGeminiApiAvailableWithVideo(){return false} export async function queryGeminiApiWithVideo(){throw new Error("unused public stub")} export async function getApiKey(){return null} export function fetchGeminiApi(){} export function getVersionedApiBase(){} export function getUploadBase(){} export function redactGeminiApiResponse(){}',
'perplexity.ts':'export function isPerplexityAvailable(){return false} export async function searchWithPerplexity(){throw new Error("unused public stub")}',
'extract.ts':'export function extractHeadingTitle(){return null}'}
for name,value in stubs.items():(work/'source'/name).write_text(value+'\n')
(work/'package.json').write_text('{"type":"module"}\n');shutil.copyfile(here/'web_access_video_frames_oracle.mjs',work/'oracle.mjs')
gen=[sys.executable,str(here/'web_access_video_frames_fixture.py'),str(work)];r=subprocess.run(gen,capture_output=True,text=True,check=True);(work/'generate.command.json').write_text(json.dumps({'argv':gen,'rc':r.returncode},indent=2)+'\n')
fixtures=[]
for source in sorted(work.glob('*.input.json')):
    target=work/(source.stem+'.output.json');cmd=[str(args.node.resolve()),'--experimental-strip-types',str(work/'oracle.mjs'),str(source),str(target)]
    run=subprocess.run(cmd,capture_output=True,text=True,cwd=work,env={'HOME':str(work/'home'),'PI_CODING_AGENT_DIR':str(work/'home'),'PATH':os.defpath})
    (work/(source.stem+'.command.json')).write_text(json.dumps({'argv':cmd,'rc':run.returncode},indent=2)+'\n');(work/(source.stem+'.stdout')).write_text(run.stdout);(work/(source.stem+'.stderr')).write_text(run.stderr);assert run.returncode==0,(source.name,run.stderr)
    fixtures.append({'name':source.name.removesuffix('.input.json'),'input':json.loads(source.read_text()),'expected':target.read_text().rstrip('\n')})
bundle=work/'web_access_video_frames_fixtures.json';bundle.write_text(json.dumps(fixtures,ensure_ascii=True,indent=2)+'\n')
manifest={'node':str(args.node.resolve()),'node_sha256':hashlib.sha256(args.node.read_bytes()).hexdigest(),'source':SOURCE,'generators':{n:hashlib.sha256((here/n).read_bytes()).hexdigest() for n in ['web_access_video_frames_fixture.py','web_access_video_frames_oracle.py','web_access_video_frames_oracle.mjs']},'scenarios':len(fixtures),'fixture_bytes':bundle.stat().st_size,'fixture_sha256':hashlib.sha256(bundle.read_bytes()).hexdigest()}
(work/'manifest.json').write_text(json.dumps(manifest,indent=2)+'\n');print(json.dumps(manifest,indent=2))
