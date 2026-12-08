//! The catalogue of tools a codemode script can call (Pi's `getCodemodeCallableTools`,
//! `.pi-ref/1.4.0/pi-coding-agent/dist/extensions/codemode/tool.js:83-85`): every registered tool
//! except `codemode` itself, with the identifier a script names it by, the sample `ALL_TOOLS` and
//! `describeTool()` show, and the metadata a description and a search need.
//!
//! Plan: `docs/ux/2026-11-03-codemode-plan.md` §4.0 names this struct as the one type P-49's
//! description builder and CM-5's/CM-6's tool table share. The sample comes from CM-3's renderer
//! (`src/core/codemode/decl.zig`) and the declaration from P-49's `toCodemodeDeclaration`, so a tool
//! is shown to the model and to a script exactly as Pi shows it — one implementation, no second
//! rendering.
//!
//! Who reads it:
//!
//! * CM-5's bridge (`src/core/codemode/bridge.zig`) renders `toolsJson` from these entries, so the
//!   prelude binds one callable per entry and `ALL_TOOLS` lists them (`prelude:194-222`), and it
//!   reads `output_schema` for Pi's `toScriptValue` rule (`execute.js:417-425`);
//! * CM-6's `searchTools`/`describeTool`/`describeNamespace` rank and describe the same entries
//!   (`execute.js:592-658`).
//!
//! The catalogue owns its text: everything is allocated from its own arena and freed by `deinit`,
//! so a registry may be rebuilt while a script's catalogue is still in use.

const std = @import("std");
const tools = @import("../tools.zig");
const codemode = @import("codemode.zig");
const decl = @import("../codemode/decl.zig");
const mcp_tool = @import("mcp_tool.zig");
const pi_defs = @import("pi_defs.zig");

/// One namespace a codemode script can describe (`describeNamespace`): Pi's
/// `loadout.getNamespace(name)`, which for pz is an MCP server. The name is the published group
/// (`mcp__<server>`); the description and instructions come from the server's configuration and its
/// `initialize` reply (CM-6's host half; wired by CM-8).
pub const NamespaceInfo = struct {
    /// The group name, as `namespaceOf` derives it: `mcp__<server>`.
    name: []const u8,
    /// Pi's `namespace.description`.
    description: ?[]const u8 = null,
    /// Pi's `namespace.instructions`: the MCP server's `instructions` from its `initialize` reply.
    instructions: ?[]const u8 = null,
    /// Pi's `namespace.aliases`: other spellings `describeNamespace`/`searchTools` accept.
    aliases: []const []const u8 = &.{},
};

/// One callable tool, as a script and the description see it.
pub const Entry = struct {
    /// The registry's name, which is also Pi's `ToolDefinition.name`. May not be a JS identifier —
    /// an MCP tool is published as `mcp__<server>__<tool>`.
    name: []const u8,
    /// `toCodemodeIdentifier(name)`: the member of `tools` a script calls, and the name
    /// `ALL_TOOLS` lists (Pi's `jsName`).
    js_name: []const u8,
    /// `renderToolSample`: the tool's trimmed description followed by its TypeScript declaration.
    /// This is what `ALL_TOOLS` and `describeTool()` show (`execute.js:451-454`).
    description: []const u8,
    /// Pi's `ToolDefinition.description`, untransformed: `createToolSearchDocument` scores this,
    /// never the rendered sample (`tool-search/tool.js:84-88`).
    raw_description: []const u8,
    /// Pi's `ToolDefinition.parameters` as JSON text: the search document collects its property
    /// names and descriptions.
    parameters: []const u8,
    /// Pi's `outputSchema`, as JSON Schema text; null when the tool declares none. A call to a tool
    /// with one resolves to its `structuredContent` — also when the result reports an error
    /// (`execute.js:417-425`).
    output_schema: ?[]const u8 = null,
    /// Pi's `loadout.getNamespace(name)`: the group a namespaced tool belongs to. Only MCP tools
    /// have one in pz (`mcp__<server>`); null otherwise.
    namespace: ?[]const u8 = null,
    /// The namespace's own metadata, when the host supplied it. `searchTools` scores it and
    /// `describeNamespace` reports it.
    namespace_info: ?NamespaceInfo = null,
    /// Pi's `loadout.getPromptGuidelines(name)` for the built-in definitions.
    guidelines: []const []const u8 = &.{},
    /// Pi's `loadout.getExposure(name)`, the tool's own registry exposure. The `codemode`
    /// description lists a tool whose exposure is not `direct` and suppresses only a `deferred`
    /// one (`tool.js:223-232`, `createCodemodeDescription`), so the two callable-only exposures
    /// are not the same thing here.
    exposure: tools.Exposure = .direct,
};

/// What the host knows beyond the registry when it builds a catalogue.
pub const Options = struct {
    /// Pi's namespace registry (`loadout.getNamespace`), by group name. A group the list does not
    /// name still exists for `describeNamespace`/`searchTools` — its name is in the tool names —
    /// it just has no description or instructions, which is what Pi reports for a namespace without
    /// metadata (`execute.js:645-653`).
    namespaces: []const NamespaceInfo = &.{},
};

pub const Catalogue = struct {
    arena: std.heap.ArenaAllocator,
    entries: []Entry = &.{},
    /// The namespaces the options named, owned by the arena.
    namespaces: []NamespaceInfo = &.{},

    /// Builds the catalogue of a registry, in registry order. A tool named `codemode` is left out:
    /// scripts must not start other scripts (`tool.js:83-85`).
    pub fn init(alloc: std.mem.Allocator, reg: tools.Registry) !Catalogue {
        return initWith(alloc, reg, .{});
    }

    /// `init` plus the host's namespace metadata (CM-6).
    pub fn initWith(alloc: std.mem.Allocator, reg: tools.Registry, options: Options) !Catalogue {
        var arena = std.heap.ArenaAllocator.init(alloc);
        errdefer arena.deinit();
        const a = arena.allocator();

        const namespaces = try a.alloc(NamespaceInfo, options.namespaces.len);
        for (options.namespaces, namespaces) |info, *owned| {
            owned.* = .{
                .name = try a.dupe(u8, info.name),
                .description = if (info.description) |text| try a.dupe(u8, text) else null,
                .instructions = if (info.instructions) |text| try a.dupe(u8, text) else null,
                .aliases = try a.alloc([]const u8, info.aliases.len),
            };
            const aliases: [][]const u8 = @constCast(owned.aliases);
            for (info.aliases, aliases) |alias, *slot| slot.* = try a.dupe(u8, alias);
        }

        var entries: std.ArrayList(Entry) = .empty;
        for (reg.entries) |entry| {
            if (!codemode.isCodemodeCallable(entry.name)) continue;
            const bullets = guidelinesOf(entry.name);
            const parameters = entry.spec.schema_json orelse "{}";
            const declaration = try codemode.toCodemodeDeclaration(a, .{
                .name = entry.name,
                .description = entry.spec.desc,
                .parameters = parameters,
                .output_schema = entry.spec.output_schema_json,
                .guidelines = bullets,
            });
            const namespace_name = namespaceOf(entry.name);
            try entries.append(a, .{
                .name = entry.name,
                .js_name = try decl.toCodemodeIdentifier(a, entry.name),
                .description = try codemode.renderToolSample(a, declaration),
                .raw_description = try a.dupe(u8, entry.spec.desc),
                .parameters = try a.dupe(u8, parameters),
                .output_schema = entry.spec.output_schema_json,
                .namespace = namespace_name,
                .namespace_info = if (namespace_name) |group| findNamespace(namespaces, group) else null,
                .guidelines = bullets,
                .exposure = entry.exposure,
            });
        }
        return .{
            .arena = arena,
            .entries = try entries.toOwnedSlice(a),
            .namespaces = namespaces,
        };
    }

    pub fn deinit(self: *Catalogue) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// The entry a call names, by the registry's name (`tools.<raw name>`).
    pub fn find(self: *const Catalogue, name: []const u8) ?*const Entry {
        for (self.entries) |*entry| {
            if (std.mem.eql(u8, entry.name, name)) return entry;
        }
        return null;
    }

    /// The entry a call names by its identifier (`tools.<jsName>`).
    pub fn findByJsName(self: *const Catalogue, js_name: []const u8) ?*const Entry {
        for (self.entries) |*entry| {
            if (std.mem.eql(u8, entry.js_name, js_name)) return entry;
        }
        return null;
    }

    /// Pi's `getNamespace(name)`: the group `searchTools({namespace})` filters by and the
    /// description heads its sections with.
    pub fn namespace(self: *const Catalogue, name: []const u8) ?[]const u8 {
        const entry = self.find(name) orelse return null;
        return entry.namespace;
    }

    /// The metadata of a namespace, by the group name (`mcp__<server>`), one of its aliases, or the
    /// script identifier either normalises to. Null when the host supplied none: `describeNamespace`
    /// still describes a group whose tools are in the catalogue, it just has no description or
    /// instructions to report.
    pub fn namespaceInfo(self: *const Catalogue, group: []const u8) ?NamespaceInfo {
        for (self.namespaces) |info| {
            if (std.mem.eql(u8, info.name, group)) return info;
            for (info.aliases) |alias| {
                if (std.mem.eql(u8, alias, group)) return info;
            }
        }
        return null;
    }

    /// Pi's `getPromptGuidelines(name)`: the bullets a tool's declaration folds in.
    pub fn guidelines(self: *const Catalogue, name: []const u8) []const []const u8 {
        const entry = self.find(name) orelse return &.{};
        return entry.guidelines;
    }

    /// Pi's `getExposure(name) === "deferred"`, and false for a name the catalogue does not know:
    /// callable, never listed by the `codemode` description.
    pub fn deferred(self: *const Catalogue, name: []const u8) bool {
        const entry = self.find(name) orelse return false;
        return entry.exposure == .deferred;
    }
};

/// The namespace of a published tool name: `mcp__<server>__<tool>` belongs to `mcp__<server>`.
/// Every other tool has none.
fn namespaceOf(name: []const u8) ?[]const u8 {
    const split = mcp_tool.splitName(name) orelse return null;
    return name[0 .. mcp_tool.name_prefix.len + split.server.len];
}

/// The options' metadata for a group, by name.
fn findNamespace(namespaces: []const NamespaceInfo, group: []const u8) ?NamespaceInfo {
    for (namespaces) |info| {
        if (!std.mem.eql(u8, info.name, group)) continue;
        return info;
    }
    return null;
}

/// Pi's prompt guidelines for a built-in definition (`pi_defs`), and none for a tool that has no
/// definition (an MCP tool, a plugin tool): Pi's loadout returns an empty list for those too.
pub fn guidelinesOf(name: []const u8) []const []const u8 {
    for (pi_defs.all) |def| {
        if (std.mem.eql(u8, def.name, name)) return def.guidelines;
    }
    return &.{};
}
