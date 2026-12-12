//! Connect the P17 consolidation pipeline to the real agent lifecycle.
const std = @import("std");
const iog = @import("iog");
const core = @import("../core.zig");
const live = @import("blackhole_live.zig");
const settings_source = @import("blackhole_settings_session.zig");

/// Where a run shows the memory pipeline's notices. A TUI run passes one, so
/// the line is drawn by the renderer: a raw write to the terminal it is drawing
/// on lands wherever the cursor is and breaks the frame (the editor border is
/// drawn twice, the notice sits after the typed text). Without one, a notice
/// goes to stderr.
pub const Notices = struct {
    busy: ?*std.atomic.Value(bool) = null,
    ctx: *anyopaque,
    emit: *const fn (ctx: *anyopaque, line: []const u8) anyerror!void,
};

/// Show one notice: through `out` when the run has one, else on stderr.
pub fn report(alloc: std.mem.Allocator, out: ?Notices, notice: []const u8) !void {
    if (out) |sink| {
        const line = try std.fmt.allocPrint(alloc, "[pi-blackhole] {s}", .{notice});
        defer alloc.free(line);
        return sink.emit(sink.ctx, line);
    }
    try iog.stderrWrite("[pi-blackhole] ");
    try iog.stderrWrite(notice);
    try iog.stderrWrite("\n");
}

/// Adapter from the loop's live progress sink to `report`: stage starts and
/// failure notices reach the run's notice target while consolidation is
/// still running, not after it returns.
pub const ProgressCtx = struct {
    alloc: std.mem.Allocator,
    notices: ?Notices,

    fn emit(ctx: *anyopaque, line: []const u8) anyerror!void {
        const self: *ProgressCtx = @ptrCast(@alignCast(ctx));
        return report(self.alloc, self.notices, line);
    }
};

pub const Hooks = struct {
    alloc: std.mem.Allocator,
    notices: ?Notices = null,
    base: core.loop.AgentHooks,
    active: bool,
    store: *core.session.SessionStore,
    session_dir: []const u8,
    sid: []const u8,
    agent_dir: ?[]const u8,
    cwd: []const u8,
    provider: *core.providers.Provider,
    provider_label: []const u8,
    http_idle_timeout_ms: u64 = @import("../core/providers/deadline.zig").default_idle_ms,
    model: []const u8,
    owned_model: ?[]u8 = null,
    cancel: ?*core.loop.CancelSrc = null,

    pub fn deinit(self: *Hooks) void {
        if (self.owned_model) |model| self.alloc.free(model);
        self.* = undefined;
    }

    pub fn agentHooks(self: *Hooks) core.loop.AgentHooks {
        if (!self.active or self.session_dir.len == 0) return self.base;
        return .{
            .context = self,
            .before_agent_start = before,
            .agent_start = started,
            .prepare_request = prepare,
            .finish_turn = finished,
        };
    }

    fn cast(raw: ?*anyopaque) *Hooks {
        return @ptrCast(@alignCast(raw.?));
    }

    fn before(raw: ?*anyopaque, info: *const core.loop.StartInfo) !?[]const u8 {
        const self = cast(raw);
        if (self.base.before_agent_start) |f| return f(self.base.context, info);
        return null;
    }

    fn started(raw: ?*anyopaque) !void {
        const self = cast(raw);
        if (self.base.agent_start) |f| try f(self.base.context);
        try self.consolidate();
    }

    fn prepare(raw: ?*anyopaque, req: *const core.loop.PrepareRequest) !?core.loop.RequestUpdate {
        const self = cast(raw);
        const update = if (self.base.prepare_request) |f| try f(self.base.context, req) else null;
        const model = if (update) |value| value.model orelse req.model else req.model;
        // A request update may borrow the turn arena, which the next request
        // releases. Keep the model available to the completion callback.
        const owned = try self.alloc.dupe(u8, model);
        if (self.owned_model) |previous| self.alloc.free(previous);
        self.owned_model = owned;
        self.model = owned;
        return update;
    }

    fn finished(raw: ?*anyopaque, turn: *const core.loop.CompletedTurn) !?core.loop.TurnDecision {
        const self = cast(raw);
        const decision = if (self.base.finish_turn) |f| try f(self.base.context, turn) else null;
        try self.consolidate();
        return decision;
    }

    fn isCanceled(raw: ?*anyopaque) bool {
        const source: *core.loop.CancelSrc = @ptrCast(@alignCast(raw.?));
        return source.isCanceled();
    }

    fn consolidate(self: *Hooks) !void {
        const busy = if (self.notices) |sink| sink.busy else null;
        if (busy) |flag| flag.store(true, .release);
        defer if (busy) |flag| flag.store(false, .release);
        // Build the settings source for this turn's actual session. Session
        // navigation or actor routing can select another id between runs.
        var sid = try self.alloc.dupe(u8, self.sid);
        defer self.alloc.free(sid);
        var source: settings_source.Source = .{
            .alloc = self.alloc,
            .store = self.store,
            .dir_path = self.session_dir,
            .sid = &sid,
        };
        defer source.deinit();
        var pctx: ProgressCtx = .{ .alloc = self.alloc, .notices = self.notices };
        var outcome = try live.afterTurn(self.alloc, .{
            .store = self.store,
            .session_dir = self.session_dir,
            .sid = self.sid,
            .agent_dir = self.agent_dir orelse return error.BlackholeAgentDirectoryUnavailable,
            .cwd = self.cwd,
            .session = source.session(),
            .provider = self.provider,
            .model = self.model,
            .provider_label = self.provider_label,
            .http_idle_timeout_ms = self.http_idle_timeout_ms,
            .cancel = if (self.cancel) |cancel| .{ .ctx = cancel, .is_canceled = isCanceled } else null,
            .progress = .{ .ctx = &pctx, .emit = ProgressCtx.emit },
            .force = null,
        });
        defer outcome.deinit(self.alloc);
        // Every notice was already streamed live through `progress` above
        // (stage starts, API failures, settings warnings), so reporting
        // `outcome.notices` here would print each line twice. The buffered
        // copy remains for non-live callers of `live.afterTurn`.
    }
};
