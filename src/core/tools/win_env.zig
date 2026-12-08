//! The UTF-16 environment block handed to CreateProcessW.
//!
//! The non-Pi (native) block keeps its terminating sentinel unit; Pi's builder already supplies the
//! complete double-NUL block, so it gets a plain conversion. The two allocations have different
//! lengths, and each must be freed with the length it was allocated with: freeing the sentinel
//! allocation through a plain `[]u16` frees one unit too few (`free ... mismatches allocation`).
const std = @import("std");

pub const Wide = union(enum) {
    plain: []u16,
    sentinel: [:0]u16,

    pub fn ptr(self: Wide) [*]u16 {
        return switch (self) {
            .plain => |w| w.ptr,
            .sentinel => |w| w.ptr,
        };
    }

    pub fn deinit(self: Wide, alloc: std.mem.Allocator) void {
        switch (self) {
            .plain => |w| alloc.free(w),
            .sentinel => |w| alloc.free(w),
        }
    }
};

pub fn wide(alloc: std.mem.Allocator, block: []const u8, pi_env: bool) !Wide {
    if (pi_env) return .{ .plain = try std.unicode.utf8ToUtf16LeAlloc(alloc, block) };
    return .{ .sentinel = try std.unicode.utf8ToUtf16LeAllocZ(alloc, block) };
}

test "C06 the native environment block keeps its sentinel and frees with its allocated length" {
    const a = std.testing.allocator;
    const block = "A=1\x00B=22\x00\x00";
    const native = try wide(a, block, false);
    defer native.deinit(a);
    try std.testing.expect(native == .sentinel);
    try std.testing.expectEqual(@as(u16, 0), native.sentinel[native.sentinel.len]);
    try std.testing.expectEqual(block.len, native.sentinel.len);
}

test "C06 the Pi environment block is converted as is and frees cleanly" {
    const a = std.testing.allocator;
    const block = "A=1\x00B=22\x00\x00";
    const pi = try wide(a, block, true);
    defer pi.deinit(a);
    try std.testing.expect(pi == .plain);
    try std.testing.expectEqual(block.len, pi.plain.len);
    try std.testing.expectEqual(@as(u16, 'A'), pi.ptr()[0]);
}

test "C06 a large block frees with the allocator's recorded length" {
    // The failing run had a 14017-unit block (28034 bytes) allocated as 14018 units.
    const a = std.testing.allocator;
    const block = try a.alloc(u8, 14017);
    defer a.free(block);
    @memset(block, 'x');
    const native = try wide(a, block, false);
    native.deinit(a);
}
