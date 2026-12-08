// Oracle for the codemode globals (work package CM-6): Pi 1.4.0's prelude and the host half of
// `searchTools`, `describeTool`, `describeNamespace` and `checkGlobals`.
//
// Pi to read:
//   .pi-ref/1.4.0/pi-codemode/dist/runtime/prelude-source.js
//     (MAX_STORE_VALUE_CHARS :34, MAX_STORE_TOTAL_CHARS :35, IMAGE_HELPER_EXPECTS :44,
//      MAX_OUTPUT_CHARS :42, MAX_OUTPUT_ITEMS :43, PRELUDE_SOURCE :46-518)
//   .pi-ref/1.4.0/pi-codemode/dist/runtime/execution.js
//     (IDENTIFIER :27, RESERVED_GLOBALS :28-38, checkGlobals :98-116)
//   .pi-ref/1.4.0/pi-codemode/dist/identifier.js
//   .pi-ref/1.4.0/pi-codemode/dist/declarations.js
//   .pi-ref/1.4.0/pi-coding-agent/dist/extensions/tool-search/tool.js
//   .pi-ref/1.4.0/pi-coding-agent/dist/extensions/codemode/execute.js
//     (isNamespaceName :580-589, createDiscoveryGlobals :592-658)
//   .pi-ref/1.4.0/pi-coding-agent/dist/extensions/codemode/tool.js
//     (TEXT_OUTPUT_SCHEMA :35, toCodemodeDeclaration :73-81)
//
// Usage, from the repository root:
//   mkdir -p /tmp/pi140/pi-codemode/dist/runtime /tmp/pi140/pi-codemode/dist \
//            /tmp/pi140/pi-coding-agent/dist/extensions/codemode \
//            /tmp/pi140/pi-coding-agent/dist/extensions/tool-search
//   git show <ref>:.pi-ref/1.4.0/pi-codemode/dist/runtime/prelude-source.js \
//       > /tmp/pi140/pi-codemode/dist/runtime/prelude-source.js
//   ... (the seven files above; `<ref>` is the commit that carries Pi 1.4.0's sources — 427abea in
//        this worktree, `integ-1.4` in the plan's notation)
//   node tools/codemode_globals_oracle.mjs /tmp/pi140 src/test
//
// `<pi-ref-dir>` defaults to `.pi-ref/1.4.0`; `<out-dir>` defaults to `src/test`. The script rewrites
// `codemode_globals_140.json` and its `.provenance.json` sibling.
//
// How the expected values are produced — nothing here re-implements a Pi behaviour:
//
//  * every prelude case runs Pi's own `PRELUDE_SOURCE` inside a fresh `node:vm` context, with the
//    real bridge contract (a recording function), and records the `bridge` messages. The caps are
//    Pi's interpolated numbers; a case that needs small caps has Pi's numbers replaced by the case's
//    value (the only occurrences of those numbers in the prelude are the two uses of each cap).
//  * `checkGlobals` and `createDiscoveryGlobals` are Pi's functions, extracted verbatim by line
//    range from the files above and concatenated with Pi's own `toCodemodeIdentifier`,
//    `renderToolSample`, `toCodemodeDeclaration`, `Bm25Ranker` and `createToolSearchDocument`.
//  * The samples the discovery results carry are `renderToolSample(toCodemodeDeclaration(tool))`,
//    evaluated by Pi's renderers.
//
// The script also checks that `src/core/codemode/prelude.js` is Pi's prelude byte for byte, apart
// from its header comment and the four cap tokens the engine substitutes at init.
import { createHash } from "node:crypto";
import { readFileSync, writeFileSync } from "node:fs";
import path from "node:path";
import vm from "node:vm";

const piDir = process.argv[2] ?? path.resolve(process.cwd(), ".pi-ref", "1.4.0");
const outDir = path.resolve(process.argv[3] ?? "src/test");

function read(relative) {
    const file = path.join(piDir, relative);
    try {
        return readFileSync(file, "utf8");
    } catch {
        console.error(`Pi's ${relative} not found under ${piDir}`);
        process.exit(1);
    }
}

const sha256 = (text) => createHash("sha256").update(text).digest("hex");
const linesOf = (source, from, to) => source.split("\n").slice(from - 1, to).join("\n");
const dataModule = (source) => `data:text/javascript;base64,${Buffer.from(source).toString("base64")}`;

// ---------------------------------------------------------------- Pi's own modules

const preludeSource = read("pi-codemode/dist/runtime/prelude-source.js");
const prelude = await import(dataModule(preludeSource));

const identifierJs = read("pi-codemode/dist/identifier.js");
const declarationsJs = read("pi-codemode/dist/declarations.js")
    .split("\n")
    .filter((line) => !line.startsWith("import ") && !line.startsWith("export { toCodemodeIdentifier };"))
    .join("\n");
const toolSearchJs = read("pi-coding-agent/dist/extensions/tool-search/tool.js")
    .split("\n")
    .filter((line) => !line.startsWith("import "))
    .join("\n");
const codemodeToolJs = read("pi-coding-agent/dist/extensions/codemode/tool.js");
const executionJs = read("pi-codemode/dist/runtime/execution.js");
const executeJs = read("pi-coding-agent/dist/extensions/codemode/execute.js");

// `Type.Object` is the only TypeBox use in the tool-search module; the ranker and the document
// builder never touch it.
const hostSource = [
    identifierJs,
    declarationsJs,
    "const Type = { Object: (schema) => schema, String: (options) => ({ type: \"string\", ...options }), Number: (options) => ({ type: \"number\", ...options }), Optional: (schema) => schema };",
    toolSearchJs,
    linesOf(codemodeToolJs, 35, 35), // TEXT_OUTPUT_SCHEMA
    linesOf(codemodeToolJs, 73, 81), // toCodemodeDeclaration
    linesOf(executionJs, 27, 27).replace("const IDENTIFIER", "const GLOBAL_IDENTIFIER"), // IDENTIFIER
    linesOf(executionJs, 28, 38), // RESERVED_GLOBALS
    linesOf(executionJs, 98, 116).replace("IDENTIFIER.test", "GLOBAL_IDENTIFIER.test"), // checkGlobals
    linesOf(executeJs, 584, 587), // isNamespaceName (the function only)
    linesOf(executeJs, 592, 658), // createDiscoveryGlobals
    "export { checkGlobals, createDiscoveryGlobals };",
].join("\n");
const host = await import(dataModule(hostSource));

// The prelude port must still be Pi's: this file is expected to differ only in its header comment
// and in the four tokens the engine substitutes.
const ourPrelude = readFileSync(path.resolve("src/core/codemode/prelude.js"), "utf8");
const bodyStart = ourPrelude.indexOf("(function (bridge");
if (bodyStart < 0) throw new Error("src/core/codemode/prelude.js does not carry Pi's prelude function");
const restoredPrelude = ourPrelude
    .slice(bodyStart)
    .replaceAll("__CM_MAX_STORE_VALUE_CHARS__", String(prelude.MAX_STORE_VALUE_CHARS))
    .replaceAll("__CM_MAX_STORE_TOTAL_CHARS__", String(prelude.MAX_STORE_TOTAL_CHARS))
    .replaceAll("__CM_MAX_OUTPUT_CHARS__", String(prelude.MAX_OUTPUT_CHARS))
    .replaceAll("__CM_MAX_OUTPUT_ITEMS__", String(prelude.MAX_OUTPUT_ITEMS));
if (restoredPrelude !== prelude.PRELUDE_SOURCE) {
    console.error("src/core/codemode/prelude.js drifted from Pi's PRELUDE_SOURCE");
    process.exit(1);
}

// ---------------------------------------------------------------- the prelude cases

const DEFAULT_CAPS = {
    store_value: prelude.MAX_STORE_VALUE_CHARS,
    store_total: prelude.MAX_STORE_TOTAL_CHARS,
    output_chars: prelude.MAX_OUTPUT_CHARS,
    output_items: prelude.MAX_OUTPUT_ITEMS,
};

/** Pi's own numbers, replaced by a case's caps (the only occurrences in the prelude). */
function preludeFor(caps = {}) {
    const merged = { ...DEFAULT_CAPS, ...caps };
    return nodeHostAdaptation(
        prelude.PRELUDE_SOURCE
            .replaceAll(String(DEFAULT_CAPS.store_value), String(merged.store_value))
            .replaceAll(String(DEFAULT_CAPS.store_total), String(merged.store_total))
            .replaceAll(String(DEFAULT_CAPS.output_chars), String(merged.output_chars))
            .replaceAll(String(DEFAULT_CAPS.output_items), String(merged.output_items)),
    );
}

/**
 * Two adaptations a `node:vm` realm needs, neither of which changes what the prelude computes:
 *
 *  * Node's contextified global proxy loses a data property's value when `Object.defineProperty` is
 *    called with only `writable`/`configurable`. Passing the read value back is the same operation
 *    on an ordinary object, and it is what QuickJS does with the same call.
 *  * Node injects a `console` global into a context; Pi's engine is built without `quickjs-libc.c`,
 *    so its realm has none and the prelude defines it. The oracle deletes it in `bridgeMessages`.
 */
function nodeHostAdaptation(source) {
    return source.replace(
        "Object.defineProperty(globalThis, key, { writable: false, configurable: false });",
        "Object.defineProperty(globalThis, key, { value: descriptor.value, writable: false, configurable: false });",
    );
}

/** Runs one script against Pi's prelude in a fresh realm and returns the raw bridge messages. */
function bridgeMessages(testCase) {
    const context = vm.createContext({});
    // A QuickJS realm has no `console`; the prelude defines it (`prelude:439-446`).
    vm.runInContext("delete globalThis.console", context);
    const messages = [];
    const bridge = (kind, a, b, c) => {
        messages.push([String(kind), a, b, c]);
    };
    const factory = vm.runInContext(preludeFor(testCase.caps), context, { filename: "codemode-prelude.js" });
    const api = factory(
        bridge,
        JSON.stringify(testCase.tools ?? []),
        JSON.stringify(testCase.globals ?? []),
        JSON.stringify(testCase.store ?? {}),
    );
    const script = vm.runInContext(`(async (tools, console) => {${testCase.code}\n})`, context, { filename: "codemode.js" });
    api.run(script);
    return messages;
}

/** Waits for the prelude to report `done`; every fixture case is synchronous by design. */
async function settleMessages(testCase) {
    let messages;
    try {
        messages = bridgeMessages(testCase);
    } catch (error) {
        throw new Error(`prelude case "${testCase.name}" failed to evaluate: ${error.message}`, { cause: error });
    }
    for (let i = 0; i < 20; i += 1) {
        if (messages.some(([kind]) => kind === "done")) break;
        await new Promise((resolve) => setImmediate(resolve));
    }
    if (!messages.some(([kind]) => kind === "done")) {
        throw new Error(`prelude case "${testCase.name}" never reported done`);
    }
    return messages;
}

/**
 * What the Zig test compares: the output items in order, the `done` report, and the nested calls.
 * A failure keeps only name and message — the stack has engine frames and is not a fixture.
 */
function summarize(messages) {
    const items = [];
    const calls = [];
    let done = null;
    for (const [kind, a, b, c] of messages) {
        if (kind === "output") {
            if (a === "image") items.push({ kind: "image", data: b, mimeType: c });
            else if (a === "console") items.push({ kind: "console", text: b });
            else items.push({ kind: "text", text: b });
            continue;
        }
        if (kind === "call" || kind === "global") {
            calls.push({ kind, id: a, name: b, args: c === undefined ? null : c });
            continue;
        }
        if (kind !== "done") continue;
        const ok = a === true || a === "true";
        done = { ok, value: b === undefined ? null : b, writes: c === undefined ? null : c };
        if (!ok) {
            const payload = JSON.parse(b);
            done.error = { name: payload.name ?? null, message: payload.message };
            delete done.value;
            delete done.writes;
        }
    }
    return { items, calls, done };
}

const preludeCases = [
    {
        name: "text",
        code: `
var returned = text(1);
text(undefined); text(null); text(true); text(3.5); text({ a: 1 }); text([1, 2]); text("s");
return returned === undefined;
`,
    },
    {
        // `error.stack = ""` keeps Pi's `format`/`errorText` result independent of the engine's
        // frames: head is "Name: message" and the frame list is empty.
        name: "console",
        code: `
text("first");
function makeError(Ctor, message) { var error = new Ctor(message); error.stack = ""; return error; }
console.log("a", 1, { b: 2 });
console.info("info");
console.warn(makeError(TypeError, "bad"));
console.error(makeError(Error, "boom"));
console.debug("debug");
`,
    },
    {
        name: "exit",
        code: `text("before"); store("k", { a: 1 }); exit(); text("after");`,
    },
    {
        name: "exit-caught",
        code: `text("before"); try { exit(); } catch (error) { text("caught"); } text("after");`,
    },
    {
        name: "store-round-trip",
        code: `
store("a", { x: 1 });
var value = load("a");
store("a", undefined);
return { value: value, gone: load("a") === undefined, seeded: load("seeded") };
`,
        store: { seeded: JSON.stringify({ n: 1 }) },
    },
    {
        name: "store-value-limit",
        code: `store("k", "x".repeat(100));`,
        caps: { store_value: 100 },
    },
    {
        name: "store-total-limit",
        code: `store("a", "x".repeat(40)); store("b", "y".repeat(40)); store("c", "z".repeat(40));`,
        caps: { store_total: 100 },
    },
    {
        name: "store-name-error",
        code: `try { store(1, "x"); } catch (error) { return error.name + ": " + error.message; }`,
    },
    {
        // Pi's two non-JSON paths: a value `JSON.stringify` drops entirely, and one whose
        // `toJSON` throws.
        name: "store-not-serializable",
        code: `
var out = [];
function attempt(run) { try { run(); out.push("ok"); } catch (error) { out.push(error.name + ": " + error.message); } }
attempt(function () { store("k", function () {}); });
attempt(function () { store("k", { toJSON: function () { var error = new Error("boom"); error.stack = ""; throw error; } }); });
return out;
`,
    },
    {
        name: "image-detected",
        // The declared types disagree on purpose: Pi detects the type from the bytes and ignores
        // the declared one.
        code: `
image("data:image/jpeg;base64,iVBORw0KGgo=");
image("data:image/png;base64,/9j/4AAQSkZJRg==");
image("data:image/webp;base64,R0lGODlhAAAA");
image("data:;base64,UklGAAAAAAAARUJQ");
`,
    },
    {
        // The two block forms: an `{ image_url }` object (MCP-shaped) and an image block, which may
        // carry raw base64 or a data URL and whose declared mime type loses to the detected one.
        name: "image-blocks",
        code: `
image({ image_url: "data:image/png;base64,UklGAAAAAAAARUJQ" });
image({ type: "image", data: "iVBORw0KGgo=", mimeType: "image/jpeg" });
image({ type: "image", data: "data:image/gif;base64,R0lGODlhAAAA", mimeType: "image/png" });
`,
    },
    {
        name: "image-errors",
        code: `
var out = [];
function attempt(run) { try { run(); out.push("ok"); } catch (error) { out.push(error.name + ": " + error.message); } }
attempt(function () { image("http://example.test/a.png"); });
attempt(function () { image("https://example.test/a.png"); });
attempt(function () { image("notadataurl"); });
attempt(function () { image("data:image/png;base64,abc"); });
attempt(function () { image("data:image/png;base64,AAAAAAAA"); });
attempt(function () { image(""); });
attempt(function () { image(42); });
attempt(function () { image({}); });
attempt(function () { image({ type: "text" }); });
attempt(function () { image({ type: "image", data: "" }); });
return out;
`,
    },
    {
        name: "output-chars",
        code: `text("x".repeat(60)); text("y".repeat(60));`,
        caps: { output_chars: 100 },
    },
    {
        name: "output-items",
        code: `text("a"); text("b"); text("c"); text("d");`,
        caps: { output_items: 3 },
    },
    {
        name: "output-capped-caught",
        code: `try { text("0123456789X"); } catch (error) { } text("after"); return "returned";`,
        caps: { output_chars: 10 },
    },
    {
        // The lockdown, as effects rather than engine-specific error text: a new property on a
        // frozen prototype is silently ignored in sloppy mode, an OVERRIDABLE built-in throws Pi's
        // own TypeError, a global cannot be replaced, and an Error subclass can still set `name`.
        name: "lockdown",
        code: `
var out = {};
try { Array.prototype.toJSON = function () { return 1; }; out.arrayToJSON = typeof Array.prototype.toJSON; }
catch (error) { out.arrayToJSON = error.name; }
try { Object.prototype.toString = function () { return "x"; }; out.objectToString = "assigned"; }
catch (error) { out.objectToString = error.name + ": " + error.message; }
globalThis.Array = 1;
out.array = typeof Array;
class MyError extends Error {
    constructor(message) { super(message); this.name = "MyError"; }
}
var custom = new MyError("x");
out.errorName = custom.name;
out.ownName = Object.prototype.hasOwnProperty.call(custom, "name");
out.frozen = Object.isFrozen(Array.prototype);
return out;
`,
    },
    {
        // A namespaced global is a frozen object behind the same guard as `tools`; the hint is
        // absent, so the message ends with the "Check for a member" sentence.
        name: "namespaced-global",
        globals: [{ name: "models.getModel", spread: true }],
        code: `
var out = {};
try { models.missing; } catch (error) { out.missing = error.name + ": " + error.message; }
out.frozen = Object.isFrozen(models);
out.member = typeof models.getModel;
out.keys = Object.keys(models).join(",");
out.then = "then" in models;
return out;
`,
    },
];

const preludeCasesOut = [];
for (const testCase of preludeCases) {
    const messages = await settleMessages(testCase);
    preludeCasesOut.push({
        name: testCase.name,
        code: testCase.code,
        tools: testCase.tools ?? [],
        globals: testCase.globals ?? [],
        store: testCase.store ?? {},
        ...(testCase.caps ? { caps: testCase.caps } : {}),
        ...summarize(messages),
    });
}

// The two cap messages at Pi's own numbers, which the Zig test re-runs with the default caps.
async function failureOf(testCase) {
    const summary = summarize(await settleMessages(testCase));
    return { code: testCase.code, error: summary.done.error };
}
const storeLimits = {
    value: await failureOf({ name: "store value", code: `store("k", "x".repeat(262143));` }),
    total: await failureOf({
        name: "store total",
        code: `store("k0", "a".repeat(262142)); store("k1", "b".repeat(262142)); store("k2", "c".repeat(262142)); store("k3", "d".repeat(262142));`,
    }),
};
const outputLimits = {
    chars: await failureOf({
        name: "output chars",
        code: `text("x".repeat(16777216)); text("y");`,
    }),
    items: await failureOf({
        name: "output items",
        code: `for (var i = 0; i < 100000; i++) text(""); text("over");`,
    }),
};

// ---------------------------------------------------------------- Pi's checkGlobals

const checkCases = [
    { definitions: [{ name: "a.b.c" }] },
    { definitions: [{ name: "store" }] },
    { definitions: [{ name: "tools.search" }] },
    { definitions: [{ name: "1bad" }] },
    { definitions: [{ name: "a..b" }] },
    { definitions: [{ name: "" }] },
    { definitions: [{ name: "a.b" }, { name: "a.b" }] },
    { definitions: [{ name: "x" }, { name: "x.y" }] },
    { definitions: [{ name: "ok" }, { name: "ns.member" }] },
    { definitions: [{ name: "searchTools", spread: true }, { name: "describeTool", spread: true }] },
];
const checkOut = checkCases.map((testCase) => {
    try {
        host.checkGlobals(testCase.definitions);
        return { definitions: testCase.definitions, error: null };
    } catch (error) {
        return { definitions: testCase.definitions, error: error.message };
    }
});

// ---------------------------------------------------------------- Pi's discovery globals

// The tool definitions the fixture ranks over. Their shape is Pi's ToolDefinition; the names are
// pz's registry names (MCP tools are `mcp__<server>__<tool>`).
const discoveryTools = [
    {
        name: "read_file",
        description: "Read a text file from disk",
        parameters: { type: "object", properties: { path: { type: "string", description: "File path" } }, required: ["path"] },
        outputSchema: { type: "string" },
    },
    {
        name: "mcp__docs__search",
        description: "Search the documentation index",
        parameters: { type: "object", properties: { query: { type: "string", description: "Words to search for" } } },
        namespace: { name: "mcp__docs", description: "Documentation server", instructions: "Prefer search before fetch." },
    },
    {
        name: "mcp__docs__fetch",
        description: "Fetch one documentation page",
        parameters: { type: "object", properties: { slug: { type: "string", description: "Page slug" } } },
        namespace: { name: "mcp__docs", description: "Documentation server", instructions: "Prefer search before fetch." },
    },
    {
        name: "mcp__git__status",
        description: "Show the working tree status",
        parameters: { type: "object", properties: {} },
        namespace: { name: "mcp__git", description: "Git server" },
    },
    {
        name: "mcp__dev-radius__ping",
        description: "Ping the radius service",
        parameters: { type: "object", properties: { host: { type: "string", description: "Host name" } } },
        namespace: { name: "mcp__dev-radius", description: "Radius server" },
    },
];

const samples = new Map(discoveryTools.map((tool) => [tool.name, host.renderToolSample(host.toCodemodeDeclaration(tool))]));
const discoveryOptions = {
    getToolNamespace: (name) => discoveryTools.find((tool) => tool.name === name)?.namespace,
};
const discoveryGlobals = host.createDiscoveryGlobals(discoveryTools, samples, discoveryOptions);
const byName = new Map(discoveryGlobals.map((global) => [global.name, global]));

const discoveryCalls = [
    { global: "searchTools", args: ["documentation"] },
    { global: "searchTools", args: ["docs search", { limit: 1 }] },
    { global: "searchTools", args: ["search", { namespace: "mcp__docs" }] },
    { global: "searchTools", args: ["status", { namespace: "mcp__git" }] },
    { global: "searchTools", args: ["ping", { namespace: "mcp__dev_radius" }] },
    { global: "searchTools", args: ["radius"] },
    { global: "searchTools", args: [""] },
    { global: "searchTools", args: [1] },
    { global: "searchTools", args: ["x", { limit: 0 }] },
    { global: "searchTools", args: ["x", { limit: 1.5 }] },
    { global: "searchTools", args: ["x", { limit: "2" }] },
    { global: "searchTools", args: ["x", { namespace: 5 }] },
    { global: "describeTool", args: ["mcp__docs__search"] },
    { global: "describeTool", args: ["read_file"] },
    { global: "describeTool", args: ["nope"] },
    { global: "describeTool", args: [5] },
    { global: "describeNamespace", args: ["mcp__docs"] },
    { global: "describeNamespace", args: ["mcp__dev_radius"] },
    { global: "describeNamespace", args: ["mcp__git"] },
    { global: "describeNamespace", args: ["nope"] },
    { global: "describeNamespace", args: [5] },
];
const discoveryOut = discoveryCalls.map((call) => {
    const global = byName.get(call.global);
    try {
        const value = global.execute(call.args);
        return { ...call, result: value === undefined ? null : JSON.stringify(value) };
    } catch (error) {
        return { ...call, error: error.message };
    }
});

// ---------------------------------------------------------------- write the fixture

const fixture = {
    source: {
        "pi-codemode/dist/runtime/prelude-source.js": sha256(preludeSource),
        "pi-codemode/dist/runtime/execution.js": sha256(executionJs),
        "pi-codemode/dist/identifier.js": sha256(identifierJs),
        "pi-codemode/dist/declarations.js": sha256(declarationsJs),
        "pi-coding-agent/dist/extensions/tool-search/tool.js": sha256(toolSearchJs),
        "pi-coding-agent/dist/extensions/codemode/execute.js": sha256(executeJs),
        "pi-coding-agent/dist/extensions/codemode/tool.js": sha256(codemodeToolJs),
    },
    caps: DEFAULT_CAPS,
    prelude_body_matches_pi: true,
    prelude_cases: preludeCasesOut,
    store_limits: storeLimits,
    output_limits: outputLimits,
    checks: checkOut,
    discovery: {
        tools: discoveryTools,
        cases: discoveryOut,
    },
};

const fixtureFile = path.join(outDir, "codemode_globals_140.json");
writeFileSync(fixtureFile, `${JSON.stringify(fixture, null, 2)}\n`);
writeFileSync(
    path.join(outDir, "codemode_globals_140.json.provenance.json"),
    `${JSON.stringify(
        {
            fixture: "codemode_globals_140.json",
            generator: "tools/codemode_globals_oracle.mjs",
            pi_version: "1.4.0",
            pi_reference: "ref: Pi 1.4.0 sources under .pi-ref/1.4.0 (see the generator's header for the file list; 427abea in this worktree carries them)",
            notes: [
                "Every expected value is produced by Pi 1.4.0's own code: PRELUDE_SOURCE runs in a node:vm realm with a recording bridge, and checkGlobals/createDiscoveryGlobals are extracted verbatim by line range and evaluated with Pi's toCodemodeIdentifier, renderToolSample, toCodemodeDeclaration, Bm25Ranker and createToolSearchDocument.",
                "Caps in a prelude case replace Pi's interpolated numbers in PRELUDE_SOURCE; at the default caps the source is byte-identical to Pi's evaluated prelude.",
                "Two node:vm adaptations are applied to the prelude for the oracle only (never to src/core/codemode/prelude.js): the context's injected console global is deleted (QuickJS has none), and the lockdown's defineProperty passes the read value back (Node's contextified global proxy drops a data property's value otherwise).",
                "The stack of a fixture error is not recorded: it carries engine frames. Failure cases keep name and message only.",
            ],
            sources: fixture.source,
        },
        null,
        2,
    )}\n`,
);
console.log(`wrote ${fixtureFile}`);
console.log(`prelude cases: ${preludeCasesOut.length}, check cases: ${checkOut.length}, discovery cases: ${discoveryOut.length}`);
