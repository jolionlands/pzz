//! Selected raw contexts and detached assistant replay against the pinned oracle.
//! These six rows do not qualify unrelated compaction-summary prompt formatting.
const std = @import("std");
const pi = @import("pi_format.zig");
const codec = @import("pi_json.zig");
const interop = @import("pi_interop.zig");
const schema = @import("schema.zig");
const api = @import("../providers/api.zig");
const wire = @import("../providers/pi_wire.zig");
const pj = @import("../pi_stream_json.zig");
const fixture = @import("../providers/c06_thinking_wire_test.zig");
const oh = @import("ohsnap"){};
const a = std.testing.allocator;

fn graph(alloc: std.mem.Allocator, value: std.json.Value) !pj.Value {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try codec.write(&out.writer, value, 64);
    // Decode into the test arena before the writer buffer is released.
    const document = try codec.parseLeaky(alloc, out.written(), .{});
    return graphFromDocument(alloc, document);
}

fn graphFromDocument(alloc: std.mem.Allocator, value: std.json.Value) anyerror!pj.Value {
    return switch (value) {
        .null => .null,
        .bool => |b| .{ .bool = b },
        .string => |s| .{ .string = s },
        .integer => |n| .{ .number = @floatFromInt(n) },
        .float => |n| .{ .number = n },
        .number_string => |s| .{ .number = try std.fmt.parseFloat(f64, s) },
        .array => |items| blk: {
            const out = try alloc.alloc(pj.Value, items.items.len);
            for (items.items, out) |item, *dst| dst.* = try graphFromDocument(alloc, item);
            break :blk .{ .array = out };
        },
        .object => |object| blk: {
            var out: pj.Object = .{};
            for (object.keys(), object.values()) |key, value_child| try out.properties.put(alloc, key, try graphFromDocument(alloc, value_child));
            break :blk .{ .object = out };
        },
    };
}

fn rawSession(alloc: std.mem.Allocator, entries: []const pj.Value) !pi.Session {
    var bytes: std.Io.Writer.Allocating = .init(alloc);
    defer bytes.deinit();
    try bytes.writer.writeAll("{\"type\":\"session\",\"version\":3,\"id\":\"s\",\"timestamp\":\"\",\"cwd\":\"synthetic\"}\n");
    for (entries) |entry| {
        const line = try pj.stringify(alloc, entry, .{ .max_depth = 64 });
        defer alloc.free(line);
        try bytes.writer.writeAll(line);
        try bytes.writer.writeByte('\n');
    }
    var original = try pi.parseSession(alloc, bytes.written());
    defer original.deinit();
    const saved = try pi.writeSessionAlloc(alloc, &original);
    defer alloc.free(saved);
    return pi.parseSession(alloc, saved);
}

fn optionalString(expected: ?[]const u8, actual: ?[]const u8) !void {
    try std.testing.expectEqual(expected != null, actual != null);
    if (expected) |s| try std.testing.expectEqualStrings(s, actual.?);
}

fn sameAssistant(expected: api.PiAssistant, actual: api.PiAssistant) !void {
    try std.testing.expectEqualStrings(expected.api, actual.api);
    try std.testing.expectEqualStrings(expected.provider, actual.provider);
    try std.testing.expectEqualStrings(expected.model, actual.model);
    try std.testing.expectEqual(expected.stop_reason, actual.stop_reason);
    try std.testing.expectEqual(expected.content.len, actual.content.len);
    for (expected.content, actual.content) |want, got| {
        try std.testing.expectEqual(std.meta.activeTag(want), std.meta.activeTag(got));
        switch (want) {
            .text => |s| try std.testing.expectEqualStrings(s, got.text),
            .thinking => |t| {
                try std.testing.expectEqualStrings(t.text, got.thinking.text);
                try optionalString(t.signature, got.thinking.signature);
                try std.testing.expectEqual(t.redacted, got.thinking.redacted);
            },
            .tool_call => return error.UnexpectedSessionFixtureTool,
        }
    }
}

fn messages(alloc: std.mem.Allocator, snapshots: []const *const api.PiAssistant) !pj.Value {
    const msgs = try alloc.alloc(api.Msg, snapshots.len);
    for (snapshots, msgs, 0..) |snapshot, *dst, i| dst.* = .{ .role = .assistant, .parts = &.{}, .turn = @intCast(i + 1), .pi_assistant = snapshot };
    const target = try wire.resolve(alloc, .{ .provider = "fixture", .id = "fixture", .reasoning = true });
    const bytes = try wire.writeBody(alloc, .{ .model = "fixture", .provider = "fixture", .msgs = msgs }, &target);
    const body = try codec.parseLeaky(alloc, bytes, .{});
    return graphFromDocument(alloc, body.object.get("messages").?);
}

test "H3 selected replay compares all6 session entry oracle rows and detached assistant next requests" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    const oracle = try fixture.oracle(ar);
    var summary: std.Io.Writer.Allocating = .init(ar);
    var count: usize = 0;
    for (oracle.object.get("rows").?.array.items) |row| {
        if (!std.mem.eql(u8, row.object.get("group").?.string, "session")) continue;
        const input = try fixture.oracleValue(ar, row.object.get("input").?);
        const expected = try fixture.oracleValue(ar, row.object.get("result").?);
        var loaded = try rawSession(a, input.object.get("entries").?.array);
        var alive = true;
        defer if (alive) loaded.deinit();
        const leaf: ?[]const u8 = if (input.object.get("leaf")) |value| value.string else null;
        const selected = try pi.buildContextEntries(a, &loaded, leaf);
        defer a.free(selected);
        const selected_values = try ar.alloc(pj.Value, selected.len);
        for (selected, selected_values) |entry, *dst| dst.* = try graph(ar, .{ .object = entry.obj });
        try fixture.sameValue(ar, expected.object.get("entries").?, .{ .array = selected_values });
        const replay = try interop.importContextOpts(a, selected, .{ .pi_carriers = true });
        defer interop.freeEvents(a, replay);
        // Drop all ordinary entry storage before inspecting the replay carrier.
        loaded.deinit();
        alive = false;
        var actual: std.ArrayList(*const api.PiAssistant) = .empty;
        for (replay) |event| if (event.pi_assistant) |snapshot| try actual.append(ar, snapshot);
        var want: std.ArrayList(*const api.PiAssistant) = .empty;
        for (expected.object.get("context").?.object.get("messages").?.array) |message| {
            if (!std.mem.eql(u8, message.object.get("role").?.string, "assistant")) continue;
            const snapshot = try ar.create(api.PiAssistant);
            snapshot.* = try fixture.assistant(ar, message.object);
            try want.append(ar, snapshot);
        }
        try std.testing.expectEqual(want.items.len, actual.items.len);
        for (want.items, actual.items) |wanted, got| try sameAssistant(wanted.*, got.*);
        try fixture.sameValue(ar, try messages(ar, want.items), try messages(ar, actual.items));
        try summary.writer.print("{s}:entries={d},assistants={d}\n", .{ row.object.get("id").?.string, selected.len, actual.items.len });
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 6), count);
    try oh.snap(@src(),
        \\[]u8
        \\  "selected-first:entries=2,assistants=1
        \\selected-redacted:entries=4,assistants=2
        \\selected-failed-branch:entries=2,assistants=1
        \\selected-compacted:entries=3,assistants=1
        \\after-compaction:entries=4,assistants=1
        \\default-leaf:entries=4,assistants=1
        \\"
    ).expectEqual(summary.written());
}

// Exact comparisonJson stdout from tools/thinking_history_oracle/selected-wire.mjs.
// The new reference records installed source hashes and also full-context wire.
// This comparison deliberately qualifies detached selected *assistant* replay,
// not unrelated compaction-summary user-prompt rendering.
const bundle_b_selected_wire =
    \\[{"id":"selected-first","assistantCount":1,"assistantWire":[{"role":"assistant","content":"first","reasoning":"\ud800"}]},{"id":"selected-redacted","assistantCount":2,"assistantWire":[{"role":"assistant","content":"first","reasoning":"\ud800"},{"role":"assistant","content":"second","reasoning_details":[{"type":"reasoning.encrypted","data":"\ud800","id":"enc"}]}]},{"id":"selected-failed-branch","assistantCount":1,"assistantWire":[]},{"id":"selected-compacted","assistantCount":1,"assistantWire":[{"role":"assistant","content":"second","reasoning_details":[{"type":"reasoning.encrypted","data":"\ud800","id":"enc"}]}]},{"id":"after-compaction","assistantCount":1,"assistantWire":[{"role":"assistant","content":"second","reasoning_details":[{"type":"reasoning.encrypted","data":"\ud800","id":"enc"}]}]},{"id":"default-leaf","assistantCount":1,"assistantWire":[{"role":"assistant","content":"second","reasoning_details":[{"type":"reasoning.encrypted","data":"\ud800","id":"enc"}]}]}]
;

test "Bundle B selected all6 detached assistant next bodies compare actual installed Pi wire" {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bundle_b_selected_wire, &digest, .{});
    try std.testing.expectEqualStrings("78bd0f4f951003f3380e19939e6b168b0715641031ea58ec23c53b61e7a5d6f1", &std.fmt.bytesToHex(digest, .lower));
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    var expected = try pj.parseStrict(ar, bundle_b_selected_wire, .{ .max_depth = 128 });
    defer expected.deinit();
    const oracle = try fixture.oracle(ar);
    var count: usize = 0;
    for (oracle.object.get("rows").?.array.items) |row| {
        if (!std.mem.eql(u8, row.object.get("group").?.string, "session")) continue;
        const input = try fixture.oracleValue(ar, row.object.get("input").?);
        const want = expected.value.array[count].object;
        try std.testing.expectEqualStrings(row.object.get("id").?.string, want.get("id").?.string);
        var loaded = try rawSession(a, input.object.get("entries").?.array);
        var alive = true;
        defer if (alive) loaded.deinit();
        const leaf: ?[]const u8 = if (input.object.get("leaf")) |value| value.string else null;
        const selected = try pi.buildContextEntries(a, &loaded, leaf);
        defer a.free(selected);
        const replay = try interop.importContextOpts(a, selected, .{ .pi_carriers = true });
        defer interop.freeEvents(a, replay);
        loaded.deinit();
        alive = false;
        var snapshots: std.ArrayList(*const api.PiAssistant) = .empty;
        for (replay) |event| if (event.pi_assistant) |snapshot| try snapshots.append(ar, snapshot);
        try std.testing.expectEqual(@as(usize, @intFromFloat(want.get("assistantCount").?.number)), snapshots.items.len);
        // Unlike H3's self-writer control above, the expected side here never
        // passes through pz resolve/writeBody. Pi emitted these exact messages.
        try fixture.sameValue(ar, want.get("assistantWire").?, try messages(ar, snapshots.items));
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 6), count);
}

// Deferred outside thinking-history: Pi's string-valued user content differs
// from pz's normalized text-part arrays. Do not fix that generic representation
// here. The probe's fullContextWire and plainContextComparisonJson evidence is
// retained in tools/thinking_history_oracle/selected-wire-reference.json;
// selected thinking qualification above is the six detached assistant rows.

fn bundleBRawReplay(alloc: std.mem.Allocator, args: []const u8) ![]schema.Event {
    var exported = try interop.exportSession(alloc, &.{.{ .data = .{ .tool_call = .{ .id = "c", .name = "read", .args = args } } }},
        .{ .session_id = "raw-marker", .cwd = "synthetic", .timestamp = "", .api = "openai-completions", .provider = "fixture", .model = "fixture" });
    defer exported.deinit();
    const bytes = try pi.writeSessionAlloc(alloc, &exported);
    defer alloc.free(bytes);
    var loaded = try pi.parseSession(alloc, bytes);
    defer loaded.deinit();
    const selected = try pi.buildContextEntries(alloc, &loaded, null);
    defer alloc.free(selected);
    // No pz.record/native metadata may rescue this ordinary-message replay.
    try std.testing.expectEqual(@as(usize, 1), selected.len);
    try std.testing.expect(selected[0].kind == .message);
    return interop.importContextOpts(alloc, selected, .{ .pi_carriers = true });
}

fn bundleBOnlyCarrier(replay: []const schema.Event) !*const api.PiAssistant {
    try std.testing.expectEqual(@as(usize, 1), replay.len);
    try std.testing.expect(replay[0].data == .tool_call);
    const carrier = replay[0].pi_assistant orelse return error.RawMarkerMissingCarrier;
    try std.testing.expectEqual(@as(usize, 1), carrier.content.len);
    try std.testing.expect(carrier.content[0] == .tool_call);
    return carrier;
}

test "Bundle B1 raw marker ordinary selected replay reaches next body without quoting deep JSON" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    const deep = try @import("depth_fixture.zig").nested(ar, 300);
    const quoted = try std.json.Stringify.valueAlloc(ar, deep, .{});
    // A real JSON string containing deep-looking text is the negative marker
    // control: its quotes MUST remain. Only pz.rawArguments means raw JSON.
    for ([_][]const u8{ deep, quoted }) |args| {
        const replay = try bundleBRawReplay(a, args);
        defer interop.freeEvents(a, replay);
        const snapshot = try bundleBOnlyCarrier(replay);
        try std.testing.expectEqualStrings(args, replay[0].data.tool_call.args);
        const next = try messages(ar, &.{snapshot});
        const echoed = next.array[0].object.get("tool_calls").?.array[0].object.get("function").?.object.get("arguments").?.string;
        std.testing.expectEqualStrings(args, echoed) catch return error.RawMarkerQuotedOnNextWire;
    }
}

test "Bundle B1 detached raw marker carrier reexport retains raw arguments and replays again" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    const deep = try @import("depth_fixture.zig").nested(ar, 300);
    const quoted = try std.json.Stringify.valueAlloc(ar, deep, .{});
    for ([_][]const u8{ deep, quoted }, 0..) |args, i| {
        const replay = try bundleBRawReplay(a, args);
        defer interop.freeEvents(a, replay);
        _ = try bundleBOnlyCarrier(replay);
        var exported = try interop.exportSession(a, replay,
            .{ .session_id = "raw-again", .cwd = "synthetic", .timestamp = "", .api = "openai-completions", .provider = "fixture", .model = "fixture" });
        defer exported.deinit();
        const block = exported.entries.items[0].messageObject().?.get("content").?.array.items[0].object;
        const marker = block.get("pz.rawArguments");
        if (i == 0) {
            if (marker == null or marker.? != .bool or !marker.?.bool) return error.RawMarkerLostOnCarrierReexport;
            try std.testing.expectEqualStrings(deep, block.get("arguments").?.string);
        } else if (marker != null and marker.? == .bool and marker.?.bool) return error.StringArgumentIncorrectlyMarkedRaw;
        const bytes = try pi.writeSessionAlloc(a, &exported);
        defer a.free(bytes);
        var reloaded = try pi.parseSession(a, bytes);
        defer reloaded.deinit();
        const again = try interop.importContextOpts(a, reloaded.entries.items, .{ .pi_carriers = true });
        defer interop.freeEvents(a, again);
        const carrier = try bundleBOnlyCarrier(again);
        try std.testing.expectEqualStrings(args, again[0].data.tool_call.args);
        const next = try messages(ar, &.{carrier});
        const echoed = next.array[0].object.get("tool_calls").?.array[0].object.get("function").?.object.get("arguments").?.string;
        std.testing.expectEqualStrings(args, echoed) catch return error.RawMarkerQuotedOnReexportedWire;
    }
}
