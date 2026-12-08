// Oracle for Pi 1.4.0's codemode result assembly, rendering, truncation and store (work package
// CM-4).
//
// Pi to read:
//   .pi-ref/1.4.0/pi-coding-agent/dist/extensions/codemode/execute.js
//     (ARGS_PREVIEW_CHARS :14, ERROR_PREVIEW_CHARS :15, readCodemodeStore :234-246,
//      DEFAULT_MAX_OUTPUT_TOKENS :248, CHARS_PER_TOKEN :250, valueText :252-256,
//      formatOutput :263-284, joinAdjacentText :290-316, formatCallSummary :317-321,
//      formatError :322-332, spillOutput :334-341, IMAGE_EXTENSIONS :343-348,
//      saveImages :354-383, truncateOutput :389-410, executeCodemode :545-578)
//   .pi-ref/1.4.0/pi-codemode/dist/runtime/execution.js
//     (parseStoreWrites :66-84, parseScriptError :85-96, serializeStore :45-52)
//   .pi-ref/1.4.0/pi-coding-agent/dist/core/tools/truncate.js  (formatSize :26-35)
//   .pi-ref/1.4.0/pi-codemode/dist/source.js                   (parseCodemodeSource)
//
// Usage, from the repository root:
//   mkdir -p /tmp/pi140/pi-codemode/dist/runtime /tmp/pi140/pi-coding-agent/dist/extensions/codemode \
//            /tmp/pi140/pi-coding-agent/dist/core/tools
//   for f in pi-codemode/dist/runtime/execution.js pi-codemode/dist/source.js \
//            pi-coding-agent/dist/extensions/codemode/execute.js \
//            pi-coding-agent/dist/core/tools/truncate.js; do
//       git show integ-1.4:.pi-ref/1.4.0/$f > /tmp/pi140/$f
//   done
//   node tools/codemode_result_oracle.mjs /tmp/pi140 src/test
//
// `<pi-ref-dir>` defaults to `.pi-ref/1.4.0`; `<out-dir>` defaults to `src/test`. The script
// rewrites `codemode_render_140.json` and `codemode_store_140.json` with their `.provenance.json`
// siblings.
//
// How the expected text is produced: the four Pi files are concatenated (import lines dropped, and
// the names those imports would have provided are literal stand-ins) and evaluated as one `data:`
// URL module. Every string in the fixture is Pi's own code:
//  * `formatOutput`, `joinAdjacentText`, `formatCallSummary`, `formatError`, `truncateOutput`,
//    `saveImages`, `valueText`, `formatSize`, `readCodemodeStore`, `parseStoreWrites`,
//    `parseScriptError` are called directly;
//  * the `scripts` section calls the real `executeCodemode` — header, wall time, `Script error:`
//    suffix, truncation, image saving and `isError` included — with two stand-ins only:
//    `CodemodeSandbox`, whose `execute()` returns the case's canned sandbox result and advances a
//    fake clock, and `writeOutputFile`, which returns a deterministic path and records the bytes.
//    Everything else in that call path is Pi's code, including `parseCodemodeSource`, so the
//    `// @options:` line really sets `max_output_tokens`.
//
// The `store` section runs `executeCodemode` with a fake session context so Pi's own
// `readCodemodeStore` + `parseStoreWrites` handle the branch and Pi's own
// `options.appendEntry(CODEMODE_STORE_ENTRY_TYPE, { set, delete })` is what the fixture records,
// serialised the way the session writer would.
import { createHash } from "node:crypto";
import { readFileSync, writeFileSync } from "node:fs";
import path from "node:path";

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

const stripImports = (source) =>
    source
        .split("\n")
        .filter((line) => !line.startsWith("import "))
        .join("\n");

// ---------------------------------------------------------------- Pi's own module

// `performance.now()` is the wall clock `executeCodemode` measures with. The fixture replaces it so
// `Wall time N.N seconds` is deterministic: the stub sandbox advances `__now` by the case's
// `wallMs`.
globalThis.__now = 0;
globalThis.performance = { now: () => globalThis.__now };

const stub = `
globalThis.__files = [];
globalThis.__queue = [];
globalThis.__sandboxCalls = [];
const pushSandboxResult = (value) => globalThis.__queue.push(value);
class CodemodeSandbox {
    constructor(options) {
        this.options = options;
    }
    async execute(code, options) {
        globalThis.__sandboxCalls.push({ code, store: options.store });
        const next = globalThis.__queue.shift();
        if (!next) throw new Error("the fixture ran out of canned sandbox results");
        globalThis.__now += next.wallMs ?? 0;
        return next.result;
    }
    async close() {}
}
const writeOutputFile = async (prefix, extension, data) => {
    const text = typeof data === "string" ? data : null;
    const bytes = text === null ? data.length : Buffer.byteLength(text, "utf8");
    const record = { extension, bytes, text, base64: text === null ? Buffer.from(data).toString("base64") : null };
    globalThis.__files.push(record);
    if (globalThis.__writeFailure) throw new Error(globalThis.__writeFailure);
    return "/tmp/" + prefix + "-" + (globalThis.__files.length - 1) + extension;
};
const toCodemodeIdentifier = (name) => name;
const isWorkerToHostMessage = () => false;
const getCodemodeWorkerSpecifier = () => "/fake/worker.js";
const getQuickJSWasmPath = () => "/fake/qjs.wasm";
const loadQuickJSWasm = () => ({ wasm: "stub" });
const combineUsage = () => undefined;
const CODEMODE_DOCS_PATH = "/pi/docs/codemode.md";
const CODEMODE_STORE_ENTRY_TYPE = "codemode-store";
const getCodemodeCallableTools = (tools) => tools;
const toCodemodeDeclaration = (tool) => tool;
const renderToolSample = (tool) => tool.description ?? "";
const DEFAULT_TOOL_SEARCH_LIMIT = 8;
class Bm25Ranker {
    rank() {
        return [];
    }
}
const createToolSearchDocument = (tool) => tool;
`;

const exported = [
    "parseStoreWrites",
    "parseScriptError",
    "serializeStore",
    "formatOutput",
    "joinAdjacentText",
    "formatCallSummary",
    "formatError",
    "truncateOutput",
    "saveImages",
    "valueText",
    "isStoreEntryData",
    "previewArgs",
    "truncateText",
];
const alreadyExported = ["executeCodemode", "readCodemodeStore", "formatSize", "parseCodemodeSource"];

const moduleSource = [
    stub,
    stripImports(read("pi-codemode/dist/runtime/execution.js")),
    stripImports(read("pi-coding-agent/dist/core/tools/truncate.js")),
    stripImports(read("pi-codemode/dist/source.js")),
    stripImports(read("pi-coding-agent/dist/extensions/codemode/execute.js")),
    `\nexport { ${exported.join(", ")} };\n`,
].join("\n");

let pi;
try {
    pi = await import(`data:text/javascript;base64,${Buffer.from(moduleSource, "utf8").toString("base64")}`);
} catch (error) {
    console.error("evaluating Pi's sources failed:", String(error && error.message).slice(0, 400));
    process.exit(1);
}
for (const name of [...exported, ...alreadyExported]) {
    if (typeof pi[name] !== "function") {
        console.error(`Pi's ${name} is not reachable in the concatenated module`);
        process.exit(1);
    }
}

/// A module-private constant of `execute.js`, read from its source so the fixture pins it.
function constantOf(name, file = "pi-coding-agent/dist/extensions/codemode/execute.js") {
    const match = read(file).match(new RegExp(`const ${name} = ([0-9_]+);`));
    if (!match) {
        console.error(`${file} no longer declares ${name}`);
        process.exit(1);
    }
    return Number(match[1].replaceAll("_", ""));
}

/// Pi's output item shapes (`vm.js:227-235`): `{type:"text", text}`, `{type:"text", text, console:true}`
/// and `{type:"image", data, mimeType}`.
const text = (value, options = {}) => ({ type: "text", text: value, ...(options.console ? { console: true } : {}) });
const image = (data, mimeType) => ({ type: "image", data, mimeType });
/** A console item: what `console.log(...)` produces. */
const consoleItem = (value) => text(value, { console: true });

/// A 1x1 PNG and a 1x1 GIF, as base64 — the two smallest real image payloads.
const PNG_1PX =
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==";
const GIF_1PX = "R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7";

function sha256(value) {
    return createHash("sha256").update(value).digest("hex");
}

// ---------------------------------------------------------------- render cases

const DEFAULT_MAX_OUTPUT_TOKENS = constantOf("DEFAULT_MAX_OUTPUT_TOKENS");
const CHARS_PER_TOKEN = constantOf("CHARS_PER_TOKEN");

const wallTimes = [0, 4, 50, 999, 1234, 1250, 9999, 60000, 99999].map((ms) => ({
    ms,
    // `((now - startedAt) / 1000).toFixed(1)` (`execute.js:567`).
    text: (ms / 1000).toFixed(1),
}));

const sizes = [0, 1, 12, 1023, 1024, 1536, 2048, 1048575, 1048576, 2621440, 10485760].map((bytes) => ({
    bytes,
    text: pi.formatSize(bytes),
}));

const valueTexts = [
    ["string", "hi"],
    ["string-empty", ""],
    ["string-multiline", "a\nb"],
    ["number", 42],
    ["number-float", 1.5],
    ["boolean", true],
    ["null", null],
    ["array", ["a", "b"]],
    ["object", { b: [1, 2], a: "x" }],
    ["integer-keys", { 2: "two", 1: "one", a: 0 }],
].map(([label, value]) => ({ label, value, text: pi.valueText(value) }));

const call = (name, status, extra = {}) => ({ id: `call/${name}`, name, args: "{}", status, durationMs: 3, ...extra });

const callSummaries = [
    ["none", []],
    ["one-ok", [call("read", "ok")]],
    ["two-statuses", [call("read", "ok"), call("bash", "cancelled")]],
    ["failed-call", [call("bash", "error", { error: "exit 1" }), call("read", "ok")]],
    ["running", [call("read", "running")]],
].map(([label, calls]) => ({ label, calls, text: pi.formatCallSummary(calls) }));

const formatErrors = [
    ["script-stack", { kind: "script", name: "TypeError", message: "boom", stack: "TypeError: boom\n    at script:2:3" }, [call("read", "ok")]],
    ["script-no-stack", { kind: "script", name: "RangeError", message: "nope" }, []],
    ["script-no-name", { kind: "script", message: "plain" }, []],
    ["timeout", { kind: "timeout", message: "Execution timed out after 1000 ms" }, [call("bash", "cancelled")]],
    ["aborted", { kind: "aborted", message: "Execution aborted" }, []],
    ["sandbox", { kind: "sandbox", message: "InternalError: out of memory" }, []],
].map(([label, error, calls]) => ({
    label,
    error,
    calls,
    text: pi.formatError({ ok: false, error, output: [], calls }, calls),
}));

const outputs = [
    ["single-text", [text("a")]],
    ["three-texts", [text("a"), text("b"), text("c")]],
    ["console-then-text", [consoleItem("a b"), text("x")]],
    ["text-console-text", [text("x"), consoleItem("c"), text("y")]],
    ["console-only", [consoleItem("a"), consoleItem("b")]],
    ["image-only", [image(PNG_1PX, "image/png")]],
    ["image-between-texts", [text("a"), image(PNG_1PX, "image/png"), text("b")]],
    ["empty-text", [text("")]],
].map(([label, output]) => ({
    label,
    input: output,
    items: pi.formatOutput(output),
    units: pi.formatOutput(output).filter((item) => item.type === "text").length,
}));

const joins = [
    ["two-texts", [text("a"), text("b")]],
    ["text-ends-with-newline", [text("a\n"), text("b")]],
    ["image-breaks", [text("a"), image(PNG_1PX, "image/png"), text("b")]],
    ["empty-item", [text("a"), text(""), text("b")]],
    ["no-items", []],
    ["label-then-image", [text("a"), text("[Image saved to /tmp/x.png (image/png, 70B)]"), image(PNG_1PX, "image/png")]],
    ["three-texts", [text("1"), text("2"), text("3")]],
].map(([label, items]) => ({ label, input: items, joined: pi.joinAdjacentText(items) }));

/// The images section: which write fails, if any.
async function imageCase(label, items, options = {}) {
    globalThis.__files = [];
    globalThis.__writeFailure = options.writeFailure ?? null;
    try {
        const saved = await pi.saveImages(items);
        return {
            label,
            input: items,
            writeFailure: options.writeFailure ?? null,
            saved,
            files: globalThis.__files,
        };
    } catch (error) {
        return {
            label,
            input: items,
            writeFailure: options.writeFailure ?? null,
            error: error instanceof Error ? error.message : String(error),
            files: globalThis.__files,
        };
    } finally {
        globalThis.__writeFailure = null;
    }
}

const images = [
    await imageCase("one-png", [image(PNG_1PX, "image/png")]),
    await imageCase("two-mime-types", [image(PNG_1PX, "image/png"), image(GIF_1PX, "image/gif")]),
    await imageCase("same-image-twice", [image(PNG_1PX, "image/png"), text("between"), image(PNG_1PX, "image/png")]),
    await imageCase("write-fails", [image(PNG_1PX, "image/png")], { writeFailure: "no space left on device" }),
    await imageCase("unknown-mime-type", [image(PNG_1PX, "image/x-icon")]),
    await imageCase("no-images", [text("a")]),
];

async function truncationCase(label, items, maxTokens) {
    globalThis.__files = [];
    globalThis.__writeFailure = null;
    const result = await pi.truncateOutput(items, maxTokens);
    return {
        label,
        input: items,
        maxTokens,
        items: result.items,
        fullOutputPath: result.fullOutputPath ?? null,
        files: globalThis.__files,
    };
}

const long = "x".repeat(200);
const numbered = Array.from({ length: 40 }, (_, index) => `line ${index}`).join("\n");
const truncations = [
    await truncationCase("under-budget", [text("short")], 10),
    await truncationCase("no-text", [image(PNG_1PX, "image/png")], 1),
    await truncationCase("over-budget", [text(long)], 20),
    await truncationCase("exactly-at-budget", [text("x".repeat(80))], 20),
    await truncationCase("one-over-budget", [text("x".repeat(81))], 20),
    await truncationCase("zero-budget", [text("abc")], 0),
    await truncationCase("two-items-join", [text("a".repeat(100)), text("b".repeat(100))], 20),
    await truncationCase("multiline", [text(numbered)], 20),
    await truncationCase("images-move-after-the-text", [text(long), image(PNG_1PX, "image/png")], 20),
    await truncationCase("console-kept-in-the-text", [text(long), consoleItem("log line")], 20),
];

async function truncationFailureCase() {
    globalThis.__files = [];
    globalThis.__writeFailure = "the disk is full";
    try {
        const result = await pi.truncateOutput([text(long)], 20);
        return {
            label: "spill-fails",
            input: [text(long)],
            maxTokens: 20,
            items: result.items,
            fullOutputPath: result.fullOutputPath ?? null,
            files: globalThis.__files,
        };
    } finally {
        globalThis.__writeFailure = null;
    }
}
truncations.push(await truncationFailureCase());

// ---------------------------------------------------------------- whole scripts

/// Run Pie's `executeCodemode` over a canned sandbox result.
async function scriptCase(label, options) {
    globalThis.__now = 0;
    globalThis.__files = [];
    globalThis.__writeFailure = options.writeFailure ?? null;
    globalThis.__sandboxCalls = [];
    globalThis.__queue.push({ wallMs: options.wallMs ?? 0, result: options.result });
    const content = [];
    const result = await pi.executeCodemode(
        "call-1",
        { code: options.code ?? "text('hello')" },
        undefined,
        undefined,
        options.ctx ?? null,
        {
            ...(options.appendEntry ? { appendEntry: options.appendEntry } : {}),
        },
    );
    content.push(...result.content);
    globalThis.__writeFailure = null;
    return {
        label,
        code: options.code ?? "text('hello')",
        wallMs: options.wallMs ?? 0,
        // What `parseCodemodeSource` hands `truncateOutput`; the executor (CM-7) parses the line.
        maxOutputTokens: pi.parseCodemodeSource(options.code ?? "text('hello')").options.maxOutputTokens ?? null,
        result: options.result,
        // The JSON text the prelude's `done(value)` carried: `JSON.stringify(returnValue)`.
        valueJson: options.result.value === undefined ? null : JSON.stringify(options.result.value),
        content,
        fullOutputPath: result.details.fullOutputPath ?? null,
        isError: result.isError === true,
        calls: result.details.calls,
        files: globalThis.__files,
        writeFailure: options.writeFailure ?? null,
    };
}

const done = (output, value, calls) => ({
    ok: true,
    value,
    output,
    calls: calls ?? [],
    storeWrites: { set: {}, delete: [] },
});
const failed = (error, output) => ({ ok: false, error, output, calls: [] });

const scripts = [
    await scriptCase("completed-single-text", { wallMs: 1234, result: done([text("hello")], undefined) }),
    await scriptCase("completed-no-output", { wallMs: 0, result: done([], undefined) }),
    await scriptCase("completed-three-texts", { wallMs: 1, result: done([text("a"), text("b"), text("c")], undefined) }),
    await scriptCase("completed-console-and-text", { wallMs: 20, result: done([consoleItem("a b"), text("x")], undefined) }),
    await scriptCase("completed-returned-object", { wallMs: 34, result: done([], { b: [1, 2], a: "x" }) }),
    await scriptCase("completed-returned-string", { wallMs: 34, result: done([], "hi") }),
    await scriptCase("completed-returned-null", { wallMs: 34, result: done([], null) }),
    await scriptCase("completed-image", { wallMs: 12, result: done([image(PNG_1PX, "image/png")], undefined) }),
    await scriptCase("completed-same-image-twice", {
        wallMs: 12,
        result: done([image(PNG_1PX, "image/png"), image(PNG_1PX, "image/png")], undefined),
    }),
    await scriptCase("failed-with-output", {
        wallMs: 4321,
        result: failed(
            { kind: "script", name: "Error", message: "boom", stack: "Error: boom\n    at script:1:7" },
            [text("partial")],
        ),
    }),
    await scriptCase("failed-timeout", {
        wallMs: 60000,
        result: failed({ kind: "timeout", message: "Execution timed out after 1000 ms" }, []),
    }),
    await scriptCase("failed-aborted", {
        wallMs: 100,
        result: failed({ kind: "aborted", message: "Execution aborted" }, []),
    }),
    await scriptCase("failed-sandbox", {
        wallMs: 100,
        result: failed({ kind: "sandbox", message: "InternalError: out of memory" }, [text("before")]),
    }),
    await scriptCase("failed-bridge", {
        wallMs: 100,
        result: failed({ kind: "sandbox", message: "Sandbox bridge broken: output is not valid JSON." }, []),
    }),
    await scriptCase("truncated", {
        wallMs: 250,
        code: "// @options: {\"max_output_tokens\": 20}\ntext('x'.repeat(200))",
        result: done([text(long)], undefined),
    }),
    await scriptCase("truncated-with-image", {
        wallMs: 250,
        code: "// @options: {\"max_output_tokens\": 20}\ntext('x'.repeat(200))",
        result: done([text(long), image(PNG_1PX, "image/png")], undefined),
    }),
    await scriptCase("spill-fails", {
        wallMs: 250,
        code: "// @options: {\"max_output_tokens\": 20}\ntext('x'.repeat(200))",
        writeFailure: "the disk is full",
        result: done([text(long)], undefined),
    }),
    await scriptCase("image-write-fails", {
        wallMs: 5,
        writeFailure: "no space left on device",
        result: done([image(PNG_1PX, "image/png")], undefined),
    }),
    await scriptCase("console-trailing", {
        wallMs: 7,
        result: done([text("a"), consoleItem("1"), consoleItem("2")], undefined),
    }),
    await scriptCase("value-and-console", {
        wallMs: 7,
        result: done([consoleItem("c")], { ok: true }),
    }),
    await scriptCase("empty-script-output", { wallMs: 0, result: done([], undefined) }),
    await scriptCase("default-budget-keeps-short-text", { wallMs: 3, result: done([text("y".repeat(100))], undefined) }),
];

// ---------------------------------------------------------------- store cases

/// `parseStoreWrites` over a bridge payload, or the message it throws.
function writesCase(label, json) {
    try {
        return { label, json, writes: pi.parseStoreWrites(json) };
    } catch (error) {
        return { label, json, error: error instanceof Error ? error.message : String(error) };
    }
}

const writes = [
    writesCase("set-and-delete", '[[\"a\",\"1\"],[\"b\"],[\"a\",\"2\"]]'),
    writesCase("delete-only", '[[\"gone\"]]'),
    writesCase("set-object", '[[\"obj\",\"{\\\\\"b\\\\\":[1,2],\\\\\"a\\\\\":\\\\\"x\\\\\"}\"]]'.replaceAll("\\\\\"", "\\\"")),
    writesCase("empty", "[]"),
    writesCase("not-json", "{"),
    writesCase("not-an-array", '{"a":1}'),
    writesCase("malformed-entry", '[["a","1",3]]'),
    writesCase("malformed-key", "[[1,\"1\"]]"),
    writesCase("malformed-value", '[["a",{"b":1}]]'),
    writesCase("value-not-json", '[["a","{"]]'),
];

function parseErrorCase(label, json) {
    try {
        return { label, json, failure: pi.parseScriptError(json) };
    } catch (error) {
        return { label, json, error: error instanceof Error ? error.message : String(error) };
    }
}

const scriptErrors = [
    parseErrorCase("with-stack", '{"name":"TypeError","message":"boom","stack":"TypeError: boom\\n    at script:1:1"}'),
    parseErrorCase("without-stack", '{"name":"Error","message":"plain"}'),
    parseErrorCase("without-name", '{"message":"plain"}'),
    parseErrorCase("not-json", "{"),
    parseErrorCase("not-an-object", "[]"),
    parseErrorCase("missing-message", '{"name":"Error"}'),
    parseErrorCase("bad-name", '{"name":1,"message":"x"}'),
];

/// A branch entry as the session holds it: a custom entry with a `data` object.
const entry = (data) => ({ type: "custom", customType: "codemode-store", data });
const otherEntry = { type: "message", data: { role: "user" } };

const replays = [
    ["empty", []],
    ["root-set", [entry({ set: { a: "1" }, delete: [] })]],
    ["branch-order", [entry({ set: { a: "1", b: "2" }, delete: [] }), entry({ set: { c: "3" }, delete: ["a"] })]],
    ["delete-then-set", [entry({ set: { a: "1" }, delete: [] }), entry({ set: { a: "9" }, delete: ["a"] })]],
    ["ignores-other-entries", [otherEntry, entry({ set: { a: "1" }, delete: [] })]],
    ["skips-malformed", [entry({ set: "nope", delete: [] }), entry({ set: { a: "1" }, delete: [] })]],
    ["skips-malformed-delete", [entry({ set: { a: "1" }, delete: [1] }), entry({ set: { b: "2" }, delete: [] })]],
    ["object-values-are-restringified", [entry({ set: { obj: { b: [1, 2], a: "x" } }, delete: [] })]],
    ["integer-keys", [entry({ set: { 2: "two", 1: "one" }, delete: [] })]],
].map(([label, branch]) => ({
    label,
    branch,
    store: pi.serializeStore(pi.readCodemodeStore(branch)),
}));

/// The store an `executeCodemode` call starts with and the entry it appends.
async function storeScriptCase(label, branch, writesJson) {
    const appended = [];
    const result = await scriptCase(label, {
        wallMs: 1,
        code: "store('a', 1)",
        ctx: {
            tools: [],
            sessionManager: { getBranch: () => branch },
            executeTool: async () => {
                throw new Error("the fixture's scripts call no tools");
            },
        },
        appendEntry: (customType, data) => appended.push({ customType, data: JSON.stringify(data) }),
        result: {
            ok: true,
            value: undefined,
            output: [],
            calls: [],
            storeWrites: writesJson === undefined ? { set: {}, delete: [] } : pi.parseStoreWrites(writesJson),
        },
    });
    return {
        label,
        branch,
        writesJson: writesJson ?? null,
        appendEntry: appended.length === 1 ? appended[0] : null,
        content: result.content,
    };
}

const storeScripts = [
    await storeScriptCase("no-writes", [entry({ set: { a: "1" }, delete: [] })]),
    await storeScriptCase("append-one-entry", [entry({ set: { a: "1" }, delete: [] })], '[[\"a\",\"2\"],[\"old\"]]'),
    await storeScriptCase("delete-everything", [], '[[\"a\"]]'),
    await storeScriptCase("integer-keys", [], '[[\"2\",\"\\\"two\\\"\"],[\"1\",\"\\\"one\\\"\"]]'),
    await storeScriptCase("object-value", [], '[[\"obj\",\"{\\\\\"b\\\\\":[1,2],\\\\\"a\\\\\":\\\\\"x\\\\\"}\"]]'.replaceAll("\\\\\"", "\\\"")),
    await storeScriptCase("repeated-key", [], '[[\"a\",\"1\"],[\"a\",\"2\"]]'),
];

// ---------------------------------------------------------------- the fixtures

const renderFixture = {
    schema: "pi140-codemode-render-v1",
    constants: { defaultMaxOutputTokens: DEFAULT_MAX_OUTPUT_TOKENS, charsPerToken: CHARS_PER_TOKEN },
    wallTimes,
    sizes,
    valueTexts,
    callSummaries,
    formatErrors,
    scriptErrors,
    outputs,
    joins,
    images,
    truncations,
    scripts,
};

const storeFixture = {
    schema: "pi140-codemode-store-v1",
    entryType: "codemode-store",
    writes,
    replays,
    storeScripts,
};

const files = [
    ["codemode_render_140.json", renderFixture, "pi140-codemode-render-provenance-v1"],
    ["codemode_store_140.json", storeFixture, "pi140-codemode-store-provenance-v1"],
];

const normalization =
    "every expected string is Pi's own code: formatOutput, joinAdjacentText, formatCallSummary, formatError, truncateOutput, saveImages, valueText, formatSize, readCodemodeStore, parseStoreWrites and parseScriptError are called directly, and the scripts section calls the real executeCodemode with only CodemodeSandbox (a canned result plus a fake clock) and writeOutputFile (deterministic paths) as stand-ins";
const sourceSha256 = {
    "pi-coding-agent/dist/core/tools/truncate.js": sha256(read("pi-coding-agent/dist/core/tools/truncate.js")),
    "pi-coding-agent/dist/extensions/codemode/execute.js": sha256(
        read("pi-coding-agent/dist/extensions/codemode/execute.js"),
    ),
    "pi-codemode/dist/runtime/execution.js": sha256(read("pi-codemode/dist/runtime/execution.js")),
    "pi-codemode/dist/source.js": sha256(read("pi-codemode/dist/source.js")),
};

for (const [fixtureName, fixture, provenanceSchema] of files) {
    const fixtureText = `${JSON.stringify(fixture, null, 2)}\n`;
    writeFileSync(path.join(outDir, fixtureName), fixtureText);
    const provenance = {
        schema: provenanceSchema,
        fixture: fixtureName,
        fixtureSha256: sha256(fixtureText),
        generator: "node tools/codemode_result_oracle.mjs <pi-ref-dir> <out-dir>",
        generatorSha256: sha256(readFileSync(new URL(import.meta.url), "utf8")),
        normalization,
        packages: { "pi-coding-agent": "1.4.0", "pi-codemode": "1.4.0" },
        sourceSha256,
    };
    writeFileSync(path.join(outDir, `${fixtureName}.provenance.json`), `${JSON.stringify(provenance, null, 2)}\n`);
    console.error(`wrote ${path.join(outDir, fixtureName)}`);
}
