// Unit vectors for CORE B (evidence only): the pure functions behind Pi's read, write, edit and bash.
//
// Runs the installed functions over generated inputs and records their output:
//   paths.normalizePath / resolvePath   dist/utils/paths.js
//   tail.truncateTail                   dist/core/tools/truncate.js
//   acc.OutputAccumulator               dist/core/tools/output-accumulator.js (random byte-level chunk splits,
//                                       invalid UTF-8, small limits so the rolling tail trims)
//   prepareEdit.prepareArguments        dist/core/tools/edit.js
//
// usage: node vectors.mjs <pi package root> <out.json>
// Run with synthetic HOME, USERPROFILE, APPDATA, TEMP, TMP and PI_CODING_AGENT_DIR (no Pi profile is read);
// the accumulator opens spill files in TEMP.
import { writeFileSync, readFileSync, mkdirSync } from "node:fs";
import { createHash } from "node:crypto";
import { pathToFileURL } from "node:url";
import { join } from "node:path";

const [root, out] = process.argv.slice(2);
const dist = join(root, "dist");
const imp = (rel) => import(pathToFileURL(join(dist, rel)).href);
const pathsMod = await imp("utils/paths.js");
const truncMod = await imp("core/tools/truncate.js");
const accMod = await imp("core/tools/output-accumulator.js");
const toolsMod = await imp("core/tools/index.js");
const sha = (rel) => createHash("sha256").update(readFileSync(join(dist, rel))).digest("hex");

// Deterministic generator (mulberry32).
let seed = 0x5eed1234;
function rnd() {
    seed |= 0; seed = (seed + 0x6D2B79F5) | 0;
    let t = Math.imul(seed ^ (seed >>> 15), 1 | seed);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
}
const pick = (xs) => xs[Math.floor(rnd() * xs.length)];
const int = (lo, hi) => lo + Math.floor(rnd() * (hi - lo + 1));

// ---- paths ----
const HOME = "C:\\Users\\oracle";
const normInputs = [
    "a.txt", "@a.txt", "@@a.txt", "a\u00a0b.txt", "a\u2003b\u202fc\u3000d", "\u00a0lead", "~", "~/x", "~\\x", "~x", "~/", "~/a/../b",
    "/c/Users/x", "/c", "/c/", "/C/Users", "/mnt/c/x/y", "/MNT/D/z", "/cygdrive/e/q", "/cygdrive/e", "/mnt/c", "/mnt", "/mnt/", "/cygdrive/",
    "//server/share/x", "/c\\x", "/cc/x", "/c/a\nb", "/1/x", "/mnt/1/x", "C:\\x\\y", "C:/x/y", "\\\\server\\share", "./a", "../a", "a/../b", "a//b", "@/c/x",
    "@~/x", "/", "/mnt/c//x", "/c/x y/z", "file:///C:/x", "",
];
const normalize = normInputs.map((input) => ({
    input,
    plain: pathsMod.normalizePath(input, { homeDir: HOME }),
    full: pathsMod.normalizePath(input, { normalizeUnicodeSpaces: true, stripAtPrefix: true, homeDir: HOME }),
}));
const BASE = "C:\\work\\proj";
const resolveInputs = normInputs.filter((x) => !x.startsWith("file:") && x !== "");
const resolve = resolveInputs.map((input) => ({
    input,
    resolved: pathsMod.resolvePath(input, BASE, { normalizeUnicodeSpaces: true, stripAtPrefix: true, homeDir: HOME }),
}));
resolve.push({ input: "a.txt", base: "c:\\lower\\case", resolved: pathsMod.resolvePath("a.txt", "c:\\lower\\case", { normalizeUnicodeSpaces: true, stripAtPrefix: true, homeDir: HOME }) });
resolve.push({ input: "x", base: "C:\\", resolved: pathsMod.resolvePath("x", "C:\\", { normalizeUnicodeSpaces: true, stripAtPrefix: true, homeDir: HOME }) });
resolve.push({ input: "..\\..\\..\\..\\x", base: "C:\\a\\b", resolved: pathsMod.resolvePath("..\\..\\..\\..\\x", "C:\\a\\b", { normalizeUnicodeSpaces: true, stripAtPrefix: true, homeDir: HOME }) });

// ---- text generator ----
const pieces = ["a", "bb", "ccc", "hello", " ", "\t", "\n", "\n", "\n", "\r\n", "\r", "\u00e9", "\u65e5\u672c", "\ud83d\ude00", "\u0000", "x".repeat(20), "y".repeat(70)];
function genText() {
    const n = int(0, 40);
    let t = "";
    for (let i = 0; i < n; i++) t += pick(pieces);
    return t;
}

// ---- truncateTail ----
const limits = [[2, 8], [3, 16], [5, 32], [10, 64], [4, 10], [1, 5], [2000, 51200], [2, 100]];
const tail = [];
const fixedTexts = ["", "\n", "\n\n", "a", "a\n", "a\nb", "a\nb\n", "abc\ndefgh\n", "\u65e5\u672c\u8a9e\u306e\u30c6\u30ad\u30b9\u30c8\n12345\n", "x".repeat(100), "x".repeat(100) + "\n", "line\n" + "z".repeat(30)];
for (const t of fixedTexts) for (const [ml, mb] of limits) tail.push({ text: t, maxLines: ml, maxBytes: mb });
for (let i = 0; i < 160; i++) {
    const [ml, mb] = pick(limits);
    tail.push({ text: genText(), maxLines: ml, maxBytes: mb });
}
for (const v of tail) {
    const r = truncMod.truncateTail(v.text, { maxLines: v.maxLines, maxBytes: v.maxBytes });
    v.result = r;
    v.json = JSON.stringify(r);
}

// ---- OutputAccumulator ----
function genBytes() {
    const text = genText();
    let bytes = Buffer.from(text, "utf8");
    // Now and then damage the stream: invalid bytes, a cut multi-byte sequence.
    const damage = rnd();
    if (damage < 0.2) bytes = Buffer.concat([bytes, Buffer.from([0xff])]);
    else if (damage < 0.35) bytes = Buffer.concat([Buffer.from([0xe6, 0x97]), bytes]);
    else if (damage < 0.5) bytes = Buffer.concat([bytes, Buffer.from([0xf0, 0x9f, 0x98])]);
    else if (damage < 0.6 && bytes.length > 2) bytes[int(0, bytes.length - 1)] = 0x80;
    return bytes;
}
function splitRandom(bytes) {
    const chunks = [];
    let at = 0;
    while (at < bytes.length) {
        const len = pick([1, 1, 2, 3, 5, 8, 13, 40, 200]);
        chunks.push(bytes.subarray(at, Math.min(bytes.length, at + len)));
        at += len;
    }
    return chunks;
}
const accLimits = [[2, 8], [3, 16], [5, 32], [10, 64], [4, 10], [2000, 51200], [3, 6]];
const acc = [];
for (let i = 0; i < 220; i++) {
    const [ml, mb] = pick(accLimits);
    // Repeat a block so the text outgrows the rolling tail (4 x max bytes) of the small limits.
    const base = genBytes();
    const reps = pick([1, 1, 2, 5, 20]);
    const bytes = Buffer.concat(Array.from({ length: mb > 1000 ? 1 : reps }, () => base));
    const chunks = splitRandom(bytes);
    const a = new accMod.OutputAccumulator({ maxLines: ml, maxBytes: mb, tempFilePrefix: "vec" });
    for (const c of chunks) a.append(c);
    a.finish();
    const snap = a.snapshot({ persistIfTruncated: false });
    const used = a.tempFilePath !== undefined;
    await a.closeTempFile();
    const { content, ...truncation } = snap.truncation;
    acc.push({
        maxLines: ml, maxBytes: mb,
        chunks: chunks.map((c) => Buffer.from(c).toString("base64")),
        content: snap.content, truncation, json: JSON.stringify(snap.truncation), lastLineBytes: a.getLastLineBytes(), tempFileUsed: used,
        totalRawBytes: bytes.length,
    });
}

// ---- formatSize ----
const sizes = [0, 1, 1023, 1024, 1025, 1280, 1536, 1792, 2048 - 1, 51200, 52429, 100000, 1048575, 1048576, 1048576 + 52428, 1048576 + 52429, 1572864, 5242879, 5242880, 9 * 1024 * 1024 + 512 * 1024 + 51];
for (let i = 0; i < 200; i++) sizes.push(int(0, 20 * 1024 * 1024));
const formatSize = sizes.map((bytes) => ({ bytes, text: truncMod.formatSize(bytes) }));

// ---- prepareArguments of edit ----
const edit = (Array.isArray(toolsMod.createAllToolDefinitions("C:\\x")) ? toolsMod.createAllToolDefinitions("C:\\x") : Object.values(toolsMod.createAllToolDefinitions("C:\\x"))).find((d) => d.name === "edit");
const one = { oldText: "a", newText: "b" };
const prepInputs = [
    { path: "p", edits: [one] },
    { path: "p", edits: one },
    { path: "p", edits: JSON.stringify([one]) },
    { path: "p", edits: JSON.stringify(one) },
    { path: "p", edits: "not json" },
    { path: "p", edits: JSON.stringify("text") },
    { path: "p", edits: JSON.stringify(null) },
    { path: "p", edits: JSON.stringify([]) },
    { path: "p", edits: "[1,2" },
    { path: "p", oldText: "a", newText: "b" },
    { path: "p", oldText: "a", newText: "b", edits: [one] },
    { path: "p", oldText: "a", newText: "b", edits: one },
    { path: "p", oldText: "a", newText: "b", edits: JSON.stringify([one, one]) },
    { path: "p", oldText: "a", newText: "b", edits: "nope" },
    { path: "p", oldText: "a", newText: "b", edits: [] },
    { path: "p", oldText: "a" },
    { path: "p", oldText: 1, newText: 2 },
    { oldText: "a", newText: "b", path: "p", extra: 1 },
    { edits: [one], path: "p", oldText: "a", newText: "b" },
    { path: "p", edits: { oldText: "a", newText: 1 } },
    { path: "p", edits: [one, { oldText: "c" }] },
    { path: "p", edits: { oldText: "a", newText: "b", more: true } },
    { path: "p", edits: [{ oldText: "a", newText: "b" }], oldText: "x", newText: "y" },
    { },
    { path: "p", edits: 5 },
    { path: "p", edits: null },
];
const prepareEdit = prepInputs.map((input) => {
    const copy = JSON.parse(JSON.stringify(input));
    return { input: JSON.stringify(input), output: JSON.stringify(edit.prepareArguments(copy)) };
});
// Roots that are not objects reach prepareArguments as they are.
for (const raw of ["null", "[]", "\"x\"", "7", "true"]) {
    prepareEdit.push({ input: raw, output: JSON.stringify(edit.prepareArguments(JSON.parse(raw))) });
}

const whole = {
    node: process.version,
    home: HOME, base: BASE,
    sources: { "utils/paths.js": sha("utils/paths.js"), "core/tools/truncate.js": sha("core/tools/truncate.js"), "core/tools/output-accumulator.js": sha("core/tools/output-accumulator.js"), "core/tools/edit.js": sha("core/tools/edit.js") },
    counts: { formatSize: formatSize.length, normalize: normalize.length, resolve: resolve.length, tail: tail.length, acc: acc.length, prepareEdit: prepareEdit.length },
    normalize, resolve, tail, acc, formatSize, prepareEdit,
};
// One line per vector keeps the file small and a diff readable.
const lines = Object.entries(whole).map(([key, value]) => (Array.isArray(value)
    ? JSON.stringify(key) + ":[\n" + value.map((v) => JSON.stringify(v)).join(",\n") + "\n]"
    : JSON.stringify(key) + ":" + JSON.stringify(value)));
writeFileSync(out, "{\n" + lines.join(",\n") + "\n}");
console.log("normalize", normalize.length, "resolve", resolve.length, "tail", tail.length, "acc", acc.length, "prepareEdit", prepareEdit.length,
    "tempUsed", acc.filter((a) => a.tempFileUsed).length, "truncated", acc.filter((a) => a.truncation.truncated).length,
    "partial", acc.filter((a) => a.truncation.lastLinePartial).length);
