// Cross-check of the algorithm in src/core/tools/shared.zig against Pi 1.4.0's
// `formatToolDuration`, using the same IEEE-754 double and the same exact
// rational rounding (BigInt mirrors the Zig u128 arithmetic).
//
// Usage: node tools/pi_duration_crosscheck.mjs
import { readFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const here = path.dirname(fileURLToPath(import.meta.url));
const root = path.resolve(here, "..");

// Pi 1.4.0, core/tools/render-utils.js (verbatim).
function formatToolDuration(ms) {
    const seconds = ms / 1000;
    if (seconds < 60)
        return `${seconds.toFixed(1)}s`;
    const totalSeconds = Math.floor(seconds);
    const minutes = Math.floor(totalSeconds / 60);
    const remainder = totalSeconds % 60;
    if (minutes < 60)
        return `${minutes}m ${remainder}s`;
    return `${Math.floor(minutes / 60)}h ${minutes % 60}m ${remainder}s`;
}

// The Zig implementation, mirrored line by line.
function tenthsOfSecond(ms) {
    if (ms === 0)
        return 0n;
    const seconds = Number(ms) / 1000.0;
    const view = new DataView(new ArrayBuffer(8));
    view.setFloat64(0, seconds);
    const bits = (BigInt(view.getUint32(0)) << 32n) | BigInt(view.getUint32(4));
    const biased = Number((bits >> 52n) & 0x7ffn);
    const mantissa = (bits & ((1n << 52n) - 1n)) | (1n << 52n);
    const exp = 1075 - biased;
    const num = mantissa * 10n;
    const den = 1n << BigInt(exp);
    let tenths = num / den;
    if (2n * (num % den) >= den)
        tenths += 1n;
    return tenths;
}

function formatToolDurationPort(ms) {
    const clamped = ms <= 0 ? 0 : BigInt(ms);
    if (clamped < 60000n) {
        const tenths = tenthsOfSecond(clamped);
        return `${tenths / 10n}.${tenths % 10n}s`;
    }
    const totalSeconds = clamped / 1000n;
    const minutes = totalSeconds / 60n;
    const remainder = totalSeconds % 60n;
    if (minutes < 60n)
        return `${minutes}m ${remainder}s`;
    return `${minutes / 60n}h ${minutes % 60n}m ${remainder}s`;
}

let checked = 0;
let failures = 0;
const check = (ms) => {
    checked += 1;
    const want = formatToolDuration(ms);
    const got = formatToolDurationPort(ms);
    if (want !== got) {
        failures += 1;
        if (failures < 20) console.error(`ms=${ms} pi=${want} port=${got}`);
    }
};

for (let ms = 0; ms <= 200000; ms++) check(ms);
for (let ms = 0; ms < 60000; ms += 100) check(ms + 50);
for (const ms of [3599999, 3600000, 3600001, 3661000, 3723000, 7199000, 7384000, 86399999, 86400000, 90061000, 123456789, 999999999, 1000000000, 3599999999]) check(ms);
for (let i = 0; i < 200000; i++) check(Math.floor(Math.random() * 2 ** 53));

const fixture = JSON.parse(readFileSync(path.join(root, "src/core/tools/pi_duration_reference.json"), "utf8"));
for (const row of fixture.cases) check(row.ms);

console.log(`checked ${checked} values, ${failures} failures`);
process.exit(failures === 0 ? 0 : 1);
