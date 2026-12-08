//! Terminal renderer: diff-based frame output with escape sequences.
const std = @import("std");
const frame = @import("frame.zig");
const color_detect = @import("color_detect.zig");

/// DEC private mode IDs used for terminal control.
const DecMode = enum(u16) {
    cursor = 25,
    alt_screen = 1049,
    bracketed_paste = 2004,
    sync = 2026,
    /// Normal mouse tracking: the terminal reports presses, releases and the
    /// wheel. Without it the advertised wheel scroll never fires.
    mouse_track = 1000,
    /// SGR mouse encoding: ESC [ < b ; x ; y M/m.
    mouse_sgr = 1006,
};

const Layer = color_detect.Layer;

/// The layout the TUI draws in.
///
/// `fullscreen` uses the terminal's alternate screen buffer: the TUI owns the
/// whole screen and the shell's scrollback comes back when it exits.
/// `regular` draws into the normal screen buffer, so the TUI has to leave
/// the terminal as it found it.
pub const Layout = enum {
    regular,
    fullscreen,

    /// True when the layout asks for the alternate screen buffer.
    pub fn altScreen(self: Layout) bool {
        return self == .fullscreen;
    }
};

fn decSeq(comptime mode: DecMode, comptime c: u8) *const [std.fmt.count("\x1b[?{d}" ++ [_]u8{c}, .{@intFromEnum(mode)})]u8 {
    return comptime std.fmt.comptimePrint("\x1b[?{d}" ++ [_]u8{c}, .{@intFromEnum(mode)});
}

fn decSet(comptime mode: DecMode) @TypeOf(decSeq(mode, 'h')) {
    return decSeq(mode, 'h');
}

fn decRst(comptime mode: DecMode) @TypeOf(decSeq(mode, 'l')) {
    return decSeq(mode, 'l');
}

pub const Renderer = struct {
    alloc: std.mem.Allocator,
    prev: frame.Frame,
    cap: color_detect.ColorDepth,
    cold: bool = true,

    pub const InitError = frame.Frame.InitError;
    pub const RenderError = error{SizeMismatch};

    pub fn init(alloc: std.mem.Allocator, w: usize, h: usize) InitError!Renderer {
        return initCap(alloc, w, h, .truecolor);
    }

    pub fn initCap(alloc: std.mem.Allocator, w: usize, h: usize, cap: color_detect.ColorDepth) InitError!Renderer {
        return .{
            .alloc = alloc,
            .prev = try frame.Frame.init(alloc, w, h),
            .cap = cap,
            .cold = true,
        };
    }

    pub fn deinit(self: *Renderer) void {
        self.prev.deinit(self.alloc);
    }

    pub fn reset(self: *Renderer) void {
        self.prev.clear();
        self.cold = true;
    }

    pub fn setup(out: anytype, layout: Layout) !void {
        // The alternate screen is only entered when the layout asks for it:
        // a mode that was never turned on must not be turned off either.
        if (layout.altScreen()) try out.writeAll(decSet(.alt_screen));
        try out.writeAll(decRst(.cursor) ++
            decSet(.bracketed_paste) ++
            // Mouse reporting: the wheel scroll is advertised in the hotkeys
            // screen, so the terminal has to be asked for wheel events.
            // Windows Terminal understands both DEC private modes.
            decSet(.mouse_track) ++ decSet(.mouse_sgr) ++
            // Kitty keyboard protocol: push with disambiguate flag, then ask
            // the terminal which flags it has. The answer ("ESC [ ? <flags> u")
            // tells the hotkeys screen that the Kitty-only bindings can fire.
            "\x1b[>1u" ++ "\x1b[?u");
    }

    pub fn cleanup(out: anytype, layout: Layout) !void {
        try out.writeAll("\x1b[<u" ++ // Kitty keyboard protocol: pop
            decRst(.bracketed_paste) ++
            decRst(.mouse_sgr) ++ decRst(.mouse_track) ++
            decSet(.cursor));
        // The alternate screen is left only when it was entered.
        if (layout.altScreen()) try out.writeAll(decRst(.alt_screen));
    }

    /// Terminal setup for Pi's regular mode (`--tui-mode regular` in a
    /// Pi-profile run, Pi 1.4.0 `ProcessTerminal.start`): bracketed paste and
    /// the Kitty keyboard query, and **no** alternate screen, **no** mouse
    /// reporting and **no** autowrap switch. Pi's regular mode leaves the
    /// wheel, the drag selection and the copy to the terminal (plan F4).
    pub fn setupMain(out: anytype) !void {
        try out.writeAll(decRst(.cursor) ++
            decSet(.bracketed_paste) ++
            // Same Kitty push as `setup`: deferred item D-A, do not touch.
            "\x1b[>1u" ++ "\x1b[?u");
    }

    /// Teardown for Pi's regular mode: Pi's `drainInput` (Kitty pop), then
    /// `TuiMainScreen.beforeTerminalStop`, then the cursor back on and paste
    /// off (`tms:140-151`, `term:366-411`).
    pub fn cleanupMain(out: anytype, main: *@import("main_screen.zig").MainScreen) !void {
        try out.writeAll("\x1b[<u");
        try main.stop(out);
        try out.writeAll(decSet(.cursor) ++ decRst(.bracketed_paste));
    }

    pub fn setTitle(out: anytype, title: []const u8) !void {
        try out.writeAll("\x1b]0;");
        try out.writeAll(title);
        try out.writeAll("\x07");
    }

    pub fn render(self: *Renderer, next: *const frame.Frame, out: anytype) (RenderError || anyerror)!void {
        try self.beginFrame(next, out);
        errdefer self.reset();
        try endFrame(out);
    }

    /// Write the cell diff while the terminal holds the frame. Its caller may
    /// place images and the final cursor before publishing it with endFrame.
    pub fn beginFrame(self: *Renderer, next: *const frame.Frame, out: anytype) (RenderError || anyerror)!void {
        if (self.prev.w != next.w or self.prev.h != next.h) return error.SizeMismatch;

        try out.writeAll(decSet(.sync));
        errdefer out.writeAll(decRst(.sync)) catch {}; // cleanup: propagation impossible

        if (self.cold) {
            try out.writeAll("\x1b[0m\x1b[2J\x1b[H");
        }

        // Where the bytes this frame already wrote left the cursor, when that
        // is known: `null` before the first write. A run the cursor is
        // already on needs no address, and the row below it is reached with
        // the newline the cursor sits on — the move pz used to write for
        // every changed row is what made its `cup_moves` 2-3x pi's (UXR2-16).
        // The position is not carried between frames: whoever writes to the
        // terminal between two draws moves the cursor, and a wrong guess
        // would put a run on the wrong cell.
        var cur: ?[2]usize = if (self.cold) .{ 0, 0 } else null;

        var cur_st = frame.Style{};
        var y: usize = 0;
        while (y < next.h) : (y += 1) {
            var x: usize = 0;
            while (x < next.w) {
                const i = y * next.w + x;
                if (frame.Cell.eql(self.prev.cells[i], next.cells[i])) {
                    x += 1;
                    continue;
                }

                const run_start = x;
                x += 1;
                while (x < next.w) : (x += 1) {
                    const j = y * next.w + x;
                    if (frame.Cell.eql(self.prev.cells[j], next.cells[j])) break;
                }

                if (cur) |c| {
                    if (c[0] == y and c[1] <= run_start) {
                        const gap = run_start - c[1];
                        if (gap != 0) {
                            const move_bytes = if (gap == 1) 3 else 3 + countDigits(gap);
                            if (canRewriteGap(next, y, c[1], run_start, cur_st, self.cap, move_bytes)) {
                                try writeGap(out, next, y, c[1], run_start, &cur_st, self.cap);
                            } else if (gap == 1) {
                                try out.writeAll("\x1b[C");
                            } else {
                                try writeFmt(out, "\x1b[{}C", .{gap});
                            }
                        }
                    } else if (run_start == 0 and c[0] + 1 == y) {
                        try out.writeAll("\r\n");
                    } else {
                        try writeFmt(out, "\x1b[{};{}H", .{ y + 1, run_start + 1 });
                    }
                } else {
                    try writeFmt(out, "\x1b[{};{}H", .{ y + 1, run_start + 1 });
                }
                cur = .{ y, run_start };

                var end_col: ?usize = null;
                var col = run_start;
                while (col < x) : (col += 1) {
                    const c = next.cells[y * next.w + col];
                    // Skip wide-char padding cells — the wide char
                    // already occupies this column from the previous cell
                    if (c.cp == frame.Frame.wide_pad) continue;
                    if (!frame.Style.eql(cur_st, c.style)) {
                        try writeStyle(out, c.style, self.cap);
                        cur_st = c.style;
                    }
                    try writeGlyph(out, &c);
                    end_col = col + 1;
                    // A wide char takes its padding cell too.
                    if (col + 1 < next.w and next.cells[y * next.w + col + 1].cp == frame.Frame.wide_pad)
                        end_col = col + 2;
                }
                // Nothing written (a run of padding cells only) leaves the
                // cursor where it was; a write that ended in the last column
                // leaves it pending a wrap, which this frame does not model.
                if (end_col) |e| cur = if (e < next.w) .{ y, e } else null;
            }
        }

        if (!cur_st.isDefault()) {
            try out.writeAll("\x1b[0m");
        }

        try self.prev.copyFrom(next);
        self.cold = false;
    }

    pub fn endFrame(out: anytype) !void {
        try out.writeAll(decRst(.sync));
    }
};

fn writeFmt(out: anytype, comptime fmt: []const u8, args: anytype) !void {
    var buf: [64]u8 = undefined;
    const msg = try std.fmt.bufPrint(&buf, fmt, args);
    try out.writeAll(msg);
}

pub fn writeStyle(out: anytype, st: frame.Style, cap: color_detect.ColorDepth) !void {
    if (st.isDefault()) {
        try out.writeAll("\x1b[0m");
        return;
    }

    try out.writeAll("\x1b[0");
    if (st.bold) try out.writeAll(";1");
    if (st.dim) try out.writeAll(";2");
    if (st.italic) try out.writeAll(";3");
    if (st.underline) try out.writeAll(";4");
    if (st.inverse) try out.writeAll(";7");

    try color_detect.writeColor(out, .fg, st.fg, cap);
    try color_detect.writeColor(out, .bg, st.bg, cap);

    try out.writeAll("m");
}

fn writeCodepoint(out: anytype, cp: u21) !void {
    var buf: [4]u8 = undefined;
    const n = try std.unicode.utf8Encode(cp, &buf);
    try out.writeAll(buf[0..n]);
}

/// How many bytes `writeStyle` writes for this style.
fn styleLen(st: frame.Style, cap: color_detect.ColorDepth) usize {
    var buf: [48]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    writeStyle(&w, st, cap) catch return buf.len;
    return w.buffered().len;
}

fn countDigits(n: usize) usize {
    var v = n;
    var d: usize = 1;
    while (v >= 10) : (v /= 10) d += 1;
    return d;
}

fn writeGlyph(out: anytype, cell: *const frame.Cell) !void {
    try writeCodepoint(out, cell.cp);
    for (cell.markSlice()) |mark| try writeCodepoint(out, mark);
}

/// Price both routes through the first changed glyph. Walking the gap can
/// supply its style too, while a cursor move always preserves the old style.
fn canRewriteGap(frm: *const frame.Frame, y: usize, from: usize, to: usize, st0: frame.Style, cap: color_detect.ColorDepth, move_bytes: usize) bool {
    const row = frm.cells[y * frm.w ..][0..frm.w];
    // A wide glyph can be rewritten only when its entire width is in the gap.
    if (row[from].cp == frame.Frame.wide_pad or row[to].cp == frame.Frame.wide_pad) return false;
    const next_st = row[to].style;
    const move_style = if (frame.Style.eql(st0, next_st)) 0 else styleLen(next_st, cap);
    const budget = move_bytes + move_style;
    var st = st0;
    var cost: usize = 0;
    for (row[from..to]) |c| {
        if (c.cp == frame.Frame.wide_pad) continue;
        if (!frame.Style.eql(st, c.style)) {
            cost += styleLen(c.style, cap);
            st = c.style;
        }
        cost += std.unicode.utf8CodepointSequenceLength(c.cp) catch 1;
        for (c.markSlice()) |mark| cost += std.unicode.utf8CodepointSequenceLength(mark) catch 1;
        if (cost > budget) return false;
    }
    if (frame.Style.eql(st, next_st)) return true;
    const final_style = if (move_style != 0) move_style else styleLen(next_st, cap);
    return cost + final_style <= budget;
}

/// Write the unchanged cells of row `y` from `from` to `to` so the cursor
/// arrives at the next run without an address. The cells are written exactly
/// as they already are, so the screen does not change.
fn writeGap(out: anytype, frm: *const frame.Frame, y: usize, from: usize, to: usize, st: *frame.Style, cap: color_detect.ColorDepth) !void {
    var x = from;
    while (x < to) : (x += 1) {
        const c = frm.cells[y * frm.w + x];
        if (c.cp == frame.Frame.wide_pad) continue;
        if (!frame.Style.eql(st.*, c.style)) {
            try writeStyle(out, c.style, cap);
            st.* = c.style;
        }
        try writeGlyph(out, &c);
    }
}

/// Pi's fake cursor, as `resolveFakeCursors` writes it: the start marker
/// `\x1b_pi:fc\x07` becomes `ESC[7m` (reverse video) and the end marker
/// `\x1b_pi:/fc\x07` becomes `ESC[27m` (`tui:1087-1094`). The regular-mode
/// cell the editor draws the cursor on carries `Style.inverse`, and `rowToLine`
/// writes this sequence for it. The closing side is pz's own style reset
/// `ESC[0m`, which clears the reverse video just as `ESC[27m` does and is the
/// sequence every other style run of a document line ends with.
pub const fake_cursor_start = "\x1b[7m";

/// True for the cell the editor's fake cursor sits on: reverse video and
/// nothing else. A cell that carries another attribute is written by the
/// general style encoder, so only pi's cursor cell gets pi's sequence.
fn isFakeCursorStyle(st: frame.Style) bool {
    return st.inverse and !st.bold and !st.dim and !st.italic and
        !st.underline and st.fg.isDefault() and st.bg.isDefault();
}

/// Convert one frame row to one ANSI line for the regular-mode renderer
/// (`main_screen.zig`, plan section 4.2).
///
/// Style runs become `writeStyle` escapes, wide-char pad cells are skipped and
/// the trailing run of default-styled spaces is trimmed, so a native selection
/// does not copy the padding. A cell that carries a background (user messages
/// and tool blocks fill their row) is content and stays. The editor's fake
/// cursor is the one exception: an inverse-only cell is written as pi's
/// `ESC[7m` (`fake_cursor_start`) instead of the general `ESC[0;7m`. No reset
/// is appended: `MainScreen` adds Pi's `applyLineResets` suffix itself.
pub fn rowToLine(
    alloc: std.mem.Allocator,
    frm: *const frame.Frame,
    y: usize,
    cap: color_detect.ColorDepth,
) ![]u8 {
    std.debug.assert(y < frm.h);
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();

    const row = frm.cells[y * frm.w ..][0..frm.w];
    var end = row.len;
    while (end > 0) {
        const c = row[end - 1];
        if (c.cp != ' ' or !c.style.isDefault()) break;
        end -= 1;
    }

    var cur = frame.Style{};
    var x: usize = 0;
    while (x < end) : (x += 1) {
        const c = row[x];
        // The wide char before this cell already drew it.
        if (c.cp == frame.Frame.wide_pad) continue;
        if (!frame.Style.eql(cur, c.style)) {
            if (isFakeCursorStyle(c.style)) {
                try out.writer.writeAll(fake_cursor_start);
            } else {
                try writeStyle(&out.writer, c.style, cap);
            }
            cur = c.style;
        }
        try writeGlyph(&out.writer, &c);
    }
    return out.toOwnedSlice();
}

const TestBuf = @import("test_buf.zig").TestBuf;

// ── IR-5: the fake cursor's bytes ─────────────────────────────────────────
//
// Pi's editor wraps the grapheme under the cursor in the fake-cursor markers
// (`renderFakeCursor`, `edit:437-460`) and `resolveFakeCursors` turns the
// start marker into `ESC[7m` and the end marker into `ESC[27m`
// (`tui:1087-1094`). pz's regular-mode frame is a cell grid, so the cursor
// cell is `Style.inverse` and `rowToLine` writes pi's opening sequence
// `ESC[7m` for it; the closing side is pz's own style reset `ESC[0m`, which
// clears the reverse video the same way `ESC[27m` does.

test "IR5 rowToLine: an inverse cell is pi's fake cursor, ESC[7m then ESC[0m" {
    var frm = try frame.Frame.init(std.testing.allocator, 8, 1);
    defer frm.deinit(std.testing.allocator);
    _ = try frm.write(1, 0, "hello", .{});

    // The cell under the editor cursor is the reverse-video one.
    try frm.set(3, 0, 'l', .{ .inverse = true });

    const line = try rowToLine(std.testing.allocator, &frm, 0, .truecolor);
    defer std.testing.allocator.free(line);
    try std.testing.expectEqualStrings(" he\x1b[7ml\x1b[0mlo", line);
}

test "IR5 rowToLine: the fake cursor is the last cell of a cursor at end of line" {
    // A cursor at the end of the text is an inverted space that is *added* to
    // the row (pi: "add highlighted space"), so the trailing-blank trim keeps
    // it. The line ends there: `MainScreen` appends `applyLineResets`, which is
    // what closes the reverse video.
    var frm = try frame.Frame.init(std.testing.allocator, 8, 1);
    defer frm.deinit(std.testing.allocator);
    _ = try frm.write(1, 0, "hello", .{});
    try frm.set(6, 0, ' ', .{ .inverse = true });

    const line = try rowToLine(std.testing.allocator, &frm, 0, .truecolor);
    defer std.testing.allocator.free(line);
    try std.testing.expectEqualStrings(" hello\x1b[7m ", line);
}

test "IR5 rowToLine: only an inverse-only cell is written as the fake cursor" {
    // A styled inverse cell keeps the general style encoder: pi's editor text
    // carries no other attribute, so the fake cursor is the only inverse-only
    // run a document has.
    var frm = try frame.Frame.init(std.testing.allocator, 8, 1);
    defer frm.deinit(std.testing.allocator);
    _ = try frm.write(1, 0, "ab", .{});
    try frm.set(3, 0, 'X', .{ .inverse = true, .bold = true });

    const line = try rowToLine(std.testing.allocator, &frm, 0, .truecolor);
    defer std.testing.allocator.free(line);
    try std.testing.expectEqualStrings(" ab\x1b[0;1;7mX", line);
}

test "renderer first frame clears and paints dirty runs" {
    var rnd = try Renderer.init(std.testing.allocator, 6, 2);
    defer rnd.deinit();

    var frm = try frame.Frame.init(std.testing.allocator, 6, 2);
    defer frm.deinit(std.testing.allocator);

    _ = try frm.write(0, 0, "AB", .{});
    _ = try frm.write(3, 1, "Q", .{});

    var raw: [256]u8 = undefined;
    var out = TestBuf.init(raw[0..]);
    try rnd.render(&frm, &out);

    // UXR2-16: the frame's first run is at the cell the cold clear homed the
    // cursor to, so it needs no address of its own.
    try std.testing.expectEqualStrings(
        decSet(.sync) ++ "\x1b[0m\x1b[2J\x1b[HAB\x1b[2;4HQ" ++ decRst(.sync),
        out.view(),
    );
}

test "renderer only emits changed cells after initial frame" {
    var rnd = try Renderer.init(std.testing.allocator, 4, 1);
    defer rnd.deinit();

    var frm = try frame.Frame.init(std.testing.allocator, 4, 1);
    defer frm.deinit(std.testing.allocator);

    _ = try frm.write(0, 0, "AB", .{});

    var raw: [256]u8 = undefined;
    var out = TestBuf.init(raw[0..]);

    try rnd.render(&frm, &out);
    out.clear();

    try frm.set(1, 0, 'Z', .{});
    try rnd.render(&frm, &out);

    try std.testing.expectEqualStrings(decSet(.sync) ++ "\x1b[1;2HZ" ++ decRst(.sync), out.view());
}

test "renderer emits style transitions and resets to default" {
    var rnd = try Renderer.init(std.testing.allocator, 3, 1);
    defer rnd.deinit();

    var frm = try frame.Frame.init(std.testing.allocator, 3, 1);
    defer frm.deinit(std.testing.allocator);

    const emph = frame.Style{
        .fg = .{ .idx = 1 },
        .bold = true,
    };

    _ = try frm.write(0, 0, "AB", emph);
    _ = try frm.write(2, 0, "C", .{});

    var raw: [256]u8 = undefined;
    var out = TestBuf.init(raw[0..]);
    try rnd.render(&frm, &out);

    try std.testing.expectEqualStrings(
        decSet(.sync) ++ "\x1b[0m\x1b[2J\x1b[H\x1b[0;1;38;5;1mAB\x1b[0mC" ++ decRst(.sync),
        out.view(),
    );
}

test "renderer diff leaves no stale cells when wide chars move between frames" {
    const vscreen = @import("vscreen.zig");
    const W = 12;
    const texts = [_][]const u8{
        "ab\u{6F22}\u{5B57}cd", "a\u{6F22}\u{5B57}b", "\u{6F22}\u{5B57}\u{6F22}", "abcdef",
        "\u{1F642} \u{6F22}\u{5B57}", "x\u{6F22}", "\u{6F22}x\u{5B57}y", "",
    };
    for (texts) |ta| for (texts) |tb| for (0..3) |xa| for (0..3) |xb| {
        var rnd = try Renderer.init(std.testing.allocator, W, 1);
        defer rnd.deinit();
        var vs = try vscreen.VScreen.init(std.testing.allocator, W, 1);
        defer vs.deinit();
        var frm = try frame.Frame.init(std.testing.allocator, W, 1);
        defer frm.deinit(std.testing.allocator);
        var raw: [1024]u8 = undefined;
        var out = TestBuf.init(raw[0..]);
        _ = try frm.write(xa, 0, ta, .{});
        try rnd.render(&frm, &out);
        vs.feed(out.view());
        out.clear();
        frm.clear();
        _ = try frm.write(xb, 0, tb, .{});
        try rnd.render(&frm, &out);
        vs.feed(out.view());

        var want = try vscreen.VScreen.init(std.testing.allocator, W, 1);
        defer want.deinit();
        var fresh = try Renderer.init(std.testing.allocator, W, 1);
        defer fresh.deinit();
        var out2 = TestBuf.init(raw[0..]);
        try fresh.render(&frm, &out2);
        want.feed(out2.view());
        const got_t = try vs.rowText(std.testing.allocator, 0);
        defer std.testing.allocator.free(got_t);
        const want_t = try want.rowText(std.testing.allocator, 0);
        defer std.testing.allocator.free(want_t);
        if (!std.mem.eql(u8, got_t, want_t)) {
            std.debug.print("stale cells: '{s}'@{d} -> '{s}'@{d}: got '{s}' want '{s}'\n", .{ ta, xa, tb, xb, got_t, want_t });
            return error.StaleCells;
        }
    };
}

test "renderer random frame sequences match a fresh render" {
    const vscreen = @import("vscreen.zig");
    const W = 20;
    const H = 4;
    const alpha = [_][]const u8{ "a", "b", " ", "\u{6F22}", "\u{5B57}", "\u{1F642}", "\u{2026}", "\u{2502}" };
    var prng = std.Random.DefaultPrng.init(42);
    const rnd_src = prng.random();
    var rnd = try Renderer.init(std.testing.allocator, W, H);
    defer rnd.deinit();
    var vs = try vscreen.VScreen.init(std.testing.allocator, W, H);
    defer vs.deinit();
    var frm = try frame.Frame.init(std.testing.allocator, W, H);
    defer frm.deinit(std.testing.allocator);
    var raw: [8192]u8 = undefined;
    var iter: usize = 0;
    while (iter < 400) : (iter += 1) {
        frm.clear();
        for (0..H) |y| {
            var line: [64]u8 = undefined;
            var n: usize = 0;
            const cnt = rnd_src.uintLessThan(usize, 14);
            for (0..cnt) |_| {
                const s = alpha[rnd_src.uintLessThan(usize, alpha.len)];
                @memcpy(line[n..][0..s.len], s);
                n += s.len;
            }
            _ = try frm.write(0, y, line[0..n], .{});
        }
        var out = TestBuf.init(raw[0..]);
        try rnd.render(&frm, &out);
        vs.feed(out.view());

        var want = try vscreen.VScreen.init(std.testing.allocator, W, H);
        defer want.deinit();
        var fresh = try Renderer.init(std.testing.allocator, W, H);
        defer fresh.deinit();
        var out2 = TestBuf.init(raw[0..]);
        try fresh.render(&frm, &out2);
        want.feed(out2.view());
        for (0..H) |y| {
            const a = try vs.rowText(std.testing.allocator, y);
            defer std.testing.allocator.free(a);
            const b = try want.rowText(std.testing.allocator, y);
            defer std.testing.allocator.free(b);
            if (!std.mem.eql(u8, a, b)) {
                std.debug.print("iter {d} row {d}: got '{s}' want '{s}'\n", .{ iter, y, a, b });
                return error.StaleCells;
            }
        }
    }
}

/// Count the cursor-addressing sequences (`ESC [ row ; col H`) of a frame, the
/// `cup_moves` of the UX audit's capture numbers.
fn countCup(seq: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i + 2 < seq.len) : (i += 1) {
        if (seq[i] != 0x1b or seq[i + 1] != '[') continue;
        var j = i + 2;
        const row_start = j;
        while (j < seq.len and std.ascii.isDigit(seq[j])) j += 1;
        if (j == row_start or j >= seq.len or seq[j] != ';') continue;
        j += 1;
        const col_start = j;
        while (j < seq.len and std.ascii.isDigit(seq[j])) j += 1;
        if (j == col_start or j >= seq.len or seq[j] != 'H') continue;
        n += 1;
        i = j;
    }
    return n;
}

test "renderer preserves a combining accent between two changes and skips a distant gap" {
    var rnd = try Renderer.init(std.testing.allocator, 80, 1);
    defer rnd.deinit();
    var frm = try frame.Frame.init(std.testing.allocator, 80, 1);
    defer frm.deinit(std.testing.allocator);
    _ = try frm.write(0, 0, "ae\u{301}b", .{});
    var raw: [256]u8 = undefined;
    var out = TestBuf.init(&raw);
    try rnd.render(&frm, &out);
    out.clear();

    try frm.set(0, 0, 'A', .{});
    try frm.set(2, 0, 'B', .{});
    try frm.set(51, 0, 'C', .{});
    try rnd.render(&frm, &out);
    try std.testing.expectEqualStrings(
        decSet(.sync) ++ "\x1b[1;1HAe\u{301}B\x1b[48CC" ++ decRst(.sync),
        out.view(),
    );

    // With two marks, preserving the middle cell costs more than moving over it.
    out.clear();
    _ = try frm.write(1, 0, "e\u{301}\u{323}", .{});
    try rnd.render(&frm, &out);
    out.clear();
    try frm.set(0, 0, 'a', .{});
    try frm.set(2, 0, 'b', .{});
    try rnd.render(&frm, &out);
    try std.testing.expectEqualStrings(
        decSet(.sync) ++ "\x1b[1;1Ha\x1b[Cb" ++ decRst(.sync),
        out.view(),
    );
}

test "renderer prices the next run's style when walking a wide glyph" {
    const bold = frame.Style{ .bold = true };
    var rnd = try Renderer.init(std.testing.allocator, 12, 1);
    defer rnd.deinit();
    var frm = try frame.Frame.init(std.testing.allocator, 12, 1);
    defer frm.deinit(std.testing.allocator);
    _ = try frm.write(0, 0, "a界b", .{});
    var raw: [256]u8 = undefined;
    var out = TestBuf.init(&raw);
    try rnd.render(&frm, &out);

    // Resetting bold is required to print B whichever route gets us there.
    // Repaint the complete three-byte wide glyph instead of a four-byte CUF.
    out.clear();
    try frm.set(0, 0, 'A', bold);
    try frm.set(3, 0, 'B', .{});
    try rnd.render(&frm, &out);
    try std.testing.expectEqualStrings(
        decSet(.sync) ++ "\x1b[1;1H\x1b[0;1mA\x1b[0m界B" ++ decRst(.sync),
        out.view(),
    );

    // Now B is also bold. Moving preserves the style, whereas rewriting the
    // gap would reset it and require another SGR before B.
    out.clear();
    try frm.set(0, 0, 'a', bold);
    try frm.set(3, 0, 'b', bold);
    try rnd.render(&frm, &out);
    try std.testing.expectEqualStrings(
        decSet(.sync) ++ "\x1b[1;1H\x1b[0;1ma\x1b[2Cb\x1b[0m" ++ decRst(.sync),
        out.view(),
    );
}

test "UXR2-16 a changed paragraph costs one cursor move, not one per row" {
    // UXR2-16, the streaming window: pi repositions the cursor far less often
    // than pz (pi `cup_moves 1339` against pz's `3115` on `pz-md-120x40`), and
    // the difference is the move pz writes for every changed run even when the
    // previous write already left the cursor at its start.
    const vscreen = @import("vscreen.zig");
    const W = 20;
    const H = 4;

    var rnd = try Renderer.init(std.testing.allocator, W, H);
    defer rnd.deinit();
    var frm = try frame.Frame.init(std.testing.allocator, W, H);
    defer frm.deinit(std.testing.allocator);
    var vs = try vscreen.VScreen.init(std.testing.allocator, W, H);
    defer vs.deinit();
    var raw: [1024]u8 = undefined;
    var out = TestBuf.init(raw[0..]);

    // The frame before: a heading and three rows of an answer.
    _ = try frm.write(0, 0, "title", .{});
    _ = try frm.write(0, 1, "old one", .{});
    _ = try frm.write(0, 2, "old two", .{});
    _ = try frm.write(0, 3, "old three", .{});
    try rnd.render(&frm, &out);
    vs.feed(out.view());

    // The frame after: the heading stays, the three answer rows are replaced.
    out.clear();
    frm.clear();
    _ = try frm.write(0, 0, "title", .{});
    _ = try frm.write(0, 1, "new one", .{});
    _ = try frm.write(0, 2, "new two", .{});
    _ = try frm.write(0, 3, "new three", .{});
    try rnd.render(&frm, &out);
    vs.feed(out.view());

    // One move addresses the first changed row; the rows below it are reached
    // with the newline the cursor is already on.
    const moves = countCup(out.view());
    if (moves != 1) std.debug.print("UXR2-16: {d} cursor moves for three rows:\n{s}\n", .{ moves, out.view() });
    try std.testing.expectEqual(@as(usize, 1), moves);

    // Saving the move must not change what the screen shows.
    var want = try vscreen.VScreen.init(std.testing.allocator, W, H);
    defer want.deinit();
    var fresh = try Renderer.init(std.testing.allocator, W, H);
    defer fresh.deinit();
    var out2 = TestBuf.init(raw[0..]);
    try fresh.render(&frm, &out2);
    want.feed(out2.view());
    for (0..H) |y| {
        const got_row = try vs.rowText(std.testing.allocator, y);
        defer std.testing.allocator.free(got_row);
        const want_row = try want.rowText(std.testing.allocator, y);
        defer std.testing.allocator.free(want_row);
        try std.testing.expectEqualStrings(want_row, got_row);
    }
}

test "UXR2-16 a short gap is walked, a long one keeps its address" {
    // Only a stretch the next write can reach without costing bytes is
    // walked: an unchanged cell is a byte to rewrite, an address is six.
    const W = 8;
    var rnd = try Renderer.init(std.testing.allocator, W, 1);
    defer rnd.deinit();
    var frm = try frame.Frame.init(std.testing.allocator, W, 1);
    defer frm.deinit(std.testing.allocator);
    var raw: [512]u8 = undefined;
    var out = TestBuf.init(raw[0..]);

    _ = try frm.write(0, 0, "abcdefgh", .{});
    try rnd.render(&frm, &out);

    out.clear();
    try frm.set(1, 0, 'X', .{});
    try frm.set(4, 0, 'Y', .{});
    try rnd.render(&frm, &out);
    // One address for the first run; the two unchanged cells between it and
    // the second run are one byte each, so they are written instead of a
    // second address. The screen is unchanged either way.
    try std.testing.expectEqual(@as(usize, 1), countCup(out.view()));
    try std.testing.expectEqualStrings(
        decSet(.sync) ++ "\x1b[1;2HXcdY" ++ decRst(.sync),
        out.view(),
    );

    // A long gap of styled cells would cost more bytes than the address, so
    // the address stays: the fix never grows the byte stream.
    const WIDE = 40;
    var rnd2 = try Renderer.init(std.testing.allocator, WIDE, 1);
    defer rnd2.deinit();
    var frm2 = try frame.Frame.init(std.testing.allocator, WIDE, 1);
    defer frm2.deinit(std.testing.allocator);
    var raw2: [1024]u8 = undefined;
    var out2 = TestBuf.init(raw2[0..]);
    const dim = frame.Style{ .dim = true };
    for (0..WIDE) |x| try frm2.set(x, 0, 'a', dim);
    try rnd2.render(&frm2, &out2);

    out2.clear();
    try frm2.set(1, 0, 'X', .{});
    try frm2.set(30, 0, 'Y', .{});
    try rnd2.render(&frm2, &out2);
    try std.testing.expectEqualStrings(
        decSet(.sync) ++ "\x1b[1;2HX\x1b[28CY" ++ decRst(.sync),
        out2.view(),
    );
}

test "renderer rejects size mismatch" {
    var rnd = try Renderer.init(std.testing.allocator, 2, 1);
    defer rnd.deinit();

    var frm = try frame.Frame.init(std.testing.allocator, 1, 1);
    defer frm.deinit(std.testing.allocator);

    var raw: [64]u8 = undefined;
    var out = TestBuf.init(raw[0..]);

    try std.testing.expectError(error.SizeMismatch, rnd.render(&frm, &out));
}

test "renderer setup enables mouse reporting" {
    var raw: [128]u8 = undefined;
    var out = TestBuf.init(raw[0..]);

    try Renderer.setup(&out, .fullscreen);

    const seq = out.view();
    try std.testing.expectEqualStrings(
        decSet(.alt_screen) ++ decRst(.cursor) ++ decSet(.bracketed_paste) ++
            decSet(.mouse_track) ++ decSet(.mouse_sgr) ++ "\x1b[>1u" ++ "\x1b[?u",
        seq,
    );
    // The wheel scroll is advertised in the hotkeys screen, so the terminal
    // must be asked for mouse events.
    try std.testing.expect(std.mem.indexOf(u8, seq, "?1000h") != null);
    try std.testing.expect(std.mem.indexOf(u8, seq, "?1006h") != null);
}

test "the regular layout does not take the alternate screen" {
    var raw: [128]u8 = undefined;
    var out = TestBuf.init(raw[0..]);

    try Renderer.setup(&out, .regular);

    const seq = out.view();
    // The alternate screen belongs to the fullscreen layout; the regular
    // layout draws into the normal screen buffer (OPT-29, S2-33).
    try std.testing.expect(std.mem.indexOf(u8, seq, "?1049h") == null);
    // The rest of the setup does not depend on the layout: the wheel, the
    // paste and the Kitty query are the same in both layouts.
    try std.testing.expect(std.mem.indexOf(u8, seq, "?1000h") != null);
    try std.testing.expect(std.mem.indexOf(u8, seq, "?1006h") != null);
    try std.testing.expect(std.mem.indexOf(u8, seq, "?2004h") != null);
    try std.testing.expect(std.mem.indexOf(u8, seq, "\x1b[>1u") != null);
}

test "renderer cleanup restores terminal and disables mouse modes" {
    var raw: [128]u8 = undefined;
    var out = TestBuf.init(raw[0..]);

    try Renderer.cleanup(&out, .fullscreen);

    try std.testing.expectEqualStrings(
        "\x1b[<u" ++ decRst(.bracketed_paste) ++
            decRst(.mouse_sgr) ++ decRst(.mouse_track) ++
            decSet(.cursor) ++ decRst(.alt_screen),
        out.view(),
    );
}

test "the regular layout cleanup leaves the alternate screen alone" {
    var raw: [128]u8 = undefined;
    var out = TestBuf.init(raw[0..]);

    try Renderer.cleanup(&out, .regular);

    // Turning a mode off that was never on is noise in the terminal.
    try std.testing.expect(std.mem.indexOf(u8, out.view(), "?1049l") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.view(), "?25h") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.view(), "?1000l") != null);
}

test "IR1 renderer: setupMain has no mouse and no alt screen; cleanupMain follows Pi's exit order" {
    var raw: [256]u8 = undefined;
    var out = TestBuf.init(raw[0..]);

    try Renderer.setupMain(&out);
    const seq = out.view();
    try std.testing.expectEqualStrings(
        decRst(.cursor) ++ decSet(.bracketed_paste) ++ "\x1b[>1u" ++ "\x1b[?u",
        seq,
    );
    // Pi's regular mode: no alternate screen, no mouse reporting, no
    // autowrap switch (plan F4).
    for ([_][]const u8{ "?1049", "?1000", "?1002", "?1003", "?1004", "?1006", "?7l" }) |absent| {
        try std.testing.expect(std.mem.indexOf(u8, seq, absent) == null);
    }

    // Teardown: Kitty pop, Pi's `beforeTerminalStop`, cursor on, paste off.
    const main_screen = @import("main_screen.zig");
    var ms = main_screen.MainScreen.init(std.testing.allocator);
    defer ms.deinit();
    ms.show_hw_cursor = true;
    const lines = [_][]const u8{ "a", "b", "c" };
    var frame_raw: [256]u8 = undefined;
    var frame_out = TestBuf.init(frame_raw[0..]);
    // Cursor on line 1, content ends on line 2.
    try ms.render(&frame_out, &lines, .{ .row = 1, .col = 0 }, 20, 10);

    out.clear();
    try Renderer.cleanupMain(&out, &ms);
    try std.testing.expectEqualStrings(
        "\x1b[<u" ++ " " ++ "\x1b[2B" ++ "\r\n" ++ decSet(.cursor) ++ decRst(.bracketed_paste),
        out.view(),
    );
    try std.testing.expect(std.mem.indexOf(u8, out.view(), "?1000l") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.view(), "?1006l") == null);
}

test "IR1 renderer: rowToLine trims default padding, keeps styled cells and skips wide pads" {
    const alloc = std.testing.allocator;
    var frm = try frame.Frame.init(alloc, 8, 4);
    defer frm.deinit(alloc);

    // Plain text: trailing default-styled blanks are not content, so native
    // selection does not copy the padding.
    _ = try frm.write(0, 0, "ab", .{});
    const plain = try rowToLine(alloc, &frm, 0, .truecolor);
    defer alloc.free(plain);
    try std.testing.expectEqualStrings("ab", plain);

    // An all-blank row is the empty line.
    const blank = try rowToLine(alloc, &frm, 1, .truecolor);
    defer alloc.free(blank);
    try std.testing.expectEqualStrings("", blank);

    // A background is content: the block filled the row, so nothing is cut.
    const bg = frame.Style{ .bg = .{ .idx = 4 } };
    _ = try frm.write(0, 2, "x", bg);
    for (1..8) |x| try frm.set(x, 2, ' ', bg);
    const filled = try rowToLine(alloc, &frm, 2, .truecolor);
    defer alloc.free(filled);
    try std.testing.expect(std.mem.indexOf(u8, filled, "x") != null);
    try std.testing.expect(std.mem.endsWith(u8, filled, "       "));

    // A wide char owns two cells: the pad cell is not a codepoint of its own.
    _ = try frm.write(0, 3, "\u{6F22}x", .{});
    const wide = try rowToLine(alloc, &frm, 3, .truecolor);
    defer alloc.free(wide);
    try std.testing.expectEqualStrings("\u{6F22}x", wide);
}
