//! Canonical-only Unicode17 decomposition for Pi read filename variants.
//! Data: tools/core05b_oracle/generate-nfd.mjs (Node25.9.0 Unicode17).
//! CCC records reuse the pinned UCD17 NFKC table, never its decompositions.
const std = @import("std");
const data = @embedFile("unicode_nfd_data.bin");
const ccc_data = @embedFile("unicode_nfkc_data.bin");
pub const max_bytes: usize = 1 << 20;

fn read32(bytes: []const u8, at: usize) usize {
    return @as(usize, bytes[at]) | (@as(usize, bytes[at + 1]) << 8) |
        (@as(usize, bytes[at + 2]) << 16) | (@as(usize, bytes[at + 3]) << 24);
}
fn read21(bytes: []const u8, at: usize) u21 {
    return @as(u21, bytes[at]) | (@as(u21, bytes[at + 1]) << 8) | (@as(u21, bytes[at + 2]) << 16);
}
fn find(bytes: []const u8, cp: u21, start: usize, count: usize, stride: usize) ?usize {
    var lo: usize = 0;
    var hi = count;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (read21(bytes, start + mid * stride) < cp) lo = mid + 1 else hi = mid;
    }
    const at = start + lo * stride;
    return if (lo < count and read21(bytes, at) == cp) at else null;
}
fn combiningClass(cp: u21) u8 {
    return if (find(ccc_data, cp, 24, read32(ccc_data, 8), 4)) |at| ccc_data[at + 3] else 0;
}
fn decompose(alloc: std.mem.Allocator, scalars: *std.ArrayList(u21), cp: u21) !void {
    if (cp >= 0xac00 and cp < 0xd7a4) {
        const s = cp - 0xac00;
        try scalars.append(alloc, 0x1100 + s / 588);
        try scalars.append(alloc, 0x1161 + s % 588 / 28);
        if (s % 28 != 0) try scalars.append(alloc, 0x11a7 + s % 28);
    } else if (find(data, cp, 12, read32(data, 8), 6)) |at| {
        const offset = @as(usize, data[at + 3]) | (@as(usize, data[at + 4]) << 8);
        const pool_at = 12 + read32(data, 8) * 6;
        const view = try std.unicode.Utf8View.init(data[pool_at + offset ..][0..data[at + 5]]);
        var it = view.iterator();
        while (it.nextCodepoint()) |value| try scalars.append(alloc, value);
    } else try scalars.append(alloc, cp);
}
fn order(alloc: std.mem.Allocator, scalars: []u21) !void {
    var scratch: []u21 = &.{};
    defer alloc.free(scratch);
    var start: usize = 0;
    while (start < scalars.len) {
        if (combiningClass(scalars[start]) == 0) { start += 1; continue; }
        var end = start + 1;
        var last = combiningClass(scalars[start]);
        var unsorted = false;
        while (end < scalars.len) : (end += 1) {
            const ccc = combiningClass(scalars[end]);
            if (ccc == 0) break;
            unsorted = unsorted or ccc < last;
            last = ccc;
        }
        if (unsorted) {
            // Stable counting sort, bounded linear work even for long mark runs.
            if (scratch.len == 0) scratch = try alloc.alloc(u21, scalars.len);
            var counts: [256]usize = @splat(0);
            for (scalars[start..end]) |cp| counts[combiningClass(cp)] += 1;
            var offset: usize = 0;
            for (&counts) |*count| { const n = count.*; count.* = offset; offset += n; }
            for (scalars[start..end]) |cp| {
                const ccc = combiningClass(cp);
                scratch[counts[ccc]] = cp;
                counts[ccc] += 1;
            }
            @memcpy(scalars[start..end], scratch[0 .. end - start]);
        }
        start = end;
    }
}
pub fn normalize(alloc: std.mem.Allocator, utf8: []const u8) ![]u8 {
    if (utf8.len > max_bytes) return error.TooLarge;
    const view = std.unicode.Utf8View.init(utf8) catch return error.InvalidUtf8;
    var scalars: std.ArrayList(u21) = .empty;
    defer scalars.deinit(alloc);
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| try decompose(alloc, &scalars, cp);
    try order(alloc, scalars.items);
    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(alloc);
    for (scalars.items) |cp| {
        var bytes: [4]u8 = undefined;
        const n = try std.unicode.utf8Encode(cp, &bytes);
        try output.appendSlice(alloc, bytes[0..n]);
    }
    return output.toOwnedSlice(alloc);
}
