//! Row P20, part C (`P20-C`): the directories and the environment the
//! `pi-subagents` 0.73.1 package's commands read.
//!
//! The package keeps its run records under one temporary root
//! (`src/shared/types.js:103-115`): `PI_SUBAGENTS_TEMP_ROOT` when it is set,
//! otherwise `<os.tmpdir()>/pi-subagents-<scope id>`. The scope id is the
//! user's uid (`resolveTempScopeId`, `types.js:61-98`). The artifacts of a
//! session (`src/shared/artifacts.js:168-186`) live beside the session file,
//! in the project, or under that root.
//!
//! Every path is joined out of its components with `std.fs.path.join`, the way
//! the package joins one with Node's `path.join`.
const std = @import("std");
const builtin = @import("builtin");
const envz = @import("../env.zig");
const pi_exec = @import("../core/tools/pi_exec.zig");

const Allocator = std.mem.Allocator;

pub const Error = Allocator.Error;

/// One environment variable a caller overrides. A null `value` unsets it.
pub const EnvVar = struct { name: []const u8, value: ?[]const u8 = null };

/// The environment the commands read. The overlay wins over the process's own
/// environment, so a test can state the variables it means without touching
/// the process.
pub const Env = struct {
    overlay: []const EnvVar = &.{},

    /// The value of `name`, copied into `a`. Null when it is not set.
    pub fn get(self: Env, a: Allocator, name: []const u8) Error!?[]u8 {
        for (self.overlay) |entry| {
            if (std.mem.eql(u8, entry.name, name)) {
                const value = entry.value orelse return null;
                return try a.dupe(u8, value);
            }
        }
        return envz.lookupOwned(a, name);
    }

    /// The value of `name` when it is set and not blank.
    pub fn getTrimmed(self: Env, a: Allocator, name: []const u8) Error!?[]u8 {
        const raw = (try self.get(a, name)) orelse return null;
        const text = std.mem.trim(u8, raw, " \t\r\n");
        if (text.len == 0) return null;
        return try a.dupe(u8, text);
    }
};

/// `sanitizeTempScopeSegment` (`types.js:55-60`).
fn sanitizeScopeSegment(a: Allocator, value: []const u8) Error![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(a);
    var pending_dash = false;
    for (std.mem.trim(u8, value, " \t\r\n")) |c| {
        const keep = std.ascii.isAlphanumeric(c) or c == '.' or c == '_' or c == '-';
        if (keep) {
            if (pending_dash and out.items.len != 0) try out.append(a, '-');
            pending_dash = false;
            if (c == '-' and out.items.len == 0) continue;
            try out.append(a, c);
        } else pending_dash = true;
    }
    while (out.items.len != 0 and out.items[out.items.len - 1] == '-') _ = out.pop();
    if (out.items.len == 0) return a.dupe(u8, "unknown");
    return out.toOwnedSlice(a);
}

/// `resolveTempScopeId` (`types.js:61-98`): `uid-<uid>` where the platform has
/// one, else the user name, else the home directory.
pub fn tempScopeId(a: Allocator, env: Env) Error![]u8 {
    if (comptime builtin.os.tag != .windows and builtin.link_libc) {
        return std.fmt.allocPrint(a, "uid-{d}", .{std.c.getuid()});
    }
    for ([_][]const u8{ "USERNAME", "USER", "LOGNAME" }) |key| {
        if (try env.get(a, key)) |value| {
            if (value.len != 0) {
                const segment = try sanitizeScopeSegment(a, value);
                return std.fmt.allocPrint(a, "user-{s}", .{segment});
            }
        }
    }
    for ([_][]const u8{ "USERPROFILE", "HOME" }) |key| {
        if (try env.get(a, key)) |value| {
            if (value.len != 0) {
                const segment = try sanitizeScopeSegment(a, value);
                return std.fmt.allocPrint(a, "home-{s}", .{segment});
            }
        }
    }
    return a.dupe(u8, "shared");
}

/// `TEMP_ROOT_DIR` (`types.js:103-106`).
pub fn tempRoot(a: Allocator, env: Env) Error![]u8 {
    if (try env.getTrimmed(a, "PI_SUBAGENTS_TEMP_ROOT")) |configured| {
        if (std.fs.path.isAbsolute(configured)) return configured;
        const cwd = @import("iog").cwdAlloc(a) catch return error.OutOfMemory;
        return std.fs.path.resolve(a, &.{ cwd, configured });
    }
    const tmp = try pi_exec.tempDir(a);
    const scope = try tempScopeId(a, env);
    const name = try std.fmt.allocPrint(a, "pi-subagents-{s}", .{scope});
    return std.fs.path.join(a, &.{ tmp, name });
}

/// `DIRS.async`, `DIRS.results`, `CHAIN_RUNS_DIR` and `TEMP_ARTIFACTS_DIR`
/// (`types.js:107-116`).
pub const Dirs = struct {
    root: []const u8,
    async_dir: []const u8,
    results: []const u8,
    chain: []const u8,
    artifacts: []const u8,
};

pub fn dirs(a: Allocator, env: Env) Error!Dirs {
    const root = try tempRoot(a, env);
    return .{
        .root = root,
        .async_dir = try std.fs.path.join(a, &.{ root, "async-subagent-runs" }),
        .results = try std.fs.path.join(a, &.{ root, "async-subagent-results" }),
        .chain = try std.fs.path.join(a, &.{ root, "chain-runs" }),
        .artifacts = try std.fs.path.join(a, &.{ root, "artifacts" }),
    };
}

/// The package's `artifactDir` setting (`config.js:ARTIFACT_DIR_PREFERENCES`).
pub const ArtifactDir = enum {
    project,
    session,
    temp,

    pub fn parse(value: []const u8) ?ArtifactDir {
        if (std.mem.eql(u8, value, "project")) return .project;
        if (std.mem.eql(u8, value, "session")) return .session;
        if (std.mem.eql(u8, value, "temp")) return .temp;
        return null;
    }
};

/// `getArtifactsDir` (`artifacts.js:168-186`).
pub fn artifactsDir(
    a: Allocator,
    d: Dirs,
    session_file: ?[]const u8,
    project_cwd: ?[]const u8,
    preference: ArtifactDir,
) Error![]u8 {
    switch (preference) {
        .session => {
            if (session_file) |file| return sessionArtifacts(a, file);
            return a.dupe(u8, d.artifacts);
        },
        .temp => return a.dupe(u8, d.artifacts),
        .project => {
            if (project_cwd) |cwd| return std.fs.path.join(a, &.{ cwd, ".pi", "subagents", "artifacts" });
            if (session_file) |file| return sessionArtifacts(a, file);
            return a.dupe(u8, d.artifacts);
        },
    }
}

fn sessionArtifacts(a: Allocator, session_file: []const u8) Error![]u8 {
    const dir = std.fs.path.dirname(session_file) orelse ".";
    return std.fs.path.join(a, &.{ dir, "subagent-artifacts" });
}

/// The file name an artifact of one run gets (`getArtifactPaths`,
/// `artifacts.js:188-199`): `<runId>_<agent>[_<index>]_meta.json`, where every
/// character of the agent outside `[A-Za-z0-9_.-]` becomes `_`.
pub fn metadataFileName(a: Allocator, run_id: []const u8, agent: []const u8, index: ?usize) Error![]u8 {
    var safe: std.ArrayListUnmanaged(u8) = .empty;
    errdefer safe.deinit(a);
    for (agent) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '_' or c == '.' or c == '-') {
            try safe.append(a, c);
        } else try safe.append(a, '_');
    }
    defer safe.deinit(a);
    if (index) |i| return std.fmt.allocPrint(a, "{s}_{s}_{d}_meta.json", .{ run_id, safe.items, i });
    return std.fmt.allocPrint(a, "{s}_{s}_meta.json", .{ run_id, safe.items });
}

test "P20-C the temp root is the package's, and the metadata name keeps its shape" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    if (builtin.os.tag != .windows) {
        const d = try dirs(a, .{ .overlay = &.{.{ .name = "PI_SUBAGENTS_TEMP_ROOT", .value = "/abs/root" }} });
        try std.testing.expectEqualStrings("/abs/root", d.root);
        try std.testing.expectEqualStrings("/abs/root/async-subagent-runs", d.async_dir);
        try std.testing.expectEqualStrings("/abs/root/async-subagent-results", d.results);
        try std.testing.expectEqualStrings("/abs/root/chain-runs", d.chain);
        try std.testing.expectEqualStrings("/abs/root/artifacts", d.artifacts);
    }
    try std.testing.expectEqualStrings("r1_my_agent_meta.json", try metadataFileName(a, "r1", "my agent", null));
    try std.testing.expectEqualStrings("r1_worker_2_meta.json", try metadataFileName(a, "r1", "worker", 2));
    try std.testing.expectEqualStrings("A-B", try sanitizeScopeSegment(a, " A B "));
    try std.testing.expectEqualStrings("unknown", try sanitizeScopeSegment(a, "///"));
}
