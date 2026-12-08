//! A deterministic reproduction of the resize-dependent allocation class.
//!
//! `std.testing.checkAllAllocationFailures` counts the blocks a body asks for
//! and sweeps a failure through each of them. A body whose block count
//! depends on whether a block may grow in place has no fixed number of
//! failure points: on one run the sweep reaches its nominated failed
//! allocation, on the next it does not, and the sweep reports
//! `error.NondeterministicMemoryUsage` (the callback succeeded without
//! reaching its nominated failed allocation).
//!
//! Whether a block may grow in place depends on the heap layout, so the class
//! shows up on one host and not on another (Windows especially), and the set
//! of failing cases moves from run to run. This helper reproduces the class
//! without the heap: it runs the same body twice, once with an allocator that
//! grants every growth and once with one that refuses every growth, and
//! requires both runs to ask for the same number of blocks.
//!
//! The comparison is deliberately separate from the sweep. A sweep cannot
//! run with an allocator that refuses every growth (std's harness never
//! reaches its nominated failure point then and loops forever), so the two
//! never meet: the sweep keeps its strength and the comparison finds the
//! paths the sweep cannot see.
//!
//! Every block carries room to grow in place, so a growth can succeed
//! without the body asking for a new block. A growth that does not fit that
//! room is refused in both runs, and the comparison reports it: the room has
//! to grow, or the site has to stop asking for one.
const std = @import("std");
const Allocator = std.mem.Allocator;

/// The bytes a block carries beyond the size the body asked for, so that a
/// growth has room to succeed in place.
const slack = 16 * 1024;

/// Whether a block may grow in place.
pub const Growth = enum {
    /// Every growth succeeds. A resize keeps the address of the block, as
    /// its contract requires; a remap may move it, as its contract allows.
    allowed,
    /// Every growth is refused, so the caller falls back to a new block and
    /// a copy.
    refused,
};

/// What one run of a body asked for.
pub const Count = struct {
    /// The blocks the body asked for.
    blocks: usize = 0,
    /// The growths the body asked for and got.
    growths: usize = 0,
    /// The growths the body asked for that the block had no room for. Such a
    /// growth is refused in both runs, so the comparison cannot see it; the
    /// count says how much of the body the comparison could not see.
    overflows: usize = 0,
    /// The error the body ended with, if any.
    err: ?anyerror = null,
    /// Where the body asked for a growth. The traces name the sites that
    /// have to stop depending on the growth.
    traces: std.ArrayList(Trace) = .empty,
};

/// Where a growth was asked for.
pub const Trace = struct {
    /// The frames of the growth, innermost first.
    frames: [8]usize = undefined,
    /// The number of frames the trace holds.
    len: usize = 0,
    /// True when the growth was a resize, false when it was a remap.
    resize: bool = false,

    /// Print the trace.
    pub fn dump(self: Trace) void {
        // The first frame is this helper's own; the caller of the growth
        // comes next.
        const frames = if (self.len > 1) self.frames[1..self.len] else self.frames[0..0];
        std.debug.dumpStackTrace(&.{
            .return_addresses = @constCast(frames),
            .skipped = .none,
        });
    }
};

/// Counts the blocks a body asks for and decides whether a block may grow.
///
/// Every block carries room to grow in place, so a growth can succeed without
/// the body asking for a new block. The bookkeeping of the live blocks is
/// kept apart from the counted blocks, so it does not change the count.
pub const Counter = struct {
    inner: Allocator,
    growth: Growth,
    count: Count = .{},
    /// The live blocks: the address handed out, the room the block has and
    /// the alignment it was asked for.
    live: std.ArrayList(Entry),

    const Entry = struct {
        ptr: usize,
        capacity: usize,
        alignment: std.mem.Alignment,
    };

    pub fn init(inner: Allocator, growth: Growth) Counter {
        return .{ .inner = inner, .growth = growth, .live = .empty };
    }

    pub fn deinit(self: *Counter) void {
        self.live.deinit(self.inner);
    }

    /// The allocator the body sees.
    pub fn allocator(self: *Counter) Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }

    fn find(self: *Counter, ptr: usize) ?usize {
        for (self.live.items, 0..) |entry, index| {
            if (entry.ptr == ptr) return index;
        }
        return null;
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *Counter = @ptrCast(@alignCast(ctx));
        self.count.blocks += 1;
        const capacity = len +| slack;
        const ptr = self.inner.rawAlloc(capacity, alignment, ret_addr) orelse return null;
        self.live.append(self.inner, .{
            .ptr = @intFromPtr(ptr),
            .capacity = capacity,
            .alignment = alignment,
        }) catch {
            self.inner.rawFree(ptr[0..capacity], alignment, ret_addr);
            return null;
        };
        return ptr;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *Counter = @ptrCast(@alignCast(ctx));
        _ = alignment;
        _ = ret_addr;
        if (self.growth == .refused) return false;
        const index = self.find(@intFromPtr(memory.ptr)) orelse return false;
        if (new_len > self.live.items[index].capacity) {
            self.count.overflows += 1;
            return false;
        }
        self.count.growths += 1;
        self.record(true);
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *Counter = @ptrCast(@alignCast(ctx));
        _ = alignment;
        if (self.growth == .refused) return null;
        const index = self.find(@intFromPtr(memory.ptr)) orelse return null;
        // A remap may move the block, so the growth succeeds by asking the
        // inner allocator for a new block. The body never sees that block:
        // only a refused growth makes the body ask for one itself.
        const entry = &self.live.items[index];
        // The new block holds the old contents, so it is at least as long as
        // the old one even when the growth shrinks the block.
        const capacity = @max(new_len, memory.len) +| slack;
        const ptr = self.inner.rawAlloc(capacity, entry.alignment, ret_addr) orelse return null;
        @memcpy(ptr[0..memory.len], memory);
        self.inner.rawFree(memory.ptr[0..entry.capacity], entry.alignment, ret_addr);
        entry.ptr = @intFromPtr(ptr);
        entry.capacity = capacity;
        self.count.growths += 1;
        self.record(true);
        return ptr;
    }

    /// Remember where a growth was asked for.
    fn record(self: *Counter, was_resize: bool) void {
        var trace: Trace = .{ .resize = was_resize };
        // The trace is taken without a frame filter: the first frame is this
        // helper's own, the second one is the caller of the growth.
        const st = std.debug.captureCurrentStackTrace(.{}, &trace.frames);
        trace.len = st.return_addresses.len;
        self.count.traces.append(self.inner, trace) catch {};
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *Counter = @ptrCast(@alignCast(ctx));
        _ = alignment;
        const index = self.find(@intFromPtr(memory.ptr)) orelse return;
        const entry = self.live.swapRemove(index);
        self.inner.rawFree(memory.ptr[0..entry.capacity], entry.alignment, ret_addr);
    }
};

/// Runs `body` with an allocator that grants every growth and with one that
/// refuses every growth, and requires both runs to ask for the same number of
/// blocks.
///
/// `body` takes an allocator as its first argument; the rest of its
/// arguments are `args`. `inner` backs the blocks of both runs.
///
/// A growth that does not fit the room a block carries is refused in both
/// runs, so the comparison cannot see it. Such a growth is reported as a
/// failure of the comparison: the room has to grow, or the site has to stop
/// asking for one.
pub fn expectSameBlockCount(inner: Allocator, comptime body: anytype, args: anytype) !void {
    var grown = try count(inner, body, args, .allowed);
    defer grown.traces.deinit(inner);
    var copied = try count(inner, body, args, .refused);
    defer copied.traces.deinit(inner);
    if (grown.overflows > 0) {
        std.debug.print(
            "{d} growths did not fit the room a block carries, so the comparison could not see them\n",
            .{grown.overflows},
        );
        for (grown.traces.items) |trace| {
            std.debug.print("{s} growth:\n", .{if (trace.resize) "resize" else "remap"});
            trace.dump();
        }
        return error.ResizeGrowthNotVisible;
    }
    if (grown.blocks == copied.blocks and sameError(grown.err, copied.err)) return;
    std.debug.print(
        "the body asked for {d} blocks when a block may grow in place and {d} when it may not" ++
            " ({d} growths granted, {s} against {s})\n",
        .{
            grown.blocks,
            copied.blocks,
            grown.growths,
            errorName(grown.err),
            errorName(copied.err),
        },
    );
    for (grown.traces.items) |trace| {
        std.debug.print("{s} growth:\n", .{if (trace.resize) "resize" else "remap"});
        trace.dump();
    }
    return error.ResizeDependentBlockCount;
}

/// The counts of one run of `body`.
pub fn count(inner: Allocator, comptime body: anytype, args: anytype, growth: Growth) !Count {
    var counter = Counter.init(inner, growth);
    defer counter.deinit();
    @call(.auto, body, .{counter.allocator()} ++ args) catch |err| {
        counter.count.err = err;
    };
    return counter.count;
}

/// The name of the error a run ended with, or `none`.
fn errorName(err: ?anyerror) []const u8 {
    return if (err) |e| @errorName(e) else "none";
}

fn sameError(a: ?anyerror, b: ?anyerror) bool {
    if (a == null or b == null) return a == null and b == null;
    return a.? == b.?;
}
