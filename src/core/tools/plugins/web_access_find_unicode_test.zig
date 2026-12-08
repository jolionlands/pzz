//! Row P23-C find, Unicode and overflow regressions, written before the port
//! handles them. `content-find.ts` normalizes with NFD, strips `\p{Diacritic}`
//! and `toLocaleLowerCase`, tokenizes on `\p{L}\p{N}`, and bounds output to
//! 20000 UTF-16 units. Expectations come from that file, not from the port.
const std = @import("std");
const find = @import("web_access_find.zig");

const alloc = std.testing.allocator;

test "P23C find unicode: case-insensitive folds non-ASCII letters" {
    var r = try find.findContent(alloc, "ÉCOLE et école", &.{"école"}, .case_insensitive);
    defer r.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), r.match_count);
}

test "P23C find unicode: fuzzy ignores diacritics" {
    var r = try find.findContent(alloc, "Un résumé court.", &.{"resume"}, .fuzzy);
    defer r.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), r.match_count);
}

test "P23C find unicode: a non-letter symbol is not part of a token" {
    // `→` is not `\p{L}\p{N}`, so "gamme" still matches "gamma" before it.
    var r = try find.findContent(alloc, "gamma→delta", &.{"gamme"}, .fuzzy);
    defer r.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), r.match_count);
}

fn overflowText() ![]u8 {
    var t: std.ArrayList(u8) = .empty;
    errdefer t.deinit(alloc);
    // `content-find.ts` ends by widening to every occurrence when that fits the
    // cap, so a count notice needs occurrences whose bare snippets overflow it.
    for (0..2000) |_| {
        try t.appendSlice(alloc, "needle ");
        try t.appendNTimes(alloc, 'x', 30);
        try t.append(alloc, ' ');
    }
    return t.toOwnedSlice(alloc);
}

test "P23C find overflow: bounded output keeps legend, count notice and the cap" {
    const text = try overflowText();
    defer alloc.free(text);
    var r = try find.findContent(alloc, text, &.{"needle"}, .exact);
    defer r.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2000), r.match_count);
    try std.testing.expect(r.text.len <= 20_000);
    try std.testing.expect(std.mem.indexOf(u8, r.text, "\n\nQueries: Q1 = \"needle\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.text, " Q1 ×") != null);
    var buf: [48]u8 = undefined;
    const notice = try std.fmt.bufPrint(&buf, " of {d} matches.", .{r.match_count});
    try std.testing.expect(r.returned_matches < r.match_count);
    try std.testing.expect(std.mem.endsWith(u8, r.text, notice));
}

test "P23C find overflow: sparse occurrences all return in bounded form, with no count notice" {
    var t: std.ArrayList(u8) = .empty;
    defer t.deinit(alloc);
    for (0..100) |_| {
        try t.appendSlice(alloc, "needle ");
        try t.appendNTimes(alloc, 'x', 900);
        try t.append(alloc, ' ');
    }
    var r = try find.findContent(alloc, t.items, &.{"needle"}, .exact);
    defer r.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 100), r.returned_matches);
    try std.testing.expect(r.text.len <= 20_000);
    try std.testing.expect(std.mem.indexOf(u8, r.text, "\n\nQueries: Q1 = \"needle\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.text, "Showing") == null);
}

test "P23C find overflow: metadata alone over the cap is refused" {
    const text = try overflowText();
    defer alloc.free(text);
    // One query of 21000 characters that does occur in the text: the legend
    // alone passes the cap.
    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(alloc);
    try big.appendNTimes(alloc, 'q', 21_000);
    const hay = try std.mem.concat(alloc, u8, &.{ "start ", big.items, " end" });
    defer alloc.free(hay);
    var r = try find.findContent(alloc, hay, &.{big.items}, .exact);
    defer r.deinit(alloc);
    try std.testing.expect(std.mem.indexOf(u8, r.text, "Unable to format bounded excerpts") != null);
    try std.testing.expect(std.mem.endsWith(u8, r.text, "Showing 0 of 1 matches."));
}

test "P23C find unicode: the 400 context counts UTF-16 units, not bytes" {
    // 😀 is 2 UTF-16 units: 400 units of context are 200 emoji each side.
    var t: std.ArrayList(u8) = .empty;
    defer t.deinit(alloc);
    for (0..300) |_| try t.appendSlice(alloc, "😀");
    try t.appendSlice(alloc, "needle");
    for (0..300) |_| try t.appendSlice(alloc, "😀");
    var r = try find.findContent(alloc, t.items, &.{"needle"}, .exact);
    defer r.deinit(alloc);
    var want: std.ArrayList(u8) = .empty;
    defer want.deinit(alloc);
    try want.appendSlice(alloc, "Text matches (exact)\n\n1. \"needle\" ×1\n…");
    for (0..200) |_| try want.appendSlice(alloc, "😀");
    try want.appendSlice(alloc, "needle");
    for (0..200) |_| try want.appendSlice(alloc, "😀");
    try want.appendSlice(alloc, "…");
    try std.testing.expectEqualStrings(want.items, r.text);
}

test "P23C find overflow: a query whose excerpt cannot fit is named as omitted" {
    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(alloc);
    try big.appendNTimes(alloc, 'q', 19_000);
    var hay: std.ArrayList(u8) = .empty;
    defer hay.deinit(alloc);
    try hay.appendSlice(alloc, "needle ");
    try hay.appendNTimes(alloc, 'x', 1000);
    try hay.append(alloc, ' ');
    try hay.appendSlice(alloc, big.items);
    var r = try find.findContent(alloc, hay.items, &.{ "needle", big.items }, .exact);
    defer r.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), r.match_count);
    try std.testing.expectEqual(@as(usize, 1), r.returned_matches);
    try std.testing.expect(r.text.len <= 20_000);
    try std.testing.expect(std.mem.indexOf(u8, r.text, "\n\nQueries: Q1 = \"needle\", Q2 = \"qqq") != null);
    try std.testing.expect(std.mem.endsWith(u8, r.text, "\n\nNo representative excerpt: Q2.\n\nShowing 1 of 2 matches."));
}
