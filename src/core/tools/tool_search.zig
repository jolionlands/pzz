//! Pi 1.4.0's `tool_search` tool: the BM25 ranker over tool metadata and the tool
//! definition. Port of `pi-coding-agent/dist/extensions/tool-search/tool.js` (1.4.0).
//!
//! The tool searches the tools that are not declared to the model (Pi's `codemode`
//! and `deferred` exposure) and loads the matches, so they are declared for the
//! *next* model call. The loading goes through the session's active tool set, so
//! the shared registry entries are never mutated: the session keeps the set of
//! activated names and the request builder declares the entries it names.
const std = @import("std");

pub const Allocator = std.mem.Allocator;

/// Pi's `TOOL_SEARCH_TOOL_NAME`.
pub const tool_name = "tool_search";

/// Pi's `DEFAULT_TOOL_SEARCH_LIMIT`.
pub const default_limit: usize = 8;

/// Pi's `TOOL_SEARCH_DESCRIPTION` (`tool.js:159`), byte for byte.
pub const description =
    \\# Tool discovery
    \\
    \\Searches over deferred tool metadata with BM25 and exposes matching tools for the next model call.
    \\
    \\Some of the tools, such as tools of MCP servers, may not have been provided to you upfront, and you should use this tool (`tool_search`) to search for the required tools. For MCP tool discovery, always use `tool_search`.
;

/// Pi's `createToolSearchToolDefinition` prompt snippet.
pub const prompt_snippet = "Search for tools that are not loaded yet and load the matches";

/// Pi's `toolSearchSchema` (`tool.js:131`) as the JSON schema Pi sends to the
/// provider: `Type.Object({query: Type.String(...), limit: Type.Optional(Type.Number(...))})`.
pub const schema_json =
    \\{"type":"object","properties":{"query":{"type":"string","description":"Search query for deferred tools."},"limit":{"type":"number","description":"Maximum number of tools to return. Defaults to 8."}},"required":["query"]}
;

/// Pi's stop words (`tool.js:13`).
const stop_words = [_][]const u8{
    "a",    "an",   "and",  "are", "as",   "at",   "be",    "by",  "for",
    "from", "in",   "is",   "it",  "of",   "on",   "or",    "that", "the",
    "this", "to",   "with",
};

fn isStopWord(term: []const u8) bool {
    for (stop_words) |word| {
        if (std.mem.eql(u8, word, term)) return true;
    }
    return false;
}

/// Pi's naive singular form (`tool.js:37`): `issues` matches `issue` and
/// `searches` matches `search`.
///
/// The result is written into `out`, which must hold at least `term.len` bytes.
pub fn stem(term: []const u8, out: []u8) []const u8 {
    if (term.len > 4 and std.mem.endsWith(u8, term, "ies")) {
        // Pi: `${term.slice(0, -3)}y`
        const cut = term.len - 3;
        @memcpy(out[0..cut], term[0..cut]);
        out[cut] = 'y';
        return out[0 .. cut + 1];
    }
    if (term.len > 4) {
        for ([_][]const u8{ "ches", "shes", "sses", "xes", "zes" }) |ending| {
            if (std.mem.endsWith(u8, term, ending)) {
                @memcpy(out[0 .. term.len - 2], term[0 .. term.len - 2]);
                return out[0 .. term.len - 2];
            }
        }
    }
    if (term.len > 3 and std.mem.endsWith(u8, term, "s") and !std.mem.endsWith(u8, term, "ss")) {
        @memcpy(out[0 .. term.len - 1], term[0 .. term.len - 1]);
        return out[0 .. term.len - 1];
    }
    @memcpy(out[0..term.len], term);
    return out[0..term.len];
}

/// Pi's `tokenize` (`tool.js:47`): lowercase terms, split at camelCase boundaries
/// and non-alphanumerics, without stop words. Every term is stemmed.
///
/// The returned slice and every term in it belong to `alloc`.
pub fn tokenize(alloc: Allocator, text: []const u8) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |term| alloc.free(term);
        out.deinit(alloc);
    }

    // Pi's two `replace` passes, in order: `([a-z0-9])([A-Z])` and then
    // `([A-Z]+)([A-Z][a-z])`. Both only insert a space.
    const spaced = try camelSpaced(alloc, text);
    defer alloc.free(spaced);

    var lower: std.ArrayList(u8) = .empty;
    defer lower.deinit(alloc);
    try lower.appendSlice(alloc, spaced);
    for (lower.items) |*c| c.* = std.ascii.toLower(c.*);

    var start: usize = 0;
    while (start <= lower.items.len) {
        var end = start;
        while (end < lower.items.len and isAlnum(lower.items[end])) end += 1;
        if (end > start) {
            const term = lower.items[start..end];
            if (!isStopWord(term)) {
                const buffer = try alloc.alloc(u8, term.len);
                errdefer alloc.free(buffer);
                const stemmed = stem(term, buffer);
                try out.append(alloc, try alloc.dupe(u8, stemmed));
                alloc.free(buffer);
            }
        }
        if (end >= lower.items.len) break;
        // Skip the whole run of separators.
        start = end;
        while (start < lower.items.len and !isAlnum(lower.items[start])) start += 1;
    }
    return out.toOwnedSlice(alloc);
}

fn isAlnum(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= '0' and c <= '9');
}

/// Pi's two `replace` passes over the text, with the spaces they insert.
fn camelSpaced(alloc: Allocator, text: []const u8) ![]u8 {
    // Pass 1: `([a-z0-9])([A-Z])` -> "$1 $2".
    var first: std.ArrayList(u8) = .empty;
    defer first.deinit(alloc);
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        try first.append(alloc, text[i]);
        if (i + 1 < text.len and isLowerOrDigit(text[i]) and std.ascii.isUpper(text[i + 1])) {
            try first.append(alloc, ' ');
        }
    }

    // Pass 2: `([A-Z]+)([A-Z][a-z])` -> "$1 $2". The group before the space is a
    // maximal run of upper case letters, so the space goes in front of the run's
    // last letter; a run of one letter has no group to split and stays as it is.
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    i = 0;
    while (i < first.items.len) {
        if (!std.ascii.isUpper(first.items[i])) {
            try out.append(alloc, first.items[i]);
            i += 1;
            continue;
        }
        var run_end = i;
        while (run_end < first.items.len and std.ascii.isUpper(first.items[run_end])) run_end += 1;
        const run_len = run_end - i;
        const followed_by_lower = run_end < first.items.len and std.ascii.isLower(first.items[run_end]);
        if (run_len >= 2 and followed_by_lower) {
            try out.appendSlice(alloc, first.items[i .. run_end - 1]);
            try out.append(alloc, ' ');
            try out.append(alloc, first.items[run_end - 1]);
        } else {
            try out.appendSlice(alloc, first.items[i..run_end]);
        }
        i = run_end;
    }
    return out.toOwnedSlice(alloc);
}

fn isLowerOrDigit(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= '0' and c <= '9');
}

/// The metadata of one searchable tool: what Pi's `getAllTools()` returns.
pub const Meta = struct {
    name: []const u8,
    description: []const u8,
    /// The tool's parameter schema, as JSON. Pi's `tool.parameters`.
    parameters: ?[]const u8 = null,
    /// Pi's `tool.namespace` (the MCP server a tool belongs to).
    namespace: ?Namespace = null,

    pub const Namespace = struct {
        name: []const u8,
        description: ?[]const u8 = null,
        instructions: ?[]const u8 = null,
    };
};

/// One searchable document: the name and the text the ranker scores.
pub const Document = struct {
    name: []const u8,
    text: []const u8,
};

/// Pi's `createToolSearchDocument` (`tool.js:84`): the name, the name with `_`
/// as spaces, the description, the schema's descriptions and property names, and
/// the namespace with its description and instructions.
///
/// The returned text belongs to `alloc`.
pub fn createDocument(alloc: Allocator, meta: Meta) !Document {
    // The text is built part by part, so no part outlives the memory it comes
    // from: the schema's own strings live in the parsed schema.
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    var listed: usize = 0;

    const Writer = struct {
        text: *std.ArrayList(u8),
        alloc: Allocator,
        listed: *usize,

        /// Pi joins the parts that are not blank with a space.
        fn part(self: *@This(), value: []const u8) !void {
            if (std.mem.trim(u8, value, " \t\r\n").len == 0) return;
            if (self.listed.* > 0) try self.text.append(self.alloc, ' ');
            self.listed.* += 1;
            try self.text.appendSlice(self.alloc, value);
        }
    };
    var writer = Writer{ .text = &text, .alloc = alloc, .listed = &listed };

    try writer.part(meta.name);
    var spaced: std.ArrayList(u8) = .empty;
    defer spaced.deinit(alloc);
    for (meta.name) |c| {
        try spaced.append(alloc, if (c == '_') ' ' else c);
    }
    try writer.part(spaced.items);
    try writer.part(meta.description);

    if (meta.parameters) |raw| {
        // A schema pz cannot read contributes no text; the name and the
        // description still do.
        if (std.json.parseFromSlice(std.json.Value, alloc, raw, .{})) |parsed| {
            defer parsed.deinit();
            try schemaText(&writer, parsed.value);
        } else |_| {}
    }

    if (meta.namespace) |ns| {
        try writer.part(ns.name);
        try writer.part(ns.description orelse "");
        try writer.part(ns.instructions orelse "");
    }

    return .{ .name = meta.name, .text = try text.toOwnedSlice(alloc) };
}

/// Pi's `schemaText` (`tool.js:63`): the schema's descriptions and property
/// names, recursively.
fn schemaText(writer: anytype, value: std.json.Value) !void {
    switch (value) {
        .object => |object| {
            if (object.get("description")) |desc| {
                if (desc == .string) try writer.part(desc.string);
            }
            if (object.get("properties")) |properties| {
                if (properties == .object) {
                    for (properties.object.keys(), properties.object.values()) |name, property| {
                        try writer.part(name);
                        try schemaText(writer, property);
                    }
                }
            }
            if (object.get("items")) |items| try schemaText(writer, items);
            for ([_][]const u8{ "anyOf", "oneOf", "allOf" }) |key| {
                const variants = object.get(key) orelse continue;
                if (variants != .array) continue;
                for (variants.array.items) |variant| try schemaText(writer, variant);
            }
        },
        else => {},
    }
}

/// One ranked tool.
pub const Match = struct {
    name: []const u8,
    score: f64,
};

/// Pi's `Bm25Ranker` parameters (`tool.js:92`).
pub const Options = struct {
    k1: f64 = 1.2,
    b: f64 = 0.75,
};

/// Pi's `Bm25Ranker.rank` (`tool.js:96`): Okapi BM25 over the documents' term
/// counts. Ties keep the document order.
///
/// The returned slice belongs to `alloc`; the names borrow the documents.
pub fn rank(
    alloc: Allocator,
    query: []const u8,
    documents: []const Document,
    limit: usize,
    options: Options,
) ![]Match {
    if (limit == 0 or documents.len == 0) return alloc.alloc(Match, 0);

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    const query_terms = try uniqueTerms(a, query);
    if (query_terms.len == 0) return alloc.alloc(Match, 0);

    // The term counts and the length of every document.
    const counts = try a.alloc(std.StringHashMapUnmanaged(usize), documents.len);
    const lengths = try a.alloc(usize, documents.len);
    for (documents, 0..) |document, index| {
        var map: std.StringHashMapUnmanaged(usize) = .empty;
        const terms = try tokenize(a, document.text);
        for (terms) |term| {
            const entry = try map.getOrPut(a, term);
            if (!entry.found_existing) entry.value_ptr.* = 0;
            entry.value_ptr.* += 1;
        }
        lengths[index] = try termTotal(a, map);
        counts[index] = map;
    }

    // The average document length. Pi: `lengths.reduce(...) / documents.length || 1`.
    var total: usize = 0;
    for (lengths) |length| total += length;
    const average: f64 = if (total == 0)
        1
    else
        @as(f64, @floatFromInt(total)) / @as(f64, @floatFromInt(documents.len));

    // The inverse document frequency of every query term.
    const idf = try a.alloc(f64, query_terms.len);
    for (query_terms, 0..) |term, index| {
        var frequency: usize = 0;
        for (counts) |map| {
            if (map.contains(term)) frequency += 1;
        }
        const n: f64 = @floatFromInt(documents.len);
        const df: f64 = @floatFromInt(frequency);
        idf[index] = @log(1 + (n - df + 0.5) / (df + 0.5));
    }

    var matches: std.ArrayList(Match) = .empty;
    for (documents, 0..) |document, index| {
        var score: f64 = 0;
        for (query_terms, 0..) |term, term_index| {
            const count = counts[index].get(term) orelse continue;
            if (count == 0) continue;
            const norm = options.k1 * (1 - options.b + (options.b * @as(f64, @floatFromInt(lengths[index]))) / average);
            const tf: f64 = @floatFromInt(count);
            score += idf[term_index] * ((tf * (options.k1 + 1)) / (tf + norm));
        }
        if (score > 0) try matches.append(a, .{ .name = document.name, .score = score });
    }

    // Pi sorts the matches by descending score; JavaScript's sort is stable, so
    // equal scores keep the document order. The index is the tie breaker.
    const scored = try a.alloc(Scored, matches.items.len);
    for (matches.items, 0..) |match, index| scored[index] = .{ .match = match, .index = index };
    std.mem.sort(Scored, scored, a, struct {
        fn lessThan(_: std.mem.Allocator, left: Scored, right: Scored) bool {
            if (left.match.score != right.match.score) return left.match.score > right.match.score;
            return left.index < right.index;
        }
    }.lessThan);

    const count = @min(limit, scored.len);
    const out = try alloc.alloc(Match, count);
    for (out, 0..) |*slot, index| slot.* = scored[index].match;
    return out;
}

const Scored = struct {
    match: Match,
    index: usize,
};

fn termTotal(alloc: Allocator, map: std.StringHashMapUnmanaged(usize)) !usize {
    var total: usize = 0;
    var it = map.iterator();
    while (it.next()) |entry| total += entry.value_ptr.*;
    _ = alloc;
    return total;
}

/// The query terms without a repeat, in the order they appear. Pi:
/// `[...new Set(tokenize(query))]`.
fn uniqueTerms(alloc: Allocator, query: []const u8) ![][]const u8 {
    const terms = try tokenize(alloc, query);
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(alloc);
    for (terms) |term| {
        var seen = false;
        for (out.items) |known| {
            if (std.mem.eql(u8, known, term)) {
                seen = true;
                break;
            }
        }
        if (!seen) try out.append(alloc, term);
    }
    return out.toOwnedSlice(alloc);
}

/// One tool the search loaded.
pub const Loaded = struct {
    name: []const u8,
    description: []const u8,
};

/// Pi's `searchAndLoad` (`tool.js:141`) without the loading: the searchable
/// tools that are not active yet, in BM25 order.
///
/// The returned slice belongs to `alloc`; the names and descriptions borrow the
/// catalogue.
pub fn search(
    alloc: Allocator,
    catalogue: []const Meta,
    active: []const []const u8,
    query: []const u8,
    limit: usize,
) ![]Loaded {
    var candidates: std.ArrayList(Meta) = .empty;
    defer candidates.deinit(alloc);
    for (catalogue) |meta| {
        if (containsName(active, meta.name)) continue;
        try candidates.append(alloc, meta);
    }
    if (candidates.items.len == 0) return alloc.alloc(Loaded, 0);

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    const documents = try a.alloc(Document, candidates.items.len);
    for (candidates.items, 0..) |meta, index| {
        documents[index] = try createDocument(a, meta);
    }
    const matches = try rank(a, query, documents, limit, .{});
    const out = try alloc.alloc(Loaded, matches.len);
    for (out, matches) |*slot, match| {
        const candidate = candidates.items[findMeta(candidates.items, match.name) orelse 0];
        slot.* = .{ .name = candidate.name, .description = candidate.description };
    }
    return out;
}

fn findMeta(catalogue: []const Meta, name: []const u8) ?usize {
    for (catalogue, 0..) |meta, index| {
        if (std.mem.eql(u8, meta.name, name)) return index;
    }
    return null;
}

fn containsName(list: []const []const u8, name: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, name)) return true;
    }
    return false;
}

/// Pi's result text (`tool.js:181`): the tools that were loaded, one per line,
/// with the first line of their description.
pub fn renderText(alloc: Allocator, loaded: []const Loaded) ![]u8 {
    if (loaded.len == 0) return alloc.dupe(u8, "No matching tools found.");
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    const w = &aw.writer;
    try w.print("Loaded {d} tool{s}. They are available from your next call:\n", .{
        loaded.len,
        if (loaded.len == 1) "" else "s",
    });
    for (loaded, 0..) |tool, index| {
        if (index != 0) try w.writeByte('\n');
        try w.writeAll("- ");
        try w.writeAll(tool.name);
        try w.writeAll(": ");
        try w.writeAll(firstLine(tool.description));
    }
    return aw.toOwnedSlice();
}

/// The first line of a description, without the line break itself. Pi:
/// `description.trim().split(/\r?\n/)[0]`.
fn firstLine(text: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    var end = trimmed.len;
    for (trimmed, 0..) |c, index| {
        if (c == '\n') {
            end = index;
            break;
        }
        if (c == '\r') {
            end = index;
            break;
        }
    }
    return trimmed[0..end];
}

/// Pi's `details` of the tool result: the names of the loaded tools.
pub fn detailsJson(alloc: Allocator, loaded: []const Loaded) ![]u8 {
    const Details = struct { loaded: []const []const u8 };
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(alloc);
    for (loaded) |tool| try names.append(alloc, tool.name);
    return std.json.Stringify.valueAlloc(alloc, Details{ .loaded = names.items }, .{});
}
