const std = @import("std");
const api = @import("api.zig");
const iog = @import("iog");

/// Pi's default header and body idle bound in http-dispatcher.js.
pub const default_idle_ms: u64 = 300_000;

pub fn nowMs() i64 {
    return @intCast(@divTrunc(std.Io.Clock.now(.awake, iog.get()).nanoseconds, std.time.ns_per_ms));
}

/// One atomic snapshot for the UI. Zero is idle, positive is waiting for
/// the first delta and negative is streaming with the same start time.
pub const RequestClock = struct {
    stamp: std.atomic.Value(i64) = .init(0),
    /// Absolute awake time of the current socket read's idle deadline.
    idle_until: std.atomic.Value(i64) = .init(0),
    /// Bytes of the request the peer has not acknowledged yet. Zero once it
    /// has all of them, and the wait for the answer begins.
    unsent: std.atomic.Value(u64) = .init(0),

    pub fn read(self: *const RequestClock) i64 {
        return self.stamp.load(.acquire);
    }

    pub const now = nowMs;

    /// Local terminal peers share the operating system's awake clock. Keep
    /// this absolute so repainting a countdown needs no producer writes.
    pub const Limit = struct {
        until_ms: i64,
        idle: bool,

        pub fn secondsLeft(self: Limit, at: i64) u64 {
            const ms: u64 = @intCast(@max(0, self.until_ms -| at));
            return ms / 1000 + @as(u64, @intFromBool(ms % 1000 != 0));
        }
    };

    pub fn limit(self: *const RequestClock, stamp: i64, budget: ?u64) ?Limit {
        if (stamp == 0) return null;
        const start = std.math.cast(i64, @abs(stamp)) orelse return null;
        const total = if (budget) |ms| start +| (std.math.cast(i64, ms) orelse std.math.maxInt(i64)) else null;
        const idle = self.idle_until.load(.acquire);
        if (idle > 0 and (total == null or idle < total.?)) return .{ .until_ms = idle, .idle = true };
        return .{ .until_ms = total orelse return null, .idle = false };
    }
};

/// Installed only for synchronous provider startup and stream reads. A retry
/// delay, tool, hook or paused consumer never consumes the idle allowance.
pub threadlocal var reader: ?*Deadline = null;

/// Owned by the reader. The watchdog only interrupts the published socket.
/// Always retire it before deinitializing a stream or starting another request.
pub const Deadline = struct {
    const never = std.math.maxInt(i64);
    const State = enum(u8) { running, timeout, idle, done };

    local: api.AbortSlot = .{},
    slot: ?*api.AbortSlot = null,
    parent: ?*api.CancelSrc = null,
    cancel_src: api.CancelSrc = .{ .vt = &api.CancelSrc.Bind(Deadline, canceled).vt },
    thread: ?std.Thread = null,
    clock: ?*RequestClock = null,
    start: i64 = 0,
    limit: i64 = never,
    idle_ms: i64 = 0,
    state: std.atomic.Value(State) = .init(.done),
    mu: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,
    read_limit: i64 = never,
    wake_at: i64 = never,

    pub fn begin(self: *Deadline, budget: ?u64, idle_ms: u64, clock: ?*RequestClock, slot: ?*api.AbortSlot, parent: ?*api.CancelSrc) !void {
        std.debug.assert(self.thread == null);
        self.parent = parent;
        self.slot = slot;
        self.clock = clock;
        self.idle_ms = std.math.cast(i64, idle_ms) orelse never;
        if (clock == null and budget == null and idle_ms == 0) return;
        self.start = @max(1, nowMs());
        if (clock) |c| c.stamp.store(self.start, .release);
        if (budget == null and idle_ms == 0) return;
        self.limit = if (budget) |ms| self.start +| (std.math.cast(i64, ms) orelse never) else never;
        self.read_limit = never;
        self.wake_at = never;
        self.slot = slot orelse &self.local;
        self.state.store(.running, .release);
        errdefer self.end();
        self.thread = try std.Thread.spawn(.{}, watch, .{self});
    }

    pub fn open(self: *Deadline, provider: *api.Provider, req: api.Request, interrupt: api.StartInterrupt) !*api.Stream {
        if (self.expired()) return error.Timeout;
        const previous = reader;
        reader = if (self.idle_ms != 0) self else null;
        defer reader = previous;
        return provider.startInterruptibly(req, interrupt);
    }

    pub fn next(self: *Deadline, stream: *api.Stream) !?api.Event {
        const previous = reader;
        reader = if (self.idle_ms != 0) self else null;
        defer reader = previous;
        return stream.next();
    }

    pub fn streaming(self: *Deadline) void {
        if (self.clock) |c| if (c.read() > 0) {
            c.stamp.store(-self.start, .release);
        };
    }

    /// The timer is armed per network read, even for incomplete SSE lines, and
    /// per write of the request: an uplink that stands still is a wait too.
    /// Only an earlier deadline needs to wake the watcher. Later reads can
    /// reuse its existing wait and it will recheck under the same lock.
    pub fn enterRead(self: *Deadline) error{Canceled}!void {
        const io = iog.get();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        const now = nowMs();
        if (self.state.load(.acquire) != .running or now >= self.limit) return error.Canceled;
        self.read_limit = now +| self.idle_ms;
        if (self.clock) |c| c.idle_until.store(self.read_limit, .release);
        if (self.read_limit < self.wake_at) self.changed.signal(io);
    }

    /// Bytes of the request arrived while a read or write waits. They restart
    /// the idle limit, but never revive one that has run out.
    pub fn progress(self: *Deadline) error{Canceled}!void {
        const io = iog.get();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        const now = nowMs();
        if (self.state.load(.acquire) != .running or now >= @min(self.limit, self.read_limit)) return error.Canceled;
        self.read_limit = now +| self.idle_ms;
        if (self.clock) |c| c.idle_until.store(self.read_limit, .release);
    }

    pub fn leaveRead(self: *Deadline) void {
        const io = iog.get();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        // Reject late bytes even if the OS has not scheduled the watcher yet.
        if (self.state.load(.acquire) == .running and nowMs() >= @min(self.limit, self.read_limit))
            self.state.store(self.expiry(), .release);
        self.read_limit = never;
        if (self.clock) |c| c.idle_until.store(0, .release);
    }

    pub fn end(self: *Deadline) void {
        if (self.thread) |t| {
            const io = iog.get();
            self.mu.lockUncancelable(io);
            self.state.store(.done, .release);
            self.changed.signal(io);
            self.mu.unlock(io);
            t.join();
            self.thread = null;
        }
        if (self.clock) |c| {
            c.idle_until.store(0, .release);
            c.unsent.store(0, .release);
            c.stamp.store(0, .release);
        }
        self.clock = null;
        // The local slot is reused between requests without the loop's
        // external cancellation owner. Never leave the old stream published.
        if (self.slot == &self.local) self.local.set(null);
        self.slot = null;
    }

    pub fn expired(self: *Deadline) bool {
        return self.thread != null and (self.state.load(.acquire) != .running or nowMs() >= self.limit);
    }

    pub fn idleExpired(self: *const Deadline) bool {
        return self.state.load(.acquire) == .idle;
    }

    pub fn message(self: *const Deadline) []const u8 {
        return if (self.idleExpired())
            "HTTP idle timeout. Retry or increase httpIdleTimeoutMs."
        else
            "Request timed out. Retry or increase retry.provider.timeoutMs.";
    }

    fn expiry(self: *const Deadline) State {
        return if (self.read_limit < self.limit) .idle else .timeout;
    }

    fn canceled(self: *Deadline) bool {
        return self.expired() or (if (self.parent) |p| p.isCanceled() else false);
    }

    pub fn poll(self: *Deadline) ?*api.CancelSrc {
        return if (self.thread != null) &self.cancel_src else self.parent;
    }

    fn watch(self: *Deadline) void {
        const io = iog.get();
        self.mu.lockUncancelable(io);
        while (self.state.load(.acquire) == .running) {
            self.wake_at = @min(self.limit, self.read_limit);
            if (self.wake_at == never) {
                self.changed.waitUncancelable(io, &self.mu);
                continue;
            }
            const left = self.wake_at - nowMs();
            if (left <= 0) {
                self.state.store(self.expiry(), .release);
                self.mu.unlock(io);
                self.slot.?.abort();
                return;
            }
            self.changed.waitTimeout(io, &self.mu, .{ .duration = .{
                .raw = .fromMilliseconds(@min(left, std.time.ms_per_day)),
                .clock = .awake,
            } }) catch |err| switch (err) {
                error.Timeout => {},
                error.Canceled => break,
            };
        }
        self.mu.unlock(io);
    }
};
