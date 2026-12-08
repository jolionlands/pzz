//! Row P23-C group 1: `findText`/`findMode` of `get_search_content`, pinned to
//! `content-find.ts` of pi-web-access 0.33.0. The expected strings were worked
//! out by hand from that file (`formatRanges`), not produced by this port.
//! `web_access_find.zig` does not exist yet: the build failing on this import is
//! the RED.
const std = @import("std");
const find = @import("web_access_find.zig");

const alloc = std.testing.allocator;

test "P23C find: case-insensitive is the mode that finds both spellings" {
    // content-find.ts:157 heading, :208-216 one merged ±400 range, :219 counts.
    var r = try find.findContent(alloc, "Alpha beta gamma. Beta again.", &.{"beta"}, .case_insensitive);
    defer r.deinit(alloc);
    try std.testing.expectEqualStrings("Text matches (case-insensitive)\n\n1. \"beta\" ×2\nAlpha beta gamma. Beta again.", r.text);
    try std.testing.expectEqual(@as(usize, 2), r.match_count);
    try std.testing.expectEqual(@as(usize, 2), r.returned_matches);
}

test "P23C find: exact mode is case-sensitive" {
    var r = try find.findContent(alloc, "Alpha beta gamma. Beta again.", &.{"beta"}, .exact);
    defer r.deinit(alloc);
    try std.testing.expectEqualStrings("Text matches (exact)\n\n1. \"beta\" ×1\nAlpha beta gamma. Beta again.", r.text);
    try std.testing.expectEqual(@as(usize, 1), r.match_count);
}

test "P23C find: no match names the missing queries, with no excerpt" {
    // content-find.ts:158 and :164: heading with ": no matches", then the notice.
    var r = try find.findContent(alloc, "Alpha beta", &.{"zzz"}, .exact);
    defer r.deinit(alloc);
    try std.testing.expectEqualStrings("Text matches (exact): no matches\n\nNo matches: \"zzz\"", r.text);
    try std.testing.expectEqual(@as(usize, 0), r.match_count);
    try std.testing.expectEqual(@as(usize, 1), r.query_results.len);
    try std.testing.expectEqualStrings("zzz", r.query_results[0].query);
}

test "P23C find: a missing query is reported after the excerpts of the others" {
    var r = try find.findContent(alloc, "Alpha beta gamma. Beta again.", &.{ "beta", "zzz" }, .exact);
    defer r.deinit(alloc);
    try std.testing.expectEqualStrings("Text matches (exact)\n\n1. \"beta\" ×1\nAlpha beta gamma. Beta again.\n\nNo matches: \"zzz\"", r.text);
}

test "P23C find: queries are trimmed, blanks dropped, duplicates collapsed" {
    // content-find.ts:140: `new Set(queries.map(trim).filter(Boolean))`.
    var r = try find.findContent(alloc, "Alpha beta gamma. Beta again.", &.{ "beta", " beta ", "" }, .exact);
    defer r.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), r.query_results.len);
    try std.testing.expectEqual(@as(usize, 1), r.match_count);
}

test "P23C find: fuzzy tolerates one edit in a five-letter token" {
    // content-find.ts:65-87: tokens of >= 5 letters allow distance 1; the match
    // starts at the first matching token ("gamma", offset 11).
    var r = try find.findContent(alloc, "Alpha beta gamma.", &.{"gamme"}, .fuzzy);
    defer r.deinit(alloc);
    try std.testing.expectEqualStrings("Text matches (fuzzy)\n\n1. \"gamme\" ×1\nAlpha beta gamma.", r.text);
    try std.testing.expectEqual(@as(usize, 1), r.match_count);
}

test "P23C find: fuzzy allows no edit in a short token" {
    var r = try find.findContent(alloc, "Alpha beta gamma.", &.{"betu"}, .fuzzy);
    defer r.deinit(alloc);
    try std.testing.expectEqualStrings("Text matches (fuzzy): no matches\n\nNo matches: \"betu\"", r.text);
}

test "P23C find: a far match is cut with the ellipsis the package adds" {
    // content-find.ts:216-217: `…` when the range does not start at 0 or end at
    // the text's end; the context is 400 characters each side.
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    try text.appendNTimes(alloc, 'a', 1000);
    try text.appendSlice(alloc, " needle ");
    try text.appendNTimes(alloc, 'b', 1000);
    var r = try find.findContent(alloc, text.items, &.{"needle"}, .exact);
    defer r.deinit(alloc);
    try std.testing.expect(std.mem.startsWith(u8, r.text, "Text matches (exact)\n\n1. \"needle\" ×1\n…"));
    try std.testing.expect(std.mem.endsWith(u8, r.text, "…"));
    // Match at [1001,1007); range [601,1407): 399 a, " needle ", 399 b, plus
    // the two ellipses.
    const snippet = r.text["Text matches (exact)\n\n1. \"needle\" ×1\n".len..];
    try std.testing.expectEqual(@as(usize, 808), try std.unicode.utf8CountCodepoints(snippet));
}
