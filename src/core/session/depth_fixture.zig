//! Synthetic depth fixtures; imported by tests only.
const std = @import("std");

pub const levels = [_]usize{ 300, 100_000 };
pub const header = "{\"type\":\"session\",\"version\":3,\"id\":\"s\",\"timestamp\":\"2026-10-20T00:00:00.000Z\",\"cwd\":\"/synthetic\"}\n";

pub fn nested(alloc: std.mem.Allocator, count: usize) ![]u8 {
    const len = try std.math.add(usize, try std.math.mul(usize, count, 6), 1);
    const args = try alloc.alloc(u8, len);
    for (0..count) |i| @memcpy(args[i * 5 ..][0..5], "{\"x\":");
    args[count * 5] = '0';
    @memset(args[count * 5 + 1 ..], '}');
    return args;
}

pub fn value(alloc: std.mem.Allocator, count: usize) !std.json.Value {
    var result: std.json.Value = .null;
    for (0..count) |_| {
        var array: std.json.Array = .init(alloc);
        try array.append(result);
        result = .{ .array = array };
    }
    return result;
}

pub fn disk(alloc: std.mem.Allocator, args: []const u8) ![]u8 {
    return std.mem.concat(alloc, u8, &.{
        header,
        "{\"type\":\"message\",\"id\":\"a\",\"parentId\":null,\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"toolCall\",\"id\":\"tc\",\"name\":\"bash\",\"arguments\":",
        args,
        "}]}}\n",
    });
}
