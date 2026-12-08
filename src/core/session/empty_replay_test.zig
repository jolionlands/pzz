//! Canonical Pi JSONL -> filesystem replay -> real loop -> next request.
const std = @import("std");
const iog = @import("iog");
const session = @import("../session.zig");
const loop = @import("../loop.zig");
const providers = @import("../providers.zig");
const tools = @import("../tools.zig");

fn fixture(comptime reason: ?[]const u8) []const u8 {
    return
    \\{"type":"session","version":3,"id":"empty-replay","timestamp":"2026-10-26T00:00:00.000Z","cwd":"C:/tmp"}
    \\{"type":"message","id":"u1","parentId":null,"timestamp":"2026-10-26T00:00:00.000Z","message":{"role":"user","content":[{"type":"text","text":"go"}],"timestamp":1}}
    \\{"type":"message","id":"a1","parentId":"u1","timestamp":"2026-10-26T00:00:00.000Z","message":{"role":"assistant","content":[{"type":"toolCall","id":"c1","name":"read","arguments":{}}],"api":"openai-completions","provider":"fixture","model":"m1","usage":{"input":1100,"output":100,"cacheRead":0,"cacheWrite":0,"totalTokens":1200,"cost":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0,"total":0}},"stopReason":"toolUse","timestamp":2}}
    \\{"type":"message","id":"t1","parentId":"a1","timestamp":"2026-10-26T00:00:00.000Z","message":{"role":"toolResult","toolCallId":"c1","toolName":"read","content":[],"isError":false,"timestamp":3}}
    ++ "\n" ++ if (reason) |value|
        "{\"type\":\"message\",\"id\":\"a2\",\"parentId\":\"t1\",\"timestamp\":\"2026-10-26T00:00:00.000Z\",\"message\":{\"role\":\"assistant\",\"content\":[],\"api\":\"openai-completions\",\"provider\":\"fixture\",\"model\":\"m1\",\"usage\":{\"input\":9800,\"output\":100,\"cacheRead\":0,\"cacheWrite\":0,\"totalTokens\":9900,\"cost\":{\"input\":0,\"output\":0,\"cacheRead\":0,\"cacheWrite\":0,\"total\":0}},\"stopReason\":\"" ++ value ++ "\",\"errorMessage\":\"request failed\",\"timestamp\":4}}\n"
    else
        "";
}

const Capture = struct {
    provider: providers.Provider = .{ .vt = &providers.Provider.Bind(@This(), start).vt },
    stream: providers.Stream = .{ .vt = &providers.Stream.Bind(@This(), next, close).vt },
    mode_sink: loop.ModeSink = .{ .vt = &loop.ModeSink.Bind(@This(), push).vt },
    alloc: std.mem.Allocator,
    pi: bool,
    body: ?[]u8 = null,
    estimate: u64 = 0,
    reply: u64 = 0,
    successful_usage: ?u64 = null,
    replayed_failed_usage: bool = false,
    replayed_failed_stop: bool = false,

    fn start(self: *@This(), req: providers.Request) !*providers.Stream {
        if (self.body != null) return error.UnexpectedSecondRequest;
        for (req.msgs) |msg| for (msg.parts) |part| {
            if (part == .tool_call and std.mem.eql(u8, part.tool_call.id, "c1")) {
                self.successful_usage = msg.usage_tokens;
                try std.testing.expect(!msg.failed);
            }
        };
        if (self.pi) {
            var arena = std.heap.ArenaAllocator.init(self.alloc);
            defer arena.deinit();
            const a = arena.allocator();
            const wire = try providers.pi_wire.resolve(a, .{
                .id = "m1",
                .provider = "fixture",
                .base_url = "https://example.invalid/v1",
                .context_window = 10000,
                .max_tokens = 4096,
            });
            self.estimate = try providers.pi_wire.estimateContextTokens(a, req);
            self.reply = try providers.pi_wire.replyLimit(a, req, &wire);
            self.body = try self.alloc.dupe(u8, try providers.pi_wire.writeBody(a, req, &wire));
        } else {
            self.body = try providers.openai_compat.writeChatBody(self.alloc, req, .{});
        }
        return &self.stream;
    }

    fn next(_: *@This()) !?providers.Event {
        return null;
    }

    fn close(_: *@This()) void {}

    fn push(self: *@This(), ev: loop.ModeEv) !void {
        if (ev == .replay) switch (ev.replay.data) {
            .usage => |usage| if (usage.in_tok == 9800 and usage.out_tok == 100) {
                self.replayed_failed_usage = true;
            },
            .stop => |stop| if (stop.reason == .err or stop.reason == .canceled) {
                self.replayed_failed_stop = true;
            },
            else => {},
        };
    }

    fn deinit(self: *@This()) void {
        if (self.body) |body| self.alloc.free(body);
    }
};

fn replay(raw: []const u8, pi_mode: bool, keep_failed: bool) !Capture {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "empty-replay.jsonl", .data = raw });
    var store = try session.FsStore.init(.{
        .alloc = a,
        .dir = try tmp.dir.openDir(iog.get(), ".", .{}),
    });
    defer store.deinit();
    var capture = Capture{ .alloc = a, .pi = pi_mode };
    errdefer capture.deinit();
    var ctx = try loop.LoopCtx.init(.{
        .alloc = a,
        .sid = "empty-replay",
        .pi_turns = pi_mode,
        .pi_keep_failed = keep_failed,
        .skip_prompt_guard = true,
        .prompt = "x",
        .model = "m1",
        .provider = &capture.provider,
        .store = store.sessionStore(),
        .reg = tools.Registry.init(&.{}),
        .mode = &capture.mode_sink,
        .provider_opts = .{ .max_out = 4096 },
        .max_turns = 1,
    });
    defer ctx.deinit();
    _ = try ctx.spin();
    // A replay plus a new prompt may append, but must not rewrite or discard
    // the canonical failed response, its usage, or its error text (T12).
    const after = try tmp.dir.readFileAlloc(iog.get(), "empty-replay.jsonl", a, .limited(65536));
    defer a.free(after);
    try std.testing.expect(std.mem.startsWith(u8, after, raw));
    return capture;
}

fn checkPi(comptime reason: []const u8) !void {
    for ([_]bool{ false, true }) |keep_failed| {
        var got = try replay(fixture(reason), true, keep_failed);
        defer got.deinit();
        std.debug.print("C06 empty replay {s} keep_failed={any}: usage={?d} estimate={d} reply={d}\n", .{ reason, keep_failed, got.successful_usage, got.estimate, got.reply });
        try std.testing.expect(got.replayed_failed_usage and got.replayed_failed_stop);
        try std.testing.expectEqual(@as(?u64, 1200), got.successful_usage);
        try std.testing.expectEqual(@as(u64, 1201), got.estimate);
        try std.testing.expectEqual(@as(u64, 4096), got.reply);
        var baseline = try replay(fixture(null), true, keep_failed);
        defer baseline.deinit();
        try std.testing.expectEqualStrings(baseline.body.?, got.body.?);
    }
}

test "C06 empty replay error retains successful usage for the next request" {
    try checkPi("error");
}

test "C06 empty replay aborted retains successful usage for the next request" {
    try checkPi("aborted");
}

test "C06 empty replay native request bytes stay unchanged for both failure reasons" {
    var baseline = try replay(fixture(null), false, false);
    defer baseline.deinit();
    inline for (.{ "error", "aborted" }) |reason| {
        var got = try replay(fixture(reason), false, false);
        defer got.deinit();
        try std.testing.expect(got.replayed_failed_usage and got.replayed_failed_stop);
        try std.testing.expectEqualStrings(baseline.body.?, got.body.?);
    }
}

fn importFailure(alloc: std.mem.Allocator) !void {
    inline for (.{ "error", "aborted" }) |reason| {
        var doc = try session.pi_format.parseSession(alloc, fixture(reason));
        defer doc.deinit();
        const events = try session.pi_interop.importEvents(alloc, &doc);
        defer session.pi_interop.freeEvents(alloc, events);
        var found_usage = false;
        var found_stop = false;
        for (events) |event| switch (event.data) {
            .usage => |usage| if (usage.in_tok == 9800 and usage.out_tok == 100) {
                found_usage = true;
            },
            .stop => |stop| if (stop.reason == .err or stop.reason == .canceled) {
                found_stop = true;
            },
            else => {},
        };
        try std.testing.expect(found_usage and found_stop);
    }
}

test "C06 empty replay import retains failed usage and propagates allocation failures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, importFailure, .{});
}
