// Increment 0c: real createAgentSession / ModelRuntime / Agent / provider paths.
// Only resources, credentials, fetch and the clock are synthetic; no session method is stubbed.
import assert from "node:assert/strict";
import { mkdirSync } from "node:fs";
import { join } from "node:path";
import { importPi, model, assistant, user, clone, chunk, record, bodyHash, Clock, nextInstant } from "./runtime.mjs";
import { inventory, wireCall, ok, calls, httpError, eof, transport, advanceAt, summarizeEvent, tools, scriptInput, assertUrl } from "./scripts.mjs";

export function definitionsC() {
    const { defs, add } = inventory();
    const failure = () => httpError(503, "busy");
    const p = (group, name, scripts, extra = {}) => add(group, name, { scripts, actions: ["go"], ...extra });
    p("S-BASIC", "one error then success", [failure(), ok()]);
    p("S-BASIC", "three errors then success", [failure(), failure(), failure(), ok()]);
    p("S-BASIC", "four errors exhaust default budget", [failure(), failure(), failure(), failure()]);
    p("S-BASIC", "non-retryable 400", [httpError(400, "bad")]);
    p("S-BASIC", "retry disabled", [failure()], { retry: { enabled: false } });
    p("S-BASIC", "zero retries", [failure()], { retry: { maxRetries: 0 } });
    p("S-BASIC", "one retry exhausted", [failure(), failure()], { retry: { maxRetries: 1 } });
    p("S-BASIC", "base delay 5ms", [failure(), failure(), ok()], { retry: { baseDelayMs: 5 } });
    p("S-BASIC", "unmodified retry defaults and actual mock-timer delays", [failure(), failure(), failure(), ok()]);
    p("S-CLASS", "stopless stream retries", [eof(), ok()]);
    p("S-CLASS", "content filter does not retry", [{ chunks: [chunk({ content: "filtered" }, "content_filter")] }]);
    p("S-CLASS", "network_error finish retries", [{ chunks: [chunk({}, "network_error")] }, ok()]);
    p("S-CLASS", "quota overrides 429", [httpError(429, "insufficient_quota")]);
    p("S-CLASS", "429 rate limit retries", [httpError(429, "rate limit"), ok()]);
    p("S-CLASS", "503 retries", [failure(), ok()]);
    p("S-CLASS", "stub terminated body retries, not an undici measurement", [{ chunks: [chunk({ content: "FAILED_PARTIAL" })], gate: "drop" }, ok()]);
    p("S-CLASS", "connection failure retries", [{ throwFetch: "connection" }, ok()]);
    p("S-CLASS", "overflow with compaction disabled does not retry", [httpError(400, "maximum context length exceeded")]);
    const seed = [user("older question"), assistant([{ type: "text", text: "older answer ".repeat(48) }]), user("recent question"), assistant([{ type: "text", text: "recent answer" }])];
    p("S-CLASS", "overflow compacts through a scripted real summary then continues", [httpError(400, "maximum context length exceeded"), ok("SCRIPTED_COMPACTION_SUMMARY"), ok("recovered")], { compaction: { enabled: true, reserveTokens: 1000, keepRecentTokens: 32 }, initialMessages: seed });
    p("S-CLASS", "recoverable length with compaction disabled", [{ chunks: [chunk({ content: "cut" }, "length")] }]);
    p("S-CLASS", "user abort after consumed text", [{ chunks: [chunk({ content: "ABORTED_PARTIAL" })], gate: "abort" }]);
    p("S-STATE", "failure after tool results resumes without rerunning tool", [calls(), failure(), ok()]);
    p("S-STATE", "successful tool response resets retry budget inside a run", [failure(), calls(), failure(), ok()]);
    p("S-STATE", "abortRetry during actual backoff", [failure()], { cancelSleep: "abortRetry" });
    p("S-STATE", "session.abort during actual backoff", [failure()], { cancelSleep: "session.abort" });
    p("S-STATE", "provider and agent retries remain separate", [failure(), failure(), failure(), ok()], { retry: { provider: { maxRetries: 1 } } });
    p("S-STATE", "two retries then non-retryable error", [failure(), failure(), httpError(400, "bad")]);
    p("S-STATE", "abort a retried request reports retry success quirk", [failure(), { chunks: [chunk({ content: "ABORTED_RETRY" })], gate: "abort" }]);
    p("S-STATE", "tool abort, ModelRuntime preaborted follow-on, then next prompt", [calls("tool_calls", [wireCall(), wireCall(1, '{"path":"b.txt"}', "write")]), ok("after-tool-abort")], { abortInTool: true, actions: ["go", "next"] });
    p("S-PERSIST", "all failed entries survive successful retry", [failure(), ok()]);
    p("S-PERSIST", "all four failures survive exhaustion", [failure(), failure(), failure(), failure()]);
    p("S-PERSIST", "headless aborted errorMessage persisted", [{ chunks: [chunk({ content: "ABORTED_PERSIST" })], gate: "abort" }]);
    p("S-PERSIST", "errored partial call persisted, not executed or replayed", [{ chunks: [chunk({ tool_calls: [wireCall(0, '{"path":"partial')] })], done: false }, ok()]);
    assert.equal(defs.length, 33);
    return defs;
}

const resources = (runtime) => ({
    getSystemPrompt: () => "SYS", getAppendSystemPrompt: () => [],
    getAgentsFiles: () => ({ agentsFiles: [] }), getSkills: () => ({ skills: [], diagnostics: [] }),
    getPrompts: () => ({ prompts: [], diagnostics: [] }), getThemes: () => ({ themes: [], diagnostics: [] }),
    getExtensions: () => ({ extensions: [], errors: [], runtime }),
});
// IDs belong to the storage graph, not to tool calls. Preserve relationships while making
// session entries and compaction.firstKeptEntryId independent of crypto.randomBytes().
function entriesWithIds(entries, events) {
    const ids = new Map(entries.map((e, n) => [e.id, `entry${n + 1}`]));
    const remap = (value, key) => {
        if (["id", "parentId", "firstKeptEntryId"].includes(key) && ids.has(value)) return ids.get(value);
        if (Array.isArray(value)) return value.map((x) => remap(x));
        if (value && typeof value === "object") return Object.fromEntries(Object.entries(value).map(([k, v]) => [k, remap(v, k)]));
        return value;
    };
    return { entries: remap(entries), events: remap(events) };
}

async function sessionCase(def, modules) {
    const cwd = join(process.env.HOME, "cwd");
    mkdirSync(cwd, { recursive: true });
    const settingsInput = { compaction: def.compaction ?? { enabled: false }, ...(def.retry ? { retry: def.retry } : {}) };
    const settingsManager = modules.SettingsManager.inMemory(settingsInput);
    const sessionManager = modules.SessionManager.inMemory(cwd);
    for (const msg of def.initialMessages ?? []) sessionManager.appendMessage(clone(msg));
    const runtime = await modules.ModelRuntime.create({ credentials: modules.AuthStorage.inMemory(), modelsPath: null, refreshOnCreate: false });
    runtime.registerProvider("oracle", { api: "openai-completions", baseUrl: "https://core06.invalid/v1", apiKey: "core06-fake-key", models: [{ ...model(), id: "oracle-model" }] });
    await runtime.refresh({ allowNetwork: false });
    const selected = runtime.getModel("oracle", "oracle-model");
    assert(selected, `${def.id}: custom model unavailable`);
    const executions = [], requests = [], events = [], states = [], streamCalls = [], gates = [], cancellations = [], violations = [];
    let session, current;
    const customTools = tools(executions, () => { if (def.abortInTool) session.agent.abort(); });
    const actualStream = runtime.streamSimple.bind(runtime);
    runtime.streamSimple = (m, context, options) => {
        nextInstant();
        streamCalls.push({ signalAborted: options.signal?.aborted ?? false, context: clone({ ...context, tools: context.tools?.map(({ execute, ...t }) => t) }) });
        return actualStream(m, context, options);
    };
    const fetch = async (url, options) => {
        if (requests.length >= def.scripts.length) { violations.push("unplanned request"); throw new Error(`${def.id}: unplanned request`); }
        try { assertUrl(url); } catch (error) { violations.push(error.message); throw error; }
        const spec = def.scripts[requests.length];
        const body = JSON.parse(options.body);
        requests.push({ body: record(body), sha256: bodyHash(body) });
        current = transport(spec, options.signal, () => session.agent.abort());
        gates.push(current);
        return current.fetch(url, options);
    };
    const oldFetch = globalThis.fetch;
    globalThis.fetch = fetch;
    const clock = new Clock((entry) => {
        if (entry.source === "agent" && def.cancelSleep) {
            if (def.cancelSleep === "abortRetry") session.abortRetry();
            else cancellations.push(session.abort());
        }
    });
    try {
        ({ session } = await modules.createAgentSession({ cwd, agentDir: process.env.PI_CODING_AGENT_DIR, model: selected, modelRuntime: runtime, settingsManager, sessionManager, resourceLoader: resources(modules.createExtensionRuntime()), tools: ["read", "write"], customTools, thinkingLevel: "off" }));
        if (def.abortInTool) session.agent.toolExecution = "sequential";
        session.subscribe((event) => {
            events.push(summarizeEvent(event));
            if (current && event.assistantMessageEvent) advanceAt(event.assistantMessageEvent, def.scripts[requests.length - 1], current.state);
        });
        for (const action of def.actions) {
            await clock.run(session.prompt(action), def.id);
            states.push(clone(session.agent.state.messages));
        }
        await Promise.all(cancellations);
        assert.deepEqual(violations, [], `${def.id}: swallowed harness error`);
        assert.equal(requests.length, def.scripts.length, `${def.id}: unused request script`);
        for (const gate of gates.filter((g) => g.input.gate)) assert(gate.state.advanced, `${def.id}: unreached stream gate`);
        const stored = entriesWithIds(sessionManager.getEntries(), events);
        return { id: def.id, group: def.group, name: def.name,
            input: record({ model: selected, settings: settingsInput, effectiveRetrySettings: settingsManager.getRetrySettings(), effectiveProviderRetrySettings: settingsManager.getProviderRetrySettings(), scripts: def.scripts.map(scriptInput), initialMessages: def.initialMessages ?? [], actions: def.actions, abortInTool: !!def.abortInTool, cancelSleep: def.cancelSleep ?? null }),
            output: { requests, fetchCalls: requests.length, streamCalls, events: stored.events, delays: clock.delays, sessionEntries: stored.entries, stateAfterActions: states, finalMessages: clone(session.agent.state.messages), toolExecutions: executions, retryAttempt: session.retryAttempt },
        };
    } finally { session?.dispose(); clock.close(); globalThis.fetch = oldFetch; }
}
export async function buildC() {
    const modules = { ...await importPi("pi-coding-agent", "core/sdk.js"), ...await importPi("pi-coding-agent", "core/settings-manager.js"), ...await importPi("pi-coding-agent", "core/session-manager.js"), ...await importPi("pi-coding-agent", "core/model-runtime.js"), ...await importPi("pi-coding-agent", "core/auth-storage.js"), ...await importPi("pi-coding-agent", "core/extensions/loader.js") };
    const cases = [];
    for (const def of definitionsC()) cases.push(await sessionCase(def, modules));
    return cases;
}
