//! The rounded frame of the owner's `pi-blackhole` 0.5.3 overlays (row P17,
//! part D): `src/pi-base/settings/frame.ts`.
//!
//! The package's changelog viewer, its scope selector and its settings modal
//! all draw through one `frame()`:
//!
//!     ╭── Title ──────────────────────╮
//!     │                                │
//!     │ body rows, padded to the width │
//!     │                                │
//!     ╰────────────────────────────────╯
//!
//! This module builds those lines as spans of styled text (`Row`), the way the
//! package builds them as ANSI strings, and paints them into a `Frame`. The
//! geometry (the title pill, `paddingX` 1, `paddingY` 1, the optional subtitle
//! lines, the `fixedInnerRows` cut that swaps the tail for `↓ N more line(s)`)
//! is the package's, replayed against its own `frame()` in the tests.
const std = @import("std");
const frame_mod = @import("frame.zig");
const theme_mod = @import("theme.zig");
const wc = @import("wcwidth.zig");

const Allocator = std.mem.Allocator;
const Frame = frame_mod.Frame;
const Style = frame_mod.Style;

/// The package's theme colour a span is drawn in: `theme.fg(<name>, text)`.
pub const Tone = enum { text, muted, dim, accent, accent_bold, border, success, warning, err, inverse, inverse_accent };

pub const Span = struct {
    text: []const u8,
    tone: Tone = .text,
};

pub const Row = struct {
    spans: []const Span,
    /// The row carries the selection background (`theme.bg("selectedBg")`).
    selected: bool = false,
};

/// `DEFAULT_PADDING_X` / `DEFAULT_PADDING_Y` (`frame.ts:34-36`).
pub const padding_x: usize = 1;
pub const padding_y: usize = 1;
/// `FRAME_VERTICAL_CHROME` (`frame.ts:38`).
pub const vertical_chrome: usize = 2 + padding_y * 2;

/// `frameContentWidth` (`frame.ts:63-65`).
pub fn frameContentWidth(width: usize) usize {
    return @max(1, width -| 2 -| padding_x * 2);
}

/// `responsiveInnerRows` (`frame.ts:189-200`), with the package's ratio of 0.85.
pub fn responsiveInnerRows(terminal_rows: usize, preferred: usize, minimum: usize) usize {
    const ratio: f64 = 0.85;
    const scaled: usize = @intFromFloat(@floor(@as(f64, @floatFromInt(@max(1, terminal_rows))) * ratio));
    const available = @max(minimum + vertical_chrome, scaled);
    return @max(minimum, @min(preferred, available - vertical_chrome));
}

pub fn single(arena: Allocator, text: []const u8, tone: Tone) Allocator.Error!Row {
    const one = try arena.alloc(Span, 1);
    one[0] = .{ .text = text, .tone = tone };
    return .{ .spans = one };
}

pub fn spans(arena: Allocator, parts: []const Span) Allocator.Error!Row {
    return .{ .spans = try arena.dupe(Span, parts) };
}

/// The visible width of a row.
pub fn rowWidth(row: Row) usize {
    var n: usize = 0;
    for (row.spans) |s| n += wc.strwidth(s.text);
    return n;
}

/// The text of a row without its styling.
pub fn rowText(arena: Allocator, row: Row) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (row.spans) |s| try out.appendSlice(arena, s.text);
    return out.items;
}

/// `truncateToWidth(text, width, ellipsis)` (pi-tui): the text when it fits,
/// else its first columns and the ellipsis.
pub fn truncateText(arena: Allocator, text: []const u8, width: usize, ellipsis: []const u8) Allocator.Error![]const u8 {
    if (wc.strwidth(text) <= width) return text;
    const keep = width -| wc.strwidth(ellipsis);
    const cut = clipColumns(text, keep);
    return std.mem.concat(arena, u8, &.{ text[0..cut], ellipsis });
}

/// The byte length of the longest prefix of `text` that fits `cols` columns.
fn clipColumns(text: []const u8, cols: usize) usize {
    var used: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        if (i + len > text.len) break;
        const cp = std.unicode.utf8Decode(text[i .. i + len]) catch 0xFFFD;
        const w: usize = wc.wcwidth(cp);
        if (used + w > cols) break;
        used += w;
        i += len;
    }
    return i;
}

/// A row cut to `width` columns (no ellipsis).
fn clipRow(arena: Allocator, row: Row, width: usize) Allocator.Error!Row {
    var out: std.ArrayList(Span) = .empty;
    var used: usize = 0;
    for (row.spans) |s| {
        if (used >= width) break;
        const w = wc.strwidth(s.text);
        if (used + w <= width) {
            try out.append(arena, s);
            used += w;
            continue;
        }
        const cut = clipColumns(s.text, width - used);
        if (cut > 0) try out.append(arena, .{ .text = s.text[0..cut], .tone = s.tone });
        used += wc.strwidth(s.text[0..cut]);
        break;
    }
    return .{ .spans = out.items, .selected = row.selected };
}

/// `pad(text, width)` (`frame.ts:68-71`): cut to `width`, right-padded with spaces.
pub fn padRow(arena: Allocator, row: Row, width: usize) Allocator.Error!Row {
    const clipped = try clipRow(arena, row, width);
    const used = rowWidth(clipped);
    if (used >= width) return clipped;
    var out: std.ArrayList(Span) = .empty;
    try out.appendSlice(arena, clipped.spans);
    try out.append(arena, .{ .text = try spaces(arena, width - used) });
    return .{ .spans = out.items, .selected = row.selected };
}

fn spaces(arena: Allocator, n: usize) Allocator.Error![]const u8 {
    const buf = try arena.alloc(u8, n);
    @memset(buf, ' ');
    return buf;
}

fn repeat(arena: Allocator, piece: []const u8, n: usize) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (0..n) |_| try out.appendSlice(arena, piece);
    return out.items;
}

pub const FrameOptions = struct {
    title: ?[]const u8 = null,
    /// Dim lines under the top border; `\n` separates them.
    subtitle: ?[]const u8 = null,
    fixed_inner_rows: ?usize = null,
};

/// `frame(lines, width, theme, options)` (`frame.ts:128-181`).
pub fn frame(arena: Allocator, lines: []const Row, width: usize, opts: FrameOptions) Allocator.Error![]Row {
    const inner = @max(1, width -| 2);
    const content_width = frameContentWidth(width);

    var body = lines;
    if (opts.fixed_inner_rows) |fixed| {
        if (lines.len > fixed) {
            const hidden = lines.len - fixed + 1;
            var cut: std.ArrayList(Row) = .empty;
            try cut.appendSlice(arena, lines[0..@min(lines.len, fixed -| 1)]);
            try cut.append(arena, try single(arena, try std.fmt.allocPrint(arena, "↓ {d} more line(s)", .{hidden}), .dim));
            body = cut.items[0..@min(cut.items.len, fixed)];
        }
    }

    var out: std.ArrayList(Row) = .empty;
    // The top border, with the title pill.
    if (opts.title) |title| {
        const shown = try truncateText(arena, title, @max(1, inner -| 4), "…");
        const pill = try std.fmt.allocPrint(arena, " {s} ", .{shown});
        const right = @max(1, inner -| 2 -| wc.strwidth(pill));
        try out.append(arena, try spans(arena, &.{
            .{ .text = "╭", .tone = .border },
            .{ .text = "──", .tone = .border },
            .{ .text = pill, .tone = .accent_bold },
            .{ .text = try repeat(arena, "─", right), .tone = .border },
            .{ .text = "╮", .tone = .border },
        }));
    } else {
        try out.append(arena, try spans(arena, &.{
            .{ .text = "╭", .tone = .border },
            .{ .text = try repeat(arena, "─", inner), .tone = .border },
            .{ .text = "╮", .tone = .border },
        }));
    }
    const side = Span{ .text = "│", .tone = .border };
    const gutter = Span{ .text = try spaces(arena, padding_x) };
    if (opts.subtitle) |subtitle| {
        var it = std.mem.splitScalar(u8, subtitle, '\n');
        while (it.next()) |raw| {
            const line = std.mem.trimEnd(u8, raw, "\r");
            const cut = try truncateText(arena, line, content_width, "…");
            const padded = try padRow(arena, try single(arena, cut, .dim), content_width);
            try out.append(arena, try joinSpans(arena, &.{ &.{side}, &.{gutter}, padded.spans, &.{gutter}, &.{side} }));
        }
    }
    const blank = try spans(arena, &.{ side, .{ .text = try spaces(arena, inner) }, side });
    for (0..padding_y) |_| try out.append(arena, blank);
    for (body) |line| {
        const padded = try padRow(arena, line, content_width);
        var row = try joinSpans(arena, &.{ &.{side}, &.{gutter}, padded.spans, &.{gutter}, &.{side} });
        row.selected = false;
        try out.append(arena, row);
    }
    for (0..padding_y) |_| try out.append(arena, blank);
    try out.append(arena, try spans(arena, &.{
        .{ .text = "╰", .tone = .border },
        .{ .text = try repeat(arena, "─", inner), .tone = .border },
        .{ .text = "╯", .tone = .border },
    }));
    // Every output line is cut to the frame's width.
    for (out.items) |*row| row.* = try clipRow(arena, row.*, width);
    return out.items;
}

fn joinSpans(arena: Allocator, parts: []const []const Span) Allocator.Error!Row {
    var out: std.ArrayList(Span) = .empty;
    for (parts) |p| try out.appendSlice(arena, p);
    return .{ .spans = out.items };
}

fn styleOf(tone: Tone) Style {
    const t = theme_mod.get();
    return switch (tone) {
        .text => .{ .fg = t.text },
        .muted => .{ .fg = t.muted },
        .dim => .{ .fg = t.dim },
        .accent => .{ .fg = t.accent },
        .accent_bold => .{ .fg = t.accent, .bold = true },
        .border => .{ .fg = t.border_accent },
        .success => .{ .fg = t.success },
        .warning => .{ .fg = t.warn },
        .err => .{ .fg = t.err },
        .inverse => .{ .inverse = true },
        .inverse_accent => .{ .fg = t.accent, .bold = true, .inverse = true },
    };
}

/// Paint the rows at `(x0, y0)`, one per frame row. A selected row carries the
/// selection background across the content cells.
pub fn paint(frm: *Frame, x0: usize, y0: usize, rows: []const Row) !void {
    const t = theme_mod.get();
    for (rows, 0..) |row, i| {
        const y = y0 + i;
        if (y >= frm.h) break;
        var x = x0;
        for (row.spans) |s| {
            if (x >= frm.w) break;
            var style = styleOf(s.tone);
            if (row.selected) style.bg = t.sel_bg;
            x += frm.write(x, y, s.text, style) catch |err| switch (err) {
                error.OutOfBounds => 0,
                error.InvalidUtf8 => 0,
            };
        }
    }
}

/// The overlay box of `ctx.ui.custom(..., { overlay: true, overlayOptions:
/// { anchor: "center", width: "92%", maxHeight: "95%" } })`
/// (`changelog.ts:496-501`, `config-flow.ts:614-616`): its width in columns.
pub fn overlayWidth(frame_width: usize) usize {
    return @max(1, frame_width * 92 / 100);
}

/// The most rows that box may take.
pub fn overlayMaxHeight(frame_height: usize) usize {
    return @max(1, frame_height * 95 / 100);
}
