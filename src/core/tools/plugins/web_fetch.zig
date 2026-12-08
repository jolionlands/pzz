//! Native port of the installed Pi `web_fetch` extension
//! (`~/.pi/agent-isolated/extensions/web.ts`, sha256 0389dbec...d998b).
//!
//! Behavior is replayed against p16-web-fetch-oracle-r2: the unmodified web.ts
//! of that time (`oracle_source_sha256`, the same statements under the older
//! package scope) run under Node with a stubbed fetch. The pieces, in the order Pi runs them:
//! URL parse and scheme check, the syntactic private-host guard, undici's own
//! pre-dispatch refusals (credentials, bad ports), the GET through the injected
//! transport, UTF-8 decode with UTF-16 truncation, optional HTML stripping, and
//! the header/details rendering.
//!
//! Documented divergences from Pi (each is exercised by a test):
//! * Hosts that need IDNA/UTS #46 mapping are refused as an invalid URL
//!   (`whatwg_url.zig` carries no IDNA tables); Pi would fetch them.
//! * A body-read error after the first `3*floor(max_bytes)+4` bytes is not seen:
//!   the transport stops reading there, Pi reads the whole body and would fail.
//! * A UTF-16 cut can leave a lone high surrogate, which UTF-8 cannot carry. It
//!   is dropped from the text and still counted in `details.byteLength`.
const std = @import("std");
const jstext = @import("../../jstext.zig");
const whatwg = @import("../../whatwg_url.zig");
const plugin = @import("../plugin.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

const default_max_bytes: f64 = 1024 * 1024;
pub const max_redirects: u8 = 20;
pub const user_agent = "pi-coding-agent/web-fetch";
pub const accept = "text/html,application/xhtml+xml,application/xml;q=0.9,text/plain;q=0.8,*/*;q=0.7";

/// The `web.ts` the oracle ran (`webTsSha256` of `web_fetch_reference.json`). The pinned file
/// is that source with the scope of its two package imports renamed, `@mariozechner/` to
/// `@earendil-works/`: Pi's packages moved, and the owner's extensions were rewritten in place
/// on 2026-10-29. No statement of the tool changed, so the observations hold for the pinned
/// file (`plugin_enable.zig`, test "P15 oracle provenance", puts the old scope back).
pub const oracle_source_sha256 = "a356ddf9cb82a0e1ab4268aec6015b89d3f3a1558ba5dd74b696c33417d51a15";

pub const spec: plugin.Spec = .{
    .name = "web_fetch",
    .label = "Web Fetch",
    .description = "Fetch a URL and return its content as text. " ++
        "Supports http and https. For HTML pages, strips script/style blocks and tags by default (use as:'text' for raw). " ++
        "Refuses private/loopback IPs unless env PI_WEB_ALLOW_PRIVATE=1. " ++
        "Useful for reading documentation, APIs, GitHub raw files, or any public web resource.",
    .schema_json = "{\"type\":\"object\",\"required\":[\"url\"],\"properties\":{" ++
        "\"url\":{\"type\":\"string\",\"description\":\"URL to fetch (http or https only)\"}," ++
        "\"max_bytes\":{\"type\":\"number\",\"description\":\"Maximum response body size in bytes (default 1 MB)\",\"minimum\":1,\"maximum\":52428800}," ++
        "\"as\":{\"anyOf\":[{\"type\":\"string\",\"const\":\"text\"},{\"type\":\"string\",\"const\":\"html\"},{\"type\":\"string\",\"const\":\"auto\"}]," ++
        "\"description\":\"How to treat the content: \\\"text\\\" (raw), \\\"html\\\" (strip tags), \\\"auto\\\" (detect from Content-Type). Default: \\\"auto\\\"\"}}}",
    .ext = .{ .file = .{ .name = "web.ts", .sha256_hex = "0389dbecde1be35e89f90580e251563fe636233dcb90fc8b67943d5eae4d998b" } },
    // Pi's Plan mode calls setActiveTools(["read","bash","grep","find","ls"]), which
    // deactivates every extension tool, web_fetch included.
    .plan = false,
    .network = true,
    .handler = execute,
};

const Mode = enum { html, auto, raw };

fn execute(ctx: *const plugin.Ctx, args: Value) anyerror!plugin.Outcome {
    if (args != .object) return error.InvalidArgs;
    const url_value = args.object.get("url") orelse return error.InvalidArgs;
    if (url_value != .string) return error.InvalidArgs;
    const raw_url = url_value.string;
    const max = try maxBytes(args.object.get("max_bytes"));
    const mode = try asMode(args.object.get("as"));

    var arena_state = std.heap.ArenaAllocator.init(ctx.alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const url = whatwg.parse(arena, raw_url) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidUrl => return fail(ctx, "Invalid URL: {s}", .{raw_url}),
    };
    if (!std.mem.eql(u8, url.scheme, "http") and !std.mem.eql(u8, url.scheme, "https")) {
        return fail(ctx, "Unsupported scheme \"{s}:\". Only http and https are allowed.", .{url.scheme});
    }
    const allow_private = if (ctx.env.get("PI_WEB_ALLOW_PRIVATE")) |value| std.mem.eql(u8, value, "1") else false;
    if (!allow_private and isPrivateHost(url.hostname())) {
        return fail(ctx, "Blocked: \"{s}\" is in a private/loopback network range. " ++
            "Set env PI_WEB_ALLOW_PRIVATE=1 to allow fetching from private addresses (e.g. Tailscale services).", .{url.hostname()});
    }

    // undici refuses these before it dispatches anything.
    if (url.username.len != 0 or url.password.len != 0) {
        return fail(ctx, "Fetch error: Request cannot be constructed from a URL that includes credentials: {s}", .{raw_url});
    }
    // fetch() rejects an aborted signal before its bad-port check.
    if (ctx.canceled()) return fail(ctx, "Fetch error: This operation was aborted", .{});
    if (url.port) |port| if (badPort(port)) return fail(ctx, "Fetch error: fetch failed", .{});

    var href: std.Io.Writer.Allocating = .init(arena);
    url.writeHref(&href.writer, false) catch return error.OutOfMemory;

    // Pi reads the whole body. The output depends only on the first floor(max)
    // UTF-16 units, and one unit never needs more than 3 bytes, plus a 3-byte BOM
    // and one byte of decoder lookahead.
    const keep: usize = @intFromFloat(@floor(max));
    const headers = [_]plugin.Http.Header{
        .{ .name = "User-Agent", .value = user_agent },
        .{ .name = "Accept", .value = accept },
    };
    const http = ctx.http orelse return error.PluginHttpNotWired;
    const reply = try http.fetch(ctx.alloc, .{
        .url = href.written(),
        .headers = &headers,
        .max_redirects = max_redirects,
        .max_body = 3 * keep + 4,
    }, ctx.cancel);
    defer reply.deinit(ctx.alloc);
    const response = switch (reply) {
        .failed => |failure| return fail(ctx, "{s}{s}", .{
            switch (failure.phase) {
                .fetch => "Fetch error: ",
                .body => "Error reading response body: ",
            },
            failure.message,
        }),
        .response => |ok| ok,
    };
    const final_url = try printable(arena, response.final_url orelse raw_url);
    const content_type = try printable(arena, response.content_type orelse "");

    const truncated = response.body.len > keep;
    var decoded = try decode(ctx.alloc, response.body, if (truncated) keep else null);
    defer decoded.deinit(ctx.alloc);

    const is_html = switch (mode) {
        .html => true,
        .raw => false,
        .auto => std.mem.indexOf(u8, content_type, "text/html") != null or
            std.mem.indexOf(u8, content_type, "application/xhtml") != null or
            sniffHtml(decoded.text.items),
    };
    var stripped: ?[]u8 = null;
    defer if (stripped) |bytes| ctx.alloc.free(bytes);
    if (is_html) stripped = try stripHtml(ctx.alloc, decoded.text.items, decoded.lone);
    const content: []const u8 = if (stripped) |bytes| bytes else decoded.text.items;
    const byte_length = utf16Len(content) + @intFromBool(decoded.lone);

    const view: View = .{
        .final_url = final_url,
        .status = response.status,
        .content_type = content_type,
        .max = max,
        .truncated = truncated,
        .is_html = is_html,
        .content = content,
        .byte_length = byte_length,
    };
    var out: std.Io.Writer.Allocating = .init(ctx.alloc);
    errdefer out.deinit();
    view.writeText(&out.writer) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory, // an Allocating writer only fails to allocate
        else => |e| return e,
    };
    var details: std.Io.Writer.Allocating = .init(ctx.alloc);
    errdefer details.deinit();
    view.writeDetails(&details.writer) catch return error.OutOfMemory;
    const text = try out.toOwnedSlice();
    errdefer ctx.alloc.free(text);
    return .{ .text = text, .details_json = try details.toOwnedSlice() };
}

/// Everything the result text and details are rendered from.
const View = struct {
    final_url: []const u8,
    status: u16,
    content_type: []const u8,
    max: f64,
    truncated: bool,
    is_html: bool,
    content: []const u8,
    byte_length: usize,

    fn writeText(self: View, w: *std.Io.Writer) (std.Io.Writer.Error || jstext.NumberError)!void {
        try w.print("URL: {s}\nStatus: {d}\nContent-Type: {s}", .{
            self.final_url, self.status, if (self.content_type.len == 0) "(none)" else self.content_type,
        });
        if (self.truncated) {
            try w.writeAll("\n[truncated to ");
            try jstext.writeNumber(w, self.max);
            try w.writeAll(" bytes]");
        }
        if (self.is_html) try w.writeAll("\n[HTML tags stripped]");
        try w.writeAll("\n\n");
        try w.writeAll(self.content);
    }

    fn writeDetails(self: View, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeAll("{\"finalUrl\":");
        try writeJsString(w, self.final_url);
        try w.print(",\"status\":{d},\"contentType\":", .{self.status});
        try writeJsString(w, self.content_type);
        try w.print(",\"wasTruncated\":{s},\"isHtml\":{s},\"byteLength\":{d}}}", .{
            if (self.truncated) "true" else "false",
            if (self.is_html) "true" else "false",
            self.byte_length,
        });
    }
};

fn fail(ctx: *const plugin.Ctx, comptime fmt: []const u8, args: anytype) !plugin.Outcome {
    return .{ .text = try std.fmt.allocPrint(ctx.alloc, fmt, args), .is_err = true };
}

fn maxBytes(value: ?Value) !f64 {
    const v = value orelse return default_max_bytes;
    const number: f64 = switch (v) {
        .null => return default_max_bytes,
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch return error.InvalidArgs,
        else => return error.InvalidArgs,
    };
    // The schema guarantees this range; the handler refuses anything else.
    if (!(number >= 1 and number <= 52428800)) return error.InvalidArgs;
    return number;
}

fn asMode(value: ?Value) !Mode {
    const v = value orelse return .auto;
    return switch (v) {
        .null => .auto,
        .string => |s| if (std.mem.eql(u8, s, "html")) .html else if (std.mem.eql(u8, s, "auto")) .auto else .raw,
        else => error.InvalidArgs,
    };
}

/// Header values arrive as bytes; JSON and the model text need valid UTF-8.
fn printable(arena: Allocator, bytes: []const u8) ![]const u8 {
    if (std.unicode.utf8ValidateSlice(bytes)) return bytes;
    const sink = try decode(arena, bytes, null);
    return sink.text.items;
}

// ---------------------------------------------------------------------------
// Private-host guard: Pi's `isPrivateHost`, a syntactic check on the WHATWG hostname.
// ---------------------------------------------------------------------------

pub fn isPrivateHost(hostname: []const u8) bool {
    var h = hostname;
    if (h.len > 0 and h[0] == '[') h = h[1..];
    if (h.len > 0 and h[h.len - 1] == ']') h = h[0 .. h.len - 1];
    if (std.mem.eql(u8, h, "localhost")) return true;
    if (dottedQuad(h)) |q| {
        const a = q[0];
        const b = q[1];
        if (a == 10) return true;
        if (a == 127) return true;
        if (a == 192 and b == 168) return true;
        if (a == 172 and b >= 16 and b <= 31) return true;
        if (a == 100 and b >= 64 and b <= 127) return true;
        if (a == 169 and b == 254) return true;
        return false;
    }
    if (std.mem.eql(u8, h, "::1")) return true;
    if (startsWithCi(h, "fe80:")) return true;
    if (startsWithCi(h, "fc00:")) return true;
    if (h.len >= 5 and std.ascii.toLower(h[0]) == 'f' and std.ascii.toLower(h[1]) == 'd' and
        std.ascii.isHex(h[2]) and std.ascii.isHex(h[3]) and h[4] == ':') return true;
    return false;
}

/// `^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$` with ASCII digits.
fn dottedQuad(h: []const u8) ?[4]u16 {
    var out: [4]u16 = undefined;
    var it = std.mem.splitScalar(u8, h, '.');
    var n: usize = 0;
    while (it.next()) |part| : (n += 1) {
        if (n == 4 or part.len == 0 or part.len > 3) return null;
        var value: u16 = 0;
        for (part) |c| {
            if (c < '0' or c > '9') return null;
            value = value * 10 + (c - '0');
        }
        out[n] = value;
    }
    return if (n == 4) out else null;
}

fn startsWithCi(s: []const u8, prefix: []const u8) bool {
    return s.len >= prefix.len and std.ascii.eqlIgnoreCase(s[0..prefix.len], prefix);
}

/// The WHATWG Fetch "bad port" list; undici refuses these for http(s).
fn badPort(port: u16) bool {
    const ports = [_]u16{
        1,    7,    9,    11,   13,   15,   17,   19,   20,   21,   22,   23,   25,   37,   42,   43,   53,   69,   77,   79,   87,
        95,   101,  102,  103,  104,  109,  110,  111,  113,  115,  117,  119,  123,  135,  137,  139,  143,  161,  179,  389,  427,
        465,  512,  513,  514,  515,  526,  530,  531,  532,  540,  548,  554,  556,  563,  587,  601,  636,  989,  990,  993,  995,
        1719, 1720, 1723, 2049, 3659, 4045, 4190, 5060, 5061, 6000, 6566, 6665, 6666, 6667, 6668, 6669, 6679, 6697, 10080,
    };
    return std.mem.indexOfScalar(u16, &ports, port) != null;
}

// ---------------------------------------------------------------------------
// UTF-8 decode (WHATWG TextDecoder, fatal: false) with a UTF-16 unit cap.
// ---------------------------------------------------------------------------

const Decoded = struct {
    text: std.ArrayList(u8) = .empty,
    /// A lone high surrogate ends the UTF-16 text; it has no UTF-8 form.
    lone: bool = false,

    fn deinit(self: *Decoded, alloc: Allocator) void {
        self.text.deinit(alloc);
    }
};

const Sink = struct {
    alloc: Allocator,
    out: *Decoded,
    cap: ?usize,
    units: usize = 0,
    done: bool = false,

    fn put(self: *Sink, cp: u21) Allocator.Error!void {
        if (self.done) return;
        const width: usize = if (cp >= 0x10000) 2 else 1;
        if (self.cap) |cap| {
            if (self.units + width > cap) {
                // A surrogate pair split by `String.prototype.slice`.
                self.out.lone = true;
                self.units += 1;
                self.done = true;
                return;
            }
        }
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &buf) catch unreachable; // cp is a scalar value by construction
        try self.out.text.appendSlice(self.alloc, buf[0..n]);
        self.units += width;
        if (self.cap) |cap| if (self.units == cap) {
            self.done = true;
        };
    }
};

/// Decodes `bytes` as `new TextDecoder("utf-8").decode` does (one leading BOM
/// removed, maximal-subpart U+FFFD replacement) and keeps at most `cap` UTF-16
/// units, as `String.prototype.slice(0, cap)` would.
fn decode(alloc: Allocator, bytes: []const u8, cap: ?usize) Allocator.Error!Decoded {
    var out: Decoded = .{};
    errdefer out.deinit(alloc);
    var sink: Sink = .{ .alloc = alloc, .out = &out, .cap = cap };
    var data = bytes;
    if (std.mem.startsWith(u8, data, "\xEF\xBB\xBF")) data = data[3..];
    var needed: u8 = 0;
    var seen: u8 = 0;
    var cp: u32 = 0;
    var lower: u8 = 0x80;
    var upper: u8 = 0xBF;
    var i: usize = 0;
    while (i < data.len and !sink.done) {
        const b = data[i];
        if (needed == 0) {
            i += 1;
            switch (b) {
                0x00...0x7F => try sink.put(b),
                0xC2...0xDF => {
                    needed = 1;
                    cp = b & 0x1F;
                },
                0xE0...0xEF => {
                    if (b == 0xE0) lower = 0xA0;
                    if (b == 0xED) upper = 0x9F;
                    needed = 2;
                    cp = b & 0x0F;
                },
                0xF0...0xF4 => {
                    if (b == 0xF0) lower = 0x90;
                    if (b == 0xF4) upper = 0x8F;
                    needed = 3;
                    cp = b & 0x07;
                },
                else => try sink.put(0xFFFD),
            }
        } else if (b < lower or b > upper) {
            cp = 0;
            needed = 0;
            seen = 0;
            lower = 0x80;
            upper = 0xBF;
            try sink.put(0xFFFD); // the byte is read again as a lead byte
        } else {
            i += 1;
            lower = 0x80;
            upper = 0xBF;
            cp = (cp << 6) | (b & 0x3F);
            seen += 1;
            if (seen == needed) {
                try sink.put(@intCast(cp));
                cp = 0;
                needed = 0;
                seen = 0;
            }
        }
    }
    if (!sink.done and needed != 0) try sink.put(0xFFFD);
    return out;
}

fn utf16Len(text: []const u8) usize {
    var n: usize = 0;
    for (text) |b| switch (b) {
        0x00...0x7F, 0xC0...0xEF => n += 1,
        0xF0...0xFF => n += 2,
        else => {}, // continuation byte
    };
    return n;
}

/// `body.trimStart().toLowerCase().startsWith("<!doctype html" | "<html")`.
/// Only ASCII letters can lowercase to the ASCII letters in these prefixes.
fn sniffHtml(body: []const u8) bool {
    var start: usize = 0;
    while (start < body.len) {
        const n = std.unicode.utf8ByteSequenceLength(body[start]) catch break;
        if (n > body.len - start) break;
        const cp = std.unicode.utf8Decode(body[start..][0..n]) catch break;
        if (!jstext.space(cp)) break;
        start += n;
    }
    const rest = body[start..];
    return startsWithCi(rest, "<!doctype html") or startsWithCi(rest, "<html");
}

// ---------------------------------------------------------------------------
// stripHtml: the eight regex passes of web.ts, in order, over UTF-8.
// ---------------------------------------------------------------------------

fn stripHtml(alloc: Allocator, html: []const u8, lone: bool) Allocator.Error![]u8 {
    // /<script\b[^>]*>[\s\S]*?<\/script\s*>/gi -> " "
    var text = try removeBlocks(alloc, html, "script");
    errdefer alloc.free(text);
    text = try swap(alloc, text, try removeBlocks(alloc, text, "style"));
    text = try swap(alloc, text, try removeComments(alloc, text));
    inline for (.{
        .{ "&amp;", "&" },
        .{ "&lt;", "<" },
        .{ "&gt;", ">" },
        .{ "&quot;", "\"" },
        .{ "&#39;", "'" },
        .{ "&nbsp;", " " },
    }) |pair| {
        text = try swap(alloc, text, try std.mem.replaceOwned(u8, alloc, text, pair[0], pair[1]));
    }
    text = try swap(alloc, text, try removeTags(alloc, text));
    text = try swap(alloc, text, try collapseBlanks(alloc, text));
    text = try swap(alloc, text, try collapseNewlines(alloc, text));
    // A trailing lone surrogate is a non-space unit: it protects the end from trim().
    const trimmed = if (lone) trimStart(text) else jstext.trim(text);
    const result = try alloc.dupe(u8, trimmed);
    alloc.free(text);
    return result;
}

/// Frees `old` and returns `new`. `new` is already allocated, so an error while
/// producing it frees `old` through the caller's errdefer.
fn swap(alloc: Allocator, old: []u8, new: []u8) Allocator.Error![]u8 {
    alloc.free(old);
    return new;
}

fn trimStart(text: []const u8) []const u8 {
    var start: usize = 0;
    while (start < text.len) {
        const n = std.unicode.utf8ByteSequenceLength(text[start]) catch break;
        if (n > text.len - start) break;
        const cp = std.unicode.utf8Decode(text[start..][0..n]) catch break;
        if (!jstext.space(cp)) break;
        start += n;
    }
    return text[start..];
}

fn isWordByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// Length in bytes of the white space code point at `i` (JS `\s`), or 0.
fn spaceLen(s: []const u8, i: usize) usize {
    if (i >= s.len) return 0;
    const n = std.unicode.utf8ByteSequenceLength(s[i]) catch return 0;
    if (n > s.len - i) return 0;
    const cp = std.unicode.utf8Decode(s[i..][0..n]) catch return 0;
    return if (jstext.space(cp)) n else 0;
}

fn startsAtCi(s: []const u8, at: usize, lit: []const u8) bool {
    return at <= s.len and startsWithCi(s[at..], lit);
}

/// `/<NAME\b[^>]*>[\s\S]*?<\/NAME\s*>/gi` replaced by one space.
/// Once one search fails, no later start can succeed (their ranges are subsets),
/// so `dead` keeps the pass linear.
fn removeBlocks(alloc: Allocator, in: []const u8, name: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var dead = false;
    var i: usize = 0;
    while (i < in.len) {
        if (!dead and in[i] == '<' and startsAtCi(in, i + 1, name)) {
            const after = i + 1 + name.len;
            if (after == in.len or !isWordByte(in[after])) {
                if (std.mem.indexOfScalarPos(u8, in, after, '>')) |gt| {
                    if (findClose(in, gt + 1, name)) |end| {
                        try out.append(alloc, ' ');
                        i = end;
                        continue;
                    }
                }
                dead = true;
            }
        }
        try out.append(alloc, in[i]);
        i += 1;
    }
    return out.toOwnedSlice(alloc);
}

/// The index after the first `</NAME\s*>` at or after `from`.
fn findClose(in: []const u8, from: usize, name: []const u8) ?usize {
    var j = from;
    while (std.mem.indexOfPos(u8, in, j, "</")) |k| {
        if (startsAtCi(in, k + 2, name)) {
            var m = k + 2 + name.len;
            while (true) {
                const n = spaceLen(in, m);
                if (n == 0) break;
                m += n;
            }
            if (m < in.len and in[m] == '>') return m + 1;
        }
        j = k + 1;
    }
    return null;
}

/// `/<!--[\s\S]*?-->/g` replaced by one space.
fn removeComments(alloc: Allocator, in: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var dead = false;
    var i: usize = 0;
    while (i < in.len) {
        if (!dead and in[i] == '<' and std.mem.startsWith(u8, in[i..], "<!--")) {
            if (std.mem.indexOfPos(u8, in, i + 4, "-->")) |end| {
                try out.append(alloc, ' ');
                i = end + 3;
                continue;
            }
            dead = true;
        }
        try out.append(alloc, in[i]);
        i += 1;
    }
    return out.toOwnedSlice(alloc);
}

/// `/<[^>]*>/g` replaced by one space.
fn removeTags(alloc: Allocator, in: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var dead = false;
    var i: usize = 0;
    while (i < in.len) {
        if (!dead and in[i] == '<') {
            if (std.mem.indexOfScalarPos(u8, in, i + 1, '>')) |gt| {
                try out.append(alloc, ' ');
                i = gt + 1;
                continue;
            }
            dead = true;
        }
        try out.append(alloc, in[i]);
        i += 1;
    }
    return out.toOwnedSlice(alloc);
}

/// `/[ \t]+/g` replaced by one space.
fn collapseBlanks(alloc: Allocator, in: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < in.len) {
        if (in[i] == ' ' or in[i] == '\t') {
            while (i < in.len and (in[i] == ' ' or in[i] == '\t')) i += 1;
            try out.append(alloc, ' ');
        } else {
            try out.append(alloc, in[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice(alloc);
}

/// `/\n{3,}/g` replaced by two newlines.
fn collapseNewlines(alloc: Allocator, in: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < in.len) {
        if (in[i] == '\n') {
            var j = i;
            while (j < in.len and in[j] == '\n') j += 1;
            try out.appendNTimes(alloc, '\n', if (j - i >= 3) 2 else j - i);
            i = j;
        } else {
            try out.append(alloc, in[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice(alloc);
}

/// `JSON.stringify` of one string. U+2028 and U+2029 are written raw, as JS does.
fn writeJsString(w: *std.Io.Writer, s: []const u8) std.Io.Writer.Error!void {
    try w.writeByte('"');
    for (s) |c| switch (c) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        0x08 => try w.writeAll("\\b"),
        0x0C => try w.writeAll("\\f"),
        '\n' => try w.writeAll("\\n"),
        '\r' => try w.writeAll("\\r"),
        '\t' => try w.writeAll("\\t"),
        0x00...0x07, 0x0B, 0x0E...0x1F => try w.print("\\u{x:0>4}", .{c}),
        else => try w.writeByte(c),
    };
    try w.writeByte('"');
}
