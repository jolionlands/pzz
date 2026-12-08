//! P23 serply / serpbase / xcrawl: negative, error and OOM paths of
//! `web_access_search_http.zig`, pinned to pi-web-access 0.33.0.
const std = @import("std");
const oh = @import("ohsnap"){};
const plugin = @import("../plugin.zig");
const tools = @import("../../tools.zig");
const ws = @import("web_access_search.zig");
const sh = @import("web_access_search_http.zig");

/// The product builds the settings path with `std.fs.path.join`, which (like
/// node's `path.join`) uses the host separator: on Windows the pinned texts
/// below read `/nonexistent-pz-test\web-search.json`.
const ws_json = "/nonexistent-pz-test" ++ [_]u8{std.fs.path.sep} ++ "web-search.json";

const Fake = struct {
    const Bind = plugin.Http.Bind(Fake, fetch);
    http: plugin.Http = .{ .vt = &Bind.vt },
    status: u16 = 200,
    reply: []const u8 = "",
    reason: ?plugin.Http.FailureReason = null,
    url: [512]u8 = undefined,
    url_len: usize = 0,
    redirects: u8 = 99,
    method: plugin.Http.Method = .delete,
    timeout_ms: ?u64 = null,
    body: [1024]u8 = undefined,
    body_len: usize = 0,
    has_body: bool = false,
    /// `name: value` lines of every sent header, in order.
    headers: [1024]u8 = undefined,
    headers_len: usize = 0,

    fn fetch(self: *Fake, alloc: std.mem.Allocator, req: plugin.Http.Request, _: ?*tools.CancelSrc) error{OutOfMemory}!plugin.Http.Reply {
        self.url_len = @min(req.url.len, self.url.len);
        @memcpy(self.url[0..self.url_len], req.url[0..self.url_len]);
        self.redirects = req.max_redirects;
        self.method = req.method;
        self.timeout_ms = req.timeout_ms;
        self.has_body = req.body != null;
        const b = req.body orelse "";
        self.body_len = @min(b.len, self.body.len);
        @memcpy(self.body[0..self.body_len], b[0..self.body_len]);
        var w: std.Io.Writer = .fixed(&self.headers);
        for (req.headers) |h| w.print("{s}: {s}\n", .{ h.name, h.value }) catch {};
        self.headers_len = w.end;
        if (self.reason) |reason| return .{ .failed = .{ .phase = .fetch, .message = try alloc.dupe(u8, "fetch failed"), .reason = reason } };
        return .{ .response = .{ .final_url = null, .status = self.status, .content_type = null, .body = try alloc.dupe(u8, self.reply) } };
    }
};

const Missing = struct { serply: []const u8, xcrawl: []const u8 };

fn envFor(id: []const u8) []const u8 {
    if (std.mem.eql(u8, id, "serply")) return "SERPLY_API_KEY";
    if (std.mem.eql(u8, id, "serpbase")) return "SERPBASE_API_KEY";
    if (std.mem.eql(u8, id, "anysearch")) return "ANYSEARCH_API_KEY";
    if (std.mem.eql(u8, id, "querit")) return "QUERIT_API_KEY";
    if (std.mem.eql(u8, id, "searchinfinity")) return "SEARCHINFINITY_API_KEY";
    if (std.mem.eql(u8, id, "search1api")) return "SEARCH1API_KEY";
    if (std.mem.eql(u8, id, "valyu")) return "VALYU_API_KEY";
    if (std.mem.eql(u8, id, "bocha")) return "BOCHA_API_KEY";
    return "XCRAWL_API_KEY";
}

/// Runs one search and returns its rendered text in `out_alloc`.
fn textOf(alloc: std.mem.Allocator, fake: *Fake, id: []const u8, key: []const u8, opts: ws.Options) ![]u8 {
    return textIn(alloc, fake, "/nonexistent-pz-test", id, key, opts);
}

/// `textOf` with `PI_CODING_AGENT_DIR` (the `web-search.json` directory) set to `dir`.
fn textIn(alloc: std.mem.Allocator, fake: *Fake, dir: []const u8, id: []const u8, key: []const u8, opts: ws.Options) ![]u8 {
    return textWith(alloc, fake, dir, null, id, key, opts);
}

/// `textIn` with `settings` (a `web-search.json` document, already loaded by
/// root's `Config.load`) parsed into the shared readonly `ws.Config.settings`.
/// The leaf must read `<id>ApiKey` from there, never reopen the file.
fn textWith(alloc: std.mem.Allocator, fake: *Fake, dir: []const u8, settings: ?[]const u8, id: []const u8, key: []const u8, opts: ws.Options) ![]u8 {
    var env: plugin.WindowsEnv = .{ .entries = &.{
        .{ .key = "PI_CODING_AGENT_DIR", .value = dir },
        .{ .key = envFor(id), .value = key },
        .{ .key = "PZ_TEST_ALT_KEY", .value = "alt-key" },
    } };
    const ctx: plugin.Ctx = .{ .alloc = alloc, .env = env.env(), .http = &fake.http };
    // `parsed` is a local var that outlives `sh.search`; `config.settings`
    // borrows its `value` by pointer (pointer capture, not a copy).
    var parsed: ?std.json.Parsed(std.json.Value) = if (settings) |s| try std.json.parseFromSlice(std.json.Value, alloc, s, .{}) else null;
    defer if (parsed) |p| p.deinit();
    var config: ws.Config = .{};
    if (parsed) |*p| config.settings = &p.value;
    const outcome = try sh.search(&ctx, &config, id, "zig lang", opts);
    defer outcome.deinit(alloc);
    return switch (outcome) {
        .ok => |r| alloc.dupe(u8, r.answer),
        .failed => |f| f.text(alloc, ws.label(id)),
    };
}

fn expectText(id: []const u8, status: u16, reply: []const u8, opts: ws.Options, want: []const u8) !void {
    var fake: Fake = .{ .status = status, .reply = reply };
    const got = try textOf(std.testing.allocator, &fake, id, "public-test-key", opts);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings(want, got);
    try std.testing.expectEqual(@as(u8, 0), fake.redirects);
}

test "P23-http missing keys use pinned texts" {
    const a = std.testing.allocator;
    var f1: Fake = .{};
    const s = try textOf(a, &f1, "serply", "  ", .{});
    defer a.free(s);
    var f2: Fake = .{};
    const x = try textOf(a, &f2, "xcrawl", "", .{});
    defer a.free(x);
    try oh.snap(@src(),
        \\core.tools.plugins.web_access_search_http_test.Missing
        \\  .serply: []const u8
        \\    "Serply search failed (credential): Serply API key not found. Either:
        \\  1. Create 
        ++ ws_json ++
        \\ with { "serplyApiKey": "your-key" }
        \\  2. Set SERPLY_API_KEY environment variable
        \\Get a key at https://serply.io"
        \\  .xcrawl: []const u8
        \\    "XCrawl search failed (unknown): XCrawl search requires an API key. Set xcrawlApiKey in 
        ++ ws_json ++
        \\ or export XCRAWL_API_KEY. Get one at https://dash.xcrawl.com/"
    ).expectEqual(Missing{ .serply = s, .xcrawl = x });
    try std.testing.expectEqual(@as(usize, 0), f1.url_len);
}

test "P23-http serply status error is redacted and classified" {
    try expectText("serply", 401, "bad public-test-key", .{}, "Serply search failed (auth): Serply error 401: bad [redacted]");
    try expectText("serply", 503, "down", .{}, "Serply search failed (transient): Serply error 503: down");
}

test "P23-http serply invalid json and envelopes" {
    try expectText("serply", 200, "not json", .{}, "Serply search failed (invalid-response): Serply returned invalid JSON: Unexpected token in JSON");
    try expectText("serply", 200, "[1]", .{}, "Serply search failed (invalid-response): Serply returned invalid response: expected an object envelope");
    try expectText("serply", 200, "{}", .{}, "Serply search failed (invalid-response): Serply returned invalid response: expected results array");
}

test "P23-http serply filters, skips bad links and titles fallback" {
    try expectText("serply", 200,
        \\{"results":[{"link":"ftp://x.org/","title":"a"},{"link":"https://other.com/","title":"b"},{"link":"https://docs.ziglang.org/x","title":"  ","description":"D"},{"link":"https://ziglang.org/","title":"Zig"}]}
    , .{ .num_results = 1, .domains = &.{"ziglang.org"} }, "D\nSource: Source 1 (https://docs.ziglang.org/x)");
}

test "P23-http serply url carries tbs and multi-domain query" {
    var fake: Fake = .{ .reply = "{\"results\":[]}" };
    const got = try textOf(std.testing.allocator, &fake, "serply", "k", .{ .num_results = 18, .recency = .week, .domains = &.{ "A.com", "b.org", "a.com", "-c.net", "nonsense" } });
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("", got);
    try std.testing.expectEqualStrings("https://api.serply.io/v1/search?q=zig+lang+%28site%3Aa.com+OR+site%3Ab.org%29+-site%3Ac.net&num=20&tbs=qdr%3Aw", fake.url[0..fake.url_len]);
}

test "P23-http serpbase url, error envelope and organic fallback" {
    var fake: Fake = .{ .reply = "{\"organic\":[{\"url\":\"https://z.org/\",\"title\":\" Z \",\"description\":\"d\"},{\"title\":\"no url\"}]}" };
    const got = try textOf(std.testing.allocator, &fake, "serpbase", "k&y", .{ .num_results = 30 });
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("d\nSource:  Z  (https://z.org/)", got);
    try std.testing.expectEqualStrings("https://api.serpbase.dev/google/search?q=zig+lang&api_key=k%26y&num=20", fake.url[0..fake.url_len]);
    try expectText("serpbase", 200, "{\"error\":\"quota public-test-key\",\"status\":402}", .{}, "SerpBase search failed (invalid-response): SerpBase API returned invalid response: quota [redacted] (status 402)");
    try expectText("serpbase", 200, "{\"items\":[]}", .{}, "SerpBase search failed (invalid-response): SerpBase API returned invalid response: expected organic_results array");
    try expectText("serpbase", 200, "", .{}, "SerpBase search failed (invalid-response): SerpBase API returned invalid JSON: Unexpected end of JSON input");
}

test "P23-http xcrawl envelope errors" {
    const p = "XCrawl search failed (invalid-response): XCrawl API returned invalid response: ";
    try expectText("xcrawl", 200, "nope", .{}, p ++ "response body is not valid JSON: Unexpected token in JSON");
    try expectText("xcrawl", 200, "{}", .{}, p ++ "expected search_metadata object");
    try expectText("xcrawl", 200, "{\"search_metadata\":{\"status\":\"pending\"}}", .{}, p ++ "expected search_metadata.status \"completed\", got \"pending\"");
    try expectText("xcrawl", 200, "{\"search_metadata\":{}}", .{}, p ++ "expected organic_results array");
    try expectText("xcrawl", 200, "{\"search_metadata\":{},\"organic_results\":[1]}", .{}, p ++ "expected organic_results[0] object");
    try expectText("xcrawl", 200, "{\"search_metadata\":{},\"organic_results\":[{\"link\":\"  \"}]}", .{}, p ++ "expected organic_results[0].link to be a non-empty string");
    try expectText("xcrawl", 200, "{\"search_metadata\":{},\"organic_results\":[{\"link\":\"/a\",\"title\":3}]}", .{}, p ++ "expected organic_results[0].title to be a string or null");
    try expectText("xcrawl", 200, "{\"search_metadata\":{},\"organic_results\":[{\"link\":\"/a\",\"snippet\":[]}]}", .{}, p ++ "expected organic_results[0].snippet to be a string or null");
}

test "P23-http xcrawl status error prefers json message and absolutizes links" {
    try expectText("xcrawl", 429, "{\"message\":\"slow public-test-key\"}", .{}, "XCrawl search failed (quota): XCrawl API error (429): slow [redacted]");
    try expectText("xcrawl", 200, "{\"search_metadata\":{\"status\":\"completed\"},\"organic_results\":[{\"link\":\"/p\",\"title\":\"P\"},{\"link\":\"https://skip.com/\"}]}", .{ .domains = &.{"-skip.com"} }, "Source: P (https://run.xcrawl.com/p)");
}

test "P23-http transport timeout and abort" {
    var fake: Fake = .{ .reason = .timeout };
    const t = try textOf(std.testing.allocator, &fake, "xcrawl", "k", .{});
    defer std.testing.allocator.free(t);
    try std.testing.expectEqualStrings("XCrawl search failed (network): XCrawl search request timed out after 60s", t);
    fake.reason = .aborted;
    const ab = try textOf(std.testing.allocator, &fake, "serply", "k", .{});
    defer std.testing.allocator.free(ab);
    try std.testing.expectEqualStrings("Serply search failed (aborted): fetch failed", ab);
}

// search1api.ts:91-97 / valyu.ts:115-117 / bocha.ts:148-150: the three ids are
// keyed by `hasCredentialSource(loadConfig().<id>ApiKey, process.env.<ID>_API_KEY)`
// and answer the package's own "key not found" text (search1api.ts:70-77,
// valyu.ts:63-69, bocha.ts:110-116) through `getApiKey`/`requireApiKey`; no
// request goes out.
test "P23-http search1api, valyu and bocha missing keys use pinned texts" {
    const a = std.testing.allocator;
    var f1: Fake = .{};
    const s1 = try textOf(a, &f1, "search1api", "", .{});
    defer a.free(s1);
    try std.testing.expectEqualStrings(
        \\Search1API search failed (credential): Search1API key not found. Either:
        \\  1. Create 
        ++ ws_json ++
        \\ with { "search1apiApiKey": "your-key" }
        \\  2. Set SEARCH1API_KEY environment variable
        \\Create a key at https://dashboard.search1api.com
    , s1);
    try std.testing.expectEqual(@as(usize, 0), f1.url_len);

    var f2: Fake = .{};
    const s2 = try textOf(a, &f2, "valyu", "   ", .{});
    defer a.free(s2);
    try std.testing.expectEqualStrings(
        \\Valyu search failed (credential): Valyu API key not found. Either:
        \\  1. Create 
        ++ ws_json ++
        \\ with { "valyuApiKey": "your-key" }
        \\  2. Set VALYU_API_KEY environment variable
        \\Get a key at https://platform.valyu.ai
    , s2);
    try std.testing.expectEqual(@as(usize, 0), f2.url_len);

    var f3: Fake = .{};
    const s3 = try textOf(a, &f3, "bocha", "", .{});
    defer a.free(s3);
    try std.testing.expectEqualStrings(
        \\Bocha search failed (credential): Bocha API key not found. Either:
        \\  1. Create 
        ++ ws_json ++
        \\ with { "bochaApiKey": "your-key" }
        \\  2. Set BOCHA_API_KEY environment variable
        \\Create a key at https://open.bochaai.com/
    , s3);
    try std.testing.expectEqual(@as(usize, 0), f3.url_len);
}

// search1api.ts:118-127 header/body order, valyu.ts:139, bocha.ts:170: the
// exact request each module sends, header order included.
test "P23-http search1api, valyu and bocha send their pinned requests" {
    const a = std.testing.allocator;

    var f1: Fake = .{ .reply = "{\"results\":[]}" };
    const s1 = try textOf(a, &f1, "search1api", "k", .{ .num_results = 2, .include_content = true });
    defer a.free(s1);
    try std.testing.expectEqualStrings("", s1);
    try std.testing.expectEqualStrings("https://api.search1api.com/search", f1.url[0..f1.url_len]);
    try std.testing.expectEqual(plugin.Http.Method.post, f1.method);
    try std.testing.expectEqual(@as(?u64, 60000), f1.timeout_ms);
    try std.testing.expectEqualStrings("Authorization: Bearer k\nContent-Type: application/json\n", sentHeaders(&f1));
    // `crawl_results` is `includeContent ? numResults : 0` (:123).
    try std.testing.expectEqualStrings("{\"query\":\"zig lang\",\"max_results\":2,\"crawl_results\":2}", sent(&f1));

    var f2: Fake = .{ .reply = "{\"success\":true,\"results\":[]}" };
    const s2 = try textOf(a, &f2, "valyu", "k", .{ .num_results = 2 });
    defer a.free(s2);
    try std.testing.expectEqualStrings("", s2);
    try std.testing.expectEqualStrings("https://api.valyu.ai/v1/search", f2.url[0..f2.url_len]);
    try std.testing.expectEqual(plugin.Http.Method.post, f2.method);
    try std.testing.expectEqual(@as(?u64, 60000), f2.timeout_ms);
    try std.testing.expectEqualStrings("x-api-key: k\nContent-Type: application/json\nAccept: application/json\n", sentHeaders(&f2));
    try std.testing.expectEqualStrings("{\"query\":\"zig lang\",\"max_num_results\":2}", sent(&f2));

    var f3: Fake = .{ .reply = "{\"data\":{\"webPages\":{\"value\":[]}}}" };
    const s3 = try textOf(a, &f3, "bocha", "k", .{ .num_results = 2, .recency = .week });
    defer a.free(s3);
    try std.testing.expectEqualStrings("", s3);
    try std.testing.expectEqualStrings("https://api.bochaai.com/v1/web-search", f3.url[0..f3.url_len]);
    try std.testing.expectEqual(plugin.Http.Method.post, f3.method);
    try std.testing.expectEqual(@as(?u64, 60000), f3.timeout_ms);
    try std.testing.expectEqualStrings("Authorization: Bearer k\nContent-Type: application/json\nAccept: application/json\n", sentHeaders(&f3));
    try std.testing.expectEqualStrings("{\"query\":\"zig lang\",\"count\":2,\"freshness\":\"oneWeek\",\"summary\":true}", sent(&f3));
}

// search1api.ts:130-146 status/JSON failures, valyu.ts:150-157, bocha.ts:180-190:
// `<api> error <status>: <redacted body, 300>` and
// `<api> returned invalid JSON: <V8 text>`; the envelope shapes are
// `<api> returned invalid response: …` (:149-152, :131-141, :125-147).
test "P23-http search1api, valyu and bocha status, json and envelope errors" {
    // search1api.ts:130-133: `Search1API ${label} API error …` with label "Search".
    try expectText("search1api", 429, "slow public-test-key", .{}, "Search1API search failed (quota): Search1API Search API error 429: slow [redacted]");
    try expectText("search1api", 200, "nope", .{}, "Search1API search failed (invalid-response): Search1API Search API returned invalid JSON: Unexpected token in JSON");
    try expectText("search1api", 200, "{\"results\":{}}", .{}, "Search1API search failed (unknown): Search1API Search API returned an unexpected response shape");
    // valyu.ts:150-152.
    try expectText("valyu", 401, "no public-test-key", .{}, "Valyu search failed (auth): Valyu API error 401: no [redacted]");
    try expectText("valyu", 200, "", .{}, "Valyu search failed (invalid-response): Valyu API returned invalid JSON: Unexpected end of JSON input");
    try expectText("valyu", 200, "[]", .{}, "Valyu search failed (invalid-response): Valyu API returned invalid response: expected an object envelope");
    try expectText("valyu", 200, "{\"success\":true}", .{}, "Valyu search failed (invalid-response): Valyu API returned invalid response: expected results array");
    // bocha.ts:180-190.
    try expectText("bocha", 503, "down", .{}, "Bocha search failed (transient): Bocha API error 503: down");
    try expectText("bocha", 200, "not json", .{}, "Bocha search failed (invalid-response): Bocha API returned invalid JSON: Unexpected token in JSON");
    try expectText("bocha", 200, "{\"data\":{}}", .{}, "Bocha search failed (invalid-response): Bocha API returned invalid response: missing data.webPages.value array");
    try expectText("bocha", 200, "{\"code\":\"403\"}", .{}, "Bocha search failed (invalid-response): Bocha API returned invalid response: code 403: unknown error");
}

// ---- anysearch / querit / searchinfinity (pinned anysearch.ts, querit.ts, searchinfinity.ts) ----

fn sent(fake: *const Fake) []const u8 {
    return fake.body[0..fake.body_len];
}
fn sentHeaders(fake: *const Fake) []const u8 {
    return fake.headers[0..fake.headers_len];
}

// anysearch.ts:114-131: POST JSON {query,max_results}, Bearer only when a key
// exists, 30s timeout; :170-175 slice to numResults, no domain filtering.
test "P23-http-next anysearch request contract and result slicing" {
    var fake: Fake = .{ .reply =
    \\{"code":0,"data":{"results":[{"title":"A","url":"https://a.com/","snippet":"sa","content":null},{"title":"","url":"https://b.com/","snippet":""},{"title":"C","url":"https://c.com/","snippet":"sc"}],"metadata":{}}}
    };
    const got = try textOf(std.testing.allocator, &fake, "anysearch", "public-test-key", .{ .num_results = 2, .domains = &.{"-a.com"}, .recency = .day });
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("sa\nSource: A (https://a.com/)\n\nSource:  (https://b.com/)", got);
    try std.testing.expectEqualStrings("https://api.anysearch.com/v1/search", fake.url[0..fake.url_len]);
    try std.testing.expectEqual(plugin.Http.Method.post, fake.method);
    try std.testing.expectEqual(@as(?u64, 30000), fake.timeout_ms);
    try std.testing.expectEqual(@as(u8, 0), fake.redirects);
    try std.testing.expectEqualStrings("{\"query\":\"zig lang\",\"max_results\":2}", sent(&fake));
    try std.testing.expectEqualStrings("Authorization: Bearer public-test-key\nContent-Type: application/json\n", sentHeaders(&fake));
}

// anysearch.ts:62-68 + 117-127: a missing key is not an error; the request goes
// out without Authorization.
test "P23-http-next anysearch without key sends no authorization" {
    var fake: Fake = .{ .reply = "{\"code\":0,\"data\":{\"results\":[],\"metadata\":{}}}" };
    const got = try textOf(std.testing.allocator, &fake, "anysearch", "  ", .{ .num_results = 20 });
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("", got);
    try std.testing.expectEqualStrings("Content-Type: application/json\n", sentHeaders(&fake));
    try std.testing.expectEqualStrings("{\"query\":\"zig lang\",\"max_results\":20}", sent(&fake));
}

test "P23-http-next anysearch status, json and envelope errors" {
    try expectText("anysearch", 401, "nope public-test-key", .{}, "Anysearch search failed (auth): AnySearch API error 401: nope [redacted]");
    try expectText("anysearch", 502, "gw", .{}, "Anysearch search failed (transient): AnySearch API error 502: gw");
    try expectText("anysearch", 200, "nope", .{}, "Anysearch search failed (invalid-response): AnySearch API returned invalid JSON: Unexpected token in JSON");
    const p = "Anysearch search failed (invalid-response): AnySearch API returned invalid response: ";
    try expectText("anysearch", 200, "[]", .{}, p ++ "expected an object envelope");
    try expectText("anysearch", 200, "{\"code\":5}", .{}, p ++ "expected code 0");
    try expectText("anysearch", 200, "{\"code\":\"0\"}", .{}, p ++ "expected code 0");
    try expectText("anysearch", 200, "{\"code\":0,\"data\":[]}", .{}, p ++ "expected data object");
    try expectText("anysearch", 200, "{\"code\":0,\"data\":{}}", .{}, p ++ "expected data.results array");
    try expectText("anysearch", 200, "{\"code\":0,\"data\":{\"results\":[]}}", .{}, p ++ "expected data.metadata object");
    try expectText("anysearch", 200, "{\"code\":0,\"data\":{\"results\":[1],\"metadata\":{}}}", .{}, p ++ "expected data.results[0] object");
    try expectText("anysearch", 200, "{\"code\":0,\"data\":{\"results\":[{\"url\":\"u\",\"snippet\":\"\"}],\"metadata\":{}}}", .{}, p ++ "expected data.results[0].title string");
    try expectText("anysearch", 200, "{\"code\":0,\"data\":{\"results\":[{\"title\":\"\",\"snippet\":\"\"}],\"metadata\":{}}}", .{}, p ++ "expected data.results[0].url string");
    try expectText("anysearch", 200, "{\"code\":0,\"data\":{\"results\":[{\"title\":\"\",\"url\":\"u\"}],\"metadata\":{}}}", .{}, p ++ "expected data.results[0].snippet string");
    try expectText("anysearch", 200, "{\"code\":0,\"data\":{\"results\":[{\"title\":\"\",\"url\":\"u\",\"snippet\":\"\",\"content\":1}],\"metadata\":{}}}", .{}, p ++ "expected data.results[0].content string");
    try expectText("anysearch", 200, "{\"code\":0,\"data\":{\"results\":[{\"title\":\"\",\"url\":\"\",\"snippet\":\"\"}],\"metadata\":{}}}", .{}, p ++ "expected data.results[0].url to be non-empty");
}

// querit.ts:203-217 + 135-169: POST JSON, Bearer + Accept, 60s, sites/timeRange filters.
test "P23-http-next querit request contract, filters and mapping" {
    var fake: Fake = .{ .reply =
    \\{"error_code":"200","results":{"result":[{"url":"  "},{"url":" https://ziglang.org/x ","title":"  ","snippet":" a \n\t b "},{"url":"https://z.dev/","title":" T ","snippet":null},null]}}
    };
    const got = try textOf(std.testing.allocator, &fake, "querit", "public-test-key", .{ .num_results = 3, .recency = .day, .domains = &.{ "ZigLang.org", "-c.net", "ziglang.org", "nonsense", "-C.net" } });
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("a b\nSource: https://ziglang.org/x (https://ziglang.org/x)\n\nSource: T (https://z.dev/)", got);
    try std.testing.expectEqualStrings("https://api.querit.ai/v1/search", fake.url[0..fake.url_len]);
    try std.testing.expectEqual(plugin.Http.Method.post, fake.method);
    try std.testing.expectEqual(@as(?u64, 60000), fake.timeout_ms);
    try std.testing.expectEqual(@as(u8, 0), fake.redirects);
    try std.testing.expectEqualStrings("{\"query\":\"zig lang\",\"count\":3,\"filters\":{\"sites\":{\"include\":[\"ziglang.org\"],\"exclude\":[\"c.net\"]},\"timeRange\":{\"date\":\"d1\"}}}", sent(&fake));
    try std.testing.expectEqualStrings("Authorization: Bearer public-test-key\nAccept: application/json\nContent-Type: application/json\n", sentHeaders(&fake));
}

test "P23-http-next querit missing key, status and business errors" {
    var f: Fake = .{};
    const m = try textOf(std.testing.allocator, &f, "querit", "", .{});
    defer std.testing.allocator.free(m);
    try std.testing.expectEqualStrings(
        \\Querit search failed (credential): Querit API key not found. Either:
        \\  1. Create 
        ++ ws_json ++
        \\ with { "queritApiKey": "your-key" }
        \\  2. Set QUERIT_API_KEY environment variable
        \\Create a key at https://www.querit.ai/en/dashboard/api-keys
    , m);
    try std.testing.expectEqual(@as(usize, 0), f.url_len);
    try expectText("querit", 403, "no public-test-key", .{}, "Querit search failed (auth): Querit Search API error 403: no [redacted]");
    try expectText("querit", 200, "", .{}, "Querit search failed (invalid-response): Querit Search API returned invalid JSON: Unexpected end of JSON input");
    try expectText("querit", 200, "{}", .{}, "Querit search failed (unknown): Querit Search API returned error unknown");
    try expectText("querit", 200, "{\"error_code\":429,\"error_msg\":\"  rate limit  \"}", .{}, "Querit search failed (quota): Querit Search API returned error 429: rate limit");
    try expectText("querit", 200, "{\"error_code\":200}", .{}, "Querit search failed (unknown): Querit Search API returned an unexpected response shape");
    try expectText("querit", 200, "{\"error_code\":200,\"results\":{}}", .{}, "Querit search failed (unknown): Querit Search API returned an unexpected response shape");
}

// querit.ts:218-225: a non-caller abort/timeout becomes its own TimeoutError text.
test "P23-http-next querit timeout text" {
    var fake: Fake = .{ .reason = .timeout };
    const t = try textOf(std.testing.allocator, &fake, "querit", "k", .{});
    defer std.testing.allocator.free(t);
    try std.testing.expectEqualStrings("Querit search failed (network): Querit Search API request timed out after 60 seconds", t);
    fake.reason = .aborted;
    const ab = try textOf(std.testing.allocator, &fake, "querit", "k", .{});
    defer std.testing.allocator.free(ab);
    try std.testing.expectEqualStrings("Querit search failed (aborted): fetch failed", ab);
}

// searchinfinity.ts:121-139: Filter Sites/BlockHosts joined by `|`, at most 5 each.
test "P23-http-next searchinfinity request contract, filters and mapping" {
    var fake: Fake = .{ .reply =
    \\{"Result":{"WebResults":[{"Url":""},{"Url":" https://a.com/ ","Title":null,"Summary":" s  1 ","Snippet":"x"},{"Url":"https://b.com/","Title":" B ","Summary":"","Snippet":" p\nq "}]}}
    };
    const got = try textOf(std.testing.allocator, &fake, "searchinfinity", "public-test-key", .{ .num_results = 1, .recency = .year, .domains = &.{ "a.com", "b.com", "c.com", "d.com", "e.com", "f.com", "a.com", "-x.org", "-X.org" } });
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("s 1\nSource: https://a.com/ (https://a.com/)\n\np q\nSource: B (https://b.com/)", got);
    try std.testing.expectEqualStrings("https://torchlight.byteintlapi.com/search_api/web_search", fake.url[0..fake.url_len]);
    try std.testing.expectEqual(plugin.Http.Method.post, fake.method);
    try std.testing.expectEqual(@as(?u64, 30000), fake.timeout_ms);
    try std.testing.expectEqual(@as(u8, 0), fake.redirects);
    try std.testing.expectEqualStrings("{\"Query\":\"zig lang\",\"Count\":1,\"Filter\":{\"Sites\":\"a.com|b.com|c.com|d.com|e.com\",\"BlockHosts\":\"x.org\"},\"TimeRange\":\"OneYear\"}", sent(&fake));
    try std.testing.expectEqualStrings("Authorization: Bearer public-test-key\nContent-Type: application/json\n", sentHeaders(&fake));
}

test "P23-http-next searchinfinity missing key, status and business errors" {
    var f: Fake = .{};
    const m = try textOf(std.testing.allocator, &f, "searchinfinity", "", .{});
    defer std.testing.allocator.free(m);
    try std.testing.expectEqualStrings(
        \\Searchinfinity search failed (credential): Searchinfinity API key not found. Either:
        \\  1. Create 
        ++ ws_json ++
        \\ with { "searchinfinityApiKey": "your-key" }
        \\  2. Set SEARCHINFINITY_API_KEY environment variable
        \\Create a key at https://console.byteplus.com/search-infinity/api-key
    , m);
    try std.testing.expectEqual(@as(usize, 0), f.url_len);
    const p = "Searchinfinity search failed ";
    try expectText("searchinfinity", 500, "boom public-test-key", .{}, p ++ "(transient): Searchinfinity Search API error 500: boom [redacted]");
    try expectText("searchinfinity", 200, "x", .{}, p ++ "(invalid-response): Searchinfinity Search API returned invalid JSON: Unexpected token in JSON");
    try expectText("searchinfinity", 200, "{\"ResponseMetadata\":{\"Error\":{\"CodeN\":700901,\"Code\":\"invalid_api_key\",\"Message\":\"bad key\"}}}", .{}, p ++ "(auth): Searchinfinity Search API error 401: bad key (code 700901 invalid_api_key)");
    try expectText("searchinfinity", 200, "{\"ResponseMetadata\":{\"Error\":{\"CodeN\":10403,\"Code\":\"10403\",\"Message\":\"Quota exhausted\"}}}", .{}, p ++ "(quota): Searchinfinity Search API error 429: Quota exhausted (code 10403 10403)");
    try expectText("searchinfinity", 200, "{\"ResponseMetadata\":{\"Error\":{\"CodeN\":10403,\"Code\":\"10403\",\"Message\":\"nope\"}}}", .{}, p ++ "(auth): Searchinfinity Search API error 403: nope (code 10403 10403)");
    try expectText("searchinfinity", 200, "{\"ResponseMetadata\":{\"Error\":{\"CodeN\":10400,\"Message\":\"q\"}}}", .{}, p ++ "(invalid-request): Searchinfinity Search API error 400: q (code 10400 unknown)");
    try expectText("searchinfinity", 200, "{\"ResponseMetadata\":{\"Error\":{\"Code\":\"weird\"}}}", .{}, p ++ "(unknown): Searchinfinity Search API error unknown: unknown error (code weird)");
    // An Error with neither Code nor Message is not a business error (:186).
    try expectText("searchinfinity", 200, "{\"ResponseMetadata\":{\"Error\":{\"CodeN\":1}},\"Result\":null}", .{}, p ++ "(unknown): Searchinfinity Search API returned an unexpected response shape");
    try expectText("searchinfinity", 200, "{\"Result\":{}}", .{}, p ++ "(unknown): Searchinfinity Search API returned an unexpected response shape");
}

/// One credential-precedence case: `settings` is the loaded `web-search.json`
/// (null = no config), `env` the provider env var.
const Case = struct {
    id: []const u8,
    settings: ?[]const u8,
    env: []const u8,
    /// Expected `Authorization` header line, or null when none is sent.
    auth: ?[]const u8,
    /// Expected rendered text ("" = empty successful answer).
    text: []const u8 = "",
};

fn okReply(id: []const u8) []const u8 {
    if (std.mem.eql(u8, id, "anysearch")) return "{\"code\":0,\"data\":{\"results\":[],\"metadata\":{}}}";
    if (std.mem.eql(u8, id, "querit")) return "{\"error_code\":200,\"results\":{\"result\":[]}}";
    return "{\"Result\":{\"WebResults\":[]}}";
}

fn run(c: Case) !void {
    const a = std.testing.allocator;
    var fake: Fake = .{ .reply = okReply(c.id) };
    // The dir does not exist: a leaf that reopens web-search.json finds nothing.
    const got = try textWith(a, &fake, "/nonexistent-pz-test", c.settings, c.id, c.env, .{});
    defer a.free(got);
    try std.testing.expectEqualStrings(c.text, got);
    const h = sentHeaders(&fake);
    if (c.auth) |want| {
        try std.testing.expect(std.mem.startsWith(u8, h, want));
    } else if (std.mem.indexOf(u8, h, "Authorization") != null) {
        return error.TestUnexpectedResult;
    }
}

// credential-source.ts:84-88,152-191 with each source's `loadConfig().<id>ApiKey`
// and `process.env.<ID>_API_KEY`, read from the shared `ws.Config.settings`:
// a non-empty literal env value overrides a plain literal config value; a
// plain config value is used (trimmed) when env is blank; a blank/non-string
// config falls back to env; the special `$NAME` / `$$x` sources override env
// (`$NAME` reads that var, `$$x` escapes to the literal `$x`); an empty
// `$NAME` is a CredentialResolutionError.
test "P23-http-next literal env overrides literal config for anysearch, querit, searchinfinity" {
    const s = "{\"anysearchApiKey\":\" cfg-any \",\"queritApiKey\":\"cfg-q\",\"searchinfinityApiKey\":\"cfg-si\"}";
    try run(.{ .id = "anysearch", .settings = s, .env = "env-key", .auth = "Authorization: Bearer env-key\n" });
    try run(.{ .id = "querit", .settings = s, .env = "env-key", .auth = "Authorization: Bearer env-key\n" });
    try run(.{ .id = "searchinfinity", .settings = s, .env = "env-key", .auth = "Authorization: Bearer env-key\n" });
    // With env blank the (trimmed) literal config value is used.
    try run(.{ .id = "anysearch", .settings = s, .env = "  ", .auth = "Authorization: Bearer cfg-any\n" });
    try run(.{ .id = "querit", .settings = s, .env = "", .auth = "Authorization: Bearer cfg-q\n" });
    try run(.{ .id = "searchinfinity", .settings = s, .env = "", .auth = "Authorization: Bearer cfg-si\n" });
    // Special sources beat a non-empty env value: `$$` literal and `$NAME`.
    try run(.{ .id = "querit", .settings = "{\"queritApiKey\":\"$$cfg\"}", .env = "env-key", .auth = "Authorization: Bearer $cfg\n" });
    try run(.{ .id = "searchinfinity", .settings = "{\"searchinfinityApiKey\":\"${PZ_TEST_ALT_KEY}\"}", .env = "env-key", .auth = "Authorization: Bearer alt-key\n" });
    // `$!x` escapes to the literal `!x` (credential-source.ts:111-114).
    try run(.{ .id = "anysearch", .settings = "{\"anysearchApiKey\":\"$!cmd\"}", .env = "env-key", .auth = "Authorization: Bearer !cmd\n" });
    // A `!` source beats env too: an empty command is invalid-source before
    // anything runs (credential-source.ts:155-157); a malformed `$` source is
    // invalid-source (:185-187). Neither sends a request.
    try run(.{ .id = "querit", .settings = "{\"queritApiKey\":\"!  \"}", .env = "env-key", .auth = null, .text = "Querit search failed (credential): Querit credential resolution failed: invalid-source" });
    try run(.{ .id = "anysearch", .settings = "{\"anysearchApiKey\":\"$1bad\"}", .env = "env-key", .auth = null, .text = "Anysearch search failed (credential): AnySearch credential resolution failed: invalid-source" });
}

/// `sh.available` with `settings` as the loaded `web-search.json` and `key` as
/// the provider env var. No HTTP transport is wired: availability never fetches.
fn availableWith(id: []const u8, settings: ?[]const u8, key: []const u8) !bool {
    const alloc = std.testing.allocator;
    var env: plugin.WindowsEnv = .{ .entries = &.{
        .{ .key = "PI_CODING_AGENT_DIR", .value = "/nonexistent-pz-test" },
        .{ .key = envFor(id), .value = key },
    } };
    const ctx: plugin.Ctx = .{ .alloc = alloc, .env = env.env() };
    var parsed: ?std.json.Parsed(std.json.Value) = if (settings) |s| try std.json.parseFromSlice(std.json.Value, alloc, s, .{}) else null;
    defer if (parsed) |p| p.deinit();
    var config: ws.Config = .{};
    if (parsed) |*p| config.settings = &p.value;
    return sh.available(&ctx, &config, id);
}

// anysearch.ts isAnySearchAvailable: anonymous use is allowed, always true.
// querit.ts isQueritAvailable / searchinfinity.ts isSearchinfinityAvailable:
// `hasCredentialSource(loadConfig().<id>ApiKey, process.env.<ID>_API_KEY)` —
// a `!`/`$` source counts as configured without being executed or read.
test "P23-http-next availability follows pinned isXAvailable" {
    try std.testing.expect(try availableWith("anysearch", null, ""));
    try std.testing.expect(try availableWith("anysearch", "{\"anysearchApiKey\":\"!exit 1\"}", ""));
    // serply.ts:123-125, serpbase.ts:152-154, xcrawl.ts:64-66 share the rule.
    const pairs = [_][2][]const u8{
        .{ "serply", "serplyApiKey" },     .{ "serpbase", "serpbaseApiKey" },
        .{ "xcrawl", "xcrawlApiKey" },     .{ "querit", "queritApiKey" },
        .{ "searchinfinity", "searchinfinityApiKey" },
        // search1api.ts:91-97, valyu.ts:115-117, bocha.ts:148-150.
        .{ "search1api", "search1apiApiKey" }, .{ "valyu", "valyuApiKey" },
        .{ "bocha", "bochaApiKey" },
    };
    // Ids outside `handles` are never available here.
    try std.testing.expect(!try availableWith("brave", null, "env-key"));
    for (pairs) |pair| {
        const id = pair[0];
        const k = pair[1];
        try std.testing.expect(!try availableWith(id, null, ""));
        try std.testing.expect(!try availableWith(id, null, " \t "));
        try std.testing.expect(try availableWith(id, null, "env-key"));
        var buf: [96]u8 = undefined;
        // Blank or non-string configured value: not a source.
        try std.testing.expect(!try availableWith(id, try std.fmt.bufPrint(&buf, "{{\"{s}\":\"   \"}}", .{k}), ""));
        try std.testing.expect(!try availableWith(id, try std.fmt.bufPrint(&buf, "{{\"{s}\":42}}", .{k}), ""));
        // Literal configured key.
        try std.testing.expect(try availableWith(id, try std.fmt.bufPrint(&buf, "{{\"{s}\":\"cfg\"}}", .{k}), ""));
        // Special sources count without execution / lookup: a failing command and
        // an unset `$NAME` are still "available".
        try std.testing.expect(try availableWith(id, try std.fmt.bufPrint(&buf, "{{\"{s}\":\"!exit 1\"}}", .{k}), ""));
        try std.testing.expect(try availableWith(id, try std.fmt.bufPrint(&buf, "{{\"{s}\":\"$PZ_TEST_UNSET_KEY\"}}", .{k}), ""));
        try std.testing.expect(try availableWith(id, try std.fmt.bufPrint(&buf, "{{\"{s}\":\"$$lit\"}}", .{k}), ""));
        // Another provider's key is not this provider's key.
        try std.testing.expect(!try availableWith(id, "{\"anysearchApiKey\":\"cfg\"}", ""));
    }
}

test "P23-http-next availability OOM is clean" {
    const run_one = struct {
        fn f(alloc: std.mem.Allocator) !void {
            var env: plugin.WindowsEnv = .{ .entries = &.{.{ .key = "QUERIT_API_KEY", .value = "env-key" }} };
            const ctx: plugin.Ctx = .{ .alloc = alloc, .env = env.env() };
            var config: ws.Config = .{};
            _ = &config;
            _ = try sh.available(&ctx, &config, "querit");
        }
    }.f;
    try std.testing.checkAllAllocationFailures(std.testing.allocator, run_one, .{});
}

test "P23-http-next env fallback and credential sources from settings" {
    // No settings at all and blank / non-string config values fall back to env.
    try run(.{ .id = "querit", .settings = null, .env = "env-key", .auth = "Authorization: Bearer env-key\n" });
    try run(.{ .id = "querit", .settings = "{\"queritApiKey\":\"   \"}", .env = "env-key", .auth = "Authorization: Bearer env-key\n" });
    try run(.{ .id = "searchinfinity", .settings = "{\"searchinfinityApiKey\":42}", .env = "env-key", .auth = "Authorization: Bearer env-key\n" });
    // Another provider's key is not this provider's key.
    try run(.{ .id = "anysearch", .settings = "{\"queritApiKey\":\"cfg-q\"}", .env = "", .auth = null });
    // `$NAME` source and `$$` escape.
    try run(.{ .id = "anysearch", .settings = "{\"anysearchApiKey\":\"$PZ_TEST_ALT_KEY\"}", .env = "env-key", .auth = "Authorization: Bearer alt-key\n" });
    try run(.{ .id = "searchinfinity", .settings = "{\"searchinfinityApiKey\":\"$$lit\"}", .env = "env-key", .auth = "Authorization: Bearer $lit\n" });
    // An unset `$NAME` fails resolution; no request is sent.
    var fake: Fake = .{ .reply = okReply("querit") };
    const got = try textWith(std.testing.allocator, &fake, "/nonexistent-pz-test", "{\"queritApiKey\":\"$PZ_TEST_UNSET_KEY\"}", "querit", "env-key", .{});
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("Querit search failed (credential): Querit credential resolution failed: environment-empty", got);
    try std.testing.expectEqual(@as(usize, 0), fake.url_len);
}

/// Deterministic fixture for `checkAllAllocationFailures`: it counts `alloc`
/// calls in a dry run and then fails each index. The per-call arena first tries
/// to grow its node in place through the child's `rawResize`; for page-backed
/// (large) blocks of the test allocator that succeeds or not depending on the
/// neighbouring mappings, so the number of `alloc` calls can differ between the
/// dry run and the failing runs (NondeterministicMemoryUsage). Refusing in-place
/// growth makes every run take the same alloc path; shrinks, frees and every
/// alloc still go to the failing allocator, so no failure is hidden.
const NoGrow = struct {
    child: std.mem.Allocator,

    fn allocator(self: *NoGrow) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(ctx: *anyopaque, len: usize, al: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *NoGrow = @ptrCast(@alignCast(ctx));
        return self.child.rawAlloc(len, al, ra);
    }
    fn resize(ctx: *anyopaque, mem: []u8, al: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const self: *NoGrow = @ptrCast(@alignCast(ctx));
        if (new_len > mem.len) return false;
        return self.child.rawResize(mem, al, new_len, ra);
    }
    fn remap(ctx: *anyopaque, mem: []u8, al: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const self: *NoGrow = @ptrCast(@alignCast(ctx));
        if (new_len > mem.len) return null;
        return self.child.rawRemap(mem, al, new_len, ra);
    }
    fn free(ctx: *anyopaque, mem: []u8, al: std.mem.Alignment, ra: usize) void {
        const self: *NoGrow = @ptrCast(@alignCast(ctx));
        self.child.rawFree(mem, al, ra);
    }
};

fn oomRun(failing: std.mem.Allocator, id: []const u8, reply: []const u8) !void {
    var no_grow: NoGrow = .{ .child = failing };
    const a = no_grow.allocator();
    var fake: Fake = .{ .reply = reply };
    const got = try textOf(a, &fake, id, "k", .{ .domains = &.{"ziglang.org"} });
    a.free(got);
}

test "P23-http OOM never leaks or returns partial results" {
    const alloc = std.testing.allocator;
    try std.testing.checkAllAllocationFailures(alloc, oomRun, .{ "serply", "{\"results\":[{\"link\":\"https://ziglang.org/\",\"title\":\"Zig\",\"description\":\"A\"},{\"link\":\"https://ziglang.org/b\",\"title\":\"B\"}]}" });
    try std.testing.checkAllAllocationFailures(alloc, oomRun, .{ "serpbase", "{\"organic_results\":[{\"link\":\"https://ziglang.org/\",\"title\":\"Zig\"}]}" });
    try std.testing.checkAllAllocationFailures(alloc, oomRun, .{ "xcrawl", "{\"search_metadata\":{},\"organic_results\":[{\"link\":\"https://ziglang.org/\",\"title\":null}]}" });
    try std.testing.checkAllAllocationFailures(alloc, oomRun, .{ "xcrawl", "{\"search_metadata\":{\"status\":1}}" });
}

test "P23-http-next OOM anysearch, querit, searchinfinity" {
    const alloc = std.testing.allocator;
    try std.testing.checkAllAllocationFailures(alloc, oomRun, .{ "anysearch", "{\"code\":0,\"data\":{\"results\":[{\"title\":\"Zig\",\"url\":\"https://ziglang.org/\",\"snippet\":\"A\"}],\"metadata\":{}}}" });
    try std.testing.checkAllAllocationFailures(alloc, oomRun, .{ "anysearch", "{\"code\":0,\"data\":{\"results\":[{\"title\":1}],\"metadata\":{}}}" });
    try std.testing.checkAllAllocationFailures(alloc, oomRun, .{ "querit", "{\"error_code\":200,\"results\":{\"result\":[{\"url\":\"https://ziglang.org/\",\"snippet\":\" a  b \"}]}}" });
    try std.testing.checkAllAllocationFailures(alloc, oomRun, .{ "querit", "{\"error_code\":500,\"error_msg\":\"x\"}" });
    try std.testing.checkAllAllocationFailures(alloc, oomRun, .{ "searchinfinity", "{\"Result\":{\"WebResults\":[{\"Url\":\"https://ziglang.org/\",\"Title\":\"Z\",\"Summary\":\"s\"}]}}" });
    try std.testing.checkAllAllocationFailures(alloc, oomRun, .{ "searchinfinity", "{\"ResponseMetadata\":{\"Error\":{\"CodeN\":700429,\"Code\":\"700429\",\"Message\":\"m\"}}}" });
}
