//! The files of the `pi-dynamic-workflows` package that pz shares with it: the
//! saved scripts, the model behind each tier and the settings.
//!
//! A saved workflow is one JSON record, `<name>.json`, with the script in
//! `script` or in the file that `scriptPath` names beside it. The records of a
//! project come before the user's, as in the package. The package also reads
//! `.pi/workflows/saved` inside the project. pz does not: a cloned repository
//! could put its own script under a name the person knows.
const std = @import("std");
const iog = @import("iog");
const fs_secure = @import("fs_secure.zig");
const advisor = @import("tools/plugins/advisor.zig");
const subagents = @import("subagents.zig");

const Allocator = std.mem.Allocator;

pub const max_script_bytes = 256 * 1024;
const max_record_bytes = 4 * max_script_bytes;

/// The profile's `workflows/settings.json`, as far as pz acts on it.
pub const Settings = struct {
    defaultAgentRetries: ?u32 = null,
    defaultConcurrency: ?u32 = null,
    defaultAgentTimeoutMs: ?u64 = null,
    defaultTokenBudget: ?u64 = null,
    /// Tools an agent of a workflow does not get.
    excludeSubagentTools: ?[]const []const u8 = null,
};

/// The profile's `workflows/model-tiers.json`: the model a `tier` stands for.
/// An agent that names no tier does not use the file: it runs on the session's
/// own model (`model_tags.zig`).
pub const Tiers = struct { tiers: std.json.ArrayHashMap([]const u8) = .{} };

pub const Saved = struct { name: []const u8, description: []const u8 = "", script: []const u8 };

/// The package's `workflowHomeDir`: beside the default agent folder
/// (`~/.pi/workflows`), and inside any other one.
fn home(a: Allocator, agent_dir: []const u8) Allocator.Error![]const u8 {
    if (std.fs.path.dirname(agent_dir)) |parent| {
        if (std.mem.eql(u8, std.fs.path.basename(agent_dir), "agent") and std.mem.eql(u8, std.fs.path.basename(parent), ".pi"))
            return std.fs.path.join(a, &.{ parent, "workflows" });
    }
    return std.fs.path.join(a, &.{ agent_dir, "workflows" });
}

/// The package's `workflowProjectKey`: the folder's name and a hash of its path.
fn projectKey(a: Allocator, cwd: []const u8) Allocator.Error![]const u8 {
    var slug: std.ArrayListUnmanaged(u8) = .empty;
    var gap = false;
    for (std.fs.path.basename(cwd)) |c| {
        const low = std.ascii.toLower(c);
        const kept = std.ascii.isAlphanumeric(low) or low == '.' or low == '_' or low == '-';
        // A run of other characters is one dash.
        if (kept) try slug.append(a, low) else if (!gap) try slug.append(a, '-');
        gap = !kept;
    }
    const trimmed = std.mem.trim(u8, slug.items, "-");
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(cwd, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    return std.fmt.allocPrint(a, "{s}-{s}", .{ if (trimmed.len == 0) "project" else trimmed[0..@min(trimmed.len, 48)], hex[0..12] });
}

/// Where records are looked for, in order: the project's, then the user's.
fn savedDirs(a: Allocator, dirs: subagents.AgentDirs) Allocator.Error![]const []const u8 {
    const root = try home(a, dirs.agent_dir orelse return &.{});
    const out = try a.alloc([]const u8, 2);
    out[0] = try std.fs.path.join(a, &.{ root, "projects", try projectKey(a, dirs.cwd), "saved" });
    out[1] = try std.fs.path.join(a, &.{ root, "saved" });
    return out;
}

/// A file of the workflow folder as `T`, or `T`'s defaults when there is none.
pub fn read(comptime T: type, a: Allocator, dirs: subagents.AgentDirs, file: []const u8) !T {
    const root = try home(a, dirs.agent_dir orelse return .{});
    const path = try std.fs.path.join(a, &.{ root, file });
    const bytes = iog.cwd().readFileAlloc(iog.get(), path, a, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return err,
    };
    return std.json.parseFromSliceLeaky(T, a, bytes, .{ .ignore_unknown_fields = true });
}

/// A name that is one file name on every system, and one word of a command.
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 128 or name[0] == '.') return false;
    for (name) |c| if (c <= ' ' or c == 0x7f or std.mem.indexOfScalar(u8, "/\\:*?\"<>|", c) != null) return false;
    return true;
}

fn readRecord(a: Allocator, dir: []const u8, name: []const u8) !?Saved {
    const path = try std.fmt.allocPrint(a, "{s}{c}{s}.json", .{ dir, std.fs.path.sep, name });
    const bytes = iog.cwd().readFileAlloc(iog.get(), path, a, .limited(max_record_bytes)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    const Record = struct { description: []const u8 = "", script: ?[]const u8 = null, scriptPath: ?[]const u8 = null };
    const record = try std.json.parseFromSliceLeaky(Record, a, bytes, .{ .ignore_unknown_fields = true });
    const script = record.script orelse blk: {
        // The file is beside the record: a path could leave the folder.
        const file = record.scriptPath orelse return error.NoScript;
        if (!validName(file)) return error.BadScriptPath;
        break :blk try iog.cwd().readFileAlloc(iog.get(), try std.fs.path.join(a, &.{ dir, file }), a, .limited(max_script_bytes));
    };
    return .{ .name = name, .description = record.description, .script = script };
}

/// The saved workflow with this name, or null.
pub fn load(a: Allocator, dirs: subagents.AgentDirs, name: []const u8) !?Saved {
    if (!validName(name)) return null;
    for (try savedDirs(a, dirs)) |dir| if (try readRecord(a, dir, name)) |found| return found;
    return null;
}

/// Every saved workflow that can run, sorted by name. A record that cannot be
/// read is left out here; `load` says what is wrong with it.
pub fn list(a: Allocator, dirs: subagents.AgentDirs) ![]Saved {
    var out: std.ArrayListUnmanaged(Saved) = .empty;
    for (try savedDirs(a, dirs)) |path| {
        var dir = iog.cwd().openDir(iog.get(), path, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => continue,
            else => return err,
        };
        defer dir.close(iog.get());
        var it = dir.iterate();
        next: while (try it.next(iog.get())) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".json")) continue;
            const name = try a.dupe(u8, entry.name[0 .. entry.name.len - ".json".len]);
            if (!validName(name)) continue;
            for (out.items) |known| if (std.mem.eql(u8, known.name, name)) continue :next;
            const found = readRecord(a, path, name) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            try out.append(a, found orelse continue);
        }
    }
    std.mem.sort(Saved, out.items, {}, struct {
        fn less(_: void, left: Saved, right: Saved) bool {
            return std.mem.order(u8, left.name, right.name) == .lt;
        }
    }.less);
    return out.items;
}

pub const Written = struct { path: []const u8, replaced: bool };

/// Saves a record where one with its name is already, else in the user's
/// folder. The one it replaces stays beside it as `<name>.json.bak`.
pub fn save(a: Allocator, dirs: subagents.AgentDirs, saved: Saved) !Written {
    if (!validName(saved.name)) return error.BadName;
    const places = try savedDirs(a, dirs);
    if (places.len == 0) return error.NoProfile;
    const file = try std.fmt.allocPrint(a, "{s}.json", .{saved.name});
    const text = try std.json.Stringify.valueAlloc(a, .{
        .name = saved.name,
        .description = saved.description,
        .script = saved.script,
        .savedAt = try advisor.isoTimestamp(a, iog.unixMilli()),
    }, .{ .whitespace = .indent_2 });
    for (places) |place| {
        const path = try std.fs.path.join(a, &.{ place, file });
        const before = iog.cwd().readFileAlloc(iog.get(), path, a, .limited(max_record_bytes)) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        var dir = try iog.cwd().openDir(iog.get(), place, .{});
        defer dir.close(iog.get());
        try fs_secure.atomicWriteAt(dir, try std.fmt.allocPrint(a, "{s}.bak", .{file}), before);
        try fs_secure.atomicWriteAt(dir, file, text);
        return .{ .path = path, .replaced = true };
    }
    const place = places[places.len - 1];
    try iog.cwd().createDirPath(iog.get(), place);
    var dir = try iog.cwd().openDir(iog.get(), place, .{});
    defer dir.close(iog.get());
    try fs_secure.atomicWriteAt(dir, file, text);
    return .{ .path = try std.fs.path.join(a, &.{ place, file }), .replaced = false };
}

const testing = std.testing;
const TestDirs = @import("subagent_agents.zig").TestDirs;

test "WORKFLOW saved records are the package's: inline or beside, the project's first, and nothing leaves the folder" {
    var dirs = try TestDirs.init();
    defer dirs.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const at: subagents.AgentDirs = .{ .cwd = dirs.cwd, .agent_dir = dirs.agent_dir };
    try dirs.write("agent/workflows/saved/inline.json", "{\"name\":\"inline\",\"description\":\"User\",\"script\":\"return 1\",\"location\":\"user\"}");
    try dirs.write("agent/workflows/saved/beside.json", "{\"name\":\"beside\",\"scriptPath\":\"beside.js\"}");
    try dirs.write("agent/workflows/saved/beside.js", "return 2");
    try dirs.write("agent/workflows/saved/broken.json", "{");
    try dirs.write("agent/workflows/secret.js", "return 3");
    try dirs.write("agent/workflows/saved/escape.json", "{\"name\":\"escape\",\"scriptPath\":\"../secret.js\"}");
    const own = try std.fmt.allocPrint(a, "agent/workflows/projects/{s}/saved/inline.json", .{try projectKey(a, dirs.cwd)});
    try dirs.write(own, "{\"name\":\"inline\",\"description\":\"Project\",\"script\":\"return 9\"}");
    const all = try list(a, at);
    try testing.expectEqual(@as(usize, 2), all.len);
    try testing.expectEqualStrings("return 2", all[0].script);
    try testing.expectEqualStrings("Project", all[1].description);
    try testing.expectError(error.BadScriptPath, load(a, at, "escape"));
    try testing.expect(try load(a, at, "../secret") == null);
    try testing.expect(try load(a, at, "nope") == null);
    // The project's record is replaced where it is, and the old one stays.
    const written = try save(a, at, .{ .name = "inline", .description = "New", .script = "return 10" });
    try testing.expect(written.replaced);
    try testing.expectEqualStrings("return 10", (try load(a, at, "inline")).?.script);
    const old = try dirs.tmp.dir.readFileAlloc(iog.get(), try std.fmt.allocPrint(a, "{s}.bak", .{own}), a, .limited(4096));
    try testing.expect(std.mem.indexOf(u8, old, "return 9") != null);
    try testing.expectError(error.BadName, save(a, at, .{ .name = "a b", .script = "" }));
}

test "WORKFLOW the folder and the project key are the package's" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sep = std.fs.path.sep_str;
    try testing.expectEqualStrings("/u/.pi" ++ sep ++ "workflows", try home(a, "/u/.pi/agent"));
    try testing.expectEqualStrings("/u/.pi/agent-own" ++ sep ++ "workflows", try home(a, "/u/.pi/agent-own"));
    // node: createHash("sha256").update("/work/My Project!").digest("hex").slice(0, 12)
    try testing.expectEqualStrings("my-project-4861808f7f47", try projectKey(a, "/work/My Project!"));
}
