//! Allocation-free field selection for previously validated Pi JSON lines.
const std = @import("std");

/// Return the exact event array, even with escaped keys, duplicate fields or a
/// producer that orders the metadata differently. The caller validates first.
pub fn nativeEvents(line: []const u8) ?[]const u8 {
    const kind, const custom, const data = fields(line, &.{ "type", "customType", "data" });
    if (!named(kind, "custom") or !named(custom, "pz.events")) return null;
    const events = fields(data, &.{"events"})[0] orelse return null;
    return if (events[0] == '[') events else null;
}

/// The end (exclusive) of the string that starts at `buf[i]`, a quote.
pub fn skipString(buf: []const u8, i: usize) ?usize {
    var j = i + 1;
    // Search long output spans with the vectorized single-byte scan.
    // A quote is escaped exactly when an odd run of backslashes precedes it.
    while (std.mem.indexOfScalarPos(u8, buf, j, '"')) |at| {
        var start = at;
        while (start > j and buf[start - 1] == '\\') start -= 1;
        if ((at - start) % 2 == 0) return at + 1;
        j = at + 1;
    }
    return null;
}

/// The end of a value in already validated Pi JSON.
fn skipValue(buf: []const u8, i: usize) ?usize {
    if (i >= buf.len) return null;
    switch (buf[i]) {
        '"' => return skipString(buf, i),
        '[', '{' => {
            var depth: usize = 0;
            var j = i;
            while (std.mem.indexOfAnyPos(u8, buf, j, "\"[]{}")) |at| {
                switch (buf[at]) {
                    '"' => j = skipString(buf, at) orelse return null,
                    '[', '{' => {
                        depth += 1;
                        j = at + 1;
                    },
                    else => {
                        depth -= 1;
                        j = at + 1;
                        if (depth == 0) return j;
                    },
                }
            }
            return null;
        },
        else => return std.mem.indexOfAnyPos(u8, buf, i, " \t\r\n,]}") orelse buf.len,
    }
}

/// Walk only immediate children. The raw Pi validator above checks punctuation,
/// nesting and strings, so the cursor needs no allocations or recursive stack.
pub fn takeValue(rest: *[]const u8) ?[]const u8 {
    const raw = std.mem.trimStart(u8, rest.*, " \t\r\n,:");
    const end = skipValue(raw, 0) orelse return null;
    if (end == 0) return null;
    rest.* = raw[end..];
    return raw[0..end];
}

/// Retain the last occurrence of each requested field, as Pi's decoder does.
pub fn fields(token: ?[]const u8, comptime names: []const []const u8) [names.len]?[]const u8 {
    var result: [names.len]?[]const u8 = @splat(null);
    const object = token orelse return result;
    if (object[0] != '{') return result;
    var rest = object[1 .. object.len - 1];
    while (takeValue(&rest)) |key| {
        const value = takeValue(&rest) orelse break;
        inline for (names, 0..) |name, i| {
            if (named(key, name)) result[i] = value;
        }
    }
    return result;
}

pub fn stringBody(token: ?[]const u8) ?[]const u8 {
    const value = token orelse return null;
    if (value[0] != '"') return null;
    return value[1 .. value.len - 1];
}

/// All names and tags used here are ASCII. Only a Unicode escape can
/// spell one of their bytes differently in valid JSON.
pub fn named(token: ?[]const u8, expected: []const u8) bool {
    const raw = stringBody(token) orelse return false;
    if (raw.len == expected.len) return std.mem.eql(u8, raw, expected);
    var i: usize = 0;
    for (expected) |byte| {
        if (i >= raw.len) return false;
        if (raw[i] == '\\') {
            if (raw.len - i < 6 or raw[i + 1] != 'u') return false;
            const code = std.fmt.parseInt(u16, raw[i + 2 .. i + 6], 16) catch return false;
            if (code != byte) return false;
            i += 6;
        } else {
            if (raw[i] != byte) return false;
            i += 1;
        }
    }
    return i == raw.len;
}
