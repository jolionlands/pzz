//! The regex engine the `recall` search matches its terms with: the syntax
//! the owner's `pi-blackhole` 0.5.3 package hands to JavaScript's `RegExp`
//! (`src/core/search-entries.ts:63-105`), and the `i` flag it uses.
const std = @import("std");
const regex = @import("regex.zig");

fn compiled(source: []const u8) !regex.Pattern {
    return regex.compile(std.testing.allocator, source, true);
}

/// A pattern without the `i` flag.
fn sensitive(source: []const u8) !regex.Pattern {
    return regex.compile(std.testing.allocator, source, false);
}

test "P17 a literal term matches itself, case-insensitively" {
    var p = try compiled("needle");
    defer p.deinit();
    try std.testing.expect(p.matches("a needle in the haystack"));
    try std.testing.expect(p.matches("NEEDLE"));
    try std.testing.expect(!p.matches("needles are not a needle".ptr[0..0]));
    const m = p.find("a needle here").?;
    try std.testing.expectEqual(@as(usize, 2), m.start);
    try std.testing.expectEqual(@as(usize, 8), m.end);
}

test "P17 an alternation matches either side" {
    var p = try compiled("login|auth");
    defer p.deinit();
    try std.testing.expect(p.matches("the login page"));
    try std.testing.expect(p.matches("the AUTH page"));
    try std.testing.expect(!p.matches("the logout page"));
}

test "P17 a dot matches any character but not a line break" {
    var p = try compiled("Read.*auth");
    defer p.deinit();
    try std.testing.expect(p.matches("Read the auth file"));
    try std.testing.expect(!p.matches("Read\nauth"));
}

test "P17 a character class matches one of its characters" {
    var p = try sensitive("[a-z]+");
    defer p.deinit();
    try std.testing.expect(p.matches("abc"));
    try std.testing.expect(!p.matches("ABC"));
    var upper = try sensitive("[A-Z]+");
    defer upper.deinit();
    try std.testing.expect(upper.matches("ABC"));
    try std.testing.expect(!upper.matches("abc"));
    // The `i` flag folds the case of a class as well.
    var folded = try compiled("[a-z]+");
    defer folded.deinit();
    try std.testing.expect(folded.matches("ABC"));
}

test "P17 the count of a class is its range" {
    var p = try compiled("[0-9]");
    defer p.deinit();
    try std.testing.expectEqual(@as(usize, 3), p.count("a1b2c3"));
    try std.testing.expectEqual(@as(usize, 0), p.count("abc"));
}

test "P17 the predefined sets are digits, words and spaces" {
    var digits = try compiled("\\d+");
    defer digits.deinit();
    try std.testing.expect(digits.matches("42"));
    // The match is the digits, not the whole haystack.
    try std.testing.expect(digits.matches("4a"));
    var words = try compiled("\\w+");
    defer words.deinit();
    try std.testing.expect(words.matches("hello_world"));
    var spaces = try compiled("\\s");
    defer spaces.deinit();
    try std.testing.expect(spaces.matches("a b"));
}

test "P17 the anchors bind to the whole haystack" {
    var p = try compiled("^needle$");
    defer p.deinit();
    try std.testing.expect(p.matches("needle"));
    try std.testing.expect(!p.matches("a needle"));
}

test "P17 an escaped dot is a literal dot" {
    var p = try compiled("observer\\.ts");
    defer p.deinit();
    try std.testing.expect(p.matches("src/observer.ts"));
    try std.testing.expect(!p.matches("src/observerXts"));
}

test "P17 the quantifiers count" {
    var exact = try compiled("ab{2}");
    defer exact.deinit();
    try std.testing.expect(exact.matches("abb"));
    try std.testing.expect(!exact.matches("ab"));
    var at_least = try compiled("ab{2,}");
    defer at_least.deinit();
    try std.testing.expect(at_least.matches("abbbb"));
    var between = try compiled("ab{1,2}");
    defer between.deinit();
    try std.testing.expect(between.matches("ab"));
    try std.testing.expect(between.matches("abb"));
    // The match is the first two characters, not the whole haystack.
    try std.testing.expect(between.matches("abbb"));
    var exact_match = try sensitive("^ab{1,2}$");
    defer exact_match.deinit();
    try std.testing.expect(!exact_match.matches("abbb"));
}

test "P17 a lazy quantifier takes the shortest match" {
    var p = try compiled("<.+?>");
    defer p.deinit();
    const m = p.find("<a><b>").?;
    try std.testing.expectEqual(@as(usize, 3), m.end);
}

test "P17 a group and an alternation inside it match" {
    var p = try compiled("(?:foo|bar)baz");
    defer p.deinit();
    try std.testing.expect(p.matches("foobaz"));
    try std.testing.expect(p.matches("barbaz"));
    try std.testing.expect(!p.matches("bazbaz"));
}

test "P17 a pattern that does not compile is refused, never thrown" {
    try std.testing.expectError(error.InvalidPattern, regex.compile(std.testing.allocator, "a(", true));
    try std.testing.expectError(error.InvalidPattern, regex.compile(std.testing.allocator, "a[", true));
    try std.testing.expectError(error.InvalidPattern, regex.compile(std.testing.allocator, "*a", true));
    try std.testing.expectError(error.InvalidPattern, regex.compile(std.testing.allocator, "a{2,1}", true));
}

test "P17 a word boundary is where a word ends" {
    var p = try compiled("\\bcat\\b");
    defer p.deinit();
    try std.testing.expect(p.matches("a cat sat"));
    try std.testing.expect(!p.matches("concatenate"));
}
