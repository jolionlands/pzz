//! Fuzzy matcher of `content-find.ts` (`fuzzyMatches`, `editDistanceWithin`),
//! over UTF-16 units as the package's JS strings are. Tokens are `[\p{L}\p{N}]+`
//! and are compared after `normalize` (NFD, no diacritics, lower case).
const std = @import("std");
const uni = @import("web_access_unicode.zig");
const Allocator = std.mem.Allocator;

pub const Span = struct { start: usize, end: usize };

pub fn withinDistance(alloc: Allocator, left: []const u16, right: []const u16, maximum: usize) !bool {
    const diff = if (left.len > right.len) left.len - right.len else right.len - left.len;
    if (diff > maximum) return false;
    var prev = try alloc.alloc(usize, right.len + 1);
    defer alloc.free(prev);
    var cur = try alloc.alloc(usize, right.len + 1);
    defer alloc.free(cur);
    for (prev, 0..) |*p, i| p.* = i;
    for (left, 1..) |lc, i| {
        cur[0] = i;
        var row_min = i;
        for (right, 1..) |rc, j| {
            const sub = prev[j - 1] + @intFromBool(lc != rc);
            const v = @min(@min(prev[j] + 1, cur[j - 1] + 1), sub);
            cur[j] = v;
            row_min = @min(row_min, v);
        }
        if (row_min > maximum) return false;
        std.mem.swap([]usize, &prev, &cur);
    }
    return prev[right.len] <= maximum;
}

fn maxFor(len: usize) usize {
    return if (len >= 9) 2 else if (len >= 5) 1 else 0;
}

/// `[...s.matchAll(/[\p{L}\p{N}]+/gu)]`, as UTF-16 spans offset by `base`.
fn tokenize(a: Allocator, cl: *const uni.Classes, s: []const u16, base: usize) !std.ArrayList(Span) {
    var out: std.ArrayList(Span) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    var start: ?usize = null;
    while (i < s.len) {
        var n: usize = 1;
        var c: u32 = s[i];
        if (c >= 0xD800 and c <= 0xDBFF and i + 1 < s.len and s[i + 1] >= 0xDC00 and s[i + 1] <= 0xDFFF) {
            c = 0x10000 + ((c - 0xD800) << 10) + (s[i + 1] - 0xDC00);
            n = 2;
        }
        if (cl.isTokenChar(c)) {
            if (start == null) start = i;
        } else if (start) |st| {
            try out.append(a, .{ .start = base + st, .end = base + i });
            start = null;
        }
        i += n;
    }
    if (start) |st| try out.append(a, .{ .start = base + st, .end = base + s.len });
    return out;
}

const Para = struct {
    a: Allocator,
    cl: *const uni.Classes,
    text: []const u16,
    qtokens: []const []const u16,

    fn hit(self: Para, qt: []const u16, cand: []const u16) !bool {
        return withinDistance(self.a, qt, cand, maxFor(qt.len));
    }

    fn match(self: Para, s: usize, e: usize) !?Span {
        var tokens = try tokenize(self.a, self.cl, self.text[s..e], s);
        defer tokens.deinit(self.a);
        const norm = try self.a.alloc([]u16, tokens.items.len);
        defer self.a.free(norm);
        var made: usize = 0;
        defer for (norm[0..made]) |n| self.a.free(n);
        for (tokens.items, 0..) |t, k| {
            norm[k] = try uni.normalize(self.a, self.cl, self.text[t.start..t.end]);
            made += 1;
        }
        var matched: usize = 0;
        for (self.qtokens) |qt| {
            for (norm) |cand| if (try self.hit(qt, cand)) {
                matched += 1;
                break;
            };
        }
        const n = self.qtokens.len;
        if (matched < (if (n == 1) 1 else (n * 6 + 9) / 10)) return null;
        for (tokens.items, norm) |t, cand| for (self.qtokens) |qt| {
            if (try self.hit(qt, cand)) return t;
        };
        return null;
    }
};

/// `fuzzyMatches`: one match per paragraph, `[^\n]+(?:\n(?!\n)[^\n]+)*`, that
/// holds enough query tokens; the match is the first paragraph token that fits.
pub fn fuzzyMatches(a: Allocator, cl: *const uni.Classes, text: []const u16, query: []const u16) ![]Span {
    const nq = try uni.normalize(a, cl, query);
    defer a.free(nq);
    var qspans = try tokenize(a, cl, nq, 0);
    defer qspans.deinit(a);
    var out: std.ArrayList(Span) = .empty;
    errdefer out.deinit(a);
    if (qspans.items.len == 0) return out.toOwnedSlice(a);
    const qt = try a.alloc([]const u16, qspans.items.len);
    defer a.free(qt);
    for (qspans.items, 0..) |s, k| qt[k] = nq[s.start..s.end];
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '\n') {
            i += 1;
            continue;
        }
        const s = i;
        while (i < text.len) {
            if (text[i] == '\n' and (i + 1 >= text.len or text[i + 1] == '\n')) break;
            i += 1;
        }
        var blank = true;
        for (text[s..i]) |u| if (!uni.isJsSpace(u)) {
            blank = false;
            break;
        };
        if (blank) continue;
        const p = Para{ .a = a, .cl = cl, .text = text, .qtokens = qt };
        if (try p.match(s, i)) |m| try out.append(a, m);
    }
    return out.toOwnedSlice(a);
}
