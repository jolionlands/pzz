//! CORE-B: what pz keeps in front of Pi's `read`, `write`, `edit` and `bash` in a Pi profile run (its path
//! policy and Plan guard, but no approvals), what a native run still does, and the places where pz cannot
//! do what Pi does (images that need Photon, a shell that outlives its command).
const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const iog = @import("iog");
const policy = @import("../policy.zig");
const providers = @import("../providers.zig");
const builtin_tools = @import("builtin.zig");
const loop = @import("../loop.zig");
const image_jpeg = @import("../image_jpeg.zig");
const pi_image = @import("pi_image.zig");
const path_guard = @import("path_guard.zig");

const Allocator = std.mem.Allocator;

const Mode = struct {
    mode_sink: loop.ModeSink = .{ .vt = &loop.ModeSink.Bind(@This(), push).vt },
    fn push(_: *@This(), _: loop.ModeEv) !void {}
};

const Publisher = struct {
    pub fn save(_: @This(), _: []const u8, _: bool) !void {}
};

const DenyApproval = struct {
    approver: loop.Approver = .{ .vt = &loop.Approver.Bind(@This(), check).vt },
    calls: usize = 0,
    fn check(self: *@This(), _: loop.CmdCache.Key, _: bool) !void {
        self.calls += 1;
        return error.ApprovalDenied;
    }
};

const pi_order: []const []const u8 = &.{ "read", "bash", "edit", "write" };

fn opts(a: Allocator, reg: @import("../tools.zig").Registry, mode: *Mode, cwd: []const u8, pi: bool) loop.Opts {
    return .{
        .alloc = a,
        .sid = "cb3-session",
        .pi_turns = pi,
        .cwd = cwd,
        .prompt = "test",
        .model = "cb3-model",
        .provider_label = "cb3-provider",
        .provider = undefined,
        .store = undefined,
        .reg = reg,
        .mode = &mode.mode_sink,
    };
}

fn call(id: []const u8, name: []const u8, args: []const u8) providers.ToolCall {
    return .{ .id = id, .name = name, .args = args };
}

fn expectDetails(result: providers.ToolResult, want: ?[]const u8) !void {
    if (want) |text| {
        try std.testing.expectEqualStrings(text, result.details_json orelse return error.TestMissingDetails);
    } else {
        try std.testing.expect(result.details_json == null);
    }
}

// Forward to the real builtin dispatch if resolution ever lets a call through.
// Zero dispatches proves that none of the file handlers can open a path.
const AuthorityDispatch = struct {
    const tools = @import("../tools.zig");

    dispatch: tools.Dispatch = .{ .vt = &tools.Dispatch.Bind(@This(), run).vt },
    inner: *tools.Dispatch,
    calls: usize = 0,

    fn run(self: *@This(), tc: tools.Call, sink: *tools.Sink) anyerror!tools.Result {
        self.calls += 1;
        return self.inner.run(tc, sink);
    }
};

test "c05b-r3-authorities: runTool read write edit refuse Unicode and ACE before file dispatch" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try iog.realpathAlloc(a, tmp.dir, ".");
    var rt = builtin_tools.Runtime.init(.{ .alloc = a, .pi = .{ .order = pi_order } });
    defer rt.deinit();
    var mode: Mode = .{};

    const tools = @import("../tools.zig");
    const entries = try a.dupe(@TypeOf(rt.registry().entries[0]), rt.registry().entries);
    const observed = try a.alloc(AuthorityDispatch, entries.len);
    for (entries, observed) |*entry, *observer| {
        observer.* = .{ .inner = entry.dispatch };
        entry.dispatch = &observer.dispatch;
    }
    const reg = tools.Registry.init(entries);
    // Deliberate refusal, not partial UTS #46/IDNA parity. Decode percent escapes
    // before checking non-ASCII bytes and case-insensitive xn-- labels.
    const paths = [_][]const u8{
        "file://BÜCHER/share/a",
        "file://%C3%BC/share/a",
        "file://K/share/a",
        "file://xn--bcher-kva/share/a",
        "file://XN--BCHER-KVA/share/a",
        "file://host.%78n--bcher-kva/share/a",
        "file://host.%58N--BCHER-KVA/share/a",
        "file://xn--/share/a",
    };
    const cases = [_]struct { name: []const u8, tail: []const u8 }{
        .{ .name = "read", .tail = "" },
        .{ .name = "write", .tail = ",\"content\":\"WRONG\"" },
        .{ .name = "edit", .tail = ",\"oldText\":\"alpha\",\"newText\":\"WRONG\"" },
    };
    for (paths) |path| {
        for (cases) |case| {
            const args = try std.fmt.allocPrint(a, "{{\"path\":\"{s}\"{s}}}", .{ path, case.tail });
            const result = try loop.runTool(opts(a, reg, &mode, cwd, true), call("authority", case.name, args));
            var dispatches: usize = 0;
            for (observed) |observer| dispatches += observer.calls;
            const summary = try std.fmt.allocPrint(a, "is_err={}; output={s}; details={s}; dispatches={d}", .{
                result.is_err,
                result.output,
                result.details_json orelse "null",
                dispatches,
            });
            try (@import("ohsnap"){}).snap(@src(),
                \\[]u8
                \\  "is_err=true; output=tool-failed:UnsupportedFileUrlAuthority; details={}; dispatches=0"
            ).expectEqual(summary);
        }
    }
}

test "CB3 Pi mode: outside paths succeed, tools run without consulting an approver, and Plan mode still refuses" {
    if (builtin.os.tag != .windows) return error.SkipZigTest; // recorded on Windows
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "workspace");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "outside.txt", .data = "outside\n" });
    const workspace = try tmp.dir.openDir(iog.get(), "workspace", .{});
    defer workspace.close(iog.get());
    var guard = try path_guard.CwdGuard.enter(workspace);
    defer guard.deinit();
    const cwd = try iog.realpathAlloc(a, workspace, ".");
    var rt = builtin_tools.Runtime.init(.{ .alloc = a, .pi = .{ .order = pi_order } });
    defer rt.deinit();
    var mode: Mode = .{};
    const reg = rt.registry();

    // CORE-05 owner ruling T3: cwd is a base, not a wall (Pi path-utils.js:42-43).
    const outside = try loop.runTool(opts(a, reg, &mode, cwd, true), call("o1", "read", "{\"path\":\"../outside.txt\"}"));
    try std.testing.expect(!outside.is_err);
    try std.testing.expectEqualStrings("outside\n", outside.output);
    try expectDetails(outside, null);
    const outside_write = try loop.runTool(opts(a, reg, &mode, cwd, true), call("o2", "write", "{\"path\":\"../outside.txt\",\"content\":\"x\"}"));
    try std.testing.expect(!outside_write.is_err);
    try std.testing.expectEqualStrings("Successfully wrote to ../outside.txt", outside_write.output);

    // A tool the profile does not publish is pi-agent-core's "Tool <name> not found".
    const unknown = try loop.runTool(opts(a, reg, &mode, cwd, true), call("u1", "grep", "{\"pattern\":\"x\"}"));
    try std.testing.expect(unknown.is_err);
    try std.testing.expectEqualStrings("Tool grep not found", unknown.output);
    try expectDetails(unknown, "{}");

    // T2: Pi runs tools even with approval context and a denying approver installed.
    var denied: DenyApproval = .{};
    var pi_opts = opts(a, reg, &mode, cwd, true);
    pi_opts.approval = .{ .loc = .{ .cwd = cwd }, .policy = .{ .version = policy.ver_current } };
    pi_opts.approver = &denied.approver;
    const written = try loop.runTool(pi_opts, call("a1", "write", "{\"path\":\"w.txt\",\"content\":\"x\"}"));
    try std.testing.expect(!written.is_err);
    try std.testing.expectEqualStrings("Successfully wrote to w.txt", written.output);
    try expectDetails(written, null);
    // cwd is the workspace subdirectory (CORE-05b), so relative writes land there.
    try std.testing.expectEqualStrings("x", try workspace.readFileAlloc(iog.get(), "w.txt", a, .limited(64)));
    try std.testing.expectEqual(@as(usize, 0), denied.calls);
    const ran = try loop.runTool(pi_opts, call("a2", "bash", "{\"command\":\"echo x > marker.txt\"}"));
    try std.testing.expect(!ran.is_err);
    try std.testing.expectEqualStrings("(no output)", ran.output);
    try expectDetails(ran, null);
    try std.testing.expectEqualStrings("x\n", try workspace.readFileAlloc(iog.get(), "marker.txt", a, .limited(64)));
    try std.testing.expectEqual(@as(usize, 0), denied.calls);

    // Plan mode still blocks a write, before tool code can create this separate target.
    try rt.plan.change(.enter, Publisher{});
    var planned = pi_opts;
    planned.plan = &rt.plan;
    const blocked = try loop.runTool(planned, call("p1", "write", "{\"path\":\"plan-blocked.txt\",\"content\":\"x\"}"));
    try std.testing.expect(blocked.is_err);
    // `pi-plan` 0.1.1's `tool_call` reason for write and edit
    // (`.pi-ref/packages/pi-plan@0.1.1/extensions/plan/index.ts:170`).
    try std.testing.expectEqualStrings("Plan mode active. File modifications blocked. Use /plan to disable.", blocked.output);
    try expectDetails(blocked, "{}");
    try std.testing.expectError(error.FileNotFound, workspace.access(iog.get(), "plan-blocked.txt", .{}));
    try std.testing.expectEqual(@as(usize, 0), denied.calls);
}

test "CB3 Pi mode: runTool refuses over-limit edits without applying the legacy pair" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.writeFile(tmp.dir, "kept.txt", "alpha\n");
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
    var rt = builtin_tools.Runtime.init(.{ .alloc = alloc, .pi = .{ .order = pi_order } });
    defer rt.deinit();
    var mode: Mode = .{};
    var raw: std.Io.Writer.Allocating = .init(alloc);
    defer raw.deinit();
    try raw.writer.writeAll("{\"path\":\"kept.txt\",\"oldText\":\"alpha\",\"newText\":\"WRONG\",\"edits\":\"");
    // Beyond todo_input's depth limit of 32, inside an otherwise shallow JSON call.
    for (0..40) |_| try raw.writer.writeByte('[');
    try raw.writer.writeByte('0');
    for (0..40) |_| try raw.writer.writeByte(']');
    try raw.writer.writeAll("\"}");
    const result = try loop.runTool(opts(alloc, rt.registry(), &mode, cwd, true), call("over-limit", "edit", raw.written()));
    const kept = try tmp.dir.readFileAlloc(iog.get(), "kept.txt", alloc, .limited(64));
    const summary = try std.fmt.allocPrint(alloc, "refused={}; schema_refusal={}; details={s}; file={s}", .{
        result.is_err,
        std.mem.startsWith(u8, result.output, "Validation failed for tool \"edit\""),
        result.details_json orelse "null",
        kept,
    });
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "refused=true; schema_refusal=true; details={}; file=alpha
        \\"
    ).expectEqual(summary);
}

test "CB3 Pi mode: bash in Plan mode is the read-only shell, with Pi's output handling" {
    if (builtin.os.tag != .windows) return error.SkipZigTest; // recorded on Windows
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var guard = try path_guard.CwdGuard.enter(tmp.dir);
    defer guard.deinit();
    const cwd = try iog.realpathAlloc(a, tmp.dir, ".");
    try iog.writeFile(tmp.dir, "plan.txt", "plan-content\n");
    var rt = builtin_tools.Runtime.init(.{ .alloc = a, .pi = .{ .order = pi_order } });
    defer rt.deinit();
    var mode: Mode = .{};
    try rt.plan.change(.enter, Publisher{});
    var planned = opts(a, rt.registry(), &mode, cwd, true);
    planned.plan = &rt.plan;
    const read = try loop.runTool(planned, call("b1", "bash", "{\"command\":\"Get-Content -LiteralPath 'plan.txt'\"}"));
    try std.testing.expect(!read.is_err);
    try std.testing.expect(std.mem.startsWith(u8, read.output, "plan-content"));
    try expectDetails(read, null);
    const write = try loop.runTool(planned, call("b2", "bash", "{\"command\":\"Set-Content -LiteralPath 'plan.txt' -Value x\"}"));
    try std.testing.expect(write.is_err);
    const kept = try tmp.dir.readFileAlloc(iog.get(), "plan.txt", a, .limited(64));
    try std.testing.expectEqualStrings("plan-content\n", kept);
}

test "CB3 native mode keeps its own answers" {
    if (builtin.os.tag != .windows) return error.SkipZigTest; // recorded on Windows
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var guard = try path_guard.CwdGuard.enter(tmp.dir);
    defer guard.deinit();
    const cwd = try iog.realpathAlloc(a, tmp.dir, ".");
    var rt = builtin_tools.Runtime.init(.{ .alloc = a });
    defer rt.deinit();
    var mode: Mode = .{};
    const reg = rt.registry();

    const missing = try loop.runTool(opts(a, reg, &mode, cwd, false), call("n1", "read", "{\"path\":\"none.txt\"}"));
    try std.testing.expect(missing.is_err);
    try std.testing.expectEqualStrings("tool-failed:NotFound", missing.output);
    try expectDetails(missing, null);
    const unknown = try loop.runTool(opts(a, reg, &mode, cwd, false), call("n2", "nope", "{}"));
    try std.testing.expectEqualStrings("tool-not-found:nope", unknown.output);
    try expectDetails(unknown, null);

    // Native edit: pz's own parser refuses the legacy pair, and refuses a file larger than the output cap.
    try iog.writeFile(tmp.dir, "a.txt", "alpha\nbeta\n");
    const legacy = try loop.runTool(opts(a, reg, &mode, cwd, false), call("n3", "edit", "{\"path\":\"a.txt\",\"oldText\":\"beta\",\"newText\":\"B\"}"));
    try std.testing.expectEqualStrings("invalid tool arguments for edit", legacy.output);
    var big: std.ArrayList(u8) = .empty;
    var line: usize = 0;
    while (big.items.len < 100 * 1024) : (line += 1) try big.print(a, "line {d}\n", .{line});
    try iog.writeFile(tmp.dir, "big.txt", big.items);
    const too_large = try loop.runTool(opts(a, reg, &mode, cwd, false), call("n4", "edit", "{\"path\":\"big.txt\",\"edits\":[{\"oldText\":\"line 9\",\"newText\":\"nine\"}]}"));
    try std.testing.expectEqualStrings("tool-failed:TooLarge", too_large.output);

    // Native bash takes pz's `cmd`, not Pi's `command`.
    const pz_shape = try loop.runTool(opts(a, reg, &mode, cwd, false), call("n5", "bash", "{\"cmd\":\"echo native\"}"));
    try std.testing.expect(!pz_shape.is_err);
    try std.testing.expectEqualStrings("native\n", pz_shape.output);
    const pi_shape = try loop.runTool(opts(a, reg, &mode, cwd, false), call("n6", "bash", "{\"command\":\"echo native\"}"));
    try std.testing.expectEqualStrings("invalid tool arguments for bash", pi_shape.output);

    // A PNG is text to native read, and an image to Pi's.
    const png = pngHeader(1, 1);
    try iog.writeFile(tmp.dir, "p.png", &png);
    const native_png = try loop.runTool(opts(a, reg, &mode, cwd, false), call("n7", "read", "{\"path\":\"p.png\"}"));
    try std.testing.expectEqual(@as(usize, 0), native_png.images.len);
    try std.testing.expect(!std.mem.startsWith(u8, native_png.output, "Read image file"));
}

/// A minimal JPEG: SOI, JFIF header, SOF0 (3x2), EOI.
const jpeg_3x2 = [_]u8{
    0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10, 'J',  'F',  'I',  'F',  0x00, 0x01, 0x01, 0x00, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00,
    0xff, 0xc0, 0x00, 0x0b, 0x08, 0x00, 0x02, 0x00, 0x03, 0x01, 0x01, 0x11, 0x00, 0xff, 0xd9,
};

/// RIFF/WEBP with a lossy `VP8 ` chunk of 5x7.
const webp_5x7 = [_]u8{ 'R', 'I', 'F', 'F', 0x16, 0, 0, 0, 'W', 'E', 'B', 'P', 'V', 'P', '8', ' ', 0x0a, 0, 0, 0, 0x10, 0x02, 0x00, 0x9d, 0x01, 0x2a, 0x05, 0x00, 0x07, 0x00 };

fn pngHeader(comptime w: u32, comptime h: u32) [41]u8 {
    var out: [41]u8 = undefined;
    @memcpy(out[0..8], &[_]u8{ 0x89, 'P', 'N', 'G', 0x0d, 0x0a, 0x1a, 0x0a });
    std.mem.writeInt(u32, out[8..12], 13, .big);
    @memcpy(out[12..16], "IHDR");
    std.mem.writeInt(u32, out[16..20], w, .big);
    std.mem.writeInt(u32, out[20..24], h, .big);
    @memcpy(out[24..29], &[_]u8{ 8, 6, 0, 0, 0 });
    @memcpy(out[29..33], &[_]u8{ 0, 0, 0, 0 });
    std.mem.writeInt(u32, out[33..37], 0, .big);
    @memcpy(out[37..41], "IDAT");
    return out;
}

/// A real 1x1 PNG, one grey pixel, its picture data one stored deflate block.
/// The Pi read path decodes a picture before it looks at the limits, as Photon
/// decodes it for Pi (`image-resize-core.js:46`), so a header alone
/// (`pngHeader`) is refused; a test that expects the picture to be sent needs
/// one that decodes.
fn tinyPng() [73]u8 {
    @setEvalBranchQuota(20_000);
    const raw = [_]u8{ 0, 0x80, 0x80, 0x80, 0xff }; // filter byte, then red, green, blue, alpha
    var out: [73]u8 = undefined;
    @memcpy(out[0..8], &[_]u8{ 0x89, 'P', 'N', 'G', 0x0d, 0x0a, 0x1a, 0x0a });
    std.mem.writeInt(u32, out[8..12], 13, .big);
    @memcpy(out[12..16], "IHDR");
    std.mem.writeInt(u32, out[16..20], 1, .big);
    std.mem.writeInt(u32, out[20..24], 1, .big);
    @memcpy(out[24..29], &[_]u8{ 8, 6, 0, 0, 0 });
    std.mem.writeInt(u32, out[29..33], std.hash.Crc32.hash(out[12..29]), .big);
    std.mem.writeInt(u32, out[33..37], 16, .big);
    @memcpy(out[37..41], "IDAT");
    // zlib header, then a final stored block of 5 bytes (LEN, ~LEN), then the bytes.
    @memcpy(out[41..48], &[_]u8{ 0x78, 0x01, 0x01, 0x05, 0x00, 0xfa, 0xff });
    @memcpy(out[48..53], &raw);
    var a: u32 = 1;
    var b: u32 = 0;
    for (raw) |c| {
        a = (a + c) % 65521;
        b = (b + a) % 65521;
    }
    std.mem.writeInt(u32, out[53..57], (b << 16) | a, .big);
    std.mem.writeInt(u32, out[57..61], std.hash.Crc32.hash(out[37..57]), .big);
    std.mem.writeInt(u32, out[61..65], 0, .big);
    @memcpy(out[65..69], "IEND");
    std.mem.writeInt(u32, out[69..73], std.hash.Crc32.hash(out[65..69]), .big);
    return out;
}

/// A BMP header: 24 bits per pixel, one plane.
const bmp_header = [_]u8{ 'B', 'M', 0, 0, 0, 0, 0, 0, 0, 0, 54, 0, 0, 0, 40, 0, 0, 0, 2, 0, 0, 0, 2, 0, 0, 0, 1, 0, 24, 0 };

test "CB3 read in Pi mode: which images are sent, and what pz says about the ones it cannot process" {
    if (builtin.os.tag != .windows) return error.SkipZigTest; // recorded on Windows
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var guard = try path_guard.CwdGuard.enter(tmp.dir);
    defer guard.deinit();
    const cwd = try iog.realpathAlloc(a, tmp.dir, ".");
    const wide = pngHeader(3000, 10);
    const edge_pixels = try a.alloc(u8, 1999 * 2000 * 4);
    @memset(edge_pixels, 0x80);
    const small = try pi_image.encodePng(a, 1999, 2000, edge_pixels);
    const short = [_]u8{ 0x89, 'P', 'N', 'G', 0x0d, 0x0a, 0x1a, 0x0a, 0, 0, 0, 13, 'I', 'H', 'D', 'R' };
    // A real JPEG, which the reader decodes and Pi sends as it is. `a.jpg` below
    // is a header without a scan: `image_jpeg.decodeBytes` refuses it, as Photon
    // refuses it for Pi (`image-resize-core.js:46`), so it is not sent.
    // `a.webp` is the same for WebP: a lossy header without a frame, which
    // libwebp (`image_webp.decodeRgba`) refuses as Photon does.
    const pixels = try a.alloc(u8, 3 * 2 * 4);
    @memset(pixels, 0xf0);
    const ok_jpeg = (try image_jpeg.encodeJpeg(a, 3, 2, pixels, 90)) orelse return error.TestUnexpectedResult;
    const files = [_]struct { name: []const u8, bytes: []const u8 }{
        .{ .name = "a.jpg", .bytes = &jpeg_3x2 },
        .{ .name = "ok.jpg", .bytes = ok_jpeg },
        .{ .name = "a.webp", .bytes = &webp_5x7 },
        .{ .name = "wide.png", .bytes = &wide },
        .{ .name = "edge.png", .bytes = small },
        .{ .name = "short.png", .bytes = &short },
        .{ .name = "a.bmp", .bytes = &bmp_header },
    };
    for (files) |f| try iog.writeFile(tmp.dir, f.name, f.bytes);

    var vision = builtin_tools.Runtime.init(.{ .alloc = a, .pi = .{ .order = pi_order } });
    defer vision.deinit();
    var text_only = builtin_tools.Runtime.init(.{ .alloc = a, .pi = .{ .order = pi_order, .image_input = false } });
    defer text_only.deinit();
    var mode: Mode = .{};
    const note = "\n[Current model does not support images. The image will be omitted from this request.]";
    // Pi's own words (`image-process.js`): a picture pz cannot shrink or convert is not sent.
    const resize = "\n[Image omitted: could not be resized below the inline image size limit.]";
    const convert = "\n[Image omitted: could not be converted to a supported inline image format.]";
    const unreadable = "\n[Image omitted: could not be resized below the inline image size limit.]";
    const Case = struct { file: []const u8, text: []const u8, sent: bool };
    const cases = [_]Case{
        .{ .file = "ok.jpg", .text = "Read image file [image/jpeg]", .sent = true },
        .{ .file = "a.jpg", .text = "Read image file [image/jpeg]" ++ unreadable, .sent = false },
        .{ .file = "a.webp", .text = "Read image file [image/webp]" ++ unreadable, .sent = false },
        .{ .file = "edge.png", .text = "Read image file [image/png]", .sent = true },
        .{ .file = "wide.png", .text = "Read image file [image/png]" ++ resize, .sent = false },
        .{ .file = "short.png", .text = "Read image file [image/png]" ++ unreadable, .sent = false },
        .{ .file = "a.bmp", .text = "Read image file [image/bmp]" ++ convert, .sent = false },
    };
    for (cases) |case| {
        const args = try std.fmt.allocPrint(a, "{{\"path\":\"{s}\"}}", .{case.file});
        const seen = try loop.runTool(opts(a, vision.registry(), &mode, cwd, true), call("i1", "read", args));
        try std.testing.expect(!seen.is_err);
        try std.testing.expectEqualStrings(case.text, seen.output);
        try std.testing.expectEqual(@as(usize, @intFromBool(case.sent)), seen.images.len);
        if (case.sent) {
            const original = for (files) |f| {
                if (std.mem.eql(u8, f.name, case.file)) break f.bytes;
            } else return error.TestUnexpectedResult;
            const dec = std.base64.standard.Decoder;
            const back = try a.alloc(u8, try dec.calcSizeForSlice(seen.images[0].data));
            try dec.decode(back, seen.images[0].data);
            try std.testing.expectEqualSlices(u8, original, back);
        }
        const blind = try loop.runTool(opts(a, text_only.registry(), &mode, cwd, true), call("i2", "read", args));
        const want = try std.fmt.allocPrint(a, "{s}{s}", .{ case.text, note });
        try std.testing.expectEqualStrings(want, blind.output);
        try std.testing.expectEqual(@as(usize, @intFromBool(case.sent)), blind.images.len);
    }
}

test "CB3 read in Pi mode: ~ is the home directory the app names, and an empty working directory is the process's" {
    if (builtin.os.tag != .windows) return error.SkipZigTest; // recorded on Windows
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var guard = try path_guard.CwdGuard.enter(tmp.dir);
    defer guard.deinit();
    const cwd = try iog.realpathAlloc(a, tmp.dir, ".");
    try iog.makePath(tmp.dir, "home");
    try iog.writeFile(tmp.dir, "home/note.txt", "in the home\n");
    try iog.writeFile(tmp.dir, "here.txt", "here\n");
    var rt = builtin_tools.Runtime.init(.{ .alloc = a, .pi = .{ .order = pi_order } });
    defer rt.deinit();
    var mode: Mode = .{};
    var with_home = opts(a, rt.registry(), &mode, cwd, true);
    with_home.pi_env = .{ .home = try std.fmt.allocPrint(a, "{s}{c}home", .{ cwd, std.fs.path.sep }) };
    const home = try loop.runTool(with_home, call("h1", "read", "{\"path\":\"~/note.txt\"}"));
    try std.testing.expectEqualStrings("in the home\n", home.output);
    var no_cwd = opts(a, rt.registry(), &mode, "", true);
    no_cwd.cwd = "";
    const here = try loop.runTool(no_cwd, call("h2", "read", "{\"path\":\"here.txt\"}"));
    try std.testing.expectEqualStrings("here\n", here.output);
}

fn nowNs() u64 {
    return @intCast(std.Io.Clock.now(.awake, iog.get()).nanoseconds);
}

test "CB3 bash in Pi mode: a descendant that keeps the pipe open does not hold the result back" {
    if (builtin.os.tag != .windows) return error.SkipZigTest; // recorded on Windows
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var guard = try path_guard.CwdGuard.enter(tmp.dir);
    defer guard.deinit();
    const cwd = try iog.realpathAlloc(a, tmp.dir, ".");
    var rt = builtin_tools.Runtime.init(.{ .alloc = a, .pi = .{ .order = pi_order } });
    defer rt.deinit();
    var mode: Mode = .{};
    const started = nowNs();
    const result = try loop.runTool(opts(a, rt.registry(), &mode, cwd, true), call("g1", "bash", "{\"command\":\"sleep 6 & echo done\"}"));
    const elapsed_ms = (nowNs() - started) / std.time.ns_per_ms;
    try std.testing.expect(!result.is_err);
    try std.testing.expectEqualStrings("done\n", result.output);
    // The background sleep holds the pipe for six seconds; Pi stops waiting 100 ms after the shell exits.
    try std.testing.expect(elapsed_ms < 4500);
}

test "CB3 bash in Pi mode: a timeout ends the command and its children promptly, with the output so far" {
    if (builtin.os.tag != .windows) return error.SkipZigTest; // recorded on Windows
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var guard = try path_guard.CwdGuard.enter(tmp.dir);
    defer guard.deinit();
    const cwd = try iog.realpathAlloc(a, tmp.dir, ".");
    var rt = builtin_tools.Runtime.init(.{ .alloc = a, .pi = .{ .order = pi_order } });
    defer rt.deinit();
    var mode: Mode = .{};
    const started = nowNs();
    const result = try loop.runTool(opts(a, rt.registry(), &mode, cwd, true), call("t1", "bash", "{\"command\":\"echo first; sleep 20\",\"timeout\":2}"));
    const elapsed_ms = (nowNs() - started) / std.time.ns_per_ms;
    try std.testing.expect(result.is_err);
    try std.testing.expect(std.mem.endsWith(u8, result.output, "Command timed out after 2 seconds"));
    try expectDetails(result, "{}");
    try std.testing.expect(elapsed_ms < 10000);
}

test "CB3 bash in Pi mode: the exit code is shown as the operating system gives it" {
    if (builtin.os.tag != .windows) return error.SkipZigTest; // recorded on Windows
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var guard = try path_guard.CwdGuard.enter(tmp.dir);
    defer guard.deinit();
    const cwd = try iog.realpathAlloc(a, tmp.dir, ".");
    var rt = builtin_tools.Runtime.init(.{ .alloc = a, .pi = .{ .order = pi_order } });
    defer rt.deinit();
    var mode: Mode = .{};
    const result = try loop.runTool(opts(a, rt.registry(), &mode, cwd, true), call("e1", "bash", "{\"command\":\"exit 255\"}"));
    try std.testing.expectEqualStrings("(no output)\n\nCommand exited with code 255", result.output);
}

test "CB3 an image that read returns reaches the model, the session and the history, and leaks nothing" {
    if (builtin.os.tag != .windows) return error.SkipZigTest; // recorded on Windows
    const alloc = std.testing.allocator;
    const session = @import("../session.zig");
    const Store = struct {
        session_store: session.SessionStore = .{ .vt = &session.SessionStore.Bind(@This(), append, replay, deinit).vt },
        tool_results: usize = 0,
        images: usize = 0,
        mime_ok: bool = false,
        fn append(self: *@This(), _: []const u8, ev: session.Event) !void {
            switch (ev.data) {
                .tool_result => |tr| {
                    self.tool_results += 1;
                    if (tr.images) |list| {
                        self.images += list.len;
                        self.mime_ok = list.len == 1 and std.mem.eql(u8, list[0].mime_type, "image/png");
                    }
                },
                else => {},
            }
        }
        fn replay(_: *@This(), _: []const u8) !*session.Reader {
            return error.FileNotFound;
        }
        fn deinit(_: *@This()) void {}
    };
    const Stream = struct {
        stream: providers.Stream = .{ .vt = &providers.Stream.Bind(@This(), next, deinit).vt },
        evs: []const providers.Event = &.{},
        idx: usize = 0,
        fn next(self: *@This()) !?providers.Event {
            if (self.idx >= self.evs.len) return null;
            defer self.idx += 1;
            return self.evs[self.idx];
        }
        fn deinit(_: *@This()) void {}
    };
    const Provider = struct {
        provider: providers.Provider = .{ .vt = &providers.Provider.Bind(@This(), start).vt },
        stream: Stream = .{},
        starts: usize = 0,
        seen_images: usize = 0,
        saw_text: bool = false,
        const first = [_]providers.Event{
            .{ .tool_call = .{ .id = "call-img", .name = "read", .args = "{\"path\":\"p.png\"}" } },
            .{ .stop = .{ .reason = .tool } },
        };
        const second = [_]providers.Event{
            .{ .text = "seen" },
            .{ .stop = .{ .reason = .done } },
        };
        fn start(self: *@This(), req: providers.Request) !*providers.Stream {
            self.starts += 1;
            if (self.starts == 2) {
                for (req.msgs) |msg| for (msg.parts) |part| switch (part) {
                    .image => self.seen_images += 1,
                    .tool_result => |tr| if (std.mem.indexOf(u8, tr.output, "Read image file [image/png]") != null) {
                        self.saw_text = true;
                    },
                    else => {},
                };
            }
            self.stream = .{ .evs = if (self.starts == 1) &first else &second };
            return &self.stream.stream;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var guard = try path_guard.CwdGuard.enter(tmp.dir);
    defer guard.deinit();
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);
    const png = tinyPng();
    try iog.writeFile(tmp.dir, "p.png", &png);
    var rt = builtin_tools.Runtime.init(.{ .alloc = alloc, .pi = .{ .order = pi_order } });
    defer rt.deinit();
    var mode: Mode = .{};
    var store: Store = .{};
    var provider: Provider = .{};
    const out = try loop.run(.{
        .alloc = alloc,
        .sid = "cb3-image",
        .pi_turns = true,
        .cwd = cwd,
        .prompt = "look",
        .model = "m",
        .provider = &provider.provider,
        .store = &store.session_store,
        .reg = rt.registry(),
        .mode = &mode.mode_sink,
        .max_turns = 4,
    });
    try std.testing.expectEqual(@as(u32, 1), out.tool_calls);
    try std.testing.expectEqual(@as(usize, 2), provider.starts);
    // The second request carries the tool result's text and the picture, once.
    try std.testing.expect(provider.saw_text);
    try std.testing.expectEqual(@as(usize, 1), provider.seen_images);
    try std.testing.expectEqual(@as(usize, 1), store.tool_results);
    try std.testing.expectEqual(@as(usize, 1), store.images);
    try std.testing.expect(store.mime_ok);
}

extern "kernel32" fn SetEnvironmentVariableW(name: [*:0]const u16, value: ?[*:0]const u16) callconv(.winapi) c_int;

/// Sets process environment variables for one test and puts every one of them back, value or absence.
const ProcessEnv = struct {
    alloc: Allocator,
    before: std.process.Environ.Map,
    names: std.ArrayListUnmanaged([]u8) = .empty,

    fn init(alloc: Allocator) !ProcessEnv {
        return .{ .alloc = alloc, .before = try iog.environMap(alloc) };
    }

    /// Delete a variable for the duration of the test, restoring it afterwards. The Pi
    /// marker is part of the fixture's own state: inheriting it from a Pi-launched test
    /// process must not turn the native "scrubbed" expectation into a failure.
    fn remove(self: *ProcessEnv, name: []const u8) !void {
        try self.names.append(self.alloc, try self.alloc.dupe(u8, name));
        try self.write(name, null);
    }

    fn put(self: *ProcessEnv, name: []const u8, value: []const u8) !void {
        try self.names.append(self.alloc, try self.alloc.dupe(u8, name));
        try self.write(name, value);
    }

    fn write(self: *ProcessEnv, name: []const u8, value: ?[]const u8) !void {
        const name_w = try std.unicode.utf8ToUtf16LeAllocZ(self.alloc, name);
        defer self.alloc.free(name_w);
        const value_w = if (value) |text| try std.unicode.utf8ToUtf16LeAllocZ(self.alloc, text) else null;
        defer if (value_w) |w| self.alloc.free(w);
        if (SetEnvironmentVariableW(name_w.ptr, if (value_w) |w| w.ptr else null) == 0) return error.SetEnvironmentFailed;
    }

    fn deinit(self: *ProcessEnv) void {
        for (self.names.items) |name| {
            self.write(name, self.before.get(name)) catch |err| std.debug.panic("test environment {s} was not restored: {s}", .{ name, @errorName(err) });
            self.alloc.free(name);
        }
        self.names.deinit(self.alloc);
        self.before.deinit();
    }
};

/// A Git layout inside the test's own temp directory whose Git Bash is the env-dump helper that build.zig builds
/// (`<tmp>/pf/Git/bin/bash.exe`), with the process environment pointed at it: Pi looks in `%ProgramFiles%\Git\bin`
/// first, native finds `bash.exe` on PATH first. Nothing of the real Git install or user profile is touched.
const SyntheticGit = struct {
    env: ProcessEnv,
    cwd: []const u8,
    /// PATH as the helper's parent has it: the synthetic Git bin, then what PATH was.
    parent_path: []const u8,

    fn init(a: Allocator, scratch: Allocator, tmp: *std.testing.TmpDir) !SyntheticGit {
        try tmp.dir.createDirPath(iog.get(), "pf/Git/bin");
        const cwd = try iog.realpathAlloc(scratch, tmp.dir, ".");
        const git_bin = try std.fs.path.join(scratch, &.{ cwd, "pf", "Git", "bin" });
        const fake_bash = try std.fs.path.join(scratch, &.{ git_bin, "bash.exe" });
        // copyFileAbsolute asserts an absolute source; the build option is whatever LazyPath
        // resolved to, which is relative on this build.
        const helper_abs = try iog.realpathAlloc(scratch, iog.cwd(), build_options.env_dump_child_path);
        defer scratch.free(helper_abs);
        try std.Io.Dir.copyFileAbsolute(helper_abs, fake_bash, iog.get(), .{});
        var env = try ProcessEnv.init(a);
        errdefer env.deinit();
        try env.remove("PI_CODING_AGENT");
        const parent_path = try std.fmt.allocPrint(scratch, "{s};{s}", .{ git_bin, env.before.get("PATH") orelse "" });
        try env.put("ProgramFiles", try std.fs.path.join(scratch, &.{ cwd, "pf" }));
        try env.put("PATH", parent_path);
        return .{ .env = env, .cwd = cwd, .parent_path = parent_path };
    }

    fn deinit(self: *SyntheticGit) void {
        self.env.deinit();
    }
};

/// The value of `name` in the env-dump helper's output (one NAME=VALUE per line), names compared without case.
fn dumpedValue(text: []const u8, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        if (std.ascii.eqlIgnoreCase(line[0..eq], name)) return std.mem.trimEnd(u8, line[eq + 1 ..], "\r");
    }
    return null;
}

test "CB3 env-dump child: Pi bash passes the parent environment, puts the profile bin first on PATH and sets Pi's markers; native scrubs" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    // The synthetic Git Bash is the env-dump helper (src/test/env_dump_child.zig). build.zig builds it and passes its
    // path as the build option env_dump_child_path; a scoped test build without that option skips this test, and one
    // that declares it (a build_options decl pointing at a build of the helper) runs it.
    if (comptime !@hasDecl(build_options, "env_dump_child_path")) return error.SkipZigTest;
    // Pi utils/shell.js:115-126 (getShellEnv: process.env plus the managed bin dir first on PATH, unless already
    // there) and cli/setup.js:5-6 (AI_AGENT=pi, PI_CODING_AGENT=true); core/tools/bash.js:50-56 spawns with that env.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var git = try SyntheticGit.init(std.testing.allocator, a, &tmp);
    defer git.deinit();
    try git.env.put("OPENAI_API_KEY", "synthetic-c05b-secret"); // a name sandbox.scrubEnv removes
    try git.env.put("PZ_C05B_PARENT_MARK", "kept");
    try git.env.put("AI_AGENT", "parent-value"); // Pi replaces it; native leaves it alone

    var guard = try path_guard.CwdGuard.enter(tmp.dir);
    defer guard.deinit();
    var mode: Mode = .{};
    const bin_dir = "C:/agent\\bin";
    var pi_rt = builtin_tools.Runtime.init(.{ .alloc = a, .pi = .{ .order = pi_order, .bin_dir = bin_dir } });
    defer pi_rt.deinit();
    const pi_out = try loop.runTool(opts(a, pi_rt.registry(), &mode, git.cwd, true), call("t4-pi", "bash", "{\"command\":\"the helper ignores this\"}"));
    var native_rt = builtin_tools.Runtime.init(.{ .alloc = a });
    defer native_rt.deinit();
    const native_out = try loop.runTool(opts(a, native_rt.registry(), &mode, git.cwd, false), call("t4-native", "bash", "{\"cmd\":\"the helper ignores this\"}"));

    var report: std.Io.Writer.Allocating = .init(a);
    for ([_]struct { label: []const u8, out: providers.ToolResult }{
        .{ .label = "pi", .out = pi_out },
        .{ .label = "native", .out = native_out },
    }) |row| {
        const path = dumpedValue(row.out.output, "PATH") orelse "<absent>";
        const bin_first = std.mem.startsWith(u8, path, bin_dir ++ ";");
        const rest = if (bin_first) path[bin_dir.len + 1 ..] else path;
        try report.writer.print(
            "{s}: is_err={} OPENAI_API_KEY={s} PZ_C05B_PARENT_MARK={s} AI_AGENT={s} PI_CODING_AGENT={s} profile_bin_first={} path_after_bin_is_parent_path={}\n",
            .{
                row.label,
                row.out.is_err,
                dumpedValue(row.out.output, "OPENAI_API_KEY") orelse "<absent>",
                dumpedValue(row.out.output, "PZ_C05B_PARENT_MARK") orelse "<absent>",
                dumpedValue(row.out.output, "AI_AGENT") orelse "<absent>",
                dumpedValue(row.out.output, "PI_CODING_AGENT") orelse "<absent>",
                bin_first,
                std.mem.eql(u8, rest, git.parent_path),
            },
        );
    }
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "pi: is_err=false OPENAI_API_KEY=synthetic-c05b-secret PZ_C05B_PARENT_MARK=kept AI_AGENT=pi PI_CODING_AGENT=true profile_bin_first=true path_after_bin_is_parent_path=true
        \\native: is_err=false OPENAI_API_KEY=<absent> PZ_C05B_PARENT_MARK=kept AI_AGENT=parent-value PI_CODING_AGENT=<absent> profile_bin_first=false path_after_bin_is_parent_path=true
        \\"
    ).expectEqual(report.written());
}

test "CB3 env-dump child: the protected-command scanner runs in Pi mode only under an explicit pz policy, in native mode always" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    if (comptime !@hasDecl(build_options, "env_dump_child_path")) return error.SkipZigTest;
    // Owner ruling T4: "the protected-command scanner runs only under an explicit pz policy" (Pi has none).
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var git = try SyntheticGit.init(std.testing.allocator, a, &tmp);
    defer git.deinit();
    var guard = try path_guard.CwdGuard.enter(tmp.dir);
    defer guard.deinit();
    var mode: Mode = .{};
    const explicit: policy.Resolved = .{ .doc = .{ .rules = &.{} }, .hash_hex = @splat('0'), .has_files = true, .locked = false };
    const rows = [_]struct { label: []const u8, pi: bool, policy: ?*const policy.Resolved }{
        .{ .label = "pi, no policy file", .pi = true, .policy = null },
        .{ .label = "pi, explicit policy file", .pi = true, .policy = &explicit },
        .{ .label = "native, no policy file", .pi = false, .policy = null },
    };
    var report: std.Io.Writer.Allocating = .init(a);
    for (rows) |row| {
        var rt = builtin_tools.Runtime.init(.{ .alloc = a, .pi = if (row.pi) .{ .order = pi_order } else null, .file_policy = row.policy });
        defer rt.deinit();
        // `.pz/settings.json` is protected state: the scanner refuses a command that reads it.
        const args = if (row.pi) "{\"command\":\"cat ./.pz/settings.json\"}" else "{\"cmd\":\"cat ./.pz/settings.json\"}";
        const out = try loop.runTool(opts(a, rt.registry(), &mode, git.cwd, row.pi), call("t4-scan", "bash", args));
        const ran = dumpedValue(out.output, "ProgramFiles") != null;
        try report.writer.print("{s}: is_err={} child_ran={} output={s}\n", .{ row.label, out.is_err, ran, if (ran) "<environment dump>" else out.output });
    }
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "pi, no policy file: is_err=false child_ran=true output=<environment dump>
        \\pi, explicit policy file: is_err=true child_ran=false output=tool-failed:Denied
        \\native, no policy file: is_err=true child_ran=false output=tool-failed:Denied
        \\"
    ).expectEqual(report.written());
}

test "CB3 bash in Pi mode: PI_SESSION_FILE names the session file of a persisted run, and only of one" {
    if (builtin.os.tag != .windows) return error.SkipZigTest; // recorded on Windows
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var guard = try path_guard.CwdGuard.enter(tmp.dir);
    defer guard.deinit();
    const cwd = try iog.realpathAlloc(a, tmp.dir, ".");
    var mode: Mode = .{};
    const dir = try std.fmt.allocPrint(a, "{s}{c}sessions", .{ cwd, std.fs.path.sep });
    var persisted = builtin_tools.Runtime.init(.{ .alloc = a, .pi = .{ .order = pi_order, .session_dir = dir } });
    defer persisted.deinit();
    const seen = try loop.runTool(opts(a, persisted.registry(), &mode, cwd, true), call("f1", "bash", "{\"command\":\"echo ${PI_SESSION_FILE-unset}\"}"));
    const want = try std.fmt.allocPrint(a, "{s}{c}cb3-session.jsonl\n", .{ dir, std.fs.path.sep });
    try std.testing.expectEqualStrings(want, seen.output);
    var ephemeral = builtin_tools.Runtime.init(.{ .alloc = a, .pi = .{ .order = pi_order } });
    defer ephemeral.deinit();
    const unset = try loop.runTool(opts(a, ephemeral.registry(), &mode, cwd, true), call("f2", "bash", "{\"command\":\"echo ${PI_SESSION_FILE-unset}\"}"));
    try std.testing.expectEqualStrings("unset\n", unset.output);
}

test "CB3 Pi mode: policy and tool see the canonical path without consulting an approver" {
    if (builtin.os.tag != .windows) return error.SkipZigTest; // recorded on Windows
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var guard = try path_guard.CwdGuard.enter(tmp.dir);
    defer guard.deinit();
    const cwd = try iog.realpathAlloc(a, tmp.dir, ".");
    var rt = builtin_tools.Runtime.init(.{ .alloc = a, .pi = .{ .order = pi_order } });
    defer rt.deinit();
    var mode: Mode = .{};
    const Auth = struct {
        tool_auth: loop.ToolAuth = .{ .vt = &loop.ToolAuth.Bind(@This(), check).vt },
        seen: [3][]const u8 = .{ "", "", "" },
        count: usize = 0,
        fn check(self: *@This(), _: []const u8, _: []const u8, _: @import("../tools.zig").Kind, _: []const u8, parsed: @import("../tools.zig").Call.Args) anyerror!void {
            const path = switch (parsed) {
                .read => |args| args.path,
                .write => |args| args.path,
                .edit => |args| args.path,
                else => return,
            };
            if (self.count < self.seen.len) self.seen[self.count] = path;
            self.count += 1;
        }
    };
    var auth: Auth = .{};
    var denied: DenyApproval = .{};
    var checked = opts(a, rt.registry(), &mode, cwd, true);
    checked.tool_auth = &auth.tool_auth;
    checked.approval = .{ .loc = .{ .cwd = cwd }, .policy = .{ .version = policy.ver_current } };
    checked.approver = &denied.approver;
    // Spellings that name a.txt: `@`, `..` inside the tree, a Windows or Git Bash path with the working directory in front.
    try iog.writeFile(tmp.dir, "a.txt", "alpha\n");
    const first = try loop.runTool(checked, call("c1", "read", "{\"path\":\"@sub/../a.txt\"}"));
    try std.testing.expectEqualStrings("alpha\n", first.output);
    const second = try loop.runTool(checked, call("c2", "write", "{\"path\":\"./b/../b.txt\",\"content\":\"x\"}"));
    // The result names the file the way the model did.
    try std.testing.expectEqualStrings("Successfully wrote to ./b/../b.txt", second.output);
    const third = try loop.runTool(checked, call("c3", "edit", "{\"path\":\"@a.txt\",\"edits\":[{\"oldText\":\"alpha\",\"newText\":\"beta\"}]}"));
    try std.testing.expectEqualStrings("Successfully replaced 1 block(s) in @a.txt.", third.output);
    try std.testing.expectEqual(@as(usize, 3), auth.count);
    try std.testing.expectEqualStrings("a.txt", auth.seen[0]);
    try std.testing.expectEqualStrings("b.txt", auth.seen[1]);
    try std.testing.expectEqualStrings("a.txt", auth.seen[2]);
    // A path the model names `pi` in its arguments does not change what the tool reports.
    const spoof = try loop.runTool(opts(a, rt.registry(), &mode, cwd, true), call("c4", "write", "{\"path\":\"c.txt\",\"content\":\"x\",\"pi\":{\"shown\":\"lie\",\"abs\":\"elsewhere\"}}"));
    try std.testing.expectEqualStrings("Successfully wrote to c.txt", spoof.output);
    // A protected path cannot be reached through another spelling: the policy judges the canonical one, with
    // `/` separators (its patterns split on `/` only), however the model wrote it.
    auth.count = 0;
    const spellings = [_][]const u8{
        "{\"path\":\"@.pz/config\"}",
        "{\"path\":\"sub/../.pz/config\"}",
        "{\"path\":\"sub\\\\..\\\\.pz\\\\config\"}",
        "{\"path\":\"./.pz\\\\config\"}",
    };
    for (spellings) |args| {
        const refused = try loop.runTool(checked, call("pz", "read", args));
        try std.testing.expect(refused.is_err);
        try std.testing.expectEqual(@as(usize, 1), auth.count);
        try std.testing.expectEqualStrings(".pz/config", auth.seen[0]);
        try std.testing.expect(policy.isProtectedPath(auth.seen[0]));
        auth.count = 0;
    }
    // T2 bypasses approvals, not canonicalization: policy and tool agree on d.txt,
    // while the result retains the model's spelling.
    const written = try loop.runTool(checked, call("c5", "write", "{\"path\":\"@sub/./../d.txt\",\"content\":\"x\"}"));
    try std.testing.expect(!written.is_err);
    try std.testing.expectEqualStrings("Successfully wrote to @sub/./../d.txt", written.output);
    try expectDetails(written, null);
    try std.testing.expectEqual(@as(usize, 1), auth.count);
    try std.testing.expectEqualStrings("d.txt", auth.seen[0]);
    try std.testing.expectEqualStrings("x", try tmp.dir.readFileAlloc(iog.get(), "d.txt", a, .limited(64)));
    try std.testing.expectEqual(@as(usize, 0), denied.calls);
}

test "CB3 the Pi paths of read, write and edit unwind every allocation failure" {
    if (builtin.os.tag != .windows) return error.SkipZigTest; // recorded on Windows
    const tools = @import("../tools.zig");
    const read = @import("read.zig");
    const write = @import("write.zig");
    const edit = @import("edit.zig");
    const noop = @import("../testutil/noop_sink.zig");
    const Check = struct {
        const png = tinyPng();
        fn piCall(kind: tools.Kind, args: tools.Call.Args, cwd: []const u8) tools.Call {
            return .{
                .id = "alloc",
                .kind = kind,
                .args = args,
                .src = .model,
                .at_ms = 1,
                .context = .{ .cwd = cwd, .session_id = "s", .pi = .{ .model = "m" } },
            };
        }
        fn run(alloc: Allocator) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var guard = try path_guard.CwdGuard.enter(tmp.dir);
            defer guard.deinit();
            var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer scratch.deinit();
            const cwd = try iog.realpathAlloc(scratch.allocator(), tmp.dir, ".");
            try iog.writeFile(tmp.dir, "p.png", &png);
            try iog.writeFile(tmp.dir, "t.txt", "alpha\nbeta\n");
            try iog.makePath(tmp.dir, "dir");
            // The handlers grow their output in place when the heap lets them,
            // so the number of allocations the sweep sees would follow the
            // layout rather than the input (`core/no_grow.zig`). They run on an
            // allocator that declines in-place growth; every block still
            // belongs to `alloc`, so a sweep failure is still one of theirs.
            var grow = @import("../no_grow.zig").NoGrow.init(alloc);
            const handler_alloc = grow.allocator();
            const reader = read.Handler.init(.{ .alloc = handler_alloc, .max_bytes = 4096 });
            const writer = write.Handler.init(.{ .alloc = handler_alloc, .max_bytes = 4096 });
            const editor = edit.Handler.init(.{ .alloc = handler_alloc, .max_bytes = 4096 });
            const sink = noop.sink();
            const reads = [_][]const u8{ "p.png", "t.txt", "none.txt", "dir", "@t.txt" };
            for (reads) |path| {
                const res = try reader.run(piCall(.read, .{ .read = .{ .path = path } }, cwd), sink);
                reader.deinitResult(res);
            }
            const wres = try writer.run(piCall(.write, .{ .write = .{ .path = "n/w.txt", .content = "x" } }, cwd), sink);
            writer.deinitResult(wres);
            const dres = try writer.run(piCall(.write, .{ .write = .{ .path = "dir", .content = "x" } }, cwd), sink);
            writer.deinitResult(dres);
            const edits = [_]tools.Call.EditArgs.Replacement{.{ .oldText = "beta", .newText = "BETA" }};
            const eres = try editor.run(piCall(.edit, .{ .edit = .{ .path = "t.txt", .edits = &edits } }, cwd), sink);
            editor.deinitResult(eres);
            const mres = try editor.run(piCall(.edit, .{ .edit = .{ .path = "none.txt", .edits = &edits } }, cwd), sink);
            editor.deinitResult(mres);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.run, .{});
}

// ---------------------------------------------------------------------------------------------
// Pi 1.4.0 bash: a non-zero exit (including 128+signal) is an error *result*, an operation without
// an exit code throws, and `structuredContent` rides beside `details` (`dist/core/tools/bash.js`).
// ---------------------------------------------------------------------------------------------

const bash = @import("bash.zig");
const pi_noop = @import("../testutil/noop_sink.zig");

fn bashPiCall(id: []const u8, cmd: []const u8, cwd: []const u8) @import("../tools.zig").Call {
    return .{
        .id = id,
        .kind = .bash,
        .args = .{ .bash = .{ .cmd = cmd } },
        .src = .model,
        .at_ms = 0,
        .context = .{ .cwd = cwd, .session_id = "pi140", .pi = .{} },
    };
}

fn frozenClock() u64 {
    return 0;
}

test "PI140 bash: a signal-killed shell is 128+signal and an error result, with Pi's details and structured output" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    // bash.js:110-113 `return { exitCode: exitCode ?? (signalCode ? 128 + (osConstants.signals[signalCode] ?? 0)
    // : 1) }`; bash.js:296-300 `{ content: [{ type: "text", text: appendStatus(outputText,
    // `Command exited with code ${exitCode}`) }], details, structuredContent, isError: true }`.
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(cwd);
    const handler = bash.Handler.init(.{ .alloc = a, .max_bytes = 4096, .clock_ns = frozenClock });
    const res = try handler.run(bashPiCall("pi140-sig", "kill -TERM $$", cwd), pi_noop.sink());
    defer handler.deinitResult(res);
    try std.testing.expectEqualStrings("(no output)\n\nCommand exited with code 143", res.out[0].chunk);
    try std.testing.expect(res.final == .failed);
    try std.testing.expectEqual(@as(?i32, 143), res.final.failed.code);
    // A returned result without output truncation has `details: undefined` (bash.js:274,294-300).
    try std.testing.expect(res.details_json == null);
    // bashOutputSchema (bash.js:40-48), the only structured channel pz has (`Result.structured_json`).
    try std.testing.expectEqualStrings(
        "{\"output\":\"\",\"truncated\":false,\"exit_code\":143,\"wall_time_seconds\":0}",
        res.structured_json orelse return error.TestMissingStructuredContent,
    );
}

test "PI140 bash: an operation that reports no exit code is Pi's thrown text, not a success" {
    // bash.js:288-290 `if (exitCode === null) throw new Error(appendStatus(outputText, "Command
    // terminated without an exit code"))`. Only an operation that supplies `exitCode: null` reaches it:
    // pz injects one through its Runner, as Pi does with custom `operations`.
    const Fake = struct {
        runner: bash.Runner = .{ .vt = &bash.Runner.Bind(@This(), run).vt },
        fn run(_: *@This(), _: bash.Handler, _: bash.Launch) bash.Err!bash.RunOut {
            return .{
                .stdout = .{ .chunk = &.{}, .full_bytes = 0 },
                .stderr = .{ .chunk = &.{}, .full_bytes = 0 },
                .final = .{ .failed = .{ .kind = .exec, .msg = "no exit code" } },
            };
        }
    };
    const a = std.testing.allocator;
    var fake: Fake = .{};
    const handler = bash.Handler.init(.{ .alloc = a, .max_bytes = 4096, .runner = &fake.runner, .clock_ns = frozenClock });
    const res = try handler.run(bashPiCall("pi140-null", "unused", "."), pi_noop.sink());
    defer handler.deinitResult(res);
    try std.testing.expectEqualStrings("(no output)\n\nCommand terminated without an exit code", res.out[0].chunk);
    try std.testing.expect(res.final == .failed);
    // A thrown error becomes pi-agent-core's `createErrorToolResult`: `details: {}`, no structuredContent.
    try std.testing.expectEqualStrings("{}", res.details_json orelse return error.TestMissingDetails);
    try std.testing.expect(res.structured_json == null);
}

test "PI140 bash: success and a truncated failure both carry Pi's structured output" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(cwd);
    const handler = bash.Handler.init(.{ .alloc = a, .max_bytes = 4096, .clock_ns = frozenClock });
    const ok = try handler.run(bashPiCall("pi140-ok", "printf 'ok'", cwd), pi_noop.sink());
    defer handler.deinitResult(ok);
    try std.testing.expect(ok.final == .ok);
    try std.testing.expectEqualStrings("ok", ok.out[0].chunk);
    try std.testing.expect(ok.details_json == null);
    try std.testing.expectEqualStrings(
        "{\"output\":\"ok\",\"truncated\":false,\"exit_code\":0,\"wall_time_seconds\":0}",
        ok.structured_json orelse return error.TestMissingStructuredContent,
    );
    // bash.js:294-300 returns the non-zero exit *with* `details` from `formatOutput`, so a truncated
    // failing command carries `{truncation, fullOutputPath}` — 0.85.1's throw kept only `{}`.
    const failed = try handler.run(bashPiCall("pi140-trunc", "for i in $(seq 2000); do printf '0123456789012345678901234567890123456789\\n'; done; exit 3", cwd), pi_noop.sink());
    defer handler.deinitResult(failed);
    try std.testing.expect(failed.final == .failed);
    try std.testing.expectEqual(@as(?i32, 3), failed.final.failed.code);
    try std.testing.expect(std.mem.endsWith(u8, failed.out[0].chunk, "\n\nCommand exited with code 3"));
    try std.testing.expect(std.mem.indexOf(u8, failed.out[0].chunk, " (50.0KB limit). Full output: ") != null);
    const details = failed.details_json orelse return error.TestMissingDetails;
    try std.testing.expect(std.mem.startsWith(u8, details, "{\"truncation\":{\""));
    try std.testing.expect(std.mem.indexOf(u8, details, "\"fullOutputPath\":\"") != null);
    // The display truncation is 50 KB, so the complete output still fits the 1 MiB structured limit.
    const structured = failed.structured_json orelse return error.TestMissingStructuredContent;
    try std.testing.expect(std.mem.startsWith(u8, structured, "{\"output\":\"01234567890123456789"));
    try std.testing.expect(std.mem.indexOf(u8, structured, "\"truncated\":false,\"exit_code\":3,\"wall_time_seconds\":0}") != null);
}

test "PI140 bash: wall_time_seconds is Pi's rounded tenth of a second" {
    // bash.js:287 `const wallTimeSeconds = Math.round((performance.now() - startedAt) / 100) / 10;` — a
    // stepped clock makes the value deterministic: 2.3 s of shell time renders as `2.3`.
    const Stepped = struct {
        var step: u8 = 0;
        fn clock() u64 {
            step += 1;
            return if (step == 1) 0 else 2_300_000_000;
        }
    };
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(cwd);
    Stepped.step = 0;
    const handler = bash.Handler.init(.{ .alloc = a, .max_bytes = 4096, .clock_ns = Stepped.clock });
    const res = try handler.run(bashPiCall("pi140-wall", "printf 'ok'", cwd), pi_noop.sink());
    defer handler.deinitResult(res);
    try std.testing.expectEqualStrings(
        "{\"output\":\"ok\",\"truncated\":false,\"exit_code\":0,\"wall_time_seconds\":2.3}",
        res.structured_json orelse return error.TestMissingStructuredContent,
    );
}

test "PI140 bash: structured output over 1 MiB keeps head and tail and names the spill file" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    // bash.js:24 `STRUCTURED_OUTPUT_MAX_BYTES = 1024 * 1024`; `readFullOutput` keeps the first and last
    // half around `[... N bytes omitted ...]` (output-accumulator.js:131-146), and bash.js:291-295 adds
    // `full_output_path` only when that limit cut the output and a spill file exists.
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(cwd);
    const handler = bash.Handler.init(.{ .alloc = a, .max_bytes = 4096, .clock_ns = frozenClock });
    const res = try handler.run(bashPiCall("pi140-big", "head -c 1100000 /dev/zero | tr '\\0' 'x'", cwd), pi_noop.sink());
    defer handler.deinitResult(res);
    try std.testing.expect(res.final == .ok);
    const structured = res.structured_json orelse return error.TestMissingStructuredContent;
    // 1,100,000 bytes: 524,288 kept at each end, 51,424 omitted (the marker sits inside a JSON string).
    try std.testing.expect(std.mem.indexOf(u8, structured, "[... 51424 bytes omitted ...]") != null);
    try std.testing.expect(std.mem.indexOf(u8, structured, ",\"truncated\":true,\"full_output_path\":\"") != null);
    try std.testing.expect(std.mem.endsWith(u8, structured, "\"exit_code\":0,\"wall_time_seconds\":0}"));
    // The model-facing text is the usual 50 KB tail with the spill-file notice.
    try std.testing.expect(std.mem.indexOf(u8, res.out[0].chunk, "[Showing last 50.0KB of line 1 (line is 1.0MB). Full output: ") != null);
}

test "PI140 loop: a bash error pz raises itself carries Pi's details {}, a returned one keeps its own" {
    // `error.Denied` is what pz's protected-command scanner raises from bash.zig in a Pi run (the handler
    // refuses with a Zig error, so no tool result exists). pi-agent-core's `createErrorToolResult`
    // (dist/agent-loop.js:646-651) gives every such thrown tool error `details: {}`. The second half
    // pins the other direction: a result the tool *returned* keeps its own details (bash.js:295-301),
    // so the blanket fill that used to run for bash must not come back.
    const tools_mod = @import("../tools.zig");
    const Fake = struct {
        dispatch: tools_mod.Dispatch = .{ .vt = &tools_mod.Dispatch.Bind(@This(), run).vt },
        throws: bool,
        out: [1]tools_mod.Output = undefined,
        fn run(self: *@This(), tc: tools_mod.Call, _: *tools_mod.Sink) anyerror!tools_mod.Result {
            if (self.throws) return error.Denied;
            self.out[0] = .{ .call_id = tc.id, .seq = 0, .at_ms = 0, .stream = .stdout, .chunk = "returned" };
            return .{ .call_id = tc.id, .started_at_ms = 0, .ended_at_ms = 0, .out = self.out[0..], .final = .{ .failed = .{ .kind = .exec, .msg = "" } } };
        }
    };
    const a = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var throwing: Fake = .{ .throws = true };
    var returning: Fake = .{ .throws = false };
    const entries = [_]tools_mod.Entry{
        .{ .name = "bash", .kind = .bash, .dispatch = &throwing.dispatch, .spec = .{ .kind = .bash, .desc = "bash", .params = &.{}, .pi_args = true, .out = .{ .max_bytes = 4096, .stream = false }, .timeout_ms = 0, .destructive = false } },
        .{ .name = "bash_returning", .kind = .bash, .dispatch = &returning.dispatch, .spec = .{ .kind = .bash, .desc = "bash", .params = &.{}, .pi_args = true, .out = .{ .max_bytes = 4096, .stream = false }, .timeout_ms = 0, .destructive = false } },
    };
    const reg = tools_mod.Registry.init(entries[0..]);
    var mode: Mode = .{};
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try iog.realpathAlloc(arena, tmp.dir, ".");
    const refused = try loop.runTool(opts(arena, reg, &mode, cwd, true), call("refuse", "bash", "{\"command\":\"rm .pz/policy.json\"}"));
    try std.testing.expect(refused.is_err);
    try expectDetails(refused, "{}");
    const returned = try loop.runTool(opts(arena, reg, &mode, cwd, true), call("return", "bash_returning", "{\"command\":\"x\"}"));
    try std.testing.expect(returned.is_err);
    try expectDetails(returned, null);
}

test "PI140 read: the Pi text and image paths unwind every allocation failure" {
    // The Windows-only CB3 sweep never runs on Linux, where this keeps the same unwind covered: the
    // structured value (read.js:25-38) is allocated after the result exists, so a failure there must
    // unwind through the result's teardown rather than leaking its `out` (seen as 64 bytes from
    // shared.zig `buildResult`).
    const Check = struct {
        fn run(alloc: Allocator) !void {
            const pi_read = @import("read.zig");
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try iog.writeFile(tmp.dir, "t.txt", "alpha\nbeta\n");
            const png = tinyPng();
            try iog.writeFile(tmp.dir, "p.png", &png);
            const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
            defer alloc.free(cwd);
            const reader = pi_read.Handler.init(.{ .alloc = alloc, .max_bytes = 4096 });
            for ([_][]const u8{ "t.txt", "p.png" }) |path| {
                const res = try reader.run(.{
                    .id = "pi140-oom",
                    .kind = .read,
                    .args = .{ .read = .{ .path = path } },
                    .src = .model,
                    .at_ms = 0,
                    .context = .{ .cwd = cwd, .session_id = "pi140", .pi = .{} },
                }, pi_noop.sink());
                reader.deinitResult(res);
            }
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.run, .{});
}

test "PI140 read: the structured value is the text itself, or the image block with the text as note" {
    // Pi 1.4.0 read.js:25-28 `readOutputSchema = Type.Union([Type.String(), Type.Object({ type:
    // Type.Literal("image"), data: Type.String(), mimeType: Type.String(), note: Type.String() })])`, and
    // read.js:33-38 `toReadOutput`: no image block → the text; an image → the block with `note: text`.
    const pi_read = @import("read.zig");
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.writeFile(tmp.dir, "t.txt", "alpha\nbeta\n");
    const png = tinyPng();
    try iog.writeFile(tmp.dir, "p.png", &png);
    const cwd = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(cwd);
    const reader = pi_read.Handler.init(.{ .alloc = a, .max_bytes = 4096 });
    const text_call: @import("../tools.zig").Call = .{
        .id = "pi140-read-text",
        .kind = .read,
        .args = .{ .read = .{ .path = "t.txt" } },
        .src = .model,
        .at_ms = 0,
        .context = .{ .cwd = cwd, .session_id = "pi140", .pi = .{} },
    };
    const text = try reader.run(text_call, pi_noop.sink());
    defer reader.deinitResult(text);
    try std.testing.expectEqualStrings("alpha\nbeta\n", text.out[0].chunk);
    try std.testing.expectEqualStrings("\"alpha\\nbeta\\n\"", text.structured_json orelse return error.TestMissingStructuredContent);
    const image_call: @import("../tools.zig").Call = .{
        .id = "pi140-read-image",
        .kind = .read,
        .args = .{ .read = .{ .path = "p.png" } },
        .src = .model,
        .at_ms = 0,
        .context = .{ .cwd = cwd, .session_id = "pi140", .pi = .{} },
    };
    const image = try reader.run(image_call, pi_noop.sink());
    defer reader.deinitResult(image);
    // The image is sent whole (`image/png`, 73 bytes), so the structured value is the object.
    try std.testing.expectEqual(@as(usize, 1), image.images.len);
    const encoder = std.base64.standard.Encoder;
    const data = try a.alloc(u8, encoder.calcSize(png.len));
    defer a.free(data);
    _ = encoder.encode(data, &png);
    const expected = try std.fmt.allocPrint(a, "{{\"type\":\"image\",\"data\":\"{s}\",\"mimeType\":\"image/png\",\"note\":\"Read image file [image/png]\"}}", .{data});
    defer a.free(expected);
    try std.testing.expectEqualStrings(expected, image.structured_json orelse return error.TestMissingStructuredContent);
    // Pre-existing, kept: `getNonVisionImageNote` (read.js:40-45) appends its note to the text when
    // `!model.input.includes("image")`, and the structured `note` carries it verbatim.
    const text_only = pi_read.Handler.init(.{ .alloc = a, .max_bytes = 4096 });
    var text_call_ctx = image_call;
    text_call_ctx.id = "pi140-read-image-textonly";
    text_call_ctx.context = .{ .cwd = cwd, .session_id = "pi140", .pi = .{ .image_input = false } };
    const noted = try text_only.run(text_call_ctx, pi_noop.sink());
    defer text_only.deinitResult(noted);
    const note = "[Current model does not support images. The image will be omitted from this request.]";
    try std.testing.expectEqualStrings("Read image file [image/png]\n" ++ note, noted.out[0].chunk);
    try std.testing.expect(std.mem.indexOf(u8, noted.structured_json.?, note) != null);
}

test "PI140 loop: a failing bash result is an error with no details, a thrown one carries {}" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var guard = try path_guard.CwdGuard.enter(tmp.dir);
    defer guard.deinit();
    const cwd = try iog.realpathAlloc(a, tmp.dir, ".");
    var rt = builtin_tools.Runtime.init(.{ .alloc = a, .pi = .{ .order = pi_order } });
    defer rt.deinit();
    var mode: Mode = .{};
    // bash.js:296-300: a non-zero exit returns `details` (undefined here), not `{}`.
    const failed = try loop.runTool(opts(a, rt.registry(), &mode, cwd, true), call("ex", "bash", "{\"command\":\"exit 3\"}"));
    try std.testing.expect(failed.is_err);
    try std.testing.expectEqualStrings("(no output)\n\nCommand exited with code 3", failed.output);
    try expectDetails(failed, null);
    // bash.js:279-282: a timeout throws, and `createErrorToolResult` gives `details: {}`.
    const timed = try loop.runTool(opts(a, rt.registry(), &mode, cwd, true), call("to", "bash", "{\"command\":\"sleep 20\",\"timeout\":1}"));
    try std.testing.expect(timed.is_err);
    try expectDetails(timed, "{}");
}
