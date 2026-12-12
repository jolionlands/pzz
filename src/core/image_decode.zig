//! PNG decoder: the pixels behind a pasted picture.
//!
//! Windows first: the Windows Imaging Component (WIC) decodes the picture,
//! and this module is the portable fallback for every other system. The
//! fallback is a plain PNG reader with an inflate of its own: no zlib, no
//! third-party code, nothing to install. It reads both the pictures written
//! straight and the interlaced (Adam7) ones Photon reads.
//!
//! A picture that cannot be decoded is not a picture. Every path here ends
//! in `null` rather than in half a picture, so the caller can fall back to
//! the file path it already shows.

const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const win_image = @import("win_image.zig");

/// A decoded picture: red, green, blue and alpha, one byte each.
pub const Image = struct {
    width: u32,
    height: u32,
    /// Row major, top row first, four bytes per pixel.
    rgba: []u8,

    pub fn deinit(self: *Image, alloc: std.mem.Allocator) void {
        alloc.free(self.rgba);
        self.rgba = &.{};
    }
};

/// The biggest picture this module will read.
const max_file_bytes: usize = 64 * 1024 * 1024;

/// The biggest picture this module will hold in memory.
const max_pixels: usize = 64 * 1024 * 1024;

/// Decode the picture in the file at `path`.
///
/// Null when the file is not there, or is not a picture this module can
/// read.
pub fn decodeFile(alloc: std.mem.Allocator, path: []const u8) ?Image {
    if (builtin.os.tag == .windows) {
        if (win_image.decodeFile(alloc, path)) |image| return image;
    }
    const data = iog.cwd().readFileAlloc(iog.get(), path, alloc, .limited(max_file_bytes)) catch return null;
    defer alloc.free(data);
    return decodeBytes(alloc, data);
}

/// Decode a picture from PNG bytes.
///
/// Null when the bytes are not a PNG this module can read.
pub fn decodeBytes(alloc: std.mem.Allocator, bytes: []const u8) ?Image {
    return decodePng(alloc, bytes) catch null;
}

/// The prompt pipeline must distinguish invalid bytes from allocation failures.
pub fn decodePng(alloc: std.mem.Allocator, bytes: []const u8) !Image {
    var png = try parse(alloc, bytes);
    defer png.deinit(alloc);

    const raw = try inflate(alloc, png.idat, png.raw_len);
    defer alloc.free(raw);

    if (png.interlace == 1) return toRgbaAdam7(alloc, raw, png);

    const rows = try unfilter(alloc, raw, png);
    defer alloc.free(rows);

    return toRgba(alloc, rows, png);
}

/// What the PNG file says about the picture.
const Png = struct {
    width: u32,
    height: u32,
    /// Bits per sample: 1, 2, 4, 8 or 16.
    depth: u8,
    /// The colour type: 0 grey, 2 rgb, 3 palette, 4 grey+alpha, 6 rgba.
    color: u8,
    /// The interlace method: 0 none, 1 Adam7.
    interlace: u8,
    /// The palette of a colour type 3 picture: red, green, blue triples.
    palette: []u8,
    /// The alpha of the palette entries of a colour type 3 picture.
    trns: []u8,
    /// The compressed picture data.
    idat: []u8,
    /// Bytes of uncompressed picture data, filters included.
    raw_len: usize,
    /// Bytes of one picture row, filters included.
    row_len: usize,
    /// Bytes of one pixel, as the filter sees them.
    filter_bpp: usize,
    /// Samples in one pixel.
    channels: usize,

    fn deinit(self: *Png, alloc: std.mem.Allocator) void {
        alloc.free(self.palette);
        alloc.free(self.trns);
        alloc.free(self.idat);
    }
};

/// The PNG signature.
const signature = [_]u8{ 0x89, 'P', 'N', 'G', 0x0d, 0x0a, 0x1a, 0x0a };

/// Read the header, the palette and the picture data of a PNG file.
fn parse(alloc: std.mem.Allocator, bytes: []const u8) !Png {
    if (bytes.len < signature.len) return error.NotAPng;
    if (!std.mem.eql(u8, bytes[0..signature.len], &signature)) return error.NotAPng;

    var png = Png{
        .width = 0,
        .height = 0,
        .depth = 0,
        .color = 0,
        .interlace = 0,
        .palette = &.{},
        .trns = &.{},
        .idat = &.{},
        .raw_len = 0,
        .row_len = 0,
        .filter_bpp = 0,
        .channels = 0,
    };
    errdefer png.deinit(alloc);

    var idat = std.ArrayList(u8).empty;
    defer idat.deinit(alloc);
    var seen_header = false;
    var seen_end = false;

    var pos = signature.len;
    while (pos + 8 <= bytes.len) {
        const len = std.mem.readInt(u32, bytes[pos..][0..4], .big);
        const start = pos + 8;
        const end = start + @as(usize, len);
        if (end + 4 > bytes.len or end < start) return error.NotAPng;
        const kind = bytes[pos + 4 ..][0..4];
        const data = bytes[start..end];

        if (std.mem.eql(u8, kind, "IHDR")) {
            if (data.len < 13) return error.NotAPng;
            png.width = std.mem.readInt(u32, data[0..4], .big);
            png.height = std.mem.readInt(u32, data[4..8], .big);
            png.depth = data[8];
            png.color = data[9];
            const compression = data[10];
            const filter = data[11];
            const interlace = data[12];
            if (compression != 0 or filter != 0) return error.NotAPng;
            if (interlace > 1) return error.NotAPng;
            png.interlace = interlace;
            if (png.width == 0 or png.height == 0) return error.NotAPng;
            if (@as(usize, png.width) > 32768 or @as(usize, png.height) > 32768) return error.NotAPng;
            seen_header = true;
        } else if (std.mem.eql(u8, kind, "PLTE")) {
            if (png.palette.len != 0 or data.len == 0) return error.NotAPng;
            png.palette = try alloc.dupe(u8, data);
        } else if (std.mem.eql(u8, kind, "tRNS")) {
            if (png.trns.len != 0 or data.len == 0) return error.NotAPng;
            png.trns = try alloc.dupe(u8, data);
        } else if (std.mem.eql(u8, kind, "IDAT")) {
            try idat.appendSlice(alloc, data);
        } else if (std.mem.eql(u8, kind, "IEND")) {
            seen_end = true;
            break;
        }
        pos = end + 4;
    }

    if (!seen_header or !seen_end) return error.NotAPng;
    if (idat.items.len == 0) return error.NotAPng;

    png.channels = try channelsOf(png.color);
    const depth_ok = switch (png.color) {
        3 => png.depth == 1 or png.depth == 2 or png.depth == 4 or png.depth == 8,
        else => png.depth == 8 or png.depth == 16,
    };
    if (!depth_ok) return error.NotAPng;
    if (png.color == 3 and png.palette.len == 0) return error.NotAPng;

    if (@as(usize, png.width) * @as(usize, png.height) > max_pixels) return error.NotAPng;

    png.idat = try idat.toOwnedSlice(alloc);
    png.row_len = (@as(usize, png.width) * png.channels * png.depth + 7) / 8;
    png.filter_bpp = @max(1, (png.channels * png.depth + 7) / 8);
    png.raw_len = if (png.interlace == 1)
        adam7RawLen(png)
    else
        (png.row_len + 1) * @as(usize, png.height);
    return png;
}

/// How many samples one pixel has.
fn channelsOf(color: u8) !usize {
    return switch (color) {
        0 => 1,
        2 => 3,
        3 => 1,
        4 => 2,
        6 => 4,
        else => error.NotAPng,
    };
}

/// One pass of an interlaced (Adam7) picture: the first pixel it takes and the
/// step from one taken pixel to the next.
const Pass = struct {
    start_x: u32,
    start_y: u32,
    step_x: u32,
    step_y: u32,
};

/// The seven passes of Adam7, in the order the picture data holds them.
const adam7_passes = [_]Pass{
    .{ .start_x = 0, .start_y = 0, .step_x = 8, .step_y = 8 },
    .{ .start_x = 4, .start_y = 0, .step_x = 8, .step_y = 8 },
    .{ .start_x = 0, .start_y = 4, .step_x = 4, .step_y = 8 },
    .{ .start_x = 2, .start_y = 0, .step_x = 4, .step_y = 4 },
    .{ .start_x = 0, .start_y = 2, .step_x = 2, .step_y = 4 },
    .{ .start_x = 1, .start_y = 0, .step_x = 2, .step_y = 2 },
    .{ .start_x = 0, .start_y = 1, .step_x = 1, .step_y = 2 },
};

/// How many pixels a pass has along an edge of `whole` pixels. A pass that
/// starts past the edge has none at all, and no bytes in the file either.
fn passCount(whole: u32, start: u32, step: u32) usize {
    if (whole <= start) return 0;
    return (whole - start + step - 1) / step;
}

/// Bytes of one row of a pass of `count` pixels, filters excluded.
fn passRowLen(png: Png, count: usize) usize {
    return (count * png.channels * png.depth + 7) / 8;
}

/// Bytes of the picture data of an interlaced picture, filters included: each
/// non-empty pass is a small picture of its own.
fn adam7RawLen(png: Png) usize {
    var total: usize = 0;
    for (adam7_passes) |pass| {
        const across = passCount(png.width, pass.start_x, pass.step_x);
        const down = passCount(png.height, pass.start_y, pass.step_y);
        if (across == 0 or down == 0) continue;
        total += down * (passRowLen(png, across) + 1);
    }
    return total;
}

/// Take the filter off every row of the picture.
fn unfilter(alloc: std.mem.Allocator, raw: []const u8, png: Png) ![]u8 {
    const out = try alloc.alloc(u8, @as(usize, png.height) * png.row_len);
    errdefer alloc.free(out);
    try unfilterRows(out, raw, png.height, png.row_len, png.filter_bpp);
    return out;
}

/// Take the filter off `height` rows of `row_len` bytes: `src` starts at the
/// filter byte of the first row, and `dst` holds the rows back to back
/// without their filter bytes.
///
/// The rows of one pass of an interlaced picture are unfiltered here too: the
/// first row of a pass has no row above it, and every next row is the row
/// above the one after it, so a pass is a small picture of its own.
fn unfilterRows(dst: []u8, src: []const u8, height: usize, row_len: usize, filter_bpp: usize) !void {
    if (src.len < (row_len + 1) * height) return error.BadPicture;
    if (dst.len < row_len * height) return error.BadPicture;

    var row: usize = 0;
    while (row < height) : (row += 1) {
        const base = row * (row_len + 1);
        const kind = src[base];
        const from = src[base + 1 ..][0..row_len];
        const to = dst[row * row_len ..][0..row_len];
        const up: []const u8 = if (row == 0)
            &.{}
        else
            dst[(row - 1) * row_len ..][0..row_len];

        var i: usize = 0;
        while (i < row_len) : (i += 1) {
            const left: u8 = if (i >= filter_bpp) to[i - filter_bpp] else 0;
            const above: u8 = if (row == 0) 0 else up[i];
            const upper_left: u8 = if (row == 0 or i < filter_bpp) 0 else up[i - filter_bpp];
            const value = from[i];
            to[i] = switch (kind) {
                0 => value,
                1 => value +% left,
                2 => value +% above,
                3 => value +% @as(u8, @intCast((@as(u16, left) + @as(u16, above)) / 2)),
                4 => value +% paeth(left, above, upper_left),
                else => return error.BadPicture,
            };
        }
    }
}

/// The Paeth filter: the neighbour that is closest to the one predicted.
fn paeth(left: u8, above: u8, upper_left: u8) u8 {
    const p = @as(i16, left) + @as(i16, above) - @as(i16, upper_left);
    const pa = @abs(p - @as(i16, left));
    const pb = @abs(p - @as(i16, above));
    const pc = @abs(p - @as(i16, upper_left));
    if (pa <= pb and pa <= pc) return left;
    if (pb <= pc) return above;
    return upper_left;
}

/// Turn the rows of the picture into red, green, blue and alpha.
fn toRgba(alloc: std.mem.Allocator, rows: []const u8, png: Png) !Image {
    const width = @as(usize, png.width);
    const height = @as(usize, png.height);
    const rgba = try alloc.alloc(u8, width * height * 4);
    errdefer alloc.free(rgba);

    var y: usize = 0;
    while (y < height) : (y += 1) {
        const row = rows[y * png.row_len ..][0..png.row_len];
        var x: usize = 0;
        while (x < width) : (x += 1) {
            const out = (y * width + x) * 4;
            try writePixel(row, x, png, rgba[out..][0..4]);
        }
    }
    return .{ .width = png.width, .height = png.height, .rgba = rgba };
}

/// Turn the seven passes of an interlaced picture into red, green, blue and
/// alpha.
///
/// Every pass is a small picture of its own: its rows are unfiltered against
/// its own row above (the first row of a pass has none), and each of its
/// pixels is written where it belongs in the picture. A pass that is empty -
/// the picture has no pixel where it would start - has no bytes at all.
fn toRgbaAdam7(alloc: std.mem.Allocator, raw: []const u8, png: Png) !Image {
    const width = @as(usize, png.width);
    const height = @as(usize, png.height);
    const rgba = try alloc.alloc(u8, width * height * 4);
    errdefer alloc.free(rgba);

    var at: usize = 0;
    for (adam7_passes) |pass| {
        const across = passCount(png.width, pass.start_x, pass.step_x);
        const down = passCount(png.height, pass.start_y, pass.step_y);
        if (across == 0 or down == 0) continue;

        const row_len = passRowLen(png, across);
        const pass_bytes = (row_len + 1) * down;
        if (at + pass_bytes > raw.len) return error.BadPicture;
        const rows = try alloc.alloc(u8, row_len * down);
        defer alloc.free(rows);
        try unfilterRows(rows, raw[at..][0..pass_bytes], down, row_len, png.filter_bpp);
        at += pass_bytes;

        var y: usize = 0;
        while (y < down) : (y += 1) {
            const row = rows[y * row_len ..][0..row_len];
            const out_y = @as(usize, pass.start_y) + y * @as(usize, pass.step_y);
            var x: usize = 0;
            while (x < across) : (x += 1) {
                const out_x = @as(usize, pass.start_x) + x * @as(usize, pass.step_x);
                const out = (out_y * width + out_x) * 4;
                try writePixel(row, x, png, rgba[out..][0..4]);
            }
        }
    }
    return .{ .width = png.width, .height = png.height, .rgba = rgba };
}

/// One pixel of a row of samples, as red, green, blue and alpha.
fn writePixel(row: []const u8, x: usize, png: Png, out: []u8) !void {
    switch (png.color) {
        0 => {
            const grey = sample(row, x, 0, png);
            out[0] = grey;
            out[1] = grey;
            out[2] = grey;
            out[3] = 255;
        },
        2 => {
            out[0] = sample(row, x, 0, png);
            out[1] = sample(row, x, 1, png);
            out[2] = sample(row, x, 2, png);
            out[3] = 255;
        },
        3 => {
            const index = indexOf(row, x, png.depth);
            const at = @as(usize, index) * 3;
            if (at + 2 >= png.palette.len) return error.BadPicture;
            out[0] = png.palette[at];
            out[1] = png.palette[at + 1];
            out[2] = png.palette[at + 2];
            out[3] = if (@as(usize, index) < png.trns.len)
                png.trns[@as(usize, index)]
            else
                255;
        },
        4 => {
            const grey = sample(row, x, 0, png);
            out[0] = grey;
            out[1] = grey;
            out[2] = grey;
            out[3] = sample(row, x, 1, png);
        },
        6 => {
            out[0] = sample(row, x, 0, png);
            out[1] = sample(row, x, 1, png);
            out[2] = sample(row, x, 2, png);
            out[3] = sample(row, x, 3, png);
        },
        else => return error.BadPicture,
    }
}

/// One sample of a row, as a byte. A 16 bit sample loses its low byte.
fn sample(row: []const u8, x: usize, channel: usize, png: Png) u8 {
    const index = x * png.channels + channel;
    if (png.depth == 16) {
        const at = index * 2;
        if (at + 1 >= row.len) return 0;
        return row[at];
    }
    if (index >= row.len) return 0;
    return row[index];
}

/// The palette index of a pixel of a colour type 3 picture.
fn indexOf(row: []const u8, x: usize, depth: u8) u8 {
    if (depth == 8) {
        if (x >= row.len) return 0;
        return row[x];
    }
    const per_byte: usize = 8 / @as(usize, depth);
    const at = x / per_byte;
    if (at >= row.len) return 0;
    const shift: u3 = @intCast((per_byte - 1 - (x % per_byte)) * @as(usize, depth));
    const mask: u8 = @intCast((@as(u16, 1) << @as(u4, @intCast(depth))) - 1);
    return @intCast((row[at] >> shift) & mask);
}

/// The bits of the picture data, read one at a time.
const BitReader = struct {
    data: []const u8,
    pos: usize = 0,
    buf: u32 = 0,
    count: u5 = 0,

    fn getBit(self: *BitReader) !u1 {
        if (self.count == 0) {
            if (self.pos >= self.data.len) return error.BadDeflate;
            self.buf = self.data[self.pos];
            self.pos += 1;
            self.count = 8;
        }
        const bit: u1 = @truncate(self.buf & 1);
        self.buf >>= 1;
        self.count -= 1;
        return bit;
    }

    fn getBits(self: *BitReader, n: u5) !u32 {
        var value: u32 = 0;
        var i: u5 = 0;
        while (i < n) : (i += 1) {
            value |= @as(u32, try self.getBit()) << i;
        }
        return value;
    }

    /// Throw away the rest of the byte: a stored block starts on a byte.
    fn alignToByte(self: *BitReader) void {
        self.buf = 0;
        self.count = 0;
    }
};

/// A Huffman code: how many codes there are of each length, and the
/// symbols in the order the codes walk.
const Huffman = struct {
    count: [16]u16 = std.mem.zeroes([16]u16),
    symbol: [288]u16 = std.mem.zeroes([288]u16),
};

/// The length a length code stands for, and the bits it adds.
const length_base = [_]u16{
    3,  4,  5,  6,  7,  8,  9,  10,  11,  13,  15,  17,  19,  23, 27, 31,
    35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258,
};
const length_extra = [_]u5{
    0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2,
    3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0,
};
const distance_base = [_]u16{
    1,    2,    3,    4,    5,    7,    9,    13,    17,    25,
    33,   49,   65,   97,   129,  193,  257,  385,   513,   769,
    1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577,
};
const distance_extra = [_]u5{
    0, 0, 0, 0, 1, 1, 2, 2,  3,  3,  4,  4,  5,  5,  6,
    6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13,
};

/// The order the code lengths of the code length alphabet come in.
const code_length_order = [_]u8{ 16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15 };

/// The zlib wrapper around a deflate stream.
fn inflate(alloc: std.mem.Allocator, zlib: []const u8, expected: usize) ![]u8 {
    if (zlib.len < 2) return error.BadZlib;
    const cmf = zlib[0];
    const flg = zlib[1];
    if (cmf & 0x0f != 8) return error.BadZlib;
    if ((cmf >> 4) > 7) return error.BadZlib;
    if (((@as(u16, cmf) << 8) | flg) % 31 != 0) return error.BadZlib;
    if (flg & 0x20 != 0) return error.BadZlib;

    const out = try alloc.alloc(u8, expected);
    errdefer alloc.free(out);
    var written: usize = 0;

    var br = BitReader{ .data = zlib[2..] };
    while (true) {
        const last = try br.getBit();
        const kind = try br.getBits(2);
        switch (kind) {
            0 => {
                br.alignToByte();
                if (br.pos + 4 > br.data.len) return error.BadDeflate;
                const len = std.mem.readInt(u16, br.data[br.pos..][0..2], .little);
                const nlen = std.mem.readInt(u16, br.data[br.pos + 2 ..][0..2], .little);
                br.pos += 4;
                if (len != ~nlen) return error.BadDeflate;
                if (br.pos + len > br.data.len) return error.BadDeflate;
                if (written + len > out.len) return error.TooMuchData;
                @memcpy(out[written..][0..len], br.data[br.pos..][0..len]);
                written += len;
                br.pos += len;
            },
            1 => {
                var lengths: [288]u8 = undefined;
                for (0..144) |i| lengths[i] = 8;
                for (144..256) |i| lengths[i] = 9;
                for (256..280) |i| lengths[i] = 7;
                for (280..288) |i| lengths[i] = 8;
                var dist_lengths: [30]u8 = undefined;
                @memset(&dist_lengths, 5);
                try inflateBlock(&br, out, &written, &lengths, &dist_lengths);
            },
            2 => {
                const hlit = try br.getBits(5);
                const hdist = try br.getBits(5);
                const hclen = try br.getBits(4);
                const lit_count = @as(usize, hlit) + 257;
                const dist_count = @as(usize, hdist) + 1;
                if (lit_count > 286 or dist_count > 30) return error.BadDeflate;

                var code_lengths: [19]u8 = std.mem.zeroes([19]u8);
                var i: usize = 0;
                while (i < @as(usize, hclen) + 4) : (i += 1) {
                    code_lengths[code_length_order[i]] = @intCast(try br.getBits(3));
                }
                const code_huff = try buildHuffman(&code_lengths);

                const lengths = try alloc.alloc(u8, lit_count + dist_count);
                defer alloc.free(lengths);
                var n: usize = 0;
                while (n < lengths.len) {
                    const symbol = try decodeSymbol(&br, &code_huff);
                    switch (symbol) {
                        0...15 => {
                            lengths[n] = @intCast(symbol);
                            n += 1;
                        },
                        16 => {
                            if (n == 0) return error.BadDeflate;
                            const previous = lengths[n - 1];
                            const repeat = 3 + try br.getBits(2);
                            if (n + repeat > lengths.len) return error.BadDeflate;
                            for (0..repeat) |_| {
                                lengths[n] = previous;
                                n += 1;
                            }
                        },
                        17 => {
                            const repeat = 3 + try br.getBits(3);
                            if (n + repeat > lengths.len) return error.BadDeflate;
                            for (0..repeat) |_| {
                                lengths[n] = 0;
                                n += 1;
                            }
                        },
                        18 => {
                            const repeat = 11 + try br.getBits(7);
                            if (n + repeat > lengths.len) return error.BadDeflate;
                            for (0..repeat) |_| {
                                lengths[n] = 0;
                                n += 1;
                            }
                        },
                        else => return error.BadDeflate,
                    }
                }

                try inflateBlock(&br, out, &written, lengths[0..lit_count], lengths[lit_count..]);
            },
            else => return error.BadDeflate,
        }
        if (last == 1) break;
    }
    if (written != expected) return error.BadPicture;
    return out;
}

/// Read the picture data of one block, with the two Huffman tables of the
/// block.
fn inflateBlock(
    br: *BitReader,
    out: []u8,
    written: *usize,
    lit_lengths: []const u8,
    dist_lengths: []const u8,
) !void {
    const lit_huff = try buildHuffman(lit_lengths);
    const dist_huff = try buildHuffman(dist_lengths);

    while (true) {
        const symbol = try decodeSymbol(br, &lit_huff);
        if (symbol < 256) {
            if (written.* >= out.len) return error.TooMuchData;
            out[written.*] = @intCast(symbol);
            written.* += 1;
            continue;
        }
        if (symbol == 256) return;
        const length_index = symbol - 257;
        if (length_index >= length_base.len) return error.BadDeflate;
        const length = @as(usize, length_base[length_index]) + @as(usize, try br.getBits(length_extra[length_index]));

        const dist_symbol = try decodeSymbol(br, &dist_huff);
        if (dist_symbol >= distance_base.len) return error.BadDeflate;
        const distance = @as(usize, distance_base[dist_symbol]) + @as(usize, try br.getBits(distance_extra[dist_symbol]));
        if (distance > written.*) return error.BadDeflate;
        if (written.* + length > out.len) return error.TooMuchData;

        var from = written.* - distance;
        var i: usize = 0;
        while (i < length) : (i += 1) {
            out[written.*] = out[from];
            written.* += 1;
            from += 1;
        }
    }
}

/// Build a Huffman table from the length of every code.
fn buildHuffman(lengths: []const u8) !Huffman {
    var h = Huffman{};
    var n_symbols: usize = 0;
    for (lengths) |l| {
        if (l != 0) n_symbols += 1;
    }
    if (n_symbols > h.symbol.len) return error.BadDeflate;
    // A block that uses no distance code at all has none: the code is
    // only read when the picture really needs one.

    for (lengths) |l| {
        if (l > 15) return error.BadDeflate;
        h.count[l] += 1;
    }
    // A code that is over-subscribed cannot be decoded.
    var left: i32 = 1;
    var length: u5 = 1;
    while (length <= 15) : (length += 1) {
        left <<= 1;
        left -= h.count[length];
        if (left < 0) return error.BadDeflate;
    }

    var offsets: [16]u16 = std.mem.zeroes([16]u16);
    var len: u5 = 1;
    while (len < 15) : (len += 1) {
        offsets[len + 1] = offsets[len] + h.count[len];
    }
    for (lengths, 0..) |l, symbol| {
        if (l != 0) {
            h.symbol[offsets[l]] = @intCast(symbol);
            offsets[l] += 1;
        }
    }
    return h;
}

/// Read one symbol of a Huffman code.
fn decodeSymbol(br: *BitReader, h: *const Huffman) !u16 {
    var code: u32 = 0;
    var first: u32 = 0;
    var index: u32 = 0;
    var length: u5 = 1;
    while (length <= 15) : (length += 1) {
        code |= @as(u32, try br.getBit());
        const count = h.count[length];
        if (code < first + count) return h.symbol[index + (code - first)];
        index += count;
        first = (first + count) << 1;
        code <<= 1;
    }
    return error.BadDeflate;
}

/// Turn a hex string into bytes.
fn fromHex(alloc: std.mem.Allocator, hex: []const u8) ![]u8 {
    if (hex.len % 2 != 0) return error.BadHex;
    const out = try alloc.alloc(u8, hex.len / 2);
    for (out, 0..) |*b, i| {
        b.* = (try hexValue(hex[i * 2])) << 4 | try hexValue(hex[i * 2 + 1]);
    }
    return out;
}

fn hexValue(c: u8) !u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => error.BadHex,
    };
}

test "png: a small picture is decoded into its pixels" {
    const alloc = std.testing.allocator;
    // A 2 by 2 picture: red, green, blue, white.
    const hex = "89504e470d0a1a0a0000000d4948445200000002000000020802000000fdd49a73" ++
        "000000124944415478da63f8cfc0c000c20cff8100001fee05fbf1abba7700000000" ++
        "49454e44ae426082";
    const bytes = try fromHex(alloc, hex);
    defer alloc.free(bytes);

    var image = decodeBytes(alloc, bytes) orelse return error.TestUnexpectedResult;
    defer image.deinit(alloc);

    try std.testing.expectEqual(@as(u32, 2), image.width);
    try std.testing.expectEqual(@as(u32, 2), image.height);
    const want = [_]u8{
        255, 0,   0,   255,
        0,   255, 0,   255,
        0,   0,   255, 255,
        255, 255, 255, 255,
    };
    try std.testing.expectEqualSlices(u8, &want, image.rgba);
}

test "png: a grey picture with alpha keeps its alpha" {
    const alloc = std.testing.allocator;
    const hex = "89504e470d0a1a0a0000000d4948445200000003000000010804000000b1e9dc3f" ++
        "0000000f4944415478da6360f8dfe0f09f010009c002bf15cb00960000000049454e44ae426082";
    const bytes = try fromHex(alloc, hex);
    defer alloc.free(bytes);

    var image = decodeBytes(alloc, bytes) orelse return error.TestUnexpectedResult;
    defer image.deinit(alloc);

    try std.testing.expectEqual(@as(u32, 3), image.width);
    const want = [_]u8{
        0,   0,   0,   255,
        128, 128, 128, 64,
        255, 255, 255, 0,
    };
    try std.testing.expectEqualSlices(u8, &want, image.rgba);
}

test "png: a palette picture uses its palette and its alpha" {
    const alloc = std.testing.allocator;
    const hex = "89504e470d0a1a0a0000000d4948445200000002000000010803000000c3fc8fb8" ++
        "00000006504c5445ff00000000ff6ca1fd8e0000000274524e5300809b2b4e180000000b" ++
        "4944415478da6360600400000400022cde48ad0000000049454e44ae426082";
    const bytes = try fromHex(alloc, hex);
    defer alloc.free(bytes);

    var image = decodeBytes(alloc, bytes) orelse return error.TestUnexpectedResult;
    defer image.deinit(alloc);

    const want = [_]u8{
        255, 0, 0,   0,
        0,   0, 255, 128,
    };
    try std.testing.expectEqualSlices(u8, &want, image.rgba);
}

test "png: bytes that are not a picture are not a picture" {
    const alloc = std.testing.allocator;
    try std.testing.expect(decodeBytes(alloc, "not a png at all") == null);
    try std.testing.expect(decodeBytes(alloc, "") == null);
}

test "png: duplicate palette or transparency chunks are rejected" {
    const alloc = std.testing.allocator;
    const header = "89504e470d0a1a0a0000000d4948445200000002000000010803000000c3fc8fb8";
    const palette = "00000006504c5445ff00000000ff6ca1fd8e";
    const alpha = "0000000274524e5300809b2b4e18";
    const tail = "0000000b4944415478da6360600400000400022cde48ad0000000049454e44ae426082";
    for ([_][]const u8{ header ++ palette ++ palette ++ tail, header ++ palette ++ alpha ++ alpha ++ tail }) |hex| {
        const bytes = try fromHex(alloc, hex);
        defer alloc.free(bytes);
        try std.testing.expect(decodeBytes(alloc, bytes) == null);
    }
}
