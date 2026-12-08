//! P23 RED (first batch): the model-credential search providers `openai`,
//! `kimi` and `xai`, pinned to pi-web-access 0.33.0
//! (`.zig-cache/pinned-ref/pi-web-access@0.33.0/{openai,kimi,xai}-search.ts`).
//! Each test drives `web_access_search_models.search` with a fake model
//! `Access` and a fake `plugin.Http` and checks the wire request and the
//! parsed outcome. Public fake keys only; no network.
const std = @import("std");
const oh = @import("ohsnap"){};
const plugin = @import("../plugin.zig");
const tools = @import("../../tools.zig");
const ma = @import("../model_access.zig");
const ws = @import("web_access_search.zig");
const models = @import("web_access_search_models.zig");
const iog = @import("iog");

/// The product builds the settings path with `std.fs.path.join`, which (like
/// node's `path.join`) uses the host separator: on Windows the texts below read
/// `/nonexistent-pz-test\web-search.json`.
const settings_json = "/nonexistent-pz-test" ++ [_]u8{std.fs.path.sep} ++ "web-search.json";

const Seen = struct {
    method: plugin.Http.Method,
    url: []const u8,
    /// `Name: value` per request header, in send order, `\n` separated.
    headers: []const u8,
    max_redirects: u8,
    timeout_ms: ?u64,
    body: []const u8,
};

const FakeHttp = struct {
    const Bind = plugin.Http.Bind(FakeHttp, fetch);
    http: plugin.Http = .{ .vt = &Bind.vt },
    status: u16 = 200,
    reply: []const u8 = "",
    content_type: ?[]const u8 = null,
    fail: ?plugin.Http.FailureReason = null,
    seen: std.ArrayList(Seen) = .empty,
    arena: std.mem.Allocator,
    /// Fake Google OAuth token endpoint (ADC); null leaves it unhandled.
    token_reply: ?[]const u8 = null,
    token_status: u16 = 200,

    fn fetch(self: *FakeHttp, alloc: std.mem.Allocator, req: plugin.Http.Request, _: ?*tools.CancelSrc) error{OutOfMemory}!plugin.Http.Reply {
        const a = self.arena;
        var hs: std.ArrayList(u8) = .empty;
        for (req.headers, 0..) |h, i| {
            if (i != 0) try hs.append(a, '\n');
            try hs.print(a, "{s}: {s}", .{ h.name, h.value });
        }
        try self.seen.append(a, .{ .method = req.method, .url = try a.dupe(u8, req.url), .headers = hs.items, .max_redirects = req.max_redirects, .timeout_ms = req.timeout_ms, .body = try a.dupe(u8, req.body orelse "") });
        if (self.token_reply) |tr| if (std.mem.eql(u8, req.url, "https://oauth2.googleapis.com/token"))
            return .{ .response = .{ .final_url = null, .status = self.token_status, .content_type = null, .body = try alloc.dupe(u8, tr) } };
        if (self.fail) |reason| return .{ .failed = .{ .phase = .fetch, .message = try alloc.dupe(u8, "socket hang up"), .reason = reason } };
        return .{ .response = .{ .final_url = null, .status = self.status, .content_type = if (self.content_type) |ct| try alloc.dupe(u8, ct) else null, .body = try alloc.dupe(u8, self.reply) } };
    }
};

/// The run's model registry: the catalog plus one auth answer per provider.
const FakeModels = struct {
    const Grant = struct { provider: []const u8, auth: ma.Auth };
    grants: []const Grant = &.{},
    asked: std.ArrayList([]const u8) = .empty,
    arena: std.mem.Allocator,

    fn access(self: *FakeModels, catalog: []const ma.ModelInfo) ma.Access {
        return .{ .models = catalog, .context = self, .auth_fn = auth };
    }

    fn auth(context: ?*anyopaque, _: std.mem.Allocator, model: ma.ModelInfo) anyerror!ma.Auth {
        const self: *FakeModels = @ptrCast(@alignCast(context.?));
        try self.asked.append(self.arena, try std.fmt.allocPrint(self.arena, "{s}/{s}", .{ model.provider, model.id }));
        for (self.grants) |g| if (std.mem.eql(u8, g.provider, model.provider)) return g.auth;
        return .{ .ok = false, .error_text = "No API key" };
    }
};

const Canceled = struct {
    cancel_src: tools.CancelSrc = .{ .vt = &Bind.vt },
    const Bind = tools.CancelSrc.Bind(Canceled, yes);
    fn yes(_: *Canceled) bool {
        return true;
    }
};

const Case = struct {
    id: []const u8,
    catalog: []const ma.ModelInfo = &.{},
    grants: []const FakeModels.Grant = &.{},
    env: []const plugin.WindowsEnv.Entry = &.{},
    status: u16 = 200,
    reply: []const u8 = "",
    content_type: ?[]const u8 = null,
    fail: ?plugin.Http.FailureReason = null,
    canceled: bool = false,
    opts: ws.Options = .{},
    /// web-search.json contents exposed as `Config.settings`.
    settings: ?[]const u8 = null,
    token_reply: ?[]const u8 = null,
    token_status: u16 = 200,
};

const Run = struct {
    seen: []const Seen,
    asked: []const []const u8,
    outcome: ws.Outcome,
    /// The answer, or the failure's full `Failure.text`.
    text: []const u8,
};

fn run(arena: std.mem.Allocator, case: Case) !Run {
    var fake: FakeHttp = .{ .status = case.status, .reply = case.reply, .content_type = case.content_type, .fail = case.fail, .arena = arena, .token_reply = case.token_reply, .token_status = case.token_status };
    var fm: FakeModels = .{ .grants = case.grants, .arena = arena };
    const access = fm.access(case.catalog);
    var entries: std.ArrayList(plugin.WindowsEnv.Entry) = .empty;
    try entries.append(arena, .{ .key = "PI_CODING_AGENT_DIR", .value = "/nonexistent-pz-test" });
    try entries.appendSlice(arena, case.env);
    var env: plugin.WindowsEnv = .{ .entries = entries.items };
    var stop: Canceled = .{};
    const ctx: plugin.Ctx = .{ .alloc = arena, .env = env.env(), .http = &fake.http, .models = &access, .cancel = if (case.canceled) &stop.cancel_src else null };
    var config: ws.Config = .{};
    if (case.settings) |json| {
        const root = try arena.create(std.json.Value);
        root.* = try std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{});
        config.settings = root;
    }
    const outcome = try models.search(&ctx, &config, case.id, "zig lang", case.opts);
    const text = switch (outcome) {
        .ok => |r| r.answer,
        .failed => |f| try f.text(arena, ws.label(case.id)),
    };
    return .{ .seen = fake.seen.items, .asked = fm.asked.items, .outcome = outcome, .text = text };
}

fn expectFailure(r: Run, kind: ws.Failure.Kind, text: []const u8) !void {
    try std.testing.expect(r.outcome == .failed);
    try std.testing.expectEqual(kind, r.outcome.failed.kind);
    try std.testing.expectEqualStrings(text, r.text);
}

const key = "public-test-key";
const ok_auth: ma.Auth = .{ .ok = true, .api_key = key };

// ---------------------------------------------------------------- openai

const openai_catalog = [_]ma.ModelInfo{
    .{ .provider = "openai", .id = "gpt-5.9", .api = "openai-responses" },
    .{ .provider = "openai", .id = "gpt-5.10-pro", .api = "openai-responses" },
    .{ .provider = "openai", .id = "gpt-5.10", .api = "openai-responses" },
    .{ .provider = "openai", .id = "gpt-4o-mini", .api = "openai-responses" },
};

const openai_json_reply =
    \\{"output":[{"type":"web_search_call","action":{"sources":[{"url":"https://ziglang.org/learn/?utm_source=openai","title":"Learn"}]}},{"type":"message","content":[{"type":"output_text","text":"Zig is a language.","annotations":[{"type":"url_citation","url":"https://ziglang.org/?utm_source=openai","title":"Zig","start_index":0,"end_index":18}]}]}]}
;

// openai-search.ts pickSearchModel + buildRequestBody + buildHeaders:
// pro excluded, numeric sort picks gpt-5.10, credentials never redirect.
test "P23-models openai request from Pi credentials" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try run(arena.allocator(), .{
        .id = "openai",
        .catalog = &openai_catalog,
        .grants = &.{.{ .provider = "openai", .auth = .{ .ok = true, .api_key = key, .headers = &.{.{ .name = "X-Org", .value = "o1" }} } }},
        .reply = openai_json_reply,
        .content_type = "application/json",
        .opts = .{ .num_results = 3, .recency = .week, .domains = &.{ "ziglang.org", "-spam.com" } },
    });
    try std.testing.expectEqual(@as(usize, 1), r.seen.len);
    try oh.snap(@src(),
        \\core.tools.plugins.web_access_search_models_test.Seen
        \\  .method: core.tools.plugin.Http.Method
        \\    .post
        \\  .url: []const u8
        \\    "https://api.openai.com/v1/responses"
        \\  .headers: []const u8
        \\    "X-Org: o1
        \\Authorization: Bearer public-test-key
        \\Content-Type: application/json
        \\OpenAI-Beta: responses=experimental"
        \\  .max_redirects: u8 = 0
        \\  .timeout_ms: ?u64
        \\    60000
        \\  .body: []const u8
        \\    "{"model":"gpt-5.10","instructions":"Search the web and return a concise answer grounded only in the web results. Include clickable source citations in the response text when possible. Prefer sources from the past week. Prefer around 3 distinct sources. Only use sources from: ziglang.org. Do not use sources from: spam.com.","input":[{"role":"user","content":[{"type":"input_text","text":"zig lang"}]}],"tools":[{"type":"web_search","filters":{"allowed_domains":["ziglang.org"],"blocked_domains":["spam.com"]}}],"include":["web_search_call.action.sources"],"store":false,"stream":true,"tool_choice":"required","parallel_tool_calls":true}"
    ).expectEqual(r.seen[0]);
}

// Regression (LA2 wire0 model-auth-http-wire-red-20261105T103400Z): pin
// builds headers by object spread `{...model.headers, ...auth.headers}`, so a
// resolved per-model header REPLACES the same raw configured key (e.g. an
// unresolved `$PROBE_HEADER`); it must not be sent twice. Unrelated raw keys
// stay.
test "P23-models openai resolved auth header overrides same raw model header" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try run(arena.allocator(), .{
        .id = "openai",
        .catalog = &.{.{ .provider = "openai", .id = "gpt-5", .api = "openai-responses", .headers = &.{ .{ .name = "X-Adapter", .value = "$PROBE_HEADER" }, .{ .name = "X-Keep", .value = "k" } } }},
        .grants = &.{.{ .provider = "openai", .auth = .{ .ok = true, .api_key = key, .headers = &.{.{ .name = "X-Adapter", .value = "public-native-search-header" }} } }},
        .reply = openai_json_reply,
        .content_type = "application/json",
    });
    try std.testing.expectEqual(@as(usize, 1), r.seen.len);
    const h = r.seen[0].headers;
    try std.testing.expect(std.mem.indexOf(u8, h, "$PROBE_HEADER") == null);
    try std.testing.expect(std.mem.indexOf(u8, h, "X-Adapter: public-native-search-header") != null);
    const first = std.mem.indexOf(u8, h, "X-Adapter:").?;
    try std.testing.expect(std.mem.indexOf(u8, h[first + 1 ..], "X-Adapter:") == null);
    try std.testing.expect(std.mem.indexOf(u8, h, "X-Keep: k") != null);
    try std.testing.expect(std.mem.indexOf(u8, h, "Authorization: Bearer public-test-key") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.seen[0].body, "\"model\":\"gpt-5\"") != null);
}

// openai-search.ts extractSearchResults: citations first (snippet window),
// then call sources; utm_source=openai stripped.
test "P23-models openai parses json output" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try run(arena.allocator(), .{ .id = "openai", .catalog = &openai_catalog, .grants = &.{.{ .provider = "openai", .auth = ok_auth }}, .reply = openai_json_reply, .content_type = "application/json" });
    try std.testing.expect(r.outcome == .ok);
    try oh.snap(@src(),
        \\core.tools.plugins.web_access_search.Response
        \\  .provider: []const u8
        \\    "openai"
        \\  .answer: []u8
        \\    "Zig is a language."
        \\  .results: []core.tools.plugins.web_access_search.SearchResult
        \\    [0]: core.tools.plugins.web_access_search.SearchResult
        \\      .title: []u8
        \\        "Zig"
        \\      .url: []u8
        \\        "https://ziglang.org/"
        \\      .snippet: []u8
        \\        "Zig is a language."
        \\    [1]: core.tools.plugins.web_access_search.SearchResult
        \\      .title: []u8
        \\        "Learn"
        \\      .url: []u8
        \\        "https://ziglang.org/learn/"
        \\      .snippet: []u8
        \\        ""
    ).expectEqual(r.outcome.ok);
}

// openai-search.ts parseSse: `data:` events, output_item.done collected.
test "P23-models openai parses sse stream" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try run(arena.allocator(), .{
        .id = "openai",
        .catalog = &openai_catalog,
        .grants = &.{.{ .provider = "openai", .auth = ok_auth }},
        .content_type = "text/event-stream",
        .reply = "event: response.web_search_call.completed\n" ++
            "data: {\"type\":\"response.web_search_call.completed\"}\n\n" ++
            "data: {\"type\":\"response.output_item.done\",\"item\":{\"type\":\"web_search_call\",\"action\":{\"sources\":[{\"url\":\"https://ziglang.org/\",\"title\":\"Zig\"}]}}}\n\n" ++
            "data: {\"type\":\"response.output_item.done\",\"item\":{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"Fast.\"}]}}\n\n" ++
            "data: [DONE]\n\n",
    });
    try std.testing.expect(r.outcome == .ok);
    try std.testing.expectEqualStrings("Fast.", r.text);
    try std.testing.expectEqual(@as(usize, 1), r.outcome.ok.results.len);
    try std.testing.expectEqualStrings("https://ziglang.org/", r.outcome.ok.results[0].url);
}

// openai-search.ts: codex provider/JWT claim routes to the ChatGPT backend
// with account id and originator.
test "P23-models openai codex credentials use chatgpt backend" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // header {"alg":"none"} . payload {"https://api.openai.com/auth":{"chatgpt_account_id":"acct-1"}} . sig
    const jwt = "eyJhbGciOiJub25lIn0.eyJodHRwczovL2FwaS5vcGVuYWkuY29tL2F1dGgiOnsiY2hhdGdwdF9hY2NvdW50X2lkIjoiYWNjdC0xIn19.x";
    const r = try run(arena.allocator(), .{
        .id = "openai",
        .catalog = &.{.{ .provider = "openai-codex", .id = "gpt-5.6-terra", .api = "openai-codex-responses" }},
        .grants = &.{.{ .provider = "openai-codex", .auth = .{ .ok = true, .api_key = jwt } }},
        .reply = openai_json_reply,
    });
    try std.testing.expectEqual(@as(usize, 1), r.seen.len);
    try std.testing.expectEqualStrings("https://chatgpt.com/backend-api/codex/responses", r.seen[0].url);
    try std.testing.expect(std.mem.indexOf(u8, r.seen[0].headers, "chatgpt-account-id: acct-1") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.seen[0].headers, "originator: pi") != null);
    try std.testing.expect(std.mem.startsWith(u8, r.seen[0].body, "{\"model\":\"gpt-5.6-terra\","));
}

// No models, no OPENAI_API_KEY: nothing is sent.
test "P23-models openai without models or key is a credential failure" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try run(arena.allocator(), .{ .id = "openai" });
    try std.testing.expectEqual(@as(usize, 0), r.seen.len);
    try std.testing.expect(r.outcome == .failed);
    try std.testing.expectEqual(ws.Failure.Kind.credential, r.outcome.failed.kind);
    try std.testing.expect(std.mem.startsWith(u8, r.text, "OpenAI search failed (credential): "));
    try std.testing.expect(std.mem.indexOf(u8, r.outcome.failed.message, "search failed") == null);
}

// Failed model auth is skipped; OPENAI_API_KEY fallback uses gpt-5.6-terra.
test "P23-models openai auth failure falls back to env key" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try run(arena.allocator(), .{
        .id = "openai",
        .catalog = &openai_catalog,
        .env = &.{.{ .key = "OPENAI_API_KEY", .value = "public-env-key" }},
        .reply = openai_json_reply,
    });
    try std.testing.expectEqual(@as(usize, 1), r.asked.len);
    try std.testing.expectEqual(@as(usize, 1), r.seen.len);
    try std.testing.expect(std.mem.indexOf(u8, r.seen[0].headers, "Authorization: Bearer public-env-key") != null);
    try std.testing.expect(std.mem.startsWith(u8, r.seen[0].body, "{\"model\":\"gpt-5.6-terra\","));
}

// Custom non-OpenAI baseUrl is never sent Pi credentials.
test "P23-models openai custom provider baseUrl refuses credential reuse" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try run(arena.allocator(), .{
        .id = "openai",
        .catalog = &.{.{ .provider = "openai", .id = "gpt-5.9", .api = "openai-responses", .base_url = "https://proxy.example/v1" }},
        .grants = &.{.{ .provider = "openai", .auth = ok_auth }},
    });
    try std.testing.expectEqual(@as(usize, 0), r.seen.len);
    try std.testing.expect(r.outcome == .failed);
    try std.testing.expect(std.mem.indexOf(u8, r.text, "OpenAI web search cannot reuse Pi credentials with a custom baseUrl by default") != null);
}

// Status classification + redacted, prefix-free provider text.
test "P23-models openai http 401 is auth with redacted body" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try run(arena.allocator(), .{ .id = "openai", .catalog = &openai_catalog, .grants = &.{.{ .provider = "openai", .auth = ok_auth }}, .status = 401, .reply = "bad key public-test-key" });
    try expectFailure(r, .auth, "OpenAI search failed (auth): OpenAI API error 401: bad key [redacted]");
}

test "P23-models openai 400 unsupported web_search is unsupported" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try run(arena.allocator(), .{ .id = "openai", .catalog = &openai_catalog, .grants = &.{.{ .provider = "openai", .auth = ok_auth }}, .status = 400, .reply = "Tool 'web_search' is not supported with this model." });
    try expectFailure(r, .unsupported, "OpenAI search failed (unsupported): OpenAI API error 400: Tool 'web_search' is not supported with this model.");
}

test "P23-models openai missing web_search_call is invalid-response" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try run(arena.allocator(), .{ .id = "openai", .catalog = &openai_catalog, .grants = &.{.{ .provider = "openai", .auth = ok_auth }}, .reply = "{\"output\":[{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"hi\"}]}]}" });
    try expectFailure(r, .invalid_response, "OpenAI search failed (invalid-response): OpenAI web_search returned no web_search_call");
}

test "P23-models openai unparseable body is invalid-response" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try run(arena.allocator(), .{ .id = "openai", .catalog = &openai_catalog, .grants = &.{.{ .provider = "openai", .auth = ok_auth }}, .reply = "<html>" });
    try expectFailure(r, .invalid_response, "OpenAI search failed (invalid-response): OpenAI API returned no parseable response output");
}

// Unknown model API is skipped like no model.
test "P23-models openai unknown model api is not used" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try run(arena.allocator(), .{ .id = "openai", .catalog = &.{.{ .provider = "acme", .id = "gpt-5.9", .api = "acme-chat" }}, .grants = &.{.{ .provider = "acme", .auth = ok_auth }} });
    try std.testing.expectEqual(@as(usize, 0), r.seen.len);
    try std.testing.expectEqual(@as(usize, 0), r.asked.len);
    try std.testing.expectEqual(ws.Failure.Kind.credential, r.outcome.failed.kind);
}

test "P23-models openai cancel before send is aborted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try run(arena.allocator(), .{ .id = "openai", .catalog = &openai_catalog, .grants = &.{.{ .provider = "openai", .auth = ok_auth }}, .canceled = true });
    try std.testing.expectEqual(@as(usize, 0), r.seen.len);
    try std.testing.expectEqual(ws.Failure.Kind.aborted, r.outcome.failed.kind);
}

test "P23-models openai transport abort is aborted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try run(arena.allocator(), .{ .id = "openai", .catalog = &openai_catalog, .grants = &.{.{ .provider = "openai", .auth = ok_auth }}, .fail = .aborted });
    try std.testing.expectEqual(ws.Failure.Kind.aborted, r.outcome.failed.kind);
    try std.testing.expect(std.mem.startsWith(u8, r.text, "OpenAI search failed (aborted): "));
}

// ---------------------------------------------------------------- kimi

const kimi_catalog = [_]ma.ModelInfo{
    .{ .provider = "kimi-coding", .id = "k2", .api = "anthropic-messages" },
    .{ .provider = "kimi-code", .id = "k3", .api = "openai-completions" },
};

// kimi-search.ts searchWithKimi: POST {text_query}, 30s, tool-call id;
// first provider without a key is skipped, Authorization header fallback.
test "P23-models kimi request and results" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try run(arena.allocator(), .{
        .id = "kimi",
        .catalog = &kimi_catalog,
        .grants = &.{.{ .provider = "kimi-code", .auth = .{ .ok = true, .headers = &.{.{ .name = "Authorization", .value = "Bearer public-test-key" }} } }},
        .reply =
        \\{"search_results":[{"title":"Zig","url":"https://ziglang.org/","snippet":"Fast"},{"title":"x","url":"ftp://x/"},{"title":" ","url":"https://spam.com/a"},{"url":"https://ziglang.org/b"}]}
        ,
        .opts = .{ .num_results = 2, .domains = &.{"-spam.com"} },
    });
    try std.testing.expectEqual(@as(usize, 1), r.seen.len);
    const s = r.seen[0];
    try std.testing.expectEqual(plugin.Http.Method.post, s.method);
    try std.testing.expectEqualStrings("https://api.kimi.com/coding/v1/search", s.url);
    try std.testing.expectEqual(@as(?u64, 30000), s.timeout_ms);
    try std.testing.expectEqual(@as(u8, 0), s.max_redirects);
    try std.testing.expectEqualStrings("{\"text_query\":\"zig lang\"}", s.body);
    try std.testing.expect(std.mem.indexOf(u8, s.headers, "Authorization: Bearer public-test-key") != null);
    try std.testing.expect(std.mem.indexOf(u8, s.headers, "X-Msh-Tool-Call-Id: ") != null);
    try oh.snap(@src(),
        \\core.tools.plugins.web_access_search.Response
        \\  .provider: []const u8
        \\    "kimi"
        \\  .answer: []u8
        \\    "Fast
        \\Source: Zig (https://ziglang.org/)
        \\
        \\Source: https://ziglang.org/b (https://ziglang.org/b)"
        \\  .results: []core.tools.plugins.web_access_search.SearchResult
        \\    [0]: core.tools.plugins.web_access_search.SearchResult
        \\      .title: []u8
        \\        "Zig"
        \\      .url: []u8
        \\        "https://ziglang.org/"
        \\      .snippet: []u8
        \\        "Fast"
        \\    [1]: core.tools.plugins.web_access_search.SearchResult
        \\      .title: []u8
        \\        "https://ziglang.org/b"
        \\      .url: []u8
        \\        "https://ziglang.org/b"
        \\      .snippet: []u8
        \\        ""
    ).expectEqual(r.outcome.ok);
}

test "P23-models kimi without login is unavailable" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try run(arena.allocator(), .{ .id = "kimi", .catalog = &kimi_catalog });
    try std.testing.expectEqual(@as(usize, 0), r.seen.len);
    try std.testing.expectEqual(@as(usize, 2), r.asked.len);
    try expectFailure(r, .credential, "Kimi search failed (credential): Kimi Code web search unavailable. Run /login kimi-coding to authenticate a Kimi Code Plan account.");
}

test "P23-models kimi http 429 is quota" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try run(arena.allocator(), .{ .id = "kimi", .catalog = &kimi_catalog, .grants = &.{.{ .provider = "kimi-coding", .auth = ok_auth }}, .status = 429, .reply = "slow" });
    try expectFailure(r, .quota, "Kimi search failed (quota): Kimi Code search API error 429: slow");
}

test "P23-models kimi non-array search_results is invalid-response" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try run(arena.allocator(), .{ .id = "kimi", .catalog = &kimi_catalog, .grants = &.{.{ .provider = "kimi-coding", .auth = ok_auth }}, .reply = "{\"search_results\":{}}" });
    try expectFailure(r, .invalid_response, "Kimi search failed (invalid-response): Kimi Code search API returned an invalid response: search_results must be an array");
}

test "P23-models kimi transport timeout and cancel" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const t = try run(arena.allocator(), .{ .id = "kimi", .catalog = &kimi_catalog, .grants = &.{.{ .provider = "kimi-coding", .auth = ok_auth }}, .fail = .timeout });
    try std.testing.expect(t.outcome == .failed);
    try std.testing.expect(std.mem.indexOf(u8, t.text, "timed out") != null);
    const c = try run(arena.allocator(), .{ .id = "kimi", .catalog = &kimi_catalog, .grants = &.{.{ .provider = "kimi-coding", .auth = ok_auth }}, .canceled = true });
    try std.testing.expectEqual(@as(usize, 0), c.seen.len);
    try std.testing.expectEqual(ws.Failure.Kind.aborted, c.outcome.failed.kind);
}

// ---------------------------------------------------------------- xai

const xai_catalog = [_]ma.ModelInfo{
    .{ .provider = "xai", .id = "grok-build-0.1", .api = "openai-responses" },
    .{ .provider = "xai", .id = "grok-4.3", .api = "openai-responses" },
};

// xai-search.ts: first catalog candidate in pinned order (grok-4.5, 4.3, ...).
test "P23-models xai request and parse with citations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try run(arena.allocator(), .{
        .id = "xai",
        .catalog = &xai_catalog,
        .grants = &.{.{ .provider = "xai", .auth = ok_auth }},
        .reply =
        \\{"output":[{"type":"message","content":[{"type":"output_text","text":"Zig."}]}],"citations":["https://ziglang.org/"]}
        ,
        .opts = .{ .num_results = 2, .recency = .day },
    });
    try std.testing.expectEqual(@as(usize, 1), r.seen.len);
    try oh.snap(@src(),
        \\core.tools.plugins.web_access_search_models_test.Seen
        \\  .method: core.tools.plugin.Http.Method
        \\    .post
        \\  .url: []const u8
        \\    "https://api.x.ai/v1/responses"
        \\  .headers: []const u8
        \\    "Authorization: Bearer public-test-key
        \\Content-Type: application/json"
        \\  .max_redirects: u8 = 0
        \\  .timeout_ms: ?u64
        \\    60000
        \\  .body: []const u8
        \\    "{"model":"grok-4.3","input":"Search the web and answer using only what the web results say. Cite your sources inline. Prefer sources from the past 24 hours. Prefer around 2 distinct sources.\n\nzig lang","tools":[{"type":"web_search"}]}"
    ).expectEqual(r.seen[0]);
    try std.testing.expectEqualStrings("Zig.", r.text);
    try std.testing.expectEqual(@as(usize, 1), r.outcome.ok.results.len);
    try std.testing.expectEqualStrings("https://ziglang.org/", r.outcome.ok.results[0].title);
}

// xai-search.ts:178-223 buildInput folds recency, count (min 20) and domain
// filters into the prompt; 353-357 body is only model/input/tools with
// tools entries `{type}` (no filter fields, which risk a 400).
test "P23-models xai domain filters fold into prompt, tools carry only type" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try run(arena.allocator(), .{
        .id = "xai",
        .catalog = &xai_catalog,
        .grants = &.{.{ .provider = "xai", .auth = ok_auth }},
        .reply = "{\"output\":[],\"citations\":[\"https://ziglang.org/\"]}",
        .opts = .{ .num_results = 25, .recency = .month, .domains = &.{ "ziglang.org", "-spam.com", "ziglang.org", "docs.ziglang.org" } },
    });
    try std.testing.expectEqual(@as(usize, 1), r.seen.len);
    try std.testing.expectEqualStrings(
        "{\"model\":\"grok-4.3\",\"input\":\"Search the web and answer using only what the web results say. Cite your sources inline. Prefer sources from the past month. Prefer around 20 distinct sources. Only use sources from: ziglang.org, docs.ziglang.org. Do not use sources from: spam.com.\\n\\nzig lang\",\"tools\":[{\"type\":\"web_search\"}]}",
        r.seen[0].body,
    );
    const root = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), r.seen[0].body, .{});
    try std.testing.expectEqual(@as(usize, 3), root.object.count());
    const tools_list = root.object.get("tools").?.array.items;
    try std.testing.expect(tools_list.len >= 1);
    for (tools_list) |t| {
        try std.testing.expectEqual(@as(usize, 1), t.object.count());
        try std.testing.expect(t.object.get("type").? == .string);
    }
    try std.testing.expect(r.outcome == .ok);
}

test "P23-models xai env key fallback without models" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try run(arena.allocator(), .{ .id = "xai", .env = &.{.{ .key = "XAI_API_KEY", .value = "public-env-key" }}, .reply = "{\"output\":[],\"citations\":[\"https://ziglang.org/\"]}" });
    try std.testing.expectEqual(@as(usize, 1), r.seen.len);
    try std.testing.expect(std.mem.indexOf(u8, r.seen[0].headers, "Authorization: Bearer public-env-key") != null);
    try std.testing.expect(r.outcome == .ok);
}

test "P23-models xai no models no key is credential" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try run(arena.allocator(), .{ .id = "xai" });
    try std.testing.expectEqual(@as(usize, 0), r.seen.len);
    try std.testing.expectEqual(ws.Failure.Kind.credential, r.outcome.failed.kind);
    try std.testing.expect(std.mem.indexOf(u8, r.outcome.failed.message, "search failed") == null);
}

test "P23-models xai 403 spending limit is quota" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try run(arena.allocator(), .{ .id = "xai", .catalog = &xai_catalog, .grants = &.{.{ .provider = "xai", .auth = ok_auth }}, .status = 403, .reply = "spending limit reached" });
    try expectFailure(r, .quota, "xAI search failed (quota): xAI API error 403: spending limit reached");
}

test "P23-models xai 503 is transient and empty is invalid-response" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = try run(arena.allocator(), .{ .id = "xai", .catalog = &xai_catalog, .grants = &.{.{ .provider = "xai", .auth = ok_auth }}, .status = 503, .reply = "down" });
    try expectFailure(a, .transient, "xAI search failed (transient): xAI API error 503: down");
    const b = try run(arena.allocator(), .{ .id = "xai", .catalog = &xai_catalog, .grants = &.{.{ .provider = "xai", .auth = ok_auth }}, .reply = "{\"output\":[]}" });
    try expectFailure(b, .invalid_response, "xAI search failed (invalid-response): xAI web_search returned no answer or sources");
}

test "P23-models xai cancel is aborted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try run(arena.allocator(), .{ .id = "xai", .catalog = &xai_catalog, .grants = &.{.{ .provider = "xai", .auth = ok_auth }}, .canceled = true });
    try std.testing.expectEqual(@as(usize, 0), r.seen.len);
    try std.testing.expectEqual(ws.Failure.Kind.aborted, r.outcome.failed.kind);
}

// ---------------------------------------------------------------- mistral
// Pin: mistral-search.ts (267 lines). Plain API key provider: config
// `mistralApiKey` / env MISTRAL_API_KEY via credential-source.ts
// resolveCredential (env wins over a plain configured value, 191); the model
// `Access` is never consulted.

const mistral_reply =
    \\{"outputs":[{"type":"message.output","content":[{"type":"text","text":" Zig is fast. "},{"type":"tool_reference","url":"https://ziglang.org/learn","title":" Learn ","description":"d1"},{"type":"tool_reference","url":"https://ziglang.org/learn","title":"dup"},{"type":"tool_reference","url":"https://spam.com/x","title":"s"},{"type":"tool_reference","url":"ftp://ziglang.org/f"},{"type":"tool_reference","url":"https://docs.ziglang.org/a"},{"type":"tool_reference","url":"https://example.com/b"},{"type":"tool_reference","url":"https://ziglang.org/c"},{"type":"tool_reference","url":"https://ziglang.org/d"}]},{"type":"message.output","content":"Second."},{"type":"other","content":"ignored"}]}
;

// 8 URL, 10 60s, 11 default model, 12 default tool, 105-123 prompt,
// 226-238 headers/body, 140-180 parse (domain post-filter, dedup, cap,
// title fallback url, snippet description).
test "P23-models mistral request, prompt and parse" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try run(arena.allocator(), .{
        .id = "mistral",
        .grants = &.{.{ .provider = "mistral", .auth = .{ .ok = true, .api_key = "model-key-must-not-be-used" } }},
        .catalog = &.{.{ .provider = "mistral", .id = "mistral-large-latest", .api = "mistral-conversations" }},
        .env = &.{.{ .key = "MISTRAL_API_KEY", .value = key }},
        .reply = mistral_reply,
        .content_type = "application/json",
        .opts = .{ .num_results = 3, .recency = .week, .domains = &.{ "ziglang.org", "-spam.com", "ZigLang.org" } },
    });
    try std.testing.expectEqual(@as(usize, 0), r.asked.len);
    try std.testing.expectEqual(@as(usize, 1), r.seen.len);
    const s = r.seen[0];
    try std.testing.expectEqual(plugin.Http.Method.post, s.method);
    try std.testing.expectEqualStrings("https://api.mistral.ai/v1/conversations", s.url);
    try std.testing.expectEqual(@as(?u64, 60000), s.timeout_ms);
    try std.testing.expectEqual(@as(u8, 0), s.max_redirects);
    try std.testing.expectEqualStrings("Authorization: Bearer public-test-key\nContent-Type: application/json", s.headers);
    try std.testing.expectEqualStrings(
        "{\"inputs\":[{\"role\":\"user\",\"content\":\"Prefer sources from the past week. Prefer up to 3 distinct sources. Only use sources from: ziglang.org. Do not use sources from: spam.com.\\n\\nzig lang\"}],\"stream\":false,\"model\":\"mistral-small-latest\",\"tools\":[{\"type\":\"web_search\"}]}",
        s.body,
    );
    try std.testing.expect(r.outcome == .ok);
    const ok = r.outcome.ok;
    try std.testing.expectEqualStrings("mistral", ok.provider);
    try std.testing.expectEqualStrings("Zig is fast.\nSecond.", ok.answer);
    try std.testing.expectEqual(@as(usize, 3), ok.results.len);
    try std.testing.expectEqualStrings("Learn", ok.results[0].title);
    try std.testing.expectEqualStrings("https://ziglang.org/learn", ok.results[0].url);
    try std.testing.expectEqualStrings("d1", ok.results[0].snippet);
    try std.testing.expectEqualStrings("https://docs.ziglang.org/a", ok.results[1].title);
    try std.testing.expectEqualStrings("https://docs.ziglang.org/a", ok.results[1].url);
    try std.testing.expectEqualStrings("", ok.results[1].snippet);
    try std.testing.expectEqualStrings("https://ziglang.org/c", ok.results[2].url);
}

// 70-73 normalizeCount caps at 20; 119-120 prompt uses the capped count.
test "P23-models mistral count caps at 20 in prompt" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try run(arena.allocator(), .{ .id = "mistral", .env = &.{.{ .key = "MISTRAL_API_KEY", .value = key }}, .reply = mistral_reply, .opts = .{ .num_results = 25 } });
    try std.testing.expectEqual(@as(usize, 1), r.seen.len);
    try std.testing.expect(std.mem.indexOf(u8, r.seen[0].body, "\"content\":\"Prefer up to 20 distinct sources.\\n\\nzig lang\"") != null);
}

// 52-66 + 220-221: settings model trimmed, premium tool; config key used
// when env is absent.
test "P23-models mistral settings model, tool and configured key" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try run(arena.allocator(), .{
        .id = "mistral",
        .settings = "{\"mistralApiKey\":\"public-test-key\",\"mistralSearchModel\":\" mistral-large-latest \",\"mistralSearchTool\":\"web_search_premium\"}",
        .reply = mistral_reply,
    });
    try std.testing.expectEqual(@as(usize, 1), r.seen.len);
    try std.testing.expect(std.mem.indexOf(u8, r.seen[0].headers, "Authorization: Bearer public-test-key") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.seen[0].body, "\"model\":\"mistral-large-latest\",\"tools\":[{\"type\":\"web_search_premium\"}]}") != null);
}

// credential-source.ts 191: env value wins over a plain configured value;
// 183-189 `$NAME` reads that env var; 111-114 `$$x` escapes to `$x`.
test "P23-models mistral credential precedence" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = try run(arena.allocator(), .{ .id = "mistral", .settings = "{\"mistralApiKey\":\"public-test-key\"}", .env = &.{.{ .key = "MISTRAL_API_KEY", .value = "public-env-key" }}, .reply = mistral_reply });
    try std.testing.expectEqual(@as(usize, 1), a.seen.len);
    try std.testing.expect(std.mem.indexOf(u8, a.seen[0].headers, "Authorization: Bearer public-env-key") != null);
    const b = try run(arena.allocator(), .{ .id = "mistral", .settings = "{\"mistralApiKey\":\"$PZ_MISTRAL\"}", .env = &.{ .{ .key = "PZ_MISTRAL", .value = "public-env-key" }, .{ .key = "MISTRAL_API_KEY", .value = "other" } }, .reply = mistral_reply });
    try std.testing.expectEqual(@as(usize, 1), b.seen.len);
    try std.testing.expect(std.mem.indexOf(u8, b.seen[0].headers, "Authorization: Bearer public-env-key") != null);
    const c = try run(arena.allocator(), .{ .id = "mistral", .settings = "{\"mistralApiKey\":\"$$lit\"}", .env = &.{.{ .key = "MISTRAL_API_KEY", .value = "other" }}, .reply = mistral_reply });
    try std.testing.expectEqual(@as(usize, 1), c.seen.len);
    try std.testing.expect(std.mem.indexOf(u8, c.seen[0].headers, "Authorization: Bearer $lit") != null);
}

// 186-196 missing key message (classified credential: "key not found").
test "P23-models mistral without key is credential" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try run(arena.allocator(), .{ .id = "mistral", .grants = &.{.{ .provider = "mistral", .auth = ok_auth }}, .catalog = &.{.{ .provider = "mistral", .id = "m", .api = "mistral-conversations" }} });
    try std.testing.expectEqual(@as(usize, 0), r.seen.len);
    try std.testing.expectEqual(@as(usize, 0), r.asked.len);
    try expectFailure(r, .credential, "Mistral search failed (credential): Mistral API key not found. Either:\n  1. Create " ++ settings_json ++ " with { \"mistralApiKey\": \"your-key\" }\n  2. Set MISTRAL_API_KEY environment variable\nGet a key at https://console.mistral.ai/api-keys");
}

// 60-65: invalid tool setting fails before any send.
test "P23-models mistral invalid tool setting sends nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try run(arena.allocator(), .{ .id = "mistral", .settings = "{\"mistralSearchTool\":\"bing\"}", .env = &.{.{ .key = "MISTRAL_API_KEY", .value = key }} });
    try std.testing.expectEqual(@as(usize, 0), r.seen.len);
    try std.testing.expect(r.outcome == .failed);
    try std.testing.expectEqualStrings("mistralSearchTool in " ++ settings_json ++ " must be either web_search or web_search_premium", r.outcome.failed.message);
}

// gemini-search.ts classifyProviderError 337-368: "... must be either ..."
// matches no earlier regex and hits /must be an? / → kind "config". Expected
// RED until root adds Failure.Kind.config (compared by name, no enum ref).
test "P23-models mistral invalid tool setting is config kind" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try run(arena.allocator(), .{ .id = "mistral", .settings = "{\"mistralSearchTool\":\"bing\"}", .env = &.{.{ .key = "MISTRAL_API_KEY", .value = key }} });
    try std.testing.expect(r.outcome == .failed);
    try std.testing.expectEqualStrings("config", r.outcome.failed.kind.name());
}

// 241-244 status error redacted, sliced to 300.
test "P23-models mistral http 401 is auth with redacted body" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try run(arena.allocator(), .{ .id = "mistral", .env = &.{.{ .key = "MISTRAL_API_KEY", .value = key }}, .status = 401, .reply = "bad key public-test-key" });
    try expectFailure(r, .auth, "Mistral search failed (auth): Mistral API error 401: bad key [redacted]");
}

// 131-133 / 140-142 / 176-177 invalid responses.
test "P23-models mistral invalid responses" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const env: []const plugin.WindowsEnv.Entry = &.{.{ .key = "MISTRAL_API_KEY", .value = key }};
    const a = try run(arena.allocator(), .{ .id = "mistral", .env = env, .reply = "{\"outputs\":{}}" });
    try expectFailure(a, .invalid_response, "Mistral search failed (invalid-response): Mistral API returned invalid response: outputs must be an array");
    const b = try run(arena.allocator(), .{ .id = "mistral", .env = env, .reply = "{\"outputs\":[]}" });
    try expectFailure(b, .invalid_response, "Mistral search failed (invalid-response): Mistral API returned invalid response: no answer or sources");
    const c = try run(arena.allocator(), .{ .id = "mistral", .env = env, .reply = "[1]" });
    try expectFailure(c, .invalid_response, "Mistral search failed (invalid-response): Mistral API returned invalid response: expected an object envelope");
    const d = try run(arena.allocator(), .{ .id = "mistral", .env = env, .reply = "<html>" });
    try std.testing.expectEqual(ws.Failure.Kind.invalid_response, d.outcome.failed.kind);
    try std.testing.expect(std.mem.startsWith(u8, d.outcome.failed.message, "Mistral API returned invalid JSON: "));
}

// mistral-search.ts response.json() catch: `Mistral API returned invalid
// JSON: ${err.message}`. The SyntaxError texts come from the Node 22 oracle
// (`node -e 'JSON.parse(s)'`, V8): "<html>" and "" below. Classifier: the
// text contains "invalid json", so the kind is invalid-response.
test "P23-models mistral invalid json text is node-exact" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const env: []const plugin.WindowsEnv.Entry = &.{.{ .key = "MISTRAL_API_KEY", .value = key }};
    const a = try run(arena.allocator(), .{ .id = "mistral", .env = env, .reply = "<html>" });
    try expectFailure(a, .invalid_response, "Mistral search failed (invalid-response): Mistral API returned invalid JSON: Unexpected token '<', \"<html>\" is not valid JSON");
    const b = try run(arena.allocator(), .{ .id = "mistral", .env = env, .reply = "" });
    try expectFailure(b, .invalid_response, "Mistral search failed (invalid-response): Mistral API returned invalid JSON: Unexpected end of JSON input");
}

test "P23-models mistral cancel and transport abort are aborted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const env: []const plugin.WindowsEnv.Entry = &.{.{ .key = "MISTRAL_API_KEY", .value = key }};
    const c = try run(arena.allocator(), .{ .id = "mistral", .env = env, .canceled = true });
    try std.testing.expectEqual(@as(usize, 0), c.seen.len);
    try std.testing.expectEqual(ws.Failure.Kind.aborted, c.outcome.failed.kind);
    const t = try run(arena.allocator(), .{ .id = "mistral", .env = env, .fail = .aborted });
    try std.testing.expectEqual(ws.Failure.Kind.aborted, t.outcome.failed.kind);
}

// ---------------------------------------------------------------- gemini
// Pin: gemini-search.ts 831-880 searchWithGeminiApi + gemini-api.ts.
// Key: config `geminiApiKey` / env GEMINI_API_KEY (env wins); header
// `x-goog-api-key`; host GOOGLE_GEMINI_BASE_URL ?? geminiBaseUrl ?? default;
// model settings `searchModel` ?? gemini-3.6-flash; 120s; raw query, no
// option folding.
// SCOPE: these tests cover ONLY the Gemini API leg; this is NOT Gemini
// completion. PENDING (required, separate sequential helpers, not here):
//   - ADC leg (geminiAuth "adc", Google Cloud project/location) — PDF lane helper.
//   - Gemini Web cookie/account leg — nativeP20 helper-only.
//   - grounding-api-redirect HEAD resolution (958-962) — needs root's
//     shared plugin.Http HEAD seam; redirect tests come with it.
// The "unavailable" tests below assume ADC/Web are absent (no config), which
// matches the pin's null path when those legs are not configured.

const gemini_reply =
    \\{"candidates":[{"content":{"parts":[{"text":"Zig is fast."},{"thought":true},{"text":"More."}]},"groundingMetadata":{"groundingChunks":[{"web":{"uri":"https://ziglang.org/","title":"ziglang.org"}},{"retrievedContext":{}},{"web":{"uri":"https://docs.ziglang.org/a"}},{"web":{"title":"no uri"}}]}}]}
;

test "P23-models gemini request and parse" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try run(arena.allocator(), .{
        .id = "gemini",
        .grants = &.{.{ .provider = "google", .auth = .{ .ok = true, .api_key = "model-key-must-not-be-used" } }},
        .catalog = &.{.{ .provider = "google", .id = "gemini-2.5-pro", .api = "google-generative-ai" }},
        .env = &.{.{ .key = "GEMINI_API_KEY", .value = key }},
        .reply = gemini_reply,
        .content_type = "application/json",
        .opts = .{ .num_results = 3, .recency = .week, .domains = &.{"ziglang.org"} },
    });
    try std.testing.expectEqual(@as(usize, 0), r.asked.len);
    try std.testing.expectEqual(@as(usize, 1), r.seen.len);
    const s = r.seen[0];
    try std.testing.expectEqual(plugin.Http.Method.post, s.method);
    try std.testing.expectEqualStrings("https://generativelanguage.googleapis.com/v1beta/models/gemini-3.6-flash:generateContent", s.url);
    try std.testing.expectEqual(@as(?u64, 120000), s.timeout_ms);
    try std.testing.expectEqual(@as(u8, 0), s.max_redirects);
    try std.testing.expect(std.mem.indexOf(u8, s.headers, "Content-Type: application/json") != null);
    try std.testing.expect(std.mem.indexOf(u8, s.headers, "x-goog-api-key: public-test-key") != null);
    try std.testing.expect(std.mem.indexOf(u8, s.headers, "uthorization") == null);
    try std.testing.expect(std.mem.indexOf(u8, s.url, "key=") == null);
    try std.testing.expectEqualStrings("{\"contents\":[{\"role\":\"user\",\"parts\":[{\"text\":\"zig lang\"}]}],\"tools\":[{\"google_search\":{}}]}", s.body);
    try std.testing.expect(r.outcome == .ok);
    const ok = r.outcome.ok;
    try std.testing.expectEqualStrings("gemini", ok.provider);
    try std.testing.expectEqualStrings("Zig is fast.\nMore.", ok.answer);
    // 946-965: every web chunk with a uri, no count cap, no domain filter.
    try std.testing.expectEqual(@as(usize, 2), ok.results.len);
    try std.testing.expectEqualStrings("ziglang.org", ok.results[0].title);
    try std.testing.expectEqualStrings("https://ziglang.org/", ok.results[0].url);
    try std.testing.expectEqualStrings("", ok.results[0].snippet);
    try std.testing.expectEqualStrings("", ok.results[1].title);
    try std.testing.expectEqualStrings("https://docs.ziglang.org/a", ok.results[1].url);
}

// gemini-search.ts 212-216 searchModel trimmed; gemini-api.ts 74-80 host
// precedence env > config, trailing slashes stripped; 65-71 key env > config.
test "P23-models gemini settings precedence" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = try run(arena.allocator(), .{
        .id = "gemini",
        .settings = "{\"geminiApiKey\":\"public-test-key\",\"searchModel\":\" gemini-pro-x \",\"geminiBaseUrl\":\"https://gl.example/\"}",
        .reply = gemini_reply,
    });
    try std.testing.expectEqual(@as(usize, 1), a.seen.len);
    try std.testing.expectEqualStrings("https://gl.example/v1beta/models/gemini-pro-x:generateContent", a.seen[0].url);
    try std.testing.expect(std.mem.indexOf(u8, a.seen[0].headers, "x-goog-api-key: public-test-key") != null);
    const b = try run(arena.allocator(), .{
        .id = "gemini",
        .settings = "{\"geminiApiKey\":\"public-test-key\",\"geminiBaseUrl\":\"https://gl.example\"}",
        .env = &.{ .{ .key = "GEMINI_API_KEY", .value = "public-env-key" }, .{ .key = "GOOGLE_GEMINI_BASE_URL", .value = "https://env.example//" } },
        .reply = gemini_reply,
    });
    try std.testing.expectEqual(@as(usize, 1), b.seen.len);
    try std.testing.expectEqualStrings("https://env.example/v1beta/models/gemini-3.6-flash:generateContent", b.seen[0].url);
    try std.testing.expect(std.mem.indexOf(u8, b.seen[0].headers, "x-goog-api-key: public-env-key") != null);
}

// gemini-api.ts 61-63 + 120-123: Cloudflare gateway host sends only
// cf-aig-authorization (CLOUDFLARE_API_KEY), never x-goog-api-key.
test "P23-models gemini cloudflare gateway auth" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try run(arena.allocator(), .{
        .id = "gemini",
        .env = &.{ .{ .key = "GOOGLE_GEMINI_BASE_URL", .value = "https://gateway.ai.cloudflare.com/v1/acct/gw/google-ai-studio" }, .{ .key = "CLOUDFLARE_API_KEY", .value = "public-env-key" }, .{ .key = "GEMINI_API_KEY", .value = key } },
        .reply = gemini_reply,
    });
    try std.testing.expectEqual(@as(usize, 1), r.seen.len);
    try std.testing.expectEqualStrings("https://gateway.ai.cloudflare.com/v1/acct/gw/google-ai-studio/v1beta/models/gemini-3.6-flash:generateContent", r.seen[0].url);
    try std.testing.expect(std.mem.indexOf(u8, r.seen[0].headers, "cf-aig-authorization: Bearer public-env-key") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.seen[0].headers, "x-goog-api-key") == null);
}

// gemini-api.ts 99-106 + 120-123 + 161-168: gateway host with a Gemini key
// but no Cloudflare source. resolveCredential("Cloudflare") yields null (no
// source, no throw), needsAuth is true via the key, the gateway origin is
// getApiHost so it is allowed, and buildAuthHeaders on the gateway returns
// {}: the request goes out with neither auth header.
test "P23-models gemini cloudflare gateway without cloudflare key sends no auth" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try run(arena.allocator(), .{
        .id = "gemini",
        .env = &.{ .{ .key = "GOOGLE_GEMINI_BASE_URL", .value = "https://gateway.ai.cloudflare.com/v1/acct/gw/google-ai-studio" }, .{ .key = "GEMINI_API_KEY", .value = key } },
        .reply = gemini_reply,
    });
    try std.testing.expectEqual(@as(usize, 1), r.seen.len);
    try std.testing.expect(std.mem.indexOf(u8, r.seen[0].headers, "x-goog-api-key") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.seen[0].headers, "cf-aig-authorization") == null);
    try std.testing.expect(r.outcome == .ok);
}

// gemini-api.ts 112-117 isGatewayConfigured false and no Gemini key: the API
// leg returns null before any request (836-837), so the unavailable error.
test "P23-models gemini cloudflare gateway without any key is unavailable" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try run(arena.allocator(), .{
        .id = "gemini",
        .env = &.{.{ .key = "GOOGLE_GEMINI_BASE_URL", .value = "https://gateway.ai.cloudflare.com/v1/acct/gw/google-ai-studio" }},
    });
    try std.testing.expectEqual(@as(usize, 0), r.seen.len);
    try std.testing.expectEqual(ws.Failure.Kind.unknown, r.outcome.failed.kind);
    try std.testing.expectEqualStrings(gemini_unavailable, r.outcome.failed.message);
}

// gemini-search.ts 479-506 providerLabel: "gemini" has no explicit branch,
// so the fallback `charAt(0).toUpperCase() + slice(1)` gives "Gemini";
// "mistral" is explicit. Pins ws.label (root-owned) to the source.
test "P23-models gemini and mistral labels follow providerLabel" {
    try std.testing.expectEqualStrings("Gemini", ws.label("gemini"));
    try std.testing.expectEqualStrings("Mistral", ws.label("mistral"));
}

// ---------------------------------------------------------------- ADC
// public-source-0.33.0 gemini-adc.ts 271-281 isGeminiAdcAvailable +
// gemini-api.ts 81-88 getVersionedApiBase + 153-176 fetchGeminiApi.
// Fixtures are owned temp files; each test uses distinct ADC bytes because the
// reused web_access_pdf_adc token cache is keyed by file content.
// EXPECTED RED until the ADC leg is ported (search builds pdf_config.Config).

const AdcFixture = struct {
    tmp: std.testing.TmpDir,
    path: []const u8,
    fn init(arena: std.mem.Allocator, contents: []const u8) !AdcFixture {
        const tmp = std.testing.tmpDir(.{});
        try iog.writeFile(tmp.dir, "adc.json", contents);
        const root = try iog.realpathAlloc(arena, tmp.dir, ".");
        return .{ .tmp = tmp, .path = try std.fs.path.join(arena, &.{ root, "adc.json" }) };
    }
    fn deinit(self: *AdcFixture) void {
        self.tmp.cleanup();
    }
};

const adc_settings = "{\"geminiAuth\":\" ADC \",\"geminiProject\":\"public proj\",\"geminiLocation\":\"us-central1\"}";
const token_ok = "{\"access_token\":\"public-adc-token\",\"expires_in\":3600}";

test "P23-models gemini adc refresh token routes to vertex with bearer" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fx = try AdcFixture.init(a, "{\"type\":\"authorized_user\",\"client_id\":\"public-cid-1\",\"client_secret\":\"public-sec\",\"refresh_token\":\"public-rt\"}");
    defer fx.deinit();
    const r = try run(a, .{
        .id = "gemini",
        .settings = adc_settings,
        .env = &.{.{ .key = "GOOGLE_APPLICATION_CREDENTIALS", .value = fx.path }},
        .token_reply = token_ok,
        .reply = gemini_reply,
    });
    try std.testing.expectEqual(@as(usize, 2), r.seen.len);
    try std.testing.expectEqualStrings("https://oauth2.googleapis.com/token", r.seen[0].url);
    try std.testing.expect(std.mem.indexOf(u8, r.seen[0].body, "grant_type=refresh_token") != null);
    // encodeURIComponent("public proj") = public%20proj
    try std.testing.expectEqualStrings("https://aiplatform.googleapis.com/v1/projects/public%20proj/locations/us-central1/publishers/google/models/gemini-3.6-flash:generateContent", r.seen[1].url);
    try std.testing.expect(std.mem.indexOf(u8, r.seen[1].headers, "Authorization: Bearer public-adc-token") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.seen[1].headers, "x-goog-api-key") == null);
    try std.testing.expect(r.outcome == .ok);
}

// 274: a Gemini key source wins over ADC; no token exchange.
test "P23-models gemini adc loses to key source" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fx = try AdcFixture.init(a, "{\"type\":\"authorized_user\",\"client_id\":\"public-cid-2\",\"client_secret\":\"s\",\"refresh_token\":\"r\"}");
    defer fx.deinit();
    const r = try run(a, .{
        .id = "gemini",
        .settings = adc_settings,
        .env = &.{ .{ .key = "GOOGLE_APPLICATION_CREDENTIALS", .value = fx.path }, .{ .key = "GEMINI_API_KEY", .value = key } },
        .token_reply = token_ok,
        .reply = gemini_reply,
    });
    try std.testing.expectEqual(@as(usize, 1), r.seen.len);
    try std.testing.expectEqualStrings("https://generativelanguage.googleapis.com/v1beta/models/gemini-3.6-flash:generateContent", r.seen[0].url);
    try std.testing.expect(std.mem.indexOf(u8, r.seen[0].headers, "x-goog-api-key: public-test-key") != null);
}

// 277: an explicit base URL wins over ADC; with no key it is unavailable.
test "P23-models gemini adc loses to explicit base url" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fx = try AdcFixture.init(a, "{\"type\":\"authorized_user\",\"client_id\":\"public-cid-3\",\"client_secret\":\"s\",\"refresh_token\":\"r\"}");
    defer fx.deinit();
    const r = try run(a, .{
        .id = "gemini",
        .settings = adc_settings,
        .env = &.{ .{ .key = "GOOGLE_APPLICATION_CREDENTIALS", .value = fx.path }, .{ .key = "GOOGLE_GEMINI_BASE_URL", .value = "https://relay.example" } },
        .token_reply = token_ok,
    });
    try std.testing.expectEqual(@as(usize, 0), r.seen.len);
    try std.testing.expectEqualStrings(gemini_unavailable, r.outcome.failed.message);
}

// 278-279: missing location or missing file disables ADC.
test "P23-models gemini adc needs location and existing file" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fx = try AdcFixture.init(a, "{\"type\":\"authorized_user\",\"client_id\":\"public-cid-4\",\"client_secret\":\"s\",\"refresh_token\":\"r\"}");
    defer fx.deinit();
    const no_loc = try run(a, .{
        .id = "gemini",
        .settings = "{\"geminiAuth\":\"adc\",\"geminiProject\":\"p\"}",
        .env = &.{.{ .key = "GOOGLE_APPLICATION_CREDENTIALS", .value = fx.path }},
        .token_reply = token_ok,
    });
    try std.testing.expectEqual(@as(usize, 0), no_loc.seen.len);
    try std.testing.expectEqualStrings(gemini_unavailable, no_loc.outcome.failed.message);
    const no_file = try run(a, .{
        .id = "gemini",
        .settings = adc_settings,
        .env = &.{.{ .key = "GOOGLE_APPLICATION_CREDENTIALS", .value = "/nonexistent-pz-test/adc.json" }},
        .token_reply = token_ok,
    });
    try std.testing.expectEqual(@as(usize, 0), no_file.seen.len);
    try std.testing.expectEqualStrings(gemini_unavailable, no_file.outcome.failed.message);
}

// adc.ts 186-191: 400 from the token endpoint is CredentialResolutionError
// "Gemini ADC credential resolution failed: oauth-credential-rejected"; no
// Vertex request follows. The kind (via search classifier) is pinned by
// root at actual RED; here only the text and the request count.
test "P23-models gemini adc token rejection stops before vertex" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fx = try AdcFixture.init(a, "{\"type\":\"authorized_user\",\"client_id\":\"public-cid-5\",\"client_secret\":\"s\",\"refresh_token\":\"r\"}");
    defer fx.deinit();
    const r = try run(a, .{
        .id = "gemini",
        .settings = adc_settings,
        .env = &.{.{ .key = "GOOGLE_APPLICATION_CREDENTIALS", .value = fx.path }},
        .token_reply = "{\"error\":\"invalid_grant\"}",
        .token_status = 400,
    });
    try std.testing.expectEqual(@as(usize, 1), r.seen.len);
    try std.testing.expect(r.outcome == .failed);
    try std.testing.expect(std.mem.indexOf(u8, r.outcome.failed.message, "Gemini ADC credential resolution failed: OAuth token exchange rejected the credentials") != null);
}

// gemini-api.ts 125-129: Vertex error bodies redact key, then CF key, then
// the ADC token.
test "P23-models gemini adc vertex error body redacts token" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fx = try AdcFixture.init(a, "{\"type\":\"authorized_user\",\"client_id\":\"public-cid-6\",\"client_secret\":\"s\",\"refresh_token\":\"r\"}");
    defer fx.deinit();
    const r = try run(a, .{
        .id = "gemini",
        .settings = adc_settings,
        .env = &.{.{ .key = "GOOGLE_APPLICATION_CREDENTIALS", .value = fx.path }},
        .token_reply = token_ok,
        .status = 500,
        .reply = "echo public-adc-token",
    });
    try std.testing.expect(r.outcome == .failed);
    try std.testing.expect(std.mem.indexOf(u8, r.outcome.failed.message, "public-adc-token") == null);
}

// ---------------------------------------------------------------- availability
// gemini-api.ts 204-206 isGeminiApiAvailable = adc || key source || gateway
// configured (gateway host AND Cloudflare source). API-only stub in
// production (`models.geminiApiAvailable`); EXPECTED RED until implemented.

fn available(arena: std.mem.Allocator, env_in: []const plugin.WindowsEnv.Entry, settings: ?[]const u8) !bool {
    var entries: std.ArrayList(plugin.WindowsEnv.Entry) = .empty;
    try entries.append(arena, .{ .key = "PI_CODING_AGENT_DIR", .value = "/nonexistent-pz-test" });
    try entries.appendSlice(arena, env_in);
    var env: plugin.WindowsEnv = .{ .entries = entries.items };
    const ctx: plugin.Ctx = .{ .alloc = arena, .env = env.env() };
    var config: ws.Config = .{};
    if (settings) |json| {
        const root = try arena.create(std.json.Value);
        root.* = try std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{});
        config.settings = root;
    }
    return models.geminiApiAvailable(&ctx, &config);
}

test "P23-models gemini api availability guards" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const gw = "https://gateway.ai.cloudflare.com/v1/acct/gw/google-ai-studio";
    try std.testing.expect(!try available(a, &.{}, null));
    try std.testing.expect(try available(a, &.{.{ .key = "GEMINI_API_KEY", .value = key }}, null));
    try std.testing.expect(try available(a, &.{}, "{\"geminiApiKey\":\"public-test-key\"}"));
    // whitespace-only key is no source
    try std.testing.expect(!try available(a, &.{.{ .key = "GEMINI_API_KEY", .value = "  " }}, null));
    // gateway needs both the gateway host and a Cloudflare source
    try std.testing.expect(!try available(a, &.{.{ .key = "GOOGLE_GEMINI_BASE_URL", .value = gw }}, null));
    try std.testing.expect(!try available(a, &.{.{ .key = "CLOUDFLARE_API_KEY", .value = "public-cf" }}, null));
    try std.testing.expect(try available(a, &.{ .{ .key = "GOOGLE_GEMINI_BASE_URL", .value = gw }, .{ .key = "CLOUDFLARE_API_KEY", .value = "public-cf" } }, null));
    try std.testing.expect(try available(a, &.{.{ .key = "GOOGLE_GEMINI_BASE_URL", .value = gw }}, "{\"cloudflareApiKey\":\"public-cf\"}"));
    // ADC alone
    var fx = try AdcFixture.init(a, "{\"type\":\"authorized_user\",\"client_id\":\"public-cid-7\",\"client_secret\":\"s\",\"refresh_token\":\"r\"}");
    defer fx.deinit();
    try std.testing.expect(try available(a, &.{.{ .key = "GOOGLE_APPLICATION_CREDENTIALS", .value = fx.path }}, adc_settings));
    try std.testing.expect(!try available(a, &.{.{ .key = "GOOGLE_APPLICATION_CREDENTIALS", .value = fx.path }}, "{\"geminiAuth\":\"key\",\"geminiProject\":\"p\",\"geminiLocation\":\"l\"}"));
}

/// `models.available` with the same environment/settings shape: R-01 delegates
/// the search gate to each backend module, so this is `auto`/`all`'s rule for the
/// five model-credential ids.
fn providerAvailable(arena: std.mem.Allocator, env_in: []const plugin.WindowsEnv.Entry, settings: ?[]const u8, id: []const u8) !bool {
    var entries: std.ArrayList(plugin.WindowsEnv.Entry) = .empty;
    try entries.append(arena, .{ .key = "PI_CODING_AGENT_DIR", .value = "/nonexistent-pz-test" });
    try entries.appendSlice(arena, env_in);
    var env: plugin.WindowsEnv = .{ .entries = entries.items };
    const ctx: plugin.Ctx = .{ .alloc = arena, .env = env.env() };
    var config: ws.Config = .{};
    if (settings) |json| {
        const root = try arena.create(std.json.Value);
        root.* = try std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{});
        config.settings = root;
    }
    return models.available(&ctx, &config, id);
}

// gemini-search.ts:431-469 `isResolvedProviderAvailable`: openai comes from the
// run's model catalog or `OPENAI_API_KEY`, kimi and xai from the catalog,
// mistral from `hasCredentialSource(mistralApiKey, MISTRAL_API_KEY)` and gemini
// from `isGeminiApiAvailable()`. No transport, no model catalog and no settings
// means none of them is available; an id no module claims is never available.
test "P23-models available delegates each id to its is<X>Available" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "openai", "kimi", "xai", "mistral", "gemini" }) |id| {
        try std.testing.expect(!try providerAvailable(a, &.{}, null, id));
    }
    // The catalog is absent, so `OPENAI_API_KEY` is the fallback source.
    try std.testing.expect(try providerAvailable(a, &.{.{ .key = "OPENAI_API_KEY", .value = "public-test-key" }}, null, "openai"));
    try std.testing.expect(!try providerAvailable(a, &.{.{ .key = "OPENAI_API_KEY", .value = "  " }}, null, "openai"));
    // A credential source, in the environment or in web-search.json.
    try std.testing.expect(try providerAvailable(a, &.{.{ .key = "MISTRAL_API_KEY", .value = "public-test-key" }}, null, "mistral"));
    try std.testing.expect(try providerAvailable(a, &.{}, "{\"mistralApiKey\":\"public-test-key\"}", "mistral"));
    try std.testing.expect(!try providerAvailable(a, &.{.{ .key = "MISTRAL_API_KEY", .value = " " }}, "{\"mistralApiKey\":42}", "mistral"));
    // Another id never becomes available here.
    try std.testing.expect(!try providerAvailable(a, &.{.{ .key = "MISTRAL_API_KEY", .value = "public-test-key" }}, null, "brave"));
    try std.testing.expect(!try providerAvailable(a, &.{}, null, "no-such-provider"));
}
const gemini_unavailable = "Gemini search unavailable. Either:\n  1. Configure geminiApiKey in " ++ settings_json ++ " or set GEMINI_API_KEY\n  2. Set GOOGLE_GEMINI_BASE_URL + CLOUDFLARE_API_KEY for Cloudflare AI Gateway routing\n  3. Set geminiAuth to \"adc\" in web-search.json with a Google Cloud ADC + project/location\n  4. Sign into gemini.google.com in a supported Chromium-based browser";

// 836-837 no key, no gateway: API leg null, nothing sent; 415-423 message
// (classifier matches nothing: unknown).
test "P23-models gemini without key is unavailable" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try run(arena.allocator(), .{ .id = "gemini", .grants = &.{.{ .provider = "google", .auth = ok_auth }}, .catalog = &.{.{ .provider = "google", .id = "g", .api = "google-generative-ai" }} });
    try std.testing.expectEqual(@as(usize, 0), r.seen.len);
    try std.testing.expectEqual(@as(usize, 0), r.asked.len);
    try std.testing.expectEqual(ws.Failure.Kind.unknown, r.outcome.failed.kind);
    try std.testing.expectEqualStrings(gemini_unavailable, r.outcome.failed.message);
}

// 869: empty answer and no results is null, so the same unavailable error.
test "P23-models gemini empty response is unavailable" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try run(arena.allocator(), .{ .id = "gemini", .env = &.{.{ .key = "GEMINI_API_KEY", .value = key }}, .reply = "{\"candidates\":[]}" });
    try std.testing.expectEqual(@as(usize, 1), r.seen.len);
    try std.testing.expectEqual(ws.Failure.Kind.unknown, r.outcome.failed.kind);
    try std.testing.expectEqualStrings(gemini_unavailable, r.outcome.failed.message);
}

// 855-858 redacted status error, wrapped by searchWithGemini 302-327
// strict errors; classifier reads "error 403" as auth.
test "P23-models gemini http 403 is auth, wrapped and redacted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try run(arena.allocator(), .{ .id = "gemini", .env = &.{.{ .key = "GEMINI_API_KEY", .value = key }}, .status = 403, .reply = "bad key public-test-key" });
    try std.testing.expectEqual(ws.Failure.Kind.auth, r.outcome.failed.kind);
    try std.testing.expectEqualStrings("Gemini search failed:\n  - Gemini API: Gemini API error 403: bad key [redacted]", r.outcome.failed.message);
}

test "P23-models gemini 503 is transient" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try run(arena.allocator(), .{ .id = "gemini", .env = &.{.{ .key = "GEMINI_API_KEY", .value = key }}, .status = 503, .reply = "busy" });
    try std.testing.expectEqual(ws.Failure.Kind.transient, r.outcome.failed.kind);
    try std.testing.expectEqualStrings("Gemini search failed:\n  - Gemini API: Gemini API error 503: busy", r.outcome.failed.message);
}

// gemini-api res.json() is not caught: the raw V8 SyntaxError (Node 22
// oracle text) is wrapped by searchWithGemini strict errors. Classifier
// 337-368: "is not valid json" matches no regex ("invalid json" is not a
// substring), so the kind is unknown.
test "P23-models gemini invalid json text is node-exact" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const env: []const plugin.WindowsEnv.Entry = &.{.{ .key = "GEMINI_API_KEY", .value = key }};
    const a = try run(arena.allocator(), .{ .id = "gemini", .env = env, .reply = "<html>" });
    try std.testing.expectEqual(ws.Failure.Kind.unknown, a.outcome.failed.kind);
    try std.testing.expectEqualStrings("Gemini search failed:\n  - Gemini API: Unexpected token '<', \"<html>\" is not valid JSON", a.outcome.failed.message);
    const b = try run(arena.allocator(), .{ .id = "gemini", .env = env, .reply = "" });
    try std.testing.expectEqual(ws.Failure.Kind.unknown, b.outcome.failed.kind);
    try std.testing.expectEqualStrings("Gemini search failed:\n  - Gemini API: Unexpected end of JSON input", b.outcome.failed.message);
}

// 302-303 / 321-322: aborts are rethrown, never wrapped.
test "P23-models gemini cancel and transport abort are aborted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const env: []const plugin.WindowsEnv.Entry = &.{.{ .key = "GEMINI_API_KEY", .value = key }};
    const c = try run(arena.allocator(), .{ .id = "gemini", .env = env, .canceled = true });
    try std.testing.expectEqual(@as(usize, 0), c.seen.len);
    try std.testing.expectEqual(ws.Failure.Kind.aborted, c.outcome.failed.kind);
    const t = try run(arena.allocator(), .{ .id = "gemini", .env = env, .fail = .aborted });
    try std.testing.expectEqual(ws.Failure.Kind.aborted, t.outcome.failed.kind);
    try std.testing.expect(std.mem.indexOf(u8, t.outcome.failed.message, "Gemini search failed:") == null);
}

// ---------------------------------------------------------------- OOM

// Every allocation failure in ctx.alloc surfaces as error.OutOfMemory, and
// some budget eventually succeeds.
test "P23-models mistral and gemini propagate OutOfMemory" {
    const cases = [_]Case{
        .{ .id = "mistral", .env = &.{.{ .key = "MISTRAL_API_KEY", .value = key }}, .reply = mistral_reply, .opts = .{ .num_results = 3, .domains = &.{"ziglang.org"} } },
        .{ .id = "gemini", .env = &.{.{ .key = "GEMINI_API_KEY", .value = key }}, .reply = gemini_reply },
    };
    for (cases) |case| {
        var index: usize = 0;
        while (index < 500) : (index += 1) {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = index });
            var fake: FakeHttp = .{ .reply = case.reply, .arena = a };
            var fm: FakeModels = .{ .arena = a };
            const access = fm.access(&.{});
            var entries: std.ArrayList(plugin.WindowsEnv.Entry) = .empty;
            try entries.append(a, .{ .key = "PI_CODING_AGENT_DIR", .value = "/nonexistent-pz-test" });
            try entries.appendSlice(a, case.env);
            var env: plugin.WindowsEnv = .{ .entries = entries.items };
            const ctx: plugin.Ctx = .{ .alloc = failing.allocator(), .env = env.env(), .http = &fake.http, .models = &access, .cancel = null };
            const config: ws.Config = .{};
            if (models.search(&ctx, &config, case.id, "zig lang", case.opts)) |outcome| {
                try std.testing.expect(outcome == .ok);
                break;
            } else |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
            }
        } else return error.TestUnexpectedResult;
    }
}
