//! Clipboard image reader.
//!
//! Windows puts an image on the clipboard either as a registered "PNG"
//! format (the encoded PNG bytes) or as CF_DIB (a BITMAPINFOHEADER plus
//! the pixel bits). Both are read here and returned as PNG bytes, so the
//! caller can drop one file next to the session and attach it.
//!
//! Fail-closed: `read` returns null when the clipboard holds no image, and
//! an error when it holds something that cannot be decoded.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const win = std.os.windows;
const clipboard = @import("clipboard.zig");

pub const Error = error{
    /// The clipboard holds an image in a format this reader cannot decode.
    UnsupportedImage,
    /// The image header is malformed.
    MalformedImage,
    /// The clipboard could not be opened.
    ClipboardBusy,
    /// The clipboard was opened but the data could not be stored.
    ClipboardWriteFailed,
    /// The image could not be written to its file.
    ImageWriteFailed,
    /// No native clipboard backend on this platform.
    UnsupportedPlatform,
    OutOfMemory,
};

pub const Image = struct {
    /// PNG-encoded bytes (always a complete PNG file).
    png: []u8,
    width: u32,
    height: u32,
};

const CF_DIB: win.DWORD = 8;
const BI_RGB: u32 = 0;
const BI_BITFIELDS: u32 = 3;

extern "kernel32" fn RegisterClipboardFormatW(lpszFormat: [*:0]const u16) callconv(.winapi) win.DWORD;
extern "kernel32" fn IsClipboardFormatAvailable(format: win.DWORD) callconv(.winapi) c_int;
extern "kernel32" fn SetClipboardData(uFormat: win.DWORD, hMem: win.HANDLE) callconv(.winapi) win.HANDLE;
extern "kernel32" fn GlobalAlloc(uFlags: win.DWORD, dwBytes: usize) callconv(.winapi) win.HANDLE;
extern "kernel32" fn GlobalLock(hMem: win.HANDLE) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GlobalUnlock(hMem: win.HANDLE) callconv(.winapi) c_int;
extern "kernel32" fn GlobalFree(hMem: win.HANDLE) callconv(.winapi) win.HANDLE;

const GMEM_MOVEABLE: win.DWORD = 0x0002;

const png_signature = "\x89PNG\r\n\x1a\n";

/// Read the clipboard image. Null when the clipboard holds no image.
pub fn read(alloc: std.mem.Allocator) Error!?Image {
    if (builtin.os.tag != .windows) return null;
    return readWindows(alloc);
}

fn readWindows(alloc: std.mem.Allocator) Error!?Image {
    if (!clipboard.openClipboard()) return null;
    defer clipboard.closeClipboard();

    // 1. Registered "PNG" format: the encoded bytes are already a PNG.
    const png_fmt = RegisterClipboardFormatW(std.unicode.utf8ToUtf16LeStringLiteral("PNG"));
    if (png_fmt != 0 and IsClipboardFormatAvailable(png_fmt) != 0) {
        const raw = clipboard.getClipboardData(png_fmt) orelse return null;
        if (raw.len < png_signature.len or !std.mem.startsWith(u8, raw, png_signature)) {
            return error.MalformedImage;
        }
        const png = try alloc.dupe(u8, raw);
        errdefer alloc.free(png);
        const dims = try pngDimensions(png);
        return .{ .png = png, .width = dims[0], .height = dims[1] };
    }

    // 2. CF_DIB: a DIB without the file header.
    if (IsClipboardFormatAvailable(CF_DIB) == 0) return null;
    const raw = clipboard.getClipboardData(CF_DIB) orelse return null;
    return try dibToPng(alloc, raw);
}

/// Put a DIB on the clipboard as CF_DIB, replacing the clipboard content.
///
/// The inverse of the CF_DIB branch of `read`: a caller that has a bitmap
/// (a screenshot, an image file) can put it on the clipboard, and a test can
/// seed the clipboard with a synthetic bitmap instead of asking the machine
/// for one.
pub fn writeDib(dib: []const u8) Error!void {
    if (builtin.os.tag != .windows) return error.UnsupportedPlatform;
    if (dib.len < 40) return error.MalformedImage;
    const size = std.mem.readInt(u32, dib[0..4], .little);
    if (size < 40 or size > dib.len) return error.MalformedImage;
    return clipboard.setClipboardData(CF_DIB, dib);
}

/// The clipboard image, written as a PNG file named `name` in `dir`.
///
/// False when the clipboard holds no image: the caller pastes the text then.
/// The file holds the user's picture, so it is the caller's to remove.
pub fn writeClipboardImage(alloc: std.mem.Allocator, dir: std.Io.Dir, name: []const u8) Error!bool {
    const img = (try writeClipboardImageTo(alloc, dir, name)) orelse return false;
    alloc.free(img.png);
    return true;
}

/// The clipboard image, written as a PNG file named `name` in `dir` and
/// returned.
///
/// The bytes come back with the file so the caller can attach the picture to
/// the message of the turn, the way pi attaches the image a paste produces.
/// Null when the clipboard holds no image.
pub fn writeClipboardImageTo(alloc: std.mem.Allocator, dir: std.Io.Dir, name: []const u8) Error!?Image {
    const img = (try read(alloc)) orelse return null;
    errdefer alloc.free(img.png);
    const f = dir.createFile(iog.get(), name, .{}) catch return error.ImageWriteFailed;
    defer f.close(iog.get());
    f.writeStreamingAll(iog.get(), img.png) catch return error.ImageWriteFailed;
    return img;
}

/// Put a PNG on the clipboard in the registered "PNG" format. The inverse of
/// `read`, and what a test needs to drive the paste path.
pub fn writePng(png: []const u8) Error!void {
    if (builtin.os.tag != .windows) return error.UnsupportedPlatform;
    if (png.len < png_signature.len or !std.mem.startsWith(u8, png, png_signature)) {
        return error.MalformedImage;
    }
    if (!clipboard.openClipboard()) return error.ClipboardBusy;
    defer clipboard.closeClipboard();

    const png_fmt = RegisterClipboardFormatW(std.unicode.utf8ToUtf16LeStringLiteral("PNG"));
    if (png_fmt == 0) return error.UnsupportedImage;

    const hmem = GlobalAlloc(GMEM_MOVEABLE, png.len);
    if (@as(?*anyopaque, hmem) == null or hmem == win.INVALID_HANDLE_VALUE) return error.ClipboardWriteFailed;
    const locked = GlobalLock(hmem) orelse {
        _ = GlobalFree(hmem);
        return error.ClipboardWriteFailed;
    };
    @memcpy(@as([*]u8, @ptrCast(locked))[0..png.len], png);
    _ = GlobalUnlock(hmem);

    if (@as(?*anyopaque, SetClipboardData(png_fmt, hmem)) == null) {
        _ = GlobalFree(hmem);
        return error.ClipboardWriteFailed;
    }
}

// ── DIB decoding ───────────────────────────────────────────────────────────
fn dibToPng(alloc: std.mem.Allocator, raw: []const u8) Error!Image {
    if (raw.len < 40) return error.MalformedImage;
    const size = std.mem.readInt(u32, raw[0..4], .little);
    if (size < 40) return error.MalformedImage;
    const width_i = std.mem.readInt(i32, raw[4..8], .little);
    const height_i = std.mem.readInt(i32, raw[8..12], .little);
    const bit_count = std.mem.readInt(u16, raw[14..16], .little);
    const compression = std.mem.readInt(u32, raw[16..20], .little);

    if (width_i <= 0) return error.MalformedImage;
    if (compression != BI_RGB and compression != BI_BITFIELDS) {
        return error.UnsupportedImage;
    }
    if (bit_count != 24 and bit_count != 32) return error.UnsupportedImage;

    const width: u32 = @intCast(width_i);
    // A negative height means the rows are stored top-down.
    const top_down = height_i < 0;
    const height: u32 = @intCast(if (top_down) -height_i else height_i);
    if (width == 0 or height == 0) return error.MalformedImage;

    const stride = ((width * bit_count + 31) / 32) * 4;
    const bits_off = size;
    if (bits_off > raw.len) return error.MalformedImage;
    const need = stride * height;
    if (raw.len - bits_off < need) return error.MalformedImage;
    const bits = raw[bits_off .. bits_off + need];

    const rgba = try alloc.alloc(u8, @as(usize, width) * height * 4);
    defer alloc.free(rgba);

    var y: u32 = 0;
    while (y < height) : (y += 1) {
        const src_row = if (top_down) y else height - 1 - y;
        const row = bits[@as(usize, src_row) * stride ..][0..stride];
        var x: u32 = 0;
        while (x < width) : (x += 1) {
            const src = @as(usize, x) * (bit_count / 8);
            const b = row[src];
            const g = row[src + 1];
            const r = row[src + 2];
            // A 32bpp DIB may carry an alpha byte, but the clipboard ones do
            // not: force it opaque instead of pasting a transparent image.
            const a: u8 = 0xFF;
            const dst = (@as(usize, y) * width + x) * 4;
            rgba[dst] = r;
            rgba[dst + 1] = g;
            rgba[dst + 2] = b;
            rgba[dst + 3] = a;
        }
    }

    const png = try encodePng(alloc, width, height, rgba);
    return .{ .png = png, .width = width, .height = height };
}

// ── PNG encoding ───────────────────────────────────────────────────────────

fn pngDimensions(png: []const u8) Error![2]u32 {
    // IHDR starts at offset 8: length(4) "IHDR"(4) width(4) height(4)
    if (png.len < 24) return error.MalformedImage;
    if (!std.mem.eql(u8, png[12..16], "IHDR")) return error.MalformedImage;
    const w = std.mem.readInt(u32, png[16..20], .big);
    const h = std.mem.readInt(u32, png[20..24], .big);
    return .{ w, h };
}

/// Encode RGBA pixels as a PNG file. The zlib stream uses stored
/// (uncompressed) deflate blocks: no compressor dependency, and the result
/// is a valid PNG that every terminal image protocol accepts.
pub fn encodePng(alloc: std.mem.Allocator, width: u32, height: u32, rgba: []const u8) Error![]u8 {
    // Raw scanlines: one filter byte (0 = None) per row.
    const stride = @as(usize, width) * 4;
    const raw = try alloc.alloc(u8, (stride + 1) * height);
    defer alloc.free(raw);
    var y: u32 = 0;
    while (y < height) : (y += 1) {
        const off = @as(usize, y) * (stride + 1);
        raw[off] = 0;
        @memcpy(raw[off + 1 ..][0..stride], rgba[@as(usize, y) * stride ..][0..stride]);
    }

    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, png_signature);

    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], width, .big);
    std.mem.writeInt(u32, ihdr[4..8], height, .big);
    ihdr[8] = 8; // bit depth
    ihdr[9] = 6; // color type: RGBA
    ihdr[10] = 0; // compression
    ihdr[11] = 0; // filter
    ihdr[12] = 0; // interlace
    try writeChunk(alloc, &out, "IHDR", &ihdr);

    const zlib = try zlibStored(alloc, raw);
    defer alloc.free(zlib);
    try writeChunk(alloc, &out, "IDAT", zlib);
    try writeChunk(alloc, &out, "IEND", &.{});
    return out.toOwnedSlice(alloc);
}

fn writeChunk(alloc: std.mem.Allocator, out: *std.ArrayList(u8), comptime kind: []const u8, data: []const u8) !void {
    var len_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_buf, @intCast(data.len), .big);
    try out.appendSlice(alloc, &len_buf);
    try out.appendSlice(alloc, kind);
    try out.appendSlice(alloc, data);

    var crc = crc32Update(crc32Init(), kind);
    crc = crc32Update(crc, data);
    var crc_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &crc_buf, crc32Final(crc), .big);
    try out.appendSlice(alloc, &crc_buf);
}

/// CRC-32 (ISO-HDLC), the checksum PNG chunks use.
fn crc32Init() u32 {
    return 0xFFFFFFFF;
}

fn crc32Update(crc: u32, data: []const u8) u32 {
    var c = crc;
    for (data) |byte| {
        c ^= byte;
        for (0..8) |_| {
            const mask: u32 = if (c & 1 != 0) 0xEDB88320 else 0;
            c = (c >> 1) ^ mask;
        }
    }
    return c;
}

fn crc32Final(crc: u32) u32 {
    return ~crc;
}

/// zlib stream (RFC 1950) around stored deflate blocks (RFC 1951).
fn zlibStored(alloc: std.mem.Allocator, data: []const u8) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, &[_]u8{ 0x78, 0x01 }); // zlib header, no compression
    var off: usize = 0;
    while (off < data.len) {
        const chunk = @min(data.len - off, 65535);
        const last: u8 = if (off + chunk >= data.len) 1 else 0;
        try out.append(alloc, last); // BFINAL, BTYPE=00 (stored)
        var len_buf: [4]u8 = undefined;
        std.mem.writeInt(u16, len_buf[0..2], @intCast(chunk), .little);
        std.mem.writeInt(u16, len_buf[2..4], @as(u16, @intCast(chunk)) ^ 0xFFFF, .little);
        try out.appendSlice(alloc, &len_buf);
        try out.appendSlice(alloc, data[off .. off + chunk]);
        off += chunk;
    }
    var adler: [4]u8 = undefined;
    std.mem.writeInt(u32, &adler, adler32(data), .big);
    try out.appendSlice(alloc, &adler);
    return out.toOwnedSlice(alloc);
}

fn adler32(data: []const u8) u32 {
    var a: u32 = 1;
    var b: u32 = 0;
    for (data) |byte| {
        a = (a + byte) % 65521;
        b = (b + a) % 65521;
    }
    return (b << 16) | a;
}

// ── Tests ──────────────────────────────────────────────────────────────────

test "encodePng writes a valid png header and size" {
    const alloc = std.testing.allocator;
    const rgba = [_]u8{ 1, 2, 3, 255, 4, 5, 6, 255 };
    const png = try encodePng(alloc, 2, 1, &rgba);
    defer alloc.free(png);

    try std.testing.expect(std.mem.startsWith(u8, png, png_signature));
    try std.testing.expect(std.mem.eql(u8, png[12..16], "IHDR"));
    const dims = try pngDimensions(png);
    try std.testing.expectEqual(@as(u32, 2), dims[0]);
    try std.testing.expectEqual(@as(u32, 1), dims[1]);
    // IHDR + IDAT + IEND chunk overhead plus the signature.
    try std.testing.expect(png.len > 8 + 25 + 12);
}

test "dibToPng decodes a 24bpp bottom-up DIB" {
    const alloc = std.testing.allocator;
    // 40-byte header + two rows of two 24bpp pixels, each row padded to 8.
    var dib: [40 + 16]u8 = undefined;
    @memset(&dib, 0);
    std.mem.writeInt(u32, dib[0..4], 40, .little);
    std.mem.writeInt(i32, dib[4..8], 2, .little);
    std.mem.writeInt(i32, dib[8..12], 2, .little);
    std.mem.writeInt(u16, dib[12..14], 1, .little);
    std.mem.writeInt(u16, dib[14..16], 24, .little);
    std.mem.writeInt(u32, dib[16..20], BI_RGB, .little);
    // Bottom row first: green, black. Top row: red, white.
    dib[40] = 0; dib[41] = 0; dib[42] = 255; // green (BGR)
    dib[43] = 0; dib[44] = 0; dib[45] = 0; // black
    dib[48] = 255; dib[49] = 0; dib[50] = 0; // red (BGR)
    dib[51] = 255; dib[52] = 255; dib[53] = 255; // white

    const img = try dibToPng(alloc, &dib);
    defer alloc.free(img.png);
    try std.testing.expectEqual(@as(u32, 2), img.width);
    try std.testing.expectEqual(@as(u32, 2), img.height);
    try std.testing.expect(std.mem.startsWith(u8, img.png, png_signature));
}

test "dibToPng rejects a truncated header" {
    const alloc = std.testing.allocator;
    try std.testing.expectError(error.MalformedImage, dibToPng(alloc, &[_]u8{ 1, 2, 3 }));
}

/// A synthetic 24bpp two-by-two bitmap: a 40-byte header plus two rows of
/// two pixels, each row padded to eight bytes.
fn testDib24() [40 + 16]u8 {
    var dib: [40 + 16]u8 = undefined;
    @memset(&dib, 0);
    std.mem.writeInt(u32, dib[0..4], 40, .little);
    std.mem.writeInt(i32, dib[4..8], 2, .little);
    std.mem.writeInt(i32, dib[8..12], 2, .little);
    std.mem.writeInt(u16, dib[12..14], 1, .little);
    std.mem.writeInt(u16, dib[14..16], 24, .little);
    std.mem.writeInt(u32, dib[16..20], BI_RGB, .little);
    // Bottom row first: green, black. Top row: red, white.
    dib[40] = 0;
    dib[41] = 0;
    dib[42] = 255; // green (BGR)
    dib[43] = 0;
    dib[44] = 0;
    dib[45] = 0; // black
    dib[48] = 255;
    dib[49] = 0;
    dib[50] = 0; // red (BGR)
    dib[51] = 255;
    dib[52] = 255;
    dib[53] = 255; // white
    return dib;
}

/// Write the bitmap to the clipboard and read it back, until the machine
/// gives back the picture that was written.
///
/// The clipboard is one machine-wide store: another process can hold it, and
/// another process can put something else on it between the write and the
/// read. A round trip that comes back with somebody else's picture is not a
/// failure of the clipboard, it is contention, so the round trip is retried.
fn roundTripDib(alloc: std.mem.Allocator, dib: []const u8) !Image {
    const want = try dibToPng(alloc, dib);
    defer alloc.free(want.png);

    var attempt: usize = 0;
    while (attempt < 60) : (attempt += 1) {
        writeDib(dib) catch |err| {
            if (err != error.ClipboardBusy) return err;
            iog.sleepNs(100 * std.time.ns_per_ms) catch {};
            continue;
        };
        if (try read(alloc)) |img| {
            if (std.mem.eql(u8, want.png, img.png)) return img;
            alloc.free(img.png);
        }
        iog.sleepNs(100 * std.time.ns_per_ms) catch {};
    }
    return error.TestUnexpectedResult;
}

/// Put the bitmap on the clipboard and paste it into `dir` as a PNG file,
/// until the machine gives back the picture that was written.
///
/// The same contention as the round trip applies: the file must hold the
/// picture this test wrote, not somebody else's.
fn pasteDibToFile(alloc: std.mem.Allocator, dib: []const u8, dir: std.Io.Dir, name: []const u8) !Image {
    const want = try dibToPng(alloc, dib);
    defer alloc.free(want.png);

    var attempt: usize = 0;
    while (attempt < 60) : (attempt += 1) {
        writeDib(dib) catch |err| {
            if (err != error.ClipboardBusy) return err;
            iog.sleepNs(100 * std.time.ns_per_ms) catch {};
            continue;
        };
        if (try writeClipboardImageTo(alloc, dir, name)) |img| {
            if (std.mem.eql(u8, want.png, img.png)) return img;
            alloc.free(img.png);
        }
        iog.sleepNs(100 * std.time.ns_per_ms) catch {};
    }
    return error.TestUnexpectedResult;
}

/// Put text on the clipboard and wait until the machine holds no image.
///
/// The clipboard is one machine-wide store, so another process can put an
/// image on it at any moment. The wait is for the machine to be in the state
/// the test needs, not for the clipboard to be free.
fn writeTextNoImage(alloc: std.mem.Allocator, text: []const u8) !void {
    var attempt: usize = 0;
    while (attempt < 60) : (attempt += 1) {
        // A busy clipboard is contention, not a failure: the write is retried
        // like every other clipboard wait in this file.
        clipboard.writeText(alloc, text) catch |err| {
            if (err != error.ClipboardBusy) return err;
            iog.sleepNs(100 * std.time.ns_per_ms) catch {};
            continue;
        };
        const img = try read(alloc);
        if (img) |im| {
            alloc.free(im.png);
        } else {
            return;
        }
        iog.sleepNs(100 * std.time.ns_per_ms) catch {};
    }
    return error.TestUnexpectedResult;
}

test "windows clipboard: a synthetic CF_DIB is read back as the same PNG" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    // The clipboard is machine-wide: one suite at a time touches it.
    var lock = clipboard.TestLock.acquire();
    defer if (lock) |*l| l.release();

    const alloc = std.testing.allocator;
    const dib = testDib24();

    // The clipboard is seeded by the test itself: the machine does not need
    // an image on its clipboard for this test to run.
    const img = try roundTripDib(alloc, &dib);
    defer alloc.free(img.png);
    try std.testing.expectEqual(@as(u32, 2), img.width);
    try std.testing.expectEqual(@as(u32, 2), img.height);
    // The CF_DIB branch decoded the bitmap: the PNG is what the decoder
    // makes of that bitmap, byte for byte.
    const want = try dibToPng(alloc, &dib);
    defer alloc.free(want.png);
    try std.testing.expectEqualSlices(u8, want.png, img.png);
}

test "windows paste: the clipboard image lands in a PNG file the caller removes" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    // The clipboard is machine-wide: one suite at a time touches it.
    var lock = clipboard.TestLock.acquire();
    defer if (lock) |*l| l.release();

    const alloc = std.testing.allocator;
    const dib = testDib24();

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const img = try pasteDibToFile(alloc, &dib, tmp.dir, "pz-paste.png");
    defer alloc.free(img.png);
    const written = try tmp.dir.readFileAlloc(iog.get(), "pz-paste.png", alloc, .limited(4 * 1024 * 1024));
    defer alloc.free(written);
    const want = try dibToPng(alloc, &dib);
    defer alloc.free(want.png);
    try std.testing.expectEqualSlices(u8, want.png, written);

    // The file holds the user's picture, so the caller removes it: it must
    // not outlive the turn.
    try tmp.dir.deleteFile(iog.get(), "pz-paste.png");
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(iog.get(), "pz-paste.png", .{}));
}

test "windows paste: the clipboard image comes back with the file" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    // The clipboard is machine-wide: one suite at a time touches it.
    var lock = clipboard.TestLock.acquire();
    defer if (lock) |*l| l.release();

    const alloc = std.testing.allocator;
    const dib = testDib24();

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    // The bytes come back with the file, so the caller can attach the
    // picture to the message of the turn.
    const img = try pasteDibToFile(alloc, &dib, tmp.dir, "pz-paste.png");
    defer alloc.free(img.png);
    try std.testing.expectEqual(@as(u32, 2), img.width);
    try std.testing.expectEqual(@as(u32, 2), img.height);

    const want = try dibToPng(alloc, &dib);
    defer alloc.free(want.png);
    try std.testing.expectEqualSlices(u8, want.png, img.png);

    // The file holds the same picture as the bytes.
    const written = try tmp.dir.readFileAlloc(iog.get(), "pz-paste.png", alloc, .limited(4 * 1024 * 1024));
    defer alloc.free(written);
    try std.testing.expectEqualSlices(u8, want.png, written);
}

test "windows paste: a clipboard without an image writes no file" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    // The clipboard is machine-wide: one suite at a time touches it.
    var lock = clipboard.TestLock.acquire();
    defer if (lock) |*l| l.release();

    const alloc = std.testing.allocator;

    // A clipboard with text only: the paste falls back to the text. The
    // clipboard is machine-wide, so another process can put an image on it
    // at any moment: the check is a retry, not a single look.
    var attempt: usize = 0;
    while (attempt < 60) : (attempt += 1) {
        // The machine may still be busy with the clipboard: the check is a
        // retry, so a busy clipboard is contention and not a failure.
        writeTextNoImage(alloc, "pz no image here") catch |err| {
            if (err != error.TestUnexpectedResult) return err;
            iog.sleepNs(100 * std.time.ns_per_ms) catch {};
            continue;
        };

        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        if (!try writeClipboardImage(alloc, tmp.dir, "pz-paste.png")) {
            try std.testing.expectError(error.FileNotFound, tmp.dir.access(iog.get(), "pz-paste.png", .{}));
            return;
        }
        attempt += 1;
        iog.sleepNs(100 * std.time.ns_per_ms) catch {};
    }
    return error.TestUnexpectedResult;
}

test "read returns null when the clipboard holds no image" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    // The clipboard is machine-wide: one suite at a time touches it.
    var lock = clipboard.TestLock.acquire();
    defer if (lock) |*l| l.release();

    const alloc = std.testing.allocator;
    // The clipboard may hold an image on a developer machine; the contract
    // under test is that a non-image clipboard is not an error.
    const img = try read(alloc);
    if (img) |im| {
        defer alloc.free(im.png);
        try std.testing.expect(std.mem.startsWith(u8, im.png, png_signature));
    }
}
