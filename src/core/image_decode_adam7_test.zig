//! B6-ADAM7: pz's PNG reader reads interlaced (Adam7) pictures, as Photon -
//! the decoder Pi hands every picture to - does. An interlaced file is the
//! same picture as the one written straight, so the two have to come back as
//! the same pixels.
//!
//! The files here are built by a tiny encoder of our own: stored (uncompressed)
//! deflate blocks, the Adler-32 trailer and a CRC-32 on every chunk, so a test
//! needs no fixture and no compressor.

const std = @import("std");
const image_decode = @import("image_decode.zig");
const pi_image = @import("tools/pi_image.zig");

const Allocator = std.mem.Allocator;

/// A picture as samples: `channels` values for each pixel, row major.
const Picture = struct {
    width: u32,
    height: u32,
    /// Bits per sample.
    depth: u8,
    /// The colour type: 0 grey, 2 rgb, 3 palette, 4 grey+alpha, 6 rgba.
    color: u8,
    palette: []const u8 = &.{},
    trns: []const u8 = &.{},
    /// `width * height * channels` samples.
    samples: []const u16,
};

fn channelsOf(color: u8) usize {
    return switch (color) {
        0 => 1,
        2 => 3,
        3 => 1,
        4 => 2,
        6 => 4,
        else => unreachable,
    };
}

/// A picture whose samples walk through the range its depth allows.
fn picture(
    alloc: Allocator,
    width: u32,
    height: u32,
    depth: u8,
    color: u8,
    palette: []const u8,
    trns: []const u8,
) !Picture {
    const channels = channelsOf(color);
    const samples = try alloc.alloc(u16, @as(usize, width) * height * channels);
    errdefer alloc.free(samples);

    const max: usize = if (depth == 16) 65535 else (@as(usize, 1) << @as(u4, @intCast(depth))) - 1;
    const entries = @max(@as(usize, 1), palette.len / 3);
    for (samples, 0..) |*sample, i| {
        sample.* = @intCast(if (color == 3)
            i % @min(entries, max + 1)
        else
            (i * 37 + 11) % (max + 1));
    }
    return .{
        .width = width,
        .height = height,
        .depth = depth,
        .color = color,
        .palette = palette,
        .trns = trns,
        .samples = samples,
    };
}

// ── One pass of an interlaced picture ─────────────────────────────────────

const Pass = struct {
    start_x: u32,
    start_y: u32,
    step_x: u32,
    step_y: u32,
};

/// The seven passes of Adam7, in the order the file holds them.
const adam7_passes = [_]Pass{
    .{ .start_x = 0, .start_y = 0, .step_x = 8, .step_y = 8 },
    .{ .start_x = 4, .start_y = 0, .step_x = 8, .step_y = 8 },
    .{ .start_x = 0, .start_y = 4, .step_x = 4, .step_y = 8 },
    .{ .start_x = 2, .start_y = 0, .step_x = 4, .step_y = 4 },
    .{ .start_x = 0, .start_y = 2, .step_x = 2, .step_y = 4 },
    .{ .start_x = 1, .start_y = 0, .step_x = 2, .step_y = 2 },
    .{ .start_x = 0, .start_y = 1, .step_x = 1, .step_y = 2 },
};

/// The picture as one pass that starts at the top left and steps one pixel.
const whole_pass = [_]Pass{.{ .start_x = 0, .start_y = 0, .step_x = 1, .step_y = 1 }};

/// How many pixels a pass has along an edge of `whole` pixels.
fn passCount(whole: u32, start: u32, step: u32) usize {
    if (whole <= start) return 0;
    return (whole - start + step - 1) / step;
}

/// The filter every row takes: none at all, or the five in turn, one row after
/// the other, so unfiltering against the previous row of the pass is exercised.
const Filters = enum { zero, cycle };

fn filterKind(filters: Filters, row: usize) u8 {
    return switch (filters) {
        .zero => 0,
        .cycle => @intCast(row % 5),
    };
}

/// The samples of one row of `count` pixels, the leftmost of them at column
/// `first_x`, every next one `step_x` to the right, packed as PNG packs them.
fn packRow(alloc: Allocator, p: Picture, y: usize, first_x: usize, step_x: usize, count: usize) ![]u8 {
    const channels = channelsOf(p.color);
    const row_len = (count * channels * p.depth + 7) / 8;
    const out = try alloc.alloc(u8, row_len);
    errdefer alloc.free(out);
    @memset(out, 0);

    if (p.depth == 16) {
        for (0..count) |i| {
            const x = first_x + i * step_x;
            for (0..channels) |c| {
                const value = p.samples[(y * p.width + x) * channels + c];
                const at = (i * channels + c) * 2;
                out[at] = @intCast(value >> 8);
                out[at + 1] = @intCast(value & 0xff);
            }
        }
    } else if (p.depth == 8) {
        for (0..count) |i| {
            const x = first_x + i * step_x;
            for (0..channels) |c| {
                out[i * channels + c] = @intCast(p.samples[(y * p.width + x) * channels + c] & 0xff);
            }
        }
    } else {
        // One palette index a pixel, packed into the byte the way the reader
        // unpacks it.
        const per_byte: usize = 8 / @as(usize, p.depth);
        for (0..count) |i| {
            const x = first_x + i * step_x;
            const value: u8 = @intCast(p.samples[y * p.width + x] & 0xff);
            const at = i / per_byte;
            const shift: u3 = @intCast((per_byte - 1 - (i % per_byte)) * @as(usize, p.depth));
            out[at] |= value << shift;
        }
    }
    return out;
}

/// One row of the picture data: the filter byte's value, then the row's bytes
/// with the filter taken off.
fn filterRow(dst: []u8, row: []const u8, previous: ?[]const u8, bpp: usize, kind: u8) void {
    for (row, 0..) |value, i| {
        const left: u8 = if (i >= bpp) row[i - bpp] else 0;
        const above: u8 = if (previous) |prev| prev[i] else 0;
        const upper_left: u8 = if (previous) |prev| (if (i >= bpp) prev[i - bpp] else 0) else 0;
        dst[i] = switch (kind) {
            0 => value,
            1 => value -% left,
            2 => value -% above,
            3 => value -% @as(u8, @intCast((@as(u16, left) + @as(u16, above)) / 2)),
            4 => value -% paeth(left, above, upper_left),
            else => unreachable,
        };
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

/// The picture data as the file holds it: for every pass a filter byte and a
/// row for each of its rows. An empty pass has no bytes at all.
fn rawData(alloc: Allocator, p: Picture, interlaced: bool, filters: Filters) ![]u8 {
    const passes: []const Pass = if (interlaced) &adam7_passes else &whole_pass;
    const bpp = @max(1, (channelsOf(p.color) * p.depth + 7) / 8);

    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);

    for (passes) |pass| {
        const across = passCount(p.width, pass.start_x, pass.step_x);
        const down = passCount(p.height, pass.start_y, pass.step_y);
        if (across == 0 or down == 0) continue;

        // Each pass is a small picture of its own: its first row has no row
        // above it.
        var previous: ?[]u8 = null;
        defer if (previous) |row| alloc.free(row);
        for (0..down) |j| {
            const y = pass.start_y + j * pass.step_y;
            const row = try packRow(alloc, p, y, pass.start_x, pass.step_x, across);
            defer alloc.free(row);

            const kind = filterKind(filters, j);
            try out.append(alloc, kind);
            const at = out.items.len;
            try out.appendNTimes(alloc, 0, row.len);
            filterRow(out.items[at..][0..row.len], row, if (previous) |prev| prev else null, bpp, kind);

            if (previous) |old| alloc.free(old);
            previous = try alloc.dupe(u8, row);
        }
    }
    return out.toOwnedSlice(alloc);
}

// ── The PNG writer ────────────────────────────────────────────────────────

const signature = [_]u8{ 0x89, 'P', 'N', 'G', 0x0d, 0x0a, 0x1a, 0x0a };

fn writeChunk(alloc: Allocator, out: *std.ArrayList(u8), kind: []const u8, data: []const u8) !void {
    var len_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_buf, @intCast(data.len), .big);
    try out.appendSlice(alloc, &len_buf);
    try out.appendSlice(alloc, kind);
    try out.appendSlice(alloc, data);
    var crc = std.hash.Crc32.init();
    crc.update(kind);
    crc.update(data);
    var crc_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &crc_buf, crc.final(), .big);
    try out.appendSlice(alloc, &crc_buf);
}

/// A zlib stream of stored blocks: two header bytes, the blocks, Adler-32.
fn zlibStore(alloc: Allocator, data: []const u8) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, &.{ 0x78, 0x01 });

    var pos: usize = 0;
    while (true) {
        const len = @min(data.len - pos, 65535);
        const last = pos + len == data.len;
        try out.append(alloc, if (last) 1 else 0);
        var len_buf: [4]u8 = undefined;
        std.mem.writeInt(u16, len_buf[0..2], @intCast(len), .little);
        std.mem.writeInt(u16, len_buf[2..4], ~@as(u16, @intCast(len)), .little);
        try out.appendSlice(alloc, &len_buf);
        try out.appendSlice(alloc, data[pos..][0..len]);
        pos += len;
        if (last) break;
    }

    var adler: [4]u8 = undefined;
    std.mem.writeInt(u32, &adler, std.hash.Adler32.hash(data), .big);
    try out.appendSlice(alloc, &adler);
    return out.toOwnedSlice(alloc);
}

/// A PNG file that holds the picture data `raw` - a filter byte and a row for
/// each row of each pass - as it stands.
fn pngOf(alloc: Allocator, p: Picture, interlaced: bool, raw: []const u8) ![]u8 {
    const zlib = try zlibStore(alloc, raw);
    defer alloc.free(zlib);

    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, &signature);

    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], p.width, .big);
    std.mem.writeInt(u32, ihdr[4..8], p.height, .big);
    ihdr[8] = p.depth;
    ihdr[9] = p.color;
    ihdr[10] = 0;
    ihdr[11] = 0;
    ihdr[12] = if (interlaced) 1 else 0;
    try writeChunk(alloc, &out, "IHDR", &ihdr);
    if (p.palette.len != 0) try writeChunk(alloc, &out, "PLTE", p.palette);
    if (p.trns.len != 0) try writeChunk(alloc, &out, "tRNS", p.trns);
    try writeChunk(alloc, &out, "IDAT", zlib);
    try writeChunk(alloc, &out, "IEND", &.{});
    return out.toOwnedSlice(alloc);
}

fn pngBytes(alloc: Allocator, p: Picture, interlaced: bool, filters: Filters) ![]u8 {
    const raw = try rawData(alloc, p, interlaced, filters);
    defer alloc.free(raw);
    return try pngOf(alloc, p, interlaced, raw);
}

// ── The tests ─────────────────────────────────────────────────────────────

/// The same picture written straight and written Adam7 decodes to the same
/// red, green, blue and alpha.
fn expectSamePicture(alloc: Allocator, p: Picture) !void {
    const plain = try pngBytes(alloc, p, false, .zero);
    defer alloc.free(plain);
    const interlaced = try pngBytes(alloc, p, true, .zero);
    defer alloc.free(interlaced);

    var straight = image_decode.decodeBytes(alloc, plain) orelse return error.TestUnexpectedResult;
    defer straight.deinit(alloc);
    var adam7 = image_decode.decodeBytes(alloc, interlaced) orelse return error.TestUnexpectedResult;
    defer adam7.deinit(alloc);

    try std.testing.expectEqual(p.width, straight.width);
    try std.testing.expectEqual(p.height, straight.height);
    try std.testing.expectEqual(p.width, adam7.width);
    try std.testing.expectEqual(p.height, adam7.height);
    try std.testing.expectEqualSlices(u8, straight.rgba, adam7.rgba);
}

test "B6-ADAM7 a 13x9 RGBA picture decodes the same interlaced and straight" {
    const alloc = std.testing.allocator;
    const p = try picture(alloc, 13, 9, 8, 6, &.{}, &.{});
    defer alloc.free(p.samples);
    try expectSamePicture(alloc, p);
}

test "B6-ADAM7 1x1, 2x3 and 8x8 pictures decode the same interlaced and straight" {
    const alloc = std.testing.allocator;
    const sizes = [_][2]u32{ .{ 1, 1 }, .{ 2, 3 }, .{ 8, 8 } };
    for (sizes) |size| {
        const p = try picture(alloc, size[0], size[1], 8, 6, &.{}, &.{});
        defer alloc.free(p.samples);
        try expectSamePicture(alloc, p);
    }
}

test "B6-ADAM7 a 9x9 RGB picture decodes the same interlaced and straight" {
    const alloc = std.testing.allocator;
    const p = try picture(alloc, 9, 9, 8, 2, &.{}, &.{});
    defer alloc.free(p.samples);
    try expectSamePicture(alloc, p);
}

test "B6-ADAM7 grey and grey with alpha decode the same interlaced and straight" {
    const alloc = std.testing.allocator;
    const grey = try picture(alloc, 11, 6, 8, 0, &.{}, &.{});
    defer alloc.free(grey.samples);
    try expectSamePicture(alloc, grey);

    const grey_alpha = try picture(alloc, 11, 6, 8, 4, &.{}, &.{});
    defer alloc.free(grey_alpha.samples);
    try expectSamePicture(alloc, grey_alpha);
}

test "B6-ADAM7 every palette depth decodes the same interlaced and straight" {
    const alloc = std.testing.allocator;
    const palette = [_]u8{
        255, 0,   0,
        0,   255, 0,
        0,   0,   255,
        128, 128, 128,
    };
    const trns = [_]u8{ 0, 128, 255 };
    const depths = [_]u8{ 1, 2, 4, 8 };
    for (depths) |depth| {
        const p = try picture(alloc, 13, 9, depth, 3, &palette, &trns);
        defer alloc.free(p.samples);
        try expectSamePicture(alloc, p);
    }
}

test "B6-ADAM7 16-bit pictures decode the same interlaced and straight" {
    const alloc = std.testing.allocator;
    const grey = try picture(alloc, 13, 9, 16, 0, &.{}, &.{});
    defer alloc.free(grey.samples);
    try expectSamePicture(alloc, grey);

    const rgb = try picture(alloc, 9, 11, 16, 2, &.{}, &.{});
    defer alloc.free(rgb.samples);
    try expectSamePicture(alloc, rgb);

    const rgba = try picture(alloc, 7, 5, 16, 6, &.{}, &.{});
    defer alloc.free(rgba.samples);
    try expectSamePicture(alloc, rgba);
}

test "B6-ADAM7 filter types 1 to 4 are unfiltered pass by pass" {
    const alloc = std.testing.allocator;
    const p = try picture(alloc, 11, 7, 8, 2, &.{}, &.{});
    defer alloc.free(p.samples);

    // The ground truth: the same picture written straight, no filter at all.
    const plain = try pngBytes(alloc, p, false, .zero);
    defer alloc.free(plain);
    var straight = image_decode.decodeBytes(alloc, plain) orelse return error.TestUnexpectedResult;
    defer straight.deinit(alloc);

    // Every row of every pass takes the next of the five filters, so a pass
    // row that is unfiltered against the wrong row above it comes out wrong.
    const interlaced = try pngBytes(alloc, p, true, .cycle);
    defer alloc.free(interlaced);
    var adam7 = image_decode.decodeBytes(alloc, interlaced) orelse return error.TestUnexpectedResult;
    defer adam7.deinit(alloc);

    try std.testing.expectEqualSlices(u8, straight.rgba, adam7.rgba);
}

test "B6-ADAM7 a truncated Adam7 stream is an error, never half a picture" {
    const alloc = std.testing.allocator;
    const p = try picture(alloc, 13, 9, 8, 6, &.{}, &.{});
    defer alloc.free(p.samples);

    const raw = try rawData(alloc, p, true, .zero);
    defer alloc.free(raw);
    // The last pass of the picture, and a few bytes of the one before it.
    const cuts = [_]usize{ raw.len - 1, raw.len - 7, raw.len / 2 };
    for (cuts) |cut| {
        const short = try pngOf(alloc, p, true, raw[0..cut]);
        defer alloc.free(short);
        try std.testing.expect(image_decode.decodeBytes(alloc, short) == null);
    }

    // The whole picture is a picture.
    const whole = try pngOf(alloc, p, true, raw);
    defer alloc.free(whole);
    var image = image_decode.decodeBytes(alloc, whole) orelse return error.TestUnexpectedResult;
    defer image.deinit(alloc);
    try std.testing.expectEqual(@as(u32, 13), image.width);
}

test "B6-ADAM7 an interlaced PNG inside every limit goes out as it is" {
    const alloc = std.testing.allocator;
    const p = try picture(alloc, 13, 9, 8, 6, &.{}, &.{});
    defer alloc.free(p.samples);
    const interlaced = try pngBytes(alloc, p, true, .zero);
    defer alloc.free(interlaced);

    var prepared = switch (try pi_image.prepare(alloc, "image/png", interlaced, .{})) {
        .ok => |prepared| prepared,
        .failed => return error.TestExpectedEqual,
    };
    defer prepared.deinit(alloc);
    try std.testing.expectEqualSlices(u8, interlaced, prepared.data);
    try std.testing.expectEqualStrings("image/png", prepared.mime_type);
    try std.testing.expect(!prepared.resized);
    try std.testing.expectEqual(@as(u32, 13), prepared.width);
    try std.testing.expectEqual(@as(u32, 9), prepared.height);
    try std.testing.expectEqual(@as(u32, 13), prepared.original_width);
    try std.testing.expectEqual(@as(u32, 9), prepared.original_height);
}

test "B6-ADAM7 an interlaced PNG over the edge limit is resized like the straight one" {
    const alloc = std.testing.allocator;
    // 2100 wide is past the 2000 pixel edge of the default limits.
    const p = try picture(alloc, 2100, 10, 8, 2, &.{}, &.{});
    defer alloc.free(p.samples);

    const plain = try pngBytes(alloc, p, false, .zero);
    defer alloc.free(plain);
    const interlaced = try pngBytes(alloc, p, true, .zero);
    defer alloc.free(interlaced);

    var straight = switch (try pi_image.prepare(alloc, "image/png", plain, .{})) {
        .ok => |prepared| prepared,
        .failed => return error.TestExpectedEqual,
    };
    defer straight.deinit(alloc);
    var adam7 = switch (try pi_image.prepare(alloc, "image/png", interlaced, .{})) {
        .ok => |prepared| prepared,
        .failed => return error.TestExpectedEqual,
    };
    defer adam7.deinit(alloc);

    try std.testing.expect(straight.resized);
    try std.testing.expectEqual(@as(u32, 2000), straight.width);
    try std.testing.expectEqual(@as(u32, 10), straight.height);
    try std.testing.expectEqual(@as(u32, 2100), straight.original_width);

    try std.testing.expect(adam7.resized);
    try std.testing.expectEqual(straight.width, adam7.width);
    try std.testing.expectEqual(straight.height, adam7.height);
    try std.testing.expectEqual(straight.original_width, adam7.original_width);
    try std.testing.expectEqual(straight.original_height, adam7.original_height);
    try std.testing.expectEqualStrings(straight.mime_type, adam7.mime_type);
    try std.testing.expectEqualSlices(u8, straight.data, adam7.data);
}
