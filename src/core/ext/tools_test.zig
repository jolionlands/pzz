//! X1a carriers and EH15 classification only; no tool dispatch/session storage.
const std = @import("std");
const oh: @import("ohsnap") = .{};
const tools = @import("tools.zig");
const a = std.testing.allocator;
const V = std.json.Value;
const reference = @embedFile("x1_registry_reference.json");

fn json(alloc: std.mem.Allocator, v: anytype) ![]const u8 {
    return std.json.Stringify.valueAlloc(alloc, v, .{ .emit_null_optional_fields = false });
}
fn strings(alloc: std.mem.Allocator, value: V) ![]const []const u8 {
    const out = try alloc.alloc([]const u8, value.array.items.len);
    for (out, value.array.items) |*slot, v| slot.* = v.string;
    return out;
}

test "X1a tools loader rows carry definitions source and prompt fields without normalization" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const root = try std.json.parseFromSliceLeaky(V, alloc, reference, .{});
    var checked: usize = 0;
    for (root.object.get("cases").?.array.items) |row| {
        if (!std.mem.eql(u8, row.object.get("layer").?.string, "loader")) continue;
        const registrations = row.object.get("observed").?.object.get("loader").?.object.get("registrations").?.array.items;
        for (registrations) |registration| {
            for (registration.object.get("tools").?.array.items) |value| {
                const src = value.object.get("sourceInfo").?.object;
                const snippet = value.object.get("promptSnippet").?;
                const guidelines = value.object.get("promptGuidelines").?;
                const entry: tools.RegEntry = .{
                    .definition = .{
                        .name = value.object.get("name").?.string,
                        .description = value.object.get("description").?.string,
                        .parameters = try json(alloc, value.object.get("parameters").?),
                        .prompt_snippet = if (snippet == .null) null else snippet.string,
                        .prompt_guidelines = if (guidelines == .null) null else try strings(alloc, guidelines),
                    },
                    .source_info = .{
                        .path = src.get("path").?.string, .source = src.get("source").?.string,
                        .scope = src.get("scope").?.string, .origin = src.get("origin").?.string,
                        .baseDir = src.get("baseDir").?.string,
                    },
                };
                const clone = try entry.clone(alloc);
                const info = clone.info();
                const def = clone.promptDef();
                const got = .{
                    .name = info.name, .description = info.description,
                    .parameters = try std.json.parseFromSliceLeaky(V, alloc, info.parameters, .{}),
                    .promptSnippet = def.prompt_snippet, .promptGuidelines = def.prompt_guidelines,
                    .sourceInfo = info.sourceInfo,
                };
                // The loader emits explicit nulls; match its shape for this comparison.
                const expected_json = try std.json.Stringify.valueAlloc(alloc, value, .{});
                const got_json = try std.json.Stringify.valueAlloc(alloc, got, .{});
                try oh.snap(@src(), expected_json).diff(got_json, true);
                try std.testing.expect(entry.definition.name.ptr != clone.definition.name.ptr);
                try std.testing.expect(entry.definition.parameters.ptr != clone.definition.parameters.ptr);
                try std.testing.expect(entry.source_info.path.ptr != clone.source_info.path.ptr);
                checked += 1;
            }
        }
    }
    // 23 tool observations across the eight accepted loader rows; not 23
    // lifecycle cases (those eight lifecycle cases remain explicitly deferred).
    try std.testing.expectEqual(@as(usize, 23), checked);
}

test "X1a tools EH15 returned failure differs from thrown without claiming storage integration" {
    const rows = [_]tools.Outcome{
        .{ .text = "ok" },
        .{ .text = "returned failure", .kind = .returned_failure, .details_json = "{\"reason\":\"remote\"}" },
        .{ .text = "throw", .kind = .thrown, .details_json = "{\"discard\":true}" },
    };
    const View = struct { kind: tools.Outcome.Kind, is_error: bool, details: ?[]const u8 };
    var views: [rows.len]View = undefined;
    for (rows, &views) |row, *view| view.* = .{ .kind = row.kind, .is_error = row.isError(), .details = row.details() };
    const actual = try json(a, views);
    defer a.free(actual);
    try oh.snap(@src(),
        \\[{"kind":"ok","is_error":false},{"kind":"returned_failure","is_error":false,"details":"{\"reason\":\"remote\"}"},{"kind":"thrown","is_error":true,"details":"{}"}]
    ).diff(actual, true);
}

/// A refusal must be decided from lengths alone: the first allocation attempt
/// would otherwise prove that the oversized payload was copied first.
fn expectRefusedBeforeAllocation(entry: tools.RegEntry) !void {
    var denied = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    try std.testing.expectError(error.InputTooLarge, entry.clone(denied.allocator()));
    try std.testing.expectEqual(@as(usize, 0), denied.allocated_bytes);
}

/// Every text byte one clone copies: the explicit expectation for the
/// per-definition payload budget.
fn rawPayloadBytes(entry: tools.RegEntry) usize {
    const def = entry.definition;
    var bytes = def.name.len + def.description.len + def.parameters.len;
    if (def.prompt_snippet) |text| bytes += text.len;
    if (def.prompt_guidelines) |guides| for (guides) |guide| {
        bytes += guide.len;
    };
    const src = entry.source_info;
    bytes += src.path.len + src.source.len + src.scope.len + src.origin.len;
    if (src.baseDir) |dir| bytes += dir.len;
    return bytes;
}

// Authored pz resource boundaries, not additional actual-Pi reference rows.
test "X1a tools individual guideline bytes are bounded before clone allocation" {
    var text: [4097]u8 = undefined;
    @memset(&text, 'g');
    var entry: tools.RegEntry = .{
        .definition = .{ .name = "bytes", .description = "bytes", .parameters = "{}", .prompt_guidelines = &.{text[0..4096]} },
        .source_info = .{ .path = "bytes.ts", .source = "local" },
    };
    const at_limit = try entry.clone(a);
    defer at_limit.deinitOwned(a);
    try std.testing.expectEqual(@as(usize, 4096), at_limit.definition.prompt_guidelines.?[0].len);
    entry.definition.prompt_guidelines = &.{&text};
    try expectRefusedBeforeAllocation(entry);
}

test "X1a tools per-definition guideline bytes are bounded before clone allocation" {
    var text: [4096]u8 = undefined;
    @memset(&text, 'g');
    const guides = [_][]const u8{ &text, &text, &text, &text, "g" };
    var entry: tools.RegEntry = .{
        .definition = .{ .name = "bytes", .description = "bytes", .parameters = "{}", .prompt_guidelines = guides[0..4] },
        .source_info = .{ .path = "bytes.ts", .source = "local" },
    };
    const at_limit = try entry.clone(a);
    defer at_limit.deinitOwned(a);
    var bytes: usize = 0;
    for (at_limit.definition.prompt_guidelines.?) |guide| bytes += guide.len;
    try std.testing.expectEqual(@as(usize, 16_384), bytes);
    entry.definition.prompt_guidelines = &guides;
    try expectRefusedBeforeAllocation(entry);
}

// Authored pz resource boundary, not an actual-Pi reference row. The largest
// real definition in the owner's snapshot is pi-subagents, whose own custom tool
// description ceiling is 50 KiB (plugins/npm/pi-subagents/src/extension/
// tool-description.js:6 `CUSTOM_TOOL_DESCRIPTION_MAX_BYTES = 50 * 1024`), and
// its built-in description plus the sampled guidelines is a few KiB more. The
// per-definition payload budget therefore has to clear 50 KiB with real
// headroom and still refuse a process-scale definition BEFORE clone allocation:
// a bound on guidelines alone would let 256 descriptions through.
test "X1a tools definition payload bytes are bounded before clone allocation" {
    const budget = tools.max_definition_bytes;
    var text: [budget]u8 = undefined;
    @memset(&text, 'p');
    var entry: tools.RegEntry = .{
        .definition = .{ .name = "payload", .description = "", .parameters = "{}" },
        .source_info = .{ .path = "payload.ts", .source = "local", .baseDir = "extensions" },
    };
    // Fill the description so every other field keeps its real bytes: exactly
    // one payload budget, accepted.
    const fill = budget - rawPayloadBytes(entry);
    entry.definition.description = text[0..fill];
    const at_limit = try entry.clone(a);
    defer at_limit.deinitOwned(a);
    try std.testing.expectEqual(@as(usize, budget), rawPayloadBytes(at_limit));
    // One byte over, refused from lengths alone.
    entry.definition.description = text[0 .. fill + 1];
    try expectRefusedBeforeAllocation(entry);
    // The budget is on the definition, not on one field: three fields that are
    // each individually legal can still add up past it, so no single-field cap
    // may stand in for it.
    const third = budget / 3;
    entry.definition.description = text[0..third];
    entry.definition.parameters = text[0..third];
    entry.definition.prompt_snippet = text[0..third];
    try std.testing.expect(rawPayloadBytes(entry) > budget);
    try expectRefusedBeforeAllocation(entry);
}

fn oomClone(alloc: std.mem.Allocator) !void {
    const entry: tools.RegEntry = .{ .definition = .{
        .name = "owned", .description = "description", .parameters = "{}",
        .prompt_snippet = "  raw\n snippet  ", .prompt_guidelines = &.{ "  raw  ", "raw", "" },
    }, .source_info = .{ .path = "extension.ts", .source = "local", .baseDir = "extensions" } };
    const got = try entry.clone(alloc);
    defer got.deinitOwned(alloc);
    try std.testing.expectEqualStrings(entry.definition.prompt_snippet.?, got.definition.prompt_snippet.?);
}

test "X1a tools clone allocation failures propagate" {
    try std.testing.checkAllAllocationFailures(a, oomClone, .{});
}
