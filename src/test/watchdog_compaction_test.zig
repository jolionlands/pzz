//! Queued watchdog delivery around real threshold compaction, with a durable
//! file store and the production automatic-compaction runner.
const std = @import("std");
const iog = @import("iog");
const OhSnap = @import("ohsnap");
const loop = @import("../core/loop.zig");
const p = @import("../core/providers.zig");
const session = @import("../core/session.zig");
const document = @import("../core/session/document.zig");
const pc = @import("../core/session/pi_compaction.zig");
const tools = @import("../core/tools.zig");
const Runner = @import("../app/pi_auto_compact.zig").Runner;
const Bridge = @import("../app/watchdog_delivery.zig").Bridge;
const a = std.testing.allocator;
const sid = "public-watchdog-compaction";
const warning = "<subagent_watchdog>keep this warning verbatim</subagent_watchdog>";
const later = "<subagent_watchdog>arrived during compaction</subagent_watchdog>";

const tool_turn = [_]p.Event{
    .{ .text = "public tool turn context public tool turn context public tool turn context public tool turn context public tool turn context public tool turn context public tool turn context public tool turn context public tool turn context public tool turn context public tool turn context public tool turn context public tool turn context public tool turn context public tool turn context public tool turn context" },
    .{ .tool_call = .{ .id = "first", .name = "public_missing_tool", .args = "{}" } },
    .{ .tool_call = .{ .id = "second", .name = "public_missing_tool", .args = "{}" } },
    .{ .usage = .{ .in_tok = 10000, .out_tok = 6, .tot_tok = 10006 } },
    .{ .stop = .{ .reason = .tool } },
};
const done = [_]p.Event{ .{ .text = "done" }, .{ .stop = .{ .reason = .done } } };
const summary = [_]p.Event{ .{ .text = "public fixture summary" }, .{ .stop = .{ .reason = .done } } };

const Guard = enum { normal, end, max_turns, cancel };
const Case = struct {
    before: bool = true,
    during: ?[]const u8 = null,
    mode: Bridge.Mode = .one_at_a_time,
    guard: Guard = .normal,
};
const Result = struct {
    main_requests: usize,
    summaries: usize,
    threshold_compactions: usize,
    tool_results_at_summary: usize,
    durable_warnings_at_summary: usize,
    summary_has_warning: bool,
    next_has_summary: bool,
    next_warning: []u8,
    next_has_later: bool,
    compactions: usize,
    warnings: usize,
    warning_after_compaction: bool,
    pending: usize,

    fn deinit(self: Result) void {
        a.free(self.next_warning);
    }
};

const Fixture = struct {
    provider: p.Provider = .{ .vt = &p.Provider.Bind(@This(), start).vt },
    stream: p.Stream = .{ .vt = &p.Stream.Bind(@This(), next, nop).vt },
    mode_sink: loop.ModeSink = .{ .vt = &loop.ModeSink.Bind(@This(), push).vt },
    cancel_src: loop.CancelSrc = .{ .vt = &loop.CancelSrc.Bind(@This(), canceled).vt },
    dir: std.Io.Dir,
    bridge: *Bridge,
    opts: Case,
    script: []const p.Event = &.{},
    pos: usize = 0,
    main_requests: usize = 0,
    summaries: usize = 0,
    threshold_compactions: usize = 0,
    tool_results_at_summary: usize = 0,
    durable_warnings_at_summary: usize = 0,
    summary_has_warning: bool = false,
    next_has_summary: bool = false,
    next_warning: ?[]u8 = null,
    next_has_later: bool = false,
    finish_calls: usize = 0,
    cancel_requested: bool = false,

    fn nop(_: *@This()) void {}
    fn canceled(self: *@This()) bool {
        return self.cancel_requested;
    }
    fn deinit(self: *@This()) void {
        if (self.next_warning) |text| a.free(text);
    }
    fn enqueue(self: *@This(), text: []const u8) !void {
        const sink = self.bridge.sink();
        try sink.send_fn(sink.context, text, .{ .deliver_as = .steer });
    }
    fn start(self: *@This(), req: p.Request) !*p.Stream {
        self.pos = 0;
        if (std.mem.eql(u8, req.model, "summary-model")) {
            var doc = try document.load(a, self.dir, sid);
            defer doc.deinit();
            for (doc.entries.items) |entry| {
                if (entry.kind == .custom_message) self.durable_warnings_at_summary += 1;
                if (self.summaries == 0) if (try pc.entryMessage(&entry)) |message| {
                    if (message == .tool_result) self.tool_results_at_summary += 1;
                };
            }
            for (req.msgs) |message| for (message.parts) |part| switch (part) {
                .text => |text| {
                    self.summary_has_warning = self.summary_has_warning or
                        std.mem.indexOf(u8, text, warning) != null or
                        std.mem.indexOf(u8, text, later) != null;
                },
                else => {},
            };
            if (self.summaries == 0) if (self.opts.during) |text| try self.enqueue(text);
            self.summaries += 1;
            self.script = &summary;
        } else {
            if (self.main_requests >= 2) return error.UnexpectedMainRequest;
            if (self.main_requests == 1) {
                for (req.msgs) |message| for (message.parts) |part| switch (part) {
                    .text => |text| {
                        if (std.mem.eql(u8, text, warning)) {
                            if (self.next_warning != null) return error.DuplicateWarningInRequest;
                            self.next_warning = try a.dupe(u8, text);
                        }
                        self.next_has_later = self.next_has_later or std.mem.eql(u8, text, later);
                        self.next_has_summary = self.next_has_summary or std.mem.indexOf(u8, text, "public fixture summary") != null;
                    },
                    else => {},
                };
            }
            self.script = if (self.main_requests == 0) &tool_turn else &done;
            self.main_requests += 1;
        }
        return &self.stream;
    }
    fn next(self: *@This()) !?p.Event {
        if (self.pos == self.script.len) return null;
        defer self.pos += 1;
        return self.script[self.pos];
    }
    fn push(self: *@This(), ev: loop.ModeEv) !void {
        if (ev == .compaction) switch (ev.compaction) {
            .start => |reason| if (reason == .threshold) {
                self.threshold_compactions += 1;
            },
            else => {},
        };
    }
    fn finish(ctx: ?*anyopaque, _: *const loop.CompletedTurn) anyerror!?loop.TurnDecision {
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        self.finish_calls += 1;
        if (self.finish_calls == 1) {
            if (self.opts.before) try self.enqueue(warning);
            if (self.opts.guard == .end) return .end;
            if (self.opts.guard == .cancel) self.cancel_requested = true;
            return null;
        }
        return .end;
    }
};

fn exercise(opts: Case) !Result {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.openDir(iog.get(), ".", .{});
    var store = try session.FsStore.init(.{ .alloc = a, .dir = dir, .replay = .{ .pi_carriers = true } });
    defer store.deinit();
    const path = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(path);
    // A completed, low-usage prior turn gives compaction something to fold.
    // Its small usage stays below the startup threshold; the tool turn crosses it.
    // The retained budget covers both results, then cuts at their assistant.
    try store.sessionStore().append(sid, .{ .at_ms = 1, .data = .{ .prompt = .{ .text = "public older context that the summarizer should fold away" } } });
    try store.sessionStore().append(sid, .{ .at_ms = 2, .data = .{ .text = .{ .text = "public older answer" } } });
    try store.sessionStore().append(sid, .{ .at_ms = 3, .data = .{ .usage = .{ .in_tok = 10, .out_tok = 2, .tot_tok = 12 } } });
    try store.sessionStore().append(sid, .{ .at_ms = 4, .data = .{ .stop = .{ .reason = .done } } });
    var bridge = Bridge.init(a);
    defer bridge.deinit();
    bridge.setModes(opts.mode, opts.mode);
    var fixture: Fixture = .{ .dir = tmp.dir, .bridge = &bridge, .opts = opts };
    defer fixture.deinit();
    const settings = pc.Settings{
        .enabled = true,
        .reserve_tokens = 64,
        .keep_recent_tokens = 64,
    };
    var runner: Runner = .{
        .alloc = a,
        .provider = &fixture.provider,
        .model = "summary-model",
        .model_max_tokens = 256,
        .settings = settings,
        .session_dir = path,
    };
    _ = try loop.run(.{
        .alloc = a,
        .sid = sid,
        .prompt = "continue",
        .model = "session-model",
        .provider = &fixture.provider,
        .store = store.sessionStore(),
        .mode = &fixture.mode_sink,
        .cancel = &fixture.cancel_src,
        .reg = tools.Registry.init(&.{}),
        .pi_turns = true,
        .messages = bridge.source(),
        .hooks = .{ .context = &fixture, .finish_turn = Fixture.finish },
        .max_turns = if (opts.guard == .max_turns) 1 else 0,
        .pi_compaction = .{ .settings = settings, .context_window = 1000, .max_tokens = 256, .runner = &runner.compact_runner },
    });
    try bridge.checkError();
    if (opts.guard != .normal) {
        const Retention = struct {
            fn put(_: ?*anyopaque, _: loop.QueuedMessage, _: *bool) anyerror!void {
                return error.ActiveMessageWasFlushedAfterRun;
            }
        };
        try std.testing.expect((try bridge.idle(.{ .context = null, .put_fn = Retention.put })) == null);
    }
    try store.flushAll();
    var doc = try document.load(a, tmp.dir, sid);
    defer doc.deinit();
    var compactions: usize = 0;
    var warnings: usize = 0;
    var warning_after_compaction = true;
    for (doc.entries.items) |entry| {
        if (entry.kind == .compaction) compactions += 1;
        if (entry.kind == .custom_message) {
            warnings += 1;
            warning_after_compaction = warning_after_compaction and compactions != 0;
        }
    }
    return .{
        .main_requests = fixture.main_requests,
        .summaries = fixture.summaries,
        .threshold_compactions = fixture.threshold_compactions,
        .tool_results_at_summary = fixture.tool_results_at_summary,
        .durable_warnings_at_summary = fixture.durable_warnings_at_summary,
        .summary_has_warning = fixture.summary_has_warning,
        .next_has_summary = fixture.next_has_summary,
        .next_warning = try a.dupe(u8, fixture.next_warning orelse ""),
        .next_has_later = fixture.next_has_later,
        .compactions = compactions,
        .warnings = warnings,
        .warning_after_compaction = warning_after_compaction,
        .pending = bridge.pendingCount(),
    };
}

fn expectPrepared(result: Result) !void {
    try std.testing.expectEqual(@as(usize, 2), result.main_requests);
    try std.testing.expect(result.summaries != 0);
    try std.testing.expectEqual(@as(usize, 1), result.threshold_compactions);
    try std.testing.expectEqual(@as(usize, 2), result.tool_results_at_summary);
    try std.testing.expectEqual(@as(usize, 0), result.durable_warnings_at_summary);
    try std.testing.expect(!result.summary_has_warning);
    try std.testing.expect(result.next_has_summary);
    try std.testing.expectEqual(@as(usize, 1), result.compactions);
    try std.testing.expectEqual(@as(usize, 1), result.warnings);
    try std.testing.expect(result.warning_after_compaction);
    try (OhSnap{}).snap(@src(),
        \\[]const u8
        \\  "<subagent_watchdog>keep this warning verbatim</subagent_watchdog>"
    ).expectEqual(@as([]const u8, result.next_warning));
}

test "P20-compaction queued warning follows real threshold compaction" {
    const result = try exercise(.{});
    defer result.deinit();
    try expectPrepared(result);
    try std.testing.expectEqual(@as(usize, 0), result.pending);
}

test "P20-compaction steering arriving during compaction reaches ensuing request" {
    const result = try exercise(.{ .before = false, .during = warning });
    defer result.deinit();
    try expectPrepared(result);
    try std.testing.expectEqual(@as(usize, 0), result.pending);
}

test "P20-compaction nonempty snapshot excludes compaction enqueues in both modes" {
    for ([_]Bridge.Mode{ .one_at_a_time, .all }) |mode| {
        const result = try exercise(.{ .during = later, .mode = mode });
        defer result.deinit();
        try expectPrepared(result);
        try std.testing.expect(!result.next_has_later);
        try std.testing.expectEqual(@as(usize, 1), result.pending);
    }
}

test "P20-compaction explicit end abort and max turns retain queued steering" {
    for ([_]Guard{ .end, .cancel, .max_turns }) |guard| {
        const result = try exercise(.{ .guard = guard });
        defer result.deinit();
        try std.testing.expectEqual(@as(usize, 1), result.main_requests);
        try std.testing.expectEqual(@as(usize, 0), result.summaries);
        try std.testing.expectEqual(@as(usize, 0), result.compactions);
        try std.testing.expectEqual(@as(usize, 0), result.warnings);
        try std.testing.expectEqual(@as(usize, 1), result.pending);
    }
}
