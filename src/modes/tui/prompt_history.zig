//! Reverse search over the editor's existing, in-memory prompt list. Only the
//! query and an index live here. A preview never replaces the draft.
const std = @import("std");
const lowerCp = @import("../../core/tools/pi_collate.zig").lowerCp;
const frame = @import("frame.zig");
const grapheme = @import("grapheme.zig");
const theme = @import("theme.zig");
const wcwidth = @import("wcwidth.zig").wcwidth;

const max_bytes = 512;
const History = []const []u8;
const Span = struct { start: usize, end: usize };
const Hit = struct { index: usize, span: Span };

pub const Search = struct {
    bytes: [max_bytes]u8 = undefined,
    len: usize = 0,
    too_long: bool = false,
    hit: ?Hit = null,

    fn query(self: *const Search) []const u8 {
        return self.bytes[0..self.len];
    }

    pub fn append(self: *Search, history: History, text: []const u8) !void {
        if (self.too_long or text.len == 0) return;
        // Reject the entire paste or character. Enter must never accept a
        // match for a prefix of the query the user tried to enter.
        if (text.len > max_bytes - self.len) {
            self.too_long = true;
            self.hit = null;
            return;
        }
        if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
        @memcpy(self.bytes[self.len..][0..text.len], text);
        self.len += text.len;
        // Adding to a query that already failed cannot produce a match.
        if (self.hit != null) self.seek(history, .latest);
    }

    pub fn backspace(self: *Search, history: History) void {
        if (self.too_long) {
            self.too_long = false;
        } else {
            if (self.len == 0) return;
            self.len = grapheme.lastClusterStart(self.query());
        }
        self.seek(history, .latest);
    }

    pub fn seek(self: *Search, history: History, direction: enum { latest, older, newer }) void {
        if (self.too_long or history.len == 0) return;
        const pattern = Pattern.init(self.query());
        var index = if (direction == .latest or self.hit == null) 0 else self.hit.?.index;
        for (0..history.len) |_| {
            index = switch (direction) {
                .latest, .older => if (index == 0) history.len - 1 else index - 1,
                .newer => if (index + 1 == history.len) 0 else index + 1,
            };
            if (pattern.find(history[index])) |span| {
                self.hit = .{ .index = index, .span = span };
                return;
            }
        }
        self.hit = null;
    }

    /// Paint the two editor rows and return the cursor column after the query,
    /// relative to the editor's usual one-column inset.
    pub fn draw(self: *const Search, frm: *frame.Frame, y: usize, rows: usize, history: History) !usize {
        if (frm.w <= 1 or y >= frm.h or rows == 0) return 0;
        const separate = rows >= 2 and y + 1 < frm.h;
        const split = !separate and frm.w >= 9;
        const end = if (split) frm.w / 2 else frm.w;
        const width = end - 1;
        const accent = theme.get().style(.accent, .{});
        const dim = theme.get().style(.dim, .{});
        const full = "Ctrl+R older  Down newer  Enter edit  Esc cancel";
        const short = "Enter edit  Esc cancel";
        const hints: []const u8 = if (!separate) "" else if (width >= full.len + 28) full else if (width >= short.len + 24) short else "";
        const label: []const u8 = if (width >= 14) "History  " else if (width >= 5) "? " else "";
        const x = 1 + try frm.write(1, y, label, accent);
        const right = end - hints.len;
        if (hints.len > 0) _ = try frm.write(right, y, hints, dim);
        const text = self.query();
        const start = suffixStart(text, text.len, (right - x) -| 2);
        const col = try drawLine(frm, y, x, right - 1, text, start, null);
        if (separate or split) {
            const result_y = if (separate) y + 1 else y;
            const result_x = if (separate) 1 else end + 1;
            if (self.hit) |hit| {
                const entry = history[hit.index];
                const from = suffixStart(entry, hit.span.start, (frm.w - result_x) / 3);
                _ = try drawLine(frm, result_y, result_x, frm.w, entry, from, hit.span);
            } else {
                const msg: []const u8 = if (self.too_long)
                    "Query too long (512 bytes)  Backspace to retry"
                else if (history.len == 0)
                    "No prompt history"
                else
                    "No match";
                _ = try frm.write(result_x, result_y, msg, theme.get().style(.warning, .{}));
            }
        }
        return col - 1;
    }
};

fn previous(text: []const u8, at: usize) usize {
    var i = at - 1;
    while (i > 0 and text[i] & 0xc0 == 0x80) i -= 1;
    return i;
}

/// KMP keeps a search linear even for repeated text in large pasted prompts.
/// Match the existing Unicode lowercase table one code point at a time. Keep
/// byte offsets into the original prompt so previews and acceptance are exact.
const Pattern = struct {
    chars: [max_bytes]u21 = undefined,
    links: [max_bytes]u16 = undefined,
    len: usize = 0,

    fn init(query: []const u8) Pattern {
        var p = Pattern{};
        var it = std.unicode.Utf8View.initUnchecked(query).iterator();
        while (it.nextCodepoint()) |cp| {
            const ch = lowerCp(cp).first;
            p.chars[p.len] = ch;
            p.links[p.len] = if (p.len == 0) 0 else @intCast(p.advance(p.links[p.len - 1], ch));
            p.len += 1;
        }
        return p;
    }

    fn advance(self: *const Pattern, matched: usize, ch: u21) usize {
        var n = matched;
        while (n > 0 and self.chars[n] != ch) n = self.links[n - 1];
        return if (self.chars[n] == ch) n + 1 else n;
    }

    fn find(self: *const Pattern, text: []const u8) ?Span {
        if (self.len == 0) return .{ .start = 0, .end = 0 };
        var it = std.unicode.Utf8View.initUnchecked(text).iterator();
        var n: usize = 0;
        while (it.nextCodepoint()) |cp| {
            n = self.advance(n, lowerCp(cp).first);
            if (n == self.len) {
                var start = it.i;
                for (0..n) |_| start = previous(text, start);
                return .{ .start = start, .end = it.i };
            }
        }
        return null;
    }
};

fn display(cp: u21) u21 {
    return switch (cp) {
        '\n' => '↵',
        0...9, 11...31, 0x7f...0x9f => ' ',
        else => cp,
    };
}

/// Start near a deep match without walking all preceding lines each frame.
fn suffixStart(text: []const u8, end: usize, cols: usize) usize {
    var left = cols;
    var i = end;
    while (i > 0) {
        const prev = previous(text, i);
        const cp = std.unicode.Utf8View.initUnchecked(text[prev..i]);
        var it = cp.iterator();
        const width = wcwidth(display(it.nextCodepoint().?));
        if (width > left) break;
        left -= width;
        i = prev;
    }
    return i;
}

fn drawLine(frm: *frame.Frame, y: usize, x: usize, right: usize, text: []const u8, start: usize, span: ?Span) !usize {
    const dim = theme.get().style(.dim, .{});
    var highlight = theme.get().style(.accent, .{});
    highlight.bold = true;
    var col = x;
    if (start > 0 and col < right) {
        try frm.set(col, y, '…', dim);
        col += 1;
    }
    var base: ?usize = null;
    var it = std.unicode.Utf8View.initUnchecked(text[start..]).iterator();
    while (col < right) {
        const at = start + it.i;
        const cp = display(it.nextCodepoint() orelse break);
        const width = wcwidth(cp);
        if (width == 0) {
            if (base) |b| frm.addMark(b, y, cp);
            continue;
        }
        if (width > right - col or (width == right - col and start + it.i < text.len)) {
            try frm.set(col, y, '…', dim);
            col += 1;
            break;
        }
        const matched = if (span) |s| at >= s.start and at < s.end else false;
        try frm.set(col, y, cp, if (matched) highlight else .{});
        base = col;
        col += width;
    }
    return col;
}

test "PZZ prompt history property finds the first case-insensitive span across overlapping prefixes" {
    try (@import("zcheck")).check(struct {
        fn prop(args: struct { bytes: [56]u8, size: u8 }) bool {
            // A tiny alphabet produces many partial matches and overlaps.
            var data = args.bytes;
            for (&data) |*b| b.* = "aAbB"[b.* % 4];
            const text = data[0..48];
            const query = data[48..][0 .. 1 + args.size % 8];
            const found = Pattern.init(query).find(text);
            const expected = std.ascii.findIgnoreCase(text, query) orelse return found == null;
            const hit = found orelse return false;
            return hit.start == expected and hit.end == expected + query.len;
        }
    }.prop, .{ .iterations = 500, .seed = 0xa610_12bf });
}
