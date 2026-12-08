//! Usage accounting at the parent provider boundary for subagent launch budgets.
const std = @import("std");
const iog = @import("iog");
const api = @import("../core/providers/api.zig");
const rpc = @import("../core/agent.zig");
const json_event = @import("../modes/json_event.zig");

/// Totals use a wider accumulator so replacing a live request's cumulative
/// report stays exact even after the public u64 projection has saturated.
pub const Ledger = struct {
    mu: std.Io.Mutex = .init,
    total: Wide = .{},
    const Wide = struct {
        input: u128 = 0,
        output: u128 = 0,
        cache_read: u128 = 0,
        cache_write: u128 = 0,
        cost_micro_usd: u128 = 0,
    };

    fn replace(self: *Ledger, previous: rpc.Usage, current: rpc.Usage) !void {
        self.mu.lockUncancelable(iog.get());
        defer self.mu.unlock(iog.get());
        var updated = self.total;
        inline for (.{ "input", "output", "cache_read", "cache_write", "cost_micro_usd" }) |field| {
            @field(updated, field) = try std.math.add(u128, @field(self.total, field) - @field(previous, field), @field(current, field));
        }
        self.total = updated;
    }

    pub fn snapshot(self: *Ledger) rpc.Usage {
        self.mu.lockUncancelable(iog.get());
        defer self.mu.unlock(iog.get());
        var out: rpc.Usage = .{};
        inline for (.{ "input", "output", "cache_read", "cache_write", "cost_micro_usd" }) |field| {
            @field(out, field) = @intCast(@min(std.math.maxInt(u64), @field(self.total, field)));
        }
        return out;
    }

    pub fn read(context: ?*anyopaque) anyerror!rpc.Usage {
        const self: *Ledger = @ptrCast(@alignCast(context.?));
        return self.snapshot();
    }
};

/// This wrapper observes actual provider reports in every run mode. Each
/// stream owns its last report; a new cumulative report replaces that
/// contribution instead of adding it twice. A closed/aborted request keeps
/// the final usage it actually reported.
pub const Meter = struct {
    provider: api.Provider = .{ .vt = &.{ .start = start, .endpoint = endpoint } },
    alloc: std.mem.Allocator,
    inner: *api.Provider,
    ledger: *Ledger,
    pricing: json_event.Info,

    pub fn init(alloc: std.mem.Allocator, inner: *api.Provider, ledger: *Ledger, pricing: json_event.Info) Meter {
        return .{ .alloc = alloc, .inner = inner, .ledger = ledger, .pricing = pricing };
    }

    fn endpoint(p: *api.Provider, buffer: []u8) ?[]const u8 {
        const self: *Meter = @fieldParentPtr("provider", p);
        return self.inner.endpointName(buffer);
    }

    fn start(p: *api.Provider, req: api.Request) anyerror!*api.Stream {
        const self: *Meter = @fieldParentPtr("provider", p);
        const state = try self.alloc.create(MeterStream);
        errdefer self.alloc.destroy(state);
        const price = if (self.pricing.cost_for) |lookup| lookup(self.pricing.cost_context, req.provider orelse self.pricing.provider, req.model) else null;
        const inner = try self.inner.start(req);
        state.* = .{
            .stream = .{ .vt = undefined },
            .table = .{
                .next = MeterStream.next,
                .deinit = MeterStream.close,
                .aborter = if (inner.vt.aborter != null) MeterStream.aborter else null,
                .copy_pi_assistant = if (inner.vt.copy_pi_assistant != null) MeterStream.copySnapshot else null,
            },
            .alloc = self.alloc,
            .inner = inner,
            .ledger = self.ledger,
            .price = price,
        };
        state.stream.vt = &state.table;
        return &state.stream;
    }
};

const MeterStream = struct {
    stream: api.Stream,
    table: api.Stream.Vt,
    alloc: std.mem.Allocator,
    inner: *api.Stream,
    ledger: *Ledger,
    price: ?@import("../core/providers/models_json.zig").Cost,
    previous: rpc.Usage = .{},

    fn next(s: *api.Stream) anyerror!?api.Event {
        const self: *MeterStream = @fieldParentPtr("stream", s);
        const event = try self.inner.next();
        if (event) |ev| if (ev == .usage) {
            const u = ev.usage;
            var current: rpc.Usage = .{
                .input = u.in_tok,
                .output = u.out_tok,
                .cache_read = u.cache_read,
                .cache_write = u.cache_write,
            };
            if (self.price) |known| {
                const cost = try json_event.priceUsage(u, known);
                const micros = cost.total * 1_000_000;
                if (!std.math.isFinite(micros) or micros >= 0x1p64) return error.UsageCostOverflow;
                current.cost_micro_usd = @intFromFloat(@round(micros));
            }
            try self.ledger.replace(self.previous, current);
            self.previous = current;
        };
        return event;
    }

    fn close(s: *api.Stream) void {
        const self: *MeterStream = @fieldParentPtr("stream", s);
        self.inner.deinit();
        self.alloc.destroy(self);
    }

    fn aborter(s: *api.Stream) *api.Aborter {
        const self: *MeterStream = @fieldParentPtr("stream", s);
        // This callback is installed only when the inner callback exists.
        return self.inner.aborter().?;
    }

    fn copySnapshot(s: *api.Stream, alloc: std.mem.Allocator) anyerror!?api.OwnedPiAssistant {
        const self: *MeterStream = @fieldParentPtr("stream", s);
        return self.inner.copyPiAssistant(alloc);
    }
};

const ScriptStream = struct {
    stream: api.Stream = .{ .vt = &vt },
    aborter: api.Aborter = .{ .vt = &.{ .abort = abortFn } },
    events: []const api.Event = &.{},
    pos: usize = 0,
    closed: bool = false,
    controls: bool = false,
    aborted: bool = false,
    const vt: api.Stream.Vt = .{ .next = next, .deinit = close };
    const controlled_vt: api.Stream.Vt = .{ .next = next, .deinit = close, .aborter = aborterFn, .copy_pi_assistant = copySnapshot };
    fn next(s: *api.Stream) anyerror!?api.Event {
        const self: *ScriptStream = @fieldParentPtr("stream", s);
        if (self.pos == self.events.len) return null;
        defer self.pos += 1;
        return self.events[self.pos];
    }
    fn close(s: *api.Stream) void {
        const self: *ScriptStream = @fieldParentPtr("stream", s);
        self.closed = true;
    }
    fn abortFn(a: *api.Aborter) void {
        const self: *ScriptStream = @fieldParentPtr("aborter", a);
        self.aborted = true;
    }
    fn aborterFn(s: *api.Stream) *api.Aborter {
        const self: *ScriptStream = @fieldParentPtr("stream", s);
        return &self.aborter;
    }
    fn copySnapshot(_: *api.Stream, _: std.mem.Allocator) anyerror!?api.OwnedPiAssistant {
        return error.ScriptedSnapshotFailure;
    }
};
const ScriptSource = struct {
    provider: api.Provider = .{ .vt = &.{ .start = start } },
    streams: [2]ScriptStream = .{ .{}, .{} },
    used: usize = 0,
    fn start(p: *api.Provider, _: api.Request) anyerror!*api.Stream {
        const self: *ScriptSource = @fieldParentPtr("provider", p);
        if (self.used == self.streams.len) return error.UnexpectedRequest;
        const selected = &self.streams[self.used];
        self.used += 1;
        if (selected.controls) selected.stream.vt = &ScriptStream.controlled_vt;
        return &selected.stream;
    }
};
const TestPrice = struct {
    fn lookup(_: ?*const anyopaque, _: []const u8, _: []const u8) ?@import("../core/providers/models_json.zig").Cost {
        return .{ .rates = .{ .input = 2, .output = 3 } };
    }
};

test "P20 parent usage replaces cumulative snapshots across concurrent streams" {
    const a = std.testing.allocator;
    const events_a = [_]api.Event{
        .{ .usage = .{ .in_tok = 1_000_000, .out_tok = 1_000_000 } },
        .{ .usage = .{ .in_tok = 3_000_000, .out_tok = 2_000_000 } },
    };
    const events_b = [_]api.Event{.{ .usage = .{ .in_tok = 2_000_000, .out_tok = 1_000_000 } }};
    var source: ScriptSource = .{ .streams = .{ .{ .events = &events_a }, .{ .events = &events_b } } };
    var ledger: Ledger = .{};
    var meter = Meter.init(a, &source.provider, &ledger, .{ .cost_for = TestPrice.lookup });
    const first = try meter.provider.start(.{ .model = "m", .msgs = &.{} });
    defer first.deinit();
    const second = try meter.provider.start(.{ .model = "m", .msgs = &.{} });
    defer second.deinit();
    _ = try first.next();
    try std.testing.expectEqual(@as(u64, 5_000_000), ledger.snapshot().cost_micro_usd);
    _ = try second.next();
    try std.testing.expectEqual(@as(u64, 12_000_000), ledger.snapshot().cost_micro_usd);
    _ = try first.next();
    const total = ledger.snapshot();
    try std.testing.expectEqual(@as(u64, 5_000_000), total.input);
    try std.testing.expectEqual(@as(u64, 3_000_000), total.output);
    try std.testing.expectEqual(@as(u64, 19_000_000), total.cost_micro_usd);
    try std.testing.expect(second.aborter() == null);
}

test "P20 parent usage preserves abort and assistant snapshot errors" {
    const a = std.testing.allocator;
    var source: ScriptSource = .{};
    source.streams[0].controls = true;
    var ledger: Ledger = .{};
    var meter = Meter.init(a, &source.provider, &ledger, .{});
    const stream = try meter.provider.start(.{ .model = "m", .msgs = &.{} });
    defer stream.deinit();
    stream.aborter().?.abort();
    try std.testing.expect(source.streams[0].aborted);
    try std.testing.expectError(error.ScriptedSnapshotFailure, stream.copyPiAssistant(a));
}

test "P20 parent usage allocation failure never starts the inner provider" {
    var source: ScriptSource = .{};
    var ledger: Ledger = .{};
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var meter = Meter.init(failing.allocator(), &source.provider, &ledger, .{});
    try std.testing.expectError(error.OutOfMemory, meter.provider.start(.{ .model = "m", .msgs = &.{} }));
    try std.testing.expectEqual(@as(usize, 0), source.used);
}

test "P20 parent usage remains exact after the wire projection saturates" {
    var ledger: Ledger = .{};
    const full: rpc.Usage = .{ .input = std.math.maxInt(u64) };
    try ledger.replace(.{}, full);
    try ledger.replace(.{}, full);
    try std.testing.expectEqual(std.math.maxInt(u64), ledger.snapshot().input);
    try ledger.replace(full, .{});
    try std.testing.expectEqual(std.math.maxInt(u64), ledger.snapshot().input);
}

test "P20 parent usage rejects a cost outside the wire range without charging it" {
    const Price = struct {
        fn lookup(_: ?*const anyopaque, _: []const u8, _: []const u8) ?@import("../core/providers/models_json.zig").Cost {
            return .{ .rates = .{ .input = 1e300 } };
        }
    };
    const events = [_]api.Event{.{ .usage = .{ .in_tok = 1_000_000 } }};
    var source: ScriptSource = .{ .streams = .{ .{ .events = &events }, .{} } };
    var ledger: Ledger = .{};
    var meter = Meter.init(std.testing.allocator, &source.provider, &ledger, .{ .cost_for = Price.lookup });
    const stream = try meter.provider.start(.{ .model = "m", .msgs = &.{} });
    defer stream.deinit();
    try std.testing.expectError(error.UsageCostOverflow, stream.next());
    try std.testing.expectEqual(@as(u64, 0), ledger.snapshot().input);
}

test "P20 parent usage rounds actual priced API counters to nearest microUSD" {
    const evs = [_]api.Event{.{ .usage = .{
        .in_tok = 10,
        .out_tok = 5,
        .cache_read = 1,
        .cache_write = 2,
        .tot_tok = 18,
    } }};
    const Price = struct {
        fn lookup(_: ?*const anyopaque, _: []const u8, _: []const u8) ?@import("../core/providers/models_json.zig").Cost {
            return .{ .rates = .{ .input = 100, .output = 400, .cache_read = 100, .cache_write = 50 } };
        }
    };
    var source: ScriptSource = .{ .streams = .{ .{ .events = &evs }, .{} } };
    var ledger: Ledger = .{};
    var meter = Meter.init(std.testing.allocator, &source.provider, &ledger, .{ .cost_for = Price.lookup });
    const stream = try meter.provider.start(.{ .model = "m", .msgs = &.{} });
    defer stream.deinit();
    _ = try stream.next();
    try std.testing.expectEqual(@as(u64, 3200), ledger.snapshot().cost_micro_usd);
}
