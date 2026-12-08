//! CORE-A1: the Pi 0.85.1 built-in tool definitions and the active tool set.
//!
//! `pi_tools_reference.json` is `request-diff-r1/oracle/tools_reference.json`
//! (tools_oracle.mjs against the installed `dist/core/tools/index.js`). Every definition
//! field of `pi_defs.zig` is compared with it; the selection rules are the ones of
//! `dist/core/sdk.js` `createAgentSession` and `agent-session.js` `_refreshToolRegistry`.
const std = @import("std");
const tools = @import("pi_tools.zig");
const prompt = @import("../pi_prompt.zig");
const tz = @import("../tools.zig");
const shared = @import("shared.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

const reference = @embedFile("pi_tools_reference.json");

/// Pinned: Pi 0.85.1 registers exactly these builtin definitions.
const def_count: usize = 8;

fn str(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const value = obj.get(key) orelse return null;
    return switch (value) {
        .string => |s| s,
        else => null,
    };
}

test "CA1T definitions: every field equals the oracle, parameters byte for byte" {
    const alloc = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(Value, alloc, reference, .{});
    defer parsed.deinit();
    const rows = parsed.value.object.get("tools").?.array.items;
    try std.testing.expectEqual(def_count, rows.len);
    try std.testing.expectEqual(def_count, tools.defs.all.len);
    for (rows, tools.defs.all) |row, def| {
        const name = str(row.object, "name").?;
        errdefer std.debug.print("definition: {s}\n", .{name});
        try std.testing.expectEqualStrings(name, def.name);
        try std.testing.expectEqualStrings(str(row.object, "description").?, def.description);
        // JSON.stringify of the parsed schema: compact, key order preserved.
        const compact = try std.json.Stringify.valueAlloc(alloc, row.object.get("parameters").?, .{});
        defer alloc.free(compact);
        try std.testing.expectEqualStrings(compact, def.parameters);
        if (str(row.object, "promptSnippet")) |snippet| {
            try std.testing.expect(def.snippet != null);
            try std.testing.expectEqualStrings(snippet, def.snippet.?);
        } else {
            try std.testing.expect(def.snippet == null);
        }
        switch (row.object.get("promptGuidelines").?) {
            .array => |list| {
                try std.testing.expectEqual(list.items.len, def.guidelines.len);
                for (list.items, def.guidelines) |expected, got| try std.testing.expectEqualStrings(expected.string, got);
            },
            else => try std.testing.expectEqual(@as(usize, 0), def.guidelines.len),
        }
    }
}

test "CA1T definitions: every Pi built-in tool has a pz executor (slice C landed grep, find, ls, powershell)" {
    var supported: [def_count]bool = undefined;
    for (&supported, tools.defs.all) |*slot, def| slot.* = def.supported;
    try std.testing.expectEqualSlices(bool, &.{ true, true, true, true, true, true, true, true }, &supported);
    try std.testing.expectEqualStrings("powershell", tools.defs.all[2].name);
    try std.testing.expect(tools.firstUnsupported(&.{ "read", "grep", "ls", "find" }) == null);
    try std.testing.expect(tools.firstUnsupported(&.{ "bash", "powershell" }) == null);
    try std.testing.expect(tools.firstUnsupported(&.{ "read", "bash", "edit", "write", "web_fetch", "todo_write" }) == null);
}

test "CA1T prompt definitions: snippets and guidelines feed the system prompt assembly" {
    const alloc = std.testing.allocator;
    const defs = tools.promptDefs();
    var assembled = try prompt.assemble(alloc, &defs, &.{ "read", "bash", "edit", "write" });
    defer assembled.deinit();
    try std.testing.expectEqual(@as(usize, 4), assembled.selected_tools.len);
    try std.testing.expectEqual(@as(usize, 4), assembled.tool_snippets.len);
    try std.testing.expectEqualStrings("Read file contents", assembled.tool_snippets[0].text);
    // read 1 + bash 1 + edit 4 + write 1.
    var total: usize = 0;
    for (assembled.tool_guidelines) |entry| total += entry.guidelines.len;
    try std.testing.expectEqual(@as(usize, 7), total);
    var nongrep = try prompt.assemble(alloc, &defs, &.{ "grep", "find", "ls", "web_fetch" });
    defer nongrep.deinit();
    // grep, find and ls have snippets and no guidelines; web_fetch is not a builtin.
    try std.testing.expectEqual(@as(usize, 3), nongrep.selected_tools.len);
    for (nongrep.tool_guidelines) |entry| try std.testing.expectEqual(@as(usize, 0), entry.guidelines.len);
}

fn expectNames(want: []const []const u8, active: tools.Active) !void {
    try std.testing.expectEqual(want.len, active.names.len);
    for (want, active.names) |expected, got| try std.testing.expectEqualStrings(expected, got);
}

const ext_all = [_][]const u8{ "todo_write", "todo_read", "web_fetch" };

test "CA1T selection: Pi defaults are read, bash, edit, write, then every extension tool" {
    const alloc = std.testing.allocator;
    var plain = try tools.resolveActive(alloc, .{}, &.{});
    defer plain.deinit();
    try expectNames(&.{ "read", "bash", "edit", "write" }, plain);
    var with_ext = try tools.resolveActive(alloc, .{}, &ext_all);
    defer with_ext.deinit();
    try expectNames(&.{ "read", "bash", "edit", "write", "todo_write", "todo_read", "web_fetch" }, with_ext);
}

test "CA1T selection: --tools is an ordered allow-list over builtins and extension tools" {
    const alloc = std.testing.allocator;
    var swapped = try tools.resolveActive(alloc, .{ .tools = &.{ "write", "read" } }, &ext_all);
    defer swapped.deinit();
    try expectNames(&.{ "write", "read" }, swapped);
    var everything = try tools.resolveActive(alloc, .{ .tools = &.{ "read", "bash", "edit", "write", "grep", "find", "ls" } }, &ext_all);
    defer everything.deinit();
    try expectNames(&.{ "read", "bash", "edit", "write", "grep", "find", "ls" }, everything);
    var ext_first = try tools.resolveActive(alloc, .{ .tools = &.{ "web_fetch", "read", "read" } }, &ext_all);
    defer ext_first.deinit();
    try expectNames(&.{ "web_fetch", "read" }, ext_first);
    var shells = try tools.resolveActive(alloc, .{ .tools = &.{ "bash", "powershell" } }, &.{});
    defer shells.deinit();
    try expectNames(&.{ "bash", "powershell" }, shells);
}

test "CA1T selection: names Pi does not register are ignored and reported" {
    const alloc = std.testing.allocator;
    var unknown = try tools.resolveActive(alloc, .{ .tools = &.{ "nope", "read", "todo_read" } }, &.{});
    defer unknown.deinit();
    try expectNames(&.{"read"}, unknown);
    try std.testing.expectEqual(@as(usize, 2), unknown.ignored.len);
    try std.testing.expectEqualStrings("nope", unknown.ignored[0]);
    try std.testing.expectEqualStrings("todo_read", unknown.ignored[1]);
    var none_ignored = try tools.resolveActive(alloc, .{}, &.{});
    defer none_ignored.deinit();
    try std.testing.expectEqual(@as(usize, 0), none_ignored.ignored.len);
}

test "CA1T selection: --no-tools, --no-builtin-tools and --exclude-tools" {
    const alloc = std.testing.allocator;
    var no_tools = try tools.resolveActive(alloc, .{ .no_tools = true }, &ext_all);
    defer no_tools.deinit();
    try expectNames(&.{}, no_tools);
    var no_builtin = try tools.resolveActive(alloc, .{ .no_builtin_tools = true }, &ext_all);
    defer no_builtin.deinit();
    try expectNames(&.{ "todo_write", "todo_read", "web_fetch" }, no_builtin);
    var excluded = try tools.resolveActive(alloc, .{ .exclude = &.{ "bash", "web_fetch" } }, &ext_all);
    defer excluded.deinit();
    try expectNames(&.{ "read", "edit", "write", "todo_write", "todo_read" }, excluded);
    // --tools wins over --no-tools, and an exclusion wins over --tools.
    var tools_wins = try tools.resolveActive(alloc, .{ .no_tools = true, .tools = &.{"read"} }, &ext_all);
    defer tools_wins.deinit();
    try expectNames(&.{"read"}, tools_wins);
    var exclusion_wins = try tools.resolveActive(alloc, .{ .tools = &.{ "read", "bash" }, .exclude = &.{"read"} }, &ext_all);
    defer exclusion_wins.deinit();
    try expectNames(&.{"bash"}, exclusion_wins);
}

test "CA1T selection: the profile's defaultTools replace the four defaults, --tools replaces them" {
    const alloc = std.testing.allocator;
    var configured = try tools.resolveActive(alloc, .{ .default_tools = &.{ "read", "grep" } }, &ext_all);
    defer configured.deinit();
    try expectNames(&.{ "read", "grep", "todo_write", "todo_read", "web_fetch" }, configured);
    var overridden = try tools.resolveActive(alloc, .{ .default_tools = &.{ "read", "grep" }, .tools = &.{"bash"} }, &ext_all);
    defer overridden.deinit();
    try expectNames(&.{"bash"}, overridden);
    var builtin_off = try tools.resolveActive(alloc, .{ .default_tools = &.{"read"}, .no_builtin_tools = true }, &ext_all);
    defer builtin_off.deinit();
    try expectNames(&.{ "todo_write", "todo_read", "web_fetch" }, builtin_off);
}

/// A published tool spec with nothing set, for the definition-building tests.
fn blankSpec() tz.Tool {
    return .{
        .kind = .bash,
        .desc = "",
        .params = &.{},
        .out = .{ .max_bytes = 1024, .stream = false },
        .timeout_ms = 0,
        .destructive = false,
    };
}

test "PI140-P01-tool-output-schema" {
    // Pi 1.4.0's `wrapToolDefinition` copies `outputSchema: definition.outputSchema` onto the
    // AgentTool the loop publishes (`pi-coding-agent/dist/core/tools/tool-definition-wrapper.js`).
    const bash_def = tools.defs.Def{
        .name = "bash",
        .description =
        \\Execute a bash command in the current working directory.
        ,
        .parameters =
        \\{"type":"object","required":["command"],"properties":{"command":{"type":"string"}}}
        ,
        .output_schema_json =
        \\{"type":"object","required":["output"],"properties":{"output":{"type":"string"}}}
        ,
        .snippet = null,
        .guidelines = &.{},
        .supported = true,
    };
    var published = blankSpec();
    tools.publishDefinition(&published, &bash_def);
    try std.testing.expectEqualStrings(bash_def.description, published.desc);
    try std.testing.expectEqualStrings(bash_def.parameters, published.schema_json.?);
    // The declared schema of the tool's `structuredContent` travels with the definition.
    try std.testing.expectEqualStrings(bash_def.output_schema_json.?, published.output_schema_json.?);
    try std.testing.expect(published.pi_args);

    // A definition without an `outputSchema` publishes none: absent, not an empty schema.
    const edit_def = tools.defs.Def{
        .name = "edit",
        .description =
        \\Edit a single file using exact text replacement.
        ,
        .parameters = "{}",
        .snippet = null,
        .guidelines = &.{},
        .supported = true,
    };
    var plain = blankSpec();
    plain.kind = .edit;
    tools.publishDefinition(&plain, &edit_def);
    try std.testing.expectEqualStrings(edit_def.description, plain.desc);
    try std.testing.expect(plain.output_schema_json == null);
}

test "PI140-P01-result-shape" {
    const a = std.testing.allocator;

    // An ok result is not an error: 1.4.0's `AgentToolResult.isError` is absent unless set.
    const ok = try shared.buildResult(a, "p01-ok", 0, try a.dupe(u8, "ok"), 1024, 2);
    try std.testing.expect(!ok.is_error);
    try std.testing.expect(ok.final == .ok);
    shared.deinitResult(a, ok);

    // `structured_json` is `AgentToolResult.structuredContent`. A borrowed payload is not freed by
    // the teardown: the bytes stay the caller's.
    const borrowed = try a.dupe(u8, "{\"output\":\"ok\"}");
    const borrowed_res: tz.Result = .{
        .call_id = "p01-borrowed",
        .started_at_ms = 0,
        .ended_at_ms = 0,
        .out = &.{},
        .structured_json = borrowed,
        .structured_owned = false,
        .final = .{ .ok = .{} },
    };
    shared.deinitResult(a, borrowed_res);
    try std.testing.expectEqualStrings("{\"output\":\"ok\"}", borrowed);
    a.free(borrowed);

    // With `structured_owned` the payload belongs to the result and the teardown releases it
    // (a leak fails the testing allocator). `is_error` rides beside it.
    const owned_res: tz.Result = .{
        .call_id = "p01-owned",
        .started_at_ms = 0,
        .ended_at_ms = 0,
        .out = &.{},
        .structured_json = try a.dupe(u8, "{\"exit_code\":1}"),
        .structured_owned = true,
        .is_error = true,
        .final = .{ .failed = .{ .code = 1, .kind = .exec, .msg = "Command exited with code 1" } },
    };
    try std.testing.expect(owned_res.is_error);
    shared.deinitResult(a, owned_res);
}

test "CA1T selection: a comma list is split and trimmed like Pi's argument parser" {
    const alloc = std.testing.allocator;
    const names = try tools.splitNames(alloc, " read , bash,,\tedit\u{00a0},");
    defer alloc.free(names);
    try std.testing.expectEqual(@as(usize, 3), names.len);
    try std.testing.expectEqualStrings("read", names[0]);
    try std.testing.expectEqualStrings("bash", names[1]);
    try std.testing.expectEqualStrings("edit", names[2]);
}
