//! P17 final-review lesser REDs (tests only, frozen before the fix).
//! Filter: `P17 review lesser`. Pin: pi-blackhole 0.5.3.
//!
//! 1. Threshold knobs: `compactThresholdTokens` (`src/om/model-budget.ts:95-120`)
//!    honours compactAfterTokens > compactAfterRatio > compactReserveTokens >
//!    preset (built-ins overlaid by `compactAfterPresets`); the legacy scaffold
//!    81_000 is dropped (`src/core/unified-config.ts:315,478-499`); `passive`
//!    migrates to memory=false (`:548,636-666`). Display: `compactThresholdSuffix`
//!    (`src/commands/memory.ts:62-78`) with `toLocaleString` grouping.
//! 2. `readSessionState` (`src/om/pending.ts:123-134`): corrupt or invalid
//!    pending file reads as the default (empty) state.
//! 3. `truncateRecordContent` (`src/om/serialize.ts:107-114`): 10_000 UTF-16
//!    units, dropped = length - 10_000.
//! 4. `MAX_STAGE_ATTEMPTS = 10` (`src/om/consolidation.ts:86`, loop `:741`).
//! 5. Cleanup (`src/om/cleanup.ts`, `src/commands/cleanup.ts:267-288`): only
//!    pending files whose id is absent from session JSONL headers are orphaned;
//!    without a TUI they are listed, never deleted.
const std = @import("std");
const iog = @import("iog");
const bh = @import("../app/blackhole.zig");
const loop = bh.loop;
const records = @import("../app/blackhole_loop_records.zig");

fn threshold(json: []const u8, window: u64) !u64 {
    var parsed = try bh.parseConfig(std.testing.allocator, json);
    defer parsed.deinit();
    return bh.compactThresholdTokens(&parsed.cfg, window);
}

fn defaultAt(window: u64) u64 {
    return @max(1, @as(u64, @intFromFloat(@as(f64, @floatFromInt(window)) * bh.presetRatioForWindow(window))));
}

test "P17 review lesser threshold: compactAfterTokens wins" {
    try std.testing.expectEqual(@as(u64, 50_000), try threshold("{\"compactAfterTokens\":50000,\"compactAfterRatio\":0.5}", 128_000));
}

test "P17 review lesser threshold: compactAfterRatio floors window times ratio" {
    try std.testing.expectEqual(@as(u64, 64_000), try threshold("{\"compactAfterRatio\":0.5,\"compactReserveTokens\":20000}", 128_000));
}

test "P17 review lesser threshold: compactReserveTokens keeps headroom" {
    try std.testing.expectEqual(@as(u64, 108_000), try threshold("{\"compactReserveTokens\":20000}", 128_000));
}

test "P17 review lesser threshold: user preset overlays built-ins" {
    const json = "{\"compactAfterPreset\":\"flat\",\"compactAfterPresets\":{\"flat\":[{\"window\":1000,\"ratio\":0.5},{\"window\":0,\"ratio\":0.9}]}}";
    try std.testing.expectEqual(@as(u64, 64_000), try threshold(json, 128_000));
}

test "P17 review lesser threshold: unknown preset and legacy 81000 use the default curve (expected PASS for unknown)" {
    try std.testing.expectEqual(defaultAt(128_000), try threshold("{\"compactAfterPreset\":\"nope\"}", 128_000));
    try std.testing.expectEqual(defaultAt(128_000), try threshold("{\"compactAfterTokens\":81000}", 128_000));
}

test "P17 review lesser config: passive migrates to memory off" {
    var parsed = try bh.parseConfig(std.testing.allocator, "{\"passive\":true}");
    defer parsed.deinit();
    try std.testing.expect(!parsed.cfg.memory);
}

test "P17 review lesser status: fixed threshold has no suffix and grouped digits" {
    const a = std.testing.allocator;
    var parsed = try bh.parseConfig(a, "{\"compactAfterTokens\":50000}");
    defer parsed.deinit();
    const env: bh.Env = .{ .alloc = a, .config = parsed.cfg };
    const status = try bh.run(env, "blackhole-memory", "status");
    defer a.free(status);
    try std.testing.expect(std.mem.indexOf(u8, status, "tokens (triggers at 50,000)\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, status, "Observer:       ~0 tokens (triggers at 15,000)") != null);
}

test "P17 review lesser status: ratio suffix" {
    const a = std.testing.allocator;
    var parsed = try bh.parseConfig(a, "{\"compactAfterRatio\":0.5}");
    defer parsed.deinit();
    const env: bh.Env = .{ .alloc = a, .config = parsed.cfg };
    const status = try bh.run(env, "blackhole-memory", "status");
    defer a.free(status);
    try std.testing.expect(std.mem.indexOf(u8, status, "(triggers at 64,000 · 50% of 128,000-token window)") != null);
}

fn pendingCase(raw: []const u8) !void {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "pi-blackhole");
    try iog.writeFile(tmp.dir, "pi-blackhole/s1-pending.json", raw);
    const agent = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(agent);
    const got = try bh.readPending(a, agent, "s1");
    if (got) |p| {
        defer p.deinit(a);
        try std.testing.expect(p.isEmpty());
    }
}

test "P17 review lesser pending: corrupt JSON reads as empty" {
    try pendingCase("{not json");
}

test "P17 review lesser pending: invalid shape reads as empty" {
    try pendingCase("{\"observation\":5}");
}

test "P17 review lesser truncation counts UTF-16 units" {
    const a = std.testing.allocator;
    const e = "\xc3\xa9"; // U+00E9: 2 bytes, 1 UTF-16 unit
    const short = try a.alloc(u8, 9_000 * 2);
    defer a.free(short);
    for (0..9_000) |i| @memcpy(short[i * 2 ..][0..2], e);
    const kept = try records.truncateRecordContent(a, short);
    try std.testing.expectEqual(short.ptr, kept.ptr);

    const long = try a.alloc(u8, 10_001 * 2);
    defer a.free(long);
    for (0..10_001) |i| @memcpy(long[i * 2 ..][0..2], e);
    const cut = try records.truncateRecordContent(a, long);
    defer if (cut.ptr != long.ptr) a.free(cut);
    try std.testing.expect(std.mem.endsWith(u8, cut, " … [truncated 1 chars]"));
    try std.testing.expectEqual(@as(usize, 20_000), cut.len - " … [truncated 1 chars]".len);
}

const Counter = struct {
    inner: *loop.FakeModel,
    begins: usize = 0,
    fn begin(ctx: *anyopaque, _: loop.Request) anyerror!void {
        const self: *Counter = @ptrCast(@alignCast(ctx));
        self.begins += 1;
    }
    fn next(ctx: *anyopaque, alloc: std.mem.Allocator, r: ?[]const u8) anyerror!loop.Turn {
        const self: *Counter = @ptrCast(@alignCast(ctx));
        const t = self.inner.transport();
        return t.next(t.ctx, alloc, r);
    }
    fn gen(ctx: *anyopaque) u64 {
        const self: *Counter = @ptrCast(@alignCast(ctx));
        const t = self.inner.transport();
        return t.generation(t.ctx);
    }
    fn transport(self: *Counter) loop.Transport {
        return .{ .ctx = self, .begin = begin, .next = next, .generation = gen };
    }
};

fn msgs(comptime n: usize, tokens: u64) [n]loop.Entry {
    var out: [n]loop.Entry = undefined;
    inline for (&out, 0..) |*e, i| e.* = .{ .id = std.fmt.comptimePrint("e{d}", .{i}), .tokens = tokens, .kind = .message };
    return out;
}

test "P17 review lesser stage attempts stop at MAX_STAGE_ATTEMPTS" {
    const a = std.testing.allocator;
    var fm = loop.FakeModel{ .script = &.{.{ .fail = "boom" }}, .repeat_last = true };
    var counter = Counter{ .inner = &fm };
    var fbs: [12]bh.WorkerModel = undefined;
    const ids = [_][]const u8{ "f0", "f1", "f2", "f3", "f4", "f5", "f6", "f7", "f8", "f9", "f10", "f11" };
    for (&fbs, ids) |*m, id| m.* = .{ .provider = "p", .id = id };
    var c: bh.Config = .{};
    c.observer_model = .{ .provider = "p", .id = "own" };
    c.observer_fallback_models = &fbs;
    var out = try loop.run(a, .{ .config = c, .entries = &msgs(9, 2000), .transport = counter.transport(), .only_stage = .observer });
    defer out.deinit(a);
    try std.testing.expectEqual(@as(usize, 10), counter.begins);
}

const live_header = "{\"type\":\"session\",\"version\":3,\"id\":\"s1\",\"timestamp\":\"2026-11-03T09:00:00.000Z\",\"cwd\":\"/work\"}\n";

test "P17 review lesser cleanup lists only orphans and deletes nothing without a TUI" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "pi-blackhole");
    try iog.makePath(tmp.dir, "sessions/proj");
    try iog.writeFile(tmp.dir, "sessions/proj/live.jsonl", live_header);
    try iog.writeFile(tmp.dir, "pi-blackhole/s1-pending.json", "{}");
    try iog.writeFile(tmp.dir, "pi-blackhole/orphan22-pending.json", "{}");
    const agent = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(agent);
    const env: bh.Env = .{ .alloc = a, .agent_dir = agent };
    const text = try bh.run(env, "blackhole", "cleanup");
    defer a.free(text);
    try std.testing.expect(std.mem.startsWith(u8, text, "Orphaned pending files: 1 ("));
    try std.testing.expect(std.mem.indexOf(u8, text, "  orphan22… pending  ") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "s1…") == null);
    try std.testing.expect(std.mem.endsWith(u8, text, "Use /blackhole cleanup in TUI mode to delete these files."));
    try iog.access(tmp.dir, "pi-blackhole/s1-pending.json");
    try iog.access(tmp.dir, "pi-blackhole/orphan22-pending.json");
}

test "P17 review lesser cleanup with no orphans" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "pi-blackhole");
    try iog.makePath(tmp.dir, "sessions");
    try iog.writeFile(tmp.dir, "sessions/live.jsonl", live_header);
    try iog.writeFile(tmp.dir, "pi-blackhole/s1-pending.json", "{}");
    const agent = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(agent);
    const env: bh.Env = .{ .alloc = a, .agent_dir = agent };
    const text = try bh.run(env, "blackhole", "cleanup");
    defer a.free(text);
    try std.testing.expectEqualStrings("pi-blackhole: No orphaned pending files found.", text);
    try iog.access(tmp.dir, "pi-blackhole/s1-pending.json");
}
