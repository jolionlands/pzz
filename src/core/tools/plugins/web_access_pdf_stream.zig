//! PDF stream filters. Every decoded byte is bounded by the caller's aggregate
//! budget, including image-style predictors used by compressed object streams.
const std = @import("std");
const syntax = @import("web_access_pdf_parse.zig");
const Allocator = std.mem.Allocator;
const Error = syntax.Error;
const Value = syntax.Value;

pub fn decode(alloc: Allocator, name: []const u8, bytes: []const u8, params: Value, limit: usize) Error![]const u8 {
    const Filter = enum { flate, ascii85, asciihex, runlength };
    const names = std.StaticStringMap(Filter).initComptime(.{
        .{ "FlateDecode", .flate },       .{ "Fl", .flate },     .{ "ASCII85Decode", .ascii85 },     .{ "A85", .ascii85 },
        .{ "ASCIIHexDecode", .asciihex }, .{ "AHx", .asciihex }, .{ "RunLengthDecode", .runlength }, .{ "RL", .runlength },
    });
    const filter = names.get(name) orelse return error.UnsupportedFilter;
    var out: std.ArrayList(u8) = .empty;
    switch (filter) {
        .flate => {
            var input: std.Io.Reader = .fixed(bytes);
            var window: [std.compress.flate.max_window_len]u8 = undefined;
            var inflater: std.compress.flate.Decompress = .init(&input, .zlib, &window);
            const value = inflater.reader.allocRemaining(alloc, .limited(limit)) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.StreamTooLong => return error.PdfLimit,
                else => return error.InvalidPdf,
            };
            if (inflater.err != null) return error.InvalidPdf;
            return predict(alloc, value, params);
        },
        .asciihex => {
            var hi: ?u8 = null;
            for (bytes) |c| {
                if (c == '>') break;
                if (syntax.white(c)) continue;
                const digit = syntax.hex(c) orelse return error.InvalidPdf;
                if (hi) |h| {
                    try out.append(alloc, h * 16 + digit);
                    hi = null;
                } else hi = digit;
                if (out.items.len > limit) return error.PdfLimit;
            }
            if (hi) |h| try out.append(alloc, h * 16);
        },
        .ascii85 => {
            var group: u64 = 0;
            var count: usize = 0;
            var pos: usize = 0;
            while (pos < bytes.len) : (pos += 1) {
                const c = bytes[pos];
                if (syntax.white(c)) continue;
                if (c == '~') {
                    if (pos + 1 >= bytes.len or bytes[pos + 1] != '>') return error.InvalidPdf;
                    break;
                }
                if (c == 'z') {
                    if (count != 0) return error.InvalidPdf;
                    try out.appendSlice(alloc, &.{ 0, 0, 0, 0 });
                } else {
                    if (c < '!' or c > 'u') return error.InvalidPdf;
                    group = group * 85 + c - '!';
                    count += 1;
                    if (count == 5) {
                        if (group > std.math.maxInt(u32)) return error.InvalidPdf;
                        var buf: [4]u8 = undefined;
                        std.mem.writeInt(u32, &buf, @intCast(group), .big);
                        try out.appendSlice(alloc, &buf);
                        group = 0;
                        count = 0;
                    }
                }
                if (out.items.len > limit) return error.PdfLimit;
            }
            if (count == 1) return error.InvalidPdf;
            if (count > 1) {
                const valid = count - 1;
                while (count < 5) : (count += 1) group = group * 85 + 84;
                if (group > std.math.maxInt(u32)) return error.InvalidPdf;
                var buf: [4]u8 = undefined;
                std.mem.writeInt(u32, &buf, @intCast(group), .big);
                try out.appendSlice(alloc, buf[0..valid]);
            }
        },
        .runlength => {
            var pos: usize = 0;
            while (pos < bytes.len) {
                const n = bytes[pos];
                pos += 1;
                if (n == 128) break;
                if (n < 128) {
                    const count = @as(usize, n) + 1;
                    if (count > bytes.len - pos) return error.InvalidPdf;
                    try out.appendSlice(alloc, bytes[pos..][0..count]);
                    pos += count;
                } else {
                    if (pos == bytes.len) return error.InvalidPdf;
                    try out.appendNTimes(alloc, bytes[pos], 257 - @as(usize, n));
                    pos += 1;
                }
                if (out.items.len > limit) return error.PdfLimit;
            }
        },
    }
    if (out.items.len > limit) return error.PdfLimit;
    return out.items;
}

fn predict(alloc: Allocator, data: []const u8, params: Value) Error![]const u8 {
    const predictor = if (params.get("Predictor")) |v| v.integer() orelse return error.InvalidPdf else 1;
    if (predictor == 1) return data;
    const colors = if (params.get("Colors")) |v| v.integer() orelse return error.InvalidPdf else 1;
    const bits = if (params.get("BitsPerComponent")) |v| v.integer() orelse return error.InvalidPdf else 8;
    const columns = if (params.get("Columns")) |v| v.integer() orelse return error.InvalidPdf else 1;
    if (colors == 0 or colors > 32 or columns == 0 or columns > 1_000_000 or bits != 8) return error.UnsupportedFilter;
    const row = colors * columns;
    const stride = row + @as(usize, if (predictor >= 10) 1 else 0);
    if (data.len % stride != 0) return error.InvalidPdf;
    const out = try alloc.alloc(u8, data.len / stride * row);
    var from: usize = 0;
    var to: usize = 0;
    while (from < data.len) : (to += row) {
        const mode: u8 = if (predictor == 2) 1 else if (predictor >= 10 and predictor <= 15) data[from] else return error.UnsupportedFilter;
        if (predictor >= 10) from += 1;
        for (0..row) |i| {
            const left: u8 = if (i >= colors) out[to + i - colors] else 0;
            const above: u8 = if (to >= row) out[to + i - row] else 0;
            const corner: u8 = if (to >= row and i >= colors) out[to + i - row - colors] else 0;
            out[to + i] = data[from + i] +% switch (mode) {
                0 => @as(u8, 0),
                1 => left,
                2 => above,
                3 => @as(u8, @intCast((@as(u16, left) + above) / 2)),
                4 => paeth(left, above, corner),
                else => return error.InvalidPdf,
            };
        }
        from += row;
    }
    return out;
}
fn paeth(a: u8, b: u8, c: u8) u8 {
    const p = @as(i32, a) + b - c;
    const pa = @abs(p - a);
    const pb = @abs(p - b);
    const pc = @abs(p - c);
    return if (pa <= pb and pa <= pc) a else if (pb <= pc) b else c;
}
