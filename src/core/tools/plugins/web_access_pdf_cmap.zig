//! PDFjs CMap character boundaries and numeric ToUnicode keys are distinct.
//! Primary source: PDFjs bfe4cca47de4d6d3f506dfe244fbaf26c05f99ac,
//! src/core/cmap.js:301-322/431-556 and evaluator.js:4008-4062.
//! Storage belongs to the document arena. Expanded mapping work is bounded.
const std = @import("std");
const syntax = @import("web_access_pdf_parse.zig");
const Allocator = std.mem.Allocator;
const Error = syntax.Error;
const Parser = syntax.Parser;

pub const Code = struct { value: u32, len: usize };
const Range = struct { low: u32, high: u32, width: usize };

pub const Map = struct {
    alloc: Allocator,
    mappings: std.AutoHashMapUnmanaged(u32, []const u8) = .empty,
    ranges: std.ArrayList(Range) = .empty,
    identity: bool = false,
    unicode: bool,
    work: usize = 0,

    pub fn parse(alloc: Allocator, data: []const u8, unicode: bool) Error!Map {
        var result: Map = .{ .alloc = alloc, .unicode = unicode };
        var p: Parser = .{ .alloc = alloc, .data = data };
        var previous_name: ?[]const u8 = null;
        while (true) {
            const token = try p.next();
            if (token.kind == .eof) break;
            if (token.kind == .name) previous_name = token.bytes;
            if (token.kind != .word) continue;
            const Block = enum { space, bfchar, bfrange, cidchar, cidrange };
            const blocks = std.StaticStringMap(Block).initComptime(.{
                .{ "begincodespacerange", .space }, .{ "beginbfchar", .bfchar },
                .{ "beginbfrange", .bfrange },      .{ "begincidchar", .cidchar },
                .{ "begincidrange", .cidrange },
            });
            if (std.mem.eql(u8, token.bytes, "usecmap")) {
                const name = previous_name orelse return error.InvalidPdf;
                if (!isIdentity(name)) return error.UnsupportedFont;
                result.identity = true;
            }
            const block = blocks.get(token.bytes) orelse continue;
            const ending: []const u8 = switch (block) {
                .space => "endcodespacerange",
                .bfchar => "endbfchar",
                .bfrange => "endbfrange",
                .cidchar => "endcidchar",
                .cidrange => "endcidrange",
            };
            // PDFjs reads through the end operator, not the advisory count.
            while (true) {
                const first = try p.next();
                if (first.kind == .word and std.mem.eql(u8, first.bytes, ending)) break;
                if (first.kind != .string) return error.InvalidPdf;
                const low = try code(first.bytes);
                const second = try p.next();
                switch (block) {
                    .space => {
                        if (second.kind != .string or second.bytes.len != first.bytes.len) return error.InvalidPdf;
                        const high = try code(second.bytes);
                        if (high < low) return error.InvalidPdf;
                        if (result.ranges.items.len == 100_000) return error.PdfLimit;
                        try result.ranges.append(alloc, .{ .low = low, .high = high, .width = second.bytes.len });
                    },
                    .bfchar => {
                        if (second.kind != .string) return error.InvalidPdf;
                        if (unicode) try result.put(low, try unicodeText(alloc, second.bytes));
                    },
                    .cidchar => {
                        const destination = try number(second);
                        if (unicode) try result.put(low, try point(alloc, destination));
                    },
                    .bfrange, .cidrange => {
                        if (second.kind != .string) return error.InvalidPdf;
                        const high = try code(second.bytes);
                        if (high < low) return error.InvalidPdf;
                        const target = try p.value(0);
                        if (!unicode) continue;
                        const length = @as(u64, high) - low + 1;
                        const mapped_length = if (block == .bfrange and target == .array) @min(length, target.array.len) else length;
                        if (mapped_length > 100_000 - result.work) return error.PdfLimit;
                        if (block == .cidrange) {
                            const start = target.integer() orelse return error.InvalidPdf;
                            for (0..@intCast(length)) |i| try result.put(low + @as(u32, @intCast(i)), try point(alloc, start + i));
                        } else if (target == .array) {
                            for (0..@intCast(length)) |i| {
                                // PDFjs maps the supplied elements only.
                                if (i >= target.array.len) break;
                                if (target.array[i] != .string) return error.InvalidPdf;
                                try result.put(low + @as(u32, @intCast(i)), try unicodeText(alloc, target.array[i].string));
                            }
                        } else {
                            const original_len = if (target == .string) target.string.len else @as(usize, 1);
                            const units = try alloc.alloc(u16, @max(2, original_len));
                            if (target == .string) {
                                for (target.string, 0..) |byte, i| units[i] = byte;
                            } else if (target == .number) {
                                const n = target.integer() orelse return error.InvalidPdf;
                                units[0] = @truncate(n); // String.fromCharCode
                            } else return error.InvalidPdf;
                            var unit_len = original_len;
                            for (0..@intCast(length)) |i| {
                                try result.put(low + @as(u32, @intCast(i)), try unicodeUnits(alloc, units[0..unit_len]));
                                // PDFjs increments the final character and one
                                // preceding UTF16 unit, rather than wrapping an
                                // arbitrary-length byte integer.
                                unit_len = advance(units, original_len);
                            }
                        }
                    },
                }
            }
        }
        return result;
    }

    fn put(self: *Map, source: u32, target: []const u8) Error!void {
        if (self.work == 100_000) return error.PdfLimit;
        self.work += 1;
        try self.mappings.put(self.alloc, source, target);
    }

    pub fn read(self: *const Map, bytes: []const u8) Code {
        var value: u32 = 0;
        for (0..4) |at| {
            value = (value << 8) | (if (at < bytes.len) bytes[at] else @as(u8, 0));
            for (self.ranges.items) |range| {
                if (range.width == at + 1 and value >= range.low and value <= range.high) return .{ .value = value, .len = at + 1 };
            }
        }
        if (self.ranges.items.len == 0 and self.identity) return .{ .value = @as(u32, bytes[0]) * 256 + (if (bytes.len > 1) bytes[1] else @as(u8, 0)), .len = 2 };
        // PDFjs consumes one byte with charcode0 when no codespace matches.
        return .{ .value = 0, .len = 1 };
    }
};

pub fn isIdentity(name: []const u8) bool {
    return std.mem.eql(u8, name, "Identity-H") or std.mem.eql(u8, name, "Identity-V");
}

fn code(bytes: []const u8) Error!u32 {
    if (bytes.len == 0 or bytes.len > 4) return error.UnsupportedFont;
    var result: u32 = 0;
    for (bytes) |byte| result = (result << 8) | byte;
    return result;
}

fn number(token: syntax.Token) Error!u32 {
    if (token.kind != .number) return error.InvalidPdf;
    return std.fmt.parseInt(u32, token.bytes, 10) catch error.InvalidPdf;
}

fn point(alloc: Allocator, cp: usize) Error![]const u8 {
    if (cp > 0x10ffff) return error.InvalidText;
    var out: std.ArrayList(u8) = .empty;
    try appendPoint(alloc, &out, @intCast(cp));
    return out.items;
}

/// JS strings can retain lone UTF16 units; shared wire serialization owns their
/// escaping. Keep those units as WTF8 rather than silently replacing a glyph.
pub fn appendPoint(alloc: Allocator, out: *std.ArrayList(u8), cp: u21) Error!void {
    if (cp >= 0xd800 and cp <= 0xdfff) {
        try out.appendSlice(alloc, &.{ @as(u8, @intCast(0xe0 | (cp >> 12))), @as(u8, @intCast(0x80 | ((cp >> 6) & 63))), @as(u8, @intCast(0x80 | (cp & 63))) });
    } else try syntax.appendCodepoint(alloc, out, cp);
}

fn unicodeText(alloc: Allocator, bytes: []const u8) Error![]const u8 {
    const units = try alloc.alloc(u16, bytes.len);
    for (bytes, 0..) |byte, i| units[i] = byte;
    return unicodeUnits(alloc, units);
}

fn unicodeUnits(alloc: Allocator, original: []const u16) Error![]const u8 {
    const data = if (original.len % 2 == 0) original else blk: {
        const padded = try alloc.alloc(u16, original.len + 1);
        padded[0] = 0;
        @memcpy(padded[1..], original);
        break :blk padded;
    };
    var out: std.ArrayList(u8) = .empty;
    var at: usize = 0;
    while (at < data.len) : (at += 2) {
        const first = (@as(u32, data[at]) << 8) | data[at + 1];
        if (first < 0xd800 or first > 0xdfff) {
            if (first > 0x10ffff) return error.InvalidText;
            try appendPoint(alloc, &out, @intCast(first));
        } else {
            // evaluator.readToUnicode combines the following unit using its
            // low ten bits, including the source's missing-unit bitwise zero.
            at += 2;
            const second: u32 = if (at < data.len) (@as(u32, data[at]) << 8) | data[at + 1] else 0;
            try appendPoint(alloc, &out, @intCast(0x10000 + ((first & 0x3ff) << 10) + (second & 0x3ff)));
        }
    }
    return out.items;
}

fn advance(units: []u16, original_len: usize) usize {
    if (original_len == 0) {
        units[0] = 0;
        return 1;
    }
    const last = original_len - 1;
    const next = @as(u32, units[last]) + 1;
    if (next <= 255) {
        units[last] = @intCast(next);
        return original_len;
    }
    if (last == 0) {
        units[0] = 0;
        units[1] = 0;
        return 2;
    }
    units[last - 1] +%= 1;
    units[last] = 0;
    return original_len;
}
