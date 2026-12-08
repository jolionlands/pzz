//! Terminal frame buffer: styled cell grid with cursor tracking.
const std = @import("std");
const wcwidth = @import("wcwidth.zig").wcwidth;
const textCellWidth = @import("wcwidth.zig").textCellWidth;

pub const Color = union(enum) {
    default: void,
    idx: u8,
    rgb: u24,

    pub fn eql(a: Color, b: Color) bool {
        const ta = std.meta.activeTag(a);
        const tb = std.meta.activeTag(b);
        if (ta != tb) return false;
        return switch (a) {
            .default => true,
            .idx => |v| v == b.idx,
            .rgb => |v| v == b.rgb,
        };
    }

    pub fn isDefault(c: Color) bool {
        return c == .default;
    }
};

pub const Style = struct {
    fg: Color = .{ .default = {} },
    bg: Color = .{ .default = {} },
    bold: bool = false,
    dim: bool = false,
    italic: bool = false,
    underline: bool = false,
    inverse: bool = false,

    pub fn eql(a: Style, b: Style) bool {
        return Color.eql(a.fg, b.fg) and
            Color.eql(a.bg, b.bg) and
            a.bold == b.bold and
            a.dim == b.dim and
            a.italic == b.italic and
            a.underline == b.underline and
            a.inverse == b.inverse;
    }

    pub fn isDefault(self: Style) bool {
        return eql(self, .{});
    }
};

pub const Rect = struct {
    x: usize,
    y: usize,
    w: usize,
    h: usize,

    pub fn endX(self: Rect, frm: *const Frame) Frame.PosError!usize {
        const x_end = std.math.add(usize, self.x, self.w) catch return error.OutOfBounds;
        if (x_end > frm.w) return error.OutOfBounds;
        return x_end;
    }

    pub fn endY(self: Rect, frm: *const Frame) Frame.PosError!usize {
        const y_end = std.math.add(usize, self.y, self.h) catch return error.OutOfBounds;
        if (y_end > frm.h) return error.OutOfBounds;
        return y_end;
    }

    pub fn clear(self: Rect, frm: *Frame) Frame.PosError!void {
        var y: usize = 0;
        while (y < self.h) : (y += 1) {
            var x: usize = 0;
            while (x < self.w) : (x += 1) {
                try frm.set(self.x + x, self.y + y, ' ', .{});
            }
        }
    }
};

pub const Cell = struct {
    cp: u21 = ' ',
    style: Style = .{},
    /// The zero-width code points that compose with `cp` — combining marks, a
    /// variation selector, a ZWJ of an emoji sequence — in the order they were
    /// written. They belong to the cell that holds their base: the terminal
    /// draws them over it, and the cell keeps the single column `cp` takes.
    marks: [max_marks]u21 = @splat(0),
    n_marks: u8 = 0,

    /// The marks one cell can carry. A grapheme cluster rarely holds more than
    /// two, and a longer run keeps its first marks rather than losing the base.
    pub const max_marks = 4;

    pub fn eql(a: Cell, b: Cell) bool {
        if (a.cp != b.cp or a.n_marks != b.n_marks) return false;
        for (a.marks[0..a.n_marks], b.marks[0..b.n_marks]) |x, y| {
            if (x != y) return false;
        }
        return Style.eql(a.style, b.style);
    }

    /// The marks of this cell, in writing order.
    pub fn markSlice(self: *const Cell) []const u21 {
        return self.marks[0..self.n_marks];
    }
};

pub const Frame = struct {
    w: usize,
    h: usize,
    cells: []Cell,

    pub const InitError = std.mem.Allocator.Error || error{InvalidSize};
    pub const PosError = error{OutOfBounds};
    pub const WriteError = PosError || error{InvalidUtf8};
    pub const CopyError = error{SizeMismatch};

    pub fn init(alloc: std.mem.Allocator, w: usize, h: usize) InitError!Frame {
        if (w == 0 or h == 0) return error.InvalidSize;
        const ct = std.math.mul(usize, w, h) catch return error.InvalidSize;

        const cells = try alloc.alloc(Cell, ct);
        @memset(cells, .{});

        return .{
            .w = w,
            .h = h,
            .cells = cells,
        };
    }

    pub fn deinit(self: *Frame, alloc: std.mem.Allocator) void {
        alloc.free(self.cells);
        self.* = undefined;
    }

    pub fn clear(self: *Frame) void {
        @memset(self.cells, .{});
    }

    pub fn idx(self: *const Frame, x: usize, y: usize) PosError!usize {
        if (x >= self.w or y >= self.h) return error.OutOfBounds;
        return y * self.w + x;
    }

    pub fn cell(self: *const Frame, x: usize, y: usize) PosError!Cell {
        return self.cells[try self.idx(x, y)];
    }

    pub fn setCell(self: *Frame, x: usize, y: usize, c: Cell) PosError!void {
        self.cells[try self.idx(x, y)] = c;
    }

    pub fn set(self: *Frame, x: usize, y: usize, cp: u21, style: Style) PosError!void {
        // A raw control char (e.g. the CR of CRLF text) in a cell would be
        // emitted verbatim and move the terminal cursor; never store one.
        const safe: u21 = if ((cp != wide_pad and cp < 0x20) or cp == 0x7f) ' ' else cp;
        // A combining mark, a variation selector or a ZWJ has no cell of its
        // own: `addMark` hangs it on the cell of its base (UX-52).
        if (safe != wide_pad and wcwidth(safe) == 0) return;
        // No room for the second cell (last column): a half-drawn wide char
        // would overflow the row on the terminal, so draw a blank instead.
        const fits = !(wcwidth(safe) == 2 and x + 1 >= self.w);
        try self.setCell(x, y, .{
            .cp = if (fits) safe else ' ',
            .style = style,
        });
        // A wide char owns the next cell too. Without the pad marker the
        // renderer emits that cell's ' ' right after it and every later cell
        // on the row lands one column to the right.
        if (safe != wide_pad and wcwidth(safe) == 2 and x + 1 < self.w) {
            self.cells[y * self.w + x + 1] = .{ .cp = wide_pad, .style = style };
        }
    }

    /// Sentinel codepoint for the trailing cell of a wide character.
    pub const wide_pad: u21 = 0;

    /// Attach a zero-width code point to the cell at `x` that holds its base.
    ///
    /// Pi's editor writes the line as it is (`pi-tui/dist/components/editor.js`
    /// lays the text out by display width, so `e` + U+0301 is one column), and
    /// the terminal composes the mark over the base glyph. pz's grid has to
    /// keep the mark with the base cell for the renderer to emit the two
    /// together; a mark of its own would be dropped and the accent would be
    /// invisible (UX-52).
    pub fn addMark(self: *Frame, x: usize, y: usize, cp: u21) void {
        if (x >= self.w or y >= self.h) return;
        const c = &self.cells[y * self.w + x];
        if (c.cp == wide_pad or c.n_marks >= Cell.max_marks) return;
        c.marks[c.n_marks] = cp;
        c.n_marks += 1;
    }

    /// The column of the cell that owns the columns before `x`: a zero-width
    /// mark written after a wide char belongs to the wide char, not to the pad
    /// cell that follows it.
    fn baseColumn(self: *const Frame, x: usize, y: usize) ?usize {
        var c = x;
        while (c > 0) {
            c -= 1;
            if (self.cells[y * self.w + c].cp != wide_pad) return c;
        }
        return null;
    }

    pub fn write(self: *Frame, x: usize, y: usize, text: []const u8, style: Style) WriteError!usize {
        return self.writeFrom(0, x, y, text, style);
    }

    /// A leading combining mark may join a previous segment on this row,
    /// provided its base glyph belongs to the same drawing area.
    pub fn writeFrom(self: *Frame, left_edge: usize, x: usize, y: usize, text: []const u8, style: Style) WriteError!usize {
        if (x < left_edge or x >= self.w or y >= self.h) return error.OutOfBounds;

        var col = x;
        var ct: usize = 0;
        var it = (try std.unicode.Utf8View.init(text)).iterator();
        while (col < self.w) {
            const cp = it.nextCodepoint() orelse break;
            // Skip control chars (ESC, etc) to prevent terminal escape leaking
            if (cp < 0x20 and cp != '\t') continue;
            if (cp == 0x7f) continue;
            // UX-48: Pi's `Text` renders a tab as three spaces
            // (`pi-tui/dist/components/text.js:52`: `text.replace(/\t/g, "   ")`), never one.
            if (cp == '\t') {
                var k: usize = 0;
                while (k < textCellWidth('\t') and col < self.w) : (k += 1) {
                    self.cells[y * self.w + col] = .{ .cp = ' ', .style = style };
                    col += 1;
                }
                ct += 1;
                continue;
            }
            const w: usize = wcwidth(cp);
            if (w == 0) {
                // A combining mark or a variation selector: it goes with the
                // cell before it, and takes no column of its own.
                if (self.baseColumn(col, y)) |base| {
                    if (base >= left_edge) self.addMark(base, y, cp);
                }
                continue;
            }
            if (col + w > self.w) break; // no room for wide char
            self.cells[y * self.w + col] = .{ .cp = cp, .style = style };
            if (w == 2) {
                self.cells[y * self.w + col + 1] = .{ .cp = wide_pad, .style = style };
            }
            col += w;
            ct += 1;
        }

        return col - x;
    }

    pub fn copyFrom(self: *Frame, other: *const Frame) CopyError!void {
        if (self.w != other.w or self.h != other.h) return error.SizeMismatch;
        std.mem.copyForwards(Cell, self.cells, other.cells);
    }

    pub fn eql(self: *const Frame, other: *const Frame) bool {
        if (self.w != other.w or self.h != other.h) return false;
        for (self.cells, other.cells) |a, b| {
            if (!Cell.eql(a, b)) return false;
        }
        return true;
    }
};

// -- Shared UTF-8 / display-width utilities --

pub fn ensureUtf8(text: []const u8) error{InvalidUtf8}!void {
    _ = std.unicode.Utf8View.init(text) catch return error.InvalidUtf8;
}

/// Replace invalid UTF-8 sequences with U+FFFD so malformed provider text can
/// never crash a frame draw. Always returns a freshly allocated copy.
pub fn sanitizeUtf8(alloc: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < text.len) {
        const n = std.unicode.utf8ByteSequenceLength(text[i]) catch {
            try out.appendSlice(alloc, "\xEF\xBF\xBD");
            i += 1;
            continue;
        };
        if (i + n > text.len) {
            try out.appendSlice(alloc, "\xEF\xBF\xBD");
            break;
        }
        _ = std.unicode.utf8Decode(text[i .. i + n]) catch {
            try out.appendSlice(alloc, "\xEF\xBF\xBD");
            i += 1;
            continue;
        };
        try out.appendSlice(alloc, text[i .. i + n]);
        i += n;
    }
    return out.toOwnedSlice(alloc);
}

pub fn clipCols(text: []const u8, cols: usize) error{InvalidUtf8}![]const u8 {
    if (cols == 0 or text.len == 0) return text[0..0];

    var i: usize = 0;
    var used: usize = 0;
    while (i < text.len) {
        // Invalid or truncated sequence: stop clipping here rather than failing
        // the whole draw - callers sanitize at ingest, this is a last resort.
        const n = std.unicode.utf8ByteSequenceLength(text[i]) catch break;
        if (i + n > text.len) break;
        const cp = std.unicode.utf8Decode(text[i .. i + n]) catch break;
        const w = textCellWidth(cp);
        if (used + w > cols) break;
        i += n;
        used += w;
    }
    return text[0..i];
}

test "frame write clips utf8 input at row width" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    var f = try Frame.init(std.testing.allocator, 4, 2);
    defer f.deinit(std.testing.allocator);

    const st = Style{
        .fg = .{ .idx = 2 },
        .underline = true,
    };

    const text = "A\xCE\xB2ZQ";
    const wrote = try f.write(1, 0, text, st);
    try std.testing.expectEqual(@as(usize, 3), wrote);

    const c1 = try f.cell(1, 0);
    const c2 = try f.cell(2, 0);
    const c3 = try f.cell(3, 0);
    try std.testing.expect(Style.eql(st, c1.style));
    try std.testing.expect(Style.eql(st, c2.style));
    try std.testing.expect(Style.eql(st, c3.style));
    const Snap = struct {
        wrote: usize,
        c1: u21,
        c2: u21,
        c3: u21,
    };
    try oh.snap(@src(),
        \\modes.tui.frame.test.frame write clips utf8 input at row width.Snap
        \\  .wrote: usize = 3
        \\  .c1: u21 = 'A'
        \\  .c2: u21 = 'β'
        \\  .c3: u21 = 'Z'
    ).expectEqual(Snap{
        .wrote = wrote,
        .c1 = c1.cp,
        .c2 = c2.cp,
        .c3 = c3.cp,
    });
}

test "frame write validates bounds and utf8" {
    var f = try Frame.init(std.testing.allocator, 2, 1);
    defer f.deinit(std.testing.allocator);

    try std.testing.expectError(error.OutOfBounds, f.write(2, 0, "x", .{}));

    const bad = [_]u8{0xff};
    try std.testing.expectError(error.InvalidUtf8, f.write(0, 0, bad[0..], .{}));
}

test "frame copy requires matching size" {
    var a = try Frame.init(std.testing.allocator, 3, 1);
    defer a.deinit(std.testing.allocator);

    var b = try Frame.init(std.testing.allocator, 3, 1);
    defer b.deinit(std.testing.allocator);

    var c = try Frame.init(std.testing.allocator, 2, 1);
    defer c.deinit(std.testing.allocator);

    _ = try a.write(0, 0, "abc", .{});
    try b.copyFrom(&a);
    try std.testing.expect(b.eql(&a));

    try std.testing.expectError(error.SizeMismatch, c.copyFrom(&a));
}

test "frame set pads wide chars and ignores zero-width marks" {
    var f = try Frame.init(std.testing.allocator, 6, 1);
    defer f.deinit(std.testing.allocator);
    try f.set(1, 0, 0x6F22, .{});
    try std.testing.expectEqual(Frame.wide_pad, (try f.cell(2, 0)).cp);
    try f.set(3, 0, 'e', .{});
    try f.set(4, 0, 0x301, .{});
    try f.set(5, 0, 0xFE0F, .{});
    try std.testing.expectEqual(@as(u21, ' '), (try f.cell(4, 0)).cp);
    try std.testing.expectEqual(@as(u21, ' '), (try f.cell(5, 0)).cp);
    try f.set(5, 0, 0x6F22, .{}); // last column: no room for the pad cell
    try std.testing.expectEqual(@as(u21, ' '), (try f.cell(5, 0)).cp);
}

test "frame write wide CJK characters" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    // 6-col frame: write "A中B" → A(1) + 中(2) + B(1) = 4 cols used
    var f = try Frame.init(std.testing.allocator, 6, 1);
    defer f.deinit(std.testing.allocator);

    const wrote = try f.write(0, 0, "A中B", .{});
    const Snap = struct {
        wrote: usize,
        c0: u21,
        c1: u21,
        c2: u21,
        c3: u21,
    };
    try oh.snap(@src(),
        \\modes.tui.frame.test.frame write wide CJK characters.Snap
        \\  .wrote: usize = 4
        \\  .c0: u21 = 'A'
        \\  .c1: u21 = '中'
        \\  .c2: u21 = '\u{00}'
        \\  .c3: u21 = 'B'
    ).expectEqual(Snap{
        .wrote = wrote,
        .c0 = (try f.cell(0, 0)).cp,
        .c1 = (try f.cell(1, 0)).cp,
        .c2 = (try f.cell(2, 0)).cp,
        .c3 = (try f.cell(3, 0)).cp,
    });
}

test "frame write wide char clipped at boundary" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    // 3-col frame: write "A中" → A fills col 0, 中 needs cols 1-2 → fits
    var f = try Frame.init(std.testing.allocator, 3, 1);
    defer f.deinit(std.testing.allocator);

    const wrote = try f.write(0, 0, "A中X", .{});
    const Snap = struct {
        wrote: usize,
        c0: u21,
        c1: u21,
        c2: u21,
    };
    try oh.snap(@src(),
        \\modes.tui.frame.test.frame write wide char clipped at boundary.Snap
        \\  .wrote: usize = 3
        \\  .c0: u21 = 'A'
        \\  .c1: u21 = '中'
        \\  .c2: u21 = '\u{00}'
    ).expectEqual(Snap{
        .wrote = wrote,
        .c0 = (try f.cell(0, 0)).cp,
        .c1 = (try f.cell(1, 0)).cp,
        .c2 = (try f.cell(2, 0)).cp,
    });
}

test "frame write wide char dropped when only 1 col left" {
    // 2-col frame starting at col 1: only 1 col left, wide char won't fit
    var f = try Frame.init(std.testing.allocator, 2, 1);
    defer f.deinit(std.testing.allocator);

    const wrote = try f.write(1, 0, "中", .{});
    try std.testing.expectEqual(@as(usize, 0), wrote);
}
