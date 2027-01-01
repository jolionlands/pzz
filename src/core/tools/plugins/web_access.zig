//! Native port of the owner's `pi-web-access` 0.33.0 Pi package (row P23).
//!
//! The package registers four tools in this order — `web_search`,
//! `source_check`, `fetch_content`, `get_search_content`
//! (`tools/pwa_index.ts:1829`, `:2426`, `:2525`, `:2880`; `toolNames` at
//! `:248-251`) — and keeps what they produce for the session:
//!
//! * a **search** record holds one `QueryResultData` per query — the query, the
//!   provider's answer, its results and any error (`storage.ts:33-40`);
//! * a **fetch** record holds one `ExtractedContent` per URL — the URL, the
//!   title, the content and any error (`storage.ts:58-68`, `:44-54`);
//! * a **research** record holds the `source_check` artifact
//!   (`source-check.ts:41-54`).
//!
//! The package keys those records by `responseId` and mirrors them into the
//! session as `web-search-results` custom entries, with the fetched bodies in
//! `<config dir>/web-search-cache/<id>.json` (`storage.ts:10`, `:72-74`,
//! `:294-330`, `:481-500`; the directory rule is `utils.ts:12-40`). pz keeps the
//! same shapes in one store per run (`Store`) and does not write the session
//! entry or the disk cache yet: the parity doc lists both.
//!
//! Everything a model sees is the package's own text: the names, labels,
//! descriptions, prompt snippets, parameter schemas, result formats and error
//! strings are the ones `tools/pwa_index.ts` builds, with the same wording and
//! the same punctuation. The search backends live in `web_access_search.zig`,
//! the content extraction in `web_access_fetch.zig`.
const std = @import("std");
const iog = @import("iog");
const plugin = @import("../plugin.zig");
const providers = @import("web_access_search.zig");
const fetch_mod = @import("web_access_fetch.zig");
const page_query = @import("web_access_page_query.zig");
/// R-05: `web_search`'s `auto-summary` shares the curator's summary helpers
/// (`deterministicSummary`, the model list and the summary prompt).
const curator = @import("../../../app/web_access_curator.zig");
const json_strings = @import("../pi_args.zig");
const tools = @import("../../tools.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

/// The npm package the inventory's row P23 names (`pi-web-access 0.33.0`).
pub const package_name = "pi-web-access";

/// The tools the package registers, in the inventory's registration order.
pub const tool_names = [_][]const u8{ "web_search", "source_check", "fetch_content", "get_search_content" };

/// `getMaxInlineContentChars` (`index.ts:632-642`): 30000 by default.
pub const max_inline_content_chars: usize = 30000;

/// JavaScript string.length for the validated WTF-8 carrier used by retained content.
/// A supplementary scalar contributes two UTF-16 units; a lone surrogate contributes one.
pub fn utf16Length(text: []const u8) usize {
    var len: usize = 0;
    for (text) |byte| {
        if (byte & 0xc0 != 0x80) len += if (byte >= 0xf0) @as(usize, 2) else 1;
    }
    return len;
}

/// `storedContentSources` (`index.ts:1100-1104`): the tools a `responseId` can
/// come from, as the `get_search_content` description names them.
pub const stored_content_sources = "web_search, source_check, or fetch_content";

// ---------------------------------------------------------------------------
// The session's retained results.
// ---------------------------------------------------------------------------

pub const Kind = enum { search, fetched, research };

pub const QueryResult = struct {
    query: []u8,
    /// The provider's answer, `""` when it returned none.
    answer: []u8,
    /// The provider id, `""` when the query failed before a provider answered.
    provider: []u8,
    results: []providers.SearchResult,
    @"error": ?[]u8,

    pub fn deinit(self: QueryResult, alloc: Allocator) void {
        alloc.free(self.query);
        alloc.free(self.answer);
        alloc.free(self.provider);
        for (self.results) |result| result.deinit(alloc);
        alloc.free(self.results);
        if (self.@"error") |error_text| alloc.free(error_text);
    }
};

pub const UrlContent = struct {
    url: []u8,
    title: []u8,
    content: []u8,
    @"error": ?[]u8,

    pub fn deinit(self: UrlContent, alloc: Allocator) void {
        alloc.free(self.url);
        alloc.free(self.title);
        alloc.free(self.content);
        if (self.@"error") |error_text| alloc.free(error_text);
    }
};

pub const Record = struct {
    id: []u8,
    kind: Kind,
    at_ms: i64,
    queries: []QueryResult = &.{},
    urls: []UrlContent = &.{},
    /// The `source_check` artifact, serialized.
    artifact: ?[]u8 = null,
    /// The store's list of records that left it while a call could read them.
    retired: ?*Record = null,

    pub fn deinit(self: Record, alloc: Allocator) void {
        alloc.free(self.id);
        for (self.queries) |query| query.deinit(alloc);
        alloc.free(self.queries);
        for (self.urls) |url| url.deinit(alloc);
        alloc.free(self.urls);
        if (self.artifact) |artifact| alloc.free(artifact);
    }
};

/// One run's retained results, keyed by their `responseId`.
///
/// The package's in-memory map is unbounded for a session; its fetched-content
/// cache caps itself at `maxEntries: 128` (`storage.ts:16`). pz keeps 128
/// records and evicts the oldest, so a long run cannot grow without bound.
///
/// The tools of one batch run in parallel, so `mu` guards the list, and `retain`
/// holds it until the run's mirror of the record is written: two fetches that
/// end together are kept, and saved, one after the other.
///
/// A call works with pointers to records long after the lock is gone. It says
/// so with `enter` and `leave`: a record that another call pushes out of the
/// list in between is freed when the last reader has left.
pub const Store = struct {
    alloc: Allocator,
    mu: std.Io.Mutex = .init,
    readers: u32 = 0,
    retired: ?*Record = null,
    github_cache: @import("web_access_github.zig").Cache = .{},
    records: std.ArrayList(*Record) = .empty,
    /// The provider endpoints `setBaseOwned` copied: they belong to the store
    /// and are released with it.
    owned_bases: std.ArrayList([]u8) = .empty,
    /// The endpoints and the config path the backends use. A test points a
    /// provider at its loopback stub here.
    config: providers.Config = .{},
    /// P23 part B: the run's mirror of a new record — the
    /// `web-search-results` session entry and the fetched-content cache
    /// (`app/web_access_cmds.zig`). Null for a run with no session file.
    on_retain: ?OnRetain = null,

    pub const OnRetain = struct {
        context: ?*const anyopaque = null,
        func: *const fn (context: ?*const anyopaque, record: *const Record) void,
    };

    pub const max_records: usize = 128;

    pub fn init(alloc: Allocator) Store {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *Store) void {
        self.github_cache.deinit(self.alloc);
        self.freeRetired();
        for (self.records.items) |record| {
            record.deinit(self.alloc);
            self.alloc.destroy(record);
        }
        self.records.deinit(self.alloc);
        for (self.owned_bases.items) |base| self.alloc.free(base);
        self.owned_bases.deinit(self.alloc);
        self.* = undefined;
    }

    /// Sets a provider's endpoint from a value that belongs to the store from
    /// now on.
    ///
    /// `config.setBase` borrows its string, which is right for a value the
    /// parsed `web-search.json` owns. An endpoint read from the environment is
    /// not owned by anyone: on Windows `plugin.Env`'s borrowed read hands out a
    /// thread-local buffer that the next read overwrites, so the store copies
    /// it and releases it in `deinit`.
    pub fn setBaseOwned(self: *Store, id: []const u8, url: []const u8) Allocator.Error!void {
        const copy = try self.alloc.dupe(u8, url);
        errdefer self.alloc.free(copy);
        try self.owned_bases.append(self.alloc, copy);
        self.config.setBase(id, copy);
    }

    /// Keeps `record` and returns the id it now answers to. The store owns the
    /// record; the id belongs to the store.
    pub fn retain(self: *Store, record: Record) Allocator.Error![]const u8 {
        self.hold();
        defer self.release();
        const kept = try self.keep(record);
        // `storeResult` + `pi.appendEntry` (`index.ts:1167-1176`): a new result
        // is also written to the session.
        if (self.on_retain) |hook| hook.func(hook.context, kept);
        return kept.id;
    }

    /// For a reader that walks `records` itself. The lock is not recursive: no
    /// other method of the store may be called before `release`.
    pub fn hold(self: *const Store) void {
        @constCast(&self.mu).lockUncancelable(iog.get());
    }

    pub fn release(self: *const Store) void {
        @constCast(&self.mu).unlock(iog.get());
    }

    /// Opens a stretch in which records, and the ids `retain` returned, stay
    /// readable whatever other calls do. Stretches may nest.
    pub fn enter(self: *const Store) void {
        self.hold();
        defer self.release();
        @constCast(self).readers += 1;
    }

    pub fn leave(self: *const Store) void {
        self.hold();
        defer self.release();
        const store = @constCast(self);
        store.readers -= 1;
        if (store.readers == 0) store.freeRetired();
    }

    /// Takes a record that left the list. The caller holds the lock.
    fn retire(self: *Store, record: *Record) void {
        record.retired = self.retired;
        self.retired = record;
        if (self.readers == 0) self.freeRetired();
    }

    fn freeRetired(self: *Store) void {
        while (self.retired) |record| {
            self.retired = record.retired;
            record.deinit(self.alloc);
            self.alloc.destroy(record);
        }
    }

    /// Keeps `record` without telling the session: `storedResults.set(id, data)`
    /// of `restoreFromSession` (`storage.ts:489-491`), whose records are already
    /// in the session. A record with an id the store holds replaces it, as a
    /// `Map.set` does, and keeps its place.
    pub fn adopt(self: *Store, record: Record) Allocator.Error![]const u8 {
        self.hold();
        defer self.release();
        return (try self.keep(record)).id;
    }

    fn keep(self: *Store, record: Record) Allocator.Error!*const Record {
        const owned = try self.alloc.create(Record);
        errdefer self.alloc.destroy(owned);
        owned.* = .{
            // The record's id moves into the store: one owner.
            .id = record.id,
            .kind = record.kind,
            .at_ms = record.at_ms,
            .queries = record.queries,
            .urls = record.urls,
            .artifact = record.artifact,
        };
        // On failure the record stays the caller's: nothing is freed here.
        for (self.records.items, 0..) |held, index| {
            if (!std.mem.eql(u8, held.id, owned.id)) continue;
            self.records.items[index] = owned;
            self.retire(held);
            return owned;
        }
        if (self.records.items.len >= max_records) {
            self.retire(self.records.orderedRemove(0));
        }
        try self.records.append(self.alloc, owned);
        return owned;
    }

    /// `storedResults.clear()` (`storage.ts:482`): every record goes.
    pub fn clear(self: *Store) void {
        self.hold();
        defer self.release();
        for (self.records.items) |record| self.retire(record);
        self.records.clearRetainingCapacity();
    }

    /// `deleteResult` (`storage.ts:427-445`): the record goes, and so does its
    /// id. Answers whether the store had it.
    pub fn delete(self: *Store, id: []const u8) bool {
        self.hold();
        defer self.release();
        for (self.records.items, 0..) |record, index| {
            if (!std.mem.eql(u8, record.id, id)) continue;
            self.retire(self.records.orderedRemove(index));
            return true;
        }
        return false;
    }

    /// Between `enter` and `leave` only, when other calls may run.
    pub fn find(self: *const Store, id: []const u8) ?*const Record {
        self.hold();
        defer self.release();
        for (self.records.items) |record| {
            if (std.mem.eql(u8, record.id, id)) return record;
        }
        return null;
    }

    /// Every retained id, comma-separated; `(none)` when empty.
    pub fn ids(self: *const Store, alloc: Allocator) ![]u8 {
        self.hold();
        defer self.release();
        if (self.records.items.len == 0) return alloc.dupe(u8, "(none)");
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        for (self.records.items, 0..) |record, i| {
            if (i != 0) try out.writer.writeAll(", ");
            try out.writer.writeAll(record.id);
        }
        return out.toOwnedSlice();
    }
};

/// `generateId` (`storage.ts:72-74`): the millisecond clock in base 36, then six
/// random base-36 characters.
pub fn generateId(alloc: Allocator, now_ms: i64) Allocator.Error![]u8 {
    const alphabet = "0123456789abcdefghijklmnopqrstuvwxyz";
    var buf: [24]u8 = undefined;
    var len: usize = 0;
    var value: u64 = @intCast(@max(now_ms, 0));
    var digits: [8]u8 = undefined;
    var count: usize = 0;
    while (value != 0) : (value /= 36) {
        digits[count] = alphabet[@intCast(value % 36)];
        count += 1;
    }
    if (count == 0) {
        digits[0] = '0';
        count = 1;
    }
    while (count > 0) {
        count -= 1;
        buf[len] = digits[count];
        len += 1;
    }
    var random: [6]u8 = undefined;
    var salt: u32 = nextSalt();
    for (&random) |*byte| {
        byte.* = @truncate(salt);
        salt = mix(salt);
    }
    for (random) |byte| {
        buf[len] = alphabet[byte % 36];
        len += 1;
    }
    return alloc.dupe(u8, buf[0..len]);
}

/// The six trailing characters `generateId` takes from `Math.random`
/// (`storage.ts:73`). Zig 0.17's `std.crypto` exposes no global generator to a
/// handler without an `Io`, so pz mixes a process counter instead: the id's
/// uniqueness comes from the clock either way.
var id_counter: std.atomic.Value(u32) = .init(0x9E3779B9);

fn nextSalt() u32 {
    const step = id_counter.fetchAdd(1, .monotonic);
    return mix(step *% 0x9E3779B9);
}

fn mix(value: u32) u32 {
    var x = value;
    x ^= x >> 16;
    x *%= 0x7FEB352D;
    x ^= x >> 15;
    x *%= 0x846CA68B;
    x ^= x >> 16;
    return x;
}

// ---------------------------------------------------------------------------
// Argument helpers.
// ---------------------------------------------------------------------------

fn argObject(args: Value) ?std.json.ObjectMap {
    return switch (args) {
        .object => |object| object,
        else => null,
    };
}

fn argString(args: Value, name: []const u8) ?[]const u8 {
    const object = argObject(args) orelse return null;
    const value = object.get(name) orelse return null;
    return switch (value) {
        .string => |text| text,
        else => null,
    };
}

fn argFloat(args: Value, name: []const u8) ?f64 {
    const object = argObject(args) orelse return null;
    const value = object.get(name) orelse return null;
    return switch (value) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .number_string => |text| std.fmt.parseFloat(f64, text) catch null,
        else => null,
    };
}

fn argNumberTruthy(args: Value, name: []const u8) bool {
    const number = argFloat(args, name) orelse return false;
    return number != 0 and !std.math.isNan(number);
}

fn argBool(args: Value, name: []const u8) ?bool {
    const object = argObject(args) orelse return null;
    const value = object.get(name) orelse return null;
    return switch (value) {
        .bool => |flag| flag,
        else => null,
    };
}

/// A string array, as `queries`, `domainFilter` and `findText` take one.
fn argStrings(alloc: Allocator, args: Value, name: []const u8) Allocator.Error!?[][]const u8 {
    const object = argObject(args) orelse return null;
    const value = object.get(name) orelse return null;
    const items = switch (value) {
        .array => |array| array.items,
        .string => |text| {
            const one = try alloc.alloc([]const u8, 1);
            one[0] = text;
            return one;
        },
        else => return null,
    };
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(alloc);
    for (items) |item| switch (item) {
        .string => |text| try out.append(alloc, text),
        else => {},
    };
    return try out.toOwnedSlice(alloc);
}

/// `expandQueryString` (`index.ts:422-444`): a JSON array written into `query`
/// is a list of queries; anything else is one query.
fn expandQueryString(alloc: Allocator, raw: []const u8) (Allocator.Error || error{LimitExceeded})![][]const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return &.{};
    if (trimmed[0] == '[') {
        var parse_arena = std.heap.ArenaAllocator.init(alloc);
        defer parse_arena.deinit();
        const arena = parse_arena.allocator();
        if (@import("../../session/pi_json.zig").parseLeaky(arena, trimmed, .{
            .input_encoding = .wtf8,
            .max_bytes = trimmed.len,
            .max_work_bytes = trimmed.len *| 16 +| 1024,
        })) |parsed| {
            if (parsed == .array and allQueryStrings(parsed.array.items)) {
                var out: std.ArrayList([]const u8) = .empty;
                errdefer {
                    for (out.items) |query| alloc.free(query);
                    out.deinit(alloc);
                }
                for (parsed.array.items) |item| switch (item) {
                    .string => |text| {
                        const clean = std.mem.trim(u8, text, " \t\r\n");
                        if (clean.len != 0) {
                            const owned = try alloc.dupe(u8, clean);
                            errdefer alloc.free(owned);
                            try out.append(alloc, owned);
                        }
                    },
                    else => {},
                };
                return out.toOwnedSlice(alloc);
            }
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.LimitExceeded => return error.LimitExceeded,
            else => {},
        }
    }
    const one = try alloc.alloc([]const u8, 1);
    errdefer alloc.free(one);
    one[0] = try alloc.dupe(u8, trimmed);
    return one;
}

/// `normalizeQueryList` (`index.ts:404-413`): non-strings and blank entries
/// drop out.
fn allQueryStrings(items: []const std.json.Value) bool {
    for (items) |item| if (item != .string) return false;
    return true;
}

fn normalizeQueries(alloc: Allocator, raw: []const []const u8) Allocator.Error![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |query| alloc.free(query);
        out.deinit(alloc);
    }
    for (raw) |entry| {
        const clean = std.mem.trim(u8, entry, " \t\r\n");
        if (clean.len == 0) continue;
        const owned = try alloc.dupe(u8, clean);
        errdefer alloc.free(owned);
        try out.append(alloc, owned);
    }
    return out.toOwnedSlice(alloc);
}

fn invalidArgs(ctx: *const plugin.Ctx, tool: []const u8) Allocator.Error!plugin.Outcome {
    const text = try std.fmt.allocPrint(ctx.alloc, "{s}: the arguments do not match the tool's schema", .{tool});
    return .{ .text = text, .is_err = true };
}

fn textOutcome(ctx: *const plugin.Ctx, comptime fmt: []const u8, args: anytype) Allocator.Error!plugin.Outcome {
    const text = try std.fmt.allocPrint(ctx.alloc, fmt, args);
    return .{ .text = text };
}

/// A result with `details`, the pair every tool of the package returns. Out
/// of memory propagates; `text` is freed first, as the outcome never forms.
fn resultOutcome(ctx: *const plugin.Ctx, text: []u8, details: anytype) Allocator.Error!plugin.Outcome {
    return resultOutcomeWith(ctx, text, details, .{});
}

/// `resultOutcome` with the writer's options: `fetch_content`'s single-URL
/// details omit a null optional field, the way the package's object spread
/// drops an `undefined` (`index.ts:2693-2716`).
fn resultOutcomeWith(ctx: *const plugin.Ctx, text: []u8, details: anytype, options: std.json.Stringify.Options) Allocator.Error!plugin.Outcome {
    const json = json_strings.projectedAlloc(ctx.alloc, details, options) catch |err| {
        ctx.alloc.free(text);
        return err;
    };
    return .{ .text = text, .details_json = json };
}

fn errorOutcome(ctx: *const plugin.Ctx, text: []u8, details: anytype) Allocator.Error!plugin.Outcome {
    var outcome = try resultOutcome(ctx, text, details);
    outcome.is_err = true;
    return outcome;
}

const ErrorDetails = struct { @"error": []const u8 };

// ---------------------------------------------------------------------------
// The tools' specs, with the package's own text.
// ---------------------------------------------------------------------------

/// `providerLabel(...)` joined by ", " over every allowed provider, the way
/// `web_search`'s description interpolates it (`index.ts:1833`).
const provider_labels_list = "OpenAI, Brave, Parallel, Parallel MCP, TinyFish, Search1API, Searchinfinity, Querit, Tavily, You.com, Firecrawl, Jina, SearXNG, DuckDuckGo, Perplexity, Gemini, Kimi, Exa, SERPdive, Kagi, Ollama, Anysearch, xAI, Mistral, Bright Data, SerpBase, SerpApi, Serper, Serply, Valyu, Bocha, XCrawl, Baizhi";

/// `allPolicyDescription` with the default allowed list (`index.ts:1083-1087`).
const all_policy_description = "all searches eligible allowed providers (OpenAI, Brave, Parallel, TinyFish, Search1API, Searchinfinity, Querit, Tavily, Firecrawl, Jina, SearXNG, Perplexity, Gemini, Exa, SERPdive, Kagi, Ollama, Bocha); explicit-only allowed providers (Parallel MCP, You.com, DuckDuckGo, Kimi, Anysearch, xAI, Mistral, Bright Data, SerpBase, SerpApi, Serper, Serply, Valyu, XCrawl, Baizhi) remain excluded";

const provider_schema = "{\"anyOf\":[{\"type\":\"string\",\"enum\":[\"auto\",\"all\",\"openai\",\"brave\",\"parallel\",\"parallel-mcp\",\"tinyfish\",\"search1api\",\"searchinfinity\",\"querit\",\"tavily\",\"you\",\"firecrawl\",\"jina\",\"searxng\",\"duckduckgo\",\"perplexity\",\"gemini\",\"kimi\",\"exa\",\"serpdive\",\"kagi\",\"ollama\",\"anysearch\",\"xai\",\"mistral\",\"brightdata\",\"serpbase\",\"serpapi\",\"serper\",\"serply\",\"valyu\",\"bocha\",\"xcrawl\",\"baizhi\"]},{\"type\":\"array\",\"items\":{\"type\":\"string\",\"enum\":[\"openai\",\"brave\",\"parallel\",\"parallel-mcp\",\"tinyfish\",\"search1api\",\"searchinfinity\",\"querit\",\"tavily\",\"you\",\"firecrawl\",\"jina\",\"searxng\",\"duckduckgo\",\"perplexity\",\"gemini\",\"kimi\",\"exa\",\"serpdive\",\"kagi\",\"ollama\",\"anysearch\",\"xai\",\"mistral\",\"brightdata\",\"serpbase\",\"serpapi\",\"serper\",\"serply\",\"valyu\",\"bocha\",\"xcrawl\",\"baizhi\"]},\"minItems\":1}],\"description\":" ++
    "\"Search provider or non-empty list of allowed providers to search simultaneously; " ++ all_policy_description ++ "; omit this field to use the configured provider, or use auto when none is configured\"}";

pub const search_schema_json = "{\"type\":\"object\",\"properties\":{" ++
    "\"query\":{\"type\":\"string\",\"description\":\"Single search query. For research tasks, prefer 'queries' with multiple varied angles instead.\"}," ++
    "\"queries\":{\"type\":\"array\",\"items\":{\"type\":\"string\"},\"description\":\"Multiple queries searched concurrently (up to three at a time), each returning source-linked search results or a provider answer. Prefer this for research — vary phrasing, scope, and angle across 2-4 queries to maximize coverage. Good: ['React vs Vue performance benchmarks 2026', 'React vs Vue developer experience comparison', 'React ecosystem size vs Vue ecosystem']. Bad: ['React vs Vue', 'React vs Vue comparison', 'React vs Vue review'] (too similar, redundant results).\"}," ++
    "\"numResults\":{\"type\":\"integer\",\"minimum\":1,\"maximum\":20,\"description\":\"Results per query (default: 5, max: 20)\"}," ++
    "\"includeContent\":{\"type\":\"boolean\",\"description\":\"Fetch full page content (async)\"}," ++
    "\"recencyFilter\":{\"type\":\"string\",\"enum\":[\"day\",\"week\",\"month\",\"year\"],\"description\":\"Filter by recency\"}," ++
    "\"domainFilter\":{\"type\":\"array\",\"items\":{\"type\":\"string\"},\"description\":\"Limit to domains (prefix with - to exclude)\"}," ++
    "\"provider\":" ++ provider_schema ++ "," ++
    "\"workflow\":{\"type\":\"string\",\"enum\":[\"none\",\"summary-review\",\"auto-summary\"],\"description\":\"Search workflow mode: none = no curator (default), summary-review = open curator with auto summary draft, auto-summary = generate summary without opening curator\"}," ++
    "\"proxy\":{\"type\":\"string\",\"description\":\"http(s) or socks proxy URL (e.g. http://host:port or socks5h://host:port) used for every outbound request in this call (search APIs and content fetches). Node fetch ignores HTTP(S)_PROXY env vars, so set this (or `proxy` in web-search.json) when direct access is blocked; empty string forces direct access.\"}" ++
    "},\"additionalProperties\":false}";

pub const search_prompt_snippet = "Use for web research questions. Prefer {queries:[...]} with 2-4 varied angles over a single query for broader coverage. Omit provider unless explicitly overriding the configured default.";

pub const search = plugin.Spec{
    .name = "web_search",
    .label = "Web Search",
    .description = "Search the web with " ++ provider_labels_list ++ ". Provider arrays run simultaneously; " ++ all_policy_description ++ ". The default workflow is none: it returns bounded source-linked search results or provider answers without a curator or generated summary, identifies the providers used, and stores full results for retrieval by responseId. For comprehensive research, prefer queries (plural) with 2-4 varied angles over a single query. When includeContent is true, full page content is fetched in the background. Set workflow to \"summary-review\" to open the curator with an auto-generated summary draft or \"auto-summary\" to generate a summary without the browser curator. The configured provider is used when provider is omitted or set to auto; omit provider unless explicitly overriding it.",
    .prompt_snippet = search_prompt_snippet,
    .schema_json = search_schema_json,
    .ext = .{ .package = package_name },
    .plan = false,
    .network = true,
    .handler = runSearch,
};

pub const source_check_schema_json = "{\"type\":\"object\",\"required\":[\"claim\"],\"properties\":{" ++
    "\"claim\":{\"type\":\"string\",\"description\":\"The assertion to gather web sources for.\"}," ++
    "\"queries\":{\"type\":\"array\",\"items\":{\"type\":\"string\"},\"description\":\"Search queries (default: the claim).\"}," ++
    "\"numResults\":{\"type\":\"integer\",\"minimum\":1,\"maximum\":20,\"description\":\"Results per query (default: 5, max: 20).\"}," ++
    "\"fetchContent\":{\"type\":\"boolean\",\"description\":\"Fetch up to 5 result pages for exact passage extraction.\"}," ++
    "\"recencyFilter\":{\"type\":\"string\",\"enum\":[\"day\",\"week\",\"month\",\"year\"],\"description\":\"Filter by recency.\"}," ++
    "\"domainFilter\":{\"type\":\"array\",\"items\":{\"type\":\"string\"},\"description\":\"Limit to domains; prefix with - to exclude.\"}," ++
    "\"provider\":" ++ "{\"anyOf\":[{\"type\":\"string\",\"enum\":[\"auto\",\"all\",\"openai\",\"brave\",\"parallel\",\"parallel-mcp\",\"tinyfish\",\"search1api\",\"searchinfinity\",\"querit\",\"tavily\",\"you\",\"firecrawl\",\"jina\",\"searxng\",\"duckduckgo\",\"perplexity\",\"gemini\",\"kimi\",\"exa\",\"serpdive\",\"kagi\",\"ollama\",\"anysearch\",\"xai\",\"mistral\",\"brightdata\",\"serpbase\",\"serpapi\",\"serper\",\"serply\",\"valyu\",\"bocha\",\"xcrawl\",\"baizhi\"]},{\"type\":\"array\",\"items\":{\"type\":\"string\",\"enum\":[\"openai\",\"brave\",\"parallel\",\"parallel-mcp\",\"tinyfish\",\"search1api\",\"searchinfinity\",\"querit\",\"tavily\",\"you\",\"firecrawl\",\"jina\",\"searxng\",\"duckduckgo\",\"perplexity\",\"gemini\",\"kimi\",\"exa\",\"serpdive\",\"kagi\",\"ollama\",\"anysearch\",\"xai\",\"mistral\",\"brightdata\",\"serpbase\",\"serpapi\",\"serper\",\"serply\",\"valyu\",\"bocha\",\"xcrawl\",\"baizhi\"]},\"minItems\":1}],\"description\":\"Search provider or non-empty list of allowed providers to search simultaneously; " ++ all_policy_description ++ "\"}," ++
    "\"proxy\":{\"type\":\"string\",\"description\":\"http(s) or socks proxy URL (e.g. http://host:port or socks5h://host:port) used for every outbound request in this call (search APIs and result-page fetches). Empty string forces direct access.\"}" ++
    "},\"additionalProperties\":false}";

pub const source_check = plugin.Spec{
    .name = "source_check",
    .label = "Source Check",
    .description = "Gather web sources for a claim and return a bounded machine-readable research artifact with exact passage citations for manual review.",
    .prompt_snippet = "Gather structured source evidence and passage-level citations for manual semantic review of a claim.",
    .schema_json = source_check_schema_json,
    .ext = .{ .package = package_name },
    .plan = false,
    .network = true,
    .handler = runSourceCheck,
};

pub const fetch_content_schema_json = "{\"type\":\"object\",\"properties\":{" ++
    "\"url\":{\"type\":\"string\",\"description\":\"Single URL to fetch\"}," ++
    "\"urls\":{\"type\":\"array\",\"items\":{\"type\":\"string\"},\"description\":\"Multiple URLs (parallel)\"}," ++
    "\"forceClone\":{\"type\":\"boolean\",\"description\":\"Force cloning large GitHub repositories that exceed the size threshold\"}," ++
    "\"prompt\":{\"type\":\"string\",\"description\":\"Question or instruction for video analysis, or the page-local question required by answer mode.\"}," ++
    "\"mode\":{\"type\":\"string\",\"enum\":[\"readable\",\"raw\",\"answer\"],\"description\":\"Fetch mode. readable (default): extract readable content as markdown; raw: return the exact textual body using direct HTTP only; answer: answer a prompt using only fetched content.\"}," ++
    "\"answerModel\":{\"type\":\"string\",\"description\":\"Optional provider/model-id override for answer mode. Defaults to fetch.answerProvider + fetch.answerModel when configured, otherwise the current Pi model.\"}," ++
    "\"timestamp\":{\"type\":\"string\",\"description\":\"Extract video frame(s) at a timestamp or time range. Single: '1:23:45', '23:45', or '85' (seconds). Range: '23:41-25:00' extracts evenly-spaced frames across that span (default 6). Use frames with ranges to control density; single+frames uses a fixed 5s interval. YouTube requires yt-dlp + ffmpeg; local videos require ffmpeg. Use a range when you know the approximate area but not the exact moment — you'll get a contact sheet to visually identify the right frame.\"}," ++
    "\"frames\":{\"type\":\"integer\",\"minimum\":1,\"maximum\":12,\"description\":\"Number of frames to extract. Use with timestamp range for custom density, with single timestamp to get N frames at 5s intervals, or alone to sample across the entire video. Requires yt-dlp + ffmpeg for YouTube, ffmpeg for local video.\"}," ++
    "\"model\":{\"type\":\"string\",\"description\":\"Override the Gemini model for video/YouTube analysis (e.g. 'gemini-3.6-flash'). Defaults to config or gemini-3.6-flash.\"}," ++
    "\"auth\":{\"anyOf\":[{\"type\":\"string\"},{\"type\":\"boolean\"}],\"description\":\"Opt into an authFetch profile for local browser-cookie fetching. Use a profile name, or true only when exactly one profile exists.\"}," ++
    "\"proxy\":{\"type\":\"string\",\"description\":\"http(s) or socks proxy URL (e.g. http://host:port or socks5h://host:port) used for this fetch. Needed when the target is unreachable directly; localhost and NO_PROXY hosts always bypass the proxy. Empty string forces direct access.\"}" ++
    "},\"additionalProperties\":false}";

/// `fetchContentStorageNote` (`index.ts:1108-1110`), with
/// `get_search_content` registered as it is here.
pub const fetch_content_storage_note = "Full original content is stored for retrieval with get_search_content.";

pub const fetch_content = plugin.Spec{
    .name = "fetch_content",
    .label = "Fetch Content",
    .description = "Fetch URL(s). Available modes: readable (default): extract readable content as markdown; raw: return the exact textual body using direct HTTP only; answer: answer a prompt using only fetched content. Direct image URLs return resized image content when supported by the selected mode. Supports YouTube transcripts, GitHub repositories, PDFs, and local videos when supported by the selected mode. " ++ fetch_content_storage_note,
    .prompt_snippet = "Use to fetch URL content, direct images, GitHub repos, and videos.",
    .schema_json = fetch_content_schema_json,
    .ext = .{ .package = package_name },
    .plan = false,
    .network = true,
    .handler = runFetchContent,
};

pub const get_search_content_schema_json = "{\"type\":\"object\",\"required\":[\"responseId\"],\"properties\":{" ++
    "\"responseId\":{\"type\":\"string\",\"description\":\"The responseId from web_search, source_check, or fetch_content\"}," ++
    "\"query\":{\"type\":\"string\",\"description\":\"Get content for this query (web_search)\"}," ++
    "\"queryIndex\":{\"type\":\"integer\",\"minimum\":0,\"description\":\"Get content for query at index\"}," ++
    "\"url\":{\"type\":\"string\",\"description\":\"Get content for this URL\"}," ++
    "\"urlIndex\":{\"type\":\"integer\",\"minimum\":0,\"description\":\"Get content for URL at index\"}," ++
    "\"offset\":{\"type\":\"integer\",\"minimum\":0,\"description\":\"Character offset in stored search or fetched URL content (default 0). Ignored when findText is supplied.\"}," ++
    "\"limit\":{\"type\":\"integer\",\"minimum\":1,\"maximum\":30000,\"description\":\"Requested maximum stored-content characters (default and max use maxInlineContentChars). Search-page continuation guidance shares the global output cap and may reduce returnedChars. Ignored when findText is supplied.\"}," ++
    "\"findText\":{\"anyOf\":[{\"type\":\"string\",\"minLength\":1,\"maxLength\":500},{\"type\":\"array\",\"items\":{\"type\":\"string\",\"minLength\":1,\"maxLength\":500},\"minItems\":1,\"maxItems\":10}],\"description\":\"Text or texts to find in the selected stored content. When supplied, offset and limit are ignored.\"}," ++
    "\"findMode\":{\"type\":\"string\",\"enum\":[\"exact\",\"case-insensitive\",\"fuzzy\"],\"description\":\"Matching mode for findText (default: case-insensitive). Requires findText.\"}" ++
    "},\"additionalProperties\":false}";

pub const get_search_content = plugin.Spec{
    .name = "get_search_content",
    .label = "Get Search Content",
    .description = "Retrieve bounded pages of full stored search results or fetched content, or find matching passages, from a previous " ++ stored_content_sources ++ " call.",
    .prompt_snippet = "Use after web_search, source_check, or fetch_content to retrieve stored content via responseId. Use findText to locate passages without paging through the full content.",
    .schema_json = get_search_content_schema_json,
    .ext = .{ .package = package_name },
    .plan = false,
    .network = false,
    .reads = .yes,
    .handler = runGetSearchContent,
};

/// Every spec of the package, in the inventory's order.
pub const specs = [_]*const plugin.Spec{ &search, &source_check, &fetch_content, &get_search_content };

// ---------------------------------------------------------------------------
// Provider routing (`gemini-search.ts:595-640`, `:500-560`).
// ---------------------------------------------------------------------------

/// How `web_search`'s `provider` field selects backends: `auto` (the first
/// available provider in the package's auto chain), `all` (every eligible
/// provider that is available), one id, or a list of ids.
pub const Selection = union(enum) {
    auto,
    all,
    one: []const u8,
    many: []const []const u8,
};

/// `owned` receives the provider list a `many` selection built from the
/// arguments; the caller frees it. A configured list stays borrowed.
fn parseSelection(alloc: Allocator, args: Value, owned: *?[][]const u8) Allocator.Error!Selection {
    const object = argObject(args) orelse return configuredSelection();
    const value = object.get("provider") orelse return configuredSelection();
    return switch (value) {
        .string => |text| blk: {
            if (std.mem.eql(u8, text, "auto") or text.len == 0) break :blk .auto;
            if (std.mem.eql(u8, text, "all")) break :blk .all;
            break :blk .{ .one = text };
        },
        .array => |array| blk: {
            var out: std.ArrayList([]const u8) = .empty;
            errdefer out.deinit(alloc);
            for (array.items) |item| switch (item) {
                .string => |text| try out.append(alloc, text),
                else => {},
            };
            if (out.items.len == 0) {
                out.deinit(alloc);
                break :blk .auto;
            }
            const list = try out.toOwnedSlice(alloc);
            owned.* = list;
            break :blk .{ .many = list };
        },
        else => .auto,
    };
}

/// The auto chain of `searchWithAutoProvider` (`gemini-search.ts:618-817`), in
/// the package's order, restricted to the providers pz implements.
const auto_chain = [_][]const u8{
    "searxng",    "openai", "exa",       "brave", "parallel", "tinyfish", "search1api", "searchinfinity",
    "querit",     "tavily", "firecrawl", "jina",  "serpdive", "kagi",     "bocha",      "ollama",
    "perplexity", "gemini",
};

/// P23 part B: the provider selection a run's `web-search.json` names with
/// `searchProvider` or `provider` (`index.ts:3290-3292`). Empty keeps the
/// package's `auto`; a run fills it when it reads its settings
/// (`app/web_access_cmds.zig`), and puts back what it found when it ends.
pub var configured_providers: []const []const u8 = &.{};

/// P23 part B: the providers `webSearch.allowedProviders` allows, empty when
/// the config names none. `all` fans out over the eligible providers of this
/// list only (`index.ts:1083-1087`, README:562-570).
pub var allowed_providers: []const []const u8 = &.{};

/// The selection a call that names no `provider` gets: the configured one when
/// the run has it, else `auto`.
fn configuredSelection() Selection {
    if (configured_providers.len == 0) return .auto;
    if (configured_providers.len == 1) {
        const only = configured_providers[0];
        if (std.mem.eql(u8, only, "auto") or only.len == 0) return .auto;
        if (std.mem.eql(u8, only, "all")) return .all;
        return .{ .one = only };
    }
    return .{ .many = configured_providers };
}

/// True when `webSearch.allowedProviders` lets `id` answer.
pub fn providerAllowed(id: []const u8) bool {
    if (allowed_providers.len == 0) return true;
    for (allowed_providers) |allowed| {
        if (std.mem.eql(u8, allowed, id)) return true;
    }
    return false;
}

/// The `provider` list `all` fans out to (`ALL_SEARCH_PROVIDERS`,
/// gemini-search.ts:115), restricted to the ones this run can use: each id's own
/// `is<X>Available()` through `providers.available` (R-01 — no hand-written list
/// of unported ids stands in front of a backend any more).
fn allTargets(ctx: *const plugin.Ctx, config: *const providers.Config, alloc: Allocator) anyerror![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(alloc);
    for (providers.all_eligible) |id| {
        if (!providerAllowed(id)) continue;
        if (try providers.available(ctx, config, id)) try out.append(alloc, id);
    }
    return out.toOwnedSlice(alloc);
}

// ---------------------------------------------------------------------------
// web_search.
// ---------------------------------------------------------------------------

fn runSearch(ctx: *const plugin.Ctx, args: Value) anyerror!plugin.Outcome {
    const store = ctx.web_access orelse return notConfigured(ctx, "web_search");
    store.enter();
    defer store.leave();
    const queries = try collectQueries(ctx.alloc, args);
    defer freeQueries(ctx.alloc, queries);
    if (queries.len == 0) {
        return errorOutcome(ctx, try ctx.alloc.dupe(u8, "Error: No query provided. Use 'query' or 'queries' parameter."), ErrorDetails{ .@"error" = "No query provided" });
    }
    const workflow = parseWorkflow(argString(args, "workflow"));
    const opts: providers.Options = .{
        .num_results = providers.Options.normalizeNumResults(argFloat(args, "numResults")),
        .recency = if (argString(args, "recencyFilter")) |recency| providers.Recency.parse(recency) orelse .none else .none,
        .domains = try domainsOf(ctx.alloc, args),
        .include_content = argBool(args, "includeContent") orelse false,
    };
    defer if (opts.domains.len != 0) ctx.alloc.free(opts.domains);

    const searched = try searchEach(ctx, store, args, queries, opts);
    const results = searched.queries;

    // `buildSearchReturn` (`index.ts:1423-1439`): before the search record is
    // published, `includeContent` starts the background fetch of every result
    // page, and the answer carries that record's id as `fetchId`. pz runs the
    // fetch inline (the package's `Promise` cannot outlive the run here) and
    // reports the id once the content is ready.
    const search_id = searched.id;
    var fetch_id: ?[]const u8 = null;
    var fetch_count: usize = 0;
    // `workflow !== "none"` (`index.ts:1884-1902`, `:2122-2135`).
    var summary: ?curator.ToolSummary = null;
    defer if (summary) |value| value.deinit(ctx.alloc);
    var text: []u8 = undefined;
    if (workflow == .summary_review) {
        // `shouldCurate` opens the run's browser curator and waits for it;
        // a tool call has neither, so the answer is the package's own
        // "open the curator URL manually" text (`index.ts:1550`, `:1748`).
        text = try ctx.alloc.dupe(u8, curator_manual_text);
    } else {
        if (opts.include_content) fetch_id = try backgroundFetch(ctx, store, results, argString(args, "proxy"), &fetch_count);
        // `if (workflow === "auto-summary")`: the summary the run's model
        // writes, else the deterministic fallback (`index.ts:2122-2132`).
        if (workflow == .auto_summary) summary = try curator.summaryForTool(ctx.alloc, ctx, results);
        // `hasApprovedSummary` replaces the whole presentation
        // (`index.ts:1397-1399`).
        text = if (summary) |value| try ctx.alloc.dupe(u8, value.text) else try renderSearchText(ctx, queries, results, search_id, fetch_id, fetch_count);
    }
    var providers_used = try ctx.alloc.alloc([]const []const u8, results.len);
    defer ctx.alloc.free(providers_used);
    for (results, 0..) |query, i| {
        const one = try ctx.alloc.alloc([]const u8, 1);
        one[0] = query.provider;
        providers_used[i] = one;
    }
    defer for (providers_used) |one| ctx.alloc.free(one);
    var query_providers = try ctx.alloc.alloc(QueryProvider, results.len);
    defer ctx.alloc.free(query_providers);
    for (results, 0..) |query, i| query_providers[i] = .{ .query = query.query, .providers = providers_used[i] };
    const text_len = utf16Length(text);
    const details: SearchDetails = .{
        .queries = queries,
        .queryCount = queries.len,
        .successfulQueries = countSuccessful(results),
        .totalResults = countResults(results),
        .includeContent = opts.include_content,
        .fetchId = fetch_id,
        .searchId = search_id,
        .queryProviders = query_providers,
        .summary = if (summary) |value| summaryDetails(value, workflow.name()) else null,
        .truncated = false,
        .originalChars = text_len,
        .returnedChars = text_len,
        .omittedChars = 0,
    };
    return resultOutcome(ctx, text, details);
}

/// `WebSearchWorkflow` (`curator-run.ts:3-12`): `auto-summary` always runs,
/// `summary-review` asks for the browser curator, and anything else — like an
/// absent argument — is `none`.
const Workflow = enum {
    none,
    summary_review,
    auto_summary,

    fn name(self: Workflow) []const u8 {
        return switch (self) {
            .none => "none",
            .summary_review => "summary-review",
            .auto_summary => "auto-summary",
        };
    }
};

/// `resolveWebSearchWorkflow` (`curator-run.ts:5-12`) trims and lowercases the
/// value before it matches.
fn parseWorkflow(raw: ?[]const u8) Workflow {
    const value = std.mem.trim(u8, raw orelse return .none, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(value, "auto-summary")) return .auto_summary;
    if (std.ascii.eqlIgnoreCase(value, "summary-review")) return .summary_review;
    return .none;
}

/// `sendCuratorFallbackUpdate` (`index.ts:1748`) plus its "Open manually" line
/// (`:1550`): the curator a tool call cannot open. pz's own `/websearch` is the
/// command that opens it.
pub const curator_manual_text = "Search curator is running. Open the curator URL manually.\nOpen manually: /websearch";

const QueryProvider = struct { query: []const u8, providers: []const []const u8 };

/// `details.summary` (`index.ts:1489-1505`).
const SummaryDetails = struct {
    text: []const u8,
    workflow: []const u8,
    model: ?[]const u8,
    durationMs: i64,
    tokenEstimate: f64,
    fallbackUsed: bool,
    fallbackReason: ?[]const u8,
    phase: []const u8,
    edited: bool = false,
};

/// `details.summary` (`index.ts:1489-1505`) for the answer's summary.
fn summaryDetails(value: curator.ToolSummary, workflow: []const u8) SummaryDetails {
    return .{
        .text = value.text,
        .workflow = workflow,
        .model = value.model,
        .durationMs = value.duration_ms,
        .tokenEstimate = value.token_estimate,
        .fallbackUsed = value.fallback_used,
        .fallbackReason = value.fallback_reason,
        .phase = value.phase,
    };
}

const SearchDetails = struct {
    queries: []const []const u8,
    queryCount: usize,
    successfulQueries: usize,
    totalResults: usize,
    includeContent: bool,
    fetchId: ?[]const u8,
    searchId: []const u8,
    queryProviders: []const QueryProvider,
    summary: ?SummaryDetails = null,
    truncated: bool,
    originalChars: usize,
    returnedChars: usize,
    omittedChars: usize,
};

fn collectQueries(alloc: Allocator, args: Value) (Allocator.Error || error{LimitExceeded})![][]const u8 {
    if (try argStrings(alloc, args, "queries")) |list| {
        defer alloc.free(list);
        return normalizeQueries(alloc, list);
    }
    const single = argString(args, "query") orelse return &.{};
    return expandQueryString(alloc, single);
}

fn freeQueries(alloc: Allocator, queries: [][]const u8) void {
    if (queries.len == 0) return;
    for (queries) |query| alloc.free(query);
    alloc.free(queries);
}

fn domainsOf(alloc: Allocator, args: Value) Allocator.Error![]const []const u8 {
    const list = (try argStrings(alloc, args, "domainFilter")) orelse return &.{};
    defer alloc.free(list);
    if (list.len == 0) return &.{};
    const out = try alloc.alloc([]const u8, list.len);
    for (list, 0..) |domain, i| out[i] = domain;
    return out;
}

fn countSuccessful(results: []const QueryResult) usize {
    var total: usize = 0;
    for (results) |query| {
        if (query.@"error" == null) total += 1;
    }
    return total;
}

fn countResults(results: []const QueryResult) usize {
    var total: usize = 0;
    for (results) |query| total += query.results.len;
    return total;
}

/// Runs every query against the selected providers and keeps one record. The
/// package searches up to three queries at a time (`p-limit(3)`,
/// `index.ts:2050`); pz runs them in order, which touches the same endpoints.
fn searchEach(ctx: *const plugin.Ctx, store: *Store, args: Value, queries: []const []const u8, opts: providers.Options) !struct { id: []const u8, queries: []QueryResult } {
    const alloc = store.alloc;
    var stored_ctx = ctx.*;
    stored_ctx.alloc = alloc;
    var owned_list: ?[][]const u8 = null;
    defer if (owned_list) |list| alloc.free(list);
    const selection = try parseSelection(alloc, args, &owned_list);
    const config = &store.config;
    var results: std.ArrayList(QueryResult) = .empty;
    errdefer {
        for (results.items) |query| query.deinit(alloc);
        results.deinit(alloc);
    }
    for (queries) |query| {
        const outcome = try runOneQuery(&stored_ctx, alloc, config, selection, query, opts);
        var entry: QueryResult = .{
            .query = &.{},
            .answer = &.{},
            .provider = &.{},
            .results = &.{},
            .@"error" = null,
        };
        // Move provider-owned fields before any further allocation, so every
        // partial result has one cleanup path if the remaining fields fail.
        switch (outcome) {
            .ok => |response| {
                entry.answer = response.answer;
                entry.results = response.results;
            },
            .failed => |failure| entry.@"error" = failure.message,
        }
        errdefer entry.deinit(alloc);
        entry.query = try alloc.dupe(u8, query);
        if (outcome == .ok) entry.provider = try alloc.dupe(u8, outcome.ok.provider);
        try results.append(alloc, entry);
    }
    var record: Record = .{ .id = try generateId(alloc, ctx.now_ms), .kind = .search, .at_ms = ctx.now_ms };
    errdefer record.deinit(alloc);
    const owned = try results.toOwnedSlice(alloc);
    record.queries = owned;
    // Every retained field uses store.alloc; the request may end immediately.
    // The newest record of the store can be another call's by now.
    return .{ .id = try store.retain(record), .queries = owned };
}

/// `search()` for the curator window (P23-C): one query over the providers a
/// selection names, answered the way `web_search` answers it.
pub fn searchSelected(ctx: *const plugin.Ctx, config: *const providers.Config, selection: Selection, query: []const u8, opts: providers.Options) !providers.Outcome {
    return runOneQuery(ctx, ctx.alloc, config, selection, query, opts);
}

/// The selection a call that names no `provider` gets, as `web_search` takes it.
pub fn defaultSelection() Selection {
    return configuredSelection();
}

/// One query over one provider, or over the providers the selection names.
fn runOneQuery(ctx: *const plugin.Ctx, alloc: Allocator, config: *const providers.Config, selection: Selection, query: []const u8, opts: providers.Options) !providers.Outcome {
    switch (selection) {
        .one => |id| return normalize(ctx, alloc, id, try providers.search(ctx, config, id, query, opts)),
        .many => |list| {
            // The package runs the listed providers simultaneously and merges
            // their results (`gemini-search.ts:536-560`); pz takes the first
            // that answers and reports the ones that failed.
            var failures: std.ArrayList([]u8) = .empty;
            defer {
                for (failures.items) |text| alloc.free(text);
                failures.deinit(alloc);
            }
            for (list) |id| {
                const outcome = try providers.search(ctx, config, id, query, opts);
                switch (outcome) {
                    .ok => return outcome,
                    .failed => |failure| try failures.append(alloc, try failure.text(alloc, providers.label(id))),
                }
            }
            return .{ .failed = .{ .kind = .unsupported, .message = try joinFailures(alloc, "Selected-provider", failures.items) } };
        },
        .all => {
            const targets = try allTargets(ctx, config, alloc);
            defer alloc.free(targets);
            if (targets.len == 0) {
                return .{ .failed = .{ .kind = .unsupported, .message = try alloc.dupe(u8, "No configured search provider available for provider \"all\". Parallel MCP, DuckDuckGo, Kimi, AnySearch, xAI, Mistral, Bright Data, SerpBase, SerpApi, Serper, Serply, You.com, Valyu, and XCrawl are excluded.") } };
            }
            var failures: std.ArrayList([]u8) = .empty;
            defer {
                for (failures.items) |text| alloc.free(text);
                failures.deinit(alloc);
            }
            for (targets) |id| {
                const outcome = try providers.search(ctx, config, id, query, opts);
                switch (outcome) {
                    .ok => return outcome,
                    .failed => |failure| try failures.append(alloc, try failure.text(alloc, providers.label(id))),
                }
            }
            return .{ .failed = .{ .kind = .unsupported, .message = try joinFailures(alloc, "All-provider", failures.items) } };
        },
        .auto => {
            var failures: std.ArrayList([]u8) = .empty;
            defer {
                for (failures.items) |text| alloc.free(text);
                failures.deinit(alloc);
            }
            for (auto_chain) |id| {
                // `allowed.has(id) && is<X>Available()` (gemini-search.ts:636-817);
                // the availability rule belongs to the backend module (R-01).
                if (!providerAllowed(id)) continue;
                if (!try providers.available(ctx, config, id)) continue;
                const outcome = try providers.search(ctx, config, id, query, opts);
                switch (outcome) {
                    .ok => return outcome,
                    .failed => |failure| try failures.append(alloc, try failure.text(alloc, providers.label(id))),
                }
            }
            if (failures.items.len > 0) {
                return .{ .failed = .{ .kind = .unsupported, .message = try joinFailures(alloc, "Auto provider", failures.items) } };
            }
            return .{ .failed = .{ .kind = .credential, .message = try noProviderText(alloc, ctx.env) } };
        },
    }
}

/// A single provider's failure carries the package's full sentence
/// (`SearchProviderError`'s `message`), so the tool's `Error:` line reads
/// `<label> search failed (<kind>): <detail>`.
fn normalize(ctx: *const plugin.Ctx, alloc: Allocator, id: []const u8, outcome: providers.Outcome) !providers.Outcome {
    _ = ctx;
    return switch (outcome) {
        .ok => outcome,
        .failed => |failure| blk: {
            const kind = failure.kind;
            const full = try failure.text(alloc, providers.label(id));
            alloc.free(failure.message);
            break :blk .{ .failed = .{ .kind = kind, .message = full } };
        },
    };
}

/// `Auto provider search failed:\n  - <label>: <error>` (`gemini-search.ts:817`)
/// and its two siblings.
fn joinFailures(alloc: Allocator, label_text: []const u8, failures: []const []u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.print("{s} search failed:", .{label_text});
    for (failures) |failure| try out.writer.print("\n  - {s}", .{failure});
    return out.toOwnedSlice();
}

/// `No search provider available. Either: ...` (`gemini-search.ts:819-829`),
/// with the config path the run resolves.
fn noProviderText(alloc: Allocator, env: plugin.Env) Allocator.Error![]u8 {
    const path = try providers.configPath(alloc, env);
    defer alloc.free(path);
    return std.fmt.allocPrint(alloc, "No search provider available. Either:\n" ++
        "  1. Use /login to sign in with a Codex subscription for OpenAI web search\n" ++
        "  2. Set openaiApiKey, braveApiKey, parallelApiKey, tinyfishApiKey, search1apiApiKey, searchinfinityApiKey, queritApiKey, tavilyApiKey, firecrawlBaseUrl, jinaApiKey, serpdiveApiKey, kagiApiKey, ollamaApiKey, searxngBaseUrl, perplexityApiKey, exaApiKey, geminiApiKey, bochaApiKey, or cloudflareApiKey in {s}\n" ++
        "  3. Set OPENAI_API_KEY, BRAVE_API_KEY, PARALLEL_API_KEY, TINYFISH_API_KEY, SEARCH1API_KEY, SEARCHINFINITY_API_KEY, QUERIT_API_KEY, TAVILY_API_KEY, FIRECRAWL_BASE_URL, JINA_API_KEY, SERPDIVE_API_KEY, KAGI_API_KEY, BOCHA_API_KEY, OLLAMA_API_KEY, SEARXNG_BASE_URL, EXA_API_KEY, PERPLEXITY_API_KEY, GEMINI_API_KEY, or CLOUDFLARE_API_KEY env vars\n" ++
        "  4. Set GOOGLE_GEMINI_BASE_URL with CLOUDFLARE_API_KEY for Cloudflare AI Gateway routing\n" ++
        "  5. Sign into gemini.google.com in a supported Chromium-based browser\n" ++
        "  6. Explicitly select provider: \"anysearch\" for anonymous AnySearch, \"xcrawl\" for XCrawl, \"xai\" for Grok, \"mistral\" for Mistral Conversations web search, \"brightdata\" with brightdataSerpZone for paid Bright Data SERP, \"serpbase\", \"serpapi\", \"serper\", or \"serply\" for Google SERP, \"you\" for You.com, or \"valyu\" for research search", .{path});
}

fn notConfigured(ctx: *const plugin.Ctx, tool: []const u8) Allocator.Error!plugin.Outcome {
    return textOutcome(ctx, "{s}: not configured: the run has no pi-web-access store", .{tool});
}

/// `formatSearchSummary` (`index.ts:729-738`).
fn appendSearchSummary(out: *std.Io.Writer, results: []const providers.SearchResult, answer: []const u8) !void {
    if (results.len == 0) {
        if (answer.len == 0) {
            try out.writeAll("No results found.");
        } else {
            try out.print("{s}\n\n---\n\n**Sources:**\nNo sources returned.", .{answer});
        }
        return;
    }
    if (answer.len != 0) try out.print("{s}\n\n---\n\n**Sources:**\n", .{answer});
    for (results, 0..) |result, i| {
        if (i != 0) try out.writeAll("\n\n");
        try out.print("{d}. {s}\n   {s}", .{ i + 1, result.title, result.url });
    }
}

/// `buildSearchReturn`'s presentation (`index.ts:1394-1465`), including its
/// guidance (`buildGuidance`, `:1436-1458`): the ready content first, then the
/// stored search.
fn renderSearchText(ctx: *const plugin.Ctx, queries: []const []const u8, results: []const QueryResult, search_id: []const u8, fetch_id: ?[]const u8, fetch_count: usize) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(ctx.alloc);
    defer out.deinit();
    if (results.len == 1) {
        try out.writer.print("**Provider:** {s}\n\n", .{providerName(results[0])});
    } else {
        try out.writer.writeAll("**Providers used:** ");
        for (results, 0..) |query, i| {
            if (i != 0) try out.writer.writeAll("; ");
            try out.writer.print("Query {d}: {s}", .{ i + 1, providerName(query) });
        }
        try out.writer.writeAll("\n\n");
    }
    for (results) |query| {
        if (queries.len > 1) try out.writer.print("## Query: \"{s}\"\n\n", .{query.query});
        if (query.@"error") |error_text| {
            try out.writer.print("Error: {s}\n\n", .{error_text});
        } else {
            try appendSearchSummary(&out.writer, query.results, query.answer);
            try out.writer.writeAll("\n\n");
        }
    }
    // `hasInlineReady && opts.inlineContent && fetchId` (`index.ts:1443-1447`).
    if (fetch_id) |id| {
        try out.writer.print("\n---\nFull content for {d} sources is ready as responseId \"{s}\". Use get_search_content({{ responseId: \"{s}\", urlIndex: 0, offset: 0, limit: {d} }}) to retrieve the first bounded page.", .{ fetch_count, id, id, max_inline_content_chars });
    }
    try out.writer.print("\n---\nFull search results are stored as responseId \"{s}\". Use get_search_content({{ responseId: \"{s}\", queryIndex: 0, offset: 0, limit: {d} }}) to retrieve the first bounded page", .{ search_id, search_id, max_inline_content_chars });
    if (results.len > 1) try out.writer.print("; repeat with queryIndex 1 through {d}", .{results.len - 1});
    try out.writer.writeAll(".");
    return out.toOwnedSlice();
}

/// `startBackgroundFetch` (`index.ts:1116-1165`): every result page, fetched
/// the way `fetchAllContent` fetches it (`extract.ts:1451-1456`; the package
/// runs three at a time — `CONCURRENT_LIMIT` — pz runs them in order), kept as
/// one `type: "fetch"` record whose id `get_search_content` pages. Null when
/// the search found no page, or when the run was cancelled: the package's
/// controller aborts with the run and its record is never stored
/// (`:1121-1123`, `:1125`).
fn backgroundFetch(ctx: *const plugin.Ctx, store: *Store, results: []const QueryResult, proxy: ?[]const u8, count: *usize) !?[]const u8 {
    var urls: std.ArrayList([]const u8) = .empty;
    defer urls.deinit(ctx.alloc);
    for (results) |query| {
        for (query.results) |result| {
            var seen = false;
            for (urls.items) |held| {
                if (std.mem.eql(u8, held, result.url)) seen = true;
            }
            if (!seen) try urls.append(ctx.alloc, result.url);
        }
    }
    if (urls.items.len == 0) return null;
    var pages: std.ArrayList(UrlContent) = .empty;
    var free_pages = true;
    defer {
        if (free_pages) for (pages.items) |page| page.deinit(store.alloc);
        pages.deinit(store.alloc);
    }
    for (urls.items) |url| {
        if (ctx.canceled()) return null;
        const page = try fetch_mod.extract(ctx, ctx.alloc, url, .{ .mode = .readable, .proxy = proxy });
        defer page.deinit(ctx.alloc);
        var entry: UrlContent = .{ .url = &.{}, .title = &.{}, .content = &.{}, .@"error" = null };
        var transferred = false;
        errdefer if (!transferred) entry.deinit(store.alloc);
        entry.url = try store.alloc.dupe(u8, page.url);
        entry.title = try store.alloc.dupe(u8, page.title);
        entry.content = try store.alloc.dupe(u8, page.content);
        if (page.@"error") |message| entry.@"error" = try store.alloc.dupe(u8, message);
        try pages.append(store.alloc, entry);
        transferred = true;
    }
    if (ctx.canceled()) return null;
    count.* = pages.items.len;
    var record: Record = .{ .id = try generateId(store.alloc, ctx.now_ms), .kind = .fetched, .at_ms = ctx.now_ms };
    var retained = false;
    errdefer if (!retained) record.deinit(store.alloc);
    record.urls = try pages.toOwnedSlice(store.alloc);
    free_pages = false;
    const id = try store.retain(record);
    retained = true;
    return id;
}

fn providerName(query: QueryResult) []const u8 {
    return if (query.provider.len != 0) query.provider else "unknown";
}

// ---------------------------------------------------------------------------
// fetch_content.
// ---------------------------------------------------------------------------

const FetchPresentation = struct {
    page: UrlContent,
    answer: ?page_query.Outcome = null,
    error_text: ?[]u8 = null,

    fn deinit(self: FetchPresentation, a: Allocator) void {
        if (self.answer) |answer| answer.deinit(a);
        if (self.error_text) |text| a.free(text);
    }
};

fn answerFetchedPage(ctx: *const plugin.Ctx, input: page_query.Input) Allocator.Error!page_query.Outcome {
    const access = ctx.models orelse return page_query.answerFromPage(ctx, input, .{});
    const available = access.getAvailable(ctx.alloc) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failed = try ctx.alloc.dupe(u8, @errorName(err)) },
    };
    defer ctx.alloc.free(available);
    const scoped = access.scopedModels();
    const refs = try ctx.alloc.alloc(page_query.ModelRef, scoped.len);
    defer ctx.alloc.free(refs);
    for (refs, scoped) |*out, ref| out.* = .{ .provider = ref.provider, .id = ref.id };
    return page_query.answerFromPage(ctx, input, .{
        .session_id = access.sessionId(),
        .scoped_models = refs,
        .available_models = available,
    });
}

/// The image parts one `fetch_content` call answers with (P23/R-02): the frames
/// of a video, or the picture of a direct image URL, plus the `Frame at
/// <stamp>` text the package puts between them (`index.ts:2682-2689`). The
/// strings belong to the tool allocator: the outcome takes the slice, and one
/// that never forms is freed here.
const FetchedImages = struct {
    alloc: Allocator,
    list: std.ArrayList(tools.Result.Image) = .empty,
    /// The `Frame at <stamp>` lines, in the order the frames came back.
    lines: std.ArrayList(u8) = .empty,
    /// The outcome owns the slice: `deinit` must not free it again.
    taken: bool = false,

    fn deinit(self: *FetchedImages) void {
        if (!self.taken) {
            for (self.list.items) |image| {
                self.alloc.free(image.mime_type);
                self.alloc.free(image.data);
            }
            self.list.deinit(self.alloc);
        }
        self.lines.deinit(self.alloc);
    }

    fn add(self: *FetchedImages, mime_type: []const u8, data: []const u8) Allocator.Error!void {
        const mime = try self.alloc.dupe(u8, mime_type);
        errdefer self.alloc.free(mime);
        const bytes = try self.alloc.dupe(u8, data);
        errdefer self.alloc.free(bytes);
        try self.list.append(self.alloc, .{ .mime_type = mime, .data = bytes });
    }

    fn addFrame(self: *FetchedImages, frame: @import("web_access_media.zig").Frame) Allocator.Error!void {
        try self.add(frame.image.mime, frame.image.data);
        const line = try std.fmt.allocPrint(self.alloc, "Frame at {s}\n", .{frame.timestamp});
        defer self.alloc.free(line);
        try self.lines.appendSlice(self.alloc, line);
    }

    /// The slice the outcome owns; the empty slice when there is no image.
    fn take(self: *FetchedImages) Allocator.Error![]tools.Result.Image {
        if (self.list.items.len == 0) return &.{};
        self.taken = true;
        return try self.list.toOwnedSlice(self.alloc);
    }
};

fn runFetchContent(ctx: *const plugin.Ctx, args: Value) anyerror!plugin.Outcome {
    const store = ctx.web_access orelse return notConfigured(ctx, "fetch_content");
    store.enter();
    defer store.leave();
    var urls: std.ArrayList([]const u8) = .empty;
    defer urls.deinit(ctx.alloc);
    if (argString(args, "url")) |url| try urls.append(ctx.alloc, url);
    if (try argStrings(ctx.alloc, args, "urls")) |list| {
        defer ctx.alloc.free(list);
        for (list) |url| try urls.append(ctx.alloc, url);
    }
    if (urls.items.len == 0) {
        return errorOutcome(ctx, try ctx.alloc.dupe(u8, "Error: No URL provided."), ErrorDetails{ .@"error" = "No URL provided" });
    }
    const recency = argString(args, "recencyFilter");
    _ = recency;
    const mode = blk: {
        const raw = argString(args, "mode") orelse break :blk fetch_mod.Mode.readable;
        break :blk fetch_mod.Mode.parse(raw) orelse {
            const text = try std.fmt.allocPrint(ctx.alloc, "Error: mode must be \"readable\", \"raw\", or \"answer\"", .{});
            return errorOutcome(ctx, text, ErrorDetails{ .@"error" = "mode must be \"readable\", \"raw\", or \"answer\"" });
        };
    };
    if (mode == .answer and argString(args, "prompt") == null) {
        return errorOutcome(ctx, try ctx.alloc.dupe(u8, "Error: mode answer requires prompt."), ErrorDetails{ .@"error" = "mode answer requires prompt" });
    }
    if (mode == .raw and (argBool(args, "forceClone") orelse false or argString(args, "prompt") != null or argString(args, "timestamp") != null or argNumberTruthy(args, "frames") or argString(args, "model") != null or argString(args, "answerModel") != null)) {
        return errorOutcome(ctx, try ctx.alloc.dupe(u8, "Error: mode raw cannot be combined with forceClone, prompt, timestamp, frames, model, or answerModel."), ErrorDetails{ .@"error" = "Incompatible raw mode options" });
    }
    if (mode != .answer and argString(args, "answerModel") != null) {
        return errorOutcome(ctx, try ctx.alloc.dupe(u8, "Error: answerModel requires mode answer."), ErrorDetails{ .@"error" = "answerModel requires mode answer" });
    }

    if (mode == .answer and argString(args, "model") != null) {
        return errorOutcome(ctx, try ctx.alloc.dupe(u8, "Error: use answerModel, not model, with mode answer."), ErrorDetails{ .@"error" = "model is incompatible with mode answer" });
    }
    if (mode == .answer and args == .object and args.object.contains("auth")) {
        return errorOutcome(ctx, try ctx.alloc.dupe(u8, "Error: auth cannot be combined with mode answer."), ErrorDetails{ .@"error" = "auth cannot be combined with mode answer" });
    }

    const record_alloc = store.alloc;
    var presented: std.ArrayList(FetchPresentation) = .empty;
    defer {
        for (presented.items) |item| item.deinit(ctx.alloc);
        presented.deinit(ctx.alloc);
    }
    try presented.ensureTotalCapacity(ctx.alloc, urls.items.len);
    // `index.ts:2682-2689`: only the single-URL answer carries the image parts.
    var pictures: FetchedImages = .{ .alloc = ctx.alloc };
    defer pictures.deinit();
    // The single-URL details' image fields (`index.ts:2692-2716`), taken from
    // the one page while its image parts are still alive.
    var image_count: usize = 0;
    var page_duration: ?f64 = null;
    var page_mime: ?[]u8 = null;
    var page_status: u16 = 0;
    var page_has_meta = false;
    defer if (page_mime) |mime| ctx.alloc.free(mime);
    var pages: std.ArrayList(UrlContent) = .empty;
    errdefer {
        for (pages.items) |page| page.deinit(record_alloc);
        pages.deinit(record_alloc);
    }
    for (urls.items) |url| {
        const frame_count = argFloat(args, "frames");
        const page = try fetch_mod.extract(ctx, ctx.alloc, url, .{
            .mode = mode,
            .force_clone = argBool(args, "forceClone") orelse false,
            .prompt = if (mode == .answer) null else argString(args, "prompt"),
            .timestamp = argString(args, "timestamp"),
            .frames = if (frame_count) |n| if (std.math.isFinite(n) and n >= 0 and n < @as(f64, @floatFromInt(std.math.maxInt(usize)))) @as(usize, @intFromFloat(@floor(n))) else null else null,
            .model = argString(args, "model"),
            .proxy = argString(args, "proxy"),
        });
        defer page.deinit(ctx.alloc);
        // The frames (one image part and one `Frame at <stamp>` line each) or
        // the single thumbnail a timestamp or a direct image URL answers with
        // (`index.ts:2682-2689`).
        if (urls.items.len == 1) {
            if (page.frames.len > 0) {
                for (page.frames) |frame| try pictures.addFrame(frame);
            } else if (page.thumbnail) |thumbnail| {
                try pictures.add(thumbnail.mime, thumbnail.data);
            }
            image_count = page.frames.len + @as(usize, if (page.thumbnail != null) 1 else 0);
            page_duration = page.duration;
            if (page.carries_meta) {
                page_mime = try ctx.alloc.dupe(u8, page.mime);
                page_status = page.status;
                page_has_meta = true;
            }
        }
        var entry: UrlContent = .{ .url = &.{}, .title = &.{}, .content = &.{}, .@"error" = null };
        var transferred = false;
        errdefer if (!transferred) entry.deinit(record_alloc);
        entry.url = try record_alloc.dupe(u8, page.url);
        entry.title = try record_alloc.dupe(u8, page.title);
        entry.content = try record_alloc.dupe(u8, page.content);
        if (page.@"error") |error_text| entry.@"error" = try record_alloc.dupe(u8, error_text);
        try pages.append(record_alloc, entry);
        transferred = true;

        var presentation: FetchPresentation = .{ .page = entry };
        errdefer presentation.deinit(ctx.alloc);
        if (mode == .answer and page.@"error" == null) {
            if (std.mem.startsWith(u8, page.mime, "image/")) {
                presentation.page.@"error" = @constCast("Page answer requires textual fetched content");
            } else {
                const answer = try answerFetchedPage(ctx, .{
                    .question = argString(args, "prompt").?,
                    .page_text = page.content,
                    .source_url = page.url,
                    .model = argString(args, "answerModel"),
                });
                presentation.answer = answer;
                switch (answer) {
                    .ok => |ok| presentation.page.content = ok.text,
                    .failed => |message| {
                        presentation.error_text = try std.fmt.allocPrint(ctx.alloc, "Page answer failed: {s}", .{message});
                        presentation.page.@"error" = presentation.error_text.?;
                    },
                }
            }
        }
        presented.appendAssumeCapacity(presentation);
    }
    var record: Record = .{ .id = try generateId(record_alloc, ctx.now_ms), .kind = .fetched, .at_ms = ctx.now_ms };
    var retained = false;
    errdefer if (!retained) record.deinit(record_alloc);
    const owned = try pages.toOwnedSlice(record_alloc);
    record.urls = owned;
    const id = try store.retain(record);
    retained = true;

    if (urls.items.len == 1) {
        const page = presented.items[0].page;
        if (page.@"error") |error_text| {
            const text = try std.fmt.allocPrint(ctx.alloc, "Error: {s}", .{error_text});
            return errorOutcome(ctx, text, UrlDetails{
                .urls = urls.items,
                .urlCount = 1,
                .successful = 0,
                .@"error" = error_text,
                .responseId = id,
            });
        }
        const units = try std.unicode.wtf8ToWtf16LeAlloc(ctx.alloc, page.content);
        defer ctx.alloc.free(units);
        var end_offset: usize = @min(units.len, max_inline_content_chars);
        if (end_offset < units.len) {
            // String.lastIndexOf includes the unit at end_offset. A newline
            // exactly at the cap therefore includes one extra unit, as the pin.
            if (std.mem.lastIndexOfScalar(u16, units[0 .. end_offset + 1], '\n')) |line_break| {
                if (line_break >= max_inline_content_chars * 8 / 10) end_offset = line_break + 1;
            }
        }
        const slice = try std.unicode.wtf16LeToWtf8Alloc(ctx.alloc, units[0..end_offset]);
        defer ctx.alloc.free(slice);
        var out: std.Io.Writer.Allocating = .init(ctx.alloc);
        defer out.deinit();
        // The package pushes each image and then its `Frame at <stamp>` block
        // before the text (`index.ts:2682-2686`); the images are the result's
        // own part here, so the lines come first.
        out.writer.writeAll(pictures.lines.items) catch return error.OutOfMemory;
        out.writer.writeAll(slice) catch return error.OutOfMemory;
        const truncated = end_offset < units.len;
        if (truncated) out.writer.print("\n\n---\nShowing {d} of {d} chars, {d} of {d} bytes, and {d} of {d} lines. Use get_search_content({{ responseId: \"{s}\", urlIndex: 0, offset: {d} }}) for the next slice.", .{
            end_offset,
            units.len,
            slice.len,
            page.content.len,
            countLines(slice),
            countLines(page.content),
            id,
            end_offset,
        }) catch return error.OutOfMemory;
        const text = try out.toOwnedSlice();
        // `index.ts:2692-2716`: the image fields of the single-URL details.
        var outcome = try resultOutcomeWith(ctx, text, .{
            .totalChars = units.len,
            .urls = urls.items,
            .urlCount = 1,
            .successful = 1,
            .title = page.title,
            .responseId = id,
            .truncated = truncated,
            .hasImage = image_count > 0,
            .imageCount = image_count,
            .timestamp = argString(args, "timestamp"),
            .frames = argFloat(args, "frames"),
            .duration = page_duration,
            .mode = mode.name(),
            .mimeType = page_mime,
            .status = if (page_has_meta) page_status else null,
        }, .{ .emit_null_optional_fields = false });
        errdefer outcome.deinit(ctx.alloc);
        outcome.images = try pictures.take();
        return outcome;
    }
    var out: std.Io.Writer.Allocating = .init(ctx.alloc);
    defer out.deinit();
    out.writer.writeAll("## Fetched URLs\n\n") catch return error.OutOfMemory;
    var successful: usize = 0;
    for (presented.items) |presentation| {
        const page = presentation.page;
        if (page.@"error") |error_text| {
            out.writer.print("- {s}: Error - {s}\n", .{ page.url, error_text }) catch return error.OutOfMemory;
        } else {
            successful += 1;
            if (page.title.len != 0) {
                out.writer.print("- {s} ({d} chars)\n", .{ page.title, utf16Length(page.content) }) catch return error.OutOfMemory;
            } else {
                out.writer.print("- {s} ({d} chars)\n", .{ page.url, utf16Length(page.content) }) catch return error.OutOfMemory;
            }
        }
    }
    out.writer.print("\n---\nUse get_search_content({{ responseId: \"{s}\", urlIndex: 0 }}) to retrieve bounded content slices.", .{id}) catch return error.OutOfMemory;
    const text = try out.toOwnedSlice();
    return resultOutcome(ctx, text, UrlDetails{
        .urls = urls.items,
        .urlCount = owned.len,
        .successful = successful,
        .responseId = id,
        .mode = mode.name(),
    });
}

fn countLines(text: []const u8) usize {
    var count: usize = 1;
    for (text) |c| {
        if (c == '\n') count += 1;
    }
    return count;
}

const UrlDetails = struct {
    urls: []const []const u8,
    urlCount: usize,
    successful: usize,
    title: []const u8 = "",
    @"error": ?[]const u8 = null,
    responseId: []const u8,
    truncated: bool = false,
    /// The single-URL success fields (`index.ts:2692-2716`), in the package's
    /// order and present in the cases it has them: `hasImage` and `imageCount`
    /// on every single-URL success (`:2703-2704`), `timestamp` and `frames`
    /// when the call passed them (`:2706-2707`), `duration` when the extractor
    /// learned it (`:2708`, `extract.ts:476`), and `mimeType` and `status` when
    /// the page is one of the returns that set them (`:2710-2711`).
    hasImage: ?bool = null,
    imageCount: ?usize = null,
    timestamp: ?[]const u8 = null,
    frames: ?f64 = null,
    duration: ?f64 = null,
    mode: []const u8 = "",
    mimeType: ?[]const u8 = null,
    status: ?u16 = null,
};

// ---------------------------------------------------------------------------
// source_check.
// ---------------------------------------------------------------------------

const Quality = enum {
    official_docs,
    vendor_docs,
    repo_issue,
    blog,
    forum,
    news,
    unknown,

    fn name(self: Quality) []const u8 {
        return switch (self) {
            .official_docs => "official_docs",
            .vendor_docs => "vendor_docs",
            .repo_issue => "repo_issue",
            .blog => "blog",
            .forum => "forum",
            .news => "news",
            .unknown => "unknown",
        };
    }
};

/// `classifySource` (`source-check.ts:77-94`), the same host and path tests in
/// the same order.
fn classifySource(url: []const u8) Quality {
    const host = fetch_mod.hostOf(url);
    const path = fetch_mod.pathOf(url);
    if (containsAny(path, &.{ "/issues/", "/pull/", "/pulls/" })) return .repo_issue;
    if (startsWithAny(host, &.{ "developers.", "docs.", "learn.", "reference." }) or std.mem.endsWith(u8, host, ".github.io")) return .official_docs;
    if (containsAny(path, &.{ "/doc/", "/docs/", "/reference/", "/documentation/" })) return .official_docs;
    if (containsAny(path, &.{ "/documentation/", "/docs/" })) return .vendor_docs;
    if (containsAny(host, &.{ "reuters.com", "bloomberg.com", "techcrunch.com", "theverge.com", "arstechnica.com", "wired.com", "cnet.com", "zdnet.com" })) return .news;
    if (containsAny(path, &.{"/news/"})) return .news;
    if (containsAny(host, &.{ "stackoverflow.com", "serverfault.com", "superuser.com", "discourse.", "community." })) return .forum;
    if (containsAny(path, &.{ "/forum/", "/forums/", "/threads/" })) return .forum;
    if (containsAny(host, &.{ "medium.com", "substack.com", "dev.to", "hashnode." })) return .blog;
    if (containsAny(path, &.{"/blog/"})) return .blog;
    return .unknown;
}

fn containsAny(haystack: []const u8, needles: []const []const u8) bool {
    for (needles) |needle| {
        if (indexOfIgnoreCase(haystack, needle) != null) return true;
    }
    return false;
}

fn indexOfIgnoreCase(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0) return 0;
    if (needle.len > haystack.len) return null;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return i;
    }
    return null;
}

fn startsWithAny(haystack: []const u8, needles: []const []const u8) bool {
    for (needles) |needle| {
        if (haystack.len >= needle.len and std.ascii.eqlIgnoreCase(haystack[0..needle.len], needle)) return true;
    }
    return false;
}

/// One result of the searches. The strings are the run's copies of the
/// provider's answer: the provider's result is freed with its query, while the
/// artifact is rendered after every query has run.
const Source = struct {
    rank: usize,
    url: []u8,
    title: []u8,
    snippet: []u8,
    quality: Quality,

    fn deinit(self: Source, alloc: Allocator) void {
        alloc.free(self.url);
        alloc.free(self.title);
        alloc.free(self.snippet);
    }
};

fn runSourceCheck(ctx: *const plugin.Ctx, args: Value) anyerror!plugin.Outcome {
    const store = ctx.web_access orelse return notConfigured(ctx, "source_check");
    store.enter();
    defer store.leave();
    const claim = argString(args, "claim") orelse {
        return errorOutcome(ctx, try ctx.alloc.dupe(u8, "Error: 'claim' is required."), ErrorDetails{ .@"error" = "Missing claim" });
    };
    var queries: [][]const u8 = &.{};
    var owned_queries = false;
    if (try argStrings(ctx.alloc, args, "queries")) |list| {
        queries = try ctx.alloc.alloc([]const u8, list.len);
        for (list, 0..) |query, i| queries[i] = query;
        ctx.alloc.free(list);
        owned_queries = true;
    } else {
        queries = try ctx.alloc.alloc([]const u8, 1);
        queries[0] = claim;
        owned_queries = true;
    }
    defer if (owned_queries) ctx.alloc.free(queries);

    const opts: providers.Options = .{
        .num_results = providers.Options.normalizeNumResults(argFloat(args, "numResults")),
        .recency = if (argString(args, "recencyFilter")) |recency| providers.Recency.parse(recency) orelse .none else .none,
    };
    var sources: std.ArrayList(Source) = .empty;
    defer {
        for (sources.items) |source| source.deinit(ctx.alloc);
        sources.deinit(ctx.alloc);
    }
    var errors: std.ArrayList(SearchError) = .empty;
    defer {
        for (errors.items) |entry| {
            ctx.alloc.free(entry.query);
            ctx.alloc.free(entry.@"error");
        }
        errors.deinit(ctx.alloc);
    }
    var owned_list: ?[][]const u8 = null;
    defer if (owned_list) |list| ctx.alloc.free(list);
    const selection = try parseSelection(ctx.alloc, args, &owned_list);
    for (queries) |query| {
        var outcome = try runOneQuery(ctx, ctx.alloc, &store.config, selection, query, opts);
        defer outcome.deinit(ctx.alloc);
        switch (outcome) {
            .ok => |response| {
                for (response.results) |result| {
                    if (alreadyListed(sources.items, result.url)) continue;
                    // `[...resultsByUrl.values()].slice(0, 20)` (`index.ts:2500`).
                    if (sources.items.len >= max_source_results) continue;
                    try sources.append(ctx.alloc, .{
                        .rank = sources.items.len + 1,
                        .url = try ctx.alloc.dupe(u8, result.url),
                        .title = try ctx.alloc.dupe(u8, result.title),
                        .snippet = try ctx.alloc.dupe(u8, result.snippet),
                        .quality = classifySource(result.url),
                    });
                }
            },
            .failed => |failure| {
                try errors.append(ctx.alloc, .{
                    .query = try ctx.alloc.dupe(u8, query),
                    .@"error" = try ctx.alloc.dupe(u8, failure.message),
                });
            },
        }
    }
    // `if (params.fetchContent && results.length > 0)` (`index.ts:2504-2513`)
    // reads the five highest-ranked pages through `fetch_content`'s own
    // readable mode. `fetchAllContent` runs them through `p-limit(3)`
    // (`extract.ts:33`, `:1451-1456`); pz fetches them in order.
    var pages: std.ArrayList(fetch_mod.Page) = .empty;
    defer {
        for (pages.items) |page| page.deinit(ctx.alloc);
        pages.deinit(ctx.alloc);
    }
    if (argBool(args, "fetchContent") orelse false) {
        const limit = @min(sources.items.len, fetched_source_limit);
        for (sources.items[0..limit]) |source| {
            if (ctx.canceled()) break;
            try pages.append(ctx.alloc, try fetch_mod.extract(ctx, ctx.alloc, source.url, .{
                .mode = .readable,
                .proxy = argString(args, "proxy"),
            }));
        }
    }
    const id = try generateId(ctx.alloc, ctx.now_ms);
    defer ctx.alloc.free(id);
    var passage_count: usize = 0;
    const artifact = try renderArtifact(ctx, id, claim, sources.items, errors.items, claim, pages.items, &passage_count);
    defer ctx.alloc.free(artifact);

    // `assessClaim` (`source-check.ts:162-175`) counts the artifact's passages,
    // not its sources: a page that fetched adds the sentences it matched.
    const status: []const u8 = if (passage_count == 0) "missing-evidence" else "unclear";
    const confidence: []const u8 = if (passage_count == 0) "0.20" else "0.30";
    const rationale: []const u8 = if (passage_count == 0)
        "No passages were retrieved for the claim."
    else
        "Passages were retrieved, but automated semantic support or contradiction assessment is unavailable; review the cited passages manually.";

    var out: std.Io.Writer.Allocating = .init(ctx.alloc);
    defer out.deinit();
    try out.writer.print("# Source check: {s}\n\n", .{claim});
    try out.writer.print("**Status:** {s} (confidence {s})\n", .{ status, confidence });
    try out.writer.print("**Rationale:** {s}\n", .{rationale});
    if (sources.items.len > 0) {
        try out.writer.writeAll("\n## Sources\n");
        for (sources.items) |source| {
            try out.writer.print("{d}. [{s}] {s}\n   {s}\n", .{ source.rank, source.quality.name(), source.title, source.url });
        }
        try out.writer.writeAll("\n");
    }
    if (errors.items.len > 0) {
        try out.writer.writeAll("Search errors: ");
        for (errors.items, 0..) |entry, i| {
            if (i != 0) try out.writer.writeAll("; ");
            try out.writer.print("{s}: {s}", .{ entry.query, entry.@"error" });
        }
        try out.writer.writeAll("\n");
    }
    try out.writer.print("Artifact responseId: {s} (retrievable via get_search_content).", .{id});
    const text = try out.toOwnedSlice();
    var retained = false;
    errdefer if (!retained) ctx.alloc.free(text);

    var record: Record = .{ .id = try store.alloc.dupe(u8, id), .kind = .research, .at_ms = ctx.now_ms };
    errdefer if (!retained) record.deinit(store.alloc);
    record.artifact = try store.alloc.dupe(u8, artifact);
    _ = try store.retain(record);
    retained = true;
    return resultOutcome(ctx, text, SourceCheckDetails{
        .responseId = id,
        .artifact = artifact,
        .sourceCount = sources.items.len,
        .passageCount = passage_count,
    });
}

/// `results.slice(0, 5)` of `fetchContent` (`index.ts:2505`).
const fetched_source_limit: usize = 5;

/// `[...resultsByUrl.values()].slice(0, 20)` (`index.ts:2500`).
const max_source_results: usize = 20;

const SearchError = struct { query: []u8, @"error": []u8 };

fn alreadyListed(sources: []const Source, url: []const u8) bool {
    for (sources) |source| {
        if (std.mem.eql(u8, source.url, url)) return true;
    }
    return false;
}

/// `ResearchSource` (`source-check.ts:11-21`), its fields in the package's
/// order: `fetch_timestamp` is set for every page that was attempted and
/// `content_hash`/`fetch_error` follow its outcome (`:205-213`).
const ArtifactSource = struct {
    rank: usize,
    url: []const u8,
    title: []const u8,
    snippet: []const u8,
    fetch_timestamp: ?i64 = null,
    content_hash: ?[]const u8 = null,
    quality: []const u8,
    fetched: bool,
    fetch_error: ?[]const u8 = null,
};

/// `ResearchPassage` (`source-check.ts:23-30`).
const ArtifactSpan = struct { start: usize, end: usize };

const ArtifactPassage = struct {
    passage_id: []const u8,
    source_url: []const u8,
    source_rank: usize,
    text: []const u8,
    extraction_span: ?ArtifactSpan = null,
    content_hash: ?[]const u8 = null,
};

const ArtifactClaim = struct {
    claim: []const u8,
    status: []const u8,
    supporting_passages: []const []const u8,
    contradicting_passages: []const []const u8,
    rationale: []const u8,
    confidence: f64,
};

const ArtifactFilters = struct {
    domain_include: []const []const u8 = &.{},
    domain_exclude: []const []const u8 = &.{},
};

const ArtifactError = struct { query: []const u8, @"error": []const u8 };

const Artifact = struct {
    id: []const u8,
    type: []const u8 = "research",
    timestamp: i64,
    query: []const u8,
    sources: []const ArtifactSource,
    passages: []const ArtifactPassage,
    claims: []const ArtifactClaim,
    /// `...(passages.length > 0 ? { content_hash } : {})` (`source-check.ts:222`).
    content_hash: ?[]const u8 = null,
    filters: ArtifactFilters,
    errors: []const ArtifactError,
};

/// `buildPassages` (`source-check.ts:116-146`) over the pages `fetchContent`
/// read (`ExtractedContent[]`): the snippet stays the first passage of its
/// source, and every sentence `extractRelevantSpans` matches follows as
/// `p-<rank>-<n>`, with its span and its hash.
fn renderArtifact(ctx: *const plugin.Ctx, id: []const u8, claim: []const u8, sources: []const Source, errors: []const SearchError, query: []const u8, pages: []const fetch_mod.Page, passage_count: *usize) ![]u8 {
    // The passage ids, the hashes and the extracted sentences live until the
    // artifact is serialized.
    var scratch = std.heap.ArenaAllocator.init(ctx.alloc);
    defer scratch.deinit();
    const artifact_sources = try ctx.alloc.alloc(ArtifactSource, sources.len);
    defer ctx.alloc.free(artifact_sources);
    var passages: std.ArrayList(ArtifactPassage) = .empty;
    defer passages.deinit(ctx.alloc);
    for (sources, 0..) |source, i| {
        // `const page = fetchedByUrl.get(result.url)` (`source-check.ts:204`).
        const page: ?fetch_mod.Page = for (pages) |fetched| {
            if (std.mem.eql(u8, fetched.url, source.url)) break fetched;
        } else null;
        const body: ?[]const u8 = if (page) |found| blk: {
            if (found.@"error" != null or found.content.len == 0) break :blk null;
            break :blk found.content;
        } else null;
        artifact_sources[i] = .{
            .rank = source.rank,
            .url = source.url,
            .title = source.title,
            .snippet = source.snippet,
            .fetch_timestamp = if (page != null) ctx.now_ms else null,
            .content_hash = if (body) |text| try hashContent(scratch.allocator(), text) else null,
            .quality = source.quality.name(),
            .fetched = body != null,
            .fetch_error = if (page) |found| found.@"error" else null,
        };
        if (source.snippet.len != 0) {
            const passage_id = try std.fmt.allocPrint(scratch.allocator(), "p-{d}-0", .{source.rank});
            try passages.append(ctx.alloc, .{
                .passage_id = passage_id,
                .source_url = source.url,
                .source_rank = source.rank,
                .text = source.snippet,
                .content_hash = try hashContent(scratch.allocator(), source.snippet),
            });
        }
        if (body) |text| {
            // `const passageHint = source.snippet?.trim() || hint`
            // (`source-check.ts:127`): the snippet's words win, the claim's
            // are the fallback.
            const snippet = std.mem.trim(u8, source.snippet, " \t\r\n");
            const hint = if (snippet.len != 0) snippet else query;
            const spans = try extractRelevantSpans(scratch.allocator(), ctx.alloc, text, hint);
            defer ctx.alloc.free(spans);
            for (spans, 0..) |span, index| {
                const passage_id = try std.fmt.allocPrint(scratch.allocator(), "p-{d}-{d}", .{ source.rank, index + 1 });
                try passages.append(ctx.alloc, .{
                    .passage_id = passage_id,
                    .source_url = source.url,
                    .source_rank = source.rank,
                    .text = span.text,
                    .extraction_span = .{ .start = span.start, .end = span.end },
                    .content_hash = try hashContent(scratch.allocator(), span.text),
                });
            }
        }
    }
    passage_count.* = passages.items.len;
    const claims = try ctx.alloc.alloc(ArtifactClaim, 1);
    defer ctx.alloc.free(claims);
    const empty: []const []const u8 = &.{};
    if (passages.items.len == 0) {
        claims[0] = .{ .claim = claim, .status = "missing-evidence", .supporting_passages = empty, .contradicting_passages = empty, .rationale = "No passages were retrieved for the claim.", .confidence = 0.2 };
    } else {
        claims[0] = .{ .claim = claim, .status = "unclear", .supporting_passages = empty, .contradicting_passages = empty, .rationale = "Passages were retrieved, but automated semantic support or contradiction assessment is unavailable; review the cited passages manually.", .confidence = 0.3 };
    }
    var artifact_errors: std.ArrayList(ArtifactError) = .empty;
    defer artifact_errors.deinit(ctx.alloc);
    for (errors) |entry| try artifact_errors.append(ctx.alloc, .{ .query = entry.query, .@"error" = entry.@"error" });
    // A page that failed to fetch is reported per source (`fetch_error`), and
    // R-03's artifact lists it among its `errors` too.
    for (pages) |page| {
        const message = page.@"error" orelse continue;
        try artifact_errors.append(ctx.alloc, .{ .query = page.url, .@"error" = message });
    }
    var content_hash: ?[]const u8 = null;
    if (passages.items.len != 0) {
        var joined: std.Io.Writer.Allocating = .init(ctx.alloc);
        defer joined.deinit();
        for (passages.items, 0..) |passage, i| {
            if (i != 0) try joined.writer.writeByte('\n');
            try joined.writer.writeAll(passage.text);
        }
        content_hash = try hashContent(scratch.allocator(), joined.written());
    }
    const artifact: Artifact = .{
        .id = id,
        .timestamp = ctx.now_ms,
        .query = query,
        .sources = artifact_sources,
        .passages = passages.items,
        .claims = claims,
        .content_hash = content_hash,
        .filters = .{},
        .errors = artifact_errors.items,
    };
    return json_strings.projectedAlloc(ctx.alloc, artifact, .{ .emit_null_optional_fields = false });
}

/// `hashContent` (`source-check.ts:96-98`): `sha256:<hex>`.
fn hashContent(alloc: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(text, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    return std.fmt.allocPrint(alloc, "sha256:{s}", .{&hex});
}

/// One sentence `extractRelevantSpans` kept, with its offsets in the page.
const Span = struct { text: []const u8, start: usize, end: usize };

/// `extractRelevantSpans` (`source-check.ts:106-114`): the sentences of
/// `content` that share at least one of the hint's terms, best first, at most
/// three. The sentences borrow `content`; the returned list is the caller's.
fn extractRelevantSpans(scratch: Allocator, alloc: Allocator, content: []const u8, hint: []const u8) Allocator.Error![]Span {
    const terms = try tokenize(scratch, hint);
    if (terms.len == 0) return &.{};
    const Scored = struct {
        span: Span,
        index: usize,
        score: usize,
    };
    var sentences: std.ArrayList(Sentence) = .empty;
    defer sentences.deinit(scratch);
    try collectSentences(scratch, content, &sentences);
    var scored: std.ArrayList(Scored) = .empty;
    defer scored.deinit(alloc);
    for (sentences.items, 0..) |raw, index| {
        // `raw.trim()` keeps the sentence and its offset in the page
        // (`:110-112`).
        const text = std.mem.trim(u8, raw.text, " \t\r\n\x0b\x0c");
        if (text.len == 0 or text.len > 400) continue;
        var score: usize = 0;
        for (terms) |term| {
            if (indexOfIgnoreCase(text, term) != null) score += 1;
        }
        if (score == 0) continue;
        const leading = @intFromPtr(text.ptr) - @intFromPtr(raw.text.ptr);
        try scored.append(alloc, .{
            .span = .{ .text = text, .start = raw.start + leading, .end = raw.start + leading + text.len },
            .index = index,
            .score = score,
        });
    }
    std.sort.block(Scored, scored.items, {}, struct {
        fn lessThan(_: void, left: Scored, right: Scored) bool {
            if (left.score != right.score) return left.score > right.score;
            return left.index < right.index;
        }
    }.lessThan);
    const kept = @min(scored.items.len, 3);
    const out = try alloc.alloc(Span, kept);
    for (out, scored.items[0..kept]) |*span, item| span.* = item.span;
    return out;
}

/// `tokenize` (`source-check.ts:100-102`): the unique lowercase terms longer
/// than three characters, in first-appearance order.
fn tokenize(scratch: Allocator, value: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var start: ?usize = null;
    var i: usize = 0;
    while (i <= value.len) : (i += 1) {
        const is_term = i < value.len and std.ascii.isAlphanumeric(value[i]);
        if (is_term) {
            if (start == null) start = i;
            continue;
        }
        const begun = start orelse continue;
        start = null;
        const term = value[begun..i];
        if (term.len <= 3) continue;
        const lower = try scratch.alloc(u8, term.len);
        for (term, 0..) |c, j| lower[j] = std.ascii.toLower(c);
        var seen = false;
        for (out.items) |held| {
            if (std.mem.eql(u8, held, lower)) seen = true;
        }
        if (!seen) try out.append(scratch, lower);
    }
    return out.items;
}

/// The sentences of `content` as the package's
/// `/[^.!?]+(?:[.!?]+(?=\s|$)|$)/g` finds them (`source-check.ts:108`): a run
/// without `.`, `!` or `?`, then a punctuation run followed by whitespace or
/// the end, or the end of the text itself. A failed match advances one byte,
/// as the regular expression engine does.
const Sentence = struct { text: []const u8, start: usize };

fn collectSentences(alloc: Allocator, content: []const u8, out: *std.ArrayList(Sentence)) Allocator.Error!void {
    var i: usize = 0;
    while (i < content.len) {
        var end = i;
        while (end < content.len and content[end] != '.' and content[end] != '!' and content[end] != '?') end += 1;
        if (end == i) {
            i += 1;
            continue;
        }
        if (end == content.len) {
            try out.append(alloc, .{ .text = content[i..end], .start = i });
            return;
        }
        var after = end;
        while (after < content.len and (content[after] == '.' or content[after] == '!' or content[after] == '?')) after += 1;
        if (after == content.len or std.ascii.isWhitespace(content[after])) {
            try out.append(alloc, .{ .text = content[i..after], .start = i });
            i = after;
            continue;
        }
        i += 1;
    }
}

const SourceCheckDetails = struct {
    responseId: []const u8,
    artifact: []const u8,
    sourceCount: usize,
    passageCount: usize,
};

// ---------------------------------------------------------------------------
// get_search_content.
// ---------------------------------------------------------------------------

fn runGetSearchContent(ctx: *const plugin.Ctx, args: Value) anyerror!plugin.Outcome {
    // This retained-content path only writes to allocating memory writers.
    // Their WriteFailed means allocation failed, not a transport/write error.
    return getSearchContent(ctx, args) catch |err| switch (err) {
        error.WriteFailed => error.OutOfMemory,
        else => err,
    };
}

fn getSearchContent(ctx: *const plugin.Ctx, args: Value) anyerror!plugin.Outcome {
    const store = ctx.web_access orelse return notConfigured(ctx, "get_search_content");
    store.enter();
    defer store.leave();
    const response_id = argString(args, "responseId") orelse return invalidArgs(ctx, "get_search_content");
    // `normalizeFindMode` runs first (`index.ts:704-706`): a bad mode throws
    // before any record lookup or index check.
    if (argObject(args)) |o| if (o.get("findMode")) |mode_value| {
        const valid = switch (mode_value) {
            .string => |m| find_mod.Mode.parse(m) != null,
            else => false,
        };
        if (!valid) return .{ .text = try ctx.alloc.dupe(u8, "findMode must be \"exact\", \"case-insensitive\", or \"fuzzy\""), .is_err = true };
        const has = o.contains("findText");
        if (!has) {
            const shown = try inputValue(ctx.alloc, mode_value);
            defer ctx.alloc.free(shown);
            const text = try std.fmt.allocPrint(ctx.alloc, "findMode {s} requires findText; provide findText or omit findMode.", .{shown});
            return errorOutcome(ctx, text, .{ .@"error" = "findMode requires findText" });
        }
    };
    const record = store.find(response_id) orelse {
        var tmp = std.heap.ArenaAllocator.init(ctx.alloc);
        defer tmp.deinit();
        const text = try std.fmt.allocPrint(ctx.alloc, "Error: No stored results for responseId {s}. Use a responseId returned by {s}.", .{ try quoted(tmp.allocator(), response_id), stored_content_sources });
        return errorOutcome(ctx, text, .{ .@"error" = "Not found", .responseId = response_id });
    };
    return switch (record.kind) {
        .search => readSearchContent(ctx, record, args),
        .fetched => readFetchedContent(ctx, record, args),
        .research => readResearchContent(ctx, record, args),
    };
}

const Page = struct { offset: usize, limit: usize };
const PageResult = union(enum) { page: Page, fail: plugin.Outcome };

/// A JSON number that is an integer, as `Number.isInteger` sees it.
fn wholeNumber(value: Value) ?i64 {
    const f: f64 = switch (value) {
        .integer => |i| return i,
        .float => |x| x,
        .number_string => |text| std.fmt.parseFloat(f64, text) catch return null,
        else => return null,
    };
    if (!std.math.isFinite(f) or @floor(f) != f or @abs(f) > 9.0e15) return null;
    return @intFromFloat(f);
}

/// `offset` and `limit` as the package validates them, in its order: an
/// absent or null value takes the default, anything else must be valid.
/// `findText` calls never reach this (offset and limit are ignored then).
fn pageOf(ctx: *const plugin.Ctx, args: Value, what: []const u8) anyerror!PageResult {
    const object = argObject(args);
    var offset: usize = 0;
    var limit: usize = max_inline_content_chars;
    if (object) |o| {
        if (o.get("offset")) |raw| if (raw != .null) {
            const whole = wholeNumber(raw);
            if (whole == null or whole.? < 0) {
                const shown = try inputValue(ctx.alloc, raw);
                defer ctx.alloc.free(shown);
                const text = try std.fmt.allocPrint(ctx.alloc, "Invalid offset: received {s} for {s}; offset must be a non-negative integer. Use 0 or a larger integer.", .{ shown, what });
                return .{ .fail = try errorOutcome(ctx, text, .{ .@"error" = "Invalid offset", .offset = raw }) };
            }
            offset = @intCast(whole.?);
        };
        if (o.get("limit")) |raw| if (raw != .null) {
            const whole = wholeNumber(raw);
            if (whole == null or whole.? <= 0 or whole.? > max_inline_content_chars) {
                const shown = try inputValue(ctx.alloc, raw);
                defer ctx.alloc.free(shown);
                const text = try std.fmt.allocPrint(ctx.alloc, "Invalid limit: received {s} for {s}; limit must be an integer from 1 to {d}. Use a value in that range.", .{ shown, what, max_inline_content_chars });
                return .{ .fail = try errorOutcome(ctx, text, .{ .@"error" = "Invalid limit", .limit = raw, .maxLimit = max_inline_content_chars }) };
            }
            limit = @intCast(whole.?);
        };
    }
    return .{ .page = .{ .offset = offset, .limit = limit } };
}

const find_mod = @import("web_access_find.zig");
const uni = @import("web_access_unicode.zig");

/// One `queryResults` entry of `findContent`'s result, spread into details.
const QueryCount = struct { query: []const u8, matchCount: usize };

/// What a find runs on: names the error text and the details shape.
const FindKind = union(enum) {
    research,
    search: usize,
    fetch: usize,
};

const FindResearch = struct {
    responseId: []const u8,
    type: []const u8 = "research",
    contentLength: usize,
    findMode: []const u8,
    matchCount: usize,
    returnedMatches: usize,
    queryResults: []const QueryCount,
};

const FindSearch = struct {
    responseId: []const u8,
    query: []const u8,
    resultCount: usize,
    contentLength: usize,
    findMode: []const u8,
    matchCount: usize,
    returnedMatches: usize,
    queryResults: []const QueryCount,
};

const FindFetch = struct {
    url: []const u8,
    title: []const u8,
    contentLength: usize,
    findMode: []const u8,
    matchCount: usize,
    returnedMatches: usize,
    queryResults: []const QueryCount,
};

/// `findText` as the package reads it: a string or an array of strings; any
/// other member is an error rather than a silent drop.
fn findStrings(alloc: Allocator, args: Value, bad: *?[]const u8) anyerror!?[][]const u8 {
    const object = argObject(args) orelse return null;
    const value = object.get("findText") orelse return null;
    const not_fn = "query.trim is not a function";
    switch (value) {
        .null => {
            bad.* = "Cannot read properties of null (reading 'trim')";
            return null;
        },
        .string => |text| {
            const one = try alloc.alloc([]const u8, 1);
            one[0] = text;
            return one;
        },
        .array => |array| {
            var out: std.ArrayList([]const u8) = .empty;
            errdefer out.deinit(alloc);
            for (array.items) |item| switch (item) {
                .string => |text| try out.append(alloc, text),
                .null => {
                    bad.* = "Cannot read properties of null (reading 'trim')";
                    return error.InvalidFindText;
                },
                else => {
                    bad.* = not_fn;
                    return error.InvalidFindText;
                },
            };
            return try out.toOwnedSlice(alloc);
        },
        else => {
            bad.* = not_fn;
            return error.InvalidFindText;
        },
    }
}

/// JS `JSON.stringify` of a value, as `formatInputValue` prints it.
fn inputValue(alloc: Allocator, value: Value) ![]u8 {
    switch (value) {
        .float => |f| if (std.math.isNan(f)) return alloc.dupe(u8, "NaN"),
        else => {},
    }
    return json_strings.projectedAlloc(alloc, value, .{});
}

/// `findText` of one stored body; null when the call carries no `findText`.
fn findIn(ctx: *const plugin.Ctx, args: Value, record: *const Record, content: []const u8, header: []const u8, kind: FindKind) anyerror!?plugin.Outcome {
    var bad: ?[]const u8 = null;
    const found_raw = findStrings(ctx.alloc, args, &bad) catch |err| switch (err) {
        error.InvalidFindText => null,
        else => return err,
    };
    const raw: [][]const u8 = if (found_raw) |list| list else if (bad == null) return null else &.{};
    defer if (found_raw) |list| ctx.alloc.free(list);
    const mode = if (argString(args, "findMode")) |m| find_mod.Mode.parse(m).? else find_mod.Mode.case_insensitive;
    if (bad != null or !try find_mod.anyNonEmpty(ctx.alloc, raw)) {
        // `query.trim` throws inside the package's `try`: the same failure shape.
        const reason = bad orelse "findText must contain at least one non-empty string";
        const find_json = try inputValue(ctx.alloc, (argObject(args).?).get("findText").?);
        defer ctx.alloc.free(find_json);
        const id_json = try inputValue(ctx.alloc, .{ .string = record.id });
        defer ctx.alloc.free(id_json);
        const where = switch (kind) {
            .research => try std.fmt.allocPrint(ctx.alloc, "research artifact", .{}),
            .search => |at| blk: {
                const qj = try inputValue(ctx.alloc, .{ .string = record.queries[at].query });
                defer ctx.alloc.free(qj);
                break :blk try std.fmt.allocPrint(ctx.alloc, "query {s}", .{qj});
            },
            .fetch => |at| blk: {
                const uj = try inputValue(ctx.alloc, .{ .string = record.urls[at].url });
                defer ctx.alloc.free(uj);
                break :blk try std.fmt.allocPrint(ctx.alloc, "URL {s}", .{uj});
            },
        };
        defer ctx.alloc.free(where);
        const text = try std.fmt.allocPrint(ctx.alloc, "Unable to find {s} in {s} for responseId {s}: {s}. Check findText and use a supported findMode.", .{ find_json, where, id_json, reason });
        return try switch (kind) {
            .research => errorOutcome(ctx, text, .{ .@"error" = reason, .responseId = record.id, .type = "research" }),
            .search => |at| errorOutcome(ctx, text, .{ .@"error" = reason, .query = record.queries[at].query }),
            .fetch => |at| errorOutcome(ctx, text, .{ .@"error" = reason, .url = record.urls[at].url }),
        };
    }
    var found = try find_mod.findContent(ctx.alloc, content, raw, mode);
    defer found.deinit(ctx.alloc);
    const length = find_mod.utf16Len(content);
    const counts = try ctx.alloc.alloc(QueryCount, found.query_results.len);
    defer ctx.alloc.free(counts);
    for (found.query_results, counts) |q, *c| c.* = .{ .query = q.query, .matchCount = q.match_count };
    // resultOutcome consumes text, including on details serialization failure.
    // Allocate it after the temporary counts so no later allocation can leak it.
    const text = try std.fmt.allocPrint(ctx.alloc, "{s}{s}", .{ header, found.text });
    return try switch (kind) {
        .research => resultOutcome(ctx, text, FindResearch{
            .responseId = record.id,
            .contentLength = length,
            .findMode = mode.label(),
            .matchCount = found.match_count,
            .returnedMatches = found.returned_matches,
            .queryResults = counts,
        }),
        .search => |at| resultOutcome(ctx, text, FindSearch{
            .responseId = record.id,
            .query = record.queries[at].query,
            .resultCount = record.queries[at].results.len,
            .contentLength = length,
            .findMode = mode.label(),
            .matchCount = found.match_count,
            .returnedMatches = found.returned_matches,
            .queryResults = counts,
        }),
        .fetch => |at| resultOutcome(ctx, text, FindFetch{
            .url = record.urls[at].url,
            .title = record.urls[at].title,
            .contentLength = length,
            .findMode = mode.label(),
            .matchCount = found.match_count,
            .returnedMatches = found.returned_matches,
            .queryResults = counts,
        }),
    };
}

/// A JSON string literal, as `JSON.stringify` writes one.
fn quoted(alloc: Allocator, text: []const u8) ![]u8 {
    return json_strings.projectedAlloc(alloc, text, .{});
}

/// `value.trim() === ""` of the package, on a stored UTF-8 string.
fn blankText(text: []const u8) bool {
    var it = (std.unicode.Utf8View.init(text) catch return false).iterator();
    while (it.nextCodepoint()) |cp| if (!uni.isJsSpace(cp)) return false;
    return true;
}

/// An argument the package keeps: a string that is not blank after trim.
fn nameArg(args: Value, name: []const u8) ?[]const u8 {
    const text = argString(args, name) orelse return null;
    return if (blankText(text)) null else text;
}

/// A whole-number index that names an entry of a list of `len`.
fn pickIndex(value: Value, len: usize) ?usize {
    const whole = wholeNumber(value) orelse return null;
    if (whole < 0 or @as(usize, @intCast(whole)) >= len) return null;
    return @intCast(whole);
}

fn lastIndex(len: usize) i64 {
    return @as(i64, @intCast(len)) - 1;
}

fn readSearchContent(ctx: *const plugin.Ctx, record: *const Record, args: Value) anyerror!plugin.Outcome {
    var tmp = std.heap.ArenaAllocator.init(ctx.alloc);
    defer tmp.deinit();
    var index: ?usize = null;
    const raw_index: ?Value = if (nameArg(args, "query") != null) null else if (argObject(args)) |o| o.get("queryIndex") else null;
    if (raw_index) |raw| {
        index = pickIndex(raw, record.queries.len);
        if (index == null) {
            const shown = try inputValue(tmp.allocator(), raw);
            const text = try std.fmt.allocPrint(ctx.alloc, "Query index {s} is out of range for responseId {s}. Received queryIndex={s}; valid indexes are 0-{d}. Available queries: {s}. Use one of the available indexes.", .{ shown, try quoted(tmp.allocator(), record.id), shown, lastIndex(record.queries.len), try queriesList(tmp.allocator(), record) });
            return errorOutcome(ctx, text, .{ .@"error" = "Index out of range" });
        }
    } else if (nameArg(args, "query")) |query| {
        for (record.queries, 0..) |entry, i| {
            if (std.mem.eql(u8, entry.query, query)) {
                index = i;
                break;
            }
        }
        if (index == null) {
            const text = try std.fmt.allocPrint(ctx.alloc, "Query {s} was not found for responseId {s}. Received query={s}. Available queries: {s}. Use one of the available queries or queryIndex.", .{ try quoted(tmp.allocator(), query), try quoted(tmp.allocator(), record.id), try quoted(tmp.allocator(), query), try queriesList(tmp.allocator(), record) });
            return errorOutcome(ctx, text, .{ .@"error" = "Query not found" });
        }
    } else {
        const text = try std.fmt.allocPrint(ctx.alloc, "Specify query or queryIndex for responseId {s}. Available queries: {s}.", .{ try quoted(tmp.allocator(), record.id), try queriesList(tmp.allocator(), record) });
        return errorOutcome(ctx, text, .{ .@"error" = "No query specified" });
    }
    const at = index.?;
    const query = record.queries[at];
    if (query.@"error") |error_text| {
        const text = try std.fmt.allocPrint(ctx.alloc, "Error retrieving query {s} from responseId {s}: {s}. Check the stored search result and retry with another query or queryIndex if needed.", .{ try quoted(tmp.allocator(), query.query), try quoted(tmp.allocator(), record.id), error_text });
        return errorOutcome(ctx, text, .{ .@"error" = error_text, .query = query.query });
    }
    const full = try formatFullResults(ctx.alloc, query);
    defer ctx.alloc.free(full);
    if (try findIn(ctx, args, record, full, "", .{ .search = at })) |o| return o;
    const what = try std.fmt.allocPrint(tmp.allocator(), "query {s}", .{try quoted(tmp.allocator(), query.query)});
    const paged = try pageOf(ctx, args, what);
    const win = switch (paged) {
        .fail => |o| return o,
        .page => |p| p,
    };
    const offset = win.offset;
    const limit = win.limit;
    // Offsets count UTF-16 units, as the pinned `fullResults.slice` does.
    const units = try std.unicode.wtf8ToWtf16LeAlloc(ctx.alloc, full);
    defer ctx.alloc.free(units);
    if (offset > units.len) {
        const text = try std.fmt.allocPrint(ctx.alloc, "Offset {d} is out of range for query {s} in responseId {s}. Received offset {d}; valid range is 0-{d}. Use an offset within that range.", .{ offset, try quoted(tmp.allocator(), query.query), try quoted(tmp.allocator(), record.id), offset, units.len });
        return errorOutcome(ctx, text, .{ .@"error" = "Offset out of range", .offset = offset, .contentLength = units.len });
    }
    // The continuation shares the global cap: shrink the slice until both fit.
    var returned = @min(limit, units.len - offset);
    var end = offset + returned;
    var continuation: []u8 = &.{};
    defer ctx.alloc.free(continuation);
    while (end < units.len) {
        ctx.alloc.free(continuation);
        continuation = &.{};
        continuation = try std.fmt.allocPrint(ctx.alloc, "\n\n---\nShowing chars {d}-{d} of {d}. Use get_search_content({{ responseId: \"{s}\", queryIndex: {d}, offset: {d}, limit: {d} }}) for the next slice.", .{ offset, end, units.len, record.id, at, end, limit });
        const note = try std.unicode.wtf8ToWtf16LeAlloc(ctx.alloc, continuation);
        const note_len = note.len;
        ctx.alloc.free(note);
        const total = returned + note_len;
        if (total <= max_inline_content_chars) break;
        returned -= @min(returned, total - max_inline_content_chars);
        end = offset + returned;
    }
    const has_more = end < units.len;
    const slice = try std.unicode.wtf16LeToWtf8Alloc(ctx.alloc, units[offset..end]);
    defer ctx.alloc.free(slice);
    var out: std.Io.Writer.Allocating = .init(ctx.alloc);
    defer out.deinit();
    try out.writer.writeAll(slice);
    if (has_more) try out.writer.writeAll(continuation);
    const text = try out.toOwnedSlice();
    return resultOutcome(ctx, text, ContentDetails{
        .responseId = record.id,
        .query = query.query,
        .resultCount = query.results.len,
        .contentLength = units.len,
        .offset = offset,
        .limit = limit,
        .returnedChars = returned,
        .nextOffset = if (has_more) end else null,
        .truncated = has_more,
    });
}

fn queriesList(alloc: Allocator, record: *const Record) ![]u8 {
    if (record.queries.len == 0) return alloc.dupe(u8, "none");
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    for (record.queries, 0..) |query, i| {
        if (i != 0) try out.writer.writeAll(", ");
        try out.writer.print("{d}: \"{s}\"", .{ i, query.query });
    }
    return out.toOwnedSlice();
}

/// `formatFullResults` (`index.ts:783-793`).
fn formatFullResults(alloc: Allocator, query: QueryResult) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.print("## Results for: \"{s}\"\n\n", .{query.query});
    if (query.provider.len != 0) try out.writer.print("**Provider:** {s}\n\n", .{query.provider});
    if (query.answer.len != 0) try out.writer.print("{s}\n\n---\n\n", .{query.answer});
    for (query.results) |result| {
        try out.writer.print("### {s}\n{s}", .{ result.title, result.url });
        if (result.snippet.len != 0) try out.writer.print("\n\n{s}", .{result.snippet});
        try out.writer.writeAll("\n\n");
    }
    return out.toOwnedSlice();
}

fn readFetchedContent(ctx: *const plugin.Ctx, record: *const Record, args: Value) anyerror!plugin.Outcome {
    var tmp = std.heap.ArenaAllocator.init(ctx.alloc);
    defer tmp.deinit();
    var index: ?usize = null;
    const raw_index: ?Value = if (nameArg(args, "url") != null) null else if (argObject(args)) |o| o.get("urlIndex") else null;
    if (raw_index) |raw| {
        index = pickIndex(raw, record.urls.len);
        if (index == null) {
            const shown = try inputValue(tmp.allocator(), raw);
            const text = try std.fmt.allocPrint(ctx.alloc, "URL index {s} is out of range for responseId {s}. Received urlIndex={s}; valid indexes are 0-{d}. Available URLs:\n  {s}\nUse one of the available indexes.", .{ shown, try quoted(tmp.allocator(), record.id), shown, lastIndex(record.urls.len), try urlsList(tmp.allocator(), record, true) });
            return errorOutcome(ctx, text, .{ .@"error" = "Index out of range" });
        }
    } else if (nameArg(args, "url")) |url| {
        for (record.urls, 0..) |entry, i| {
            if (std.mem.eql(u8, entry.url, url)) {
                index = i;
                break;
            }
        }
        if (index == null) {
            const text = try std.fmt.allocPrint(ctx.alloc, "URL {s} was not found for responseId {s}. Received url={s}. Available URLs:\n  {s}\nUse one of the available URLs or urlIndex.", .{ try quoted(tmp.allocator(), url), try quoted(tmp.allocator(), record.id), try quoted(tmp.allocator(), url), try urlsList(tmp.allocator(), record, false) });
            return errorOutcome(ctx, text, .{ .@"error" = "URL not found" });
        }
    } else {
        const text = try std.fmt.allocPrint(ctx.alloc, "Specify url or urlIndex for responseId {s}. Available URLs:\n  {s}", .{ try quoted(tmp.allocator(), record.id), try urlsList(tmp.allocator(), record, true) });
        return errorOutcome(ctx, text, .{ .@"error" = "No URL specified" });
    }
    const at = index.?;
    const page = record.urls[at];
    if (page.@"error") |error_text| {
        const text = try std.fmt.allocPrint(ctx.alloc, "Error retrieving URL {s} from responseId {s}: {s}. Check the stored fetch result and retry with another URL or urlIndex if needed.", .{ try quoted(tmp.allocator(), page.url), try quoted(tmp.allocator(), record.id), error_text });
        return errorOutcome(ctx, text, .{ .@"error" = error_text, .url = page.url });
    }
    {
        const title0 = if (page.title.len != 0) page.title else page.url;
        const header = try std.fmt.allocPrint(ctx.alloc, "# {s}\n\n", .{title0});
        defer ctx.alloc.free(header);
        if (try findIn(ctx, args, record, page.content, header, .{ .fetch = at })) |o| return o;
    }
    const what = try std.fmt.allocPrint(tmp.allocator(), "URL {s}", .{try quoted(tmp.allocator(), page.url)});
    const paged = try pageOf(ctx, args, what);
    const win = switch (paged) {
        .fail => |o| return o,
        .page => |p| p,
    };
    const offset = win.offset;
    const limit = win.limit;
    const units = try std.unicode.wtf8ToWtf16LeAlloc(ctx.alloc, page.content);
    defer ctx.alloc.free(units);
    if (offset > units.len) {
        const text = try std.fmt.allocPrint(ctx.alloc, "Offset {d} is out of range for URL {s} in responseId {s}. Received offset {d}; valid range is 0-{d}. Use an offset within that range.", .{ offset, try quoted(tmp.allocator(), page.url), try quoted(tmp.allocator(), record.id), offset, units.len });
        return errorOutcome(ctx, text, .{ .@"error" = "Offset out of range", .offset = offset, .contentLength = units.len });
    }
    const end = @min(units.len, offset + limit);
    const slice = try std.unicode.wtf16LeToWtf8Alloc(ctx.alloc, units[offset..end]);
    defer ctx.alloc.free(slice);
    const title = if (page.title.len != 0) page.title else page.url;
    var out: std.Io.Writer.Allocating = .init(ctx.alloc);
    defer out.deinit();
    try out.writer.print("# {s}\n\n{s}", .{ title, slice });
    const has_more = end < units.len;
    if (has_more or offset > 0) {
        try out.writer.print("\n\n---\nShowing chars {d}-{d} of {d}.", .{ offset, end, units.len });
        if (has_more) try out.writer.print(" Use get_search_content({{ responseId: \"{s}\", urlIndex: {d}, offset: {d}, limit: {d} }}) for the next slice.", .{ record.id, at, end, limit });
    }
    const text = try out.toOwnedSlice();
    return resultOutcome(ctx, text, FetchContentDetails{
        .url = page.url,
        .title = page.title,
        .contentLength = units.len,
        .offset = offset,
        .limit = limit,
        .returnedChars = end - offset,
        .nextOffset = if (has_more) end else null,
        .truncated = has_more,
    });
}

fn urlsList(alloc: Allocator, record: *const Record, indexed: bool) ![]u8 {
    if (record.urls.len == 0) return alloc.dupe(u8, "  none");
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    for (record.urls, 0..) |entry, i| {
        if (i != 0) try out.writer.writeAll("\n  ");
        if (indexed) try out.writer.print("{d}: ", .{i});
        try out.writer.writeAll(entry.url);
    }
    return out.toOwnedSlice();
}

fn readResearchContent(ctx: *const plugin.Ctx, record: *const Record, args: Value) anyerror!plugin.Outcome {
    var tmp = std.heap.ArenaAllocator.init(ctx.alloc);
    defer tmp.deinit();
    const compact = record.artifact orelse {
        const text = try std.fmt.allocPrint(ctx.alloc, "Error: stored research artifact for responseId {s} was not found. Use a responseId returned by {s}.", .{ try quoted(tmp.allocator(), record.id), stored_content_sources });
        return errorOutcome(ctx, text, .{ .@"error" = "Artifact not found" });
    };
    // `JSON.stringify(artifact, null, 2)`: the store keeps it compact.
    const parsed = try @import("../../session/pi_json.zig").parseLeaky(tmp.allocator(), compact, .{});
    const artifact = try json_strings.projectedAlloc(ctx.alloc, parsed, .{ .whitespace = .indent_2 });
    defer ctx.alloc.free(artifact);
    if (try findIn(ctx, args, record, artifact, "", .research)) |o| return o;
    const what = try std.fmt.allocPrint(tmp.allocator(), "responseId {s}", .{try quoted(tmp.allocator(), record.id)});
    const paged = try pageOf(ctx, args, what);
    const win = switch (paged) {
        .fail => |o| return o,
        .page => |p| p,
    };
    const offset = win.offset;
    const limit = win.limit;
    // Offsets are UTF-16 units of the pretty text, as `serialized.slice` takes.
    const units = try std.unicode.wtf8ToWtf16LeAlloc(ctx.alloc, artifact);
    defer ctx.alloc.free(units);
    if (offset > units.len) {
        const text = try std.fmt.allocPrint(ctx.alloc, "Offset {d} is out of range for responseId {s}. Received offset {d}; valid range is 0-{d}. Use an offset within that range.", .{ offset, try quoted(tmp.allocator(), record.id), offset, units.len });
        return errorOutcome(ctx, text, .{ .@"error" = "Offset out of range", .offset = offset, .contentLength = units.len });
    }
    const end = @min(units.len, offset + limit);
    const text = try std.unicode.wtf16LeToWtf8Alloc(ctx.alloc, units[offset..end]);
    return resultOutcome(ctx, text, ResearchDetails{
        .responseId = record.id,
        .type = "research",
        .contentLength = units.len,
        .offset = offset,
        .limit = limit,
        .returnedChars = end - offset,
        .nextOffset = if (end < units.len) end else null,
        .truncated = end < units.len,
    });
}

const ContentDetails = struct {
    responseId: []const u8,
    query: []const u8,
    resultCount: usize,
    contentLength: usize,
    offset: usize,
    limit: usize,
    returnedChars: usize,
    nextOffset: ?usize,
    truncated: bool,
};

const ResearchDetails = struct {
    responseId: []const u8,
    type: []const u8,
    contentLength: usize,
    offset: usize,
    limit: usize,
    returnedChars: usize,
    nextOffset: ?usize,
    truncated: bool,
};

const FetchContentDetails = struct {
    url: []const u8,
    title: []const u8,
    contentLength: usize,
    offset: usize,
    limit: usize,
    returnedChars: usize,
    nextOffset: ?usize,
    truncated: bool,
};

// ---------------------------------------------------------------------------
// ENV-WIN: an endpoint read from the environment, kept by the store.
// ---------------------------------------------------------------------------

test "PZZ parallel searches each answer with their own id" {
    const alloc = std.testing.allocator;
    const Search = struct {
        fn run(store: *Store, n: usize, err: *?anyerror) void {
            for (0..12) |i| once(store, n, i) catch |e| {
                err.* = e;
                return;
            };
        }
        fn once(store: *Store, n: usize, i: usize) !void {
            var buf: [96]u8 = undefined;
            // A provider pz does not have fails at once, and is kept all the same.
            const raw = try std.fmt.bufPrint(&buf, "{{\"query\":\"q{d}-{d}\",\"provider\":\"nobody\"}}", .{ n, i });
            const args = try std.json.parseFromSlice(Value, alloc, raw, .{});
            defer args.deinit();
            const ctx = plugin.Ctx{ .alloc = alloc, .web_access = store, .now_ms = 1 };
            const out = try runSearch(&ctx, args.value);
            defer out.deinit(alloc);
            const details = try std.json.parseFromSlice(Value, alloc, out.details_json.?, .{});
            defer details.deinit();
            store.enter();
            defer store.leave();
            const record = store.find(details.value.object.get("searchId").?.string) orelse return error.LostRecord;
            try std.testing.expectEqualStrings(args.value.object.get("query").?.string, record.queries[0].query);
        }
        // The run's mirror is slow, which is when another search can end.
        fn mirror(_: ?*const anyopaque, _: *const Record) void {
            iog.sleepNs(100 * std.time.ns_per_us) catch {};
        }
    };
    var store = Store.init(alloc);
    defer store.deinit();
    store.on_retain = .{ .func = Search.mirror };
    var threads: [4]std.Thread = undefined;
    var errs: [4]?anyerror = @splat(null);
    for (&threads, &errs, 0..) |*thread, *err, n| thread.* = try std.Thread.spawn(.{}, Search.run, .{ &store, n, err });
    for (threads) |thread| thread.join();
    for (errs) |err| if (err) |e| return e;
}

test "PZZ a page stays readable while a call uses it, and is freed after" {
    const alloc = std.testing.allocator;
    var store = Store.init(alloc);
    defer store.deinit();
    const old = try store.retain(.{ .id = try alloc.dupe(u8, "old"), .kind = .fetched, .at_ms = 1 });
    store.enter();
    store.enter();
    const read = store.find("old").?;
    for (0..Store.max_records) |i| {
        _ = try store.retain(.{ .id = try std.fmt.allocPrint(alloc, "n{d}", .{i}), .kind = .fetched, .at_ms = 2 });
    }
    // Pushed out by age, replaced by id, deleted by the person, cleared.
    try std.testing.expect(store.find("old") == null);
    const again = store.find("n7").?;
    _ = try store.retain(.{ .id = try alloc.dupe(u8, "n7"), .kind = .search, .at_ms = 3 });
    try std.testing.expect(store.delete("n8"));
    store.clear();
    store.leave();
    try std.testing.expectEqualStrings("old", read.id);
    try std.testing.expectEqualStrings("old", old);
    try std.testing.expectEqual(Kind.fetched, again.kind);
    store.leave();
    try std.testing.expect(store.retired == null);
}

test "PZZ parallel fetches keep every page and mirror each one once" {
    const alloc = std.testing.allocator;
    const per_thread = 20;
    const Mirror = struct {
        var seen: [4 * per_thread]u8 = @splat(0);
        var inside: std.atomic.Value(u32) = .init(0);
        var overlapped: std.atomic.Value(bool) = .init(false);
        // The run's mirror reads the record it is given and writes files, as
        // `retainHook` does: it is slow, and two of them must not overlap.
        fn write(_: ?*const anyopaque, record: *const Record) void {
            if (inside.fetchAdd(1, .acq_rel) != 0) overlapped.store(true, .release);
            defer _ = inside.fetchSub(1, .acq_rel);
            const n = std.fmt.parseInt(usize, record.id, 10) catch return;
            iog.sleepNs(200 * std.time.ns_per_us) catch {};
            seen[n] += 1;
        }
    };
    const Fetch = struct {
        fn run(store: *Store, base: usize, err: *?anyerror) void {
            for (0..per_thread) |i| {
                const id = std.fmt.allocPrint(alloc, "{d}", .{base + i}) catch |e| return void_(err, e);
                const kept = store.retain(.{ .id = id, .kind = .fetched, .at_ms = 1 }) catch |e| return void_(err, e);
                if (store.find(kept) == null) return void_(err, error.LostRecord);
            }
        }
        fn void_(err: *?anyerror, e: anyerror) void {
            err.* = e;
        }
    };
    Mirror.seen = @splat(0);
    Mirror.overlapped.store(false, .release);
    var store = Store.init(alloc);
    defer store.deinit();
    store.on_retain = .{ .func = Mirror.write };
    var threads: [4]std.Thread = undefined;
    var errs: [4]?anyerror = @splat(null);
    for (&threads, &errs, 0..) |*thread, *err, n| thread.* = try std.Thread.spawn(.{}, Fetch.run, .{ &store, n * per_thread, err });
    for (threads) |thread| thread.join();
    for (errs) |err| if (err) |e| return e;
    try std.testing.expect(!Mirror.overlapped.load(.acquire));
    try std.testing.expectEqual(@as(usize, 4 * per_thread), store.records.items.len);
    for (Mirror.seen) |count| try std.testing.expectEqual(@as(u8, 1), count);
}

test "ENV-WIN: the store keeps its own copy of a base URL read from the environment" {
    const alloc = std.testing.allocator;
    var store = Store.init(alloc);
    defer store.deinit();

    // The bytes a Windows read hands out live in one buffer that the next read
    // overwrites: the store copies the endpoint, so the next read cannot
    // change it.
    var buffer: [64]u8 = undefined;
    const url = "https://search.example.test";
    @memcpy(buffer[0..url.len], url);
    try store.setBaseOwned("searxng", buffer[0..url.len]);
    @memset(&buffer, 'x');
    try std.testing.expectEqualStrings(url, store.config.baseFor("searxng", "https://fallback.test"));
}

test "P23-EDGE JSON query lists preserve lone UTF16 units" {
    const a = std.testing.allocator;
    var fields: std.json.ObjectMap = .{};
    defer fields.deinit(a);
    try fields.put(a, "query", .{ .string = "[\"\\ud800\",\"alpha\"]" });
    const queries = try collectQueries(a, .{ .object = fields });
    defer freeQueries(a, queries);
    const json = try @import("../pi_args.zig").projectedAlloc(a, queries, .{});
    defer a.free(json);
    try review_edge_oh.snap(@src(),
        \\["\ud800","alpha"]
    ).expectEqualFmt(ReviewQueryJson{ .text = json });
}

test "P23-EDGE explicit query arrays own strings beyond input lifetime" {
    const a = std.testing.allocator;
    var input = [_]u8{ 'a', 'l', 'p', 'h', 'a' };
    var items: std.json.Array = .init(a);
    defer items.deinit();
    try items.append(.{ .string = &input });
    try items.append(.{ .string = " second " });
    var fields: std.json.ObjectMap = .{};
    defer fields.deinit(a);
    try fields.put(a, "queries", .{ .array = items });
    const queries = try collectQueries(a, .{ .object = fields });
    const borrowed = queries.len > 0 and queries[0].ptr == input[0..].ptr;
    defer {
        // Keep the RED fixture safe when the implementation returns borrowed input.
        if (borrowed) a.free(queries) else freeQueries(a, queries);
    }
    @memset(&input, 'z');
    const json = try @import("../pi_args.zig").projectedAlloc(a, queries, .{});
    defer a.free(json);
    try review_edge_oh.snap(@src(),
        \\["alpha","second"]
    ).expectEqualFmt(ReviewQueryJson{ .text = json });
}

fn reviewQueryAllocationCase(alloc: Allocator) !void {
    var fields: std.json.ObjectMap = .{};
    defer fields.deinit(alloc);
    try fields.put(alloc, "query", .{ .string = "[\"first\",\"second\"]" });
    const queries = try collectQueries(alloc, .{ .object = fields });
    defer freeQueries(alloc, queries);
    try std.testing.expectEqual(@as(usize, 2), queries.len);
}

test "P23-EDGE query list failures release every owned string" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, reviewQueryAllocationCase, .{});
}

const ReviewQueryJson = struct {
    text: []const u8,
    pub fn format(self: @This(), writer: *std.Io.Writer) !void {
        try writer.writeAll(self.text);
    }
};

const review_edge_oh = @import("ohsnap"){};

test "P23-QUERY-MIXED JSON mixed arrays remain literal queries" {
    const a = std.testing.allocator;
    const cases = [_][]const u8{ "[1,\"a\"]", "[\"a\",null]", "[{\"x\":1}]", "[true]" };
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try out.writer.writeByte('[');
    for (cases, 0..) |raw, i| {
        const queries = try expandQueryString(a, raw);
        defer freeQueries(a, queries);
        const json = try @import("../pi_args.zig").projectedAlloc(a, queries, .{});
        defer a.free(json);
        if (i != 0) try out.writer.writeByte(',');
        try out.writer.writeAll(json);
    }
    try out.writer.writeByte(']');
    try review_edge_oh.snap(@src(),
        \\[["[1,\"a\"]"],["[\"a\",null]"],["[{\"x\":1}]"],["[true]"]]
    ).expectEqualFmt(ReviewQueryJson{ .text = out.written() });
}

fn mixedQueryAllocationCase(a: Allocator) !void {
    const queries = try expandQueryString(a, "[1,\"a\"]");
    defer freeQueries(a, queries);
    try std.testing.expectEqual(@as(usize, 1), queries.len);
}

test "P23-QUERY-MIXED literal array ownership rolls back on OOM" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, mixedQueryAllocationCase, .{});
}

const ReviewFetchHttp = struct {
    http: plugin.Http = .{ .vt = &plugin.Http.Bind(@This(), fetch).vt },
    body: []const u8 = "public fetched body",

    fn fetch(self: *@This(), a: Allocator, _: plugin.Http.Request, _: ?*@import("../../tools.zig").CancelSrc) error{OutOfMemory}!plugin.Http.Reply {
        // The current raw-fetch contract requires a textual MIME type. This
        // fake owns the response metadata just as the real transport does.
        const body = try a.dupe(u8, self.body);
        errdefer a.free(body);
        return .{ .response = .{
            .status = 200,
            .final_url = null,
            .content_type = try a.dupe(u8, "text/plain"),
            .body = body,
        } };
    }
};

const ReviewFetchEnv = struct {
    path: []const u8,
    fn get(context: ?*const anyopaque, key: []const u8) ?[]const u8 {
        const self: *const @This() = @ptrCast(@alignCast(context.?));
        if (std.mem.eql(u8, key, "BRAVE_API_KEY")) return "public-brave-key";
        if (std.mem.eql(u8, key, "HOME") or std.mem.eql(u8, key, "USERPROFILE") or std.mem.eql(u8, key, "PI_CODING_AGENT_DIR")) return self.path;
        return null;
    }
};

fn reviewPublicFetchAllocation(a: Allocator, home: []const u8, args: Value) !void {
    var http: ReviewFetchHttp = .{};
    const env: ReviewFetchEnv = .{ .path = home };
    var store = Store.init(a);
    defer store.deinit();
    const ctx: plugin.Ctx = .{
        .alloc = a,
        .http = &http.http,
        .env = .{ .context = &env, .get_fn = ReviewFetchEnv.get },
        .web_access = &store,
        .now_ms = 1700000000000,
    };
    const result = try fetch_content.handler(&ctx, args);
    defer result.deinit(a);
    try std.testing.expect(!result.is_err);
    try std.testing.expectEqual(@as(usize, 1), store.records.items.len);
    try std.testing.expectEqualStrings("public fetched body", store.records.items[0].urls[0].content);
}

test "P23-FETCH-OWNERSHIP public fetch rolls back each partial result and retained record on OOM" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try @import("iog").realpathAlloc(a, tmp.dir, ".");
    defer a.free(home);
    var args = try std.json.parseFromSlice(Value, a, "{\"url\":\"https://public.example.test/page\",\"mode\":\"raw\"}", .{});
    defer args.deinit();
    try std.testing.checkAllAllocationFailures(a, reviewPublicFetchAllocation, .{ home, args.value });
}

const ReviewRequestKind = enum { fetched, search, research };

fn reviewInBuffer(slice: anytype, start: usize, end: usize) bool {
    if (slice.len == 0) return false;
    const ptr = @intFromPtr(slice.ptr);
    return ptr >= start and ptr < end;
}

fn reviewRecordBorrows(record: *const Record, start: usize, end: usize) bool {
    if (reviewInBuffer(record.id, start, end) or reviewInBuffer(record.queries, start, end) or reviewInBuffer(record.urls, start, end)) return true;
    if (record.artifact) |artifact| if (reviewInBuffer(artifact, start, end)) return true;
    for (record.queries) |query| {
        if (reviewInBuffer(query.query, start, end) or reviewInBuffer(query.answer, start, end) or reviewInBuffer(query.provider, start, end) or reviewInBuffer(query.results, start, end)) return true;
        if (query.@"error") |value| if (reviewInBuffer(value, start, end)) return true;
        for (query.results) |value| {
            if (reviewInBuffer(value.title, start, end) or reviewInBuffer(value.url, start, end) or reviewInBuffer(value.snippet, start, end)) return true;
        }
    }
    for (record.urls) |url| {
        if (reviewInBuffer(url.url, start, end) or reviewInBuffer(url.title, start, end) or reviewInBuffer(url.content, start, end)) return true;
        if (url.@"error") |value| if (reviewInBuffer(value, start, end)) return true;
    }
    return false;
}

fn reviewPublicRequestLifetime(kind: ReviewRequestKind) !void {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try @import("iog").realpathAlloc(a, tmp.dir, ".");
    defer a.free(home);
    const env: ReviewFetchEnv = .{ .path = home };
    var buffer: [128 * 1024]u8 = undefined;
    var request_memory = std.heap.FixedBufferAllocator.init(&buffer);
    const request_alloc = request_memory.allocator();
    var http: ReviewFetchHttp = .{};
    if (kind != .fetched) http.body = "{\"web\":{\"results\":[{\"title\":\"Public title\",\"url\":\"https://public.example.test/source\",\"description\":\"Public snippet\"}]}}";
    var store = Store.init(a);
    var borrowed = false;
    defer {
        if (borrowed) {
            // RED safety: fixed-buffer children are not heap-owned. Preserve the
            // ownership assertion while releasing only the actual store nodes.
            for (store.records.items) |record| a.destroy(record);
            store.records.deinit(a);
            store.owned_bases.deinit(a);
        } else store.deinit();
    }
    const ctx: plugin.Ctx = .{
        .alloc = request_alloc,
        .http = &http.http,
        .env = .{ .context = &env, .get_fn = ReviewFetchEnv.get },
        .web_access = &store,
        .now_ms = 1700000000000,
    };
    const json = switch (kind) {
        .fetched => "{\"url\":\"https://public.example.test/page\",\"mode\":\"raw\"}",
        .search => "{\"query\":\"public query\",\"provider\":\"brave\"}",
        .research => "{\"claim\":\"public claim\",\"queries\":[\"public query\"],\"provider\":\"brave\"}",
    };
    var args = try std.json.parseFromSlice(Value, a, json, .{});
    defer args.deinit();
    {
        const outcome = try switch (kind) {
            .fetched => fetch_content.handler(&ctx, args.value),
            .search => search.handler(&ctx, args.value),
            .research => source_check.handler(&ctx, args.value),
        };
        defer outcome.deinit(request_alloc);
        try std.testing.expect(!outcome.is_err);
        try std.testing.expectEqual(@as(usize, 1), store.records.items.len);
    }
    const record = store.records.items[0];
    borrowed = reviewRecordBorrows(record, @intFromPtr(&buffer), @intFromPtr(&buffer) + buffer.len);
    try std.testing.expect(!borrowed);
    const expected_id = try a.dupe(u8, record.id);
    defer a.free(expected_id);
    @memset(&buffer, 'x');
    try std.testing.expectEqualStrings(expected_id, record.id);
    switch (kind) {
        .fetched => try std.testing.expectEqualStrings("public fetched body", record.urls[0].content),
        .search => {
            try std.testing.expectEqualStrings("public query", record.queries[0].query);
            try std.testing.expectEqualStrings("Public title", record.queries[0].results[0].title);
            try std.testing.expectEqualStrings("Public snippet", record.queries[0].results[0].snippet);
        },
        .research => try std.testing.expect(std.mem.indexOf(u8, record.artifact.?, "public claim") != null),
    }
}

test "P23-FETCH-OWNERSHIP fetched cache survives request buffer reuse" {
    try reviewPublicRequestLifetime(.fetched);
}

test "P23-FETCH-OWNERSHIP search cache survives request buffer reuse" {
    try reviewPublicRequestLifetime(.search);
}

test "P23-FETCH-OWNERSHIP research cache survives request buffer reuse" {
    try reviewPublicRequestLifetime(.research);
}


const ReviewPageAnswer = struct {
    const access_mod = @import("../model_access.zig");
    const model: access_mod.ModelInfo = .{ .provider = "opencode", .id = "public", .api = "openai-completions", .input = &.{"text"}, .context_window = 8000 };
    calls: usize = 0,
    fail_completion: bool = false,
    restricted: bool = false,
    fn access(self: *@This()) access_mod.Access {
        return .{ .models = &.{model}, .context = self, .current_fn = current, .auth_fn = auth, .complete_fn = complete, .available_fn = available, .session_id_fn = sessionId, .scoped_models_fn = scopes };
    }
    fn current(_: ?*anyopaque) ?access_mod.ModelInfo { return model; }
    fn available(_: ?*anyopaque, a: Allocator) ![]const access_mod.ModelInfo {
        return try a.dupe(access_mod.ModelInfo, &.{model});
    }
    fn sessionId(_: ?*anyopaque) ?[]const u8 { return "public-page-session"; }
    fn scopes(raw: ?*anyopaque) []const access_mod.ModelRef {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        return if (self.restricted) &.{.{ .provider = "other", .id = "excluded" }} else &.{};
    }
    fn auth(_: ?*anyopaque, _: Allocator, _: access_mod.ModelInfo) !access_mod.Auth {
        return .{ .ok = true, .api_key = "public-fixture" };
    }
    fn complete(raw: ?*anyopaque, a: Allocator, req: access_mod.CompletionRequest) !access_mod.CompletionResult {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        self.calls += 1;
        try std.testing.expectEqualStrings("public", req.model.id);
        try std.testing.expectEqual(@as(usize, 2), req.msgs.len);
        try std.testing.expect(std.mem.indexOf(u8, req.msgs[1].parts[0].text, "Question: What is public?") != null);
        try std.testing.expect(std.mem.indexOf(u8, req.msgs[1].parts[0].text, "public fetched body") != null);
        var session_header = false;
        for (req.headers) |h| if (std.mem.eql(u8, h.name, "x-opencode-session")) {
            try std.testing.expectEqualStrings("public-page-session", h.value);
            session_header = true;
        };
        try std.testing.expect(session_header);
        if (self.fail_completion) return error.PublicCompletionFailure;
        const parts = try a.alloc(access_mod.CompletionPart, 3);
        errdefer a.free(parts);
        const first = try a.dupe(u8, " Answer A");
        errdefer a.free(first);
        const last = try a.dupe(u8, "Answer B ");
        parts[0] = .{ .text = first };
        parts[1] = .{ .other = {} };
        parts[2] = .{ .text = last };
        return .{ .content = parts, .stop_reason = .done };
    }
};
const ReviewAnswerCase = enum { normal, explicit, failed, out_of_scope };

fn reviewPublicPageAnswer(a: Allocator, home: []const u8, which: ReviewAnswerCase) !void {
    var http: ReviewFetchHttp = .{};
    const env: ReviewFetchEnv = .{ .path = home };
    var store = Store.init(a);
    defer store.deinit();
    var fake: ReviewPageAnswer = .{ .fail_completion = which == .failed, .restricted = which == .out_of_scope };
    const access = fake.access();
    const ctx: plugin.Ctx = .{ .alloc = a, .http = &http.http, .env = .{ .context = &env, .get_fn = ReviewFetchEnv.get }, .models = &access, .web_access = &store, .now_ms = 1700000000000 };
    const raw = if (which == .explicit)
        "{\"url\":\"https://public.example.test/page\",\"mode\":\"answer\",\"prompt\":\"What is public?\",\"answerModel\":\"opencode/public\"}"
    else
        "{\"url\":\"https://public.example.test/page\",\"mode\":\"answer\",\"prompt\":\"What is public?\"}";
    var args = try std.json.parseFromSlice(Value, a, raw, .{});
    defer args.deinit();
    const result = try fetch_content.handler(&ctx, args.value);
    defer result.deinit(a);
    if (which == .failed or which == .out_of_scope) {
        try std.testing.expect(result.is_err);
        try std.testing.expectEqualStrings(if (which == .failed) "Error: Page answer failed: PublicCompletionFailure" else "Error: Page answer failed: Answer model is not enabled: opencode/public", result.text);
    } else {
        try std.testing.expect(!result.is_err);
        try std.testing.expectEqualStrings("Answer A\n\nAnswer B", result.text);
    }
    try std.testing.expectEqual(@as(usize, if (which == .out_of_scope) 0 else 1), fake.calls);
    try std.testing.expectEqual(@as(usize, 1), store.records.items.len);
    const saved = store.records.items[0];
    try std.testing.expectEqualStrings("public fetched body", saved.urls[0].content);
    try std.testing.expect(saved.urls[0].@"error" == null);
    const get_args = try std.fmt.allocPrint(a, "{{\"responseId\":\"{s}\",\"urlIndex\":0}}", .{saved.id});
    defer a.free(get_args);
    var get_value = try std.json.parseFromSlice(Value, a, get_args, .{});
    defer get_value.deinit();
    const retrieved = try get_search_content.handler(&ctx, get_value.value);
    defer retrieved.deinit(a);
    try std.testing.expect(!retrieved.is_err);
    try std.testing.expect(std.mem.indexOf(u8, retrieved.text, "public fetched body") != null);
    try std.testing.expect(std.mem.indexOf(u8, retrieved.text, "Answer A") == null);
}

fn reviewAnswerFixture(which: ReviewAnswerCase) !void {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try @import("iog").realpathAlloc(a, tmp.dir, ".");
    defer a.free(home);
    try reviewPublicPageAnswer(a, home, which);
}

test "P23-ANSWER-TOOL current model canonical parts and session facts; stored page stays original" {
    try reviewAnswerFixture(.normal);
}
test "P23-ANSWER-TOOL explicit answerModel uses actual available catalog" {
    try reviewAnswerFixture(.explicit);
}
test "P23-ANSWER-TOOL model failure is presentation-only and original page remains retrievable" {
    try reviewAnswerFixture(.failed);
}
test "P23-ANSWER-TOOL run scoped model restriction reaches page helper" {
    try reviewAnswerFixture(.out_of_scope);
}
test "P23-ANSWER-TOOL answer rejects model and auth before fetching" {
    const a = std.testing.allocator;
    var store = Store.init(a);
    defer store.deinit();
    const ctx: plugin.Ctx = .{ .alloc = a, .web_access = &store };
    for ([_][]const u8{
        "{\"url\":\"https://public.example.test/page\",\"mode\":\"answer\",\"prompt\":\"q\",\"model\":\"wrong\"}",
        "{\"url\":\"https://public.example.test/page\",\"mode\":\"answer\",\"prompt\":\"q\",\"auth\":\"public\"}",
    }, [_][]const u8{
        "Error: use answerModel, not model, with mode answer.",
        "Error: auth cannot be combined with mode answer.",
    }) |raw, expected| {
        var args = try std.json.parseFromSlice(Value, a, raw, .{});
        defer args.deinit();
        const result = try fetch_content.handler(&ctx, args.value);
        defer result.deinit(a);
        try std.testing.expect(result.is_err);
        try std.testing.expectEqualStrings(expected, result.text);
    }
    try std.testing.expectEqual(@as(usize, 0), store.records.items.len);
}


test "P23-ANSWER-TOOL public answer releases partial model and presentation allocations" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try @import("iog").realpathAlloc(a, tmp.dir, ".");
    defer a.free(home);
    try std.testing.checkAllAllocationFailures(a, reviewPublicPageAnswer, .{ home, ReviewAnswerCase.normal });
}
