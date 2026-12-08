//! Row P23-C: `get_search_content` `findText`/`findMode` through the real tool
//! handler, on the three record kinds. Expected text and details are worked out
//! from `index.ts:2900-3130` of pi-web-access 0.33.0, not from this port.
const std = @import("std");
const plugin = @import("../plugin.zig");
const wa = @import("web_access.zig");
const providers = @import("web_access_search.zig");

const alloc = std.testing.allocator;

pub fn dup(s: []const u8) ![]u8 {
    return alloc.dupe(u8, s);
}

pub fn keepFetched(store: *wa.Store, id: []const u8, url: []const u8, title: []const u8, content: []const u8) !void {
    const urls = try alloc.alloc(wa.UrlContent, 1);
    urls[0] = .{ .url = try dup(url), .title = try dup(title), .content = try dup(content), .@"error" = null };
    _ = try store.retain(.{ .id = try dup(id), .kind = .fetched, .at_ms = 0, .urls = urls });
}

pub fn keepSearch(store: *wa.Store, id: []const u8, query: []const u8, url: []const u8) !void {
    const results = try alloc.alloc(providers.SearchResult, 1);
    results[0] = .{ .title = try dup("T"), .url = try dup(url), .snippet = try dup("") };
    const queries = try alloc.alloc(wa.QueryResult, 1);
    queries[0] = .{ .query = try dup(query), .answer = try dup(""), .provider = try dup(""), .results = results, .@"error" = null };
    _ = try store.retain(.{ .id = try dup(id), .kind = .search, .at_ms = 0, .queries = queries });
}

pub fn keepResearch(store: *wa.Store, id: []const u8, artifact: []const u8) !void {
    _ = try store.retain(.{ .id = try dup(id), .kind = .research, .at_ms = 0, .artifact = try dup(artifact) });
}

/// Runs the tool; the caller frees the outcome.
pub fn call(store: *wa.Store, args_json: []const u8) !plugin.Outcome {
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, args_json, .{});
    defer parsed.deinit();
    const ctx: plugin.Ctx = .{ .alloc = alloc, .web_access = store };
    return wa.get_search_content.handler(&ctx, parsed.value);
}

fn expectOutcome(out: plugin.Outcome, is_err: bool, text: []const u8, details: []const u8) !void {
    try std.testing.expectEqual(is_err, out.is_err);
    try std.testing.expectEqualStrings(text, out.text);
    try std.testing.expectEqualStrings(details, out.details_json orelse "");
}

test "P23C tool: fetched find has the title header, UTF-16 length and no responseId" {
    var store = wa.Store.init(alloc);
    defer store.deinit();
    try keepFetched(&store, "f1", "https://f.test", "", "h\xc3\xa9llo w\xc3\xb6rld \xf0\x9f\x98\x80");
    // offset and limit are ignored when findText is present (index.ts:704-716).
    const out = try call(&store, "{\"responseId\":\"f1\",\"urlIndex\":0,\"findText\":\"W\\u00d6RLD\",\"offset\":999,\"limit\":1}");
    defer out.deinit(alloc);
    try std.testing.expect(std.mem.startsWith(u8, out.text, "# https://f.test\n\nText matches (case-insensitive)"));
    try std.testing.expectEqualStrings(
        "{\"url\":\"https://f.test\",\"title\":\"\",\"contentLength\":14,\"findMode\":\"case-insensitive\",\"matchCount\":1,\"returnedMatches\":1,\"queryResults\":[{\"query\":\"W\xc3\x96RLD\",\"matchCount\":1}]}",
        out.details_json.?,
    );
}

test "P23C tool: NBSP, BOM and U+3000 findText are rejected with the original JSON" {
    var store = wa.Store.init(alloc);
    defer store.deinit();
    try keepFetched(&store, "f1", "https://f.test", "Title", "body");
    const out = try call(&store, "{\"responseId\":\"f1\",\"urlIndex\":0,\"findText\":[\"\\u00a0\",\"\\ufeff\",\"\\u3000\"]}");
    defer out.deinit(alloc);
    try expectOutcome(
        out,
        true,
        "Unable to find [\"\xc2\xa0\",\"\xef\xbb\xbf\",\"\xe3\x80\x80\"] in URL \"https://f.test\" for responseId \"f1\": findText must contain at least one non-empty string. Check findText and use a supported findMode.",
        "{\"error\":\"findText must contain at least one non-empty string\",\"url\":\"https://f.test\"}",
    );
}
