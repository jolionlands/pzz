//! Forking a session: copy the complete document into a NEW session and
//! record the parent link, the way pi's `--fork` does.
//!
//! pi forks from the session file: the source session is read, its entries are
//! written into a brand new session file, and the new session records the
//! source as its parent. The run then continues in the new session.
const std = @import("std");
const iog = @import("iog");
const sid_path = @import("path.zig");
const selector = @import("selector.zig");
const document = @import("document.zig");
const pi = @import("pi_format.zig");

test "fork retains raw branches and plugin metadata" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const raw =
        \\{"type":"session","version":3,"id":"source","timestamp":"2026-10-20T00:00:00.000Z","cwd":"C:/work","extraHeader":{"key":42}}
        \\{"type":"message","id":"u1","parentId":null,"timestamp":"2026-10-20T00:00:00.000Z","message":{"role":"user","content":"first"}}
        \\{"type":"message","id":"a1","parentId":"u1","timestamp":"2026-10-20T00:00:00.000Z","message":{"role":"assistant","content":[{"type":"text","text":"old branch"}]},"unknown":true}
        \\{"type":"custom","id":"p1","parentId":"u1","timestamp":"2026-10-20T00:00:00.000Z","customType":"plugin.state","data":{"value":17}}
        \\{"type":"label","id":"l1","parentId":"p1","timestamp":"2026-10-20T00:00:00.000Z","targetId":"a1","label":"saved"}
        \\
    ;
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "source.jsonl", .data = raw });
    try copySession(alloc, tmp.dir, "source", tmp.dir, "clone");
    var copied = try pi.readSessionFile(alloc, tmp.dir, "clone.jsonl");
    defer copied.deinit();
    const OhSnap = @import("ohsnap");
    const Result = struct { id: []const u8, parent_file: []const u8, entries: usize, branch: ?[]const u8, custom: i64, label: ?[]const u8 };
    const custom_value = copied.findEntry("p1").?.field("data").?.object.get("value").?;
    const custom = switch (custom_value) {
        .integer => |value| value,
        .number_string => |value| try std.fmt.parseInt(i64, value, 10),
        else => return error.TestUnexpectedResult,
    };
    try (OhSnap{}).snap(@src(),
        \\core.session.fork.test.fork retains raw branches and plugin metadata.Result
        \\  .id: []const u8
        \\    "clone"
        \\  .parent_file: []const u8
        \\    "source.jsonl"
        \\  .entries: usize = 4
        \\  .branch: ?[]const u8
        \\    "u1"
        \\  .custom: i64 = 17
        \\  .label: ?[]const u8
        \\    "saved"
    ).expectEqual(Result{ .id = copied.header.id, .parent_file = std.fs.path.basename(copied.header.parent_session.?), .entries = copied.entries.items.len, .branch = copied.findEntry("a1").?.parentId(), .custom = custom, .label = copied.findEntry("l1").?.labelText() });
    const source_path = try iog.realpathAlloc(alloc, tmp.dir, "source.jsonl");
    defer alloc.free(source_path);
    try std.testing.expectEqualStrings(source_path, copied.header.parent_session.?);
    const output = try tmp.dir.readFileAlloc(iog.get(), "clone.jsonl", alloc, .limited(8192));
    defer alloc.free(output);
    try std.testing.expect(std.mem.indexOf(u8, output, "\"extraHeader\":{\"key\":42}") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "\"unknown\":true") != null);
    const source = try tmp.dir.readFileAlloc(iog.get(), "source.jsonl", alloc, .limited(8192));
    defer alloc.free(source);
    try std.testing.expectEqualStrings(raw, source);
}

/// Resolve the source of a fork: a session file path, or a session id (exact
/// or prefix) in the session dir, exactly like `--session`.
pub fn resolveSource(
    alloc: std.mem.Allocator,
    base_dir: []const u8,
    raw: []const u8,
) !selector.Plan {
    if (sid_path.looksLikePath(raw)) return selector.fromPath(alloc, raw);
    return selector.fromIdOrPrefix(alloc, base_dir, raw);
}

/// Copy all raw entries of `src_sid` into `dst_sid` and record the parent link.
///
/// The source is read completely before anything is written, so a source that
/// cannot be read leaves no half-written fork behind. The target session file
/// is created exclusively: a fork never overwrites an existing session.
pub fn copySession(
    alloc: std.mem.Allocator,
    src_dir: std.Io.Dir,
    src_sid: []const u8,
    dst_dir: std.Io.Dir,
    dst_sid: []const u8,
) !void {
    var session = try prepareSession(alloc, src_dir, src_sid, dst_sid);
    defer session.deinit();
    document.saveExclusive(alloc, dst_dir, dst_sid, &session) catch |err| switch (err) {
        error.PathAlreadyExists => return error.SessionAlreadyExists,
        else => return err,
    };
}

/// Prepare a complete fork without creating its destination. Callers can
/// prepare the branch and UI before the single exclusive publication.
pub fn prepareSession(alloc: std.mem.Allocator, src_dir: std.Io.Dir, src_sid: []const u8, dst_sid: []const u8) !pi.Session {
    try sid_path.validateSid(dst_sid);
    var session = document.load(alloc, src_dir, src_sid) catch |err| switch (err) {
        error.FileNotFound => return error.SessionNotFound,
        else => return err,
    };
    errdefer session.deinit();
    const arena = session.allocator();
    const timestamp = pi.isoFromUnixMs(iog.unixMilli());
    const source_file = try sid_path.sidJsonlAlloc(alloc, src_sid);
    defer alloc.free(source_file);
    const source_path = try iog.realpathAlloc(alloc, src_dir, source_file);
    defer alloc.free(source_path);
    session.header.id = try arena.dupe(u8, dst_sid);
    session.header.timestamp = try arena.dupe(u8, &timestamp);
    session.header.parent_session = try arena.dupe(u8, source_path);
    return session;
}

/// Trim a private working copy of a document to one ancestor path.
/// Callers discard the copy on error. Native full-file forks are unchanged.
pub fn retainBranch(session: *pi.Session, leaf: ?[]const u8) !void {
    const a = session.allocator();
    var path: std.ArrayList(pi.Entry) = .empty;
    var replacements: std.StringHashMapUnmanaged([]const u8) = .empty;
    var next: ?[]const u8 = null;
    var cursor = leaf;
    var steps: usize = 0;
    while (cursor) |id| {
        if (steps >= session.entries.items.len) return error.CyclicParentGraph;
        steps += 1;
        const entry = session.findEntry(id) orelse return error.InvalidNavigationTarget;
        cursor = entry.parentId();
        if (entry.kind == .label) {
            if (next) |after| try replacements.put(a, id, after);
            continue;
        }
        next = id;
        try path.append(a, entry.*);
    }
    std.mem.reverse(pi.Entry, path.items);

    // Retain the latest label for a surviving target, including updates
    // written from another branch. Discard deleted labels and old revisions.
    var labels: std.ArrayList(pi.Entry) = .empty;
    var latest_title: ?pi.Entry = null;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var pos = session.entries.items.len;
    while (pos != 0) {
        pos -= 1;
        const entry = session.entries.items[pos];
        if (entry.kind == .session_info and latest_title == null) latest_title = entry;
        if (entry.kind != .label) continue;
        const target = entry.labelTargetId() orelse continue;
        if ((try seen.getOrPut(a, target)).found_existing) continue;
        if (entry.labelText()) |text| if (text.len > 0) try labels.append(a, entry);
    }

    session.entries.clearRetainingCapacity();
    session.by_id.clearRetainingCapacity();
    var parent: ?[]const u8 = null;
    for (path.items) |*entry| {
        try entry.obj.put(a, "parentId", if (parent) |id| .{ .string = id } else .null);
        if (entry.kind == .compaction) {
            if (entry.stringField("firstKeptEntryId")) |first| {
                if (replacements.get(first)) |kept| try entry.obj.put(a, "firstKeptEntryId", .{ .string = kept });
            }
        }
        try pi.appendEntry(session, entry.*);
        parent = entry.id();
    }
    // A rename or clear applies to all branches. Keep its metadata even
    // when the event was written on a sibling whose messages we discarded.
    if (latest_title) |title| {
        if (session.findEntry(title.id().?) == null) {
            var copy = title;
            try copy.obj.put(a, "parentId", if (parent) |id| .{ .string = id } else .null);
            try pi.appendEntry(session, copy);
            parent = copy.id();
        }
    }
    std.mem.reverse(pi.Entry, labels.items);
    const seed: u64 = @bitCast(iog.unixMilli());
    for (labels.items, 0..) |*label, i| {
        const target = label.labelTargetId().?;
        if (session.findEntry(target) == null) continue;
        const id = try document.nextId(session, seed +% i);
        try pi.appendEntry(session, try pi.newLabel(a, id, parent, label.timestamp() orelse session.header.timestamp, target, label.labelText()));
        parent = id;
    }
}

test "PZZ local slash clone keeps the last session-wide title including an explicit clear" {
    const raw =
        \\{"type":"session","version":3,"id":"src","cwd":".","timestamp":"2026-01-01T00:00:00.000Z"}
        \\{"type":"session_info","id":"a","parentId":null,"name":"earlier"}
        \\{"type":"message","id":"b","parentId":"a","message":{"role":"user","content":"sibling"}}
        \\{"type":"session_info","id":"c","parentId":"b","name":"current"}
        \\{"type":"message","id":"d","parentId":"a","message":{"role":"user","content":"active"}}
        \\
    ;
    for ([_]bool{ false, true }) |clear| {
        var doc = try pi.parseSession(std.testing.allocator, raw);
        defer doc.deinit();
        if (clear) try pi.appendEntry(&doc, try pi.newSessionInfo(doc.allocator(), "e", "b", doc.header.timestamp, null));
        try retainBranch(&doc, "d");
        try pi.validate(&doc);
        try std.testing.expect(doc.findEntry("b") == null);
        const last = doc.entries.items[doc.entries.items.len - 1];
        try std.testing.expect(last.kind == .session_info);
        try std.testing.expectEqualStrings("d", last.parentId().?);
        try std.testing.expectEqualStrings(if (clear) "" else "current", last.sessionName() orelse "");
    }
}

test "fork retains current labels on the selected path and redirects a removed compaction boundary" {
    const raw =
        \\{"type":"session","version":3,"id":"src","cwd":"/work","timestamp":"2026-03-01T00:00:00.000Z"}
        \\{"type":"message","id":"u0","parentId":null,"message":{"role":"user","content":"first"},"timestamp":"2026-03-01T00:00:00.000Z"}
        \\{"type":"label","id":"old","parentId":"u0","targetId":"u0","label":"old","timestamp":"2026-03-01T00:00:00.000Z"}
        \\{"type":"message","id":"u1","parentId":"old","message":{"role":"user","content":"second"},"timestamp":"2026-03-01T00:00:00.000Z"}
        \\{"type":"compaction","id":"c","parentId":"u1","summary":"compressed","firstKeptEntryId":"old","tokensBefore":42,"timestamp":"2026-03-01T00:00:00.000Z"}
        \\{"type":"message","id":"other","parentId":"u0","message":{"role":"user","content":"sibling"},"timestamp":"2026-03-01T00:00:00.000Z"}
        \\{"type":"label","id":"latest","parentId":"other","targetId":"u0","label":"new","timestamp":"2026-03-01T00:00:00.000Z"}
        \\{"type":"label","id":"sibling","parentId":"latest","targetId":"other","label":"ignore","timestamp":"2026-03-01T00:00:00.000Z"}
        \\{"type":"label","id":"discard","parentId":"sibling","targetId":"u1","label":"discarded","timestamp":"2026-03-01T00:00:00.000Z"}
        \\{"type":"label","id":"unset","parentId":"discard","targetId":"u1","timestamp":"2026-03-01T00:00:00.000Z"}
        \\
    ;
    var session = try pi.parseSession(std.testing.allocator, raw);
    defer session.deinit();
    try retainBranch(&session, "c");
    try std.testing.expectEqual(@as(usize, 4), session.entries.items.len);
    try std.testing.expect(session.findEntry("other") == null);
    try std.testing.expect(session.findEntry("old") == null);
    try std.testing.expectEqualStrings("u0", session.findEntry("u1").?.parentId().?);
    try std.testing.expectEqualStrings("u1", session.findEntry("c").?.compactionFirstKeptEntryId().?);
    const current = session.entries.items[3];
    try std.testing.expectEqualStrings("c", current.parentId().?);
    try std.testing.expectEqualStrings("u0", current.labelTargetId().?);
    try std.testing.expectEqualStrings("new", current.labelText().?);
    try std.testing.expectEqualStrings(current.id().?, document.leaf(&session).?);
}

test "fork copies the complete source and records the parent link" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = "src.jsonl",
        .data = @embedFile("fixtures/pi_session_v3.jsonl"),
    });

    try copySession(std.testing.allocator, tmp.dir, "src", tmp.dir, "dst");

    var forked = try pi.readSessionFile(std.testing.allocator, tmp.dir, "dst.jsonl");
    defer forked.deinit();
    try std.testing.expectEqualStrings("dst", forked.header.id);
    try std.testing.expect(std.fs.path.isAbsolute(forked.header.parent_session.?));
    try std.testing.expectEqualStrings("src.jsonl", std.fs.path.basename(forked.header.parent_session.?));
    try std.testing.expectEqual(@as(usize, 12), forked.entries.items.len);
    try std.testing.expectEqualStrings("hello", forked.findEntry("e0000003").?.messageContent().?.items[0].object.get("text").?.string);
}

test "fork accepts a session holding only a user message (pi 1.4.0 _hasConversation)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = "src.jsonl",
        .data =
        \\{"type":"session","version":3,"id":"src","timestamp":"2026-10-20T00:00:00.000Z","cwd":"/w"}
        \\{"type":"message","id":"u1","parentId":null,"timestamp":"2026-10-20T00:00:00.000Z","message":{"role":"user","content":"hi","timestamp":1}}
        \\
        ,
    });
    try copySession(std.testing.allocator, tmp.dir, "src", tmp.dir, "dst");
    var forked = try pi.readSessionFile(std.testing.allocator, tmp.dir, "dst.jsonl");
    defer forked.deinit();
    try std.testing.expectEqual(@as(usize, 1), forked.entries.items.len);
}

test "fork refuses to overwrite an existing session" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "src.jsonl", .data = @embedFile("fixtures/pi_session_v3.jsonl") });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "dst.jsonl", .data = "" });

    try std.testing.expectError(
        error.SessionAlreadyExists,
        copySession(std.testing.allocator, tmp.dir, "src", tmp.dir, "dst"),
    );
}

test "fork of a session that does not exist fails closed" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try std.testing.expectError(
        error.SessionNotFound,
        copySession(std.testing.allocator, tmp.dir, "missing", tmp.dir, "dst"),
    );

    // Nothing was written: the fork failed instead of starting a new session.
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(iog.get(), "dst.jsonl", .{}));
}

test "fork of a malformed session fails closed" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = "src.jsonl",
        .data = "{\"type\":\"session\",\"version\":3,\"id\":\"s1\",\"timestamp\":\"2026-10-20T00:00:00.000Z\",\"cwd\":\"C:/work\"}\nnot json\n",
    });

    try std.testing.expectError(
        error.MalformedSessionLine,
        copySession(std.testing.allocator, tmp.dir, "src", tmp.dir, "dst"),
    );

    // The fork left no session behind.
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(iog.get(), "dst.jsonl", .{}));
}

test "fork source resolves a session path and an id prefix" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "abc123.jsonl", .data = "" });

    const dir_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(dir_abs);

    var by_prefix = try resolveSource(std.testing.allocator, dir_abs, "abc");
    defer by_prefix.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("abc123", by_prefix.sid);

    // A path argument is a path, the way pi resolves it: against the working
    // directory, not against the session dir.
    const file_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, "abc123.jsonl");
    defer std.testing.allocator.free(file_abs);
    var by_path = try resolveSource(std.testing.allocator, dir_abs, file_abs);
    defer by_path.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("abc123", by_path.sid);
}
