//! Session file lifecycle: create, close, orphan cleanup.
const std = @import("std");
const iog = @import("iog");
const builtin = @import("builtin");
const fs_secure = @import("../fs_secure.zig");
const sid_path = @import("path.zig");

/// Wraps a session file path with lifecycle tracking.
/// If `close()` is never called, `deinit()` logs a warning and deletes the orphan.
pub const File = struct {
    alloc: std.mem.Allocator,
    dir: std.Io.Dir,
    path: []const u8,
    closed: bool = false,

    pub fn init(alloc: std.mem.Allocator, dir: std.Io.Dir, path: []const u8) !File {
        const owned = try alloc.dupe(u8, path);
        errdefer alloc.free(owned);

        // Confined create: O_NOFOLLOW + hardlink check for .pz state.
        var f = try fs_secure.createConfined(dir, owned, .{ .truncate = false });
        errdefer dir.deleteFile(iog.get(), owned) catch {}; // cleanup: propagation impossible
        f.close(iog.get());

        return .{
            .alloc = alloc,
            .dir = dir,
            .path = owned,
        };
    }

    pub fn close(self: *File) void {
        self.closed = true;
    }

    pub fn deinit(self: *File) void {
        if (!self.closed) {
            self.dir.deleteFile(iog.get(), self.path) catch {}; // cleanup: propagation impossible
        }
        self.alloc.free(self.path);
        self.* = undefined;
    }
};

pub fn createSessionFile(
    alloc: std.mem.Allocator,
    dir: std.Io.Dir,
    sid: []const u8,
    ext: []const u8,
) !File {
    const path = try sid_path.sidExtAlloc(alloc, sid, ext);
    defer alloc.free(path);
    return File.init(alloc, dir, path);
}

/// Validate an exact session destination. New files are withheld until the
/// canonical writer has assistant output; never publish an empty JSONL file.
pub fn ensureSessionFile(dir_path: []const u8, sid: []const u8) !void {
    try sid_path.validateSid(sid);

    var dir = try iog.cwd().openDir(iog.get(), dir_path, .{ .iterate = true });
    defer dir.close(iog.get());

    // The file of a session is named the way pi names it:
    // `<timestamp>_<session-id>.jsonl`.
    if (try sid_path.dirHoldsSession(dir, sid)) return;
}

/// Whether the directory holds the file of the session a `--session-id` names.
pub fn sessionFileExists(dir_path: []const u8, sid: []const u8) !bool {
    try sid_path.validateSid(sid);
    var dir = try iog.cwd().openDir(iog.get(), dir_path, .{ .iterate = true });
    defer dir.close(iog.get());
    return sid_path.dirHoldsSession(dir, sid);
}

/// Delete any orphaned `.compact.tmp` files left by interrupted compactions.
///
/// The directory has to be opened with iteration rights: on Windows a handle
/// without them cannot be walked, and the walk would find nothing.
pub fn cleanOrphanTmpFiles(dir: std.Io.Dir) void {
    var iter = dir.iterate();
    while (iter.next(iog.get()) catch null) |entry| {
        if (entry.kind != .file) continue;
        if (std.mem.endsWith(u8, entry.name, ".compact.tmp")) {
            dir.deleteFile(iog.get(), entry.name) catch {}; // cleanup: propagation impossible
        }
    }
}

test "deinit without close deletes the file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var sf = try File.init(std.testing.allocator, tmp.dir, "test-sess.jsonl");
    // Do NOT call close — simulate abnormal exit.
    sf.deinit();

    // File should be gone.
    try std.testing.expectError(
        error.FileNotFound,
        tmp.dir.statFile(iog.get(), "test-sess.jsonl", .{}),
    );
}

test "close then deinit preserves the file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var sf = try File.init(std.testing.allocator, tmp.dir, "test-sess.jsonl");
    sf.close();
    sf.deinit();

    // File should still exist.
    const stat = try tmp.dir.statFile(iog.get(), "test-sess.jsonl", .{});
    try std.testing.expect(stat.size == 0);
}

test "session file uses 0600 mode" {
    if (builtin.os.tag == .windows) return;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var sf = try File.init(std.testing.allocator, tmp.dir, "test-sess.jsonl");
    sf.close();
    sf.deinit();

    const stat = try tmp.dir.statFile(iog.get(), "test-sess.jsonl", .{});
    try std.testing.expectEqual(@as(u32, @intCast(fs_secure.file_mode)), @import("../testutil/mode_bits.zig").of(stat) & 0o777);
}

test "cleanOrphanTmpFiles removes compact.tmp files" {
    // The handle has to carry the iteration rights: the cleanup walks the
    // directory, and on Windows a handle without them cannot be walked.
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    // Create orphan tmp files and a normal session file.
    {
        var f = try tmp.dir.createFile(iog.get(), "s1.jsonl.compact.tmp", .{});
        f.close(iog.get());
    }
    {
        var f = try tmp.dir.createFile(iog.get(), "s2.jsonl.compact.tmp", .{});
        f.close(iog.get());
    }
    {
        var f = try tmp.dir.createFile(iog.get(), "s1.jsonl", .{});
        f.close(iog.get());
    }

    cleanOrphanTmpFiles(tmp.dir);

    // Tmp files should be gone.
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(iog.get(), "s1.jsonl.compact.tmp", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(iog.get(), "s2.jsonl.compact.tmp", .{}));

    // Normal file should survive.
    _ = try tmp.dir.statFile(iog.get(), "s1.jsonl", .{});
}

test "createSessionFile uses session id plus extension" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var sf = try createSessionFile(std.testing.allocator, tmp.dir, "s1", ".jsonl.compact.tmp");
    defer sf.deinit();

    try std.testing.expectEqualStrings("s1.jsonl.compact.tmp", sf.path);
}

test "C06 sessionFileExists tells a named session from a missing one" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    try std.testing.expect(!try sessionFileExists(root, "abc"));
    try iog.writeFile(tmp.dir, "abc.jsonl", "{}\n");
    try std.testing.expect(try sessionFileExists(root, "abc"));
}
