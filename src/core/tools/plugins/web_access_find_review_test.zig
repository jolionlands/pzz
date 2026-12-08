//! Row P23-C review: allocation failure through the public `get_search_content`
//! call, and the non-find errors in the order `index.ts:2903-2917` gives them.
const std = @import("std");
const plugin = @import("../plugin.zig");
const wa = @import("web_access.zig");
const providers = @import("web_access_search.zig");
const find = @import("web_access_find.zig");

// Arena/writer growth may remap without allocating, which changes the number
// of allocation calls with heap placement. Deny that optional optimization so
// every selected failure index is reached. Fixtures still use testing.allocator;
// only the public Ctx/find allocator receives injected allocation failures.
fn checkFailures(comptime test_fn: anytype, args: anytype) !void {
    var stable = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(stable.allocator(), test_fn, args);
    try std.testing.expectEqual(stable.allocated_bytes, stable.freed_bytes);
}

fn dup(a: std.mem.Allocator, s: []const u8) ![]u8 {
    return a.dupe(u8, s);
}

fn run(a: std.mem.Allocator, kind: wa.Kind, args_json: []const u8) !void {
    const fixture = std.testing.allocator;
    var store = wa.Store.init(fixture);
    defer store.deinit();
    switch (kind) {
        .fetched => {
            const urls = try fixture.alloc(wa.UrlContent, 1);
            urls[0] = .{ .url = try dup(fixture, "https://f.test"), .title = try dup(fixture, "T"), .content = try dup(fixture, "h\xc3\xa9llo world"), .@"error" = null };
            _ = try store.retain(.{ .id = try dup(fixture, "r"), .kind = .fetched, .at_ms = 0, .urls = urls });
        },
        .search => {
            const results = try fixture.alloc(providers.SearchResult, 1);
            results[0] = .{ .title = try dup(fixture, "T"), .url = try dup(fixture, "https://s.test"), .snippet = try dup(fixture, "world") };
            const queries = try fixture.alloc(wa.QueryResult, 1);
            queries[0] = .{ .query = try dup(fixture, "q"), .answer = try dup(fixture, "ans"), .provider = try dup(fixture, "p"), .results = results, .@"error" = null };
            _ = try store.retain(.{ .id = try dup(fixture, "r"), .kind = .search, .at_ms = 0, .queries = queries });
        },
        .research => {
            _ = try store.retain(.{ .id = try dup(fixture, "r"), .kind = .research, .at_ms = 0, .artifact = try dup(fixture, "{\"claims\": []}") });
        },
    }
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, args_json, .{});
    defer parsed.deinit();
    const ctx: plugin.Ctx = .{ .alloc = a, .web_access = &store };
    const out = try wa.get_search_content.handler(&ctx, parsed.value);
    out.deinit(a);
}

const fetch_find = "{\"responseId\":\"r\",\"urlIndex\":0,\"findText\":[\"WORLD\",\"x y\"],\"findMode\":\"fuzzy\"}";
const search_find = "{\"responseId\":\"r\",\"queryIndex\":0,\"findText\":\"world\"}";
const research_find = "{\"responseId\":\"r\",\"findText\":\"claims\",\"findMode\":\"exact\"}";
const bad_find = "{\"responseId\":\"r\",\"urlIndex\":0,\"findText\":\" \"}";
const page = "{\"responseId\":\"r\",\"urlIndex\":0,\"offset\":1,\"limit\":3}";

test "P23C review: fetched find survives every allocation failure" {
    try checkFailures(run, .{ wa.Kind.fetched, fetch_find });
}

test "P23C review: search find survives every allocation failure" {
    try checkFailures(run, .{ wa.Kind.search, search_find });
}

test "P23C review: research find survives every allocation failure" {
    try checkFailures(run, .{ wa.Kind.research, research_find });
}

test "P23C review: the unable-to-find error survives every allocation failure" {
    try checkFailures(run, .{ wa.Kind.fetched, bad_find });
}

test "P23C review: paging survives every allocation failure" {
    try checkFailures(run, .{ wa.Kind.fetched, page });
}

fn call(store: *wa.Store, args_json: []const u8) !plugin.Outcome {
    const a = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, a, args_json, .{});
    defer parsed.deinit();
    const ctx: plugin.Ctx = .{ .alloc = a, .web_access = store };
    return wa.get_search_content.handler(&ctx, parsed.value);
}

test "P23C review: a bad findMode is thrown before the record lookup" {
    var store = wa.Store.init(std.testing.allocator);
    defer store.deinit();
    const out = try call(&store, "{\"responseId\":\"none\",\"findMode\":\"loose\"}");
    defer out.deinit(std.testing.allocator);
    try std.testing.expect(out.is_err);
    try std.testing.expectEqualStrings("findMode must be \"exact\", \"case-insensitive\", or \"fuzzy\"", out.text);
}

test "P23C review: findMode without findText comes before Not found" {
    var store = wa.Store.init(std.testing.allocator);
    defer store.deinit();
    const out = try call(&store, "{\"responseId\":\"none\",\"findMode\":\"exact\"}");
    defer out.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("findMode \"exact\" requires findText; provide findText or omit findMode.", out.text);
    try std.testing.expectEqualStrings("{\"error\":\"findMode requires findText\"}", out.details_json.?);
}

test "P23C review: an unknown responseId with findText is Not found" {
    var store = wa.Store.init(std.testing.allocator);
    defer store.deinit();
    const out = try call(&store, "{\"responseId\":\"none\",\"findText\":\"x\"}");
    defer out.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.startsWith(u8, out.text, "Error: No stored results for responseId \"none\". Use a responseId returned by "));
    try std.testing.expectEqualStrings("{\"error\":\"Not found\",\"responseId\":\"none\"}", out.details_json.?);
}

test "P23C review: search paging survives every allocation failure" {
    try checkFailures(run, .{ wa.Kind.search, "{\"responseId\":\"r\",\"queryIndex\":0,\"offset\":1,\"limit\":3}" });
}

test "P23C review: research paging survives every allocation failure" {
    try checkFailures(run, .{ wa.Kind.research, "{\"responseId\":\"r\",\"offset\":1,\"limit\":3}" });
}

test "P23C review: lookup and validation errors survive every allocation failure" {
    const cases = [_][]const u8{
        "{\"responseId\":\"none\"}",
        "{\"responseId\":\"r\"}",
        "{\"responseId\":\"r\",\"url\":\"missing\"}",
        "{\"responseId\":\"r\",\"urlIndex\":9}",
        "{\"responseId\":\"r\",\"urlIndex\":0,\"offset\":999}",
        "{\"responseId\":\"r\",\"urlIndex\":0,\"limit\":0}",
        "{\"responseId\":\"r\",\"urlIndex\":0,\"findText\":null}",
        "{\"responseId\":\"r\",\"urlIndex\":0,\"findText\":[\"x\",5]}",
        "{\"responseId\":\"r\",\"findMode\":\"exact\"}",
    };
    for (cases) |args| try checkFailures(run, .{ wa.Kind.fetched, args });
}

fn runFind(a: std.mem.Allocator, text: []const u8, queries: []const []const u8, mode: find.Mode, metadata_overflow: bool) !void {
    var result = try find.findContent(a, text, queries, mode);
    defer result.deinit(a);
    try std.testing.expect(result.match_count > 0);
    if (metadata_overflow) try std.testing.expect(std.mem.indexOf(u8, result.text, "Unable to format bounded excerpts") != null);
}

test "P23C review: direct find formatting survives every allocation failure" {
    const queries: []const []const u8 = &.{ "world", "absent" };
    for (std.enums.values(find.Mode)) |mode| {
        try checkFailures(runFind, .{ "world and WORLD", queries, mode, false });
    }
}

test "P23C review: metadata overflow survives every allocation failure" {
    const query = try std.testing.allocator.alloc(u8, 21_000);
    defer std.testing.allocator.free(query);
    @memset(query, 'q');
    const queries: []const []const u8 = &.{query};
    try checkFailures(runFind, .{ query, queries, find.Mode.exact, true });
}

fn keepUrls(store: *wa.Store, urls: []const []const u8) !void {
    const a = std.testing.allocator;
    const entries = try a.alloc(wa.UrlContent, urls.len);
    var made: usize = 0;
    errdefer {
        for (entries[0..made]) |entry| entry.deinit(a);
        a.free(entries);
    }
    for (urls, 0..) |url, i| {
        entries[i] = .{ .url = try dup(a, url), .title = &.{}, .content = &.{}, .@"error" = null };
        made += 1;
    }
    const id = try dup(a, "r");
    errdefer a.free(id);
    _ = try store.retain(.{ .id = id, .kind = .fetched, .at_ms = 0, .urls = entries });
}

test "P23C review: URL index lists contain unquoted URLs" {
    var store = wa.Store.init(std.testing.allocator);
    defer store.deinit();
    try keepUrls(&store, &.{ "https://a.test", "https://b.test" });
    const out = try call(&store, "{\"responseId\":\"r\",\"urlIndex\":9}");
    defer out.deinit(std.testing.allocator);
    try std.testing.expect(out.is_err);
    try std.testing.expectEqualStrings("URL index 9 is out of range for responseId \"r\". Received urlIndex=9; valid indexes are 0-1. Available URLs:\n  0: https://a.test\n  1: https://b.test\nUse one of the available indexes.", out.text);
    try std.testing.expectEqualStrings("{\"error\":\"Index out of range\"}", out.details_json.?);
}

test "P23C review: absent URL selector lists unquoted indexed URLs" {
    var store = wa.Store.init(std.testing.allocator);
    defer store.deinit();
    try keepUrls(&store, &.{ "https://a.test", "https://b.test" });
    const out = try call(&store, "{\"responseId\":\"r\"}");
    defer out.deinit(std.testing.allocator);
    try std.testing.expect(out.is_err);
    try std.testing.expectEqualStrings("Specify url or urlIndex for responseId \"r\". Available URLs:\n  0: https://a.test\n  1: https://b.test", out.text);
    try std.testing.expectEqualStrings("{\"error\":\"No URL specified\"}", out.details_json.?);
}

test "P23C review: unknown URL lists bare URLs without indexes" {
    var store = wa.Store.init(std.testing.allocator);
    defer store.deinit();
    try keepUrls(&store, &.{ "https://a.test", "https://b.test" });
    const out = try call(&store, "{\"responseId\":\"r\",\"url\":\"missing\"}");
    defer out.deinit(std.testing.allocator);
    try std.testing.expect(out.is_err);
    try std.testing.expectEqualStrings("URL \"missing\" was not found for responseId \"r\". Received url=\"missing\". Available URLs:\n  https://a.test\n  https://b.test\nUse one of the available URLs or urlIndex.", out.text);
    try std.testing.expectEqualStrings("{\"error\":\"URL not found\"}", out.details_json.?);
}

test "P23C review: empty URL lists indent none by four spaces" {
    var store = wa.Store.init(std.testing.allocator);
    defer store.deinit();
    try keepUrls(&store, &.{});
    const cases = .{
        .{ "{\"responseId\":\"r\"}", "Specify url or urlIndex for responseId \"r\". Available URLs:\n    none" },
        .{ "{\"responseId\":\"r\",\"urlIndex\":0}", "URL index 0 is out of range for responseId \"r\". Received urlIndex=0; valid indexes are 0--1. Available URLs:\n    none\nUse one of the available indexes." },
        .{ "{\"responseId\":\"r\",\"url\":\"missing\"}", "URL \"missing\" was not found for responseId \"r\". Received url=\"missing\". Available URLs:\n    none\nUse one of the available URLs or urlIndex." },
    };
    inline for (cases) |case| {
        const out = try call(&store, case[0]);
        defer out.deinit(std.testing.allocator);
        try std.testing.expect(out.is_err);
        try std.testing.expectEqualStrings(case[1], out.text);
    }
}
