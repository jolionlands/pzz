//! Ordered matching ladder characterized against pi-apply-patch 0.1.1.
const std = @import("std");

pub fn whitespace(cp: u21) bool {
    return switch (cp) {
        0x9...0xd, 0x20, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000, 0xfeff => true,
        else => false,
    };
}

pub fn trim(text: []const u8) []const u8 {
    var first: usize = text.len;
    var last: usize = 0;
    var offset: usize = 0;
    while (offset < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[offset]) catch 1;
        const end = @min(offset + len, text.len);
        const cp = std.unicode.utf8Decode(text[offset..end]) catch text[offset];
        if (!whitespace(cp)) {
            first = @min(first, offset);
            last = end;
        }
        offset = end;
    }
    return if (first == text.len) text[0..0] else text[first..last];
}

fn trimEnd(text: []const u8) []const u8 {
    const end = trim(text);
    if (end.len == 0) return text[0..0];
    const offset = @intFromPtr(end.ptr) - @intFromPtr(text.ptr);
    return text[0 .. offset + end.len];
}

fn mapped(cp: u21) ?u21 {
    return switch (cp) {
        0x200b...0x200f, 0xfeff, 0x2060 => null,
        0x2018, 0x2019, 0x201a, 0x2039, 0x203a => '\'',
        0x201c, 0x201d, 0x201e, 0xab, 0xbb => '"',
        0x2010...0x2015, 0x2212 => '-',
        0xa0, 0x2002...0x200a, 0x202f, 0x205f, 0x3000 => ' ',
        0x2024, 0xff0e => '.',
        0xff0c => ',',
        else => cp,
    };
}

fn unescape(alloc: std.mem.Allocator, text: []const u8) ![]u8 {
    var result: std.ArrayListUnmanaged(u8) = .empty;
    errdefer result.deinit(alloc);
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] == '\\' and i + 1 < text.len) {
            const replacement: ?u8 = switch (text[i + 1]) {
                'n' => '\n',
                't' => '\t',
                'r' => '\r',
                '\'', '"', '`', '\\', '\n', '$' => text[i + 1],
                else => null,
            };
            if (replacement) |byte| {
                try result.append(alloc, byte);
                i += 1;
                continue;
            }
        }
        try result.append(alloc, text[i]);
    }
    return result.toOwnedSlice(alloc);
}

pub fn normalized(alloc: std.mem.Allocator, text: []const u8, collapse: bool) ![]u8 {
    var result: std.ArrayListUnmanaged(u8) = .empty;
    errdefer result.deinit(alloc);
    var iter = (try std.unicode.Utf8View.init(text)).iterator();
    var pending_space = false;
    while (iter.nextCodepoint()) |raw_cp| {
        const cp = mapped(raw_cp) orelse continue;
        if (collapse and whitespace(cp)) {
            pending_space = result.items.len != 0;
            continue;
        }
        if (pending_space) {
            try result.append(alloc, ' ');
            pending_space = false;
        }
        var bytes: [4]u8 = undefined;
        const len = try std.unicode.utf8Encode(cp, &bytes);
        try result.appendSlice(alloc, bytes[0..len]);
    }
    return result.toOwnedSlice(alloc);
}

const Comparison = enum { exact, trim_end, trim, unescaped, confusable, whitespace };

fn same(alloc: std.mem.Allocator, a: []const u8, b: []const u8, comparison: Comparison) !bool {
    switch (comparison) {
        .exact => return std.mem.eql(u8, a, b),
        .trim_end => return std.mem.eql(u8, trimEnd(a), trimEnd(b)),
        .trim => return std.mem.eql(u8, trim(a), trim(b)),
        .unescaped, .confusable, .whitespace => {
            const pattern = if (comparison == .unescaped) try unescape(alloc, b) else null;
            defer if (pattern) |owned| alloc.free(owned);
            const na = try normalized(alloc, a, comparison == .whitespace);
            defer alloc.free(na);
            const nb = try normalized(alloc, pattern orelse b, comparison == .whitespace);
            defer alloc.free(nb);
            return std.mem.eql(u8, trim(na), trim(nb));
        },
    }
}

fn indent(text: []const u8) usize {
    const trimmed = trim(text);
    if (trimmed.len == 0) return 0;
    return @intFromPtr(trimmed.ptr) - @intFromPtr(text.ptr);
}

fn indentMatch(alloc: std.mem.Allocator, window: []const []const u8, pattern: []const []const u8) !bool {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const left = try a.alloc([]const u8, window.len);
    const right = try a.alloc([]const u8, pattern.len);
    var left_indent: usize = std.math.maxInt(usize);
    var right_indent: usize = std.math.maxInt(usize);
    for (window, pattern, 0..) |line, target, i| {
        left[i] = try normalized(a, line, false);
        right[i] = try normalized(a, target, false);
        if (trim(left[i]).len != 0) left_indent = @min(left_indent, indent(left[i]));
        if (trim(right[i]).len != 0) right_indent = @min(right_indent, indent(right[i]));
    }
    for (left, right) |line, target| {
        const l = if (trim(line).len == 0) line else line[left_indent..];
        const r = if (trim(target).len == 0) target else target[right_indent..];
        if (!std.mem.eql(u8, l, r)) return false;
    }
    return true;
}

fn utf16(alloc: std.mem.Allocator, text: []const u8) ![]u16 {
    var units: std.ArrayListUnmanaged(u16) = .empty;
    errdefer units.deinit(alloc);
    var iter = (try std.unicode.Utf8View.init(text)).iterator();
    while (iter.nextCodepoint()) |cp| {
        if (cp < 0x10000) {
            try units.append(alloc, @intCast(cp));
        } else {
            const value = cp - 0x10000;
            try units.append(alloc, @intCast(0xd800 + (value >> 10)));
            try units.append(alloc, @intCast(0xdc00 + (value & 0x3ff)));
        }
    }
    return units.toOwnedSlice(alloc);
}

fn similarity(alloc: std.mem.Allocator, left: []const u8, right: []const u8) !f64 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const left_norm = try normalized(a, left, false);
    const right_norm = try normalized(a, right, false);
    const x = try utf16(a, trim(left_norm));
    const y = try utf16(a, trim(right_norm));
    const max_len = @max(x.len, y.len);
    if (max_len == 0) return 1;
    var previous = try a.alloc(usize, x.len + 1);
    var current = try a.alloc(usize, x.len + 1);
    for (previous, 0..) |*value, i| value.* = i;
    for (y, 0..) |yc, j| {
        current[0] = j + 1;
        for (x, 0..) |xc, i| {
            current[i + 1] = @min(@min(current[i] + 1, previous[i + 1] + 1), previous[i] + @as(usize, @intFromBool(xc != yc)));
        }
        std.mem.swap([]usize, &previous, &current);
    }
    return 1 - @as(f64, @floatFromInt(previous[x.len])) / @as(f64, @floatFromInt(max_len));
}

pub fn seek(alloc: std.mem.Allocator, lines: []const []const u8, pattern: []const []const u8, start: usize, eof: bool) !?usize {
    if (pattern.len == 0) return start;
    if (pattern.len > lines.len) return null;
    const last = lines.len - pattern.len;
    const first = if (eof) last else start;
    if (first > last) return null;
    for (std.enums.values(Comparison)) |comparison| {
        var i = first;
        while (i <= last) : (i += 1) {
            var equal = true;
            for (pattern, 0..) |target, p| {
                if (!try same(alloc, lines[i + p], target, comparison)) {
                    equal = false;
                    break;
                }
            }
            if (equal) return i;
        }
    }
    var i = first;
    while (i <= last) : (i += 1) {
        if (try indentMatch(alloc, lines[i .. i + pattern.len], pattern)) return i;
    }
    var best_index: ?usize = null;
    var best_score: f64 = -1;
    i = first;
    while (i <= last) : (i += 1) {
        var score: f64 = 0;
        for (pattern, 0..) |target, p| score += try similarity(alloc, lines[i + p], target);
        score /= @floatFromInt(pattern.len);
        if (score > best_score) {
            best_score = score;
            best_index = i;
        }
    }
    return if (best_score >= 0.8) best_index else null;
}

test "apply_patch matching chooses exact before fuzzy and preserves EOF search" {
    const alloc = std.testing.allocator;
    const lines = [_][]const u8{ "abcdefghijk0", "abcdefghijkx", "abcdefghijky" };
    try std.testing.expectEqual(@as(?usize, 2), try seek(alloc, &lines, &.{"abcdefghijky"}, 0, false));
    try std.testing.expectEqual(@as(?usize, 2), try seek(alloc, &lines, &.{"abcdefghijkx"}, 0, true));
    try std.testing.expectEqual(@as(?usize, null), try seek(alloc, &lines, &.{"unrelated"}, 0, false));
}

test "apply_patch single angle quotes match apostrophes and reject double quotes" {
    const alloc = std.testing.allocator;
    const lines = [_][]const u8{"\u{2039}a\u{203a}"};
    try std.testing.expectEqual(@as(?usize, 0), try seek(alloc, &lines, &.{"'a'"}, 0, false));
    try std.testing.expectEqual(@as(?usize, null), try seek(alloc, &lines, &.{"\"a\""}, 0, false));
}

test "apply_patch matching property exact always wins over earlier fuzzy candidates" {
    try (@import("zcheck")).check(struct {
        fn prop(args: struct { bytes: [24]u8, slot: u8 }) bool {
            var target: [24]u8 = undefined;
            for (args.bytes, 0..) |byte, i| target[i] = 'a' + byte % 26;
            var decoy = target;
            decoy[0] = '#';
            var lines: [8][]const u8 = @splat(&decoy);
            const chosen: usize = args.slot % lines.len;
            lines[chosen] = &target;
            const found = seek(std.testing.allocator, &lines, &.{&target}, 0, false) catch |err| {
                std.debug.print("apply_patch exact matching property error: {s}\n", .{@errorName(err)});
                return false;
            };
            return found != null and found.? == chosen;
        }
    }.prop, .{ .iterations = 200 });
}
