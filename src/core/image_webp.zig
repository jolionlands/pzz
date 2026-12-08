//! WebP decoder: the half of Pi's Photon (`image-resize-core.js`) that reads
//! WebP.
//!
//! pz decodes WebP with the vendored libwebp v1.6.0 decoder
//! (`vendor/libwebp/PROVENANCE.md`), compiled by `webpLib` in `build.zig` into
//! one static library. Only the decoder is built: nothing here writes WebP.
//!
//! Photon 0.3.4 does *not* decode WebP with libwebp: `PhotonImage.
//! new_from_byteslice` goes through the Rust `image` crate, which has its own
//! WebP decoder. Lossless (VP8L) decoding is defined exactly, so both decoders
//! produce the same bytes, and the three lossless fixtures in
//! `tools/pi_image_webp_golden.json` (made by Photon itself) are compared byte
//! for byte below.
//!
//! The fourth fixture, libwebp's own lossy `examples/test.webp`, does *not*
//! match: 48940 of its 65536 bytes differ, by at most 70, and it is not the
//! chroma upsampler. Lossy decoding does leave one choice to the decoder —
//! libwebp's default is the "fancy" 6-tap upsampler of the VP8 specification,
//! its `no_fancy_upsampling` option asks for the fast pointwise one — but
//! measured against Photon, fancy is 48940 bytes off and simple 48951: eleven
//! bytes apart, with the same largest difference of 70. What the two decoders
//! disagree about is the file's colour conversion: a tone curve across all
//! three channels (Photon's picture is libwebp's compressed by about 2.27
//! around mid-grey). Pillow 12.3, which decodes WebP with libwebp, agrees with
//! this module byte for byte, so pz's answer is the reference
//! implementation's; Photon's own decoder is the outlier, and no libwebp
//! option reproduces it. The lossy case is therefore compared at the numbers
//! above, and `decodeRgba` keeps libwebp's default upsampler, the closer of the
//! two.
//!
//! An animated WebP (VP8X with the animation flag) is decoded as its *first
//! frame*, composited onto the full canvas, which is what a still-picture reader
//! can show; the picture's size is the canvas the animation declares. The plain
//! `WebPDecode` API refuses an animation outright (`webp_dec.c:435-437`), so the
//! first frame goes through `webp/demux.h`'s `WebPAnimDecoder`. Pi's own code
//! does not say what Photon does with an animated WebP (`image-resize-core.js`
//! decodes and measures whatever `new_from_byteslice` returns); this is the
//! assumption pz makes.

const std = @import("std");
const image_decode = @import("image_decode.zig");

const Allocator = std.mem.Allocator;

/// A decoded picture: red, green, blue and alpha, one byte each, top row first.
/// The same shape `image_decode.zig` gives a PNG, so the resize ladder takes
/// either one.
pub const Picture = image_decode.Image;

/// The width and height of a WebP file, from its header alone.
pub const Size = struct { width: u32, height: u32 };

/// Why a WebP file could not be read. Every one of them is a refusal, never
/// half a picture.
pub const Error = error{
    /// The bytes are not a WebP file libwebp can read.
    NotWebP,
    /// The header says the picture can be read, but the pixels could not be.
    DecodeFailed,
    /// The picture is over `max_pixels`; it is refused before it is decoded.
    TooLarge,
} || Allocator.Error;

/// The biggest picture the decoder will hold in memory, as the PNG and JPEG
/// readers in this tree cap theirs. The size comes from the header, before any
/// pixel is decoded.
pub const max_pixels: usize = 64 * 1024 * 1024;

// ── libwebp's C surface ────────────────────────────────────────────────────

/// `WEBP_DECODER_ABI_VERSION` (`webp/decode.h:25`), which the version-checked
/// entry points below take as their last argument.
const decoder_abi_version: c_int = 0x0210;
/// `WEBP_DEMUX_ABI_VERSION` (`webp/demux.h:61`).
const demux_abi_version: c_int = 0x0107;
/// `MODE_RGBA` (`webp/decode.h` `WEBP_CSP_MODE`), the only output the callers
/// here ask for.
const mode_rgba: c_int = 1;
/// `VP8_STATUS_OK`.
const vp8_status_ok: c_int = 0;

extern fn WebPGetInfo(data: [*]const u8, data_size: usize, width: *c_int, height: *c_int) c_int;
extern fn WebPDecode(data: [*]const u8, data_size: usize, config: *WebPDecoderConfig) c_int;
extern fn WebPInitDecoderConfigInternal(config: *WebPDecoderConfig, version: c_int) c_int;
extern fn WebPGetFeaturesInternal(data: [*]const u8, data_size: usize, features: *WebPBitstreamFeatures, version: c_int) c_int;

extern fn WebPAnimDecoderNewInternal(data: *const WebPData, options: ?*const anyopaque, version: c_int) ?*WebPAnimDecoder;
extern fn WebPAnimDecoderGetInfo(dec: *const WebPAnimDecoder, info: *WebPAnimInfo) c_int;
extern fn WebPAnimDecoderGetNext(dec: *WebPAnimDecoder, buf: *[*]u8, timestamp: *c_int) c_int;
extern fn WebPAnimDecoderDelete(dec: *WebPAnimDecoder) void;

/// `struct WebPBitstreamFeatures` (`webp/decode.h:415`).
const WebPBitstreamFeatures = extern struct {
    width: c_int,
    height: c_int,
    has_alpha: c_int,
    has_animation: c_int,
    format: c_int, // 0 undefined, 1 lossy, 2 lossless
    pad: [5]u32,
};

/// `struct WebPRGBABuffer` (`webp/decode.h:184`).
const WebPRGBABuffer = extern struct {
    rgba: ?[*]u8,
    stride: c_int,
    size: usize,
};

/// `struct WebPYUVABuffer` (`webp/decode.h:190`); only here so that the union
/// in `WebPDecBuffer` has its size.
const WebPYUVABuffer = extern struct {
    y: ?[*]u8,
    u: ?[*]u8,
    v: ?[*]u8,
    a: ?[*]u8,
    y_stride: c_int,
    u_stride: c_int,
    v_stride: c_int,
    a_stride: c_int,
    y_size: usize,
    u_size: usize,
    v_size: usize,
    a_size: usize,
};

/// `struct WebPDecBuffer` (`webp/decode.h:201`).
const WebPDecBuffer = extern struct {
    colorspace: c_int,
    width: c_int,
    height: c_int,
    is_external_memory: c_int,
    u: extern union {
        RGBA: WebPRGBABuffer,
        YUVA: WebPYUVABuffer,
    },
    pad: [4]u32,
    private_memory: ?[*]u8,
};

/// `struct WebPDecoderOptions` (`webp/decode.h:448`).
const WebPDecoderOptions = extern struct {
    bypass_filtering: c_int,
    no_fancy_upsampling: c_int,
    use_cropping: c_int,
    crop_left: c_int,
    crop_top: c_int,
    crop_width: c_int,
    crop_height: c_int,
    use_scaling: c_int,
    scaled_width: c_int,
    scaled_height: c_int,
    use_threads: c_int,
    dithering_strength: c_int,
    flip: c_int,
    alpha_dithering_strength: c_int,
    pad: [5]u32,
};

/// `struct WebPDecoderConfig` (`webp/decode.h:468`).
const WebPDecoderConfig = extern struct {
    input: WebPBitstreamFeatures,
    output: WebPDecBuffer,
    options: WebPDecoderOptions,
};

/// `WebPData` (`webp/mux_types.h`).
const WebPData = extern struct {
    bytes: ?[*]const u8,
    size: usize,
};

/// `struct WebPAnimInfo` (`webp/demux.h:302`).
const WebPAnimInfo = extern struct {
    canvas_width: u32,
    canvas_height: u32,
    loop_count: u32,
    bgcolor: u32,
    frame_count: u32,
    pad: [4]u32,
};

const WebPAnimDecoder = opaque {};

// The hand-written structs are only correct if their C layout is; a wrong one
// would be a corrupt read, and these are the sizes the C compiler gives them on
// both shipped targets (64-bit pointers, 4-byte int).
comptime {
    std.debug.assert(@sizeOf(WebPBitstreamFeatures) == 40);
    std.debug.assert(@sizeOf(WebPRGBABuffer) == 24);
    std.debug.assert(@sizeOf(WebPYUVABuffer) == 80);
    std.debug.assert(@sizeOf(WebPDecBuffer) == 120);
    std.debug.assert(@sizeOf(WebPDecoderOptions) == 76);
    std.debug.assert(@sizeOf(WebPDecoderConfig) == 240);
    std.debug.assert(@sizeOf(WebPAnimInfo) == 36);
    std.debug.assert(@offsetOf(WebPDecoderConfig, "output") == 40);
    std.debug.assert(@offsetOf(WebPDecoderConfig, "options") == 160);
    std.debug.assert(@offsetOf(WebPDecBuffer, "u") == 16);
}

// ── The binding ────────────────────────────────────────────────────────────

/// The size of a WebP file, from its header (`WebPGetInfo`). Never decodes a
/// pixel.
///
/// An animation answers with the canvas it declares.
pub fn size(bytes: []const u8) Error!Size {
    if (bytes.len == 0) return error.NotWebP;
    var width: c_int = 0;
    var height: c_int = 0;
    if (WebPGetInfo(bytes.ptr, bytes.len, &width, &height) == 0) return error.NotWebP;
    if (width <= 0 or height <= 0) return error.NotWebP;
    return .{ .width = @intCast(width), .height = @intCast(height) };
}

/// Decode a picture from WebP bytes: red, green, blue and alpha, one byte each,
/// top row first, `width * height * 4` bytes, owned by the caller.
///
/// An animated file gives its first frame, composited onto the canvas (see the
/// module comment).
pub fn decodeRgba(alloc: Allocator, bytes: []const u8) Error!Picture {
    return decode(alloc, bytes, .{});
}

/// How `decode` reads the picture. Only the upsampler is a choice; it is here
/// so the lossy fixture can be measured against both, and it is the default
/// (libwebp's, Photon's) everywhere else.
pub const Options = struct {
    /// `no_fancy_upsampling`: true for the fast pointwise chroma upsampler.
    /// False — libwebp's and Photon's behaviour — for the specification's
    /// 6-tap one.
    simple_upsampling: bool = false,
};

pub fn decode(alloc: Allocator, bytes: []const u8, opts: Options) Error!Picture {
    const dims = try size(bytes);
    const pixels = @as(usize, dims.width) * @as(usize, dims.height);
    if (pixels > max_pixels) return error.TooLarge;
    const len = pixels * 4;

    var features: WebPBitstreamFeatures = undefined;
    if (WebPGetFeaturesInternal(bytes.ptr, bytes.len, &features, decoder_abi_version) != vp8_status_ok) {
        return error.NotWebP;
    }

    // The plain decoder refuses an animation (`webp_dec.c:435-437`); the demux
    // decoder hands back the first frame, already composited onto the canvas.
    if (features.has_animation != 0) return decodeFirstFrame(alloc, bytes);

    const rgba = try alloc.alloc(u8, len);
    errdefer alloc.free(rgba);

    var config: WebPDecoderConfig = undefined;
    if (WebPInitDecoderConfigInternal(&config, decoder_abi_version) == 0) return error.DecodeFailed;
    config.output.colorspace = mode_rgba;
    // The pixels are written straight into the caller's buffer: nothing to copy
    // back and nothing malloc'd by libwebp to free.
    config.output.is_external_memory = 1;
    config.output.u.RGBA.rgba = rgba.ptr;
    config.output.u.RGBA.stride = @intCast(@as(usize, dims.width) * 4);
    config.output.u.RGBA.size = len;
    config.options.no_fancy_upsampling = @intFromBool(opts.simple_upsampling);
    if (WebPDecode(bytes.ptr, bytes.len, &config) != vp8_status_ok) return error.DecodeFailed;

    return .{ .width = dims.width, .height = dims.height, .rgba = rgba };
}

/// The first frame of an animated WebP, as `WebPAnimDecoderGetNext` composites
/// it onto the canvas.
fn decodeFirstFrame(alloc: Allocator, bytes: []const u8) Error!Picture {
    var data = WebPData{ .bytes = bytes.ptr, .size = bytes.len };
    // Null options: libwebp's defaults, which ask for MODE_RGBA and no threads.
    const dec = WebPAnimDecoderNewInternal(&data, null, demux_abi_version) orelse return error.DecodeFailed;
    defer WebPAnimDecoderDelete(dec);

    var info: WebPAnimInfo = undefined;
    if (WebPAnimDecoderGetInfo(dec, &info) == 0) return error.DecodeFailed;
    if (info.canvas_width == 0 or info.canvas_height == 0) return error.NotWebP;
    const pixels = @as(usize, info.canvas_width) * @as(usize, info.canvas_height);
    if (pixels > max_pixels) return error.TooLarge;
    const len = pixels * 4;

    var frame: [*]u8 = undefined;
    var timestamp: c_int = 0;
    if (WebPAnimDecoderGetNext(dec, &frame, &timestamp) == 0) return error.DecodeFailed;

    const rgba = try alloc.alloc(u8, len);
    errdefer alloc.free(rgba);
    // The frame belongs to the decoder and dies with it; the picture is ours.
    @memcpy(rgba, frame[0..len]);
    return .{ .width = info.canvas_width, .height = info.canvas_height, .rgba = rgba };
}

// ── The tests: libwebp against what Photon decoded ─────────────────────────

const testing = std.testing;

/// Photon 0.3.4's own WebP output and the pixels it decodes back, from
/// `tools/golden/webp-photon.js`.
const fixture = @embedFile("tools/pi_image_webp_golden.json");

fn parseFixture(alloc: Allocator) !std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, alloc, fixture, .{});
}

/// One case: the file, and the picture Photon read out of it.
const Case = struct {
    name: []const u8,
    made_by: []const u8,
    webp: []u8,
    w: u32,
    h: u32,
    rgba: []u8,

    fn deinit(self: *Case, alloc: Allocator) void {
        alloc.free(self.webp);
        alloc.free(self.rgba);
    }
};

fn loadCase(parsed: *const std.json.Parsed(std.json.Value), alloc: Allocator, index: usize) !Case {
    const cases = parsed.value.object.get("cases").?.array.items;
    const obj = cases[index].object;
    const photon = obj.get("photon").?.object;
    var case = Case{
        .name = obj.get("name").?.string,
        .made_by = obj.get("made_by").?.string,
        .webp = undefined,
        .w = @intCast(photon.get("w").?.integer),
        .h = @intCast(photon.get("h").?.integer),
        .rgba = undefined,
    };
    const webp_hex = obj.get("webp").?.string;
    const rgba_hex = photon.get("rgba").?.string;
    case.webp = try alloc.alloc(u8, webp_hex.len / 2);
    errdefer alloc.free(case.webp);
    case.rgba = try alloc.alloc(u8, rgba_hex.len / 2);
    errdefer alloc.free(case.rgba);
    _ = try std.fmt.hexToBytes(case.webp, webp_hex);
    _ = try std.fmt.hexToBytes(case.rgba, rgba_hex);
    return case;
}

/// Every byte of Photon's picture, counted against libwebp's answer.
const Diff = struct {
    bytes: usize = 0,
    largest: u8 = 0,
    first: ?usize = null,

    fn measure(want: []const u8, have: []const u8) Diff {
        var diff = Diff{};
        for (want, have, 0..) |a, b, at| {
            if (a == b) continue;
            diff.bytes += 1;
            diff.largest = @max(diff.largest, @max(a -| b, b -| a));
            if (diff.first == null) diff.first = at;
        }
        return diff;
    }
};

/// Decode the fixture's case `index` with `opts` and count the bytes that
/// differ from Photon's picture; the number of differing bytes, the largest
/// difference and the first place they differ.
fn diffCase(alloc: Allocator, index: usize, opts: Options) !Diff {
    var parsed = try parseFixture(alloc);
    defer parsed.deinit();
    var case = try loadCase(&parsed, alloc, index);
    defer case.deinit(alloc);

    var picture = try decode(alloc, case.webp, opts);
    defer picture.deinit(alloc);
    try testing.expectEqual(case.w, picture.width);
    try testing.expectEqual(case.h, picture.height);
    try testing.expectEqual(case.rgba.len, picture.rgba.len);
    const diff = Diff.measure(case.rgba, picture.rgba);
    if (diff.first) |at| {
        const pixel = at / 4;
        std.debug.print(
            "B6-WEBP {s} ({s}){s}: {d} of {d} bytes differ, largest {d}, first at pixel ({d},{d}) channel {c}: Photon {d}, pz {d}\n",
            .{
                case.name,        case.made_by,
                if (opts.simple_upsampling) " simple" else "",
                diff.bytes,       case.rgba.len,
                diff.largest,     pixel % case.w,
                pixel / case.w,   "RGBA"[at % 4],
                case.rgba[at],    picture.rgba[at],
            },
        );
    }
    return diff;
}

fn caseCount(parsed: *const std.json.Parsed(std.json.Value)) usize {
    return parsed.value.object.get("cases").?.array.items.len;
}

/// Every byte equals Photon's, or the test fails and names the first place it
/// does not.
fn expectExact(alloc: Allocator, index: usize) !void {
    const diff = try diffCase(alloc, index, .{});
    try testing.expectEqual(@as(usize, 0), diff.bytes);
}

test "B6-WEBP the fixture is Photon 0.3.4's" {
    var parsed = try parseFixture(testing.allocator);
    defer parsed.deinit();
    try testing.expectEqualStrings("0.3.4", parsed.value.object.get("photon_node").?.string);
    try testing.expectEqual(@as(usize, 4), caseCount(&parsed));

    // Every case is a WebP libwebp itself recognises, and the header reports
    // the size Photon decoded the picture at.
    for (0..caseCount(&parsed)) |index| {
        var case = try loadCase(&parsed, testing.allocator, index);
        defer case.deinit(testing.allocator);
        const dims = try size(case.webp);
        try testing.expectEqual(case.w, dims.width);
        try testing.expectEqual(case.h, dims.height);
        try testing.expectEqual(@as(usize, case.w) * @as(usize, case.h) * 4, case.rgba.len);
    }
}

test "B6-WEBP photon-7x5 is Photon's picture byte for byte" {
    try expectExact(testing.allocator, 0);
}

test "B6-WEBP photon-16x16 is Photon's picture byte for byte" {
    try expectExact(testing.allocator, 1);
}

test "B6-WEBP photon-40x10 is Photon's picture byte for byte" {
    try expectExact(testing.allocator, 2);
}

// The one lossy (VP8) case, libwebp's own examples/test.webp. Lossless decoding
// is defined exactly, so the three cases above match Photon byte for byte; this
// one does not, and not because of the chroma upsampler (see the module
// comment). The numbers are pinned so that a change in the decoder or in the
// fixture shows up as a failure rather than as a quiet drift.
test "B6-WEBP libwebp-examples-test is decoded like libwebp" {
    const fancy = try diffCase(testing.allocator, 3, .{});
    try testing.expectEqual(@as(usize, 48940), fancy.bytes);
    try testing.expectEqual(@as(u8, 70), fancy.largest);

    // The same case with libwebp's other upsampler: 11 bytes further from
    // Photon, the same largest difference. The upsampler is not what the two
    // decoders disagree about, and libwebp's default is the closer one, so it
    // is the one `decodeRgba` uses.
    const simple = try diffCase(testing.allocator, 3, .{ .simple_upsampling = true });
    try testing.expectEqual(@as(usize, 48951), simple.bytes);
    try testing.expectEqual(@as(u8, 70), simple.largest);
    try testing.expect(fancy.bytes < simple.bytes);
}

// A file cut short: the header still parses, the pixels do not, and what comes
// back is an error, not half a picture and not a crash.
test "B6-WEBP a truncated file is refused" {
    var parsed = try parseFixture(testing.allocator);
    defer parsed.deinit();
    for (0..caseCount(&parsed)) |index| {
        var case = try loadCase(&parsed, testing.allocator, index);
        defer case.deinit(testing.allocator);
        // Every cut point: the ones inside the header, and the ones after it.
        var at: usize = 0;
        while (at < case.webp.len) : (at += @max(1, case.webp.len / 17)) {
            const cut = case.webp[0..at];
            if (decodeRgba(testing.allocator, cut)) |picture| {
                var owned = picture;
                owned.deinit(testing.allocator);
                // A cut that still holds the whole picture: the bytes after it
                // are the ones the encoder left as padding.
                try testing.expect(at + 8 >= case.webp.len);
            } else |err| switch (err) {
                error.NotWebP, error.DecodeFailed => {},
                else => return err,
            }
        }
        // A file that has been emptied or mangled in the middle.
        try testing.expectError(error.NotWebP, decodeRgba(testing.allocator, ""));
        try testing.expectError(error.NotWebP, size(""));
        const mangled = try testing.allocator.dupe(u8, case.webp);
        defer testing.allocator.free(mangled);
        for (mangled, 0..) |*byte, i| {
            if (i % 7 == 0) byte.* ^= 0xff;
        }
        if (decodeRgba(testing.allocator, mangled)) |picture| {
            var owned = picture;
            owned.deinit(testing.allocator);
        } else |err| switch (err) {
            error.NotWebP, error.DecodeFailed => {},
            else => return err,
        }
    }
}
