//! The Lanczos3 picture resize, byte for byte the one Pi applies.
//!
//! Pi's `utils/image-resize-core.js` scales a picture with Photon
//! (`@silvia-odwyer/photon-node` 0.3.4), a WebAssembly build of the Rust crate
//! photon-rs, which hands the work to the Rust `image` crate's
//! `imageops::resize(.., FilterType::Lanczos3)` (0.24, `imageops::sample`). This
//! file is that algorithm, in f32 as it runs there:
//!
//!  * the picture is sampled twice: a VERTICAL pass (height `h` to `nh`) whose
//!    result is an f32 RGBA buffer of `w` x `nh` values in 0..255, unrounded and
//!    unclamped, then a HORIZONTAL pass (`w` to `nw`) that clamps each channel to
//!    [0, 255] and rounds it half away from zero into the RGBA8 answer;
//!  * the same size copies the picture unchanged;
//!  * per pass, a source of `L` samples and a target of `N`: `ratio = L / N`,
//!    `sratio = max(ratio, 1)`, `src_support = 3 * sratio`; the output index `o`
//!    is at `input = (o + 0.5) * ratio`, its taps run from
//!    `clamp(floor(input - src_support), 0, L - 1)` to
//!    `clamp(ceil(input + src_support), left + 1, L)` and the tap `i` weighs
//!    `lanczos3((i - (input - 0.5)) / sratio)`, normalised by the sum of the
//!    weights; every channel (alpha too, without premultiplication) is the
//!    weighted sum of the taps.
//!
//! The fixture `tools/pi_image_lanczos3_golden.json` holds six cases made by
//! Pi's own Photon (`tools/golden/lanczos3-photon.js`); the tests below compare
//! every byte of all six, and they are what fixes the arithmetic: f32 taps and
//! f32 accumulation in that order, f32 `sin` in the kernel, and the clamp and
//! round only at the end of the horizontal pass.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// The support of the Lanczos3 kernel, `FilterType::Lanczos3`'s `support`
/// (`image` 0.24 `imageops::sample::resize`).
const kernel_support: f32 = 3.0;

/// `std::f32::consts::PI` as the Rust crate sees it.
const pi: f32 = @floatCast(std.math.pi);

/// `sinc(t)`: 1 at 0, else `sin(pi * t) / (pi * t)`, all in f32 (`image`'s
/// `lanczos3` kernel of 0.24).
fn sinc(t: f32) f32 {
    if (t == 0.0) return 1.0;
    const a = t * pi;
    return @sin(a) / a;
}

/// `lanczos3(x)`, the kernel of `FilterType::Lanczos3`: `sinc(x) * sinc(x / 3)`
/// inside `|x| < 3`, and 0 outside it.
fn lanczos3Kernel(x: f32) f32 {
    if (@abs(x) < 3.0) return sinc(x) * sinc(x / 3.0);
    return 0.0;
}

/// One output sample of a pass: the first source index it reads (`left`) and
/// the weights of the taps from there on. `weights` is a slice of the caller's
/// scratch: `right - left` entries, normalised so they sum to 1.
const Taps = struct {
    left: usize,
    weights: []f32,
};

/// The taps of output index `o` for a pass that turns `src_len` samples into
/// `dst_len`, written into `scratch` (which must hold `src_len` entries).
fn taps(scratch: []f32, src_len: usize, dst_len: usize, o: usize) Taps {
    std.debug.assert(scratch.len >= src_len);
    const ratio = @as(f32, @floatFromInt(src_len)) / @as(f32, @floatFromInt(dst_len));
    const sratio = @max(ratio, 1.0);
    const src_support = kernel_support * sratio;

    const input = (@as(f32, @floatFromInt(o)) + 0.5) * ratio;

    const low: i64 = @intFromFloat(@floor(input - src_support));
    const left: usize = @intCast(std.math.clamp(low, 0, @as(i64, @intCast(src_len)) - 1));
    const high: i64 = @intFromFloat(@ceil(input + src_support));
    const right: usize = @intCast(std.math.clamp(high, @as(i64, @intCast(left)) + 1, @as(i64, @intCast(src_len))));

    // The kernel is centred on the pixel centre, so the sample positions are
    // off by half a pixel (`inputy = inputy - 0.5` in `image`).
    const centre = input - 0.5;

    var sum: f32 = 0.0;
    var i = left;
    while (i < right) : (i += 1) {
        const w = lanczos3Kernel((@as(f32, @floatFromInt(i)) - centre) / sratio);
        scratch[i - left] = w;
        sum += w;
    }
    const weights = scratch[0 .. right - left];
    for (weights) |*w| w.* /= sum;
    return .{ .left = left, .weights = weights };
}

/// The picture `src` (`w` x `h` RGBA8) resized to `nw` x `nh` RGBA8, with
/// Photon's Lanczos3: the vertical pass first into an f32 buffer, then the
/// horizontal pass, which clamps and rounds. The sizes must agree with `src`.
pub fn lanczos3(alloc: Allocator, src: []const u8, w: u32, h: u32, nw: u32, nh: u32) Allocator.Error![]u8 {
    const sw: usize = w;
    const sh: usize = h;
    const dw: usize = nw;
    const dh: usize = nh;
    std.debug.assert(sw > 0 and sh > 0 and dw > 0 and dh > 0);
    std.debug.assert(src.len == sw * sh * 4);

    // Photon hands the same size to the copier: the picture is unchanged.
    if (dw == sw and dh == sh) return alloc.dupe(u8, src);

    // The vertical pass, `h` -> `dh`, at `sw` columns; the values stay f32 and
    // unclamped, as `vertical_sample` leaves them.
    const tall = try alloc.alloc(f32, sw * dh * 4);
    defer alloc.free(tall);
    const scratch = try alloc.alloc(f32, @max(sw, sh));
    defer alloc.free(scratch);

    var oy: usize = 0;
    while (oy < dh) : (oy += 1) {
        const t = taps(scratch, sh, dh, oy);
        var x: usize = 0;
        while (x < sw) : (x += 1) {
            var acc = [_]f32{ 0.0, 0.0, 0.0, 0.0 };
            for (t.weights, 0..) |weight, k| {
                const at = ((t.left + k) * sw + x) * 4;
                inline for (0..4) |c| acc[c] += @as(f32, @floatFromInt(src[at + c])) * weight;
            }
            const dst = (oy * sw + x) * 4;
            inline for (0..4) |c| tall[dst + c] = acc[c];
        }
    }

    // The horizontal pass, `sw` -> `dw`: here the channels are clamped to
    // [0, 255] and rounded half away from zero.
    const out = try alloc.alloc(u8, dw * dh * 4);
    errdefer alloc.free(out);
    oy = 0;
    while (oy < dh) : (oy += 1) {
        var ox: usize = 0;
        while (ox < dw) : (ox += 1) {
            const t = taps(scratch, sw, dw, ox);
            var acc = [_]f32{ 0.0, 0.0, 0.0, 0.0 };
            for (t.weights, 0..) |weight, k| {
                const at = (oy * sw + t.left + k) * 4;
                inline for (0..4) |c| acc[c] += tall[at + c] * weight;
            }
            const dst = (oy * dw + ox) * 4;
            inline for (0..4) |c| {
                const clamped = std.math.clamp(acc[c], 0.0, 255.0);
                out[dst + c] = @intFromFloat(@round(clamped));
            }
        }
    }
    return out;
}

// --- the Photon fixture ---------------------------------------------------

const testing = std.testing;

/// Pi's Photon 0.3.4 output for six pictures, from
/// `tools/golden/lanczos3-photon.js`.
const fixture = @embedFile("tools/pi_image_lanczos3_golden.json");

/// One case of the fixture, with its hex decoded.
const Case = struct {
    w: u32,
    h: u32,
    nw: u32,
    nh: u32,
    src: []u8,
    out: []u8,

    fn deinit(self: *Case, alloc: Allocator) void {
        alloc.free(self.src);
        alloc.free(self.out);
    }
};

/// The fixtures of the case at `index`, and the version of Photon that made
/// them.
fn loadCase(parsed: *const std.json.Parsed(std.json.Value), alloc: Allocator, index: usize) !Case {
    const cases = parsed.value.object.get("cases").?.array.items;
    const obj = cases[index].object;
    var case = Case{
        .w = @intCast(obj.get("w").?.integer),
        .h = @intCast(obj.get("h").?.integer),
        .nw = @intCast(obj.get("nw").?.integer),
        .nh = @intCast(obj.get("nh").?.integer),
        .src = undefined,
        .out = undefined,
    };
    const src_hex = obj.get("src").?.string;
    const out_hex = obj.get("out").?.string;
    case.src = try alloc.alloc(u8, src_hex.len / 2);
    errdefer alloc.free(case.src);
    case.out = try alloc.alloc(u8, out_hex.len / 2);
    errdefer alloc.free(case.out);
    _ = try std.fmt.hexToBytes(case.src, src_hex);
    _ = try std.fmt.hexToBytes(case.out, out_hex);
    return case;
}

fn parseFixture(alloc: Allocator) !std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, alloc, fixture, .{});
}

/// Resize the fixture's case `index` and compare every byte of the answer with
/// Photon's. The first byte that differs is named by pixel, channel and value.
fn checkCase(alloc: Allocator, index: usize) !void {
    var parsed = try parseFixture(alloc);
    defer parsed.deinit();
    var case = try loadCase(&parsed, alloc, index);
    defer case.deinit(alloc);

    const got = try lanczos3(alloc, case.src, case.w, case.h, case.nw, case.nh);
    defer alloc.free(got);

    try testing.expectEqual(case.out.len, got.len);
    for (case.out, got, 0..) |want, have, at| {
        if (want == have) continue;
        const pixel = at / 4;
        std.debug.print(
            "B6-LANCZOS {d}x{d} -> {d}x{d}: pixel ({d},{d}) channel {c}: Photon {d}, pz {d}\n",
            .{ case.w, case.h, case.nw, case.nh, pixel % case.nw, pixel / case.nw, "RGBA"[at % 4], want, have },
        );
        return error.Lanczos3DiffersFromPhoton;
    }
}

test "B6-LANCZOS the fixture is Photon 0.3.4's" {
    var parsed = try parseFixture(testing.allocator);
    defer parsed.deinit();
    try testing.expectEqualStrings("0.3.4", parsed.value.object.get("photon_node").?.string);
    try testing.expectEqual(@as(usize, 6), parsed.value.object.get("cases").?.array.items.len);
}

test "B6-LANCZOS 16x16 to 6x6" {
    try checkCase(testing.allocator, 0);
}

test "B6-LANCZOS 7x5 to 3x2" {
    try checkCase(testing.allocator, 1);
}

test "B6-LANCZOS 40x10 to 13x4" {
    try checkCase(testing.allocator, 2);
}

test "B6-LANCZOS 9x31 to 4x11" {
    try checkCase(testing.allocator, 3);
}

test "B6-LANCZOS 64x48 to 20x15" {
    try checkCase(testing.allocator, 4);
}

test "B6-LANCZOS 5x5 to 4x4" {
    try checkCase(testing.allocator, 5);
}

test "B6-LANCZOS the same size is the picture unchanged" {
    const alloc = testing.allocator;
    const src = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 250, 251, 252, 253 };
    const got = try lanczos3(alloc, &src, 3, 1, 3, 1);
    defer alloc.free(got);
    try testing.expectEqualSlices(u8, &src, got);
}

test "B6-LANCZOS a 1x1 target is one colour" {
    const alloc = testing.allocator;
    // A solid picture stays solid: every tap is the same value, so the
    // normalised weights leave it where it was.
    var src: [7 * 5 * 4]u8 = undefined;
    for (0..7 * 5) |i| {
        src[i * 4 + 0] = 17;
        src[i * 4 + 1] = 34;
        src[i * 4 + 2] = 51;
        src[i * 4 + 3] = 68;
    }
    const got = try lanczos3(alloc, &src, 7, 5, 1, 1);
    defer alloc.free(got);
    try testing.expectEqualSlices(u8, &[_]u8{ 17, 34, 51, 68 }, got);

    // A picture of two halves lands between them, and keeps its four channels.
    for (0..7 * 5) |i| {
        const left = (i % 7) < 3;
        src[i * 4 + 0] = if (left) 0 else 255;
        src[i * 4 + 1] = if (left) 0 else 255;
        src[i * 4 + 2] = if (left) 0 else 255;
        src[i * 4 + 3] = 255;
    }
    const mixed = try lanczos3(alloc, &src, 7, 5, 1, 1);
    defer alloc.free(mixed);
    try testing.expectEqual(@as(usize, 4), mixed.len);
    try testing.expect(mixed[0] > 0 and mixed[0] < 255);
    try testing.expectEqual(@as(u8, 255), mixed[3]);
}
