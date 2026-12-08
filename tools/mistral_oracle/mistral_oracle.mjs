// Mistral-conversations writer oracle for P-25 (evidence only, no network).
//
// It drives the installed pi-ai 1.4.0 `streamSimple` of the
// `mistral-conversations` dialect with a stub `fetch`, and records the exact
// bytes `toMistralWirePayload` hands to `JSON.stringify` as the request body.
// That body is what pz's `src/core/providers/mistral.zig` must reproduce byte
// for byte.
//
// usage: node mistral_oracle.mjs <pi package root> <out.json>
//   <pi package root> holds node_modules/@earendil-works/pi-ai/dist.
//   Extract it from the integ-1.4 ref (git show, never a checkout):
//     git ls-tree -r --name-only integ-1.4 .pi-ref/1.4.0/pi-ai
//
// The cases cover the three thinking rules Pi's `streamSimple` applies
// (a mapped level, a mapped model whose level falls back to "high", and
// `prompt_mode:"reasoning"` when the model has no level map), the in-place
// system message (`getSystemMessageText` at index 0, `renderSystemMessageUpdate`
// after it), `maxTokens` -> `max_tokens`, `promptCacheKey` -> `prompt_cache_key`,
// the current tool set after a transcript removal/addition, an image the model
// cannot see, and Mistral's 9-character tool-call id normalization for a
// foreign turn.
//
// `partial-json` is stubbed (it is imported by pi-ai's json-parse.js but only
// used while parsing *streamed* tool arguments, which this oracle never does);
// the stub is recorded in the fixture provenance.
import { writeFileSync, readFileSync } from "node:fs";
import { createHash } from "node:crypto";
import { pathToFileURL } from "node:url";
import { join } from "node:path";

const [root, out] = process.argv.slice(2);
if (!root || !out) {
    console.error("usage: node mistral_oracle.mjs <pi package root> <out.json>");
    process.exit(2);
}
const aiDir = join(root, "node_modules/@earendil-works/pi-ai/dist");
const imp = (rel) => import(pathToFileURL(join(aiDir, rel)).href);
const mistral = await imp("api/mistral-conversations.js");
const transcript = await imp("utils/transcript.js");
const pkg = JSON.parse(readFileSync(join(root, "node_modules/@earendil-works/pi-ai/package.json"), "utf8"));
const sha = (rel) => createHash("sha256").update(readFileSync(join(aiDir, rel))).digest("hex");

const sse =
    [
        { id: "resp", object: "chat.completion.chunk", created: 0, model: "m", choices: [{ index: 0, delta: { role: "assistant", content: "ok" }, finish_reason: null }] },
        { id: "resp", object: "chat.completion.chunk", created: 0, model: "m", choices: [{ index: 0, delta: {}, finish_reason: "stop" }], usage: { prompt_tokens: 12, completion_tokens: 3, total_tokens: 15 } },
    ]
        .map((chunk) => `data: ${JSON.stringify(chunk)}\n\n`)
        .join("") + "data: [DONE]\n\n";

function stubResponse(body) {
    return {
        ok: true,
        status: 200,
        statusText: "OK",
        headers: new Headers({ "content-type": "text/event-stream" }),
        text: async () => body,
        body: new ReadableStream({
            start(controller) {
                controller.enqueue(new TextEncoder().encode(body));
                controller.close();
            },
        }),
    };
}

async function wireBody(model, context, options, initialSections) {
    // Pi's caller hands the writer a normalized transcript: the leading system
    // message holds the prompt and the initial tools. pz's request keeps the
    // prompt on the leading system message and the tools beside it, so the
    // writer folds them the same way before it resolves the transcript.
    const normalized = transcript.normalizeContext({
        systemPrompt: context.systemPrompt,
        tools: context.tools,
        messages: context.messages,
    });
    if (initialSections && normalized.messages[0]?.role === "system") {
        normalized.messages[0] = { ...normalized.messages[0], sections: initialSections };
    }
    const seen = [];
    const stream = mistral.streamSimple(model, normalized, {
        apiKey: "test-key",
        fetch: async (_url, init) => {
            seen.push(String(init.body));
            return stubResponse(sse);
        },
        ...options,
    });
    for await (const event of stream) {
        if (event.type === "error") throw new Error(`stream error: ${event.error?.errorMessage}`);
    }
    if (seen.length !== 1) throw new Error(`expected one fetch, saw ${seen.length}`);
    return seen[0];
}

const zeroCost = { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 };
function model(over) {
    return {
        id: "mistral-small-latest",
        name: "Mistral Small",
        api: "mistral-conversations",
        provider: "mistral",
        baseUrl: "https://api.mistral.ai",
        reasoning: false,
        input: ["text", "image"],
        cost: zeroCost,
        contextWindow: 32000,
        maxTokens: 4096,
        compat: { supportsMidConvoSystemMessages: true },
        ...over,
    };
}

const read = {
    name: "read",
    description: "Read a file",
    parameters: { type: "object", properties: { path: { type: "string", description: "File path" } }, required: ["path"], additionalProperties: false },
};
const bash = {
    name: "bash",
    description: "Run a command",
    parameters: { type: "object", properties: { command: { type: "string" } }, required: ["command"] },
};
const grep = {
    name: "grep",
    description: "Search files",
    parameters: { type: "object", properties: { pattern: { type: "string" } }, required: ["pattern"] },
};

const png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==";

function usage(total) {
    return { input: total, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: total, cost: { ...zeroCost, total: 0 } };
}

function assistant(m, blocks, stopReason, total, timestamp) {
    return { role: "assistant", api: m.api, provider: m.provider, model: m.id, content: blocks, usage: usage(total), stopReason, timestamp };
}

// Case 1: a mapped thinking level, an in-place system update, a tool set change,
// a same-model tool call, and a prompt cache key.
const mapped = model({ reasoning: true, thinkingLevelMap: { low: "low", medium: "medium", high: "high" } });
const mappedContext = {
    systemPrompt: "You are pz, a coding agent.",
    tools: [read, bash],
    messages: [
        {
            role: "system",
            content: "",
            sections: { thinking: "Think before you answer.", house_style: null },
            toolsRemoved: [{ name: "bash" }],
            toolsAdded: [grep],
            timestamp: 10,
        },
        { role: "user", content: "Read main.zig and tell me what it does.", timestamp: 20 },
        assistant(
            mapped,
            [
                { type: "thinking", thinking: "I should read the file first." },
                { type: "text", text: "Reading it now." },
                { type: "toolCall", id: "call_abcdefg", name: "read", arguments: { path: "main.zig" } },
            ],
            "toolUse",
            1200,
            30,
        ),
        { role: "toolResult", toolCallId: "call_abcdefg", toolName: "read", content: [{ type: "text", text: "pub fn main() void {}\n" }], isError: false, timestamp: 40 },
        { role: "user", content: "Thanks. Summarize it in one line.", timestamp: 50 },
    ],
};
const mappedOptions = { reasoning: "high", sessionId: "sess-1f2e", temperature: 0.2 };

// Case 2: the level is supported but the map does not name it, so the effort
// falls back to "high"; a caller cap wins over the model's own maxTokens.
const fallback = model({ reasoning: true, thinkingLevelMap: { low: "low" }, maxTokens: 2048 });
const fallbackContext = {
    systemPrompt: "You are pz.",
    messages: [
        { role: "user", content: "Say hi.", timestamp: 20 },
        assistant(fallback, [{ type: "text", text: "Hi." }], "stop", 40, 30),
        { role: "user", content: "Again, but in French.", timestamp: 40 },
    ],
};
const fallbackOptions = { reasoning: "medium", sessionId: "sess-fallback", maxTokens: 1024 };

// Case 3: no level map, so the model reasons via `prompt_mode`; no session id,
// so no prompt cache key; an image the model cannot see; a foreign turn whose
// tool-call id Mistral's 9-character normalizer rewrites.
const promptMode = model({ reasoning: true, input: ["text"], maxTokens: 4096 });
const foreign = { api: "openai-completions", provider: "openai", model: "gpt-4o" };
const promptModeContext = {
    messages: [
        {
            role: "user",
            content: [
                { type: "text", text: "What is in this screenshot?" },
                { type: "image", mimeType: "image/png", data: png },
                { type: "text", text: "Answer in one word." },
            ],
            timestamp: 20,
        },
        {
            role: "assistant",
            ...foreign,
            content: [
                { type: "text", text: "Looking." },
                { type: "toolCall", id: "call_abcdefghijklmnop", name: "grep", arguments: { pattern: "pz" } },
            ],
            usage: usage(300),
            stopReason: "toolUse",
            timestamp: 30,
        },
        { role: "toolResult", toolCallId: "call_abcdefghijklmnop", toolName: "grep", content: [{ type: "text", text: "no matches" }], isError: true, timestamp: 40 },
        { role: "user", content: "", timestamp: 50 },
    ],
};
const promptModeOptions = { reasoning: "medium" };

// Case 4: the same transcript without the mid-conversation compat flag, so Pi
// replays every system message into one leading prompt before it writes.
const collapsed = model({ reasoning: true, thinkingLevelMap: { low: "low", medium: "medium", high: "high" }, compat: {} });
const collapsedContext = { systemPrompt: mappedContext.systemPrompt, tools: [read, bash], messages: mappedContext.messages };
const collapsedOptions = { reasoning: "high", sessionId: "sess-collapsed" };

const initialSections = { rule_a: "Be terse.", rule_b: "No em dashes." };

const cases = [];
for (const [name, m, context, options, sections] of [
    ["effort-mapped", mapped, mappedContext, mappedOptions, initialSections],
    ["effort-fallback", fallback, fallbackContext, fallbackOptions, undefined],
    ["prompt-mode", promptMode, promptModeContext, promptModeOptions, undefined],
    ["collapsed-update", collapsed, collapsedContext, collapsedOptions, initialSections],
]) {
    cases.push({
        name,
        model: m,
        options,
        systemPrompt: context.systemPrompt ?? null,
        initialSections: sections ?? null,
        tools: context.tools ?? [],
        messages: context.messages,
        body: await wireBody(m, context, options, sections),
    });
}

const fixture = {
    schema: "mistral-140-writer-v1",
    pi: { package: pkg.name, version: pkg.version, dist: ".pi-ref/1.4.0/pi-ai/dist" },
    nodes: process.version,
    sourceSha256: {
        "api/mistral-conversations.js": sha("api/mistral-conversations.js"),
        "api/simple-options.js": sha("api/simple-options.js"),
        "api/transform-messages.js": sha("api/transform-messages.js"),
        "utils/text.js": sha("utils/text.js"),
        "utils/transcript.js": sha("utils/transcript.js"),
        "utils/hash.js": sha("utils/hash.js"),
    },
    cases,
};
writeFileSync(out, JSON.stringify(fixture, null, 2) + "\n");
console.log(`wrote ${cases.length} cases to ${out}`);
for (const c of cases) console.log(`${c.name}: ${c.body.length} body bytes`);
