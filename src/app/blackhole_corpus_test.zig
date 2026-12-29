//! Row P17, part D: the project memory corpus of the owner's `pi-blackhole`
//! 0.5.3 package, replayed against the package's own `buildProjectMemoryCorpus`
//! (`src/project-recall/corpus.ts`), run under Node on the same directory tree.
//! `blackhole_corpus_oracle.json` holds the tree (session files of the project,
//! of its git root, of a foreign project; pending buffers of known, foreign and
//! lost sessions) and the corpus the package built from it.
const std = @import("std");
const iog = @import("iog");
const corpus_mod = @import("blackhole_corpus.zig");
const ex = @import("../core/tools/plugins/blackhole_export.zig");

const oracle_json = @embedFile("blackhole_corpus_oracle.json");
const Value = std.json.Value;

fn get(v: Value, key: []const u8) Value {
    return v.object.get(key) orelse std.debug.panic("oracle lacks {s}", .{key});
}

fn expectOptionalString(want: Value, got: ?[]const u8) !void {
    if (want == .null) {
        try std.testing.expect(got == null);
    } else {
        try std.testing.expect(got != null);
        try std.testing.expectEqualStrings(want.string, got.?);
    }
}

fn sourceName(source: ex.Source) []const u8 {
    return @tagName(source);
}

test "P17-D export corpus: the session files and pending buffers are read the way the package reads them" {
    const alloc = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(Value, alloc, oracle_json, .{});
    defer parsed.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // The tree the oracle read.
    var it = get(parsed.value, "files").object.iterator();
    while (it.next()) |entry| {
        if (std.fs.path.dirname(entry.key_ptr.*)) |dir| try iog.makePath(tmp.dir, dir);
        try iog.writeFile(tmp.dir, entry.key_ptr.*, entry.value_ptr.*.string);
    }
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const options = get(parsed.value, "options");
    const session_dir = try std.fs.path.join(alloc, &.{ root, get(options, "sessionDir").string });
    defer alloc.free(session_dir);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const corpus = try corpus_mod.build(arena_state.allocator(), .{
        .cwd = get(options, "cwd").string,
        .git_root = get(options, "gitRoot").string,
        .agent_dir = root,
        .session_dir = session_dir,
        .active_session_id = get(options, "activeSessionId").string,
    }, .{ .fixed_minutes = -300 });

    const want = get(parsed.value, "expected");
    try std.testing.expectEqual(@as(usize, @intCast(get(want, "sessionsConsidered").integer)), corpus.sessions_considered);
    try std.testing.expectEqual(@as(usize, @intCast(get(want, "filesWithMarkers").integer)), corpus.files_with_markers);
    try std.testing.expectEqual(@as(usize, @intCast(get(want, "orphanedSessions").integer)), corpus.orphaned_sessions);

    const dropped = get(want, "droppedIds").array.items;
    try std.testing.expectEqual(dropped.len, corpus.dropped_ids.len);
    for (dropped, corpus.dropped_ids) |id, got| try std.testing.expectEqualStrings(id.string, got);

    const observations = get(want, "observations").array.items;
    try std.testing.expectEqual(observations.len, corpus.observations.len);
    for (observations, corpus.observations) |o, got| {
        try std.testing.expectEqualStrings(get(o, "content").string, got.content);
        try std.testing.expectEqualStrings(get(o, "relevance").string, @tagName(got.relevance));
        try std.testing.expectEqualStrings(get(o, "sessionId").string, got.session_id);
        try std.testing.expectEqualStrings(get(o, "source").string, sourceName(got.source));
        try expectOptionalString(get(o, "id"), got.id);
        const timestamp = o.object.get("timestamp") orelse Value{ .null = {} };
        try expectOptionalString(timestamp, got.timestamp);
    }

    const reflections = get(want, "reflections").array.items;
    try std.testing.expectEqual(reflections.len, corpus.reflections.len);
    for (reflections, corpus.reflections) |r, got| {
        try std.testing.expectEqualStrings(get(r, "content").string, got.content);
        try std.testing.expectEqualStrings(get(r, "sessionId").string, got.session_id);
        try std.testing.expectEqualStrings(get(r, "source").string, sourceName(got.source));
        try expectOptionalString(get(r, "timestamp"), got.timestamp);
        // The package keeps a non-string id the file held; it can match no
        // observation, so the port drops it.
        var strings: usize = 0;
        for (get(r, "supportingObservationIds").array.items) |id| {
            if (id != .string) continue;
            try std.testing.expectEqualStrings(id.string, got.supporting_observation_ids[strings]);
            strings += 1;
        }
        try std.testing.expectEqual(strings, got.supporting_observation_ids.len);
    }
}

test "P17-D export corpus: the scope directory name is the package's" {
    const alloc = std.testing.allocator;
    const posix = try corpus_mod.encodeScopeDir(alloc, "/home/u/proj");
    defer alloc.free(posix);
    try std.testing.expectEqualStrings("--home-u-proj--", posix);
    const windows = try corpus_mod.encodeScopeDir(alloc, "C:\\Users\\alice\\proj");
    defer alloc.free(windows);
    try std.testing.expectEqualStrings("--C--Users-alice-proj--", windows);
}

const final_session =
    \\{"type":"session","version":3,"id":"actual-session","cwd":"/work"}
    \\{"type":"custom","id":"o1","customType":"om.observations.recorded","data":{"coversUpToId":"e0","observations":[{"id":"obs","content":"memory","timestamp":"?","relevance":"low","sourceEntryIds":["e0"],"tokenCount":2}]}}
    \\
;

fn corpusAllocationCase(fail: std.mem.Allocator, path: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(fail);
    defer arena.deinit();
    const corpus = try corpus_mod.build(arena.allocator(), .{ .cwd = "/work", .session_dir = path }, .{});
    try std.testing.expectEqual(@as(usize, 1), corpus.observations.len);
}

test "IO-29 corpus checks session locks but leaves pending buffer JSON alone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(a, tmp.dir, ".");
    try iog.makePath(tmp.dir, "pi-blackhole");
    try iog.writeFile(tmp.dir, "pi-blackhole/id-pending.json", "{}");
    try iog.writeFile(tmp.dir, "pi-blackhole/id-pending.json.lock", "unrelated");
    try iog.writeFile(tmp.dir, "s.jsonl", final_session);
    const opts: corpus_mod.Options = .{ .cwd = "/work", .session_dir = root, .agent_dir = root };
    const corpus = try corpus_mod.build(a, opts, .{});
    try std.testing.expectEqual(@as(usize, 1), corpus.observations.len);
    {
        const writer = try tmp.dir.openFile(iog.get(), "s.jsonl", .{ .mode = .read_write });
        defer writer.close(iog.get());
        try writer.lock(iog.get(), .exclusive);
        try std.testing.expectError(error.SessionBusy, corpus_mod.build(a, opts, .{}));
    }
    try iog.writeFile(tmp.dir, "s.jsonl.lock", "pending");
    try std.testing.expectError(error.SessionBusy, corpus_mod.build(a, opts, .{}));
}

test "P17 loop final corpus scanning propagates allocation failures" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const big = try a.alloc(u8, 128 * 1024);
    defer a.free(big);
    @memset(big, ' ');
    const body = try std.mem.concat(a, u8, &.{ final_session, big });
    defer a.free(body);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "file.jsonl", .data = body });
    const path = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(path);
    try std.testing.checkAllAllocationFailures(a, corpusAllocationCase, .{path});
}

test "P17 loop final corpus distinguishes malformed rows from filesystem failure" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const body = try std.mem.concat(a, u8, &.{ "{broken row\n", final_session, "not JSON\n" });
    defer a.free(body);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "file.jsonl", .data = body });
    const path = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(path);
    const corpus = try corpus_mod.build(arena.allocator(), .{ .cwd = "/work", .session_dir = path }, .{});
    try std.testing.expectEqual(@as(usize, 1), corpus.observations.len);
    const invalid_dir = try std.fs.path.join(a, &.{ path, "file.jsonl" });
    defer a.free(invalid_dir);
    try std.testing.expectError(error.NotDir, corpus_mod.build(arena.allocator(), .{ .cwd = "/work", .session_dir = invalid_dir }, .{}));
}
