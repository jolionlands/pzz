//! Real loop lifecycle ordering and provider stream ownership at hook boundaries.
const std = @import("std");
const iog = @import("iog");
const OhSnap = @import("ohsnap");
const loop = @import("../core/loop.zig");
const p = @import("../core/providers/api.zig");
const session = @import("../core/session.zig");
const tools = @import("../core/tools.zig");
const a = std.testing.allocator;
const sid = "public-agent-lifecycle";
const prompt = "public current prompt";

const Case = struct {
    nested: bool = false,
    agent_error: bool = false,
    finish_error: bool = false,
    capture_error: bool = false,
    cancel_on_text: bool = false,
    reason: p.StopReason = .done,
};
const Result = struct {
    err: ?anyerror,
    trace: []u8,
    agents: usize,
    finishes: usize,
    main_requests: usize,
    observer_requests: usize,
    releases: usize,
    active: bool,
    abort_slot_live: bool,
    bad_release: bool,
    first_response_preserved: bool,
    last_stop: p.StopReason,
    fn deinit(self: Result) void {
        a.free(self.trace);
    }
};

const OwnedStream = struct {
    stream: p.Stream = .{ .vt = &vt },
    aborter: p.Aborter = .{ .vt = &p.Aborter.Bind(@This(), abort).vt },
    owner: *Fixture = undefined,
    text: [48]u8 = undefined,
    len: usize = 0,
    pos: usize = 0,
    closed: bool = false,
    main: bool = false,
    reason: p.StopReason = .done,
    model: []const u8 = "",
    const vt: p.Stream.Vt = .{
        .next = next,
        .deinit = close,
        .aborter = getAborter,
        .copy_pi_assistant = snapshot,
    };
    fn next(s: *p.Stream) !?p.Event {
        const self: *@This() = @fieldParentPtr("stream", s);
        if (self.closed) return error.ReadAfterRelease;
        defer self.pos += 1;
        return switch (self.pos) {
            0 => blk: {
                if (self.main and self.owner.opts.cancel_on_text) self.owner.cancel_requested = true;
                break :blk .{ .text = self.text[0..self.len] };
            },
            1 => .{ .stop = .{ .reason = self.reason } },
            else => null,
        };
    }
    fn snapshot(s: *p.Stream, alloc: std.mem.Allocator) !?p.OwnedPiAssistant {
        const self: *@This() = @fieldParentPtr("stream", s);
        if (self.closed) return error.CaptureAfterRelease;
        if (self.main and self.owner.opts.capture_error) return error.SnapshotCaptureFailure;
        const content = [_]p.PiContent{.{ .text = self.text[0..self.len] }};
        return try (p.PiAssistant{
            .api = "openai-responses",
            .provider = "public-scripted",
            .model = self.model,
            .content = &content,
            .stop_reason = self.reason,
            .usage = .{ .in_tok = 5, .out_tok = 2, .tot_tok = 7 },
        }).clone(alloc, .{ .max_depth = 128 });
    }
    fn close(s: *p.Stream) void {
        const self: *@This() = @fieldParentPtr("stream", s);
        if (self.closed or self.owner.active != self) self.owner.bad_release = true;
        self.closed = true;
        self.owner.active = null;
        self.owner.releases += 1;
        @memset(&self.text, '!');
    }
    fn getAborter(s: *p.Stream) *p.Aborter {
        const self: *@This() = @fieldParentPtr("stream", s);
        return &self.aborter;
    }
    fn abort(self: *@This()) void {
        if (self.closed) self.owner.bad_release = true;
    }
};

const Fixture = struct {
    provider: p.Provider = .{ .vt = &p.Provider.Bind(@This(), start).vt },
    session_store: session.SessionStore = .{ .vt = &session.SessionStore.Bind(@This(), append, replay, nop).vt },
    mode_sink: loop.ModeSink = .{ .vt = &loop.ModeSink.Bind(@This(), push).vt },
    cancel_src: loop.CancelSrc = .{ .vt = &loop.CancelSrc.Bind(@This(), canceled).vt },
    inner: *session.SessionStore,
    opts: Case,
    streams: [8]OwnedStream = @splat(.{}),
    used: usize = 0,
    active: ?*OwnedStream = null,
    trace: std.ArrayListUnmanaged(u8) = .empty,
    agents: usize = 0,
    finishes: usize = 0,
    main_requests: usize = 0,
    observer_requests: usize = 0,
    releases: usize = 0,
    cancel_requested: bool = false,
    bad_release: bool = false,
    first_response_preserved: bool = false,
    last_stop: p.StopReason = .done,

    fn nop(_: *@This()) void {}
    fn push(_: *@This(), _: loop.ModeEv) !void {}
    fn canceled(self: *@This()) bool {
        return self.cancel_requested;
    }
    fn log(self: *@This(), name: []const u8) !void {
        if (self.trace.items.len != 0) try self.trace.append(a, '>');
        try self.trace.appendSlice(a, name);
    }
    fn append(self: *@This(), name: []const u8, ev: session.Event) !void {
        try self.inner.append(name, ev);
        if (ev.data == .prompt and std.mem.eql(u8, ev.data.prompt.text, prompt)) try self.log("prompt_stored");
    }
    fn replay(self: *@This(), name: []const u8) !*session.Reader {
        return self.inner.replay(name);
    }
    fn hasText(msgs: []const p.Msg, text: []const u8) bool {
        for (msgs) |msg| {
            if (msg.pi_assistant) |assistant| for (assistant.content) |block| {
                if (block == .text and std.mem.eql(u8, block.text, text)) return true;
            };
            for (msg.parts) |part| {
                if (part == .text and std.mem.eql(u8, part.text, text)) return true;
            }
        }
        return false;
    }
    fn start(self: *@This(), req: p.Request) !*p.Stream {
        if (self.active != null) return error.PreviousStreamStillOwned;
        if (self.used == self.streams.len) return error.UnexpectedProviderRequest;
        const main = !std.mem.eql(u8, req.model, "observer");
        if (main) {
            if (!hasText(req.msgs, prompt)) return error.PromptMissingFromRequest;
            if (self.main_requests == 1) self.first_response_preserved = hasText(req.msgs, "main assistant 1");
            self.main_requests += 1;
            try self.log("provider");
        } else self.observer_requests += 1;
        const selected = &self.streams[self.used];
        selected.* = .{
            .owner = self,
            .main = main,
            .reason = if (main) self.opts.reason else .done,
            .model = req.model,
        };
        const text = try std.fmt.bufPrint(&selected.text, "{s} {d}", .{ if (main) "main assistant" else "observer", if (main) self.main_requests else self.observer_requests });
        selected.len = text.len;
        self.used += 1;
        self.active = selected;
        return &selected.stream;
    }
    fn observe(self: *@This()) !void {
        const stream = try self.provider.start(.{ .model = "observer", .msgs = &.{}, .tools = &.{} });
        defer stream.deinit();
        while (try stream.next()) |_| {}
    }
    fn before(ctx: ?*anyopaque, _: *const loop.StartInfo) anyerror!?[]const u8 {
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        try self.log("before");
        return null;
    }
    fn agent(ctx: ?*anyopaque) anyerror!void {
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        self.agents += 1;
        try self.log("agent_start");
        const reader = try self.inner.replay(sid);
        defer reader.deinit();
        while (try reader.next()) |ev| {
            if (ev.data == .prompt and std.mem.eql(u8, ev.data.prompt.text, prompt)) return error.PromptPersistedBeforeAgentStart;
        }
        if (self.opts.agent_error) return error.AgentStartFailure;
        if (self.opts.nested) try self.observe();
    }
    fn prepare(ctx: ?*anyopaque, req: *const loop.PrepareRequest) anyerror!?loop.RequestUpdate {
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        if (!hasText(req.msgs, prompt)) return error.PromptMissingFromContext;
        try self.log("prepare");
        return null;
    }
    fn finish(ctx: ?*anyopaque, turn: *const loop.CompletedTurn) anyerror!?loop.TurnDecision {
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        self.finishes += 1;
        self.last_stop = turn.stop_reason;
        try self.log("finish");
        if (self.opts.finish_error) return error.FinishHookFailure;
        if (self.opts.nested) try self.observe();
        return if (self.finishes == 1 and self.opts.reason == .done and !self.opts.cancel_on_text) .@"continue" else .end;
    }
};

fn exercise(opts: Case) !Result {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try session.FsStore.init(.{ .alloc = a, .dir = try tmp.dir.openDir(iog.get(), ".", .{}), .replay = .{ .pi_carriers = true } });
    defer store.deinit();
    try store.sessionStore().append(sid, .{ .at_ms = 1, .data = .{ .prompt = .{ .text = "public prior prompt" } } });
    try store.sessionStore().append(sid, .{ .at_ms = 2, .data = .{ .text = .{ .text = "public prior answer" } } });
    try store.sessionStore().append(sid, .{ .at_ms = 3, .data = .{ .stop = .{ .reason = .done } } });
    var f: Fixture = .{ .inner = store.sessionStore(), .opts = opts };
    defer f.trace.deinit(a);
    var slot: p.AbortSlot = .{};
    const err: ?anyerror = if (loop.run(.{
        .alloc = a,
        .sid = sid,
        .prompt = prompt,
        .model = "main",
        .provider = &f.provider,
        .store = &f.session_store,
        .mode = &f.mode_sink,
        .cancel = &f.cancel_src,
        .abort_slot = &slot,
        .reg = tools.Registry.init(&.{}),
        .pi_turns = true,
        .hooks = .{ .context = &f, .before_agent_start = Fixture.before, .agent_start = Fixture.agent, .prepare_request = Fixture.prepare, .finish_turn = Fixture.finish },
        .max_turns = 3,
    })) |_| null else |cause| cause;
    const slot_live = slot.cur != null;
    slot.abort();
    return .{
        .err = err,
        .trace = try a.dupe(u8, f.trace.items),
        .agents = f.agents,
        .finishes = f.finishes,
        .main_requests = f.main_requests,
        .observer_requests = f.observer_requests,
        .releases = f.releases,
        .active = f.active != null,
        .abort_slot_live = slot_live,
        .bad_release = f.bad_release,
        .first_response_preserved = f.first_response_preserved,
        .last_stop = f.last_stop,
    };
}

fn expectReleased(r: Result) !void {
    try std.testing.expect(!r.active);
    try std.testing.expect(!r.abort_slot_live);
    try std.testing.expect(!r.bad_release);
    try std.testing.expectEqual(r.main_requests + r.observer_requests, r.releases);
}

test "P17-agent-lifecycle agent_start matches pin before prompt persistence once across turns" {
    const r = try exercise(.{});
    defer r.deinit();
    try std.testing.expectEqual(@as(?anyerror, null), r.err);
    try std.testing.expectEqual(@as(usize, 1), r.agents);
    try std.testing.expectEqual(@as(usize, 2), r.main_requests);
    try std.testing.expectEqual(@as(usize, 2), r.finishes);
    try std.testing.expect(r.first_response_preserved);
    try expectReleased(r);
    try (OhSnap{}).snap(@src(),
        \\[]const u8
        \\  "before>agent_start>prompt_stored>prepare>provider>finish>prepare>provider>finish"
    ).expectEqual(@as([]const u8, r.trace));
}

test "P17-agent-lifecycle agent_start failure propagates before prompt or provider" {
    const r = try exercise(.{ .agent_error = true });
    defer r.deinit();
    try std.testing.expectEqual(@as(?anyerror, error.AgentStartFailure), r.err);
    try std.testing.expectEqual(@as(usize, 0), r.main_requests);
    try std.testing.expectEqual(@as(usize, 0), r.finishes);
    try expectReleased(r);
    try (OhSnap{}).snap(@src(),
        \\[]const u8
        \\  "before>agent_start"
    ).expectEqual(@as([]const u8, r.trace));
}

test "P17-agent-lifecycle completed streams release before same-provider hook requests" {
    const r = try exercise(.{ .nested = true });
    defer r.deinit();
    try std.testing.expectEqual(@as(?anyerror, null), r.err);
    try std.testing.expectEqual(@as(usize, 1), r.agents);
    try std.testing.expectEqual(@as(usize, 2), r.main_requests);
    try std.testing.expectEqual(@as(usize, 3), r.observer_requests);
    try std.testing.expect(r.first_response_preserved);
    try expectReleased(r);
}

test "P17-agent-lifecycle terminal and cancelled snapshots release before finish hook" {
    for ([_]Case{
        .{ .nested = true, .reason = .err },
        .{ .nested = true, .reason = .max_out },
        .{ .nested = true, .cancel_on_text = true },
    }) |opts| {
        const r = try exercise(opts);
        defer r.deinit();
        try std.testing.expectEqual(@as(?anyerror, null), r.err);
        try std.testing.expectEqual(@as(usize, 1), r.main_requests);
        try std.testing.expectEqual(@as(usize, 1), r.finishes);
        try std.testing.expectEqual(@as(usize, 2), r.observer_requests);
        try std.testing.expectEqual(if (opts.cancel_on_text) p.StopReason.canceled else opts.reason, r.last_stop);
        try expectReleased(r);
    }
}

test "P17-agent-lifecycle hook and snapshot errors preserve cleanup and original error" {
    for ([_]Case{ .{ .finish_error = true }, .{ .capture_error = true } }) |opts| {
        const r = try exercise(opts);
        defer r.deinit();
        try std.testing.expectEqual(@as(?anyerror, if (opts.finish_error) error.FinishHookFailure else error.SnapshotCaptureFailure), r.err);
        try expectReleased(r);
    }
}
