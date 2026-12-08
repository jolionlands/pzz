const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const tools = @import("tools.zig");
const guard = @import("tools/path_guard.zig");
const shared = @import("tools/shared.zig");
const observer_snap = @import("ohsnap"){};
comptime {
    _ = @import("c06_typed_consumer_test.zig");
}
const noop = @import("testutil/noop_sink.zig");
const A = std.mem.Allocator;
// Exact file-byte observations from pinned Node25.9/Pi0.85.1 oracle.
const Row = struct { input: []const u8, name: []const u8, physical: []const u8, bytes: []const u8 };
const rows = [_]Row{
    .{ .input = "\x61\xed\xa0\x80\x7a", .name = "\x66\x69\x6c\x65\x2d\x68\x69\x67\x68\x2d\x61\xed\xa0\x80\x7a\x2e\x74\x78\x74", .physical = "\x66\x69\x6c\x65\x2d\x68\x69\x67\x68\x2d\x61\xef\xbf\xbd\x7a\x2e\x74\x78\x74", .bytes = "\x61\xef\xbf\xbd\x7a" },
    .{ .input = "\x61\xed\xb0\x80\x7a", .name = "\x66\x69\x6c\x65\x2d\x6c\x6f\x77\x2d\x61\xed\xb0\x80\x7a\x2e\x74\x78\x74", .physical = "\x66\x69\x6c\x65\x2d\x6c\x6f\x77\x2d\x61\xef\xbf\xbd\x7a\x2e\x74\x78\x74", .bytes = "\x61\xef\xbf\xbd\x7a" },
    .{ .input = "\x61\xf0\x9f\x98\x80\x7a", .name = "\x66\x69\x6c\x65\x2d\x70\x61\x69\x72\x2d\x61\xf0\x9f\x98\x80\x7a\x2e\x74\x78\x74", .physical = "\x66\x69\x6c\x65\x2d\x70\x61\x69\x72\x2d\x61\xf0\x9f\x98\x80\x7a\x2e\x74\x78\x74", .bytes = "\x61\xf0\x9f\x98\x80\x7a" },
    .{ .input = "\xed\xa0\x80\xf0\x90\x80\x80\xed\xb0\x80", .name = "\x66\x69\x6c\x65\x2d\x61\x64\x6a\x61\x63\x65\x6e\x74\x2d\xed\xa0\x80\xf0\x90\x80\x80\xed\xb0\x80\x2e\x74\x78\x74", .physical = "\x66\x69\x6c\x65\x2d\x61\x64\x6a\x61\x63\x65\x6e\x74\x2d\xef\xbf\xbd\xf0\x90\x80\x80\xef\xbf\xbd\x2e\x74\x78\x74", .bytes = "\xef\xbf\xbd\xf0\x90\x80\x80\xef\xbf\xbd" },
    .{ .input = "\x61\x00\x7a", .name = "\x66\x69\x6c\x65\x2d\x6e\x75\x6c\x2d\x61\x5f\x7a\x2e\x74\x78\x74", .physical = "\x66\x69\x6c\x65\x2d\x6e\x75\x6c\x2d\x61\x5f\x7a\x2e\x74\x78\x74", .bytes = "\x61\x00\x7a" },
    .{ .input = "\x63\x61\x66\xc3\xa9", .name = "\x66\x69\x6c\x65\x2d\x70\x6c\x61\x69\x6e\x2d\x63\x61\x66\xc3\xa9\x2e\x74\x78\x74", .physical = "\x66\x69\x6c\x65\x2d\x70\x6c\x61\x69\x6e\x2d\x63\x61\x66\xc3\xa9\x2e\x74\x78\x74", .bytes = "\x63\x61\x66\xc3\xa9" },
};
const replacement = "edited\xf0\x90\x80\x80\xed\xa0\x80";
const replacement_bytes = "edited\xf0\x90\x80\x80\xef\xbf\xbd";
fn context(cwd: []const u8) tools.Call.Context {
    return .{ .cwd = cwd, .session_id = "ttb", .pi = .{ .home = cwd } };
}
fn fileBytes(a: A, dir: std.Io.Dir, name: []const u8) ![]u8 {
    const file = try dir.openFile(iog.get(), name, .{});
    defer file.close(iog.get());
    // Observe bytes without heap-dependent shrink remaps in the OOM sweep.
    var bytes: [4097]u8 = undefined;
    var reader = file.reader(iog.get(), &.{});
    const used = try reader.interface.readSliceShort(&bytes);
    if (used > 4096) return error.StreamTooLong;
    return a.dupe(u8, bytes[0..used]);
}
fn fileRow(a: A, index: usize, resolved: bool) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fileRowIn(a, index, resolved, tmp.dir);
}
// std.fs.path.join allocates the maximum and shrinks it with realloc, a remap
// whose success depends on the heap. Measure, allocate once, fill.
fn joinExact(a: A, dir: []const u8, name: []const u8) A.Error![]u8 {
    const sep = if (builtin.os.tag == .windows) '\\' else '/';
    const need = dir.len != 0 and dir[dir.len - 1] != sep and dir[dir.len - 1] != '/';
    const out = try a.alloc(u8, dir.len + @intFromBool(need) + name.len);
    @memcpy(out[0..dir.len], dir);
    if (need) out[dir.len] = sep;
    @memcpy(out[dir.len + @intFromBool(need) ..], name);
    return out;
}
fn fileRowIn(a: A, index: usize, resolved: bool, dir: std.Io.Dir) !void {
    const row = rows[index];
    var cwd_guard = try guard.CwdGuard.enter(dir);
    defer cwd_guard.deinit();
    const cwd = try iog.realpathAlloc(a, iog.cwd(), ".");
    defer a.free(cwd);
    const abs = try joinExact(a, cwd, row.name);
    defer a.free(abs);
    const shown = if (resolved) row.name else row.name;
    const pc: ?@typeInfo(@FieldType(tools.Call.WriteArgs, "pi")).optional.child = if (resolved) .{ .shown = shown, .abs = abs } else null;
    const write = tools.write.Handler.init(.{ .alloc = a });
    const wr = try write.run(.{ .id = "w", .kind = .write, .src = .model, .at_ms = 0, .context = context(cwd), .args = .{ .write = .{ .path = row.name, .content = row.input, .pi = pc } } }, noop.sink());
    defer write.deinitResult(wr);
    try std.testing.expect(wr.final == .ok);
    const body = try fileBytes(a, dir, row.physical);
    defer a.free(body);
    try std.testing.expectEqualSlices(u8, row.bytes, body);
    const read = tools.read.Handler.init(.{ .alloc = a, .max_bytes = 4096 });
    const rr = try read.run(.{ .id = "r", .kind = .read, .src = .model, .at_ms = 0, .context = context(cwd), .args = .{ .read = .{ .path = row.name, .pi = pc } } }, noop.sink());
    defer read.deinitResult(rr);
    try std.testing.expect(rr.final == .ok);
    try std.testing.expectEqualSlices(u8, row.bytes, rr.out[0].chunk);
    const edit = tools.edit.Handler.init(.{ .alloc = a, .max_bytes = 4096 });
    const er = try edit.run(.{ .id = "e", .kind = .edit, .src = .model, .at_ms = 0, .context = context(cwd), .args = .{ .edit = .{ .path = row.name, .pi = pc, .edits = &.{.{ .oldText = row.bytes, .newText = replacement }} } } }, noop.sink());
    defer edit.deinitResult(er);
    try std.testing.expect(er.final == .ok);
    const edited = try fileBytes(a, dir, row.physical);
    defer a.free(edited);
    try std.testing.expectEqualSlices(u8, replacement_bytes, edited);
    // Model-visible diff retains the original JS units; physical write alone replaces.
    try std.testing.expect(std.mem.indexOf(u8, er.details_json.?, "\\ud800") != null);
}
test "TTB actual Pi write read edit replacement byte matrix" {
    for (rows, 0..) |_, i| {
        try fileRow(std.testing.allocator, i, false);
        try fileRow(std.testing.allocator, i, true);
    }
}
test "TTB content and path conversion allocation failures clean up" {
    const forward = try handlerSweep(.forward);
    const fallback = try handlerSweep(.decline_growth_resize);
    try observer_snap.snap(@src(),
        \\core.tool_text_boundaries_test.HandlerSweeps
        \\  .positive_baselines: bool = true
        \\  .forward_all_failure_indices: bool = true
        \\  .fallback_all_failure_indices: bool = true
        \\  .no_live_allocations: bool = true
    ).expectEqual(HandlerSweeps{
        .positive_baselines = forward.baseline.allocations > 0 and fallback.baseline.allocations > 0,
        .forward_all_failure_indices = forward.callbacks == forward.baseline.allocations + 1,
        .fallback_all_failure_indices = fallback.callbacks == fallback.baseline.allocations + 1,
        .no_live_allocations = forward.live == 0 and fallback.live == 0,
    });
}

// checkAllAllocationFailures requires a deterministic allocation count. Real
// backing growth resize may legally succeed or fail, changing that count.
// Keep real-allocator round trips above; sweep both legal policies separately.
const HandlerPolicy = enum { forward, decline_growth_resize };
const HandlerOps = struct {
    allocations: usize = 0,
    growth_successes: usize = 0,
    growth_declines: usize = 0,
    allocations_after_decline: usize = 0,
};
const HandlerBacking = struct {
    const Live = struct { ptr: [*]u8, len: usize, alignment: std.mem.Alignment };
    fba: std.heap.FixedBufferAllocator,
    policy: HandlerPolicy,
    live: [512]Live = undefined,
    live_count: usize = 0,
    exhausted: bool = false,
    alignment_exceeded: bool = false,
    pending_decline: bool = false,
    current: HandlerOps = .{},
    baseline: HandlerOps = .{},
    callbacks: usize = 0,

    fn allocator(self: *@This()) A {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn begin(self: *@This()) !void {
        try std.testing.expectEqual(@as(usize, 0), self.live_count);
        // The preceding callback has returned and run all defers and checks.
        // FBA nonlast frees may leave holes, so end_index need not be zero.
        self.fba.reset();
        self.current = .{};
        self.exhausted = false;
        self.alignment_exceeded = false;
        self.pending_decline = false;
        self.callbacks += 1;
    }
    fn finish(self: *@This()) !void {
        if (self.alignment_exceeded) return error.TestBackingAlignmentExceeded;
        if (self.exhausted) return error.TestBackingCapacityExceeded;
        try std.testing.expectEqual(@as(usize, 0), self.live_count);
        if (self.callbacks == 1) self.baseline = self.current;
    }
    fn liveIndex(self: *@This(), memory: []u8, alignment: std.mem.Alignment) usize {
        var at: usize = 0;
        while (at < self.live_count and self.live[at].ptr != memory.ptr) : (at += 1) {}
        std.debug.assert(at < self.live_count);
        std.debug.assert(self.live[at].len == memory.len and self.live[at].alignment == alignment);
        return at;
    }
    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (alignment.toByteUnits() > 64) {
            self.alignment_exceeded = true;
            return null;
        }
        if (self.live_count == self.live.len) {
            self.exhausted = true;
            return null;
        }
        const result = self.fba.allocator().rawAlloc(len, alignment, ra) orelse {
            self.exhausted = true;
            return null;
        };
        self.live[self.live_count] = .{ .ptr = result, .len = len, .alignment = alignment };
        self.live_count += 1;
        self.current.allocations += 1;
        if (self.pending_decline) self.current.allocations_after_decline += 1;
        self.pending_decline = false;
        return result;
    }
    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) bool {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        const at = self.liveIndex(memory, alignment);
        self.pending_decline = false;
        if (len > memory.len and self.policy == .decline_growth_resize) {
            self.current.growth_declines += 1;
            self.pending_decline = true;
            return false;
        }
        const result = self.fba.allocator().rawResize(memory, alignment, len, ra);
        if (result) self.live[at].len = len;
        if (len > memory.len) {
            if (result) self.current.growth_successes += 1 else self.current.growth_declines += 1;
            self.pending_decline = !result;
        }
        return result;
    }
    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) ?[*]u8 {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        const at = self.liveIndex(memory, alignment);
        self.pending_decline = false;
        const result = self.fba.allocator().rawRemap(memory, alignment, len, ra);
        if (result) |ptr| self.live[at] = .{ .ptr = ptr, .len = len, .alignment = alignment };
        return result;
    }
    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        const at = self.liveIndex(memory, alignment);
        self.fba.allocator().rawFree(memory, alignment, ra);
        self.live_count -= 1;
        self.live[at] = self.live[self.live_count];
        self.pending_decline = false;
    }
};
const HandlerSweep = struct { baseline: HandlerOps, callbacks: usize, live: usize };
fn handlerSweepRow(a: A, backing: *HandlerBacking) !void {
    try backing.begin();
    const result = fileRow(a, 0, false);
    // Check the entire callback after its defers, including induced-error paths.
    try backing.finish();
    return result;
}
fn handlerSweep(policy: HandlerPolicy) !HandlerSweep {
    var storage: [256 * 1024]u8 align(64) = undefined;
    var backing: HandlerBacking = .{ .fba = .init(&storage), .policy = policy };
    try std.testing.checkAllAllocationFailures(backing.allocator(), handlerSweepRow, .{&backing});
    return .{ .baseline = backing.baseline, .callbacks = backing.callbacks, .live = backing.live_count };
}
fn handlerBaseline(policy: HandlerPolicy) !HandlerSweep {
    var storage: [256 * 1024]u8 align(64) = undefined;
    var backing: HandlerBacking = .{ .fba = .init(&storage), .policy = policy };
    try handlerSweepRow(backing.allocator(), &backing);
    return .{ .baseline = backing.baseline, .callbacks = backing.callbacks, .live = backing.live_count };
}
const HandlerSweeps = struct {
    positive_baselines: bool,
    forward_all_failure_indices: bool,
    fallback_all_failure_indices: bool,
    no_live_allocations: bool,
};
const HandlerContract = struct {
    exact_bytes_both_policies: bool,
    forward_growth_succeeds: bool,
    fallback_growth_declined: bool,
    fallback_allocates_after_decline: bool,
    fallback_has_no_growth_success: bool,
    no_live_allocations: bool,
};
test "TTB content and path conversion allocation failures clean up: actual handler policy contract" {
    // Each baseline executes all existing exact content/path assertions in fileRow.
    // handlerSweepRow also checks logical liveness before and after each callback.
    const forward = try handlerBaseline(.forward);
    const fallback = try handlerBaseline(.decline_growth_resize);
    // An undersized unlimited baseline is a harness failure, not induced OOM.
    var tiny: [1]u8 align(64) = undefined;
    var exhausted: HandlerBacking = .{ .fba = .init(&tiny), .policy = .forward };
    try std.testing.expectError(error.TestBackingCapacityExceeded, std.testing.checkAllAllocationFailures(exhausted.allocator(), handlerSweepRow, .{&exhausted}));
    try observer_snap.snap(@src(),
        \\core.tool_text_boundaries_test.HandlerContract
        \\  .exact_bytes_both_policies: bool = true
        \\  .forward_growth_succeeds: bool = true
        \\  .fallback_growth_declined: bool = true
        \\  .fallback_allocates_after_decline: bool = true
        \\  .fallback_has_no_growth_success: bool = true
        \\  .no_live_allocations: bool = true
    ).expectEqual(HandlerContract{
        .exact_bytes_both_policies = forward.baseline.allocations > 0 and fallback.baseline.allocations > 0,
        .forward_growth_succeeds = forward.baseline.growth_successes > 0,
        .fallback_growth_declined = fallback.baseline.growth_declines > 0,
        .fallback_allocates_after_decline = fallback.baseline.allocations_after_decline > 0,
        .fallback_has_no_growth_success = fallback.baseline.growth_successes == 0,
        .no_live_allocations = forward.live == 0 and fallback.live == 0,
    });
}

// These two legal backing allocators differ only in strict shrink remaps.
// Real-allocator successful round trips remain above; OOM sweeps use the
// deterministic backings, separately from this byte-reader regression.
const ObserverAlloc = struct {
    const Op = struct {
        kind: enum { alloc, resize, remap, free },
        len: usize,
        new_len: usize,
        success: bool,
    };
    backing: A,
    allow_shrink_remap: bool,
    allocations: usize = 0,
    shrink_calls: usize = 0,
    shrink_new_len: usize = 0,
    first_shrink: ?usize = null,
    ops: [32]Op = undefined,
    used: usize = 0,

    fn allocator(self: *@This()) A {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn record(self: *@This(), op: Op) void {
        std.debug.assert(self.used < self.ops.len);
        self.ops[self.used] = op;
        self.used += 1;
    }
    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        const result = self.backing.rawAlloc(len, alignment, ra);
        if (result != null) self.allocations += 1;
        self.record(.{ .kind = .alloc, .len = len, .new_len = len, .success = result != null });
        return result;
    }
    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) bool {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        const result = self.backing.rawResize(memory, alignment, len, ra);
        self.record(.{ .kind = .resize, .len = memory.len, .new_len = len, .success = result });
        return result;
    }
    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) ?[*]u8 {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        const shrink = len < memory.len;
        if (shrink) {
            if (self.first_shrink == null) self.first_shrink = self.used;
            self.shrink_calls += 1;
            self.shrink_new_len = len;
        }
        const result = if (shrink and !self.allow_shrink_remap) null else self.backing.rawRemap(memory, alignment, len, ra);
        self.record(.{ .kind = .remap, .len = memory.len, .new_len = len, .success = result != null });
        return result;
    }
    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.backing.rawFree(memory, alignment, ra);
        self.record(.{ .kind = .free, .len = memory.len, .new_len = 0, .success = true });
    }
};
const ObserverRun = struct {
    allocations: usize,
    shrink_calls: usize,
    shrink_new_len: usize,
    first_shrink: ?usize,
    bytes_match: bool,
    ops: [32]ObserverAlloc.Op,
    used: usize,
};
fn observerRun(dir: std.Io.Dir, payload: []const u8, allow: bool) !ObserverRun {
    var storage: [32768]u8 align(64) = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&storage);
    var count: ObserverAlloc = .{ .backing = fba.allocator(), .allow_shrink_remap = allow };
    const a = count.allocator();
    const body = try fileBytes(a, dir, "observer.bin");
    const bytes_match = std.mem.eql(u8, body, payload);
    a.free(body);
    return .{ .allocations = count.allocations, .shrink_calls = count.shrink_calls, .shrink_new_len = count.shrink_new_len, .first_shrink = count.first_shrink, .bytes_match = bytes_match, .ops = count.ops, .used = count.used };
}
fn sameObserverOps(left: []const ObserverAlloc.Op, right: []const ObserverAlloc.Op) bool {
    if (left.len != right.len) return false;
    for (left, right) |x, y| {
        if (x.kind != y.kind or x.len != y.len or x.new_len != y.new_len or x.success != y.success) return false;
    }
    return true;
}
const ObserverContract = struct {
    bytes_match: bool,
    allow_allocations: usize,
    fallback_allocations: usize,
    allow_shrink_calls: usize,
    fallback_shrink_calls: usize,
    shrink_new_len: usize,
    matching_prefix: bool,
    shrink_caused_extra_allocation: bool,
};
test "TTB content and path conversion allocation failures clean up: observer allocation contract" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const payload = "alpha";
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "observer.bin", .data = payload });
    const allow = try observerRun(tmp.dir, payload, true);
    const fallback = try observerRun(tmp.dir, payload, false);
    var matching_prefix = sameObserverOps(allow.ops[0..allow.used], fallback.ops[0..fallback.used]);
    var shrink_caused_extra_allocation = false;
    if (allow.first_shrink) |at| {
        try std.testing.expectEqual(at, fallback.first_shrink.?);
        try std.testing.expectEqual(@as(usize, 1), allow.shrink_calls);
        try std.testing.expectEqual(@as(usize, 1), fallback.shrink_calls);
        try std.testing.expectEqual(@as(usize, payload.len), allow.shrink_new_len);
        try std.testing.expectEqual(@as(usize, payload.len), fallback.shrink_new_len);
        matching_prefix = sameObserverOps(allow.ops[0..at], fallback.ops[0..at]);
        try std.testing.expect(matching_prefix);
        try std.testing.expect(allow.ops[at].success and !fallback.ops[at].success);
        const next = fallback.ops[at + 1];
        shrink_caused_extra_allocation = next.kind == .alloc and next.len == payload.len and next.success and fallback.allocations == allow.allocations + 1;
        try std.testing.expect(shrink_caused_extra_allocation);
    }
    try std.testing.expectEqual(allow.allocations, fallback.allocations);
    try observer_snap.snap(@src(),
        \\core.tool_text_boundaries_test.ObserverContract
        \\  .bytes_match: bool = true
        \\  .allow_allocations: usize = 1
        \\  .fallback_allocations: usize = 1
        \\  .allow_shrink_calls: usize = 0
        \\  .fallback_shrink_calls: usize = 0
        \\  .shrink_new_len: usize = 0
        \\  .matching_prefix: bool = true
        \\  .shrink_caused_extra_allocation: bool = false
    ).expectEqual(ObserverContract{
        .bytes_match = allow.bytes_match and fallback.bytes_match,
        .allow_allocations = allow.allocations,
        .fallback_allocations = fallback.allocations,
        .allow_shrink_calls = allow.shrink_calls,
        .fallback_shrink_calls = fallback.shrink_calls,
        .shrink_new_len = allow.shrink_new_len,
        .matching_prefix = matching_prefix,
        .shrink_caused_extra_allocation = shrink_caused_extra_allocation,
    });
}
const ObserverBounds = struct {
    empty_len: usize,
    short_bytes_match: bool,
    limit_len: usize,
    limit_bytes_match: bool,
};
test "TTB content and path conversion allocation failures clean up: observer bounds and empty content" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = std.testing.allocator;
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "observer.bin", .data = "" });
    const empty = try fileBytes(a, tmp.dir, "observer.bin");
    defer a.free(empty);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "observer.bin", .data = "alpha" });
    const short = try fileBytes(a, tmp.dir, "observer.bin");
    defer a.free(short);
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, fileBytes(failing.allocator(), tmp.dir, "observer.bin"));
    const data: [4097]u8 = @splat('x');
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "observer.bin", .data = data[0..4096] });
    const limit = try fileBytes(a, tmp.dir, "observer.bin");
    defer a.free(limit);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "observer.bin", .data = &data });
    try std.testing.expectError(error.StreamTooLong, fileBytes(a, tmp.dir, "observer.bin"));
    try observer_snap.snap(@src(),
        \\core.tool_text_boundaries_test.ObserverBounds
        \\  .empty_len: usize = 0
        \\  .short_bytes_match: bool = true
        \\  .limit_len: usize = 4096
        \\  .limit_bytes_match: bool = true
    ).expectEqual(ObserverBounds{ .empty_len = empty.len, .short_bytes_match = std.mem.eql(u8, short, "alpha"), .limit_len = limit.len, .limit_bytes_match = std.mem.eql(u8, limit, data[0..4096]) });
}
// Observe the real allocator unchanged: declining resize in the only test
// would hide path-length-dependent remap success in production.
const PathAllocTrace = struct {
    backing: A,
    moves: usize = 0,

    fn allocator(self: *@This()) A {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        return self.backing.rawAlloc(len, alignment, ret_addr);
    }
    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ret_addr: usize) bool {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.moves += 1;
        return self.backing.rawResize(memory, alignment, len, ret_addr);
    }
    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ret_addr: usize) ?[*]u8 {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.moves += 1;
        return self.backing.rawRemap(memory, alignment, len, ret_addr);
    }
    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.backing.rawFree(memory, alignment, ret_addr);
    }
};

test "ttbrf path builders never resize or remap across base lengths" {
    const pi_exec = @import("tools/pi_exec.zig");
    const a = std.testing.allocator;
    for (0..65) |padding| {
        const base = if (pi_exec.is_windows) "C:\\base\\" else "/base/";
        const pad: [64]u8 = @splat('p');
        var path: [160]u8 = undefined;
        const cwd = try std.fmt.bufPrint(&path, "{s}{s}", .{ base, pad[0..padding] });
        var trace: PathAllocTrace = .{ .backing = a };
        const alloc = trace.allocator();
        const target = try pi_exec.target(alloc, "@file-a\xed\xa0\x80z.txt", cwd, cwd);
        defer target.deinit(alloc);
        const host = try pi_exec.hostPath(alloc, target.abs);
        defer alloc.free(host);
        try std.testing.expect(std.mem.endsWith(u8, host, "file-a\xef\xbf\xbdz.txt"));
        try std.testing.expectEqual(@as(usize, 0), trace.moves);
    }
}

// Fresh files for every injected allocation failure. Sweep the last directory's
// length, rather than relying on the checkout's absolute path or heap layout.
const LongPathFixture = struct {
    tmp: std.testing.TmpDir,
    dir: std.Io.Dir,

    fn init() !@This() { return initPadding(0); }

    fn initPadding(padding: usize) !@This() {
        if (padding > 64) return error.InvalidPadding;
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const base = "ttbrf-dir-0/ttbrf-dir-1/ttbrf-dir-2/ttbrf-dir-3/ttbrf-dir-4/ttbrf-dir-5/ttbrf-dir-6/ttbrf-dir-7";
        var buffer: [base.len + 64]u8 = undefined;
        @memcpy(buffer[0..base.len], base);
        @memset(buffer[base.len..][0..padding], 'p');
        const path = buffer[0 .. base.len + padding];
        try iog.makePath(tmp.dir, path);
        var dir = try tmp.dir.openDir(iog.get(), path, .{});
        errdefer dir.close(iog.get());
        const absolute = try iog.realpathAlloc(std.testing.allocator, dir, ".");
        defer std.testing.allocator.free(absolute);
        try std.testing.expect(absolute.len >= 128);
        return .{ .tmp = tmp, .dir = dir };
    }

    fn deinit(self: *@This()) void {
        self.dir.close(iog.get());
        self.tmp.cleanup();
    }
};

fn longFileRow(a: A, padding: usize) !void {
    var fixture = try LongPathFixture.initPadding(padding);
    defer fixture.deinit();
    // args.pi == null means unresolved, not native: context(cwd).pi is set.
    // Keep every exact round-trip assertion and the real backing allocator.
    try fileRowIn(a, 0, false, fixture.dir);
}

// Plain success sweep: the real allocator keeps its in-place resize/remap
// success paths, with every round-trip assertion and the leak check, at every
// base-path length. Failure injection is the resize-declined sweep below.
test "ttbrf long path unresolved Pi round trip succeeds at every base length" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    for (0..65) |padding| try longFileRow(std.testing.allocator, padding);
}

// Every resize/remap is declined, so every growth becomes an allocation and
// every allocation failure point is enumerated deterministically.
test "ttbrf long path unresolved Pi round trip with resize declined cleans up" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    for (0..65) |padding| {
        var backing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
        try std.testing.checkAllAllocationFailures(backing.allocator(), longFileRow, .{padding});
    }
}

test "ttbrf long path standalone owned handoff precedes the actual open" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    // Diagnostic-only PiPath is still standalone (Call.read_target == null).
    // targetOf first duplicates its abs, so capture that allocation's identity.
    // Never inspect bytes in rawFree: Allocator.free may already poison them.
    // Forward alloc/resize/remap unchanged, preserving the original heap behavior.
    const Trace = struct {
        backing: A,
        target_ptr: ?[*]u8 = null,
        target_len: usize = 0,
        opens: usize = 0,
        released_before_open: bool = false,
        race_hook: guard.RaceHook = .{ .vt = &guard.RaceHook.Bind(@This(), opened).vt },

        fn opened(self: *@This(), _: std.Io.Dir, _: []const u8) !void {
            self.opens += 1;
        }
        fn allocator(self: *@This()) A {
            return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
        }
        fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const ptr = self.backing.rawAlloc(len, alignment, ret_addr) orelse return null;
            if (self.target_ptr == null) {
                self.target_ptr = ptr;
                self.target_len = len;
            }
            return ptr;
        }
        fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.backing.rawResize(memory, alignment, new_len, ret_addr);
        }
        fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.backing.rawRemap(memory, alignment, new_len, ret_addr);
        }
        fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.target_ptr) |ptr| {
                if (self.opens == 0 and memory.ptr == ptr) self.released_before_open = true;
            }
            self.backing.rawFree(memory, alignment, ret_addr);
        }
    };
    const a = std.testing.allocator;
    var fixture = try LongPathFixture.init();
    defer fixture.deinit();
    var cwd_guard = try guard.CwdGuard.enter(fixture.dir);
    defer cwd_guard.deinit();
    const row = rows[0];
    try fixture.dir.writeFile(iog.get(), .{ .sub_path = row.physical, .data = row.bytes });
    const cwd = try iog.realpathAlloc(a, fixture.dir, ".");
    defer a.free(cwd);
    const abs = try joinExact(a, cwd, row.name);
    defer a.free(abs);
    var trace: Trace = .{ .backing = a };
    var race_guard = guard.installRaceHook(&trace.race_hook);
    defer race_guard.deinit();
    const read = tools.read.Handler.init(.{ .alloc = trace.allocator(), .max_bytes = 4096 });
    const result = try read.run(.{ .id = "handoff", .kind = .read, .src = .model, .at_ms = 0, .context = context(cwd), .args = .{ .read = .{ .path = row.name, .pi = .{ .shown = row.name, .abs = abs } } } }, noop.sink());
    defer read.deinitResult(result);
    try std.testing.expectEqual(abs.len, trace.target_len);
    try std.testing.expect(result.final == .ok);
    try std.testing.expectEqualSlices(u8, row.bytes, result.out[0].chunk);
    const summary = try std.fmt.allocPrint(a, "opens={d};original-released-before-open={}", .{ trace.opens, trace.released_before_open });
    defer a.free(summary);
    const oh = @import("ohsnap"){};
    try oh.snap(@src(),
        \\[]u8
        \\  "opens=1;original-released-before-open=true"
    ).expectEqual(summary);
}

fn longNativeRead(a: A) !void {
    var fixture = try LongPathFixture.init();
    defer fixture.deinit();
    var cwd_guard = try guard.CwdGuard.enter(fixture.dir);
    defer cwd_guard.deinit();
    try fixture.dir.writeFile(iog.get(), .{ .sub_path = "native.txt", .data = "keep" });
    try fixture.dir.writeFile(iog.get(), .{ .sub_path = "absent\u{2019}s.txt", .data = "secret" });
    const cwd = try iog.realpathAlloc(a, fixture.dir, ".");
    defer a.free(cwd);
    const native: tools.Call.Context = .{ .cwd = cwd, .session_id = "ttbrf-native" };
    const read = tools.read.Handler.init(.{ .alloc = a, .max_bytes = 4096 });
    const result = try read.run(.{ .id = "native", .kind = .read, .src = .model, .at_ms = 0, .context = native, .args = .{ .read = .{ .path = "native.txt" } } }, noop.sink());
    defer read.deinitResult(result);
    try std.testing.expect(result.final == .ok);
    try std.testing.expectEqualStrings("keep", result.out[0].chunk);
    if (read.run(.{ .id = "missing", .kind = .read, .src = .model, .at_ms = 0, .context = native, .args = .{ .read = .{ .path = "absent's.txt" } } }, noop.sink())) |unexpected| {
        defer read.deinitResult(unexpected);
        return error.TestUnexpectedResult;
    } else |err| switch (err) {
        error.NotFound => {},
        else => return err,
    }
}

test "ttbrf long path native read never selects Pi aliases and propagates allocation failures" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    try std.testing.checkAllAllocationFailures(std.testing.allocator, longNativeRead, .{});
}

fn editNotFound(a: A) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd_guard = try guard.CwdGuard.enter(tmp.dir);
    defer cwd_guard.deinit();
    const cwd = try iog.realpathAlloc(a, iog.cwd(), ".");
    defer a.free(cwd);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "target.txt", .data = "a\xef\xbf\xbdz" });
    const edit = tools.edit.Handler.init(.{ .alloc = a, .max_bytes = 4096 });
    const er = try edit.run(.{ .id = "e", .kind = .edit, .src = .model, .at_ms = 0, .context = context(cwd), .args = .{ .edit = .{ .path = "target.txt", .edits = &.{.{ .oldText = "a\xed\xa0\x80z", .newText = "changed" }} } } }, noop.sink());
    defer edit.deinitResult(er);
    try std.testing.expect(er.final == .failed);
    try std.testing.expectEqualSlices(u8, "Could not find the exact text in target.txt. The old text must match exactly including all whitespace and newlines.", er.out[0].chunk);
    const body = try fileBytes(a, tmp.dir, "target.txt");
    defer a.free(body);
    try std.testing.expectEqualSlices(u8, "a\xef\xbf\xbdz", body);
}
test "TTB edit lone oldText remains distinct and returns actual Pi not found" {
    try editNotFound(std.testing.allocator);
}
/// Allocation-failure sweep over a resize-declining backing, as in
/// `session/c06_thinking_history_test.zig`: whether an in-place remap succeeds
/// depends on the heap layout, and on GitHub's Windows runners the same remap
/// (the edit error text growing, the write row's path shrinking) succeeded in
/// one pass and failed in the next, so std's checker reported
/// NondeterministicMemoryUsage. The plain run keeps the in-place path exercised.
fn sweepDeclining(comptime scenario: anytype, extra: anytype) !void {
    var backing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(backing.allocator(), scenario, extra);
    try @call(.auto, scenario, .{std.testing.allocator} ++ extra);
}
test "TTB edit not found allocation failures preserve file" {
    try sweepDeclining(editNotFound, .{});
}
const RunnerFn = @typeInfo(@FieldType(tools.bash.Runner.Vt, "run")).pointer.child;
const Launch = @typeInfo(RunnerFn).@"fn".param_types[2].?;
const RunOut = @typeInfo(@typeInfo(RunnerFn).@"fn".return_type.?).error_union.payload;
const Probe = struct {
    runner: tools.bash.Runner = .{ .vt = &tools.bash.Runner.Bind(@This(), run).vt },
    expected: []const u8,
    stdin: bool,
    called: bool = false,
    environment: bool = false,
    executable: bool = false,
    fn run(self: *@This(), _: tools.bash.Handler, launch: Launch) tools.bash.Err!RunOut {
        self.called = true;
        if (self.environment) {
            if (@hasField(Launch, "env_block")) {
                const block = launch.env_block orelse return error.InvalidArgs;
                if (std.mem.indexOf(u8, block, "PI_PROVIDER=p\xef\xbf\xbd\x00") == null or std.mem.indexOf(u8, block, "PI_MODEL=m\xef\xbf\xbd\x00") == null) return error.InvalidArgs;
                // The raw prepared Map must retain its original JS units.
                if (!std.mem.eql(u8, launch.env.get("PI_PROVIDER") orelse return error.InvalidArgs, "p\xed\xa0\x80")) return error.InvalidArgs;
            } else {
                // Preceding shipping Windows builder serializes these exact Map
                // bytes with strict utf8ToUtf16; raw lone units cannot launch.
                if (!std.mem.eql(u8, launch.env.get("PI_PROVIDER") orelse return error.InvalidArgs, "p\xef\xbf\xbd")) return error.InvalidArgs;
            }
            return error.Denied;
        }
        if (self.executable) {
            if (!std.mem.eql(u8, launch.argv[0], "C:\\fixture\\selected\xef\xbf\xbd\\bash.exe")) return error.InvalidArgs;
            if (!std.mem.eql(u8, launch.cwd orelse return error.InvalidArgs, "C:/fixture/cwd\xef\xbf\xbd")) return error.InvalidArgs;
        }
        const actual = if (self.stdin) launch.stdin orelse return error.InvalidArgs else launch.argv[2];
        if (!std.mem.eql(u8, self.expected, actual)) return error.InvalidArgs;
        return error.Denied;
    }
};

fn environmentRow(a: A) !void {
    const Env = @import("providers/proc_transport.zig").EnvPair;
    const argv_env = [_]Env{.{ .key = "PATH", .val = "C:\\fixture" }};
    var probe: Probe = .{ .expected = "", .stdin = false, .environment = true };
    const handler = tools.bash.Handler.init(.{ .alloc = a, .max_bytes = 4096, .runner = &probe.runner, .command_probe = .{ .env = &argv_env, .files = &.{"C:\\fixture\\bash.exe"} } });
    var ctx = context("C:/fixture");
    ctx.pi.?.provider = "p\xed\xa0\x80";
    ctx.pi.?.model = "m\xed\xb0\x80";
    const observed: anyerror = if (handler.run(.{ .id = "env", .kind = .bash, .src = .model, .at_ms = 0, .context = ctx, .args = .{ .bash = .{ .cmd = "safe text" } } }, noop.sink())) |res| blk: {
        handler.deinitResult(res);
        break :blk error.UnexpectedSuccess;
    } else |err| err;
    if (observed == error.OutOfMemory) return error.OutOfMemory;
    try std.testing.expect(observed == error.Denied);
    try std.testing.expect(probe.called);
}
test "TTB environment preceding-handler encoding RED" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    try environmentRow(std.testing.allocator);
}
fn bashRow(a: A, index: usize, stdin: bool) !void {
    const row = rows[index];
    var probe: Probe = .{ .expected = row.bytes, .stdin = stdin };
    const Env = @import("providers/proc_transport.zig").EnvPair;
    const argv_env = [_]Env{.{ .key = "PATH", .val = "C:\\fixture" }};
    const stdin_env = [_]Env{.{ .key = "PATH", .val = "C:\\Windows\\System32" }};
    const handler = tools.bash.Handler.init(.{ .alloc = a, .max_bytes = 4096, .runner = &probe.runner, .command_probe = if (stdin) .{ .env = &stdin_env, .files = &.{"C:\\Windows\\System32\\bash.exe"} } else .{ .env = &argv_env, .files = &.{"C:\\fixture\\bash.exe"} } });
    const call: tools.Call = .{ .id = "b", .kind = .bash, .src = .model, .at_ms = 0, .context = context("C:/fixture"), .args = .{ .bash = .{ .cmd = row.input } } };
    const observed: anyerror = if (handler.run(call, noop.sink())) |res| blk: {
        defer handler.deinitResult(res);
        if (!stdin and index == 4) {
            try std.testing.expect(res.final == .failed);
            try std.testing.expectEqualSlices(u8, "The argument 'args[1]' must be a string without null bytes. Received 'a\\x00z'", res.out[0].chunk);
            try std.testing.expect(!probe.called);
            return;
        }
        break :blk error.UnexpectedSuccess;
    } else |err| err;
    if (observed == error.OutOfMemory) return error.OutOfMemory;
    if (!stdin and index == 4) {
        try std.testing.expect(observed == error.InvalidArgs);
        try std.testing.expect(!probe.called);
    } else {
        try std.testing.expect(observed == error.Denied);
        try std.testing.expect(probe.called);
    }
}
test "TTB actual bash handler selects and encodes argv versus stdin" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    for (rows, 0..) |_, i| {
        try bashRow(std.testing.allocator, i, false);
        try bashRow(std.testing.allocator, i, true);
    }
}
test "TTB bash command conversion allocation failures release launch" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    try std.testing.checkAllAllocationFailures(std.testing.allocator, bashRow, .{ 0, false });
    try std.testing.checkAllAllocationFailures(std.testing.allocator, bashRow, .{ 0, true });
}

test "TTB native write retains raw bytes and malformed Pi content cannot truncate" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd_guard = try guard.CwdGuard.enter(tmp.dir);
    defer cwd_guard.deinit();
    const cwd = try iog.realpathAlloc(a, iog.cwd(), ".");
    defer a.free(cwd);
    const handler = tools.write.Handler.init(.{ .alloc = a });
    const native = try handler.run(.{ .id = "n", .kind = .write, .src = .model, .at_ms = 0, .args = .{ .write = .{ .path = "native.txt", .content = rows[0].input } } }, noop.sink());
    defer handler.deinitResult(native);
    const body = try fileBytes(a, tmp.dir, "native.txt");
    defer a.free(body);
    try std.testing.expectEqualSlices(u8, rows[0].input, body);
    try std.testing.expectError(error.InvalidArgs, handler.run(.{ .id = "p", .kind = .write, .src = .model, .at_ms = 0, .context = context(cwd), .args = .{ .write = .{ .path = "native.txt", .content = "\xff" } } }, noop.sink()));
    const after = try fileBytes(a, tmp.dir, "native.txt");
    defer a.free(after);
    try std.testing.expectEqualSlices(u8, rows[0].input, after);
}

test "TTB host encoding exceeds helper cap and does not split scalar pairs" {
    const a = std.testing.allocator;
    const cap = @import("jstext.zig").max_text_bytes;
    const input = try a.alloc(u8, cap + 9);
    defer a.free(input);
    @memset(input, 'x');
    @memcpy(input[cap - 2 ..][0..4], "\xf0\x90\x80\x80");
    @memcpy(input[cap + 2 ..][0..3], "\xed\xa0\x80");
    const encoded = try @import("tools/pi_exec.zig").hostText(a, input);
    defer a.free(encoded);
    try std.testing.expectEqual(input.len, encoded.len);
    try std.testing.expectEqualSlices(u8, "\xf0\x90\x80\x80\xef\xbf\xbdxxxx", encoded[cap - 2 ..]);
}

test "TTB missing read reports Node converted system-error path after host probes" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd_guard = try guard.CwdGuard.enter(tmp.dir);
    defer cwd_guard.deinit();
    const cwd = try iog.realpathAlloc(a, iog.cwd(), ".");
    defer a.free(cwd);
    const handler = tools.read.Handler.init(.{ .alloc = a, .max_bytes = 4096 });
    const res = try handler.run(.{ .id = "r", .kind = .read, .src = .model, .at_ms = 0, .context = context(cwd), .args = .{ .read = .{ .path = "missing\xed\xa0\x80" } } }, noop.sink());
    defer handler.deinitResult(res);
    try std.testing.expect(res.final == .failed);
    try std.testing.expect(std.mem.indexOf(u8, res.out[0].chunk, "missing\xef\xbf\xbd") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.out[0].chunk, "missing\xed\xa0\x80") == null);
}

fn diagnosticRow(a: A, index: usize) !void {
    const row = @import("tool_text_diagnostic_cases.zig").rows[index];
    const message = try @import("tools/pi_exec.zig").nulError(a, "path", row.input);
    defer a.free(message);
    try std.testing.expectEqualSlices(u8, row.expected, message);
}
test "TTB eighteen actual Node NUL path diagnostic byte vectors" {
    for (@import("tool_text_diagnostic_cases.zig").rows, 0..) |_, i| try diagnosticRow(std.testing.allocator, i);
}
test "TTB bounded diagnostic allocation failures clean up" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, diagnosticRow, .{7});
    try std.testing.checkAllAllocationFailures(std.testing.allocator, diagnosticRow, .{13});
    try std.testing.checkAllAllocationFailures(std.testing.allocator, diagnosticRow, .{17});
}

fn nulPathRow(a: A, kind: tools.Kind) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd_guard = try guard.CwdGuard.enter(tmp.dir);
    defer cwd_guard.deinit();
    const cwd = try iog.realpathAlloc(a, iog.cwd(), ".");
    defer a.free(cwd);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "sentinel", .data = "keep" });
    const args: tools.Call.Args = switch (kind) {
        .read => .{ .read = .{ .path = "sentinel\x00" } },
        .write => .{ .write = .{ .path = "sentinel\x00", .content = "changed" } },
        .edit => .{ .edit = .{ .path = "sentinel\x00", .edits = &.{.{ .oldText = "keep", .newText = "changed" }} } },
        else => return error.InvalidTestKind,
    };
    const call: tools.Call = .{ .id = "nul", .kind = kind, .src = .model, .at_ms = 0, .context = context(cwd), .args = args };
    const result = switch (kind) {
        .read => try tools.read.Handler.init(.{ .alloc = a, .max_bytes = 4096 }).run(call, noop.sink()),
        .write => try tools.write.Handler.init(.{ .alloc = a }).run(call, noop.sink()),
        .edit => try tools.edit.Handler.init(.{ .alloc = a, .max_bytes = 4096 }).run(call, noop.sink()),
        else => return error.InvalidTestKind,
    };
    defer shared.deinitResult(a, result);
    try std.testing.expect(result.final == .failed);
    try std.testing.expect(result.final.failed.kind == .invalid_args);
    try std.testing.expect(std.mem.startsWith(u8, result.out[0].chunk, "The argument 'path' must be a string, Uint8Array, or URL without null bytes. Received "));
    const body = try fileBytes(a, tmp.dir, "sentinel");
    defer a.free(body);
    try std.testing.expectEqualSlices(u8, "keep", body);
}
test "TTB NUL path actual handlers refuse without touching truncated sentinel" {
    inline for (.{ tools.Kind.read, tools.Kind.write, tools.Kind.edit }) |kind| try nulPathRow(std.testing.allocator, kind);
}
test "TTB NUL path handler allocation failures clean up" {
    inline for (.{ tools.Kind.read, tools.Kind.write, tools.Kind.edit }) |kind| try sweepDeclining(nulPathRow, .{kind});
}

fn environmentBlockRow(a: A) !void {
    var env: std.process.Environ.Map = .init(a);
    defer env.deinit();
    // Original JS UTF-16 key order is high, low, replacement. All three survive
    // Node's encoding and libuv's environment-block sort as distinct entries.
    try env.put("synthetic\xed\xb0\x80", "low");
    try env.put("synthetic\xef\xbf\xbd", "replacement");
    try env.put("synthetic\xed\xa0\x80", "high");
    const block = try tools.bash.environmentBlock(a, &env, true);
    defer a.free(block);
    try std.testing.expectEqualSlices(u8, "synthetic\xef\xbf\xbd=high\x00synthetic\xef\xbf\xbd=low\x00synthetic\xef\xbf\xbd=replacement\x00\x00", block);
    try std.testing.expectEqual(@as(u32, 3), env.count());
    try std.testing.expectEqualSlices(u8, "low", env.get("synthetic\xed\xb0\x80").?);
    try std.testing.expectEqualSlices(u8, "high", env.get("synthetic\xed\xa0\x80").?);
    const native = try tools.bash.environmentBlock(a, &env, false);
    defer a.free(native);
    try std.testing.expectEqualSlices(u8, "synthetic\xed\xb0\x80=low\x00synthetic\xef\xbf\xbd=replacement\x00synthetic\xed\xa0\x80=high\x00\x00", native);
}

test "TTB Windows environment shipping block retains encoded duplicate names" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    try environmentBlockRow(std.testing.allocator);
}

test "TTB environment block and actual launch allocation failures clean up" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    try std.testing.checkAllAllocationFailures(std.testing.allocator, environmentBlockRow, .{});
    try std.testing.checkAllAllocationFailures(std.testing.allocator, environmentRow, .{});
}

test "TTB Windows environment preserves prepared case precedence and rejects malformed entries" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var env: std.process.Environ.Map = .init(a);
    defer env.deinit();
    try env.put("syntheticCase", "first");
    try env.put("SYNTHETICCASE", "selected");
    const block = try tools.bash.environmentBlock(a, &env, true);
    defer a.free(block);
    try std.testing.expectEqualSlices(u8, "syntheticCase=selected\x00\x00", block);
    try env.put("bad", "\xff");
    try std.testing.expectError(error.InvalidArgs, tools.bash.environmentBlock(a, &env, true));
    try env.put("bad", "n\x00ul");
    try std.testing.expectError(error.InvalidArgs, tools.bash.environmentBlock(a, &env, true));
}

fn selectedExecutableRow(a: A) !void {
    const Env = @import("providers/proc_transport.zig").EnvPair;
    const raw = "C:\\fixture\\selected\xed\xa0\x80";
    const argv_env = [_]Env{.{ .key = "PATH", .val = raw }};
    var probe: Probe = .{ .expected = "safe text", .stdin = false, .executable = true };
    const handler = tools.bash.Handler.init(.{ .alloc = a, .max_bytes = 4096, .runner = &probe.runner, .command_probe = .{ .env = &argv_env, .files = &.{raw ++ "\\bash.exe"} } });
    const observed: anyerror = if (handler.run(.{ .id = "selected", .kind = .bash, .src = .model, .at_ms = 0, .context = context("C:/fixture/cwd\xed\xb0\x80"), .args = .{ .bash = .{ .cmd = "safe text" } } }, noop.sink())) |res| blk: {
        handler.deinitResult(res);
        break :blk error.UnexpectedSuccess;
    } else |err| err;
    if (observed == error.OutOfMemory) return error.OutOfMemory;
    try std.testing.expect(observed == error.Denied);
    try std.testing.expect(probe.called);
}

test "TTB selected executable preceding-handler encoding RED" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    try selectedExecutableRow(std.testing.allocator);
}

test "TTB selected executable and cwd allocation failures clean up" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    try std.testing.checkAllAllocationFailures(std.testing.allocator, selectedExecutableRow, .{});
}
