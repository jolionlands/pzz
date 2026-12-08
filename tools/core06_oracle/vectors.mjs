// CORE-06 increment 0: installed-Pi classifiers; explicit source-derived delay arithmetic.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { pathToFileURL } from "node:url";
import { init, finish, importPi, packageDir, writeFixture, assistant, usage } from "./common.mjs";

// These are inputs, NOT expected booleans. Each pattern has a matching and near-miss
// sample; the installed classifier supplies every recorded classification.
export const retrySamples = [
    ["overloaded", "overloaded", "overloadd"],
    ["rate.?limit", "rate limit", "rate--limit"],
    ["too many requests", "too many requests", "too many request"],
    ["429", "429", "428"],
    ["500", "500", "501"],
    ["502", "502", "501"],
    ["503", "503", "501"],
    ["504", "504", "505"],
    ["524", "524", "525"],
    ["service.?unavailable", "service unavailable", "service--unavailable"],
    ["server.?error", "server error", "server--error"],
    ["internal.?error", "internal error", "internal--error"],
    ["provider.?returned.?error", "provider returned error", "provider--returned--error"],
    ["exceeded request buffer limit while retrying upstream", "exceeded request buffer limit while retrying upstream", "exceeded request buffer limit while retuning upstream"],
    ["network.?error", "network error", "network--error"],
    ["connection.?error", "connection error", "connection--error"],
    ["connection.?refused", "connection refused", "connection--refused"],
    ["connection.?lost", "connection lost", "connection--lost"],
    ["other side closed", "other side closed", "other side close"],
    ["fetch failed", "fetch failed", "fetch faile"],
    ["getaddrinfo", "getaddrinfo", "getaddrinf"],
    ["ENOTFOUND", "ENOTFOUND", "ENOTFOUN"],
    ["EAI_AGAIN", "EAI_AGAIN", "EAI_AGAI"],
    ["upstream.?connect", "upstream connect", "upstream--connect"],
    ["reset before headers", "reset before headers", "reset before header"],
    ["socket hang up", "socket hang up", "socket hang u"],
    ["socket connection was closed", "socket connection was closed", "socket connection was close"],
    ["timed? out", "timed out", "timed--out"],
    ["timeout", "timeout", "time-out"],
    ["terminated", "terminated", "terminatd"],
    ["websocket.?closed", "websocket closed", "websocket--closed"],
    ["websocket.?error", "websocket error", "websocket--error"],
    ["ended without", "ended without", "ended withou"],
    ["stream ended before message_stop", "stream ended before message_stop", "stream ended before message_sto"],
    ["stream ended before a terminal response event", "stream ended before a terminal response event", "stream ended before a final response event"],
    ["http2 request did not get a response", "http2 request did not get a response", "http2 request did not get a respons"],
    ["retry delay", "retry delay", "retry dela"],
    ["you can retry your request", "you can retry your request", "you can retry your reques"],
    ["try your request again", "try your request again", "try your request agai"],
    ["please retry your request", "please retry your request", "please retry your reques"],
    ["ResourceExhausted", "ResourceExhausted", "ResourceExhauted"],
];
export const retryExclusions = ["GoUsageLimitError", "FreeUsageLimitError", "Monthly usage limit reached", "available balance", "insufficient_quota", "out of budget", "quota exceeded", "billing"];

// Read only literal string entries, not quoted examples inside comments. The source
// hash is in the sidecar; the exact inventory/order must also match our sample table.
export function literalPatterns(source, name) {
    const start = source.indexOf(`const ${name} = buildProviderErrorPattern([`);
    assert(start >= 0, `missing ${name}`);
    const end = source.indexOf("]);", start);
    assert(end >= 0, `unterminated ${name}`);
    return [...source.slice(start, end).matchAll(/^\s*("(?:[^"\\]|\\.)*"),\s*$/gm)].map((match) => JSON.parse(match[1]));
}
export function retryDefinitions() {
    const defs = [];
    const add = (name, message, extra = {}) => defs.push({ id: `F-RETRY-${String(defs.length + 1).padStart(3, "0")}`, group: "F-RETRY", name, input: { message }, ...extra });
    for (const [pattern, match, miss] of retrySamples) {
        add(`${pattern}: match`, assistant([], { stopReason: "error", errorMessage: match }), { variant: "match", pattern: { source: pattern, flags: "i" } });
        add(`${pattern}: near-miss`, assistant([], { stopReason: "error", errorMessage: miss }), { variant: "near-miss", pattern: { source: pattern, flags: "i" } });
    }
    for (const pattern of retryExclusions) add(`${pattern}: exclusion wins over 503`, assistant([], { stopReason: "error", errorMessage: `503 overloaded: ${pattern}` }), { variant: "exclusion", pattern: { source: pattern, flags: "i" } });
    const edge = (name, errorMessage, stopReason = "error") => add(name, assistant([], { stopReason, errorMessage }), { variant: "edge" });
    edge("aborted stopReason never retries even with transient text", "503 network error", "aborted");
    edge("empty errorMessage", "");
    edge("ASCII mixed case", "nEtWoRk ErRoR");
    edge("dot cannot cross newline", "network\nerror");
    edge("optional dot cannot consume two UTF-16 units of one astral character", "network😀error");
    edge("legacy /i does not fold Kelvin sign or long s to ASCII", "networK error; ſerver error");
    edge("100000-byte text with retry word at end", "x".repeat(100000 - "timeout".length) + "timeout");
    edge("500 in JSON body is enough even when status is 400", '400: {"message":"code 500 inside JSON, not actual status"}');
    edge("content_filter", "Provider finish_reason: content_filter");
    edge("missing finish reason", "Stream ended without finish_reason");
    assert.equal(defs.length, 100);
    return defs;
}

export const overflowSamples = [
    ["prompt is too long: 213462 tokens > 200000 maximum", "prompt is too short"],
    ['413: {"error":{"type":"request_too_large"}}', "request_too_small"],
    ["input is too long for requested model", "input is too short for requested model"],
    ["Your input exceeds the context window of this model", "Your input fits the context window of this model"],
    ["Requested token count exceeds the model's maximum context length of 131,072 tokens", "Requested token count exceeds the model's minimum context length of 131,072 tokens"],
    ["The input token count (1196265) exceeds the maximum number of tokens allowed (1048575)", "The input token count (1196265) exceeds a maximum number of tokens allowed (1048575)"],
    ["This model's maximum prompt length is 131072 but the request contains 537812 tokens", "This model's maximum prompt length is unlimited"],
    ["Please reduce the length of the messages or completion", "Please reduce the width of the messages or completion"],
    ["This endpoint's maximum context length is 32768 tokens", "This endpoint's maximum context length is unknown tokens"],
    ["Input length 40000 exceeds the maximum allowed input length of 32,768 tokens.", "Input length 40000 exceeds the minimum allowed input length of 32,768 tokens."],
    ["The input (40000 tokens) is longer than the model's context length (32768 tokens).", "The input (40000 tokens) is shorter than the model's context length (32768 tokens)."],
    ["prompt token count of 40000 exceeds the limit of 32768", "prompt token count of 40000 equals the limit of 32768"],
    ["the request exceeds the available context size, try increasing it", "the request exceeds an available context size, try increasing it"],
    ["tokens to keep from the initial prompt is greater than the context length", "tokens to keep from the initial prompt is less than the context length"],
    ["invalid params, context window exceeds limit", "invalid params, context window exceeds ceiling"],
    ["Your request exceeded model token limit: 32768 (requested: 40000)", "Your request exceeded model token budget: 32768 (requested: 40000)"],
    ["Prompt contains 40000 tokens; too large for model with 32768 maximum context length", "Prompt contains 40000 tokens; too large for model with unlimited maximum context length"],
    ["Prompt has 40,000 tokens, but the configured context size is 32,768 tokens", "Prompt has 40,000 tokens, and the configured context size is 32,768 tokens"],
    ["model_context_window_exceeded", "model-context-window-exceeded"],
    ["prompt too long; exceeded max context length by 20 tokens", "prompt too long; approached max context length by 20 tokens"],
    ["Range of input length should be [1, 32768]", "Range of input length must be [1, 32768]"],
    ["context_length_exceeded", "context-length-exceeded"],
    ["too many tokens", "too few tokens"],
    ["token limit exceeded", "token limit reached"],
    ["400 status code (no body)", "401 status code (no body)"],
];
export function overflowDefinitions(patterns) {
    assert.equal(patterns.length, 25);
    assert.equal(overflowSamples.length, patterns.length);
    const defs = [];
    const add = (name, message, extra = {}, metadata = {}) => defs.push({ id: `F-OVERFLOW-${String(defs.length + 1).padStart(3, "0")}`, group: "F-OVERFLOW", name, input: { message, ...extra }, ...metadata });
    for (const [i, [match, miss]] of overflowSamples.entries()) {
        const pattern = { source: patterns[i].source, flags: patterns[i].flags };
        assert(patterns[i].test(match), `overflow sample ${i} no longer covers ${pattern.source}`);
        assert(!patterns[i].test(miss), `overflow near-miss ${i} unexpectedly matches ${pattern.source}`);
        add(`${pattern.source}: match`, assistant([], { stopReason: "error", errorMessage: match }), {}, { variant: "match", pattern });
        add(`${pattern.source}: near-miss`, assistant([], { stopReason: "error", errorMessage: miss }), {}, { variant: "near-miss", pattern });
    }
    for (const errorMessage of ["Throttling error: Too many tokens, please wait before trying again.", "Rate limit: too many tokens", "Too many requests: too many tokens"]) {
        add(errorMessage, assistant([], { stopReason: "error", errorMessage }), {}, { variant: "exclusion" });
    }
    const boundary = (variant, name, stopReason, input, output, cacheRead, contextWindow, desiredMaxOutput) => {
        const u = { ...usage(input), output, cacheRead, totalTokens: input + output + cacheRead };
        add(name, assistant([], { stopReason, usage: u }), { contextWindow, desiredMaxOutput }, { variant });
    };
    for (const [name, input, cacheRead, contextWindow] of [
        ["silent below window", 99, 0, 100], ["silent equals window", 100, 0, 100],
        ["silent exceeds window", 101, 0, 100], ["silent includes cacheRead", 70, 31, 100],
        ["silent contextWindow zero disables check", 101, 0, 0], ["silent absent contextWindow disables check", 101, 0, undefined],
    ]) boundary("silent-boundary", name, "stop", input, 0, cacheRead, contextWindow);
    for (const [name, input, output, cacheRead, contextWindow] of [
        ["length below 99 percent", 989, 0, 0, 1000], ["length at 99 percent", 990, 0, 0, 1000],
        ["length at full window", 1000, 0, 0, 1000], ["length includes cacheRead", 900, 0, 90, 1000],
        ["length positive output disables overflow", 990, 1, 0, 1000], ["length contextWindow zero disables check", 1000, 0, 0, 0],
    ]) boundary("length-boundary", name, "length", input, output, cacheRead, contextWindow);
    for (const [name, stopReason, output, desiredMaxOutput] of [
        ["recoverable just below output limit", "length", 4095, 4096], ["not recoverable at output limit", "length", 4096, 4096],
        ["not recoverable above output limit", "length", 4097, 4096], ["desired output zero disables recovery", "length", 0, 0],
        ["absent desired output disables recovery", "length", 0, undefined], ["non-length stop cannot recover", "stop", 0, 4096],
    ]) boundary("recoverable-length", name, stopReason, 0, output, 0, undefined, desiredMaxOutput);
    assert.equal(defs.length, 71);
    return defs;
}

export function delayDefinitions() {
    const defs = [];
    const add = (name, input, output, evidence) => defs.push({ id: `F-DELAY-${String(defs.length + 1).padStart(3, "0")}`, group: "F-DELAY", name, input, output, derivation: "source arithmetic only; not an observed retry/sleep", evidence });
    for (const baseDelayMs of [1, 500, 2000, 3000]) {
        for (let attempt = 1; attempt <= 4; attempt++) add("agent exponential delay (no jitter or cap)", { baseDelayMs, attempt, formula: "baseDelayMs * 2 ** (attempt - 1)" }, { delayMs: baseDelayMs * 2 ** (attempt - 1) }, ["pi-coding-agent/dist/core/agent-session.js:2286-2305"]);
    }
    for (let retryIndex = 0; retryIndex <= 6; retryIndex++) add("provider backoff ceiling and jitter bounds (no random draw)", { retryIndex, formula: "Math.min(0.5 * 2 ** retryIndex, 8) * 1000" }, { ceilingMs: Math.min(0.5 * 2 ** retryIndex, 8) * 1000, jitterFactor: { lowerExclusive: 0.75, upperInclusive: 1 } }, ["pi-ai/dist/utils/provider-retry.js:29-43"]);
    assert.equal(defs.length, 23);
    return defs;
}

export async function buildVectors() {
    const { isRetryableAssistantError } = await importPi("pi-ai", "utils/retry.js");
    const { isContextOverflow, isRecoverableLength, getOverflowPatterns } = await importPi("pi-ai", "utils/overflow.js");
    const source = readFileSync(join(packageDir("pi-ai"), "dist/utils/retry.js"), "utf8");
    assert.deepEqual(literalPatterns(source, "RETRYABLE_PROVIDER_ERROR_PATTERN"), retrySamples.map(([pattern]) => pattern));
    assert.deepEqual(literalPatterns(source, "NON_RETRYABLE_PROVIDER_LIMIT_ERROR_PATTERN"), retryExclusions);
    for (const [pattern, match, miss] of retrySamples) {
        assert(new RegExp(pattern, "i").test(match), `sample no longer covers ${pattern}`);
        assert(!new RegExp(pattern, "i").test(miss), `near-miss unexpectedly matches ${pattern}`);
    }
    const retry = retryDefinitions().map((def) => ({ ...def, output: { isRetryableAssistantError: isRetryableAssistantError(def.input.message) }, evidence: ["pi-ai/dist/utils/retry.js:4-77,167-174"] }));
    const overflow = overflowDefinitions(getOverflowPatterns()).map((def) => ({ ...def, output: { isContextOverflow: isContextOverflow(def.input.message, def.input.contextWindow), isRecoverableLength: isRecoverableLength(def.input.message, def.input.desiredMaxOutput) }, evidence: ["pi-ai/dist/utils/overflow.js:35-75,130-170"] }));
    return [...retry, ...overflow, ...delayDefinitions()];
}
if (process.argv[1] && import.meta.url === pathToFileURL(resolve(process.argv[1])).href) {
    init();
    try {
        writeFixture("core06_vectors_reference.json", await buildVectors(), { scope: "F-RETRY=100 and F-OVERFLOW=71 invoke installed Pi; F-DELAY=23 is source-derived arithmetic only, not an AgentSession/provider retry observation. F-JSON deferred to increment 2b." });
    } finally { finish(); }
}
