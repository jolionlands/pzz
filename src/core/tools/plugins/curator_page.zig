//! The `pi-web-access` 0.33.0 curator page (`curator-page.ts`), native.
//!
//! The package's local curator server answers `GET /` with one HTML document
//! that `generateCuratorPage` builds (`curator-page.ts:66-211`). Everything in
//! it is a constant (`CSS`, the markup, `SCRIPT`) except three values, so the
//! constants are vendored byte for byte as `curator_page_template.html` and
//! this file fills the three:
//!
//! | placeholder | the package |
//! |---|---|
//! | `@@PZ_TIMEOUT@@` | `value="${timeout}"` (`curator-page.ts:97`) |
//! | `@@PZ_PROVIDER_BUTTONS@@` | `buildProviderButtons(...)` (`:12-64`, `:110`) |
//! | `@@PZ_INLINE_DATA@@` | `SCRIPT.replace("__INLINE_DATA__", () => inlineData)` (`:77`, `:209`) |
//!
//! The template and the checks that `render` reproduces the package's page for
//! four fixtures (the SHA-256 of each full page) come from
//! `tools/p23_curator_page_oracle.mjs`, which runs the package's own
//! `generateCuratorPage`; `curator_page_template.html.provenance.json` records
//! them. The page loads its fonts and `marked` from Google Fonts and jsDelivr,
//! exactly as the package's page does.
const std = @import("std");

const Allocator = std.mem.Allocator;

/// The vendored page, three placeholders in it.
pub const template = @embedFile("curator_page_template.html");

const timeout_marker = "@@PZ_TIMEOUT@@";
const buttons_marker = "@@PZ_PROVIDER_BUTTONS@@";
const inline_marker = "@@PZ_INLINE_DATA@@";

/// One provider button (`curator-page.ts:16-50`).
pub const Button = struct { value: []const u8, label: []const u8 };

/// `buildProviderButtons`'s `providers` array, in the page's order.
pub const buttons = [_]Button{
    .{ .value = "all", .label = "All" },
    .{ .value = "openai", .label = "OpenAI" },
    .{ .value = "exa", .label = "Exa" },
    .{ .value = "brave", .label = "Brave" },
    .{ .value = "parallel", .label = "Parallel" },
    .{ .value = "parallel-mcp", .label = "Parallel MCP" },
    .{ .value = "tinyfish", .label = "TinyFish" },
    .{ .value = "search1api", .label = "Search1API" },
    .{ .value = "searchinfinity", .label = "Searchinfinity" },
    .{ .value = "querit", .label = "Querit" },
    .{ .value = "tavily", .label = "Tavily" },
    .{ .value = "firecrawl", .label = "Firecrawl" },
    .{ .value = "jina", .label = "Jina" },
    .{ .value = "serpdive", .label = "SERPdive" },
    .{ .value = "kagi", .label = "Kagi" },
    .{ .value = "bocha", .label = "Bocha" },
    .{ .value = "ollama", .label = "Ollama" },
    .{ .value = "searxng", .label = "SearXNG" },
    .{ .value = "duckduckgo", .label = "DuckDuckGo" },
    .{ .value = "perplexity", .label = "Perplexity" },
    .{ .value = "gemini", .label = "Gemini" },
    .{ .value = "kimi", .label = "Kimi" },
    .{ .value = "anysearch", .label = "AnySearch" },
    .{ .value = "xcrawl", .label = "XCrawl" },
    .{ .value = "xai", .label = "xAI" },
    .{ .value = "mistral", .label = "Mistral" },
    .{ .value = "brightdata", .label = "Bright Data" },
    .{ .value = "serpbase", .label = "SerpBase" },
    .{ .value = "serpapi", .label = "SerpApi" },
    .{ .value = "serper", .label = "Serper" },
    .{ .value = "serply", .label = "Serply" },
    .{ .value = "you", .label = "You.com" },
    .{ .value = "baizhi", .label = "Baizhi" },
    .{ .value = "valyu", .label = "Valyu" },
};

/// The keys of `availableProviders` in the inline data, in the order
/// `getProviderAvailability` builds the object (`index.ts:467-505`): `all`
/// first, then the providers.
pub const availability_keys = [_][]const u8{
    "all",        "openai",     "brave",   "parallel",   "parallel-mcp", "tinyfish",  "search1api",
    "searchinfinity", "querit", "tavily",  "you",        "firecrawl",    "jina",      "serpdive",
    "kagi",       "bocha",      "ollama",  "searxng",    "duckduckgo",   "perplexity", "exa",
    "gemini",     "kimi",       "anysearch", "xcrawl",   "xai",          "mistral",   "brightdata",
    "serpbase",   "serpapi",    "serper",  "serply",     "baizhi",       "valyu",
};

/// `ProviderAvailability` (`gemini-search.ts:54`): which providers a run can
/// search with, and whether `all` can.
pub const Availability = struct {
    flags: [availability_keys.len]bool = @splat(false),

    fn index(id: []const u8) ?usize {
        for (availability_keys, 0..) |key, i| {
            if (std.mem.eql(u8, key, id)) return i;
        }
        return null;
    }

    pub fn get(self: Availability, id: []const u8) bool {
        const at = index(id) orelse return false;
        return self.flags[at];
    }

    pub fn set(self: *Availability, id: []const u8, value: bool) void {
        const at = index(id) orelse return;
        self.flags[at] = value;
    }
};

pub const SummaryModel = struct { value: []const u8, label: []const u8 };

/// `generateCuratorPage`'s arguments (`curator-page.ts:66-75`).
pub const Params = struct {
    queries: []const []const u8,
    session_token: []const u8,
    /// Seconds of idle time before the page sends what it has.
    timeout: u32,
    available: Availability,
    default_provider: []const u8,
    search_provider: []const u8,
    summary_models: []const SummaryModel,
    default_summary_model: ?[]const u8,
};

/// The page for `params`, owned by the caller.
pub fn render(alloc: Allocator, params: Params) Allocator.Error![]u8 {
    const timeout_at = std.mem.indexOf(u8, template, timeout_marker) orelse unreachable;
    const buttons_at = std.mem.indexOf(u8, template, buttons_marker) orelse unreachable;
    const inline_at = std.mem.indexOf(u8, template, inline_marker) orelse unreachable;
    // The oracle cuts them in this order; a template that disagrees is not the
    // one this renderer was written for.
    std.debug.assert(timeout_at < buttons_at and buttons_at < inline_at);

    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    const w = &out.writer;
    writeAll(w, template[0..timeout_at]) catch return error.OutOfMemory;
    w.print("{d}", .{params.timeout}) catch return error.OutOfMemory;
    writeAll(w, template[timeout_at + timeout_marker.len .. buttons_at]) catch return error.OutOfMemory;
    writeButtons(w, params) catch return error.OutOfMemory;
    writeAll(w, template[buttons_at + buttons_marker.len .. inline_at]) catch return error.OutOfMemory;
    writeInline(w, params) catch return error.OutOfMemory;
    writeAll(w, template[inline_at + inline_marker.len ..]) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn writeAll(w: *std.Io.Writer, bytes: []const u8) !void {
    try w.writeAll(bytes);
}

/// `buildProviderButtons` (`curator-page.ts:12-64`): a button for every
/// available provider; the default one is `loading` (and disabled) while the
/// page has queries to wait for.
fn writeButtons(w: *std.Io.Writer, params: Params) !void {
    const has_initial = params.queries.len > 0;
    for (buttons) |button| {
        if (!params.available.get(button.value)) continue;
        const is_default = std.mem.eql(u8, button.value, params.default_provider);
        const loading = is_default and has_initial;
        const state: []const u8 = if (loading) "loading" else "idle";
        try w.print("<button type=\"button\" class=\"provider-btn {s}{s}\" data-provider=\"{s}\" data-state=\"{s}\"{s}>{s}</button>", .{
            state,
            if (is_default) " is-default" else "",
            button.value,
            state,
            if (loading) " disabled" else "",
            button.label,
        });
    }
}

/// `safeInlineJSON({ queries, sessionToken, timeout, defaultProvider,
/// searchProvider, summaryModels, defaultSummaryModel, availableProviders })`
/// (`curator-page.ts:3-10`, `:77`).
fn writeInline(w: *std.Io.Writer, params: Params) !void {
    try w.writeAll("{\"queries\":[");
    for (params.queries, 0..) |query, i| {
        if (i != 0) try w.writeByte(',');
        try writeSafeString(w, query);
    }
    try w.writeAll("],\"sessionToken\":");
    try writeSafeString(w, params.session_token);
    try w.print(",\"timeout\":{d},\"defaultProvider\":", .{params.timeout});
    try writeSafeString(w, params.default_provider);
    try w.writeAll(",\"searchProvider\":");
    try writeSafeString(w, params.search_provider);
    try w.writeAll(",\"summaryModels\":[");
    for (params.summary_models, 0..) |model, i| {
        if (i != 0) try w.writeByte(',');
        try w.writeAll("{\"value\":");
        try writeSafeString(w, model.value);
        try w.writeAll(",\"label\":");
        try writeSafeString(w, model.label);
        try w.writeByte('}');
    }
    try w.writeAll("],\"defaultSummaryModel\":");
    if (params.default_summary_model) |model| try writeSafeString(w, model) else try w.writeAll("null");
    try w.writeAll(",\"availableProviders\":{");
    for (availability_keys, 0..) |key, i| {
        if (i != 0) try w.writeByte(',');
        try w.print("\"{s}\":{s}", .{ key, if (params.available.get(key)) "true" else "false" });
    }
    try w.writeAll("}}");
}

/// One JSON string as `JSON.stringify` writes it, with the replacements of
/// `safeInlineJSON`: `<`, `>`, `&`, U+2028 and U+2029 become `\uXXXX` so the
/// text cannot close the `<script>` element that holds it.
pub fn writeSafeString(w: *std.Io.Writer, text: []const u8) !void {
    try w.writeByte('"');
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const byte = text[i];
        switch (byte) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            0x08 => try w.writeAll("\\b"),
            0x0c => try w.writeAll("\\f"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            '<' => try w.writeAll("\\u003c"),
            '>' => try w.writeAll("\\u003e"),
            '&' => try w.writeAll("\\u0026"),
            0x00...0x07, 0x0b, 0x0e...0x1f => try w.print("\\u{x:0>4}", .{byte}),
            // U+2028 and U+2029 are E2 80 A8 and E2 80 A9.
            0xe2 => {
                if (i + 2 < text.len and text[i + 1] == 0x80 and (text[i + 2] == 0xa8 or text[i + 2] == 0xa9)) {
                    try w.writeAll(if (text[i + 2] == 0xa8) "\\u2028" else "\\u2029");
                    i += 2;
                } else try w.writeByte(byte);
            },
            else => try w.writeByte(byte),
        }
    }
    try w.writeByte('"');
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;
const provenance = @embedFile("curator_page_template.html.provenance.json");

fn sha256Hex(bytes: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

fn jsonString(value: std.json.Value, key: []const u8) []const u8 {
    return value.object.get(key).?.string;
}

test "P23-C curator page: the template is the package's, byte for byte" {
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, provenance, .{});
    defer parsed.deinit();
    const root = parsed.value;
    // The oracle recorded the template it cut from `generateCuratorPage`.
    try testing.expectEqualStrings("pi-web-access@0.33.0", jsonString(root, "package"));
    try testing.expectEqualStrings("curator-page.ts", jsonString(root, "source"));
    try testing.expectEqual(@as(i64, template.len), root.object.get("templateBytes").?.integer);
    const hash = sha256Hex(template);
    try testing.expectEqualStrings(jsonString(root, "templateSha256"), &hash);
    // Each placeholder stands in for exactly one value.
    for ([_][]const u8{ timeout_marker, buttons_marker, inline_marker }) |marker| {
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, template, marker));
    }
}

test "P23-C curator page: render reproduces the package's page for every fixture" {
    const a = testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, a, provenance, .{});
    defer parsed.deinit();
    const fixtures = parsed.value.object.get("fixtures").?.array;
    try testing.expect(fixtures.items.len >= 4);
    for (fixtures.items) |fixture| {
        var arena_state = std.heap.ArenaAllocator.init(a);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var queries: std.ArrayList([]const u8) = .empty;
        for (fixture.object.get("queries").?.array.items) |item| try queries.append(arena, item.string);
        var models: std.ArrayList(SummaryModel) = .empty;
        for (fixture.object.get("summaryModels").?.array.items) |item| {
            try models.append(arena, .{ .value = jsonString(item, "value"), .label = jsonString(item, "label") });
        }
        var available: Availability = .{};
        var it = fixture.object.get("available").?.object.iterator();
        while (it.next()) |entry| available.set(entry.key_ptr.*, entry.value_ptr.*.bool);
        const default_model = fixture.object.get("defaultSummaryModel").?;
        const page = try render(a, .{
            .queries = queries.items,
            .session_token = jsonString(fixture, "sessionToken"),
            .timeout = @intCast(fixture.object.get("timeout").?.integer),
            .available = available,
            .default_provider = jsonString(fixture, "defaultProvider"),
            .search_provider = jsonString(fixture, "searchProvider"),
            .summary_models = models.items,
            .default_summary_model = if (default_model == .string) default_model.string else null,
        });
        defer a.free(page);
        const name = jsonString(fixture, "name");
        const hash = sha256Hex(page);
        if (!std.mem.eql(u8, jsonString(fixture, "pageSha256"), &hash) or page.len != fixture.object.get("pageBytes").?.integer) {
            std.debug.print("P23-C curator page: fixture {s} differs: {d} bytes sha256 {s}, the package's {d} bytes {s}\n", .{
                name, page.len, hash, fixture.object.get("pageBytes").?.integer, jsonString(fixture, "pageSha256"),
            });
            return error.TestUnexpectedResult;
        }
    }
}

test "P23-C curator page: the provider buttons are the available ones, the default is loading while queries run" {
    const a = testing.allocator;
    var available: Availability = .{};
    available.set("exa", true);
    available.set("brave", true);
    available.set("serpapi", true);
    available.set("nope", true);
    const page = try render(a, .{
        .queries = &.{"q"},
        .session_token = "tok",
        .timeout = 20,
        .available = available,
        .default_provider = "brave",
        .search_provider = "auto",
        .summary_models = &.{},
        .default_summary_model = null,
    });
    defer a.free(page);
    // curator-page.ts:55-62: the page's order, not the availability object's.
    const exa = std.mem.indexOf(u8, page, "<button type=\"button\" class=\"provider-btn idle\" data-provider=\"exa\" data-state=\"idle\">Exa</button>") orelse return error.TestUnexpectedResult;
    const brave = std.mem.indexOf(u8, page, "<button type=\"button\" class=\"provider-btn loading is-default\" data-provider=\"brave\" data-state=\"loading\" disabled>Brave</button>") orelse return error.TestUnexpectedResult;
    const serpapi = std.mem.indexOf(u8, page, "data-provider=\"serpapi\"") orelse return error.TestUnexpectedResult;
    try testing.expect(exa < brave and brave < serpapi);
    try testing.expect(std.mem.indexOf(u8, page, "data-provider=\"openai\"") == null);
    // The same default with no queries is idle and enabled.
    const quiet = try render(a, .{
        .queries = &.{},
        .session_token = "tok",
        .timeout = 20,
        .available = available,
        .default_provider = "brave",
        .search_provider = "auto",
        .summary_models = &.{},
        .default_summary_model = null,
    });
    defer a.free(quiet);
    try testing.expect(std.mem.indexOf(u8, quiet, "class=\"provider-btn idle is-default\" data-provider=\"brave\" data-state=\"idle\">Brave</button>") != null);
}
