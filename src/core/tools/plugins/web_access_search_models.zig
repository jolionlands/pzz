//! P23 model-credential search providers (pi-web-access 0.33.0):
//! openai (`openai-search.ts`), kimi (`kimi-search.ts`), xai (`xai-search.ts`).
//! mistral (`mistral-search.ts`), gemini API leg only (`searchWithGeminiApi`).
//! PENDING Gemini: ADC leg, Gemini Web cookie leg, grounding redirect HEAD
//! resolution — this is NOT full Gemini. Root owns the dispatcher.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const plugin = @import("../plugin.zig");
const ma = @import("../model_access.zig");
const api = @import("web_access_search.zig");
const iog = @import("iog");
const cred_src = @import("web_access_credential.zig");
const adc = @import("web_access_pdf_adc.zig");
const pdf_config = @import("web_access_pdf_config.zig");
const pdf_http = @import("web_access_pdf_http.zig");

const Header = plugin.Http.Header;
const Kind = api.Failure.Kind;

pub fn handles(id: []const u8) bool {
    const ids = [_][]const u8{ "openai", "kimi", "xai", "mistral", "gemini" };
    for (ids) |name| if (std.mem.eql(u8, name, id)) return true;
    return false;
}

/// `is<X>Available()` for the five model-credential ids
/// (gemini-search.ts:431-469): `isOpenAISearchAvailable` (the run's model catalog
/// or `OPENAI_API_KEY`, `:432-436`), `isKimiSearchAvailable` (:467),
/// `isXaiSearchAvailable` (:453), `isMistralAvailable` (:454, a credential
/// source) and `isGeminiApiAvailable` (:466). The Gemini Web half of `:466`
/// (`isGeminiWebOptionallyAvailable`) is not ported, so availability here is the
/// API leg only. Pure: never runs a command, never fetches.
pub fn available(ctx: *const plugin.Ctx, config: *const api.Config, id: []const u8) anyerror!bool {
    if (std.mem.eql(u8, id, "gemini")) return geminiApiAvailable(ctx, config);
    var arena_state = std.heap.ArenaAllocator.init(ctx.alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    if (std.mem.eql(u8, id, "mistral")) {
        return cred_src.has(settingString(config, "mistralApiKey"), try ctx.env.getOwned(arena, "MISTRAL_API_KEY"));
    }
    if (std.mem.eql(u8, id, "openai")) return (try resolveOpenAi(ctx, arena)) != null;
    if (std.mem.eql(u8, id, "kimi")) return (try resolveKimi(ctx, arena)) != null;
    if (std.mem.eql(u8, id, "xai")) return (try resolveXai(ctx, arena)) != null;
    return false;
}

pub fn search(ctx: *const plugin.Ctx, config: *const api.Config, id: []const u8, query: []const u8, opts: api.Options) anyerror!api.Outcome {
    var arena_state = std.heap.ArenaAllocator.init(ctx.alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    if (std.mem.eql(u8, id, "openai")) return openai(ctx, config, arena, query, opts);
    if (std.mem.eql(u8, id, "kimi")) return kimi(ctx, config, arena, query, opts);
    if (std.mem.eql(u8, id, "xai")) return xai(ctx, config, arena, query, opts);
    if (std.mem.eql(u8, id, "mistral")) return mistral(ctx, config, arena, query, opts);
    if (std.mem.eql(u8, id, "gemini")) return gemini(ctx, config, arena, query);
    return fail(ctx, .unsupported, "the {s} search backend is not ported yet", .{id});
}

// ---------------------------------------------------------------- shared

fn fail(ctx: *const plugin.Ctx, kind: Kind, comptime fmt: []const u8, args: anytype) Allocator.Error!api.Outcome {
    return .{ .failed = .{ .kind = kind, .message = try std.fmt.allocPrint(ctx.alloc, fmt, args) } };
}

fn aborted(ctx: *const plugin.Ctx) Allocator.Error!api.Outcome {
    return fail(ctx, .aborted, "The operation was aborted", .{});
}

/// Body text for an error message: at most 300 bytes, key redacted.
fn errorBody(arena: Allocator, body: []const u8, secret: []const u8) Allocator.Error![]const u8 {
    const trimmed = std.mem.trim(u8, body, " \t\r\n");
    const clipped = trimmed[0..@min(trimmed.len, 300)];
    if (secret.len == 0) return clipped;
    return std.mem.replaceOwned(u8, arena, clipped, secret, "[redacted]");
}

fn statusKind(status: u16) Kind {
    return switch (status) {
        401, 403 => .auth,
        400, 422 => .invalid_request,
        402, 429 => .quota,
        408, 425 => .transient,
        else => if (status >= 500) .transient else .unknown,
    };
}

fn containsIgnoreCase(hay: []const u8, needle: []const u8) bool {
    if (needle.len > hay.len) return false;
    var i: usize = 0;
    while (i + needle.len <= hay.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(hay[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn parseJson(arena: Allocator, body: []const u8) error{ OutOfMemory, Invalid }!Value {
    return std.json.parseFromSliceLeaky(Value, arena, body, .{}) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Invalid,
    };
}

/// V8 `JSON.parse` SyntaxError text for the bounded shapes measured against
/// the Node 22 oracle (`node -e 'JSON.parse(s)'`):
///   - whitespace-only/empty: "Unexpected end of JSON input"
///   - first non-whitespace byte is printable ASCII that cannot start a JSON
///     value: "Unexpected token 'c', \"<src>\" is not valid JSON", where src
///     is the whole input when len <= 20, else its first 10 bytes + `"...`.
/// Other malformed shapes (mid-document errors) are not oracle-backed here
/// and keep the generic text; no V8 parser is reimplemented.
fn v8JsonError(arena: Allocator, body: []const u8) Allocator.Error![]const u8 {
    const lead = std.mem.indexOfNone(u8, body, " \t\r\n") orelse return "Unexpected end of JSON input";
    const c = body[lead];
    const starts_value = std.mem.indexOfScalar(u8, "{[\"-0123456789tfn", c) != null;
    if (starts_value or c < 0x20 or c > 0x7e or c == '\'') return "Unexpected token in JSON";
    if (body.len <= 20) return std.fmt.allocPrint(arena, "Unexpected token '{c}', \"{s}\" is not valid JSON", .{ c, body });
    return std.fmt.allocPrint(arena, "Unexpected token '{c}', \"{s}\"... is not valid JSON", .{ c, body[0..10] });
}

/// Sends one request; `null` result means the caller gets `out` (a failure).
const Sent = union(enum) { response: plugin.Http.Response, failed: api.Outcome };

fn send(ctx: *const plugin.Ctx, arena: Allocator, label_text: []const u8, timeout_text: ?[]const u8, req: plugin.Http.Request) Allocator.Error!Sent {
    if (ctx.canceled()) return .{ .failed = try aborted(ctx) };
    const http = ctx.http orelse return .{ .failed = try fail(ctx, .network, "{s}: no HTTP transport", .{label_text}) };
    const reply = try http.fetch(arena, req, ctx.cancel);
    switch (reply) {
        .failed => |f| return .{ .failed = switch (f.reason) {
            .aborted => try aborted(ctx),
            .timeout => if (timeout_text) |t| try fail(ctx, .transient, "{s}", .{t}) else try fail(ctx, .transient, "{s} request timed out", .{label_text}),
            .network => try fail(ctx, .network, "{s}", .{f.message}),
        } },
        .response => |r| return .{ .response = r },
    }
}

/// Builds the owned Response from arena-held strings.
fn finish(ctx: *const plugin.Ctx, id: []const u8, answer: []const u8, items: []const Item) Allocator.Error!api.Outcome {
    const a = ctx.alloc;
    const results = try a.alloc(api.SearchResult, items.len);
    var done: usize = 0;
    errdefer {
        for (results[0..done]) |r| r.deinit(a);
        a.free(results);
    }
    for (items) |item| {
        const title = try a.dupe(u8, item.title);
        errdefer a.free(title);
        const url = try a.dupe(u8, item.url);
        errdefer a.free(url);
        const snippet = try a.dupe(u8, item.snippet);
        results[done] = .{ .title = title, .url = url, .snippet = snippet };
        done += 1;
    }
    const owned = try a.dupe(u8, answer);
    return .{ .ok = .{ .provider = id, .answer = owned, .results = results } };
}

const Item = struct { title: []const u8, url: []const u8, snippet: []const u8 };

fn hasUrl(items: []const Item, url: []const u8) bool {
    for (items) |it| if (std.mem.eql(u8, it.url, url)) return true;
    return false;
}

fn bearer(arena: Allocator, k: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "Bearer {s}", .{k});
}

/// Instruction lines shared by openai/xai.
fn recencyLabel(r: api.Recency) ?[]const u8 {
    return switch (r) {
        .day => "past 24 hours",
        .week => "past week",
        .month => "past month",
        .year => "past year",
        else => null,
    };
}

const Domains = struct { allowed: []const []const u8, blocked: []const []const u8 };

fn normalizeDomain(raw: []const u8) []const u8 {
    var d = std.mem.trim(u8, raw, " \t");
    if (d.len != 0 and d[0] == '-') d = std.mem.trim(u8, d[1..], " \t");
    if (std.mem.indexOf(u8, d, "://")) |at| d = d[at + 3 ..];
    if (std.mem.indexOfAny(u8, d, "/?#")) |at| d = d[0..at];
    if (std.mem.startsWith(u8, d, "www.")) d = d[4..];
    return d;
}

fn splitDomains(arena: Allocator, domains: []const []const u8) Allocator.Error!Domains {
    var allowed: std.ArrayList([]const u8) = .empty;
    var blocked: std.ArrayList([]const u8) = .empty;
    for (domains) |raw| {
        const d = normalizeDomain(raw);
        if (d.len == 0) continue;
        const neg = std.mem.startsWith(u8, std.mem.trim(u8, raw, " \t"), "-");
        const list = if (neg) &blocked else &allowed;
        var dup = false;
        for (list.items) |x| {
            if (std.ascii.eqlIgnoreCase(x, d)) dup = true;
        }
        if (!dup and list.items.len < 100) try list.append(arena, try std.ascii.allocLowerString(arena, d));
    }
    return .{ .allowed = allowed.items, .blocked = blocked.items };
}

fn writeStringArray(w: *std.Io.Writer, items: []const []const u8) !void {
    try w.writeByte('[');
    for (items, 0..) |s, i| {
        if (i != 0) try w.writeByte(',');
        try api.writeJsonString(w, s);
    }
    try w.writeByte(']');
}

fn instructions(arena: Allocator, lead: []const []const u8, opts: api.Options, d: Domains) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    write: {
        for (lead, 0..) |line, i| {
            if (i != 0) w.writeByte(' ') catch break :write;
            w.writeAll(line) catch break :write;
        }
        if (recencyLabel(opts.recency)) |l| w.print(" Prefer sources from the {s}.", .{l}) catch break :write;
        w.print(" Prefer around {d} distinct sources.", .{opts.num_results}) catch break :write;
        if (d.allowed.len != 0) {
            w.writeAll(" Only use sources from: ") catch break :write;
            joinComma(w, d.allowed) catch break :write;
            w.writeByte('.') catch break :write;
        }
        if (d.blocked.len != 0) {
            w.writeAll(" Do not use sources from: ") catch break :write;
            joinComma(w, d.blocked) catch break :write;
            w.writeByte('.') catch break :write;
        }
        return out.toOwnedSlice();
    }
    return error.OutOfMemory;
}

fn joinComma(w: *std.Io.Writer, items: []const []const u8) !void {
    for (items, 0..) |s, i| {
        if (i != 0) try w.writeAll(", ");
        try w.writeAll(s);
    }
}

// ---------------------------------------------------------------- openai

const openai_api_url = "https://api.openai.com/v1";
const openai_responses_url = "https://api.openai.com/v1/responses";
const codex_responses_url = "https://chatgpt.com/backend-api/codex/responses";
const openai_providers = [_][]const u8{ "openai-codex", "openai" };
const openai_fallback_model = "gpt-5.6-terra";

const OpenAiCred = struct {
    model: []const u8,
    provider: []const u8,
    key: []const u8,
    headers: []const Header = &.{},
    base_url: ?[]const u8 = null,
};

fn hasSegment(id: []const u8, seg: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, id, "-_.:/");
    while (it.next()) |part| if (std.ascii.eqlIgnoreCase(part, seg)) return true;
    return false;
}

/// Compares ids by their numeric runs, descending (gpt-5.10 before gpt-5.9).
fn idNewer(_: void, a: ma.ModelInfo, b: ma.ModelInfo) bool {
    return compareIds(a.id, b.id) == .gt;
}

fn compareIds(a: []const u8, b: []const u8) std.math.Order {
    var i: usize = 0;
    var j: usize = 0;
    while (i < a.len and j < b.len) {
        if (std.ascii.isDigit(a[i]) and std.ascii.isDigit(b[j])) {
            var ei = i;
            while (ei < a.len and std.ascii.isDigit(a[ei])) ei += 1;
            var ej = j;
            while (ej < b.len and std.ascii.isDigit(b[ej])) ej += 1;
            const na = std.fmt.parseInt(u64, a[i..ei], 10) catch 0;
            const nb = std.fmt.parseInt(u64, b[j..ej], 10) catch 0;
            if (na != nb) return std.math.order(na, nb);
            i = ei;
            j = ej;
        } else {
            if (a[i] != b[j]) return std.math.order(a[i], b[j]);
            i += 1;
            j += 1;
        }
    }
    return std.math.order(a.len - i, b.len - j);
}

/// `^gpt-\d+(\.\d+)?$`
fn isPlainGpt(id: []const u8) bool {
    if (!std.mem.startsWith(u8, id, "gpt-")) return false;
    const rest = id[4..];
    var i: usize = 0;
    while (i < rest.len and std.ascii.isDigit(rest[i])) i += 1;
    if (i == 0) return false;
    if (i == rest.len) return true;
    if (rest[i] != '.') return false;
    i += 1;
    const start = i;
    while (i < rest.len and std.ascii.isDigit(rest[i])) i += 1;
    return i > start and i == rest.len;
}

fn pickSearchModel(arena: Allocator, provider: []const u8, all: []const ma.ModelInfo) Allocator.Error!?ma.ModelInfo {
    var list: std.ArrayList(ma.ModelInfo) = .empty;
    for (all) |m| {
        if (!std.mem.eql(u8, m.provider, provider)) continue;
        if (!std.mem.eql(u8, m.api, "openai-responses") and !std.mem.eql(u8, m.api, "openai-codex-responses")) continue;
        if (hasSegment(m.id, "pro") or hasSegment(m.id, "ultra")) continue;
        try list.append(arena, m);
    }
    if (list.items.len == 0) return null;
    std.mem.sort(ma.ModelInfo, list.items, {}, idNewer);
    for (list.items) |m| if (hasSegment(m.id, "terra")) return m;
    for (list.items) |m| if (isPlainGpt(m.id)) return m;
    for (list.items) |m| if (std.mem.startsWith(u8, m.id, "gpt-") and m.id.len > 4 and std.ascii.isDigit(m.id[4])) return m;
    return list.items[0];
}

fn resolveOpenAi(ctx: *const plugin.Ctx, arena: Allocator) !?OpenAiCred {
    if (ctx.models) |access| {
        for (openai_providers) |provider| {
            const model = try pickSearchModel(arena, provider, access.getAll()) orelse continue;
            const auth = try access.getApiKeyAndHeaders(arena, model);
            if (!auth.ok) continue;
            const k = auth.api_key orelse continue;
            if (k.len == 0) continue;
            // `{...model.headers, ...auth.headers}`: same-name (case-sensitive)
            // keys are overridden in their original insertion position.
            var headers: std.ArrayList(Header) = .empty;
            try headers.appendSlice(arena, model.headers);
            outer: for (auth.headers) |h| {
                for (headers.items) |*e| if (std.mem.eql(u8, e.name, h.name)) {
                    e.value = h.value;
                    continue :outer;
                };
                try headers.append(arena, h);
            }
            return .{ .model = model.id, .provider = provider, .key = k, .headers = headers.items, .base_url = auth.base_url orelse model.base_url };
        }
    }
    if (ctx.env.get("OPENAI_API_KEY")) |k| {
        const t = std.mem.trim(u8, k, " \t\r\n");
        if (t.len != 0) return .{ .model = openai_fallback_model, .provider = "openai", .key = t };
    }
    return null;
}

/// JWT payload's `https://api.openai.com/auth` claim, if any.
fn codexClaim(arena: Allocator, token: []const u8) Allocator.Error!?Value {
    var parts = std.mem.splitScalar(u8, token, '.');
    _ = parts.next() orelse return null;
    const payload = parts.next() orelse return null;
    if (parts.next() == null) return null;
    const trimmed = std.mem.trimEnd(u8, payload, "=");
    const decoder = std.base64.url_safe_no_pad.Decoder;
    const size = decoder.calcSizeForSlice(trimmed) catch return null;
    const buf = try arena.alloc(u8, size);
    decoder.decode(buf, trimmed) catch return null;
    const root = parseJson(arena, buf) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => return null,
    };
    const claim = api.objectField(root, "https://api.openai.com/auth") orelse return null;
    return if (claim == .object) claim else null;
}

fn openai(ctx: *const plugin.Ctx, config: *const api.Config, arena: Allocator, query: []const u8, opts: api.Options) !api.Outcome {
    const cred = try resolveOpenAi(ctx, arena) orelse {
        const path = try api.configPath(arena, ctx.env);
        return fail(ctx, .credential, "OpenAI web search unavailable. Either:\n  1. Use /login to sign in with a Codex subscription\n  2. Create {s} with {{ \"openaiApiKey\": \"your-key\" }}\n  3. Set OPENAI_API_KEY environment variable", .{path});
    };
    const claim = try codexClaim(arena, cred.key);
    const codex = std.mem.eql(u8, cred.provider, "openai-codex") or claim != null;
    if (!codex) if (cred.base_url) |base| {
        if (!std.mem.eql(u8, std.mem.trimEnd(u8, std.mem.trim(u8, base, " \t"), "/"), openai_api_url)) {
            const path = try api.configPath(arena, ctx.env);
            return fail(ctx, .invalid_request, "OpenAI web search cannot reuse Pi credentials with a custom baseUrl by default. Set openaiResponsesUrl in {s} to the full Responses endpoint for this credential.", .{path});
        }
    };

    var headers: std.ArrayList(Header) = .empty;
    for (cred.headers) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "authorization") or std.ascii.eqlIgnoreCase(h.name, "content-type")) continue;
        try headers.append(arena, h);
    }
    try headers.append(arena, .{ .name = "Authorization", .value = try bearer(arena, cred.key) });
    try headers.append(arena, .{ .name = "Content-Type", .value = "application/json" });
    try headers.append(arena, .{ .name = "OpenAI-Beta", .value = "responses=experimental" });
    if (codex) {
        if (claim) |c| {
            const account = std.mem.trim(u8, api.stringField(c, "chatgpt_account_id"), " \t\r\n");
            if (account.len != 0) try headers.append(arena, .{ .name = "chatgpt-account-id", .value = account });
        }
        try headers.append(arena, .{ .name = "originator", .value = "pi" });
    }

    const domains = try splitDomains(arena, opts.domains);
    const body = try openaiBody(arena, cred.model, query, opts, domains);
    const url = config.baseFor("openai", if (codex) codex_responses_url else openai_responses_url);
    const sent = try send(ctx, arena, "OpenAI API", null, .{ .url = url, .method = .post, .headers = headers.items, .body = body, .max_redirects = 0, .max_body = 16 * 1024 * 1024, .timeout_ms = 60000 });
    const response = switch (sent) {
        .failed => |out| return out,
        .response => |r| r,
    };
    if (response.status < 200 or response.status >= 300) {
        const text = try errorBody(arena, response.body, cred.key);
        var kind = statusKind(response.status);
        if (kind == .invalid_request and containsIgnoreCase(response.body, "web_search") and
            (containsIgnoreCase(response.body, "not supported") or containsIgnoreCase(response.body, "unsupported"))) kind = .unsupported;
        return fail(ctx, kind, "OpenAI API error {d}: {s}", .{ response.status, text });
    }
    return openaiParse(ctx, arena, response.body, opts);
}

fn openaiBody(arena: Allocator, model: []const u8, query: []const u8, opts: api.Options, d: Domains) Allocator.Error![]const u8 {
    const lead = [_][]const u8{
        "Search the web and return a concise answer grounded only in the web results.",
        "Include clickable source citations in the response text when possible.",
    };
    const instr = try instructions(arena, &lead, opts, d);
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    write: {
        w.writeAll("{\"model\":") catch break :write;
        api.writeJsonString(w, model) catch break :write;
        w.writeAll(",\"instructions\":") catch break :write;
        api.writeJsonString(w, instr) catch break :write;
        w.writeAll(",\"input\":[{\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":") catch break :write;
        api.writeJsonString(w, query) catch break :write;
        w.writeAll("}]}],\"tools\":[{\"type\":\"web_search\"") catch break :write;
        if (d.allowed.len != 0 or d.blocked.len != 0) {
            w.writeAll(",\"filters\":{") catch break :write;
            if (d.allowed.len != 0) {
                w.writeAll("\"allowed_domains\":") catch break :write;
                writeStringArray(w, d.allowed) catch break :write;
            }
            if (d.blocked.len != 0) {
                if (d.allowed.len != 0) w.writeByte(',') catch break :write;
                w.writeAll("\"blocked_domains\":") catch break :write;
                writeStringArray(w, d.blocked) catch break :write;
            }
            w.writeByte('}') catch break :write;
        }
        w.writeAll("}],\"include\":[\"web_search_call.action.sources\"],\"store\":false,\"stream\":true,\"tool_choice\":\"required\",\"parallel_tool_calls\":true}") catch break :write;
        return out.toOwnedSlice();
    }
    return error.OutOfMemory;
}

/// Response output items from a JSON body or an SSE stream.
fn openaiItems(arena: Allocator, body: []const u8) !union(enum) { items: []const Value, invalid_json: []const u8 } {
    const trimmed = std.mem.trim(u8, body, " \t\r\n");
    if (trimmed.len != 0 and (trimmed[0] == '{' or trimmed[0] == '[')) {
        const root = std.json.parseFromSliceLeaky(Value, arena, trimmed, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{ .invalid_json = @errorName(err) },
        };
        if (root == .array) return .{ .items = root.array.items };
        if (api.objectField(root, "response")) |inner| {
            const out = api.arrayField(inner, "output");
            if (out.len != 0) return .{ .items = out };
        }
        return .{ .items = api.arrayField(root, "output") };
    }
    var items: std.ArrayList(Value) = .empty;
    var final: []const Value = &.{};
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (!std.mem.startsWith(u8, line, "data:")) continue;
        const data = std.mem.trim(u8, line[5..], " \t");
        if (data.len == 0 or std.mem.eql(u8, data, "[DONE]")) continue;
        const event = parseJson(arena, data) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Invalid => continue,
        };
        const kind = api.stringField(event, "type");
        if (std.mem.eql(u8, kind, "response.output_item.done")) {
            if (api.objectField(event, "item")) |item| try items.append(arena, item);
        } else if (std.mem.eql(u8, kind, "response.done") or std.mem.eql(u8, kind, "response.completed")) {
            if (api.objectField(event, "response")) |r| final = api.arrayField(r, "output");
        }
    }
    if (items.items.len == 0) return .{ .items = final };
    return .{ .items = items.items };
}

fn cleanOpenAiUrl(arena: Allocator, url: []const u8) Allocator.Error![]const u8 {
    const q = std.mem.indexOfScalar(u8, url, '?') orelse return url;
    const hash = std.mem.indexOfScalarPos(u8, url, q, '#') orelse url.len;
    var kept: std.ArrayList(u8) = .empty;
    var params = std.mem.splitScalar(u8, url[q + 1 .. hash], '&');
    var changed = false;
    while (params.next()) |p| {
        if (std.mem.eql(u8, p, "utm_source=openai")) {
            changed = true;
            continue;
        }
        if (p.len == 0) continue;
        try kept.append(arena, if (kept.items.len == 0) '?' else '&');
        try kept.appendSlice(arena, p);
    }
    if (!changed) return url;
    return std.mem.concat(arena, u8, &.{ url[0..q], kept.items, url[hash..] });
}

/// Strip `[text](url)` to `text`.
fn stripMarkdownLinks(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '[') {
            if (std.mem.indexOfScalarPos(u8, text, i + 1, ']')) |close| {
                if (close + 1 < text.len and text[close + 1] == '(') {
                    if (std.mem.indexOfScalarPos(u8, text, close + 2, ')')) |end| {
                        try out.appendSlice(arena, text[i + 1 .. close]);
                        i = end + 1;
                        continue;
                    }
                }
            }
        }
        try out.append(arena, text[i]);
        i += 1;
    }
    return out.items;
}

fn citationSnippet(arena: Allocator, text: []const u8, ann: Value) Allocator.Error![]const u8 {
    const start_f = api.numberField(ann, "start_index") orelse return "";
    const end_f = api.numberField(ann, "end_index") orelse start_f;
    const start: usize = @intFromFloat(@max(0, start_f));
    const end: usize = @intFromFloat(@max(0, end_f));
    const lo = @min(text.len, start -| 100);
    const hi = @min(text.len, end + 100);
    if (lo >= hi) return "";
    const stripped = std.mem.trim(u8, try stripMarkdownLinks(arena, text[lo..hi]), " \t\r\n");
    if (stripped.len > 300) return std.mem.concat(arena, u8, &.{ stripped[0..297], "..." });
    return stripped;
}

fn openaiParse(ctx: *const plugin.Ctx, arena: Allocator, body: []const u8, opts: api.Options) !api.Outcome {
    const parsed = try openaiItems(arena, body);
    const items = switch (parsed) {
        .invalid_json => |e| return fail(ctx, .invalid_response, "OpenAI API returned invalid JSON: {s}", .{e}),
        .items => |v| v,
    };
    if (items.len == 0) return fail(ctx, .invalid_response, "OpenAI API returned no parseable response output", .{});
    var calls: std.ArrayList(Value) = .empty;
    for (items) |it| if (std.mem.eql(u8, api.stringField(it, "type"), "web_search_call")) try calls.append(arena, it);
    if (calls.items.len == 0) return fail(ctx, .invalid_response, "OpenAI web_search returned no web_search_call", .{});

    const cap = @min(opts.num_results, 20);
    var answer: std.ArrayList(u8) = .empty;
    var results: std.ArrayList(Item) = .empty;
    for (items) |it| {
        if (!std.mem.eql(u8, api.stringField(it, "type"), "message")) continue;
        for (api.arrayField(it, "content")) |part| {
            const text = api.stringField(part, "text");
            if (text.len != 0) {
                if (answer.items.len != 0) try answer.append(arena, '\n');
                try answer.appendSlice(arena, text);
            }
            for (api.arrayField(part, "annotations")) |ann| {
                if (!std.mem.eql(u8, api.stringField(ann, "type"), "url_citation")) continue;
                const raw = api.stringField(ann, "url");
                if (raw.len == 0) continue;
                const url = try cleanOpenAiUrl(arena, raw);
                if (hasUrl(results.items, url)) continue;
                const title = api.stringField(ann, "title");
                try results.append(arena, .{ .url = url, .title = if (title.len != 0) title else url, .snippet = try citationSnippet(arena, text, ann) });
            }
        }
    }
    for (calls.items) |call| {
        const lists = [_][]const Value{
            if (api.objectField(call, "action")) |a| api.arrayField(a, "sources") else &.{},
            api.arrayField(call, "sources"),
            api.arrayField(call, "results"),
        };
        for (lists) |list| for (list) |src| {
            const raw = api.firstOf(src, &.{ "url", "source_website_url" });
            if (raw.len == 0) continue;
            const url = try cleanOpenAiUrl(arena, raw);
            if (hasUrl(results.items, url)) continue;
            const title = api.firstOf(src, &.{ "title", "caption" });
            try results.append(arena, .{ .url = url, .title = if (title.len != 0) title else url, .snippet = "" });
        };
    }
    const final_answer = std.mem.trim(u8, answer.items, " \t\r\n");
    if (final_answer.len == 0 and results.items.len == 0) return fail(ctx, .invalid_response, "OpenAI web_search returned no answer or sources", .{});
    return finish(ctx, "openai", final_answer, results.items[0..@min(cap, results.items.len)]);
}

// ---------------------------------------------------------------- kimi

const kimi_url = "https://api.kimi.com/coding/v1/search";
const kimi_providers = [_][]const u8{ "kimi-coding", "kimi-code" };

const KimiCred = struct { key: []const u8, headers: []const Header };

fn bearerToken(headers: []const Header) ?[]const u8 {
    for (headers) |h| {
        if (!std.ascii.eqlIgnoreCase(h.name, "authorization")) continue;
        const v = std.mem.trim(u8, h.value, " \t");
        if (v.len > 7 and std.ascii.eqlIgnoreCase(v[0..7], "bearer ")) {
            const t = std.mem.trim(u8, v[7..], " \t");
            if (t.len != 0) return t;
        }
    }
    return null;
}

fn resolveKimi(ctx: *const plugin.Ctx, arena: Allocator) !?KimiCred {
    const access = ctx.models orelse return null;
    for (kimi_providers) |provider| {
        for (access.getAll()) |model| {
            if (!std.mem.eql(u8, model.provider, provider)) continue;
            const auth = try access.getApiKeyAndHeaders(arena, model);
            if (!auth.ok) continue;
            const k = if (auth.api_key) |k| (if (k.len != 0) k else bearerToken(auth.headers)) else bearerToken(auth.headers);
            if (k) |found| return .{ .key = found, .headers = auth.headers };
        }
    }
    return null;
}

fn hostOf(url: []const u8) []const u8 {
    const at = std.mem.indexOf(u8, url, "://") orelse return "";
    var host = url[at + 3 ..];
    if (std.mem.indexOfAny(u8, host, "/?#")) |end| host = host[0..end];
    if (std.mem.lastIndexOfScalar(u8, host, '@')) |end| host = host[end + 1 ..];
    if (std.mem.indexOfScalar(u8, host, ':')) |end| host = host[0..end];
    return host;
}

fn hostMatches(host: []const u8, domain: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(host, domain)) return true;
    return host.len > domain.len and host[host.len - domain.len - 1] == '.' and
        std.ascii.eqlIgnoreCase(host[host.len - domain.len ..], domain);
}

fn domainAllowed(url: []const u8, d: Domains) bool {
    const host = hostOf(url);
    for (d.blocked) |b| if (hostMatches(host, b)) return false;
    if (d.allowed.len == 0) return true;
    for (d.allowed) |a| if (hostMatches(host, a)) return true;
    return false;
}

fn uuidV4(arena: Allocator) Allocator.Error![]const u8 {
    var b: [16]u8 = undefined;
    iog.randomBytes(&b);
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    const hex = std.fmt.bytesToHex(b, .lower);
    return std.fmt.allocPrint(arena, "{s}-{s}-{s}-{s}-{s}", .{ hex[0..8], hex[8..12], hex[12..16], hex[16..20], hex[20..32] });
}

fn kimi(ctx: *const plugin.Ctx, config: *const api.Config, arena: Allocator, query: []const u8, opts: api.Options) !api.Outcome {
    const cred = try resolveKimi(ctx, arena) orelse
        return fail(ctx, .credential, "Kimi Code web search unavailable. Run /login kimi-coding to authenticate a Kimi Code Plan account.", .{});
    var headers: std.ArrayList(Header) = .empty;
    for (cred.headers) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "authorization") or std.ascii.eqlIgnoreCase(h.name, "content-type")) continue;
        try headers.append(arena, h);
    }
    try headers.append(arena, .{ .name = "Authorization", .value = try bearer(arena, cred.key) });
    try headers.append(arena, .{ .name = "Content-Type", .value = "application/json" });
    try headers.append(arena, .{ .name = "X-Msh-Tool-Call-Id", .value = try uuidV4(arena) });
    const body = try api.jsonBody(arena, &.{.{ .key = "text_query", .string = query }});
    const url = config.baseFor("kimi", kimi_url);
    const sent = try send(ctx, arena, "Kimi Code search API", "Kimi Code search API timed out", .{ .url = url, .method = .post, .headers = headers.items, .body = body, .max_redirects = 0, .max_body = 8 * 1024 * 1024, .timeout_ms = 30000 });
    const response = switch (sent) {
        .failed => |out| return out,
        .response => |r| r,
    };
    if (response.status < 200 or response.status >= 300) {
        const text = try errorBody(arena, response.body, cred.key);
        return fail(ctx, statusKind(response.status), "Kimi Code search API error {d}: {s}", .{ response.status, text });
    }
    const root = parseJson(arena, response.body) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => return fail(ctx, .invalid_response, "Kimi Code search API returned invalid JSON", .{}),
    };
    const list = api.objectField(root, "search_results") orelse
        return fail(ctx, .invalid_response, "Kimi Code search API returned an invalid response: search_results must be an array", .{});
    if (list != .array) return fail(ctx, .invalid_response, "Kimi Code search API returned an invalid response: search_results must be an array", .{});

    const domains = try splitDomains(arena, opts.domains);
    var results: std.ArrayList(Item) = .empty;
    for (list.array.items) |entry| {
        if (results.items.len >= opts.num_results) break;
        const link = std.mem.trim(u8, api.stringField(entry, "url"), " \t\r\n");
        if (!std.mem.startsWith(u8, link, "http://") and !std.mem.startsWith(u8, link, "https://")) continue;
        if (!domainAllowed(link, domains)) continue;
        const title = std.mem.trim(u8, api.stringField(entry, "title"), " \t\r\n");
        const snippet = std.mem.trim(u8, api.stringField(entry, "snippet"), " \t\r\n");
        try results.append(arena, .{ .url = link, .title = if (title.len != 0) title else link, .snippet = snippet });
    }
    if (results.items.len == 0) return fail(ctx, .invalid_response, "Kimi Code search API returned no results", .{});
    var answer: std.ArrayList(u8) = .empty;
    for (results.items, 0..) |r, i| {
        if (i != 0) try answer.appendSlice(arena, "\n\n");
        if (r.snippet.len != 0) {
            try answer.appendSlice(arena, r.snippet);
            try answer.append(arena, '\n');
        }
        try answer.print(arena, "Source: {s} ({s})", .{ r.title, r.url });
    }
    return finish(ctx, "kimi", answer.items, results.items);
}

// ---------------------------------------------------------------- credentials

/// A web-search.json string setting; non-strings count as absent.
fn settingString(config: *const api.Config, k: []const u8) ?[]const u8 {
    const v = config.setting(k) orelse return null;
    return if (v == .string) v.string else null;
}

const Key = union(enum) { value: ?[]const u8, failed: api.Outcome };

/// `resolveCredential` through the shared resolver (env, `$NAME`, `$$`,
/// `!command` via ctx.proc).
fn credential(ctx: *const plugin.Ctx, arena: Allocator, config: *const api.Config, provider: []const u8, config_key: []const u8, env_name: []const u8) Allocator.Error!Key {
    const resolved = try cred_src.resolve(ctx, arena, provider, settingString(config, config_key), try ctx.env.getOwned(arena, env_name));
    return switch (resolved) {
        .value => |v| .{ .value = v },
        .failed => |m| .{ .failed = if (ctx.canceled()) try aborted(ctx) else try fail(ctx, .credential, "{s}", .{m}) },
    };
}

// ---------------------------------------------------------------- mistral

const mistral_url = "https://api.mistral.ai/v1/conversations";

fn mistral(ctx: *const plugin.Ctx, config: *const api.Config, arena: Allocator, query: []const u8, opts: api.Options) !api.Outcome {
    // mistral-search.ts 52-65.
    var model: []const u8 = "mistral-small-latest";
    if (config.setting("mistralSearchModel")) |v| {
        const t = if (v == .string) std.mem.trim(u8, v.string, " \t\r\n") else "";
        if (t.len == 0) {
            const path = try api.configPath(arena, ctx.env);
            // classifyProviderError 367 /must be an? / -> config.
            return fail(ctx, .config, "mistralSearchModel in {s} must be a non-empty string", .{path});
        }
        model = t;
    }
    var tool: []const u8 = "web_search";
    if (config.setting("mistralSearchTool")) |v| {
        const ok = v == .string and (std.mem.eql(u8, v.string, "web_search") or std.mem.eql(u8, v.string, "web_search_premium"));
        if (!ok) {
            const path = try api.configPath(arena, ctx.env);
            return fail(ctx, .config, "mistralSearchTool in {s} must be either web_search or web_search_premium", .{path});
        }
        tool = v.string;
    }
    const count: usize = @max(1, @min(opts.num_results, 20));
    const k = switch (try credential(ctx, arena, config, "Mistral", "mistralApiKey", "MISTRAL_API_KEY")) {
        .failed => |o| return o,
        .value => |v| v orelse {
            const path = try api.configPath(arena, ctx.env);
            return fail(ctx, .credential, "Mistral API key not found. Either:\n  1. Create {s} with {{ \"mistralApiKey\": \"your-key\" }}\n  2. Set MISTRAL_API_KEY environment variable\nGet a key at https://console.mistral.ai/api-keys", .{path});
        },
    };

    // buildSearchPrompt 105-123.
    const domains = try splitDomains(arena, opts.domains);
    var lines: std.ArrayList(u8) = .empty;
    if (recencyLabel(opts.recency)) |l| try lines.print(arena, "Prefer sources from the {s}.", .{l});
    if (opts.num_results > 0) {
        if (lines.items.len != 0) try lines.append(arena, ' ');
        try lines.print(arena, "Prefer up to {d} distinct sources.", .{count});
    }
    const groups = [_]struct { lead: []const u8, items: []const []const u8 }{
        .{ .lead = "Only use sources from: ", .items = domains.allowed },
        .{ .lead = "Do not use sources from: ", .items = domains.blocked },
    };
    for (groups) |g| if (g.items.len != 0) {
        if (lines.items.len != 0) try lines.append(arena, ' ');
        try lines.appendSlice(arena, g.lead);
        for (g.items, 0..) |s, i| {
            if (i != 0) try lines.appendSlice(arena, ", ");
            try lines.appendSlice(arena, s);
        }
        try lines.append(arena, '.');
    };
    const prompt = if (lines.items.len != 0) try std.mem.concat(arena, u8, &.{ lines.items, "\n\n", query }) else query;

    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    const body = write: {
        w.writeAll("{\"inputs\":[{\"role\":\"user\",\"content\":") catch break :write null;
        api.writeJsonString(w, prompt) catch break :write null;
        w.writeAll("}],\"stream\":false,\"model\":") catch break :write null;
        api.writeJsonString(w, model) catch break :write null;
        w.writeAll(",\"tools\":[{\"type\":") catch break :write null;
        api.writeJsonString(w, tool) catch break :write null;
        w.writeAll("}]}") catch break :write null;
        break :write out.written();
    } orelse return error.OutOfMemory;

    const headers = [_]Header{
        .{ .name = "Authorization", .value = try bearer(arena, k) },
        .{ .name = "Content-Type", .value = "application/json" },
    };
    const url = config.baseFor("mistral", mistral_url);
    const sent = try send(ctx, arena, "Mistral API", null, .{ .url = url, .method = .post, .headers = &headers, .body = body, .max_redirects = 0, .max_body = 16 * 1024 * 1024, .timeout_ms = 60000 });
    const response = switch (sent) {
        .failed => |o| return o,
        .response => |r| r,
    };
    if (response.status < 200 or response.status >= 300) {
        const text = try errorBody(arena, response.body, k);
        return fail(ctx, statusKind(response.status), "Mistral API error {d}: {s}", .{ response.status, text });
    }
    const root = parseJson(arena, response.body) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => return fail(ctx, .invalid_response, "Mistral API returned invalid JSON: {s}", .{try v8JsonError(arena, response.body)}),
    };
    if (root != .object) return fail(ctx, .invalid_response, "Mistral API returned invalid response: expected an object envelope", .{});
    const outputs = api.objectField(root, "outputs") orelse
        return fail(ctx, .invalid_response, "Mistral API returned invalid response: outputs must be an array", .{});
    if (outputs != .array) return fail(ctx, .invalid_response, "Mistral API returned invalid response: outputs must be an array", .{});

    var answer: std.ArrayList(u8) = .empty;
    var results: std.ArrayList(Item) = .empty;
    for (outputs.array.items) |entry| {
        if (entry != .object) continue;
        if (!std.mem.eql(u8, api.stringField(entry, "type"), "message.output")) continue;
        const content = api.objectField(entry, "content") orelse continue;
        switch (content) {
            .string => |s| try appendPart(arena, &answer, s),
            .array => |parts| for (parts.items) |part| {
                if (part != .object) continue;
                const ptype = api.stringField(part, "type");
                if (std.mem.eql(u8, ptype, "text")) {
                    try appendPart(arena, &answer, api.stringField(part, "text"));
                    continue;
                }
                if (!std.mem.eql(u8, ptype, "tool_reference") or results.items.len >= count) continue;
                const link = std.mem.trim(u8, api.stringField(part, "url"), " \t\r\n");
                if (!std.mem.startsWith(u8, link, "http://") and !std.mem.startsWith(u8, link, "https://")) continue;
                if (hostOf(link).len == 0) continue;
                if (!domainAllowed(link, domains) or hasUrl(results.items, link)) continue;
                const title = std.mem.trim(u8, api.stringField(part, "title"), " \t\r\n");
                try results.append(arena, .{ .url = link, .title = if (title.len != 0) title else link, .snippet = api.stringField(part, "description") });
            },
            else => {},
        }
    }
    if (answer.items.len == 0 and results.items.len == 0)
        return fail(ctx, .invalid_response, "Mistral API returned invalid response: no answer or sources", .{});
    return finish(ctx, "mistral", answer.items, results.items);
}

fn appendPart(arena: Allocator, answer: *std.ArrayList(u8), text: []const u8) Allocator.Error!void {
    const t = std.mem.trim(u8, text, " \t\r\n");
    if (t.len == 0) return;
    if (answer.items.len != 0) try answer.append(arena, '\n');
    try answer.appendSlice(arena, t);
}

// ---------------------------------------------------------------- gemini
// API leg only (`searchWithGeminiApi`, gemini-api.ts). PENDING, required:
// ADC leg, Gemini Web cookie leg, grounding-api-redirect HEAD resolution
// (needs root's shared HEAD seam). Redirect URLs are kept unresolved here,
// which is the pin's own fallback when resolution fails — not completion.

const gemini_default_host = "https://generativelanguage.googleapis.com";

fn normalizeBase(v: ?[]const u8) ?[]const u8 {
    const t = std.mem.trimEnd(u8, std.mem.trim(u8, v orelse return null, " \t\r\n"), "/");
    return if (t.len == 0) null else t;
}

fn gemini(ctx: *const plugin.Ctx, config: *const api.Config, arena: Allocator, query: []const u8) !api.Outcome {
    // Env reads are borrowed until the next lookup (plugin.Env, Windows
    // scratch buffer): the host outlives later key lookups, so it is owned.
    const host = normalizeBase(try ctx.env.getOwned(arena, "GOOGLE_GEMINI_BASE_URL")) orelse
        normalizeBase(settingString(config, "geminiBaseUrl")) orelse
        config.baseFor("gemini", gemini_default_host);
    const gateway = std.mem.indexOf(u8, host, "gateway.ai.cloudflare.com") != null;
    // gemini-adc.ts isGeminiAdcAvailable via the existing PDF ADC module;
    // ADC skips the API key (gemini-search.ts 836).
    const selected = try geminiAdc(ctx, arena, config);
    const k = if (selected != null) null else switch (try credential(ctx, arena, config, "Gemini", "geminiApiKey", "GEMINI_API_KEY")) {
        .failed => |o| return o,
        .value => |v| v,
    };
    const gateway_configured = gateway and cred_src.has(settingString(config, "cloudflareApiKey"), try ctx.env.getOwned(arena, "CLOUDFLARE_API_KEY"));
    if (k == null and !gateway_configured and selected == null) return geminiUnavailable(ctx, arena);

    var cf: ?[]const u8 = null;
    if (gateway) cf = switch (try credential(ctx, arena, config, "Cloudflare", "cloudflareApiKey", "CLOUDFLARE_API_KEY")) {
        .failed => |o| return o,
        .value => |v| v,
    };

    var model: []const u8 = "gemini-3.6-flash";
    if (settingString(config, "searchModel")) |m| {
        const t = std.mem.trim(u8, m, " \t\r\n");
        if (t.len != 0) model = t;
    }
    // getAdcAccessToken: CredentialResolutionError (credential rejection) is
    // rethrown unwrapped by searchWithGemini 303; other errors are wrapped.
    const token: ?[]const u8 = if (selected) |s| switch (try adc.accessToken(ctx, arena, s, pdf_http.now() + 120000)) {
        .ok => |v| v,
        .failed => |m| return if (ctx.canceled() or std.mem.eql(u8, m, "Aborted"))
            aborted(ctx)
        else if (std.mem.indexOf(u8, m, "credential resolution failed") != null)
            fail(ctx, .credential, "{s}", .{m})
        else
            fail(ctx, .unknown, "Gemini search failed:\n  - Gemini API: {s}", .{m}),
    } else null;
    const versioned = if (selected) |s| try adc.apiBase(arena, s) else try std.fmt.allocPrint(arena, "{s}/v1beta", .{host});
    const url = try std.fmt.allocPrint(arena, "{s}/models/{s}:generateContent", .{ versioned, model });

    var headers: std.ArrayList(Header) = .empty;
    try headers.append(arena, .{ .name = "Content-Type", .value = "application/json" });
    if (token) |t| {
        try headers.append(arena, .{ .name = "Authorization", .value = try bearer(arena, t) });
    } else if (!gateway) {
        if (k) |key_value| try headers.append(arena, .{ .name = "x-goog-api-key", .value = key_value });
    } else if (cf) |c| try headers.append(arena, .{ .name = "cf-aig-authorization", .value = try bearer(arena, c) });

    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    const body = write: {
        w.writeAll("{\"contents\":[{\"role\":\"user\",\"parts\":[{\"text\":") catch break :write null;
        api.writeJsonString(w, query) catch break :write null;
        w.writeAll("}]}],\"tools\":[{\"google_search\":{}}]}") catch break :write null;
        break :write out.written();
    } orelse return error.OutOfMemory;

    const sent = try send(ctx, arena, "Gemini API", null, .{ .url = url, .method = .post, .headers = headers.items, .body = body, .max_redirects = 0, .max_body = 16 * 1024 * 1024, .timeout_ms = 120000 });
    const response = switch (sent) {
        .failed => |o| return switch (o) {
            .failed => |f| if (f.kind == .aborted) o else try fail(ctx, f.kind, "Gemini search failed:\n  - Gemini API: {s}", .{f.message}),
            else => o,
        },
        .response => |r| r,
    };
    if (response.status < 200 or response.status >= 300) {
        var text = try errorBody(arena, response.body, k orelse "");
        if (cf) |c| text = try errorBody(arena, text, c);
        if (token) |t| text = try errorBody(arena, text, t);
        return fail(ctx, statusKind(response.status), "Gemini search failed:\n  - Gemini API: Gemini API error {d}: {s}", .{ response.status, text });
    }
    const root = parseJson(arena, response.body) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // Uncaught res.json() SyntaxError: "... is not valid JSON" matches no
        // classifyProviderError regex, so the kind is unknown.
        error.Invalid => return fail(ctx, .unknown, "Gemini search failed:\n  - Gemini API: {s}", .{try v8JsonError(arena, response.body)}),
    };
    const candidates = api.arrayField(root, "candidates");
    var answer: std.ArrayList(u8) = .empty;
    var results: std.ArrayList(Item) = .empty;
    if (candidates.len != 0) {
        const first = candidates[0];
        if (api.objectField(first, "content")) |content| for (api.arrayField(content, "parts")) |p| {
            const t = api.stringField(p, "text");
            if (t.len == 0) continue;
            if (answer.items.len != 0) try answer.append(arena, '\n');
            try answer.appendSlice(arena, t);
        };
        if (api.objectField(first, "groundingMetadata")) |meta| for (api.arrayField(meta, "groundingChunks")) |chunk| {
            const web = api.objectField(chunk, "web") orelse continue;
            if (web != .object) continue;
            // PENDING: grounding-api-redirect HEAD resolution (958-962).
            const link = api.stringField(web, "uri");
            if (link.len == 0) continue;
            try results.append(arena, .{ .title = api.stringField(web, "title"), .url = link, .snippet = "" });
        };
    }
    if (answer.items.len == 0 and results.items.len == 0) return geminiUnavailable(ctx, arena);
    return finish(ctx, "gemini", answer.items, results.items);
}

/// The existing PDF config type filled from the same web-search.json
/// settings, so `adc.select` applies gemini-adc.ts guards unchanged.
fn geminiAdc(ctx: *const plugin.Ctx, arena: Allocator, config: *const api.Config) Allocator.Error!?adc.Selected {
    const pc: pdf_config.Config = .{
        .gemini_key = settingString(config, "geminiApiKey"),
        .gemini_base_url = settingString(config, "geminiBaseUrl"),
        .cloudflare_key = settingString(config, "cloudflareApiKey"),
        .gemini_auth = settingString(config, "geminiAuth"),
        .gemini_project = settingString(config, "geminiProject"),
        .gemini_location = settingString(config, "geminiLocation"),
    };
    // hasExplicitApiBase (adc.ts 290-295): env or setting, trimmed non-empty.
    const explicit = cred_src.trim((try ctx.env.getOwned(arena, "GOOGLE_GEMINI_BASE_URL")) orelse "").len != 0 or
        cred_src.trim(pc.gemini_base_url orelse "").len != 0;
    const key_source = cred_src.has(pc.gemini_key, try ctx.env.getOwned(arena, "GEMINI_API_KEY"));
    return adc.select(ctx, arena, pc, explicit, key_source);
}

/// `isGeminiApiAvailable` (gemini-api.ts 204-206): ADC available, a Gemini
/// key source, or a configured Cloudflare gateway (gateway host + CF source).
/// Bounded first slice; the broader `available(...)` API is root's.
pub fn geminiApiAvailable(ctx: *const plugin.Ctx, config: *const api.Config) Allocator.Error!bool {
    var arena_state = std.heap.ArenaAllocator.init(ctx.alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    if (try geminiAdc(ctx, arena, config) != null) return true;
    if (cred_src.has(settingString(config, "geminiApiKey"), try ctx.env.getOwned(arena, "GEMINI_API_KEY"))) return true;
    const host = normalizeBase(try ctx.env.getOwned(arena, "GOOGLE_GEMINI_BASE_URL")) orelse
        normalizeBase(settingString(config, "geminiBaseUrl")) orelse
        config.baseFor("gemini", gemini_default_host);
    if (std.mem.indexOf(u8, host, "gateway.ai.cloudflare.com") == null) return false;
    return cred_src.has(settingString(config, "cloudflareApiKey"), try ctx.env.getOwned(arena, "CLOUDFLARE_API_KEY"));
}

fn geminiUnavailable(ctx: *const plugin.Ctx, arena: Allocator) Allocator.Error!api.Outcome {
    const path = try api.configPath(arena, ctx.env);
    return fail(ctx, .unknown, "Gemini search unavailable. Either:\n  1. Configure geminiApiKey in {s} or set GEMINI_API_KEY\n  2. Set GOOGLE_GEMINI_BASE_URL + CLOUDFLARE_API_KEY for Cloudflare AI Gateway routing\n  3. Set geminiAuth to \"adc\" in web-search.json with a Google Cloud ADC + project/location\n  4. Sign into gemini.google.com in a supported Chromium-based browser", .{path});
}

// ---------------------------------------------------------------- xai

const xai_url = "https://api.x.ai/v1/responses";
const xai_models = [_][]const u8{ "grok-4.5", "grok-4.3", "grok-build-0.1" };

const XaiCred = struct { model: []const u8, key: []const u8, headers: []const Header = &.{} };

fn resolveXai(ctx: *const plugin.Ctx, arena: Allocator) !?XaiCred {
    if (ctx.models) |access| {
        for (xai_models) |id| {
            const model = access.find("xai", id) orelse continue;
            const auth = try access.getApiKeyAndHeaders(arena, model);
            if (!auth.ok) continue;
            const k = auth.api_key orelse continue;
            if (k.len == 0) continue;
            return .{ .model = model.id, .key = k, .headers = auth.headers };
        }
    }
    if (ctx.env.get("XAI_API_KEY")) |k| {
        const t = std.mem.trim(u8, k, " \t\r\n");
        if (t.len != 0) return .{ .model = xai_models[0], .key = t };
    }
    return null;
}

fn xai(ctx: *const plugin.Ctx, config: *const api.Config, arena: Allocator, query: []const u8, opts: api.Options) !api.Outcome {
    const cred = try resolveXai(ctx, arena) orelse {
        const path = try api.configPath(arena, ctx.env);
        return fail(ctx, .credential, "xAI search unavailable. Either:\n  1. Use /login to sign in with a SuperGrok or X Premium subscription\n  2. Create {s} with {{ \"xaiApiKey\": \"your-key\" }}\n  3. Set XAI_API_KEY environment variable", .{path});
    };
    var headers: std.ArrayList(Header) = .empty;
    for (cred.headers) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "authorization") or std.ascii.eqlIgnoreCase(h.name, "content-type")) continue;
        try headers.append(arena, h);
    }
    try headers.append(arena, .{ .name = "Authorization", .value = try bearer(arena, cred.key) });
    try headers.append(arena, .{ .name = "Content-Type", .value = "application/json" });

    const domains = try splitDomains(arena, opts.domains);
    const lead = [_][]const u8{ "Search the web and answer using only what the web results say.", "Cite your sources inline." };
    // xai-search.ts:208-209: `Math.min(Math.floor(numResults), 20)`.
    var prompt_opts = opts;
    prompt_opts.num_results = @min(opts.num_results, 20);
    const instr = try instructions(arena, &lead, prompt_opts, domains);
    const input = try std.mem.concat(arena, u8, &.{ instr, "\n\n", query });
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    const body = write: {
        w.writeAll("{\"model\":") catch break :write null;
        api.writeJsonString(w, cred.model) catch break :write null;
        w.writeAll(",\"input\":") catch break :write null;
        api.writeJsonString(w, input) catch break :write null;
        // xai-search.ts:178-182, 353-357: filters live in the prompt only;
        // tools entries carry only `type`.
        w.writeAll(",\"tools\":[{\"type\":\"web_search\"}]}") catch break :write null;
        break :write out.written();
    } orelse return error.OutOfMemory;

    const url = config.baseFor("xai", xai_url);
    const sent = try send(ctx, arena, "xAI API", null, .{ .url = url, .method = .post, .headers = headers.items, .body = body, .max_redirects = 0, .max_body = 16 * 1024 * 1024, .timeout_ms = 60000 });
    const response = switch (sent) {
        .failed => |o| return o,
        .response => |r| r,
    };
    if (response.status < 200 or response.status >= 300) {
        const text = try errorBody(arena, response.body, cred.key);
        var kind = statusKind(response.status);
        if (response.status == 403 and containsIgnoreCase(response.body, "spending limit")) kind = .quota;
        return fail(ctx, kind, "xAI API error {d}: {s}", .{ response.status, text });
    }
    const root = parseJson(arena, response.body) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => return fail(ctx, .invalid_response, "xAI API returned invalid JSON", .{}),
    };
    const cap = @min(opts.num_results, 20);
    var answer: std.ArrayList(u8) = .empty;
    var results: std.ArrayList(Item) = .empty;
    const output = api.arrayField(root, "output");
    for (output) |it| {
        if (!std.mem.eql(u8, api.stringField(it, "type"), "message")) continue;
        for (api.arrayField(it, "content")) |part| {
            const text = api.stringField(part, "text");
            if (text.len != 0) {
                if (answer.items.len != 0) try answer.append(arena, '\n');
                try answer.appendSlice(arena, text);
            }
            for (api.arrayField(part, "annotations")) |ann| {
                const link = api.stringField(ann, "url");
                if (link.len == 0 or hasUrl(results.items, link)) continue;
                const title = api.stringField(ann, "title");
                try results.append(arena, .{ .url = link, .title = if (title.len != 0) title else link, .snippet = "" });
            }
        }
    }
    for (output) |it| {
        const kind = api.stringField(it, "type");
        if (!std.mem.eql(u8, kind, "web_search_call") and !std.mem.eql(u8, kind, "x_search_call")) continue;
        const lists = [_][]const Value{ if (api.objectField(it, "action")) |a| api.arrayField(a, "sources") else &.{}, api.arrayField(it, "sources") };
        for (lists) |list| for (list) |src| {
            const link = api.firstOf(src, &.{ "url", "source_website_url" });
            if (link.len == 0 or hasUrl(results.items, link)) continue;
            const title = api.firstOf(src, &.{ "title", "caption" });
            try results.append(arena, .{ .url = link, .title = if (title.len != 0) title else link, .snippet = "" });
        };
    }
    for (api.arrayField(root, "citations")) |c| {
        var link: []const u8 = "";
        var title: []const u8 = "";
        switch (c) {
            .string => |s| link = s,
            .object => {
                link = api.firstOf(c, &.{ "url", "source_website_url" });
                title = api.firstOf(c, &.{ "title", "caption" });
            },
            else => continue,
        }
        if (link.len == 0 or hasUrl(results.items, link)) continue;
        try results.append(arena, .{ .url = link, .title = if (title.len != 0) title else link, .snippet = "" });
    }
    const final_answer = std.mem.trim(u8, answer.items, " \t\r\n");
    if (final_answer.len == 0 and results.items.len == 0) return fail(ctx, .invalid_response, "xAI web_search returned no answer or sources", .{});
    return finish(ctx, "xai", final_answer, results.items[0..@min(cap, results.items.len)]);
}
