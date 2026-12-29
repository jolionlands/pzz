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
};

/// The refusal a run gives the model when a mode says "ask" and there is no
/// person to ask: the reason the call was refused, in the shape a tool result
/// carries. `summary` is the one-line description of the call.
pub fn refusalText(alloc: std.mem.Allocator, mode: Mode, summary: []const u8) ![]const u8 {
    return std.fmt.allocPrint(
        alloc,
        "approval required: pz runs in permission mode \"{s}\" and there is no person to ask. {s} was refused; the model may continue without it or ask the operator to switch the mode.",
        .{ label(mode), summary },
    );
}

// ── Tests ────────────────────────────────────────────────────────────────────

test "PZZ-13 mode order: a child never has more rights than its parent" {
    try std.testing.expectEqual(Mode.full, forChild(.full, .accept_edits));
    try std.testing.expectEqual(Mode.full, forChild(.full, .ask));
    try std.testing.expectEqual(Mode.accept_edits, forChild(.accept_edits, .ask));
    try std.testing.expectEqual(Mode.accept_edits, forChild(.accept_edits, .accept_edits));
    // A child that would raise the mode is lowered to the parent's.
    try std.testing.expectEqual(Mode.ask, forChild(.ask, .accept_edits));
    try std.testing.expectEqual(Mode.ask, forChild(.ask, .full));
    const child = Policy{ .mode = .accept_edits, .root = "/w" }.forChild(.full);
    try std.testing.expectEqual(Mode.accept_edits, child.mode);
    const raised = Policy{ .mode = .ask, .root = "/w" }.forChild(.full);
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
    try std.testing.expect(!Policy{ .mode = .accept_edits, .root = null }.insideRoot("/work/a"));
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
    const text = try refusalText(std.testing.allocator, .ask, "bash: ls");
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "permission mode \"ask\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "bash: ls") != null);
}