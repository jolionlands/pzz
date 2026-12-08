// Slice C vectors for pz's pure helpers behind find and grep: node:path relative/basename (win32 and posix),
// Pi's relativizeFindResultPath, truncateLine, and readline's line splitting.
// usage: node unit_vectors.mjs <pi package root> <out.json>   |   node unit_vectors.mjs --check <pi root> <ref.json>
// In the data below `|` stands for a backslash (kept out of the source so it survives any shell quoting).
import { writeFileSync, readFileSync } from "node:fs";
import { pathToFileURL } from "node:url";
import { join } from "node:path";
import path from "node:path";
import { createInterface } from "node:readline";
import { Readable } from "node:stream";

const args = process.argv.slice(2);
const check = args[0] === "--check";
if (check) args.shift();
const [root, out] = args;
const { relativizeFindResultPath } = await import(pathToFileURL(join(root, "dist/core/tools/find.js")).href);
const { truncateLine } = await import(pathToFileURL(join(root, "dist/core/tools/truncate.js")).href);
const BS = String.fromCharCode(92);
const w = (v) => v.split("|").join(BS);
const b64 = (s) => Buffer.from(s.toWellFormed(), "utf8").toString("base64");

const winPairs = [
    ["C:|a|b", "C:|a|b|c|d.ts"], ["C:|a|b", "C:|a|b|c|"], ["C:|a|b", "c:|A|B|x.ts"], ["C:|a|b", "C:|a|x"], ["C:|a|b", "C:|x|y"],
    ["C:|a|b", "D:|a|b"], ["C:|a|b", "C:|a|b"], ["C:|a|b|", "C:|a|b|f"], ["C:|", "C:|x"], ["C:|x", "C:|"], ["C:/a/b", "C:/a/b/c.ts"], ["C:|a|b", "C:/a/b/c/d.ts"],
    ["C:|a|..|b", "C:|b|c"], ["||srv|share|d", "||srv|share|d|e.ts"], ["C:|a|b", "C:|a|b|..x"], ["C:|a|b|c", "C:|a|d"], ["C:|a b|c", "C:|a b|c|日本.ts"],
].map((pair) => pair.map(w));
const posixPairs = [
    ["/a/b", "/a/b/c/d.ts"], ["/a/b", "/a/b/c/"], ["/a/b", "/a/x"], ["/a/b", "/x/y"], ["/a/b", "/a/b"], ["/", "/x"], ["/x", "/"], ["/a/b/", "/a/b/f"], ["/a/b", "/A/b"], ["/a//b", "/a/b/c"], ["/a/b/c", "/a/d"],
];
const relative = [
    ...winPairs.map(([f, t]) => ({ flavor: "win32", from: b64(f), to: b64(t), expect: b64(path.win32.relative(f, t)) })),
    ...posixPairs.map(([f, t]) => ({ flavor: "posix", from: b64(f), to: b64(t), expect: b64(path.posix.relative(f, t)) })),
];
const basenames = [];
for (const p of ["C:|a|b|c.txt", "C:|a|b|", "C:/a/b/c.txt", "c.txt", "C:|", "C:foo", "||srv|share|f", "a|b/c", "..x", "", "C:|a|日本.txt"].map(w)) basenames.push({ flavor: "win32", path: b64(p), expect: b64(path.win32.basename(p)) });
for (const p of ["/a/b/c.txt", "/a/b/", "c.txt", "/", "a|b".split("|").join(BS), "..x", ""]) basenames.push({ flavor: "posix", path: b64(p), expect: b64(path.posix.basename(p)) });
const relativize = [];
const winSearch = w("C:|proj|sub");
for (const r of ["C:|proj|sub|a.ts", "C:/proj/sub/a.ts", "C:|proj|sub|d|", "C:/proj/sub/d/", "c:|PROJ|sub|x", "relative/path.ts", "relative|path|", "C:|other|x.ts", "D:|x|y", "C:|proj|sub|..x"].map(w)) relativize.push({ flavor: "win32", result: b64(r), search: b64(winSearch), expect: b64(relativizeFindResultPath(r, winSearch, path.win32)) });
for (const r of ["/proj/sub/a.ts", "/proj/sub/d/", "rel/x.ts", "/other/x"]) relativize.push({ flavor: "posix", result: b64(r), search: b64("/proj/sub"), expect: b64(relativizeFindResultPath(r, "/proj/sub", path.posix)) });
const lineCases = ["short", "x".repeat(500), "x".repeat(501), "é".repeat(500), "é".repeat(501), "a".repeat(499) + "\u{1F600}tail", "a".repeat(498) + "\u{1F600}tail", "a".repeat(500) + "\u{1F600}", "\u{1F600}".repeat(300), "日".repeat(600), ""];
const truncate = lineCases.map((l) => { const r = truncateLine(l); return { line: b64(l), text: b64(r.text), wasTruncated: r.wasTruncated }; });
const rlInputs = ["a\nb\n", "a\r\nb", "a\rb\r", "\n\n", "a\u2028b\u2029c", "", "\r\n\r\n", "x\r", "a\n\nb", "abc", "\u2028", "é\nü"];
const readline = [];
for (const text of rlInputs) {
    const got = await new Promise((resolve) => {
        const rl = createInterface({ input: Readable.from([Buffer.from(text, "utf8")]) });
        const lines = [];
        rl.on("line", (l) => lines.push(l));
        rl.on("close", () => resolve(lines));
    });
    readline.push({ text: b64(text), lines: got.map(b64) });
}
const doc = { kind: "pi-search-unit-vectors", node: process.version, relative, basenames, relativize, truncate, readline };
const text = JSON.stringify(doc, null, 1) + "\n";
if (check) {
    if (readFileSync(out, "utf8") !== text) { console.error("MISMATCH " + out); process.exit(1); }
    console.log(`ok: vectors match ${out}`);
} else {
    writeFileSync(out, text);
    console.log(`wrote ${out}: ${relative.length} relative, ${basenames.length} basename, ${relativize.length} relativize, ${truncate.length} truncate, ${readline.length} readline`);
}
