//! A run with a selected Pi profile: the tools it publishes and the system prompt it sends.
//!
//! Glue between the exact ports of `core/pi_prompt.zig`, `core/pi_context.zig`,
//! `core/pi_skills.zig` and `core/tools/pi_tools.zig` and what a run knows (the profile, the
//! flags, the native extensions the profile enables). Nothing here reads a profile file that
//! `pi_profile.zig` has not already prepared.
const std = @import("std");
const prompt = @import("../core/pi_prompt.zig");
const pi_context = @import("../core/pi_context.zig");
const pi_skills = @import("../core/pi_skills.zig");
const package_skills = @import("../core/pi_package_skills.zig");
const pi_tools = @import("../core/tools/pi_tools.zig");
const builtin_tools = @import("../core/tools/builtin.zig");
const codemode = @import("../core/tools/codemode.zig");
const codemode_loadout = @import("../core/tools/codemode_loadout.zig");
const mcp_section = @import("../core/mcp/section.zig");
const plugin = @import("../core/tools/plugin.zig");
/// Row P09: the owner's `provider-hub.ts` and its twenty `hub_*` tools.
const hub_tool = @import("../core/tools/hub_tool.zig");
const subagents = @import("../core/subagents.zig");
const workflow = @import("../core/workflow.zig");
const apply_patch_def = @import("../core/ext/apply_patch_def.zig");
const plugin_enable = @import("plugin_enable.zig");
const pi_profile = @import("pi_profile.zig");

const Allocator = std.mem.Allocator;

// ---------------------------------------------------------------------------
// Tools.
// ---------------------------------------------------------------------------

pub const ToolFlags = struct {
    /// `--tools`, as given.
    tools_raw: ?[]const u8 = null,
    /// `--exclude-tools`, as given.
    exclude_raw: ?[]const u8 = null,
    no_tools: bool = false,
    no_builtin_tools: bool = false,
    /// A keyboard TUI can route the native ask tool to its question overlay.
    interactive_ask: bool = false,
    /// Some MCP server's tools are not declared to the model: they are reached
    /// through `tool_search`, so the tool is active.
    ///
    /// Pi's `ensureDiscoveryActive` (`extensions/mcp/index.js:389-428`) activates
    /// the discovery tool a server's configured exposure asks for: `deferred`
    /// through `tool_search`, `codemode` through the codemode tool (CM-8,
    /// decision D-11). A `deferred` server never asks for the codemode tool.
    deferred_mcp_tools: bool = false,
    /// Some enabled MCP server's tools are reached through the `codemode` tool (`codemode`
    /// exposure, `extensions/mcp/index.js:401-406`).
    codemode_mcp_tools: bool = false,
    /// Whether one of the two exposures above is a server's of the MCP configuration. False
    /// when only a route pz adds itself for an extension asks (the Hub route, which is all
    /// there is under `--no-mcp`): the discovery tool is activated for it the same way, but
    /// Pi's warning that MCP tools cannot be reached is its MCP extension's, about the
    /// servers of that configuration, and none of them asked (CM-9).
    mcp_configured: bool = true,
    /// The `autoEnableCodemode` of the MCP documents (`extensions/mcp/config.js:28`): whether such
    /// a server may activate the `codemode` tool. False names the reason at startup
    /// (`extensions/mcp/index.js:415-420`).
    auto_enable_codemode: bool = true,
    /// Pi's `codemode.mode` and `codemode.inlineBudget` (`core/settings-schema.js:103-117`). They
    /// shape the declarations only while the `codemode` tool is active
    /// (`src/core/tools/codemode_loadout.zig`).
    codemode_mode: codemode_loadout.Mode = .on,
    codemode_inline_budget: usize = codemode.DEFAULT_CODEMODE_INLINE_BUDGET,
    /// pz's own setting for the `pi-apply-patch` gate: `--patch-mode`, or `patchMode` of
    /// the run's configuration. Null keeps pz's documented default, `on` (owner ruling T8):
    /// the installed extension is configured `on`, so `apply_patch` stays active for every
    /// model. `off` removes it; `auto` follows the selected model the way the extension's
    /// own gate does (GPT/Codex models only).
    patch_mode: ?builtin_tools.PatchMode = null,
};

pub const ToolError = Allocator.Error || error{
    /// A `--tools` list that Pi 1.4.0 refuses (`getToolListError`).
    InvalidToolList,
};

// ---------------------------------------------------------------------------
// Pi 1.4.0 tool selection (`core/settings-manager.js`, `core/sdk.js`).
// ---------------------------------------------------------------------------

/// `DEFAULT_TOOL_NAMES` of Pi 1.4.0 `core/settings-manager.js:35`: the tools enabled at startup
/// when `defaultTools` does not change them.
pub const default_tool_names = [_][]const u8{ "read", "bash", "edit", "write" };

/// `isToolModifier` (`core/settings-manager.js:39-41`): an entry that starts with `+` or `-`
/// adds a tool to, or removes one from, the selection it is applied to.
pub fn isToolModifier(entry: []const u8) bool {
    return entry.len > 0 and (entry[0] == '+' or entry[0] == '-');
}

/// `applyToolModifiers` (`core/settings-manager.js:60-73`): `+name` adds a tool that is not there
/// yet and `-name` removes the first one that is, in list order. Other entries are ignored.
pub fn applyToolModifiers(a: Allocator, base: []const []const u8, entries: []const []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    try out.appendSlice(a, base);
    for (entries) |entry| {
        if (!isToolModifier(entry)) continue;
        const name = entry[1..];
        const at = indexOf(out.items, name);
        if (entry[0] == '+') {
            if (at == null and name.len > 0) try out.append(a, name);
        } else if (at) |index| {
            _ = out.orderedRemove(index);
        }
    }
    return out.toOwnedSlice(a);
}

/// `resolveDefaultTools` (`core/settings-manager.js:100-103`): plain names replace
/// `DEFAULT_TOOL_NAMES`, then `+name` and `-name` apply in list order. An empty list selects no
/// tool; a list of only modifiers changes the inherited selection.
pub fn resolveDefaultTools(a: Allocator, entries: []const []const u8) Allocator.Error![]const []const u8 {
    return resolveWithDefaults(a, entries, &default_tool_names);
}

fn resolveWithDefaults(a: Allocator, entries: []const []const u8, inherited: []const []const u8) Allocator.Error![]const []const u8 {
    var plain: std.ArrayList([]const u8) = .empty;
    for (entries) |entry| {
        if (!isToolModifier(entry)) try plain.append(a, entry);
    }
    const base: []const []const u8 = if (plain.items.len > 0 or entries.len == 0) plain.items else inherited;
    return applyToolModifiers(a, base, entries);
}

/// `getToolListError` (`core/settings-manager.js:45-55`): the problem with a `--tools` list, as
/// the message Pi prints after the flag name, or null when the list is valid. A list holds plain
/// names and `*` patterns, or only `+name`/`-name` entries, which take exact names.
pub fn toolListError(entries: []const []const u8, buf: []u8) ?[]const u8 {
    var modifiers: usize = 0;
    for (entries) |entry| {
        if (isToolModifier(entry)) modifiers += 1;
    }
    if (modifiers == 0) return null;
    if (modifiers < entries.len) return "tool names cannot be mixed with +name or -name entries";
    for (entries) |entry| {
        if (isToolModifier(entry) and std.mem.indexOfScalar(u8, entry, '*') != null) {
            return std.fmt.bufPrint(buf, "+name and -name entries take exact tool names, not patterns: {s}", .{entry}) catch null;
        }
    }
    return null;
}

/// `createToolNameMatcher` of Pi 1.4.0 `core/mcp-servers.js:11-27`: an entry is either an exact
/// name or a pattern where `*` stands for any run of characters and every other character is
/// literal; the pattern has to match the whole name.
pub const NameMatcher = struct {
    names: []const []const u8 = &.{},
    patterns: []const []const u8 = &.{},

    pub fn matches(self: NameMatcher, name: []const u8) bool {
        for (self.names) |entry| {
            if (std.mem.eql(u8, entry, name)) return true;
        }
        for (self.patterns) |pattern| {
            if (globMatch(pattern, name)) return true;
        }
        return false;
    }
};

pub fn nameMatcher(a: Allocator, entries: []const []const u8) Allocator.Error!NameMatcher {
    var names: std.ArrayList([]const u8) = .empty;
    var patterns: std.ArrayList([]const u8) = .empty;
    for (entries) |entry| {
        if (std.mem.indexOfScalar(u8, entry, '*') != null) {
            try patterns.append(a, entry);
        } else {
            try names.append(a, entry);
        }
    }
    return .{ .names = try names.toOwnedSlice(a), .patterns = try patterns.toOwnedSlice(a) };
}

/// The language of `toolPatternRegExp` (`core/mcp-servers.js:11-18`) without a regular
/// expression: `*` matches any run of characters, everything else matches itself, and the whole
/// name has to match. `core/tools/pi_tools.zig` owns the rule; this name is the one the CLI's
/// `--tools` parser uses.
pub const globMatch = pi_tools.globMatch;

/// Pi's `ctx.ui.notify` text for MCP tools no discovery tool can reach
/// (`extensions/mcp/index.js:419-420`, CM-9): `MCP tools are only reachable from the codemode or
/// tool_search tool, but neither is active; they cannot be called.`
pub const mcp_unreachable_notice = "MCP tools are only reachable from the codemode or tool_search tool, but neither is active";
/// The reason `ensureDiscoveryActive` appends when a `codemode` server exists but
/// `autoEnableCodemode` kept the tool off (`extensions/mcp/index.js:418`).
pub const mcp_unreachable_reason = " (autoEnableCodemode is false)";
/// The sentence's tail (`extensions/mcp/index.js:419`).
pub const mcp_unreachable_suffix = "; they cannot be called.";

pub const Tools = struct {
    arena: std.heap.ArenaAllocator,
    /// The active tools in Pi's order, before pz drops the ones it cannot run.
    active: []const []const u8,
    /// Names from `--tools` or `defaultTools` that Pi does not register or that are excluded.
    ignored: []const []const u8,
    /// The first active tool pz has no exact executor for (`grep`, `find`, `ls`, `powershell`).
    unavailable: ?[]const u8,
    /// CM-9: Pi's `ensureDiscoveryActive` warning (`extensions/mcp/index.js:414-420`) — set when a
    /// configured exposure asked for a discovery tool and neither `codemode` nor `tool_search`
    /// ended up reachable. The caller prints it once, as Pi's `warnedUnreachable` does.
    unreachable_warning: ?[]const u8 = null,
    mode: builtin_tools.PiMode,

    pub fn deinit(self: *Tools) void {
        self.arena.deinit();
    }
};

/// Pi's built-in extension tools: the CLI loads them, so they are registered,
/// but they are not active unless the run's tool selection names them
/// (`defaultActive: false`, `extensions/tool-search/index.js`; the codemode tool
/// has the same shape, CM-8).
const builtin_extension_tools = [_][]const u8{
    builtin_tools.tool_search.tool_name,
    codemode.CODEMODE_TOOL_NAME,
};

/// The tools the profile's extensions register, in registration order: `todo.ts` registers
/// `todo_write` then `todo_read`, `web.ts` registers `web_fetch`, and the `pi-apply-patch`
/// package registers `apply_patch` (P22). Extension files of one directory load in name
/// order, which puts `todo.ts` before `web.ts`; a package loads after the profile's own
/// extension resources.
pub fn extensionTools(alloc: Allocator, resolved: *const plugin_enable.Resolved) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(alloc);
    if (resolved.todo) {
        try out.append(alloc, "todo_write");
        try out.append(alloc, "todo_read");
    }
    for (plugin.table, resolved.set.enabled) |spec, on| {
        if (on) try out.append(alloc, spec.name);
    }
    // The package's extension registers `apply_patch`; pz runs it natively, and its own
    // gate (`PiMode.patch`) decides whether the tool is active for the selected model.
    if (resolved.apply_patch) try out.append(alloc, apply_patch_def.name);
    // Row P09: the owner's `provider-hub.ts` registers the twenty `hub_*`
    // tools. The extension's file is the gate: a profile without it has no such
    // tool, exactly as in Pi.
    if (resolved.hub) try out.appendSlice(alloc, hub_tool.publicNames());
    return out.toOwnedSlice(alloc);
}

/// Whether the registered extension tools hold the Hub workflow tools.
///
/// `extensionTools` appends the twenty names as one block, so the block is
/// the marker: a caller that builds the list itself gets the same answer only
/// when it holds every one of them.
fn hasHubTools(extension: []const []const u8) bool {
    for (hub_tool.publicNames()) |name| if (!contains(extension, name)) return false;
    return true;
}

pub fn selectTools(
    backing: Allocator,
    default_tools: ?[]const []const u8,
    flags: ToolFlags,
    extension: []const []const u8,
) ToolError!Tools {
    var arena = std.heap.ArenaAllocator.init(backing);
    errdefer arena.deinit();
    const a = arena.allocator();
    const listed: ?[]const []const u8 = if (flags.tools_raw) |raw| try pi_tools.splitNames(a, raw) else null;
    const excluded_list: []const []const u8 = if (flags.exclude_raw) |raw| try pi_tools.splitNames(a, raw) else &.{};
    // `core/sdk.js:145-147`: the list is validated before anything is selected. The command line
    // has already refused an invalid list with Pi's text (`cli/args.js:114-126`); this refusal is
    // the one a caller that reads the list without the CLI sees.
    if (listed) |list| {
        var reason_buf: [256]u8 = undefined;
        if (toolListError(list, &reason_buf) != null) return error.InvalidToolList;
    }

    // `core/sdk.js:148`: the startup defaults. `--no-tools` and `--no-builtin-tools` leave them
    // empty (Pi's `noTools`); the settings' `defaultTools` is resolved with its modifiers
    // (`settings-manager.js:1060-1065`).
    const can_ask = flags.interactive_ask and !flags.no_tools and !flags.no_builtin_tools;
    const interactive_defaults = default_tool_names ++ [_][]const u8{"ask"};
    const inherited: []const []const u8 = if (can_ask) &interactive_defaults else &default_tool_names;
    const defaults: []const []const u8 = if (flags.no_tools or flags.no_builtin_tools)
        &.{}
    else
        try resolveWithDefaults(a, default_tools orelse inherited, inherited);

    // `core/sdk.js:150-152`: a list of only `+name`/`-name` entries changes the defaults instead
    // of replacing them.
    var modifiers_only = false;
    if (listed) |list| {
        modifiers_only = list.len > 0;
        for (list) |entry| {
            if (!isToolModifier(entry)) modifiers_only = false;
        }
    }
    const selected: ?[]const []const u8 = if (modifiers_only) try applyToolModifiers(a, defaults, listed.?) else listed;

    // `core/sdk.js:153-158`: the allowlist that filters the registry. A modifiers-only list is an
    // allowlist only for `--no-tools`, where the selected names are the whole set.
    const allow_list: ?[]const []const u8 = if (modifiers_only)
        (if (flags.no_tools) selected else null)
    else
        (listed orelse (if (flags.no_tools) &.{} else null));
    const allow: ?NameMatcher = if (allow_list) |entries| try nameMatcher(a, entries) else null;

    // Pi's registry: the eight builtin definitions, then the tools the extensions register, with
    // the tools `--tools`/`--exclude-tools` do not keep left out (`agent-session.js:2876-2893`).
    var registry: std.ArrayList([]const u8) = .empty;
    for (pi_tools.defs.all) |def| {
        if (allowedBy(allow_list, excluded_list, def.name)) try registry.append(a, def.name);
    }
    if (can_ask and allowedBy(allow_list, excluded_list, "ask")) try registry.append(a, "ask");
    for (extension) |name| {
        if (allowedBy(allow_list, excluded_list, name)) try registry.append(a, name);
    }
    // The built-in extension tools are registered as well, but they are not
    // active unless the selection names them (Pi's `defaultActive: false`,
    // `agent-session.js:2961`).
    for (builtin_extension_tools) |name| {
        if (allowedBy(allow_list, excluded_list, name)) try registry.append(a, name);
    }

    // `agent-session.js:2920-2936`: the selected tools, then - with an allowlist - every
    // registered tool the list matches, in registry order; without one, every extension tool
    // (`includeAllExtensionTools`). Both of the latter take declarable tools only
    // (`_isDeclarable`, `_isActivatedOnRegistration`, `agent-session.js:2954-2961`): a tool
    // whose exposure is `deferred` is active only when the run names it.
    var next: std.ArrayList([]const u8) = .empty;
    for (selected orelse defaults) |name| {
        if (allowedBy(allow_list, excluded_list, name)) try next.append(a, name);
    }
    if (allow) |matcher| {
        for (registry.items) |name| {
            if (matcher.matches(name) and !deferredTool(name)) try next.append(a, name);
        }
    } else {
        for (extension) |name| {
            if (allowedBy(allow_list, excluded_list, name) and !deferredTool(name)) try next.append(a, name);
        }
    }

    // `_applyToolLoadout` (`agent-session.js:1171-1177`): registered tools only, first occurrence
    // first.
    var names: std.ArrayList([]const u8) = .empty;
    for (next.items) |name| {
        if (contains(names.items, name) or !contains(registry.items, name)) continue;
        try names.append(a, name);
    }

    // Pi's `ensureDiscoveryActive` (`extensions/mcp/index.js:389-420`): the tools that are
    // not declared to the model are reached through a discovery tool, and the tool the
    // exposures ask for is activated — the codemode tool for a `codemode` server (unless
    // `autoEnableCodemode` is false), `tool_search` for a `deferred` one. Pi activates each
    // only when it is registered and not active already, in this order, and an allowlist
    // that does not name them leaves the tools unreachable, as in Pi.
    if (flags.codemode_mcp_tools and flags.auto_enable_codemode and
        contains(registry.items, codemode.CODEMODE_TOOL_NAME) and
        !contains(names.items, codemode.CODEMODE_TOOL_NAME))
    {
        try names.append(a, codemode.CODEMODE_TOOL_NAME);
    }
    // The same for the `deferred` tools of an extension that are not active: most of the hub's
    // are, and without `tool_search` nothing could load them.
    const waiting = for (registry.items) |name| {
        if (deferredTool(name) and !contains(names.items, name)) break true;
    } else false;
    // A list that matches such a tool (`--tools read,hub_*`, or an agent's `tools`) means it, so
    // it brings the search with it.
    var reach = allow_list;
    if (waiting and !contains(registry.items, builtin_tools.tool_search.tool_name) and allowedBy(null, excluded_list, builtin_tools.tool_search.tool_name)) {
        try registry.append(a, builtin_tools.tool_search.tool_name);
        if (allow_list) |list| reach = try std.mem.concat(a, []const u8, &.{ list, &.{builtin_tools.tool_search.tool_name} });
    }
    if ((flags.deferred_mcp_tools or waiting) and contains(registry.items, builtin_tools.tool_search.tool_name)) {
        if (!contains(names.items, builtin_tools.tool_search.tool_name)) {
            try names.append(a, builtin_tools.tool_search.tool_name);
        }
    }

    // The names from `--tools` or `defaultTools` that did not become active: unknown to the
    // registry, or taken away by `--exclude-tools`. Patterns are not names, and a `-name` entry
    // removed its tool on purpose, so neither is reported.
    var ignored: std.ArrayList([]const u8) = .empty;
    const requested: []const []const u8 = listed orelse (if (flags.no_tools or flags.no_builtin_tools) &.{} else (default_tools orelse &.{}));
    for (requested) |entry| {
        var name = entry;
        if (isToolModifier(entry)) {
            if (entry[0] == '-') continue;
            name = entry[1..];
        }
        if (std.mem.indexOfScalar(u8, name, '*') != null) continue;
        if (contains(names.items, name) or contains(ignored.items, name)) continue;
        try ignored.append(a, name);
    }

    const active = try names.toOwnedSlice(a);
    // The registered tools that stayed inactive because their exposure is `deferred`: Pi keeps
    // them callable and lets `tool_search` load them (`extensions/tool-search/tool.js:141-149`).
    var inactive: std.ArrayList([]const u8) = .empty;
    for (registry.items) |name| {
        if (deferredTool(name) and !contains(active, name)) try inactive.append(a, name);
    }
    return .{
        .arena = arena,
        .active = active,
        .ignored = try ignored.toOwnedSlice(a),
        .unavailable = pi_tools.firstUnsupported(active),
        .unreachable_warning = unreachableWarning(registry.items, active, flags),
        .mode = .{
            .order = active,
            .deferred = try inactive.toOwnedSlice(a),
            .interactive_ask = can_ask,
            .allow = reach,
            .exclude = excluded_list,
            // The `pi-apply-patch` extension is loaded when its tool is part of the
            // registered set the selection above works over. Its gate, not the selection,
            // decides whether the tool is active: `patch` is the mode pz was given.
            .apply_patch = contains(extension, apply_patch_def.name),
            // Row P09: the profile loads the owner's `provider-hub.ts`, so
            // the run publishes the twenty `hub_*` tools the extension
            // registers. The registered list is the gate: the names are in it
            // only when the extension's file is there.
            .hub = hasHubTools(extension),
            .patch = flags.patch_mode orelse .on,
            // CM-8: whether this run declares the codemode tool, and the two settings that shape
            // the declarations while it does (`src/core/tools/codemode_loadout.zig`).
            .codemode = .{
                .active = contains(active, codemode.CODEMODE_TOOL_NAME),
                .mode = flags.codemode_mode,
                .inline_budget = flags.codemode_inline_budget,
            },
        },
    };
}

/// Pi's `ensureDiscoveryActive` warning (`extensions/mcp/index.js:401-420`, CM-9): a configured
/// exposure asked for a discovery tool (`codemode` or `deferred`), and neither the `codemode`
/// tool nor `tool_search` is reachable in the final active set. Pi's order of tests:
///
/// 1. no configured exposure asks for one → nothing (`mcp_configured` is false when only
///    pz's own routes ask);
/// 2. a registered `codemode` tool that is reachable → nothing;
/// 3. a registered `tool_search` tool that is reachable → nothing;
/// 4. otherwise one warning, with the `autoEnableCodemode is false` reason when a `codemode`
///    server exists and the document kept the tool off.
///
/// `registry` is Pi's `getAllTools()` (registered names, active or not); `active` is
/// `[...pi.getActiveTools(), ...activate]`, which `selectTools` has already computed.
fn unreachableWarning(registry: []const []const u8, active: []const []const u8, flags: ToolFlags) ?[]const u8 {
    if (!flags.codemode_mcp_tools and !flags.deferred_mcp_tools) return null;
    if (!flags.mcp_configured) return null;
    const has_codemode = contains(registry, codemode.CODEMODE_TOOL_NAME);
    const has_search = contains(registry, builtin_tools.tool_search.tool_name);
    if (has_codemode and contains(active, codemode.CODEMODE_TOOL_NAME)) return null;
    if (has_search and contains(active, builtin_tools.tool_search.tool_name)) return null;
    const reason = flags.codemode_mcp_tools and has_codemode and !flags.auto_enable_codemode;
    return if (reason)
        mcp_unreachable_notice ++ mcp_unreachable_reason ++ mcp_unreachable_suffix
    else
        mcp_unreachable_notice ++ mcp_unreachable_suffix;
}

fn contains(list: []const []const u8, name: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, name)) return true;
    }
    return false;
}

/// Whether a registered extension tool has the `deferred` exposure, so that Pi does not
/// activate it by itself. The Hub extension's four admin tools are the ones pz knows.
fn deferredTool(name: []const u8) bool {
    return hub_tool.deferred(name);
}

fn indexOf(list: []const []const u8, name: []const u8) ?usize {
    for (list, 0..) |item, at| {
        if (std.mem.eql(u8, item, name)) return at;
    }
    return null;
}

/// Whether a tool name survives `--tools` and `--exclude-tools`. This is Pi's `_isAllowedTool`
/// (`agent-session.js:1136-1145`), which `core/tools/builtin.zig` `piAllows` owns: an MCP tool the
/// allowlist does not name stays registered unless the allowlist filters MCP tools. The selection
/// here only ever asks about builtin and extension names, for which the MCP exemption is inert;
/// having one rule keeps the registry the run publishes and the registry Pi builds in step.
fn allowedBy(allow: ?[]const []const u8, excluded: []const []const u8, name: []const u8) bool {
    return builtin_tools.piAllows(.{ .order = &.{}, .allow = allow, .exclude = excluded }, name);
}

// ---------------------------------------------------------------------------
// The system prompt.
// ---------------------------------------------------------------------------

/// Environment inputs for Pi documentation lookup and personal-skills discovery.
pub const EnvValues = struct {
    package_dir: ?[]const u8 = null,
    appdata: ?[]const u8 = null,
    home: ?[]const u8 = null,

    pub fn env(self: *const EnvValues) pi_context.Env {
        return .{ .context = self, .get_fn = get };
    }

    fn get(context: ?*const anyopaque, name: []const u8) ?[]const u8 {
        const self: *const EnvValues = @ptrCast(@alignCast(context.?));
        if (std.mem.eql(u8, name, "PI_PACKAGE_DIR")) return self.package_dir;
        if (std.mem.eql(u8, name, "APPDATA")) return self.appdata;
        if (std.mem.eql(u8, name, "HOME")) return self.home;
        return null;
    }
};

pub const PromptEnv = struct {
    ctx: pi_context.Ctx = .{ .fs = pi_context.SysFs.fs() },
    env: pi_context.Env,
};

pub const PromptRequest = struct {
    /// The working directory of the run, native and absolute.
    cwd: []const u8,
    home: ?[]const u8,
    profile: *const pi_profile.Profile,
    /// `--approve`: project files that need trust (`.pi/SYSTEM.md`, `.pi/skills`,
    /// `.agents/skills`) are considered.
    trusted: bool,
    no_context_files: bool,
    no_skills: bool,
    /// `--skill`, as given.
    skill_paths: []const []const u8 = &.{},
    /// `--system-prompt`, as given.
    system_prompt: ?[]const u8 = null,
    /// `--append-system-prompt`, one entry per occurrence.
    append_system_prompts: []const []const u8 = &.{},
    /// The tools the run publishes, in order.
    active_tools: []const []const u8,
    /// Pi's `mcp_servers` section: the MCP servers whose tools are not declared to the model
    /// (`core/mcp/section.zig`). Empty for a run with no such server.
    mcp_servers: []const mcp_section.Server = &.{},
    /// Whether a codemode tool is active, which is what the section's codemode sentence promises.
    /// The caller asks the run's registry (`core.tools.builtin.codemodeActive`, CM-8): a Pi profile
    /// that declares no codemode passes false.
    codemode_active: bool = false,
};

pub const Error = pi_context.PromptError || package_skills.Error || pi_skills.Error;

pub const Prompt = struct {
    arena: std.heap.ArenaAllocator,
    text: []const u8,
    /// The 1.4.0 `{content, sections}`; `text` is its `getSystemMessageText`.
    state: prompt.State,
    /// Lines Pi would print as warnings while loading its resources.
    warnings: []const []const u8,
    /// How many AGENTS.md / CLAUDE.md files the prompt carries.
    context_files: usize,
    /// A custom prompt or appended text came from a flag, SYSTEM.md or APPEND_SYSTEM.md.
    system_text: bool,

    pub fn deinit(self: *Prompt) void {
        self.arena.deinit();
    }
};

fn addSource(a: Allocator, pe: PromptEnv, out: *std.ArrayList(pi_skills.Source), source: pi_skills.Source, dirs_only: bool) Error!void {
    var native = source;
    native.path = try pi_context.normalize(a, pe.ctx.flavor, source.path);
    const kind = pe.ctx.fs.kind_fn(pe.ctx.fs.context, native.path);
    if (kind == .dir or (!dirs_only and kind == .file)) try out.append(a, native);
}

/// The nearest directory at or above `start` that holds a `.git`.
fn gitRoot(a: Allocator, pe: PromptEnv, start: []const u8) Error!?[]const u8 {
    var dir = start;
    while (true) {
        const marker = try pi_context.join(a, pe.ctx.flavor, dir, ".git");
        if (pe.ctx.fs.kind_fn(pe.ctx.fs.context, marker) != .none) return dir;
        const parent = pi_context.dirname(pe.ctx.flavor, dir);
        if (std.mem.eql(u8, parent, dir)) return null;
        dir = parent;
    }
}

/// `addAutoDiscoveredResources` for a trusted project: `<cwd>/.pi/skills`, then the
/// `.agents/skills` of the cwd and every directory above it up to the git root, except the
/// user's own.
fn addProjectSkillDirs(a: Allocator, pe: PromptEnv, out: *std.ArrayList(pi_skills.Source), cwd: []const u8, user_agents: ?[]const u8) Error!void {
    const pi_dir = try pi_context.join(a, pe.ctx.flavor, cwd, ".pi");
    try addSource(a, pe, out, .{ .path = try pi_context.join(a, pe.ctx.flavor, pi_dir, "skills"), .resource_order = .auto, .origin = .project }, true);
    const root = try gitRoot(a, pe, cwd);
    var dir = cwd;
    while (true) {
        const agents = try pi_context.join(a, pe.ctx.flavor, dir, ".agents");
        const skills = try pi_context.join(a, pe.ctx.flavor, agents, "skills");
        const is_user = if (user_agents) |own| std.mem.eql(u8, skills, own) else false;
        if (!is_user) try addSource(a, pe, out, .{ .path = skills, .mode = .agents, .resource_order = .auto, .origin = .project }, true);
        if (root) |top| if (std.mem.eql(u8, dir, top)) break;
        const parent = pi_context.dirname(pe.ctx.flavor, dir);
        if (std.mem.eql(u8, parent, dir)) break;
        dir = parent;
    }
}

/// Pi's final precedence (package-manager.js:61-66,2077): trusted project auto skills,
/// user settings, user auto skills, packages, then --skill. Package insertion still wins
/// for identical resource files; pi_skills.load retains resource_order before name lookup.
/// --no-skills keeps only --skill. Overrides use each resource's own scope/base directory.
pub fn skillSources(a: Allocator, pe: PromptEnv, req: PromptRequest) Error![]const pi_skills.Source {
    var out: std.ArrayList(pi_skills.Source) = .empty;
    const cwd = try pi_context.normalize(a, pe.ctx.flavor, req.cwd);
    if (!req.no_skills) {
        const agent_dir = try pi_context.normalize(a, pe.ctx.flavor, req.profile.profile_dir);
        var user_agents: ?[]const u8 = null;
        // Pi core/package-manager.js:78-79,1976: HOME || homedir(), unlike tool/package tilde.
        const raw_home = pe.env.get("HOME");
        const personal_home = if (raw_home) |home| (if (home.len != 0) home else req.home) else req.home;
        if (personal_home) |home| {
            const base = pi_context.normalize(a, pe.ctx.flavor, home) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidPath => try pi_context.normalize(a, pe.ctx.flavor, try pi_context.join(a, pe.ctx.flavor, cwd, home)),
            };
            user_agents = try pi_context.join(a, pe.ctx.flavor, try pi_context.join(a, pe.ctx.flavor, base, ".agents"), "skills");
        }
        if (req.trusted) try addProjectSkillDirs(a, pe, &out, cwd, user_agents);
        const groups = [_]struct { origin: pi_profile.Origin, order: pi_skills.ResourceOrder }{
            .{ .origin = .settings, .order = .settings }, .{ .origin = .profile, .order = .auto },
        };
        for (groups) |group| {
            for (req.profile.resources) |resource| {
                if (resource.kind != .skills or resource.origin != group.origin) continue;
                try addSource(a, pe, &out, .{
                    .path = resource.path,
                    .overrides = .{ .base_dir = agent_dir, .patterns = req.profile.skill_overrides },
                    .resource_order = group.order,
                    .origin = .user,
                }, group.origin == .profile);
            }
        }
        if (user_agents) |own| try addSource(a, pe, &out, .{
            .path = own,
            .mode = .agents,
            .origin = .user,
            .overrides = .{ .base_dir = pi_context.dirname(pe.ctx.flavor, own), .patterns = req.profile.skill_overrides },
            .resource_order = .auto,
        }, true);
        for (req.profile.resources) |resource| {
            const plan = resource.skill_package orelse continue;
            var resolved = try package_skills.resolve(a, plan, .{});
            defer resolved.deinit();
            for (resolved.sources) |source| {
                var owned = source;
                owned.origin = .package;
                owned.path = try a.dupe(u8, source.path);
                try out.append(a, owned);
            }
        }
    }
    for (req.skill_paths) |raw| {
        // Flavor-aware absolute detection (CORE-05b) is part of normalize: POSIX needs a leading '/',
        // win32 a drive or UNC root; anything else joins onto the cwd like Pi's resolve (A1F).
        const resolved = pi_context.normalize(a, pe.ctx.flavor, raw) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidPath => try pi_context.join(a, pe.ctx.flavor, cwd, raw),
        };
        try out.append(a, .{ .path = resolved, .mode = .pi });
    }
    return out.toOwnedSlice(a);
}

fn buildDefs(a: Allocator, active: []const []const u8) Allocator.Error![]const prompt.ToolDef {
    const builtins = pi_tools.promptDefs();
    var out: std.ArrayList(prompt.ToolDef) = .empty;
    try out.appendSlice(a, &builtins);
    for (active) |name| {
        var known = false;
        for (builtins) |def| if (std.mem.eql(u8, def.name, name)) {
            known = true;
        };
        if (known) continue;
        // Pi's `tool_search` carries a prompt snippet
        // (`extensions/tool-search/tool.js:170`); so does the `pi-apply-patch`
        // package's `apply_patch` (`apply_patch_def.snippet`/`guidelines`), and
        // so does the `pi-subagents` package's `subagent`
        // (`SUBAGENT_TOOL_PROMPT_SNIPPET`/`SUBAGENT_TOOL_PROMPT_GUIDELINES`).
        // The other extension tools have neither: registered, never listed.
        if (std.mem.eql(u8, name, builtin_tools.tool_search.tool_name)) {
            try out.append(a, .{ .name = name, .prompt_snippet = builtin_tools.tool_search.prompt_snippet });
        } else if (std.mem.eql(u8, name, codemode.CODEMODE_TOOL_NAME)) {
            // Pi's codemode definition carries the snippet and the guideline itself
            // (`extensions/codemode/tool.js:41-46`); a declared tool's line in the system prompt is
            // those two, exactly as `apply_patch`'s are.
            try out.append(a, .{
                .name = name,
                .prompt_snippet = codemode.prompt_snippet,
                .prompt_guidelines = &codemode.prompt_guidelines,
            });
        } else if (std.mem.eql(u8, name, apply_patch_def.name)) {
            try out.append(a, .{ .name = name, .prompt_snippet = apply_patch_def.snippet, .prompt_guidelines = apply_patch_def.guidelines });
        } else if (std.mem.eql(u8, name, subagents.subagent_name)) {
            try out.append(a, .{ .name = name, .prompt_snippet = subagents.subagent_prompt_snippet, .prompt_guidelines = subagents.subagent_prompt_guidelines[0..] });
        } else if (std.mem.eql(u8, name, workflow.tool_name)) {
            try out.append(a, .{ .name = name, .prompt_snippet = workflow.spec.prompt_snippet, .prompt_guidelines = workflow.spec.prompt_guidelines });
        } else try out.append(a, .{ .name = name });
    }
    return out.toOwnedSlice(a);
}

/// The packages whose tools pz runs itself, and whose skills teach Pi's version
/// of them: modes, actions and options that pz's tools refuse. The tools say
/// what they take, so the model is not told about these skills. The person can
/// still call one by its name.
const taught_packages = [_][]const u8{ "pi-subagents", "@quintinshaw/pi-dynamic-workflows" };

fn teachesPi(file_path: []const u8) bool {
    for (taught_packages) |package| {
        var rest = file_path;
        // `node_modules/<package>/skills/`, with either separator.
        while (std.mem.indexOf(u8, rest, "node_modules")) |at| {
            rest = rest[at + "node_modules".len ..];
            if (rest.len < package.len + 2) break;
            const named = rest[1 .. 1 + package.len];
            const same = for (named, package) |got, want| {
                if (got != want and !(want == '/' and got == '\\')) break false;
            } else true;
            const after = rest[1 + package.len ..];
            if (same and (after[0] == '/' or after[0] == '\\') and std.mem.startsWith(u8, after[1..], "skills")) return true;
        }
    }
    return false;
}

test "PROMPT the skills of the packages pz runs itself are not offered to the model" {
    try std.testing.expect(teachesPi("C:\\u\\npm\\node_modules\\pi-subagents\\skills\\council-mode\\SKILL.md"));
    try std.testing.expect(teachesPi("/u/npm/node_modules/@quintinshaw/pi-dynamic-workflows/skills/workflow-patterns/SKILL.md"));
    try std.testing.expect(teachesPi("C:\\u\\node_modules\\@quintinshaw\\pi-dynamic-workflows\\skills\\a\\SKILL.md"));
    try std.testing.expect(!teachesPi("/u/npm/node_modules/compound-engineering-pi/skills/lint/SKILL.md"));
    try std.testing.expect(!teachesPi("/u/npm/node_modules/pi-subagents-extra/skills/a/SKILL.md"));
    try std.testing.expect(!teachesPi("/u/skills/pi-subagents/SKILL.md"));
    try std.testing.expect(!teachesPi("/u/node_modules"));
}

/// The system prompt Pi would build for this run (`DefaultResourceLoader.reload` and
/// `AgentSession._rebuildSystemPrompt`).
pub fn buildPrompt(backing: Allocator, pe: PromptEnv, req: PromptRequest) Error!Prompt {
    var arena = std.heap.ArenaAllocator.init(backing);
    errdefer arena.deinit();
    const a = arena.allocator();
    const cwd = try pi_context.normalize(a, pe.ctx.flavor, req.cwd);
    const agent_dir = try pi_context.normalize(a, pe.ctx.flavor, req.profile.profile_dir);
    var warnings: std.ArrayList([]const u8) = .empty;

    var context_files: []const prompt.ContextFile = &.{};
    if (!req.no_context_files) {
        const loaded = try pi_context.loadContextFiles(a, pe.ctx, cwd, agent_dir);
        const mapped = try a.alloc(prompt.ContextFile, loaded.files.len);
        for (loaded.files, mapped) |file, *slot| slot.* = .{ .path = file.path, .content = file.content };
        context_files = mapped;
        try warnings.appendSlice(a, loaded.warnings);
    }

    const texts = try pi_context.resolvePrompts(a, pe.ctx, cwd, agent_dir, .{
        .system_prompt = req.system_prompt,
        .append_system_prompts = req.append_system_prompts,
        .trusted = req.trusted,
    });

    const sources = try skillSources(a, pe, req);
    const loaded_skills = try pi_skills.load(a, sources);
    const skills = try a.alloc(prompt.Skill, loaded_skills.skills.len);
    for (loaded_skills.skills, skills) |skill, *slot| {
        slot.* = .{
            .name = skill.name,
            .description = skill.description,
            .file_path = skill.file_path,
            .disable_model_invocation = skill.disable_model_invocation or teachesPi(skill.file_path),
        };
    }
    for (loaded_skills.warnings) |warning| {
        try warnings.append(a, try std.fmt.allocPrint(a, "Warning: skill {s}: {s}", .{ warning.path, warning.message }));
    }

    const install = try pi_context.findPi(a, pe.ctx, pe.env, req.home, cwd);
    const docs = install.docs;
    // D2: pz was checked against one Pi version. An install of another one, or one whose
    // package.json does not say which it is, is named once, with the other resource warnings
    // of the run.
    if (try pi_context.versionWarning(a, install.manifest, if (docs) |found| found.version else null)) |line| try warnings.append(a, line);
    const assembled = try prompt.assemble(a, try buildDefs(a, req.active_tools), req.active_tools);
    // The `mcp_servers` section (Pi 1.4.0 `extensions/mcp/index.js:104-136`): the servers whose
    // tools are not declared to the model. Absent when no server has such tools.
    var custom: std.ArrayList(prompt.CustomSection) = .empty;
    if (try mcp_section.renderServersSection(a, req.mcp_servers, .{ .codemode_active = req.codemode_active })) |text| {
        try custom.append(a, .{ .name = mcp_section.name, .content = text });
    }
    var input = assembled.input(.{
        .cwd = cwd,
        .custom_prompt = texts.custom_prompt,
        .append_system_prompt = texts.append_system_prompt,
        .context_files = context_files,
        .skills = skills,
    });
    input.sections = custom.items;
    // The custom section names are Pi's own; `InvalidSectionName` would mean a bug here.
    const state = prompt.buildState(a, input) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidSectionName => unreachable,
    };
    const text = try state.text(a);
    const warning_slice = try warnings.toOwnedSlice(a);
    return .{
        .arena = arena,
        .text = text,
        .state = state,
        .warnings = warning_slice,
        .context_files = context_files.len,
        .system_text = texts.custom_prompt != null or texts.append_system_prompt != null,
    };
}

// ---------------------------------------------------------------------------
// Tests.
// ---------------------------------------------------------------------------

const iog = @import("iog");

const ext_all = [_][]const u8{ "todo_write", "todo_read", "web_fetch" };

fn expectNames(want: []const []const u8, got: []const []const u8) !void {
    try std.testing.expectEqual(want.len, got.len);
    for (want, got) |expected, actual| try std.testing.expectEqualStrings(expected, actual);
}

test "P23 Pi-mode publication: the package's tools join the active tool list in registration order" {
    const alloc = std.testing.allocator;
    var resolved: plugin_enable.Resolved = .{ .alloc = alloc };
    defer resolved.deinit();
    for (plugin.table, 0..) |spec, i| {
        resolved.set.enabled[i] = switch (spec.ext) {
            .package => |name| std.mem.eql(u8, name, plugin.web_access.package_name),
            else => false,
        };
    }
    // The profile also loads the pinned `web.ts`.
    resolved.set.enabled[plugin.indexOf("web_fetch").?] = true;

    const names = try extensionTools(alloc, &resolved);
    defer alloc.free(names);
    try expectNames(&.{ "web_fetch", "web_search", "source_check", "fetch_content", "get_search_content" }, names);

    // A Pi-profile run publishes them after Pi's default tools.
    var tools = try selectTools(alloc, null, .{}, names);
    defer tools.deinit();
    try expectNames(&.{ "read", "bash", "edit", "write", "web_fetch", "web_search", "source_check", "fetch_content", "get_search_content" }, tools.active);

    // Without the package, none of the four is published.
    for (plugin.web_access.tool_names) |name| resolved.set.enabled[plugin.indexOf(name).?] = false;
    const without = try extensionTools(alloc, &resolved);
    defer alloc.free(without);
    try expectNames(&.{"web_fetch"}, without);
    var bare = try selectTools(alloc, null, .{}, without);
    defer bare.deinit();
    try expectNames(&.{ "read", "bash", "edit", "write", "web_fetch" }, bare.active);
}

test "CA1M tools: Pi's defaults plus the extension tools, in registration order" {
    var tools = try selectTools(std.testing.allocator, null, .{}, &ext_all);
    defer tools.deinit();
    try expectNames(&.{ "read", "bash", "edit", "write", "todo_write", "todo_read", "web_fetch" }, tools.active);
    try expectNames(tools.active, tools.mode.order);
    try std.testing.expect(tools.mode.allow == null);
    try std.testing.expectEqual(@as(usize, 0), tools.mode.exclude.len);
    try std.testing.expect(tools.unavailable == null);
}

test "CA1M tools: flags give the allow-list, the exclusions and the refusal" {
    const alloc = std.testing.allocator;
    var listed = try selectTools(alloc, null, .{ .tools_raw = "read, bash", .exclude_raw = "bash" }, &ext_all);
    defer listed.deinit();
    try expectNames(&.{"read"}, listed.active);
    try expectNames(&.{ "read", "bash" }, listed.mode.allow.?);
    try expectNames(&.{"bash"}, listed.mode.exclude);

    var none = try selectTools(alloc, null, .{ .no_tools = true }, &ext_all);
    defer none.deinit();
    try expectNames(&.{}, none.active);
    try std.testing.expect(none.mode.allow != null);
    try std.testing.expectEqual(@as(usize, 0), none.mode.allow.?.len);

    var search = try selectTools(alloc, null, .{ .tools_raw = "read,grep,ls" }, &.{});
    defer search.deinit();
    try std.testing.expect(search.unavailable == null);
    try expectNames(&.{ "read", "grep", "ls" }, search.active);
    var shell = try selectTools(alloc, null, .{ .tools_raw = "powershell" }, &.{});
    defer shell.deinit();
    try std.testing.expect(shell.unavailable == null);
    try expectNames(&.{"powershell"}, shell.active);

    var unknown = try selectTools(alloc, &.{ "read", "nope" }, .{}, &.{});
    defer unknown.deinit();
    try expectNames(&.{"read"}, unknown.active);
    try expectNames(&.{"nope"}, unknown.ignored);
    try std.testing.expect(unknown.unavailable == null);
}

test "pi 1.4.0 tools: getToolListError texts, exactly" {
    // core/settings-manager.js:45-55.
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "tool names cannot be mixed with +name or -name entries",
        toolListError(&.{ "read", "+bash" }, &buf).?,
    );
    try std.testing.expectEqualStrings(
        "+name and -name entries take exact tool names, not patterns: -mcp__*",
        toolListError(&.{ "+read", "-mcp__*" }, &buf).?,
    );
    // Plain names and patterns, or only modifiers, are both valid.
    try std.testing.expect(toolListError(&.{ "read", "bash", "*_fetch" }, &buf) == null);
    try std.testing.expect(toolListError(&.{ "+codemode", "-write" }, &buf) == null);
    try std.testing.expect(toolListError(&.{}, &buf) == null);
    // The selection refuses a list the command line would have reported (core/sdk.js:145-147).
    try std.testing.expectError(error.InvalidToolList, selectTools(std.testing.allocator, null, .{ .tools_raw = "read,+bash" }, &.{}));
}

test "pi 1.4.0 tools: an allowlist matches patterns with *, exact names otherwise" {
    // core/mcp-servers.js:11-27: `*` matches any run of characters, everything else is literal,
    // and the whole name has to match. cli.md: `--tools read,bash,codemode,'mcp__radius__*'`.
    const alloc = std.testing.allocator;
    var tools = try selectTools(alloc, null, .{ .tools_raw = "read,web_*" }, &ext_all);
    defer tools.deinit();
    try expectNames(&.{ "read", "web_fetch" }, tools.active);
    // The pattern itself is not a tool name: it is not reported as ignored.
    try expectNames(&.{}, tools.ignored);

    var suffix = try selectTools(alloc, null, .{ .tools_raw = "*_fetch,todo_*" }, &ext_all);
    defer suffix.deinit();
    // The registry order decides, not the pattern order (agent-session.js:2920-2926).
    try expectNames(&.{ "todo_write", "todo_read", "web_fetch" }, suffix.active);

    // `*` alone keeps every registered tool: the eight builtin definitions in Pi's order, then the
    // extension tools. Every one of the eight has an executor in pz (pi_defs.zig `supported`).
    // The built-in extension tools are registered too, so `*` names them as well
    // (`agent-session.js:2961`: naming or matching a tool activates it).
    var all = try selectTools(alloc, null, .{ .tools_raw = "*" }, &ext_all);
    defer all.deinit();
    try expectNames(&.{ "read", "bash", "powershell", "edit", "write", "grep", "find", "ls", "todo_write", "todo_read", "web_fetch", "tool_search", "codemode" }, all.active);
    try std.testing.expect(all.unavailable == null);
}

test "pi 1.4.0 tools: --exclude-tools takes patterns" {
    // cli/args.js:126-132 stores the list as given; `_excludedTools` is a name matcher
    // (agent-session.js:197).
    const alloc = std.testing.allocator;
    var tools = try selectTools(alloc, null, .{ .exclude_raw = "todo_*,web_*" }, &ext_all);
    defer tools.deinit();
    try expectNames(&.{ "read", "bash", "edit", "write" }, tools.active);
    try expectNames(&.{ "todo_*", "web_*" }, tools.mode.exclude);

    var one = try selectTools(alloc, null, .{ .exclude_raw = "*_fetch" }, &ext_all);
    defer one.deinit();
    try expectNames(&.{ "read", "bash", "edit", "write", "todo_write", "todo_read" }, one.active);

    // A pattern exclusion also applies to an explicitly listed tool.
    var listed = try selectTools(alloc, null, .{ .tools_raw = "read,bash", .exclude_raw = "ba*" }, &ext_all);
    defer listed.deinit();
    try expectNames(&.{"read"}, listed.active);
}

test "pi 1.4.0 tools: a modifiers-only --tools changes the default selection" {
    // cli.md:128: `pi --tools +codemode,-write` keeps the other default tools, enables codemode
    // and disables write. A modifier list is not an allowlist (core/sdk.js:150-158), so the
    // extension tools stay active.
    const alloc = std.testing.allocator;
    var tools = try selectTools(alloc, null, .{ .tools_raw = "+todo_write,-write" }, &ext_all);
    defer tools.deinit();
    try expectNames(&.{ "read", "bash", "edit", "todo_write", "todo_read", "web_fetch" }, tools.active);
    try std.testing.expect(tools.mode.allow == null);

    // With --no-tools the selected names are the whole set (core/sdk.js:153-157).
    var none = try selectTools(alloc, null, .{ .tools_raw = "+todo_write", .no_tools = true }, &ext_all);
    defer none.deinit();
    try expectNames(&.{"todo_write"}, none.active);
    try expectNames(&.{"todo_write"}, none.mode.allow.?);
}

test "pi 1.4.0 settings defaultTools: plain names or modifiers, resolved in order" {
    // settings.md:42,56: plain names replace the defaults; a list of only modifiers changes the
    // inherited selection; "[In one list], plain names form the selection, and +name and -name
    // then apply in order" (core/settings-manager.js:100-103).
    const alloc = std.testing.allocator;
    var swapped = try selectTools(alloc, &.{ "-bash", "+powershell", "+grep" }, .{}, &.{});
    defer swapped.deinit();
    try expectNames(&.{ "read", "edit", "write", "powershell", "grep" }, swapped.active);

    var replaced = try selectTools(alloc, &.{ "read", "grep" }, .{}, &.{});
    defer replaced.deinit();
    try expectNames(&.{ "read", "grep" }, replaced.active);

    var mixed = try selectTools(alloc, &.{ "read", "+bash", "-read" }, .{}, &.{});
    defer mixed.deinit();
    try expectNames(&.{"bash"}, mixed.active);

    // An empty list selects no tool: `resolveDefaultTools([])` is `[]`
    // (settings.md:42 "An empty array disables all built-in tools").
    var empty = try selectTools(alloc, &.{}, .{}, &.{});
    defer empty.deinit();
    try expectNames(&.{}, empty.active);

    // `--tools` with plain names replaces the setting, modifiers apply on top of it
    // (settings.md:60, core/sdk.js:150-152).
    var on_top = try selectTools(alloc, &.{ "-bash", "+powershell" }, .{ .tools_raw = "+grep" }, &.{});
    defer on_top.deinit();
    try expectNames(&.{ "read", "edit", "write", "powershell", "grep" }, on_top.active);
    var replace = try selectTools(alloc, &.{ "-bash", "+powershell" }, .{ .tools_raw = "read" }, &.{});
    defer replace.deinit();
    try expectNames(&.{"read"}, replace.active);
}

test "pi 1.4.0 tools: the name matcher is the pattern language of toolPatternRegExp" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const matcher = try nameMatcher(a, &.{ "read", "mcp__radius__*", "*.fetch", "a.b" });
    try std.testing.expect(matcher.matches("read"));
    try std.testing.expect(!matcher.matches("rea"));
    try std.testing.expect(matcher.matches("mcp__radius__search"));
    try std.testing.expect(matcher.matches("mcp__radius__"));
    try std.testing.expect(!matcher.matches("mcp__other__search"));
    try std.testing.expect(matcher.matches("web.fetch"));
    // `.` is literal, as `toolPatternRegExp` escapes it (`mcp-servers.js:14`).
    try std.testing.expect(matcher.matches("a.b"));
    try std.testing.expect(!matcher.matches("axb"));
    // The pattern is anchored at both ends.
    const anchored = try nameMatcher(a, &.{"x*y"});
    try std.testing.expect(!anchored.matches("xayz"));
}

test "CA1M tools: the extensions a profile enables register todo_write, todo_read, then web_fetch" {
    const alloc = std.testing.allocator;    var resolved: plugin_enable.Resolved = .{ .alloc = alloc, .todo = true };
    defer resolved.deinit();
    resolved.set.enabled[0] = true;
    const both = try extensionTools(alloc, &resolved);
    defer alloc.free(both);
    try expectNames(&.{ "todo_write", "todo_read", "web_fetch" }, both);
    resolved.todo = false;
    const web_only = try extensionTools(alloc, &resolved);
    defer alloc.free(web_only);
    try expectNames(&.{"web_fetch"}, web_only);
    resolved.set.enabled[0] = false;
    const none = try extensionTools(alloc, &resolved);
    defer alloc.free(none);
    try std.testing.expectEqual(@as(usize, 0), none.len);
}

test "P14-SSH tools: a profile that enables ssh_run publishes it beside the other extension tools" {
    const alloc = std.testing.allocator;
    const at = plugin.indexOf("ssh_run").?;
    var resolved: plugin_enable.Resolved = .{ .alloc = alloc, .todo = true };
    defer resolved.deinit();
    resolved.set.enabled[at] = true;
    const names = try extensionTools(alloc, &resolved);
    defer alloc.free(names);
    // Registration order: `ssh_run.ts` sorts after `todo.ts`; `web.ts` is off.
    try expectNames(&.{ "todo_write", "todo_read", "ssh_run" }, names);
    resolved.set.enabled[at] = false;
    const without = try extensionTools(alloc, &resolved);
    defer alloc.free(without);
    try expectNames(&.{ "todo_write", "todo_read" }, without);
}

test "P20 tools: a profile with the pi-subagents package publishes subagent and bg_wait" {
    const alloc = std.testing.allocator;
    const subagent_at = plugin.indexOf("subagent").?;
    const bg_wait_at = plugin.indexOf("bg_wait").?;
    var resolved: plugin_enable.Resolved = .{ .alloc = alloc, .todo = true, .subagents = true };
    defer resolved.deinit();
    resolved.set.enabled[subagent_at] = true;
    resolved.set.enabled[bg_wait_at] = true;
    const names = try extensionTools(alloc, &resolved);
    defer alloc.free(names);
    // The two tools join the extension tools the profile enables.
    try expectNames(&.{ "todo_write", "todo_read", "subagent", "bg_wait" }, names);

    // A profile without the package publishes neither.
    resolved.set.enabled[subagent_at] = false;
    resolved.set.enabled[bg_wait_at] = false;
    const without = try extensionTools(alloc, &resolved);
    defer alloc.free(without);
    try expectNames(&.{ "todo_write", "todo_read" }, without);
}

const memory = @import("../test/pi_memfs.zig");
const MemFs = memory.MemFs;
const FakeEnv = memory.FakeEnv;

fn loadProfile(alloc: Allocator, profile_dir: []const u8, settings: []const u8) !pi_profile.Profile {
    const Reader = struct {
        fn read(_: *anyopaque, _: Allocator, _: []const u8, _: usize) pi_profile.ReadError!?[]u8 {
            return null;
        }
    };
    var marker: u8 = 0;
    return pi_profile.prepare(alloc, .{
        .profile_dir = profile_dir,
        .home_dir = "C:/Users/u",
        .project_dir = "C:/w/proj",
        .settings_json = settings,
    }, .{ .context = &marker, .readFn = Reader.read });
}

fn expectSources(want: []const []const u8, got: []const pi_skills.Source) !void {
    try std.testing.expectEqual(want.len, got.len);
    for (want, got) |expected, actual| try std.testing.expectEqualStrings(expected, actual.path);
}

test "c05b-r2 home personal skills use HOME before homedir with empty fallback" {
    // Pi core/package-manager.js:78-79,1976,2017: process.env.HOME || homedir().
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var mem: MemFs = .{ .entries = &.{
        .{ .path = "C:\\fixture\\home\\.agents\\skills", .dir = true },
        .{ .path = "C:\\fixture\\profile\\.agents\\skills", .dir = true },
    } };
    var profile = try loadProfile(alloc, "C:/fixture/selected", "{}");
    defer profile.deinit();
    for ([_]?[]const u8{ "C:\\fixture\\home", "", null }, 0..) |value, index| {
        const env = FakeEnv{ .pairs = if (value) |home| &.{.{ "HOME", home }} else &.{} };
        const sources = try skillSources(a, .{ .ctx = mem.ctx(), .env = env.env() }, .{
            .cwd = "C:\\fixture\\workspace", .home = "C:\\fixture\\profile", .profile = &profile,
            .trusted = false, .no_context_files = true, .no_skills = false, .active_tools = &.{},
        });
        try expectSources(if (index == 0) &.{"C:\\fixture\\home\\.agents\\skills"} else &.{"C:\\fixture\\profile\\.agents\\skills"}, sources);
    }
}

test "CA1M skills: sources follow Pi's order, project directories need trust" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var mem: MemFs = .{ .entries = &.{
        .{ .path = "C:\\agent\\extra", .dir = true },
        .{ .path = "C:\\agent\\skills", .dir = true },
        .{ .path = "C:\\w\\proj\\.pi\\skills", .dir = true },
        .{ .path = "C:\\w\\.agents\\skills", .dir = true },
        .{ .path = "C:\\w\\.git\\HEAD", .content = "ref: refs/heads/main\n" },
        .{ .path = "C:\\Users\\u\\.agents\\skills", .dir = true },
        .{ .path = "C:\\above\\.agents\\skills", .dir = true },
    } };
    const env = FakeEnv{ .pairs = &.{} };
    const pe: PromptEnv = .{ .ctx = .{ .fs = mem.fs(), .flavor = .win32 }, .env = env.env() };
    var profile = try loadProfile(alloc, "C:/agent", "{\"skills\":[\"extra\"]}");
    defer profile.deinit();
    const req: PromptRequest = .{
        .cwd = "C:\\w\\proj",
        .home = "C:\\Users\\u",
        .profile = &profile,
        .trusted = true,
        .no_context_files = false,
        .no_skills = false,
        .skill_paths = &.{ "rel\\dir", "D:\\abs" },
        .active_tools = &.{},
    };
    // source-derived, oracle pending: package-manager.js:61-66,2077 sorts project auto
    // resources before user settings, then user auto resources; --skill stays last.
    // The git root (C:\w) ends the ancestor walk, so C:\above is not looked at.
    const ordered = try skillSources(a, pe, req);
    try expectSources(&.{
        "C:\\w\\proj\\.pi\\skills",      "C:\\w\\.agents\\skills", "C:\\agent\\extra",       "C:\\agent\\skills",
        "C:\\Users\\u\\.agents\\skills", "C:\\w\\proj\\rel\\dir", "D:\\abs",
    }, ordered);

    const origins = [_]pi_skills.Origin{ .project, .project, .user, .user, .user, .temporary, .temporary };
    for (ordered, origins) |source, origin| try std.testing.expectEqual(origin, source.origin);

    var untrusted = req;
    untrusted.trusted = false;
    try expectSources(&.{ "C:\\agent\\extra", "C:\\agent\\skills", "C:\\Users\\u\\.agents\\skills", "C:\\w\\proj\\rel\\dir", "D:\\abs" }, try skillSources(a, pe, untrusted));

    var off = req;
    off.no_skills = true;
    try expectSources(&.{ "C:\\w\\proj\\rel\\dir", "D:\\abs" }, try skillSources(a, pe, off));

    const modes = try skillSources(a, pe, req);
    try std.testing.expectEqual(pi_skills.Mode.agents, modes[1].mode);
    try std.testing.expectEqual(pi_skills.Mode.pi, modes[2].mode);
    try std.testing.expectEqual(pi_skills.Mode.agents, modes[4].mode);
}

fn tmpRoot(alloc: Allocator, tmp: anytype) ![]u8 {
    const raw = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(raw);
    return pi_context.stripVerbatimAlloc(alloc, raw);
}

// The version pz was checked against: another one adds a warning line to the prompt build (D2).
const package_json = "{\"name\":\"@earendil-works/pi-coding-agent\",\"version\":\"" ++ pi_context.mirrored_version ++ "\"}";
const pkg_root = "C:\\Users\\u\\AppData\\Roaming\\npm\\node_modules\\@earendil-works\\pi-coding-agent";

test "CA1M prompt: context, append text, skills, documentation and the cwd line, in Pi's order" {
    // Combines win32 MemFs context paths with the native on-disk skill loader.
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "profile/skills/demo-skill");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/skills/demo-skill/SKILL.md", .data = "---\nname: demo-skill\ndescription: Demo skill <with> & \"quotes\".\n---\n\nBody.\n" });
    const root = try tmpRoot(alloc, &tmp);
    defer alloc.free(root);
    const profile_dir = try std.fmt.allocPrint(alloc, "{s}\\profile", .{root});
    defer alloc.free(profile_dir);
    const skills_dir = try std.fmt.allocPrint(alloc, "{s}\\skills", .{profile_dir});
    defer alloc.free(skills_dir);
    const global_ctx = try std.fmt.allocPrint(alloc, "{s}\\AGENTS.md", .{profile_dir});
    defer alloc.free(global_ctx);
    const append_file = try std.fmt.allocPrint(alloc, "{s}\\APPEND_SYSTEM.md", .{profile_dir});
    defer alloc.free(append_file);
    const skill_file = try std.fmt.allocPrint(alloc, "{s}\\demo-skill\\SKILL.md", .{skills_dir});
    defer alloc.free(skill_file);
    const profile_forward = try alloc.dupe(u8, profile_dir);
    defer alloc.free(profile_forward);
    for (profile_forward) |*byte| {
        if (byte.* == '\\') byte.* = '/';
    }

    var mem: MemFs = .{ .entries = &.{
        .{ .path = global_ctx, .content = "\u{feff}GLOBAL\n" },
        .{ .path = append_file, .content = "APPEND-FILE" },
        .{ .path = skills_dir, .dir = true },
        .{ .path = "C:\\w\\AGENTS.md", .content = "PARENT" },
        .{ .path = "C:\\w\\proj\\CLAUDE.md", .content = "PROJECT\n" },
        .{ .path = pkg_root ++ "\\package.json", .content = package_json },
    } };
    const env = FakeEnv{ .pairs = &.{.{ "APPDATA", "C:\\Users\\u\\AppData\\Roaming" }} };
    const pe: PromptEnv = .{ .ctx = .{ .fs = mem.fs(), .flavor = .win32 }, .env = env.env() };
    var profile = try loadProfile(alloc, profile_forward, "{}");
    defer profile.deinit();
    var built = try buildPrompt(alloc, pe, .{
        .cwd = "C:\\w\\proj",
        .home = "C:\\Users\\u",
        .profile = &profile,
        .trusted = false,
        .no_context_files = false,
        .no_skills = false,
        .active_tools = &.{ "read", "bash", "edit", "write" },
    });
    defer built.deinit();
    const text = built.text;
    try std.testing.expect(std.mem.startsWith(u8, text, "You are an expert coding assistant operating inside pz, a coding agent for the terminal."));
    try std.testing.expect(std.mem.indexOf(u8, text, "- read: Read file contents\n- bash: Execute bash commands (ls, grep, find, etc.)\n- edit: ") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, pkg_root) == null);
    // Order: template, append text, context files (profile first, then root to cwd), skills, cwd.
    // 1.4.0 wraps each section: `<addendum>…</addendum>` then the
    // `<project_context>` block, `\n\n`-joined. The old flat "APPEND-FILE\n\n
    // Project-specific…" text is the 0.85.1 shape.
    // Order is what this test is for, so assert the sections themselves rather
    // than one joint string: exact joint text differs by BOM and by how the
    // platform renders the profile path.
    const addendum_open = std.mem.indexOf(u8, text, "<addendum>\nAPPEND-FILE\n</addendum>") orelse return error.TestUnexpectedResult;
    const context_open = std.mem.indexOf(u8, text, "<project_context>\nProject-specific instructions and guidelines:") orelse return error.TestUnexpectedResult;
    const append_at = addendum_open;
    try std.testing.expect(addendum_open < context_open);
    const global_at = std.mem.indexOf(u8, text, "<project_instructions path=\"") orelse return error.TestUnexpectedResult;
    try std.testing.expect(append_at < global_at);
    // Same reasoning as the addendum: assert the three context documents, in
    // Pi's order (profile, then root to cwd), inside <project_context>, rather
    // than one joint string whose path rendering differs per platform.
    const ctx_close = std.mem.indexOf(u8, text, "</project_context>") orelse return error.TestUnexpectedResult;
    const at_global = std.mem.indexOf(u8, text, "GLOBAL") orelse return error.TestUnexpectedResult;
    const at_parent = std.mem.indexOf(u8, text, "PARENT") orelse return error.TestUnexpectedResult;
    const at_project = std.mem.indexOf(u8, text, "PROJECT") orelse return error.TestUnexpectedResult;
    try std.testing.expect(at_global < at_parent);
    try std.testing.expect(at_parent < at_project);
    try std.testing.expect(at_project < ctx_close);
    // The skills block is a heading, then the rule, then the load line, so
    // assert the order instead of one joint string. 1.4.0 trims the 0.85.1
    // leading blank line and wraps the block in `<skills>`...`</skills>`
    // (pi_prompt.buildState), so the heading directly follows `<skills>\n`.
    const skills_head_at = std.mem.indexOf(u8, text, "\n\n<skills>\nThe following skills provide specialized instructions for specific tasks.\n") orelse return error.TestUnexpectedResult;
    const skills_read_at = std.mem.indexOf(u8, text, "Use the read tool to load a skill's file when the task matches its description.\n") orelse return error.TestUnexpectedResult;
    try std.testing.expect(ctx_close < skills_head_at);
    try std.testing.expect(skills_head_at < skills_read_at);
    const expected_entry = try std.fmt.allocPrint(alloc, "\nIn {s}:\n- demo-skill: Demo skill &lt;with> & \"quotes\".\n</available_skills>\n</skills>\n\n<cwd>\nC:/w/proj\n</cwd>", .{skills_dir});
    defer alloc.free(expected_entry);
    try std.testing.expect(std.mem.endsWith(u8, text, expected_entry));
    try std.testing.expectEqual(@as(usize, 0), built.warnings.len);
    try std.testing.expectEqual(@as(usize, 3), built.context_files);
    try std.testing.expect(built.system_text);
}

test "CA1M prompt: SYSTEM.md replaces the template even with --no-context-files, and the flag wins" {
    const alloc = std.testing.allocator;
    var mem: MemFs = .{ .entries = &.{
        .{ .path = "C:\\agent\\SYSTEM.md", .content = "SYS-FILE" },
        .{ .path = "C:\\agent\\AGENTS.md", .content = "GLOBAL" },
        .{ .path = "C:\\w\\AGENTS.md", .content = "PARENT" },
    } };
    const env = FakeEnv{ .pairs = &.{} };
    const pe: PromptEnv = .{ .ctx = .{ .fs = mem.fs(), .flavor = .win32 }, .env = env.env() };
    var profile = try loadProfile(alloc, "C:/agent", "{}");
    defer profile.deinit();
    const base: PromptRequest = .{
        .cwd = "C:\\w\\proj",
        .home = null,
        .profile = &profile,
        .trusted = false,
        .no_context_files = true,
        .no_skills = true,
        .active_tools = &.{ "read", "bash", "edit", "write" },
    };
    var from_file = try buildPrompt(alloc, pe, base);
    defer from_file.deinit();
    // 1.4.0: preamble then the cwd section, joined by a blank line; no context file is loaded.
    try std.testing.expectEqualStrings("SYS-FILE\n\n<cwd>\nC:/w/proj\n</cwd>", from_file.text);
    try std.testing.expectEqualStrings("SYS-FILE", from_file.state.get("preamble").?);
    try std.testing.expectEqualStrings("<cwd>\nC:/w/proj\n</cwd>", from_file.state.get("cwd").?);
    try std.testing.expectEqual(@as(usize, 0), from_file.context_files);
    try std.testing.expect(from_file.system_text);

    var flagged_req = base;
    flagged_req.system_prompt = "FLAG TEXT";
    flagged_req.append_system_prompts = &.{ "one", "two" };
    flagged_req.no_context_files = false;
    var flagged = try buildPrompt(alloc, pe, flagged_req);
    defer flagged.deinit();
    try std.testing.expect(std.mem.startsWith(u8, flagged.text, "FLAG TEXT\n\n<addendum>\none\n\ntwo\n</addendum>\n\n<project_context>\nProject-specific instructions and guidelines:\n\n<project_instructions path=\"C:\\agent\\AGENTS.md\">\nGLOBAL\n"));
    try std.testing.expect(std.mem.endsWith(u8, flagged.text, "</project_instructions>\n</project_context>\n\n<cwd>\nC:/w/proj\n</cwd>"));
    try std.testing.expectEqualStrings("<addendum>\none\n\ntwo\n</addendum>", flagged.state.get("addendum").?);
}

test "CA1M prompt: tools without a snippet are not listed, and no Pi install is needed" {
    const alloc = std.testing.allocator;
    var mem: MemFs = .{ .entries = &.{} };
    const env = FakeEnv{ .pairs = &.{} };
    const pe: PromptEnv = .{ .ctx = .{ .fs = mem.fs(), .flavor = .win32 }, .env = env.env() };
    var profile = try loadProfile(alloc, "C:/agent", "{}");
    defer profile.deinit();
    var built = try buildPrompt(alloc, pe, .{
        .cwd = "C:\\w",
        .home = null,
        .profile = &profile,
        .trusted = false,
        .no_context_files = true,
        .no_skills = true,
        .active_tools = &.{ "read", "todo_write", "web_fetch", "tool_search" },
    });
    defer built.deinit();
    try std.testing.expect(std.mem.indexOf(u8, built.text, "- read: Read file contents\n- tool_search: Search for tools that are not loaded yet and load the matches\n\nIn addition to the tools above") != null);
    // Pi's `tool_search` carries a prompt snippet, so the model is told the tool
    // exists (`extensions/tool-search/tool.js:170`).
    try std.testing.expect(std.mem.indexOf(u8, built.text, "todo_write") == null);
    try std.testing.expect(std.mem.indexOf(u8, built.text, "Pi documentation") == null);
    try std.testing.expect(built.state.get("docs") != null);
    try std.testing.expect(std.mem.endsWith(u8, built.text, "\n\n<cwd>\nC:/w\n</cwd>"));
    try std.testing.expectEqual(@as(usize, 0), built.context_files);
    try std.testing.expect(!built.system_text);
}

test "interactive Pi ask follows inherited defaults, selections and tool filters" {
    const Case = struct {
        flags: ToolFlags = .{ .interactive_ask = true },
        profile: ?[]const []const u8 = null,
        expected: []const []const u8,
    };
    const cases = [_]Case{
        .{ .expected = &.{ "read", "bash", "edit", "write", "ask" } },
        .{ .profile = &.{"-bash"}, .expected = &.{ "read", "edit", "write", "ask" } },
        .{ .profile = &.{"-ask"}, .expected = &default_tool_names },
        .{ .profile = &.{}, .expected = &.{} },
        .{ .profile = &.{"read"}, .expected = &.{"read"} },
        .{ .flags = .{ .interactive_ask = true, .tools_raw = "ask" }, .profile = &.{"read"}, .expected = &.{"ask"} },
        .{ .flags = .{ .interactive_ask = true, .tools_raw = "ask", .exclude_raw = "as*" }, .expected = &.{} },
        .{ .flags = .{ .interactive_ask = true, .tools_raw = "ask", .no_tools = true }, .expected = &.{} },
        .{ .flags = .{ .interactive_ask = true, .tools_raw = "ask", .no_builtin_tools = true }, .expected = &.{} },
        .{ .flags = .{}, .expected = &default_tool_names },
        .{ .flags = .{ .tools_raw = "ask" }, .expected = &.{} },
    };
    for (cases) |case| {
        var selection = try selectTools(std.testing.allocator, case.profile, case.flags, &.{});
        defer selection.deinit();
        try expectNames(case.expected, selection.active);
    }
}
