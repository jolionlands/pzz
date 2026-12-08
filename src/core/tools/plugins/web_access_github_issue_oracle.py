"""Reproduce pinned issue/PR outputs using public local process/HTTP fixtures.
Usage (no package install): python web_access_github_issue_oracle.py
  --node /verified/node --pin /pi-web-access@0.33.0 --work /isolated/public-oracle
Invoke as the ordinary build user with a fresh HOME. The Node child receives only
HOME/PATH; source imports for remote transport and config are public stubs.
"""
import argparse, hashlib, json, os, shutil, subprocess
from pathlib import Path

SOURCE = {
    "github-issue-pr.ts": "6c902662f16f36867bb36a56c451fd4a32920f8d1851392f19f3e88f60cf717d",
    "github-api.ts": "ae3aa01a7fc5b490a40477c9ed63edfb696ef9f467776051e8823d509cb36ceb",
}
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--node", type=Path, required=True)
parser.add_argument("--pin", type=Path, required=True)
parser.add_argument("--work", type=Path, required=True)
args = parser.parse_args()
here = Path(__file__).resolve().parent
work = args.work.resolve()
(work / "source").mkdir(parents=True, exist_ok=True)
(work / "home").mkdir(exist_ok=True)
for name, expected in SOURCE.items():
    original = args.pin / name
    if not original.is_file():
        matches = list(args.pin.rglob(name))
        assert len(matches) == 1, (name, matches)
        original = matches[0]
    assert hashlib.sha256(original.read_bytes()).hexdigest() == expected, name
    shutil.copyfile(original, work / "source" / name)
(work / "package.json").write_text('{"type":"module"}\n', encoding="utf-8")
(work / "source" / "ssrf-protection.ts").write_text("""export function loadSsrfConfig(){return {allowRanges:[],trustEnvProxy:false};}
export function loadFetchContentDomainPolicy(){return {allow:[],deny:[]};}
export async function fetchRemoteUrl(url,options,policy){return globalThis.__githubHttp(url,options,policy);}
export function isAbortError(err){return err?.name==="AbortError"||String(err?.message??"").toLowerCase().includes("abort");}
""", encoding="utf-8")
(work / "source" / "utils.ts").write_text('export function getWebSearchConfigPath(){return globalThis.__githubConfigPath;}\n', encoding="utf-8")
shutil.copyfile(here / "web_access_github_issue_oracle.mjs", work / "oracle.mjs")
generate = [os.sys.executable, str(here / "web_access_github_issue_fixture.py"), str(work)]
generated = subprocess.run(generate, text=True, capture_output=True, check=True)
(work / "generate.command.json").write_text(json.dumps({"argv":generate,"rc":generated.returncode},indent=2)+"\n", encoding="utf-8")
(work / "generate.stdout").write_text(generated.stdout, encoding="utf-8")
(work / "generate.stderr").write_text(generated.stderr, encoding="utf-8")
results = []
receipts = []
for source in sorted(work.glob("*.input.json")):
    target = work / (source.stem + ".output.json")
    command = [str(args.node.resolve()), "--experimental-strip-types", str(work / "oracle.mjs"), str(source), str(target)]
    run = subprocess.run(command, text=True, capture_output=True, cwd=work,
                         env={"HOME":str(work / "home"),"PATH":os.defpath})
    receipt = {"argv":command,"cwd":str(work),"rc":run.returncode}
    receipts.append(receipt)
    (work / (source.stem + ".command.json")).write_text(json.dumps(receipt,indent=2)+"\n", encoding="utf-8")
    (work / (source.stem + ".stdout")).write_text(run.stdout, encoding="utf-8")
    (work / (source.stem + ".stderr")).write_text(run.stderr, encoding="utf-8")
    assert run.returncode == 0, (source.name, run.stderr)
    data = json.loads(source.read_text(encoding="utf-8"))
    actual = json.loads(target.read_text(encoding="utf-8"))
    assert [v["argv"] for v in actual["trace"] if v["kind"]=="proc"] == [v["argv"] for v in data.get("commands",[])], source.name
    assert [v["url"] for v in actual["trace"] if v["kind"]=="http"] == [v["url"] for v in data.get("http",[])], source.name
    results.append({"name":source.name.removesuffix(".input.json"),"input":data,
                    "expected":Path(str(target)+".snap").read_text(encoding="utf-8")})
bundle = work / "web_access_github_issue_fixtures.json"
bundle.write_text(json.dumps(results,ensure_ascii=False,indent=2)+"\n", encoding="utf-8")
sources = [here / "web_access_github_issue_fixture.py", here / "web_access_github_issue_oracle.mjs", Path(__file__)]
manifest = {"node":str(args.node.resolve()),"node_sha256":hashlib.sha256(args.node.read_bytes()).hexdigest(),
            "source":SOURCE,"generators":{p.name:hashlib.sha256(p.read_bytes()).hexdigest() for p in sources},
            "scenarios":len(results),"fixture_bytes":bundle.stat().st_size,
            "fixture_sha256":hashlib.sha256(bundle.read_bytes()).hexdigest()}
(work / "manifest.json").write_text(json.dumps(manifest,indent=2)+"\n",encoding="utf-8")
print(json.dumps(manifest,indent=2))
