//! B12: Pi 1.4.0's `constrainedSampling` on the built-in `read`, `bash`, `powershell`,
//! `edit` and `write` tools, and the request field each pi-ai dialect writer makes of it.
//!
//! The expected bytes are Pi 1.4.0's own. The strict schemas come from running
//! `.pi-ref/1.4.0/pi-ai/dist/api/constrained-sampling.js` (`makeStrictJsonSchema` plus
//! `JSON.stringify`) over the parameter schemas `pi_defs.zig` carries, under node 20; the
//! per-dialect framing is the `convertTools`/`convertResponsesTools`/`convertToolConfig`
//! shape quoted at each test.
const std = @import("std");
const testing = std.testing;
const cs = @import("constrained_sampling.zig");
const defs = @import("../tools/pi_defs.zig");
const api = @import("api.zig");

fn findDef(name: []const u8) defs.Def {
    for (defs.all) |def| {
        if (std.mem.eql(u8, def.name, name)) return def;
    }
    unreachable;
}

// ── The dialects ───────────────────────────────────────────────────────
//
// One Pi-mode request per dialect, with a single `read` tool that declares
// `{type:"json_schema", strict:"prefer"}`, against the request bytes Pi 1.4.0 writes.

const pi_wire = @import("pi_wire.zig");
const mistral = @import("mistral.zig");
const azure = @import("azure.zig");
const codex = @import("codex.zig");
const google = @import("google.zig");
const bedrock = @import("bedrock.zig");
const anthropic_pi = @import("anthropic_pi.zig");
const openai = @import("openai.zig");
const pi_messages = @import("pi_messages.zig");

/// `pi-defs.zig`'s `read` parameters: the plain schema.
const read_plain = @import("../tools/pi_defs.zig").all[0].parameters;

/// `makeStrictJsonSchema({...read parameters})`, `JSON.stringify`d — Pi's own bytes.
const read_strict =
    \\{"type":"object","required":["path","offset","limit"],"properties":{"path":{"type":"string","description":"Path to the file to read (relative or absolute)"},"offset":{"anyOf":[{"type":"number","description":"Line number to start reading from (1-indexed)"},{"type":"null"}]},"limit":{"anyOf":[{"type":"number","description":"Maximum number of lines to read"},{"type":"null"}]}},"additionalProperties":false}
;

fn readTool() api.Tool {
    return .{
        .name = "read",
        .desc = "R",
        .schema = read_plain,
        .constrained_sampling = .json_schema_prefer,
    };
}

fn plainTool() api.Tool {
    return .{ .name = "read", .desc = "R", .schema = read_plain };
}

fn chatMsgs() [2]api.Msg {
    return .{
        .{ .role = .system, .parts = &.{.{ .text = "SYS" }} },
        .{ .role = .user, .parts = &.{.{ .text = "hi" }} },
    };
}

fn expectHas(body: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, body, needle) == null) {
        std.debug.print("\n=== body ===\n{s}\n=== wanted ===\n{s}\n", .{ body, needle });
        return error.TestExpectedSubstring;
    }
}

fn expectHasNot(body: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, body, needle) != null) {
        std.debug.print("\n=== body ===\n{s}\n=== unwanted ===\n{s}\n", .{ body, needle });
        return error.TestUnexpectedSubstring;
    }
}

test "B12 constrained-sampling: mistral-conversations writes strict:true and the strict schema" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const msgs = chatMsgs();
    const spec: mistral.Spec = .{ .id = "mistral-large", .provider = "mistral" };
    const with_field = try mistral.writeBody(a, .{
        .model = "mistral-large",
        .provider = "mistral",
        .msgs = &msgs,
        .tools = &.{readTool()},
        .opts = .{ .thinking = .off },
        .pi_profile = true,
    }, &spec);
    try expectHas(with_field, "\"tools\":[{\"type\":\"function\",\"function\":{\"name\":\"read\",\"description\":\"R\",\"parameters\":" ++ read_strict ++ ",\"strict\":true}}]");
    // A tool with no constrained sampling keeps the plain schema and `strict: false`.
    const without = try mistral.writeBody(a, .{
        .model = "mistral-large",
        .provider = "mistral",
        .msgs = &msgs,
        .tools = &.{plainTool()},
        .opts = .{ .thinking = .off },
        .pi_profile = true,
    }, &spec);
    try expectHas(without, "\"parameters\":" ++ read_plain ++ ",\"strict\":false}}]");
}

test "B12 constrained-sampling: azure-openai-responses writes strict:true and the strict schema" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const msgs = chatMsgs();
    const spec: azure.Spec = .{ .id = "gpt-5.2", .provider = "azure", .base_url = "https://res.openai.azure.com" };
    var wire = try azure.resolve(a, spec, .{ .env = .{} });
    const with_field = try azure.writeBody(a, .{
        .model = "gpt-5.2",
        .provider = "azure",
        .msgs = &msgs,
        .tools = &.{readTool()},
        .opts = .{ .thinking = .off },
        .pi_profile = true,
    }, &wire);
    try expectHas(with_field, "\"tools\":[{\"type\":\"function\",\"name\":\"read\",\"description\":\"R\",\"parameters\":" ++ read_strict ++ ",\"strict\":true}]");
    // Azure's default is `supportsStrictMode: true`, so the flag is written either way.
    const without = try azure.writeBody(a, .{
        .model = "gpt-5.2",
        .provider = "azure",
        .msgs = &msgs,
        .tools = &.{plainTool()},
        .opts = .{ .thinking = .off },
        .pi_profile = true,
    }, &wire);
    try expectHas(without, "\"parameters\":" ++ read_plain ++ ",\"strict\":false}]");
}

test "B12 constrained-sampling: openai-codex-responses writes strict:true where it wrote null" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const msgs = chatMsgs();
    const spec: codex.Spec = .{ .model = "gpt-5.2-codex" };
    // codex's writer takes the tool set from the leading system message.
    const declared = [2]api.Msg{
        .{ .role = .system, .parts = &.{.{ .text = "SYS" }}, .tools_added = &.{readTool()} },
        .{ .role = .user, .parts = &.{.{ .text = "hi" }} },
    };
    const with_field = try codex.buildBody(a, .{
        .model = "gpt-5.2-codex",
        .provider = "openai",
        .msgs = &declared,
        .opts = .{ .thinking = .off },
        .pi_profile = true,
    }, spec);
    try expectHas(with_field, "\"tools\":[{\"type\":\"function\",\"name\":\"read\",\"description\":\"R\",\"parameters\":" ++ read_strict ++ ",\"strict\":true}]");
    const plain_declared = [2]api.Msg{
        .{ .role = .system, .parts = &.{.{ .text = "SYS" }}, .tools_added = &.{plainTool()} },
        .{ .role = .user, .parts = &.{.{ .text = "hi" }} },
    };
    const without = try codex.buildBody(a, .{
        .model = "gpt-5.2-codex",
        .provider = "openai",
        .msgs = &plain_declared,
        .opts = .{ .thinking = .off },
        .pi_profile = true,
    }, spec);
    try expectHas(without, "\"parameters\":" ++ read_plain ++ ",\"strict\":null}]");
    _ = msgs;
}

test "B12 constrained-sampling: google-generative-ai validates Gemini 3 and leaves 2.5 alone" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const msgs = chatMsgs();
    const gemini3 = try google.buildBodyFor(a, .{
        .model = "gemini-3-pro",
        .provider = "google",
        .msgs = &msgs,
        .tools = &.{readTool()},
        .opts = .{ .thinking = .off },
        .pi_profile = true,
    }, .{ .pi = true });
    try expectHas(gemini3, "\"functionDeclarations\":[{\"name\":\"read\",\"description\":\"R\",\"parametersJsonSchema\":" ++ read_strict ++ "}]");
    try expectHas(gemini3, "\"toolConfig\":{\"functionCallingConfig\":{\"mode\":\"VALIDATED\"}}");

    // Gemini 2.5 has no strict tool sampling: the schema stays as declared and no mode is set.
    const gemini25 = try google.buildBodyFor(a, .{
        .model = "gemini-2.5-pro",
        .provider = "google",
        .msgs = &msgs,
        .tools = &.{readTool()},
        .opts = .{ .thinking = .off },
        .pi_profile = true,
    }, .{ .pi = true });
    try expectHas(gemini25, "\"parametersJsonSchema\":" ++ read_plain ++ "}");
    try expectHasNot(gemini25, "toolConfig");
    try expectHasNot(gemini25, "additionalProperties");

    try testing.expect(google.supportsStrictToolSampling("gemini-3-pro"));
    try testing.expect(google.supportsStrictToolSampling("gemini-4-flash"));
    try testing.expect(google.supportsStrictToolSampling("gemini-live-3-1"));
    try testing.expect(!google.supportsStrictToolSampling("gemini-2.5-pro"));
    try testing.expect(!google.supportsStrictToolSampling("claude-sonnet-4-6"));
}

test "B12 constrained-sampling: openai-completions writes strict only for a strict-mode model" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const msgs = chatMsgs();
    const strict_wire = try pi_wire.resolve(a, .{
        .id = "m",
        .provider = "p",
        .base_url = "http://127.0.0.1:1/v1",
        .compat = .{ .entries = &.{.{ .key = "supportsStrictMode", .value = .{ .bool = true } }} },
    });
    const with_field = try pi_wire.writeBody(a, .{
        .model = "m",
        .msgs = &msgs,
        .tools = &.{readTool()},
        .opts = .{ .thinking = .off },
        .pi_profile = true,
    }, &strict_wire);
    try expectHas(with_field, "\"tools\":[{\"type\":\"function\",\"function\":{\"name\":\"read\",\"description\":\"R\",\"parameters\":" ++ read_strict ++ ",\"strict\":true}}]");

    // The detected default is `supportsStrictMode: false`: no `strict` key at all.
    const default_wire = try pi_wire.resolve(a, .{ .id = "m", .provider = "p", .base_url = "http://127.0.0.1:1/v1" });
    const without = try pi_wire.writeBody(a, .{
        .model = "m",
        .msgs = &msgs,
        .tools = &.{readTool()},
        .opts = .{ .thinking = .off },
        .pi_profile = true,
    }, &default_wire);
    try expectHas(without, "\"parameters\":" ++ read_plain ++ "}}]");
    try expectHasNot(without, "\"strict\"");
}

test "B12 constrained-sampling: openai-responses writes strict only when the compat allows" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const msgs = chatMsgs();
    const with_field = try openai.buildPiBody(a, .{
        .model = "gpt-5",
        .provider = "openai",
        .msgs = &msgs,
        .tools = &.{readTool()},
        .opts = .{ .thinking = .off },
        .pi_profile = true,
    }, .{ .supports_strict_mode = true });
    try expectHas(with_field, "\"tools\":[{\"type\":\"function\",\"name\":\"read\",\"description\":\"R\",\"parameters\":" ++ read_strict ++ ",\"strict\":true}]");

    const without = try openai.buildPiBody(a, .{
        .model = "gpt-5",
        .provider = "openai",
        .msgs = &msgs,
        .tools = &.{readTool()},
        .opts = .{ .thinking = .off },
        .pi_profile = true,
    }, .{});
    try expectHas(without, "\"parameters\":" ++ read_plain ++ "}]");
    try expectHasNot(without, "\"strict\"");
}

test "B12 constrained-sampling: anthropic-messages carries strict:true and the strict input_schema" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const msgs = chatMsgs();
    const strict_tools: api.PiModel = .{ .supports_strict_tools = true };
    const with_field = try anthropic_pi.buildBody(a, .{
        .model = "claude-sonnet-5",
        .provider = "anthropic",
        .msgs = &msgs,
        .tools = &.{readTool()},
        .opts = .{ .thinking = .off },
        .pi_profile = true,
        .pi_model = strict_tools,
    }, .{}, false);
    try expectHas(with_field, "{\"name\":\"read\",\"description\":\"R\",\"eager_input_streaming\":true,\"strict\":true,\"input_schema\":" ++ read_strict ++ ",\"cache_control\"");

    // Pi's default is `supportsStrictTools: false`, and its stock catalog never sets it.
    const without = try anthropic_pi.buildBody(a, .{
        .model = "claude-sonnet-5",
        .provider = "anthropic",
        .msgs = &msgs,
        .tools = &.{readTool()},
        .opts = .{ .thinking = .off },
        .pi_profile = true,
        .pi_model = .{},
    }, .{}, false);
    try expectHasNot(without, "\"strict\"");
    try expectHasNot(without, "additionalProperties");
}

test "B12 constrained-sampling: bedrock-converse-stream writes toolSpec.strict and the strict json" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const msgs = chatMsgs();
    const spec: bedrock.Spec = .{ .id = "anthropic.claude-opus-4-7-v1:0", .provider = "amazon-bedrock", .supports_strict_mode = true };
    const with_field = try bedrock.writeBody(a, .{
        .model = "anthropic.claude-opus-4-7-v1:0",
        .provider = "amazon-bedrock",
        .msgs = &msgs,
        .tools = &.{readTool()},
        .opts = .{ .thinking = .off },
        .pi_profile = true,
    }, &spec);
    try expectHas(with_field, "\"toolSpec\":{\"name\":\"read\",\"description\":\"R\",\"inputSchema\":{\"json\":" ++ read_strict ++ "},\"strict\":true}");

    // Pi's default is `supportsStrictMode: false` for this api: no strict schema, no flag.
    const default_spec: bedrock.Spec = .{ .id = "anthropic.claude-opus-4-7-v1:0", .provider = "amazon-bedrock" };
    const without = try bedrock.writeBody(a, .{
        .model = "anthropic.claude-opus-4-7-v1:0",
        .provider = "amazon-bedrock",
        .msgs = &msgs,
        .tools = &.{plainTool()},
        .opts = .{ .thinking = .off },
        .pi_profile = true,
    }, &default_spec);
    try expectHas(without, "\"inputSchema\":{\"json\":" ++ read_plain ++ "}}");
    try expectHasNot(without, "\"strict\"");
}

test "B12 constrained-sampling: pi-messages is unchanged, and no field leaks into its tools" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const msgs = chatMsgs();
    const spec: pi_messages.Spec = .{ .id = "pi-test" };
    const body = try pi_messages.writeBody(a, .{
        .model = "pi-test",
        .provider = "pi",
        .msgs = &msgs,
        .tools = &.{readTool()},
        .opts = .{ .thinking = .off },
        .pi_profile = true,
    }, spec, .{});
    try expectHas(body, "\"toolsAdded\":[{\"name\":\"read\",\"description\":\"R\",\"parameters\":" ++ read_plain ++ "}]");
    try expectHasNot(body, "constrainedSampling");
    try expectHasNot(body, "additionalProperties");
}


fn strictOf(a: std.mem.Allocator, schema: []const u8) ![]const u8 {
    return cs.makeStrict(a, schema, null);
}

test "B12 constrained-sampling: read's strict schema is Pi's bytes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings(
        \\{"type":"object","required":["path","offset","limit"],"properties":{"path":{"type":"string","description":"Path to the file to read (relative or absolute)"},"offset":{"anyOf":[{"type":"number","description":"Line number to start reading from (1-indexed)"},{"type":"null"}]},"limit":{"anyOf":[{"type":"number","description":"Maximum number of lines to read"},{"type":"null"}]}},"additionalProperties":false}
    , try strictOf(arena.allocator(), findDef("read").parameters));
}

test "B12 constrained-sampling: bash's strict schema is Pi's bytes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings(
        \\{"type":"object","required":["command","timeout"],"properties":{"command":{"type":"string","description":"Shell command to execute"},"timeout":{"anyOf":[{"type":"number","description":"Timeout in seconds (optional, no default timeout)"},{"type":"null"}]}},"additionalProperties":false}
    , try strictOf(arena.allocator(), findDef("bash").parameters));
}

test "B12 constrained-sampling: powershell shares bash's strict schema" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings(
        \\{"type":"object","required":["command","timeout"],"properties":{"command":{"type":"string","description":"Shell command to execute"},"timeout":{"anyOf":[{"type":"number","description":"Timeout in seconds (optional, no default timeout)"},{"type":"null"}]}},"additionalProperties":false}
    , try strictOf(arena.allocator(), findDef("powershell").parameters));
}

test "B12 constrained-sampling: edit's nested items object turns strict too" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings(
        \\{"type":"object","required":["path","edits"],"properties":{"path":{"type":"string","description":"Path to the file to edit (relative or absolute)"},"edits":{"type":"array","items":{"type":"object","required":["oldText","newText"],"properties":{"oldText":{"type":"string","description":"Exact text for one targeted replacement. It must be unique in the original file and must not overlap with any other edits[].oldText in the same call."},"newText":{"type":"string","description":"Replacement text for this targeted edit."}},"additionalProperties":false},"description":"One or more targeted replacements. Each edit is matched against the original file, not incrementally. Do not include overlapping or nested edits. If two changes touch the same block or nearby lines, merge them into one edit instead."}},"additionalProperties":false}
    , try strictOf(arena.allocator(), findDef("edit").parameters));
}

test "B12 constrained-sampling: write's strict schema is Pi's bytes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings(
        \\{"type":"object","required":["path","content"],"properties":{"path":{"type":"string","description":"Path to the file to write (relative or absolute)"},"content":{"type":"string","description":"Content to write to the file"}},"additionalProperties":false}
    , try strictOf(arena.allocator(), findDef("write").parameters));
}

test "B12 constrained-sampling: prefer keeps the plain schema when it cannot convert" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // `$ref` anywhere is outside the strict subset.
    const with_ref = "{\"type\":\"object\",\"properties\":{\"p\":{\"$ref\":\"#/defs/p\"}}}";
    try testing.expectError(error.Unsupported, cs.makeStrict(a, with_ref, null));
    const kept = try cs.parameters(a, .json_schema_prefer, with_ref, true, null);
    try testing.expect(!kept.strict);
    try testing.expectEqualStrings(with_ref, kept.parameters);

    // A root that is not an object schema is refused as well.
    try testing.expectError(error.Unsupported, cs.makeStrict(a, "{\"type\":\"string\"}", null));
    // So is a required key the properties do not list.
    try testing.expectError(error.Unsupported, cs.makeStrict(a, "{\"type\":\"object\",\"required\":[\"x\"],\"properties\":{}}", null));
    // Boolean schemas, tuple items and structured unions are outside the subset.
    try testing.expectError(error.Unsupported, cs.makeStrict(a, "true", null));
    try testing.expectError(error.Unsupported, cs.makeStrict(a, "{\"type\":\"object\",\"properties\":{\"t\":{\"type\":\"array\",\"items\":[{\"type\":\"string\"}]}}}", null));
    try testing.expectError(error.Unsupported, cs.makeStrict(a, "{\"type\":\"object\",\"properties\":{\"u\":{\"anyOf\":[{\"type\":\"object\",\"properties\":{}},{\"type\":\"string\"}]}}}", null));
}

test "B12 constrained-sampling: a gated dialect and a plain tool never convert" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const schema = findDef("read").parameters;
    // The dialect's gate is off (`compat.supportsStrictMode` false, the default).
    const gated = try cs.parameters(a, .json_schema_prefer, schema, false, null);
    try testing.expect(!gated.strict);
    try testing.expectEqualStrings(schema, gated.parameters);
    // A tool that declares no constrained sampling.
    const plain = try cs.parameters(a, .none, schema, true, null);
    try testing.expect(!plain.strict);
    try testing.expectEqualStrings(schema, plain.parameters);
    // The converted path returns the strict bytes and `strict == true`.
    const converted = try cs.parameters(a, .json_schema_prefer, schema, true, null);
    try testing.expect(converted.strict);
    try testing.expect(std.mem.endsWith(u8, converted.parameters, "\"additionalProperties\":false}"));
}

test "B12 constrained-sampling: anthropic's keyword rule falls a prefer tool back" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The builtin schemas carry none of Anthropic's rejected keywords.
    const read_tool = try cs.parameters(a, .json_schema_prefer, findDef("read").parameters, true, cs.anthropicReject);
    try testing.expect(read_tool.strict);

    // `minimum` is rejected outright; `format` only for a format Anthropic accepts.
    try testing.expectError(error.Unsupported, cs.makeStrict(
        a,
        "{\"type\":\"object\",\"properties\":{\"n\":{\"type\":\"number\",\"minimum\":1}}}",
        cs.anthropicReject,
    ));
    _ = try cs.makeStrict(a, "{\"type\":\"object\",\"properties\":{\"d\":{\"type\":\"string\",\"format\":\"date-time\"}}}", cs.anthropicReject);
    try testing.expectError(error.Unsupported, cs.makeStrict(
        a,
        "{\"type\":\"object\",\"properties\":{\"d\":{\"type\":\"string\",\"format\":\"binary\"}}}",
        cs.anthropicReject,
    ));
    // `minItems` is fine at 0 and 1, rejected above.
    _ = try cs.makeStrict(a, "{\"type\":\"object\",\"properties\":{\"l\":{\"type\":\"array\",\"items\":{\"type\":\"string\"},\"minItems\":1}}}", cs.anthropicReject);
    try testing.expectError(error.Unsupported, cs.makeStrict(
        a,
        "{\"type\":\"object\",\"properties\":{\"l\":{\"type\":\"array\",\"items\":{\"type\":\"string\"},\"minItems\":2}}}",
        cs.anthropicReject,
    ));
}

test "B12 constrained-sampling: the five builtin tools declare the field, the others none" {
    const carriers = [_][]const u8{ "read", "bash", "powershell", "edit", "write" };
    for (defs.all) |def| {
        var carried = false;
        for (carriers) |name| {
            if (std.mem.eql(u8, def.name, name)) carried = true;
        }
        const want: cs.Sampling = if (carried) .json_schema_prefer else .none;
        try testing.expectEqual(want, def.constrained_sampling);
        if (carried) {
            try testing.expectEqualStrings(
                "{\"type\":\"json_schema\",\"strict\":\"prefer\"}",
                def.constrained_sampling.jsonText().?,
            );
        } else {
            try testing.expect(def.constrained_sampling.jsonText() == null);
        }
    }
}

test "B12 constrained-sampling: a published tool carries the field into the request" {
    const tools = @import("../tools.zig");
    var spec: tools.Tool = .{
        .kind = .read,
        .desc = "",
        .params = &.{},
        .out = .{ .max_bytes = 0, .stream = false },
        .timeout_ms = 0,
        .destructive = false,
    };
    const pi_tools = @import("../tools/pi_tools.zig");
    pi_tools.publishDefinition(&spec, &findDef("read"));
    try testing.expectEqual(cs.Sampling.json_schema_prefer, spec.constrained_sampling);
    const carried: api.Tool = .{
        .name = "read",
        .desc = spec.desc,
        .schema = spec.schema_json.?,
        .constrained_sampling = spec.constrained_sampling,
    };
    try testing.expectEqual(cs.Sampling.json_schema_prefer, carried.constrained_sampling);
}
