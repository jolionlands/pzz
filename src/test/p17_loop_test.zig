//! P17 RED regression tests: the observer -> reflector -> dropper loop of
//! pi-blackhole 0.5.3 (`src/om/consolidation.ts`, `agents/*`), on a scripted
//! fake model. No real provider is called. These tests are written BEFORE the
//! loop exists: they reference `bh.loop`, the native API this lane must add in
//! `src/app/blackhole_loop.zig` (re-exported as `bh.loop`). Filter: `P17 loop`.
//!
//! Required API (the contract the tests pin):
//!   loop.Entry{ .id, .tokens, .kind = .message|.om_custom|.summary }
//!   loop.Cursors{ .observer, .reflector, .dropper : ?[]const u8 entry ids }
//!   loop.anyStageDue(cfg, entries, cursors, pool_tokens) loop.Due{observer,reflector,dropper}
//!   loop.FakeModel{ .script = []const Step } with Step = .tool_call(json) | .text | .fail(msg) | .cancel
//!   loop.run(alloc, Options) !Outcome with .trace (events), .ledger (appended entries),
//!       .pending_written, .cursors, .notices
const std = @import("std");
const OhSnap = @import("ohsnap");
const bh = @import("../app/blackhole.zig");
const loop = bh.loop;

const oh = OhSnap{};

fn cfg() bh.Config {
    return .{}; // defaults: observe 15000, reflect 25000, dropper fullness 0.1
}

fn msgs(comptime n: usize, tokens: u64) [n]loop.Entry {
    var out: [n]loop.Entry = undefined;
    inline for (&out, 0..) |*e, i| e.* = .{ .id = std.fmt.comptimePrint("e{d}", .{i}), .tokens = tokens, .kind = .message };
    return out;
}

test "P17 loop observer due only at observeAfterTokens past the cursor" {
    const below = msgs(7, 2000); // 14000
    const at = msgs(8, 2000); // 16000
    const c = cfg();
    const Snap = struct { below: bool, at: bool, cursor_resets: bool };
    const d_below = loop.anyStageDue(&c, &below, .{}, 0);
    const d_at = loop.anyStageDue(&c, &at, .{}, 0);
    const d_cur = loop.anyStageDue(&c, &at, .{ .observer = "e6" }, 0); // only e7 after cursor
    try oh.snap(@src(),
        \\test.p17_loop_test.test.P17 loop observer due only at observeAfterTokens past the cursor.Snap
        \\  .below: bool = false
        \\  .at: bool = true
        \\  .cursor_resets: bool = false
    ).expectEqual(Snap{ .below = d_below.observer, .at = d_at.observer, .cursor_resets = d_cur.observer });
}

test "P17 loop reflector needs reflectAfterTokens and a new observation batch" {
    const c = cfg();
    var entries: [3]loop.Entry = .{
        .{ .id = "e0", .tokens = 30000, .kind = .message },
        .{ .id = "m1", .tokens = 500, .kind = .om_custom },
        .{ .id = "e2", .tokens = 100, .kind = .message },
    };
    const with_batch = loop.anyStageDue(&c, &entries, .{ .observer = "m1" }, 0);
    const no_batch = loop.anyStageDue(&c, &entries, .{ .observer = "m1", .reflector = "m1" }, 0);
    try std.testing.expect(with_batch.reflector);
    try std.testing.expect(!no_batch.reflector);
}

test "P17 loop dropper due on pool pressure, not while observer or reflector due" {
    const c = cfg();
    const calm = msgs(1, 10);
    // consolidation.ts:289-292: pressure is pool >= dropperPressureThreshold * reflectorInputMaxTokens.
    const pressure: u64 = @intFromFloat(c.dropper_pressure_threshold * @as(f64, @floatFromInt(c.reflector_input_max_tokens)));
    const pressured = loop.anyStageDue(&c, &calm, .{}, pressure);
    try std.testing.expect(pressured.dropper);
    const below = loop.anyStageDue(&c, &calm, .{}, pressure - 1);
    try std.testing.expect(!below.dropper);
    const busy = msgs(9, 2000);
    const both = loop.anyStageDue(&c, &busy, .{}, pressure);
    try std.testing.expect(both.observer);
    try std.testing.expect(!both.dropper);
}

test "P17 loop capSourceEntries keeps newest first and one oversized newest" {
    const a = std.testing.allocator;
    const entries = [_]loop.Entry{
        .{ .id = "a", .tokens = 10, .kind = .message },
        .{ .id = "b", .tokens = 10, .kind = .message },
        .{ .id = "c", .tokens = 999, .kind = .message },
    };
    const kept = try loop.capSourceEntriesToTokens(a, &entries, 50);
    defer a.free(kept);
    try std.testing.expectEqual(@as(usize, 1), kept.len);
    try std.testing.expectEqualStrings("c", kept[0].id);
}

test "P17 loop deterministic trace: observer then reflector then dropper" {
    const a = std.testing.allocator;
    var model = loop.FakeModel{ .script = &.{
        .{ .tool_call = "{\"observations\":[{\"content\":\"user wants the loop\",\"relevance\":\"high\",\"sourceEntryIds\":[\"e0\",\"bogus\"]}]}" },
        .{ .text = "done" },
        .{ .tool_call = "{\"reflections\":[{\"content\":\"loop requested\",\"supportingObservationIds\":[\"bogus\"]}]}" },
        .{ .text = "done" },
    } };
    var out = try loop.run(a, .{ .config = cfg(), .entries = &msgs(9, 2000), .model = &model, .force_all_stages = true });
    defer out.deinit(a);
    // Hallucinated source ids are filtered, not fatal; an unknown supporting id
    // rejects the reflection (nothing recorded); the dropper skips (pool near empty).
    try std.testing.expectEqualStrings(
        "observer.start observer.record(1) observer.end reflector.start reflector.record(0) reflector.end",
        out.trace,
    );
    try std.testing.expectEqual(@as(usize, 1), out.ledger_appends);
    try std.testing.expectEqual(loop.CursorState.skipped, out.dropper_cursor_state);
    try std.testing.expectEqual(@as(usize, 0), model.calls_remaining());
}

test "P17 loop reflector records a reflection citing a real observation id" {
    const a = std.testing.allocator;
    var hid: [12]u8 = undefined;
    const oid = loop.records.hashId(&hid, "user wants the loop");
    const refl = try std.fmt.allocPrint(a, "{{\"reflections\":[{{\"content\":\"loop requested\",\"supportingObservationIds\":[\"{s}\"]}}]}}", .{oid});
    defer a.free(refl);
    var model = loop.FakeModel{ .script = &.{
        .{ .tool_call = "{\"observations\":[{\"content\":\"user wants the loop\",\"relevance\":\"high\",\"sourceEntryIds\":[\"e0\"]}]}" },
        .{ .text = "done" },
        .{ .tool_call = refl },
        .{ .text = "done" },
    } };
    var out = try loop.run(a, .{ .config = cfg(), .entries = &msgs(9, 2000), .model = &model, .force_all_stages = true });
    defer out.deinit(a);
    try std.testing.expectEqual(@as(usize, 2), out.ledger_appends);
    try std.testing.expect(std.mem.indexOf(u8, out.trace, "reflector.record(1)") != null);
}

test "P17 loop observer failure falls back to next model, no append from failed attempt" {
    const a = std.testing.allocator;
    var model = loop.FakeModel{ .script = &.{
        .{ .fail = "429 rate limit" },
        .{ .tool_call = "{\"observations\":[{\"content\":\"x\",\"relevance\":\"low\",\"sourceEntryIds\":[\"e0\"]}]}" },
        .{ .text = "ok" },
    } };
    var c = cfg();
    c.observer_model = .{ .provider = "p", .id = "m1" };
    c.model = .{ .provider = "p", .id = "m2" };
    var out = try loop.run(a, .{ .config = c, .entries = &msgs(9, 2000), .model = &model, .only_stage = .observer });
    defer out.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), out.ledger_appends);
    try std.testing.expect(std.mem.indexOf(u8, out.trace, "observer.retry") != null);
}

test "P17 loop all attempts failing records error cursor and appends nothing" {
    const a = std.testing.allocator;
    var model = loop.FakeModel{ .script = &.{.{ .fail = "boom" }}, .repeat_last = true };
    var out = try loop.run(a, .{ .config = cfg(), .entries = &msgs(9, 2000), .model = &model, .only_stage = .observer });
    defer out.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), out.ledger_appends);
    try std.testing.expectEqual(loop.CursorState.@"error", out.observer_cursor_state);
    try std.testing.expect(out.retry_gated); // 30s retry gate armed
}

test "P17 loop cancel mid-stage aborts without append or cursor advance" {
    const a = std.testing.allocator;
    var model = loop.FakeModel{ .script = &.{
        .{ .tool_call = "{\"observations\":[{\"content\":\"x\",\"relevance\":\"low\",\"sourceEntryIds\":[\"e0\"]}]}" },
        .cancel,
    } };
    var out = try loop.run(a, .{ .config = cfg(), .entries = &msgs(9, 2000), .model = &model, .only_stage = .observer });
    defer out.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), out.ledger_appends);
    try std.testing.expect(out.cancelled);
    try std.testing.expect(out.cursors.observer == null);
}

test "P17 loop stale generation after session restart never appends" {
    const a = std.testing.allocator;
    var model = loop.FakeModel{ .script = &.{
        .{ .tool_call = "{\"observations\":[{\"content\":\"x\",\"relevance\":\"low\",\"sourceEntryIds\":[\"e0\"]}]}" },
        .{ .text = "ok" },
    }, .on_call_restart_session = 1 };
    var out = try loop.run(a, .{ .config = cfg(), .entries = &msgs(9, 2000), .model = &model, .only_stage = .observer });
    defer out.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), out.ledger_appends); // PR #58 stale-append guard
}

test "P17 loop restart resumes from pending cursors and does not re-observe" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var model = loop.FakeModel{ .script = &.{
        .{ .tool_call = "{\"observations\":[{\"content\":\"x\",\"relevance\":\"low\",\"sourceEntryIds\":[\"e0\"]}]}" },
        .{ .text = "ok" },
    } };
    const entries = msgs(9, 2000);
    var first = try loop.run(a, .{ .config = cfg(), .entries = &entries, .model = &model, .only_stage = .observer, .state_dir = tmp.dir });
    first.deinit(a);
    var idle = loop.FakeModel{ .script = &.{} };
    var second = try loop.run(a, .{ .config = cfg(), .entries = &entries, .model = &idle, .only_stage = .observer, .state_dir = tmp.dir });
    defer second.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), second.model_calls); // cursor reloaded from pending file
}

test "P17 loop config memory=false and unavailable model make no call" {
    const a = std.testing.allocator;
    var c = cfg();
    c.memory = false;
    var model = loop.FakeModel{ .script = &.{} };
    var out = try loop.run(a, .{ .config = c, .entries = &msgs(9, 2000), .model = &model });
    defer out.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), out.model_calls);
}

const SinkProbe = struct {
    fail: bool = false,
    n: usize = 0,
    last_type: []const u8 = "",
    fn append(ctx: *anyopaque, custom_type: []const u8, _: []const u8) anyerror!void {
        const self: *SinkProbe = @ptrCast(@alignCast(ctx));
        if (self.fail) return error.SinkDown;
        self.n += 1;
        self.last_type = custom_type;
    }
    fn sink(self: *SinkProbe) loop.Sink {
        return .{ .ctx = self, .append = append };
    }
};

const one_obs = "{\"observations\":[{\"content\":\"x\",\"relevance\":\"low\",\"sourceEntryIds\":[\"e0\"]}]}";

test "P17 loop pending keeps validated records when the ledger sink fails, replays them next run" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const entries = msgs(9, 2000);
    const ad = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(ad);
    var model = loop.FakeModel{ .script = &.{ .{ .tool_call = one_obs }, .{ .text = "ok" } } };
    var down = SinkProbe{ .fail = true };
    try std.testing.expectError(error.SinkDown, loop.run(a, .{ .config = cfg(), .entries = &entries, .model = &model, .only_stage = .observer, .state_dir = tmp.dir, .agent_dir = ad, .session_id = "s1", .sink = down.sink() }));
    const pend = (try bh.readPending(a, ad, "s1")).?;
    defer pend.deinit(a);
    try std.testing.expect(pend.has_observation);
    var idle = loop.FakeModel{ .script = &.{} };
    var up = SinkProbe{};
    var out = try loop.run(a, .{ .config = cfg(), .entries = &entries, .model = &idle, .only_stage = .observer, .state_dir = tmp.dir, .agent_dir = ad, .session_id = "s1", .sink = up.sink() });
    defer out.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), out.replayed);
    try std.testing.expectEqual(@as(usize, 1), up.n);
    try std.testing.expectEqualStrings("om.observations.recorded", up.last_type);
    try std.testing.expectEqual(@as(usize, 0), out.model_calls);
    try std.testing.expectEqualStrings("e8", out.cursors.observer.?);
    // Replayed once: a third run neither replays nor re-observes.
    var third = try loop.run(a, .{ .config = cfg(), .entries = &entries, .model = &idle, .only_stage = .observer, .state_dir = tmp.dir, .agent_dir = ad, .session_id = "s1", .sink = up.sink() });
    defer third.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), third.replayed);
    try std.testing.expectEqual(@as(usize, 1), up.n);
}

const plug = @import("../core/tools/plugins/blackhole.zig");

fn pendingSetup(a: std.mem.Allocator, tmp: anytype) ![]u8 {
    const ad = try iog.realpathAlloc(a, tmp.dir, ".");
    errdefer a.free(ad);
    try iog.makePath(tmp.dir, "pi-blackhole");
    return ad;
}

// Superseded characterization (lesser2 green2): this test used to be
// "P17 loop corrupt pending file errors, no sink append, no model call". It
// expected `loop.run` to fail on a malformed `s1-pending.json`, with no sink
// append and both scripted model calls left unused. The pin does the
// opposite: `readPendingState`/`isPendingOMState` (`src/om/pending.ts:180-206`,
// plus the catch blocks around it) treat an unparsable or wrongly shaped
// pending file as the empty state, so a run goes ahead with nothing to
// replay. The old diagnostic is kept here on purpose, so the change of
// behavior can be traced.
test "P17 loop corrupt pending file reads as empty pending, nothing replayed" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ad = try pendingSetup(a, &tmp);
    defer a.free(ad);
    try iog.writeFile(tmp.dir, "pi-blackhole/s1-pending.json", "{garbage");
    var model = loop.FakeModel{ .script = &.{ .{ .tool_call = one_obs }, .{ .text = "ok" } } };
    var probe = SinkProbe{};
    var out = try loop.run(a, .{ .config = cfg(), .entries = &msgs(9, 2000), .model = &model, .only_stage = .observer, .state_dir = tmp.dir, .agent_dir = ad, .session_id = "s1", .sink = probe.sink() });
    defer out.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), out.replayed);
}

// `readSessionState` (pin `src/om/pending.ts:123-134`, `:180-206`) returns `{}`
// for corrupt JSON or a rejected shape, and the run goes on as normal: the
// observer calls the model, the batch is persisted (`writeSessionState`
// `:141-172` replaces the file and keeps the old one as the stale backup), and
// the ledger append then clears pending state (`clearPendingState`
// `:272-279`), stale copy included.
fn expectCorruptPendingRunsNormally(raw: []const u8) !void {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ad = try pendingSetup(a, &tmp);
    defer a.free(ad);
    try iog.writeFile(tmp.dir, "pi-blackhole/s1-pending.json", raw);
    var model = loop.FakeModel{ .script = &.{ .{ .tool_call = one_obs }, .{ .text = "ok" } } };
    var probe = SinkProbe{};
    var out = try loop.run(a, .{ .config = cfg(), .entries = &msgs(9, 2000), .model = &model, .only_stage = .observer, .state_dir = tmp.dir, .agent_dir = ad, .session_id = "s1", .sink = probe.sink() });
    defer out.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), out.replayed);
    try std.testing.expectEqual(@as(usize, 0), model.calls_remaining());
    try std.testing.expectEqual(@as(usize, 1), probe.n);
    try std.testing.expectEqualStrings("om.observations.recorded", probe.last_type);
    try std.testing.expectEqual(@as(usize, 1), out.ledger_appends);
    // The corrupt file was replaced, then cleared with its stale backup.
    try std.testing.expect((try bh.readPending(a, ad, "s1")) == null);
    try std.testing.expectError(error.FileNotFound, iog.openFile(tmp.dir, "pi-blackhole/s1-pending.json", .{}));
    try std.testing.expectError(error.FileNotFound, iog.openFile(tmp.dir, "pi-blackhole/s1-pending.stale.json", .{}));
}

test "P17 loop corrupt pending JSON runs normally: model called, ledger append, file replaced" {
    try expectCorruptPendingRunsNormally("{not json");
}

test "P17 loop wrong-shape pending runs normally: model called, ledger append, file replaced" {
    try expectCorruptPendingRunsNormally("{\"observation\":5}");
}

test "P17 loop cancel and stale generation leave no pending file and no cursor" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ad = try pendingSetup(a, &tmp);
    defer a.free(ad);
    var cancel = loop.FakeModel{ .script = &.{ .{ .tool_call = one_obs }, .cancel } };
    var p1 = SinkProbe{};
    var c1 = try loop.run(a, .{ .config = cfg(), .entries = &msgs(9, 2000), .model = &cancel, .only_stage = .observer, .state_dir = tmp.dir, .agent_dir = ad, .session_id = "s1", .sink = p1.sink() });
    defer c1.deinit(a);
    try std.testing.expect(c1.cancelled and c1.cursors.observer == null);
    try std.testing.expect((try bh.readPending(a, ad, "s1")) == null);
    var stale = loop.FakeModel{ .script = &.{ .{ .tool_call = one_obs }, .{ .text = "ok" } }, .on_call_restart_session = 1 };
    var c2 = try loop.run(a, .{ .config = cfg(), .entries = &msgs(9, 2000), .model = &stale, .only_stage = .observer, .state_dir = tmp.dir, .agent_dir = ad, .session_id = "s1", .sink = p1.sink() });
    defer c2.deinit(a);
    try std.testing.expect(c2.cursors.observer == null);
    try std.testing.expectEqual(@as(usize, 0), p1.n);
    try std.testing.expect((try bh.readPending(a, ad, "s1")) == null);
}

test "P17 loop sink failure keeps pending and the cursor unmoved" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ad = try pendingSetup(a, &tmp);
    defer a.free(ad);
    var model = loop.FakeModel{ .script = &.{ .{ .tool_call = one_obs }, .{ .text = "ok" } } };
    var down = SinkProbe{ .fail = true };
    try std.testing.expectError(error.SinkDown, loop.run(a, .{ .config = cfg(), .entries = &msgs(9, 2000), .model = &model, .only_stage = .observer, .state_dir = tmp.dir, .agent_dir = ad, .session_id = "s1", .sink = down.sink() }));
    const pend = (try bh.readPending(a, ad, "s1")).?;
    defer pend.deinit(a);
    try std.testing.expect(pend.has_observation);
    // Cursor unmoved: an idle-model run still replays (and does not skip) the batch.
    var idle = loop.FakeModel{ .script = &.{} };
    var up = SinkProbe{};
    var out = try loop.run(a, .{ .config = cfg(), .entries = &msgs(9, 2000), .model = &idle, .only_stage = .observer, .state_dir = tmp.dir, .agent_dir = ad, .session_id = "s1", .sink = up.sink() });
    defer out.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), out.replayed);
}

const DirBreaker = struct {
    dir: std.Io.Dir,
    n: usize = 0,
    fn append(ctx: *anyopaque, _: []const u8, _: []const u8) anyerror!void {
        const self: *DirBreaker = @ptrCast(@alignCast(ctx));
        self.n += 1;
        // A directory where the cursor file must go makes saveCursors fail.
        try iog.makePath(self.dir, loop.cursor_file);
    }
    fn sink(self: *DirBreaker) loop.Sink {
        return .{ .ctx = self, .append = append };
    }
};

test "P17 loop cursor-save failure propagates, then replay skips a ledger-present batch" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var state1 = std.testing.tmpDir(.{});
    defer state1.cleanup();
    const ad = try pendingSetup(a, &tmp);
    defer a.free(ad);
    var model = loop.FakeModel{ .script = &.{ .{ .tool_call = one_obs }, .{ .text = "ok" } } };
    var brk = DirBreaker{ .dir = state1.dir };
    const res = loop.run(a, .{ .config = cfg(), .entries = &msgs(9, 2000), .model = &model, .only_stage = .observer, .state_dir = state1.dir, .agent_dir = ad, .session_id = "s1", .sink = brk.sink() });
    if (res) |o| {
        var out = o;
        out.deinit(a);
        return error.TestExpectedError;
    } else |_| {}
    try std.testing.expectEqual(@as(usize, 1), brk.n);
    const pend = (try bh.readPending(a, ad, "s1")).?;
    pend.deinit(a);
    // Fresh cursor store; the ledger already holds the observation.
    var state2 = std.testing.tmpDir(.{});
    defer state2.cleanup();
    var hid: [12]u8 = undefined;
    const have = [_]plug.Observation{.{ .id = loop.records.hashId(&hid, "x"), .content = "x", .timestamp = "", .relevance = .low, .source_entry_ids = &.{"e0"}, .token_count = 0 }};
    var idle = loop.FakeModel{ .script = &.{} };
    var out = try loop.run(a, .{ .config = cfg(), .entries = &msgs(9, 2000), .model = &idle, .only_stage = .observer, .state_dir = state2.dir, .agent_dir = ad, .session_id = "s1", .sink = brk.sink(), .observations = &have });
    defer out.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), brk.n);
    try std.testing.expectEqualStrings("e8", out.cursors.observer.?);
    try std.testing.expect((try bh.readPending(a, ad, "s1")) == null);
}

/// Wraps a FakeModel and records the model key each conversation begins with.
const Rec = struct {
    inner: *loop.FakeModel,
    seen: [8]?[]const u8 = @splat(null),
    providers: [8]?[]const u8 = @splat(null),
    sess: [8]bool = @splat(false),
    n: usize = 0,
    fn begin(ctx: *anyopaque, req: loop.Request) anyerror!void {
        const self: *Rec = @ptrCast(@alignCast(ctx));
        if (self.n >= self.seen.len) return error.TooManyConversations;
        if (req.model) |m| {
            self.seen[self.n] = m.id;
            self.providers[self.n] = m.provider;
        } else self.sess[self.n] = true;
        self.n += 1;
    }
    fn next(ctx: *anyopaque, alloc: std.mem.Allocator, r: ?[]const u8) anyerror!loop.Turn {
        const self: *Rec = @ptrCast(@alignCast(ctx));
        const t = self.inner.transport();
        return t.next(t.ctx, alloc, r);
    }
    fn gen(ctx: *anyopaque) u64 {
        const self: *Rec = @ptrCast(@alignCast(ctx));
        const t = self.inner.transport();
        return t.generation(t.ctx);
    }
    fn transport(self: *Rec) loop.Transport {
        return .{ .ctx = self, .begin = begin, .next = next, .generation = gen };
    }
};

test "P17 loop model selection: own model, fallbacks, shared model, then session" {
    const a = std.testing.allocator;
    var fm = loop.FakeModel{ .script = &.{.{ .fail = "boom" }}, .repeat_last = true };
    var rec = Rec{ .inner = &fm };
    var fbs = [_]bh.WorkerModel{.{ .provider = "p", .id = "fb" }};
    var c = cfg();
    c.observer_model = .{ .provider = "p", .id = "own" };
    c.observer_fallback_models = &fbs;
    c.model = .{ .provider = "p", .id = "shared" };
    var out = try loop.run(a, .{ .config = c, .entries = &msgs(9, 2000), .transport = rec.transport(), .only_stage = .observer });
    defer out.deinit(a);
    try std.testing.expectEqual(@as(usize, 4), rec.n);
    try std.testing.expectEqualStrings("own", rec.seen[0].?);
    try std.testing.expectEqualStrings("fb", rec.seen[1].?);
    try std.testing.expectEqualStrings("shared", rec.seen[2].?);
    try std.testing.expect(rec.sess[3]);
    try std.testing.expectEqual(loop.CursorState.@"error", out.observer_cursor_state);
    try std.testing.expectEqual(@as(usize, 0), out.ledger_appends);
}

test "P17 loop no candidates (session fallback off, no models) makes no call and errors the stage" {
    const a = std.testing.allocator;
    var fm = loop.FakeModel{ .script = &.{.{ .text = "x" }} };
    var c = cfg();
    c.session_fallback = false;
    var out = try loop.run(a, .{ .config = c, .entries = &msgs(9, 2000), .model = &fm, .only_stage = .observer });
    defer out.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), out.model_calls);
    try std.testing.expectEqual(loop.CursorState.@"error", out.observer_cursor_state);
}

test "P17 loop cancel does not try the next candidate" {
    const a = std.testing.allocator;
    var fm = loop.FakeModel{ .script = &.{ .cancel, .{ .tool_call = one_obs } } };
    var c = cfg();
    c.observer_model = .{ .provider = "p", .id = "own" };
    var out = try loop.run(a, .{ .config = c, .entries = &msgs(9, 2000), .model = &fm, .only_stage = .observer });
    defer out.deinit(a);
    try std.testing.expect(out.cancelled);
    try std.testing.expectEqual(@as(usize, 1), fm.calls_remaining());
    try std.testing.expectEqual(@as(usize, 0), out.ledger_appends);
}

test "P17 loop malformed tool arguments are rejected with no append" {
    const a = std.testing.allocator;
    var fm = loop.FakeModel{ .script = &.{ .{ .tool_call = "not json" }, .{ .text = "done" } } };
    var out = try loop.run(a, .{ .config = cfg(), .entries = &msgs(9, 2000), .model = &fm, .only_stage = .observer });
    defer out.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), out.ledger_appends);
    try std.testing.expectEqual(@as(usize, 2), out.model_calls);
    try std.testing.expectEqual(loop.CursorState.empty, out.observer_cursor_state);
}

test "P17 loop provider error after a valid record keeps the record" {
    const a = std.testing.allocator;
    var fm = loop.FakeModel{ .script = &.{ .{ .tool_call = one_obs }, .{ .fail = "late 500" } } };
    var out = try loop.run(a, .{ .config = cfg(), .entries = &msgs(9, 2000), .model = &fm, .only_stage = .observer });
    defer out.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), out.ledger_appends);
    try std.testing.expectEqual(loop.CursorState.recorded, out.observer_cursor_state);
}

test "P17 loop retry gate persists across runs for 30s" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const entries = msgs(9, 2000);
    var bad = loop.FakeModel{ .script = &.{.{ .fail = "boom" }}, .repeat_last = true };
    var first = try loop.run(a, .{ .config = cfg(), .entries = &entries, .model = &bad, .only_stage = .observer, .state_dir = tmp.dir, .now_epoch_s = 1000 });
    first.deinit(a);
    var good = loop.FakeModel{ .script = &.{ .{ .tool_call = one_obs }, .{ .text = "ok" } } };
    var gated = try loop.run(a, .{ .config = cfg(), .entries = &entries, .model = &good, .only_stage = .observer, .state_dir = tmp.dir, .now_epoch_s = 1010 });
    defer gated.deinit(a);
    try std.testing.expect(gated.retry_gated);
    try std.testing.expectEqual(@as(usize, 0), gated.model_calls);
    var open = try loop.run(a, .{ .config = cfg(), .entries = &entries, .model = &good, .only_stage = .observer, .state_dir = tmp.dir, .now_epoch_s = 1031 });
    defer open.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), open.ledger_appends);
}

test "P17 loop failed model with cooldownHours is skipped until the cooldown ends" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const entries = msgs(9, 2000);
    var c = cfg();
    c.session_fallback = false;
    c.observer_model = .{ .provider = "p", .id = "m", .cooldown_hours = 1 };
    var bad = loop.FakeModel{ .script = &.{.{ .fail = "429" }}, .repeat_last = true };
    var first = try loop.run(a, .{ .config = c, .entries = &entries, .model = &bad, .only_stage = .observer, .state_dir = tmp.dir, .now_epoch_s = 1000 });
    first.deinit(a);
    var good = loop.FakeModel{ .script = &.{ .{ .tool_call = one_obs }, .{ .text = "ok" } } };
    var skip = try loop.run(a, .{ .config = c, .entries = &entries, .model = &good, .only_stage = .observer, .state_dir = tmp.dir, .now_epoch_s = 2000 });
    defer skip.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), skip.model_calls);
    try std.testing.expect(skip.notices.len == 1 and std.mem.indexOf(u8, skip.notices[0], "cooldown") != null);
    var after = try loop.run(a, .{ .config = c, .entries = &entries, .model = &good, .only_stage = .observer, .state_dir = tmp.dir, .now_epoch_s = 1000 + 3601 });
    defer after.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), after.ledger_appends);
}

test "P17 loop duplicate shared model respects the fallback cooldown across runs" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fbs = [_]bh.WorkerModel{.{ .provider = "local", .id = "lane/m", .cooldown_hours = 1 }};
    var c = cfg();
    c.observer_fallback_models = &fbs;
    c.model = .{ .provider = "local", .id = "lane/m" };
    c.session_fallback = false;
    var bad = loop.FakeModel{ .script = &.{.{ .fail = "offline" }}, .repeat_last = true };
    var first = try loop.run(a, .{ .config = c, .entries = &msgs(9, 2000), .model = &bad, .only_stage = .observer, .state_dir = tmp.dir, .now_epoch_s = 1000 });
    defer first.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), first.model_calls);
    try std.testing.expect(first.retry_gated);

    // The shared entry still identifies the failed model after the fallback is removed.
    c.observer_fallback_models = &.{};
    var good = loop.FakeModel{ .script = &.{ .{ .tool_call = one_obs }, .{ .text = "done" } } };
    var skip = try loop.run(a, .{ .config = c, .entries = &msgs(9, 2000), .model = &good, .only_stage = .observer, .state_dir = tmp.dir, .now_epoch_s = 1031 });
    defer skip.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), skip.model_calls);
    try std.testing.expect(skip.notices.len == 1 and std.mem.indexOf(u8, skip.notices[0], "local/lane/m (cooldown") != null);
    var after = try loop.run(a, .{ .config = c, .entries = &msgs(9, 2000), .model = &good, .only_stage = .observer, .state_dir = tmp.dir, .now_epoch_s = 4600 });
    defer after.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), after.ledger_appends);
}

test "P17 loop duplicate offline models consume one attempt per provider and id without cooldown" {
    const a = std.testing.allocator;
    var fbs: [10]bh.WorkerModel = @splat(.{ .provider = "local", .id = "lane/m" });
    fbs[8] = .{ .provider = "other", .id = "lane/m" };
    var c = cfg();
    c.observer_model = .{ .provider = "local", .id = "lane/m", .cooldown_hours = 0 };
    c.observer_fallback_models = &fbs;
    c.model = .{ .provider = "local", .id = "lane/n" };
    c.session_fallback = false;
    var fm = loop.FakeModel{ .script = &.{ .{ .fail = "offline" }, .{ .fail = "unavailable" }, .{ .tool_call = one_obs }, .{ .text = "done" } } };
    var rec = Rec{ .inner = &fm };
    var out = try loop.run(a, .{ .config = c, .entries = &msgs(9, 2000), .transport = rec.transport(), .only_stage = .observer });
    defer out.deinit(a);
    try std.testing.expectEqual(@as(usize, 3), rec.n);
    try std.testing.expectEqualStrings("local", rec.providers[0].?);
    try std.testing.expectEqualStrings("lane/m", rec.seen[0].?);
    try std.testing.expectEqualStrings("other", rec.providers[1].?);
    try std.testing.expectEqualStrings("lane/m", rec.seen[1].?);
    try std.testing.expectEqualStrings("local", rec.providers[2].?);
    try std.testing.expectEqualStrings("lane/n", rec.seen[2].?);
    try std.testing.expect(out.notices.len == 3 and std.mem.indexOf(u8, out.notices[1], "failed this cycle") != null);
    try std.testing.expectEqual(@as(usize, 1), out.ledger_appends);
}

test "P17 loop duplicate session fallback skips the failed identity but keeps other sessions eligible" {
    const a = std.testing.allocator;
    var c = cfg();
    c.observer_model = .{ .provider = "local", .id = "lane/m" };
    for ([_][]const u8{ "local", "other" }, [_]usize{ 1, 2 }) |provider, expected| {
        var fm = loop.FakeModel{ .script = &.{.{ .fail = "offline" }}, .repeat_last = true };
        var rec = Rec{ .inner = &fm };
        var out = try loop.run(a, .{
            .config = c,
            .entries = &msgs(9, 2000),
            .transport = rec.transport(),
            .session_model = .{ .provider = provider, .id = "lane/m" },
            .only_stage = .observer,
        });
        defer out.deinit(a);
        try std.testing.expectEqual(expected, rec.n);
        try std.testing.expect(rec.sess[1] == (expected == 2));
    }
}

test "P17 loop provider adapter usage is accumulated and persisted" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const r1 = [_]api.Event{
        .{ .tool_call = .{ .id = "c1", .name = "record_observations", .args = one_obs } },
        .{ .usage = .{ .in_tok = 3, .out_tok = 2, .tot_tok = 5 } },
        .{ .stop = .{ .reason = .tool } },
    };
    const r2 = [_]api.Event{ .{ .text = "done" }, .{ .stop = .{ .reason = .done } } };
    const rounds = [_][]const api.Event{ &r1, &r2 };
    var sp = ScriptedProvider{ .rounds = &rounds };
    var ad = adapter_mod.ProviderAdapter.init(a, &sp.provider, "sess", "m");
    defer ad.deinit();
    var c = cfg();
    c.session_fallback = true;
    const entries = msgs(9, 2000);
    var out = try loop.run(a, .{ .config = c, .entries = &entries, .transport = ad.transport(), .only_stage = .observer, .state_dir = tmp.dir });
    defer out.deinit(a);
    try std.testing.expectEqual(@as(u64, 5), out.usage.tot_tok);
    var idle = loop.FakeModel{ .script = &.{} };
    var again = try loop.run(a, .{ .config = c, .entries = &entries, .model = &idle, .only_stage = .observer, .state_dir = tmp.dir });
    defer again.deinit(a);
    try std.testing.expectEqual(@as(u64, 5), again.usage.tot_tok); // cumulative, durable
}

const iog = @import("iog");
const api = @import("../core/providers/api.zig");
const adapter_mod = @import("../app/blackhole_provider.zig");

/// A scripted real `api.Provider`: one event list per `start`, requests recorded.
const ScriptedProvider = struct {
    provider: api.Provider = .{ .vt = &vt },
    stream: api.Stream = .{ .vt = &svt },
    rounds: []const []const api.Event,
    round: usize = 0,
    ev: usize = 0,
    last_model: []const u8 = "",
    last_tools: usize = 0,
    saw_tool_result: bool = false,
    tool_calls: usize = 0,
    tool_results: usize = 0,
    results_buffer: [2048]u8 = undefined,
    results_len: usize = 0,

    const vt = api.Provider.Bind(ScriptedProvider, start).vt;
    const svt = api.Stream.Bind(ScriptedProvider, nextEv, noop).vt;

    fn start(self: *ScriptedProvider, req: api.Request) anyerror!*api.Stream {
        if (self.round >= self.rounds.len) return error.ScriptExhausted;
        self.last_model = req.model;
        self.last_tools = req.tools.len;
        self.tool_calls = 0;
        self.tool_results = 0;
        var results = std.Io.Writer.fixed(&self.results_buffer);
        for (req.msgs) |m| for (m.parts) |p| {
            if (p == .tool_call) self.tool_calls += 1;
            if (p == .tool_result) {
                self.tool_results += 1;
                try results.print("{s}:{s}:{s}|", .{ p.tool_result.id, if (p.tool_result.is_err) "error" else "ok", if (!p.tool_result.is_err and std.mem.startsWith(u8, p.tool_result.output, "Recorded ")) "accepted" else p.tool_result.output });
            }
        };
        for (req.msgs) |m| for (m.parts) |p| if (p == .tool_result) {
            self.saw_tool_result = true;
        };
        self.results_len = results.buffered().len;
        self.ev = 0;
        return &self.stream;
    }
    fn nextEv(self: *ScriptedProvider) anyerror!?api.Event {
        const evs = self.rounds[self.round];
        if (self.ev >= evs.len) {
            self.round += 1;
            return null;
        }
        self.ev += 1;
        return evs[self.ev - 1];
    }
    fn noop(_: *ScriptedProvider) void {}
};

test "P17 loop provider adapter drives a real scripted core.Provider through the loop" {
    const a = std.testing.allocator;
    const r1 = [_]api.Event{
        .{ .tool_call = .{ .id = "c1", .name = "record_observations", .args = "{\"observations\":[{\"content\":\"x\",\"relevance\":\"low\",\"sourceEntryIds\":[\"e0\"]}]}" } },
        .{ .usage = .{ .in_tok = 3, .out_tok = 2, .tot_tok = 5 } },
        .{ .stop = .{ .reason = .tool } },
    };
    const r2 = [_]api.Event{ .{ .text = "done" }, .{ .stop = .{ .reason = .done } } };
    const rounds = [_][]const api.Event{ &r1, &r2 };
    var sp = ScriptedProvider{ .rounds = &rounds };
    var ad = adapter_mod.ProviderAdapter.init(a, &sp.provider, "sess", "sess-model");
    defer ad.deinit();
    var c = cfg();
    c.session_fallback = true;
    var out = try loop.run(a, .{ .config = c, .entries = &msgs(9, 2000), .transport = ad.transport(), .only_stage = .observer });
    defer out.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), out.ledger_appends);
    try std.testing.expectEqualStrings("observer.start observer.record(1) observer.end", out.trace);
    try std.testing.expect(sp.saw_tool_result);
    try std.testing.expectEqual(@as(usize, 1), sp.last_tools);
    try std.testing.expectEqual(@as(u64, 5), ad.usage.tot_tok);
    try std.testing.expectEqualStrings("sess-model", sp.last_model);
}

test "P17 loop provider adapter maps provider error to attempt failure" {
    const a = std.testing.allocator;
    const r1 = [_]api.Event{.{ .err = "429" }};
    const rounds = [_][]const api.Event{ &r1, &r1, &r1, &r1 };
    var sp = ScriptedProvider{ .rounds = &rounds };
    var ad = adapter_mod.ProviderAdapter.init(a, &sp.provider, "sess", "m");
    defer ad.deinit();
    var out = try loop.run(a, .{ .config = cfg(), .entries = &msgs(9, 2000), .transport = ad.transport(), .only_stage = .observer });
    defer out.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), out.ledger_appends);
    try std.testing.expectEqual(loop.CursorState.@"error", out.observer_cursor_state);
}

test "P17 loop review: config file selects fallbacks and preserves cooldown policy" {
    const a = std.testing.allocator;
    var parsed = try bh.parseConfig(a,
        \\{"observerFallbackModels":[{"provider":"p","id":"o","cooldownHours":2}],"reflectorFallbackModels":[{"provider":"p","id":"r"}],"dropperFallbackModels":[{"provider":"p","id":"d","cooldownHours":0}],"model":{"provider":"p","id":"shared","cooldownHours":3}}
    );
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 1), parsed.cfg.observer_fallback_models.len);
    try std.testing.expectEqual(@as(usize, 1), parsed.cfg.reflector_fallback_models.len);
    try std.testing.expectEqual(@as(usize, 1), parsed.cfg.dropper_fallback_models.len);
    try std.testing.expectEqual(@as(?u32, 2), parsed.cfg.observer_fallback_models[0].cooldown_hours);
    try std.testing.expectEqual(@as(?u32, 0), parsed.cfg.dropper_fallback_models[0].cooldown_hours);
    try std.testing.expectEqual(@as(?u32, 3), parsed.cfg.model.?.cooldown_hours);
}

test "P17 loop review: pending batches accumulate and removal retains newer work" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ad = try tmp.dir.realPathFileAlloc(iog.get(), ".", a);
    defer a.free(ad);
    try bh.writePendingObservation(a, ad, "pending-many", "e1", "{\"observations\":[]}");
    try bh.writePendingObservation(a, ad, "pending-many", "e2", "{\"observations\":[]}");
    const pending = (try bh.readPending(a, ad, "pending-many")).?;
    defer pending.deinit(a);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, pending.raw, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 2), parsed.value.object.get("observationBatches").?.array.items.len);
    try bh.removePendingBatch(a, ad, "pending-many", "om.observations.recorded", "e1");
    const kept = (try bh.readPending(a, ad, "pending-many")).?;
    defer kept.deinit(a);
    var rest = try std.json.parseFromSlice(std.json.Value, a, kept.raw, .{});
    defer rest.deinit();
    try std.testing.expectEqual(@as(usize, 1), rest.value.object.get("observationBatches").?.array.items.len);
    try std.testing.expectEqualStrings("e2", rest.value.object.get("observation").?.object.get("coversUpToId").?.string);
}

test "P17 loop review: malformed pending rows fail before model and remain durable" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ad = try pendingSetup(a, &tmp);
    defer a.free(ad);
    // `{"observationBatches":42}` is no longer here: `isPendingOMState`
    // (pin `src/om/pending.ts:180-206`) needs `Array.isArray`, so a scalar
    // batch key fails the shape and reads as the empty state. Pinned by
    // `p17_review_lesser2_test.zig` (lesser2 red4); checked just below.
    {
        try iog.writeFile(tmp.dir, "pi-blackhole/s1-pending.json", "{\"observationBatches\":42}");
        const empty = (try bh.readPending(a, ad, "s1")).?;
        defer empty.deinit(a);
        try std.testing.expectEqualStrings("{}", empty.raw);
        try std.testing.expect(!empty.has_observation);
    }
    const invalid = [_][]const u8{
        "{\"observationBatches\":[false]}",
        "{\"observationBatches\":[{\"coversUpToId\":\"e8\"}]}",
        "{\"observationBatches\":[{\"coversUpToId\":42,\"data\":{}}]}",
        "{\"observationBatches\":[{\"coversUpToId\":\"e8\",\"data\":null}]}",
    };
    for (invalid) |raw| {
        try iog.writeFile(tmp.dir, "pi-blackhole/s1-pending.json", raw);
        var model = loop.FakeModel{ .script = &.{.{ .text = "unused" }} };
        var probe = SinkProbe{};
        const result = loop.run(a, .{
            .config = cfg(),
            .entries = &msgs(9, 2000),
            .model = &model,
            .only_stage = .observer,
            .agent_dir = ad,
            .session_id = "s1",
            .sink = probe.sink(),
        });
        if (result) |value| {
            var out = value;
            out.deinit(a);
            return error.TestExpectedError;
        } else |err| try std.testing.expectEqual(error.InvalidPendingFile, err);
        try std.testing.expectEqual(@as(usize, 0), probe.n);
        try std.testing.expectEqual(@as(usize, 1), model.calls_remaining());
        const file = try iog.openFile(tmp.dir, "pi-blackhole/s1-pending.json", .{});
        defer iog.close(file);
        const unchanged = try iog.readFileAllocHandle(a, file, 4096);
        defer a.free(unchanged);
        try std.testing.expectEqualStrings(raw, unchanged);
    }
}

test "P17 loop review: pending cleanup reports a failed deletion" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ad = try pendingSetup(a, &tmp);
    defer a.free(ad);
    try bh.writePendingObservation(a, ad, "s1", "e8", "{\"observations\":[]}");
    try iog.makePath(tmp.dir, "pi-blackhole/s1-pending.stale.json/blocked");
    const result = bh.removePendingBatch(a, ad, "s1", "om.observations.recorded", "e8");
    if (result) |_| return error.TestExpectedError else |_| {}
}

test "P17 loop review: durable usage saturates at the counter bound" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const state = @import("../app/blackhole_loop_state.zig");
    const max = std.math.maxInt(u64);
    try state.saveState(a, tmp.dir, .{ .usage = .{
        .in_tok = max,
        .out_tok = max,
        .tot_tok = max,
        .cache_read = max,
        .cache_write = max,
    } });
    const Probe = struct {
        inner: loop.FakeModel = .{ .script = &.{.{ .text = "done" }} },
        count: u64 = 0,
        fn begin(ctx: *anyopaque, _: loop.Request) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.count += 1;
        }
        fn next(ctx: *anyopaque, alloc: std.mem.Allocator, result: ?[]const u8) anyerror!loop.Turn {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const t = self.inner.transport();
            return t.next(t.ctx, alloc, result);
        }
        fn generation(_: *anyopaque) u64 {
            return 0;
        }
        fn usage(ctx: *anyopaque) loop.model.Usage {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return .{ .in_tok = self.count, .out_tok = self.count, .tot_tok = self.count, .cache_read = self.count, .cache_write = self.count };
        }
    };
    var probe = Probe{};
    var out = try loop.run(a, .{
        .config = cfg(),
        .entries = &msgs(9, 2000),
        .only_stage = .observer,
        .state_dir = tmp.dir,
        .transport = .{ .ctx = &probe, .begin = Probe.begin, .next = Probe.next, .generation = Probe.generation, .usage = Probe.usage },
    });
    defer out.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), out.model_calls);
    try std.testing.expectEqual(max, out.usage.in_tok);
    try std.testing.expectEqual(max, out.usage.out_tok);
    try std.testing.expectEqual(max, out.usage.tot_tok);
    try std.testing.expectEqual(max, out.usage.cache_read);
    try std.testing.expectEqual(max, out.usage.cache_write);
}

test "P17 loop review: every declared tool call in a provider response is processed" {
    const a = std.testing.allocator;
    const r1 = [_]api.Event{
        .{ .tool_call = .{ .id = "c1", .name = "record_observations", .args = one_obs } },
        .{ .tool_call = .{ .id = "c2", .name = "record_observations", .args = "{\"observations\":[{\"content\":\"second fact\",\"relevance\":\"high\",\"sourceEntryIds\":[\"e1\"]}]}" } },
        .{ .stop = .{ .reason = .tool } },
    };
    const r2 = [_]api.Event{ .{ .text = "done" }, .{ .stop = .{ .reason = .done } } };
    const rounds = [_][]const api.Event{ &r1, &r2 };
    var sp = ScriptedProvider{ .rounds = &rounds };
    var ad = adapter_mod.ProviderAdapter.init(a, &sp.provider, "sess", "m");
    defer ad.deinit();
    var c = cfg();
    c.session_fallback = true;
    var out = try loop.run(a, .{ .config = c, .entries = &msgs(9, 2000), .transport = ad.transport(), .only_stage = .observer });
    defer out.deinit(a);
    try std.testing.expectEqualStrings("observer.start observer.record(2) observer.end", out.trace);
    try std.testing.expectEqual(@as(usize, 2), sp.tool_calls);
    try std.testing.expectEqual(@as(usize, 2), sp.tool_results);
}

test "P17 loop review: unexpected provider tool name cannot record observations" {
    const a = std.testing.allocator;
    const r1 = [_]api.Event{
        .{ .tool_call = .{ .id = "c1", .name = "undeclared_tool", .args = one_obs } },
        .{ .stop = .{ .reason = .tool } },
    };
    const r2 = [_]api.Event{ .{ .text = "done" }, .{ .stop = .{ .reason = .done } } };
    const rounds = [_][]const api.Event{ &r1, &r2 };
    var sp = ScriptedProvider{ .rounds = &rounds };
    var ad = adapter_mod.ProviderAdapter.init(a, &sp.provider, "sess", "m");
    defer ad.deinit();
    var c = cfg();
    c.session_fallback = true;
    var out = try loop.run(a, .{ .config = c, .entries = &msgs(9, 2000), .transport = ad.transport(), .only_stage = .observer });
    defer out.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), out.ledger_appends);
    try std.testing.expect(out.observer_cursor_state == .empty);
    try oh.snap(@src(),
        \\[]const u8
        \\  "c1:error:Tool undeclared_tool not found|"
    ).expectEqual(@as([]const u8, sp.results_buffer[0..sp.results_len]));
}

test "P17 loop final source token accumulation saturates without losing due work" {
    const entries = [_]loop.Entry{
        .{ .id = "e0", .tokens = std.math.maxInt(u64) - 1 },
        .{ .id = "e1", .tokens = 3 },
    };
    var model = loop.FakeModel{ .script = &.{.{ .text = "done" }} };
    var out = try loop.run(std.testing.allocator, .{
        .config = cfg(),
        .entries = &entries,
        .model = &model,
        .only_stage = .observer,
    });
    defer out.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), out.model_calls);
    try std.testing.expectEqual(loop.CursorState.empty, out.observer_cursor_state);
}

test "P17 loop final source capping cannot overflow its remaining budget" {
    const entries = [_]loop.Entry{
        .{ .id = "e0", .tokens = std.math.maxInt(u64) - 1 },
        .{ .id = "e1", .tokens = 3 },
    };
    const capped = try loop.capSourceEntriesToTokens(std.testing.allocator, &entries, std.math.maxInt(u64));
    defer std.testing.allocator.free(capped);
    try std.testing.expectEqual(@as(usize, 1), capped.len);
    try oh.snap(@src(),
        \\[]const u8
        \\  "e1"
    ).expectEqual(capped[0].id);
}

test "P17 loop final observation pool token accumulation saturates" {
    const obs = [_]@import("../core/tools/plugins/blackhole.zig").Observation{
        .{ .id = "o0", .content = "x", .timestamp = "?", .relevance = .low, .source_entry_ids = &.{"e0"}, .token_count = std.math.maxInt(i64) },
        .{ .id = "o1", .content = "y", .timestamp = "?", .relevance = .low, .source_entry_ids = &.{"e0"}, .token_count = std.math.maxInt(i64) },
        .{ .id = "o2", .content = "z", .timestamp = "?", .relevance = .low, .source_entry_ids = &.{"e0"}, .token_count = std.math.maxInt(i64) },
    };
    var model = loop.FakeModel{ .script = &.{.{ .text = "done" }} };
    var out = try loop.run(std.testing.allocator, .{
        .config = cfg(),
        .entries = &msgs(1, 1),
        .observations = &obs,
        .model = &model,
        .only_stage = .observer,
    });
    defer out.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), out.model_calls);
}

test "P17 loop final unknown and valid calls retain matched results before model correction" {
    const a = std.testing.allocator;
    const poison =
        \\{"observations":[{"content":"poison","relevance":"low","sourceEntryIds":["e0"]}]}
    ;
    const corrected =
        \\{"observations":[{"content":"corrected","relevance":"low","sourceEntryIds":["e1"]}]}
    ;
    const r1 = [_]api.Event{
        .{ .tool_call = .{ .id = "bad", .name = "undeclared_tool", .args = poison } },
        .{ .tool_call = .{ .id = "good1", .name = "record_observations", .args = one_obs } },
        .{ .stop = .{ .reason = .tool } },
    };
    const r2 = [_]api.Event{
        .{ .tool_call = .{ .id = "good2", .name = "record_observations", .args = corrected } },
        .{ .stop = .{ .reason = .tool } },
    };
    const r3 = [_]api.Event{ .{ .text = "done" }, .{ .stop = .{ .reason = .done } } };
    const rounds = [_][]const api.Event{ &r1, &r2, &r3 };
    var sp = ScriptedProvider{ .rounds = &rounds };
    var ad = adapter_mod.ProviderAdapter.init(a, &sp.provider, "sess", "m");
    defer ad.deinit();
    var out = try loop.run(a, .{ .config = cfg(), .entries = &msgs(9, 2000), .transport = ad.transport(), .only_stage = .observer });
    defer out.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), out.ledger_appends);
    try std.testing.expectEqual(@as(usize, 3), sp.tool_calls);
    try std.testing.expectEqual(@as(usize, 3), sp.tool_results);
    try std.testing.expectEqual(@as(usize, 3), ad.turns);
    try oh.snap(@src(),
        \\[]const u8
        \\  "bad:error:Tool undeclared_tool not found|good1:ok:accepted|good2:ok:accepted|"
    ).expectEqual(@as([]const u8, sp.results_buffer[0..sp.results_len]));
    try oh.snap(@src(),
        \\[]const u8
        \\  "observer.start observer.record(2) observer.end"
    ).expectEqual(out.trace);
}

fn toolJsonAllocationCase(fail: std.mem.Allocator, json: []const u8) !void {
    var model = loop.FakeModel{ .script = &.{ .{ .tool_call = json }, .{ .text = "done" } } };
    var out = try loop.run(fail, .{ .config = cfg(), .entries = &msgs(9, 2000), .model = &model, .only_stage = .observer });
    defer out.deinit(fail);
    try std.testing.expectEqual(@as(usize, 1), out.ledger_appends);
}

test "P17 loop final tool JSON allocation failure cannot become invalid input" {
    const a = std.testing.allocator;
    // Escapes force the JSON string decoder to allocate beyond the loop arena's
    // existing chunk, exercising allocation failure inside the actual tool parser.
    const padding = try a.alloc(u8, 128 * 1024);
    defer a.free(padding);
    for (0..padding.len / 2) |i| {
        padding[i * 2] = '\\';
        padding[i * 2 + 1] = 'n';
    }
    const json = try std.mem.concat(a, u8, &.{
        "{\"padding\":\"",                                                                                   padding,
        "\",\"observations\":[{\"content\":\"memory\",\"relevance\":\"low\",\"sourceEntryIds\":[\"e0\"]}]}",
    });
    defer a.free(json);
    try std.testing.checkAllAllocationFailures(a, toolJsonAllocationCase, .{json});
}
