//! DIAGNOSTIC ONLY: bounded allocation traces for the H0 surrogate sweep.
const std = @import("std");

const max_operations = 512;
const max_passes = 512;
const stack_frames = 8;
const context_operations = 20;

const Operation = enum { alloc, resize, remap, free };
const Event = struct {
    op: Operation,
    len: usize,
    new_len: usize = 0,
    alignment: std.mem.Alignment = .@"1",
    success: bool = true,
    input: usize = 0,
    output: ?usize = null,
    caller: usize = 0,
    return_address: usize = 0,
    addresses: [stack_frames]usize = @splat(0),
    frame_count: usize = 0,
    skipped: std.debug.SkippedAddresses = @enumFromInt(0),
    injected: bool = false,

    fn sameRequest(lhs: Event, rhs: Event) bool {
        return lhs.op == rhs.op and lhs.len == rhs.len and
            lhs.new_len == rhs.new_len and lhs.alignment == rhs.alignment and
            lhs.caller == rhs.caller;
    }

    fn sameOperation(lhs: Event, rhs: Event) bool {
        // Actual buffer addresses and the harness's outer stack frames may
        // differ normally. Compare the request, caller, and growth outcome.
        return lhs.sameRequest(rhs) and lhs.success == rhs.success;
    }
};

// Only compare the common execution before the intended injected OOM. The
// rejected allocation and subsequent cleanup naturally differ from baseline.
fn firstDifference(baseline: []const Event, current: []const Event, injection: ?usize) ?usize {
    const end = injection orelse current.len;
    for (0..@min(baseline.len, end)) |i| {
        if (!baseline[i].sameOperation(current[i])) return i;
    }
    if (end >= baseline.len and injection != null) return baseline.len;
    if (injection) |i| {
        if (!baseline[i].sameRequest(current[i])) return i;
    } else if (current.len != baseline.len) return @min(current.len, baseline.len);
    return null;
}

test "H0c diag comparator ignores normal OOM but detects changed remap" {
    const baseline: []const Event = &.{
        .{ .op = .alloc, .len = 4096, .output = 0x1000 },
        .{ .op = .remap, .len = 4096, .new_len = 8192, .success = false },
        .{ .op = .alloc, .len = 8192, .output = 0x2000 },
        .{ .op = .free, .len = 4096, .input = 0x1000 },
    };
    const ordinary_failure: []const Event = &.{
        .{ .op = .alloc, .len = 4096, .output = 0x3000 },
        .{ .op = .remap, .len = 4096, .new_len = 8192, .success = false },
        .{ .op = .alloc, .len = 8192, .success = false, .injected = true },
        // Cleanup after injected OOM need not resemble the successful pass.
        .{ .op = .free, .len = 8, .input = 0x3000 },
    };
    try std.testing.expect(firstDifference(baseline, ordinary_failure, 2) == null);
    var changed_at_injection = ordinary_failure[0..4].*;
    changed_at_injection[2].len = 8193;
    const boundary = firstDifference(baseline, &changed_at_injection, 2) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 2), boundary);
    const changed_growth: []const Event = &.{
        .{ .op = .alloc, .len = 4096, .output = 0x3000 },
        .{ .op = .remap, .len = 4096, .new_len = 8192, .output = 0x3000 },
        .{ .op = .free, .len = 8192, .input = 0x3000 },
    };
    const changed = firstDifference(baseline, changed_growth, null) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 1), changed);
    const shorter = firstDifference(baseline, baseline[0..1], null) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 1), shorter);
}

const Recorder = struct {
    backing: std.mem.Allocator,
    events: [max_operations]Event = undefined,
    len: usize = 0,
    injection: ?usize = null,
    overflow: bool = false,

    fn reset(self: *Recorder) void {
        self.len = 0;
        self.injection = null;
        self.overflow = false;
    }

    fn items(self: *const Recorder) []const Event {
        return self.events[0..self.len];
    }

    fn record(self: *Recorder, event: Event) void {
        if (self.len == self.events.len) {
            self.overflow = true;
            return;
        }
        const slot = &self.events[self.len];
        slot.* = event;
        // Start at the supplied allocation caller, not the recorder or the
        // FailingAllocator frames. Always retain both raw return addresses too.
        const stack = std.debug.captureCurrentStackTrace(.{ .first_address = event.caller }, &slot.addresses);
        slot.frame_count = stack.return_addresses.len;
        slot.skipped = stack.skipped;
        if (event.injected and self.injection == null) self.injection = self.len;
        self.len += 1;
    }

    fn allocator(self: *Recorder) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = allocate, .resize = resize, .remap = remap, .free = free } };
    }

    fn allocate(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        const result = self.backing.rawAlloc(len, alignment, ret_addr);
        self.record(.{ .op = .alloc, .len = len, .alignment = alignment, .success = result != null, .output = if (result) |ptr| @intFromPtr(ptr) else null, .caller = ret_addr, .return_address = @returnAddress() });
        return result;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        const result = self.backing.rawResize(memory, alignment, new_len, ret_addr);
        self.record(.{ .op = .resize, .len = memory.len, .new_len = new_len, .alignment = alignment, .success = result, .input = @intFromPtr(memory.ptr), .output = if (result) @intFromPtr(memory.ptr) else null, .caller = ret_addr, .return_address = @returnAddress() });
        return result;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        const result = self.backing.rawRemap(memory, alignment, new_len, ret_addr);
        self.record(.{ .op = .remap, .len = memory.len, .new_len = new_len, .alignment = alignment, .success = result != null, .input = @intFromPtr(memory.ptr), .output = if (result) |ptr| @intFromPtr(ptr) else null, .caller = ret_addr, .return_address = @returnAddress() });
        return result;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        self.backing.rawFree(memory, alignment, ret_addr);
        self.record(.{ .op = .free, .len = memory.len, .alignment = alignment, .input = @intFromPtr(memory.ptr), .caller = ret_addr, .return_address = @returnAddress() });
    }
};

// Body -> Trial -> FailingAllocator -> Recorder -> std.testing.allocator.
// The lower recorder is between the failing and backing allocators. Trial
// only adds requests that FailingAllocator handles without forwarding (notably
// an injected alloc=null), so every request appears once, including cleanup.
const Trial = struct {
    recorder: *Recorder,
    failing: std.testing.FailingAllocator,

    fn init(recorder: *Recorder, fail_index: usize) Trial {
        return .{ .recorder = recorder, .failing = .init(recorder.allocator(), .{ .fail_index = fail_index }) };
    }

    fn allocator(self: *Trial) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = allocate, .resize = resize, .remap = remap, .free = free } };
    }

    fn allocate(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *Trial = @ptrCast(@alignCast(ctx));
        const before = self.recorder.len;
        const result = self.failing.allocator().rawAlloc(len, alignment, ret_addr);
        if (before == self.recorder.len) self.recorder.record(.{ .op = .alloc, .len = len, .alignment = alignment, .success = result != null, .output = if (result) |ptr| @intFromPtr(ptr) else null, .caller = ret_addr, .return_address = @returnAddress(), .injected = result == null and self.failing.has_induced_failure });
        return result;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *Trial = @ptrCast(@alignCast(ctx));
        const before = self.recorder.len;
        const result = self.failing.allocator().rawResize(memory, alignment, new_len, ret_addr);
        if (before == self.recorder.len) self.recorder.record(.{ .op = .resize, .len = memory.len, .new_len = new_len, .alignment = alignment, .success = result, .input = @intFromPtr(memory.ptr), .output = if (result) @intFromPtr(memory.ptr) else null, .caller = ret_addr, .return_address = @returnAddress() });
        return result;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *Trial = @ptrCast(@alignCast(ctx));
        const before = self.recorder.len;
        const result = self.failing.allocator().rawRemap(memory, alignment, new_len, ret_addr);
        if (before == self.recorder.len) self.recorder.record(.{ .op = .remap, .len = memory.len, .new_len = new_len, .alignment = alignment, .success = result != null, .input = @intFromPtr(memory.ptr), .output = if (result) |ptr| @intFromPtr(ptr) else null, .caller = ret_addr, .return_address = @returnAddress() });
        return result;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *Trial = @ptrCast(@alignCast(ctx));
        const before = self.recorder.len;
        self.failing.allocator().rawFree(memory, alignment, ret_addr);
        if (before == self.recorder.len) self.recorder.record(.{ .op = .free, .len = memory.len, .alignment = alignment, .input = @intFromPtr(memory.ptr), .caller = ret_addr, .return_address = @returnAddress() });
    }
};

fn dumpSequence(label: []const u8, recorder: *const Recorder, divergence: usize) void {
    const center = @min(divergence, recorder.len);
    const start = center -| context_operations;
    const end = @min(recorder.len, center + context_operations + 1);
    std.debug.print("\n{s}: operations={d}, injection={?d}, overflow={}, showing [{d}..{d})\n", .{ label, recorder.len, recorder.injection, recorder.overflow, start, end });
    for (recorder.events[start..end], start..) |event, i| {
        std.debug.print("{s} op[{d}] {s} len={d} new_len={d} align={s} success={} input=0x{x} output={?x} injected={} caller=0x{x} @returnAddress=0x{x}\n", .{ if (i == divergence) ">>>" else "   ", i, @tagName(event.op), event.len, event.new_len, @tagName(event.alignment), event.success, event.input, event.output, event.injected, event.caller, event.return_address });
        std.debug.print("    stack(raw, {d} frames, skipped={d}):", .{ event.frame_count, @intFromEnum(event.skipped) });
        for (event.addresses[0..event.frame_count]) |address| std.debug.print(" 0x{x}", .{address});
        std.debug.print("\n", .{});
        if (event.frame_count != 0) {
            var addresses = event.addresses;
            const stack: std.debug.StackTrace = .{ .return_addresses = addresses[0..event.frame_count], .skipped = event.skipped };
            std.debug.dumpStackTrace(&stack);
        }
    }
}

fn refuse(baseline: *const Recorder, current: *const Recorder, index: usize, fail_index: usize, baseline_allocations: usize, failing: *const std.testing.FailingAllocator, reason: []const u8, observed: ?anyerror) error{ DivergentAllocationTrace, DiagnosticEventLimit }!void {
    std.debug.print("\nH0c DIAGNOSTIC: {s}\nfail_index={d} counting_allocations={d} failing_allocations={d} outcome={s} first_divergence_or_failure_op={d}\ninduced_failure={} allocated_bytes={d} freed_bytes={d}\nPointers and harness-tail stack frames are not compared. Expected injected OOM and its cleanup are excluded from divergence comparison.\n", .{ reason, fail_index, baseline_allocations, failing.alloc_index, if (observed) |err| @errorName(err) else "success", index, failing.has_induced_failure, failing.allocated_bytes, failing.freed_bytes });
    dumpSequence("COUNTING PASS", baseline, index);
    dumpSequence("FAILING PASS", current, index);
    if (current.overflow) return error.DiagnosticEventLimit;
    return error.DivergentAllocationTrace;
}

noinline fn runCase(comptime test_fn: anytype, alloc: std.mem.Allocator, extra_args: anytype) ?anyerror {
    @call(.never_inline, test_fn, .{alloc} ++ extra_args) catch |err| return err;
    return null;
}

/// Diagnostic analogue of checkAllAllocationFailures: count once, then inject
/// OOM at each allocation index. Fixed trace storage, no retries or growth
/// sabotage; all real resize/remap decisions are forwarded unchanged.
pub fn checkAllAllocationFailures(backing: std.mem.Allocator, comptime test_fn: anytype, extra_args: anytype) !void {
    var baseline: Recorder = .{ .backing = backing };
    var counting = Trial.init(&baseline, std.math.maxInt(usize));
    if (runCase(test_fn, counting.allocator(), extra_args)) |err| return err;
    if (baseline.overflow) {
        dumpSequence("COUNTING PASS (trace capacity exceeded)", &baseline, baseline.len);
        return error.DiagnosticEventLimit;
    }
    const allocation_count = counting.failing.alloc_index;
    if (allocation_count > max_passes) return error.DiagnosticPassLimit;
    try std.testing.expectEqual(counting.failing.allocated_bytes, counting.failing.freed_bytes);

    var current: Recorder = .{ .backing = backing };
    for (0..allocation_count) |fail_index| {
        current.reset();
        var failing = Trial.init(&current, fail_index);
        const observed = runCase(test_fn, failing.allocator(), extra_args);
        const difference = firstDifference(baseline.items(), current.items(), current.injection);
        const index = difference orelse current.injection orelse current.len;
        const reason: ?[]const u8 = if (current.overflow)
            "trace capacity exceeded"
        else if (difference != null)
            "operation sequence diverged BEFORE the intended injected failure"
        else if (observed == null and !failing.failing.has_induced_failure)
            "failing pass completed without reaching its allocation failure index"
        else if (observed == null)
            "injected OutOfMemory was swallowed"
        else if (observed.? != error.OutOfMemory or !failing.failing.has_induced_failure)
            "unexpected error instead of the intended OutOfMemory"
        else if (failing.failing.allocated_bytes != failing.failing.freed_bytes)
            "allocation failure cleanup leaked bytes"
        else
            null;
        if (reason) |why| return refuse(&baseline, &current, index, fail_index, allocation_count, &failing.failing, why, observed);
    }
    var resize_count: usize = 0;
    var remap_count: usize = 0;
    var remap_successes: usize = 0;
    for (baseline.items()) |event| switch (event.op) {
        .resize => resize_count += 1,
        .remap => {
            remap_count += 1;
            if (event.success) remap_successes += 1;
        },
        else => {},
    };
    std.debug.print("\nH0c DIAGNOSTIC: no divergence; counting allocations={d}, operations={d}, resize={d}, remap={d} (successful={d}); {d} failing passes propagated OutOfMemory with balanced cleanup.\n", .{ allocation_count, baseline.len, resize_count, remap_count, remap_successes, allocation_count });
}

test "H0c diag recorder forwards resize remap and an unforwarded injected allocation" {
    var storage: [64]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    var recorder: Recorder = .{ .backing = fixed.allocator() };
    var trial = Trial.init(&recorder, 1);
    const alloc = trial.allocator();
    const bytes = try alloc.alloc(u8, 16);
    try std.testing.expect(alloc.rawResize(bytes, .@"1", 24, @returnAddress()));
    const grown = alloc.rawRemap(bytes.ptr[0..24], .@"1", 32, @returnAddress()) orelse return error.TestUnexpectedResult;
    try std.testing.expect(!alloc.rawResize(grown[0..32], .@"1", 80, @returnAddress()));
    try std.testing.expect(alloc.rawRemap(grown[0..32], .@"1", 80, @returnAddress()) == null);
    try std.testing.expectError(error.OutOfMemory, alloc.alloc(u8, 1));
    alloc.free(grown[0..32]);
    try std.testing.expectEqual(trial.failing.allocated_bytes, trial.failing.freed_bytes);
    var summary_bytes: [256]u8 = undefined;
    var summary = std.Io.Writer.fixed(&summary_bytes);
    for (recorder.items()) |event| try summary.print("{s}:{d}/{d}:{}:{};", .{ @tagName(event.op), event.len, event.new_len, event.success, event.injected });
    try summary.print("injection={?d};overflow={}", .{ recorder.injection, recorder.overflow });
    const oh = @import("ohsnap"){};
    try oh.snap(@src(),
        \\[]const u8
        \\  "alloc:16/0:true:false;resize:16/24:true:false;remap:24/32:true:false;resize:32/80:false:false;remap:32/80:false:false;alloc:1/0:false:true;free:32/0:true:false;injection=5;overflow=false"
    ).expectEqual(@as([]const u8, summary.buffered()));
}

test "H0c diag stable one allocation sweep reaches every injection" {
    var storage: [64]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    try checkAllAllocationFailures(fixed.allocator(), struct {
        fn check(alloc: std.mem.Allocator) !void {
            const bytes = try alloc.alloc(u8, 8);
            defer alloc.free(bytes);
        }
    }.check, .{});
}

test "H0c diag recorder and stderr report selftest (intentional synthetic divergence)" {
    var baseline: Recorder = .{ .backing = std.testing.allocator };
    var counting = Trial.init(&baseline, std.math.maxInt(usize));
    const alloc = counting.allocator();
    const bytes = try alloc.alloc(u8, 16);
    alloc.free(bytes);
    try std.testing.expectEqual(@as(usize, 2), baseline.len);
    try std.testing.expect(baseline.events[0].caller != 0);
    try std.testing.expect(baseline.events[0].frame_count != 0);
    try std.testing.expectEqual(Operation.alloc, baseline.events[0].op);
    try std.testing.expectEqual(Operation.free, baseline.events[1].op);
    var current: Recorder = .{ .backing = std.testing.allocator };
    @memcpy(current.events[0..baseline.len], baseline.items());
    current.len = baseline.len;
    // Only this selftest changes an event. The genuine sweep never sabotages
    // resize/remap, and never catches DivergentAllocationTrace.
    current.events[0].new_len = 1;
    const index = firstDifference(baseline.items(), current.items(), null) orelse return error.TestUnexpectedResult;
    try std.testing.expectError(error.DivergentAllocationTrace, refuse(&baseline, &current, index, 0, 1, &counting.failing, "SELFTEST: intentional synthetic divergence, not a product failure", null));
    current.len = max_operations;
    current.record(.{ .op = .free, .len = 0 });
    try std.testing.expect(current.overflow);
    // Exercise the separate exhaustion error without printing uninitialized
    // synthetic slots; real traces retain and print their initialized slots.
    baseline.len = 0;
    current.len = 0;
    try std.testing.expectError(error.DiagnosticEventLimit, refuse(&baseline, &current, 0, 0, 1, &counting.failing, "SELFTEST: intentional trace exhaustion, not a product divergence", null));
}
