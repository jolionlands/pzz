//! Shared budget for every retained session JSON tree, in both profiles.
const std = @import("std");
const pi_json = @import("pi_json.zig");

/// Count simultaneously open object/array containers in a complete JSONL line.
/// Keep recursive Value.jsonStringify and Stringify's fixed 256-state stack far
/// below their limits, including when a caller supplies an already-built Value.
pub const max_depth: usize = 64;
pub const max_bytes: usize = 256 * 1024 * 1024;
/// entry -> message -> content array -> toolCall block -> arguments.
pub const argument_parents: usize = 4;
pub const argument_depth: usize = max_depth - argument_parents;
pub const Error = error{ SessionJsonDepthExceeded, SessionTooLarge, InvalidSessionJson, OutOfMemory };

/// Session bounds, explicitly supplied to the shared parser rather than its
/// smaller streaming-arguments defaults. Each JSON node consumes at least one
/// input byte; validation, parsing and document number copies take three passes.
pub fn piLimits(raw_len: usize, parent_depth: usize) @import("../pi_stream_json.zig").Limits {
    return .{
        .max_bytes = max_bytes,
        .max_depth = max_depth -| parent_depth,
        .max_nodes = raw_len +| 1,
        .max_work_bytes = raw_len *| 3,
    };
}

/// Pi JSON accepts escaped lone UTF-16 units. The preflight shares its grammar
/// with the actual decoder and allocates no tree, including on excessive depth.
/// Native legacy diagnostics continue to use checkRawDiagnostic below.
pub fn checkPiRaw(raw: []const u8, parent_depth: usize) Error!void {
    if (raw.len > max_bytes) return error.SessionTooLarge;
    if (parent_depth > max_depth) return error.SessionJsonDepthExceeded;
    pi_json.check(raw, piLimits(raw.len, parent_depth)) catch |err| switch (err) {
        error.InvalidUtf8, error.Syntax, error.UnexpectedEndOfInput => return error.InvalidSessionJson,
        error.LimitExceeded => return error.SessionJsonDepthExceeded,
        error.OutOfMemory => return error.OutOfMemory,
    };
}

/// Validate syntax and depth before allocating a dynamic Value. The scanner
/// pushes before returning an opening token: reserve the first rejected level
/// too. No recursion, nor any allocation proportional to attacker-chosen depth.
pub fn checkRaw(raw: []const u8, parent_depth: usize) Error!void {
    var syntax_cause: ?anyerror = null;
    try checkRawDiagnostic(raw, parent_depth, &syntax_cause);
}

/// Legacy import reports the scanner's original syntax cause to retain its
/// established diagnostics. Depth/size refusals still use the shared names.
pub fn checkRawDiagnostic(raw: []const u8, parent_depth: usize, syntax_cause: *?anyerror) Error!void {
    syntax_cause.* = null;
    if (raw.len > max_bytes) return error.SessionTooLarge;
    if (parent_depth > max_depth) return error.SessionJsonDepthExceeded;
    var buffer: [512]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buffer);
    var scanner = std.json.Scanner.initCompleteInput(fixed.allocator(), raw);
    defer scanner.deinit();
    scanner.ensureTotalStackCapacity(max_depth + 1) catch return error.OutOfMemory;
    var depth = parent_depth;
    while (true) {
        const token = scanner.next() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                syntax_cause.* = err;
                return error.InvalidSessionJson;
            },
        };
        switch (token) {
            .object_begin, .array_begin => {
                if (depth == max_depth) return error.SessionJsonDepthExceeded;
                depth += 1;
            },
            .object_end, .array_end => {
                if (depth == parent_depth) return error.InvalidSessionJson;
                depth -= 1;
            },
            .end_of_document => return,
            else => {},
        }
    }
}

/// Bounded DFS, including cycles in programmatically constructed Values. Keys
/// are strings, so only object values and array elements can add containers.
pub fn checkValue(root: std.json.Value, parent_depth: usize) Error!void {
    try checkValueLimit(root, parent_depth, max_bytes);
}

fn checkValueLimit(root: std.json.Value, parent_depth: usize, limit: usize) Error!void {
    _ = try valueSize(root, parent_depth, limit);
}

/// Measure the exact compact JSON bytes while checking depth. Charging every
/// container/key/leaf also bounds work on shared DAGs, not just on parsed trees.
/// Only scalar leaves reach Stringify here; arbitrary trees use the fixed DFS.
pub fn valueSize(root: std.json.Value, parent_depth: usize, limit: usize) Error!usize {
    if (parent_depth > max_depth) return error.SessionJsonDepthExceeded;
    var counter: Counter = .{ .remaining = limit };
    const Frame = struct { children: []const std.json.Value, next: usize = 0 };
    var frames: [max_depth]Frame = undefined;
    var len: usize = 0;
    var current: ?std.json.Value = root;
    while (current) |child| {
        const children: ?[]const std.json.Value = switch (child) {
            .array => |array| array.items,
            .object => |object| object.values(),
            else => null,
        };
        if (children) |items| {
            if (len == max_depth - parent_depth) return error.SessionJsonDepthExceeded;
            try counter.take(2); // brackets/braces
            if (items.len > 0) try counter.take(items.len - 1); // commas
            if (child == .object) {
                try counter.take(items.len); // colons
                for (child.object.keys()) |key| try counter.scalar(key, true);
            }
            frames[len] = .{ .children = items };
            len += 1;
        } else try counter.scalar(child, false);
        current = null;
        while (len > 0) {
            const frame = &frames[len - 1];
            if (frame.next < frame.children.len) {
                current = frame.children[frame.next];
                frame.next += 1;
                break;
            }
            len -= 1;
        }
    }
    return limit - counter.remaining;
}

/// No backing allocation and no buffer: every emitted scalar byte is charged
/// before it can consume work/output budget, including escaping and splats.
const Counter = struct {
    writer: std.Io.Writer = .{ .vtable = &.{ .drain = drain }, .buffer = &.{} },
    remaining: usize,

    fn take(self: *Counter, count: usize) error{SessionTooLarge}!void {
        if (count > self.remaining) return error.SessionTooLarge;
        self.remaining -= count;
    }

    fn scalar(self: *Counter, value: anytype, canonical_key: bool) Error!void {
        // Conservatively allow UTF-16 pair canonicalization when bounding input
        // scanning. The current session scalar writer escapes separate units;
        // either spelling preserves their UTF-16 identity. This lower bound caps
        // validation work at 3/2 of the remaining budget. Number lexemes never
        // shrink; exact escapes/quotes are still charged by the string preflight.
        const minimum = if (@TypeOf(value) == []const u8) value.len - value.len / 3 else switch (value) {
            .string => |text| text.len - text.len / 3,
            .number_string => |text| text.len,
            else => 0,
        };
        if (minimum > self.remaining) return error.SessionTooLarge;
        if (@TypeOf(value) == []const u8) {
            if (canonical_key) @import("../pi_stream_json.zig").validateKey(value) catch return error.InvalidSessionJson;
            return self.string(value);
        } else if (value == .string) return self.string(value.string);
        pi_json.scalar(&self.writer, value) catch |err| switch (err) {
            error.WriteFailed, error.SessionTooLarge => return error.SessionTooLarge,
            error.InvalidUtf8, error.InvalidNumber, error.Depth => return error.InvalidSessionJson,
        };
    }

    // The emitter already needs the exact size before writing. Reuse that
    // measurement instead of sending the string to an unbuffered sink.
    fn string(self: *Counter, text: []const u8) Error!void {
        const size = pi_json.stringSize(text) catch |err| switch (err) {
            error.InvalidUtf8 => return error.InvalidSessionJson,
            error.SessionTooLarge => return error.SessionTooLarge,
        };
        try self.take(size);
    }

    fn drain(writer: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *Counter = @fieldParentPtr("writer", writer);
        if (data.len == 0) return 0;
        var size: usize = 0;
        for (data[0 .. data.len - 1]) |part| {
            if (part.len > self.remaining - size) return error.WriteFailed;
            size += part.len;
        }
        const last = data[data.len - 1];
        if (last.len != 0 and splat > (self.remaining - size) / last.len) return error.WriteFailed;
        size += last.len * splat;
        self.remaining -= size;
        return size;
    }
};

test "session depth: Value budgets count escaped bytes and repeated DAG children" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var shared: std.json.Value = .null;
    for (0..8) |_| {
        var array: std.json.Array = .init(alloc);
        try array.append(shared);
        try array.append(shared);
        shared = .{ .array = array };
    }
    try std.testing.expectError(error.SessionTooLarge, checkValueLimit(shared, 0, 64));
    const scalar: std.json.Value = .{ .string = "\x00\n\"\\" };
    const raw = try std.json.Stringify.valueAlloc(alloc, scalar, .{});
    try checkValueLimit(scalar, 0, raw.len);
    try std.testing.expectError(error.SessionTooLarge, checkValueLimit(scalar, 0, raw.len - 1));
    var object = try std.json.ObjectMap.init(alloc, &.{"\x00\n\"\\"}, &.{scalar});
    defer object.deinit(alloc);
    const value: std.json.Value = .{ .object = object };
    const object_raw = try std.json.Stringify.valueAlloc(alloc, value, .{});
    try checkValueLimit(value, 0, object_raw.len);
    try std.testing.expectError(error.SessionTooLarge, checkValueLimit(value, 0, object_raw.len - 1));
}

test "session depth: preflight counts containers and reserves the argument envelope" {
    const alloc = std.testing.allocator;
    const fixture = @import("depth_fixture.zig");
    const exact = try fixture.nested(alloc, max_depth);
    defer alloc.free(exact);
    try checkRaw(exact, 0);
    const args = try fixture.nested(alloc, argument_depth);
    defer alloc.free(args);
    try checkRaw(args, argument_parents);
    const excess = try fixture.nested(alloc, argument_depth + 1);
    defer alloc.free(excess);
    try std.testing.expectError(error.SessionJsonDepthExceeded, checkRaw(excess, argument_parents));
    try checkRaw("{\"x\":\"[{}]\\\"\\\\\",\"y\":[{},[]]}", 0);
    for ([_][]const u8{ "{", "[}", "[] []", "{\"a\":1,}", "\"bad\\x\"" }) |invalid| {
        try std.testing.expectError(error.InvalidSessionJson, checkRaw(invalid, 0));
    }
}

test "session depth: raw and Value guards reject 300 and 100000 containers iteratively" {
    const alloc = std.testing.allocator;
    const fixture = @import("depth_fixture.zig");
    for (fixture.levels) |levels| {
        const raw = try fixture.nested(alloc, levels);
        defer alloc.free(raw);
        try std.testing.expectError(error.SessionJsonDepthExceeded, checkRaw(raw, 0));
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        var value: std.json.Value = .null;
        for (0..levels) |_| {
            var array: std.json.Array = .init(arena.allocator());
            try array.append(value);
            value = .{ .array = array };
        }
        try std.testing.expectError(error.SessionJsonDepthExceeded, checkValue(value, 0));
    }
}

test "session depth: fixed Value stack accepts exact budget and rejects cyclic values" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var value: std.json.Value = .null;
    for (0..max_depth) |_| {
        var array: std.json.Array = .init(alloc);
        try array.append(value);
        value = .{ .array = array };
    }
    try checkValue(value, 0);
    try std.testing.expectError(error.SessionJsonDepthExceeded, checkValue(value, 1));
    var cyclic: std.json.Array = .init(alloc);
    try cyclic.append(.null);
    cyclic.items[0] = .{ .array = cyclic };
    try std.testing.expectError(error.SessionJsonDepthExceeded, checkValue(.{ .array = cyclic }, 0));
}
