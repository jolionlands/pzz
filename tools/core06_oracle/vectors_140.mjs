// CORE-06 retarget: the Pi 1.4.0 retry classifiers and the agent backoff.
//
// The pattern tables and every recorded classification come from the installed
// Pi 1.4.0 `pi-ai/dist/utils/retry.js`; nothing here is hand-written parity.
// Usage:
//   node tools/core06_oracle/vectors_140.mjs [<pi-ai package dir>] [--check]
// The package dir defaults to the owner's Pi 1.4.0 install. `--check` fails on
// any drift between the installed Pi and the recorded fixture.
import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { pathToFileURL } from "node:url";

const workspace = resolve(dirname(new URL(import.meta.url).pathname), "../..");
const piAi = resolve(workspace, process.argv[2] ?? ".parity-notes/oracle140/node_modules/@earendil-works/pi-ai");
const outDir = resolve(workspace, "src/core/providers");
const fixtureName = "core06_retry_140_reference.json";

const sha = (bytes) => createHash("sha256").update(bytes).digest("hex");
const canonical = (value) => {
    if (Array.isArray(value)) return value.map(canonical);
    if (value && typeof value === "object") {
        return Object.fromEntries(Object.keys(value).sort().filter((key) => value[key] !== undefined).map((key) => [key, canonical(value[key])]));
    }
    return value;
};
const jsonBytes = (value) => `${JSON.stringify(canonical(value), null, 2)}\n`;

const metadata = JSON.parse(readFileSync(join(piAi, "package.json"), "utf8"));
assert.equal(metadata.version, "1.4.0", `pi-ai version: ${metadata.version}`);
const retrySource = readFileSync(join(piAi, "dist/utils/retry.js"), "utf8");

// The literal entries of the two tables, in source order.
function literalPatterns(source, name) {
    const start = source.indexOf(`const ${name} = buildProviderErrorPattern([`);
    assert(start >= 0, `missing ${name}`);
    const end = source.indexOf("]);", start);
    assert(end >= 0, `unterminated ${name}`);
    return [...source.slice(start, end).matchAll(/^\s*("(?:[^"\\]|\\.)*"),\s*$/gm)].map((match) => JSON.parse(match[1]));
}

const retryablePatterns = literalPatterns(retrySource, "RETRYABLE_PROVIDER_ERROR_PATTERN");
const nonRetryablePatterns = literalPatterns(retrySource, "NON_RETRYABLE_PROVIDER_LIMIT_ERROR_PATTERN");
assert.equal(retryablePatterns.length, 50, `retryable pattern count: ${retryablePatterns.length}`);
assert.equal(nonRetryablePatterns.length, 10, `non-retryable pattern count: ${nonRetryablePatterns.length}`);

// A matching and a near-miss sample per retryable pattern. The near miss must
// not match the pattern it belongs to.
const retrySamples = [
    ["overloaded", "overloaded", "overloadd"],
    ["server_busy", "server_busy", "server_bus"],
    ["servers are currently busy", "servers are currently busy", "servers are currently bus"],
    ["currently experiencing high demand", "currently experiencing high demand", "currently experiencing high deman"],
    ["model is at capacity", "model is at capacity", "model is at capacit"],
    ["rate.?limit", "rate limit", "rate--limit"],
    ["too many requests", "too many requests", "too many request"],
    ["(?<![a-z0-9])(?:429|500|502|503|504|520|524)(?![a-z0-9])", "429", "4291"],
    ["service.?(?:is.?)?(?:temporarily.?)?unavailable", "service unavailable", "service--unavailable"],
    ["server.?error", "server error", "server--error"],
    ["internal.?error", "internal error", "internal--error"],
    ["provider.?returned.?(?:an.?)?error", "provider returned error", "provider--returned--error"],
    ["exceeded request buffer limit while retrying upstream", "exceeded request buffer limit while retrying upstream", "exceeded request buffer limit while retuning upstream"],
    ["unable to forward upstream", "unable to forward upstream", "unable to forward upstrea"],
    ["upstream.?request.?failed", "upstream request failed", "upstream--request--failed"],
    ["upstream_stream_read_error", "upstream_stream_read_error", "upstream_stream_read_errr"],
    ["stream was interrupted", "stream was interrupted", "stream was interrupte"],
    ["http/?2 stream failed", "http/2 stream failed", "http//2 stream failed"],
    ["network.?error", "network error", "network--error"],
    ["connection.?error", "connection error", "connection--error"],
    ["connection.?refused", "connection refused", "connection--refused"],
    ["connection.?lost", "connection lost", "connection--lost"],
    ["other side closed", "other side closed", "other side close"],
    ["fetch failed", "fetch failed", "fetch faile"],
    ["request to \\S+ failed, reason:", "request to https://host failed, reason:", "request to  failed, reason:"],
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
    ["stream disconnected before completion", "stream disconnected before completion", "stream disconnected before completio"],
    ["pending stream has been canceled", "pending stream has been canceled", "pending stream has been cancle"],
    ["retry delay", "retry delay", "retry dela"],
    ["you can retry your request", "you can retry your request", "you can retry your reques"],
    ["try your request again", "try your request again", "try your request agai"],
    ["please retry your request", "please retry your request", "please retry your reques"],
    ["ResourceExhausted", "ResourceExhausted", "ResourceExhauted"],
    ["subscription_sharing_usage_unavailable", "subscription_sharing_usage_unavailable", "subscription_sharing_usage_unavailabl"],
    ["subscription_sharing_user_unavailable", "subscription_sharing_user_unavailable", "subscription_sharing_user_unavailabl"],
];
assert.equal(retrySamples.length, retryablePatterns.length);
for (const [i, [pattern, match, miss]] of retrySamples.entries()) {
    assert.equal(pattern, retryablePatterns[i], `retryable pattern ${i} drifted`);
    assert(new RegExp(pattern, "i").test(match), `sample no longer covers ${pattern}`);
    assert(!new RegExp(pattern, "i").test(miss), `near-miss unexpectedly matches ${pattern}`);
}

// The samples of the patterns Pi 1.4.0 added or rewrote.
const newRetryableSamples = [
    ["The service is temporarily unavailable", true],
    ["service is temporarily unavailable", true],
    ["service is unavailable", true],
    ["520", true],
    ["5200", false],
    ["x520", false],
    ["520x", false],
    ["(520)", true],
    ["id 11057 exceeded 500 bytes", true],
    ["byte count 1500", false],
    ["request id 11057", false],
    ["code 500 inside JSON, not actual status", true],
    ["provider returned an error", true],
    ["provider returned error", true],
    ["request to https://host failed, reason:", true],
    ["request to failed, reason:", false],
    ["subscription_sharing_usage_unavailable", true],
    ["subscription_sharing_user_unavailable", true],
];
const nonRetryableSamples = [
    ["subscription_sharing_usage_limit_exceeded", false],
    ["subscription_sharing_workplace_individual_usage_limit_exceeded", false],
    ["subscription_sharing_usage_unavailable", true],
    ["429 overloaded: quota exceeded", false],
    ["429 overloaded", true],
    ["insufficient_quota", false],
    ["billing", false],
];

const { isRetryableAssistantError, retryDelayMs } = await import(pathToFileURL(join(piAi, "dist/utils/retry.js")).href);

const assistant = (errorMessage) => ({
    role: "assistant",
    content: [],
    api: "openai-completions",
    provider: "oracle",
    model: "oracle-model",
    usage: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0, cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 } },
    stopReason: "error",
    errorMessage,
    timestamp: 0,
});

const cases = [];
const add = (name, errorMessage, extra = {}) => {
    cases.push({
        id: `F-RETRY-140-${String(cases.length + 1).padStart(3, "0")}`,
        group: "F-RETRY-140",
        name,
        input: { message: assistant(errorMessage) },
        output: { isRetryableAssistantError: isRetryableAssistantError(assistant(errorMessage)) },
        ...extra,
    });
};

for (const [pattern, match, miss] of retrySamples) {
    add(`${pattern}: match`, match, { variant: "match", pattern: { source: pattern, flags: "i" } });
    add(`${pattern}: near-miss`, miss, { variant: "near-miss", pattern: { source: pattern, flags: "i" } });
}
for (const pattern of nonRetryablePatterns) {
    add(`${pattern}: exclusion wins over 503`, `503 overloaded: ${pattern}`, { variant: "exclusion", pattern: { source: pattern, flags: "i" } });
}
for (const [errorMessage, expected] of [...newRetryableSamples, ...nonRetryableSamples]) {
    add(`edge: ${errorMessage}`, errorMessage, { variant: "edge", expected });
    const got = isRetryableAssistantError(assistant(errorMessage));
    assert.equal(got, expected, `edge classification drifted: ${errorMessage}`);
}
// The order of the classification: the limit table is read before the retryable one.
add("order: a limit inside a transient message is not retryable", "503 overloaded: quota exceeded", { variant: "order" });

// The agent backoff of `retryDelayMs(policy, attempt)`.
const delayCases = [];
const addDelay = (name, baseDelayMs, attempt, maxAgentDelayMs) => {
    const policy = { baseDelayMs };
    if (maxAgentDelayMs !== undefined) policy.maxAgentDelayMs = maxAgentDelayMs;
    delayCases.push({
        id: `F-DELAY-140-${String(delayCases.length + 1).padStart(3, "0")}`,
        group: "F-DELAY-140",
        name,
        input: { baseDelayMs, attempt, maxAgentDelayMs: maxAgentDelayMs ?? null },
        output: { delayMs: retryDelayMs(policy, attempt) },
    });
};
for (const base of [1, 500, 2000, 3000]) {
    for (let attempt = 1; attempt <= 6; attempt += 1) addDelay("agent backoff with the default ceiling", base, attempt);
}
addDelay("agent backoff above the default ceiling", 2000, 6);
addDelay("agent backoff with a configured ceiling", 2000, 10, 5000);
addDelay("agent backoff with a zero ceiling", 2000, 1, 0);
addDelay("agent backoff with a negative ceiling", 2000, 1, -1);
addDelay("agent backoff with a fractional base", 2.5, 0);
addDelay("agent backoff with a fractional base", 1.5, 2);
addDelay("agent backoff with a negative base", -2, 3);
addDelay("agent backoff with a zero base", 0, 64);
addDelay("agent backoff with an infinite delay", 2, 1024);
addDelay("agent backoff with a zero base and an infinite exponent", 0, 1025);

const fixture = {
    schema: "core06-oracle-fixture-v1",
    caseCount: cases.length + delayCases.length,
    counts: { "F-RETRY-140": cases.length, "F-DELAY-140": delayCases.length },
    package: "1.4.0",
    sourceSha256: { "pi-ai/dist/utils/retry.js": sha(retrySource) },
    retryablePatterns,
    nonRetryablePatterns,
    cases: [...cases, ...delayCases],
};
const bytes = jsonBytes(fixture);
const sidecar = jsonBytes({
    schema: "core06-oracle-provenance-v1",
    fixture: fixtureName,
    caseCount: fixture.caseCount,
    counts: fixture.counts,
    fixtureSha256: sha(bytes),
    packages: { "pi-ai": metadata.version },
    sourceSha256: fixture.sourceSha256,
    normalization: "JSON object keys sorted; arrays and all text verbatim",
});
if (process.argv.includes("--check")) {
    assert.equal(readFileSync(join(outDir, fixtureName), "utf8"), bytes, `${fixtureName}: fixture drift`);
    assert.equal(readFileSync(join(outDir, `${fixtureName}.provenance.json`), "utf8"), sidecar, `${fixtureName}: provenance drift`);
    console.log(`core06 retry 1.4.0: fixture matches (${fixture.caseCount} vectors)`);
} else {
    mkdirSync(outDir, { recursive: true });
    writeFileSync(join(outDir, fixtureName), bytes);
    writeFileSync(join(outDir, `${fixtureName}.provenance.json`), sidecar);
    console.log(JSON.stringify({ fixture: fixtureName, cases: fixture.caseCount, counts: fixture.counts, sha256: sha(bytes) }));
}
