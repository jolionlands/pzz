//! CM-3: Pi 1.4.0's TypeScript declaration renderer for codemode tools.
//!
//! Pi to read: `.pi-ref/1.4.0/pi-codemode/dist/identifier.js` (`toCodemodeIdentifier` :5-12) and
//! `.pi-ref/1.4.0/pi-codemode/dist/declarations.js` (`DEFAULT_INPUT_SCHEMA_MAX_CHARS` :6,
//! `MAX_REF_EXPANSIONS` :8, `TAG_KEYWORDS`/`LOWER_BOUNDS`/`UPPER_BOUNDS` :10-24, `MAX_TAG_CHARS`
//! :25, `LINE_TERMINATORS` :28, `renderToolSignature` :64-69, `renderToolSample` :74-77,
//! `renderToolOutputType` :79-81, `propertyKey`/`union` :99-107, `schemaToType` :116-123,
//! `resolveRef` :124-140, `toType` :141-206, `arrayType` :207-219, `constraintTags` :220-278,
//! `objectType` :279-319).
//!
//! Expected text: every string compared below is Pi's own renderer output, not a transcription.
//! `node tools/codemode_decl_oracle.mjs <pi-ref-dir>` lifts `identifier.js` and `declarations.js`
//! verbatim (only the import and re-export of the identifier helper are dropped), imports them as
//! one `data:` URL module and evaluates `toCodemodeIdentifier`, `schemaToType`,
//! `renderToolSignature`, `renderToolSample` and `renderToolOutputType` as shipped, over the
//! fixture schemas, and writes `codemode_decl_140.json` with the `.provenance.json` sibling. The
//! `piDefs` section re-renders the argument and output schemas `pi_defs.zig` carries, read from that
//! file by the oracle, so the last test compares the renderer with Pi for every built-in tool. Node
//! was available here (`node --version` = v20.16.0); the Pi files came from
//! `git show integ-1.4:.pi-ref/1.4.0/...` into a scratch directory.

const std = @import("std");
const testing = std.testing;

const decl = @import("../core/codemode/decl.zig");
const pi_defs = @import("../core/tools/pi_defs.zig");

const fixture_text = @embedFile("codemode_decl_140.json");

const FixtureError = error{ NotAString, NotAnInteger, NotAnArray, NoCase };

fn field(value: std.json.Value, name: []const u8) std.json.Value {
    return switch (value) {
        .object => |object| object.get(name) orelse std.json.Value.null,
        else => std.json.Value.null,
    };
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

fn array(value: std.json.Value, name: []const u8) FixtureError![]std.json.Value {
    return switch (field(value, name)) {
        .array => |items| items.items,
        else => error.NotAnArray,
    };
}

/// A schema as the renderer's input: JSON Schema text. The fixture holds it parsed, so it is
/// serialised back the way `pi_defs.zig` holds the same schemas.
fn schemaText(a: std.mem.Allocator, value: std.json.Value) ![]u8 {
    return std.json.Stringify.valueAlloc(a, value, .{});
}

/// The budget of one `types` entry: Pi's `options.maxChars`, `null` when the fixture has none.
fn maxChars(entry: std.json.Value) FixtureError!?usize {
    return switch (field(entry, "maxChars")) {
        .null => null,
        .integer => |n| @intCast(n),
        else => error.NotAnInteger,
    };
}

/// One `types` entry by group and label.
fn typeCase(root: std.json.Value, group: []const u8, label: []const u8) FixtureError!std.json.Value {
    for (try array(root, "types")) |entry| {
        if (!std.mem.eql(u8, try text(entry, "group"), group)) continue;
        if (std.mem.eql(u8, try text(entry, "label"), label)) return entry;
    }
    return error.NoCase;
}

/// JavaScript's `String.length`: UTF-16 code units, the unit `maxChars` counts.
fn jsLength(value: []const u8) usize {
    var units: usize = 0;
    var i: usize = 0;
    while (i < value.len) {
        const len = std.unicode.utf8ByteSequenceLength(value[i]) catch 1;
        if (i + len > value.len) return units + 1;
        const cp: u21 = std.unicode.utf8Decode(value[i..][0..len]) catch return units + 1;
        units += if (cp > 0xffff) 2 else 1;
        i += len;
    }
    return units;
}

/// Every entry of a group, against Pi: the budgeted render and the unlimited one.
fn expectGroup(a: std.mem.Allocator, root: std.json.Value, group: []const u8) !void {
    var seen: usize = 0;
    for (try array(root, "types")) |entry| {
        if (!std.mem.eql(u8, try text(entry, "group"), group)) continue;
        seen += 1;
        const label = try text(entry, "label");
        const schema = try schemaText(a, field(entry, "schema"));
        const actual = try decl.schemaToType(a, schema, try maxChars(entry));
        testing.expectEqualStrings(try text(entry, "type"), actual) catch |err| {
            std.debug.print("CM3 {s}/{s}: expected {s}, got {s}\n", .{ group, label, try text(entry, "type"), actual });
            return err;
        };
        try testing.expectEqual(try integer(entry, "units"), jsLength(actual));
        // The same schema with no budget: what the tags rendered before the budget cut them.
        try testing.expectEqualStrings(try text(entry, "unlimitedType"), try decl.schemaToType(a, schema, null));
        // A budgeted render that is not `unknown` fits its budget.
        if (try maxChars(entry)) |budget| {
            if (!std.mem.eql(u8, actual, "unknown")) try testing.expect(jsLength(actual) <= budget);
        }
    }
    try testing.expect(seen > 0);
}

/// A `decl.Tool` from a `signatures` or `samples` entry: `null` is Pi's `undefined`.
fn toolFromFixture(a: std.mem.Allocator, entry: std.json.Value) !decl.Tool {
    const input = field(entry, "inputSchema");
    const output = field(entry, "outputSchema");
    const description = field(entry, "description");
    return .{
        .name = try text(entry, "name"),
        .description = if (description == .null) null else try text(entry, "description"),
        .input_schema = if (input == .null) null else try schemaText(a, input),
        .output_schema = if (output == .null) null else try schemaText(a, output),
    };
}

test "CM3 decl: an identifier turns non-JS characters into _" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var parsed = try std.json.parseFromSlice(std.json.Value, a, fixture_text, .{});
    defer parsed.deinit();
    const root = parsed.value;

    const cases = try array(root, "identifiers");
    try testing.expect(cases.len >= 15);
    for (cases) |entry| {
        const name = try text(entry, "name");
        const expected = try text(entry, "identifier");
        const actual = try decl.toCodemodeIdentifier(a, name);
        testing.expectEqualStrings(expected, actual) catch |err| {
            std.debug.print("CM3 identifier \"{s}\": expected \"{s}\", got \"{s}\"\n", .{ name, expected, actual });
            return err;
        };
    }

    // The cases the package names, spelled out: `my-tool` → `my_tool`, `mcp__docs__search`
    // unchanged, `""` → `_`, `2fa` → `_fa`.
    try testing.expectEqualStrings("my_tool", try decl.toCodemodeIdentifier(a, "my-tool"));
    try testing.expectEqualStrings("mcp__docs__search", try decl.toCodemodeIdentifier(a, "mcp__docs__search"));
    try testing.expectEqualStrings("_", try decl.toCodemodeIdentifier(a, ""));
    try testing.expectEqualStrings("_fa", try decl.toCodemodeIdentifier(a, "2fa"));
}

test "CM3 decl: a string-only schema renders a TypeScript string" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var parsed = try std.json.parseFromSlice(std.json.Value, a, fixture_text, .{});
    defer parsed.deinit();
    const root = parsed.value;

    // Pi's bounds, so a change to any of them is visible here.
    try testing.expectEqual(try integer(root, "defaultInputSchemaMaxChars"), decl.DEFAULT_INPUT_SCHEMA_MAX_CHARS);
    try testing.expectEqual(try integer(root, "maxRefExpansions"), decl.MAX_REF_EXPANSIONS);
    try testing.expectEqual(try integer(root, "maxTagChars"), decl.MAX_TAG_CHARS);

    // `{type:"string"}` → `string`, and the scalar family around it (the boolean schemas, type
    // unions, unknown types).
    try testing.expectEqualStrings("string", try decl.schemaToType(a, "{\"type\":\"string\"}", null));
    try testing.expectEqualStrings("unknown", try decl.schemaToType(a, "{\"type\":\"string\"}", 0));
    try expectGroup(a, root, "strings");

    // `renderToolOutputType(undefined)` → `unknown`: a tool without an output schema resolves to
    // its text, which Pi does not render as a type.
    try testing.expectEqualStrings("unknown", try decl.renderToolOutputType(a, null));
    for (try array(root, "outputTypes")) |entry| {
        const schema = field(entry, "schema");
        const actual = try decl.renderToolOutputType(a, if (schema == .null) null else try schemaText(a, schema));
        try testing.expectEqualStrings(try text(entry, "type"), actual);
    }
}

test "CM3 decl: objects render on one line with sorted properties and ? for optional" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var parsed = try std.json.parseFromSlice(std.json.Value, a, fixture_text, .{});
    defer parsed.deinit();

    try testing.expectEqualStrings(
        "{ a: string; b?: number; }",
        try decl.schemaToType(a, "{\"type\":\"object\",\"required\":[\"a\"],\"properties\":{\"b\":{\"type\":\"number\"},\"a\":{\"type\":\"string\"}}}", null),
    );
    try expectGroup(a, parsed.value, "objects");
}

test "CM3 decl: arrays and tuples render as Array<T> and [A, B]" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var parsed = try std.json.parseFromSlice(std.json.Value, a, fixture_text, .{});
    defer parsed.deinit();

    try expectGroup(a, parsed.value, "arrays");
}

test "CM3 decl: enum, const, anyOf/oneOf and allOf render as unions and intersections" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var parsed = try std.json.parseFromSlice(std.json.Value, a, fixture_text, .{});
    defer parsed.deinit();

    try expectGroup(a, parsed.value, "unions");
}

test "CM3 decl: a local $ref resolves, a recursive one renders unknown" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var parsed = try std.json.parseFromSlice(std.json.Value, a, fixture_text, .{});
    defer parsed.deinit();

    try expectGroup(a, parsed.value, "refs");
}

test "CM3 decl: a property with a description gets a comment and constraints become tags" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var parsed = try std.json.parseFromSlice(std.json.Value, a, fixture_text, .{});
    defer parsed.deinit();

    try expectGroup(a, parsed.value, "tags");
}

test "CM3 decl: a schema over the character budget renders without tags, then as unknown" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var parsed = try std.json.parseFromSlice(std.json.Value, a, fixture_text, .{});
    defer parsed.deinit();
    const root = parsed.value;

    try expectGroup(a, root, "budget");

    // The two fallbacks, named: a budget only the untagged render fits keeps the description and
    // loses the tags, a budget neither fits renders `unknown`, and no budget keeps everything.
    const cut = try typeCase(root, "budget", "tags-dropped");
    const schema = try schemaText(a, field(cut, "schema"));
    try testing.expectEqualStrings("{ a?: number; }", try decl.schemaToType(a, schema, 60));
    try testing.expect(std.mem.indexOf(u8, try decl.schemaToType(a, schema, null), "@minimum 123456789") != null);
    try testing.expectEqualStrings("unknown", try decl.schemaToType(a, schema, 5));
    try testing.expectEqualStrings(try text(cut, "unlimitedType"), try decl.schemaToType(a, schema, 16_000));
    // `maxChars` is inclusive: a type exactly at the limit is kept.
    try testing.expectEqualStrings("string", try decl.schemaToType(a, "{\"type\":\"string\"}", 6));
}

test "CM3 decl: a tool sample is Pi's description plus a ts code fence" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var parsed = try std.json.parseFromSlice(std.json.Value, a, fixture_text, .{});
    defer parsed.deinit();
    const root = parsed.value;

    // `renderToolSignature` (`declarations.js:64-69`) and `renderToolSample` (`:74-77`).
    for (try array(root, "signatures")) |entry| {
        const tool = try toolFromFixture(a, entry);
        const budget = field(entry, "inputMaxChars");
        const input_max: ?usize = if (budget == .null) null else @intCast(budget.integer);
        const actual = try decl.renderToolSignature(a, tool, input_max);
        testing.expectEqualStrings(try text(entry, "signature"), actual) catch |err| {
            std.debug.print("CM3 signature {s}: expected {s}, got {s}\n", .{ try text(entry, "label"), try text(entry, "signature"), actual });
            return err;
        };
    }
    for (try array(root, "samples")) |entry| {
        const tool = try toolFromFixture(a, entry);
        const actual = try decl.renderToolSample(a, tool, null);
        testing.expectEqualStrings(try text(entry, "sample"), actual) catch |err| {
            std.debug.print("CM3 sample {s}: expected {s}, got {s}\n", .{ try text(entry, "label"), try text(entry, "sample"), actual });
            return err;
        };
    }

    // The sample is the trimmed description, a blank line, and the `ts` fence around the
    // declaration; the description is optional.
    try testing.expectEqualStrings(
        "Read a file.\n\ncodemode tool declaration:\n```ts\ndeclare const tools: { read(args: { path: string; }): Promise<string>; };\n```",
        try decl.renderToolSample(a, .{
            .name = "read",
            .description = "  Read a file.  \n",
            .input_schema = "{\"type\":\"object\",\"required\":[\"path\"],\"properties\":{\"path\":{\"type\":\"string\"}}}",
            .output_schema = "{\"type\":\"string\"}",
        }, null),
    );
    try testing.expectEqualStrings(
        "\n\ncodemode tool declaration:\n```ts\ndeclare const tools: { bare(args: { [key: string]: unknown; }): Promise<unknown>; };\n```",
        try decl.renderToolSample(a, .{ .name = "bare", .input_schema = "{\"type\":\"object\"}" }, null),
    );
}

test "CM3 decl: the pi_defs schemas all render" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var parsed = try std.json.parseFromSlice(std.json.Value, a, fixture_text, .{});
    defer parsed.deinit();
    const root = parsed.value;

    const cases = try array(root, "piDefs");
    try testing.expectEqual(pi_defs.all.len, cases.len);
    for (cases, 0..) |entry, i| {
        const def = pi_defs.all[i];
        try testing.expectEqualStrings(def.name, try text(entry, "name"));

        // The expected type is Pi's render of the schema pz declares, so a difference in either
        // the renderer or the extracted schema shows up here.
        const rendered = try decl.schemaToType(a, def.parameters, decl.DEFAULT_INPUT_SCHEMA_MAX_CHARS);
        testing.expectEqualStrings(try text(entry, "parametersType"), rendered) catch |err| {
            std.debug.print("CM3 pi_defs {s}: expected {s}, got {s}\n", .{ def.name, try text(entry, "parametersType"), rendered });
            return err;
        };
        try testing.expect(!std.mem.eql(u8, rendered, ""));
        try testing.expect(jsLength(rendered) <= decl.DEFAULT_INPUT_SCHEMA_MAX_CHARS or std.mem.eql(u8, rendered, "unknown"));

        const output = field(entry, "outputSchema");
        if (def.output_schema_json) |schema| {
            try testing.expect(output != .null);
            try testing.expectEqualStrings(try text(entry, "outputType"), try decl.renderToolOutputType(a, schema));
        } else {
            try testing.expect(output == .null);
            try testing.expectEqualStrings("unknown", try decl.renderToolOutputType(a, null));
        }
    }

    // The MCP mock server's `echo` tool (`src/test/mcp_mock_server.zig:25`): the arguments an MCP
    // tool with an untyped schema arrives with.
    try testing.expectEqualStrings(
        try text(field(root, "mcpEcho"), "type"),
        try decl.schemaToType(a, "{\"type\":\"object\"}", decl.DEFAULT_INPUT_SCHEMA_MAX_CHARS),
    );
}
