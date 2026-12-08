//! CM-8: Pi 1.4.0's `prepareCodemodeLoadout` — how the `codemode` tool presents the other tools.
//!
//! Pi source: `.pi-ref/1.4.0/pi-coding-agent/dist/extensions/codemode/tool.js:202-241`
//! (`describeScriptCall` :202, `prepareCodemodeLoadout` :209-241), the settings default
//! `SETTINGS_DEFAULTS.codemode.mode` (`core/settings-defaults.js:56-59`) and
//! `docs/codemode.md` ("While `codemode` is active, `codemode.mode` … decides how the other tools
//! are presented"). Plan: `docs/ux/2026-11-03-codemode-plan.md` §4, CM-8.
//!
//! Two modes, and both are about the **declarations**, never about reachability:
//!
//! * `on` (Pi's default): every declared tool stays declared and carries
//!   `describeScriptCall`'s second sentence (`tool.js:202-207`, CM-9), and the tools that are not
//!   declared anyway are listed in the description's `Nested tools:` section — except the
//!   `deferred` ones, which `createCodemodeDescription` suppresses (`tool.js:222-232`). A
//!   `codemode`-exposed MCP tool is one of the listed ones: that is how the model learns its name
//!   and arguments in a default Pi profile, while a `deferred` tool stays reachable through
//!   `tool_search` only.
//! * `only`: the tools a script can call are hidden from the model — the request leaves their
//!   declarations out — and listed instead; the `deferred` ones stay suppressed.
//!
//! Pi builds two outputs (`hiddenDeclarations` and `descriptions`). This module returns the same
//! things: `hidden` (the names a request must not declare, in registry order), `descriptions` (the
//! rewritten declarations of mode `on`) and `description` (what the `codemode` tool carries; empty
//! when the tool is not active, because then there is no tool to describe).
//!
//! Listing is by **exposure**, not by the active set (`tool.js:220-226`): a `deferred` tool that
//! `tool_search` activated is still deferred, so the codemode description does not change when a
//! search loads a tool. `src/core/tools/builtin.zig` therefore marks a hidden declaration with
//! `Entry.hidden_declaration` and leaves `Entry.exposure` alone: `src/core/tools/codemode_catalogue.zig`
//! reads the exposure to decide what the description lists.
//!
//! **CM-10 item 7: the cost.** `prepare` renders one section per listed tool
//! (`createCodemodeDescription`) and one `describeScriptCall` per declared tool, each of which
//! parses a JSON schema and renders TypeScript; `Runtime.registry()` calls it on every registry
//! build while the tool is active. `Cache` keeps the last result keyed on a fingerprint of every
//! input the rendering reads (`fingerprint`), so an unchanged registry reuses the text: Pi also
//! renders the loadout once per loadout change, not once per request.
//!
//! The module is pure: it reads a `tools.Registry` and allocates from the caller's allocator into
//! its own arena, so a caller may rebuild it per request while an earlier result is still in use.

const std = @import("std");
const tools = @import("../tools.zig");
const codemode = @import("codemode.zig");
const catalogue_of = @import("codemode_catalogue.zig");

/// This file, so a struct method may call the free `prepare` it shares a name with.
const module = @This();

/// Pi's `codemode.mode` (`core/settings-schema.js:103-107`): `"on"` keeps the declared tools
/// declared, `"only"` hides them from the model and lists them in the `codemode` description.
///
/// `src/app/config.zig` (`CodemodeMode`) and `src/core/tools/builtin.zig` (`PiMode.codemode`)
/// carry this same type: there is one mode enum in the tree.
pub const Mode = enum { on, only };

/// The settings defaults (`core/settings-defaults.js:56-59`), which `DEFAULT_CODEMODE_INLINE_BUDGET`
/// and `CodemodeMode.on` already are; named here so a caller reads one struct.
pub const default_options: Options = .{};

/// `prepareCodemodeLoadout`'s `options` (`tool.js:209-232`): the two settings and whether the run
/// declares the tool at all.
pub const Options = struct {
    /// `options.getMode() ?? SETTINGS_DEFAULTS.codemode.mode`.
    mode: Mode = .on,
    /// Whether the run declares the `codemode` tool (`ensureDiscoveryActive`,
    /// `defaultTools`/`--tools`): Pi prepares no description for a tool that is not there.
    active: bool = false,
    /// `options.getInlineBudget() ?? DEFAULT_CODEMODE_INLINE_BUDGET` — `codemode.inlineBudget`.
    inline_budget: usize = codemode.DEFAULT_CODEMODE_INLINE_BUDGET,
    /// `options.models`: pz passes false (plan finding F8).
    models: bool = false,
};

/// One entry of `descriptions` (`tool.js:213-217`): a declared tool's rewritten declaration, the
/// text mode `on` puts on the tool the model sees.
pub const Description = struct {
    /// The registry's name (Pi's `ToolDefinition.name`).
    name: []const u8,
    /// `describeScriptCall(tool)`.
    description: []u8,
};

/// The things Pi's loadout preparation decides for the `codemode` tool.
pub const Loadout = struct {
    arena: std.heap.ArenaAllocator,
    /// `hiddenDeclarations`: the tools a request must not declare, in registry order. Empty in
    /// mode `on` and for an inactive tool.
    hidden: []const []const u8 = &.{},
    /// `descriptions` minus the codemode tool (`tool.js:213-217`): mode `on`'s rewritten
    /// declarations, in registry order. Empty unless the tool is active in mode `on`.
    descriptions: []const Description = &.{},
    /// `descriptions[CODEMODE_TOOL_NAME]`: the description the `codemode` tool carries. Empty when
    /// the tool is not active.
    description: []u8 = &.{},

    pub fn deinit(self: *Loadout) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// Whether this loadout hides the tool's declaration (Pi's `hiddenDeclarations.has(name)`).
    pub fn hides(self: *const Loadout, name: []const u8) bool {
        for (self.hidden) |hidden| {
            if (std.mem.eql(u8, hidden, name)) return true;
        }
        return false;
    }

    /// `descriptions[name]`, when mode `on` rewrote it.
    pub fn declarationOf(self: *const Loadout, name: []const u8) ?[]const u8 {
        for (self.descriptions) |entry| {
            if (std.mem.eql(u8, entry.name, name)) return entry.description;
        }
        return null;
    }
};

/// `prepareCodemodeLoadout` (`tool.js:209-241`).
///
/// `declared` is the set the request declares (`Registry.declared`), which the hidden list and the
/// rewritten declarations are taken from; the callable set comes from the registry and is rendered
/// by `src/core/tools/codemode_catalogue.zig`, so a listed tool reads exactly as it does in
/// `ALL_TOOLS`/`describeTool`.
pub fn prepare(alloc: std.mem.Allocator, reg: tools.Registry, options: Options) !Loadout {
    var arena = std.heap.ArenaAllocator.init(alloc);
    errdefer arena.deinit();
    const a = arena.allocator();

    // Module D-11/CM-8: the mode shapes the declarations only while the tool is active; Pi's docs
    // say so ("While `codemode` is active, `codemode.mode` …"), and a run without the tool must not
    // lose the tools the model can call directly.
    const shaping = options.active;

    // `hiddenDeclarations` (`tool.js:216-240`): with `only` the callable, direct, declared tools
    // are hidden from the model. The codemode tool itself is not callable from a script
    // (`tool.js:83-85`), so it is never in this set.
    var hidden: std.ArrayList([]const u8) = .empty;
    if (shaping and options.mode == .only) {
        for (reg.entries) |entry| {
            if (!codemode.isCodemodeCallable(entry.name)) continue;
            if (entry.exposure != .direct) continue;
            if (!reg.declared(entry)) continue;
            try hidden.append(a, try a.dupe(u8, entry.name));
        }
    }

    if (!options.active) {
        const owned_hidden = try hidden.toOwnedSlice(a);
        return .{ .arena = arena, .hidden = owned_hidden };
    }

    // The callable tools, in registry order, with the sample and the guidelines Pi's description
    // and `ALL_TOOLS` share (CM-5/CM-6's catalogue).
    var cat = try catalogue_of.Catalogue.initWith(a, reg, .{});
    defer cat.arena.deinit();

    // `descriptions` (`tool.js:213-217`): mode `on` rewrites the declaration of every *declared*
    // tool a script can call, so the model reads how a script reaches it (`describeScriptCall`).
    var descriptions: std.ArrayList(Description) = .empty;
    if (options.mode == .on) {
        for (cat.entries) |entry| {
            const reg_entry = reg.byName(entry.name) orelse continue;
            if (!reg.declared(reg_entry.*)) continue;
            try descriptions.append(a, .{
                .name = try a.dupe(u8, entry.name),
                .description = try codemode.describeScriptCall(a, .{
                    .name = entry.name,
                    .description = entry.raw_description,
                    .parameters = entry.parameters,
                    .output_schema = entry.output_schema,
                }),
            });
        }
    }

    var listed: std.ArrayList(codemode.Tool) = .empty;
    var deferred: std.ArrayList([]const u8) = .empty;
    for (cat.entries) |entry| {
        // `listed` (`tool.js:222`): `only` lists every callable tool; `on` lists the ones that are
        // not declared directly — the `codemode` ones and the `deferred` ones. The `deferred` set
        // below then suppresses the latter only, so the description of a default run carries a
        // section for every `codemode`-exposed MCP tool and none for a `deferred` one.
        if (options.mode == .on and entry.exposure == .direct) continue;
        try listed.append(a, .{
            .name = entry.name,
            .description = entry.raw_description,
            .parameters = entry.parameters,
            .output_schema = entry.output_schema,
            .guidelines = entry.guidelines,
        });
        if (entry.exposure == .deferred) try deferred.append(a, entry.name);
    }

    // Complete every allocation before copying the arena into its returned owner.
    // A later allocation can add nodes that an earlier arena copy cannot release.
    const owned_hidden = try hidden.toOwnedSlice(a);
    const owned_descriptions = try descriptions.toOwnedSlice(a);
    const description = try codemode.createCodemodeDescription(a, listed.items, .{
        .inline_budget = options.inline_budget,
        .models = options.models,
        .deferred = deferred.items,
    });
    return .{
        .arena = arena,
        .hidden = owned_hidden,
        .descriptions = owned_descriptions,
        .description = description,
    };
}

// An empty registry leaves the arena empty until the final description is rendered.
// Copying the arena before that allocation loses its first node; deinit must free it.
test "loadout ownership: an active only loadout owns its final description" {
    var loadout = try prepare(std.testing.allocator, tools.Registry.init(&.{}), .{
        .active = true,
        .mode = .only,
    });
    defer loadout.deinit();
    try std.testing.expect(loadout.description.len > 0);
}

test "loadout ownership: an active on loadout owns its final description" {
    var loadout = try prepare(std.testing.allocator, tools.Registry.init(&.{}), .{
        .active = true,
        .mode = .on,
    });
    defer loadout.deinit();
    try std.testing.expect(loadout.description.len > 0);
}

/// The fingerprint of every input `prepare` reads (`CM10-COST`): the options, and one callable
/// registry entry's name, description, schemas, exposure and declared-ness. Two registries with the
/// same fingerprint render byte-identical text, so a cached loadout can be reused.
pub fn fingerprint(reg: tools.Registry, options: Options) u64 {
    var h = std.hash.Wyhash.init(0x0c0d_e101_0c10);
    h.update(std.mem.asBytes(&options.mode));
    h.update(&.{@intFromBool(options.active)});
    h.update(std.mem.asBytes(&options.inline_budget));
    h.update(&.{@intFromBool(options.models)});
    for (reg.entries) |entry| {
        if (!codemode.isCodemodeCallable(entry.name)) continue;
        field(&h, entry.name);
        field(&h, entry.spec.desc);
        field(&h, entry.spec.schema_json orelse "{}");
        field(&h, entry.spec.output_schema_json orelse "");
        h.update(&.{@intFromEnum(entry.exposure)});
        h.update(&.{@intFromBool(reg.declared(entry))});
        const guidelines = guidelinesOf(entry.name);
        h.update(std.mem.asBytes(&guidelines.len));
        for (guidelines) |line| field(&h, line);
    }
    return h.final();
}

fn field(h: *std.hash.Wyhash, text: []const u8) void {
    h.update(std.mem.asBytes(&text.len));
    h.update(text);
}

/// Pi's `getPromptGuidelines(name)` for a built-in definition, as the catalogue reads it.
fn guidelinesOf(name: []const u8) []const []const u8 {
    return catalogue_of.guidelinesOf(name);
}

/// CM-10 item 7: the last rendered loadout, keyed on `fingerprint`.
///
/// `Runtime.registry()` prepares a loadout on every build while the codemode tool is active, and
/// `createCodemodeDescription` renders one TypeScript section per listed tool (each one parses the
/// tool's JSON schema) plus one `describeScriptCall` per declared tool. Over a 500-tool catalogue
/// that is the run's whole registry cost, paid per request, for text that did not change. Pi
/// renders its loadout once per loadout change; this cache gives pz the same property.
pub const Cache = struct {
    /// The fingerprint of the registry the last render was built from.
    key: ?u64 = null,
    /// The last render. Its arena owns every description the registry publishes, so it lives until
    /// the next miss.
    loadout: ?Loadout = null,
    /// How many preparations were served from the cache, and how many rendered (`CM10-COST`
    /// measures them; a run never reads them).
    hits: u64 = 0,
    misses: u64 = 0,

    pub fn deinit(self: *Cache) void {
        if (self.loadout) |*loadout| loadout.deinit();
        self.* = .{};
    }

    /// `prepare`, reused when the registry's inputs are unchanged. The returned loadout is owned by
    /// the cache and valid until the next call on it.
    pub fn prepare(self: *Cache, alloc: std.mem.Allocator, reg: tools.Registry, options: Options) !*const Loadout {
        const key = fingerprint(reg, options);
        if (self.key != null and self.key.? == key) {
            if (self.loadout) |*loadout| {
                self.hits += 1;
                return loadout;
            }
        }
        self.misses += 1;
        if (self.loadout) |*old| old.deinit();
        self.loadout = null;
        self.loadout = try module.prepare(alloc, reg, options);
        self.key = key;
        return &self.loadout.?;
    }
};
