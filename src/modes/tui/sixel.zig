//! Sixel encoder: the inline-picture protocol Windows Terminal speaks.
//!
//! A sixel carries six pixels in a vertical column in one character: the
//! character code minus 0x3F is the six-bit pattern, and the least
//! significant bit is the topmost pixel of the group (DEC VT3xx Programmer
//! Reference, chapter 14). A whole picture travels in one device control
//! string: `ESC P q <raster attributes> <palette> <data> ESC \`.
//!
//! Palette mode, not high colour. The palette is built from the picture
//! itself, so the encoded bytes stay bounded and every terminal that speaks
//! sixel can draw the result.
//!
//! The encoded size is bounded on purpose. The picture is scaled into the
//! box the caller asks for (a terminal area measured in cells), the palette
//! is capped, and the encoder shrinks the picture further until the encoded
//! bytes fit the cap. A picture that cannot be encoded is an error, never a
//! half-written escape sequence.

const std = @import("std");

pub const Error = error{
    /// The picture does not fit the bounds the caller asked for.
    ImageTooLarge,
    /// The encoded picture would exceed the byte cap even at one pixel.
    OutputTooLarge,
    OutOfMemory,
};

/// How the picture is fitted into the terminal and how big it may get.
pub const Options = struct {
    /// Terminal columns the picture spans.
    cols: usize = 80,
    /// Terminal rows the picture spans.
    rows: usize = 8,
    /// Pixels in one terminal cell, horizontally.
    cell_w: usize = 8,
    /// Pixels in one terminal cell, vertically.
    cell_h: usize = 16,
    /// Colours in the palette.
    max_colors: usize = 64,
    /// Hard cap on the encoded bytes.
    max_bytes: usize = 256 * 1024,
};

/// The smallest palette the encoder falls back to when it has to shrink.
const min_colors: usize = 4;

/// The most palette entries a sixel can carry: the index is one byte.
const max_palette: usize = 256;

/// Encode a picture as one sixel escape sequence, fitted into the box the
/// caller asks for.
///
/// `rgba` is `width * height * 4` bytes, row major, top row first. The
/// picture keeps its shape and is scaled until it fits the box; the box is
/// measured in cells, so the pixel size of the result depends on the cell
/// size the caller believes the terminal has.
///
/// The caller owns the returned bytes.
pub fn encode(
    alloc: std.mem.Allocator,
    rgba: []const u8,
    width: usize,
    height: usize,
    opts: Options,
) Error![]u8 {
    if (opts.cols == 0 or opts.rows == 0) return error.ImageTooLarge;
    if (opts.cell_w == 0 or opts.cell_h == 0) return error.ImageTooLarge;
    const box_w = opts.cols * opts.cell_w;
    const box_h = opts.rows * opts.cell_h;
    if (box_w == 0 or box_h == 0) return error.ImageTooLarge;
    if (width == 0 or height == 0) return error.ImageTooLarge;

    // Fit the picture into the box, keeping its shape. The width binds when
    // the box is narrower than the picture is wide, the height otherwise.
    const w64 = @as(u64, width);
    const h64 = @as(u64, height);
    const bw = @as(u64, box_w);
    const bh = @as(u64, box_h);
    var out_w: usize = undefined;
    var out_h: usize = undefined;
    if (bw * h64 <= bh * w64) {
        out_w = box_w;
        out_h = @intCast(@max(1, h64 * bw / w64));
    } else {
        out_h = box_h;
        out_w = @intCast(@max(1, w64 * bh / h64));
    }
    return encodePixels(alloc, rgba, width, height, out_w, out_h, opts);
}

/// Encode a picture as one sixel escape sequence, at a given pixel size.
///
/// The picture is not scaled into a box: it is drawn at `out_w` by `out_h`
/// pixels, which is what the raster attributes then tell the terminal.
pub fn encodePixels(
    alloc: std.mem.Allocator,
    rgba: []const u8,
    width: usize,
    height: usize,
    out_w: usize,
    out_h: usize,
    opts: Options,
) Error![]u8 {
    if (width == 0 or height == 0) return error.ImageTooLarge;
    if (out_w == 0 or out_h == 0) return error.ImageTooLarge;
    if (width > std.math.maxInt(usize) / height) return error.ImageTooLarge;
    if (width * height > std.math.maxInt(usize) / 4) return error.ImageTooLarge;
    if (rgba.len != width * height * 4) return error.ImageTooLarge;

    var colors = @min(@max(1, opts.max_colors), max_palette);
    var w = out_w;
    var h = out_h;
    while (true) {
        const out = try encodeOnce(alloc, rgba, width, height, w, h, colors);
        if (out.len <= opts.max_bytes) return out;
        alloc.free(out);
        if (w == 1 and h == 1) return error.OutputTooLarge;
        // Shrink and try again: a smaller picture needs fewer bytes.
        w = (w + 1) / 2;
        h = (h + 1) / 2;
        if (colors > min_colors) colors = (colors + 1) / 2;
    }
}

/// One attempt at the encoding, at a fixed picture size and palette size.
fn encodeOnce(
    alloc: std.mem.Allocator,
    rgba: []const u8,
    width: usize,
    height: usize,
    out_w: usize,
    out_h: usize,
    max_colors: usize,
) Error![]u8 {
    const scaled = try scale(alloc, rgba, width, height, out_w, out_h);
    defer alloc.free(scaled);

    const palette = try buildPalette(alloc, scaled, out_w, out_h, max_colors);
    defer alloc.free(palette);

    const index = try mapPalette(alloc, scaled, out_w, out_h, palette);
    defer alloc.free(index);

    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);

    // The device control string, then the raster attributes: a square
    // pixel (1;1) and the picture size in pixels.
    try out.appendSlice(alloc, "\x1bPq\"1;1;");
    try out.print(alloc, "{d};{d}", .{ out_w, out_h });

    // The palette. The components are percentages, 0 to 100.
    for (palette, 0..) |rgb, i| {
        try out.print(alloc, "#{d};2;{d};{d};{d}", .{
            i,
            component(rgb, 0),
            component(rgb, 1),
            component(rgb, 2),
        });
    }

    // The picture: one band of six rows at a time. Within a band every
    // colour is drawn in its own pass, because a column of the band can
    // hold more than one colour. A pass starts at the left margin again
    // with `$`, and `-` moves on to the next band.
    const bands = (out_h + 5) / 6;
    var band: usize = 0;
    while (band < bands) : (band += 1) {
        var last: ?usize = null;
        for (palette, 0..) |_, k| {
            if (colorInBand(index, out_w, out_h, band, @intCast(k))) last = k;
        }
        var color: usize = 0;
        while (color < palette.len) : (color += 1) {
            if (!colorInBand(index, out_w, out_h, band, @intCast(color))) continue;
            try out.print(alloc, "#{d}", .{color});
            try emitBand(alloc, &out, index, out_w, out_h, band, @intCast(color));
            if (last != color) try out.append(alloc, '$');
        }
        if (band + 1 < bands) try out.append(alloc, '-');
    }

    // The string terminator.
    try out.appendSlice(alloc, "\x1b\\");
    return out.toOwnedSlice(alloc);
}

/// The red component of a packed colour, as a percentage.
fn component(rgb: u32, which: u8) u8 {
    const shift: u5 = switch (which) {
        0 => 16,
        1 => 8,
        else => 0,
    };
    const value: u32 = (rgb >> shift) & 0xff;
    return @intCast((value * 100 + 127) / 255);
}

/// Is colour `color` used anywhere in band `band`?
fn colorInBand(index: []const u8, width: usize, height: usize, band: usize, color: u8) bool {
    const top = band * 6;
    var row = top;
    while (row < top + 6 and row < height) : (row += 1) {
        const line = index[row * width ..][0..width];
        for (line) |px| {
            if (px == color) return true;
        }
    }
    return false;
}

/// Write the sixel characters of one colour in one band.
fn emitBand(
    alloc: std.mem.Allocator,
    out: *std.ArrayList(u8),
    index: []const u8,
    width: usize,
    height: usize,
    band: usize,
    color: u8,
) Error!void {
    const top = band * 6;
    var x: usize = 0;
    while (x < width) {
        const bits = columnBits(index, width, height, top, x, color);
        // How far the same column repeats. The repeat count of the DECGRI
        // introducer is 255 on real hardware.
        var run: usize = 1;
        while (x + run < width and run < 255) : (run += 1) {
            if (columnBits(index, width, height, top, x + run, color) != bits) break;
        }
        const ch: u8 = 0x3f + bits;
        if (run > 3) {
            try out.print(alloc, "!{d}{c}", .{ run, ch });
        } else {
            var k: usize = 0;
            while (k < run) : (k += 1) try out.append(alloc, ch);
        }
        x += run;
    }
}

/// The six bits of one column of a band, for one colour.
fn columnBits(
    index: []const u8,
    width: usize,
    height: usize,
    top: usize,
    x: usize,
    color: u8,
) u8 {
    var bits: u8 = 0;
    var i: usize = 0;
    while (i < 6) : (i += 1) {
        if (top + i < height and index[(top + i) * width + x] == color) {
            bits |= @as(u8, 1) << @intCast(i);
        }
    }
    return bits;
}

/// Scale the picture into `dw` by `dh` pixels with a box filter.
///
/// Transparent pixels are composited over white first: a terminal has no
/// alpha, so the picture has to pick a background.
fn scale(
    alloc: std.mem.Allocator,
    rgba: []const u8,
    sw: usize,
    sh: usize,
    dw: usize,
    dh: usize,
) Error![]u8 {
    const out = try alloc.alloc(u8, dw * dh * 4);
    errdefer alloc.free(out);
    if (sw == dw and sh == dh) {
        @memcpy(out, rgba);
        return out;
    }
    for (0..dh) |y| {
        const y0 = y * sh / dh;
        const y1 = @max(y0 + 1, (y + 1) * sh / dh);
        for (0..dw) |x| {
            const x0 = x * sw / dw;
            const x1 = @max(x0 + 1, (x + 1) * sw / dw);
            var r: u64 = 0;
            var g: u64 = 0;
            var b: u64 = 0;
            var n: u64 = 0;
            var yy = y0;
            while (yy < y1) : (yy += 1) {
                var xx = x0;
                while (xx < x1) : (xx += 1) {
                    const o = (yy * sw + xx) * 4;
                    const a = @as(u64, rgba[o + 3]);
                    const inv = 255 - a;
                    r += @as(u64, rgba[o]) * a + 255 * inv;
                    g += @as(u64, rgba[o + 1]) * a + 255 * inv;
                    b += @as(u64, rgba[o + 2]) * a + 255 * inv;
                    n += 1;
                }
            }
            const d = (y * dw + x) * 4;
            const div = n * 255;
            out[d] = @intCast(r / div);
            out[d + 1] = @intCast(g / div);
            out[d + 2] = @intCast(b / div);
            out[d + 3] = 255;
        }
    }
    return out;
}

/// A colour of the picture: red, green and blue packed in one word.
const Packed = u32;

/// Build the palette of the picture, at most `max_colors` entries.
///
/// When the picture has more colours than the palette can hold, the colours
/// are cut into boxes (median cut) and every box becomes one palette entry.
fn buildPalette(
    alloc: std.mem.Allocator,
    scaled: []const u8,
    width: usize,
    height: usize,
    max_colors: usize,
) Error![]Packed {
    var counts = std.AutoHashMapUnmanaged(Packed, u32).empty;
    defer counts.deinit(alloc);

    const pixels = width * height;
    var i: usize = 0;
    while (i < pixels) : (i += 1) {
        const o = i * 4;
        const rgb = (@as(Packed, scaled[o]) << 16) |
            (@as(Packed, scaled[o + 1]) << 8) |
            @as(Packed, scaled[o + 2]);
        const gop = try counts.getOrPut(alloc, rgb);
        if (!gop.found_existing) gop.value_ptr.* = 0;
        gop.value_ptr.* += 1;
    }

    var entries = std.ArrayList(Entry).empty;
    defer entries.deinit(alloc);
    var it = counts.iterator();
    while (it.next()) |kv| {
        try entries.append(alloc, .{ .color = kv.key_ptr.*, .count = kv.value_ptr.* });
    }
    if (entries.items.len == 0) return alloc.alloc(Packed, 0);

    // The order of the palette is the order of the colours, so the same
    // picture always encodes to the same bytes.
    std.mem.sortUnstable(Entry, entries.items, {}, entryLessByColor);

    if (entries.items.len <= max_colors) {
        const palette = try alloc.alloc(Packed, entries.items.len);
        for (entries.items, 0..) |e, k| palette[k] = e.color;
        return palette;
    }

    // Median cut. Every box owns a range of the entry list.
    var boxes = std.ArrayList(Box).empty;
    defer boxes.deinit(alloc);
    try boxes.append(alloc, boxOf(entries.items, 0, entries.items.len));

    while (boxes.items.len < max_colors) {
        // The box with the most pixels is the one worth cutting.
        var pick: ?usize = null;
        for (boxes.items, 0..) |b, bi| {
            if (b.hi - b.lo < 2) continue;
            if (pick == null or b.count > boxes.items[pick.?].count) pick = bi;
        }
        const pi = pick orelse break;
        const b = boxes.items[pi];

        // Cut along the longest side of the box.
        var axis: u8 = 0;
        var widest = b.rmax - b.rmin;
        if (b.gmax - b.gmin > widest) {
            widest = b.gmax - b.gmin;
            axis = 1;
        }
        if (b.bmax - b.bmin > widest) axis = 2;

        const slice = entries.items[b.lo..b.hi];
        std.mem.sortUnstable(Entry, slice, axis, entryLessByAxis);

        // Cut where half the pixels are, so both halves carry some weight.
        const half = b.count / 2;
        var sum: u64 = 0;
        var cut: usize = 0;
        for (slice, 0..) |e, k| {
            sum += e.count;
            cut = k + 1;
            if (sum >= half) break;
        }
        if (cut == 0) cut = 1;
        if (cut >= slice.len) cut = slice.len - 1;

        boxes.items[pi] = boxOf(entries.items, b.lo, b.lo + cut);
        try boxes.append(alloc, boxOf(entries.items, b.lo + cut, b.hi));
    }

    const palette = try alloc.alloc(Packed, boxes.items.len);
    for (boxes.items, 0..) |b, k| palette[k] = boxColor(entries.items, b);
    return palette;
}

/// One colour of the picture and how often it occurs.
const Entry = struct {
    color: Packed,
    count: u32,
};

/// Compare two entries by colour.
fn entryLessByColor(_: void, lhs: Entry, rhs: Entry) bool {
    return lhs.color < rhs.color;
}

/// Compare two entries by the given colour channel.
fn entryLessByAxis(axis: u8, lhs: Entry, rhs: Entry) bool {
    const l = channel(lhs.color, axis);
    const r = channel(rhs.color, axis);
    if (l != r) return l < r;
    return lhs.color < rhs.color;
}

/// One channel of a packed colour.
fn channel(rgb: Packed, axis: u8) u8 {
    const shift: u5 = switch (axis) {
        0 => 16,
        1 => 8,
        else => 0,
    };
    return @intCast((rgb >> shift) & 0xff);
}

/// A box of the picture: a range of colours that will become one palette
/// entry.
const Box = struct {
    lo: usize,
    hi: usize,
    count: u32,
    rmin: u8,
    rmax: u8,
    gmin: u8,
    gmax: u8,
    bmin: u8,
    bmax: u8,
};

/// The box that holds the colours of the list between `lo` and `hi`.
fn boxOf(entries: []const Entry, lo: usize, hi: usize) Box {
    var b = Box{
        .lo = lo,
        .hi = hi,
        .count = 0,
        .rmin = 255,
        .rmax = 0,
        .gmin = 255,
        .gmax = 0,
        .bmin = 255,
        .bmax = 0,
    };
    for (entries[lo..hi]) |e| {
        b.count += e.count;
        const r = channel(e.color, 0);
        const g = channel(e.color, 1);
        const bl = channel(e.color, 2);
        b.rmin = @min(b.rmin, r);
        b.rmax = @max(b.rmax, r);
        b.gmin = @min(b.gmin, g);
        b.gmax = @max(b.gmax, g);
        b.bmin = @min(b.bmin, bl);
        b.bmax = @max(b.bmax, bl);
    }
    return b;
}

/// The palette colour of a box: the average of its colours, weighted by how
/// often each one occurs.
fn boxColor(entries: []const Entry, b: Box) Packed {
    var r: u64 = 0;
    var g: u64 = 0;
    var bl: u64 = 0;
    var n: u64 = 0;
    for (entries[b.lo..b.hi]) |e| {
        r += @as(u64, channel(e.color, 0)) * e.count;
        g += @as(u64, channel(e.color, 1)) * e.count;
        bl += @as(u64, channel(e.color, 2)) * e.count;
        n += e.count;
    }
    if (n == 0) return 0;
    return (@as(Packed, @intCast(r / n)) << 16) |
        (@as(Packed, @intCast(g / n)) << 8) |
        @as(Packed, @intCast(bl / n));
}

/// Map every pixel of the picture to a palette entry.
///
/// A pixel goes to the palette colour nearest to it. The map is kept so the
/// same colour is only looked up once.
fn mapPalette(
    alloc: std.mem.Allocator,
    scaled: []const u8,
    width: usize,
    height: usize,
    palette: []const Packed,
) Error![]u8 {
    const index = try alloc.alloc(u8, width * height);
    errdefer alloc.free(index);
    if (palette.len == 0) {
        @memset(index, 0);
        return index;
    }
    var cache = std.AutoHashMapUnmanaged(Packed, u8).empty;
    defer cache.deinit(alloc);

    const pixels = width * height;
    var i: usize = 0;
    while (i < pixels) : (i += 1) {
        const o = i * 4;
        const rgb = (@as(Packed, scaled[o]) << 16) |
            (@as(Packed, scaled[o + 1]) << 8) |
            @as(Packed, scaled[o + 2]);
        if (cache.get(rgb)) |hit| {
            index[i] = hit;
            continue;
        }
        var best: u8 = 0;
        var best_dist: u64 = std.math.maxInt(u64);
        for (palette, 0..) |c, pi| {
            const dr = @as(i64, channel(rgb, 0)) - @as(i64, channel(c, 0));
            const dg = @as(i64, channel(rgb, 1)) - @as(i64, channel(c, 1));
            const db = @as(i64, channel(rgb, 2)) - @as(i64, channel(c, 2));
            const dist: u64 = @intCast(dr * dr + dg * dg + db * db);
            if (dist < best_dist) {
                best_dist = dist;
                best = @intCast(pi);
            }
        }
        index[i] = best;
        try cache.put(alloc, rgb, best);
    }
    return index;
}

/// A comptime array of `n` bytes.
///
/// 0.17 removed the `**` array-repeat operator.
fn bytes(comptime n: usize, value: u8) [n]u8 {
    var out: [n]u8 = undefined;
    @memset(&out, value);
    return out;
}

test "sixel: a one pixel red picture is one escape sequence" {
    const alloc = std.testing.allocator;
    const rgba = [_]u8{ 0xff, 0x00, 0x00, 0xff };
    const out = try encodePixels(alloc, &rgba, 1, 1, 1, 1, .{});
    defer alloc.free(out);
    try std.testing.expectEqualStrings("\x1bPq\"1;1;1;1#0;2;100;0;0#0@\x1b\\", out);
}

test "sixel: a black pixel is painted like any other colour" {
    const alloc = std.testing.allocator;
    const rgba = [_]u8{ 0x00, 0x00, 0x00, 0xff };
    const out = try encodePixels(alloc, &rgba, 1, 1, 1, 1, .{});
    defer alloc.free(out);
    try std.testing.expectEqualStrings("\x1bPq\"1;1;1;1#0;2;0;0;0#0@\x1b\\", out);
}

test "sixel: a column without a pixel of that colour is the empty character" {
    const alloc = std.testing.allocator;
    // Two columns: the left one is red, the right one is not painted by
    // the red pass. The empty character paints nothing, it only moves on.
    const rgba = [_]u8{
        0xff, 0x00, 0x00, 0xff,
        0x00, 0x00, 0x00, 0xff,
    };
    const out = try encodePixels(alloc, &rgba, 2, 1, 2, 1, .{});
    defer alloc.free(out);
    try std.testing.expectEqualStrings("\x1bPq\"1;1;2;1#0;2;0;0;0#1;2;100;0;0#0?@$#1@?\x1b\\", out);
}

test "sixel: the least significant bit is the topmost pixel of the group" {
    const alloc = std.testing.allocator;
    // Two rows: the top one red, the one below it black. The top row is
    // bit 0 of the group, so its character is 0x3f + 1.
    const rgba = [_]u8{
        0xff, 0x00, 0x00, 0xff,
        0x00, 0x00, 0x00, 0xff,
    };
    const out = try encodePixels(alloc, &rgba, 1, 2, 1, 2, .{});
    defer alloc.free(out);
    try std.testing.expectEqualStrings("\x1bPq\"1;1;1;2#0;2;0;0;0#1;2;100;0;0#0A$#1@\x1b\\", out);
}

test "sixel: a run of the same pixel is written once" {
    const alloc = std.testing.allocator;
    const rgba = bytes(64, 0xff);
    const out = try encodePixels(alloc, &rgba, 4, 4, 4, 4, .{});
    defer alloc.free(out);
    // Four white pixels in a row: one character, then the repeat. Four rows
    // of the group are set, so the character is 0x3f + 0x0f.
    try std.testing.expect(std.mem.indexOf(u8, out, "!4N") != null);
}

test "sixel: the picture is scaled into the box the caller asks for" {
    const alloc = std.testing.allocator;
    // A 4 by 4 picture in a box of one cell of 8 by 16 pixels: the shape is
    // kept, so the picture becomes 8 by 8 pixels.
    const rgba = bytes(64, 0xff);
    const out = try encode(alloc, &rgba, 4, 4, .{ .cols = 1, .rows = 1 });
    defer alloc.free(out);
    try std.testing.expect(std.mem.startsWith(u8, out, "\x1bPq\"1;1;8;8"));
}

test "sixel: a picture that cannot be encoded is an error, not a broken escape" {
    const alloc = std.testing.allocator;
    const rgba = bytes(16, 0xff);
    const res = encodePixels(alloc, &rgba, 2, 2, 2, 2, .{ .max_bytes = 4 });
    try std.testing.expectError(error.OutputTooLarge, res);
}

test "sixel: a picture that is not a picture is refused" {
    const alloc = std.testing.allocator;
    const rgba = bytes(8, 0xff);
    try std.testing.expectError(error.ImageTooLarge, encodePixels(alloc, &rgba, 2, 3, 2, 2, .{}));
    try std.testing.expectError(error.ImageTooLarge, encodePixels(alloc, &rgba, 0, 0, 1, 1, .{}));
}
