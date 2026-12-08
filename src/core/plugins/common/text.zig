//! Pure JavaScript text operations shared by the Reddit and HN ports.
//! WTF-8 represents JS strings; sanitize only at the model-visible boundary.
const std = @import("std");
const js = @import("../../jstext.zig");
const Allocator = std.mem.Allocator;
const List = std.ArrayListUnmanaged(u8);
pub const Pair = struct { name: []const u8, value: []const u8 };

pub const Point = struct { cp: u21, len: usize };
/// Strict UTF-8 except that surrogate code points are permitted (WTF-8).
pub fn point(s: []const u8) error{InvalidWtf8}!Point {
    if (s.len == 0) return error.InvalidWtf8;
    const n: usize = std.unicode.utf8ByteSequenceLength(s[0]) catch return error.InvalidWtf8;
    if (n > s.len) return error.InvalidWtf8;
    if (n == 1) return .{ .cp = s[0], .len = 1 };
    var cp: u21 = s[0] & switch (n) { 2 => @as(u8, 31), 3 => @as(u8, 15), else => @as(u8, 7) };
    for (s[1..n]) |b| {
        if (b & 0xc0 != 0x80) return error.InvalidWtf8;
        cp = (cp << 6) | (b & 63);
    }
    const min: u21 = switch (n) { 2 => 0x80, 3 => 0x800, else => 0x10000 };
    if (cp < min or cp > 0x10ffff) return error.InvalidWtf8;
    return .{ .cp = cp, .len = n };
}

fn check(s: []const u8) !void {
    // The 8 MiB limit belongs to raw JSON bytes, not decoded/coerced strings.
    // The largest transformation here (percent encoding) needs at most 3x.
    _ = std.math.mul(usize, s.len, 3) catch return error.InputTooLarge;
}

fn put(a: Allocator, out: *List, cp: u21) !void {
    var b: [4]u8 = undefined;
    if (cp >= 0xd800 and cp <= 0xdfff) {
        b[0] = @intCast(0xe0 | (cp >> 12));
        b[1] = @intCast(0x80 | ((cp >> 6) & 63));
        b[2] = @intCast(0x80 | (cp & 63));
        try out.appendSlice(a, b[0..3]);
    } else {
        const n = std.unicode.utf8Encode(cp, &b) catch return error.InvalidWtf8;
        try out.appendSlice(a, b[0..n]);
    }
}

/// Fold separately encoded surrogate pairs, leaving lone surrogates intact.
fn jsPoint(s: []const u8) !Point {
    const p = try point(s);
    if (p.cp >= 0xd800 and p.cp <= 0xdbff and s.len > p.len) {
        const next = try point(s[p.len..]);
        if (next.cp >= 0xdc00 and next.cp <= 0xdfff) return .{
            .cp = 0x10000 + ((p.cp - 0xd800) << 10) + (next.cp - 0xdc00),
            .len = p.len + next.len,
        };
    }
    return p;
}

pub fn trimEnd(s: []const u8) []const u8 {
    var end = s.len;
    while (end > 0) {
        var at = end - 1;
        while (at > 0 and end - at < 4 and s[at] & 0xc0 == 0x80) at -= 1;
        const p = point(s[at..end]) catch break;
        if (p.len != end - at or !js.space(p.cp)) break;
        end = at;
    }
    return s[0..end];
}

pub fn utf16Len(s: []const u8) !usize {
    try check(s);
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const p = try point(s[i..]);
        n += if (p.cp > 0xffff) @as(usize, 2) else 1; // <= bounded input length
        i += p.len;
    }
    return n;
}

pub fn sliceUnits(a: Allocator, s: []const u8, cap: usize) ![]u8 {
    try check(s);
    var out: List = .empty;
    errdefer out.deinit(a);
    var units: usize = 0;
    var i: usize = 0;
    while (i < s.len and units < cap) {
        const p = try point(s[i..]);
        if (p.cp > 0xffff and cap - units == 1) {
            try put(a, &out, 0xd800 + ((p.cp - 0x10000) >> 10));
            break;
        }
        try out.appendSlice(a, s[i..][0..p.len]);
        units += if (p.cp > 0xffff) @as(usize, 2) else 1;
        i += p.len;
    }
    return out.toOwnedSlice(a);
}

fn sliceIndex(index: f64, length: usize) usize {
    if (std.math.isNan(index)) return 0;
    const len: f64 = @floatFromInt(length);
    const n = @trunc(index);
    if (n < 0) return if (n <= -len) 0 else @intFromFloat(len + n);
    return if (n >= len) length else @intFromFloat(n);
}

/// String.prototype.slice(start, end), including negative UTF-16 indices.
pub fn sliceRange(a: Allocator, s: []const u8, start: f64, end: f64) ![]u8 {
    const length = try utf16Len(s);
    const from = sliceIndex(start, length);
    const to = sliceIndex(end, length);
    var out: List = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    var units: usize = 0;
    while (i < s.len and units < to and from < to) {
        const p = try point(s[i..]);
        const n: usize = if (p.cp > 0xffff) 2 else 1;
        if (units >= from and units + n <= to) {
            try out.appendSlice(a, s[i..][0..p.len]);
        } else if (p.cp > 0xffff) {
            if (units >= from and units < to) try put(a, &out, 0xd800 + ((p.cp - 0x10000) >> 10));
            if (units + 1 >= from and units + 1 < to) try put(a, &out, 0xdc00 + ((p.cp - 0x10000) & 1023));
        }
        units += n;
        i += p.len;
    }
    return out.toOwnedSlice(a);
}

fn unicodeString(a: Allocator, s: []const u8, replace: bool) ![]u8 {
    // Sanitized output can exceed the response-body cap (e.g. per-line indent).
    _ = std.math.mul(usize, s.len, 3) catch return error.InputTooLarge;
    var out: List = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    while (i < s.len) {
        const p = try jsPoint(s[i..]);
        i += p.len;
        if (p.cp >= 0xd800 and p.cp <= 0xdfff) {
            if (replace) try put(a, &out, 0xfffd);
        } else try put(a, &out, p.cp);
    }
    return out.toOwnedSlice(a);
}

pub fn sanitize(a: Allocator, s: []const u8) ![]u8 {
    return unicodeString(a, s, false);
}

pub fn collapseWs(a: Allocator, s: []const u8) ![]u8 {
    try check(s);
    var out: List = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    var was_space = false;
    while (i < s.len) {
        const p = try point(s[i..]);
        const is_space = js.space(p.cp);
        if (is_space) {
            if (!was_space) try out.append(a, ' ');
        } else try out.appendSlice(a, s[i..][0..p.len]);
        was_space = is_space;
        i += p.len;
    }
    return out.toOwnedSlice(a);
}

fn encode(a: Allocator, s: []const u8, form_mode: bool) ![]u8 {
    try check(s);
    var out: List = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    while (i < s.len) {
        var p = try jsPoint(s[i..]);
        i += p.len;
        if (p.cp >= 0xd800 and p.cp <= 0xdfff) {
            if (!form_mode) return error.UriMalformed;
            p.cp = 0xfffd;
        }
        var bytes: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(p.cp, &bytes) catch return error.InvalidWtf8;
        for (bytes[0..n]) |b| {
            const safe = std.ascii.isAlphanumeric(b) or std.mem.indexOfScalar(u8, if (form_mode) "*-._" else "-_.!~*'()", b) != null;
            if (safe) {
                try out.append(a, b);
            } else if (form_mode and b == ' ') {
                try out.append(a, '+');
            } else {
                const hex = "0123456789ABCDEF";
                try out.appendSlice(a, &.{ '%', hex[b >> 4], hex[b & 15] });
            }
        }
    }
    return out.toOwnedSlice(a);
}

pub fn encodeURIComponent(a: Allocator, s: []const u8) ![]u8 { return encode(a, s, false); }

/// URLSearchParams.set: names are USV strings, replacing a value keeps its slot.
pub const FormBuilder = struct {
    pairs: std.ArrayListUnmanaged(Pair) = .empty,
    bytes: usize = 0,
    pub fn deinit(self: *FormBuilder, a: Allocator) void {
        for (self.pairs.items) |p| { a.free(p.name); a.free(p.value); }
        self.pairs.deinit(a);
        self.* = .{};
    }
    pub fn set(self: *FormBuilder, a: Allocator, name: []const u8, value: []const u8) !void {
        try check(name);
        try check(value);
        const key = try unicodeString(a, name, true);
        defer a.free(key);
        const val = try unicodeString(a, value, true);
        errdefer a.free(val);
        for (self.pairs.items) |*p| {
            if (!std.mem.eql(u8, p.name, key)) continue;
            const size = std.math.add(usize, self.bytes - p.value.len, val.len) catch return error.InputTooLarge;
            a.free(p.value);
            p.value = val;
            self.bytes = size;
            return;
        }
        if (self.pairs.items.len >= 1024) return error.InputTooLarge;
        const key_size = std.math.add(usize, self.bytes, key.len) catch return error.InputTooLarge;
        const size = std.math.add(usize, key_size, val.len) catch return error.InputTooLarge;
        const owned_key = try a.dupe(u8, key);
        errdefer a.free(owned_key);
        try self.pairs.append(a, .{ .name = owned_key, .value = val });
        self.bytes = size;
    }
    pub fn finish(self: *const FormBuilder, a: Allocator) ![]u8 {
        var out: List = .empty;
        errdefer out.deinit(a);
        for (self.pairs.items, 0..) |p, index| {
            const key = try encode(a, p.name, true);
            defer a.free(key);
            const val = try encode(a, p.value, true);
            defer a.free(val);
            if (index != 0) try out.append(a, '&');
            try out.appendSlice(a, key);
            try out.append(a, '=');
            try out.appendSlice(a, val);
        }
        return out.toOwnedSlice(a);
    }
};

pub fn form(a: Allocator, pairs: []const Pair) ![]u8 {
    var builder: FormBuilder = .{};
    defer builder.deinit(a);
    for (pairs) |p| try builder.set(a, p.name, p.value);
    return builder.finish(a);
}

pub fn ageRelative(a: Allocator, now_ms: f64, unix: f64) ![]u8 {
    const sec = @floor((now_ms - unix * 1000) / 1000);
    const min = @floor(sec / 60);
    const hr = @floor(min / 60);
    const day = @floor(hr / 24);
    const mo = @floor(day / 30);
    const units = [_]struct { value: f64, limit: f64, suffix: []const u8 }{
        .{ .value = sec, .limit = 60, .suffix = "s" }, .{ .value = min, .limit = 60, .suffix = "m" },
        .{ .value = hr, .limit = 48, .suffix = "h" }, .{ .value = day, .limit = 30, .suffix = "d" },
        .{ .value = mo, .limit = 12, .suffix = "mo" },
    };
    var value = @floor(mo / 12);
    var suffix: []const u8 = "y";
    for (units) |u| { if (u.value < u.limit) { value = u.value; suffix = u.suffix; break; } }
    var buf: [64]u8 = undefined;
    const number = if (std.math.isNan(value)) "NaN" else try js.numberText(&buf, value);
    return std.fmt.allocPrint(a, "{s}{s} ago", .{ number, suffix });
}

fn replaceAll(a: Allocator, s: []const u8, needle: []const u8, replacement: []const u8, insensitive: bool) ![]u8 {
    var out: List = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    while (i < s.len) {
        const match = s.len - i >= needle.len and (if (insensitive) std.ascii.eqlIgnoreCase(s[i..][0..needle.len], needle) else std.mem.eql(u8, s[i..][0..needle.len], needle));
        if (match) { try out.appendSlice(a, replacement); i += needle.len; }
        else { try out.append(a, s[i]); i += 1; }
    }
    return out.toOwnedSlice(a);
}

/// HN's ordered regex passes, deliberately NOT an HTML decoder or Markdown parser.
pub fn stripHtml(a: Allocator, s: []const u8) ![]u8 {
    try check(s);
    const paras = try replaceAll(a, s, "<p>", "\n\n", true);
    defer a.free(paras);
    var breaks: List = .empty;
    defer breaks.deinit(a);
    var i: usize = 0;
    while (i < paras.len) {
        if (paras.len - i >= 3 and std.ascii.eqlIgnoreCase(paras[i..][0..3], "<br")) {
            var end = i + 3;
            while (end < paras.len) {
                const p = try point(paras[end..]);
                if (!js.space(p.cp)) break;
                end += p.len;
            }
            if (end < paras.len and paras[end] == '/') end += 1;
            if (end < paras.len and paras[end] == '>') { try breaks.append(a, '\n'); i = end + 1; continue; }
        }
        try breaks.append(a, paras[i]);
        i += 1;
    }
    var tags: List = .empty;
    defer tags.deinit(a);
    i = 0;
    var no_closer = false;
    while (i < breaks.items.len) {
        if (breaks.items[i] == '<' and !no_closer) {
            if (std.mem.indexOfScalarPos(u8, breaks.items, i + 1, '>')) |end| { i = end + 1; continue; }
            no_closer = true; // regex cannot match any later '<'; no quadratic rescans
        }
        try tags.append(a, breaks.items[i]);
        i += 1;
    }
    var result = try tags.toOwnedSlice(a);
    defer a.free(result);
    const passes = [_]Pair{
        .{ .name = "&amp;", .value = "&" }, .{ .name = "&lt;", .value = "<" }, .{ .name = "&gt;", .value = ">" },
        .{ .name = "&quot;", .value = "\"" }, .{ .name = "&#x27;", .value = "'" }, .{ .name = "&#x2F;", .value = "/" },
    };
    for (passes, 0..) |p, index| {
        const next = try replaceAll(a, result, p.name, p.value, index == 5);
        a.free(result);
        result = next;
    }
    return a.dupe(u8, js.trim(result));
}

pub fn commentBody(a: Allocator, s: []const u8) ![]u8 {
    try check(s);
    var out: List = .empty;
    defer out.deinit(a);
    var run: usize = 0;
    for (s) |b| {
        if (b == '\n') { run += 1; if (run > 2) continue; } else run = 0;
        try out.append(a, b);
    }
    return a.dupe(u8, js.trim(out.items));
}

pub fn preview(a: Allocator, s: []const u8) ![]u8 {
    const collapsed = try collapseWs(a, s);
    defer a.free(collapsed);
    const trimmed = js.trim(collapsed);
    const cut = try sliceUnits(a, trimmed, 300);
    errdefer a.free(cut);
    if (try utf16Len(trimmed) <= 300) return cut;
    const result = try std.mem.concat(a, u8, &.{ cut, "…" });
    a.free(cut);
    return result;
}
