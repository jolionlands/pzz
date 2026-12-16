//! Row P20, part A (`P20-A`): the small drawing kit the `pi-subagents` panels
//! share: styled lines, word wrap, rules and the key hints Pi prints.
//!
//! The package builds its panels out of `pi-tui` components: a `Text` wraps
//! its string to the width minus its padding, a `Spacer` is a blank line, a
//! `DynamicBorder` is a rule of `─` the width of the panel. Every panel here
//! is the list of lines those components render, so a test reads the lines
//! and the terminal paints them.
const std = @import("std");
const frame_mod = @import("frame.zig");
const theme_mod = @import("theme.zig");
const wc = @import("wcwidth.zig");

pub const Frame = frame_mod.Frame;
pub const Style = frame_mod.Style;
const Allocator = std.mem.Allocator;

/// A run of text in one style.
pub const Span = struct {
    text: []const u8,
    style: Style = .{},
};

/// One line of a panel.
pub const Line = []const Span;

/// The styles of Pi's theme the panels use (`theme.fg("accent", …)` and so on).
pub const Tone = enum { plain, text, accent, accent_bold, bold, border, muted, dim, success, warning, err, inverse };

pub fn style(tone: Tone) Style {
    const t = theme_mod.get();
    return switch (tone) {
        .plain => .{},
        .text => .{ .fg = t.text },
        .accent => .{ .fg = t.accent },
        .accent_bold => .{ .fg = t.accent, .bold = true },
        .bold => .{ .bold = true },
        .border => .{ .fg = t.border_c },
        .muted => .{ .fg = t.muted },
        .dim => .{ .fg = t.dim },
        .success => .{ .fg = t.success },
        .warning => .{ .fg = t.warn },
        .err => .{ .fg = t.err },
        .inverse => .{ .inverse = true },
    };
}

/// Builds the lines of a panel in an arena.
pub const Lines = struct {
    a: Allocator,
    list: std.ArrayListUnmanaged(Line) = .empty,

    pub fn init(a: Allocator) Lines {
        return .{ .a = a };
    }

    /// `Spacer(1)`.
    pub fn blank(self: *Lines) Allocator.Error!void {
        try self.list.append(self.a, &.{});
    }

    /// One line out of spans.
    pub fn add(self: *Lines, spans: []const Span) Allocator.Error!void {
        try self.list.append(self.a, try self.a.dupe(Span, spans));
    }

    /// One line of one style.
    pub fn text(self: *Lines, tone: Tone, value: []const u8) Allocator.Error!void {
        const spans = try self.a.alloc(Span, 1);
        spans[0] = .{ .text = value, .style = style(tone) };
        try self.list.append(self.a, spans);
    }

    /// `DynamicBorder`: a rule of `─` as wide as the panel.
    pub fn rule(self: *Lines, width: usize) Allocator.Error!void {
        try self.text(.border, try repeat(self.a, "\u{2500}", @max(1, width)));
    }

    /// A `Text` with the padding Pi gives it: every wrapped line of `value`
    /// starts with `pad` spaces, and the text wraps to `width - 2 * pad`.
    pub fn wrapped(self: *Lines, tone: Tone, value: []const u8, width: usize, pad: usize) Allocator.Error!void {
        const inner = if (width > pad * 2) width - pad * 2 else 1;
        const pieces = try wrap(self.a, value, inner);
        const margin = try repeat(self.a, " ", pad);
        for (pieces) |piece| {
            if (pad == 0) {
                try self.text(tone, piece);
            } else {
                try self.add(&.{ .{ .text = margin }, .{ .text = piece, .style = style(tone) } });
            }
        }
    }

    pub fn done(self: *Lines) Allocator.Error![]const Line {
        return try self.list.toOwnedSlice(self.a);
    }
};

/// `text` repeated `count` times.
pub fn repeat(a: Allocator, text: []const u8, count: usize) Allocator.Error![]u8 {
    const out = try a.alloc(u8, text.len * count);
    for (0..count) |i| @memcpy(out[i * text.len ..][0..text.len], text);
    return out;
}

/// Compact duration shared by the activity strip and fleet inspector.
pub const Duration = struct {
    seconds: u64,

    pub fn format(self: Duration, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const s = self.seconds;
        if (s >= 3600) return w.print("{d}h{d:0>2}m", .{ s / 3600, s / 60 % 60 });
        if (s >= 60) return w.print("{d}m{d:0>2}s", .{ s / 60, s % 60 });
        return w.print("{d}s", .{s});
    }
};

pub fn lineWidth(line: Line) usize {
    var n: usize = 0;
    for (line) |span| n += wc.strwidth(span.text);
    return n;
}

/// The bytes of the longest prefix of `text` that fits in `cols` columns.
pub fn prefixFitting(text: []const u8, cols: usize) usize {
    var width: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const n = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        if (i + n > text.len) break;
        const cp = std.unicode.utf8Decode(text[i .. i + n]) catch 0xFFFD;
        const cw: usize = wc.wcwidth(cp);
        if (width + cw > cols) break;
        width += cw;
        i += n;
    }
    return i;
}

/// Paints `text` at `(x, y)`, stopping at column `limit`; returns the columns
/// it took.
pub fn put(frm: *Frame, x: usize, y: usize, limit: usize, text: []const u8, st: Style) !usize {
    var col = x;
    var base: ?usize = null;
    var i: usize = 0;
    while (i < text.len) {
        const n = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        if (i + n > text.len) break;
        const cp: u21 = std.unicode.utf8Decode(text[i .. i + n]) catch 0xFFFD;
        const cw: usize = wc.wcwidth(cp);
        if (cw == 0) {
            if (cp >= 0x300) if (base) |b| frm.addMark(b, y, cp);
            i += n;
            continue;
        }
        if (col + cw > limit or col >= frm.w) break;
        base = col;
        try frm.set(col, y, cp, st);
        col += cw;
        i += n;
    }
    return col - x;
}

/// Paints the spans of a line from `x`, stopping at column `limit`; returns
/// the columns taken.
pub fn paint(frm: *Frame, x: usize, y: usize, limit: usize, line: Line) !usize {
    var col = x;
    for (line) |span| col += try put(frm, col, y, limit, span.text, span.style);
    return col - x;
}

/// Blanks `[x, x + width)` of row `y`.
pub fn clearRow(frm: *Frame, x: usize, y: usize, width: usize) !void {
    var i: usize = 0;
    while (i < width and x + i < frm.w) : (i += 1) try frm.set(x + i, y, ' ', .{});
}

/// Word wrap, the way a `Text` wraps: a paragraph per `\n`, lines break at a
/// space when one fits, a word longer than the width is cut at the width.
pub fn wrap(a: Allocator, text: []const u8, width: usize) Allocator.Error![]const []const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    const limit = @max(1, width);
    var paragraphs = std.mem.splitScalar(u8, text, '\n');
    while (paragraphs.next()) |paragraph| {
        if (paragraph.len == 0) {
            try out.append(a, "");
            continue;
        }
        var start: usize = 0;
        while (start < paragraph.len) {
            const rest = paragraph[start..];
            if (wc.strwidth(rest) <= limit) {
                try out.append(a, rest);
                break;
            }
            const fit = prefixFitting(rest, limit);
            var cut = fit;
            // Break at the last space inside the fitting prefix, unless the
            // prefix already ends on a word.
            if (fit < rest.len and rest[fit] == ' ') {
                cut = fit;
            } else if (std.mem.lastIndexOfScalar(u8, rest[0..fit], ' ')) |space| {
                if (space > 0) cut = space;
            }
            if (cut == 0) cut = @max(1, fit);
            try out.append(a, std.mem.trimEnd(u8, rest[0..cut], " "));
            start += cut;
            while (start < paragraph.len and paragraph[start] == ' ') start += 1;
        }
    }
    return try out.toOwnedSlice(a);
}

/// `rawKeyHint` / `keyHint` (`keybinding-hints.js:34-40`): the key in dim,
/// the description in muted.
pub fn hint(lines: *Lines, parts: []const [2][]const u8, pad: usize) Allocator.Error!void {
    var spans: std.ArrayListUnmanaged(Span) = .empty;
    if (pad > 0) try spans.append(lines.a, .{ .text = try repeat(lines.a, " ", pad) });
    for (parts, 0..) |part, index| {
        if (index != 0) try spans.append(lines.a, .{ .text = "  " });
        try spans.append(lines.a, .{ .text = part[0], .style = style(.dim) });
        try spans.append(lines.a, .{ .text = try std.fmt.allocPrint(lines.a, " {s}", .{part[1]}), .style = style(.muted) });
    }
    try lines.list.append(lines.a, try spans.toOwnedSlice(lines.a));
}

/// `tui.select.up/down`, `tui.select.confirm` and `tui.select.cancel` in Pi's
/// default keybindings (`pi-tui/dist/keybindings.js`).
pub const key_navigate = "\u{2191}\u{2193}";
pub const key_confirm = "enter";
pub const key_cancel = "escape/ctrl+c";

/// The text of a line, for a test.
pub fn lineText(a: Allocator, line: Line) Allocator.Error![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    for (line) |span| try out.appendSlice(a, span.text);
    return try out.toOwnedSlice(a);
}
