// CORE-06 increment 0: real Agent/provider request exclusion (R) and scripted loop (L).
// Run only with the owner's Node v25.9.0; see README.md. No network or real timers.
import assert from "node:assert/strict";
import { pathToFileURL } from "node:url";
import { resolve } from "node:path";
import { init, finish, importPi, writeFixture, model, assistant, user, usage, clone, chunk, sse, canonical, sha } from "./common.mjs";

const text = (value) => ({ type: "text", text: value });
const call = (id = "call1", name = "read", args = { path: "a.txt" }) => ({ type: "toolCall", id, name, arguments: args });
const wireCall = (id = "call1", name = "read", args = '{"path":"a.txt"}', index = 0) => ({ index, id, type: "function", function: { name, arguments: args } });
const stopScript = (answer = "ok") => ({ chunks: [chunk({ content: answer }), chunk({}, "stop")] });
const errorScript = (partial = "FAILED_PARTIAL") => ({ chunks: [chunk({ content: partial })], done: false });
const toolScript = (finishReason = "tool_calls", calls = [wireCall()]) => ({ chunks: [chunk({ tool_calls: calls }), chunk({}, finishReason)] });
const replayEvidence = ["pi-ai/dist/api/transform-messages.js:125-184", "pi-ai/dist/api/openai-completions.js:533-545", "pi-agent-core/dist/agent.js:226-255,380-419"];
const loopEvidence = ["pi-agent-core/dist/agent-loop.js:121-170,176-251,261-281,292-378", "pi-agent-core/dist/agent.js:326-364"];
const toolParameters = { type: "object", properties: { path: { type: "string" } }, required: ["path"] };

// Agent passes executable tools in context. Record their data, not execute functions
// (structuredClone would throw before reaching Pi and turn a harness bug into an error).
export function recordContext(context) {
    return clone({ ...context, tools: context.tools?.map(({ execute, ...descriptor }) => descriptor) });
}

function summarizeEvent(event) {
    const out = { type: event.type };
    if (event.message) out.message = clone(event.message);
    if (event.messages) out.messages = clone(event.messages);
    if (event.toolResults) out.toolResults = clone(event.toolResults);
    for (const key of ["toolCallId", "toolName", "args", "isError", "result"]) if (event[key] !== undefined) out[key] = clone(event[key]);
    if (event.assistantMessageEvent) out.assistantEvent = event.assistantMessageEvent.type;
    return out;
}
function makeTools(executions, onExecute) {
    return ["read", "write"].map((name) => ({
        name, label: name, description: `Oracle ${name}`, parameters: clone(toolParameters),
        execute: async (id, args, signal) => {
            executions.push({ name, id, args: clone(args), order: executions.length, signalAborted: signal?.aborted ?? false });
            await onExecute?.({ name, id, args, signal });
            return { content: [text(`${name}:${args.path}`)], details: {} };
        },
    }));
}

async function replayCase(def, modules) {
    const { Agent, streamSimple, estimateContextTokens } = modules;
    const m = model(def.model ?? {});
    const requests = [], streamCalls = [], events = [], executions = [], states = [];
    let scriptIndex = 0;
    let agent;
    const tools = def.tools === false ? [] : makeTools(executions, async () => {
        if (def.abortInTool) agent.abort();
    });
    const streamFn = (selected, context, options) => {
        assert(scriptIndex < def.scripts.length, `${def.id}: unplanned assistant call`);
        const spec = def.scripts[scriptIndex++];
        const entry = { signalAborted: options.signal?.aborted ?? false, context: recordContext(context), estimate: estimateContextTokens(context), script: clone(spec) };
        streamCalls.push(entry);
        const fetchStub = async (_url, init) => {
            assert(!spec.preaborted, `${def.id}: pre-aborted call unexpectedly reached fetch`);
            const body = JSON.parse(init.body);
            requests.push({ streamCall: streamCalls.length, body, sha256: sha(JSON.stringify(canonical(body))) });
            if (spec.abortAfterText) {
                // Hold the body open until Agent has consumed its first text delta and aborts.
                // No race against SDK/WHATWG read-ahead and no never-settling timer.
                const bytes = new TextEncoder().encode(sse(spec.chunks, { done: false }));
                const bodyStream = new ReadableStream({
                    start(controller) {
                        controller.enqueue(bytes);
                        options.signal.addEventListener("abort", () => controller.close(), { once: true });
                    },
                });
                return new Response(bodyStream, { status: 200, headers: { "content-type": "text/event-stream" } });
            }
            return new Response(sse(spec.chunks ?? [], { done: spec.done !== false }), { status: 200, headers: { "content-type": "text/event-stream" } });
        };
        return streamSimple(selected, context, { ...options, apiKey: "core06-fake-key", fetch: fetchStub, maxRetries: 0 });
    };
    agent = new Agent({ initialState: { model: m, systemPrompt: "SYS", tools, messages: clone(def.initial ?? []) }, streamFn, toolExecution: def.abortInTool ? "sequential" : "parallel" });
    agent.subscribe((event) => {
        events.push(summarizeEvent(event));
        if (event.type === "message_update" && event.assistantMessageEvent?.type === "text_delta" && def.scripts[scriptIndex - 1]?.abortAfterText) agent.abort();
    });
    let thrown = null;
    for (const action of def.actions) {
        try {
            if (action === "continue") await agent.continue();
            else await agent.prompt(action);
        } catch (error) {
            thrown = error.message;
        }
        states.push(clone(agent.state.messages));
    }
    assert.equal(scriptIndex, def.scripts.length, `${def.id}: unused script`);
    assert.equal(requests.length, def.scripts.filter((spec) => !spec.preaborted).length, `${def.id}: fetch script was not reached`);
    if (def.group === "R-CONT") assert.equal(thrown, "Cannot continue from message role: assistant");
    else assert.equal(thrown, null, `${def.id}: unexpected driver exception`);
    // These are harness health checks, not synthesized expected provider output.
    if (def.scripts.some((spec) => spec.abortAfterText)) assert(states.flat().some((msg) => msg.stopReason === "aborted" && msg.content.some((block) => block.text === "ABORTED_PARTIAL")), `${def.id}: midstream abort was not reached`);
    return {
        id: def.id, group: def.group, name: def.name,
        input: { model: m, initialMessages: def.initial ?? [], actions: def.actions, scripts: def.scripts, abortInTool: !!def.abortInTool },
        requests, streamCalls, toolExecutions: executions, events, stateAfterActions: states, thrown,
        evidence: def.group === "R-EST" ? [...replayEvidence, "pi-ai/dist/utils/estimate.js:47-81,91-114", "pi-ai/dist/api/simple-options.js:4-17"] : replayEvidence,
    };
}

export function replayDefinitions() {
    const defs = [];
    const add = (group, name, scripts, actions, extra = {}) => {
        const number = defs.filter((c) => c.group === group).length + 1;
        defs.push({ id: `${group}-${String(number).padStart(2, "0")}`, group, name, scripts, actions, ...extra });
    };
    add("R-EXCL", "error partial then user", [errorScript(), stopScript()], ["u1", "u2"]);
    add("R-EXCL", "aborted partial then user", [{ chunks: [chunk({ content: "ABORTED_PARTIAL" })], abortAfterText: true }, stopScript()], ["u1", "u2"]);
    add("R-EXCL", "errored tool call then user", [{ chunks: [chunk({ tool_calls: [wireCall()] })], done: false }, stopScript()], ["u1", "u2"]);
    add("R-EXCL", "two consecutive errors then user", [errorScript("FAILED_ONE"), errorScript("FAILED_TWO"), stopScript()], ["u1", "u2", "u3"]);
    add("R-EXCL", "error between good turns", [stopScript("good1"), errorScript(), stopScript("good2")], ["u1", "u2", "u3"]);
    add("R-EXCL", "error is first assistant with no prior user", [errorScript(), stopScript()], [[], "u2"]);
    add("R-EXCL", "errored reasoning block", [{ chunks: [chunk({ reasoning_content: "FAILED_THINKING" }), chunk({ content: "FAILED_TEXT" })], done: false }, stopScript()], ["u1", "u2"], { model: { reasoning: true } });
    add("R-KEEP", "length text retained", [{ chunks: [chunk({ content: "TRUNCATED_TEXT" }), chunk({}, "length")] }, stopScript()], ["u1", "u2"]);
    add("R-KEEP", "length calls get failure results and are retained", [toolScript("length", [wireCall("call1"), wireCall("call2", "write", '{"path":"b.txt"}', 1)]), stopScript(), stopScript()], ["u1", "u2"]);
    add("R-KEEP", "stop with calls executes and is retained", [toolScript("stop"), stopScript(), stopScript()], ["u1", "u2"]);
    add("R-ORPHAN", "aborted sequential tool run then user", [toolScript("tool_calls", [wireCall("call1"), wireCall("call2", "write", '{"path":"b.txt"}', 1)]), { preaborted: true }, stopScript()], ["u1", "u2"], { abortInTool: true });
    add("R-ORPHAN", "orphan then empty aborted assistant", [stopScript()], ["u2"], { initial: [user("u1"), assistant([call("orphan")], { stopReason: "toolUse" }), assistant([], { stopReason: "aborted", errorMessage: "Request was aborted" })] });
    const prefix = [user("seed"), assistant([text("good")], { usage: usage(1200) })];
    const large = [text("x".repeat(18000))];
    add("R-EST", "near-window error partial counts before filtering", [stopScript()], ["next"], { model: { contextWindow: 10000 }, initial: [...prefix, assistant(large, { stopReason: "error", errorMessage: "503" })] });
    add("R-EST", "near-window aborted partial counts before filtering", [stopScript()], ["next"], { model: { contextWindow: 10000 }, initial: [...prefix, assistant(large, { stopReason: "aborted", errorMessage: "Request was aborted" })] });
    add("R-EST", "error usage is ignored but partial text is counted", [stopScript()], ["next"], { model: { contextWindow: 10000 }, initial: [...prefix, assistant(large, { stopReason: "error", errorMessage: "503", usage: usage(9900) })] });
    add("R-EST", "control without failed partial", [stopScript()], ["next"], { model: { contextWindow: 10000 }, initial: prefix });
    add("R-CONT", "continue from trailing assistant error", [], ["continue"], { initial: [user("u1"), assistant([], { stopReason: "error", errorMessage: "503" })] });
    assert.equal(defs.length, 17);
    return defs;
}

function scriptedStream(spec, m, Stream) {
    assert(spec && !spec.throws, "script requires a terminal event");
    const out = new Stream();
    const finalMessage = assistant(clone(spec.content ?? []), { stopReason: spec.stopReason ?? "stop", ...(spec.errorMessage === undefined ? {} : { errorMessage: spec.errorMessage }) }, m);
    if (spec.start !== false) out.push({ type: "start", partial: assistant([], { stopReason: "pending" }, m) });
    if (spec.content?.some((block) => block.type === "text")) out.push({ type: "text_delta", contentIndex: 0, delta: spec.content.find((block) => block.type === "text").text, partial: clone(finalMessage) });
    if (["error", "aborted"].includes(finalMessage.stopReason)) out.push({ type: "error", reason: finalMessage.stopReason, error: finalMessage });
    else out.push({ type: "done", reason: finalMessage.stopReason, message: finalMessage });
    out.end();
    return out;
}
async function loopCase(def, modules) {
    const { runAgentLoop, Agent, AssistantMessageEventStream } = modules;
    const m = model();
    const events = [], executions = [], streamCalls = [];
    const controller = new AbortController();
    let agent;
    let scriptIndex = 0;
    const abort = () => def.viaAgent ? agent.abort() : controller.abort();
    const tools = makeTools(executions, () => { if (def.abortInTool) abort(); });
    if (def.sequentialTool) tools.find((tool) => tool.name === def.sequentialTool).executionMode = "sequential";
    const streamFn = (selected, context, options) => {
        assert(scriptIndex < def.scripts.length, `${def.id}: extra stream call`);
        const spec = def.scripts[scriptIndex++];
        streamCalls.push({ signalAborted: options.signal?.aborted ?? false, context: recordContext(context) });
        if (spec.abortThenThrow) abort();
        if (spec.throws) throw new Error(spec.throws);
        return scriptedStream(spec, selected, AssistantMessageEventStream);
    };
    let messages;
    let thrown = null;
    if (def.viaAgent) {
        agent = new Agent({ initialState: { model: m, tools }, streamFn, toolExecution: def.execution ?? "parallel" });
        agent.subscribe((event) => events.push(summarizeEvent(event)));
        await agent.prompt("go");
        messages = clone(agent.state.messages);
    } else {
        try {
            messages = await runAgentLoop([user("go")], { systemPrompt: "SYS", messages: [], tools }, { model: m, convertToLlm: (msgs) => msgs, toolExecution: def.execution ?? "parallel" }, async (event) => events.push(summarizeEvent(event)), controller.signal, streamFn);
        } catch (error) {
            thrown = error.message;
        }
    }
    assert.equal(scriptIndex, def.scripts.length, `${def.id}: unused script`);
    assert.equal(thrown, null, `${def.id}: unexpected driver exception`);
    return { id: def.id, group: def.group, name: def.name, input: { scripts: def.scripts, execution: def.execution ?? "parallel", sequentialTool: def.sequentialTool ?? null, abortInTool: !!def.abortInTool, driver: def.viaAgent ? "Agent.handleRunFailure" : "runAgentLoop" }, streamCalls, events, toolExecutions: executions, messages, thrown, evidence: loopEvidence };
}
export function loopDefinitions() {
    const defs = [];
    const final = { content: [text("ok")], stopReason: "stop" };
    const add = (group, name, scripts, extra = {}) => {
        const number = defs.filter((c) => c.group === group).length + 1;
        defs.push({ id: `${group}-${String(number).padStart(2, "0")}`, group, name, scripts, ...extra });
    };
    add("L-STOP", "stop", [final]);
    add("L-STOP", "toolUse then stop", [{ content: [call()], stopReason: "toolUse" }, final]);
    add("L-STOP", "stop with a call still executes", [{ content: [call()], stopReason: "stop" }, final]);
    add("L-STOP", "two parallel calls", [{ content: [call(), call("call2", "write", { path: "b" })], stopReason: "toolUse" }, final]);
    add("L-STOP", "sequential tool forces the whole batch sequential", [{ content: [call(), call("call2", "write", { path: "b" })], stopReason: "toolUse" }, final], { sequentialTool: "write" });
    add("L-STOP", "length without tools", [{ content: [text("cut")], stopReason: "length" }]);
    add("L-STOP", "length with two calls", [{ content: [call(), call("call2", "write", { path: "b" })], stopReason: "length" }, final]);
    add("L-STOP", "length with text and call", [{ content: [text("cut"), call()], stopReason: "length" }, final]);
    add("L-ERR", "empty error", [{ stopReason: "error", errorMessage: "503" }]);
    add("L-ERR", "error partial text", [{ content: [text("partial")], stopReason: "error", errorMessage: "503" }]);
    add("L-ERR", "error with calls does not execute", [{ content: [call()], stopReason: "error", errorMessage: "503" }]);
    add("L-ERR", "second response errors after tools", [{ content: [call()], stopReason: "toolUse" }, { content: [text("partial")], stopReason: "error", errorMessage: "503" }]);
    add("L-ERR", "aborted partial", [{ content: [text("partial")], stopReason: "aborted", errorMessage: "Request was aborted" }]);
    add("L-ERR", "aborted call does not execute", [{ content: [call()], stopReason: "aborted", errorMessage: "Request was aborted" }]);
    add("L-ERR", "error without start", [{ stopReason: "error", errorMessage: "503", start: false }]);
    add("L-ERR", "start then error", [{ stopReason: "error", errorMessage: "503", start: true }]);
    add("L-ERR", "synchronous streamFn throw handled by Agent", [{ throws: "scripted setup failure" }], { viaAgent: true });
    add("L-ERR", "streamFn throws after abort handled by Agent", [{ throws: "scripted aborted setup", abortThenThrow: true }], { viaAgent: true });
    add("L-ERR", "lazyStream-shaped empty error", [{ content: [], stopReason: "error", errorMessage: "scripted lazy failure", start: false }]);
    const two = { content: [call(), call("call2", "write", { path: "b" })], stopReason: "toolUse" };
    const aborted = { content: [], stopReason: "aborted", errorMessage: "Request aborted", start: false };
    add("L-ABORT-TOOL", "abort during first sequential call", [two, aborted], { execution: "sequential", abortInTool: true });
    add("L-ABORT-TOOL", "abort during parallel batch", [two, aborted], { abortInTool: true });
    add("L-ABORT-TOOL", "next streamFn observes aborted signal", [{ content: [call()], stopReason: "toolUse" }, aborted], { execution: "sequential", abortInTool: true });
    assert.equal(defs.length, 22);
    return defs;
}

export async function buildTurns() {
    const { Agent } = await importPi("pi-agent-core", "agent.js");
    const { runAgentLoop } = await importPi("pi-agent-core", "agent-loop.js");
    const { AssistantMessageEventStream } = await importPi("pi-ai", "utils/event-stream.js");
    const { streamSimple } = await importPi("pi-ai", "api/openai-completions.js");
    const { estimateContextTokens } = await importPi("pi-ai", "utils/estimate.js");
    const modules = { Agent, runAgentLoop, AssistantMessageEventStream, streamSimple, estimateContextTokens };
    const cases = [];
    for (const def of replayDefinitions()) cases.push(await replayCase(def, modules));
    for (const def of loopDefinitions()) cases.push(await loopCase(def, modules));
    assert.equal(cases.length, 39);
    return cases;
}
if (process.argv[1] && import.meta.url === pathToFileURL(resolve(process.argv[1])).href) {
    init();
    try {
        writeFixture("core06_turn_reference.json", await buildTurns(), { scope: "Increment 0: R=17, L=22. AgentSession S is increment 0c; no claim about coding-agent ModelRuntime abort normalization." });
    } finally { finish(); }
}
