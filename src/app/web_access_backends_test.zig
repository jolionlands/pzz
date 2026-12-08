//! Row P23: the `pi-web-access` search backends over the real transport.
//!
//! Each case stands a loopback stub (`src/test/http_mock.zig`) where the
//! provider's endpoint would be, hands the handler a fake credential through
//! `Ctx.env`, and asserts the package's own request: the method, the target,
//! the auth header, the body, the parsed result and the retained record. No
//! case touches a real network, and the fake key never reaches a result.
const std = @import("std");
const plugin = @import("../core/tools/plugin.zig");
const web_access = @import("../core/tools/plugins/web_access.zig");
const providers = @import("../core/tools/plugins/web_access_search.zig");
const http_mock = @import("../test/http_mock.zig");
const plugin_http = @import("plugin_http.zig");

const Allocator = std.mem.Allocator;

test {
    _ = @import("web_access_curator_test.zig");
}

/// A credential the test invents. Nothing outside this file has it.
const fake_key = "fake-p23-key-not-a-credential";

const Case = struct {
    /// The provider id (`gemini-search.ts:48`).
    id: []const u8,
    /// The environment variable the package reads for this provider.
    env: []const u8,
    /// The path the stub listens on, appended to its loopback URL.
    base_path: []const u8,
    /// The method and the request target the package's module sends.
    method: []const u8,
    target_prefix: []const u8,
    /// The auth header the package sets, or `""` when it has none.
    header: []const u8 = "",
    /// The value the header carries, minus the fake key.
    header_prefix: []const u8 = "",
    /// A substring the request body must carry, or `""` for a GET.
    body_contains: []const u8 = "",
    /// The provider's response, in the shape its module parses.
    response: []const u8,
    /// The result title the tool's text must list (empty when the provider's
    /// items carry no title, as Perplexity's citations do not).
    title: []const u8,
    /// Text that must appear somewhere in the result, beyond the sources.
    also: []const u8 = "",
};

const cases = [_]Case{
    // `brave.ts:145-171`: `GET /res/v1/web/search?q=&count=`,
    // `X-Subscription-Token`.
    .{
        .id = "brave",
        .env = "BRAVE_API_KEY",
        .base_path = "/res/v1/web/search",
        .method = "GET",
        .target_prefix = "/res/v1/web/search?q=zig&count=5",
        .header = "x-subscription-token",
        .response = "{\"web\":{\"results\":[{\"title\":\"Brave One\",\"url\":\"https://one.example/a\",\"description\":\"first\"}]}}",
        .title = "Brave One",
    },
    // `exa.ts:125-135`, `:93-98`: `POST /search`, `x-api-key`.
    .{
        .id = "exa",
        .env = "EXA_API_KEY",
        .base_path = "/search",
        .method = "POST",
        .target_prefix = "/search",
        .header = "x-api-key",
        .body_contains = "\"query\":\"zig\"",
        .response = "{\"results\":[{\"title\":\"Exa One\",\"url\":\"https://one.example/a\",\"text\":\"first\"}]}",
        .title = "Exa One",
    },
    // `tavily.ts:12,156-166,228-235`: `POST /search`, `Authorization: Bearer`.
    .{
        .id = "tavily",
        .env = "TAVILY_API_KEY",
        .base_path = "/search",
        .method = "POST",
        .target_prefix = "/search",
        .header = "authorization",
        .header_prefix = "Bearer ",
        .body_contains = "\"search_depth\":\"basic\"",
        .response = "{\"answer\":\"tavily answer\",\"results\":[{\"title\":\"Tavily One\",\"url\":\"https://one.example/a\",\"content\":\"first\"}]}",
        .title = "Tavily One",
    },
    // `perplexity.ts:144-176`: `POST /chat/completions`, model `sonar`.
    .{
        .id = "perplexity",
        .env = "PERPLEXITY_API_KEY",
        .base_path = "/chat/completions",
        .method = "POST",
        .target_prefix = "/chat/completions",
        .header = "authorization",
        .header_prefix = "Bearer ",
        .body_contains = "\"model\":\"sonar\"",
        .response = "{\"choices\":[{\"message\":{\"content\":\"perplexity answer\"}}],\"citations\":[\"https://one.example/a\"]}",
        .title = "",
        .also = "perplexity answer",
    },
    // `firecrawl.ts:286-293`: `POST <base>/v2/search`.
    .{
        .id = "firecrawl",
        .env = "FIRECRAWL_BASE_URL",
        .base_path = "",
        .method = "POST",
        .target_prefix = "/v2/search",
        .header = "authorization",
        .header_prefix = "Bearer ",
        .body_contains = "\"query\":\"zig\"",
        .response = "{\"success\":true,\"data\":{\"web\":[{\"title\":\"Firecrawl One\",\"url\":\"https://one.example/a\",\"description\":\"first\"}]}}",
        .title = "Firecrawl One",
    },
    // `jina-search.ts:104-114,217-224`: `GET /<query>?count=`.
    .{
        .id = "jina",
        .env = "JINA_API_KEY",
        .base_path = "",
        .method = "GET",
        .target_prefix = "/zig?count=5",
        .header = "authorization",
        .header_prefix = "Bearer ",
        .response = "{\"code\":200,\"data\":[{\"title\":\"Jina One\",\"url\":\"https://one.example/a\",\"description\":\"first\"}]}",
        .title = "Jina One",
    },
    // `searxng.ts:178-199`: `GET <base>/search?q=&format=json`, no auth.
    .{
        .id = "searxng",
        .env = "SEARXNG_BASE_URL",
        .base_path = "",
        .method = "GET",
        .target_prefix = "/search?q=zig&format=json",
        .response = "{\"results\":[{\"title\":\"SearXNG One\",\"url\":\"https://one.example/a\",\"content\":\"first\"}]}",
        .title = "SearXNG One",
    },
    // `serper.ts:137-144`: `POST /search`, `X-API-KEY`.
    .{
        .id = "serper",
        .env = "SERPER_API_KEY",
        .base_path = "/search",
        .method = "POST",
        .target_prefix = "/search",
        .header = "x-api-key",
        .body_contains = "\"q\":\"zig\"",
        .response = "{\"organic\":[{\"title\":\"Serper One\",\"link\":\"https://one.example/a\",\"snippet\":\"first\"}]}",
        .title = "Serper One",
    },
    // `serpapi.ts:136-149`: `GET /search.json?engine=google&q=&api_key=`.
    .{
        .id = "serpapi",
        .env = "SERPAPI_KEY",
        .base_path = "/search.json",
        .method = "GET",
        .target_prefix = "/search.json?engine=google&q=zig&api_key=",
        .response = "{\"organic_results\":[{\"title\":\"SerpApi One\",\"link\":\"https://one.example/a\",\"snippet\":\"first\"}]}",
        .title = "SerpApi One",
    },
    // `you.ts:9,105-110`: `POST /v1/search`, `X-API-Key`.
    .{
        .id = "you",
        .env = "YDC_API_KEY",
        .base_path = "/v1/search",
        .method = "POST",
        .target_prefix = "/v1/search",
        .header = "x-api-key",
        .body_contains = "\"count\":5",
        .response = "{\"results\":{\"web\":[{\"title\":\"You One\",\"url\":\"https://one.example/a\",\"description\":\"first\"}]}}",
        .title = "You One",
    },
    // `kagi.ts:160-168`: `POST /api/v1/search`, `Authorization: Bearer`.
    .{
        .id = "kagi",
        .env = "KAGI_API_KEY",
        .base_path = "/api/v1/search",
        .method = "POST",
        .target_prefix = "/api/v1/search",
        .header = "authorization",
        .header_prefix = "Bearer ",
        .body_contains = "\"limit\":5",
        .response = "{\"data\":[{\"t\":0,\"title\":\"Kagi One\",\"url\":\"https://one.example/a\",\"snippet\":\"first\"}]}",
        .title = "Kagi One",
    },
    // `ollama.ts:134-142`: `POST /api/web_search`, `Authorization: Bearer`.
    .{
        .id = "ollama",
        .env = "OLLAMA_API_KEY",
        .base_path = "/api/web_search",
        .method = "POST",
        .target_prefix = "/api/web_search",
        .header = "authorization",
        .header_prefix = "Bearer ",
        .body_contains = "\"max_results\":5",
        .response = "{\"results\":[{\"title\":\"Ollama One\",\"url\":\"https://one.example/a\",\"content\":\"first\"}]}",
        .title = "Ollama One",
    },
};

const Env = struct {
    name: []const u8,
    value: []const u8,

    fn get(context: ?*const anyopaque, name: []const u8) ?[]const u8 {
        const self: *const @This() = @ptrCast(@alignCast(context.?));
        return if (std.mem.eql(u8, name, self.name)) self.value else null;
    }
};

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn headerValue(request: []const u8, name: []const u8) ?[]const u8 {
    var pos: usize = 0;
    const first_end = std.mem.indexOf(u8, request, "\r\n") orelse return null;
    pos = first_end + 2;
    while (pos < request.len) {
        const end = std.mem.indexOfPos(u8, request, pos, "\r\n") orelse return null;
        if (end == pos) return null;
        const line = request[pos..end];
        if (std.mem.indexOfScalar(u8, line, ':')) |sep| {
            const got = std.mem.trim(u8, line[0..sep], " \t");
            if (std.ascii.eqlIgnoreCase(got, name)) return std.mem.trim(u8, line[sep + 1 ..], " \t");
        }
        pos = end + 2;
    }
    return null;
}

/// One backend end to end: the request the package's module sends, the result
/// the tool lists, and the record it retains.
fn runCase(alloc: Allocator, case: Case) !void {
    var resps = [_]http_mock.Response{.{
        .status = "200 OK",
        .headers = &.{"Content-Type: application/json"},
        .body = case.response,
    }};
    var server = try http_mock.Server.initSeqOwned(alloc, &resps);
    defer server.deinit();
    const thread = try server.spawn();
    const url = try server.urlAlloc(alloc, case.base_path);
    defer alloc.free(url);

    var client: plugin_http.Client = .{};
    var store = web_access.Store.init(alloc);
    defer store.deinit();
    const at = providers.indexOf(case.id) orelse return error.TestUnexpectedResult;
    store.config.base[at] = url;
    var env: Env = .{ .name = case.env, .value = fake_key };
    const ctx: plugin.Ctx = .{
        .alloc = alloc,
        .http = &client.http,
        .env = .{ .context = &env, .get_fn = Env.get },
        .web_access = &store,
        .now_ms = 1_700_000_000_000,
    };

    var args_buf: [128]u8 = undefined;
    const args_text = try std.fmt.bufPrint(&args_buf, "{{\"query\":\"zig\",\"provider\":\"{s}\"}}", .{case.id});
    var call = try std.json.parseFromSlice(std.json.Value, alloc, args_text, .{});
    defer call.deinit();
    const outcome = try web_access.search.handler(&ctx, call.value);
    defer outcome.deinit(alloc);
    try server.join(thread);

    // The request the provider's module makes.
    if (server.requestCount() != 1) {
        std.debug.print("P23 case {s}: {d} request(s), tool text: {s}\n", .{ case.id, server.requestCount(), outcome.text });
        return error.TestUnexpectedResult;
    }
    const raw = server.request(0);
    var line_buf: [256]u8 = undefined;
    const want_line = try std.fmt.bufPrint(&line_buf, "{s} {s}", .{ case.method, case.target_prefix });
    try std.testing.expect(std.mem.startsWith(u8, raw, want_line));
    if (case.header.len != 0) {
        const value = headerValue(raw, case.header) orelse return error.TestUnexpectedResult;
        var value_buf: [256]u8 = undefined;
        const want_value = try std.fmt.bufPrint(&value_buf, "{s}{s}", .{ case.header_prefix, fake_key });
        try std.testing.expectEqualStrings(want_value, value);
    }
    if (case.body_contains.len != 0) {
        try std.testing.expect(std.mem.indexOf(u8, raw, case.body_contains) != null);
    }

    // The result is the package's shape: the numbered sources, then the
    // responseId guidance `buildSearchReturn` appends (`index.ts:1450-1462`).
    try std.testing.expect(!outcome.is_err);
    var provider_buf: [256]u8 = undefined;
    const want_provider = try std.fmt.bufPrint(&provider_buf, "**Provider:** {s}\n\n", .{case.id});
    try std.testing.expect(std.mem.startsWith(u8, outcome.text, want_provider));
    var title_buf: [256]u8 = undefined;
    const want_source = try std.fmt.bufPrint(&title_buf, "1. {s}\n   https://one.example/a", .{case.title});
    if (std.mem.indexOf(u8, outcome.text, want_source) == null) {
        std.debug.print("P23 case {s}: missing {s}; text: {s}\n", .{ case.id, want_source, outcome.text });
        return error.TestUnexpectedResult;
    }
    try std.testing.expect(std.mem.indexOf(u8, outcome.text, "Full search results are stored as responseId \"") != null);
    // The key never reaches the text or the details.
    try std.testing.expect(std.mem.indexOf(u8, outcome.text, fake_key) == null);
    if (case.also.len != 0) try std.testing.expect(std.mem.indexOf(u8, outcome.text, case.also) != null);
    if (outcome.details_json) |details| try std.testing.expect(std.mem.indexOf(u8, details, fake_key) == null);

    // The record is retained, and `get_search_content` reads it back.
    const details = try std.json.parseFromSlice(std.json.Value, alloc, outcome.details_json.?, .{});
    defer details.deinit();
    const search_id = details.value.object.get("searchId").?.string;
    try std.testing.expect(store.find(search_id) != null);
    const read_args = try std.fmt.allocPrint(alloc, "{{\"responseId\":\"{s}\",\"queryIndex\":0}}", .{search_id});
    defer alloc.free(read_args);
    var read = try std.json.parseFromSlice(std.json.Value, alloc, read_args, .{});
    defer read.deinit();
    const got = try web_access.get_search_content.handler(&ctx, read.value);
    defer got.deinit(alloc);
    try std.testing.expect(!got.is_err);
    try std.testing.expect(std.mem.startsWith(u8, got.text, "## Results for: \"zig\"\n\n"));
    try std.testing.expect(std.mem.indexOf(u8, got.text, case.title) != null);
    try std.testing.expect(std.mem.indexOf(u8, got.text, fake_key) == null);
}

test "P23 backends: each implemented provider's endpoint, auth, body and result" {
    for (cases) |case| try runCase(std.testing.allocator, case);
}

test "P23 backends: a provider without its key answers the package's own text and sends nothing" {
    const alloc = std.testing.allocator;
    var resps = [_]http_mock.Response{.{}};
    var server = try http_mock.Server.initSeqOwned(alloc, &resps);
    defer server.deinit();
    const thread = try server.spawn();
    const url = try server.urlAlloc(alloc, "/res/v1/web/search");
    defer alloc.free(url);
    var client: plugin_http.Client = .{};
    var store = web_access.Store.init(alloc);
    defer store.deinit();
    store.config.base[providers.indexOf("brave").?] = url;
    var env: Env = .{ .name = "BRAVE_API_KEY", .value = "" };
    const ctx: plugin.Ctx = .{
        .alloc = alloc,
        .http = &client.http,
        .env = .{ .context = &env, .get_fn = Env.get },
        .web_access = &store,
        .now_ms = 1_700_000_000_000,
    };
    var call = try std.json.parseFromSlice(std.json.Value, alloc, "{\"query\":\"zig\",\"provider\":\"brave\"}", .{});
    defer call.deinit();
    const outcome = try web_access.search.handler(&ctx, call.value);
    defer outcome.deinit(alloc);
    try server.join(thread);
    try std.testing.expectEqual(@as(usize, 0), server.requestCount());
    // `brave.ts:120-126`, with the run's config path.
    try std.testing.expect(std.mem.indexOf(u8, outcome.text, "Brave Search API key not found. Either:\n  1. Create ") != null);
    try std.testing.expect(std.mem.indexOf(u8, outcome.text, "web-search.json with { \"braveApiKey\": \"your-key\" }") != null);
    try std.testing.expect(std.mem.indexOf(u8, outcome.text, "2. Set BRAVE_API_KEY environment variable") != null);
    try std.testing.expect(std.mem.indexOf(u8, outcome.text, "search failed (credential)") != null);
}

test "P23 backends: a failed request is readable with the package's kind and status" {
    const alloc = std.testing.allocator;
    var resps = [_]http_mock.Response{.{ .status = "429 Too Many Requests", .body = "slow down" }};
    var server = try http_mock.Server.initSeqOwned(alloc, &resps);
    defer server.deinit();
    const thread = try server.spawn();
    const url = try server.urlAlloc(alloc, "/search");
    defer alloc.free(url);
    var client: plugin_http.Client = .{};
    var store = web_access.Store.init(alloc);
    defer store.deinit();
    store.config.base[providers.indexOf("tavily").?] = url;
    var env: Env = .{ .name = "TAVILY_API_KEY", .value = fake_key };
    const ctx: plugin.Ctx = .{
        .alloc = alloc,
        .http = &client.http,
        .env = .{ .context = &env, .get_fn = Env.get },
        .web_access = &store,
        .now_ms = 1_700_000_000_000,
    };
    var call = try std.json.parseFromSlice(std.json.Value, alloc, "{\"query\":\"zig\",\"provider\":\"tavily\"}", .{});
    defer call.deinit();
    const outcome = try web_access.search.handler(&ctx, call.value);
    defer outcome.deinit(alloc);
    try server.join(thread);
    try std.testing.expect(!outcome.is_err);
    // `gemini-search.ts:78-90`: `<provider> search failed (<kind>): <message>`,
    // and 429 is `quota` (`:271-320`).
    try std.testing.expect(std.mem.indexOf(u8, outcome.text, "Error: Tavily search failed (quota): HTTP 429: slow down") != null);
    try std.testing.expect(std.mem.indexOf(u8, outcome.text, fake_key) == null);
}

test "P23 backends: a JSON body pz cannot read is an invalid-response failure" {
    const alloc = std.testing.allocator;
    var resps = [_]http_mock.Response{.{ .status = "200 OK", .headers = &.{"Content-Type: application/json"}, .body = "not json" }};
    var server = try http_mock.Server.initSeqOwned(alloc, &resps);
    defer server.deinit();
    const thread = try server.spawn();
    const url = try server.urlAlloc(alloc, "/api/web_search");
    defer alloc.free(url);
    var client: plugin_http.Client = .{};
    var store = web_access.Store.init(alloc);
    defer store.deinit();
    store.config.base[providers.indexOf("ollama").?] = url;
    var env: Env = .{ .name = "OLLAMA_API_KEY", .value = fake_key };
    const ctx: plugin.Ctx = .{
        .alloc = alloc,
        .http = &client.http,
        .env = .{ .context = &env, .get_fn = Env.get },
        .web_access = &store,
        .now_ms = 1_700_000_000_000,
    };
    var call = try std.json.parseFromSlice(std.json.Value, alloc, "{\"query\":\"zig\",\"provider\":\"ollama\"}", .{});
    defer call.deinit();
    const outcome = try web_access.search.handler(&ctx, call.value);
    defer outcome.deinit(alloc);
    try server.join(thread);
    try std.testing.expect(std.mem.indexOf(u8, outcome.text, "Ollama returned invalid response") != null);
}

test "P23 fetch_content: a raw fetch is the body, retained as a fetch record" {
    const alloc = std.testing.allocator;
    var resps = [_]http_mock.Response{.{ .status = "200 OK", .headers = &.{"Content-Type: text/plain"}, .body = "the page's text" }};
    var server = try http_mock.Server.initSeqOwned(alloc, &resps);
    defer server.deinit();
    const thread = try server.spawn();
    const url = try server.urlAlloc(alloc, "/page");
    defer alloc.free(url);
    var client: plugin_http.Client = .{};
    var store = web_access.Store.init(alloc);
    defer store.deinit();
    const ctx: plugin.Ctx = .{
        .alloc = alloc,
        .http = &client.http,
        .web_access = &store,
        .now_ms = 1_700_000_000_000,
    };
    const args_text = try std.fmt.allocPrint(alloc, "{{\"url\":\"{s}\",\"mode\":\"raw\"}}", .{url});
    defer alloc.free(args_text);
    var call = try std.json.parseFromSlice(std.json.Value, alloc, args_text, .{});
    defer call.deinit();
    const outcome = try web_access.fetch_content.handler(&ctx, call.value);
    defer outcome.deinit(alloc);
    try server.join(thread);
    try std.testing.expect(!outcome.is_err);
    // The package returns the body itself (`extract.ts`'s raw mode).
    try std.testing.expectEqualStrings("the page's text", outcome.text);
    const details = try std.json.parseFromSlice(std.json.Value, alloc, outcome.details_json.?, .{});
    defer details.deinit();
    const id = details.value.object.get("responseId").?.string;
    const read_args = try std.fmt.allocPrint(alloc, "{{\"responseId\":\"{s}\",\"urlIndex\":0}}", .{id});
    defer alloc.free(read_args);
    var read = try std.json.parseFromSlice(std.json.Value, alloc, read_args, .{});
    defer read.deinit();
    const got = try web_access.get_search_content.handler(&ctx, read.value);
    defer got.deinit(alloc);
    try std.testing.expect(std.mem.indexOf(u8, got.text, "the page's text") != null);
}
