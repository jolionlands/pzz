// Slice C oracle, increment 1: Pi 0.85.1 `ls` tool (dist/core/tools/ls.js) over small fixtures.
//
// It runs the installed tool definition's execute() (after pi-agent-core's argument preparation
// order: validate, then execute) and records what the model receives: the text, `details`, the
// error flag. A thrown error becomes {content:[{type:"text",text:message}], details:{}} as in
// pi-agent-core createErrorToolResult. It also records the collation model data (ASCII ranks and
// 3000 random ASCII string pairs compared with Pi's own comparator) that pz's `ls` order is tested
// against.
//
// usage:
//   node ls_oracle.mjs <pi package root> <fresh fixture root> <out.json>      record
//   node ls_oracle.mjs --check <pi package root> <fresh fixture root> <ref.json>   re-record to a temp
//        file and require byte equality with the committed reference (exit 1 on a difference)
// Run with synthetic HOME/USERPROFILE/APPDATA/TEMP/TMP; no Pi profile is read.
// The reference records `platform`: POSIX and win32 runs write different files (path separators).
import { writeFileSync, mkdirSync, readFileSync, existsSync, symlinkSync } from "node:fs";
import { createHash } from "node:crypto";
import { pathToFileURL } from "node:url";
import { join, dirname } from "node:path";
import { tmpdir } from "node:os";

const args = process.argv.slice(2);
const check = args[0] === "--check";
if (check) args.shift();
const [root, fixtureRoot, out] = args;
if (!root || !fixtureRoot || !out) throw new Error("usage: ls_oracle.mjs [--check] <pi root> <fixture root> <out|ref.json>");
if (existsSync(fixtureRoot)) throw new Error(`fixture root exists: ${fixtureRoot}`);
const dist = join(root, "dist/core");
const lsMod = await import(pathToFileURL(join(dist, "tools/ls.js")).href);
const sha = (b) => createHash("sha256").update(b).digest("hex");
const base = join(fixtureRoot, "c");
mkdirSync(base, { recursive: true });

const fwd = (s) => s.replace(/\\/g, "/");
const cases = [];

async function run(name, argsIn, setup, opts = {}) {
    // Links need privileges on Windows: those cases are recorded on POSIX only.
    if (opts.posixOnly && process.platform === "win32") return;
    const cwd = join(base, name);
    mkdirSync(cwd, { recursive: true });
    const log = [];
    const put = (rel, data = "") => {
        const p = join(cwd, rel);
        mkdirSync(dirname(p), { recursive: true });
        writeFileSync(p, data);
        log.push({ op: "file", path: fwd(rel), base64: Buffer.from(data).toString("base64") });
    };
    const dir = (rel) => {
        mkdirSync(join(cwd, rel), { recursive: true });
        log.push({ op: "dir", path: fwd(rel) });
    };
    const files = (rel, names) => {
        mkdirSync(join(cwd, rel), { recursive: true });
        for (const n of names) writeFileSync(join(cwd, rel, n), "");
        log.push({ op: "files", path: fwd(rel), names });
    };
    const link = (rel, target) => {
        symlinkSync(target, join(cwd, rel), "dir");
        log.push({ op: "link", path: fwd(rel), target });
    };
    if (setup) setup({ put, dir, files, link });
    const norm = (s) => typeof s === "string"
        ? s.split(cwd).join("$CWD").split(fwd(cwd)).join("$CWD").split(tmpdir()).join("$TMP")
        : s;
    const normDeep = (v) => {
        if (typeof v === "string") return norm(v);
        if (Array.isArray(v)) return v.map(normDeep);
        if (v && typeof v === "object") return Object.fromEntries(Object.entries(v).map(([k, x]) => [k, normDeep(x)]));
        return v;
    };
    const sub = (v) => typeof v === "string" ? v.split("$CWD").join(cwd) : v;
    const real = Object.fromEntries(Object.entries(argsIn).map(([k, v]) => [k, sub(v)]));
    const def = lsMod.createLsToolDefinition(cwd);
    let result;
    try {
        const r = await def.execute(`call-${name}`, real, undefined, () => {}, { cwd });
        result = { content: normDeep(r.content), details: normDeep(r.details ?? null), isError: false };
    } catch (e) {
        result = { content: [{ type: "text", text: norm(e instanceof Error ? e.message : String(e)) }], details: {}, isError: true };
    }
    cases.push({ name, args: argsIn, setup: log, posixOnly: !!opts.posixOnly, result });
}

const names = (n, f) => Array.from({ length: n }, (_, i) => f(i));
const pad = (i, w) => String(i).padStart(w, "0");

await run("ls-basic", {}, ({ put, dir }) => { put("b.txt", "b"); put("a.txt", "a"); put(".hidden", "h"); put("Zeta", "z"); dir("sub"); dir("Alpha"); });
await run("ls-empty", {}, () => {});
await run("ls-path-dot", { path: "." }, ({ put }) => { put("one", "1"); });
await run("ls-empty-string-path", { path: "" }, ({ put }) => { put("one", "1"); });
await run("ls-subdir", { path: "sub" }, ({ put, dir }) => { dir("sub"); put("sub/x.txt", "x"); put("sub/y/z.txt", "z"); put("top.txt", "t"); });
await run("ls-trailing-slash", { path: "sub/" }, ({ put }) => { put("sub/x.txt", "x"); });
await run("ls-dotdot", { path: "sub/../sub" }, ({ put }) => { put("sub/x.txt", "x"); });
await run("ls-at-prefix", { path: "@sub" }, ({ put }) => { put("sub/x.txt", "x"); });
await run("ls-absolute", { path: "$CWD/sub" }, ({ put }) => { put("sub/x.txt", "x"); });
await run("ls-file-path", { path: "f.txt" }, ({ put }) => { put("f.txt", "f"); });
await run("ls-missing", { path: "nope" }, ({ put }) => { put("a", ""); });
await run("x-ls-missing-nested", { path: "nope/deeper" }, () => {});
await run("x-ls-nul-path", { path: "a\u0000b" }, () => {});
await run("ls-limit-3-of-10", { limit: 3 }, ({ files }) => files("", names(10, (i) => `f${pad(i, 2)}`)));
await run("ls-limit-equals-count", { limit: 5 }, ({ files }) => files("", names(5, (i) => `f${i}`)));
await run("ls-limit-one-below-count", { limit: 4 }, ({ files }) => files("", names(5, (i) => `f${i}`)));
await run("ls-limit-zero", { limit: 0 }, ({ files }) => files("", names(3, (i) => `f${i}`)));
await run("ls-limit-negative", { limit: -1 }, ({ files }) => files("", names(3, (i) => `f${i}`)));
await run("ls-limit-fraction", { limit: 2.5 }, ({ files }) => files("", names(5, (i) => `f${i}`)));
await run("ls-limit-huge", { limit: 1e21 }, ({ files }) => files("", names(3, (i) => `f${i}`)));
await run("ls-limit-zero-empty", { limit: 0 }, () => {});
await run("ls-600-entries", {}, ({ files }) => files("", names(600, (i) => `e${pad(i, 4)}`)));
await run("ls-3000-long-names", { limit: 5000 }, ({ files }) => files("", names(3000, (i) => `n${pad(i, 5)}${"x".repeat(34)}`)));
await run("ls-both-notices", {}, ({ files }) => files("", names(600, (i) => `n${pad(i, 4)}${"y".repeat(95)}`)));
await run("ls-limit-fraction-bytes", { limit: 2000.5 }, ({ files }) => files("", names(1000, (i) => `m${pad(i, 4)}${"z".repeat(95)}`)));
await run("x-ls-first-name-over-limit", {}, ({ put }) => put("a".repeat(200) + ".txt", ""));
await run("x-ls-sort-ascii", {}, ({ files }) => files("", ["B", "a", "_x", ".hidden", "-dash", "1", "10", "2", "a.txt", "a_b", "ab", "C d", "~tilde", "#h", "z9", "Z10"]));
await run("x-ls-sort-case", {}, ({ files }) => files("", ["Beta", "alpha", "Gamma", "delta", "ALPHA2", "b"]));
await run("x-ls-sort-nonascii", {}, ({ files }) => files("", ["é", "e", "z", "ä", "Å", "日本", "\u{1F600}", "İ", "ñ", "n", "o"]));
await run("x-ls-sort-latin-accents", {}, ({ files }) => files("", ["resume", "résumé", "resumé", "Zebra", "zèbre", "cote", "côte", "coté", "côté"]));
// Names that tie under the collation (a control character is ignorable) keep libuv's byte order.
await run("x-ls-tie-ignorable", {}, ({ files }) => files("", ["ab", "a\u0002b", "a\u0001b", "aa", "b"]), { posixOnly: true });
// T3: no cwd wall. The directory is a sibling of the working directory.
await run("x-ls-outside-cwd", { path: "../x-ls-outside-cwd.outside" }, ({ files, dir }) => { files("../x-ls-outside-cwd.outside", ["out1.txt", "Out2.txt", "zz"]); dir("../x-ls-outside-cwd.outside/inner"); });
await run("x-ls-outside-cwd-absolute", { path: "$CWD/../x-ls-outside-cwd-absolute.outside" }, ({ files }) => files("../x-ls-outside-cwd-absolute.outside", ["only.txt"]));
await run("x-ls-dir-suffix-and-files", {}, ({ put, dir }) => { dir("d1"); dir("d2"); put("f1", ""); put("d3/inner", ""); });
await run("x-ls-symlink-dir", {}, ({ dir, link, put }) => { dir("real"); put("real/x", ""); link("lnk", "real"); put("plain", ""); }, { posixOnly: true });
await run("x-ls-broken-symlink", {}, ({ link, put }) => { put("plain", ""); link("dangling", "no-such-target"); }, { posixOnly: true });
await run("x-ls-spaces-unicode", { path: "dir with space" }, ({ put }) => { put("dir with space/a b.txt", ""); put("dir with space/日本語.txt", ""); });

// ---- collation model data (pz's ls order, tested without a filesystem) ----
const cmp = (a, b) => a.toLowerCase().localeCompare(b.toLowerCase());
const sign = (n) => (n < 0 ? -1 : n > 0 ? 1 : 0);
const lowers = [...new Set(Array.from({ length: 128 }, (_, c) => String.fromCharCode(c).toLowerCase()))];
// "a<c>" vs "a": a completely ignorable character leaves the string equal to its prefix.
const ignorable = new Set(lowers.filter((c) => cmp("a" + c, "a") === 0 && cmp("b" + c, "b") === 0));
const ranked = lowers.filter((c) => !ignorable.has(c)).sort(cmp);
const rank = new Array(128).fill(0);
let next = 0;
for (let i = 0; i < ranked.length; i++) {
    if (i === 0 || cmp(ranked[i - 1], ranked[i]) !== 0) next++;
    const c = ranked[i];
    for (let code = 0; code < 128; code++) if (String.fromCharCode(code).toLowerCase() === c) rank[code] = next;
}
// Deterministic PRNG: the vectors must be reproducible.
let seed = 0x9e3779b9;
const rnd = () => { seed ^= seed << 13; seed >>>= 0; seed ^= seed >>> 17; seed ^= seed << 5; seed >>>= 0; return seed / 4294967296; };
const randStr = () => {
    const n = 1 + Math.floor(rnd() * 6);
    let s = "";
    for (let i = 0; i < n; i++) s += String.fromCharCode(rnd() < 0.5 ? 0x61 + Math.floor(rnd() * 6) : Math.floor(rnd() * 128));
    return s;
};
const pairs = [];
for (let i = 0; i < 3000; i++) {
    const a = randStr();
    const b = rnd() < 0.2 ? a.toUpperCase() : randStr();
    pairs.push({ a: Buffer.from(a).toString("base64"), b: Buffer.from(b).toString("base64"), expect: sign(cmp(a, b)) });
}
const icu = process.versions.icu;
const doc = {
    kind: "pi-ls-oracle",
    platform: process.platform === "win32" ? "win32" : "posix",
    node: process.version,
    icu,
    unicode: process.versions.unicode,
    cldr: process.versions.cldr,
    locale: new Intl.Collator().resolvedOptions().locale,
    piPackage: JSON.parse(readFileSync(join(root, "package.json"), "utf8")).version,
    lsJsSha256: sha(readFileSync(join(dist, "tools/ls.js"))),
    truncateJsSha256: sha(readFileSync(join(dist, "tools/truncate.js"))),
    ascii: { rank, ignorable: [...ignorable].map((c) => c.charCodeAt(0)).sort((a, b) => a - b), pairs },
    cases,
};
const text = JSON.stringify(doc, null, 1) + "\n";
if (check) {
    const ref = readFileSync(out, "utf8");
    if (ref !== text) {
        const tmp = join(fixtureRoot, "..", "ls_oracle_check_" + process.pid + ".json");
        writeFileSync(tmp, text);
        console.error(`MISMATCH: re-recorded output differs from ${out}; wrote ${tmp}`);
        process.exit(1);
    }
    console.log(`ok: ${cases.length} cases and ${pairs.length} collation pairs match ${out}`);
} else {
    writeFileSync(out, text);
    console.log(`wrote ${out}: ${cases.length} cases, sha256 ${sha(text)}`);
}
