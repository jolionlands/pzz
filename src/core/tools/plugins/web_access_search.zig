//! The search backends of the owner's `pi-web-access` 0.33.0 package (row P23).
//!
//! `gemini-search.ts` is the package's router: it names 33 providers in
//! `RESOLVED_SEARCH_PROVIDERS` (`tools/pwa/gemini-search.ts:48`), decides which
//! ones the run may use, and calls their modules. This file is that router and
//! the backends pz implements natively over pz's own HTTP transport
//! (`plugin.Http`, served in a run by `src/app/plugin_http.zig`).
//!
//! Implemented (each a plain HTTP call: no browser, no OAuth, no binary):
//!
//! | provider | endpoint (package default) | auth |
//! |---|---|---|
//! | `brave` | `GET https://api.search.brave.com/res/v1/web/search` | `X-Subscription-Token: <BRAVE_API_KEY>` |
//! | `exa` | `POST https://api.exa.ai/search` | `x-api-key: <EXA_API_KEY>` |
//! | `tavily` | `POST https://api.tavily.com/search` | `Authorization: Bearer <TAVILY_API_KEY>` |
//! | `perplexity` | `POST https://api.perplexity.ai/chat/completions` | `Authorization: Bearer <PERPLEXITY_API_KEY>` |
//! | `firecrawl` | `POST <FIRECRAWL_BASE_URL>/v2/search` | `Authorization: Bearer <FIRECRAWL_API_KEY>` |
//! | `jina` | `GET https://s.jina.ai/<query>` | `Authorization: Bearer <JINA_API_KEY>` |
//! | `searxng` | `GET <SEARXNG_BASE_URL>/search` | none |
//! | `serper` | `POST https://google.serper.dev/search` | `X-API-KEY: <SERPER_API_KEY>` |
//! | `serpapi` | `GET https://serpapi.com/search.json` | `api_key=<SERPAPI_KEY>` |
//! | `you` | `POST https://ydc-index.io/v1/search` | `X-API-Key: <YDC_API_KEY>` |
//! | `kagi` | `POST https://kagi.com/api/v1/search` | `Authorization: Bearer <KAGI_API_KEY>` |
//! | `ollama` | `POST https://ollama.com/api/web_search` | `Authorization: Bearer <OLLAMA_API_KEY>` |
//!
//! Every other id of `RESOLVED_SEARCH_PROVIDERS` has a backend in one of the
//! sibling modules (`web_access_search_http.zig`, `web_access_search_routes.zig`,
//! `web_access_search_models.zig`), and which of them a run may use is each
//! module's own `is<X>Available()` (`available` below delegates to it, R-01).
//! `docs/parity/2026-11-04-p23-web-access.md` records what still differs from
//! the package (Gemini Web cookies, media frames, `includeContent`'s fetch).
//!
//! The package also reads `<config dir>/web-search.json` before the environment
//! (`utils.ts:12-40`). pz resolves the same path for the texts that name it and
//! reads the `<id>ApiKey` values from the parsed document the run hands in as
//! `Config.settings` (`web_access_search_config_test.zig`).
const std = @import("std");
const plugin = @import("../plugin.zig");
const activity = @import("web_access_activity.zig");
const search_http = @import("web_access_search_http.zig");
const search_routes = @import("web_access_search_routes.zig");
const search_models = @import("web_access_search_models.zig");
const credential_source = @import("web_access_credential.zig");


const Allocator = std.mem.Allocator;
const Value = std.json.Value;

/// `RESOLVED_SEARCH_PROVIDERS` (`gemini-search.ts:48`), in the package's order.
pub const ids = [_][]const u8{
    "openai",     "brave",      "parallel",        "parallel-mcp", "tinyfish", "search1api", "searchinfinity",
    "querit",     "tavily",     "you",             "firecrawl",    "jina",     "searxng",    "duckduckgo",
    "perplexity", "gemini",     "kimi",            "exa",          "serpdive", "kagi",       "ollama",
    "anysearch",  "xai",        "mistral",         "brightdata",   "serpbase", "serpapi",    "serper",
    "serply",     "valyu",      "bocha",           "xcrawl",       "baizhi",
};

/// The providers the package's `all` selection fans out to
/// (`ALL_SEARCH_PROVIDERS`, `gemini-search.ts:115`).
pub const all_eligible = [_][]const u8{
    "searxng", "openai", "exa",      "brave",     "parallel", "tinyfish", "search1api", "searchinfinity",
    "querit",  "tavily", "firecrawl", "jina",      "serpdive", "kagi",     "ollama",     "perplexity",
    "gemini",  "bocha",
};

pub fn indexOf(name: []const u8) ?usize {
    for (ids, 0..) |id, i| if (std.mem.eql(u8, id, name)) return i;
    return null;
}

/// `providerLabel` (`gemini-search.ts:479-509`): the display name the package
/// writes into its descriptions, its errors and its result headers.
pub fn label(id: []const u8) []const u8 {
    const known = [_]struct { id: []const u8, label: []const u8 }{
        .{ .id = "brave", .label = "Brave" },
        .{ .id = "exa", .label = "Exa" },
        .{ .id = "tavily", .label = "Tavily" },
        .{ .id = "parallel", .label = "Parallel" },
        .{ .id = "gemini", .label = "Gemini" },
        .{ .id = "jina", .label = "Jina" },
        .{ .id = "openai", .label = "OpenAI" },
        .{ .id = "parallel-mcp", .label = "Parallel MCP" },
        .{ .id = "tinyfish", .label = "TinyFish" },
        .{ .id = "search1api", .label = "Search1API" },
        .{ .id = "searchinfinity", .label = "Searchinfinity" },
        .{ .id = "querit", .label = "Querit" },
        .{ .id = "firecrawl", .label = "Firecrawl" },
        .{ .id = "serpdive", .label = "SERPdive" },
        .{ .id = "searxng", .label = "SearXNG" },
        .{ .id = "duckduckgo", .label = "DuckDuckGo" },
        .{ .id = "kagi", .label = "Kagi" },
        .{ .id = "bocha", .label = "Bocha" },
        .{ .id = "xcrawl", .label = "XCrawl" },
        .{ .id = "kimi", .label = "Kimi" },
        .{ .id = "ollama", .label = "Ollama" },
        .{ .id = "xai", .label = "xAI" },
        .{ .id = "mistral", .label = "Mistral" },
        .{ .id = "brightdata", .label = "Bright Data" },
        .{ .id = "serpbase", .label = "SerpBase" },
        .{ .id = "serpapi", .label = "SerpApi" },
        .{ .id = "serper", .label = "Serper" },
        .{ .id = "serply", .label = "Serply" },
        .{ .id = "you", .label = "You.com" },
        .{ .id = "baizhi", .label = "Baizhi" },
        .{ .id = "valyu", .label = "Valyu" },
        .{ .id = "anysearch", .label = "Anysearch" },
        .{ .id = "perplexity", .label = "Perplexity" },
    };
    for (known) |entry| if (std.mem.eql(u8, entry.id, id)) return entry.label;
    // `providerLabel`'s fallback: `charAt(0).toUpperCase() + slice(1)` over the
    // ids that already start uppercase.
    return id;
}

pub const Recency = enum {
    none,
    day,
    week,
    month,
    year,

    pub fn parse(text: []const u8) ?Recency {
        if (std.mem.eql(u8, text, "day")) return .day;
        if (std.mem.eql(u8, text, "week")) return .week;
        if (std.mem.eql(u8, text, "month")) return .month;
        if (std.mem.eql(u8, text, "year")) return .year;
        return null;
    }

    /// Brave's `freshness` (`brave.ts:145-160`).
    pub fn braveFreshness(self: Recency) ?[]const u8 {
        return switch (self) {
            .none => null,
            .day => "pd",
            .week => "pw",
            .month => "pm",
            .year => "py",
        };
    }

    /// The Google SERP providers' `tbs` (`serper.ts:141`, `serpapi.ts:136-149`).
    pub fn tbs(self: Recency) ?[]const u8 {
        return switch (self) {
            .none => null,
            .day => "qdr:d",
            .week => "qdr:w",
            .month => "qdr:m",
            .year => "qdr:y",
        };
    }

    /// The plain word SearXNG, Tavily, You.com and Perplexity take.
    pub fn name(self: Recency) ?[]const u8 {
        return switch (self) {
            .none => null,
            .day => "day",
            .week => "week",
            .month => "month",
            .year => "year",
        };
    }
};

pub const Options = struct {
    /// `numResults`, normalized like `normalizeSearchResultCount`: 5 by
    /// default, clamped to 1..20 (`search-result-count-normalization.ts:1-4`).
    num_results: usize = 5,
    recency: Recency = .none,
    /// `domainFilter`: `example.com` includes, `-example.com` excludes.
    domains: []const []const u8 = &.{},
    /// `includeContent`.
    include_content: bool = false,

    pub fn normalizeNumResults(raw: ?f64) usize {
        const value = raw orelse return 5;
        if (std.math.isNan(value) or std.math.isInf(value)) return 5;
        const floored = @floor(value);
        if (floored < 1) return 1;
        if (floored > 20) return 20;
        return @intFromFloat(floored);
    }
};

pub const SearchResult = struct {
    title: []u8,
    url: []u8,
    snippet: []u8,

    pub fn deinit(self: SearchResult, alloc: Allocator) void {
        alloc.free(self.title);
        alloc.free(self.url);
        alloc.free(self.snippet);
    }
};

pub const Response = struct {
    /// The provider id the results came from.
    provider: []const u8,
    /// The provider's own answer, `""` when it returned none.
    answer: []u8,
    results: []SearchResult,

    pub fn deinit(self: Response, alloc: Allocator) void {
        alloc.free(self.answer);
        for (self.results) |result| result.deinit(alloc);
        alloc.free(self.results);
    }
};

/// `SearchProviderError`'s shape (`gemini-search.ts:78-90`):
/// `<provider> search failed (<kind>): <message>`.
pub const Failure = struct {
    kind: Kind,
    message: []u8,

    pub const Kind = enum {
        transient,
        quota,
        network,
        credential,
        auth,
        config,
        invalid_request,
        invalid_response,
        unsupported,
        aborted,
        unknown,

        pub fn name(self: Kind) []const u8 {
            return switch (self) {
                .transient => "transient",
                .quota => "quota",
                .network => "network",
                .credential => "credential",
                .auth => "auth",
                .config => "config",
                .invalid_request => "invalid-request",
                .invalid_response => "invalid-response",
                .unsupported => "unsupported",
                .aborted => "aborted",
                .unknown => "unknown",
            };
        }
    };

    pub fn deinit(self: Failure, alloc: Allocator) void {
        alloc.free(self.message);
    }

    pub fn text(self: Failure, alloc: Allocator, provider: []const u8) Allocator.Error![]u8 {
        return std.fmt.allocPrint(alloc, "{s} search failed ({s}): {s}", .{ provider, self.kind.name(), self.message });
    }
};

pub const Outcome = union(enum) {
    ok: Response,
    failed: Failure,

    pub fn deinit(self: Outcome, alloc: Allocator) void {
        switch (self) {
            .ok => |response| response.deinit(alloc),
            .failed => |failure| failure.deinit(alloc),
        }
    }
};

pub const Config = struct {
    /// Borrowed live configuration root; its owning Config outlives this run.
    /// Read each option during the call and copy strings into its scratch arena.
    settings: ?*const Value = null,

    /// Per-provider base URL override, indexed like `ids`. `""` uses the
    /// package's own endpoint. A test points an entry at the loopback stub
    /// (`src/test/http_mock.zig`), so no real network is touched.
    base: [ids.len][]const u8 = @splat(""),

    pub fn setting(self: *const Config, key: []const u8) ?Value {
        const root = self.settings orelse return null;
        return objectField(root.*, key);
    }

    pub fn setBase(self: *Config, id: []const u8, url: []const u8) void {
        if (indexOf(id)) |at| self.base[at] = url;
    }

    pub fn baseFor(self: *const Config, id: []const u8, fallback: []const u8) []const u8 {
        const at = indexOf(id) orelse return fallback;
        return if (self.base[at].len != 0) self.base[at] else fallback;
    }
};

/// `getWebSearchConfigDir` + `getWebSearchConfigPath` (`utils.ts:12-40`), the
/// path rule only: `PI_CODING_AGENT_DIR`, else `$XDG_CONFIG_HOME/pi`, else
/// `~/.pi/agent`, then `web-search.json`.
///
/// The joined components use `std.fs.path.join`, the way the package builds a
/// path with Node's `path.join`: a run on Windows prints one native separator,
/// a run on Linux one `/`.
pub fn configPath(alloc: Allocator, env: plugin.Env) Allocator.Error![]u8 {
    if (env.get("PI_CODING_AGENT_DIR")) |dir| return std.fs.path.join(alloc, &.{ dir, "web-search.json" });
    if (env.get("XDG_CONFIG_HOME")) |dir| return std.fs.path.join(alloc, &.{ dir, "pi", "web-search.json" });
    if (env.get("HOME")) |home| return std.fs.path.join(alloc, &.{ home, ".pi", "agent", "web-search.json" });
    if (env.get("USERPROFILE")) |home| return std.fs.path.join(alloc, &.{ home, ".pi", "agent", "web-search.json" });
    return alloc.dupe(u8, "~/.pi/agent/web-search.json");
}

/// What a provider needs before it answers, named the way the package names it:
/// the environment variable and the `web-search.json` key that hold the value.
pub const Requirement = struct {
    env: []const u8,
    config_key: []const u8,
    /// The package's own "not available" text, `{s}` being the config path.
    message: []const u8,
};

const requirements = std.StaticStringMap(Requirement).initComptime(.{
    .{ "brave", Requirement{ .env = "BRAVE_API_KEY", .config_key = "braveApiKey", .message = "Brave Search API key not found. Either:\n  1. Create {s} with { \"braveApiKey\": \"your-key\" }\n  2. Set BRAVE_API_KEY environment variable\nGet a key at https://brave.com/search/api/" } },
    .{ "exa", Requirement{ .env = "EXA_API_KEY", .config_key = "exaApiKey", .message = "Exa API key not found. Either:\n  1. Create {s} with { \"exaApiKey\": \"your-key\" }\n  2. Set EXA_API_KEY environment variable" } },
    .{ "tavily", Requirement{ .env = "TAVILY_API_KEY", .config_key = "tavilyApiKey", .message = "Tavily API key not found. Either:\n  1. Create {s} with { \"tavilyApiKey\": \"your-key\" }\n  2. Set TAVILY_API_KEY environment variable\nGet a key at https://app.tavily.com/" } },
    .{ "perplexity", Requirement{ .env = "PERPLEXITY_API_KEY", .config_key = "perplexityApiKey", .message = "Perplexity API key not found. Either:\n  1. Create {s} with { \"perplexityApiKey\": \"your-key\" }\n  2. Set PERPLEXITY_API_KEY environment variable\nGet a key at https://perplexity.ai/settings/api" } },
    .{ "jina", Requirement{ .env = "JINA_API_KEY", .config_key = "jinaApiKey", .message = "Jina Search API key not found. Either:\n  1. Create {s} with { \"jinaApiKey\": \"your-key\" }\n  2. Set JINA_API_KEY environment variable\nGet a key at https://jina.ai/api-dashboard" } },
    .{ "serper", Requirement{ .env = "SERPER_API_KEY", .config_key = "serperApiKey", .message = "Serper API key not found. Either:\n  1. Create {s} with { \"serperApiKey\": \"your-key\" }\n  2. Set SERPER_API_KEY environment variable\nGet a key at https://serper.dev" } },
    .{ "serpapi", Requirement{ .env = "SERPAPI_KEY", .config_key = "serpapiApiKey", .message = "SerpApi API key not found. Either:\n  1. Create {s} with { \"serpapiApiKey\": \"your-key\" }\n  2. Set SERPAPI_KEY environment variable\nGet a key at https://serpapi.com/manage-api-key" } },
    .{ "you", Requirement{ .env = "YDC_API_KEY", .config_key = "youApiKey", .message = "You.com API key not found. Either:\n  1. Create {s} with { \"youApiKey\": \"your-key\" }\n  2. Set YDC_API_KEY environment variable\nGet a key at https://you.com/platform/api-keys" } },
    .{ "kagi", Requirement{ .env = "KAGI_API_KEY", .config_key = "kagiApiKey", .message = "Kagi API key not found. Either:\n  1. Create {s} with { \"kagiApiKey\": \"your-key\" }\n  2. Set KAGI_API_KEY environment variable\nCreate a key at https://kagi.com/settings?p=api" } },
    .{ "ollama", Requirement{ .env = "OLLAMA_API_KEY", .config_key = "ollamaApiKey", .message = "Ollama API key not found. Either:\n  1. Create {s} with { \"ollamaApiKey\": \"your-key\" }\n  2. Set OLLAMA_API_KEY environment variable\nCreate a key at https://ollama.com/settings/keys" } },
    .{ "firecrawl", Requirement{ .env = "FIRECRAWL_BASE_URL", .config_key = "firecrawlBaseUrl", .message = "Firecrawl base URL not configured. Either:\n  1. Set firecrawlBaseUrl in {s}\n  2. Set FIRECRAWL_BASE_URL environment variable" } },
    .{ "searxng", Requirement{ .env = "SEARXNG_BASE_URL", .config_key = "searxngBaseUrl", .message = "SearXNG base URL is invalid or missing. Either:\n  1. Create {s} with { \"searxngBaseUrl\": \"https://search.example.com\" }\n  2. Set SEARXNG_BASE_URL to an HTTP(S) URL" } },
});

pub fn requirement(id: []const u8) ?Requirement {
    return requirements.get(id);
}

/// The `web-search.json` key that holds the value of the environment variable
/// `name` (`braveApiKey` for `BRAVE_API_KEY`, `searxngBaseUrl` for
/// `SEARXNG_BASE_URL`), as `credential-source.ts` pairs them; null for a name
/// no ported provider reads.
pub fn requirementFor(name: []const u8) ?[]const u8 {
    for (requirements.keys()) |id| {
        const req = requirements.get(id) orelse continue;
        if (std.mem.eql(u8, req.env, name)) return req.config_key;
    }
    return null;
}

/// The package's own "not available" text for a provider whose requirement is
/// missing, with the config path substituted.
pub fn missingText(alloc: Allocator, id: []const u8, config_path: []const u8) Allocator.Error![]u8 {
    const req = requirements.get(id) orelse
        return std.fmt.allocPrint(alloc, "{s} search failed (unsupported): pz has no backend for {s}.", .{ label(id), id });
    // `req.message` is a runtime slice, so the one `{s}` it holds is filled by
    // hand rather than by `std.fmt.allocPrint`'s comptime format.
    const at = std.mem.indexOf(u8, req.message, "{s}") orelse return alloc.dupe(u8, req.message);
    return std.mem.concat(alloc, u8, &.{ req.message[0..at], config_path, req.message[at + 3 ..] });
}

/// The credential of a provider, read through `Ctx.env` exactly as the package
/// reads it (`BRAVE_API_KEY`, `TAVILY_API_KEY`, ...). Borrowed.
pub fn credential(env: plugin.Env, id: []const u8) ?[]const u8 {
    const req = requirements.get(id) orelse return null;
    return env.get(req.env);
}

/// Whether a provider can answer in this run, delegated to the backend module
/// that would serve it — each module ports its provider's `is<X>Available()`
/// (`gemini-search.ts:431-469`): `hasCredentialSource(loadConfig().<id>ApiKey,
/// process.env.<ENV>)`, an always-true anonymous rule for `anysearch`, the model
/// catalog for `openai`/`kimi`/`xai`/`gemini`, and so on.
///
/// The 12 plain-HTTP ids named in `requirements` keep pz's own rule: their
/// environment value must be non-empty (the shared resolver reads
/// `web-search.json` when the search runs).
pub fn available(ctx: *const plugin.Ctx, config: *const Config, id: []const u8) anyerror!bool {
    if (search_http.handles(id)) return search_http.available(ctx, config, id);
    if (search_routes.handles(id)) return search_routes.available(ctx, config, id);
    if (search_models.handles(id)) return search_models.available(ctx, config, id);
    const value = credential(ctx.env, id) orelse return false;
    return value.len != 0;
}

pub const JsonField = struct {
    key: []const u8,
    string: ?[]const u8 = null,
    number: ?usize = null,
    boolean: ?bool = null,
};

pub const Built = struct {
    url: []u8,
    headers: []plugin.Http.Header,
    method: plugin.Http.Method = .get,
    body: ?[]u8 = null,
};

/// One search over one provider. The response's strings belong to `ctx.alloc`.
///
/// The call is also one row of the package's activity monitor
/// (`activity.ts:46-79`): it starts before the provider is asked and completes
/// with the HTTP status, or fails with the provider's error.
pub fn search(ctx: *const plugin.Ctx, config: *const Config, id: []const u8, query: []const u8, opts: Options) !Outcome {
    const token = activity.start(.api, id, query);
    const outcome = try searchProvider(ctx, config, id, query, opts);
    switch (outcome) {
        .ok => activity.complete(token, 200),
        .failed => activity.fail(token),
    }
    return outcome;
}

fn searchProvider(ctx: *const plugin.Ctx, config: *const Config, id: []const u8, query: []const u8, opts: Options) !Outcome {
    if (search_http.handles(id)) return search_http.search(ctx, config, id, query, opts);
    if (search_routes.handles(id)) return search_routes.search(ctx, config, id, query, opts);
    if (search_models.handles(id)) return search_models.search(ctx, config, id, query, opts);
    const alloc = ctx.alloc;
    // Everything a request is made of lives in this arena; the outcome's
    // strings are the caller's.
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = try configPath(arena, ctx.env);
    const req = requirement(id) orelse return .{ .failed = .{
        .kind = .unsupported,
        .message = try std.fmt.allocPrint(alloc, "Unknown search provider: {s}", .{id}),
    } };
    const configured: ?[]const u8 = if (config.setting(req.config_key)) |value| switch (value) {
        .string => |text| text,
        else => null,
    } else null;
    const environment = try ctx.env.getOwned(arena, req.env);
    const provider_name = if (std.mem.eql(u8, id, "jina")) "Jina Search" else label(id);
    const resolved = try credential_source.resolve(ctx, arena, provider_name, configured, environment);
    const key = switch (resolved) {
        .value => |value| value,
        .failed => |message| return .{ .failed = .{
            .kind = .credential,
            .message = try alloc.dupe(u8, message),
        } },
    };
    if (key == null or key.?.len == 0) {
        // The package's `isXAvailable` treats an empty value as missing, and
        // answers with its own "not available" text.
        return .{ .failed = .{ .kind = .credential, .message = try missingText(alloc, id, path) } };
    }
    const request = try buildRequest(arena, config, id, query, key.?, opts);
    const http = ctx.http orelse return .{ .failed = .{ .kind = .network, .message = try alloc.dupe(u8, "the run has no HTTP transport") } };
    const reply = try http.fetch(alloc, .{
        .url = request.url,
        .headers = request.headers,
        .method = request.method,
        .body = request.body,
        .max_redirects = 5,
        .max_body = 4 * 1024 * 1024,
    }, ctx.cancel);
    defer reply.deinit(alloc);
    const response = switch (reply) {
        .failed => |failure| return .{ .failed = .{ .kind = .network, .message = try alloc.dupe(u8, failure.message) } },
        .response => |ok| ok,
    };
    if (response.status < 200 or response.status > 299) {
        const kind: Failure.Kind = switch (response.status) {
            401, 403 => .credential,
            429 => .quota,
            500...599 => .transient,
            400, 404, 422 => .invalid_request,
            else => .unknown,
        };
        return .{ .failed = .{ .kind = kind, .message = try std.fmt.allocPrint(alloc, "HTTP {d}: {s}", .{ response.status, clip(response.body) }) } };
    }
    return parse(alloc, id, response.body);
}

fn clip(body: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, body, " \t\r\n");
    return trimmed[0..@min(trimmed.len, 300)];
}

fn buildRequest(alloc: Allocator, config: *const Config, id: []const u8, query: []const u8, key: []const u8, opts: Options) !Built {
    const json = &[_]plugin.Http.Header{
        .{ .name = "Accept", .value = "application/json" },
        .{ .name = "Content-Type", .value = "application/json" },
    };
    if (std.mem.eql(u8, id, "brave")) {
        const base = config.baseFor(id, "https://api.search.brave.com/res/v1/web/search");
        var url: std.Io.Writer.Allocating = .init(alloc);
        defer url.deinit();
        try url.writer.print("{s}?q={s}&count={d}", .{ base, try percentEncode(alloc, query), opts.num_results });
        if (opts.recency.braveFreshness()) |freshness| try url.writer.print("&freshness={s}", .{freshness});
        const extra = [_]plugin.Http.Header{.{ .name = "X-Subscription-Token", .value = key }};
        return .{ .url = try url.toOwnedSlice(), .headers = try join(alloc, json, &extra) };
    }
    if (std.mem.eql(u8, id, "exa")) {
        const extra = [_]plugin.Http.Header{
            .{ .name = "x-api-key", .value = key },
            .{ .name = "x-exa-integration", .value = "pi-web-access" },
        };
        return .{
            .url = try alloc.dupe(u8, config.baseFor(id, "https://api.exa.ai/search")),
            .method = .post,
            .body = try jsonBody(alloc, &.{
                .{ .key = "query", .string = query },
                .{ .key = "type", .string = "auto" },
                .{ .key = "numResults", .number = opts.num_results },
            }),
            .headers = try join(alloc, json, &extra),
        };
    }
    if (std.mem.eql(u8, id, "tavily")) {
        const auth = [_]plugin.Http.Header{.{ .name = "Authorization", .value = try std.fmt.allocPrint(alloc, "Bearer {s}", .{key}) }};
        return .{
            .url = try alloc.dupe(u8, config.baseFor(id, "https://api.tavily.com/search")),
            .method = .post,
            .body = try jsonBody(alloc, &.{
                .{ .key = "query", .string = query },
                .{ .key = "search_depth", .string = "basic" },
                .{ .key = "max_results", .number = opts.num_results },
                .{ .key = "include_answer", .string = "basic" },
                .{ .key = "include_raw_content", .boolean = opts.include_content },
            }),
            .headers = try join(alloc, json, &auth),
        };
    }
    if (std.mem.eql(u8, id, "perplexity")) {
        const auth = [_]plugin.Http.Header{.{ .name = "Authorization", .value = try std.fmt.allocPrint(alloc, "Bearer {s}", .{key}) }};
        var body: std.Io.Writer.Allocating = .init(alloc);
        defer body.deinit();
        try body.writer.writeAll("{\"model\":\"sonar\",\"messages\":[{\"role\":\"user\",\"content\":");
        try writeJsonString(&body.writer, query);
        try body.writer.print("}}],\"max_tokens\":1024,\"return_related_questions\":false", .{});
        if (opts.recency.name()) |recency| try body.writer.print(",\"search_recency_filter\":\"{s}\"", .{recency});
        try body.writer.writeAll("}");
        return .{
            .url = try alloc.dupe(u8, config.baseFor(id, "https://api.perplexity.ai/chat/completions")),
            .method = .post,
            .body = try body.toOwnedSlice(),
            .headers = try join(alloc, json, &auth),
        };
    }
    if (std.mem.eql(u8, id, "firecrawl")) {
        const base = std.mem.trimEnd(u8, config.baseFor(id, ""), "/");
        const auth = [_]plugin.Http.Header{.{ .name = "Authorization", .value = try std.fmt.allocPrint(alloc, "Bearer {s}", .{key}) }};
        return .{
            .url = try std.fmt.allocPrint(alloc, "{s}/v2/search", .{base}),
            .method = .post,
            .body = try jsonBody(alloc, &.{
                .{ .key = "query", .string = query },
                .{ .key = "limit", .number = opts.num_results },
            }),
            .headers = try join(alloc, json, &auth),
        };
    }
    if (std.mem.eql(u8, id, "jina")) {
        const base = std.mem.trimEnd(u8, config.baseFor(id, "https://s.jina.ai"), "/");
        const encoded = try percentEncode(alloc, query);
        const extra = [_]plugin.Http.Header{
            .{ .name = "Authorization", .value = try std.fmt.allocPrint(alloc, "Bearer {s}", .{key}) },
            .{ .name = "User-Agent", .value = "pi-web-access" },
            .{ .name = "X-Retain-Images", .value = "none" },
        };
        return .{
            .url = try std.fmt.allocPrint(alloc, "{s}/{s}?count={d}", .{ base, encoded, opts.num_results }),
            .headers = try join(alloc, json, &extra),
        };
    }
    if (std.mem.eql(u8, id, "searxng")) {
        const base = std.mem.trimEnd(u8, config.baseFor(id, ""), "/");
        var url: std.Io.Writer.Allocating = .init(alloc);
        defer url.deinit();
        try url.writer.print("{s}/search?q={s}&format=json", .{ base, try percentEncode(alloc, query) });
        if (opts.recency.name()) |recency| try url.writer.print("&time_range={s}", .{recency});
        return .{ .url = try url.toOwnedSlice(), .headers = try join(alloc, json, &.{}) };
    }
    if (std.mem.eql(u8, id, "serper")) {
        const extra = [_]plugin.Http.Header{.{ .name = "X-API-KEY", .value = key }};
        const folded = try foldDomains(alloc, query, opts.domains);
        var body: std.Io.Writer.Allocating = .init(alloc);
        defer body.deinit();
        try body.writer.writeAll("{\"q\":");
        try writeJsonString(&body.writer, folded);
        try body.writer.print(",\"num\":{d}", .{opts.num_results});
        if (opts.recency.tbs()) |tbs| try body.writer.print(",\"tbs\":\"{s}\"", .{tbs});
        try body.writer.writeAll("}");
        return .{
            .url = try alloc.dupe(u8, config.baseFor(id, "https://google.serper.dev/search")),
            .method = .post,
            .body = try body.toOwnedSlice(),
            .headers = try join(alloc, json, &extra),
        };
    }
    if (std.mem.eql(u8, id, "serpapi")) {
        const folded = try foldDomains(alloc, query, opts.domains);
        var url: std.Io.Writer.Allocating = .init(alloc);
        defer url.deinit();
        try url.writer.print("{s}?engine=google&q={s}&api_key={s}&num={d}", .{
            config.baseFor(id, "https://serpapi.com/search.json"),
            try percentEncode(alloc, folded),
            try percentEncode(alloc, key),
            opts.num_results,
        });
        if (opts.recency.tbs()) |tbs| try url.writer.print("&tbs={s}", .{tbs});
        return .{ .url = try url.toOwnedSlice(), .headers = try join(alloc, json, &.{}) };
    }
    if (std.mem.eql(u8, id, "you")) {
        const extra = [_]plugin.Http.Header{.{ .name = "X-API-Key", .value = key }};
        var body: std.Io.Writer.Allocating = .init(alloc);
        defer body.deinit();
        try body.writer.writeAll("{\"query\":");
        try writeJsonString(&body.writer, query);
        try body.writer.print(",\"count\":{d}", .{opts.num_results});
        if (opts.recency.name()) |recency| try body.writer.print(",\"freshness\":\"{s}\"", .{recency});
        try body.writer.writeAll("}");
        return .{
            .url = try alloc.dupe(u8, config.baseFor(id, "https://ydc-index.io/v1/search")),
            .method = .post,
            .body = try body.toOwnedSlice(),
            .headers = try join(alloc, json, &extra),
        };
    }
    if (std.mem.eql(u8, id, "kagi")) {
        const auth = [_]plugin.Http.Header{.{ .name = "Authorization", .value = try std.fmt.allocPrint(alloc, "Bearer {s}", .{key}) }};
        return .{
            .url = try alloc.dupe(u8, config.baseFor(id, "https://kagi.com/api/v1/search")),
            .method = .post,
            .body = try jsonBody(alloc, &.{
                .{ .key = "query", .string = query },
                .{ .key = "limit", .number = opts.num_results },
            }),
            .headers = try join(alloc, json, &auth),
        };
    }
    if (std.mem.eql(u8, id, "ollama")) {
        const auth = [_]plugin.Http.Header{.{ .name = "Authorization", .value = try std.fmt.allocPrint(alloc, "Bearer {s}", .{key}) }};
        return .{
            .url = try alloc.dupe(u8, config.baseFor(id, "https://ollama.com/api/web_search")),
            .method = .post,
            .body = try jsonBody(alloc, &.{
                .{ .key = "query", .string = query },
                .{ .key = "max_results", .number = @min(opts.num_results, 10) },
            }),
            .headers = try join(alloc, json, &auth),
        };
    }
    return .{ .url = try alloc.dupe(u8, ""), .headers = try alloc.dupe(plugin.Http.Header, &.{}) };
}

pub fn join(alloc: Allocator, base: []const plugin.Http.Header, extra: []const plugin.Http.Header) Allocator.Error![]plugin.Http.Header {
    const headers = try alloc.alloc(plugin.Http.Header, base.len + extra.len);
    @memcpy(headers[0..base.len], base);
    @memcpy(headers[base.len..], extra);
    return headers;
}

pub fn jsonBody(alloc: Allocator, fields: []const JsonField) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeByte('{');
    for (fields, 0..) |field, i| {
        if (i != 0) try out.writer.writeByte(',');
        try writeJsonString(&out.writer, field.key);
        try out.writer.writeByte(':');
        if (field.string) |value| {
            try writeJsonString(&out.writer, value);
        } else if (field.number) |value| {
            try out.writer.print("{d}", .{value});
        } else if (field.boolean) |value| {
            try out.writer.writeAll(if (value) "true" else "false");
        } else {
            try out.writer.writeAll("null");
        }
    }
    try out.writer.writeByte('}');
    return out.toOwnedSlice();
}

pub fn writeJsonString(out: *std.Io.Writer, text: []const u8) !void {
    try out.writeByte('"');
    for (text) |c| switch (c) {
        '"' => try out.writeAll("\\\""),
        '\\' => try out.writeAll("\\\\"),
        '\n' => try out.writeAll("\\n"),
        '\r' => try out.writeAll("\\r"),
        '\t' => try out.writeAll("\\t"),
        else => {
            if (c < 0x20) {
                try out.print("\\u{x:0>4}", .{c});
            } else {
                try out.writeByte(c);
            }
        },
    };
    try out.writeByte('"');
}

/// RFC 3986 percent-encoding of a query value; a space becomes `+`.
pub fn percentEncode(alloc: Allocator, input: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    for (input) |c| switch (c) {
        'A'...'Z', 'a'...'z', '0'...'9', '-', '.', '_', '~' => try out.append(alloc, c),
        ' ' => try out.append(alloc, '+'),
        else => {
            const hex = "0123456789ABCDEF";
            try out.append(alloc, '%');
            try out.append(alloc, hex[c >> 4]);
            try out.append(alloc, hex[c & 0xF]);
        },
    };
    return out.toOwnedSlice(alloc);
}

/// The Google SERP providers fold `domainFilter` into the query
/// (`serper.ts:141`, `serpapi.ts:136-149`): `site:` includes, `-site:` excludes.
pub fn foldDomains(alloc: Allocator, query: []const u8, domains: []const []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll(query);
    for (domains) |domain| {
        if (domain.len == 0) continue;
        if (domain[0] == '-') {
            try out.writer.print(" -site:{s}", .{domain[1..]});
        } else {
            try out.writer.print(" site:{s}", .{domain});
        }
    }
    return out.toOwnedSlice();
}

// ---------------------------------------------------------------------------
// Response parsing: one branch per implemented provider.
// ---------------------------------------------------------------------------

fn parse(alloc: Allocator, id: []const u8, body: []const u8) !Outcome {
    var parsed = std.json.parseFromSlice(Value, alloc, body, .{}) catch {
        return .{ .failed = .{ .kind = .invalid_response, .message = try std.fmt.allocPrint(alloc, "{s} returned invalid response: not JSON: {s}", .{ label(id), clip(body) }) } };
    };
    defer parsed.deinit();
    const root = parsed.value;
    if (std.mem.eql(u8, id, "brave")) {
        const web = objectField(root, "web") orelse return empty(alloc, id);
        return collect(alloc, id, "", arrayField(web, "results"), .{ .title = "title", .url = "url", .snippet = "description" });
    }
    if (std.mem.eql(u8, id, "exa")) {
        return collect(alloc, id, "", arrayField(root, "results"), .{ .title = "title", .url = "url", .snippet = "text" });
    }
    if (std.mem.eql(u8, id, "tavily")) {
        return collect(alloc, id, stringField(root, "answer"), arrayField(root, "results"), .{ .title = "title", .url = "url", .snippet = "content" });
    }
    if (std.mem.eql(u8, id, "perplexity")) {
        return collect(alloc, id, perplexityAnswer(root), arrayField(root, "citations"), .{ .title = "", .url = "", .snippet = "" });
    }
    if (std.mem.eql(u8, id, "firecrawl")) {
        const data = objectField(root, "data") orelse return empty(alloc, id);
        return collect(alloc, id, "", arrayField(data, "web"), .{ .title = "title", .url = "url", .snippet = "description" });
    }
    if (std.mem.eql(u8, id, "jina")) {
        return collect(alloc, id, "", arrayField(root, "data"), .{ .title = "title", .url = "url", .snippet = "description" });
    }
    if (std.mem.eql(u8, id, "searxng")) {
        var answer: []const u8 = "";
        const answers = arrayField(root, "answers");
        if (answers.len > 0) answer = stringField(answers[0], "answer");
        return collect(alloc, id, answer, arrayField(root, "results"), .{ .title = "title", .url = "url", .snippet = "content" });
    }
    if (std.mem.eql(u8, id, "serper") or std.mem.eql(u8, id, "serpapi")) {
        const key = if (std.mem.eql(u8, id, "serper")) "organic" else "organic_results";
        return collect(alloc, id, "", arrayField(root, key), .{ .title = "title", .url = "link", .snippet = "snippet" });
    }
    if (std.mem.eql(u8, id, "you")) {
        const results = objectField(root, "results") orelse return empty(alloc, id);
        return collect(alloc, id, "", arrayField(results, "web"), .{ .title = "title", .url = "url", .snippet = "description" });
    }
    if (std.mem.eql(u8, id, "kagi")) {
        if (objectField(root, "data")) |data| {
            if (objectField(data, "search")) |found| return collectKagi(alloc, id, found);
            return collectKagi(alloc, id, data);
        }
        return collectKagi(alloc, id, root);
    }
    if (std.mem.eql(u8, id, "ollama")) {
        return collect(alloc, id, "", arrayField(root, "results"), .{ .title = "title", .url = "url", .snippet = "content" });
    }
    return empty(alloc, id);
}

pub fn empty(alloc: Allocator, id: []const u8) Allocator.Error!Outcome {
    return .{ .ok = .{ .provider = id, .answer = try alloc.dupe(u8, ""), .results = try alloc.alloc(SearchResult, 0) } };
}

pub const Map = struct { title: []const u8, url: []const u8, snippet: []const u8 };

/// Collects `items` into owned results, reading the fields the provider's own
/// module reads (`brave.ts:180-190`, `tavily.ts:20-30`, ...). An empty `map.url`
/// is the citation array shape (`perplexity.ts:191-212`): a bare string, or
/// `{url, title}`.
pub fn collect(alloc: Allocator, id: []const u8, answer: []const u8, items: []const Value, map: Map) Allocator.Error!Outcome {
    var results: std.ArrayList(SearchResult) = .empty;
    errdefer {
        for (results.items) |result| result.deinit(alloc);
        results.deinit(alloc);
    }
    for (items) |item| {
        const title = if (map.title.len != 0) stringField(item, map.title) else stringField(item, "title");
        const url = if (map.url.len != 0) stringField(item, map.url) else switch (item) {
            .string => |text| text,
            else => stringField(item, "url"),
        };
        const snippet = if (map.snippet.len != 0) stringField(item, map.snippet) else "";
        if (title.len == 0 and url.len == 0 and snippet.len == 0) continue;
        try results.append(alloc, .{
            .title = try alloc.dupe(u8, title),
            .url = try alloc.dupe(u8, url),
            .snippet = try alloc.dupe(u8, snippet),
        });
    }
    return .{ .ok = .{ .provider = id, .answer = try alloc.dupe(u8, answer), .results = try results.toOwnedSlice(alloc) } };
}

/// A Kagi item carries `url|href|link`, `title|name` and a snippet under one of
/// several keys, and `t: 0` marks a search result (`kagi.ts:92-137`).
fn collectKagi(alloc: Allocator, id: []const u8, root: Value) Allocator.Error!Outcome {
    const items: []const Value = switch (root) {
        .array => |array| array.items,
        .object => arrayField(root, "search"),
        else => &.{},
    };
    var results: std.ArrayList(SearchResult) = .empty;
    errdefer {
        for (results.items) |result| result.deinit(alloc);
        results.deinit(alloc);
    }
    for (items) |item| {
        if (item == .object) {
            if (numberField(item, "t")) |kind| {
                if (kind != 0) continue;
            }
        }
        const url = firstOf(item, &.{ "url", "href", "link" });
        const title = firstOf(item, &.{ "title", "name" });
        const snippet = firstOf(item, &.{ "snippet", "description", "summary", "content", "markdown", "text" });
        if (url.len == 0 and title.len == 0) continue;
        try results.append(alloc, .{
            .title = try alloc.dupe(u8, title),
            .url = try alloc.dupe(u8, url),
            .snippet = try alloc.dupe(u8, snippet),
        });
    }
    return .{ .ok = .{ .provider = id, .answer = try alloc.dupe(u8, ""), .results = try results.toOwnedSlice(alloc) } };
}

pub fn firstOf(value: Value, keys: []const []const u8) []const u8 {
    for (keys) |key| {
        const text = stringField(value, key);
        if (text.len != 0) return text;
    }
    return "";
}

fn perplexityAnswer(root: Value) []const u8 {
    const choices = arrayField(root, "choices");
    if (choices.len == 0) return "";
    const message = objectField(choices[0], "message") orelse return "";
    return stringField(message, "content");
}

pub fn objectField(value: Value, key: []const u8) ?Value {
    return switch (value) {
        .object => |object| object.get(key),
        else => null,
    };
}

pub fn stringField(value: Value, key: []const u8) []const u8 {
    const found = objectField(value, key) orelse return "";
    return switch (found) {
        .string => |text| text,
        else => "",
    };
}

pub fn numberField(value: Value, key: []const u8) ?f64 {
    const found = objectField(value, key) orelse return null;
    return switch (found) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => null,
    };
}

pub fn arrayField(value: Value, key: []const u8) []const Value {
    const found = objectField(value, key) orelse return &.{};
    return switch (found) {
        .array => |array| array.items,
        else => &.{},
    };
}
