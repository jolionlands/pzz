//! Request-hook subset of H0. Other events remain deliberately unwired.
const std = @import("std");
const oh: @import("ohsnap") = .{};
const api = @import("api.zig");
const host = @import("host.zig");
const load = @import("load.zig");
const errors = @import("err.zig");
const value = @import("value.zig");
const reference = @embedFile("host_reference.json");

const Replay = struct {
    alloc: std.mem.Allocator,
    calls: std.array_list.Managed(value.Value),
    errors: std.array_list.Managed(value.Value),
    fn report(raw: ?*anyopaque, e: errors.ExtError) !void {
        const self: *Replay = @ptrCast(@alignCast(raw.?));
        var obj: std.json.ObjectMap = .empty;
        try obj.put(self.alloc, "path", .{ .string = e.path });
        try obj.put(self.alloc, "event", .{ .string = e.event });
        try obj.put(self.alloc, "message", .{ .string = e.message });
        try self.errors.append(.{ .object = obj });
    }
};
const State = struct {
    replay: ?*Replay = null,
    path: []const u8 = "",
    order: i64 = 0,
    plan: value.Value = .null,
};
fn run(st: *State, ev: *api.BeforeRequest, cx: *api.Ctx) !api.Result {
    const rp = st.replay orelse return error.MissingReplay;
    var call: std.json.ObjectMap = .empty;
    try call.put(cx.alloc, "path", .{ .string = st.path });
    try call.put(cx.alloc, "order", .{ .integer = st.order });
    // H0 observes at call time: a later in-place mutation must not edit prior records.
    const before = try value.parse(cx.alloc, try value.stringify(cx.alloc, ev.payload.*));
    try call.put(cx.alloc, "before", before);
    try rp.calls.append(.{ .object = call });
    if (st.plan != .object) return .keep;
    const plan = st.plan.object;
    if (plan.get("mutate")) |m| {
        const text = m.object.get("payload.nested.value") orelse return error.UnsupportedReplayMutation;
        const nested = ev.payload.object.getPtr("nested") orelse return error.MissingNestedPayload;
        const slot = nested.object.getPtr("value") orelse return error.MissingNestedValue;
        slot.* = text;
    }
    if (plan.get("throw")) |message| return cx.fail(message.string);
    if (plan.get("result")) |v| {
        if (v == .object and v.object.contains("$undefined")) return .keep;
        return .{ .replace = v };
    }
    return .keep;
}
fn init(pi: *api.Api) !void {
    for (0..2) |i| {
        const st = try pi.state(State);
        st.order = @intCast(i + 1);
        st.path = pi.instance.display_path;
        try pi.on(.before_provider_request, State, st, run);
    }
}
const ext: load.Ext = .{ .id = "h0-request-replay", .pins = &.{}, .init = init };

test "EH2 EH3 H0 request oracle replay pins ordered throws replacements and mutation aliasing" {
    const a = std.testing.allocator;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(reference, &digest, .{});
    try std.testing.expectEqualStrings("fba88cada3ccbd078f11950625b6f09a398b53511192ac5251803f8a6e851269", &std.fmt.bytesToHex(digest, .lower));
    var fixture = std.heap.ArenaAllocator.init(a);
    defer fixture.deinit();
    const root = try value.parse(fixture.allocator(), reference);
    const cases = root.object.get("cases").?.array.items;
    try std.testing.expectEqual(@as(usize, 8), cases.len);
    for (cases) |case| {
        errdefer std.debug.print("H0 request case: {s}\n", .{case.object.get("id").?.string});
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const ca = arena.allocator();
        var replay: Replay = .{ .alloc = ca, .calls = .init(ca), .errors = .init(ca) };
        var h = host.Host.init(a, .{ .sink = .{ .ptr = &replay, .reportFn = Replay.report } });
        defer h.deinit();
        const paths = case.object.get("paths").?.array.items;
        const plans = case.object.get("plans").?.object;
        try std.testing.expectEqual(@as(usize, 3), paths.len);
        for (paths, 0..) |path, i| {
            _ = try h.load(&.{.{ .ext = &ext, .resource_path = path.string, .display_path = path.string }});
            var key = [_]u8{@as(u8, 'a') + @as(u8, @intCast(i))};
            const plan = if (plans.get(&key)) |p| p.object.get("before_provider_request") else null;
            for (h.insts.items[i].handlers.get(.before_provider_request).items, 0..) |handler, j| {
                const st: *State = @ptrCast(@alignCast(handler.state));
                st.replay = &replay;
                if (plan) |p| st.plan = p.array.items[j];
            }
        }
        var payload = try value.parse(ca, try value.stringify(ca, case.object.get("payload").?));
        try h.beforeRequest(ca, &payload, null);
        try oh.snap(@src(), try value.stringify(ca, case.object.get("result").?)).diff(try value.stringify(ca, payload), true);
        const calls: value.Value = .{ .array = replay.calls };
        const errs: value.Value = .{ .array = replay.errors };
        try oh.snap(@src(), try value.stringify(ca, case.object.get("calls").?)).diff(try value.stringify(ca, calls), true);
        try oh.snap(@src(), try value.stringify(ca, case.object.get("errors").?)).diff(try value.stringify(ca, errs), true);
    }
}
