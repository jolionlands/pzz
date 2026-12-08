//! The startup crest of the `pz` TUI, as styled parts.
//!
//! A `pz` monogram drawn in half blocks (`▀ ▄ █`: two pixel rows to a row of
//! text) with a shaded drop shadow, over a framed welcome panel that names the
//! version, the model and its thinking level, and the folder and the session.
//! Everything is centred in the width it is given by display width. `build`
//! draws one frame of the intro at progress `t` in `[0, 1]`; `t = 1` is the
//! settled frame the screen keeps.
//!
//! The intro (`t` from 0 to 1; 1.8 s in the TUI):
//! - 0.00-0.46: particles converge from both sides onto the letters, and each
//!   cell crystallizes (`░ ▒ ▓`, then its half blocks) as they arrive, left to
//!   right, fading in from slate along the aurora gradient, which flows and
//!   settles by 0.90.
//! - 0.10-0.70: a soft glow (`░`) blooms around the letters and fades.
//! - 0.46-0.64: the lock-in flash: the whole monogram pulses toward the gleam.
//! - 0.48-0.70: the shadow (darker tones of the gradient, one pixel down and
//!   right) fades in.
//! - 0.36-0.80: a wave runs once under the letters (`▁▂▃▄▅▆▇`, wide crest),
//!   and the panel's frame draws itself clockwise behind a bright head.
//! - 0.52-0.92: the panel's lines type in and fade in.
//! - 0.60-0.92: a diagonal specular sweep crosses the letters.
//! - 0.10-0.95: sparkles twinkle in the margins.
//!
//! Every frame of a tier has the same rows: the panel's frame is there as a
//! faint ghost before it draws, so nothing below the crest moves while it
//! animates. Glyphs are block elements (U+2580-259F), box drawing and the
//! star glyphs `· ✧ ✦ ✹`: one cell each in Windows Terminal's default font.
//! The gradient, the gleam, the glow, the shadow and the frame take tones made
//! for a dark or a light terminal (`Ink.light`).
//!
//! The file depends on nothing but `frame.zig` and `wcwidth.zig`, so the frame
//! dump under `tools/` can draw the same frames outside the TUI.
const std = @import("std");
const frame = @import("frame.zig");
const wc = @import("wcwidth.zig");

const Allocator = std.mem.Allocator;

/// One styled run of text. The TUI builds `transcript.Part`s with the same
/// two fields; `build` takes the part type as a parameter.
pub const Part = struct {
    text: []const u8,
    st: frame.Style = .{},
};

pub const Tier = enum { wide, medium, compact };

pub const tagline = "native zig coding harness";

/// The large monogram as pixels (`#` lit), 36 x 12: six rows of half blocks.
/// The `p` keeps its descender; the `z` sits on the bowl's baseline.
pub const wide_px = [_][]const u8{
    ".############......#################",
    "##############.....#################",
    "###.........###...............#####.",
    "###.........###............#####....",
    "###.........###.........#####.......",
    "###.........###......#####..........",
    "###.........###....#####............",
    "##############.....#################",
    "#############......#################",
    "###.................................",
    "###.................................",
    "###.................................",
};
pub const wide_cols: usize = 36;
pub const wide_art_rows: usize = wide_px.len / 2;

/// The medium monogram as pixels, 24 x 8: four rows of half blocks.
pub const medium_px = [_][]const u8{
    ".########....###########",
    "#########....###########",
    "##......##........####..",
    "##......##....####......",
    "#########....###########",
    "########.....###########",
    "##......................",
    "##......................",
};
pub const medium_cols: usize = 24;
pub const medium_art_rows: usize = medium_px.len / 2;

/// The panel under the wide monogram: its frame and three lines.
const wide_panel_rows: usize = 5;
/// The panel under the medium monogram: a frame whose two borders carry the
/// text.
const medium_panel_rows: usize = 2;

/// The smallest terminal each tier is drawn in. The wide crest takes twelve
/// rows (six of art, the wave row and the five-row panel), the medium one six;
/// below `medium_min_w` columns or `medium_min_h` rows the crest is one line
/// and the run line.
///
/// The heights leave the rest of the first screen its room: under a medium
/// crest, an owner-sized start (the hints, four summary lines, a warning line
/// and their gaps, 11 rows) and the editor's five rows need 24 rows; under 24
/// the crest's top would scroll off the first screen. The wide crest with the
/// same start needs 30 of the 34.
pub const wide_min_w: usize = 72;
pub const wide_min_h: usize = 34;
pub const medium_min_w: usize = 44;
pub const medium_min_h: usize = 24;

/// Empty columns on each side of the art where sparkles and the glow may
/// appear.
const margin: usize = 4;
/// How far outside the art the converging particles start.
const reach: usize = 12;

pub fn tierFor(width: usize, height: usize) Tier {
    if (width >= wide_min_w and height >= wide_min_h) return .wide;
    if (width >= medium_min_w and height >= medium_min_h) return .medium;
    return .compact;
}

/// The rows the crest takes at a tier, in every frame.
pub fn rowsFor(tier: Tier) usize {
    return switch (tier) {
        .wide => wide_art_rows + 1 + wide_panel_rows,
        .medium => medium_art_rows + medium_panel_rows,
        .compact => 2,
    };
}

/// The row of the crest that names the model: the wide panel's model line,
/// the medium panel's top border, the one-line crest's title.
pub fn modelRow(tier: Tier) usize {
    return switch (tier) {
        .wide => wide_art_rows + 1 + 2,
        .medium => medium_art_rows,
        .compact => 0,
    };
}

/// The rows of art at a tier (zero for the one-line crest).
pub fn artRows(tier: Tier) usize {
    return switch (tier) {
        .wide => wide_art_rows,
        .medium => medium_art_rows,
        .compact => 0,
    };
}

pub const Rgb = struct {
    r: f32,
    g: f32,
    b: f32,

    pub fn toU24(self: Rgb) u24 {
        const r: u24 = @intFromFloat(std.math.clamp(self.r, 0.0, 255.0));
        const g: u24 = @intFromFloat(std.math.clamp(self.g, 0.0, 255.0));
        const b: u24 = @intFromFloat(std.math.clamp(self.b, 0.0, 255.0));
        return (r << 16) | (g << 8) | b;
    }

    fn of(v: u24) Rgb {
        return .{
            .r = @floatFromInt((v >> 16) & 0xFF),
            .g = @floatFromInt((v >> 8) & 0xFF),
            .b = @floatFromInt(v & 0xFF),
        };
    }

    fn lerp(a: Rgb, b: Rgb, t: f32) Rgb {
        const k = std.math.clamp(t, 0.0, 1.0);
        return .{
            .r = a.r + (b.r - a.r) * k,
            .g = a.g + (b.g - a.g) * k,
            .b = a.b + (b.b - a.b) * k,
        };
    }

    /// Relative luminance in `[0, 1]` (sRGB weights, no gamma).
    pub fn luma(self: Rgb) f32 {
        return (0.2126 * self.r + 0.7152 * self.g + 0.0722 * self.b) / 255.0;
    }
};

/// The tones of one background. The aurora runs indigo, cyan, mint, violet
/// and back to indigo, so the gradient can flow without a seam.
const Palette = struct {
    stops: [4]Rgb,
    /// The peak of the sweep, the flash, the sparkles and the frame's head.
    gleam: Rgb,
    /// A sparkle and a particle before they brighten.
    spark: Rgb,
    /// The letters fade in from it.
    slate: Rgb,
    /// The shadow mixes its letter's colour toward this, by `shadow_k`.
    shadow_to: Rgb,
    shadow_k: f32,
    /// The glow mixes the gradient toward this, by `glow_k`; a fading glow,
    /// shadow or flash goes toward it too (the background's own tone).
    ground: Rgb,
    glow_k: f32,
    /// The panel's frame before it draws.
    ghost: Rgb,
    /// The drawn frame mixes the gradient toward this, by `border_k`.
    border_to: Rgb,
    border_k: f32,

    fn aurora(self: *const Palette, u: f32) Rgb {
        const x = (u - @floor(u)) * 4.0;
        const i: usize = @min(@as(usize, @intFromFloat(@floor(x))), 3);
        return Rgb.lerp(self.stops[i], self.stops[(i + 1) % 4], x - @as(f32, @floatFromInt(i)));
    }
};

/// A dark terminal: bright stops, a near-white gleam, shadows toward black.
const dark_palette: Palette = .{
    .stops = .{ Rgb.of(0x6366F1), Rgb.of(0x22D3EE), Rgb.of(0x34D399), Rgb.of(0xC084FC) },
    .gleam = Rgb.of(0xF0FDFF),
    .spark = Rgb.of(0x22D3EE),
    .slate = Rgb.of(0x374151),
    .shadow_to = Rgb.of(0x05060B),
    .shadow_k = 0.66,
    .ground = Rgb.of(0x0B0F1A),
    .glow_k = 0.58,
    .ghost = Rgb.of(0x1F2937),
    .border_to = Rgb.of(0x1E293B),
    .border_k = 0.42,
};

/// A light terminal: deeper stops that read on white, and a deep violet
/// gleam: a highlight toward white would vanish into the background.
const light_palette: Palette = .{
    .stops = .{ Rgb.of(0x4F46E5), Rgb.of(0x0891B2), Rgb.of(0x059669), Rgb.of(0x9333EA) },
    .gleam = Rgb.of(0x4C1D95),
    .spark = Rgb.of(0x0E7490),
    .slate = Rgb.of(0xCBD5E1),
    .shadow_to = Rgb.of(0xE2E8F0),
    .shadow_k = 0.55,
    .ground = Rgb.of(0xFFFFFF),
    .glow_k = 0.45,
    .ghost = Rgb.of(0xE5E7EB),
    .border_to = Rgb.of(0xF1F5F9),
    .border_k = 0.25,
};

/// The cyclic aurora of a dark terminal at `u` (any real; only the fraction
/// counts).
pub fn auroraColor(u: f32) Rgb {
    return dark_palette.aurora(u);
}

fn ease(t: f32) f32 {
    const k = std.math.clamp(t, 0.0, 1.0);
    return 1.0 - (1.0 - k) * (1.0 - k) * (1.0 - k);
}

fn easeInOut(t: f32) f32 {
    const k = std.math.clamp(t, 0.0, 1.0);
    return k * k * (3.0 - 2.0 * k);
}

fn span(t: f32, from: f32, to: f32) f32 {
    return std.math.clamp((t - from) / (to - from), 0.0, 1.0);
}

/// `sin(pi * span)`: 0 at both ends of the window, 1 in its middle.
fn pulse(t: f32, from: f32, to: f32) f32 {
    if (t <= from or t >= to) return 0.0;
    return @sin(span(t, from, to) * std.math.pi);
}

fn rgbStyle(rgb: Rgb, bold: bool) frame.Style {
    return .{ .fg = .{ .rgb = rgb.toU24() }, .bold = bold };
}

/// A twinkle's glyph at its own phase `p` in `[0, 1]`.
fn twinkle(p: f32) []const u8 {
    if (p < 0.18) return "·";
    if (p < 0.38) return "✧";
    if (p < 0.55) return "✦";
    if (p < 0.70) return "✹";
    if (p < 0.85) return "✧";
    return "·";
}

fn hash(a: usize, b: usize, salt: u32) u32 {
    var h: u32 = @truncate((a *% 73856093) ^ (b *% 19349663) ^ salt);
    h ^= h >> 13;
    h *%= 0x5bd1e995;
    h ^= h >> 15;
    return h;
}

const spaces: [64]u8 = @splat(' ');
const wave_glyphs = [_][]const u8{ "▁", "▂", "▃", "▄", "▅", "▆", "▇" };

/// What one frame shows.
pub const Opts = struct {
    /// The width the block is drawn in (the transcript's full width).
    width: usize,
    /// The terminal's height; it picks the tier with the width.
    height: usize,
    /// `pz v<version> (<hash>)`.
    version: []const u8,
    /// The folder line: the cwd and the session (`Panels.runLineAlloc`).
    info: []const u8 = "",
    /// The run's model, as the status line names it.
    model: []const u8 = "",
    /// Its thinking level (`off`, `high`, ...); empty for a model that has
    /// none.
    thinking: []const u8 = "",
    /// Progress of the intro, `0` to `1`.
    t: f32 = 1.0,
    /// The colours of the text and the tones of the background.
    ink: Ink = .{},
};

/// The colours of the crest's text, and the background it is drawn on. The
/// TUI passes its theme's (accent, muted, dim, text) and whether the theme is
/// light, so the crest reads on a light terminal as well as on a dark one;
/// the defaults are the dark palette the frame dump draws. An RGB colour fades
/// in from slate during the intro; any other colour (the terminal's own
/// default, a palette index) cannot be mixed and is drawn as it is.
pub const Ink = struct {
    /// The version, bold.
    title: frame.Color = .{ .rgb = 0xE2E8F0 },
    /// The tagline.
    sub: frame.Color = .{ .rgb = 0x94A3B8 },
    /// The panel's labels and the folder line.
    run: frame.Color = .{ .rgb = 0x64748B },
    /// The panel's values: the model and its level.
    value: frame.Color = .{ .rgb = 0xCBD5E1 },
    /// The terminal's background is light.
    light: bool = false,
};

/// `to`'s style at fade-in progress `k`: slate mixed into an RGB colour, any
/// other colour as it is.
fn fadeIn(pal: *const Palette, to: frame.Color, k: f32, bold: bool) frame.Style {
    return switch (to) {
        .rgb => |v| rgbStyle(Rgb.lerp(pal.slate, Rgb.of(v), k), bold),
        else => .{ .fg = to, .bold = bold },
    };
}

/// One frame of the crest as parts, in `P` (a struct with `text` and `st`).
/// The parts borrow the strings of `opts` and static text.
pub fn build(comptime P: type, alloc: Allocator, opts: Opts) Allocator.Error!std.ArrayList(P) {
    var b: Builder(P) = .{
        .alloc = alloc,
        .t = std.math.clamp(opts.t, 0.0, 1.0),
        .width = opts.width,
        .opts = opts,
        .pal = if (opts.ink.light) &light_palette else &dark_palette,
        .canvas = try alloc.alloc(Cell, opts.width),
    };
    defer alloc.free(b.canvas);
    errdefer b.parts.deinit(alloc);
    switch (tierFor(opts.width, opts.height)) {
        .wide => {
            const art: Art = .{ .px = &wide_px, .cols = wide_cols };
            try b.artRows(art);
            try b.newline();
            try b.waveRow(art);
            try b.newline();
            try b.widePanel();
        },
        .medium => {
            try b.artRows(.{ .px = &medium_px, .cols = medium_cols });
            try b.newline();
            try b.mediumPanel();
        },
        .compact => {
            try b.compactTitle();
            try b.newline();
            try b.runLine(opts.info);
        },
    }
    return b.parts;
}

/// The text of a frame with its styles dropped.
pub fn plainText(alloc: Allocator, parts: []const Part) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    for (parts) |part| try out.appendSlice(alloc, part.text);
    return out.toOwnedSlice(alloc);
}

/// The prefix of `text` that fits in `max` cells, and whether text was cut.
/// A cut leaves one cell for the `…` the caller adds.
fn fitCells(text: []const u8, max: usize) struct { head: []const u8, cut: bool } {
    if (wc.strwidth(text) <= max) return .{ .head = text, .cut = false };
    if (max == 0) return .{ .head = "", .cut = false };
    var used: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const n = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        const end = @min(i + n, text.len);
        const cp = std.unicode.utf8Decode(text[i..end]) catch 0xFFFD;
        const w = wc.textCellWidth(cp);
        if (used + w > max - 1) break;
        used += w;
        i = end;
    }
    return .{ .head = text[0..i], .cut = true };
}

/// One cell of a row being drawn.
const Cell = struct {
    glyph: []const u8 = " ",
    st: frame.Style = .{},
    lit: bool = false,
};

/// A monogram: its pixels and its width in columns.
const Art = struct {
    px: []const []const u8,
    cols: usize,

    fn rows(self: Art) usize {
        return self.px.len / 2;
    }

    /// The art and its shadow's extra column.
    fn box(self: Art) usize {
        return self.cols + 1;
    }

    fn on(self: Art, x: isize, y: isize) bool {
        if (x < 0 or y < 0) return false;
        const ux: usize = @intCast(x);
        const uy: usize = @intCast(y);
        if (uy >= self.px.len or ux >= self.cols) return false;
        return self.px[uy][ux] == '#';
    }

    /// A shadow pixel: unlit, with a lit pixel one up and one left.
    fn shade(self: Art, x: isize, y: isize) bool {
        return !self.on(x, y) and self.on(x - 1, y - 1);
    }

    /// Whether the cell (column `c`, row `r`) has ink on both sides in its
    /// row: a counter or the gap between the letters.
    fn between(self: Art, c: isize, r: isize) bool {
        var left = false;
        var x = c - 1;
        while (x >= 0) : (x -= 1) {
            if (self.inked(x, r)) {
                left = true;
                break;
            }
        }
        if (!left) return false;
        x = c + 1;
        while (x < @as(isize, @intCast(self.cols))) : (x += 1) {
            if (self.inked(x, r)) return true;
        }
        return false;
    }

    /// Whether the cell (column `c`, row `r`) has a lit pixel.
    fn inked(self: Art, c: isize, r: isize) bool {
        return self.on(c, 2 * r) or self.on(c, 2 * r + 1);
    }
};

/// A text segment of a panel line.
const Seg = struct { text: []const u8, st: frame.Style };

fn Builder(comptime P: type) type {
    return struct {
        const Self = @This();

        alloc: Allocator,
        parts: std.ArrayList(P) = .empty,
        t: f32,
        width: usize,
        opts: Opts,
        pal: *const Palette,
        canvas: []Cell,

        fn push(self: *Self, text: []const u8, st: frame.Style) Allocator.Error!void {
            try self.parts.append(self.alloc, .{ .text = text, .st = st });
        }

        fn pad(self: *Self, n: usize) Allocator.Error!void {
            var left = n;
            while (left > 0) {
                const k = @min(left, spaces.len);
                try self.push(spaces[0..k], .{});
                left -= k;
            }
        }

        fn newline(self: *Self) Allocator.Error!void {
            try self.push("\n", .{});
        }

        /// The left padding that centres `n` columns in the width.
        fn centre(self: *const Self, n: usize) usize {
            return if (self.width > n) (self.width - n) / 2 else 0;
        }

        fn clear(self: *Self) void {
            @memset(self.canvas, .{});
        }

        /// Cell `x` of the canvas, when it can be drawn: the last column stays
        /// empty, so no row is as wide as the block (a scrollbar may take it).
        fn cell(self: *Self, x: isize) ?*Cell {
            if (x < 0 or self.width < 2) return null;
            const ux: usize = @intCast(x);
            if (ux >= self.width - 1) return null;
            return &self.canvas[ux];
        }

        fn put(self: *Self, x: isize, glyph: []const u8, st: frame.Style) void {
            const c = self.cell(x) orelse return;
            c.* = .{ .glyph = glyph, .st = st, .lit = true };
        }

        /// The canvas as parts: spaces up to each lit cell, trimmed after the
        /// last one.
        fn emitRow(self: *Self) Allocator.Error!void {
            var last: ?usize = null;
            for (self.canvas, 0..) |c, i| {
                if (c.lit) last = i;
            }
            const end = last orelse return;
            var gap: usize = 0;
            for (self.canvas[0 .. end + 1]) |c| {
                if (!c.lit) {
                    gap += 1;
                    continue;
                }
                try self.pad(gap);
                gap = 0;
                try self.push(c.glyph, c.st);
            }
        }

        // ── The monogram ───────────────────────────────────────────────────

        /// When the cell at art column `c` of art row `r` starts to
        /// crystallize: left to right, a little later further down.
        fn revealStart(art: Art, c: isize, r: isize) f32 {
            const u = @as(f32, @floatFromInt(c)) / @as(f32, @floatFromInt(art.cols));
            const v = @as(f32, @floatFromInt(r)) / @as(f32, @floatFromInt(art.rows()));
            return u * 0.34 + v * 0.06 - 0.02;
        }

        fn reveal(self: *const Self, art: Art, c: isize, r: isize) f32 {
            return std.math.clamp((self.t - revealStart(art, c, r)) / 0.14, 0.0, 1.0);
        }

        /// The gradient at pixel `(x, y)`, before fades and highlights.
        fn base(self: *const Self, art: Art, x: isize, y: isize) Rgb {
            const flow = (1.0 - ease(span(self.t, 0.0, 0.90))) * 0.85;
            const u = @as(f32, @floatFromInt(x)) / @as(f32, @floatFromInt(art.cols));
            const v = @as(f32, @floatFromInt(y)) / @as(f32, @floatFromInt(art.px.len));
            return self.pal.aurora((u * 0.82 + v * 0.18) * 0.75 + flow);
        }

        /// A lit pixel's colour in this frame: faded in, flashed, swept.
        fn letter(self: *const Self, art: Art, x: isize, y: isize, p: f32) Rgb {
            const t = self.t;
            var rgb = Rgb.lerp(self.pal.slate, self.base(art, x, y), p);
            rgb = Rgb.lerp(rgb, self.pal.gleam, pulse(t, 0.46, 0.64) * 0.55);
            if (t >= 0.60 and t < 0.92) {
                const sweep_t = span(t, 0.60, 0.92);
                const rows_f: f32 = @floatFromInt(art.rows());
                const pos = -6.0 + sweep_t * (@as(f32, @floatFromInt(art.cols)) + rows_f * 2.0 + 12.0);
                const d = @as(f32, @floatFromInt(x)) + @as(f32, @floatFromInt(@divFloor(y, 2))) * 2.0 - pos;
                const gleam = @exp(-(d * d) / 6.0) * (1.0 - sweep_t * 0.3);
                if (gleam > 0.02) rgb = Rgb.lerp(rgb, self.pal.gleam, std.math.clamp(gleam * 0.85, 0.0, 0.9));
            }
            return rgb;
        }

        /// A shadow pixel's colour: its caster's gradient toward the shadow
        /// tone, faded in from the ground. Null while it is not drawn.
        fn shadow(self: *const Self, art: Art, x: isize, y: isize) ?Rgb {
            const k = span(self.t, 0.48, 0.70);
            if (k <= 0.0) return null;
            const tone = Rgb.lerp(self.base(art, x - 1, y - 1), self.pal.shadow_to, self.pal.shadow_k);
            // It fades in from halfway to the ground, not from the ground
            // itself: on a light terminal that would be near-white.
            return Rgb.lerp(Rgb.lerp(tone, self.pal.ground, 0.5), tone, k);
        }

        const Px = union(enum) { empty, ink: Rgb, shade: Rgb };

        fn pixel(self: *const Self, art: Art, x: isize, y: isize, p: f32) Px {
            if (art.on(x, y)) return .{ .ink = self.letter(art, x, y, p) };
            if (art.shade(x, y)) if (self.shadow(art, x, y)) |rgb| return .{ .shade = rgb };
            return .empty;
        }

        /// The settled half-block glyph of a cell from its two pixels.
        fn halves(top: Px, bottom: Px) ?Cell {
            const t_rgb: ?Rgb = switch (top) {
                .empty => null,
                .ink, .shade => |rgb| rgb,
            };
            const b_rgb: ?Rgb = switch (bottom) {
                .empty => null,
                .ink, .shade => |rgb| rgb,
            };
            if (t_rgb == null and b_rgb == null) return null;
            if (t_rgb != null and b_rgb != null) {
                const same_kind = std.meta.activeTag(top) == std.meta.activeTag(bottom);
                // One object over both halves is a full block; a letter over
                // its shadow (or under it) is a half block on the shadow.
                if (same_kind) return .{ .glyph = "█", .st = rgbStyle(t_rgb.?, false), .lit = true };
                if (top == .ink) return .{ .glyph = "▀", .st = .{ .fg = .{ .rgb = t_rgb.?.toU24() }, .bg = .{ .rgb = b_rgb.?.toU24() } }, .lit = true };
                return .{ .glyph = "▄", .st = .{ .fg = .{ .rgb = b_rgb.?.toU24() }, .bg = .{ .rgb = t_rgb.?.toU24() } }, .lit = true };
            }
            if (t_rgb) |rgb| return .{ .glyph = "▀", .st = rgbStyle(rgb, false), .lit = true };
            return .{ .glyph = "▄", .st = rgbStyle(b_rgb.?, false), .lit = true };
        }

        fn artRows(self: *Self, art: Art) Allocator.Error!void {
            for (0..art.rows()) |r| {
                if (r > 0) try self.newline();
                self.clear();
                self.drawArtRow(art, @intCast(r));
                try self.emitRow();
            }
        }

        fn drawArtRow(self: *Self, art: Art, r: isize) void {
            const ax: isize = @intCast(self.centre(art.box()));
            const box: isize = @intCast(art.box());
            const m: isize = @intCast(margin);
            // The sparkles and the glow first: they live in empty cells, and
            // the letters, the shadow and the particles draw over them.
            var c: isize = -m;
            while (c < box + m) : (c += 1) {
                // Sparkles twinkle around the monogram, not in its counters.
                if (!art.between(c, r)) if (self.sparkle(@intCast(r + 1000), @intCast(c + 1000))) |lit| self.put(ax + c, lit.glyph, lit.st);
                if (self.glow(art, c, r)) |lit| self.put(ax + c, lit.glyph, lit.st);
            }
            self.particles(art, ax, r);
            c = 0;
            while (c < box) : (c += 1) {
                const p = self.reveal(art, c, r);
                if (p <= 0.0) continue;
                if (p < 0.9) {
                    if (!art.inked(c, r)) continue;
                    const glyph: []const u8 = if (p < 0.34) "░" else if (p < 0.67) "▒" else "▓";
                    const y = if (art.on(c, 2 * r)) 2 * r else 2 * r + 1;
                    self.put(ax + c, glyph, rgbStyle(self.letter(art, c, y, p), false));
                    continue;
                }
                const top = self.pixel(art, c, 2 * r, p);
                const bottom = self.pixel(art, c, 2 * r + 1, p);
                if (halves(top, bottom)) |drawn| {
                    if (self.cell(ax + c)) |slot| slot.* = drawn;
                }
            }
        }

        const Lit = struct { glyph: []const u8, st: frame.Style };

        /// The sparkle at cell `(row, col)` (shifted, so they are positive),
        /// if one is lit in this frame. A cell is a site when its hash falls
        /// in a sparse band, and the hash also gives it its own birth time.
        fn sparkle(self: *const Self, row: usize, col: usize) ?Lit {
            if (self.t >= 0.95) return null;
            const h = hash(row, col, 0x9E3779B9);
            if (h % 9 != 0) return null;
            const birth: f32 = 0.10 + @as(f32, @floatFromInt((h >> 8) % 100)) / 100.0 * 0.66;
            const p = (self.t - birth) / 0.20;
            if (p < 0.0 or p > 1.0) return null;
            const glow_k = @sin(p * std.math.pi);
            return .{ .glyph = twinkle(p), .st = rgbStyle(Rgb.lerp(self.pal.spark, self.pal.gleam, glow_k), glow_k > 0.6) };
        }

        /// The glow around the letters: empty cells within two cells of a
        /// revealed letter cell bloom (`░`, `▒` next to the letter) and fade.
        fn glow(self: *const Self, art: Art, c: isize, r: isize) ?Lit {
            const bloom = pulse(self.t, 0.10, 0.70);
            if (bloom <= 0.0) return null;
            if (c >= 0 and c < @as(isize, @intCast(art.box())) and art.inked(c, r)) return null;
            // Inside the monogram (a counter, the gap between the letters) a
            // halo reads as a fill: the glow stays outside the ink.
            if (art.between(c, r)) return null;
            var near: ?isize = null;
            var dr: isize = -2;
            while (dr <= 2) : (dr += 1) {
                var dc: isize = -2;
                while (dc <= 2) : (dc += 1) {
                    const nr = r + dr;
                    const nc = c + dc;
                    if (nr < 0 or nr >= @as(isize, @intCast(art.rows()))) continue;
                    if (!art.inked(nc, nr) or self.reveal(art, nc, nr) <= 0.0) continue;
                    const d = @max(@abs(dr), @abs(dc));
                    if (near == null or d < near.?) near = @intCast(d);
                }
            }
            const d = near orelse return null;
            // The halo is soft: the second ring is faint and short-lived.
            const g = bloom * (if (d <= 1) @as(f32, 1.0) else 0.35);
            if (g < 0.18) return null;
            const tone = Rgb.lerp(self.base(art, c, 2 * r), self.pal.ground, self.pal.glow_k);
            return .{ .glyph = "░", .st = rgbStyle(Rgb.lerp(Rgb.lerp(tone, self.pal.ground, 0.55), tone, g), false) };
        }

        /// The particles that converge on the letters: each starts outside
        /// the art, on the left or the right, and lands on a lit cell as that
        /// cell begins to crystallize.
        fn particles(self: *Self, art: Art, ax: isize, r: isize) void {
            const t = self.t;
            if (t >= 0.5) return;
            const count: usize = if (art.cols >= wide_cols) 22 else 12;
            const rows: isize = @intCast(art.rows());
            const box: isize = @intCast(art.box());
            const far: isize = @intCast(reach);
            for (0..count) |i| {
                const h = hash(i, art.cols, 0x7F4A7C15);
                // The target: a lit cell picked by the hash.
                var tc: isize = @intCast(h % art.cols);
                const tr: isize = @intCast((h >> 8) % art.rows());
                var tries: usize = 0;
                while (!art.inked(tc, tr) and tries < art.cols) : (tries += 1) tc = @mod(tc + 1, @as(isize, @intCast(art.cols)));
                if (!art.inked(tc, tr)) continue;
                const left = i % 2 == 0;
                const jitter: isize = @intCast((h >> 16) % 5);
                const sx: f32 = @floatFromInt(if (left) -far - jitter else box + far + jitter);
                const sr = std.math.clamp(tr + @as(isize, @intCast((h >> 20) % 3)) - 1, 0, rows - 1);
                const t0: f32 = @as(f32, @floatFromInt((h >> 24) % 10)) / 10.0 * 0.06;
                const arrive = @max(revealStart(art, tc, tr), t0 + 0.10);
                if (t >= arrive) continue;
                const q = easeInOut(span(t, t0, arrive));
                const x = sx + (@as(f32, @floatFromInt(tc)) - sx) * q;
                const y = @as(f32, @floatFromInt(sr)) + @as(f32, @floatFromInt(tr - sr)) * q;
                if (@as(isize, @intFromFloat(@round(y))) != r) continue;
                const glyph: []const u8 = if (q < 0.4) "·" else if (q < 0.8) "✧" else "✦";
                self.put(ax + @as(isize, @intFromFloat(@round(x))), glyph, rgbStyle(Rgb.lerp(self.pal.spark, self.pal.gleam, q * 0.8), q > 0.7));
            }
        }

        /// The row under the wide monogram: the wave runs across it once,
        /// with the sparkles of the margins; empty when the crest settles.
        fn waveRow(self: *Self, art: Art) Allocator.Error!void {
            self.clear();
            const ax: isize = @intCast(self.centre(art.box()));
            const box: isize = @intCast(art.box());
            const m: isize = @intCast(margin);
            const row: isize = @intCast(art.rows());
            var c: isize = -m;
            while (c < box + m) : (c += 1) {
                if (self.sparkle(@intCast(row + 1000), @intCast(c + 1000))) |lit| self.put(ax + c, lit.glyph, lit.st);
            }
            const t = self.t;
            if (t > 0.36 and t < 0.80) {
                const front = -6.0 + easeInOut(span(t, 0.36, 0.80)) * (@as(f32, @floatFromInt(box)) + 12.0);
                c = -2;
                while (c < box + 2) : (c += 1) {
                    const d = @as(f32, @floatFromInt(c)) - front;
                    const height = @exp(-(d * d) / 10.0);
                    if (height <= 0.10) continue;
                    const level: usize = @min(wave_glyphs.len - 1, @as(usize, @intFromFloat(height * @as(f32, @floatFromInt(wave_glyphs.len)))));
                    const u = @as(f32, @floatFromInt(c)) / @as(f32, @floatFromInt(box));
                    const rgb = Rgb.lerp(self.pal.aurora(u * 0.75), self.pal.gleam, height * 0.5);
                    self.put(ax + c, wave_glyphs[level], rgbStyle(rgb, false));
                }
            }
            try self.emitRow();
        }

        // ── The welcome panel ──────────────────────────────────────────────

        /// The style of the frame cell at perimeter index `i` of `total`,
        /// `u` across the panel: a ghost until the drawing head passes, then
        /// the gradient, brightest at the head.
        fn frameStyle(self: *const Self, i: usize, total: usize, u: f32) frame.Style {
            const drawn = ease(span(self.t, 0.40, 0.80)) * @as(f32, @floatFromInt(total));
            const at: f32 = @floatFromInt(i);
            if (at >= drawn) return rgbStyle(self.pal.ghost, false);
            const tone = Rgb.lerp(self.pal.aurora(u * 0.75), self.pal.border_to, self.pal.border_k);
            const behind = drawn - at;
            if (self.t < 0.80 and behind < 4.0) return rgbStyle(Rgb.lerp(tone, self.pal.gleam, 1.0 - behind / 4.0), true);
            return rgbStyle(tone, false);
        }

        /// The panel's frame: `pw` columns from `px`, `ph` rows, drawn on the
        /// canvas of row `row`. Perimeter indices run clockwise from the top
        /// left corner.
        fn frameRow(self: *Self, px: isize, pw: usize, ph: usize, row: usize) void {
            const total = 2 * pw + 2 * (ph - 2);
            const w: isize = @intCast(pw);
            const last = pw - 1;
            const u = struct {
                fn of(x: usize, n: usize) f32 {
                    return @as(f32, @floatFromInt(x)) / @as(f32, @floatFromInt(n));
                }
            }.of;
            if (row == 0) {
                for (0..pw) |x| {
                    const glyph: []const u8 = if (x == 0) "╭" else if (x == last) "╮" else "─";
                    self.put(px + @as(isize, @intCast(x)), glyph, self.frameStyle(x, total, u(x, pw)));
                }
            } else if (row == ph - 1) {
                for (0..pw) |x| {
                    const glyph: []const u8 = if (x == 0) "╰" else if (x == last) "╯" else "─";
                    // The bottom border runs right to left.
                    const i = pw + (ph - 2) + (last - x);
                    self.put(px + @as(isize, @intCast(x)), glyph, self.frameStyle(i, total, u(x, pw)));
                }
            } else {
                const right = pw + (row - 1);
                const left = 2 * pw + (ph - 2) + (ph - 2 - row);
                self.put(px + w - 1, "│", self.frameStyle(right, total, 1.0));
                self.put(px, "│", self.frameStyle(left, total, 0.0));
            }
        }

        /// Write `segs` from column `x`, at most `room` cells, the first
        /// `shown` cells of them (typing); a cut ends with `…`.
        fn typeSegs(self: *Self, x: isize, room: usize, segs: []const Seg, shown: usize) void {
            var col: usize = 0;
            var total: usize = 0;
            for (segs) |seg| total += wc.strwidth(seg.text);
            const cut = total > room;
            const budget = if (cut) room -| 1 else room;
            var last_st: frame.Style = .{};
            outer: for (segs) |seg| {
                last_st = seg.st;
                var i: usize = 0;
                while (i < seg.text.len) {
                    // A byte that starts no sequence is one cell of its own
                    // (a folder name need not be UTF-8).
                    const n = std.unicode.utf8ByteSequenceLength(seg.text[i]) catch 1;
                    const cp = seg.text[i..@min(i + n, seg.text.len)];
                    i += cp.len;
                    const cw = wc.strwidth(cp);
                    if (cw == 0) {
                        // A combining mark joins the cell before it; one with
                        // no cell before it is dropped. A cell of its own would
                        // draw nothing and pull the rest of the row left.
                        self.joinMark(x, col, cp);
                        continue;
                    }
                    if (col + cw > budget or col >= shown) break :outer;
                    self.put(x + @as(isize, @intCast(col)), cp, seg.st);
                    if (cw == 2) self.put(x + @as(isize, @intCast(col + 1)), "", seg.st);
                    col += cw;
                }
            }
            if (cut and col < shown) self.put(x + @as(isize, @intCast(col)), "…", last_st);
        }

        /// Extend the glyph of the last cell written before column `col`
        /// with the mark `cp`, when the mark follows it in the same text.
        fn joinMark(self: *Self, x: isize, col: usize, cp: []const u8) void {
            if (col == 0) return;
            var at = x + @as(isize, @intCast(col)) - 1;
            var prev = self.cell(at) orelse return;
            // The second half of a wide character holds no glyph.
            if (prev.glyph.len == 0 and col >= 2) {
                at -= 1;
                prev = self.cell(at) orelse return;
            }
            if (!prev.lit or prev.glyph.len == 0) return;
            if (prev.glyph.ptr + prev.glyph.len != cp.ptr) return;
            prev.glyph = prev.glyph.ptr[0 .. prev.glyph.len + cp.len];
        }

        fn segsWidth(segs: []const Seg) usize {
            var n: usize = 0;
            for (segs) |seg| n += wc.strwidth(seg.text);
            return n;
        }

        /// The thinking part of the model line: ` · thinking <level>`.
        fn thinkingText(self: *const Self) []const u8 {
            const level = self.opts.thinking;
            if (level.len == 0) return "";
            return level;
        }

        /// The wide panel: the frame, the version line (typed), the model
        /// line and the folder line (faded in).
        fn widePanel(self: *Self) Allocator.Error!void {
            const t = self.t;
            const ink = self.opts.ink;
            const star_k = span(t, 0.56, 0.86);
            const star_glyph: []const u8 = if (star_k >= 0.5) "✦" else twinkle(star_k);
            const star_st = rgbStyle(Rgb.lerp(self.pal.spark, self.pal.gleam, 0.35 + 0.65 * @sin(star_k * std.math.pi)), true);
            const title_st = fadeIn(self.pal, ink.title, span(t, 0.52, 0.80), true);
            const sub_st = fadeIn(self.pal, ink.sub, span(t, 0.58, 0.86), false);
            const label_st = fadeIn(self.pal, ink.run, span(t, 0.60, 0.88), false);
            const value_st = fadeIn(self.pal, ink.value, span(t, 0.60, 0.88), true);
            const folder_label_st = fadeIn(self.pal, ink.run, span(t, 0.66, 0.92), false);
            const folder_st = fadeIn(self.pal, ink.run, span(t, 0.66, 0.92), false);
            const model = if (self.opts.model.len == 0) "·" else self.opts.model;
            const level = self.thinkingText();
            const folder = if (self.opts.info.len == 0) "·" else self.opts.info;

            const with_tag = [_]Seg{
                .{ .text = self.opts.version, .st = title_st },
                .{ .text = "  ", .st = .{} },
                .{ .text = star_glyph, .st = star_st },
                .{ .text = "  ", .st = .{} },
                .{ .text = tagline, .st = sub_st },
            };
            const bare = [_]Seg{.{ .text = self.opts.version, .st = title_st }};
            const model_line = [_]Seg{
                .{ .text = "model   ", .st = label_st },
                .{ .text = model, .st = value_st },
                .{ .text = if (level.len == 0) "" else " · thinking ", .st = label_st },
                .{ .text = level, .st = value_st },
            };
            const folder_line = [_]Seg{
                .{ .text = "folder  ", .st = folder_label_st },
                .{ .text = folder, .st = folder_st },
            };
            // The panel is as wide as its widest line, one cell short of the
            // block at most; the tagline goes first when it does not fit.
            const max_inner = self.width -| 8;
            const title: []const Seg = if (segsWidth(&with_tag) <= max_inner) &with_tag else &bare;
            const inner = @min(max_inner, @max(segsWidth(title), @max(segsWidth(&model_line), segsWidth(&folder_line))));
            const pw = inner + 6;
            const px: isize = @intCast(self.centre(pw));
            const typed: usize = @intFromFloat(@floor(span(t, 0.52, 0.82) * @as(f32, @floatFromInt(segsWidth(title))) + 0.5));
            const model_shown: usize = if (span(t, 0.60, 0.88) > 0.0) inner else 0;
            const folder_shown: usize = if (span(t, 0.66, 0.92) > 0.0) inner else 0;
            for (0..wide_panel_rows) |row| {
                if (row > 0) try self.newline();
                self.clear();
                self.frameRow(px, pw, wide_panel_rows, row);
                switch (row) {
                    1 => self.typeSegs(px + 3, inner, title, typed),
                    2 => self.typeSegs(px + 3, inner, &model_line, model_shown),
                    3 => self.typeSegs(px + 3, inner, &folder_line, folder_shown),
                    else => {},
                }
                try self.emitRow();
            }
        }

        /// The medium panel: a frame of two rows whose top border carries the
        /// version, the model and its level, and whose bottom border carries
        /// the folder line.
        fn mediumPanel(self: *Self) Allocator.Error!void {
            const t = self.t;
            const ink = self.opts.ink;
            const star_k = span(t, 0.50, 0.80);
            const star_glyph: []const u8 = if (star_k >= 0.5) "✦" else twinkle(star_k);
            const star_st = rgbStyle(Rgb.lerp(self.pal.spark, self.pal.gleam, 0.35 + 0.65 * @sin(star_k * std.math.pi)), true);
            const title_st = fadeIn(self.pal, ink.title, span(t, 0.50, 0.80), true);
            const value_st = fadeIn(self.pal, ink.value, span(t, 0.56, 0.86), true);
            const label_st = fadeIn(self.pal, ink.run, span(t, 0.56, 0.86), false);
            const folder_st = fadeIn(self.pal, ink.run, span(t, 0.62, 0.90), false);
            const model = if (self.opts.model.len == 0) "·" else self.opts.model;
            const level = self.thinkingText();
            const folder = if (self.opts.info.len == 0) "·" else self.opts.info;
            const top = [_]Seg{
                .{ .text = star_glyph, .st = star_st },
                .{ .text = " ", .st = .{} },
                .{ .text = self.opts.version, .st = title_st },
                .{ .text = " · ", .st = label_st },
                .{ .text = model, .st = value_st },
                .{ .text = if (level.len == 0) "" else " · ", .st = label_st },
                .{ .text = level, .st = value_st },
            };
            const bottom = [_]Seg{.{ .text = folder, .st = folder_st }};
            // `╭─ ` + text + ` ─╮`: the panel is as wide as its longer text,
            // one cell short of the block at most.
            const max_inner = self.width -| 8;
            const inner = @min(max_inner, @max(segsWidth(&top), segsWidth(&bottom)));
            const pw = inner + 6;
            const px: isize = @intCast(self.centre(pw));
            const typed: usize = @intFromFloat(@floor(span(t, 0.50, 0.82) * @as(f32, @floatFromInt(segsWidth(&top))) + 0.5));
            const folder_shown: usize = if (span(t, 0.62, 0.90) > 0.0) inner else 0;
            // The top border's text starts after `╭─ `; the bottom's is
            // centred between its corners.
            self.clear();
            self.frameRow(px, pw, medium_panel_rows, 0);
            const top_w = @min(segsWidth(&top), inner);
            self.blank(px + 2, top_w + 2);
            self.typeSegs(px + 3, inner, &top, typed);
            try self.emitRow();
            try self.newline();
            self.clear();
            self.frameRow(px, pw, medium_panel_rows, 1);
            const bottom_w = @min(segsWidth(&bottom), inner);
            const bx = px + @as(isize, @intCast((pw - bottom_w) / 2));
            self.blank(bx - 1, bottom_w + 2);
            self.typeSegs(bx, inner, &bottom, folder_shown);
            try self.emitRow();
        }

        /// Clear `n` cells of the canvas from `x` back to lit spaces: the gap
        /// around a text set in a border.
        fn blank(self: *Self, x: isize, n: usize) void {
            for (0..n) |i| self.put(x + @as(isize, @intCast(i)), " ", .{});
        }

        // ── The one-line crest ─────────────────────────────────────────────

        /// The star of the one-line crest: it twinkles up to its brightest at
        /// the middle of its span `p`, then rests as `✦` at a soft glow.
        fn star(self: *Self, p: f32) Allocator.Error!void {
            const glyph: []const u8 = if (p >= 0.5) "✦" else twinkle(p);
            const glow_k = 0.35 + 0.65 * @sin(p * std.math.pi);
            try self.push(glyph, rgbStyle(Rgb.lerp(self.pal.spark, self.pal.gleam, glow_k), true));
        }

        /// The one-line crest of a narrow or short terminal:
        /// `✦ pz v… (hash) · model`, the model only when it fits.
        fn compactTitle(self: *Self) Allocator.Error!void {
            const version = self.opts.version;
            const room = (self.width -| 2) -| 2;
            const fit = fitCells(version, room);
            const model = self.opts.model;
            const with_model = !fit.cut and model.len > 0 and wc.strwidth(version) + 3 + wc.strwidth(model) <= room;
            const cells_total = 2 + wc.strwidth(fit.head) + @intFromBool(fit.cut) + if (with_model) 3 + wc.strwidth(model) else 0;
            try self.pad(self.centre(cells_total));
            const t = self.t;
            try self.star(span(t, 0.05, 0.70));
            try self.push(" ", .{});
            // An RGB title runs along the aurora while it fades in.
            const st: frame.Style = switch (self.opts.ink.title) {
                .rgb => |v| rgbStyle(Rgb.lerp(self.pal.aurora(0.25 + (1.0 - t) * 0.5), Rgb.of(v), span(t, 0.2, 1.0)), true),
                else => .{ .fg = self.opts.ink.title, .bold = true },
            };
            try self.push(fit.head, st);
            if (fit.cut) try self.push("…", st);
            if (with_model) {
                try self.push(" · ", fadeIn(self.pal, self.opts.ink.run, span(t, 0.4, 0.9), false));
                try self.push(model, fadeIn(self.pal, self.opts.ink.value, span(t, 0.4, 0.9), false));
            }
        }

        /// The run line under the one-line crest: the cwd and the session,
        /// centred, cut with `…` to the width, fading in from slate. It is
        /// the block's last row and is drawn in every frame (a `·` when there
        /// is no run text): the transcript does not count an empty last row,
        /// so leaving it out would move everything below the crest.
        fn runLine(self: *Self, info: []const u8) Allocator.Error!void {
            const text_in = if (info.len == 0) "·" else info;
            const fit = fitCells(text_in, self.width -| 2);
            const cells_total = wc.strwidth(fit.head) + @intFromBool(fit.cut);
            try self.pad(self.centre(cells_total));
            const st = fadeIn(self.pal, self.opts.ink.run, span(self.t, 0.55, 0.95), false);
            try self.push(fit.head, st);
            if (fit.cut) try self.push("…", st);
        }
    };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

fn testFrame(alloc: Allocator, opts: Opts) ![]u8 {
    var parts = try build(Part, alloc, opts);
    defer parts.deinit(alloc);
    return plainText(alloc, parts.items);
}

const test_version = "pz v0.1.8 (abc1234)";
const test_info = "~/proj · demo";
const test_model = "hub01/qwen4-35b-a3b";

test "crest: the tier follows the width and the height" {
    try std.testing.expectEqual(Tier.wide, tierFor(120, 40));
    try std.testing.expectEqual(Tier.wide, tierFor(72, 34));
    try std.testing.expectEqual(Tier.medium, tierFor(71, 40));
    try std.testing.expectEqual(Tier.medium, tierFor(120, 33));
    try std.testing.expectEqual(Tier.medium, tierFor(80, 24));
    try std.testing.expectEqual(Tier.medium, tierFor(44, 24));
    try std.testing.expectEqual(Tier.compact, tierFor(43, 40));
    // Under 24 rows a medium crest and an owner-sized start do not fit the
    // first screen together: the crest is one line.
    try std.testing.expectEqual(Tier.compact, tierFor(80, 23));
    try std.testing.expectEqual(Tier.compact, tierFor(200, 18));
}

test "crest: the text takes the ink, faded from slate while the intro runs" {
    const alloc = std.testing.allocator;
    // A light theme's colours: an RGB accent, an RGB muted and the
    // terminal's default colour for the labels and the folder line.
    const ink: Ink = .{ .title = .{ .rgb = 0x2aa198 }, .sub = .{ .rgb = 0x93a1a1 }, .run = .{ .default = {} }, .value = .{ .default = {} }, .light = true };
    var settled = try build(Part, alloc, .{ .width = 120, .height = 40, .version = test_version, .info = test_info, .model = test_model, .thinking = "high", .ink = ink });
    defer settled.deinit(alloc);
    var title: ?frame.Style = null;
    var sub: ?frame.Style = null;
    var folder: ?frame.Style = null;
    for (settled.items, 0..) |part, i| {
        if (std.mem.eql(u8, part.text, "p") and title == null) title = part.st;
        // The tagline's first cell follows the star and its two spaces, one
        // part each.
        if (std.mem.eql(u8, part.text, "✦") and sub == null and i + 3 < settled.items.len and std.mem.eql(u8, settled.items[i + 3].text, "n")) sub = settled.items[i + 3].st;
        if (std.mem.eql(u8, part.text, "~") and folder == null) folder = part.st;
    }
    if (title == null or sub == null or folder == null) return error.TestUnexpectedResult;
    try std.testing.expect(title.?.fg.eql(ink.title));
    try std.testing.expect(title.?.bold);
    try std.testing.expect(sub.?.fg.eql(ink.sub));
    try std.testing.expect(folder.?.fg.eql(ink.run));
    // Mid-intro an RGB colour is still on its way from slate; a colour that
    // cannot be mixed is drawn as it is.
    var mid = try build(Part, alloc, .{ .width = 120, .height = 40, .version = test_version, .info = test_info, .model = test_model, .ink = ink, .t = 0.7 });
    defer mid.deinit(alloc);
    var mid_title: ?frame.Style = null;
    var mid_folder: ?frame.Style = null;
    for (mid.items) |part| {
        if (std.mem.eql(u8, part.text, "p") and mid_title == null) mid_title = part.st;
        if (std.mem.eql(u8, part.text, "~") and mid_folder == null) mid_folder = part.st;
    }
    if (mid_title == null or mid_folder == null) return error.TestUnexpectedResult;
    try std.testing.expect(!mid_title.?.fg.eql(ink.title));
    try std.testing.expect(mid_folder.?.fg.eql(ink.run));
}

test "crest: every frame of a tier has the same rows" {
    const alloc = std.testing.allocator;
    const sizes = [_][2]usize{ .{ 120, 40 }, .{ 72, 34 }, .{ 80, 24 }, .{ 44, 24 }, .{ 80, 20 }, .{ 40, 20 } };
    for (sizes) |size| {
        const want = rowsFor(tierFor(size[0], size[1]));
        var step: usize = 0;
        while (step <= 54) : (step += 1) {
            const t = @as(f32, @floatFromInt(step)) / 54.0;
            const text = try testFrame(alloc, .{ .width = size[0], .height = size[1], .version = test_version, .info = test_info, .model = test_model, .thinking = "high", .t = t });
            defer alloc.free(text);
            const rows = std.mem.count(u8, text, "\n") + 1;
            // The transcript drops an empty last row, so the last row must
            // never be empty.
            if (rows != want or std.mem.endsWith(u8, text, "\n")) {
                std.debug.print("crest {d}x{d} t={d:.3}: {d} rows, want {d}\n{s}\n", .{ size[0], size[1], t, rows, want, text });
                return error.TestUnexpectedResult;
            }
        }
    }
}

test "crest: no row is as wide as the block, at any frame" {
    // A row as wide as the block would wrap the moment a scrollbar takes a
    // column, and every row below the crest would move.
    const alloc = std.testing.allocator;
    for ([_]usize{ 40, 44, 60, 72, 80, 120, 200 }) |w| {
        var step: usize = 0;
        while (step <= 54) : (step += 1) {
            const t = @as(f32, @floatFromInt(step)) / 54.0;
            const text = try testFrame(alloc, .{ .width = w, .height = 40, .version = test_version, .info = "~/a/deeply/nested/project/folder/that/goes/on/and/on · session", .model = "a-very-long-provider/a-very-long-model-name-for-the-panel", .thinking = "xhigh", .t = t });
            defer alloc.free(text);
            var rows = std.mem.splitScalar(u8, text, '\n');
            while (rows.next()) |row| {
                if (wc.strwidth(row) + 1 > w) {
                    std.debug.print("crest w={d} t={d:.3}: row of {d} cells: '{s}'\n", .{ w, t, wc.strwidth(row), row });
                    return error.TestUnexpectedResult;
                }
            }
        }
    }
}

test "crest: the settled frames, wide, medium and compact" {
    const alloc = std.testing.allocator;
    const oh = @import("ohsnap"){};
    const wide = try testFrame(alloc, .{ .width = 80, .height = 40, .version = test_version, .info = test_info, .model = test_model, .thinking = "high" });
    defer alloc.free(wide);
    try oh.snap(@src(),
        \\[]u8
        \\  "                     ▄████████████▄     █████████████████▄
        \\                     ████▀▀▀▀▀▀▀▀███▄    ▀▀▀▀▀▀▀▄▄▄██▀▀▀█▀
        \\                     ████        ████     ▄▄▄██▀▀▀█▀▀▀
        \\                     ███▄▄▄▄▄▄▄▄▄██▀█   █████▄▄▄▄▄▄▄▄▄▄▄▄
        \\                     ███▀▀▀▀▀▀▀▀▀▀█▀    ▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀█
        \\                     ████
        \\
        \\            ╭─────────────────────────────────────────────────────╮
        \\            │  pz v0.1.8 (abc1234)  ✦  native zig coding harness  │
        \\            │  model   hub01/qwen4-35b-a3b · thinking high        │
        \\            │  folder  ~/proj · demo                              │
        \\            ╰─────────────────────────────────────────────────────╯"
    ).expectEqual(wide);
    const medium = try testFrame(alloc, .{ .width = 80, .height = 24, .version = test_version, .info = test_info, .model = test_model, .thinking = "high" });
    defer alloc.free(medium);
    try oh.snap(@src(),
        \\[]u8
        \\  "                           ▄████████▄   ███████████▄
        \\                           ███▀▀▀▀▀██▄   ▄▄▄▄▀▀▀▀█▀▀
        \\                           ████████▀█▀  ███████████▄
        \\                           ███▀▀▀▀▀▀     ▀▀▀▀▀▀▀▀▀▀▀
        \\            ╭─ ✦ pz v0.1.8 (abc1234) · hub01/qwen4-35b-a3b · high ─╮
        \\            ╰─────────────────── ~/proj · demo ────────────────────╯"
    ).expectEqual(medium);
    const compact = try testFrame(alloc, .{ .width = 40, .height = 24, .version = test_version, .info = test_info, .model = "hub01/q4" });
    defer alloc.free(compact);
    try oh.snap(@src(),
        \\[]u8
        \\  "    ✦ pz v0.1.8 (abc1234) · hub01/q4
        \\             ~/proj · demo"
    ).expectEqual(compact);
}

test "crest: a narrow width cuts the version and the run line with an ellipsis" {
    const alloc = std.testing.allocator;
    const text = try testFrame(alloc, .{ .width = 16, .height = 24, .version = test_version, .info = "stub-1 · ~/proj · demo", .model = test_model });
    defer alloc.free(text);
    var rows = std.mem.splitScalar(u8, text, '\n');
    while (rows.next()) |row| {
        // One cell short of the width (a scrollbar may take the last).
        try std.testing.expect(wc.strwidth(row) <= 15);
        try std.testing.expect(std.mem.endsWith(u8, row, "…"));
    }
}

test "crest: the panel names the model and the thinking level, and a long model is cut" {
    const alloc = std.testing.allocator;
    const off = try testFrame(alloc, .{ .width = 120, .height = 40, .version = test_version, .info = test_info, .model = test_model, .thinking = "off" });
    defer alloc.free(off);
    try std.testing.expect(std.mem.indexOf(u8, off, "model   hub01/qwen4-35b-a3b · thinking off") != null);
    // A model without a level shows no level.
    const none = try testFrame(alloc, .{ .width = 120, .height = 40, .version = test_version, .info = test_info, .model = test_model });
    defer alloc.free(none);
    try std.testing.expect(std.mem.indexOf(u8, none, "hub01/qwen4-35b-a3b │") != null or std.mem.indexOf(u8, none, "hub01/qwen4-35b-a3b  ") != null);
    try std.testing.expect(std.mem.indexOf(u8, none, "thinking") == null);
    const long = try testFrame(alloc, .{ .width = 72, .height = 40, .version = test_version, .info = test_info, .model = "provider/mmmmmmmmmmmmmmmmmmmmmmmmmmmmmmmmmmmmmmmmmmmmmmmmmmmmmmmmmmmmmmmmmmmmmmmmmmmm", .thinking = "high" });
    defer alloc.free(long);
    try std.testing.expect(std.mem.indexOf(u8, long, "…") != null);
}

test "crest: a wide character at the edge still ends in an ellipsis, and a combining mark keeps the frame's column" {
    const alloc = std.testing.allocator;
    // `e` + U+0301 (a decomposed path, as macOS writes it) at the end of the
    // folder line: the mark joins its letter, so the right border stays put.
    const nfd = "~/caf" ++ "e\u{0301}";
    const plain = try testFrame(alloc, .{ .width = 120, .height = 40, .version = test_version, .info = "~/cafe", .model = test_model });
    defer alloc.free(plain);
    const marked = try testFrame(alloc, .{ .width = 120, .height = 40, .version = test_version, .info = nfd, .model = test_model });
    defer alloc.free(marked);
    var plain_rows = std.mem.splitScalar(u8, plain, '\n');
    var marked_rows = std.mem.splitScalar(u8, marked, '\n');
    while (plain_rows.next()) |row| {
        const other = marked_rows.next() orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(wc.strwidth(row), wc.strwidth(other));
    }
    try std.testing.expect(std.mem.indexOf(u8, marked, "e\u{0301}") != null);
    // A model of wide characters cut at the panel's edge ends in `…`.
    var long_cjk: [3 * 60]u8 = undefined;
    for (0..60) |k| @memcpy(long_cjk[k * 3 .. k * 3 + 3], "\u{6f22}");
    const cjk = try testFrame(alloc, .{ .width = 72, .height = 40, .version = test_version, .info = test_info, .model = &long_cjk });
    defer alloc.free(cjk);
    var rows = std.mem.splitScalar(u8, cjk, '\n');
    var cut_row = false;
    while (rows.next()) |row| {
        if (std.mem.indexOf(u8, row, "model") != null and std.mem.indexOf(u8, row, "…") != null) cut_row = true;
    }
    try std.testing.expect(cut_row);
}

test "crest: on a light terminal the sweep, the flash, the glow and the sparkles are deep tones, not near-white" {
    // The dark palette brightens toward #F0FDFF; on a light background that
    // is invisible, so the light palette's highlights are darker than the
    // letters they cross.
    const alloc = std.testing.allocator;
    for ([_]f32{ 0.20, 0.30, 0.40, 0.55, 0.70, 0.80 }) |t| {
        var parts = try build(Part, alloc, .{ .width = 120, .height = 40, .version = test_version, .info = test_info, .model = test_model, .t = t, .ink = .{ .light = true } });
        defer parts.deinit(alloc);
        for (parts.items) |part| {
            const rgb = switch (part.st.fg) {
                .rgb => |v| Rgb.of(v),
                else => continue,
            };
            // Nothing the crest draws on a light terminal is near-white.
            if (rgb.luma() > 0.93 and !std.mem.eql(u8, part.text, " ")) {
                std.debug.print("light crest t={d:.2}: '{s}' is #{x:0>6}\n", .{ t, part.text, rgb.toU24() });
                return error.TestUnexpectedResult;
            }
        }
    }
}

test "crest: the intro has a glow, particles, a flash and a wave, and the settled frame has none of them" {
    const alloc = std.testing.allocator;
    const has = struct {
        fn glyph(a: Allocator, t: f32, needle: []const u8) !bool {
            const text = try testFrame(a, .{ .width = 120, .height = 40, .version = test_version, .info = test_info, .model = test_model, .t = t });
            defer a.free(text);
            return std.mem.indexOf(u8, text, needle) != null;
        }
    };
    // Particles in flight early on.
    try std.testing.expect(try has.glyph(alloc, 0.10, "✧") or try has.glyph(alloc, 0.10, "·"));
    // The glow blooms mid-reveal.
    try std.testing.expect(try has.glyph(alloc, 0.40, "░"));
    // The wave runs under the letters.
    try std.testing.expect(try has.glyph(alloc, 0.58, "▇") or try has.glyph(alloc, 0.58, "▆"));
    const settled = try testFrame(alloc, .{ .width = 120, .height = 40, .version = test_version, .info = test_info, .model = test_model });
    defer alloc.free(settled);
    for ([_][]const u8{ "░", "▒", "▓", "✧", "✹", "▇", "▆", "▁" }) |needle| {
        try std.testing.expect(std.mem.indexOf(u8, settled, needle) == null);
    }
    // The flash: the monogram's first cell is brighter at the lock-in than
    // after it.
    const first = struct {
        fn luma(a: Allocator, t: f32) !f32 {
            var parts = try build(Part, a, .{ .width = 120, .height = 40, .version = test_version, .t = t });
            defer parts.deinit(a);
            for (parts.items) |part| {
                if (std.mem.eql(u8, part.text, "█")) return switch (part.st.fg) {
                    .rgb => |v| Rgb.of(v).luma(),
                    else => error.TestUnexpectedResult,
                };
            }
            return error.TestUnexpectedResult;
        }
    };
    try std.testing.expect(try first.luma(alloc, 0.55) > try first.luma(alloc, 1.0) + 0.05);
}
