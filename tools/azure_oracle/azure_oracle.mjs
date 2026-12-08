// Oracle for the azure-openai-responses writer (pi 1.4.0), P-28.
//
// The fixture it writes is replayed by `src/core/providers/azure_test.zig`: every case's
// `bodyText` is exactly `JSON.stringify(params)` of the params pi-ai 1.4.0 builds, so the
// Zig writer is compared byte for byte.
//
// It imports the real modules of the reference tree:
//   api/openai-responses-shared.js  convertResponsesMessages, convertResponsesTools,
//                                   getResponsesToolSupport
//   api/simple-options.js           buildBaseOptions, resolveSamplingParams
//   api/openai-prompt-cache.js      clampOpenAIPromptCacheKey
//   api/constrained-sampling.js     createGrammarToolInputProperties
//   api/azure-openai-config.js      resolveAzureConfig, resolveDeploymentName
//   utils/transcript.js             getDeclaredTools, resolveTranscript, resolveTranscriptTools
//
// `buildParams` is not exported by `api/azure-openai-responses.js`, so it is copied
// verbatim from that file (lines 148-196 of the 1.4.0 dist). The copy is checked against
// the source sha in the provenance file.
//
// usage: node tools/azure_oracle/azure_oracle.mjs <pi-ai dist dir> <out.json>
// The dist dir is the reference tree's `.pi-ref/1.4.0/pi-ai/dist`, materialized with
// `tools/azure_oracle/materialize.sh`. No network, no Pi profile, no credentials: every
// AZURE_OPENAI_* variable is refused so the ambient environment cannot leak into a case.
import { createHash } from "node:crypto";
import { readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { pathToFileURL } from "node:url";

const [distArg, outArg] = process.argv.slice(2);
if (!distArg || !outArg) {
    console.error("usage: node azure_oracle.mjs <pi-ai dist dir> <out.json>");
    process.exit(2);
}
const dist = distArg;
const imp = (rel) => import(pathToFileURL(join(dist, rel)).href);
const sha = (rel) => createHash("sha256").update(readFileSync(join(dist, rel))).digest("hex");

for (const name of Object.keys(process.env)) {
    if (name.startsWith("AZURE_OPENAI_")) {
        console.error(`refusing to run with ${name} in the environment: cases pass their own env`);
        process.exit(2);
    }
}

const shared = await imp("api/openai-responses-shared.js");
const simple = await imp("api/simple-options.js");
const cache = await imp("api/openai-prompt-cache.js");
const constrained = await imp("api/constrained-sampling.js");
const azureConfig = await imp("api/azure-openai-config.js");
const transcript = await imp("utils/transcript.js");

const { convertResponsesMessages, convertResponsesTools, getResponsesToolSupport } = shared;
const { buildBaseOptions, resolveSamplingParams } = simple;
const { clampOpenAIPromptCacheKey } = cache;
const { createGrammarToolInputProperties } = constrained;
const { resolveAzureConfig, resolveDeploymentName } = azureConfig;
const { getDeclaredTools, normalizeContext, resolveTranscript, resolveTranscriptTools } = transcript;

const AZURE_TOOL_CALL_PROVIDERS = new Set(["openai", "openai-codex", "opencode", "azure"]);
// OpenAI Responses rejects max_output_tokens below 16: https://github.com/earendil-works/pi/issues/6265
const OPENAI_RESPONSES_MIN_OUTPUT_TOKENS = 16;

// ── copied verbatim from api/azure-openai-responses.js (1.4.0) ─────────────────────────
function buildParams(model, context, options, deploymentName, grammarToolInputProperties = createGrammarToolInputProperties(getDeclaredTools(context.messages), model.compat?.supportsOpenAIGrammarTools ?? false)) {
    const supportsAdditionalTools = model.compat?.supportsAdditionalTools ?? false;
    const supportsToolSearch = model.compat?.supportsToolSearch ?? false;
    const transcriptTools = resolveTranscriptTools(context.messages, getResponsesToolSupport({
        supportsMidConvoSystemMessages: model.compat?.supportsMidConvoSystemMessages ?? false,
        supportsAdditionalTools,
        supportsToolSearch,
    }));
    const messages = convertResponsesMessages(model, context, AZURE_TOOL_CALL_PROVIDERS, {
        grammarToolInputProperties,
        supportsMidConvoSystemMessages: model.compat?.supportsMidConvoSystemMessages ?? false,
        supportsAdditionalTools,
        supportsToolSearch,
        toolOptions: {
            supportsStrictMode: model.compat?.supportsStrictMode ?? true,
            supportsOpenAIGrammarTools: model.compat?.supportsOpenAIGrammarTools ?? false,
        },
    });
    const params = {
        model: deploymentName,
        input: messages,
        stream: true,
        prompt_cache_key: clampOpenAIPromptCacheKey(options?.sessionId),
        store: false,
    };
    if (options?.maxTokens) {
        params.max_output_tokens = Math.max(options.maxTokens, OPENAI_RESPONSES_MIN_OUTPUT_TOKENS);
    }
    if (options?.temperature !== undefined) {
        params.temperature = options?.temperature;
    }
    if (transcriptTools.requestTools.length > 0) {
        params.tools = convertResponsesTools(transcriptTools.requestTools, {
            supportsStrictMode: model.compat?.supportsStrictMode ?? true,
            supportsOpenAIGrammarTools: model.compat?.supportsOpenAIGrammarTools ?? false,
        });
    }
    if (options?.toolChoice !== undefined) {
        params.tool_choice = options.toolChoice;
    }
    const reasoningEffort = options?.reasoningEffort ?? (options?.reasoningSummary ? "medium" : undefined);
    if (model.reasoning) {
        if (reasoningEffort) {
            const effort = options?.reasoningEffort
                ? (model.thinkingLevelMap?.[options.reasoningEffort] ?? options.reasoningEffort)
                : reasoningEffort;
            params.reasoning = {
                effort: effort,
                summary: options?.reasoningSummary || "auto",
            };
            params.include = ["reasoning.encrypted_content"];
        }
        else if (model.thinkingLevelMap?.off !== null) {
            params.reasoning = {
                effort: (model.thinkingLevelMap?.off ?? "none"),
            };
        }
    }
    // Last so model and request sampling parameters override named request fields.
    const samplingParams = resolveSamplingParams(model, reasoningEffort ?? "off", options?.samplingParams);
    if (samplingParams) {
        Object.assign(params, samplingParams);
    }
    return params;
}
// ── end of the verbatim copy ───────────────────────────────────────────────────────────

const zeroCost = { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 };

function model(over) {
    return {
        id: "gpt-5.2-deploy",
        name: "GPT-5.2",
        api: "azure-openai-responses",
        provider: "azure",
        baseUrl: "https://res.openai.azure.com/openai/v1",
        reasoning: false,
        input: ["text", "image"],
        cost: zeroCost,
        contextWindow: 32000,
        maxTokens: 4096,
        ...over,
    };
}

const tools = [
    {
        name: "read",
        description: "Read a file",
        parameters: { type: "object", properties: { path: { type: "string", description: "Path" } }, required: ["path"] },
    },
    {
        name: "bash",
        description: "Run a command",
        parameters: { type: "object", properties: { command: { type: "string" } }, required: ["command"] },
    },
];

const usage = { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0, cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 } };
const png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==";

const user = (text) => ({ role: "user", content: [{ type: "text", text }], timestamp: 1 });
const imageUser = (text) => ({
    role: "user",
    content: [
        { type: "text", text },
        { type: "image", mimeType: "image/png", data: png },
    ],
    timestamp: 2,
});
const asst = (content, extra = {}) => ({
    role: "assistant",
    content,
    api: "azure-openai-responses",
    provider: "azure",
    model: "gpt-5.2-deploy",
    usage,
    stopReason: "toolUse",
    timestamp: 3,
    ...extra,
});
const call = (id, name, args) => ({ type: "toolCall", id, name, arguments: args });
const result = (id, name, text, extra = {}) => ({ role: "toolResult", toolCallId: id, toolName: name, content: [{ type: "text", text }], isError: false, timestamp: 4, ...extra });

// The conversation every case shares unless it says otherwise: one user turn, one assistant
// turn with text and a tool call, and the tool result. Pi's msg ids (`msg_pi_1`, ...) depend on
// this order, so the fixture pins it.
const conversation = {
    messages: [
        user("hello"),
        asst([{ type: "text", text: "reading it now" }, call("call-1", "read", { path: "src/a.zig" })]),
        result("call-1", "read", "file contents"),
        user("thanks"),
        asst([{ type: "text", text: "done" }], { stopReason: "stop" }),
    ],
    tools,
};
const cases = [
    {
        name: "basic",
        model: model({}),
        azure: {},
        context: { systemPrompt: "You are pz.", ...conversation },
        request: { maxTokens: 4096, temperature: 0.25, reasoning: "off", sessionId: "sess-1" },
    },
    {
        name: "min-output-floor",
        model: model({}),
        azure: {},
        context: { systemPrompt: "SYS", messages: [user("hi")], tools },
        // 8 tokens is below the Responses API's floor: the body carries 16.
        request: { maxTokens: 8, reasoning: "off", sessionId: "sess-2" },
    },
    {
        name: "summary-only",
        model: model({ reasoning: true }),
        azure: {},
        context: { systemPrompt: "SYS", messages: [user("hi")], tools },
        // No level, only a summary: the effort is `medium` and the map is not consulted.
        request: { maxTokens: 1024, reasoning: "off", reasoningSummary: "concise", sessionId: "sess-3" },
    },
    {
        name: "off-map-null",
        model: model({ reasoning: true, thinkingLevelMap: { off: null } }),
        azure: {},
        context: { systemPrompt: "SYS", messages: [user("hi")] },
        // `thinkingLevelMap.off === null` means the model has no "no reason" effort: nothing.
        request: { maxTokens: 1024, reasoning: "off", sessionId: "sess-4" },
    },
    {
        name: "off-map-absent",
        model: model({ reasoning: true }),
        azure: {},
        context: { systemPrompt: "SYS", messages: [user("hi")] },
        // No map: the off effort is `none`.
        request: { maxTokens: 1024, reasoning: "off", sessionId: "sess-5" },
    },
    {
        name: "mapped-effort",
        model: model({ reasoning: true, thinkingLevelMap: { high: "xhigh" } }),
        azure: {},
        context: { systemPrompt: "SYS", messages: [user("hi")] },
        request: { maxTokens: 2048, reasoning: "high", sessionId: "sess-6" },
    },
    {
        name: "resource-name",
        model: model({}),
        // The resource name builds the base URL; the deployment map renames the wire model.
        azure: { env: { AZURE_OPENAI_RESOURCE_NAME: "my-res", AZURE_OPENAI_DEPLOYMENT_NAME_MAP: "gpt-5.2-deploy=prod-deploy,other=other-deploy" } },
        context: { systemPrompt: "SYS", messages: [user("hi")], tools },
        request: { maxTokens: 4096, reasoning: "off", sessionId: "sess-7" },
    },
    {
        name: "base-url-normalized",
        model: model({}),
        // An azure host with a bare path normalizes to the /openai/v1 surface.
        azure: { azureBaseUrl: "https://res.openai.azure.com/" },
        context: { systemPrompt: "SYS", messages: [user("hi")] },
        request: { maxTokens: 4096, reasoning: "off", sessionId: "sess-8" },
    },
    {
        name: "sampling-params",
        model: model({
            reasoning: true,
            samplingParams: { temperature: 0.3, top_p: 0.9 },
            samplingParamsByThinkingLevel: { medium: { temperature: 0.1 } },
        }),
        azure: {},
        context: { systemPrompt: "SYS", messages: [user("hi")], tools },
        // Sampling params are assigned last: the level's temperature wins over the model's.
        request: { maxTokens: 4096, reasoning: "medium", sessionId: "sess-9" },
    },
    {
        name: "clamped-window",
        model: model({ contextWindow: 1000, maxTokens: 4096 }),
        azure: {},
        context: { systemPrompt: "SYS", messages: [user("hi")], tools },
        // The reply is clamped to the room left in the context: one token.
        request: { maxTokens: 4096, reasoning: "off", sessionId: "sess-a" },
    },
    {
        name: "image-and-tool-images",
        model: model({}),
        azure: {},
        context: { systemPrompt: "SYS", messages: [imageUser("what is this?")], tools },
        request: { maxTokens: 4096, reasoning: "off", sessionId: "sess-b" },
    },
    {
        name: "tool-choice",
        model: model({}),
        azure: {},
        context: { systemPrompt: "SYS", messages: [user("hi")], tools },
        request: { maxTokens: 4096, reasoning: "off", sessionId: "sess-c", toolChoice: "auto" },
    },
    {
        name: "sections",
        model: model({}),
        azure: {},
        // pi 1.4.0's sectioned system prompt: `getSystemMessageText` joins content and
        // sections with a blank line.
        context: { systemPrompt: "SYS", systemSections: { preamble: "P", rules: "R1\nR2", empty: "" }, messages: [user("hi")], tools },
        request: { maxTokens: 4096, reasoning: "off", sessionId: "sess-d" },
    },
    {
        name: "mid-convo-system",
        model: model({ compat: { supportsMidConvoSystemMessages: true } }),
        azure: {},
        // A later system message is rendered with `renderSystemMessageUpdate`.
        context: {
            systemPrompt: "SYS",
            messages: [user("hi"), { role: "system", content: "", sections: { rules: "R3" }, timestamp: 5 }, user("go on")],
            tools,
        },
        request: { maxTokens: 4096, reasoning: "off", sessionId: "sess-e" },
    },
    {
        name: "collapsed-system",
        model: model({}),
        azure: {},
        // Without mid-conversation system messages the later one is folded into the leading
        // prompt by `collapseSystemMessages`.
        context: {
            systemPrompt: "SYS",
            messages: [user("hi"), { role: "system", content: "", sections: { rules: "R3" }, timestamp: 5 }, user("go on")],
            tools,
        },
        request: { maxTokens: 4096, reasoning: "off", sessionId: "sess-f" },
    },
];

const out = [];
for (const item of cases) {
    const options = { ...item.request, env: item.azure.env, azureBaseUrl: item.azure.azureBaseUrl, azureApiVersion: item.azure.azureApiVersion, azureResourceName: item.azure.azureResourceName, azureDeploymentName: item.azure.azureDeploymentName };
    const context = item.context;
    // `streamSimple` → `stream` → `buildParams`, the path a pi session takes. The provider
    // sees a TranscriptContext: `normalizeContext` folds `systemPrompt` and `tools` into the
    // leading system message before any API writer runs (pi-agent-core does this upstream).
    const base = buildBaseOptions(item.model, context, { maxTokens: item.request.maxTokens, temperature: item.request.temperature, reasoning: item.request.reasoning, samplingParams: item.request.samplingParams, sessionId: item.request.sessionId }, "oracle-key");
    const clampedReasoning = item.request.reasoning ? (await import(pathToFileURL(join(dist, "models.js")).href)).clampThinkingLevel(item.model, item.request.reasoning) : undefined;
    const reasoningEffort = clampedReasoning === "off" ? undefined : clampedReasoning;
    const streamOptions = { ...base, reasoningEffort, reasoningSummary: item.request.reasoningSummary, toolChoice: item.request.toolChoice };
    const normalized = resolveTranscript(normalizeContext(context), item.model.compat?.supportsMidConvoSystemMessages);
    // pi 1.4.0's sectioned system prompt lives on the message, not in `systemPrompt`: the
    // initial message carries `sections`, and `getSystemMessageText` renders them.
    if (item.context.systemSections) {
        const lead = normalized.messages[0];
        if (lead?.role !== "system") throw new Error(`${item.name}: sections without a leading system message`);
        normalized.messages[0] = { ...lead, sections: item.context.systemSections };
    }
    const deploymentName = resolveDeploymentName(item.model, options);
    const grammar = createGrammarToolInputProperties(getDeclaredTools(normalized.messages), item.model.compat?.supportsOpenAIGrammarTools ?? false);
    const params = buildParams(item.model, normalized, streamOptions, deploymentName, grammar);
    const config = resolveAzureConfig(item.model, options);
    const expectedFloor = Math.max(base.maxTokens, OPENAI_RESPONSES_MIN_OUTPUT_TOKENS);
    if (params.max_output_tokens !== expectedFloor) throw new Error(`${item.name}: max_output_tokens ${params.max_output_tokens} != clamped ${expectedFloor}`);
    out.push({
        name: item.name,
        model: item.model,
        azure: item.azure,
        context,
        request: item.request,
        resolved: { deploymentName, baseUrl: config.baseUrl, apiVersion: config.apiVersion, clampedMaxTokens: base.maxTokens, reasoningEffort: reasoningEffort ?? null },
        bodyText: JSON.stringify(params),
        body: params,
    });
}

writeFileSync(
    outArg,
    JSON.stringify(
        {
            module: "pi-ai dist/api/azure-openai-responses.js",
            moduleSha256: sha("api/azure-openai-responses.js"),
            node: process.version,
            total: out.length,
            cases: out,
        },
        null,
        1,
    ) + "\n",
);
console.error(`wrote ${out.length} cases to ${outArg}`);
