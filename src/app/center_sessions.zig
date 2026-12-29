//! Lightweight command-center metadata. Opening the dashboard must not replay
//! every conversation in the store or materialize tool payloads and images.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const center = @import("../modes/tui/command_center.zig");
const presence = @import("center_presence.zig");
const session_snapshot = @import("session_snapshot.zig");
const labels = @import("../modes/tui/files_widget.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

const Item = struct {
    row: center.Row,
    modified: i64,

    fn newest(_: void, a: Item, b: Item) bool {
        if (a.row.current != b.row.current) return a.row.current;
        if (a.modified != b.modified) return a.modified > b.modified;
        return std.mem.order(u8, a.row.sid, b.row.sid) == .gt;
    }
};

fn field(v: Value, name: []const u8) ?Value {
    return if (v == .object) v.object.get(name) else null;
}

fn string(v: Value, name: []const u8) []const u8 {
    const value = field(v, name) orelse return "";
    return if (value == .string) value.string else "";
}

fn preview(a: Allocator, raw: []const u8) ![]const u8 {
    const text = std.mem.trim(u8, raw, " \t\r\n");
    var end = @min(text.len, 512);
    while (end < text.len and end > 0 and (text[end] & 0xc0) == 0x80) end -= 1;
    const safe = try labels.sanitizeTerminalLabel(a, text[0..end]);
    return safe;
}

fn messageText(m: Value) []const u8 {
    const content = field(m, "content") orelse return "";
    if (content == .string) return std.mem.trim(u8, content.string, " \t\r\n");
    if (content == .array) for (content.array.items) |part| {
        if (std.mem.eql(u8, string(part, "type"), "text")) {
            const text = std.mem.trim(u8, string(part, "text"), " \t\r\n");
            if (text.len != 0) return text;
        }
    };
    return "";
}

fn readLines(a: Allocator, scratch: *std.heap.ArenaAllocator, row: *center.Row, bytes: []const u8) !void {
    var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        defer _ = scratch.reset(.retain_capacity);
        const value = std.json.parseFromSliceLeaky(Value, scratch.allocator(), line, .{}) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => continue, // A boundary can bisect a long JSONL entry.
        };
        const kind = string(value, "type");
        if (std.mem.eql(u8, kind, "session")) {
            const cwd = string(value, "cwd");
            // Preserve the entire path for project identity. A header with a
            // control character is not a valid project-switch destination.
            if (cwd.len > 0 and std.mem.indexOfAny(u8, cwd, "\x00\r\n\x1b") == null)
                row.project = try a.dupe(u8, cwd);
        } else if (std.mem.eql(u8, kind, "session_info")) {
            const name = string(value, "name");
            if (name.len != 0) row.title = try preview(a, name);
        } else if (std.mem.eql(u8, kind, "model_change")) {
            row.model = try preview(a, string(value, "modelId"));
        } else if (std.mem.eql(u8, kind, "message")) {
            const msg = field(value, "message") orelse continue;
            const role = string(msg, "role");
            const user = std.mem.eql(u8, role, "user");
            if (!user and !std.mem.eql(u8, role, "assistant")) continue;
            const model = string(msg, "model");
            if (model.len != 0) row.model = try preview(a, model);
            const text = messageText(msg);
            if (text.len == 0) continue;
            row.last_message = try preview(a, text);
            if (user and row.title.len == 0) row.title = row.last_message;
        }
    }
}

fn inspect(a: Allocator, scratch: *std.heap.ArenaAllocator, row: *center.Row, file: std.Io.File, size: u64) !void {
    var buf: [16384]u8 = undefined;
    if (size <= buf.len) {
        const n = try file.readPositionalAll(iog.get(), &buf, 0);
        return readLines(a, scratch, row, buf[0..n]);
    }
    const half = buf.len / 2;
    const head = try file.readPositionalAll(iog.get(), buf[0..half], 0);
    if (std.mem.lastIndexOfScalar(u8, buf[0..head], '\n')) |nl|
        try readLines(a, scratch, row, buf[0..nl]);
    // Include the preceding byte so a newline at tail_start - 1 preserves
    // the first complete entry. Otherwise skip the partial entry as usual.
    const tail = try file.readPositionalAll(iog.get(), buf[0 .. half + 1], size - half - 1);
    if (std.mem.indexOfScalar(u8, buf[0..tail], '\n')) |nl|
        try readLines(a, scratch, row, buf[nl + 1 .. tail]);
}

const pathsEqual = @import("../core/worktree.zig").pathsEqual;

/// What the last `collect` could not read: session files and project folders
/// the store refused (access denied). A file or folder that vanished between
/// the listing and the read is not counted: it is gone. The command center
/// says so once (`takeReport`); a file that is refused still has its row (its
/// id, marked `unreadable`) when its folder is the one on screen.
var skipped_files: std.atomic.Value(usize) = .init(0);
var skipped_dirs: std.atomic.Value(usize) = .init(0);
/// What `takeReport` said last: it speaks again only when the numbers change.
var reported_files: usize = 0;
var reported_dirs: usize = 0;
/// A test refuses this file name, as a store that denies access does.
var test_deny: []const u8 = "";

pub const unreadable_mark = "(unreadable) ";

/// The one line the command center says when the last scan could not read
/// something, or null when there is nothing new to say. The caller frees it.
pub fn takeReport(alloc: Allocator) !?[]u8 {
    const files = skipped_files.load(.acquire);
    const dirs = skipped_dirs.load(.acquire);
    if (files + dirs == 0) {
        // Everything read: a later refusal is news again.
        reported_files = 0;
        reported_dirs = 0;
        return null;
    }
    if (files == reported_files and dirs == reported_dirs) return null;
    reported_files = files;
    reported_dirs = dirs;
    return try std.fmt.allocPrint(alloc, "{d} session file{s} and {d} project folder{s} of the store could not be read (access denied); the sessions in them are not listed.", .{
        files, if (files == 1) "" else "s", dirs, if (dirs == 1) "" else "s",
    });
}

pub const Query = struct {
    dir: ?[]const u8,
    root: ?[]const u8 = null,
    project: []const u8,
    sid: []const u8,
    name: []const u8,
    model: []const u8,
    working: bool,
    all_projects: bool,
    cancel: ?*const std.atomic.Value(bool) = null,

    fn checkCanceled(self: Query) error{Canceled}!void {
        if (self.cancel) |signal| if (signal.load(.acquire)) return error.Canceled;
    }
};

fn readDir(a: Allocator, scratch: *std.heap.ArenaAllocator, path: []const u8, query: Query, items: *std.ArrayList(Item), now: i64, comptime formatAge: anytype) !void {
    var dir = try iog.cwd().openDir(iog.get(), path, .{ .iterate = true });
    defer dir.close(iog.get());
    // Intermediate titles/messages are replaced as later JSONL events are read.
    // Keep only the final preview strings in the reusable dashboard snapshot.
    var details = std.heap.ArenaAllocator.init(scratch.child_allocator);
    defer details.deinit();
    const local = if (query.dir) |d| pathsEqual(path, d) else false;
    var it = dir.iterate();
    while (try it.next(iog.get())) |entry| {
        try query.checkCanceled();
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".jsonl") or entry.name.len <= 6) continue;
        const id = entry.name[0 .. entry.name.len - 6];
        var row: center.Row = .{ .sid = id, .from_store = true, .session_dir = path, .title = "", .project = if (local) query.project else "", .current = local and presence.samePathText(query.sid, id) };
        const opened: anyerror!std.Io.File = if (builtin.is_test and test_deny.len != 0 and std.mem.eql(u8, entry.name, test_deny))
            error.AccessDenied
        else
            session_snapshot.open(dir, entry.name);
        var file = opened catch |err| switch (err) {
            // Never wait for a writer or inspect a provisional preview.
            // collect() adds the active session if its file is busy.
            error.FileNotFound, error.SessionBusy => continue,
            // Refused: counted, and the folder on screen keeps its row.
            error.AccessDenied => {
                _ = skipped_files.fetchAdd(1, .monotonic);
                if (local) {
                    var bad = row;
                    bad.sid = try a.dupe(u8, id);
                    bad.title = try std.fmt.allocPrint(a, unreadable_mark ++ "{s}", .{id});
                    try items.append(a, .{ .row = bad, .modified = 0 });
                }
                continue;
            },
            else => return err,
        };
        defer file.close(iog.get());
        const stat = try file.stat(iog.get());
        defer _ = details.reset(.retain_capacity);
        try inspect(details.allocator(), scratch, &row, file, stat.size);
        if (row.current) {
            if (query.name.len != 0) row.title = query.name;
            row.model = query.model;
            row.project = query.project;
            row.working = query.working;
        } else if (!query.all_projects and !pathsEqual(row.project, query.project)) continue;
        row.sid = try a.dupe(u8, id);
        row.title = if (row.title.len == 0) try preview(a, row.sid) else try a.dupe(u8, row.title);
        row.project = try a.dupe(u8, row.project);
        row.model = try a.dupe(u8, row.model);
        row.last_message = try a.dupe(u8, row.last_message);
        row.updated = try formatAge(a, now, stat.mtime.toMilliseconds());
        try items.append(a, .{ .row = row, .modified = stat.mtime.toMilliseconds() });
    }
}

/// Build the visible list immediately from the last scan. Persisted sessions
/// retain their details; only the active session gets current status.
pub fn snapshotRows(a: Allocator, saved: []const center.Row, current: center.Row) ![]center.Row {
    const rows = try a.alloc(center.Row, saved.len + 1);
    rows[0] = current;
    var count: usize = 1;
    for (saved) |row| {
        if (center.sameSession(row, current.session_dir, current.sid)) {
            rows[0] = row;
            rows[0].current = true;
            rows[0].working = current.working;
            rows[0].model = current.model;
            if (current.title.len != 0) rows[0].title = current.title;
        } else if (row.from_store) {
            rows[count] = row;
            rows[count].current = false;
            rows[count].working = false;
            count += 1;
        }
    }
    if (rows[0].title.len == 0) rows[0].title = "Current session";
    return rows[0..count];
}

test "cached sessions immediately follow the selected identity and hide departed unsaved rows" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const previous = [_]center.Row{
        .{ .sid = "old", .session_dir = "/here", .project = "/here", .title = "Old", .current = true },
        .{ .sid = "new", .session_dir = "/here", .project = "/here", .title = "Saved title", .from_store = true },
        .{ .sid = "new", .session_dir = "/away", .project = "/away", .title = "Other folder", .from_store = true },
    };
    const current: center.Row = .{ .sid = "new", .session_dir = "/here", .project = "/here", .title = "", .current = true, .working = true, .model = "live" };
    const rows = try snapshotRows(arena.allocator(), &previous, current);
    try std.testing.expectEqual(@as(usize, 2), rows.len);
    try std.testing.expect(rows[0].current and rows[0].working);
    try std.testing.expectEqualStrings("Saved title", rows[0].title);
    try std.testing.expectEqualStrings("live", rows[0].model);
    try std.testing.expect(!rows[1].current and !rows[1].working);
    try std.testing.expectEqualStrings("/away", rows[1].session_dir);
}

pub fn collect(a: Allocator, scratch: Allocator, input: Query, comptime formatAge: anytype) ![]center.Row {
    var query = input;
    skipped_files.store(0, .release);
    skipped_dirs.store(0, .release);
    try query.checkCanceled();
    var parser = std.heap.ArenaAllocator.init(scratch);
    defer parser.deinit();
    var items: std.ArrayList(Item) = .empty;
    const now = iog.unixMilli();
    if (input.dir) |path| {
        query.dir = try iog.realpathAlloc(a, iog.cwd(), path);
        try readDir(a, &parser, query.dir.?, query, &items, now, formatAge);
    }
    // Traverse only the verified profile session root. An explicit session
    // directory may sit anywhere and must never turn its parent into a search root.
    if (query.all_projects) if (query.root) |root| {
        var dir = try iog.cwd().openDir(iog.get(), root, .{ .iterate = true });
        defer dir.close(iog.get());
        var it = dir.iterate();
        while (try it.next(iog.get())) |entry| {
            try query.checkCanceled();
            if (entry.kind != .directory) continue;
            const path = iog.realpathAlloc(a, dir, entry.name) catch |err| switch (err) {
                error.FileNotFound => continue,
                error.AccessDenied => {
                    _ = skipped_dirs.fetchAdd(1, .monotonic);
                    continue;
                },
                else => return err,
            };
            if (query.dir) |local| if (pathsEqual(local, path)) continue;
            readDir(a, &parser, path, query, &items, now, formatAge) catch |err| switch (err) {
                error.FileNotFound => continue,
                error.AccessDenied => {
                    _ = skipped_dirs.fetchAdd(1, .monotonic);
                    continue;
                },
                else => return err,
            };
        }
    };
    try query.checkCanceled();
    for (items.items) |item| {
        if (item.row.current) break;
    } else try items.append(a, .{ .row = .{
        .sid = query.sid,
        .session_dir = query.dir orelse "",
        .title = if (query.name.len > 0) query.name else "Current session",
        .current = true,
        .working = query.working,
        .project = query.project,
        .model = query.model,
        .updated = "now",
    }, .modified = now });
    std.mem.sort(Item, items.items, {}, Item.newest);
    const rows = try a.alloc(center.Row, items.items.len);
    for (items.items, rows) |item, *row| row.* = item.row;
    return rows;
}

test "command center scopes duplicate ids by store and project and keeps bounded previews" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "here");
    try iog.makePath(tmp.dir, "there");
    const here = try iog.realpathAlloc(a, tmp.dir, "here");
    const alias = try std.fs.path.join(a, &.{ here, "..", "here" });
    const root = try iog.realpathAlloc(a, tmp.dir, ".");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "here/same.jsonl", .data = "{\"type\":\"session\",\"cwd\":\"/project/one\"}\n" ++
        "{\"type\":\"message\",\"message\":{\"role\":\"user\",\"content\":\"First question\"}}\n" });
    const payload: [20000]u8 = @splat('x');
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "there/same.jsonl", .data = "{\"type\":\"session\",\"cwd\":\"/project/two\"}\n" ++
        "{\"type\":\"custom\",\"data\":\"" ++ payload ++ "\"}\n" ++
        "{\"type\":\"message\",\"message\":{\"role\":\"assistant\",\"model\":\"saved-model\",\"content\":[{\"type\":\"text\",\"text\":\"Recent answer\"}]}}\n" ++
        "{\"type\":\"session_info\",\"name\":\"Elsewhere\"}\n" });
    const Age = struct {
        fn format(_: Allocator, _: i64, _: i64) ![]const u8 {
            return "now";
        }
    };
    var query: Query = .{ .dir = alias, .root = root, .project = "/project/one", .sid = if (@import("builtin").os.tag == .windows) "SAME" else "same", .name = "", .model = "live-model", .working = true, .all_projects = false };
    const local = try collect(a, alloc, query, Age.format);
    try std.testing.expectEqual(@as(usize, 1), local.len);
    try std.testing.expect(local[0].working);
    try std.testing.expectEqualStrings(here, local[0].session_dir);
    try std.testing.expectEqualStrings("First question", local[0].title);
    query.all_projects = true;
    const all = try collect(a, alloc, query, Age.format);
    try std.testing.expectEqual(@as(usize, 2), all.len);
    try std.testing.expect(!all[1].current);
    try std.testing.expectEqualStrings("Elsewhere", all[1].title);
    try std.testing.expectEqualStrings("Recent answer", all[1].last_message);
    try std.testing.expectEqualStrings("saved-model", all[1].model);
    try std.testing.expectEqualStrings("/project/two", all[1].project);
}

test "command center reads a complete message at the tail boundary" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var parser = std.heap.ArenaAllocator.init(alloc);
    defer parser.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const padding: [17000]u8 = @splat('x');
    const head = "{\"type\":\"custom\",\"data\":\"" ++ padding ++ "\"}\n";
    const msg = "{\"type\":\"message\",\"message\":{\"role\":\"assistant\",\"content\":\"At boundary\"}}\n";
    const trailing: [8192 - msg.len - 3]u8 = @splat(' ');
    const tail = msg ++ "{}" ++ trailing ++ "\n";
    const bytes = head ++ tail;
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "test.jsonl", .data = bytes });
    const file = try tmp.dir.openFile(iog.get(), "test.jsonl", .{});
    defer file.close(iog.get());
    var row: center.Row = .{ .title = "", .project = "" };
    try inspect(arena.allocator(), &parser, &row, file, bytes.len);
    try std.testing.expectEqualStrings("At boundary", row.last_message);
}

test "command center finds visible text after empty message parts" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var parser = std.heap.ArenaAllocator.init(alloc);
    defer parser.deinit();
    var row: center.Row = .{ .title = "", .project = "" };
    try readLines(arena.allocator(), &parser, &row,
        \\{"type":"message","message":{"role":"user","content":[{"type":"text","text":"  "},{"type":"image"},{"type":"text","text":"Draft title"}]}}
        \\{"type":"message","message":{"role":"assistant","content":"  "}}
    );
    try std.testing.expectEqualStrings("Draft title", row.title);
    try std.testing.expectEqualStrings("Draft title", row.last_message);
}

test "IO-29 command center skips busy previews and still lists committed neighbors" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const body = "{\"type\":\"session\",\"cwd\":\"/project\"}\n" ++
        "{\"type\":\"message\",\"message\":{\"role\":\"user\",\"content\":\"First question\"}}\n";
    for ([_][]const u8{ "live.jsonl", "saved.jsonl", "pending.jsonl" }) |name| try iog.writeFile(tmp.dir, name, body);
    try iog.writeFile(tmp.dir, "pending.jsonl.lock", "pending");
    const writer = try tmp.dir.openFile(iog.get(), "live.jsonl", .{ .mode = .read_write });
    defer writer.close(iog.get());
    try writer.lock(iog.get(), .exclusive);
    const Age = struct {
        fn format(_: Allocator, _: i64, _: i64) ![]const u8 {
            return "now";
        }
    };
    const query: Query = .{ .dir = try iog.realpathAlloc(a, tmp.dir, "."), .project = "/project", .sid = "live", .name = "", .model = "m", .working = true, .all_projects = false };
    const rows = try collect(a, alloc, query, Age.format);
    try std.testing.expectEqual(@as(usize, 2), rows.len);
    try std.testing.expect(rows[0].current and rows[0].working);
    try std.testing.expectEqualStrings("Current session", rows[0].title);
    try std.testing.expectEqualStrings("saved", rows[1].sid);
}

test "CENTER-ERR a session file the store refuses keeps its row, marked, and is said once" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const body = "{\"type\":\"session\",\"cwd\":\"/project/one\"}\n" ++
        "{\"type\":\"message\",\"message\":{\"role\":\"user\",\"content\":\"First question\"}}\n";
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "a.jsonl", .data = body });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "b.jsonl", .data = body });
    const dir = try iog.realpathAlloc(a, tmp.dir, ".");
    const Age = struct {
        fn format(_: Allocator, _: i64, _: i64) ![]const u8 {
            return "now";
        }
    };
    const query: Query = .{ .dir = dir, .project = "/project/one", .sid = "", .name = "", .model = "m", .working = false, .all_projects = false };
    reported_files = 0;
    reported_dirs = 0;
    test_deny = "b.jsonl";
    defer test_deny = "";
    const rows = try collect(a, alloc, query, Age.format);
    var marked: usize = 0;
    var listed: usize = 0;
    for (rows) |row| {
        if (std.mem.eql(u8, row.sid, "b")) {
            marked += 1;
            try std.testing.expectEqualStrings("(unreadable) b", row.title);
        }
        if (std.mem.eql(u8, row.sid, "a")) listed += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), marked);
    try std.testing.expectEqual(@as(usize, 1), listed);
    const line = (try takeReport(alloc)) orelse return error.TestUnexpectedResult;
    defer alloc.free(line);
    try std.testing.expect(std.mem.startsWith(u8, line, "1 session file and 0 project folders of the store could not be read"));
    // The same count is not said again; a scan that reads everything is quiet.
    try std.testing.expect((try takeReport(alloc)) == null);
    test_deny = "";
    _ = try collect(a, alloc, query, Age.format);
    try std.testing.expect((try takeReport(alloc)) == null);
}
