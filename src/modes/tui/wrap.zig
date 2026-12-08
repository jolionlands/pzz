//! The word-wrap iterator the transcript draws rows with, and the visual-line cutting Pi's tool
//! previews use.
//!
//! Pi wraps text inside its `Text` component and then cuts *visual* lines
//! (`modes/interactive/components/visual-truncate.js`: `truncateToVisualLines` renders the text at
//! the terminal width and slices the result), which is why a collapsed `codemode` row limits the
//! wrapped rows of a long JSON line instead of counting `\n`s. pz's transcript wraps with
//! `WrapIter`; the tool row needs the same rule to know how many visual lines a preview occupies,
//! so both read this file: one implementation, two callers.

const std = @import("std");
const wc = @import("wcwidth.zig");

/// Word wrap at `w` columns: a line breaks at the last space before the width, and a word longer
/// than the width breaks hard. `w == 0` yields nothing.
pub const WrapIter = struct {
    text: []const u8,
    pos: usize,
    w: usize,

    pub fn next(self: *WrapIter) ?[]const u8 {
        if (self.w == 0) return null;
        if (self.pos >= self.text.len) return null;

        var start = self.pos;
        var i = start;
        var cols: usize = 0;

        while (i < self.text.len) {
            // Check for newline
            if (self.text[i] == '\n') {
                const line = self.text[start..i];
                self.pos = i + 1;
                // If this \n is the last char, and we haven't seen content,
                // need to check if we're at end
                return line;
            }

            // Decode codepoint
            const n = std.unicode.utf8ByteSequenceLength(self.text[i]) catch 1;
            const cp_end = @min(i + n, self.text.len);
            const cp = std.unicode.utf8Decode(self.text[i..cp_end]) catch 0xFFFD;

            const cw: usize = if (cp == '\t') 3 else wc.wcwidth(cp);
            cols += cw;
            if (cols > self.w) {
                // Need to break - look backward for space
                var brk = i;
                var scan = i;
                var found_space = false;
                while (scan > start) {
                    scan -= 1;
                    if (self.text[scan] == ' ' or self.text[scan] == '\t') {
                        brk = scan;
                        found_space = true;
                        break;
                    }
                }
                if (found_space) {
                    if (brk == start) {
                        // The break is the row's own first byte: the whitespace that ended the row
                        // is dropped and the row goes on with the word after it, so a row is never
                        // an empty one. Pi's `wrapSingleLine` (pi-tui's `utils.js`) drops the
                        // whitespace that broke the line and starts the next line with the word.
                        start = brk + 1;
                        self.pos = start;
                        i = start;
                        cols = 0;
                        continue;
                    }
                    const line = self.text[start..brk];
                    self.pos = brk + 1; // skip the space
                    return line;
                } else {
                    // Hard break — must advance at least one codepoint
                    const end = if (i == start) cp_end else i;
                    const line = self.text[start..end];
                    self.pos = end;
                    return line;
                }
            }

            i = cp_end;
        }

        // Remaining text (no newline at end)
        if (start < self.text.len) {
            self.pos = self.text.len;
            return self.text[start..];
        }

        return null;
    }
};

pub fn wrapIter(text: []const u8, w: usize) WrapIter {
    return .{ .text = text, .pos = 0, .w = w };
}

/// The display width of `text` in columns (`wcwidth.zig`): the same measure the wrapper counts.
pub const strwidth = wc.strwidth;

/// How many visual lines `text` occupies at `w` columns: the rows Pi's `Text.render(w)` would
/// produce, which is the unit `truncateToVisualLines` counts.
pub fn visualLineCount(text: []const u8, w: usize) usize {
    if (w == 0 or text.len == 0) return 0;
    var n: usize = 0;
    var it = wrapIter(text, w);
    while (it.next() != null) n += 1;
    return n;
}

/// `truncateToVisualLines(text, maxVisualLines, width, 0, "start")` (`visual-truncate.js:14-36`):
/// the first `max` visual lines of `text`, and how many visual lines were hidden. The returned
/// slice covers whole visual lines, so a caller writes it and then the hint.
pub const VisualCut = struct {
    /// The text's prefix whose wrapped rows are exactly the kept ones. It may end mid-line: the
    /// last kept visual row stops at a word boundary the wrapper chose.
    kept: []const u8,
    /// `allVisualLines.length - maxVisualLines`.
    hidden: usize,
};

pub fn truncateToVisualLines(text: []const u8, max_visual_lines: usize, w: usize) VisualCut {
    if (w == 0 or max_visual_lines == 0) return .{ .kept = text[0..0], .hidden = visualLineCount(text, w) };
    var it = wrapIter(text, w);
    var rows: usize = 0;
    var kept_end: usize = 0;
    while (it.next()) |line| {
        rows += 1;
        if (rows > max_visual_lines) {
            // `kept_end` stops after the last kept row (including its newline, if any).
            const rest = visualLineCount(text[kept_end..], w);
            return .{ .kept = text[0..kept_end], .hidden = rest };
        }
        // The offset just past this row in the source text.
        const consumed = @intFromPtr(line.ptr) - @intFromPtr(text.ptr) + line.len;
        kept_end = @min(text.len, consumed);
        if (kept_end < text.len and text[kept_end] == '\n') kept_end += 1;
        if (kept_end < text.len and text[kept_end] == ' ') kept_end += 1;
    }
    return .{ .kept = text, .hidden = 0 };
}

/// `truncateToWidth(text, width, "...")`: the text cut to `width` columns with the ellipsis when it
/// does not fit.
pub fn truncateToWidth(a: std.mem.Allocator, text: []const u8, width: usize) ![]u8 {
    if (width == 0) return a.dupe(u8, "");
    if (wc.strwidth(text) <= width) return a.dupe(u8, text);
    if (width <= 3) return a.dupe(u8, text[0..@min(text.len, width)]);
    // Keep whole codepoints that fit in `width - 3` columns.
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var cols: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const n = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        const end = @min(text.len, i + n);
        const cp = std.unicode.utf8Decode(text[i..end]) catch 0xFFFD;
        const cw: usize = if (cp == '\t') 1 else wc.wcwidth(cp);
        if (cols + cw > width - 3) break;
        try out.appendSlice(a, text[i..end]);
        cols += cw;
        i = end;
    }
    try out.appendSlice(a, "...");
    return out.toOwnedSlice(a);
}

// -- tests ------------------------------------------------------------------

const testing = std.testing;

test "visual wrap: a long line occupies several visual rows" {
    try testing.expectEqual(@as(usize, 1), visualLineCount("short", 40));
    try testing.expectEqual(@as(usize, 3), visualLineCount("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", 20));
    try testing.expectEqual(@as(usize, 2), visualLineCount("one\ntwo", 40));
    try testing.expectEqual(@as(usize, 2), visualLineCount("aaa bbb", 3));
    try testing.expectEqual(@as(usize, 0), visualLineCount("", 40));
}

test "visual wrap: the cut keeps whole visual lines and counts the hidden ones" {
    const text = "alpha\nbeta\ngamma\ndelta";
    try testing.expectEqualStrings("alpha\nbeta\n", truncateToVisualLines(text, 2, 40).kept);
    try testing.expectEqual(@as(usize, 2), truncateToVisualLines(text, 2, 40).hidden);
    // Everything fits: the caller writes the whole text.
    const whole = truncateToVisualLines(text, 10, 40);
    try testing.expectEqualStrings(text, whole.kept);
    try testing.expectEqual(@as(usize, 0), whole.hidden);
    // A single long line is cut inside the line, at the wrap boundary. Pi's `Text.render(8)`
    // puts one word on each row (`wrapTextWithAnsi` breaks before the word that does not fit),
    // so the four words are four rows and the two that are kept hide the other two.
    const long = truncateToVisualLines("aaaa bbbb cccc dddd", 2, 8);
    try testing.expectEqual(@as(usize, 2), visualLineCount(long.kept, 8));
    try testing.expectEqual(@as(usize, 2), long.hidden);
}

test "visual wrap: a hint wider than the terminal is truncated with an ellipsis" {
    const a = testing.allocator;
    const short = try truncateToWidth(a, "... (2 more lines, ctrl+o to expand)", 80);
    defer a.free(short);
    try testing.expectEqualStrings("... (2 more lines, ctrl+o to expand)", short);
    const narrow = try truncateToWidth(a, "... (2 more lines, ctrl+o to expand)", 12);
    defer a.free(narrow);
    // Pi's `truncateToWidth(text, maxWidth, "...")` (`utils.js`): the text keeps `maxWidth - 3`
    // columns and the ellipsis takes the rest, so the result is exactly `maxWidth` columns wide.
    try testing.expectEqualStrings("... (2 mo...", narrow);
    try testing.expectEqual(@as(usize, 12), wc.strwidth(narrow));
}
