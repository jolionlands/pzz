// Oracle for Pi 1.4.0's `formatToolDuration`
// (.pi-ref/1.4.0/pi-coding-agent/dist/core/tools/render-utils.js).
//
// Usage: node tools/pi_duration_oracle.mjs > src/core/tools/pi_duration_reference.json
//        node tools/pi_duration_oracle.mjs <path to Pi's render-utils.js> > ...
//
// The function is lifted verbatim out of Pi's shipped source and evaluated as
// written, so the fixture is Pi's own output and not a re-implementation of it.
import { readFileSync } from "node:fs";
import { createHash } from "node:crypto";
import path from "node:path";
import { fileURLToPath } from "node:url";

const here = path.dirname(fileURLToPath(import.meta.url));
const candidates = [
    process.argv[2],
    path.resolve(here, "..", ".pi-ref", "1.4.0", "pi-coding-agent", "dist", "core", "tools", "render-utils.js"),
].filter(Boolean);

let source = null;
for (const candidate of candidates) {
    try {
        source = readFileSync(candidate, "utf8");
        break;
    } catch {
        // try the next candidate
    }
}
if (source === null) {
    console.error(`Pi's render-utils.js not found (looked at: ${candidates.join(", ")})`);
    process.exit(1);
}

const match = source.match(/export function formatToolDuration\(ms\) \{[\s\S]*?\n\}/);
if (!match) {
    console.error("formatToolDuration not found in Pi's render-utils.js");
    process.exit(1);
}
const formatToolDuration = new Function(
    `${match[0].replace("export function", "function")}\nreturn formatToolDuration;`,
)();

const cases = new Map();
const add = (ms) => cases.set(ms, formatToolDuration(ms));

// Every millisecond of the first second and a bit.
for (let ms = 0; ms <= 1200; ms++) add(ms);
// Every exact half tenth: the values where `(ms / 1000).toFixed(1)` rounds.
for (let ms = 50; ms < 60000; ms += 100) add(ms);
// The minute threshold and its neighbourhood.
for (let ms = 59500; ms <= 60500; ms++) add(ms);
// The hour threshold and the hour range.
for (const ms of [
    3599999, 3600000, 3600001, 3601000, 3660000, 3661000, 3723000, 7199000, 7200000, 7200001, 7384000,
    86399999, 86400000, 90061000, 123456789, 359999999, 360000000, 999999999, 1000000000, 3599999999,
]) add(ms);
// The values the parity backlog's acceptance test names.
for (const ms of [400, 65000, 90000]) add(ms);

const out = [];
for (const ms of [...cases.keys()].sort((a, b) => a - b)) {
    out.push({ ms, text: cases.get(ms) });
}
const header = {
    kind: "pi-duration-oracle",
    piPackage: "1.4.0",
    node: process.version,
    sourceSha256: {
        "pi-coding-agent/dist/core/tools/render-utils.js": createHash("sha256").update(source).digest("hex"),
    },
};
const body = out.map((c) => `    {"ms":${c.ms},"text":"${c.text}"}`).join(",\n");
const headerLines = Object.entries(header).map(([key, value]) => {
    if (typeof value === "object") {
        return `  ${JSON.stringify(key)}: ${JSON.stringify(value, null, 2).split("\n").join("\n  ")}`;
    }
    return `  ${JSON.stringify(key)}: ${JSON.stringify(value)}`;
});
process.stdout.write(`{\n${headerLines.join(",\n")},\n  "cases": [\n${body}\n  ]\n}\n`);
