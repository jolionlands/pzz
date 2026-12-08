#!/usr/bin/env node
// Regenerate `src/core/providers/pi_wire_p19_140_reference.json` with pi-ai 1.4.0's own
// `openai-completions` writer.
//
//   node tools/pi_wire_oracle/p19_140_oracle.mjs [--out <path>] [--scratch <dir>]
//
// Provenance for the fixture (see its `.provenance.json`): the request bodies and the
// session-affinity headers are what pi 1.4.0's `streamSimple` hands to its OpenAI client, not a
// hand-written expectation. The tree is read read-only out of git (`git show
// integ-1.4:.pi-ref/1.4.0/pi-ai/<path>`, the import closure of `dist/api/openai-completions.js`)
// into a scratch directory; nothing is merged or checked out.
//
// The `openai` npm package is replaced by a stub that records `defaultHeaders` and the params of
// `chat.completions.create`, then answers one finished chunk. `partial-json` and
// `@earendil-works/pi-telemetry` are stubbed too: the provider reply is never used, only the
// request (`onPayload`) and the client headers.
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { dirname, join, posix } from "node:path";

const ROOT = ".pi-ref/1.4.0/pi-ai";
const REF = "integ-1.4";
const args = process.argv.slice(2);
const argOf = (flag, fallback) => {
    const i = args.indexOf(flag);
    return i === -1 ? fallback : args[i + 1];
};
const OUT = argOf("--out", "src/core/providers/pi_wire_p19_140_reference.json");
const SCRATCH = argOf("--scratch", ".zig-cache/p19-oracle");

// ---- 1. extract the import closure read-only out of git -------------------------------

const gitShow = (path) => execFileSync("git", ["show", `${REF}:${path}`], { maxBuffer: 1 << 26 }).toString("utf8");

function extract() {
    rmSync(SCRATCH, { recursive: true, force: true });
    const seen = new Set();
    const queue = [`${ROOT}/dist/api/openai-completions.js`];
    while (queue.length > 0) {
        const path = queue.pop();
        if (seen.has(path)) continue;
        seen.add(path);
        const text = gitShow(path);
        const rel = path.slice(ROOT.length + 1);
        const dst = join(SCRATCH, "pi-ai", rel);
        mkdirSync(dirname(dst), { recursive: true });
        writeFileSync(dst, text);
        for (const spec of text.matchAll(/from\s+"([^"]+)"/g)) {
            if (!spec[1].startsWith(".")) continue;
            queue.push(`${ROOT}/${posix.normalize(posix.join(posix.dirname(rel), spec[1]))}`);
        }
    }
    mkdirSync(join(SCRATCH, "pi-ai", "node_modules"), { recursive: true });
    writeFileSync(join(SCRATCH, "pi-ai", "package.json"), JSON.stringify({
        name: "@earendil-works/pi-ai",
        version: "1.4.0",
        type: "module",
    }, null, "\t"));
    stub("openai", readFileSync(new URL("./p19_140_openai_stub.js", import.meta.url), "utf8"));
    stub("partial-json", "export function parse(text) {\n    try {\n        return JSON.parse(text);\n    }\n    catch {\n        return {};\n    }\n}\n");
    stub("@earendil-works/pi-telemetry", [
        "export const NOOP_TELEMETRY_CONTEXT = { startSpan: () => NOOP_TELEMETRY_CONTEXT, end: () => {}, event: () => {}, setAttributes: () => {} };",
        "export const NOOP_TELEMETRY_METRICS = { counter: () => ({ add: () => {} }), histogram: () => ({ record: () => {} }), gauge: () => ({ record: () => {} }) };",
        "export function createTypedMetrics() {\n    return NOOP_TELEMETRY_METRICS;\n}",
        "export function createTypedSpanStarter() {\n    return () => NOOP_TELEMETRY_CONTEXT;\n}",
        "export function defineTelemetrySchema(schema) {\n    return schema;\n}",
        "",
    ].join("\n"));
}

function stub(name, code) {
    const dir = join(SCRATCH, "pi-ai", "node_modules", name);
    mkdirSync(dir, { recursive: true });
    writeFileSync(join(dir, "package.json"), JSON.stringify({ name, version: "0.0.0-pi-oracle-stub", type: "module", main: "index.js", exports: { ".": "./index.js" } }));
    writeFileSync(join(dir, "index.js"), code);
}

// ---- 2. the cases P-19 pins -----------------------------------------------------------

const MODEL = {
    name: "Test",
    api: "openai-completions",
    input: ["text"],
    cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
    contextWindow: 32000,
    maxTokens: 4096,
};

const TOOLS = [
    {
        name: "read",
        description: "Read file contents",
        parameters: { type: "object", required: ["path"], properties: { path: { type: "string" } } },
    },
    {
        name: "edit",
        description: "Edit a file",
        parameters: {
            type: "object",
            required: ["path", "edits"],
            properties: {
                path: { type: "string" },
                edits: {
                    type: "array",
                    items: {
                        type: "object",
                        required: ["oldText", "newText"],
                        properties: { oldText: { type: "string" }, newText: { type: "string" } },
                    },
                },
            },
        },
    },
];

const user = (text) => ({ role: "user", content: [{ type: "text", text }], timestamp: 1 });
const sysUpdate = (sections) => ({ role: "system", content: "", sections, timestamp: 2 });

const cases = [
    {
        name: "openrouter-affinity",
        provider: "openrouter",
        baseUrl: "https://openrouter.ai/api/v1",
        model: { id: "test-model" },
        context: { systemPrompt: "SYS", tools: TOOLS, messages: [user("hello")] },
        options: { sessionId: "oracle-session" },
    },
    {
        name: "custom-no-affinity",
        provider: "custom",
        baseUrl: "http://127.0.0.1:9/v1",
        model: { id: "test-model" },
        context: { systemPrompt: "SYS", tools: TOOLS, messages: [user("hello")] },
        options: { sessionId: "oracle-session" },
    },
    {
        name: "openrouter-affinity-off",
        provider: "openrouter",
        baseUrl: "https://openrouter.ai/api/v1",
        compat: { sendSessionAffinityHeaders: false },
        model: { id: "test-model" },
        context: { systemPrompt: "SYS", tools: TOOLS, messages: [user("hello")] },
        options: { sessionId: "oracle-session" },
    },
    {
        name: "custom-affinity-openai-format",
        provider: "custom",
        baseUrl: "http://127.0.0.1:9/v1",
        compat: { sendSessionAffinityHeaders: true, sessionAffinityFormat: "openai" },
        model: { id: "test-model" },
        context: { systemPrompt: "SYS", tools: TOOLS, messages: [user("hello")] },
        options: { sessionId: "oracle-session" },
    },
    {
        name: "nvidia-tools-no-strict",
        provider: "nvidia",
        baseUrl: "https://integrate.api.nvidia.com/v1",
        model: { id: "test-model" },
        context: { systemPrompt: "SYS", tools: TOOLS, messages: [user("hello")] },
        options: {},
    },
    {
        name: "custom-strict-declared-on",
        provider: "custom",
        baseUrl: "http://127.0.0.1:9/v1",
        compat: { supportsStrictMode: true },
        model: { id: "test-model" },
        context: { systemPrompt: "SYS", tools: TOOLS, messages: [user("hello")] },
        options: {},
    },
    {
        name: "leading-system-sections",
        provider: "custom",
        baseUrl: "http://127.0.0.1:9/v1",
        model: { id: "test-model" },
        context: {
            messages: [
                { role: "system", content: "", sections: { preamble: "P", rules: "R" }, timestamp: 0 },
                user("hello"),
            ],
        },
        options: {},
    },
    {
        name: "mid-convo-default-collapses",
        provider: "custom",
        baseUrl: "http://127.0.0.1:9/v1",
        model: { id: "test-model" },
        context: {
            systemPrompt: "SYS",
            messages: [user("one"), sysUpdate({ docs: "D2", gone: null }), user("two")],
        },
        options: {},
    },
    {
        name: "mid-convo-supported",
        provider: "custom",
        baseUrl: "http://127.0.0.1:9/v1",
        compat: { supportsMidConvoSystemMessages: true },
        model: { id: "test-model" },
        context: {
            systemPrompt: "SYS",
            tools: TOOLS,
            messages: [user("one"), sysUpdate({ docs: "D2", gone: null }), user("two")],
        },
        options: {},
    },
    {
        name: "mid-convo-developer-role",
        provider: "custom",
        baseUrl: "http://127.0.0.1:9/v1",
        compat: { supportsMidConvoSystemMessages: true },
        model: { id: "test-model", reasoning: true },
        context: {
            systemPrompt: "SYS",
            tools: TOOLS,
            messages: [user("one"), sysUpdate({ docs: "D2" }), user("two")],
        },
        options: { reasoning: "low" },
    },
];

const AFFINITY_NAMES = new Set(["x-session-id", "x-client-request-id", "x-session-affinity", "session_id"]);

// ---- 3. run each case through pi's writer ---------------------------------------------

extract();
const stubModule = await import(join(process.cwd(), SCRATCH, "pi-ai", "node_modules", "openai", "index.js"));
const { streamSimple } = await import(join(process.cwd(), SCRATCH, "pi-ai", "dist", "api", "openai-completions.js"));
const { normalizeContext } = await import(join(process.cwd(), SCRATCH, "pi-ai", "dist", "utils", "transcript.js"));

async function run(c) {
    const model = {
        ...MODEL,
        ...c.model,
        provider: c.provider,
        baseUrl: c.baseUrl,
        ...(c.compat ? { compat: c.compat } : {}),
    };
    const context = normalizeContext(structuredClone(c.context));
    let payload = null;
    const stream = streamSimple(model, context, {
        apiKey: "unused",
        ...(c.options ?? {}),
        onPayload: (params) => {
            payload = params;
            return undefined;
        },
    });
    for await (const _ of stream) {
        // the stub client answers one finished chunk; the request is what matters
    }
    const captured = stubModule.takeCaptured();
    const headers = {};
    for (const [name, value] of Object.entries(captured?.clientOptions?.defaultHeaders ?? {})) {
        if (AFFINITY_NAMES.has(name.toLowerCase())) headers[name] = value;
    }
    return { body: payload, headers };
}

const out = { cases: [] };
for (const c of cases) {
    const { body, headers } = await run(c);
    out.cases.push({
        name: c.name,
        provider: { provider: c.provider, baseUrl: c.baseUrl, api: "openai-completions", ...(c.compat ? { compat: c.compat } : {}) },
        model: { ...MODEL, ...c.model },
        contextInput: c.context,
        options: c.options ?? {},
        body,
        headers,
    });
}
out.caseCount = out.cases.length;
out.module = `${ROOT}/dist/api/openai-completions.js`;
out.moduleSha256 = createHash("sha256").update(readFileSync(join(SCRATCH, "pi-ai", "dist", "api", "openai-completions.js"))).digest("hex");
out.node = `v${process.versions.node.split(".")[0]}`;
writeFileSync(OUT, JSON.stringify(out, null, 1));
console.log(`wrote ${out.caseCount} cases to ${OUT} (sha256 ${createHash("sha256").update(readFileSync(OUT)).digest("hex")})`);
