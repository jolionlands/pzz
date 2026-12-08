//! Shared JSON/JS value semantics for installed Pi plugins.
//! Raw response bytes are decoded like Fetch's JSON body reader. Parser and
//! serializers use explicit stacks, not the native call stack. Diagnostics are
//! deliberately native; reproducing V8 SyntaxError wording belongs to S7.
const std = @import("std");
const jstext = @import("jstext.zig");
const Allocator = std.mem.Allocator;
const Bytes = std.ArrayList(u8);

pub const max_input_bytes: usize = 8 * 1024 * 1024;
pub const max_depth: usize = 1024;
pub const ParseError = error{ OutOfMemory, InvalidJson, InputTooLarge, DepthLimit };
pub const TextError = error{ OutOfMemory, DepthLimit, InvalidValue, OutputLimit, CannotConvertToPrimitive };
pub const NumberError = error{ DepthLimit, CannotConvertToPrimitive };

/// Strings and keys are WTF-8. Parsed containers own all their storage through
/// Parsed; arrays are dense and objects enumerate JS array-index keys first.
pub const Value = union(enum) {
    null,
    bool: bool,
    number: f64,
    string: []const u8,
    array: []const Value,
    object: []const Property,
};

pub const Property = struct {
    key: []const u8,
    value: Value,
};

pub const Parsed = struct {
    value: Value,
    arena: std.heap.ArenaAllocator,

    pub fn deinit(self: *Parsed) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

/// Parse raw response bytes like Node 25.9.0 Response.json(): its body reader
/// and decoder each strip one BOM (two total). Storage is independent of body.
pub fn parse(allocator: Allocator, body: []const u8) ParseError!Parsed {
    if (body.len > max_input_bytes) return error.InputTooLarge;
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    var raw = body;
    for (0..2) |_| {
        if (std.mem.startsWith(u8, raw, "\xef\xbb\xbf")) raw = raw[3..] else break;
    }
    // Valid input can be borrowed during parsing: string() always copies.
    const source = if (std.unicode.utf8ValidateSlice(raw)) raw else try decode(a, raw);
    var parser: Parser = .{ .a = a, .source = source };
    const value = try parser.run();
    return .{ .value = value, .arena = arena };
}

/// Missing is optional null (undefined), distinct from Value.null. No inherited
/// properties are exposed. Array indices use canonical decimal spelling.
pub fn prop(value: ?Value, key: []const u8) ?Value {
    return switch (value orelse return null) {
        .object => |fields| blk: {
            var i = fields.len;
            while (i > 0) {
                i -= 1;
                if (std.mem.eql(u8, fields[i].key, key)) break :blk fields[i].value;
            }
            break :blk null;
        },
        .array => |items| blk: {
            if (std.mem.eql(u8, key, "length")) break :blk .{ .number = @floatFromInt(items.len) };
            const index = arrayIndex(key) orelse break :blk null;
            break :blk if (index < items.len) items[index] else null;
        },
        else => null,
    };
}

pub fn truthy(value: ?Value) bool {
    return switch (value orelse return false) {
        .null => false,
        .bool => |b| b,
        .number => |n| n != 0 and !std.math.isNan(n),
        .string => |s| s.len != 0,
        .array, .object => true,
    };
}

pub fn nullish(value: ?Value) bool {
    return if (value) |v| v == .null else true;
}

/// Caller owns the returned WTF-8 string (ECMAScript String(value)).
pub fn toStr(allocator: Allocator, value: ?Value) TextError![]u8 {
    return render(allocator, value orelse return allocator.dupe(u8, "undefined"), .string);
}

/// Caller owns the returned JSON text. Lone surrogates are escaped; nonfinite
/// numbers become null, and negative zero becomes zero.
pub fn stringify(allocator: Allocator, value: Value) TextError![]u8 {
    return render(allocator, value, .json);
}

/// ECMAScript Number(value), useful for coercing created timestamps. Arrays
/// convert via their joined string. A comma forces NaN, but all array elements
/// must still be visited because String(element) can throw. No allocation or
/// native recursion is needed; synthetic over-depth/cyclic arrays are rejected.
pub fn toNumber(value: ?Value) NumberError!f64 {
    var current: ?Value = value orelse return std.math.nan(f64);
    var stack: [max_depth][]const Value = undefined;
    var depth: usize = 0;
    var joined = false;
    var comma = false;
    var result: f64 = 0;
    while (true) {
        if (current) |v| {
            switch (v) {
                .null => result = 0,
                .bool => |b| result = if (joined) std.math.nan(f64) else if (b) 1 else 0,
                .number => |n| result = if (joined and n == 0) 0 else n,
                .string => |s| result = stringNumber(s),
                .object => |fields| {
                    _ = try objectPrimitive(fields);
                    result = std.math.nan(f64);
                },
                .array => |items| {
                    if (depth == max_depth) return error.DepthLimit;
                    stack[depth] = items;
                    depth += 1;
                    joined = true;
                    comma = comma or items.len > 1;
                    result = 0;
                },
            }
            current = null;
        }
        if (depth == 0) break;
        const pending = stack[depth - 1];
        if (pending.len == 0) {
            depth -= 1;
        } else {
            current = pending[0];
            stack[depth - 1] = pending[1..];
        }
    }
    return if (comma) std.math.nan(f64) else result;
}

/// JSON has no callable values: an own toString always shadows the inherited
/// callable method. valueOf (inherited or shadowed) cannot yield a primitive,
/// so either coercion hint fails in that case. Other object fields are not read.
fn objectPrimitive(fields: []const Property) error{CannotConvertToPrimitive}![]const u8 {
    for (fields) |field| {
        if (std.mem.eql(u8, field.key, "toString")) return error.CannotConvertToPrimitive;
    }
    return "[object Object]";
}

fn arrayIndex(key: []const u8) ?u32 {
    if (key.len == 0 or key.len > 10 or (key.len > 1 and key[0] == '0')) return null;
    var n: u64 = 0;
    for (key) |b| {
        if (!std.ascii.isDigit(b)) return null;
        n = n * 10 + b - '0';
    }
    return if (n < 4294967295) @intCast(n) else null;
}

fn propertyLessThan(_: void, lhs: Property, rhs: Property) bool {
    const left = arrayIndex(lhs.key) orelse return false;
    return left < (arrayIndex(rhs.key) orelse return true);
}

const Frame = struct {
    const State = enum { array_first, array_value, array_next, object_first, object_key, object_colon, object_value, object_next };
    state: State,
    items: std.ArrayList(Value) = .empty,
    fields: std.ArrayList(Property) = .empty,
    keys: std.StringHashMapUnmanaged(usize) = .{},
    key: []const u8 = "",

    fn add(self: *Frame, a: Allocator, value: Value) Allocator.Error!void {
        const entry = try self.keys.getOrPut(a, self.key);
        if (entry.found_existing) {
            self.fields.items[entry.value_ptr.*].value = value;
        } else {
            entry.value_ptr.* = self.fields.items.len;
            try self.fields.append(a, .{ .key = self.key, .value = value });
        }
    }
};

const Parser = struct {
    a: Allocator,
    source: []const u8,
    at: usize = 0,
    frames: std.ArrayList(Frame) = .empty,

    fn space(self: *Parser) void {
        while (self.at < self.source.len) switch (self.source[self.at]) {
            ' ', '\t', '\r', '\n' => self.at += 1,
            else => break,
        };
    }

    fn take(self: *Parser, byte: u8) bool {
        if (self.at == self.source.len or self.source[self.at] != byte) return false;
        self.at += 1;
        return true;
    }

    fn close(self: *Parser, object: bool) Value {
        const frame = self.frames.pop().?;
        if (!object) return .{ .array = frame.items.items };
        // Stable sort keeps insertion order among all non-index keys.
        std.sort.block(Property, frame.fields.items, {}, propertyLessThan);
        return .{ .object = frame.fields.items };
    }

    fn run(self: *Parser) ParseError!Value {
        var completed: ?Value = null;
        while (true) {
            if (completed) |v| {
                if (self.frames.items.len == 0) {
                    self.space();
                    if (self.at != self.source.len) return error.InvalidJson;
                    return v;
                }
                const parent = &self.frames.items[self.frames.items.len - 1];
                switch (parent.state) {
                    .array_value => {
                        try parent.items.append(self.a, v);
                        parent.state = .array_next;
                    },
                    .object_value => {
                        try parent.add(self.a, v);
                        parent.state = .object_next;
                    },
                    else => return error.InvalidJson,
                }
                completed = null;
            }
            self.space();
            if (self.frames.items.len == 0) {
                completed = try self.value();
                continue;
            }
            const frame = &self.frames.items[self.frames.items.len - 1];
            switch (frame.state) {
                .array_first => {
                    if (self.take(']')) {
                        completed = self.close(false);
                    } else {
                        frame.state = .array_value;
                        completed = try self.value();
                    }
                },
                .array_value, .object_value => completed = try self.value(),
                .array_next => {
                    if (self.take(']')) {
                        completed = self.close(false);
                    } else {
                        if (!self.take(',')) return error.InvalidJson;
                        frame.state = .array_value;
                    }
                },
                .object_first => {
                    if (self.take('}')) completed = self.close(true) else frame.state = .object_key;
                },
                .object_key => {
                    frame.key = try self.string();
                    frame.state = .object_colon;
                },
                .object_colon => {
                    if (!self.take(':')) return error.InvalidJson;
                    frame.state = .object_value;
                },
                .object_next => {
                    if (self.take('}')) {
                        completed = self.close(true);
                    } else {
                        if (!self.take(',')) return error.InvalidJson;
                        frame.state = .object_key;
                    }
                },
            }
        }
    }

    // null means a container was opened; the stack will complete its value.
    fn value(self: *Parser) ParseError!?Value {
        if (self.at == self.source.len) return error.InvalidJson;
        switch (self.source[self.at]) {
            '[', '{' => |b| {
                if (self.frames.items.len == max_depth) return error.DepthLimit;
                self.at += 1;
                try self.frames.append(self.a, .{ .state = if (b == '[') .array_first else .object_first });
                return null;
            },
            '"' => return .{ .string = try self.string() },
            '-', '0'...'9' => return .{ .number = try self.number() },
            else => {
                const literals = [_]struct { text: []const u8, value: Value }{
                    .{ .text = "null", .value = .null },
                    .{ .text = "true", .value = .{ .bool = true } },
                    .{ .text = "false", .value = .{ .bool = false } },
                };
                for (literals) |literal| {
                    if (!std.mem.startsWith(u8, self.source[self.at..], literal.text)) continue;
                    self.at += literal.text.len;
                    return literal.value;
                }
                return error.InvalidJson;
            },
        }
    }

    fn digits(self: *Parser) usize {
        const start = self.at;
        while (self.at < self.source.len and std.ascii.isDigit(self.source[self.at])) self.at += 1;
        return self.at - start;
    }

    fn number(self: *Parser) ParseError!f64 {
        const start = self.at;
        _ = self.take('-');
        if (!self.take('0') and self.digits() == 0) return error.InvalidJson;
        if (self.take('.') and self.digits() == 0) return error.InvalidJson;
        if (self.take('e') or self.take('E')) {
            _ = self.take('+') or self.take('-');
            if (self.digits() == 0) return error.InvalidJson;
        }
        return std.fmt.parseFloat(f64, self.source[start..self.at]) catch return error.InvalidJson;
    }

    fn unit(self: *Parser, at: usize) ParseError!u21 {
        if (self.source.len - at < 4) return error.InvalidJson;
        var cp: u21 = 0;
        for (self.source[at..][0..4]) |byte| cp = (cp << 4) | (hexDigit(byte) orelse return error.InvalidJson);
        return cp;
    }

    fn string(self: *Parser) ParseError![]const u8 {
        if (!self.take('"')) return error.InvalidJson;
        var out: Bytes = .empty;
        while (self.at < self.source.len) {
            const start = self.at;
            while (self.at < self.source.len) : (self.at += 1) {
                const b = self.source[self.at];
                if (b == '"' or b == '\\' or b < 0x20) break;
            }
            try out.appendSlice(self.a, self.source[start..self.at]);
            if (self.take('"')) return out.items;
            if (!self.take('\\') or self.at == self.source.len) return error.InvalidJson;
            const escaped = self.source[self.at];
            self.at += 1;
            const cp: u21 = switch (escaped) {
                '"', '\\', '/' => escaped,
                'b' => 8,
                'f' => 12,
                'n' => 10,
                'r' => 13,
                't' => 9,
                'u' => blk: {
                    var unit_cp = try self.unit(self.at);
                    self.at += 4;
                    if (unit_cp >= 0xd800 and unit_cp <= 0xdbff and std.mem.startsWith(u8, self.source[self.at..], "\\u")) {
                        const low = try self.unit(self.at + 2);
                        if (low >= 0xdc00 and low <= 0xdfff) {
                            unit_cp = 0x10000 + ((unit_cp - 0xd800) << 10) + low - 0xdc00;
                            self.at += 6;
                        }
                    }
                    break :blk unit_cp;
                },
                else => return error.InvalidJson,
            };
            var bytes: [4]u8 = undefined;
            try out.appendSlice(self.a, encodePoint(&bytes, cp));
        }
        return error.InvalidJson;
    }
};

fn hexDigit(b: u8) ?u8 {
    return switch (b) {
        '0'...'9' => b - '0',
        'a'...'f' => b - 'a' + 10,
        'A'...'F' => b - 'A' + 10,
        else => null,
    };
}

// All callers have already bounded cp; surrogate code points are intentional.
fn encodePoint(buf: *[4]u8, cp: u21) []const u8 {
    if (cp < 0x80) {
        buf[0] = @intCast(cp);
        return buf[0..1];
    }
    if (cp < 0x800) {
        buf[0] = @intCast(0xc0 | (cp >> 6));
        buf[1] = @intCast(0x80 | (cp & 63));
        return buf[0..2];
    }
    if (cp < 0x10000) {
        buf[0] = @intCast(0xe0 | (cp >> 12));
        buf[1] = @intCast(0x80 | ((cp >> 6) & 63));
        buf[2] = @intCast(0x80 | (cp & 63));
        return buf[0..3];
    }
    buf[0] = @intCast(0xf0 | (cp >> 18));
    buf[1] = @intCast(0x80 | ((cp >> 12) & 63));
    buf[2] = @intCast(0x80 | ((cp >> 6) & 63));
    buf[3] = @intCast(0x80 | (cp & 63));
    return buf;
}

/// Node's `Buffer.toString("utf8")`: a valid UTF-8 string is copied unchanged,
/// an invalid byte sequence becomes U+FFFD under the WHATWG rules. The returned
/// slice is owned by `allocator`.
pub fn decodeText(allocator: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    if (std.unicode.utf8ValidateSlice(raw)) return allocator.dupe(u8, raw);
    return decode(allocator, raw);
}

/// WHATWG UTF-8 decoder: an invalid continuation is reprocessed as a lead byte.
/// The incomplete valid prefix contributes exactly one replacement character.
fn decode(a: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    var out: Bytes = .empty;
    try out.ensureTotalCapacity(a, raw.len);
    var needed: u8 = 0;
    var seen: u8 = 0;
    var cp: u21 = 0;
    var lower: u8 = 0x80;
    var upper: u8 = 0xbf;
    var i: usize = 0;
    while (i < raw.len) {
        const b = raw[i];
        if (needed == 0) {
            i += 1;
            switch (b) {
                0...0x7f => try out.append(a, b),
                0xc2...0xdf => { needed = 1; cp = b & 31; },
                0xe0...0xef => {
                    needed = 2;
                    cp = b & 15;
                    if (b == 0xe0) lower = 0xa0;
                    if (b == 0xed) upper = 0x9f;
                },
                0xf0...0xf4 => {
                    needed = 3;
                    cp = b & 7;
                    if (b == 0xf0) lower = 0x90;
                    if (b == 0xf4) upper = 0x8f;
                },
                else => try out.appendSlice(a, "\xef\xbf\xbd"),
            }
        } else if (b < lower or b > upper) {
            needed = 0;
            seen = 0;
            lower = 0x80;
            upper = 0xbf;
            try out.appendSlice(a, "\xef\xbf\xbd");
        } else {
            i += 1;
            lower = 0x80;
            upper = 0xbf;
            cp = (cp << 6) | (b & 63);
            seen += 1;
            if (seen == needed) {
                var bytes: [4]u8 = undefined;
                try out.appendSlice(a, encodePoint(&bytes, cp));
                needed = 0;
                seen = 0;
            }
        }
    }
    if (needed != 0) try out.appendSlice(a, "\xef\xbf\xbd");
    return try out.toOwnedSlice(a);
}

const Point = struct { cp: u21, len: usize };

fn wtfPoint(s: []const u8) TextError!Point {
    if (s.len == 0) return error.InvalidValue;
    const n: usize = switch (s[0]) {
        0...0x7f => return .{ .cp = s[0], .len = 1 },
        0xc2...0xdf => 2,
        0xe0...0xef => 3,
        0xf0...0xf4 => 4,
        else => return error.InvalidValue,
    };
    if (n > s.len) return error.InvalidValue;
    var cp: u21 = s[0] & switch (n) { 2 => @as(u8, 31), 3 => @as(u8, 15), else => @as(u8, 7) };
    for (s[1..n]) |b| {
        if (b & 0xc0 != 0x80) return error.InvalidValue;
        cp = (cp << 6) | (b & 63);
    }
    const minimum: u21 = switch (n) { 2 => 0x80, 3 => 0x800, else => 0x10000 };
    if (cp < minimum or cp > 0x10ffff) return error.InvalidValue;
    return .{ .cp = cp, .len = n };
}

const Mode = enum { string, json };
const Output = struct {
    a: Allocator,
    bytes: Bytes = .empty,

    fn put(self: *Output, text: []const u8) Allocator.Error!void {
        // The response input cap is not an output cap: callers may assemble
        // values from several replies. Allocation failure remains explicit.
        try self.bytes.appendSlice(self.a, text);
    }

    fn escape(self: *Output, cp: u21) TextError!void {
        const hex = "0123456789abcdef";
        try self.put(&.{ '\\', 'u', hex[(cp >> 12) & 15], hex[(cp >> 8) & 15], hex[(cp >> 4) & 15], hex[cp & 15] });
    }

    fn string(self: *Output, text: []const u8, mode: Mode) TextError!void {
        if (mode == .json) try self.put("\"");
        var at: usize = 0;
        while (at < text.len) {
            // Copy ordinary ASCII in runs instead of appending byte by byte.
            // Non-ASCII still passes through WTF-8 validation and pair folding.
            const start = at;
            while (at < text.len) : (at += 1) {
                const b = text[at];
                if (b >= 0x80 or (mode == .json and (b < 0x20 or b == '"' or b == '\\'))) break;
            }
            try self.put(text[start..at]);
            if (at == text.len) break;
            var p = try wtfPoint(text[at..]);
            at += p.len;
            if (p.cp >= 0xd800 and p.cp <= 0xdbff and at < text.len) {
                const next = try wtfPoint(text[at..]);
                if (next.cp >= 0xdc00 and next.cp <= 0xdfff) {
                    p.cp = 0x10000 + ((p.cp - 0xd800) << 10) + next.cp - 0xdc00;
                    at += next.len;
                }
            }
            if (mode == .json) switch (p.cp) {
                '"' => { try self.put("\\\""); continue; },
                '\\' => { try self.put("\\\\"); continue; },
                8 => { try self.put("\\b"); continue; },
                9 => { try self.put("\\t"); continue; },
                10 => { try self.put("\\n"); continue; },
                12 => { try self.put("\\f"); continue; },
                13 => { try self.put("\\r"); continue; },
                0...7, 11, 14...31, 0xd800...0xdfff => { try self.escape(p.cp); continue; },
                else => {},
            };
            var buffer: [4]u8 = undefined;
            try self.put(encodePoint(&buffer, p.cp));
        }
        if (mode == .json) try self.put("\"");
    }
};

fn orderedObject(a: Allocator, fields: []const Property) Allocator.Error![]const Property {
    var frame: Frame = .{ .state = .object_key };
    for (fields) |field| {
        frame.key = field.key;
        try frame.add(a, field.value);
    }
    std.sort.block(Property, frame.fields.items, {}, propertyLessThan);
    return frame.fields.items;
}

fn render(a: Allocator, value: Value, mode: Mode) TextError![]u8 {
    var out: Output = .{ .a = a };
    errdefer out.bytes.deinit(a);
    // Temporary object ordering and traversal storage are independent of both
    // the borrowed Value tree and the returned caller-owned text.
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const temp = arena.allocator();
    const Walk = struct { value: Value, index: usize = 0 };
    var stack: std.ArrayList(Walk) = .empty;
    var current: ?Value = value;
    while (true) {
        if (current) |v| {
            switch (v) {
                .null => try out.put("null"),
                .bool => |b| try out.put(if (b) "true" else "false"),
                .number => |n| {
                    var buffer: [64]u8 = undefined;
                    const text = if (mode == .json and !std.math.isFinite(n)) "null" else if (std.math.isNan(n)) "NaN" else try jstext.numberText(&buffer, n);
                    try out.put(text);
                },
                .string => |s| try out.string(s, mode),
                .array => {
                    if (stack.items.len == max_depth) return error.DepthLimit;
                    if (mode == .json) try out.put("[");
                    try stack.append(temp, .{ .value = v });
                },
                .object => |fields| {
                    if (mode == .string) {
                        try out.put(try objectPrimitive(fields));
                    } else {
                        if (stack.items.len == max_depth) return error.DepthLimit;
                        try out.put("{");
                        const ordered = try orderedObject(temp, fields);
                        try stack.append(temp, .{ .value = .{ .object = ordered } });
                    }
                },
            }
            current = null;
        }
        if (stack.items.len == 0) break;
        const top = &stack.items[stack.items.len - 1];
        switch (top.value) {
            .array => |items| {
                if (top.index == items.len) {
                    if (mode == .json) try out.put("]");
                    _ = stack.pop();
                } else {
                    if (top.index != 0) try out.put(",");
                    const child = items[top.index];
                    top.index += 1;
                    if (mode != .string or child != .null) current = child;
                }
            },
            .object => |fields| {
                if (top.index == fields.len) {
                    try out.put("}");
                    _ = stack.pop();
                } else {
                    if (top.index != 0) try out.put(",");
                    const child = fields[top.index];
                    top.index += 1;
                    try out.string(child.key, .json);
                    try out.put(":");
                    current = child.value;
                }
            },
            else => return error.InvalidValue,
        }
    }
    return out.bytes.toOwnedSlice(a);
}

fn stringNumber(raw: []const u8) f64 {
    const text = jstext.trim(raw);
    if (text.len == 0) return 0;
    const infinities = std.StaticStringMap(f64).initComptime(.{
        .{ "Infinity", std.math.inf(f64) },
        .{ "+Infinity", std.math.inf(f64) },
        .{ "-Infinity", -std.math.inf(f64) },
    });
    if (infinities.get(text)) |n| return n;
    if (text.len > 2 and text[0] == '0') {
        const bits: ?u3 = switch (text[1]) {
            'x', 'X' => 4,
            'o', 'O' => 3,
            'b', 'B' => 1,
            else => null,
        };
        if (bits) |width| return radixNumber(text[2..], width);
    }
    // Number accepts signs, leading zeroes, .5 and 1.; JSON's grammar does not.
    var at: usize = 0;
    if (text[at] == '+' or text[at] == '-') at += 1;
    var digits: usize = 0;
    while (at < text.len and std.ascii.isDigit(text[at])) : (at += 1) digits += 1;
    if (at < text.len and text[at] == '.') {
        at += 1;
        while (at < text.len and std.ascii.isDigit(text[at])) : (at += 1) digits += 1;
    }
    if (digits == 0) return std.math.nan(f64);
    if (at < text.len and (text[at] == 'e' or text[at] == 'E')) {
        at += 1;
        if (at < text.len and (text[at] == '+' or text[at] == '-')) at += 1;
        const start = at;
        while (at < text.len and std.ascii.isDigit(text[at])) at += 1;
        if (start == at) return std.math.nan(f64);
    }
    if (at != text.len) return std.math.nan(f64);
    // InvalidCharacter maps to the specified JS conversion result, not a
    // fallback for allocation or system errors (parseFloat allocates nothing).
    return std.fmt.parseFloat(f64, text) catch return std.math.nan(f64);
}

fn radixNumber(text: []const u8, width: u3) f64 {
    var significand: u64 = 0;
    var count: usize = 0;
    var guard = false;
    var sticky = false;
    for (text) |b| {
        const digit = hexDigit(b) orelse return std.math.nan(f64);
        if (@as(u8, digit) >= (@as(u8, 1) << width)) return std.math.nan(f64);
        var shift = width;
        while (shift > 0) {
            shift -= 1;
            const bit: u64 = (digit >> shift) & 1;
            if (count == 0 and bit == 0) continue;
            count = @min(count + 1, 1025); // still validate suffixes after overflow
            if (count <= 53) {
                significand = (significand << 1) | bit;
            } else if (count == 54) {
                guard = bit != 0;
            } else {
                sticky = sticky or bit != 0;
            }
        }
    }
    if (count <= 53) return @floatFromInt(significand);
    if (guard and (sticky or significand & 1 != 0)) significand += 1;
    if (significand == @as(u64, 1) << 53) {
        significand >>= 1;
        count += 1;
    }
    if (count > 1024) return std.math.inf(f64);
    const bits = (@as(u64, @intCast(count + 1022)) << 52) | (significand & ((@as(u64, 1) << 52) - 1));
    return @bitCast(bits);
}

test {
    _ = @import("jsjson_test.zig");
}
