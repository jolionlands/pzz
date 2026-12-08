//! Row P20, part C (`P20-C`): the watchdog settings, model selection and
//! warning text of the owner's `pi-subagents` 0.73.1 package
//! (`src/watchdog/settings.js`, `model-selection.js`, `warning-format.js`,
//! `render.js`).
//!
//! The settings are read from three layers, each a patch over the one before
//! (`resolveWatchdogConfig`, `settings.js:442-475`): the user's
//! `<agent dir>/settings.json`, the project's `.pi/settings.json`, and the
//! session's own override. The patches are JSON, checked field by field with
//! the package's error texts, and merged the way `deepMerge` merges them.
const std = @import("std");
const iog = @import("iog");
const paths = @import("subagent_paths.zig");
const prof = @import("subagent_profiles.zig");
const cost = @import("subagent_cost.zig");

const Allocator = std.mem.Allocator;
const Json = std.json.Value;

pub const Error = Allocator.Error;

pub const thinking_levels = prof.thinking_levels;

// ---------------------------------------------------------------------------
// The configuration
// ---------------------------------------------------------------------------

/// A `thinking` setting: unset, `false` (off), or a level.
pub const Thinking = union(enum) {
    unset,
    off,
    level: []const u8,

    pub fn label(self: Thinking) []const u8 {
        return switch (self) {
            .unset => "inherit",
            .off => "off",
            .level => |l| l,
        };
    }
};

pub const Endpoint = struct {
    enabled: bool = false,
    model: ?[]const u8 = null,
    thinking: Thinking = .unset,
};

pub const ChildOverride = struct {
    agent: []const u8,
    enabled: ?bool = null,
    model: ?[]const u8 = null,
    thinking: Thinking = .unset,
};

pub const Children = struct {
    enabled: bool = false,
    model: ?[]const u8 = null,
    thinking: Thinking = .unset,
    tail_timeout_ms: u64 = 120_000,
    overrides: []const ChildOverride = &.{},
};

pub const RoleRule = struct {
    agent: []const u8,
    allow: []const []const u8 = &.{},
    deny: []const []const u8 = &.{},
    note: ?[]const u8 = null,
};

pub const Rules = struct {
    block: bool = false,
    role_models: []const RoleRule = &.{},
};

pub const Severity = enum { concern, blocker };

/// `DEFAULT_WATCHDOG_CONFIG` (`settings.js:6-35`).
pub const Config = struct {
    enabled: bool = false,
    clarification: bool = false,
    agent_end_timeout_ms: u64 = 30_000,
    severity_threshold: Severity = .concern,
    max_warnings: ?u64 = null,
    guidance_watchdog_md: bool = true,
    stalemate_repeats: u64 = 3,
    scope_enabled: bool = true,
    cadence_every: ?u64 = null,
    main: Endpoint = .{},
    children: Children = .{},
    lsp_enabled: bool = true,
    lsp_timeout_ms: u64 = 3_000,
    rules: ?Rules = null,
};

pub const ConfigError = struct {
    scope: []const u8,
    path: ?[]const u8 = null,
    message: []const u8,
};

pub const SourceInfo = struct {
    scope: []const u8,
    path: ?[]const u8 = null,
    exists: bool,
};

pub const Resolved = struct {
    ok: bool,
    config: Config,
    errors: []const ConfigError,
    sources: []const SourceInfo,
};

// ---------------------------------------------------------------------------
// Checking a patch (`settings.js:70-262`)
// ---------------------------------------------------------------------------

const Meta = struct { scope: []const u8, path: ?[]const u8 = null };

const Fail = error{ Invalid, OutOfMemory };

const Parser = struct {
    a: Allocator,
    meta: Meta,
    message: []const u8 = "",

    fn source(self: *Parser) Error![]const u8 {
        if (self.meta.path) |p| return std.fmt.allocPrint(self.a, "'{s}'", .{p});
        return "session override";
    }

    fn invalid(self: *Parser, field: []const u8, expected: []const u8) Fail {
        const name = try self.source();
        self.message = try std.fmt.allocPrint(self.a, "Watchdog settings in {s} have invalid '{s}'; expected {s}.", .{ name, field, expected });
        return error.Invalid;
    }

    fn unknown(self: *Parser, field: []const u8) Fail {
        const name = try self.source();
        self.message = try std.fmt.allocPrint(self.a, "Watchdog settings in {s} have unknown field '{s}'.", .{ name, field });
        return error.Invalid;
    }

    fn known(self: *Parser, input: std.json.ObjectMap, allowed: []const []const u8, prefix: []const u8) Fail!void {
        var it = input.iterator();
        while (it.next()) |entry| {
            var ok = false;
            for (allowed) |name| {
                if (std.mem.eql(u8, name, entry.key_ptr.*)) ok = true;
            }
            if (!ok) return self.unknown(try std.fmt.allocPrint(self.a, "{s}.{s}", .{ prefix, entry.key_ptr.* }));
        }
    }

    fn object(self: *Parser, value: Json, field: []const u8) Fail!std.json.ObjectMap {
        if (value == .object) return value.object;
        return self.invalid(field, "an object");
    }

    fn boolean(self: *Parser, value: Json, field: []const u8) Fail!Json {
        if (value == .bool) return value;
        return self.invalid(field, "a boolean");
    }

    fn nonEmpty(self: *Parser, value: Json, field: []const u8) Fail!Json {
        if (value == .string) {
            const t = std.mem.trim(u8, value.string, " \t\r\n");
            if (t.len != 0) return .{ .string = t };
        }
        return self.invalid(field, "a non-empty string");
    }

    fn thinking(self: *Parser, value: Json, field: []const u8) Fail!Json {
        if (value == .bool and !value.bool) return value;
        if (value == .string) {
            for (thinking_levels) |level| {
                if (std.mem.eql(u8, level, value.string)) return value;
            }
        }
        return self.invalid(field, "'off' or 'minimal' or 'low' or 'medium' or 'high' or 'xhigh' or 'max' or false");
    }

    /// `parseInteger`: a number that is an integer and passes `min`.
    fn integer(self: *Parser, value: Json, field: []const u8, expected: []const u8, min: i64) Fail!Json {
        const n: ?i64 = switch (value) {
            .integer => |i| i,
            .float => |f| if (@floor(f) == f and @abs(f) < 9.0e15) @as(i64, @intFromFloat(f)) else null,
            else => null,
        };
        if (n) |v| {
            if (v >= min) return .{ .integer = v };
        }
        return self.invalid(field, expected);
    }

    fn cadence(self: *Parser, value: Json, field: []const u8) Fail!Json {
        const input = try self.object(value, field);
        try self.known(input, &.{"everyNTools"}, field);
        var out: std.json.ObjectMap = .empty;
        if (input.get("everyNTools")) |v| {
            const path = try std.fmt.allocPrint(self.a, "{s}.everyNTools", .{field});
            try out.put(self.a, "everyNTools", if (v == .null) v else try self.integer(v, path, "null or an integer >= 5", 5));
        }
        return .{ .object = out };
    }

    fn endpoint(self: *Parser, value: Json, field: []const u8, allowed: []const []const u8) Fail!Json {
        const input = try self.object(value, field);
        try self.known(input, allowed, field);
        var out: std.json.ObjectMap = .empty;
        for ([_][]const u8{ "enabled", "model", "thinking" }) |key| {
            const v = input.get(key) orelse continue;
            const path = try std.fmt.allocPrint(self.a, "{s}.{s}", .{ field, key });
            const parsed = if (std.mem.eql(u8, key, "enabled")) try self.boolean(v, path) else if (std.mem.eql(u8, key, "model")) try self.nonEmpty(v, path) else try self.thinking(v, path);
            try out.put(self.a, key, parsed);
        }
        return .{ .object = out };
    }

    fn children(self: *Parser, value: Json, field: []const u8) Fail!Json {
        const input = try self.object(value, field);
        try self.known(input, &.{ "enabled", "model", "thinking", "watchdogTailTimeoutMs", "cadence", "overrides" }, field);
        var out: std.json.ObjectMap = .empty;
        for ([_][]const u8{ "enabled", "model", "thinking" }) |key| {
            const v = input.get(key) orelse continue;
            const path = try std.fmt.allocPrint(self.a, "{s}.{s}", .{ field, key });
            const parsed = if (std.mem.eql(u8, key, "enabled")) try self.boolean(v, path) else if (std.mem.eql(u8, key, "model")) try self.nonEmpty(v, path) else try self.thinking(v, path);
            try out.put(self.a, key, parsed);
        }
        if (input.get("watchdogTailTimeoutMs")) |v| {
            const path = try std.fmt.allocPrint(self.a, "{s}.watchdogTailTimeoutMs", .{field});
            try out.put(self.a, "watchdogTailTimeoutMs", try self.integer(v, path, "a positive integer", 1));
        }
        if (input.get("cadence")) |v| try out.put(self.a, "cadence", try self.cadence(v, try std.fmt.allocPrint(self.a, "{s}.cadence", .{field})));
        if (input.get("overrides")) |v| {
            const path = try std.fmt.allocPrint(self.a, "{s}.overrides", .{field});
            const overrides = try self.object(v, path);
            var merged_overrides: std.json.ObjectMap = .empty;
            var it = overrides.iterator();
            while (it.next()) |entry| {
                const agent = entry.key_ptr.*;
                if (std.mem.trim(u8, agent, " \t\r\n").len == 0) return self.invalid(path, "agent names to be non-empty");
                const one = try std.fmt.allocPrint(self.a, "{s}.{s}", .{ path, agent });
                const body = try self.object(entry.value_ptr.*, one);
                try self.known(body, &.{ "enabled", "model", "thinking", "cadence" }, one);
                var item: std.json.ObjectMap = .empty;
                for ([_][]const u8{ "enabled", "model", "thinking" }) |key| {
                    const x = body.get(key) orelse continue;
                    const xp = try std.fmt.allocPrint(self.a, "{s}.{s}", .{ one, key });
                    const parsed = if (std.mem.eql(u8, key, "enabled")) try self.boolean(x, xp) else if (std.mem.eql(u8, key, "model")) try self.nonEmpty(x, xp) else try self.thinking(x, xp);
                    try item.put(self.a, key, parsed);
                }
                if (body.get("cadence")) |x| try item.put(self.a, "cadence", try self.cadence(x, try std.fmt.allocPrint(self.a, "{s}.cadence", .{one})));
                try merged_overrides.put(self.a, agent, .{ .object = item });
            }
            try out.put(self.a, "overrides", .{ .object = merged_overrides });
        }
        return .{ .object = out };
    }

    fn stringList(self: *Parser, value: Json, field: []const u8) Fail!Json {
        const expected = "an array of non-empty strings";
        if (value != .array) return self.invalid(field, expected);
        var out = std.json.Array.init(self.a);
        for (value.array.items) |item| {
            if (item != .string) return self.invalid(field, expected);
            const t = std.mem.trim(u8, item.string, " \t\r\n");
            if (t.len == 0) return self.invalid(field, expected);
            try out.append(.{ .string = t });
        }
        return .{ .array = out };
    }

    fn rules(self: *Parser, value: Json, field: []const u8) Fail!Json {
        const input = try self.object(value, field);
        try self.known(input, &.{ "action", "roleModels" }, field);
        var out: std.json.ObjectMap = .empty;
        try out.put(self.a, "action", .{ .string = "warn" });
        var role_models: std.json.ObjectMap = .empty;
        if (input.get("action")) |v| {
            const path = try std.fmt.allocPrint(self.a, "{s}.action", .{field});
            if (v == .string and (std.mem.eql(u8, v.string, "warn") or std.mem.eql(u8, v.string, "block"))) {
                try out.put(self.a, "action", v);
            } else return self.invalid(path, "'warn' or 'block'");
        }
        if (input.get("roleModels")) |v| {
            const path = try std.fmt.allocPrint(self.a, "{s}.roleModels", .{field});
            const models = try self.object(v, path);
            var it = models.iterator();
            while (it.next()) |entry| {
                const agent = entry.key_ptr.*;
                if (std.mem.trim(u8, agent, " \t\r\n").len == 0) return self.invalid(path, "agent names to be non-empty");
                const one = try std.fmt.allocPrint(self.a, "{s}.{s}", .{ path, agent });
                const body = try self.object(entry.value_ptr.*, one);
                try self.known(body, &.{ "allow", "deny", "note" }, one);
                var rule: std.json.ObjectMap = .empty;
                if (body.get("allow")) |x| try rule.put(self.a, "allow", try self.stringList(x, try std.fmt.allocPrint(self.a, "{s}.allow", .{one})));
                if (body.get("deny")) |x| try rule.put(self.a, "deny", try self.stringList(x, try std.fmt.allocPrint(self.a, "{s}.deny", .{one})));
                if (body.get("note")) |x| try rule.put(self.a, "note", try self.nonEmpty(x, try std.fmt.allocPrint(self.a, "{s}.note", .{one})));
                try role_models.put(self.a, agent, .{ .object = rule });
            }
        }
        try out.put(self.a, "roleModels", .{ .object = role_models });
        return .{ .object = out };
    }

    fn lsp(self: *Parser, value: Json, field: []const u8) Fail!Json {
        const input = try self.object(value, field);
        try self.known(input, &.{ "enabled", "timeoutMs", "maxFiles", "maxDiagnostics" }, field);
        var out: std.json.ObjectMap = .empty;
        if (input.get("enabled")) |v| try out.put(self.a, "enabled", try self.boolean(v, try std.fmt.allocPrint(self.a, "{s}.enabled", .{field})));
        if (input.get("timeoutMs")) |v| try out.put(self.a, "timeoutMs", try self.integer(v, try std.fmt.allocPrint(self.a, "{s}.timeoutMs", .{field}), "a positive integer", 1));
        if (input.get("maxFiles")) |v| try out.put(self.a, "maxFiles", try self.integer(v, try std.fmt.allocPrint(self.a, "{s}.maxFiles", .{field}), "a positive integer", 1));
        if (input.get("maxDiagnostics")) |v| try out.put(self.a, "maxDiagnostics", try self.integer(v, try std.fmt.allocPrint(self.a, "{s}.maxDiagnostics", .{field}), "a non-negative integer", 0));
        return .{ .object = out };
    }

    /// `parseWatchdogPatch` (`settings.js:215-247`).
    fn patch(self: *Parser, value: Json, field: []const u8) Fail!Json {
        const input = try self.object(value, field);
        try self.known(input, &.{ "enabled", "clarification", "agentEndTimeoutMs", "severityThreshold", "maxWarnings", "guidance", "stalemateRepeats", "scope", "cadence", "main", "children", "lsp", "rules" }, field);
        var out: std.json.ObjectMap = .empty;
        if (input.get("enabled")) |v| try out.put(self.a, "enabled", try self.boolean(v, try std.fmt.allocPrint(self.a, "{s}.enabled", .{field})));
        if (input.get("clarification")) |v| try out.put(self.a, "clarification", try self.boolean(v, try std.fmt.allocPrint(self.a, "{s}.clarification", .{field})));
        if (input.get("agentEndTimeoutMs")) |v| try out.put(self.a, "agentEndTimeoutMs", try self.integer(v, try std.fmt.allocPrint(self.a, "{s}.agentEndTimeoutMs", .{field}), "a positive integer", 1));
        if (input.get("severityThreshold")) |v| {
            const path = try std.fmt.allocPrint(self.a, "{s}.severityThreshold", .{field});
            if (v == .string and (std.mem.eql(u8, v.string, "concern") or std.mem.eql(u8, v.string, "blocker"))) {
                try out.put(self.a, "severityThreshold", v);
            } else return self.invalid(path, "'concern' or 'blocker'");
        }
        if (input.get("maxWarnings")) |v| {
            const path = try std.fmt.allocPrint(self.a, "{s}.maxWarnings", .{field});
            try out.put(self.a, "maxWarnings", if (v == .null) v else try self.integer(v, path, "null or a non-negative integer", 0));
        }
        if (input.get("guidance")) |v| {
            const path = try std.fmt.allocPrint(self.a, "{s}.guidance", .{field});
            const body = try self.object(v, path);
            try self.known(body, &.{"watchdogMd"}, path);
            var g: std.json.ObjectMap = .empty;
            if (body.get("watchdogMd")) |x| try g.put(self.a, "watchdogMd", try self.boolean(x, try std.fmt.allocPrint(self.a, "{s}.watchdogMd", .{path})));
            try out.put(self.a, "guidance", .{ .object = g });
        }
        if (input.get("stalemateRepeats")) |v| try out.put(self.a, "stalemateRepeats", try self.integer(v, try std.fmt.allocPrint(self.a, "{s}.stalemateRepeats", .{field}), "a positive integer", 1));
        if (input.get("scope")) |v| {
            const path = try std.fmt.allocPrint(self.a, "{s}.scope", .{field});
            const body = try self.object(v, path);
            try self.known(body, &.{"enabled"}, path);
            var g: std.json.ObjectMap = .empty;
            if (body.get("enabled")) |x| try g.put(self.a, "enabled", try self.boolean(x, try std.fmt.allocPrint(self.a, "{s}.enabled", .{path})));
            try out.put(self.a, "scope", .{ .object = g });
        }
        if (input.get("cadence")) |v| try out.put(self.a, "cadence", try self.cadence(v, try std.fmt.allocPrint(self.a, "{s}.cadence", .{field})));
        if (input.get("main")) |v| try out.put(self.a, "main", try self.endpoint(v, try std.fmt.allocPrint(self.a, "{s}.main", .{field}), &.{ "enabled", "model", "thinking" }));
        if (input.get("children")) |v| try out.put(self.a, "children", try self.children(v, try std.fmt.allocPrint(self.a, "{s}.children", .{field})));
        if (input.get("lsp")) |v| try out.put(self.a, "lsp", try self.lsp(v, try std.fmt.allocPrint(self.a, "{s}.lsp", .{field})));
        if (input.get("rules")) |v| try out.put(self.a, "rules", try self.rules(v, try std.fmt.allocPrint(self.a, "{s}.rules", .{field})));
        return .{ .object = out };
    }

    /// `parseSettingsObject` (`settings.js:248-256`).
    fn settings(self: *Parser, root: std.json.ObjectMap) Fail!Json {
        const subagents = root.get("subagents") orelse return .{ .object = .empty };
        const body = try self.object(subagents, "subagents");
        const watchdog = body.get("watchdog") orelse return .{ .object = .empty };
        return self.patch(watchdog, "subagents.watchdog");
    }
};

/// `deepMerge` (`settings.js:339-345`): objects merge, anything else replaces.
fn deepMerge(a: Allocator, base: std.json.ObjectMap, patch: std.json.ObjectMap) Error!std.json.ObjectMap {
    var out: std.json.ObjectMap = .empty;
    var it = base.iterator();
    while (it.next()) |entry| try out.put(a, entry.key_ptr.*, entry.value_ptr.*);
    var pit = patch.iterator();
    while (pit.next()) |entry| {
        if (out.get(entry.key_ptr.*)) |current| {
            if (current == .object and entry.value_ptr.* == .object) {
                try out.put(a, entry.key_ptr.*, .{ .object = try deepMerge(a, current.object, entry.value_ptr.object) });
                continue;
            }
        }
        try out.put(a, entry.key_ptr.*, entry.value_ptr.*);
    }
    return out;
}

fn getObj(map: std.json.ObjectMap, key: []const u8) ?std.json.ObjectMap {
    const v = map.get(key) orelse return null;
    return if (v == .object) v.object else null;
}

fn getBool(map: std.json.ObjectMap, key: []const u8) ?bool {
    const v = map.get(key) orelse return null;
    return if (v == .bool) v.bool else null;
}

fn getInt(map: std.json.ObjectMap, key: []const u8) ?u64 {
    const v = map.get(key) orelse return null;
    return if (v == .integer and v.integer >= 0) @intCast(v.integer) else null;
}

fn getStr(map: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = map.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn getThinking(map: std.json.ObjectMap, key: []const u8) Thinking {
    const v = map.get(key) orelse return .unset;
    if (v == .bool) return .off;
    if (v == .string) return .{ .level = v.string };
    return .unset;
}

fn strings(a: Allocator, map: std.json.ObjectMap, key: []const u8) Error![]const []const u8 {
    const v = map.get(key) orelse return &.{};
    if (v != .array) return &.{};
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    for (v.array.items) |item| {
        if (item == .string) try out.append(a, item.string);
    }
    return out.toOwnedSlice(a);
}

/// `resolvePatch` (`settings.js:346-351`): the defaults under the merged patch.
fn configFromPatch(a: Allocator, patch: std.json.ObjectMap) Error!Config {
    var c = Config{};
    c.enabled = getBool(patch, "enabled") orelse false;
    c.clarification = getBool(patch, "clarification") orelse false;
    c.agent_end_timeout_ms = getInt(patch, "agentEndTimeoutMs") orelse c.agent_end_timeout_ms;
    if (getStr(patch, "severityThreshold")) |t| c.severity_threshold = if (std.mem.eql(u8, t, "blocker")) .blocker else .concern;
    if (patch.get("maxWarnings")) |v| c.max_warnings = if (v == .integer and v.integer >= 0) @intCast(v.integer) else null;
    if (getObj(patch, "guidance")) |g| c.guidance_watchdog_md = getBool(g, "watchdogMd") orelse true;
    c.stalemate_repeats = getInt(patch, "stalemateRepeats") orelse c.stalemate_repeats;
    if (getObj(patch, "scope")) |s| c.scope_enabled = getBool(s, "enabled") orelse true;
    if (getObj(patch, "cadence")) |s| {
        if (s.get("everyNTools")) |v| c.cadence_every = if (v == .integer and v.integer >= 0) @intCast(v.integer) else null;
    }
    c.main.enabled = c.enabled;
    if (getObj(patch, "main")) |m| {
        c.main.enabled = getBool(m, "enabled") orelse c.enabled;
        c.main.model = getStr(m, "model");
        c.main.thinking = getThinking(m, "thinking");
    }
    if (getObj(patch, "children")) |ch| {
        c.children.enabled = getBool(ch, "enabled") orelse false;
        c.children.model = getStr(ch, "model");
        c.children.thinking = getThinking(ch, "thinking");
        c.children.tail_timeout_ms = getInt(ch, "watchdogTailTimeoutMs") orelse c.children.tail_timeout_ms;
        if (getObj(ch, "overrides")) |overrides| {
            var list: std.ArrayListUnmanaged(ChildOverride) = .empty;
            var it = overrides.iterator();
            while (it.next()) |entry| {
                const body = if (entry.value_ptr.* == .object) entry.value_ptr.object else continue;
                try list.append(a, .{ .agent = entry.key_ptr.*, .enabled = getBool(body, "enabled"), .model = getStr(body, "model"), .thinking = getThinking(body, "thinking") });
            }
            c.children.overrides = try list.toOwnedSlice(a);
        }
    }
    if (getObj(patch, "lsp")) |l| {
        c.lsp_enabled = getBool(l, "enabled") orelse true;
        c.lsp_timeout_ms = getInt(l, "timeoutMs") orelse c.lsp_timeout_ms;
    }
    if (getObj(patch, "rules")) |r| {
        var rules = Rules{ .block = if (getStr(r, "action")) |x| std.mem.eql(u8, x, "block") else false };
        if (getObj(r, "roleModels")) |models| {
            var list: std.ArrayListUnmanaged(RoleRule) = .empty;
            var it = models.iterator();
            while (it.next()) |entry| {
                const body = if (entry.value_ptr.* == .object) entry.value_ptr.object else continue;
                try list.append(a, .{ .agent = entry.key_ptr.*, .allow = try strings(a, body, "allow"), .deny = try strings(a, body, "deny"), .note = getStr(body, "note") });
            }
            rules.role_models = try list.toOwnedSlice(a);
        }
        c.rules = rules;
    }
    return c;
}

fn isDirectory(path: []const u8) bool {
    const stat = std.Io.Dir.cwd().statFile(iog.get(), path, .{}) catch return false;
    return stat.kind == .directory;
}

/// `getProjectSettingsPath` (`settings.js:325-338`): the nearest directory,
/// from the cwd up, that holds a `.pi` or an `.agents` directory.
pub fn projectSettingsPath(a: Allocator, cwd: []const u8) Error!?[]u8 {
    var dir: []const u8 = cwd;
    while (true) {
        const pi_dir = try std.fs.path.join(a, &.{ dir, ".pi" });
        const agents_dir = try std.fs.path.join(a, &.{ dir, ".agents" });
        if (isDirectory(pi_dir) or isDirectory(agents_dir)) return try std.fs.path.join(a, &.{ pi_dir, "settings.json" });
        const parent = std.fs.path.dirname(dir) orelse return null;
        if (std.mem.eql(u8, parent, dir)) return null;
        dir = parent;
    }
}

/// The user's settings file (`getUserSettingsPath`, `settings.js:318-320`).
pub fn userSettingsPath(a: Allocator, agent_dir: []const u8) Error![]u8 {
    return std.fs.path.join(a, &.{ agent_dir, "settings.json" });
}

const SettingsFile = union(enum) { ok: std.json.ObjectMap, err: []const u8 };

/// `readSettingsFileStrict` (`settings.js:271-295`): a missing file is `{}`.
fn readSettingsStrict(a: Allocator, path: []const u8) Error!SettingsFile {
    if (!iog.pathExistsAbsolute(path)) return .{ .ok = .empty };
    const file = iog.openFileAbsolute(path, .{ .mode = .read_only }) catch |err|
        return .{ .err = try std.fmt.allocPrint(a, "Failed to read settings file '{s}': {s}", .{ path, @errorName(err) }) };
    defer iog.close(file);
    const bytes = iog.readFileAllocHandle(a, file, 16 * 1024 * 1024) catch |err|
        return .{ .err = try std.fmt.allocPrint(a, "Failed to read settings file '{s}': {s}", .{ path, @errorName(err) }) };
    const parsed = std.json.parseFromSlice(Json, a, bytes, .{ .allocate = .alloc_always }) catch |err|
        return .{ .err = try std.fmt.allocPrint(a, "Failed to parse settings file '{s}': {s}", .{ path, @errorName(err) }) };
    if (parsed.value != .object) return .{ .err = try std.fmt.allocPrint(a, "Settings file '{s}' must contain a JSON object.", .{path}) };
    return .{ .ok = parsed.value.object };
}

const PatchResult = union(enum) { ok: std.json.ObjectMap, err: []const u8 };

fn patchOf(a: Allocator, root: std.json.ObjectMap, meta: Meta) Error!PatchResult {
    var parser = Parser{ .a = a, .meta = meta };
    const parsed = parser.settings(root) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => return .{ .err = parser.message },
    };
    return .{ .ok = parsed.object };
}

/// `resolveWatchdogConfig` (`settings.js:442-475`). `session` is the session's
/// override as a `subagents.watchdog` patch.
pub fn resolve(a: Allocator, agent_dir: []const u8, cwd: []const u8, session: ?std.json.ObjectMap) Error!Resolved {
    var sources: std.ArrayListUnmanaged(SourceInfo) = .empty;
    var errors: std.ArrayListUnmanaged(ConfigError) = .empty;
    var merged: std.json.ObjectMap = .empty;
    const user_path = try userSettingsPath(a, agent_dir);
    const project_path = try projectSettingsPath(a, cwd);
    const specs = [_]struct { scope: []const u8, path: ?[]const u8 }{ .{ .scope = "user", .path = user_path }, .{ .scope = "project", .path = project_path } };
    for (specs) |spec| {
        const path = spec.path orelse continue;
        try sources.append(a, .{ .scope = spec.scope, .path = path, .exists = iog.pathExistsAbsolute(path) });
        const file = try readSettingsStrict(a, path);
        switch (file) {
            .err => |message| try errors.append(a, .{ .scope = spec.scope, .path = path, .message = message }),
            .ok => |root| switch (try patchOf(a, root, .{ .scope = spec.scope, .path = path })) {
                .err => |message| try errors.append(a, .{ .scope = spec.scope, .path = path, .message = message }),
                .ok => |p| merged = try deepMerge(a, merged, p),
            },
        }
    }
    if (session) |override| {
        try sources.append(a, .{ .scope = "session", .exists = true });
        var parser = Parser{ .a = a, .meta = .{ .scope = "session" } };
        if (parser.patch(.{ .object = override }, "subagents.watchdog")) |p| {
            merged = try deepMerge(a, merged, p.object);
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Invalid => try errors.append(a, .{ .scope = "session", .message = parser.message }),
        }
    }
    const ok = errors.items.len == 0;
    return .{
        .ok = ok,
        .config = if (ok) try configFromPatch(a, merged) else Config{},
        .errors = try errors.toOwnedSlice(a),
        .sources = try sources.toOwnedSlice(a),
    };
}

// ---------------------------------------------------------------------------
// Writing the user's settings (`settings.js:352-385`)
// ---------------------------------------------------------------------------

pub const WriteResult = union(enum) { ok: []const u8, err: []const u8 };

/// `ensureObjectField`: the child object, created when missing.
fn ensureObject(a: Allocator, parent: *std.json.ObjectMap, key: []const u8, field: []const u8, meta: Meta) Error!union(enum) { ok: *std.json.ObjectMap, err: []const u8 } {
    if (parent.getPtr(key)) |existing| {
        if (existing.* != .object) {
            var parser = Parser{ .a = a, .meta = meta };
            _ = parser.invalid(field, "an object") catch {};
            return .{ .err = parser.message };
        }
        return .{ .ok = &existing.object };
    }
    try parent.put(a, key, .{ .object = .empty });
    return .{ .ok = &parent.getPtr(key).?.object };
}

fn saveSettings(a: Allocator, path: []const u8, root: std.json.ObjectMap) WriteResult {
    const bytes = cost.jsonStringify(a, .{ .object = root }, 2) catch return .{ .err = "out of memory" };
    if (std.fs.path.dirname(path)) |dir| iog.makePath(std.Io.Dir.cwd(), dir) catch {};
    const file = iog.createFileAbsolute(path, .{ .truncate = true }) catch |err| return .{ .err = @errorName(err) };
    defer iog.close(file);
    iog.fileWriteAll(file, bytes) catch |err| return .{ .err = @errorName(err) };
    return .{ .ok = path };
}

/// One field of a model setting: left alone, removed, or set.
pub const Change = union(enum) { keep, remove, set: []const u8, set_off };

/// `writeUserWatchdogEnabled` (`settings.js:355-362`).
pub fn writeUserEnabled(a: Allocator, agent_dir: []const u8, enabled: bool) Error!WriteResult {
    const path = try userSettingsPath(a, agent_dir);
    return writeUser(a, path, .{ .enabled = enabled });
}

const Edit = struct {
    enabled: ?bool = null,
    model: Change = .keep,
    thinking: Change = .keep,
};

fn writeUser(a: Allocator, path: []const u8, edit: Edit) Error!WriteResult {
    const meta = Meta{ .scope = "user", .path = path };
    var root = switch (try readSettingsStrict(a, path)) {
        .ok => |r| r,
        .err => |m| return .{ .err = m },
    };
    const subagents = switch (try ensureObject(a, &root, "subagents", "subagents", meta)) {
        .ok => |p| p,
        .err => |m| return .{ .err = m },
    };
    const watchdog = switch (try ensureObject(a, subagents, "watchdog", "subagents.watchdog", meta)) {
        .ok => |p| p,
        .err => |m| return .{ .err = m },
    };
    if (edit.enabled) |enabled| try watchdog.put(a, "enabled", .{ .bool = enabled });
    const main = switch (try ensureObject(a, watchdog, "main", "subagents.watchdog.main", meta)) {
        .ok => |p| p,
        .err => |m| return .{ .err = m },
    };
    if (edit.enabled) |enabled| try main.put(a, "enabled", .{ .bool = enabled });
    switch (edit.model) {
        .keep => {},
        .remove => _ = main.orderedRemove("model"),
        .set => |m| try main.put(a, "model", .{ .string = m }),
        .set_off => {},
    }
    switch (edit.thinking) {
        .keep => {},
        .remove => _ = main.orderedRemove("thinking"),
        .set => |t| try main.put(a, "thinking", .{ .string = t }),
        .set_off => try main.put(a, "thinking", .{ .bool = false }),
    }
    return saveSettings(a, path, root);
}

/// `writeWatchdogModelSettings` (`settings.js:363-377`) for the user's main
/// watchdog, the only target the command writes.
pub fn writeUserModel(a: Allocator, agent_dir: []const u8, model: Change, thinking: Change) Error!WriteResult {
    const path = try userSettingsPath(a, agent_dir);
    return writeUser(a, path, .{ .model = model, .thinking = thinking });
}

// ---------------------------------------------------------------------------
// Model selection (`model-selection.js`)
// ---------------------------------------------------------------------------

/// The session's model (Pi's `ctx.model`).
pub const SessionModel = struct { provider: []const u8, id: []const u8 };

pub const ModelCtx = struct {
    registry: []const prof.RegistryModel = &.{},
    current: ?SessionModel = null,
};

fn lowerAscii(a: Allocator, text: []const u8) Error![]u8 {
    const out = try a.alloc(u8, text.len);
    for (text, 0..) |c, i| out[i] = std.ascii.toLower(c);
    return out;
}

/// `normalizeModelSegment` (`model-resolution.js:43-49`).
pub fn normalizeSegment(a: Allocator, segment: []const u8) Error![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    for (segment) |raw| {
        var c = std.ascii.toLower(raw);
        if (c == '.' or c == '_') c = '-';
        if (c == '-' and out.items.len != 0 and out.items[out.items.len - 1] == '-') continue;
        try out.append(a, c);
    }
    var s: []const u8 = out.items;
    if (s.len != 0 and s[0] == '-') s = s[1..];
    if (s.len != 0 and s[s.len - 1] == '-') s = s[0 .. s.len - 1];
    return a.dupe(u8, s);
}

fn plausibleDate(year: []const u8, month: []const u8, day: []const u8) bool {
    for (year) |c| if (!std.ascii.isDigit(c)) return false;
    for (month) |c| if (!std.ascii.isDigit(c)) return false;
    for (day) |c| if (!std.ascii.isDigit(c)) return false;
    const y = std.fmt.parseInt(u16, year, 10) catch return false;
    const m = std.fmt.parseInt(u8, month, 10) catch return false;
    const d = std.fmt.parseInt(u8, day, 10) catch return false;
    return y >= 1900 and y <= 2099 and m >= 1 and m <= 12 and d >= 1 and d <= 31;
}

/// The pinned resolver accepts compact and dashed plausible date suffixes.
fn stripDate(segment: []const u8) []const u8 {
    const n = segment.len;
    if (n >= 11 and segment[n - 11] == '-' and segment[n - 6] == '-' and segment[n - 3] == '-' and
        plausibleDate(segment[n - 10 .. n - 6], segment[n - 5 .. n - 3], segment[n - 2 ..]))
        return segment[0 .. n - 11];
    if (n >= 9 and segment[n - 9] == '-' and
        plausibleDate(segment[n - 8 .. n - 4], segment[n - 4 .. n - 2], segment[n - 2 ..]))
        return segment[0 .. n - 9];
    return segment;
}

fn registeredProvider(a: Allocator, provider: []const u8, registry: []const prof.RegistryModel) Error!bool {
    const wanted = try normalizeSegment(a, provider);
    defer a.free(wanted);
    for (registry) |entry| {
        const candidate = try normalizeSegment(a, entry.provider);
        defer a.free(candidate);
        if (std.mem.eql(u8, wanted, candidate)) return true;
    }
    return false;
}

const ModelQuery = struct { provider: ?[]const u8 = null, id: []const u8 };

/// A provider prefix is recognized only when the catalog registers it.
/// Unregistered owner/name ids therefore remain whole (model-resolution.js:79).
fn splitModelQuery(a: Allocator, query: []const u8, registry: []const prof.RegistryModel) Error!ModelQuery {
    if (std.mem.indexOfScalar(u8, query, '/')) |i| {
        if (try registeredProvider(a, query[0..i], registry)) return .{ .provider = query[0..i], .id = query[i + 1 ..] };
        return .{ .id = query };
    }
    for ([_]u8{ ':', '.' }) |separator| {
        if (std.mem.indexOfScalar(u8, query, separator)) |i| {
            if (i > 0 and try registeredProvider(a, query[0..i], registry)) return .{ .provider = query[0..i], .id = query[i + 1 ..] };
        }
    }
    return .{ .id = query };
}

/// Exact full/id matches precede the pinned resolver's fuzzy date aliases.
/// A qualified query stays inside its catalog provider even when preferred differs.
fn resolveBase(a: Allocator, query: []const u8, registry: []const prof.RegistryModel, preferred: ?[]const u8) Error!?[]u8 {
    for (registry) |entry| {
        const full = try entry.fullId(a);
        if (std.mem.eql(u8, full, query)) return full;
        a.free(full);
    }
    const split = try splitModelQuery(a, query, registry);
    if (split.provider == null) {
        var exact: ?prof.RegistryModel = null;
        var count: usize = 0;
        for (registry) |entry| {
            if (!std.mem.eql(u8, entry.id, query)) continue;
            if (preferred) |p| if (std.mem.eql(u8, entry.provider, p)) return try entry.fullId(a);
            exact = entry;
            count += 1;
        }
        if (count == 1) return try exact.?.fullId(a);
    }
    const wanted = try normalizeSegment(a, split.id);
    defer a.free(wanted);
    const provider = if (split.provider) |p| try normalizeSegment(a, p) else null;
    defer if (provider) |p| a.free(p);
    const preference = if (preferred) |p| try normalizeSegment(a, p) else null;
    defer if (preference) |p| a.free(p);
    var found: ?prof.RegistryModel = null;
    var count: usize = 0;
    for (registry) |entry| {
        const entry_provider = try normalizeSegment(a, entry.provider);
        defer a.free(entry_provider);
        if (provider) |p| if (!std.mem.eql(u8, entry_provider, p)) continue;
        const id = try normalizeSegment(a, entry.id);
        defer a.free(id);
        if (!std.mem.eql(u8, id, wanted) and !std.mem.eql(u8, stripDate(id), stripDate(wanted))) continue;
        if (preference) |p| if (std.mem.eql(u8, entry_provider, p)) return try entry.fullId(a);
        found = entry;
        count += 1;
    }
    if (count == 1) return try found.?.fullId(a);
    if (count != 0 or provider == null) return null;
    // Some catalogs repeat their provider inside the model id.
    const prefixed = try normalizeSegment(a, query);
    defer a.free(prefixed);
    for (registry) |entry| {
        const entry_provider = try normalizeSegment(a, entry.provider);
        defer a.free(entry_provider);
        if (!std.mem.eql(u8, entry_provider, provider.?)) continue;
        const id = try normalizeSegment(a, entry.id);
        defer a.free(id);
        if (!std.mem.eql(u8, id, prefixed)) continue;
        found = entry;
        count += 1;
    }
    return if (count == 1) try found.?.fullId(a) else null;
}

/// `resolveModelCandidate` (`model-resolution.js:167-182`).
pub fn resolveCandidate(a: Allocator, model: []const u8, registry: []const prof.RegistryModel, preferred: ?[]const u8) Error![]const u8 {
    if (registry.len == 0) return model;
    if (try resolveBase(a, model, registry, preferred)) |whole| return whole;
    const split = prof.splitThinkingSuffix(model);
    if (split.suffix.len == 0) return model;
    if (try resolveBase(a, split.base, registry, preferred)) |base| return try std.fmt.allocPrint(a, "{s}{s}", .{ base, split.suffix });
    return model;
}

pub fn Result(comptime T: type) type {
    return union(enum) { ok: T, err: []const u8 };
}

pub const ResolvedModel = struct {
    /// `provider/id`.
    model: []const u8,
    thinking: ?[]const u8 = null,
    registry_model: prof.RegistryModel,
};

/// `assertSupportedThinking` (`model-selection.js:36-40`).
pub fn supportedThinking(a: Allocator, value: []const u8, source: []const u8) Error!Result([]const u8) {
    for (thinking_levels) |level| {
        if (std.mem.eql(u8, level, value)) return .{ .ok = value };
    }
    return .{ .err = try std.fmt.allocPrint(a, "Unsupported watchdog thinking '{s}' from {s}; expected off, minimal, low, medium, high, xhigh, max, false, or inherit.", .{ value, source }) };
}

/// `resolveWatchdogModelInput` (`model-selection.js:46-70`).
pub fn resolveModelInput(a: Allocator, mctx: ModelCtx, raw: []const u8) Error!Result(ResolvedModel) {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return .{ .err = "Watchdog model must be a non-empty provider/model value." };
    const preferred: ?[]const u8 = if (mctx.current) |c| c.provider else null;
    const resolved = try resolveCandidate(a, trimmed, mctx.registry, preferred);
    const split = prof.splitThinkingSuffix(resolved);
    const slash = std.mem.indexOfScalar(u8, split.base, '/');
    if (slash == null or slash.? == 0 or slash.? == split.base.len - 1) {
        return .{ .err = try std.fmt.allocPrint(a, "Watchdog model '{s}' did not resolve to provider/model. Use a provider-qualified model such as openai-codex/gpt-5.5:high or anthropic/claude-opus-4-8:high.", .{raw}) };
    }
    const provider = split.base[0..slash.?];
    const id = split.base[slash.? + 1 ..];
    var found: ?prof.RegistryModel = null;
    for (mctx.registry) |entry| {
        if (std.mem.eql(u8, entry.provider, provider) and std.mem.eql(u8, entry.id, id)) found = entry;
    }
    const model = found orelse return .{ .err = try std.fmt.allocPrint(a, "Watchdog model '{s}' was not found as '{s}'.", .{ raw, split.base }) };
    var thinking: ?[]const u8 = null;
    if (split.suffix.len != 0) {
        switch (try supportedThinking(a, split.suffix[1..], "watchdog model suffix")) {
            .ok => |v| thinking = v,
            .err => |m| return .{ .err = m },
        }
    }
    return .{ .ok = .{ .model = try std.fmt.allocPrint(a, "{s}/{s}", .{ provider, id }), .thinking = thinking, .registry_model = model } };
}

/// `parseWatchdogThinkingInput` (`model-selection.js:25-35`): null is unset,
/// `.off` is `false`.
pub fn parseThinkingInput(a: Allocator, value: []const u8, source: []const u8) Error!Result(Thinking) {
    if (value.len == 0) return .{ .ok = .unset };
    if (std.mem.eql(u8, value, "false")) return .{ .ok = .off };
    return switch (try supportedThinking(a, value, source)) {
        .ok => |v| .{ .ok = .{ .level = v } },
        .err => |m| .{ .err = m },
    };
}

pub const Recommendation = struct {
    configured: bool,
    model: []const u8,
    thinking: []const u8,
    label: []const u8,
    reason: []const u8,
};

const Family = enum { opus48, gpt55 };

/// `familyForModel` (`model-selection.js:72-81`).
fn familyOf(a: Allocator, provider: []const u8, id: []const u8) Error!?Family {
    const p = try normalizeSegment(a, provider);
    const norm = try normalizeSegment(a, id);
    if (std.mem.indexOf(u8, p, "openai") != null and datedMatch(norm, "gpt-5-5")) return .gpt55;
    if (std.mem.indexOf(u8, p, "anthropic") != null and (datedMatch(norm, "claude-opus-4-8") or datedMatch(norm, "opus-4-8"))) return .opus48;
    return null;
}

/// `^<base>(-\d{8}|-\d{4}-\d{2}-\d{2})?$`
fn datedMatch(id: []const u8, base: []const u8) bool {
    if (!std.mem.startsWith(u8, id, base)) return false;
    const rest = id[base.len..];
    if (rest.len == 0) return true;
    if (rest[0] != '-') return false;
    const tail = rest[1..];
    if (tail.len == 8) {
        for (tail) |c| if (!std.ascii.isDigit(c)) return false;
        return true;
    }
    if (tail.len == 10 and tail[4] == '-' and tail[7] == '-') {
        for (tail, 0..) |c, i| {
            if (i == 4 or i == 7) continue;
            if (!std.ascii.isDigit(c)) return false;
        }
        return true;
    }
    return false;
}

fn strongQueries(family: Family) []const []const u8 {
    return switch (family) {
        .opus48 => &.{ "anthropic/claude-opus-4-8", "anthropic/claude-opus-4.8", "anthropic/opus-4-8", "anthropic/opus-4.8" },
        .gpt55 => &.{ "openai-codex/gpt-5.5", "openai-codex/gpt-5-5", "openai/gpt-5.5", "openai/gpt-5-5" },
    };
}

fn familyLabel(family: Family) []const u8 {
    return switch (family) {
        .opus48 => "Opus 4.8",
        .gpt55 => "GPT 5.5",
    };
}

/// `strongFamilyOrder` (`model-selection.js:89-101`).
fn familyOrder(a: Allocator, mctx: ModelCtx) Error![2]Family {
    if (mctx.current) |cur| {
        if (try familyOf(a, cur.provider, cur.id)) |current| {
            return if (current == .gpt55) .{ .opus48, .opus48 } else .{ .gpt55, .gpt55 };
        }
        const p = try normalizeSegment(a, cur.provider);
        if (std.mem.indexOf(u8, p, "openai") != null) return .{ .opus48, .gpt55 };
        if (std.mem.indexOf(u8, p, "anthropic") != null) return .{ .gpt55, .opus48 };
    }
    return .{ .gpt55, .opus48 };
}

fn currentLabel(a: Allocator, mctx: ModelCtx, fallback: []const u8) Error![]const u8 {
    const cur = mctx.current orelse return fallback;
    return std.fmt.allocPrint(a, "{s}/{s}", .{ cur.provider, cur.id });
}

fn supportsHigh(a: Allocator, model: prof.RegistryModel) Error!bool {
    for (try prof.supportedThinkingLevels(a, model)) |level| {
        if (std.mem.eql(u8, level, "high")) return true;
    }
    return false;
}

/// `resolveStrongCandidate` (`model-selection.js:107-135`).
fn strongCandidate(a: Allocator, mctx: ModelCtx, family: Family) Error!?Recommendation {
    var queries: std.ArrayListUnmanaged([]const u8) = .empty;
    try queries.appendSlice(a, strongQueries(family));
    // The one registry model of this family joins the queries.
    var only: ?[]const u8 = null;
    var matches: usize = 0;
    for (mctx.registry) |entry| {
        if ((try familyOf(a, entry.provider, entry.id)) == family) {
            only = try entry.fullId(a);
            matches += 1;
        }
    }
    if (matches == 1) try queries.append(a, only.?);
    for (queries.items) |query| {
        const resolved = switch (try resolveModelInput(a, mctx, query)) {
            .ok => |r| r,
            .err => continue,
        };
        if ((try familyOf(a, resolved.registry_model.provider, resolved.registry_model.id)) != family) continue;
        if (!(try supportsHigh(a, resolved.registry_model))) continue;
        const current = try currentLabel(a, mctx, "no current session model");
        return .{
            .configured = false,
            .model = resolved.model,
            .thinking = "high",
            .label = familyLabel(family),
            .reason = try std.fmt.allocPrint(a, "Use {s} with thinking high as a strong independent watchdog for {s}.", .{ familyLabel(family), current }),
        };
    }
    return null;
}

/// `recommendStrongWatchdogModel` (`model-selection.js:136-146`).
pub fn recommendStrong(a: Allocator, mctx: ModelCtx) Error!Result(Recommendation) {
    for (try familyOrder(a, mctx)) |family| {
        if (try strongCandidate(a, mctx, family)) |r| return .{ .ok = r };
    }
    const current = try currentLabel(a, mctx, "the current session");
    return .{ .err = try std.fmt.allocPrint(a, "No authenticated strong complementary watchdog model was found for {s}. Configure access to Opus 4.8 or GPT 5.5, then run the recommendation again.", .{current}) };
}

/// `recommendWatchdogModel` (`model-selection.js:147-158`).
pub fn recommend(a: Allocator, mctx: ModelCtx, main: Endpoint) Error!Result(Recommendation) {
    const configured = main.model orelse return recommendStrong(a, mctx);
    const resolved = switch (try resolveModelInput(a, mctx, configured)) {
        .ok => |r| r,
        .err => |m| return .{ .err = m },
    };
    const thinking: []const u8 = resolved.thinking orelse switch (main.thinking) {
        .level => |l| l,
        else => "off",
    };
    return .{ .ok = .{
        .configured = true,
        .model = resolved.model,
        .thinking = thinking,
        .label = "configured watchdog",
        .reason = "Keep the configured watchdog model and thinking; no replacement recommendation is needed. This is not a strength or independence assessment.",
    } };
}

/// `formatWatchdogRecommendation` (`model-selection.js:159-161`).
pub fn formatRecommendation(a: Allocator, r: Recommendation) Error![]u8 {
    return std.fmt.allocPrint(a, "{s}: {s}:{s}", .{ if (r.configured) "Keep configured watchdog" else "Recommended strong watchdog", r.model, r.thinking });
}

// ---------------------------------------------------------------------------
// The warnings (`warning-format.js`, `render.js`)
// ---------------------------------------------------------------------------

pub const Importance = enum {
    low,
    medium,
    high,

    pub fn name(self: Importance) []const u8 {
        return @tagName(self);
    }
};

pub const Warning = struct {
    severity: Severity,
    importance: Importance,
    category: []const u8 = "other",
    source: []const u8 = "main",
    summary: []const u8,
    evidence: []const u8,
    recommended_action: []const u8,
    state: ?[]const u8 = null,
    stale: bool = false,
    stalemate_repeats: ?u64 = null,
    identity: ?[]const u8 = null,
    failure: ?[]const u8 = null,
    agent: ?[]const u8 = null,
    run_id: ?[]const u8 = null,
};

/// Frees a warning whose strings were all duplicated (`watchdog.warnFromTool`).
pub fn freeWarning(a: Allocator, w: Warning) void {
    a.free(w.category);
    a.free(w.summary);
    a.free(w.evidence);
    a.free(w.recommended_action);
}

fn escapeXml(a: Allocator, out: *std.ArrayListUnmanaged(u8), text: []const u8, quote: bool) Error!void {
    for (text) |c| switch (c) {
        '&' => try out.appendSlice(a, "&amp;"),
        '<' => try out.appendSlice(a, "&lt;"),
        '>' => try out.appendSlice(a, "&gt;"),
        '"' => if (quote) try out.appendSlice(a, "&quot;") else try out.append(a, c),
        else => try out.append(a, c),
    };
}

/// `formatWatchdogWarningContent` (`warning-format.js:33-57`): the XML the
/// model reads for a high-importance warning.
pub fn warningContent(a: Allocator, w: Warning) Error![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    try out.appendSlice(a, "<subagent_watchdog severity=\"");
    try escapeXml(a, &out, @tagName(w.severity), true);
    try out.appendSlice(a, "\" importance=\"");
    try escapeXml(a, &out, w.importance.name(), true);
    try out.appendSlice(a, "\" category=\"");
    try escapeXml(a, &out, w.category, true);
    try out.appendSlice(a, "\" source=\"");
    try escapeXml(a, &out, w.source, true);
    try out.appendSlice(a, "\" guidance=\"weigh, don't blindly obey\">\n<summary>");
    try escapeXml(a, &out, w.summary, false);
    try out.appendSlice(a, "</summary>\n<evidence>");
    try escapeXml(a, &out, w.evidence, false);
    try out.appendSlice(a, "</evidence>\n<recommended_action>");
    try escapeXml(a, &out, w.recommended_action, false);
    try out.appendSlice(a, "</recommended_action>");
    if (w.agent) |agent| {
        try out.appendSlice(a, "\n<agent>");
        try escapeXml(a, &out, agent, false);
        try out.appendSlice(a, "</agent>");
    }
    if (w.run_id) |run| {
        try out.appendSlice(a, "\n<run_id>");
        try escapeXml(a, &out, run, false);
        try out.appendSlice(a, "</run_id>");
    }
    if (w.state) |state| {
        try out.appendSlice(a, "\n<state>");
        try escapeXml(a, &out, state, false);
        try out.appendSlice(a, "</state>");
    }
    if (w.stale) try out.appendSlice(a, "\n<stale>true</stale>");
    if (w.severity == .blocker) try out.appendSlice(a, "\n<blocker_guidance>If this warning changes the outcome, produce a new self-contained final answer after addressing it.</blocker_guidance>");
    try out.appendSlice(a, "\n</subagent_watchdog>");
    return out.toOwnedSlice(a);
}

/// `titleCase` (`render.js:3-5`): `test-gap` is `Test Gap`.
fn titleCase(a: Allocator, value: []const u8) Error![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    var upper = true;
    for (value) |c| {
        if (c == '-') {
            try out.append(a, ' ');
            upper = true;
            continue;
        }
        try out.append(a, if (upper) std.ascii.toUpper(c) else c);
        upper = false;
    }
    return out.toOwnedSlice(a);
}

/// `formatWatchdogWarningRenderText` (`render.js:18-37`): the text Pi renders
/// for a warning, expanded.
pub fn warningRenderText(a: Allocator, w: Warning) Error![]u8 {
    var labels: std.ArrayListUnmanaged([]const u8) = .empty;
    const state = w.state orelse "";
    if (std.mem.eql(u8, state, "displayed")) try labels.append(a, "displayed");
    if (w.stale or std.mem.eql(u8, state, "stale")) try labels.append(a, "stale");
    if (std.mem.eql(u8, state, "failed")) try labels.append(a, "failed review");
    if (std.mem.eql(u8, state, "stalemate")) try labels.append(a, "stalemate");
    var out: std.ArrayListUnmanaged(u8) = .empty;
    try out.print(a, "Subagent watchdog {s}", .{if (w.severity == .blocker) "Blocker" else "Concern"});
    if (labels.items.len != 0) {
        try out.appendSlice(a, " (");
        for (labels.items, 0..) |label, i| {
            if (i != 0) try out.appendSlice(a, ", ");
            try out.appendSlice(a, label);
        }
        try out.append(a, ')');
    }
    try out.print(a, ": {s}\nEvidence: {s}\nRecommended action: {s}\nImportance: {s} · Category: {s} · Source: {s}", .{ w.summary, w.evidence, w.recommended_action, try titleCase(a, w.importance.name()), try titleCase(a, w.category), w.source });
    if (w.agent) |agent| try out.print(a, " · Agent: {s}", .{agent});
    if (w.run_id) |run| try out.print(a, " · Run: {s}", .{run});
    if (std.mem.eql(u8, state, "failed")) {
        if (w.failure) |failure| try out.print(a, "\nFailure: {s}", .{failure});
    }
    if (std.mem.eql(u8, state, "stalemate")) {
        if (w.stalemate_repeats) |n| try out.print(a, "\nSame warning {d} time{s} in a row; the watchdog stopped continuing the run.", .{ n, if (n == 1) "" else "s" });
    }
    if (w.stale or std.mem.eql(u8, state, "stale")) try out.appendSlice(a, "\nThis warning arrived after the watchdog catch-up timeout.");
    return out.toOwnedSlice(a);
}
