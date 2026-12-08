// CORE-06 increment 0 supplements: P-FIN/P-EOF only (22 of the planned P=76).
// All messages/events come from installed pi-ai; the transport is a scripted Response.
import assert from "node:assert/strict";
import { resolve } from "node:path";
import { pathToFileURL } from "node:url";
import { init, finish, importPi, writeFixture, model, user, clone, canonical, sha, chunk, sse } from "./common.mjs";

const tc = (index = 0) => ({ index, id: `call${index + 1}`, type: "function", function: { name: "read", arguments: JSON.stringify({ path: `${index}.txt` }) } });
export function providerDefinitions() {
    const defs = [];
    const add = (group, name, chunks, extra = {}) => {
        const n = defs.filter((c) => c.group === group).length + 1;
        defs.push({ id: `${group}-${String(n).padStart(2, "0")}`, group, name, chunks, ...extra });
    };
    for (const reason of ["stop", "end", "length"]) add("P-FIN", reason, [chunk({ content: "answer" }, null), chunk({}, reason)]);
    add("P-FIN", "tool_calls with one call", [chunk({ tool_calls: [tc()] }), chunk({}, "tool_calls")]);
    add("P-FIN", "function_call mapping", [chunk({ tool_calls: [tc()] }), chunk({}, "function_call")]);
    for (const reason of ["content_filter", "network_error", "eos"]) add("P-FIN", reason, [chunk({ content: "partial" }), chunk({}, reason)]);
    add("P-FIN", "empty finish_reason then EOF", [chunk({ content: "partial" }, "")], { done: false });
    add("P-FIN", "stop then length overwrites terminal reason", [chunk({ content: "answer" }), chunk({}, "stop"), chunk({}, "length")]);
    add("P-FIN", "text delta in finish chunk", [chunk({ content: "same-chunk-answer" }, "stop")]);
    add("P-FIN", "usage-only chunk after finish", [chunk({ content: "answer" }), chunk({}, "stop"), { id: "oracle-response", choices: [], usage: { prompt_tokens: 17, completion_tokens: 3, total_tokens: 20 } }]);

    add("P-EOF", "null finish_reason and DONE", [chunk({ content: "partial" }, null)]);
    add("P-EOF", "absent finish_reason and clean EOF", [chunk({ content: "partial" })], { done: false });
    add("P-EOF", "one tool call then EOF", [chunk({ tool_calls: [tc()] })], { done: false });
    add("P-EOF", "two tool calls then EOF", [chunk({ tool_calls: [tc(0), tc(1)] })], { done: false });
    add("P-EOF", "empty 200 body", [], { done: false });
    add("P-EOF", "DONE only", []);
    add("P-EOF", "non-SSE JSON body", [], { rawBody: '{"choices":[{"message":{"content":"not SSE"},"finish_reason":"stop"}]}', contentType: "application/json" });
    add("P-EOF", "supportsFinishReason false with text", [chunk({ content: "accepted" })], { done: false, compat: { supportsFinishReason: false } });
    add("P-EOF", "supportsFinishReason false with call", [chunk({ tool_calls: [tc()] })], { done: false, compat: { supportsFinishReason: false } });
    add("P-EOF", "supportsFinishReason false with empty body", [], { done: false, compat: { supportsFinishReason: false } });
    assert.equal(defs.length, 22);
    return defs;
}

export async function buildProviders() {
    const { stream } = await importPi("pi-ai", "api/openai-completions.js");
    const { isRetryableAssistantError } = await importPi("pi-ai", "utils/retry.js");
    const { isContextOverflow } = await importPi("pi-ai", "utils/overflow.js");
    const cases = [];
    for (const def of providerDefinitions()) {
        const m = model(def.compat ? { compat: def.compat } : {});
        const context = { systemPrompt: "SYS", messages: [user("go")], tools: [{ name: "read", description: "Oracle read", parameters: { type: "object", properties: { path: { type: "string" } }, required: ["path"] } }] };
        const rawBody = def.rawBody ?? sse(def.chunks, { done: def.done !== false });
        const requests = [], events = [];
        const fetch = async (_url, init) => {
            assert.equal(requests.length, 0, `${def.id}: unexpected retry`);
            requests.push(sha(JSON.stringify(canonical(JSON.parse(init.body)))));
            return new Response(rawBody, { status: 200, headers: { "content-type": def.contentType ?? "text/event-stream" } });
        };
        const response = stream(m, context, { apiKey: "core06-fake-key", fetch, maxRetries: 0 });
        let terminal = null;
        for await (const event of response) {
            events.push(event.type);
            if (event.type === "done" || event.type === "error") terminal = clone(event.type === "done" ? event.message : event.error);
        }
        assert(terminal, `${def.id}: no terminal event`);
        assert.equal(requests.length, 1, `${def.id}: fake fetch was not reached`);
        cases.push({
            id: def.id, group: def.group, name: def.name,
            input: { model: m, context, chunks: def.chunks, body: rawBody, done: def.done !== false, contentType: def.contentType ?? "text/event-stream" },
            output: { message: terminal, eventTypes: events, fetchCalls: requests.length, requestBodySha256: requests, retryable: isRetryableAssistantError(terminal), contextOverflow: isContextOverflow(terminal, m.contextWindow) },
            evidence: ["pi-ai/dist/api/openai-completions.js:168-219,370-409,485-528,1208-1230,1282,1332", "pi-ai/dist/utils/retry.js:20-77,167-174"],
        });
    }
    return cases;
}
if (process.argv[1] && import.meta.url === pathToFileURL(resolve(process.argv[1])).href) {
    init();
    try {
        writeFixture("core06_provider_reference.json", await buildProviders(), { scope: "P-FIN=12 and P-EOF=10 only; P-TOOL/P-ERR/P-HTTP/P-NET/P-ABT/P-RETRY remain increment 0b." });
    } finally { finish(); }
}
