//! `String.prototype.localeCompare` the way Pi runs it, for the strings pz
//! sorts like Pi: model ids and provider names.
//!
//! Pi sorts `--list-models` (`cli/list-models.js`), the model selector
//! (`model-selector.js`) and the Hub extension's models (`catalog.ts`
//! `buildModels`) with `localeCompare`, under Node's ICU collation for the
//! default `en-US` locale. For ASCII that collation is a primary order that
//! ignores case and keeps punctuation (whitespace, punctuation, symbols,
//! currency, digits, letters); among strings equal at that level the first
//! difference in case decides, lowercase first. Characters are compared one by
//! one, so `x10` sorts before `x9`.
//!
//! Checked against Pi's own `--list-models` order of the owner's Hub
//! catalog (2711 ids, Node 25.9 / ICU 78.2): identical. A byte above 0x7f has
//! no ICU weight here; it sorts after every ASCII letter, by value.
const std = @import("std");

/// Printable ASCII in ICU's primary order (Node 25.9, ICU 78.2, `en-US`), one
/// entry per primary weight: a letter stands for both of its cases.
const primary_order = " _-,;:!?.'\"()[]{}@*/\\&#%`^+<=>|~$0123456789abcdefghijklmnopqrstuvwxyz";

/// The primary weight of each ASCII byte; 0 marks a control character, which
/// the collation ignores.
const primary_weights: [128]u16 = blk: {
    var weights: [128]u16 = @splat(0);
    for (primary_order, 1..) |c, w| {
        weights[c] = @intCast(w);
        if (std.ascii.isLower(c)) weights[std.ascii.toUpper(c)] = @intCast(w);
    }
    break :blk weights;
};

fn ignorable(c: u8) bool {
    return c < 0x80 and primary_weights[c] == 0;
}

fn primary(c: u8) u16 {
    return if (c < 0x80) primary_weights[c] else 0x100 + @as(u16, c);
}

/// `a.localeCompare(b)` as Pi computes it, made total: two strings the
/// collation calls equal fall back to their bytes.
pub fn order(a: []const u8, b: []const u8) std.math.Order {
    var i: usize = 0;
    var j: usize = 0;
    while (true) {
        while (i < a.len and ignorable(a[i])) i += 1;
        while (j < b.len and ignorable(b[j])) j += 1;
        if (i == a.len or j == b.len) {
            if (i == a.len and j == b.len) break;
            return if (i == a.len) .lt else .gt;
        }
        const by_weight = std.math.order(primary(a[i]), primary(b[j]));
        if (by_weight != .eq) return by_weight;
        i += 1;
        j += 1;
    }
    // Equal ignoring case: the first difference in case decides, lowercase
    // first.
    i = 0;
    j = 0;
    while (true) {
        while (i < a.len and ignorable(a[i])) i += 1;
        while (j < b.len and ignorable(b[j])) j += 1;
        if (i == a.len or j == b.len) break;
        const a_upper = std.ascii.isUpper(a[i]);
        if (a_upper != std.ascii.isUpper(b[j])) return if (a_upper) .gt else .lt;
        i += 1;
        j += 1;
    }
    return std.mem.order(u8, a, b);
}

pub fn lessThan(a: []const u8, b: []const u8) bool {
    return order(a, b) == .lt;
}

test "locale order matches Node's localeCompare on ASCII" {
    // Each pair gives `a.localeCompare(b) === -1` and `b.localeCompare(a) === 1`
    // in Node 25.9 / ICU 78.2.
    const pairs = [_][2][]const u8{
        .{ "a", "A" },                 .{ "ab", "Ab" },          .{ "a-b", "ab" },
        .{ "aB", "Ab" },               .{ "a1", "A1x" },         .{ "abc", "ABD" },
        .{ "a b", "a-b" },             .{ "x10", "x9" },         .{ "a", "a-" },
        .{ "@cf/x", "~anthropic/y" },  .{ "~anthropic/y", "01-ai/z" },
        .{ "01-ai/z", "AiHub" },       .{ "my_lab", "my-lab" },  .{ "anthropic", "Groq" },
        .{ "deepseek-v4.1-flash", "MiniMax-M3.1-Flash" },
        .{ "@cf/meta/llama-3.1-70b-instruct", "@cf/meta/llama-3.1-8b-instruct" },
    };
    for (pairs) |pair| {
        try std.testing.expectEqual(std.math.Order.lt, order(pair[0], pair[1]));
        try std.testing.expectEqual(std.math.Order.gt, order(pair[1], pair[0]));
    }
    try std.testing.expectEqual(std.math.Order.eq, order("same", "same"));
}

test "locale order puts single characters in ICU's primary order" {
    for (primary_order[0 .. primary_order.len - 1], primary_order[1..]) |x, y| {
        try std.testing.expect(lessThan(&[_]u8{x}, &[_]u8{y}));
    }
}
