// Exact-runtime, offline support for the 0b/0c continuation. No alternate Pi install.
import assert from "node:assert/strict";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, isAbsolute, join, relative } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { syncBuiltinESMExports } from "node:module";
import { mock } from "node:test";
import net from "node:net";
import tls from "node:tls";
import http from "node:http";
import https from "node:https";
import dgram from "node:dgram";
import { canonical, sha, manifestHashes } from "../common.mjs";
export { canonical, sha, model, user, assistant, usage, chunk, sse, clone } from "../common.mjs";

function findWorkspace() {
    let dir = dirname(fileURLToPath(import.meta.url));
    for (let n = 0; n < 10; n++) {
        if (existsSync(join(dir, ".parity-notes/oracle/node"))) return dir;
        const parent = dirname(dir);
        if (parent === dir) break;
        dir = parent;
    }
    throw new Error("CORE-06 requires a worktree with the operator-provisioned .parity-notes/oracle/node");
}
export const workspace = findWorkspace();
const codingAgent = join(workspace, ".parity-notes/oracle/node_modules/@earendil-works/pi-coding-agent");
export const packageDir = (name) => {
    assert(["pi-ai", "pi-agent-core", "pi-coding-agent"].includes(name));
    return name === "pi-coding-agent" ? codingAgent : join(codingAgent, "node_modules/@earendil-works", name);
};
const sources = {
    "pi-ai": ["api/openai-completions.js", "api/transform-messages.js", "api/lazy.js", "utils/retry.js", "utils/overflow.js", "utils/error-body.js", "utils/provider-retry.js", "utils/json-parse.js", "utils/event-stream.js", "auth/resolve.js", "utils/abort.js"],
    "pi-agent-core": ["agent-loop.js", "agent.js"],
    "pi-coding-agent": ["core/sdk.js", "core/agent-session.js", "core/settings-manager.js", "core/session-manager.js", "core/model-runtime.js", "core/model-registry.js", "core/auth-storage.js", "core/system-prompt.js", "core/extensions/loader.js", "core/compaction/compaction.js", "utils/sleep.js"],
};
let provenance;
let scratch;
let originalRandom;
const NativeDate = Date;
let wallMs = 0;
export const nextInstant = () => { wallMs += 1; };
const deny = () => { throw new Error("CORE-06 0b/0c forbids network access"); };
export function init() {
    assert(!provenance, "one oracle initialization per process");
    assert.equal(process.version, "v25.9.0");
    assert.equal(process.versions.icu, "78.2");
    assert.equal(process.versions.v8, "14.1.146.11-node.25");
    scratch = mkdtempSync(join(dirname(fileURLToPath(import.meta.url)), ".scratch-"));
    for (const key of Object.keys(process.env)) {
        if (/API_KEY|AUTH_TOKEN|ACCESS_TOKEN|CREDENTIAL|^PI_|^OPENAI_|^AWS_|^GOOGLE_|^GCLOUD_|^AZURE_|^XDG_/i.test(key)) delete process.env[key];
    }
    for (const key of ["HOME", "USERPROFILE", "APPDATA", "LOCALAPPDATA", "TEMP", "TMP", "TMPDIR", "PI_CODING_AGENT_DIR"]) {
        process.env[key] = join(scratch, key);
        mkdirSync(process.env[key], { recursive: true });
    }
    process.env.PI_OFFLINE = "1";
    process.env.TZ = "UTC";
    process.env.LANG = "C";
    // SessionManager uses new Date(), not Date.now(). Keep both on one causal clock.
    // Only setTimeout is mocked by node:test. Serialized timestamps remain zero.
    globalThis.Date = class extends NativeDate {
        constructor(...args) { super(...(args.length ? args : [wallMs])); }
        static now() { return wallMs; }
    };
    originalRandom = Math.random;
    Math.random = () => 0.5; // Record the actual provider jitter at this fixed draw, not a formula.
    mock.timers.enable({ apis: ["setTimeout"] });
    globalThis.fetch = deny;
    net.connect = net.createConnection = net.Socket.prototype.connect = tls.connect = deny;
    http.request = http.get = https.request = https.get = dgram.createSocket = deny;
    syncBuiltinESMExports();
    const packages = {}, sourceSha256 = {};
    for (const [name, files] of Object.entries(sources)) {
        packages[name] = JSON.parse(readFileSync(join(packageDir(name), "package.json"))).version;
        assert.equal(packages[name], "0.85.1");
        for (const file of files) {
            const digest = sha(readFileSync(join(packageDir(name), "dist", file)));
            assert.equal(digest, sha(readFileSync(join(workspace, ".parity-notes/pi", name, "dist", file))), `${name}/${file}: source evidence mismatch`);
            sourceSha256[`${name}/dist/${file}`] = digest;
        }
    }
    const openai = JSON.parse(readFileSync(join(codingAgent, "node_modules/openai/package.json"))).version;
    assert.equal(openai, "6.40.0");
    for (const file of ["client.mjs", "core/error.mjs", "core/streaming.mjs"]) sourceSha256[`openai/${file}`] = sha(readFileSync(join(codingAgent, "node_modules/openai", file)));
    provenance = {
        schema: "core06bc-oracle-provenance-v1", node: process.version, icu: process.versions.icu, v8: process.versions.v8, packages, openai,
        ownerDistManifestSha256: manifestHashes, sourceSha256,
        normalization: "Paths normalized before hashing/serialization (no width or padding); causal Date clock starts at zero, advances 1ms per model stream plus driven backoff; timestamps/responseIds=0; session entry IDs remapped in order; sorted object keys; arrays/text/argument strings preserved; Math.random=0.5; mocked setTimeout only",
        network: "explicit scripted fetch only; global fetch otherwise denied; net/tls/http/https/dgram client entry points denied; synthetic home and offline resources",
    };
    return provenance;
}
export async function importPi(name, file) {
    assert(provenance, "init before Pi imports");
    assert(!file.includes("..") && !file.includes("bundle/"));
    return import(pathToFileURL(join(packageDir(name), "dist", file)).href);
}
// Normalize before any hashing or layout, not a late replacement of rendered bytes (H0).
// Oracle messages use SYS and relative tool paths; no real directory enters provider text.
export function record(value) {
    const replace = (v) => {
        if (Array.isArray(v)) return v.map(replace);
        if (v && typeof v === "object") return Object.fromEntries(Object.entries(v).map(([k, x]) => [k, replace(x)]));
        if (typeof v === "string") {
            if (scratch) v = v.replaceAll(scratch, "<oracle>");
            return v.replaceAll(workspace, "<worktree>");
        }
        return v;
    };
    return canonical(replace(value));
}
export const bodyHash = (body) => sha(JSON.stringify(record(body)));
export const jsonBytes = (value) => `${JSON.stringify(record(value), null, 2)}\n`;
export function writeFixture(file, cases, scope) {
    assert(provenance && /^core06[bc]_.*\.json$/.test(file));
    assert.equal(new Set(cases.map((c) => c.id)).size, cases.length);
    const counts = {};
    for (const c of cases) counts[c.group] = (counts[c.group] ?? 0) + 1;
    const bytes = jsonBytes({ schema: "core06bc-oracle-fixture-v1", caseCount: cases.length, counts, scope, cases });
    const sidecar = jsonBytes({ ...provenance, fixture: file, caseCount: cases.length, counts, fixtureSha256: sha(bytes) });
    const args = process.argv.slice(2).filter((a) => !["--b", "--c"].includes(a));
    assert(args.every((a) => a === "--check"), "only --b/--c and --check are supported");
    const dir = join(workspace, "src/core/providers");
    assert(!isAbsolute(file) && !relative(workspace, dir).startsWith(".."));
    for (const [name, data] of [[file, bytes], [`${file}.provenance.json`, sidecar]]) {
        if (args.includes("--check")) assert.equal(readFileSync(join(dir, name), "utf8"), data, `${name}: byte drift`);
        else writeFileSync(join(dir, name), data);
    }
    console.log(JSON.stringify({ fixture: file, pass: cases.length, fail: 0, skip: 0, counts, sha256: sha(bytes), mode: args.includes("--check") ? "check" : "record" }));
}
export function finish() {
    mock.timers.reset();
    Math.random = originalRandom;
    globalThis.Date = NativeDate;
    globalThis.fetch = deny;
}

// Observe the real Pi sleeps. SDK header deadlines are tracked separately and never driven.
// A bounded setImmediate handoff drains asynchronous Pi/WHATWG work; no wall-clock sleeps.
export class Clock {
    delays = [];
    deadlines = [];
    pending = new Map();
    constructor(onSleep) {
        this.set = globalThis.setTimeout;
        this.clear = globalThis.clearTimeout;
        globalThis.setTimeout = (fn, ms, ...args) => {
            const stack = new Error().stack;
            const source = stack.includes("/utils/provider-retry.js:") ? "provider" : stack.includes("/utils/sleep.js:") ? "agent" : "deadline";
            let id;
            id = this.set(() => { this.pending.delete(id); fn(...args); }, ms);
            if (source === "deadline") this.deadlines.push(ms);
            else {
                const entry = { source, ms };
                this.delays.push(entry);
                this.pending.set(id, entry);
                if (onSleep) queueMicrotask(() => onSleep(entry));
            }
            return id;
        };
        globalThis.clearTimeout = (id) => { this.pending.delete(id); return this.clear(id); };
    }
    async run(promise, label) {
        let settled = false, rejected = false, result, failure;
        promise.then((v) => { settled = true; result = v; }, (e) => { settled = true; rejected = true; failure = e; });
        for (let step = 0; step < 128 && !settled; step++) {
            await new Promise((resolve) => setImmediate(resolve));
            if (!settled && this.pending.size) {
                const delay = [...this.pending.values()][0].ms;
                assert(Number.isFinite(delay) && delay >= 0 && delay <= 8000, `${label}: unbounded oracle sleep ${delay}`);
                wallMs += Math.ceil(delay);
                mock.timers.tick(Math.ceil(delay));
            }
        }
        assert(settled, `${label}: did not settle in 128 event handoffs`);
        if (rejected) throw failure;
        assert.equal(this.pending.size, 0, `${label}: leaked sleep`);
        return result;
    }
    close() { globalThis.setTimeout = this.set; globalThis.clearTimeout = this.clear; }
}
