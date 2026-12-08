// Harness-only checks: run with .parity-notes/oracle/node. These are NOT Pi reference runs.
import assert from "node:assert/strict";
import { test, mock } from "node:test";
import { canonical, sha, chunk, sse, model, assistant, user } from "./common.mjs";
import { replayDefinitions, loopDefinitions, recordContext } from "./turn_oracle.mjs";
import { providerDefinitions } from "./provider_oracle.mjs";
import { retrySamples, retryExclusions, retryDefinitions, literalPatterns, delayDefinitions } from "./vectors.mjs";

const counts = (cases) => Object.fromEntries([...new Set(cases.map((c) => c.group))].map((group) => [group, cases.filter((c) => c.group === group).length]));
test("R and L planned case inventory matches brief 5.2", () => {
    assert.deepEqual(counts(replayDefinitions()), { "R-EXCL": 7, "R-KEEP": 3, "R-ORPHAN": 2, "R-EST": 4, "R-CONT": 1 });
    assert.deepEqual(counts(loopDefinitions()), { "L-STOP": 8, "L-ERR": 11, "L-ABORT-TOOL": 3 });
    const all = [...replayDefinitions(), ...loopDefinitions()];
    assert.equal(new Set(all.map((c) => c.id)).size, 39);
    for (const def of loopDefinitions()) {
        assert(def.scripts.length <= 2);
        for (const script of def.scripts) {
            if (script.throws) assert(def.viaAgent, "Throw cases must be caught by Agent.handleRunFailure");
            else assert(["stop", "toolUse", "length", "error", "aborted"].includes(script.stopReason));
        }
    }
    assert.equal(loopDefinitions()[4].sequentialTool, "write");
});
test("provider supplement has P-FIN 12 and P-EOF 10", () => {
    assert.deepEqual(counts(providerDefinitions()), { "P-FIN": 12, "P-EOF": 10 });
    assert.equal(new Set(providerDefinitions().map((c) => c.id)).size, 22);
    assert.equal(providerDefinitions().filter((c) => c.compat?.supportsFinishReason === false).length, 3);
});
test("F inventory covers every retry pattern, exclusion, edge, and source delay formula", () => {
    assert.equal(retrySamples.length, 41);
    assert.equal(new Set(retrySamples.map(([pattern]) => pattern)).size, 41);
    assert.equal(retryExclusions.length, 8);
    assert.equal(retryDefinitions().length, 100);
    assert.equal(new Set(retryDefinitions().map((c) => c.id)).size, 100);
    const combined = new RegExp(retrySamples.map(([pattern]) => pattern).join("|"), "i");
    for (const [, match, miss] of retrySamples) {
        assert(combined.test(match), match);
        assert(!combined.test(miss), miss);
    }
    const delays = delayDefinitions();
    assert.equal(delays.length, 23);
    assert(delays.every((c) => c.derivation.includes("not an observed retry/sleep")));
    assert.deepEqual(delays.filter((c) => c.input.baseDelayMs === 2000).map((c) => c.output.delayMs), [2000, 4000, 8000, 16000]);
    assert.deepEqual(delays.filter((c) => c.input.retryIndex !== undefined).map((c) => c.output.ceilingMs), [500, 1000, 2000, 4000, 8000, 8000, 8000]);
});
test("pattern inventory extraction ignores quoted examples in source comments", () => {
    const source = 'const SAMPLE = buildProviderErrorPattern([\n    // "ignored",\n    "rate.?limit",\n    "500",\n]);';
    assert.deepEqual(literalPatterns(source, "SAMPLE"), ["rate.?limit", "500"]);
    assert.throws(() => literalPatterns(source, "missing"), /missing/);
});
test("normalization sorts object keys, not event arrays or argument/text bytes", () => {
    const args = ' {"z":1,"a":"\\n"} ';
    const value = { z: 1, timestamp: 999, content: [{ type: "toolCall", arguments: args }, { type: "text", text: " a\r\nb " }], events: ["start", "done"], a: 2, responseId: "unfixed" };
    assert.equal(JSON.stringify(canonical(value)), JSON.stringify({ a: 2, content: [{ arguments: args, type: "toolCall" }, { text: " a\r\nb ", type: "text" }], events: ["start", "done"], responseId: 0, timestamp: 0, z: 1 }));
    assert.equal(sha("abc"), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
});
test("SSE builder preserves absent, null, and empty finish_reason", () => {
    assert(!Object.hasOwn(chunk().choices[0], "finish_reason"));
    assert.equal(chunk({}, null).choices[0].finish_reason, null);
    assert.equal(chunk({}, "").choices[0].finish_reason, "");
    assert.equal(sse([], { done: false }), "");
    assert.equal(sse([]), "data: [DONE]\n\n");
    assert(sse([chunk({ content: "hi" }, "stop")]).endsWith("data: [DONE]\n\n"));
});
test("context recording omits execute without mutating Pi's executable tools", () => {
    const execute = async () => { throw new Error("recording must not execute tools"); };
    const context = { messages: [user("hello")], tools: [{ name: "read", parameters: { type: "object" }, execute }] };
    const recorded = recordContext(context);
    assert.deepEqual(recorded, { messages: [user("hello")], tools: [{ name: "read", parameters: { type: "object" } }] });
    assert.equal(context.tools[0].execute, execute);
    assert.equal(JSON.stringify(recorded), JSON.stringify(context));
    recorded.messages[0].content[0].text = "changed";
    assert.equal(context.messages[0].content[0].text, "hello");
});
test("fake message constructors use one explicit model and zero timestamps", () => {
    const m = model({ id: "m", reasoning: true });
    assert.equal(assistant([], {}, m).model, "m");
    assert.equal(assistant([], {}, m).timestamp, 0);
    assert.equal(user("hello").timestamp, 0);
});
test("mock setTimeout settles abortable sleeps without any wall-clock wait", async () => {
    mock.timers.enable({ apis: ["setTimeout"] });
    try {
        const controller = new AbortController();
        const recorded = [];
        const sleep = (ms, signal) => new Promise((resolve, reject) => {
            recorded.push(ms);
            const timer = setTimeout(resolve, ms);
            signal.addEventListener("abort", () => { clearTimeout(timer); reject(new Error("Aborted")); }, { once: true });
        });
        const first = sleep(2000, controller.signal);
        mock.timers.tick(2000);
        await first;
        const next = sleep(4000, controller.signal);
        controller.abort();
        await assert.rejects(next, /Aborted/);
        assert.deepEqual(recorded, [2000, 4000]);
    } finally { mock.timers.reset(); }
});
