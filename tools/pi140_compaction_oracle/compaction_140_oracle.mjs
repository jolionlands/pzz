#!/usr/bin/env node
// Regenerate `src/core/session/compaction_140_reference.json` with pi 1.4.0's own
// compaction code.
//
//   node tools/pi140_compaction_oracle/compaction_140_oracle.mjs [--out <path>] [--scratch <dir>]
//
// Provenance for the fixture (see its `.provenance.json`): the summary prompts, the request
// options and the serialized conversation are what pi 1.4.0's `compact()` and
// `serializeConversation()` produce, not a hand-written expectation. The tree is read read-only
// out of git (`git show integ-1.4:.pi-ref/1.4.0/pi-coding-agent/<path>`, the import closure of
// `dist/core/compaction/compaction.js`) into a scratch directory; nothing is merged or checked
// out.
//
// The model call is a recording stub: pi's own `compact()` is called with a `streamFn` that
// records the request (its prompt and its options) and then answers one text block. Nothing is
// sent: no network, no credentials, no profile, no session file.
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { dirname, join, posix } from "node:path";
import { pathToFileURL } from "node:url";

const ROOT = ".pi-ref/1.4.0/pi-coding-agent";
const PI_AI = ".pi-ref/1.4.0/pi-ai";
const REF = "integ-1.4";
const args = process.argv.slice(2);
const argOf = (flag, fallback) => {
    const i = args.indexOf(flag);
    return i === -1 ? fallback : args[i + 1];
};
const OUT = argOf("--out", "src/core/session/compaction_140_reference.json");
const SCRATCH = argOf("--scratch", ".zig-cache/compaction-140-oracle");

// ---- 1. extract the import closure read-only out of git -------------------------------

const gitShow = (path) => execFileSync("git", ["show", `${REF}:${path}`], { maxBuffer: 1 << 26 }).toString("utf8");

function extract() {
    rmSync(SCRATCH, { recursive: true, force: true });
    const seen = new Set();
    const queue = [
        `${ROOT}/dist/core/compaction/compaction.js`,
        `${ROOT}/dist/core/compaction/utils.js`,
    ];
    const sources = {};
    while (queue.length > 0) {
        const path = queue.pop();
        if (seen.has(path)) continue;
        seen.add(path);
        const text = gitShow(path);
        sources[path] = text;
        const rel = path.slice(ROOT.length + 1);
        const dst = join(SCRATCH, "pi-coding-agent", rel);
        mkdirSync(dirname(dst), { recursive: true });
        writeFileSync(dst, text);
        for (const spec of text.matchAll(/from\s+"([^"]+)"/g)) {
            if (!spec[1].startsWith(".")) continue;
            queue.push(`${ROOT}/${posix.normalize(posix.join(posix.dirname(rel), spec[1]))}`);
        }
    }
    // pi-ai's own text/transcript helpers, extracted for the same reason.
    const aiSources = {};
    for (const rel of ["dist/utils/text.js", "dist/utils/transcript.js"]) {
        const text = gitShow(`${PI_AI}/${rel}`);
        aiSources[`${PI_AI}/${rel}`] = text;
        const dst = join(SCRATCH, "node_modules", "@earendil-works", "pi-ai", posix.basename(rel));
        mkdirSync(dirname(dst), { recursive: true });
        writeFileSync(dst, text);
    }
    return { sources, aiSources };
}

function stub(name, code, extra = {}) {
    const dir = join(SCRATCH, "node_modules", name);
    mkdirSync(dir, { recursive: true });
    writeFileSync(join(dir, "package.json"), JSON.stringify({
        name,
        version: "0.0.0-pi-oracle-stub",
        type: "module",
        main: "index.js",
        exports: { ".": "./index.js", ...extra },
    }));
    writeFileSync(join(dir, "index.js"), code);
}

const { sources, aiSources } = extract();

// The pi-ai stub: the real `contentText`/`normalizeContext` (extracted from git) plus the two
// helpers the compaction module imports that have no bearing on the recorded request.
const aiDir = join(SCRATCH, "node_modules", "@earendil-works", "pi-ai");
mkdirSync(aiDir, { recursive: true });
writeFileSync(join(aiDir, "package.json"), JSON.stringify({
    name: "@earendil-works/pi-ai",
    version: "1.4.0",
    type: "module",
    exports: { ".": "./index.js", "./compat": "./compat.js" },
}));
writeFileSync(join(aiDir, "index.js"), [
    'export { contentText, getSystemMessageText } from "./text.js";',
    'export { normalizeContext, getCurrentSystemMessage } from "./transcript.js";',
    'export async function retryAssistantCall(produce) { return produce(); }',
    'export function uuidv7() { return "0193f0c0-0000-7000-8000-000000000000"; }',
].join("\n"));
writeFileSync(join(aiDir, "compat.js"), [
    'export async function completeSimple() { throw new Error("the oracle always passes a streamFn"); }',
].join("\n"));
// `utils/child-process.js` imports `cross-spawn`; the compaction path never calls it.
stub("cross-spawn", 'export default function crossSpawn() { throw new Error("not used by the compaction oracle"); }\n');

// ---- 2. the cases the fixture records -----------------------------------------------

const MODEL = {
    id: "fixture",
    name: "fixture",
    api: "openai-completions",
    provider: "fixture",
    baseUrl: "https://offline.invalid/v1",
    reasoning: true,
    input: ["text"],
    contextWindow: 10000,
    maxTokens: 4096,
    cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
};

const ZERO_COST = { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 };
const usage = { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0, cost: ZERO_COST };

const user = (text, timestamp = 1) => ({ role: "user", content: [{ type: "text", text }], timestamp });
const assistant = (content, timestamp = 2) => ({
    role: "assistant",
    content,
    api: MODEL.api,
    provider: MODEL.provider,
    model: MODEL.id,
    usage,
    stopReason: "stop",
    timestamp,
});
const toolResult = (content, timestamp = 3) => ({
    role: "toolResult",
    toolCallId: "c1",
    toolName: "read",
    content: [{ type: "text", text: content }],
    isError: false,
    timestamp,
});

// The conversation the summary requests serialize. It carries a thinking block, a text block and
// a tool call, so the recorded text shows what pi keeps and what it drops.
const CONVERSATION = [
    user("Keep the cobalt note."),
    assistant([
        { type: "thinking", thinking: "the note mentions cobalt" },
        { type: "text", text: "Noted." },
        { type: "toolCall", id: "c1", name: "read", arguments: { path: "notes.md" } },
    ]),
    toolResult("cobalt"),
];

const TURN_PREFIX = [
    user("And again."),
    assistant([
        { type: "thinking", thinking: "more reasoning" },
        { type: "text", text: "Again." },
    ]),
];

const SETTINGS = { enabled: true, reserveTokens: 16384, keepRecentTokens: 20000 };

function preparation(messagesToSummarize, turnPrefixMessages, isSplitTurn, previousSummary = undefined) {
    return {
        firstKeptEntryId: "e02",
        messagesToSummarize,
        turnPrefixMessages,
        isSplitTurn,
        tokensBefore: 1234,
        previousSummary,
        fileOps: { read: new Set(), written: new Set(), edited: new Set() },
        settings: SETTINGS,
    };
}

const SUMMARY_ROWS = [
    { id: "history", customInstructions: null, messages: CONVERSATION, prefix: [], prep: () => preparation(CONVERSATION, [], false) },
    {
        id: "history-with-focus",
        customInstructions: "keep the file names",
        messages: CONVERSATION,
        prefix: [],
        prep: () => preparation(CONVERSATION, [], false),
    },
    {
        id: "history-with-previous-summary",
        customInstructions: null,
        messages: CONVERSATION,
        prefix: [],
        prep: () => preparation(CONVERSATION, [], false, "the earlier checkpoint"),
    },
    { id: "turn-prefix", customInstructions: null, messages: [], prefix: TURN_PREFIX, prep: () => preparation([], TURN_PREFIX, true) },
    {
        id: "turn-prefix-with-focus",
        customInstructions: "keep the file names",
        messages: [],
        prefix: TURN_PREFIX,
        prep: () => preparation([], TURN_PREFIX, true),
    },
    {
        id: "split-turn",
        customInstructions: null,
        messages: CONVERSATION,
        prefix: TURN_PREFIX,
        prep: () => preparation(CONVERSATION, TURN_PREFIX, true),
    },
    {
        id: "split-turn-with-focus",
        customInstructions: "keep the file names",
        messages: CONVERSATION,
        prefix: TURN_PREFIX,
        prep: () => preparation(CONVERSATION, TURN_PREFIX, true),
    },
];

// ---- 3. run pi's own compaction -------------------------------------------------------

const imp = (rel) => import(pathToFileURL(join(SCRATCH, rel)).href);
const C = await imp("pi-coding-agent/dist/core/compaction/compaction.js");
const U = await imp("pi-coding-agent/dist/core/compaction/utils.js");
const M = await imp("pi-coding-agent/dist/core/messages.js");

const summaryRows = [];
for (const row of SUMMARY_ROWS) {
    const requests = [];
    const streamFn = async (_model, context, options) => {
        const system = context.messages.find((m) => m.role === "system");
        const userMessage = context.messages.find((m) => m.role === "user");
        requests.push({
            systemPrompt: system?.content ?? "",
            userText: userMessage.content.map((b) => b.text ?? "").join(""),
            options: {
                hasMaxTokens: Object.hasOwn(options, "maxTokens"),
                maxTokens: options.maxTokens ?? null,
                reasoning: options.reasoning ?? null,
                cacheRetention: options.cacheRetention ?? null,
                sessionIdIsUuid: /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/.test(options.sessionId ?? ""),
            },
        });
        return {
            result: async () => ({
                content: [{ type: "text", text: "SUMMARY" }],
                stopReason: "stop",
                usage,
            }),
        };
    };
    const result = await C.compact(
        row.prep(),
        MODEL,
        "key",
        {},
        row.customInstructions ?? undefined,
        undefined,
        "medium",
        streamFn,
        {},
        undefined,
        undefined,
        undefined,
    );
    summaryRows.push({
        id: row.id,
        customInstructions: row.customInstructions,
        messages: row.messages,
        turnPrefixMessages: row.prefix,
        requests,
        summary: result.summary,
    });
}

// The serialized conversation: pi's own `serializeConversation(convertToLlm(messages))`.
const serializeRows = [
    { id: "assistant-with-thinking", messages: CONVERSATION },
    { id: "assistant-thinking-only", messages: [assistant([{ type: "thinking", thinking: "only reasoning" }])] },
    { id: "tool-result", messages: [user("q"), toolResult("a".repeat(2100))] },
].map((row) => ({
    id: row.id,
    messages: row.messages,
    text: U.serializeConversation(M.convertToLlm(row.messages)),
}));

// ---- 3b. the same cases the 0.85.1 oracle recorded, replayed by pi 1.4.0 ----------------
//
// `compaction_reference.json` (tools/compaction_oracle/compaction.mjs) is the recorded oracle of
// pi 0.85.1. The rows below are the same sessions as pi 1.4.0 summarizes them, so the two
// fixtures can be compared row by row.

const OLD_REF = "src/core/session/compaction_reference.json";
const oldRef = JSON.parse(readFileSync(OLD_REF, "utf8"));

const caseRows = [];
for (const testCase of oldRef.cases) {    const prep = C.prepareCompaction(testCase.entries, testCase.settings);
    if (prep === undefined) {
        caseRows.push({ id: testCase.id, requests: [], prepared: false });
        continue;
    }
    const requests = [];
    const streamFn = async (_model, context, options) => {
        const system = context.messages.find((m) => m.role === "system");
        const userMessage = context.messages.find((m) => m.role === "user");
        requests.push({
            systemPrompt: system?.content ?? "",
            userText: userMessage.content.map((b) => b.text ?? "").join(""),
            options: {
                hasMaxTokens: Object.hasOwn(options, "maxTokens"),
                maxTokens: options.maxTokens ?? null,
                reasoning: options.reasoning ?? null,
                cacheRetention: options.cacheRetention ?? null,
                sessionIdIsUuid: /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/.test(options.sessionId ?? ""),
            },
        });
        return {
            result: async () => ({
                content: [{ type: "text", text: "SUMMARY" }],
                stopReason: "stop",
                usage,
            }),
        };
    };
    await C.compact(
        prep,
        MODEL,
        "key",
        {},
        testCase.customInstructions ?? undefined,
        undefined,
        "medium",
        streamFn,
        {},
        undefined,
        undefined,
        undefined,
    );
    caseRows.push({ id: testCase.id, requests, prepared: true });
}

// The same serialization rows the 0.85.1 oracle recorded, as pi 1.4.0 writes them.
const serializeCaseRows = oldRef.serialize.map((row) => ({
    id: row.id,
    messages: row.messages,
    text: U.serializeConversation(M.convertToLlm(row.messages)),
}));

// ---- 4. write the fixture -------------------------------------------------------------

const fixture = {
    schema: "pi140-compaction-oracle-v1",
    package: { name: "@earendil-works/pi-coding-agent", version: "1.4.0" },
    model: MODEL,
    summaryRows,
    serializeRows,
    serializeCaseRows,
    caseRows,
};

mkdirSync(dirname(OUT), { recursive: true });
writeFileSync(OUT, `${JSON.stringify(fixture, null, 2)}\n`);

const sha = (text) => createHash("sha256").update(text).digest("hex");
const provenance = {
    schema: "pi140-compaction-oracle-provenance-v1",
    fixture: OUT.split("/").pop(),
    fixtureSha256: sha(readFileSync(OUT)),
    generator: "tools/pi140_compaction_oracle/compaction_140_oracle.mjs",
    generatorInputs: "the fixture's own `model`, `summaryRows` and `serializeRows`, replayed through pi 1.4.0's `compact()` and `serializeConversation()`",
    harness: {
        extraction: "the import closure of `dist/core/compaction/compaction.js` is read read-only out of git with `git show integ-1.4:.pi-ref/1.4.0/pi-coding-agent/<path>`; the tree is not checked out or merged",
        piAiTree: "integ-1.4 .pi-ref/1.4.0/pi-ai",
        piAiStub: "`contentText`, `getSystemMessageText`, `normalizeContext` and `getCurrentSystemMessage` are pi-ai 1.4.0's own files (extracted from git); `retryAssistantCall` (one attempt) and `uuidv7` (a fixed uuid) are stubs",
        providerReply: "not used: the recording `streamFn` captures the request before it answers one text block, so what is recorded is pi's request, not the stub's",
    },
    node: process.version,
    packages: { "pi-coding-agent": "1.4.0" },
    sourceSha256: Object.fromEntries(
        [...Object.entries(sources), ...Object.entries(aiSources)].map(([path, text]) => [path, sha(text)]),
    ),
    why: "P-36/P-37/P-38 pin the summary request's output limit, the turn-prefix prompt and the dropped thinking blocks against pi 1.4.0's own compaction code, not a hand-written expectation",
};
writeFileSync(`${OUT}.provenance.json`, `${JSON.stringify(provenance, null, 2)}\n`);
process.stdout.write(`wrote ${OUT}\n`);
