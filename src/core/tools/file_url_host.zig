//! File-URL authorities: checked WHATWG ASCII/IP parsing only.
//! Pi utils/paths.js:77-79 delegates to Node fileURLToPath (UTS #46).
//! Until that mapping is complete, refuse non-ASCII and every ACE label with
//! a named error rather than applying a partial mapping. Percent escapes are
//! checked before the gate so they cannot hide Unicode or an xn-- label.
const std = @import("std");
const url = @import("../whatwg_url.zig");
pub const Err = error{ OutOfMemory, InvalidFileUrl, UnsupportedFileUrlAuthority };

pub fn normalize(alloc: std.mem.Allocator, raw: []const u8) Err![]u8 {
    if (raw.len > 4096) return error.InvalidFileUrl;
    try checkSupported(raw);
    if (raw.len == 0) return alloc.dupe(u8, "");
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const input = try std.fmt.allocPrint(arena.allocator(), "file://{s}/", .{raw});
    const parsed = url.parse(arena.allocator(), input) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidUrl => return error.InvalidFileUrl,
    };
    return alloc.dupe(u8, parsed.hostname());
}

fn checkSupported(raw: []const u8) Err!void {
    var at: usize = 0;
    var prefix: [4]u8 = undefined;
    var prefix_len: usize = 0;
    while (at < raw.len) : (at += 1) {
        var byte = raw[at];
        if (byte == '%') {
            if (raw.len - at < 3) return error.InvalidFileUrl;
            const hi = std.fmt.charToDigit(raw[at + 1], 16) catch return error.InvalidFileUrl;
            const lo = std.fmt.charToDigit(raw[at + 2], 16) catch return error.InvalidFileUrl;
            byte = hi * 16 + lo;
            at += 2;
        }
        if (byte >= 0x80) return error.UnsupportedFileUrlAuthority;
        if (byte == '.') {
            prefix_len = 0;
        } else if (prefix_len < prefix.len) {
            prefix[prefix_len] = std.ascii.toLower(byte);
            prefix_len += 1;
            if (prefix_len == prefix.len and std.mem.eql(u8, &prefix, "xn--"))
                return error.UnsupportedFileUrlAuthority;
        }
    }
}
