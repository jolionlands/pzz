// Bounded scripted transports, never a server or model. Scripts are fixture inputs.
import assert from "node:assert/strict";
import { chunk, sse, clone } from "./runtime.mjs";
export const wireCall = (index = 0, args = '{"path":"a.txt"}', name = "read", id = `call${index + 1}`) => ({ index, id, type: "function", function: { name, arguments: args } });
export const ok = (text = "ok") => ({ chunks: [chunk({ content: text }), chunk({}, "stop")] });
export const calls = (reason = "tool_calls", toolCalls = [wireCall()]) => ({ chunks: [chunk({ tool_calls: toolCalls }), chunk({}, reason)] });
export const httpError = (status = 503, message = "busy", headers = {}) => ({ status, body: JSON.stringify({ error: { message } }), headers, contentType: "application/json" });
export const eof = () => ({ chunks: [chunk({ content: "FAILED_PARTIAL" })], done: false });

// A gated stream never sends DONE: the consumer decides whether it closes or errors.
// Keep one payload definition for the recording and the actual Response bytes.
const responseBody = (spec) => spec.body ?? sse(spec.chunks ?? [], { done: !spec.gate && spec.done !== false });
export function scriptInput(spec) {
    const wireBody = spec.throwFetch || spec.pendingAbort || spec.bodyErrorBefore ? undefined : spec.nullBody ? null : responseBody(spec);
    return { ...spec, wireBody, wireBodyEncoding: wireBody === undefined || wireBody === null ? undefined : "utf8" };
}
export function assertUrl(url) {
    assert.equal(String(url), "https://core06.invalid/v1/chat/completions", "unexpected request destination");
}
export function inventory() {
    const defs = [];
    const add = (group, name, spec, extra = {}) => {
        const n = defs.filter((d) => d.group === group).length + 1;
        defs.push({ id: `${group}-${String(n).padStart(2, "0")}`, group, name, ...spec, ...extra });
    };
    return { defs, add };
}

// Gated streams stop SDK read-ahead until a real Pi event has reached the consumer.
// The driver calls advance() at that event, not after a timer or arbitrary microtask count.
export function transport(spec, signal, abort) {
    const state = { advanced: false, advance: () => {} };
    const fetch = async (_url, options) => {
        if (spec.throwFetch) {
            const error = new TypeError(spec.throwFetch === "timeout" ? "scripted header timeout" : "fetch failed", { cause: new Error("scripted ECONNREFUSED") });
            if (spec.throwFetch === "timeout") error.name = "AbortError";
            throw error;
        }
        if (spec.pendingAbort) {
            return new Promise((_resolve, reject) => {
                options.signal.addEventListener("abort", () => reject(new DOMException("scripted fetch abort", "AbortError")), { once: true });
                abort();
            });
        }
        let body = responseBody(spec);
        if (spec.nullBody) body = null;
        if (spec.gate || spec.bodyErrorBefore) {
            body = new ReadableStream({
                start(controller) {
                    if (spec.bodyErrorBefore) { controller.error(new TypeError("terminated")); return; }
                    controller.enqueue(new TextEncoder().encode(responseBody(spec)));
                    state.advance = () => {
                        assert(!state.advanced, "stream gate advanced twice");
                        state.advanced = true;
                        if (spec.gate === "drop") controller.error(new TypeError("terminated"));
                        else if (spec.gate === "race") { abort(); controller.error(new TypeError("scripted abort/error race")); }
                        else { abort(); controller.close(); }
                    };
                },
            });
        }
        return new Response(body, { status: spec.status ?? 200, headers: { "content-type": spec.contentType ?? "text/event-stream", ...spec.headers } });
    };
    return { fetch, state, input: clone(spec) };
}
export function advanceAt(event, spec, state) {
    if (spec.gate && !state.advanced && event.type === (spec.trigger ?? "text_delta")) state.advance();
}
export function summarizeEvent(event) {
    const out = { type: event.type };
    for (const key of ["message", "messages", "toolResults", "toolCallId", "toolName", "args", "isError", "result", "attempt", "maxAttempts", "delayMs", "errorMessage", "success", "finalError", "willRetry", "reason", "aborted", "error"]) {
        if (event[key] !== undefined) out[key] = clone(event[key]);
    }
    if (event.assistantMessageEvent) out.assistantEvent = event.assistantMessageEvent.type;
    return out;
}
export const parameters = { type: "object", properties: { path: { type: "string" } }, required: ["path"] };
export function tools(executions, onExecute) {
    return ["read", "write"].map((name) => ({
        name, label: name, description: `Oracle ${name}`, parameters: clone(parameters),
        execute: async (id, args, signal) => {
            executions.push({ name, id, args: clone(args), order: executions.length, signalAborted: signal?.aborted ?? false });
            await onExecute?.();
            return { content: [{ type: "text", text: `${name}:${args.path}` }], details: {} };
        },
    }));
}
