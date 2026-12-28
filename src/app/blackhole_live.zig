//! P17 production bridge: after a turn, load the session, render source
//! entries, fold the ledger, and run the observer/reflector/dropper loop
//! against the live provider, appending ledger entries to the session store.
const std = @import("std");
const iog = @import("iog");
const core = @import("../core.zig");
const bh = @import("blackhole.zig");
const loop = @import("blackhole_loop.zig");
const ser = @import("blackhole_serialize.zig");
const settings = @import("blackhole_settings.zig");
const sess = @import("blackhole_settings_session.zig");
const prov = @import("blackhole_provider.zig");
const plug = @import("../core/tools/plugins/blackhole.zig");

const Allocator = std.mem.Allocator;

pub const Args = struct {
    store: *core.session.SessionStore,
    session_dir: []const u8,
    sid: []const u8,
    agent_dir: []const u8,
    cwd: []const u8,
    provider: *core.providers.Provider,
    model: []const u8,
    provider_label: []const u8,
    http_idle_timeout_ms: u64 = @import("../core/providers/deadline.zig").default_idle_ms,
    cancel: ?prov.CancelHook,
    force: ?bh.Stage,
    /// Optional native generation fence (session/model changes while in flight).
    generation: ?prov.GenerationHook = null,
    /// Live progress lines (stage starts, failure notices) emitted as they
    /// happen instead of only in the returned `Outcome`.
    progress: ?loop.Progress = null,
    /// One turn's clock sample; null uses the production wall clock.
    now_ms: ?i64 = null,
    /// Process environment for `PI_BLACKHOLE_*`; null reads the real one.
    env: ?*const std.process.Environ.Map = null,
};

pub const SessionIdError = error{InvalidSessionId};

fn safeSid(sid: []const u8) bool {
    if (sid.len == 0 or std.mem.eql(u8, sid, ".") or std.mem.eql(u8, sid, "..")) return false;
    for (sid) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.') return false;
    }
    return true;
}

const leaf = sess.Source.leaf;

const SinkCtx = struct {
    store: *core.session.SessionStore,
    sid: []const u8,
    at_ms: i64,

    fn append(ctx: *anyopaque, custom_type: []const u8, data_json: []const u8) anyerror!void {
        const self: *SinkCtx = @ptrCast(@alignCast(ctx));
        const one = [_]core.session.Event.Custom{.{ .custom_type = custom_type, .data_json = data_json }};
        try self.store.append(self.sid, .{ .at_ms = self.at_ms, .custom = &one });
    }
};

fn empty(gpa: Allocator) loop.Outcome {
    return .{ .arena = std.heap.ArenaAllocator.init(gpa) };
}

/// Runs one P17 pass for the session. A missing session file is no work.
pub fn afterTurn(gpa: Allocator, args: Args) !loop.Outcome {
    if (!safeSid(args.sid)) return error.InvalidSessionId;
    var work = std.heap.ArenaAllocator.init(gpa);
    defer work.deinit();
    const a = work.allocator();

    var dir = iog.cwd().openDir(iog.get(), args.session_dir, .{}) catch |e| switch (e) {
        error.FileNotFound => return empty(gpa),
        else => return e,
    };
    defer dir.close(iog.get());
    var doc = core.session.document.loadSummary(gpa, dir, args.sid) catch |e| switch (e) {
        error.FileNotFound => return empty(gpa),
        else => return e,
    };
    defer doc.deinit();

    const process_cwd = try iog.realpathAlloc(a, iog.cwd(), ".");
    const agent_dir = try std.fs.path.resolve(a, &.{ process_cwd, args.agent_dir });
    const cwd = try std.fs.path.resolve(a, &.{ process_cwd, args.cwd });
    const global = try std.fs.path.join(a, &.{ agent_dir, bh.config_dir });
    const project = try std.fs.path.join(a, &.{ cwd, ".pi" });
    var own_env: ?std.process.Environ.Map = null;
    defer if (own_env) |*m| m.deinit();
    const env_map: *const std.process.Environ.Map = args.env orelse blk: {
        own_env = try iog.environMap(gpa);
        break :blk &own_env.?;
    };
    // Use one revision for the session overrides, source messages and ledger.
    const env = settings.Env{ .map = env_map };
    var loaded = try settings.loadWithWarnings(a, .{ .global_dir = global, .project_dir = project }, env);
    try loaded.applySession(a, try sess.configForLeaf(a, &doc), env);
    const raw = try std.json.Stringify.valueAlloc(a, std.json.Value{ .object = loaded.config }, .{});
    var parsed = try bh.parseConfig(a, raw);
    defer parsed.deinit();

    const ctx = try core.session.pi_format.buildContextEntries(a, &doc, leaf(&doc));
    const entries = try ser.render(a, ctx);
    var folded = try plug.fold(a, ctx);
    defer folded.deinit(a);

    const state_name = try std.fmt.allocPrint(a, "{s}/{s}/state-{s}", .{ agent_dir, bh.config_dir, args.sid });
    try iog.makePath(iog.cwd(), state_name);
    var state_dir = try iog.cwd().openDir(iog.get(), state_name, .{});
    defer state_dir.close(iog.get());

    var adapter = prov.ProviderAdapter.init(gpa, args.provider, args.provider_label, args.model);
    defer adapter.deinit();
    adapter.cancel = args.cancel;
    adapter.generation_hook = args.generation;
    adapter.idle_timeout_ms = bh.resolvedIdleTimeoutMs(parsed.cfg, args.http_idle_timeout_ms);
    const now_ms = args.now_ms orelse iog.unixMilli();
    var sink: SinkCtx = .{ .store = args.store, .sid = args.sid, .at_ms = now_ms };
    var tbuf: [16]u8 = undefined;
    var out = try loop.run(gpa, .{
        .config = parsed.cfg,
        .entries = entries,
        .transport = adapter.transport(),
        .sink = .{ .ctx = &sink, .append = SinkCtx.append },
        .progress = args.progress,
        .observations = folded.active_observations,
        .reflections = folded.reflections,
        .force_all_stages = args.force != null,
        .only_stage = args.force,
        .state_dir = state_dir,
        .agent_dir = agent_dir,
        .session_id = args.sid,
        .now_timestamp = ser.fmtLocalMs(&tbuf, now_ms),
        .now_epoch_s = @intCast(@max(@divFloor(now_ms, 1000), 0)),
    });
    errdefer out.deinit(gpa);
    // Loop source IDs borrow the loaded document. Keep returned cursors alive
    // independently of this call's work arena.
    const own = out.arena.allocator();
    if (out.cursors.observer) |id| out.cursors.observer = try own.dupe(u8, id);
    if (out.cursors.reflector) |id| out.cursors.reflector = try own.dupe(u8, id);
    if (out.cursors.dropper) |id| out.cursors.dropper = try own.dupe(u8, id);
    if (loaded.warnings.len != 0) {
        var notices: std.ArrayList([]const u8) = .empty;
        try notices.appendSlice(own, out.notices);
        for (loaded.warnings) |warning| {
            try notices.append(own, try own.dupe(u8, warning.message));
            if (args.progress) |p| try p.emit(p.ctx, warning.message);
        }
        out.notices = notices.items;
    }
    return out;
}
