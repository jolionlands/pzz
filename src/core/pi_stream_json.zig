//! Standalone CORE06 increment2b groundwork. No provider/native-mode wiring.
//!
//! Sources: Pi 0.85.1 utils/json-parse.js:1-112 (in .parity-notes/pi/pi-ai/dist),
//! partial-json 0.1.7 dist/index.js:37-219. Installed dependency now supplied in
//! .parity-notes/deps-codex-20261026/partial-json (dist/index.js SHA256
//! 23f750aa1170c830b7ef180135852317886cc58ce7d2597e5eeee044539072c7).
//! The owned reference/provenance artifacts replay the lead's pinned 103-case
//! Mac oracle recording; no Node oracle is executed by this helper or its tests.
//! Keep the four attempts in source order: strict, repaired strict, partial original,
//! partial repaired. Container partial success intentionally suppresses later repair.
//!
//! Input defaults to validated UTF-8; transport decoding belongs to the caller.
//! For a lossless JavaScript UTF-16 string carrier select input_encoding=.wtf8:
//! this also admits encoded lone surrogate units, but never other malformed bytes.
//! Parsed strings/keys are canonical WTF-8 (adjacent surrogate pairs combine),
//! including lone raw/escaped UTF-16 surrogates. Public clone/stringify enforce
//! canonical object keys; concatenated-unit string VALUES remain accepted. Do not feed those bytes blindly
//! to a strict UTF-8 encoder. repairJson preserves the input's carrier bytes.
//! Numbers are
//! JS binary64, including negative zero, NaN and infinities. Objects expose own
//! properties only, in insertion order (not JS integer-key enumeration order).
//! Partial assignment to __proto__ follows the inherited setter's own-property
//! effects; prototype identity is not represented. Strict parsing preserves the key.
//!
//! Syntax failures follow Pi's {} fallback; allocation, encoding and resource
//! errors propagate, even inside partial containers. Limits are deliberate host
//! safety boundaries absent in JS: input bytes, parse-value work per attempt,
//! cumulative parsing/reparse/search bytes across all attempts, and container
//! depth capped at 128 even if the caller raises max_depth. The cumulative byte
//! budget prevents PJ's reversed-substring number fallback from retaining a large
//! decoded prefix thousands of times in the result arena.
const std = @import("std");
const jstext = @import("jstext.zig");
const Allocator = std.mem.Allocator;
pub const Error = error{ OutOfMemory, InvalidUtf8, LimitExceeded };
/// UTF-8 is the transport default. WTF-8 is a lossless carrier for JavaScript
/// UTF-16 strings, including raw lone surrogates (not replacement decoding).
pub const InputEncoding = enum { utf8, wtf8 };
pub const Limits = struct {
    input_encoding: InputEncoding = .utf8,
    max_bytes: usize = 1024 * 1024,
    max_depth: usize = 64,
    max_nodes: usize = 65536,
    max_work_bytes: usize = 16 * 1024 * 1024,
};
pub const Value = union(enum) {
    null,
    bool: bool,
    number: f64,
    string: []const u8,
    array: []const Value,
    object: Object,
};

/// Own-property projection. Prototype identity/inherited lookup is intentionally
/// not exposed. The internal setter flag preserves __proto__ assignment effects
/// on own properties, including a prior assignment of a null prototype.
pub const Object = struct {
    properties: std.StringArrayHashMapUnmanaged(Value) = .{},
    inherits_proto_setter: bool = true,

    pub fn keys(self: Object) []const []const u8 {
        return self.properties.keys();
    }
    pub fn values(self: Object) []const Value {
        return self.properties.values();
    }
    pub fn get(self: Object, key: []const u8) ?Value {
        return self.properties.get(key);
    }
    fn put(self: *Object, a: Allocator, key: []const u8, value: Value) error{OutOfMemory}!void {
        try self.properties.put(a, key, value);
    }
    fn assign(self: *Object, a: Allocator, key: []const u8, value: Value) error{OutOfMemory}!void {
        if (std.mem.eql(u8, key, "__proto__") and self.inherits_proto_setter and !self.properties.contains(key)) {
            switch (value) {
                .null => self.inherits_proto_setter = false,
                .object => |obj| self.inherits_proto_setter = obj.inherits_proto_setter and !obj.properties.contains("__proto__"),
                .array => self.inherits_proto_setter = true,
                else => {}, // The JS setter ignores non-object, non-null values.
            }
            return;
        }
        try self.put(a, key, value);
    }
};

/// Owns every value/key/string; nothing borrows input. Move-only by convention.
/// Keep until all consumers finish; deinit exactly once. No allocator is retained
/// in child values, so moving this result before deinit is safe.
pub const Parsed = struct {
    arena: std.heap.ArenaAllocator,
    value: Value,
    pub fn deinit(self: *Parsed) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub const StrictError = Error || error{ Syntax, UnexpectedEndOfInput };
pub const StringifyError = Error || jstext.NumberError;

/// JSON.parse only: no repair, partial acceptance or {} syntax fallback. Owns
/// all decoded storage just like parseStreamingJson. Syntax classes are stable
/// host classes, not a claim to reproduce arbitrary V8 error messages.
pub fn parseStrict(alloc: Allocator, input: []const u8, limits: Limits) StrictError!Parsed {
    var work = try validateForParse(input, limits);
    var arena = std.heap.ArenaAllocator.init(alloc);
    errdefer arena.deinit();
    try work.charge(input.len);
    var nodes: usize = 0;
    var parser: Parser = .{ .a = arena.allocator(), .text = input, .limits = limits, .nodes = &nodes, .work = &work };
    const value = parser.strictDocument(0) catch |err| switch (err) {
        error.Syntax => return if (parser.unexpected_end) error.UnexpectedEndOfInput else error.Syntax,
        else => return err,
    };
    return .{ .arena = arena, .value = value };
}

/// Strict document projection using the SAME grammar/string decoder as parseStrict.
/// Numeric tokens remain owned number_string lexemes, without binary64 conversion.
/// Object insertion order (including numeric keys) is retained. Use an arena: all
/// results and failed-parse scratch belong to alloc; nothing borrows input.
pub fn parseDocumentLeaky(alloc: Allocator, input: []const u8, limits: Limits) StrictError!std.json.Value {
    var work = try validateForParse(input, limits);
    try work.charge(input.len);
    var nodes: usize = 0;
    var parser: ParserFor(.document) = .{ .a = alloc, .text = input, .limits = limits, .nodes = &nodes, .work = &work };
    return parser.strictDocument(0) catch |err| switch (err) {
        error.Syntax => if (parser.unexpected_end) error.UnexpectedEndOfInput else error.Syntax,
        else => err,
    };
}

/// Allocation-free strict syntax/depth/node preflight. Uses the same parser with
/// its result sink disabled; a failing allocator is never consulted.
pub fn validateStrict(input: []const u8, limits: Limits) StrictError!void {
    var work = try validateForParse(input, limits);
    try work.charge(input.len);
    var nodes: usize = 0;
    var parser: Parser = .{ .a = undefined, .text = input, .limits = limits, .nodes = &nodes, .work = &work, .check_only = true };
    _ = parser.strictDocument(0) catch |err| switch (err) {
        error.Syntax => return if (parser.unexpected_end) error.UnexpectedEndOfInput else error.Syntax,
        else => return err,
    };
}

/// Validate a JSON numeric lexeme without converting or allocating it.
pub fn validateNumber(text: []const u8) error{Syntax}!void {
    var nodes: usize = 0;
    var work: Work = .{ .remaining = text.len };
    var parser: Parser = .{ .a = undefined, .text = text, .limits = .{}, .nodes = &nodes, .work = &work, .check_only = true };
    _ = try parser.numberToken();
    if (parser.i != text.len) return error.Syntax;
}

/// Validate the lossless WTF-8 string carrier. Unlike transport input validation,
/// this accepts isolated UTF-16 units and rejects malformed byte sequences.
pub fn validateString(text: []const u8) error{InvalidUtf8}!void {
    try validateText(text, false);
}

/// Object map identity is byte-based. Parsed keys are canonical; programmatic
/// keys must obey that same invariant so distinct byte keys cannot name one JS
/// property. Isolated units remain valid, and string VALUES may be concatenated.
pub fn validateKey(text: []const u8) error{InvalidUtf8}!void {
    try validateText(text, true);
}

fn validateText(text: []const u8, canonical_key: bool) error{InvalidUtf8}!void {
    var i: usize = 0;
    var high = false;
    while (i < text.len) {
        const point = try textPoint(text[i..]);
        if (canonical_key and high and point.cp >= 0xdc00 and point.cp <= 0xdfff) return error.InvalidUtf8;
        high = point.cp >= 0xd800 and point.cp <= 0xdbff;
        i += point.width;
    }
}

/// Independently owns every key/string/child, including the Object setter flag.
/// Move Parsed to its final owner; deinit exactly once. Never deinit child Values.
/// The source may be destroyed immediately after return. Limits bound container
/// depth (hard cap 128), nodes, total string/key carrier bytes and traversal work.
/// Value strings are WTF-8 regardless of Limits.input_encoding (an input setting).
pub fn clone(alloc: Allocator, value: Value, limits: Limits) Error!Parsed {
    var walk = ValueWalk.init(limits);
    try walk.check(value, 0);
    var arena = std.heap.ArenaAllocator.init(alloc);
    errdefer arena.deinit();
    const copied = try cloneValue(arena.allocator(), value);
    return .{ .arena = arena, .value = copied };
}

/// JSON.stringify projection of the own-property Value model. Finite numbers use
/// the existing JS number renderer; nonfinite numbers become null and -0 becomes
/// 0 here only. Numeric index keys precede other insertion-ordered own keys.
/// Lone UTF-16 units become escapes; pairs remain UTF-8. Source is never mutated.
/// Caller frees returned bytes. max_bytes also bounds output bytes; work includes
/// validation and output bytes. Invalid carrier bytes and all failures propagate.
pub fn stringify(alloc: Allocator, value: Value, limits: Limits) StringifyError![]u8 {
    var walk = ValueWalk.init(limits);
    try walk.check(value, 0);
    var out: Projection = .{ .alloc = alloc, .limit = limits.max_bytes, .work = walk.work };
    errdefer out.bytes.deinit(alloc);
    try out.value(value);
    return out.bytes.toOwnedSlice(alloc);
}

const ValueWalk = struct {
    limits: Limits,
    nodes: usize = 0,
    bytes: usize = 0,
    work: Work,

    fn init(limits: Limits) ValueWalk {
        return .{ .limits = limits, .work = .{ .remaining = limits.max_work_bytes } };
    }
    fn text(self: *ValueWalk, bytes: []const u8, canonical_key: bool) Error!void {
        if (bytes.len > self.limits.max_bytes - self.bytes) return error.LimitExceeded;
        self.bytes += bytes.len;
        try self.work.charge(bytes.len);
        if (canonical_key) try validateKey(bytes) else try validateString(bytes);
    }
    fn check(self: *ValueWalk, v: Value, depth: usize) Error!void {
        if (self.nodes >= self.limits.max_nodes) return error.LimitExceeded;
        self.nodes += 1;
        try self.work.charge(1);
        switch (v) {
            .null, .bool, .number => {},
            .string => |s| try self.text(s, false),
            .array => |items| {
                if (depth >= @min(self.limits.max_depth, 128)) return error.LimitExceeded;
                for (items) |item| try self.check(item, depth + 1);
            },
            .object => |obj| {
                if (depth >= @min(self.limits.max_depth, 128)) return error.LimitExceeded;
                for (obj.keys(), obj.values()) |key, child| {
                    try self.text(key, true);
                    try self.check(child, depth + 1);
                }
            },
        }
    }
};

fn cloneValue(alloc: Allocator, v: Value) error{OutOfMemory}!Value {
    return switch (v) {
        .null, .bool, .number => v,
        .string => |s| .{ .string = try alloc.dupe(u8, s) },
        .array => |items| blk: {
            const copied = try alloc.alloc(Value, items.len);
            for (items, copied) |item, *dest| dest.* = try cloneValue(alloc, item);
            break :blk .{ .array = copied };
        },
        .object => |obj| blk: {
            var copied: Object = .{ .inherits_proto_setter = obj.inherits_proto_setter };
            for (obj.keys(), obj.values()) |key, child|
                try copied.put(alloc, try alloc.dupe(u8, key), try cloneValue(alloc, child));
            break :blk .{ .object = copied };
        },
    };
}

// Array-index property names, ECMAScript OrdinaryOwnPropertyKeys: 0..2^32-2
// in canonical decimal spelling. 2^32-1, -0 and leading zeros are string keys.
fn indexKey(key: []const u8) ?u32 {
    if (key.len == 0 or key.len > 10 or (key.len > 1 and key[0] == '0')) return null;
    var n: u64 = 0;
    for (key) |c| {
        if (!std.ascii.isDigit(c)) return null;
        n = n * 10 + c - '0';
    }
    return if (n < 4294967295) @intCast(n) else null;
}

fn keyBefore(keys: []const []const u8, left: usize, right: usize) bool {
    const l = indexKey(keys[left]);
    const r = indexKey(keys[right]);
    if (l) |n| return if (r) |m| n < m else true;
    return if (r != null) false else left < right;
}

const Projection = struct {
    alloc: Allocator,
    limit: usize,
    work: Work,
    bytes: std.ArrayList(u8) = .empty,

    fn add(self: *Projection, bytes: []const u8) Error!void {
        if (bytes.len > self.limit - self.bytes.items.len) return error.LimitExceeded;
        try self.work.charge(bytes.len);
        try self.bytes.appendSlice(self.alloc, bytes);
    }
    fn escapeUnit(self: *Projection, unit: u21) Error!void {
        const hex = "0123456789abcdef";
        try self.add(&.{ '\\', 'u', hex[(unit >> 12) & 15], hex[(unit >> 8) & 15], hex[(unit >> 4) & 15], hex[unit & 15] });
    }
    fn string(self: *Projection, text: []const u8) Error!void {
        try self.add("\"");
        var at: usize = 0;
        while (at < text.len) {
            const point = try textPoint(text[at..]);
            at += point.width;
            switch (point.cp) {
                '"' => try self.add("\\\""),
                '\\' => try self.add("\\\\"),
                8 => try self.add("\\b"),
                12 => try self.add("\\f"),
                10 => try self.add("\\n"),
                13 => try self.add("\\r"),
                9 => try self.add("\\t"),
                0...7, 11, 14...31 => try self.escapeUnit(point.cp),
                0xd800...0xdbff => {
                    if (at < text.len) {
                        const low = try textPoint(text[at..]);
                        if (low.cp >= 0xdc00 and low.cp <= 0xdfff) {
                            var bytes: [4]u8 = undefined;
                            const cp = 0x10000 + (point.cp - 0xd800) * 1024 + low.cp - 0xdc00;
                            const n = std.unicode.utf8Encode(cp, &bytes) catch return error.InvalidUtf8;
                            try self.add(bytes[0..n]);
                            at += low.width;
                            continue;
                        }
                    }
                    try self.escapeUnit(point.cp);
                },
                0xdc00...0xdfff => try self.escapeUnit(point.cp),
                else => try self.add(text[at - point.width .. at]),
            }
        }
        try self.add("\"");
    }
    fn value(self: *Projection, v: Value) StringifyError!void {
        switch (v) {
            .null => try self.add("null"),
            .bool => |b| try self.add(if (b) "true" else "false"),
            .number => |n| if (!std.math.isFinite(n)) {
                try self.add("null");
            } else {
                var buffer: [64]u8 = undefined;
                try self.add(try jstext.numberText(&buffer, n));
            },
            .string => |s| try self.string(s),
            .array => |items| {
                try self.add("[");
                for (items, 0..) |item, i| {
                    if (i != 0) try self.add(",");
                    try self.value(item);
                }
                try self.add("]");
            },
            .object => |obj| {
                const order = try self.alloc.alloc(usize, obj.keys().len);
                defer self.alloc.free(order);
                for (order, 0..) |*slot, i| slot.* = i;
                std.mem.sort(usize, order, obj.keys(), keyBefore);
                try self.add("{");
                for (order, 0..) |index, i| {
                    if (i != 0) try self.add(",");
                    try self.string(obj.keys()[index]);
                    try self.add(":");
                    try self.value(obj.values()[index]);
                }
                try self.add("}");
            },
        }
    }
};

const TextPoint = struct { cp: u21, width: u3 };
fn textPoint(text: []const u8) error{InvalidUtf8}!TextPoint {
    if (text.len == 0) return error.InvalidUtf8;
    const width = std.unicode.utf8ByteSequenceLength(text[0]) catch return error.InvalidUtf8;
    if (width > text.len) return error.InvalidUtf8;
    const bytes = text[0..width];
    // UTF-8's sole extension here: WTF-8's three-byte lone surrogate units.
    if (width == 3 and bytes[0] == 0xed and bytes[1] >= 0xa0 and bytes[1] <= 0xbf and bytes[2] >= 0x80 and bytes[2] <= 0xbf) {
        return .{ .cp = 0xd000 + (@as(u21, bytes[1] & 63) << 6) + (bytes[2] & 63), .width = width };
    }
    return .{ .cp = std.unicode.utf8Decode(bytes) catch return error.InvalidUtf8, .width = width };
}

// Charge before scanning untrusted transport bytes, not after validation. The
// same Work continues through trimming, all parse attempts and retained copies.
fn validateForParse(input: []const u8, limits: Limits) Error!Work {
    var work: Work = .{ .remaining = limits.max_work_bytes };
    try work.charge(input.len);
    try validate(input, limits);
    return work;
}

fn validate(input: []const u8, limits: Limits) Error!void {
    if (input.len > limits.max_bytes) return error.LimitExceeded;
    switch (limits.input_encoding) {
        .utf8 => if (!std.unicode.utf8ValidateSlice(input)) return error.InvalidUtf8,
        .wtf8 => {
            var i: usize = 0;
            while (i < input.len) i += (try textPoint(input[i..])).width;
        },
    }
}

/// Returns an independently allocated byte slice; caller frees with alloc.free.
/// Only max_bytes applies here (output expansion is at most 6x input bytes).
/// This repairs string literals only, not JSON grammar or incomplete unicode
/// escapes. In particular, invalid \u digits remain invalid (Pi lines 50-62).
pub fn repairJson(alloc: Allocator, input: []const u8, limits: Limits) Error![]u8 {
    try validate(input, limits);
    return repair(alloc, input);
}

fn repair(alloc: Allocator, input: []const u8) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var inside = false;
    var i: usize = 0;
    while (i < input.len) : (i += 1) {
        const c = input[i];
        if (!inside) {
            try out.append(alloc, c);
            if (c == '"') inside = true;
            continue;
        }
        switch (c) {
            '"' => {
                try out.append(alloc, c);
                inside = false;
            },
            '\\' => {
                if (i + 1 == input.len) {
                    try out.appendSlice(alloc, "\\\\");
                    continue;
                }
                // Pi copies a valid \uXXXX as one unit. For invalid digits it
                // still copies \u, since u is in VALID_JSON_ESCAPES.
                if (input[i + 1] == 'u' and i + 6 <= input.len and hex4(input[i + 2 ..][0..4]) != null) {
                    try out.appendSlice(alloc, input[i..][0..6]);
                    i += 5;
                    continue;
                }
                switch (input[i + 1]) {
                    '"', '\\', '/', 'b', 'f', 'n', 'r', 't', 'u' => {
                        try out.appendSlice(alloc, input[i..][0..2]);
                        i += 1;
                    },
                    else => try out.appendSlice(alloc, "\\\\"),
                }
            },
            0...0x1f => switch (c) {
                8 => try out.appendSlice(alloc, "\\b"),
                12 => try out.appendSlice(alloc, "\\f"),
                10 => try out.appendSlice(alloc, "\\n"),
                13 => try out.appendSlice(alloc, "\\r"),
                9 => try out.appendSlice(alloc, "\\t"),
                else => {
                    const hex = "0123456789abcdef";
                    try out.appendSlice(alloc, &.{ '\\', 'u', '0', '0', hex[c >> 4], hex[c & 15] });
                },
            },
            else => try out.append(alloc, c),
        }
    }
    return out.toOwnedSlice(alloc);
}

/// Syntax errors become {}; system failures never do. The returned arena also
/// holds scratch from failed attempts, at most four bounded parsing attempts.
pub fn parseStreamingJson(alloc: Allocator, input: []const u8, limits: Limits) Error!Parsed {
    var work = try validateForParse(input, limits);
    try work.charge(input.len);
    const trimmed = jstext.trim(input);
    var arena = std.heap.ArenaAllocator.init(alloc);
    errdefer arena.deinit();
    const a = arena.allocator();
    if (trimmed.len == 0) return .{ .arena = arena, .value = .{ .object = .{} } };
    if (try attempt(a, input, limits, &work, false)) |v| return .{ .arena = arena, .value = v };
    try work.charge(input.len);
    const repaired = try repair(a, input);
    if (!std.mem.eql(u8, repaired, input)) {
        if (try attempt(a, repaired, limits, &work, false)) |v| return .{ .arena = arena, .value = v };
    }
    if (try attempt(a, trimmed, limits, &work, true)) |v| return .{ .arena = arena, .value = nonNull(v) };
    try work.charge(repaired.len);
    if (try attempt(a, jstext.trim(repaired), limits, &work, true)) |v| return .{ .arena = arena, .value = nonNull(v) };
    return .{ .arena = arena, .value = .{ .object = .{} } };
}

/// pi-ai 1.4.0 `parseToolCallArguments` (`utils/json-parse.js`): the arguments
/// of a finished tool call. Blank input is `{}`. Otherwise `parseJsonWithRepair`
/// (JSON.parse, then once more after `repairJson`) must yield an object; a
/// failure is `{}` plus `error_message` = `<reason>\n\nReceived arguments:\n<input>`.
/// There is no partial-prefix parsing (that stays `parseStreamingJson`'s, for
/// deltas). The reason is a stable host class, not V8's wording, except for
/// "Tool arguments must be a JSON object". Caller frees `error_message`.
pub const ToolArguments = struct {
    parsed: Parsed,
    error_message: ?[]u8 = null,

    pub fn deinit(self: *ToolArguments, alloc: Allocator) void {
        if (self.error_message) |m| alloc.free(m);
        self.parsed.deinit();
        self.* = undefined;
    }
};

pub fn parseToolCallArguments(alloc: Allocator, input: []const u8, limits: Limits) Error!ToolArguments {
    var work = try validateForParse(input, limits);
    try work.charge(input.len);
    if (jstext.trim(input).len == 0) return .{ .parsed = try emptyObject(alloc) };
    var reason: []const u8 = undefined;
    attempt: {
        var first = parseStrict(alloc, input, limits) catch |err| switch (err) {
            error.Syntax, error.UnexpectedEndOfInput => {
                const repaired = try repair(alloc, input);
                defer alloc.free(repaired);
                if (std.mem.eql(u8, repaired, input)) {
                    reason = @errorName(err);
                    break :attempt;
                }
                var second = parseStrict(alloc, repaired, limits) catch |err2| switch (err2) {
                    error.Syntax, error.UnexpectedEndOfInput => {
                        reason = @errorName(err2);
                        break :attempt;
                    },
                    else => |e| return e,
                };
                if (second.value == .object) return .{ .parsed = second };
                second.deinit();
                reason = "Tool arguments must be a JSON object";
                break :attempt;
            },
            else => |e| return e,
        };
        if (first.value == .object) return .{ .parsed = first };
        first.deinit();
        reason = "Tool arguments must be a JSON object";
    }
    const message = try std.fmt.allocPrint(alloc, "{s}\n\nReceived arguments:\n{s}", .{ reason, input });
    errdefer alloc.free(message);
    return .{ .parsed = try emptyObject(alloc), .error_message = message };
}

fn emptyObject(alloc: Allocator) error{OutOfMemory}!Parsed {
    return .{ .arena = std.heap.ArenaAllocator.init(alloc), .value = .{ .object = .{} } };
}

fn nonNull(v: Value) Value {
    return if (v == .null) .{ .object = .{} } else v;
}

const ParseError = Error || error{Syntax};
const Work = struct {
    remaining: usize,
    fn charge(self: *Work, bytes: usize) error{LimitExceeded}!void {
        if (bytes > self.remaining) return error.LimitExceeded;
        self.remaining -= bytes;
    }
};
fn attempt(a: Allocator, text: []const u8, limits: Limits, work: *Work, partial: bool) Error!?Value {
    try work.charge(text.len);
    var nodes: usize = 0;
    var p: Parser = .{ .a = a, .text = text, .limits = limits, .nodes = &nodes, .work = work };
    return (if (partial) p.partialAny(0) else p.strictDocument(0)) catch |err| switch (err) {
        error.Syntax => null,
        else => |fatal| return fatal,
    };
}

fn hex4(s: []const u8) ?u16 {
    if (s.len != 4) return null;
    var n: u16 = 0;
    for (s) |c| {
        const d: u16 = switch (c) {
            '0'...'9' => c - '0',
            'a'...'f' => c - 'a' + 10,
            'A'...'F' => c - 'A' + 10,
            else => return null,
        };
        n = n * 16 + d;
    }
    return n;
}

const ParseKind = enum { binary64, document };
const Parser = ParserFor(.binary64);
fn ParserFor(comptime kind: ParseKind) type {
    return struct {
        const Self = @This();
        const V = if (kind == .document) std.json.Value else Value;
        const O = if (kind == .document) std.json.ObjectMap else Object;
        check_only: bool = false,
        a: Allocator,
        text: []const u8,
        i: usize = 0,
        limits: Limits,
        nodes: *usize,
        work: *Work,
        unexpected_end: bool = false,

        // Keep the internal Syntax error unchanged for all four partial attempts.
        // The strict public entry point alone publishes the EOF class.
        fn syntax(self: *Self) error{Syntax} {
            if (self.i >= self.text.len) self.unexpected_end = true;
            return error.Syntax;
        }

        fn blank(self: *Self) void {
            while (self.i < self.text.len) : (self.i += 1) switch (self.text[self.i]) {
                ' ', '\n', '\r', '\t' => {},
                else => return,
            };
        }
        fn peek(self: *const Self, c: u8) bool {
            return self.i < self.text.len and self.text[self.i] == c;
        }
        fn node(self: *Self) ParseError!void {
            if (self.nodes.* >= self.limits.max_nodes) return error.LimitExceeded;
            self.nodes.* += 1;
        }
        fn container(self: *Self, depth: usize) ParseError!void {
            if (depth >= @min(self.limits.max_depth, 128)) return error.LimitExceeded;
        }
        fn strictDocument(self: *Self, depth: usize) ParseError!V {
            const v = try self.strictAny(depth);
            self.blank();
            if (self.i != self.text.len) return error.Syntax;
            return v;
        }
        fn strictSlice(self: *Self, text: []const u8, depth: usize) ParseError!V {
            try self.work.charge(text.len);
            var p = self.*;
            p.text = text;
            p.i = 0;
            return p.strictDocument(depth);
        }
        fn strictAny(self: *Self, depth: usize) ParseError!V {
            try self.node();
            self.blank();
            if (self.i >= self.text.len) return self.syntax();
            switch (self.text[self.i]) {
                '"' => return .{ .string = try self.string() },
                '[', '{' => |c| {
                    try self.container(depth);
                    self.i += 1;
                    self.blank();
                    if (c == '[') {
                        var items: std.ArrayList(V) = .empty;
                        if (!self.peek(']')) while (true) {
                            const value = try self.strictAny(depth + 1);
                            if (!self.check_only) try items.append(self.a, value);
                            self.blank();
                            if (self.peek(']')) break;
                            if (!self.peek(',')) return self.syntax();
                            self.i += 1;
                        };
                        self.i += 1;
                        return if (kind == .document) .{ .array = std.json.Array.fromOwnedSlice(self.a, items.items) } else .{ .array = items.items };
                    }
                    var obj: O = if (kind == .document) try std.json.ObjectMap.init(self.a, &.{}, &.{}) else .{};
                    if (!self.peek('}')) while (true) {
                        self.blank();
                        const key = try self.string();
                        self.blank();
                        if (!self.peek(':')) return self.syntax();
                        self.i += 1;
                        const v = try self.strictAny(depth + 1);
                        if (!self.check_only) try obj.put(self.a, key, v);
                        self.blank();
                        if (self.peek('}')) break;
                        if (!self.peek(',')) return self.syntax();
                        self.i += 1;
                    };
                    self.i += 1;
                    return .{ .object = obj };
                },
                't', 'f', 'n' => {
                    const Literal = struct { word: []const u8, value: V };
                    const literals = [_]Literal{
                        .{ .word = "true", .value = .{ .bool = true } },
                        .{ .word = "false", .value = .{ .bool = false } },
                        .{ .word = "null", .value = .null },
                    };
                    for (literals) |l| if (std.mem.startsWith(u8, self.text[self.i..], l.word)) {
                        self.i += l.word.len;
                        return l.value;
                    };
                    for (literals) |l| if (std.mem.startsWith(u8, l.word, self.text[self.i..])) {
                        self.i = self.text.len;
                        return self.syntax();
                    };
                    return error.Syntax;
                },
                '-', '0'...'9' => return self.number(),
                else => return error.Syntax,
            }
        }
        fn digit(self: *const Self) bool {
            return self.i < self.text.len and std.ascii.isDigit(self.text[self.i]);
        }
        fn numberToken(self: *Self) error{Syntax}![]const u8 {
            const start = self.i;
            if (self.peek('-')) self.i += 1;
            if (self.peek('0')) {
                self.i += 1;
            } else {
                if (!self.digit()) return self.syntax();
                while (self.digit()) self.i += 1;
            }
            if (self.peek('.')) {
                self.i += 1;
                if (!self.digit()) return self.syntax();
                while (self.digit()) self.i += 1;
            }
            if (self.peek('e') or self.peek('E')) {
                self.i += 1;
                if (self.peek('-') or self.peek('+')) self.i += 1;
                if (!self.digit()) return self.syntax();
                while (self.digit()) self.i += 1;
            }
            return self.text[start..self.i];
        }
        fn number(self: *Self) ParseError!V {
            const token = try self.numberToken();
            if (self.check_only) return .null;
            if (kind == .document) {
                try self.work.charge(token.len);
                return .{ .number_string = try self.a.dupe(u8, token) };
            } else {
                const n = std.fmt.parseFloat(f64, token) catch return error.Syntax;
                return .{ .number = n };
            }
        }

        // Decode into a measured destination when one is supplied, otherwise
        // count the exact WTF-8 output bytes. One sink serves the measurement and
        // the emission, so the decoded length cannot depend on buffer growth.
        // Normalize across raw/escaped boundaries too: JS key equality compares
        // UTF-16 units, so raw high + escaped low must hash like an astral scalar.
        const StringSink = struct {
            out: ?[]u8 = null,
            at: usize = 0,
            high: ?u21 = null,

            fn put(self: *StringSink, bytes: []const u8) void {
                if (self.out) |slice| @memcpy(slice[self.at..][0..bytes.len], bytes);
                self.at += bytes.len;
                // Any later unit or literal byte breaks a pending surrogate pair.
                self.high = null;
            }

            fn unit(self: *StringSink, cp: u21) ParseError!void {
                var point = cp;
                if (cp >= 0xdc00 and cp <= 0xdfff) {
                    if (self.high) |high| {
                        point = 0x10000 + (high - 0xd800) * 1024 + (cp - 0xdc00);
                        self.at -= 3;
                        self.put(&.{
                            @as(u8, 0xf0) | @as(u8, @intCast(point >> 18)),
                            @as(u8, 0x80) | @as(u8, @intCast((point >> 12) & 63)),
                            @as(u8, 0x80) | @as(u8, @intCast((point >> 6) & 63)),
                            @as(u8, 0x80) | @as(u8, @intCast(point & 63)),
                        });
                        return;
                    }
                }
                // utf8Encode rejects surrogates. Preserve isolated units without
                // replacing them with U+FFFD; pairs have already been combined above.
                if (point >= 0xd800 and point <= 0xdfff) {
                    self.put(&.{
                        @as(u8, 0xe0) | @as(u8, @intCast(point >> 12)),
                        @as(u8, 0x80) | @as(u8, @intCast((point >> 6) & 63)),
                        @as(u8, 0x80) | @as(u8, @intCast(point & 63)),
                    });
                    self.high = if (point <= 0xdbff) point else null;
                    return;
                }
                var bytes: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(point, &bytes) catch return error.Syntax;
                self.put(bytes[0..n]);
            }
        };

        fn stringBody(self: *Self, sink: *StringSink) ParseError!void {
            while (self.i < self.text.len) {
                const c = self.text[self.i];
                self.i += 1;
                switch (c) {
                    '"' => return,
                    0...0x1f => return error.Syntax,
                    '\\' => {
                        if (self.i >= self.text.len) return self.syntax();
                        const esc = self.text[self.i];
                        self.i += 1;
                        const decoded: u8 = switch (esc) {
                            '"', '\\', '/' => esc,
                            'b' => 8,
                            'f' => 12,
                            'n' => 10,
                            'r' => 13,
                            't' => 9,
                            'u' => {
                                if (self.text.len - self.i < 4) {
                                    for (self.text[self.i..]) |byte| if (!std.ascii.isHex(byte)) return error.Syntax;
                                    self.i = self.text.len;
                                    return self.syntax();
                                }
                                var cp: u21 = hex4(self.text[self.i..][0..4]) orelse return error.Syntax;
                                self.i += 4;
                                if (cp >= 0xd800 and cp <= 0xdbff and self.text.len - self.i >= 6 and std.mem.startsWith(u8, self.text[self.i..], "\\u")) {
                                    if (hex4(self.text[self.i + 2 ..][0..4])) |low| {
                                        if (low >= 0xdc00 and low <= 0xdfff) {
                                            cp = 0x10000 + (cp - 0xd800) * 1024 + (@as(u21, low) - 0xdc00);
                                            self.i += 6;
                                        }
                                    }
                                }
                                try sink.unit(cp);
                                continue;
                            },
                            else => return error.Syntax,
                        };
                        sink.put(&.{decoded});
                    },
                    else => if (c < 0x80) {
                        sink.put(&.{c});
                    } else {
                        const at = self.i - 1;
                        const point = textPoint(self.text[at..]) catch return error.Syntax;
                        self.i = at + point.width;
                        try sink.unit(point.cp);
                    },
                }
            }
            return self.syntax();
        }

        fn string(self: *Self) ParseError![]const u8 {
            if (!self.peek('"')) return self.syntax();
            self.i += 1;
            if (self.check_only) {
                var count: StringSink = .{};
                try self.stringBody(&count);
                return "";
            }
            const start = self.i;
            var count: StringSink = .{};
            try self.stringBody(&count);
            const closing = self.i;
            // The body scan above is the size measurement: one exact allocation,
            // then the same scan fills it. No container growth or remap is involved.
            const bytes = try self.a.alloc(u8, count.at);
            std.debug.assert(bytes.len == count.at);
            self.i = start;
            var sink: StringSink = .{ .out = bytes };
            try self.stringBody(&sink);
            std.debug.assert(sink.at == bytes.len);
            self.i = closing;
            return bytes;
        }

        fn partialAny(self: *Self, depth: usize) ParseError!V {
            try self.node();
            self.blank();
            if (self.i >= self.text.len) return error.Syntax;
            switch (self.text[self.i]) {
                '"' => return self.partialString(depth),
                '{' => return self.partialObject(depth),
                '[' => return self.partialArray(depth),
                else => {},
            }
            const Literal = struct { word: []const u8, value: V, min_prefix: usize = 1 };
            const literals = [_]Literal{
                .{ .word = "null", .value = .null },
                .{ .word = "true", .value = .{ .bool = true } },
                .{ .word = "false", .value = .{ .bool = false } },
                .{ .word = "Infinity", .value = .{ .number = std.math.inf(f64) } },
                .{ .word = "-Infinity", .value = .{ .number = -std.math.inf(f64) }, .min_prefix = 2 },
                .{ .word = "NaN", .value = .{ .number = std.math.nan(f64) } },
            };
            const rest = self.text[self.i..];
            for (literals) |l| {
                if (std.mem.startsWith(u8, rest, l.word) or (rest.len >= l.min_prefix and std.mem.startsWith(u8, l.word, rest))) {
                    self.i += l.word.len; // PJ advances past EOF for partial literals.
                    return l.value;
                }
            }
            return self.partialNumber(depth);
        }
        fn partialString(self: *Self, depth: usize) ParseError!V {
            const start = self.i;
            var escape = false;
            self.i += 1; // PJ does not validate the opening quote in object keys.
            while (self.i < self.text.len and (!self.peek('"') or (escape and self.text[self.i - 1] == '\\'))) : (self.i += 1) {
                escape = if (self.text[self.i] == '\\') !escape else false;
            }
            if (self.peek('"')) {
                self.i += 1;
                return self.strictSlice(self.text[start .. self.i - @intFromBool(escape)], depth);
            }
            const end = self.i - @intFromBool(escape);
            return self.closeString(self.text[start..end], depth) catch |err| switch (err) {
                error.Syntax => self.closeString(self.substring(start, try self.last('\\')), depth),
                else => return err,
            };
        }
        fn closeString(self: *Self, prefix: []const u8, depth: usize) ParseError!V {
            const candidate = try self.a.alloc(u8, prefix.len + 1);
            @memcpy(candidate[0..prefix.len], prefix);
            candidate[prefix.len] = '"';
            return self.strictSlice(candidate, depth);
        }
        // JS substring clamps negative indices to zero and swaps reversed endpoints.
        fn substring(self: *Self, start: usize, end: usize) []const u8 {
            const lo = @min(@min(start, end), self.text.len);
            const hi = @min(@max(start, end), self.text.len);
            return self.text[lo..hi];
        }
        fn last(self: *Self, c: u8) error{LimitExceeded}!usize {
            try self.work.charge(self.text.len);
            return std.mem.lastIndexOfScalar(u8, self.text, c) orelse 0;
        }
        fn partialNumber(self: *Self, depth: usize) ParseError!V {
            const start = self.i;
            if (start == 0) {
                return self.strictSlice(self.text, depth) catch |err| switch (err) {
                    error.Syntax => self.strictSlice(self.substring(0, try self.last('e')), depth),
                    else => return err,
                };
            }
            if (self.peek('-')) self.i += 1;
            while (self.i < self.text.len) : (self.i += 1) switch (self.text[self.i]) {
                ',', ']', '}' => break,
                else => {},
            };
            return self.strictSlice(self.text[start..self.i], depth) catch |err| switch (err) {
                error.Syntax => blk: {
                    if (std.mem.eql(u8, self.text[start..self.i], "-")) return error.Syntax;
                    break :blk self.strictSlice(self.substring(start, try self.last('e')), depth);
                },
                else => return err,
            };
        }
        fn partialArray(self: *Self, depth: usize) ParseError!V {
            try self.container(depth);
            self.i += 1;
            var items: std.ArrayList(V) = .empty;
            while (!self.peek(']')) {
                const v = self.partialAny(depth + 1) catch |err| switch (err) {
                    error.Syntax => return .{ .array = items.items },
                    else => return err,
                };
                try items.append(self.a, v);
                self.blank();
                if (self.peek(',')) self.i += 1;
            }
            self.i += 1;
            return .{ .array = items.items };
        }
        fn partialObject(self: *Self, depth: usize) ParseError!V {
            try self.container(depth);
            self.i += 1;
            self.blank();
            var obj: O = if (kind == .document) try std.json.ObjectMap.init(self.a, &.{}, &.{}) else .{};
            while (!self.peek('}')) {
                self.blank();
                if (self.i >= self.text.len) return .{ .object = obj };
                const key = self.partialString(depth + 1) catch |err| switch (err) {
                    error.Syntax => return .{ .object = obj },
                    else => return err,
                };
                self.blank();
                // PJ skips one UTF-16 unit without checking ':'. Skip a whole BMP
                // character. For astral input leave a non-value continuation byte
                // to stand for the remaining low surrogate: partialNumber must still
                // scan it to the next delimiter before this object catches Syntax.
                if (self.i < self.text.len) {
                    const width = std.unicode.utf8ByteSequenceLength(self.text[self.i]) catch return error.Syntax;
                    self.i += if (width == 4) 1 else width;
                } else self.i += 1;
                const value = self.partialAny(depth + 1) catch |err| switch (err) {
                    error.Syntax => return .{ .object = obj },
                    else => return err,
                };
                // parseStr normally yields string; invalid starts can only succeed
                // through JS JSON.parse's string literal path too.
                if (key != .string) return error.Syntax;
                try obj.assign(self.a, key.string, value);
                self.blank();
                if (self.peek(',')) self.i += 1;
            }
            self.i += 1;
            return .{ .object = obj };
        }
    };
}
