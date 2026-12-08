//! CM-6: the host half of the codemode globals — the discovery globals
//! `searchTools`, `describeTool` and `describeNamespace`, plus the global-name rules Pi checks
//! before a VM starts.
//!
//! Pi source: `.pi-ref/1.4.0/pi-coding-agent/dist/extensions/codemode/execute.js`
//! (`createDiscoveryGlobals` :592-658, `isNamespaceName` :580-589, the globals list :512-515) and
//! `.pi-ref/1.4.0/pi-codemode/dist/runtime/execution.js` (`IDENTIFIER` :27, `RESERVED_GLOBALS`
//! :28-38, `checkGlobals` :98-116). Plan: `docs/ux/2026-11-03-codemode-plan.md` §1.3, §1.4 and
//! package CM-6.
//!
//! The three discovery globals are ordinary globals as far as the prelude is concerned: it creates
//! them from `globalsJson` (`prelude:252-268`), and a call arrives at the host as
//! `bridge("global", id, name, argsJson)` where `argsJson` is the **array** of the call's arguments
//! (`spread: true` for all three, `execute.js:598,624,637`). The host answers through the same
//! `settle` path a tool call uses, so a script's `await searchTools("…")` reads like any other
//! awaited call.
//!
//! **`searchTools` reuses P-48's ranker** (`src/core/tools/tool_search.zig`): `createDocument` and
//! `rank` are Pi's own `createToolSearchDocument` and `Bm25Ranker`, already proven against Pi's
//! oracle by `test/p48_tool_search.zig`. A second ranker would be a second set of tokenisation and
//! tie-breaking bugs, so this file only assembles the documents and the result shape.
//!
//! What is *not* here: the prelude's own `text`/`image`/`console`/`store` (they never reach the
//! host, `prelude:270-453`), the tool-call half of the bridge (CM-5's `bridge.zig`), and the
//! executor's result text (CM-7).

const std = @import("std");
const catalogue_mod = @import("../tools/codemode_catalogue.zig");
const tool_search = @import("../tools/tool_search.zig");
const decl = @import("decl.zig");

const Catalogue = catalogue_mod.Catalogue;

/// One global a run offers. Pi's `SandboxGlobal` (`execution.js:383-397`), reduced to what crosses
/// into the VM: the name and whether the call's arguments are spread.
pub const Definition = struct {
    /// `name`, or `namespace.member`.
    name: []const u8,
    /// Pi's `spread`: the handler receives the arguments as an array instead of the first one.
    spread: bool = false,
};

/// `DEFAULT_TOOL_SEARCH_LIMIT` (`tool-search/tool.js:11`): `searchTools`' own default, which is
/// also `tool_search`'s.
pub const default_limit: usize = tool_search.default_limit;

/// The globals Pi registers for a codemode run (`execute.js:512-515`): the three discovery helpers.
/// `models.*` is not in this list — pz has no model registry in a script (plan finding F8 / D-5b).
pub const discovery = [_]Definition{
    .{ .name = "searchTools", .spread = true },
    .{ .name = "describeTool", .spread = true },
    .{ .name = "describeNamespace", .spread = true },
};

/// `IDENTIFIER` (`execution.js:27`).
const identifier_start = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz_$";
const identifier_rest = identifier_start ++ "0123456789";

/// `RESERVED_GLOBALS` (`execution.js:28-38`), in Pi's order: the globals the prelude defines itself,
/// plus `globalThis`.
pub const RESERVED_GLOBALS = [_][]const u8{
    "tools",
    "ALL_TOOLS",
    "console",
    "text",
    "image",
    "exit",
    "globalThis",
    "store",
    "load",
};

/// Why Pi refuses a global (`execution.js:98-116`). Pi throws an `Error` with the message
/// `describe` renders; a host checks the definitions before it starts a VM, so a bad table never
/// reaches a script.
pub const Problem = union(enum) {
    /// More than two dot-separated parts, a part that is not an identifier, or a reserved head.
    invalid_name: []const u8,
    /// The same name twice.
    already_registered: []const u8,
    /// A plain global whose name is also a namespace (`x` and `x.y`).
    namespace_conflict: []const u8,
};

/// `checkGlobals` (`execution.js:98-116`): the first problem, or null when every name is legal. The
/// check runs in registration order, so the first bad row is the one reported — as Pi's loop does.
pub fn check(definitions: []const Definition) ?Problem {
    for (definitions, 0..) |definition, index| {
        if (invalidName(definition.name)) return .{ .invalid_name = definition.name };
        for (definitions[0..index]) |earlier| {
            if (std.mem.eql(u8, earlier.name, definition.name)) {
                return .{ .already_registered = definition.name };
            }
        }
    }
    // Pi's second loop: a namespace (the head of a `x.y` name) that is also a plain global.
    for (definitions) |definition| {
        const head = namespaceHead(definition.name) orelse continue;
        for (definitions) |other| {
            if (std.mem.eql(u8, other.name, head)) return .{ .namespace_conflict = head };
        }
    }
    return null;
}

/// The message Pi's `Error` carries for a problem, byte for byte.
pub fn describe(a: std.mem.Allocator, problem: Problem) ![]u8 {
    return switch (problem) {
        .invalid_name => |name| std.fmt.allocPrint(a, "Invalid global name \"{s}\"", .{name}),
        .already_registered => |name| std.fmt.allocPrint(a, "Global \"{s}\" is already registered", .{name}),
        .namespace_conflict => |name| std.fmt.allocPrint(a, "Global \"{s}\" conflicts with the namespace \"{s}\"", .{ name, name }),
    };
}

/// `JSON.stringify(globals.map((global) => ({ name, spread: global.spread === true })))`
/// (`execution.js:164`): the document the prelude groups into globals and namespace objects.
pub fn toJson(a: std.mem.Allocator, definitions: []const Definition) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.append(a, '[');
    for (definitions, 0..) |definition, i| {
        if (i != 0) try out.append(a, ',');
        try out.appendSlice(a, "{\"name\":");
        try appendJsonString(a, &out, definition.name);
        try out.appendSlice(a, if (definition.spread) ",\"spread\":true}" else ",\"spread\":false}");
    }
    try out.append(a, ']');
    return out.toOwnedSlice(a);
}

/// `JSON.stringify(tools.map((global) => ({ name: global.name, spread: global.spread === true })))`
/// for the discovery globals, which is what a run's `Engine.Options.globals_json` carries.
pub fn discoveryJson(a: std.mem.Allocator) ![]u8 {
    return toJson(a, &discovery);
}

/// One answer to a `global` bridge call: JSON text for the value a script receives (null for
/// `undefined`), or the message a rejected promise carries. The text belongs to the allocator the
/// caller passed to `execute`.
pub const Reply = union(enum) {
    value: ?[]u8,
    err: []u8,
};

/// Pi's `createDiscoveryGlobals` (`execute.js:592-658`), over a catalogue.
pub const Discovery = struct {
    catalogue: *const Catalogue,

    pub fn init(catalogue: *const Catalogue) Discovery {
        return .{ .catalogue = catalogue };
    }

    /// Whether `name` is a discovery global.
    pub fn known(name: []const u8) bool {
        for (discovery) |definition| {
            if (std.mem.eql(u8, definition.name, name)) return true;
        }
        return false;
    }

    /// Runs one `bridge("global", id, name, argsJson)` request. `args_json` is the JSON array the
    /// prelude serialised for a spread global (`[query, options]`, or `["name"]`); a null argument
    /// list is an empty one, which is what a host-side caller may pass for a no-argument call.
    pub fn execute(
        self: *const Discovery,
        a: std.mem.Allocator,
        name: []const u8,
        args_json: ?[]const u8,
    ) !Reply {
        var parsed: ?std.json.Parsed(std.json.Value) = null;
        defer if (parsed) |*value| value.deinit();
        if (args_json) |text| {
            if (text.len != 0) {
                parsed = std.json.parseFromSlice(std.json.Value, a, text, .{}) catch {
                    return .{ .err = try std.fmt.allocPrint(a, "{s}() expects an argument array", .{name}) };
                };
            }
        }
        // A spread call always serialises an array (`prelude:194-208`); anything else is treated as
        // no arguments, the way `const [query] = []` would.
        const args: []const std.json.Value = if (parsed) |value|
            (if (value.value == .array) value.value.array.items else &.{})
        else
            &.{};

        if (std.mem.eql(u8, name, "searchTools")) return self.searchTools(a, args);
        if (std.mem.eql(u8, name, "describeTool")) return self.describeTool(a, args);
        if (std.mem.eql(u8, name, "describeNamespace")) return self.describeNamespace(a, args);
        return .{ .err = try std.fmt.allocPrint(a, "Unknown global \"{s}\"", .{name}) };
    }

    /// `searchTools([query, searchOptions])` (`execute.js:596-620`).
    fn searchTools(self: *const Discovery, a: std.mem.Allocator, args: []const std.json.Value) !Reply {
        if (args.len == 0 or args[0] != .string) {
            return .{ .err = try a.dupe(u8, "searchTools() expects a query string") };
        }
        const query = args[0].string;

        var limit: usize = default_limit;
        var namespace: ?[]const u8 = null;
        if (args.len > 1 and args[1] == .object) {
            if (args[1].object.get("limit")) |given| {
                limit = positiveInteger(given) orelse
                    return .{ .err = try a.dupe(u8, "searchTools() limit must be a positive integer") };
            }
            if (args[1].object.get("namespace")) |given| {
                switch (given) {
                    .null => {},
                    .string => |text| namespace = text,
                    else => return .{ .err = try a.dupe(u8, "searchTools() namespace must be a string") },
                }
            }
        }

        // The documents of the tools the namespace filter admits, in catalogue order. `namespace`
        // is falsy when it is absent or empty, exactly like Pi's `if (namespace && …)`.
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const scratch = arena.allocator();
        var documents: std.ArrayList(tool_search.Document) = .empty;
        for (self.catalogue.entries) |entry| {
            if (namespace) |wanted| {
                if (wanted.len != 0) {
                    const group = entry.namespace orelse continue;
                    if (!isNamespaceName(scratch, entry.namespace_info, group, wanted)) continue;
                }
            }
            try documents.append(scratch, try tool_search.createDocument(scratch, .{
                .name = entry.name,
                .description = entry.raw_description,
                .parameters = entry.parameters,
                .namespace = searchNamespace(entry),
            }));
        }
        const matches = try tool_search.rank(scratch, query, documents.items, limit, .{});

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(a);
        try out.append(a, '[');
        for (matches, 0..) |match, i| {
            const entry = self.catalogue.find(match.name) orelse continue;
            if (i != 0) try out.append(a, ',');
            try out.appendSlice(a, "{\"name\":");
            try appendJsonString(a, &out, entry.js_name);
            try out.appendSlice(a, ",\"description\":");
            try appendJsonString(a, &out, entry.description);
            try out.append(a, '}');
        }
        try out.append(a, ']');
        return .{ .value = try out.toOwnedSlice(a) };
    }

    /// `describeTool([name])` (`execute.js:622-630`): the sample, or undefined.
    fn describeTool(self: *const Discovery, a: std.mem.Allocator, args: []const std.json.Value) !Reply {
        if (args.len == 0 or args[0] != .string) {
            return .{ .err = try a.dupe(u8, "describeTool() expects a tool name") };
        }
        const name = args[0].string;
        // `candidate.name === name || toCodemodeIdentifier(candidate.name) === name`
        for (self.catalogue.entries) |entry| {
            if (std.mem.eql(u8, entry.name, name) or std.mem.eql(u8, entry.js_name, name)) {
                return .{ .value = try std.json.Stringify.valueAlloc(a, entry.description, .{}) };
            }
        }
        return .{ .value = null };
    }

    /// `describeNamespace([name])` (`execute.js:632-656`): `{name, description?, instructions?,
    /// tools}` for the matching namespace, or undefined.
    fn describeNamespace(self: *const Discovery, a: std.mem.Allocator, args: []const std.json.Value) !Reply {
        if (args.len == 0 or args[0] != .string) {
            return .{ .err = try a.dupe(u8, "describeNamespace() expects a namespace name") };
        }
        const name = args[0].string;

        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const scratch = arena.allocator();

        var group: ?[]const u8 = null;
        var info: ?catalogue_mod.NamespaceInfo = null;
        var tools: std.ArrayList([]const u8) = .empty;
        defer tools.deinit(a);
        for (self.catalogue.entries) |entry| {
            const candidate = entry.namespace orelse continue;
            if (!isNamespaceName(scratch, entry.namespace_info, candidate, name)) continue;
            if (group == null) {
                group = candidate;
                info = entry.namespace_info orelse self.catalogue.namespaceInfo(candidate);
            }
            try tools.append(a, entry.js_name);
        }
        const resolved = group orelse return .{ .value = null };

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(a);
        try out.appendSlice(a, "{\"name\":");
        try appendJsonString(a, &out, resolved);
        if (info) |meta| {
            if (meta.description) |description| {
                if (description.len != 0) {
                    try out.appendSlice(a, ",\"description\":");
                    try appendJsonString(a, &out, description);
                }
            }
            if (meta.instructions) |instructions| {
                if (instructions.len != 0) {
                    try out.appendSlice(a, ",\"instructions\":");
                    try appendJsonString(a, &out, instructions);
                }
            }
        }
        try out.appendSlice(a, ",\"tools\":");
        {
            const tools_json = try std.json.Stringify.valueAlloc(a, tools.items, .{});
            defer a.free(tools_json);
            try out.appendSlice(a, tools_json);
        }
        try out.append(a, '}');
        return .{ .value = try out.toOwnedSlice(a) };
    }
};

/// Appends `JSON.stringify(text)` and frees the temporary; `std.json.Stringify` allocates even for
/// a single string, and building a result object appends several.
fn appendJsonString(a: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    const json = try std.json.Stringify.valueAlloc(a, text, .{});
    defer a.free(json);
    try out.appendSlice(a, json);
}

/// `isNamespaceName(namespace, query)` (`execute.js:580-589`): the namespace's name or one of its
/// aliases, as written or as the same script identifier.
fn isNamespaceName(
    a: std.mem.Allocator,
    info: ?catalogue_mod.NamespaceInfo,
    group: []const u8,
    query: []const u8,
) bool {
    if (std.mem.eql(u8, group, query)) return true;
    if (info) |meta| {
        for (meta.aliases) |alias| {
            if (std.mem.eql(u8, alias, query)) return true;
        }
    }
    // `toCodemodeIdentifier(name) === toCodemodeIdentifier(query)`: `dev-radius` and `dev_radius`
    // are the same namespace.
    const query_id = decl.toCodemodeIdentifier(a, query) catch return false;
    if (sameIdentifier(a, group, query_id)) return true;
    if (info) |meta| {
        for (meta.aliases) |alias| {
            if (sameIdentifier(a, alias, query_id)) return true;
        }
    }
    return false;
}

fn sameIdentifier(a: std.mem.Allocator, name: []const u8, query_id: []const u8) bool {
    const id = decl.toCodemodeIdentifier(a, name) catch return false;
    return std.mem.eql(u8, id, query_id);
}

/// Pi's `toolNamespace` for the search document: the group with its description and instructions.
fn searchNamespace(entry: catalogue_mod.Entry) ?tool_search.Meta.Namespace {
    const group = entry.namespace orelse return null;
    const info = entry.namespace_info;
    return .{
        .name = group,
        .description = if (info) |meta| meta.description else null,
        .instructions = if (info) |meta| meta.instructions else null,
    };
}

/// `Number.isInteger(limit) && limit > 0` for a JSON number.
fn positiveInteger(value: std.json.Value) ?usize {
    switch (value) {
        .integer => |n| {
            if (n <= 0) return null;
            return std.math.cast(usize, n);
        },
        .float => |f| {
            if (!(f > 0) or @floor(f) != f) return null;
            // `Number.isInteger` accepts a limit larger than a slice can hold; Pi's `.slice(0, limit)`
            // then returns every match, so a huge limit is clamped rather than refused.
            if (f >= @as(f64, @floatFromInt(std.math.maxInt(usize)))) return std.math.maxInt(usize);
            return @intFromFloat(f);
        },
        .number_string => |text| {
            const f = std.fmt.parseFloat(f64, text) catch return null;
            return positiveInteger(.{ .float = f });
        },
        else => return null,
    }
}

/// The name rules of `checkGlobals`: at most two dot-separated identifier parts and a head that is
/// not a reserved global.
fn invalidName(name: []const u8) bool {
    var parts = std.mem.splitScalar(u8, name, '.');
    var count: usize = 0;
    var head: []const u8 = "";
    while (parts.next()) |part| {
        if (count == 0) head = part;
        count += 1;
        if (!isIdentifier(part)) return true;
    }
    if (count == 0 or count > 2) return true;
    return isReserved(head);
}

fn namespaceHead(name: []const u8) ?[]const u8 {
    const dot = std.mem.indexOfScalar(u8, name, '.') orelse return null;
    return name[0..dot];
}

fn isIdentifier(text: []const u8) bool {
    if (text.len == 0) return false;
    if (std.mem.indexOfScalar(u8, identifier_start, text[0]) == null) return false;
    for (text[1..]) |c| {
        if (std.mem.indexOfScalar(u8, identifier_rest, c) == null) return false;
    }
    return true;
}

fn isReserved(head: []const u8) bool {
    for (RESERVED_GLOBALS) |name| {
        if (std.mem.eql(u8, name, head)) return true;
    }
    return false;
}
