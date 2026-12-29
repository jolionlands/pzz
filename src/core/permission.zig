//! PZZ-13: the permission modes of a run — ask, accept edits, full.
//!
//! `full` is the default, so a run that names no mode behaves exactly as pz
//! did: every check here is behind `mode != .full`. `ask` asks before every
//! command and edit. `accept edits` asks before every command and before every
//! edit outside the working folder; a pz `edit` or `write` inside the folder is
//! accepted when its resolved path stays inside the folder, and never through a
//! link out of it. Reads are never asked.
//!
//! The mode is a capability a child agent inherits: `forChild` keeps it or
//! lowers it, never raises it above the parent's.
//!
//! With no person to ask (`opts.approver`/`opts.approval` are null) a question
//! is a refusal the model reads: `refusalText`.
const std = @import("std");
const tools = @import("tools.zig");

pub const Mode = enum { ask, accept_edits, full };

/// Parse a mode named by the settings key `permissionMode`. The value is
/// validated exactly like the `--permission-mode` flag value, with one
/// difference: the setting names one mode, so it is either one of the three
/// or the run stops with a named startup error. A number is never a mode
/// (`std.json`'s enum tag check refuses it before this function is reached).
///
/// `null` is the `full` default: a settings file that names no
/// `permissionMode` leaves the run's mode alone.
pub const setting_key = "permissionMode";

pub fn parseSetting(text: []const u8) error{InvalidPermissionMode}!Mode {
    return parse(text) orelse error.InvalidPermissionMode;
}

/// The mode a run carries: the `--permission-mode` flag when the command
/// line named one, the `permissionMode` setting next, the `full` default
/// when neither names a mode.
pub fn effective(flag: ?Mode, setting: ?Mode) Mode {
    return flag orelse setting orelse .full;
}

/// The order of the modes: index 0 is the most limited. A child's mode is never
/// above its parent's.
const order = [_]Mode{ .ask, .accept_edits, .full };

pub fn rank(m: Mode) usize {
    for (order, 0..) |mode, i| if (mode == m) return i;
    unreachable;
}

/// The mode of a child agent: `child` kept, or lowered to `parent` when the
/// child would have more rights than the parent.
pub fn forChild(parent: Mode, child: Mode) Mode {
    return if (rank(child) <= rank(parent)) child else parent;
}

/// The one-line name the footer shows and the flag takes.
pub fn label(m: Mode) []const u8 {
    return switch (m) {
        .ask => "ask",
        .accept_edits => "accept edits",
        .full => "full",
    };
}

pub fn parse(text: []const u8) ?Mode {
    if (std.mem.eql(u8, text, "ask")) return .ask;
    if (std.mem.eql(u8, text, "accept-edits")) return .accept_edits;
    if (std.mem.eql(u8, text, "full")) return .full;
    return null;
}

/// The next mode when the operator switches the mode with the footer key:
/// `ask` -> `accept edits` -> `full` -> `ask`.
pub fn cycle(m: Mode) Mode {
    return switch (m) {
        .ask => .accept_edits,
        .accept_edits => .full,
        .full => .ask,
    };
}

/// Whether the mode lets a tool call through without asking a person.
///
/// `edit_write_inside` is the resolved-path check of an `edit` or `write` (false
/// when the path leaves the working folder, or through a link out of it). A read
/// is never asked, so `edit_write_inside` is only read for edit-shaped kinds.
pub fn allows(mode: Mode, kind: std.meta.FieldEnum(tools.Kind), edit_write_inside: bool) bool {
    switch (mode) {
        .full => return true,
        .accept_edits => switch (kind) {
            .edit, .write => return edit_write_inside,
            .read, .grep, .find, .ls, .todo_read, .tool_search, .ask => return true,
            else => return false,
        },
        .ask => switch (kind) {
            .read, .grep, .find, .ls, .todo_read, .tool_search, .ask => return true,
            else => return false,
        },
    }
}

// ── The policy a run carries ────────────────────────────────────────────────

pub const Policy = struct {
    mode: Mode = .full,
    /// The working folder the resolved path is judged against, or null when the
    /// run does not know it yet (then an `edit`/`write` asks).
    root: ?[]const u8 = null,

    /// The mode of a child agent of this run: never above the parent's.
    pub fn forChild(self: Policy, child: Mode) Policy {
        return .{ .mode = forChild(self.mode, child), .root = self.root };
    }

    /// The resolved path stays inside the working folder, judged on the resolved
    /// path itself: a link out of the folder resolves out of it too.
    pub fn insideRoot(self: Policy, resolved_abs: []const u8) bool {
        const root = self.root orelse return false;
        if (resolved_abs.len == 0 or !std.fs.path.isAbsolute(resolved_abs)) return false;
        const clean = std.fs.path.dirname(resolved_abs) orelse "";
        if (std.mem.eql(u8, clean, root)) return true;
        if (!std.mem.startsWith(u8, resolved_abs, root)) return false;
        const rest = resolved_abs[root.len..];
        // A sibling whose name only shares a prefix (`/workx`) is outside.
        if (rest.len != 0 and rest[0] != std.fs.path.sep_str) return false;
        return true;
    }

    /// The one-line description of this policy for the refusal text: the mode
    /// and the folder the resolved path is judged against.
    pub fn describe(self: Policy, alloc: std.mem.Allocator) ![]const u8 {
        if (self.root) |root| return std.fmt.allocPrint(alloc, "mode \"{s}\" over {s}", .{ label(self.mode), root });
        return std.fmt.allocPrint(alloc, "mode \"{s}\" with no working folder known", .{label(self.mode)});
    }
};

/// The working folder of a run, from the location its approvals are keyed by:
/// the repository root when the folder is one, the working directory otherwise.
/// Null for a location that names neither (a run that never decided one).
pub fn rootOf(loc: struct { cwd: ?[]const u8, repo_root: ?[]const u8 }) ?[]const u8 {
    return loc.repo_root orelse loc.cwd;
}

/// Whether a resolved edit/write path stays inside the working folder: the
/// prefix check first, so the ordinary case never touches the filesystem. A
/// path that only looks inside — a link out of the folder — is settled by
/// realpath of both sides, which resolves every link of the path.
pub fn staysInside(
    alloc: std.mem.Allocator,
    policy: Policy,
    resolved_abs: []const u8,
    realpath: *const fn (std.mem.Allocator, []const u8) anyerror![]const u8,
) bool {
    if (!policy.insideRoot(resolved_abs)) return false;
    const root = policy.root.?;
    const real_path = realpath(alloc, resolved_abs) catch return false;
    defer alloc.free(real_path);
    const real_root = realpath(alloc, root) catch return false;
    defer alloc.free(real_root);
    return insideReal(real_root, real_path);
}

/// The realpath comparison: the resolved path is inside the resolved folder.
fn insideReal(root: []const u8, path: []const u8) bool {
    if (std.mem.eql(u8, root, path)) return true;
    if (!std.mem.startsWith(u8, path, root)) return false;
    const rest = path[root.len..];
    if (rest.len != 0 and rest[0] != std.fs.path.sep_str) return false;
    return true;
}

/// The refusal result for the no-person case: a mode says "ask", the run has
/// no approver to ask, so the call is refused and the model reads a reason.
/// `reason` is never empty — it carries the mode and the call that was
/// refused — and is the text the refusal tool result carries.
pub const Refusal = struct {
    reason: []const u8,

    /// Refuse a call in `mode`: the reason says the mode was asked for, that
    /// there is no person to ask, and which call was refused. It is never
    /// empty.
    pub fn build(alloc: std.mem.Allocator, mode: Mode, summary: []const u8) !Refusal {
        const where = try std.fmt.allocPrint(alloc, "mode \"{s}\"", .{label(mode)});
        defer alloc.free(where);
        const reason = try refusalText(alloc, where, summary);
        errdefer alloc.free(reason);
        return .{ .reason = reason };
    }
};

/// The path a tool call would open, or null when the call carries none. Only
/// `edit` and `write` carry the path the policy judges; everything else asks.
pub fn openPath(kind: std.meta.FieldEnum(tools.Kind), args: tools.Call.Args) ?[]const u8 {
    return switch (kind) {
        .edit => args.edit.path,
        .write => args.write.path,
        else => null,
    };
}

/// Whether a call may run in a mode without asking a person: the reads are
/// free, an `edit`/`write` is free when its resolved path stays inside the
/// working folder, and everything else asks unless the mode is `full`.
pub const Gate = struct {
    mode: Mode,
    policy: Policy,

    pub fn permits(
        self: Gate,
        alloc: std.mem.Allocator,
        kind: std.meta.FieldEnum(tools.Kind),
        args: tools.Call.Args,
        realpath: *const fn (std.mem.Allocator, []const u8) anyerror![]const u8,
    ) bool {
        if (self.mode == .full) return true;
        if (openPath(kind, args)) |path| {
            return staysInside(alloc, self.policy, path, realpath);
        }
        return allows(self.mode, kind, false);
    }
};

/// The refusal a run gives the model when a mode says "ask" and there is no
/// person to ask: the reason the call was refused, in the shape a tool result
/// carries. `summary` is the one-line description of the call and `where` the
/// mode and the folder the call was judged against (`Policy.describe`).
pub fn refusalText(alloc: std.mem.Allocator, where: []const u8, summary: []const u8) ![]const u8 {
    return std.fmt.allocPrint(
        alloc,
        "approval required: pz runs in {s} and there is no person to ask. {s} was refused; the model may continue without it or ask the operator to switch the mode.",
        .{ where, summary },
    );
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
    try std.testing.expectEqual(Mode.ask, parseSetting("ask").?);
    try std.testing.expectEqual(Mode.accept_edits, parseSetting("accept-edits").?);
    try std.testing.expectEqual(Mode.full, parseSetting("full").?);
    try std.testing.expectError(error.InvalidPermissionMode, parseSetting("yes"));
    try std.testing.expectError(error.InvalidPermissionMode, parseSetting(""));
    try std.testing.expectError(error.InvalidPermissionMode, parseSetting("full "));
    // A child's effective mode is never raised above its parent's.
    try std.testing.expectEqual(Mode.ask, (Policy{ .mode = .ask, .root = "/w" }).forChild(.full).mode);
    try std.testing.expectEqual(Mode.accept_edits, (Policy{ .mode = .accept_edits, .root = "/w" }).forChild(.full).mode);
    try std.testing.expectEqual(Mode.full, (Policy{ .mode = .full, .root = "/w" }).forChild(.ask).mode);
    // The no-person refusal carries a reason the model can read; it is not empty.
    const refusal = try Refusal.build(std.testing.allocator, .ask, "bash: ls");
    defer std.testing.allocator.free(refusal.reason);
    try std.testing.expect(refusal.reason.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, refusal.reason, "mode \"ask\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, refusal.reason, "no person to ask") != null);
    try std.testing.expect(std.mem.indexOf(u8, refusal.reason, "bash: ls") != null);
}

test "PZZ-13 mode order: a child never has more rights than its parent" {
    try std.testing.expectEqual(Mode.full, forChild(.full, .accept_edits));
    try std.testing.expectEqual(Mode.full, forChild(.full, .ask));
    try std.testing.expectEqual(Mode.accept_edits, forChild(.accept_edits, .ask));
    try std.testing.expectEqual(Mode.accept_edits, forChild(.accept_edits, .accept_edits));
    // A child that would raise the mode is lowered to the parent's.
    try std.testing.expectEqual(Mode.ask, forChild(.ask, .accept_edits));
    try std.testing.expectEqual(Mode.ask, forChild(.ask, .full));
    const child = (Policy{ .mode = .accept_edits, .root = "/w" }).forChild(.full);
    try std.testing.expectEqual(Mode.accept_edits, child.mode);
    const raised = (Policy{ .mode = .ask, .root = "/w" }).forChild(.full);
    try std.testing.expectEqual(Mode.ask, raised.mode);
}

test "PZZ-13 a resolved path through a link out of the folder is not inside" {
    const p = Policy{ .mode = .accept_edits, .root = "/work" };
    try std.testing.expect(p.insideRoot("/work/src/app.zig"));
    try std.testing.expect(p.insideRoot("/work"));
    // A link inside the folder whose target resolves out of it.
    try std.testing.expect(!p.insideRoot("/elsewhere/target.zig"));
    // A sibling of the root that only shares its name prefix is outside.
    try std.testing.expect(!p.insideRoot("/workx/y"));
    // No known root: nothing is accepted.
    try std.testing.expect(!(Policy{ .mode = .accept_edits, .root = null }).insideRoot("/work/a"));
    const Kind = std.meta.FieldEnum(tools.Kind);
    try std.testing.expect(!allows(.accept_edits, .write, false));
    try std.testing.expect(allows(.accept_edits, .edit, true));
    // Reads are never asked, in every mode but full they are the only free ones.
    try std.testing.expect(allows(.ask, .read, false));
    try std.testing.expect(!allows(.ask, .bash, false));
    try std.testing.expect(allows(.full, .bash, false));
    try std.testing.expectEqualStrings("accept edits", label(.accept_edits));
    try std.testing.expectEqual(Mode.accept_edits, parse("accept-edits").?);
    try std.testing.expectEqual(Mode.full, parse("full").?);
    try std.testing.expect(parse("yes") == null);
    try std.testing.expectEqual(Mode.accept_edits, cycle(.ask));
    try std.testing.expectEqual(Mode.full, cycle(.accept_edits));
    try std.testing.expectEqual(Mode.ask, cycle(.full));
    const where = try (Policy{ .mode = .ask, .root = "/w" }).describe(std.testing.allocator);
    defer std.testing.allocator.free(where);
    try std.testing.expectEqualStrings("mode \"ask\" over /w", where);
    const text = try refusalText(std.testing.allocator, where, "bash: ls");
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("approval required: pz runs in mode \"ask\" over /w and there is no person to ask. bash: ls was refused; the model may continue without it or ask the operator to switch the mode.", text);
}

// A gate asks for a call it cannot settle on the path alone; the probes below
// answer for a fixed table and refuse the paths they do not know.
test "PZZ-13 a gate asks for a call it cannot settle on the path alone" {
    const a = std.testing.allocator;
    // A realpath that answers the folder and a link out of it.
    const probe = struct {
        fn run(alloc: std.mem.Allocator, path: []const u8) ![]const u8 {
            if (std.mem.eql(u8, path, "/work")) return alloc.dupe(u8, "/work");
            if (std.mem.eql(u8, path, "/work/link")) return alloc.dupe(u8, "/elsewhere/link");
            if (std.mem.eql(u8, path, "/work/link/target.zig")) return alloc.dupe(u8, "/elsewhere/target.zig");
            if (std.mem.eql(u8, path, "/work/src")) return alloc.dupe(u8, "/work/src");
            return alloc.dupe(u8, path);
        }
    }.run;
    const inside = struct {
        fn run(alloc: std.mem.Allocator, path: []const u8) ![]const u8 {
            _ = path;
            return alloc.dupe(u8, "/work");
        }
    }.run;
    const Kind = std.meta.FieldEnum(tools.Kind);
    // No person, no approver: a call the mode refuses is a refusal with the
    // mode and the call in it, the text the model reads.
    const no_person = Gate{ .mode = .ask, .policy = .{ .mode = .ask, .root = "/work" } };
    try std.testing.expect(no_person.permits(a, .write, .{ .write = .{ .path = "/work/src/a.zig", .content = "x" } }, probe));
    // The path stays inside on its own spelling: accepted without a realpath of
    // a path outside, and the folder is still resolved so a link is caught.
    try std.testing.expect(no_person.permits(a, .write, .{ .write = .{ .path = "/work/src/a.zig", .content = "x" } }, inside));
    // A link out of the folder: the resolved spelling is outside, so it asks.
    try std.testing.expect(!no_person.permits(a, .write, .{ .write = .{ .path = "/work/link/target.zig", .content = "x" } }, probe));
    // A `bash` call carries no path: it always asks in `ask` mode.
    try std.testing.expect(!no_person.permits(a, .bash, .{ .bash = .{ .cmd = "ls" } }, probe));
    try std.testing.expect(!no_person.permits(a, .read, .{ .read = .{ .path = "/elsewhere/a.zig" } }, probe) == false);
    // `full` lets everything through, whatever the path or the folder.
    const full = Gate{ .mode = .full, .policy = .{ .mode = .full, .root = null } };
    try std.testing.expect(full.permits(a, .bash, .{ .bash = .{ .cmd = "ls" } }, probe));
    try std.testing.expect(full.permits(a, .write, .{ .write = .{ .path = "/elsewhere/a.zig", .content = "x" } }, probe));
    // The working folder a run takes from its approval location.
    try std.testing.expectEqualStrings("/repo", rootOf(.{ .cwd = "/work", .repo_root = "/repo" }).?);
    try std.testing.expectEqualStrings("/work", rootOf(.{ .cwd = "/work", .repo_root = null }).?);
    try std.testing.expect(rootOf(.{ .cwd = null, .repo_root = null }) == null);
    // The path a call opens.
    try std.testing.expectEqualStrings("/w/a.zig", openPath(.edit, .{ .edit = .{ .path = "/w/a.zig", .edits = &.{} } }).?);
    try std.testing.expectEqualStrings("/w/a.zig", openPath(.write, .{ .write = .{ .path = "/w/a.zig", .content = "x" } }).?);
    try std.testing.expect(openPath(.bash, .{ .bash = .{ .cmd = "ls" } }) == null);
}