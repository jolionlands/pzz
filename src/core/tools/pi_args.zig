//! Native port of pi-ai `validateToolArguments` (pi-coding-agent 0.85.1, TypeBox 1.3.7).
//!
//! Pipeline, in the installed order: structuredClone -> normalizeOptionalNulls ->
//! TypeBox `Value.Convert` (only when `typebox` is set) -> `coerceWithJsonSchema`
//! (ALWAYS: TypeBox 1.x schemas carry no `TypeBox.Kind` symbol, so pi-ai runs it for every
//! schema) -> compiled `Check` -> `Errors` formatted as pi-ai does.
//!
//! `typebox` means "Value.Convert is effective", i.e. the schema was built with `Type.*`.
//! Convert dispatches on the non-enumerable `~kind`, which JSON schemas do not carry, so the
//! kind is inferred from the schema shape: `anyOf` -> Union, `const` (string/number/boolean)
//! -> Literal, `enum` -> no kind (StringEnum is `Type.Unsafe`), `type` -> that scalar/array/object
//! kind, anything else -> no kind (value passes through unchanged).
//!
//! Supported schema keywords: type (string or array of the seven JSON type names), properties,
//! required, additionalProperties (boolean or schema), items (single schema), anyOf, const,
//! enum, minimum, maximum, exclusiveMinimum, exclusiveMaximum, multipleOf, minLength,
//! maxLength (TypeBox grapheme counting), minItems, maxItems, boolean `items`/`additionalProperties`; annotation
//! keywords (description, default, ...) are ignored. Every other validation keyword is rejected up
//! front with `error.UnsupportedSchema`; it is never silently passed. That includes boolean
//! schemas as the root, a `properties` value or an `anyOf` member: pi-ai cannot compile validators for
//! them (its WeakMap cache throws and getSubSchemaValidator swallows it), which changes
//! normalizeOptionalNulls and union coercion in ways this port does not model.
//!
//! Caller obligations: parse JSON with `.parse_numbers = false` (so -0 and 1e400 keep their
//! lexeme) and `.duplicate_field_behavior = .use_last` (JSON.parse semantics; the std default is
//! `.@"error"`); give each schema the right `typebox` flag (a schema mixing `Type.Unsafe` scalar
//! members with `Type.*` members cannot be expressed by one flag); expect `InputLimit` for data
//! beyond 32 levels, 65536 values or 1 MiB of text (pz limits, not pi-ai's).
const std = @import("std");
const jstext = @import("../jstext.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;

pub const Error = error{
    OutOfMemory,
    InvalidValue,
    InputLimit,
    OutputLimit,
    /// The schema uses a keyword or shape this port does not implement.
    UnsupportedSchema,
    /// A value needs JS semantics this port does not implement (hex/octal/binary literal above 128 bits).
    UnsupportedValue,
};
pub const Outcome = union(enum) { valid: Value, invalid: []const u8 };
pub const Prepared = struct {
    outcome: Outcome,
    owner_alloc: Allocator,
    arena: *std.heap.ArenaAllocator,

    pub fn deinit(self: *Prepared) void {
        self.arena.deinit();
        self.owner_alloc.destroy(self.arena);
        self.* = undefined;
    }
};

/// Validate and convert `args` for the tool `tool_name` against `schema`. Numbers in `args` and
/// `schema` may be `.integer`, `.float` or `.number_string` (raw lexeme); NaN is rejected. On
/// success the validated value (numbers are binary64 `.float`) or the exact pi-ai error message
/// is owned by the returned `Prepared`.
pub fn prepare(alloc: Allocator, tool_name: []const u8, schema: Value, typebox: bool, args: Value) Error!Prepared {
    return prepareWith(alloc, tool_name, schema, typebox, .base, args);
}

/// Keyword set a schema may use. `.base` rejects `pattern`, `oneOf`, `not`, `maxProperties` and
/// `patternProperties` with `error.UnsupportedSchema`. `.extended` implements them: `pattern` only
/// for anchored single-class forms (`^[class]+$`, `^[class]*$`, `^[class]{n}$`, ASCII, ranges and
/// literals, no escapes); `patternProperties` only with the any-key patterns `^.*$` / `^(.*)$` (and
/// never together with `additionalProperties`); `oneOf` and `not` with any supported member schema.
pub const Keywords = enum { base, extended };

/// `prepare` with an explicit keyword set (see `Keywords`).
pub fn prepareWith(alloc: Allocator, tool_name: []const u8, schema: Value, typebox: bool, keywords: Keywords, args: Value) Error!Prepared {
    return prepareMode(alloc, tool_name, schema, typebox, keywords, args, false);
}

/// The live Pi data domain: binary64 (including NaN/Infinity/-0) and canonical
/// WTF-8 strings. Validation still decides admissibility by schema. This owns a
/// deep clone of every input and borrows nothing after return; deinit once.
pub fn prepareLive(alloc: Allocator, tool_name: []const u8, schema: Value, typebox: bool, args: Value) Error!Prepared {
    return prepareLiveWith(alloc, tool_name, schema, typebox, .base, args);
}

/// `prepareLive` with an explicit keyword set (see `Keywords`).
pub fn prepareLiveWith(alloc: Allocator, tool_name: []const u8, schema: Value, typebox: bool, keywords: Keywords, args: Value) Error!Prepared {
    return prepareMode(alloc, tool_name, schema, typebox, keywords, args, true);
}

fn prepareMode(alloc: Allocator, tool_name: []const u8, schema: Value, typebox: bool, keywords: Keywords, args: Value, live: bool) Error!Prepared {
    try checkInputs(tool_name, schema, args, live);
    const arena = try alloc.create(std.heap.ArenaAllocator);
    errdefer alloc.destroy(arena);
    arena.* = std.heap.ArenaAllocator.init(alloc);
    errdefer arena.deinit();
    const outcome = try run(arena.allocator(), tool_name, schema, typebox, keywords, args);
    return .{ .outcome = outcome, .owner_alloc = alloc, .arena = arena };
}

fn checkInputs(tool_name: []const u8, schema: Value, args: Value, live: bool) Error!void {
    if (tool_name.len > 1024) return error.InputLimit;
    if (!std.unicode.utf8ValidateSlice(tool_name)) return error.InvalidValue;
    var data: Budget = .{ .depth_limit = data_depth_limit, .live = live };
    try data.visit(args, 0);
    var shape: Budget = .{ .depth_limit = schema_depth_limit, .live = live };
    try shape.visit(schema, 0);
}

fn run(owned: Allocator, tool_name: []const u8, schema: Value, typebox: bool, keywords: Keywords, args: Value) Error!Outcome {
    var ctx: Ctx = .{ .a = owned };
    const sc = try cloneValue(owned, schema);
    try vetNoBool(sc, 0, keywords == .extended);
    var root = try cloneValue(owned, args);
    try normNulls(&ctx, &root, sc);
    if (typebox) _ = try convert(&ctx, sc, root);
    const coerced = try coerce(&ctx, sc, root);
    // JS's `coerced !== args` is true for NaN even when coercion returned it
    // unchanged. Pi's root primitive branch then returns the original NaN.
    if (coerced.changed or (root == .float and std.math.isNan(root.float))) {
        if (isContainer(root) and isContainer(coerced.v)) {
            root = coerced.v;
        } else {
            // pi-ai returns the coerced value if it checks, else the (converted) original, never an error.
            return .{ .valid = if (try check(&ctx, sc, coerced.v)) coerced.v else root };
        }
    }
    if (try check(&ctx, sc, root)) return .{ .valid = root };
    var list: ErrList = .{ .a = owned };
    _ = try errSchema(&ctx, sc, null, root, &list);
    return .{ .invalid = try renderDiagnostic(owned, tool_name, args, list.items.items) };
}

const input_storage_limit = 1024 * 1024;
const input_value_limit = 65_536;
const data_depth_limit = 32;
const schema_depth_limit = 64;
const output_limit = 16 * 1024 * 1024;
const work_limit = 4_000_000;
const error_cap = 8;

const Ctx = struct {
    a: Allocator,
    work: usize = 0,
    /// TypeBox's compiled Check has an additionalProperties:false fast path; its interpreted Check
    /// (used by Value.Convert unions) does not.
    fast_ap: bool = true,

    fn tick(self: *Ctx) Error!void {
        self.work += 1;
        if (self.work > work_limit) return error.InputLimit;
    }
};

const Budget = struct {
    depth_limit: usize,
    live: bool = false,
    values: usize = 0,
    storage: usize = 0,

    fn text(self: *Budget, bytes: []const u8) Error!void {
        if (bytes.len > input_storage_limit - self.storage) return error.InputLimit;
        self.storage += bytes.len;
        if (self.live) {
            if (!std.unicode.wtf8ValidateSlice(bytes)) return error.InvalidValue;
        } else if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidValue;
    }

    fn visit(self: *Budget, value: Value, parent_depth: usize) Error!void {
        if (self.values == input_value_limit) return error.InputLimit;
        self.values += 1;
        switch (value) {
            .object => |map| {
                if (parent_depth == self.depth_limit) return error.InputLimit;
                for (map.keys(), map.values()) |key, child| {
                    try self.text(key);
                    try self.visit(child, parent_depth + 1);
                }
            },
            .array => |array| {
                if (parent_depth == self.depth_limit) return error.InputLimit;
                for (array.items) |child| try self.visit(child, parent_depth + 1);
            },
            .string => |bytes| try self.text(bytes),
            .number_string => |bytes| {
                try self.text(bytes);
                _ = try numericValue(value);
            },
            .float => |number| if (!self.live and std.math.isNan(number)) return error.InvalidValue,
            else => {},
        }
    }
};

// ---------------------------------------------------------------------------------------------
// JSON values: numbers, key order, clone
// ---------------------------------------------------------------------------------------------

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
    return number;
}

// ECMAScript enumeration puts canonical array-index keys before insertion-order ordinary keys.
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

fn keyLessThan(map: ObjectMap, a: usize, b: usize) bool {
    const left = indexKey(map.keys()[a]);
    const right = indexKey(map.keys()[b]);
    if (left) |l| {
        if (right) |r| return l < r;
        return true;
    }
    if (right != null) return false;
    return a < b;
}

fn orderedKeys(alloc: Allocator, map: ObjectMap) Error![]usize {
    const order = try alloc.alloc(usize, map.count());
    for (order, 0..) |*slot, i| slot.* = i;
    std.mem.sort(usize, order, map, keyLessThan);
    return order;
}

/// Deep copy with every number as binary64 `.float` and object keys in JS enumeration order.
fn cloneValue(alloc: Allocator, original: Value) Error!Value {
    return switch (original) {
        .null => .null,
        .bool => |b| .{ .bool = b },
        .integer, .float, .number_string => .{ .float = try numericValue(original) },
        .string => |text| .{ .string = try alloc.dupe(u8, text) },
        .array => |array| blk: {
            var copy: std.json.Array = .init(alloc);
            try copy.ensureTotalCapacity(array.items.len);
            for (array.items) |item| copy.appendAssumeCapacity(try cloneValue(alloc, item));
            break :blk .{ .array = copy };
        },
        .object => |map| blk: {
            var copy: ObjectMap = .empty;
            const order = try orderedKeys(alloc, map);
            defer alloc.free(order);
            try copy.ensureTotalCapacity(alloc, map.count());
            for (order) |i| {
                const key = try alloc.dupe(u8, map.keys()[i]);
                try copy.put(alloc, key, try cloneValue(alloc, map.values()[i]));
            }
            break :blk .{ .object = copy };
        },
    };
}

/// Bounded, owned representation adapter for the provider's lossless carrier.
/// std.json.Value stores binary64/WTF-8 too; no parse or stringify is involved.
/// Object prototypes are intentionally absent, as after Pi's structuredClone.
/// All allocations belong to alloc (normally the caller's arena).
/// Pass an arena allocator: reset/deinit releases the complete or partial graph
/// on every path, just as with std.json.parseFromValueLeaky.
pub fn fromPi(alloc: Allocator, value: @import("../pi_stream_json.zig").Value) Error!Value {
    var budget: Budget = .{ .depth_limit = data_depth_limit, .live = true };
    return fromPiBounded(alloc, value, &budget, 0);
}

pub fn schemaFromPi(alloc: Allocator, value: @import("../pi_stream_json.zig").Value) Error!Value {
    var budget: Budget = .{ .depth_limit = schema_depth_limit, .live = true };
    return fromPiBounded(alloc, value, &budget, 0);
}

fn fromPiBounded(alloc: Allocator, value: @import("../pi_stream_json.zig").Value, budget: *Budget, depth: usize) Error!Value {
    if (budget.values == input_value_limit) return error.InputLimit;
    budget.values += 1;
    return switch (value) {
        .null => .null,
        .bool => |b| .{ .bool = b },
        .number => |n| .{ .float = n },
        .string => |s| blk: {
            try budget.text(s);
            break :blk .{ .string = try alloc.dupe(u8, s) };
        },
        .array => |xs| blk: {
            if (depth == budget.depth_limit) return error.InputLimit;
            var array: std.json.Array = .init(alloc);
            try array.ensureTotalCapacity(xs.len);
            for (xs) |x| array.appendAssumeCapacity(try fromPiBounded(alloc, x, budget, depth + 1));
            break :blk .{ .array = array };
        },
        .object => |o| blk: {
            if (depth == budget.depth_limit) return error.InputLimit;
            var map: ObjectMap = .empty;
            for (o.keys(), o.values()) |key, x| {
                try budget.text(key);
                try map.put(alloc, try alloc.dupe(u8, key), try fromPiBounded(alloc, x, budget, depth + 1));
            }
            break :blk .{ .object = map };
        },
    };
}

fn isContainer(v: Value) bool {
    return v == .object or v == .array;
}

fn isNum(v: Value) bool {
    return v == .float and std.math.isFinite(v.float);
}

fn isInt(v: Value) bool {
    return isNum(v) and @floor(v.float) == v.float;
}

fn numberString(alloc: Allocator, number: f64) Error![]const u8 {
    if (std.math.isNan(number)) return alloc.dupe(u8, "NaN");
    var buffer: [64]u8 = undefined;
    return try alloc.dupe(u8, try jstext.numberText(&buffer, number));
}

// ---------------------------------------------------------------------------------------------
// ECMAScript Number(string)
// ---------------------------------------------------------------------------------------------

fn digitValue(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'z' => c - 'a' + 10,
        'A'...'Z' => c - 'A' + 10,
        else => null,
    };
}

/// `Number(s)`; null is NaN. Radix literals above 128 bits are `error.UnsupportedValue`.
fn jsToNumber(ctx: *Ctx, original: []const u8) Error!?f64 {
    const s = jstext.trim(original);
    if (s.len == 0) return 0;
    var negative = false;
    var start: usize = 0;
    if (s[0] == '+' or s[0] == '-') {
        negative = s[0] == '-';
        start = 1;
    }
    const rest = s[start..];
    if (std.mem.eql(u8, rest, "Infinity")) return if (negative) -std.math.inf(f64) else std.math.inf(f64);
    if (start == 0 and s.len > 2 and s[0] == '0') {
        const radix: ?u8 = switch (s[1]) {
            'x', 'X' => 16,
            'o', 'O' => 8,
            'b', 'B' => 2,
            else => null,
        };
        if (radix) |r| {
            var acc: u128 = 0;
            for (s[2..]) |c| {
                const d = digitValue(c) orelse return null;
                if (d >= r) return null;
                const scaled = @mulWithOverflow(acc, @as(u128, r));
                if (scaled[1] != 0) return error.UnsupportedValue;
                const added = @addWithOverflow(scaled[0], @as(u128, d));
                if (added[1] != 0) return error.UnsupportedValue;
                acc = added[0];
            }
            return @floatFromInt(acc);
        }
    }
    var j: usize = 0;
    while (j < rest.len and digit(rest[j])) : (j += 1) {}
    const int_digits = rest[0..j];
    var frac_digits: []const u8 = rest[0..0];
    if (j < rest.len and rest[j] == '.') {
        j += 1;
        const frac_start = j;
        while (j < rest.len and digit(rest[j])) : (j += 1) {}
        frac_digits = rest[frac_start..j];
    }
    if (int_digits.len == 0 and frac_digits.len == 0) return null;
    var exp_negative = false;
    var exp_digits: []const u8 = rest[0..0];
    if (j < rest.len and (rest[j] == 'e' or rest[j] == 'E')) {
        j += 1;
        if (j < rest.len and (rest[j] == '+' or rest[j] == '-')) {
            exp_negative = rest[j] == '-';
            j += 1;
        }
        const exp_start = j;
        while (j < rest.len and digit(rest[j])) : (j += 1) {}
        exp_digits = rest[exp_start..j];
        if (exp_digits.len == 0) return null;
    }
    if (j != rest.len) return null;
    var nonzero = false;
    for (int_digits) |c| nonzero = nonzero or c != '0';
    for (frac_digits) |c| nonzero = nonzero or c != '0';
    const zero: f64 = if (negative) -0.0 else 0.0;
    if (!nonzero) return zero;
    var exp_trim = exp_digits;
    while (exp_trim.len > 0 and exp_trim[0] == '0') exp_trim = exp_trim[1..];
    // Input is capped at 1 MiB, so an exponent of eight digits dominates any digit count.
    if (exp_trim.len >= 8) {
        if (exp_negative) return zero;
        return if (negative) -std.math.inf(f64) else std.math.inf(f64);
    }
    const text = try std.fmt.allocPrint(ctx.a, "{s}.{s}e{s}{s}", .{
        if (int_digits.len == 0) "0" else int_digits,
        if (frac_digits.len == 0) "0" else frac_digits,
        if (exp_negative) "-" else "",
        if (exp_trim.len == 0) "0" else exp_trim,
    });
    const magnitude = std.fmt.parseFloat(f64, text) catch return error.InvalidValue;
    return if (negative) -magnitude else magnitude;
}

/// TypeBox TryBigInt fallback for strings that `+value` could not make finite, narrowed to the
/// safe-integer range exactly as TryNumber does.
fn bigintFallback(s: []const u8) ?f64 {
    var negative = false;
    var body = s;
    if (body.len > 0 and body[0] == '-') {
        negative = true;
        body = body[1..];
    }
    if (body.len == 0) return null;
    var j: usize = 0;
    if (body[0] == '0') {
        j = 1;
    } else if (body[0] >= '1' and body[0] <= '9') {
        j = 1;
        while (j < body.len and digit(body[j])) : (j += 1) {}
    } else return null;
    const int_part = body[0..j];
    const tail = body[j..];
    var ok = tail.len == 0 or (tail.len == 1 and tail[0] == 'n');
    if (!ok and tail.len >= 2 and tail[0] == '.') {
        ok = true;
        for (tail[1..]) |c| ok = ok and digit(c);
    }
    if (!ok) return null;
    if (int_part.len > 16) return null;
    var magnitude: u64 = 0;
    for (int_part) |c| magnitude = magnitude * 10 + (c - '0');
    if (magnitude > 9007199254740991) return null;
    const f: f64 = @floatFromInt(magnitude);
    return if (negative and magnitude != 0) -f else f;
}

// ---------------------------------------------------------------------------------------------
// TypeBox Try* primitives (Value.Convert)
// ---------------------------------------------------------------------------------------------

fn tryNumber(ctx: *Ctx, v: Value) Error!?f64 {
    return switch (v) {
        .bool => |b| if (b) 1 else 0,
        .float => |f| if (std.math.isFinite(f)) f else null,
        .null => 0,
        .string => |s| blk: {
            if (try jsToNumber(ctx, s)) |n| if (std.math.isFinite(n)) break :blk n;
            if (std.ascii.eqlIgnoreCase(s, "false")) break :blk 0;
            if (std.ascii.eqlIgnoreCase(s, "true")) break :blk 1;
            break :blk bigintFallback(s);
        },
        else => null,
    };
}

fn tryBoolean(v: Value) ?bool {
    return switch (v) {
        .bool => |b| b,
        .float => |f| if (!std.math.isFinite(f)) null else if (f == 0) false else if (f == 1) true else null,
        .null => false,
        .string => |s| blk: {
            if (std.ascii.eqlIgnoreCase(s, "false")) break :blk false;
            if (std.ascii.eqlIgnoreCase(s, "true")) break :blk true;
            if (std.mem.eql(u8, s, "0")) break :blk false;
            if (std.mem.eql(u8, s, "1")) break :blk true;
            break :blk null;
        },
        else => null,
    };
}

fn tryString(ctx: *Ctx, v: Value) Error!?[]const u8 {
    return switch (v) {
        .bool => |b| if (b) "true" else "false",
        .float => |f| if (std.math.isFinite(f)) try numberString(ctx.a, f) else null,
        .null => "null",
        .string => |s| s,
        else => null,
    };
}

fn tryNull(v: Value) bool {
    return switch (v) {
        .bool => |b| !b,
        .float => |f| std.math.isFinite(f) and f == 0,
        .null => true,
        .string => |s| s.len == 0 or std.mem.eql(u8, s, "0") or std.ascii.eqlIgnoreCase(s, "undefined") or std.ascii.eqlIgnoreCase(s, "null"),
        else => false,
    };
}

// ---------------------------------------------------------------------------------------------
// Schema vetting
// ---------------------------------------------------------------------------------------------

const Kw = enum { unsupported, type, properties, required, additionalProperties, items, anyOf, number, multiple, enumeration, pattern, one_of, not, max_props, min_props, pattern_props };
const kw_table = std.StaticStringMap(Kw).initComptime(.{
    .{ "pattern", .pattern },
    .{ "format", .unsupported },
    .{ "oneOf", .one_of },
    .{ "allOf", .unsupported },
    .{ "not", .not },
    .{ "if", .unsupported },
    .{ "then", .unsupported },
    .{ "else", .unsupported },
    .{ "uniqueItems", .unsupported },
    .{ "$ref", .unsupported },
    .{ "$recursiveRef", .unsupported },
    .{ "$dynamicRef", .unsupported },
    .{ "patternProperties", .pattern_props },
    .{ "prefixItems", .unsupported },
    .{ "additionalItems", .unsupported },
    .{ "contains", .unsupported },
    .{ "minContains", .unsupported },
    .{ "maxContains", .unsupported },
    .{ "minProperties", .min_props },
    .{ "maxProperties", .max_props },
    .{ "propertyNames", .unsupported },
    .{ "dependencies", .unsupported },
    .{ "dependentRequired", .unsupported },
    .{ "dependentSchemas", .unsupported },
    .{ "unevaluatedItems", .unsupported },
    .{ "unevaluatedProperties", .unsupported },
    .{ "type", .type },
    .{ "properties", .properties },
    .{ "required", .required },
    .{ "additionalProperties", .additionalProperties },
    .{ "items", .items },
    .{ "anyOf", .anyOf },
    .{ "minimum", .number },
    .{ "maximum", .number },
    .{ "exclusiveMinimum", .number },
    .{ "exclusiveMaximum", .number },
    .{ "minLength", .number },
    .{ "maxLength", .number },
    .{ "minItems", .number },
    .{ "maxItems", .number },
    .{ "multipleOf", .multiple },
    .{ "enum", .enumeration },
});

const TypeName = enum { object, array, boolean, integer, number, null, string };

// Object.prototype members: `key in value` is true for them even when the data lacks the key,
// and assignment would create it. Schemas naming them are rejected rather than approximated.
const proto_names = std.StaticStringMap(void).initComptime(.{
    .{ "constructor", {} },
    .{ "__proto__", {} },
    .{ "hasOwnProperty", {} },
    .{ "isPrototypeOf", {} },
    .{ "propertyIsEnumerable", {} },
    .{ "toLocaleString", {} },
    .{ "toString", {} },
    .{ "valueOf", {} },
    .{ "__defineGetter__", {} },
    .{ "__defineSetter__", {} },
    .{ "__lookupGetter__", {} },
    .{ "__lookupSetter__", {} },
});

// TypeBox builds `new RegExp("^" + key + "$")` per property; only literal-safe keys are exact here.
fn regexSafeKey(key: []const u8) bool {
    if (proto_names.has(key)) return false;
    for (key) |c| {
        switch (c) {
            '\\', '^', '$', '.', '*', '+', '?', '(', ')', '[', ']', '{', '}', '|' => return false,
            else => {},
        }
    }
    return true;
}

fn vetType(v: Value) Error!void {
    switch (v) {
        .string => |s| if (std.meta.stringToEnum(TypeName, s) == null) return error.UnsupportedSchema,
        .array => |a| {
            if (a.items.len > 8) return error.UnsupportedSchema;
            for (a.items) |item| {
                if (item != .string or std.meta.stringToEnum(TypeName, item.string) == null) return error.UnsupportedSchema;
            }
        },
        else => return error.UnsupportedSchema,
    }
}

fn vetNoBool(sc: Value, depth: usize, ext: bool) Error!void {
    if (sc == .bool) return error.UnsupportedSchema;
    return vet(sc, depth, ext);
}

fn vet(sc: Value, depth: usize, ext: bool) Error!void {
    if (depth > schema_depth_limit) return error.InputLimit;
    const map = switch (sc) {
        .bool => return,
        .object => |m| m,
        else => return error.UnsupportedSchema,
    };
    for (map.keys(), map.values()) |key, value| {
        const kind = kw_table.get(key) orelse continue;
        switch (kind) {
            .unsupported => return error.UnsupportedSchema,
            .type => try vetType(value),
            .properties => {
                if (value != .object) return error.UnsupportedSchema;
                for (value.object.keys(), value.object.values()) |name, child| {
                    if (!regexSafeKey(name)) return error.UnsupportedSchema;
                    try vetNoBool(child, depth + 1, ext);
                }
            },
            .required => {
                if (value != .array) return error.UnsupportedSchema;
                for (value.array.items) |name| {
                    if (name != .string or proto_names.has(name.string)) return error.UnsupportedSchema;
                }
            },
            .additionalProperties => {
                if (value != .bool and value != .object) return error.UnsupportedSchema;
                try vet(value, depth + 1, ext);
            },
            .items => {
                if (value != .bool and value != .object) return error.UnsupportedSchema;
                try vet(value, depth + 1, ext);
            },
            .anyOf => {
                if (value != .array) return error.UnsupportedSchema;
                for (value.array.items) |member| try vetNoBool(member, depth + 1, ext);
            },
            .number => if (!isNum(value)) return error.UnsupportedSchema,
            .multiple => if (!isNum(value) or value.float == 0) return error.UnsupportedSchema,
            .enumeration => if (value != .array) return error.UnsupportedSchema,
            .pattern => if (!ext or value != .string or !patternSupported(value.string)) return error.UnsupportedSchema,
            .one_of => {
                if (!ext or value != .array) return error.UnsupportedSchema;
                for (value.array.items) |member| try vetNoBool(member, depth + 1, ext);
            },
            .not => {
                if (!ext) return error.UnsupportedSchema;
                try vetNoBool(value, depth + 1, ext);
            },
            .max_props => if (!ext or !isNum(value) or value.float < 0) return error.UnsupportedSchema,
            .min_props => if (!ext or !isNum(value) or value.float < 0) return error.UnsupportedSchema,
            .pattern_props => {
                if (!ext or value != .object or map.contains("additionalProperties")) return error.UnsupportedSchema;
                for (value.object.keys(), value.object.values()) |pattern, child| {
                    if (!anyKeyPattern(pattern)) return error.UnsupportedSchema;
                    try vetNoBool(child, depth + 1, ext);
                }
            },
        }
    }
}

/// The two spellings TypeBox emits for `Type.Record(Type.String(), ...)`.
fn anyKeyPattern(pattern: []const u8) bool {
    return std.mem.eql(u8, pattern, "^.*$") or std.mem.eql(u8, pattern, "^(.*)$");
}

/// JS `.` does not match line terminators, so `^.*$` matches a key unless it holds one.
fn anyKeyMatches(key: []const u8) bool {
    if (std.mem.indexOfAny(u8, key, "\n\r") != null) return false;
    return std.mem.indexOf(u8, key, "\u{2028}") == null and std.mem.indexOf(u8, key, "\u{2029}") == null;
}

const Quant = union(enum) { optional, plus, star, exactly: usize, range: struct { min: usize, max: usize } };
const Term = struct { class: []const u8, quant: Quant };
const Pat = struct { terms: []const Term, anchored: bool };

/// The terms one pattern holds. A pattern of the shapes pz checks is short.
const max_pattern_terms = 16;

/// `^` terms, with an optional `$` at the end.
///
/// A term is a character class (`[A-Za-z0-9]`), a shorthand class (`\s`,
/// `\d`, `\w`) or a literal, each with an optional quantifier (`?`, `*`, `+`,
/// `{n}` or `{n,m}`). A pattern without `$` matches a prefix of the text.
fn parsePattern(p: []const u8, buf: []Term) ?Pat {
    if (p.len < 2 or p[0] != '^') return null;
    var i: usize = 1;
    var n: usize = 0;
    while (i < p.len) {
        if (p[i] == '$') {
            if (i + 1 != p.len) return null;
            return .{ .terms = buf[0..n], .anchored = true };
        }
        var class: []const u8 = undefined;
        if (p[i] == '[') {
            const close = std.mem.indexOfScalarPos(u8, p, i + 1, ']') orelse return null;
            class = p[i + 1 .. close];
            if (!validClass(class)) return null;
            i = close + 1;
        } else if (p[i] == '\\') {
            if (i + 1 >= p.len) return null;
            const e = p[i + 1];
            switch (e) {
                's', 'd', 'w', 'S', 'D', 'W' => class = p[i .. i + 2],
                else => {
                    if (e == '[' or e == '^' or e == ']' or e == '-') return null;
                    class = p[i + 1 .. i + 2];
                },
            }
            i += 2;
        } else {
            if (p[i] == ']' or p[i] == '.') return null;
            class = p[i .. i + 1];
            i += 1;
        }
        var quant: Quant = .{ .exactly = 1 };
        if (i < p.len) {
            switch (p[i]) {
                '?' => {
                    quant = .optional;
                    i += 1;
                },
                '*' => {
                    quant = .star;
                    i += 1;
                },
                '+' => {
                    quant = .plus;
                    i += 1;
                },
                '{' => {
                    const close = std.mem.indexOfScalarPos(u8, p, i + 1, '}') orelse return null;
                    quant = parseQuant(p[i + 1 .. close]) orelse return null;
                    i = close + 1;
                },
                else => {},
            }
        }
        if (n == buf.len) return null;
        buf[n] = .{ .class = class, .quant = quant };
        n += 1;
    }
    return .{ .terms = buf[0..n], .anchored = false };
}

/// The quantifier of a term: `{n}` or `{n,m}`.
fn parseQuant(body: []const u8) ?Quant {
    if (body.len == 0) return null;
    if (std.mem.indexOfScalar(u8, body, ',')) |comma| {
        const min = std.fmt.parseInt(usize, body[0..comma], 10) catch return null;
        const max = std.fmt.parseInt(usize, body[comma + 1 ..], 10) catch return null;
        if (min > max) return null;
        return .{ .range = .{ .min = min, .max = max } };
    }
    const n = std.fmt.parseInt(usize, body, 10) catch return null;
    return .{ .exactly = n };
}

/// True when the class body is one pz can check: ASCII characters, ranges
/// and the escapes `\s`, `\d`, `\w` (and their negated forms).
fn validClass(class: []const u8) bool {
    if (class.len == 0) return false;
    var i: usize = 0;
    while (i < class.len) : (i += 1) {
        const c = class[i];
        if (c >= 0x80) return false;
        if (c == '\\') {
            if (i + 1 >= class.len) return false;
            const e = class[i + 1];
            switch (e) {
                's', 'd', 'w', 'S', 'D', 'W' => {
                    i += 1;
                    continue;
                },
                '[', '^', ']', '-' => return false,
                else => {
                    i += 1;
                    continue;
                },
            }
        }
        if (c == '[' or c == '^') return false;
        if (i + 2 < class.len and class[i + 1] == '-') {
            if (class[i] > class[i + 2]) return false;
            i += 2;
        }
    }
    return true;
}

fn classHas(class: []const u8, c: u8) bool {
    var i: usize = 0;
    while (i < class.len) : (i += 1) {
        if (class[i] == '\\') {
            i += 1;
            if (i >= class.len) return false;
            switch (class[i]) {
                's' => if (isSpace(c)) return true,
                'd' => if (c >= '0' and c <= '9') return true,
                'w' => if (isWordChar(c)) return true,
                'S', 'D', 'W' => {},
                else => if (c == class[i]) return true,
            }
            continue;
        }
        if (i + 2 < class.len and class[i + 1] == '-') {
            if (c >= class[i] and c <= class[i + 2]) return true;
            i += 2;
        } else if (class[i] == c) return true;
    }
    return false;
}

/// The ASCII whitespace of the `\s` class.
fn isSpace(c: u8) bool {
    return switch (c) {
        ' ', '\t', '\n', 0x0b, 0x0c, '\r' => true,
        else => false,
    };
}

/// The ASCII word characters of the `\w` class.
fn isWordChar(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '_';
}

/// RegExp(pattern, "u").test(text) for a pattern accepted by `parsePattern`.
/// `$` matches only at the very end (no multiline flag), and a non-ASCII
/// text can never be inside an ASCII class.
fn patternMatches(pattern: []const u8, text: []const u8) bool {
    var buf: [max_pattern_terms]Term = undefined;
    const pat = parsePattern(pattern, &buf) orelse return false;
    return matchTerms(pat.terms, text, 0, 0, pat.anchored);
}

/// True when the pattern is one pz can check.
fn patternSupported(pattern: []const u8) bool {
    var buf: [max_pattern_terms]Term = undefined;
    return parsePattern(pattern, &buf) != null;
}

/// The terms of the pattern against the text, from the term `ti` and the
/// byte `si`. A pattern without `$` matches a prefix.
fn matchTerms(terms: []const Term, text: []const u8, ti: usize, si: usize, anchored: bool) bool {
    if (ti == terms.len) return if (anchored) si == text.len else true;
    const term = terms[ti];
    const avail = text.len - si;
    const max_count: usize = switch (term.quant) {
        .optional => @min(avail, 1),
        .star, .plus => avail,
        .exactly => |n| @min(avail, n),
        .range => |r| @min(avail, r.max),
    };
    const min_count: usize = switch (term.quant) {
        .optional => 0,
        .star => 0,
        .plus => 1,
        .exactly => |n| n,
        .range => |r| r.min,
    };
    if (max_count < min_count) return false;
    var count = max_count;
    while (true) {
        var ok = true;
        var k: usize = 0;
        while (k < count) : (k += 1) {
            if (!classHas(term.class, text[si + k])) {
                ok = false;
                break;
            }
        }
        if (ok and matchTerms(terms, text, ti + 1, si + count, anchored)) return true;
        if (count == min_count) return false;
        count -= 1;
    }
}

fn kwNumber(map: ObjectMap, name: []const u8) ?f64 {
    const v = map.get(name) orelse return null;
    return v.float;
}

fn typeNameOf(name: []const u8) ?TypeName {
    return std.meta.stringToEnum(TypeName, name);
}

// ---------------------------------------------------------------------------------------------
// Check (compiled validator semantics)
// ---------------------------------------------------------------------------------------------

fn typeNameOk(tn: TypeName, v: Value) bool {
    return switch (tn) {
        .object => v == .object,
        .array => v == .array,
        .boolean => v == .bool,
        .integer => isInt(v),
        .number => isNum(v),
        .null => v == .null,
        .string => v == .string,
    };
}

fn typeOk(t: Value, v: Value) bool {
    switch (t) {
        .string => |s| return if (typeNameOf(s)) |tn| typeNameOk(tn, v) else true,
        .array => |a| {
            for (a.items) |item| {
                if (typeNameOf(item.string)) |tn| {
                    if (typeNameOk(tn, v)) return true;
                } else return true;
            }
            return false;
        },
        else => return true,
    }
}

fn isPropertyName(map: ObjectMap, key: []const u8) bool {
    const props = map.get("properties") orelse return false;
    return props.object.contains(key);
}

fn isRequiredName(map: ObjectMap, key: []const u8) bool {
    const req = map.get("required") orelse return false;
    for (req.array.items) |name| {
        if (std.mem.eql(u8, name.string, key)) return true;
    }
    return false;
}

fn valueLike(c: Value) bool {
    return switch (c) {
        .null, .bool, .string => true,
        .float => |f| std.math.isFinite(f),
        else => false,
    };
}

fn strictEq(a: Value, b: Value) bool {
    return switch (a) {
        .null => b == .null,
        .bool => |x| b == .bool and b.bool == x,
        .float => |x| b == .float and b.float == x,
        .string => |x| b == .string and std.mem.eql(u8, x, b.string),
        else => false,
    };
}

fn deepEq(ctx: *Ctx, l: Value, r: Value) Error!bool {
    try ctx.tick();
    switch (l) {
        .array => |la| {
            if (r != .array or r.array.items.len != la.items.len) return false;
            for (la.items, r.array.items) |x, y| {
                if (!try deepEq(ctx, x, y)) return false;
            }
            return true;
        },
        .object => |lo| {
            if (r != .object or r.object.count() != lo.count()) return false;
            for (lo.keys(), lo.values()) |k, x| {
                const y = r.object.get(k) orelse return false;
                if (!try deepEq(ctx, x, y)) return false;
            }
            return true;
        },
        else => return strictEq(l, r),
    }
}

fn constEq(ctx: *Ctx, data: Value, c: Value) Error!bool {
    if (valueLike(c)) return strictEq(data, c);
    return deepEq(ctx, data, c);
}

fn enumHas(ctx: *Ctx, data: Value, list: Value) Error!bool {
    for (list.array.items) |option| {
        if (try constEq(ctx, data, option)) return true;
    }
    return false;
}

fn multipleOk(dividend: f64, divisor: f64) bool {
    if (!std.math.isFinite(dividend)) return true;
    if (@floor(dividend) == dividend and @rem(1.0 / divisor, 1.0) == 0) return true;
    const mod = @rem(dividend, divisor);
    return @min(@abs(mod), @abs(mod - divisor), @abs(mod + divisor)) < 1e-10;
}

/// TypeBox CanAdditionalPropertiesFast: additionalProperties === false with `required` and
/// `properties` of equal length. Check then only compares the own-key count with `required.length`
/// (so required names missing from `properties`, or duplicated, behave differently from the
/// standard rule); Errors still uses the standard rule.
fn additionalFast(map: ObjectMap) bool {
    const ap = map.get("additionalProperties") orelse return false;
    if (ap != .bool or ap.bool) return false;
    const req = map.get("required") orelse return false;
    const props = map.get("properties") orelse return false;
    return props.object.count() == req.array.items.len;
}

fn check(ctx: *Ctx, sc: Value, v: Value) Error!bool {
    try ctx.tick();
    const map = switch (sc) {
        .bool => |b| return b,
        .object => |m| m,
        else => return error.UnsupportedSchema,
    };
    if (map.get("type")) |t| {
        if (!typeOk(t, v)) return false;
    }
    switch (v) {
        .object => |o| {
            if (map.get("required")) |req| {
                for (req.array.items) |name| {
                    if (!o.contains(name.string)) return false;
                }
            }
            if (map.get("additionalProperties")) |ap| {
                if (ctx.fast_ap and additionalFast(map)) {
                    if (o.count() != map.get("required").?.array.items.len) return false;
                } else for (o.keys(), o.values()) |key, child| {
                    if (isPropertyName(map, key)) continue;
                    if (!try check(ctx, ap, child)) return false;
                }
            }
            if (map.get("patternProperties")) |pp| {
                for (pp.object.values()) |ps| {
                    for (o.keys(), o.values()) |key, child| {
                        if (!anyKeyMatches(key)) continue;
                        if (!try check(ctx, ps, child)) return false;
                    }
                }
            }
            if (map.get("properties")) |props| {
                for (props.object.keys(), props.object.values()) |key, ps| {
                    if (o.get(key)) |child| {
                        if (!try check(ctx, ps, child)) return false;
                    }
                }
            }
            if (kwNumber(map, "maxProperties")) |m| if (!(@as(f64, @floatFromInt(o.count())) <= m)) return false;
            if (kwNumber(map, "minProperties")) |m| if (!(@as(f64, @floatFromInt(o.count())) >= m)) return false;
        },
        .array => |a| {
            if (map.get("items")) |items| {
                for (a.items) |e| {
                    if (!try check(ctx, items, e)) return false;
                }
            }
            const len: f64 = @floatFromInt(a.items.len);
            if (kwNumber(map, "maxItems")) |m| if (!(len <= m)) return false;
            if (kwNumber(map, "minItems")) |m| if (!(len >= m)) return false;
        },
        .string => |s| {
            if (map.contains("maxLength") or map.contains("minLength")) {
                const units = try utf16Of(ctx, s);
                if (kwNumber(map, "maxLength")) |m| if (!isMaxLengthFast(units, m)) return false;
                if (kwNumber(map, "minLength")) |m| if (!isMinLengthFast(units, m)) return false;
            }
            if (map.get("pattern")) |pattern| if (!patternMatches(pattern.string, s)) return false;
        },
        .float => |f| if (std.math.isFinite(f)) {
            if (kwNumber(map, "exclusiveMaximum")) |m| if (!(f < m)) return false;
            if (kwNumber(map, "exclusiveMinimum")) |m| if (!(f > m)) return false;
            if (kwNumber(map, "maximum")) |m| if (!(f <= m)) return false;
            if (kwNumber(map, "minimum")) |m| if (!(f >= m)) return false;
            if (kwNumber(map, "multipleOf")) |m| if (!multipleOk(f, m)) return false;
        },
        else => {},
    }
    if (map.get("const")) |c| {
        if (!try constEq(ctx, v, c)) return false;
    }
    if (map.get("enum")) |list| {
        if (!try enumHas(ctx, v, list)) return false;
    }
    if (map.get("not")) |member| {
        if (try check(ctx, member, v)) return false;
    }
    if (map.get("anyOf")) |members| {
        var any = false;
        for (members.array.items) |member| {
            if (try check(ctx, member, v)) {
                any = true;
                break;
            }
        }
        if (!any) return false;
    }
    if (map.get("oneOf")) |members| {
        var count: usize = 0;
        for (members.array.items) |member| {
            if (try check(ctx, member, v)) count += 1;
        }
        if (count != 1) return false;
    }
    return true;
}

// ---------------------------------------------------------------------------------------------
// TypeBox grapheme counting (UTF-16 code units, as the JS implementation sees strings)
// ---------------------------------------------------------------------------------------------

fn utf16Of(ctx: *Ctx, s: []const u8) Error![]const u16 {
    return std.unicode.wtf8ToWtf16LeAlloc(ctx.a, s) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidWtf8 => return error.InvalidValue,
    };
}

fn codePointAt(v: []const u16, i: usize) u32 {
    const hi: u32 = v[i];
    if (hi >= 0xD800 and hi <= 0xDBFF and i + 1 < v.len) {
        const lo: u32 = v[i + 1];
        if (lo >= 0xDC00 and lo <= 0xDFFF) return 0x10000 + ((hi - 0xD800) << 10) + (lo - 0xDC00);
    }
    return hi;
}

fn cpLen(cp: u32) usize {
    return if (cp > 0xFFFF) 2 else 1;
}

fn isCombiningMark(cp: u32) bool {
    return (cp >= 0x0300 and cp <= 0x036F) or (cp >= 0x1AB0 and cp <= 0x1AFF) or
        (cp >= 0x1DC0 and cp <= 0x1DFF) or (cp >= 0xFE20 and cp <= 0xFE2F);
}

fn isVariationSelector(cp: u32) bool {
    return cp >= 0xFE00 and cp <= 0xFE0F;
}

fn isRegionalIndicator(cp: u32) bool {
    return cp >= 0x1F1E6 and cp <= 0x1F1FF;
}

fn consumeModifiers(v: []const u16, from: usize) usize {
    var index = from;
    while (index < v.len) {
        const cp = codePointAt(v, index);
        if (isCombiningMark(cp) or isVariationSelector(cp)) index += cpLen(cp) else break;
    }
    return index;
}

fn nextCluster(v: []const u16, start: usize) usize {
    const start_cp = codePointAt(v, start);
    var end = start + cpLen(start_cp);
    end = consumeModifiers(v, end);
    while (end + 1 < v.len and v[end] == 0x200D) {
        const next_cp = codePointAt(v, end + 1);
        end += 1 + cpLen(next_cp);
        end = consumeModifiers(v, end);
    }
    if (isRegionalIndicator(start_cp) and end < v.len and isRegionalIndicator(codePointAt(v, end))) {
        end += cpLen(codePointAt(v, end));
    }
    return end;
}

fn isMinLength(v: []const u16, min: f64) bool {
    if (min == 0) return true;
    var count: f64 = 0;
    var index: usize = 0;
    while (index < v.len) {
        index = nextCluster(v, index);
        count += 1;
        if (count >= min) return true;
    }
    return false;
}

fn isMaxLength(v: []const u16, max: f64) bool {
    var count: f64 = 0;
    var index: usize = 0;
    while (index < v.len) {
        index = nextCluster(v, index);
        count += 1;
        if (count > max) return false;
    }
    return true;
}

fn isGraphemeUnit(unit: u16) bool {
    return (unit >= 0xD800 and unit <= 0xDBFF) or isCombiningMark(unit) or isVariationSelector(unit) or unit == 0x200D;
}

fn isMinLengthFast(v: []const u16, min: f64) bool {
    if (min == 0) return true;
    var index: usize = 0;
    while (index < v.len) {
        if (isGraphemeUnit(v[index])) return isMinLength(v, min);
        index += 1;
        if (@as(f64, @floatFromInt(index)) >= min) return true;
    }
    return false;
}

fn isMaxLengthFast(v: []const u16, max: f64) bool {
    var index: usize = 0;
    while (index < v.len) {
        if (isGraphemeUnit(v[index])) return isMaxLength(v, max);
        index += 1;
        if (@as(f64, @floatFromInt(index)) > max) return false;
    }
    return true;
}

// ---------------------------------------------------------------------------------------------
// Errors (TypeBox ErrorSchema order, en_US messages, max 8)
// ---------------------------------------------------------------------------------------------

const Seg = union(enum) { key: []const u8, index: usize };
const Path = struct { parent: ?*const Path, seg: Seg };

const Err = struct { base: []const u8, message: []const u8, req0: ?[]const u8 };
const ErrList = struct {
    a: Allocator,
    items: std.ArrayListUnmanaged(Err) = .empty,

    fn full(self: *const ErrList) bool {
        return self.items.items.len >= error_cap;
    }
};

/// Instance path as pi-ai formats it: drop one leading "/", then every "/" becomes ".".
fn pathText(ctx: *Ctx, path: ?*const Path) Error![]const u8 {
    var chain: [64]*const Path = undefined;
    var n: usize = 0;
    var cursor = path;
    while (cursor) |p| : (cursor = p.parent) {
        if (n == chain.len) return error.InputLimit;
        chain[n] = p;
        n += 1;
    }
    var bytes: std.ArrayListUnmanaged(u8) = .empty;
    var started = false;
    var i = n;
    while (i > 0) {
        i -= 1;
        if (started) try bytes.append(ctx.a, '.');
        started = true;
        switch (chain[i].seg) {
            .key => |k| {
                for (k) |c| try bytes.append(ctx.a, if (c == '/') '.' else c);
            },
            .index => |idx| {
                var buf: [24]u8 = undefined;
                const rendered = std.fmt.bufPrint(&buf, "{d}", .{idx}) catch return error.OutputLimit;
                try bytes.appendSlice(ctx.a, rendered);
            },
        }
    }
    return bytes.items;
}

fn addErr(ctx: *Ctx, out: *ErrList, path: ?*const Path, req0: ?[]const u8, comptime fmt: []const u8, args: anytype) Error!void {
    if (out.full()) return;
    const message = try std.fmt.allocPrint(ctx.a, fmt, args);
    const base = try pathText(ctx, path);
    try out.items.append(ctx.a, .{ .base = base, .message = message, .req0 = req0 });
}

fn limitText(ctx: *Ctx, f: f64) Error![]const u8 {
    return numberString(ctx.a, f);
}

fn errSchema(ctx: *Ctx, sc: Value, path: ?*const Path, v: Value, out: *ErrList) Error!bool {
    try ctx.tick();
    const map = switch (sc) {
        .bool => |b| {
            if (!b) try addErr(ctx, out, path, null, "schema is false", .{});
            return b;
        },
        .object => |m| m,
        else => return error.UnsupportedSchema,
    };
    var ok = true;
    if (map.get("type")) |t| {
        if (!typeOk(t, v)) {
            ok = false;
            switch (t) {
                .string => |s| try addErr(ctx, out, path, null, "must be {s}", .{s}),
                else => {
                    var joined: std.ArrayListUnmanaged(u8) = .empty;
                    for (t.array.items, 0..) |item, i| {
                        if (i != 0) try joined.appendSlice(ctx.a, " or ");
                        try joined.appendSlice(ctx.a, item.string);
                    }
                    try addErr(ctx, out, path, null, "must be either {s}", .{joined.items});
                },
            }
        }
    }
    switch (v) {
        .object => |o| {
            if (map.get("required")) |req| {
                var missing: std.ArrayListUnmanaged(u8) = .empty;
                var first: ?[]const u8 = null;
                for (req.array.items) |name| {
                    if (o.contains(name.string)) continue;
                    if (first == null) first = name.string else try missing.appendSlice(ctx.a, ", ");
                    try missing.appendSlice(ctx.a, name.string);
                }
                if (first) |f| {
                    ok = false;
                    try addErr(ctx, out, path, if (f.len == 0) null else f, "must have required properties {s}", .{missing.items});
                }
            }
            if (map.get("additionalProperties")) |ap| {
                var bad = false;
                for (o.keys(), o.values()) |key, child| {
                    if (isPropertyName(map, key)) continue;
                    if (!try check(ctx, ap, child)) bad = true;
                }
                if (bad) {
                    ok = false;
                    try addErr(ctx, out, path, null, "must not have additional properties", .{});
                }
            }
            if (map.get("patternProperties")) |pp| {
                for (pp.object.values()) |ps| {
                    for (o.keys(), o.values()) |key, child| {
                        if (!anyKeyMatches(key)) continue;
                        const seg: Path = .{ .parent = path, .seg = .{ .key = key } };
                        if (!try errSchema(ctx, ps, &seg, child, out)) ok = false;
                    }
                }
            }
            if (map.get("properties")) |props| {
                for (props.object.keys(), props.object.values()) |key, ps| {
                    if (o.get(key)) |child| {
                        const seg: Path = .{ .parent = path, .seg = .{ .key = key } };
                        if (!try errSchema(ctx, ps, &seg, child, out)) ok = false;
                    }
                }
            }
            if (kwNumber(map, "maxProperties")) |m| if (!(@as(f64, @floatFromInt(o.count())) <= m)) {
                ok = false;
                try addErr(ctx, out, path, null, "must not have more than {s} properties", .{try limitText(ctx, m)});
            };
        },
        .array => |a| {
            if (map.get("items")) |items| {
                for (a.items, 0..) |e, i| {
                    const seg: Path = .{ .parent = path, .seg = .{ .index = i } };
                    if (!try errSchema(ctx, items, &seg, e, out)) ok = false;
                }
            }
            const len: f64 = @floatFromInt(a.items.len);
            if (kwNumber(map, "maxItems")) |m| if (!(len <= m)) {
                ok = false;
                try addErr(ctx, out, path, null, "must not have more than {s} items", .{try limitText(ctx, m)});
            };
            if (kwNumber(map, "minItems")) |m| if (!(len >= m)) {
                ok = false;
                try addErr(ctx, out, path, null, "must not have fewer than {s} items", .{try limitText(ctx, m)});
            };
        },
        .string => |s| {
            if (map.contains("maxLength") or map.contains("minLength")) {
                const units = try utf16Of(ctx, s);
                if (kwNumber(map, "maxLength")) |m| if (!isMaxLengthFast(units, m)) {
                    ok = false;
                    try addErr(ctx, out, path, null, "must not have more than {s} characters", .{try limitText(ctx, m)});
                };
                if (kwNumber(map, "minLength")) |m| if (!isMinLengthFast(units, m)) {
                    ok = false;
                    try addErr(ctx, out, path, null, "must not have fewer than {s} characters", .{try limitText(ctx, m)});
                };
            }
            if (map.get("pattern")) |pattern| if (!patternMatches(pattern.string, s)) {
                ok = false;
                try addErr(ctx, out, path, null, "must match pattern \"{s}\"", .{pattern.string});
            };
        },
        .float => |f| if (std.math.isFinite(f)) {
            if (kwNumber(map, "exclusiveMaximum")) |m| if (!(f < m)) {
                ok = false;
                try addErr(ctx, out, path, null, "must be < {s}", .{try limitText(ctx, m)});
            };
            if (kwNumber(map, "exclusiveMinimum")) |m| if (!(f > m)) {
                ok = false;
                try addErr(ctx, out, path, null, "must be > {s}", .{try limitText(ctx, m)});
            };
            if (kwNumber(map, "maximum")) |m| if (!(f <= m)) {
                ok = false;
                try addErr(ctx, out, path, null, "must be <= {s}", .{try limitText(ctx, m)});
            };
            if (kwNumber(map, "minimum")) |m| if (!(f >= m)) {
                ok = false;
                try addErr(ctx, out, path, null, "must be >= {s}", .{try limitText(ctx, m)});
            };
            if (kwNumber(map, "multipleOf")) |m| if (!multipleOk(f, m)) {
                ok = false;
                try addErr(ctx, out, path, null, "must be multiple of {s}", .{try limitText(ctx, m)});
            };
        },
        else => {},
    }
    if (map.get("const")) |c| {
        if (!try constEq(ctx, v, c)) {
            ok = false;
            try addErr(ctx, out, path, null, "must be equal to constant", .{});
        }
    }
    if (map.get("enum")) |list| {
        if (!try enumHas(ctx, v, list)) {
            ok = false;
            try addErr(ctx, out, path, null, "must be equal to one of the allowed values", .{});
        }
    }
    if (map.get("not")) |member| {
        if (try check(ctx, member, v)) {
            ok = false;
            try addErr(ctx, out, path, null, "must not be valid", .{});
        }
    }
    if (map.get("anyOf")) |members| {
        var matched = false;
        var failed: std.ArrayListUnmanaged(ErrList) = .empty;
        for (members.array.items) |member| {
            var nested: ErrList = .{ .a = ctx.a };
            if (try errSchema(ctx, member, path, v, &nested)) matched = true else try failed.append(ctx.a, nested);
        }
        if (!matched) {
            ok = false;
            for (failed.items) |nested| {
                for (nested.items.items) |e| {
                    if (!out.full()) try out.items.append(ctx.a, e);
                }
            }
            try addErr(ctx, out, path, null, "must match a schema in anyOf", .{});
        }
    }
    if (map.get("oneOf")) |members| {
        var passing: usize = 0;
        var failed: std.ArrayListUnmanaged(ErrList) = .empty;
        for (members.array.items) |member| {
            var nested: ErrList = .{ .a = ctx.a };
            if (try errSchema(ctx, member, path, v, &nested)) passing += 1 else try failed.append(ctx.a, nested);
        }
        if (passing != 1) {
            ok = false;
            // Branch diagnostics only when no branch passed; two passing branches add just the keyword error.
            if (passing == 0) for (failed.items) |nested| {
                for (nested.items.items) |e| {
                    if (!out.full()) try out.items.append(ctx.a, e);
                }
            };
            try addErr(ctx, out, path, null, "must match exactly one schema in oneOf", .{});
        }
    }
    return ok;
}

// ---------------------------------------------------------------------------------------------
// normalizeOptionalNulls
// ---------------------------------------------------------------------------------------------

fn normNulls(ctx: *Ctx, slot: *Value, sc: Value) Error!void {
    try ctx.tick();
    const map = switch (sc) {
        .object => |m| m,
        else => return,
    };
    switch (slot.*) {
        .array => |a| {
            if (map.get("items")) |items| {
                for (a.items) |*e| try normNulls(ctx, e, items);
            }
            return;
        },
        .object => {},
        else => return,
    }
    const props = (map.get("properties") orelse return).object;
    for (props.keys(), props.values()) |key, ps| {
        const child = slot.object.getPtr(key) orelse continue;
        if (child.* == .null and !isRequiredName(map, key) and !(try check(ctx, ps, .null))) {
            _ = slot.object.orderedRemove(key);
        } else {
            try normNulls(ctx, child, ps);
        }
    }
}

// ---------------------------------------------------------------------------------------------
// Value.Convert (TypeBox)
// ---------------------------------------------------------------------------------------------

const Kind = enum { none, array, boolean, integer, literal, null, number, object, string, @"union" };
const type_kinds = std.StaticStringMap(Kind).initComptime(.{
    .{ "array", .array },
    .{ "boolean", .boolean },
    .{ "integer", .integer },
    .{ "null", .null },
    .{ "number", .number },
    .{ "object", .object },
    .{ "string", .string },
});

/// TypeBox `~kind` names (non-enumerable on schemas built with `Type.*`). A schema that carries one
/// is converted by that kind exactly; Record and Unknown values are never converted.
const tb_kinds = std.StaticStringMap(Kind).initComptime(.{
    .{ "Array", .array },
    .{ "Boolean", .boolean },
    .{ "Integer", .integer },
    .{ "Literal", .literal },
    .{ "Null", .null },
    .{ "Number", .number },
    .{ "Object", .object },
    .{ "String", .string },
    .{ "Union", .@"union" },
});

fn kindOf(sc: Value) Kind {
    const map = switch (sc) {
        .object => |m| m,
        else => return .none,
    };
    if (map.get("~kind")) |named| {
        if (named != .string) return .none;
        const kind = tb_kinds.get(named.string) orelse return .none;
        switch (kind) {
            .@"union" => return if (map.get("anyOf")) |a| (if (a == .array) .@"union" else .none) else .none,
            .literal => return if (map.get("const")) |c| (switch (c) {
                .string, .bool => .literal,
                .float => |f| if (std.math.isFinite(f)) .literal else .none,
                else => .none,
            }) else .none,
            else => return kind,
        }
    }
    if (map.get("anyOf")) |a| {
        if (a == .array) return .@"union";
    }
    if (map.get("const")) |c| {
        return switch (c) {
            .string, .bool => .literal,
            .float => |f| if (std.math.isFinite(f)) .literal else .none,
            else => .none,
        };
    }
    if (map.contains("enum")) return .none;
    if (map.get("type")) |t| {
        if (t == .string) return type_kinds.get(t.string) orelse .none;
    }
    return .none;
}

fn convert(ctx: *Ctx, sc: Value, v: Value) Error!Value {
    try ctx.tick();
    const map = switch (sc) {
        .object => |m| m,
        else => return v,
    };
    switch (kindOf(sc)) {
        .none => return v,
        .array => {
            const items: Value = map.get("items") orelse .{ .bool = true };
            var out: std.json.Array = .init(ctx.a);
            if (v == .array) {
                try out.ensureTotalCapacity(v.array.items.len);
                for (v.array.items) |e| out.appendAssumeCapacity(try convert(ctx, items, e));
            } else {
                try out.append(try convert(ctx, items, v));
            }
            return .{ .array = out };
        },
        .boolean => return if (tryBoolean(v)) |b| .{ .bool = b } else v,
        .number => return if (try tryNumber(ctx, v)) |n| .{ .float = n } else v,
        .integer => return if (try tryNumber(ctx, v)) |n| .{ .float = @trunc(n) } else v,
        .string => return if (try tryString(ctx, v)) |s| .{ .string = s } else v,
        .null => return if (tryNull(v)) .null else v,
        .literal => {
            const c = map.get("const") orelse return v;
            switch (c) {
                .string => |cs| {
                    if (v == .string and std.mem.eql(u8, v.string, cs)) return v;
                    if (try tryString(ctx, v)) |s| {
                        if (std.mem.eql(u8, s, cs)) return .{ .string = s };
                    }
                },
                .float => |cf| {
                    if (v == .float and v.float == cf) return v;
                    if (try tryNumber(ctx, v)) |n| {
                        if (n == cf) return .{ .float = n };
                    }
                },
                .bool => |cb| {
                    if (v == .bool and v.bool == cb) return v;
                    if (tryBoolean(v)) |b| {
                        if (b == cb) return .{ .bool = b };
                    }
                },
                else => {},
            }
            return v;
        },
        .object => {
            if (v != .object) return v;
            const o = v.object;
            const props: ?ObjectMap = if (map.get("properties")) |p| (if (p == .object) p.object else null) else null;
            if (props) |pm| {
                for (pm.keys(), pm.values()) |pk, ps| {
                    if (o.getPtr(pk)) |slot| slot.* = try convert(ctx, ps, slot.*);
                }
            }
            // TypeBox loops every property regexp over every key and converts the keys that do
            // NOT match that one regexp with additionalProperties, so a key is revisited once per
            // other property. The nested loop is reproduced as is.
            if (map.get("additionalProperties")) |ap| {
                if (ap == .object) {
                    if (props) |pm| {
                        for (pm.keys()) |pk| {
                            for (o.keys(), o.values()) |k, *slot| {
                                if (!std.mem.eql(u8, k, pk)) slot.* = try convert(ctx, ap, slot.*);
                            }
                        }
                    }
                }
            }
            return v;
        },
        .@"union" => {
            const saved = ctx.fast_ap;
            ctx.fast_ap = false;
            defer ctx.fast_ap = saved;
            const members = map.get("anyOf").?.array.items;
            for (members) |member| {
                if (try check(ctx, member, v)) return v;
            }
            for (members) |member| {
                const candidate = try convert(ctx, member, try cloneValue(ctx.a, v));
                if (try check(ctx, sc, candidate)) return candidate;
            }
            return v;
        },
    }
}

// ---------------------------------------------------------------------------------------------
// coerceWithJsonSchema
// ---------------------------------------------------------------------------------------------

const Coerced = struct { v: Value, changed: bool };

const TypeList = struct {
    names: [8]TypeName = undefined,
    len: usize = 0,

    fn slice(self: *const TypeList) []const TypeName {
        return self.names[0..self.len];
    }
};

fn schemaTypes(map: ObjectMap) TypeList {
    var list: TypeList = .{};
    const t = map.get("type") orelse return list;
    switch (t) {
        .string => |s| if (typeNameOf(s)) |tn| {
            list.names[0] = tn;
            list.len = 1;
        },
        .array => |a| for (a.items) |item| {
            if (typeNameOf(item.string)) |tn| {
                if (list.len < list.names.len) {
                    list.names[list.len] = tn;
                    list.len += 1;
                }
            }
        },
        else => {},
    }
    return list;
}

fn matchesJsonType(v: Value, tn: TypeName) bool {
    return switch (tn) {
        .number => v == .float,
        .integer => v == .float and std.math.isFinite(v.float) and @floor(v.float) == v.float,
        .boolean => v == .bool,
        .string => v == .string,
        .null => v == .null,
        .array => v == .array,
        .object => v == .object,
    };
}

/// Port of coercePrimitiveByType; null means the value is returned unchanged.
fn coercePrimitive(ctx: *Ctx, v: Value, tn: TypeName) Error!?Value {
    switch (tn) {
        .number => {
            if (v == .null) return .{ .float = 0 };
            if (v == .string and jstext.trim(v.string).len != 0) {
                if (try jsToNumber(ctx, v.string)) |n| {
                    if (std.math.isFinite(n)) return .{ .float = n };
                }
            }
            if (v == .bool) return .{ .float = if (v.bool) 1 else 0 };
            return null;
        },
        .integer => {
            if (v == .null) return .{ .float = 0 };
            if (v == .string and jstext.trim(v.string).len != 0) {
                if (try jsToNumber(ctx, v.string)) |n| {
                    if (std.math.isFinite(n) and @floor(n) == n) return .{ .float = n };
                }
            }
            if (v == .bool) return .{ .float = if (v.bool) 1 else 0 };
            return null;
        },
        .boolean => {
            if (v == .null) return .{ .bool = false };
            if (v == .string) {
                if (std.mem.eql(u8, v.string, "true")) return .{ .bool = true };
                if (std.mem.eql(u8, v.string, "false")) return .{ .bool = false };
            }
            if (v == .float) {
                if (v.float == 1) return .{ .bool = true };
                if (v.float == 0) return .{ .bool = false };
            }
            return null;
        },
        .string => {
            if (v == .null) return .{ .string = "" };
            if (v == .float) return .{ .string = try numberString(ctx.a, v.float) };
            if (v == .bool) return .{ .string = if (v.bool) "true" else "false" };
            return null;
        },
        .null => {
            if (v == .string and v.string.len == 0) return .null;
            if (v == .float and v.float == 0) return .null;
            if (v == .bool and !v.bool) return .null;
            return null;
        },
        .object, .array => return null,
    }
}

fn coerceUnion(ctx: *Ctx, members: []const Value, v: Value) Error!Coerced {
    for (members) |member| {
        if (try check(ctx, member, v)) return .{ .v = v, .changed = false };
    }
    for (members) |member| {
        const candidate = try cloneValue(ctx.a, v);
        const coerced = try coerce(ctx, member, candidate);
        if (try check(ctx, member, coerced.v)) return .{ .v = coerced.v, .changed = true };
    }
    return .{ .v = v, .changed = false };
}

fn coerce(ctx: *Ctx, sc: Value, value: Value) Error!Coerced {
    try ctx.tick();
    const map = switch (sc) {
        .object => |m| m,
        else => return .{ .v = value, .changed = false },
    };
    var next = value;
    var changed = false;
    if (map.get("anyOf")) |members| {
        const r = try coerceUnion(ctx, members.array.items, next);
        if (r.changed) {
            next = r.v;
            changed = true;
        }
    }
    if (map.get("oneOf")) |members| {
        const r = try coerceUnion(ctx, members.array.items, next);
        if (r.changed) {
            next = r.v;
            changed = true;
        }
    }
    const types = schemaTypes(map);
    var matches_member = false;
    if (types.len > 1) {
        for (types.slice()) |tn| matches_member = matches_member or matchesJsonType(next, tn);
    }
    if (types.len > 0 and !matches_member) {
        for (types.slice()) |tn| {
            if (try coercePrimitive(ctx, next, tn)) |candidate| {
                next = candidate;
                changed = true;
                break;
            }
        }
    }
    var has_object = false;
    var has_array = false;
    for (types.slice()) |tn| {
        has_object = has_object or tn == .object;
        has_array = has_array or tn == .array;
    }
    if (has_object and next == .object) {
        const o = next.object;
        if (map.get("properties")) |props| {
            for (props.object.keys(), props.object.values()) |key, ps| {
                if (o.getPtr(key)) |slot| slot.* = (try coerce(ctx, ps, slot.*)).v;
            }
        }
        if (map.get("additionalProperties")) |ap| {
            if (ap == .object) {
                for (o.keys(), o.values()) |key, *slot| {
                    if (isPropertyName(map, key)) continue;
                    slot.* = (try coerce(ctx, ap, slot.*)).v;
                }
            }
        }
    }
    if (has_array and next == .array) {
        if (map.get("items")) |items| {
            if (items == .object) {
                for (next.array.items) |*e| e.* = (try coerce(ctx, items, e.*)).v;
            }
        }
    }
    return .{ .v = next, .changed = changed };
}

// ---------------------------------------------------------------------------------------------
// Output
// ---------------------------------------------------------------------------------------------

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
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer out.deinit();
        writeJsonString(&out.writer, text) catch return error.OutOfMemory;
        try self.append(out.written());
    }

    /// JSON.stringify(value, null, 2) when `pretty`, compact otherwise.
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
                    try self.append(try jstext.numberText(&buffer, number));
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

fn renderDiagnostic(alloc: Allocator, tool_name: []const u8, original: Value, errors: []const Err) Error![]const u8 {
    var output: JsonOutput = .{ .alloc = alloc };
    try output.append("Validation failed for tool \"");
    try output.append(tool_name);
    try output.append("\":\n");
    if (errors.len == 0) {
        try output.append("Unknown validation error");
    } else for (errors, 0..) |item, i| {
        if (i != 0) try output.append("\n");
        try output.append("  - ");
        if (item.req0) |first| {
            if (item.base.len != 0) {
                try output.append(item.base);
                try output.append(".");
            }
            try output.append(first);
        } else {
            try output.append(if (item.base.len != 0) item.base else "root");
        }
        try output.append(": ");
        try output.append(item.message);
    }
    try output.append("\n\nReceived arguments:\n");
    try output.value(original, true, 0);
    return output.bytes.items;
}

/// A JSON string literal with JS `JSON.stringify` escaping.
pub fn writeJsonString(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    const hex = "0123456789abcdef";
    try w.writeByte('"');
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const byte = text[i];
        // Canonical WTF-8 encodes a lone UTF-16 unit as ED A0..BF 80..BF.
        // JSON.stringify escapes that unit; paired scalars remain valid UTF-8.
        if (byte == 0xed and i + 2 < text.len and text[i + 1] >= 0xa0 and text[i + 1] <= 0xbf and text[i + 2] >= 0x80 and text[i + 2] <= 0xbf) {
            const n: u16 = 0xd000 | (@as(u16, text[i + 1] & 63) << 6) | (text[i + 2] & 63);
            try w.writeAll(&[6]u8{ '\\', 'u', hex[n >> 12], hex[(n >> 8) & 15], hex[(n >> 4) & 15], hex[n & 15] });
            i += 2;
            continue;
        }
        switch (byte) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            8 => try w.writeAll("\\b"),
            9 => try w.writeAll("\\t"),
            10 => try w.writeAll("\\n"),
            12 => try w.writeAll("\\f"),
            13 => try w.writeAll("\\r"),
            0...7, 11, 14...31 => try w.writeAll(&[6]u8{ '\\', 'u', '0', '0', hex[byte >> 4], hex[byte & 15] }),
            else => {
                // Unbuffered comparison writers otherwise drain once per byte.
                // Let the outer loop inspect every possible WTF-8 escape.
                const start = i;
                while (i + 1 < text.len) {
                    const next = text[i + 1];
                    if (next < 32 or next == '"' or next == '\\' or next == 0xed) break;
                    i += 1;
                }
                try w.writeAll(text[start .. i + 1]);
            },
        }
    }
    try w.writeByte('"');
}

/// Compact `JSON.stringify` of a validated value: numbers follow Number::toString (non-finite
/// becomes `null`, -0 becomes `0`), strings use JS escaping, object keys are written in map order
/// (a `Prepared` value is already in JS enumeration order).
pub fn writeJson(w: *std.Io.Writer, v: Value) (Error || std.Io.Writer.Error)!void {
    switch (v) {
        .null => try w.writeAll("null"),
        .bool => |b| try w.writeAll(if (b) "true" else "false"),
        .integer, .float, .number_string => {
            try writeJsonNumber(w, try numericValue(v));
        },
        .string => |text| try writeJsonString(w, text),
        .array => |array| {
            try w.writeByte('[');
            for (array.items, 0..) |item, i| {
                if (i != 0) try w.writeByte(',');
                try writeJson(w, item);
            }
            try w.writeByte(']');
        },
        .object => |map| {
            try w.writeByte('{');
            for (map.keys(), map.values(), 0..) |key, item, i| {
                if (i != 0) try w.writeByte(',');
                try writeJsonString(w, key);
                try w.writeByte(':');
                try writeJson(w, item);
            }
            try w.writeByte('}');
        },
    }
}

fn writeJsonNumber(w: *std.Io.Writer, number: f64) std.Io.Writer.Error!void {
    if (!std.math.isFinite(number)) return w.writeAll("null");
    // A finite binary64's shortest JS decimal always fits numberText's 64 bytes.
    var buffer: [64]u8 = undefined;
    try w.writeAll(jstext.numberText(&buffer, number) catch unreachable);
}

/// Project a typed public wire shape using the same scalar rules as writeJson.
/// This borrows the value and allocates nothing. It deliberately preserves Zig's
/// struct/tagged-union shape and the writer's whitespace/null-field options;
/// callers must exclude internal execution carriers from the supplied shape.
/// String slices must be canonical WTF-8, as retained Pi strings are.
/// Owned typed JSON with the same canonical WTF-8 projection as tool events.
/// Only the allocating output writer can fail; WriteFailed is OutOfMemory.
pub fn projectedAlloc(allocator: Allocator, value: anytype, options: std.json.Stringify.Options) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var writer: std.json.Stringify = .{ .writer = &out.writer, .options = options };
    writeProjected(&writer, value) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

pub fn writeProjected(jw: *std.json.Stringify, value: anytype) std.json.Stringify.Error!void {
    const T = @TypeOf(value);
    if (T == Value) {
        return switch (value) {
            .string => |text| writeProjected(jw, text),
            .array => |items| blk: {
                try jw.beginArray();
                for (items.items) |item| try writeProjected(jw, item);
                try jw.endArray();
                break :blk;
            },
            .object => |fields| blk: {
                try jw.beginObject();
                for (fields.keys(), fields.values()) |key, item| {
                    try jw.beginObjectFieldRaw();
                    try writeJsonString(jw.writer, key);
                    jw.endObjectFieldRaw();
                    try writeProjected(jw, item);
                }
                try jw.endObject();
                break :blk;
            },
            .float => |number| writeProjected(jw, number),
            .null, .bool, .integer, .number_string => jw.write(value),
        };
    }
    switch (@typeInfo(T)) {
        .float, .comptime_float => {
            try jw.beginWriteRaw();
            try writeJsonNumber(jw.writer, @floatCast(value));
            jw.endWriteRaw();
        },
        .optional => if (value) |v| try writeProjected(jw, v) else try jw.write(null),
        .@"struct" => |s| {
            if (std.meta.hasFn(T, "jsonStringify")) return jw.write(value);
            if (s.is_tuple) try jw.beginArray() else try jw.beginObject();
            inline for (s.field_names, s.field_types) |name, Field| {
                if (Field == void) continue;
                var emit = true;
                if (@typeInfo(Field) == .optional) {
                    if (!jw.options.emit_null_optional_fields and @field(value, name) == null) emit = false;
                }
                if (emit) {
                    if (!s.is_tuple) try jw.objectField(name);
                    try writeProjected(jw, @field(value, name));
                }
            }
            if (s.is_tuple) try jw.endArray() else try jw.endObject();
        },
        .@"union" => |u| {
            if (std.meta.hasFn(T, "jsonStringify")) return jw.write(value);
            const Tag = u.tag_type orelse @compileError("wire projection requires a tagged union");
            try jw.beginObject();
            inline for (u.field_names, u.field_types) |name, Field| {
                if (value == @field(Tag, name)) {
                    try jw.objectField(name);
                    if (Field == void) {
                        try jw.beginObject();
                        try jw.endObject();
                    } else try writeProjected(jw, @field(value, name));
                    break;
                }
            } else unreachable;
            try jw.endObject();
        },
        .pointer => |ptr| switch (ptr.size) {
            .one => if (@typeInfo(ptr.child) == .array) {
                try writeProjected(jw, @as([]const std.meta.Elem(ptr.child), value));
            } else try writeProjected(jw, value.*),
            .slice, .many => {
                if (ptr.size == .many and ptr.sentinel() == null) @compileError("wire projection requires a bounded pointer");
                const slice = if (ptr.size == .many) std.mem.span(value) else value;
                if (ptr.child == u8 and !jw.options.emit_strings_as_arrays) {
                    try jw.beginWriteRaw();
                    try writeJsonString(jw.writer, slice);
                    jw.endWriteRaw();
                } else {
                    try jw.beginArray();
                    for (slice) |v| try writeProjected(jw, v);
                    try jw.endArray();
                }
            },
            else => @compileError("wire projection requires a bounded pointer"),
        },
        .array => try writeProjected(jw, &value),
        else => try jw.write(value),
    }
}

/// Deepest array/object nesting `echo` parses; the parser recurses once per level.
const echo_depth_limit = 512;

/// Whether `text` opens more than `limit` arrays or objects at once (brackets inside strings do not count).
fn nestingExceeds(text: []const u8, limit: usize) bool {
    var depth: usize = 0;
    var in_string = false;
    var escaped = false;
    for (text) |byte| {
        if (in_string) {
            if (escaped) {
                escaped = false;
            } else if (byte == '\\') {
                escaped = true;
            } else if (byte == '"') {
                in_string = false;
            }
            continue;
        }
        switch (byte) {
            '"' => in_string = true,
            '[', '{' => {
                depth += 1;
                if (depth > limit) return true;
            },
            ']', '}' => depth -|= 1,
            else => {},
        }
    }
    return false;
}

/// `JSON.stringify(JSON.parse(text))`: the compact text pi-ai keeps for a tool call's
/// `arguments` (keys in JS enumeration order, numbers as Number::toString, JS string escapes).
/// `error.InvalidValue` when `text` is not JSON or nests deeper than 512 levels. No size limit: a
/// model may write a large file.
pub fn echo(alloc: Allocator, text: []const u8) Error![]u8 {
    if (nestingExceeds(text, echo_depth_limit)) return error.InvalidValue;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const parsed = std.json.parseFromSliceLeaky(Value, a, text, .{ .parse_numbers = false, .duplicate_field_behavior = .use_last }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidValue,
    };
    const ordered = try cloneValue(a, parsed);
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    writeJson(&out.writer, ordered) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        else => |e| return e,
    };
    return out.toOwnedSlice();
}

// =============================================================================================
// Tests. Expected values come only from the recorded oracle corpus (pi_args_reference.json,
// copy of artifacts/pi-parity-20261021/pi-args-oracle-r1/corpus.json) or literal constants.
// =============================================================================================

const testing = std.testing;
const ref_text = @embedFile("pi_args_reference.json");
const pinned_sha256 = "ff837118f507050e422bf783ed4b22bc88bbbfdf2ec6eab5bc4102931f935a7f";
const pinned_cases: usize = 18642;
const pinned_valid: usize = 7470;
const pinned_invalid: usize = 10973;
const pinned_unsupported: usize = 199;

test "PIARGS corpus fixture is pinned by sha256" {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(ref_text, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    try testing.expectEqualStrings(pinned_sha256, &hex);
}

test "PIARGS writeJson serializes validated numbers and strings like JSON.stringify" {
    const alloc = testing.allocator;
    var schema = try parseNumbers(alloc, "{}");
    defer schema.deinit();
    var input = try parseNumbers(alloc, "{\"n\":-0,\"b\":1e21,\"t\":0.1,\"i\":5,\"s\":\"a\\\"b\\n\\u0001\\u007f\",\"l\":[1,null,true],\"o\":{},\"big\":1e400,\"z\":5e-324}");
    defer input.deinit();
    var prepared = try prepare(alloc, "t", schema.value, false, input.value);
    defer prepared.deinit();
    var buf: [256]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try writeJson(&w, prepared.outcome.valid);
    try testing.expectEqualStrings("{\"n\":0,\"b\":1e+21,\"t\":0.1,\"i\":5,\"s\":\"a\\\"b\\n\\u0001\x7f\",\"l\":[1,null,true],\"o\":{},\"big\":null,\"z\":5e-324}", w.buffered());
}

test "PIARGS boolean root properties and anyOf schemas are explicit UnsupportedSchema" {
    const alloc = testing.allocator;
    const texts = [_][]const u8{
        "true",
        "false",
        "{\"type\":\"object\",\"properties\":{\"a\":false}}",
        "{\"type\":\"object\",\"properties\":{\"a\":true}}",
        "{\"type\":\"object\",\"properties\":{\"a\":{\"anyOf\":[true,{\"type\":\"number\"}]}}}",
    };
    for (texts) |text| {
        var schema = try parseNumbers(alloc, text);
        defer schema.deinit();
        try testing.expectError(error.UnsupportedSchema, prepare(alloc, "t", schema.value, false, .null));
    }
    // Boolean items / additionalProperties remain supported.
    var ok = try parseNumbers(alloc, "{\"type\":\"object\",\"additionalProperties\":false,\"properties\":{\"b\":{\"type\":\"array\",\"items\":false}}}");
    defer ok.deinit();
    var p = try prepare(alloc, "t", ok.value, false, .null);
    p.deinit();
}

const RefSchema = struct { tool: []const u8, typebox: bool, unsupported: bool, params: std.json.Parsed(Value) };

fn refStr(v: Value, key: []const u8) []const u8 {
    return v.object.get(key).?.string;
}

fn refBool(v: Value, key: []const u8) bool {
    return v.object.get(key).?.bool;
}

/// Same grammar as the oracle snapshot: n t f | #<binary64 BE hex> | JSON string | [..] | {..}.
fn snapshotInto(out: *JsonOutput, v: Value) Error!void {
    switch (v) {
        .null => try out.append("n"),
        .bool => |b| try out.append(if (b) "t" else "f"),
        .float => |f| {
            var buf: [17]u8 = undefined;
            try out.append(std.fmt.bufPrint(&buf, "#{x:0>16}", .{@as(u64, @bitCast(f))}) catch return error.OutputLimit);
        },
        .string => |s| try out.string(s),
        .array => |a| {
            try out.append("[");
            for (a.items, 0..) |item, i| {
                if (i != 0) try out.append(",");
                try snapshotInto(out, item);
            }
            try out.append("]");
        },
        .object => |m| {
            try out.append("{");
            for (m.keys(), m.values(), 0..) |k, item, i| {
                if (i != 0) try out.append(",");
                try out.string(k);
                try out.append(":");
                try snapshotInto(out, item);
            }
            try out.append("}");
        },
        .integer, .number_string => return error.InvalidValue,
    }
}

fn clip(text: []const u8) []const u8 {
    return text[0..@min(text.len, 260)];
}

const Loaded = struct {
    parsed: std.json.Parsed(Value),
    schemas: std.StringHashMap(RefSchema),

    fn init(alloc: Allocator) !Loaded {
        var parsed = try std.json.parseFromSlice(Value, alloc, ref_text, .{});
        errdefer parsed.deinit();
        var schemas = std.StringHashMap(RefSchema).init(alloc);
        errdefer {
            var it = schemas.valueIterator();
            while (it.next()) |s| s.params.deinit();
            schemas.deinit();
        }
        for (parsed.value.object.get("schemas").?.array.items) |s| {
            var params = try std.json.parseFromSlice(Value, alloc, refStr(s, "parameters"), .{ .parse_numbers = false, .duplicate_field_behavior = .use_last });
            errdefer params.deinit();
            try schemas.put(refStr(s, "id"), .{
                .tool = refStr(s, "tool"),
                .typebox = refBool(s, "typebox"),
                .unsupported = refBool(s, "unsupported"),
                .params = params,
            });
        }
        return .{ .parsed = parsed, .schemas = schemas };
    }

    fn deinit(self: *Loaded) void {
        var it = self.schemas.valueIterator();
        while (it.next()) |s| s.params.deinit();
        self.schemas.deinit();
        self.parsed.deinit();
    }

    fn cases(self: *const Loaded) []const Value {
        return self.parsed.value.object.get("cases").?.array.items;
    }
};

test "PIARGS replay every corpus case with exact bytes" {
    const alloc = testing.allocator;
    var loaded = try Loaded.init(alloc);
    defer loaded.deinit();
    var failures: usize = 0;
    var valid_seen: usize = 0;
    var invalid_seen: usize = 0;
    var unsupported_seen: usize = 0;
    for (loaded.cases(), 0..) |case, index| {
        const schema = loaded.schemas.get(refStr(case, "s")).?;
        var input = try std.json.parseFromSlice(Value, alloc, refStr(case, "in"), .{ .parse_numbers = false, .duplicate_field_behavior = .use_last });
        defer input.deinit();
        const result = prepare(alloc, schema.tool, schema.params.value, schema.typebox, input.value);
        if (schema.unsupported) {
            unsupported_seen += 1;
            if (result) |ok_value| {
                var p = ok_value;
                p.deinit();
                failures += 1;
                std.debug.print("case {d} {s}: expected UnsupportedSchema, got success\n", .{ index, refStr(case, "s") });
            } else |err| if (err != error.UnsupportedSchema) {
                failures += 1;
                std.debug.print("case {d} {s}: expected UnsupportedSchema, got {s}\n", .{ index, refStr(case, "s"), @errorName(err) });
            }
            continue;
        }
        var prepared = result catch |err| {
            failures += 1;
            if (failures <= 40) std.debug.print("case {d} {s} {s}: error {s}\n", .{ index, refStr(case, "s"), clip(refStr(case, "in")), @errorName(err) });
            continue;
        };
        defer prepared.deinit();
        const expect_ok = refBool(case, "ok");
        switch (prepared.outcome) {
            .valid => |v| {
                valid_seen += 1;
                var snap: JsonOutput = .{ .alloc = alloc };
                defer snap.bytes.deinit(alloc);
                try snapshotInto(&snap, v);
                if (!expect_ok or !std.mem.eql(u8, snap.bytes.items, refStr(case, "snap"))) {
                    failures += 1;
                    if (failures <= 40) std.debug.print("case {d} {s} {s}\n  expected {s}\n  actual   {s}\n", .{ index, refStr(case, "s"), clip(refStr(case, "in")), if (expect_ok) clip(refStr(case, "snap")) else clip(refStr(case, "err")), clip(snap.bytes.items) });
                }
            },
            .invalid => |message| {
                invalid_seen += 1;
                if (expect_ok or !std.mem.eql(u8, message, refStr(case, "err"))) {
                    failures += 1;
                    if (failures <= 40) std.debug.print("case {d} {s} {s}\n  expected {s}\n  actual   {s}\n", .{ index, refStr(case, "s"), clip(refStr(case, "in")), if (expect_ok) clip(refStr(case, "snap")) else clip(refStr(case, "err")), clip(message) });
                }
            },
        }
    }
    std.debug.print("PIARGS replay: cases={d} valid={d} invalid={d} unsupported={d} failures={d}\n", .{ loaded.cases().len, valid_seen, invalid_seen, unsupported_seen, failures });
    try testing.expectEqual(@as(usize, 0), failures);
    const counts = loaded.parsed.value.object.get("counts").?;
    try testing.expectEqual(@as(usize, @intCast(counts.object.get("total").?.integer)), loaded.cases().len);
    // Pin the corpus itself: an emptied or regenerated fixture must fail here, not pass vacuously.
    try testing.expectEqual(pinned_cases, loaded.cases().len);
    try testing.expectEqual(pinned_valid, valid_seen);
    try testing.expectEqual(pinned_invalid, invalid_seen);
    try testing.expectEqual(pinned_unsupported, unsupported_seen);
    try testing.expectEqual(@as(usize, 0), @as(usize, @intCast(counts.object.get("thrown").?.integer)));
}

const oom_schemas = [_][]const u8{
    "plugin-web_fetch",         "plugin-hn",            "plugin-todo_write",   "synthetic-k1-scalars",  "synthetic-k2-unions",
    "synthetic-k3-arrays",      "synthetic-k4-objects", "plain-hand-coercion", "synthetic-root-string", "plain-synthetic-root-union",
    "plain-hand-nested-strict",
};
const oom_categories = [_][]const u8{ "valid", "all-props-wrong", "missing-required", "extra-props", "grapheme", "key-order", "str-lexeme" };

fn oomRun(owned: Allocator, tool: []const u8, schema: Value, typebox: bool, args: Value) Error!void {
    _ = try run(owned, tool, schema, typebox, .base, args);
}

test "PIARGS allocation failure sweep on representative cases" {
    const alloc = testing.allocator;
    var loaded = try Loaded.init(alloc);
    defer loaded.deinit();
    var swept: usize = 0;
    for (oom_schemas) |schema_id| {
        const schema = loaded.schemas.get(schema_id).?;
        for (oom_categories) |category| {
            for (loaded.cases()) |case| {
                if (!std.mem.eql(u8, refStr(case, "s"), schema_id) or !std.mem.eql(u8, refStr(case, "c"), category)) continue;
                var input = try std.json.parseFromSlice(Value, alloc, refStr(case, "in"), .{ .parse_numbers = false, .duplicate_field_behavior = .use_last });
                defer input.deinit();
                // Per-allocation injection: every internal allocation (not just arena chunk growth) fails once.
                var fail_index: usize = 0;
                while (true) : (fail_index += 1) {
                    var arena = std.heap.ArenaAllocator.init(alloc);
                    defer arena.deinit();
                    var failing = testing.FailingAllocator.init(arena.allocator(), .{ .fail_index = fail_index });
                    if (oomRun(failing.allocator(), schema.tool, schema.params.value, schema.typebox, input.value)) |_| {
                        break;
                    } else |err| try testing.expect(err == error.OutOfMemory);
                }
                // The public entry owns its arena: no leak under backing-allocator failure at any point.
                try oomPublic(alloc, schema.tool, schema.params.value, schema.typebox, input.value);
                swept += 1;
                break;
            }
        }
    }
    try testing.expect(swept >= 30);
}

/// The public entry owns an arena over the caller allocator. Arena chunk growth depends on
/// addresses, so allocation counts are not stable enough for checkAllAllocationFailures; instead
/// sweep the failing index until success and require OutOfMemory-or-success with zero leaked bytes.
fn oomPublic(alloc: Allocator, tool: []const u8, schema: Value, typebox: bool, args: Value) !void {
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = testing.FailingAllocator.init(alloc, .{ .fail_index = fail_index });
        if (prepare(failing.allocator(), tool, schema, typebox, args)) |ok_value| {
            var prepared = ok_value;
            prepared.deinit();
            try testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
            return;
        } else |err| {
            try testing.expect(err == error.OutOfMemory);
            try testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        }
    }
}

fn parseNumbers(alloc: Allocator, text: []const u8) !std.json.Parsed(Value) {
    return std.json.parseFromSlice(Value, alloc, text, .{ .parse_numbers = false, .duplicate_field_behavior = .use_last });
}

test "PIARGS Prepared owns its result after the caller frees inputs" {
    const alloc = testing.allocator;
    var schema = try parseNumbers(alloc, "{\"type\":\"object\",\"properties\":{\"a\":{\"type\":\"number\"},\"b\":{\"type\":\"string\"}},\"required\":[\"a\"]}");
    var input = try parseNumbers(alloc, "{\"a\":\"5\",\"b\":7}");
    var prepared = try prepare(alloc, "t", schema.value, true, input.value);
    defer prepared.deinit();
    schema.deinit();
    input.deinit();
    var snap: JsonOutput = .{ .alloc = alloc };
    defer snap.bytes.deinit(alloc);
    try snapshotInto(&snap, prepared.outcome.valid);
    try testing.expectEqualStrings("{\"a\":#4014000000000000,\"b\":\"7\"}", snap.bytes.items);
}

fn nestedArrays(alloc: Allocator, depth: usize) ![]u8 {
    const text = try alloc.alloc(u8, depth * 2);
    @memset(text[0..depth], '[');
    @memset(text[depth..], ']');
    return text;
}

test "PIARGS input limits and malformed values are explicit errors" {
    const alloc = testing.allocator;
    var schema = try parseNumbers(alloc, "{\"type\":\"object\"}");
    defer schema.deinit();
    // Depth 32 passes, 33 is rejected (root counts).
    const deep_ok = try nestedArrays(alloc, 32);
    defer alloc.free(deep_ok);
    const deep_bad = try nestedArrays(alloc, 33);
    defer alloc.free(deep_bad);
    var ok_input = try parseNumbers(alloc, deep_ok);
    defer ok_input.deinit();
    var p = try prepare(alloc, "t", schema.value, false, ok_input.value);
    p.deinit();
    var bad_input = try std.json.parseFromSlice(Value, alloc, deep_bad, .{ .parse_numbers = false, .duplicate_field_behavior = .use_last });
    defer bad_input.deinit();
    try testing.expectError(error.InputLimit, prepare(alloc, "t", schema.value, false, bad_input.value));
    // NaN and invalid number lexemes.
    try testing.expectError(error.InvalidValue, prepare(alloc, "t", schema.value, false, .{ .float = std.math.nan(f64) }));
    try testing.expectError(error.InvalidValue, prepare(alloc, "t", schema.value, false, .{ .number_string = "01" }));
    // Invalid UTF-8.
    try testing.expectError(error.InvalidValue, prepare(alloc, "t", schema.value, false, .{ .string = "\xff" }));
    // Unsupported keyword and malformed schema are never ignored.
    var pat = try parseNumbers(alloc, "{\"type\":\"string\",\"pattern\":\"^a\"}");
    defer pat.deinit();
    try testing.expectError(error.UnsupportedSchema, prepare(alloc, "t", pat.value, false, .{ .string = "a" }));
    var bad_kw = try parseNumbers(alloc, "{\"minimum\":\"x\"}");
    defer bad_kw.deinit();
    try testing.expectError(error.UnsupportedSchema, prepare(alloc, "t", bad_kw.value, false, .null));
    // 65536 values accepted, 65537 rejected.
    var open = try parseNumbers(alloc, "{}");
    defer open.deinit();
    var many: std.json.Array = .init(alloc);
    defer many.deinit();
    try many.appendNTimes(.null, 65_535);
    var all_ok = try prepare(alloc, "t", open.value, false, .{ .array = many });
    all_ok.deinit();
    try many.append(.null);
    try testing.expectError(error.InputLimit, prepare(alloc, "t", open.value, false, .{ .array = many }));
}

test "PIARGS radix literals above 128 bits are explicit UnsupportedValue" {
    const alloc = testing.allocator;
    var schema = try parseNumbers(alloc, "{\"type\":\"number\"}");
    defer schema.deinit();
    const big = try alloc.alloc(u8, 35);
    defer alloc.free(big);
    @memset(big, 'f');
    big[0] = '0';
    big[1] = 'x';
    try testing.expectError(error.UnsupportedValue, prepare(alloc, "t", schema.value, false, .{ .string = big }));
}
