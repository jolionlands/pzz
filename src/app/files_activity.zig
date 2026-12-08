//! P19: the files the agent has touched, as `/readfiles` reports them.
//!
//! The owner's `pi-files-widget-overlay` 0.6.2 keeps one `Set<string>` of the
//! files a tool result named (`src/index.ts:116`, `:237-240`) and asks
//! `getObservedToolActivityPath` for the path of the `write` and `edit` calls
//! (`src/activity.ts:3-11`). The set is cleared on `session_start` and on
//! `session_before_switch` (`src/index.ts:242-249`), and the browser draws a
//! ` 🤖` beside every member (`src/browser.ts:211-213`).
//!
//! This module is that set, and the tracker the overlay reads. It follows the
//! package's result-driven rule: a file is known only after its tool result
//! arrives, never when the call is merely streamed. A `read` result is recorded
//! too — the P19 acceptance line follows actual read results — but the package
//! draws only `write` and `edit` members, so the browser's marker asks
//! `marked()` and not `contains()`.
const std = @import("std");
const iog = @import("iog");

const Allocator = std.mem.Allocator;

/// The tool whose result named the file. `read` is tracked but, as in the
/// package, not marked in the tree.
pub const Kind = enum { read, write, edit };

/// The command the package registers (`src/index.ts:119`), and the description
/// it registers it with (`:120`), verbatim.
pub const command_name = "readfiles";
pub const command_description =
    "Open file browser as a floating overlay (optional: /readfiles <path> to start outside the current directory)";
/// The syntax the package's handler accepts: an optional path, resolved from
/// the run's cwd (`src/index.ts:123`).
pub const command_usage = "[path]";

pub const Activity = struct {
    path: []u8,
    kind: Kind,
};

/// A tool call whose result has not arrived yet. The package reads the path
/// from `event.input` on `tool_result`; pz keeps Pi's two event shapes apart,
/// so the call's input is saved here until its result names the same `id`.
const Pending = struct {
    id: []u8,
    path: []u8,
    kind: Kind,
};

pub const Tracker = struct {
    alloc: Allocator,
    entries: std.ArrayListUnmanaged(Activity) = .empty,
    pending: std.ArrayListUnmanaged(Pending) = .empty,
    /// The session whose activity is held. A different id is a session switch,
    /// which clears the activity the way `session_before_switch` does.
    session: ?[]u8 = null,
    /// The absolute working directory the call's relative paths resolve
    /// against. `noteCall` borrows it; the run sets it once.
    cwd_hint: ?[]const u8 = null,

    pub fn init(alloc: Allocator) Tracker {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *Tracker) void {
        self.clearEntries();
        self.clearPending();
        if (self.session) |sid| self.alloc.free(sid);
        self.session = null;
        self.* = undefined;
    }

    fn clearEntries(self: *Tracker) void {
        for (self.entries.items) |entry| self.alloc.free(entry.path);
        self.entries.deinit(self.alloc);
        self.entries = .empty;
    }

    fn clearPending(self: *Tracker) void {
        for (self.pending.items) |item| {
            self.alloc.free(item.id);
            self.alloc.free(item.path);
        }
        self.pending.deinit(self.alloc);
        self.pending = .empty;
    }

    /// `session_start` / `session_before_switch`: the set is empty again. The
    /// package also forgets its browse position; pz has no restore setting (it
    /// would read `~/.pi`, and the row's default is off).
    pub fn reset(self: *Tracker) void {
        self.clearEntries();
        self.clearPending();
    }

    /// Start (or continue) the session named `sid`. Returns true when the id
    /// changed, which is the package's session switch.
    pub fn beginSession(self: *Tracker, sid: []const u8) Allocator.Error!bool {
        if (self.session) |held| {
            if (std.mem.eql(u8, held, sid)) return false;
            self.alloc.free(held);
            self.session = null;
        }
        self.reset();
        self.session = try self.alloc.dupe(u8, sid);
        return true;
    }

    /// Record a tool call. Its path waits for the matching result. Returns true
    /// when the call names a file this tracker follows.
    pub fn noteCall(self: *Tracker, id: []const u8, tool_name: []const u8, args_json: []const u8) Allocator.Error!bool {
        const kind = kindOf(tool_name) orelse return false;
        const path = (try observedToolPath(self.alloc, tool_name, args_json, self.cwd_hint orelse "/")) orelse return false;
        errdefer self.alloc.free(path);
        // A repeated call id replaces the earlier path, the way the loop's
        // retry would.
        for (self.pending.items, 0..) |item, idx| {
            if (!std.mem.eql(u8, item.id, id)) continue;
            self.alloc.free(item.path);
            self.alloc.free(item.id);
            _ = self.pending.orderedRemove(idx);
            break;
        }
        const owned_id = try self.alloc.dupe(u8, id);
        errdefer self.alloc.free(owned_id);
        try self.pending.append(self.alloc, .{ .id = owned_id, .path = path, .kind = kind });
        return true;
    }

    pub fn setCwd(self: *Tracker, cwd: []const u8) void {
        self.cwd_hint = cwd;
    }

    /// Record a tool result. Only a call seen by `noteCall` can name a file.
    /// Returns true when this result added one.
    pub fn noteResult(self: *Tracker, id: []const u8) Allocator.Error!bool {
        for (self.pending.items, 0..) |item, idx| {
            if (!std.mem.eql(u8, item.id, id)) continue;
            const moved = self.pending.orderedRemove(idx);
            if (self.marked(moved.path)) {
                self.alloc.free(moved.path);
                self.alloc.free(moved.id);
                return false;
            }
            self.alloc.free(moved.id);
            try self.addActivity(moved.path, moved.kind);
            return true;
        }
        return false;
    }

    fn addActivity(self: *Tracker, path: []u8, kind: Kind) Allocator.Error!void {
        self.entries.append(self.alloc, .{ .path = path, .kind = kind }) catch |err| {
            self.alloc.free(path);
            return err;
        };
    }

    /// One-shot form for a call whose result is already known, used by tests
    /// and by callers that have no provider events to pair.
    pub fn note(self: *Tracker, tool_name: []const u8, args_json: []const u8) Allocator.Error!bool {
        const kind = kindOf(tool_name) orelse return false;
        const path = (try observedToolPath(self.alloc, tool_name, args_json, self.cwd_hint orelse "/")) orelse return false;
        if (self.marked(path)) {
            self.alloc.free(path);
            return false;
        }
        try self.addActivity(path, kind);
        return true;
    }

    /// The package's set membership for any tracked activity.
    pub fn contains(self: *const Tracker, path: []const u8) bool {
        for (self.entries.items) |entry| {
            if (std.mem.eql(u8, entry.path, path)) return true;
        }
        return false;
    }

    /// Membership as the tree draws it: `write` and `edit` only
    /// (`src/browser.ts:211-218`).
    pub fn marked(self: *const Tracker, path: []const u8) bool {
        for (self.entries.items) |entry| {
            if (entry.kind == .read) continue;
            if (std.mem.eql(u8, entry.path, path)) return true;
        }
        return false;
    }

    pub fn kindOfPath(self: *const Tracker, path: []const u8) ?Kind {
        for (self.entries.items) |entry| {
            if (std.mem.eql(u8, entry.path, path)) return entry.kind;
        }
        return null;
    }

    pub fn count(self: *const Tracker) usize {
        return self.entries.items.len;
    }

    pub fn at(self: *const Tracker, index: usize) ?Activity {
        if (index >= self.entries.items.len) return null;
        return self.entries.items[index];
    }

    pub fn pendingCount(self: *const Tracker) usize {
        return self.pending.items.len;
    }
};

// ── run gating ──────────────────────────────────────────────────────────────

/// Whether the selected Pi profile loads the package whose extension registers
/// `/readfiles`. The slash dispatcher asks this before it answers the command,
/// the same way `simplify_cmd.enabled()` gates `/simplify`; the run sets it from
/// `plugin_enable.Resolved.files`.
var published_flag: bool = false;

pub fn setPublished(value: bool) void {
    published_flag = value;
}

pub fn published() bool {
    return published_flag;
}

fn kindOf(tool_name: []const u8) ?Kind {
    if (std.mem.eql(u8, tool_name, "read")) return .read;
    if (std.mem.eql(u8, tool_name, "write")) return .write;
    if (std.mem.eql(u8, tool_name, "edit")) return .edit;
    return null;
}

/// `getObservedToolActivityPath` (`src/activity.ts:3-11`): `write` reads
/// `input.path`, `edit` reads `input.file`. Pi 1.4.0's own edit tool spells the
/// field `path` (`edit.js:17`), so the native port accepts both, with the
/// package's field first.
///
/// The returned path is absolute and owned by `alloc`; null means the call is
/// not one this tracker follows or names no file.
pub fn observedToolPath(alloc: Allocator, tool_name: []const u8, args_json: []const u8, cwd: []const u8) Allocator.Error!?[]u8 {
    if (kindOf(tool_name) == null) return null;
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, args_json, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const object = parsed.value.object;

    const fields: []const []const u8 = if (std.mem.eql(u8, tool_name, "edit"))
        &.{ "file", "path" }
    else
        &.{"path"};
    for (fields) |field| {
        const raw = object.get(field) orelse continue;
        if (raw != .string) continue;
        const trimmed = std.mem.trim(u8, raw.string, " \t\r\n");
        if (trimmed.len == 0) continue;
        return try std.fs.path.resolve(alloc, &.{ cwd, trimmed });
    }
    return null;
}

// ── tests ──────────────────────────────────────────────────────────────────

/// The working directory of the run, in the host's own spelling.
///
/// The tracker resolves a relative path against the working directory, and
/// the host spells the result its own way: pi's node `path.resolve` answers
/// with backslashes on Windows, the same way `path.join` does. The tests
/// below therefore expect the host's own paths, not a POSIX spelling.
fn nativeCwd(alloc: std.mem.Allocator) ![]u8 {
    const raw = try iog.cwdAlloc(alloc);
    defer alloc.free(raw);
    return alloc.dupe(u8, raw);
}

/// The path of `name` under `cwd`, in the host's own spelling.
///
/// A tool call names its file with a forward slash on every host; the host's
/// own separator joins the parts, the way pi's node `path.resolve` answers
/// on Windows.
fn underCwd(alloc: std.mem.Allocator, cwd: []const u8, name: []const u8) ![]u8 {
    var out = try alloc.dupe(u8, cwd);
    errdefer alloc.free(out);
    var parts = std.mem.tokenizeScalar(u8, name, '/');
    while (parts.next()) |part| {
        const next = try std.fs.path.join(alloc, &.{ out, part });
        alloc.free(out);
        out = next;
    }
    return out;
}

test "P19 tracker: write.path and edit.file name files, and read is recorded" {
    const alloc = std.testing.allocator;
    var tracker = Tracker.init(alloc);
    defer tracker.deinit();
    _ = try tracker.beginSession("s1");

    try std.testing.expect(try tracker.noteCall("c1", "write", "{\"path\":\"a.txt\",\"content\":\"x\"}"));
    // With no cwd the relative path resolves against the filesystem root; the
    // result still records it, because a Pi `tool_result` names the file.
    try std.testing.expect((try tracker.noteResult("c1")) == true);
    try std.testing.expectEqual(@as(usize, 1), tracker.count());
    // The root-relative file, in this host's spelling.
    const root_relative = try std.fs.path.resolve(alloc, &.{ "/", "a.txt" });
    defer alloc.free(root_relative);
    try std.testing.expect(tracker.marked(root_relative));
    tracker.reset();

    const cwd = try nativeCwd(alloc);
    defer alloc.free(cwd);
    tracker.setCwd(cwd);
    try std.testing.expect(try tracker.note("write", "{\"path\":\"a.txt\",\"content\":\"x\"}"));
    try std.testing.expect(try tracker.note("edit", "{\"file\":\"src/b.zig\",\"edits\":[]}"));
    // Pi 1.4.0's edit tool spells the field `path`; the native port accepts it.
    try std.testing.expect(try tracker.note("edit", "{\"path\":\"src/c.zig\",\"edits\":[]}"));
    try std.testing.expect(try tracker.note("read", "{\"path\":\"src/read.zig\"}"));

    const a = try underCwd(alloc, cwd, "a.txt");
    defer alloc.free(a);
    const b = try underCwd(alloc, cwd, "src/b.zig");
    defer alloc.free(b);
    const c = try underCwd(alloc, cwd, "src/c.zig");
    defer alloc.free(c);
    const read = try underCwd(alloc, cwd, "src/read.zig");
    defer alloc.free(read);
    try std.testing.expect(tracker.contains(a));
    try std.testing.expect(tracker.contains(b));
    try std.testing.expect(tracker.contains(c));
    try std.testing.expect(tracker.contains(read));
    // The tree marks write/edit only (`src/browser.ts:211-213`).
    try std.testing.expect(tracker.marked(a));
    try std.testing.expect(tracker.marked(b));
    try std.testing.expect(!tracker.marked(read));
    try std.testing.expectEqual(Kind.read, tracker.kindOfPath(read).?);

    // The package's set has one entry per path.
    try std.testing.expect(!(try tracker.note("write", "{\"path\":\"a.txt\"}")));
    try std.testing.expectEqual(@as(usize, 4), tracker.count());
}

test "P19 tracker: a file is recorded only when its result arrives" {
    const alloc = std.testing.allocator;
    var tracker = Tracker.init(alloc);
    defer tracker.deinit();
    const cwd = try nativeCwd(alloc);
    defer alloc.free(cwd);
    tracker.setCwd(cwd);

    try std.testing.expect(try tracker.noteCall("call-7", "write", "{\"path\":\"late.txt\"}"));
    try std.testing.expectEqual(@as(usize, 1), tracker.pendingCount());
    try std.testing.expectEqual(@as(usize, 0), tracker.count());
    try std.testing.expect((try tracker.noteResult("other")) == false);
    try std.testing.expect((try tracker.noteResult("call-7")) == true);
    try std.testing.expectEqual(@as(usize, 1), tracker.count());
    const late = try underCwd(alloc, cwd, "late.txt");
    defer alloc.free(late);
    try std.testing.expect(tracker.marked(late));
    // A result that arrives twice adds nothing.
    try std.testing.expect((try tracker.noteResult("call-7")) == false);
}

test "P19 tracker: an unknown tool, bad JSON, or an empty path names no file" {
    const alloc = std.testing.allocator;
    var tracker = Tracker.init(alloc);
    defer tracker.deinit();
    tracker.setCwd("/w");
    try std.testing.expect(!(try tracker.note("bash", "{\"command\":\"true\"}")));
    try std.testing.expect(!(try tracker.note("write", "not json")));
    try std.testing.expect(!(try tracker.note("write", "{\"path\":\"   \"}")));
    try std.testing.expect(!(try tracker.note("write", "{\"path\":7}")));
    try std.testing.expectEqual(@as(usize, 0), tracker.count());
    try std.testing.expect(!(try tracker.noteCall("x", "edit", "{\"edits\":[]}")));
    try std.testing.expectEqual(@as(usize, 0), tracker.pendingCount());
}

test "P19 tracker: a session switch clears write and edit activity" {
    const alloc = std.testing.allocator;
    var tracker = Tracker.init(alloc);
    defer tracker.deinit();
    const cwd = try nativeCwd(alloc);
    defer alloc.free(cwd);
    tracker.setCwd(cwd);

    try std.testing.expect(try tracker.beginSession("session-a"));
    try std.testing.expect(try tracker.note("write", "{\"path\":\"a.txt\"}"));
    try std.testing.expectEqual(@as(usize, 1), tracker.count());
    // The same session keeps its activity.
    try std.testing.expect(!(try tracker.beginSession("session-a")));
    try std.testing.expectEqual(@as(usize, 1), tracker.count());

    // `session_before_switch`: the set and the pending calls are gone.
    try std.testing.expect(try tracker.beginSession("session-b"));
    try std.testing.expectEqual(@as(usize, 0), tracker.count());
    try std.testing.expectEqual(@as(usize, 0), tracker.pendingCount());
    try std.testing.expect(try tracker.note("edit", "{\"file\":\"b.txt\"}"));
    const b = try underCwd(alloc, cwd, "b.txt");
    defer alloc.free(b);
    const a = try underCwd(alloc, cwd, "a.txt");
    defer alloc.free(a);
    try std.testing.expect(tracker.marked(b));
    try std.testing.expect(!tracker.marked(a));
}

test "P19 tracker: reset clears the set without forgetting the session" {
    const alloc = std.testing.allocator;
    var tracker = Tracker.init(alloc);
    defer tracker.deinit();
    tracker.setCwd("/w");
    _ = try tracker.beginSession("s");
    _ = try tracker.note("write", "{\"path\":\"a.txt\"}");
    tracker.reset();
    try std.testing.expectEqual(@as(usize, 0), tracker.count());
    try std.testing.expect(!(try tracker.beginSession("s")));
}
