//! UTF-8 decoding shared by Fetch response text and SQLite TEXT values.
//! Both use replacement decoding; only Fetch removes a leading UTF-8 BOM.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub fn decode(alloc: Allocator, bytes: []const u8, strip_bom: bool) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var i: usize = if (strip_bom and std.mem.startsWith(u8, bytes, "\xef\xbb\xbf")) 3 else 0;
    while (i < bytes.len) {
        const first = bytes[i];
        if (first < 0x80) {
            try out.append(alloc, first);
            i += 1;
            continue;
        }
        const n: usize = if (first >= 0xc2 and first <= 0xdf) 2 else if (first >= 0xe0 and first <= 0xef) 3 else if (first >= 0xf0 and first <= 0xf4) 4 else 0;
        if (n == 0) {
            try out.appendSlice(alloc, "\xef\xbf\xbd");
            i += 1;
            continue;
        }
        var valid: usize = 1;
        while (valid < n and i + valid < bytes.len) : (valid += 1) {
            const c = bytes[i + valid];
            if (c < 0x80 or c > 0xbf) break;
            if (valid == 1 and ((first == 0xe0 and c < 0xa0) or (first == 0xed and c > 0x9f) or (first == 0xf0 and c < 0x90) or (first == 0xf4 and c > 0x8f))) break;
        }
        if (valid == n) {
            try out.appendSlice(alloc, bytes[i..][0..n]);
        } else {
            try out.appendSlice(alloc, "\xef\xbf\xbd");
        }
        i += valid;
    }
    return out.toOwnedSlice(alloc);
}
