//! PZZ-13: the permission modes of a run: ask, accept edits, full.
//!
//! `full` is the default and asks nothing of its own, so a run that names no
//! mode behaves exactly as pz did. `ask` asks before every call that is not a
//! known read. `accept edits` asks for the same calls, except pz's own `edit`
//! and `write` of a file inside the working folder.
//!
//! The mode is a limit a child agent inherits: `childMode` keeps or lowers it,
//! never raises it.
//!
//! With no person to ask, a question is a refusal the model reads: `refusalText`.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const tools = @import("tools.zig");

pub const Mode = enum(u8) { ask, accept_edits, full };

/// The settings key. It takes the same names as `--permission-mode`.
pub const setting_key = "permissionMode";

/// The names a person can write, for an error that has to list them.
pub const valid_names = "ask, accept-edits, full";

/// Parse the value of the settings key. A value that names no mode stops the
/// run: a typo must not quietly become `full`.
pub fn parseSetting(text: []const u8) error{InvalidPermissionMode}!Mode {
    return parse(text) orelse error.InvalidPermissionMode;
}

/// The mode of a run: the `--permission-mode` flag, then the `permissionMode`
/// setting, then `full`.
pub fn effective(flag: ?Mode, setting: ?Mode) Mode {
    return flag orelse setting orelse .full;
}

/// The order of the modes: 0 is the most limited.
pub fn rank(m: Mode) usize {
    return switch (m) {
        .ask => 0,
        .accept_edits => 1,
        .full => 2,
    };
}

/// The mode of a child that asks for `child` under a parent in `parent`: what
/// it asked for, lowered to the parent's when that is less.
pub fn childMode(parent: Mode, child: Mode) Mode {
    return if (rank(child) <= rank(parent)) child else parent;
}

/// The name a person reads.
pub fn label(m: Mode) []const u8 {
    return switch (m) {
        .ask => "ask",
        .accept_edits => "accept edits",
        .full => "full",
    };
}

/// The name the flag and the setting take.
pub fn name(m: Mode) []const u8 {
    return switch (m) {
        .ask => "ask",
        .accept_edits => "accept-edits",
        .full => "full",
    };
}

pub fn parse(text: []const u8) ?Mode {
    for (std.enums.values(Mode)) |m| if (std.mem.eql(u8, text, name(m))) return m;
    return null;
}

/// The next mode of a key that steps through them.
pub fn cycle(m: Mode) Mode {
    return switch (m) {
        .ask => .accept_edits,
        .accept_edits => .full,
        .full => .ask,
    };
}

/// Where the key comes to, from `from` under `most`.
pub const Step = struct {
    mode: Mode,
    /// The mode that would have been next, when `most` keeps it out.
    kept_out: ?Mode = null,
};

/// One press of the key that steps through the modes. A mode above `most` is
/// passed over, and the round begins again with `ask`.
pub fn step(from: Mode, most: Mode) Step {
    const next = cycle(from);
    if (rank(next) <= rank(most)) return .{ .mode = next };
    return .{ .mode = .ask, .kept_out = next };
}

// The mode of the session this process runs, and the most it may be: in a child
// agent, the mode of its parent.
var session_mode: std.atomic.Value(Mode) = .init(.full);
var session_limit: std.atomic.Value(Mode) = .init(.full);

/// A turn that follows the session reads this before each tool call, and a child
/// agent gets it when it is started, whichever tool starts it.
pub fn current() Mode {
    return childMode(session_limit.load(.acquire), session_mode.load(.acquire));
}

pub fn setCurrent(m: Mode) void {
    session_mode.store(m, .release);
}

/// What a child agent process does with the mode its parent gave it: nothing
/// that comes later, a flag, a setting or a key, goes above it.
pub fn limitTo(parent: Mode) void {
    session_limit.store(childMode(session_limit.load(.acquire), parent), .release);
}

/// The most the session may have.
pub fn limit() Mode {
    return session_limit.load(.acquire);
}

/// Whether the call is known to change nothing a person would want to be asked
/// about. A tool pz does not know this of is not a read.
///
/// `todo_write` changes the run's own list in memory and nothing else. A
/// `codemode` script can do nothing but call tools, and each of those calls
/// comes here by itself. An MCP server's own word that a tool only reads is not
/// knowledge, and a web request can carry out what the model has read.
pub fn reads(args: tools.Call.Args) bool {
    return switch (args) {
        .read, .grep, .find, .ls, .todo_read, .todo_write, .tool_search, .ask, .skill, .codemode => true,
        .plugin => |call| tools.plugin.readsOnly(call.name, call.args_json),
        .write, .edit, .bash, .agent, .web, .apply_patch, .mcp => false,
    };
}

/// The path pz's own `edit` or `write` opens, or null for every other call. A
/// Pi run has resolved it before: `pi.abs` is the file the tool opens.
fn editedPath(args: tools.Call.Args) ?[]const u8 {
    return switch (args) {
        .edit => |a| if (a.pi) |pi| pi.abs else a.path,
        .write => |a| if (a.pi) |pi| pi.abs else a.path,
        else => null,
    };
}

/// The mode a run carries, and the folder its edits are judged against.
pub const Policy = struct {
    mode: Mode = .full,
    /// The working folder: where the run works, not the repository around it.
    /// Null accepts no edit.
    root: ?[]const u8 = null,
    /// The run follows the mode of the session, which a key can change while
    /// the run works. `mode` is then the one it started with.
    live: bool = false,
    /// The folder of the Pi profile the run uses, which can have any name.
    profile_dir: ?[]const u8 = null,

    /// The policy one call is judged by. Take it once per call, so the question
    /// and the refusal name the mode that asked.
    pub fn now(self: Policy) Policy {
        var out = self;
        if (self.live) out.mode = current();
        return out;
    }

    /// Whether the call needs a person's answer first.
    pub fn asks(self: Policy, alloc: std.mem.Allocator, args: tools.Call.Args) bool {
        if (self.mode == .full or reads(args)) return false;
        return self.mode == .ask or !self.inFolder(alloc, args);
    }

    /// An edit or write of a file inside the working folder that does nothing by
    /// itself later.
    fn inFolder(self: Policy, alloc: std.mem.Allocator, args: tools.Call.Args) bool {
        const root = self.root orelse return false;
        const path = editedPath(args) orelse return false;
        return staysInside(alloc, root, path) and !actsLater(alloc, root, self.profile_dir, path);
    }

    /// Whether the file is inside the folder and asked about all the same.
    fn isKept(self: Policy, alloc: std.mem.Allocator, args: tools.Call.Args) bool {
        const root = self.root orelse return false;
        return staysInside(alloc, root, editedPath(args) orelse return false);
    }

    /// Why the call needs an answer, for the person who gives it.
    pub fn questionAlloc(self: Policy, alloc: std.mem.Allocator, args: tools.Call.Args, summary: []const u8) ![]u8 {
        const edit = self.mode == .accept_edits and editedPath(args) != null;
        const kept = edit and self.isKept(alloc, args);
        return std.fmt.allocPrint(alloc, "Run {s}? {s}The permission mode is \"{s}\".", .{
            summary,
            if (kept)
                "The file belongs to git or to pz's own settings, where it can run commands later. "
            else if (edit)
                "The file is not inside the working folder. "
            else
                "",
            label(self.mode),
        });
    }

    /// The mode and the folder, for the refusal the model reads.
    pub fn describe(self: Policy, alloc: std.mem.Allocator) ![]const u8 {
        if (self.root) |root| return std.fmt.allocPrint(alloc, "mode \"{s}\" over {s}", .{ label(self.mode), root });
        return std.fmt.allocPrint(alloc, "mode \"{s}\" with no working folder known", .{label(self.mode)});
    }
};

/// What the model reads when a call needs an answer and there is nobody to
/// give it.
pub fn refusalText(alloc: std.mem.Allocator, where: []const u8, summary: []const u8) ![]const u8 {
    return std.fmt.allocPrint(
        alloc,
        "approval required: pz runs in {s} and there is no person to ask. {s} was refused; the model may continue without it or ask the operator to switch the mode.",
        .{ where, summary },
    );
}

/// What the model reads when the person was asked and did not approve.
pub fn deniedText(alloc: std.mem.Allocator, mode: Mode, summary: []const u8) ![]const u8 {
    return std.fmt.allocPrint(
        alloc,
        "approval denied: the person was asked and did not approve {s} (permission mode \"{s}\"). Do not try it again in another way.",
        .{ summary, label(mode) },
    );
}

/// What the model reads when the person was asked and nobody answered in time.
pub fn unansweredText(alloc: std.mem.Allocator, mode: Mode, summary: []const u8) ![]const u8 {
    return std.fmt.allocPrint(
        alloc,
        "approval denied: the person was asked about {s} and nobody answered in time (permission mode \"{s}\"). It did not run. Do not try it again in another way.",
        .{ summary, label(mode) },
    );
}

/// Whether `path` is a file inside `root` once every link on the way is
/// followed. A file that does not exist yet is judged by the nearest folder
/// above it that does. Anything that cannot be settled is not inside.
pub fn staysInside(alloc: std.mem.Allocator, root: []const u8, path: []const u8) bool {
    alloc.free(realInside(alloc, root, path) orelse return false);
    return true;
}

/// The path of such a file with every link on the way followed, or null when it
/// is not inside. The caller owns it.
fn realInside(alloc: std.mem.Allocator, root: []const u8, path: []const u8) ?[]u8 {
    const real_root = iog.realpathAlloc(alloc, iog.cwd(), root) catch return null;
    defer alloc.free(real_root);
    const real = realFile(alloc, root, path) orelse return null;
    if (within(real_root, real, builtin.os.tag == .windows)) return real;
    alloc.free(real);
    return null;
}

/// The file pz's own `edit` or `write` changes, by where it really is, or null
/// for every other call and when that cannot be settled. The caller owns it.
pub fn editedFile(alloc: std.mem.Allocator, root: []const u8, args: tools.Call.Args) ?[]u8 {
    return realFile(alloc, root, editedPath(args) orelse return null);
}

/// `path`, from `root` on, with every link on the way followed. What does not
/// exist yet is taken from the nearest folder above it that does.
fn realFile(alloc: std.mem.Allocator, root: []const u8, path: []const u8) ?[]u8 {
    if (path.len == 0 or !isPlain(path, builtin.os.tag == .windows)) return null;
    const full = std.fs.path.resolve(alloc, &.{ root, path }) catch return null;
    defer alloc.free(full);
    var at: []const u8 = full;
    while (true) {
        if (iog.realpathAlloc(alloc, iog.cwd(), at)) |real| {
            defer alloc.free(real);
            // What is not there yet has no links: its names follow as they are.
            return std.fs.path.join(alloc, &.{ real, full[at.len..] }) catch null;
        } else |err| if (err != error.FileNotFound) return null;
        // Something is here and leads nowhere: a link without a target, which
        // a write would create wherever it points.
        if (iog.cwd().statFile(iog.get(), at, .{ .follow_symlinks = false })) |_| return null else |err| if (err != error.FileNotFound) return null;
        at = std.fs.path.dirname(at) orelse return null;
    }
}

/// The folders whose files act later without another question: git runs its
/// hooks and the commands of its config, and pz reads the settings, agents and
/// prompts of `.pz` and `.pi`. A `.git` can be a file that names the folder.
const acting_names = [_][]const u8{ ".git", ".pz", ".pi" };

/// Whether a file inside `root` lies in such a folder, at any depth, by where it
/// really is, or in the profile pz runs with.
fn actsLater(alloc: std.mem.Allocator, root: []const u8, profile_dir: ?[]const u8, path: []const u8) bool {
    const windows = builtin.os.tag == .windows;
    const real = realInside(alloc, root, path) orelse return true;
    defer alloc.free(real);
    const real_root = iog.realpathAlloc(alloc, iog.cwd(), root) catch return true;
    defer alloc.free(real_root);
    if (namesActing(real[@min(real_root.len, real.len)..], windows)) return true;
    const profile = iog.realpathAlloc(alloc, iog.cwd(), profile_dir orelse return false) catch return false;
    defer alloc.free(profile);
    // A person who works in the profile itself knows what they edit.
    return within(profile, real, windows) and !within(profile, real_root, windows);
}

/// Case never counts. `.GIT` is `.git` on Windows and on most Macs, a mounted
/// drive can do the same on Linux, and where it is a name of its own one
/// question more does no harm. Windows drops dots and spaces at the end.
fn namesActing(below: []const u8, windows: bool) bool {
    var parts = std.mem.tokenizeAny(u8, below, if (windows) "/\\" else "/");
    while (parts.next()) |part| {
        const name_ = if (windows) std.mem.trimEnd(u8, part, ". ") else part;
        for (acting_names) |acting| if (std.ascii.eqlIgnoreCase(name_, acting)) return true;
    }
    return false;
}

/// A path whose text says where it leads. `..` behind a link leads elsewhere
/// than the text says. Windows drops dots and spaces at the end of a name, so
/// `.. ` climbs too, and a colon after the drive names a stream of a file.
fn isPlain(path: []const u8, windows: bool) bool {
    if (std.mem.indexOfScalar(u8, path, 0) != null) return false;
    const drive = windows and path.len >= 2 and path[1] == ':';
    const rest = if (drive) path[2..] else path;
    if (windows and std.mem.indexOfScalar(u8, rest, ':') != null) return false;
    var parts = std.mem.tokenizeAny(u8, rest, if (windows) "/\\" else "/");
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return false;
        if (windows and part.len > 1 and std.mem.trimEnd(u8, part, ". ").len == 0) return false;
    }
    return true;
}

/// Whether the resolved `path` is the resolved `root` or below it. Windows
/// takes the letters of a name without their case; a name it finds equal beyond
/// ASCII counts as another one here, and the person is asked.
fn within(root: []const u8, path: []const u8, windows: bool) bool {
    const seps = if (windows) "/\\" else "/";
    const base = std.mem.trimEnd(u8, root, seps);
    if (path.len < base.len) return false;
    const head = path[0..base.len];
    if (!(if (windows) std.ascii.eqlIgnoreCase(head, base) else std.mem.eql(u8, head, base))) return false;
    return path.len == base.len or std.mem.indexOfScalar(u8, seps, path[base.len]) != null;
}

// ── Tests ────────────────────────────────────────────────────────────────────

test "PZZ-21 default full, flag and setting parsing and validation, child clamp" {
    // The default is full: a run that names no mode keeps pz's old behaviour.
    try std.testing.expectEqual(Mode.full, effective(null, null));
    try std.testing.expectEqual(Mode.full, (@as(Policy, .{})).mode);
    // The flag wins over the setting; the setting fills in when no flag was given.
    try std.testing.expectEqual(Mode.ask, effective(.ask, .full));
    try std.testing.expectEqual(Mode.accept_edits, effective(null, .accept_edits));
    // The flag and the setting parse the same three names and nothing else.
    try std.testing.expectEqual(Mode.ask, try parseSetting("ask"));
    try std.testing.expectEqual(Mode.accept_edits, try parseSetting("accept-edits"));
    try std.testing.expectEqual(Mode.full, try parseSetting("full"));
    try std.testing.expectError(error.InvalidPermissionMode, parseSetting("yes"));
    try std.testing.expectError(error.InvalidPermissionMode, parseSetting(""));
    try std.testing.expectError(error.InvalidPermissionMode, parseSetting("full "));
    for (std.enums.values(Mode)) |m| {
        try std.testing.expectEqual(m, parse(name(m)).?);
        try std.testing.expect(std.mem.indexOf(u8, valid_names, name(m)) != null);
    }
    try std.testing.expectEqualStrings("accept edits", label(.accept_edits));
    try std.testing.expectEqual(Mode.accept_edits, cycle(.ask));
    try std.testing.expectEqual(Mode.full, cycle(.accept_edits));
    try std.testing.expectEqual(Mode.ask, cycle(.full));
}

test "PZZ-13 mode order: a child never has more rights than its parent" {
    // A child that asks for less than its parent has gets what it asked for.
    try std.testing.expectEqual(Mode.accept_edits, childMode(.full, .accept_edits));
    try std.testing.expectEqual(Mode.ask, childMode(.full, .ask));
    try std.testing.expectEqual(Mode.ask, childMode(.accept_edits, .ask));
    try std.testing.expectEqual(Mode.accept_edits, childMode(.accept_edits, .accept_edits));
    // A child that would raise the mode is lowered to the parent's.
    try std.testing.expectEqual(Mode.ask, childMode(.ask, .accept_edits));
    try std.testing.expectEqual(Mode.ask, childMode(.ask, .full));
    try std.testing.expectEqual(Mode.accept_edits, childMode(.accept_edits, .full));
    for (std.enums.values(Mode)) |parent| for (std.enums.values(Mode)) |child| {
        const got = childMode(parent, child);
        try std.testing.expect(rank(got) <= rank(parent) and rank(got) <= rank(child));
    };
}

test "PZZ-22 a process limited to its parent's mode cannot go above it" {
    const mode_before = session_mode.load(.acquire);
    const limit_before = session_limit.load(.acquire);
    defer {
        session_mode.store(mode_before, .release);
        session_limit.store(limit_before, .release);
    }
    for (std.enums.values(Mode)) |parent| for (std.enums.values(Mode)) |own| {
        session_limit.store(.full, .release);
        limitTo(parent);
        // A second limit can lower the first and not lift it.
        limitTo(.full);
        setCurrent(own);
        try std.testing.expectEqual(childMode(parent, own), current());
    };
}

test "PZZ-23 the key steps through the modes and never above the limit" {
    const Case = struct { from: Mode, most: Mode, to: Mode, kept_out: ?Mode = null };
    for ([_]Case{
        .{ .from = .full, .most = .full, .to = .ask },
        .{ .from = .ask, .most = .full, .to = .accept_edits },
        .{ .from = .accept_edits, .most = .full, .to = .full },
        .{ .from = .ask, .most = .accept_edits, .to = .accept_edits },
        .{ .from = .accept_edits, .most = .accept_edits, .to = .ask, .kept_out = .full },
        .{ .from = .ask, .most = .ask, .to = .ask, .kept_out = .accept_edits },
    }) |case| {
        errdefer std.debug.print("{any}\n", .{case});
        try std.testing.expectEqual(Step{ .mode = case.to, .kept_out = case.kept_out }, step(case.from, case.most));
    }
}

test "PZZ-23 a live policy is the mode of the session at the moment of the call" {
    const before = session_mode.load(.acquire);
    defer session_mode.store(before, .release);
    const live: Policy = .{ .mode = .full, .root = "/w", .live = true };
    const fixed: Policy = .{ .mode = .full, .root = "/w" };
    for (std.enums.values(Mode)) |m| {
        setCurrent(m);
        try std.testing.expectEqual(m, live.now().mode);
        try std.testing.expectEqualStrings("/w", live.now().root.?);
        try std.testing.expectEqual(Mode.full, fixed.now().mode);
    }
}

test "PZZ-13 the refusal names the mode, the folder and the call" {
    const a = std.testing.allocator;
    const where = try (Policy{ .mode = .ask, .root = "/w" }).describe(a);
    defer a.free(where);
    try std.testing.expectEqualStrings("mode \"ask\" over /w", where);
    const text = try refusalText(a, where, "bash: ls");
    defer a.free(text);
    try std.testing.expectEqualStrings("approval required: pz runs in mode \"ask\" over /w and there is no person to ask. bash: ls was refused; the model may continue without it or ask the operator to switch the mode.", text);
}

/// One call of every kind that is not a file edit, with what `ask` and
/// `accept edits` have to do with it.
const kind_cases = [_]struct { args: tools.Call.Args, asked: bool }{
    .{ .args = .{ .read = .{ .path = "/elsewhere/a.zig" } }, .asked = false },
    .{ .args = .{ .grep = .{ .pattern = "x", .path = "/" } }, .asked = false },
    .{ .args = .{ .find = .{ .name = "x", .path = "/" } }, .asked = false },
    .{ .args = .{ .ls = .{ .path = "/" } }, .asked = false },
    .{ .args = .{ .todo_read = .{} }, .asked = false },
    .{ .args = .{ .todo_write = .{ .todos = &.{} } }, .asked = false },
    .{ .args = .{ .tool_search = .{ .query = "x" } }, .asked = false },
    .{ .args = .{ .ask = .{ .questions = &.{} } }, .asked = false },
    .{ .args = .{ .skill = .{ .name = "x" } }, .asked = false },
    // Each call of a script is judged by itself.
    .{ .args = .{ .codemode = .{ .code = "await tools.bash({})" } }, .asked = false },
    .{ .args = .{ .plugin = .{ .name = "recall" } }, .asked = false },
    .{ .args = .{ .plugin = .{ .name = "subagent", .args_json = "{\"action\":\"list\"}" } }, .asked = false },
    .{ .args = .{ .plugin = .{ .name = "subagent", .args_json = "{\"agent\":\"a\",\"task\":\"t\"}" } }, .asked = true },
    .{ .args = .{ .plugin = .{ .name = "subagent", .args_json = "{\"action\":\"list\",\"agent\":\"a\",\"task\":\"t\"}" } }, .asked = true },
    .{ .args = .{ .plugin = .{ .name = "subagent", .args_json = "{\"action\":\"list\"" } }, .asked = true },
    .{ .args = .{ .plugin = .{ .name = "web_search" } }, .asked = true },
    .{ .args = .{ .plugin = .{ .name = "memory", .args_json = "{\"action\":\"search\"}" } }, .asked = true },
    .{ .args = .{ .plugin = .{ .name = "a tool pz has never heard of" } }, .asked = true },
    .{ .args = .{ .bash = .{ .cmd = "ls" } }, .asked = true },
    .{ .args = .{ .agent = .{ .agent_id = "a", .prompt = "t" } }, .asked = true },
    .{ .args = .{ .web = .{ .method = .GET, .url = "https://example.test" } }, .asked = true },
    .{ .args = .{ .apply_patch = .{ .input = "" } }, .asked = true },
    .{ .args = .{ .mcp = .{ .server = "s", .tool = "read_only_it_says" } }, .asked = true },
};

test "PZZ-22 reads never ask, and a tool pz does not know does" {
    const a = std.testing.allocator;
    for (kind_cases) |case| {
        errdefer std.debug.print("{any}\n", .{case.args});
        for ([_]Mode{ .ask, .accept_edits }) |mode|
            try std.testing.expectEqual(case.asked, (Policy{ .mode = mode, .root = "/" }).asks(a, case.args));
        try std.testing.expect(!(Policy{ .mode = .full }).asks(a, case.args));
    }
}

test "PZZ-22 only accept edits lets an edit inside the folder through" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "work/src");
    try iog.writeFile(tmp.dir, "work/src/a.zig", "a");
    try iog.writeFile(tmp.dir, "outside.txt", "o");
    const root = try iog.realpathAlloc(a, tmp.dir, "work");
    defer a.free(root);
    const inside = try std.fs.path.join(a, &.{ root, "src", "a.zig" });
    defer a.free(inside);
    const outside = try iog.realpathAlloc(a, tmp.dir, "outside.txt");
    defer a.free(outside);
    const edits = [_]struct { path: []const u8, in: bool }{ .{ .path = inside, .in = true }, .{ .path = outside, .in = false } };
    for (edits) |case| {
        const calls = [_]tools.Call.Args{
            .{ .write = .{ .path = case.path, .content = "x" } },
            .{ .edit = .{ .path = case.path, .edits = &.{} } },
            // A Pi run: `path` is the policy's spelling, `abs` what is opened.
            .{ .write = .{ .path = "src/a.zig", .content = "x", .pi = .{ .shown = "src/a.zig", .abs = case.path } } },
            .{ .edit = .{ .path = "src/a.zig", .edits = &.{}, .pi = .{ .shown = "src/a.zig", .abs = case.path } } },
        };
        for (calls) |args| {
            try std.testing.expect((Policy{ .mode = .ask, .root = root }).asks(a, args));
            try std.testing.expectEqual(!case.in, (Policy{ .mode = .accept_edits, .root = root }).asks(a, args));
            try std.testing.expect(!(Policy{ .mode = .full, .root = root }).asks(a, args));
            // No folder is known: nothing is inside it.
            try std.testing.expect((Policy{ .mode = .accept_edits }).asks(a, args));
        }
    }
}

test "PZZ-22 a path is inside the folder by where it leads" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "repo/sub/deep", "repo/other", "repo/subx" }) |dir| try iog.makePath(tmp.dir, dir);
    try iog.writeFile(tmp.dir, "repo/sub/a.txt", "a");
    try iog.writeFile(tmp.dir, "repo/other/x.txt", "x");
    // Started in /repo/sub: the repository around it is not the folder.
    const root = try iog.realpathAlloc(a, tmp.dir, "repo/sub");
    defer a.free(root);
    const Case = struct { path: []const u8, in: bool };
    for ([_]Case{
        .{ .path = "a.txt", .in = true },
        .{ .path = "./deep/../a.txt", .in = false },
        // A new file, and one whose folders are new as well.
        .{ .path = "new.txt", .in = true },
        .{ .path = "deep/new/er/file.txt", .in = true },
        .{ .path = "..a/file..txt", .in = true },
        .{ .path = "../other/x.txt", .in = false },
        .{ .path = "../other/new.txt", .in = false },
        .{ .path = "new/../../other/new.txt", .in = false },
        .{ .path = "../subx/new.txt", .in = false },
        // `a.txt` is a file, so nothing can be below it.
        .{ .path = "a.txt/new.txt", .in = false },
        .{ .path = "", .in = false },
        .{ .path = "a\x00b", .in = false },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.path});
        try std.testing.expectEqual(case.in, staysInside(a, root, case.path));
        if (case.path.len == 0) continue;
        const abs = try std.fs.path.join(a, &.{ root, case.path });
        defer a.free(abs);
        try std.testing.expectEqual(case.in, staysInside(a, root, abs));
    }
    const sibling = try iog.realpathAlloc(a, tmp.dir, "repo/subx");
    defer a.free(sibling);
    try std.testing.expect(!staysInside(a, root, sibling));
    try std.testing.expect(!staysInside(a, "/no/such/folder/pz", "a.txt"));
}

test "PZZ-23 accept edits still asks about the files of git and of pz's own settings" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "work/.git/hooks", "work/src", "work/my-profile", "work/vendor/lib", "work/tree" }) |dir| try iog.makePath(tmp.dir, dir);
    // A linked worktree: `.git` is a file there.
    try iog.writeFile(tmp.dir, "work/tree/.git", "gitdir: ../.git/worktrees/tree\n");
    const links = builtin.os.tag != .windows; // a link needs a privilege there
    if (links) {
        try tmp.dir.symLink(iog.get(), ".git", "work/alias", .{ .is_directory = true });
        try tmp.dir.symLink(iog.get(), "../.git/config", "work/src/plain.txt", .{});
        try iog.writeFile(tmp.dir, "work/.git/config", "");
    }
    const root = try iog.realpathAlloc(a, tmp.dir, "work");
    defer a.free(root);
    const profile = try iog.realpathAlloc(a, tmp.dir, "work/my-profile");
    defer a.free(profile);
    const policy: Policy = .{ .mode = .accept_edits, .root = root, .profile_dir = profile };
    for ([_]struct { path: []const u8, asked: bool, link: bool = false }{
        .{ .path = ".git/hooks/pre-commit", .asked = true },
        .{ .path = ".git/config", .asked = true },
        .{ .path = ".GIT/config", .asked = true },
        .{ .path = "vendor/lib/.git/hooks/post-merge", .asked = true },
        .{ .path = "tree/.git", .asked = true },
        .{ .path = ".pz/settings.json", .asked = true },
        .{ .path = ".Pz/new/er.json", .asked = true },
        .{ .path = "src/.pi/agents/a.md", .asked = true },
        .{ .path = "my-profile/settings.json", .asked = true },
        .{ .path = "alias/hooks/pre-push", .asked = true, .link = true },
        .{ .path = "src/plain.txt", .asked = true, .link = true },
        // Only those, not what looks like them.
        .{ .path = "src/a.zig", .asked = false },
        .{ .path = ".github/workflows/ci.yml", .asked = false },
        .{ .path = ".gitignore", .asked = false },
        .{ .path = "a.git/x", .asked = false },
        .{ .path = ".pzx/x", .asked = false },
        .{ .path = "pi/x", .asked = false },
        .{ .path = "my-profiles/x", .asked = false },
        .{ .path = ".agents/a.md", .asked = false },
    }) |case| {
        if (case.link and !links) continue;
        errdefer std.debug.print("{s}\n", .{case.path});
        const args: tools.Call.Args = .{ .write = .{ .path = case.path, .content = "x" } };
        try std.testing.expectEqual(case.asked, policy.asks(a, args));
        try std.testing.expect(!(Policy{ .mode = .full, .root = root, .profile_dir = profile }).asks(a, args));
        const question = try policy.questionAlloc(a, args, "write x");
        defer a.free(question);
        if (case.asked) try std.testing.expectEqualStrings("Run write x? The file belongs to git or to pz's own settings, where it can run commands later. The permission mode is \"accept edits\".", question);
    }
    // Started inside such a folder, pz works on it: the names above do not count.
    const inner = try std.fs.path.join(a, &.{ root, ".git" });
    defer a.free(inner);
    const write: tools.Call.Args = .{ .write = .{ .path = "description", .content = "x" } };
    try std.testing.expect(!(Policy{ .mode = .accept_edits, .root = inner }).asks(a, write));
    try std.testing.expect(!(Policy{ .mode = .accept_edits, .root = profile, .profile_dir = profile }).asks(a, write));
    // The names Windows takes for the same.
    for ([_][]const u8{ "\\.git.\\hooks\\x", "\\a\\.GIT \\x", "/.pi/x" }) |below| try std.testing.expect(namesActing(below, true));
    try std.testing.expect(!namesActing("/.git./x", false));
}

test "PZZ-22 a link out of the folder is outside, whether its target exists or not" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // a link needs a privilege there
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "work/src", "elsewhere" }) |dir| try iog.makePath(tmp.dir, dir);
    try iog.writeFile(tmp.dir, "elsewhere/x.txt", "x");
    const io = iog.get();
    var work = try tmp.dir.openDir(io, "work", .{});
    defer work.close(io);
    try work.symLink(io, "../elsewhere", "out", .{});
    try work.symLink(io, "../elsewhere/x.txt", "file", .{});
    try work.symLink(io, "../elsewhere/not-yet.txt", "dangling", .{});
    try work.symLink(io, "../nowhere", "gone", .{});
    try work.symLink(io, "loop", "loop", .{});
    try work.symLink(io, "src", "alias", .{});
    try tmp.dir.symLink(io, "work", "door", .{});
    const root = try iog.realpathAlloc(a, tmp.dir, "work");
    defer a.free(root);
    for ([_]struct { path: []const u8, in: bool }{
        .{ .path = "out/x.txt", .in = false },
        .{ .path = "out/new.txt", .in = false },
        .{ .path = "out/new/er.txt", .in = false },
        .{ .path = "file", .in = false },
        .{ .path = "dangling", .in = false },
        .{ .path = "gone/new.txt", .in = false },
        .{ .path = "loop", .in = false },
        .{ .path = "loop/new.txt", .in = false },
        // Through the link and back up: the text says `work`, the file is not there.
        .{ .path = "out/../new.txt", .in = false },
        // A link that stays inside is not a way out.
        .{ .path = "alias/new.txt", .in = true },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.path});
        try std.testing.expectEqual(case.in, staysInside(a, root, case.path));
    }
    // The folder itself may be reached through a link.
    const door = try std.fmt.allocPrint(a, "{s}/../door", .{root});
    defer a.free(door);
    try std.testing.expect(staysInside(a, door, "new.txt"));
    try std.testing.expect(!staysInside(a, door, "out/new.txt"));
}

test "PZZ-22 the names of Windows: case, separators, and what climbs" {
    try std.testing.expect(within("C:\\Work", "c:\\WORK\\a.txt", true));
    try std.testing.expect(within("C:\\Work\\", "C:\\work", true));
    try std.testing.expect(within("C:\\", "c:\\a.txt", true));
    try std.testing.expect(!within("C:\\Work", "C:\\Workx\\a.txt", true));
    try std.testing.expect(!within("C:\\Work", "D:\\Work\\a.txt", true));
    try std.testing.expect(!within("/work", "/WORK/a.txt", false));
    try std.testing.expect(within("/", "/a.txt", false));
    try std.testing.expect(isPlain("C:\\work\\a..b\\.c", true));
    for ([_][]const u8{ "C:\\work\\..\\x", "a/../x", "a\\.. \\x", "a\\...\\x", "a\\. .\\x", "C:\\work\\a.txt:stream", "a.txt:stream" }) |path| {
        errdefer std.debug.print("{s}\n", .{path});
        try std.testing.expect(!isPlain(path, true));
    }
    // All of these are ordinary names elsewhere.
    for ([_][]const u8{ "a/.. /x", "a/.../x", "a.txt:stream", "a\\..\\x" }) |path| try std.testing.expect(isPlain(path, false));
}
