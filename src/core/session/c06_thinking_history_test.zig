const std = @import("std");
const pi = @import("pi_format.zig");
const interop = @import("pi_interop.zig");
const doc = @import("document.zig");
const schema = @import("schema.zig");
const api = @import("../providers/api.zig");
const pj = @import("../pi_stream_json.zig");

// Ordinary Pi session APIs, with no new carrier API in the RED. The message is
// the same signed thinking/text/tool ordering admitted by the pinned Pi oracle.
const raw =
    "{\"type\":\"session\",\"version\":3,\"id\":\"s\",\"timestamp\":\"\",\"cwd\":\"synthetic\"}\n" ++
    "{\"type\":\"message\",\"id\":\"a\",\"parentId\":null,\"message\":{\"role\":\"assistant\",\"api\":\"openai-completions\",\"provider\":\"p\",\"model\":\"m\",\"content\":[{\"type\":\"thinking\",\"thinking\":\"secret\",\"thinkingSignature\":\"reasoning\"},{\"type\":\"text\",\"text\":\"answer\"}],\"stopReason\":\"stop\"}}\n";

/// Allocation-failure sweeps run over a resize-declining backing: whether an
/// in-place resize/remap succeeds depends on heap layout (notably on Windows),
/// which made std's checker nondeterministic. A plain leak-checked success run
/// keeps the in-place resize path exercised too.
fn sweepDeclining(comptime scenario: anytype) !void {
    var backing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(backing.allocator(), scenario, .{});
    try scenario(std.testing.allocator);
}

test "thinking history ordinary replay export retains signature and origin" {
    const a = std.testing.allocator;
    var original = try pi.parseSession(a, raw);
    defer original.deinit();
    const events = try interop.importEventsOpts(a, &original, .{ .pi_carriers = true });
    defer interop.freeEvents(a, events);
    var exported = try interop.exportSession(a, events, .{ .session_id = "s", .cwd = "synthetic", .timestamp = "" });
    defer exported.deinit();
    const message = exported.entries.items[0].messageObject().?;
    const block = message.get("content").?.array.items[0].object;
    try std.testing.expectEqualStrings("reasoning", (block.get("thinkingSignature") orelse return error.ThinkingSignatureLost).string);
    try std.testing.expectEqualStrings("p", message.get("provider").?.string);
    try std.testing.expectEqualStrings("m", message.get("model").?.string);
}

test "thinking history document append replay retains signed ordinary message" {
    const a = std.testing.allocator;
    var original = try pi.parseSession(a, raw);
    defer original.deinit();
    const events = try interop.importEventsOpts(a, &original, .{ .pi_carriers = true });
    defer interop.freeEvents(a, events);
    var session = try pi.initSession(a, .{ .id = "s", .timestamp = "", .cwd = "synthetic", .version = 3, .parent_session = null });
    defer session.deinit();
    try doc.appendEvents(&session, events);
    const bytes = try pi.writeSessionAlloc(a, &session);
    defer a.free(bytes);
    var loaded = try pi.parseSession(a, bytes);
    defer loaded.deinit();
    const replay = try interop.importEventsOpts(a, &loaded, .{ .pi_carriers = true });
    defer interop.freeEvents(a, replay);
    var exported = try interop.exportSession(a, replay, .{ .session_id = "s", .timestamp = "", .cwd = "synthetic" });
    defer exported.deinit();
    const block = exported.entries.items[0].messageObject().?.get("content").?.array.items[0].object;
    try std.testing.expectEqualStrings("reasoning", (block.get("thinkingSignature") orelse return error.ThinkingSignatureLost).string);
}

const snapshot: api.PiAssistant = .{
    .api = "openai-completions",
    .provider = "p",
    .model = "m",
    .content = &.{
        .{ .thinking = .{ .text = "\xed\xa0\x80", .signature = "reasoning", .redacted = false } },
        .{ .text = "answer" },
        .{ .tool_call = .{ .call = .{ .id = "tc", .name = "f", .args = "null", .pi_args = .{ .number = std.math.inf(f64) } }, .thought_signature = "sig" } },
    },
    .stop_reason = .err,
    .error_message = "fixture failure",
};

test "thinking history private event carrier leaves exact native JSON unchanged" {
    const a = std.testing.allocator;
    const native: schema.Event = .{ .data = .{ .stop = .{ .reason = .err } } };
    var typed = native;
    typed.pi_assistant = &snapshot;
    typed.pi_response_pending = true;
    const n = try schema.encodeAlloc(a, native);
    defer a.free(n);
    const t = try schema.encodeAlloc(a, typed);
    defer a.free(t);
    try std.testing.expectEqualStrings("{\"version\":1,\"at_ms\":0,\"data\":{\"stop\":{\"reason\":\"err\"}}}", n);
    try std.testing.expectEqualStrings(n, t);
    var parsed = try schema.decodeSlice(a, t);
    defer parsed.deinit();
    try std.testing.expect(parsed.value.pi_assistant == null and parsed.value.pi_owner == null and !parsed.value.pi_response_pending);
}

test "thinking history queued event owns complete carrier after source arena teardown and OOM" {
    const Check = struct {
        fn run(a: std.mem.Allocator) !void {
            var source = std.heap.ArenaAllocator.init(a);
            var alive = true;
            defer if (alive) source.deinit();
            var s = try snapshot.clone(source.allocator(), schema.pi_assistant_limits);
            // The outer source arena owns s too; teardown deliberately reclaims
            // every source byte rather than retaining any provider allocation.
            const event: schema.Event = .{ .pi_assistant = &s.value, .pi_response_pending = true, .data = .{ .stop = .{ .reason = .err } } };
            const copy = try event.dupe(a);
            defer copy.free(a);
            source.deinit();
            alive = false;
            const retained = copy.pi_assistant orelse return error.CarrierLost;
            try std.testing.expect(copy.pi_response_pending);
            try std.testing.expectEqualStrings("\xed\xa0\x80", retained.content[0].thinking.text);
            try std.testing.expectEqual(@as(f64, std.math.inf(f64)), retained.content[2].tool_call.call.pi_args.?.number);
        }
    };
    try sweepDeclining(Check.run);
}

fn durable(a: std.mem.Allocator) !void {
    var session = try pi.initSession(a, .{ .id = "s", .timestamp = "", .cwd = "synthetic", .version = 3, .parent_session = null });
    defer session.deinit();
    try doc.appendEvents(&session, &.{.{ .pi_response_pending = true, .data = .{ .thinking = .{ .text = "partial" } } }});
    try doc.appendEvents(&session, &.{.{ .pi_response_pending = true, .data = .{ .err = .{ .text = "fixture failure" } } }});
    try doc.appendEvents(&session, &.{.{ .pi_assistant = &snapshot, .data = .{ .stop = .{ .reason = .err } } }});
    var assistants: usize = 0;
    for (session.entries.items) |entry| {
        if (!std.mem.eql(u8, entry.messageRole() orelse "", "assistant")) continue;
        assistants += 1;
        const message = entry.messageObject().?;
        const content = message.get("content").?.array.items;
        try std.testing.expectEqual(@as(usize, 3), content.len);
        try std.testing.expectEqualStrings("\xed\xa0\x80", content[0].object.get("thinking").?.string);
        try std.testing.expectEqualStrings("reasoning", content[0].object.get("thinkingSignature").?.string);
        try std.testing.expect(content[2].object.get("arguments").? == .null);
    }
    try std.testing.expectEqual(@as(usize, 1), assistants);
    // Persistence projects nonfinite values; the live graph stays untouched.
    try std.testing.expectEqual(@as(f64, std.math.inf(f64)), snapshot.content[2].tool_call.call.pi_args.?.number);
    const bytes = try pi.writeSessionAlloc(a, &session);
    defer a.free(bytes);
    var loaded = try pi.parseSession(a, bytes);
    defer loaded.deinit();
    const events = try interop.importEventsOpts(a, &loaded, .{ .pi_carriers = true });
    defer interop.freeEvents(a, events);
    var carriers: usize = 0;
    for (events) |event| if (event.pi_assistant) |s| {
        carriers += 1;
        try std.testing.expectEqualStrings("p", s.provider);
        try std.testing.expectEqualStrings("\xed\xa0\x80", s.content[0].thinking.text);
        try std.testing.expectEqualStrings("sig", s.content[2].tool_call.thought_signature.?);
        try std.testing.expect(s.content[2].tool_call.call.pi_args.? == .null);
        try std.testing.expect(s.stop_reason == .err);
    };
    try std.testing.expectEqual(@as(usize, 1), carriers);
}

test "thinking history incremental error EOF replaces one assistant and replay owns projection" {
    try durable(std.testing.allocator);
}

test "thinking history durable carrier cleans every failed allocation" {
    try sweepDeclining(durable);
}
