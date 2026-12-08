// Slice C increment 2: Pi 0.85.1 `powershell` tool (dist/core/tools/powershell.js over bash.js) on Windows.
//
// Runs the installed definition's execute() with a spawn tee: for each call the argv Pi built (the shell, the
// five fixed arguments and the command text with Pi's UTF-8 prefix), the cwd and stdio options, the head of the
// child's PATH and its PI_* variables, the exit status, and the raw stdout/stderr bytes. pz's launch plan must
// equal the recorded argv and cwd; running the plan for real must give the recorded raw bytes.
// usage: node ps_oracle.mjs [--check] <pi package root> <fresh fixture root> <out.json|ref.json>
// Windows only. Synthetic HOME/USERPROFILE/APPDATA/TEMP/TMP; PI_CODING_AGENT_DIR is set below.
import { writeFileSync, mkdirSync, readFileSync, existsSync } from "node:fs";
import { createHash } from "node:crypto";
import { pathToFileURL } from "node:url";
import { join } from "node:path";
import { createRequire } from "node:module";
import { tmpdir } from "node:os";

const args = process.argv.slice(2);
const check = args[0] === "--check";
if (check) args.shift();
const [root, fixtureRoot, out] = args;
if (!root || !fixtureRoot || !out) throw new Error("usage: ps_oracle.mjs [--check] <pi root> <fixture root> <out>");
if (process.platform !== "win32") throw new Error("the powershell oracle records Windows only");
if (existsSync(fixtureRoot)) throw new Error(`fixture root exists: ${fixtureRoot}`);
const agentDir = join(fixtureRoot, "agent");
const binDir = join(agentDir, "bin");
mkdirSync(binDir, { recursive: true });
process.env.PI_CODING_AGENT_DIR = agentDir;
const sha = (b) => createHash("sha256").update(b).digest("hex");

const require = createRequire(import.meta.url);
const cp = require("node:child_process");
const realSpawn = cp.spawn;
let spawnLog = [];
cp.spawn = function (file, argv, options) {
    const env = options?.env ?? {};
    const pathKey = Object.keys(env).find((k) => k.toLowerCase() === "path");
    const rec = {
        file, args: [...argv], cwd: options?.cwd ?? null, stdio: options?.stdio ?? null, windowsHide: options?.windowsHide ?? null, detached: options?.detached ?? null,
        pathHead: pathKey ? env[pathKey].split(";").slice(0, 2) : null,
        piEnv: Object.fromEntries(Object.entries(env).filter(([k]) => k.startsWith("PI_") && k !== "PI_CODING_AGENT_DIR").sort()),
        stdout: [], stderr: [], exit: null,
    };
    spawnLog.push(rec);
    const child = realSpawn.call(this, file, argv, options);
    child.stdout?.on("data", (c) => rec.stdout.push(Buffer.from(c)));
    child.stderr?.on("data", (c) => rec.stderr.push(Buffer.from(c)));
    child.on("close", (code) => { rec.exit = code; });
    return child;
};
require("node:module").syncBuiltinESMExports();

const psMod = await import(pathToFileURL(join(root, "dist/core/tools/powershell.js")).href);
const base = join(fixtureRoot, "c");
mkdirSync(base, { recursive: true });
const fwd = (s) => s.replace(/\\/g, "/");
const cases = [];
const ctx = (cwd, extra = {}) => ({ cwd, sessionManager: { getSessionId: () => "oracle-session", getSessionFile: () => extra.sessionFile }, model: { provider: "oracle-provider", id: "oracle-model", input: ["text"] }, thinkingLevel: extra.thinking ?? "high" });

async function run(name, argsIn, opts = {}) {
    const cwd = join(base, name);
    if (!opts.missingCwd) mkdirSync(cwd, { recursive: true });
    const norm = (s) => typeof s === "string" ? s.toWellFormed().split(binDir).join("$BIN").split(tmpdir()).join("$TMP").replace(/pi-powershell-[0-9a-f]{16}[.]log/g, "pi-powershell-<hex>.log").split(cwd).join("$CWD").split(fwd(cwd)).join("$CWD") : s;
    const def = psMod.createPowerShellToolDefinition(cwd);
    spawnLog = [];
    let result;
    try {
        const r = await def.execute(`call-${name}`, argsIn, undefined, () => {}, ctx(cwd, opts));
        result = { content: r.content.map((b) => ({ ...b, text: norm(b.text) })), isError: false, hasDetails: r.details !== undefined };
    } catch (e) {
        result = { content: [{ type: "text", text: norm(e instanceof Error ? e.message : String(e)) }], isError: true, hasDetails: true };
    }
    const spawns = spawnLog.filter((s) => !/taskkill/i.test(s.file)).map((s) => ({
        shellName: s.file.split("\\").pop().toLowerCase(),
        args: s.args.map((a) => norm(a)),
        cwd: norm(s.cwd), stdio: s.stdio, windowsHide: s.windowsHide, detached: s.detached,
        pathHead: s.pathHead && s.pathHead.map(norm).map((p, i) => (i === 0 ? p : "(next)")),
        piEnv: s.piEnv, exit: s.exit,
        stdoutBase64: Buffer.from(norm(Buffer.concat(s.stdout).toString("latin1")), "latin1").toString("base64"),
        stderrBase64: Buffer.from(norm(Buffer.concat(s.stderr).toString("latin1")), "latin1").toString("base64"),
    }));
    cases.push({ name, args: argsIn, opts: { missingCwd: !!opts.missingCwd, sessionFile: opts.sessionFile ?? null, thinking: opts.thinking ?? "high" }, result, spawns, deterministicOutput: opts.deterministic !== false });
}

await run("ps-echo", { command: "Write-Output hello" });
await run("ps-exit-3", { command: "exit 3" });
await run("ps-write-error", { command: "Write-Error boom", timeout: undefined }, { deterministic: false });
await run("ps-throw", { command: "throw 'x'" }, { deterministic: false });
await run("ps-empty-output", { command: "$null" });
await run("ps-pwd", { command: "(Get-Location).Path" });
await run("ps-path-head", { command: "($env:PATH -split ';')[0]" });
await run("ps-pi-env", { command: '"$env:PI_SESSION_ID|$env:PI_PROVIDER|$env:PI_MODEL|$env:PI_REASONING_LEVEL|[$env:PI_SESSION_FILE]"' });
await run("ps-pi-env-session-file", { command: '"$env:PI_SESSION_ID|$env:PI_REASONING_LEVEL|[$env:PI_SESSION_FILE]"' }, { sessionFile: "C:/sessions/a.jsonl", thinking: "off" });
await run("ps-unicode", { command: "'é日本'" });
await run("ps-multiline", { command: "Write-Output 'a'\nWrite-Output 'b'" });
await run("ps-native-exit", { command: "cmd /c exit 7" });
await run("ps-output-encoding", { command: "[Console]::OutputEncoding.WebName" });
await run("ps-stdin-closed", { command: "[Console]::In.ReadLine()" });
await run("ps-3000-lines", { command: "1..3000" });
await run("ps-no-newline", { command: "[Console]::Out.Write('abc')" });
await run("ps-quotes", { command: "Write-Output 'say \"hi\" and ''q'''" });
await run("ps-timeout-zero", { command: "Write-Output hello", timeout: 0 });
await run("ps-timeout-negative", { command: "Write-Output hello", timeout: -2 });
await run("ps-timeout-huge", { command: "Write-Output hello", timeout: 3000000 });
await run("ps-timeout-fraction-ok", { command: "Write-Output hello", timeout: 30.5 });
await run("ps-missing-cwd", { command: "Write-Output hello" }, { missingCwd: true });
await run("ps-timeout-fires", { command: "Start-Sleep 5; Write-Output late", timeout: 1 }, { deterministic: false });

const doc = {
    kind: "pi-powershell-oracle", platform: process.platform, arch: process.arch, node: process.version,
    piPackage: JSON.parse(readFileSync(join(root, "package.json"), "utf8")).version,
    sources: Object.fromEntries(["tools/powershell.js", "tools/bash.js"].map((f) => [f, sha(readFileSync(join(root, "dist/core", f)))])),
    cases,
};
// --check: the raw output of the nondeterministic cases (error records, timing) is not compared.
const canon = (d) => ({ ...d, cases: d.cases.map((c) => ({ ...c, spawns: c.spawns.map((s) => (c.deterministicOutput ? s : { ...s, stdoutBase64: null, stderrBase64: null })), result: c.deterministicOutput ? c.result : { isError: c.result.isError } })) });
const text = JSON.stringify(doc, null, 1) + "\n";
if (check) {
    if (JSON.stringify(canon(JSON.parse(readFileSync(out, "utf8")))) !== JSON.stringify(canon(JSON.parse(text)))) { writeFileSync(join(fixtureRoot, "..", "ps_oracle_check.json"), text); console.error("MISMATCH"); process.exit(1); }
    console.log(`ok: ${cases.length} cases match ${out}`);
} else {
    writeFileSync(out, text);
    console.log(`wrote ${out}: ${cases.length} cases`);
}
