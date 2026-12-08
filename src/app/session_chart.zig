//! Session token breakdown, shared by native and Pi-profile command output.
const std = @import("std");

pub const Counts = struct {
    input: u64,
    cache_read: u64,
    cache_write: u64,
    output: u64,
};

pub fn write(out: *std.Io.Writer, counts: Counts, width: usize) !void {
    const values = [_]u64{ counts.input, counts.cache_read, counts.cache_write, counts.output };
    var total: u128 = 0;
    for (values) |n| total += n;
    if (total == 0) return out.writeAll("No token usage has been recorded in this session.\n");

    try out.print("Session token usage\n{d} tokens\n\n", .{total});
    const largest = std.mem.max(u64, &values);
    const digits: usize = std.fmt.count("{d}", .{largest});
    const bar_width = @min(32, width -| (25 + digits));
    for ([_][]const u8{ "Uncached input", "Cache read", "Cache write", "Output" }, values) |label, n| {
        const tenths = (@as(u128, n) * 1000 + total / 2) / total;
        try out.print("{s:<14} ", .{label});
        try out.splatByteAll(' ', digits - std.fmt.count("{d}", .{n}));
        try out.print("{d}  {d}.{d}%", .{ n, tenths / 10, tenths % 10 });
        if (bar_width >= 4 and n > 0) {
            const used: usize = @intCast((@as(u128, n) * bar_width + total / 2) / total);
            // Keep every bar on the same baseline, including zero counts.
            const pct_width = std.fmt.count("{d}.{d}%", .{ tenths / 10, tenths % 10 });
            try out.splatByteAll(' ', 8 - pct_width);
            for (0..used) |_| try out.writeAll("█");
        }
        try out.writeByte('\n');
    }
}

test "session chart preserves totals and omits bars on a narrow terminal" {
    var buf: [1024]u8 = undefined;
    var out = std.Io.Writer.fixed(&buf);
    try write(&out, .{ .input = 12, .cache_read = 0, .cache_write = 0, .output = 4 }, 72);
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "16 tokens") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "75.0%") != null);
    try std.testing.expectEqual(@as(usize, 32), std.mem.count(u8, out.buffered(), "█"));
    out = std.Io.Writer.fixed(&buf);
    try write(&out, .{ .input = std.math.maxInt(u64), .cache_read = 0, .cache_write = 0, .output = std.math.maxInt(u64) }, 32);
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "36893488147419103230 tokens") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "█") == null);
    out = std.Io.Writer.fixed(&buf);
    try write(&out, .{ .input = 0, .cache_read = 0, .cache_write = 0, .output = 0 }, 80);
    try std.testing.expect(std.mem.startsWith(u8, out.buffered(), "No token usage"));
}
