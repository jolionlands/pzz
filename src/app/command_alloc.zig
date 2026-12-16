//! Command allocations can outlive the worker thread that produced them.
//! Give large request buffers their own pages so freeing one cannot raise
//! the C heap's threshold for retaining the next large request.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

const page_cutoff = 128 * 1024;

pub const allocator: Allocator = .{
    .ptr = undefined,
    .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free },
};

fn backing(len: usize) Allocator {
    return if (len >= page_cutoff) std.heap.page_allocator else std.heap.c_allocator;
}

fn alloc(_: *anyopaque, len: usize, alignment: Alignment, ra: usize) ?[*]u8 {
    return backing(len).rawAlloc(len, alignment, ra);
}

// The caller supplies the current length when freeing. A change of owner
// needs allocate-copy-free, which Allocator.realloc handles on refusal.
fn resize(_: *anyopaque, buf: []u8, alignment: Alignment, len: usize, ra: usize) bool {
    if ((buf.len >= page_cutoff) != (len >= page_cutoff)) return false;
    return backing(buf.len).rawResize(buf, alignment, len, ra);
}

fn remap(_: *anyopaque, buf: []u8, alignment: Alignment, len: usize, ra: usize) ?[*]u8 {
    if ((buf.len >= page_cutoff) != (len >= page_cutoff)) return null;
    return backing(buf.len).rawRemap(buf, alignment, len, ra);
}

fn free(_: *anyopaque, buf: []u8, alignment: Alignment, ra: usize) void {
    backing(buf.len).rawFree(buf, alignment, ra);
}

test "command buffers keep contents and alignment across heap and page boundaries" {
    const a = allocator;
    var bytes = try a.alignedAlloc(u8, .@"64", page_cutoff - 1);
    defer a.free(bytes);
    @memset(bytes, 0x73);
    for ([_]usize{ page_cutoff, page_cutoff * 2, page_cutoff + 1, page_cutoff - 1, 16 }) |next| {
        if ((bytes.len >= page_cutoff) != (next >= page_cutoff)) {
            try std.testing.expect(!a.resize(bytes, next));
            try std.testing.expect(a.remap(bytes, next) == null);
        }
        const keep = @min(bytes.len, next);
        bytes = try a.realloc(bytes, next);
        try std.testing.expectEqual(@as(usize, 0), @intFromPtr(bytes.ptr) % 64);
        try std.testing.expect(std.mem.allEqual(u8, bytes[0..keep], 0x73));
        @memset(bytes[keep..], 0x73);
    }
}

test "command buffers can be released by another worker" {
    const Worker = struct {
        fn consume(bytes: []u8, intact: *bool) void {
            defer allocator.free(bytes);
            intact.* = std.mem.allEqual(u8, bytes, 0x4b);
        }
    };

    for ([_]usize{ 4096, page_cutoff, 3 * page_cutoff + 1 }) |size| {
        const bytes = try allocator.alloc(u8, size);
        @memset(bytes, 0x4b);
        var intact = false;
        const thread = std.Thread.spawn(.{}, Worker.consume, .{ bytes, &intact }) catch |err| {
            allocator.free(bytes);
            return err;
        };
        thread.join();
        try std.testing.expect(intact);
    }
}
