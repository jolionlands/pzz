//! Native public pi-web-access@0.33.0 Gemini Web helpers.
//! Fixed Google endpoints, explicit cookie gate, caller-owned answers and groundings.
const std = @import("std");
const plugin = @import("../plugin.zig");
const browser = @import("web_access_browser_session.zig");
const api = @import("web_access_search.zig");
const whatwg = @import("../../whatwg_url.zig");
const jstext = @import("../../jstext.zig");
const iog = @import("iog");
const args = @import("../pi_args.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
pub const default_model = "gemini-3.1-pro";
pub const Options = struct {
    model: []const u8 = default_model,
    youtube_url: ?[]const u8 = null,
    files: []const []const u8 = &.{},
    timeout_ms: u64 = 120000,
};
pub const QueryOutcome = union(enum) {
    answer: []u8,
    failed: api.Failure,
    pub fn deinit(self: QueryOutcome, alloc: Allocator) void {
        switch (self) {
            .answer => |value| alloc.free(value),
            .failed => |failed| failed.deinit(alloc),
        }
    }
};
const app_url = "https://gemini.google.com/app";
const stream_url = "https://gemini.google.com/_/BardChatUi/data/assistant.lamda.BardFrontendService/StreamGenerate";
const upload_url = "https://content-push.googleapis.com/upload";
const accounts_url = "https://accounts.google.com/ListAccounts?gpsia=1&source=ChromiumBrowser&laf=b64bin&json=standard";
const user_agent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36";
// Native response bound: a truncated response is an explicit error, never partial model text.
const max_body = 128 * 1024 * 1024;
fn modelHeader(model: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, model, default_model)) return "[1,null,null,null,\"9d8ca3786ebdfbea\",null,null,0,[4]]";
    if (std.mem.eql(u8, model, "gemini-2.5-pro")) return "[1,null,null,null,\"4af6c7f5da75d65d\",null,null,0,[4]]";
    if (std.mem.eql(u8, model, "gemini-2.5-flash")) return "[1,null,null,null,\"9ec249fc9ad08861\",null,null,0,[4]]";
    return null;
}
fn cookieHeader(alloc: Allocator, cookies: []const browser.Cookie) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    var first = true;
    for (cookies) |cookie| {
        if (cookie.value.len == 0) continue;
        if (!first) try out.writer.writeAll("; ");
        first = false;
        try out.writer.print("{s}={s}", .{ cookie.name, cookie.value });
    }
    return out.toOwnedSlice();
}
const Deadline = struct {
    until_ns: i128,
    fn init(timeout_ms: u64) Deadline {
        return .{ .until_ns = @as(i128, std.Io.Clock.awake.now(iog.get()).nanoseconds) + @as(i128, timeout_ms) * 1000000 };
    }
    fn remaining(self: Deadline) ?u64 {
        const left = self.until_ns - @as(i128, std.Io.Clock.awake.now(iog.get()).nanoseconds);
        if (left <= 0) return null;
        return @intCast(@min(@as(i128, std.math.maxInt(u64)), @divFloor(left + 999999, 1000000)));
    }
};
const ReadOutcome = union(enum) { body: []const u8, failed: api.Failure };
fn failure(alloc: Allocator, kind: api.Failure.Kind, message: []const u8) !api.Failure {
    return .{ .kind = kind, .message = try alloc.dupe(u8, message) };
}
fn ownFailure(alloc: Allocator, failed: api.Failure) !QueryOutcome {
    return .{ .failed = try failure(alloc, failed.kind, failed.message) };
}
const Client = struct {
    ctx: *const plugin.Ctx,
    alloc: Allocator,
    deadline: Deadline,
    fn fetch(self: Client, url: []const u8, method: plugin.Http.Method, headers: []const plugin.Http.Header, body: ?[]const u8, redirect: plugin.Http.Redirect) !plugin.Http.Reply {
        if (self.ctx.canceled()) return error.Aborted;
        const remaining = self.deadline.remaining() orelse return .{ .failed = .{ .phase = .fetch, .reason = .timeout, .message = try self.alloc.dupe(u8, "The operation was aborted due to timeout") } };
        const http = self.ctx.http orelse return error.MissingHttpTransport;
        const reply = try http.fetch(self.alloc, .{
            .url = url,
            .headers = headers,
            .method = method,
            .body = body,
            .redirect = redirect,
            .max_redirects = 0,
            .max_body = max_body,
            .timeout_ms = remaining,
            .connect_timeout_ms = 30000,
            .max_header_bytes = 4 * 1024 * 1024,
            .proxy = null,
            .trust_env_proxy = true,
        }, self.ctx.cancel);
        if (self.ctx.canceled()) {
            reply.deinit(self.alloc);
            return error.Aborted;
        }
        return reply;
    }
    fn manual(self: Client, initial_url: []const u8, cookie: []const u8) !ReadOutcome {
        const origin = try originOf(self.alloc, initial_url);
        var current = initial_url;
        for (0..11) |hop| {
            const reply = try self.fetch(current, .get, &.{ .{ .name = "user-agent", .value = user_agent }, .{ .name = "cookie", .value = cookie } }, null, .manual);
            defer reply.deinit(self.alloc);
            switch (reply) {
                .failed => |failed| {
                    if (failed.reason == .aborted) return error.Aborted;
                    return .{ .failed = try failure(self.alloc, .network, failed.message) };
                },
                .response => |response| {
                    if (response.status >= 300 and response.status < 400) {
                        if (response.header("location")) |location| {
                            if (location.len != 0) {
                                const next = resolveLocation(self.alloc, current, location) catch |err| switch (err) {
                                    error.InvalidUrl, error.InvalidRedirectUrl => return .{ .failed = try failure(self.alloc, .auth, "Invalid URL") },
                                    else => return err,
                                };
                                const next_origin = originOf(self.alloc, next) catch |err| switch (err) {
                                    error.InvalidUrl, error.InvalidRedirectUrl => return .{ .failed = try failure(self.alloc, .auth, "Invalid URL") },
                                    else => return err,
                                };
                                if (!std.mem.eql(u8, origin, next_origin)) return .{ .failed = try failure(self.alloc, .auth, try std.fmt.allocPrint(self.alloc, "Refusing to send Google cookies across origins: {s} -> {s}", .{ origin, next_origin })) };
                                if (hop == 10) return .{ .failed = try failure(self.alloc, .auth, "Too many redirects (>10)") };
                                current = next;
                                continue;
                            }
                        }
                    }
                    if (response.body_state != .complete) return error.ResponseTooLarge;
                    return .{ .body = try responseText(self.alloc, response.body) };
                },
            }
        }
        return .{ .failed = try failure(self.alloc, .auth, "Too many redirects (>10)") };
    }
};
fn originOf(alloc: Allocator, url: []const u8) ![]u8 {
    const parsed = try whatwg.parse(alloc, url);
    if (!std.mem.eql(u8, parsed.scheme, "http") and !std.mem.eql(u8, parsed.scheme, "https")) return error.InvalidRedirectUrl;
    if (parsed.port) |port| return std.fmt.allocPrint(alloc, "{s}://{s}:{d}", .{ parsed.scheme, parsed.hostname(), port });
    return std.fmt.allocPrint(alloc, "{s}://{s}", .{ parsed.scheme, parsed.hostname() });
}
fn resolveLocation(alloc: Allocator, base: []const u8, location: []const u8) ![]u8 {
    var cleaned: std.Io.Writer.Allocating = .init(alloc);
    const trimmed = std.mem.trim(u8, location, "\x00\x01\x02\x03\x04\x05\x06\x07\x08\x09\x0a\x0b\x0c\x0d\x0e\x0f\x10\x11\x12\x13\x14\x15\x16\x17\x18\x19\x1a\x1b\x1c\x1d\x1e\x1f\x20");
    for (trimmed) |c| {
        if (c != '\r' and c != '\n' and c != '\t') try cleaned.writer.writeByte(c);
    }
    const raw = cleaned.written();
    const parsed_base = try whatwg.parse(alloc, base);
    const base_origin = try originOf(alloc, base);
    var scheme_end: usize = 0;
    if (raw.len != 0 and std.ascii.isAlphabetic(raw[0])) {
        while (scheme_end < raw.len and (std.ascii.isAlphanumeric(raw[scheme_end]) or std.mem.indexOfScalar(u8, "+-.", raw[scheme_end]) != null)) : (scheme_end += 1) {}
    }
    const absolute = if (scheme_end != 0 and scheme_end < raw.len and raw[scheme_end] == ':')
        raw
    else if (std.mem.startsWith(u8, raw, "//") or std.mem.startsWith(u8, raw, "\\\\"))
        try std.fmt.allocPrint(alloc, "{s}:{s}", .{ parsed_base.scheme, raw })
    else if (raw.len != 0 and (raw[0] == '/' or raw[0] == '\\'))
        try std.mem.concat(alloc, u8, &.{ base_origin, raw })
    else blk: {
        var path: std.Io.Writer.Allocating = .init(alloc);
        try parsed_base.writePathname(&path.writer);
        const pathname = path.written();
        if (raw.len == 0) break :blk base;
        if (raw[0] == '?') break :blk try std.mem.concat(alloc, u8, &.{ base_origin, pathname, raw });
        if (raw[0] == '#') {
            const query = if (parsed_base.query) |q| try std.mem.concat(alloc, u8, &.{ "?", q }) else "";
            break :blk try std.mem.concat(alloc, u8, &.{ base_origin, pathname, query, raw });
        }
        const slash = std.mem.lastIndexOfScalar(u8, pathname, '/') orelse 0;
        break :blk try std.mem.concat(alloc, u8, &.{ base_origin, pathname[0 .. slash + 1], raw });
    };
    return (try whatwg.parse(alloc, absolute)).hrefAlloc(alloc);
}
pub fn available(ctx: *const plugin.Ctx, settings: ?*const Value) !browser.Result {
    return browser.readGoogle(ctx, settings);
}
fn activeEmailInner(ctx: *const plugin.Ctx, cookies: []const browser.Cookie) !?[]u8 {
    var arena = std.heap.ArenaAllocator.init(ctx.alloc);
    defer arena.deinit();
    const alloc = arena.allocator();
    const cookie = try cookieHeader(alloc, cookies);
    if (cookie.len == 0) return null;
    const first = try (Client{ .ctx = ctx, .alloc = alloc, .deadline = .init(10000) }).manual(app_url, cookie);
    if (first == .body) {
        if (try emailFromHtml(alloc, first.body)) |email| return try ctx.alloc.dupe(u8, email);
    }
    const second = try (Client{ .ctx = ctx, .alloc = alloc, .deadline = .init(10000) }).manual(accounts_url, cookie);
    if (second == .body) {
        if (try emailFromAccounts(alloc, second.body)) |email| return try ctx.alloc.dupe(u8, email);
    }
    return null; // Source account lookup exhausted both independent HTTP attempts.
}

pub fn activeEmail(ctx: *const plugin.Ctx, cookies: []const browser.Cookie) anyerror!?[]u8 {
    return activeEmailInner(ctx, cookies) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        else => return err,
    };
}
fn replaceAll(alloc: Allocator, source: []const u8, needle: []const u8, replacement: []const u8, insensitive: bool) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    var i: usize = 0;
    while (i < source.len) {
        if (source.len - i >= needle.len and (if (insensitive) std.ascii.eqlIgnoreCase(source[i..][0..needle.len], needle) else std.mem.eql(u8, source[i..][0..needle.len], needle))) {
            try out.writer.writeAll(replacement);
            i += needle.len;
        } else {
            try out.writer.writeByte(source[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice();
}
fn decodeEmail(alloc: Allocator, source: []const u8) ![]const u8 {
    var value = source;
    for ([_]struct { []const u8, []const u8, bool }{
        .{ "\\u0040", "@", true }, .{ "\\x40", "@", true },
        .{ "&#64;", "@", true },   .{ "&commat;", "@", true },
        .{ "\\\"", "\"", false },  .{ "\\\\", "\\", false },
    }) |replacement| value = try replaceAll(alloc, value, replacement[0], replacement[1], replacement[2]);
    return value;
}
fn word(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}
fn local(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "._%+-", c) != null;
}
fn host(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '.' or c == '-';
}
const EmailMatch = struct { start: usize, end: usize };
fn emailMatch(value: []const u8) ?EmailMatch {
    for (value, 0..) |c, at| {
        if (c != '@' or at == 0) continue;
        var start = at;
        while (start > 0 and local(value[start - 1])) : (start -= 1) {}
        // The source fallback regex begins at an ASCII word boundary.
        while (start < at and (if (start == 0) !word(value[start]) else word(value[start - 1]) == word(value[start]))) : (start += 1) {}
        if (start == at) continue;
        var host_end = at + 1;
        while (host_end < value.len and host(value[host_end])) : (host_end += 1) {}
        var best: ?usize = null;
        var i = at + 2; // The host before the separating dot must be nonempty.
        while (i < host_end) : (i += 1) {
            if (value[i] != '.') continue;
            var end = i + 1;
            while (end < host_end and std.ascii.isAlphabetic(value[end])) : (end += 1) {}
            if (end - i - 1 < 2) continue;
            if (end < value.len and word(value[end])) continue;
            best = end;
        }
        if (best) |end| return .{ .start = start, .end = end };
    }
    return null;
}
fn normalizeEmail(alloc: Allocator, value: []const u8) !?[]const u8 {
    const decoded = try decodeEmail(alloc, jstext.trim(value));
    const at = std.mem.indexOfScalar(u8, decoded, '@') orelse return null;
    if (at == 0) return null;
    for (decoded[0..at]) |c| if (!local(c)) return null;
    if (at + 1 >= decoded.len) return null;
    for (decoded[at + 1 ..]) |c| if (!host(c)) return null;
    const dot = std.mem.lastIndexOfScalar(u8, decoded, '.') orelse return null;
    if (dot <= at + 1 or decoded.len - dot - 1 < 2) return null;
    for (decoded[dot + 1 ..]) |c| if (!std.ascii.isAlphabetic(c)) return null;
    return decoded;
}
fn firstEmail(alloc: Allocator, value: []const u8) !?[]const u8 {
    const decoded = try decodeEmail(alloc, value);
    const match = emailMatch(decoded) orelse return null;
    return decoded[match.start..match.end];
}
fn skipJsSpace(value: []const u8, from: usize) usize {
    var index = from;
    while (index < value.len) {
        const n = std.unicode.utf8ByteSequenceLength(value[index]) catch break;
        if (index + n > value.len) break;
        const cp = std.unicode.utf8Decode(value[index..][0..n]) catch break;
        if (!jstext.space(cp)) break;
        index += n;
    }
    return index;
}
fn quotedKey(html: []const u8, key: []const u8) ?[]const u8 {
    var cursor: usize = 0;
    while (std.mem.indexOfPos(u8, html, cursor, key)) |position| {
        var start = position + key.len;
        start = skipJsSpace(html, start);
        if (start == html.len or html[start] != ':') {
            cursor = position + key.len;
            continue;
        }
        start += 1;
        start = skipJsSpace(html, start);
        if (start == html.len or html[start] != '"') {
            cursor = position + key.len;
            continue;
        }
        start += 1;
        const end = std.mem.indexOfScalarPos(u8, html, start, '"') orelse return null;
        if (end == start) {
            cursor = end + 1;
            continue;
        }
        return html[start..end];
    }
    return null;
}
fn emailFromHtml(alloc: Allocator, html: []const u8) !?[]const u8 {
    if (quotedKey(html, "\"oPEP7c\"")) |value| if (try normalizeEmail(alloc, value)) |email| return email;
    if (std.mem.indexOf(u8, html, "aria-label=\"Google Account:")) |start| {
        const after = start + "aria-label=\"Google Account:".len;
        const end = std.mem.indexOfScalarPos(u8, html, after, '"') orelse html.len;
        if (std.mem.indexOfScalar(u8, html[after..end], '(')) |open| {
            const offset = after + open + 1;
            if (std.mem.indexOfScalarPos(u8, html, offset, ')')) |close| {
                if (close + 1 < html.len and html[close + 1] == '"') {
                    if (try normalizeEmail(alloc, html[offset..close])) |email| return email;
                }
            }
        }
    }
    for ([_][]const u8{ "\"displayEmail\"", "\"defaultEmail\"", "\"email\"", "\"identifier\"", "\"gaiaIdentifier\"" }) |key| {
        if (quotedKey(html, key)) |value| if (try normalizeEmail(alloc, value)) |email| return email;
    }
    return firstEmail(alloc, html);
}
fn emailInValue(alloc: Allocator, value: Value) anyerror!?[]const u8 {
    switch (value) {
        .string => |string| return normalizeEmail(alloc, string),
        .array => |array| for (array.items) |item| {
            if (try emailInValue(alloc, item)) |email| return email;
        },
        .object => |object| for (object.values()) |item| {
            if (try emailInValue(alloc, item)) |email| return email;
        },
        else => {},
    }
    return null;
}
fn emailFromAccounts(alloc: Allocator, body: []const u8) !?[]const u8 {
    const trimmed = if (std.mem.startsWith(u8, body, ")]}'")) std.mem.trimStart(u8, body[4..], " \t\r\n") else body;
    const parsed = std.json.parseFromSlice(Value, alloc, trimmed, .{ .allocate = .alloc_always, .duplicate_field_behavior = .use_last }) catch |err| switch (err) {
        error.OutOfMemory, error.ValueTooLong => return err,
        else => return firstEmail(alloc, trimmed),
    };
    return (try emailInValue(alloc, parsed.value)) orelse try firstEmail(alloc, trimmed);
}

fn responseText(alloc: Allocator, bytes: []const u8) ![]const u8 {
    return @import("web_access_utf8.zig").decode(alloc, bytes, true);
}
fn tokenFromHtml(html: []const u8) ?[]const u8 {
    for ([_][]const u8{ "\"SNlM0e\":\"", "\"thykhd\":\"" }) |prefix| {
        var cursor: usize = 0;
        while (std.mem.indexOfPos(u8, html, cursor, prefix)) |position| {
            const start = position + prefix.len;
            const end = std.mem.indexOfScalarPos(u8, html, start, '"') orelse break;
            const token = html[start..end];
            if (std.mem.indexOfAny(u8, token, "\r\n") != null or std.mem.indexOf(u8, token, "\xe2\x80\xa8") != null or std.mem.indexOf(u8, token, "\xe2\x80\xa9") != null) {
                cursor = start;
                continue; // Dot without the JS s flag cannot match a line terminator.
            }
            if (token.len != 0) return token;
            break; // RegExp.exec matched the first empty value; the source then tries the next key.
        }
    }
    return null;
}
fn encodedForm(alloc: Allocator, value: []const u8) ![]u8 {
    // URLSearchParams encodes JS strings as USVString, including lone surrogates.
    const scalar = try jstext.argvText(alloc, value);
    var out: std.Io.Writer.Allocating = .init(alloc);
    const hex = "0123456789ABCDEF";
    for (scalar) |c| {
        if (std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "*-._", c) != null) {
            try out.writer.writeByte(c);
        } else if (c == ' ') {
            try out.writer.writeByte('+');
        } else {
            try out.writer.writeAll(&.{ '%', hex[c >> 4], hex[c & 15] });
        }
    }
    return out.toOwnedSlice();
}
fn requestPayload(alloc: Allocator, prompt: []const u8, uploaded: []const []const u8) ![]u8 {
    var inner: std.Io.Writer.Allocating = .init(alloc);
    try inner.writer.writeAll("[[");
    try args.writeJsonString(&inner.writer, prompt);
    if (uploaded.len != 0) {
        try inner.writer.writeAll(",0,null,[");
        for (uploaded, 0..) |id, index| {
            if (index != 0) try inner.writer.writeByte(',');
            try inner.writer.writeAll("[[");
            try args.writeJsonString(&inner.writer, id);
            try inner.writer.writeAll(",1]]");
        }
        try inner.writer.writeByte(']');
    }
    try inner.writer.writeAll("],null,null]");
    var outer: std.Io.Writer.Allocating = .init(alloc);
    try outer.writer.writeAll("[null,");
    try args.writeJsonString(&outer.writer, inner.written());
    try outer.writer.writeByte(']');
    return outer.toOwnedSlice();
}
fn valueAt(value: Value, path: []const usize) ?Value {
    var current = value;
    for (path) |index| {
        if (current != .array or index >= current.array.items.len) return null;
        current = current.array.items[index];
    }
    return current;
}
fn candidateText(candidate: Value) []const u8 {
    const text_value = valueAt(candidate, &.{ 1, 0 }) orelse return "";
    var text: []const u8 = if (text_value == .string) text_value.string else "";
    const prefix = "http://googleusercontent.com/card_content/";
    if (std.mem.startsWith(u8, text, prefix) and text.len > prefix.len and std.ascii.isDigit(text[prefix.len])) {
        if (valueAt(candidate, &.{ 22, 0 })) |alt| {
            if (alt == .string and alt.string.len != 0) text = alt.string;
        }
    }
    return text;
}
fn parseAnswer(alloc: Allocator, raw: []const u8) !ReadOutcome {
    const start = std.mem.indexOfScalar(u8, raw, '[') orelse return .{ .failed = try failure(alloc, .invalid_response, "Gemini response did not contain a JSON payload.") };
    const end = std.mem.lastIndexOfScalar(u8, raw, ']') orelse return .{ .failed = try failure(alloc, .invalid_response, "Gemini response did not contain a JSON payload.") };
    if (end <= start) return .{ .failed = try failure(alloc, .invalid_response, "Gemini response did not contain a JSON payload.") };
    const outer = std.json.parseFromSlice(Value, alloc, raw[start .. end + 1], .{ .allocate = .alloc_always, .duplicate_field_behavior = .use_last }) catch |err| switch (err) {
        error.OutOfMemory, error.ValueTooLong => return err,
        else => return .{ .failed = try failure(alloc, .invalid_response, try std.fmt.allocPrint(alloc, "Invalid Gemini response JSON: {s}", .{@errorName(err)})) },
    };
    var latest: []const u8 = "";
    var first_candidate: ?Value = null;
    if (outer.value == .array) for (outer.value.array.items) |part| {
        const content = valueAt(part, &.{2}) orelse continue;
        if (content != .string or content.string.len == 0) continue;
        const inner = std.json.parseFromSlice(Value, alloc, content.string, .{ .allocate = .alloc_always, .duplicate_field_behavior = .use_last }) catch |err| switch (err) {
            error.OutOfMemory, error.ValueTooLong => return err,
            else => continue, // The source deliberately ignores malformed stream parts.
        };
        const candidates = valueAt(inner.value, &.{4}) orelse continue;
        if (candidates != .array or candidates.array.items.len == 0) continue;
        const candidate = candidates.array.items[0];
        if (first_candidate == null) first_candidate = candidate;
        const text = candidateText(candidate);
        if (text.len != 0) latest = text;
    };
    const answer = if (latest.len != 0) latest else if (first_candidate) |candidate| candidateText(candidate) else "";
    if (answer.len == 0) return .{ .failed = try failure(alloc, .invalid_response, "Gemini Web returned empty response") };
    return .{ .body = answer };
}
fn checkedReply(client: Client, reply: plugin.Http.Reply, upload: bool) !ReadOutcome {
    switch (reply) {
        .failed => |failed| {
            if (failed.reason == .aborted) return error.Aborted;
            return .{ .failed = try failure(client.alloc, .network, failed.message) };
        },
        .response => |response| {
            if (response.body_state != .complete) return error.ResponseTooLarge;
            const text = try responseText(client.alloc, response.body);
            if (response.status < 200 or response.status >= 300) {
                const message = if (upload)
                    try std.fmt.allocPrint(client.alloc, "File upload failed: {d} ({s})", .{ response.status, try jstext.utf16Prefix(client.alloc, text, 200) })
                else
                    try std.fmt.allocPrint(client.alloc, "Gemini request failed: {d}", .{response.status});
                return .{ .failed = try failure(client.alloc, .invalid_response, message) };
            }
            return .{ .body = text };
        },
    }
}
fn uploadFile(client: Client, file_path: []const u8, cookie: []const u8) !ReadOutcome {
    if (client.ctx.canceled()) return error.Aborted;
    const bytes = try iog.cwd().readFileAlloc(iog.get(), file_path, client.alloc, .unlimited);
    const name = std.fs.path.basename(file_path);
    var random: [12]u8 = undefined;
    iog.get().random(&random);
    const boundary = try std.fmt.allocPrint(client.alloc, "----FormBoundary{s}", .{std.fmt.bytesToHex(random, .lower)});
    var body: std.Io.Writer.Allocating = .init(client.alloc);
    try body.writer.print("--{s}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"{s}\"\r\nContent-Type: application/octet-stream\r\n\r\n", .{ boundary, name });
    try body.writer.writeAll(bytes);
    try body.writer.print("\r\n--{s}--\r\n", .{boundary});
    const headers = [_]plugin.Http.Header{
        .{ .name = "content-type", .value = try std.fmt.allocPrint(client.alloc, "multipart/form-data; boundary={s}", .{boundary}) },
        .{ .name = "push-id", .value = "feeds/mcudyrk2a4khkz" },
        .{ .name = "user-agent", .value = user_agent },
        .{ .name = "cookie", .value = cookie },
    };
    const reply = try client.fetch(upload_url, .post, &headers, body.written(), .@"error");
    defer reply.deinit(client.alloc);
    return checkedReply(client, reply, true);
}
fn queryInner(ctx: *const plugin.Ctx, prompt: []const u8, cookies: []const browser.Cookie, options: Options) !QueryOutcome {
    const model_header = modelHeader(options.model) orelse return .{ .failed = .{ .kind = .unsupported, .message = try std.fmt.allocPrint(ctx.alloc, "Gemini Web does not support model {s}; configure Gemini API or choose a supported Gemini Web model.", .{options.model}) } };
    var arena = std.heap.ArenaAllocator.init(ctx.alloc);
    defer arena.deinit();
    const alloc = arena.allocator();
    const client: Client = .{ .ctx = ctx, .alloc = alloc, .deadline = .init(options.timeout_ms) };
    const cookie = try cookieHeader(alloc, cookies);
    const token_reply = try client.manual(app_url, cookie);
    if (token_reply == .failed) return ownFailure(ctx.alloc, token_reply.failed);
    const token_html = token_reply.body;
    const token = tokenFromHtml(token_html) orelse return .{ .failed = try failure(ctx.alloc, .auth, "Unable to authenticate with Gemini. Make sure you're signed into gemini.google.com in a supported Chromium-based browser.") };
    var uploaded: std.ArrayList([]const u8) = .empty;
    for (options.files) |path| {
        const upload = try uploadFile(client, path, cookie);
        if (upload == .failed) return ownFailure(ctx.alloc, upload.failed);
        try uploaded.append(alloc, upload.body);
    }
    const full_prompt = if (options.youtube_url) |url| if (url.len != 0) try std.fmt.allocPrint(alloc, "{s}\n\nYouTube video: {s}", .{ prompt, url }) else prompt else prompt;
    const payload = try requestPayload(alloc, full_prompt, uploaded.items);
    const form = try std.fmt.allocPrint(alloc, "at={s}&f.req={s}", .{ try encodedForm(alloc, token), try encodedForm(alloc, payload) });
    const headers = [_]plugin.Http.Header{
        .{ .name = "content-type", .value = "application/x-www-form-urlencoded;charset=utf-8" },
        .{ .name = "host", .value = "gemini.google.com" },
        .{ .name = "origin", .value = "https://gemini.google.com" },
        .{ .name = "referer", .value = "https://gemini.google.com/" },
        .{ .name = "x-same-domain", .value = "1" },
        .{ .name = "user-agent", .value = user_agent },
        .{ .name = "cookie", .value = cookie },
        .{ .name = "x-goog-ext-525001261-jspb", .value = model_header },
    };
    const reply = try client.fetch(stream_url, .post, &headers, form, .@"error");
    defer reply.deinit(alloc);
    const raw = try checkedReply(client, reply, false);
    if (raw == .failed) return ownFailure(ctx.alloc, raw.failed);
    const parsed = try parseAnswer(alloc, raw.body);
    if (parsed == .failed) return ownFailure(ctx.alloc, parsed.failed);
    return .{ .answer = try ctx.alloc.dupe(u8, parsed.body) };
}
pub fn queryWithCookies(ctx: *const plugin.Ctx, prompt: []const u8, cookies: []const browser.Cookie, options: Options) anyerror!QueryOutcome {
    return queryInner(ctx, prompt, cookies, options) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory, // Every writer above is an allocator-backed writer.
        else => return err,
    };
}
fn buildSearchPrompt(alloc: Allocator, question: []const u8, options: api.Options) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    try out.writer.print("Search the web and answer the following question. Include source URLs for your claims.\nFormat your response as:\n1. A direct answer to the question\n2. Cited sources as markdown links\n\nQuestion: {s}", .{question});
    if (options.recency != .none) {
        try out.writer.print("\n\nOnly include results from the {s}.", .{switch (options.recency) {
            .none => unreachable,
            .day => "past 24 hours",
            .week => "past week",
            .month => "past month",
            .year => "past year",
        }});
    }
    for ([_]bool{ false, true }) |exclude| {
        var any = false;
        for (options.domains) |domain| {
            if (std.mem.startsWith(u8, domain, "-") != exclude) continue;
            if (!any) try out.writer.writeAll(if (exclude) "\n\nDo not cite sources from: " else "\n\nOnly cite sources from: ") else try out.writer.writeAll(", ");
            try out.writer.writeAll(if (exclude) domain[1..] else domain);
            any = true;
        }
    }
    return out.toOwnedSlice();
}
fn sourceLinks(alloc: Allocator, markdown: []const u8) ![]api.SearchResult {
    var list: std.ArrayList(api.SearchResult) = .empty;
    var cursor: usize = 0;
    while (std.mem.indexOfScalarPos(u8, markdown, cursor, '[')) |start| {
        const close = std.mem.indexOfScalarPos(u8, markdown, start + 1, ']') orelse break;
        cursor = start + 1;
        if (close == start + 1 or close + 2 >= markdown.len or markdown[close + 1] != '(') continue;
        const url_start = close + 2;
        if (!std.mem.startsWith(u8, markdown[url_start..], "http://") and !std.mem.startsWith(u8, markdown[url_start..], "https://")) continue;
        const url_end = std.mem.indexOfScalarPos(u8, markdown, url_start, ')') orelse continue;
        const url = markdown[url_start..url_end];
        if (url.len <= (if (std.mem.startsWith(u8, url, "https://")) @as(usize, 8) else @as(usize, 7))) continue;
        cursor = url_end + 1;
        var seen = false;
        for (list.items) |entry| if (std.mem.eql(u8, entry.url, url)) {
            seen = true;
            break;
        };
        if (seen) continue;
        try list.append(alloc, .{ .title = try alloc.dupe(u8, markdown[start + 1 .. close]), .url = try alloc.dupe(u8, url), .snippet = try alloc.dupe(u8, "") });
    }
    return list.toOwnedSlice(alloc);
}
fn searchInner(ctx: *const plugin.Ctx, settings: ?*const Value, question: []const u8, options: api.Options) !?api.Outcome {
    var state = try available(ctx, settings);
    defer state.deinit();
    switch (state.status) {
        .disabled, .unavailable => return null,
        .invalid_config => return .{ .failed = try failure(ctx.alloc, .invalid_request, state.diagnostic.?.message) },
        .available => {},
    }
    var arena = std.heap.ArenaAllocator.init(ctx.alloc);
    defer arena.deinit();
    const alloc = arena.allocator();
    const prompt = try buildSearchPrompt(alloc, question, options);
    const outcome = try queryWithCookies(ctx, prompt, state.cookies, .{});
    switch (outcome) {
        .failed => |failed| return .{ .failed = failed },
        .answer => |answer| {
            errdefer ctx.alloc.free(answer);
            const staged = try sourceLinks(alloc, answer);
            const results = try ctx.alloc.alloc(api.SearchResult, staged.len);
            var copied: usize = 0;
            errdefer {
                for (results[0..copied]) |result| result.deinit(ctx.alloc);
                ctx.alloc.free(results);
            }
            for (staged, results) |entry, *result| {
                const title = try ctx.alloc.dupe(u8, entry.title);
                errdefer ctx.alloc.free(title);
                const url = try ctx.alloc.dupe(u8, entry.url);
                errdefer ctx.alloc.free(url);
                const snippet = try ctx.alloc.dupe(u8, entry.snippet);
                result.* = .{ .title = title, .url = url, .snippet = snippet };
                copied += 1;
            }
            return .{ .ok = .{ .provider = "gemini", .answer = answer, .results = results } };
        },
    }
}
pub fn search(ctx: *const plugin.Ctx, settings: ?*const Value, question: []const u8, options: api.Options) anyerror!?api.Outcome {
    return searchInner(ctx, settings, question, options) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        else => return err,
    };
}
