//! Owned, bounded preparation for the two fixed public todo schemas.
const std = @import("std");

pub const Tool = enum { todo_read, todo_write };
pub const Error = error{ OutOfMemory, InvalidValue, InputLimit, OutputLimit };
pub const Valid = struct { normalized: std.json.Value, state_json: ?[]const u8 };
pub const Outcome = union(enum) { valid: Valid, invalid: []const u8 };
pub const Prepared = struct {
    outcome: Outcome,
    owner_alloc: std.mem.Allocator,
    arena: *std.heap.ArenaAllocator,

    pub fn deinit(self: *Prepared) void {
        self.arena.deinit();
        self.owner_alloc.destroy(self.arena);
        self.* = undefined;
    }
};

pub fn prepare(alloc: std.mem.Allocator, tool: Tool, original: std.json.Value) Error!Prepared {
    var budget: InputBudget = .{};
    try budget.visit(original, 0);

    // The arena itself stays at a stable address; its allocator never points at
    // a stack-local arena that could move when Prepared is returned.
    const arena = try alloc.create(std.heap.ArenaAllocator);
    errdefer alloc.destroy(arena);
    arena.* = std.heap.ArenaAllocator.init(alloc);
    errdefer arena.deinit();
    const owned = arena.allocator();
    var normalized = try cloneValue(owned, original);
    if (tool == .todo_write) try convertWrite(owned, &normalized);
    var diagnostics: Diagnostics = .{};
    try validate(tool, normalized, &diagnostics);
    const outcome: Outcome = if (diagnostics.len != 0)
        .{ .invalid = try renderDiagnostic(owned, tool, original, &diagnostics) }
    else
        .{ .valid = .{
            .normalized = normalized,
            .state_json = if (tool == .todo_write) try renderProjection(owned, normalized) else null,
        } };
    return .{ .outcome = outcome, .owner_alloc = alloc, .arena = arena };
}

const Value = std.json.Value;
const Allocator = std.mem.Allocator;
const input_storage_limit = 1024 * 1024;
const input_value_limit = 65_536;
const input_depth_limit = 32;
const output_limit = 16 * 1024 * 1024;

const InputBudget = struct {
    values: usize = 0,
    storage: usize = 0,

    fn text(self: *InputBudget, bytes: []const u8) Error!void {
        if (bytes.len > input_storage_limit - self.storage) return error.InputLimit;
        self.storage += bytes.len;
        if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidValue;
    }

    fn visit(self: *InputBudget, value: Value, parent_depth: usize) Error!void {
        if (self.values == input_value_limit) return error.InputLimit;
        self.values += 1;
        switch (value) {
            .object => |map| {
                if (parent_depth == input_depth_limit) return error.InputLimit;
                for (map.keys(), map.values()) |key, child| {
                    try self.text(key);
                    try self.visit(child, parent_depth + 1);
                }
            },
            .array => |array| {
                if (parent_depth == input_depth_limit) return error.InputLimit;
                for (array.items) |child| try self.visit(child, parent_depth + 1);
            },
            .string => |bytes| try self.text(bytes),
            .number_string => |bytes| {
                try self.text(bytes);
                _ = try numericValue(value);
            },
            .float => |number| if (std.math.isNan(number)) return error.InvalidValue,
            else => {},
        }
    }
};

fn digit(byte: u8) bool {
    return byte >= '0' and byte <= '9';
}

fn jsonNumberGrammar(text: []const u8) bool {
    var i: usize = 0;
    if (i < text.len and text[i] == '-') i += 1;
    if (i == text.len) return false;
    if (text[i] == '0') {
        i += 1;
    } else {
        if (text[i] < '1' or text[i] > '9') return false;
        while (i < text.len and digit(text[i])) : (i += 1) {}
    }
    if (i < text.len and text[i] == '.') {
        i += 1;
        const start = i;
        while (i < text.len and digit(text[i])) : (i += 1) {}
        if (i == start) return false;
    }
    if (i < text.len and (text[i] == 'e' or text[i] == 'E')) {
        i += 1;
        if (i < text.len and (text[i] == '+' or text[i] == '-')) i += 1;
        const start = i;
        while (i < text.len and digit(text[i])) : (i += 1) {}
        if (i == start) return false;
    }
    return i == text.len;
}

fn numericValue(value: Value) Error!f64 {
    const number: f64 = switch (value) {
        .integer => |n| @floatFromInt(n),
        .float => |n| n,
        .number_string => |text| blk: {
            if (!jsonNumberGrammar(text)) return error.InvalidValue;
            break :blk std.fmt.parseFloat(f64, text) catch return error.InvalidValue;
        },
        else => return error.InvalidValue,
    };
    if (std.math.isNan(number)) return error.InvalidValue;
    return number;
}

// ECMAScript enumeration puts canonical array-index keys before insertion-order
// ordinary keys. Sorting indices leaves the caller's map untouched.
fn indexKey(key: []const u8) ?u32 {
    if (key.len == 0 or key.len > 10) return null;
    if (key.len > 1 and key[0] == '0') return null;
    var n: u64 = 0;
    for (key) |byte| {
        if (!digit(byte)) return null;
        n = n * 10 + (byte - '0');
    }
    if (n > 4_294_967_294) return null;
    return @intCast(n);
}

fn keyLessThan(map: std.json.ObjectMap, a: usize, b: usize) bool {
    const left = indexKey(map.keys()[a]);
    const right = indexKey(map.keys()[b]);
    if (left) |l| {
        if (right) |r| return l < r;
        return true;
    }
    if (right != null) return false;
    return a < b;
}

fn orderedKeys(alloc: Allocator, map: std.json.ObjectMap) Error![]usize {
    const order = try alloc.alloc(usize, map.count());
    for (order, 0..) |*slot, i| slot.* = i;
    std.mem.sort(usize, order, map, keyLessThan);
    return order;
}

fn cloneValue(alloc: Allocator, original: Value) Error!Value {
    return switch (original) {
        .null => .null,
        .bool => |b| .{ .bool = b },
        .integer, .float, .number_string => .{ .float = try numericValue(original) },
        .string => |text| .{ .string = try alloc.dupe(u8, text) },
        .array => |array| blk: {
            var copy: std.json.Array = .init(alloc);
            try copy.ensureTotalCapacity(array.items.len);
            for (array.items) |item| try copy.append(try cloneValue(alloc, item));
            break :blk .{ .array = copy };
        },
        .object => |map| blk: {
            var copy: std.json.ObjectMap = .empty;
            const order = try orderedKeys(alloc, map);
            defer alloc.free(order);
            for (order) |i| {
                const key = try alloc.dupe(u8, map.keys()[i]);
                try copy.put(alloc, key, try cloneValue(alloc, map.values()[i]));
            }
            break :blk .{ .object = copy };
        },
    };
}

// Ryu supplies shortest round-tripping digits. Only their decimal placement and
// exponent spelling are adapted here; no fixed precision or decimal rerounding.
fn numberText(buffer: *[64]u8, number: f64) Error![]const u8 {
    if (number == 0) return "0";
    if (std.math.isInf(number)) return if (number < 0) "-Infinity" else "Infinity";
    var scientific_buffer: [64]u8 = undefined;
    const scientific = std.fmt.float.render(&scientific_buffer, @abs(number), .{ .mode = .scientific, .precision = null }) catch return error.OutputLimit;
    const e_index = std.mem.indexOfScalar(u8, scientific, 'e') orelse return error.InvalidValue;
    var digits: [24]u8 = undefined;
    var count: usize = 0;
    for (scientific[0..e_index]) |byte| {
        if (byte == '.') continue;
        if (!digit(byte) or count == digits.len) return error.InvalidValue;
        digits[count] = byte;
        count += 1;
    }
    if (count == 0) return error.InvalidValue;
    var exponent: i32 = 0;
    var exp_start = e_index + 1;
    const negative_exponent = exp_start < scientific.len and scientific[exp_start] == '-';
    if (negative_exponent) exp_start += 1;
    if (exp_start == scientific.len) return error.InvalidValue;
    for (scientific[exp_start..]) |byte| {
        if (!digit(byte)) return error.InvalidValue;
        exponent = exponent * 10 + @as(i32, byte - '0');
    }
    if (negative_exponent) exponent = -exponent;
    var at: usize = 0;
    if (number < 0) {
        buffer[at] = '-';
        at += 1;
    }
    if (exponent >= -6 and exponent <= 20) {
        const point = exponent + 1;
        if (point <= 0) {
            buffer[at] = '0';
            buffer[at + 1] = '.';
            at += 2;
            const zeros: usize = @intCast(-point);
            @memset(buffer[at..][0..zeros], '0');
            at += zeros;
            @memcpy(buffer[at..][0..count], digits[0..count]);
            at += count;
        } else {
            const split: usize = @intCast(point);
            if (split >= count) {
                @memcpy(buffer[at..][0..count], digits[0..count]);
                at += count;
                @memset(buffer[at..][0 .. split - count], '0');
                at += split - count;
            } else {
                @memcpy(buffer[at..][0..split], digits[0..split]);
                at += split;
                buffer[at] = '.';
                at += 1;
                @memcpy(buffer[at..][0 .. count - split], digits[split..count]);
                at += count - split;
            }
        }
    } else {
        buffer[at] = digits[0];
        at += 1;
        if (count > 1) {
            buffer[at] = '.';
            at += 1;
            @memcpy(buffer[at..][0 .. count - 1], digits[1..count]);
            at += count - 1;
        }
        buffer[at] = 'e';
        buffer[at + 1] = if (exponent < 0) '-' else '+';
        at += 2;
        const magnitude: u32 = @intCast(if (exponent < 0) -exponent else exponent);
        const rendered = std.fmt.bufPrint(buffer[at..], "{d}", .{magnitude}) catch return error.OutputLimit;
        at += rendered.len;
    }
    return buffer[0..at];
}

fn convertWrite(alloc: Allocator, root: *Value) Error!void {
    if (root.* != .object) return;
    const todos = root.object.getPtr("todos") orelse return;
    if (todos.* != .array) {
        var singleton: std.json.Array = .init(alloc);
        try singleton.append(todos.*);
        todos.* = .{ .array = singleton };
    }
    for (todos.array.items) |*row| {
        if (row.* != .object) continue;
        const content = row.object.getPtr("content") orelse continue;
        const text: ?[]const u8 = switch (content.*) {
            .null => "null",
            .bool => |b| if (b) "true" else "false",
            .integer, .float, .number_string => blk: {
                var buffer: [64]u8 = undefined;
                const rendered = try numberText(&buffer, try numericValue(content.*));
                // Duplicate before the temporary rendering buffer leaves scope.
                content.* = .{ .string = try alloc.dupe(u8, rendered) };
                break :blk null;
            },
            else => null,
        };
        if (text) |bytes| content.* = .{ .string = try alloc.dupe(u8, bytes) };
    }
}

const Diagnostic = struct { path: [64]u8, path_len: usize, message: []const u8 };
const Diagnostics = struct {
    items: [8]Diagnostic = undefined,
    len: usize = 0,

    fn add(self: *Diagnostics, path: []const u8, message: []const u8) Error!void {
        if (self.len == self.items.len) return;
        if (path.len > 64) return error.OutputLimit;
        self.items[self.len] = .{ .path = undefined, .path_len = path.len, .message = message };
        @memcpy(self.items[self.len].path[0..path.len], path);
        self.len += 1;
    }
};

fn itemPath(buffer: *[64]u8, index: usize, field: ?[]const u8) Error![]const u8 {
    return if (field) |name|
        std.fmt.bufPrint(buffer, "todos.{d}.{s}", .{ index, name }) catch error.OutputLimit
    else
        std.fmt.bufPrint(buffer, "todos.{d}", .{index}) catch error.OutputLimit;
}

fn validStatus(value: Value) bool {
    if (value != .string) return false;
    const allowed = std.StaticStringMap(void).initComptime(.{
        .{ "pending", {} }, .{ "in_progress", {} }, .{ "completed", {} },
    });
    return allowed.has(value.string);
}

fn validate(tool: Tool, root: Value, errors: *Diagnostics) Error!void {
    if (root != .object) {
        try errors.add("root", "must be object");
        return;
    }
    if (tool == .todo_read) return;
    const todos = root.object.get("todos") orelse {
        try errors.add("todos", "must have required properties todos");
        return;
    };
    if (todos != .array) {
        try errors.add("todos", "must be array");
        return;
    }
    for (todos.array.items, 0..) |row, index| {
        var path_buffer: [64]u8 = undefined;
        if (row != .object) {
            try errors.add(try itemPath(&path_buffer, index, null), "must be object");
            continue;
        }
        const content = row.object.get("content");
        const status = row.object.get("status");
        if (content == null) {
            try errors.add(try itemPath(&path_buffer, index, "content"), if (status == null) "must have required properties content, status" else "must have required properties content");
        } else if (status == null) {
            try errors.add(try itemPath(&path_buffer, index, "status"), "must have required properties status");
        }
        if (content) |value| {
            if (value != .string) try errors.add(try itemPath(&path_buffer, index, "content"), "must be string");
        }
        if (status) |value| {
            if (!validStatus(value)) {
                const path = try itemPath(&path_buffer, index, "status");
                for (0..3) |_| {
                    if (value != .string) try errors.add(path, "must be string");
                    try errors.add(path, "must be equal to constant");
                }
                try errors.add(path, "must match a schema in anyOf");
            }
        }
    }
}

const JsonOutput = struct {
    alloc: Allocator,
    bytes: std.ArrayListUnmanaged(u8) = .empty,

    fn append(self: *JsonOutput, text: []const u8) Error!void {
        if (text.len > output_limit - self.bytes.items.len) return error.OutputLimit;
        try self.bytes.appendSlice(self.alloc, text);
    }

    fn indent(self: *JsonOutput, level: usize) Error!void {
        for (0..level) |_| try self.append("  ");
    }

    fn string(self: *JsonOutput, text: []const u8) Error!void {
        try self.append("\"");
        var start: usize = 0;
        const hex = "0123456789abcdef";
        for (text, 0..) |byte, i| {
            const escape: ?[]const u8 = switch (byte) {
                '"' => "\\\"",
                '\\' => "\\\\",
                8 => "\\b",
                9 => "\\t",
                10 => "\\n",
                12 => "\\f",
                13 => "\\r",
                else => null,
            };
            if (escape) |replacement| {
                try self.append(text[start..i]);
                try self.append(replacement);
                start = i + 1;
            } else if (byte < 0x20) {
                try self.append(text[start..i]);
                const escaped = [6]u8{ '\\', 'u', '0', '0', hex[byte >> 4], hex[byte & 15] };
                try self.append(&escaped);
                start = i + 1;
            }
        }
        try self.append(text[start..]);
        try self.append("\"");
    }

    fn value(self: *JsonOutput, original: Value, pretty: bool, level: usize) Error!void {
        switch (original) {
            .null => try self.append("null"),
            .bool => |b| try self.append(if (b) "true" else "false"),
            .integer, .float, .number_string => {
                const number = try numericValue(original);
                if (!std.math.isFinite(number)) {
                    try self.append("null");
                } else {
                    var buffer: [64]u8 = undefined;
                    try self.append(try numberText(&buffer, number));
                }
            },
            .string => |text| try self.string(text),
            .array => |array| {
                try self.append("[");
                for (array.items, 0..) |child, i| {
                    if (i != 0) try self.append(",");
                    if (pretty) {
                        try self.append("\n");
                        try self.indent(level + 1);
                    }
                    try self.value(child, pretty, level + 1);
                }
                if (pretty and array.items.len != 0) {
                    try self.append("\n");
                    try self.indent(level);
                }
                try self.append("]");
            },
            .object => |map| {
                try self.append("{");
                const order = try orderedKeys(self.alloc, map);
                defer self.alloc.free(order);
                for (order, 0..) |index, i| {
                    if (i != 0) try self.append(",");
                    if (pretty) {
                        try self.append("\n");
                        try self.indent(level + 1);
                    }
                    try self.string(map.keys()[index]);
                    try self.append(if (pretty) ": " else ":");
                    try self.value(map.values()[index], pretty, level + 1);
                }
                if (pretty and order.len != 0) {
                    try self.append("\n");
                    try self.indent(level);
                }
                try self.append("}");
            },
        }
    }
};

fn renderDiagnostic(alloc: Allocator, tool: Tool, original: Value, errors: *const Diagnostics) Error![]const u8 {
    var output: JsonOutput = .{ .alloc = alloc };
    try output.append("Validation failed for tool \"");
    try output.append(@tagName(tool));
    try output.append("\":\n");
    for (errors.items[0..errors.len], 0..) |item, i| {
        if (i != 0) try output.append("\n");
        try output.append("  - ");
        try output.append(item.path[0..item.path_len]);
        try output.append(": ");
        try output.append(item.message);
    }
    try output.append("\n\nReceived arguments:\n");
    try output.value(original, true, 0);
    return output.bytes.items;
}

fn renderProjection(alloc: Allocator, normalized: Value) Error![]const u8 {
    var output: JsonOutput = .{ .alloc = alloc };
    try output.append("{\"todos\":[");
    const todos = normalized.object.get("todos").?.array.items;
    for (todos, 0..) |row, i| {
        if (i != 0) try output.append(",");
        try output.append("{\"content\":");
        try output.string(row.object.get("content").?.string);
        try output.append(",\"status\":");
        try output.string(row.object.get("status").?.string);
        try output.append("}");
    }
    try output.append("]}");
    return output.bytes.items;
}

// P15N FROZEN TEST AND HELPER SUFFIX -- production work stays above this marker.
// Expectations below are literal installed observations or independently constructed
// semantic boundary inputs. No expected result is computed by production helpers.
const P15NValue = std.json.Value;
const P15NAlloc = std.mem.Allocator;
const P15NState = @import("todo.zig").State;
const p15n_alloc = std.testing.allocator;

const P15NFixture = struct {
    parsed: std.json.Parsed(P15NValue),

    fn init() !P15NFixture {
        return .{ .parsed = try std.json.parseFromSlice(P15NValue, p15n_alloc, @embedFile("todo_args_reference.json"), .{}) };
    }

    fn deinit(self: *P15NFixture) void {
        self.parsed.deinit();
    }

    fn cases(self: P15NFixture) []P15NValue {
        return p15nField(self.parsed.value, "cases").array.items;
    }
};

fn p15nField(value: P15NValue, name: []const u8) P15NValue {
    return value.object.get(name).?;
}

fn p15nIs(value: P15NValue, text: []const u8) bool {
    return std.mem.eql(u8, value.string, text);
}

fn p15nTool(case: P15NValue) Tool {
    return std.meta.stringToEnum(Tool, p15nField(case, "tool").string).?;
}

fn p15nObject(alloc: P15NAlloc) P15NValue {
    _ = alloc;
    return .{ .object = .empty };
}

fn p15nArray(alloc: P15NAlloc) P15NValue {
    return .{ .array = std.json.Array.init(alloc) };
}

fn p15nBits(snapshot: P15NValue) !u64 {
    return std.fmt.parseInt(u64, p15nField(snapshot, "bits").string, 16);
}

// The tagged fixture retains order, UTF-16 observations and exact binary64 bits.
// Decoding only constructs a caller-owned semantic tree, never an expectation.
fn p15nDecode(alloc: P15NAlloc, snapshot: P15NValue) anyerror!P15NValue {
    const kind = p15nField(snapshot, "kind").string;
    if (std.mem.eql(u8, kind, "object")) {
        var result = p15nObject(alloc);
        for (p15nField(snapshot, "entries").array.items) |entry| {
            try result.object.put(alloc, try alloc.dupe(u8, p15nField(entry, "key").string), try p15nDecode(alloc, p15nField(entry, "value")));
        }
        return result;
    }
    if (std.mem.eql(u8, kind, "array")) {
        var result = p15nArray(alloc);
        for (p15nField(snapshot, "items").array.items) |item| try result.array.append(try p15nDecode(alloc, item));
        return result;
    }
    if (std.mem.eql(u8, kind, "number")) return .{ .float = @bitCast(try p15nBits(snapshot)) };
    if (std.mem.eql(u8, kind, "string")) return .{ .string = try alloc.dupe(u8, p15nField(snapshot, "value").string) };
    if (std.mem.eql(u8, kind, "boolean")) return .{ .bool = p15nField(snapshot, "value").bool };
    try std.testing.expectEqualStrings("null", kind);
    return .null;
}

fn p15nNumberBits(value: P15NValue) !u64 {
    const number: f64 = switch (value) {
        .float => |n| n,
        .integer => |n| @floatFromInt(n),
        .number_string => |s| try std.fmt.parseFloat(f64, s),
        else => return error.TestExpectedNumber,
    };
    return @bitCast(number);
}

fn p15nExpectUtf16(expected_hex: []const u8, actual: []const u8) !void {
    const view = try std.unicode.Utf8View.init(actual);
    var it = view.iterator();
    var offset: usize = 0;
    while (it.nextCodepoint()) |cp| {
        var units: [2]u16 = undefined;
        const n: usize = if (cp <= 0xffff) blk: {
            units[0] = @intCast(cp);
            break :blk 1;
        } else blk: {
            const rest = cp - 0x10000;
            units[0] = @intCast(0xd800 + (rest >> 10));
            units[1] = @intCast(0xdc00 + (rest & 0x3ff));
            break :blk 2;
        };
        for (units[0..n]) |unit| {
            try std.testing.expect(offset + 4 <= expected_hex.len);
            try std.testing.expectEqual(try std.fmt.parseInt(u16, expected_hex[offset..][0..4], 16), unit);
            offset += 4;
        }
    }
    try std.testing.expectEqual(expected_hex.len, offset);
}

fn p15nExpectSnapshot(snapshot: P15NValue, actual: P15NValue) anyerror!void {
    const kind = p15nField(snapshot, "kind").string;
    if (std.mem.eql(u8, kind, "object")) {
        try std.testing.expect(actual == .object);
        const entries = p15nField(snapshot, "entries").array.items;
        try std.testing.expectEqual(entries.len, actual.object.count());
        // Object enumeration order affects diagnostics and is pinned independently.
        for (entries, actual.object.keys(), actual.object.values()) |entry, key, value| {
            try std.testing.expectEqualStrings(p15nField(entry, "key").string, key);
            try p15nExpectUtf16(p15nField(entry, "keyUtf16Hex").string, key);
            try p15nExpectSnapshot(p15nField(entry, "value"), value);
        }
    } else if (std.mem.eql(u8, kind, "array")) {
        try std.testing.expect(actual == .array);
        const items = p15nField(snapshot, "items").array.items;
        try std.testing.expectEqual(items.len, actual.array.items.len);
        for (items, actual.array.items) |expected, value| try p15nExpectSnapshot(expected, value);
    } else if (std.mem.eql(u8, kind, "number")) {
        try std.testing.expectEqual(try p15nBits(snapshot), try p15nNumberBits(actual));
    } else if (std.mem.eql(u8, kind, "string")) {
        try std.testing.expect(actual == .string);
        try std.testing.expectEqualStrings(p15nField(snapshot, "value").string, actual.string);
        try p15nExpectUtf16(p15nField(snapshot, "utf16Hex").string, actual.string);
    } else if (std.mem.eql(u8, kind, "boolean")) {
        try std.testing.expect(actual == .bool);
        try std.testing.expectEqual(p15nField(snapshot, "value").bool, actual.bool);
    } else {
        try std.testing.expectEqualStrings("null", kind);
        try std.testing.expect(actual == .null);
    }
}

// Unlike semantic numeric equality, this also catches mutation of borrowed tags,
// numeric lexemes, map insertion order, negative zero and NaN payload bits.
fn p15nExpectSame(expected: P15NValue, actual: P15NValue) anyerror!void {
    try std.testing.expectEqual(std.meta.activeTag(expected), std.meta.activeTag(actual));
    switch (expected) {
        .null => {},
        .bool => |b| try std.testing.expectEqual(b, actual.bool),
        .integer => |n| try std.testing.expectEqual(n, actual.integer),
        .float => |n| try std.testing.expectEqual(@as(u64, @bitCast(n)), @as(u64, @bitCast(actual.float))),
        .number_string => |s| try std.testing.expectEqualStrings(s, actual.number_string),
        .string => |s| try std.testing.expectEqualStrings(s, actual.string),
        .array => |a| {
            try std.testing.expectEqual(a.items.len, actual.array.items.len);
            for (a.items, actual.array.items) |e, a_value| try p15nExpectSame(e, a_value);
        },
        .object => |o| {
            try std.testing.expectEqual(o.count(), actual.object.count());
            for (o.keys(), o.values(), actual.object.keys(), actual.object.values()) |key, e, a_key, a_value| {
                try std.testing.expectEqualStrings(key, a_key);
                try p15nExpectSame(e, a_value);
            }
        },
    }
}

fn p15nValid(prepared: *const Prepared) !Valid {
    try std.testing.expect(prepared.outcome == .valid);
    return prepared.outcome.valid;
}

fn p15nExpectCase(case: P15NValue, prepared: *const Prepared) !void {
    if (p15nIs(p15nField(case, "stage"), "validation")) {
        try std.testing.expect(prepared.outcome == .invalid);
        try std.testing.expectEqualStrings(p15nField(case, "message").string, prepared.outcome.invalid);
        try p15nExpectUtf16(p15nField(case, "messageUtf16Hex").string, prepared.outcome.invalid);
        return;
    }
    const valid = try p15nValid(prepared);
    try p15nExpectSnapshot(p15nField(case, "normalized"), valid.normalized);
    if (p15nTool(case) == .todo_read) {
        try std.testing.expect(valid.state_json == null);
    } else {
        try std.testing.expect(valid.state_json != null);
        try p15nExpectProjection(p15nField(case, "normalized"), valid.state_json.?);
    }
}

fn p15nExpectProjection(normalized_snapshot: P15NValue, raw: []const u8) !void {
    const parsed = try std.json.parseFromSlice(P15NValue, p15n_alloc, raw, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value == .object);
    try std.testing.expectEqual(@as(usize, 1), parsed.value.object.count());
    const rows = p15nField(parsed.value, "todos").array.items;
    var arena = std.heap.ArenaAllocator.init(p15n_alloc);
    defer arena.deinit();
    const normalized = try p15nDecode(arena.allocator(), normalized_snapshot);
    const expected = p15nField(normalized, "todos").array.items;
    try std.testing.expectEqual(expected.len, rows.len);
    for (expected, rows) |e, row| {
        try std.testing.expect(row == .object);
        try std.testing.expectEqual(@as(usize, 2), row.object.count());
        try std.testing.expectEqualStrings(p15nField(e, "content").string, p15nField(row, "content").string);
        try std.testing.expectEqualStrings(p15nField(e, "status").string, p15nField(row, "status").string);
    }
}

fn p15nExpectOutput(expected: P15NValue, text: []const u8, details: []const u8) !void {
    try std.testing.expectEqualStrings(p15nField(p15nField(expected, "content").array.items[0], "text").string, text);
    const parsed = try std.json.parseFromSlice(P15NValue, p15n_alloc, details, .{});
    defer parsed.deinit();
    try p15nExpectSame(p15nField(expected, "details"), parsed.value);
}

fn p15nHasRawSurrogate(snapshot: P15NValue) bool {
    const kind = p15nField(snapshot, "kind").string;
    if (std.mem.eql(u8, kind, "string")) return snapshot.object.get("rawDomainExcluded") != null;
    if (std.mem.eql(u8, kind, "object")) {
        for (p15nField(snapshot, "entries").array.items) |entry| {
            if (p15nHasRawSurrogate(p15nField(entry, "value"))) return true;
        }
    }
    if (std.mem.eql(u8, kind, "array")) {
        for (p15nField(snapshot, "items").array.items) |item| {
            if (p15nHasRawSurrogate(item)) return true;
        }
    }
    return false;
}

test "P15N installed semantic sequence preserves all 132 cases and current backend state" {
    var fixture = try P15NFixture.init();
    defer fixture.deinit();
    var state = P15NState.init(p15n_alloc);
    defer state.deinit();
    var supported: usize = 0;
    var successes: usize = 0;
    var failures: usize = 0;
    var excluded: usize = 0;
    var high_surrogate_seen = false;
    var low_surrogate_seen = false;
    var original_failures: usize = 0;
    for (fixture.cases(), 0..) |case, index| {
        if (p15nIs(p15nField(case, "domain"), "raw-utf16-excluded")) {
            const name = p15nField(case, "name").string;
            try std.testing.expect(std.mem.eql(u8, name, "lone-high-surrogate-valid-raw-boundary") or std.mem.eql(u8, name, "lone-low-surrogate-original-error-raw-boundary"));
            if (std.mem.eql(u8, name, "lone-high-surrogate-valid-raw-boundary")) {
                try std.testing.expect(!high_surrogate_seen);
                high_surrogate_seen = true;
            } else {
                try std.testing.expect(!low_surrogate_seen);
                low_surrogate_seen = true;
            }
            try std.testing.expect(p15nHasRawSurrogate(p15nField(case, "original")));
            try std.testing.expect(std.mem.indexOf(u8, p15nField(case, "rawArgumentsJson").string, "\\ud") != null);
            excluded += 1;
            continue;
        }
        supported += 1;
        var arena = std.heap.ArenaAllocator.init(p15n_alloc);
        defer arena.deinit();
        const input = try p15nDecode(arena.allocator(), p15nField(case, "original"));
        const untouched = try p15nDecode(arena.allocator(), p15nField(case, "original"));
        var before = try state.read();
        defer before.deinit();
        var prepared = try prepare(p15n_alloc, p15nTool(case), input);
        defer prepared.deinit();
        try p15nExpectCase(case, &prepared);
        try p15nExpectSame(untouched, input);
        var standalone = try state.read();
        defer standalone.deinit();
        try std.testing.expectEqualStrings(before.text, standalone.text);
        try std.testing.expectEqualStrings(before.details_json, standalone.details_json);
        switch (prepared.outcome) {
            .invalid => {
                failures += 1;
                if (index < 32) original_failures += 1;
                // No State.write for validation failures, including invalid suffixes.
                var after = try state.read();
                defer after.deinit();
                try std.testing.expectEqualStrings(before.text, after.text);
                try std.testing.expectEqualStrings(before.details_json, after.details_json);
            },
            .valid => |valid| {
                successes += 1;
                if (p15nTool(case) == .todo_write) {
                    var output = try state.write(valid.state_json.?);
                    defer output.deinit();
                    try p15nExpectOutput(p15nField(case, "publicResult"), output.text, output.details_json);
                    var after = try state.read();
                    defer after.deinit();
                    try p15nExpectOutput(p15nField(case, "publicReadAfter"), after.text, after.details_json);
                } else {
                    var read = try state.read();
                    defer read.deinit();
                    // Additions observe CURRENT native state, never excluded raw UTF16 state.
                    try std.testing.expectEqualStrings(before.text, read.text);
                    try std.testing.expectEqualStrings(before.details_json, read.details_json);
                    try p15nExpectOutput(p15nField(case, "publicResult"), read.text, read.details_json);
                }
            },
        }
    }
    try std.testing.expectEqual(@as(usize, 132), supported);
    try std.testing.expectEqual(@as(usize, 53), successes);
    try std.testing.expectEqual(@as(usize, 79), failures);
    try std.testing.expectEqual(@as(usize, 2), excluded);
    try std.testing.expect(high_surrogate_seen and low_surrogate_seen);
    try std.testing.expectEqual(@as(usize, 20), original_failures);
}

test "P15N raw lexeme semantic inputs retain tags bytes and diagnostic key ordering" {
    var fixture = try P15NFixture.init();
    defer fixture.deinit();
    for (fixture.cases()) |case| {
        if (!p15nIs(p15nField(case, "domain"), "supported-semantic")) continue;
        // Duplicate raw decoding is outside this module; its resolved semantic
        // graph is already covered by the sequence above.
        if (p15nIs(p15nField(case, "category"), "raw-parser-boundary")) continue;
        const raw = p15nField(case, "rawArgumentsJson").string;
        const parsed = try std.json.parseFromSlice(P15NValue, p15n_alloc, raw, .{ .allocate = .alloc_always, .parse_numbers = false });
        defer parsed.deinit();
        const untouched = try std.json.parseFromSlice(P15NValue, p15n_alloc, raw, .{ .allocate = .alloc_always, .parse_numbers = false });
        defer untouched.deinit();
        var prepared = try prepare(p15n_alloc, p15nTool(case), parsed.value);
        defer prepared.deinit();
        try p15nExpectCase(case, &prepared);
        try p15nExpectSame(untouched.value, parsed.value);
    }
}

fn p15nReplaceNumbers(value: *P15NValue, number: P15NValue) void {
    switch (value.*) {
        .integer, .float, .number_string => value.* = number,
        .array => |*a| for (a.items) |*item| { p15nReplaceNumbers(item, number); },
        .object => |*o| for (o.values()) |*item| { p15nReplaceNumbers(item, number); },
        else => {},
    }
}

fn p15nNumericVariant(witness: P15NValue, number: P15NValue) !void {
    var arena = std.heap.ArenaAllocator.init(p15n_alloc);
    defer arena.deinit();
    for ([_][]const u8{ "readOriginal", "writeOriginal", "invalidOriginal" }, 0..) |field, index| {
        var input = try p15nDecode(arena.allocator(), p15nField(witness, field));
        p15nReplaceNumbers(&input, number);
        var untouched = try p15nDecode(arena.allocator(), p15nField(witness, field));
        p15nReplaceNumbers(&untouched, number);
        var prepared = try prepare(p15n_alloc, if (index == 0) .todo_read else .todo_write, input);
        defer prepared.deinit();
        try p15nExpectSame(untouched, input);
        if (index == 2) {
            try std.testing.expect(prepared.outcome == .invalid);
            try std.testing.expectEqualStrings(p15nField(witness, "invalidMessage").string, prepared.outcome.invalid);
        } else {
            const valid = try p15nValid(&prepared);
            try p15nExpectSnapshot(p15nField(witness, if (index == 0) "readOriginal" else "writeNormalized"), valid.normalized);
            if (index == 0) {
                try std.testing.expect(valid.state_json == null);
            } else {
                try std.testing.expect(valid.state_json != null);
                const expected = try std.json.parseFromSlice(P15NValue, p15n_alloc, p15nField(witness, "stateJson").string, .{});
                defer expected.deinit();
                const actual = try std.json.parseFromSlice(P15NValue, p15n_alloc, valid.state_json.?, .{});
                defer actual.deinit();
                try p15nExpectSame(expected.value, actual.value);
            }
        }
    }
}

test "P15N 32 binary64 witnesses cover float number_string integer and nested unknown leaves" {
    var fixture = try P15NFixture.init();
    defer fixture.deinit();
    const observations = p15nField(fixture.parsed.value, "numericObservations").array.items;
    const witnesses = p15nField(fixture.parsed.value, "numericNativeWitnesses").array.items;
    try std.testing.expectEqual(@as(usize, 32), observations.len);
    try std.testing.expectEqual(observations.len, witnesses.len);
    var integer_variants: usize = 0;
    for (observations, witnesses) |observation, witness| {
        try std.testing.expectEqualStrings(p15nField(observation, "name").string, p15nField(witness, "name").string);
        const bits = try std.fmt.parseInt(u64, p15nField(observation, "binary64HexBE").string, 16);
        try p15nNumericVariant(witness, .{ .float = @bitCast(bits) });
        try p15nNumericVariant(witness, .{ .number_string = p15nField(observation, "rawLexeme").string });
        for (p15nField(witness, "integerVariants").array.items) |integer| {
            try p15nNumericVariant(witness, .{ .integer = integer.integer });
            integer_variants += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 14), integer_variants);
}

fn p15nReadUnknown(alloc: P15NAlloc, value: P15NValue) !P15NValue {
    var input = p15nObject(alloc);
    try input.object.put(alloc, "x", value);
    return input;
}

test "P15N invalid semantic UTF8 NaN and non JSON numeric grammar are native errors" {
    const bad_strings = [_][]const u8{ "\xff", "\xc0\xaf", "\xed\xa0\x80", "\xed\xbf\xbf", "\xf4\x90\x80\x80", "\xe2\x82", "\x80" };
    var arena = std.heap.ArenaAllocator.init(p15n_alloc);
    defer arena.deinit();
    const alloc = arena.allocator();
    for (bad_strings) |bytes| {
        const leaf: P15NValue = .{ .string = bytes };
        try std.testing.expectError(error.InvalidValue, prepare(p15n_alloc, .todo_read, leaf));
        try std.testing.expectError(error.InvalidValue, prepare(p15n_alloc, .todo_write, leaf));
        const input = try p15nReadUnknown(alloc, leaf);
        try std.testing.expectError(error.InvalidValue, prepare(p15n_alloc, .todo_read, input));
        try std.testing.expectError(error.InvalidValue, prepare(p15n_alloc, .todo_write, input));
        var key_input = p15nObject(alloc);
        try key_input.object.put(alloc, bytes, .null);
        try std.testing.expectError(error.InvalidValue, prepare(p15n_alloc, .todo_read, key_input));
        try std.testing.expectEqualStrings(bytes, key_input.object.keys()[0]);
    }
    for ([_]u64{ 0x7ff8000000000000, 0x7ff0000000000001, 0xfff8000000000001 }) |bits| {
        try std.testing.expectError(error.InvalidValue, prepare(p15n_alloc, .todo_read, .{ .float = @bitCast(bits) }));
        try std.testing.expectError(error.InvalidValue, prepare(p15n_alloc, .todo_write, .{ .float = @bitCast(bits) }));
        var nested = p15nArray(alloc);
        try nested.array.append(.{ .float = @bitCast(bits) });
        const input = try p15nReadUnknown(alloc, nested);
        try std.testing.expectError(error.InvalidValue, prepare(p15n_alloc, .todo_read, input));
        try std.testing.expectError(error.InvalidValue, prepare(p15n_alloc, .todo_write, input));
        try std.testing.expectEqual(bits, @as(u64, @bitCast(input.object.get("x").?.array.items[0].float)));
    }
    const invalid_numbers = [_][]const u8{ "", "Infinity", "-Infinity", "NaN", "+1", "01", "-01", "00", " 1", "1 ", "0x10", "1_0", ".1", "1.", "1e", "1e+", "--1", "1e-", "1\n", "\xff" };
    for (invalid_numbers) |text| {
        try std.testing.expectError(error.InvalidValue, prepare(p15n_alloc, .todo_read, .{ .number_string = text }));
        try std.testing.expectError(error.InvalidValue, prepare(p15n_alloc, .todo_write, .{ .number_string = text }));
        const input = try p15nReadUnknown(alloc, .{ .number_string = text });
        try std.testing.expectError(error.InvalidValue, prepare(p15n_alloc, .todo_read, input));
        try std.testing.expectError(error.InvalidValue, prepare(p15n_alloc, .todo_write, input));
        try std.testing.expectEqualStrings(text, input.object.get("x").?.number_string);
    }
}

fn p15nExpectValidRead(input: P15NValue) !void {
    var prepared = try prepare(p15n_alloc, .todo_read, input);
    defer prepared.deinit();
    const valid = try p15nValid(&prepared);
    try std.testing.expect(valid.state_json == null);
    // Boundary trees here contain no numeric leaves requiring tag canonicalization.
    try p15nExpectSame(input, valid.normalized);
}

fn p15nExpectInputLimit(input: P15NValue) !void {
    try std.testing.expectError(error.InputLimit, prepare(p15n_alloc, .todo_read, input));
    // Resource preflight must reject before allocating a candidate graph.
    var failing = std.testing.FailingAllocator.init(p15n_alloc, .{ .fail_index = 0 });
    try std.testing.expectError(error.InputLimit, prepare(failing.allocator(), .todo_read, input));
}

test "P15N container depth 32 and 33 count the root and unknown containers" {
    for ([_]usize{ 31, 32 }) |array_count| {
        var arena = std.heap.ArenaAllocator.init(p15n_alloc);
        defer arena.deinit();
        const alloc = arena.allocator();
        var chain: P15NValue = .null;
        for (0..array_count) |_| {
            var next = p15nArray(alloc);
            try next.array.append(chain);
            chain = next;
        }
        const input = try p15nReadUnknown(alloc, chain);
        if (array_count == 31) try p15nExpectValidRead(input) else try p15nExpectInputLimit(input);
    }
}

test "P15N 65536 total values accepted and 65537 rejected including unknown data" {
    for ([_]usize{ 65534, 65535 }) |leaf_count| {
        var arena = std.heap.ArenaAllocator.init(p15n_alloc);
        defer arena.deinit();
        const alloc = arena.allocator();
        var leaves = p15nArray(alloc);
        try leaves.array.appendNTimes(.null, leaf_count);
        const input = try p15nReadUnknown(alloc, leaves);
        if (leaf_count == 65534) try p15nExpectValidRead(input) else try p15nExpectInputLimit(input);
    }
}

test "P15N one MiB aggregate decoded keys and strings exact and plus one" {
    for ([_]usize{ 1024 * 1024 - 1, 1024 * 1024 }) |length| {
        var arena = std.heap.ArenaAllocator.init(p15n_alloc);
        defer arena.deinit();
        const alloc = arena.allocator();
        const bytes = try alloc.alloc(u8, length);
        @memset(bytes, 'a');
        const input = try p15nReadUnknown(alloc, .{ .string = bytes });
        if (length == 1024 * 1024 - 1) try p15nExpectValidRead(input) else try p15nExpectInputLimit(input);
        var key_input = p15nObject(alloc);
        try key_input.object.put(alloc, bytes, .{ .string = "x" });
        if (length == 1024 * 1024 - 1) try p15nExpectValidRead(key_input) else try p15nExpectInputLimit(key_input);
    }
}

test "P15N string storage counts UTF8 bytes shared occurrences and numeric lexeme backing" {
    var arena = std.heap.ArenaAllocator.init(p15n_alloc);
    defer arena.deinit();
    const alloc = arena.allocator();
    const unicode = try alloc.alloc(u8, 1024 * 1024 - 2);
    for (0..unicode.len / 2) |i| @memcpy(unicode[i * 2 ..][0..2], "\xc3\xa9");
    var unicode_input = p15nObject(alloc);
    try unicode_input.object.put(alloc, "xy", .{ .string = unicode });
    try p15nExpectValidRead(unicode_input);
    try unicode_input.object.put(alloc, "z", .null);
    try p15nExpectInputLimit(unicode_input);
    const half = try alloc.alloc(u8, (1024 * 1024 - 2) / 2);
    @memset(half, 'a');
    var shared = p15nObject(alloc);
    try shared.object.put(alloc, "a", .{ .string = half });
    try shared.object.put(alloc, "b", .{ .string = half });
    try p15nExpectValidRead(shared);
    try shared.object.put(alloc, "c", .null);
    try p15nExpectInputLimit(shared);
    for ([_]usize{ 1024 * 1024 - 1, 1024 * 1024 }) |length| {
        const lexeme = try alloc.alloc(u8, length);
        @memset(lexeme, '0');
        lexeme[1] = '.';
        const input = try p15nReadUnknown(alloc, .{ .number_string = lexeme });
        if (length == 1024 * 1024 - 1) {
            var prepared = try prepare(p15n_alloc, .todo_read, input);
            defer prepared.deinit();
            const valid = try p15nValid(&prepared);
            try std.testing.expectEqual(@as(u64, 0), try p15nNumberBits(p15nField(valid.normalized, "x")));
        } else try p15nExpectInputLimit(input);
        try std.testing.expectEqualStrings(lexeme, input.object.get("x").?.number_string);
    }
}

test "P15N maximal escaping prepares complete diagnostic without truncation" {
    var arena = std.heap.ArenaAllocator.init(p15n_alloc);
    defer arena.deinit();
    const alloc = arena.allocator();
    const bytes = try alloc.alloc(u8, 1024 * 1024 - 1);
    @memset(bytes, 0);
    const input = try p15nReadUnknown(alloc, .{ .string = bytes });
    var prepared = try prepare(p15n_alloc, .todo_write, input);
    defer prepared.deinit();
    try std.testing.expect(prepared.outcome == .invalid);
    const prefix = "Validation failed for tool \"todo_write\":\n  - todos: must have required properties todos\n\nReceived arguments:\n{\n  \"x\": \"";
    const suffix = "\"\n}";
    const message = prepared.outcome.invalid;
    try std.testing.expectEqual(prefix.len + 6 * bytes.len + suffix.len, message.len);
    try std.testing.expectEqualStrings(prefix, message[0..prefix.len]);
    for (0..bytes.len) |i| try std.testing.expectEqualStrings("\\u0000", message[prefix.len + i * 6 ..][0..6]);
    try std.testing.expectEqualStrings(suffix, message[message.len - suffix.len ..]);
    // The 16MiB OutputLimit is defense in depth. Earlier public input bounds
    // make its exact/+1 witness unreachable; no lower-limit API is invented.
}

fn p15nOverwrite(value: *P15NValue) void {
    switch (value.*) {
        .string => |bytes| @memset(@constCast(bytes), 0xa5),
        .number_string => |bytes| @memset(@constCast(bytes), '9'),
        .array => |*a| for (a.items) |*item| { p15nOverwrite(item); },
        .object => |*o| {
            for (o.keys()) |key| @memset(@constCast(key), 0xa5);
            for (o.values()) |*item| p15nOverwrite(item);
        },
        else => value.* = .null,
    }
}

test "P15N Prepared owns keys strings graph projection and diagnostics after caller destruction" {
    var fixture = try P15NFixture.init();
    defer fixture.deinit();
    for (fixture.cases()) |case| {
        if (!p15nIs(p15nField(case, "domain"), "supported-semantic")) continue;
        var arena = std.heap.ArenaAllocator.init(p15n_alloc);
        var input = p15nDecode(arena.allocator(), p15nField(case, "original")) catch |err| {
            arena.deinit();
            return err;
        };
        var prepared = prepare(p15n_alloc, p15nTool(case), input) catch |err| {
            arena.deinit();
            return err;
        };
        defer prepared.deinit();
        p15nOverwrite(&input);
        arena.deinit();
        const churn = try p15n_alloc.alloc(u8, 4096);
        defer p15n_alloc.free(churn);
        @memset(churn, 0x5a);
        try p15nExpectCase(case, &prepared);
    }
}

test "P15N repeated borrowed aliases remain unchanged and Prepared is independent" {
    var arena = std.heap.ArenaAllocator.init(p15n_alloc);
    defer arena.deinit();
    const alloc = arena.allocator();
    const text = try alloc.dupe(u8, "shared");
    var shared = p15nArray(alloc);
    try shared.array.append(.{ .string = text });
    var input = p15nObject(alloc);
    try input.object.put(alloc, "a", shared);
    try input.object.put(alloc, "b", shared);
    var prepared = try prepare(p15n_alloc, .todo_read, input);
    defer prepared.deinit();
    try p15nExpectSame(shared, p15nField(input, "a"));
    try p15nExpectSame(shared, p15nField(input, "b"));
    try std.testing.expect(p15nField(input, "a").array.items[0] == .string);
    try std.testing.expect(p15nField(input, "b").array.items[0] == .string);
    try std.testing.expectEqualStrings("shared", p15nField(input, "a").array.items[0].string);
    try std.testing.expectEqualStrings("shared", p15nField(input, "b").array.items[0].string);
    try std.testing.expectEqualStrings("shared", text);
    @memset(text, 'x');
    shared.array.items[0] = .null;
    const valid = try p15nValid(&prepared);
    try std.testing.expectEqualStrings("shared", p15nField(valid.normalized, "a").array.items[0].string);
    try std.testing.expectEqualStrings("shared", p15nField(valid.normalized, "b").array.items[0].string);
}

test "P15N borrowed number_string backing is independent after overwrite and free" {
    var arena = std.heap.ArenaAllocator.init(p15n_alloc);
    var arena_alive = true;
    defer if (arena_alive) arena.deinit();
    const alloc = arena.allocator();
    const lexeme = try alloc.dupe(u8, "9007199254740993");
    const input = try p15nReadUnknown(alloc, .{ .number_string = lexeme });
    var prepared = try prepare(p15n_alloc, .todo_read, input);
    defer prepared.deinit();
    try std.testing.expectEqualStrings("9007199254740993", lexeme);
    @memset(lexeme, '9');
    arena.deinit();
    arena_alive = false;
    const valid = try p15nValid(&prepared);
    try std.testing.expectEqual(@as(u64, 0x4340000000000000), try p15nNumberBits(p15nField(valid.normalized, "x")));
}

test "P15N State owns a successful projection after Prepared destruction" {
    const parsed = try std.json.parseFromSlice(P15NValue, p15n_alloc,
        \\{"todos":[{"content":false,"status":"pending","id":{"nested":[1]}}],"extra":{"x":1}}
    , .{});
    defer parsed.deinit();
    var prepared = try prepare(p15n_alloc, .todo_write, parsed.value);
    var alive = true;
    defer if (alive) prepared.deinit();
    const valid = try p15nValid(&prepared);
    var state = P15NState.init(p15n_alloc);
    defer state.deinit();
    var write = try state.write(valid.state_json.?);
    defer write.deinit();
    prepared.deinit();
    alive = false;
    var read = try state.read();
    defer read.deinit();
    const actual = try std.fmt.allocPrint(p15n_alloc, "{s}\n{s}\n{s}\n{s}", .{ write.text, write.details_json, read.text, read.details_json });
    defer p15n_alloc.free(actual);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "1 todos (1 pending, 0 in progress, 0 completed)
        \\
        \\[ ] false
        \\{"pending":1,"in_progress":0,"completed":0,"total":1}
        \\[ ] false
        \\{"total":1}"
    ).expectEqual(actual);
}

fn p15nOomPrepare(alloc: P15NAlloc, case: P15NValue, input: P15NValue, untouched: P15NValue) !void {
    var prepared = prepare(alloc, p15nTool(case), input) catch |err| {
        try p15nExpectSame(untouched, input);
        return err;
    };
    defer prepared.deinit();
    try p15nExpectCase(case, &prepared);
    try p15nExpectSame(untouched, input);
}

test "P15N all allocation failures free clone projection and ordered diagnostic storage" {
    var fixture = try P15NFixture.init();
    defer fixture.deinit();
    const names = [_][]const u8{ "duplicate-ids-and-all-id-types", "own-proto-nested-unknown-read", "nine-errors-first-type-then-eight", "escaped-controls-original-error", "number-positive-overflow-content" };
    var count: usize = 0;
    for (fixture.cases()) |case| {
        for (names) |name| {
            if (!p15nIs(p15nField(case, "name"), name)) continue;
            var arena = std.heap.ArenaAllocator.init(p15n_alloc);
            defer arena.deinit();
            const input = try p15nDecode(arena.allocator(), p15nField(case, "original"));
            const untouched = try p15nDecode(arena.allocator(), p15nField(case, "original"));
            try std.testing.checkAllAllocationFailures(p15n_alloc, p15nOomPrepare, .{ case, input, untouched });
            count += 1;
        }
    }
    try std.testing.expectEqual(names.len, count);
}

test "P15N backend allocation and output failures retain previous state without partial publication" {
    const parsed = try std.json.parseFromSlice(P15NValue, p15n_alloc,
        \\{"todos":[{"content":42,"status":"completed","id":99},{"content":null,"status":"in_progress"}],"extra":true}
    , .{});
    defer parsed.deinit();
    var prepared = try prepare(p15n_alloc, .todo_write, parsed.value);
    defer prepared.deinit();
    const valid = try p15nValid(&prepared);
    var success = false;
    var failure_count: usize = 0;
    for (0..512) |fail_index| {
        var state = P15NState.init(p15n_alloc);
        defer state.deinit();
        var seed = try state.write("{\"todos\":[{\"content\":\"keep\",\"status\":\"pending\"}]}");
        seed.deinit();
        var failing = std.testing.FailingAllocator.init(p15n_alloc, .{ .fail_index = fail_index });
        state.alloc = failing.allocator();
        var output = state.write(valid.state_json.?) catch |err| {
            state.alloc = p15n_alloc;
            try std.testing.expectEqual(error.OutOfMemory, err);
            failure_count += 1;
            var read = try state.read();
            defer read.deinit();
            try std.testing.expectEqualStrings("[ ] keep", read.text);
            try std.testing.expectEqualStrings("{\"total\":1}", read.details_json);
            continue;
        };
        state.alloc = p15n_alloc;
        defer output.deinit();
        success = true;
        try std.testing.expectEqualStrings("2 todos (0 pending, 1 in progress, 1 completed)\n\n[x] 42\n[~] null", output.text);
        break;
    }
    try std.testing.expect(success);
    try std.testing.expect(failure_count > 0);
    var read_success = false;
    for (0..128) |fail_index| {
        var state = P15NState.init(p15n_alloc);
        defer state.deinit();
        var seed = try state.write(valid.state_json.?);
        seed.deinit();
        var failing = std.testing.FailingAllocator.init(p15n_alloc, .{ .fail_index = fail_index });
        state.alloc = failing.allocator();
        var output = state.read() catch |err| {
            state.alloc = p15n_alloc;
            try std.testing.expectEqual(error.OutOfMemory, err);
            var read = try state.read();
            defer read.deinit();
            try std.testing.expectEqualStrings("[x] 42\n[~] null", read.text);
            try std.testing.expectEqualStrings("{\"total\":2}", read.details_json);
            continue;
        };
        state.alloc = p15n_alloc;
        defer output.deinit();
        read_success = true;
        break;
    }
    try std.testing.expect(read_success);
}
