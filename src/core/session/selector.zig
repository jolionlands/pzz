//! Session selector: resolve SID from args or create new.
const std = @import("std");
const iog = @import("iog");
const sid_path = @import("path.zig");

const jsonl_ext = ".jsonl";

pub const Plan = struct {
    sid: []u8,
    dir_path: []u8,
    /// This selection reserved a new key without publishing a document.
    fresh: bool = false,

    pub fn deinit(self: *Plan, alloc: std.mem.Allocator) void {
        alloc.free(self.sid);
        alloc.free(self.dir_path);
        self.* = undefined;
    }
};

fn ownedPlan(alloc: std.mem.Allocator, sid: []const u8, dir_path: []const u8) !Plan {
    const owned_sid = try alloc.dupe(u8, sid);
    errdefer alloc.free(owned_sid);
    return .{ .sid = owned_sid, .dir_path = try alloc.dupe(u8, dir_path) };
}

pub fn latestInDir(alloc: std.mem.Allocator, base_dir: []const u8) !Plan {
    var dir = iog.cwd().openDir(iog.get(), base_dir, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return error.SessionNotFound,
        else => return err,
    };
    defer dir.close(iog.get());

    const sid = try latestSidAlloc(alloc, dir);
    errdefer alloc.free(sid);
    return .{
        .sid = sid,
        .dir_path = try alloc.dupe(u8, base_dir),
    };
}

pub fn fromIdOrPrefix(alloc: std.mem.Allocator, base_dir: []const u8, tok: []const u8) !Plan {
    try sid_path.validateSid(tok);

    var dir = iog.cwd().openDir(iog.get(), base_dir, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return error.SessionNotFound,
        else => return err,
    };
    defer dir.close(iog.get());

    // The exact id first: pi looks the id up in the session's file name, and
    // an exact id beats a longer name that happens to start with it.
    if (try sessionStemInDir(alloc, dir, tok)) |exact| {
        defer alloc.free(exact);
        return ownedPlan(alloc, exact, base_dir);
    }

    const sid = try uniqueMatch(alloc, dir, tok, .prefix) orelse
        (if (tok.len == 8) try uniqueMatch(alloc, dir, tok, .uuid_short) else null) orelse return error.SessionNotFound;
    errdefer alloc.free(sid);
    return .{ .sid = sid, .dir_path = try alloc.dupe(u8, base_dir) };
}

fn uniqueMatch(alloc: std.mem.Allocator, dir: std.Io.Dir, tok: []const u8, mode: enum { prefix, uuid_short }) !?[]u8 {
    var matched_sid: ?[]u8 = null;
    errdefer if (matched_sid) |v| alloc.free(v);

    var it = dir.iterate();
    while (try it.next(iog.get())) |ent| {
        if (ent.kind != .file) continue;
        const id = sid_path.fileSessionId(ent.name) orelse continue;
        const stem = ent.name[0 .. ent.name.len - jsonl_ext.len];
        // pi matches a prefix of the id, which sits after the timestamp in a
        // pi-named file; the older pz name is the id, so its stem is used.
        switch (mode) {
            .prefix => if (!std.mem.startsWith(u8, id, tok) and !std.mem.startsWith(u8, stem, tok)) continue,
            .uuid_short => if (!std.mem.eql(u8, sid_path.uuidShortId(id) orelse continue, tok)) continue,
        }

        if (matched_sid != null) return error.AmbiguousSession;
        matched_sid = try alloc.dupe(u8, stem);
    }

    return matched_sid;
}

/// The key of the session with this exact id, if the directory holds one.
///
/// pi's `findById` (session-manager.js:1421): the id is exact and is never
/// looked up by prefix. The id is in the name of the file
/// (`<timestamp>_<session-id>.jsonl`), so the directory is walked and nothing
/// is read.
pub fn findById(alloc: std.mem.Allocator, base_dir: []const u8, id: []const u8) !?[]u8 {
    try sid_path.validateSessionId(id);

    var dir = iog.cwd().openDir(iog.get(), base_dir, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer dir.close(iog.get());

    return sessionStemInDir(alloc, dir, id);
}

/// The key of the session with this exact id, in an open directory.
fn sessionStemInDir(alloc: std.mem.Allocator, dir: std.Io.Dir, id: []const u8) !?[]u8 {
    var it = dir.iterate();
    while (try it.next(iog.get())) |ent| {
        if (ent.kind != .file) continue;
        if (!sid_path.fileHoldsSession(ent.name, id)) continue;
        return try alloc.dupe(u8, ent.name[0 .. ent.name.len - jsonl_ext.len]);
    }
    return null;
}

pub fn fromPath(alloc: std.mem.Allocator, raw_path: []const u8) !Plan {
    if (raw_path.len == 0) return error.InvalidSessionPath;

    const dir_path = std.fs.path.dirname(raw_path) orelse ".";
    const base = std.fs.path.basename(raw_path);
    if (base.len == 0) return error.InvalidSessionPath;

    // The session's key is the name of its file without the extension, so a
    // path names the session it holds whichever way the file is named.
    const sid = if (std.mem.endsWith(u8, base, jsonl_ext))
        base[0 .. base.len - jsonl_ext.len]
    else
        base;
    if (sid.len == 0) return error.InvalidSessionPath;
    try sid_path.validateSid(sid);

    const file_path = if (std.mem.endsWith(u8, base, jsonl_ext))
        try alloc.dupe(u8, raw_path)
    else blk: {
        const sid_file = try sid_path.sidJsonlAlloc(alloc, sid);
        defer alloc.free(sid_file);
        break :blk try std.fs.path.join(alloc, &.{ dir_path, sid_file });
    };
    defer alloc.free(file_path);

    if (std.fs.path.isAbsolute(file_path)) {
        iog.accessAbsolute(file_path, .{}) catch |err| switch (err) {
            error.FileNotFound => return error.SessionNotFound,
            else => return err,
        };
    } else {
        iog.access(iog.cwd(), file_path) catch |err| switch (err) {
            error.FileNotFound => return error.SessionNotFound,
            else => return err,
        };
    }

    return ownedPlan(alloc, sid, dir_path);
}

fn latestSidAlloc(alloc: std.mem.Allocator, dir: std.Io.Dir) ![]u8 {
    const Mtime = @TypeOf((@as(std.Io.File.Stat, undefined)).mtime);
    var best_sid: ?[]u8 = null;
    defer if (best_sid) |v| alloc.free(v);
    var best_mtime: ?Mtime = null;

    var it = dir.iterate();
    while (try it.next(iog.get())) |ent| {
        if (ent.kind != .file) continue;
        const sid = fileSid(ent.name) orelse continue;
        sid_path.validateSid(sid) catch continue;

        const st = try dir.statFile(iog.get(), ent.name, .{});
        const better = if (best_sid == null)
            true
        else if (st.mtime.nanoseconds > best_mtime.?.nanoseconds)
            true
        else if (st.mtime.nanoseconds == best_mtime.?.nanoseconds and std.mem.order(u8, sid, best_sid.?) == .gt)
            true
        else
            false;
        if (!better) continue;

        try replaceSid(alloc, &best_sid, sid);
        best_mtime = st.mtime;
    }

    const sid = best_sid orelse return error.SessionNotFound;
    best_sid = null;
    return sid;
}

fn replaceSid(alloc: std.mem.Allocator, current: *?[]u8, sid: []const u8) !void {
    const replacement = try alloc.dupe(u8, sid);
    if (current.*) |value| alloc.free(value);
    current.* = replacement;
}

fn fileSid(name: []const u8) ?[]const u8 {
    if (!std.mem.endsWith(u8, name, jsonl_ext)) return null;
    if (name.len <= jsonl_ext.len) return null;
    // A session's key is the name of its file without the extension, whichever
    // way pi or pz named it: `<timestamp>_<session-id>` or `<session-id>`.
    return name[0 .. name.len - jsonl_ext.len];
}

test "latest selector picks newest session and falls back deterministically" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    const Snap = struct {
        sid: []const u8,
        same_dir: bool,
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = "100.jsonl",
        .data = "{\"version\":1,\"at_ms\":1,\"data\":{\"prompt\":{\"text\":\"a\"}}}\n",
    });
    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = "200.jsonl",
        .data = "{\"version\":1,\"at_ms\":1,\"data\":{\"prompt\":{\"text\":\"b\"}}}\n",
    });

    const dir_path = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(dir_path);

    var plan = try latestInDir(std.testing.allocator, dir_path);
    defer plan.deinit(std.testing.allocator);

    try oh.snap(@src(),
        \\core.session.selector.test.latest selector picks newest session and falls back deterministically.Snap
        \\  .sid: []const u8
        \\    "200"
        \\  .same_dir: bool = true
    ).expectEqual(Snap{
        .sid = plan.sid,
        .same_dir = std.mem.eql(u8, dir_path, plan.dir_path),
    });
}

test "id selector resolves exact id and unique prefix" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = "abc123.jsonl",
        .data = "{}\n",
    });
    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = "def456.jsonl",
        .data = "{}\n",
    });

    const dir_path = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(dir_path);

    var exact = try fromIdOrPrefix(std.testing.allocator, dir_path, "abc123");
    defer exact.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("abc123", exact.sid);

    var pref = try fromIdOrPrefix(std.testing.allocator, dir_path, "def");
    defer pref.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("def456", pref.sid);

    try std.testing.expectError(error.SessionNotFound, fromIdOrPrefix(std.testing.allocator, dir_path, "zzz"));
}

test "same-folder UUID labels resume the matching session without masking legacy prefixes" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(dir);
    const one = "2026-11-24T09-30-12-123Z_019ab398-1234-789a-8abc-000011112222";
    const two = "2026-11-24T09-30-12-123Z_019ab398-1234-789a-8abc-000033334444";
    try iog.writeFile(tmp.dir, one ++ ".jsonl", "");
    try iog.writeFile(tmp.dir, two ++ ".jsonl", "");
    var first = try fromIdOrPrefix(a, dir, "11112222");
    defer first.deinit(a);
    try std.testing.expectEqualStrings(one, first.sid);
    var second = try fromIdOrPrefix(a, dir, "33334444");
    defer second.deinit(a);
    try std.testing.expectEqualStrings(two, second.sid);
    try iog.writeFile(tmp.dir, "11112222-work.jsonl", "");
    var legacy = try fromIdOrPrefix(a, dir, "11112222");
    defer legacy.deinit(a);
    try std.testing.expectEqualStrings("11112222-work", legacy.sid);
    try iog.writeFile(tmp.dir, "019ab398-0000-7000-8000-ffff33334444.jsonl", "");
    try std.testing.expectError(error.AmbiguousSession, fromIdOrPrefix(a, dir, "33334444"));
}

test "id selector rejects ambiguous prefix" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = "aa1.jsonl",
        .data = "{}\n",
    });
    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = "aa2.jsonl",
        .data = "{}\n",
    });

    const dir_path = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(dir_path);

    try std.testing.expectError(error.AmbiguousSession, fromIdOrPrefix(std.testing.allocator, dir_path, "aa"));
}

test "session-undo: exact selector wins over a colliding longer prefix" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "abc.jsonl", .data = "{}\n" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "abc123.jsonl", .data = "{}\n" });
    const dir_path = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir_path);
    var plan = try fromIdOrPrefix(alloc, dir_path, "abc");
    defer plan.deinit(alloc);
    try std.testing.expectError(error.AmbiguousSession, fromIdOrPrefix(alloc, dir_path, "ab"));
    var trace: [96]u8 = undefined;
    const summary = try std.fmt.bufPrint(&trace, "sid={s} selected_dir={any}", .{ plan.sid, std.mem.eql(u8, plan.dir_path, dir_path) });
    try oh.snap(@src(),
        \\[]u8
        \\  "sid=abc selected_dir=true"
    ).expectEqual(summary);
}

test "session-undo: latest selector retains its previous owner on replacement OOM" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    const alloc = std.testing.allocator;
    var best: ?[]u8 = try alloc.dupe(u8, "previous");
    defer if (best) |value| alloc.free(value);
    const owner = best.?.ptr;
    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, replaceSid(failing.allocator(), &best, "replacement"));
    var trace: [96]u8 = undefined;
    const summary = try std.fmt.bufPrint(&trace, "selected={s} same_owner={any}", .{ best.?, owner == best.?.ptr });
    try oh.snap(@src(),
        \\[]u8
        \\  "selected=previous same_owner=true"
    ).expectEqual(summary);
}

test "session-undo: latest selector frees all allocation failure paths" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "100.jsonl", .data = "{}\n" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "200.jsonl", .data = "{}\n" });
    const dir_path = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir_path);
    try std.testing.checkAllAllocationFailures(alloc, struct {
        fn check(failing: std.mem.Allocator, selected_dir: []const u8) !void {
            var plan = try latestInDir(failing, selected_dir);
            defer plan.deinit(failing);
        }
    }.check, .{dir_path});
}

test "path selector resolves sid and directory from jsonl path" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    const Snap = struct {
        sid: []const u8,
        same_dir: bool,
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), "sess");
    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = "sess/sid-1.jsonl",
        .data = "{}\n",
    });

    const file_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, "sess/sid-1.jsonl");
    defer std.testing.allocator.free(file_abs);
    const dir_abs = std.fs.path.dirname(file_abs) orelse return error.TestUnexpectedResult;
    var plan = try fromPath(std.testing.allocator, file_abs);
    defer plan.deinit(std.testing.allocator);

    try oh.snap(@src(),
        \\core.session.selector.test.path selector resolves sid and directory from jsonl path.Snap
        \\  .sid: []const u8
        \\    "sid-1"
        \\  .same_dir: bool = true
    ).expectEqual(Snap{
        .sid = plan.sid,
        .same_dir = std.mem.eql(u8, dir_abs, plan.dir_path),
    });

    const missing_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, "sess");
    defer std.testing.allocator.free(missing_abs);
    const missing_file = try std.fs.path.join(std.testing.allocator, &.{ missing_abs, "missing.jsonl" });
    defer std.testing.allocator.free(missing_file);
    try std.testing.expectError(error.SessionNotFound, fromPath(std.testing.allocator, missing_file));
}

test "session id lookup finds the exact id inside a pi-named file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), "sess");
    const dir_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, "sess");
    defer std.testing.allocator.free(dir_abs);

    // pi names the file `<timestamp>_<session-id>.jsonl`, so the id an exact
    // lookup is given is not the whole name.
    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = "sess/2026-08-16T00-04-12-696Z_0199fixed.jsonl",
        .data = "{}\n",
    });

    const stem = (try findById(std.testing.allocator, dir_abs, "0199fixed")) orelse return error.TestUnexpectedResult;
    defer std.testing.allocator.free(stem);
    try std.testing.expectEqualStrings("2026-08-16T00-04-12-696Z_0199fixed", stem);

    // The id is exact: a prefix finds nothing, and no id at all is null.
    try std.testing.expectEqual(@as(?[]u8, null), try findById(std.testing.allocator, dir_abs, "0199"));
    try std.testing.expectEqual(@as(?[]u8, null), try findById(std.testing.allocator, dir_abs, "missing"));
    // The id has to be a session id, not a path.
    try std.testing.expectError(error.InvalidSessionId, findById(std.testing.allocator, dir_abs, "a/b"));
}

test "P41 a prefix of the session id selects the pi-named session" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), "sess");
    const dir_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, "sess");
    defer std.testing.allocator.free(dir_abs);

    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = "sess/2026-08-16T00-04-12-696Z_0199aabb.jsonl",
        .data = "{}\n",
    });

    // The prefix matches the id, which sits after the timestamp, and the plan
    // names the file's key so the session can be opened.
    var plan = try fromIdOrPrefix(std.testing.allocator, dir_abs, "0199a");
    defer plan.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("2026-08-16T00-04-12-696Z_0199aabb", plan.sid);
    try std.testing.expectEqualStrings(dir_abs, plan.dir_path);
}
