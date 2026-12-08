//! Pi workflow result interpretation over borrowed transport data.
const std = @import("std");
const workflow = @import("workflow.zig");
const truncate = @import("../tools/truncate.zig");

pub const Input = struct {
    is_error: bool,
    text: []const u8,
    content_json: ?[]const u8,
    details_json: ?[]const u8,
};

pub const Adapted = struct {
    text: []u8,
    details_json: []u8,
    is_error: bool,
    truncation: ?truncate.TruncMeta,

    pub fn deinit(self: *Adapted, allocator: std.mem.Allocator) void {
        allocator.free(self.text);
        allocator.free(self.details_json);
    }
};

pub const Error = error{ OutOfMemory, MalformedResponse };

/// Borrows input, returns two independent owned buffers. Only output text is bounded.
pub fn adapt(allocator: std.mem.Allocator, name: workflow.Name, input: Input, max_bytes: usize) Error!Adapted {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const content: ?std.json.Value = if (input.content_json) |bytes| try parse(a, bytes) else null;
    var details: ?std.json.Value = if (input.details_json) |bytes| try parse(a, bytes) else null;
    var joined: std.ArrayList(u8) = .empty;
    var count: usize = 0;
    if (content) |blocks| if (blocks == .array) {
        for (blocks.array.items) |block| {
            if (block != .object) continue;
            const kind = block.object.get("type") orelse continue;
            if (kind != .string or !std.mem.eql(u8, kind.string, "text")) continue;
            const body = block.object.get("text") orelse continue;
            if (body != .string) continue;
            if (count != 0) try joined.append(a, '\n');
            try joined.appendSlice(a, body.string);
            count += 1;
        }
    };
    if (details == null and count == 1) details = try fallback(a, joined.items);

    var failed = input.is_error;
    var full: []const u8 = joined.items;
    if (input.is_error) {
        // Manager has already normalized a JSON-RPC error and owns its diagnostic.
        if (input.content_json == null and input.details_json == null and input.text.len != 0) {
            full = input.text;
        } else if (full.len == 0) {
            full = if (details) |value| switch (value) {
                .null => "tool failed",
                else => try errorText(a, value),
            } else "tool failed";
        }
    } else if (details != null and (try applicationError(name, details.?))) {
        failed = true;
        full = try errorText(a, details.?);
    } else if (count == 0) {
        const value = details orelse return error.MalformedResponse;
        full = try std.json.Stringify.valueAlloc(a, value, .{});
    }
    // Pi's details ?? {} coalesces null only after precedence/diagnostic/synthesis.
    const detail_bytes: []const u8 = if (details) |value| switch (value) {
        .null => "{}",
        else => try std.json.Stringify.valueAlloc(a, value, .{}),
    } else "{}";
    const slice = truncate.apply(full, max_bytes);
    const text = try allocator.dupe(u8, slice.chunk);
    errdefer allocator.free(text);
    const owned_details = try allocator.dupe(u8, detail_bytes);
    return .{ .text = text, .details_json = owned_details, .is_error = failed, .truncation = slice.meta };
}

/// Bound every value, including unknown fields, before recursive JSON serialization.
pub fn bounded(value: std.json.Value, depth: usize) bool {
    if (depth > 32) return false;
    switch (value) {
        .array => |items| for (items.items) |item| {
            if (!bounded(item, depth + 1)) return false;
        },
        .object => |object| for (object.values()) |item| {
            if (!bounded(item, depth + 1)) return false;
        },
        else => {},
    }
    return true;
}

fn parse(allocator: std.mem.Allocator, bytes: []const u8) Error!std.json.Value {
    const value = std.json.parseFromSliceLeaky(std.json.Value, allocator, bytes, .{ .allocate = .alloc_always, .parse_numbers = false, .duplicate_field_behavior = .use_last }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.MalformedResponse,
    };
    if (!bounded(value, 0)) return error.MalformedResponse;
    return value;
}

fn fallback(allocator: std.mem.Allocator, bytes: []const u8) Error!?std.json.Value {
    const value = std.json.parseFromSliceLeaky(std.json.Value, allocator, bytes, .{ .allocate = .alloc_always, .parse_numbers = false, .duplicate_field_behavior = .use_last }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SyntaxError, error.UnexpectedEndOfInput => return null,
        else => return error.MalformedResponse,
    };
    if (!bounded(value, 0)) return error.MalformedResponse;
    return value;
}

fn errorText(allocator: std.mem.Allocator, value: std.json.Value) Error![]const u8 {
    return if (value == .string) value.string else try std.json.Stringify.valueAlloc(allocator, value, .{});
}

fn applicationError(name: workflow.Name, details: std.json.Value) error{MalformedResponse}!bool {
    if (details != .object) return false;
    if (details.object.get("error")) |value| if (truthy(value)) return true;
    if (details.object.get("ok")) |value| if (value == .bool and !value.bool) return true;
    if (name == .subagent_batch) {
        const submitted = details.object.get("submitted") orelse return false;
        const rejected = details.object.get("rejected") orelse return false;
        if (!numericZero(submitted)) return false;
        try validateNumber(rejected);
        return numberPositive(rejected);
    }
    return false;
}

/// JSON objects cannot contain callable methods. An own toString shadows the
/// inherited method and makes primitive conversion throw. Array stringification
/// visits every element, including nested/multiple elements; object conversion
/// does not visit unrelated property values.
fn validateNumber(value: std.json.Value) error{MalformedResponse}!void {
    switch (value) {
        .object => |object| {
            if (object.contains("toString")) return error.MalformedResponse;
        },
        .array => |array| for (array.items) |item| {
            try validateNumber(item);
        },
        else => {},
    }
}

fn numericZero(value: std.json.Value) bool {
    return switch (value) {
        .integer => |n| n == 0,
        .float => |n| n == 0,
        .number_string => |n| (std.fmt.parseFloat(f64, n) catch return false) == 0,
        else => false,
    };
}

fn truthy(value: std.json.Value) bool {
    return switch (value) {
        .null => false,
        .bool => |b| b,
        .integer => |n| n != 0,
        .float => |n| n != 0 and !std.math.isNan(n),
        .number_string => |n| blk: {
            const number = std.fmt.parseFloat(f64, n) catch break :blk false;
            break :blk number != 0 and !std.math.isNan(number);
        },
        .string => |s| s.len != 0,
        .array, .object => true,
    };
}

/// JSON-value Number(rejected)>0, including array-to-string coercion. No JS runtime.
fn numberPositive(value: std.json.Value) bool {
    return switch (value) {
        .null, .object => false,
        .bool => |b| b,
        .integer => |n| n > 0,
        .float => |n| n > 0,
        .number_string => |s| (std.fmt.parseFloat(f64, s) catch return false) > 0,
        .string => |s| stringPositive(s),
        .array => |array| if (array.items.len == 1) arrayPositive(array.items[0]) else false,
    };
}

fn arrayPositive(value: std.json.Value) bool {
    // Array's ToString emits true/false rather than numeric booleans.
    return switch (value) {
        .bool => false,
        else => numberPositive(value),
    };
}

fn stringPositive(raw: []const u8) bool {
    const s = trimNumber(raw);
    if (s.len == 0) return false;
    if (std.mem.eql(u8, s, "Infinity") or std.mem.eql(u8, s, "+Infinity")) return true;
    // Number accepts unsigned hex/binary/octal forms, not signed radix prefixes.
    if (s.len > 2 and s[0] == '0') {
        const radix: u8 = switch (s[1]) { 'x', 'X' => 16, 'b', 'B' => 2, 'o', 'O' => 8, else => 0 };
        if (radix != 0) {
            var positive = false;
            for (s[2..]) |c| {
                const digit: u8 = switch (c) { '0'...'9' => c - '0', 'a'...'f' => c - 'a' + 10, 'A'...'F' => c - 'A' + 10, else => return false };
                if (digit >= radix) return false;
                positive = positive or digit != 0;
            }
            return positive;
        }
    }
    // Validate ECMAScript's decimal grammar before parseFloat's broader native syntax.
    var i: usize = 0;
    if (s[i] == '+' or s[i] == '-') i += 1;
    var digits: usize = 0;
    while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) digits += 1;
    if (i < s.len and s[i] == '.') {
        i += 1;
        while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) digits += 1;
    }
    if (digits == 0) return false;
    if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
        i += 1;
        if (i < s.len and (s[i] == '+' or s[i] == '-')) i += 1;
        const start = i;
        while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) {}
        if (i == start) return false;
    }
    if (i != s.len) return false;
    return (std.fmt.parseFloat(f64, s) catch return false) > 0;
}

fn trimNumber(raw: []const u8) []const u8 {
    var start: usize = 0;
    var end = raw.len;
    while (start < end) {
        const len = whitespace(raw[start..end]);
        if (len == 0) break;
        start += len;
    }
    while (start < end) {
        var pos = end - 1;
        while (pos > start and (raw[pos] & 0xc0) == 0x80) pos -= 1;
        if (whitespace(raw[pos..end]) != end - pos) break;
        end = pos;
    }
    return raw[start..end];
}

fn whitespace(s: []const u8) usize {
    if (s.len == 0) return 0;
    if (s[0] == ' ' or (s[0] >= 9 and s[0] <= 13)) return 1;
    const spaces = [_][]const u8{ "\xc2\xa0", "\xe1\x9a\x80", "\xe2\x80\x80", "\xe2\x80\x81", "\xe2\x80\x82", "\xe2\x80\x83", "\xe2\x80\x84", "\xe2\x80\x85", "\xe2\x80\x86", "\xe2\x80\x87", "\xe2\x80\x88", "\xe2\x80\x89", "\xe2\x80\x8a", "\xe2\x80\xa8", "\xe2\x80\xa9", "\xe2\x80\xaf", "\xe2\x81\x9f", "\xe3\x80\x80", "\xef\xbb\xbf" };
    for (spaces) |space| if (std.mem.startsWith(u8, s, space)) return space.len;
    return 0;
}
