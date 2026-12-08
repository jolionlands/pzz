"""Run verbatim pi-web-access0.33.0 page-query with a public registry fixture."""
import argparse, hashlib, json, os, shutil, subprocess, sys
from pathlib import Path
p=argparse.ArgumentParser(description=__doc__)
p.add_argument('--node',type=Path,required=True);p.add_argument('--pin',type=Path,required=True);p.add_argument('--work',type=Path,required=True)
args=p.parse_args();here=Path(__file__).resolve().parent;work=args.work.resolve()
(work/'source').mkdir(parents=True,exist_ok=True);(work/'home').mkdir(exist_ok=True)
SOURCE={'page-query.ts':'4c40ac4d175e18768f8982b6292c2f249944ab5d37771dc015fd20a4f57f7441',
 'summary-model-scope.ts':'22e32998f7a60f5383f5d7a401426c106e99aca0e1b8c816a947c2aaafd0f349',
 'opencode-session-headers.ts':'30090b2a861a251e4884aad62302b443659c3d4fbffb70988f523dcfd1f60466',
 'abortable.ts':'7dfecc609c4de5d9c71f6dcecc8fc53040fe5f8235a6aa81e62dad127153259e'}
hashes={}
for name,expected in SOURCE.items():
    src=args.pin/name;hashes[name]=hashlib.sha256(src.read_bytes()).hexdigest()
    assert hashes[name]==expected,name
    shutil.copyfile(src,work/'source'/name)
(work/'source/utils.ts').write_text('export function getWebSearchConfigPath(){return globalThis.__pageConfigPath;}\n')
(work/'package.json').write_text('{"type":"module"}\n')
shutil.copyfile(here/'web_access_page_query_oracle.mjs',work/'oracle.mjs')
gen=[sys.executable,str(here/'web_access_page_query_fixture.py'),str(work)]
r=subprocess.run(gen,capture_output=True,text=True,check=True)
(work/'generate.command.json').write_text(json.dumps({'argv':gen,'rc':r.returncode},indent=2)+'\n')
(work/'generate.stdout').write_text(r.stdout);(work/'generate.stderr').write_text(r.stderr)
fixtures=[]
for source in sorted(work.glob('*.input.json')):
    target=work/(source.stem+'.output.json')
    cmd=[str(args.node.resolve()),'--experimental-strip-types',str(work/'oracle.mjs'),str(source),str(target)]
    run=subprocess.run(cmd,capture_output=True,text=True,cwd=work,env={'HOME':str(work/'home'),'PATH':os.defpath})
    (work/(source.stem+'.command.json')).write_text(json.dumps({'argv':cmd,'rc':run.returncode},indent=2)+'\n')
    (work/(source.stem+'.stdout')).write_text(run.stdout);(work/(source.stem+'.stderr')).write_text(run.stderr)
    assert run.returncode==0,(source.name,run.stderr)
    fixtures.append({'name':source.name.removesuffix('.input.json'),'input':json.loads(source.read_text()),'expected':Path(str(target)+'.native.json').read_text().rstrip('\n'),'full_source_result':target.read_text().rstrip('\n')})
bundle=work/'web_access_page_query_fixtures.json';bundle.write_text(json.dumps(fixtures,ensure_ascii=True,indent=2)+'\n')
manifest={'node':str(args.node.resolve()),'node_sha256':hashlib.sha256(args.node.read_bytes()).hexdigest(),'source':hashes,
 'generators':{name:hashlib.sha256((here/name).read_bytes()).hexdigest() for name in ['web_access_page_query_fixture.py','web_access_page_query_oracle.py','web_access_page_query_oracle.mjs']},
 'scenarios':len(fixtures),'fixture_bytes':bundle.stat().st_size,'fixture_sha256':hashlib.sha256(bundle.read_bytes()).hexdigest()}
(work/'manifest.json').write_text(json.dumps(manifest,indent=2)+'\n');print(json.dumps(manifest,indent=2))
