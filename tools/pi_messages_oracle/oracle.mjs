// Oracle for the Pi 1.4.0 `pi-messages` writer. Runs the shipped
// `.pi-ref/1.4.0/pi-ai/dist/api/pi-messages.js` and prints the reference JSON
// that `src/core/providers/p29_pi_messages_reference.json` pins.
//
// Usage: PI_REF_ROOT=/path/to/repo node tools/pi_messages_oracle/oracle.mjs > src/core/providers/p29_pi_messages_reference.json
//
// Nothing the writer computes is stubbed:
//   `partial-json` -> an inert `parse()`; the SSE argument-repair path is the
//                     only consumer, and it never runs while the payload is
//                     being built or handed to `fetch`.
import { register } from "node:module";
import { fileURLToPath, pathToFileURL } from "node:url";
import path from "node:path";

const repo = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..", "..");
const pi_root = process.env.PI_REF_ROOT
    ? path.resolve(process.env.PI_REF_ROOT, ".pi-ref", "1.4.0")
    : path.join(repo, ".pi-ref", "1.4.0");
const dist = pathToFileURL(path.join(pi_root, "pi-ai", "dist") + "/").href;

register(
    `data:text/javascript,${
        encodeURIComponent(
            `const stubs = { "partial-json": "data:text/javascript,export const parse=()=>({});export default {parse}" };\n` +
                `export async function resolve(specifier, context, next) {\n` +
                `  const target = stubs[specifier];\n` +
                `  return target ? { url: target, shortCircuit: true } : next(specifier, context);\n` +
                `}\n`,
        )
    }`,
    import.meta.url,
);

const { stream } = await import(dist + "api/pi-messages.js");
const { normalizeContext } = await import(dist + "utils/transcript.js");

delete process.env.PI_CACHE_RETENTION;

// Tool declarations exactly as pi's `toToolDeclaration` keeps them: name,
// description, parameters. `JSON.stringify` compacts the parameter objects.
const tools = [
    { name: "read", description: "Read a file", parameters: { type: "object", properties: { path: { type: "string" } }, required: ["path"] } },
    { name: "bash", description: "Run a command", parameters: { type: "object", properties: { command: { type: "string" } } } },
];

// Pi's `createEmptyUsage` cost half: pz does not model model prices, so the
// accounting fields stay zero on both sides.
const usage = (input, output, cacheRead, cacheWrite) => ({
    input,
    output,
    cacheRead,
    cacheWrite,
    totalTokens: input + output + cacheRead + cacheWrite,
    cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 },
});

const userMessage = (content, timestamp) => ({ role: "user", content, timestamp });

// `createEventConverter`'s field order: role, content, api, provider, model,
// usage, stopReason, timestamp (errorMessage, when set, before the timestamp,
// as in `createErrorEvent`).
const assistantMessage = (model, content, timestamp) => ({
    role: "assistant",
    content,
    api: model.api,
    provider: model.provider,
    model: model.id,
    usage: usage(11, 22, 3, 4),
    stopReason: "toolUse",
    timestamp,
});

// `createToolResultMessage`'s field order: role, toolCallId, toolName, content,
// details, usage, isError, durationMs, timestamp.
const toolResultMessage = (toolCallId, toolName, content, timestamp) => ({
    role: "toolResult",
    toolCallId,
    toolName,
    content,
    details: { truncated: false },
    isError: false,
    timestamp,
});

const baseModel = {
    id: "gateway-one",
    provider: "acme",
    api: "pi-messages",
    baseUrl: "https://gateway.example.com/v1///",
    reasoning: true,
    input: ["text", "image"],
    cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
    contextWindow: 200000,
    maxTokens: 8192,
};

// A transcript the way Pi 1.4.0 holds it: the sectioned prompt is a system
// message whose `toolsAdded` lands after `timestamp` (`withToolChanges`), and
// the sections themselves come from `_preparePromptAndToolLoadout`.
const sectionedSystem = {
    role: "system",
    content: "You are pi.",
    sections: { env: "<env>cwd=/work</env>", skills: "<skills></skills>" },
    timestamp: 0,
    toolsAdded: tools,
    toolsRemoved: [{ name: "grep" }],
};

const cases = [
    {
        name: "full",
        model: baseModel,
        // normalizeContext is pi's own fold; with no top-level prompt or tools it adds nothing.
        context: normalizeContext({
            messages: [
                sectionedSystem,
                userMessage([{ type: "text", text: "what is in a.txt?" }, { type: "image", data: "iVBORw0KGgo=", mimeType: "image/png" }], 1712345678901),
                assistantMessage(baseModel, [
                    { type: "thinking", thinking: "look first", thinkingSignature: "sig-1" },
                    { type: "text", text: "Reading it." },
                    { type: "toolCall", id: "call-1", name: "read", arguments: { path: "a.txt" } },
                ], 1712345678902),
                toolResultMessage("call-1", "read", [{ type: "text", text: "hello\n" }], 1712345678903),
            ],
        }),
        options: {
            temperature: 0.4,
            maxTokens: 4096,
            reasoning: "high",
            cacheRetention: "long",
            sessionId: "sess-abcdef",
            toolChoice: { type: "tool", name: "read" },
        },
        identity: undefined,
        headers: undefined,
    },
    {
        name: "declare-tools",
        model: baseModel,
        // Pi's `declareToolChanges` head: `withToolChanges({role:"system",
        // content:"", timestamp}, changes)` appends the tool delta after the
        // timestamp. Date.now is pinned to 0, as in the rest of the fixture.
        context: {
            messages: [
                { role: "system", content: "", timestamp: 0, toolsAdded: tools },
                userMessage([{ type: "text", text: "hi" }], 7),
            ],
        },
        options: {},
        identity: undefined,
        headers: undefined,
    },
    {
        // `resolveCacheRetention`'s legacy env opt-in.
        name: "env-cache-retention",
        model: baseModel,
        context: normalizeContext({ messages: [sectionedSystem, userMessage([{ type: "text", text: "hi" }], 8)] }),
        options: { sessionId: "sess-min" },
        env: { PI_CACHE_RETENTION: "long" },
        identity: undefined,
        headers: undefined,
    },
    {
        // `providerHeadersToRecord`: the caller's `user-agent` replaces the
        // identity's `User-Agent` (case-insensitively) and moves to the end.
        name: "identity-short",
        model: baseModel,
        context: normalizeContext({ messages: [sectionedSystem, userMessage([{ type: "text", text: "hi" }], 9)] }),
        options: { toolChoice: "none", reasoning: "off", temperature: 0 },
        identity: { userAgent: "short", attribution: { name: "pi", url: "https://pi.dev", categories: ["cli-agent"] } },
        headers: { "x-extra": "1", "user-agent": "caller-ua" },
    },
    {
        // `getAttributionHeaders` on an OpenRouter target, plus `?debug=1`.
        name: "identity-attribution",
        model: { ...baseModel, provider: "openrouter", baseUrl: "https://openrouter.ai/api/v1" },
        context: normalizeContext({ messages: [sectionedSystem, userMessage([{ type: "text", text: "hi" }], 10)] }),
        options: { debug: true },
        identity: { userAgent: { custom: "my-agent/9" }, attribution: { name: "pi", url: "https://pi.dev", categories: ["cli-agent", "coding"] } },
        headers: undefined,
    },
    {
        // `createErrorEvent`'s assistant message: an error turn stays in the transcript.
        name: "failed-turn",
        model: baseModel,
        context: normalizeContext({
            messages: [
                sectionedSystem,
                userMessage([{ type: "text", text: "hi" }], 11),
                {
                    role: "assistant",
                    content: [],
                    api: baseModel.api,
                    provider: baseModel.provider,
                    model: baseModel.id,
                    usage: usage(0, 0, 0, 0),
                    stopReason: "error",
                    errorMessage: "boom",
                    timestamp: 1712345678904,
                },
            ],
        }),
        options: {},
        identity: undefined,
        headers: undefined,
    },
];

const results = [];
for (const testCase of cases) {
    for (const [key, value] of Object.entries(testCase.env ?? {})) process.env[key] = value;
    // pi-messages calls `(options?.fetch ?? globalThis.fetch)(url, init)`, so the
    // capture sees the real url, header record and body json.
    const captured = { url: null, headers: null, body: null };
    const fetchStub = async (url, init) => {
        captured.url = url.toString();
        captured.headers = init.headers ?? null;
        captured.body = init.body;
        return {
            ok: false,
            status: 400,
            statusText: "Bad Request",
            text: async () => JSON.stringify({ error: { message: "capture", code: "capture" } }),
            headers: { entries: () => [] },
        };
    };
    stream(testCase.model, testCase.context, {
        ...testCase.options,
        apiKey: "test-key",
        fetch: fetchStub,
        identity: testCase.identity,
        headers: testCase.headers,
    });
    // The payload is handed to fetch synchronously inside the async body; a
    // bounded wait is a deadline, not a poll loop that can hang.
    for (let i = 0; i < 1000 && captured.body === null; i++) await new Promise((resolve) => setTimeout(resolve, 1));
    if (captured.body === null) throw new Error(`no capture for ${testCase.name}`);
    for (const key of Object.keys(testCase.env ?? {})) delete process.env[key];
    results.push({
        name: testCase.name,
        model: testCase.model,
        context: testCase.context,
        options: testCase.options,
        env: testCase.env ?? {},
        headers: testCase.headers ?? null,
        identity: testCase.identity ?? null,
        expected: captured,
    });
}

process.stdout.write(JSON.stringify({ schema: "p29-pi-messages-reference-v1", cases: results }, null, 2) + "\n");
