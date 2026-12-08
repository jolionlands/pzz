//! P23 search provider batch; root owns the dispatcher.
//!
//! Ported: serply (`serply.ts`), serpbase (`serpbase.ts`), xcrawl
//! (`xcrawl.ts`), anysearch (`anysearch.ts`), querit (`querit.ts`),
//! searchinfinity (`searchinfinity.ts`), search1api (`search1api.ts`), valyu
//! (`valyu.ts`) and bocha (`bocha.ts`) from pi-web-access 0.33.0. Every id in
//! `handles` has a `Provider` arm. Keys come from the borrowed
//! `Config.settings` (`<id>ApiKey`) and `ctx.env.getOwned`, resolved through
//! `credential.resolve`; this leaf never reopens web-search.json.
//!
//! Every outcome string belongs to `ctx.alloc`; request scaffolding and the
//! parsed JSON live in a per-call arena. OOM is never swallowed and a failure
//! never leaves a partial result array behind.
const std = @import("std");
const plugin = @import("../plugin.zig");
const api = @import("web_access_search.zig");
const credential = @import("web_access_credential.zig");
const whatwg = @import("../../whatwg_url.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Kind = api.Failure.Kind;

pub fn handles(id: []const u8) bool {
    const ids = [_][]const u8{ "serply", "serpbase", "xcrawl", "anysearch", "querit", "searchinfinity", "search1api", "valyu", "bocha" };
    for (ids) |name| if (std.mem.eql(u8, name, id)) return true;
    return false;
}

/// `is<X>Available()` for every id in `handles`. Reads only the borrowed
/// settings and one env value (freed before return); never runs a command,
/// fetches, or reads the `$NAME` target.
/// Target rules from the pinned source, all without executing or reading a
/// `!`/`$` source:
/// - anysearch: always true (anysearch.ts:114-116).
/// - serply, serpbase, xcrawl, querit, searchinfinity, search1api, valyu,
///   bocha: `hasCredentialSource(loadConfig().<id>ApiKey, process.env.<ENV>)`
///   (serply.ts:123-125, serpbase.ts:152-154, xcrawl.ts:64-66,
///   querit.ts:111-117, searchinfinity.ts:102-108, search1api.ts:91-97 with
///   `search1apiApiKey`/`SEARCH1API_KEY`, valyu.ts:115-117, bocha.ts:148-150),
///   i.e. `credential.has`. Unknown ids: false.
pub fn available(ctx: *const plugin.Ctx, config: *const api.Config, id: []const u8) anyerror!bool {
    if (std.mem.eql(u8, id, "anysearch")) return true;
    // { id, config key, env name }
    const rules = [_][3][]const u8{
        .{ "serply", "serplyApiKey", "SERPLY_API_KEY" },
        .{ "serpbase", "serpbaseApiKey", "SERPBASE_API_KEY" },
        .{ "xcrawl", "xcrawlApiKey", "XCRAWL_API_KEY" },
        .{ "querit", "queritApiKey", "QUERIT_API_KEY" },
        .{ "searchinfinity", "searchinfinityApiKey", "SEARCHINFINITY_API_KEY" },
        .{ "search1api", "search1apiApiKey", "SEARCH1API_KEY" },
        .{ "valyu", "valyuApiKey", "VALYU_API_KEY" },
        .{ "bocha", "bochaApiKey", "BOCHA_API_KEY" },
    };
    for (rules) |r| {
        if (!std.mem.eql(u8, r[0], id)) continue;
        // Non-string config normalizes to "no source" (credential-source.ts:84-88).
        const configured: ?[]const u8 = if (config.setting(r[1])) |v| switch (v) {
            .string => |s| s,
            else => null,
        } else null;
        const environment = try ctx.env.getOwned(ctx.alloc, r[2]);
        defer if (environment) |e| ctx.alloc.free(e);
        return credential.has(configured, environment);
    }
    return false;
}

const Provider = enum { serply, serpbase, xcrawl, anysearch, querit, searchinfinity, search1api, valyu, bocha };

pub fn search(ctx: *const plugin.Ctx, config: *const api.Config, id: []const u8, query: []const u8, opts: api.Options) anyerror!api.Outcome {
    const provider: Provider = std.meta.stringToEnum(Provider, id) orelse return .{ .failed = .{ .kind = .unsupported, .message = try std.fmt.allocPrint(ctx.alloc, "{s} search failed (unsupported): the package backend is not ported.", .{api.label(id)}) } };

    var arena_state = std.heap.ArenaAllocator.init(ctx.alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var call: Call = .{ .ctx = ctx, .arena = arena, .id = id, .provider = provider, .opts = opts };
    // std.Io.Writer.Allocating reports its OOM as WriteFailed; surface it as OOM.
    return call.run(config, query) catch |err| switch (err) {
        error.WriteFailed => error.OutOfMemory,
        else => err,
    };
}

/// A provider failure built in the arena; `Call.run` copies it out.
const Fail = struct { kind: Kind, message: []const u8 };

const Item = struct { title: []const u8, url: []const u8, snippet: []const u8 };

const Step = union(enum) { ok: []const Item, failed: Fail };

// Indexed by `Provider`.
const env_names = [_][]const u8{ "SERPLY_API_KEY", "SERPBASE_API_KEY", "XCRAWL_API_KEY", "ANYSEARCH_API_KEY", "QUERIT_API_KEY", "SEARCHINFINITY_API_KEY", "SEARCH1API_KEY", "VALYU_API_KEY", "BOCHA_API_KEY" };
const config_keys = [_][]const u8{ "serplyApiKey", "serpbaseApiKey", "xcrawlApiKey", "anysearchApiKey", "queritApiKey", "searchinfinityApiKey", "search1apiApiKey", "valyuApiKey", "bochaApiKey" };
/// The `provider` each source hands `resolveCredential`.
const credential_names = [_][]const u8{ "Serply", "SerpBase", "XCrawl", "AnySearch", "Querit", "Searchinfinity", "Search1API", "Valyu", "Bocha" };
/// The prefix of each newer source's own error texts.
fn apiName(p: Provider) []const u8 {
    return switch (p) {
        .anysearch => "AnySearch API",
        .querit => "Querit Search API",
        .searchinfinity => "Searchinfinity Search API",
        // search1api.ts:130-146 passes the label "Search" to its error texts.
        .search1api => "Search1API Search API",
        .valyu => "Valyu API",
        .bocha => "Bocha API",
        else => "",
    };
}
fn timeoutFor(p: Provider) u64 {
    return switch (p) {
        .anysearch, .searchinfinity => 30_000,
        else => 60_000,
    };
}
const timeout_ms: u64 = 60_000;
const max_body: usize = 4 * 1024 * 1024;

const Call = struct {
    ctx: *const plugin.Ctx,
    arena: Allocator,
    id: []const u8,
    provider: Provider,
    opts: api.Options,
    key: []const u8 = "",

    fn run(self: *Call, config: *const api.Config, query: []const u8) !api.Outcome {
        const outcome = try self.perform(config, query);
        const alloc = self.ctx.alloc;
        switch (outcome) {
            .failed => |f| return .{ .failed = .{ .kind = f.kind, .message = try alloc.dupe(u8, f.message) } },
            .ok => |items| return own(alloc, self.id, items),
        }
    }

    fn perform(self: *Call, config: *const api.Config, query: []const u8) !Step {
        const a = self.arena;
        const at = @intFromEnum(self.provider);
        // `loadConfig().<id>ApiKey` from the borrowed live settings (a
        // non-string value normalizes to "no configured source"), copied into
        // the arena; the env value is read exactly through `getOwned`.
        const configured: ?[]const u8 = if (config.setting(config_keys[at])) |v| switch (v) {
            .string => |s| try a.dupe(u8, s),
            else => null,
        } else null;
        const environment = try self.ctx.env.getOwned(a, env_names[at]);
        const resolved = try credential.resolve(self.ctx, a, credential_names[at], configured, environment);
        const key = switch (resolved) {
            .failed => |msg| return fail(.credential, msg),
            .value => |v| v orelse "",
        };
        // anysearch.ts:62-68: no key is fine, the request just has no Bearer.
        if (key.len == 0 and self.provider != .anysearch) return fail(if (self.provider == .xcrawl) .unknown else .credential, try self.missing());
        self.key = key;

        const request = try self.build(config, query);
        if (self.ctx.canceled()) return fail(.aborted, try std.fmt.allocPrint(a, "{s} search was aborted", .{api.label(self.id)}));
        const http = self.ctx.http orelse return fail(.network, "the run has no HTTP transport");
        const reply = try http.fetch(a, request, self.ctx.cancel);
        const response = switch (reply) {
            .response => |r| r,
            .failed => |f| return switch (f.reason) {
                .aborted => fail(.aborted, try a.dupe(u8, f.message)),
                .timeout => switch (self.provider) {
                    .serply => fail(.network, "Serply request timed out after 60s"),
                    .serpbase => fail(.network, "SerpBase request timed out after 60s"),
                    .xcrawl => fail(.network, "XCrawl search request timed out after 60s"),
                    .querit => fail(.network, "Querit Search API request timed out after 60 seconds"),
                    // anysearch.ts:125-146 / searchinfinity.ts:166-182 /
                    // search1api.ts:135-146 / valyu.ts:143-158 / bocha.ts:174-189
                    // rethrow the fetch rejection of AbortSignal.timeout
                    // unchanged (Node 20: TimeoutError "The operation was
                    // aborted due to timeout"); gemini-search.ts:271-273,339-342
                    // classify "abort" as aborted.
                    .anysearch, .searchinfinity, .search1api, .valyu, .bocha => fail(.aborted, "The operation was aborted due to timeout"),
                },
                .network => fail(classifyText(f.message), try self.redact(f.message)),
            },
        };
        if (response.status < 200 or response.status > 299) return self.statusFailure(response.status, response.body);
        return switch (self.provider) {
            .serply => self.parseSerply(response.body),
            .serpbase => self.parseSerpbase(response.body),
            .xcrawl => self.parseXcrawl(response.body),
            .anysearch => self.parseAnysearch(response.body),
            .querit => self.parseQuerit(response.body),
            .searchinfinity => self.parseSearchinfinity(response.body),
            .search1api => self.parseSearch1api(response.body),
            .valyu => self.parseValyu(response.body),
            .bocha => self.parseBocha(response.body),
        };
    }

    /// `<api> returned invalid JSON: <V8 text>`.
    fn badJsonNext(self: *Call, body: []const u8) !Step {
        return fail(.invalid_response, try std.fmt.allocPrint(self.arena, "{s} returned invalid JSON: {s}", .{ apiName(self.provider), jsonErrorText(body) }));
    }

    /// A thrown provider message, classified like `classifyProviderError`
    /// (status from `error|status|http NNN` in the text) and redacted.
    fn thrown(self: *Call, message: []const u8) !Step {
        const red = try self.redact(message);
        return fail(classifyMessage(red), red);
    }

    fn parseAnysearch(self: *Call, body: []const u8) !Step {
        const root = (try self.parseJson(body)) orelse return self.badJsonNext(body);
        if (root != .object) return self.invalid("expected an object envelope", .{});
        const code = root.object.get("code");
        const zero = if (code) |c| switch (c) {
            .integer => |v| v == 0,
            .float => |v| v == 0,
            .number_string => |s| (std.fmt.parseFloat(f64, s) catch 1) == 0,
            else => false,
        } else false;
        if (!zero) return self.invalid("expected code 0", .{});
        const data = root.object.get("data") orelse return self.invalid("expected data object", .{});
        if (data != .object) return self.invalid("expected data object", .{});
        const results = data.object.get("results") orelse return self.invalid("expected data.results array", .{});
        if (results != .array) return self.invalid("expected data.results array", .{});
        const meta = data.object.get("metadata") orelse return self.invalid("expected data.metadata object", .{});
        if (meta != .object) return self.invalid("expected data.metadata object", .{});
        var out: std.ArrayList(Item) = .empty;
        for (results.array.items, 0..) |item, i| {
            if (item != .object) return self.invalid("expected data.results[{d}] object", .{i});
            const title = strictString(item, "title") orelse return self.invalid("expected data.results[{d}].title string", .{i});
            const url = strictString(item, "url") orelse return self.invalid("expected data.results[{d}].url string", .{i});
            const snippet = strictString(item, "snippet") orelse return self.invalid("expected data.results[{d}].snippet string", .{i});
            if (item.object.get("content")) |c| if (c != .string and c != .null) return self.invalid("expected data.results[{d}].content string", .{i});
            if (url.len == 0) return self.invalid("expected data.results[{d}].url to be non-empty", .{i});
            try out.append(self.arena, .{ .title = title, .url = url, .snippet = snippet });
        }
        return .{ .ok = out.items[0..@min(out.items.len, self.opts.num_results)] };
    }

    fn parseQuerit(self: *Call, body: []const u8) !Step {
        const root = (try self.parseJson(body)) orelse return self.badJsonNext(body);
        const a = self.arena;
        // assertApiSuccess: Number(error_code) must be exactly 200.
        const ec: ?Value = if (root == .object) root.object.get("error_code") else null;
        if (!(if (ec) |v| jsNumber(v) == 200 else false)) {
            const rendered: []const u8 = if (ec) |v| try jsString(a, v) else "unknown";
            const msg_v: ?Value = if (root == .object) root.object.get("error_msg") else null;
            const msg = if (msg_v != null and msg_v.? == .string) credential.trim(msg_v.?.string) else "";
            const text = if (msg.len != 0)
                try std.fmt.allocPrint(a, "Querit Search API returned error {s}: {s}", .{ rendered, msg })
            else
                try std.fmt.allocPrint(a, "Querit Search API returned error {s}", .{rendered});
            return self.thrown(text);
        }
        const shape = "Querit Search API returned an unexpected response shape";
        const results = root.object.get("results") orelse return self.thrown(shape);
        if (results != .object) return self.thrown(shape);
        const list = results.object.get("result") orelse return self.thrown(shape);
        if (list != .array) return self.thrown(shape);
        var out: std.ArrayList(Item) = .empty;
        for (list.array.items) |item| {
            if (item != .object) continue;
            const url = credential.trim(api.stringField(item, "url"));
            if (url.len == 0) continue;
            const title = credential.trim(api.stringField(item, "title"));
            try out.append(a, .{ .title = if (title.len != 0) title else url, .url = url, .snippet = try collapse(a, api.stringField(item, "snippet")) });
        }
        return .{ .ok = out.items };
    }

    fn parseSearchinfinity(self: *Call, body: []const u8) !Step {
        const root = (try self.parseJson(body)) orelse return self.badJsonNext(body);
        const a = self.arena;
        if (root == .object) if (root.object.get("ResponseMetadata")) |rm| if (rm == .object) if (rm.object.get("Error")) |be| if (be == .object) {
            const code_v = be.object.get("Code");
            const msg_v = be.object.get("Message");
            if (jsTruthy(code_v) or jsTruthy(msg_v)) {
                const code = if (code_v != null and code_v.? == .string and code_v.?.string.len != 0) code_v.?.string else "unknown";
                const msg = if (msg_v != null and msg_v.? == .string and msg_v.?.string.len != 0) msg_v.?.string else "unknown error";
                const cn_v = be.object.get("CodeN");
                // `typeof CodeN === "number"`: rendered like JS String(number).
                const code_n: ?Value = if (cn_v) |v| switch (v) {
                    .integer, .float => v,
                    else => null,
                } else null;
                const status = businessStatus(if (code_n) |v| jsNumber(v) else null, code, msg);
                const status_text: []const u8 = if (status) |s| try std.fmt.allocPrint(a, "{d}", .{s}) else "unknown";
                const label = if (code_n) |v| try std.fmt.allocPrint(a, "{s} {s}", .{ try jsString(a, v), code }) else code;
                return self.thrown(try std.fmt.allocPrint(a, "Searchinfinity Search API error {s}: {s} (code {s})", .{ status_text, msg, label }));
            }
        };
        const shape = "Searchinfinity Search API returned an unexpected response shape";
        const res = if (root == .object) root.object.get("Result") else null;
        const list = if (res != null and res.? == .object) res.?.object.get("WebResults") else null;
        if (list == null or list.? != .array) return self.thrown(shape);
        var out: std.ArrayList(Item) = .empty;
        for (list.?.array.items) |item| {
            if (item != .object) continue;
            const url = credential.trim(api.stringField(item, "Url"));
            if (url.len == 0) continue;
            const title = credential.trim(api.stringField(item, "Title"));
            const summary = try collapse(a, api.stringField(item, "Summary"));
            try out.append(a, .{
                .title = if (title.len != 0) title else url,
                .url = url,
                .snippet = if (summary.len != 0) summary else try collapse(a, api.stringField(item, "Snippet")),
            });
        }
        return .{ .ok = out.items };
    }

    /// search1api.ts:149-162 `mapSearchResults`: `results` must be an array (a
    /// non-array throws "<Search1API Search API> returned an unexpected response
    /// shape", which classifies as `unknown`); an item without a non-empty
    /// string `link` is dropped, `title` is trimmed and falls back to the url,
    /// and `snippet` is collapsed (`/\s+/g -> " "`) and trimmed. The list is not
    /// cut to `max_results` — the module does not do that.
    fn parseSearch1api(self: *Call, body: []const u8) !Step {
        const root = (try self.parseJson(body)) orelse return self.badJsonNext(body);
        const a = self.arena;
        const results = if (root == .object) root.object.get("results") else null;
        if (results == null or results.? != .array) return self.thrown("Search1API Search API returned an unexpected response shape");
        var out: std.ArrayList(Item) = .empty;
        for (results.?.array.items) |item| {
            if (item != .object) continue;
            const link = strictString(item, "link") orelse continue;
            const url = credential.trim(link);
            if (url.len == 0) continue;
            const raw_title = strictString(item, "title") orelse "";
            const title = credential.trim(raw_title);
            const raw_snippet = strictString(item, "snippet") orelse "";
            try out.append(a, .{
                .title = if (title.len != 0) title else url,
                .url = url,
                .snippet = try collapse(a, raw_snippet),
            });
        }
        return .{ .ok = out.items };
    }

    /// valyu.ts:131-141 `parseResponse`: the envelope must be an object with
    /// `success === true` and a `results` array; then :160-176 maps each entry:
    /// `text(url|title|content|description, limit)` is `replace(/\s+/g," ").trim()`
    /// cut to `limit`, the url must survive that, `title` falls back to
    /// `Source <n>`, the snippet prefers the (4000-cut) `content` over the
    /// (2500-cut) `description` and is cut to 2500 again, and the loop stops at
    /// `maxResults`.
    fn parseValyu(self: *Call, body: []const u8) !Step {
        const root = (try self.parseJson(body)) orelse return self.badJsonNext(body);
        if (root != .object) return self.invalid("expected an object envelope", .{});
        if (root.object.get("success")) |flag| {
            if (!(flag == .bool and flag.bool)) return self.invalid("expected success true", .{});
        } else return self.invalid("expected success true", .{});
        const results = root.object.get("results") orelse return self.invalid("expected results array", .{});
        if (results != .array) return self.invalid("expected results array", .{});
        const a = self.arena;
        var out: std.ArrayList(Item) = .empty;
        for (results.array.items) |entry| {
            if (entry != .object) continue;
            const url = try collapsedText(a, strictString(entry, "url"), null);
            if (url.len == 0) continue;
            const title = try collapsedText(a, strictString(entry, "title"), null);
            const content = try collapsedText(a, strictString(entry, "content"), valyu_max_content);
            const description = try collapsedText(a, strictString(entry, "description"), valyu_max_snippet);
            const snippet_source = if (content.len != 0) content else description;
            try out.append(a, .{
                .title = if (title.len != 0) title else try std.fmt.allocPrint(a, "Source {d}", .{out.items.len + 1}),
                .url = url,
                .snippet = sliceTo(snippet_source, valyu_max_snippet),
            });
            if (out.items.len >= self.opts.num_results) break;
        }
        return .{ .ok = out.items };
    }

    /// bocha.ts:125-147 `parseSearchResponse`: a `code` that `Number(code)` does
    /// not read as 200 is `<Bocha API returned invalid response: code <code>:
    /// <msg|"unknown error">>`, `data.webPages.value` must be an array, and each
    /// item takes `url|link|href`, `title|name` (falling back to the url) and
    /// `summary|snippet|description|content` through `firstString`
    /// (:70-75 — trimmed, non-empty). :193 then filters by domain and cuts to
    /// `numResults`, in that order.
    fn parseBocha(self: *Call, body: []const u8) !Step {
        const root = (try self.parseJson(body)) orelse return self.badJsonNext(body);
        if (root != .object) return self.invalid("expected an object envelope", .{});
        const a = self.arena;
        if (root.object.get("code")) |code| {
            if (jsNumber(code) != 200) {
                const raw = firstString(root, &.{"msg"}) orelse "unknown error";
                return self.invalid("code {s}: {s}", .{ try jsString(a, code), try self.redact(raw) });
            }
        }
        const data = root.object.get("data");
        const pages: ?Value = if (data != null and data.? == .object) data.?.object.get("webPages") else null;
        const items: ?Value = if (pages != null and pages.? == .object) pages.?.object.get("value") else null;
        if (items == null or items.? != .array) return self.invalid("missing data.webPages.value array", .{});
        const filter = try Filter.init(a, self.opts.domains);
        var out: std.ArrayList(Item) = .empty;
        for (items.?.array.items) |item| {
            if (item != .object) continue;
            const url = firstString(item, &.{ "url", "link", "href" }) orelse continue;
            try out.append(a, .{
                .title = firstString(item, &.{ "title", "name" }) orelse url,
                .url = url,
                .snippet = firstString(item, &.{ "summary", "snippet", "description", "content" }) orelse "",
            });
        }
        var kept: std.ArrayList(Item) = .empty;
        for (out.items) |item| {
            if (kept.items.len >= self.opts.num_results) break;
            if (try filter.allowsUrl(a, item.url)) try kept.append(a, item);
        }
        return .{ .ok = kept.items };
    }

    fn missing(self: *Call) ![]const u8 {        const path = try api.configPath(self.arena, self.ctx.env);
        return switch (self.provider) {
            .serply => std.fmt.allocPrint(self.arena, "Serply API key not found. Either:\n  1. Create {s} with {{ \"serplyApiKey\": \"your-key\" }}\n  2. Set SERPLY_API_KEY environment variable\nGet a key at https://serply.io", .{path}),
            .serpbase => std.fmt.allocPrint(self.arena, "SerpBase API key not found. Either:\n  1. Create {s} with {{ \"serpbaseApiKey\": \"your-key\" }}\n  2. Set SERPBASE_API_KEY environment variable\nGet a key at https://serpbase.dev", .{path}),
            .xcrawl => std.fmt.allocPrint(self.arena, "XCrawl search requires an API key. Set xcrawlApiKey in {s} or export XCRAWL_API_KEY. Get one at https://dash.xcrawl.com/", .{path}),
            .querit => std.fmt.allocPrint(self.arena, "Querit API key not found. Either:\n  1. Create {s} with {{ \"queritApiKey\": \"your-key\" }}\n  2. Set QUERIT_API_KEY environment variable\nCreate a key at https://www.querit.ai/en/dashboard/api-keys", .{path}),
            .searchinfinity => std.fmt.allocPrint(self.arena, "Searchinfinity API key not found. Either:\n  1. Create {s} with {{ \"searchinfinityApiKey\": \"your-key\" }}\n  2. Set SEARCHINFINITY_API_KEY environment variable\nCreate a key at https://console.byteplus.com/search-infinity/api-key", .{path}),
            .search1api => std.fmt.allocPrint(self.arena, "Search1API key not found. Either:\n  1. Create {s} with {{ \"search1apiApiKey\": \"your-key\" }}\n  2. Set SEARCH1API_KEY environment variable\nCreate a key at https://dashboard.search1api.com", .{path}),
            .valyu => std.fmt.allocPrint(self.arena, "Valyu API key not found. Either:\n  1. Create {s} with {{ \"valyuApiKey\": \"your-key\" }}\n  2. Set VALYU_API_KEY environment variable\nGet a key at https://platform.valyu.ai", .{path}),
            .bocha => std.fmt.allocPrint(self.arena, "Bocha API key not found. Either:\n  1. Create {s} with {{ \"bochaApiKey\": \"your-key\" }}\n  2. Set BOCHA_API_KEY environment variable\nCreate a key at https://open.bochaai.com/", .{path}),
            .anysearch => unreachable, // a missing anysearch key is not an error
        };
    }

    fn build(self: *Call, config: *const api.Config, query: []const u8) !plugin.Http.Request {
        const a = self.arena;
        const n = self.opts.num_results;
        switch (self.provider) {
            .serply => {
                const q = try buildQuery(a, query, self.opts.domains);
                const num = if (self.opts.domains.len != 0) @min(20, n + 5) else n;
                var url: std.Io.Writer.Allocating = .init(a);
                try url.writer.print("{s}?q={s}&num={d}", .{ config.baseFor(self.id, "https://api.serply.io/v1/search"), try api.percentEncode(a, q), num });
                if (self.opts.recency.tbs()) |tbs| try url.writer.print("&tbs={s}", .{try api.percentEncode(a, tbs)});
                const headers = try a.dupe(plugin.Http.Header, &.{
                    .{ .name = "Accept", .value = "application/json" },
                    .{ .name = "X-Api-Key", .value = self.key },
                });
                return .{ .url = try url.toOwnedSlice(), .headers = headers, .max_redirects = 0, .max_body = max_body, .timeout_ms = timeout_ms };
            },
            .serpbase => {
                const q = try buildQuery(a, query, self.opts.domains);
                var url: std.Io.Writer.Allocating = .init(a);
                try url.writer.print("{s}?q={s}&api_key={s}&num={d}", .{
                    config.baseFor(self.id, "https://api.serpbase.dev/google/search"),
                    try api.percentEncode(a, q),
                    try api.percentEncode(a, self.key),
                    std.math.clamp(n, 1, 20),
                });
                if (self.opts.recency.tbs()) |tbs| try url.writer.print("&tbs={s}", .{try api.percentEncode(a, tbs)});
                const headers = try a.dupe(plugin.Http.Header, &.{.{ .name = "Accept", .value = "application/json" }});
                return .{ .url = try url.toOwnedSlice(), .headers = headers, .max_redirects = 0, .max_body = max_body, .timeout_ms = timeout_ms };
            },
            .xcrawl => {
                const headers = try a.dupe(plugin.Http.Header, &.{
                    .{ .name = "Authorization", .value = try std.fmt.allocPrint(a, "Bearer {s}", .{self.key}) },
                    .{ .name = "Content-Type", .value = "application/json" },
                });
                return .{
                    .url = config.baseFor(self.id, xcrawl_url),
                    .method = .post,
                    .body = try api.jsonBody(a, &.{ .{ .key = "engine", .string = "google_search" }, .{ .key = "q", .string = query } }),
                    .headers = headers,
                    .max_redirects = 0,
                    .max_body = max_body,
                    .timeout_ms = timeout_ms,
                };
            },
            .anysearch => {
                var headers: std.ArrayList(plugin.Http.Header) = .empty;
                if (self.key.len != 0) try headers.append(a, .{ .name = "Authorization", .value = try std.fmt.allocPrint(a, "Bearer {s}", .{self.key}) });
                try headers.append(a, .{ .name = "Content-Type", .value = "application/json" });
                const body = try api.jsonBody(a, &.{ .{ .key = "query", .string = query }, .{ .key = "max_results", .number = n } });
                return self.post(config, anysearch_url, headers.items, body);
            },
            .querit => {
                const split = try splitDomains(a, self.opts.domains, null);
                var out: std.Io.Writer.Allocating = .init(a);
                const w = &out.writer;
                try w.writeAll("{\"query\":");
                try api.writeJsonString(w, query);
                try w.print(",\"count\":{d}", .{n});
                const date: ?[]const u8 = switch (self.opts.recency) {
                    .day => "d1",
                    .week => "w1",
                    .month => "m1",
                    .year => "y1",
                    else => null,
                };
                const has_sites = split.include.len != 0 or split.exclude.len != 0;
                if (has_sites or date != null) {
                    try w.writeAll(",\"filters\":{");
                    if (has_sites) {
                        try w.writeAll("\"sites\":{");
                        if (split.include.len != 0) try writeList(w, "include", split.include);
                        if (split.exclude.len != 0) {
                            if (split.include.len != 0) try w.writeByte(',');
                            try writeList(w, "exclude", split.exclude);
                        }
                        try w.writeByte('}');
                    }
                    if (date) |d| {
                        if (has_sites) try w.writeByte(',');
                        try w.print("\"timeRange\":{{\"date\":\"{s}\"}}", .{d});
                    }
                    try w.writeByte('}');
                }
                try w.writeByte('}');
                const headers = try a.dupe(plugin.Http.Header, &.{
                    .{ .name = "Authorization", .value = try std.fmt.allocPrint(a, "Bearer {s}", .{self.key}) },
                    .{ .name = "Accept", .value = "application/json" },
                    .{ .name = "Content-Type", .value = "application/json" },
                });
                return self.post(config, querit_url, headers, try out.toOwnedSlice());
            },
            .searchinfinity => {
                const split = try splitDomains(a, self.opts.domains, 5);
                var out: std.Io.Writer.Allocating = .init(a);
                const w = &out.writer;
                try w.writeAll("{\"Query\":");
                try api.writeJsonString(w, query);
                try w.print(",\"Count\":{d}", .{n});
                if (split.include.len != 0 or split.exclude.len != 0) {
                    try w.writeAll(",\"Filter\":{");
                    if (split.include.len != 0) {
                        try w.writeAll("\"Sites\":");
                        try api.writeJsonString(w, try std.mem.join(a, "|", split.include));
                    }
                    if (split.exclude.len != 0) {
                        if (split.include.len != 0) try w.writeByte(',');
                        try w.writeAll("\"BlockHosts\":");
                        try api.writeJsonString(w, try std.mem.join(a, "|", split.exclude));
                    }
                    try w.writeByte('}');
                }
                const range: ?[]const u8 = switch (self.opts.recency) {
                    .day => "OneDay",
                    .week => "OneWeek",
                    .month => "OneMonth",
                    .year => "OneYear",
                    else => null,
                };
                if (range) |r| try w.print(",\"TimeRange\":\"{s}\"", .{r});
                try w.writeByte('}');
                const headers = try a.dupe(plugin.Http.Header, &.{
                    .{ .name = "Authorization", .value = try std.fmt.allocPrint(a, "Bearer {s}", .{self.key}) },
                    .{ .name = "Content-Type", .value = "application/json" },
                });
                return self.post(config, searchinfinity_url, headers, try out.toOwnedSlice());
            },
            .search1api => {
                // search1api.ts:118-127 `buildSearchBody`, key order included:
                // `crawl_results` is `includeContent ? numResults : 0`, the site
                // lists are the normalized `domainFilter` (include first) and
                // `time_range` is `recencyFilter` verbatim. :178-184 sends
                // `Authorization: Bearer` + `Content-Type` with a 60s bound.
                const split = try splitDomains(a, self.opts.domains, null);
                var out: std.Io.Writer.Allocating = .init(a);
                const w = &out.writer;
                try w.writeAll("{\"query\":");
                try api.writeJsonString(w, query);
                try w.print(",\"max_results\":{d},\"crawl_results\":{d}", .{ n, if (self.opts.include_content) n else 0 });
                if (split.include.len != 0) {
                    try w.writeByte(',');
                    try writeList(w, "include_sites", split.include);
                }
                if (split.exclude.len != 0) {
                    try w.writeByte(',');
                    try writeList(w, "exclude_sites", split.exclude);
                }
                if (self.opts.recency.name()) |range| try w.print(",\"time_range\":\"{s}\"", .{range});
                try w.writeByte('}');
                const headers = try a.dupe(plugin.Http.Header, &.{
                    .{ .name = "Authorization", .value = try std.fmt.allocPrint(a, "Bearer {s}", .{self.key}) },
                    .{ .name = "Content-Type", .value = "application/json" },
                });
                return self.post(config, search1api_url, headers, try out.toOwnedSlice());
            },
            .valyu => {
                // valyu.ts:139: `{"query","max_num_results",...mapDomainFilter,
                // ...start_date}`; mapDomainFilter adds `included_sources` then
                // `excluded_sources`, each only when non-empty (:76-92), and the
                // key set of :178-181 is `x-api-key`, `Content-Type`, `Accept`.
                const split = try splitDomains(a, self.opts.domains, null);
                var out: std.Io.Writer.Allocating = .init(a);
                const w = &out.writer;
                try w.writeAll("{\"query\":");
                try api.writeJsonString(w, query);
                try w.print(",\"max_num_results\":{d}", .{n});
                if (split.include.len != 0) {
                    try w.writeByte(',');
                    try writeList(w, "included_sources", split.include);
                }
                if (split.exclude.len != 0) {
                    try w.writeByte(',');
                    try writeList(w, "excluded_sources", split.exclude);
                }
                if (recencyDays(self.opts.recency)) |days| {
                    try w.print(",\"start_date\":\"{s}\"", .{try isoDate(a, self.ctx.now_ms - days * std.time.ms_per_day)});
                }
                try w.writeByte('}');
                const headers = try a.dupe(plugin.Http.Header, &.{
                    .{ .name = "x-api-key", .value = self.key },
                    .{ .name = "Content-Type", .value = "application/json" },
                    .{ .name = "Accept", .value = "application/json" },
                });
                return self.post(config, valyu_url, headers, try out.toOwnedSlice());
            },
            .bocha => {
                // bocha.ts:113-115 `normalizeCount` (1..20), :106-111
                // `mapFreshness` (always a word, "noLimit" for none) and :170:
                // `{"query","count","freshness","summary":true}` with
                // `Authorization: Bearer`, `Content-Type`, `Accept`.
                var out: std.Io.Writer.Allocating = .init(a);
                const w = &out.writer;
                try w.writeAll("{\"query\":");
                try api.writeJsonString(w, query);
                try w.print(",\"count\":{d},\"freshness\":\"{s}\",\"summary\":true", .{ std.math.clamp(n, 1, 20), bochaFreshness(self.opts.recency) });
                try w.writeByte('}');
                const headers = try a.dupe(plugin.Http.Header, &.{
                    .{ .name = "Authorization", .value = try std.fmt.allocPrint(a, "Bearer {s}", .{self.key}) },
                    .{ .name = "Content-Type", .value = "application/json" },
                    .{ .name = "Accept", .value = "application/json" },
                });
                return self.post(config, bocha_url, headers, try out.toOwnedSlice());
            },
        }
    }

    fn post(self: *Call, config: *const api.Config, default_url: []const u8, headers: []const plugin.Http.Header, body: []const u8) plugin.Http.Request {
        return .{
            .url = config.baseFor(self.id, default_url),
            .method = .post,
            .body = body,
            .headers = headers,
            .max_redirects = 0,
            .max_body = max_body,
            .timeout_ms = timeoutFor(self.provider),
        };
    }

    /// `redactCredential`: every occurrence of the key becomes `[redacted]`.
    fn redact(self: *Call, text: []const u8) ![]const u8 {
        if (self.key.len == 0) return self.arena.dupe(u8, text);
        return std.mem.replaceOwned(u8, self.arena, text, self.key, "[redacted]");
    }

    fn clipped(self: *Call, body: []const u8) ![]const u8 {
        const red = try self.redact(std.mem.trim(u8, body, " \t\r\n"));
        return red[0..@min(red.len, 300)];
    }

    fn statusFailure(self: *Call, status: u16, body: []const u8) !Step {
        const a = self.arena;
        const message = switch (self.provider) {
            .serply => try std.fmt.allocPrint(a, "Serply error {d}: {s}", .{ status, try self.clipped(body) }),
            .serpbase => try std.fmt.allocPrint(a, "SerpBase API error {d}: {s}", .{ status, try self.clipped(body) }),
            .xcrawl => blk: {
                var detail = try self.clipped(body);
                if (try self.parseJson(body)) |root| {
                    const msg = api.firstOf(root, &.{ "message", "error" });
                    if (std.mem.trim(u8, msg, " \t\r\n").len != 0) detail = try self.redact(msg);
                }
                break :blk try std.fmt.allocPrint(a, "XCrawl API error ({d}): {s}", .{ status, detail });
            },
            .anysearch, .querit, .searchinfinity, .search1api, .valyu, .bocha => try std.fmt.allocPrint(a, "{s} error {d}: {s}", .{ apiName(self.provider), status, try self.clipped(body) }),
        };
        return fail(classify(status, message), message);
    }

    fn parseJson(self: *Call, body: []const u8) !?Value {
        return std.json.parseFromSliceLeaky(Value, self.arena, body, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
    }

    fn invalid(self: *Call, comptime fmt: []const u8, args: anytype) !Step {
        const prefix = switch (self.provider) {
            .serply => "Serply returned invalid response: ",
            .serpbase => "SerpBase API returned invalid response: ",
            .xcrawl => "XCrawl API returned invalid response: ",
            .anysearch => "AnySearch API returned invalid response: ",
            .querit => "Querit Search API returned invalid response: ",
            .searchinfinity => "Searchinfinity Search API returned invalid response: ",
            .search1api => "Search1API Search API returned invalid response: ",
            .valyu => "Valyu API returned invalid response: ",
            .bocha => "Bocha API returned invalid response: ",
        };
        return fail(.invalid_response, try std.fmt.allocPrint(self.arena, "{s}" ++ fmt, .{prefix} ++ args));
    }

    fn badJson(self: *Call, body: []const u8) !Step {
        const detail = try self.redact(jsonErrorText(body));
        return switch (self.provider) {
            .serply => fail(.invalid_response, try std.fmt.allocPrint(self.arena, "Serply returned invalid JSON: {s}", .{detail})),
            .serpbase => fail(.invalid_response, try std.fmt.allocPrint(self.arena, "SerpBase API returned invalid JSON: {s}", .{detail})),
            .xcrawl => self.invalid("response body is not valid JSON: {s}", .{detail}),
            .anysearch, .querit, .searchinfinity, .search1api, .valyu, .bocha => self.badJsonNext(body),
        };
    }

    fn parseSerply(self: *Call, body: []const u8) !Step {
        const root = (try self.parseJson(body)) orelse return self.badJson(body);
        if (root != .object) return self.invalid("expected an object envelope", .{});
        if (root.object.get("detail")) |detail| {
            if (detail == .string) {
                const text = std.mem.trim(u8, detail.string, " \t\r\n");
                if (text.len != 0) return self.invalid("{s}", .{try self.redact(text)});
            }
        }
        const list = root.object.get("results") orelse return self.invalid("expected results array", .{});
        if (list != .array) return self.invalid("expected results array", .{});
        const filter = try Filter.init(self.arena, self.opts.domains);
        var out: std.ArrayList(Item) = .empty;
        for (list.array.items) |item| {
            if (out.items.len >= self.opts.num_results) break;
            if (item != .object) continue;
            const link = api.stringField(item, "link");
            const parsed = whatwg.parse(self.arena, link) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            if (!std.mem.eql(u8, parsed.scheme, "http") and !std.mem.eql(u8, parsed.scheme, "https")) continue;
            if (!filter.allows(parsed.hostname())) continue;
            const title = std.mem.trim(u8, api.stringField(item, "title"), " \t\r\n");
            try out.append(self.arena, .{
                .title = if (title.len != 0) title else try std.fmt.allocPrint(self.arena, "Source {d}", .{out.items.len + 1}),
                .url = try parsed.hrefAlloc(self.arena),
                .snippet = api.stringField(item, "description"),
            });
        }
        return .{ .ok = out.items };
    }

    fn parseSerpbase(self: *Call, body: []const u8) !Step {
        const root = (try self.parseJson(body)) orelse return self.badJson(body);
        if (root != .object) return self.invalid("expected an object envelope", .{});
        if (root.object.get("error")) |err_value| {
            if (err_value == .string) {
                const msg = try self.redact(err_value.string);
                if (root.object.get("status")) |status| {
                    const s: ?[]const u8 = switch (status) {
                        .integer => |v| try std.fmt.allocPrint(self.arena, "{d}", .{v}),
                        .float => |v| try std.fmt.allocPrint(self.arena, "{d}", .{v}),
                        .string => |v| v,
                        else => null,
                    };
                    if (s) |text| return self.invalid("{s} (status {s})", .{ msg, text });
                }
                return self.invalid("{s}", .{msg});
            }
        }
        const list: []const Value = blk: {
            for ([_][]const u8{ "organic_results", "organic", "results" }) |name| {
                if (root.object.get(name)) |v| if (v == .array) break :blk v.array.items;
            }
            return self.invalid("expected organic_results array", .{});
        };
        const filter = try Filter.init(self.arena, self.opts.domains);
        const cap = std.math.clamp(self.opts.num_results, 1, 20);
        var out: std.ArrayList(Item) = .empty;
        for (list) |item| {
            if (out.items.len >= cap) break;
            if (item != .object) continue;
            const url = api.firstOf(item, &.{ "link", "url" });
            if (url.len == 0) continue;
            if (!try filter.allowsUrl(self.arena, url)) continue;
            const title = api.stringField(item, "title");
            const blank = std.mem.trim(u8, title, " \t\r\n").len == 0;
            try out.append(self.arena, .{
                .title = if (!blank) title else try std.fmt.allocPrint(self.arena, "Source {d}", .{out.items.len + 1}),
                .url = url,
                .snippet = api.firstOf(item, &.{ "snippet", "description" }),
            });
        }
        return .{ .ok = out.items };
    }

    fn parseXcrawl(self: *Call, body: []const u8) !Step {
        const root = (try self.parseJson(body)) orelse return self.badJson(body);
        if (root != .object) return self.invalid("expected an object envelope", .{});
        const meta = root.object.get("search_metadata") orelse return self.invalid("expected search_metadata object", .{});
        if (meta != .object) return self.invalid("expected search_metadata object", .{});
        if (meta.object.get("status")) |status| {
            const done = status == .string and std.mem.eql(u8, status.string, "completed");
            if (!done) {
                const shown = try std.json.Stringify.valueAlloc(self.arena, status, .{});
                return self.invalid("expected search_metadata.status \"completed\", got {s}", .{shown});
            }
        }
        const list = root.object.get("organic_results") orelse return self.invalid("expected organic_results array", .{});
        if (list != .array) return self.invalid("expected organic_results array", .{});
        var all: std.ArrayList(Item) = .empty;
        for (list.array.items, 0..) |item, i| {
            if (item != .object) return self.invalid("expected organic_results[{d}] object", .{i});
            const link_v = item.object.get("link");
            const link = if (link_v != null and link_v.? == .string) std.mem.trim(u8, link_v.?.string, " \t\r\n") else "";
            if (link.len == 0) return self.invalid("expected organic_results[{d}].link to be a non-empty string", .{i});
            const title = optString(item, "title") orelse return self.invalid("expected organic_results[{d}].title to be a string or null", .{i});
            const snippet = optString(item, "snippet") orelse return self.invalid("expected organic_results[{d}].snippet to be a string or null", .{i});
            const url = (try absolutize(self.arena, link)) orelse return self.invalid("expected organic_results[{d}].link to be a non-empty string", .{i});
            try all.append(self.arena, .{
                .title = if (std.mem.trim(u8, title, " \t\r\n").len != 0) title else url,
                .url = url,
                .snippet = snippet,
            });
        }
        const filter = try Filter.init(self.arena, self.opts.domains);
        var out: std.ArrayList(Item) = .empty;
        for (all.items) |item| {
            if (out.items.len >= self.opts.num_results) break;
            if (try filter.allowsUrl(self.arena, item.url)) try out.append(self.arena, item);
        }
        return .{ .ok = out.items };
    }
};

const xcrawl_url = "https://run.xcrawl.com/v1/serp";
const anysearch_url = "https://api.anysearch.com/v1/search";
const querit_url = "https://api.querit.ai/v1/search";
const searchinfinity_url = "https://torchlight.byteintlapi.com/search_api/web_search";
const search1api_url = "https://api.search1api.com/search";
const valyu_url = "https://api.valyu.ai/v1/search";
const bocha_url = "https://api.bochaai.com/v1/web-search";

/// valyu.ts:13-14.
const valyu_max_snippet: usize = 2_500;
const valyu_max_content: usize = 4_000;

/// valyu.ts:104-109 `recencyToStartDate`: the number of days each filter
/// subtracts from now.
fn recencyDays(recency: api.Recency) ?i64 {
    return switch (recency) {
        .none => null,
        .day => 1,
        .week => 7,
        .month => 30,
        .year => 365,
    };
}

/// bocha.ts:106-111 `mapFreshness`.
fn bochaFreshness(recency: api.Recency) []const u8 {
    return switch (recency) {
        .none => "noLimit",
        .day => "oneDay",
        .week => "oneWeek",
        .month => "oneMonth",
        .year => "oneYear",
    };
}

/// `new Date(ms).toISOString().slice(0, 10)`: the UTC calendar date of `ms`.
fn isoDate(a: Allocator, ms: i64) ![]const u8 {
    const civil = civilFromDays(@divFloor(ms, std.time.ms_per_day));
    // Unsigned fields: Zig's `{d:0>4}` prints a `+` for a signed positive.
    const year: u32 = @intCast(civil.year);
    return std.fmt.allocPrint(a, "{d:0>4}-{d:0>2}-{d:0>2}", .{ year, civil.month, civil.day });
}

const Civil = struct { year: i64, month: u8, day: u8 };

/// Days since 1970-01-01 to a proleptic Gregorian date (Howard Hinnant's
/// `civil_from_days`), so a date before 1970 still renders instead of trapping.
fn civilFromDays(days: i64) Civil {
    const z = days + 719468;
    const era = @divFloor(if (z >= 0) z else z - 146096, 146097);
    const doe = z - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const y = yoe + era * 400;
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const d = doy - @divFloor(153 * mp + 2, 5) + 1;
    const m = mp + (if (mp < 10) @as(i64, 3) else -9);
    return .{ .year = if (m <= 2) y + 1 else y, .month = @intCast(m), .day = @intCast(d) };
}

/// `text(value, limit)` (valyu.ts:113-115): a string is collapsed
/// (`/\s+/g -> " "`), trimmed and cut to `limit` (a UTF-16 `slice` in JS; here
/// the byte cut backs off to a UTF-8 boundary); anything else is `""`.
fn collapsedText(a: Allocator, value: ?[]const u8, limit: ?usize) ![]const u8 {
    const raw = value orelse return "";
    const collapsed = try collapse(a, raw);
    return if (limit) |max| sliceTo(collapsed, max) else collapsed;
}

/// `String.prototype.slice(0, max)`, backed off to a UTF-8 boundary.
fn sliceTo(text_in: []const u8, max: usize) []const u8 {
    if (text_in.len <= max) return text_in;
    var end = max;
    while (end > 0 and (text_in[end] & 0xC0) == 0x80) end -= 1;
    return text_in[0..end];
}

/// bocha.ts:70-75 `firstString`: the first value that is a non-empty string
/// after trimming, trimmed.
fn firstString(item: Value, keys: []const []const u8) ?[]const u8 {
    for (keys) |key| {
        const raw = strictString(item, key) orelse continue;
        const trimmed = credential.trim(raw);
        if (trimmed.len != 0) return trimmed;
    }
    return null;
}

const Split = struct { include: []const []const u8, exclude: []const []const u8 };

/// Normalized, deduped include/exclude hosts (leading `-` excludes); each list
/// capped at `cap` when given.
fn splitDomains(a: Allocator, domains: []const []const u8, cap: ?usize) !Split {
    var include: std.ArrayList([]const u8) = .empty;
    var exclude: std.ArrayList([]const u8) = .empty;
    for (domains) |raw| {
        const neg = std.mem.startsWith(u8, std.mem.trim(u8, raw, " \t\r\n"), "-");
        const host = (try normalizeDomain(a, raw)) orelse continue;
        const list = if (neg) &exclude else &include;
        if (contains(list.items, host)) continue;
        if (cap) |c| if (list.items.len >= c) continue;
        try list.append(a, host);
    }
    return .{ .include = include.items, .exclude = exclude.items };
}

fn writeList(w: *std.Io.Writer, key: []const u8, items: []const []const u8) !void {
    try api.writeJsonString(w, key);
    try w.writeAll(":[");
    for (items, 0..) |item, i| {
        if (i != 0) try w.writeByte(',');
        try api.writeJsonString(w, item);
    }
    try w.writeByte(']');
}

/// A string field; null when absent or another type (`typeof x !== "string"`).
fn strictString(item: Value, key: []const u8) ?[]const u8 {
    const v = item.object.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

/// JS truthiness of an optional JSON value.
fn jsTruthy(v: ?Value) bool {
    const x = v orelse return false;
    return switch (x) {
        .null => false,
        .bool => |b| b,
        .integer => |n| n != 0,
        .float => |f| f != 0 and !std.math.isNan(f),
        .number_string => |s| (std.fmt.parseFloat(f64, s) catch 1) != 0,
        .string => |s| s.len != 0,
        .array, .object => true,
    };
}

/// JS `Number(v)`; NaN for values that do not convert.
fn jsNumber(v: Value) f64 {
    return switch (v) {
        .null => 0,
        .bool => |b| if (b) 1 else 0,
        .integer => |n| @floatFromInt(n),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch std.math.nan(f64),
        .string => |s| blk: {
            const t = credential.trim(s);
            if (t.len == 0) break :blk 0;
            break :blk std.fmt.parseFloat(f64, t) catch std.math.nan(f64);
        },
        .array, .object => std.math.nan(f64),
    };
}

/// JS `String(v)` for the JSON values an error code can carry.
fn jsString(a: Allocator, v: Value) ![]const u8 {
    return switch (v) {
        .null => "null",
        .bool => |b| if (b) "true" else "false",
        .integer => |n| try std.fmt.allocPrint(a, "{d}", .{n}),
        .float => |f| if (f == @trunc(f) and @abs(f) < 1e21)
            try std.fmt.allocPrint(a, "{d}", .{@as(i128, @intFromFloat(f))})
        else
            try std.fmt.allocPrint(a, "{d}", .{f}),
        .number_string, .string => |s| s,
        .array => "[array]",
        .object => "[object Object]",
    };
}

/// `.replace(/\s+/g, " ").trim()`.
fn collapse(a: Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var space = false;
    var i: usize = 0;
    while (i < text.len) {
        const size = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        const end = @min(text.len, i + size);
        const cp: ?u21 = if (size > 1) (std.unicode.utf8Decode(text[i..end]) catch null) else text[i];
        if (cp != null and credential.jsWhitespace(cp.?)) {
            space = true;
        } else {
            if (space and out.items.len != 0) try out.append(a, ' ');
            space = false;
            try out.appendSlice(a, text[i..end]);
        }
        i = end;
    }
    return out.items;
}

/// searchinfinity.ts `businessErrorStatus`.
fn businessStatus(code_n: ?f64, code: []const u8, message: []const u8) ?u16 {
    const n = code_n orelse -1;
    if (n == 700901 or std.mem.eql(u8, code, "invalid_api_key")) return 401;
    if (n == 700429 or std.mem.eql(u8, code, "700429")) return 429;
    if (n == 10400 or std.mem.eql(u8, code, "10400")) return 400;
    if (n == 10500 or std.mem.eql(u8, code, "10500")) return 500;
    if (n == 10403 or std.mem.eql(u8, code, "10403")) {
        var buf: [512]u8 = undefined;
        const len = @min(buf.len, message.len);
        const lower = std.ascii.lowerString(buf[0..len], message[0..len]);
        return if (any(lower, &.{ "quota", "exhaust" })) 429 else 403;
    }
    return null;
}

/// `providerErrorStatus`: `\b(?:error|status|http)\s+(\d{3})\b`, case-insensitive.
fn messageStatus(message: []const u8) ?u16 {
    var i: usize = 0;
    while (i < message.len) : (i += 1) {
        for ([_][]const u8{ "error", "status", "http" }) |word| {
            if (i + word.len > message.len) continue;
            if (!std.ascii.eqlIgnoreCase(message[i..][0..word.len], word)) continue;
            if (i > 0 and isWord(message[i - 1])) continue;
            var j = i + word.len;
            const ws_start = j;
            while (j < message.len and std.ascii.isWhitespace(message[j])) j += 1;
            if (j == ws_start or j + 3 > message.len) continue;
            const digits = message[j..][0..3];
            if (!std.ascii.isDigit(digits[0]) or !std.ascii.isDigit(digits[1]) or !std.ascii.isDigit(digits[2])) continue;
            if (j + 3 < message.len and isWord(message[j + 3])) continue;
            return std.fmt.parseInt(u16, digits, 10) catch null;
        }
    }
    return null;
}

fn isWord(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// `classifyProviderError` on a thrown message.
fn classifyMessage(message: []const u8) Kind {
    var buf: [512]u8 = undefined;
    const len = @min(buf.len, message.len);
    const lower = std.ascii.lowerString(buf[0..len], message[0..len]);
    if (any(lower, &.{ "key not found", "key missing", "credential resolution" })) return .credential;
    if (any(lower, &.{"abort"})) return .aborted;
    if (messageStatus(message)) |status| return classify(status, message);
    return classifyText(message);
}

fn fail(kind: Kind, message: []const u8) Step {
    return .{ .failed = .{ .kind = kind, .message = message } };
}

/// A string field, `""` for null/absent, and null when it has another type.
fn optString(item: Value, key: []const u8) ?[]const u8 {
    const v = item.object.get(key) orelse return "";
    return switch (v) {
        .string => |s| s,
        .null => "",
        else => null,
    };
}

/// `new URL(link, "https://run.xcrawl.com/v1/serp").href`, for the absolute,
/// scheme-relative and path forms the API returns.
fn absolutize(a: Allocator, link: []const u8) !?[]const u8 {
    const candidate: []const u8 = if (whatwg.parse(a, link)) |_|
        link
    else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => if (std.mem.startsWith(u8, link, "//"))
            try std.mem.concat(a, u8, &.{ "https:", link })
        else if (link[0] == '/')
            try std.mem.concat(a, u8, &.{ "https://run.xcrawl.com", link })
        else
            try std.mem.concat(a, u8, &.{ "https://run.xcrawl.com/v1/", link }),
    };
    const url = whatwg.parse(a, candidate) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return try url.hrefAlloc(a);
}

/// Text in the spirit of V8's JSON.parse message.
fn jsonErrorText(body: []const u8) []const u8 {
    if (std.mem.trim(u8, body, " \t\r\n").len == 0) return "Unexpected end of JSON input";
    return "Unexpected token in JSON";
}

/// `classifyProviderError` on a status we already know.
fn classify(status: u16, message: []const u8) Kind {
    return switch (status) {
        401, 403 => .auth,
        400, 422 => .invalid_request,
        402, 429 => .quota,
        408, 425 => .transient,
        else => if (status >= 500) .transient else classifyText(message),
    };
}

fn classifyText(message: []const u8) Kind {
    var buf: [512]u8 = undefined;
    const lower = std.ascii.lowerString(buf[0..@min(buf.len, message.len)], message[0..@min(buf.len, message.len)]);
    // gemini-search.ts:337-366, order preserved (status branches handled by `classify`).
    if (any(lower, &.{ "key not found", "key missing", "credential resolution" })) return .credential;
    if (any(lower, &.{"abort"})) return .aborted;
    if (any(lower, &.{ "rate limit", "quota", "too many requests" })) return .quota;
    if (any(lower, &.{ "unauthorized", "forbidden", "permission denied" })) return .auth;
    if (any(lower, &.{ "bad request", "invalid request" })) return .invalid_request;
    if (any(lower, &.{ "invalid json", "no parseable response", "no parseable results", "invalid response", "returned empty response", "no web_search_call" })) return .invalid_response;
    if (any(lower, &.{ "temporar", "service unavailable", "server error" })) return .transient;
    if (any(lower, &.{ "fetch failed", "network", "econnreset", "econnrefused", "enotfound", "etimedout", "timed out", "socket" })) return .network;
    return .unknown;
}

fn any(haystack: []const u8, needles: []const []const u8) bool {
    for (needles) |n| if (std.mem.indexOf(u8, haystack, n) != null) return true;
    return false;
}

/// `normalizeDomain`; null when the entry is not a usable domain.
pub fn normalizeDomain(a: Allocator, raw: []const u8) !?[]const u8 {
    var text = try std.ascii.allocLowerString(a, std.mem.trim(u8, raw, " \t\r\n"));
    while (text.len != 0 and text[0] == '-') text = text[1..];
    const has_scheme = std.mem.indexOf(u8, text, "://") != null;
    const href = if (has_scheme) text else try std.mem.concat(a, u8, &.{ "https://", text });
    const url = whatwg.parse(a, href) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const host = std.mem.trim(u8, url.hostname(), ".");
    if (host.len == 0 or !std.ascii.isAlphanumeric(host[0])) return null;
    for (host) |c| if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '.' or c == '-')) return null;
    const dot = std.mem.lastIndexOfScalar(u8, host, '.') orelse return null;
    const tld = host[dot + 1 ..];
    if (dot == 0 or tld.len < 2) return null;
    for (tld) |c| if (!std.ascii.isLower(c)) return null;
    return host;
}

const Filter = struct {
    include: []const []const u8,
    exclude: []const []const u8,

    fn init(a: Allocator, domains: []const []const u8) !Filter {
        var inc: std.ArrayList([]const u8) = .empty;
        var exc: std.ArrayList([]const u8) = .empty;
        for (domains) |raw| {
            const negative = std.mem.startsWith(u8, std.mem.trim(u8, raw, " \t\r\n"), "-");
            const d = (try normalizeDomain(a, raw)) orelse continue;
            const list = if (negative) &exc else &inc;
            if (!contains(list.items, d)) try list.append(a, d);
        }
        return .{ .include = inc.items, .exclude = exc.items };
    }

    fn matches(host: []const u8, d: []const u8) bool {
        if (std.mem.eql(u8, host, d)) return true;
        return host.len > d.len and std.mem.endsWith(u8, host, d) and host[host.len - d.len - 1] == '.';
    }

    fn allows(self: Filter, hostname: []const u8) bool {
        const host = std.mem.trim(u8, hostname, ".");
        for (self.exclude) |d| if (matches(host, d)) return false;
        if (self.include.len == 0) return true;
        for (self.include) |d| if (matches(host, d)) return true;
        return false;
    }

    fn allowsUrl(self: Filter, a: Allocator, url: []const u8) !bool {
        if (self.include.len == 0 and self.exclude.len == 0) return true;
        const parsed = whatwg.parse(a, url) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return false,
        };
        var lower: [256]u8 = undefined;
        const host = parsed.hostname();
        if (host.len > lower.len) return false;
        return self.allows(std.ascii.lowerString(&lower, host));
    }
};

fn contains(list: []const []const u8, item: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, item)) return true;
    return false;
}

/// `buildQuery`: one include → `q site:d`; several → `q (site:a OR site:b)`;
/// then ` -site:x` per exclude.
pub fn buildQuery(a: Allocator, query: []const u8, domains: []const []const u8) ![]const u8 {
    const filter = try Filter.init(a, domains);
    var out: std.Io.Writer.Allocating = .init(a);
    try out.writer.writeAll(query);
    if (filter.include.len == 1) {
        try out.writer.print(" site:{s}", .{filter.include[0]});
    } else if (filter.include.len > 1) {
        try out.writer.writeAll(" (");
        for (filter.include, 0..) |d, i| {
            if (i != 0) try out.writer.writeAll(" OR ");
            try out.writer.print("site:{s}", .{d});
        }
        try out.writer.writeAll(")");
    }
    for (filter.exclude) |d| try out.writer.print(" -site:{s}", .{d});
    return out.toOwnedSlice();
}

/// `formatSearchResultsAsAnswer`.
fn formatAnswer(a: Allocator, items: []const Item) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    for (items, 0..) |item, i| {
        if (i != 0) try out.writer.writeAll("\n\n");
        if (item.snippet.len != 0) try out.writer.print("{s}\n", .{item.snippet});
        try out.writer.print("Source: {s} ({s})", .{ item.title, item.url });
    }
    return out.toOwnedSlice() catch error.OutOfMemory;
}

/// Copies the arena items into a `ctx.alloc`-owned response, all or nothing.
fn own(alloc: Allocator, id: []const u8, items: []const Item) !api.Outcome {
    const results = try alloc.alloc(api.SearchResult, items.len);
    var done: usize = 0;
    errdefer {
        for (results[0..done]) |r| r.deinit(alloc);
        alloc.free(results);
    }
    for (items) |item| {
        const title = try alloc.dupe(u8, item.title);
        errdefer alloc.free(title);
        const url = try alloc.dupe(u8, item.url);
        errdefer alloc.free(url);
        results[done] = .{ .title = title, .url = url, .snippet = try alloc.dupe(u8, item.snippet) };
        done += 1;
    }
    const answer = try formatAnswer(alloc, items);
    return .{ .ok = .{ .provider = id, .answer = answer, .results = results } };
}
