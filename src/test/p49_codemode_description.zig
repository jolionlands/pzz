//! P-49: the `codemode` tool surface — the definition, `DESCRIPTION_INTRO`, the `Globals:` block
//! and the `Nested tools:` catalogue with its `inlineBudget` selection.
//!
//! Pi to read: `dist/extensions/codemode/tool.js` (`CODEMODE_TOOL_NAME` :32, `codemodeSchema` :36,
//! the system-prompt contribution :41-46, `DESCRIPTION_INTRO` :49, `describeGlobals` :53-64,
//! `DEFAULT_CODEMODE_INLINE_BUDGET` :66, `CHARS_PER_TOKEN` :68, `toCodemodeDeclaration` :73,
//! `getCodemodeCallableTools` :83, `renderToolSection` :87, `selectCatalog` :98,
//! `createCodemodeDescription` :124) and `pi-codemode/dist/declarations.js`
//! (`renderToolSample`/`schemaToType`, the TypeScript render both the sections and the signatures
//! are built from).
//!
//! Expected text: every byte compared below is Pi's own output, not a transcription.
//! `node tools/codemode_description_oracle.mjs <pi-ref-dir>` lifts
//! `pi-codemode/dist/{identifier,declarations}.js` and
//! `pi-coding-agent/dist/extensions/codemode/tool.js`, imports the three as one module (typebox and
//! the executor are the only stand-ins) and writes `codemode_description_140.json` with the
//! `.provenance.json` sibling. Node was available here (`node --version` = v20.19.2); the Pi files
//! came from `git show integ-1.4:.pi-ref/1.4.0/...` into a scratch directory.
//!
//! The fixture's tools are Pi's `read`, `bash` and `edit` (checked against `pi_defs.zig` below,
//! which `pi_tools_test.zig` replays against Pi's tools oracle), the `codemode` tool itself, and two
//! MCP tools that push the schema renderer through `$ref`, `enum`, `const`, tuples, type unions and
//! the `@integer`/`@minimum`/`@maximum`/`@default` tags.

const std = @import("std");
const testing = std.testing;

const codemode = @import("../core/tools/codemode.zig");
const tools_mod = @import("../core/tools.zig");
const pi_defs = @import("../core/tools/pi_defs.zig");
const pi_tools = @import("../core/tools/pi_tools.zig");
const mcp_tool = @import("../core/tools/mcp_tool.zig");

const fixture_text = @embedFile("../core/tools/codemode_description_140.json");

const FixtureError = error{ NotAString, NotAnInteger };

fn field(value: std.json.Value, name: []const u8) std.json.Value {
    return value.object.get(name) orelse std.json.Value.null;
}

fn text(value: std.json.Value, name: []const u8) FixtureError![]const u8 {
    return switch (field(value, name)) {
        .string => |s| s,
        else => error.NotAString,
    };
}

fn integer(value: std.json.Value, name: []const u8) FixtureError!usize {
    return switch (field(value, name)) {
        .integer => |n| @intCast(n),
        else => error.NotAnInteger,
    };
}

/// The fixture's tools as the module sees them. `parameters` and `outputSchema` are JSON Schema
/// text in the module, so the parsed values are serialised back the way `pi_defs.zig` holds them.
fn fixtureTools(a: std.mem.Allocator, root: std.json.Value) ![]codemode.Tool {
    var out: std.ArrayList(codemode.Tool) = .empty;
    for (field(root, "tools").array.items) |entry| {
        var bullets: std.ArrayList([]const u8) = .empty;
        for (field(entry, "guidelines").array.items) |guideline| {
            if (guideline == .string) try bullets.append(a, guideline.string);
        }
        const output = field(entry, "outputSchema");
        try out.append(a, .{
            .name = try text(entry, "name"),
            .description = try text(entry, "description"),
            .parameters = try std.json.Stringify.valueAlloc(a, field(entry, "parameters"), .{}),
            .output_schema = if (output == .null) null else try std.json.Stringify.valueAlloc(a, output, .{}),
            .guidelines = bullets.items,
        });
    }
    return out.toOwnedSlice(a);
}

fn fixtureTool(tools: []const codemode.Tool, name: []const u8) ?codemode.Tool {
    for (tools) |tool| {
        if (std.mem.eql(u8, tool.name, name)) return tool;
    }
    return null;
}

fn definition(name: []const u8) ?pi_defs.Def {
    for (pi_defs.all) |def| {
        if (std.mem.eql(u8, def.name, name)) return def;
    }
    return null;
}

/// How many tool sections a catalogue holds: every section starts with `### \``.
fn headingCount(description: []const u8) usize {
    return std.mem.count(u8, description, "### `");
}

test "CM9 describeScriptCall: Pi's own text for every fixture tool with an output schema" {
    // Pi 1.4.0 `extensions/codemode/tool.js:181-207`: mode `on` rewrites a declared, script-callable
    // tool's description as
    //
    //   `${tool.description.trim()}\n\nCodemode: \`tools.${toCodemodeIdentifier(tool.name)}(args)\` resolves to ${describeOutput(...)}.`
    //
    // and `describeOutput` is `a string`, the field walker's `{ a, b? }` (one level of nesting),
    // or the rendered output type with its whitespace collapsed — always in backticks except
    // `a string`. The expected strings in the fixture are Pi's own `describeScriptCall` and
    // `describeOutput`, evaluated from the shipped `tool.js` (the oracle exports them).
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var parsed = try std.json.parseFromSlice(std.json.Value, a, fixture_text, .{});
    defer parsed.deinit();
    const root = parsed.value;
    const fixture_tools = try fixtureTools(a, root);

    const expected_calls = field(root, "scriptCallDescriptions").array.items;
    try testing.expectEqual(fixture_tools.len, expected_calls.len);
    for (expected_calls) |entry| {
        const name = try text(entry, "name");
        const tool = fixtureTool(fixture_tools, name) orelse return error.TestUnexpectedResult;
        const actual = try codemode.describeScriptCall(a, tool);
        // pz says once, in the codemode description, that a call resolves to a string. Only a tool
        // that answers with something else carries Pi's line.
        if (tool.output_schema == null) {
            try testing.expectEqualStrings(std.mem.trim(u8, tool.description, " \t\r\n"), actual);
            continue;
        }
        try testing.expectEqualStrings(try text(entry, "description"), actual);
        // The sentence is the tool's own trimmed description, a blank line, then Pi's line.
        try testing.expect(std.mem.startsWith(u8, actual, std.mem.trim(u8, tool.description, " \t\r\n")));
        try testing.expect(std.mem.indexOf(u8, actual, "\n\nCodemode: `tools.") != null);
        var id_buf = std.ArrayList(u8).empty;
        try id_buf.appendSlice(a, "\n\nCodemode: `tools.");
        try id_buf.appendSlice(a, try codemode.toCodemodeIdentifier(a, name));
        try id_buf.appendSlice(a, "(args)` resolves to ");
        try testing.expect(std.mem.indexOf(u8, actual, id_buf.items) != null);
        try testing.expect(std.mem.endsWith(u8, actual, "."));
    }

    // The field walker's cases, from Pi's `describeOutput`.
    const expected_outputs = field(root, "describedOutputs").array.items;
    try testing.expect(expected_outputs.len >= 9);
    for (expected_outputs) |entry| {
        const label = try text(entry, "label");
        const case = outputSchemaOf(label);
        if (!case.known) return error.TestUnexpectedResult;
        const actual = try codemode.describeOutput(a, case.schema);
        try testing.expectEqualStrings(try text(entry, "output"), actual);
    }
}

/// One `describedOutputs` case: `known` false means the label names no schema here, so a fixture
/// that grew a case fails loudly instead of comparing against nothing.
const SchemaCase = struct {
    known: bool = true,
    /// The schema text; null is Pi's `undefined` (no `outputSchema`), which `describeOutput` renders
    /// `` `unknown` ``.
    schema: ?[]const u8 = null,
};

/// The schemas `describedOutputs` names, serialised as `output_schema` text.
fn outputSchemaOf(label: []const u8) SchemaCase {
    if (std.mem.eql(u8, label, "string")) return .{ .schema = "{\"type\":\"string\"}" };
    if (std.mem.eql(u8, label, "no-output-schema")) return .{};
    if (std.mem.eql(u8, label, "object-required-and-optional"))
        return .{ .schema = "{\"type\":\"object\",\"required\":[\"output\",\"exit_code\"],\"properties\":{\"output\":{\"type\":\"string\"},\"exit_code\":{\"type\":\"number\"},\"full_output_path\":{\"type\":\"string\"}}}" };
    if (std.mem.eql(u8, label, "nested-object"))
        return .{ .schema = "{\"type\":\"object\",\"required\":[\"content\"],\"properties\":{\"content\":{\"type\":\"array\",\"items\":{\"type\":\"string\"}},\"structuredContent\":{\"type\":\"object\",\"required\":[\"results\"],\"properties\":{\"results\":{\"type\":\"array\",\"items\":{\"type\":\"object\",\"properties\":{\"id\":{\"type\":\"string\"}}}},\"total\":{\"type\":\"number\"}}}}}" };
    if (std.mem.eql(u8, label, "object-without-properties")) return .{ .schema = "{\"type\":\"object\"}" };
    if (std.mem.eql(u8, label, "array-of-objects"))
        return .{ .schema = "{\"type\":\"array\",\"items\":{\"type\":\"object\",\"required\":[\"a\"],\"properties\":{\"a\":{\"type\":\"string\"}}}}" };
    if (std.mem.eql(u8, label, "boolean-schema")) return .{ .schema = "true" };
    if (std.mem.eql(u8, label, "union"))
        return .{ .schema = "{\"anyOf\":[{\"type\":\"string\"},{\"type\":\"object\",\"required\":[\"a\"],\"properties\":{\"a\":{\"type\":\"string\"}}}]}" };
    if (std.mem.eql(u8, label, "multi-line-object"))
        return .{ .schema = "{\"type\":\"object\",\"required\":[\"count\"],\"properties\":{\"count\":{\"type\":\"integer\",\"description\":\"How many\",\"minimum\":1,\"maximum\":50}}}" };
    return .{ .known = false };
}

test "PI140-P49-codemode-description" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var parsed = try std.json.parseFromSlice(std.json.Value, a, fixture_text, .{});
    defer parsed.deinit();
    const root = parsed.value;

    // The constants are Pi's, byte for byte.
    try testing.expectEqualStrings(try text(root, "descriptionIntro"), codemode.DESCRIPTION_INTRO);
    try testing.expectEqualStrings(try text(root, "codemodeToolName"), codemode.CODEMODE_TOOL_NAME);
    try testing.expectEqualStrings(try text(root, "codemodeSchemaJson"), codemode.codemodeSchema);
    try testing.expectEqualStrings(try text(root, "promptSnippet"), codemode.prompt_snippet);
    try testing.expectEqual(try integer(root, "defaultInlineBudget"), codemode.DEFAULT_CODEMODE_INLINE_BUDGET);
    try testing.expectEqual(try integer(root, "charsPerToken"), codemode.CHARS_PER_TOKEN);
    try testing.expectEqual(@as(usize, 3000), codemode.DEFAULT_CODEMODE_INLINE_BUDGET);
    try testing.expectEqual(@as(usize, 4), codemode.CHARS_PER_TOKEN);
    {
        const guidelines = field(root, "promptGuidelines").array.items;
        try testing.expectEqual(guidelines.len, codemode.prompt_guidelines.len);
        for (guidelines, 0..) |guideline, i| {
            try testing.expectEqualStrings(guideline.string, codemode.prompt_guidelines[i]);
        }
    }

    const tools = try fixtureTools(a, root);
    try testing.expectEqual(@as(usize, 6), tools.len);

    // The fixture's `read`, `bash` and `edit` rows are Pi 1.4.0's own definitions: the description,
    // the parameters and the output schema `pi_defs.zig` carries and replays. `toolFromDef` is the
    // adapter a registry loadout hands to `createCodemodeDescription`.
    for ([_][]const u8{ "read", "bash", "edit" }) |name| {
        const def = definition(name) orelse return error.UnknownTool;
        const tool = fixtureTool(tools, name) orelse return error.UnknownTool;
        const adapted = codemode.toolFromDef(def);
        try testing.expectEqualStrings(tool.name, adapted.name);
        try testing.expectEqualStrings(tool.description, adapted.description);
        try testing.expectEqualStrings(tool.parameters, adapted.parameters);
        try testing.expectEqual(def.output_schema_json != null, adapted.output_schema != null);
        if (adapted.output_schema) |schema| try testing.expectEqualStrings(tool.output_schema.?, schema);
        try testing.expectEqual(tool.guidelines.len, adapted.guidelines.len);
        for (tool.guidelines, 0..) |guideline, i| try testing.expectEqualStrings(guideline, adapted.guidelines[i]);
    }

    // `toCodemodeIdentifier` (`identifier.js:5-12`) over names a script may write.
    for (field(root, "identifiers").array.items) |entry| {
        try testing.expectEqualStrings(try text(entry, "identifier"), try codemode.toCodemodeIdentifier(a, try text(entry, "name")));
    }

    // `getCodemodeCallableTools` (`tool.js:83-85`): `codemode` is the one entry it drops.
    const callable_names = field(root, "callable").array.items;
    try testing.expectEqual(tools.len, callable_names.len + 1);
    {
        const callable = try codemode.getCodemodeCallableTools(a, tools);
        try testing.expectEqual(callable_names.len, callable.len);
        for (callable_names, 0..) |name, i| {
            try testing.expectEqualStrings(name.string, callable[i].name);
            try testing.expect(codemode.isCodemodeCallable(name.string));
        }
        try testing.expect(!codemode.isCodemodeCallable(codemode.CODEMODE_TOOL_NAME));
    }

    // `toCodemodeDeclaration` (`tool.js:73-81`) and the `### \`id\`` section (`tool.js:87-91`).
    for (field(root, "declarations").array.items) |expected| {
        const tool = fixtureTool(tools, try text(expected, "name")) orelse return error.UnknownTool;
        var declaration = try codemode.toCodemodeDeclaration(a, tool);
        defer declaration.deinit(a);
        try testing.expectEqualStrings(tool.name, declaration.name);
        try testing.expectEqualStrings(try text(expected, "description"), declaration.description);
        try testing.expectEqualStrings(
            try std.json.Stringify.valueAlloc(a, field(expected, "inputSchema"), .{}),
            declaration.input_schema,
        );
        try testing.expectEqualStrings(
            try std.json.Stringify.valueAlloc(a, field(expected, "outputSchema"), .{}),
            declaration.output_schema,
        );
        try testing.expectEqualStrings(try text(expected, "section"), try codemode.renderToolSection(a, declaration));
    }

    const docs_path = try text(root, "docsPath");
    var saw_cut = false;
    var saw_full = false;
    for (field(root, "cases").array.items) |case| {
        const label = try text(case, "label");
        const budget_value = field(case, "inlineBudget");
        const budget: ?usize = if (budget_value == .null) null else @intCast(budget_value.integer);
        const case_tools: []const codemode.Tool = if (std.mem.eql(u8, label, "no-tools")) &.{} else tools;
        const deferred: []const []const u8 = if (std.mem.eql(u8, label, "deferred")) &.{"bash"} else &.{};
        const description = try codemode.createCodemodeDescription(a, case_tools, .{
            .inline_budget = budget,
            .models = field(case, "models").bool,
            .docs_path = docs_path,
            .deferred = deferred,
        });
        const listed = field(case, "listed").array.items;
        const callable_here = if (case_tools.len == 0) 0 else callable_names.len - deferred.len;
        // Pi lists the cheapest tools when not all of them fit. pz lists none and says how to find
        // them (`unlisted_text`).
        const cut = listed.len < callable_here;
        if (cut) {
            saw_cut = true;
            try testing.expect(std.mem.endsWith(u8, description, "\n\n" ++ codemode.unlisted_text));
            try testing.expectEqual(@as(usize, 0), headingCount(description));
        } else try testing.expectEqualStrings(try text(case, "description"), description);

        // The description begins with Pi's intro, byte for byte.
        try testing.expect(std.mem.startsWith(u8, description, codemode.DESCRIPTION_INTRO));

        // Then the `Globals:` block.
        try testing.expect(std.mem.indexOf(u8, description, "\n\nGlobals:\n") != null);
        try testing.expect(std.mem.indexOf(u8, description, "`store(key, value)` and `load(key)` keep JSON values across codemode calls.") != null);
        try testing.expect(std.mem.indexOf(u8, description, "`ALL_TOOLS`, `await searchTools(query, { limit?, namespace? })`") != null);
        try testing.expectEqual(
            field(case, "models").bool,
            std.mem.indexOf(u8, description, "- `models`: classifiers and image generation. Read") != null,
        );
        if (field(case, "models").bool) try testing.expect(std.mem.indexOf(u8, description, docs_path) != null);

        // Then the nested-tool catalogue: exactly the listed tools in catalogue order, and never
        // the codemode tool itself.
        if (cut) continue;
        try testing.expectEqual(listed.len, headingCount(description));
        try testing.expect(std.mem.indexOf(u8, description, "### `codemode`") == null);
        if (listed.len == 0) {
            try testing.expect(std.mem.indexOf(u8, description, "Nested tools:") == null);
            continue;
        }
        const marker = "Nested tools:\n\n";
        const at = (std.mem.indexOf(u8, description, marker) orelse return error.NoCatalogue) + marker.len;
        var after: usize = at;
        for (listed) |name| {
            const heading = try std.fmt.allocPrint(a, "### `{s}`", .{name.string});
            const found = std.mem.indexOfPos(u8, description, after, heading) orelse return error.NoSection;
            after = found + heading.len;
        }

        // Cut to `inlineBudget × CHARS_PER_TOKEN` characters: what follows `Nested tools:` is the
        // catalogue, and it never costs more than the budget. (The fixture's `catalogueChars` is
        // JavaScript's `String.length`; the catalogue is ASCII, so units and bytes agree.)
        const catalogue = description[at..];
        try testing.expectEqual(try integer(case, "catalogueChars"), catalogue.len);
        if (budget) |tokens| {
            try testing.expect(catalogue.len <= tokens * codemode.CHARS_PER_TOKEN);
        } else {
            try testing.expectEqual(callable_names.len, listed.len);
            saw_full = true;
        }
    }
    try testing.expect(saw_cut);
    try testing.expect(saw_full);

    // Decision D-11, flipped by CM-8 (P-50): the codemode runtime is in the binary, so a
    // `codemode` exposure is callable-only again. The tool's own definition is still not one of
    // pz's `pi_defs` rows — CM-9 registers the entry — and `pi_tools.resolveActive` never names it.
    try testing.expect(mcp_tool.codemode_available);
    try testing.expectEqual(tools_mod.Exposure.codemode, mcp_tool.exposureOf(.codemode));
    try testing.expect(definition(codemode.CODEMODE_TOOL_NAME) == null);
    const active = try pi_tools.resolveActive(a, .{}, &.{});
    for (active.names) |name| try testing.expect(!std.mem.eql(u8, name, codemode.CODEMODE_TOOL_NAME));
}
