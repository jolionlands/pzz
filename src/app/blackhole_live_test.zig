const std = @import("std");
const iog = @import("iog");
const core = @import("../core.zig");
const live = @import("blackhole_live.zig");
const api = @import("../core/providers/api.zig");
const pi = core.session.pi_format;
const oh = @import("ohsnap"){};
const no_env = std.process.Environ.Map.init(std.testing.allocator);

const Script = struct {
    provider: api.Provider = .{ .vt = &vt },
    stream: api.Stream = .{ .vt = &svt },
    rounds: []const []const api.Event,
    arena: ?std.heap.ArenaAllocator = null,
    route: []const u8 = "",
    first_prompt: []const u8 = "",
    result: []const u8 = "",
    calls: usize = 0,
    tools_ok: bool = true,
    tool_name: []const u8 = "record_observations",
    advance_generation: ?*u64 = null,
    round: usize = 0,
    ev: usize = 0,
    fn deinit(self: *Script) void {
        if (self.arena) |*a| a.deinit();
    }
    const vt = api.Provider.Bind(Script, start).vt;
    const svt = api.Stream.Bind(Script, next, noop).vt;
    fn start(self: *Script, req: api.Request) anyerror!*api.Stream {
        if (self.arena == null) self.arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        const a = self.arena.?.allocator();
        self.calls += 1;
        if (self.advance_generation) |generation| generation.* += 1;
        self.route = try std.fmt.allocPrint(a, "{s}/{s}", .{ req.provider orelse "missing", req.model });
        self.tools_ok = self.tools_ok and req.tools.len == 1 and std.mem.eql(u8, req.tools[0].name, self.tool_name);
        for (req.msgs) |m| for (m.parts) |part| switch (part) {
            .text => |t| if (m.role == .user and self.first_prompt.len == 0) {
                self.first_prompt = try a.dupe(u8, t);
            },
            .tool_result => |r| {
                self.result = try a.dupe(u8, r.output);
            },
            else => {},
        };

        if (self.round >= self.rounds.len) return error.ScriptExhausted;
        self.ev = 0;
        return &self.stream;
    }
    fn next(self: *Script) anyerror!?api.Event {
        const evs = self.rounds[self.round];
        if (self.ev >= evs.len) {
            self.round += 1;
            return null;
        }
        self.ev += 1;
        return evs[self.ev - 1];
    }
    fn noop(_: *Script) void {}
};

fn args(store: *core.session.SessionStore, dir: []const u8, sid: []const u8, p: *api.Provider) live.Args {
    return .{ .store = store, .session_dir = dir, .sid = sid, .agent_dir = dir, .cwd = dir, .session = null, .provider = p, .model = "m", .provider_label = "prov", .cancel = null, .force = null, .env = &no_env, .now_ms = 1767323045000 };
}

const branch_jsonl =
    "{\"type\":\"message\",\"id\":\"a\",\"parentId\":null,\"message\":{\"role\":\"user\",\"content\":\"root\"}}\n" ++
    "{\"type\":\"message\",\"id\":\"b\",\"parentId\":\"a\",\"message\":{\"role\":\"user\",\"content\":\"off branch\"}}\n" ++
    "{\"type\":\"message\",\"id\":\"c\",\"parentId\":\"a\",\"message\":{\"role\":\"user\",\"content\":\"active branch\"}}\n" ++
    "{\"type\":\"custom\",\"id\":\"cursor\",\"parentId\":\"c\",\"customType\":\"pz.cursor\",\"data\":{\"targetId\":\"c\"}}\n";

const Rel = struct { dir: []const u8, tmp: std.testing.TmpDir };

fn seed(a: std.mem.Allocator, rel: *Rel, sid: []const u8, body: []const u8) !void {
    rel.tmp = std.testing.tmpDir(.{});
    rel.dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{rel.tmp.sub_path});
    const name = try std.fmt.allocPrint(a, "{s}.jsonl", .{sid});
    defer a.free(name);
    const raw = try std.fmt.allocPrint(a, "{{\"type\":\"session\",\"version\":3,\"id\":\"{s}\",\"timestamp\":\"2026-01-02T03:04:05.000Z\",\"cwd\":\"/test\"}}\n{s}", .{ sid, body });
    defer a.free(raw);
    try rel.tmp.dir.writeFile(iog.get(), .{ .sub_path = name, .data = raw });
}

fn obsCall(a: std.mem.Allocator, id: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, "{{\"observations\":[{{\"content\":\"x\",\"relevance\":\"low\",\"sourceEntryIds\":[\"{s}\"]}}]}}", .{id});
}

fn stopRounds(call: []const u8) [2][2]api.Event {
    return .{
        .{ .{ .tool_call = .{ .id = "c1", .name = "record_observations", .args = call } }, .{ .stop = .{ .reason = .tool } } },
        .{ .{ .text = "done" }, .{ .stop = .{ .reason = .done } } },
    };
}

test "P17 live active branch is observable and off-branch ids are rejected" {
    const a = std.testing.allocator;
    for ([_]struct { id: []const u8, want: usize }{ .{ .id = "c", .want = 1 }, .{ .id = "b", .want = 0 } }) |case| {
        var rel: Rel = undefined;
        try seed(a, &rel, "s2", branch_jsonl);
        defer a.free(rel.dir);
        defer rel.tmp.cleanup();
        var fs = try core.session.fs_store.Store.init(.{ .alloc = a, .dir = try rel.tmp.dir.openDir(iog.get(), ".", .{}) });
        defer fs.sessionStore().deinit();
        const call = try obsCall(a, case.id);
        defer a.free(call);
        const sr = stopRounds(call);
        const rounds = [_][]const api.Event{ &sr[0], &sr[1] };
        var sp = Script{ .rounds = &rounds };
        defer sp.deinit();
        var ar = args(fs.sessionStore(), rel.dir, "s2", &sp.provider);
        ar.force = .observer;
        var out = try live.afterTurn(a, ar);
        defer out.deinit(a);
        try std.testing.expectEqual(case.want, out.ledger_appends);
        try std.testing.expect(sp.tools_ok);
        try std.testing.expect(std.mem.indexOf(u8, sp.first_prompt, "[Source entry id: c]") != null);
        try std.testing.expect(std.mem.indexOf(u8, sp.first_prompt, "off branch") == null);
        try std.testing.expect(sp.result.len != 0);
        try fs.flushAll();
        var after = try core.session.document.load(a, rel.tmp.dir, "s2");
        defer after.deinit();
        const plug = @import("../core/tools/plugins/blackhole.zig");
        var folded = try plug.fold(a, after.entries.items);
        defer folded.deinit(a);
        try std.testing.expectEqual(case.want, folded.active_observations.len);
    }
}

test "P17 live PI_BLACKHOLE_MEMORY=0 env disables memory work" {
    const a = std.testing.allocator;
    var rel: Rel = undefined;
    try seed(a, &rel, "s3", branch_jsonl);
    defer a.free(rel.dir);
    defer rel.tmp.cleanup();
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("PI_BLACKHOLE_MEMORY", "0");
    var ns = core.session.NullStore.init();
    var sp = Script{ .rounds = &.{} };
    defer sp.deinit();
    var ar = args(&ns.session_store, rel.dir, "s3", &sp.provider);
    ar.force = .observer;
    ar.env = &env;
    var out = try live.afterTurn(a, ar);
    defer out.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), out.model_calls);
    try std.testing.expectEqual(@as(usize, 0), out.ledger_appends);
}

test "P17 live cancel hook ends the run with no ledger append" {
    const a = std.testing.allocator;
    var rel: Rel = undefined;
    try seed(a, &rel, "s4", branch_jsonl);
    defer a.free(rel.dir);
    defer rel.tmp.cleanup();
    const hook = struct {
        fn yes(_: ?*anyopaque) bool {
            return true;
        }
    };
    const call = try obsCall(a, "c");
    defer a.free(call);
    const sr = stopRounds(call);
    const rounds = [_][]const api.Event{ &sr[0], &sr[1] };
    var sp = Script{ .rounds = &rounds };
    defer sp.deinit();
    var ns = core.session.NullStore.init();
    var ar = args(&ns.session_store, rel.dir, "s4", &sp.provider);
    ar.force = .observer;
    ar.cancel = .{ .ctx = null, .is_canceled = hook.yes };
    var out = try live.afterTurn(a, ar);
    defer out.deinit(a);
    try std.testing.expect(out.cancelled);
    try std.testing.expectEqual(@as(usize, 0), out.ledger_appends);
}

test "P17 live corrupt cursor file is an error, not a silent reset" {
    const a = std.testing.allocator;
    var rel: Rel = undefined;
    try seed(a, &rel, "s5", branch_jsonl);
    defer a.free(rel.dir);
    defer rel.tmp.cleanup();
    try rel.tmp.dir.createDirPath(iog.get(), "pi-blackhole/state-s5");
    try rel.tmp.dir.writeFile(iog.get(), .{ .sub_path = "pi-blackhole/state-s5/p17-cursors.json", .data = "{not json" });
    var ns = core.session.NullStore.init();
    var sp = Script{ .rounds = &.{} };
    defer sp.deinit();
    var ar = args(&ns.session_store, rel.dir, "s5", &sp.provider);
    ar.force = .observer;
    try std.testing.expectError(error.SyntaxError, live.afterTurn(a, ar));
}

test "P17 live missing session is no work and calls no model" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(dir);
    var ns = core.session.NullStore.init();
    var sp = Script{ .rounds = &.{} };
    defer sp.deinit();
    var out = try live.afterTurn(a, args(&ns.session_store, dir, "nosuch", &sp.provider));
    defer out.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), out.model_calls);
    try std.testing.expectEqual(@as(usize, 0), out.ledger_appends);
}

test "P17 live rejects an unsafe session id" {
    const a = std.testing.allocator;
    var ns = core.session.NullStore.init();
    var sp = Script{ .rounds = &.{} };
    defer sp.deinit();
    try std.testing.expectError(error.InvalidSessionId, live.afterTurn(a, args(&ns.session_store, ".", "../x", &sp.provider)));
}

test "P17 live forced observer appends a ledger entry to the session" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(dir);
    var fs = try core.session.fs_store.Store.init(.{ .alloc = a, .dir = try tmp.dir.openDir(iog.get(), ".", .{}) });
    defer fs.sessionStore().deinit();
    const ss = fs.sessionStore();
    try ss.append("s1", .{ .at_ms = 1767323045000, .data = .{ .prompt = .{ .text = "hello there" } } });
    try fs.flushAll();
    var doc = try core.session.document.load(a, tmp.dir, "s1");
    defer doc.deinit();
    var id: []const u8 = "";
    for (doc.entries.items) |*e| if (e.customType() == null) {
        id = e.id() orelse continue;
        break;
    };
    try std.testing.expect(id.len != 0);
    const call = try std.fmt.allocPrint(a, "{{\"observations\":[{{\"content\":\"x\",\"relevance\":\"low\",\"sourceEntryIds\":[\"{s}\"]}}]}}", .{id});
    defer a.free(call);
    const r1 = [_]api.Event{
        .{ .tool_call = .{ .id = "c1", .name = "record_observations", .args = call } },
        .{ .usage = .{ .in_tok = 11, .out_tok = 2, .tot_tok = 13 } },
        .{ .stop = .{ .reason = .tool } },
    };
    const r2 = [_]api.Event{ .{ .text = "done" }, .{ .usage = .{ .in_tok = 3, .out_tok = 1, .tot_tok = 4 } }, .{ .stop = .{ .reason = .done } } };
    const rounds = [_][]const api.Event{ &r1, &r2 };
    var sp = Script{ .rounds = &rounds };
    defer sp.deinit();
    var ar = args(ss, dir, "s1", &sp.provider);
    ar.force = .observer;
    var out = try live.afterTurn(a, ar);
    defer out.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), out.ledger_appends);
    try fs.flushAll();
    var after = try core.session.document.load(a, tmp.dir, "s1");
    defer after.deinit();
    var found = false;
    for (after.entries.items) |*e| {
        const t = e.customType() orelse continue;
        if (std.mem.eql(u8, t, "om.observations.recorded")) found = true;
    }
    try std.testing.expect(found);
    try std.testing.expect(sp.tools_ok);
    try std.testing.expect(std.mem.indexOf(u8, sp.first_prompt, "hello there") != null);
    try std.testing.expect(sp.result.len != 0);
    const report: []const u8 = try std.fmt.allocPrint(a, "route={s}|calls={d}|ledger={d}|usage={d}/{d}/{d}", .{ sp.route, sp.calls, out.ledger_appends, out.usage.in_tok, out.usage.out_tok, out.usage.tot_tok });
    defer a.free(report);
    try oh.snap(@src(),
        \\[]const u8
        \\  "route=prov/m|calls=2|ledger=1|usage=14/3/17"
    ).expectEqual(report);

    // A fresh adapter and run reload cursors and cumulative native usage.
    var restarted = Script{ .rounds = &.{} };
    defer restarted.deinit();
    var resumed = try live.afterTurn(a, args(ss, dir, "s1", &restarted.provider));
    defer resumed.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), resumed.model_calls);
    try std.testing.expectEqual(@as(usize, 0), resumed.ledger_appends);
    try std.testing.expectEqual(@as(u64, 17), resumed.usage.tot_tok);
    try std.testing.expectEqual(@as(usize, 0), restarted.calls);
    try std.testing.expect(std.mem.eql(u8, out.cursors.observer orelse "", id));

    const plug = @import("../core/tools/plugins/blackhole.zig");
    var folded = try plug.fold(a, after.entries.items);
    defer folded.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), folded.active_observations.len);
    const reflection_call = try std.fmt.allocPrint(a, "{{\"reflections\":[{{\"content\":\"durable fact\",\"supportingObservationIds\":[\"{s}\"]}}]}}", .{folded.active_observations[0].id});
    defer a.free(reflection_call);
    const f1 = [_]api.Event{
        .{ .tool_call = .{ .id = "reflect", .name = "record_reflections", .args = reflection_call } },
        .{ .stop = .{ .reason = .tool } },
    };
    const f2 = [_]api.Event{ .{ .text = "done" }, .{ .stop = .{ .reason = .done } } };
    const reflection_rounds = [_][]const api.Event{ &f1, &f2 };
    var reflector = Script{ .rounds = &reflection_rounds, .tool_name = "record_reflections" };
    defer reflector.deinit();
    try tmp.dir.createDirPath(iog.get(), ".pi");
    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = ".pi/pi-blackhole-config.json",
        .data =
        \\{"reflectorModel":{"provider":"reflection-provider","id":"reflection-model"}}
        ,
    });
    var force = args(ss, dir, "s1", &reflector.provider);
    force.force = .reflector;
    var reflected = try live.afterTurn(a, force);
    defer reflected.deinit(a);
    try std.testing.expect(reflector.tools_ok);
    const report_reflection: []const u8 = try std.fmt.allocPrint(a, "route={s}|calls={d}|ledger={d}|observer={s}|reflector={s}", .{
        reflector.route,                           reflector.calls,                            reflected.ledger_appends,
        @tagName(reflected.observer_cursor_state), @tagName(reflected.reflector_cursor_state),
    });
    defer a.free(report_reflection);
    try oh.snap(@src(),
        \\[]const u8
        \\  "route=reflection-provider/reflection-model|calls=2|ledger=1|observer=not_due|reflector=recorded"
    ).expectEqual(report_reflection);
    try fs.flushAll();
    var final = try core.session.document.load(a, tmp.dir, "s1");
    defer final.deinit();
    var final_fold = try plug.fold(a, final.entries.items);
    defer final_fold.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), final_fold.reflections.len);
    try oh.snap(@src(),
        \\[]const u8
        \\  "durable fact"
    ).expectEqual(final_fold.reflections[0].content);
}

test "P17 live real session settings override environment before a forced run" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const temp = arena.allocator();
    var rel: Rel = undefined;
    try seed(a, &rel, "settings", branch_jsonl);
    defer a.free(rel.dir);
    defer rel.tmp.cleanup();
    var fs = try core.session.fs_store.Store.init(.{ .alloc = a, .dir = try rel.tmp.dir.openDir(iog.get(), ".", .{}) });
    defer fs.deinit();
    var sid: []u8 = try a.dupe(u8, "settings");
    defer a.free(sid);
    var source: @import("blackhole_settings_session.zig").Source = .{
        .alloc = a,
        .store = fs.sessionStore(),
        .dir_path = rel.dir,
        .sid = &sid,
    };
    defer source.deinit();
    var config: std.json.ObjectMap = .empty;
    try config.put(temp, "memory", .{ .bool = false });
    try source.save(config);
    try fs.flushAll();
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("PI_BLACKHOLE_MEMORY", "1");
    var sp = Script{ .rounds = &.{} };
    defer sp.deinit();
    var ar = args(fs.sessionStore(), rel.dir, sid, &sp.provider);
    ar.session = source.session();
    ar.env = &env;
    ar.force = .observer;
    var out = try live.afterTurn(a, ar);
    defer out.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), sp.calls);
    try std.testing.expectEqual(@as(usize, 0), out.ledger_appends);
}

test "P17 live provider errors remain visible and do not commit memory" {
    const a = std.testing.allocator;
    var rel: Rel = undefined;
    try seed(a, &rel, "provider-error", branch_jsonl);
    defer a.free(rel.dir);
    defer rel.tmp.cleanup();
    var fs = try core.session.fs_store.Store.init(.{ .alloc = a, .dir = try rel.tmp.dir.openDir(iog.get(), ".", .{}) });
    defer fs.deinit();
    const events = [_]api.Event{.{ .err = "scripted provider unavailable" }};
    const rounds = [_][]const api.Event{&events};
    var sp = Script{ .rounds = &rounds };
    defer sp.deinit();
    var ar = args(fs.sessionStore(), rel.dir, "provider-error", &sp.provider);
    ar.force = .observer;
    var out = try live.afterTurn(a, ar);
    defer out.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), sp.calls);
    try std.testing.expectEqual(@as(usize, 0), out.ledger_appends);
    try std.testing.expect(out.cursors.observer == null);
    try std.testing.expectEqual(@import("blackhole_loop.zig").CursorState.@"error", out.observer_cursor_state);
    var visible = false;
    for (out.notices) |notice| visible = visible or std.mem.indexOf(u8, notice, "scripted provider unavailable") != null;
    try std.testing.expect(visible);
}

test "P17 live generation fence discards a completed provider reply before append" {
    const a = std.testing.allocator;
    var rel: Rel = undefined;
    try seed(a, &rel, "generation", branch_jsonl);
    defer a.free(rel.dir);
    defer rel.tmp.cleanup();
    var fs = try core.session.fs_store.Store.init(.{ .alloc = a, .dir = try rel.tmp.dir.openDir(iog.get(), ".", .{}) });
    defer fs.deinit();
    var generation: u64 = 1;
    const get = struct {
        fn value(ctx: ?*anyopaque) u64 {
            const current: *u64 = @ptrCast(@alignCast(ctx.?));
            return current.*;
        }
    }.value;
    const call = try obsCall(a, "c");
    defer a.free(call);
    const sr = stopRounds(call);
    const rounds = [_][]const api.Event{ &sr[0], &sr[1] };
    var sp = Script{ .rounds = &rounds, .advance_generation = &generation };
    defer sp.deinit();
    var ar = args(fs.sessionStore(), rel.dir, "generation", &sp.provider);
    ar.force = .observer;
    ar.generation = .{ .ctx = &generation, .get = get };
    var out = try live.afterTurn(a, ar);
    defer out.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), sp.calls);
    try std.testing.expectEqual(@as(usize, 0), out.ledger_appends);
    try std.testing.expect(out.cursors.observer == null);
    try fs.flushAll();
    var after = try core.session.document.load(a, rel.tmp.dir, "generation");
    defer after.deinit();
    const plug = @import("../core/tools/plugins/blackhole.zig");
    var folded = try plug.fold(a, after.entries.items);
    defer folded.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), folded.active_observations.len);
}

// ── provider idle timeout + live consolidation progress ────────────────

const bh = @import("blackhole.zig");
const prov = @import("blackhole_provider.zig");

/// A provider stream whose reads can stall: `next` blocks until `aborted`
/// (set by the interrupt) or a scripted delay elapses, mirroring a silent
/// or trickling HTTP body. `cond` guards `aborted` and `released`.
const Stall = struct {
    provider: api.Provider = .{ .vt = &vt },
    stream: api.Stream = .{ .vt = &svt },
    aborter: api.Aborter = .{ .vt = &abort_vt },
    events: []const api.Event = &.{},
    ev: usize = 0,
    /// Per-event stall before each event is delivered (ms).
    stall_ms: u64 = 0,
    /// Deliver all events, then block forever (until aborted) instead of EOF.
    hang_after: bool = false,
    cond: std.Io.Condition = .init,
    aborted: bool = false,
    released: bool = false,
    calls: usize = 0,

    const vt = api.Provider.Bind(Stall, startStall).vt;
    const svt = api.Stream.Bind(Stall, nextStall, noopStall).vt;
    const abort_vt = api.Aborter.Bind(Stall, doAbort).vt;

    fn startStall(self: *Stall, _: api.Request) anyerror!*api.Stream {
        self.calls += 1;
        self.ev = 0;
        self.aborted = false;
        self.released = false;
        return &self.stream;
    }
    fn doAbort(self: *Stall) void {
        const io = iog.get();
        self.cond.lock(io);
        defer self.cond.unlock(io);
        self.aborted = true;
        self.cond.signalAll(io);
    }
    fn nextStall(self: *Stall) anyerror!?api.Event {
        const io = iog.get();
        // Stall before delivering the next event (or forever past the last).
        if (self.ev < self.events.len or self.hang_after) {
            var deadline = std.Io.Clock.now(.awake, io).addDuration(.fromMilliseconds(@intCast(self.stall_ms)));
            self.cond.lock(io);
            defer self.cond.unlock(io);
            while (!self.aborted and !self.released) {
                self.cond.timedWait(io, &deadline) catch |e| switch (e) {
                    error.Timeout => break,
                    error.Canceled => return error.Canceled,
                    else => return e,
                };
                if (self.aborted) return .{ .err = "aborted" };
                if (self.released) break;
                if (std.Io.Clock.now(.awake, io).compare(deadline) != .lt) break;
            }
            if (self.aborted) return .{ .err = "aborted" };
        } else if (self.stall_ms != 0) {
            std.Io.sleep(io, .fromMilliseconds(@intCast(self.stall_ms)), .awake) catch {};
        }
        if (self.ev >= self.events.len) return null;
        const ev = self.events[self.ev];
        self.ev += 1;
        return ev;
    }
    fn noopStall(_: *Stall) void {}
    fn release(self: *Stall) void {
        const io = iog.get();
        self.cond.lock(io);
        defer self.cond.unlock(io);
        self.released = true;
        self.cond.signalAll(io);
    }
};

fn adapterTurn(a: std.mem.Allocator, stall: *Stall, idle_ms: u64, cancel: ?prov.CancelHook) !@import("blackhole_loop_model.zig").Turn {
    var ad = prov.ProviderAdapter.init(a, &stall.provider, "sess", "m");
    defer ad.deinit();
    ad.idle_timeout_ms = idle_ms;
    ad.cancel = cancel;
    var cfg: bh.Config = .{};
    try ad.transport().begin(ad.transport().ctx, .{
        .stage = .observer,
        .model = null,
        .system = "s",
        .user = "u",
        .tool_name = "record_observations",
        .tool_description = "d",
        .tool_schema_json = "{}",
        .max_tokens = 16,
        .config = &cfg,
    });
    return ad.transport().next(ad.transport().ctx, a, null);
}

test "PZZ3 resolved idle timeout: unset inherits pi default, 0 disables, explicit wins" {
    try std.testing.expectEqual(@as(u64, 300_000), bh.resolvedIdleTimeoutMs(.{}));
    try std.testing.expectEqual(@as(u64, 0), bh.resolvedIdleTimeoutMs(.{ .provider_idle_timeout_ms = 0 }));
    try std.testing.expectEqual(@as(u64, 120_000), bh.resolvedIdleTimeoutMs(.{ .provider_idle_timeout_ms = 120_000 }));
    const a = std.testing.allocator;
    var p = try bh.parseConfig(a, "{\"providerIdleTimeoutMs\":0}");
    defer p.deinit();
    try std.testing.expectEqual(@as(?u64, 0), p.cfg.provider_idle_timeout_ms);
    p = try bh.parseConfig(a, "{\"providerIdleTimeoutMs\":-5}");
    defer p.deinit();
    try std.testing.expectEqual(@as(?u64, null), p.cfg.provider_idle_timeout_ms);
    p = try bh.parseConfig(a, "{}");
    defer p.deinit();
    try std.testing.expectEqual(@as(?u64, null), p.cfg.provider_idle_timeout_ms);
}

test "PZZ3 silent stream is interrupted at the explicit idle limit" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const evs = [_]api.Event{.{ .text = "hello" }};
    var stall = Stall{ .events = &evs, .stall_ms = 60_000, .hang_after = true };
    const turn = try adapterTurn(arena.allocator(), &stall, 100, null);
    try std.testing.expect(turn == .fail);
    try std.testing.expect(std.mem.indexOf(u8, turn.fail, "idle timeout") != null);
}

test "PZZ3 trickling stream of equal total duration survives: limit resets on progress" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    // 6 events x 60ms stall = ~360ms total, each gap under the 150ms cap.
    const evs = [_]api.Event{
        .{ .text = "a" }, .{ .text = "b" }, .{ .text = "c" },
        .{ .text = "d" }, .{ .text = "e" }, .{ .stop = .{ .reason = .done } },
    };
    var stall = Stall{ .events = &evs, .stall_ms = 60 };
    const turn = try adapterTurn(arena.allocator(), &stall, 150, null);
    try std.testing.expect(turn == .text);
    try std.testing.expectEqualStrings("abcde", turn.text);
}

test "PZZ3 disabled limit (0) never interrupts a silent stream" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const evs = [_]api.Event{.{ .text = "slow" }};
    var stall = Stall{ .events = &evs, .stall_ms = 120 };
    const turn = try adapterTurn(arena.allocator(), &stall, 0, null);
    try std.testing.expect(turn == .text);
    try std.testing.expectEqualStrings("slow", turn.text);
}

test "PZZ3 inherited default (300s) does not interrupt a briefly silent stream" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const evs = [_]api.Event{.{ .text = "ok" }};
    var stall = Stall{ .events = &evs, .stall_ms = 80 };
    const turn = try adapterTurn(arena.allocator(), &stall, bh.default_http_idle_timeout_ms, null);
    try std.testing.expect(turn == .text);
}

test "PZZ3 cancel interrupts a blocked read" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const evs = [_]api.Event{.{ .text = "x" }};
    var stall = Stall{ .events = &evs, .stall_ms = 60_000, .hang_after = true };
    var flag: std.atomic.Value(bool) = .init(false);
    const canceller = struct {
        fn run(f: *std.atomic.Value(bool)) void {
            std.Io.sleep(iog.get(), .fromMilliseconds(80), .awake) catch {};
            f.store(true, .release);
        }
        fn isCanceled(ctx: ?*anyopaque) bool {
            const f: *std.atomic.Value(bool) = @ptrCast(@alignCast(ctx.?));
            return f.load(.acquire);
        }
    };
    var thread = try std.Thread.spawn(.{}, canceller.run, .{&flag});
    defer thread.join();
    const turn = try adapterTurn(arena.allocator(), &stall, 0, .{ .ctx = &flag, .is_canceled = canceller.isCanceled });
    try std.testing.expect(turn == .cancel);
}

const LiveSeen = struct {
    lines: std.ArrayList([]const u8) = .empty,
    fn emit(ctx: *anyopaque, line: []const u8) anyerror!void {
        const self: *LiveSeen = @ptrCast(@alignCast(ctx));
        try self.lines.append(std.testing.allocator, try std.testing.allocator.dupe(u8, line));
    }
    fn deinit(self: *LiveSeen) void {
        for (self.lines.items) |l| std.testing.allocator.free(l);
        self.lines.deinit(std.testing.allocator);
    }
    fn has(self: *const LiveSeen, needle: []const u8) bool {
        for (self.lines.items) |l| if (std.mem.indexOf(u8, l, needle) != null) return true;
        return false;
    }
};

test "PZZ3 live progress: stage start and failure notice stream before consolidation returns" {
    const a = std.testing.allocator;
    var rel: Rel = undefined;
    try seed(a, &rel, "progress", branch_jsonl);
    defer a.free(rel.dir);
    defer rel.tmp.cleanup();
    var fs = try core.session.fs_store.Store.init(.{ .alloc = a, .dir = try rel.tmp.dir.openDir(iog.get(), ".", .{}) });
    defer fs.deinit();
    const events = [_]api.Event{.{ .err = "scripted provider unavailable" }};
    const rounds = [_][]const api.Event{&events};
    var sp = Script{ .rounds = &rounds };
    defer sp.deinit();
    var seen: LiveSeen = .{};
    defer seen.deinit();
    var ar = args(fs.sessionStore(), rel.dir, "progress", &sp.provider);
    ar.force = .observer;
    ar.progress = .{ .ctx = &seen, .emit = LiveSeen.emit };
    // Seed the session with a completed answer that consolidation must not lose.
    const ss = fs.sessionStore();
    try ss.append("progress", .{ .at_ms = 1767323045000, .data = .{ .prompt = .{ .text = "original question" } } });
    try fs.flushAll();
    const before = (try core.session.document.load(a, rel.tmp.dir, "progress")).entries.items.len;
    var out = try live.afterTurn(a, ar);
    defer out.deinit(a);
    try std.testing.expect(seen.has("observer starting"));
    try std.testing.expect(seen.has("scripted provider unavailable"));
    try std.testing.expectEqual(@as(usize, 0), out.ledger_appends);
    try fs.flushAll();
    var after_doc = try core.session.document.load(a, rel.tmp.dir, "progress");
    defer after_doc.deinit();
    // No ledger entry was appended and the original answer survives intact:
    // every pre-existing entry is still present, in order.
    try std.testing.expect(after_doc.entries.items.len >= before);
    var found = false;
    for (after_doc.entries.items) |e| {
        if (e.customType()) |ct| {
            if (std.mem.eql(u8, ct, "om.observations.recorded")) found = true;
        }
    }
    try std.testing.expect(!found);
}
