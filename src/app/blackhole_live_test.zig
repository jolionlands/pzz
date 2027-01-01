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
    seen_idle_ms: ?u64 = null,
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
        self.seen_idle_ms = net.read_idle_ms;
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
    return .{ .store = store, .session_dir = dir, .sid = sid, .agent_dir = dir, .cwd = dir, .provider = p, .model = "m", .provider_label = "prov", .cancel = null, .force = null, .env = &no_env, .now_ms = 1767323045000 };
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

test "P17 live settings: one document load per consolidation" {
    const a = std.testing.allocator;
    // A large, unrelated custom record costs memory to decode but is neither
    // rendered as a message nor included in the memory ledger.
    const payload = try a.alloc(u8, 1024 * 1024);
    defer a.free(payload);
    @memset(payload, 'x');
    const body = try std.mem.concat(a, u8, &.{
        "{\"type\":\"custom\",\"id\":\"a\",\"parentId\":null,\"customType\":\"fixture\",\"data\":\"",
        payload,
        "\"}\n",
        "{\"type\":\"custom\",\"id\":\"b\",\"parentId\":\"a\",\"customType\":\"session-config-pi-blackhole\",\"data\":{\"leafId\":\"a\",\"config\":{\"memory\":false}}}\n",
    });
    defer a.free(body);
    var rel: Rel = undefined;
    try seed(a, &rel, "one", body);
    defer a.free(rel.dir);
    defer rel.tmp.cleanup();

    var single = std.testing.FailingAllocator.init(a, .{});
    var doc = try core.session.document.loadSummary(single.allocator(), rel.tmp.dir, "one");
    doc.deinit();
    try std.testing.expectEqual(single.allocated_bytes, single.freed_bytes);

    var meter = std.testing.FailingAllocator.init(a, .{});
    var ns = core.session.NullStore.init();
    var sp = Script{ .rounds = &.{} };
    defer sp.deinit();
    var hooks: @import("blackhole_hooks.zig").Hooks = .{
        .alloc = meter.allocator(),
        .base = .{},
        .active = true,
        .store = &ns.session_store,
        .session_dir = rel.dir,
        .sid = "one",
        .agent_dir = rel.dir,
        .cwd = rel.dir,
        .provider = &sp.provider,
        .provider_label = "prov",
        .model = "m",
    };
    defer hooks.deinit();
    const agent = hooks.agentHooks();
    try agent.agent_start.?(agent.context);
    try std.testing.expectEqual(@as(usize, 0), sp.calls);
    try std.testing.expectEqual(meter.allocated_bytes, meter.freed_bytes);
    // Leave room for paths, configuration, context projection and state.
    try std.testing.expect(meter.allocated_bytes < single.allocated_bytes + single.allocated_bytes / 2);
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
    const original = "{\"type\":\"message\",\"id\":\"done\",\"parentId\":\"c\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"answer survives\"}]}}\n";
    try seed(a, &rel, "provider-error", branch_jsonl ++ original);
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
    const Probe = struct {
        script: *Script,
        before: bool = false,
        failure: bool = false,
        fn emit(raw: *anyopaque, text: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (std.mem.indexOf(u8, text, "observer starting") != null) self.before = self.script.calls == 0;
            if (std.mem.indexOf(u8, text, "scripted provider unavailable") != null) self.failure = true;
        }
    };
    var probe = Probe{ .script = &sp };
    ar.progress = .{ .ctx = &probe, .emit = Probe.emit };
    var out = try live.afterTurn(a, ar);
    defer out.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), sp.calls);
    try std.testing.expectEqual(@as(usize, 0), out.ledger_appends);
    try std.testing.expect(out.cursors.observer == null);
    try std.testing.expectEqual(@import("blackhole_loop.zig").CursorState.@"error", out.observer_cursor_state);
    var visible = false;
    for (out.notices) |notice| visible = visible or std.mem.indexOf(u8, notice, "scripted provider unavailable") != null;
    try std.testing.expect(visible);
    try std.testing.expect(probe.before and probe.failure);
    const file = try rel.tmp.dir.readFileAlloc(iog.get(), "provider-error.jsonl", a, .limited(65536));
    defer a.free(file);
    try std.testing.expect(std.mem.indexOf(u8, file, original) != null);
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

const net = @import("../core/providers/net_connect.zig");

const Stall = struct {
    const Bind = api.Stream.BindAbortable(Stall, next, finish, abort);
    provider: api.Provider = .{ .vt = &api.Provider.Bind(Stall, start).vt },
    stream: api.Stream = .{ .vt = &Bind.vt },
    aborter: api.Aborter = .{ .vt = &Bind.aborter_vt },
    aborted: std.atomic.Value(bool) = .init(false),
    trickle: bool = false,
    cancel: std.atomic.Value(bool) = .init(false),
    ask_cancel: bool = false,
    sent: bool = false,
    poll_start: bool = false,
    closed: bool = false,

    fn start(self: *Stall, _: api.Request) !*api.Stream {
        // Simulate a provider in backoff with no socket to abort. Even a
        // provider returning a stream after interruption must be cleaned up.
        if (self.poll_start) {
            const poll = api.start_interrupt.cancel orelse return error.NoStartupPoll;
            for (0..100) |_| {
                if (poll.isCanceled()) return &self.stream;
                try iog.sleepNs(10 * std.time.ns_per_ms);
            }
            return error.MissedStartupInterrupt;
        }
        return &self.stream;
    }
    fn finish(self: *Stall) void {
        self.closed = true;
    }
    fn abort(self: *Stall) void {
        self.aborted.store(true, .release);
    }
    fn canceled(ctx: ?*anyopaque) bool {
        const self: *Stall = @ptrCast(@alignCast(ctx.?));
        return self.cancel.load(.acquire);
    }
    fn next(self: *Stall) !?api.Event {
        if (self.sent) return null;
        self.sent = true;
        if (self.ask_cancel) self.cancel.store(true, .release);
        // Identical delays. Only one stream receives partial bytes between events.
        for (0..12) |_| {
            try iog.sleepNs(30 * std.time.ns_per_ms);
            if (self.aborted.load(.acquire)) return null;
            if (self.trickle) net.read_progress.?.store(net.awakeMs(), .release);
        }
        return .{ .text = "complete" };
    }
};

fn adapterTurn(a: std.mem.Allocator, stall: *Stall, idle_ms: u64, cancel: ?prov.CancelHook) !@import("blackhole_loop_model.zig").Turn {
    var ad = prov.ProviderAdapter.init(a, &stall.provider, "sess", "m");
    defer ad.deinit();
    ad.idle_timeout_ms = idle_ms;
    ad.cancel = cancel;
    return firstTurn(&ad);
}

fn firstTurn(ad: *prov.ProviderAdapter) !@import("blackhole_loop_model.zig").Turn {
    return turnOf(ad, "u");
}

fn turnOf(ad: *prov.ProviderAdapter, user: []const u8) !@import("blackhole_loop_model.zig").Turn {
    const cfg: bh.Config = .{};
    try ad.transport().begin(ad.transport().ctx, .{
        .stage = .observer,
        .model = null,
        .system = "s",
        .user = user,
        .tool_name = "record_observations",
        .tool_description = "d",
        .tool_schema_json = "{}",
        .max_tokens = 16,
        .config = &cfg,
    });
    return ad.transport().next(ad.transport().ctx, ad.gpa, null);
}

test "PZZ idle budget resets on partial data and interrupted EOF is classified" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]u64{ 150, 0, bh.resolvedIdleTimeoutMs(.{}, 300_000) }) |limit| {
        var silent = Stall{};
        const result = try adapterTurn(a, &silent, limit, null);
        if (limit == 150) {
            try std.testing.expect(result == .fail and silent.aborted.load(.acquire));
        } else try std.testing.expect(result == .text);
    }
    var trickle = Stall{ .trickle = true };
    try std.testing.expect((try adapterTurn(a, &trickle, 150, null)) == .text);
    var stop = Stall{ .ask_cancel = true };
    try std.testing.expect((try adapterTurn(a, &stop, 0, .{ .ctx = &stop, .is_canceled = Stall.canceled })) == .cancel);
    try std.testing.expect(stop.aborted.load(.acquire));
    try std.testing.expect(net.read_progress == null);
}

test "PZZ Blackhole resolves the provider idle budget at the actual observer boundary" {
    const a = std.testing.allocator;
    const settings = @import("blackhole_settings.zig");
    const Case = struct {
        global: bool = true,
        invalid_project: bool = false,
        project: bool = true,
        env: ?[]const u8 = null,
        session: ?i64 = null,
        want: u64,
    };
    for ([_]Case{
        .{ .global = false, .project = false, .want = 8100 },
        .{ .project = false, .want = 7200 },
        .{ .want = 6300 },
        .{ .env = " 5400 ", .want = 5400 },
        .{ .env = "0", .want = 0 },
        .{ .env = "  ", .want = 6300 },
        .{ .env = "-1", .want = 6300 },
        .{ .env = "8.2", .want = 6300 },
        .{ .env = "1e22", .want = 6300 },
        .{ .invalid_project = true, .want = 7200 },
        .{ .invalid_project = true, .env = "-1", .want = 7200 },
        .{ .env = "5400", .session = -1, .want = 5400 },
        .{ .env = "0", .session = -1, .want = 0 },
        .{ .env = "0", .session = 4500, .want = 4500 },
        .{ .env = "5400", .session = 0, .want = 0 },
    }) |case| {
        var rel: Rel = undefined;
        try seed(a, &rel, "limits", branch_jsonl);
        defer a.free(rel.dir);
        defer rel.tmp.cleanup();
        const dir = rel.tmp.dir;
        if (case.global) {
            try dir.createDirPath(iog.get(), bh.config_dir);
            try dir.writeFile(iog.get(), .{ .sub_path = bh.config_dir ++ "/" ++ bh.config_file, .data = "{\"providerIdleTimeoutMs\":7200}" });
        }
        if (case.project) {
            try dir.createDirPath(iog.get(), ".pi");
            try dir.writeFile(iog.get(), .{ .sub_path = ".pi/" ++ bh.config_file, .data = if (case.invalid_project) "{\"providerIdleTimeoutMs\":-1}" else "{\"providerIdleTimeoutMs\":6300}" });
        }
        var fs = try core.session.fs_store.Store.init(.{ .alloc = a, .dir = try dir.openDir(iog.get(), ".", .{}) });
        defer fs.deinit();
        var sid = try a.dupe(u8, "limits");
        defer a.free(sid);
        var source: @import("blackhole_settings_session.zig").Source = .{
            .alloc = a,
            .store = fs.sessionStore(),
            .dir_path = rel.dir,
            .sid = &sid,
        };
        defer source.deinit();
        if (case.session) |timeout| {
            var config: std.json.ObjectMap = .empty;
            defer config.deinit(a);
            try config.put(a, "providerIdleTimeoutMs", .{ .integer = timeout });
            try source.save(config);
            try fs.flushAll();
        }
        var env = std.process.Environ.Map.init(a);
        defer env.deinit();
        if (case.env) |text| try env.put("PI_BLACKHOLE_PROVIDER_IDLE_TIMEOUT_MS", text);
        const rounds = [_][]const api.Event{&.{.{ .err = "end of probe" }}};
        var script = Script{ .rounds = &rounds };
        defer script.deinit();
        const before = net.read_idle_ms;
        var ar = args(fs.sessionStore(), rel.dir, sid, &script.provider);
        ar.force = .observer;
        ar.env = &env;
        ar.http_idle_timeout_ms = 8100;
        var out = try live.afterTurn(a, ar);
        defer out.deinit(a);
        try std.testing.expectEqual(@as(usize, 1), script.calls);
        try std.testing.expectEqual(case.want, script.seen_idle_ms.?);
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const tmp = arena.allocator();
        const root = try iog.realpathAlloc(tmp, dir, ".");
        const paths = settings.Paths{
            .global_dir = try std.fs.path.join(tmp, &.{ root, bh.config_dir }),
            .project_dir = try std.fs.path.join(tmp, &.{ root, ".pi" }),
            .session = source.session(),
        };
        const inspection = try settings.inspect(tmp, paths, .{ .map = &env });
        const winner: ?settings.Layer = switch (case.want) {
            8100 => null,
            7200 => .global,
            6300 => .project,
            5400 => .env,
            4500 => .session,
            0 => if (case.session == 0) .session else .env,
            else => return error.BadFixture,
        };
        try std.testing.expect(inspection.effectiveWinner(settings.idle_key) == winner);
        if (std.mem.eql(u8, case.env orelse "", "1e22")) {
            try std.testing.expect(inspection.winner(settings.idle_key) == .env);
            try std.testing.expectEqual(@as(usize, 1), inspection.env_keys.len);
            try std.testing.expectEqualStrings(settings.idle_key, inspection.env_keys[0]);
        }
        if (case.invalid_project) try std.testing.expect(inspection.winner(settings.idle_key) == .project);
        if (case.session == -1) try std.testing.expect(inspection.winner(settings.idle_key) == .session);
        const values = try settings.layerValues(tmp, paths, .{ .map = &env }, .session);
        try std.testing.expectEqual(case.want, settings.idleMillis(values.get(settings.idle_key)) orelse 8100);
        try std.testing.expectEqual(before, net.read_idle_ms);
        try std.testing.expectEqual(@as(usize, 0), out.ledger_appends);
    }
}

test "PZZ idle setting distinguishes inherited, zero and explicit timeouts" {
    for ([_][]const u8{ "{}", "{\"providerIdleTimeoutMs\":0}", "{\"providerIdleTimeoutMs\":150}", "{\"providerIdleTimeoutMs\":1.8446744073709552e19}" }, [_]u64{ 300000, 0, 150, 300000 }) |raw, expected| {
        var parsed = try bh.parseConfig(std.testing.allocator, raw);
        defer parsed.deinit();
        try std.testing.expectEqual(expected, bh.resolvedIdleTimeoutMs(parsed.cfg, 300_000));
        const inherits = expected == 300_000;
        try std.testing.expectEqual(if (inherits) @as(u64, 333) else expected, bh.resolvedIdleTimeoutMs(parsed.cfg, 333));
        try std.testing.expectEqual(if (inherits) @as(u64, 0) else expected, bh.resolvedIdleTimeoutMs(parsed.cfg, 0));
    }
}

test "PZZ idle interrupts startup without a socket and disposes a late stream" {
    const previous = api.start_interrupt;
    const previous_progress = net.read_progress;
    const previous_idle = net.read_idle_ms;
    defer {
        api.start_interrupt = previous;
        net.read_progress = previous_progress;
        net.read_idle_ms = previous_idle;
    }
    var outer: api.AbortSlot = .{};
    var progress = std.atomic.Value(i64).init(42);
    api.start_interrupt.slot = &outer;
    net.read_progress = &progress;
    net.read_idle_ms = 9000;

    var late = Stall{ .poll_start = true };
    const turn = try adapterTurn(std.testing.allocator, &late, 60, null);
    try std.testing.expect(turn == .fail and late.closed and !late.sent);
    try std.testing.expect(api.start_interrupt.slot == &outer and api.start_interrupt.cancel == null);
    try std.testing.expect(net.read_progress == &progress and net.read_idle_ms == 9000);
}

const IdlePeer = struct {
    const Mode = enum { head, cancel, body, partial, disabled };
    server: std.Io.net.Server,
    mode: Mode,
    canceled: std.atomic.Value(bool) = .init(false),
    requested: bool = false,
    released: bool = false,

    fn isCanceled(ctx: ?*anyopaque) bool {
        const self: *IdlePeer = @ptrCast(@alignCast(ctx.?));
        return self.canceled.load(.acquire);
    }

    // Both the header and a single SSE line take longer than the idle
    // budget to arrive. Each individual read still makes progress.
    fn send(self: *IdlePeer, writer: *std.Io.Writer, bytes: []const u8) !void {
        if (self.mode == .partial) {
            for (bytes[0..6]) |byte| {
                try writer.writeByte(byte);
                try writer.flush();
                try std.Io.sleep(iog.get(), .fromMilliseconds(80), .awake);
            }
            try writer.writeAll(bytes[6..]);
        } else try writer.writeAll(bytes);
        try writer.flush();
    }

    fn serve(self: *IdlePeer) anyerror!void {
        const conn = try self.server.accept(iog.get());
        defer conn.close(iog.get());
        var rb: [8192]u8 = undefined;
        var reader = conn.reader(iog.get(), &rb);
        var len: usize = 0;
        while (true) {
            const line = try reader.interface.takeDelimiterInclusive('\n');
            if (std.ascii.startsWithIgnoreCase(line, "Content-Length:"))
                len = try std.fmt.parseInt(usize, std.mem.trim(u8, line[15..], " \r\n"), 10);
            if (std.mem.eql(u8, line, "\r\n")) break;
        }
        if (len == 0 or (try reader.interface.discardShort(len)) != len) return error.MissingRequest;
        self.requested = true;
        var wb: [512]u8 = undefined;
        var writer = conn.writer(iog.get(), &wb);
        const header = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n";
        if (self.mode == .body) try self.send(&writer.interface, header);
        if (self.mode == .cancel) {
            try std.Io.sleep(iog.get(), .fromMilliseconds(50), .awake);
            self.canceled.store(true, .release);
        }
        // A valid late reply bounds a broken reader, including on RED.
        if (self.mode != .partial)
            try std.Io.sleep(iog.get(), .fromMilliseconds(if (self.mode == .disabled) 350 else 1600), .awake);
        self.released = true;
        if (self.mode != .body) try self.send(&writer.interface, header);
        try self.send(&writer.interface, "data: {\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"ok\"}}]}\n\n" ++
            "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
            "data: [DONE]\n\n");
    }

    fn check(mode: Mode) !void {
        const a = std.testing.allocator;
        const addr = try iog.net.parseIp("127.0.0.1", 0);
        var peer = IdlePeer{ .server = try addr.listen(iog.get(), .{ .reuse_address = true }), .mode = mode };
        defer peer.server.deinit(iog.get());
        var buf: [64]u8 = undefined;
        const base = try std.fmt.bufPrint(&buf, "http://127.0.0.1:{d}/v1", .{peer.server.socket.address.getPort()});
        const compat = @import("../core/providers/openai_compat.zig");
        var client = try compat.Client.init(a, .{
            .dialect = .chat_completions,
            .base_url = base,
            .api_key = "loopback-only",
            .pi = .{ .id = "m", .provider = "sess", .base_url = base, .context_window = 32000, .max_tokens = 4096 },
        });
        defer client.deinit();
        var ad = prov.ProviderAdapter.init(a, &client.provider, "sess", "m");
        defer ad.deinit();
        ad.idle_timeout_ms = if (mode == .disabled or mode == .cancel) 0 else 250;
        if (mode == .cancel) ad.cancel = .{ .ctx = &peer, .is_canceled = isCanceled };

        var task = try std.Io.concurrent(iog.get(), serve, .{&peer});
        const result = firstTurn(&ad);
        task.cancel(iog.get()) catch |err| if (err != error.Canceled) return err;
        const turn = try result;
        try std.testing.expect(peer.requested);
        switch (mode) {
            .head, .body => {
                try std.testing.expect(turn == .fail and !peer.released);
                try std.testing.expectEqualStrings("provider idle timeout", turn.fail);
            },
            .cancel => try std.testing.expect(turn == .cancel and !peer.released),
            .partial, .disabled => {
                try std.testing.expect(turn == .text);
                try std.testing.expectEqualStrings("ok", turn.text);
            },
        }
        try std.testing.expect(net.read_progress == null and net.read_idle_ms == 0);
        try std.testing.expect(api.start_interrupt.slot == null and api.start_interrupt.cancel == null);
    }
};

test "PZZ idle interrupts a silent Blackhole header wait on loopback" {
    try IdlePeer.check(.head);
}

test "PZZ idle cancellation wakes a Blackhole header wait with the timer disabled" {
    try IdlePeer.check(.cancel);
}

test "PZZ idle carries the Blackhole watch from headers to the response body" {
    try IdlePeer.check(.body);
}

test "PZZ idle accepts partial Blackhole headers and SSE lines and honors zero" {
    try IdlePeer.check(.partial);
    try IdlePeer.check(.disabled);
}

test "PZZ-10 a Blackhole request that leaves slowly keeps its idle budget for the answer" {
    const slow = @import("../core/providers/send_idle_test.zig");
    const compat = @import("../core/providers/openai_compat.zig");
    const a = std.testing.allocator;
    var peer = try slow.SlowPeer.init(.slow);
    defer peer.listen.deinit();
    var buf: [64]u8 = undefined;
    const base = try std.fmt.bufPrint(&buf, "http://127.0.0.1:{d}/v1", .{peer.listen.port()});
    var client = try compat.Client.init(a, .{
        .dialect = .chat_completions,
        .base_url = base,
        .api_key = "loopback-only",
        .pi = .{ .id = "m", .provider = "sess", .base_url = base, .context_window = 32000, .max_tokens = 4096 },
    });
    defer client.deinit();
    var ad = prov.ProviderAdapter.init(a, &client.provider, "sess", "m");
    defer ad.deinit();
    ad.idle_timeout_ms = slow.idle_ms;
    const user = try a.alloc(u8, slow.body_bytes);
    defer a.free(user);
    @memset(user, 'u');
    const start = net.awakeMs();
    const thread = try std.Thread.spawn(.{}, slow.SlowPeer.run, .{&peer});
    const result = turnOf(&ad, user);
    peer.done.set(iog.get());
    thread.join();
    const turn = try result;
    if (turn == .fail) std.debug.print("Blackhole turn failed: {s}\n", .{turn.fail});
    try std.testing.expect(turn == .text);
    try std.testing.expectEqualStrings("UPLOAD_DONE", turn.text);
    try std.testing.expectEqual(peer.want, peer.got);
    try std.testing.expect(net.awakeMs() - start > 2 * slow.idle_ms);
}
