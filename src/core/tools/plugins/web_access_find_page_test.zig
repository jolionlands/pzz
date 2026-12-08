//! Row P23-C: offset/limit pagination counts UTF-16 units for fetch, search
//! and research content, with the pinned out-of-range details (`index.ts:2956-3172`).
const std = @import("std");
const wa = @import("web_access.zig");
const h = @import("web_access_find_tool_test.zig");

const alloc = std.testing.allocator;

test "P23C page: fetch slices a surrogate pair by UTF-16 units" {
    var store = wa.Store.init(alloc);
    defer store.deinit();
    try h.keepFetched(&store, "f1", "https://f.test", "T", "a\xf0\x9f\x98\x80bcdef");
    const out = try h.call(&store, "{\"responseId\":\"f1\",\"urlIndex\":0,\"offset\":1,\"limit\":2}");
    defer out.deinit(alloc);
    try std.testing.expect(!out.is_err);
    try std.testing.expectEqualStrings(
        "# T\n\n\xf0\x9f\x98\x80\n\n---\nShowing chars 1-3 of 8. Use get_search_content({ responseId: \"f1\", urlIndex: 0, offset: 3, limit: 2 }) for the next slice.",
        out.text,
    );
    try std.testing.expectEqualStrings(
        "{\"url\":\"https://f.test\",\"title\":\"T\",\"contentLength\":8,\"offset\":1,\"limit\":2,\"returnedChars\":2,\"nextOffset\":3,\"truncated\":true}",
        out.details_json.?,
    );
}

test "P23C page: fetch offset past the UTF-16 length is out of range" {
    var store = wa.Store.init(alloc);
    defer store.deinit();
    try h.keepFetched(&store, "f1", "https://f.test", "T", "a\xf0\x9f\x98\x80bcdef");
    const out = try h.call(&store, "{\"responseId\":\"f1\",\"urlIndex\":0,\"offset\":9}");
    defer out.deinit(alloc);
    try std.testing.expect(out.is_err);
    try std.testing.expectEqualStrings(
        "Offset 9 is out of range for URL \"https://f.test\" in responseId \"f1\". Received offset 9; valid range is 0-8. Use an offset within that range.",
        out.text,
    );
    try std.testing.expectEqualStrings("{\"error\":\"Offset out of range\",\"offset\":9,\"contentLength\":8}", out.details_json.?);
}

test "P23C page: search slices a surrogate pair by UTF-16 units" {
    var store = wa.Store.init(alloc);
    defer store.deinit();
    try h.keepSearch(&store, "s1", "q", "https://s.test/\xf0\x9f\x98\x80");
    const out = try h.call(&store, "{\"responseId\":\"s1\",\"queryIndex\":0,\"offset\":42,\"limit\":2}");
    defer out.deinit(alloc);
    try std.testing.expect(!out.is_err);
    try std.testing.expectEqualStrings(
        "\xf0\x9f\x98\x80\n\n---\nShowing chars 42-44 of 46. Use get_search_content({ responseId: \"s1\", queryIndex: 0, offset: 44, limit: 2 }) for the next slice.",
        out.text,
    );
    try std.testing.expectEqualStrings(
        "{\"responseId\":\"s1\",\"query\":\"q\",\"resultCount\":1,\"contentLength\":46,\"offset\":42,\"limit\":2,\"returnedChars\":2,\"nextOffset\":44,\"truncated\":true}",
        out.details_json.?,
    );
}

test "P23C page: search continuation shrinks the slice to the 30000 cap" {
    var store = wa.Store.init(alloc);
    defer store.deinit();
    const pad = try alloc.alloc(u8, 40000);
    defer alloc.free(pad);
    @memset(pad, 'a');
    const url = try std.fmt.allocPrint(alloc, "https://s.test/{s}", .{pad});
    defer alloc.free(url);
    try h.keepSearch(&store, "s1", "q", url);
    // The formatted text is 29 units plus the URL's 40015: 40044 in all.
    const out = try h.call(&store, "{\"responseId\":\"s1\",\"queryIndex\":0}");
    defer out.deinit(alloc);
    try std.testing.expect(!out.is_err);
    const first = try std.fmt.allocPrint(alloc, "\n\n---\nShowing chars 0-30000 of 40044. Use get_search_content({{ responseId: \"s1\", queryIndex: 0, offset: 30000, limit: 30000 }}) for the next slice.", .{});
    defer alloc.free(first);
    const kept = 30000 - first.len;
    const note = try std.fmt.allocPrint(alloc, "\n\n---\nShowing chars 0-{d} of 40044. Use get_search_content({{ responseId: \"s1\", queryIndex: 0, offset: {d}, limit: 30000 }}) for the next slice.", .{ kept, kept });
    defer alloc.free(note);
    try std.testing.expectEqual(@as(usize, 30000), out.text.len);
    try std.testing.expect(std.mem.endsWith(u8, out.text, note));
    const details = try std.fmt.allocPrint(alloc, "{{\"responseId\":\"s1\",\"query\":\"q\",\"resultCount\":1,\"contentLength\":40044,\"offset\":0,\"limit\":30000,\"returnedChars\":{d},\"nextOffset\":{d},\"truncated\":true}}", .{ kept, kept });
    defer alloc.free(details);
    try std.testing.expectEqualStrings(details, out.details_json.?);
}

test "P23C page: search offset past the UTF-16 length is out of range" {
    var store = wa.Store.init(alloc);
    defer store.deinit();
    try h.keepSearch(&store, "s1", "q", "https://s.test/\xf0\x9f\x98\x80");
    const out = try h.call(&store, "{\"responseId\":\"s1\",\"queryIndex\":0,\"offset\":47}");
    defer out.deinit(alloc);
    try std.testing.expect(out.is_err);
    try std.testing.expectEqualStrings(
        "Offset 47 is out of range for query \"q\" in responseId \"s1\". Received offset 47; valid range is 0-46. Use an offset within that range.",
        out.text,
    );
    try std.testing.expectEqualStrings("{\"error\":\"Offset out of range\",\"offset\":47,\"contentLength\":46}", out.details_json.?);
}

test "P23C page: research offset past the pretty length is out of range" {
    var store = wa.Store.init(alloc);
    defer store.deinit();
    try h.keepResearch(&store, "r1", "{\"id\":\"r1\",\"claims\":[]}");
    const out = try h.call(&store, "{\"responseId\":\"r1\",\"offset\":33}");
    defer out.deinit(alloc);
    try std.testing.expect(out.is_err);
    try std.testing.expectEqualStrings(
        "Offset 33 is out of range for responseId \"r1\". Received offset 33; valid range is 0-32. Use an offset within that range.",
        out.text,
    );
    try std.testing.expectEqualStrings("{\"error\":\"Offset out of range\",\"offset\":33,\"contentLength\":32}", out.details_json.?);
}
