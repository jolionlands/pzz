// Audits pinned observations. run.mjs --check separately regenerates from installed Pi.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { test } from "node:test";
import { workspace, record, sha, bodyHash, packageDir } from "./runtime.mjs";
import { definitionsB, definitionsC } from "./suite.mjs";

const load = (name) => JSON.parse(readFileSync(join(workspace, "src/core/providers", name)));
const b = load("core06b_provider_reference.json"), c = load("core06c_session_reference.json");
const get = (fixture, id) => { const found = fixture.cases.find((c) => c.id === id); assert(found, id); return found; };
const B = (id) => get(b, id);
const C = (id) => get(c, id).output;
const retry = (o, type = "auto_retry_start") => o.events.filter((e) => e.type === type);
const saved = (o) => o.sessionEntries.filter((e) => e.type === "message").map((e) => e.message);
const ends = (o) => o.events.filter((e) => e.type === "agent_end").map((e) => e.willRetry);
const sleeps = (o) => o.delays.map((d) => d.ms);
const wire = (o, n = o.requests.length - 1) => o.requests[n].body.messages;

test("0b/0c fixture bytes, IDs, source hashes and provenance are pinned", () => {
    for (const [file, fixture, count, digest] of [
        ["core06b_provider_reference.json", b, 92, "c67f649ecc6ae3808fe010466af70333b1f8511236a68fed819c1eb18aa77d6c"],
        ["core06c_session_reference.json", c, 33, "359faa2ae8f4091857444f745c1002b403ecf657198609bb647684a102766258"],
    ]) {
        const bytes = readFileSync(join(workspace, "src/core/providers", file));
        const p = load(`${file}.provenance.json`);
        assert.equal(sha(bytes), digest);
        assert.equal(p.fixtureSha256, digest);
        assert.equal(fixture.schema, "core06bc-oracle-fixture-v1");
        assert.equal(fixture.caseCount, count);
        assert.equal(p.caseCount, count);
        assert.equal(fixture.cases.length, count);
        assert.equal(new Set(fixture.cases.map((x) => x.id)).size, count);
        assert.deepEqual(p.counts, fixture.counts);
        const counts = {};
        for (const row of fixture.cases) counts[row.group] = (counts[row.group] ?? 0) + 1;
        assert.deepEqual(fixture.counts, counts);
        assert.equal(p.node, "v25.9.0"); assert.equal(p.icu, "78.2"); assert.equal(p.v8, "14.1.146.11-node.25"); assert.equal(p.openai, "6.40.0");
        assert.deepEqual(p.packages, { "pi-ai": "0.85.1", "pi-agent-core": "0.85.1", "pi-coding-agent": "0.85.1" });
        assert.equal(Object.keys(p.sourceSha256).length, 27);
        for (const [source, hash] of Object.entries(p.sourceSha256)) {
            assert(!source.includes("/bundle/") && !source.includes(".."));
            const path = source.startsWith("openai/") ? join(packageDir("pi-coding-agent"), "node_modules", source) : join(workspace, ".parity-notes/pi", source);
            assert.equal(sha(readFileSync(path)), hash, source);
        }
        assert(!bytes.includes(workspace));
        assert(!bytes.includes(".scratch-"));
    }
    assert.deepEqual(b.cases.map((x) => x.id), definitionsB().map((x) => x.id));
    assert.deepEqual(c.cases.map((x) => x.id), definitionsC().map((x) => x.id));
});
test("paths are normalized before request hashing, while argument strings and whitespace remain exact", () => {
    const body = { z: `${workspace}/file`, a: ' {"z":1,"a":"\\n"} ', text: " a\r\nb " };
    assert.deepEqual(record(body), { a: body.a, text: body.text, z: "<worktree>/file" });
    assert.equal(bodyHash(body), sha(JSON.stringify({ a: body.a, text: body.text, z: "<worktree>/file" })));
    assert.equal(body.z, `${workspace}/file`, "normalization must not mutate the live request");
    for (const row of [...b.cases, ...c.cases]) for (const script of row.input.scripts) {
        if (script.body !== undefined) assert.equal(script.wireBody, script.body, row.id);
        else if (script.chunks) {
            const payloads = script.wireBody.split("\n").filter((line) => line.startsWith("data: ")).map((line) => line.slice(6));
            if (!script.gate && script.done !== false) assert.equal(payloads.pop(), "[DONE]");
            assert.deepEqual(payloads.map((payload) => JSON.parse(payload)), script.chunks, row.id);
        }
    }
    for (const row of [...b.cases.filter((r) => r.requests), ...c.cases.map((r) => r.output)]) {
        for (const req of row.requests) assert.equal(req.sha256, bodyHash(req.body));
    }
});
test("increment-0 P prefix remains byte-equivalent in messages, event order and request hashes", () => {
    const old = load("core06_provider_reference.json");
    for (const row of old.cases) {
        const now = B(row.id).output;
        for (const key of ["message", "eventTypes", "fetchCalls", "requestBodySha256", "retryable", "contextOverflow"]) assert.deepEqual(now[key], row.output[key], `${row.id}/${key}`);
    }
});
test("P-TOOL repaired arguments and streamed index/id assembly are actual Pi outputs", () => {
    const args = (id) => B(id).output.message.content.filter((p) => p.type === "toolCall").map((p) => p.arguments);
    assert.deepEqual(args("P-TOOL-02"), [{ path: "a.t" }]);
    assert.deepEqual(args("P-TOOL-04"), [{ path: "a\u0001b" }, { path: "bad\\q" }]);
    assert.deepEqual(args("P-TOOL-05"), [{}]);
    assert.equal(B("P-TOOL-06").output.message.content[0].id, "");
    assert.deepEqual(args("P-TOOL-07"), [{ path: "a.txt" }, { path: "b.txt" }]);
    assert.deepEqual(args("P-TOOL-08"), [{ path: "a.txt" }]);
});
test("P-ERR pins SDK string quoting, object messages, V8 JSON text and terminal precedence", () => {
    assert.deepEqual(b.cases.filter((r) => r.group === "P-ERR").map((r) => r.output.message.errorMessage ?? null), [
        "scripted upstream error", "scripted upstream error", "scripted upstream error", '"string failure"', '{"code":"bad","detail":"no message"}', '{"nested":["failure",7]}', "Unexpected end of JSON input", "scripted upstream error", "scripted upstream error", null,
    ]);
    const malformed = B("P-ERR-07").output;
    assert.deepEqual(malformed.diagnostics, [], "the installed SDK logger suppresses console diagnostics by default");
    assert.deepEqual(malformed.eventTypes, ["start", "error"]);
    assert.equal(B("P-ERR-09").output.message.stopReason, "error");
    assert.equal(B("P-ERR-10").output.message.stopReason, "stop");
});
test("P-HTTP pins all 15 exact status texts and quota/overflow classification", () => {
    assert.deepEqual(b.cases.filter((r) => r.group === "P-HTTP").map((r) => r.output.message.errorMessage), [
        '400: {"message":"bad"}', '401: {"message":"unauthorized"}', "403 status code (no body)", "404 Not Found", '408: {"message":"request timeout"}', '409: {"message":"conflict"}', '413: {"message":"request_too_large"}', '422: {"message":"invalid input"}',
        '429: {"message":"quota exceeded","type":"insufficient_quota","code":"insufficient_quota"}', '429: {"message":"rate limit"}', "500 Internal Server Error", "502 <html>Bad Gateway</html>", "503 status code (no body)", '400: {"message":"maximum context length exceeded"}',
        '502: {"message":"upstream failed","metadata":{"raw":"raw says \\"busy\\""}}\nraw says "busy"',
    ]);
    assert.equal(B("P-HTTP-09").output.retryable, false);
    assert.equal(B("P-HTTP-10").output.retryable, true);
    assert.equal(B("P-HTTP-14").output.contextOverflow, true);
    for (const row of b.cases.filter((r) => r.group === "P-HTTP")) { assert.equal(row.output.fetchCalls, 1); assert.deepEqual(row.output.eventTypes, ["error"]); }
});
test("HTTP edge shapes, UTF16 truncation and raw-metadata deduplication remain exact", () => {
    const text = (id) => B(id).output.message.errorMessage;
    assert.deepEqual([1, 2, 3, 4, 5, 7, 8].map((n) => text(`P-HTTP-EDGE-${String(n).padStart(2, "0")}`)), ['400 "s"', "400 {}", "400 status code (no body)", "400 status code (no body)", '400: {"message":{"reason":"bad"}}', '502: {"message":"busy","metadata":{"raw":"raw plain"}}', "400  \n "]);
    const original = JSON.parse(B("P-HTTP-EDGE-06").input.scripts[0].body).error;
    const raw = JSON.stringify(original);
    assert.equal(text("P-HTTP-EDGE-06"), `400: ${raw.slice(0, 4000)}... [truncated ${raw.length - 4000} chars]`);
    assert.equal(raw.charCodeAt(3999), 0xd83d, "fixture must cut an astral pair, not merely ASCII");
});
test("P-NET records stub classifications and makes no undici text claim", () => {
    const rows = b.cases.filter((r) => r.group === "P-NET");
    assert(rows.every((r) => r.nodeText));
    assert.deepEqual(rows.map((r) => r.output.message.errorMessage ?? null), ["Connection error.", "Request timed out.", "terminated", "Stream ended without finish_reason", null, "Attempted to iterate over a response with no body", "terminated"]);
    assert.deepEqual(rows.map((r) => r.output.retryable), [true, true, true, true, false, false, true]);
});
test("P-ABT and P-RETRY pin abort boundaries and real provider sleep values", () => {
    const aborts = b.cases.filter((r) => r.group === "P-ABT");
    assert(aborts.every((r) => r.output.message.stopReason === "aborted" && !r.output.retryable));
    assert.deepEqual(aborts.map((r) => r.output.message.errorMessage), ["Request aborted", "Request aborted", "Request was aborted", "Request was aborted", "Request was aborted", "scripted abort/error race"]);
    assert.deepEqual(aborts.map((r) => r.output.fetchCalls), [0, 1, 1, 1, 1, 1]);
    const providers = b.cases.filter((r) => r.group === "P-RETRY").map((r) => r.output);
    assert.deepEqual(providers.map((o) => o.fetchCalls), [2, 4, 1, 2, 2, 1, 1, 1]);
    assert.deepEqual(providers.map(sleeps), [[437.5], [437.5, 875, 1750], [], [2000], [437.5], [], [], [437.5]]);
    assert.equal(providers[2].message.errorMessage, "Server requested 70s retry delay (max: 60s). 429 rate limit");
    assert.equal(providers[7].message.errorMessage, "Request aborted");
    assert(providers.every((o) => o.delays.every((d) => d.source === "provider")));
});
test("real-Agent length and stopless calls never execute; success controls do", () => {
    const rows = b.cases.filter((r) => r.group === "B-LOOP");
    assert.deepEqual(rows.map((r) => r.toolExecutions.length), [1, 0, 0, 0, 0, 0, 1, 0]);
    for (const row of rows.slice(1, 4)) {
        const first = row.stateAfterActions[0];
        const message = first.find((m) => m.role === "assistant");
        assert.equal(message.stopReason, "length");
        for (const result of first.filter((m) => m.role === "toolResult")) {
            assert.equal(result.isError, true); assert.deepEqual(result.details, {});
            assert.equal(result.content[0].text, `Tool call "${result.toolName}" was not executed: the response hit the output token limit, so its arguments may be truncated. Re-issue the tool call with complete arguments.`);
        }
        assert(row.requests[1].body.messages.some((m) => m.role === "tool" && m.content.includes("Re-issue the tool call with complete arguments.")));
    }
    for (const row of [rows[4], rows[5], rows[7]]) {
        assert.equal(row.stateAfterActions[0].at(-1).stopReason, "error");
        assert.deepEqual(row.requests[1].body.messages.map((m) => m.role), ["system", "user", "user"]);
        assert(!JSON.stringify(row.requests[1].body).includes("call1"));
    }
});
test("S-BASIC counts, delays, willRetry and exhaustion use the real session machine", () => {
    const rows = c.cases.filter((r) => r.group === "S-BASIC").map((r) => r.output);
    assert.deepEqual(rows.map((o) => o.fetchCalls), [2, 4, 4, 1, 1, 1, 2, 3, 4]);
    assert.deepEqual(rows.map(sleeps), [[2000], [2000, 4000, 8000], [2000, 4000, 8000], [], [], [], [2000], [5, 10], [2000, 4000, 8000]]);
    assert.deepEqual(ends(rows[2]), [true, true, true, false]);
    assert.deepEqual(retry(rows[2], "auto_retry_end"), [{ type: "auto_retry_end", success: false, attempt: 3, finalError: '503: {"message":"busy"}' }]);
    assert.deepEqual(retry(rows[1], "auto_retry_end"), [{ type: "auto_retry_end", success: true, attempt: 3 }]);
    for (const o of rows) assert.equal(o.retryAttempt, 0);
});
test("S-CLASS distinguishes ordinary retry, nonretryable stops, abort and real overflow summary", () => {
    const rows = c.cases.filter((r) => r.group === "S-CLASS").map((r) => r.output);
    assert.deepEqual(rows.map((o) => o.fetchCalls), [2, 1, 2, 1, 2, 2, 2, 2, 1, 3, 1, 1]);
    assert.deepEqual(rows.map((o) => retry(o).length), [1, 0, 1, 0, 1, 1, 1, 1, 0, 0, 0, 0]);
    const compact = rows[9];
    const compactionEvents = compact.events.filter((e) => e.type.startsWith("compaction_"));
    assert.equal(compactionEvents.length, 2);
    assert.equal(compactionEvents[0].type, "compaction_start");
    assert.equal(compactionEvents[1].willRetry, true);
    assert(compactionEvents[1].result.summary.includes("SCRIPTED_COMPACTION_SUMMARY"));
    assert(compact.sessionEntries.some((e) => e.type === "compaction"));
    assert(saved(compact).some((m) => m.stopReason === "error" && m.errorMessage.includes("maximum context length")));
    assert(JSON.stringify(compact.requests[1].body).includes("<conversation>"));
    assert(JSON.stringify(compact.requests[2].body).includes("SCRIPTED_COMPACTION_SUMMARY"));
    assert(!JSON.stringify(compact.requests[2].body).includes("maximum context length"));
    assert.equal(compact.finalMessages.at(-1).content[0].text, "recovered");
});
test("S-STATE retry resumes from tool results and successful tool responses reset the budget", () => {
    const afterTools = C("S-STATE-01"), reset = C("S-STATE-02");
    assert.equal(afterTools.toolExecutions.length, 1);
    assert.equal(wire(afterTools, 1).at(-1).role, "tool");
    assert.equal(afterTools.requests[1].sha256, afterTools.requests[2].sha256);
    assert.deepEqual(sleeps(reset), [2000, 2000]);
    assert.deepEqual(retry(reset).map((e) => e.attempt), [1, 1]);
    assert.deepEqual(retry(reset, "auto_retry_end").map((e) => e.success), [true, true]);
});
test("S-STATE backoff cancellation, two retry layers, terminal nonretryable error and abort-success quirk", () => {
    for (const id of ["S-STATE-03", "S-STATE-04"]) {
        const o = C(id);
        assert.equal(o.fetchCalls, 1);
        assert.deepEqual(sleeps(o), [2000]);
        assert.deepEqual(retry(o, "auto_retry_end"), [{ type: "auto_retry_end", success: false, attempt: 1, finalError: "Retry cancelled" }]);
        assert.deepEqual(o.finalMessages.map((m) => m.role), ["user"]);
        assert.equal(saved(o).at(-1).stopReason, "error");
    }
    assert.deepEqual(C("S-STATE-05").delays, [{ ms: 437.5, source: "provider" }, { ms: 2000, source: "agent" }, { ms: 437.5, source: "provider" }]);
    assert.equal(C("S-STATE-05").fetchCalls, 4);
    assert.deepEqual(retry(C("S-STATE-06"), "auto_retry_end"), [{ type: "auto_retry_end", success: false, attempt: 2, finalError: '400: {"message":"bad"}' }]);
    assert.equal(C("S-STATE-07").finalMessages.at(-1).stopReason, "aborted");
    assert.deepEqual(retry(C("S-STATE-07"), "auto_retry_end"), [{ type: "auto_retry_end", success: true, attempt: 1 }]);
});
test("row16b is real ModelRuntime/lazyStream, then transform synthesizes the orphan", () => {
    const o = C("S-STATE-08");
    assert.equal(o.fetchCalls, 2);
    assert.deepEqual(o.streamCalls.map((s) => s.signalAborted), [false, true, false]);
    assert.equal(o.toolExecutions.length, 1);
    const error = o.stateAfterActions[0].at(-1);
    assert.equal(error.stopReason, "error"); assert.equal(error.errorMessage, "This operation was aborted"); assert.deepEqual(error.content, []);
    assert.deepEqual(sleeps(o), []);
    assert(wire(o).some((m) => m.role === "tool" && m.tool_call_id === "call2" && m.content === "No result provided"));
    assert(!JSON.stringify(wire(o)).includes("This operation was aborted"));
    assert(saved(o).some((m) => m.errorMessage === "This operation was aborted"));
});
test("S-PERSIST retains every failed attempt, partial call and headless abort text but not retry events", () => {
    assert.deepEqual(saved(C("S-PERSIST-01")).map((m) => m.stopReason ?? m.role), ["user", "error", "stop"]);
    assert.deepEqual(saved(C("S-PERSIST-02")).map((m) => m.stopReason ?? m.role), ["user", "error", "error", "error", "error"]);
    assert.equal(saved(C("S-PERSIST-03")).at(-1).errorMessage, "Request was aborted");
    const partial = C("S-PERSIST-04");
    assert.equal(partial.toolExecutions.length, 0);
    assert.equal(saved(partial)[1].content[0].type, "toolCall");
    assert.equal(saved(partial)[1].content[0].arguments.path, "partial");
    assert(!JSON.stringify(wire(partial)).includes("call1"));
    for (const row of c.cases) {
        const o = row.output;
        assert(!o.sessionEntries.some((e) => e.type.includes("retry")), row.id);
        assert.equal(o.retryAttempt, 0, row.id);
        for (const entry of o.sessionEntries) {
            assert.match(entry.id, /^entry\d+$/);
            if (entry.parentId) assert(o.sessionEntries.some((e) => e.id === entry.parentId));
        }
    }
});
