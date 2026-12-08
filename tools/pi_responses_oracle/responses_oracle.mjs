// P-20 oracle: the openai-responses request body of pi-ai 1.4.0, captured from Pi's own writer.
//
// Drives pi-ai's shipped `openai-responses.js` `stream()` with a stub `openai` client that
// records the params object buildParams produced and stops the transport before any socket
// work, exactly like tools/pi_wire_oracle/extra_oracle.mjs does with a stub fetch. Every
// expected body is therefore what pi-ai 1.4.0 puts on the wire; `bodyText` is
// `JSON.stringify(params)`, which is the serialization the OpenAI SDK performs.
//
// usage: node responses_oracle.mjs <pi-ai dist dir> <out.json>
// The dist dir must resolve the bare `openai` specifier to the capture stub (the run keeps
// a node_modules/openai beside it). Run it with a synthetic HOME/USERPROFILE; it reads no
// Pi profile.
import { writeFileSync, readFileSync } from "node:fs";
import { createHash } from "node:crypto";
import { pathToFileURL } from "node:url";
import { join } from "node:path";

const [distDir, out] = process.argv.slice(2);
if (!distDir || !out) {
    console.error("usage: node responses_oracle.mjs <pi-ai dist dir> <out.json>");
    process.exit(2);
}
// The oracle reads no Pi profile, but the cache-retention default does consult the process
// environment; clear it so the captured bodies do not depend on the machine running this.
delete process.env.PI_CACHE_RETENTION;
const imp = (rel) => import(pathToFileURL(join(distDir, rel)).href);
const responses = await imp("api/openai-responses.js");
const transcript = await imp("utils/transcript.js");
const sha = (rel) => createHash("sha256").update(readFileSync(join(distDir, rel))).digest("hex");

const zeroCost = { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 };
function model(over) {
    return {
        id: "p20-model",
        name: "P20",
        api: "openai-responses",
        provider: "openai",
        baseUrl: "https://api.openai.com/v1",
        reasoning: false,
        input: ["text", "image"],
        cost: zeroCost,
        contextWindow: 400000,
        maxTokens: 8192,
        ...over,
    };
}

const tools = [
    {
        name: "read",
        description: "Read file contents",
        parameters: { type: "object", required: ["path"], properties: { path: { type: "string", description: "Path" } } },
    },
    {
        name: "bash",
        description: "Run a command",
        parameters: {
            type: "object",
            required: ["command"],
            properties: { command: { type: "string" }, timeout: { type: "number" } },
        },
    },
];

let clock = 1;
const tick = () => clock++;
const user = (text) => ({ role: "user", content: [{ type: "text", text }], timestamp: tick() });
const asst = (m, content, extra = {}) => ({
    role: "assistant",
    content,
    api: m.api,
    provider: m.provider,
    model: m.id,
    usage: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0, cost: { ...zeroCost, total: 0 } },
    stopReason: "stop",
    timestamp: tick(),
    ...extra,
});
const call = (id, name, args) => ({ type: "toolCall", id, name, arguments: args });
const res = (id, name, text) => ({
    role: "toolResult",
    toolCallId: id,
    toolName: name,
    content: text === null ? [] : [{ type: "text", text }],
    isError: false,
    timestamp: tick(),
});

const cases = [];
async function run(name, m, ctxInput, options = {}) {
    globalThis.__p20_capture = null;
    const context = transcript.normalizeContext({
        systemPrompt: ctxInput.systemPrompt,
        tools: ctxInput.tools,
        messages: ctxInput.messages,
    });
    const opts = { apiKey: "sk-oracle-key", ...options };
    let error = null;
    try {
        const s = responses.stream(m, context, opts);
        for await (const ev of s) {
            if (ev.type === "error") error = ev.error?.errorMessage ?? "error";
        }
    } catch (e) {
        error = String(e?.message ?? e);
    }
    const params = globalThis.__p20_capture;
    if (params === null) throw new Error(`capture failed for ${name}: ${error}`);
    cases.push({
        name,
        model: m,
        context: ctxInput,
        options: opts,
        // `JSON.stringify(params)` is the serialization the OpenAI SDK performs on the
        // params object pi-ai built; the replay compares bytes, so key order counts.
        bodyText: JSON.stringify(params),
    });
}

const sysUser = (systemPrompt = "SYS") => ({ systemPrompt, tools, messages: [user("hello")] });

// ---- A. the P-20 request fields -------------------------------------------------------------
await run("basic|short-retention", model({}), sysUser(), { sessionId: "sess-abc", maxTokens: 4096 });
await run("cache|long-retention", model({}), sysUser(), { sessionId: "sess-abc", maxTokens: 4096, cacheRetention: "long" });
await run("cache|explicit-long", model({ compat: { supportsExplicitPromptCacheMode: true } }), sysUser(), {
    sessionId: "sess-abc",
    maxTokens: 4096,
    cacheRetention: "long",
});
await run("cache|explicit-none", model({ compat: { supportsExplicitPromptCacheMode: true } }), sysUser(), {
    sessionId: "sess-abc",
    maxTokens: 4096,
    cacheRetention: "none",
});
await run("cache|no-session", model({}), sysUser(), { maxTokens: 4096 });
await run("cache|chatgpt-signin", model({}), sysUser(), {
    apiKey: "eyJhbGciOiJSUzI1NiJ9.chatgpt-token",
    sessionId: "sess-abc",
    maxTokens: 4096,
    temperature: 0.4,
    cacheRetention: "long",
});
await run("cache|chatgpt-signin-explicit", model({ compat: { supportsExplicitPromptCacheMode: true } }), sysUser(), {
    apiKey: "eyJhbGciOiJSUzI1NiJ9.chatgpt-token",
    sessionId: "sess-abc",
    maxTokens: 4096,
    cacheRetention: "long",
});
await run("floor|below-minimum", model({}), sysUser(), { maxTokens: 8 });
await run("floor|at-minimum", model({}), sysUser(), { maxTokens: 16 });
await run("floor|above-minimum", model({}), sysUser(), { maxTokens: 4096 });
await run("floor|no-max", model({}), sysUser(), {});
await run("params|temperature", model({}), sysUser(), { maxTokens: 4096, temperature: 0.7 });

// ---- B. reasoning: the effort pin and the implied summary ------------------------------------
const rsn = model({ reasoning: true, id: "p20-reasoning" });
const mapped = model({ reasoning: true, id: "p20-reasoning-map", thinkingLevelMap: { high: "xhigh", off: "off-value" } });
await run("effort|plains", rsn, sysUser(), { reasoningEffort: "high", maxTokens: 4096 });
await run("effort|pinned-high", model({ reasoning: true, compat: { supportsMidConvoEffort: true } }), sysUser(), {
    reasoningEffort: "high",
    maxTokens: 4096,
});
await run("effort|pinned-map", model({ reasoning: true, compat: { supportsMidConvoEffort: true }, thinkingLevelMap: { high: "xhigh" } }), sysUser(), {
    reasoningEffort: "high",
    maxTokens: 4096,
});
await run("effort|pinned-none-offered", rsn, sysUser(), { reasoningEffort: "high", maxTokens: 4096 });
await run("summary|implies-medium", rsn, sysUser(), { reasoningSummary: "detailed", maxTokens: 4096 });
await run("summary|with-effort", rsn, sysUser(), { reasoningEffort: "low", reasoningSummary: "concise", maxTokens: 4096 });
await run("effort|mapped-map", mapped, sysUser(), { reasoningEffort: "high", maxTokens: 4096 });
await run("effort|off-default", rsn, sysUser(), { maxTokens: 4096 });
await run("effort|off-mapped", mapped, sysUser(), { maxTokens: 4096 });
await run("effort|mid-convo-no-effort", model({ reasoning: true, compat: { supportsMidConvoEffort: true } }), sysUser(), { maxTokens: 4096 });
await run("effort|xai-include", model({ reasoning: true, provider: "xai", baseUrl: "https://api.x.ai/v1", id: "p20-xai" }), sysUser(), { maxTokens: 4096 });
await run("effort|copilot-no-off", model({ reasoning: true, provider: "github-copilot", id: "p20-copilot" }), sysUser(), { maxTokens: 4096 });

// ---- C. message conversion ------------------------------------------------------------------
const turn = (m) => ({
    systemPrompt: "SYS",
    tools,
    messages: [user("go"), asst(m, [{ type: "text", text: "Reading." }, call("call_1|fc_1", "read", { path: "a.txt" })]), res("call_1|fc_1", "read", "A")],
});
await run("messages|tool-turn", model({}), turn(model({})), { maxTokens: 4096, sessionId: "sess-abc" });
await run("messages|two-turns", model({}), {
    systemPrompt: "SYS",
    tools,
    messages: [
        user("go"),
        asst(model({}), [call("call_1|fc_1", "read", { path: "a" })]),
        res("call_1|fc_1", "read", "A"),
        asst(model({}), [{ type: "text", text: "Done." }]),
        user("next"),
    ],
}, { maxTokens: 4096 });
await run("messages|foreign-call-id", model({}), {
    systemPrompt: "SYS",
    tools,
    messages: [user("go"), asst(model({}), [call("call_2|item_9", "bash", { command: "ls" })]), res("call_2|item_9", "bash", "ok")],
}, { maxTokens: 4096 });
await run("messages|no-system-prompt", model({}), { systemPrompt: "", messages: [user("hello")] }, { maxTokens: 4096 });
await run("messages|system-role-no-reasoning", model({}), sysUser("PLAIN SYS"), { maxTokens: 4096 });
await run("messages|image", model({}), {
    systemPrompt: "SYS",
    messages: [
        {
            role: "user",
            content: [
                { type: "text", text: "see" },
                {
                    type: "image",
                    data: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==",
                    mimeType: "image/png",
                },
            ],
            timestamp: tick(),
        },
    ],
}, { maxTokens: 4096 });
await run("messages|tool-result-image", model({}), {
    systemPrompt: "SYS",
    tools,
    messages: [
        user("go"),
        asst(model({}), [call("call_1|fc_1", "read", { path: "a.png" })]),
        {
            role: "toolResult",
            toolCallId: "call_1|fc_1",
            toolName: "read",
            content: [{ type: "text", text: "shot" }, { type: "image", data: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==", mimeType: "image/png" }],
            isError: false,
            timestamp: tick(),
        },
    ],
}, { maxTokens: 4096 });
await run("messages|strict-tools", model({ compat: { supportsStrictMode: true } }), sysUser(), { maxTokens: 4096 });
await run("messages|project-system-message", model({}), {
    systemPrompt: "SYS",
    tools,
    messages: [
        { role: "system", content: "LATER", timestamp: tick() },
        user("hello"),
    ],
}, { maxTokens: 4096 });

const fixture = {
    module: "pi-ai dist/api/openai-responses.js stream() -> buildParams",
    moduleSha256: sha("api/openai-responses.js"),
    sharedSha256: sha("api/openai-responses-shared.js"),
    node: process.version,
    capture: "stub openai client records the params object; bodyText is JSON.stringify(params)",
    total: cases.length,
    cases,
};
writeFileSync(out, JSON.stringify(fixture, null, 1) + "\n");
console.log(`wrote ${cases.length} cases to ${out}`);
