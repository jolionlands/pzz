//! The Pi 0.85.1 built-in tool surface for runs with a selected Pi profile: which tools
//! are active, and the definitions they publish (`pi_defs.zig`).
//!
//! Selection is the rule of `dist/core/sdk.js` `createAgentSession` and `agent-session.js`
//! `_refreshToolRegistry`:
//!
//! * the registry is the eight builtin definitions (`read, bash, powershell, edit, write,
//!   grep, find, ls`) followed by the tools extensions register, minus `--exclude-tools`,
//!   and, when `--tools` or `--no-tools` is given, minus everything outside that allow-list;
//! * the seed of the active set is `--tools`, else nothing for `--no-tools` or
//!   `--no-builtin-tools`, else the profile's `defaultTools`, else `read, bash, edit, write`;
//! * every extension tool is active as well unless an allow-list is in force, in which case
//!   the allow-listed registry tools are added in registry order;
//! * the active list keeps the first occurrence of each name and drops names the registry
//!   does not hold. Pi ignores those silently; `Active.ignored` names them for the report.
const std = @import("std");
const jstext = @import("../jstext.zig");
const prompt = @import("../pi_prompt.zig");
const tools = @import("../tools.zig");

pub const defs = @import("pi_defs.zig");

const Allocator = std.mem.Allocator;

pub const Selection = struct {
    /// `--tools`: an ordered allow-list.
    tools: ?[]const []const u8 = null,
    /// `--no-tools`.
    no_tools: bool = false,
    /// `--no-builtin-tools`.
    no_builtin_tools: bool = false,
    /// `--exclude-tools`.
    exclude: []const []const u8 = &.{},
    /// The profile's `defaultTools`.
    default_tools: ?[]const []const u8 = null,
};

pub const Active = struct {
    arena: std.heap.ArenaAllocator,
    /// Active tool names in Pi's order.
    names: []const []const u8,
    /// Names from `--tools` or `defaultTools` that are not active: unknown to the registry,
    /// or excluded.
    ignored: []const []const u8,

    pub fn deinit(self: *Active) void {
        self.arena.deinit();
    }
};

fn contains(list: []const []const u8, name: []const u8) bool {
    for (list) |item| if (std.mem.eql(u8, item, name)) return true;
    return false;
}

/// `toolPatternRegExp` (`core/mcp-servers.js:11-18`) without a regular expression: `*` matches any
/// run of characters, everything else matches itself, and the whole name has to match.
pub fn globMatch(pattern: []const u8, name: []const u8) bool {
    var p: usize = 0;
    var n: usize = 0;
    var star: ?usize = null;
    var mark: usize = 0;
    while (n < name.len) {
        if (p < pattern.len and pattern[p] == '*') {
            star = p;
            p += 1;
            mark = n;
            continue;
        }
        if (p < pattern.len and pattern[p] == name[n]) {
            p += 1;
            n += 1;
            continue;
        }
        const back = star orelse return false;
        p = back + 1;
        mark += 1;
        n = mark;
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

/// `createToolNameMatcher` (`core/mcp-servers.js:20-25`): an entry is an exact name, or a pattern
/// holding a `*`. `--tools`, `--exclude-tools` and `toolExposure` all match this way.
pub fn nameMatches(entries: []const []const u8, name: []const u8) bool {
    for (entries) |entry| {
        if (std.mem.indexOfScalar(u8, entry, '*') != null) {
            if (globMatch(entry, name)) return true;
        } else if (std.mem.eql(u8, entry, name)) return true;
    }
    return false;
}

const default_names = [_][]const u8{ "read", "bash", "edit", "write" };

/// Pi's active tools. `extension` holds the tools the loaded extensions register, in
/// registration order. Strings in the result are borrowed from the arguments.
pub fn resolveActive(backing: Allocator, sel: Selection, extension: []const []const u8) Allocator.Error!Active {
    var arena = std.heap.ArenaAllocator.init(backing);
    errdefer arena.deinit();
    const a = arena.allocator();

    const empty: []const []const u8 = &.{};
    const allowed: ?[]const []const u8 = sel.tools orelse (if (sel.no_tools) empty else null);
    const seed: []const []const u8 = sel.tools orelse
        if (sel.no_tools or sel.no_builtin_tools) empty else (sel.default_tools orelse &default_names);

    var registry: std.ArrayList([]const u8) = .empty;
    for (defs.all) |def| {
        if (isAllowed(allowed, sel.exclude, def.name)) try registry.append(a, def.name);
    }
    for (extension) |name| {
        if (isAllowed(allowed, sel.exclude, name)) try registry.append(a, name);
    }

    var next: std.ArrayList([]const u8) = .empty;
    for (seed) |name| {
        if (isAllowed(allowed, sel.exclude, name)) try next.append(a, name);
    }
    if (allowed) |list| {
        for (registry.items) |name| {
            if (contains(list, name)) try next.append(a, name);
        }
    } else {
        for (extension) |name| {
            if (isAllowed(allowed, sel.exclude, name)) try next.append(a, name);
        }
    }

    var names: std.ArrayList([]const u8) = .empty;
    for (next.items) |name| {
        if (contains(names.items, name) or !contains(registry.items, name)) continue;
        try names.append(a, name);
    }

    var ignored: std.ArrayList([]const u8) = .empty;
    const requested: []const []const u8 = sel.tools orelse (if (sel.no_tools or sel.no_builtin_tools) empty else (sel.default_tools orelse empty));
    for (requested) |name| {
        if (!contains(names.items, name) and !contains(ignored.items, name)) try ignored.append(a, name);
    }

    const name_slice = try names.toOwnedSlice(a);
    const ignored_slice = try ignored.toOwnedSlice(a);
    return .{ .arena = arena, .names = name_slice, .ignored = ignored_slice };
}

fn isAllowed(allowed: ?[]const []const u8, exclude: []const []const u8, name: []const u8) bool {
    if (allowed) |list| {
        if (!contains(list, name)) return false;
    }
    return !contains(exclude, name);
}

/// The definition Pi publishes for a builtin that pz can run (`read`, `bash`, `edit`,
/// `write`); null for any other name.
pub fn definition(name: []const u8) ?*const defs.Def {
    for (&defs.all) |*def| {
        if (def.supported and std.mem.eql(u8, def.name, name)) return def;
    }
    return null;
}

/// Pi's `wrapToolDefinition` (`dist/core/tools/tool-definition-wrapper.js`): the published
/// shape of a builtin is the `Def`'s description, its parameter schema and — since 1.4.0 —
/// its `outputSchema`, which is where the shape of the tool's `structuredContent` lives.
/// `pi_args` says the model's arguments have Pi's shape. A `Def` without an `outputSchema`
/// publishes none: the field stays null and is not an empty schema.
pub fn publishDefinition(spec: *tools.Tool, def: *const defs.Def) void {
    spec.desc = def.description;
    spec.schema_json = def.parameters;
    spec.output_schema_json = def.output_schema_json;
    spec.constrained_sampling = def.constrained_sampling;
    spec.pi_args = true;
}

/// The first active tool that is a Pi builtin pz has no exact executor for (`grep`, `find`,
/// `ls`, `powershell`). Their arguments do not map onto pz's tools, so a run that asks for
/// them is refused instead of being given something else.
pub fn firstUnsupported(names: []const []const u8) ?[]const u8 {
    for (names) |name| {
        for (defs.all) |def| {
            if (!def.supported and std.mem.eql(u8, def.name, name)) return name;
        }
    }
    return null;
}

/// `value.split(",").map(s => s.trim()).filter(name => name.length > 0)`. The slices borrow
/// from `csv`; the outer slice is owned by the caller.
pub fn splitNames(alloc: Allocator, csv: []const u8) Allocator.Error![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(alloc);
    var it = std.mem.splitScalar(u8, csv, ',');
    while (it.next()) |part| {
        const name = jstext.trim(part);
        if (name.len > 0) try out.append(alloc, name);
    }
    return out.toOwnedSlice(alloc);
}

/// The builtin definitions as the system prompt assembly sees them: snippet and guidelines.
pub fn promptDefs() [defs.all.len]prompt.ToolDef {
    var out: [defs.all.len]prompt.ToolDef = undefined;
    for (&out, defs.all) |*slot, def| {
        slot.* = .{ .name = def.name, .prompt_snippet = def.snippet, .prompt_guidelines = def.guidelines };
    }
    return out;
}
