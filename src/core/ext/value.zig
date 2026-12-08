//! Bounded JSON payloads, independent of every provider dialect. Allocations use a request arena.
const std = @import("std");
const args = @import("../tools/pi_args.zig");
pub const Value = std.json.Value;
pub const max_bytes = 16 * 1024 * 1024;
pub const max_depth = 64;
pub const max_values = 65536;

pub fn parse(a: std.mem.Allocator, text: []const u8) !Value {
    if (text.len > max_bytes) return error.ExtPayloadTooLarge;
    var depth: usize = 0;
    var quoted = false;
    var escaped = false;
    for (text) |byte| {
        if (quoted) {
            if (escaped) escaped = false else if (byte == '\\') escaped = true else if (byte == '"') quoted = false;
            continue;
        }
        switch (byte) {
            '"' => quoted = true,
            '{', '[' => {
                depth += 1;
                if (depth > max_depth) return error.ExtPayloadTooDeep;
            },
            '}', ']' => depth -|= 1,
            else => {},
        }
    }
    const v = try std.json.parseFromSliceLeaky(Value, a, text, .{
        .parse_numbers = false, .duplicate_field_behavior = .use_last, .allocate = .alloc_always,
    });
    try check(v);
    return v;
}

const Budget = struct {
    remaining: usize = max_values,
    bytes: usize = max_bytes,
    fn text(self: *Budget, s: []const u8) !void {
        if (s.len > self.bytes) return error.ExtPayloadTooLarge;
        self.bytes -= s.len;
    }
    fn visit(self: *Budget, v: Value, depth: usize) anyerror!void {
        if (depth > max_depth) return error.ExtPayloadTooDeep;
        if (self.remaining == 0) return error.ExtPayloadTooLarge;
        self.remaining -= 1;
        switch (v) {
            .string, .number_string => |s| try self.text(s),
            .object => |m| for (m.keys(), m.values()) |k, child| {
                try self.text(k);
                try self.visit(child, depth + 1);
            },
            .array => |arr| for (arr.items) |child| try self.visit(child, depth + 1),
            else => {},
        }
    }
};
pub fn check(v: Value) !void {
    var budget: Budget = .{};
    try budget.visit(v, 0);
}

/// Object spread: copy the map, but share its property values (Pi's shallow copy).
pub fn spread(a: std.mem.Allocator, original: Value) !std.json.ObjectMap {
    var out: std.json.ObjectMap = .empty;
    switch (original) {
        .object => |m| for (m.keys(), m.values()) |k, v| try out.put(a, k, v),
        .array => |arr| for (arr.items, 0..) |v, i| try out.put(a, try std.fmt.allocPrint(a, "{d}", .{i}), v),
        else => {},
    }
    return out;
}

/// JSON.stringify, including JS own-key enumeration and Number::toString.
pub fn stringify(a: std.mem.Allocator, v: Value) ![]u8 {
    try check(v);
    var raw: std.Io.Writer.Allocating = .init(a);
    defer raw.deinit();
    args.writeJson(&raw.writer, v) catch |e| switch (e) {
        error.WriteFailed => return error.OutOfMemory,
        else => return e,
    };
    if (raw.written().len > max_bytes) return error.ExtPayloadTooLarge;
    return args.echo(a, raw.written());
}
