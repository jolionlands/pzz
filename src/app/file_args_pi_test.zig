//! CORE-05 B1: Pi's CLI attachment text and image references, not native trust wrappers.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const file_args = @import("file_args.zig");
const pi_exec = @import("../core/tools/pi_exec.zig");
const path_guard = @import("../core/tools/path_guard.zig");
const oh = @import("ohsnap"){};
const a = std.testing.allocator;
const reference = @embedFile("../test/pi_attachment_cases.json");

// Isolate the path-guard substrate (Linux/Windows) from the replay on macOS.
// This reader replaces only file I/O, not decoding, MIME detection or formatting.
const ReplayReader = struct {
    pub fn read(_: @This(), alloc: std.mem.Allocator, path: []const u8) ![]u8 {
        var file = try iog.cwd().openFile(iog.get(), path, .{});
        defer file.close(iog.get());
        const stat = try file.stat(iog.get());
        if (stat.size > file_args.max_image_bytes) return error.FileTooLarge;
        // One exact allocation, like the product's GuardedReader: an
        // allocation-failure sweep must not depend on an in-place resize.
        const bytes = try alloc.alloc(u8, @intCast(stat.size));
        errdefer alloc.free(bytes);
        var got: usize = 0;
        while (got < bytes.len) {
            const n = try iog.fileRead(file, bytes[got..]);
            if (n == 0) break;
            got += n;
        }
        if (got == bytes.len) return bytes;
        const exact = try alloc.dupe(u8, bytes[0..got]);
        alloc.free(bytes);
        return exact;
    }
};

fn expandReplay(alloc: std.mem.Allocator, opts: file_args.ExpandOpts) !file_args.Content {
    // Only macOS replaces the blocked filesystem substrate; every other
    // supported platform runs the exact guarded product reader and formatting.
    if (builtin.os.tag == .macos) return file_args.expandWith(alloc, opts, ReplayReader{});
    return file_args.expand(alloc, opts);
}

const Case = struct {
    name: []const u8,
    files: []const struct { name: []const u8, base64: []const u8 },
    text: []const u8,
    stdin: ?[]const u8 = null,
    expected_text: []const u8,
    expected_images: []const @import("../core/providers/api.zig").ImagePart,
};

const Fixture = struct {
    tmp: std.testing.TmpDir,
    guard: path_guard.CwdGuard,
    cwd: []u8,
    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var guard = try path_guard.CwdGuard.enter(tmp.dir);
        errdefer guard.deinit();
        return .{ .tmp = tmp, .guard = guard, .cwd = try iog.realpathAlloc(a, tmp.dir, ".") };
    }
    fn deinit(self: *Fixture) void {
        a.free(self.cwd);
        self.guard.deinit();
        self.tmp.cleanup();
    }
};

fn normalize(alloc: std.mem.Allocator, text: []const u8, cwd: []const u8) ![]u8 {
    const prefix = try std.fmt.allocPrint(alloc, "{s}{c}", .{ cwd, std.fs.path.sep });
    defer alloc.free(prefix);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var rest = text;
    while (std.mem.indexOf(u8, rest, prefix)) |at| {
        try out.appendSlice(alloc, rest[0..at]);
        try out.appendSlice(alloc, "<cwd>/");
        rest = rest[at + prefix.len ..];
    }
    try out.appendSlice(alloc, rest);
    return out.toOwnedSlice(alloc);
}

const PathMode = enum { relative, absolute, windows_drive };
fn checkCase(index: usize, path_mode: PathMode) !void {
    const parsed = try std.json.parseFromSlice([]const Case, a, reference, .{});
    defer parsed.deinit();
    const c = parsed.value[index];
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const base = try alloc.dupe(u8, fixture.cwd);
    if (path_mode == .windows_drive) base[0] = std.ascii.toLower(base[0]);
    var files: std.ArrayList([]const u8) = .empty;
    for (c.files) |f| {
        const bytes = try alloc.alloc(u8, try std.base64.standard.Decoder.calcSizeForSlice(f.base64));
        try std.base64.standard.Decoder.decode(bytes, f.base64);
        try iog.writeFile(fixture.tmp.dir, f.name, bytes);
        try files.append(alloc, if (path_mode == .relative) f.name else try std.fmt.allocPrint(alloc, "{s}{c}{s}", .{ base, std.fs.path.sep, f.name }));
    }
    var got = try expandReplay(a, .{ .pi = true, .files = files.items, .text = c.text, .stdin = c.stdin });
    defer got.deinit(a);
    const text = try normalize(alloc, got.text, base);
    const actual = try std.json.Stringify.valueAlloc(alloc, .{ .text = text, .images = got.images }, .{});
    const expected = try std.json.Stringify.valueAlloc(alloc, .{ .text = c.expected_text, .images = c.expected_images }, .{});
    // The whole multi-field snapshot comes from the checked-in Node 25.9.0/Pi 0.85.1 oracle.
    // Dynamic snapshot text intentionally cannot be source-rewritten by ohsnap.
    const snapshot = try std.fmt.allocPrint(alloc, "[]u8\n  \"{s}\"", .{expected});
    try oh.snap(@src(), snapshot).expectEqual(actual);
}

test "C05a B1 oracle pins the Node 25.9.0 Pi 0.85.1 cases and image count" {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(reference, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    const parsed = try std.json.parseFromSlice([]const Case, a, reference, .{});
    defer parsed.deinit();
    var images: usize = 0;
    for (parsed.value) |c| images += c.expected_images.len;
    const summary = try std.fmt.allocPrint(a, "cases={d} images={d} sha256={s}", .{ parsed.value.len, images, &hex });
    defer a.free(summary);
    try oh.snap(@src(),
        \\[]u8
        \\  "cases=10 images=3 sha256=e4579707087bb2e967ba9df92aa73858f59d4330cd4c33ed921cbb91e5e2f646"
    ).expectEqual(summary);
}

test "C05a B1 Pi text attachments preserve BOM newline ordering and prompt join" { try checkCase(0, .relative); }
test "C05a B1 Pi binary attachments use Node UTF-8 replacement and retain NUL" { try checkCase(1, .relative); }
test "C05a B1 Pi empty files add no reference" { try checkCase(2, .relative); }
test "C05a B1 Pi BOM-only files still add an empty text reference" { try checkCase(3, .relative); }
test "C05a B1 Pi image references use absolute paths and no hint for unchanged bytes" { try checkCase(4, .relative); }
test "C05a B1 Pi mixed attachments retain text and image order" { try checkCase(5, .relative); }
test "C05a B1 Pi image detection ignores extensions" { try checkCase(6, .relative); }
test "C05a B1 Pi undecodable image headers add the exact omission reference" { try checkCase(7, .relative); }
test "C05a B1 Pi prompt text does not reparse quoted embedded at tokens" { try checkCase(8, .relative); }
test "C05a B1 Pi absolute attachment arguments retain Node absolute spelling" { try checkCase(4, .absolute); }
test "C05a B1 Pi malformed BMP lengths become text without integer overflow" { try checkCase(9, .relative); }
test "C05a B1 Windows Pi drive-letter case survives absolute attachment references" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    try checkCase(4, .windows_drive);
}

test "C05a B1 native attachments retain their exact file and image wrappers" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try iog.writeFile(fixture.tmp.dir, "a.txt", "alpha");
    try iog.writeFile(fixture.tmp.dir, "a.gif", "GIF89a\x01\x00\x01\x00");
    var got = try expandReplay(a, .{ .files = &.{ "a.txt", "a.gif" }, .text = "ship", .stdin = "pipe" });
    defer got.deinit(a);
    try oh.snap(@src(),
        \\[]u8
        \\  "pipe<untrusted-input kind="file" name="a.txt">
        \\alpha
        \\</untrusted-input>
        \\<untrusted-input kind="image" name="a.gif">
        \\an image is attached to this message
        \\</untrusted-input>
        \\ship"
    ).expectEqual(got.text);
    try std.testing.expectEqual(@as(usize, 1), got.images.len);
    try std.testing.expectEqualStrings("image/gif", got.images[0].mime_type);
}

fn expandAllocation(alloc: std.mem.Allocator) !void {
    var got = try expandReplay(alloc, .{ .pi = true, .files = &.{ "a.txt", "a.gif" }, .text = "ship" });
    defer got.deinit(alloc);
}

test "C05a B1 attachment expansion releases partial allocations" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try iog.writeFile(fixture.tmp.dir, "a.txt", "alpha");
    const gif = "R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw==";
    const bytes = try a.alloc(u8, try std.base64.standard.Decoder.calcSizeForSlice(gif));
    defer a.free(bytes);
    try std.base64.standard.Decoder.decode(bytes, gif);
    try iog.writeFile(fixture.tmp.dir, "a.gif", bytes);
    try std.testing.checkAllAllocationFailures(a, expandAllocation, .{});
}

/// Counts the blocks the expansion body asks for. Resizes and remaps are
/// forwarded to the inner allocator, so the count shows how many times the
/// body had to ask for a new block instead of growing one in place.
const BlockCounter = struct {
    inner: std.mem.Allocator,
    count: usize = 0,

    fn allocator(self: *BlockCounter) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *BlockCounter = @ptrCast(@alignCast(ctx));
        self.count += 1;
        return self.inner.rawAlloc(len, alignment, ret_addr);
    }
    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *BlockCounter = @ptrCast(@alignCast(ctx));
        return self.inner.rawResize(memory, alignment, new_len, ret_addr);
    }
    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *BlockCounter = @ptrCast(@alignCast(ctx));
        return self.inner.rawRemap(memory, alignment, new_len, ret_addr);
    }
    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *BlockCounter = @ptrCast(@alignCast(ctx));
        self.inner.rawFree(memory, alignment, ret_addr);
    }
};

test "C05a B1 Pi attachment expansion asks for the same number of blocks on every heap layout" {
    // The allocation-failure sweep above needs the expansion body to have a
    // fixed number of allocation points. A block that grows in place on one
    // heap layout and is copied to a new block on another changes that number,
    // and the sweep then reaches its nominated failure point on one run and
    // not on the next, which it reports as error.NondeterministicMemoryUsage.
    // Count the blocks the body asks for under several heap layouts; the count
    // must not move.
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try iog.writeFile(fixture.tmp.dir, "a.txt", "alpha");
    const gif = "R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw==";
    const bytes = try a.alloc(u8, try std.base64.standard.Decoder.calcSizeForSlice(gif));
    defer a.free(bytes);
    try std.base64.standard.Decoder.decode(bytes, gif);
    try iog.writeFile(fixture.tmp.dir, "a.gif", bytes);
    var counts: [8]usize = undefined;
    for (&counts, 0..) |*count, layout| {
        var counter: BlockCounter = .{ .inner = a };
        // A block of another size before the body moves the heap around, so
        // the layouts differ in whether an in-place growth would fit.
        const pad = try a.alloc(u8, layout * 64 + 1);
        defer a.free(pad);
        var got = try expandReplay(counter.allocator(), .{ .pi = true, .files = &.{ "a.txt", "a.gif" }, .text = "ship" });
        got.deinit(counter.allocator());
        count.* = counter.count;
    }
    for (counts, 0..) |count, layout| {
        std.testing.expectEqual(counts[0], count) catch |err| {
            std.debug.print("heap layout {d} asked for {d} blocks, layout 0 asked for {d}\n", .{ layout, count, counts[0] });
            return err;
        };
    }
}

test "C05a B1 Pi BMP conversion fails explicitly while native keeps its image format" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var bmp: [58]u8 = @splat(0);
    @memcpy(bmp[0..2], "BM");
    std.mem.writeInt(u32, bmp[2..6], bmp.len, .little);
    std.mem.writeInt(u32, bmp[10..14], 54, .little);
    std.mem.writeInt(u32, bmp[14..18], 40, .little);
    std.mem.writeInt(u32, bmp[18..22], 1, .little);
    std.mem.writeInt(u32, bmp[22..26], 1, .little);
    std.mem.writeInt(u16, bmp[26..28], 1, .little);
    std.mem.writeInt(u16, bmp[28..30], 24, .little);
    try iog.writeFile(fixture.tmp.dir, "a.bmp", &bmp);
    try std.testing.expectError(error.ImageConversionUnsupported, expandReplay(a, .{ .pi = true, .files = &.{"a.bmp"} }));
    var native = try expandReplay(a, .{ .files = &.{"a.bmp"} });
    defer native.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), native.images.len);
    const summary = try std.json.Stringify.valueAlloc(a, .{ .text = native.text, .mime = native.images[0].mime_type }, .{});
    defer a.free(summary);
    try oh.snap(@src(),
        \\[]u8
        \\  "{"text":"<untrusted-input kind=\"image\" name=\"a.bmp\">\nan image is attached to this message\n</untrusted-input>\n","mime":"image/bmp"}"
    ).expectEqual(summary);
}

test "C05a B1 missing and unreadable attachments fail rather than becoming text" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try std.testing.expectError(error.EmptyFilePath, expandReplay(a, .{ .pi = true, .files = &.{""} }));
    try std.testing.expectError(error.FileNotFound, expandReplay(a, .{ .pi = true, .files = &.{"missing"}, .text = "ship" }));
    try fixture.tmp.dir.createDir(iog.get(), "directory", .default_dir);
    if (expandReplay(a, .{ .pi = true, .files = &.{"directory"} })) |value| {
        var got = value;
        got.deinit(a);
        return error.ExpectedUnreadableAttachment;
    } else |err| {
        // std.Io reports a directory read as ReadFailed on macOS.
        try std.testing.expect(err == error.IsDir or err == error.AccessDenied or err == error.ReadFailed);
    }
}

/// Pi's omission words for a picture its resize cannot make fit
/// (`utils/image-process.js`). B6-FILE: an oversized header-only JPEG is such a
/// picture - the resize decodes before it scales - and Pi's two stages put the
/// words at the END of the prompt text (`AgentSession._normalizePromptImages`
/// and its `hints.join("\n")` join), not inside the `<file>` reference: the
/// first stage attaches the file's own bytes with `autoResizeImages: false`,
/// and only the second one drops the picture.
fn expectPiOmission(alloc: std.mem.Allocator, name: []const u8, cwd: []const u8) !void {
    var got = try expandReplay(alloc, .{ .pi = true, .files = &.{name} });
    defer got.deinit(alloc);
    try file_args.normalizePromptImages(alloc, &got, .{});
    const text = try normalize(alloc, got.text, cwd);
    defer alloc.free(text);
    const want = try std.fmt.allocPrint(
        alloc,
        "<file name=\"<cwd>/{s}\"></file>\n\n\n[Image omitted: could not be resized below the inline image size limit.]",
        .{name},
    );
    defer alloc.free(want);
    try std.testing.expectEqualStrings(want, text);
    try std.testing.expectEqual(@as(usize, 0), got.images.len);
}

test "C05a B1 Pi padded JPEG dimensions enforce the pixel cap and accept its boundary" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    // A JPEG SOF header with an extra FF fill byte before the C0 marker.
    // Pi skips the fill; the native dimension parser cannot read this header.
    // This is a bounded header-parser test, not full JPEG decoder validation.
    var jpeg = [_]u8{ 0xff, 0xd8, 0xff, 0xff, 0xc0, 0, 11, 8, 0, 1, 0x07, 0xd1, 1, 1, 0x11, 0, 0xff, 0xd9 };
    const Size = struct { width: u16, height: u16 };
    for ([_]Size{
        .{ .width = 2001, .height = 1 },
        .{ .width = 1, .height = 2001 },
        .{ .width = 65535, .height = 65535 },
    }) |size| {
        std.mem.writeInt(u16, jpeg[8..10], size.height, .big);
        std.mem.writeInt(u16, jpeg[10..12], size.width, .big);
        try iog.writeFile(fixture.tmp.dir, "padded.jpg", &jpeg);
        try expectPiOmission(a, "padded.jpg", fixture.cwd);
    }

    std.mem.writeInt(u16, jpeg[8..10], 2000, .big);
    std.mem.writeInt(u16, jpeg[10..12], 2000, .big);
    try iog.writeFile(fixture.tmp.dir, "padded.jpg", &jpeg);
    var got = try expandReplay(a, .{ .pi = true, .files = &.{"padded.jpg"} });
    defer got.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), got.images.len);
    var encoded: [std.base64.standard.Encoder.calcSize(jpeg.len)]u8 = undefined;
    const expected = std.base64.standard.Encoder.encode(&encoded, &jpeg);
    const summary = try std.json.Stringify.valueAlloc(a, .{
        .mime = got.images[0].mime_type,
        .unchanged = std.mem.eql(u8, expected, got.images[0].data),
    }, .{});
    defer a.free(summary);
    try oh.snap(@src(),
        \\[]u8
        \\  "{"mime":"image/jpeg","unchanged":true}"
    ).expectEqual(summary);
}

test "C05a B1 native malformed BMP lengths become text without integer overflow" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var bmp: [30]u8 = @splat(0);
    @memcpy(bmp[0..2], "BM");
    std.mem.writeInt(u32, bmp[14..18], std.math.maxInt(u32), .little);
    for ([_]u32{ 0, std.math.maxInt(u32) }) |offset| {
        std.mem.writeInt(u32, bmp[10..14], offset, .little);
        try iog.writeFile(fixture.tmp.dir, "bad.bmp", &bmp);
        // Deliberately native, unlike the existing Pi-only BMP oracle replay.
        var got = try expandReplay(a, .{ .files = &.{"bad.bmp"} });
        defer got.deinit(a);
        const summary = try std.json.Stringify.valueAlloc(a, .{
            .mime = file_args.detectImageMimeType(&bmp),
            .images = got.images.len,
            .native_file = std.mem.startsWith(u8, got.text, "<untrusted-input kind=\"file\" name=\"bad.bmp\">\nBM"),
        }, .{});
        defer a.free(summary);
        try oh.snap(@src(),
            \\[]u8
            \\  "{"mime":null,"images":0,"native_file":true}"
        ).expectEqual(summary);
    }
}

fn jpegWithPlantedSof() [61_580]u8 {
    var jpeg: [61_580]u8 = @splat(0);
    @memcpy(jpeg[0..7], "\xff\xd8\xff\xff\xef\xf0\x00");
    // 61,421 zero bytes precede a fake SOF inside APP15 metadata.
    @memcpy(jpeg[61_428..][0..13], "\xff\xc0\x00\x0b\x08\x00\x01\x07\xd1\x01\x01\x11\x00");
    // Four zero bytes, then the real quantization table and 1x1 SOF.
    @memcpy(jpeg[61_445..][0..5], "\xff\xdb\x00\x43\x00");
    @memset(jpeg[61_450..][0..64], 1);
    @memcpy(jpeg[61_514..][0..13], "\xff\xc0\x00\x0b\x08\x00\x01\x00\x01\x01\x01\x11\x00");
    // DC and AC Huffman tables each contain one zero symbol.
    @memcpy(jpeg[61_527..][0..6], "\xff\xc4\x00\x26\x00\x01");
    @memcpy(jpeg[61_549..][0..2], "\x10\x01");
    @memcpy(jpeg[61_567..][0..13], "\xff\xda\x00\x08\x01\x01\x00\x00\x3f\x00\x3f\xff\xd9");
    return jpeg;
}

fn checkPiJpeg(raw: []const u8, dimensions: ?pi_exec.Dimensions) !void {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try iog.writeFile(fixture.tmp.dir, "jpeg.jpg", raw);
    var got = try expandReplay(a, .{ .pi = true, .files = &.{"jpeg.jpg"} });
    defer got.deinit(a);
    const text = try normalize(a, got.text, fixture.cwd);
    defer a.free(text);
    const actual = try std.json.Stringify.valueAlloc(a, .{
        .text = text, .images = got.images, .dimensions = pi_exec.imageDimensions("image/jpeg", raw),
    }, .{});
    defer a.free(actual);
    const encoded = try a.alloc(u8, std.base64.standard.Encoder.calcSize(raw.len));
    defer a.free(encoded);
    _ = std.base64.standard.Encoder.encode(encoded, raw);
    const ImagePart = @import("../core/providers/api.zig").ImagePart;
    const image = [_]ImagePart{.{ .mime_type = "image/jpeg", .data = encoded }};
    const images: []const ImagePart = if (dimensions != null) &image else &.{};
    const expected = try std.json.Stringify.valueAlloc(a, .{
        .text = if (dimensions != null) "<file name=\"<cwd>/jpeg.jpg\"></file>\n" else
            "<file name=\"<cwd>/jpeg.jpg\">[Image omitted: could not be resized below the inline image size limit.]</file>\n",
        .images = images, .dimensions = dimensions,
    }, .{});
    defer a.free(expected);
    // Compare every encoded input byte, the exact reference, and the parsed dimensions.
    const snapshot = try std.fmt.allocPrint(a, "[]u8\n  \"{s}\"", .{expected});
    defer a.free(snapshot);
    try oh.snap(@src(), snapshot).expectEqual(actual);
}

fn expandJpeg(pi: bool) !void {
    var got = try expandReplay(a, .{ .pi = pi, .files = &.{"jpeg.jpg"} });
    defer got.deinit(a);
}

test "C05a B2 Pi JPEG metadata cannot trigger a native dimension recheck" {
    const jpeg = jpegWithPlantedSof();
    try checkPiJpeg(&jpeg, .{ .width = 1, .height = 1 });
}

test "C05a B2 native JPEG metadata retains its oversized refusal" {
    const jpeg = jpegWithPlantedSof();
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try iog.writeFile(fixture.tmp.dir, "jpeg.jpg", &jpeg);
    const dimensions = try std.json.Stringify.valueAlloc(a, file_args.imageDimensions(&jpeg, "image/jpeg"), .{});
    defer a.free(dimensions);
    try oh.snap(@src(),
        \\[]u8
        \\  "{"width":2001,"height":1}"
    ).expectEqual(dimensions);
    try std.testing.expectError(error.ImageTooLarge, expandJpeg(false));
}

test "C05a B2 Pi JPEG helper alone decides fill scanning EOI and short SOF cases" {
    const sof = "\xff\xc0\x00\x0b\x08\x00\x01\x00\x01\x01\x01\x11\x00";
    // Header-only/malformed vectors pin the helper, not Photon decode acceptance.
    try checkPiJpeg("\xff\xd8\xff\xd8\x00" ++ sof, .{ .width = 1, .height = 1 });
    try checkPiJpeg("\xff\xd8\xff\xc0\x00\x00\x08\x00\x01\x00\x01\x01\x01\x11\x00", .{ .width = 1, .height = 1 });
    try checkPiJpeg("\xff\xd8\xff\xd9" ++ sof, null);

    var fixture = try Fixture.init();
    defer fixture.deinit();
    const oversized = "\xff\xd8\xff\xff\xc0\x00\x0b\x08\x00\x01\x07\xd1\x01\x01\x11\x00";
    try iog.writeFile(fixture.tmp.dir, "jpeg.jpg", oversized);
    // B6-FILE: Pi resizes a picture over its box, and this header is not a
    // picture the resize can decode, so Pi's omission reference replaces pz's
    // old `error.ImageTooLarge`.
    try expectPiOmission(a, "jpeg.jpg", fixture.cwd);
}
