// Slice C increments 3 and 4: Pi 0.85.1 `find` (fd) and `grep` (rg) over small fixtures, with a spawn tee.
//
// Runs the installed tool definitions' execute() with PI_CODING_AGENT_DIR pointing at a fixture agent dir
// whose bin/ holds the PINNED rg and fd (ripgrep 15.2.0, fd 10.4.2), so Pi uses exactly those. A wrapper
// around child_process.spawn (installed before Pi is imported) records for each call the argv Pi built, the
// working directory option, the exit status, and the exact raw stdout/stderr bytes of the child. pz replays
// the raw outputs through its own post-processing (independent of the binary) and also runs the real binaries.
//
// usage: node search_oracle.mjs <pi package root> <pinned tools dir> <fresh fixture root> <out.json>
//        node search_oracle.mjs --check <pi package root> <pinned tools dir> <fresh fixture root> <ref.json>
// <pinned tools dir> holds rg.exe/rg and fd.exe/fd (copied into the fixture agent dir, never run from a download dir).
// Synthetic HOME/USERPROFILE/APPDATA/XDG_CONFIG_HOME/TEMP must be set by the caller. The fixture root must not be
// inside a git work tree (a vacuous green is the risk: rg and fd change behavior inside a repository).
import { writeFileSync, mkdirSync, readFileSync, existsSync, copyFileSync, symlinkSync, readdirSync } from "node:fs";
import { createHash } from "node:crypto";
import { pathToFileURL } from "node:url";
import { join, dirname } from "node:path";
import { createRequire } from "node:module";

const args = process.argv.slice(2);
const check = args[0] === "--check";
if (check) args.shift();
const [root, toolsDir, fixtureRoot, out] = args;
if (!root || !toolsDir || !fixtureRoot || !out) throw new Error("usage: search_oracle.mjs [--check] <pi root> <tools dir> <fixture root> <out>");
if (existsSync(fixtureRoot)) throw new Error(`fixture root exists: ${fixtureRoot}`);
for (let d = fixtureRoot; ; ) {
    if (existsSync(join(d, ".git"))) throw new Error(`fixture root has a .git ancestor: ${d}`);
    const up = dirname(d);
    if (up === d) break;
    d = up;
}
const win = process.platform === "win32";
const exe = win ? ".exe" : "";
const agentDir = join(fixtureRoot, "agent");
mkdirSync(join(agentDir, "bin"), { recursive: true });
copyFileSync(join(toolsDir, "rg" + exe), join(agentDir, "bin", "rg" + exe));
copyFileSync(join(toolsDir, "fd" + exe), join(agentDir, "bin", "fd" + exe));
process.env.PI_CODING_AGENT_DIR = agentDir;
process.env.PI_OFFLINE = "1";
const sha = (b) => createHash("sha256").update(b).digest("hex");

// ---- spawn tee (before Pi's modules import `spawn`) ----
const require = createRequire(import.meta.url);
const cp = require("node:child_process");
const realSpawn = cp.spawn;
let spawnLog = [];
cp.spawn = function (file, argv, options) {
    const rec = { file, args: [...argv], cwd: options?.cwd ?? null, stdio: options?.stdio ?? null, stdout: [], stderr: [], exit: null, signal: null, killedByPi: false, error: null };
    spawnLog.push(rec);
    const child = realSpawn.call(this, file, argv, options);
    child.stdout?.on("data", (c) => rec.stdout.push(Buffer.from(c)));
    child.stderr?.on("data", (c) => rec.stderr.push(Buffer.from(c)));
    child.on("close", (code, sig) => { rec.exit = code; rec.signal = sig; });
    child.on("error", (e) => { rec.error = String(e.message); });
    const kill = child.kill.bind(child);
    child.kill = (...a) => { rec.killedByPi = true; return kill(...a); };
    return child;
};
require("node:module").syncBuiltinESMExports();

const dist = join(root, "dist/core");
const imp = (rel) => import(pathToFileURL(join(dist, rel)).href);
const findMod = await imp("tools/find.js");
const grepMod = await imp("tools/grep.js");
const base = join(fixtureRoot, "c");
mkdirSync(base, { recursive: true });
const fwd = (s) => s.replace(/\\/g, "/");
const rgPath = join(agentDir, "bin", "rg" + exe);
const fdPath = join(agentDir, "bin", "fd" + exe);
const cases = [];

async function run(name, tool, argsIn, setup, opts = {}) {
    const cwd = join(base, name);
    mkdirSync(cwd, { recursive: true });
    const log = [];
    const put = (rel, data = "") => {
        const p = join(cwd, rel);
        mkdirSync(dirname(p), { recursive: true });
        const buf = Buffer.isBuffer(data) ? data : Buffer.from(data, "utf8");
        writeFileSync(p, buf);
        log.push({ op: "file", path: fwd(rel), base64: buf.toString("base64") });
    };
    const dir = (rel) => { mkdirSync(join(cwd, rel), { recursive: true }); log.push({ op: "dir", path: fwd(rel) }); };
    const files = (rel, names) => {
        mkdirSync(join(cwd, rel), { recursive: true });
        for (const n of names) writeFileSync(join(cwd, rel, n), "");
        log.push({ op: "files", path: fwd(rel), names });
    };
    if (setup) setup({ put, dir, files });
    const norm = (s) => typeof s === "string"
        ? s.toWellFormed().split(rgPath).join("$RG").split(fdPath).join("$FD").split(cwd).join("$CWD").split(fwd(cwd)).join("$CWD")
        : s;
    const normDeep = (v) => {
        if (typeof v === "string") return norm(v);
        if (Array.isArray(v)) return v.map(normDeep);
        if (v && typeof v === "object") return Object.fromEntries(Object.entries(v).map(([k, x]) => [k, normDeep(x)]));
        return v;
    };
    const sub = (v) => typeof v === "string" ? v.split("$CWD").join(cwd) : v;
    const real = Object.fromEntries(Object.entries(argsIn).map(([k, v]) => [k, sub(v)]));
    const def = tool === "find" ? findMod.createFindToolDefinition(cwd) : grepMod.createGrepToolDefinition(cwd);
    const runs = [];
    for (let i = 0; i < (opts.repeat ?? 1); i++) {
        spawnLog = [];
        let result;
        try {
            const r = await def.execute(`call-${name}`, real, undefined, () => {}, { cwd });
            result = { content: normDeep(r.content), details: normDeep(r.details ?? null), isError: false };
        } catch (e) {
            result = { content: [{ type: "text", text: norm(e instanceof Error ? e.message : String(e)) }], details: {}, isError: true };
        }
        // Raw child output keeps the case directory out of the reference: $CWD plain, $CWDESC JSON-escaped, $CWDFWD with forward slashes (fd prints those).
        const rawNorm = (chunks) => Buffer.from(Buffer.concat(chunks).toString("latin1").split(cwd.split("\\").join("\\\\")).join("$CWDESC").split(cwd).join("$CWD").split(fwd(cwd)).join("$CWDFWD"), "latin1");
        const spawns = spawnLog.map((s) => ({
            tool: s.file === rgPath ? "rg" : s.file === fdPath ? "fd" : "other",
            args: s.args.map(norm), cwd: s.cwd, exit: s.exit, signal: s.signal, killedByPi: s.killedByPi, error: s.error,
            stdoutBase64: rawNorm(s.stdout).toString("base64"), stderrBase64: rawNorm(s.stderr).toString("base64"),
        }));
        runs.push({ result, spawns });
    }
    // An `unordered` case is recorded only if every repeat agrees after sorting; the first run is the record.
    const first = runs[0];
    if (opts.repeat && opts.repeat > 1) {
        const key = (r) => JSON.stringify(r.result.content[0].text.split("\n").sort());
        for (const r of runs) if (key(r) !== key(first)) throw new Error(`case ${name} is not stable after sorting`);
    }
    cases.push({ name, tool, args: argsIn, setup: log, unordered: !!opts.unordered, ...first });
}
const lines = (n, f) => Array.from({ length: n }, (_, i) => f(i)).join("\n") + "\n";
const names = (n, f) => Array.from({ length: n }, (_, i) => f(i));
const pad = (i, w) => String(i).padStart(w, "0");

// ================= find =================
const tree = ({ put, dir }) => { put("a.ts", ""); put("b.js", ""); put("src/c.ts", ""); put("src/d.spec.ts", ""); put("src/deep/e.spec.ts", ""); put("data/x.json", "{}"); put("data/sub/y.json", "{}"); put("README.md", ""); dir("emptydir"); };
await run("find-basic-ts", "find", { pattern: "*.ts" }, tree);
await run("find-no-match", "find", { pattern: "*.nothing" }, tree);
await run("find-missing-path", "find", { pattern: "*.ts", path: "nope" }, tree);
await run("find-file-as-path", "find", { pattern: "*.ts", path: "a.ts" }, tree);
await run("find-star-star-json", "find", { pattern: "**/*.json" }, tree);
await run("find-path-pattern-spec", "find", { pattern: "src/**/*.spec.ts" }, tree);
await run("find-path-pattern-star", "find", { pattern: "src/*.ts" }, tree);
await run("find-star-star-only", "find", { pattern: "**" }, tree);
await run("find-star", "find", { pattern: "*" }, tree);
await run("find-braces", "find", { pattern: "*.{ts,js}" }, tree);
await run("find-class", "find", { pattern: "[ab].*" }, tree);
await run("find-question", "find", { pattern: "?.ts" }, tree);
await run("find-smart-case-upper", "find", { pattern: "*.TS" }, ({ put }) => { put("a.ts", ""); put("B.TS", ""); });
await run("find-smart-case-lower", "find", { pattern: "readme*" }, ({ put }) => { put("README.md", ""); put("Readme.txt", ""); });
await run("find-subdir-path", "find", { pattern: "*.ts", path: "src" }, tree);
await run("find-trailing-slash-path", "find", { pattern: "*.ts", path: "src/" }, tree);
await run("find-abs-path", "find", { pattern: "*.ts", path: "$CWD/src" }, tree);
await run("find-at-path", "find", { pattern: "*.ts", path: "@src" }, tree);
await run("find-dirs-trailing-slash", "find", { pattern: "*dir*" }, tree);
await run("find-gitignore-no-marker", "find", { pattern: "*.log" }, ({ put }) => { put(".gitignore", "*.log\n"); put("a.log", ""); put("b.txt", ""); });
await run("find-gitignore-with-marker", "find", { pattern: "*.log" }, ({ put, dir }) => { dir(".git"); put(".gitignore", "*.log\n"); put("a.log", ""); put("b.txt", ""); });
await run("find-gitignore-nested", "find", { pattern: "*.tmp" }, ({ put, dir }) => { dir(".git"); put("sub/.gitignore", "*.tmp\n"); put("sub/a.tmp", ""); put("top.tmp", ""); });
await run("find-dot-ignore", "find", { pattern: "*.dat" }, ({ put }) => { put(".ignore", "*.dat\n"); put("a.dat", ""); put("b.dat", ""); });
await run("find-fdignore", "find", { pattern: "*.bin" }, ({ put }) => { put(".fdignore", "*.bin\n"); put("a.bin", ""); put("b.txt", ""); });
await run("find-hidden", "find", { pattern: ".*" }, ({ put }) => { put(".hidden", ""); put("visible", ""); put(".hiddendir/inner", ""); });
await run("find-dot-git-contents", "find", { pattern: "HEAD" }, ({ put }) => { put(".git/HEAD", "ref: refs/heads/main\n"); put("HEAD2", ""); });
await run("find-node-modules-not-special", "find", { pattern: "*.js" }, ({ put }) => { put("node_modules/p/i.js", ""); put("a.js", ""); });
await run("find-limit-1", "find", { pattern: "*.ts", limit: 1 }, tree);
await run("find-limit-0", "find", { pattern: "*.ts", limit: 0 }, tree);
await run("find-limit-negative", "find", { pattern: "*.ts", limit: -1 }, tree);
await run("find-limit-fraction", "find", { pattern: "*.ts", limit: 2.5 }, tree);
await run("find-limit-equals-count", "find", { pattern: "*.ts", limit: 4 }, tree);
await run("find-limit-3-of-many", "find", { pattern: "*.txt", limit: 3 }, ({ files }) => files("", names(8, (i) => `f${i}.txt`)));
await run("find-default-1200-files", "find", { pattern: "*.dat", limit: 5000 }, ({ files }) => files("", names(1200, (i) => `n${pad(i, 4)}.dat`)), { unordered: true, repeat: 3 });
await run("find-long-names-bytes-notice", "find", { pattern: "*.long", limit: 2000 }, ({ files }) => files("", names(1000, (i) => `${"w".repeat(60)}${pad(i, 4)}.long`)), { unordered: true, repeat: 3 });
await run("find-spaces-unicode-names", "find", { pattern: "*.txt" }, ({ put }) => { put("a b.txt", ""); put("日本語.txt", ""); put("é.txt", ""); });
await run("find-u2028-name", "find", { pattern: "*.u" }, ({ put }) => { put("a b.u", ""); put("c.u", ""); });
await run("find-nul-pattern", "find", { pattern: "a\u0000b" }, tree);
await run("find-huge-pattern", "find", { pattern: "x".repeat(40000) }, tree);
await run("find-empty-pattern", "find", { pattern: "" }, tree);
await run("find-bad-glob", "find", { pattern: "[" }, tree);

// ================= grep =================
const gfiles = ({ put }) => { put("a.txt", "alpha\nbeta needle\ngamma\n"); put("sub/b.txt", "needle one\nneedle two\n"); put("c.md", "no match here\n"); };
await run("grep-single-file-hit", "grep", { pattern: "needle", path: "a.txt" }, gfiles);
await run("grep-no-match", "grep", { pattern: "zzzzz" }, gfiles);
await run("grep-dir-several-files", "grep", { pattern: "needle" }, gfiles, { unordered: true, repeat: 3 });
await run("grep-file-path-basename", "grep", { pattern: "needle", path: "sub/b.txt" }, gfiles);
await run("grep-missing-path", "grep", { pattern: "x", path: "nope" }, gfiles);
await run("grep-subdir", "grep", { pattern: "needle", path: "sub" }, gfiles);
await run("grep-abs-path", "grep", { pattern: "needle", path: "$CWD/sub" }, gfiles);
await run("grep-ignore-case", "grep", { pattern: "NEEDLE", path: "a.txt", ignoreCase: true }, gfiles);
await run("grep-case-sensitive-miss", "grep", { pattern: "NEEDLE", path: "a.txt" }, gfiles);
await run("grep-literal-metachar", "grep", { pattern: "a.b(c)", path: "m.txt", literal: true }, ({ put }) => put("m.txt", "xa.b(c)y\naxbxc\n"));
await run("grep-regex-digits", "grep", { pattern: "\\d+", path: "n.txt" }, ({ put }) => put("n.txt", "abc 123 def\nnone\n9\n"));
await run("grep-invalid-regex", "grep", { pattern: "(", path: "a.txt" }, gfiles);
await run("grep-glob-ts", "grep", { pattern: "x", glob: "*.ts" }, ({ put }) => { put("a.ts", "x\n"); put("b.js", "x\n"); }, { unordered: true, repeat: 3 });
await run("grep-glob-negate", "grep", { pattern: "x", glob: "!*.md" }, ({ put }) => { put("a.txt", "x\n"); put("b.md", "x\n"); }, { unordered: true, repeat: 3 });
await run("grep-glob-recursive-spec", "grep", { pattern: "x", glob: "**/*.spec.ts" }, ({ put }) => { put("src/a.spec.ts", "x\n"); put("src/b.ts", "x\n"); }, { unordered: true, repeat: 3 });
await run("grep-glob-invalid", "grep", { pattern: "x", glob: "[" }, gfiles);
await run("grep-context-1", "grep", { pattern: "m", path: "c.txt", context: 1 }, ({ put }) => put("c.txt", lines(7, (i) => (i === 3 ? "m" : `l${i + 1}`))));
await run("grep-context-2-overlap", "grep", { pattern: "m", path: "c.txt", context: 2 }, ({ put }) => put("c.txt", "m\nx\nm\ny\nz\n"));
await run("grep-context-file-start-end", "grep", { pattern: "e", path: "c.txt", context: 3 }, ({ put }) => put("c.txt", "e\nb\nc\nd\ne\n"));
await run("grep-context-crlf", "grep", { pattern: "m", path: "c.txt", context: 1 }, ({ put }) => put("c.txt", "a\r\nm\r\nb\r\n"));
await run("grep-context-lone-cr", "grep", { pattern: "m", path: "c.txt", context: 1 }, ({ put }) => put("c.txt", "a\rm\rb\nm\n"));
await run("grep-context-bom", "grep", { pattern: "m", path: "c.txt", context: 1 }, ({ put }) => put("c.txt", "﻿m\nb\n"));
await run("grep-bom-no-context", "grep", { pattern: "m", path: "c.txt" }, ({ put }) => put("c.txt", "﻿m\nb\n"));
await run("grep-crlf-no-context", "grep", { pattern: "m", path: "c.txt" }, ({ put }) => put("c.txt", "m\r\nb\r\n"));
await run("grep-context-fraction", "grep", { pattern: "m", path: "c.txt", context: 1.5 }, ({ put }) => put("c.txt", "a\nb\nc\nm\nd\ne\nf\n"));
await run("grep-context-negative", "grep", { pattern: "m", path: "c.txt", context: -2 }, ({ put }) => put("c.txt", "a\nm\nb\n"));
await run("grep-context-huge", "grep", { pattern: "m", path: "c.txt", context: 1e12 }, ({ put }) => put("c.txt", "a\nm\nb\n"));
await run("grep-non-utf8-no-context", "grep", { pattern: "needle", path: "b.bin" }, ({ put }) => put("b.bin", Buffer.from([0x61, 0xff, 0x20, 0x6e, 0x65, 0x65, 0x64, 0x6c, 0x65, 0x0a])));
await run("grep-non-utf8-context", "grep", { pattern: "needle", path: "b.bin", context: 1 }, ({ put }) => put("b.bin", Buffer.from([0x61, 0xff, 0x20, 0x6e, 0x65, 0x65, 0x64, 0x6c, 0x65, 0x0a])));
await run("grep-limit-default-150-hits", "grep", { pattern: "hit", path: "h.txt" }, ({ put }) => put("h.txt", lines(150, (i) => `hit ${i}`)));
await run("grep-limit-1", "grep", { pattern: "hit", path: "h.txt", limit: 1 }, ({ put }) => put("h.txt", lines(5, (i) => `hit ${i}`)));
await run("grep-limit-0", "grep", { pattern: "hit", path: "h.txt", limit: 0 }, ({ put }) => put("h.txt", lines(5, (i) => `hit ${i}`)));
await run("grep-limit-negative", "grep", { pattern: "hit", path: "h.txt", limit: -3 }, ({ put }) => put("h.txt", lines(5, (i) => `hit ${i}`)));
await run("grep-limit-fraction", "grep", { pattern: "hit", path: "h.txt", limit: 2.5 }, ({ put }) => put("h.txt", lines(5, (i) => `hit ${i}`)));
await run("grep-limit-equals-hits", "grep", { pattern: "hit", path: "h.txt", limit: 5 }, ({ put }) => put("h.txt", lines(5, (i) => `hit ${i}`)));
await run("grep-long-line-truncated", "grep", { pattern: "needle", path: "l.txt" }, ({ put }) => put("l.txt", "x".repeat(600) + " needle\nshort needle\n"));
await run("grep-long-line-exact-500", "grep", { pattern: "n", path: "l.txt" }, ({ put }) => put("l.txt", "n" + "x".repeat(499) + "\nn" + "x".repeat(500) + "\n"));
await run("grep-surrogate-on-cut", "grep", { pattern: "q", path: "l.txt" }, ({ put }) => put("l.txt", "q" + "a".repeat(498) + "😀tail\n"));
await run("grep-three-notices", "grep", { pattern: "needle", path: "l.txt", limit: 80 }, ({ put }) => put("l.txt", lines(200, (i) => `needle ${"y".repeat(700)} ${i}`)));
await run("grep-bytes-notice", "grep", { pattern: "needle", path: "l.txt", limit: 200 }, ({ put }) => put("l.txt", lines(200, (i) => `needle ${"y".repeat(400)} ${i}`)));
await run("grep-gitignore-no-marker", "grep", { pattern: "x" }, ({ put }) => { put(".gitignore", "ig.txt\n"); put("ig.txt", "x\n"); put("ok.txt", "x\n"); }, { unordered: true, repeat: 3 });
await run("grep-gitignore-with-marker", "grep", { pattern: "x" }, ({ put, dir }) => { dir(".git"); put(".gitignore", "ig.txt\n"); put("ig.txt", "x\n"); put("ok.txt", "x\n"); }, { unordered: true, repeat: 3 });
await run("grep-hidden-and-dot-git", "grep", { pattern: "x" }, ({ put }) => { put(".hid.txt", "x\n"); put(".git/config", "x\n"); }, { unordered: true, repeat: 3 });
await run("grep-ignore-file", "grep", { pattern: "x" }, ({ put }) => { put(".ignore", "i.txt\n"); put("i.txt", "x\n"); put("k.txt", "x\n"); }, { unordered: true, repeat: 3 });
await run("grep-binary-nul-dir", "grep", { pattern: "needle" }, ({ put }) => { put("bin.dat", Buffer.from("needle\u0000more\n")); put("t.txt", "needle\n"); }, { unordered: true, repeat: 3 });
await run("grep-binary-nul-file", "grep", { pattern: "needle", path: "bin.dat" }, ({ put }) => put("bin.dat", Buffer.from("needle\u0000more\n")));
await run("grep-u2028-line", "grep", { pattern: "needle", path: "u.txt" }, ({ put }) => put("u.txt", "a needle b\n"));
await run("grep-json-hostile", "grep", { pattern: "q", path: "j.txt" }, ({ put }) => put("j.txt", 'q "quoted" \\ back\tslash \u0001 ctl\n'));
await run("grep-names-spaces-unicode", "grep", { pattern: "x", path: "." }, ({ put }) => { put("a b/日本.txt", "x\n"); }, {});
await run("grep-nested-display-and-dotdot-name", "grep", { pattern: "x" }, ({ put }) => { put("..x", "x\n"); put("d/e/f.txt", "x\n"); }, { unordered: true, repeat: 3 });
await run("grep-nul-pattern", "grep", { pattern: "a\u0000b", path: "a.txt" }, gfiles);
await run("grep-huge-pattern", "grep", { pattern: "x".repeat(40000), path: "a.txt" }, gfiles);
await run("grep-empty-pattern-file", "grep", { pattern: "", path: "a.txt" }, gfiles);
await run("grep-dash-pattern", "grep", { pattern: "-n", path: "d.txt", literal: true }, ({ put }) => put("d.txt", "a -n b\n"));

const hash = (p) => sha(readFileSync(p));
const doc = {
    kind: "pi-search-oracle",
    platform: win ? "win32" : "posix",
    arch: process.arch,
    node: process.version,
    piPackage: JSON.parse(readFileSync(join(root, "package.json"), "utf8")).version,
    pins: { rg: { version: "15.2.0", sha256: hash(rgPath) }, fd: { version: "10.4.2", sha256: hash(fdPath) } },
    sources: Object.fromEntries(["tools/grep.js", "tools/find.js", "tools/truncate.js", "tools/path-utils.js"].map((f) => [f, hash(join(dist, f))])),
    cases,
};
// Cases whose output order or surviving results depend on the binaries' parallel walks are compared in a
// canonical form by --check: sorted lines, key names of details, spawn argv only.
const volatileCase = (c) => c.unordered || c.name.startsWith("find-limit") || c.spawns.some((sp) => sp.killedByPi);
// rg's --json summary event carries elapsed times, so raw child output is never byte-stable: --check drops it
// (the replay tests use the recorded bytes, not the re-recorded ones) and keeps argv, exit status and the result.
const canon = (d) => ({
    ...d,
    cases: d.cases.map((c) => {
        const spawns = c.spawns.map((sp) => ({ tool: sp.tool, args: sp.args, exit: sp.exit, killedByPi: sp.killedByPi, error: sp.error }));
        if (!volatileCase(c)) return { ...c, spawns };
        return {
            ...c,
            // `--max-results` keeps whichever results fd's parallel walk found first: only the count and the notice are stable.
            result: { ...c.result, content: c.result.content.map((b) => ({ ...b, text: c.name.startsWith("find-limit") ? [String(b.text.split("\n").length), ...b.text.split("\n").filter((l) => l.startsWith("["))] : b.text.split("\n").sort() })), details: c.result.details && Object.keys(c.result.details) },
            spawns: spawns.map((sp) => ({ tool: sp.tool, args: sp.args })),
        };
    }),
});
const text = JSON.stringify(doc, null, 1) + "\n";
if (check) {
    if (JSON.stringify(canon(JSON.parse(readFileSync(out, "utf8")))) !== JSON.stringify(canon(JSON.parse(text)))) {
        const tmp = join(fixtureRoot, "..", "search_oracle_check_" + process.pid + ".json");
        writeFileSync(tmp, text);
        const [ca, cb] = [canon(JSON.parse(readFileSync(out, "utf8"))), canon(JSON.parse(text))];
        for (let i = 0; i < ca.cases.length; i++) if (JSON.stringify(ca.cases[i]) !== JSON.stringify(cb.cases[i])) console.error(`differs: ${ca.cases[i].name}`);
        for (const k of Object.keys(ca)) if (k !== "cases" && JSON.stringify(ca[k]) !== JSON.stringify(cb[k])) console.error(`differs: top-level ${k}`);
        console.error(`MISMATCH: wrote ${tmp}`);
        process.exit(1);
    }
    console.log(`ok: ${cases.length} cases match ${out}`);
} else {
    writeFileSync(out, text);
    console.log(`wrote ${out}: ${cases.length} cases, sha256 ${sha(text)}`);
}
