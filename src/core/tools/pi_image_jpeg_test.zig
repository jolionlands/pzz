//! PI140-B6: a JPEG is resized the way Pi resizes it.
//!
//! Pi 1.4.0 resizes a picture with Photon (`image-resize-core.js`), which reads and
//! writes JPEG. pz reads and writes it with the vendored stb_image / stb_image_write
//! (`vendor/stb/PROVENANCE.md`, `src/core/image_jpeg.zig`) and walks Pi's rule in
//! `src/core/tools/pi_image.zig`.
//!
//! The fixtures below were written by another encoder (libjpeg-turbo, through
//! Pillow 10.4.0), so the reader is checked against pictures it did not write
//! itself. The pictures that have to be big are written by pz's own writer.
const std = @import("std");
const iog = @import("iog");
const builtin_tools = @import("builtin.zig");
const loop = @import("../loop.zig");
const path_guard = @import("path_guard.zig");
const providers = @import("../providers.zig");
const image_decode = @import("../image_decode.zig");
const image_jpeg = @import("../image_jpeg.zig");
const pi_exec = @import("pi_exec.zig");
const pi_image = @import("pi_image.zig");

const Allocator = std.mem.Allocator;

// A 32 by 16 picture: the left half is (200, 40, 40), the right half (40, 40, 200).
// 4:2:0 chroma, quality 90.
const baseline_jpeg_b64 =
    "/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAMCAgMCAgMDAwMEAwMEBQgFBQQEBQoHBwYIDAoMDAsKCwsNDhIQDQ4RDgsLEBYQERMU" ++
    "FRUVDA8XGBYUGBIUFRT/2wBDAQMEBAUEBQkFBQkUDQsNFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQU" ++
    "FBQUFBQUFBT/wAARCAAQACADASIAAhEBAxEB/8QAHwAAAQUBAQEBAQEAAAAAAAAAAAECAwQFBgcICQoL/8QAtRAAAgEDAwIEAwUF" ++
    "BAQAAAF9AQIDAAQRBRIhMUEGE1FhByJxFDKBkaEII0KxwRVS0fAkM2JyggkKFhcYGRolJicoKSo0NTY3ODk6Q0RFRkdISUpTVFVW" ++
    "V1hZWmNkZWZnaGlqc3R1dnd4eXqDhIWGh4iJipKTlJWWl5iZmqKjpKWmp6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW19jZ2uHi" ++
    "4+Tl5ufo6erx8vP09fb3+Pn6/8QAHwEAAwEBAQEBAQEBAQAAAAAAAAECAwQFBgcICQoL/8QAtREAAgECBAQDBAcFBAQAAQJ3AAEC" ++
    "AxEEBSExBhJBUQdhcRMiMoEIFEKRobHBCSMzUvAVYnLRChYkNOEl8RcYGRomJygpKjU2Nzg5OkNERUZHSElKU1RVVldYWVpjZGVm" ++
    "Z2hpanN0dXZ3eHl6goOEhYaHiImKkpOUlZaXmJmaoqOkpaanqKmqsrO0tba3uLm6wsPExcbHyMnK0tPU1dbX2Nna4uPk5ebn6Onq" ++
    "8vP09fb3+Pn6/9oADAMBAAIRAxEAPwDxSiiivzc/tU8vooor/R0/gc//2Q==";
// The same picture as a progressive JPEG.
const progressive_jpeg_b64 =
    "/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAMCAgMCAgMDAwMEAwMEBQgFBQQEBQoHBwYIDAoMDAsKCwsNDhIQDQ4RDgsLEBYQERMU" ++
    "FRUVDA8XGBYUGBIUFRT/2wBDAQMEBAUEBQkFBQkUDQsNFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQU" ++
    "FBQUFBQUFBT/wgARCAAQACADASIAAhEBAxEB/8QAFQABAQAAAAAAAAAAAAAAAAAAAAb/xAAWAQEBAQAAAAAAAAAAAAAAAAAHBgj/" ++
    "2gAMAwEAAhADEAAAAYkTbVLjRwH/AP/EABQQAQAAAAAAAAAAAAAAAAAAADD/2gAIAQEAAQUCD//EABQRAQAAAAAAAAAAAAAAAAAA" ++
    "ABD/2gAIAQMBAT8BP//EABQRAQAAAAAAAAAAAAAAAAAAABD/2gAIAQIBAT8BP//EABQQAQAAAAAAAAAAAAAAAAAAADD/2gAIAQEA" ++
    "Bj8CD//EABQQAQAAAAAAAAAAAAAAAAAAADD/2gAIAQEAAT8hD//aAAwDAQACAAMAAAAQ9/8A/8QAFBEBAAAAAAAAAAAAAAAAAAAA" ++
    "EP/aAAgBAwEBPxA//8QAFBEBAAAAAAAAAAAAAAAAAAAAEP/aAAgBAgEBPxA//8QAFBABAAAAAAAAAAAAAAAAAAAAMP/aAAgBAQAB" ++
    "PxAP/9k=";
// A 16 by 8 grey picture: the left half is 60, the right half 180.
const gray_jpeg_b64 =
    "/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAIBAQEBAQIBAQECAgICAgQDAgICAgUEBAMEBgUGBgYFBgYGBwkIBgcJBwYGCAsICQoK" ++
    "CgoKBggLDAsKDAkKCgr/wAALCAAIABABAREA/8QAHwAAAQUBAQEBAQEAAAAAAAAAAAECAwQFBgcICQoL/8QAtRAAAgEDAwIEAwUF" ++
    "BAQAAAF9AQIDAAQRBRIhMUEGE1FhByJxFDKBkaEII0KxwRVS0fAkM2JyggkKFhcYGRolJicoKSo0NTY3ODk6Q0RFRkdISUpTVFVW" ++
    "V1hZWmNkZWZnaGlqc3R1dnd4eXqDhIWGh4iJipKTlJWWl5iZmqKjpKWmp6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW19jZ2uHi" ++
    "4+Tl5ufo6erx8vP09fb3+Pn6/9oACAEBAAA/APzvr94K/9k=";

// The same picture with an EXIF segment that says orientation 6 (turn a quarter clockwise).
const orient6_jpeg_b64 =
    "/9j/4AAQSkZJRgABAQAAAQABAAD/4QAiRXhpZgAATU0AKgAAAAgAAQESAAMAAAABAAYAAAAAAAD/2wBDAAMCAgMCAgMDAwMEAwME" ++
    "BQgFBQQEBQoHBwYIDAoMDAsKCwsNDhIQDQ4RDgsLEBYQERMUFRUVDA8XGBYUGBIUFRT/2wBDAQMEBAUEBQkFBQkUDQsNFBQUFBQU" ++
    "FBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBT/wAARCAAQACADASIAAhEBAxEB/8QAHwAAAQUBAQEB" ++
    "AQEAAAAAAAAAAAECAwQFBgcICQoL/8QAtRAAAgEDAwIEAwUFBAQAAAF9AQIDAAQRBRIhMUEGE1FhByJxFDKBkaEII0KxwRVS0fAk" ++
    "M2JyggkKFhcYGRolJicoKSo0NTY3ODk6Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1dnd4eXqDhIWGh4iJipKTlJWWl5iZmqKj" ++
    "pKWmp6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW19jZ2uHi4+Tl5ufo6erx8vP09fb3+Pn6/8QAHwEAAwEBAQEBAQEBAQAAAAAA" ++
    "AAECAwQFBgcICQoL/8QAtREAAgECBAQDBAcFBAQAAQJ3AAECAxEEBSExBhJBUQdhcRMiMoEIFEKRobHBCSMzUvAVYnLRChYkNOEl" ++
    "8RcYGRomJygpKjU2Nzg5OkNERUZHSElKU1RVVldYWVpjZGVmZ2hpanN0dXZ3eHl6goOEhYaHiImKkpOUlZaXmJmaoqOkpaanqKmq" ++
    "srO0tba3uLm6wsPExcbHyMnK0tPU1dbX2Nna4uPk5ebn6Onq8vP09fb3+Pn6/9oADAMBAAIRAxEAPwDxSiiivzc/tU8vooor/R0/" ++
    "gc//2Q==";

/// The bytes behind a base64 fixture.
fn fixtureBytes(alloc: Allocator, b64: []const u8) ![]u8 {
    const decoder = std.base64.standard.Decoder;
    const out = try alloc.alloc(u8, try decoder.calcSizeForSlice(b64));
    errdefer alloc.free(out);
    try decoder.decode(out, b64);
    return out;
}

/// `got` is within `tolerance` of `want`.
fn near(got: u8, want: u8, tolerance: u8) bool {
    const d: i32 = @as(i32, got) - @as(i32, want);
    return @abs(d) <= tolerance;
}

fn expectPixel(image: image_decode.Image, x: usize, y: usize, rgb: [3]u8, tolerance: u8) !void {
    const at = (y * image.width + x) * 4;
    for (0..3) |c| {
        if (!near(image.rgba[at + c], rgb[c], tolerance)) {
            std.debug.print("pixel ({d},{d}) channel {d}: got {d}, want {d} +- {d}\n", .{ x, y, c, image.rgba[at + c], rgb[c], tolerance });
            return error.TestExpectedEqual;
        }
    }
    try std.testing.expectEqual(@as(u8, 255), image.rgba[at + 3]);
}

/// A picture of `width` by `height` pixels in one colour.
fn solidPicture(alloc: Allocator, width: u32, height: u32, rgb: [3]u8) ![]u8 {
    const rgba = try alloc.alloc(u8, @as(usize, width) * height * 4);
    for (0..@as(usize, width) * height) |i| {
        rgba[i * 4] = rgb[0];
        rgba[i * 4 + 1] = rgb[1];
        rgba[i * 4 + 2] = rgb[2];
        rgba[i * 4 + 3] = 255;
    }
    return rgba;
}

test "B6-JPEG the reader gives the pixels of a baseline JPEG that libjpeg wrote" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const bytes = try fixtureBytes(a, baseline_jpeg_b64);
    var image = (try image_jpeg.decodeBytes(a, bytes)) orelse return error.TestUnexpectedResult;
    defer image.deinit(a);
    try std.testing.expectEqual(@as(u32, 32), image.width);
    try std.testing.expectEqual(@as(u32, 16), image.height);
    // Away from the edge of the two colours (chroma is shared between pixels).
    try expectPixel(image, 4, 8, .{ 200, 40, 40 }, 12);
    try expectPixel(image, 1, 1, .{ 200, 40, 40 }, 12);
    try expectPixel(image, 27, 8, .{ 40, 40, 200 }, 12);
    try expectPixel(image, 30, 14, .{ 40, 40, 200 }, 12);
}

test "B6-JPEG the reader reads a progressive JPEG" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const bytes = try fixtureBytes(a, progressive_jpeg_b64);
    // The frame marker of a progressive JPEG is SOF2 (0xffc2).
    try std.testing.expect(std.mem.indexOf(u8, bytes, &.{ 0xff, 0xc2 }) != null);
    var image = (try image_jpeg.decodeBytes(a, bytes)) orelse return error.TestUnexpectedResult;
    defer image.deinit(a);
    try std.testing.expectEqual(@as(u32, 32), image.width);
    try std.testing.expectEqual(@as(u32, 16), image.height);
    try expectPixel(image, 4, 8, .{ 200, 40, 40 }, 12);
    try expectPixel(image, 27, 8, .{ 40, 40, 200 }, 12);
}

test "B6-JPEG the reader turns a grey JPEG into RGBA" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const bytes = try fixtureBytes(a, gray_jpeg_b64);
    var image = (try image_jpeg.decodeBytes(a, bytes)) orelse return error.TestUnexpectedResult;
    defer image.deinit(a);
    try std.testing.expectEqual(@as(u32, 16), image.width);
    try std.testing.expectEqual(@as(u32, 8), image.height);
    try expectPixel(image, 2, 4, .{ 60, 60, 60 }, 6);
    try expectPixel(image, 13, 4, .{ 180, 180, 180 }, 6);
}

test "B6-JPEG the writer's JPEG reads back as the picture it was" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const rgba = try solidPicture(a, 48, 32, .{ 200, 100, 50 });
    const jpeg = (try image_jpeg.encodeJpeg(a, 48, 32, rgba, 90)) orelse return error.TestUnexpectedResult;
    // A JPEG file: SOI first, EOI last.
    try std.testing.expectEqualSlices(u8, &.{ 0xff, 0xd8 }, jpeg[0..2]);
    try std.testing.expectEqualSlices(u8, &.{ 0xff, 0xd9 }, jpeg[jpeg.len - 2 ..]);
    // pz's own header reader (not the codec) agrees on the size.
    const dims = pi_exec.imageDimensions("image/jpeg", jpeg) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 48), dims.width);
    try std.testing.expectEqual(@as(u32, 32), dims.height);

    var image = (try image_jpeg.decodeBytes(a, jpeg)) orelse return error.TestUnexpectedResult;
    defer image.deinit(a);
    try std.testing.expectEqual(@as(u32, 48), image.width);
    try std.testing.expectEqual(@as(u32, 32), image.height);
    try expectPixel(image, 24, 16, .{ 200, 100, 50 }, 6);
    try expectPixel(image, 0, 0, .{ 200, 100, 50 }, 6);
}

test "B6-JPEG a lower quality writes fewer bytes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // A picture with detail, so the quality matters: a ramp with a texture.
    const rgba = try a.alloc(u8, 64 * 64 * 4);
    for (0..64) |y| {
        for (0..64) |x| {
            const at = (y * 64 + x) * 4;
            rgba[at] = @truncate(x * 4 + (y * 7 % 13));
            rgba[at + 1] = @truncate(y * 4 + (x * 5 % 11));
            rgba[at + 2] = @truncate((x ^ y) * 4);
            rgba[at + 3] = 255;
        }
    }
    var last: usize = std.math.maxInt(usize);
    // The qualities from the best down: the sizes shrink.
    for ([_]u8{ 85, 80, 70, 55, 40 }) |q| {
        const jpeg = (try image_jpeg.encodeJpeg(a, 64, 64, rgba, q)) orelse return error.TestUnexpectedResult;
        try std.testing.expect(jpeg.len < last);
        last = jpeg.len;
    }
}

test "B6-JPEG bytes that are not a JPEG are not a picture" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try std.testing.expect((try image_jpeg.decodeBytes(a, "")) == null);
    try std.testing.expect((try image_jpeg.decodeBytes(a, "not a picture at all")) == null);
    // SOI and a JFIF segment, then noise: no frame, no picture.
    const junk = [_]u8{ 0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10, 'J', 'F', 'I', 'F', 0, 1, 1, 0, 0, 1, 0, 1, 0, 0 } ++
        [_]u8{ 0x13, 0x37, 0xff, 0x00, 0xaa, 0x55, 0x01, 0x02, 0x03, 0x04 };
    try std.testing.expect((try image_jpeg.decodeBytes(a, &junk)) == null);
    // A PNG is not a JPEG.
    const png = [_]u8{ 0x89, 'P', 'N', 'G', 0x0d, 0x0a, 0x1a, 0x0a, 0, 0, 0, 13, 'I', 'H', 'D', 'R' };
    try std.testing.expect((try image_jpeg.decodeBytes(a, &png)) == null);
}

test "B6-JPEG a picture over the pixel cap is refused before it is decoded" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The fixture with the frame header rewritten to 8200 by 8200 pixels: 67.24
    // million, just over the cap of 64 Mi. Without the cap the decoder would
    // read it (the image data is short, the rest is grey), so this is the
    // guard and not an allocation failure.
    const bytes = try fixtureBytes(a, baseline_jpeg_b64);
    const sof = std.mem.indexOf(u8, bytes, &.{ 0xff, 0xc0 }) orelse return error.TestUnexpectedResult;
    // SOF0: marker(2) length(2) precision(1) height(2) width(2).
    std.mem.writeInt(u16, bytes[sof + 5 ..][0..2], 8200, .big);
    std.mem.writeInt(u16, bytes[sof + 7 ..][0..2], 8200, .big);
    try std.testing.expect(@as(usize, 8200) * 8200 > image_jpeg.max_pixels);
    try std.testing.expect((try image_jpeg.decodeBytes(a, bytes)) == null);
    // 8000 by 8000 is under the cap: the same bytes are a picture again.
    std.mem.writeInt(u16, bytes[sof + 5 ..][0..2], 8000, .big);
    std.mem.writeInt(u16, bytes[sof + 7 ..][0..2], 8000, .big);
    try std.testing.expect(@as(usize, 8000) * 8000 <= image_jpeg.max_pixels);
    var under = (try image_jpeg.decodeBytes(a, bytes)) orelse return error.TestUnexpectedResult;
    under.deinit(a);
}

test "B6-JPEG a picture the writer cannot take gives null" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const rgba = try solidPicture(a, 4, 4, .{ 1, 2, 3 });
    try std.testing.expect((try image_jpeg.encodeJpeg(a, 0, 4, rgba, 80)) == null);
    try std.testing.expect((try image_jpeg.encodeJpeg(a, 4, 0, rgba, 80)) == null);
    // The buffer is not width * height * 4 bytes.
    try std.testing.expect((try image_jpeg.encodeJpeg(a, 5, 4, rgba, 80)) == null);
    // JPEG cannot be wider than 65535 pixels.
    try std.testing.expect((try image_jpeg.encodeJpeg(a, 65536, 1, rgba, 80)) == null);
}

// ── The rule of Pi: image-resize-core.js ───────────────────────────────────

const Mode = struct {
    mode_sink: loop.ModeSink = .{ .vt = &loop.ModeSink.Bind(@This(), push).vt },
    fn push(_: *@This(), _: loop.ModeEv) !void {}
};

fn toolOpts(a: Allocator, reg: @import("../tools.zig").Registry, mode: *Mode, cwd: []const u8) loop.Opts {
    return .{
        .alloc = a,
        .sid = "b6-session",
        .pi_turns = true,
        .cwd = cwd,
        .prompt = "test",
        .model = "b6-model",
        .provider_label = "b6-provider",
        .provider = undefined,
        .store = undefined,
        .reg = reg,
        .mode = &mode.mode_sink,
    };
}

const cannot_resize_text = "[Image omitted: could not be resized below the inline image size limit.]";

/// A JPEG header with no picture behind it: SOI, then a frame header of 16 by 16 pixels with
/// three components, then nothing.
const noise_jpeg = [_]u8{ 0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10, 'J', 'F', 'I', 'F', 0, 1, 1, 0, 0, 1, 0, 1, 0, 0, 0x13, 0x37, 0xff, 0x00, 0xaa, 0x55 };

const header_only_jpeg = [_]u8{
    0xff, 0xd8, // SOI
    0xff, 0xc0, 0x00, 0x11, 0x08, 0x00, 0x10, 0x00, 0x10, 0x03, // SOF0: 16 x 16, 3 components
    0x01, 0x22, 0x00, 0x02, 0x11, 0x01, 0x03, 0x11, 0x01,
};

/// A smooth picture: a ramp in red along x and in green along y. It compresses
/// well, so its PNG is small.
fn rampPicture(alloc: Allocator, width: u32, height: u32) ![]u8 {
    const rgba = try alloc.alloc(u8, @as(usize, width) * height * 4);
    for (0..height) |y| {
        for (0..width) |x| {
            const at = (y * width + x) * 4;
            rgba[at] = @intCast(x * 255 / (width - 1));
            rgba[at + 1] = @intCast(y * 255 / (height - 1));
            rgba[at + 2] = 128;
            rgba[at + 3] = 255;
        }
    }
    return rgba;
}

/// A picture that does not compress: every pixel is a different colour.
fn noisyPicture(alloc: Allocator, width: u32, height: u32) ![]u8 {
    const rgba = try alloc.alloc(u8, @as(usize, width) * height * 4);
    var seed: u32 = 0x1234_5678;
    for (0..@as(usize, width) * height) |i| {
        seed = seed *% 1_664_525 +% 1_013_904_223;
        rgba[i * 4] = @truncate(seed >> 24);
        rgba[i * 4 + 1] = @truncate(seed >> 16);
        rgba[i * 4 + 2] = @truncate(seed >> 8);
        rgba[i * 4 + 3] = 255;
    }
    return rgba;
}

fn expectFailed(outcome: pi_image.Outcome, want: []const u8) !void {
    switch (outcome) {
        .failed => |why| try std.testing.expectEqualStrings(want, why.text()),
        .ok => return error.TestUnexpectedResult,
    }
}

test "B6-JPEG a JPEG that fits goes out unchanged" {
    // image-resize-core.js:54-64: inside every limit (dimensions and encoded size), the
    // bytes of the file are the answer, `wasResized: false`.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const bytes = try fixtureBytes(a, baseline_jpeg_b64);
    const outcome = try pi_image.prepare(a, "image/jpeg", bytes, .{});
    switch (outcome) {
        .failed => return error.TestUnexpectedResult,
        .ok => |prepared| {
            try std.testing.expectEqualStrings("image/jpeg", prepared.mime_type);
            try std.testing.expect(!prepared.resized);
            try std.testing.expectEqual(@as(u32, 32), prepared.width);
            try std.testing.expectEqual(@as(u32, 16), prepared.height);
            try std.testing.expectEqual(@as(u32, 32), prepared.original_width);
            try std.testing.expectEqual(@as(u32, 16), prepared.original_height);
            try std.testing.expectEqualSlices(u8, bytes, prepared.data);
        },
    }
}

test "B6-JPEG a large JPEG is resized within Pi's limits and comes back as a PNG" {
    // 2400 by 600 is over the 2000 pixel default: image-resize-core.js:66-75 scales it into the
    // box (2000 by 500). The candidates are tried in the order PNG, JPEG 80, 85, 70, 55, 40
    // (:79-82, :89) and the first one under the byte limit is the answer (:94-105): a ramp
    // compresses well, so the PNG fits and is the answer.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const rgba = try rampPicture(a, 2400, 600);
    const source = (try image_jpeg.encodeJpeg(a, 2400, 600, rgba, 92)) orelse return error.TestUnexpectedResult;

    const outcome = try pi_image.prepare(a, "image/jpeg", source, .{});
    switch (outcome) {
        .failed => return error.TestUnexpectedResult,
        .ok => |prepared| {
            try std.testing.expectEqualStrings("image/png", prepared.mime_type);
            try std.testing.expect(prepared.resized);
            try std.testing.expectEqual(@as(u32, 2000), prepared.width);
            try std.testing.expectEqual(@as(u32, 500), prepared.height);
            try std.testing.expectEqual(@as(u32, 2400), prepared.original_width);
            try std.testing.expectEqual(@as(u32, 600), prepared.original_height);
            try std.testing.expect(pi_image.base64Len(prepared.data.len) < pi_exec.image_max_base64);
            // The picture that goes out is the picture of the file, smaller.
            const picture = image_decode.decodeBytes(a, prepared.data) orelse return error.TestUnexpectedResult;
            try std.testing.expectEqual(@as(u32, 2000), picture.width);
            try std.testing.expectEqual(@as(u32, 500), picture.height);
            const left = (250 * 2000 + 100) * 4;
            const right = (250 * 2000 + 1900) * 4;
            try std.testing.expect(picture.rgba[left] < 40); // red grows along x
            try std.testing.expect(picture.rgba[right] > 215);
            try std.testing.expect(near(picture.rgba[left + 1], 127, 6)); // green is half way down
        },
    }
}

test "B6-JPEG a JPEG whose PNG is too big comes back as a JPEG at the first quality that fits" {
    // :89 `qualitySteps` = [80, 85, 70, 55, 40]; :94-105 the first candidate under `maxBytes`
    // wins, so with a limit that quality 80 and 85 miss and 70 meets, the answer is the JPEG at 70.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const rgba = try noisyPicture(a, 160, 160);
    const source = (try image_jpeg.encodeJpeg(a, 160, 160, rgba, 95)) orelse return error.TestUnexpectedResult;
    // What Pi holds after it decoded the file: the pixels of the JPEG, not the noise.
    var decoded = (try image_jpeg.decodeBytes(a, source)) orelse return error.TestUnexpectedResult;
    defer decoded.deinit(a);

    var sizes: [5]usize = undefined;
    var candidates: [5][]u8 = undefined;
    const ladder = [_]u8{ 80, 85, 70, 55, 40 };
    for (ladder, 0..) |q, i| {
        candidates[i] = (try image_jpeg.encodeJpeg(a, 160, 160, decoded.rgba, q)) orelse return error.TestUnexpectedResult;
        sizes[i] = pi_image.base64Len(candidates[i].len);
    }
    // 80 and 85 are over the limit, 70 is under it, and so is every lower quality.
    const limit = sizes[2] + 1;
    try std.testing.expect(sizes[0] >= limit);
    try std.testing.expect(sizes[1] >= limit);
    const png = try pi_image.encodePng(a, 160, 160, decoded.rgba);
    try std.testing.expect(pi_image.base64Len(png.len) >= limit);

    const outcome = try pi_image.prepare(a, "image/jpeg", source, .{ .max_bytes = limit });
    switch (outcome) {
        .failed => return error.TestUnexpectedResult,
        .ok => |prepared| {
            try std.testing.expectEqualStrings("image/jpeg", prepared.mime_type);
            // Pi says `wasResized: true` even when the box did not change (:101).
            try std.testing.expect(prepared.resized);
            try std.testing.expectEqual(@as(u32, 160), prepared.width);
            try std.testing.expectEqual(@as(u32, 160), prepared.height);
            try std.testing.expectEqualSlices(u8, candidates[2], prepared.data);
        },
    }
}

test "B6-JPEG the quality steps are the set of Pi's profile quality, 85, 70, 55 and 40" {
    // :89 `Array.from(new Set([opts.jpegQuality, 85, 70, 55, 40]))`.
    const s80 = pi_image.qualitySteps(80);
    try std.testing.expectEqualSlices(u8, &.{ 80, 85, 70, 55, 40 }, s80.values[0..s80.count]);
    const s85 = pi_image.qualitySteps(85);
    try std.testing.expectEqualSlices(u8, &.{ 85, 70, 55, 40 }, s85.values[0..s85.count]);
    const s70 = pi_image.qualitySteps(70);
    try std.testing.expectEqualSlices(u8, &.{ 70, 85, 55, 40 }, s70.values[0..s70.count]);
    const s90 = pi_image.qualitySteps(90);
    try std.testing.expectEqualSlices(u8, &.{ 90, 85, 70, 55, 40 }, s90.values[0..s90.count]);
}

test "B6-JPEG a JPEG that no candidate holds is shrunk by a quarter until one does" {
    // :107-116 `Math.max(1, Math.floor(width * 0.75))`, until a candidate is under the limit.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const rgba = try noisyPicture(a, 128, 128);
    const source = (try image_jpeg.encodeJpeg(a, 128, 128, rgba, 95)) orelse return error.TestUnexpectedResult;
    // 128 -> 96 -> 72 -> 54 -> 40 -> 30 -> 22 -> 16 -> 12 -> 9 -> 6 -> 4 -> 3 -> 2 -> 1.
    const sides = [_]u32{ 96, 72, 54, 40, 30, 22, 16, 12, 9, 6, 4, 3, 2, 1 };
    const limit: usize = 4000;
    const outcome = try pi_image.prepare(a, "image/jpeg", source, .{ .max_bytes = limit });
    switch (outcome) {
        .failed => return error.TestUnexpectedResult,
        .ok => |prepared| {
            try std.testing.expect(prepared.resized);
            try std.testing.expect(std.mem.indexOfScalar(u32, &sides, prepared.width) != null);
            try std.testing.expectEqual(prepared.width, prepared.height);
            try std.testing.expectEqual(@as(u32, 128), prepared.original_width);
            try std.testing.expect(pi_image.base64Len(prepared.data.len) < limit);
        },
    }
}

test "B6-JPEG a JPEG that fits no candidate at one pixel is refused in Pi's words" {
    // :107-109 and :118: down to 1x1 and still over the limit, the answer is null, and
    // `processImage` says (image-process.js:52-56) the text below.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const rgba = try noisyPicture(a, 64, 64);
    const source = (try image_jpeg.encodeJpeg(a, 64, 64, rgba, 90)) orelse return error.TestUnexpectedResult;
    const outcome = try pi_image.prepare(a, "image/jpeg", source, .{ .max_bytes = 64 });
    try expectFailed(outcome, cannot_resize_text);
}

test "B6-JPEG a corrupt JPEG whose header fits the limits is refused in Pi's words" {
    // image-resize-core.js:46 decodes the file (`new_from_byteslice`) before it measures it, and
    // :120-122 turns a decode that throws into null, so a file with a plausible header and no
    // picture behind it is refused even though it would "fit": SOI, then a frame header of
    // 16 by 16 pixels, then nothing.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try expectFailed(try pi_image.prepare(a, "image/jpeg", &header_only_jpeg, .{}), cannot_resize_text);

    // Noise after the SOI, and a file cut inside its tables.
    try expectFailed(try pi_image.prepare(a, "image/jpeg", &noise_jpeg, .{}), cannot_resize_text);
    const bytes = try fixtureBytes(a, baseline_jpeg_b64);
    try expectFailed(try pi_image.prepare(a, "image/jpeg", bytes[0..120], .{}), cannot_resize_text);
}

test "B6-JPEG pz refuses the files that Photon 0.3.4 throws on and reads the ones it decodes" {
    // The same bytes went through @silvia-odwyer/photon-node 0.3.4 (the version Pi 1.4.0 pins,
    // `pi-coding-agent/package.json`; jpeg-decoder 0.3.1 inside) with `PhotonImage.new_from_byteslice`
    // on 2026-11-04: it threw `RuntimeError: unreachable` on every refused case below and
    // decoded the two others. stb alone is more lenient (stb_image.h:3440), so the codec adds
    // `hasScanAndEnd`.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const bytes = try fixtureBytes(a, baseline_jpeg_b64);
    const sos = std.mem.indexOf(u8, bytes, &.{ 0xff, 0xda }) orelse return error.TestUnexpectedResult;
    const refused = [_][]const u8{
        "", // empty
        &header_only_jpeg, // SOI and a frame header
        &noise_jpeg, // SOI, JFIF, noise
        bytes[0..120], // cut inside the tables
        bytes[0 .. sos + 14], // cut after the scan header
        bytes[0 .. bytes.len - 12], // cut inside the scan data
        bytes[0 .. bytes.len - 2], // everything but the end marker
    };
    for (refused, 0..) |case, i| {
        if ((try image_jpeg.decodeBytes(a, case)) != null) {
            std.debug.print("refused case {d} was read\n", .{i});
            return error.TestUnexpectedResult;
        }
    }
    // Bytes after the end marker do no harm.
    const junk = try std.mem.concat(a, u8, &.{ bytes, "JUNKJUNK" });
    var tail = (try image_jpeg.decodeBytes(a, junk)) orelse return error.TestUnexpectedResult;
    tail.deinit(a);
    // Nor does noise inside the scan data, when the scan is closed by its end marker: Photon
    // decoded this file as 32 by 16, and so does pz.
    const pad: [40]u8 = @splat(0x55);
    const noisy_scan = try std.mem.concat(a, u8, &.{ bytes[0 .. sos + 14], &pad, &.{ 0xff, 0xd9 } });
    var garbled = (try image_jpeg.decodeBytes(a, noisy_scan)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 32), garbled.width);
    garbled.deinit(a);
    var whole = (try image_jpeg.decodeBytes(a, bytes)) orelse return error.TestUnexpectedResult;
    whole.deinit(a);
}

test "B6-JPEG the ladder also serves a PNG whose own bytes are too many" {
    // The candidates of :79-82 do not depend on the format of the file: a PNG that is over the
    // byte limit is sent as the JPEG at the first quality that fits, as Pi sends it.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const rgba = try noisyPicture(a, 160, 160);
    const png = try pi_image.encodePng(a, 160, 160, rgba);
    const jpeg80 = (try image_jpeg.encodeJpeg(a, 160, 160, rgba, 80)) orelse return error.TestUnexpectedResult;
    const limit = pi_image.base64Len(jpeg80.len) + 1;
    try std.testing.expect(pi_image.base64Len(png.len) >= limit);

    const outcome = try pi_image.prepare(a, "image/png", png, .{ .max_bytes = limit });
    switch (outcome) {
        .failed => return error.TestUnexpectedResult,
        .ok => |prepared| {
            try std.testing.expectEqualStrings("image/jpeg", prepared.mime_type);
            try std.testing.expect(prepared.resized);
            try std.testing.expectEqual(@as(u32, 160), prepared.width);
            try std.testing.expectEqualSlices(u8, jpeg80, prepared.data);
        },
    }
}

// ── The `read` tool ────────────────────────────────────────────────────────

fn readJpeg(a: Allocator, name: []const u8, bytes: []const u8, image_resize: ?pi_image.Options) !providers.ToolResult {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd_guard = try path_guard.CwdGuard.enter(tmp.dir);
    defer cwd_guard.deinit();
    const cwd = try iog.realpathAlloc(a, tmp.dir, ".");
    try iog.writeFile(tmp.dir, name, bytes);

    var mode: Mode = .{};
    var rt = builtin_tools.Runtime.init(.{ .alloc = a, .pi = .{ .order = &.{"read"}, .image_resize = image_resize } });
    defer rt.deinit();
    const reg = rt.registry();
    const args = try std.fmt.allocPrint(a, "{{\"path\":\"{s}\"}}", .{name});
    return try loop.runTool(toolOpts(a, reg, &mode, cwd), .{ .id = "b6", .name = "read", .args = args });
}

test "B6-JPEG the read tool resizes a large JPEG and tells the model the scale" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const rgba = try rampPicture(a, 2400, 600);
    const source = (try image_jpeg.encodeJpeg(a, 2400, 600, rgba, 92)) orelse return error.TestUnexpectedResult;
    const result = try readJpeg(a, "big.jpg", source, null);
    defer result.deinit(a);

    try std.testing.expect(!result.is_err);
    try std.testing.expectEqual(@as(usize, 1), result.images.len);
    try std.testing.expectEqualStrings("image/png", result.images[0].mime_type);
    try std.testing.expectEqualStrings(
        "Read image file [image/png]\n[Image: original 2400x600, displayed at 2000x500. Multiply coordinates by 1.20 to map to original image.]",
        result.output,
    );
}

test "B6-JPEG the read tool sends a JPEG that fits as it is" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const bytes = try fixtureBytes(a, baseline_jpeg_b64);
    const result = try readJpeg(a, "small.jpg", bytes, null);
    defer result.deinit(a);

    try std.testing.expect(!result.is_err);
    try std.testing.expectEqual(@as(usize, 1), result.images.len);
    try std.testing.expectEqualStrings("image/jpeg", result.images[0].mime_type);
    try std.testing.expectEqualStrings("Read image file [image/jpeg]", result.output);
    // The payload is the file, base64 encoded.
    const decoder = std.base64.standard.Decoder;
    const sent = try a.alloc(u8, try decoder.calcSizeForSlice(result.images[0].data));
    try decoder.decode(sent, result.images[0].data);
    try std.testing.expectEqualSlices(u8, bytes, sent);
}

test "B6-JPEG the read tool answers a corrupt JPEG in Pi's words" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const result = try readJpeg(a, "broken.jpg", &header_only_jpeg, null);
    defer result.deinit(a);

    try std.testing.expect(!result.is_err);
    try std.testing.expectEqual(@as(usize, 0), result.images.len);
    try std.testing.expectEqualStrings(
        "Read image file [image/jpeg]\n" ++ cannot_resize_text,
        result.output,
    );
}

// ── The EXIF orientation: exif-orientation.js ──────────────────────────────

/// A JPEG-shaped file: SOI, one APP1 segment with the EXIF header and a TIFF block whose first
/// directory holds one entry, the orientation, and EOI. Enough for `getExifOrientation`, which
/// only reads the segment.
fn exifBytes(alloc: Allocator, orientation: u16, little: bool) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, &.{ 0xff, 0xd8, 0xff, 0xe1, 0x00, 0x22 });
    try out.appendSlice(alloc, "Exif\x00\x00");
    if (little) {
        try out.appendSlice(alloc, &.{ 'I', 'I', 0x2a, 0x00, 0x08, 0x00, 0x00, 0x00 });
        try out.appendSlice(alloc, &.{ 0x01, 0x00, 0x12, 0x01, 0x03, 0x00, 0x01, 0x00, 0x00, 0x00 });
        try out.appendSlice(alloc, &.{ @truncate(orientation), @truncate(orientation >> 8), 0x00, 0x00 });
    } else {
        try out.appendSlice(alloc, &.{ 'M', 'M', 0x00, 0x2a, 0x00, 0x00, 0x00, 0x08 });
        try out.appendSlice(alloc, &.{ 0x00, 0x01, 0x01, 0x12, 0x00, 0x03, 0x00, 0x00, 0x00, 0x01 });
        try out.appendSlice(alloc, &.{ @truncate(orientation >> 8), @truncate(orientation), 0x00, 0x00 });
    }
    try out.appendSlice(alloc, &.{ 0x00, 0x00, 0x00, 0x00, 0xff, 0xd9 });
    return out.toOwnedSlice(alloc);
}

test "B6-JPEG the eight EXIF orientations turn a picture the way Pi's exif-orientation.js does" {
    // The expected pixels are what Pi's own `applyExifOrientation` returned in Node on
    // 2026-11-04 for a 3 by 2 picture whose red channel is 1..6 (row by row), with a fake
    // `PhotonImage` (the flips are in-place swaps, the rotations are Pi's `rotate90`).
    const Case = struct { w: u32, h: u32, reds: []const u8 };
    const cases = [8]Case{
        .{ .w = 3, .h = 2, .reds = &.{ 1, 2, 3, 4, 5, 6 } },
        .{ .w = 3, .h = 2, .reds = &.{ 3, 2, 1, 6, 5, 4 } },
        .{ .w = 3, .h = 2, .reds = &.{ 6, 5, 4, 3, 2, 1 } },
        .{ .w = 3, .h = 2, .reds = &.{ 4, 5, 6, 1, 2, 3 } },
        .{ .w = 2, .h = 3, .reds = &.{ 1, 4, 2, 5, 3, 6 } },
        .{ .w = 2, .h = 3, .reds = &.{ 4, 1, 5, 2, 6, 3 } },
        .{ .w = 2, .h = 3, .reds = &.{ 6, 3, 5, 2, 4, 1 } },
        .{ .w = 2, .h = 3, .reds = &.{ 3, 6, 2, 5, 1, 4 } },
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    for (cases, 1..) |want, orientation| {
        // Both byte orders of the TIFF block say the same.
        for ([_]bool{ false, true }) |little| {
            const bytes = try exifBytes(a, @intCast(orientation), little);
            try std.testing.expectEqual(@as(u8, @intCast(orientation)), image_jpeg.exifOrientation(bytes));
        }
        var picture = image_jpeg.Image{ .width = 3, .height = 2, .rgba = try a.alloc(u8, 3 * 2 * 4) };
        for (0..6) |i| {
            picture.rgba[i * 4] = @intCast(i + 1);
            picture.rgba[i * 4 + 1] = 10;
            picture.rgba[i * 4 + 2] = 20;
            picture.rgba[i * 4 + 3] = 255;
        }
        try image_jpeg.orient(a, &picture, @intCast(orientation));
        try std.testing.expectEqual(want.w, picture.width);
        try std.testing.expectEqual(want.h, picture.height);
        for (0..want.reds.len) |i| {
            try std.testing.expectEqual(want.reds[i], picture.rgba[i * 4]);
            // The other channels travel with the red one.
            try std.testing.expectEqual(@as(u8, 10), picture.rgba[i * 4 + 1]);
            try std.testing.expectEqual(@as(u8, 255), picture.rgba[i * 4 + 3]);
        }
    }
}

test "B6-JPEG the EXIF orientation is read only where Pi reads it" {
    // exif-orientation.js:32-57 `findJpegTiffOffset` and :1-31 `readOrientationFromTiff`.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // No EXIF at all, and not a JPEG.
    try std.testing.expectEqual(@as(u8, 1), image_jpeg.exifOrientation(&noise_jpeg));
    try std.testing.expectEqual(@as(u8, 1), image_jpeg.exifOrientation(""));
    try std.testing.expectEqual(@as(u8, 1), image_jpeg.exifOrientation("GIF89a not a jpeg"));
    // A value outside 1..8 is 1 (:27).
    try std.testing.expectEqual(@as(u8, 1), image_jpeg.exifOrientation(try exifBytes(a, 0, false)));
    try std.testing.expectEqual(@as(u8, 1), image_jpeg.exifOrientation(try exifBytes(a, 9, false)));
    // An EXIF segment cut short.
    const whole = try exifBytes(a, 6, false);
    try std.testing.expectEqual(@as(u8, 1), image_jpeg.exifOrientation(whole[0..20]));
    try std.testing.expectEqual(@as(u8, 6), image_jpeg.exifOrientation(whole));
    // An APP1 segment that is not EXIF (XMP) is skipped by its length, and the EXIF one after
    // it is found (:42-55).
    var with_xmp = std.ArrayList(u8).empty;
    try with_xmp.appendSlice(a, &.{ 0xff, 0xd8, 0xff, 0xe1, 0x00, 0x0c });
    try with_xmp.appendSlice(a, "http://ns\x00");
    try with_xmp.appendSlice(a, whole[2..]);
    try std.testing.expectEqual(@as(u8, 6), image_jpeg.exifOrientation(with_xmp.items));
    // A JPEG that is not at its first marker where a marker should be: Pi gives up (:34-35).
    var broken = try a.dupe(u8, whole);
    broken[2] = 0x00;
    try std.testing.expectEqual(@as(u8, 1), image_jpeg.exifOrientation(broken));
}

test "B6-JPEG a JPEG with EXIF orientation 6 is measured after it is turned and goes out as it is" {
    // image-resize-core.js:46-50 turns the picture first; :54-64 then measures it and, inside the
    // limits, returns the bytes of the file with the turned size. Pi 1.4.0 + Photon 0.3.4 gave
    // `{mime: image/jpeg, w: 16, h: 32, ow: 16, oh: 32, wasResized: false}` for this file.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const bytes = try fixtureBytes(a, orient6_jpeg_b64);
    // The file itself is 32 wide and 16 high.
    const dims = pi_exec.imageDimensions("image/jpeg", bytes) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 32), dims.width);
    try std.testing.expectEqual(@as(u32, 16), dims.height);
    try std.testing.expectEqual(@as(u8, 6), image_jpeg.exifOrientation(bytes));

    const outcome = try pi_image.prepare(a, "image/jpeg", bytes, .{});
    switch (outcome) {
        .failed => return error.TestUnexpectedResult,
        .ok => |prepared| {
            try std.testing.expectEqualStrings("image/jpeg", prepared.mime_type);
            try std.testing.expect(!prepared.resized);
            try std.testing.expectEqual(@as(u32, 16), prepared.width);
            try std.testing.expectEqual(@as(u32, 32), prepared.height);
            try std.testing.expectEqual(@as(u32, 16), prepared.original_width);
            try std.testing.expectEqual(@as(u32, 32), prepared.original_height);
            try std.testing.expectEqualSlices(u8, bytes, prepared.data);
        },
    }
}

test "B6-JPEG a JPEG with EXIF orientation 6 that has to shrink goes out turned" {
    // The same file in a 16 by 16 box: Pi gave `{mime: image/png, w: 8, h: 16, ow: 16, oh: 32,
    // wasResized: true}`, red on top and blue below (orientation 6 turns the left of the file
    // to the top).
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const bytes = try fixtureBytes(a, orient6_jpeg_b64);
    const outcome = try pi_image.prepare(a, "image/jpeg", bytes, .{ .max_width = 16, .max_height = 16 });
    switch (outcome) {
        .failed => return error.TestUnexpectedResult,
        .ok => |prepared| {
            try std.testing.expectEqualStrings("image/png", prepared.mime_type);
            try std.testing.expect(prepared.resized);
            try std.testing.expectEqual(@as(u32, 8), prepared.width);
            try std.testing.expectEqual(@as(u32, 16), prepared.height);
            try std.testing.expectEqual(@as(u32, 16), prepared.original_width);
            try std.testing.expectEqual(@as(u32, 32), prepared.original_height);
            const picture = image_decode.decodeBytes(a, prepared.data) orelse return error.TestUnexpectedResult;
            try std.testing.expectEqual(@as(u32, 8), picture.width);
            try std.testing.expectEqual(@as(u32, 16), picture.height);
            try expectPixel(picture, 4, 2, .{ 200, 40, 40 }, 16);
            try expectPixel(picture, 4, 13, .{ 40, 40, 200 }, 16);
        },
    }
}

test "B6-JPEG the read tool tells the model the turned size of a JPEG with EXIF orientation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const bytes = try fixtureBytes(a, orient6_jpeg_b64);
    const result = try readJpeg(a, "turned.jpg", bytes, .{ .max_width = 16, .max_height = 16 });
    defer result.deinit(a);

    try std.testing.expect(!result.is_err);
    try std.testing.expectEqual(@as(usize, 1), result.images.len);
    try std.testing.expectEqualStrings("image/png", result.images[0].mime_type);
    try std.testing.expectEqualStrings(
        "Read image file [image/png]\n[Image: original 16x32, displayed at 8x16. Multiply coordinates by 2.00 to map to original image.]",
        result.output,
    );
}

// ── Memory ─────────────────────────────────────────────────────────────────

test "B6-JPEG no path of the resize leaks" {
    // `std.testing.allocator` fails the test on a leak: every candidate that is tried and
    // rejected, every picture that is turned or scaled, every refusal is freed.
    const a = std.testing.allocator;

    const noise = try noisyPicture(a, 128, 128);
    defer a.free(noise);
    const source = (try image_jpeg.encodeJpeg(a, 128, 128, noise, 95)) orelse return error.TestUnexpectedResult;
    defer a.free(source);
    const limits = [_]pi_image.Options{
        .{}, // fits: the file itself
        .{ .max_bytes = 20_000 }, // the PNG is rejected, a JPEG rung is taken
        .{ .max_bytes = 4000 }, // a quarter smaller, several times
        .{ .max_bytes = 64 }, // nothing fits: refused
        .{ .max_width = 16, .max_height = 16 }, // scaled into a small box
    };
    for (limits) |opts| {
        switch (try pi_image.prepare(a, "image/jpeg", source, opts)) {
            .ok => |prepared| {
                var owned = prepared;
                owned.deinit(a);
            },
            .failed => {},
        }
    }

    // A refused file, and a picture that is turned.
    switch (try pi_image.prepare(a, "image/jpeg", &header_only_jpeg, .{})) {
        .ok => return error.TestUnexpectedResult,
        .failed => {},
    }
    const turned = try fixtureBytes(a, orient6_jpeg_b64);
    defer a.free(turned);
    switch (try pi_image.prepare(a, "image/jpeg", turned, .{ .max_width = 16, .max_height = 16 })) {
        .ok => |prepared| {
            var owned = prepared;
            owned.deinit(a);
        },
        .failed => return error.TestUnexpectedResult,
    }

    // The same ladder for a PNG.
    const png = try pi_image.encodePng(a, 128, 128, noise);
    defer a.free(png);
    switch (try pi_image.prepare(a, "image/png", png, .{ .max_bytes = 20_000 })) {
        .ok => |prepared| {
            var owned = prepared;
            owned.deinit(a);
        },
        .failed => return error.TestUnexpectedResult,
    }

    // The codec on its own.
    var image = (try image_jpeg.decodeBytes(a, source)) orelse return error.TestUnexpectedResult;
    defer image.deinit(a);
    try image_jpeg.orient(a, &image, 5);
    try std.testing.expect((try image_jpeg.decodeBytes(a, "not a jpeg")) == null);
    try std.testing.expect((try image_jpeg.encodeJpeg(a, 0, 0, "", 80)) == null);
}
