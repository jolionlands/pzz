//! P23 search provider batch; root owns the dispatcher.
//! Ported: `duckduckgo` (duckduckgo.ts) and `parallel-mcp` (parallel-mcp.ts),
//! pinned to pi-web-access 0.33.0; then `parallel` (parallel.ts), `tinyfish`
//! (tinyfish.ts) and `serpdive` (serpdive.ts); last `brightdata`
//! (brightdata.ts) and `baizhi` (baizhi.ts), plus `available` for all seven.
//!
//! Every outcome string is owned by `ctx.alloc`; request/parse scratch lives
//! in an arena freed before return.
const std = @import("std");
const plugin = @import("../plugin.zig");
const api = @import("web_access_search.zig");
const url_mod = @import("../../whatwg_url.zig");
const credential = @import("web_access_credential.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub fn handles(id: []const u8) bool {
    const ids = [_][]const u8{ "parallel", "parallel-mcp", "tinyfish", "duckduckgo", "serpdive", "brightdata", "baizhi" };
    for (ids) |name| if (std.mem.eql(u8, name, id)) return true;
    return false;
}

/// Provider availability (pi-web-access 0.33.0 `is*Available`). Pure predicate:
/// never runs `!cmd`, never touches the network, never fails.
pub fn available(ctx: *const plugin.Ctx, config: *const api.Config, id: []const u8) anyerror!bool {
    const env = ctx.env;
    if (std.mem.eql(u8, id, "duckduckgo") or std.mem.eql(u8, id, "parallel-mcp")) return true;
    if (std.mem.eql(u8, id, "parallel")) {
        // parallel.ts hasConfiguredApiKey.
        const cfg = std.mem.trim(u8, settingString(config, "parallelApiKey") orelse "", ws_chars);
        if (std.mem.startsWith(u8, cfg, "$") or std.mem.startsWith(u8, cfg, "!")) return credential.has(cfg, env.get("PARALLEL_API_KEY"));
        if (parallelKey(env) != null) return true;
        return validParallel(if (cfg.len != 0) cfg else null) != null;
    }
    const sourced = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "tinyfish", "tinyfishApiKey", "TINYFISH_API_KEY" },
        .{ "serpdive", "serpdiveApiKey", "SERPDIVE_API_KEY" },
        .{ "baizhi", "baizhiApiKey", "BAIZHI_API_KEY" },
    };
    for (sourced) |entry| {
        if (std.mem.eql(u8, id, entry[0])) return credential.has(settingString(config, entry[1]), env.get(entry[2]));
    }
    if (std.mem.eql(u8, id, "brightdata")) {
        // brightdata.ts isBrightDataAvailable: a valid zone AND a credential source.
        const setting = zoneSetting(env.get("BRIGHTDATA_SERP_ZONE"), config) orelse return false;
        if (!validZone(setting.raw)) return false;
        return credential.has(settingString(config, "brightdataApiKey"), env.get("BRIGHTDATA_API_KEY"));
    }
    return false;
}

pub fn search(ctx: *const plugin.Ctx, config: *const api.Config, id: []const u8, query: []const u8, opts: api.Options) anyerror!api.Outcome {
    if (std.mem.eql(u8, id, "duckduckgo")) return duckduckgo(ctx, config, query, opts);
    if (std.mem.eql(u8, id, "parallel-mcp")) return parallelMcp(ctx, config, query, opts);
    if (std.mem.eql(u8, id, "parallel")) return parallel(ctx, config, query, opts);
    if (std.mem.eql(u8, id, "tinyfish")) return tinyfish(ctx, config, query, opts);
    if (std.mem.eql(u8, id, "serpdive")) return serpdive(ctx, config, query, opts);
    if (std.mem.eql(u8, id, "brightdata")) return brightdata(ctx, config, query, opts);
    if (std.mem.eql(u8, id, "baizhi")) return baizhi(ctx, config, query, opts);
    return .{ .failed = .{ .kind = .unsupported, .message = try std.fmt.allocPrint(ctx.alloc, "{s} search failed (unsupported): the package backend is not ported.", .{api.label(id)}) } };
}

// ---------------------------------------------------------------- shared

/// An owned failure; `message` carries no `<label> search failed` prefix.
fn fail(alloc: Allocator, kind: api.Failure.Kind, message: []const u8) Allocator.Error!api.Outcome {
    return .{ .failed = .{ .kind = kind, .message = try alloc.dupe(u8, message) } };
}

/// `classifyProviderError` (gemini-search.ts:330-370), status first, then text.
pub fn classify(status: ?u16, message: []const u8) api.Failure.Kind {
    if (status) |s| switch (s) {
        401, 403 => return .auth,
        400, 422 => return .invalid_request,
        402, 429 => return .quota,
        408, 425 => return .transient,
        else => if (s >= 500) return .transient,
    };
    var buf: [512]u8 = undefined;
    const n = @min(message.len, buf.len);
    const lower = std.ascii.lowerString(buf[0..n], message[0..n]);
    const has = struct {
        fn f(text: []const u8, needles: []const []const u8) bool {
            for (needles) |needle| if (std.mem.indexOf(u8, text, needle) != null) return true;
            return false;
        }
    }.f;
    if (has(lower, &.{ "rate limit", "quota", "too many requests" })) return .quota;
    if (has(lower, &.{ "unauthorized", "forbidden", "permission denied" })) return .auth;
    if (has(lower, &.{ "bad request", "invalid request" })) return .invalid_request;
    if (has(lower, &.{ "invalid json", "no parseable response", "no parseable results", "invalid response", "returned empty response" })) return .invalid_response;
    if (has(lower, &.{ "temporar", "service unavailable", "server error" })) return .transient;
    if (has(lower, &.{ "fetch failed", "network", "econnreset", "econnrefused", "enotfound", "etimedout", "timed out", "socket" })) return .network;
    return .unknown;
}

/// First `n` bytes, backed off to a UTF-8 boundary (JS `slice` counts UTF-16
/// units; for ASCII bodies the two agree).
fn prefix(text: []const u8, n: usize) []const u8 {
    if (text.len <= n) return text;
    var end = n;
    while (end > 0 and (text[end] & 0xC0) == 0x80) end -= 1;
    return text[0..end];
}

/// A transport failure as an outcome: cancel/abort is `.aborted`, the rest
/// classified from the transport text (network by default).
fn transportFailure(ctx: *const plugin.Ctx, failure: plugin.Http.Failure, key: ?[]const u8, arena: Allocator) !api.Outcome {
    const alloc = ctx.alloc;
    const text = if (key) |k| try redact(arena, failure.message, k) else failure.message;
    if (failure.reason == .aborted or ctx.canceled()) return fail(alloc, .aborted, if (text.len != 0) text else "This operation was aborted");
    if (failure.reason == .timeout) return fail(alloc, .network, if (text.len != 0) text else "The operation timed out");
    const kind = classify(null, text);
    return fail(alloc, if (kind == .unknown) .network else kind, text);
}

/// `redactCredential` (credential-source.ts:80).
fn redact(arena: Allocator, text: []const u8, key: []const u8) ![]const u8 {
    if (key.len == 0) return text;
    return std.mem.replaceOwned(u8, arena, text, key, "[redacted]");
}

/// `normalizeDomain` (domain-filter-normalization.ts, parallel-mcp.ts:45-56).
pub fn normalizeDomain(arena: Allocator, raw: []const u8) !?[]const u8 {
    var input = std.mem.trim(u8, raw, " \t\r\n");
    if (input.len == 0) return null;
    if (input[0] == '-') input = std.mem.trim(u8, input[1..], " \t\r\n");
    if (input.len == 0) return null;
    const lowered = try std.ascii.allocLowerString(arena, input);
    const candidate = if (std.mem.indexOf(u8, lowered, "://") != null) lowered else try std.fmt.allocPrint(arena, "https://{s}", .{lowered});
    var host: []const u8 = undefined;
    if (url_mod.parse(arena, candidate)) |parsed| {
        host = parsed.hostname();
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidUrl => {
            const slash = std.mem.indexOfScalar(u8, lowered, '/') orelse lowered.len;
            const first = lowered[0..slash];
            host = first[0 .. std.mem.indexOfScalar(u8, first, ':') orelse first.len];
        },
    }
    host = std.mem.trim(u8, host, ".");
    return if (validDomain(host)) host else null;
}

/// `/^[a-z0-9][a-z0-9.-]*\.[a-z]{2,}$/i`
fn validDomain(host: []const u8) bool {
    if (host.len < 4 or !std.ascii.isAlphanumeric(host[0])) return false;
    for (host) |c| if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == '-')) return false;
    const dot = std.mem.lastIndexOfScalar(u8, host, '.') orelse return false;
    if (dot == 0 or host.len - dot - 1 < 2) return false;
    for (host[dot + 1 ..]) |c| if (!std.ascii.isAlphabetic(c)) return false;
    return true;
}

const Filters = struct {
    allowed: []const []const u8,
    blocked: []const []const u8,

    fn init(arena: Allocator, domains: []const []const u8) !Filters {
        var allowed: std.ArrayList([]const u8) = .empty;
        var blocked: std.ArrayList([]const u8) = .empty;
        for (domains) |raw| {
            const domain = (try normalizeDomain(arena, raw)) orelse continue;
            const target = if (std.mem.startsWith(u8, std.mem.trim(u8, raw, " \t\r\n"), "-")) &blocked else &allowed;
            for (target.items) |seen| {
                if (std.mem.eql(u8, seen, domain)) break;
            } else try target.append(arena, domain);
        }
        return .{ .allowed = allowed.items, .blocked = blocked.items };
    }

    /// False for an unparseable URL (parallel-mcp.ts filterResults).
    fn matches(self: Filters, arena: Allocator, raw_url: []const u8) !bool {
        if (self.allowed.len == 0 and self.blocked.len == 0) return true;
        const parsed = url_mod.parse(arena, raw_url) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidUrl => return false,
        };
        const host = try std.ascii.allocLowerString(arena, parsed.hostname());
        if (self.allowed.len > 0 and !anyMatch(host, self.allowed)) return false;
        return !anyMatch(host, self.blocked);
    }

    /// parallel-mcp.ts filterResults with a non-empty `domainFilter`: an
    /// unparseable URL is dropped even when no filter entry normalized.
    fn matchesStrict(self: Filters, arena: Allocator, raw_url: []const u8) !bool {
        _ = url_mod.parse(arena, raw_url) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidUrl => return false,
        };
        return self.matches(arena, raw_url);
    }

    fn anyMatch(host: []const u8, domains: []const []const u8) bool {
        for (domains) |d| {
            if (std.mem.eql(u8, host, d)) return true;
            if (host.len > d.len and std.mem.endsWith(u8, host, d) and host[host.len - d.len - 1] == '.') return true;
        }
        return false;
    }
};

/// Builds the owned outcome from borrowed rows; no partial arrays escape.
fn finish(alloc: Allocator, id: []const u8, answer: []const u8, rows: []const Row) Allocator.Error!api.Outcome {
    const results = try alloc.alloc(api.SearchResult, rows.len);
    var done: usize = 0;
    errdefer {
        for (results[0..done]) |r| r.deinit(alloc);
        alloc.free(results);
    }
    for (rows) |row| {
        const title = try alloc.dupe(u8, row.title);
        errdefer alloc.free(title);
        const link = try alloc.dupe(u8, row.url);
        errdefer alloc.free(link);
        const snippet = try alloc.dupe(u8, row.snippet);
        results[done] = .{ .title = title, .url = link, .snippet = snippet };
        done += 1;
    }
    const owned_answer = try alloc.dupe(u8, answer);
    return .{ .ok = .{ .provider = id, .answer = owned_answer, .results = results } };
}

const Row = struct { title: []const u8, url: []const u8, snippet: []const u8 };

fn httpOf(ctx: *const plugin.Ctx) ?*plugin.Http {
    return ctx.http;
}

// ---------------------------------------------------------------- duckduckgo

const ddg_search_url = "https://html.duckduckgo.com/html/";
const ddg_user_agent = "Mozilla/5.0 (compatible; pi-web-access/1.0; +https://github.com/nicobailon/pi-web-access)";

/// `URLSearchParams` serialization (application/x-www-form-urlencoded).
pub fn formEncode(arena: Allocator, input: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (input) |c| switch (c) {
        'A'...'Z', 'a'...'z', '0'...'9', '*', '-', '.', '_' => try out.append(arena, c),
        ' ' => try out.append(arena, '+'),
        else => try out.print(arena, "%{X:0>2}", .{c}),
    };
    return out.items;
}

/// `URLSearchParams` value decoding: `+` is a space, bad escapes stay literal.
fn formDecode(arena: Allocator, input: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < input.len) : (i += 1) {
        const c = input[i];
        if (c == '+') {
            try out.append(arena, ' ');
        } else if (c == '%' and i + 2 < input.len and isHex(input[i + 1]) and isHex(input[i + 2])) {
            try out.append(arena, std.fmt.parseInt(u8, input[i + 1 .. i + 3], 16) catch unreachable);
            i += 2;
        } else try out.append(arena, c);
    }
    return out.items;
}

fn isHex(c: u8) bool {
    return std.ascii.isHex(c);
}

/// `decodeResultUrl` (duckduckgo.ts:36-45): resolve against the search URL,
/// prefer the `uddg` redirect target, keep only http(s).
pub fn decodeResultUrl(arena: Allocator, href: []const u8) !?[]u8 {
    const resolved: []const u8 = if (std.mem.startsWith(u8, href, "//"))
        try std.fmt.allocPrint(arena, "https:{s}", .{href})
    else if (std.mem.startsWith(u8, href, "/"))
        try std.fmt.allocPrint(arena, "https://html.duckduckgo.com{s}", .{href})
    else if (hasScheme(href))
        href
    else if (std.mem.startsWith(u8, href, "?"))
        try std.fmt.allocPrint(arena, "{s}{s}", .{ ddg_search_url, href })
    else
        try std.fmt.allocPrint(arena, "{s}{s}", .{ ddg_search_url, href });
    const link = url_mod.parse(arena, resolved) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidUrl => return null,
    };
    var destination: []const u8 = try link.hrefAlloc(arena);
    if (link.query) |q| {
        var pairs = std.mem.splitScalar(u8, q, '&');
        while (pairs.next()) |pair| {
            const eq = std.mem.indexOfScalar(u8, pair, '=') orelse pair.len;
            const name = try formDecode(arena, pair[0..eq]);
            if (!std.mem.eql(u8, name, "uddg")) continue;
            destination = try formDecode(arena, if (eq < pair.len) pair[eq + 1 ..] else "");
            break;
        }
    }
    const target = url_mod.parse(arena, destination) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidUrl => return null,
    };
    if (!std.mem.eql(u8, target.scheme, "http") and !std.mem.eql(u8, target.scheme, "https")) return null;
    return try target.hrefAlloc(arena);
}

fn hasScheme(text: []const u8) bool {
    if (text.len == 0 or !std.ascii.isAlphabetic(text[0])) return false;
    for (text[1..]) |c| {
        if (c == ':') return true;
        if (!(std.ascii.isAlphanumeric(c) or c == '+' or c == '-' or c == '.')) return false;
    }
    return false;
}

/// HTML character references: the named ones DuckDuckGo emits plus numeric.
pub fn decodeEntities(arena: Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '&') {
            if (std.mem.indexOfScalarPos(u8, text, i + 1, ';')) |semi| {
                if (semi - i <= 10) {
                    const name = text[i + 1 .. semi];
                    if (try entity(arena, &out, name)) {
                        i = semi + 1;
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

fn entity(arena: Allocator, out: *std.ArrayList(u8), name: []const u8) !bool {
    const named = [_]struct { []const u8, []const u8 }{
        .{ "amp", "&" },  .{ "lt", "<" },          .{ "gt", ">" },          .{ "quot", "\"" },
        .{ "apos", "'" }, .{ "nbsp", "\u{00A0}" }, .{ "#39", "'" },         .{ "hellip", "\u{2026}" },
        .{ "mdash", "\u{2014}" }, .{ "ndash", "\u{2013}" }, .{ "rsquo", "\u{2019}" }, .{ "lsquo", "\u{2018}" },
        .{ "rdquo", "\u{201D}" }, .{ "ldquo", "\u{201C}" },
    };
    for (named) |pair| {
        if (std.mem.eql(u8, name, pair[0])) {
            try out.appendSlice(arena, pair[1]);
            return true;
        }
    }
    if (name.len < 2 or name[0] != '#') return false;
    const hex = name[1] == 'x' or name[1] == 'X';
    const digits = if (hex) name[2..] else name[1..];
    if (digits.len == 0) return false;
    const code = std.fmt.parseInt(u21, digits, if (hex) 16 else 10) catch return false;
    var buf: [4]u8 = undefined;
    const valid = code != 0 and !(code >= 0xD800 and code <= 0xDFFF) and code <= 0x10FFFF;
    const len = std.unicode.utf8Encode(if (valid) code else 0xFFFD, &buf) catch unreachable;
    try out.appendSlice(arena, buf[0..len]);
    return true;
}

/// JS `String.prototype.trim` whitespace for the bytes DuckDuckGo produces:
/// ASCII space/controls and U+00A0.
fn jsTrim(text: []const u8) []const u8 {
    var start: usize = 0;
    var end: usize = text.len;
    while (true) {
        if (start < end and isSpace(text[start])) {
            start += 1;
        } else if (end - start >= 2 and text[start] == 0xC2 and text[start + 1] == 0xA0) {
            start += 2;
        } else break;
    }
    while (true) {
        if (end > start and isSpace(text[end - 1])) {
            end -= 1;
        } else if (end - start >= 2 and text[end - 2] == 0xC2 and text[end - 1] == 0xA0) {
            end -= 2;
        } else break;
    }
    return text[start..end];
}

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0B or c == 0x0C;
}

/// One start tag found by the scanner.
const Tag = struct {
    name: []const u8,
    attrs: []const u8,
    /// Offset of `<`.
    start: usize,
    /// Offset just past `>`.
    end: usize,
};

/// The next start tag at or after `pos`; comments and end tags are skipped.
fn nextTag(html: []const u8, pos: usize) ?Tag {
    var i = pos;
    while (std.mem.indexOfScalarPos(u8, html, i, '<')) |lt| {
        if (std.mem.startsWith(u8, html[lt..], "<!--")) {
            const close = std.mem.indexOfPos(u8, html, lt + 4, "-->") orelse return null;
            i = close + 3;
            continue;
        }
        var j = lt + 1;
        if (j >= html.len or !std.ascii.isAlphabetic(html[j])) {
            i = lt + 1;
            continue;
        }
        while (j < html.len and (std.ascii.isAlphanumeric(html[j]) or html[j] == '-')) j += 1;
        const name = html[lt + 1 .. j];
        // Find `>` outside quotes.
        var quote: u8 = 0;
        var k = j;
        while (k < html.len) : (k += 1) {
            const c = html[k];
            if (quote != 0) {
                if (c == quote) quote = 0;
            } else if (c == '"' or c == '\'') {
                quote = c;
            } else if (c == '>') break;
        }
        if (k >= html.len) return null;
        return .{ .name = name, .attrs = html[j..k], .start = lt, .end = k + 1 };
    }
    return null;
}

/// The raw value of attribute `want` (case-insensitive name), undecoded.
fn attr(attrs: []const u8, want: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < attrs.len) {
        while (i < attrs.len and (isSpace(attrs[i]) or attrs[i] == '/')) i += 1;
        const name_start = i;
        while (i < attrs.len and !isSpace(attrs[i]) and attrs[i] != '=' and attrs[i] != '/') i += 1;
        const name = attrs[name_start..i];
        if (name.len == 0) {
            i += 1;
            continue;
        }
        while (i < attrs.len and isSpace(attrs[i])) i += 1;
        var value: []const u8 = "";
        if (i < attrs.len and attrs[i] == '=') {
            i += 1;
            while (i < attrs.len and isSpace(attrs[i])) i += 1;
            if (i < attrs.len and (attrs[i] == '"' or attrs[i] == '\'')) {
                const q = attrs[i];
                const close = std.mem.indexOfScalarPos(u8, attrs, i + 1, q) orelse attrs.len;
                value = attrs[i + 1 .. close];
                i = @min(close + 1, attrs.len);
            } else {
                const s = i;
                while (i < attrs.len and !isSpace(attrs[i])) i += 1;
                value = attrs[s..i];
            }
        }
        if (std.ascii.eqlIgnoreCase(name, want)) return value;
    }
    return null;
}

fn hasClass(tag: Tag, class: []const u8) bool {
    const value = attr(tag.attrs, "class") orelse return false;
    var tokens = std.mem.tokenizeAny(u8, value, " \t\r\n\x0c");
    while (tokens.next()) |token| if (std.mem.eql(u8, token, class)) return true;
    return false;
}

const void_tags = [_][]const u8{ "area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "param", "source", "track", "wbr" };

fn isVoid(name: []const u8) bool {
    for (void_tags) |v| if (std.ascii.eqlIgnoreCase(v, name)) return true;
    return false;
}

/// Offset of the end tag closing `tag`, honoring same-name nesting; the
/// document end when it is never closed.
fn closeOf(html: []const u8, tag: Tag) usize {
    if (isVoid(tag.name) or (tag.attrs.len > 0 and tag.attrs[tag.attrs.len - 1] == '/')) return tag.end;
    var depth: usize = 1;
    var i = tag.end;
    while (std.mem.indexOfScalarPos(u8, html, i, '<')) |lt| {
        if (lt + 1 < html.len and html[lt + 1] == '/') {
            const s = lt + 2;
            if (s + tag.name.len <= html.len and std.ascii.eqlIgnoreCase(html[s .. s + tag.name.len], tag.name) and
                (s + tag.name.len == html.len or !std.ascii.isAlphanumeric(html[s + tag.name.len])))
            {
                depth -= 1;
                if (depth == 0) return lt;
            }
            i = lt + 2;
            continue;
        }
        if (nextTag(html, lt)) |inner| {
            if (inner.start == lt and std.ascii.eqlIgnoreCase(inner.name, tag.name) and !(inner.attrs.len > 0 and inner.attrs[inner.attrs.len - 1] == '/')) depth += 1;
            i = if (inner.start == lt) inner.end else lt + 1;
        } else return html.len;
    }
    return html.len;
}

/// `textContent` of `html[from..to]`: tags dropped, script/style kept as
/// text like the DOM does, character references decoded.
fn textContent(arena: Allocator, inner: []const u8) ![]u8 {
    var raw: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < inner.len) {
        if (inner[i] == '<') {
            if (std.mem.startsWith(u8, inner[i..], "<!--")) {
                i = if (std.mem.indexOfPos(u8, inner, i + 4, "-->")) |c| c + 3 else inner.len;
                continue;
            }
            if (i + 1 < inner.len and (std.ascii.isAlphabetic(inner[i + 1]) or inner[i + 1] == '/')) {
                i = if (std.mem.indexOfScalarPos(u8, inner, i, '>')) |c| c + 1 else inner.len;
                continue;
            }
        }
        try raw.append(arena, inner[i]);
        i += 1;
    }
    return decodeEntities(arena, raw.items);
}

/// The first descendant start tag with `class` inside `html[from..to]`.
fn findClass(html: []const u8, from: usize, to: usize, class: []const u8) ?Tag {
    var pos = from;
    while (nextTag(html[0..to], pos)) |tag| {
        if (hasClass(tag, class)) return tag;
        pos = tag.end;
    }
    return null;
}

const Parsed = struct { rows: []const Row, parseable: usize };

/// The `.result` walk of duckduckgo.ts:76-91 over the raw HTML.
pub fn parseDuckDuckGo(arena: Allocator, html: []const u8, domains: []const []const u8, limit: usize) !Parsed {
    const filters = try Filters.init(arena, domains);
    var rows: std.ArrayList(Row) = .empty;
    var parseable: usize = 0;
    var pos: usize = 0;
    while (nextTag(html, pos)) |container| {
        pos = container.end;
        if (!hasClass(container, "result")) continue;
        const stop = closeOf(html, container);
        if (hasClass(container, "result--ad")) continue;
        var title: []const u8 = "";
        var href: []const u8 = "";
        if (findClass(html, container.end, stop, "result__a")) |anchor| {
            title = jsTrim(try textContent(arena, html[anchor.end..@min(closeOf(html, anchor), stop)]));
            href = jsTrim(try decodeEntities(arena, attr(anchor.attrs, "href") orelse ""));
        }
        const result_url = if (href.len != 0) try decodeResultUrl(arena, href) else null;
        if (title.len == 0 or result_url == null) continue;
        parseable += 1;
        if (!try filters.matches(arena, result_url.?)) continue;
        var snippet: []const u8 = "";
        if (findClass(html, container.end, stop, "result__snippet")) |tag| {
            snippet = jsTrim(try textContent(arena, html[tag.end..@min(closeOf(html, tag), stop)]));
        }
        try rows.append(arena, .{ .title = title, .url = result_url.?, .snippet = snippet });
        if (rows.items.len >= limit) break;
    }
    return .{ .rows = rows.items, .parseable = parseable };
}

fn duckduckgo(ctx: *const plugin.Ctx, config: *const api.Config, query: []const u8, opts: api.Options) !api.Outcome {
    const alloc = ctx.alloc;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    if (ctx.canceled()) return fail(alloc, .aborted, "This operation was aborted");
    const http = httpOf(ctx) orelse return fail(alloc, .network, "the run has no HTTP transport");
    const url = try std.fmt.allocPrint(arena, "{s}?q={s}", .{ config.baseFor("duckduckgo", ddg_search_url), try formEncode(arena, query) });
    const headers = [_]plugin.Http.Header{
        .{ .name = "Accept", .value = "text/html" },
        .{ .name = "User-Agent", .value = ddg_user_agent },
    };
    const reply = try http.fetch(alloc, .{
        .url = url,
        .headers = &headers,
        .method = .get,
        .max_redirects = 5,
        .max_body = 4 * 1024 * 1024,
        .timeout_ms = 30_000,
    }, ctx.cancel);
    defer reply.deinit(alloc);
    const response = switch (reply) {
        .failed => |failure| return transportFailure(ctx, failure, null, arena),
        .response => |ok| ok,
    };
    if (response.status < 200 or response.status > 299) {
        const message = try std.fmt.allocPrint(arena, "DuckDuckGo search error {d}: {s}", .{ response.status, prefix(response.body, 300) });
        return fail(alloc, classify(response.status, message), message);
    }
    const parsed = try parseDuckDuckGo(arena, response.body, opts.domains, @max(1, @min(opts.num_results, 20)));
    if (parsed.parseable == 0) return fail(alloc, .invalid_response, "DuckDuckGo returned no parseable results (invalid response)");
    var answer: std.ArrayList(u8) = .empty;
    for (parsed.rows, 0..) |row, i| {
        if (i != 0) try answer.appendSlice(arena, "\n\n");
        if (row.snippet.len != 0) try answer.print(arena, "{s}\n", .{row.snippet});
        try answer.print(arena, "Source: {s} ({s})", .{ row.title, row.url });
    }
    return finish(alloc, "duckduckgo", answer.items, parsed.rows);
}

// ---------------------------------------------------------------- parallel-mcp

const mcp_url = "https://search.parallel.ai/mcp";

const placeholder_keys = [_][]const u8{
    "replace_with_your_parallel_api_key", "parallel_api_key", "your-key",     "your-key-here",
    "your-api-key-here",                  "dummy",            "placeholder",  "changeme",
    "insert-your-key",                    "insert-your-key-here", "api-key",  "xxx",
};

/// `resolveParallelApiKey` env path (parallel.ts:77-104): trimmed, and null
/// when shorter than 8 bytes or a known placeholder. Config-file keys are the
/// root's to wire; this batch reads the environment only.
pub fn parallelKey(env: plugin.Env) ?[]const u8 {
    const raw = env.get("PARALLEL_API_KEY") orelse return null;
    const key = std.mem.trim(u8, raw, " \t\r\n");
    if (key.len < 8) return null;
    for (placeholder_keys) |p| if (std.ascii.eqlIgnoreCase(key, p)) return null;
    return key;
}

/// `buildSearchQuery` (parallel-mcp.ts:79-90).
pub fn mcpSearchQuery(arena: Allocator, query: []const u8, opts: api.Options) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, query);
    for (opts.domains) |raw| {
        const domain = (try normalizeDomain(arena, raw)) orelse continue;
        const minus = std.mem.startsWith(u8, std.mem.trim(u8, raw, " \t\r\n"), "-");
        try out.print(arena, " {s}site:{s}", .{ if (minus) "-" else "", domain });
    }
    const recency: ?[]const u8 = switch (opts.recency) {
        .none => null,
        .day => "past 24 hours",
        .week => "past week",
        .month => "past month",
        .year => "past year",
    };
    if (recency) |label| try out.print(arena, " {s}", .{label});
    return out.items;
}

fn mcpBody(arena: Allocator, query: []const u8, search_query: []const u8) ![]u8 {
    var body: std.Io.Writer.Allocating = .init(arena);
    const w = &body.writer;
    w.writeAll("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"web_search\",\"arguments\":{\"objective\":") catch return error.OutOfMemory;
    api.writeJsonString(w, query) catch return error.OutOfMemory;
    w.writeAll(",\"search_queries\":[") catch return error.OutOfMemory;
    api.writeJsonString(w, search_query) catch return error.OutOfMemory;
    w.writeAll("]}}}") catch return error.OutOfMemory;
    return body.written();
}

/// What `callParallelMcp` resolved to: a JSON payload, a raw text payload,
/// or an error message (already redacted).
const McpPayload = union(enum) {
    json: Value,
    text: []const u8,
    failed: []const u8,
};

fn parseJson(arena: Allocator, text: []const u8) !?Value {
    return std.json.parseFromSliceLeaky(Value, arena, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
}

/// JS truthiness for the JSON-RPC `result`/`error` members.
fn truthy(value: ?Value) bool {
    const v = value orelse return false;
    return switch (v) {
        .null => false,
        .bool => |b| b,
        .integer => |i| i != 0,
        .float => |f| f != 0 and !std.math.isNan(f),
        .number_string => |s| s.len != 0,
        .string => |s| s.len != 0,
        .array, .object => true,
    };
}

/// The response half of `callParallelMcp` (parallel-mcp.ts:125-160).
pub fn mcpPayload(arena: Allocator, body: []const u8, key: ?[]const u8) !McpPayload {
    var parsed: ?Value = null;
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "data:")) continue;
        const candidate = std.mem.trim(u8, line[5..], " \t\r\n");
        if (candidate.len == 0) continue;
        if (try parseJson(arena, candidate)) |value| {
            if (truthy(api.objectField(value, "result")) or truthy(api.objectField(value, "error"))) {
                parsed = value;
                break;
            }
        }
    }
    if (parsed == null and body.len != 0) {
        if (try parseJson(arena, body)) |value| {
            if (truthy(api.objectField(value, "result")) or truthy(api.objectField(value, "error"))) parsed = value;
        }
    }
    const root = parsed orelse return .{ .failed = "Parallel MCP returned invalid JSON-RPC content" };
    const err_opt = api.objectField(root, "error");
    if (truthy(err_opt)) {
        const err_value = err_opt.?;
        const code: []const u8 = if (api.objectField(err_value, "code")) |c| switch (c) {
            .integer => |i| try std.fmt.allocPrint(arena, " {d}", .{i}),
            .float => |f| try std.fmt.allocPrint(arena, " {d}", .{f}),
            else => "",
        } else "";
        const msg_raw = api.stringField(err_value, "message");
        const msg = if (msg_raw.len != 0) msg_raw else "Unknown error";
        const safe = if (key) |k| try redact(arena, msg, k) else msg;
        return .{ .failed = try std.fmt.allocPrint(arena, "Parallel MCP error{s}: {s}", .{ code, safe }) };
    }
    const result = api.objectField(root, "result") orelse return .{ .failed = "Parallel MCP returned empty content" };
    const content = api.arrayField(result, "content");
    if (truthy(api.objectField(result, "isError"))) {
        var text: []const u8 = "";
        for (content) |item| {
            if (!std.mem.eql(u8, api.stringField(item, "type"), "text")) continue;
            const field = api.objectField(item, "text") orelse continue;
            if (field != .string) continue;
            text = std.mem.trim(u8, field.string, " \t\r\n");
            break;
        }
        if (text.len == 0) text = "Parallel MCP returned an error";
        return .{ .failed = if (key) |k| try redact(arena, text, k) else text };
    }
    if (api.objectField(result, "structuredContent")) |structured| switch (structured) {
        .object, .array => return .{ .json = structured },
        else => {},
    };
    for (content) |item| {
        if (!std.mem.eql(u8, api.stringField(item, "type"), "text")) continue;
        const text = api.stringField(item, "text");
        if (std.mem.trim(u8, text, " \t\r\n").len == 0) continue;
        if (try parseJson(arena, text)) |value| return .{ .json = value };
        return .{ .text = text };
    }
    return .{ .failed = "Parallel MCP returned empty content" };
}

const McpResult = struct { url: []const u8, title: []const u8, excerpts: []const []const u8 };

/// `parseTextResults` (parallel-mcp.ts:162-172).
pub fn parseTextResults(arena: Allocator, text: []const u8) ![]McpResult {
    var out: std.ArrayList(McpResult) = .empty;
    // Block starts: offset 0 and every line start beginning with "Title: ".
    var starts: std.ArrayList(usize) = .empty;
    try starts.append(arena, 0);
    var i: usize = 1;
    while (i < text.len) : (i += 1) {
        if (text[i - 1] == '\n' and std.mem.startsWith(u8, text[i..], "Title: ")) try starts.append(arena, i);
    }
    for (starts.items, 0..) |s, n| {
        const e = if (n + 1 < starts.items.len) starts.items[n + 1] else text.len;
        const block = text[s..e];
        if (block.len == 0) continue;
        const link = std.mem.trim(u8, lineValue(block, "URL: ") orelse continue, " \t\r\n");
        if (link.len == 0) continue;
        const title = std.mem.trim(u8, lineValue(block, "Title: ") orelse "", " \t\r\n");
        var excerpt: []const u8 = "";
        if (std.mem.indexOf(u8, block, "\nText: ")) |at| {
            var rest = block[at + 7 ..];
            const trimmed_end = std.mem.trimEnd(u8, rest, " \t\r\n");
            if (std.mem.endsWith(u8, trimmed_end, "\n---")) rest = trimmed_end[0 .. trimmed_end.len - 4];
            excerpt = std.mem.trim(u8, rest, " \t\r\n");
        }
        const list: []const []const u8 = if (excerpt.len != 0) try arena.dupe([]const u8, &.{excerpt}) else &.{};
        try out.append(arena, .{ .url = link, .title = title, .excerpts = list });
    }
    return out.items;
}

/// `/^PREFIX(.+)/m`: the rest of the first line starting with `prefix`,
/// requiring at least one character.
fn lineValue(block: []const u8, line_prefix: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, block, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, line_prefix)) continue;
        const rest = std.mem.trimEnd(u8, line[line_prefix.len..], "\r");
        if (rest.len == 0) continue;
        return rest;
    }
    return null;
}

/// `getResults` + `excerpts` (parallel-mcp.ts:174-186).
fn objectResults(arena: Allocator, payload: Value) ![]McpResult {
    var out: std.ArrayList(McpResult) = .empty;
    for (api.arrayField(payload, "results")) |item| {
        if (item != .object) continue;
        const link = api.objectField(item, "url") orelse continue;
        if (link != .string) continue;
        var ex: std.ArrayList([]const u8) = .empty;
        for (api.arrayField(item, "excerpts")) |e| {
            if (e == .string and std.mem.trim(u8, e.string, " \t\r\n").len != 0) try ex.append(arena, e.string);
        }
        try out.append(arena, .{ .url = link.string, .title = api.stringField(item, "title"), .excerpts = ex.items });
    }
    return out.items;
}

/// `/\s+/g -> " "`, trimmed, first 200 bytes.
fn collapse(arena: Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var tokens = std.mem.tokenizeAny(u8, text, " \t\r\n\x0b\x0c");
    while (tokens.next()) |token| {
        if (out.items.len != 0) try out.append(arena, ' ');
        try out.appendSlice(arena, token);
    }
    return prefix(out.items, 200);
}

fn parallelMcp(ctx: *const plugin.Ctx, config: *const api.Config, query: []const u8, opts: api.Options) !api.Outcome {
    const alloc = ctx.alloc;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    if (ctx.canceled()) return fail(alloc, .aborted, "This operation was aborted");
    const http = httpOf(ctx) orelse return fail(alloc, .network, "the run has no HTTP transport");
    const key = parallelKey(ctx.env);
    var headers: std.ArrayList(plugin.Http.Header) = .empty;
    try headers.append(arena, .{ .name = "Content-Type", .value = "application/json" });
    try headers.append(arena, .{ .name = "Accept", .value = "application/json, text/event-stream" });
    if (key) |k| try headers.append(arena, .{ .name = "Authorization", .value = try std.fmt.allocPrint(arena, "Bearer {s}", .{k}) });
    const body = try mcpBody(arena, query, try mcpSearchQuery(arena, query, opts));
    const reply = try http.fetch(alloc, .{
        .url = config.baseFor("parallel-mcp", mcp_url),
        .headers = headers.items,
        .method = .post,
        .body = body,
        // A bearer credential is never replayed to a redirect target.
        .max_redirects = if (key != null) 0 else 5,
        .max_body = 4 * 1024 * 1024,
        .timeout_ms = 60_000,
    }, ctx.cancel);
    defer reply.deinit(alloc);
    const response = switch (reply) {
        .failed => |failure| return transportFailure(ctx, failure, key, arena),
        .response => |ok| ok,
    };
    const safe = if (key) |k| try redact(arena, response.body, k) else response.body;
    if (response.status < 200 or response.status > 299) {
        const message = if (response.status == 429)
            try std.fmt.allocPrint(arena, "Parallel MCP rate limit reached (429). Add parallelApiKey to {s} or set PARALLEL_API_KEY for higher limits: {s}", .{ try api.configPath(arena, ctx.env), prefix(safe, 200) })
        else
            try std.fmt.allocPrint(arena, "Parallel MCP error {d}: {s}", .{ response.status, prefix(safe, 300) });
        return fail(alloc, classify(response.status, message), message);
    }
    const payload = try mcpPayload(arena, response.body, key);
    const items: []McpResult = switch (payload) {
        .failed => |message| return fail(alloc, classify(statusIn(message), message), message),
        .text => |text| try parseTextResults(arena, text),
        .json => |value| try objectResults(arena, value),
    };
    const filters = try Filters.init(arena, opts.domains);
    const limit = @max(1, @min(opts.num_results, 20));
    var rows: std.ArrayList(Row) = .empty;
    var answer: std.ArrayList(u8) = .empty;
    for (items) |item| {
        if (rows.items.len >= limit) break;
        if (opts.domains.len != 0 and !try filters.matchesStrict(arena, item.url)) continue;
        const index = rows.items.len;
        const title = if (item.title.len != 0) item.title else try std.fmt.allocPrint(arena, "Source {d}", .{index + 1});
        const content = std.mem.trim(u8, try std.mem.join(arena, " ", item.excerpts), " \t\r\n");
        if (content.len != 0) {
            if (answer.items.len != 0) try answer.appendSlice(arena, "\n\n");
            try answer.print(arena, "{s}\nSource: {s} ({s})", .{ content, title, item.url });
        }
        const snippet = if (item.excerpts.len != 0) try collapse(arena, item.excerpts[0]) else "";
        try rows.append(arena, .{ .title = title, .url = item.url, .snippet = snippet });
    }
    return finish(alloc, "parallel-mcp", answer.items, rows.items);
}

// ---------------------------------------------------------------- keyed APIs

const ws_chars = " \t\r\n";

fn settingString(config: *const api.Config, setting: []const u8) ?[]const u8 {
    const v = config.setting(setting) orelse return null;
    return if (v == .string) v.string else null;
}

/// credential-source.ts `resolveCredential`, through the shared resolver:
/// `$$`/`$!` escapes, `$NAME`, `!cmd` (run through `ctx.proc`) and typed
/// `CredentialResolutionError` failures; otherwise env over settings.
fn resolveCredential(ctx: *const plugin.Ctx, arena: Allocator, config: *const api.Config, provider: []const u8, setting: []const u8, env_name: []const u8) Allocator.Error!credential.Resolved {
    return credential.resolve(ctx, arena, provider, settingString(config, setting), try ctx.env.getOwned(arena, env_name));
}

fn validParallel(key: ?[]const u8) ?[]const u8 {
    const k = key orelse return null;
    if (k.len < 8) return null;
    for (placeholder_keys) |p| if (std.ascii.eqlIgnoreCase(k, p)) return null;
    return k;
}

/// `resolveParallelApiKey` (parallel.ts:88-104).
fn parallelApiKey(ctx: *const plugin.Ctx, arena: Allocator, config: *const api.Config) Allocator.Error!credential.Resolved {
    const cfg = std.mem.trim(u8, settingString(config, "parallelApiKey") orelse "", ws_chars);
    if (std.mem.startsWith(u8, cfg, "$") or std.mem.startsWith(u8, cfg, "!")) {
        return switch (try resolveCredential(ctx, arena, config, "Parallel", "parallelApiKey", "PARALLEL_API_KEY")) {
            .failed => |m| .{ .failed = m },
            .value => |v| .{ .value = validParallel(v) },
        };
    }
    if (parallelKey(ctx.env)) |k| return .{ .value = k };
    return .{ .value = validParallel(if (cfg.len != 0) cfg else null) };
}

/// `parallel.ts:170` recencyToAfterDate, from the supplied clock `ctx.now_ms`.
fn afterDate(arena: Allocator, now_ms: i64, recency: api.Recency) Allocator.Error!?[]const u8 {
    const days: i64 = switch (recency) {
        .none => return null,
        .day => 1,
        .week => 7,
        .month => 30,
        .year => 365,
    };
    const ms = now_ms - days * 86_400_000;
    const secs: u64 = if (ms <= 0) 0 else @intCast(@divFloor(ms, 1000));
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = secs };
    const yd = epoch.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    return try std.fmt.allocPrint(arena, "{d:0>4}-{d:0>2}-{d:0>2}", .{ yd.year, md.month.numeric(), @as(u32, md.day_index) + 1 });
}

fn missingKey(ctx: *const plugin.Ctx, arena: Allocator, label: []const u8, setting: []const u8, env_name: []const u8, link: []const u8) !api.Outcome {
    const message = try std.fmt.allocPrint(arena, "{s} API key not found. Either:\n  1. Create {s} with {{ \"{s}\": \"your-key\" }}\n  2. Set {s} environment variable\nGet a key at {s}", .{ label, try api.configPath(arena, ctx.env), setting, env_name, link });
    return fail(ctx.alloc, .credential, message);
}

/// The common fetch: transport failure, HTTP error and JSON parse handled.
const Fetched = union(enum) { done: api.Outcome, json: Value };

fn fetchJson(ctx: *const plugin.Ctx, arena: Allocator, label: []const u8, key: []const u8, req: plugin.Http.Request) !Fetched {
    const alloc = ctx.alloc;
    const http = httpOf(ctx) orelse return .{ .done = try fail(alloc, .network, "the run has no HTTP transport") };
    const reply = try http.fetch(alloc, req, ctx.cancel);
    defer reply.deinit(alloc);
    const response = switch (reply) {
        .failed => |failure| return .{ .done = try transportFailure(ctx, failure, key, arena) },
        .response => |ok| ok,
    };
    const safe = try redact(arena, response.body, key);
    if (response.status < 200 or response.status > 299) {
        const message = try std.fmt.allocPrint(arena, "{s} error {d}: {s}", .{ label, response.status, prefix(safe, 300) });
        return .{ .done = try fail(alloc, classify(response.status, message), message) };
    }
    // Parse from an arena copy: the reply body is freed on return.
    const body = try arena.dupe(u8, response.body);
    const value = (try parseJson(arena, body)) orelse {
        const message = try std.fmt.allocPrint(arena, "{s} returned invalid JSON: {s}", .{ label, prefix(safe, 200) });
        return .{ .done = try fail(alloc, .invalid_response, message) };
    };
    return .{ .json = value };
}

/// `formatSearchResultsAsAnswer`: snippet line when present, then the source.
fn formatAnswer(arena: Allocator, rows: []const Row) ![]const u8 {
    var answer: std.ArrayList(u8) = .empty;
    for (rows, 0..) |row, i| {
        if (i != 0) try answer.appendSlice(arena, "\n\n");
        if (row.snippet.len != 0) try answer.print(arena, "{s}\n", .{row.snippet});
        try answer.print(arena, "Source: {s} ({s})", .{ row.title, row.url });
    }
    return answer.items;
}

fn jsonStringList(w: *std.Io.Writer, items: []const []const u8) !void {
    try w.writeByte('[');
    for (items, 0..) |item, i| {
        if (i != 0) try w.writeByte(',');
        try api.writeJsonString(w, item);
    }
    try w.writeByte(']');
}

fn str(value: Value, key: []const u8) []const u8 {
    const v = api.objectField(value, key) orelse return "";
    return if (v == .string) v.string else "";
}

const parallel_url = "https://api.parallel.ai/v1/search";

/// parallel.ts `searchWithParallel`; `after_date` derives from `ctx.now_ms`.
fn parallel(ctx: *const plugin.Ctx, config: *const api.Config, query: []const u8, opts: api.Options) !api.Outcome {
    const alloc = ctx.alloc;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    if (ctx.canceled()) return fail(alloc, .aborted, "This operation was aborted");
    const key = switch (try parallelApiKey(ctx, arena, config)) {
        .failed => |m| return fail(alloc, .credential, m),
        .value => |v| v orelse return missingKey(ctx, arena, "Parallel", "parallelApiKey", "PARALLEL_API_KEY", "https://platform.parallel.ai"),
    };
    const filters = try Filters.init(arena, opts.domains);
    const after = try afterDate(arena, ctx.now_ms, opts.recency);
    var body: std.Io.Writer.Allocating = .init(arena);
    const w = &body.writer;
    (struct {
        fn write(wr: *std.Io.Writer, q: []const u8, n: usize, f: Filters, after_date: ?[]const u8) !void {
            try wr.writeAll("{\"objective\":");
            try api.writeJsonString(wr, q);
            try wr.writeAll(",\"search_queries\":[");
            try api.writeJsonString(wr, q);
            try wr.print("],\"advanced_settings\":{{\"max_results\":{d}", .{n});
            if (f.allowed.len != 0 or f.blocked.len != 0 or after_date != null) {
                try wr.writeAll(",\"source_policy\":{");
                if (f.allowed.len != 0) {
                    try wr.writeAll("\"include_domains\":");
                    try jsonStringList(wr, f.allowed);
                }
                if (f.blocked.len != 0) {
                    if (f.allowed.len != 0) try wr.writeByte(',');
                    try wr.writeAll("\"exclude_domains\":");
                    try jsonStringList(wr, f.blocked);
                }
                if (after_date) |d| {
                    if (f.allowed.len != 0 or f.blocked.len != 0) try wr.writeByte(',');
                    try wr.writeAll("\"after_date\":");
                    try api.writeJsonString(wr, d);
                }
                try wr.writeByte('}');
            }
            try wr.writeAll("}}");
        }
    }).write(w, query, @max(1, @min(opts.num_results, 20)), filters, after) catch return error.OutOfMemory;
    const headers = [_]plugin.Http.Header{
        .{ .name = "x-api-key", .value = key },
        .{ .name = "Content-Type", .value = "application/json" },
    };
    const value = switch (try fetchJson(ctx, arena, "Parallel API", key, .{
        .url = config.baseFor("parallel", parallel_url),
        .headers = &headers,
        .method = .post,
        .body = body.written(),
        .max_redirects = 0,
        .max_body = 4 * 1024 * 1024,
        .timeout_ms = 60_000,
    })) {
        .done => |outcome| return outcome,
        .json => |v| v,
    };
    var rows: std.ArrayList(Row) = .empty;
    var answer: std.ArrayList(u8) = .empty;
    for (api.arrayField(value, "results"), 0..) |item, i| {
        const link = str(item, "url");
        if (link.len == 0) continue;
        const raw_title = str(item, "title");
        const title = if (raw_title.len != 0) raw_title else try std.fmt.allocPrint(arena, "Source {d}", .{i + 1});
        var excerpts: std.ArrayList([]const u8) = .empty;
        for (api.arrayField(item, "excerpts")) |e| {
            if (e == .string and std.mem.trim(u8, e.string, ws_chars).len != 0) try excerpts.append(arena, e.string);
        }
        if (excerpts.items.len != 0) {
            if (answer.items.len != 0) try answer.appendSlice(arena, "\n\n");
            try answer.print(arena, "{s}\nSource: {s} ({s})", .{ try std.mem.join(arena, " ", excerpts.items), title, link });
        }
        const snippet = if (excerpts.items.len != 0) try collapse(arena, excerpts.items[0]) else "";
        try rows.append(arena, .{ .title = title, .url = link, .snippet = snippet });
    }
    return finish(alloc, "parallel", answer.items, rows.items);
}

const tinyfish_url = "https://api.search.tinyfish.ai";

/// tinyfish.ts `searchWithTinyFish`.
fn tinyfish(ctx: *const plugin.Ctx, config: *const api.Config, query: []const u8, opts: api.Options) !api.Outcome {
    const alloc = ctx.alloc;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    if (ctx.canceled()) return fail(alloc, .aborted, "This operation was aborted");
    const key = switch (try resolveCredential(ctx, arena, config, "TinyFish", "tinyfishApiKey", "TINYFISH_API_KEY")) {
        .failed => |m| return fail(alloc, .credential, m),
        .value => |v| v orelse return missingKey(ctx, arena, "TinyFish", "tinyfishApiKey", "TINYFISH_API_KEY", "https://agent.tinyfish.ai/api-keys"),
    };
    const filters = try Filters.init(arena, opts.domains);
    var base: std.ArrayList(u8) = .empty;
    try base.print(arena, "{s}?query={s}", .{ config.baseFor("tinyfish", tinyfish_url), try formEncode(arena, query) });
    if (filters.allowed.len != 0) try base.print(arena, "&include_domains={s}", .{try formEncode(arena, try std.mem.join(arena, ",", filters.allowed))});
    if (filters.blocked.len != 0) try base.print(arena, "&exclude_domains={s}", .{try formEncode(arena, try std.mem.join(arena, ",", filters.blocked))});
    const minutes: ?u32 = switch (opts.recency) {
        .none => null,
        .day => 1440,
        .week => 10080,
        .month => 43200,
        .year => 525600,
    };
    if (minutes) |m| try base.print(arena, "&recency_minutes={d}", .{m});
    const limit = @max(1, @min(opts.num_results, 20));
    const pages: usize = if (limit > 10) 2 else 1;
    const headers = [_]plugin.Http.Header{.{ .name = "X-API-Key", .value = key }};
    var rows: std.ArrayList(Row) = .empty;
    var page: usize = 0;
    while (page < pages) : (page += 1) {
        if (page != 0 and ctx.canceled()) return fail(alloc, .aborted, "This operation was aborted");
        const url = if (page == 0) base.items else try std.fmt.allocPrint(arena, "{s}&page={d}", .{ base.items, page });
        const value = switch (try fetchJson(ctx, arena, "TinyFish Search API", key, .{
            .url = url,
            .headers = &headers,
            .method = .get,
            .max_redirects = 0,
            .max_body = 4 * 1024 * 1024,
            .timeout_ms = 60_000,
        })) {
            .done => |outcome| return outcome,
            .json => |v| v,
        };
        const results = api.objectField(value, "results") orelse Value{ .null = {} };
        if (results != .array) return fail(alloc, .unknown, "TinyFish Search API returned an unexpected response shape");
        for (results.array.items) |item| {
            const link = std.mem.trim(u8, str(item, "url"), ws_chars);
            if (link.len == 0) continue;
            for (rows.items) |seen| {
                if (std.mem.eql(u8, seen.url, link)) break;
            } else {
                const t = std.mem.trim(u8, str(item, "title"), ws_chars);
                try rows.append(arena, .{ .title = if (t.len != 0) t else link, .url = link, .snippet = try collapse(arena, str(item, "snippet")) });
            }
        }
        if (results.array.items.len < 10) break;
    }
    const kept = rows.items[0..@min(rows.items.len, limit)];
    return finish(alloc, "tinyfish", try formatAnswer(arena, kept), kept);
}

const serpdive_url = "https://api.serpdive.com/v1/search";

/// serpdive.ts `searchWithSerpdive`.
fn serpdive(ctx: *const plugin.Ctx, config: *const api.Config, query: []const u8, opts: api.Options) !api.Outcome {
    const alloc = ctx.alloc;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    if (ctx.canceled()) return fail(alloc, .aborted, "This operation was aborted");
    const key = switch (try resolveCredential(ctx, arena, config, "SERPdive", "serpdiveApiKey", "SERPDIVE_API_KEY")) {
        .failed => |m| return fail(alloc, .credential, m),
        .value => |v| v orelse return missingKey(ctx, arena, "SERPdive", "serpdiveApiKey", "SERPDIVE_API_KEY", "https://serpdive.com/dashboard/keys"),
    };
    const model_raw: []const u8 = ctx.env.get("SERPDIVE_MODEL") orelse if (config.setting("serpdiveModel")) |v| (if (v == .string) v.string else "") else "";
    const model_lower = try std.ascii.allocLowerString(arena, std.mem.trim(u8, model_raw, ws_chars));
    const model: []const u8 = for ([_][]const u8{ "krill", "mako", "moby" }) |m| {
        if (std.mem.eql(u8, model_lower, m)) break m;
    } else "krill";
    const limit = @max(1, @min(opts.num_results, 20));
    const suffix: []const u8 = switch (opts.recency) {
        .none => "",
        .day => " past 24 hours",
        .week => " past week",
        .month => " past month",
        .year => " past year",
    };
    var body: std.Io.Writer.Allocating = .init(arena);
    const w = &body.writer;
    (struct {
        fn write(wr: *std.Io.Writer, q: []const u8, m: []const u8, n: usize) !void {
            try wr.writeAll("{\"query\":");
            try api.writeJsonString(wr, q);
            try wr.writeAll(",\"model\":");
            try api.writeJsonString(wr, m);
            try wr.print(",\"max_results\":{d}", .{n});
            if (!std.mem.eql(u8, m, "krill")) try wr.writeAll(",\"answer\":true");
            try wr.writeByte('}');
        }
    }).write(w, try std.fmt.allocPrint(arena, "{s}{s}", .{ query, suffix }), model, @min(limit, 10)) catch return error.OutOfMemory;
    const headers = [_]plugin.Http.Header{
        .{ .name = "Authorization", .value = try std.fmt.allocPrint(arena, "Bearer {s}", .{key}) },
        .{ .name = "Content-Type", .value = "application/json" },
    };
    const value = switch (try fetchJson(ctx, arena, "SERPdive API", key, .{
        .url = config.baseFor("serpdive", serpdive_url),
        .headers = &headers,
        .method = .post,
        .body = body.written(),
        .max_redirects = 0,
        .max_body = 4 * 1024 * 1024,
        .timeout_ms = 60_000,
    })) {
        .done => |outcome| return outcome,
        .json => |v| v,
    };
    const filters = try Filters.init(arena, opts.domains);
    var rows: std.ArrayList(Row) = .empty;
    for (api.arrayField(value, "results")) |item| {
        if (rows.items.len >= limit) break;
        const link = str(item, "url");
        if (link.len == 0) continue;
        if (!try filters.matches(arena, link)) continue;
        const t = str(item, "title");
        const title = if (t.len != 0) t else try std.fmt.allocPrint(arena, "Source {d}", .{rows.items.len + 1});
        try rows.append(arena, .{ .title = title, .url = link, .snippet = try collapse(arena, str(item, "content")) });
    }
    const api_answer = str(value, "answer");
    const answer = if (std.mem.trim(u8, api_answer, ws_chars).len != 0) api_answer else try formatAnswer(arena, rows.items);
    return finish(alloc, "serpdive", answer, rows.items);
}

/// `providerErrorStatus`: `/\b(?:error|status|http)\s+(\d{3})\b/i`.
pub fn statusIn(message: []const u8) ?u16 {
    const words = [_][]const u8{ "error", "status", "http" };
    var i: usize = 0;
    while (i < message.len) : (i += 1) {
        if (i > 0 and isWord(message[i - 1])) continue;
        for (words) |word| {
            if (i + word.len > message.len or !std.ascii.eqlIgnoreCase(message[i .. i + word.len], word)) continue;
            var j = i + word.len;
            const ws_start = j;
            while (j < message.len and isSpace(message[j])) j += 1;
            if (j == ws_start or j + 3 > message.len) continue;
            const digits = message[j .. j + 3];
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

// ---------------------------------------------------------------- brightdata

const brightdata_url = "https://api.brightdata.com/request";

const ZoneSetting = struct { raw: []const u8, from_env: bool };

/// brightdata.ts serpZoneSetting: by presence, not validity; a set env zone
/// never falls back to the settings zone.
fn zoneSetting(env_zone: ?[]const u8, config: *const api.Config) ?ZoneSetting {
    if (env_zone) |z| {
        const t = credential.trim(z);
        if (t.len != 0) return .{ .raw = t, .from_env = true };
    }
    if (settingString(config, "brightdataSerpZone")) |z| {
        const t = credential.trim(z);
        if (t.len != 0) return .{ .raw = t, .from_env = false };
    }
    return null;
}

/// `/^[A-Za-z0-9_-]+$/`
fn validZone(zone: []const u8) bool {
    if (zone.len == 0) return false;
    for (zone) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-')) return false;
    return true;
}

/// `/\s+/g -> " "`, trimmed, uncapped.
fn collapseAll(arena: Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var tokens = std.mem.tokenizeAny(u8, text, " \t\r\n\x0b\x0c");
    while (tokens.next()) |token| {
        if (out.items.len != 0) try out.append(arena, ' ');
        try out.appendSlice(arena, token);
    }
    return out.items;
}

fn isSep(c: u8) bool {
    return isSpace(c) or c == ':' or c == '=' or c == '-';
}

/// brightdata.ts `untrustedText`: collapse, trim, slice, then rewrite
/// status-shaped and quota-shaped phrases (in that order).
fn untrustedText(arena: Allocator, text: []const u8, limit: usize) ![]const u8 {
    const cut = prefix(try collapseAll(arena, text), limit);
    // /\b(?:error|status|http)[\s:=-]{1,4}(\d{3})\b/gi -> "upstream $1"
    var stage: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    outer: while (i < cut.len) {
        if (i == 0 or !isWord(cut[i - 1])) {
            for ([_][]const u8{ "error", "status", "http" }) |word| {
                if (i + word.len > cut.len or !std.ascii.eqlIgnoreCase(cut[i .. i + word.len], word)) continue;
                var j = i + word.len;
                const sep_start = j;
                while (j < cut.len and j - sep_start < 4 and isSep(cut[j])) j += 1;
                if (j == sep_start or j + 3 > cut.len) continue;
                const d = cut[j .. j + 3];
                if (!std.ascii.isDigit(d[0]) or !std.ascii.isDigit(d[1]) or !std.ascii.isDigit(d[2])) continue;
                if (j + 3 < cut.len and isWord(cut[j + 3])) continue;
                try stage.print(arena, "upstream {s}", .{d});
                i = j + 3;
                continue :outer;
            }
        }
        try stage.append(arena, cut[i]);
        i += 1;
    }
    // /rate limit|quota|too many requests/gi -> "upstream rate-limit notice"
    var out: std.ArrayList(u8) = .empty;
    const src = stage.items;
    i = 0;
    outer2: while (i < src.len) {
        for ([_][]const u8{ "rate limit", "quota", "too many requests" }) |phrase| {
            if (i + phrase.len <= src.len and std.ascii.eqlIgnoreCase(src[i .. i + phrase.len], phrase)) {
                try out.appendSlice(arena, "upstream rate-limit notice");
                i += phrase.len;
                continue :outer2;
            }
        }
        try out.append(arena, src[i]);
        i += 1;
    }
    return out.items;
}

fn jsonStringify(arena: Allocator, value: Value) ![]const u8 {
    return std.json.Stringify.valueAlloc(arena, value, .{});
}

/// brightdata.ts `envelopeError`.
fn envelopeError(arena: Allocator, envelope: Value, key: []const u8) !?[]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    if (api.objectField(envelope, "error")) |err| switch (err) {
        .string => |s| if (credential.trim(s).len != 0) try parts.append(arena, credential.trim(s)),
        .object, .array => try parts.append(arena, try jsonStringify(arena, err)),
        else => {},
    };
    if (api.objectField(envelope, "errors")) |errs| switch (errs) {
        .array => |a| if (a.items.len != 0) try parts.append(arena, try jsonStringify(arena, errs)),
        .string => |s| if (credential.trim(s).len != 0) try parts.append(arena, credential.trim(s)),
        else => {},
    };
    if (parts.items.len == 0) return null;
    for ([_][]const u8{ "code", "error_code" }) |name| {
        const code = api.objectField(envelope, name) orelse continue;
        switch (code) {
            .string => |s| if (credential.trim(s).len != 0) try parts.append(arena, try std.fmt.allocPrint(arena, "{s} {s}", .{ name, credential.trim(s) })),
            .integer, .float, .number_string => try parts.append(arena, try std.fmt.allocPrint(arena, "{s} {s}", .{ name, try jsonStringify(arena, code) })),
            else => {},
        }
    }
    return try untrustedText(arena, try redact(arena, try std.mem.join(arena, ", ", parts.items), key), 200);
}

fn bdInvalid(ctx: *const plugin.Ctx, arena: Allocator, zone: []const u8, detail: []const u8) !api.Outcome {
    return fail(ctx.alloc, .invalid_response, try std.fmt.allocPrint(arena, "Bright Data API returned invalid response for zone {s}: {s}", .{ zone, detail }));
}

/// brightdata.ts `searchWithBrightData`.
fn brightdata(ctx: *const plugin.Ctx, config: *const api.Config, query: []const u8, opts: api.Options) !api.Outcome {
    const alloc = ctx.alloc;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    if (ctx.canceled()) return fail(alloc, .aborted, "This operation was aborted");
    // Zone before key: a config mistake never spawns a `!command` resolver.
    const setting = zoneSetting(try ctx.env.getOwned(arena, "BRIGHTDATA_SERP_ZONE"), config);
    const zone: []const u8 = blk: {
        if (setting) |s| if (validZone(s.raw)) break :blk s.raw;
        const path = try api.configPath(arena, ctx.env);
        const message = if (setting) |s| try std.fmt.allocPrint(arena, "Bright Data SERP zone is invalid: {s} must be a zone name of letters, digits, \"-\", or \"_\" (got \"{s}\").\nThe zone must be of Bright Data type `serp`; a Web Unlocker zone (type `unblocker`) is a different product and does not return SERP JSON.\nCreate or rename one at https://brightdata.com/cp/zones", .{
            if (s.from_env) "BRIGHTDATA_SERP_ZONE" else try std.fmt.allocPrint(arena, "brightdataSerpZone in {s}", .{path}),
            try untrustedText(arena, s.raw, 60),
        }) else try std.fmt.allocPrint(arena, "Bright Data SERP zone is invalid or missing. Either:\n  1. Create {s} with {{ \"brightdataSerpZone\": \"your_serp_zone\" }}\n  2. Set BRIGHTDATA_SERP_ZONE environment variable\nThe zone must be of Bright Data type `serp`; a Web Unlocker zone is a different product and does not return SERP JSON.\nCreate one at https://brightdata.com/cp/zones", .{path});
        return fail(alloc, .credential, message);
    };
    const key = switch (try resolveCredential(ctx, arena, config, "Bright Data", "brightdataApiKey", "BRIGHTDATA_API_KEY")) {
        .failed => |m| return fail(alloc, .credential, m),
        .value => |v| v orelse return missingKey(ctx, arena, "Bright Data", "brightdataApiKey", "BRIGHTDATA_API_KEY", "https://brightdata.com/cp/setting/users"),
    };
    const limit = @max(1, @min(opts.num_results, 20));
    const filters = try Filters.init(arena, opts.domains);
    // buildSearchQuery: Google `site:` operators inside the query.
    var q: std.ArrayList(u8) = .empty;
    try q.appendSlice(arena, query);
    if (filters.allowed.len != 0) {
        try q.append(arena, ' ');
        for (filters.allowed, 0..) |d, i| {
            if (i != 0) try q.appendSlice(arena, " OR ");
            try q.print(arena, "site:{s}", .{d});
        }
    }
    for (filters.blocked) |d| try q.print(arena, " -site:{s}", .{d});
    var serp: std.ArrayList(u8) = .empty;
    try serp.print(arena, "https://www.google.com/search?q={s}&num={d}", .{ try formEncode(arena, q.items), @min(limit + 5, 20) });
    if (opts.recency.tbs()) |tbs| try serp.print(arena, "&tbs={s}", .{try formEncode(arena, tbs)});
    try serp.appendSlice(arena, "&brd_json=1");
    var body: std.Io.Writer.Allocating = .init(arena);
    (struct {
        fn write(wr: *std.Io.Writer, u: []const u8, z: []const u8) !void {
            try wr.writeAll("{\"url\":");
            try api.writeJsonString(wr, u);
            try wr.writeAll(",\"zone\":");
            try api.writeJsonString(wr, z);
            try wr.writeAll(",\"format\":\"raw\",\"data_format\":\"parsed_light\"}");
        }
    }).write(&body.writer, serp.items, zone) catch return error.OutOfMemory;
    const headers = [_]plugin.Http.Header{
        .{ .name = "Authorization", .value = try std.fmt.allocPrint(arena, "Bearer {s}", .{key}) },
        .{ .name = "Content-Type", .value = "application/json" },
    };
    const http = httpOf(ctx) orelse return fail(alloc, .network, "the run has no HTTP transport");
    const reply = try http.fetch(alloc, .{
        .url = config.baseFor("brightdata", brightdata_url),
        .headers = &headers,
        .method = .post,
        .body = body.written(),
        .max_redirects = 0,
        .max_body = 4 * 1024 * 1024,
        .timeout_ms = 60_000,
    }, ctx.cancel);
    defer reply.deinit(alloc);
    const response = switch (reply) {
        .failed => |failure| return transportFailure(ctx, failure, key, arena),
        .response => |ok| ok,
    };
    if (response.status < 200 or response.status > 299) {
        const message = try std.fmt.allocPrint(arena, "Bright Data API error {d} for zone {s}: {s}", .{ response.status, zone, try untrustedText(arena, try redact(arena, response.body, key), 300) });
        return fail(alloc, classify(response.status, message), message);
    }
    if (credential.trim(response.body).len == 0) {
        return fail(alloc, .invalid_response, try std.fmt.allocPrint(arena, "Bright Data API returned empty response for zone {s}", .{zone}));
    }
    const raw = try arena.dupe(u8, response.body);
    const value = (try parseJson(arena, raw)) orelse {
        const message = try std.fmt.allocPrint(arena, "Bright Data API returned invalid JSON for zone {s}: {s}", .{ zone, try untrustedText(arena, try redact(arena, raw, key), 300) });
        return fail(alloc, .invalid_response, message);
    };
    if (value != .object) return bdInvalid(ctx, arena, zone, "expected an object envelope");
    if (try envelopeError(arena, value, key)) |upstream| {
        return bdInvalid(ctx, arena, zone, try std.fmt.allocPrint(arena, "Bright Data reported an error instead of a SERP: {s}", .{upstream}));
    }
    const organic = api.objectField(value, "organic") orelse Value{ .null = {} };
    if (organic == .null) return bdInvalid(ctx, arena, zone, "expected an organic array and the envelope carried none. A `serp` zone queried with brd_json=1 returns { organic: [...] }; a zone of type `unblocker`, or a missing brd_json=1, is the usual cause");
    if (organic != .array) return bdInvalid(ctx, arena, zone, "expected organic array");
    for (organic.array.items, 0..) |entry, i| {
        if (entry != .object) return bdInvalid(ctx, arena, zone, try std.fmt.allocPrint(arena, "expected organic[{d}] object", .{i}));
    }
    var rows: std.ArrayList(Row) = .empty;
    for (organic.array.items) |item| {
        const link = credential.trim(str(item, "link"));
        if (link.len == 0 or !try filters.matches(arena, link)) continue;
        const raw_title = credential.trim(str(item, "title"));
        const title = if (raw_title.len != 0) raw_title else try std.fmt.allocPrint(arena, "Source {d}", .{rows.items.len + 1});
        try rows.append(arena, .{ .title = title, .url = link, .snippet = try collapseAll(arena, str(item, "description")) });
        if (rows.items.len >= limit) break;
    }
    return finish(alloc, "brightdata", try formatAnswer(arena, rows.items), rows.items);
}

// ---------------------------------------------------------------- baizhi

const baizhi_url = "https://agent-toolkit.app.baizhi.cloud/mcp";
const bz_protocol = "2025-06-18";

/// One Streamable-HTTP exchange outcome, already sanitized (baizhi.ts never
/// exposes remote bodies).
const BzStep = union(enum) { done: api.Outcome, body: []const u8 };

const BzSession = struct {
    ctx: *const plugin.Ctx,
    arena: Allocator,
    auth: []const u8,
    session: ?[]const u8 = null,
    initialized: bool = false,

    fn headers(self: *BzSession) ![]const plugin.Http.Header {
        var list: std.ArrayList(plugin.Http.Header) = .empty;
        try list.append(self.arena, .{ .name = "Authorization", .value = self.auth });
        try list.append(self.arena, .{ .name = "Content-Type", .value = "application/json" });
        try list.append(self.arena, .{ .name = "Accept", .value = "application/json, text/event-stream" });
        if (self.session) |s| try list.append(self.arena, .{ .name = "mcp-session-id", .value = s });
        if (self.initialized) try list.append(self.arena, .{ .name = "mcp-protocol-version", .value = bz_protocol });
        return list.items;
    }

    fn post(self: *BzSession, body: []const u8) !BzStep {
        const ctx = self.ctx;
        const alloc = ctx.alloc;
        const http = httpOf(ctx) orelse return .{ .done = try fail(alloc, .network, "Baizhi network request failed") };
        const reply = try http.fetch(alloc, .{
            .url = baizhi_url,
            .headers = try self.headers(),
            .method = .post,
            .body = body,
            .max_redirects = 0,
            .max_body = 4 * 1024 * 1024,
            .timeout_ms = 60_000,
        }, ctx.cancel);
        defer reply.deinit(alloc);
        const response = switch (reply) {
            .failed => |failure| {
                if (failure.reason == .aborted or ctx.canceled()) return .{ .done = try fail(alloc, .aborted, "Aborted") };
                if (failure.reason == .timeout) return .{ .done = try fail(alloc, .network, "Baizhi request timed out after 60s") };
                return .{ .done = try fail(alloc, .network, "Baizhi network request failed") };
            },
            .response => |ok| ok,
        };
        if (response.status >= 400 and response.status <= 599) {
            const message = try std.fmt.allocPrint(self.arena, "Baizhi HTTP {d} request failed; check your API key, account and service status", .{response.status});
            return .{ .done = try fail(alloc, classify(response.status, message), message) };
        }
        if (self.session == null) {
            if (response.header("mcp-session-id")) |s| self.session = try self.arena.dupe(u8, s);
        }
        return .{ .body = try self.arena.dupe(u8, response.body) };
    }

    /// Best-effort DELETE; failures ignored (baizhi.ts terminateSession).
    fn close(self: *BzSession) void {
        if (self.session == null) return;
        const ctx = self.ctx;
        const http = httpOf(ctx) orelse return;
        const hs = self.headers() catch return;
        const reply = http.fetch(ctx.alloc, .{
            .url = baizhi_url,
            .headers = hs,
            .method = .delete,
            .body = null,
            .max_redirects = 0,
            .max_body = 64 * 1024,
            .timeout_ms = 1_500,
        }, null) catch return;
        reply.deinit(ctx.alloc);
    }
};

/// The JSON-RPC message in a plain JSON or `text/event-stream` body.
fn bzMessage(arena: Allocator, body: []const u8) !?Value {
    if (try parseJson(arena, body)) |v| return v;
    var last: ?Value = null;
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |line| {
        const l = std.mem.trimEnd(u8, line, "\r");
        if (!std.mem.startsWith(u8, l, "data:")) continue;
        if (try parseJson(arena, std.mem.trim(u8, l[5..], " "))) |v| last = v;
    }
    return last;
}

const bz_mcp_failed = "Baizhi MCP request failed; check your connection, API key and account status";

/// A JSON-RPC response: `result` or a sanitized failure.
fn bzResult(ctx: *const plugin.Ctx, arena: Allocator, body: []const u8) !union(enum) { done: api.Outcome, result: Value } {
    const alloc = ctx.alloc;
    const msg = (try bzMessage(arena, body)) orelse return .{ .done = try fail(alloc, .invalid_response, "Baizhi returned invalid response") };
    if (msg != .object) return .{ .done = try fail(alloc, .invalid_response, "Baizhi returned invalid response") };
    if (api.objectField(msg, "error")) |err| {
        const code: ?i64 = if (api.objectField(err, "code")) |c| (if (c == .integer) c.integer else null) else null;
        if (code) |c| {
            if (c == -32700 or c == -32602) return .{ .done = try fail(alloc, .invalid_response, "Baizhi returned invalid response") };
            if (c >= 400 and c <= 599) {
                const message = try std.fmt.allocPrint(arena, "Baizhi HTTP {d} request failed; check your API key, account and service status", .{c});
                return .{ .done = try fail(alloc, classify(@intCast(c), message), message) };
            }
        }
        return .{ .done = try fail(alloc, .unknown, bz_mcp_failed) };
    }
    const result = api.objectField(msg, "result") orelse return .{ .done = try fail(alloc, .unknown, bz_mcp_failed) };
    if (result != .object) return .{ .done = try fail(alloc, .unknown, bz_mcp_failed) };
    return .{ .result = result };
}

/// baizhi.ts `searchWithBaizhi`.
fn baizhi(ctx: *const plugin.Ctx, config: *const api.Config, query: []const u8, opts: api.Options) !api.Outcome {
    const alloc = ctx.alloc;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // searchArguments: validated before abort, credential or request.
    const q = credential.trim(query);
    if (q.len == 0) return fail(alloc, .invalid_request, "Baizhi search query must not be empty");
    var domains: std.ArrayList([]const u8) = .empty;
    var excluded: std.ArrayList([]const u8) = .empty;
    for (opts.domains) |raw| {
        const t = credential.trim(raw);
        const bare = credential.trim(if (std.mem.startsWith(u8, t, "-")) t[1..] else t);
        const ip = blk: {
            _ = std.Io.net.IpAddress.parse(bare, 0) catch break :blk false;
            break :blk true;
        };
        const domain = if (ip) bare else (try normalizeDomain(arena, raw)) orelse
            return fail(alloc, .invalid_request, "Baizhi domain filter must contain a valid domain");
        const target = if (std.mem.startsWith(u8, t, "-")) &excluded else &domains;
        for (target.items) |seen| {
            if (std.mem.eql(u8, seen, domain)) break;
        } else try target.append(arena, domain);
    }
    if (ctx.canceled()) return fail(alloc, .aborted, "Aborted");
    const key = switch (try resolveCredential(ctx, arena, config, "Baizhi", "baizhiApiKey", "BAIZHI_API_KEY")) {
        .failed => |m| return fail(alloc, .credential, m),
        .value => |v| v orelse return fail(alloc, .credential, "Baizhi API key not found. Set BAIZHI_API_KEY or baizhiApiKey in web-search.json. Get your own key at https://agent-toolkit.app.baizhi.cloud/"),
    };
    const time_range: []const u8 = switch (opts.recency) {
        .none, .month => "month",
        .day => "day",
        .week => "week",
        .year => "year",
    };
    var call: std.Io.Writer.Allocating = .init(arena);
    (struct {
        fn write(wr: *std.Io.Writer, text: []const u8, count: usize, range: []const u8, inc: []const []const u8, exc: []const []const u8) !void {
            try wr.writeAll("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"websearch_search\",\"arguments\":{\"query\":");
            try api.writeJsonString(wr, text);
            try wr.print(",\"count\":{d},\"need_summary\":false,\"time_range\":", .{count});
            try api.writeJsonString(wr, range);
            if (inc.len != 0 or exc.len != 0) {
                try wr.writeAll(",\"filter\":{");
                if (inc.len != 0) {
                    try wr.writeAll("\"domains\":");
                    try jsonStringList(wr, inc);
                }
                if (exc.len != 0) {
                    if (inc.len != 0) try wr.writeByte(',');
                    try wr.writeAll("\"exclude_domains\":");
                    try jsonStringList(wr, exc);
                }
                try wr.writeByte('}');
            }
            try wr.writeAll("}}}");
        }
    }).write(&call.writer, q, @max(1, @min(opts.num_results, 20)), time_range, domains.items, excluded.items) catch return error.OutOfMemory;

    var session: BzSession = .{ .ctx = ctx, .arena = arena, .auth = try std.fmt.allocPrint(arena, "Bearer {s}", .{key}) };
    defer session.close();
    const init_body =
        \\{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"
    ++ bz_protocol ++
        \\","capabilities":{},"clientInfo":{"name":"pi-web-access-baizhi","version":"1.0.0"}}}
    ;
    switch (try session.post(init_body)) {
        .done => |o| return o,
        .body => |b| switch (try bzResult(ctx, arena, b)) {
            .done => |o| return o,
            .result => {},
        },
    }
    session.initialized = true;
    switch (try session.post("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}")) {
        .done => |o| return o,
        .body => {},
    }
    if (ctx.canceled()) return fail(alloc, .aborted, "Aborted");
    const result = switch (try session.post(call.written())) {
        .done => |o| return o,
        .body => |b| switch (try bzResult(ctx, arena, b)) {
            .done => |o| return o,
            .result => |r| r,
        },
    };
    if (truthy(api.objectField(result, "isError"))) return fail(alloc, .unknown, "Baizhi search tool returned an error");
    var parts: std.ArrayList([]const u8) = .empty;
    if (api.objectField(result, "structuredContent")) |sc| {
        try parts.append(arena, try std.json.Stringify.valueAlloc(arena, sc, .{ .whitespace = .indent_2 }));
    }
    for (api.arrayField(result, "content")) |item| {
        if (!std.mem.eql(u8, str(item, "type"), "text")) continue;
        const text = api.objectField(item, "text") orelse continue;
        if (text != .string or credential.trim(text.string).len == 0) continue;
        try parts.append(arena, text.string);
    }
    if (parts.items.len == 0) return fail(alloc, .invalid_response, "Baizhi returned invalid response: no search text or structured content");
    // redactCredential(redactCredential(text, key), JSON.stringify(key).slice(1, -1))
    var escaped: std.Io.Writer.Allocating = .init(arena);
    api.writeJsonString(&escaped.writer, key) catch return error.OutOfMemory;
    const esc = escaped.written();
    const answer = try redact(arena, try redact(arena, try std.mem.join(arena, "\n\n", parts.items), key), esc[1 .. esc.len - 1]);
    return finish(alloc, "baizhi", answer, &.{});
}
