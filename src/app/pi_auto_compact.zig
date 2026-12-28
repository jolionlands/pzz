//! The runtime side of Pi's automatic compaction: reads the persisted session for the facts
//! `_checkCompaction` needs and runs `compactPi` (core/session/compact.zig) on it.
const std = @import("std");
const iog = @import("iog");
const loop = @import("../core/loop.zig");
const providers = @import("../core/providers.zig");
const document = @import("../core/session/document.zig");
const compact = @import("../core/session/compact.zig");
const pc = @import("../core/session/pi_compaction.zig");

/// What a summarization request sends as `reasoning` (`createSummarizationOptions`,
/// `pc.summaryReasoning`): the session's thinking level for a reasoning model, nothing otherwise.
pub const SummaryThinking = struct { mode: @import("../core/providers/api.zig").ThinkingMode = .off, budget: u32 = 0 };

pub fn summaryThinking(reasoning: bool, opts: providers.Opts) SummaryThinking {
    const level: []const u8 = if (opts.thinking == .off) "off" else @tagName(opts.thinking);
    if (pc.summaryReasoning(reasoning, level) == null) return .{};
    return .{ .mode = opts.thinking, .budget = opts.thinking_budget };
}

pub const Runner = struct {
    provider_label: ?[]const u8 = null,
    compact_runner: loop.PiCompactRunner = .{ .vt = &loop.PiCompactRunner.Bind(@This(), context, run).vt },
    alloc: std.mem.Allocator,
    provider: *providers.Provider,
    model: []const u8,
    model_max_tokens: u64,
    settings: pc.Settings,
    /// Null for a run without a persisted session: there is nothing on disk to read or compact.
    session_dir: ?[]const u8,
    thinking: SummaryThinking = .{},
    /// `settings.retry` and the wait for the summarization retries (`retryAssistantCall`).
    retry: loop.PiRetry = .{},
    sleeper: ?*loop.Sleeper = null,
    cancel: ?*loop.CancelSrc = null,
    abort_slot: ?*providers.AbortSlot = null,
    /// P17: the `pi-blackhole` package owns this run's compaction. Its
    /// `session_before_compact` hook hands Pi a deterministic summary and the
    /// ledger snapshot instead of asking the model
    /// (`src/hooks/before-compact.ts:300-760`), so no summarization request is
    /// made.
    blackhole: bool = false,

    fn ctlSleep(ctx: ?*anyopaque, ms: u64) bool {
        const self: *Runner = @ptrCast(@alignCast(ctx.?));
        return self.sleeper.?.sleep(ms) == .canceled;
    }

    fn clockNow(_: ?*anyopaque) i64 {
        return iog.unixMilli();
    }

    fn control(self: *Runner) compact.SummaryControl {
        var policy = self.retry.provider_retry;
        if (self.retry.timeout_ms) |ms| policy.timeout_ms = ms;
        return .{
            .interrupt = .{ .slot = self.abort_slot, .cancel = self.cancel, .provider_retry = policy },
            .idle_ms = self.retry.httpIdleMs(),
            .request_clock = self.retry.request_clock,
            .enabled = self.retry.enabled,
            .max_retries = self.retry.max_retries,
            .base_delay_ms = self.retry.base_delay_ms,
            .max_agent_delay_ms = self.retry.max_agent_delay_ms,
            .context = self,
            .sleep = if (self.sleeper != null) ctlSleep else null,
        };
    }

    /// `estimateContextTokens` over the branch's context, plus the compaction-boundary facts.
    fn context(self: *Runner, sid: []const u8) anyerror!loop.ContextInfo {
        const none: loop.ContextInfo = .{ .estimate = .{ .tokens = 0, .usage_tokens = 0, .trailing_tokens = 0, .last_usage_index = null }, .has_compaction = false, .anchor_from_before_compaction = false };
        const path_dir = self.session_dir orelse return none;
        var dir = try iog.cwd().openDir(iog.get(), path_dir, .{});
        defer dir.close(iog.get());
        var session = try document.loadSummary(self.alloc, dir, sid);
        defer session.deinit();
        const path = try pc.branchEntries(self.alloc, &session);
        defer self.alloc.free(path);
        const entries = try pc.contextEntries(self.alloc, path);
        defer self.alloc.free(entries);
        const messages = try pc.contextMessages(self.alloc, entries);
        defer self.alloc.free(messages);
        const estimate = try pc.estimateContextTokens(self.alloc, messages);
        var latest: ?[]const u8 = null;
        for (path) |*e| if (e.kind == .compaction) {
            latest = e.stringField("timestamp");
        };
        var from_before = false;
        if (latest) |stamp| if (estimate.last_usage_index) |anchor| {
            // The anchor is the anchor-th entry that yields a message (Pi compares message and
            // compaction timestamps; the entry stamps order the same way).
            var seen: usize = 0;
            for (entries) |*e| {
                if ((try pc.entryMessage(e)) == null) continue;
                if (seen == anchor) {
                    if (e.stringField("timestamp")) |at| from_before = std.mem.order(u8, at, stamp) != .gt;
                    break;
                }
                seen += 1;
            }
        };
        // Pi: the last assistant message is not newer than the latest compaction entry.
        var last_before = false;
        if (latest) |stamp| {
            var at: ?[]const u8 = null;
            for (path) |*e| {
                if (e.kind != .message) continue;
                if (std.mem.eql(u8, e.messageRole() orelse "", "assistant")) at = e.stringField("timestamp");
            }
            if (at) |a| last_before = std.mem.order(u8, a, stamp) != .gt;
        }
        return .{ .estimate = estimate, .has_compaction = latest != null, .anchor_from_before_compaction = from_before, .last_assistant_before_compaction = last_before };
    }

    fn run(self: *Runner, sid: []const u8, now_ms: i64) anyerror!loop.CompactOutcome {
        const path_dir = self.session_dir orelse return .nothing;
        var dir = try iog.cwd().openDir(iog.get(), path_dir, .{});
        defer dir.close(iog.get());
        // P17: the `pi-blackhole` package's compaction. Its hook is deterministic
        // (`src/core/summarize.ts`), so there is no summarization request; the
        // package's own ledger snapshot rides in the entry's details.
        if (self.blackhole) {
            const bh = @import("blackhole.zig");
            var cfg = try bh.loadConfig(self.alloc, bh.agentDir());
            defer cfg.deinit();
            const text = (try bh.compactSession(self.alloc, dir, sid, now_ms, &cfg.cfg, bh.agentDir())) orelse return .nothing;
            self.alloc.free(text);
            return .compacted;
        }
        const result = try compact.compactPi(self.alloc, dir, sid, now_ms, .{
            .provider = self.provider,
            .provider_label = self.provider_label,
            .model = self.model,
            .model_max_tokens = self.model_max_tokens,
            .settings = self.settings,
            .thinking = self.thinking.mode,
            .thinking_budget = self.thinking.budget,
            .control = self.control(),
            .clock = .{ .now_ms = clockNow },
        });
        return switch (result) {
            .compacted => .compacted,
            .already_compacted, .nothing_to_compact => .nothing,
            .failed => |text| .{ .failed = text },
        };
    }

    pub fn auto(self: *Runner, window: u64, max_tokens: u64) loop.PiCompaction {
        return .{ .settings = self.settings, .context_window = window, .max_tokens = max_tokens, .runner = &self.compact_runner };
    }
};

/// The outcome of `/compact` in Pi mode (`AgentSession.compact`, agent-session.js:1474-1580).
pub const Manual = union(enum) {
    compacted: compact.PiCompactStats,
    /// Pi's `Compaction failed: <message>`, or the bare `Compaction cancelled` of an aborted run
    /// (agent-session.js:2265, `:2295`); owned by the caller's allocator.
    failed: []u8,
};

/// What Pi's interactive mode shows for a `compaction_end` event (interactive-mode.js:2930-2966):
/// the failure text when the run failed, `Auto-compaction cancelled` when the user aborted it, and
/// nothing otherwise. `/compact` is not this path: a manual compaction goes through `manual` above,
/// which carries `Compaction cancelled` itself. The loop only runs automatic compaction, so an
/// aborted `compaction_end` is always the automatic text.
pub fn compactionEndNote(aborted: bool, error_message: ?[]const u8) ?[]const u8 {
    if (error_message) |msg| return msg;
    return if (aborted) pc.cancelText(.auto_compaction) else null;
}

pub const ManualControl = struct {
    report: ?*compact.PiCompactReport = null,
    provider_label: ?[]const u8 = null,
    cancel: ?*loop.CancelSrc = null,
    slot: ?*providers.AbortSlot = null,
    publication: ?*compact.SummaryPublication = null,
};

pub fn manual(
    alloc: std.mem.Allocator,
    dir: std.Io.Dir,
    sid: []const u8,
    now_ms: i64,
    provider: *providers.Provider,
    model: []const u8,
    model_max_tokens: u64,
    settings: pc.Settings,
    instructions: ?[]const u8,
    thinking: SummaryThinking,
    retry: loop.PiRetry,
    sleeper: *loop.Sleeper,
    controls: ManualControl,
) !Manual {
    var runner: Runner = .{ .alloc = alloc, .provider = provider, .provider_label = controls.provider_label, .model = model, .model_max_tokens = model_max_tokens, .settings = settings, .session_dir = null, .retry = retry, .sleeper = sleeper, .cancel = controls.cancel, .abort_slot = controls.slot };
    var control = runner.control();
    control.publication = controls.publication;
    const result = compact.compactPi(alloc, dir, sid, now_ms, .{
        .control = control,
        .clock = .{ .now_ms = Runner.clockNow },
        .provider = provider,
        .report = controls.report,
        .provider_label = controls.provider_label,
        .model = model,
        .model_max_tokens = model_max_tokens,
        .settings = settings,
        .custom_instructions = instructions,
        .thinking = thinking.mode,
        .thinking_budget = thinking.budget,
    }) catch |err| switch (err) {
        // Pi's `compact()` throws `Compaction cancelled` when the request was aborted
        // (agent-session.js:2265, `:2295`); the caller shows it with Pi's `Error: ` prefix
        // (interactive-mode.js:2957, `:3755-3759`).
        error.SummaryCanceled => return .{ .failed = try alloc.dupe(u8, pc.cancelText(.compaction)) },
        else => return err,
    };
    return switch (result) {
        .compacted => |stats| .{ .compacted = stats },
        .already_compacted => .{ .failed = try alloc.dupe(u8, "Compaction failed: Already compacted") },
        .nothing_to_compact => .{ .failed = try alloc.dupe(u8, "Compaction failed: Nothing to compact (session too small)") },
        .failed => |text| blk: {
            defer alloc.free(text);
            break :blk .{ .failed = try std.fmt.allocPrint(alloc, "Compaction failed: {s}", .{text}) };
        },
    };
}

test "C06 /compact on a session too small says what Pi says" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const writer = @import("../core/session/writer.zig");
    var w = try writer.Writer.init(alloc, tmp.dir, .{});
    defer w.deinit();
    try w.append("s1", .{ .data = .{ .prompt = .{ .text = "go" } } });
    try w.append("s1", .{ .data = .{ .text = .{ .text = "hi" } } });
    try w.append("s1", .{ .data = .{ .stop = .{ .reason = .done } } });
    // The provider is never reached: preparation finds nothing to summarize.
    var unused: providers.Provider = undefined;
    var unused_sleeper: loop.PollSleeper = .{};
    const got = try manual(alloc, tmp.dir, "s1", 0, &unused, "m", 4096, .{}, null, .{}, .{}, &unused_sleeper.sleeper, .{});
    defer switch (got) {
        .failed => |text| alloc.free(text),
        .compacted => {},
    };
    try std.testing.expectEqualStrings("Compaction failed: Nothing to compact (session too small)", got.failed);
}

test "C06 summary reasoning follows Pi: only a reasoning model with a thinking level" {
    const off = summaryThinking(true, .{ .thinking = .off });
    try std.testing.expectEqual(@import("../core/providers/api.zig").ThinkingMode.off, off.mode);
    const plain = summaryThinking(false, .{ .thinking = .budget, .thinking_budget = 4096 });
    try std.testing.expectEqual(@import("../core/providers/api.zig").ThinkingMode.off, plain.mode);
    const on = summaryThinking(true, .{ .thinking = .budget, .thinking_budget = 4096 });
    try std.testing.expectEqual(@import("../core/providers/api.zig").ThinkingMode.budget, on.mode);
    try std.testing.expectEqual(@as(u32, 4096), on.budget);
}

/// A request that fails while the run was cancelled: Pi's abort, which `compact()` turns into
/// `Compaction cancelled` instead of a `Compaction failed: ...` text.
const CanceledRun = struct {
    provider: providers.Provider = .{ .vt = &providers.Provider.Bind(@This(), start).vt },
    cancel_src: loop.CancelSrc = .{ .vt = &loop.CancelSrc.Bind(@This(), isCanceled).vt },

    fn start(_: *CanceledRun, _: providers.Request) anyerror!*providers.Stream {
        return error.ConnectionRefused;
    }
    fn isCanceled(_: *CanceledRun) bool {
        return true;
    }
};

pub fn summaryFixture(alloc: std.mem.Allocator, dir: std.Io.Dir) !void {
    const writer = @import("../core/session/writer.zig");
    var w = try writer.Writer.init(alloc, dir, .{});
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

test "PZZ compaction rejects late provider output and preserves the original session" {
    const Slow = struct {
        const Binding = providers.Stream.BindAbortable(@This(), next, deinit, abort);
        provider: providers.Provider = .{ .vt = &providers.Provider.Bind(@This(), start).vt },
        stream: providers.Stream = .{ .vt = &Binding.vt },
        aborter: providers.Aborter = .{ .vt = &Binding.aborter_vt },
        phase: enum { start, next, idle, cancel, zero, automatic },
        clock: *loop.RequestClock,
        slot: *providers.AbortSlot,
        retired: bool = false,
        was_canceled: bool = false,
        cancel_src: loop.CancelSrc = .{ .vt = &loop.CancelSrc.Bind(@This(), canceled).vt },
        index: usize = 0,
        released: usize = 0,

        fn start(self: *@This(), req: providers.Request) !*providers.Stream {
            try std.testing.expectEqualStrings("second", req.provider orelse "");
            const interrupt = @import("../core/providers/api.zig").start_interrupt;
            try std.testing.expectEqual(@as(?u32, 2), interrupt.provider_retry.max_retries);
            try std.testing.expect(interrupt.slot == self.slot and interrupt.cancel != null);
            try std.testing.expect(self.clock.read() > 0);
            self.index = 0;
            if (self.phase == .start) try iog.sleepNs(140 * std.time.ns_per_ms);
            return &self.stream;
        }
        fn next(self: *@This()) !?providers.Event {
            defer self.index += 1;
            try std.testing.expect(self.slot.cur == &self.aborter);
            if (self.index == 1 and self.phase == .automatic) {
                try std.testing.expect(self.clock.read() < 0);
                try iog.sleepNs(140 * std.time.ns_per_ms);
            }
            if (self.index == 0) switch (self.phase) {
                .start, .zero => return error.LateRead,
                .automatic => {},
                .next => try iog.sleepNs(140 * std.time.ns_per_ms),
                .idle => {
                    const deadline = @import("../core/providers/deadline.zig").reader orelse return error.NoIdleLimit;
                    try deadline.enterRead();
                    defer deadline.leaveRead();
                    try iog.sleepNs(140 * std.time.ns_per_ms);
                },
                .cancel => self.was_canceled = true,
            };
            return switch (self.index) {
                0 => .{ .text = "LATE_SUMMARY" },
                1 => .{ .stop = .{ .reason = .done } },
                else => null,
            };
        }
        fn canceled(self: *@This()) bool {
            return self.was_canceled;
        }
        fn abort(_: *@This()) void {}
        fn deinit(self: *@This()) void {
            self.retired = self.slot.cur == null and self.clock.read() == 0;
            self.released += 1;
        }
    };
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try summaryFixture(alloc, tmp.dir);
    const before = try tmp.dir.readFileAlloc(iog.get(), "s1.jsonl", alloc, .limited(1 << 20));
    defer alloc.free(before);
    const dir_path = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir_path);
    inline for (.{ .start, .next, .idle, .cancel, .zero, .automatic }) |phase| {
        var sleeper: loop.PollSleeper = .{};
        var clock: loop.RequestClock = .{};
        var slot: providers.AbortSlot = .{};
        var slow = Slow{ .phase = phase, .slot = &slot, .clock = &clock };
        const retry: loop.PiRetry = .{
            .enabled = false,
            .provider_retry = .{ .max_retries = 2 },
            .timeout_ms = if (phase == .idle or phase == .cancel) null else if (phase == .zero) 0 else 60,
            .http_idle_timeout_ms = if (phase == .idle) 60 else 0,
            .request_clock = &clock,
        };
        const got = if (phase == .automatic) blk: {
            var runner: Runner = .{
                .alloc = alloc,
                .provider = &slow.provider,
                .provider_label = "second",
                .model = "m",
                .model_max_tokens = 4096,
                .settings = .{ .keep_recent_tokens = 50 },
                .session_dir = dir_path,
                .retry = retry,
                .sleeper = &sleeper.sleeper,
                .cancel = &slow.cancel_src,
                .abort_slot = &slot,
            };
            break :blk try runner.compact_runner.run("s1", 1);
        } else try manual(alloc, tmp.dir, "s1", 1, &slow.provider, "m", 4096, .{ .keep_recent_tokens = 50 }, null, .{}, retry, &sleeper.sleeper, .{ .provider_label = "second", .cancel = &slow.cancel_src, .slot = &slot });
        defer if (got == .failed) alloc.free(got.failed);
        try std.testing.expect(got == .failed);
        const expected = if (phase == .idle) "httpIdleTimeoutMs" else if (phase == .cancel) "Compaction cancelled" else "retry.provider.timeoutMs";
        try std.testing.expect(std.mem.indexOf(u8, got.failed, expected) != null);
        try std.testing.expectEqual(@as(usize, if (phase == .zero) 0 else 1), slow.released);
        try std.testing.expect(phase == .zero or slow.retired);
        try std.testing.expectEqual(@as(i64, 0), clock.read());
        try std.testing.expect(slot.cur == null);
        const after = try tmp.dir.readFileAlloc(iog.get(), "s1.jsonl", alloc, .limited(1 << 20));
        defer alloc.free(after);
        try std.testing.expectEqualStrings(before, after);
    }
}

test "PI140-P06-cancel-texts-manual-compact" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try summaryFixture(alloc, tmp.dir);
    var run: CanceledRun = .{};
    var sleeper: loop.PollSleeper = .{};
    const got = try manual(alloc, tmp.dir, "s1", 1, &run.provider, "m", 4096, .{ .keep_recent_tokens = 50 }, null, .{}, .{}, &sleeper.sleeper, .{ .cancel = &run.cancel_src });
    defer switch (got) {
        .failed => |msg| alloc.free(msg),
        .compacted => {},
    };
    try std.testing.expect(got == .failed);
    // Pi's text for an aborted `/compact`, not `Compaction failed: ...` and not `Aborted.`.
    try std.testing.expectEqualStrings("Compaction cancelled", got.failed);
}

test "PI140-P06-cancel-texts" {
    // An aborted automatic compaction is Pi's `Auto-compaction cancelled` status line
    // (agent-session.js:1870-1872, interactive-mode.js:2957-2961).
    try std.testing.expectEqualStrings("Auto-compaction cancelled", compactionEndNote(true, null).?);
    // A failed run keeps its failure text, and a completed one has no note.
    try std.testing.expectEqualStrings("Auto-compaction failed: boom", compactionEndNote(true, "Auto-compaction failed: boom").?);
    try std.testing.expect(compactionEndNote(false, null) == null);
    // The manual compaction and the tree-navigation summary, from the one place Pi's texts live.
    try std.testing.expectEqualStrings("Compaction cancelled", pc.cancelText(.compaction));
    try std.testing.expectEqualStrings("Branch summarization cancelled", pc.cancelText(.branch_summarization));
    for ([_]pc.Cancelled{ .compaction, .auto_compaction, .branch_summarization }) |what| {
        try std.testing.expect(!std.mem.eql(u8, pc.cancelText(what), "Aborted."));
    }
}

test "P17 loop final automatic blackhole compaction propagates corrupt sessions" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "broken.jsonl", .data = "not JSON\n" });
    const path = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(path);
    var unused: providers.Provider = undefined;
    var runner: Runner = .{
        .alloc = a,
        .provider = &unused,
        .model = "unused",
        .model_max_tokens = 4096,
        .settings = .{},
        .session_dir = path,
        .blackhole = true,
    };
    try std.testing.expectError(error.MalformedSessionLine, runner.compact_runner.run("broken", 0));
}
