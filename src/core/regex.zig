//! A small JavaScript-flavoured regular expression engine.
//!
//! The owner's `pi-blackhole` 0.5.3 package compiles a search term as a
//! JavaScript `RegExp` when the term carries an operator
//! (`src/core/search-entries.ts:63-105`), and falls back to an escaped
//! literal when the pattern does not compile. pz runs no JavaScript, so the
//! `recall` search matches its terms with this engine: the same syntax the
//! package accepts, the same `i` (case-insensitive) flag, and the same
//! fallback for a pattern that does not compile.
//!
//! The syntax is the part of JavaScript's regular expressions a search query
//! uses: literals, `.`, escapes (`\d \D \w \W \s \S \b \B` and the usual
//! character escapes), character classes with ranges and negation, groups
//! (`(...)`, `(?:...)`, `(?<name>...)`), alternation, the greedy and lazy
//! quantifiers (`*`, `+`, `?`, `{n}`, `{n,}`, `{n,m}`), and the anchors `^`
//! and `$`.
//!
//! Three deliberate limits, each documented where it matters:
//!
//! * Case folding is ASCII folding. JavaScript folds the whole Unicode
//!   simple-case set; a query that depends on that difference is not a
//!   parity case for this row.
//! * Offsets are byte offsets, where JavaScript counts UTF-16 code units.
//!   A snippet window around a match in a line of non-ASCII text therefore
//!   counts bytes, not code units.
//! * A pattern that backtracks forever (a nested quantifier over an empty
//!   match) gives up after `max_steps` steps instead of hanging the run.
const std = @import("std");

const Allocator = std.mem.Allocator;

/// The errors a pattern can fail with. `InvalidPattern` is what makes the
/// package's `safeRegex` fall back to the escaped literal
/// (`src/core/search-entries.ts:67-72`).
pub const Error = error{ InvalidPattern, OutOfMemory };

/// A match: the byte range it covers.
pub const Match = struct {
    start: usize,
    end: usize,
};

/// The number of steps one search may take. A pattern that backtracks
/// forever gives up instead of hanging the run.
pub const max_steps: usize = 200_000;

/// A compiled pattern.
pub const Pattern = struct {
    prog: []Inst,
    alloc: Allocator,
    ignore_case: bool,
    /// The arena the character classes live in. The pattern owns it.
    arena: std.heap.ArenaAllocator,

    pub fn deinit(self: *Pattern) void {
        self.alloc.free(self.prog);
        self.arena.deinit();
        self.* = undefined;
    }

    /// The first match at or after `from`, the way `RegExp.prototype.exec`
    /// finds one.
    pub fn findFrom(self: *const Pattern, haystack: []const u8, from: usize) ?Match {
        var budget: usize = max_steps;
        var start = from;
        while (start <= haystack.len) {
            if (budget == 0) return null;
            if (self.matchAt(haystack, start, &budget)) |m| return m;
            start += 1;
        }
        return null;
    }

    pub fn find(self: *const Pattern, haystack: []const u8) ?Match {
        return self.findFrom(haystack, 0);
    }

    /// True when the pattern matches anywhere in the haystack.
    pub fn matches(self: *const Pattern, haystack: []const u8) bool {
        return self.find(haystack) != null;
    }

    /// The number of non-overlapping matches, the way `String.match(/g)`
    /// counts them.
    pub fn count(self: *const Pattern, haystack: []const u8) usize {
        var hits: usize = 0;
        var pos: usize = 0;
        while (pos <= haystack.len) {
            const m = self.findFrom(haystack, pos) orelse break;
            hits += 1;
            pos = if (m.end > m.start) m.end else m.start + 1;
        }
        return hits;
    }

    fn matchAt(self: *const Pattern, haystack: []const u8, start: usize, budget: *usize) ?Match {
        var stack: std.ArrayList(Frame) = .empty;
        defer stack.deinit(self.alloc);
        var pc: usize = 0;
        var sp: usize = start;
        while (true) {
            if (budget.* == 0) return null;
            budget.* -= 1;
            const inst = self.prog[pc];
            var advance = false;
            switch (inst) {
                .char => |c| {
                    if (sp < haystack.len and charEq(self.ignore_case, haystack[sp], c)) {
                        pc += 1;
                        sp += 1;
                        advance = true;
                    }
                },
                .any => {
                    if (sp < haystack.len and !isLineTerminator(haystack, sp)) {
                        sp += utf8Len(haystack[sp]);
                        pc += 1;
                        advance = true;
                    }
                },
                .class => |class| {
                    if (sp < haystack.len and classMatches(class, haystack[sp], self.ignore_case)) {
                        sp += 1;
                        pc += 1;
                        advance = true;
                    }
                },
                .split => |s| {
                    stack.append(self.alloc, .{ .pc = s.y, .sp = sp }) catch return null;
                    pc = s.x;
                    advance = true;
                },
                .jmp => |target| {
                    pc = target;
                    advance = true;
                },
                .assert_start => {
                    if (sp == 0) {
                        pc += 1;
                        advance = true;
                    }
                },
                .assert_end => {
                    if (sp == haystack.len) {
                        pc += 1;
                        advance = true;
                    }
                },
                .word_boundary => |wanted| {
                    if (isWordBoundary(haystack, sp) == wanted) {
                        pc += 1;
                        advance = true;
                    }
                },
                .match => return .{ .start = start, .end = sp },
            }
            if (advance) continue;
            if (stack.pop()) |frame| {
                pc = frame.pc;
                sp = frame.sp;
                continue;
            }
            return null;
        }
    }
};

const Frame = struct { pc: usize, sp: usize };

/// One instruction of the compiled program.
const Inst = union(enum) {
    char: u8,
    any: void,
    class: Class,
    split: struct { x: usize, y: usize },
    jmp: usize,
    assert_start: void,
    assert_end: void,
    word_boundary: bool,
    match: void,
};

/// A character class: byte ranges, and whether the class is negated.
const Class = struct {
    negated: bool,
    ranges: []const Range,
};

const Range = struct { lo: u8, hi: u8 };

fn charEq(ignore_case: bool, a: u8, b: u8) bool {
    if (a == b) return true;
    if (!ignore_case) return false;
    return fold(a) == fold(b);
}

/// ASCII case folding: JavaScript folds the whole Unicode set, this folds the
/// ASCII letters.
fn fold(c: u8) u8 {
    return if (c >= 'A' and c <= 'Z') c + ('a' - 'A') else c;
}

fn isWordChar(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '_';
}

fn isWordBoundary(haystack: []const u8, pos: usize) bool {
    const before = if (pos > 0) isWordChar(haystack[pos - 1]) else false;
    const after = if (pos < haystack.len) isWordChar(haystack[pos]) else false;
    return before != after;
}

/// A JavaScript `.` does not match a line terminator: LF, CR, U+2028, U+2029.
fn isLineTerminator(haystack: []const u8, pos: usize) bool {
    const c = haystack[pos];
    if (c == '\n' or c == '\r') return true;
    if (c == 0xE2 and pos + 2 < haystack.len and haystack[pos + 1] == 0x80) {
        return haystack[pos + 2] == 0xA8 or haystack[pos + 2] == 0xA9;
    }
    return false;
}

/// The length of the UTF-8 sequence a lead byte starts.
fn utf8Len(lead: u8) usize {
    if (lead < 0x80) return 1;
    if (lead >= 0xF0) return 4;
    if (lead >= 0xE0) return 3;
    if (lead >= 0xC0) return 2;
    return 1;
}

fn classMatches(class: Class, c: u8, ignore_case: bool) bool {
    const inside = classContains(class, c) or (ignore_case and classContains(class, fold(c)));
    return if (class.negated) !inside else inside;
}

fn classContains(class: Class, c: u8) bool {
    for (class.ranges) |range| {
        if (c >= range.lo and c <= range.hi) return true;
    }
    return false;
}

// ---------------------------------------------------------------------------
// Parsing.
// ---------------------------------------------------------------------------

const Node = union(enum) {
    empty: void,
    literal: []const u8,
    any: void,
    class: Class,
    concat: []const *Node,
    alt: []const *Node,
    repeat: Repeat,
    group: *Node,
    start_anchor: void,
    end_anchor: void,
    word_boundary: bool,
};

const Repeat = struct {
    node: *Node,
    min: u32,
    max: ?u32,
    greedy: bool,
};

const Parser = struct {
    src: []const u8,
    pos: usize = 0,
    arena: *std.heap.ArenaAllocator,
    ignore_case: bool,

    fn node(self: *Parser, value: Node) Error!*Node {
        const ptr = try self.arena.allocator().create(Node);
        ptr.* = value;
        return ptr;
    }

    fn peek(self: *Parser) ?u8 {
        if (self.pos >= self.src.len) return null;
        return self.src[self.pos];
    }

    fn parseAlt(self: *Parser) Error!*Node {
        var branches: std.ArrayList(*Node) = .empty;
        const alloc = self.arena.allocator();
        try branches.append(alloc, try self.parseConcat());
        while (self.peek() == '|') {
            self.pos += 1;
            try branches.append(alloc, try self.parseConcat());
        }
        if (branches.items.len == 1) return branches.items[0];
        return self.node(.{ .alt = try branches.toOwnedSlice(alloc) });
    }

    fn parseConcat(self: *Parser) Error!*Node {
        var items: std.ArrayList(*Node) = .empty;
        const alloc = self.arena.allocator();
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (c == '|' or c == ')') break;
            // JavaScript refuses a quantifier that has nothing to repeat
            // (`new RegExp("*a")` throws).
            if (items.items.len == 0) {
                if (c == '*' or c == '+' or c == '?') return error.InvalidPattern;
                if (c == '{') {
                    const saved = self.pos;
                    const parsed = try self.parseBraces();
                    self.pos = saved;
                    if (parsed != null) return error.InvalidPattern;
                }
            }
            const atom = try self.parseAtom();
            try items.append(alloc, try self.parseQuantifier(atom));
        }
        if (items.items.len == 0) return self.node(.{ .empty = {} });
        if (items.items.len == 1) return items.items[0];
        return self.node(.{ .concat = try items.toOwnedSlice(alloc) });
    }

    fn parseAtom(self: *Parser) Error!*Node {
        const c = self.src[self.pos];
        switch (c) {
            '(' => return self.parseGroup(),
            '[' => return self.parseClass(),
            '.' => {
                self.pos += 1;
                return self.node(.{ .any = {} });
            },
            '^' => {
                self.pos += 1;
                return self.node(.{ .start_anchor = {} });
            },
            '$' => {
                self.pos += 1;
                return self.node(.{ .end_anchor = {} });
            },
            '\\' => return self.parseEscapeNode(),
            else => {
                const len = utf8Len(c);
                const end = @min(self.src.len, self.pos + len);
                const text = self.src[self.pos..end];
                self.pos = end;
                return self.node(.{ .literal = text });
            },
        }
    }

    fn parseGroup(self: *Parser) Error!*Node {
        self.pos += 1; // '('
        if (self.peek() == '?') {
            self.pos += 1;
            const kind = self.peek() orelse return error.InvalidPattern;
            switch (kind) {
                ':' => {
                    self.pos += 1;
                },
                '<' => {
                    // A named group: `(?<name>...)`.
                    self.pos += 1;
                    while (self.pos < self.src.len and self.src[self.pos] != '>') self.pos += 1;
                    if (self.pos >= self.src.len) return error.InvalidPattern;
                    self.pos += 1;
                },
                else => return error.InvalidPattern,
            }
        }
        const inner = try self.parseAlt();
        if (self.peek() != ')') return error.InvalidPattern;
        self.pos += 1;
        return self.node(.{ .group = inner });
    }

    /// `first` says the atom is the first of its branch: JavaScript refuses a
    /// quantifier that has nothing to repeat (`new RegExp("*a")` throws).
    fn parseQuantifier(self: *Parser, atom: *Node) Error!*Node {
        const c = self.peek() orelse return atom;
        var min: u32 = 0;
        var max: ?u32 = null;
        switch (c) {
            '*' => {
                self.pos += 1;
            },
            '+' => {
                self.pos += 1;
                min = 1;
            },
            '?' => {
                self.pos += 1;
                max = 1;
            },
            '{' => {
                const parsed = (try self.parseBraces()) orelse return atom;
                min = parsed.min;
                max = parsed.max;
            },
            else => return atom,
        }
        var greedy = true;
        if (self.peek() == '?') {
            self.pos += 1;
            greedy = false;
        }
        // A quantifier may not follow an anchor.
        switch (atom.*) {
            .start_anchor, .end_anchor => return error.InvalidPattern,
            else => {},
        }
        return self.node(.{ .repeat = .{ .node = atom, .min = min, .max = max, .greedy = greedy } });
    }

    /// `{n}`, `{n,}` or `{n,m}`. Null when the braces are not a quantifier:
    /// JavaScript then reads the `{` as a literal.
    fn parseBraces(self: *Parser) Error!?struct { min: u32, max: ?u32 } {
        const start = self.pos;
        self.pos += 1; // '{'
        var min: u32 = 0;
        var digits: usize = 0;
        while (self.pos < self.src.len and std.ascii.isDigit(self.src[self.pos])) : (self.pos += 1) {
            min = min * 10 + (self.src[self.pos] - '0');
            digits += 1;
        }
        if (digits == 0) {
            self.pos = start;
            return null;
        }
        var max: ?u32 = min;
        if (self.peek() == ',') {
            self.pos += 1;
            var max_digits: usize = 0;
            var value: u32 = 0;
            while (self.pos < self.src.len and std.ascii.isDigit(self.src[self.pos])) : (self.pos += 1) {
                value = value * 10 + (self.src[self.pos] - '0');
                max_digits += 1;
            }
            max = if (max_digits == 0) null else value;
        }
        if (self.peek() != '}') {
            self.pos = start;
            return null;
        }
        self.pos += 1;
        if (max) |m| {
            if (m < min) return error.InvalidPattern;
        }
        return .{ .min = min, .max = max };
    }

    /// An escape outside a character class.
    fn parseEscapeNode(self: *Parser) Error!*Node {
        self.pos += 1; // '\'
        const c = self.peek() orelse return error.InvalidPattern;
        self.pos += 1;
        switch (c) {
            'b' => return self.node(.{ .word_boundary = true }),
            'B' => return self.node(.{ .word_boundary = false }),
            'd' => return self.node(.{ .class = digit_class }),
            'D' => return self.node(.{ .class = negated_digit_class }),
            'w' => return self.node(.{ .class = word_class }),
            'W' => return self.node(.{ .class = negated_word_class }),
            's' => return self.node(.{ .class = space_class }),
            'S' => return self.node(.{ .class = negated_space_class }),
            'n' => return self.node(.{ .literal = try self.literalBytes('\n') }),
            'r' => return self.node(.{ .literal = try self.literalBytes('\r') }),
            't' => return self.node(.{ .literal = try self.literalBytes('\t') }),
            'f' => return self.node(.{ .literal = try self.literalBytes(0x0C) }),
            'v' => return self.node(.{ .literal = try self.literalBytes(0x0B) }),
            '0' => return self.node(.{ .literal = try self.literalBytes(0) }),
            'x' => {
                const value = try self.parseHex(2);
                return self.node(.{ .literal = try self.literalBytes(@intCast(value & 0xFF)) });
            },
            'u' => {
                const value = try self.parseHex(4);
                return self.node(.{ .literal = try self.literalBytes(@intCast(value & 0xFF)) });
            },
            else => {
                if (std.ascii.isAlphanumeric(c)) return error.InvalidPattern;
                return self.node(.{ .literal = try self.literalBytes(c) });
            },
        }
    }

    fn parseHex(self: *Parser, count: usize) Error!u32 {
        var value: u32 = 0;
        var i: usize = 0;
        while (i < count) : (i += 1) {
            const c = self.peek() orelse return error.InvalidPattern;
            const digit = std.fmt.charToDigit(c, 16) catch return error.InvalidPattern;
            value = value * 16 + digit;
            self.pos += 1;
        }
        return value;
    }

    fn literalBytes(self: *Parser, c: u8) Error![]const u8 {
        const alloc = self.arena.allocator();
        const out = try alloc.alloc(u8, 1);
        out[0] = c;
        return out;
    }

    fn parseClass(self: *Parser) Error!*Node {
        self.pos += 1; // '['
        var negated = false;
        if (self.peek() == '^') {
            negated = true;
            self.pos += 1;
        }
        var ranges: std.ArrayList(Range) = .empty;
        const alloc = self.arena.allocator();
        var first = true;
        while (true) {
            const c = self.peek() orelse return error.InvalidPattern;
            if (c == ']' and !first) break;
            first = false;
            var lo: u8 = undefined;
            if (c == '\\') {
                self.pos += 1;
                const esc = self.peek() orelse return error.InvalidPattern;
                self.pos += 1;
                switch (esc) {
                    'd' => {
                        try ranges.append(alloc, .{ .lo = '0', .hi = '9' });
                        continue;
                    },
                    'D' => {
                        try ranges.append(alloc, .{ .lo = 0, .hi = '0' - 1 });
                        try ranges.append(alloc, .{ .lo = '9' + 1, .hi = 255 });
                        continue;
                    },
                    'w' => {
                        try ranges.append(alloc, .{ .lo = '0', .hi = '9' });
                        try ranges.append(alloc, .{ .lo = 'A', .hi = 'Z' });
                        try ranges.append(alloc, .{ .lo = '_', .hi = '_' });
                        try ranges.append(alloc, .{ .lo = 'a', .hi = 'z' });
                        continue;
                    },
                    'W' => {
                        try ranges.append(alloc, .{ .lo = 0, .hi = '0' - 1 });
                        try ranges.append(alloc, .{ .lo = '9' + 1, .hi = 'A' - 1 });
                        try ranges.append(alloc, .{ .lo = 'Z' + 1, .hi = '_' - 1 });
                        try ranges.append(alloc, .{ .lo = '`', .hi = '`' });
                        try ranges.append(alloc, .{ .lo = 'z' + 1, .hi = 255 });
                        continue;
                    },
                    's' => {
                        try ranges.append(alloc, .{ .lo = '\t', .hi = '\r' });
                        try ranges.append(alloc, .{ .lo = ' ', .hi = ' ' });
                        continue;
                    },
                    'S' => {
                        try ranges.append(alloc, .{ .lo = 0, .hi = 8 });
                        try ranges.append(alloc, .{ .lo = 14, .hi = 31 });
                        try ranges.append(alloc, .{ .lo = '!', .hi = 255 });
                        continue;
                    },
                    'n' => lo = '\n',
                    'r' => lo = '\r',
                    't' => lo = '\t',
                    'f' => lo = 0x0C,
                    'v' => lo = 0x0B,
                    'b' => lo = 0x08,
                    '0' => lo = 0,
                    'x' => {
                        const value = try self.parseHex(2);
                        lo = @intCast(value & 0xFF);
                    },
                    'u' => {
                        const value = try self.parseHex(4);
                        lo = @intCast(value & 0xFF);
                    },
                    else => {
                        if (std.ascii.isAlphanumeric(esc)) return error.InvalidPattern;
                        lo = esc;
                    },
                }
            } else {
                const len = utf8Len(c);
                if (len > 1) return error.InvalidPattern;
                lo = c;
                self.pos += 1;
            }
            // A range: `a-z`.
            if (self.peek() == '-' and self.pos + 1 < self.src.len and self.src[self.pos + 1] != ']') {
                self.pos += 1;
                const hi_c = self.src[self.pos];
                if (hi_c == '\\') return error.InvalidPattern;
                const hi_len = utf8Len(hi_c);
                if (hi_len > 1) return error.InvalidPattern;
                self.pos += 1;
                if (hi_c < lo) return error.InvalidPattern;
                try ranges.append(alloc, .{ .lo = lo, .hi = hi_c });
                continue;
            }
            try ranges.append(alloc, .{ .lo = lo, .hi = lo });
        }
        self.pos += 1; // ']'
        return self.node(.{ .class = .{
            .negated = negated,
            .ranges = try ranges.toOwnedSlice(alloc),
        } });
    }
};

const digit_class: Class = .{ .negated = false, .ranges = &.{.{ .lo = '0', .hi = '9' }} };
const negated_digit_class: Class = .{
    .negated = false,
    .ranges = &.{ .{ .lo = 0, .hi = '0' - 1 }, .{ .lo = '9' + 1, .hi = 255 } },
};
const word_class: Class = .{
    .negated = false,
    .ranges = &.{
        .{ .lo = '0', .hi = '9' },
        .{ .lo = 'A', .hi = 'Z' },
        .{ .lo = '_', .hi = '_' },
        .{ .lo = 'a', .hi = 'z' },
    },
};
const negated_word_class: Class = .{
    .negated = false,
    .ranges = &.{
        .{ .lo = 0, .hi = '0' - 1 },
        .{ .lo = '9' + 1, .hi = 'A' - 1 },
        .{ .lo = 'Z' + 1, .hi = '_' - 1 },
        .{ .lo = '`', .hi = '`' },
        .{ .lo = 'z' + 1, .hi = 255 },
    },
};
const space_class: Class = .{
    .negated = false,
    .ranges = &.{ .{ .lo = '\t', .hi = '\r' }, .{ .lo = ' ', .hi = ' ' } },
};
const negated_space_class: Class = .{
    .negated = false,
    .ranges = &.{ .{ .lo = 0, .hi = 8 }, .{ .lo = 14, .hi = 31 }, .{ .lo = '!', .hi = 255 } },
};

// ---------------------------------------------------------------------------
// Emitting.
// ---------------------------------------------------------------------------

const Emitter = struct {
    prog: std.ArrayList(Inst) = .empty,
    alloc: Allocator,

    fn emit(self: *Emitter, inst: Inst) Error!usize {
        const pc = self.prog.items.len;
        try self.prog.append(self.alloc, inst);
        return pc;
    }

    fn here(self: *Emitter) usize {
        return self.prog.items.len;
    }
};

fn emitNode(em: *Emitter, node: *const Node) Error!void {
    switch (node.*) {
        .empty => {},
        .literal => |text| {
            for (text) |c| {
                _ = try em.emit(.{ .char = c });
            }
        },
        .any => {
            _ = try em.emit(.{ .any = {} });
        },
        .class => |class| {
            _ = try em.emit(.{ .class = class });
        },
        .concat => |items| {
            for (items) |item| try emitNode(em, item);
        },
        .alt => |branches| {
            // One split per branch; every branch but the last jumps to the end
            // of the alternation.
            var jumps: std.ArrayList(usize) = .empty;
            defer jumps.deinit(em.alloc);
            for (branches, 0..) |branch, i| {
                const is_last = i + 1 == branches.len;
                if (is_last) {
                    try emitNode(em, branch);
                    continue;
                }
                const split_pc = try em.emit(.{ .split = .{ .x = 0, .y = 0 } });
                const body = em.here();
                try emitNode(em, branch);
                const jump_pc = try em.emit(.{ .jmp = 0 });
                try jumps.append(em.alloc, jump_pc);
                const next = em.here();
                em.prog.items[split_pc] = .{ .split = .{ .x = body, .y = next } };
            }
            const end = em.here();
            for (jumps.items) |jump_pc| {
                em.prog.items[jump_pc] = .{ .jmp = end };
            }
        },
        .group => |inner| try emitNode(em, inner),
        .start_anchor => {
            _ = try em.emit(.{ .assert_start = {} });
        },
        .end_anchor => {
            _ = try em.emit(.{ .assert_end = {} });
        },
        .word_boundary => |wanted| {
            _ = try em.emit(.{ .word_boundary = wanted });
        },
        .repeat => |repeat| try emitRepeat(em, repeat),
    }
}

fn emitRepeat(em: *Emitter, repeat: Repeat) Error!void {
    var i: u32 = 0;
    while (i < repeat.min) : (i += 1) try emitNode(em, repeat.node);
    const max = repeat.max orelse {
        // Unbounded: the loop's split, its body, and the jump back.
        const split_pc = try em.emit(.{ .split = .{ .x = 0, .y = 0 } });
        const body = em.here();
        try emitNode(em, repeat.node);
        const jump_pc = try em.emit(.{ .jmp = 0 });
        const end = em.here();
        em.prog.items[split_pc] = if (repeat.greedy)
            .{ .split = .{ .x = body, .y = end } }
        else
            .{ .split = .{ .x = end, .y = body } };
        em.prog.items[jump_pc] = .{ .jmp = split_pc };
        return;
    };
    if (max <= repeat.min) return;
    // Bounded: one optional iteration per remaining repetition, each with its
    // own split, all of them jumping to the same end.
    var splits: std.ArrayList(usize) = .empty;
    defer splits.deinit(em.alloc);
    var count: u32 = repeat.min;
    while (count < max) : (count += 1) {
        const split_pc = try em.emit(.{ .split = .{ .x = 0, .y = 0 } });
        try splits.append(em.alloc, split_pc);
        const body = em.here();
        try emitNode(em, repeat.node);
        em.prog.items[split_pc] = if (repeat.greedy)
            .{ .split = .{ .x = body, .y = 0 } }
        else
            .{ .split = .{ .x = 0, .y = body } };
    }
    const end = em.here();
    for (splits.items) |split_pc| {
        switch (em.prog.items[split_pc]) {
            .split => |s| {
                em.prog.items[split_pc] = if (repeat.greedy)
                    .{ .split = .{ .x = s.x, .y = end } }
                else
                    .{ .split = .{ .x = end, .y = s.y } };
            },
            else => {},
        }
    }
}

// ---------------------------------------------------------------------------
// The entry point.
// ---------------------------------------------------------------------------

/// Compile a pattern. `ignore_case` is the package's `i` flag
/// (`src/core/search-entries.ts:67`, `:71`, `:74`).
pub fn compile(alloc: Allocator, source: []const u8, ignore_case: bool) Error!Pattern {
    var arena = std.heap.ArenaAllocator.init(alloc);
    errdefer arena.deinit();
    var parser: Parser = .{
        .src = source,
        .arena = &arena,
        .ignore_case = ignore_case,
    };
    const root = try parser.parseAlt();
    if (parser.pos != source.len) return error.InvalidPattern;

    var em: Emitter = .{ .alloc = alloc };
    errdefer em.prog.deinit(alloc);
    try emitNode(&em, root);
    _ = try em.emit(.{ .match = {} });
    return .{
        .prog = try em.prog.toOwnedSlice(alloc),
        .alloc = alloc,
        .ignore_case = ignore_case,
        .arena = arena,
    };
}
