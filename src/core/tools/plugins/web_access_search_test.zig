//! P23: the search providers of pi-web-access 0.33.0, pinned to the vendored
//! package (`.pi-ref/packages/pi-web-access@0.33.0/`). Each test drives
//! `web_access_search.search` through a fake `plugin.Http` and checks the wire
//! request (URL, method, auth, timeout, body) and the parsed answer the pinned
//! module produces. Public fake keys only.
const std = @import("std");
const oh = @import("ohsnap"){};
const plugin = @import("../plugin.zig");
const tools = @import("../../tools.zig");
const ws = @import("web_access_search.zig");
const sh = @import("web_access_search_http.zig");
const routes = @import("web_access_search_routes.zig");
const models = @import("web_access_search_models.zig");

/// The product builds the settings path with `std.fs.path.join`, which (like
/// node's `path.join`) uses the host separator: on Windows the pinned text
/// below reads `/nonexistent-pz-test\web-search.json`.
const ws_json = "/nonexistent-pz-test" ++ [_]u8{std.fs.path.sep} ++ "web-search.json";

/// 2023-11-14T22:13:20Z, the clock `run` hands the backends.
const pinned_now_ms: i64 = 1_700_000_000_000;

const Seen = struct {
    method: plugin.Http.Method,
    url: []const u8,
    auth: []const u8,
    timeout_ms: ?u64,
    body: []const u8,
};

const FakeHttp = struct {
    const Bind = plugin.Http.Bind(FakeHttp, fetch);
    http: plugin.Http = .{ .vt = &Bind.vt },
    status: u16 = 200,
    reply: []const u8,
    seen: std.ArrayList(Seen) = .empty,
    arena: std.heap.ArenaAllocator,

    fn fetch(self: *FakeHttp, alloc: std.mem.Allocator, req: plugin.Http.Request, _: ?*tools.CancelSrc) error{OutOfMemory}!plugin.Http.Reply {
        const a = self.arena.allocator();
        var auth: []const u8 = "";
        for (req.headers) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "authorization") or std.ascii.eqlIgnoreCase(h.name, "x-api-key")) auth = try a.dupe(u8, h.value);
        }
        try self.seen.append(a, .{ .method = req.method, .url = try a.dupe(u8, req.url), .auth = auth, .timeout_ms = req.timeout_ms, .body = try a.dupe(u8, req.body orelse "") });
        return .{ .response = .{ .final_url = null, .status = self.status, .content_type = null, .body = try alloc.dupe(u8, self.reply) } };
    }
};

const Run = struct {
    seen: []const Seen,
    text: []const u8,
};

fn run(arena: std.mem.Allocator, id: []const u8, env_key: []const u8, status: u16, reply: []const u8, opts: ws.Options) !Run {
    var fake: FakeHttp = .{ .status = status, .reply = reply, .arena = std.heap.ArenaAllocator.init(arena) };
    var env: plugin.WindowsEnv = .{ .entries = &.{
        .{ .key = "PI_CODING_AGENT_DIR", .value = "/nonexistent-pz-test" },
        .{ .key = env_key, .value = "public-test-key" },
    } };
    // A pinned clock: `valyu.ts:105-109` builds `start_date` from `Date.now()`.
    const ctx: plugin.Ctx = .{ .alloc = arena, .env = env.env(), .http = &fake.http, .now_ms = pinned_now_ms };
    const config: ws.Config = .{};
    const outcome = try ws.search(&ctx, &config, id, "zig lang", opts);
    const text = switch (outcome) {
        .ok => |r| r.answer,
        .failed => |f| try f.text(arena, ws.label(id)),
    };
    return .{ .seen = fake.seen.items, .text = text };
}

// serply.ts:136-170 — GET with X-Api-Key, site: folding, 60s bound.
test "P23-search serply GET folds domains and formats answer" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try run(arena.allocator(), "serply", "SERPLY_API_KEY", 200,
        \\{"results":[{"title":"Zig","link":"https://ziglang.org/","description":"A language"}]}
    , .{ .num_results = 3, .domains = &.{"ziglang.org"} });
    try oh.snap(@src(),
        \\core.tools.plugins.web_access_search_test.Run
        \\  .seen: []const core.tools.plugins.web_access_search_test.Seen
        \\    [0]: core.tools.plugins.web_access_search_test.Seen
        \\      .method: core.tools.plugin.Http.Method
        \\        .get
        \\      .url: []const u8
        \\        "https://api.serply.io/v1/search?q=zig+lang+site%3Aziglang.org&num=8"
        \\      .auth: []const u8
        \\        "public-test-key"
        \\      .timeout_ms: ?u64
        \\        60000
        \\      .body: []const u8
        \\        ""
        \\  .text: []const u8
        \\    "A language
        \\Source: Zig (https://ziglang.org/)"
    ).expectEqual(r);
}

// serply.ts:115-121 — `detail` envelope is an invalid response.
test "P23-search serply detail envelope is invalid-response" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try run(arena.allocator(), "serply", "SERPLY_API_KEY", 200, "{\"detail\":\"bad key\"}", .{});
    try std.testing.expectEqualStrings("Serply search failed (invalid-response): Serply returned invalid response: bad key", r.text);
}

// serpbase.ts:160-209 — api_key query param, error status text.
test "P23-search serpbase error status keeps pinned text redacted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try run(arena.allocator(), "serpbase", "SERPBASE_API_KEY", 429, "slow down public-test-key", .{});
    try std.testing.expectEqualStrings("SerpBase search failed (quota): SerpBase API error 429: slow down [redacted]", r.text);
}

// xcrawl.ts:160-237 — POST {engine,q}, metadata status must be completed.
test "P23-search xcrawl request and organic parse" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try run(arena.allocator(), "xcrawl", "XCRAWL_API_KEY", 200,
        \\{"search_metadata":{"status":"completed"},"organic_results":[{"title":null,"link":"https://ziglang.org/","snippet":"Zig"}]}
    , .{});
    try oh.snap(@src(),
        \\core.tools.plugins.web_access_search_test.Run
        \\  .seen: []const core.tools.plugins.web_access_search_test.Seen
        \\    [0]: core.tools.plugins.web_access_search_test.Seen
        \\      .method: core.tools.plugin.Http.Method
        \\        .post
        \\      .url: []const u8
        \\        "https://run.xcrawl.com/v1/serp"
        \\      .auth: []const u8
        \\        "Bearer public-test-key"
        \\      .timeout_ms: ?u64
        \\        60000
        \\      .body: []const u8
        \\        "{"engine":"google_search","q":"zig lang"}"
        \\  .text: []const u8
        \\    "Zig
        \\Source: https://ziglang.org/ (https://ziglang.org/)"
    ).expectEqual(r);
}

// anysearch.ts:76-110 — code must be 0.
test "P23-search anysearch nonzero code is invalid-response" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try run(arena.allocator(), "anysearch", "ANYSEARCH_API_KEY", 200, "{\"code\":5}", .{});
    try std.testing.expectEqualStrings("Anysearch search failed (invalid-response): AnySearch API returned invalid response: expected code 0", r.text);
}

// querit.ts assertApiSuccess — error_code must be 200.
test "P23-search querit business error code" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try run(arena.allocator(), "querit", "QUERIT_API_KEY", 200, "{\"error_code\":401,\"error_msg\":\"bad\"}", .{ .recency = .week });
    try std.testing.expectEqual(@as(usize, 1), r.seen.len);
    try std.testing.expectEqualStrings("{\"query\":\"zig lang\",\"count\":5,\"filters\":{\"timeRange\":{\"date\":\"w1\"}}}", r.seen[0].body);
    try std.testing.expectEqualStrings("Querit search failed (auth): Querit Search API returned error 401: bad", r.text);
}

// searchinfinity.ts businessErrorStatus — 700429 maps to quota.
test "P23-search searchinfinity business error maps to quota" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try run(arena.allocator(), "searchinfinity", "SEARCHINFINITY_API_KEY", 200,
        \\{"ResponseMetadata":{"Error":{"CodeN":700429,"Code":"700429","Message":"too many"}}}
    , .{});
    try std.testing.expectEqual(@as(usize, 1), r.seen.len);
    try std.testing.expectEqual(@as(?u64, 30000), r.seen[0].timeout_ms);
    try std.testing.expectEqualStrings("Searchinfinity search failed (quota): Searchinfinity Search API error 429: too many (code 700429 700429)", r.text);
}

// search1api.ts:118-127 `buildSearchBody` + :149-162 `mapSearchResults`:
// `POST https://api.search1api.com/search` with `Authorization: Bearer` and a
// 60s bound, body
// `{"query":…,"max_results":5,"crawl_results":0,"include_sites":["ziglang.org"],
//   "exclude_sites":["spam.com"],"time_range":"day"}` (`crawl_results` is
// `includeContent ? numResults : 0`, the site lists are the normalized
// `domainFilter`, `time_range` is `recencyFilter` verbatim). A result whose
// `link` is not a non-empty string after trimming is dropped; `title` is
// trimmed (falling back to the url) and `snippet` is collapsed to "a b".
test "P23-search search1api sends the pinned body and maps results" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try run(arena.allocator(), "search1api", "SEARCH1API_KEY", 200,
        \\{"results":[{"title":" Zig ","link":" https://ziglang.org/ ","snippet":"a\n  b"},{"link":"   "},{"link":42,"title":"x"},7]}
    , .{ .domains = &.{ "ziglang.org", "-spam.com" }, .recency = .day });
    try std.testing.expectEqual(@as(usize, 1), r.seen.len);
    try std.testing.expectEqual(plugin.Http.Method.post, r.seen[0].method);
    try std.testing.expectEqualStrings("https://api.search1api.com/search", r.seen[0].url);
    try std.testing.expectEqualStrings("Bearer public-test-key", r.seen[0].auth);
    try std.testing.expectEqual(@as(?u64, 60000), r.seen[0].timeout_ms);
    try std.testing.expectEqualStrings(
        "{\"query\":\"zig lang\",\"max_results\":5,\"crawl_results\":0,\"include_sites\":[\"ziglang.org\"],\"exclude_sites\":[\"spam.com\"],\"time_range\":\"day\"}",
        r.seen[0].body,
    );
    try std.testing.expectEqualStrings("a b\nSource: Zig (https://ziglang.org/)", r.text);
}

// valyu.ts:131-141 `parseResponse`: the envelope must be an object, its
// `success` must be `true` and `results` must be an array; each violation is
// thrown as `Valyu API returned invalid response: <detail>` (`:96-98`), which
// `classifyProviderError` (gemini-search.ts:361) files as invalid-response. The
// request itself is pinned too: `POST https://api.valyu.ai/v1/search`, `x-api-key`
// + Accept, 60s, body `{"query","max_num_results",…}` with no site lists when
// `domainFilter` is empty (`valyu.ts:139`, :76-79).
test "P23-search valyu failure envelope is invalid-response" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try run(arena.allocator(), "valyu", "VALYU_API_KEY", 200, "{\"success\":false,\"error\":\"nope\"}", .{});
    try std.testing.expectEqual(@as(usize, 1), r.seen.len);
    try std.testing.expectEqual(plugin.Http.Method.post, r.seen[0].method);
    try std.testing.expectEqualStrings("https://api.valyu.ai/v1/search", r.seen[0].url);
    // The fake records `x-api-key` as the auth header.
    try std.testing.expectEqualStrings("public-test-key", r.seen[0].auth);
    try std.testing.expectEqual(@as(?u64, 60000), r.seen[0].timeout_ms);
    try std.testing.expectEqualStrings("{\"query\":\"zig lang\",\"max_num_results\":5}", r.seen[0].body);
    try std.testing.expectEqualStrings("Valyu search failed (invalid-response): Valyu API returned invalid response: expected success true", r.text);
}

// valyu.ts:104-113 `recencyToStartDate` + :76-92 `mapDomainFilter` + :160-176:
// `start_date` is the ISO date `days` before now (pinned clock: 2023-11-14), the
// site lists keep their normalized, deduped hosts in first-seen order, the
// snippet prefers `content` (collapsed, <=4000) over `description` (<=2500) and
// both are cut to 2500; `title` falls back to `Source <n>`; the loop stops at
// `maxResults` (`:175`).
test "P23-search valyu body, domain lists, start date and mapping" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try run(arena.allocator(), "valyu", "VALYU_API_KEY", 200,
        \\{"success":true,"results":[{"title":" ","url":" https://ziglang.org/ ","content":" c\n 1 ","description":"d"},{"description":"only","url":"https://b.org/"},{"url":"  "},{"title":"T","url":"https://c.org/"}]}
    , .{ .num_results = 2, .recency = .day, .domains = &.{ "ZigLang.org", "-spam.com", "ziglang.org" } });
    try std.testing.expectEqual(@as(usize, 1), r.seen.len);
    try std.testing.expectEqualStrings(
        "{\"query\":\"zig lang\",\"max_num_results\":2,\"included_sources\":[\"ziglang.org\"],\"excluded_sources\":[\"spam.com\"],\"start_date\":\"2023-11-13\"}",
        r.seen[0].body,
    );
    try std.testing.expectEqualStrings("c 1\nSource: Source 1 (https://ziglang.org/)\n\nonly\nSource: Source 2 (https://b.org/)", r.text);
}

// duckduckgo.ts — keyless HTML scrape, ads skipped, uddg decoded.
test "P23-search duckduckgo parses html results" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try run(arena.allocator(), "duckduckgo", "UNUSED", 200,
        \\<div class="result result--ad"><a class="result__a" href="https://ads.example/">Ad</a></div>
        \\<div class="result"><a class="result__a" href="//duckduckgo.com/l/?uddg=https%3A%2F%2Fziglang.org%2F&rut=x">Zig &amp; co</a><a class="result__snippet">Fast</a></div>
    , .{});
    try std.testing.expectEqual(@as(usize, 1), r.seen.len);
    try std.testing.expectEqual(@as(?u64, 30000), r.seen[0].timeout_ms);
    try std.testing.expectEqualStrings("https://html.duckduckgo.com/html/?q=zig+lang", r.seen[0].url);
    try std.testing.expectEqualStrings("Fast\nSource: Zig & co (https://ziglang.org/)", r.text);
}

// bocha.ts:113-150: `parseSearchResponse` rejects a `code` that `Number(code)`
// does not read as 200 with `Bocha API returned invalid response: code
// <String(code)>: <firstString(msg) ?? "unknown error">` (:52-55, :186-195),
// which classifies as invalid-response.
test "P23-search bocha failure envelope is invalid-response" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try run(arena.allocator(), "bocha", "BOCHA_API_KEY", 200, "{\"code\":403,\"msg\":\"denied\"}", .{});
    try std.testing.expectEqual(@as(usize, 1), r.seen.len);
    try std.testing.expectEqual(plugin.Http.Method.post, r.seen[0].method);
    try std.testing.expectEqualStrings("https://api.bochaai.com/v1/web-search", r.seen[0].url);
    try std.testing.expectEqualStrings("Bearer public-test-key", r.seen[0].auth);
    try std.testing.expectEqual(@as(?u64, 60000), r.seen[0].timeout_ms);
    try std.testing.expectEqualStrings("{\"query\":\"zig lang\",\"count\":5,\"freshness\":\"noLimit\",\"summary\":true}", r.seen[0].body);
    try std.testing.expectEqualStrings("Bocha search failed (invalid-response): Bocha API returned invalid response: code 403: denied", r.text);
}

// bocha.ts:106-111 `mapFreshness`, :170 `JSON.stringify` body,
// :125-147 `parseSearchResponse` (`url|link|href`, `title|name` falling back to
// the url, `summary|snippet|description|content`) and :193 `passesDomainFilters`
// then `.slice(0, numResults)` — the filter runs before the cut.
test "P23-search bocha body, freshness, mapping and domain filtering" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try run(arena.allocator(), "bocha", "BOCHA_API_KEY", 200,
        \\{"data":{"webPages":{"value":[{"url":"https://ziglang.org/","title":" Zig ","summary":" s "},{"link":"https://spam.com/x","name":"S"},{"href":"https://other.com/","description":"o"},{"url":"https://skip.com/","title":"X"}]}}}
    , .{ .num_results = 2, .recency = .month, .domains = &.{ "-spam.com", "-skip.com" } });
    try std.testing.expectEqual(@as(usize, 1), r.seen.len);
    try std.testing.expectEqualStrings("{\"query\":\"zig lang\",\"count\":2,\"freshness\":\"oneMonth\",\"summary\":true}", r.seen[0].body);
    try std.testing.expectEqualStrings("s\nSource: Zig (https://ziglang.org/)\n\no\nSource: https://other.com/ (https://other.com/)", r.text);
}

// parallel-mcp.ts callParallelMcp — 429 message names the config path.
test "P23-search parallel-mcp rate limit text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try run(arena.allocator(), "parallel-mcp", "PARALLEL_API_KEY", 429, "later", .{});
    try std.testing.expectEqual(@as(usize, 1), r.seen.len);
    try std.testing.expectEqualStrings("Bearer public-test-key", r.seen[0].auth);
    try std.testing.expectEqualStrings("Parallel MCP search failed (quota): Parallel MCP rate limit reached (429). Add parallelApiKey to " ++ ws_json ++ " or set PARALLEL_API_KEY for higher limits: later", r.text);
}

// Every id the router publishes is answered by a backend: one of the three
// backend modules claims it, or it has a plain-HTTP requirement of its own
// (12 ids). No published id is refused as unported any more — `search1api`,
// `valyu` and `bocha` are the last three to gain a `Provider` arm — so each of
// them answers its own minimal success envelope with exactly one request.
test "P23-search every published id is routed and the last three answer" {
    for (ws.ids) |id| {
        const claimed = sh.handles(id) or routes.handles(id) or models.handles(id);
        try std.testing.expect(claimed or ws.requirement(id) != null);
    }
    // 9 + 7 + 5 + 12 = the 33 ids of `RESOLVED_SEARCH_PROVIDERS`
    // (gemini-search.ts:48).
    var claimed_count: usize = 0;
    for (ws.ids) |id| {
        if (sh.handles(id) or routes.handles(id) or models.handles(id)) claimed_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 21), claimed_count);
    const answered = [_]struct { id: []const u8, env: []const u8, reply: []const u8 }{
        .{ .id = "search1api", .env = "SEARCH1API_KEY", .reply = "{\"results\":[]}" },
        .{ .id = "valyu", .env = "VALYU_API_KEY", .reply = "{\"success\":true,\"results\":[]}" },
        .{ .id = "bocha", .env = "BOCHA_API_KEY", .reply = "{\"data\":{\"webPages\":{\"value\":[]}}}" },
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for (answered) |case| {
        const r = try run(arena.allocator(), case.id, case.env, 200, case.reply, .{});
        try std.testing.expectEqual(@as(usize, 1), r.seen.len);
        try std.testing.expectEqualStrings("", r.text);
    }
}
