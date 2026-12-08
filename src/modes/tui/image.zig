//! Terminal image protocol detection and rendering.
//!
//! pz speaks the Kitty graphics protocol, the iTerm2 one and Sixel.
//! Windows Terminal speaks Sixel (Windows Terminal 1.22 and later): the
//! picture is encoded here and the terminal draws it itself. Its support
//! for the Kitty graphics protocol is still an open upstream issue
//! (microsoft/terminal#8389), so the two do not overlap. Everything else
//! (Kitty, iTerm2, WezTerm) is unchanged.
//!
//! A picture that cannot be read is not drawn. The transcript keeps the
//! record of the paste, and the terminal is left alone.

const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const envz = @import("../../env.zig");
const sixel = @import("sixel.zig");
const image_decode = @import("../../core/image_decode.zig");
// The screen the PTY harness reads. It is only used by the tests, so it is
// not part of the program: the import is not looked at unless a test asks
// for it.
const pty_screen = @import("../../test/pty_screen.zig");

pub const Protocol = enum {
    none,
    kitty,
    iterm,
    sixel,
};

const term_cap_map = std.StaticStringMap(Protocol).initComptime(.{
    .{ "xterm-kitty", .kitty },
});

const term_program_cap_map = std.StaticStringMap(Protocol).initComptime(.{
    .{ "WezTerm", .kitty },
});

/// The environment facts the protocol detection looks at.
pub const EnvFacts = struct {
    kitty_window_id: ?[]const u8 = null,
    term: ?[]const u8 = null,
    term_program: ?[]const u8 = null,
    lc_terminal: ?[]const u8 = null,
    /// Set by Windows Terminal.
    wt_session: ?[]const u8 = null,
    /// Set by Windows Terminal.
    wt_profile_id: ?[]const u8 = null,
};

/// The protocol the terminal understands.
///
/// Windows Terminal sets WT_SESSION (and WT_PROFILE_ID) and speaks Sixel,
/// so a picture is drawn there. Kitty and iTerm2 are unchanged.
pub fn detect() Protocol {
    return detectFrom(currentFacts());
}

/// The environment facts of this process.
fn currentFacts() EnvFacts {
    return .{
        .kitty_window_id = envz.getenv("KITTY_WINDOW_ID"),
        .term = envz.getenv("TERM"),
        .term_program = envz.getenv("TERM_PROGRAM"),
        .lc_terminal = envz.getenv("LC_TERMINAL"),
        .wt_session = envz.getenv("WT_SESSION"),
        .wt_profile_id = envz.getenv("WT_PROFILE_ID"),
    };
}

/// The protocol the terminal understands, from the environment facts.
///
/// Windows Terminal sets WT_SESSION and WT_PROFILE_ID, and says so in
/// TERM_PROGRAM as `Windows_Terminal`. It speaks Sixel: the picture is
/// encoded here and the terminal draws it.
pub fn detectFrom(facts: EnvFacts) Protocol {
    if (facts.kitty_window_id != null) return .kitty;
    if (facts.term) |term| {
        if (term_cap_map.get(term)) |cap| return cap;
    }
    if (facts.term_program) |tp| {
        if (term_program_cap_map.get(tp)) |cap| return cap;
        if (std.mem.indexOf(u8, tp, "iTerm") != null) return .iterm;
        if (std.mem.eql(u8, tp, "Windows_Terminal")) return .sixel;
    }
    if (facts.lc_terminal) |lt| {
        if (std.mem.indexOf(u8, lt, "iTerm") != null) return .iterm;
    }
    // Windows Terminal: a picture can be drawn here.
    if (facts.wt_session != null) return .sixel;
    if (facts.wt_profile_id != null) return .sixel;
    return .none;
}

test "detect returns none in test environment" {
    // The test run may well happen inside a terminal, and a terminal
    // that marks itself (Windows Terminal, Kitty) has a protocol of its
    // own. Without one there is no protocol at all.
    const facts = currentFacts();
    if (facts.kitty_window_id != null or facts.term != null or
        facts.term_program != null or facts.lc_terminal != null or
        facts.wt_session != null or facts.wt_profile_id != null)
    {
        return error.SkipZigTest;
    }
    try std.testing.expectEqual(Protocol.none, detect());
}

test "detect: the Windows Terminal speaks sixel" {
    try std.testing.expectEqual(Protocol.sixel, detectFrom(.{ .wt_session = "a-guid" }));
    try std.testing.expectEqual(Protocol.sixel, detectFrom(.{ .wt_profile_id = "a-guid" }));
    try std.testing.expectEqual(Protocol.sixel, detectFrom(.{ .term_program = "Windows_Terminal" }));
}

test "detect: the other terminals are still themselves" {
    try std.testing.expectEqual(Protocol.kitty, detectFrom(.{ .kitty_window_id = "1" }));
    try std.testing.expectEqual(Protocol.kitty, detectFrom(.{ .term = "xterm-kitty" }));
    try std.testing.expectEqual(Protocol.kitty, detectFrom(.{ .term_program = "WezTerm" }));
    try std.testing.expectEqual(Protocol.iterm, detectFrom(.{ .term_program = "iTerm.app" }));
    try std.testing.expectEqual(Protocol.none, detectFrom(.{}));
}

/// Default image display height in terminal rows.
pub const img_rows: usize = 8;

/// How many bytes of the file name the picture cache remembers.
const cache_path_max: usize = 512;

/// The last picture that was encoded for the terminal.
///
/// The picture is drawn again on every redraw, and reading the file again
/// every time would make the terminal slow. The file name of a pasted
/// picture says which picture it is, so the last one is kept.
var sixel_cache: struct {
    path: [cache_path_max]u8 = @splat(0),
    path_len: usize = 0,
    cols: usize = 0,
    bytes: []u8 = &.{},
} = .{};

test "writeImageAt skips an image file that is gone" {
    var buf: [128]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    // The pasted image is transient: the temp file is removed when the turn
    // that showed it is over, and the draw must not fail on it.
    try writeImageAt(&w, std.testing.allocator, "pz-no-such-image.png", 1, 2, 10, .iterm);
    try std.testing.expectEqualStrings("", w.buffered());
    try writeImageAt(&w, std.testing.allocator, "pz-no-such-image.png", 1, 2, 10, .kitty);
    try std.testing.expectEqualStrings("", w.buffered());
    try writeImageAt(&w, std.testing.allocator, "pz-no-such-image.png", 1, 2, 10, .sixel);
    try std.testing.expectEqualStrings("", w.buffered());
}

/// Write an image file to the terminal using the appropriate protocol.
/// Positions cursor at (col, row) first using CUP sequence.
pub fn writeImageAt(out: anytype, alloc: std.mem.Allocator, path: []const u8, col: usize, row: usize, cols: usize, cap: Protocol) !void {
    switch (cap) {
        .none => return,
        .kitty => {
            if (!imageFileExists(path)) return;
            // Position cursor
            try writeCup(out, col, row);
            try writeKittyFile(out, path, cols);
        },
        .iterm => {
            if (!imageFileExists(path)) return;
            try writeCup(out, col, row);
            try writeItermFile(out, alloc, path, cols);
        },
        .sixel => {
            if (!imageFileExists(path)) return;
            // The picture is read and encoded before the cursor moves: a
            // picture that cannot be read must not leave the terminal in
            // the middle of a half written escape sequence.
            const picture = sixelPicture(alloc, path, cols) catch return;
            defer alloc.free(picture);
            try writeCup(out, col, row);
            try out.writeAll(picture);
        },
    }
}

/// True when the image file is still there.
///
/// The pasted image is transient: the temp file that holds it is removed when
/// the turn that showed it is over. The transcript keeps the record of the
/// paste, and a picture that is gone is not drawn.
fn imageFileExists(path: []const u8) bool {
    iog.cwd().access(iog.get(), path, .{}) catch return false;
    return true;
}

fn writeCup(out: anytype, col: usize, row: usize) !void {
    var buf: [24]u8 = undefined;
    const seq = std.fmt.bufPrint(&buf, "\x1b[{};{}H", .{ row + 1, col + 1 }) catch
        return error.Overflow;
    try out.writeAll(seq);
}

/// Kitty: transmit image by file path.
/// \x1b_Ga=T,f=100,t=f,c=COLS,r=ROWS;\x1b\\
fn writeKittyFile(out: anytype, path: []const u8, cols: usize) !void {
    var hdr: [128]u8 = undefined;
    const h = std.fmt.bufPrint(&hdr, "\x1b_Ga=T,f=100,t=f,c={d},r={d};", .{ cols, img_rows }) catch
        return error.Overflow;
    try out.writeAll(h);

    // Kitty file path payload is base64-encoded path
    const enc = std.base64.standard;
    var enc_buf: [512]u8 = undefined;
    const encoded = enc.Encoder.encode(&enc_buf, path);
    try out.writeAll(encoded);
    try out.writeAll("\x1b\\");
}

/// iTerm2: transmit image by reading file and base64-encoding data.
fn writeItermFile(out: anytype, alloc: std.mem.Allocator, path: []const u8, cols: usize) !void {
    // Read file
    const data = iog.cwd().readFileAlloc(iog.get(), path, alloc, .limited(4 * 1024 * 1024)) catch |err| switch (err) {
        // The image file is gone: the pasted image is transient, the
        // transcript keeps the record and there is no picture to draw.
        error.FileNotFound => return,
        else => return err,
    };
    defer alloc.free(data);

    var hdr: [128]u8 = undefined;
    const h = std.fmt.bufPrint(&hdr, "\x1b]1337;File=inline=1;width={d}cols;height={d}rows:", .{ cols, img_rows }) catch
        return error.Overflow;
    try out.writeAll(h);

    // Base64 encode in chunks
    const enc = std.base64.standard;
    var enc_buf: [8192]u8 = undefined;
    var off: usize = 0;
    while (off < data.len) {
        const chunk = @min(data.len - off, (enc_buf.len / 4) * 3);
        const encoded = enc.Encoder.encode(&enc_buf, data[off .. off + chunk]);
        try out.writeAll(encoded);
        off += chunk;
    }
    try out.writeAll("\x07");
}

/// The sixel picture of the file, ready for the terminal.
fn sixelPicture(alloc: std.mem.Allocator, path: []const u8, cols: usize) ![]u8 {
    if (sixel_cache.path_len == path.len and
        sixel_cache.cols == cols and
        std.mem.eql(u8, sixel_cache.path[0..path.len], path))
    {
        return alloc.dupe(u8, sixel_cache.bytes);
    }

    const picture = try encodeSixelFile(alloc, path, cols);

    // Keep a copy for the next redraw.
    if (path.len <= cache_path_max) {
        if (std.heap.page_allocator.dupe(u8, picture)) |copy| {
            if (sixel_cache.bytes.len > 0) std.heap.page_allocator.free(sixel_cache.bytes);
            sixel_cache.bytes = copy;
            @memcpy(sixel_cache.path[0..path.len], path);
            sixel_cache.path_len = path.len;
            sixel_cache.cols = cols;
        } else |_| {}
    }
    return picture;
}

/// Read the picture in the file and encode it as a sixel.
fn encodeSixelFile(alloc: std.mem.Allocator, path: []const u8, cols: usize) ![]u8 {
    var picture = image_decode.decodeFile(alloc, path) orelse return error.NotAPicture;
    defer picture.deinit(alloc);
    return sixel.encode(alloc, picture.rgba, picture.width, picture.height, .{
        .cols = cols,
        .rows = img_rows,
    });
}

/// A small PNG: two by two pixels, red, green, blue and white.
const test_png_hex = "89504e470d0a1a0a0000000d4948445200000002000000020802000000fdd49a73" ++
    "000000124944415478da63f8cfc0c000c20cff8100001fee05fbf1abba7700000000" ++
    "49454e44ae426082";

/// Turn a hex string into bytes.
fn fromHex(alloc: std.mem.Allocator, hex: []const u8) ![]u8 {
    if (hex.len % 2 != 0) return error.BadHex;
    const out = try alloc.alloc(u8, hex.len / 2);
    for (out, 0..) |*b, i| {
        b.* = (try hexValue(hex[i * 2])) << 4 | try hexValue(hex[i * 2 + 1]);
    }
    return out;
}

fn hexValue(c: u8) !u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => error.BadHex,
    };
}

/// Put the test picture in the working directory.
fn writeTestPicture(alloc: std.mem.Allocator, path: []const u8) !void {
    const bytes = try fromHex(alloc, test_png_hex);
    defer alloc.free(bytes);
    const f = try iog.cwd().createFile(iog.get(), path, .{});
    defer f.close(iog.get());
    try f.writeStreamingAll(iog.get(), bytes);
}

/// A file name of its own for a test.
///
/// The test trees run at the same time, so two of them must not fight
/// over the same file.
fn testFileName(buf: []u8, name: []const u8) ![]const u8 {
    const pid: u64 = if (builtin.os.tag == .windows)
        std.os.windows.GetCurrentProcessId()
    else
        @as(u64, @intCast(std.os.linux.getpid()));
    return std.fmt.bufPrint(buf, "pz-{s}-{d}.tmp", .{ name, pid });
}

test "writeImageAt: a sixel picture is written as one escape sequence" {
    const alloc = std.testing.allocator;
    var name_buf: [64]u8 = undefined;
    const path = try testFileName(&name_buf, "sixel-written");
    try writeTestPicture(alloc, path);
    defer iog.cwd().deleteFile(iog.get(), path) catch {};

    var buf: [65536]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try writeImageAt(&w, alloc, path, 1, 2, 40, .sixel);
    const out = w.buffered();

    // The cursor is placed first, then the picture follows.
    try std.testing.expect(std.mem.startsWith(u8, out, "\x1b[3;2H"));
    // The picture is a device control string, and it is finished.
    try std.testing.expect(std.mem.indexOf(u8, out, "\x1bPq") != null);
    try std.testing.expect(std.mem.endsWith(u8, out, "\x1b\\"));
}

test "writeImageAt: a file that is not a picture is not drawn" {
    const alloc = std.testing.allocator;
    var name_buf: [64]u8 = undefined;
    const path = try testFileName(&name_buf, "sixel-broken");
    {
        const f = try iog.cwd().createFile(iog.get(), path, .{});
        defer f.close(iog.get());
        try f.writeStreamingAll(iog.get(), "not a picture");
    }
    defer iog.cwd().deleteFile(iog.get(), path) catch {};

    var buf: [128]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try writeImageAt(&w, alloc, path, 1, 2, 40, .sixel);
    // Nothing is written: not even the cursor moves.
    try std.testing.expectEqualStrings("", w.buffered());
}

test "writeImageAt: a sixel picture does not eat the text around it" {
    const alloc = std.testing.allocator;
    var name_buf: [64]u8 = undefined;
    const path = try testFileName(&name_buf, "sixel-pty");
    try writeTestPicture(alloc, path);
    defer iog.cwd().deleteFile(iog.get(), path) catch {};

    var buf: [65536]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try writeImageAt(&w, alloc, path, 1, 2, 40, .sixel);

    // The screen of the PTY harness: the same parser the Windows and the
    // POSIX harness use on the bytes of a real terminal.
    var screen = try pty_screen.PtyScreen.init(alloc, 40, 10);
    defer screen.deinit();
    try screen.feed("before ");
    try screen.feed(w.buffered());
    try screen.feed(" after");

    // The text around the picture is still on the screen.
    try std.testing.expect(std.mem.indexOf(u8, screen.plain.items, "before") != null);
    try std.testing.expect(std.mem.indexOf(u8, screen.plain.items, "after") != null);
    // The parser of the terminal is back in its normal state: the picture
    // did not leave a half finished escape sequence behind, so the text
    // that comes after it is read as text.
    try std.testing.expect(screen.esc_state == .ground);
}
