// Offline Pi 0.85.1 CORE-06 oracle support. Never import snapshot copies as a fallback.
import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { syncBuiltinESMExports } from "node:module";
import { dirname, isAbsolute, join, relative, resolve } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { mock } from "node:test";
import net from "node:net";
import tls from "node:tls";
import http from "node:http";
import https from "node:https";
import dgram from "node:dgram";

export const workspace = resolve(dirname(fileURLToPath(import.meta.url)), "../..");
// The operator-provisioned installation is the only permitted Pi import root.
export const nodeModules = join(workspace, ".parity-notes/oracle/node_modules");
export const manifestHashes = {
    "pi-coding-agent/dist": "c1bd9d8de38500c6ac8c19049041cc3dd19feb76e1bb03261bc7c363066ca154",
    "pi-ai/dist": "e4f220591b83a9482dd49e3ec80eea0c440c16313fed770a7b9b6b7eb9575217",
    "pi-agent-core/dist": "554bc8894285b1679104acd6799d1c8f640aa34edda487afcb972e3727af5af1",
};
const sourceFiles = {
    "pi-ai": ["api/openai-completions.js", "utils/retry.js", "utils/overflow.js", "utils/error-body.js", "utils/provider-retry.js", "api/transform-messages.js", "api/simple-options.js", "utils/estimate.js", "utils/event-stream.js", "utils/json-parse.js"],
    "pi-agent-core": ["agent-loop.js", "agent.js"],
    "pi-coding-agent": ["core/agent-session.js", "core/settings-manager.js"],
};
let initialized = false;
let provenance;
export const clone = (value) => structuredClone(value);
export const sha = (value) => createHash("sha256").update(value).digest("hex");

// Arrays, text, argument strings, rawStopReason and Pi event order are not sorted.
// Only JSON object keys and non-contractual runtime metadata are normalized.
export function canonical(value) {
    if (Array.isArray(value)) return value.map(canonical);
    if (value && typeof value === "object") {
        return Object.fromEntries(Object.keys(value).sort().filter((key) => value[key] !== undefined).map((key) => [key,
            key === "timestamp" || key === "responseId" ? 0 : canonical(value[key]),
        ]));
    }
    return value;
}
const jsonBytes = (value) => `${JSON.stringify(canonical(value), null, 2)}\n`;
export function packageDir(name) {
    assert(Object.hasOwn(sourceFiles, name), `unexpected Pi package: ${name}`);
    const codingAgent = join(nodeModules, "@earendil-works/pi-coding-agent");
    return name === "pi-coding-agent" ? codingAgent : join(codingAgent, "node_modules/@earendil-works", name);
}
export async function importPi(name, rel) {
    assert(initialized, "init() must precede every Pi import");
    return import(pathToFileURL(join(packageDir(name), "dist", rel)).href);
}

export function init() {
    if (initialized) return provenance;
    assert.equal(process.version, "v25.9.0", "Use the owner's exact Node runtime; no reference output is allowed on another Node");
    assert.equal(process.versions.icu, "78.2");
    assert.match(process.versions.v8, /^14\.1\./);
    const sandbox = mkdtempSync(join(dirname(fileURLToPath(import.meta.url)), ".scratch-"));
    for (const key of ["HOME", "USERPROFILE", "APPDATA", "TEMP", "TMP", "TMPDIR", "PI_CODING_AGENT_DIR"]) {
        process.env[key] = join(sandbox, key);
        mkdirSync(process.env[key], { recursive: true });
    }
    process.env.TZ = "UTC";
    process.env.LANG = "C";
    // No real Pi profile/auth env may be used; all provider calls pass an explicit fake key.
    for (const key of Object.keys(process.env)) {
        if (/API_KEY|AUTH_TOKEN|ACCESS_TOKEN|PI_.*(TOKEN|KEY)/i.test(key)) delete process.env[key];
    }
    Date.now = () => 0;
    mock.timers.enable({ apis: ["setTimeout"] });
    const deny = () => { throw new Error("CORE-06 oracle forbids network access"); };
    globalThis.fetch = deny;
    net.connect = deny;
    net.createConnection = deny;
    net.Socket.prototype.connect = deny;
    tls.connect = deny;
    http.request = deny;
    http.get = deny;
    https.request = deny;
    https.get = deny;
    dgram.createSocket = deny;
    syncBuiltinESMExports();

    const packages = {};
    const sources = {};
    for (const [name, files] of Object.entries(sourceFiles)) {
        const metadata = JSON.parse(readFileSync(join(packageDir(name), "package.json"), "utf8"));
        assert.equal(metadata.version, "0.85.1", `${name} version`);
        packages[name] = metadata.version;
        for (const rel of files) {
            const bytes = readFileSync(join(packageDir(name), "dist", rel));
            const snapshot = join(workspace, ".parity-notes/pi", name, "dist", rel);
            const digest = sha(bytes);
            if (existsSync(snapshot)) assert.equal(digest, sha(readFileSync(snapshot)), `installed/source evidence mismatch: ${name}/${rel}`);
            sources[`${name}/dist/${rel}`] = digest;
        }
    }
    // The pinned SDK does not export its package.json subpath. Read metadata from
    // its installed location instead of loading code or probing another installation.
    const openaiPackage = JSON.parse(readFileSync(join(packageDir("pi-coding-agent"), "node_modules/openai/package.json"), "utf8"));
    assert.equal(openaiPackage.version, "6.40.0", "openai SDK version");
    provenance = {
        schema: "core06-oracle-provenance-v1",
        node: process.version, icu: process.versions.icu, v8: process.versions.v8,
        packages, openai: openaiPackage.version,
        // Owner-supplied tree-manifest hashes, not hashes re-derived with an invented manifest format.
        ownerDistManifestSha256: manifestHashes,
        sourceSha256: sources,
        normalization: "Date.now=0; mock setTimeout only; timestamp/responseId=0; JSON object keys sorted; arrays and all text verbatim",
        network: "fetch stub only; global fetch and net/tls/http/https/dgram client entry points denied",
    };
    initialized = true;
    return provenance;
}

export function finish() {
    if (initialized) mock.timers.reset();
}
export function writeFixture(fileName, cases, extra = {}) {
    assert(initialized);
    assert(!fileName.includes("/") && fileName.endsWith(".json"));
    assert.equal(new Set(cases.map((c) => c.id)).size, cases.length, "duplicate case IDs");
    const counts = {};
    for (const c of cases) counts[c.group] = (counts[c.group] ?? 0) + 1;
    const fixture = { schema: "core06-oracle-fixture-v1", caseCount: cases.length, counts, ...extra, cases };
    const bytes = jsonBytes(fixture);
    const sidecar = jsonBytes({ ...provenance, fixture: fileName, caseCount: cases.length, counts, fixtureSha256: sha(bytes) });
    let outDir = join(workspace, "src/core/providers");
    const outIndex = process.argv.indexOf("--out-dir");
    if (outIndex >= 0) {
        assert(process.argv[outIndex + 1], "--out-dir needs a workspace-relative directory");
        outDir = resolve(workspace, process.argv[outIndex + 1]);
        const rel = relative(workspace, outDir);
        assert(!rel.startsWith("..") && !isAbsolute(rel), "output must remain inside worktree");
    }
    mkdirSync(outDir, { recursive: true });
    if (process.argv.includes("--check")) {
        assert.equal(readFileSync(join(outDir, fileName), "utf8"), bytes, `${fileName}: fixture drift`);
        assert.equal(readFileSync(join(outDir, `${fileName}.provenance.json`), "utf8"), sidecar, `${fileName}: provenance drift`);
    } else {
        writeFileSync(join(outDir, fileName), bytes);
        writeFileSync(join(outDir, `${fileName}.provenance.json`), sidecar);
    }
    console.log(JSON.stringify({ fixture: relative(workspace, join(outDir, fileName)), cases: cases.length, counts, sha256: sha(bytes) }));
    return fixture;
}

export function model(overrides = {}) {
    return {
        id: "oracle-model", name: "CORE-06", api: "openai-completions", provider: "oracle",
        baseUrl: "https://core06.invalid/v1", reasoning: false, input: ["text"],
        cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
        contextWindow: 32000, maxTokens: 4096, ...overrides,
    };
}
export const usage = (total = 0) => ({ input: total, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: total, cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 } });
export const user = (text) => ({ role: "user", content: [{ type: "text", text }], timestamp: 0 });
export function assistant(content = [], overrides = {}, m = model()) {
    return { role: "assistant", content, api: m.api, provider: m.provider, model: m.id, usage: usage(), stopReason: "stop", timestamp: 0, ...overrides };
}
export function chunk(delta = {}, finishReason) {
    return { id: "oracle-response", object: "chat.completion.chunk", created: 0, model: "oracle-model", choices: [{ index: 0, delta, ...(finishReason === undefined ? {} : { finish_reason: finishReason }) }] };
}
export function sse(chunks, { done = true } = {}) {
    return chunks.map((c) => `data: ${JSON.stringify(c)}\n\n`).join("") + (done ? "data: [DONE]\n\n" : "");
}
