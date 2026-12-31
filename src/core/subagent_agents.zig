//! Agent definitions: the one resolver both the `/subagents` commands and the
//! `subagent` tool read.
//!
//! A definition is `<dir>/<name>.md` with the package's frontmatter. The
//! directories, in the package's order (`agents.js:2301-2302`,
//! `:2086-2088`): the profile's `<agent dir>/agents` (scope `user`), then the
//! project's `<cwd>/.pi/agents` and `<cwd>/.agents` (scope `project`). A
//! project definition wins over a user one of the same name. pz has no
//! directory of its own: the old `<cwd>/.pz/agents` role files, which only the
//! child read, are gone.
//!
//! `resolve` turns a name into one definition or says why it cannot. The
//! parent calls it before a child starts, so a name nobody defines leaves no
//! job and no process behind.
//!
//! Frontmatter the child applies: the body (the system prompt, replacing or
//! appended to the child's own as `systemPromptMode` says), `model`,
//! `thinking`, and `tools` / `excludeTools` (the child's `--tools` and
//! `--exclude-tools`). Frontmatter the child does not apply: `skills`,
//! `inheritProjectContext`, `inheritGlobalContext`, `inheritSkills`. They are
//! read and shown by `/subagents`, and the child runs with pz's own skills and
//! context files whatever they say. `disabled: true` is applied by the parent:
//! the agent is neither listed nor launched.
const std = @import("std");
const iog = @import("iog");

const Allocator = std.mem.Allocator;

pub const Error = Allocator.Error;

/// The longest system prompt a definition may carry. It travels in one RPC
/// frame (`agent.max_frame_len`, 1 MiB), so the limit is far below that.
pub const max_prompt_bytes: usize = 256 * 1024;

// ---------------------------------------------------------------------------
// Small helpers
// ---------------------------------------------------------------------------

pub fn trimmed(value: []const u8) []const u8 {
    return std.mem.trim(u8, value, " \t\r\n");
}

pub fn pathJoin(a: Allocator, parts: []const []const u8) Error![]u8 {
    return std.fs.path.join(a, parts) catch return error.OutOfMemory;
}


/// Reads a file as text, or null when it is not there.
pub fn readFileAlloc(a: Allocator, path: []const u8, max: usize) ?[]u8 {
    const file = iog.openFileAbsolute(path, .{ .mode = .read_only }) catch return null;
    defer iog.close(file);
    return iog.readFileAllocHandle(a, file, max) catch null;
}

pub const Entry = struct { name: []u8, is_file: bool, is_dir: bool };

pub fn listDir(a: Allocator, path: []const u8) Error!?[]Entry {
    var dir = std.Io.Dir.openDirAbsolute(iog.get(), path, .{ .iterate = true }) catch return null;
    defer dir.close(iog.get());
    var out: std.ArrayListUnmanaged(Entry) = .empty;
    errdefer out.deinit(a);
    var it = dir.iterate();
    while (true) {
        const entry = (it.next(iog.get()) catch break) orelse break;
        var is_dir = entry.kind == .directory;
        var is_file = entry.kind == .file;
        if (entry.kind == .sym_link or entry.kind == .unknown) {
            const stat = dir.statFile(iog.get(), entry.name, .{}) catch continue;
            is_dir = stat.kind == .directory;
            is_file = stat.kind == .file;
        }
        try out.append(a, .{ .name = try a.dupe(u8, entry.name), .is_file = is_file, .is_dir = is_dir });
    }
    return try out.toOwnedSlice(a);
}

// ---------------------------------------------------------------------------
// The frontmatter of a definition file
// ---------------------------------------------------------------------------

/// `key: value` lines between two `---` lines, the format the package reads
/// (`src/agents/frontmatter.js`). Values point into the file's bytes.
pub const Frontmatter = struct {
    keys: [48][]const u8 = @splat(""),
    values: [48][]const u8 = @splat(""),
    len: usize = 0,
    /// Everything after the closing `---`.
    rest: []const u8 = "",

    pub fn get(self: *const Frontmatter, key: []const u8) ?[]const u8 {
        for (self.keys[0..self.len], self.values[0..self.len]) |known, value| {
            if (std.mem.eql(u8, known, key)) return value;
        }
        return null;
    }
};

pub fn parseFrontmatter(body_text: []const u8) Frontmatter {
    var out = Frontmatter{ .rest = body_text };
    if (!std.mem.startsWith(u8, body_text, "---")) return out;
    const after = body_text[3..];
    const first_end = std.mem.indexOfScalar(u8, after, '\n') orelse return out;
    if (trimmed(after[0..first_end]).len != 0) return out;
    const start = 3 + first_end + 1;
    const end = std.mem.indexOfPos(u8, body_text, start, "\n---") orelse return out;
    var lines = std.mem.splitScalar(u8, body_text[start..end], '\n');
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const key = trimmed(line[0..colon]);
        var value = trimmed(line[colon + 1 ..]);
        if (value.len >= 2 and value[0] == '"' and value[value.len - 1] == '"') value = trimmed(value[1 .. value.len - 1]);
        if (key.len == 0 or value.len == 0) continue;
        if (out.len == out.keys.len) continue;
        out.keys[out.len] = key;
        out.values[out.len] = value;
        out.len += 1;
    }
    const tail = end + "\n---".len;
    out.rest = if (tail < body_text.len) body_text[tail..] else "";
    return out;
}

pub fn boolField(value: []const u8) ?bool {
    if (std.ascii.eqlIgnoreCase(value, "true")) return true;
    if (std.ascii.eqlIgnoreCase(value, "false")) return false;
    return null;
}

/// `firstNonEmptyLine` (`prompt-workflows.js:33-35`).
pub fn firstLine(a: Allocator, value: []const u8) Error![]u8 {
    var it = std.mem.splitScalar(u8, value, '\n');
    while (it.next()) |line| {
        const t = trimmed(line);
        if (t.len != 0) return try a.dupe(u8, t);
    }
    return try a.dupe(u8, "");
}

// ---------------------------------------------------------------------------
// The agents the package discovers
// ---------------------------------------------------------------------------

/// The scope an agent definition came from, in the package's spelling.
pub const Source = enum {
    project,
    user,
    package,
    builtin,

    pub fn label(self: Source) []const u8 {
        return @tagName(self);
    }

    /// `sourceRank` (`subagents-admin.js:18-27`): project first, then user,
    /// then package, then builtin.
    pub fn rank(self: Source) u8 {
        return switch (self) {
            .project => 0,
            .user => 1,
            .package => 2,
            .builtin => 3,
        };
    }
};

/// One discovered agent definition: `<dir>/<name>.md` with the package's
/// frontmatter.
pub const Agent = struct {
    /// The frontmatter `name`, or the file stem when it has none.
    name: []const u8,
    description: []const u8,
    file_path: []const u8,
    source: Source,
    model: ?[]const u8 = null,
    thinking: ?[]const u8 = null,
    /// `thinking: false` in the frontmatter.
    thinking_off: bool = false,
    system_prompt_mode: ?[]const u8 = null,
    inherit_project_context: ?bool = null,
    inherit_global_context: ?bool = null,
    inherit_skills: ?bool = null,
    tools: ?[]const u8 = null,
    exclude_tools: ?[]const u8 = null,
    skills: ?[]const u8 = null,
    disabled: bool = false,
    /// The body of the definition file.
    body: []const u8 = "",

    /// `defaultSystemPromptMode` (`agents.js:27-29`).
    pub fn promptMode(self: Agent) []const u8 {
        return self.system_prompt_mode orelse (if (std.mem.eql(u8, self.name, "delegate")) "append" else "replace");
    }

    /// `defaultInheritProjectContext` (`agents.js:30-32`).
    pub fn inheritProject(self: Agent) bool {
        return self.inherit_project_context orelse std.mem.eql(u8, self.name, "delegate");
    }

    /// `defaultInheritGlobalContext` (`agents.js:33-35`).
    pub fn inheritGlobal(self: Agent) bool {
        return self.inherit_global_context orelse false;
    }

    /// `defaultInheritSkills` (`agents.js:36-38`).
    pub fn inheritSkills(self: Agent) bool {
        return self.inherit_skills orelse false;
    }

    /// True when the definition names a model of its own. `model: inherit`
    /// (the package's and Claude Code's spelling of "no model of its own")
    /// names none: the child then runs on the model the call names, else on
    /// the run's default, exactly as with no `model` line. Passed through,
    /// it reached the child as `--model inherit` and the child failed.
    pub fn hasModel(self: Agent) bool {
        const model = trimmed(self.model orelse return false);
        return model.len != 0 and !std.ascii.eqlIgnoreCase(model, "inherit");
    }

    pub fn modelOrInherit(self: Agent) []const u8 {
        return if (self.hasModel()) self.model.? else "default / inherit";
    }
};

/// One directory the discovery consulted, for `formatUnknownAgentError`
/// (`agents.js:76-82`).
pub const Directory = struct {
    source: []const u8,
    path: []const u8,
    state: enum { present, empty, missing, not_directory },
    candidates: usize = 0,

    pub fn stateText(self: Directory) []const u8 {
        return switch (self.state) {
            .present => "ok",
            .empty => "present but empty",
            .missing => "missing",
            .not_directory => "not a directory",
        };
    }
};

pub const Discovery = struct {
    agents: []Agent,
    directories: []Directory,
};

fn loadAgent(a: Allocator, path: []const u8, source: Source) Error!?Agent {
    const bytes = readFileAlloc(a, path, 4 * 1024 * 1024) orelse return null;
    const base = std.fs.path.basename(path);
    const stem_end = if (std.mem.endsWith(u8, base, ".md")) base.len - 3 else base.len;
    const stem = try a.dupe(u8, base[0..stem_end]);
    const parsed = parseFrontmatter(bytes);
    var agent = Agent{
        .name = stem,
        .description = "",
        .file_path = try a.dupe(u8, path),
        .source = source,
        .body = try a.dupe(u8, trimmed(parsed.rest)),
    };
    if (parsed.get("name")) |value| agent.name = try a.dupe(u8, trimmed(value));
    agent.description = if (parsed.get("description")) |value| try a.dupe(u8, trimmed(value)) else try firstLine(a, parsed.rest);
    if (parsed.get("model")) |value| agent.model = try a.dupe(u8, trimmed(value));
    if (parsed.get("thinking")) |value| {
        if (boolField(value)) |on| {
            if (!on) agent.thinking_off = true;
        } else agent.thinking = try a.dupe(u8, trimmed(value));
    }
    if (parsed.get("systemPromptMode")) |value| agent.system_prompt_mode = try a.dupe(u8, trimmed(value));
    if (parsed.get("inheritProjectContext")) |value| agent.inherit_project_context = boolField(value);
    if (parsed.get("inheritGlobalContext")) |value| agent.inherit_global_context = boolField(value);
    if (parsed.get("inheritSkills")) |value| agent.inherit_skills = boolField(value);
    if (parsed.get("tools")) |value| agent.tools = try a.dupe(u8, trimmed(value));
    if (parsed.get("excludeTools")) |value| agent.exclude_tools = try a.dupe(u8, trimmed(value));
    if (parsed.get("skills")) |value| agent.skills = try a.dupe(u8, trimmed(value));
    if (parsed.get("disabled")) |value| agent.disabled = boolField(value) orelse false;
    return agent;
}

fn agentLessThan(_: void, left: Agent, right: Agent) bool {
    const order = std.mem.order(u8, left.name, right.name);
    if (order == .lt) return true;
    if (order == .gt) return false;
    return left.source.rank() < right.source.rank();
}

/// The directories the discovery reads: the user definitions under the
/// profile's agent directory, then the project ones (`agents.js:2301-2302`,
/// `:2086-2088`: `<agent dir>/agents`, `<project>/.pi/agents`,
/// `<project>/.agents`).
fn sourceDirs(a: Allocator, cwd: []const u8, agent_dir: ?[]const u8) Error![]Directory {
    var out: std.ArrayListUnmanaged(Directory) = .empty;
    errdefer out.deinit(a);
    if (agent_dir) |dir| {
        try out.append(a, try describeDir(a, "user", try pathJoin(a, &.{ dir, "agents" })));
    }
    // The project directories are joined one component at a time, so the
    // printed path keeps the platform's separator throughout
    // (`agents.js:2086-2088` calls `path.join(project, ".pi", "agents")`).
    try out.append(a, try describeDir(a, "project", try pathJoin(a, &.{ cwd, ".pi", "agents" })));
    try out.append(a, try describeDir(a, "project", try pathJoin(a, &.{ cwd, ".agents" })));
    return try out.toOwnedSlice(a);
}

fn describeDir(a: Allocator, source: []const u8, path: []const u8) Error!Directory {
    const stat = std.Io.Dir.cwd().statFile(iog.get(), path, .{}) catch return .{
        .source = try a.dupe(u8, source),
        .path = try a.dupe(u8, path),
        .state = .missing,
    };
    if (stat.kind != .directory) return .{ .source = try a.dupe(u8, source), .path = try a.dupe(u8, path), .state = .not_directory };
    var candidates: usize = 0;
    if (try listDir(a, path)) |list| {
        for (list) |entry| {
            if (entry.is_file and std.mem.endsWith(u8, entry.name, ".md")) candidates += 1;
        }
    }
    return .{
        .source = try a.dupe(u8, source),
        .path = try a.dupe(u8, path),
        .state = if (candidates == 0) .empty else .present,
        .candidates = candidates,
    };
}

/// Every agent definition the package would list, sorted the way the admin
/// panel sorts them (`subagents-admin.js:33`).
pub fn discover(a: Allocator, cwd: []const u8, agent_dir: ?[]const u8) Error!Discovery {
    const dirs = try sourceDirs(a, cwd, agent_dir);
    var agents: std.ArrayListUnmanaged(Agent) = .empty;
    errdefer agents.deinit(a);
    for (dirs) |dir| {
        if (dir.state == .missing or dir.state == .not_directory) continue;
        const entries = (try listDir(a, dir.path)) orelse continue;
        const source: Source = if (std.mem.eql(u8, dir.source, "project")) .project else .user;
        for (entries) |entry| {
            if (!entry.is_file or !std.mem.endsWith(u8, entry.name, ".md")) continue;
            const loaded = (try loadAgent(a, try pathJoin(a, &.{ dir.path, entry.name }), source)) orelse continue;
            try agents.append(a, loaded);
        }
    }
    std.mem.sort(Agent, agents.items, {}, agentLessThan);
    return .{ .agents = try agents.toOwnedSlice(a), .directories = dirs };
}


pub fn appendAgentLines(a: Allocator, out: *std.ArrayListUnmanaged(u8), agents: []const Agent) Error!void {
    if (agents.len == 0) {
        try out.appendSlice(a, "\n- (none)");
        return;
    }
    for (agents) |agent| try out.print(a, "\n- {s} ({s})", .{ agent.name, agent.source.label() });
}


/// The `formatUnknownAgentError` text (`agents.js:75-95`) of a name no
/// definition file declares.
pub fn unknownText(a: Allocator, cwd: []const u8, name: []const u8, found: Discovery) Error![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(a);
    try out.print(a, "Unknown agent: {s}\nEffective cwd: {s}\nConsulted agent-definition directories:", .{ name, cwd });
    if (found.directories.len == 0) try out.appendSlice(a, "\n- (none)");
    for (found.directories) |dir| {
        try out.print(a, "\n- {s}: {s} ({s})", .{ dir.source, dir.path, dir.stateText() });
    }
    try out.appendSlice(a, "\nDiscovered agents:");
    try appendAgentLines(a, &out, found.agents);
    return try out.toOwnedSlice(a);
}


// ---------------------------------------------------------------------------
// Resolving a name
// ---------------------------------------------------------------------------

/// True when the name is one a child may play. The name reaches a file name
/// (the refinement overlay), so it must not be able to name a path.
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    for (name) |c| {
        if (std.ascii.isAlphanumeric(c)) continue;
        if (c == '-' or c == '_' or c == '.') continue;
        return false;
    }
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    return true;
}

/// Why a definition cannot start a child, or null when it can. The text is
/// owned by `a`.
pub fn validate(a: Allocator, agent: Agent) Error!?[]u8 {
    if (!validName(agent.name)) {
        return try std.fmt.allocPrint(a, "Agent '{s}' ({s}) has a name a child cannot play: use 1 to 64 letters, digits, '-', '_' or '.'.", .{ agent.name, agent.file_path });
    }
    if (agent.system_prompt_mode) |mode| {
        if (!std.mem.eql(u8, mode, "replace") and !std.mem.eql(u8, mode, "append")) {
            return try std.fmt.allocPrint(a, "Agent '{s}' ({s}) has systemPromptMode '{s}'; the values are replace and append.", .{ agent.name, agent.file_path, mode });
        }
    }
    if (agent.body.len > max_prompt_bytes) {
        return try std.fmt.allocPrint(a, "Agent '{s}' ({s}) has a system prompt of {d} bytes; a child takes at most {d}.", .{ agent.name, agent.file_path, agent.body.len, max_prompt_bytes });
    }
    return null;
}

/// What a name resolved to.
pub const Resolution = union(enum) {
    /// The one definition the child plays.
    found: Agent,
    /// No definition has this name.
    missing,
    /// The definition is marked `disabled: true`.
    disabled: Agent,
    /// Several definitions of the same scope have this name.
    ambiguous: []const Agent,
    /// The definition cannot start a child; the text is owned by the
    /// allocator `resolve` was given.
    invalid: []u8,
};

/// The definition of `name`: the project's ahead of the user's (`discover`
/// sorts by the package's source rank), refused when two of the best scope
/// share the name.
pub fn resolve(a: Allocator, found: Discovery, name: []const u8) Error!Resolution {
    var best: ?Agent = null;
    var ties: std.ArrayListUnmanaged(Agent) = .empty;
    defer ties.deinit(a);
    for (found.agents) |agent| {
        if (!std.mem.eql(u8, agent.name, name)) continue;
        if (best) |first| {
            if (agent.source.rank() == first.source.rank()) try ties.append(a, agent);
            continue;
        }
        best = agent;
        try ties.append(a, agent);
    }
    const chosen = best orelse return .missing;
    if (ties.items.len > 1) return .{ .ambiguous = try a.dupe(Agent, ties.items) };
    if (chosen.disabled) return .{ .disabled = chosen };
    if (try validate(a, chosen)) |why| return .{ .invalid = why };
    return .{ .found = chosen };
}

/// The answer of `{action:"list"}`: the agents a call can name, with what the
/// child will play. pz's own plain list: the package's `list` result is not
/// documented in this repository.
pub fn listText(a: Allocator, found: Discovery) Error![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(a);
    var count: usize = 0;
    var i: usize = 0;
    while (i < found.agents.len) {
        var end = i + 1;
        while (end < found.agents.len and std.mem.eql(u8, found.agents[end].name, found.agents[i].name)) end += 1;
        const first = found.agents[i];
        if (!first.disabled) {
            if (count == 0) try out.appendSlice(a, "Agents (name, scope, description, model):");
            count += 1;
            try out.print(a, "\n- {s} ({s}): {s}", .{ first.name, first.source.label(), first.description });
            if (first.hasModel()) try out.print(a, " [model: {s}]", .{first.model.?});
            for (found.agents[i + 1 .. end]) |other| {
                const same = other.source.rank() == first.source.rank();
                try out.print(a, "\n  also in {s}: {s}{s}", .{ other.source.label(), other.file_path, if (same) " (same scope: the name is ambiguous and cannot be launched)" else "" });
            }
        }
        i = end;
    }
    if (count == 0) {
        try out.appendSlice(a, "Agents: (none). Consulted agent-definition directories:");
        for (found.directories) |dir| try out.print(a, "\n- {s}: {s} ({s})", .{ dir.source, dir.path, dir.stateText() });
        if (found.directories.len == 0) try out.appendSlice(a, "\n- (none)");
    }
    return try out.toOwnedSlice(a);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

/// A temporary profile agent directory and project directory, for tests that
/// need a run whose `subagent` tool can resolve names.
pub const TestDirs = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    agent_dir: []const u8,
    cwd: []const u8,

    pub fn init() !TestDirs {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const root = try iog.realpathAlloc(a, tmp.dir, ".");
        try iog.makePath(tmp.dir, "agent");
        try iog.makePath(tmp.dir, "project");
        return .{
            .tmp = tmp,
            .arena = arena,
            .agent_dir = try std.fs.path.join(a, &.{ root, "agent" }),
            .cwd = try std.fs.path.join(a, &.{ root, "project" }),
        };
    }

    pub fn deinit(self: *TestDirs) void {
        self.arena.deinit();
        self.tmp.cleanup();
    }

    pub fn write(self: *TestDirs, relative: []const u8, bytes: []const u8) !void {
        if (std.fs.path.dirname(relative)) |dir| try iog.makePath(self.tmp.dir, dir);
        try iog.writeFile(self.tmp.dir, relative, bytes);
    }

    /// One definition file per name (`You are the <name>.`), and `run` pointed
    /// at the directories.
    pub fn useFor(self: *TestDirs, run: anytype, names: []const []const u8) !void {
        const a = self.arena.allocator();
        for (names) |name| {
            const rel = try std.fmt.allocPrint(a, "agent/agents/{s}.md", .{name});
            const body = try std.fmt.allocPrint(a, "You are the {s}.", .{name});
            try self.write(rel, body);
        }
        run.agent_dirs = .{ .cwd = self.cwd, .agent_dir = self.agent_dir };
    }
};

test "a profile agent resolves with its body, model and thinking, and the frontmatter is not in the body" {
    var dirs = try TestDirs.init();
    defer dirs.deinit();
    const a = dirs.arena.allocator();
    try dirs.write("agent/agents/deepseek-worker.md",
        \\---
        \\description: Writes the change
        \\model: acme/m2
        \\thinking: high
        \\systemPromptMode: append
        \\---
        \\You are the worker.
    );
    const found = try discover(a, dirs.cwd, dirs.agent_dir);
    switch (try resolve(a, found, "deepseek-worker")) {
        .found => |agent| {
            try std.testing.expectEqualStrings("You are the worker.", agent.body);
            try std.testing.expectEqualStrings("acme/m2", agent.model.?);
            try std.testing.expectEqualStrings("high", agent.thinking.?);
            try std.testing.expectEqualStrings("append", agent.promptMode());
            try std.testing.expectEqual(Source.user, agent.source);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "a definition's tools and excludeTools reach the call, and an empty list is none" {
    var dirs = try TestDirs.init();
    defer dirs.deinit();
    const a = dirs.arena.allocator();
    try dirs.write("agent/agents/reviewer.md",
        \\---
        \\description: Reviews a diff
        \\tools: read, grep, find, ls
        \\excludeTools: bash
        \\---
        \\You are the reviewer.
    );
    try dirs.write("agent/agents/open.md",
        \\---
        \\description: Any tool
        \\tools:
        \\---
        \\You are open.
    );
    const found = try discover(a, dirs.cwd, dirs.agent_dir);
    const subagents = @import("subagents.zig");
    switch (try resolve(a, found, "reviewer")) {
        .found => |agent| {
            var args: subagents.SubagentArgs = .{ .agent = "reviewer", .task = "t" };
            try subagents.applyDefinition(std.testing.failing_allocator, &args, agent);
            try std.testing.expectEqualStrings("read, grep, find, ls", args.tools.?);
            try std.testing.expectEqualStrings("bash", args.exclude_tools.?);
        },
        else => return error.TestUnexpectedResult,
    }
    switch (try resolve(a, found, "open")) {
        .found => |agent| {
            var args: subagents.SubagentArgs = .{ .agent = "open", .task = "t" };
            try subagents.applyDefinition(std.testing.failing_allocator, &args, agent);
            try std.testing.expect(args.tools == null);
            try std.testing.expect(args.exclude_tools == null);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "model: inherit names no model, so the child gets no --model" {
    var dirs = try TestDirs.init();
    defer dirs.deinit();
    const a = dirs.arena.allocator();
    try dirs.write("agent/agents/scout.md",
        \\---
        \\description: Finds the files a task touches
        \\model: inherit
        \\---
        \\You are the scout.
    );
    const found = try discover(a, dirs.cwd, dirs.agent_dir);
    switch (try resolve(a, found, "scout")) {
        .found => |agent| {
            try std.testing.expect(!agent.hasModel());
            try std.testing.expectEqualStrings("default / inherit", agent.modelOrInherit());
            var args: @import("subagents.zig").SubagentArgs = .{ .agent = "scout", .task = "t" };
            try @import("subagents.zig").applyDefinition(std.testing.failing_allocator, &args, agent);
            try std.testing.expect(args.model == null);
            try std.testing.expectEqualStrings("You are the scout.", args.system_prompt.?);
        },
        else => return error.TestUnexpectedResult,
    }
}

// A list that mixes names with `+name`/`-name` ended a pi-profile child
// through the parser's error exit, and the parent saw only a closed channel.
// A trailing comma made a native child refuse the list.
test "an agent that is told to ask its parent hears that nobody answers here" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const subagents = @import("subagents.zig");
    var args: subagents.SubagentArgs = .{ .agent = "worker", .task = "t" };
    try subagents.applyDefinition(arena.allocator(), &args, .{ .name = "worker", .description = "", .file_path = "", .source = .user, .body = "If you are stuck, use `contact_supervisor` and wait." });
    try std.testing.expect(std.mem.startsWith(u8, args.system_prompt.?, "If you are stuck, use `contact_supervisor` and wait.\n\nThere is no `contact_supervisor` tool in this run"));
}

test "a mixed tools list is refused by name before a child starts, and empty entries are dropped" {
    var dirs = try TestDirs.init();
    defer dirs.deinit();
    const a = dirs.arena.allocator();
    try dirs.write("agent/agents/mixed.md",
        \\---
        \\description: Mixed list
        \\tools: read, -bash
        \\---
        \\You are mixed.
    );
    try dirs.write("agent/agents/trailing.md",
        \\---
        \\description: Trailing commas
        \\tools: read, grep,
        \\excludeTools: bash,
        \\---
        \\You are trailing.
    );
    const subagents = @import("subagents.zig");
    const where: subagents.AgentDirs = .{ .cwd = dirs.cwd, .agent_dir = dirs.agent_dir };

    var mixed: subagents.SubagentArgs = .{ .agent = "mixed", .task = "t" };
    const why = (try subagents.resolveArgs(a, where, &mixed)) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, why, "Agent 'mixed'") != null);
    try std.testing.expect(std.mem.indexOf(u8, why, "cannot be mixed with +name or -name entries") != null);
    try std.testing.expect(mixed.tools == null);

    var trailing: subagents.SubagentArgs = .{ .agent = "trailing", .task = "t" };
    try std.testing.expect((try subagents.resolveArgs(a, where, &trailing)) == null);
    try std.testing.expectEqualStrings("read,grep", trailing.tools orelse return error.TestUnexpectedResult);
    try std.testing.expectEqualStrings("bash", trailing.exclude_tools orelse return error.TestUnexpectedResult);
}

test "the project definition wins over the user one, and two of one scope are ambiguous" {
    var dirs = try TestDirs.init();
    defer dirs.deinit();
    const a = dirs.arena.allocator();
    try dirs.write("agent/agents/x.md", "user body");
    try dirs.write("project/.agents/x.md", "project body");
    var found = try discover(a, dirs.cwd, dirs.agent_dir);
    switch (try resolve(a, found, "x")) {
        .found => |agent| {
            try std.testing.expectEqualStrings("project body", agent.body);
            try std.testing.expectEqual(Source.project, agent.source);
        },
        else => return error.TestUnexpectedResult,
    }
    try dirs.write("project/.pi/agents/x.md", "other project body");
    found = try discover(a, dirs.cwd, dirs.agent_dir);
    switch (try resolve(a, found, "x")) {
        .ambiguous => |list| try std.testing.expectEqual(@as(usize, 2), list.len),
        else => return error.TestUnexpectedResult,
    }
}

test "a missing, disabled or invalid definition does not resolve" {
    var dirs = try TestDirs.init();
    defer dirs.deinit();
    const a = dirs.arena.allocator();
    try dirs.write("agent/agents/off.md", "---\ndisabled: true\n---\nbody");
    try dirs.write("agent/agents/odd.md", "---\nsystemPromptMode: merge\n---\nbody");
    try dirs.write("agent/agents/spaced.md", "---\nname: two words\n---\nbody");
    const found = try discover(a, dirs.cwd, dirs.agent_dir);
    try std.testing.expectEqual(std.meta.Tag(Resolution).missing, std.meta.activeTag(try resolve(a, found, "ghost")));
    try std.testing.expectEqual(std.meta.Tag(Resolution).disabled, std.meta.activeTag(try resolve(a, found, "off")));
    switch (try resolve(a, found, "odd")) {
        .invalid => |why| try std.testing.expect(std.mem.indexOf(u8, why, "systemPromptMode 'merge'") != null),
        else => return error.TestUnexpectedResult,
    }
    switch (try resolve(a, found, "two words")) {
        .invalid => |why| try std.testing.expect(std.mem.indexOf(u8, why, "cannot play") != null),
        else => return error.TestUnexpectedResult,
    }
}

test "the list names the agents, skips disabled ones and shows the model" {
    var dirs = try TestDirs.init();
    defer dirs.deinit();
    const a = dirs.arena.allocator();
    try dirs.write("agent/agents/worker.md", "---\ndescription: Writes\nmodel: acme/m2\n---\nbody");
    try dirs.write("agent/agents/off.md", "---\ndisabled: true\n---\nbody");
    const found = try discover(a, dirs.cwd, dirs.agent_dir);
    const text = try listText(a, found);
    try std.testing.expectEqualStrings("Agents (name, scope, description, model):\n- worker (user): Writes [model: acme/m2]", text);
    var empty = try TestDirs.init();
    defer empty.deinit();
    const none = try listText(a, try discover(a, empty.cwd, empty.agent_dir));
    try std.testing.expect(std.mem.startsWith(u8, none, "Agents: (none). Consulted agent-definition directories:\n- user: "));
}
