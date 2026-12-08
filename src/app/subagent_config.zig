//! Row P20, part C (`P20-C`): the `pi-subagents` 0.73.1 package's own settings,
//! `<agent dir>/extensions/subagent/config.json`
//! (`src/extension/config.js:getConfigPath`, `loadConfig`), for the commands
//! that read them: `/subagent-cost`, `/subagents-doctor`.
//!
//! The package validates the whole file and, when it does not hold, logs the
//! reason and falls back to `{}` (`config.js:223-243`). This reader checks the
//! fields the commands use; a file that is no JSON object, or whose used field
//! has the wrong shape, leaves every default.
const std = @import("std");
const iog = @import("iog");
const paths = @import("subagent_paths.zig");

const Allocator = std.mem.Allocator;
const Json = std.json.Value;

/// `resolveIntercomBridgeMode` (`intercom-bridge.js:80-84`).
pub const IntercomMode = enum {
    off,
    fork_only,
    always,

    pub fn label(self: IntercomMode) []const u8 {
        return switch (self) {
            .off => "off",
            .fork_only => "fork-only",
            .always => "always",
        };
    }
};

pub const Config = struct {
    /// `artifactDir` (`DEFAULT_ARTIFACT_CONFIG.dir`: `session`).
    artifact_dir: paths.ArtifactDir = .session,
    /// `defaultSessionDir`.
    default_session_dir: ?[]const u8 = null,
    /// `maxSubagentSpawnsPerSession`, as `normalizeNonNegativeInteger` reads it.
    max_spawns_per_session: ?u64 = null,
    /// `maxSubagentSpawnsPerRun`, as `normalizeNonNegativeInteger` reads it.
    max_spawns_per_run: ?u64 = null,
    /// `maxActiveAsyncRunsPerSession`: a non-negative integer number.
    max_active_async_runs: ?u64 = null,
    /// `intercomBridge.mode`.
    intercom_mode: IntercomMode = .always,
};

/// `normalizeNonNegativeInteger` (`types.js:155-159`): a number, or a string
/// JavaScript's `Number` reads as one, that is a non-negative integer.
pub fn nonNegativeInteger(value: Json) ?u64 {
    const n: f64 = switch (value) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch return null,
        .string => |s| return nonNegativeIntegerText(s),
        else => return null,
    };
    return integerOf(n);
}

fn integerOf(n: f64) ?u64 {
    if (!std.math.isFinite(n) or n < 0 or @floor(n) != n or n > 9007199254740991) return null;
    return @intFromFloat(n);
}

/// `Number(text)` as an integer: blank text is 0, a decimal or exponent form
/// is the number it names.
pub fn nonNegativeIntegerText(text: []const u8) ?u64 {
    const t = std.mem.trim(u8, text, " \t\r\n");
    if (t.len == 0) return 0;
    for (t) |c| {
        if (!(std.ascii.isDigit(c) or c == '.' or c == 'e' or c == 'E' or c == '+' or c == '-')) return null;
    }
    const n = std.fmt.parseFloat(f64, t) catch return null;
    return integerOf(n);
}

fn readFile(a: Allocator, path: []const u8) ?[]u8 {
    const file = iog.openFileAbsolute(path, .{ .mode = .read_only }) catch return null;
    defer iog.close(file);
    return iog.readFileAllocHandle(a, file, 8 * 1024 * 1024) catch null;
}

/// The path of the package's settings file for an agent directory.
pub fn configPath(a: Allocator, agent_dir: []const u8) Allocator.Error![]u8 {
    return std.fs.path.join(a, &.{ agent_dir, "extensions", "subagent", "config.json" });
}

/// `loadConfig` for the fields the commands read.
pub fn load(a: Allocator, agent_dir: ?[]const u8) Allocator.Error!Config {
    const dir = agent_dir orelse return .{};
    const path = try configPath(a, dir);
    const bytes = readFile(a, path) orelse return .{};
    const parsed = std.json.parseFromSlice(Json, a, bytes, .{ .allocate = .alloc_always }) catch return .{};
    if (parsed.value != .object) return .{};
    const root = parsed.value.object;
    var out = Config{};
    if (root.get("artifactDir")) |value| {
        if (value != .string) return .{};
        out.artifact_dir = paths.ArtifactDir.parse(value.string) orelse return .{};
    }
    if (root.get("maxActiveAsyncRunsPerSession")) |value| {
        // `validateConfig` (`config.js:196-201`): a number that is an integer
        // of at least 0; a string is no value.
        if (value == .string) return .{};
        out.max_active_async_runs = nonNegativeInteger(value) orelse return .{};
    }
    if (root.get("defaultSessionDir")) |value| {
        if (value == .string) out.default_session_dir = value.string;
    }
    if (root.get("maxSubagentSpawnsPerSession")) |value| out.max_spawns_per_session = nonNegativeInteger(value);
    if (root.get("maxSubagentSpawnsPerRun")) |value| out.max_spawns_per_run = nonNegativeInteger(value);
    if (root.get("intercomBridge")) |value| {
        if (value == .object) {
            if (value.object.get("mode")) |mode| {
                if (mode == .string) {
                    if (std.mem.eql(u8, mode.string, "off")) out.intercom_mode = .off;
                    if (std.mem.eql(u8, mode.string, "fork-only")) out.intercom_mode = .fork_only;
                }
            }
        }
    }
    return out;
}

/// `resolveMaxSubagentSpawnsPerSession` (`types.js:204-210`): the environment
/// first (`0` means no limit), then the config (`0` means no limit).
pub fn spawnLimitPerSession(a: Allocator, env: paths.Env, config: Config) Allocator.Error!?u64 {
    if (try env.get(a, "PI_SUBAGENT_MAX_SPAWNS_PER_SESSION")) |text| {
        if (nonNegativeIntegerText(text)) |value| return if (value == 0) null else value;
    }
    const configured = config.max_spawns_per_session orelse return null;
    return if (configured == 0) null else configured;
}

/// The source of the per-run fan-out limit (`doctor.js:formatRunFanoutSection`).
pub const FanoutSource = enum { environment, config, default };

pub const default_spawns_per_run: u64 = 64;

pub const Fanout = struct { limit: u64, source: FanoutSource };

/// `resolveMaxSubagentSpawnsPerRun` (`types.js:212-221`): a positive integer
/// from the environment, else from the config, else 64.
pub fn spawnLimitPerRun(a: Allocator, env: paths.Env, config: Config) Allocator.Error!Fanout {
    if (try env.get(a, "PI_SUBAGENT_MAX_SPAWNS_PER_RUN")) |text| {
        if (nonNegativeIntegerText(text)) |value| {
            if (value > 0) return .{ .limit = value, .source = .environment };
        }
    }
    if (config.max_spawns_per_run) |value| {
        if (value > 0) return .{ .limit = value, .source = .config };
    }
    return .{ .limit = default_spawns_per_run, .source = .default };
}

/// `resolveMaxActiveAsyncRunsPerSession` (`active-async-capacity.js:25-28`):
/// a positive limit, or none.
pub fn activeAsyncLimit(config: Config) ?u64 {
    const value = config.max_active_async_runs orelse return null;
    return if (value == 0) null else value;
}

test "P20-C the package's integer reading follows Number()" {
    try std.testing.expectEqual(@as(?u64, 0), nonNegativeIntegerText(""));
    try std.testing.expectEqual(@as(?u64, 7), nonNegativeIntegerText(" 7 "));
    try std.testing.expectEqual(@as(?u64, 1000), nonNegativeIntegerText("1e3"));
    try std.testing.expectEqual(@as(?u64, null), nonNegativeIntegerText("2.5"));
    try std.testing.expectEqual(@as(?u64, null), nonNegativeIntegerText("-1"));
    try std.testing.expectEqual(@as(?u64, null), nonNegativeIntegerText("abc"));
    try std.testing.expectEqual(@as(?u64, null), nonNegativeIntegerText("Infinity"));
}
