//! CORE-06 round 2: the summarization requests of a Pi compaction follow Pi's retry policy
//! (`retryAssistantCall`, pi-ai utils/retry.js:114-157), transport texts and cancel handling, and the
//! entry is stamped after the summaries exist (agent-session.js `appendCompaction` after `compact()`).
const std = @import("std");
const providers = @import("../providers.zig");
const writer_mod = @import("writer.zig");
const compact = @import("compact.zig");
const pi = @import("pi_format.zig");

const Step = union(enum) {
    ok,
    err_text: []const u8,
    start_fail: anyerror,
};

const Fake = struct {
    provider: providers.Provider = .{ .vt = &providers.Provider.Bind(@This(), start).vt },
    stream: providers.Stream = .{ .vt = &providers.Stream.Bind(@This(), next, streamDeinit).vt },
    steps: []const Step,
    starts: usize = 0,
    idx: usize = 0,
    sleeps: [4]u64 = undefined,
    sleep_n: usize = 0,
    canceled: bool = false,
    cancel_on_close: bool = false,
    clock_ms: i64 = 0,

    fn start(self: *Fake, _: providers.Request) !*providers.Stream {
        const step = self.steps[@min(self.starts, self.steps.len - 1)];
        self.starts += 1;
        self.idx = 0;
        if (step == .start_fail) return step.start_fail;
        return &self.stream;
    }
    fn next(self: *Fake) !?providers.Event {
        const step = self.steps[@min(self.starts, self.steps.len) - 1];
        defer self.idx += 1;
        switch (step) {
            .ok => return switch (self.idx) {
                0 => .{ .text = "SUMMARY" },
                1 => .{ .stop = .{ .reason = .done } },
                else => null,
            },
            .err_text => |t| return switch (self.idx) {
                0 => .{ .err = t },
                1 => .{ .stop = .{ .reason = .err } },
                else => null,
            },
            .start_fail => return null,
        }
    }
    fn streamDeinit(self: *Fake) void {
        if (self.cancel_on_close) self.canceled = true;
    }

    fn sleepFn(ctx: ?*anyopaque, ms: u64) bool {
        const self: *Fake = @ptrCast(@alignCast(ctx.?));
        self.sleeps[self.sleep_n] = ms;
        self.sleep_n += 1;
        return false;
    }
    fn canceledFn(ctx: ?*anyopaque) bool {
        const self: *Fake = @ptrCast(@alignCast(ctx.?));
        return self.canceled;
    }
    fn nowFn(ctx: ?*anyopaque) i64 {
        const self: *Fake = @ptrCast(@alignCast(ctx.?));
        return self.clock_ms;
    }
    fn cancelAtStamp(ctx: ?*anyopaque) i64 {
        const self: *Fake = @ptrCast(@alignCast(ctx.?));
        self.canceled = true;
        return 5_000_000;
    }
    fn control(self: *Fake, enabled: bool) compact.SummaryControl {
        return .{ .enabled = enabled, .context = self, .sleep = sleepFn, .is_canceled = canceledFn };
    }
};

/// A session long enough that the cut leaves something to summarize.
fn writeSession(alloc: std.mem.Allocator, dir: std.Io.Dir) !void {
    var w = try writer_mod.Writer.init(alloc, dir, .{});
    defer w.deinit();
    var text: [400]u8 = undefined;
    @memset(&text, 'x');
    var i: i64 = 0;
    while (i < 6) : (i += 1) {
        try w.append("s1", .{ .at_ms = i * 10 + 1, .data = .{ .prompt = .{ .text = &text } } });
        try w.append("s1", .{ .at_ms = i * 10 + 2, .data = .{ .text = .{ .text = &text } } });
        try w.append("s1", .{ .at_ms = i * 10 + 3, .data = .{ .stop = .{ .reason = .done } } });
        try w.append("s1", .{ .at_ms = i * 10 + 4, .data = .{ .usage = .{ .in_tok = 100, .out_tok = 100, .tot_tok = 200 } } });
    }
}

fn options(fake: *Fake, enabled: bool) compact.PiCompactOptions {
    return .{
        .provider = &fake.provider,
        .model = "m",
        .settings = .{ .keep_recent_tokens = 50 },
        .control = fake.control(enabled),
    };
}

test "C06 a retryable summarization failure is requested again after Pi's backoff" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeSession(alloc, tmp.dir);
    const steps = [_]Step{ .{ .err_text = "503: {\"message\":\"busy\"}" }, .ok };
    var fake: Fake = .{ .steps = &steps };
    const run = try compact.compactPi(alloc, tmp.dir, "s1", 1, options(&fake, true));
    defer run.deinit(alloc);
    try std.testing.expect(run == .compacted);
    try std.testing.expectEqual(@as(usize, 1), fake.sleep_n);
    try std.testing.expectEqual(@as(u64, 2000), fake.sleeps[0]);
    try std.testing.expect(fake.starts >= 2);
}

test "C06 a non-retryable or exhausted summarization failure is the final text" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeSession(alloc, tmp.dir);
    // 400 is not retryable (retry.js): one request, no sleep.
    const bad = [_]Step{.{ .err_text = "400: {\"message\":\"bad\"}" }};
    var fake: Fake = .{ .steps = &bad };
    const run = try compact.compactPi(alloc, tmp.dir, "s1", 1, options(&fake, true));
    defer run.deinit(alloc);
    try std.testing.expectEqualStrings("Summarization failed: 400: {\"message\":\"bad\"}", run.failed);
    try std.testing.expectEqual(@as(usize, 0), fake.sleep_n);
    try std.testing.expectEqual(@as(usize, 1), fake.starts);
    // Retry disabled: a retryable text is final at once.
    var again: Fake = .{ .steps = &[_]Step{.{ .err_text = "503 busy" }} };
    const run2 = try compact.compactPi(alloc, tmp.dir, "s1", 1, options(&again, false));
    defer run2.deinit(alloc);
    try std.testing.expect(run2 == .failed);
    try std.testing.expectEqual(@as(usize, 1), again.starts);
}

test "C06 a request that cannot start fails with Pi's transport text and a cancel is a cancel" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeSession(alloc, tmp.dir);
    var fake: Fake = .{ .steps = &[_]Step{.{ .start_fail = error.ConnectionRefused }} };
    const run = try compact.compactPi(alloc, tmp.dir, "s1", 1, options(&fake, false));
    defer run.deinit(alloc);
    try std.testing.expectEqualStrings("Summarization failed: Connection error.", run.failed);
    var canceled: Fake = .{ .steps = &[_]Step{.{ .start_fail = error.ConnectionRefused }}, .canceled = true };
    try std.testing.expectError(error.SummaryCanceled, compact.compactPi(alloc, tmp.dir, "s1", 1, options(&canceled, false)));
}

test "PZZ compaction checks cancellation after stream cleanup before publishing" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeSession(alloc, tmp.dir);
    const io = @import("iog").get();
    const before = try tmp.dir.readFileAlloc(io, "s1.jsonl", alloc, .limited(1 << 20));
    defer alloc.free(before);
    for ([_]bool{ true, false }) |on_close| {
        var fake: Fake = .{ .steps = &[_]Step{.ok}, .cancel_on_close = on_close };
        var opts = options(&fake, false);
        if (!on_close) opts.clock = .{ .context = &fake, .now_ms = Fake.cancelAtStamp };
        if (compact.compactPi(alloc, tmp.dir, "s1", 1, opts)) |run| {
            defer run.deinit(alloc);
            return error.PublishedAfterCancel;
        } else |err| try std.testing.expectEqual(error.SummaryCanceled, err);
        try std.testing.expect(fake.canceled and fake.starts > 0);
        if (on_close) try std.testing.expectEqual(@as(usize, 1), fake.starts);
    }
    const after = try tmp.dir.readFileAlloc(io, "s1.jsonl", alloc, .limited(1 << 20));
    defer alloc.free(after);
    try std.testing.expectEqualStrings(before, after);
}

test "PZZ compaction checks cancellation again after syncing temporary bytes" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeSession(a, tmp.dir);
    const io = @import("iog").get();
    const before = try tmp.dir.readFileAlloc(io, "s1.jsonl", a, .limited(1 << 20));
    defer a.free(before);

    // This signal becomes visible only once the replacement file exists.
    const Probe = struct {
        dir: std.Io.Dir,
        observed: bool = false,
        failure: ?anyerror = null,

        fn staged(self: *@This()) !bool {
            var it = self.dir.iterate();
            while (try it.next(@import("iog").get())) |entry| {
                if (!std.mem.startsWith(u8, entry.name, ".pz-") or !std.mem.endsWith(u8, entry.name, ".tmp")) continue;
                const stat = try self.dir.statFile(@import("iog").get(), entry.name, .{});
                if (stat.size == 0) return error.EmptyStage;
                return true;
            }
            return false;
        }

        fn cancel(raw: ?*anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.observed = self.staged() catch |err| {
                self.failure = err;
                return true;
            };
            return self.observed;
        }
    };
    var probe: Probe = .{ .dir = tmp.dir };
    var fake = Fake{ .steps = &[_]Step{.ok} };
    var opts = options(&fake, false);
    opts.control = .{ .context = &probe, .is_canceled = Probe.cancel };
    if (compact.compactPi(a, tmp.dir, "s1", 1, opts)) |run| {
        defer run.deinit(a);
        return error.PublishedAfterCancel;
    } else |err| try std.testing.expectEqual(error.SummaryCanceled, err);
    if (probe.failure) |err| return err;
    try std.testing.expect(probe.observed);
    try std.testing.expect(!try probe.staged());
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "s1.jsonl.lock", .{}));
    const after = try tmp.dir.readFileAlloc(io, "s1.jsonl", a, .limited(1 << 20));
    defer a.free(after);
    try std.testing.expectEqualStrings(before, after);
}

test "C06 the compaction entry is stamped after the summaries, from the clock" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeSession(alloc, tmp.dir);
    var fake: Fake = .{ .steps = &[_]Step{.ok}, .clock_ms = 5_000_000 };
    var o = options(&fake, false);
    o.clock = .{ .context = &fake, .now_ms = Fake.nowFn };
    const run = try compact.compactPi(alloc, tmp.dir, "s1", 1, o);
    defer run.deinit(alloc);
    try std.testing.expect(run == .compacted);
    var saved = try pi.readSessionFile(alloc, tmp.dir, "s1.jsonl");
    defer saved.deinit();
    const want = pi.isoFromUnixMs(5_000_000);
    var found = false;
    for (saved.entries.items) |*e| if (e.kind == .compaction) {
        try std.testing.expectEqualStrings(&want, e.stringField("timestamp").?);
        found = true;
    };
    try std.testing.expect(found);
}
