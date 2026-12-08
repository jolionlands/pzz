//! Port of Pi 1.4.0 `pi-ai/dist/api/constrained-sampling.js`: the JSON-schema half of
//! constrained sampling.
//!
//! Pi 1.4.0 gives its built-in `read`, `bash`, `powershell`, `edit` and `write` tools
//! `constrainedSampling: { type: "json_schema", strict: "prefer" }`
//! (`pi-coding-agent/dist/core/tools/{read,bash,edit,write}.js`; `powershell.js` builds its
//! definition through `bash.js`'s `createShellToolDefinition`). A provider whose model
//! compat says it takes strict tool schemas then gets two request changes instead of one:
//!
//! * the tool's parameters are rewritten to the strict subset (`makeStrictJsonSchema`:
//!   every property required, `additionalProperties: false`, an optional property wrapped
//!   as `{ anyOf: [<property>, { type: "null" }] }`), and
//! * the dialect's strict flag is set — `strict: true` for the OpenAI chat and Responses
//!   shapes, `strict: true` on the Anthropic tool, `toolSpec.strict` for Bedrock, and
//!   `functionCallingConfig.mode: "VALIDATED"` for Gemini 3 and later.
//!
//! `strict: "prefer"` means "use it when the schema converts and the provider supports it";
//! the conversion is all-or-nothing, so a schema with a keyword the strict subset cannot
//! express falls back to the plain JSON schema rather than failing the request.
//!
//! Not modelled, because nothing in pz and none of Pi's own built-in tools declare them:
//! `constrainedSampling: { type: "grammar", … }` (the OpenAI Lark/regex custom tools) and
//! `strict: "require"` (the variant that turns an unconvertible schema into a request
//! error). `pi-messages` does not read `constrainedSampling` at all.
//!
//! Source line references: `constrained-sampling.js:1-33` (the keyword table),
//! `:35-124` (`makeJsonSchemaNodeStrict`, `makeStrictJsonSchema`), `:126-135`
//! (`getJsonSchemaToolParameters`), `:174-195` (`resolveJsonSchemaStrictSampling`),
//! `anthropic-messages.js:1266-1296` (the Anthropic keyword predicate).
const std = @import("std");
const pj = @import("../pi_stream_json.zig");

const Allocator = std.mem.Allocator;

/// pi-ai `Tool.constrainedSampling`, as much of it as pz declares. Pi writes the literal
/// `{ type: "json_schema", strict: "prefer" }` on its five shell/file builtins; every
/// other tool (its own `grep`/`find`/`ls`, MCP tools, extension tools) carries `undefined`,
/// which is `.none` here.
pub const Sampling = enum {
    none,
    json_schema_prefer,

    /// pi-ai `JSON.stringify(constrainedSampling)`, for the tool list a Pi request declares.
    pub fn jsonText(self: Sampling) ?[]const u8 {
        return switch (self) {
            .none => null,
            .json_schema_prefer => "{\"type\":\"json_schema\",\"strict\":\"prefer\"}",
        };
    }
};

/// Why a schema cannot be made strict. `unsupported` is Pi's
/// `UnsupportedStrictJsonSchemaError`; `invalid` is a schema pz cannot parse, which a
/// `"prefer"` tool treats the same way (the plain schema is sent instead).
pub const Error = error{ OutOfMemory, Unsupported, InvalidSchema };

/// `UNSUPPORTED_STRICT_SCHEMA_KEYS` (`constrained-sampling.js:3-21`): keywords the strict
/// subset does not accept anywhere in the tree.
const unsupported_keys = [_][]const u8{
    "$ref",
    "$defs",
    "definitions",
    "allOf",
    "oneOf",
    "patternProperties",
    "dependentSchemas",
    "dependencies",
    "unevaluatedProperties",
    "propertyNames",
    "contains",
    "prefixItems",
    "not",
    "if",
    "then",
    "else",
};

/// A provider's extra rejection rule: `isUnsupportedKeyword(key, value)`. Anthropic has
/// one (`anthropicReject`); the OpenAI-shaped dialects pass null.
pub const Reject = *const fn (key: []const u8, value: pj.Value) bool;

/// What the writer sends for one tool: pi-ai's
/// `{ strict: resolveJsonSchemaStrictSampling(...), parameters: getJsonSchemaToolParameters(tool, strict) }`.
pub const Resolved = struct {
    /// pi-ai `strict === true`: the tool's schema was converted and the dialect supports it.
    /// Every other outcome (`undefined`) is `false` here, which is what each writer's
    /// `strict ?? false` / "only when true" rule needs.
    strict: bool = false,
    /// The `parameters` the request carries: the tool's own schema, or the strict rewrite.
    parameters: []const u8,
};

/// `resolveJsonSchemaStrictSampling` followed by `getJsonSchemaToolParameters`.
///
/// `supports` is the dialect's own gate — pi's `compat.supportsStrictMode` (OpenAI chat and
/// Responses, Bedrock), `compat.supportsStrictTools` (Anthropic), `supportsGoogleStrictToolSampling`
/// (Gemini), or the unconditional `true` of `mistral-conversations`. `reject` is the
/// dialect's extra keyword rule, or null.
///
/// Only allocation can fail: `strict: "prefer"` turns every schema failure into "send the
/// plain schema", which is what Pi does, so no writer has to carry those errors.
pub fn parameters(
    a: Allocator,
    sampling: Sampling,
    schema: []const u8,
    supports: bool,
    reject: ?Reject,
) error{OutOfMemory}!Resolved {
    if (sampling == .none or !supports) return .{ .parameters = schema };
    const strict_text = makeStrict(a, schema, reject) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // `strict: "prefer"`: an unconvertible schema keeps the plain one.
        error.Unsupported, error.InvalidSchema => return .{ .parameters = schema },
    };
    return .{ .strict = true, .parameters = strict_text };
}

/// `makeStrictJsonSchema` (`constrained-sampling.js:104-114`): a copy of `schema` in the
/// strict subset, or `Error.Unsupported` when the schema cannot be expressed in it.
pub fn makeStrict(a: Allocator, schema: []const u8, reject: ?Reject) Error![]const u8 {
    var parsed = pj.parseStrict(a, schema, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidSchema,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return error.Unsupported;
    try node(a, &parsed.value, reject);
    if (!isObjectType(parsed.value)) return error.Unsupported;
    return pj.stringify(a, parsed.value, .{}) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidSchema,
    };
}

/// `makeJsonSchemaNodeStrict` (`constrained-sampling.js:35-102`). The node is rewritten in
/// place; the strict subset only ever grows a node (an `anyOf` wrapper, `required`,
/// `additionalProperties`), so every string stays in the parsed arena.
fn node(a: Allocator, value: *pj.Value, reject: ?Reject) Error!void {
    if (value.* != .object) return error.Unsupported; // boolean schemas are unsupported
    const object = &value.object;

    for (unsupported_keys) |key| {
        if (object.get(key) != null) return error.Unsupported;
    }
    if (reject) |isUnsupported| {
        var it = object.properties.iterator();
        while (it.next()) |entry| {
            if (isUnsupported(entry.key_ptr.*, entry.value_ptr.*)) return error.Unsupported;
        }
    }

    if (object.properties.getPtr("anyOf")) |any| {
        if (any.* != .array or any.array.len == 0) return error.Unsupported;
        // `Value.array` is const, and a variant may grow (`required`, `additionalProperties`),
        // so the rewritten variants are a fresh slice written back into the node.
        const variants = try a.dupe(pj.Value, any.array);
        for (variants) |*variant| {
            if (isStructured(variant.*)) return error.Unsupported;
            try node(a, variant, reject);
        }
        any.* = .{ .array = variants };
    }
    if (object.properties.getPtr("items")) |items| {
        if (items.* == .array) return error.Unsupported; // tuple schemas are unsupported
        try node(a, items, reject);
    }

    const is_object = isObjectType(value.*);
    if (object.get("properties") != null and !is_object) return error.Unsupported;
    if (!is_object) return;

    if (object.get("additionalProperties")) |additional| {
        if (additional != .bool or additional.bool) return error.Unsupported;
    }
    const properties = object.properties.getPtr("properties") orelse return error.Unsupported;
    if (properties.* != .object) return error.Unsupported;

    // `required` may be absent; when it is there it must be a list of strings.
    var required_keys: std.ArrayList([]const u8) = .empty;
    if (object.get("required")) |required| {
        if (required != .array) return error.Unsupported;
        for (required.array) |key| {
            if (key != .string) return error.Unsupported;
            try required_keys.append(a, key.string);
        }
    }

    const names = properties.object.properties.keys();
    for (required_keys.items) |key| {
        if (!contains(names, key)) return error.Unsupported;
    }

    for (properties.object.properties.keys(), properties.object.properties.values()) |key, *property| {
        try node(a, property, reject);
        if (!contains(required_keys.items, key) and !allowsNull(property.*)) {
            property.* = try nullUnion(a, property.*);
        }
    }

    // `schema.required = propertyNames; schema.additionalProperties = false;` — in that
    // order, and in place: assigning a key that is already there keeps its position.
    const all = try a.alloc(pj.Value, names.len);
    for (names, all) |name, *slot| slot.* = .{ .string = name };
    try object.properties.put(a, "required", .{ .array = all });
    try object.properties.put(a, "additionalProperties", .{ .bool = false });
}

fn contains(list: []const []const u8, key: []const u8) bool {
    for (list) |item| if (std.mem.eql(u8, item, key)) return true;
    return false;
}

fn isObjectType(value: pj.Value) bool {
    if (value != .object) return false;
    const ty = value.object.get("type") orelse return false;
    return ty == .string and std.mem.eql(u8, ty.string, "object");
}

/// `isStructuredSchema` (`constrained-sampling.js:24-32`): an object or array, or a node
/// declaring `properties`/`items`. An `anyOf` variant that is one of these is refused.
fn isStructured(value: pj.Value) bool {
    if (value != .object) return false;
    if (value.object.get("type")) |ty| {
        switch (ty) {
            .string => |text| if (std.mem.eql(u8, text, "object") or std.mem.eql(u8, text, "array")) return true,
            .array => |items| for (items) |item| {
                if (item == .string and (std.mem.eql(u8, item.string, "object") or std.mem.eql(u8, item.string, "array"))) return true;
            },
            else => {},
        }
    }
    return value.object.get("properties") != null or value.object.get("items") != null;
}

/// `schemaAllowsNull` (`constrained-sampling.js:33-46`).
fn allowsNull(value: pj.Value) bool {
    if (value != .object) return false;
    if (value.object.get("type")) |ty| {
        switch (ty) {
            .string => |text| if (std.mem.eql(u8, text, "null")) return true,
            .array => |items| for (items) |item| {
                if (item == .string and std.mem.eql(u8, item.string, "null")) return true;
            },
            else => {},
        }
    }
    if (value.object.get("const")) |constant| {
        if (constant == .null) return true;
    }
    if (value.object.get("enum")) |enumeration| {
        if (enumeration == .array) for (enumeration.array) |item| {
            if (item == .null) return true;
        };
    }
    if (value.object.get("anyOf")) |any| {
        if (any == .array) for (any.array) |variant| {
            if (allowsNull(variant)) return true;
        };
    }
    return false;
}

/// `properties[key] = { anyOf: [property, { type: "null" }] }`.
fn nullUnion(a: Allocator, property: pj.Value) Error!pj.Value {
    const variants = try a.alloc(pj.Value, 2);
    variants[0] = property;
    variants[1] = try objectWithTypeNull(a);
    var wrapper: pj.Object = .{};
    try wrapper.properties.put(a, "anyOf", .{ .array = variants });
    return .{ .object = wrapper };
}

fn objectWithTypeNull(a: Allocator) Error!pj.Value {
    var object: pj.Object = .{};
    try object.properties.put(a, "type", .{ .string = "null" });
    return .{ .object = object };
}

// ── Anthropic's extra rule ─────────────────────────────────────────────

/// `ANTHROPIC_STRICT_UNSUPPORTED_KEYWORDS` (`anthropic-messages.js:1266-1278`).
const anthropic_unsupported = [_][]const u8{
    "minimum",
    "maximum",
    "exclusiveMinimum",
    "exclusiveMaximum",
    "multipleOf",
    "maxItems",
    "uniqueItems",
    "minContains",
    "maxContains",
    "minProperties",
    "maxProperties",
};

/// `ANTHROPIC_STRICT_STRING_FORMATS` (`anthropic-messages.js:1279-1289`).
const anthropic_formats = [_][]const u8{
    "date-time",
    "time",
    "date",
    "duration",
    "email",
    "hostname",
    "uri",
    "ipv4",
    "ipv6",
    "uuid",
};

/// `isAnthropicStrictUnsupportedKeyword` (`anthropic-messages.js:1290-1296`): Anthropic's
/// strict tool use rejects these with a 400 for the whole request, so a `"prefer"` tool
/// that carries one keeps the plain schema.
pub fn anthropicReject(key: []const u8, value: pj.Value) bool {
    for (anthropic_unsupported) |name| {
        if (std.mem.eql(u8, name, key)) return true;
    }
    if (std.mem.eql(u8, key, "minItems")) {
        // `value !== 0 && value !== 1`.
        return switch (value) {
            .number => |n| n != 0 and n != 1,
            else => true,
        };
    }
    if (std.mem.eql(u8, key, "format")) {
        if (value != .string) return true;
        for (anthropic_formats) |name| {
            if (std.mem.eql(u8, name, value.string)) return false;
        }
        return true;
    }
    return false;
}

