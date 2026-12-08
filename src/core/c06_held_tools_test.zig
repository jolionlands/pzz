//! CORE06 inc2 integration: real LoopCtx, owned event store, side-effecting tool and Pi writer.
const std = @import("std");
const loop = @import("loop.zig");
const p = @import("providers.zig");
const session = @import("session.zig");
const tools = @import("tools.zig");
const wire = @import("providers/pi_wire.zig");
const oh = @import("ohsnap");
const no_grow = @import("no_grow.zig");
const alloc_layout = @import("testutil/alloc_layout.zig");

const Fixture = struct {
    provider: p.Provider = .{ .vt = &p.Provider.Bind(@This(), start).vt },
    stream: p.Stream = .{ .vt = &p.Stream.Bind(@This(), next, streamDeinit).vt },
    session_store: session.SessionStore = .{ .vt = &session.SessionStore.Bind(@This(), append, replay, storeDeinit).vt },
    reader: session.Reader = .{ .vt = &session.Reader.Bind(@This(), read, readerDeinit).vt },
    mode_sink: loop.ModeSink = .{ .vt = &loop.ModeSink.Bind(@This(), push).vt },
    dispatch: tools.Dispatch = .{ .vt = &tools.Dispatch.Bind(@This(), execute).vt },
    cancel_src: loop.CancelSrc = .{ .vt = &loop.CancelSrc.Bind(@This(), canceled).vt },
    arena: std.heap.ArenaAllocator,
    events: std.ArrayListUnmanaged(session.Event) = .empty,
    sequence: []const p.Event,
    idx: usize = 0,
    read_idx: usize = 0,
    starts: usize = 0,
    effects: usize = 0,
    cancel_after: usize = 0,
    fail_read: bool = false,
    is_canceled: bool = false,
    require_eof: bool = false,
    reached_eof: bool = false,
    request: []const u8 = "",
    outputs: [1]tools.Output = undefined,
    scratch: [256]u8 = undefined,

    fn start(self: *@This(), req: p.Request) !*p.Stream {
        const w = try wire.resolve(self.arena.allocator(), .{ .id = "m", .provider = "openai", .base_url = "https://api.openai.com/v1", .image_input = true });
        self.request = try wire.writeBody(self.arena.allocator(), req, &w);
        self.idx = 0;
        self.reached_eof = false;
        self.starts += 1;
        return &self.stream;
    }
    fn next(self: *@This()) !?p.Event {
        // Model the real stream's per-next lifetime, including the EOF read.
        @memset(&self.scratch, 0);
        if (self.starts > 1) return null;
        if (self.idx == self.sequence.len) {
            if (self.fail_read) return error.ReadFailed;
            self.reached_eof = true;
            return null;
        }
        const ev = self.sequence[self.idx];
        self.idx += 1;
        if (ev == .tool_call) {
            const c = ev.tool_call;
            @memcpy(self.scratch[0..c.id.len], c.id);
            @memcpy(self.scratch[64..][0..c.name.len], c.name);
            @memcpy(self.scratch[128..][0..c.args.len], c.args);
            return .{ .tool_call = .{ .id = self.scratch[0..c.id.len], .name = self.scratch[64..][0..c.name.len], .args = self.scratch[128..][0..c.args.len] } };
        }
        return ev;
    }
    fn streamDeinit(_: *@This()) void {}
    fn append(self: *@This(), _: []const u8, ev: session.Event) !void {
        try self.events.append(self.arena.allocator(), try ev.dupe(self.arena.allocator()));
    }
    fn replay(self: *@This(), _: []const u8) !*session.Reader {
        self.read_idx = 0;
        return &self.reader;
    }
    fn read(self: *@This()) !?session.Event {
        if (self.read_idx == self.events.items.len) return null;
        defer self.read_idx += 1;
        return self.events.items[self.read_idx];
    }
    fn readerDeinit(_: *@This()) void {}
    fn storeDeinit(_: *@This()) void {}
    fn push(_: *@This(), _: loop.ModeEv) !void {}
    fn canceled(self: *@This()) bool { return self.is_canceled; }
    fn execute(self: *@This(), call: tools.Call, _: *tools.Sink) !tools.Result {
        if (self.require_eof) try std.testing.expect(self.reached_eof);
        self.effects += 1;
        if (self.effects == self.cancel_after) self.is_canceled = true;
        self.outputs[0] = .{ .call_id = call.id, .seq = 0, .at_ms = 0, .stream = .stdout, .chunk = "ok", .truncated = false };
        return .{ .call_id = call.id, .started_at_ms = 0, .ended_at_ms = 0, .out = &self.outputs, .images = &.{.{ .mime_type = "image/png", .data = "aGVsbG8=" }}, .final = .{ .ok = .{ .code = 0 } } };
    }
    fn opts(self: *@This(), a: std.mem.Allocator, entries: []const tools.Entry, pi: bool) loop.Opts {
        self.require_eof = pi;
        return .{ .alloc = a, .sid = "held", .prompt = "go", .model = "m", .pi_turns = pi, .pi_retry = .{ .enabled = false }, .tool_execution_sequential = true, .provider = &self.provider, .store = &self.session_store, .mode = &self.mode_sink, .reg = tools.Registry.init(entries), .cancel = &self.cancel_src, .max_turns = 2 };
    }
};
const calls = [_]p.Event{
    .{ .tool_call = .{ .id = "c1", .name = "read", .args = "{\"path\":\"a\"}" } },
    .{ .tool_call = .{ .id = "c2", .name = "read", .args = "{\"path\":\"b\"}" } },
};

fn scenario(a: std.mem.Allocator, reason: p.StopReason, pi: bool, cancel_after: usize, fail_read: bool) !void {
    return scenarioOptions(a, reason, pi, cancel_after, fail_read, false);
}

fn scenarioOptions(a: std.mem.Allocator, reason: p.StopReason, pi: bool, cancel_after: usize, fail_read: bool, early_stop: bool) !void {
    // A block that grows in place changes how many times the body asks for
    // one, and the allocation-failure sweep walks those requests by index:
    // whether an in-place growth succeeds depends on the heap layout, so the
    // loop context gets an allocator that declines every resize and remap.
    var fixed = no_grow.NoGrow.init(a);
    const alloc = fixed.allocator();
    const seq = calls ++ [_]p.Event{.{ .stop = .{ .reason = reason } }};
    const error_seq = calls ++ [_]p.Event{ .{ .err = "stream failed" }, .{ .stop = .{ .reason = .done } } };
    const source: []const p.Event = if (reason == .err) &error_seq else &seq;
    var f: Fixture = .{ .arena = std.heap.ArenaAllocator.init(std.testing.allocator), .sequence = if (fail_read and !early_stop) &calls else source, .cancel_after = cancel_after, .fail_read = fail_read };
    defer f.arena.deinit();
    const entries = [_]tools.Entry{.{ .name = "read", .kind = .read, .spec = .{ .kind = .read, .desc = "probe", .params = &.{}, .out = .{ .max_bytes = 4096, .stream = false }, .timeout_ms = 1000, .destructive = false }, .dispatch = &f.dispatch }};
    var ctx = try loop.LoopCtx.init(f.opts(alloc, &entries, pi));
    defer ctx.deinit();
    if (fail_read) {
        // A dropped connection is a transport failure: Pi ends the response with an error
        // message (retry is off here), it does not abort the run.
        _ = try ctx.spin();
        try std.testing.expectEqual(@as(usize, 0), f.effects);
        try std.testing.expectEqual(@as(usize, 1), f.starts);
        f.starts = 2;
        var resumed = try loop.LoopCtx.init(f.opts(alloc, &entries, pi));
        defer resumed.deinit();
        _ = try resumed.spin();
        try checkWire(f.request, false, false);
        return;
    }
    _ = try ctx.spin();
    const rejected = pi and (reason == .err or reason == .canceled);
    const length = pi and reason == .max_out;
    const expected: usize = if (rejected or length) 0 else if (cancel_after > 0) cancel_after else 2;
    try std.testing.expectEqual(expected, f.effects);
    var order: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer order.deinit();
    var results: usize = 0;
    for (f.events.items) |ev| switch (ev.data) {
        .tool_call => |c| try order.writer.print("{s} ", .{c.id}),
        .stop => |s| try order.writer.print("{s} ", .{@tagName(s.reason)}),
        .tool_result => |r| {
            results += 1;
            try order.writer.print("r{s} ", .{r.id});
            if (length) {
                try std.testing.expect(r.is_err);
                try std.testing.expectEqualStrings("{}", r.details_json orelse "missing");
                try std.testing.expectEqualStrings("Tool call \"read\" was not executed: the response hit the output token limit, so its arguments may be truncated. Re-issue the tool call with complete arguments.", r.output);
            }
        },
        else => {},
    };
    try std.testing.expectEqual(if (rejected) @as(usize, 0) else if (cancel_after > 0) cancel_after else 2, results);
    const summary = try std.fmt.allocPrint(std.testing.allocator, "effects={d} results={d} requests={d} order={s}", .{ f.effects, results, f.starts, order.written() });
    defer std.testing.allocator.free(summary);
    if (pi and reason == .tool and cancel_after == 0) try (oh{}).snap(@src(),
        \\[]u8
        \\  "effects=2 results=2 requests=2 order=c1 c2 tool rc1 rc2 "
    ).expectEqual(summary);
    if (pi and cancel_after == 1) try (oh{}).snap(@src(),
        \\[]u8
        \\  "effects=1 results=1 requests=1 order=c1 c2 tool rc1 canceled "
    ).expectEqual(summary);
    if (pi and cancel_after == 2) try (oh{}).snap(@src(),
        \\[]u8
        \\  "effects=2 results=2 requests=1 order=c1 c2 tool rc1 rc2 canceled "
    ).expectEqual(summary);
    // Live continuation must already have the same safe role/call/image shape.
    if (cancel_after > 0 or rejected) {
        try std.testing.expectEqual(@as(usize, 1), f.starts);
    } else {
        try checkWire(f.request, true, expected != 0);
    }
    // A fresh LoopCtx replays the persisted store and drives the actual subsequent writer.
    // Errored/aborted calls must disappear; completed calls must precede their tool results.
    f.is_canceled = false;
    f.starts = 2;
    var resumed = try loop.LoopCtx.init(f.opts(alloc, &entries, pi));
    defer resumed.deinit();
    _ = try resumed.spin();
    const has_call = std.mem.indexOf(u8, f.request, "\"tool_calls\"") != null;
    const has_result = std.mem.indexOf(u8, f.request, "\"role\":\"tool\"") != null;
    try std.testing.expectEqual(!rejected, has_call);
    try std.testing.expectEqual(!rejected, has_result);
    if (has_call and has_result) try std.testing.expect(std.mem.indexOf(u8, f.request, "\"tool_calls\"").? < std.mem.indexOf(u8, f.request, "\"role\":\"tool\"").?);
    try checkWire(f.request, !rejected, expected != 0);
}

// Validate actual JSON roles, not just private history flags or substring counts.
fn checkWire(raw: []const u8, expect_calls: bool, expect_images: bool) !void {
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, raw, .{});
    defer parsed.deinit();
    const msgs = parsed.value.object.get("messages").?.array.items;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(std.testing.allocator);
    var results: usize = 0;
    var images: usize = 0;
    for (msgs) |msg| {
        const obj = msg.object;
        if (obj.get("tool_calls")) |cs| for (cs.array.items) |c| {
            try seen.put(std.testing.allocator, c.object.get("id").?.string, {});
        };
        if (std.mem.eql(u8, obj.get("role").?.string, "tool")) {
            try std.testing.expect(seen.contains(obj.get("tool_call_id").?.string));
            results += 1;
        }
        if (obj.get("content")) |content| if (content == .array) {
            for (content.array.items) |part| {
                const ty = part.object.get("type").?.string;
                if (std.mem.eql(u8, ty, "image_url")) {
                    // These fixtures have no user-input images: every image belongs
                    // to a tool result whose valid assistant must already be present.
                    try std.testing.expect(seen.count() != 0 and results != 0);
                    images += 1;
                }
            }
        };
    }
    try std.testing.expectEqual(expect_calls, seen.count() != 0);
    try std.testing.expectEqual(expect_calls, results != 0);
    try std.testing.expectEqual(expect_images, images != 0);
}

test "C06 held done and tool ordered dispatch" { for ([_]p.StopReason{ .done, .tool }) |r| try scenario(std.testing.allocator, r, true, 0, false); }
test "C06 held length fails every call" { try scenario(std.testing.allocator, .max_out, true, 0, false); }
test "C06 held error and abort drop calls" { for ([_]p.StopReason{ .err, .canceled }) |r| try scenario(std.testing.allocator, r, true, 0, false); }
test "C06 held stopless read failure has no side effects" { try scenario(std.testing.allocator, .done, true, 0, true); }
test "C06 held cancellation during tool retains valid assistant" { for ([_]usize{ 1, 2 }) |n| try scenario(std.testing.allocator, .tool, true, n, false); }
test "C06 held read failure after early stop still drops calls on replay" { try scenarioOptions(std.testing.allocator, .tool, true, 0, true, true); }
test "C06 held native eager control" { for ([_]p.StopReason{ .done, .tool, .max_out, .err, .canceled }) |r| try scenario(std.testing.allocator, r, false, 0, false); }
test "C06 held stopless EOF drops calls live and on replay" {
    var f: Fixture = .{ .arena = std.heap.ArenaAllocator.init(std.testing.allocator), .sequence = &calls };
    defer f.arena.deinit();
    // An empty registry also ensures this cannot silently become an unknown-tool
    // result: stopless calls must be dropped, not dispatched at all.
    var ctx = try loop.LoopCtx.init(f.opts(std.testing.allocator, &.{}, true));
    defer ctx.deinit();
    _ = try ctx.spin();
    try std.testing.expect(f.reached_eof);
    try std.testing.expectEqual(@as(usize, 0), f.effects);
    try std.testing.expectEqual(@as(usize, 1), f.starts);
    for (f.events.items) |ev| try std.testing.expect(ev.data != .tool_result);
    f.starts = 2;
    var resumed = try loop.LoopCtx.init(f.opts(std.testing.allocator, &.{}, true));
    defer resumed.deinit();
    _ = try resumed.spin();
    try checkWire(f.request, false, false);
}

test "C06 held allocation sweep asks for the same blocks whether a block may grow in place" {
    // The sweep above needs the body to have a fixed number of allocation
    // points: a block that grows in place on one heap layout and is copied to
    // a new block on another changes that number, and the sweep then reaches
    // its nominated failure point on one run and not on the next, which it
    // reports as error.NondeterministicMemoryUsage. The number of blocks the
    // two swept bodies ask for must not depend on whether a growth is granted.
    for ([_]p.StopReason{ .max_out, .done }) |reason| {
        try alloc_layout.expectSameBlockCount(std.testing.allocator, scenario, .{ reason, true, @as(usize, 0), false });
    }
}

test "C06 held allocation cleanup" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, scenario, .{ p.StopReason.max_out, true, @as(usize, 0), false });
    try std.testing.checkAllAllocationFailures(std.testing.allocator, scenario, .{ p.StopReason.done, true, @as(usize, 0), false });
}
