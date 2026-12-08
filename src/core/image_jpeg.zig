//! JPEG codec: the half of Pi's Photon (`image-resize-core.js`) that reads and
//! writes JPEG.
//!
//! pz decodes and encodes JPEG with the vendored `stb_image.h` and
//! `stb_image_write.h` (`vendor/stb/PROVENANCE.md`), compiled by `stbLib` in
//! `build.zig` into one static library. `vendor/stb/pz_stb.c` is the glue; the
//! four functions it exports are declared here by hand and are the whole C
//! surface of the codec.
//!
//! The reader takes baseline and progressive JPEG, one component (grey) or
//! three (YCbCr), and the four-component Adobe files stb converts; it does not
//! take arithmetic coding or 12-bit samples. A picture it cannot read is
//! `null`, never half a picture, so the caller can refuse it in Pi's words.
//!
//! stb is lenient where Photon is not: given a file that stops before its scan
//! or before its end marker it still returns a picture (grey, or the part it
//! read), and stb_image.h:3440 turns a marker it cannot process into success.
//! Photon 0.3.4 (`jpeg-decoder` 0.3.1) throws on all of those, and Pi turns the
//! throw into a refusal (`image-resize-core.js:120-122`). `decodeBytes` closes
//! that gap with `hasScanAndEnd`: the file must have a scan and the end marker
//! after it. The cases are checked against Photon itself in the tests.
//!
//! The writer writes a baseline JPEG: 4:2:0 chroma at quality 90 and below,
//! 4:4:4 above it (`stb_image_write.h`, `stbi_write_jpg_core`). The alpha
//! channel is dropped, as Photon's JPEG encoder drops it.
//!
//! `exifOrientation` and `orient` are Pi's `exif-orientation.js` for a JPEG:
//! Pi turns the decoded picture the way the file's EXIF says before it measures
//! it (`image-resize-core.js:47`).
const std = @import("std");
const image_decode = @import("image_decode.zig");

const Allocator = std.mem.Allocator;

/// A decoded picture: red, green, blue and alpha, one byte each, top row first.
pub const Image = image_decode.Image;

/// The biggest picture the reader will hold in memory, as `image_decode.zig`'s
/// PNG reader does. The size comes from the header, before any pixel is read.
pub const max_pixels: usize = 64 * 1024 * 1024;

/// The widest and tallest picture a JPEG file can describe.
const max_edge: u32 = 65535;

extern fn pz_stb_jpeg_info(data: [*]const u8, len: usize, w: *c_int, h: *c_int) c_int;
extern fn pz_stb_jpeg_decode_rgba(data: [*]const u8, len: usize, w: *c_int, h: *c_int) ?[*]u8;
extern fn pz_stb_jpeg_encode(rgba: [*]const u8, w: c_int, h: c_int, quality: c_int, out_len: *usize) ?[*]u8;
extern fn pz_stb_free(p: ?*anyopaque) void;

/// Decode a picture from JPEG bytes.
///
/// Null when the bytes are not a JPEG the reader can read, or when the picture
/// is over `max_pixels`.
pub fn decodeBytes(alloc: Allocator, bytes: []const u8) Allocator.Error!?Image {
    if (bytes.len == 0) return null;
    var w: c_int = 0;
    var h: c_int = 0;
    // The header alone gives the size: a picture that is too big is refused
    // before the decoder allocates anything for it.
    if (pz_stb_jpeg_info(bytes.ptr, bytes.len, &w, &h) == 0) return null;
    if (w <= 0 or h <= 0) return null;
    if (@as(usize, @intCast(w)) * @as(usize, @intCast(h)) > max_pixels) return null;
    if (!hasScanAndEnd(bytes)) return null;

    const raw = pz_stb_jpeg_decode_rgba(bytes.ptr, bytes.len, &w, &h) orelse return null;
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

/// The picture as a JPEG file at `quality` (1 to 100; Pi's ladder is 80, 85,
/// 70, 55 and 40). `rgba` is `width * height * 4` bytes, top row first.
///
/// Null when the picture cannot be written: no pixels, a side over 65535, or a
/// buffer of the wrong size. The result is owned by the caller.
pub fn encodeJpeg(alloc: Allocator, width: u32, height: u32, rgba: []const u8, quality: u8) Allocator.Error!?[]u8 {
    if (width == 0 or height == 0 or width > max_edge or height > max_edge) return null;
    if (rgba.len != @as(usize, width) * @as(usize, height) * 4) return null;
    var len: usize = 0;
    const raw = pz_stb_jpeg_encode(rgba.ptr, @intCast(width), @intCast(height), quality, &len) orelse return null;
    defer pz_stb_free(raw);
    const out = try alloc.alloc(u8, len);
    @memcpy(out, raw[0..len]);
    return out;
}

/// Whether the file is a JPEG that was written to its end: at least one scan
/// (SOS), and the end marker (EOI) after the last one.
///
/// The walk follows the markers the way a decoder does: a segment is skipped by
/// its length (so a thumbnail inside an EXIF segment is not mistaken for the
/// picture), and the entropy-coded data after a scan header is skipped until the
/// next marker (`FF 00` is a stuffed byte, `FF D0`..`FF D7` a restart, `FF FF`
/// fill). Bytes that are not part of a marker are skipped between segments, as
/// `jpeg-decoder` skips them, so trailing bytes after the EOI do no harm.
pub fn hasScanAndEnd(bytes: []const u8) bool {
    if (bytes.len < 4 or bytes[0] != 0xff or bytes[1] != 0xd8) return false;
    var at: usize = 2;
    var scans: usize = 0;
    while (true) {
        // The next marker: 0xff, then a byte that is neither 0x00 nor 0xff.
        while (at + 1 < bytes.len and !(bytes[at] == 0xff and bytes[at + 1] != 0x00 and bytes[at + 1] != 0xff)) : (at += 1) {}
        if (at + 1 >= bytes.len) return false;
        const marker = bytes[at + 1];
        at += 2;
        switch (marker) {
            0xd9 => return scans > 0, // EOI
            0xd8, 0x01, 0xd0...0xd7 => {}, // SOI, TEM and the restarts have no length
            else => {
                if (at + 2 > bytes.len) return false;
                const len = std.mem.readInt(u16, bytes[at..][0..2], .big);
                if (len < 2) return false;
                if (marker == 0xda) scans += 1; // SOS
                at += len;
            },
        }
    }
}

// ── The EXIF orientation ───────────────────────────────────────────────────

/// The orientation a JPEG says its picture has, 1 to 8; 1 when the file says
/// nothing, says something Pi does not read, or is cut short.
///
/// A port of Pi's `getExifOrientation` for a JPEG (`exif-orientation.js:84-105`,
/// `findJpegTiffOffset` :32-57, `readOrientationFromTiff` :1-31), with the same
/// bounds: the first APP1 segment that starts with `Exif\0\0` is the one read,
/// every other segment is skipped by its length, and any byte that is not where
/// a marker should be ends the search.
pub fn exifOrientation(bytes: []const u8) u8 {
    if (bytes.len < 2 or bytes[0] != 0xff or bytes[1] != 0xd8) return 1;
    const tiff = findJpegTiffOffset(bytes) orelse return 1;
    return readOrientationFromTiff(bytes, tiff);
}

fn findJpegTiffOffset(bytes: []const u8) ?usize {
    var offset: usize = 2;
    while (offset + 1 < bytes.len) {
        if (bytes[offset] != 0xff) return null;
        const marker = bytes[offset + 1];
        if (marker == 0xff) {
            offset += 1;
            continue;
        }
        if (marker == 0xe1) {
            if (offset + 4 >= bytes.len) return null;
            const segment_start = offset + 4;
            if (segment_start + 6 > bytes.len) return null;
            if (std.mem.eql(u8, bytes[segment_start..][0..6], "Exif\x00\x00")) return segment_start + 6;
        }
        if (offset + 4 > bytes.len) return null;
        offset += 2 + @as(usize, std.mem.readInt(u16, bytes[offset + 2 ..][0..2], .big));
    }
    return null;
}

fn readOrientationFromTiff(bytes: []const u8, tiff: usize) u8 {
    if (tiff + 8 > bytes.len) return 1;
    const endian: std.builtin.Endian = if (bytes[tiff] == 0x49 and bytes[tiff + 1] == 0x49) .little else .big;
    const ifd = tiff + @as(usize, std.mem.readInt(u32, bytes[tiff + 4 ..][0..4], endian));
    if (ifd + 2 > bytes.len) return 1;
    const entries = std.mem.readInt(u16, bytes[ifd..][0..2], endian);
    var i: usize = 0;
    while (i < entries) : (i += 1) {
        const entry = ifd + 2 + i * 12;
        if (entry + 12 > bytes.len) return 1;
        if (std.mem.readInt(u16, bytes[entry..][0..2], endian) == 0x0112) {
            const value = std.mem.readInt(u16, bytes[entry + 8 ..][0..2], endian);
            return if (value >= 1 and value <= 8) @intCast(value) else 1;
        }
    }
    return 1;
}

/// Turn the picture the way its EXIF orientation says (`applyExifOrientation`,
/// `exif-orientation.js:124-156`): 2 and 4 mirror, 3 turns half a turn, and 5 to
/// 8 swap the width and the height. The picture is replaced; an orientation of 1
/// (or one out of range) leaves it as it is.
pub fn orient(alloc: Allocator, image: *Image, orientation: u8) Allocator.Error!void {
    if (orientation < 2 or orientation > 8) return;
    const w: usize = image.width;
    const h: usize = image.height;
    const out = try alloc.alloc(u8, w * h * 4);
    for (0..h) |y| {
        for (0..w) |x| {
            // Where the pixel (x, y) of the file lands, as an index into the new picture.
            const to: usize = switch (orientation) {
                2 => y * w + (w - 1 - x), // mirror left to right
                3 => (h - 1 - y) * w + (w - 1 - x), // half a turn
                4 => (h - 1 - y) * w + x, // mirror top to bottom
                5 => x * h + y, // transpose
                6 => x * h + (h - 1 - y), // a quarter turn clockwise
                7 => (w - 1 - x) * h + (h - 1 - y), // transverse
                8 => (w - 1 - x) * h + y, // a quarter turn counterclockwise
                else => unreachable,
            };
            @memcpy(out[to * 4 ..][0..4], image.rgba[(y * w + x) * 4 ..][0..4]);
        }
    }
    alloc.free(image.rgba);
    image.rgba = out;
    if (orientation >= 5) {
        image.width = @intCast(h);
        image.height = @intCast(w);
    }
}
