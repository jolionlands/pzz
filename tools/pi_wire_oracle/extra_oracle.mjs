// Supplemental pi-ai openai-completions oracle for CORE A2 (evidence only, no network).
//
// The 202-case oracle (request-diff-r1/oracle/openai_completions_oracle.mjs) covers one
// tool call per turn, one level matrix and the URL-detected providers. This script adds the
// shapes a real pz session produces and that oracle does not: several tool calls in one
// turn, orphaned calls, blank assistant text, thinking replay by signature, every explicit
// compat key pz implements, every thinking format, a thinkingLevelMap, samplingParams,
// the usage-based branch of estimateContextTokens, and direct clampMaxTokensToContext
// vectors. It drives the installed streamSimple() with a stub fetch exactly like the base
// oracle, so every expected body is what pi-ai 0.85.1 puts on the wire.
//
// usage: node extra_oracle.mjs <pi package root> <out.json>
// Run it with a synthetic HOME/USERPROFILE (it reads no Pi profile, but the rule is absolute).
import { writeFileSync, readFileSync } from "node:fs";
import { createHash } from "node:crypto";
import { pathToFileURL } from "node:url";
import { join } from "node:path";

const [root, out] = process.argv.slice(2);
const aiDir = join(root, "node_modules/@earendil-works/pi-ai/dist");
const imp = (rel) => import(pathToFileURL(join(aiDir, rel)).href);
const mod = await imp("api/openai-completions.js");
const simple = await imp("api/simple-options.js");
const estimate = await imp("utils/estimate.js");
const sha = (rel) => createHash("sha256").update(readFileSync(join(aiDir, rel))).digest("hex");

const sse =
    [
        { id: "o", object: "chat.completion.chunk", created: 0, model: "m", choices: [{ index: 0, delta: { role: "assistant", content: "ok" }, finish_reason: null }] },
        { id: "o", object: "chat.completion.chunk", created: 0, model: "m", choices: [{ index: 0, delta: {}, finish_reason: "stop" }], usage: { prompt_tokens: 1, completion_tokens: 1, total_tokens: 2 } },
    ]
        .map((c) => `data: ${JSON.stringify(c)}\n\n`)
        .join("") + "data: [DONE]\n\n";

const zeroCost = { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 };
function model(over) {
    return {
        id: "test-model", name: "Test", api: "openai-completions", provider: "custom",
        baseUrl: "http://127.0.0.1:9/v1", reasoning: false, input: ["text"],
        cost: zeroCost, contextWindow: 32000, maxTokens: 4096, ...over,
    };
}
const usage = (total) => ({ input: total, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: total, cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 } });
const png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==";
const tools = [
    { name: "read", description: "Read file contents", parameters: { type: "object", required: ["path"], properties: { path: { type: "string", description: "Path" }, offset: { type: "number" } } } },
    { name: "bash", description: "Run a command", parameters: { type: "object", required: ["command"], properties: { command: { type: "string" }, timeout: { type: "number" } } } },
];

// Timestamps grow with the message order, as they do in a real session. pi-ai ignores the usage of an
// assistant message when a message stamped later than it comes before it (a compaction summary does).
let clock = 1;
const tick = () => clock++;
const user = (text) => ({ role: "user", content: [{ type: "text", text }], timestamp: tick() });
const asst = (m, content, extra = {}) => ({ role: "assistant", content, api: m.api, provider: m.provider, model: m.id, usage: usage(0), stopReason: "toolUse", timestamp: tick(), ...extra });
const call = (id, name, args) => ({ type: "toolCall", id, name, arguments: args });
const res = (id, name, text, isError = false) => ({ role: "toolResult", toolCallId: id, toolName: name, content: text === null ? [] : [{ type: "text", text }], isError, timestamp: tick() });

const cases = [];
async function run(name, m, ctx, opts = {}) {
    let body = null;
    const fetchStub = async (input, init) => {
        body = init?.body ?? null;
        return new Response(sse, { status: 200, headers: { "content-type": "text/event-stream" } });
    };
    let error = null;
    try {
        const s = mod.streamSimple(m, ctx, { apiKey: "oracle-key", sessionId: "oracle-session", fetch: fetchStub, ...opts });
        for await (const ev of s) if (ev.type === "error") error = ev.error?.errorMessage ?? "error";
    } catch (e) {
        error = String(e?.message ?? e);
    }
    cases.push({ name, model: m, contextInput: ctx, options: { reasoning: opts.reasoning ?? null, maxTokens: opts.maxTokens ?? null, temperature: opts.temperature ?? null }, rawArguments: opts.rawArguments ?? null, body: body === null ? null : JSON.parse(body), error });
}

const std = model({});
const rsn = model({ reasoning: true, id: "rsn" });
const vis = model({ input: ["text", "image"], id: "vis" });

// ---- A. message structure ---------------------------------------------------------------
await run("multi-call", std, { systemPrompt: "SYS", tools, messages: [user("go"), asst(std, [{ type: "text", text: "Two reads." }, call("c1", "read", { path: "a" }), call("c2", "read", { path: "b" })]), res("c1", "read", "A text"), res("c2", "read", "B text")] });
await run("multi-call-no-text", std, { systemPrompt: "SYS", tools, messages: [user("go"), asst(std, [call("c1", "read", { path: "a" }), call("c2", "bash", { command: "ls", timeout: 5 })]), res("c1", "read", "A"), res("c2", "bash", "B")] });
await run("three-turns", std, {
    systemPrompt: "SYS", tools, messages: [
        user("go"),
        asst(std, [call("c1", "read", { path: "a" })]), res("c1", "read", "A"),
        asst(std, [{ type: "text", text: "Now b." }, call("c2", "read", { path: "b" })]), res("c2", "read", "B"),
        asst(std, [{ type: "text", text: "Done." }], { stopReason: "stop" }),
        user("next"),
    ],
});
await run("orphan-then-user", std, { systemPrompt: "SYS", tools, messages: [user("go"), asst(std, [call("x1", "read", { path: "a" }), call("x2", "read", { path: "b" })]), res("x2", "read", "B only"), user("next")] });
await run("orphan-at-end", std, { systemPrompt: "SYS", tools, messages: [user("go"), asst(std, [call("x1", "bash", { command: "ls" })])] });
await run("empty-tool-results", std, { systemPrompt: "SYS", tools, messages: [user("go"), asst(std, [call("c1", "read", { path: "a" }), call("c2", "read", { path: "b" })]), res("c1", "read", null), res("c2", "read", "")] });
await run("blank-assistant-text", std, { systemPrompt: "SYS", messages: [user("q1"), asst(std, [{ type: "text", text: "  \n\t" }], { stopReason: "stop" }), user("q2"), asst(std, [{ type: "text", text: "  " }, call("c1", "read", { path: "a" })]), res("c1", "read", "A")], tools });
await run("empty-system", std, { systemPrompt: "", messages: [user("hello")] });
await run("empty-user-content", std, { systemPrompt: "SYS", messages: [{ role: "user", content: [], timestamp: 1 }, user("hello")] });
await run("user-multi-text", std, { systemPrompt: "SYS", messages: [{ role: "user", content: [{ type: "text", text: "one" }, { type: "text", text: "two" }], timestamp: 1 }] });
await run("two-images-text-model", std, { systemPrompt: "SYS", messages: [{ role: "user", content: [{ type: "text", text: "see" }, { type: "image", data: png, mimeType: "image/png" }, { type: "image", data: png, mimeType: "image/jpeg" }, { type: "text", text: "after" }], timestamp: 1 }] });
await run("two-images-vision-model", vis, { systemPrompt: "SYS", messages: [{ role: "user", content: [{ type: "image", data: png, mimeType: "image/png" }, { type: "text", text: "see" }, { type: "image", data: png, mimeType: "image/jpeg" }], timestamp: 1 }] });

const argsText = '{"text":"héllo 😀 \\u0001 \\u007f \\u2028 \\"q\\" \\\\ \\n","n":1.5,"m":1e21,"tiny":1e-7,"big":12345678901234567890,"neg0":-0,"exp":1E+2,"2":"two","1":"one","b":"b","z":[1,{"a":null}],"dup":1,"dup":2,"empty":{},"list":[]}';
await run("args-roundtrip", std, { systemPrompt: "SYS", tools, messages: [user("go"), asst(std, [call("c1", "bash", JSON.parse(argsText)), call("c2", "read", {})]), res("c1", "bash", "ok"), res("c2", "read", "ok")] }, {
    rawArguments: { c1: argsText.replace(/,/g, " ,\n  "), c2: "  " },
});

// ---- B. thinking replay ---------------------------------------------------------------------
const th = (thinking, thinkingSignature) => ({ type: "thinking", thinking, thinkingSignature });
for (const sig of ["reasoning_content", "reasoning", "reasoning_text", "", "other_field"]) {
    await run(`thinking-sig-${sig || "empty"}`, rsn, { systemPrompt: "SYS", messages: [user("q1"), asst(rsn, [th("first", sig), th("second", sig), { type: "text", text: "a1" }], { stopReason: "stop" }), user("q2")] });
}
await run("thinking-blank-and-call", rsn, { systemPrompt: "SYS", tools, messages: [user("q1"), asst(rsn, [th("  ", "reasoning_content"), call("c1", "read", { path: "a" })]), res("c1", "read", "A")] });
await run("thinking-text-only-no-answer", rsn, { systemPrompt: "SYS", messages: [user("q1"), asst(rsn, [th("only thoughts", "reasoning_content")], { stopReason: "stop" }), user("q2")] });
const foreign = (m) => ({ ...m, provider: "other", id: "other-model", api: "anthropic-messages" });
await run("foreign-two-thinking", std, { systemPrompt: "SYS", messages: [user("q1"), asst(foreign(std), [th("f1", "sig"), th("  ", "sig"), th("f2", ""), { type: "text", text: "a1" }], { stopReason: "stop" }), user("q2")] });

// ---- C. explicit compat keys ------------------------------------------------------------------
const toolTurn = (m) => ({ systemPrompt: "SYS", tools, messages: [user("go"), asst(m, [{ type: "text", text: "Reading." }, call("c1", "read", { path: "a" })]), res("c1", "read", "A"), user("again")] });
await run("compat-requiresToolResultName", model({ compat: { requiresToolResultName: true }, id: "k1" }), toolTurn(model({ id: "k1" })));
await run("compat-requiresAssistantAfterToolResult", model({ compat: { requiresAssistantAfterToolResult: true }, id: "k2" }), toolTurn(model({ id: "k2" })));
await run("compat-requiresThinkingAsText", model({ reasoning: true, compat: { requiresThinkingAsText: true }, id: "k3" }), { systemPrompt: "SYS", messages: [user("q1"), asst(model({ reasoning: true, id: "k3" }), [th("t1", "reasoning_content"), th("t2", ""), { type: "text", text: "a1" }], { stopReason: "stop" }), user("q2")] });
await run("compat-requiresReasoningContent", model({ reasoning: true, compat: { requiresReasoningContentOnAssistantMessages: true }, id: "k4" }), toolTurn(model({ reasoning: true, id: "k4" })));
await run("compat-requiresReasoningContent-with-reasoning-field", model({ reasoning: true, compat: { requiresReasoningContentOnAssistantMessages: true }, id: "k4b" }), { systemPrompt: "SYS", messages: [user("q1"), asst(model({ reasoning: true, id: "k4b" }), [th("t1", "reasoning"), { type: "text", text: "a1" }], { stopReason: "stop" }), user("q2")] });
await run("compat-cacheControl-anthropic", model({ compat: { cacheControlFormat: "anthropic" }, id: "k5" }), toolTurn(model({ id: "k5" })));
await run("compat-cacheControl-anthropic-tools-only", model({ compat: { cacheControlFormat: "anthropic" }, id: "k5b" }), { systemPrompt: "SYS", tools, messages: [user("go"), asst(model({ id: "k5b" }), [call("c1", "read", { path: "a" })]), res("c1", "read", "A")] });
await run("compat-zaiToolStream", model({ compat: { zaiToolStream: true }, id: "k6" }), toolTurn(model({ id: "k6" })));
await run("compat-vllmPriority", model({ compat: { vllmPriority: 3 }, id: "k7" }), { systemPrompt: "SYS", messages: [user("hello")] });
await run("compat-openRouterRouting", model({ compat: { openRouterRouting: { allow_fallbacks: false, data_collection: "deny", max_price: { prompt: 1.5 } } }, id: "k8" }), { systemPrompt: "SYS", messages: [user("hello")] });
await run("compat-openRouterRouting-empty", model({ compat: { openRouterRouting: {} }, id: "k8b" }), { systemPrompt: "SYS", messages: [user("hello")] });
await run("compat-supportsReasoningEffort-false-openai", model({ reasoning: true, compat: { supportsReasoningEffort: false }, id: "k9" }), { systemPrompt: "SYS", messages: [user("hello")] }, { reasoning: "high" });
await run("compat-grammar-tools-flag", model({ compat: { supportsOpenAIGrammarTools: true }, id: "k10" }), { systemPrompt: "SYS", tools, messages: [user("hello")] });
await run("tools-empty-with-history", std, { systemPrompt: "SYS", messages: [user("go"), asst(std, [call("c1", "read", { path: "a" })]), res("c1", "read", "A"), user("again")] });

// ---- D. thinking formats x levels ---------------------------------------------------------------
const formats = ["openai", "openrouter", "deepseek", "together", "zai", "qwen", "qwen-chat-template", "string-thinking", "ant-ling"];
const levels = [undefined, "low", "xhigh"];
const baseMap = { minimal: "min-x", high: "hi-x", xhigh: "xh-x", max: null, off: "off-x" };
for (const f of formats) {
    for (const withMap of [false, true]) {
        const m = model({ reasoning: true, id: `f-${f}${withMap ? "-map" : ""}`, compat: { thinkingFormat: f }, ...(withMap ? { thinkingLevelMap: baseMap } : {}) });
        for (const lv of levels) await run(`format-${f}${withMap ? "-map" : ""}|${lv ?? "off"}`, m, { systemPrompt: "SYS", messages: [user("hello")] }, { reasoning: lv });
    }
}
// chat-template and baseten with their template values
const kw = { enable_thinking: { $var: "thinking.enabled" }, budget: { $var: "thinking.budget" }, effort: { $var: "thinking.effort" }, only_on: { $var: "thinking.effort", omitWhenOff: true }, fixed: "keep", flag: true, nothing: null, num: 3 };
for (const f of ["chat-template", "baseten"]) {
    for (const withMap of [false, true]) {
        const m = model({ reasoning: true, id: `t-${f}${withMap ? "-map" : ""}`, compat: { thinkingFormat: f, chatTemplateKwargs: kw, chatTemplateArgs: kw }, ...(withMap ? { thinkingLevelMap: baseMap } : {}) });
        for (const lv of [undefined, "minimal", "medium", "max"]) await run(`template-${f}${withMap ? "-map" : ""}|${lv ?? "off"}`, m, { systemPrompt: "SYS", messages: [user("hello")] }, { reasoning: lv });
    }
}
// reasoning level clamp with a map that nulls levels and maps xhigh
for (const lv of ["minimal", "low", "xhigh", "max"]) {
    const m = model({ reasoning: true, id: "clamp-map", thinkingLevelMap: { minimal: null, low: null, xhigh: "xh", off: null } });
    await run(`level-clamp-map|${lv}`, m, { systemPrompt: "SYS", messages: [user("hello")] }, { reasoning: lv });
    await run(`level-clamp-map-deepseek|${lv}`, { ...m, id: "clamp-map-ds", compat: { thinkingFormat: "deepseek" } }, { systemPrompt: "SYS", messages: [user("hello")] }, { reasoning: lv });
}
await run("level-on-non-reasoning-model|high", std, { systemPrompt: "SYS", messages: [user("hello")] }, { reasoning: "high" });
// thinking budgets
for (const [field, extra] of [["thinking_token_budget", { supportsThinkingTokenBudget: true }], ["thinking_budget", { thinkingTokenBudgetField: "thinking_budget" }], ["thinking_budget_tokens", { thinkingTokenBudgetField: "thinking_budget_tokens" }]]) {
    for (const [lv, mt] of [["minimal", 4096], ["medium", 4096], ["xhigh", 4096], ["high", 2000], ["high", 900], ["low", 70000]]) {
        const m = model({ reasoning: true, id: `b-${field}`, maxTokens: mt, contextWindow: 200000, compat: extra });
        await run(`budget-${field}|${lv}|${mt}`, m, { systemPrompt: "SYS", messages: [user("hello")] }, { reasoning: lv });
    }
}
await run("budget-explicit-max-tokens", model({ reasoning: true, id: "b2", compat: { supportsThinkingTokenBudget: true } }), { systemPrompt: "SYS", messages: [user("hello")] }, { reasoning: "high", maxTokens: 3000 });

// ---- E. sampling, explicit max tokens -----------------------------------------------------------
await run("sampling-params", model({ id: "s1", samplingParams: { temperature: 0.6, top_p: 0.95, top_k: 40, presence_penalty: 0, chat_template_kwargs: { a: 1 } } }), { systemPrompt: "SYS", messages: [user("hello")] });
await run("sampling-params-override", model({ id: "s2", samplingParams: { max_completion_tokens: 77, model: "renamed" } }), { systemPrompt: "SYS", messages: [user("hello")] });
await run("option-temperature", std, { systemPrompt: "SYS", messages: [user("hello")] }, { temperature: 0.25 });
await run("option-temperature-fraction", std, { systemPrompt: "SYS", messages: [user("hello")] }, { temperature: 0.6 });
await run("option-temperature-zero", std, { systemPrompt: "SYS", messages: [user("hello")] }, { temperature: 0 });
await run("option-temperature-vs-sampling", model({ id: "s3", samplingParams: { temperature: 0.6 } }), { systemPrompt: "SYS", messages: [user("hello")] }, { temperature: 0.25 });
await run("option-max-tokens-smaller", std, { systemPrompt: "SYS", messages: [user("hello")] }, { maxTokens: 100 });
await run("option-max-tokens-larger-than-model", std, { systemPrompt: "SYS", messages: [user("hello")] }, { maxTokens: 9000 });
await run("option-max-tokens-clamped-to-window", model({ id: "s4", contextWindow: 8192, maxTokens: 4096 }), { systemPrompt: "SYS", messages: [user("x".repeat(9000))] }, { maxTokens: 9000 });

// ---- F. reply-length clamp (wire cases) -----------------------------------------------------------
const small = (over = {}) => model({ id: "sm", contextWindow: 8192, maxTokens: 4096, ...over });
await run("clamp-no-usage", small(), { systemPrompt: "s".repeat(4000), messages: [user("u".repeat(12000))] });
await run("clamp-usage-trailing", small(), { systemPrompt: "SYS", tools, messages: [user("q"), asst(small(), [{ type: "text", text: "a" }], { usage: usage(5000), stopReason: "stop" }), user("n".repeat(400))] });
await run("clamp-usage-fits", small(), { systemPrompt: "SYS", tools, messages: [user("q"), asst(small(), [{ type: "text", text: "a" }], { usage: usage(2000), stopReason: "stop" }), user("n".repeat(400))] });
await run("clamp-usage-last-wins", small(), { systemPrompt: "SYS", messages: [user("q"), asst(small(), [{ type: "text", text: "a" }], { usage: usage(1000), stopReason: "stop" }), user("q2"), asst(small(), [{ type: "text", text: "b" }], { usage: usage(3600), stopReason: "stop" }), user("q3")] });
await run("clamp-images", small(), { systemPrompt: "SYS", messages: [{ role: "user", content: [{ type: "text", text: "see" }, { type: "image", data: png, mimeType: "image/png" }, { type: "image", data: png, mimeType: "image/png" }], timestamp: 1 }] });
await run("clamp-emoji-utf16", small(), { systemPrompt: "SYS", messages: [user("😀".repeat(5000))] });
await run("clamp-toolcall-and-thinking", small({ reasoning: true }), { systemPrompt: "SYS", tools, messages: [user("go"), asst(small({ reasoning: true }), [th("t".repeat(3000), "reasoning_content"), call("c1", "bash", { command: "c".repeat(3000) })]), res("c1", "bash", "o".repeat(3000))] });

// ---- G. provider detection matrix (every branch of detectCompat) --------------------------------------
const detect = [
    ["zai-coding-cn", "https://x.invalid/v1", "glm"], ["custom", "https://open.bigmodel.cn/api/paas/v4", "glm"], ["custom", "https://api.z.ai/api/coding/paas/v4", "glm"],
    ["custom", "https://api.together.ai/v1", "tg"], ["together", "https://x.invalid/v1", "tg"],
    ["moonshotai-cn", "https://x.invalid/v1", "kimi"], ["custom", "https://api.moonshot.cn/v1", "kimi"],
    ["custom", "https://gateway.ai.cloudflare.com/v1/a/b/openai", "cf"], ["cloudflare-ai-gateway", "https://x.invalid/v1", "cf"],
    ["cloudflare-workers-ai", "https://x.invalid/v1", "cf"], ["custom", "https://api.cloudflare.com/client/v4/accounts/a/ai/v1", "cf"],
    ["opencode", "https://x.invalid/v1", "oc"], ["custom", "https://opencode.ai/zen/v1", "oc"],
    ["custom", "https://api.chutes.ai/v1", "ch"],
    ["ant-ling", "https://x.invalid/v1", "al"], ["custom", "https://api.ant-ling.com/v1", "al"],
    ["custom", "https://API.DEEPSEEK.COM/v1", "ds"], ["deepseek", "https://x.invalid/v1", "ds"],
    ["openrouter", "https://openrouter.ai/api/v1", "openai/gpt-x"], ["openrouter", "https://openrouter.ai/api/v1", "anthropic/claude-x"], ["custom", "https://openrouter.ai/api/v1", "qwen/q"],
    ["custom", "https://api.x.ai/v1", "grok"], ["xai", "https://x.invalid/v1", "grok"],
    ["cerebras", "https://x.invalid/v1", "cb"], ["custom", "https://api.cerebras.ai/v1", "cb"],
    ["custom", "https://integrate.api.nvidia.com/v1", "nv"], ["nvidia", "https://x.invalid/v1", "nv"],
    ["custom", "https://api.openai.com/v1", "gpt-x"], ["openai", "https://api.openai.com/v1", "gpt-x"],
    ["custom", "http://localhost:11434/v1", "llama"],
];
for (const [provider, baseUrl, id] of detect) {
    const m = model({ provider, baseUrl, id, reasoning: true });
    for (const lv of [undefined, "high"]) await run(`detect|${provider}|${baseUrl}|${id}|${lv ?? "off"}`, m, toolTurn(m), { reasoning: lv });
}

// ---- H. the Hub extension's model (its compat as pz's hub.zig declares it) -----------------------
// pz's Hub model definitions carry explicit compat (store off, system role, max_tokens, no strict) and a
// thinkingLevelMap that lists the levels the catalog names. The base oracle's `hub-like` family has no
// compat and so takes pi-ai's detected defaults (store false, developer role, max_completion_tokens).
const hubExt = model({
    id: "deepseek/chosen", provider: "hub", baseUrl: "http://127.0.0.1:8280/v1", reasoning: true, contextWindow: 8192, maxTokens: 4096,
    compat: { supportsStore: false, supportsDeveloperRole: false, supportsReasoningEffort: true, supportsStrictMode: false, maxTokensField: "max_tokens" },
    thinkingLevelMap: { minimal: null, low: null, medium: null, high: "high", xhigh: null, max: "max" },
});
// The extension passes maxTokens = min(default output, model.maxTokens) to pi-ai
// (provider-hub.ts:76); pz's test Hub model has default output 700.
const hubMax = Math.min(700, hubExt.maxTokens);
for (const lv of [undefined, "high", "max"]) await run(`hub-ext|plain|${lv ?? "off"}`, hubExt, { systemPrompt: "SYS", messages: [user("hello")] }, { reasoning: lv, maxTokens: hubMax });
await run("hub-ext|thinking-history|off", hubExt, { systemPrompt: "SYS", messages: [user("q1"), asst(hubExt, [th("deliberating", ""), { type: "text", text: "a1" }], { stopReason: "stop" }), user("q2")] }, { maxTokens: hubMax });
await run("hub-ext|near-window|off", hubExt, { systemPrompt: "SYS", messages: [user("x".repeat(12000))] }, { maxTokens: hubMax });

// ---- I. seeded differential cases ---------------------------------------------------------------------
// Random but reproducible conversations (mulberry32, fixed seed) over a spread of models, in shapes pz can
// express: no bare-string user content, no image tool results, no errored or aborted assistant messages.
// PI_WIRE_FUZZ_SEED and PI_WIRE_FUZZ_N change the seed and the count; the fixture uses the defaults.
function rng(seed) {
    let a = seed >>> 0;
    return () => {
        a = (a + 0x6d2b79f5) >>> 0;
        let t = a;
        t = Math.imul(t ^ (t >>> 15), t | 1);
        t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
        return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
    };
}
const R = rng(Number(process.env.PI_WIRE_FUZZ_SEED ?? 20261023));
const pick = (xs) => xs[Math.floor(R() * xs.length)];
const chance = (p) => R() < p;
const int = (lo, hi) => lo + Math.floor(R() * (hi - lo + 1));
const words = ["alpha", "beta", "gamma", "delta", "caf\u00e9", "na\u00efve", "\ud83d\ude00", "\u4e2d\u6587", "line\nbreak", "tab\there", "q\"uote", "back\\slash", "</tag>", "{json}", "  pad  "];
const blanks = ["", " ", "\n\t", "\u00a0", "\u3000", "\ufeff", " \u2028 "];
const text = () => (chance(0.12) ? pick(blanks) : Array.from({ length: int(1, 6) }, () => pick(words)).join(chance(0.5) ? " " : ""));
const fuzzModels = [
    { id: "f-std" },
    { id: "f-rsn", reasoning: true },
    { id: "f-vis", input: ["text", "image"], reasoning: true },
    { id: "f-ds", provider: "deepseek", reasoning: true, baseUrl: "https://api.deepseek.com/v1" },
    { id: "anthropic/f-or", provider: "openrouter", reasoning: true, baseUrl: "https://openrouter.ai/api/v1" },
    { id: "f-tg", provider: "together", reasoning: true, baseUrl: "https://api.together.xyz/v1" },
    { id: "f-zai", provider: "zai", reasoning: true, baseUrl: "https://api.z.ai/api/paas/v4" },
    { id: "f-req", reasoning: true, compat: { requiresToolResultName: true, requiresAssistantAfterToolResult: true, requiresReasoningContentOnAssistantMessages: true } },
    { id: "f-txt", reasoning: true, compat: { requiresThinkingAsText: true, thinkingFormat: "qwen", maxTokensField: "max_tokens", supportsStore: false } },
    { id: "f-cc", reasoning: true, compat: { cacheControlFormat: "anthropic", supportsStrictMode: false, supportsDeveloperRole: false }, thinkingLevelMap: { minimal: null, xhigh: "xh", off: "none" } },
];
const sizes = [[4300, 512], [5200, 2048], [9000, 4096], [32000, 4096], [200000, 16384]];
const argSets = [
    { path: "a.txt" }, { path: "b", offset: 3, limit: 10 }, { command: "ls -la \"x y\"", timeout: 2.5 }, {},
    { text: "h\u00e9llo \ud83d\ude00", n: [1, { a: null }], nested: { z: 1, a: 2, "10": true, "2": false } },
];
let fuzzN = 0;
for (let n = 0; n < Number(process.env.PI_WIRE_FUZZ_N ?? 160); n++) {
    const fm = pick(fuzzModels);
    const [cw, mt] = pick(sizes);
    const m = model({ ...fm, contextWindow: cw, maxTokens: mt });
    const foreignOf = (x) => ({ ...x, provider: "other", id: "other-model", api: "anthropic-messages" });
    const useTools = chance(0.7);
    const messages = [];
    let nextCall = 0;
    const turns = int(1, 5);
    for (let t = 0; t < turns; t++) {
        const parts = [{ type: "text", text: text() }];
        if (chance(0.15)) parts.push({ type: "text", text: text() });
        if (chance(0.15)) parts.push({ type: "image", data: png, mimeType: "image/png" });
        if (chance(0.05)) parts.push({ type: "image", data: png, mimeType: "image/jpeg" });
        if (chance(0.03)) messages.push({ role: "user", content: [], timestamp: tick() });
        messages.push({ role: "user", content: parts, timestamp: tick() });
        if (t === turns - 1 && chance(0.25)) break; // ends on the user message half of the time
        const foreign = chance(0.15);
        const am = foreign ? foreignOf(m) : m;
        const blocks = [];
        if (chance(0.3)) blocks.push(th(text(), pick(["", "reasoning_content", "reasoning", "reasoning_text", "other"])));
        if (chance(0.1)) blocks.push(th(text(), pick(["", "reasoning_content"])));
        // pi-ai builds one text block per assistant message from an openai-completions stream.
        // (pz stores no empty delta, so an empty text block cannot exist there either.)
        const answer = chance(0.7) ? { type: "text", text: text() || " " } : null;
        const answerFirst = chance(0.8);
        if (answer && answerFirst) blocks.push(answer);
        const calls = [];
        if (useTools && chance(0.55)) {
            for (let c = int(1, 3); c > 0; c--) {
                const id = `call_${nextCall++}${chance(0.1) && !foreign ? "|item_" + nextCall : ""}`;
                calls.push(call(id, pick(["read", "bash"]), pick(argSets)));
            }
            for (const c of calls) blocks.push(c);
        }
        if (answer && !answerFirst) blocks.push(answer);
        // A response that said nothing leaves no message in pz, so it has nowhere to keep its usage.
        const usageTotal = blocks.length > 0 && chance(0.4) ? int(1, cw) : 0;
        messages.push(asst(am, blocks, { usage: usage(usageTotal), stopReason: calls.length ? "toolUse" : "stop" }));
        // results: a random subset, shuffled, sometimes late (after another user message), sometimes extra
        const answered = calls.filter(() => chance(0.8));
        for (let i = answered.length - 1; i > 0; i--) { const j = Math.floor(R() * (i + 1)); [answered[i], answered[j]] = [answered[j], answered[i]]; }
        const results = answered.map((c) => res(c.id, c.name, chance(0.1) ? null : text() || "ok", chance(0.2)));
        // A result for a call nobody made carries its own tool name, which pz cannot know.
        if (chance(0.05) && !fm.compat?.requiresToolResultName) results.push(res("call_stray", "read", "stray"));
        if (results.length && chance(0.1)) {
            messages.push(user("interjection"));
        }
        for (const r of results) messages.push(r);
    }
    const ctx = { messages };
    if (chance(0.9)) ctx.systemPrompt = chance(0.1) ? "" : Array.from({ length: int(1, 4) }, () => pick(words)).join(" ");
    if (useTools) ctx.tools = chance(0.5) ? tools : [tools[0]];
    const lv = pick([undefined, undefined, "minimal", "low", "medium", "high", "xhigh", "max"]);
    await run(`fuzz|${String(n).padStart(3, "0")}|${fm.id}|${lv ?? "off"}`, m, ctx, { reasoning: lv, ...(chance(0.15) ? { maxTokens: int(1, 3000) } : {}) });
    fuzzN++;
}

// ---- direct clampMaxTokensToContext / estimateContextTokens vectors ---------------------------------
const clamps = [];
function vec(name, m, ctx, maxTokens) {
    clamps.push({
        name, model: m, contextInput: ctx, maxTokens,
        tokens: estimate.estimateContextTokens(ctx).tokens,
        clamped: simple.clampMaxTokensToContext(m, ctx, maxTokens),
    });
}
const win = (cw, mt) => model({ id: "v", contextWindow: cw, maxTokens: mt });
vec("window-zero", win(0, 4096), { systemPrompt: "SYS", messages: [user("hello")] }, 4096);
vec("window-zero-max-zero", win(0, 0), { systemPrompt: "SYS", messages: [user("hello")] }, 0);
vec("max-zero", win(32000, 0), { systemPrompt: "SYS", messages: [user("hello")] }, 0);
vec("negative-room", win(100, 4096), { systemPrompt: "SYS", messages: [user("hello")] }, 4096);
vec("exact-fit", win(4096 + 4096 + 3, 4096), { systemPrompt: "SYS", messages: [user("x".repeat(8))] }, 4096);
vec("rounding", win(9000, 4096), { systemPrompt: "SYS", messages: [user("x".repeat(3)), user("y".repeat(5))] }, 4096);
vec("with-tools", win(9000, 4096), { systemPrompt: "SYS", tools, messages: [user("hi")] }, 4096);
vec("usage-with-tool-results", win(9000, 4096), { systemPrompt: "SYS", tools, messages: [user("hi"), asst(win(9000, 4096), [call("c1", "read", { path: "a" })], { usage: usage(1234) }), res("c1", "read", "r".repeat(40))] }, 4096);
vec("usage-zero-ignored", win(9000, 4096), { systemPrompt: "S".repeat(100), messages: [user("hi"), asst(win(9000, 4096), [{ type: "text", text: "yo" }], { usage: usage(0), stopReason: "stop" })] }, 4096);
vec("unicode-names", win(9000, 4096), { systemPrompt: "SYS", messages: [user("hi"), asst(win(9000, 4096), [call("c1", "réad😀", { p: "é😀" })])] }, 4096);

writeFileSync(out, JSON.stringify({
    module: "pi-ai dist/api/openai-completions.js (+ simple-options.js, utils/estimate.js)",
    moduleSha256: sha("api/openai-completions.js"),
    simpleOptionsSha256: sha("api/simple-options.js"),
    estimateSha256: sha("utils/estimate.js"),
    node: process.version,
    total: cases.length,
    clampTotal: clamps.length,
    cases,
    clamps,
}, null, 1));
console.log("cases", cases.length, "errors", cases.filter((c) => c.error).length, "clamps", clamps.length);
for (const c of cases.filter((c) => c.error)) console.log("ERR", c.name, c.error);
