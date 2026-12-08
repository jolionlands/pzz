//! Row P23-C: search and research `findText` through the real tool, bad
//! `findMode` ordering, and the pretty research JSON (`index.ts:2900-3030`).
const std = @import("std");
const wa = @import("web_access.zig");
const h = @import("web_access_find_tool_test.zig");

const alloc = std.testing.allocator;

test "P23C tool: search find reports query, resultCount and UTF-16 length" {
    var store = wa.Store.init(alloc);
    defer store.deinit();
    try h.keepSearch(&store, "s1", "caf\xc3\xa9", "https://s.test/\xf0\x9f\x98\x80");
    const out = try h.call(&store, "{\"responseId\":\"s1\",\"queryIndex\":0,\"findText\":\"s.test\",\"findMode\":\"exact\"}");
    defer out.deinit(alloc);
    try std.testing.expect(!out.is_err);
    try std.testing.expect(std.mem.startsWith(u8, out.text, "Text matches (exact)"));
    // "## Results for: \"café\"\n\n### T\nhttps://s.test/😀\n\n" in UTF-16 units.
    try std.testing.expectEqualStrings(
        "{\"responseId\":\"s1\",\"query\":\"caf\xc3\xa9\",\"resultCount\":1,\"contentLength\":49,\"findMode\":\"exact\",\"matchCount\":1,\"returnedMatches\":1,\"queryResults\":[{\"query\":\"s.test\",\"matchCount\":1}]}",
        out.details_json.?,
    );
}

test "P23C tool: search find error names the query and keeps the original JSON" {
    var store = wa.Store.init(alloc);
    defer store.deinit();
    try h.keepSearch(&store, "s1", "q", "https://s.test");
    const out = try h.call(&store, "{\"responseId\":\"s1\",\"queryIndex\":0,\"findText\":\" \"}");
    defer out.deinit(alloc);
    try std.testing.expect(out.is_err);
    try std.testing.expectEqualStrings(
        "Unable to find \" \" in query \"q\" for responseId \"s1\": findText must contain at least one non-empty string. Check findText and use a supported findMode.",
        out.text,
    );
    try std.testing.expectEqualStrings("{\"error\":\"findText must contain at least one non-empty string\",\"query\":\"q\"}", out.details_json.?);
}

test "P23C tool: research find searches the pretty JSON and reports its shape" {
    var store = wa.Store.init(alloc);
    defer store.deinit();
    try h.keepResearch(&store, "r1", "{\"id\":\"r1\",\"claims\":[]}");
    const out = try h.call(&store, "{\"responseId\":\"r1\",\"findText\":\"\\\"claims\\\": []\",\"findMode\":\"exact\"}");
    defer out.deinit(alloc);
    try std.testing.expect(!out.is_err);
    // JSON.stringify(artifact, null, 2) is 32 units: {\n  "id": "r1",\n  "claims": []\n}
    try std.testing.expectEqualStrings(
        "{\"responseId\":\"r1\",\"type\":\"research\",\"contentLength\":32,\"findMode\":\"exact\",\"matchCount\":1,\"returnedMatches\":1,\"queryResults\":[{\"query\":\"\\\"claims\\\": []\",\"matchCount\":1}]}",
        out.details_json.?,
    );
}

test "P23C tool: research offset and limit slice the pretty JSON in UTF-16 units" {
    var store = wa.Store.init(alloc);
    defer store.deinit();
    try h.keepResearch(&store, "r1", "{\"id\":\"r1\",\"claims\":[]}");
    // Pretty text: {\n  "id": "r1",\n  "claims": []\n}; units 0..3 are `{`, LF and two spaces, so units 4..8 are `"id"`.
    const out = try h.call(&store, "{\"responseId\":\"r1\",\"offset\":4,\"limit\":4}");
    defer out.deinit(alloc);
    try std.testing.expect(!out.is_err);
    try std.testing.expectEqualStrings("\"id\"", out.text);
    try std.testing.expectEqualStrings(
        "{\"responseId\":\"r1\",\"type\":\"research\",\"contentLength\":32,\"offset\":4,\"limit\":4,\"returnedChars\":4,\"nextOffset\":8,\"truncated\":true}",
        out.details_json.?,
    );
}

test "P23C tool: research find error details carry responseId and type" {
    var store = wa.Store.init(alloc);
    defer store.deinit();
    try h.keepResearch(&store, "r1", "{\"id\":\"r1\"}");
    const out = try h.call(&store, "{\"responseId\":\"r1\",\"findText\":[\"\\u3000\"]}");
    defer out.deinit(alloc);
    try std.testing.expectEqualStrings(
        "Unable to find [\"\xe3\x80\x80\"] in research artifact for responseId \"r1\": findText must contain at least one non-empty string. Check findText and use a supported findMode.",
        out.text,
    );
    try std.testing.expectEqualStrings(
        "{\"error\":\"findText must contain at least one non-empty string\",\"responseId\":\"r1\",\"type\":\"research\"}",
        out.details_json.?,
    );
}

test "P23C tool: a bad findMode is rejected before the record lookup" {
    var store = wa.Store.init(alloc);
    defer store.deinit();
    const out = try h.call(&store, "{\"responseId\":\"missing\",\"findText\":\"x\",\"findMode\":\"loose\",\"queryIndex\":9}");
    defer out.deinit(alloc);
    try std.testing.expect(out.is_err);
    try std.testing.expectEqualStrings("findMode must be \"exact\", \"case-insensitive\", or \"fuzzy\"", out.text);
}

test "P23C tool: findMode without findText says so" {
    var store = wa.Store.init(alloc);
    defer store.deinit();
    const out = try h.call(&store, "{\"responseId\":\"missing\",\"findMode\":\"fuzzy\"}");
    defer out.deinit(alloc);
    try std.testing.expectEqualStrings("findMode \"fuzzy\" requires findText; provide findText or omit findMode.", out.text);
    try std.testing.expectEqualStrings("{\"error\":\"findMode requires findText\"}", out.details_json.?);
}

test "P23C tool: a non-string findText member is an unable-to-find outcome" {
    var store = wa.Store.init(alloc);
    defer store.deinit();
    try h.keepFetched(&store, "f1", "https://f.test", "T", "body");
    const out = try h.call(&store, "{\"responseId\":\"f1\",\"urlIndex\":0,\"findText\":[\"body\",5]}");
    defer out.deinit(alloc);
    try std.testing.expect(out.is_err);
    try std.testing.expectEqualStrings("Unable to find [\"body\",5] in URL \"https://f.test\" for responseId \"f1\": query.trim is not a function. Check findText and use a supported findMode.", out.text);
    try std.testing.expectEqualStrings("{\"error\":\"query.trim is not a function\",\"url\":\"https://f.test\"}", out.details_json.?);
}

test "P23C tool: offset and limit are validated, not clamped" {
    var store = wa.Store.init(alloc);
    defer store.deinit();
    try h.keepFetched(&store, "f1", "https://f.test", "T", "body");
    const bad = try h.call(&store, "{\"responseId\":\"f1\",\"urlIndex\":0,\"url\":\"https://f.test\",\"offset\":-1}");
    defer bad.deinit(alloc);
    try std.testing.expectEqualStrings("Invalid offset: received -1 for URL \"https://f.test\"; offset must be a non-negative integer. Use 0 or a larger integer.", bad.text);
    try std.testing.expectEqualStrings("{\"error\":\"Invalid offset\",\"offset\":-1}", bad.details_json.?);
    const big = try h.call(&store, "{\"responseId\":\"f1\",\"urlIndex\":0,\"url\":\"https://f.test\",\"limit\":30001}");
    defer big.deinit(alloc);
    try std.testing.expectEqualStrings("{\"error\":\"Invalid limit\",\"limit\":30001,\"maxLimit\":30000}", big.details_json.?);
}

test "P23C tool: a lone URL needs url or urlIndex" {
    var store = wa.Store.init(alloc);
    defer store.deinit();
    try h.keepFetched(&store, "f1", "https://f.test", "T", "body");
    const out = try h.call(&store, "{\"responseId\":\"f1\"}");
    defer out.deinit(alloc);
    try std.testing.expectEqualStrings("{\"error\":\"No URL specified\"}", out.details_json.?);
}

test "P23C tool: null findText enters the caught find path and ignores pagination" {
    var store = wa.Store.init(alloc);
    defer store.deinit();
    try h.keepFetched(&store, "f1", "https://f.test", "T", "body");
    const out = try h.call(&store, "{\"responseId\":\"f1\",\"urlIndex\":0,\"findText\":null,\"offset\":-1,\"limit\":0}");
    defer out.deinit(alloc);
    try std.testing.expect(out.is_err);
    try std.testing.expectEqualStrings("Unable to find null in URL \"https://f.test\" for responseId \"f1\": Cannot read properties of null (reading 'trim'). Check findText and use a supported findMode.", out.text);
    try std.testing.expectEqualStrings("{\"error\":\"Cannot read properties of null (reading 'trim')\",\"url\":\"https://f.test\"}", out.details_json.?);
}
