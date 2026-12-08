//! GIF codec: the half of Pi's Photon (`image-resize-core.js`) that reads GIF.
//!
//! Pi decodes every picture with Photon before it measures it
//! (`image-resize-core.js:44-47`), and Photon reads GIF, so a GIF that has to
//! shrink is scaled and encoded again like a PNG or a JPEG, and a GIF that
//! cannot be decoded is refused. pz reads GIF with the vendored `stb_image.h`
//! (`vendor/stb/PROVENANCE.md`), compiled into the same static library as the
//! JPEG reader (`build.zig` `stbLib`) and enabled by `STBI_ONLY_GIF` in
//! `vendor/stb/pz_stb.c`.
//!
//! stb_image's plain GIF loader stops after the first frame, which is what Pi
//! sends as well: an animation is measured and scaled on its first frame.
//!
//! stb is lenient where Photon is not: `stbi__get8` reads zero past the end of
//! the buffer (stb_image.h:1053-1063), so a GIF that stops in the middle of its
//! picture data, or before its trailer, still comes back as a picture, whole or
//! half. Photon 0.3.4 (`image` 0.24, the `gif` crate) throws on those, and Pi
//! turns the throw into a refusal (`image-resize-core.js:120-122`).
//! `decodeBytes` closes that gap with `hasCompleteStream`: the file has to walk
//! from its header to its trailer through whole blocks.
const std = @import("std");
const image_decode = @import("image_decode.zig");

const Allocator = std.mem.Allocator;

/// A decoded picture: red, green, blue and alpha, one byte each, top row first.
pub const Image = image_decode.Image;

/// The biggest picture the reader will hold in memory, as `image_jpeg.zig`
/// does. The size comes from the header, before any pixel is read.
pub const max_pixels: usize = 64 * 1024 * 1024;

extern fn pz_stb_gif_info(data: [*]const u8, len: usize, w: *c_int, h: *c_int) c_int;
extern fn pz_stb_gif_decode_rgba(data: [*]const u8, len: usize, w: *c_int, h: *c_int) ?[*]u8;
extern fn pz_stb_free(p: ?*anyopaque) void;

/// Decode the first frame of the GIF in `bytes`.
///
/// Null when the bytes are not a GIF the reader can read, when the file is cut
/// short, or when the picture is over `max_pixels`.
pub fn decodeBytes(alloc: Allocator, bytes: []const u8) Allocator.Error!?Image {
    if (bytes.len == 0) return null;
    var w: c_int = 0;
    var h: c_int = 0;
    // The header alone gives the size: a picture that is too big is refused
    // before the decoder allocates anything for it.
    if (pz_stb_gif_info(bytes.ptr, bytes.len, &w, &h) == 0) return null;
    if (w <= 0 or h <= 0) return null;
    if (@as(usize, @intCast(w)) * @as(usize, @intCast(h)) > max_pixels) return null;
    if (!hasCompleteStream(bytes)) return null;

    const raw = pz_stb_gif_decode_rgba(bytes.ptr, bytes.len, &w, &h) orelse return null;
    defer pz_stb_free(raw);
    if (w <= 0 or h <= 0) return null;
    const width: u32 = @intCast(w);
    const height: u32 = @intCast(h);
    const len = @as(usize, width) * @as(usize, height) * 4;
    // The decoder's buffer is malloc'd; the picture the caller gets is its own.
    const rgba = try alloc.alloc(u8, len);
    @memcpy(rgba, raw[0..len]);
    return .{ .width = width, .height = height, .rgba = rgba };
}

/// Whether the file is a GIF that was written to its end: a header, a global
/// colour table if the file says it has one, whole extension blocks, at least
/// the block structure of an image, and the trailer (`0x3B`) where the blocks
/// stop.
///
/// The walk is the one a decoder does: an extension is skipped by the lengths of
/// its sub-blocks, an image descriptor by the size of its local colour table and
/// then by its picture data, which is a code-size byte and sub-blocks again. A
/// block that runs past the end of the buffer, or a byte that is not a block
/// introducer, ends the walk without a trailer and the file is refused.
pub fn hasCompleteStream(bytes: []const u8) bool {
    if (bytes.len < 13) return false;
    if (!std.mem.eql(u8, bytes[0..6], "GIF87a") and !std.mem.eql(u8, bytes[0..6], "GIF89a")) return false;
    const screen_flags = bytes[10];
    var at: usize = 13;
    if (screen_flags & 0x80 != 0) at += colourTableSize(screen_flags);
    while (true) {
        if (at >= bytes.len) return false;
        switch (bytes[at]) {
            0x21 => {
                // An extension: the introducer, the label, then sub-blocks.
                at += 2;
                at = skipSubBlocks(bytes, at) orelse return false;
            },
            0x2c => {
                // An image descriptor: ten bytes, a local colour table if it
                // has one, the code size, the picture data.
                if (at + 10 > bytes.len) return false;
                const image_flags = bytes[at + 9];
                at += 10;
                if (image_flags & 0x80 != 0) at += colourTableSize(image_flags);
                if (at >= bytes.len) return false;
                at += 1; // the LZW minimum code size
                at = skipSubBlocks(bytes, at) orelse return false;
            },
            0x3b => return true, // the trailer
            else => return false,
        }
    }
}

/// The bytes of the colour table `flags` describes: three a colour, and the
/// three low bits are the size as an exponent, so 2 << (flags & 7) colours.
fn colourTableSize(flags: u8) usize {
    return 3 * (@as(usize, 2) << @intCast(flags & 0x07));
}

/// The position after the sub-block list that starts at `start`, or null when
/// a sub-block runs past the end of the buffer. `start` is the first length
/// byte; the list ends with a zero length.
fn skipSubBlocks(bytes: []const u8, start: usize) ?usize {
    var at = start;
    while (true) {
        if (at >= bytes.len) return null;
        const len = bytes[at];
        at += 1;
        if (len == 0) return at;
        if (at + len > bytes.len) return null;
        at += len;
    }
}

// ── The tests ──────────────────────────────────────────────────────────────

test "B6-GIF a GIF that stops before its trailer does not have a complete stream" {
    // "GIF89a", 1 by 1, no colour table, one image descriptor, an empty picture
    // data block, and then the trailer - or not, when it is cut.
    const complete = [_]u8{
        'G', 'I', 'F', '8', '9', 'a',
        0x01, 0x00, 0x01, 0x00,
        0x00, 0x00, 0x00,
        0x2c, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00,
        0x02, 0x00,
        0x3b,
    };
    try std.testing.expect(hasCompleteStream(&complete));
    try std.testing.expect(!hasCompleteStream(complete[0 .. complete.len - 1]));
    try std.testing.expect(!hasCompleteStream(complete[0..8]));
    // A PNG is not a GIF.
    try std.testing.expect(!hasCompleteStream(&[_]u8{ 0x89, 'P', 'N', 'G', 0x0d, 0x0a, 0x1a, 0x0a, 0, 0, 0, 0, 0, 0 }));
}
