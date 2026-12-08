//! The `write` presentation of the owner's `pi-spark` 0.23.1 package.
//!
//! The package replaces the `write` tool's renderer
//! (`.pi-ref/packages/pi-spark@0.23.1/src/features/write/index.ts:130-166`)
//! so that a long, streaming `write` call keeps its latest lines visible
//! instead of pinning the preview to the beginning:
//!
//!   * the content is normalized first: a carriage return goes and a tab
//!     becomes three spaces (`normalizeContent`, `:11-13`);
//!   * the trailing empty lines are dropped (`trimTrailingEmptyLines`,
//!     `:105-109`);
//!   * a collapsed call shows the last ten lines (`PREVIEW_LINES`, `:9`),
//!     and the count of the hidden lines is written above the preview
//!     (`renderOmission`, `:111-114`);
//!   * `ctrl+o` still expands the whole content.
//!
//! The module is pure: it computes the tail of the content and the text of
//! the omission line, and the tool view draws them.
const std = @import("std");

const Allocator = std.mem.Allocator;

/// The lines a collapsed `write` call shows (`PREVIEW_LINES`,
/// `src/features/write/index.ts:9`).
pub const preview_lines: usize = 10;

/// The content of a `write` call, normalized the way the package normalizes
/// it (`normalizeContent`, `src/features/write/index.ts:11-13`).
pub fn normalize(alloc: Allocator, content: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    for (content) |c| {
        switch (c) {
            '\r' => {},
            '\t' => try out.appendSlice(alloc, "   "),
            else => try out.append(alloc, c),
        }
    }
    return out.toOwnedSlice(alloc);
}

/// The content without its trailing empty lines (`trimTrailingEmptyLines`,
/// `src/features/write/index.ts:105-109`).
pub fn trimTrailingEmptyLines(content: []const u8) []const u8 {
    var end = content.len;
    while (end > 0 and content[end - 1] == '\n') end -= 1;
    return content[0..end];
}

/// The tail of the content: the last lines of a collapsed call, and the
/// count of the lines the call hides.
pub const Tail = struct {
    /// The byte offset of the first shown line.
    start: usize,
    /// The number of hidden lines.
    hidden: usize,
    /// The number of lines in all.
    total: usize,
};

/// The tail of the content (`formatWriteCall`,
/// `src/features/write/index.ts:116-131`).
pub fn tail(content: []const u8, expanded: bool) Tail {
    var total: usize = 1;
    for (content) |c| {
        if (c == '\n') total += 1;
    }
    if (expanded or total <= preview_lines) return .{ .start = 0, .hidden = 0, .total = total };
    // The first line of the tail: the line `total - preview_lines` lines in.
    var lines: usize = 1;
    var index: usize = 0;
    while (index < content.len) : (index += 1) {
        if (content[index] != '\n') continue;
        lines += 1;
        if (lines == total - preview_lines + 1) {
            index += 1;
            break;
        }
    }
    return .{ .start = index, .hidden = total - preview_lines, .total = total };
}

/// The omission line the package writes above the preview
/// (`renderOmission`, `src/features/write/index.ts:111-114`).
///
/// The package's line ends with the key hint and a closing bracket; the
/// caller writes them, because they carry the colours.
pub fn omissionText(buf: []u8, hidden: usize, total: usize) []const u8 {
    return std.fmt.bufPrint(buf, "... ({d} earlier lines, {d} total,", .{ hidden, total }) catch "...";
}

const testing = std.testing;

test "P18 spark write preview keeps the last lines of a streaming call" {
    const content = "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine\nten\neleven\ntwelve";
    const t = tail(content, false);
    try testing.expectEqual(@as(usize, 12), t.total);
    try testing.expectEqual(@as(usize, 2), t.hidden);
    // The tail starts at "three": the last ten lines of the twelve.
    try testing.expectEqualStrings("three\nfour\nfive\nsix\nseven\neight\nnine\nten\neleven\ntwelve", content[t.start..]);
    // An expanded call shows everything.
    const all = tail(content, true);
    try testing.expectEqual(@as(usize, 0), all.hidden);
    try testing.expectEqual(@as(usize, 0), all.start);
    // A short call shows all of its lines.
    const short = tail("one\ntwo\n", false);
    try testing.expectEqual(@as(usize, 0), short.hidden);
}

test "P18 spark write preview names the hidden lines the way the package does" {
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("... (3 earlier lines, 13 total,", omissionText(&buf, 3, 13));
}
test "P18 spark write preview drops the trailing empty lines" {
    try testing.expectEqualStrings("a", trimTrailingEmptyLines("a\n\n"));
    try testing.expectEqualStrings("a\n\nb", trimTrailingEmptyLines("a\n\nb\n"));
}

test "P18 spark write preview normalizes the content" {
    const normalized = try normalize(testing.allocator, "a\r\nb\tc\n");
    defer testing.allocator.free(normalized);
    try testing.expectEqualStrings("a\nb   c\n", normalized);
}
