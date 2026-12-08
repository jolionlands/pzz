//! One outer session owns watchdog delivery across all of its turns.
//! Close restores the previous producer and error latch before freeing anything.
//! Queued messages remain available through close; deinit discards them when
//! the user exits the session, just as the session's other transient queues do.
const std = @import("std");
const cmds = @import("subagents_cmds.zig");
const delivery = @import("watchdog_delivery.zig");

pub const Owner = struct {
    const TextSink = *const fn ([]const u8) void;
    bridge: delivery.Bridge,
    installed: bool = false,
    previous: cmds.WatchdogDeliveryState = .{},
    previous_text: ?TextSink = null,

    pub fn init(alloc: std.mem.Allocator) Owner {
        return .{ .bridge = delivery.Bridge.init(alloc) };
    }

    pub fn install(self: *Owner, text: ?TextSink) void {
        std.debug.assert(!self.installed);
        self.previous = cmds.swapWatchdogDeliveryState(.{ .sink = self.bridge.sink() });
        self.previous_text = cmds.swapWatchdogSink(text);
        self.installed = true;
    }

    pub fn close(self: *Owner) !void {
        _ = self.bridge.setNotifier(null);
        if (!self.installed) return;
        const current = cmds.swapWatchdogDeliveryState(self.previous);
        _ = cmds.swapWatchdogSink(self.previous_text);
        self.installed = false;
        if (current.failure) |err| return err;
    }

    pub fn deinit(self: *Owner) void {
        std.debug.assert(!self.installed);
        self.bridge.deinit();
    }
};

test "RUNTIME-FINAL watchdog owner isolates nested producer errors and restores both sinks" {
    const a = std.testing.allocator;
    const Sentinel = struct {
        fn text(_: []const u8) void {}
        fn send(_: ?*anyopaque, _: []const u8, _: @import("subagent_watchdog.zig").Delivery) anyerror!void {}
    };
    var marker: u8 = 0;
    const outer = cmds.swapWatchdogDeliveryState(.{
        .sink = .{ .context = &marker, .send_fn = Sentinel.send },
        .failure = error.OuterPending,
    });
    defer _ = cmds.swapWatchdogDeliveryState(outer);
    const outer_text = cmds.swapWatchdogSink(&Sentinel.text);
    defer _ = cmds.swapWatchdogSink(outer_text);

    var owner = Owner.init(a);
    defer owner.deinit();
    owner.install(null);
    const empty = cmds.swapWatchdogDeliveryState(.{ .sink = owner.bridge.sink(), .failure = error.InnerPending });
    try std.testing.expect(empty.failure == null);
    try std.testing.expectError(error.InnerPending, owner.close());
    const restored = cmds.swapWatchdogDeliveryState(.{});
    try std.testing.expect(restored.failure != null);
    try std.testing.expectEqual(error.OuterPending, restored.failure.?);
    try std.testing.expect(restored.sink.?.context == @as(?*anyopaque, @ptrCast(&marker)));
    try std.testing.expect(restored.sink.?.send_fn == Sentinel.send);
    const restored_text = cmds.swapWatchdogSink(null);
    try std.testing.expect(restored_text == &Sentinel.text);
}

test "RUNTIME-FINAL watchdog queue survives owner close until session disposal" {
    var owner = Owner.init(std.testing.allocator);
    defer owner.deinit();
    owner.install(null);
    const sink = owner.bridge.sink();
    try sink.send_fn(sink.context, "waiting for the next turn", .{ .deliver_as = .follow_up });
    try std.testing.expectEqual(@as(usize, 1), owner.bridge.pendingCount());
    try owner.close();
    try std.testing.expectEqual(@as(usize, 1), owner.bridge.pendingCount());
}
