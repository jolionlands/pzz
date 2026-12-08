//! The WHATWG URL parser (Node's `new URL(raw)`) for the parts installed Pi
//! plugins observe: validity, scheme, normalized host and the serialized href.
//!
//! Hosts that are not ASCII after percent-decoding need UTS #46 mapping, which
//! PZ does not carry yet; they are refused as invalid rather than guessed.
const std = @import("std");

pub const Error = error{ InvalidUrl, OutOfMemory };

pub const Url = struct {
    scheme: []const u8,
    username: []const u8 = "",
    password: []const u8 = "",
    host: ?[]const u8 = null,
    port: ?u16 = null,
    path: Path,
    query: ?[]const u8 = null,
    fragment: ?[]const u8 = null,

    pub const Path = union(enum) {
        opaque_path: []const u8,
        list: []const []const u8,
    };

    pub fn hostname(self: Url) []const u8 {
        return self.host orelse "";
    }

    pub fn writeProtocol(self: Url, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{s}:", .{self.scheme});
    }

    pub fn writeHost(self: Url, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeAll(self.hostname());
        if (self.port) |port| try w.print(":{d}", .{port});
    }

    pub fn writePathname(self: Url, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self.path) {
            .opaque_path => |text| try w.writeAll(text),
            .list => |segments| for (segments) |segment| {
                try w.writeByte('/');
                try w.writeAll(segment);
            },
        }
    }

    /// The href serializer; the fragment is optional for request targets.
    pub fn writeHref(self: Url, w: *std.Io.Writer, fragment: bool) std.Io.Writer.Error!void {
        try self.writeProtocol(w);
        if (self.host) |host| {
            try w.writeAll("//");
            if (self.username.len != 0 or self.password.len != 0) {
                try w.writeAll(self.username);
                if (self.password.len != 0) try w.print(":{s}", .{self.password});
                try w.writeByte('@');
            }
            try w.writeAll(host);
            if (self.port) |port| try w.print(":{d}", .{port});
        } else switch (self.path) {
            .list => |segments| if (segments.len > 1 and segments[0].len == 0) try w.writeAll("/."),
            .opaque_path => {},
        }
        try self.writePathname(w);
        if (self.query) |query| try w.print("?{s}", .{query});
        if (fragment) if (self.fragment) |frag| try w.print("#{s}", .{frag});
    }

    pub fn hrefAlloc(self: Url, alloc: std.mem.Allocator) error{OutOfMemory}![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        errdefer out.deinit();
        self.writeHref(&out.writer, true) catch return error.OutOfMemory;
        return out.toOwnedSlice();
    }
};

fn special(scheme: []const u8) bool {
    return defaultPort(scheme) != null or std.mem.eql(u8, scheme, "file");
}

fn defaultPort(scheme: []const u8) ?u16 {
    const map = std.StaticStringMap(u16).initComptime(.{
        .{ "http", 80 }, .{ "https", 443 }, .{ "ws", 80 }, .{ "wss", 443 }, .{ "ftp", 21 },
    });
    return map.get(scheme);
}

const Set = enum { c0, fragment, query, special_query, path, userinfo };

fn inSet(set: Set, c: u8) bool {
    if (c < 0x20 or c > 0x7e) return true;
    const fragment = c == ' ' or c == '"' or c == '<' or c == '>' or c == '`';
    const query = c == ' ' or c == '"' or c == '#' or c == '<' or c == '>';
    const path = query or c == '?' or c == '^' or c == '`' or c == '{' or c == '}';
    return switch (set) {
        .c0 => false,
        .fragment => fragment,
        .query => query,
        .special_query => query or c == '\'',
        .path => path,
        .userinfo => path or c == '/' or c == ':' or c == ';' or c == '=' or c == '@' or
            (c >= '[' and c <= '^') or c == '|',
    };
}

fn encode(out: *std.ArrayList(u8), a: std.mem.Allocator, text: []const u8, set: Set) error{OutOfMemory}!void {
    for (text) |c| {
        if (inSet(set, c)) {
            try out.print(a, "%{X:0>2}", .{c});
        } else try out.append(a, c);
    }
}

fn encodeAlloc(a: std.mem.Allocator, text: []const u8, set: Set) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try encode(&out, a, text, set);
    return out.items;
}

/// Parse an absolute URL (no base), as `new URL(raw)` does. Every returned
/// slice is allocated from `a`; pass an arena.
pub fn parse(a: std.mem.Allocator, raw: []const u8) Error!Url {
    var lo: usize = 0;
    var hi = raw.len;
    while (lo < hi and raw[lo] <= 0x20) lo += 1;
    while (hi > lo and raw[hi - 1] <= 0x20) hi -= 1;
    var cleaned: std.ArrayList(u8) = .empty;
    for (raw[lo..hi]) |c| if (c != '\t' and c != '\n' and c != '\r') try cleaned.append(a, c);
    const s: []const u8 = cleaned.items;

    if (s.len == 0 or !std.ascii.isAlphabetic(s[0])) return error.InvalidUrl;
    var i: usize = 1;
    while (i < s.len and (std.ascii.isAlphanumeric(s[i]) or s[i] == '+' or s[i] == '-' or s[i] == '.')) i += 1;
    if (i >= s.len or s[i] != ':') return error.InvalidUrl;
    const scheme = try std.ascii.allocLowerString(a, s[0..i]);
    var rest = s[i + 1 ..];
    var url: Url = .{ .scheme = scheme, .path = .{ .list = &.{} } };

    if (std.mem.eql(u8, scheme, "file")) {
        try parseFile(a, &url, rest);
        return url;
    }
    if (special(scheme)) {
        var j: usize = 0;
        while (j < rest.len and (rest[j] == '/' or rest[j] == '\\')) j += 1;
        rest = try parseAuthority(a, &url, rest[j..], true);
        try parsePathQuery(a, &url, rest, true, true);
        return url;
    }
    if (rest.len >= 2 and rest[0] == '/' and rest[1] == '/') {
        rest = try parseAuthority(a, &url, rest[2..], false);
        try parsePathQuery(a, &url, rest, false, true);
        return url;
    }
    if (rest.len >= 1 and rest[0] == '/') {
        try parsePathQuery(a, &url, rest, false, true);
        return url;
    }
    // Opaque path, then query and fragment.
    const end = std.mem.indexOfAny(u8, rest, "?#") orelse rest.len;
    url.path = .{ .opaque_path = try encodeAlloc(a, rest[0..end], .c0) };
    try parseQueryFragment(a, &url, rest[end..], false);
    return url;
}

/// Returns the remainder after the authority (starting at the path).
fn parseAuthority(a: std.mem.Allocator, url: *Url, text: []const u8, is_special: bool) Error![]const u8 {
    var end: usize = 0;
    while (end < text.len) : (end += 1) {
        const c = text[end];
        if (c == '/' or c == '?' or c == '#' or (is_special and c == '\\')) break;
    }
    var authority = text[0..end];
    if (std.mem.lastIndexOfScalar(u8, authority, '@')) |at| {
        const info = authority[0..at];
        authority = authority[at + 1 ..];
        if (authority.len == 0) return error.InvalidUrl;
        if (std.mem.indexOfScalar(u8, info, ':')) |colon| {
            url.username = try encodeAlloc(a, info[0..colon], .userinfo);
            url.password = try encodeAlloc(a, info[colon + 1 ..], .userinfo);
        } else url.username = try encodeAlloc(a, info, .userinfo);
    }
    var host_text = authority;
    var port_text: ?[]const u8 = null;
    var in_brackets = false;
    for (authority, 0..) |c, k| {
        if (c == '[') in_brackets = true;
        if (c == ']') in_brackets = false;
        if (c == ':' and !in_brackets) {
            host_text = authority[0..k];
            port_text = authority[k + 1 ..];
            break;
        }
    }
    if (host_text.len == 0 and (is_special or port_text != null)) return error.InvalidUrl;
    url.host = try parseHost(a, host_text, is_special);
    if (port_text) |port| {
        if (port.len != 0) {
            var value: u32 = 0;
            for (port) |c| {
                if (!std.ascii.isDigit(c)) return error.InvalidUrl;
                value = value * 10 + (c - '0');
                if (value > 65535) return error.InvalidUrl;
            }
            const number: u16 = @intCast(value);
            url.port = if (defaultPort(url.scheme)) |default| (if (default == number) null else number) else number;
        }
    }
    return text[end..];
}

fn dotSegment(segment: []const u8) enum { none, single, double } {
    if (std.mem.eql(u8, segment, ".") or std.ascii.eqlIgnoreCase(segment, "%2e")) return .single;
    const doubles = [_][]const u8{ "..", ".%2e", "%2e.", "%2e%2e" };
    for (doubles) |d| if (std.ascii.eqlIgnoreCase(segment, d)) return .double;
    return .none;
}

fn parsePathQuery(a: std.mem.Allocator, url: *Url, text: []const u8, is_special: bool, leading: bool) Error!void {
    const end = std.mem.indexOfAny(u8, text, "?#") orelse text.len;
    var raw = text[0..end];
    var segments: std.ArrayList([]const u8) = .empty;
    if (raw.len != 0 or is_special) {
        if (leading and raw.len != 0 and (raw[0] == '/' or (is_special and raw[0] == '\\'))) raw = raw[1..];
        var start: usize = 0;
        var k: usize = 0;
        while (true) : (k += 1) {
            const at_end = k == raw.len;
            const sep = !at_end and (raw[k] == '/' or (is_special and raw[k] == '\\'));
            if (!at_end and !sep) continue;
            const segment = try encodeAlloc(a, raw[start..k], .path);
            switch (dotSegment(raw[start..k])) {
                .double => {
                    if (segments.items.len != 0) _ = segments.pop();
                    if (!sep) try segments.append(a, "");
                },
                .single => if (!sep) try segments.append(a, ""),
                .none => try segments.append(a, segment),
            }
            if (at_end) break;
            start = k + 1;
        }
    }
    url.path = .{ .list = segments.items };
    try parseQueryFragment(a, url, text[end..], is_special);
}

fn parseQueryFragment(a: std.mem.Allocator, url: *Url, text: []const u8, is_special: bool) Error!void {
    var rest = text;
    if (rest.len != 0 and rest[0] == '?') {
        const end = std.mem.indexOfScalar(u8, rest, '#') orelse rest.len;
        url.query = try encodeAlloc(a, rest[1..end], if (is_special) .special_query else .query);
        rest = rest[end..];
    }
    if (rest.len != 0 and rest[0] == '#') url.fragment = try encodeAlloc(a, rest[1..], .fragment);
}

fn parseFile(a: std.mem.Allocator, url: *Url, text: []const u8) Error!void {
    var rest = text;
    if (rest.len >= 2 and (rest[0] == '/' or rest[0] == '\\') and (rest[1] == '/' or rest[1] == '\\')) {
        rest = rest[2..];
        var end: usize = 0;
        while (end < rest.len and rest[end] != '/' and rest[end] != '\\' and rest[end] != '?' and rest[end] != '#') end += 1;
        const host_text = rest[0..end];
        const drive = host_text.len == 2 and std.ascii.isAlphabetic(host_text[0]) and (host_text[1] == ':' or host_text[1] == '|');
        if (drive) {
            url.host = "";
        } else {
            const host = if (host_text.len == 0) "" else try parseHost(a, host_text, true);
            url.host = if (std.mem.eql(u8, host, "localhost")) "" else host;
            rest = rest[end..];
        }
    } else url.host = "";
    try parsePathQuery(a, url, rest, true, true);
}

fn forbiddenHost(c: u8) bool {
    return switch (c) {
        0, '\t', '\n', '\r', ' ', '#', '/', ':', '<', '>', '?', '@', '[', '\\', ']', '^', '|' => true,
        else => false,
    };
}

fn forbiddenDomain(c: u8) bool {
    return forbiddenHost(c) or c <= 0x1f or c == '%' or c == 0x7f;
}

fn parseHost(a: std.mem.Allocator, input: []const u8, is_special: bool) Error![]const u8 {
    if (input.len != 0 and input[0] == '[') {
        if (input[input.len - 1] != ']') return error.InvalidUrl;
        const pieces = try parseIpv6(input[1 .. input.len - 1]);
        var out: std.Io.Writer.Allocating = .init(a);
        writeIpv6(&out.writer, pieces) catch return error.OutOfMemory;
        return out.written();
    }
    if (!is_special) {
        for (input) |c| if (forbiddenHost(c)) return error.InvalidUrl;
        return encodeAlloc(a, input, .c0);
    }
    var decoded: std.ArrayList(u8) = .empty;
    var k: usize = 0;
    while (k < input.len) : (k += 1) {
        if (input[k] == '%' and k + 2 < input.len and std.ascii.isHex(input[k + 1]) and std.ascii.isHex(input[k + 2])) {
            try decoded.append(a, std.fmt.parseInt(u8, input[k + 1 .. k + 3], 16) catch unreachable);
            k += 2;
        } else try decoded.append(a, input[k]);
    }
    for (decoded.items) |c| if (c >= 0x80) return error.InvalidUrl;
    const ascii = try domainToAscii(a, decoded.items);
    for (ascii) |c| if (forbiddenDomain(c)) return error.InvalidUrl;
    if (endsInNumber(ascii)) return parseIpv4(a, ascii);
    return ascii;
}

/// UTS #46 ToASCII for an ASCII domain: lowercase, and every `xn--` label must
/// decode to a non-empty, non-ASCII label without control characters.
fn domainToAscii(a: std.mem.Allocator, domain: []const u8) Error![]const u8 {
    const lower = try std.ascii.allocLowerString(a, domain);
    if (lower.len == 0) return error.InvalidUrl;
    var labels = std.mem.splitScalar(u8, lower, '.');
    while (labels.next()) |label| {
        if (!std.mem.startsWith(u8, label, "xn--")) continue;
        try checkPunycode(label[4..]);
    }
    return lower;
}

fn checkPunycode(input: []const u8) Error!void {
    if (input.len == 0) return error.InvalidUrl;
    const base = 36;
    const tmin = 1;
    const tmax = 26;
    var n: u32 = 128;
    var bias: u32 = 72;
    var i: u32 = 0;
    var count: u32 = 0;
    var non_ascii = false;
    var rest = input;
    if (std.mem.lastIndexOfScalar(u8, input, '-')) |dash| {
        for (input[0..dash]) |c| if (c >= 0x80) return error.InvalidUrl;
        count = @intCast(dash);
        rest = input[dash + 1 ..];
    }
    var k: usize = 0;
    while (k < rest.len) {
        const old_i = i;
        var w: u32 = 1;
        var t_k: u32 = base;
        while (true) : (t_k += base) {
            if (k >= rest.len) return error.InvalidUrl;
            const c = rest[k];
            k += 1;
            const digit: u32 = switch (c) {
                'a'...'z' => c - 'a',
                'A'...'Z' => c - 'A',
                '0'...'9' => c - '0' + 26,
                else => return error.InvalidUrl,
            };
            const step = std.math.mul(u32, digit, w) catch return error.InvalidUrl;
            i = std.math.add(u32, i, step) catch return error.InvalidUrl;
            const t = if (t_k <= bias) tmin else if (t_k >= bias + tmax) tmax else t_k - bias;
            if (digit < t) break;
            w = std.math.mul(u32, w, base - t) catch return error.InvalidUrl;
        }
        count += 1;
        var delta = if (old_i == 0) (i - old_i) / 700 else (i - old_i) / 2;
        delta += delta / count;
        var shift: u32 = 0;
        while (delta > ((base - tmin) * tmax) / 2) : (shift += base) delta /= base - tmin;
        bias = shift + (((base - tmin + 1) * delta) / (delta + 38));
        n = std.math.add(u32, n, i / count) catch return error.InvalidUrl;
        i %= count;
        if (n > 0x10ffff or (n >= 0xd800 and n <= 0xdfff)) return error.InvalidUrl;
        if (n <= 0x9f) return error.InvalidUrl; // C0/C1 controls are disallowed
        non_ascii = true;
        i += 1;
    }
    if (!non_ascii) return error.InvalidUrl;
}

fn endsInNumber(domain: []const u8) bool {
    var parts = domain;
    if (std.mem.endsWith(u8, parts, ".")) {
        if (std.mem.indexOfScalar(u8, parts[0 .. parts.len - 1], '.') == null and parts.len == 1) return false;
        parts = parts[0 .. parts.len - 1];
    }
    const last = if (std.mem.lastIndexOfScalar(u8, parts, '.')) |dot| parts[dot + 1 ..] else parts;
    if (last.len != 0) {
        var digits = true;
        for (last) |c| if (!std.ascii.isDigit(c)) {
            digits = false;
        };
        if (digits) return true;
    }
    return ipv4Number(last) != null;
}

fn ipv4Number(text: []const u8) ?u64 {
    if (text.len == 0) return null;
    var digits = text;
    var radix: u8 = 10;
    if (digits.len >= 2 and digits[0] == '0' and (digits[1] == 'x' or digits[1] == 'X')) {
        digits = digits[2..];
        radix = 16;
    } else if (digits.len >= 2 and digits[0] == '0') {
        digits = digits[1..];
        radix = 8;
    }
    if (digits.len == 0) return 0;
    var value: u64 = 0;
    for (digits) |c| {
        const d = std.fmt.charToDigit(c, radix) catch return null;
        value = std.math.mul(u64, value, radix) catch return std.math.maxInt(u64);
        value = std.math.add(u64, value, d) catch return std.math.maxInt(u64);
    }
    return value;
}

fn parseIpv4(a: std.mem.Allocator, domain: []const u8) Error![]const u8 {
    var text = domain;
    if (std.mem.endsWith(u8, text, ".")) text = text[0 .. text.len - 1];
    var numbers: [4]u64 = undefined;
    var count: usize = 0;
    var parts = std.mem.splitScalar(u8, text, '.');
    while (parts.next()) |part| {
        if (count == 4) return error.InvalidUrl;
        numbers[count] = ipv4Number(part) orelse return error.InvalidUrl;
        count += 1;
    }
    for (numbers[0 .. count - 1]) |n| if (n > 255) return error.InvalidUrl;
    const limit = std.math.pow(u64, 256, 5 - count);
    if (numbers[count - 1] >= limit) return error.InvalidUrl;
    var address: u64 = numbers[count - 1];
    for (numbers[0 .. count - 1], 0..) |n, k| address += n * std.math.pow(u64, 256, 3 - k);
    return std.fmt.allocPrint(a, "{d}.{d}.{d}.{d}", .{
        (address >> 24) & 0xff, (address >> 16) & 0xff, (address >> 8) & 0xff, address & 0xff,
    });
}

fn parseIpv6(input: []const u8) Error![8]u16 {
    var address: [8]u16 = @splat(0);
    var piece: usize = 0;
    var compress: ?usize = null;
    var p: usize = 0;
    if (p < input.len and input[p] == ':') {
        if (p + 1 >= input.len or input[p + 1] != ':') return error.InvalidUrl;
        p += 2;
        piece += 1;
        compress = piece;
    }
    while (p < input.len) {
        if (piece == 8) return error.InvalidUrl;
        if (input[p] == ':') {
            if (compress != null) return error.InvalidUrl;
            p += 1;
            piece += 1;
            compress = piece;
            continue;
        }
        var value: u16 = 0;
        var length: usize = 0;
        while (length < 4 and p < input.len and std.ascii.isHex(input[p])) {
            value = value * 16 + (std.fmt.charToDigit(input[p], 16) catch unreachable);
            p += 1;
            length += 1;
        }
        if (p < input.len and input[p] == '.') {
            if (length == 0) return error.InvalidUrl;
            p -= length;
            if (piece > 6) return error.InvalidUrl;
            var seen: usize = 0;
            while (p < input.len) {
                var v4: ?u16 = null;
                if (seen > 0) {
                    if (input[p] == '.' and seen < 4) p += 1 else return error.InvalidUrl;
                }
                if (p >= input.len or !std.ascii.isDigit(input[p])) return error.InvalidUrl;
                while (p < input.len and std.ascii.isDigit(input[p])) {
                    const number: u16 = input[p] - '0';
                    if (v4) |current| {
                        if (current == 0) return error.InvalidUrl;
                        v4 = current * 10 + number;
                    } else v4 = number;
                    if (v4.? > 255) return error.InvalidUrl;
                    p += 1;
                }
                address[piece] = address[piece] * 0x100 + v4.?;
                seen += 1;
                if (seen == 2 or seen == 4) piece += 1;
            }
            if (seen != 4) return error.InvalidUrl;
            break;
        } else if (p < input.len and input[p] == ':') {
            p += 1;
            if (p >= input.len) return error.InvalidUrl;
        } else if (p < input.len) return error.InvalidUrl;
        address[piece] = value;
        piece += 1;
    }
    if (compress) |c| {
        var swaps = piece - c;
        piece = 7;
        while (piece != 0 and swaps > 0) : ({
            piece -= 1;
            swaps -= 1;
        }) std.mem.swap(u16, &address[piece], &address[c + swaps - 1]);
    } else if (piece != 8) return error.InvalidUrl;
    return address;
}

fn writeIpv6(w: *std.Io.Writer, address: [8]u16) std.Io.Writer.Error!void {
    var best_start: ?usize = null;
    var best_len: usize = 1;
    var k: usize = 0;
    while (k < 8) {
        if (address[k] != 0) {
            k += 1;
            continue;
        }
        var end = k;
        while (end < 8 and address[end] == 0) end += 1;
        if (end - k > best_len) {
            best_start = k;
            best_len = end - k;
        }
        k = end;
    }
    try w.writeByte('[');
    var ignore0 = false;
    k = 0;
    while (k < 8) : (k += 1) {
        if (ignore0 and address[k] == 0) continue;
        ignore0 = false;
        if (best_start == k) {
            try w.writeAll(if (k == 0) "::" else ":");
            ignore0 = true;
            continue;
        }
        try w.print("{x}", .{address[k]});
        if (k != 7) try w.writeByte(':');
    }
    try w.writeByte(']');
}

test "WHATWG URL parse matches Node's URL for the pinned corpus" {
    const alloc = std.testing.allocator;
    const corpus = try std.json.parseFromSlice(std.json.Value, alloc, @embedFile("whatwg_url_reference.json"), .{});
    defer corpus.deinit();
    var checked: usize = 0;
    for (corpus.value.object.get("cases").?.array.items) |case| {
        const raw = case.object.get("raw").?.string;
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const a = arena.allocator();
        errdefer std.debug.print("WHATWG URL case {s}\n", .{raw});
        const ok = case.object.get("ok").?.bool;
        const parsed = parse(a, raw);
        if (!ok) {
            try std.testing.expectError(error.InvalidUrl, parsed);
            checked += 1;
            continue;
        }
        const url = try parsed;
        var out: std.Io.Writer.Allocating = .init(a);
        try url.writeHref(&out.writer, true);
        try std.testing.expectEqualStrings(case.object.get("href").?.string, out.written());
        try std.testing.expectEqualStrings(case.object.get("hostname").?.string, url.hostname());
        out.clearRetainingCapacity();
        try url.writeProtocol(&out.writer);
        try std.testing.expectEqualStrings(case.object.get("protocol").?.string, out.written());
        out.clearRetainingCapacity();
        try url.writeHost(&out.writer);
        try std.testing.expectEqualStrings(case.object.get("host").?.string, out.written());
        out.clearRetainingCapacity();
        try url.writePathname(&out.writer);
        try std.testing.expectEqualStrings(case.object.get("pathname").?.string, out.written());
        try std.testing.expectEqualStrings(case.object.get("username").?.string, url.username);
        try std.testing.expectEqualStrings(case.object.get("password").?.string, url.password);
        checked += 1;
    }
    try std.testing.expectEqual(@as(usize, 139), checked);
}

test "WHATWG URL refuses non-ASCII hosts it cannot map" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.InvalidUrl, parse(arena.allocator(), "https://m\u{fc}nchen.de/"));
    try std.testing.expectError(error.InvalidUrl, parse(arena.allocator(), "https://ex%C3%A9mple.com/"));
}
