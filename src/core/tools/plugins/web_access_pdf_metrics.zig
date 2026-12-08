//! PDFjs base-font metrics, Copyright 2012/2015 Mozilla Foundation.
//! Apache-2.0: https://www.apache.org/licenses/LICENSE-2.0 .
//! Immutable ada343803945d977b9a1be8e72184b0422f8e5d1 inputs and exact SHA256s
//! are checked by web_access_pdf_metrics.py; the generated binary is static.
//! evaluator.js4267-4321: getBaseFontMetrics/buildCharCodeToWidth.
const std = @import("std");
const credential = @import("web_access_credential.zig");
const data = @embedFile("web_access_pdf_metrics.bin");
const Allocator = std.mem.Allocator;

fn word(comptime T: type, offset: usize) T {
    return std.mem.readInt(T, data[offset..][0..@sizeOf(T)], .little);
}
fn get(key: []const u8) ?[]const u8 {
    var lo: usize = 0;
    var hi: usize = word(u32, 8);
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const offset: usize = word(u32, 12 + mid * 4);
        const key_len: usize = word(u16, offset);
        const value_len: usize = word(u16, offset + 2);
        const name = data[offset + 4 ..][0..key_len];
        switch (std.mem.order(u8, name, key)) {
            .lt => lo = mid + 1,
            .gt => hi = mid,
            .eq => return data[offset + 4 + key_len ..][0..value_len],
        }
    }
    return null;
}
fn lookup(prefix: u8, name: []const u8) ?[]const u8 {
    // The generator records and bounds every static key below this capacity.
    var key: [512]u8 = undefined;
    if (name.len + 1 > key.len) return null;
    key[0] = prefix;
    @memcpy(key[1..][0..name.len], name);
    return get(key[0 .. name.len + 1]);
}
pub fn encodingGlyph(name: []const u8, byte: u8) []const u8 {
    var key: [512]u8 = undefined;
    if (name.len + 3 > key.len) return "";
    key[0] = 'E';
    @memcpy(key[1..][0..name.len], name);
    key[1 + name.len] = 0;
    key[2 + name.len] = byte;
    return get(key[0 .. name.len + 3]) orelse "";
}
pub const Metrics = struct {
    name: []const u8,
    default_width: f64,
    pub fn glyph(self: Metrics, name: []const u8) ?f64 {
        var key: [512]u8 = undefined;
        if (self.name.len + name.len + 2 > key.len) return null;
        key[0] = 'M';
        @memcpy(key[1..][0..self.name.len], self.name);
        key[1 + self.name.len] = 0;
        @memcpy(key[2 + self.name.len ..][0..name.len], name);
        const value = get(key[0 .. self.name.len + name.len + 2]) orelse return null;
        return @floatFromInt(std.mem.readInt(u16, value[0..2], .little));
    }
};
pub fn prepare(a: Allocator, raw_name: []const u8) Allocator.Error!Metrics {
    // PDF names carry byte characters; this is normalizeFontName's comma/
    // underscore replacement and JS whitespace removal on that byte string.
    var normalized: std.ArrayList(u8) = .empty;
    defer normalized.deinit(a);
    for (raw_name) |byte| {
        if (credential.jsWhitespace(byte)) continue;
        try normalized.append(a, if (byte == ',' or byte == '_') '-' else byte);
    }
    const name = normalized.items;
    var canonical = lookup('S', name) orelse name;
    // Return only static names; normalized is temporary allocator storage.
    for ([_][]const u8{ "Courier", "Courier-Bold", "Courier-Oblique", "Courier-BoldOblique", "Helvetica", "Helvetica-Bold", "Helvetica-Oblique", "Helvetica-BoldOblique", "Times-Roman", "Times-Bold", "Times-Italic", "Times-BoldItalic", "Symbol", "ZapfDingbats" }) |known| {
        if (std.mem.eql(u8, canonical, known)) {
            canonical = known;
            break;
        }
    }
    var default = lookup('D', canonical);
    if (default == null) {
        const end = std.mem.indexOfScalar(u8, name, '-') orelse name.len;
        const family = name[0..end];
        canonical = if (lookup('R', family) != null or hasSerif(family)) "Times-Roman" else "Helvetica";
        default = lookup('D', canonical);
    }
    return .{ .name = canonical, .default_width = @floatFromInt(std.mem.readInt(u16, default.?[0..2], .little)) };
}

fn hasSerif(name: []const u8) bool {
    if (name.len < 5) return false;
    for (0..name.len - 4) |i| if (std.ascii.eqlIgnoreCase(name[i..][0..5], "serif")) return true;
    return false;
}
