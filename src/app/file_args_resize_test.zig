//! B6-FILE: the `@file` command-line picture makes Pi's two-stage message.
//!
//! Pi's CLI reads an `@file` picture in two stages, in this order:
//!
//!  1. `processFileArguments(parsed.fileArgs, { autoResizeImages: false })`
//!     (`dist/main.js`, `cli/file-processor.js`): the picture's own bytes are
//!     attached and, because there are no hints, the text is
//!     `<file name="ABS"></file>\n`;
//!  2. `AgentSession._normalizePromptImages` (`core/agent-session.js`): every
//!     attached picture goes through `processImage` again, with
//!     `autoResizeImages: this.settingsManager.getImageAutoResize()`, and
//!     `const text = hints.length > 0 ? `${trigger.prompt}\n\n${hints.join("\n")}` : trigger.prompt`
//!     puts the notes at the END of the message. `formatDimensionNote`
//!     (`utils/image-resize.js`) gives `[Image: original WxH, displayed at wxh.
//!     Multiply coordinates by F to map to original image.]` for a picture that
//!     was scaled, and a picture `processImage` cannot make fit is dropped with
//!     `[Image omitted: could not be resized below the inline image size limit.]`.
//!
//! `expandEndToEnd` below runs pz's two stages in the same order; native mode
//! keeps pz's own wrappers and its refusal of an oversized picture.

const std = @import("std");
const iog = @import("iog");
const file_args = @import("file_args.zig");
const config = @import("config.zig");
const pi_image_settings = @import("pi_image_settings.zig");
const pi_image = @import("../core/tools/pi_image.zig");
const image_decode = @import("../core/image_decode.zig");
const image_jpeg = @import("../core/image_jpeg.zig");
const pi_exec = @import("../core/tools/pi_exec.zig");
const path_guard = @import("../core/tools/path_guard.zig");

const a = std.testing.allocator;

/// A temporary workspace, with the process cwd inside it so `path_guard` sees
/// the files the test names.
const Workspace = struct {
    tmp: std.testing.TmpDir,
    guard: path_guard.CwdGuard,
    cwd: []u8,

    fn init() !Workspace {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const cwd = try iog.realpathAlloc(a, tmp.dir, ".");
        errdefer a.free(cwd);
        var guard = try path_guard.CwdGuard.enter(tmp.dir);
        errdefer guard.deinit();
        return .{ .tmp = tmp, .guard = guard, .cwd = cwd };
    }

    fn deinit(self: *Workspace) void {
        a.free(self.cwd);
        self.guard.deinit();
        self.tmp.cleanup();
    }

    fn write(self: *Workspace, name: []const u8, bytes: []const u8) !void {
        try self.tmp.dir.writeFile(iog.get(), .{ .sub_path = name, .data = bytes });
    }

    /// The absolute spelling Pi puts in the `<file name="...">` reference.
    fn abs(self: *Workspace, alloc: std.mem.Allocator, name: []const u8) ![]u8 {
        return std.fmt.allocPrint(alloc, "{s}{c}{s}", .{ self.cwd, std.fs.path.sep, name });
    }
};

/// Pi's whole message for a prompt: `processFileArguments` and then
/// `_normalizePromptImages` plus its join.
fn expandEndToEnd(alloc: std.mem.Allocator, opts: file_args.ExpandOpts, norm: file_args.NormalizeOpts) !file_args.Content {
    var content = try file_args.expand(alloc, opts);
    errdefer content.deinit(alloc);
    try file_args.normalizePromptImages(alloc, &content, norm);
    return content;
}

/// The picture of a solid colour, encoded by pz's own writer.
fn pngPicture(alloc: std.mem.Allocator, width: u32, height: u32) ![]u8 {
    const rgba = try alloc.alloc(u8, @as(usize, width) * height * 4);
    defer alloc.free(rgba);
    var y: u32 = 0;
    while (y < height) : (y += 1) {
        var x: u32 = 0;
        while (x < width) : (x += 1) {
            const at = (@as(usize, y) * width + x) * 4;
            rgba[at] = @intCast(x * 255 / @max(1, width - 1));
            rgba[at + 1] = @intCast(y * 255 / @max(1, height - 1));
            rgba[at + 2] = 64;
            rgba[at + 3] = 255;
        }
    }
    return try pi_image.encodePng(alloc, width, height, rgba);
}

/// A JPEG of a vertical ramp, encoded by pz's own writer.
fn jpegPicture(alloc: std.mem.Allocator, width: u32, height: u32) ![]u8 {
    const rgba = try alloc.alloc(u8, @as(usize, width) * height * 4);
    defer alloc.free(rgba);
    var y: u32 = 0;
    while (y < height) : (y += 1) {
        var x: u32 = 0;
        while (x < width) : (x += 1) {
            const at = (@as(usize, y) * width + x) * 4;
            rgba[at] = @intCast(x * 255 / @max(1, width - 1));
            rgba[at + 1] = 128;
            rgba[at + 2] = @intCast(y * 255 / @max(1, height - 1));
            rgba[at + 3] = 255;
        }
    }
    return (try image_jpeg.encodeJpeg(alloc, width, height, rgba, 92)) orelse error.TestUnexpectedResult;
}

/// The raw bytes behind the base64 payload of an image part.
fn partBytes(alloc: std.mem.Allocator, data: []const u8) ![]u8 {
    const raw = try alloc.alloc(u8, try std.base64.standard.Decoder.calcSizeForSlice(data));
    errdefer alloc.free(raw);
    try std.base64.standard.Decoder.decode(raw, data);
    return raw;
}

/// The size of a picture pz's own decoder can read.
fn pictureSize(alloc: std.mem.Allocator, raw: []const u8) !image_decode.Image {
    return image_decode.decodeBytes(alloc, raw) orelse error.TestUnexpectedResult;
}

/// The base64 payload of some bytes.
fn base64Bytes(alloc: std.mem.Allocator, raw: []const u8) ![]u8 {
    const out = try alloc.alloc(u8, std.base64.standard.Encoder.calcSize(raw.len));
    errdefer alloc.free(out);
    _ = std.base64.standard.Encoder.encode(out, raw);
    return out;
}

// ── Item 1: the note goes to the end of the message, as Pi joins it ────────

test "B6-FILE an oversized @file PNG is resized, and the note follows the prompt" {
    var ws = try Workspace.init();
    defer ws.deinit();
    const source = try pngPicture(a, 2100, 100);
    defer a.free(source);
    try ws.write("big.png", source);
    const abs = try ws.abs(a, "big.png");
    defer a.free(abs);

    var content = try expandEndToEnd(a, .{ .pi = true, .files = &.{"big.png"}, .text = "describe" }, .{});
    defer content.deinit(a);

    try std.testing.expectEqual(@as(usize, 1), content.images.len);
    const raw = try partBytes(a, content.images[0].data);
    defer a.free(raw);
    // image-resize-core.js:66-75: 2100 by 100 is scaled into the 2000 box,
    // 2000 by round(100 * 2000 / 2100) = 2000 by 95.
    var picture = try pictureSize(a, raw);
    defer picture.deinit(a);
    try std.testing.expectEqual(@as(u32, 2000), picture.width);
    try std.testing.expectEqual(@as(u32, 95), picture.height);
    // The candidates are tried in Pi's order, so a picture that compresses
    // as a PNG is a PNG.
    try std.testing.expectEqualStrings("image/png", content.images[0].mime_type);
    // `file-processor.js` with `autoResizeImages: false`: an empty reference.
    // `_normalizePromptImages` + the join: the note at the end of the prompt,
    // after a blank line.
    const want = try std.fmt.allocPrint(
        a,
        "<file name=\"{s}\"></file>\ndescribe\n\n[Image: original 2100x100, displayed at 2000x95. Multiply coordinates by 1.05 to map to original image.]",
        .{abs},
    );
    defer a.free(want);
    try std.testing.expectEqualStrings(want, content.text);
}

test "B6-FILE an oversized @file JPEG is resized, and the note follows the prompt" {
    var ws = try Workspace.init();
    defer ws.deinit();
    const source = try jpegPicture(a, 2100, 100);
    defer a.free(source);
    try ws.write("big.jpg", source);
    const abs = try ws.abs(a, "big.jpg");
    defer a.free(abs);

    var content = try expandEndToEnd(a, .{ .pi = true, .files = &.{"big.jpg"}, .text = "describe" }, .{});
    defer content.deinit(a);

    try std.testing.expectEqual(@as(usize, 1), content.images.len);
    const raw = try partBytes(a, content.images[0].data);
    defer a.free(raw);
    var picture = try pictureSize(a, raw);
    defer picture.deinit(a);
    try std.testing.expectEqual(@as(u32, 2000), picture.width);
    try std.testing.expectEqual(@as(u32, 95), picture.height);
    try std.testing.expectEqualStrings("image/png", content.images[0].mime_type);
    const want = try std.fmt.allocPrint(
        a,
        "<file name=\"{s}\"></file>\ndescribe\n\n[Image: original 2100x100, displayed at 2000x95. Multiply coordinates by 1.05 to map to original image.]",
        .{abs},
    );
    defer a.free(want);
    try std.testing.expectEqualStrings(want, content.text);
}

test "B6-FILE a picture inside every limit is attached unchanged with no hint" {
    var ws = try Workspace.init();
    defer ws.deinit();
    const source = try pngPicture(a, 4, 3);
    defer a.free(source);
    try ws.write("small.png", source);
    const abs = try ws.abs(a, "small.png");
    defer a.free(abs);

    var content = try expandEndToEnd(a, .{ .pi = true, .files = &.{"small.png"}, .text = "describe" }, .{});
    defer content.deinit(a);

    try std.testing.expectEqual(@as(usize, 1), content.images.len);
    const want_data = try base64Bytes(a, source);
    defer a.free(want_data);
    try std.testing.expectEqualStrings(want_data, content.images[0].data);
    try std.testing.expectEqualStrings("image/png", content.images[0].mime_type);
    const want = try std.fmt.allocPrint(a, "<file name=\"{s}\"></file>\ndescribe", .{abs});
    defer a.free(want);
    try std.testing.expectEqualStrings(want, content.text);
}

test "B6-FILE a picture the resize cannot make fit is Pi's omission at the end" {
    // A GIF is inside Pi's inline formats but has no decoder in pz: an
    // oversized one is a picture the resize cannot make fit. Pi's words for it
    // are `image-process.js`'s `could not be resized` message, and
    // `_normalizePromptImages` drops the picture and appends them to the text.
    var ws = try Workspace.init();
    defer ws.deinit();
    var gif: [13]u8 = @splat(0);
    @memcpy(gif[0..6], "GIF89a");
    std.mem.writeInt(u16, gif[6..8], 3000, .little);
    std.mem.writeInt(u16, gif[8..10], 3000, .little);
    try ws.write("big.gif", &gif);
    const abs = try ws.abs(a, "big.gif");
    defer a.free(abs);

    var content = try expandEndToEnd(a, .{ .pi = true, .files = &.{"big.gif"}, .text = "describe" }, .{});
    defer content.deinit(a);

    try std.testing.expectEqual(@as(usize, 0), content.images.len);
    const want = try std.fmt.allocPrint(
        a,
        "<file name=\"{s}\"></file>\ndescribe\n\n[Image omitted: could not be resized below the inline image size limit.]",
        .{abs},
    );
    defer a.free(want);
    try std.testing.expectEqualStrings(want, content.text);
}

test "B6-FILE native mode keeps pz's refusal of an oversized picture" {
    // Native expansion is pz's own path, with its trust wrappers; its refusal
    // is unchanged by this lane.
    var ws = try Workspace.init();
    defer ws.deinit();
    const source = try pngPicture(a, 2100, 100);
    defer a.free(source);
    try ws.write("big.png", source);
    try std.testing.expectError(error.ImageTooLarge, file_args.expand(a, .{ .files = &.{"big.png"} }));
}

test "B6-FILE the Pi-profile reference is empty for every picture, notes at the end" {
    // `cli/file-processor.js` with `autoResizeImages: false` always writes
    // `<file name="${absolutePath}"></file>\n` for a picture Pi can send; the
    // notes are joined by `_normalizePromptImages` at the end of the message.
    var ws = try Workspace.init();
    defer ws.deinit();
    const small = try pngPicture(a, 3, 2);
    defer a.free(small);
    const big = try pngPicture(a, 2100, 100);
    defer a.free(big);
    try ws.write("small.png", small);
    try ws.write("big.png", big);
    const small_abs = try ws.abs(a, "small.png");
    defer a.free(small_abs);
    const big_abs = try ws.abs(a, "big.png");
    defer a.free(big_abs);

    var content = try expandEndToEnd(a, .{ .pi = true, .files = &.{ "small.png", "big.png" }, .text = "describe" }, .{});
    defer content.deinit(a);

    const want = try std.fmt.allocPrint(
        a,
        "<file name=\"{s}\"></file>\n<file name=\"{s}\"></file>\ndescribe\n\n[Image: original 2100x100, displayed at 2000x95. Multiply coordinates by 1.05 to map to original image.]",
        .{ small_abs, big_abs },
    );
    defer a.free(want);
    try std.testing.expectEqualStrings(want, content.text);
    try std.testing.expectEqual(@as(usize, 2), content.images.len);
    const unchanged = try base64Bytes(a, small);
    defer a.free(unchanged);
    try std.testing.expectEqualStrings(unchanged, content.images[0].data);
    try std.testing.expectEqualStrings("image/png", content.images[1].mime_type);
}

test "B6-FILE the interactive path sends the same message as the command line" {
    // Pi normalizes the pictures of a prompt the same way whichever mode built
    // it (`AgentSession._normalizePromptImages`): the command line's `@file`
    // pictures and the picture the user pasted are one list before the resize.
    var ws = try Workspace.init();
    defer ws.deinit();
    const source = try pngPicture(a, 2100, 100);
    defer a.free(source);
    try ws.write("big.png", source);
    const abs = try ws.abs(a, "big.png");
    defer a.free(abs);

    var cli = try expandEndToEnd(a, .{ .pi = true, .files = &.{"big.png"}, .text = "describe" }, .{});
    defer cli.deinit(a);

    // The interactive path: the prompt text alone, then the picture the paste
    // attached (`Content.appendImage`), then Pi's normalize.
    var pasted = try file_args.expand(a, .{ .pi = true, .files = &.{}, .text = "describe" });
    defer pasted.deinit(a);
    const encoded = try base64Bytes(a, source);
    defer a.free(encoded);
    try pasted.appendImage(a, .{ .mime_type = "image/png", .data = encoded });
    try file_args.normalizePromptImages(a, &pasted, .{});

    try std.testing.expectEqual(@as(usize, 1), cli.images.len);
    try std.testing.expectEqual(@as(usize, 1), pasted.images.len);
    try std.testing.expectEqualStrings(cli.images[0].mime_type, pasted.images[0].mime_type);
    try std.testing.expectEqualStrings(cli.images[0].data, pasted.images[0].data);
    // The pasted picture has no `<file>` reference of its own; the note Pi
    // appends is the same one.
    try std.testing.expectEqualStrings(
        "describe\n\n[Image: original 2100x100, displayed at 2000x95. Multiply coordinates by 1.05 to map to original image.]",
        pasted.text,
    );
}

// ── Item 2: images.autoResize off ──────────────────────────────────────────

test "B6-FILE auto-resize off attaches an oversized picture as it is" {
    // `processImage` with `autoResizeImages: false` sends `Buffer.from(bytes)`
    // untouched and adds no hint (image-process.js:55-63); `_normalizePromptImages`
    // reads the setting and keeps it that way (`getImageAutoResize`).
    var ws = try Workspace.init();
    defer ws.deinit();
    const source = try pngPicture(a, 2100, 100);
    defer a.free(source);
    try ws.write("big.png", source);
    const abs = try ws.abs(a, "big.png");
    defer a.free(abs);

    var content = try expandEndToEnd(a, .{ .pi = true, .files = &.{"big.png"}, .text = "describe" }, .{ .auto_resize_images = false });
    defer content.deinit(a);

    try std.testing.expectEqual(@as(usize, 1), content.images.len);
    const want_data = try base64Bytes(a, source);
    defer a.free(want_data);
    try std.testing.expectEqualStrings(want_data, content.images[0].data);
    try std.testing.expectEqualStrings("image/png", content.images[0].mime_type);
    const want = try std.fmt.allocPrint(a, "<file name=\"{s}\"></file>\ndescribe", .{abs});
    defer a.free(want);
    try std.testing.expectEqualStrings(want, content.text);
}

test "B6-FILE pz honours images.autoResize, and says which images keys it does not" {
    // `getImageAutoResize()` (`core/settings-manager.js:1039-1041`) reads
    // `settings.images?.autoResize ?? SETTINGS_DEFAULTS.images.autoResize`
    // (true); `getBlockImages()` reads the other key of the block, which is
    // Pi's `convertToLlm` image filter (`core/sdk.js:161-171`) and not a resize.
    for (config.pi_settings_keys) |key| {
        if (!std.mem.eql(u8, key.name, "images")) continue;
        try std.testing.expectEqual(config.KeyStatus.honoured, key.status);
        try std.testing.expect(key.reason.len > 0);
        try std.testing.expect(std.mem.indexOf(u8, key.reason, "autoResize") != null);
        try std.testing.expect(std.mem.indexOf(u8, key.reason, "blockImages") != null);
        return;
    }
    return error.TestUnexpectedResult;
}

test "B6-FILE images.autoResize off in the settings attaches the original bytes, no note" {
    // The settings decide the option `_normalizePromptImages` hands to
    // `processImage` (`getImageAutoResize`). A project file with
    // `{"images":{"autoResize":false}}` over a global one that says true is
    // false, exactly as `deepMergeSettings` layers them.
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const settings_alloc = arena_state.allocator();
    const global = try std.json.parseFromSliceLeaky(std.json.Value, settings_alloc, "{\"images\":{\"autoResize\":true}}", .{ .allocate = .alloc_if_needed });
    const project = try std.json.parseFromSliceLeaky(std.json.Value, settings_alloc, "{\"images\":{\"autoResize\":false}}", .{ .allocate = .alloc_if_needed });
    const auto_resize = pi_image_settings.resolveAutoResize(global, project);
    try std.testing.expect(!auto_resize);
    // No settings at all is Pi's default: on.
    try std.testing.expect(pi_image_settings.resolveAutoResize(null, null));

    var ws = try Workspace.init();
    defer ws.deinit();
    const source = try pngPicture(a, 2100, 100);
    defer a.free(source);
    try ws.write("big.png", source);
    const abs = try ws.abs(a, "big.png");
    defer a.free(abs);

    var content = try expandEndToEnd(a, .{ .pi = true, .files = &.{"big.png"}, .text = "describe" }, .{ .auto_resize_images = auto_resize });
    defer content.deinit(a);

    // `processImage` with `autoResizeImages: false`: `Buffer.from(bytes)`, and
    // no hint, so the message is the reference and the prompt alone.
    try std.testing.expectEqual(@as(usize, 1), content.images.len);
    const want_data = try base64Bytes(a, source);
    defer a.free(want_data);
    try std.testing.expectEqualStrings(want_data, content.images[0].data);
    try std.testing.expectEqualStrings("image/png", content.images[0].mime_type);
    const want = try std.fmt.allocPrint(a, "<file name=\"{s}\"></file>\ndescribe", .{abs});
    defer a.free(want);
    try std.testing.expectEqualStrings(want, content.text);
}

// ── Item 3: the 3.5 MB cap is a memory floor in Pi-profile mode ─────────────

/// A picture of noise, so the PNG encoder cannot compress it below the cap.
fn noisyPng(alloc: std.mem.Allocator, width: u32, height: u32) ![]u8 {
    const rgba = try alloc.alloc(u8, @as(usize, width) * height * 4);
    defer alloc.free(rgba);
    var state: u32 = 0x9e3779b9;
    for (rgba) |*byte| {
        state ^= state << 13;
        state ^= state >> 17;
        state ^= state << 5;
        byte.* = @truncate(state);
    }
    var i: usize = 0;
    while (i < @as(usize, width) * height) : (i += 1) rgba[i * 4 + 3] = 255;
    return try pi_image.encodePng(alloc, width, height, rgba);
}

test "B6-FILE a 4 MB PNG reaches the resize in @file and is refused in native mode" {
    // `cli/file-processor.js` reads the whole file (`readFile`) and Pi resizes
    // a picture over the limits; Pi has no size cap at all. pz's
    // `max_image_bytes` (3.5 MB) is a picture limit, not a read limit, so a
    // Pi-profile `@file` that is over it still reaches `normalizePromptImages`.
    var ws = try Workspace.init();
    defer ws.deinit();
    const source = try noisyPng(a, 1600, 1600);
    defer a.free(source);
    try std.testing.expect(source.len > 4 * 1024 * 1024);
    try ws.write("huge.png", source);
    const abs = try ws.abs(a, "huge.png");
    defer a.free(abs);

    var content = try expandEndToEnd(a, .{ .pi = true, .files = &.{"huge.png"}, .text = "describe" }, .{});
    defer content.deinit(a);

    try std.testing.expectEqual(@as(usize, 1), content.images.len);
    const raw = try partBytes(a, content.images[0].data);
    defer a.free(raw);
    // 1600 by 1600 is inside Pi's 2000 pixel box, but the base64 payload of the
    // file is over the 4.5 MB limit, so the picture is re-encoded until a
    // candidate fits: Pi tries a PNG, then a JPEG at 80, 85, 70, 55 and 40
    // (`image-resize-core.js:66-90`), and its note reports the box size as the
    // displayed size when the encoding alone was enough.
    const mime = content.images[0].mime_type;
    try std.testing.expect(std.mem.eql(u8, mime, "image/png") or std.mem.eql(u8, mime, "image/jpeg"));
    try std.testing.expect(pi_image.base64Len(raw.len) < file_args.max_image_base64_bytes);
    const dim = pi_exec.imageDimensions(mime, raw) orelse return error.TestUnexpectedResult;
    try std.testing.expect(dim.width <= 1600 and dim.height <= 1600);
    const note = try pi_image.dimensionNote(a, 1600, 1600, dim.width, dim.height);
    defer a.free(note);
    const want = try std.fmt.allocPrint(a, "<file name=\"{s}\"></file>\ndescribe\n\n{s}", .{ abs, note });
    defer a.free(want);
    try std.testing.expectEqualStrings(want, content.text);

    // Native mode keeps pz's own refusal: its ceiling is `max_image_bytes`.
    try std.testing.expectError(error.FileTooLarge, file_args.expand(a, .{ .files = &.{"huge.png"} }));
}

test "B6-FILE the read tool also resizes a 4 MB PNG in Pi-profile mode" {
    // `read.js` reads the picture with `ops.readFile(absolutePath)` and hands
    // it to `processImage`, with no size check of its own.
    var ws = try Workspace.init();
    defer ws.deinit();
    const source = try noisyPng(a, 1600, 1600);
    defer a.free(source);
    try ws.write("huge.png", source);
    const abs = try ws.abs(a, "huge.png");
    defer a.free(abs);

    const read = @import("../core/tools/read.zig");
    const reader = read.Handler.init(.{ .alloc = a, .max_bytes = 4096 });
    const args = try std.fmt.allocPrint(a, "{{\"path\":\"{s}\"}}", .{abs});
    defer a.free(args);
    const res = try reader.run(.{
        .id = "b6-file2-4mb",
        .kind = .read,
        .args = .{ .read = .{ .path = "huge.png" } },
        .src = .model,
        .at_ms = 0,
        .context = .{ .cwd = ws.cwd, .session_id = "b6-file2", .pi = .{} },
    }, @import("../core/testutil/noop_sink.zig").sink());
    defer reader.deinitResult(res);

    try std.testing.expectEqual(@as(usize, 1), res.images.len);
    // read.js:87-90: the read tool hands the picture to the same resize, with
    // no size check of its own.
    const resized_mime = res.images[0].mime_type;
    try std.testing.expect(std.mem.eql(u8, resized_mime, "image/png") or std.mem.eql(u8, resized_mime, "image/jpeg"));
    const raw = try partBytes(a, res.images[0].data);
    defer a.free(raw);
    const dim = pi_exec.imageDimensions(resized_mime, raw) orelse return error.TestUnexpectedResult;
    try std.testing.expect(dim.width > 0 and dim.height > 0);
    try std.testing.expect(res.images[0].data.len < file_args.max_image_base64_bytes);
    try std.testing.expect(res.out.len > 0);
    try std.testing.expect(std.mem.startsWith(u8, res.out[0].chunk, "Read image file [image/"));
    try std.testing.expect(std.mem.indexOf(u8, res.out[0].chunk, "[Image: original 1600x1600, displayed at ") != null);
}

test "B6-FILE a file over the 64 MiB floor is refused with its name and the ceiling" {
    // Pi has no read limit here; 64 MiB is pz's memory floor, and a refusal has
    // to name the file and the ceiling rather than just say `FileTooLarge`.
    var ws = try Workspace.init();
    defer ws.deinit();
    const too_big = try a.alloc(u8, file_args.pi_max_file_bytes + 1);
    defer a.free(too_big);
    @memset(too_big, 0);
    try ws.write("over.bin", too_big);

    var refused: file_args.Refused = .{};
    try std.testing.expectError(
        error.FileTooLarge,
        file_args.expand(a, .{ .pi = true, .files = &.{"over.bin"}, .text = "describe", .refused = &refused }),
    );
    try std.testing.expectEqual(file_args.pi_max_file_bytes, refused.ceiling);
    try std.testing.expectEqual(@as(u64, file_args.pi_max_file_bytes + 1), refused.size);
    const text = try file_args.refusalText(a, refused);
    defer a.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "over.bin") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "64 MiB") != null);
    // Native mode keeps its own ceiling, unchanged.
    try std.testing.expectError(error.FileTooLarge, file_args.expand(a, .{ .files = &.{"over.bin"} }));
}
