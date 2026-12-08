// Increment 0b: all 76 P cases (including the unchanged 22-case increment-0 prefix),
// eight HTTP boundary cases, and eight real-Agent stream/transform disposition cases.
import assert from "node:assert/strict";
import { providerDefinitions } from "../provider_oracle.mjs";
import { importPi, model, user, clone, chunk, sse, bodyHash, Clock, record, nextInstant } from "./runtime.mjs";
import { inventory, wireCall, ok, calls, httpError, transport, advanceAt, summarizeEvent, tools, parameters, scriptInput, assertUrl } from "./scripts.mjs";

export function definitionsB() {
    const { defs, add } = inventory();
    for (const d of providerDefinitions()) defs.push({ id: d.id, group: d.group, name: d.name, compat: d.compat, scripts: [{ chunks: d.chunks, done: d.done, body: d.rawBody, contentType: d.contentType }] });
    const p = (group, name, spec, extra = {}) => add(group, name, { scripts: [spec], ...extra });
    p("P-TOOL", "stop with a call", calls("stop"));
    p("P-TOOL", "length with truncated arguments", calls("length", [wireCall(0, '{"path": "a.t')]));
    p("P-TOOL", "length with two complete calls", calls("length", [wireCall(), wireCall(1, '{"path":"b.txt"}', "write")]));
    p("P-TOOL", "invalid argument JSON: control character and bad escape", calls("tool_calls", [wireCall(0, '{"path":"a\u0001b"}'), wireCall(1, '{"path":"bad\\q"}', "write")]));
    p("P-TOOL", "empty arguments", calls("tool_calls", [wireCall(0, "")]));
    const noId = wireCall(); delete noId.id;
    p("P-TOOL", "call without id", calls("tool_calls", [noId]));
    p("P-TOOL", "two interleaved argument streams by index", { chunks: [chunk({ tool_calls: [wireCall(0, '{"path":"a'), wireCall(1, '{"path":"b', "write")] }), chunk({ tool_calls: [{ index: 1, function: { arguments: '.txt"}' } }, { index: 0, function: { arguments: '.txt"}' } }] }), chunk({}, "tool_calls")] });
    const idOnly = wireCall(); delete idOnly.index;
    p("P-TOOL", "deltas keyed by id only", { chunks: [chunk({ tool_calls: [{ ...idOnly, function: { name: "read", arguments: '{"path":"' } }] }), chunk({ tool_calls: [{ id: "call1", function: { arguments: 'a.txt"}' } }] }), chunk({}, "tool_calls")] });
    const error = { error: { message: "scripted upstream error" } };
    p("P-ERR", "error first", { chunks: [error] });
    p("P-ERR", "error after text", { chunks: [chunk({ content: "FAILED_PARTIAL" }), error] });
    p("P-ERR", "error after call delta", { chunks: [chunk({ tool_calls: [wireCall()] }), error] });
    p("P-ERR", "error is a string", { chunks: [{ error: "string failure" }] });
    p("P-ERR", "error object without message", { chunks: [{ error: { code: "bad", detail: "no message" } }] });
    p("P-ERR", "message is an object", { chunks: [{ error: { message: { nested: ["failure", 7] } } }] });
    p("P-ERR", "malformed JSON SSE payload", { body: 'data: {"choices":\n\n' });
    p("P-ERR", "error wins over finish in same chunk", { chunks: [{ ...chunk({}, "error"), ...error }] });
    p("P-ERR", "error after a successful finish", { chunks: [chunk({ content: "partial" }, "stop"), error] });
    p("P-ERR", "non-object payload is ignored", { chunks: [5, chunk({ content: "ok" }, "stop")] });
    const statuses = [400, 401, 403, 404, 408, 409, 413, 422, 429, 429, 500, 502, 503, 400, 502];
    const http = [
        httpError(400, "bad"), httpError(401, "unauthorized"), { status: 403, contentType: "application/json", body: '{"message":"forbidden"}' },
        { status: 404, contentType: "text/plain", body: "Not Found" }, httpError(408, "request timeout"), httpError(409, "conflict"), httpError(413, "request_too_large"), httpError(422, "invalid input"),
        { status: 429, contentType: "application/json", body: '{"error":{"message":"quota exceeded","type":"insufficient_quota","code":"insufficient_quota"}}' },
        httpError(429, "rate limit"), { status: 500, contentType: "text/plain", body: "Internal Server Error" }, { status: 502, contentType: "text/html", body: "<html>Bad Gateway</html>" }, { status: 503, body: "" },
        httpError(400, "maximum context length exceeded"), { status: 502, contentType: "application/json", body: JSON.stringify({ error: { message: "upstream failed", metadata: { raw: 'raw says "busy"' } } }) },
    ];
    http.forEach((spec, i) => p("P-HTTP", `${statuses[i]} scripted status body`, spec));
    p("P-NET", "fetch connection failure with cause (not an undici measurement)", { throwFetch: "connection" }, { nodeText: true });
    p("P-NET", "fetch AbortError timeout path (not an undici measurement)", { throwFetch: "timeout" }, { nodeText: true });
    p("P-NET", "body drops after consumed text", { chunks: [chunk({ content: "FAILED_PARTIAL" })], gate: "drop" }, { nodeText: true });
    p("P-NET", "body ends in a JSON line", { body: 'data: {"choices":[' }, { nodeText: true });
    p("P-NET", "clean EOF after finish without DONE", { ...ok(), done: false }, { nodeText: true });
    p("P-NET", "response body is null", { nullBody: true }, { nodeText: true });
    p("P-NET", "body errors before bytes", { bodyErrorBefore: true }, { nodeText: true });
    p("P-ABT", "signal aborted before provider entry", {}, { preaborted: true });
    p("P-ABT", "abort pending fetch", { pendingAbort: true });
    p("P-ABT", "abort after consumed text", { chunks: [chunk({ content: "ABORTED_PARTIAL" })], gate: "abort" });
    p("P-ABT", "abort after consumed call delta", { chunks: [chunk({ tool_calls: [wireCall()] })], gate: "abort", trigger: "toolcall_delta" });
    p("P-ABT", "abort after finish before DONE", { chunks: [chunk({ content: "AFTER_FINISH" }, "stop")], gate: "abort" });
    p("P-ABT", "abort racing stream error", { chunks: [chunk({ content: "ABORTED_PARTIAL" })], gate: "race" });
    add("P-RETRY", "one provider retry: 429 then success", { scripts: [httpError(429, "rate limit"), ok()], maxRetries: 1 });
    add("P-RETRY", "three provider retries: 500 then success", { scripts: [httpError(500), httpError(500), httpError(500), ok()], maxRetries: 3 });
    p("P-RETRY", "server retry delay exceeds limit", httpError(429, "rate limit", { "retry-after-ms": "70000" }), { maxRetries: 1 });
    add("P-RETRY", "retry-after seconds", { scripts: [httpError(429, "rate limit", { "retry-after": "2" }), ok()], maxRetries: 1 });
    add("P-RETRY", "connection error then success", { scripts: [{ throwFetch: "connection" }, ok()], maxRetries: 1 });
    p("P-RETRY", "400 not provider-retried", httpError(400, "bad"), { maxRetries: 1 });
    p("P-RETRY", "x-should-retry false overrides 500", httpError(500, "busy", { "x-should-retry": "false" }), { maxRetries: 1 });
    p("P-RETRY", "abort the actual provider sleep", httpError(429, "rate limit"), { maxRetries: 1, abortSleep: true });
    p("P-HTTP-EDGE", "string error member", { status: 400, contentType: "application/json", body: '{"error":"s"}' });
    p("P-HTTP-EDGE", "empty object error member", { status: 400, contentType: "application/json", body: '{"error":{}}' });
    p("P-HTTP-EDGE", "JSON array without error", { status: 400, contentType: "application/json", body: '[1,2]' });
    p("P-HTTP-EDGE", "JSON number without error", { status: 400, contentType: "application/json", body: '5' });
    p("P-HTTP-EDGE", "truthy object message", { status: 400, contentType: "application/json", body: '{"error":{"message":{"reason":"bad"}}}' });
    p("P-HTTP-EDGE", "4000 UTF16 body boundary cuts an astral pair", httpError(400, `${"x".repeat(3987)}${"😀".repeat(20)}`));
    p("P-HTTP-EDGE", "raw metadata already appears verbatim", { status: 502, contentType: "application/json", body: JSON.stringify({ error: { message: "busy", metadata: { raw: "raw plain" } } }) });
    p("P-HTTP-EDGE", "whitespace text body", { status: 400, contentType: "text/plain", body: " \n " });
    const two = [wireCall(), wireCall(1, '{"path":"b.txt"}', "write")];
    const loops = [
        ["stop with call executes (control)", calls("stop"), true],
        ["truncated length call is repaired but never executed", calls("length", [wireCall(0, '{"path": "a.t')]), true],
        ["length with two complete calls never executes", calls("length", two), true],
        ["length with text and complete call never executes", { chunks: [chunk({ content: "TRUNCATED_TEXT", tool_calls: [wireCall()] }), chunk({}, "length")] }, true],
        ["stopless repaired call never executes", { chunks: [chunk({ tool_calls: [wireCall(0, '{"path": "a.t')] })], done: false }, false],
        ["stopless two complete calls never execute", { chunks: [chunk({ tool_calls: two })], done: false }, false],
        ["supportsFinishReason false permits calls (control)", { chunks: [chunk({ tool_calls: [wireCall()] })], done: false }, true, { supportsFinishReason: false }],
        ["error after finish suppresses previously complete call", { chunks: [chunk({ tool_calls: [wireCall()] }, "tool_calls"), error] }, false],
    ];
    for (const [name, spec, continues, compat] of loops) add("B-LOOP", name, { scripts: [spec, ...(continues ? [ok("follow-on")] : []), ok("next-user")], compat, actions: ["go", "next"] });
    assert.equal(defs.length, 92);
    return defs;
}

async function providerCase(def, modules) {
    const m = model(def.compat ? { compat: def.compat } : {});
    const context = { systemPrompt: "SYS", messages: [user("go")], tools: [{ name: "read", description: "Oracle read", parameters }] };
    const controller = new AbortController();
    if (def.preaborted) controller.abort();
    const events = [], requests = [], gates = [], diagnostics = [], violations = [];
    let current;
    const fetch = async (url, options) => {
        if (requests.length >= def.scripts.length) { violations.push("unplanned fetch"); throw new Error(`${def.id}: unplanned fetch`); }
        try { assertUrl(url); } catch (error) { violations.push(error.message); throw error; }
        const spec = def.scripts[requests.length];
        requests.push(bodyHash(JSON.parse(options.body)));
        current = transport(spec, controller.signal, () => controller.abort());
        gates.push(current);
        return current.fetch(url, options);
    };
    const clock = new Clock((entry) => { if (def.abortSleep && entry.source === "provider") controller.abort(); });
    const log = console.error;
    console.error = (...args) => diagnostics.push(clone(args));
    try {
        let message;
        const run = async () => {
            nextInstant();
            const stream = modules.stream(m, context, { apiKey: "core06-fake-key", fetch, signal: controller.signal, maxRetries: def.maxRetries ?? 0 });
            for await (const event of stream) {
                events.push(event.type);
                if (event.type === "done" || event.type === "error") message = clone(event.message ?? event.error);
                if (current) advanceAt(event, def.scripts[requests.length - 1], current.state);
            }
        };
        await clock.run(run(), def.id);
        assert(message, `${def.id}: missing terminal event`);
        assert.equal(events.filter((type) => type === "done" || type === "error").length, 1);
        assert.deepEqual(violations, [], `${def.id}: swallowed harness error`);
        assert.equal(requests.length, def.preaborted ? 0 : def.scripts.length, `${def.id}: unused fetch script`);
        for (const gate of gates.filter((g) => g.input.gate)) assert(gate.state.advanced, `${def.id}: unreached stream gate`);
        return { id: def.id, group: def.group, name: def.name, nodeText: !!def.nodeText, input: record({ model: m, context, scripts: def.scripts.map(scriptInput), maxRetries: def.maxRetries ?? 0, preaborted: !!def.preaborted, abortSleep: !!def.abortSleep }), output: { message, eventTypes: events, fetchCalls: requests.length, requestBodySha256: requests, delays: clock.delays, diagnostics, retryable: modules.isRetryableAssistantError(message), contextOverflow: modules.isContextOverflow(message, m.contextWindow) } };
    } finally { clock.close(); console.error = log; }
}
async function loopCase(def, modules) {
    const m = model(def.compat ? { compat: def.compat } : {});
    const requests = [], events = [], executions = [], states = [], violations = [];
    let index = 0;
    const agent = new modules.Agent({ initialState: { model: m, systemPrompt: "SYS", tools: tools(executions) }, streamFn: (selected, context, options) => {
        if (index >= def.scripts.length) { violations.push("unplanned stream call"); throw new Error(`${def.id}: unplanned stream call`); }
        nextInstant();
        const spec = def.scripts[index++];
        return modules.streamSimple(selected, context, { ...options, apiKey: "core06-fake-key", maxRetries: 0, fetch: async (url, init) => {
            try { assertUrl(url); } catch (error) { violations.push(error.message); throw error; }
            const body = JSON.parse(init.body);
            requests.push({ body: record(body), sha256: bodyHash(body) });
            return new Response(sse(spec.chunks, { done: spec.done !== false }), { headers: { "content-type": "text/event-stream" } });
        } });
    } });
    agent.subscribe((event) => events.push(summarizeEvent(event)));
    const clock = new Clock();
    try {
        for (const action of def.actions) { await clock.run(agent.prompt(action), def.id); states.push(clone(agent.state.messages)); }
        assert.deepEqual(violations, [], `${def.id}: swallowed harness error`);
        assert.equal(index, def.scripts.length, `${def.id}: unused stream script`);
        assert.equal(requests.length, def.scripts.length);
        return { id: def.id, group: def.group, name: def.name, input: record({ model: m, scripts: def.scripts.map(scriptInput), actions: def.actions }), requests, events, toolExecutions: executions, stateAfterActions: states };
    } finally { clock.close(); }
}
export async function buildB() {
    const modules = { ...await importPi("pi-ai", "api/openai-completions.js"), ...await importPi("pi-ai", "utils/retry.js"), ...await importPi("pi-ai", "utils/overflow.js"), ...await importPi("pi-agent-core", "agent.js") };
    const cases = [];
    for (const def of definitionsB()) cases.push(await (def.group === "B-LOOP" ? loopCase : providerCase)(def, modules));
    return cases;
}
