//! P17 final-review REDs (frozen before the fix). Filter: `P17 review final`.
//!
//! 1. Worker thinking level: pi-blackhole 0.5.3 `stageThinkingLevel`
//!    (`src/om/consolidation.ts:365-372`) resolves
//!    `findCandidateConfig(model) ?? stageModelConfig(stage)` -> `.thinking`,
//!    then `config.model?.thinking`, then `"low"`; the agents pass it as
//!    `reasoning` unless it is `"off"` (`src/om/agents/observer/agent.ts:258,271`).
//!    Native level -> Opts is `src/core/loop.zig` `thinkingLevelOpts` (low 4096,
//!    high 32768, off -> .off/0).
//! 2. `/blackhole-memory` token sums: `tokenSum` (`src/commands/memory.ts:80-82`)
//!    adds `tokenCount`s, any finite number >= 0 (`src/om/ledger/types.ts:91-93`);
//!    native counts are i64, so summing must not trap.
const std = @import("std");
const iog = @import("iog");
const bh = @import("../app/blackhole.zig");
const loop = bh.loop;
const api = @import("../core/providers/api.zig");
const adapter_mod = @import("../app/blackhole_provider.zig");

const one_obs = "{\"observations\":[{\"content\":\"x\",\"relevance\":\"low\",\"sourceEntryIds\":[\"e0\"]}]}";

fn msgs(comptime n: usize, tokens: u64) [n]loop.Entry {
    var out: [n]loop.Entry = undefined;
    inline for (&out, 0..) |*e, i| e.* = .{ .id = std.fmt.comptimePrint("e{d}", .{i}), .tokens = tokens, .kind = .message };
    return out;
}

/// Scripted `api.Provider` recording the first request's model and opts.
const OptsProvider = struct {
    provider: api.Provider = .{ .vt = &vt },
    stream: api.Stream = .{ .vt = &svt },
    round: usize = 0,
    ev: usize = 0,
    starts: usize = 0,
    first_model: [64]u8 = undefined,
    first_model_len: usize = 0,
    first_opts: api.Opts = .{},

    const vt = api.Provider.Bind(OptsProvider, start).vt;
    const svt = api.Stream.Bind(OptsProvider, nextEv, noop).vt;
    const r1 = [_]api.Event{
        .{ .tool_call = .{ .id = "c1", .name = "record_observations", .args = one_obs } },
        .{ .stop = .{ .reason = .tool } },
    };
    const r2 = [_]api.Event{ .{ .text = "done" }, .{ .stop = .{ .reason = .done } } };
    const rounds = [_][]const api.Event{ &r1, &r2 };

    fn start(self: *OptsProvider, req: api.Request) anyerror!*api.Stream {
        if (self.round >= rounds.len) return error.ScriptExhausted;
        if (self.starts == 0) {
            if (req.model.len > self.first_model.len) return error.ModelNameTooLong;
            @memcpy(self.first_model[0..req.model.len], req.model);
            self.first_model_len = req.model.len;
            self.first_opts = req.opts;
        }
        self.starts += 1;
        self.ev = 0;
        return &self.stream;
    }
    fn nextEv(self: *OptsProvider) anyerror!?api.Event {
        const evs = rounds[self.round];
        if (self.ev >= evs.len) {
            self.round += 1;
            return null;
        }
        self.ev += 1;
        return evs[self.ev - 1];
    }
    fn noop(_: *OptsProvider) void {}
};

fn runObserver(c: bh.Config, sp: *OptsProvider) !void {
    const a = std.testing.allocator;
    var ad = adapter_mod.ProviderAdapter.init(a, &sp.provider, "sess", "sess-model");
    defer ad.deinit();
    var out = try loop.run(a, .{ .config = c, .entries = &msgs(9, 2000), .transport = ad.transport(), .only_stage = .observer });
    defer out.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), out.ledger_appends);
}

test "P17 review final thinking: no level configured defaults to low" {
    var sp = OptsProvider{};
    var c: bh.Config = .{};
    c.session_fallback = true;
    try runObserver(c, &sp);
    try std.testing.expectEqualStrings("sess-model", sp.first_model[0..sp.first_model_len]);
    try std.testing.expectEqual(api.ThinkingMode.budget, sp.first_opts.thinking);
    try std.testing.expectEqual(@as(u32, 4096), sp.first_opts.thinking_budget);
}

test "P17 review final thinking: stage model without level inherits config.model thinking" {
    var sp = OptsProvider{};
    var c: bh.Config = .{};
    c.observer_model = .{ .provider = "p", .id = "obs" };
    c.model = .{ .provider = "p", .id = "shared", .thinking = "high" };
    try runObserver(c, &sp);
    try std.testing.expectEqualStrings("obs", sp.first_model[0..sp.first_model_len]);
    try std.testing.expectEqual(api.ThinkingMode.budget, sp.first_opts.thinking);
    try std.testing.expectEqual(@as(u32, 32768), sp.first_opts.thinking_budget);
}

test "P17 review final thinking: stage model level wins and off disables reasoning" {
    var sp = OptsProvider{};
    var c: bh.Config = .{};
    c.observer_model = .{ .provider = "p", .id = "obs", .thinking = "off" };
    c.model = .{ .provider = "p", .id = "shared", .thinking = "high" };
    try runObserver(c, &sp);
    try std.testing.expectEqual(api.ThinkingMode.off, sp.first_opts.thinking);
    try std.testing.expectEqual(@as(u32, 0), sp.first_opts.thinking_budget);
}

test "P17 review final thinking: session fallback uses the stage model level" {
    // `findCandidateConfig` misses the session model, so `stageModelConfig` applies.
    var sp = OptsProvider{};
    var c: bh.Config = .{};
    c.session_fallback = true;
    c.observer_fallback_models = &.{};
    c.model = null;
    try runObserver(c, &sp);
    try std.testing.expectEqual(@as(u32, 4096), sp.first_opts.thinking_budget);
}

const session_header = "{\"type\":\"session\",\"version\":3,\"id\":\"s1\",\"timestamp\":\"2026-11-03T09:00:00.000Z\",\"cwd\":\"/work\"}\n";

test "P17 review final memory status sums huge token counts without trapping" {
    const a = std.testing.allocator;
    const big = "9223372036854775807";
    const body = "{\"type\":\"custom\",\"id\":\"m1\",\"parentId\":null,\"timestamp\":\"2026-11-03T10:10:00.000Z\",\"customType\":\"om.observations.recorded\",\"data\":{\"observations\":[" ++
        "{\"id\":\"a00000000001\",\"content\":\"one\",\"timestamp\":\"2026-11-03 10:10\",\"relevance\":\"high\",\"sourceEntryIds\":[\"e0\"],\"tokenCount\":" ++ big ++ "}," ++
        "{\"id\":\"a00000000002\",\"content\":\"two\",\"timestamp\":\"2026-11-03 10:10\",\"relevance\":\"high\",\"sourceEntryIds\":[\"e0\"],\"tokenCount\":" ++ big ++ "}," ++
        "{\"id\":\"a00000000003\",\"content\":\"three\",\"timestamp\":\"2026-11-03 10:10\",\"relevance\":\"high\",\"sourceEntryIds\":[\"e0\"],\"tokenCount\":" ++ big ++ "}" ++
        "],\"coversUpToId\":\"e0\"}}\n" ++
        "{\"type\":\"custom\",\"id\":\"m2\",\"parentId\":null,\"timestamp\":\"2026-11-03T10:11:00.000Z\",\"customType\":\"om.reflections.recorded\",\"data\":{\"reflections\":[" ++
        "{\"id\":\"b00000000001\",\"content\":\"r1\",\"supportingObservationIds\":[\"a00000000001\"],\"tokenCount\":" ++ big ++ "}," ++
        "{\"id\":\"b00000000002\",\"content\":\"r2\",\"supportingObservationIds\":[\"a00000000001\"],\"tokenCount\":" ++ big ++ "}," ++
        "{\"id\":\"b00000000003\",\"content\":\"r3\",\"supportingObservationIds\":[\"a00000000001\"],\"tokenCount\":" ++ big ++ "}" ++
        "],\"coversUpToId\":\"e0\"}}\n";
    // Compaction pools (`omContent`): pool caps at the maximum the config accepts.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const user = "{\"type\":\"message\",\"id\":\"e0\",\"parentId\":null,\"timestamp\":\"2026-11-03T10:00:00.000Z\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"hello\"}]}}\n" ++
            "{\"type\":\"message\",\"id\":\"e1\",\"parentId\":null,\"timestamp\":\"2026-11-03T10:01:00.000Z\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"again\"}]}}\n";
        try iog.writeFile(tmp.dir, "s1.jsonl", session_header ++ user ++ body);
        var cfg: bh.Config = .{};
        cfg.observations_pool_max_tokens = std.math.maxInt(u64);
        cfg.reflections_pool_max_tokens = std.math.maxInt(u64);
        const stats = try bh.compactSession(a, tmp.dir, "s1", 1_760_000_000_000, &cfg, null);
        if (stats) |s| a.free(s);
    }
    const env: bh.Env = .{ .alloc = a, .session_bytes = session_header ++ body };
    const status = try bh.run(env, "blackhole-memory", "status");
    defer a.free(status);
    try std.testing.expect(std.mem.indexOf(u8, status, "Observations: 3 recorded / 0 dropped / 3 visible") != null);
    try std.testing.expect(std.mem.indexOf(u8, status, "Reflections:  3 recorded / 3 visible") != null);
}
