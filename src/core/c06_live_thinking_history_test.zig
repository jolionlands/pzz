//! Live-history integration controls. No provider, network or real tool I/O.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const loop = @import("loop.zig");
const api = @import("providers/api.zig");
const compat = @import("providers/openai_compat.zig");
const wire = @import("providers/pi_wire.zig");
const session = @import("session.zig");
const schema = @import("session/schema.zig");
const document = @import("session/document.zig");
const fs = @import("session/fs_store.zig");
const tools = @import("tools.zig");
const cancel = @import("../test/cancel_mock.zig");
const a = std.testing.allocator;

const End = enum { success, failed, read_error, canceled, missing_finish, length };
const Provider = struct {
    provider: api.Provider = .{ .vt = &api.Provider.Bind(@This(), start).vt },
    stream: api.Stream = .{ .vt = &.{ .next = next, .deinit = deinitStream, .copy_pi_assistant = copy } },
    decoder: ?compat.PiDecoder = null,
    end: End = .success,
    starts: usize = 0,
    copies: usize = 0,
    destroys: usize = 0,
    input: usize = 0,
    finished: bool = false,
    copy_error: bool = false,
    details_only: bool = false,
    decoder_alloc: std.mem.Allocator = a,
    origin: []const u8 = "fixture",
    origin_model: []const u8 = "model",
    reset_failure: ?*std.testing.FailingAllocator = null,
    body: ?[]u8 = null,
    flag: *cancel.Flag,

    fn deinit(self: *@This()) void {
        if (self.body) |s| a.free(s);
        std.debug.assert(self.decoder == null);
    }
    fn start(self: *@This(), req: api.Request) !*api.Stream {
        if (self.decoder != null) return error.StreamStillAlive;
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        var w = try wire.resolve(arena.allocator(), .{ .provider = "fixture", .id = "model" });
        const body = try a.dupe(u8, try wire.writeBody(arena.allocator(), req, &w));
        if (self.body) |s| a.free(s);
        self.body = body;
        var decoder = compat.PiDecoder.init(self.decoder_alloc, true);
        errdefer decoder.deinit();
        try decoder.setOrigin(self.origin, self.origin_model);
        self.decoder = decoder;
        self.input = 0;
        self.finished = false;
        self.starts += 1;
        return &self.stream;
    }
    fn next(s: *api.Stream) !?api.Event {
        const self: *@This() = @fieldParentPtr("stream", s);
        const d = &self.decoder.?;
        while (true) {
            if (d.next()) |ev| return ev;
            if (self.finished) {
                if (self.starts == 1 and self.end == .read_error) return error.FixtureReadFailure;
                return null;
            }
            if (self.starts > 1) {
                try d.feedData("{\"choices\":[{\"delta\":{\"content\":\"next\"},\"finish_reason\":\"stop\"}]}");
                try d.finish();
                self.finished = true;
                continue;
            }
            const chunks = [_][]const u8{
                "{\"choices\":[{\"delta\":{\"content\":\"A\"}}]}",
                "{\"choices\":[{\"delta\":{\"reasoning\":\"B\",\"reasoning_details\":[{\"type\":\"reasoning.text\",\"text\":\"opaque\",\"signature\":\"sig\"}]}}]}",
                "{\"choices\":[{\"delta\":{\"content\":\"C\",\"tool_calls\":[{\"index\":0,\"id\":\"call0\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\\\"one\\\"}\"}},{\"index\":1,\"id\":\"call1\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\\\"two\\\"}\"}}]}}]}",
            };
            if (self.details_only and self.input == 0) {
                try d.feedData("{\"choices\":[{\"delta\":{\"reasoning_details\":[{\"type\":\"reasoning.encrypted\",\"data\":\"opaque\"}]}}]}");
                self.input = chunks.len;
                // No display delta has opened Hist.responding. Exercise the
                // same cancellation/read-error boundaries with only metadata.
                switch (self.end) {
                    .read_error => return error.FixtureReadFailure,
                    .canceled => {
                        self.flag.request();
                        return null;
                    },
                    else => {},
                }
            }
            if (self.input < chunks.len) {
                try d.feedData(chunks[self.input]);
                self.input += 1;
                continue;
            }
            if (self.end == .failed) {
                try d.fail("fixture provider failure");
            } else {
                if (self.end != .missing_finish) try d.feedData(if (self.end == .length)
                    "{\"choices\":[{\"delta\":{},\"finish_reason\":\"length\"}]}"
                else
                    "{\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}]}");
                try d.finish();
            }
            self.finished = true;
        }
    }
    fn copy(s: *api.Stream, alloc: std.mem.Allocator) !?api.OwnedPiAssistant {
        const self: *@This() = @fieldParentPtr("stream", s);
        self.copies += 1;
        if (self.reset_failure) |failing| failing.fail_index = std.math.maxInt(usize);
        if (self.copy_error) return error.OutOfMemory;
        return try self.decoder.?.copyAssistant(alloc, if (self.flag.isCanceled()) .canceled else if (self.end == .read_error) .err else null);
    }
    fn deinitStream(s: *api.Stream) void {
        const self: *@This() = @fieldParentPtr("stream", s);
        self.decoder.?.deinit();
        self.decoder = null;
        self.destroys += 1;
    }
};

const Mode = struct {
    mode_sink: loop.ModeSink = .{ .vt = &loop.ModeSink.Bind(@This(), push).vt },
    flag: *cancel.Flag,
    end: End = .success,
    order: std.ArrayList(u8) = .empty,
    public: std.ArrayList(u8) = .empty,
    trace_public: bool = false,
    fail_terminal_once: bool = false,
    ctx: ?*loop.LoopCtx = null,
    allocation_failure: ?*std.testing.FailingAllocator = null,
    fail_hold_list: bool = false,
    saved_arena: ?std.heap.ArenaAllocator = null,
    armed: bool = false,
    terminal_sessions: usize = 0,
    write_err: ?[]const u8 = null,
    fn push(self: *@This(), ev: loop.ModeEv) !void {
        if (ev == .session_write_err) self.write_err = ev.session_write_err;
        if (ev == .session and ev.session.pi_assistant != null and ev.session.data == .stop) {
            self.terminal_sessions += 1;
            if (self.fail_terminal_once) {
                self.fail_terminal_once = false;
                return error.FixtureModeFailure;
            }
        }
        if (self.trace_public) {
            var writer: std.Io.Writer.Allocating = .init(a);
            defer writer.deinit();
            switch (ev) {
                .provider => |p| try writer.writer.print("P:{s};", .{@tagName(p)}),
                .session => |s| try writer.writer.print("S:{s};", .{@tagName(s.data)}),
                else => {},
            }
            try self.public.appendSlice(a, writer.written());
        }
        if (ev == .session and ev.session.data == .tool_call and !self.armed) if (self.allocation_failure) |failing| {
            const ctx = self.ctx orelse return error.MissingLoopContext;
            self.armed = true;
            if (self.fail_hold_list) {
                // Preserve the request arena until LoopCtx teardown. An empty
                // replacement forces held.append to request its first block.
                self.saved_arena = ctx.turn_arena;
                ctx.turn_arena = std.heap.ArenaAllocator.init(failing.allocator());
            } else ctx.opts.alloc = failing.allocator();
        };
        if (ev == .provider) {
            try self.order.append(a, switch (ev.provider) {
                .text => 't', .thinking => 'h', .tool_call => 'c', .stop => 's', .tool_result => 'r', .err => 'e', .usage => 'u',
            });
            if (self.end == .canceled and ev.provider == .tool_call) self.flag.request();
        }
    }
};

const Dispatch = struct {
    dispatch: tools.Dispatch = .{ .vt = &tools.Dispatch.Bind(@This(), run).vt },
    // Both read calls may reach this fixture concurrently.
    effects: std.atomic.Value(usize) = .init(0),
    seen: std.atomic.Value(u8) = .init(0),
    fn run(self: *@This(), call: tools.Call, _: *tools.Sink) !tools.Result {
        _ = self.effects.fetchAdd(1, .monotonic);
        const bit: u8 = if (std.mem.eql(u8, call.id, "call0")) 1 else if (std.mem.eql(u8, call.id, "call1")) 2 else 4;
        _ = self.seen.fetchOr(bit, .monotonic);
        return .{ .call_id = call.id, .started_at_ms = 0, .ended_at_ms = 0, .out = &.{}, .final = .{ .ok = .{} } };
    }
    fn entries(self: *@This()) [1]tools.Entry {
        return .{.{ .name = "read", .kind = .read, .spec = .{ .kind = .read, .desc = "fixture", .params = &.{}, .out = .{ .max_bytes = 4096, .stream = false }, .timeout_ms = 1000, .destructive = false }, .dispatch = &self.dispatch }};
    }
};

const Memory = struct {
    session_store: session.SessionStore = .{ .vt = &session.SessionStore.Bind(@This(), append, replay, deinitStore).vt },
    reader: session.Reader = .{ .vt = &session.Reader.Bind(@This(), next, deinitReader).vt },
    doc: session.pi_format.Session,
    events: std.ArrayList(session.Event) = .empty,
    index: usize = 0,
    fail_terminal_once: bool = false,
    fail_replay_once: bool = false,
    fail_tool_results: bool = false,
    compact_at_terminal: ?*loop.LoopCtx = null,
    fn init() !@This() {
        return .{ .doc = try session.pi_format.initSession(a, .{ .id = "live", .version = 3, .timestamp = "", .cwd = "synthetic", .parent_session = null }) };
    }
    fn deinit(self: *@This()) void {
        self.doc.deinit();
        for (self.events.items) |ev| ev.free(a);
        self.events.deinit(a);
    }
    fn append(self: *@This(), _: []const u8, ev: session.Event) !void {
        if (self.fail_terminal_once and ev.pi_assistant != null and ev.data == .stop) {
            self.fail_terminal_once = false;
            return error.TerminalNotDurable;
        }
        if (self.fail_tool_results and ev.data == .tool_result) return error.FixtureStoreFailure;
        const owned = try ev.dupe(a);
        errdefer owned.free(a);
        try document.appendEvents(&self.doc, &.{owned});
        try self.events.append(a, owned);
        if (ev.pi_assistant != null and ev.data == .stop) if (self.compact_at_terminal) |ctx| {
            ctx.opts.compact_every = 1;
        };
    }
    fn replay(self: *@This(), _: []const u8) !*session.Reader {
        if (self.fail_replay_once) {
            self.fail_replay_once = false;
            return error.FixtureReloadFailure;
        }
        self.index = 0;
        return &self.reader;
    }
    fn next(self: *@This()) !?session.Event {
        if (self.index == self.events.items.len) return null;
        defer self.index += 1;
        return self.events.items[self.index];
    }
    fn deinitReader(_: *@This()) void {}
    fn deinitStore(_: *@This()) void {}
};

fn options(p: *Provider, m: *Mode, d: []const tools.Entry, store: *session.SessionStore) loop.Opts {
    return .{ .alloc = a, .sid = "live", .prompt = "question", .model = "model", .provider_label = "fixture", .pi_turns = true, .pi_retry = .{ .enabled = false }, .provider = &p.provider, .store = store, .reg = tools.Registry.init(d), .mode = &m.mode_sink, .cancel = &p.flag.cancel_src, .max_turns = 2 };
}

fn assistantBody(body: []const u8) !void {
    const parsed = try std.json.parseFromSlice(std.json.Value, a, body, .{});
    defer parsed.deinit();
    var assistants: usize = 0;
    var calls: usize = 0;
    for (parsed.value.object.get("messages").?.array.items) |msg| {
        if (!std.mem.eql(u8, msg.object.get("role").?.string, "assistant")) continue;
        assistants += 1;
        try std.testing.expectEqualStrings("AC", msg.object.get("content").?.string);
        const details = msg.object.get("reasoning_details") orelse return error.LiveThinkingHistoryMissing;
        try std.testing.expectEqualStrings("opaque", details.array.items[0].object.get("text").?.string);
        try std.testing.expectEqualStrings("sig", details.array.items[0].object.get("signature").?.string);
        calls += msg.object.get("tool_calls").?.array.items.len;
    }
    try std.testing.expectEqual(@as(usize, 1), assistants);
    try std.testing.expectEqual(@as(usize, 2), calls);
}

// This invokes the actual public loop, not an adoption helper or a fabricated
// Hist entry. In RED the next request lacks the metadata even though the stream
// has a complete owned-copy API. Do not replace the assertion with a seam test.
test "thinking history live two-turn request owns ordered content and persists calls once" {
    var store = try Memory.init();
    defer store.deinit();
    var flag = cancel.Flag{};
    var p = Provider{ .flag = &flag };
    defer p.deinit();
    var m = Mode{ .flag = &flag };
    defer m.order.deinit(a);
    var d = Dispatch{};
    const entries = d.entries();
    var ctx = try loop.LoopCtx.init(options(&p, &m, &entries, &store.session_store));
    var alive = true;
    defer if (alive) ctx.deinit();
    _ = try ctx.spin();
    try assistantBody(p.body.?);
    try std.testing.expectEqual(@as(usize, 2), d.effects.load(.monotonic));
    try std.testing.expectEqual(@as(u8, 3), d.seen.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 2), p.copies);
    try std.testing.expectEqualStrings("thtccsrrts", m.order.items);
    ctx.deinit();
    alive = false;
    // Queue/session owners must survive both stream and Hist teardown.
    var carriers: usize = 0;
    for (store.events.items) |ev| if (ev.pi_assistant) |s| {
        carriers += 1;
        try std.testing.expectEqualStrings("fixture", s.provider);
    };
    try std.testing.expectEqual(@as(usize, 2), carriers);
    var calls: usize = 0;
    for (store.doc.entries.items) |entry| if (entry.messageObject()) |msg| {
        if (!std.mem.eql(u8, entry.messageRole() orelse "", "assistant")) continue;
        for (msg.get("content").?.array.items) |block| {
            if (std.mem.eql(u8, block.object.get("type").?.string, "toolCall")) calls += 1;
        }
    };
    try std.testing.expectEqual(@as(usize, 2), calls);
}

test "thinking history live FsStore teardown reload reaches next request without duplicate calls" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var store = try fs.Store.init(.{ .alloc = a, .dir = try tmp.dir.openDir(iog.get(), ".", .{}), .replay = .{ .pi_carriers = true } });
        defer store.deinit();
        var flag = cancel.Flag{};
        var p = Provider{ .flag = &flag };
        defer p.deinit();
        var m = Mode{ .flag = &flag };
        defer m.order.deinit(a);
        var d = Dispatch{};
        const entries = d.entries();
        var opts = options(&p, &m, &entries, store.sessionStore());
        opts.max_turns = 1;
        var ctx = try loop.LoopCtx.init(opts);
        defer ctx.deinit();
        _ = try ctx.spin();
        try std.testing.expectEqual(@as(usize, 2), d.effects.load(.monotonic));
        try std.testing.expectEqual(@as(u8, 3), d.seen.load(.monotonic));
    }
    var store = try fs.Store.init(.{ .alloc = a, .dir = try tmp.dir.openDir(iog.get(), ".", .{}), .replay = .{ .pi_carriers = true } });
    defer store.deinit();
    var flag = cancel.Flag{};
    var p = Provider{ .flag = &flag, .starts = 1 };
    defer p.deinit();
    var m = Mode{ .flag = &flag };
    defer m.order.deinit(a);
    var d = Dispatch{};
    const entries = d.entries();
    var opts = options(&p, &m, &entries, store.sessionStore());
    opts.max_turns = 1;
    var ctx = try loop.LoopCtx.init(opts);
    defer ctx.deinit();
    _ = try ctx.spin();
    try assistantBody(p.body.?);
    try std.testing.expectEqual(@as(usize, 0), d.effects.load(.monotonic));
}

test "thinking history live failed canceled read-error and stopless turns retain one failed assistant" {
    var output: std.Io.Writer.Allocating = .init(a);
    defer output.deinit();
    for ([_]End{ .failed, .read_error, .canceled, .missing_finish }) |end| {
        var store = try Memory.init();
        defer store.deinit();
        var flag = cancel.Flag{};
        var p = Provider{ .flag = &flag, .end = end };
        defer p.deinit();
        var m = Mode{ .flag = &flag, .end = end };
        defer m.order.deinit(a);
        var d = Dispatch{};
        const entries = d.entries();
        var ctx = try loop.LoopCtx.init(options(&p, &m, &entries, &store.session_store));
        var alive = true;
        defer if (alive) ctx.deinit();
        if (end == .read_error) {
            try std.testing.expectError(error.FixtureReadFailure, ctx.spin());
        } else {
            _ = try ctx.spin();
        }
        ctx.deinit();
        alive = false;
        try std.testing.expectEqual(@as(usize, 0), d.effects.load(.monotonic));
        try std.testing.expectEqual(@as(usize, 1), p.copies);
        var assistants: usize = 0;
        var thoughts: usize = 0;
        var carriers: usize = 0;
        for (store.events.items) |ev| if (ev.pi_assistant) |s| {
            carriers += 1;
            try std.testing.expect(s.stop_reason == if (end == .canceled) api.StopReason.canceled else api.StopReason.err);
        };
        for (store.doc.entries.items) |entry| {
            if (!std.mem.eql(u8, entry.messageRole() orelse "", "assistant")) continue;
            assistants += 1;
            const msg = entry.messageObject().?;
            try std.testing.expectEqualStrings(if (end == .canceled) "aborted" else "error", msg.get("stopReason").?.string);
            for (msg.get("content").?.array.items) |block| {
                if (std.mem.eql(u8, block.object.get("type").?.string, "thinking")) {
                    thoughts += 1;
                    try std.testing.expectEqualStrings("B", block.object.get("thinking").?.string);
                    const sig = block.object.get("thinkingSignature") orelse return error.FailedThinkingSignatureMissing;
                    try std.testing.expect(std.mem.startsWith(u8, sig.string, "["));
                }
            }
        }
        try output.writer.print("{s}:assistants={d},thoughts={d},carriers={d}\n", .{ @tagName(end), assistants, thoughts, carriers });
        // Replay failed history through the same public request boundary.
        flag = .{};
        p.end = .success;
        p.starts = 1;
        m.end = .success;
        var replay = try loop.LoopCtx.init(options(&p, &m, &entries, &store.session_store));
        defer replay.deinit();
        _ = try replay.spin();
        const body = try std.json.parseFromSlice(std.json.Value, a, p.body.?, .{});
        defer body.deinit();
        for (body.value.object.get("messages").?.array.items) |msg| {
            try std.testing.expect(!std.mem.eql(u8, msg.object.get("role").?.string, "assistant"));
        }
    }
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "failed:assistants=1,thoughts=1,carriers=1
        \\read_error:assistants=1,thoughts=1,carriers=1
        \\canceled:assistants=1,thoughts=1,carriers=1
        \\missing_finish:assistants=1,thoughts=1,carriers=1
        \\"
    ).expectEqual(output.written());
}

test "thinking history live details-only boundaries persist one owned invisible response" {
    var output: std.Io.Writer.Allocating = .init(a);
    defer output.deinit();
    for ([_]End{ .success, .failed, .read_error, .canceled, .missing_finish }) |end| {
        var store = try Memory.init();
        defer store.deinit();
        var flag = cancel.Flag{};
        var p = Provider{ .flag = &flag, .end = end, .details_only = true };
        defer p.deinit();
        var m = Mode{ .flag = &flag };
        defer m.order.deinit(a);
        var d = Dispatch{};
        const entries = d.entries();
        var opts = options(&p, &m, &entries, &store.session_store);
        opts.max_turns = 1;
        var ctx = try loop.LoopCtx.init(opts);
        var alive = true;
        defer if (alive) ctx.deinit();
        if (end == .read_error) {
            try std.testing.expectError(error.FixtureReadFailure, ctx.spin());
        } else _ = try ctx.spin();
        ctx.deinit();
        alive = false;
        try std.testing.expectEqual(@as(usize, 0), d.effects.load(.monotonic));
        try std.testing.expectEqual(@as(usize, 1), p.copies);
        var assistants: usize = 0;
        var carriers: usize = 0;
        for (store.events.items) |event| if (event.pi_assistant) |snapshot| {
            carriers += 1;
            try std.testing.expectEqual(@as(usize, 1), snapshot.content.len);
            try std.testing.expectEqualStrings("", snapshot.content[0].thinking.text);
            try std.testing.expectEqualStrings("[{\"type\":\"reasoning.encrypted\",\"data\":\"opaque\"}]", snapshot.content[0].thinking.signature orelse return error.MissingOpaqueSignature);
            try std.testing.expectEqual(if (end == .canceled) api.StopReason.canceled else if (end == .success) api.StopReason.tool else api.StopReason.err, snapshot.stop_reason.?);
        };
        for (store.doc.entries.items) |entry| {
            if (!std.mem.eql(u8, entry.messageRole() orelse "", "assistant")) continue;
            assistants += 1;
            const blocks = entry.messageObject().?.get("content").?.array.items;
            try std.testing.expectEqual(@as(usize, 1), blocks.len);
            try std.testing.expectEqualStrings("thinking", blocks[0].object.get("type").?.string);
            try std.testing.expectEqualStrings("", blocks[0].object.get("thinking").?.string);
        }
        // Encrypted metadata must not be invented as text/thinking display.
        try std.testing.expect(std.mem.indexOfAny(u8, m.order.items, "thc") == null);
        try output.writer.print("{s}:assistants={d},carriers={d}\n", .{ @tagName(end), assistants, carriers });
    }
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "success:assistants=1,carriers=1
        \\failed:assistants=1,carriers=1
        \\read_error:assistants=1,carriers=1
        \\canceled:assistants=1,carriers=1
        \\missing_finish:assistants=1,carriers=1
        \\"
    ).expectEqual(output.written());
}

test "thinking history live capture OOM cannot dispatch or publish a successful partial" {
    var store = try Memory.init();
    defer store.deinit();
    var flag = cancel.Flag{};
    var p = Provider{ .flag = &flag, .copy_error = true };
    defer p.deinit();
    var m = Mode{ .flag = &flag };
    defer m.order.deinit(a);
    var d = Dispatch{};
    const entries = d.entries();
    var ctx = try loop.LoopCtx.init(options(&p, &m, &entries, &store.session_store));
    defer ctx.deinit();
    try std.testing.expectError(error.OutOfMemory, ctx.spin());
    try std.testing.expectEqual(@as(usize, 0), d.effects.load(.monotonic));
    for (store.events.items) |ev| if (ev.data == .stop) {
        try std.testing.expect(ev.data.stop.reason == .err);
    };
}

test "thinking history A1 terminal append failure refuses held tools and false session publication" {
    var store = try Memory.init();
    defer store.deinit();
    store.fail_terminal_once = true;
    var flag = cancel.Flag{};
    var p = Provider{ .flag = &flag };
    defer p.deinit();
    var m = Mode{ .flag = &flag };
    defer m.order.deinit(a);
    var d = Dispatch{};
    const entries = d.entries();
    var ctx = try loop.LoopCtx.init(options(&p, &m, &entries, &store.session_store));
    defer ctx.deinit();
    try std.testing.expectError(error.TerminalNotDurable, ctx.spin());
    try std.testing.expectEqual(@as(usize, 0), d.effects.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 0), m.terminal_sessions);
    // Reusing exactly this context must not resend the successful partial call.
    _ = try ctx.spin();
    try expectNoAssistant(p.body.?);
}

fn expectNoAssistant(bytes: []const u8) !void {
    const parsed = try std.json.parseFromSlice(std.json.Value, a, bytes, .{});
    defer parsed.deinit();
    for (parsed.value.object.get("messages").?.array.items) |msg| {
        try std.testing.expect(!std.mem.eql(u8, "assistant", msg.object.get("role").?.string));
    }
}

test "thinking history A2 post-call clone OOM finalizes before same-context retry" {
    try postCallOom(false);
}

test "thinking history A2 held-list OOM finalizes before same-context retry" {
    try postCallOom(true);
}

fn postCallOom(list_failure: bool) !void {
    {
        var store = try Memory.init();
        defer store.deinit();
        var flag = cancel.Flag{};
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
        var p = Provider{ .flag = &flag, .reset_failure = &failing };
        defer p.deinit();
        var m = Mode{ .flag = &flag, .allocation_failure = &failing, .fail_hold_list = list_failure };
        defer m.order.deinit(a);
        defer if (m.saved_arena) |*arena| arena.deinit();
        var d = Dispatch{};
        const entries = d.entries();
        var ctx = try loop.LoopCtx.init(options(&p, &m, &entries, &store.session_store));
        defer {
            ctx.opts.alloc = a;
            if (m.saved_arena) |saved| {
                ctx.turn_arena.deinit();
                ctx.turn_arena = saved;
                m.saved_arena = null;
            }
            ctx.deinit();
        }
        m.ctx = &ctx;
        try std.testing.expectError(error.OutOfMemory, ctx.spin());
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expectEqual(@as(usize, 1), p.copies);
        try std.testing.expectEqual(@as(usize, 0), d.effects.load(.monotonic));
        var failed_carriers: usize = 0;
        for (store.events.items) |event| if (event.pi_assistant) |snapshot| {
            try std.testing.expect(snapshot.stop_reason == .err);
            failed_carriers += 1;
        };
        try std.testing.expectEqual(@as(usize, 1), failed_carriers);
        ctx.opts.alloc = a;
        failing.fail_index = std.math.maxInt(usize);
        m.allocation_failure = null;
        if (m.saved_arena) |saved| {
            ctx.turn_arena.deinit();
            ctx.turn_arena = saved;
            m.saved_arena = null;
        }
        _ = try ctx.spin();
        try expectNoAssistant(p.body.?);
    }
}

const TerminalFault = enum { compact, reload, mode };
const FaultCompactor = struct {
    compactor: loop.Compactor = .{ .vt = &loop.Compactor.Bind(@This(), run).vt },
    store: *Memory,
    kind: TerminalFault,
    armed: bool = true,
    fn run(self: *@This(), _: []const u8, _: i64) !void {
        if (!self.armed or self.store.events.items.len == 0) return;
        const last = self.store.events.items[self.store.events.items.len - 1];
        if (last.pi_assistant == null or last.data != .stop) return;
        self.armed = false;
        if (self.kind == .compact) return error.FixtureCompactionFailure;
        if (self.kind == .reload) self.store.fail_replay_once = true;
    }
};

test "thinking history A3 post-terminal compaction failure resolves held calls" {
    try postTerminalFault(.compact);
}

test "thinking history A3 post-terminal reload failure resolves held calls" {
    try postTerminalFault(.reload);
}

test "thinking history A3 post-terminal mode failure resolves held calls" {
    try postTerminalFault(.mode);
}

fn postTerminalFault(fault: TerminalFault) !void {
    var summary: std.Io.Writer.Allocating = .init(a);
    defer summary.deinit();
    {
        var store = try Memory.init();
        defer store.deinit();
        var flag = cancel.Flag{};
        var p = Provider{ .flag = &flag };
        defer p.deinit();
        var m = Mode{ .flag = &flag, .fail_terminal_once = fault == .mode };
        defer m.order.deinit(a);
        var d = Dispatch{};
        const entries = d.entries();
        var compactor = FaultCompactor{ .store = &store, .kind = fault };
        var opts = options(&p, &m, &entries, &store.session_store);
        opts.compactor = if (fault == .mode) null else &compactor.compactor;
        opts.compact_every = 1000;
        var ctx = try loop.LoopCtx.init(opts);
        var alive = true;
        defer if (alive) ctx.deinit();
        // No compaction before the terminal: the injected fault specifically
        // exercises the fallible work AFTER its successful store.append.
        store.compact_at_terminal = &ctx;
        try std.testing.expectError(switch (fault) {
            .compact => error.FixtureCompactionFailure,
            .reload => error.FixtureReloadFailure,
            .mode => error.FixtureModeFailure,
        }, ctx.spin());
        try std.testing.expectEqual(@as(usize, 0), d.effects.load(.monotonic));
        var results: usize = 0;
        for (store.events.items) |event| if (event.data == .tool_result) {
            try std.testing.expect(event.data.tool_result.is_err);
            results += 1;
        };
        try std.testing.expectEqual(@as(usize, 2), results);
        store.compact_at_terminal = null;
        ctx.deinit();
        alive = false;
        var replay = try loop.LoopCtx.init(options(&p, &m, &entries, &store.session_store));
        defer replay.deinit();
        _ = try replay.spin();
        const parsed = try std.json.parseFromSlice(std.json.Value, a, p.body.?, .{});
        defer parsed.deinit();
        var calls: usize = 0;
        var replies: usize = 0;
        for (parsed.value.object.get("messages").?.array.items) |msg| {
            if (msg.object.get("tool_calls")) |value| calls += value.array.items.len;
            if (std.mem.eql(u8, "tool", msg.object.get("role").?.string)) replies += 1;
        }
        try summary.writer.print("effects={d},calls={d},results={d}", .{ d.effects.load(.monotonic), calls, replies });
    }
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "effects=0,calls=2,results=2"
    ).expectEqual(summary.written());
}

test "thinking history F3 held-call recovery store failure preserves the original cause" {
    var store = try Memory.init();
    defer store.deinit();
    var flag = cancel.Flag{};
    var p = Provider{ .flag = &flag };
    defer p.deinit();
    var m = Mode{ .flag = &flag };
    defer m.order.deinit(a);
    var d = Dispatch{};
    const entries = d.entries();
    var compactor = FaultCompactor{ .store = &store, .kind = .compact };
    var opts = options(&p, &m, &entries, &store.session_store);
    opts.compactor = &compactor.compactor;
    opts.compact_every = 1000;
    var ctx = try loop.LoopCtx.init(opts);
    defer ctx.deinit();
    store.compact_at_terminal = &ctx;
    store.fail_tool_results = true;
    // The original compaction failure is returned; the storage failure that
    // blocked resolving the held calls is observable as a write error.
    try std.testing.expectError(error.FixtureCompactionFailure, ctx.spin());
    try std.testing.expectEqualStrings("FixtureStoreFailure", m.write_err orelse return error.StoreFailureLost);
    try std.testing.expectEqual(@as(usize, 0), d.effects.load(.monotonic));
}

test "thinking history A5 propagated read error preserves parent public event sequence" {
    var store = try Memory.init();
    defer store.deinit();
    var flag = cancel.Flag{};
    var p = Provider{ .flag = &flag, .end = .read_error };
    defer p.deinit();
    var m = Mode{ .flag = &flag, .trace_public = true };
    defer m.order.deinit(a);
    defer m.public.deinit(a);
    var d = Dispatch{};
    const entries = d.entries();
    var ctx = try loop.LoopCtx.init(options(&p, &m, &entries, &store.session_store));
    defer ctx.deinit();
    try std.testing.expectError(error.FixtureReadFailure, ctx.spin());
    // Parent 70619a2 loop.zig:1090-1097 reports one session runtime error,
    // without synthesizing either a provider stop or a session stop.
    const visible: []const u8 = m.public.items;
    try (@import("ohsnap"){}).snap(@src(),
        \\[]const u8
        \\  "S:prompt;P:text;S:text;P:thinking;S:thinking;P:text;S:text;P:tool_call;S:tool_call;P:tool_call;S:tool_call;S:err;"
    ).expectEqual(visible);
    var carriers: usize = 0;
    for (store.events.items) |event| if (event.pi_assistant) |snapshot| {
        carriers += 1;
        try std.testing.expect(snapshot.stop_reason == .err);
        try std.testing.expectEqualStrings("runtime:stream_next:FixtureReadFailure", snapshot.error_message orelse return error.MissingReadError);
    };
    try std.testing.expectEqual(@as(usize, 1), carriers);
}

test "thinking history A6 failed fixture origin setup releases decoder before installation" {
    var flag = cancel.Flag{};
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 1, .resize_fail_index = 0 });
    const origin: [8192]u8 = @splat('x');
    var p = Provider{ .flag = &flag, .decoder_alloc = failing.allocator(), .origin = &origin, .origin_model = &origin };
    // RED must fail an assertion, not leak/panic during fixture cleanup.
    defer {
        if (p.decoder) |*decoder| {
            decoder.deinit();
            p.decoder = null;
        }
        p.deinit();
    }
    try std.testing.expectError(error.OutOfMemory, p.start(.{ .model = "model", .msgs = &.{} }));
    try std.testing.expect(p.decoder == null);
    try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
}

const FakeSleep = struct {
    sleeper: loop.Sleeper = .{ .vt = &loop.Sleeper.Bind(@This(), sleep).vt },
    delays: [4]u64 = undefined,
    n: usize = 0,
    fn sleep(self: *@This(), ms: u64) loop.Sleeper.End {
        self.delays[self.n] = ms;
        self.n += 1;
        return .elapsed;
    }
};

test "thinking history live a stopless turn is retried after Pi's 2000 ms and the failed assistant stays persisted" {
    // Pi: "Stream ended without finish_reason" is retryable; the errored message is removed from the
    // request context but stays in the session file (agent-session.js:2286-2331).
    var store = try Memory.init();
    defer store.deinit();
    var flag = cancel.Flag{};
    var p = Provider{ .flag = &flag, .end = .missing_finish };
    defer p.deinit();
    var m = Mode{ .flag = &flag, .end = .missing_finish };
    defer m.order.deinit(a);
    var d = Dispatch{};
    const entries = d.entries();
    var fake: FakeSleep = .{};
    var opts = options(&p, &m, &entries, &store.session_store);
    opts.pi_retry = .{};
    opts.sleeper = &fake.sleeper;
    var ctx = try loop.LoopCtx.init(opts);
    defer ctx.deinit();
    _ = try ctx.spin();
    try std.testing.expectEqual(@as(usize, 1), fake.n);
    try std.testing.expectEqual(@as(u64, 2000), fake.delays[0]);
    try std.testing.expectEqual(@as(usize, 2), p.starts);
    try std.testing.expectEqual(@as(usize, 0), d.effects.load(.monotonic));
    var failed: usize = 0;
    for (store.events.items) |ev| if (ev.pi_assistant) |snapshot| {
        if (snapshot.stop_reason == api.StopReason.err) failed += 1;
    };
    try std.testing.expectEqual(@as(usize, 1), failed);
    const body = try std.json.parseFromSlice(std.json.Value, a, p.body.?, .{});
    defer body.deinit();
    for (body.value.object.get("messages").?.array.items) |msg| {
        try std.testing.expect(!std.mem.eql(u8, msg.object.get("role").?.string, "assistant"));
    }
}
