//! Row P23: the `pi-web-access` 0.33.0 package's four tools, pinned to the
//! package's own source, and one search over the loopback stub per backend.
const std = @import("std");
const plugin = @import("../plugin.zig");
const web_access = @import("web_access.zig");
const providers = @import("web_access_search.zig");
const fetch_mod = @import("web_access_fetch.zig");
const access_mod = @import("../model_access.zig");

// ---------------------------------------------------------------------------
// R-01: `auto` and `all` must see every provider whose backend exists.
// ---------------------------------------------------------------------------

const tools = @import("../../tools.zig");

const Allocator = std.mem.Allocator;

/// A `web_search` answer over the fake transport: the text, the error flag, the
/// details JSON and the URLs the transport was asked for, all in `arena`.
const GateResult = struct {
    text: []const u8,
    is_err: bool,
    details: ?[]const u8,
    urls: []const []const u8,
};

const Gate = struct {
    const Bind = plugin.Http.Bind(Gate, fetch);
    http: plugin.Http = .{ .vt = &Bind.vt },
    reply: []const u8,
    urls: std.ArrayList([]const u8) = .empty,
    arena: *std.heap.ArenaAllocator,

    fn fetch(self: *Gate, alloc: Allocator, req: plugin.Http.Request, _: ?*tools.CancelSrc) error{OutOfMemory}!plugin.Http.Reply {
        const a = self.arena.allocator();
        try self.urls.append(a, try a.dupe(u8, req.url));
        return .{ .response = .{ .final_url = null, .status = 200, .content_type = null, .body = try alloc.dupe(u8, self.reply) } };
    }
};

/// `search1api.ts:149-162` reads `results[].link|title|snippet`.
const gate_reply = "{\"results\":[{\"title\":\"Zig\",\"link\":\"https://ziglang.org/\",\"snippet\":\"A language\"}]}";

fn gateSearch(alloc: Allocator, arena: *std.heap.ArenaAllocator, args_text: []const u8, entries: []const plugin.WindowsEnv.Entry) !GateResult {
    var gate: Gate = .{ .reply = gate_reply, .arena = arena };
    var env: plugin.WindowsEnv = .{ .entries = entries };
    var store = web_access.Store.init(alloc);
    defer store.deinit();
    const ctx: plugin.Ctx = .{
        .alloc = alloc,
        .http = &gate.http,
        .env = env.env(),
        .web_access = &store,
        .now_ms = 1_700_000_000_000,
    };
    var args = try std.json.parseFromSlice(std.json.Value, alloc, args_text, .{});
    defer args.deinit();
    const outcome = try web_access.search.handler(&ctx, args.value);
    defer outcome.deinit(alloc);
    const a = arena.allocator();
    return .{
        .text = try a.dupe(u8, outcome.text),
        .is_err = outcome.is_err,
        .details = if (outcome.details_json) |json| try a.dupe(u8, json) else null,
        .urls = gate.urls.items,
    };
}

// `web_access_search.zig`'s `available` refused the ids of its stale
// `unported` list before asking a backend, so `allTargets`
// (`web_access.zig:687-692`) and the `auto` chain (`:915-917`) skipped nine
// `all`-eligible providers whose backends existed (openai, parallel, tinyfish,
// search1api, searchinfinity, querit, serpdive, gemini, bocha). Availability now
// comes from the backend modules (`is<X>Available()`, gemini-search.ts:431-469):
// with only `SEARCH1API_KEY` in the environment, `auto` reaches `search1api`
// (gemini-search.ts:698), `all` fans out to it (`ALL_SEARCH_PROVIDERS`,
// gemini-search.ts:115) and reports it in `queryProviders`, and a provider
// without its key answers its own credential line instead of the generic
// `unsupported` one.
test "P23 search gate: auto and all reach a backend the stale list refused" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const entries = [_]plugin.WindowsEnv.Entry{
        .{ .key = "PI_CODING_AGENT_DIR", .value = "/nonexistent-pz-test" },
        .{ .key = "SEARCH1API_KEY", .value = "public-test-key" },
    };

    const auto = try gateSearch(alloc, &arena, "{\"query\":\"zig lang\",\"provider\":\"auto\"}", &entries);
    try std.testing.expect(!auto.is_err);
    try std.testing.expect(std.mem.startsWith(u8, auto.text, "**Provider:** search1api\n\n"));
    try std.testing.expectEqual(@as(usize, 1), auto.urls.len);
    try std.testing.expectEqualStrings("https://api.search1api.com/search", auto.urls[0]);

    const all = try gateSearch(alloc, &arena, "{\"query\":\"zig lang\",\"provider\":\"all\"}", &entries);
    try std.testing.expect(!all.is_err);
    try std.testing.expect(std.mem.startsWith(u8, all.text, "**Provider:** search1api\n\n"));
    try std.testing.expectEqual(@as(usize, 1), all.urls.len);
    const details = try std.json.parseFromSlice(std.json.Value, alloc, all.details.?, .{});
    defer details.deinit();
    const queries = details.value.object.get("queryProviders").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), queries.len);
    const used = queries[0].object.get("providers").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), used.len);
    try std.testing.expectEqualStrings("search1api", used[0].string);

    // The absent key answers the provider's own text, not "not ported". The
    // tool reports a failed query inside the answer, not as an error outcome.
    const bocha = try gateSearch(alloc, &arena, "{\"query\":\"zig lang\",\"provider\":\"bocha\"}", &entries);
    try std.testing.expect(std.mem.indexOf(u8, bocha.text, "Error: Bocha search failed (credential): Bocha API key not found. Either:") != null);
    try std.testing.expect(std.mem.indexOf(u8, bocha.text, "(unsupported)") == null);
    try std.testing.expectEqual(@as(usize, 0), bocha.urls.len);
}

// ---------------------------------------------------------------------------
// R-03: `source_check`'s `fetchContent` reads the pages it cites.
// ---------------------------------------------------------------------------

/// A transport that answers each URL with its own route: the search endpoint
/// with the provider's JSON, the result pages with HTML, a broken page with an
/// error status.
const Route = struct {
    url: []const u8,
    status: u16 = 200,
    content_type: ?[]const u8 = "text/html",
    body: []const u8 = "",
};

const Routes = struct {
    const Bind = plugin.Http.Bind(Routes, fetch);
    http: plugin.Http = .{ .vt = &Bind.vt },
    routes: []const Route,
    arena: *std.heap.ArenaAllocator,
    seen: std.ArrayList([]const u8) = .empty,

    fn fetch(self: *Routes, alloc: Allocator, req: plugin.Http.Request, _: ?*tools.CancelSrc) error{OutOfMemory}!plugin.Http.Reply {
        const a = self.arena.allocator();
        try self.seen.append(a, try a.dupe(u8, req.url));
        for (self.routes) |route| {
            if (!std.mem.eql(u8, route.url, req.url)) continue;
            return .{ .response = .{
                .final_url = null,
                .status = route.status,
                .content_type = if (route.content_type) |ct| try alloc.dupe(u8, ct) else null,
                .body = try alloc.dupe(u8, route.body),
            } };
        }
        return .{ .response = .{ .final_url = null, .status = 404, .content_type = null, .body = try alloc.dupe(u8, "") } };
    }
};

// `fetchContent` (`index.ts:2504-2513`) fetches `results.slice(0, 5)` through
// `fetchAllContent` and `buildResearchArtifact` (`source-check.ts:190-232`)
// hands those pages to `buildPassages` (`:116-146`): the snippet stays as
// `p-<rank>-0`, each sentence the claim's words match becomes `p-<rank>-<n>`
// with its `extraction_span`, and a page overwrites nothing when it failed —
// the source keeps `fetched: false` and records its error.
test "P23 source_check: fetchContent reads the pages it cites" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const search_reply = "{\"results\":[" ++
        "{\"title\":\"Zig\",\"link\":\"https://ziglang.test/learn\",\"snippet\":\"programming language overview\"}," ++
        "{\"title\":\"Gone\",\"link\":\"https://ziglang.test/gone\",\"snippet\":\"gone snippet\"}]}";
    const page_body = "<html><body>" ++
        "<p>Zig is a general purpose programming language.</p><p>It also ships a build system.</p></body></html>";
    const routes = [_]Route{
        .{ .url = "https://api.search1api.com/search", .content_type = "application/json", .body = search_reply },
        .{ .url = "https://ziglang.test/learn", .body = page_body },
        .{ .url = "https://ziglang.test/gone", .status = 500, .body = "boom" },
    };
    var gate: Routes = .{ .routes = &routes, .arena = &arena };
    var env: plugin.WindowsEnv = .{ .entries = &.{
        .{ .key = "PI_CODING_AGENT_DIR", .value = "/nonexistent-pz-test" },
        .{ .key = "SEARCH1API_KEY", .value = "public-test-key" },
    } };
    var store = web_access.Store.init(alloc);
    defer store.deinit();
    const ctx: plugin.Ctx = .{ .alloc = alloc, .http = &gate.http, .env = env.env(), .web_access = &store, .now_ms = 1_700_000_000_000 };
    var args = try std.json.parseFromSlice(std.json.Value, alloc, "{\"claim\":\"Zig is a general purpose programming language\",\"fetchContent\":true}", .{});
    defer args.deinit();
    const outcome = try web_access.source_check.handler(&ctx, args.value);
    defer outcome.deinit(alloc);
    try std.testing.expect(!outcome.is_err);

    const details = try std.json.parseFromSlice(std.json.Value, alloc, outcome.details_json.?, .{});
    defer details.deinit();
    const root = details.value.object;
    const artifact = try std.json.parseFromSlice(std.json.Value, alloc, root.get("artifact").?.string, .{});
    defer artifact.deinit();

    const sources = artifact.value.object.get("sources").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), sources.len);
    // `fetched: Boolean(page && !page.error)` and the page's hash
    // (`source-check.ts:205-213`).
    try std.testing.expect(sources[0].object.get("fetched").?.bool);
    try std.testing.expect(sources[0].object.get("fetch_error") == null);
    try std.testing.expect(std.mem.startsWith(u8, sources[0].object.get("content_hash").?.string, "sha256:"));
    try std.testing.expectEqual(@as(i64, 1_700_000_000_000), sources[0].object.get("fetch_timestamp").?.integer);
    // The page that failed to fetch keeps the snippet passage only.
    try std.testing.expect(!sources[1].object.get("fetched").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, sources[1].object.get("fetch_error").?.string, "HTTP 500") != null);
    try std.testing.expect(sources[1].object.get("content_hash") == null);

    const passages = artifact.value.object.get("passages").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), passages.len);
    try std.testing.expectEqualStrings("p-1-0", passages[0].object.get("passage_id").?.string);
    try std.testing.expectEqualStrings("programming language overview", passages[0].object.get("text").?.string);
    // The passage comes from the fetched body, not from the snippet, and keeps
    // its span (`extractRelevantSpans`, `source-check.ts:106-114`).
    try std.testing.expectEqualStrings("p-1-1", passages[1].object.get("passage_id").?.string);
    try std.testing.expectEqualStrings("Zig is a general purpose programming language.", passages[1].object.get("text").?.string);
    const span = passages[1].object.get("extraction_span").?.object;
    try std.testing.expect(span.get("end").?.integer - span.get("start").?.integer == @as(i64, @intCast("Zig is a general purpose programming language.".len)));
    try std.testing.expectEqualStrings("p-2-0", passages[2].object.get("passage_id").?.string);
    try std.testing.expectEqualStrings("gone snippet", passages[2].object.get("text").?.string);
    try std.testing.expectEqual(@as(i64, 3), root.get("passageCount").?.integer);

    // The failed fetch is in the artifact's `errors`.
    const errors = artifact.value.object.get("errors").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), errors.len);
    try std.testing.expectEqualStrings("https://ziglang.test/gone", errors[0].object.get("query").?.string);
    try std.testing.expect(std.mem.indexOf(u8, errors[0].object.get("error").?.string, "HTTP 500") != null);

    // The provider search and both pages were fetched, in rank order.
    try std.testing.expectEqual(@as(usize, 3), gate.seen.items.len);
    try std.testing.expectEqualStrings("https://api.search1api.com/search", gate.seen.items[0]);
    try std.testing.expectEqualStrings("https://ziglang.test/learn", gate.seen.items[1]);
    try std.testing.expectEqualStrings("https://ziglang.test/gone", gate.seen.items[2]);
}

// `includeContent` (`index.ts:1835-1840`, `:1424-1439`): the search stores
// every result page in the background under a fetch id and returns it —
//
//     } else if (opts.includeContent) {
//         fetchId = startBackgroundFetch(opts.urls, opts.proxy);
//     }
//     ...
//     value += `\n---\nFull content for ${opts.inlineContent.length} sources is ready as responseId "${fetchId}". `;
//
// — so `get_search_content` can page the bodies. Without `includeContent` the
// answer carries `fetchId: null` and only the search is stored.
test "P23 includeContent: a search fetches its pages and returns a fetchId" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const search_reply = "{\"results\":[" ++
        "{\"title\":\"Zig\",\"link\":\"https://ziglang.test/learn\",\"snippet\":\"A language\"}," ++
        "{\"title\":\"Docs\",\"link\":\"https://ziglang.test/docs\",\"snippet\":\"The reference\"}]}";
    const routes = [_]Route{
        .{ .url = "https://api.search1api.com/search", .content_type = "application/json", .body = search_reply },
        .{ .url = "https://ziglang.test/learn", .body = "<html><body><p>Zig is a general purpose programming language.</p></body></html>" },
        .{ .url = "https://ziglang.test/docs", .body = "<html><body><p>The reference lists every builtin.</p></body></html>" },
    };
    var gate: Routes = .{ .routes = &routes, .arena = &arena };
    var env: plugin.WindowsEnv = .{ .entries = &.{
        .{ .key = "PI_CODING_AGENT_DIR", .value = "/nonexistent-pz-test" },
        .{ .key = "SEARCH1API_KEY", .value = "public-test-key" },
    } };
    var store = web_access.Store.init(alloc);
    defer store.deinit();
    var ctx: plugin.Ctx = .{ .alloc = alloc, .http = &gate.http, .env = env.env(), .web_access = &store, .now_ms = 1_700_000_000_000 };
    var args = try std.json.parseFromSlice(std.json.Value, alloc, "{\"query\":\"zig lang\",\"includeContent\":true}", .{});
    defer args.deinit();
    const outcome = try web_access.search.handler(&ctx, args.value);
    defer outcome.deinit(alloc);
    try std.testing.expect(!outcome.is_err);

    const details = try std.json.parseFromSlice(std.json.Value, alloc, outcome.details_json.?, .{});
    defer details.deinit();
    const fetch_value = details.value.object.get("fetchId").?;
    try std.testing.expect(fetch_value == .string);
    const fetch_id = fetch_value.string;
    try std.testing.expect(fetch_id.len != 0);
    // The fetch record holds the two pages' readable bodies.
    const record = store.find(fetch_id) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(web_access.Kind.fetched, record.kind);
    try std.testing.expectEqual(@as(usize, 2), record.urls.len);
    try std.testing.expectEqualStrings("https://ziglang.test/learn", record.urls[0].url);
    try std.testing.expect(std.mem.indexOf(u8, record.urls[0].content, "general purpose programming language") != null);
    try std.testing.expect(std.mem.indexOf(u8, record.urls[1].content, "every builtin") != null);
    // The answer names the id, as `buildGuidance` does (`index.ts:1443-1446`).
    try std.testing.expect(std.mem.indexOf(u8, outcome.text, "Full content for 2 sources is ready as responseId") != null);
    try std.testing.expect(std.mem.indexOf(u8, outcome.text, fetch_id) != null);

    // `get_search_content` pages that record.
    const page_json = try std.fmt.allocPrint(alloc, "{{\"responseId\":\"{s}\",\"urlIndex\":1}}", .{fetch_id});
    defer alloc.free(page_json);
    var page_args = try std.json.parseFromSlice(std.json.Value, alloc, page_json, .{});
    defer page_args.deinit();
    const page = try web_access.get_search_content.handler(&ctx, page_args.value);
    defer page.deinit(alloc);
    try std.testing.expect(!page.is_err);
    try std.testing.expect(std.mem.indexOf(u8, page.text, "The reference lists every builtin.") != null);

    // `includeContent: false` keeps `fetchId` null and fetches no page.
    const before = gate.seen.items.len;
    var plain_args = try std.json.parseFromSlice(std.json.Value, alloc, "{\"query\":\"zig lang\"}", .{});
    defer plain_args.deinit();
    const plain = try web_access.search.handler(&ctx, plain_args.value);
    defer plain.deinit(alloc);
    const plain_details = try std.json.parseFromSlice(std.json.Value, alloc, plain.details_json.?, .{});
    defer plain_details.deinit();
    try std.testing.expect(plain_details.value.object.get("fetchId").? == .null);
    try std.testing.expectEqual(before + 1, gate.seen.items.len);
}

// `workflow` (`index.ts:1848-1852`, `:2104-2135`): `auto-summary` builds the
// summary with the run's model and answers it —
//
//     if (workflow === "auto-summary") { ... const generated = await generateSummaryDraft(searchResults, summaryContext, ...);
//         approvedSummary = generated.summary; summaryMeta = generated.meta; }
//     return buildSearchReturn({ ..., workflow: "auto-summary", approvedSummary, summaryMeta, ... });
//
// — and without a model `generateSummaryDraft` answers
// `buildDeterministicSummary` (`summary-review.ts:175-197`). `summary-review`
// cannot open the curator from a tool call, so it answers the package's own
// "open the curator URL manually" text (`index.ts:1550`, `:1748`) instead of
// an invented error.
const SummaryModel = struct {
    reply: []const u8,
    completes: usize = 0,
    const info: access_mod.ModelInfo = .{ .provider = "public", .id = "text", .api = "openai-completions", .input = &.{"text"}, .context_window = 8000 };

    fn available(_: ?*anyopaque, a: Allocator) anyerror![]const access_mod.ModelInfo {
        const list = try a.alloc(access_mod.ModelInfo, 1);
        list[0] = info;
        return list;
    }
    fn current(_: ?*anyopaque) ?access_mod.ModelInfo {
        return info;
    }
    fn auth(_: ?*anyopaque, _: Allocator, _: access_mod.ModelInfo) anyerror!access_mod.Auth {
        return .{ .ok = true, .api_key = "public-fixture" };
    }
    fn complete(raw: ?*anyopaque, a: Allocator, _: access_mod.CompletionRequest) anyerror!access_mod.CompletionResult {
        const self: *SummaryModel = @ptrCast(@alignCast(raw.?));
        self.completes += 1;
        const parts = try a.alloc(access_mod.CompletionPart, 1);
        parts[0] = .{ .text = try a.dupe(u8, self.reply) };
        return .{ .content = parts, .stop_reason = .done };
    }
    fn access(self: *SummaryModel) access_mod.Access {
        return .{ .context = self, .models = &.{info}, .current_fn = current, .available_fn = available, .auth_fn = auth, .complete_fn = complete };
    }
};

test "P23 workflow: auto-summary answers the summary and its sources" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const search_reply = "{\"results\":[{\"title\":\"Zig\",\"link\":\"https://ziglang.org/\",\"snippet\":\"A language\"}]}";
    const routes = [_]Route{
        .{ .url = "https://api.search1api.com/search", .content_type = "application/json", .body = search_reply },
    };
    var gate: Routes = .{ .routes = &routes, .arena = &arena };
    var env: plugin.WindowsEnv = .{ .entries = &.{
        .{ .key = "PI_CODING_AGENT_DIR", .value = "/nonexistent-pz-test" },
        .{ .key = "SEARCH1API_KEY", .value = "public-test-key" },
    } };
    var store = web_access.Store.init(alloc);
    defer store.deinit();
    var stub: SummaryModel = .{ .reply = "Zig is a language.\n\nSources:\n- https://ziglang.org/" };
    const access = stub.access();
    const ctx: plugin.Ctx = .{ .alloc = alloc, .http = &gate.http, .env = env.env(), .web_access = &store, .now_ms = 1_700_000_000_000, .models = &access };
    var args = try std.json.parseFromSlice(std.json.Value, alloc, "{\"query\":\"zig lang\",\"workflow\":\"auto-summary\"}", .{});
    defer args.deinit();
    const outcome = try web_access.search.handler(&ctx, args.value);
    defer outcome.deinit(alloc);
    try std.testing.expect(!outcome.is_err);
    try std.testing.expectEqual(@as(usize, 1), stub.completes);
    // `hasApprovedSummary` replaces the whole presentation (`index.ts:1397-1399`).
    try std.testing.expectEqualStrings("Zig is a language.\n\nSources:\n- https://ziglang.org/", outcome.text);

    const details = try std.json.parseFromSlice(std.json.Value, alloc, outcome.details_json.?, .{});
    defer details.deinit();
    const summary = details.value.object.get("summary").?.object;
    try std.testing.expectEqualStrings("Zig is a language.\n\nSources:\n- https://ziglang.org/", summary.get("text").?.string);
    try std.testing.expectEqualStrings("auto-summary", summary.get("workflow").?.string);
    try std.testing.expectEqualStrings("public/text", summary.get("model").?.string);
    try std.testing.expect(!summary.get("fallbackUsed").?.bool);
    try std.testing.expectEqual(@as(i64, 1), details.value.object.get("queryCount").?.integer);

    // No model: the package's deterministic fallback.
    const plain_ctx: plugin.Ctx = .{ .alloc = alloc, .http = &gate.http, .env = env.env(), .web_access = &store, .now_ms = 1_700_000_000_000 };
    var plain_args = try std.json.parseFromSlice(std.json.Value, alloc, "{\"query\":\"zig lang\",\"workflow\":\"auto-summary\"}", .{});
    defer plain_args.deinit();
    const plain = try web_access.search.handler(&plain_ctx, plain_args.value);
    defer plain.deinit(alloc);
    try std.testing.expect(!plain.is_err);
    try std.testing.expect(std.mem.indexOf(u8, plain.text, "Summary based on the currently selected search results.") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain.text, "Completed queries: 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain.text, "Sources\n- https://ziglang.org/") != null);
    const plain_details = try std.json.parseFromSlice(std.json.Value, alloc, plain.details_json.?, .{});
    defer plain_details.deinit();
    try std.testing.expect(plain_details.value.object.get("summary").?.object.get("fallbackUsed").?.bool);

    // `summary-review` in a run that cannot open a browser.
    var review_args = try std.json.parseFromSlice(std.json.Value, alloc, "{\"query\":\"zig lang\",\"workflow\":\"summary-review\"}", .{});
    defer review_args.deinit();
    const review = try web_access.search.handler(&plain_ctx, review_args.value);
    defer review.deinit(alloc);
    try std.testing.expect(!review.is_err);
    try std.testing.expectEqualStrings("Search curator is running. Open the curator URL manually.\nOpen manually: /websearch", review.text);
}

test {
    _ = @import("web_access_find_test.zig");
    _ = @import("web_access_find_unicode_test.zig");
    _ = @import("web_access_find_tool_test.zig");
    _ = @import("web_access_find_tool2_test.zig");
    _ = @import("web_access_find_page_test.zig");
    _ = @import("curator_server_test.zig");
}

test "P23 the four tools carry the package's names, labels and prompts" {
    // `tools/pwa_index.ts:248-251` (toolNames), `:1830-1831`, `:2427-2428`,
    // `:2526-2527`, `:2881-2882` (name and label of each registration).
    try std.testing.expectEqualStrings("web_search", web_access.search.name);
    try std.testing.expectEqualStrings("Web Search", web_access.search.label);
    try std.testing.expectEqualStrings("source_check", web_access.source_check.name);
    try std.testing.expectEqualStrings("Source Check", web_access.source_check.label);
    try std.testing.expectEqualStrings("fetch_content", web_access.fetch_content.name);
    try std.testing.expectEqualStrings("Fetch Content", web_access.fetch_content.label);
    try std.testing.expectEqualStrings("get_search_content", web_access.get_search_content.name);
    try std.testing.expectEqualStrings("Get Search Content", web_access.get_search_content.label);

    // `tools/pwa_index.ts:2429`, `:2528`, `:2883` (descriptions).
    try std.testing.expectEqualStrings(
        "Gather web sources for a claim and return a bounded machine-readable research artifact with exact passage citations for manual review.",
        web_access.source_check.description,
    );
    try std.testing.expectEqualStrings(
        "Retrieve bounded pages of full stored search results or fetched content, or find matching passages, from a previous web_search, source_check, or fetch_content call.",
        web_access.get_search_content.description,
    );
    // `:2528`: the description's two interpolations.
    try std.testing.expect(std.mem.startsWith(u8, web_access.fetch_content.description, "Fetch URL(s). Available modes: readable (default): extract readable content as markdown; raw: return the exact textual body using direct HTTP only; answer: answer a prompt using only fetched content."));
    try std.testing.expect(std.mem.endsWith(u8, web_access.fetch_content.description, "Full original content is stored for retrieval with get_search_content."));

    // `:1835`, `:2430`, `:2529-2530`, `:2885` (promptSnippet of each).
    try std.testing.expectEqualStrings(
        "Use for web research questions. Prefer {queries:[...]} with 2-4 varied angles over a single query for broader coverage. Omit provider unless explicitly overriding the configured default.",
        web_access.search.prompt_snippet,
    );
    try std.testing.expectEqualStrings(
        "Gather structured source evidence and passage-level citations for manual semantic review of a claim.",
        web_access.source_check.prompt_snippet,
    );
    try std.testing.expectEqualStrings("Use to fetch URL content, direct images, GitHub repos, and videos.", web_access.fetch_content.prompt_snippet);
    try std.testing.expectEqualStrings(
        "Use after web_search, source_check, or fetch_content to retrieve stored content via responseId. Use findText to locate passages without paging through the full content.",
        web_access.get_search_content.prompt_snippet,
    );
}

test "P23 the parameter schemas are the package's TypeBox output" {
    // The order of the parameters is `tools/pwa_index.ts:1836-1854`.
    const names = [_][]const u8{ "query", "queries", "numResults", "includeContent", "recencyFilter", "domainFilter", "provider", "workflow", "proxy" };
    var cursor: usize = 0;
    for (names) |name| {
        var buf: [64]u8 = undefined;
        const needle = try std.fmt.bufPrint(&buf, "\"{s}\":", .{name});
        const found = std.mem.indexOfPos(u8, web_access.search_schema_json, cursor, needle) orelse return error.TestUnexpectedResult;
        cursor = found + name.len;
    }
    // `:1839`: `Results per query (default: 5, max: 20)` with its bounds.
    try std.testing.expect(std.mem.indexOf(u8, web_access.search_schema_json, "\"numResults\":{\"type\":\"integer\",\"minimum\":1,\"maximum\":20,\"description\":\"Results per query (default: 5, max: 20)\"}") != null);
    // `:1842-1843`: the recency enum.
    try std.testing.expect(std.mem.indexOf(u8, web_access.search_schema_json, "\"enum\":[\"day\",\"week\",\"month\",\"year\"],\"description\":\"Filter by recency\"") != null);
    // `:1846-1850`: the workflow enum.
    try std.testing.expect(std.mem.indexOf(u8, web_access.search_schema_json, "\"workflow\":{\"type\":\"string\",\"enum\":[\"none\",\"summary-review\",\"auto-summary\"]") != null);
    // `:301-306`: the provider union is `Type.Union`, which renders as anyOf.
    try std.testing.expect(std.mem.indexOf(u8, web_access.search_schema_json, "\"provider\":{\"anyOf\":[{\"type\":\"string\",\"enum\":[\"auto\",\"all\",\"openai\",\"brave\"") != null);
    // TypeBox's `Type.Object` marks the object closed; the four have no
    // `required` except where the code passes a non-Optional property.
    try std.testing.expect(std.mem.endsWith(u8, web_access.search_schema_json, "},\"additionalProperties\":false}"));
    try std.testing.expect(std.mem.indexOf(u8, web_access.search_schema_json, "\"required\"") == null);

    // `source_check`'s `claim` is the one required property (`:2432`).
    try std.testing.expect(std.mem.startsWith(u8, web_access.source_check_schema_json, "{\"type\":\"object\",\"required\":[\"claim\"],\"properties\":{"));
    try std.testing.expect(std.mem.indexOf(u8, web_access.source_check_schema_json, "\"fetchContent\":{\"type\":\"boolean\",\"description\":\"Fetch up to 5 result pages for exact passage extraction.\"}") != null);

    // `fetch_content`'s mode enum (`:2543`).
    try std.testing.expect(std.mem.indexOf(u8, web_access.fetch_content_schema_json, "\"mode\":{\"type\":\"string\",\"enum\":[\"readable\",\"raw\",\"answer\"]") != null);
    try std.testing.expect(std.mem.indexOf(u8, web_access.fetch_content_schema_json, "\"timestamp\":{\"type\":\"string\"") != null);

    // `get_search_content`'s one required property and its limit bound
    // (`:2886-2899`; `maxInlineContentChars` is 30000).
    try std.testing.expect(std.mem.startsWith(u8, web_access.get_search_content_schema_json, "{\"type\":\"object\",\"required\":[\"responseId\"],\"properties\":{"));
    try std.testing.expect(std.mem.indexOf(u8, web_access.get_search_content_schema_json, "\"limit\":{\"type\":\"integer\",\"minimum\":1,\"maximum\":30000,") != null);
    try std.testing.expectEqual(@as(usize, 30000), web_access.max_inline_content_chars);
}

test "P23 the provider table is the package's, in its order" {
    // `gemini-search.ts:48`.
    try std.testing.expectEqual(@as(usize, 33), providers.ids.len);
    try std.testing.expectEqualStrings("openai", providers.ids[0]);
    try std.testing.expectEqualStrings("brave", providers.ids[1]);
    try std.testing.expectEqualStrings("baizhi", providers.ids[32]);
    // `gemini-search.ts:479-509`, the labels the description and errors use.
    try std.testing.expectEqualStrings("You.com", providers.label("you"));
    try std.testing.expectEqualStrings("SearXNG", providers.label("searxng"));
    try std.testing.expectEqualStrings("SerpApi", providers.label("serpapi"));
    try std.testing.expectEqualStrings("xAI", providers.label("xai"));
    try std.testing.expectEqualStrings("TinyFish", providers.label("tinyfish"));
    // `gemini-search.ts:115`, the `all` fan-out.
    try std.testing.expectEqual(@as(usize, 18), providers.all_eligible.len);
    // The environment variables the package reads (`brave.ts:113-118` etc.).
    try std.testing.expectEqualStrings("BRAVE_API_KEY", providers.requirement("brave").?.env);
    try std.testing.expectEqualStrings("TAVILY_API_KEY", providers.requirement("tavily").?.env);
    try std.testing.expectEqualStrings("PERPLEXITY_API_KEY", providers.requirement("perplexity").?.env);
    try std.testing.expectEqualStrings("JINA_API_KEY", providers.requirement("jina").?.env);
    try std.testing.expectEqualStrings("SERPER_API_KEY", providers.requirement("serper").?.env);
    try std.testing.expectEqualStrings("SERPAPI_KEY", providers.requirement("serpapi").?.env);
    try std.testing.expectEqualStrings("YDC_API_KEY", providers.requirement("you").?.env);
    try std.testing.expectEqualStrings("KAGI_API_KEY", providers.requirement("kagi").?.env);
    try std.testing.expectEqualStrings("OLLAMA_API_KEY", providers.requirement("ollama").?.env);
    try std.testing.expectEqualStrings("FIRECRAWL_BASE_URL", providers.requirement("firecrawl").?.env);
    try std.testing.expectEqualStrings("SEARXNG_BASE_URL", providers.requirement("searxng").?.env);
    try std.testing.expectEqualStrings("EXA_API_KEY", providers.requirement("exa").?.env);
}

test "P23 the config path is the package's rule" {
    const Env = struct {
        fn get(_: ?*const anyopaque, _: []const u8) ?[]const u8 {
            return null;
        }
    };
    const alloc = std.testing.allocator;
    const path = try providers.configPath(alloc, .{ .get_fn = Env.get });
    defer alloc.free(path);
    try std.testing.expectEqualStrings("~/.pi/agent/web-search.json", path);
}

test "P23 an id is the package's base-36 clock plus six random characters" {
    const alloc = std.testing.allocator;
    const id = try web_access.generateId(alloc, 1_700_000_000_000);
    defer alloc.free(id);
    try std.testing.expect(id.len >= 7 and id.len <= 20);
    for (id) |c| try std.testing.expect(std.ascii.isAlphanumeric(c));
}

test "P23 fetch mode descriptions are the package's" {
    // `tools/pwa_index.ts:262-266`.
    try std.testing.expectEqualStrings("extract readable content as markdown", fetch_mod.mode_descriptions.get("readable").?);
    try std.testing.expectEqualStrings("return the exact textual body using direct HTTP only", fetch_mod.mode_descriptions.get("raw").?);
    try std.testing.expectEqualStrings("answer a prompt using only fetched content", fetch_mod.mode_descriptions.get("answer").?);
}

test "P23 the package's publication gate is plugin.table's package entry" {
    // Every spec names the npm package, so `plugin_enable.resolve` publishes it
    // only when the profile loads `pi-web-access` (P23's rule).
    for (web_access.specs) |spec| {
        try std.testing.expectEqualStrings(web_access.package_name, spec.ext.package);
    }
    for (web_access.tool_names) |name| {
        try std.testing.expect(plugin.indexOf(name) != null);
    }
    // `get_search_content` reads the session; the three that open a connection
    // are removed by `--offline`.
    try std.testing.expect(!web_access.get_search_content.network);
    try std.testing.expect(web_access.search.network);
    try std.testing.expect(web_access.source_check.network);
    try std.testing.expect(web_access.fetch_content.network);
}

// ---------------------------------------------------------------------------
// R-02: media — video frames and a direct image.
// ---------------------------------------------------------------------------

const proc = @import("../pi_proc.zig");
const pi_image = @import("../pi_image.zig");
const iog = @import("iog");

/// A transport that answers one picture with its `Content-Type`: the shape
/// `extract.ts:1240-1259` reads a direct image URL from.
const Picture = struct {
    const Bind = plugin.Http.Bind(Picture, fetch);
    http: plugin.Http = .{ .vt = &Bind.vt },
    body: []const u8,
    content_type: []const u8,
    urls: std.ArrayList([]const u8) = .empty,
    arena: *std.heap.ArenaAllocator,

    fn fetch(self: *Picture, alloc: Allocator, req: plugin.Http.Request, _: ?*tools.CancelSrc) error{OutOfMemory}!plugin.Http.Reply {
        const a = self.arena.allocator();
        try self.urls.append(a, try a.dupe(u8, req.url));
        return .{ .response = .{
            .final_url = null,
            .status = 200,
            .content_type = try alloc.dupe(u8, self.content_type),
            .body = try alloc.dupe(u8, self.body),
        } };
    }
};

/// The `yt-dlp` and `ffmpeg` the frame extractor starts, canned: `yt-dlp`
/// answers a 20-second stream, and each `ffmpeg` answers the seconds it was
/// asked for. The frames module is the only caller (`web_access_video_frames.zig`),
/// so its argv is the package's (`youtube-extract.ts:158`, `:249`).
const FrameProc = struct {
    arena: *std.heap.ArenaAllocator,
    missing_yt_dlp: bool = false,
    calls: std.ArrayList([]const u8) = .empty,

    fn request(raw: ?*anyopaque, a: Allocator, req: proc.Request) !proc.RunResult {
        const self: *FrameProc = @ptrCast(@alignCast(raw.?));
        const arena = self.arena.allocator();
        var joined: std.ArrayList(u8) = .empty;
        for (req.argv, 0..) |arg, i| {
            if (i != 0) try joined.append(arena, ' ');
            try joined.appendSlice(arena, arg);
        }
        try self.calls.append(arena, joined.items);
        if (std.mem.eql(u8, req.argv[0], "yt-dlp")) {
            // `getYouTubeStreamInfo` (`youtube-extract.ts:158`): duration, then
            // the stream URL.
            if (self.missing_yt_dlp) return error.FileNotFound;
            return .{ .stdout = try a.dupe(u8, "20\nhttps://stream.example/v.mp4\n"), .stderr = try a.dupe(u8, ""), .code = 0 };
        }
        // `execFileSync("ffmpeg", ["-ss", String(seconds), …])`
        // (`youtube-extract.ts:213-216`): the second argument is the time.
        return .{ .stdout = try std.fmt.allocPrint(a, "frame@{s}", .{req.argv[2]}), .stderr = try a.dupe(u8, ""), .code = 0 };
    }

    fn legacy(_: ?*anyopaque, _: Allocator, _: []const []const u8) proc.RunError!proc.RunResult {
        return error.SpawnFailed;
    }

    fn runner(self: *FrameProc) proc.Runner {
        return .{ .ctx = self, .run_fn = legacy, .request_fn = request };
    }
};

/// What one `fetch_content` call answered: its text, its error flag, the
/// details JSON, and every image part, copied into `arena` (the data still
/// base64, and decoded, so a test can read the picture).
const MediaResult = struct {
    text: []const u8,
    is_err: bool,
    details: ?[]const u8,
    mimes: []const []const u8,
    datas: []const []const u8,
    decoded: []const []const u8,
};

fn mediaCall(alloc: Allocator, arena: *std.heap.ArenaAllocator, args_text: []const u8, http: ?*plugin.Http, runner: ?proc.Runner) !MediaResult {
    return mediaCallIn(alloc, arena, args_text, http, runner, "/nonexistent-pz-test");
}

/// `mediaCall` with `dir` as the `web-search.json` directory
/// (`PI_CODING_AGENT_DIR`, `utils.ts:14-15`): the `image.enabled` gate reads it.
fn mediaCallIn(alloc: Allocator, arena: *std.heap.ArenaAllocator, args_text: []const u8, http: ?*plugin.Http, runner: ?proc.Runner, dir: []const u8) !MediaResult {
    var store = web_access.Store.init(alloc);
    defer store.deinit();
    var env: plugin.WindowsEnv = .{ .entries = &.{.{ .key = "PI_CODING_AGENT_DIR", .value = dir }} };
    const ctx: plugin.Ctx = .{
        .alloc = alloc,
        .http = http,
        .env = env.env(),
        .web_access = &store,
        .now_ms = 1_700_000_000_000,
        .proc = runner orelse proc.std_runner,
    };
    var args = try std.json.parseFromSlice(std.json.Value, alloc, args_text, .{});
    defer args.deinit();
    const outcome = try web_access.fetch_content.handler(&ctx, args.value);
    defer outcome.deinit(alloc);
    const a = arena.allocator();
    const mimes = try a.alloc([]const u8, outcome.images.len);
    const datas = try a.alloc([]const u8, outcome.images.len);
    const decoded = try a.alloc([]const u8, outcome.images.len);
    for (outcome.images, 0..) |image, i| {
        mimes[i] = try a.dupe(u8, image.mime_type);
        datas[i] = try a.dupe(u8, image.data);
        const decoder = std.base64.standard.Decoder;
        const bytes = try a.alloc(u8, try decoder.calcSizeForSlice(image.data));
        try decoder.decode(bytes, image.data);
        decoded[i] = bytes;
    }
    return .{
        .text = try a.dupe(u8, outcome.text),
        .is_err = outcome.is_err,
        .details = if (outcome.details_json) |json| try a.dupe(u8, json) else null,
        .mimes = mimes,
        .datas = datas,
        .decoded = decoded,
    };
}

// `extract.ts:588-649`: a timestamp range with `frames` samples that span, and
// the answer is one image per frame followed by `Frame at <stamp>`
// (`index.ts:2682-2686`). The two frames are `image/jpeg`
// (`youtube-extract.ts:220-221`: `return { data: buffer.toString("base64"),
// mimeType: "image/jpeg" }`).
test "P23 media: a timestamp range yields one image part per frame" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var stub: FrameProc = .{ .arena = &arena };
    const result = try mediaCall(
        alloc,
        &arena,
        "{\"url\":\"https://www.youtube.com/watch?v=abcdefghijk\",\"timestamp\":\"0-10\",\"frames\":2}",
        null,
        stub.runner(),
    );
    try std.testing.expect(!result.is_err);
    try std.testing.expectEqual(@as(usize, 2), result.mimes.len);
    for (result.mimes) |mime| try std.testing.expectEqualStrings("image/jpeg", mime);
    // `computeRangeTimestamps(0, 10, 2)` is [0, 10] (`extract.ts:448-459`).
    try std.testing.expectEqualStrings("frame@0", result.decoded[0]);
    try std.testing.expectEqualStrings("frame@10", result.decoded[1]);
    try std.testing.expect(std.mem.startsWith(u8, result.text, "Frame at 0:00\nFrame at 0:10\n"));
    // `buildFrameResult` (`extract.ts:463-477`).
    try std.testing.expect(std.mem.endsWith(u8, result.text, "2 frames extracted from 0:00-0:10"));
    try std.testing.expectEqualStrings("yt-dlp --print duration -g https://www.youtube.com/watch?v=abcdefghijk", stub.calls.items[0]);
    try std.testing.expectEqual(@as(usize, 3), stub.calls.items.len);
}

// `extract.ts:549-566`: `frames` alone samples across the whole duration, so a
// 20-second video and `frames: 3` is [0, 10, 20].
test "P23 media: frames alone samples across the duration" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var stub: FrameProc = .{ .arena = &arena };
    const result = try mediaCall(alloc, &arena, "{\"url\":\"https://youtu.be/abcdefghijk\",\"frames\":3}", null, stub.runner());
    try std.testing.expect(!result.is_err);
    try std.testing.expectEqual(@as(usize, 3), result.mimes.len);
    try std.testing.expect(std.mem.startsWith(u8, result.text, "Frame at 0:00\nFrame at 0:10\nFrame at 0:20\n"));
    try std.testing.expect(std.mem.endsWith(u8, result.text, "3 frames extracted from 0:00-0:20"));
    // `getYouTubeStreamInfo` asks for the canonical URL either way
    // (`youtube-extract.ts:119-120`).
    try std.testing.expectEqualStrings("yt-dlp --print duration -g https://www.youtube.com/watch?v=abcdefghijk", stub.calls.items[0]);
    try std.testing.expectEqualStrings("ffmpeg -ss 20 -i https://stream.example/v.mp4 -frames:v 1 -f image2pipe -vcodec mjpeg pipe:1", stub.calls.items[3]);
}

// `mapYtDlpError` (`youtube-extract.ts:165`): `if (code === "ENOENT") return
// "yt-dlp is not installed. Install with: brew install yt-dlp";`
test "P23 media: a missing yt-dlp answers the package's refusal" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var stub: FrameProc = .{ .arena = &arena, .missing_yt_dlp = true };
    const result = try mediaCall(alloc, &arena, "{\"url\":\"https://youtu.be/abcdefghijk\",\"frames\":2}", null, stub.runner());
    try std.testing.expect(result.is_err);
    try std.testing.expectEqualStrings("Error: yt-dlp is not installed. Install with: brew install yt-dlp", result.text);
    try std.testing.expectEqual(@as(usize, 0), result.mimes.len);
}

// `index.ts:2587-2588`: `if (mode === "raw" && (… || options.timestamp ||
// options.frames || …))` answers the incompatible-options error before any
// frame is extracted.
test "P23 media: mode raw still refuses frames" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var stub: FrameProc = .{ .arena = &arena };
    const result = try mediaCall(
        alloc,
        &arena,
        "{\"url\":\"https://www.youtube.com/watch?v=abcdefghijk\",\"mode\":\"raw\",\"frames\":2}",
        null,
        stub.runner(),
    );
    try std.testing.expect(result.is_err);
    try std.testing.expectEqualStrings("Error: mode raw cannot be combined with forceClone, prompt, timestamp, frames, model, or answerModel.", result.text);
    try std.testing.expectEqual(@as(usize, 0), stub.calls.items.len);
}

// `extract.ts:1240-1259`: a direct `image/png` is resized by `resizeImage(…,
// { maxWidth: 2000, maxHeight: 2000 })` and comes back as one image part with
// `Image fetched (W×H, mime)`, never as text.
test "P23 media: a direct image URL comes back as one resized image" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    // A 2100×2 PNG, above Pi's 2000-pixel edge: the resize brings it to 2000×2.
    const rgba = try arena.allocator().alloc(u8, 2100 * 2 * 4);
    @memset(rgba, 0xff);
    const png = try pi_image.encodePng(arena.allocator(), 2100, 2, rgba);
    var picture: Picture = .{ .body = png, .content_type = "image/png", .arena = &arena };
    const result = try mediaCall(alloc, &arena, "{\"url\":\"https://example.test/pic.png\"}", &picture.http, null);
    try std.testing.expect(!result.is_err);
    try std.testing.expectEqual(@as(usize, 1), result.mimes.len);
    try std.testing.expectEqualStrings("image/png", result.mimes[0]);
    try std.testing.expectEqualStrings("Image fetched (2000×2, image/png)", result.text);
    try std.testing.expect(std.mem.indexOf(u8, result.text, "carries text only") == null);
    // The part carries the resized picture, not the bytes that were fetched:
    // an 8-byte signature and an IHDR whose width is 2000.
    const decoded = result.decoded[0];
    try std.testing.expect(decoded.len > 24);
    try std.testing.expectEqualSlices(u8, &.{ 0x89, 'P', 'N', 'G', 0x0d, 0x0a, 0x1a, 0x0a }, decoded[0..8]);
    const width = (@as(u32, decoded[16]) << 24) | (@as(u32, decoded[17]) << 16) | (@as(u32, decoded[18]) << 8) | @as(u32, decoded[19]);
    const height = (@as(u32, decoded[20]) << 24) | (@as(u32, decoded[21]) << 16) | (@as(u32, decoded[22]) << 8) | @as(u32, decoded[23]);
    try std.testing.expectEqual(@as(u32, 2000), width);
    try std.testing.expectEqual(@as(u32, 2), height);
    try std.testing.expectEqualStrings("https://example.test/pic.png", picture.urls.items[0]);
}

// ---------------------------------------------------------------------------
// R-02b: the package's `image.enabled` gate.
// ---------------------------------------------------------------------------

// `feature-config.ts`: `isImageEnabled()` is
// `loadFeatureConfig().image?.enabled !== false` - only a literal `false` turns
// images off, and a missing file leaves them on - and `imageGateError()` answers
// `"Image fetching is disabled by image.enabled"`. `extract.ts:545-548` refuses
// a frames request with that text before `yt-dlp` runs, and `:1241-1245` refuses
// a supported direct image, keeping the mime type and the status.
test "P23 image gate: image.enabled off refuses a direct image and a frames request" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try iog.realpathAlloc(a, tmp.dir, ".");
    // A 4×2 PNG: the picture the direct image URL answers with.
    const rgba = try a.alloc(u8, 4 * 2 * 4);
    @memset(rgba, 0xff);
    const png = try pi_image.encodePng(a, 4, 2, rgba);

    try iog.writeFile(tmp.dir, "web-search.json", "{\"image\":{\"enabled\":false}}");

    var picture: Picture = .{ .body = png, .content_type = "image/png", .arena = &arena };
    const image_off = try mediaCallIn(alloc, &arena, "{\"url\":\"https://example.test/pic.png\"}", &picture.http, null, dir);
    try std.testing.expect(image_off.is_err);
    try std.testing.expectEqualStrings("Error: Image fetching is disabled by image.enabled", image_off.text);
    try std.testing.expectEqual(@as(usize, 0), image_off.mimes.len);
    // `:1240` reads the body first: the request did go out.
    try std.testing.expectEqualStrings("https://example.test/pic.png", picture.urls.items[0]);

    var stub: FrameProc = .{ .arena = &arena };
    const frames_off = try mediaCallIn(alloc, &arena, "{\"url\":\"https://youtu.be/abcdefghijk\",\"frames\":2}", null, stub.runner(), dir);
    try std.testing.expect(frames_off.is_err);
    try std.testing.expectEqualStrings("Error: Image fetching is disabled by image.enabled", frames_off.text);
    try std.testing.expectEqual(@as(usize, 0), frames_off.mimes.len);
    // The gate is checked before any frame is extracted (`extract.ts:545-548`).
    try std.testing.expectEqual(@as(usize, 0), stub.calls.items.len);

    // `enabled: true` leaves both paths exactly as they were.
    try iog.writeFile(tmp.dir, "web-search.json", "{\"image\":{\"enabled\":true}}");
    var picture_on: Picture = .{ .body = png, .content_type = "image/png", .arena = &arena };
    const image_on = try mediaCallIn(alloc, &arena, "{\"url\":\"https://example.test/pic.png\"}", &picture_on.http, null, dir);
    try std.testing.expect(!image_on.is_err);
    try std.testing.expectEqual(@as(usize, 1), image_on.mimes.len);
    try std.testing.expectEqualStrings("image/png", image_on.mimes[0]);
    var stub_on: FrameProc = .{ .arena = &arena };
    const frames_on = try mediaCallIn(alloc, &arena, "{\"url\":\"https://youtu.be/abcdefghijk\",\"frames\":2}", null, stub_on.runner(), dir);
    try std.testing.expect(!frames_on.is_err);
    try std.testing.expectEqual(@as(usize, 2), frames_on.mimes.len);

    // A file that is not `false` is still on (`!== false`), as no file is.
    try iog.writeFile(tmp.dir, "web-search.json", "{\"image\":{\"enabled\":\"no\"}}");
    var picture_eh: Picture = .{ .body = png, .content_type = "image/png", .arena = &arena };
    const image_eh = try mediaCallIn(alloc, &arena, "{\"url\":\"https://example.test/pic.png\"}", &picture_eh.http, null, dir);
    try std.testing.expect(!image_eh.is_err);
    try std.testing.expectEqual(@as(usize, 1), image_eh.mimes.len);
}

// ---------------------------------------------------------------------------
// R-02b: the image fields of the details, and the row's `[N images]` badge.
// ---------------------------------------------------------------------------

const tool_view = @import("../../../modes/tui/tool_view.zig");

// `index.ts:2692-2716`, the single-URL success details: `imageCount` is
// `(result.frames?.length ?? 0) + (result.thumbnail ? 1 : 0)` and `hasImage` is
// `imageCount > 0` (`:2703-2704`); `duration` is `result.duration` (`:2708`),
// `timestamp` and `frames` echo the parameters (`:2706-2707`), and `mimeType`
// and `status` are the extractor's, present only where it sets them
// (`extract.ts:1259-1260`, `:1237`) and absent for a readable page
// (`:1316`). `index.ts:2833-2838` draws the badge from `imageCount`:
// `[N images]` above one, ` [image]` for exactly one, nothing for none.
test "P23 image details: a frames result and a direct image carry the image fields" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    var stub: FrameProc = .{ .arena = &arena };
    const frames = try mediaCall(alloc, &arena, "{\"url\":\"https://youtu.be/abcdefghijk\",\"timestamp\":\"0-10\",\"frames\":2}", null, stub.runner());
    try std.testing.expect(!frames.is_err);
    const frames_details = try std.json.parseFromSlice(std.json.Value, alloc, frames.details.?, .{});
    defer frames_details.deinit();
    const fd = frames_details.value.object;
    try std.testing.expect(fd.get("hasImage").?.bool);
    try std.testing.expectEqual(@as(i64, 2), fd.get("imageCount").?.integer);
    try std.testing.expectEqualStrings("0-10", fd.get("timestamp").?.string);
    try std.testing.expectEqual(@as(i64, 2), fd.get("frames").?.integer);
    // `buildFrameResult(url, label, …, duration)` (`extract.ts:463-477`): the
    // video's own duration, which `yt-dlp --print duration` answered.
    try std.testing.expectEqual(@as(f64, 20), switch (fd.get("duration").?) {
        .integer => |i| @as(f64, @floatFromInt(i)),
        .float => |f| f,
        else => return error.TestUnexpectedResult,
    });
    // A frame answer carries no mime type and no HTTP status.
    try std.testing.expect(fd.get("mimeType") == null);
    try std.testing.expect(fd.get("status") == null);

    // The row: `Frames 0:00-0:10 (2/2) (N chars) [2 images] | 0:20 total` — the
    // total is `result.duration`, the video's own length, not the range's.
    var frames_row = try tool_view.render(alloc, .{
        .name = "fetch_content",
        .args_json = "{\"url\":\"https://youtu.be/abcdefghijk\",\"timestamp\":\"0-10\",\"frames\":2}",
        .result = .{ .output = frames.text },
        .details_json = frames.details,
    });
    defer frames_row.deinit(alloc);
    try std.testing.expect(std.mem.indexOf(u8, frames_row.text, ") [2 images]") != null);
    try std.testing.expect(std.mem.indexOf(u8, frames_row.text, "Frames 0:00-0:10 (2/2) (") != null);
    try std.testing.expect(std.mem.indexOf(u8, frames_row.text, "| 0:20 total") != null);

    // A direct image: one picture, its mime type and the HTTP status, and no
    // duration, timestamp or frame count (`extract.ts:1253-1261`).
    const rgba = try a.alloc(u8, 4 * 2 * 4);
    @memset(rgba, 0xff);
    const png = try pi_image.encodePng(a, 4, 2, rgba);
    var picture: Picture = .{ .body = png, .content_type = "image/png", .arena = &arena };
    const image = try mediaCall(alloc, &arena, "{\"url\":\"https://example.test/pic.png\"}", &picture.http, null);
    try std.testing.expect(!image.is_err);
    const image_details = try std.json.parseFromSlice(std.json.Value, alloc, image.details.?, .{});
    defer image_details.deinit();
    const id = image_details.value.object;
    try std.testing.expect(id.get("hasImage").?.bool);
    try std.testing.expectEqual(@as(i64, 1), id.get("imageCount").?.integer);
    try std.testing.expectEqualStrings("image/png", id.get("mimeType").?.string);
    try std.testing.expectEqual(@as(i64, 200), id.get("status").?.integer);
    try std.testing.expect(id.get("duration") == null);
    try std.testing.expect(id.get("timestamp") == null);
    try std.testing.expect(id.get("frames") == null);

    var image_row = try tool_view.render(alloc, .{
        .name = "fetch_content",
        .args_json = "{\"url\":\"https://example.test/pic.png\"}",
        .result = .{ .output = image.text },
        .details_json = image.details,
    });
    defer image_row.deinit(alloc);
    try std.testing.expect(std.mem.indexOf(u8, image_row.text, "pic.png (") != null);
    try std.testing.expect(std.mem.indexOf(u8, image_row.text, " [image]") != null);
}

test "P23 image details: a readable page carries no picture" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();

    var page: Picture = .{ .body = "<html><head><title>Plain</title></head><body><p>hello</p></body></html>", .content_type = "text/html", .arena = &arena };
    const text = try mediaCall(alloc, &arena, "{\"url\":\"https://example.test/page\"}", &page.http, null);
    try std.testing.expect(!text.is_err);
    const details = try std.json.parseFromSlice(std.json.Value, alloc, text.details.?, .{});
    defer details.deinit();
    const root = details.value.object;
    // `imageCount` is 0 and `hasImage` false (`index.ts:2703-2704`), and the
    // extractor set no mime type, status or duration for a readable page.
    try std.testing.expect(!root.get("hasImage").?.bool);
    try std.testing.expectEqual(@as(i64, 0), root.get("imageCount").?.integer);
    try std.testing.expect(root.get("duration") == null);
    try std.testing.expect(root.get("timestamp") == null);
    try std.testing.expect(root.get("frames") == null);
    try std.testing.expect(root.get("mimeType") == null);
    try std.testing.expect(root.get("status") == null);

    var row = try tool_view.render(alloc, .{
        .name = "fetch_content",
        .args_json = "{\"url\":\"https://example.test/page\"}",
        .result = .{ .output = text.text },
        .details_json = text.details,
    });
    defer row.deinit(alloc);
    // `imgCount === 0` draws no badge at all (`index.ts:2834-2838`).
    try std.testing.expect(std.mem.indexOf(u8, row.text, "[image") == null);
}
