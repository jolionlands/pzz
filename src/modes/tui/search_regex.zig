//! The regex subset pi's `/resume` search accepts after `re:`.
//!
//! pi builds a JavaScript `RegExp` from the pattern
//! (`pi-coding-agent/dist/modes/interactive/components/session-selector-search.js`
//! `parseSearchQuery`: `new RegExp(pattern, "i")`). pz has no JavaScript
//! engine in the TUI and no regex dependency in its module graph, so this is a
//! small backtracking matcher over the constructs a session search actually
//! uses:
//!
//!   literal   a byte of the pattern, `.` for any byte
//!   class     `[abc]`, `[a-z]`, `[^abc]`, and the escapes `\d \w \s`
//!   repeat    `*`, `+` and `?`
//!   anchor    `^` at the start of an alternative, `$` at its end
//!   choice    `a|b`
//!
//! `\` escapes the byte after it inside and outside a class. Grouping and
//! backreferences are not supported: `(` and `)` are ordinary literals, so a
//! pattern that uses them matches the parentheses it wrote, not a group.
//!
//! pi compiles with the `i` flag; the callers fold both sides to lower case
//! (`overlay.zig` `sessionSearchScore`), which covers the literal and class
//! parts of a pattern.
const std = @import("std");

/// True when `pattern` matches somewhere in `text`. A pattern that does not
/// compile (an unterminated class, a trailing `\`) matches nothing: pi's
/// `new RegExp` throws and `filterAndSortSessions` returns no session
/// (`session-selector-search.js`: `if (parsed.error) return [];`).
pub fn isMatch(pattern: []const u8, text: []const u8) bool {
    if (!compiles(pattern)) return false;
    var it = std.mem.splitScalar(u8, pattern, '|');
    while (it.next()) |alt| {
        if (matchAlternative(alt, text)) return true;
    }
    return false;
}

/// False when an atom of `pattern` does not parse, the places JavaScript's
/// `RegExp` constructor throws for.
fn compiles(pattern: []const u8) bool {
    var pi: usize = 0;
    while (pi < pattern.len) {
        const atom = parseAtom(pattern, pi) orelse return false;
        pi += atom.len;
    }
    return true;
}

fn matchAlternative(alt: []const u8, text: []const u8) bool {
    const anchored = alt.len > 0 and alt[0] == '^';
    const start_pat: usize = if (anchored) 1 else 0;
    if (anchored) return matchHere(alt, start_pat, text, 0);
    // Not anchored: the match may start at any position.
    var t: usize = 0;
    while (t <= text.len) : (t += 1) {
        if (matchHere(alt, start_pat, text, t)) return true;
    }
    return false;
}

/// One atom of a pattern.
const Atom = struct {
    /// The number of pattern bytes the atom takes.
    len: usize,
    kind: Kind,

    const Kind = union(enum) {
        /// One byte, as written.
        literal: u8,
        /// `.`: any byte.
        any,
        /// A character class.
        class: Class,
    };

    const Class = struct {
        ranges: [32][2]u8 = @splat(.{ 0, 0 }),
        n: usize = 0,
        negated: bool = false,

        fn has(self: *const Class, byte: u8) bool {
            var found = false;
            for (self.ranges[0..self.n]) |r| {
                if (byte >= r[0] and byte <= r[1]) {
                    found = true;
                    break;
                }
            }
            return found != self.negated;
        }
    };
};

fn parseAtom(pattern: []const u8, pi: usize) ?Atom {
    if (pi >= pattern.len) return null;
    const ch = pattern[pi];
    switch (ch) {
        '.' => return .{ .len = 1, .kind = .any },
        '[' => return parseClass(pattern, pi),
        '\\' => {
            if (pi + 1 >= pattern.len) return null; // `\ at end of pattern`: does not compile
            return .{ .len = 2, .kind = escapeKind(pattern[pi + 1]) };
        },
        else => return .{ .len = 1, .kind = .{ .literal = ch } },
    }
}

fn escapeKind(byte: u8) Atom.Kind {
    return switch (byte) {
        'd' => .{ .class = digits() },
        'D' => .{ .class = negateOf(digits()) },
        'w' => .{ .class = words() },
        'W' => .{ .class = negateOf(words()) },
        's' => .{ .class = spaces() },
        'S' => .{ .class = negateOf(spaces()) },
        'n' => .{ .literal = '\n' },
        'r' => .{ .literal = '\r' },
        't' => .{ .literal = '\t' },
        else => .{ .literal = byte },
    };
}

fn digits() Atom.Class {
    var c = Atom.Class{};
    c.ranges[0] = .{ '0', '9' };
    c.n = 1;
    return c;
}

fn words() Atom.Class {
    var c = Atom.Class{};
    c.ranges[0] = .{ '0', '9' };
    c.ranges[1] = .{ 'A', 'Z' };
    c.ranges[2] = .{ '_', '_' };
    c.ranges[3] = .{ 'a', 'z' };
    c.n = 4;
    return c;
}

fn spaces() Atom.Class {
    var c = Atom.Class{};
    c.ranges[0] = .{ '\t', '\r' };
    c.ranges[1] = .{ ' ', ' ' };
    c.n = 2;
    return c;
}

fn negateOf(c0: Atom.Class) Atom.Class {
    var c = c0;
    c.negated = !c.negated;
    return c;
}

fn parseClass(pattern: []const u8, pi: usize) ?Atom {
    var i = pi + 1;
    var cls = Atom.Class{};
    if (i < pattern.len and pattern[i] == '^') {
        cls.negated = true;
        i += 1;
    }
    var first = true;
    while (i < pattern.len) {
        if (pattern[i] == ']' and !first) {
            i += 1;
            return .{ .len = i - pi, .kind = .{ .class = cls } };
        }
        first = false;
        var lo = pattern[i];
        var consumed: usize = 1;
        if (lo == '\\' and i + 1 < pattern.len) {
            switch (pattern[i + 1]) {
                'd', 'D', 'w', 'W', 's', 'S' => {
                    // An escape class inside a class contributes all its
                    // ranges.
                    const inner: Atom.Class = switch (pattern[i + 1]) {
                        'd' => digits(),
                        'w' => words(),
                        else => spaces(),
                    };
                    for (inner.ranges[0..inner.n]) |r| {
                        if (cls.n < cls.ranges.len) {
                            cls.ranges[cls.n] = r;
                            cls.n += 1;
                        }
                    }
                    i += 2;
                    continue;
                },
                'n' => {
                    lo = '\n';
                    consumed = 2;
                },
                'r' => {
                    lo = '\r';
                    consumed = 2;
                },
                't' => {
                    lo = '\t';
                    consumed = 2;
                },
                else => {
                    lo = pattern[i + 1];
                    consumed = 2;
                },
            }
        }
        i += consumed;
        var hi = lo;
        if (i + 1 < pattern.len and pattern[i] == '-' and pattern[i + 1] != ']') {
            hi = pattern[i + 1];
            i += 2;
        }
        if (cls.n >= cls.ranges.len) return null;
        cls.ranges[cls.n] = .{ @min(lo, hi), @max(lo, hi) };
        cls.n += 1;
    }
    return null; // unterminated class: the pattern does not compile
}

fn atomMatches(atom: Atom, byte: u8) bool {
    return switch (atom.kind) {
        .any => byte != '\n',
        .literal => |b| b == byte,
        .class => |c| c.has(byte),
    };
}

/// Match the rest of `pattern` from `pi` against `text` from `ti`.
fn matchHere(pattern: []const u8, pi: usize, text: []const u8, ti: usize) bool {
    if (pi >= pattern.len) return true;
    // `$` at the end of the alternative: the text has to end here.
    if (pattern[pi] == '$' and pi + 1 == pattern.len) return ti == text.len;
    // `^` in the middle of a pattern is an ordinary byte.
    const atom = parseAtom(pattern, pi) orelse return false;
    const after = pi + atom.len;
    const quant: ?u8 = if (after < pattern.len) switch (pattern[after]) {
        '*', '+', '?' => pattern[after],
        else => null,
    } else null;

    switch (quant orelse 0) {
        '*' => {
            // Greedy, then back off one byte at a time.
            var end = ti;
            while (end < text.len and atomMatches(atom, text[end])) end += 1;
            var t = end + 1;
            while (t > ti) {
                t -= 1;
                if (matchHere(pattern, after + 1, text, t)) return true;
            }
            return false;
        },
        '+' => {
            if (ti >= text.len or !atomMatches(atom, text[ti])) return false;
            var end = ti + 1;
            while (end < text.len and atomMatches(atom, text[end])) end += 1;
            var t = end + 1;
            while (t > ti) {
                t -= 1;
                if (matchHere(pattern, after + 1, text, t)) return true;
            }
            return false;
        },
        '?' => {
            if (matchHere(pattern, after + 1, text, ti)) return true;
            return ti < text.len and atomMatches(atom, text[ti]) and matchHere(pattern, after + 1, text, ti + 1);
        },
        else => {
            return ti < text.len and atomMatches(atom, text[ti]) and matchHere(pattern, after, text, ti + 1);
        },
    }
}

// ── tests ──

const testing = std.testing;

test "search_regex: literals, anchors and the dot" {
    try testing.expect(isMatch("2026-01", "2026-01-01T00:00:00Z aaa"));
    try testing.expect(!isMatch("2026-02", "2026-01-01T00:00:00Z aaa"));
    try testing.expect(isMatch("^2026-01", "2026-01-01T00:00:00Z aaa"));
    try testing.expect(!isMatch("^01", "2026-01-01T00:00:00Z aaa"));
    try testing.expect(isMatch("alpha$", "/work/alpha"));
    try testing.expect(!isMatch("alpha$", "/work/alpha/beta"));
    try testing.expect(isMatch("a.c", "abc"));
    try testing.expect(!isMatch("a.c", "ac"));
}

test "search_regex: classes, escapes and repetitions" {
    try testing.expect(isMatch("[0-9]+", "id 42"));
    try testing.expect(!isMatch("[0-9]+", "id none"));
    try testing.expect(isMatch("[^0-9]", "4a"));
    try testing.expect(isMatch("\\d\\d", "x42"));
    try testing.expect(isMatch("\\w+@\\w+", "me@host"));
    try testing.expect(isMatch("colou?r", "color"));
    try testing.expect(isMatch("colou?r", "colour"));
    try testing.expect(isMatch("ab*c", "ac"));
    try testing.expect(isMatch("ab*c", "abbbc"));
    try testing.expect(!isMatch("ab+c", "ac"));
    try testing.expect(isMatch("a\\.c", "a.c"));
    try testing.expect(!isMatch("a\\.c", "abc"));
}

test "search_regex: alternatives" {
    try testing.expect(isMatch("foo|bar", "a bar here"));
    try testing.expect(isMatch("^foo|^bar", "bar"));
    try testing.expect(!isMatch("^foo|^bar", "a bar"));
    try testing.expect(!isMatch("foo|bar", "baz"));
}

test "search_regex: a pattern that does not compile matches nothing" {
    try testing.expect(!isMatch("[unclosed", "anything"));
    try testing.expect(!isMatch("a\\", "a\\"));
    // `new RegExp` throws for the whole pattern, so a good alternative
    // beside a bad one keeps no session either.
    try testing.expect(!isMatch("foo|[bad", "foo"));
    try testing.expect(!isMatch("foo|bar\\", "foo"));
}
