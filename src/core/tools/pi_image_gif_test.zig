//! PI140-B6: the pictures Pi decodes before it measures them.
//!
//! Pi 1.4.0 hands every picture to Photon before it looks at the limits
//! (`image-resize-core.js:44-47`: `PhotonImage.new_from_byteslice`), so a file
//! Photon cannot decode is refused even when it would have fitted, and a GIF is
//! measured on its first frame. pz reads PNG with `image_decode.zig` and GIF
//! with the vendored stb (`src/core/image_gif.zig`); these tests check that the
//! two readers are reached before the limit test, and that a GIF that has to
//! shrink walks the same candidate ladder as a PNG or a JPEG.
//!
//! The pictures are built in the tests: a PNG by pz's own writer
//! (`pi_image.encodePng`), and a GIF89a byte by byte, with a clear code in front
//! of every pixel so the LZW stream of a tiny picture is easy to write.
const std = @import("std");
const image_decode = @import("../image_decode.zig");
const pi_image = @import("pi_image.zig");

const Allocator = std.mem.Allocator;

/// Pi's words for a picture the resize cannot produce
/// (`image-process.js`), the refusal an undecodable file gets as well.
const cannot_resize_text = "[Image omitted: could not be resized below the inline image size limit.]";

/// The outcome is a refusal in Pi's words; a picture that came out is freed.
fn expectRefused(outcome: pi_image.Outcome) !void {
    switch (outcome) {
        .ok => |prepared| {
            var picture = prepared;
            const len = picture.data.len;
            const mime = picture.mime_type;
            picture.deinit(std.testing.allocator);
            std.debug.print("expected a refusal, got {s} of {d} bytes\n", .{ mime, len });
            return error.TestExpectedEqual;
        },
        .failed => |failure| try std.testing.expectEqualStrings(cannot_resize_text, failure.text()),
    }
}

/// A decoded channel is within `tolerance` of the colour the picture was
/// painted with (the ladder re-encodes at a lossy quality).
fn expectNear(want: u8, got: u8, tolerance: u8) !void {
    const d: i32 = @as(i32, got) - @as(i32, want);
    if (@abs(d) > tolerance) {
        std.debug.print("channel: got {d}, want {d} +- {d}\n", .{ got, want, tolerance });
        return error.TestExpectedEqual;
    }
}

// ── PNG ────────────────────────────────────────────────────────────────────

/// A PNG of `width` x `height` pixels, each one a different colour, so the
/// compressed stream is long enough to be worth corrupting.
fn pngFixture(alloc: Allocator, width: u32, height: u32) ![]u8 {
    const rgba = try alloc.alloc(u8, @as(usize, width) * height * 4);
    defer alloc.free(rgba);
    for (0..@as(usize, width) * height) |i| {
        rgba[i * 4] = @truncate(i * 7);
        rgba[i * 4 + 1] = @truncate(i * 13);
        rgba[i * 4 + 2] = @truncate(i * 29);
        rgba[i * 4 + 3] = 255;
    }
    return pi_image.encodePng(alloc, width, height, rgba);
}

/// The same PNG with the picture data replaced by bytes that are not a zlib
/// stream: the header still gives the size and the file still ends with IEND,
/// so only a decoder can tell that it is broken.
fn corruptedPng(alloc: Allocator, png: []const u8) ![]u8 {
    const out = try alloc.dupe(u8, png);
    errdefer alloc.free(out);
    var at: usize = 8;
    while (at + 12 <= out.len) {
        const len = std.mem.readInt(u32, out[at..][0..4], .big);
        if (std.mem.eql(u8, out[at + 4 ..][0..4], "IDAT")) {
            @memset(out[at + 8 ..][0..len], 0xff);
            return out;
        }
        at += 12 + @as(usize, len);
    }
    return error.TestUnexpectedResult;
}

test "B6-GIF a corrupt PNG that fits is refused, as Pi decodes it first" {
    const alloc = std.testing.allocator;
    const png = try pngFixture(alloc, 16, 16);
    defer alloc.free(png);
    const broken = try corruptedPng(alloc, png);
    defer alloc.free(broken);
    // The picture is inside every limit, so only the decode can refuse it.
    try expectRefused(try pi_image.prepare(alloc, "image/png", broken, .{}));
}

test "B6-GIF a valid PNG that fits goes out as its own bytes" {
    const alloc = std.testing.allocator;
    const png = try pngFixture(alloc, 16, 16);
    defer alloc.free(png);
    var prepared = switch (try pi_image.prepare(alloc, "image/png", png, .{})) {
        .ok => |prepared| prepared,
        .failed => return error.TestExpectedEqual,
    };
    defer prepared.deinit(alloc);
    try std.testing.expectEqualStrings("image/png", prepared.mime_type);
    try std.testing.expectEqualSlices(u8, png, prepared.data);
    try std.testing.expectEqual(@as(u32, 16), prepared.width);
    try std.testing.expectEqual(@as(u32, 16), prepared.height);
    try std.testing.expect(!prepared.resized);
}

// ── GIF ────────────────────────────────────────────────────────────────────

/// A GIF89a writer for the tests: a global colour table of `palette`, then one
/// full-screen image descriptor per frame. Every pixel gets a clear code in
/// front of it, which is legal LZW and keeps the encoder here to a few lines.
const GifWriter = struct {
    out: std.ArrayList(u8),
    acc: u32 = 0,
    used: u5 = 0,

    fn le16(self: *GifWriter, alloc: Allocator, value: u16) !void {
        var buf: [2]u8 = undefined;
        std.mem.writeInt(u16, &buf, value, .little);
        try self.out.appendSlice(alloc, &buf);
    }

    fn code(self: *GifWriter, alloc: Allocator, value: u16, bits: u5) !void {
        self.acc |= @as(u32, value) << self.used;
        self.used += bits;
        while (self.used >= 8) {
            try self.out.append(alloc, @truncate(self.acc));
            self.acc >>= 8;
            self.used -= 8;
        }
    }

    fn flushBits(self: *GifWriter, alloc: Allocator) !void {
        if (self.used > 0) {
            try self.out.append(alloc, @truncate(self.acc));
            self.acc = 0;
            self.used = 0;
        }
    }
};

/// A GIF whose `frames[i]` paints every pixel with palette index `i`.
fn solidGif(alloc: Allocator, width: u16, height: u16, colours: []const [3]u8) ![]u8 {
    var out = GifWriter{ .out = std.ArrayList(u8).empty };
    errdefer out.out.deinit(alloc);
    try out.out.appendSlice(alloc, "GIF89a");
    try out.le16(alloc, width);
    try out.le16(alloc, height);
    // The global colour table, the smallest power of two that holds the palette.
    var bits: u8 = 1;
    while ((@as(usize, 1) << @intCast(bits)) < colours.len) bits += 1;
    try out.out.append(alloc, 0x80 | (bits - 1));
    try out.out.append(alloc, 0); // background colour index
    try out.out.append(alloc, 0); // pixel aspect ratio
    for (0..(@as(usize, 1) << @intCast(bits))) |i| {
        const rgb: [3]u8 = if (i < colours.len) colours[i] else .{ 0, 0, 0 };
        try out.out.appendSlice(alloc, &rgb);
    }

    const min_code_size: u8 = @max(2, bits);
    const code_bits: u5 = @intCast(min_code_size + 1);
    const clear: u16 = @as(u16, 1) << @intCast(min_code_size);
    const end: u16 = clear + 1;
    for (0..colours.len) |frame| {
        try out.out.append(alloc, 0x2c); // image descriptor
        try out.le16(alloc, 0); // left
        try out.le16(alloc, 0); // top
        try out.le16(alloc, width);
        try out.le16(alloc, height);
        try out.out.append(alloc, 0); // no local colour table, not interlaced
        try out.out.append(alloc, min_code_size);

        var raster = GifWriter{ .out = std.ArrayList(u8).empty };
        defer raster.out.deinit(alloc);
        for (0..@as(usize, width) * height) |_| {
            try raster.code(alloc, clear, code_bits);
            try raster.code(alloc, @intCast(frame), code_bits);
        }
        try raster.code(alloc, end, code_bits);
        try raster.flushBits(alloc);

        var at: usize = 0;
        while (at < raster.out.items.len) {
            const len = @min(raster.out.items.len - at, 255);
            try out.out.append(alloc, @intCast(len));
            try out.out.appendSlice(alloc, raster.out.items[at..][0..len]);
            at += len;
        }
        try out.out.append(alloc, 0); // end of the picture data
    }
    try out.out.append(alloc, 0x3b); // trailer
    return out.out.toOwnedSlice(alloc);
}

/// A GIF whose first LZW code is illegal (7 with a clear code of 4): a decoder
/// that returns a picture for it would be hiding a corrupt file.
fn corruptGif(alloc: Allocator) ![]u8 {
    return alloc.dupe(u8, &.{
        'G', 'I', 'F', '8', '9', 'a',
        0x02, 0x00, // width
        0x02, 0x00, // height
        0x80, // a global colour table of two entries
        0x00, // background colour index
        0x00, // pixel aspect ratio
        0xff, 0x00, 0x00, // red
        0x00, 0x00, 0xff, // blue
        0x2c, // image descriptor
        0x00, 0x00, 0x00, 0x00, // left, top
        0x02, 0x00, 0x02, 0x00, // width, height
        0x00, // no local colour table, not interlaced
        0x02, // LZW minimum code size
        0x02, 0xff, 0xff, // the picture data: codes 7, 7, ...
        0x00, // end of the picture data
        0x3b, // trailer
    });
}

test "B6-GIF a valid GIF that fits goes out as its own bytes with image/gif" {
    const alloc = std.testing.allocator;
    const gif = try solidGif(alloc, 4, 4, &.{.{ 200, 40, 40 }});
    defer alloc.free(gif);
    var prepared = switch (try pi_image.prepare(alloc, "image/gif", gif, .{})) {
        .ok => |prepared| prepared,
        .failed => return error.TestExpectedEqual,
    };
    defer prepared.deinit(alloc);
    try std.testing.expectEqualStrings("image/gif", prepared.mime_type);
    try std.testing.expectEqualSlices(u8, gif, prepared.data);
    try std.testing.expectEqual(@as(u32, 4), prepared.width);
    try std.testing.expectEqual(@as(u32, 4), prepared.height);
    try std.testing.expectEqual(@as(u32, 4), prepared.original_width);
    try std.testing.expect(!prepared.resized);
}

test "B6-GIF a GIF over the byte limit is decoded, scaled and re-encoded" {
    const alloc = std.testing.allocator;
    const gif = try solidGif(alloc, 32, 32, &.{.{ 200, 40, 40 }});
    defer alloc.free(gif);
    // The limit is exactly the size of the file's own payload plus one, so
    // only a picture that is encoded again can get under it.
    const opts: pi_image.Options = .{ .max_bytes = pi_image.base64Len(gif.len) };
    var prepared = switch (try pi_image.prepare(alloc, "image/gif", gif, opts)) {
        .ok => |prepared| prepared,
        .failed => return error.TestExpectedEqual,
    };
    defer prepared.deinit(alloc);
    try std.testing.expect(prepared.resized);
    try std.testing.expectEqualStrings("image/png", prepared.mime_type);
    try std.testing.expect(pi_image.base64Len(prepared.data.len) < opts.max_bytes);
    try std.testing.expectEqual(@as(u32, 32), prepared.width);
    try std.testing.expectEqual(@as(u32, 32), prepared.height);
    try std.testing.expectEqual(@as(u32, 32), prepared.original_width);
    // The picture that comes out is the one the GIF holds.
    var image = image_decode.decodeBytes(alloc, prepared.data) orelse return error.TestExpectedEqual;
    defer image.deinit(alloc);
    try std.testing.expectEqual(@as(u32, 32), image.width);
    try expectNear(200, image.rgba[0], 2);
    try expectNear(40, image.rgba[1], 2);
}

test "B6-GIF a GIF over a dimension limit is scaled into the box" {
    const alloc = std.testing.allocator;
    const gif = try solidGif(alloc, 8, 8, &.{.{ 40, 40, 200 }});
    defer alloc.free(gif);
    const opts: pi_image.Options = .{ .max_width = 4, .max_height = 4 };
    var prepared = switch (try pi_image.prepare(alloc, "image/gif", gif, opts)) {
        .ok => |prepared| prepared,
        .failed => return error.TestExpectedEqual,
    };
    defer prepared.deinit(alloc);
    try std.testing.expect(prepared.resized);
    try std.testing.expectEqualStrings("image/png", prepared.mime_type);
    try std.testing.expectEqual(@as(u32, 4), prepared.width);
    try std.testing.expectEqual(@as(u32, 4), prepared.height);
    try std.testing.expectEqual(@as(u32, 8), prepared.original_width);
    try std.testing.expectEqual(@as(u32, 8), prepared.original_height);
    var image = image_decode.decodeBytes(alloc, prepared.data) orelse return error.TestExpectedEqual;
    defer image.deinit(alloc);
    try expectNear(40, image.rgba[0], 2);
    try expectNear(200, image.rgba[2], 2);
}

test "B6-GIF a corrupt GIF that fits is refused, as Pi decodes it first" {
    const alloc = std.testing.allocator;
    const gif = try corruptGif(alloc);
    defer alloc.free(gif);
    try expectRefused(try pi_image.prepare(alloc, "image/gif", gif, .{}));
}

test "B6-GIF a truncated GIF that fits is refused, as Pi decodes it first" {
    const alloc = std.testing.allocator;
    const gif = try solidGif(alloc, 16, 16, &.{.{ 10, 200, 10 }});
    defer alloc.free(gif);
    // stb zero-fills what it reads past the end of the buffer, so it would hand
    // back a picture; the file has to be walked to its trailer to be refused.
    const cases = [_]usize{ gif.len - 1, gif.len - 8, gif.len / 2 };
    for (cases) |cut| {
        try expectRefused(try pi_image.prepare(alloc, "image/gif", gif[0..cut], .{}));
    }
}

test "B6-GIF an animated GIF is drawn and measured from its first frame" {
    const alloc = std.testing.allocator;
    const red = [3]u8{ 220, 30, 30 };
    const blue = [3]u8{ 30, 30, 220 };
    const gif = try solidGif(alloc, 32, 32, &.{ red, blue });
    defer alloc.free(gif);

    // Inside every limit the file goes out as it is, every frame with it.
    var whole = switch (try pi_image.prepare(alloc, "image/gif", gif, .{})) {
        .ok => |prepared| prepared,
        .failed => return error.TestExpectedEqual,
    };
    defer whole.deinit(alloc);
    try std.testing.expectEqualSlices(u8, gif, whole.data);
    try std.testing.expect(!whole.resized);

    // Over a limit it is the first frame that is scaled and sent.
    const opts: pi_image.Options = .{ .max_bytes = pi_image.base64Len(gif.len) };
    var prepared = switch (try pi_image.prepare(alloc, "image/gif", gif, opts)) {
        .ok => |prepared| prepared,
        .failed => return error.TestExpectedEqual,
    };
    defer prepared.deinit(alloc);
    try std.testing.expect(prepared.resized);
    var image = image_decode.decodeBytes(alloc, prepared.data) orelse return error.TestExpectedEqual;
    defer image.deinit(alloc);
    try expectNear(red[0], image.rgba[0], 2);
    try expectNear(red[1], image.rgba[1], 2);
    try expectNear(red[2], image.rgba[2], 2);
}
