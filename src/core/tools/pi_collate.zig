//! Slice C: the order Pi's `ls` gives names, `a.toLowerCase().localeCompare(b.toLowerCase())`
//! (`dist/core/tools/ls.js:63`): ICU collation of the default locale (root / en-US) after JS lower-casing.
//!
//! Owner ruling T11 (D7): names made only of ASCII are ordered EXACTLY as ICU does (a rank table
//! derived from the installed Node's own comparator; `ascii_rank` equals the oracle's table, checked by
//! `pi_ls_unit_test.zig` over 3000 random pairs). Names with other code points are an APPROXIMATION
//! (divergence DV7), modelled on UCA:
//!   * primary weights: ASCII by rank; a lower-cased Latin letter with marks (generated `base` table)
//!     by its base letter; other code points by `1000 + code point` (code point order, which follows
//!     ICU's script order for Greek, Cyrillic, Hebrew, Arabic and CJK but NOT for symbols and emoji,
//!     which ICU sorts before digits);
//!   * secondary weights: base letters, then the marks' ICU order (generated `mark_rank`), so `e` <
//!     `é` and `å` < `ä` as in ICU for Latin text;
//!   * no tertiary level, no contractions, no final-sigma rule (`Σ` always lower-cases to `σ`), the
//!     locale is the root one (a user whose Node default locale is `sv-SE` orders differently: DV14).
//! `toLowerCase` itself: ASCII, the generated one-code-point mappings, and `İ` -> `i` + U+0307.
const std = @import("std");
const data = @import("pi_collate_data.zig");

/// Primary rank of each ASCII code point after lower-casing; 0 is "completely ignorable" (controls
/// except TAB, LF, VT, FF, CR, and DEL). Upper-case letters carry their lower-case rank.
pub const ascii_rank = [128]u8{
    0,  0,  0,  0,  0,  0,  0,  0,  0,  1,  2,  3,  4,  5,  0,  0,
    0,  0,  0,  0,  0,  0,  0,  0,  0,  0,  0,  0,  0,  0,  0,  0,
    6,  12, 16, 28, 38, 29, 27, 15, 17, 18, 24, 32, 9,  8,  14, 25,
    39, 40, 41, 42, 43, 44, 45, 46, 47, 48, 11, 10, 33, 34, 35, 13,
    23, 49, 50, 51, 52, 53, 54, 55, 56, 57, 58, 59, 60, 61, 62, 63,
    64, 65, 66, 67, 68, 69, 70, 71, 72, 73, 74, 19, 26, 20, 31, 7,
    30, 49, 50, 51, 52, 53, 54, 55, 56, 57, 58, 59, 60, 61, 62, 63,
    64, 65, 66, 67, 68, 69, 70, 71, 72, 73, 74, 21, 36, 22, 37, 0,
};

const non_ascii_primary_base: u32 = 1000;

/// JS `String.prototype.toLowerCase` for one code point: the code point(s) it becomes.
pub fn lowerCp(cp: u21) struct { first: u21, second: u21 = 0 } {
    if (cp < 0x80) return .{ .first = if (cp >= 'A' and cp <= 'Z') cp + 32 else cp };
    if (cp == 0x130) return .{ .first = 'i', .second = 0x307 };
    var lo: usize = 0;
    var hi: usize = data.lower.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const key = data.lower[mid][0];
        if (key == cp) return .{ .first = data.lower[mid][1] };
        if (key < cp) lo = mid + 1 else hi = mid;
    }
    return .{ .first = cp };
}

/// One collation element: ICU-like primary and secondary weights; primary 0 and secondary 0 means
/// the element is ignored at that level.
const Element = struct { primary: u32, secondary: u32 };

fn baseOf(cp: u21) ?[4]u21 {
    var lo: usize = 0;
    var hi: usize = data.base.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const key = data.base[mid][0];
        if (key == cp) return data.base[mid];
        if (key < cp) lo = mid + 1 else hi = mid;
    }
    return null;
}

fn markWeight(mark: u21) u32 {
    // Secondary weight 1 is the "common" weight of every base letter; marks come after it.
    return 1 + @as(u32, data.mark_rank[mark - 0x300]);
}

/// The collation elements of a name, produced lazily so a comparison allocates nothing.
const Elements = struct {
    text: []const u8,
    at: usize = 0,
    /// Elements of the current code point still to hand out.
    queue: [5]Element = undefined,
    queue_len: usize = 0,
    queue_at: usize = 0,
    /// A pending second code point of a multi-code-point lower-casing (`İ`).
    pending: u21 = 0,

    fn next(self: *Elements) ?Element {
        while (true) {
            if (self.queue_at < self.queue_len) {
                const e = self.queue[self.queue_at];
                self.queue_at += 1;
                return e;
            }
            self.queue_len = 0;
            self.queue_at = 0;
            var cp: u21 = undefined;
            if (self.pending != 0) {
                cp = self.pending;
                self.pending = 0;
            } else {
                if (self.at >= self.text.len) return null;
                const n = std.unicode.utf8ByteSequenceLength(self.text[self.at]) catch 1;
                if (n > self.text.len - self.at) {
                    cp = 0xfffd;
                    self.at = self.text.len;
                } else if (std.unicode.utf8Decode(self.text[self.at..][0..n])) |decoded| {
                    cp = decoded;
                    self.at += n;
                } else |_| {
                    cp = 0xfffd;
                    self.at += 1;
                }
                const lowered = lowerCp(cp);
                cp = lowered.first;
                self.pending = lowered.second;
            }
            self.fill(cp);
        }
    }

    fn push(self: *Elements, e: Element) void {
        self.queue[self.queue_len] = e;
        self.queue_len += 1;
    }

    fn fill(self: *Elements, cp: u21) void {
        if (cp < 0x80) {
            const rank = ascii_rank[cp];
            if (rank != 0) self.push(.{ .primary = rank, .secondary = 1 });
            return;
        }
        if (cp >= 0x300 and cp <= 0x36f) {
            // A combining mark: ignorable at the primary level, a secondary difference only.
            self.push(.{ .primary = 0, .secondary = markWeight(cp) });
            return;
        }
        if (baseOf(cp)) |entry| {
            self.push(.{ .primary = ascii_rank[entry[1]], .secondary = 1 });
            self.push(.{ .primary = 0, .secondary = markWeight(entry[2]) });
            if (entry[3] != 0) self.push(.{ .primary = 0, .secondary = markWeight(entry[3]) });
            return;
        }
        self.push(.{ .primary = non_ascii_primary_base + cp, .secondary = 1 });
    }
};

/// Order of two names as Pi's `ls` orders them (see the module comment for exactness).
pub fn compare(a: []const u8, b: []const u8) std.math.Order {
    // Fast path, exact: both names ASCII.
    if (isAscii(a) and isAscii(b)) return compareAscii(a, b);
    // Primary level: the sequences of non-zero primary weights.
    var ea: Elements = .{ .text = a };
    var eb: Elements = .{ .text = b };
    while (true) {
        const x = nextPrimary(&ea);
        const y = nextPrimary(&eb);
        if (x == null and y == null) break;
        if (x == null) return .lt;
        if (y == null) return .gt;
        if (x.? != y.?) return std.math.order(x.?, y.?);
    }
    // Secondary level: every element that has a secondary weight.
    ea = .{ .text = a };
    eb = .{ .text = b };
    while (true) {
        const x = nextSecondary(&ea);
        const y = nextSecondary(&eb);
        if (x == null and y == null) return .eq;
        if (x == null) return .lt;
        if (y == null) return .gt;
        if (x.? != y.?) return std.math.order(x.?, y.?);
    }
}

fn nextPrimary(e: *Elements) ?u32 {
    while (e.next()) |el| if (el.primary != 0) return el.primary;
    return null;
}

fn nextSecondary(e: *Elements) ?u32 {
    while (e.next()) |el| if (el.secondary != 0) return el.secondary;
    return null;
}

fn isAscii(text: []const u8) bool {
    for (text) |c| if (c >= 0x80) return false;
    return true;
}

/// Exact for ASCII: lexicographic by primary rank over the non-ignorable characters; a tie is equal
/// (the lower-cased strings of an ASCII name carry no secondary or tertiary difference).
fn compareAscii(a: []const u8, b: []const u8) std.math.Order {
    var i: usize = 0;
    var j: usize = 0;
    while (true) {
        while (i < a.len and ascii_rank[a[i]] == 0) i += 1;
        while (j < b.len and ascii_rank[b[j]] == 0) j += 1;
        if (i >= a.len and j >= b.len) return .eq;
        if (i >= a.len) return .lt;
        if (j >= b.len) return .gt;
        const x = ascii_rank[a[i]];
        const y = ascii_rank[b[j]];
        if (x != y) return std.math.order(x, y);
        i += 1;
        j += 1;
    }
}

pub fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return compare(a, b) == .lt;
}

/// Primary-strength natural comparison for Chromium profile names.
/// Reuses the existing root/en-US weights; inherited DV7/DV14 and generated
/// ICU-version limits above also apply here. This is not a general Intl.Collator.
pub fn compareBaseNumeric(a: []const u8, b: []const u8) std.math.Order {
    var ea: Elements = .{ .text = a };
    var eb: Elements = .{ .text = b };
    while (true) {
        const x = peekPrimary(ea);
        const y = peekPrimary(eb);
        if (x == null and y == null) return .eq;
        if (x == null) return .lt;
        if (y == null) return .gt;
        if (primaryDigit(x.?) and primaryDigit(y.?)) {
            var digits_a = ea;
            var digits_b = eb;
            const run_a = consumeDigits(&ea);
            const run_b = consumeDigits(&eb);
            const count_a = run_a.count - run_a.leading_zeroes;
            const count_b = run_b.count - run_b.leading_zeroes;
            if (count_a != count_b) return std.math.order(count_a, count_b);
            for (0..run_a.leading_zeroes) |_| _ = nextPrimary(&digits_a);
            for (0..run_b.leading_zeroes) |_| _ = nextPrimary(&digits_b);
            for (0..count_a) |_| {
                const digit_a = nextPrimary(&digits_a).?;
                const digit_b = nextPrimary(&digits_b).?;
                if (digit_a != digit_b) return std.math.order(digit_a, digit_b);
            }
            continue;
        }
        if (x.? != y.?) return std.math.order(x.?, y.?);
        _ = nextPrimary(&ea);
        _ = nextPrimary(&eb);
    }
}
fn peekPrimary(elements: Elements) ?u32 {
    var copy = elements;
    return nextPrimary(&copy);
}
fn primaryDigit(weight: u32) bool {
    return weight >= ascii_rank['0'] and weight <= ascii_rank['9'];
}
fn consumeDigits(elements: *Elements) struct { count: usize, leading_zeroes: usize } {
    var count: usize = 0;
    var zeroes: usize = 0;
    var nonzero = false;
    while (peekPrimary(elements.*)) |weight| {
        if (!primaryDigit(weight)) break;
        _ = nextPrimary(elements);
        count += 1;
        if (!nonzero and weight == ascii_rank['0']) zeroes += 1 else nonzero = true;
    }
    return .{ .count = count, .leading_zeroes = zeroes };
}
