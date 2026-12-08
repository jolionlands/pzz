// Oracle for Pi 1.4.0's TypeScript declaration renderer (work package CM-3).
//
// Pi to read:
//   .pi-ref/1.4.0/pi-codemode/dist/identifier.js   (toCodemodeIdentifier :5-12)
//   .pi-ref/1.4.0/pi-codemode/dist/declarations.js (DEFAULT_INPUT_SCHEMA_MAX_CHARS :6,
//     MAX_REF_EXPANSIONS :8, TAG_KEYWORDS/LOWER_BOUNDS/UPPER_BOUNDS :10-24, MAX_TAG_CHARS :25,
//     LINE_TERMINATORS :28, renderToolSignature :64-69, renderToolSample :74-77,
//     renderToolOutputType :79-81, propertyKey/union :99-107, schemaToType :116-123,
//     resolveRef :124-140, toType :141-206, arrayType :207-219, constraintTags :220-278,
//     objectType :279-319)
//
// Usage, from the repository root:
//   mkdir -p /tmp/pi140/pi-codemode/dist
//   git show integ-1.4:.pi-ref/1.4.0/pi-codemode/dist/identifier.js \
//       > /tmp/pi140/pi-codemode/dist/identifier.js
//   git show integ-1.4:.pi-ref/1.4.0/pi-codemode/dist/declarations.js \
//       > /tmp/pi140/pi-codemode/dist/declarations.js
//   node tools/codemode_decl_oracle.mjs /tmp/pi140 src/test
//
// `<pi-ref-dir>` defaults to `.pi-ref/1.4.0`, the path a checkout of Pi's shipped sources has.
// `<out-dir>` defaults to `src/test`. The script rewrites `codemode_decl_140.json` and its
// `.provenance.json` sibling there.
//
// How the expected text is produced: the two `pi-codemode` files are taken verbatim (only
// `declarations.js`'s import of the identifier helper and its re-export are dropped, because the
// concatenation already defines the helper) and imported as a `data:` URL module, so every string
// in the fixture is `toCodemodeIdentifier`, `schemaToType`, `renderToolSignature`,
// `renderToolSample` or `renderToolOutputType` as shipped. Nothing in this file re-implements the
// renderer; the schemas below are only inputs.
//
// The `piDefs` section renders the argument and output schemas `src/core/tools/pi_defs.zig` carries
// (Pi 1.4.0's own tool definitions), read from that file here so the fixture stays in sync with it.
// `mcpEcho` is the `echo` tool of the MCP mock server (`src/test/mcp_mock_server.zig:25`).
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

// ---------------------------------------------------------------- Pi's own module

const identifier = read("pi-codemode/dist/identifier.js");
const declarationsFile = read("pi-codemode/dist/declarations.js");
const declarations = declarationsFile
    .replace(/^import \{ toCodemodeIdentifier \} from "\.\/identifier\.js";\n/m, "")
    .replace(/^export \{ toCodemodeIdentifier \};\n/m, "");
const moduleSource = [identifier, declarations].join("\n");
const pi = await import(`data:text/javascript;base64,${Buffer.from(moduleSource, "utf8").toString("base64")}`);

/// A private constant of `declarations.js`, read from its source so the fixture pins it.
function constantOf(name) {
    const match = declarations.match(new RegExp(`const ${name} = ([0-9_]+);`));
    if (!match) {
        console.error(`declarations.js no longer declares ${name}`);
        process.exit(1);
    }
    return Number(match[1].replaceAll("_", ""));
}

// ---------------------------------------------------------------- helpers

/// UTF-16 code units, which is what every `String.length` check in Pi counts.
const units = (text) => text.length;

function typeCase(group, label, schema, maxChars) {
    const options = maxChars === undefined ? {} : { maxChars };
    return {
        group,
        label,
        schema,
        maxChars: maxChars ?? null,
        type: pi.schemaToType(schema, options),
        // The same schema with no budget, so the test can see the tagged render the budget cut.
        unlimitedType: pi.schemaToType(schema),
        units: units(pi.schemaToType(schema, options)),
    };
}

/// A `$ref` chain of `length` links ending in a string, as `toType` walks it.
function refChain(length) {
    const $defs = { end: { type: "string" } };
    let previous = "#/$defs/end";
    for (let i = 0; i < length; i++) {
        $defs[`r${i}`] = { $ref: previous };
        previous = `#/$defs/r${i}`;
    }
    return { $ref: previous, $defs };
}

const types = [
    // --- scalars and the boolean schemas
    typeCase("strings", "string", { type: "string" }),
    typeCase("strings", "number", { type: "number" }),
    typeCase("strings", "integer", { type: "integer" }),
    typeCase("strings", "boolean", { type: "boolean" }),
    typeCase("strings", "null", { type: "null" }),
    typeCase("strings", "true-schema", true),
    typeCase("strings", "false-schema", false),
    typeCase("strings", "empty-schema", {}),
    typeCase("strings", "unknown-type", { type: "tuple" }),
    typeCase("strings", "type-union", { type: ["string", "null"] }),
    typeCase("strings", "type-union-deduped", { type: ["integer", "number"] }),
    typeCase("strings", "type-union-with-object", { type: ["object", "null"], properties: { a: { type: "string" } }, required: ["a"] }),
    // --- objects
    typeCase("objects", "sorted-required", {
        type: "object",
        required: ["b", "a"],
        properties: { b: { type: "number" }, a: { type: "string" } },
    }),
    typeCase("objects", "all-optional", { type: "object", properties: { a: { type: "string" }, b: { type: "number" } } }),
    typeCase("objects", "no-properties", { type: "object" }),
    typeCase("objects", "additional-properties-schema", { type: "object", additionalProperties: { type: "string" } }),
    typeCase("objects", "additional-properties-true", { type: "object", additionalProperties: true }),
    typeCase("objects", "additional-properties-false", { type: "object", additionalProperties: false }),
    typeCase("objects", "additional-with-members", {
        type: "object",
        required: ["a"],
        properties: { a: { type: "string" } },
        additionalProperties: { type: "number" },
    }),
    typeCase("objects", "implicit-object", { properties: { a: { type: "string" } } }),
    typeCase("objects", "quoted-keys", {
        type: "object",
        required: ["ok", "a-b"],
        properties: { ok: { type: "string" }, "a-b": { type: "number" }, "1x": { type: "boolean" } },
    }),
    typeCase("objects", "nested", {
        type: "object",
        required: ["outer"],
        properties: { outer: { type: "array", items: { type: "object", properties: { inner: { type: "string" } } } } },
    }),
    // --- arrays and tuples
    typeCase("arrays", "items", { type: "array", items: { type: "string" } }),
    typeCase("arrays", "items-object", { type: "array", items: { type: "object", properties: { a: { type: "string" } } } }),
    typeCase("arrays", "no-items", { type: "array" }),
    typeCase("arrays", "prefix-items", { type: "array", prefixItems: [{ type: "string" }, { type: "number" }] }),
    typeCase("arrays", "items-tuple", { type: "array", items: [{ type: "string" }, { type: "number" }] }),
    typeCase("arrays", "prefix-items-with-rest", { type: "array", prefixItems: [{ type: "string" }], items: { type: "number" } }),
    typeCase("arrays", "implicit-array", { items: { type: "string" } }),
    // --- enum, const, unions, intersections
    typeCase("unions", "enum-mixed", { enum: ["a", 1, null, true] }),
    typeCase("unions", "enum-duplicate", { enum: ["a", "a", 2] }),
    typeCase("unions", "enum-empty", { enum: [] }),
    typeCase("unions", "const-string", { const: "x" }),
    typeCase("unions", "const-object", { const: { b: 1, a: [2] } }),
    typeCase("unions", "any-of-duplicate", { anyOf: [{ type: "string" }, { type: "string" }] }),
    typeCase("unions", "any-of-with-true", { anyOf: [{ type: "string" }, true] }),
    typeCase("unions", "any-of-empty", { anyOf: [] }),
    typeCase("unions", "one-of", { oneOf: [{ type: "string" }, { type: "null" }] }),
    typeCase("unions", "all-of-objects", {
        allOf: [
            { type: "object", properties: { a: { type: "string" } } },
            { type: "object", properties: { b: { type: "number" } } },
        ],
    }),
    typeCase("unions", "all-of-parenthesises-unions", {
        allOf: [{ type: "string" }, { anyOf: [{ type: "null" }, { type: "boolean" }] }],
    }),
    typeCase("unions", "all-of-unknown-parts", { allOf: [{ not: {} }, { minLength: 1 }] }),
    typeCase("unions", "any-of-before-type", { type: "string", anyOf: [{ type: "number" }] }),
    // --- $ref
    typeCase("refs", "local-defs", { $ref: "#/$defs/x", $defs: { x: { type: "string" } } }),
    typeCase("refs", "local-definitions", { $ref: "#/definitions/x", definitions: { x: { type: "boolean" } } }),
    typeCase("refs", "root", { $ref: "#" }),
    typeCase("refs", "slash-escape", { $ref: "#/$defs/a~1b", $defs: { "a/b": { type: "string" } } }),
    typeCase("refs", "tilde-escape", { $ref: "#/$defs/t~0t", $defs: { "t~t": { type: "number" } } }),
    typeCase("refs", "percent-escape", { $ref: "#/$defs/sp%20ace", $defs: { "sp ace": { type: "string" } } }),
    typeCase("refs", "missing", { $ref: "#/$defs/nope" }),
    typeCase("refs", "remote", { $ref: "https://example.com/schema.json#/x" }),
    typeCase("refs", "through-property", {
        type: "object",
        required: ["filter"],
        properties: { filter: { $ref: "#/$defs/Filter" }, tags: { type: "array", items: { type: "string" } } },
        $defs: { Filter: { type: "object", required: ["tags"], properties: { tags: { type: "array", items: { type: "string" } } } } },
    }),
    typeCase("refs", "recursive", { type: "object", properties: { me: { $ref: "#" } } }),
    // `MAX_REF_EXPANSIONS` is 32: a chain of `n` links costs `n + 1` expansions, so 31 links
    // resolve and 32 fall back to `unknown`.
    typeCase("refs", "chain-30", refChain(30)),
    typeCase("refs", "chain-31", refChain(31)),
    typeCase("refs", "chain-32", refChain(32)),
    typeCase("refs", "self-recursive-def", {
        type: "object",
        properties: { node: { $ref: "#/$defs/Node" } },
        $defs: {
            Node: { type: "object", properties: { value: { type: "string" }, next: { $ref: "#/$defs/Node" } } },
        },
    }),
    // --- descriptions and constraint tags
    typeCase("tags", "integer-tags", {
        type: "object",
        required: ["count"],
        properties: { count: { type: "integer", minimum: 1, default: 20, description: "How many" } },
    }),
    typeCase("tags", "description-only", {
        type: "object",
        properties: { name: { type: "string", description: "The name" }, size: { type: "number" } },
    }),
    typeCase("tags", "multi-line-description", {
        type: "object",
        properties: { a: { type: "string", description: "  first line \n second line \n\n  " } },
    }),
    typeCase("tags", "draft-04-exclusive", {
        type: "object",
        properties: { a: { type: "integer", minimum: 0, exclusiveMinimum: true, maximum: 10, exclusiveMaximum: true } },
    }),
    typeCase("tags", "nullable-branch", {
        type: "object",
        properties: { a: { anyOf: [{ type: "integer", minimum: 1, maximum: 9 }, { type: "null" }] } },
    }),
    typeCase("tags", "string-keywords", {
        type: "object",
        properties: {
            a: { type: "string", minLength: 1, maxLength: 10, pattern: "^[a-z]+$", format: "date" },
            b: { type: "array", items: { type: "string" }, minItems: 1, maxItems: 3, uniqueItems: true },
            c: { type: "number", multipleOf: 2 },
        },
    }),
    typeCase("tags", "annotations", {
        type: "object",
        properties: { a: { type: "string", default: "x", deprecated: true } },
    }),
    typeCase("tags", "bounds-merge", {
        // One non-null variant: its bounds apply together with the property's, so the tightest
        // lower bound wins.
        type: "object",
        properties: { a: { type: "integer", minimum: 1, anyOf: [{ type: "integer", minimum: 5 }] } },
    }),
    typeCase("tags", "upper-bounds-merge", {
        type: "object",
        properties: { a: { type: "number", maximum: 100, anyOf: [{ type: "number", maximum: 50 }] } },
    }),
    typeCase("tags", "two-variants-do-not-merge", {
        type: "object",
        properties: { a: { anyOf: [{ type: "number", minimum: 1 }, { type: "number", minimum: 5 }] } },
    }),
    typeCase("tags", "line-terminator-in-tag", {
        type: "object",
        properties: { a: { type: "string", pattern: "a\nb\u2028c" } },
    }),
    typeCase("tags", "long-tag-dropped", {
        type: "object",
        properties: { a: { type: "string", format: "x".repeat(73) } },
    }),
    typeCase("tags", "long-default-dropped", {
        type: "object",
        properties: { a: { type: "string", default: "y".repeat(90) } },
    }),
    typeCase("tags", "tag-at-the-limit", {
        type: "object",
        properties: { a: { type: "string", format: "z".repeat(72) } },
    }),
    typeCase("tags", "one-tag-of-two-dropped", {
        type: "object",
        properties: { a: { type: "string", format: "z".repeat(72), pattern: "p".repeat(73) } },
    }),
    typeCase("tags", "description-and-tags-long", {
        type: "object",
        properties: { a: { type: "integer", description: "A number", minimum: 1 } },
    }),
    // --- the character budget
    typeCase("budget", "under-the-default", { type: "object", properties: { a: { type: "string" } } }, 16_000),
    // `maxChars` is `String.length` (UTF-16 units) of the rendered type.
    typeCase("budget", "tags-dropped", {
        type: "object",
        properties: { a: { type: "integer", minimum: 123456789, maximum: 987654321 } },
    }, 60),
    typeCase("budget", "comments-remain", {
        type: "object",
        properties: { a: { type: "integer", description: "A number", minimum: 123456789, maximum: 987654321 } },
    }, 80),
    typeCase("budget", "still-too-long", {
        type: "object",
        properties: { a: { type: "integer", description: "A number", minimum: 1 } },
    }, 5),
    typeCase("budget", "zero", { type: "string" }, 0),
    typeCase("budget", "exactly-at-the-limit", { type: "string" }, 6),
];

const outputTypes = [
    { label: "undefined", schema: null, type: pi.renderToolOutputType(undefined) },
    { label: "string", schema: { type: "string" }, type: pi.renderToolOutputType({ type: "string" }) },
    {
        label: "object-with-description",
        schema: {
            type: "object",
            required: ["output"],
            properties: { output: { type: "string", description: "Combined stdout and stderr" } },
        },
        type: pi.renderToolOutputType({
            type: "object",
            required: ["output"],
            properties: { output: { type: "string", description: "Combined stdout and stderr" } },
        }),
    },
    {
        // `renderToolOutputType` passes no `maxChars`, so a long output schema keeps its tags.
        label: "long-object-keeps-tags",
        schema: {
            type: "object",
            properties: {
                a: { type: "string", description: "d".repeat(40), minimum: 1, maxLength: 99 },
                b: { type: "string", description: "e".repeat(40), minimum: 2, maxLength: 98 },
            },
        },
        type: pi.renderToolOutputType({
            type: "object",
            properties: {
                a: { type: "string", description: "d".repeat(40), minimum: 1, maxLength: 99 },
                b: { type: "string", description: "e".repeat(40), minimum: 2, maxLength: 98 },
            },
        }),
    },
];

const signatures = [
    {
        label: "plain",
        name: "read",
        inputSchema: { type: "object", required: ["path"], properties: { path: { type: "string" } } },
        outputSchema: { type: "string" },
        inputMaxChars: null,
    },
    {
        label: "identifier",
        name: "mcp__docs__search",
        inputSchema: { type: "object", properties: { q: { type: "string" } } },
        outputSchema: { type: "object", properties: { total: { type: "number" } } },
        inputMaxChars: null,
    },
    {
        label: "no-input-schema",
        name: "noargs",
        inputSchema: null,
        outputSchema: { type: "string" },
        inputMaxChars: null,
    },
    {
        label: "no-output-schema",
        name: "noresult",
        inputSchema: { type: "string" },
        outputSchema: null,
        inputMaxChars: null,
    },
    {
        label: "custom-input-max",
        name: "cut",
        inputSchema: {
            type: "object",
            properties: { a: { type: "integer", description: "A number", minimum: 1 } },
        },
        outputSchema: { type: "string" },
        inputMaxChars: 10,
    },
].map((entry) => ({
    ...entry,
    inputMaxChars: entry.inputMaxChars ?? null,
    signature: pi.renderToolSignature(
        {
            name: entry.name,
            inputSchema: entry.inputSchema === null ? undefined : entry.inputSchema,
            outputSchema: entry.outputSchema === null ? undefined : entry.outputSchema,
        },
        entry.inputMaxChars === null ? {} : { inputMaxChars: entry.inputMaxChars },
    ),
}));

const samples = [
    {
        label: "trimmed-description",
        name: "read",
        description: "  Read a file.  \n",
        inputSchema: { type: "object", required: ["path"], properties: { path: { type: "string" } } },
        outputSchema: { type: "string" },
    },
    {
        label: "no-description",
        name: "bare",
        description: null,
        inputSchema: { type: "object" },
        outputSchema: null,
    },
    {
        label: "identifier-and-union",
        name: "my-tool",
        description: "A tool with punctuation in its name.",
        inputSchema: { type: "object", properties: { a: { enum: ["x", "y"] } } },
        outputSchema: { anyOf: [{ type: "string" }, { type: "number" }] },
    },
].map((entry) => ({
    ...entry,
    sample: pi.renderToolSample({
        name: entry.name,
        description: entry.description === null ? undefined : entry.description,
        inputSchema: entry.inputSchema,
        outputSchema: entry.outputSchema === null ? undefined : entry.outputSchema,
    }),
}));

// ---------------------------------------------------------------- pi_defs.zig

/// The `\\`-literal blocks of a Zig source, keyed by the `const` name they are assigned to.
function zigLiterals(source) {
    const constants = new Map();
    const byName = [...source.matchAll(/const ([a-z0-9_]+) =\n((?:[ \t]*\\\\[^\n]*\n)+)/g)];
    for (const [, name, block] of byName) constants.set(name, zigBlock(block));
    return constants;
}

function zigBlock(block) {
    return block
        .split("\n")
        .filter((line) => line.trim() !== "")
        .map((line) => line.replace(/^[ \t]*\\\\/, ""))
        .join("\n");
}

/// Pi 1.4.0's tool definitions as `pi_defs.zig` holds them: `name`, `parameters` and
/// `output_schema_json` (a literal or the name of one).
function piDefs(repoRoot) {
    const source = readFileSync(path.join(repoRoot, "src/core/tools/pi_defs.zig"), "utf8");
    const constants = zigLiterals(source);
    const all = source.slice(source.indexOf("pub const all = [_]Def{"));
    const defs = [];
    for (const chunk of all.split(/^    \.\{$/m).slice(1)) {
        const name = chunk.match(/\.name = "([^"]*)"/);
        if (!name) continue;
        const parameters = chunk.match(/\.parameters =\n((?:[ \t]*\\\\[^\n]*\n)+)/);
        const output = chunk.match(/\.output_schema_json = ([a-z0-9_]+|\n(?:[ \t]*\\\\[^\n]*\n)+),/);
        let outputSchema = null;
        if (output) {
            outputSchema = output[1].startsWith("\n") ? zigBlock(output[1].slice(1)) : constants.get(output[1]) ?? null;
        }
        const parametersJson = parameters ? zigBlock(parameters[1]) : null;
        defs.push({
            name: name[1],
            parameters: parametersJson === null ? null : JSON.parse(parametersJson),
            outputSchema: outputSchema === null ? null : JSON.parse(outputSchema),
        });
    }
    return defs;
}

const defs = piDefs(process.cwd()).map((def) => ({
    name: def.name,
    parameters: def.parameters,
    outputSchema: def.outputSchema,
    parametersType: def.parameters === null ? null : pi.schemaToType(def.parameters, { maxChars: pi.DEFAULT_INPUT_SCHEMA_MAX_CHARS }),
    outputType: pi.renderToolOutputType(def.outputSchema === null ? undefined : def.outputSchema),
}));

// The `echo` tool the MCP mock server exposes (`src/test/mcp_mock_server.zig:25`).
const mcpEcho = { type: "object" };

// ---------------------------------------------------------------- the fixture

const identifiers = [
    "read",
    "mcp__docs__search",
    "my-tool",
    "2fa",
    "9lives",
    "a.b c",
    "a$b",
    "",
    "Ünicode",
    "call_me",
    "$x",
    "_y",
    "日本語",
    "😀x",
    "a-b_c d",
].map((name) => ({ name, identifier: pi.toCodemodeIdentifier(name) }));

const out = {
    schema: "pi140-codemode-decl-v1",
    defaultInputSchemaMaxChars: pi.DEFAULT_INPUT_SCHEMA_MAX_CHARS,
    maxRefExpansions: constantOf("MAX_REF_EXPANSIONS"),
    maxTagChars: constantOf("MAX_TAG_CHARS"),
    identifiers,
    types,
    outputTypes,
    signatures,
    samples,
    piDefs: defs,
    mcpEcho: {
        schema: mcpEcho,
        type: pi.schemaToType(mcpEcho, { maxChars: pi.DEFAULT_INPUT_SCHEMA_MAX_CHARS }),
    },
};

const fixtureName = "codemode_decl_140.json";
const fixturePath = path.join(outDir, fixtureName);
const fixture = `${JSON.stringify(out, null, 2)}\n`;
writeFileSync(fixturePath, fixture);

const sha256 = (text) => createHash("sha256").update(text).digest("hex");
const provenance = {
    schema: "pi140-codemode-decl-provenance-v1",
    fixture: fixtureName,
    fixtureSha256: sha256(fixture),
    generator: "node tools/codemode_decl_oracle.mjs <pi-ref-dir> <out-dir>",
    generatorSha256: sha256(readFileSync(new URL(import.meta.url), "utf8")),
    normalization:
        "every expected string is Pi's own renderer output: identifier.js and declarations.js are concatenated verbatim (declarations.js's import and re-export of the identifier helper dropped) and evaluated as one module; the schemas are the inputs only. piDefs re-renders the argument and output schemas src/core/tools/pi_defs.zig carries, and mcpEcho is the MCP mock server's echo tool",
    packages: { "pi-codemode": "1.4.0" },
    caseCount: identifiers.length + types.length + outputTypes.length + signatures.length + samples.length + defs.length + 1,
    sourceSha256: {
        "pi-codemode/dist/declarations.js": sha256(declarationsFile),
        "pi-codemode/dist/identifier.js": sha256(identifier),
    },
};
writeFileSync(path.join(outDir, `${fixtureName}.provenance.json`), `${JSON.stringify(provenance, null, 2)}\n`);

console.error(`wrote ${fixturePath} (${out.caseCount ?? provenance.caseCount} cases)`);
