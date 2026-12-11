const std = @import("std");
const api = @import("api.zig");
const iog = @import("iog");

pub fn nowMs() i64 {
    return @intCast(@divTrunc(std.Io.Clock.now(.awake, iog.get()).nanoseconds, std.time.ns_per_ms));
}

/// One atomic snapshot for the UI. Zero is idle, positive is waiting for
/// the first delta and negative is streaming with the same start time.
pub const RequestClock = struct {
    stamp: std.atomic.Value(i64) = .init(0),

    pub fn read(self: *const RequestClock) i64 {
        return self.stamp.load(.acquire);
    }

    pub const now = nowMs;
};

/// Owned by the reader. The watchdog only interrupts the published socket.
/// Always retire it before deinitializing a stream or starting another request.
pub const Deadline = struct {
    local: api.AbortSlot = .{},
    slot: ?*api.AbortSlot = null,
    parent: ?*api.CancelSrc = null,
    cancel_src: api.CancelSrc = .{ .vt = &api.CancelSrc.Bind(Deadline, canceled).vt },
    thread: ?std.Thread = null,
    clock: ?*RequestClock = null,
    start: i64 = 0,
    limit: i64 = 0,
    state: std.atomic.Value(enum(u8) { running, timeout, done }) = .init(.done),

    pub fn begin(self: *Deadline, budget: ?u64, clock: ?*RequestClock, slot: ?*api.AbortSlot, parent: ?*api.CancelSrc) !void {
        std.debug.assert(self.thread == null);
        self.parent = parent;
        self.slot = slot;
        self.clock = clock;
        if (clock == null and budget == null) return;
        self.start = @max(1, nowMs());
        if (clock) |c| c.stamp.store(self.start, .release);
        const ms = budget orelse return;
        self.limit = self.start +| (std.math.cast(i64, ms) orelse std.math.maxInt(i64));
        self.slot = slot orelse &self.local;
        self.state.store(.running, .release);
        errdefer self.end();
        self.thread = try std.Thread.spawn(.{}, watch, .{self});
    }

    pub fn streaming(self: *Deadline) void {
        if (self.clock) |c| if (c.read() > 0) {
            c.stamp.store(-self.start, .release);
        };
    }

    pub fn end(self: *Deadline) void {
        self.state.store(.done, .release);
        if (self.thread) |t| t.join();
        self.thread = null;
        if (self.clock) |c| c.stamp.store(0, .release);
        self.clock = null;
        self.slot = null;
    }

    pub fn expired(self: *Deadline) bool {
        return self.thread != null and (self.state.load(.acquire) == .timeout or nowMs() >= self.limit);
    }

    fn canceled(self: *Deadline) bool {
        return self.expired() or (if (self.parent) |p| p.isCanceled() else false);
    }

    pub fn poll(self: *Deadline) ?*api.CancelSrc {
        return if (self.thread != null) &self.cancel_src else self.parent;
    }

    fn watch(self: *Deadline) void {
        while (self.state.load(.acquire) == .running) {
            const left = self.limit - nowMs();
            if (left <= 0) {
                if (self.state.cmpxchgStrong(.running, .timeout, .acq_rel, .acquire) == null) self.slot.?.abort();
                return;
            }
            iog.sleepNs(@as(u64, @intCast(@min(left, 10))) * std.time.ns_per_ms) catch return;
        }
    }
};
