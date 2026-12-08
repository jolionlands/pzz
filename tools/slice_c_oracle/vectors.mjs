// Slice C vectors: Pi's `truncateHead` (dist/core/tools/truncate.js) over random and adversarial row lists,
// for pz's streaming HeadAccumulator. maxLines is Number.MAX_SAFE_INTEGER as in ls/grep/find.
//
// usage: node vectors.mjs <pi package root> <out.json>
//        node vectors.mjs --check <pi package root> <ref.json>
import { writeFileSync, readFileSync } from "node:fs";
import { createHash } from "node:crypto";
import { pathToFileURL } from "node:url";
import { join } from "node:path";

const args = process.argv.slice(2);
const check = args[0] === "--check";
if (check) args.shift();
const [root, out] = args;
const { truncateHead } = await import(pathToFileURL(join(root, "dist/core/tools/truncate.js")).href);
let seed = 0x2545f491;
const rnd = () => { seed ^= seed << 13; seed >>>= 0; seed ^= seed >>> 17; seed ^= seed << 5; seed >>>= 0; return seed / 4294967296; };
const pick = (n) => Math.floor(rnd() * n);
const alphabet = ["a", "b", "x", " ", "é", "日", "\u{1F600}", "\n", "\r", "\t", "-"];
const randRow = (maxLen) => {
    const n = pick(maxLen + 1);
    let s = "";
    for (let i = 0; i < n; i++) s += alphabet[pick(alphabet.length)];
    return s;
};
const b64 = (s) => Buffer.from(s, "utf8").toString("base64");
const vectors = [];
const add = (name, rows, maxBytes) => {
    const text = rows.join("\n");
    const r = truncateHead(text, { maxLines: Number.MAX_SAFE_INTEGER, maxBytes });
    vectors.push({
        name, maxBytes, rows: rows.map(b64),
        result: {
            content: b64(r.content), truncated: r.truncated, truncatedBy: r.truncatedBy,
            totalLines: r.totalLines, totalBytes: r.totalBytes, outputLines: r.outputLines, outputBytes: r.outputBytes,
            lastLinePartial: r.lastLinePartial, firstLineExceedsLimit: r.firstLineExceedsLimit, maxLines: r.maxLines, maxBytes: r.maxBytes,
        },
    });
};
const M = 51200;
add("empty-list", [], M);
add("one-empty-row", [""], M);
add("two-empty-rows", ["", ""], M);
add("trailing-newline-row", ["a\n"], M);
add("only-newlines", ["\n", "\n", "\n"], M);
add("small", ["a", "b", "c"], M);
for (const len of [M - 1, M, M + 1, M + 2]) add(`one-row-${len}`, ["x".repeat(len)], M);
for (const len of [M - 1, M, M + 1]) add(`row-then-small-${len}`, ["y".repeat(len), "z"], M);
add("exact-fit-two-rows", ["a".repeat(M - 3), "bb"], M); // M-3 + 1 + 2 = M
add("one-over-two-rows", ["a".repeat(M - 3), "bbb"], M); // M+1
add("exact-fit-then-newline-row", ["a".repeat(M - 1), ""], M); // text = a*(M-1) + "\n"  (M bytes, ends with newline)
add("newline-after-limit", ["a".repeat(M), ""], M); // M+1 bytes, ends with newline: lines = 1, fits, truncatedBy stays "lines"
add("newline-after-limit-2", ["a".repeat(M), "", ""], M);
add("multibyte-boundary", ["日".repeat(Math.floor(M / 3)), "é"], M);
add("multibyte-boundary-2", ["日".repeat(Math.floor(M / 3) + 1)], M);
add("many-short-rows", Array.from({ length: 6000 }, (_, i) => String(i).padEnd(12, ".")), M);
add("many-empty-rows", Array.from({ length: 52000 }, () => ""), M);
add("row-with-embedded-newlines", Array.from({ length: 3000 }, (_, i) => `a${i}\nb${i}\n`), M);
add("long-first-line-with-more", ["q".repeat(M + 10), "next"], M);
add("crlf-rows", Array.from({ length: 20000 }, (_, i) => `row ${i}\r`), M);
for (let i = 0; i < 400; i++) {
    const maxBytes = 1 + pick(40);
    const rows = Array.from({ length: pick(8) }, () => randRow(1 + pick(12)));
    add(`rand-small-${i}`, rows, maxBytes);
}
for (let i = 0; i < 14; i++) {
    const rows = Array.from({ length: 1 + pick(500) }, () => randRow(1 + pick(200)));
    add(`rand-big-${i}`, rows, M);
}
const doc = { kind: "pi-truncate-head-vectors", node: process.version, truncateJsSha256: createHash("sha256").update(readFileSync(join(root, "dist/core/tools/truncate.js"))).digest("hex"), vectors };
const text = JSON.stringify(doc) + "\n";
if (check) {
    if (readFileSync(out, "utf8") !== text) { console.error("MISMATCH in " + out); process.exit(1); }
    console.log(`ok: ${vectors.length} vectors match ${out}`);
} else {
    writeFileSync(out, text);
    console.log(`wrote ${out}: ${vectors.length} vectors`);
}
