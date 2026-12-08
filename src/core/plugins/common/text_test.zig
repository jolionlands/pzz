const std = @import("std");
const text = @import("text.zig");
const a = std.testing.allocator;
const oh: @import("ohsnap") = .{};

test "P12 text UTF16 slicing and wire sanitization" {
    try std.testing.expectEqual(@as(usize, 4), try text.utf16Len("a😀b"));
    const cut = try text.sliceUnits(a, "a😀b", 2);
    defer a.free(cut);
    try std.testing.expectEqualStrings("a\xed\xa0\xbd", cut);
    const clean = try text.sanitize(a, cut);
    defer a.free(clean);
    try std.testing.expectEqualStrings("a", clean);
}

test "P12 text slice ranges retain the low surrogate at a negative boundary" {
    const slice = try text.sliceRange(a, "a😀b", -2, -1);
    defer a.free(slice);
    try std.testing.expectEqualStrings("\xed\xb8\x80", slice);
    const empty = try text.sliceRange(a, "a😀b", 3, 1);
    defer a.free(empty);
    try std.testing.expectEqualStrings("", empty);
}

test "P12 text whitespace is ECMAScript not ASCII" {
    const collapsed = try text.collapseWs(a, "\u{feff}a\u{2028}\u{a0}b\u{180e} \n");
    defer a.free(collapsed);
    try std.testing.expectEqualStrings(" a b\u{180e} ", collapsed);
    try std.testing.expectEqualStrings("  a", text.trimEnd("  a\u{3000}\r\n"));
}

test "P12 text component and form encoders differ and set preserves order" {
    const component = try text.encodeURIComponent(a, "a b~!'()*+/é");
    defer a.free(component);
    const encoded = try text.form(a, &.{ .{ .name = "q", .value = "old" }, .{ .name = "t", .value = "year" }, .{ .name = "q", .value = "a b~!'()*+/é" } });
    defer a.free(encoded);
    try oh.snap(@src(),
        \\[]const u8
        \\  "a%20b~!'()*%2B%2F%C3%A9"
    ).expectEqual(@as([]const u8, component));
    try std.testing.expectEqualStrings("q=a+b%7E%21%27%28%29*%2B%2F%C3%A9&t=year", encoded);
    try std.testing.expectError(error.UriMalformed, text.encodeURIComponent(a, "\xed\xa0\xbd"));
}

test "P12 text age uses floor and thirty day months" {
    const cases = [_]struct { delta: f64, expected: []const u8 }{
        .{ .delta = -0.5, .expected = "-1s ago" }, .{ .delta = 59, .expected = "59s ago" },
        .{ .delta = 60, .expected = "1m ago" }, .{ .delta = 3600, .expected = "1h ago" },
        .{ .delta = 172799, .expected = "47h ago" }, .{ .delta = 172800, .expected = "2d ago" },
        .{ .delta = 2592000, .expected = "1mo ago" }, .{ .delta = 31104000, .expected = "1y ago" },
    };
    for (cases) |c| {
        const age = try text.ageRelative(a, 1760000000000, 1760000000 - c.delta);
        defer a.free(age);
        try std.testing.expectEqualStrings(c.expected, age);
    }
}

test "P12 text HN entity cascade and Reddit paragraph collapse stay distinct" {
    const html = try text.stripHtml(a, "<P>A<br />B</P><p class='x'>C &amp;lt; &#X2f; &#39; &nbsp;<unclosed");
    defer a.free(html);
    const body = try text.commentBody(a, " \nA\n\n\n\nB\r\n\n\nC \u{3000}");
    defer a.free(body);
    try std.testing.expectEqualStrings("A\nBC < / &#39; &nbsp;<unclosed", html);
    try std.testing.expectEqualStrings("A\n\nB\r\n\nC", body);
}

fn allocationCase(alloc: std.mem.Allocator) !void {
    const html = try text.stripHtml(alloc, "<P>A<br\u{3000}/>B &amp;lt; &#X2F;");
    defer alloc.free(html);
    const cut = try text.preview(alloc, "😀 \u{feff}word\nnext");
    defer alloc.free(cut);
    const clean = try text.sanitize(alloc, "a\xed\xa0\xbd😀");
    defer alloc.free(clean);
    const body = try text.commentBody(alloc, "\n\n\nhello\n\n\nworld\n");
    defer alloc.free(body);
    const url = try text.form(alloc, &.{
        .{ .name = "q", .value = "one" }, .{ .name = "t", .value = "year" },
        .{ .name = "q", .value = "é😀 \xed\xa0\xbd" },
    });
    defer alloc.free(url);
}

test "P12 text allocation failures propagate without leaks" {
    try std.testing.checkAllAllocationFailures(a, allocationCase, .{});
}

test "P12 text malformed UTF8 fails and decoded strings have no raw body cap" {
    try std.testing.expectError(error.InvalidWtf8, text.encodeURIComponent(a, "\xc0\xaf"));
    try std.testing.expectError(error.InvalidWtf8, text.sliceUnits(a, "\xf4\x90\x80\x80", 3));
    const over = try a.alloc(u8, 8 * 1024 * 1024 + 1);
    defer a.free(over);
    @memset(over, 'x');
    const collapsed = try text.collapseWs(a, over);
    defer a.free(collapsed);
    try std.testing.expectEqualStrings(over, collapsed);
    var builder: text.FormBuilder = .{};
    defer builder.deinit(a);
    try builder.set(a, "\xed\xa0\xbd", "old");
    try builder.set(a, "�", "new");
    const encoded = try builder.finish(a);
    defer a.free(encoded);
    try std.testing.expectEqualStrings("%EF%BF%BD=new", encoded);
}

test "P12 text preview counts before surrogate sanitization" {
    var source: [303]u8 = undefined;
    @memset(source[0..299], 'a');
    @memcpy(source[299..], "😀");
    const raw = try text.preview(a, &source);
    defer a.free(raw);
    try std.testing.expectEqual(@as(usize, 301), try text.utf16Len(raw));
    const clean = try text.sanitize(a, raw);
    defer a.free(clean);
    try std.testing.expectEqualStrings("…", clean[299..]);
}
