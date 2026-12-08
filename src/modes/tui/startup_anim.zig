//! The startup crest of the `pz` TUI and its intro, driven by the event loop.
//!
//! On a fresh interactive start the crest (`crest.zig`) is the first block of
//! the transcript, above the header and the startup details: a centred `pz`
//! half-block monogram over a framed welcome panel (the version and the
//! tagline, the model and its thinking level, the folder and the session). The
//! intro runs 1.8 s at about 30 fps and settles; after that the controller
//! does nothing until the terminal's size changes, when the settled crest is
//! drawn again, centred in the new width, or the model or its level changes,
//! when the panel names the new ones (`follow`).
//!
//! Invariants:
//! - Frame 0 is pushed before the first frame is drawn, so first-frame
//!   latency is 0; the clock starts on the first tick after that frame.
//! - Any keypress snaps to the settled frame (`finishNow`); the key itself is
//!   handled as usual.
//! - `mode` is off in test builds, without a terminal, in `-p` print mode,
//!   with the quiet startup, with `PZ_NO_ANIM` or `NO_COLOR` set, and on a
//!   terminal without colour. A 16-colour terminal gets the settled crest
//!   without the intro.
//! - The block is found by its crest mark, never by index or sequence: a
//!   `/clear`, `/new` or a replayed session leaves no crest, and the
//!   controller lets go.
//! - The crest changes only while its rows are on screen. The regular layout
//!   leaves rows that scrolled off in the terminal's scrollback, and a change
//!   to one of them makes the line writer clear the screen and the scrollback
//!   and replay the document. `Ui.guardCrest`, run before every regular
//!   frame and before every tick, stops the intro where it is when the top
//!   has left the screen (`finishNow` with `top_visible` false), and snaps it
//!   while the top is still on screen when the next frame would push it off.
//! - The text rows take the active theme's colours (accent, muted, dim,
//!   text), and the highlights the tones of a light or a dark background.
const std = @import("std");
const crest = @import("crest.zig");
const transcript = @import("transcript.zig");
const color_detect = @import("color_detect.zig");
const theme = @import("theme.zig");

const Allocator = std.mem.Allocator;

pub const duration_ms: i64 = 1800;
pub const frame_interval_ms: u32 = 33;
pub const total_frames: u32 = 54;

/// How the crest is shown.
pub const Mode = enum {
    /// No crest at all.
    off,
    /// The settled crest, without the intro.
    still,
    /// The intro, then the settled crest.
    animate,
};

/// What decides the mode. Every field but `depth` can only turn it off.
pub const Gate = struct {
    tty: bool,
    test_build: bool,
    /// The quiet startup prints nothing (pi's `quietStartup: true`).
    quiet: bool,
    /// `-p`: a print-mode prompt.
    print: bool,
    /// `PZ_NO_ANIM` is set.
    no_anim: bool,
    /// `NO_COLOR` is set.
    no_color: bool,
    depth: color_detect.ColorDepth,
};

pub fn mode(gate: Gate) Mode {
    if (!gate.tty or gate.test_build or gate.quiet or gate.print or gate.no_anim or gate.no_color) return .off;
    return switch (gate.depth) {
        .none => .off,
        .basic => .still,
        .c256, .truecolor => .animate,
    };
}

/// The crest's text colours from the active theme: the version in the
/// accent, the tagline muted, the labels and the folder line dim, the model in
/// the text colour; and whether the theme's background is light.
fn themeInk() crest.Ink {
    const t = theme.get();
    return .{ .title = t.accent, .sub = t.muted, .run = t.dim, .value = t.text, .light = isLight(t) };
}

/// A theme is light when its message ground is: the one background every
/// theme sets (pi's `userMessageBg`). A ground that is not RGB says nothing,
/// and the crest takes the dark tones.
fn isLight(t: *const theme.Theme) bool {
    return switch (t.user_msg_bg) {
        .rgb => |v| crest.Rgb.luma(.{
            .r = @floatFromInt((v >> 16) & 0xFF),
            .g = @floatFromInt((v >> 8) & 0xFF),
            .b = @floatFromInt(v & 0xFF),
        }) > 0.5,
        else => false,
    };
}

pub const Controller = struct {
    /// The intro is running: a frame is due every `frame_interval_ms`.
    active: bool = false,
    /// A crest is on screen and follows the terminal's size.
    shown: bool = false,
    start_ms: i64 = 0,
    last_step: u32 = std.math.maxInt(u32),
    width: usize = 0,
    height: usize = 0,
    /// `pz v<version> (<hash>)`, static.
    version: []const u8 = "",
    /// The run line (cwd, session), owned.
    info: []u8 = &.{},
    /// The model and its thinking level the panel names, owned.
    model: []u8 = &.{},
    thinking: []u8 = &.{},
    /// The `t` of the frame on screen: 1.0 once settled, less when the intro
    /// stopped where it was (`finishNow` with its first row off screen).
    shown_t: f32 = 1.0,

    pub fn deinit(self: *Controller, alloc: Allocator) void {
        alloc.free(self.info);
        alloc.free(self.model);
        alloc.free(self.thinking);
        self.* = .{};
    }

    fn opts(self: *const Controller, width: usize, height: usize, t: f32) crest.Opts {
        return .{
            .width = width,
            .height = height,
            .version = self.version,
            .info = self.info,
            .model = self.model,
            .thinking = self.thinking,
            .t = t,
            .ink = themeInk(),
        };
    }

    /// Pushes the crest as the next transcript block: frame 0 of the intro
    /// when `animate`, the settled frame otherwise. Pass `now_ms = 0` to arm
    /// the clock on the first `tick` after the first frame has flushed.
    pub fn start(
        self: *Controller,
        alloc: Allocator,
        tr: *transcript.Transcript,
        now_ms: i64,
        width: usize,
        height: usize,
        version: []const u8,
        info: []const u8,
        model: []const u8,
        thinking: []const u8,
        animate: bool,
    ) transcript.Transcript.AppendError!void {
        var next: Controller = .{
            .active = animate,
            .shown = true,
            .start_ms = now_ms,
            .last_step = 0,
            .width = width,
            .height = height,
            .version = version,
        };
        errdefer next.deinit(alloc);
        next.info = try alloc.dupe(u8, info);
        next.model = try alloc.dupe(u8, model);
        next.thinking = try alloc.dupe(u8, thinking);
        var parts = try crest.build(transcript.Part, alloc, next.opts(width, height, if (animate) 0.0 else 1.0));
        defer parts.deinit(alloc);
        try tr.pushCrest(parts.items);
        self.deinit(alloc);
        self.* = next;
    }

    /// Draws the crest at progress `t` and size `width` x `height` over the
    /// crest block. False when the transcript has no crest any more.
    fn redraw(self: *Controller, alloc: Allocator, tr: *transcript.Transcript, t: f32, width: usize, height: usize) transcript.Transcript.AppendError!bool {
        const idx = tr.crestIndex() orelse {
            self.active = false;
            self.shown = false;
            return false;
        };
        var parts = try crest.build(transcript.Part, alloc, self.opts(width, height, t));
        defer parts.deinit(alloc);
        try tr.replaceBlockParts(idx, parts.items);
        self.width = width;
        self.height = height;
        self.shown_t = t;
        return true;
    }

    /// One tick of the intro; true when the crest changed and the screen
    /// needs a redraw. Settles and stops at `duration_ms`.
    pub fn tick(
        self: *Controller,
        alloc: Allocator,
        tr: *transcript.Transcript,
        now_ms: i64,
        width: usize,
        height: usize,
    ) transcript.Transcript.AppendError!bool {
        if (!self.active) return false;
        if (self.start_ms == 0) self.start_ms = now_ms;
        const elapsed = @max(now_ms - self.start_ms, 0);
        const t: f32 = if (elapsed >= duration_ms)
            1.0
        else
            @as(f32, @floatFromInt(elapsed)) / @as(f32, @floatFromInt(duration_ms));
        const step: u32 = @intFromFloat(@round(t * @as(f32, @floatFromInt(total_frames))));
        if (step == self.last_step and width == self.width and height == self.height and t < 1.0) return false;
        self.last_step = step;
        const changed = try self.redraw(alloc, tr, t, width, height);
        if (t >= 1.0) self.active = false;
        return changed;
    }

    /// Snaps to the settled frame (any keypress), or, when the crest's first
    /// row has scrolled off (`top_visible` false), stops the intro where it
    /// is.
    pub fn finishNow(
        self: *Controller,
        alloc: Allocator,
        tr: *transcript.Transcript,
        width: usize,
        height: usize,
        top_visible: bool,
    ) transcript.Transcript.AppendError!bool {
        if (!self.active) return false;
        self.active = false;
        if (!top_visible) return false;
        return self.redraw(alloc, tr, 1.0, width, height);
    }

    /// The terminal was resized. A settled crest is drawn again at the new
    /// size (centred, and in the tier the size picks); a running intro picks
    /// the size up on its next tick.
    pub fn resized(
        self: *Controller,
        alloc: Allocator,
        tr: *transcript.Transcript,
        width: usize,
        height: usize,
    ) transcript.Transcript.AppendError!bool {
        if (!self.shown or self.active) return false;
        if (width == self.width and height == self.height) return false;
        return self.redraw(alloc, tr, 1.0, width, height);
    }

    /// The panel names the model and the thinking level the run uses; it
    /// follows a change of either (Ctrl+P, Shift+Tab, `/model`) while every
    /// row the change touches is on screen: `first_row` is the document's
    /// first row on screen (0 when the crest's own first row is). B5b: a
    /// crest whose art has scrolled off still follows while its panel rows
    /// are on screen; a row the regular layout left in the terminal's
    /// scrollback is never changed. A running intro picks the new names up
    /// on its next tick. True when the crest changed.
    pub fn follow(
        self: *Controller,
        alloc: Allocator,
        tr: *transcript.Transcript,
        model: []const u8,
        thinking: []const u8,
        width: usize,
        height: usize,
        first_row: usize,
    ) transcript.Transcript.AppendError!bool {
        if (!self.shown) return false;
        if (std.mem.eql(u8, model, self.model) and std.mem.eql(u8, thinking, self.thinking)) return false;
        if (!self.active and first_row > 0 and !try self.keepsRows(alloc, model, thinking, width, height, first_row)) return false;
        const next_model = try alloc.dupe(u8, model);
        errdefer alloc.free(next_model);
        const next_thinking = try alloc.dupe(u8, thinking);
        alloc.free(self.model);
        alloc.free(self.thinking);
        self.model = next_model;
        self.thinking = next_thinking;
        if (self.active) return false;
        // The frame on screen is drawn again at its own `t`: a crest stopped
        // mid-intro keeps its art exactly as the scrollback holds it.
        return self.redraw(alloc, tr, if (first_row == 0) 1.0 else self.shown_t, width, height);
    }

    /// Whether the crest drawn for `model` and `thinking` keeps its first
    /// `first_row` rows as the frame on screen has them, so that following
    /// the change touches only rows on screen.
    fn keepsRows(self: *const Controller, alloc: Allocator, model: []const u8, thinking: []const u8, width: usize, height: usize, first_row: usize) Allocator.Error!bool {
        if (width != self.width or height != self.height) return false;
        var shown = try crest.build(crest.Part, alloc, self.opts(width, height, self.shown_t));
        defer shown.deinit(alloc);
        var next_opts = self.opts(width, height, self.shown_t);
        next_opts.model = model;
        next_opts.thinking = thinking;
        var next = try crest.build(crest.Part, alloc, next_opts);
        defer next.deinit(alloc);
        const shown_text = try crest.plainText(alloc, shown.items);
        defer alloc.free(shown_text);
        const next_text = try crest.plainText(alloc, next.items);
        defer alloc.free(next_text);
        var shown_rows = std.mem.splitScalar(u8, shown_text, '\n');
        var next_rows = std.mem.splitScalar(u8, next_text, '\n');
        for (0..first_row) |_| {
            const a = shown_rows.next() orelse return next_rows.next() == null;
            const b = next_rows.next() orelse return false;
            if (!std.mem.eql(u8, a, b)) return false;
        }
        return true;
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const frame = @import("frame.zig");

const test_version = "pz v0.1.8 (abc1234)";
const test_info = "~/proj · demo";
const test_model = "hub01/qwen4-35b-a3b";

/// The rendered rows of `tr` in a `w` x `h` frame.
fn renderRows(alloc: Allocator, tr: *transcript.Transcript, w: usize, h: usize) ![][]u8 {
    var frm = try frame.Frame.init(alloc, w, h);
    defer frm.deinit(alloc);
    try tr.render(&frm, .{ .x = 0, .y = 0, .w = w, .h = h });
    const rows = try alloc.alloc([]u8, h);
    var made: usize = 0;
    errdefer {
        for (rows[0..made]) |row| alloc.free(row);
        alloc.free(rows);
    }
    for (0..h) |y| {
        var line: std.ArrayList(u8) = .empty;
        errdefer line.deinit(alloc);
        for (0..w) |x| {
            const c = try frm.cell(x, y);
            var buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(if (c.cp == 0) ' ' else c.cp, &buf) catch 1;
            try line.appendSlice(alloc, buf[0..n]);
        }
        rows[y] = try line.toOwnedSlice(alloc);
        made += 1;
    }
    return rows;
}

fn freeRows(alloc: Allocator, rows: [][]u8) void {
    for (rows) |row| alloc.free(row);
    alloc.free(rows);
}

/// The first and last non-blank cell columns of a rendered row.
fn inkSpan(row: []const u8) ?struct { first: usize, last: usize } {
    var col: usize = 0;
    var first: ?usize = null;
    var last: usize = 0;
    var view = std.unicode.Utf8View.initUnchecked(row);
    var it = view.iterator();
    while (it.nextCodepointSlice()) |cp| : (col += 1) {
        if (!std.mem.eql(u8, cp, " ")) {
            if (first == null) first = col;
            last = col;
        }
    }
    return if (first) |f| .{ .first = f, .last = last } else null;
}

/// The crest in `rows[0..n]` is centred by display width. The art is a box:
/// its top row (full width, the shadow's column included) has as many blank
/// cells on its left as on its right, give or take one, and every art row
/// starts in the same column (each starts with the `p`'s stem). Every row
/// under the art (the panel's frame and lines) is centred the same way on its
/// own.
fn expectCentred(rows: []const []const u8, n: usize, w: usize, h: usize) !void {
    const art_rows: usize = crest.artRows(crest.tierFor(w, h));
    var box_left: ?usize = null;
    for (rows[0..n], 0..) |row, y| {
        const ink = inkSpan(row) orelse continue;
        if (y > 0 and y < art_rows) {
            if (ink.first != box_left.?) {
                std.debug.print("art row {d} at width {d} starts at {d}, the top row at {d}: '{s}'\n", .{ y, w, ink.first, box_left.?, row });
                return error.TestUnexpectedResult;
            }
            continue;
        }
        if (y == 0) box_left = ink.first;
        const left = ink.first;
        const right = w - 1 - ink.last;
        const diff = if (left > right) left - right else right - left;
        if (diff > 1) {
            std.debug.print("row {d} at width {d} is not centred (left {d}, right {d}): '{s}'\n", .{ y, w, left, right, row });
            return error.TestUnexpectedResult;
        }
    }
}

test "startup_anim: the settled crest is the top block and centred at 40, 80, 120 and 200 columns" {
    const alloc = std.testing.allocator;
    for ([_]usize{ 40, 80, 120, 200 }) |w| {
        const h: usize = 40;
        var tr = transcript.Transcript.init(alloc);
        defer tr.deinit();
        var ctl: Controller = .{};
        defer ctl.deinit(alloc);
        try ctl.start(alloc, &tr, 1000, w, h, test_version, test_info, test_model, "high", false);
        try tr.styledText("header below the crest", .{});
        const rows = try renderRows(alloc, &tr, w, h);
        defer freeRows(alloc, rows);
        const crest_rows = crest.rowsFor(crest.tierFor(w, h));
        // The first row of the screen is the crest's first row.
        try std.testing.expect(inkSpan(rows[0]) != null);
        // The art's top row is its full width: centred as a box.
        try expectCentred(rows, crest_rows, w, h);
        // The header comes after the crest, not before it.
        var header_row: ?usize = null;
        for (rows, 0..) |row, y| {
            if (std.mem.indexOf(u8, row, "header below the crest") != null) header_row = y;
        }
        try std.testing.expect(header_row.? >= crest_rows);
    }
}

test "startup_anim: the crest re-centres after a resize, in the tier of the new size" {
    const alloc = std.testing.allocator;
    var tr = transcript.Transcript.init(alloc);
    defer tr.deinit();
    var ctl: Controller = .{};
    defer ctl.deinit(alloc);
    try ctl.start(alloc, &tr, 1000, 120, 40, test_version, test_info, test_model, "high", false);
    try std.testing.expect(!ctl.active);
    const wide_rows = std.mem.count(u8, tr.blocks.items[0].text(), "\n") + 1;
    try std.testing.expectEqual(crest.rowsFor(.wide), wide_rows);

    // Narrower and shorter: the medium tier, centred in 60 columns.
    try std.testing.expect(try ctl.resized(alloc, &tr, 60, 24));
    try std.testing.expectEqual(crest.rowsFor(.medium), std.mem.count(u8, tr.blocks.items[0].text(), "\n") + 1);
    const rows = try renderRows(alloc, &tr, 60, 24);
    defer freeRows(alloc, rows);
    try expectCentred(rows, crest.rowsFor(.medium), 60, 24);
    // The same size again changes nothing.
    try std.testing.expect(!try ctl.resized(alloc, &tr, 60, 24));

    // A transcript without the crest (after `/clear`) lets the controller go.
    for (tr.blocks.items) |*b| b.deinit(alloc);
    tr.blocks.items.len = 0;
    try tr.styledText("new conversation", .{});
    try std.testing.expect(!try ctl.resized(alloc, &tr, 100, 30));
    try std.testing.expect(!ctl.shown);
    try std.testing.expectEqualStrings("new conversation", tr.blocks.items[0].text());
}

test "startup_anim: the intro runs in place, settles, and costs nothing after" {
    const alloc = std.testing.allocator;
    var tr = transcript.Transcript.init(alloc);
    defer tr.deinit();
    var ctl: Controller = .{};
    defer ctl.deinit(alloc);
    // Frame 0 is in the transcript before any tick: first-frame latency 0.
    try ctl.start(alloc, &tr, 0, 100, 30, test_version, test_info, test_model, "high", true);
    try std.testing.expect(ctl.active);
    try std.testing.expectEqual(@as(usize, 1), tr.blocks.items.len);
    const rows = crest.rowsFor(crest.tierFor(100, 30));
    // The first tick arms the clock; frames follow in place.
    _ = try ctl.tick(alloc, &tr, 5000, 100, 30);
    try std.testing.expect(try ctl.tick(alloc, &tr, 5400, 100, 30));
    try std.testing.expect(ctl.active);
    try std.testing.expectEqual(@as(usize, 1), tr.blocks.items.len);
    try std.testing.expectEqual(rows, std.mem.count(u8, tr.blocks.items[0].text(), "\n") + 1);
    // Past the duration it settles and stops.
    try std.testing.expect(try ctl.tick(alloc, &tr, 5000 + duration_ms, 100, 30));
    try std.testing.expect(!ctl.active);
    const rev = tr.blocks.items[0].rev;
    try std.testing.expect(!try ctl.tick(alloc, &tr, 9000, 100, 30));
    try std.testing.expectEqual(rev, tr.blocks.items[0].rev);
}

test "startup_anim: a keypress snaps the intro to the settled frame" {
    const alloc = std.testing.allocator;
    var tr = transcript.Transcript.init(alloc);
    defer tr.deinit();
    var ctl: Controller = .{};
    defer ctl.deinit(alloc);
    try ctl.start(alloc, &tr, 0, 80, 24, test_version, test_info, test_model, "high", true);
    _ = try ctl.tick(alloc, &tr, 1000, 80, 24);
    try std.testing.expect(try ctl.tick(alloc, &tr, 1300, 80, 24));
    try std.testing.expect(try ctl.finishNow(alloc, &tr, 80, 24, true));
    try std.testing.expect(!ctl.active);
    var settled = try crest.build(crest.Part, alloc, .{ .width = 80, .height = 24, .version = test_version, .info = test_info, .model = test_model, .thinking = "high" });
    defer settled.deinit(alloc);
    const want = try crest.plainText(alloc, settled.items);
    defer alloc.free(want);
    try std.testing.expectEqualStrings(want, tr.blocks.items[0].text());
    // A second key is a no-op.
    try std.testing.expect(!try ctl.finishNow(alloc, &tr, 80, 24, true));
}

test "startup_anim: a crest whose top scrolled off is never drawn again by the intro" {
    const alloc = std.testing.allocator;
    var tr = transcript.Transcript.init(alloc);
    defer tr.deinit();
    var ctl: Controller = .{};
    defer ctl.deinit(alloc);
    try ctl.start(alloc, &tr, 0, 80, 24, test_version, test_info, test_model, "high", true);
    _ = try ctl.tick(alloc, &tr, 1000, 80, 24);
    try std.testing.expect(try ctl.tick(alloc, &tr, 1300, 80, 24));
    const rev = tr.blocks.items[0].rev;
    // The top row left the screen: the intro stops where it is, and later
    // ticks draw nothing.
    try std.testing.expect(!try ctl.finishNow(alloc, &tr, 80, 24, false));
    try std.testing.expect(!ctl.active);
    try std.testing.expectEqual(rev, tr.blocks.items[0].rev);
    try std.testing.expect(!try ctl.tick(alloc, &tr, 1500, 80, 24));
    try std.testing.expect(!try ctl.tick(alloc, &tr, 1000 + duration_ms, 80, 24));
    try std.testing.expectEqual(rev, tr.blocks.items[0].rev);
}

test "startup_anim: the crest's text rows take the active theme's colours" {
    const alloc = std.testing.allocator;
    const before = theme.get();
    defer theme.setActive(before);
    theme.setActive(&theme.light);
    var tr = transcript.Transcript.init(alloc);
    defer tr.deinit();
    var ctl: Controller = .{};
    defer ctl.deinit(alloc);
    try ctl.start(alloc, &tr, 0, 80, 24, test_version, test_info, test_model, "high", false);
    var frm = try frame.Frame.init(alloc, 80, 24);
    defer frm.deinit(alloc);
    try tr.render(&frm, .{ .x = 0, .y = 0, .w = 80, .h = 24 });
    // The medium panel: its top border carries the version (the accent), its
    // bottom border the folder line (dim).
    const title_y = crest.medium_art_rows;
    const run_y = title_y + 1;
    const at = struct {
        fn cp(f: *frame.Frame, y: usize, want: u21) !frame.Cell {
            var x: usize = 0;
            while (x < f.w) : (x += 1) {
                const c = try f.cell(x, y);
                if (c.cp == want) return c;
            }
            return error.TestUnexpectedResult;
        }
    };
    try std.testing.expect((try at.cp(&frm, title_y, 'p')).style.fg.eql(theme.light.accent));
    try std.testing.expect((try at.cp(&frm, run_y, '~')).style.fg.eql(theme.light.dim));
    // The light theme is light: the frame and the star take the light tones,
    // never a near-white highlight.
    try std.testing.expect(isLight(&theme.light));
    try std.testing.expect(!isLight(&theme.dark));
}

test "startup_anim: the panel follows the model and the thinking level, while the crest is on screen" {
    const alloc = std.testing.allocator;
    var tr = transcript.Transcript.init(alloc);
    defer tr.deinit();
    var ctl: Controller = .{};
    defer ctl.deinit(alloc);
    try ctl.start(alloc, &tr, 0, 120, 40, test_version, test_info, test_model, "high", false);
    try std.testing.expect(std.mem.indexOf(u8, tr.blocks.items[0].text(), "hub01/qwen4-35b-a3b · thinking high") != null);
    // Ctrl+P to another model, Shift+Tab to another level: the panel names
    // the new ones, and the old model is nowhere in the crest.
    try std.testing.expect(try ctl.follow(alloc, &tr, "minimax/MiniMax-M3", "xhigh", 120, 40, 0));
    const text = tr.blocks.items[0].text();
    try std.testing.expect(std.mem.indexOf(u8, text, "minimax/MiniMax-M3 · thinking xhigh") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "qwen4") == null);
    // The same names again change nothing.
    const rev = tr.blocks.items[0].rev;
    try std.testing.expect(!try ctl.follow(alloc, &tr, "minimax/MiniMax-M3", "xhigh", 120, 40, 0));
    try std.testing.expectEqual(rev, tr.blocks.items[0].rev);
    // A running intro takes the new names on its next frame.
    var tr2 = transcript.Transcript.init(alloc);
    defer tr2.deinit();
    var anim: Controller = .{};
    defer anim.deinit(alloc);
    try anim.start(alloc, &tr2, 0, 120, 40, test_version, test_info, test_model, "high", true);
    try std.testing.expect(!try anim.follow(alloc, &tr2, "other/model", "low", 120, 40, 0));
    _ = try anim.tick(alloc, &tr2, 1000, 120, 40);
    try std.testing.expect(try anim.tick(alloc, &tr2, 1000 + duration_ms, 120, 40));
    try std.testing.expect(std.mem.indexOf(u8, tr2.blocks.items[0].text(), "other/model · thinking low") != null);
}

test "B5B-CREST-ROWS the panel follows while every row it changes is on screen" {
    const alloc = std.testing.allocator;
    var tr = transcript.Transcript.init(alloc);
    defer tr.deinit();
    var ctl: Controller = .{};
    defer ctl.deinit(alloc);
    try ctl.start(alloc, &tr, 0, 120, 40, test_version, test_info, test_model, "high", false);
    try std.testing.expectEqual(crest.Tier.wide, crest.tierFor(120, 40));
    const row = crest.modelRow(.wide);
    // The art has scrolled off and the first row on screen is the model's
    // own: a model as wide changes that row alone, so the panel follows.
    try std.testing.expect(try ctl.follow(alloc, &tr, "hub01/qwen4-35b-a3c", "high", 120, 40, row));
    try std.testing.expect(std.mem.indexOf(u8, tr.blocks.items[0].text(), "hub01/qwen4-35b-a3c") != null);
    // The model row has scrolled off too: nothing changes, and the panel
    // follows once the row is back on screen.
    const rev = tr.blocks.items[0].rev;
    try std.testing.expect(!try ctl.follow(alloc, &tr, "hub01/qwen4-35b-a3d", "high", 120, 40, row + 1));
    try std.testing.expectEqual(rev, tr.blocks.items[0].rev);
    try std.testing.expect(std.mem.indexOf(u8, tr.blocks.items[0].text(), "hub01/qwen4-35b-a3c") != null);
    try std.testing.expect(try ctl.follow(alloc, &tr, "hub01/qwen4-35b-a3d", "high", 120, 40, row));
    // A model wide enough to widen the panel changes its top border, which
    // sits above the model row: the panel follows only while that border
    // is on screen.
    const wide = "a-provider-with-a-long-name/a-model-whose-id-is-long-enough-to-widen";
    try std.testing.expect(!try ctl.follow(alloc, &tr, wide, "high", 120, 40, row));
    try std.testing.expect(std.mem.indexOf(u8, tr.blocks.items[0].text(), "hub01/qwen4-35b-a3d") != null);
    try std.testing.expect(try ctl.follow(alloc, &tr, wide, "high", 120, 40, crest.artRows(.wide) + 1));
    try std.testing.expect(std.mem.indexOf(u8, tr.blocks.items[0].text(), wide) != null);
}

test "startup_anim: every gate turns the crest off; 16 colours keep it still" {
    const on: Gate = .{ .tty = true, .test_build = false, .quiet = false, .print = false, .no_anim = false, .no_color = false, .depth = .truecolor };
    try std.testing.expectEqual(Mode.animate, mode(on));
    var g = on;
    g.tty = false;
    try std.testing.expectEqual(Mode.off, mode(g));
    g = on;
    g.test_build = true;
    try std.testing.expectEqual(Mode.off, mode(g));
    g = on;
    g.quiet = true;
    try std.testing.expectEqual(Mode.off, mode(g));
    g = on;
    g.print = true;
    try std.testing.expectEqual(Mode.off, mode(g));
    g = on;
    g.no_anim = true;
    try std.testing.expectEqual(Mode.off, mode(g));
    g = on;
    g.no_color = true;
    try std.testing.expectEqual(Mode.off, mode(g));
    g = on;
    g.depth = .none;
    try std.testing.expectEqual(Mode.off, mode(g));
    g = on;
    g.depth = .basic;
    try std.testing.expectEqual(Mode.still, mode(g));
    g = on;
    g.depth = .c256;
    try std.testing.expectEqual(Mode.animate, mode(g));
}
