//! Row P20, part C (`P20-C`): `/subagents-doctor` of the owner's
//! `pi-subagents` 0.73.1 package.
//!
//! `buildDoctorReport` (`src/extension/doctor.js:246-292`) prints twelve
//! sections in a fixed order. This file builds them from the facts the run
//! has; where the package prints a fact only its own machinery has (the
//! workflow-script sandbox, the intercom supervisor channel) the section says
//! what pz does instead, in the package's line shapes.
const std = @import("std");
const iog = @import("iog");
const paths = @import("subagent_paths.zig");
const config_mod = @import("subagent_config.zig");

const Allocator = std.mem.Allocator;

pub const Error = Allocator.Error;

/// The skills the run found, by the package's source names
/// (`formatSkillSourceCounts`, `doctor.js:66-84`).
pub const SkillCounts = struct {
    project: usize = 0,
    user: usize = 0,

    pub fn total(self: SkillCounts) usize {
        return self.project + self.user;
    }
};

pub const Input = struct {
    /// `input.cwd`: the working directory the report was asked from.
    cwd: []const u8,
    /// `isAsyncAvailable()`: pz can run a background child when the run has a
    /// registry of children.
    async_available: bool,
    config: config_mod.Config,
    env: paths.Env,
    dirs: paths.Dirs,
    /// The file this run's session is written to, when it has one.
    session_file: ?[]const u8 = null,
    /// The session's id (Pi's `getSessionId()`).
    session_id: ?[]const u8 = null,
    /// The session's name (`pi.getSessionName()`), when `/name` set one.
    session_name: ?[]const u8 = null,
    /// The user's home directory, for a `~/` in `defaultSessionDir`.
    home: ?[]const u8 = null,
    agents_user: usize = 0,
    agents_project: usize = 0,
    skills: SkillCounts = .{},
    /// The children this run started (`state.subagentSpawns.count`).
    spawn_count: u64 = 0,
    /// The background children running now (the async capacity's `used`).
    active_async: u64 = 0,
};

const Lines = std.ArrayListUnmanaged(u8);

fn section(a: Allocator, out: *Lines, title: []const u8) Error!void {
    try out.appendSlice(a, "\n\n");
    try out.appendSlice(a, title);
}

fn line(a: Allocator, out: *Lines, comptime fmt: []const u8, args: anytype) Error!void {
    try out.append(a, '\n');
    try out.print(a, fmt, args);
}

/// `formatExistingDirectory` (`doctor.js:44-58`).
fn directoryLine(a: Allocator, out: *Lines, label: []const u8, dir: []const u8) Error!void {
    if (!iog.pathExistsAbsolute(dir)) return line(a, out, "- {s}: missing ({s})", .{ label, dir });
    const stat = std.Io.Dir.cwd().statFile(iog.get(), dir, .{}) catch |err|
        return line(a, out, "- {s}: failed ({s}) — Error: {s}", .{ label, dir, @errorName(err) });
    if (stat.kind != .directory) return line(a, out, "- {s}: failed ({s}) — Error: not a directory: {s}", .{ label, dir, dir });
    iog.accessAbsolute(dir, .{ .read = true, .write = true }) catch
        return line(a, out, "- {s}: failed ({s}) — Error: EACCES: permission denied, access '{s}'", .{ label, dir, dir });
    return line(a, out, "- {s}: ok ({s})", .{ label, dir });
}

/// `formatConfiguredSessionDir` (`doctor.js:86-94`).
fn configuredSessionDir(a: Allocator, in: Input) Error![]const u8 {
    const configured = in.config.default_session_dir orelse return "not configured";
    var expanded: []const u8 = configured;
    if (std.mem.startsWith(u8, configured, "~/") or std.mem.startsWith(u8, configured, "~\\")) {
        if (in.home) |home| expanded = try std.fs.path.join(a, &.{ home, configured[2..] });
    }
    if (std.fs.path.isAbsolute(expanded)) return std.fs.path.resolve(a, &.{expanded});
    return std.fs.path.resolve(a, &.{ in.cwd, expanded });
}

/// `resolveIntercomSessionTarget` (`intercom-bridge.js:57-67`).
fn orchestratorTarget(a: Allocator, in: Input) Error!?[]const u8 {
    if (in.session_name) |name| {
        const t = std.mem.trim(u8, name, " \t\r\n");
        if (t.len != 0) return t;
    }
    const session_id = in.session_id orelse return null;
    var id: []const u8 = session_id;
    if (try in.env.getTrimmed(a, "PI_INTERCOM_SESSION_ID")) |override| id = override;
    if (std.mem.startsWith(u8, id, "session-")) id = id["session-".len..];
    const cut = @min(id.len, 18);
    return try std.fmt.allocPrint(a, "subagent-chat-{s}", .{id[0..cut]});
}

/// `formatSkillSourceCounts` (`doctor.js:66-84`).
fn skillCounts(a: Allocator, counts: SkillCounts) Error![]const u8 {
    var out: Lines = .empty;
    if (counts.project != 0) try out.print(a, "project {d}", .{counts.project});
    if (counts.user != 0) {
        if (out.items.len != 0) try out.appendSlice(a, ", ");
        try out.print(a, "user {d}", .{counts.user});
    }
    if (out.items.len == 0) return "none";
    return out.toOwnedSlice(a);
}

/// `formatSpawnBudgetSection` (`doctor.js:150-158`) over a ledger that has no
/// grants: pz has no `grant-spawn-budget` action.
fn spawnBudget(a: Allocator, out: *Lines, in: Input) Error!void {
    const limit = try config_mod.spawnLimitPerSession(a, in.env, in.config);
    if (limit) |max| {
        const remaining = if (max > in.spawn_count) max - in.spawn_count else 0;
        try line(a, out, "- usage: {d}/{d} used, {d} remaining (configured {d}; granted 0; grant allowance {d})", .{ in.spawn_count, max, remaining, max, max });
    } else try line(a, out, "- usage: unlimited", .{});
    try line(a, out, "- recent grants: none", .{});
    try line(a, out, "- reset boundary: a new parent session resets usage and grants; compaction does not", .{});
}

/// `formatRunFanoutSection` (`doctor.js:160-166`).
fn runFanout(a: Allocator, out: *Lines, in: Input) Error!void {
    const fanout = try config_mod.spawnLimitPerRun(a, in.env, in.config);
    const source = switch (fanout.source) {
        .environment => "environment",
        .config => "config",
        .default => "default",
    };
    try line(a, out, "- configured limit: {d} ({s})", .{ fanout.limit, source });
    try line(a, out, "- usage: available after a run starts", .{});
    try line(a, out, "- reset boundary: cumulative claims are never released; a new top-level run creates a new budget", .{});
}

/// `formatActiveAsyncCapacitySection` (`doctor.js:168-181`). The slots are the
/// background children of this run.
fn activeCapacity(a: Allocator, out: *Lines, in: Input) Error!void {
    if (config_mod.activeAsyncLimit(in.config)) |limit| {
        try line(a, out, "- usage: {d}/{d} used", .{ in.active_async, limit });
    } else try line(a, out, "- usage: {d}/unlimited used", .{in.active_async});
    try line(a, out, "- scope: top-level async runs in the current parent session; foreground and nested workflow children are not charged again", .{});
    try line(a, out, "- release: terminal state plus matching observed process-terminal proof, or abandoned-timeout for failed runs with a dead runner PID and stale activity when enabled; false keeps unknown-proof slots", .{});
}

/// `formatPermissionSystemSection` (`doctor.js:183-210`).
fn permissionSystem(a: Allocator, out: *Lines, in: Input) Error!void {
    const parent = (try in.env.get(a, "PI_SUBAGENT_PARENT_SESSION")) orelse "";
    const trimmed = std.mem.trim(u8, parent, " \t\r\n");
    const child_flag = (try in.env.get(a, "PI_SUBAGENT_CHILD")) orelse "";
    const is_child = std.mem.eql(u8, child_flag, "1");
    if (is_child and trimmed.len != 0) {
        try line(a, out, "- runner parent session: set ({s}) — explicit target for this dedicated child process", .{trimmed});
    } else if (is_child) {
        try line(a, out, "- runner parent session: not set — this child process has no forwarding target", .{});
    } else if (trimmed.len != 0) {
        try line(a, out, "- root parent session: ignored legacy process-global value — root sessions do not use it for routing", .{});
    } else {
        try line(a, out, "- root parent session: not set (healthy) — detached forwarding is attached at runner launch", .{});
    }
    if (!is_child) try line(a, out, "- foreground external ask forwarding: unavailable until the permission extension supports a session-scoped target", .{});
    try line(a, out, "- subagent process: {s}", .{if (is_child) "yes (PI_SUBAGENT_CHILD=1)" else "no"});
}

/// `formatIntercomDiagnostic` (`doctor.js:109-117`) over `diagnoseIntercomBridge`
/// (`intercom-bridge.js:146-160`). The package's bridge is active when the mode
/// wants it and an orchestrator target exists; pz's children have no
/// `contact_supervisor` channel, so the bridge is inactive for that reason last.
fn intercom(a: Allocator, out: *Lines, in: Input) Error!void {
    const mode = in.config.intercom_mode;
    const target = try orchestratorTarget(a, in);
    const reason: []const u8 = switch (mode) {
        .off => "bridge mode is off",
        .fork_only => "bridge mode is fork-only and context is not fork",
        .always => if (target == null) "orchestrator target is not available" else "pz's child agents have no supervisor channel",
    };
    try line(a, out, "- bridge: inactive ({s})", .{reason});
    try line(a, out, "- mode: {s}; context: unspecified", .{mode.label()});
    try line(a, out, "- orchestrator target: {s}", .{target orelse "not available"});
    try line(a, out, "- supervisor channel: unavailable (native:pi-subagents-supervisor-channel)", .{});
}

/// `buildDoctorReport` (`doctor.js:246-292`).
pub fn build(a: Allocator, in: Input) Error![]u8 {
    var out: Lines = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, "Subagents doctor report\n\nRuntime");
    try line(a, &out, "- cwd: {s}", .{in.cwd});
    try line(a, &out, "- async support: {s}", .{if (in.async_available) "available" else "unavailable"});
    try line(a, &out, "- configured session dir: {s}", .{try configuredSessionDir(a, in)});
    if (in.session_file) |file| {
        try line(a, &out, "- current session file: {s}", .{file});
        try line(a, &out, "- current session dir: {s}", .{std.fs.path.dirname(file) orelse "."});
    } else {
        try line(a, &out, "- current session file: not available", .{});
        try line(a, &out, "- current session dir: not available", .{});
    }
    try line(a, &out, "- current session id: {s}", .{in.session_id orelse "not available"});

    try section(a, &out, "Filesystem");
    try directoryLine(a, &out, "temp root", in.dirs.root);
    try directoryLine(a, &out, "async runs", in.dirs.async_dir);
    try directoryLine(a, &out, "results", in.dirs.results);
    try directoryLine(a, &out, "chain runs", in.dirs.chain);

    try section(a, &out, "Discovery");
    try line(a, &out, "- agents: total {d} (builtin 0, package 0, user {d}, project {d})", .{ in.agents_user + in.agents_project, in.agents_user, in.agents_project });
    try line(a, &out, "- skills: total {d} ({s})", .{ in.skills.total(), try skillCounts(a, in.skills) });

    try section(a, &out, "Spawn budget");
    try spawnBudget(a, &out, in);
    try section(a, &out, "Run fan-out budget");
    try runFanout(a, &out, in);
    try section(a, &out, "Active async capacity");
    try activeCapacity(a, &out, in);

    try section(a, &out, "Workflow script");
    try line(a, &out, "- helpers: unavailable (pz's native subagent tool runs one child agent and refuses workflowScript)", .{});

    try section(a, &out, "Permission system");
    try permissionSystem(a, &out, in);
    try section(a, &out, "Intercom bridge");
    try intercom(a, &out, in);
    return out.toOwnedSlice(a);
}
