// Oracle for Pi 1.4.0's `codemode` description (backlog package P-49).
//
// Pi to read:
//   .pi-ref/1.4.0/pi-coding-agent/dist/extensions/codemode/tool.js  (the description, the
//     globals block and the nested-tool catalogue: DESCRIPTION_INTRO :49, describeGlobals
//     :53-64, DEFAULT_CODEMODE_INLINE_BUDGET :66, CHARS_PER_TOKEN :68,
//     toCodemodeDeclaration :73, getCodemodeCallableTools :83, renderToolSection :87,
//     selectCatalog :98, createCodemodeDescription :124)
//   .pi-ref/1.4.0/pi-codemode/dist/declarations.js  (renderToolSample, renderToolSignature,
//     renderToolOutputType, schemaToType: the TypeScript renderers the section text needs)
//   .pi-ref/1.4.0/pi-codemode/dist/identifier.js    (toCodemodeIdentifier)
//
// Usage:
//   mkdir -p /tmp/pi140/pi-codemode/dist /tmp/pi140/pi-coding-agent/dist/extensions/codemode
//   git show integ-1.4:.pi-ref/1.4.0/pi-codemode/dist/identifier.js \
//       > /tmp/pi140/pi-codemode/dist/identifier.js
//   git show integ-1.4:.pi-ref/1.4.0/pi-codemode/dist/declarations.js \
//       > /tmp/pi140/pi-codemode/dist/declarations.js
//   git show integ-1.4:.pi-ref/1.4.0/pi-coding-agent/dist/extensions/codemode/tool.js \
//       > /tmp/pi140/pi-coding-agent/dist/extensions/codemode/tool.js
//   node tools/codemode_description_oracle.mjs /tmp/pi140 \
//       > src/core/tools/codemode_description_140.json
//
// `<pi-ref-dir>` defaults to `.pi-ref/1.4.0`, the path a checkout of Pi's shipped sources
// has.
//
// How the expected text is produced: the two `pi-codemode` files are taken verbatim and
// `tool.js` is stripped of the imports the description does not need (typebox, the
// executor, the renderers, the settings file, `getDocsPath`) and given literal stand-ins
// for them. The three sources are concatenated and imported as a `data:` URL module, so
// `DESCRIPTION_INTRO`, `describeGlobals`, `toCodemodeDeclaration`,
// `getCodemodeCallableTools`, `renderToolSection`, `selectCatalog`,
// `createCodemodeDescription` and the TypeScript renderers are Pi's own functions,
// evaluated as shipped. Nothing in this file re-implements them.
//
// The one exception is `codemodeSchema`: TypeBox is not vendored here, so the schema is
// serialised in the key order every `pi_defs.zig` row carries (`type`, `required`,
// `properties`), which is the order Pi's own tool declarations are emitted in.
//
// The tools below are Pi 1.4.0's `read`, `bash` and `edit` definitions (copied from
// `src/core/tools/pi_defs.zig`, which `pi_tools_test.zig` replays against Pi's oracle)
// plus the `codemode` tool itself and two MCP tools that exercise the schema renderer:
// nested objects, arrays, tuples of objects, `$ref`, `enum`, `const`, unions and the
// `@integer`/`@minimum`/`@maximum`/`@default` tags.
import { readFileSync } from "node:fs";
import path from "node:path";

const piDir = process.argv[2] ?? path.resolve(process.cwd(), ".pi-ref", "1.4.0");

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
// `declarations.js` re-exports the identifier helper the concatenation already defines.
const declarationsSource = read("pi-codemode/dist/declarations.js").replace(
    /^import \{ toCodemodeIdentifier \} from "\.\/identifier\.js";\n/m,
    "",
).replace(/^export \{ toCodemodeIdentifier \};\n/m, "");

// The imports the description does not reach. `node:path` is real; everything else is a
// literal stand-in so the module can be evaluated without typebox, npm resolution or a
// settings file.
// `Type.Object`/`Type.String` stand in for typebox, which is not vendored here. They emit
// the key order every `pi_defs.zig` row carries (`type`, then the rest), and every
// property of this one schema is required.
const stubs = `import { join } from "node:path";
const CODEMODE_SOURCE_GRAMMAR = {};
const Type = {
    Object: (properties) => ({ type: "object", required: Object.keys(properties), properties }),
    String: (options) => ({ type: "string", ...options }),
};
const getDocsPath = () => "/pi/docs";
const SETTINGS_DEFAULTS = { codemode: { mode: "on", inlineBudget: 3000 } };
const wrapToolDefinition = (definition) => definition;
const loadCodemodeExecutor = async () => ({});
const codemodeRenderers = {};
`;
const tool = read("pi-coding-agent/dist/extensions/codemode/tool.js")
    .split("\n")
    .filter((line) => !line.startsWith("import "))
    .join("\n");
// `DESCRIPTION_INTRO` is module-private in `tool.js`; the concatenation exports it so the
// fixture carries the very constant Pi ships. `describeScriptCall`/`describeOutput`/
// `describeFields` (CM-9, `tool.js:181-207`) are exported for the same reason: the fixture
// carries Pi's own output rather than a copy of the rule.
const moduleSource = [identifier, declarationsSource, stubs, tool, "\nexport { DESCRIPTION_INTRO, CHARS_PER_TOKEN, describeScriptCall, describeOutput, describeFields };\n"].join("\n");
const pi = await import(`data:text/javascript;base64,${Buffer.from(moduleSource, "utf8").toString("base64")}`);

// ---------------------------------------------------------------- the fixture tools

const readTool = {
    name: "read",
    description:
        "Read the contents of a file. Supports text files and images (jpg, png, gif, webp, bmp). Images are sent as attachments. For text files, output is truncated to 2000 lines or 50KB (whichever is hit first). Use offset/limit for large files. When you need the full file, continue with offset until complete.",
    parameters: {
        type: "object",
        required: ["path"],
        properties: {
            path: { type: "string", description: "Path to the file to read (relative or absolute)" },
            offset: { type: "number", description: "Line number to start reading from (1-indexed)" },
            limit: { type: "number", description: "Maximum number of lines to read" },
        },
    },
    outputSchema: {
        anyOf: [
            { type: "string" },
            {
                type: "object",
                required: ["type", "data", "mimeType", "note"],
                properties: {
                    type: { type: "string", const: "image" },
                    data: { type: "string" },
                    mimeType: { type: "string" },
                    note: { type: "string" },
                },
            },
        ],
    },
    guidelines: ["Use read to examine files instead of cat or sed."],
};

const bashTool = {
    name: "bash",
    description:
        "Execute a bash command in the current working directory. Returns stdout and stderr. Output is truncated to last 2000 lines or 50KB (whichever is hit first). If truncated, full output is saved to a temp file. Optionally provide a timeout in seconds.",
    parameters: {
        type: "object",
        required: ["command"],
        properties: {
            command: { type: "string", description: "Shell command to execute" },
            timeout: { type: "number", description: "Timeout in seconds (optional, no default timeout)" },
        },
    },
    outputSchema: {
        type: "object",
        required: ["output", "truncated", "exit_code", "wall_time_seconds"],
        properties: {
            output: { type: "string", description: "Combined stdout and stderr, possibly truncated" },
            truncated: { type: "boolean" },
            full_output_path: { type: "string", description: "Full output, when truncated" },
            exit_code: { type: "number" },
            wall_time_seconds: { type: "number" },
        },
    },
    guidelines: ["You can inspect PI_* environment variables for current model and session details."],
};

const editTool = {
    name: "edit",
    description:
        "Edit a single file using exact text replacement. Every edits[].oldText must match a unique, non-overlapping region of the original file. If two changes affect the same block or nearby lines, merge them into one edit instead of emitting overlapping edits. Do not include large unchanged regions just to connect distant changes.",
    parameters: {
        type: "object",
        required: ["path", "edits"],
        properties: {
            path: { type: "string", description: "Path to the file to edit (relative or absolute)" },
            edits: {
                type: "array",
                items: {
                    type: "object",
                    required: ["oldText", "newText"],
                    properties: {
                        oldText: {
                            type: "string",
                            description:
                                "Exact text for one targeted replacement. It must be unique in the original file and must not overlap with any other edits[].oldText in the same call.",
                        },
                        newText: { type: "string", description: "Replacement text for this targeted edit." },
                    },
                },
                description:
                    "One or more targeted replacements. Each edit is matched against the original file, not incrementally. Do not include overlapping or nested edits. If two changes touch the same block or nearby lines, merge them into one edit instead.",
            },
        },
    },
    guidelines: [
        "Use edit for precise changes (edits[].oldText must match exactly)",
        "When changing multiple separate locations in one file, use one edit call with multiple entries in edits[] instead of multiple edit calls",
        "Each edits[].oldText is matched against the original file, not after earlier edits are applied. Do not emit overlapping or nested edits. Merge nearby changes into one edit.",
        "Keep edits[].oldText as small as possible while still being unique in the file. Do not pad with large unchanged regions.",
    ],
};

// The `codemode` tool is in the list Pi hands to `createCodemodeDescription` (the loadout's
// callable tools) and is the one entry `getCodemodeCallableTools` drops.
const codemodeEntry = {
    name: pi.CODEMODE_TOOL_NAME,
    description: pi.DESCRIPTION_INTRO.split("\n")[0],
    parameters: {
        type: "object",
        required: ["code"],
        properties: { code: { type: "string", description: "Raw JavaScript source." } },
    },
};

const kbSearchTool = {
    name: "mcp__kb__search",
    description:
        "Search the knowledge base.\nReturns ranked documents with their ids, titles and snippets.",
    parameters: {
        type: "object",
        required: ["query"],
        properties: {
            query: { type: "string", description: "Full-text query", minLength: 1, maxLength: 512 },
            limit: {
                type: "integer",
                description: "Maximum number of documents",
                minimum: 1,
                maximum: 50,
                default: 10,
            },
            mode: { type: "string", enum: ["fast", "thorough"], description: "Search mode" },
            filter: { $ref: "#/$defs/Filter", description: "Only documents that match" },
            tags: { type: "array", items: { type: "string" }, minItems: 1 },
            language: { type: ["string", "null"], description: "Language filter" },
        },
        $defs: {
            Filter: {
                type: "object",
                required: ["tags"],
                properties: {
                    tags: { type: "array", items: { type: "string" } },
                    since: { type: "string", format: "date" },
                },
            },
        },
    },
    outputSchema: {
        type: "object",
        required: ["results", "total"],
        properties: {
            results: {
                type: "array",
                description: "Ranked documents",
                items: {
                    type: "object",
                    required: ["id", "title"],
                    properties: {
                        id: { type: "string" },
                        title: { type: "string" },
                        score: { type: "number" },
                    },
                },
            },
            total: { type: "number", description: "Documents matched" },
        },
    },
};

const kbFetchTool = {
    name: "mcp__kb__fetch",
    description: "Fetch one knowledge base document as text.",
    parameters: {
        type: "object",
        required: ["uri"],
        properties: {
            uri: { type: "string", description: "Document URI" },
            raw: { type: "boolean", description: "Return the stored bytes as text" },
            cursor: { type: "array", prefixItems: [{ type: "string" }, { type: "number", minimum: 0 }] },
        },
    },
};

const tools = [readTool, bashTool, editTool, codemodeEntry, kbSearchTool, kbFetchTool];

// ---------------------------------------------------------------- Pi's functions

const guidelines = new Map(tools.map((tool) => [tool.name, tool.guidelines ?? []]));
const callable = pi.getCodemodeCallableTools(tools);

const declarations = tools.map((tool) => {
    const declaration = pi.toCodemodeDeclaration(tool, tool.guidelines ?? []);
    return {
        name: declaration.name,
        description: declaration.description,
        inputSchema: declaration.inputSchema,
        outputSchema: declaration.outputSchema,
        // What `renderToolSection` puts in the catalogue: the heading and the sample.
        section: (() => {
            const id = pi.toCodemodeIdentifier(declaration.name);
            const heading = id === declaration.name ? `### \`${id}\`` : `### \`${id}\` (\`${declaration.name}\`)`;
            const { renderToolSample } = pi;
            return `${heading}\n${renderToolSample(declaration).trim()}`;
        })(),
    };
});
const costs = declarations
    .filter((declaration) => declaration.name !== pi.CODEMODE_TOOL_NAME)
    .map((declaration) => [declaration.name, Math.ceil(declaration.section.length / pi.CHARS_PER_TOKEN)]);

// `toCodemodeIdentifier` over the names a script may write: the ones the fixture tools use, and
// names a tool could arrive with (MCP names, punctuation, a digit first, an empty name, non-ASCII).
const identifierNames = [
    "read",
    "mcp__kb__search",
    "mcp__kb__fetch",
    "my-tool",
    "9lives",
    "a.b c",
    "a$b",
    "",
    "Ünicode",
    "call_me",
];
const identifiers = identifierNames.map((name) => ({ name, identifier: pi.toCodemodeIdentifier(name) }));

const describe = (options) => pi.createCodemodeDescription(tools, { guidelines, ...options });

// CM-9: `describeScriptCall` (`tool.js:202-207`) is what mode `on` puts on every declared,
// script-callable tool, and `describeOutput`/`describeFields` (`tool.js:181-196`) is its second
// sentence. Every fixture tool goes through it, plus schemas that exercise the field walker:
// required and optional fields, a nested object (one level only), an array of objects, an object
// with no `properties`, a non-object type, an undefined schema and a multi-line rendered type.
const outputSchemas = [
    ["string", { type: "string" }],
    ["no-output-schema", undefined],
    ["object-required-and-optional", {
        type: "object",
        required: ["output", "exit_code"],
        properties: {
            output: { type: "string" },
            exit_code: { type: "number" },
            full_output_path: { type: "string" },
        },
    }],
    ["nested-object", {
        type: "object",
        required: ["content"],
        properties: {
            content: { type: "array", items: { type: "string" } },
            structuredContent: {
                type: "object",
                required: ["results"],
                properties: {
                    results: { type: "array", items: { type: "object", properties: { id: { type: "string" } } } },
                    total: { type: "number" },
                },
            },
        },
    }],
    ["object-without-properties", { type: "object" }],
    ["array-of-objects", { type: "array", items: { type: "object", required: ["a"], properties: { a: { type: "string" } } } }],
    ["boolean-schema", true],
    ["union", { anyOf: [{ type: "string" }, { type: "object", required: ["a"], properties: { a: { type: "string" } } }] }],
    ["multi-line-object", {
        type: "object",
        required: ["count"],
        properties: {
            count: { type: "integer", description: "How many", minimum: 1, maximum: 50 },
        },
    }],
];
const describedOutputs = outputSchemas.map(([label, schema]) => ({ label, output: pi.describeOutput(schema) }));
const scriptCallDescriptions = tools.map((tool) => ({ name: tool.name, description: pi.describeScriptCall(tool) }));

function caseOf(label, options, extra = {}) {
    const description = extra.tools === undefined ? describe(options) : pi.createCodemodeDescription(extra.tools, options);
    const marker = "Nested tools:";
    const at = description.indexOf(marker);
    const catalogue = at === -1 ? "" : description.slice(at + marker.length).replace(/^\n\n/, "");
    const listed = callable
        .map((tool) => tool.name)
        .filter((name) => description.includes(`### \`${name}\``));
    return {
        label,
        inlineBudget: options.inlineBudget ?? null,
        models: options.models === true,
        docsPath: null,
        description,
        listed,
        catalogueChars: catalogue.length,
        ...extra.fields,
    };
}

// `getDocsPath()` resolves to `<pi package>/docs` on the machine that runs Pi; the fixture
// pins `/pi/docs` so the expected text does not depend on where Pi is installed.
const modelsDocsPath = "/pi/docs/codemode.md";

const out = {
    schema: "pi140-codemode-description-v1",
    codemodeToolName: pi.CODEMODE_TOOL_NAME,
    descriptionIntro: pi.DESCRIPTION_INTRO,
    promptSnippet: pi.codemodeToolSystemPromptContribution.snippet,
    promptGuidelines: pi.codemodeToolSystemPromptContribution.guidelines,
    codemodeSchemaJson: JSON.stringify(pi.codemodeSchema),
    defaultInlineBudget: pi.DEFAULT_CODEMODE_INLINE_BUDGET,
    charsPerToken: pi.CHARS_PER_TOKEN,
    docsPath: modelsDocsPath,
    tools: tools.map((tool) => ({
        name: tool.name,
        description: tool.description,
        parameters: tool.parameters,
        outputSchema: tool.outputSchema ?? null,
        guidelines: tool.guidelines ?? [],
    })),
    callable: callable.map((tool) => tool.name),
    declarations,
    costs,
    identifiers,
    // CM-9: Pi's `describeScriptCall` for every fixture tool (mode `on`'s rewritten declaration)
    // and `describeOutput` for the schemas the field walker has to handle.
    scriptCallDescriptions,
    describedOutputs,
    cases: [
        caseOf("default", { inlineBudget: pi.DEFAULT_CODEMODE_INLINE_BUDGET }),
        caseOf("unlimited", {}),
        caseOf("cut", { inlineBudget: 260 }),
        caseOf("deferred", { inlineBudget: pi.DEFAULT_CODEMODE_INLINE_BUDGET, deferred: new Set(["bash"]) }),
        caseOf("models", { inlineBudget: pi.DEFAULT_CODEMODE_INLINE_BUDGET, models: true }, {
            fields: { docsPath: modelsDocsPath },
        }),
        caseOf("no-tools", { inlineBudget: pi.DEFAULT_CODEMODE_INLINE_BUDGET }, {
            tools: [],
            fields: { listed: [], catalogueChars: 0 },
        }),
    ],
};

process.stdout.write(`${JSON.stringify(out, null, 2)}\n`);
