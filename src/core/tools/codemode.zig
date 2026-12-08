//! Pi 1.4.0's `codemode` tool: the tool surface, not the sandbox.
//!
//! Pi source: `.pi-ref/1.4.0/pi-coding-agent/dist/extensions/codemode/tool.js`
//! (`CODEMODE_TOOL_NAME` :32, `codemodeSchema` :36, `codemodeToolSystemPromptContribution`
//! :41-46, `DESCRIPTION_INTRO` :49, `describeGlobals` :53-64, `DEFAULT_CODEMODE_INLINE_BUDGET`
//! :66, `CHARS_PER_TOKEN` :68, `toCodemodeDeclaration` :73, `getCodemodeCallableTools` :83,
//! `renderToolSection` :87, `selectCatalog` :98, `createCodemodeDescription` :124),
//! `.pi-ref/1.4.0/pi-codemode/dist/declarations.js` (`renderToolSample`, `renderToolSignature`,
//! `renderToolOutputType`, `schemaToType`: the TypeScript renderer a section needs) and
//! `.../pi-codemode/dist/identifier.js` (`toCodemodeIdentifier`). **That renderer is CM-3's**
//! (`src/core/codemode/decl.zig`): this file only calls it, so the catalogue and CM-6's
//! `describeTool`/`ALL_TOOLS` show a tool exactly as Pi shows it (plan section 4.0: one
//! implementation).
//!
//! What a script sees of a tool is its description followed by its declaration: the tool's
//! arguments as a TypeScript type, and the type a call resolves to (`renderToolSample`). The model
//! reads one section per listed tool under `Nested tools:`, and `Globals:` names the script
//! globals. The sections are limited to `inlineBudget` estimated tokens of `CHARS_PER_TOKEN`
//! characters: each round places the cheapest remaining tool, and the first tool that does not fit
//! ends the catalogue (Pi's `selectCatalog`, whose other groups are namespaces — pz has no
//! namespace source yet, so there is one).
//!
//! Decision D-11 (lead, 11-03): there is no codemode **runtime** yet (P-50 waits on decision D-5),
//! so this file publishes the surface and registers nothing. `mcp_tool.codemode_available` is the
//! one flag that says so, and P-50/P-51 flip it: until then the tool stays out of every registry,
//! which is why `pi_defs`/`pi_tools` know nothing about it.
//!
//! The expected text lives in `codemode_description_140.json`, produced by
//! `node tools/codemode_description_oracle.mjs`, which evaluates Pi's own shipped functions.
//! `PI140-P49-codemode-description` in `src/test/p49_codemode_description.zig` compares every case
//! with it.
//!
//! The text is assembled with the allocator the caller passes; scratch allocations are freed only
//! where cheap. Callers pass an arena (the registry builds the description once per activation).

const std = @import("std");
const decl = @import("../codemode/decl.zig");
const pi_defs = @import("pi_defs.zig");

/// `CODEMODE_TOOL_NAME` (`tool.js:32`).
pub const CODEMODE_TOOL_NAME = "codemode";
/// `DEFAULT_CODEMODE_INLINE_BUDGET` (`tool.js:66`), from
/// `SETTINGS_DEFAULTS.codemode.inlineBudget` (`core/settings-defaults.js:56-59`), in estimated
/// tokens.
pub const DEFAULT_CODEMODE_INLINE_BUDGET: usize = 3000;
/// `CHARS_PER_TOKEN` (`tool.js:68`): characters per estimated token when costing a tool section.
pub const CHARS_PER_TOKEN: usize = 4;
/// `TEXT_OUTPUT_SCHEMA` (`tool.js:35`): what a tool without an `outputSchema` resolves to — its
/// text content as one string.
pub const TEXT_OUTPUT_SCHEMA = "{\"type\":\"string\"}";
/// `codemodeSchema` (`tool.js:36-40`): one `code` string. Serialised in the key order every
/// `pi_defs.zig` row carries (`type`, `required`, `properties`), which is how Pi emits its own
/// TypeBox declarations.
pub const codemodeSchema =
    \\{"type":"object","required":["code"],"properties":{"code":{"type":"string","description":"Raw JavaScript source."}}}
;
/// `DESCRIPTION_INTRO` (`tool.js:49-51`): the first paragraph of the description, byte for byte.
pub const DESCRIPTION_INTRO =
    "Run JavaScript that calls other tools. The input is raw JavaScript (not JSON, no code fence), run as an async function body in a QuickJS sandbox: top-level `await` and `return` work. No Node, file system, network, or timers." ++ "\n- `await tools.<name>({ ...args })` resolves to a string, or an object if the tool's declaration says so, and rejects with an Error on failure. A tool whose declaration returns an object resolves on failure too when it returned that object; check its fields. Calls still running when the script ends are cancelled." ++ "\n- Optional first line: `// @options: {\"max_output_tokens\": 10000, \"timeout_ms\": 60000}`";
/// `codemodeToolSystemPromptContribution.snippet` (`tool.js:42`): the system prompt's tool line.
pub const prompt_snippet = "Run JavaScript that calls other tools";
/// `codemodeToolSystemPromptContribution.guidelines` (`tool.js:43-45`).
pub const prompt_guidelines = [_][]const u8{
    "Use codemode to batch independent tool calls (Promise.allSettled), chain them, or filter large output, instead of many separate calls.",
};
/// The file `CODEMODE_DOCS_PATH` (`tool.js:48`) points at, inside Pi's `docs` directory.
pub const docs_file = "codemode.md";

/// `describeGlobals` (`tool.js:55-58`): one line per global, after the `Globals:` head.
const globals_output = "- `text(value)`, `image(dataUrlOrImageBlock)`, `console.log(...)`, and top-level `return` add output; `exit()` ends the script. With several text items, each starts with a `==> text N/M <==` line, and `console` lines follow the other output in one `<console_output>` block. `image()` also saves the image to a temp file and the result names its path.";
const globals_store = "- `store(key, value)` and `load(key)` keep JSON values across codemode calls.";
const globals_discovery = "- `ALL_TOOLS`, `await searchTools(query, { limit?, namespace? })`, `await describeTool(name)`, `await describeNamespace(name)`: find unlisted tools, such as MCP tools.";
/// The `models` line `describeGlobals` adds when `options.models` is true (`tool.js:60-62`).
const globals_models = "- `models`: classifiers and image generation. Read {s} first.";

/// A tool as the description sees it: Pi's `ToolDefinition` reduced to the fields
/// `toCodemodeDeclaration` and the section renderer read.
pub const Tool = struct {
    /// Pi's `ToolDefinition.name`.
    name: []const u8,
    /// Pi's `ToolDefinition.description`.
    description: []const u8,
    /// Pi's `ToolDefinition.parameters`, as JSON Schema text.
    parameters: []const u8,
    /// Pi's `ToolDefinition.outputSchema`, as JSON Schema text; null when the tool declares none,
    /// in which case a call resolves to the tool's text output (`TEXT_OUTPUT_SCHEMA`).
    output_schema: ?[]const u8 = null,
    /// Pi's `loadout.getPromptGuidelines(name)` — the guidelines a *declared* tool has, which the
    /// description folds into the tool's declaration as bullets.
    guidelines: []const []const u8 = &.{},
};

/// The description's view of a built-in Pi tool definition (`pi_defs.Def`): exactly the fields
/// `toCodemodeDeclaration` and the section renderer read, with the `outputSchema` Pi's
/// `wrapToolDefinition` copies onto the tool. A registry loadout hands the result to
/// `createCodemodeDescription`.
pub fn toolFromDef(def: pi_defs.Def) Tool {
    return .{
        .name = def.name,
        .description = def.description,
        .parameters = def.parameters,
        .output_schema = def.output_schema_json,
        .guidelines = def.guidelines,
    };
}

/// One entry of `Nested tools:`, as `toCodemodeDeclaration` (`tool.js:73-81`) builds it.
pub const Declaration = struct {
    name: []const u8,
    /// `tool.description.trim()` followed by the guideline bullets, or the untouched description
    /// when the tool has none (Pi's two arms differ exactly there). Owned.
    description: []u8,
    /// `tool.parameters`, owned.
    input_schema: []u8,
    /// `tool.outputSchema ?? TEXT_OUTPUT_SCHEMA`, owned.
    output_schema: []u8,

    pub fn deinit(self: *Declaration, a: std.mem.Allocator) void {
        a.free(self.description);
        a.free(self.input_schema);
        a.free(self.output_schema);
        self.* = undefined;
    }
};

/// `createCodemodeDescription`'s options (`tool.js:124-127`).
pub const Options = struct {
    /// Pi's `options.inlineBudget` in estimated tokens. The default is Pi's *configured* default,
    /// which `prepareCodemodeLoadout` always passes (`tool.js:232` read
    /// `DEFAULT_CODEMODE_INLINE_BUDGET`); Pi's bare `createCodemodeDescription` call would leave the
    /// budget `undefined`, which is `null` here.
    inline_budget: ?usize = DEFAULT_CODEMODE_INLINE_BUDGET,
    /// Pi's `options.models`: adds the `models` globals line.
    models: bool = false,
    /// Where that line points: Pi's `CODEMODE_DOCS_PATH`, `<pi package>/docs/codemode.md`.
    docs_path: []const u8 = docs_file,
    /// Pi's `options.deferred`: tools a script may call but the description never lists (and does
    /// not cost), so the text stays the same while deferred tools register late.
    deferred: []const []const u8 = &.{},
};

/// `toCodemodeIdentifier` (`pi-codemode/dist/identifier.js:5-12`), as the section renderer and the
/// tests use it. The renderer itself lives in `src/core/codemode/decl.zig` (CM-3).
pub const toCodemodeIdentifier = decl.toCodemodeIdentifier;

/// `toCodemodeDeclaration` (`tool.js:73-81`).
pub fn toCodemodeDeclaration(a: std.mem.Allocator, tool: Tool) !Declaration {
    var description: []u8 = undefined;
    if (bulletCount(tool.guidelines) == 0) {
        description = try a.dupe(u8, tool.description);
    } else {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(a);
        try out.appendSlice(a, trimJs(tool.description));
        var first = true;
        for (tool.guidelines) |guideline| {
            const text = trimJs(guideline);
            if (text.len == 0) continue;
            try out.appendSlice(a, if (first) "\n\n- " else "\n- ");
            try out.appendSlice(a, text);
            first = false;
        }
        description = try out.toOwnedSlice(a);
    }
    errdefer a.free(description);
    const input_schema = try a.dupe(u8, tool.parameters);
    errdefer a.free(input_schema);
    return .{
        .name = tool.name,
        .description = description,
        .input_schema = input_schema,
        .output_schema = try a.dupe(u8, tool.output_schema orelse TEXT_OUTPUT_SCHEMA),
    };
}

/// `describeFields` (`tool.js:181-196`): the field names of an object schema, with the fields of
/// object-typed fields `depth` levels deep: `{ content, structuredContent?: { results } }`.
/// Undefined (null) for any other schema. Required names lose their `?`.
pub fn describeFields(a: std.mem.Allocator, schema_json: []const u8, depth: usize) !?[]u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, a, schema_json, .{}) catch return null;
    defer parsed.deinit();
    return describeFieldsValue(a, parsed.value, depth);
}

/// `describeFields`' body over a parsed schema. The output is allocated from `a`; nothing borrows
/// from the parsed value.
fn describeFieldsValue(a: std.mem.Allocator, schema: std.json.Value, depth: usize) !?[]u8 {
    if (schema != .object) return null;
    const type_field = schema.object.get("type") orelse return null;
    if (type_field != .string or !std.mem.eql(u8, type_field.string, "object")) return null;
    const properties = schema.object.get("properties") orelse return null;
    if (properties != .object) return null;
    var required: std.ArrayList([]const u8) = .empty;
    defer required.deinit(a);
    if (schema.object.get("required")) |field| {
        if (field == .array) {
            for (field.array.items) |item| {
                if (item == .string) try required.append(a, item.string);
            }
        }
    }
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    try out.appendSlice(a, "{ ");
    var first = true;
    var it = properties.object.iterator();
    while (it.next()) |entry| {
        if (!first) try out.appendSlice(a, ", ");
        first = false;
        try out.appendSlice(a, entry.key_ptr.*);
        if (!containsString(required.items, entry.key_ptr.*)) try out.append(a, '?');
        if (depth > 0) {
            if (try describeFieldsValue(a, entry.value_ptr.*, depth - 1)) |nested| {
                defer a.free(nested);
                try out.appendSlice(a, ": ");
                try out.appendSlice(a, nested);
            }
        }
    }
    try out.appendSlice(a, " }");
    return try out.toOwnedSlice(a);
}

/// What a call to a tool resolves to, in one line (`describeOutput`, `tool.js:188-196`): `a string`,
/// the field names of an object in backticks, or the rendered type with its whitespace collapsed.
/// A null schema is Pi's `undefined` (`renderToolOutputType` answers `unknown`); a *tool* without an
/// `outputSchema` never reaches here with null — `toCodemodeDeclaration` hands it
/// {@link TEXT_OUTPUT_SCHEMA} first.
pub fn describeOutput(a: std.mem.Allocator, output_schema: ?[]const u8) ![]u8 {
    const rendered = try decl.renderToolOutputType(a, output_schema);
    defer a.free(rendered);
    if (std.mem.eql(u8, rendered, "string")) return a.dupe(u8, "a string");
    if (output_schema) |schema| {
        if (try describeFields(a, schema, 1)) |fields| {
            defer a.free(fields);
            return std.fmt.allocPrint(a, "`{s}`", .{fields});
        }
    }
    // `type.replace(/\s+/g, " ")`.
    const collapsed = try collapseWhitespace(a, rendered);
    defer a.free(collapsed);
    return std.fmt.allocPrint(a, "`{s}`", .{collapsed});
}

/// `describeScriptCall` (`tool.js:202-207`): a declared tool's trimmed description, then how a
/// script calls it and what the call resolves to. Mode `on` puts this on every declared tool a
/// script can call (`prepareCodemodeLoadout`, `codemode_loadout.zig`).
pub fn describeScriptCall(a: std.mem.Allocator, tool: Tool) ![]u8 {
    // `toCodemodeDeclaration(tool).outputSchema`: a tool without one resolves to its text.
    const output = try describeOutput(a, tool.output_schema orelse TEXT_OUTPUT_SCHEMA);
    defer a.free(output);
    const id = try toCodemodeIdentifier(a, tool.name);
    defer a.free(id);
    return std.fmt.allocPrint(
        a,
        "{s}\n\nCodemode: `tools.{s}(args)` resolves to {s}.",
        .{ trimJs(tool.description), id, output },
    );
}

/// `/\s+/g` over JavaScript's whitespace, replaced by one space.
fn collapseWhitespace(a: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    var space = false;
    var i: usize = 0;
    while (i < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        const end = @min(text.len, i + len);
        const cp: u21 = if (len == 1) text[i] else std.unicode.utf8Decode(text[i..end]) catch text[i];
        if (cp == ' ' or cp == '\t' or cp == '\n' or cp == '\r' or cp == 0x0b or cp == 0x0c or cp == 0xa0 or
            cp == 0xfeff or (cp >= 0x2000 and cp <= 0x200a) or cp == 0x2028 or cp == 0x2029 or cp == 0x202f or cp == 0x205f or cp == 0x3000)
        {
            space = true;
            i = end;
            continue;
        }
        if (space and out.items.len != 0) try out.append(a, ' ');
        space = false;
        try out.appendSlice(a, text[i..end]);
        i = end;
    }
    return out.toOwnedSlice(a);
}

fn containsString(list: []const []const u8, name: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, name)) return true;
    }
    return false;
}

/// `getCodemodeCallableTools` (`tool.js:83-85`): every tool a script may call — the given tools
/// without the codemode tool itself, in order. The slice is owned by the caller.
pub fn getCodemodeCallableTools(a: std.mem.Allocator, tools: []const Tool) ![]Tool {
    var out: std.ArrayList(Tool) = .empty;
    errdefer out.deinit(a);
    for (tools) |tool| {
        if (!isCodemodeCallable(tool.name)) continue;
        try out.append(a, tool);
    }
    return out.toOwnedSlice(a);
}

/// Whether a script may call a tool of this name (`getCodemodeCallableTools`'s filter): scripts
/// must not start other scripts.
pub fn isCodemodeCallable(name: []const u8) bool {
    return !std.mem.eql(u8, name, CODEMODE_TOOL_NAME);
}

/// The model-facing description (`createCodemodeDescription`, `tool.js:124-160`): the intro, the
/// globals, and one section per listed tool under `Nested tools:`.
pub fn createCodemodeDescription(a: std.mem.Allocator, tools: []const Tool, options: Options) ![]u8 {
    var sections: std.ArrayList([]const u8) = .empty;
    defer sections.deinit(a);
    try sections.append(a, DESCRIPTION_INTRO);
    try sections.append(a, try renderGlobals(a, options));

    var entries: std.ArrayList(Entry) = .empty;
    defer entries.deinit(a);
    for (tools) |tool| {
        if (!isCodemodeCallable(tool.name)) continue;
        if (contains(options.deferred, tool.name)) continue;
        var declaration = try toCodemodeDeclaration(a, tool);
        defer declaration.deinit(a);
        const section = try renderToolSection(a, declaration);
        try entries.append(a, .{ .name = tool.name, .section = section, .cost = tokenCost(section) });
    }
    if (entries.items.len == 0) return joinWith(a, sections.items, "\n\n");

    const shown = try selectCatalog(a, entries.items, options.inline_budget);
    defer a.free(shown);

    var tool_sections: std.ArrayList([]const u8) = .empty;
    defer tool_sections.deinit(a);
    try tool_sections.append(a, "Nested tools:");
    for (entries.items, 0..) |entry, i| {
        if (shown[i]) try tool_sections.append(a, entry.section);
    }
    try sections.append(a, try joinWith(a, tool_sections.items, "\n\n"));
    return joinWith(a, sections.items, "\n\n");
}

/// `describeGlobals` (`tool.js:53-64`): the `Globals:` block.
pub fn renderGlobals(a: std.mem.Allocator, options: Options) ![]u8 {
    if (!options.models) {
        return std.fmt.allocPrint(a, "Globals:\n{s}\n{s}\n{s}", .{ globals_output, globals_store, globals_discovery });
    }
    return std.fmt.allocPrint(a, "Globals:\n{s}\n{s}\n{s}\n" ++ globals_models, .{
        globals_output,
        globals_store,
        globals_discovery,
        options.docs_path,
    });
}

/// `renderToolSection` (`tool.js:87-91`): the `### \`id\`` heading, with the raw name in
/// parentheses when the identifier differs from it, followed by `renderToolSample`.
pub fn renderToolSection(a: std.mem.Allocator, declaration: Declaration) ![]u8 {
    const sample = trimJs(try renderToolSample(a, declaration));
    const id = try toCodemodeIdentifier(a, declaration.name);
    if (std.mem.eql(u8, id, declaration.name)) {
        return std.fmt.allocPrint(a, "### `{s}`\n{s}", .{ id, sample });
    }
    return std.fmt.allocPrint(a, "### `{s}` (`{s}`)\n{s}", .{ id, declaration.name, sample });
}

/// `renderToolSample` (`pi-codemode/dist/declarations.js:74-77`): the description followed by the
/// tool's declaration. CM-3's renderer (`src/core/codemode/decl.zig`) owns the text.
pub fn renderToolSample(a: std.mem.Allocator, declaration: Declaration) ![]u8 {
    return decl.renderToolSample(a, .{
        .name = declaration.name,
        .description = declaration.description,
        .input_schema = declaration.input_schema,
        .output_schema = declaration.output_schema,
    }, null);
}

/// `renderToolSignature` (`declarations.js:64-69`): one member of the `tools` object, rendered by
/// `src/core/codemode/decl.zig` with Pi's default argument budget.
pub fn renderToolSignature(a: std.mem.Allocator, declaration: Declaration) ![]u8 {
    return decl.renderToolSignature(a, .{
        .name = declaration.name,
        .description = declaration.description,
        .input_schema = declaration.input_schema,
        .output_schema = declaration.output_schema,
    }, null);
}

/// One catalogue entry of `selectCatalog` (`tool.js:98-117`).
const Entry = struct {
    name: []const u8,
    section: []const u8,
    cost: usize,
};

/// `selectCatalog` (`tool.js:98-117`) for one group: each round places the cheapest remaining
/// tool, and the first tool that does not fit ends the loop. Pi's other groups are namespaces, and
/// pz has no namespace source yet (P-51).
fn selectCatalog(a: std.mem.Allocator, entries: []const Entry, budget: ?usize) ![]bool {
    const shown = try a.alloc(bool, entries.len);
    errdefer a.free(shown);
    @memset(shown, false);
    if (budget == null) {
        @memset(shown, true);
        return shown;
    }
    // `[...entries].sort((a, b) => a.cost - b.cost)`: a stable sort, so equal costs keep the
    // catalogue order.
    var queue: std.ArrayList(usize) = .empty;
    defer queue.deinit(a);
    for (entries, 0..) |_, index| try queue.append(a, index);
    std.sort.block(usize, queue.items, entries, entryCostLess);
    var remaining = budget.?;
    for (queue.items) |index| {
        const entry = entries[index];
        if (entry.cost > remaining) break;
        remaining -= entry.cost;
        shown[index] = true;
    }
    return shown;
}

fn entryCostLess(entries: []const Entry, lhs: usize, rhs: usize) bool {
    return entries[lhs].cost < entries[rhs].cost;
}

/// `Math.ceil(section.length / CHARS_PER_TOKEN)`.
fn tokenCost(section: []const u8) usize {
    return (jsLength(section) + CHARS_PER_TOKEN - 1) / CHARS_PER_TOKEN;
}

/// `String.prototype.length`: UTF-16 code units, which is what Pi's budget arithmetic counts.
fn jsLength(text: []const u8) usize {
    var units: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        if (i + len > text.len) {
            units += 1;
            break;
        }
        const cp: u21 = std.unicode.utf8Decode(text[i..][0..len]) catch 0x110000;
        units += if (cp > 0xffff) 2 else 1;
        i += len;
    }
    return units;
}

/// `String.prototype.trim` over the whitespace Pi's descriptions use. The exotic Unicode spaces
/// (`\u00a0`, `\u2028`, `\ufeff`, …) are not in Pi's own tool texts and are not trimmed here.
fn trimJs(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, " \t\n\r\x0b\x0c");
}

fn bulletCount(guidelines: []const []const u8) usize {
    var count: usize = 0;
    for (guidelines) |guideline| {
        if (trimJs(guideline).len != 0) count += 1;
    }
    return count;
}

fn contains(list: []const []const u8, needle: []const u8) bool {
    for (list) |item| if (std.mem.eql(u8, item, needle)) return true;
    return false;
}

/// `parts.join(separator)`; the result is owned by the caller.
fn joinWith(a: std.mem.Allocator, parts: []const []const u8, separator: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    for (parts, 0..) |part, i| {
        if (i != 0) try out.appendSlice(a, separator);
        try out.appendSlice(a, part);
    }
    return out.toOwnedSlice(a);
}
