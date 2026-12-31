//! CORE-06 inc 4: Pi's agent-level auto-retry in the real LoopCtx.
//! Expected delays, notices, request counts and persisted failures come from the recorded
//! Pi 0.85.1 AgentSession cases (`providers/core06c_session_reference.json`, group S);
//! nothing here is a hand-written expectation of Pi behavior except where a test says so.
const std = @import("std");
const loop = @import("loop.zig");
const p = @import("providers.zig");
const session = @import("session.zig");
const tools = @import("tools.zig");
const oh = @import("ohsnap");

const pc = @import("session/pi_compaction.zig");
const no_grow = @import("no_grow.zig");
const alloc_layout = @import("testutil/alloc_layout.zig");

const reference = @embedFile("providers/core06c_session_reference.json");

const FailFirst = enum { none, start, stream };

const Rig = struct {
    provider: p.Provider = .{ .vt = &p.Provider.Bind(@This(), start).vt },
    stream: p.Stream = .{ .vt = &p.Stream.Bind(@This(), next, streamDeinit).vt },
    session_store: session.SessionStore = .{ .vt = &session.SessionStore.Bind(@This(), append, replay, storeDeinit).vt },
    reader: session.Reader = .{ .vt = &session.Reader.Bind(@This(), read, readerDeinit).vt },
    mode_sink: loop.ModeSink = .{ .vt = &loop.ModeSink.Bind(@This(), push).vt },
    sleeper: loop.Sleeper = .{ .vt = &loop.Sleeper.Bind(@This(), sleep).vt },
    cancel_src: loop.CancelSrc = .{ .vt = &loop.CancelSrc.Bind(@This(), canceled).vt },
    compact_runner: loop.PiCompactRunner = .{ .vt = &loop.PiCompactRunner.Bind(@This(), compactContext, compactRun).vt },
    compaction: ?loop.PiCompaction = null,
    compact_outcome: enum { compacted, nothing, failed, canceled, io_error } = .compacted,
    compact_runs: usize = 0,
    active_stream: bool = false,
    stale_stream: bool = false,
    /// The context estimate `compactContext` reports once; later reads see 0.
    ctx_tokens_once: f64 = 0,
    /// Transport failure of the first request: its start() or its stream fails with a Zig error.
    fail_first: FailFirst = .none,
    arena: std.heap.ArenaAllocator,
    scripts: []const []const p.Event,
    cancel_first_sleep: bool = false,
    cancel_on_start: ?*loop.RetryWait = null,
    fail_start: bool = false,
    settled_aborted: ?bool = null,
    events: std.ArrayListUnmanaged(session.Event) = .empty,
    read_idx: usize = 0,
    starts: usize = 0,
    idx: usize = 0,
    delays: std.ArrayListUnmanaged(u64) = .empty,
    notes: std.ArrayListUnmanaged(u8) = .empty,
    msg_counts: std.ArrayListUnmanaged(usize) = .empty,
    retry_pushed_with_turns: u16 = 0,

    fn start(self: *@This(), req: p.Request) !*p.Stream {
        try self.msg_counts.append(self.arena.allocator(), req.msgs.len);
        self.starts += 1;
        self.idx = 0;
        if (self.starts == 1 and self.fail_first == .start) return error.ConnectionRefused;
        self.active_stream = true;
        return &self.stream;
    }
    fn next(self: *@This()) !?p.Event {
        const script = self.scripts[@min(self.starts, self.scripts.len) - 1];
        if (self.idx == script.len) {
            if (self.starts == 1 and self.fail_first == .stream) return error.ReadFailed;
            return null;
        }
        defer self.idx += 1;
        return script[self.idx];
    }
    fn streamDeinit(self: *@This()) void {
        self.active_stream = false;
    }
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
    fn compactContext(self: *@This(), _: []const u8) !loop.ContextInfo {
        const tokens = self.ctx_tokens_once;
        self.ctx_tokens_once = 0;
        return .{ .estimate = .{ .tokens = tokens, .usage_tokens = 0, .trailing_tokens = 0, .last_usage_index = null }, .has_compaction = false, .anchor_from_before_compaction = false };
    }
    fn compactRun(self: *@This(), _: []const u8, _: i64) !loop.CompactOutcome {
        self.compact_runs += 1;
        self.stale_stream = self.stale_stream or self.active_stream;
        return switch (self.compact_outcome) {
            .compacted => .compacted,
            .nothing => .nothing,
            .failed => .{ .failed = try std.testing.allocator.dupe(u8, "Summarization failed: boom") },
            .canceled => error.SummaryCanceled,
            .io_error => error.AccessDenied,
        };
    }
    fn canceled(_: *@This()) bool {
        return false;
    }
    fn sleep(self: *@This(), ms: u64) loop.Sleeper.End {
        self.delays.append(self.arena.allocator(), ms) catch return .canceled;
        return if (self.cancel_first_sleep) .canceled else .elapsed;
    }
    fn note(self: *@This(), w: std.mem.Allocator, comptime fmt: []const u8, args: anytype) !void {
        const line = try std.fmt.allocPrint(w, fmt, args);
        try self.notes.appendSlice(w, line);
    }
    fn push(self: *@This(), ev: loop.ModeEv) !void {
        const w = self.arena.allocator();
        switch (ev) {
            .agent_settled => |settled| self.settled_aborted = settled.aborted,
            .retry => |r| switch (r) {
                .start => |s| {
                    if (self.cancel_on_start) |gate| try std.testing.expect(gate.request());
                    if (self.fail_start) return error.RetryOutputFailed;
                    try self.note(w, "start {d}/{d} {d} {s}\n", .{ s.attempt, s.max_attempts, s.delay_ms, s.error_message });
                },
                .end => |e| if (e.success)
                    try self.note(w, "end ok {d}\n", .{e.attempt})
                else
                    try self.note(w, "end fail {d} {s}\n", .{ e.attempt, e.final_error orelse "-" }),
            },
            .compaction => |c| switch (c) {
                .drop => try self.note(w, "drop\n", .{}),
                .start => |r| try self.note(w, "compaction_start {s}\n", .{@tagName(r)}),
                .end => |e| try self.note(w, "compaction_end {s} compacted={} will_retry={} err={s}{s}\n", .{ @tagName(e.reason), e.compacted, e.will_retry, e.error_message orelse "-", if (e.aborted) " aborted" else "" }),
            },
            else => {},
        }
    }
    fn opts(self: *@This(), a: std.mem.Allocator, retry: loop.PiRetry, keep_failed: bool) loop.Opts {
        return .{
            .alloc = a,
            .sid = "retry",
            .prompt = "go",
            .model = "m",
            .pi_turns = true,
            .pi_keep_failed = keep_failed,
            .pi_retry = retry,
            .sleeper = &self.sleeper,
            .provider = &self.provider,
            .store = &self.session_store,
            .mode = &self.mode_sink,
            .reg = tools.Registry.init(&.{}),
            .cancel = &self.cancel_src,
            .pi_compaction = self.compaction,
            .max_turns = 1,
        };
    }
};

const Case = struct {
    scripts: []const []const p.Event,
    retry: loop.PiRetry,
    cancel_sleep: bool,
    expect_notes: []const u8,
    expect_delays: []const u64,
    expect_fetch: usize,
    expect_error_entries: usize,
    compaction: ?pc.Settings = null,
    fail_first: FailFirst = .none,
};

fn num(v: std.json.Value) u64 {
    return switch (v) {
        .integer => |i| @intCast(i),
        .float => |f| @intFromFloat(f),
        else => unreachable,
    };
}

fn prepare(arena: std.mem.Allocator, id: []const u8) !Case {
    const root = (try std.json.parseFromSlice(std.json.Value, arena, reference, .{})).value;
    for (root.object.get("cases").?.array.items) |c| {
        if (!std.mem.eql(u8, c.object.get("id").?.string, id)) continue;
        const input = c.object.get("input").?.object;
        const out = c.object.get("output").?.object;
        const rs = input.get("effectiveRetrySettings").?.object;
        var scripts: std.ArrayListUnmanaged([]const p.Event) = .empty;
        var notes: std.Io.Writer.Allocating = .init(arena);
        var delays: std.ArrayListUnmanaged(u64) = .empty;
        var error_entries: usize = 0;
        var summary_requests: usize = 0;
        for (out.get("events").?.array.items) |e| {
            const ty = e.object.get("type").?.string;
            if (std.mem.eql(u8, ty, "message_end") and std.mem.eql(u8, e.object.get("message").?.object.get("role").?.string, "assistant")) {
                const m = e.object.get("message").?.object;
                const stop = m.get("stopReason").?.string;
                var evs: std.ArrayListUnmanaged(p.Event) = .empty;
                if (std.mem.eql(u8, stop, "error")) {
                    try evs.append(arena, .{ .err = m.get("errorMessage").?.string });
                    try evs.append(arena, .{ .stop = .{ .reason = .err } });
                    error_entries += 1;
                } else {
                    try evs.append(arena, .{ .text = m.get("content").?.array.items[0].object.get("text").?.string });
                    try evs.append(arena, .{ .stop = .{ .reason = .done } });
                }
                try scripts.append(arena, try evs.toOwnedSlice(arena));
            } else if (std.mem.eql(u8, ty, "compaction_start")) {
                try notes.writer.print("compaction_start {s}\n", .{e.object.get("reason").?.string});
            } else if (std.mem.eql(u8, ty, "compaction_end")) {
                const has_result = e.object.get("result").? != .null;
                if (has_result) summary_requests += 1;
                try notes.writer.print("compaction_end {s} compacted={} will_retry={} err={s}\n", .{ e.object.get("reason").?.string, has_result, e.object.get("willRetry").?.bool, if (e.object.get("errorMessage")) |m| m.string else "-" });
            } else if (std.mem.eql(u8, ty, "auto_retry_start")) {
                try notes.writer.print("start {d}/{d} {d} {s}\n", .{ num(e.object.get("attempt").?), num(e.object.get("maxAttempts").?), num(e.object.get("delayMs").?), e.object.get("errorMessage").?.string });
            } else if (std.mem.eql(u8, ty, "auto_retry_end")) {
                if (e.object.get("success").?.bool)
                    try notes.writer.print("end ok {d}\n", .{num(e.object.get("attempt").?)})
                else
                    try notes.writer.print("end fail {d} {s}\n", .{ num(e.object.get("attempt").?), if (e.object.get("finalError")) |f| f.string else "-" });
            }
        }
        // The recorded run failed its first request at the transport (S-CLASS-07 and 08): the
        // stub error text is what pz must derive from the Zig error.
        var fail_first: FailFirst = .none;
        if (scripts.items.len > 0 and scripts.items[0].len == 2 and scripts.items[0][0] == .err) {
            const text = scripts.items[0][0].err;
            if (std.mem.eql(u8, text, "terminated")) fail_first = .stream;
            if (std.mem.eql(u8, text, "Connection error.")) fail_first = .start;
            if (fail_first != .none) scripts.items[0] = &.{};
        }
        for (out.get("delays").?.array.items) |d| try delays.append(arena, num(d.object.get("ms").?));
        return .{
            .scripts = try scripts.toOwnedSlice(arena),
            .retry = .{
                .enabled = rs.get("enabled").?.bool,
                .max_retries = @intCast(num(rs.get("maxRetries").?)),
                .base_delay_ms = @floatFromInt(num(rs.get("baseDelayMs").?)),
            },
            .cancel_sleep = !(input.get("cancelSleep").? == .null),
            .expect_notes = notes.written(),
            .expect_delays = try delays.toOwnedSlice(arena),
            .expect_fetch = @as(usize, @intCast(num(out.get("fetchCalls").?))) - summary_requests,
            .expect_error_entries = error_entries,
            .fail_first = fail_first,
            .compaction = blk: {
                const cs = (input.get("settings").?.object.get("compaction")) orelse break :blk null;
                if (!cs.object.get("enabled").?.bool) break :blk null;
                break :blk .{ .enabled = true, .reserve_tokens = num(cs.object.get("reserveTokens").?), .keep_recent_tokens = num(cs.object.get("keepRecentTokens").?) };
            },
        };
    }
    return error.CaseMissing;
}

/// Runs the case over `a`.
///
/// A block that grows in place changes how many times the body asks for one,
/// and `std.testing.checkAllAllocationFailures` walks those requests by index:
/// it reports `error.NondeterministicMemoryUsage` when the number moves between
/// runs. Whether an in-place growth succeeds depends on the heap layout, so the
/// body gets an allocator that declines every growth, and the fixture's arena
/// asks for a fresh node instead of extending the current one.
fn scenario(a: std.mem.Allocator, c: *const Case) !void {
    var fixed = no_grow.NoGrow.init(a);
    var rig: Rig = .{ .arena = std.heap.ArenaAllocator.init(fixed.allocator()), .scripts = c.scripts, .cancel_first_sleep = c.cancel_sleep, .fail_first = c.fail_first };
    defer rig.arena.deinit();
    if (c.compaction) |settings| rig.compaction = .{ .settings = settings, .context_window = 32000, .max_tokens = 4096, .runner = &rig.compact_runner };
    var ctx = try loop.LoopCtx.init(rig.opts(fixed.allocator(), c.retry, false));
    defer ctx.deinit();
    const out = try ctx.spin();
    try std.testing.expectEqual(c.expect_fetch, rig.starts);
    try std.testing.expectEqual(c.cancel_sleep, rig.settled_aborted orelse return error.MissingSettlement);
    try std.testing.expectEqualSlices(u64, c.expect_delays, rig.delays.items);
    if (c.compaction != null) {
        // Pi drops the overflowed response from agent state before compacting (the
        // fixture records no event for it).
        try std.testing.expectEqualStrings("drop\n", rig.notes.items[0.."drop\n".len]);
        try std.testing.expectEqualStrings(c.expect_notes, rig.notes.items["drop\n".len..]);
    } else try std.testing.expectEqualStrings(c.expect_notes, rig.notes.items);
    // D11: a retry is not a model turn.
    try std.testing.expectEqual(@as(u16, 1), out.turns);
    // D1: every failed attempt is persisted (the retry events are not).
    var errors: usize = 0;
    for (rig.events.items) |ev| switch (ev.data) {
        .stop => |s| if (s.reason == .err) {
            errors += 1;
        },
        else => {},
    };
    try std.testing.expectEqual(c.expect_error_entries, errors);
}

fn runId(id: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const c = try prepare(arena.allocator(), id);
    try scenario(std.testing.allocator, &c);
}

const supported = [_][]const u8{
    "S-BASIC-01", "S-BASIC-02", "S-BASIC-03", "S-BASIC-04", "S-BASIC-05", "S-BASIC-06", "S-BASIC-07", "S-BASIC-08", "S-BASIC-09",
    "S-CLASS-01", "S-CLASS-02", "S-CLASS-03", "S-CLASS-04", "S-CLASS-05", "S-CLASS-06", "S-CLASS-07", "S-CLASS-08",
    "S-STATE-03", "S-STATE-04", "S-STATE-06", "S-PERSIST-01", "S-PERSIST-02",
    // Overflow with compaction disabled, and compaction then a continued turn (a scripted summary).
    "S-CLASS-09", "S-CLASS-10", "S-CLASS-11",
};

test "C06 retry matches the recorded Pi AgentSession cases (delays, notices, requests, persisted failures)" {
    for (supported) |id| runId(id) catch |err| {
        std.debug.print("case {s} failed\n", .{id});
        return err;
    };
}

test "C06 retry timeline of the default budget (S-BASIC-03 snapshot)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const c = try prepare(arena.allocator(), "S-BASIC-03");
    var rig: Rig = .{ .arena = std.heap.ArenaAllocator.init(std.testing.allocator), .scripts = c.scripts };
    defer rig.arena.deinit();
    var ctx = try loop.LoopCtx.init(rig.opts(std.testing.allocator, .{}, false));
    defer ctx.deinit();
    _ = try ctx.spin();
    const summary = try std.fmt.allocPrint(std.testing.allocator, "starts={d} delays={any}\n{s}", .{ rig.starts, rig.delays.items, rig.notes.items });
    defer std.testing.allocator.free(summary);
    try (oh{}).snap(@src(),
        \\[]u8
        \\  "starts=4 delays={ 2000, 4000, 8000 }
        \\start 1/3 2000 503: {"message":"busy"}
        \\start 2/3 4000 503: {"message":"busy"}
        \\start 3/3 8000 503: {"message":"busy"}
        \\end fail 3 503: {"message":"busy"}
        \\"
    ).expectEqual(summary);
}

test "C06 retry allocation sweep asks for the same blocks whether a block may grow in place" {
    // The sweep above needs the body to have a fixed number of allocation
    // points: a block that grows in place on one heap layout and is copied to
    // a new block on another changes that number, and the sweep then reaches
    // its nominated failure point on one run and not on the next, which it
    // reports as error.NondeterministicMemoryUsage. The number of blocks the
    // body asks for must not depend on whether a growth is granted.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "S-BASIC-02", "S-BASIC-03" }) |id| {
        const c = try prepare(arena.allocator(), id);
        try alloc_layout.expectSameBlockCount(std.testing.allocator, scenario, .{&c});
    }
}

test "C06 retry allocation failures leave nothing behind" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const c = try prepare(arena.allocator(), "S-BASIC-02");
    try std.testing.checkAllAllocationFailures(std.testing.allocator, scenario, .{&c});
    const c2 = try prepare(arena.allocator(), "S-BASIC-03");
    try std.testing.checkAllAllocationFailures(std.testing.allocator, scenario, .{&c2});
}

test "C06 a retried request carries the same context as the failed one" {
    // Pi removes the errored message from agent state (agent-session.js:2305-2309): a
    // partial answer that failed must not reach the retry request, even for the chat
    // writer that keeps failed content for its estimate.
    const scripts = [_][]const p.Event{
        &.{ .{ .text = "partial" }, .{ .err = "503 busy" }, .{ .stop = .{ .reason = .err } } },
        &.{ .{ .text = "partial" }, .{ .err = "503 busy" }, .{ .stop = .{ .reason = .err } } },
        &.{ .{ .text = "ok" }, .{ .stop = .{ .reason = .done } } },
    };
    var rig: Rig = .{ .arena = std.heap.ArenaAllocator.init(std.testing.allocator), .scripts = &scripts };
    defer rig.arena.deinit();
    var ctx = try loop.LoopCtx.init(rig.opts(std.testing.allocator, .{}, true));
    defer ctx.deinit();
    _ = try ctx.spin();
    try std.testing.expectEqual(@as(usize, 3), rig.starts);
    try std.testing.expectEqualSlices(usize, &.{ rig.msg_counts.items[0], rig.msg_counts.items[0], rig.msg_counts.items[0] }, rig.msg_counts.items);
}

test "PZZ abort_retry accepts the first observable retry event and clears every exit" {
    const a = std.testing.allocator;
    const scripts = [_][]const p.Event{
        &.{ .{ .err = "503 busy" }, .{ .stop = .{ .reason = .err } } },
        &.{ .{ .text = "ok" }, .{ .stop = .{ .reason = .done } } },
    };
    const Path = enum { canceled, elapsed, output_error, missing_sleeper };
    var gate: loop.RetryWait = .{};
    for ([_]Path{ .canceled, .output_error, .missing_sleeper, .elapsed }) |path| {
        try std.testing.expect(!gate.request());
        var rig: Rig = .{
            .arena = std.heap.ArenaAllocator.init(a),
            .scripts = &scripts,
            .cancel_on_start = if (path != .elapsed) &gate else null,
            .fail_start = path == .output_error,
        };
        defer rig.arena.deinit();
        var opts = rig.opts(a, .{ .retry_wait = &gate }, true);
        if (path == .missing_sleeper) opts.sleeper = null;
        var ctx = try loop.LoopCtx.init(opts);
        defer ctx.deinit();
        switch (path) {
            .output_error => try std.testing.expectError(error.RetryOutputFailed, ctx.spin()),
            .missing_sleeper => try std.testing.expectError(error.MissingSleeper, ctx.spin()),
            .canceled, .elapsed => {
                _ = try ctx.spin();
                try std.testing.expectEqual(path == .canceled, rig.settled_aborted.?);
                try std.testing.expectEqual(@as(usize, if (path == .canceled) 1 else 2), rig.starts);
                const tail = if (path == .canceled) "end fail 1 Retry cancelled\n" else "end ok 1\n";
                try std.testing.expect(std.mem.endsWith(u8, rig.notes.items, tail));
            },
        }
        try std.testing.expect(!gate.waiting() and !gate.request());
    }
}

test "RETRY a request the server cannot serve is sent twice more, not for the whole budget" {
    const refusal = "503: {\"message\":\"No providers with tools\",\"type\":\"invalid_request_error\"}";
    const one: []const p.Event = &.{ .{ .err = refusal }, .{ .stop = .{ .reason = .err } } };
    const scripts = [_][]const p.Event{ one, one, one, one, one };
    var rig: Rig = .{ .arena = std.heap.ArenaAllocator.init(std.testing.allocator), .scripts = &scripts };
    defer rig.arena.deinit();
    var o = rig.opts(std.testing.allocator, .{}, false);
    o.pi_retry.max_retries = 8;
    var ctx = try loop.LoopCtx.init(o);
    defer ctx.deinit();
    _ = try ctx.spin();
    try std.testing.expectEqual(@as(usize, 3), rig.starts);
    try std.testing.expect(std.mem.startsWith(u8, rig.notes.items, "start 1/2 2000 503: "));
    try std.testing.expect(std.mem.indexOf(u8, rig.notes.items, "end fail 2 503: ") != null);
}

test "C06 non-retryable and overflow errors never sleep" {
    // Texts decided by Pi's classifier (pi_errors vectors): 400 and an overflow text.
    const texts = [_][]const u8{ "400: {\"message\":\"bad\"}", "Provider finish_reason: content_filter", "429 insufficient_quota" };
    for (texts) |text| {
        const scripts = [_][]const p.Event{&.{ .{ .err = text }, .{ .stop = .{ .reason = .err } } }};
        var rig: Rig = .{ .arena = std.heap.ArenaAllocator.init(std.testing.allocator), .scripts = &scripts };
        defer rig.arena.deinit();
        var ctx = try loop.LoopCtx.init(rig.opts(std.testing.allocator, .{}, false));
        defer ctx.deinit();
        _ = try ctx.spin();
        try std.testing.expectEqual(@as(usize, 1), rig.starts);
        try std.testing.expectEqual(@as(usize, 0), rig.delays.items.len);
    }
}

test "C06 a retry without a sleeper is a named error" {
    const scripts = [_][]const p.Event{&.{ .{ .err = "503 busy" }, .{ .stop = .{ .reason = .err } } }};
    var rig: Rig = .{ .arena = std.heap.ArenaAllocator.init(std.testing.allocator), .scripts = &scripts };
    defer rig.arena.deinit();
    var o = rig.opts(std.testing.allocator, .{}, false);
    o.sleeper = null;
    var ctx = try loop.LoopCtx.init(o);
    defer ctx.deinit();
    try std.testing.expectError(error.MissingSleeper, ctx.spin());
}

test "C06 native runs never retry" {
    const scripts = [_][]const p.Event{&.{ .{ .err = "503 busy" }, .{ .stop = .{ .reason = .err } } }};
    var rig: Rig = .{ .arena = std.heap.ArenaAllocator.init(std.testing.allocator), .scripts = &scripts };
    defer rig.arena.deinit();
    var o = rig.opts(std.testing.allocator, .{}, false);
    o.pi_turns = false;
    var ctx = try loop.LoopCtx.init(o);
    defer ctx.deinit();
    _ = try ctx.spin();
    try std.testing.expectEqual(@as(usize, 1), rig.starts);
    try std.testing.expectEqual(@as(usize, 0), rig.notes.items.len);
}

test "C06 retry delay conversion follows Node timers" {
    try std.testing.expectEqual(@as(u64, 2000), loop.nodeTimerMs(2000));
    try std.testing.expectEqual(@as(u64, 1), loop.nodeTimerMs(2147483648.0));
    try std.testing.expectEqual(@as(u64, 1), loop.nodeTimerMs(std.math.inf(f64)));
    try std.testing.expectEqual(@as(u64, 1), loop.nodeTimerMs(0));
    try std.testing.expectEqual(@as(u64, 2147483647), loop.nodeTimerMs(2147483647.0));
}

test "C06 the production sleeper waits out a short delay and stops at once on cancel" {
    const Flag = struct {
        cancel_src: loop.CancelSrc = .{ .vt = &loop.CancelSrc.Bind(@This(), is).vt },
        on: bool = false,
        fn is(self: *@This()) bool {
            return self.on;
        }
    };
    var flag: Flag = .{};
    var poll: loop.PollSleeper = .{ .cancel = &flag.cancel_src };
    try std.testing.expectEqual(loop.Sleeper.End.elapsed, poll.sleeper.sleep(3));
    flag.on = true;
    try std.testing.expectEqual(loop.Sleeper.End.canceled, poll.sleeper.sleep(60_000));
}

fn overflowRig(rig: *Rig, outcome: @TypeOf(rig.compact_outcome)) void {
    rig.compaction = .{ .context_window = 32000, .max_tokens = 4096, .runner = &rig.compact_runner };
    rig.compact_outcome = outcome;
}

const overflow_script = [_]p.Event{ .{ .err = "400: {\"message\":\"maximum context length exceeded\"}" }, .{ .stop = .{ .reason = .err } } };

test "C06 overflow with nothing to compact drops the response and ends silently (gate case overflow)" {
    // Pi: the overflowed message leaves agent state, prepareCompaction finds nothing, nothing is
    // emitted or retried; print mode then sees the user message last (exit 0, empty stdout).
    const scripts = [_][]const p.Event{&overflow_script};
    var rig: Rig = .{ .arena = std.heap.ArenaAllocator.init(std.testing.allocator), .scripts = &scripts };
    defer rig.arena.deinit();
    overflowRig(&rig, .nothing);
    var ctx = try loop.LoopCtx.init(rig.opts(std.testing.allocator, .{}, false));
    defer ctx.deinit();
    _ = try ctx.spin();
    try std.testing.expectEqual(@as(usize, 1), rig.starts);
    try std.testing.expectEqual(@as(usize, 1), rig.compact_runs);
    try std.testing.expectEqualStrings("drop\n", rig.notes.items);
}

test "C06 a second overflow after one compact-and-retry reports Pi's recovery failure text" {
    const scripts = [_][]const p.Event{ &overflow_script, &overflow_script };
    var rig: Rig = .{ .arena = std.heap.ArenaAllocator.init(std.testing.allocator), .scripts = &scripts };
    defer rig.arena.deinit();
    overflowRig(&rig, .compacted);
    var ctx = try loop.LoopCtx.init(rig.opts(std.testing.allocator, .{}, false));
    defer ctx.deinit();
    _ = try ctx.spin();
    try std.testing.expectEqual(@as(usize, 2), rig.starts);
    try std.testing.expectEqual(@as(usize, 1), rig.compact_runs);
    const expected = "drop\ncompaction_start overflow\ncompaction_end overflow compacted=true will_retry=true err=-\ncompaction_end overflow compacted=false will_retry=false err=" ++ pc.overflow_recovery_failed_text ++ "\n";
    try std.testing.expectEqualStrings(expected, rig.notes.items);
}

test "C06 a failed overflow compaction is reported with Pi's prefix and not retried" {
    const scripts = [_][]const p.Event{&overflow_script};
    var rig: Rig = .{ .arena = std.heap.ArenaAllocator.init(std.testing.allocator), .scripts = &scripts };
    defer rig.arena.deinit();
    overflowRig(&rig, .failed);
    var ctx = try loop.LoopCtx.init(rig.opts(std.testing.allocator, .{}, false));
    defer ctx.deinit();
    _ = try ctx.spin();
    try std.testing.expectEqual(@as(usize, 1), rig.starts);
    try std.testing.expectEqualStrings("drop\ncompaction_start overflow\ncompaction_end overflow compacted=false will_retry=false err=Context overflow recovery failed: Summarization failed: boom\n", rig.notes.items);
}

test "C06 a recoverable length response compacts and retries once; native never compacts" {
    const length = [_]p.Event{ .{ .text = "cut" }, .{ .stop = .{ .reason = .max_out } } };
    const scripts = [_][]const p.Event{ &length, &.{ .{ .text = "ok" }, .{ .stop = .{ .reason = .done } } } };
    var rig: Rig = .{ .arena = std.heap.ArenaAllocator.init(std.testing.allocator), .scripts = &scripts };
    defer rig.arena.deinit();
    overflowRig(&rig, .compacted);
    var ctx = try loop.LoopCtx.init(rig.opts(std.testing.allocator, .{}, false));
    defer ctx.deinit();
    _ = try ctx.spin();
    try std.testing.expectEqual(@as(usize, 2), rig.starts);
    var native: Rig = .{ .arena = std.heap.ArenaAllocator.init(std.testing.allocator), .scripts = &scripts };
    defer native.arena.deinit();
    overflowRig(&native, .compacted);
    var o = native.opts(std.testing.allocator, .{}, false);
    o.pi_turns = false;
    var nctx = try loop.LoopCtx.init(o);
    defer nctx.deinit();
    _ = try nctx.spin();
    try std.testing.expectEqual(@as(usize, 1), native.starts);
    try std.testing.expectEqual(@as(usize, 0), native.compact_runs);
}

test "C06 an aborted last response of the session is checked for compaction before a new prompt" {
    // Pi: `_checkCompaction(lastAssistant, false)` before the prompt (agent-session.js:891-896).
    // The run-end check skips aborted messages; this one does not.
    // The answer carries usage, so the run-end check reads that (10 tokens), never the estimate.
    const scripts = [_][]const p.Event{&.{ .{ .text = "ok" }, .{ .stop = .{ .reason = .done } }, .{ .usage = .{ .in_tok = 10, .out_tok = 1 } } }};
    var rig: Rig = .{ .arena = std.heap.ArenaAllocator.init(std.testing.allocator), .scripts = &scripts };
    defer rig.arena.deinit();
    overflowRig(&rig, .compacted);
    const a = rig.arena.allocator();
    // 124000 characters of history are about 31000 tokens: over the window minus the reserve.
    const big = try a.alloc(u8, 124000);
    @memset(big, 'x');
    try rig.events.append(a, .{ .data = .{ .prompt = .{ .text = big } } });
    try rig.events.append(a, .{ .data = .{ .text = .{ .text = "partial" } } });
    try rig.events.append(a, .{ .data = .{ .stop = .{ .reason = .canceled } } });
    var ctx = try loop.LoopCtx.init(rig.opts(std.testing.allocator, .{}, false));
    defer ctx.deinit();
    _ = try ctx.spin();
    try std.testing.expectEqual(@as(usize, 1), rig.compact_runs);
    try std.testing.expect(std.mem.startsWith(u8, rig.notes.items, "compaction_start threshold"));
    try std.testing.expectEqual(@as(usize, 1), rig.starts);
}

test "C06 the run-end check skips an aborted response and a small usage-backed context" {
    const scripts = [_][]const p.Event{&.{ .{ .text = "partial" }, .{ .stop = .{ .reason = .canceled } } }};
    var rig: Rig = .{ .arena = std.heap.ArenaAllocator.init(std.testing.allocator), .scripts = &scripts };
    defer rig.arena.deinit();
    overflowRig(&rig, .compacted);
    const a = rig.arena.allocator();
    const big = try a.alloc(u8, 124000);
    @memset(big, 'x');
    // A large history that ended normally: nothing aborted precedes this prompt.
    try rig.events.append(a, .{ .data = .{ .prompt = .{ .text = big } } });
    try rig.events.append(a, .{ .data = .{ .text = .{ .text = "fine" } } });
    try rig.events.append(a, .{ .data = .{ .stop = .{ .reason = .done } } });
    try rig.events.append(a, .{ .data = .{ .usage = .{ .in_tok = 10, .out_tok = 1 } } });
    var ctx = try loop.LoopCtx.init(rig.opts(std.testing.allocator, .{}, false));
    defer ctx.deinit();
    _ = try ctx.spin();
    try std.testing.expectEqual(@as(usize, 0), rig.compact_runs);
}

test "PZZ compaction retires a failed chat stream before opening a summary" {
    const scripts = [_][]const p.Event{&.{.{ .text = "partial" }}};
    var rig: Rig = .{
        .arena = std.heap.ArenaAllocator.init(std.testing.allocator),
        .scripts = &scripts,
        .fail_first = .stream,
    };
    defer rig.arena.deinit();
    overflowRig(&rig, .nothing);
    var opts = rig.opts(std.testing.allocator, .{ .enabled = false }, false);
    const prompt = try rig.arena.allocator().alloc(u8, 124_000);
    @memset(prompt, 'x');
    opts.prompt = prompt;
    var ctx = try loop.LoopCtx.init(opts);
    defer ctx.deinit();
    _ = try ctx.spin();
    try std.testing.expectEqual(@as(usize, 1), rig.compact_runs);
    try std.testing.expect(!rig.stale_stream);
}

test "C06 a canceled summary ends the compaction as aborted and the run normally" {
    // Pi: _runAutoCompaction catches the abort and emits compaction_end {aborted: true} (:1792-1809).
    const scripts = [_][]const p.Event{&overflow_script};
    var rig: Rig = .{ .arena = std.heap.ArenaAllocator.init(std.testing.allocator), .scripts = &scripts };
    defer rig.arena.deinit();
    overflowRig(&rig, .canceled);
    var ctx = try loop.LoopCtx.init(rig.opts(std.testing.allocator, .{}, false));
    defer ctx.deinit();
    _ = try ctx.spin();
    try std.testing.expectEqual(@as(usize, 1), rig.starts);
    try std.testing.expectEqualStrings("drop\ncompaction_start overflow\ncompaction_end overflow compacted=false will_retry=false err=- aborted\n", rig.notes.items);
}

test "C06 a runner I/O failure becomes Pi's compaction failure text, not a crash" {
    const scripts = [_][]const p.Event{&overflow_script};
    var rig: Rig = .{ .arena = std.heap.ArenaAllocator.init(std.testing.allocator), .scripts = &scripts };
    defer rig.arena.deinit();
    overflowRig(&rig, .io_error);
    var ctx = try loop.LoopCtx.init(rig.opts(std.testing.allocator, .{}, false));
    defer ctx.deinit();
    _ = try ctx.spin();
    try std.testing.expectEqualStrings("drop\ncompaction_start overflow\ncompaction_end overflow compacted=false will_retry=false err=Context overflow recovery failed: AccessDenied\n", rig.notes.items);
}

fn preloadHistory(rig: *Rig, comptime shape: enum { retried_then_ok, other_model }) !void {
    const a = rig.arena.allocator();
    const state: session.Event.State = .{ .provider = if (shape == .other_model) "elsewhere" else "p", .model = "m", .thinking = "off" };
    try rig.events.append(a, .{ .state = state, .data = .{ .prompt = .{ .text = "hi" } } });
    switch (shape) {
        .retried_then_ok => {
            // A failed attempt, then a good answer: the last assistant message is the good one.
            try rig.events.append(a, .{ .data = .{ .err = .{ .text = "400: {\"message\":\"maximum context length exceeded\"}" } } });
            try rig.events.append(a, .{ .data = .{ .stop = .{ .reason = .err } } });
            try rig.events.append(a, .{ .data = .{ .text = .{ .text = "recovered" } } });
            try rig.events.append(a, .{ .data = .{ .stop = .{ .reason = .done } } });
            try rig.events.append(a, .{ .data = .{ .usage = .{ .in_tok = 10, .out_tok = 1 } } });
        },
        .other_model => {
            try rig.events.append(a, .{ .data = .{ .err = .{ .text = "400: {\"message\":\"maximum context length exceeded\"}" } } });
            try rig.events.append(a, .{ .data = .{ .stop = .{ .reason = .err } } });
        },
    }
}

test "C06 a session whose last response succeeded after a failed attempt is not treated as errored" {
    const scripts = [_][]const p.Event{&.{ .{ .text = "ok" }, .{ .stop = .{ .reason = .done } }, .{ .usage = .{ .in_tok = 10, .out_tok = 1 } } }};
    var rig: Rig = .{ .arena = std.heap.ArenaAllocator.init(std.testing.allocator), .scripts = &scripts };
    defer rig.arena.deinit();
    overflowRig(&rig, .compacted);
    try preloadHistory(&rig, .retried_then_ok);
    var o = rig.opts(std.testing.allocator, .{}, false);
    o.provider_label = "p";
    var ctx = try loop.LoopCtx.init(o);
    defer ctx.deinit();
    _ = try ctx.spin();
    try std.testing.expectEqual(@as(usize, 0), rig.compact_runs);
    try std.testing.expectEqual(@as(usize, 1), rig.starts);
}

test "C06 an overflow from another model is not recovered by compaction before the prompt" {
    // Pi: sameModel guards the overflow branch (agent-session.js:1642-1646).
    const scripts = [_][]const p.Event{&.{ .{ .text = "ok" }, .{ .stop = .{ .reason = .done } }, .{ .usage = .{ .in_tok = 10, .out_tok = 1 } } }};
    var rig: Rig = .{ .arena = std.heap.ArenaAllocator.init(std.testing.allocator), .scripts = &scripts };
    defer rig.arena.deinit();
    overflowRig(&rig, .compacted);
    try preloadHistory(&rig, .other_model);
    var o = rig.opts(std.testing.allocator, .{}, false);
    o.provider_label = "p";
    var ctx = try loop.LoopCtx.init(o);
    defer ctx.deinit();
    _ = try ctx.spin();
    try std.testing.expectEqual(@as(usize, 0), rig.compact_runs);
}
