//! P23 first batch: duckduckgo + parallel-mcp edge, negative and OOM cases,
//! pinned to pi-web-access 0.33.0. Public fake keys only.
const std = @import("std");
const oh = @import("ohsnap"){};
const plugin = @import("../plugin.zig");
const tools = @import("../../tools.zig");
const ws = @import("web_access_search.zig");
const routes = @import("web_access_search_routes.zig");

/// The product builds the settings path with `std.fs.path.join`, which (like
/// node's `path.join`) uses the host separator: on Windows the pinned texts
/// below read `/nonexistent-pz-test\web-search.json`.
const ws_json = "/nonexistent-pz-test" ++ [_]u8{std.fs.path.sep} ++ "web-search.json";

const Fake = struct {
    const Bind = plugin.Http.Bind(Fake, fetch);
    http: plugin.Http = .{ .vt = &Bind.vt },
    status: u16 = 200,
    reply: []const u8 = "",
    fail: ?plugin.Http.FailureReason = null,
    /// Transport failure text; must carry the route's *active* key for a
    /// redaction assertion to mean anything (redactCredential only scrubs it).
    fail_text: []const u8 = "fetch failed public-test-key-123",
    calls: usize = 0,
    redirects: u8 = 255,
    body: [2048]u8 = undefined,
    body_len: usize = 0,

    /// Per-call replies (P23-routes-next pagination); falls back to `reply`.
    replies: []const []const u8 = &.{},
    method: plugin.Http.Method = .get,
    timeout: ?u64 = null,
    urls: [2][512]u8 = undefined,
    url_lens: [2]usize = .{ 0, 0 },
    /// `name: value` of the first credential header seen.
    cred: [256]u8 = undefined,
    cred_len: usize = 0,
    tool: [1024]u8 = undefined,
    tool_len: usize = 0,

    fn url(self: *const Fake, i: usize) []const u8 {
        return self.urls[i][0..self.url_lens[i]];
    }

    fn credHeader(self: *const Fake) []const u8 {
        return self.cred[0..self.cred_len];
    }

    fn fetch(self: *Fake, alloc: std.mem.Allocator, req: plugin.Http.Request, _: ?*tools.CancelSrc) error{OutOfMemory}!plugin.Http.Reply {
        const n = self.calls;
        self.calls += 1;
        self.redirects = req.max_redirects;
        self.method = req.method;
        self.timeout = req.timeout_ms;
        if (n < 2) {
            self.url_lens[n] = @min(req.url.len, 512);
            @memcpy(self.urls[n][0..self.url_lens[n]], req.url[0..self.url_lens[n]]);
        }
        for (req.headers) |h| {
            const names = [_][]const u8{ "authorization", "x-api-key" };
            for (names) |want| if (self.cred_len == 0 and std.ascii.eqlIgnoreCase(h.name, want)) {
                const line = std.fmt.bufPrint(&self.cred, "{s}: {s}", .{ h.name, h.value }) catch "";
                self.cred_len = line.len;
            };
        }
        const b = req.body orelse "";
        // HARNESS EXTENSION (P23-routes-last): keep the MCP tools/call body,
        // which later session requests (DELETE) would otherwise overwrite.
        if (self.tool_len == 0 and std.mem.indexOf(u8, b, "\"tools/call\"") != null) {
            self.tool_len = @min(b.len, self.tool.len);
            @memcpy(self.tool[0..self.tool_len], b[0..self.tool_len]);
        }
        self.body_len = @min(b.len, self.body.len);
        @memcpy(self.body[0..self.body_len], b[0..self.body_len]);
        if (self.fail) |reason| return .{ .failed = .{ .phase = .fetch, .message = try alloc.dupe(u8, self.fail_text), .reason = reason } };
        const text = if (n < self.replies.len) self.replies[n] else self.reply;
        return .{ .response = .{ .final_url = null, .status = self.status, .content_type = null, .body = try alloc.dupe(u8, text) } };
    }
};

const Shot = struct {
    kind: []const u8,
    text: []const u8,
    titles: []const []const u8,
    urls: []const []const u8,
    snippets: []const []const u8,
};

fn go(a: std.mem.Allocator, fake: *Fake, id: []const u8, key: []const u8, opts: ws.Options) !Shot {
    var env: plugin.WindowsEnv = .{ .entries = &.{
        .{ .key = "PI_CODING_AGENT_DIR", .value = "/nonexistent-pz-test" },
        .{ .key = "PARALLEL_API_KEY", .value = key },
    } };
    const ctx: plugin.Ctx = .{ .alloc = a, .env = env.env(), .http = &fake.http };
    const config: ws.Config = .{};
    const outcome = try routes.search(&ctx, &config, id, "zig lang", opts);
    switch (outcome) {
        .failed => |f| return .{ .kind = f.kind.name(), .text = try f.text(a, ws.label(id)), .titles = &.{}, .urls = &.{}, .snippets = &.{} },
        .ok => |r| {
            const t = try a.alloc([]const u8, r.results.len);
            const u = try a.alloc([]const u8, r.results.len);
            const s = try a.alloc([]const u8, r.results.len);
            for (r.results, 0..) |x, i| {
                t[i] = x.title;
                u[i] = x.url;
                s[i] = x.snippet;
            }
            return .{ .kind = "ok", .text = r.answer, .titles = t, .urls = u, .snippets = s };
        },
    }
}

test "P23-routes duckduckgo filters domains, decodes entities and caps results" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var fake: Fake = .{ .reply =
    \\<div class="result results_links"><h2><a class="result__a" href="https://www.ziglang.org/learn">Learn &#x5A;ig</a></h2><a class="result__snippet">Docs <b>here</b>&nbsp;</a></div>
    \\<div class="result"><a class="result__a" href="https://example.com/x">Other</a></div>
    \\<div class="result"><a class="result__a" href="javascript:alert(1)">Bad</a></div>
    \\<div class="result"><a class="result__a" href="//duckduckgo.com/l/?uddg=https%3A%2F%2Fziglang.org%2Fdownload%2F">Download</a></div>
    \\<div class="result"><a class="result__a" href="https://ziglang.org/third">Third</a></div>
    };
    const r = try go(arena.allocator(), &fake, "duckduckgo", "", .{ .num_results = 2, .domains = &.{ "ZigLang.org", "-example.com" } });
    try oh.snap(@src(),
        \\core.tools.plugins.web_access_search_routes_test.Shot
        \\  .kind: []const u8
        \\    "ok"
        \\  .text: []const u8
        \\    "Docs here
        \\Source: Learn Zig (https://www.ziglang.org/learn)
        \\
        \\Source: Download (https://ziglang.org/download/)"
        \\  .titles: []const []const u8
        \\    [0]: []const u8
        \\      "Learn Zig"
        \\    [1]: []const u8
        \\      "Download"
        \\  .urls: []const []const u8
        \\    [0]: []const u8
        \\      "https://www.ziglang.org/learn"
        \\    [1]: []const u8
        \\      "https://ziglang.org/download/"
        \\  .snippets: []const []const u8
        \\    [0]: []const u8
        \\      "Docs here"
        \\    [1]: []const u8
        \\      ""
    ).expectEqual(r);
    try std.testing.expectEqual(@as(u8, 5), fake.redirects);
}

test "P23-routes duckduckgo no parseable results and http error" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var fake: Fake = .{ .reply = "<div class=\"result result--ad\"><a class=\"result__a\" href=\"https://ad.example/\">Ad</a></div>" };
    const none = try go(arena.allocator(), &fake, "duckduckgo", "", .{});
    try std.testing.expectEqualStrings("DuckDuckGo search failed (invalid-response): DuckDuckGo returned no parseable results (invalid response)", none.text);
    var busy: Fake = .{ .status = 503, .reply = "down" };
    const err = try go(arena.allocator(), &busy, "duckduckgo", "", .{});
    try std.testing.expectEqualStrings("DuckDuckGo search failed (transient): DuckDuckGo search error 503: down", err.text);
}

test "P23-routes transport abort and network failures are typed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var aborted: Fake = .{ .fail = .aborted };
    const a = try go(arena.allocator(), &aborted, "parallel-mcp", "public-test-key-123", .{});
    try std.testing.expectEqualStrings("aborted", a.kind);
    try std.testing.expectEqualStrings("Parallel MCP search failed (aborted): fetch failed [redacted]", a.text);
    var down: Fake = .{ .fail = .network };
    const n = try go(arena.allocator(), &down, "duckduckgo", "", .{});
    try std.testing.expectEqualStrings("network", n.kind);
}

test "P23-routes parallel-mcp structured results, query folding and no redirects with key" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var fake: Fake = .{ .reply =
    \\event: message
    \\data: {"jsonrpc":"2.0","id":1,"result":{"structuredContent":{"results":[{"url":"https://ziglang.org/","title":"Zig","excerpts":["A  general\npurpose", "language"]},{"url":"https://evil.example/","excerpts":["no"]},{"url":"https://docs.ziglang.org/x","excerpts":[]}]}}}
    };
    const r = try go(arena.allocator(), &fake, "parallel-mcp", "  public-test-key-123 ", .{ .domains = &.{ "ziglang.org", "-bad.org" }, .recency = .week });
    try oh.snap(@src(),
        \\core.tools.plugins.web_access_search_routes_test.Shot
        \\  .kind: []const u8
        \\    "ok"
        \\  .text: []const u8
        \\    "A  general
        \\purpose language
        \\Source: Zig (https://ziglang.org/)"
        \\  .titles: []const []const u8
        \\    [0]: []const u8
        \\      "Zig"
        \\    [1]: []const u8
        \\      "Source 2"
        \\  .urls: []const []const u8
        \\    [0]: []const u8
        \\      "https://ziglang.org/"
        \\    [1]: []const u8
        \\      "https://docs.ziglang.org/x"
        \\  .snippets: []const []const u8
        \\    [0]: []const u8
        \\      "A general purpose"
        \\    [1]: []const u8
        \\      ""
    ).expectEqual(r);
    try std.testing.expectEqual(@as(u8, 0), fake.redirects);
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"web_search","arguments":{"objective":"zig lang","search_queries":["zig lang site:ziglang.org -site:bad.org past week"]}}}
    , fake.body[0..fake.body_len]);
}

test "P23-routes parallel-mcp text payload and placeholder key is keyless" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var fake: Fake = .{ .reply =
    \\{"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":"Title: Zig\nURL: https://ziglang.org/\nText: Fast\n---\nTitle: Bare\nURL: https://b.example/\n"}]}}
    };
    const r = try go(arena.allocator(), &fake, "parallel-mcp", "changeme", .{});
    try std.testing.expectEqualStrings("Fast\nSource: Zig (https://ziglang.org/)", r.text);
    try std.testing.expectEqual(@as(usize, 2), r.urls.len);
    try std.testing.expectEqualStrings("Bare", r.titles[1]);
    try std.testing.expectEqual(@as(u8, 5), fake.redirects);
}

test "P23-routes parallel-mcp json-rpc errors redact and classify" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var rpc: Fake = .{ .reply = "{\"error\":{\"code\":-32000,\"message\":\"bad key public-test-key-123\"}}" };
    const e = try go(arena.allocator(), &rpc, "parallel-mcp", "public-test-key-123", .{});
    try std.testing.expectEqualStrings("Parallel MCP search failed (unknown): Parallel MCP error -32000: bad key [redacted]", e.text);
    var junk: Fake = .{ .reply = "not json" };
    const j = try go(arena.allocator(), &junk, "parallel-mcp", "", .{});
    try std.testing.expectEqualStrings("Parallel MCP search failed (invalid-response): Parallel MCP returned invalid JSON-RPC content", j.text);
    var tool: Fake = .{ .reply = "{\"result\":{\"isError\":true,\"content\":[{\"type\":\"text\",\"text\":\" rate limit hit \"}]}}" };
    const t = try go(arena.allocator(), &tool, "parallel-mcp", "", .{});
    try std.testing.expectEqualStrings("Parallel MCP search failed (quota): rate limit hit", t.text);
    var forbidden: Fake = .{ .status = 403, .reply = "no public-test-key-123" };
    const f = try go(arena.allocator(), &forbidden, "parallel-mcp", "public-test-key-123", .{});
    try std.testing.expectEqualStrings("Parallel MCP search failed (auth): Parallel MCP error 403: no [redacted]", f.text);
}

// SUPERSEDED (labelled): "remaining batch ids stay unsupported" pinned
// brightdata/baizhi as unported; the P23-routes-last tests below replace it.

test "P23-routes helpers" {
    try std.testing.expectEqual(@as(?u16, 503), routes.statusIn("DuckDuckGo search error 503: x"));
    try std.testing.expectEqual(@as(?u16, null), routes.statusIn("terror 503"));
    try std.testing.expectEqual(ws.Failure.Kind.quota, routes.classify(429, "x"));
    try std.testing.expectEqual(ws.Failure.Kind.invalid_response, routes.classify(null, "no parseable results"));
}

// ---------------------------------------------------------------- P23-routes-next
// parallel (parallel.ts), tinyfish (tinyfish.ts), serpdive (serpdive.ts),
// pinned to pi-web-access 0.33.0. RED until the batch lands. Messages are
// compared without the `<label> search failed` prefix (root owns `label`).

const Env = plugin.WindowsEnv.Entry;
const no_dir: Env = .{ .key = "PI_CODING_AGENT_DIR", .value = "/nonexistent-pz-test" };

const Next = struct {
    kind: []const u8,
    message: []const u8,
    titles: []const []const u8,
    urls: []const []const u8,
    snippets: []const []const u8,
};

const Canceled = struct {
    src: tools.CancelSrc = .{ .vt = &.{ .is_canceled = yes } },
    fn yes(_: *tools.CancelSrc) bool {
        return true;
    }
};

fn run(a: std.mem.Allocator, fake: *Fake, id: []const u8, entries: []const Env, settings: ?[]const u8, opts: ws.Options, cancel: ?*tools.CancelSrc) !Next {
    var env: plugin.WindowsEnv = .{ .entries = entries };
    const ctx: plugin.Ctx = .{ .alloc = a, .env = env.env(), .http = &fake.http, .cancel = cancel };
    var config: ws.Config = .{};
    var root: std.json.Value = undefined;
    if (settings) |json| {
        root = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
        config.settings = &root;
    }
    const outcome = try routes.search(&ctx, &config, id, "zig lang", opts);
    switch (outcome) {
        .failed => |f| return .{ .kind = f.kind.name(), .message = f.message, .titles = &.{}, .urls = &.{}, .snippets = &.{} },
        .ok => |r| {
            const t = try a.alloc([]const u8, r.results.len);
            const u = try a.alloc([]const u8, r.results.len);
            const s = try a.alloc([]const u8, r.results.len);
            for (r.results, 0..) |x, i| {
                t[i] = x.title;
                u[i] = x.url;
                s[i] = x.snippet;
            }
            return .{ .kind = "ok", .message = r.answer, .titles = t, .urls = u, .snippets = s };
        },
    }
}

test "P23-routes-next missing keys are credential failures with the package text and no request" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { id: []const u8, env: []const Env, want: []const u8 }{
        .{ .id = "parallel", .env = &.{no_dir}, .want = "Parallel API key not found. Either:\n  1. Create " ++ ws_json ++ " with { \"parallelApiKey\": \"your-key\" }\n  2. Set PARALLEL_API_KEY environment variable\nGet a key at https://platform.parallel.ai" },
        // isPlaceholderApiKey: denylisted (case-insensitive) or shorter than 8.
        .{ .id = "parallel", .env = &.{ no_dir, .{ .key = "PARALLEL_API_KEY", .value = " ChangeMe " } }, .want = "Parallel API key not found. Either:\n  1. Create " ++ ws_json ++ " with { \"parallelApiKey\": \"your-key\" }\n  2. Set PARALLEL_API_KEY environment variable\nGet a key at https://platform.parallel.ai" },
        .{ .id = "parallel", .env = &.{ no_dir, .{ .key = "PARALLEL_API_KEY", .value = "short7x" } }, .want = "Parallel API key not found. Either:\n  1. Create " ++ ws_json ++ " with { \"parallelApiKey\": \"your-key\" }\n  2. Set PARALLEL_API_KEY environment variable\nGet a key at https://platform.parallel.ai" },
        .{ .id = "tinyfish", .env = &.{ no_dir, .{ .key = "TINYFISH_API_KEY", .value = "   " } }, .want = "TinyFish API key not found. Either:\n  1. Create " ++ ws_json ++ " with { \"tinyfishApiKey\": \"your-key\" }\n  2. Set TINYFISH_API_KEY environment variable\nGet a key at https://agent.tinyfish.ai/api-keys" },
        .{ .id = "serpdive", .env = &.{no_dir}, .want = "SERPdive API key not found. Either:\n  1. Create " ++ ws_json ++ " with { \"serpdiveApiKey\": \"your-key\" }\n  2. Set SERPDIVE_API_KEY environment variable\nGet a key at https://serpdive.com/dashboard/keys" },
    };
    for (cases) |case| {
        var fake: Fake = .{};
        const r = try run(a, &fake, case.id, case.env, null, .{}, null);
        try std.testing.expectEqualStrings("credential", r.kind);
        try std.testing.expectEqualStrings(case.want, r.message);
        try std.testing.expectEqual(@as(usize, 0), fake.calls);
    }
}

test "P23-routes-next parallel v1 request contract, excerpt answer and source fallback by index" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var fake: Fake = .{ .reply =
    \\{"results":[{"url":"https://ziglang.org/","title":"Zig","excerpts":["A  general\npurpose","language"]},{"title":"no url"},{"url":"https://other.example/","title":null,"excerpts":["  ",7]}]}
    };
    const r = try run(arena.allocator(), &fake, "parallel", &.{ no_dir, .{ .key = "PARALLEL_API_KEY", .value = " public-test-key-123 " } }, null, .{ .num_results = 3, .domains = &.{ "ZigLang.org", "-bad.org", "ziglang.org", "nonsense" } }, null);
    try oh.snap(@src(),
        \\core.tools.plugins.web_access_search_routes_test.Next
        \\  .kind: []const u8
        \\    "ok"
        \\  .message: []const u8
        \\    "A  general
        \\purpose language
        \\Source: Zig (https://ziglang.org/)"
        \\  .titles: []const []const u8
        \\    [0]: []const u8
        \\      "Zig"
        \\    [1]: []const u8
        \\      "Source 3"
        \\  .urls: []const []const u8
        \\    [0]: []const u8
        \\      "https://ziglang.org/"
        \\    [1]: []const u8
        \\      "https://other.example/"
        \\  .snippets: []const []const u8
        \\    [0]: []const u8
        \\      "A general purpose"
        \\    [1]: []const u8
        \\      ""
    ).expectEqual(r);
    try std.testing.expectEqual(plugin.Http.Method.post, fake.method);
    try std.testing.expectEqualStrings("https://api.parallel.ai/v1/search", fake.url(0));
    try std.testing.expectEqualStrings("x-api-key: public-test-key-123", fake.credHeader());
    try std.testing.expectEqual(@as(?u64, 60_000), fake.timeout);
    try std.testing.expectEqual(@as(u8, 0), fake.redirects);
    try std.testing.expectEqualStrings(
        \\{"objective":"zig lang","search_queries":["zig lang"],"advanced_settings":{"max_results":3,"source_policy":{"include_domains":["ziglang.org"],"exclude_domains":["bad.org"]}}}
    , fake.body[0..fake.body_len]);
}

test "P23-routes-next parallel key precedence: env over settings, settings when env is a placeholder" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const settings = "{\"parallelApiKey\":\" public-config-key-1 \"}";
    var both: Fake = .{ .reply = "{\"results\":[]}" };
    const b = try run(a, &both, "parallel", &.{ no_dir, .{ .key = "PARALLEL_API_KEY", .value = "public-test-key-123" } }, settings, .{ .num_results = 99 }, null);
    try std.testing.expectEqualStrings("ok", b.kind);
    try std.testing.expectEqualStrings("x-api-key: public-test-key-123", both.credHeader());
    // max_results clamps to 1..20.
    try std.testing.expectEqualStrings(
        \\{"objective":"zig lang","search_queries":["zig lang"],"advanced_settings":{"max_results":20}}
    , both.body[0..both.body_len]);
    var cfg: Fake = .{ .reply = "{\"results\":[]}" };
    _ = try run(a, &cfg, "parallel", &.{ no_dir, .{ .key = "PARALLEL_API_KEY", .value = "dummy" } }, settings, .{}, null);
    try std.testing.expectEqualStrings("x-api-key: public-config-key-1", cfg.credHeader());
}

test "P23-routes-next parallel http, json and transport failures redact and classify" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env: []const Env = &.{ no_dir, .{ .key = "PARALLEL_API_KEY", .value = "public-test-key-123" } };
    var denied: Fake = .{ .status = 401, .reply = "bad public-test-key-123" };
    const d = try run(a, &denied, "parallel", env, null, .{}, null);
    try std.testing.expectEqualStrings("auth", d.kind);
    try std.testing.expectEqualStrings("Parallel API error 401: bad [redacted]", d.message);
    var junk: Fake = .{ .reply = "<html>" };
    const j = try run(a, &junk, "parallel", env, null, .{}, null);
    try std.testing.expectEqualStrings("invalid-response", j.kind);
    try std.testing.expect(std.mem.startsWith(u8, j.message, "Parallel API returned invalid JSON: "));
    var gone: Fake = .{ .fail = .aborted };
    const g = try run(a, &gone, "parallel", env, null, .{}, null);
    try std.testing.expectEqualStrings("aborted", g.kind);
    try std.testing.expectEqualStrings("fetch failed [redacted]", g.message);
    var slow: Fake = .{ .fail = .timeout };
    const s = try run(a, &slow, "parallel", env, null, .{}, null);
    try std.testing.expectEqualStrings("network", s.kind);
    var pre = Canceled{};
    var never: Fake = .{};
    const c = try run(a, &never, "parallel", env, null, .{}, &pre.src);
    try std.testing.expectEqualStrings("aborted", c.kind);
    try std.testing.expectEqual(@as(usize, 0), never.calls);
}

test "P23-routes-next tinyfish GET contract, trim, collapse, dedupe and formatted answer" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var fake: Fake = .{ .reply =
    \\{"results":[{"url":" https://ziglang.org/ ","title":" Zig ","snippet":"Fast\n  safe"},{"url":"https://ziglang.org/","title":"dup"},{"url":"","title":"blank"},{"url":"https://b.example/","title":"  "}]}
    };
    const r = try run(arena.allocator(), &fake, "tinyfish", &.{ no_dir, .{ .key = "TINYFISH_API_KEY", .value = " public-tiny-key-1 " } }, null, .{ .domains = &.{ "ziglang.org", "-bad.org", "-Bad.org" }, .recency = .week }, null);
    try oh.snap(@src(),
        \\core.tools.plugins.web_access_search_routes_test.Next
        \\  .kind: []const u8
        \\    "ok"
        \\  .message: []const u8
        \\    "Fast safe
        \\Source: Zig (https://ziglang.org/)
        \\
        \\Source: https://b.example/ (https://b.example/)"
        \\  .titles: []const []const u8
        \\    [0]: []const u8
        \\      "Zig"
        \\    [1]: []const u8
        \\      "https://b.example/"
        \\  .urls: []const []const u8
        \\    [0]: []const u8
        \\      "https://ziglang.org/"
        \\    [1]: []const u8
        \\      "https://b.example/"
        \\  .snippets: []const []const u8
        \\    [0]: []const u8
        \\      "Fast safe"
        \\    [1]: []const u8
        \\      ""
    ).expectEqual(r);
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expectEqual(plugin.Http.Method.get, fake.method);
    try std.testing.expectEqualStrings("https://api.search.tinyfish.ai?query=zig+lang&include_domains=ziglang.org&exclude_domains=bad.org&recency_minutes=10080", fake.url(0));
    try std.testing.expectEqualStrings("X-API-Key: public-tiny-key-1", fake.credHeader());
    try std.testing.expectEqual(@as(?u64, 60_000), fake.timeout);
    try std.testing.expectEqual(@as(u8, 0), fake.redirects);
}

test "P23-routes-next tinyfish second page above ten results, settings key, shape and http errors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const page0 =
        \\{"results":[{"url":"https://a.example/0"},{"url":"https://a.example/1"},{"url":"https://a.example/2"},{"url":"https://a.example/3"},{"url":"https://a.example/4"},{"url":"https://a.example/5"},{"url":"https://a.example/6"},{"url":"https://a.example/7"},{"url":"https://a.example/8"},{"url":"https://a.example/9"}]}
    ;
    const page1 =
        \\{"results":[{"url":"https://a.example/9"},{"url":"https://a.example/10"},{"url":"https://a.example/11"},{"url":"https://a.example/12"}]}
    ;
    var paged: Fake = .{ .replies = &.{ page0, page1 } };
    const p = try run(a, &paged, "tinyfish", &.{no_dir}, "{\"tinyfishApiKey\":\"public-tiny-cfg-1\"}", .{ .num_results = 12 }, null);
    try std.testing.expectEqual(@as(usize, 2), paged.calls);
    try std.testing.expectEqualStrings("https://api.search.tinyfish.ai?query=zig+lang&page=1", paged.url(1));
    try std.testing.expectEqualStrings("X-API-Key: public-tiny-cfg-1", paged.credHeader());
    try std.testing.expectEqual(@as(usize, 12), p.urls.len);
    try std.testing.expectEqualStrings("https://a.example/11", p.urls[11]);
    const env: []const Env = &.{ no_dir, .{ .key = "TINYFISH_API_KEY", .value = "public-tiny-key-1" } };
    var shape: Fake = .{ .reply = "{\"results\":{}}" };
    const s = try run(a, &shape, "tinyfish", env, null, .{}, null);
    try std.testing.expectEqualStrings("unknown", s.kind);
    try std.testing.expectEqualStrings("TinyFish Search API returned an unexpected response shape", s.message);
    var down: Fake = .{ .status = 503, .reply = "down public-tiny-key-1" };
    const d = try run(a, &down, "tinyfish", env, null, .{}, null);
    try std.testing.expectEqualStrings("transient", d.kind);
    try std.testing.expectEqualStrings("TinyFish Search API error 503: down [redacted]", d.message);
    var junk: Fake = .{ .reply = "nope" };
    const j = try run(a, &junk, "tinyfish", env, null, .{}, null);
    try std.testing.expectEqualStrings("invalid-response", j.kind);
    try std.testing.expect(std.mem.startsWith(u8, j.message, "TinyFish Search API returned invalid JSON: "));
}

test "P23-routes-next serpdive free krill body, client-side domain filter and built answer" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var fake: Fake = .{ .reply =
    \\{"answer":null,"results":[{"url":"https://evil.ziglang.org.bad.org/","title":"x","content":"no"},{"url":"https://docs.ziglang.org/a","title":"Docs","content":" Fast \n safe "},{"url":"not a url","title":"bad"},{"url":"https://ziglang.org/","title":""},{"url":"https://ziglang.org/b","title":"over cap"}]}
    };
    const r = try run(arena.allocator(), &fake, "serpdive", &.{ no_dir, .{ .key = "SERPDIVE_API_KEY", .value = "public-serp-key-1" } }, null, .{ .num_results = 2, .domains = &.{ "ziglang.org", "-bad.org" }, .recency = .week }, null);
    try oh.snap(@src(),
        \\core.tools.plugins.web_access_search_routes_test.Next
        \\  .kind: []const u8
        \\    "ok"
        \\  .message: []const u8
        \\    "Fast safe
        \\Source: Docs (https://docs.ziglang.org/a)
        \\
        \\Source: Source 2 (https://ziglang.org/)"
        \\  .titles: []const []const u8
        \\    [0]: []const u8
        \\      "Docs"
        \\    [1]: []const u8
        \\      "Source 2"
        \\  .urls: []const []const u8
        \\    [0]: []const u8
        \\      "https://docs.ziglang.org/a"
        \\    [1]: []const u8
        \\      "https://ziglang.org/"
        \\  .snippets: []const []const u8
        \\    [0]: []const u8
        \\      "Fast safe"
        \\    [1]: []const u8
        \\      ""
    ).expectEqual(r);
    try std.testing.expectEqual(plugin.Http.Method.post, fake.method);
    try std.testing.expectEqualStrings("https://api.serpdive.com/v1/search", fake.url(0));
    try std.testing.expectEqualStrings("Authorization: Bearer public-serp-key-1", fake.credHeader());
    try std.testing.expectEqual(@as(?u64, 60_000), fake.timeout);
    try std.testing.expectEqual(@as(u8, 0), fake.redirects);
    try std.testing.expectEqualStrings(
        \\{"query":"zig lang past week","model":"krill","max_results":2}
    , fake.body[0..fake.body_len]);
}

test "P23-routes-next serpdive model selection, api answer and failures" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const key: Env = .{ .key = "SERPDIVE_API_KEY", .value = "public-serp-key-1" };
    // settings model, case-folded; answer requested; max_results capped at 10.
    var mako: Fake = .{ .reply = "{\"answer\":\"Zig is fast.\",\"results\":[{\"url\":\"https://ziglang.org/\",\"title\":\"Zig\"}]}" };
    const m = try run(a, &mako, "serpdive", &.{ no_dir, key }, "{\"serpdiveModel\":\" MAKO \",\"serpdiveApiKey\":\"public-serp-cfg-1\"}", .{ .num_results = 15 }, null);
    try std.testing.expectEqualStrings("Zig is fast.", m.message);
    try std.testing.expectEqualStrings("Authorization: Bearer public-serp-key-1", mako.credHeader());
    try std.testing.expectEqualStrings(
        \\{"query":"zig lang","model":"mako","max_results":10,"answer":true}
    , mako.body[0..mako.body_len]);
    // env model wins over settings; an unknown model falls back to krill.
    var moby: Fake = .{ .reply = "{\"results\":[]}" };
    _ = try run(a, &moby, "serpdive", &.{ no_dir, key, .{ .key = "SERPDIVE_MODEL", .value = "moby" } }, "{\"serpdiveModel\":\"mako\"}", .{}, null);
    try std.testing.expectEqualStrings(
        \\{"query":"zig lang","model":"moby","max_results":5,"answer":true}
    , moby.body[0..moby.body_len]);
    var typo: Fake = .{ .reply = "{\"results\":[]}" };
    _ = try run(a, &typo, "serpdive", &.{no_dir}, "{\"serpdiveModel\":\"orca\",\"serpdiveApiKey\":\"public-serp-cfg-1\"}", .{}, null);
    try std.testing.expectEqualStrings("Authorization: Bearer public-serp-cfg-1", typo.credHeader());
    try std.testing.expectEqualStrings(
        \\{"query":"zig lang","model":"krill","max_results":5}
    , typo.body[0..typo.body_len]);
    var broke: Fake = .{ .status = 402, .reply = "no credits public-serp-key-1" };
    const b = try run(a, &broke, "serpdive", &.{ no_dir, key }, null, .{}, null);
    try std.testing.expectEqualStrings("quota", b.kind);
    try std.testing.expectEqualStrings("SERPdive API error 402: no credits [redacted]", b.message);
    var junk: Fake = .{ .reply = "{" };
    const j = try run(a, &junk, "serpdive", &.{ no_dir, key }, null, .{}, null);
    try std.testing.expectEqualStrings("invalid-response", j.kind);
    try std.testing.expect(std.mem.startsWith(u8, j.message, "SERPdive API returned invalid JSON: "));
    // FIXTURE CORRECTION: the transport text carried Parallel's key, not the
    // active SERPdive key, so serpdive.ts:245 would not redact it either.
    var gone: Fake = .{ .fail = .aborted, .fail_text = "fetch failed public-serp-key-1" };
    const g = try run(a, &gone, "serpdive", &.{ no_dir, key }, null, .{}, null);
    try std.testing.expectEqualStrings("aborted", g.kind);
    try std.testing.expectEqualStrings("fetch failed [redacted]", g.message);
}

fn oomNext(alloc: std.mem.Allocator) !void {
    const cases = [_]struct { id: []const u8, env: Env, reply: []const u8 }{
        .{ .id = "parallel", .env = .{ .key = "PARALLEL_API_KEY", .value = "public-test-key-123" }, .reply = "{\"results\":[{\"url\":\"https://ziglang.org/\",\"title\":\"Zig\",\"excerpts\":[\"Fast\"]}]}" },
        .{ .id = "tinyfish", .env = .{ .key = "TINYFISH_API_KEY", .value = "public-tiny-key-1" }, .reply = "{\"results\":[{\"url\":\"https://ziglang.org/\",\"title\":\"Zig\",\"snippet\":\"Fast\"}]}" },
        .{ .id = "serpdive", .env = .{ .key = "SERPDIVE_API_KEY", .value = "public-serp-key-1" }, .reply = "{\"results\":[{\"url\":\"https://ziglang.org/\",\"title\":\"Zig\",\"content\":\"Fast\"}]}" },
        .{ .id = "serpdive", .env = .{ .key = "SERPDIVE_API_KEY", .value = "public-serp-key-1" }, .reply = "{" },
    };
    for (cases) |case| {
        var fake: Fake = .{ .reply = case.reply };
        var env: plugin.WindowsEnv = .{ .entries = &.{ no_dir, case.env } };
        const ctx: plugin.Ctx = .{ .alloc = alloc, .env = env.env(), .http = &fake.http };
        const config: ws.Config = .{};
        const outcome = try routes.search(&ctx, &config, case.id, "zig lang", .{ .domains = &.{"ziglang.org"} });
        outcome.deinit(alloc);
    }
}

test "P23-routes-next allocation failures leak nothing and surface OOM" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, oomNext, .{});
}

fn oomCase(alloc: std.mem.Allocator) !void {
    const cases = [_]struct { id: []const u8, reply: []const u8 }{
        .{ .id = "duckduckgo", .reply = "<div class=\"result\"><a class=\"result__a\" href=\"//duckduckgo.com/l/?uddg=https%3A%2F%2Fziglang.org%2F\">Zig &amp; co</a><a class=\"result__snippet\">Fast</a></div>" },
        .{ .id = "parallel-mcp", .reply = "data: {\"result\":{\"structuredContent\":{\"results\":[{\"url\":\"https://ziglang.org/\",\"title\":\"Zig\",\"excerpts\":[\"Fast\"]}]}}}" },
        .{ .id = "parallel-mcp", .reply = "{\"error\":{\"message\":\"x\"}}" },
    };
    for (cases) |case| {
        var fake: Fake = .{ .reply = case.reply };
        var env: plugin.WindowsEnv = .{ .entries = &.{.{ .key = "PARALLEL_API_KEY", .value = "public-test-key-123" }} };
        const ctx: plugin.Ctx = .{ .alloc = alloc, .env = env.env(), .http = &fake.http };
        const config: ws.Config = .{};
        const outcome = try routes.search(&ctx, &config, case.id, "zig lang", .{ .domains = &.{"ziglang.org"} });
        outcome.deinit(alloc);
    }
}

test "P23-routes allocation failures leak nothing and surface OOM" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, oomCase, .{});
}

// ------------------------------------------------ P23-routes-next clock + !cmd
// parallel.ts:170 recencyToAfterDate reads `now`; here that is the supplied
// `ctx.now_ms`. `!cmd` sources go through credential-source.ts
// (web_access_credential.zig) and so through `ctx.proc`, faked below.

const pi_proc = @import("../pi_proc.zig");

/// Public fake command runner. Records the command text it was handed.
const Proc = struct {
    stdout: []const u8 = "",
    code: ?i32 = 0,
    fail: ?pi_proc.RunError = null,
    calls: usize = 0,
    text: [256]u8 = undefined,
    text_len: usize = 0,

    /// Command contract seen on the last `request` (HARNESS ALIGNMENT: the
    /// shared resolver calls `Runner.request`, which needs `request_fn`).
    timeout_ms: ?u64 = null,
    stdout_limit: usize = 0,
    stderr_limit: usize = 0,
    env_has_path: bool = false,
    env_has_other: bool = false,
    env_count: usize = 0,

    fn runner(self: *Proc) pi_proc.Runner {
        return .{ .ctx = self, .run_fn = runFn, .request_fn = requestFn };
    }

    fn requestFn(ctx: ?*anyopaque, alloc: std.mem.Allocator, req: pi_proc.Request) pi_proc.RequestError!pi_proc.RunResult {
        const self: *Proc = @ptrCast(@alignCast(ctx.?));
        self.timeout_ms = req.timeout_ms;
        self.stdout_limit = req.stdout_limit;
        self.stderr_limit = req.stderr_limit;
        if (req.env_map) |m| {
            self.env_count = m.count();
            self.env_has_path = m.get("PATH") != null;
            self.env_has_other = m.get("PUBLIC_NOT_INHERITED") != null;
        }
        return runFn(ctx, alloc, req.argv);
    }

    fn last(self: *const Proc) []const u8 {
        return self.text[0..self.text_len];
    }

    fn runFn(ctx: ?*anyopaque, alloc: std.mem.Allocator, argv: []const []const u8) pi_proc.RunError!pi_proc.RunResult {
        const self: *Proc = @ptrCast(@alignCast(ctx.?));
        self.calls += 1;
        const tail = argv[argv.len - 1];
        self.text_len = @min(tail.len, self.text.len);
        @memcpy(self.text[0..self.text_len], tail[0..self.text_len]);
        if (self.fail) |err| return err;
        const out = try alloc.dupe(u8, self.stdout);
        errdefer alloc.free(out);
        return .{ .stdout = out, .stderr = try alloc.dupe(u8, ""), .code = self.code };
    }
};

/// 2024-03-01T00:00:00Z: `week` crosses the leap day, `year` crosses 2023.
const fixed_now_ms: i64 = 1_709_251_200_000;

fn runCtx(a: std.mem.Allocator, fake: *Fake, id: []const u8, entries: []const Env, settings: ?[]const u8, opts: ws.Options, proc: *Proc) !Next {
    var env: plugin.WindowsEnv = .{ .entries = entries };
    const ctx: plugin.Ctx = .{ .alloc = a, .env = env.env(), .http = &fake.http, .now_ms = fixed_now_ms, .proc = proc.runner() };
    var config: ws.Config = .{};
    var root: std.json.Value = undefined;
    if (settings) |json| {
        root = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
        config.settings = &root;
    }
    const outcome = try routes.search(&ctx, &config, id, "zig lang", opts);
    switch (outcome) {
        .failed => |f| return .{ .kind = f.kind.name(), .message = f.message, .titles = &.{}, .urls = &.{}, .snippets = &.{} },
        .ok => |r| return .{ .kind = "ok", .message = r.answer, .titles = &.{}, .urls = &.{}, .snippets = &.{} },
    }
}

test "P23-routes-next parallel recency becomes after_date from ctx.now_ms, after the domain lists" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env: []const Env = &.{ no_dir, .{ .key = "PARALLEL_API_KEY", .value = "public-test-key-123" } };
    // UTC YYYY-MM-DD of now - {1,7,30,365} * 86_400_000 (computed outside Zig).
    const cases = [_]struct { recency: ws.Recency, body: []const u8 }{
        .{ .recency = .day, .body =
        \\{"objective":"zig lang","search_queries":["zig lang"],"advanced_settings":{"max_results":5,"source_policy":{"after_date":"2024-02-29"}}}
        },
        .{ .recency = .week, .body =
        \\{"objective":"zig lang","search_queries":["zig lang"],"advanced_settings":{"max_results":5,"source_policy":{"after_date":"2024-02-23"}}}
        },
        .{ .recency = .month, .body =
        \\{"objective":"zig lang","search_queries":["zig lang"],"advanced_settings":{"max_results":5,"source_policy":{"after_date":"2024-01-31"}}}
        },
        .{ .recency = .year, .body =
        \\{"objective":"zig lang","search_queries":["zig lang"],"advanced_settings":{"max_results":5,"source_policy":{"after_date":"2023-03-02"}}}
        },
    };
    for (cases) |case| {
        var proc: Proc = .{};
        var fake: Fake = .{ .reply = "{\"results\":[]}" };
        const r = try runCtx(a, &fake, "parallel", env, null, .{ .recency = case.recency }, &proc);
        try std.testing.expectEqualStrings("ok", r.kind);
        try std.testing.expectEqualStrings(case.body, fake.body[0..fake.body_len]);
    }
    // Spread order: include_domains, exclude_domains, then after_date.
    var proc: Proc = .{};
    var both: Fake = .{ .reply = "{\"results\":[]}" };
    _ = try runCtx(a, &both, "parallel", env, null, .{ .recency = .week, .domains = &.{ "ziglang.org", "-bad.org" } }, &proc);
    try std.testing.expectEqualStrings(
        \\{"objective":"zig lang","search_queries":["zig lang"],"advanced_settings":{"max_results":5,"source_policy":{"include_domains":["ziglang.org"],"exclude_domains":["bad.org"],"after_date":"2024-02-23"}}}
    , both.body[0..both.body_len]);
    try std.testing.expectEqual(@as(usize, 0), proc.calls);
}

test "P23-routes-next parallel settings !cmd and ${NAME} outrank the environment key" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env: []const Env = &.{ no_dir, .{ .key = "PARALLEL_API_KEY", .value = "public-test-key-123" }, .{ .key = "PUBLIC_PARALLEL_SRC", .value = " public-named-key-1 " } };
    var proc: Proc = .{ .stdout = "  public-cmd-key-1\n" };
    var cmd: Fake = .{ .reply = "{\"results\":[]}" };
    const c = try runCtx(a, &cmd, "parallel", env, "{\"parallelApiKey\":\" !print-public-key \"}", .{}, &proc);
    try std.testing.expectEqualStrings("ok", c.kind);
    try std.testing.expectEqualStrings("x-api-key: public-cmd-key-1", cmd.credHeader());
    try std.testing.expectEqual(@as(usize, 1), proc.calls);
    try std.testing.expectEqualStrings("print-public-key", proc.last());
    var named_proc: Proc = .{};
    var named: Fake = .{ .reply = "{\"results\":[]}" };
    _ = try runCtx(a, &named, "parallel", env, "{\"parallelApiKey\":\"${PUBLIC_PARALLEL_SRC}\"}", .{}, &named_proc);
    try std.testing.expectEqualStrings("x-api-key: public-named-key-1", named.credHeader());
    try std.testing.expectEqual(@as(usize, 0), named_proc.calls);
    // A resolved placeholder is no key (parallel.ts:97): the missing-key text.
    var short_proc: Proc = .{ .stdout = "changeme" };
    var short: Fake = .{};
    const s = try runCtx(a, &short, "parallel", env, "{\"parallelApiKey\":\"!print-public-key\"}", .{}, &short_proc);
    try std.testing.expectEqualStrings("credential", s.kind);
    try std.testing.expect(std.mem.startsWith(u8, s.message, "Parallel API key not found. Either:\n"));
    try std.testing.expectEqual(@as(usize, 0), short.calls);
}

test "P23-routes-next !cmd and $NAME failures are typed credential failures and send nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tiny = "{\"tinyfishApiKey\":\"!print-public-key\"}";
    const serp = "{\"serpdiveApiKey\":\"!print-public-key\"}";
    const cases = [_]struct { id: []const u8, settings: []const u8, proc: Proc, want: []const u8 }{
        .{ .id = "tinyfish", .settings = tiny, .proc = .{ .stdout = "public-tiny-key-1", .code = 3 }, .want = "TinyFish credential resolution failed: command-failed" },
        .{ .id = "tinyfish", .settings = tiny, .proc = .{ .stdout = "public-tiny-key-1", .code = null }, .want = "TinyFish credential resolution failed: command-failed" },
        .{ .id = "tinyfish", .settings = tiny, .proc = .{ .fail = error.SpawnFailed }, .want = "TinyFish credential resolution failed: command-failed" },
        .{ .id = "tinyfish", .settings = tiny, .proc = .{ .fail = error.OutputTooLarge }, .want = "TinyFish credential resolution failed: command-output-too-large" },
        .{ .id = "serpdive", .settings = serp, .proc = .{ .stdout = " \n " }, .want = "SERPdive credential resolution failed: command-empty" },
        .{ .id = "serpdive", .settings = serp, .proc = .{ .stdout = "public\nserp" }, .want = "SERPdive credential resolution failed: command-invalid-output" },
        .{ .id = "serpdive", .settings = "{\"serpdiveApiKey\":\"!\"}", .proc = .{ .stdout = "public-serp-key-1" }, .want = "SERPdive credential resolution failed: invalid-source" },
        .{ .id = "serpdive", .settings = "{\"serpdiveApiKey\":\"$UNSET_PUBLIC_NAME\"}", .proc = .{}, .want = "SERPdive credential resolution failed: environment-empty" },
        .{ .id = "parallel", .settings = "{\"parallelApiKey\":\"!print-public-key\"}", .proc = .{ .code = 1 }, .want = "Parallel credential resolution failed: command-failed" },
        .{ .id = "parallel", .settings = "{\"parallelApiKey\":\"${bad-name}\"}", .proc = .{}, .want = "Parallel credential resolution failed: invalid-source" },
    };
    // Valid env keys: an explicit `!`/`$` source still wins, and its failure stands.
    const env: []const Env = &.{ no_dir, .{ .key = "PARALLEL_API_KEY", .value = "public-test-key-123" }, .{ .key = "TINYFISH_API_KEY", .value = "public-tiny-key-1" }, .{ .key = "SERPDIVE_API_KEY", .value = "public-serp-key-1" } };
    for (cases) |case| {
        var proc = case.proc;
        var fake: Fake = .{ .reply = "{\"results\":[]}" };
        const r = try runCtx(a, &fake, case.id, env, case.settings, .{}, &proc);
        try std.testing.expectEqualStrings("credential", r.kind);
        try std.testing.expectEqualStrings(case.want, r.message);
        try std.testing.expectEqual(@as(usize, 0), fake.calls);
    }
}

test "P23-routes-next tinyfish and serpdive !cmd keys reach the request header" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tp: Proc = .{ .stdout = "public-tiny-cmd-1\n" };
    var tiny: Fake = .{ .reply = "{\"results\":[]}" };
    _ = try runCtx(a, &tiny, "tinyfish", &.{ no_dir, .{ .key = "TINYFISH_API_KEY", .value = "public-tiny-key-1" } }, "{\"tinyfishApiKey\":\"!print-public-key\"}", .{}, &tp);
    try std.testing.expectEqualStrings("X-API-Key: public-tiny-cmd-1", tiny.credHeader());
    var sp: Proc = .{ .stdout = "public-serp-cmd-1" };
    var serp: Fake = .{ .reply = "{\"results\":[]}" };
    _ = try runCtx(a, &serp, "serpdive", &.{ no_dir, .{ .key = "PATH", .value = "/usr/bin" }, .{ .key = "PUBLIC_NOT_INHERITED", .value = "x" } }, "{\"serpdiveApiKey\":\"!print-public-key\"}", .{}, &sp);
    try std.testing.expectEqualStrings("Authorization: Bearer public-serp-cmd-1", serp.credHeader());
    try std.testing.expectEqual(@as(usize, 1), sp.calls);
    // Command contract: allow-listed env only, 5 s timeout, 16 KiB + 1 caps.
    try std.testing.expectEqualStrings("print-public-key", sp.last());
    try std.testing.expectEqual(@as(?u64, 5000), sp.timeout_ms);
    try std.testing.expectEqual(@as(usize, 16_385), sp.stdout_limit);
    try std.testing.expectEqual(@as(usize, 16_385), sp.stderr_limit);
    try std.testing.expect(sp.env_has_path);
    try std.testing.expect(!sp.env_has_other);
}

fn oomCmd(alloc: std.mem.Allocator) !void {
    const cases = [_]struct { id: []const u8, settings: []const u8, proc: Proc, opts: ws.Options }{
        .{ .id = "parallel", .settings = "{\"parallelApiKey\":\"!print-public-key\"}", .proc = .{ .stdout = "public-cmd-key-1" }, .opts = .{ .recency = .month, .domains = &.{"ziglang.org"} } },
        .{ .id = "tinyfish", .settings = "{\"tinyfishApiKey\":\"!print-public-key\"}", .proc = .{ .code = 2 }, .opts = .{} },
        .{ .id = "serpdive", .settings = "{\"serpdiveApiKey\":\"!print-public-key\"}", .proc = .{ .stdout = "public-serp-cmd-1" }, .opts = .{} },
    };
    for (cases) |case| {
        var proc = case.proc;
        var fake: Fake = .{ .reply = "{\"results\":[{\"url\":\"https://ziglang.org/\",\"title\":\"Zig\",\"excerpts\":[\"Fast\"]}]}" };
        var env: plugin.WindowsEnv = .{ .entries = &.{no_dir} };
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, case.settings, .{});
        defer parsed.deinit();
        var config: ws.Config = .{};
        config.settings = &parsed.value;
        const ctx: plugin.Ctx = .{ .alloc = alloc, .env = env.env(), .http = &fake.http, .now_ms = fixed_now_ms, .proc = proc.runner() };
        const outcome = try routes.search(&ctx, &config, case.id, "zig lang", case.opts);
        outcome.deinit(alloc);
    }
}

test "P23-routes-next !cmd and after_date allocation failures leak nothing" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, oomCmd, .{});
}

// ------------------------------------------------ P23-routes-last
// brightdata (brightdata.ts) and baizhi (baizhi.ts), pinned to pi-web-access
// 0.33.0. Wire strings come from the public Node oracle
// `.zig-cache/oracle-bd.mjs` (URLSearchParams, JSON.stringify, untrustedText).
// RED until the batch lands.

const bd_key: Env = .{ .key = "BRIGHTDATA_API_KEY", .value = "public-bd-key-1" };
const bd_zone: Env = .{ .key = "BRIGHTDATA_SERP_ZONE", .value = "serp_zone1" };

test "P23-routes-last brightdata request contract, site: query, tbs, local filter and answer" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fake: Fake = .{ .reply =
    \\{"organic":[{"link":" https://ziglang.org/learn ","title":" Learn ","description":"Docs\n  here"},{"link":"https://example.com/x","title":"Ex"},{"title":"no link"},{"link":"https://zig.news/a","title":""},{"link":"https://other.org/","title":"Other"}]}
    };
    const r = try run(a, &fake, "brightdata", &.{ no_dir, bd_key, bd_zone }, null, .{ .recency = .week, .domains = &.{ "ziglang.org", "zig.news", "-example.com" } }, null);
    try oh.snap(@src(),
        \\core.tools.plugins.web_access_search_routes_test.Next
        \\  .kind: []const u8
        \\    "ok"
        \\  .message: []const u8
        \\    "Docs here
        \\Source: Learn (https://ziglang.org/learn)
        \\
        \\Source: Source 2 (https://zig.news/a)"
        \\  .titles: []const []const u8
        \\    [0]: []const u8
        \\      "Learn"
        \\    [1]: []const u8
        \\      "Source 2"
        \\  .urls: []const []const u8
        \\    [0]: []const u8
        \\      "https://ziglang.org/learn"
        \\    [1]: []const u8
        \\      "https://zig.news/a"
        \\  .snippets: []const []const u8
        \\    [0]: []const u8
        \\      "Docs here"
        \\    [1]: []const u8
        \\      ""
    ).expectEqual(r);
    try std.testing.expectEqualStrings("https://api.brightdata.com/request", fake.url(0));
    try std.testing.expectEqual(plugin.Http.Method.post, fake.method);
    try std.testing.expectEqual(@as(?u64, 60_000), fake.timeout);
    try std.testing.expectEqualStrings("Authorization: Bearer public-bd-key-1", fake.credHeader());
    try std.testing.expectEqualStrings(
        \\{"url":"https://www.google.com/search?q=zig+lang+site%3Aziglang.org+OR+site%3Azig.news+-site%3Aexample.com&num=10&tbs=qdr%3Aw&brd_json=1","zone":"serp_zone1","format":"raw","data_format":"parsed_light"}
    , fake.body[0..fake.body_len]);
    // num = min(n + 5, 20), no tbs without recency; settings zone when env is unset.
    var wide: Fake = .{ .reply = "{\"organic\":[]}" };
    const w = try run(a, &wide, "brightdata", &.{ no_dir, bd_key }, "{\"brightdataSerpZone\":\" serp_zone1 \"}", .{ .num_results = 20 }, null);
    try std.testing.expectEqualStrings("ok", w.kind);
    try std.testing.expectEqualStrings("", w.message);
    try std.testing.expectEqualStrings(
        \\{"url":"https://www.google.com/search?q=zig+lang&num=20&brd_json=1","zone":"serp_zone1","format":"raw","data_format":"parsed_light"}
    , wide.body[0..wide.body_len]);
}

test "P23-routes-last brightdata zone is checked before the key and before any command" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const missing = "Bright Data SERP zone is invalid or missing. Either:\n  1. Create " ++ ws_json ++ " with { \"brightdataSerpZone\": \"your_serp_zone\" }\n  2. Set BRIGHTDATA_SERP_ZONE environment variable\nThe zone must be of Bright Data type `serp`; a Web Unlocker zone is a different product and does not return SERP JSON.\nCreate one at https://brightdata.com/cp/zones";
    var proc: Proc = .{ .stdout = "public-bd-cmd-1" };
    var none: Fake = .{};
    const n = try runCtx(a, &none, "brightdata", &.{no_dir}, "{\"brightdataApiKey\":\"!print-public-key\"}", .{}, &proc);
    try std.testing.expectEqualStrings(missing, n.message);
    try std.testing.expectEqual(@as(usize, 0), proc.calls);
    try std.testing.expectEqual(@as(usize, 0), none.calls);
    // A set-but-malformed env zone is named and never falls back to settings.
    var bad: Fake = .{};
    const b = try run(a, &bad, "brightdata", &.{ no_dir, bd_key, .{ .key = "BRIGHTDATA_SERP_ZONE", .value = " bad zone! " } }, "{\"brightdataSerpZone\":\"serp_zone1\"}", .{}, null);
    try std.testing.expectEqualStrings("Bright Data SERP zone is invalid: BRIGHTDATA_SERP_ZONE must be a zone name of letters, digits, \"-\", or \"_\" (got \"bad zone!\").\nThe zone must be of Bright Data type `serp`; a Web Unlocker zone (type `unblocker`) is a different product and does not return SERP JSON.\nCreate or rename one at https://brightdata.com/cp/zones", b.message);
    try std.testing.expectEqual(@as(usize, 0), bad.calls);
    // Zone fine, key missing: the package's missing-key text, credential kind.
    var nokey: Fake = .{};
    const k = try run(a, &nokey, "brightdata", &.{ no_dir, bd_zone }, null, .{}, null);
    try std.testing.expectEqualStrings("credential", k.kind);
    try std.testing.expectEqualStrings("Bright Data API key not found. Either:\n  1. Create " ++ ws_json ++ " with { \"brightdataApiKey\": \"your-key\" }\n  2. Set BRIGHTDATA_API_KEY environment variable\nGet a key at https://brightdata.com/cp/setting/users", k.message);
    try std.testing.expectEqual(@as(usize, 0), nokey.calls);
}

test "P23-routes-last brightdata credentials: !cmd key, typed failure, env precedence" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ok_proc: Proc = .{ .stdout = "public-bd-cmd-1\n" };
    var ok: Fake = .{ .reply = "{\"organic\":[]}" };
    _ = try runCtx(a, &ok, "brightdata", &.{ no_dir, bd_key, bd_zone }, "{\"brightdataApiKey\":\"!print-public-key\"}", .{}, &ok_proc);
    try std.testing.expectEqualStrings("Authorization: Bearer public-bd-cmd-1", ok.credHeader());
    try std.testing.expectEqualStrings("print-public-key", ok_proc.last());
    try std.testing.expectEqual(@as(?u64, 5000), ok_proc.timeout_ms);
    var bad_proc: Proc = .{ .code = 1 };
    var bad: Fake = .{};
    const b = try runCtx(a, &bad, "brightdata", &.{ no_dir, bd_key, bd_zone }, "{\"brightdataApiKey\":\"!print-public-key\"}", .{}, &bad_proc);
    try std.testing.expectEqualStrings("credential", b.kind);
    try std.testing.expectEqualStrings("Bright Data credential resolution failed: command-failed", b.message);
    try std.testing.expectEqual(@as(usize, 0), bad.calls);
    var env_wins: Fake = .{ .reply = "{\"organic\":[]}" };
    _ = try run(a, &env_wins, "brightdata", &.{ no_dir, bd_key, bd_zone }, "{\"brightdataApiKey\":\"public-bd-cfg-1\"}", .{}, null);
    try std.testing.expectEqualStrings("Authorization: Bearer public-bd-key-1", env_wins.credHeader());
}

test "P23-routes-last brightdata errors name the zone, redact, and defang upstream status text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env: []const Env = &.{ no_dir, bd_key, bd_zone };
    const cases = [_]struct { status: u16 = 200, reply: []const u8, kind: []const u8, want: []const u8 }{
        .{ .status = 503, .reply = "Error 503\n\n  you hit your Rate Limit for public-bd-key-1", .kind = "transient", .want = "Bright Data API error 503 for zone serp_zone1: upstream 503 you hit your upstream rate-limit notice for [redacted]" },
        .{ .reply = " \n ", .kind = "invalid-response", .want = "Bright Data API returned empty response for zone serp_zone1" },
        .{ .reply = "public-bd-key-1 <html>", .kind = "invalid-response", .want = "Bright Data API returned invalid JSON for zone serp_zone1: [redacted] <html>" },
        .{ .reply = "[]", .kind = "invalid-response", .want = "Bright Data API returned invalid response for zone serp_zone1: expected an object envelope" },
        .{ .reply = "{\"error\":\"token public-bd-key-1 bad\",\"code\":\"zone_missing\"}", .kind = "invalid-response", .want = "Bright Data API returned invalid response for zone serp_zone1: Bright Data reported an error instead of a SERP: token [redacted] bad, code zone_missing" },
        .{ .reply = "{}", .kind = "invalid-response", .want = "Bright Data API returned invalid response for zone serp_zone1: expected an organic array and the envelope carried none. A `serp` zone queried with brd_json=1 returns { organic: [...] }; a zone of type `unblocker`, or a missing brd_json=1, is the usual cause" },
        .{ .reply = "{\"organic\":{}}", .kind = "invalid-response", .want = "Bright Data API returned invalid response for zone serp_zone1: expected organic array" },
        .{ .reply = "{\"organic\":[{\"link\":\"https://ziglang.org/\"},7]}", .kind = "invalid-response", .want = "Bright Data API returned invalid response for zone serp_zone1: expected organic[1] object" },
    };
    for (cases) |case| {
        var fake: Fake = .{ .status = case.status, .reply = case.reply };
        const r = try run(a, &fake, "brightdata", env, null, .{}, null);
        try std.testing.expectEqualStrings(case.kind, r.kind);
        try std.testing.expectEqualStrings(case.want, r.message);
    }
    var gone: Fake = .{ .fail = .aborted, .fail_text = "fetch failed public-bd-key-1" };
    const g = try run(a, &gone, "brightdata", env, null, .{}, null);
    try std.testing.expectEqualStrings("aborted", g.kind);
    try std.testing.expectEqualStrings("fetch failed [redacted]", g.message);
    var canceled: Canceled = .{};
    var never: Fake = .{};
    const c = try run(a, &never, "brightdata", env, null, .{}, &canceled.src);
    try std.testing.expectEqualStrings("aborted", c.kind);
    try std.testing.expectEqual(@as(usize, 0), never.calls);
}

const bz_key: Env = .{ .key = "BAIZHI_API_KEY", .value = "public-bz-key-1" };
const bz_url = "https://agent-toolkit.app.baizhi.cloud/mcp";
const bz_init = "{\"jsonrpc\":\"2.0\",\"id\":0,\"result\":{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{\"tools\":{}},\"serverInfo\":{\"name\":\"baizhi\",\"version\":\"1\"}}}";

test "P23-routes-last baizhi MCP tool call, fixed endpoint, arguments and preserved payload" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const call = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"structuredContent\":{\"hits\":1},\"content\":[{\"type\":\"text\",\"text\":\"Zig public-bz-key-1\"},{\"type\":\"text\",\"text\":\"  \"},{\"type\":\"image\",\"data\":\"x\"}]}}";
    var fake: Fake = .{ .replies = &.{ bz_init, "", call, "" } };
    const r = try run(a, &fake, "baizhi", &.{ no_dir, bz_key }, null, .{ .num_results = 30, .domains = &.{ "ZigLang.org", "-example.com", "ziglang.org" } }, null);
    try std.testing.expectEqualStrings("ok", r.kind);
    try std.testing.expectEqualStrings("{\n  \"hits\": 1\n}\n\nZig [redacted]", r.message);
    try std.testing.expectEqual(@as(usize, 0), r.urls.len);
    try std.testing.expectEqualStrings(bz_url, fake.url(0));
    try std.testing.expectEqualStrings(bz_url, fake.url(1));
    try std.testing.expectEqual(@as(u8, 0), fake.redirects);
    try std.testing.expectEqualStrings("Authorization: Bearer public-bz-key-1", fake.credHeader());
    try std.testing.expect(fake.calls >= 3);
    // Default month window; count clamped to 20; filter lists deduped.
    var args: Fake = .{ .replies = &.{ bz_init, "", call } };
    _ = try run(a, &args, "baizhi", &.{ no_dir, bz_key }, null, .{ .num_results = 30, .domains = &.{ "ZigLang.org", "-example.com", "ziglang.org" } }, null);
    try std.testing.expect(std.mem.indexOf(u8, args.tool[0..args.tool_len],
        \\"params":{"name":"websearch_search","arguments":{"query":"zig lang","count":20,"need_summary":false,"time_range":"month","filter":{"domains":["ziglang.org"],"exclude_domains":["example.com"]}}}
    ) != null);
    var week: Fake = .{ .replies = &.{ bz_init, "", call } };
    _ = try run(a, &week, "baizhi", &.{ no_dir, bz_key }, null, .{ .recency = .week }, null);
    try std.testing.expect(std.mem.indexOf(u8, week.tool[0..week.tool_len],
        \\"arguments":{"query":"zig lang","count":5,"need_summary":false,"time_range":"week"}}
    ) != null);
}

test "P23-routes-last baizhi credentials and sanitized failures" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var none: Fake = .{};
    const n = try run(a, &none, "baizhi", &.{no_dir}, null, .{}, null);
    try std.testing.expectEqualStrings("credential", n.kind);
    try std.testing.expectEqualStrings("Baizhi API key not found. Set BAIZHI_API_KEY or baizhiApiKey in web-search.json. Get your own key at https://agent-toolkit.app.baizhi.cloud/", n.message);
    try std.testing.expectEqual(@as(usize, 0), none.calls);
    var bad_proc: Proc = .{ .stdout = "" };
    var bad: Fake = .{};
    const b = try runCtx(a, &bad, "baizhi", &.{ no_dir, bz_key }, "{\"baizhiApiKey\":\"!print-public-key\"}", .{}, &bad_proc);
    try std.testing.expectEqualStrings("credential", b.kind);
    try std.testing.expectEqualStrings("Baizhi credential resolution failed: command-empty", b.message);
    try std.testing.expectEqual(@as(usize, 0), bad.calls);
    var cmd_proc: Proc = .{ .stdout = "public-bz-cmd-1" };
    var cmd: Fake = .{ .replies = &.{ bz_init, "", "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"ok\"}]}}" } };
    const c = try runCtx(a, &cmd, "baizhi", &.{ no_dir, bz_key }, "{\"baizhiApiKey\":\"!print-public-key\"}", .{}, &cmd_proc);
    try std.testing.expectEqualStrings("ok", c.message);
    try std.testing.expectEqualStrings("Authorization: Bearer public-bz-cmd-1", cmd.credHeader());
    const cases = [_]struct { fake: Fake, kind: []const u8, want: []const u8 }{
        .{ .fake = .{ .status = 401, .reply = "denied public-bz-key-1" }, .kind = "auth", .want = "Baizhi HTTP 401 request failed; check your API key, account and service status" },
        .{ .fake = .{ .fail = .network, .fail_text = "fetch failed public-bz-key-1" }, .kind = "network", .want = "Baizhi network request failed" },
        .{ .fake = .{ .replies = &.{ bz_init, "", "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"isError\":true,\"content\":[{\"type\":\"text\",\"text\":\"public-bz-key-1\"}]}}" } }, .kind = "unknown", .want = "Baizhi search tool returned an error" },
        .{ .fake = .{ .replies = &.{ bz_init, "", "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"content\":[]}}" } }, .kind = "invalid-response", .want = "Baizhi returned invalid response: no search text or structured content" },
        .{ .fake = .{ .replies = &.{ bz_init, "", "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32602,\"message\":\"bad public-bz-key-1\"}}" } }, .kind = "invalid-response", .want = "Baizhi returned invalid response" },
        .{ .fake = .{ .replies = &.{ bz_init, "", "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32000,\"message\":\"public-bz-key-1\"}}" } }, .kind = "unknown", .want = "Baizhi MCP request failed; check your connection, API key and account status" },
        .{ .fake = .{ .replies = &.{ bz_init, "", "not json public-bz-key-1" } }, .kind = "invalid-response", .want = "Baizhi returned invalid response" },
    };
    for (cases) |case| {
        var fake = case.fake;
        const r = try run(a, &fake, "baizhi", &.{ no_dir, bz_key }, null, .{}, null);
        try std.testing.expectEqualStrings(case.kind, r.kind);
        try std.testing.expectEqualStrings(case.want, r.message);
        try std.testing.expect(std.mem.indexOf(u8, r.message, "public-bz-key-1") == null);
    }
    var canceled: Canceled = .{};
    var never: Fake = .{};
    const x = try run(a, &never, "baizhi", &.{ no_dir, bz_key }, null, .{}, &canceled.src);
    try std.testing.expectEqualStrings("aborted", x.kind);
    try std.testing.expectEqualStrings("Aborted", x.message);
    try std.testing.expectEqual(@as(usize, 0), never.calls);
    // Invalid domain filter fails before any credential or request.
    var dom: Fake = .{};
    const d = try run(a, &dom, "baizhi", &.{ no_dir, bz_key }, null, .{ .domains = &.{"-"} }, null);
    try std.testing.expectEqualStrings("Baizhi domain filter must contain a valid domain", d.message);
    try std.testing.expectEqual(@as(usize, 0), dom.calls);
}

fn oomLast(alloc: std.mem.Allocator) !void {
    const cases = [_]struct { id: []const u8, replies: []const []const u8, settings: []const u8, proc: Proc }{
        .{ .id = "brightdata", .replies = &.{"{\"organic\":[{\"link\":\"https://ziglang.org/\",\"title\":\"Zig\",\"description\":\"Fast\"}]}"}, .settings = "{\"brightdataApiKey\":\"!print-public-key\"}", .proc = .{ .stdout = "public-bd-cmd-1" } },
        .{ .id = "brightdata", .replies = &.{"{\"error\":\"x public-bd-key-1\"}"}, .settings = "{}", .proc = .{} },
        .{ .id = "baizhi", .replies = &.{ bz_init, "", "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"structuredContent\":{\"a\":1},\"content\":[{\"type\":\"text\",\"text\":\"Zig\"}]}}", "" }, .settings = "{}", .proc = .{} },
        .{ .id = "baizhi", .replies = &.{ bz_init, "", "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32000,\"message\":\"x\"}}" }, .settings = "{\"baizhiApiKey\":\"!print-public-key\"}", .proc = .{ .stdout = "public-bz-cmd-1" } },
    };
    for (cases) |case| {
        var proc = case.proc;
        var fake: Fake = .{ .replies = case.replies };
        var env: plugin.WindowsEnv = .{ .entries = &.{ no_dir, bd_key, bd_zone, bz_key } };
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, case.settings, .{});
        defer parsed.deinit();
        var config: ws.Config = .{};
        config.settings = &parsed.value;
        const ctx: plugin.Ctx = .{ .alloc = alloc, .env = env.env(), .http = &fake.http, .now_ms = fixed_now_ms, .proc = proc.runner() };
        const outcome = try routes.search(&ctx, &config, case.id, "zig lang", .{ .recency = .day, .domains = &.{"ziglang.org"} });
        outcome.deinit(alloc);
    }
}

// ------------------------------------------------ P23-routes-avail
// Source: .zig-cache/public-source-0.33.0 — duckduckgo.ts:47 / parallel-mcp.ts:182
// (always true), parallel.ts:103-138 (hasConfiguredApiKey: env/config >= 8 chars
// and not denylisted, `$`/`!` config via hasCredentialSource), tinyfish.ts:104,
// serpdive.ts:207, baizhi.ts:29 (hasCredentialSource), brightdata.ts:435 (zone
// valid AND credential source; never throws), credential-source.ts:145
// (`!`/`$` config counts without resolving; else trimmed env or config).

fn avail(id: []const u8, entries: []const Env, settings: ?[]const u8) !bool {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fake: Fake = .{};
    var proc: Proc = .{ .stdout = "public-never-run" };
    var env: plugin.WindowsEnv = .{ .entries = entries };
    const ctx: plugin.Ctx = .{ .alloc = a, .env = env.env(), .http = &fake.http, .now_ms = fixed_now_ms, .proc = proc.runner() };
    var config: ws.Config = .{};
    var root: std.json.Value = undefined;
    if (settings) |json| {
        root = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
        config.settings = &root;
    }
    const got = try routes.available(&ctx, &config, id);
    // Pure predicate: no request, no credential command.
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
    try std.testing.expectEqual(@as(usize, 0), proc.calls);
    return got;
}

test "P23-routes-avail anonymous duckduckgo and parallel-mcp are always available" {
    try std.testing.expect(try avail("duckduckgo", &.{no_dir}, null));
    try std.testing.expect(try avail("parallel-mcp", &.{no_dir}, null));
    try std.testing.expect(try avail("parallel-mcp", &.{no_dir}, "{\"parallelApiKey\":\"\"}"));
}

test "P23-routes-avail parallel: length/placeholder guard, $/! config counts unresolved" {
    const k = "PARALLEL_API_KEY";
    try std.testing.expect(!try avail("parallel", &.{no_dir}, null));
    try std.testing.expect(try avail("parallel", &.{ no_dir, .{ .key = k, .value = " public-12 " } }, null));
    try std.testing.expect(!try avail("parallel", &.{ no_dir, .{ .key = k, .value = "short7x" } }, null));
    try std.testing.expect(!try avail("parallel", &.{ no_dir, .{ .key = k, .value = "parallel_api_key" } }, null));
    try std.testing.expect(!try avail("parallel", &.{ no_dir, .{ .key = k, .value = "   " } }, "{\"parallelApiKey\":\"your-key\"}"));
    try std.testing.expect(try avail("parallel", &.{no_dir}, "{\"parallelApiKey\":\"public-cfg-123\"}"));
    try std.testing.expect(try avail("parallel", &.{no_dir}, "{\"parallelApiKey\":\"!print-public-key\"}"));
    try std.testing.expect(try avail("parallel", &.{no_dir}, "{\"parallelApiKey\":\"$UNSET_PUBLIC_VAR\"}"));
    try std.testing.expect(!try avail("parallel", &.{no_dir}, "{\"parallelApiKey\":7}"));
}

test "P23-routes-avail credential-source providers: tinyfish, serpdive, baizhi" {
    const Row = struct { id: []const u8, env: []const u8, setting: []const u8 };
    const rows = [_]Row{
        .{ .id = "tinyfish", .env = "TINYFISH_API_KEY", .setting = "tinyfishApiKey" },
        .{ .id = "serpdive", .env = "SERPDIVE_API_KEY", .setting = "serpdiveApiKey" },
        .{ .id = "baizhi", .env = "BAIZHI_API_KEY", .setting = "baizhiApiKey" },
    };
    var buf: [128]u8 = undefined;
    for (rows) |r| {
        try std.testing.expect(!try avail(r.id, &.{no_dir}, null));
        try std.testing.expect(!try avail(r.id, &.{ no_dir, .{ .key = r.env, .value = "  " } }, null));
        // No length/placeholder guard here: any non-blank value counts.
        try std.testing.expect(try avail(r.id, &.{ no_dir, .{ .key = r.env, .value = "x" } }, null));
        const cfg = try std.fmt.bufPrint(&buf, "{{\"{s}\":\" k \"}}", .{r.setting});
        try std.testing.expect(try avail(r.id, &.{no_dir}, cfg));
        const cmd = try std.fmt.bufPrint(&buf, "{{\"{s}\":\"!print-public-key\"}}", .{r.setting});
        try std.testing.expect(try avail(r.id, &.{no_dir}, cmd));
        const ref = try std.fmt.bufPrint(&buf, "{{\"{s}\":\"$UNSET_PUBLIC_VAR\"}}", .{r.setting});
        try std.testing.expect(try avail(r.id, &.{no_dir}, ref));
        const blank = try std.fmt.bufPrint(&buf, "{{\"{s}\":\"   \"}}", .{r.setting});
        try std.testing.expect(!try avail(r.id, &.{no_dir}, blank));
    }
}

test "P23-routes-avail brightdata needs a valid zone and a credential source, never throws" {
    const id = "brightdata";
    try std.testing.expect(!try avail(id, &.{no_dir}, null));
    try std.testing.expect(!try avail(id, &.{ no_dir, bd_key }, null));
    try std.testing.expect(!try avail(id, &.{ no_dir, bd_zone }, null));
    try std.testing.expect(try avail(id, &.{ no_dir, bd_key, bd_zone }, null));
    try std.testing.expect(try avail(id, &.{ no_dir, bd_key }, "{\"brightdataSerpZone\":\" serp_zone1 \"}"));
    try std.testing.expect(try avail(id, &.{ no_dir, bd_zone }, "{\"brightdataApiKey\":\"!print-public-key\"}"));
    // Present env zone decides even when malformed; settings zone is not a fallback.
    try std.testing.expect(!try avail(id, &.{ no_dir, bd_key, .{ .key = "BRIGHTDATA_SERP_ZONE", .value = "bad zone!" } }, "{\"brightdataSerpZone\":\"serp_zone1\"}"));
    try std.testing.expect(!try avail(id, &.{ no_dir, bd_key }, "{\"brightdataSerpZone\":7}"));
}

test "P23-routes-avail unrouted ids are unavailable" {
    try std.testing.expect(!try avail("brave", &.{ no_dir, .{ .key = "BRAVE_API_KEY", .value = "public-brave-1" } }, null));
    try std.testing.expect(!try avail("", &.{no_dir}, null));
}

test "P23-routes-last allocation failures leak nothing and surface OOM" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, oomLast, .{});
}
