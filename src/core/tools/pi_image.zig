//! The picture resize Pi 1.4.0 applies before a picture enters a request.
//!
//! Pi's `utils/image-resize-core.js` resizes with Photon (Rust/WASM). pz has no
//! Photon: it reads and writes PNG with `image_decode.zig` and its own writer
//! below, JPEG with the vendored stb (`image_jpeg.zig`) and WebP with the
//! vendored libwebp decoder (`image_webp.zig`). The rule is Pi's, in the order
//! Pi walks it (`resizeImageInProcess`):
//!
//!  * the file is decoded first (a file that cannot be decoded is refused), and
//!    a JPEG is turned the way its EXIF orientation says;
//!  * a picture inside every limit - dimensions and encoded size - goes out as
//!    its own bytes;
//!  * a picture that has to shrink is scaled into the model's box, and the
//!    candidates are the PNG, then the JPEG at each quality of `qualitySteps`
//!    (the profile's, then 85, 70, 55 and 40); the first candidate under the
//!    byte limit is the answer, whatever the format of the file was;
//!  * when no candidate fits, the picture is shrunk by a quarter and the
//!    candidates are tried again, down to one pixel; a picture that fits none
//!    of them is refused in Pi's words.
//!
//! The limits, the note the model reads (`image-resize.js`
//! `formatDimensionNote`) and the words of a refusal (`image-process.js`) are
//! Pi's too. What differs: pz's PNG writer and JPEG encoder are its own; a
//! lossy WebP that has to shrink is decoded by libwebp, whose colours differ
//! slightly from Photon's decoder. A picture is decoded before it is measured,
//! as Pi decodes it, so the size that is judged is the size of the picture and
//! not the one in the header. The resampler is Pi's (`image_resample.zig`: the
//! Lanczos3 of the Photon `image-resize-core.js` calls).
const std = @import("std");
const image_decode = @import("../image_decode.zig");
const image_gif = @import("../image_gif.zig");
const image_resample = @import("../image_resample.zig");
const image_jpeg = @import("../image_jpeg.zig");
const image_webp = @import("../image_webp.zig");
const pi_exec = @import("pi_exec.zig");

const Allocator = std.mem.Allocator;

/// The errors of the resize: the allocator, and the writer the compressor
/// writes through (`std.compress.flate.Compress`).
pub const Error = Allocator.Error || error{WriteFailed};

/// Pi 1.4.0 `image-resize-core.js` `DEFAULT_OPTIONS`: the limits a picture
/// has to fit before it enters a request. A model names its own limits in
/// `inputLimits.images.resize` (`model-schema.js` `modelImageResizeOptions`);
/// a field it does not name keeps the default here.
pub const Options = struct {
    /// The longest edge of the picture, in pixels.
    max_width: u32 = pi_exec.image_max_edge,
    max_height: u32 = pi_exec.image_max_edge,
    /// The size of the base64 payload, in bytes.
    max_bytes: usize = pi_exec.image_max_base64,
    /// The quality Pi tries first for a JPEG candidate; the others are 85, 70,
    /// 55 and 40 (`qualitySteps`).
    jpeg_quality: u8 = 80,
};

/// A picture that is ready to be sent.
pub const Prepared = struct {
    /// The bytes of the picture. Owned by the caller.
    data: []u8,
    /// The mime type of `data`.
    mime_type: []const u8,
    /// The size of the picture that goes out.
    width: u32,
    height: u32,
    /// The size the picture had on disk.
    original_width: u32,
    original_height: u32,
    /// True when the picture was scaled down.
    resized: bool,

    pub fn deinit(self: *Prepared, alloc: Allocator) void {
        alloc.free(self.data);
        self.data = &.{};
    }
};

/// Why a picture could not be sent. The words are Pi's.
pub const Failure = enum {
    /// "[Image omitted: could not be converted to a supported inline image format.]"
    cannot_convert,
    /// "[Image omitted: could not be resized below the inline image size limit.]"
    cannot_resize,

    pub fn text(self: Failure) []const u8 {
        return switch (self) {
            .cannot_convert => "[Image omitted: could not be converted to a supported inline image format.]",
            .cannot_resize => "[Image omitted: could not be resized below the inline image size limit.]",
        };
    }
};

pub const Outcome = union(enum) {
    ok: Prepared,
    failed: Failure,
};

/// The mime types Pi sends inline (`image-process.js`
/// `normalizeSupportedImageMimeType`). Every other format is converted to PNG
/// first, which pz cannot do.
fn isInlineMime(mime: []const u8) bool {
    return std.mem.eql(u8, mime, "image/png") or
        std.mem.eql(u8, mime, "image/jpeg") or
        std.mem.eql(u8, mime, "image/gif") or
        std.mem.eql(u8, mime, "image/webp");
}

/// The size of the base64 payload of `len` bytes (`Math.ceil(len / 3) * 4`).
pub fn base64Len(len: usize) usize {
    return (len + 2) / 3 * 4;
}

/// Pi's `processImage` + `resizeImage` for one picture.
pub fn prepare(alloc: Allocator, mime: []const u8, raw: []const u8, opts: Options) Error!Outcome {
    if (!isInlineMime(mime)) return .{ .failed = .cannot_convert };
    if (std.mem.eql(u8, mime, "image/jpeg")) return try prepareJpeg(alloc, raw, opts);
    if (std.mem.eql(u8, mime, "image/png")) return try preparePng(alloc, raw, opts);
    if (std.mem.eql(u8, mime, "image/gif")) return try prepareGif(alloc, raw, opts);
    // `isInlineMime` lets only the four formats through; the last is WebP.
    return try prepareWebp(alloc, raw, opts);
}

/// A PNG is decoded first, as Pi decodes it (`image-resize-core.js:46`): a file
/// that is not a PNG the reader can read is refused whatever its header says,
/// even if its size would fit. A picture inside every limit goes out as its own
/// bytes; one that is not is scaled into the model's box.
///
/// The size that is measured is the size of the decoded picture, not the one in
/// the header, so a PNG whose header lies about its size is judged as the
/// picture it holds.
fn preparePng(alloc: Allocator, raw: []const u8, opts: Options) Error!Outcome {
    var image = image_decode.decodePng(alloc, raw) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failed = .cannot_resize },
    };
    defer image.deinit(alloc);
    if (fits(image.width, image.height, raw.len, opts)) return try asItIs(alloc, "image/png", raw, image.width, image.height);
    return try resizePicture(alloc, image, opts);
}

/// A JPEG is decoded first, as Pi decodes it (`image-resize-core.js:46`): a
/// file that is not a JPEG the reader can read is refused whatever its header
/// says, even if its size would fit. The picture is then turned the way its EXIF
/// orientation says (:47, `exif-orientation.js`), and it is the turned picture
/// that is measured, so a phone photo that is 4000 wide on disk and 3000 wide
/// when it stands up is judged and scaled as the second one. A JPEG inside every
/// limit goes out as its own bytes (unturned, as Pi sends them); one that is not
/// is scaled into the model's box.
fn prepareJpeg(alloc: Allocator, raw: []const u8, opts: Options) Error!Outcome {
    var image = (try image_jpeg.decodeBytes(alloc, raw)) orelse return .{ .failed = .cannot_resize };
    defer image.deinit(alloc);
    try image_jpeg.orient(alloc, &image, image_jpeg.exifOrientation(raw));
    if (fits(image.width, image.height, raw.len, opts)) return try asItIs(alloc, "image/jpeg", raw, image.width, image.height);
    return try resizePicture(alloc, image, opts);
}

/// A WebP is decoded first, as a JPEG is, and the picture that comes back is
/// what is measured and scaled (`image-resize-core.js:46`): the vendored
/// libwebp reader (`image_webp.zig`) is Pi's `new_from_byteslice` here. A WebP
/// inside every limit goes out as its own bytes (Pi sends the file it was
/// given, not the re-encoded picture); one that is not is fitted into the
/// model's box and the candidates are tried exactly as for any other picture,
/// whatever format it started as. A file libwebp cannot read is refused, never
/// half a picture.
fn prepareWebp(alloc: Allocator, raw: []const u8, opts: Options) Error!Outcome {
    var image = image_webp.decodeRgba(alloc, raw) catch |err| switch (err) {
        // A picture libwebp cannot read is a refusal; the allocator running out
        // is not, and the caller has to see it.
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failed = .cannot_resize },
    };
    defer image.deinit(alloc);
    if (fits(image.width, image.height, raw.len, opts)) return try asItIs(alloc, "image/webp", raw, image.width, image.height);
    return try resizePicture(alloc, image, opts);
}

/// A GIF is decoded first too, for the same reason: Pi hands the file to Photon
/// before it looks at the limits, so a file that is not a GIF the reader can
/// read is refused even when it would fit. stb_image reads the first frame of an
/// animation, which is the frame Pi measures and sends.
///
/// A GIF inside every limit goes out as its own bytes, every frame with it
/// (`mimeType: "image/gif"`, `wasResized: false`); one that is not is scaled
/// into the model's box and encoded as a PNG or a JPEG, as any other picture.
/// GIF has no EXIF orientation to apply.
fn prepareGif(alloc: Allocator, raw: []const u8, opts: Options) Error!Outcome {
    var image = (try image_gif.decodeBytes(alloc, raw)) orelse return .{ .failed = .cannot_resize };
    defer image.deinit(alloc);
    if (fits(image.width, image.height, raw.len, opts)) return try asItIs(alloc, "image/gif", raw, image.width, image.height);
    return try resizePicture(alloc, image, opts);
}

/// `resizeImageInProcess`, the check at `image-resize-core.js:54`: inside every
/// limit, dimensions and encoded size.
fn fits(width: u32, height: u32, len: usize, opts: Options) bool {
    return width <= opts.max_width and height <= opts.max_height and base64Len(len) < opts.max_bytes;
}

/// The file itself, `wasResized: false` (`image-resize-core.js:55-63`).
fn asItIs(alloc: Allocator, mime: []const u8, raw: []const u8, width: u32, height: u32) Error!Outcome {
    return .{ .ok = .{
        .data = try alloc.dupe(u8, raw),
        .mime_type = mime,
        .width = width,
        .height = height,
        .original_width = width,
        .original_height = height,
        .resized = false,
    } };
}

/// The picture scaled into the model's box and encoded again
/// (`image-resize-core.js:65-118`).
fn resizePicture(alloc: Allocator, image: image_decode.Image, opts: Options) Error!Outcome {
    const original_width = image.width;
    const original_height = image.height;

    // The picture fits the box, its shape kept (:66-75).
    var width = original_width;
    var height = original_height;
    if (width > opts.max_width) {
        height = @max(1, scaledEdge(height, opts.max_width, width));
        width = opts.max_width;
    }
    if (height > opts.max_height) {
        width = @max(1, scaledEdge(width, opts.max_height, height));
        height = opts.max_height;
    }

    const steps = qualitySteps(opts.jpeg_quality);
    while (true) {
        const scaled = try image_resample.lanczos3(alloc, image.rgba, image.width, image.height, width, height);
        defer alloc.free(scaled);

        // The candidates, in Pi's order (:79-82): the PNG, then the JPEG at each quality.
        const png = try encodePng(alloc, width, height, scaled);
        if (base64Len(png.len) < opts.max_bytes) return resized(png, "image/png", width, height, original_width, original_height);
        alloc.free(png);
        for (steps.values[0..steps.count]) |quality| {
            // Photon throws when it cannot write the picture, and a throw is a refusal (:120-122).
            const jpeg = (try image_jpeg.encodeJpeg(alloc, width, height, scaled, quality)) orelse
                return .{ .failed = .cannot_resize };
            if (base64Len(jpeg.len) < opts.max_bytes) return resized(jpeg, "image/jpeg", width, height, original_width, original_height);
            alloc.free(jpeg);
        }

        // Still too big: shrink by a quarter and try again, down to one pixel (:107-116).
        if (width == 1 and height == 1) return .{ .failed = .cannot_resize };
        const next_width = if (width == 1) 1 else @max(1, width * 3 / 4);
        const next_height = if (height == 1) 1 else @max(1, height * 3 / 4);
        if (next_width == width and next_height == height) return .{ .failed = .cannot_resize };
        width = next_width;
        height = next_height;
    }
}

/// A picture that went through the resize (`wasResized: true`).
fn resized(data: []u8, mime: []const u8, width: u32, height: u32, original_width: u32, original_height: u32) Outcome {
    return .{ .ok = .{
        .data = data,
        .mime_type = mime,
        .width = width,
        .height = height,
        .original_width = original_width,
        .original_height = original_height,
        .resized = true,
    } };
}

/// The qualities Pi tries for a JPEG candidate, the one of the profile first.
///
/// `image-resize-core.js:89`: `Array.from(new Set([opts.jpegQuality, 85, 70, 55,
/// 40]))`. A quality that is in the list twice is tried once, at the place it
/// comes first.
pub const QualitySteps = struct {
    values: [5]u8 = undefined,
    count: usize = 0,
};

pub fn qualitySteps(quality: u8) QualitySteps {
    var steps = QualitySteps{};
    for ([_]u8{ quality, 85, 70, 55, 40 }) |value| {
        const seen = std.mem.indexOfScalar(u8, steps.values[0..steps.count], value) != null;
        if (!seen) {
            steps.values[steps.count] = value;
            steps.count += 1;
        }
    }
    return steps;
}

/// `Math.round(from * limit / whole)`, the other edge of a picture that is
/// scaled into a box.
fn scaledEdge(from: u32, limit: u32, whole: u32) u32 {
    const value = @as(f64, @floatFromInt(from)) * @as(f64, @floatFromInt(limit)) / @as(f64, @floatFromInt(whole));
    return @intFromFloat(@round(value));
}

/// Pi's `formatDimensionNote`: the note that tells the model how the picture
/// it sees maps onto the picture on disk.
pub fn dimensionNote(alloc: Allocator, original_width: u32, original_height: u32, width: u32, height: u32) Allocator.Error![]u8 {
    var buf: [32]u8 = undefined;
    const factor = toFixed2(@as(f64, @floatFromInt(original_width)) / @as(f64, @floatFromInt(width)), &buf);
    return std.fmt.allocPrint(alloc, "[Image: original {d}x{d}, displayed at {d}x{d}. Multiply coordinates by {s} to map to original image.]", .{
        original_width, original_height, width, height, factor,
    });
}

/// JavaScript's `Number.prototype.toFixed(2)`: two decimals, and a halfway
/// case rounds away from zero.
fn toFixed2(value: f64, buf: []u8) []const u8 {
    const scaled = @round(value * 100);
    const negative = scaled < 0;
    const abs: u64 = @intFromFloat(@abs(scaled));
    return std.fmt.bufPrint(buf, "{s}{d}.{d:0>2}", .{ if (negative) "-" else "", abs / 100, abs % 100 }) catch "0.00";
}

// ── The PNG writer ─────────────────────────────────────────────────────────

const png_signature = [_]u8{ 0x89, 'P', 'N', 'G', 0x0d, 0x0a, 0x1a, 0x0a };

/// The picture as a PNG file: red, green, blue and alpha, eight bits a
/// channel.
///
/// The rows take the PNG filter with the smallest sum of absolute differences
/// (the heuristic libpng uses), and the picture data is a zlib stream: pz's
/// standard library compresses one.
pub fn encodePng(alloc: Allocator, width: u32, height: u32, rgba: []const u8) Error![]u8 {
    const rows = try filterRows(alloc, width, height, rgba);
    defer alloc.free(rows);
    const zlib = try zlibCompress(alloc, rows);
    defer alloc.free(zlib);

    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, &png_signature);

    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], width, .big);
    std.mem.writeInt(u32, ihdr[4..8], height, .big);
    ihdr[8] = 8; // bit depth
    ihdr[9] = 6; // colour type: red, green, blue and alpha
    ihdr[10] = 0; // compression
    ihdr[11] = 0; // filter
    ihdr[12] = 0; // interlace
    try writeChunk(alloc, &out, "IHDR", &ihdr);
    try writeChunk(alloc, &out, "IDAT", zlib);
    try writeChunk(alloc, &out, "IEND", &.{});
    return out.toOwnedSlice(alloc);
}

/// The rows of the picture, each with the filter byte in front of it.
fn filterRows(alloc: Allocator, width: u32, height: u32, rgba: []const u8) Allocator.Error![]u8 {
    const stride = @as(usize, width) * 4;
    const out = try alloc.alloc(u8, (stride + 1) * height);
    errdefer alloc.free(out);
    // The five filters of the PNG specification, side by side.
    const scratch = try alloc.alloc(u8, stride * 5);
    defer alloc.free(scratch);
    var y: usize = 0;
    while (y < height) : (y += 1) {
        const row = rgba[y * stride ..][0..stride];
        const prev: ?[]const u8 = if (y == 0) null else rgba[(y - 1) * stride ..][0..stride];
        var sums = [_]u64{ 0, 0, 0, 0, 0 };
        for (0..stride) |i| {
            const value = row[i];
            const left: u8 = if (i >= 4) row[i - 4] else 0;
            const up: u8 = if (prev) |p| p[i] else 0;
            const up_left: u8 = if (prev) |p| (if (i >= 4) p[i - 4] else 0) else 0;
            const filtered = [5]u8{
                value,
                value -% left,
                value -% up,
                value -% @as(u8, @intCast((@as(u16, left) + @as(u16, up)) / 2)),
                value -% paeth(left, up, up_left),
            };
            for (filtered, 0..) |byte, kind| {
                scratch[kind * stride + i] = byte;
                sums[kind] += @intCast(@abs(@as(i16, @as(i8, @bitCast(byte)))));
            }
        }
        var best: usize = 0;
        for (1..5) |kind| {
            if (sums[kind] < sums[best]) best = kind;
        }
        const at = y * (stride + 1);
        out[at] = @intCast(best);
        @memcpy(out[at + 1 ..][0..stride], scratch[best * stride ..][0..stride]);
    }
    return out;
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

fn writeChunk(alloc: Allocator, out: *std.ArrayList(u8), comptime kind: []const u8, data: []const u8) Allocator.Error!void {
    var len_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_buf, @intCast(data.len), .big);
    try out.appendSlice(alloc, &len_buf);
    try out.appendSlice(alloc, kind);
    try out.appendSlice(alloc, data);
    var crc_buf: [4]u8 = undefined;
    var crc = std.hash.Crc32.init();
    crc.update(kind);
    crc.update(data);
    std.mem.writeInt(u32, &crc_buf, crc.final(), .big);
    try out.appendSlice(alloc, &crc_buf);
}

/// The picture data as a zlib stream (RFC 1950).
///
/// The compressor needs a window to find its matches in; 128 KiB is more than
/// the 32 KiB a deflate stream can address, so the whole picture is in reach.
fn zlibCompress(alloc: Allocator, data: []const u8) Error![]u8 {
    const window = try alloc.alloc(u8, 128 * 1024);
    defer alloc.free(window);
    // A picture usually compresses to a fraction of its size; the first
    // buffer is that fraction, and a picture that does not fit it is
    // compressed again into a bigger one.
    const first = data.len / 2 + 4096;
    if (try compressInto(alloc, data, window, first)) |small| return small;
    return try compressInto(alloc, data, window, data.len + data.len / 16 + 4096) orelse
        return error.WriteFailed;
}

/// The picture data as a zlib stream in a buffer of `room` bytes, or null when
/// the compressed stream does not fit.
fn compressInto(alloc: Allocator, data: []const u8, window: []u8, room: usize) Error!?[]u8 {
    const buffer = try alloc.alloc(u8, room);
    defer alloc.free(buffer);
    var out = std.Io.Writer.fixed(buffer);
    var compressor = std.compress.flate.Compress.init(&out, window, .zlib, .default) catch return null;
    compressor.writer.writeAll(data) catch return null;
    compressor.finish() catch return null;
    return try alloc.dupe(u8, out.buffer[0..out.end]);
}

// ── The tests: a WebP goes through Pi's steps ─────────────────────────────

const testing = std.testing;

/// The WebP files and the pixels Photon decodes from them
/// (`tools/golden/webp-photon.js`).
const webp_fixture = @embedFile("pi_image_webp_golden.json");

fn webpCase(parsed: *const std.json.Parsed(std.json.Value), alloc: Allocator, index: usize, field: []const u8) ![]u8 {
    const obj = parsed.value.object.get("cases").?.array.items[index].object;
    const hex = obj.get(field).?.string;
    const out = try alloc.alloc(u8, hex.len / 2);
    errdefer alloc.free(out);
    _ = try std.fmt.hexToBytes(out, hex);
    return out;
}

// A picture small enough for every limit goes out as its own bytes, the mime
// type and the size the header reports — the `wasResized: false` branch of
// `image-resize-core.js:55-63`.
test "B6-WEBP prepare passes a small WebP through as it is" {
    const alloc = testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, webp_fixture, .{});
    defer parsed.deinit();

    var seen: u32 = 0;
    for ([_]usize{ 0, 1, 2 }) |index| {
        const webp = try webpCase(&parsed, alloc, index, "webp");
        defer alloc.free(webp);

        const outcome = try prepare(alloc, "image/webp", webp, .{});
        try testing.expect(outcome == .ok);
        var prepared = outcome.ok;
        defer prepared.deinit(alloc);

        // Pi hands the file back untouched and keeps its mime type.
        try testing.expectEqualStrings("image/webp", prepared.mime_type);
        try testing.expectEqualSlices(u8, webp, prepared.data);
        try testing.expectEqual(false, prepared.resized);
        const dims = try image_webp.size(webp);
        try testing.expectEqual(dims.width, prepared.width);
        try testing.expectEqual(dims.height, prepared.height);
        try testing.expectEqual(dims.width, prepared.original_width);
        try testing.expectEqual(dims.height, prepared.original_height);
        seen = dims.width * dims.height;
        try testing.expect(seen > 0);
    }
}

// A WebP over the byte limit is decoded and scaled into the model's box, and
// the answer is the same as the one the same picture written as a PNG gets:
// Pi picks the candidates by their size, not by the format of the file it
// started from (`image-resize-core.js:65-118`).
test "B6-WEBP prepare resizes a WebP over the limit like the same picture as a PNG" {
    const alloc = testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, webp_fixture, .{});
    defer parsed.deinit();

    // The 40 by 10 case: lossless, so libwebp gives Photon's exact pixels and
    // the PNG made from them is the same picture.
    const webp = try webpCase(&parsed, alloc, 2, "webp");
    defer alloc.free(webp);
    var picture = try image_webp.decodeRgba(alloc, webp);
    defer picture.deinit(alloc);
    const png = try encodePng(alloc, picture.width, picture.height, picture.rgba);
    defer alloc.free(png);
    try testing.expectEqual(@as(u32, 40), picture.width);
    try testing.expectEqual(@as(u32, 10), picture.height);

    // A budget neither input fits in, so both have to be resized.
    const opts = Options{ .max_bytes = 700 };
    try testing.expect(base64Len(webp.len) >= opts.max_bytes);
    try testing.expect(base64Len(png.len) >= opts.max_bytes);

    const from_webp = try prepare(alloc, "image/webp", webp, opts);
    try testing.expect(from_webp == .ok);
    var prepared_webp = from_webp.ok;
    defer prepared_webp.deinit(alloc);

    const from_png = try prepare(alloc, "image/png", png, opts);
    try testing.expect(from_png == .ok);
    var prepared_png = from_png.ok;
    defer prepared_png.deinit(alloc);

    // The same target size, the same candidate, the same bytes.
    try testing.expect(prepared_webp.resized);
    try testing.expect(prepared_png.resized);
    try testing.expectEqual(@as(u32, 40), prepared_webp.original_width);
    try testing.expectEqual(@as(u32, 10), prepared_webp.original_height);
    try testing.expectEqual(prepared_png.width, prepared_webp.width);
    try testing.expectEqual(prepared_png.height, prepared_webp.height);
    try testing.expectEqualStrings(prepared_png.mime_type, prepared_webp.mime_type);
    try testing.expectEqualSlices(u8, prepared_png.data, prepared_webp.data);
    // And it is smaller than the picture it came from, and inside the budget.
    try testing.expect(prepared_webp.width < 40 or prepared_webp.height < 10);
    try testing.expect(base64Len(prepared_webp.data.len) < opts.max_bytes);
}

// A WebP the decoder cannot read is refused, whatever its header says: Pi
// decodes first (`image-resize-core.js:46`) and turns the throw into a
// refusal.
test "B6-WEBP prepare refuses a WebP it cannot decode" {
    const alloc = testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, webp_fixture, .{});
    defer parsed.deinit();
    const webp = try webpCase(&parsed, alloc, 0, "webp");
    defer alloc.free(webp);

    // A file cut in half: the header still says 7 by 5.
    const outcome = try prepare(alloc, "image/webp", webp[0 .. webp.len / 2], .{});
    try testing.expect(outcome == .failed);
    try testing.expectEqual(Failure.cannot_resize, outcome.failed);

    const empty = try prepare(alloc, "image/webp", "", .{});
    try testing.expect(empty == .failed);
    try testing.expectEqual(Failure.cannot_resize, empty.failed);
}
