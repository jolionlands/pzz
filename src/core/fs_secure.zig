//! Secure filesystem helpers: restrictive modes, safe dir creation,
//! openat/O_NOFOLLOW confinement, hardlink rejection, atomic writes.
const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const iog = @import("iog");
const path_guard = @import("tools/path_guard.zig");

pub const dir_mode: std.posix.mode_t = 0o700;
pub const file_mode: std.posix.mode_t = 0o600;

/// Lock a directory to dir_mode. Windows: POSIX mode bits do not exist
/// (Dir.chmod -> fchmod is a compile error there); directory creation is
/// access-controlled by the parent and ACL hardening is a follow-up.
fn chmodDir(d: std.Io.Dir) !void {
    if (builtin.os.tag == .windows) {
        return;
    } else {
        const perms: std.Io.File.Permissions = @fromBackingInt(@intCast(@as(std.posix.mode_t, @intCast(dir_mode))));
        try d.setPermissions(iog.get(), perms);
    }
}

pub fn ensureDirAt(dir: std.Io.Dir, sub_path: []const u8) !void {
    try dir.createDirPath(iog.get(), sub_path);
    var sub = try dir.openDir(iog.get(), sub_path, .{ .iterate = true });
    defer sub.close(iog.get());
    try chmodDir(sub);
}

pub fn ensureDirPath(path: []const u8) !void {
    if (std.fs.path.isAbsolute(path)) {
        // 0.17 Io.Dir.createDirPath handles drive-letter/UNC absolute paths
        // on windows and the POSIX root-relative walk internally.
        try iog.cwd().createDirPath(iog.get(), path);
        var dir = try std.Io.Dir.openDirAbsolute(iog.get(), path, .{ .iterate = true });
        defer dir.close(iog.get());
        try chmodDir(dir);
    } else {
        try iog.cwd().createDirPath(iog.get(), path);
        var dir = try iog.cwd().openDir(iog.get(), path, .{ .iterate = true });
        defer dir.close(iog.get());
        try chmodDir(dir);
    }
}

pub fn createFileAt(dir: std.Io.Dir, sub_path: []const u8, flags: std.Io.Dir.CreateFileOptions) !std.Io.File {
    var secure = flags;
    if (builtin.os.tag != .windows) secure.permissions = @fromBackingInt(@intCast(@as(std.posix.mode_t, @intCast(file_mode))));
    return dir.createFile(iog.get(), sub_path, secure);
}

pub fn createFilePath(path: []const u8, flags: std.Io.Dir.CreateFileOptions) !std.Io.File {
    var secure = flags;
    if (builtin.os.tag != .windows) secure.permissions = @fromBackingInt(@intCast(@as(std.posix.mode_t, @intCast(file_mode))));
    if (std.fs.path.isAbsolute(path)) return iog.createFileAbsolute(path, secure);
    return iog.cwd().createFile(iog.get(), path, secure);
}

// ---------------------------------------------------------------------------
// openat/O_NOFOLLOW confined open + hardlink rejection
// ---------------------------------------------------------------------------

/// Open an existing file confined to `dir` with O_NOFOLLOW and hardlink
/// check.  Rejects symlinks and files with nlink != 1.
pub fn openConfined(dir: std.Io.Dir, name: []const u8, flags: std.Io.Dir.OpenFileOptions) !std.Io.File {
    // Windows: the path_guard secure walk (reparse points, hardlinks, final path).
    // The callers carry no allocator (session and auth files); the walk's few small allocations are freed before return.
    if (builtin.os.tag == .windows) return path_guard.openFileInDir(std.heap.smp_allocator, dir, name, flags);
    try validateLeaf(name);

    var os_flags: posix.O = .{
        .ACCMODE = switch (flags.mode) {
            .read_only => .RDONLY,
            .write_only => .WRONLY,
            .read_write => .RDWR,
        },
        .NOFOLLOW = true,
    };
    if (@hasField(posix.O, "CLOEXEC")) os_flags.CLOEXEC = true;

    const fd = try posix.openat(dir.handle, name, os_flags, 0);
    errdefer _ = posix.system.close(fd);
    try rejectBadFile(fd);
    return .{ .handle = fd, .flags = .{ .nonblocking = false } };
}

/// A read-only confined handle which may outlive an atomic replacement.
/// Windows still pins the parent and checks the opened object on the walk.
pub fn openSnapshot(dir: std.Io.Dir, name: []const u8) !std.Io.File {
    if (builtin.os.tag != .windows) return openConfined(dir, name, .{ .mode = .read_only });
    try validateLeaf(name);
    return @import("tools/path_guard_win.zig").openSnapshotUnder(std.heap.smp_allocator, dir.handle, name);
}

/// Create or open a file confined to `dir` with O_NOFOLLOW, O_CREAT,
/// hardlink check, and secure mode.
pub fn createConfined(dir: std.Io.Dir, name: []const u8, flags: std.Io.Dir.CreateFileOptions) !std.Io.File {
    // Windows: the path_guard secure walk, as for openConfined above.
    if (builtin.os.tag == .windows) return path_guard.createFileInDir(std.heap.smp_allocator, dir, name, flags);
    try validateLeaf(name);

    var os_flags: posix.O = .{
        .ACCMODE = if (flags.read) .RDWR else .WRONLY,
        .CREAT = true,
        .EXCL = flags.exclusive,
        .NOFOLLOW = true,
    };
    if (@hasField(posix.O, "CLOEXEC")) os_flags.CLOEXEC = true;

    const fd = try posix.openat(dir.handle, name, os_flags, file_mode);
    errdefer _ = posix.system.close(fd);
    // Skip hardlink check for newly created exclusive files (nlink is 1
    // by definition and fstat is redundant).
    if (!flags.exclusive) try rejectBadFile(fd);

    var file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    if (flags.truncate) try file.setLength(iog.get(), 0);
    return file;
}

/// Validate that `name` is a plain leaf (no path separators, not empty,
/// not "." or "..").
fn validateLeaf(name: []const u8) !void {
    if (name.len == 0) return error.AccessDenied;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return error.AccessDenied;
    for (name) |c| {
        if (c == '/' or c == '\\' or c == 0) return error.AccessDenied;
    }
}

test "session depth: macOS confined session files retain kind and hardlink checks" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "s.jsonl", .data = "session" });
    const file = try openConfined(tmp.dir, "s.jsonl", .{});
    file.close(iog.get());
    try tmp.dir.createDir(iog.get(), "directory", .default_dir);
    try std.testing.expectError(error.AccessDenied, openConfined(tmp.dir, "directory", .{}));
    try std.testing.expectEqual(.SUCCESS, posix.errno(std.c.linkat(tmp.dir.handle, "s.jsonl", tmp.dir.handle, "alias.jsonl", 0)));
    try std.testing.expectError(error.AccessDenied, openConfined(tmp.dir, "s.jsonl", .{}));
    try std.testing.expectError(error.AccessDenied, openConfined(tmp.dir, "alias.jsonl", .{}));
}

/// Reject non-regular files and hardlinks (nlink > 1).
fn rejectBadFile(fd: posix.fd_t) !void {
    if (builtin.os.tag == .macos) {
        var st: std.c.Stat = undefined;
        if (posix.errno(std.c.fstat(fd, &st)) != .SUCCESS) return error.AccessDenied;
        if ((st.mode & 0o170000) != 0o100000 or st.nlink != 1) return error.AccessDenied;
        return;
    }
    // 0.17: posix.fstat is gone (std.c.fstat resolves to void on linux);
    // use the libc statx syscall wrapper with AT_EMPTY_PATH instead.
    var st: std.os.linux.Statx = undefined;
    @memset(std.mem.asBytes(&st), 0);
    const rc = std.c.statx(@intCast(fd), "", 0x1000, std.os.linux.STATX.BASIC_STATS, &st);
    if (posix.errno(rc) != .SUCCESS) return error.AccessDenied;
    const mode: u32 = st.mode;
    if ((mode & 0o170000) != 0o100000) return error.AccessDenied; // S_IFREG
    if (st.nlink != 1) return error.AccessDenied;
}

// ---------------------------------------------------------------------------
// Atomic write: temp + fsync + rename
// ---------------------------------------------------------------------------

/// A publication may be cancelled after the file is synced.
pub const BeforeReplace = struct {
    context: *const anyopaque,
    check: *const fn (*const anyopaque) anyerror!void,
};

pub fn atomicWriteAt(dir: std.Io.Dir, name: []const u8, data: []const u8) !void {
    try atomicWriteAtGuarded(dir, name, data, null);
}

pub fn atomicCreateAt(dir: std.Io.Dir, name: []const u8, data: []const u8) !void {
    try publish(dir, name, data, writeBytes, .create, null);
}

pub fn atomicWriteAtGuarded(dir: std.Io.Dir, name: []const u8, data: []const u8, guard: ?BeforeReplace) !void {
    try publish(dir, name, data, writeBytes, .replace, guard);
}

fn writeBytes(data: []const u8, file: std.Io.File) anyerror!void {
    try file.writeStreamingAll(iog.get(), data);
}

/// Streaming atomic write via callback, for large data.
pub fn atomicWriteAtFn(
    dir: std.Io.Dir,
    name: []const u8,
    ctx: anytype,
    writeFn: fn (@TypeOf(ctx), std.Io.File) anyerror!void,
) !void {
    try publish(dir, name, ctx, writeFn, .replace, null);
}

/// Each writer owns only the file it created exclusively. A predictable
/// sibling such as .report.tmp may belong to the user or another writer.
fn publish(
    dir: std.Io.Dir,
    name: []const u8,
    ctx: anytype,
    writeFn: fn (@TypeOf(ctx), std.Io.File) anyerror!void,
    mode: enum { create, replace },
    guard: ?BeforeReplace,
) !void {
    try validateLeaf(name);
    var nonce: [16]u8 = undefined;
    iog.randomBytes(&nonce);
    const hex = std.fmt.bytesToHex(nonce, .lower);
    var buf: [40]u8 = undefined;
    const tmp = try std.fmt.bufPrint(&buf, ".pz-{s}.tmp", .{&hex});
    if (std.ascii.eqlIgnoreCase(name, tmp)) return error.PathAlreadyExists;
    var file = try createConfined(dir, tmp, .{ .exclusive = true });
    var open = true;
    errdefer {
        if (open) file.close(iog.get());
        dir.deleteFile(iog.get(), tmp) catch {}; // Preserve the write, guard or rename error.
    }
    try writeFn(ctx, file);
    try file.sync(iog.get());
    file.close(iog.get());
    open = false;
    if (guard) |g| try g.check(g.context);
    switch (mode) {
        .create => try dir.renamePreserve(tmp, dir, name, iog.get()),
        .replace => try dir.rename(tmp, dir, name, iog.get()),
    }
}

// ---------------------------------------------------------------------------
// Agent artifact orphan cleanup
// ---------------------------------------------------------------------------

/// Remove orphan agent artifact files (matching `agent-*.stdout`) from `dir`.
/// Best-effort: individual delete failures are ignored since we cannot
/// propagate per-file errors during cleanup.
///
/// The directory must have been opened with iteration rights. On Windows a
/// directory opened without them makes `iterate` fail, and the cleanup then
/// does nothing at all, so the caller has to ask for them.
pub fn cleanupAgentArtifacts(dir: std.Io.Dir) void {
    var it = dir.iterate();
    while (it.next(iog.get()) catch null) |ent| { // cleanup: iteration failure ends scan
        if (ent.kind != .file) continue;
        if (!std.mem.startsWith(u8, ent.name, "agent-")) continue;
        if (!std.mem.endsWith(u8, ent.name, ".stdout")) continue;
        dir.deleteFile(iog.get(), ent.name) catch {}; // cleanup: propagation impossible
    }
}

// ============================================================================
// Tests
// ============================================================================

test "cleanupAgentArtifacts removes orphans" {
    // The dir needs iteration rights: without them the cleanup is a no-op.
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    // Create some artifact files and a non-artifact.
    var f1 = try tmp.dir.createFile(iog.get(), "agent-123.stdout", .{});
    f1.close(iog.get());
    var f2 = try tmp.dir.createFile(iog.get(), "agent-456.stdout", .{});
    f2.close(iog.get());
    var f3 = try tmp.dir.createFile(iog.get(), "other.txt", .{});
    f3.close(iog.get());

    cleanupAgentArtifacts(tmp.dir);

    // Artifacts deleted, other file preserved.
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(iog.get(), "agent-123.stdout", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(iog.get(), "agent-456.stdout", .{}));
    _ = try tmp.dir.statFile(iog.get(), "other.txt", .{});
}

test "ensureDirAt locks directory mode to 0700" {
    if (builtin.os.tag == .windows) return;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try ensureDirAt(tmp.dir, "state");
    const st = try tmp.dir.statFile(iog.get(), "state", .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, dir_mode), @as(std.posix.mode_t, @intCast(@backingInt(st.permissions))) & 0o777);
}

test "ensureDirPath creates nested absolute directories" {
    if (builtin.os.tag == .windows) return;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(root);
    const path = try std.fs.path.join(std.testing.allocator, &.{ root, "a", "b", "c" });
    defer std.testing.allocator.free(path);

    try ensureDirPath(path);
    var dir = try std.Io.Dir.openDirAbsolute(iog.get(), path, .{ .iterate = true });
    defer dir.close(iog.get());
    const st = try dir.stat(iog.get());
    try std.testing.expectEqual(@as(std.posix.mode_t, dir_mode), @as(std.posix.mode_t, @intCast(@backingInt(st.permissions))) & 0o777);
}

test "createFileAt locks file mode to 0600" {
    if (builtin.os.tag == .windows) return;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var file = try createFileAt(tmp.dir, "state.json", .{ .truncate = true });
    file.close(iog.get());

    const st = try tmp.dir.statFile(iog.get(), "state.json", .{});
    try std.testing.expectEqual(@as(u32, file_mode), @as(u32, @intCast(@backingInt(st.permissions))) & 0o777);
}

test "openConfined rejects symlinks" {
    const symlink = @import("testutil/symlink.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var f = try tmp.dir.createFile(iog.get(), "real.txt", .{});
    f.close(iog.get());
    // Creating a symlink needs SeCreateSymbolicLinkPrivilege or Developer Mode on Windows.
    try symlink.createFile(tmp.dir, "real.txt", "link.txt");

    try std.testing.expectError(error.SymLinkLoop, openConfined(tmp.dir, "link.txt", .{}));
    try std.testing.expectError(error.SymLinkLoop, openSnapshot(tmp.dir, "link.txt"));
}

test "openConfined rejects path traversal" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try std.testing.expectError(error.AccessDenied, openConfined(tmp.dir, "..", .{}));
    try std.testing.expectError(error.AccessDenied, openConfined(tmp.dir, "a/b", .{}));
    try std.testing.expectError(error.AccessDenied, openConfined(tmp.dir, "", .{}));
    try std.testing.expectError(error.AccessDenied, openSnapshot(tmp.dir, ".."));
    try std.testing.expectError(error.AccessDenied, openSnapshot(tmp.dir, "a/b"));
    try std.testing.expectError(error.AccessDenied, openSnapshot(tmp.dir, ""));
}

test "createConfined rejects symlinks" {
    const symlink = @import("testutil/symlink.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try symlink.createFile(tmp.dir, "target.txt", "link.txt");
    try std.testing.expectError(error.SymLinkLoop, createConfined(tmp.dir, "link.txt", .{}));
}

test "openConfined rejects hardlinks" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var f = try tmp.dir.createFile(iog.get(), "orig.txt", .{});
    try f.writeStreamingAll(iog.get(), "data");
    f.close(iog.get());

    if (builtin.os.tag == .windows) {
        const pgw = @import("tools/path_guard_win.zig");
        try pgw.makeHardLink(std.testing.allocator, tmp.dir, "orig.txt", "hard.txt");
    } else {
        try std.testing.expectEqual(.SUCCESS, posix.errno(std.c.linkat(tmp.dir.handle, "orig.txt", tmp.dir.handle, "hard.txt", 0)));
    }
    try std.testing.expectError(error.AccessDenied, openConfined(tmp.dir, "hard.txt", .{}));
    try std.testing.expectError(error.AccessDenied, openConfined(tmp.dir, "orig.txt", .{}));
    try std.testing.expectError(error.AccessDenied, openSnapshot(tmp.dir, "hard.txt"));
    try std.testing.expectError(error.AccessDenied, openSnapshot(tmp.dir, "orig.txt"));
}

test "atomicWriteAt creates file atomically" {
    if (builtin.os.tag == .windows) return;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try atomicWriteAt(tmp.dir, "out.json", "{\"ok\":true}\n");

    const content = try tmp.dir.readFileAlloc(std.testing.io, "out.json", std.testing.allocator, .limited(4096));
    defer std.testing.allocator.free(content);
    try std.testing.expectEqualStrings("{\"ok\":true}\n", content);

    const st = try tmp.dir.statFile(iog.get(), "out.json", .{});
    try std.testing.expectEqual(@as(u32, file_mode), @as(u32, @intCast(@backingInt(st.permissions))) & 0o777);
}

test "atomicWriteAt overwrites existing file" {
    if (builtin.os.tag == .windows) return;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try atomicWriteAt(tmp.dir, "f.txt", "old");
    try atomicWriteAt(tmp.dir, "f.txt", "new");

    const content = try tmp.dir.readFileAlloc(std.testing.io, "f.txt", std.testing.allocator, .limited(4096));
    defer std.testing.allocator.free(content);
    try std.testing.expectEqualStrings("new", content);
}

test "session-undo: atomic rename failure preserves destination without closing a reused handle" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "blocked");
    const sentinel = try tmp.dir.createFile(iog.get(), "blocked/keep", .{});
    try sentinel.writeStreamingAll(iog.get(), "keep");
    sentinel.close(iog.get());
    const Write = struct {
        fn write(_: void, file: std.Io.File) !void {
            try file.writeStreamingAll(iog.get(), "replacement");
        }
    };
    if (atomicWriteAt(tmp.dir, "blocked", "replacement")) |_| {
        return error.ExpectedRenameFailure;
    } else |_| {}
    if (atomicWriteAtFn(tmp.dir, "blocked", {}, Write.write)) |_| {
        return error.ExpectedRenameFailure;
    } else |_| {}
    var it = tmp.dir.iterate();
    const entry = (try it.next(iog.get())) orelse return error.MissingDestination;
    try std.testing.expectEqualStrings("blocked", entry.name);
    try std.testing.expect((try it.next(iog.get())) == null);
    const file = try tmp.dir.openFile(iog.get(), "blocked/keep", .{});
    defer file.close(iog.get());
    const contents = try iog.readFileAllocHandle(std.testing.allocator, file, 64);
    defer std.testing.allocator.free(contents);
    try std.testing.expectEqualStrings("keep", contents);
}

test "atomicWriteAt rejects path traversal" {
    if (builtin.os.tag == .windows) return;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try std.testing.expectError(error.AccessDenied, atomicWriteAt(tmp.dir, "../escape", "x"));
    try std.testing.expectError(error.AccessDenied, atomicWriteAt(tmp.dir, "a/b", "x"));
}

test "atomicWriteAtFn streams large data" {
    if (builtin.os.tag == .windows) return;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const Ctx = struct {
        fn write(_: *const @This(), file: std.Io.File) !void {
            try file.writeStreamingAll(iog.get(), "chunk1");
            try file.writeStreamingAll(iog.get(), "chunk2");
        }
    };
    const ctx = Ctx{};
    try atomicWriteAtFn(tmp.dir, "streamed.txt", &ctx, Ctx.write);

    const content = try tmp.dir.readFileAlloc(std.testing.io, "streamed.txt", std.testing.allocator, .limited(4096));
    defer std.testing.allocator.free(content);
    try std.testing.expectEqualStrings("chunk1chunk2", content);
}

test "createConfined enforces 0600 mode" {
    if (builtin.os.tag == .windows) return;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var f = try createConfined(tmp.dir, "sec.txt", .{});
    f.close(iog.get());

    const st = try tmp.dir.statFile(iog.get(), "sec.txt", .{});
    try std.testing.expectEqual(@as(u32, file_mode), @as(u32, @intCast(@backingInt(st.permissions))) & 0o777);
}

test "PZZ session writes preserve neighbors and nested publishers own separate files" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const a = std.testing.allocator;
    const dir = tmp.dir;
    try iog.writeFile(dir, ".copy.tmp", "neighbor");
    try iog.writeFile(dir, ".source.jsonl.tmp", "other");
    const Nested = struct {
        fn publish(ctx: *const anyopaque) !void {
            const dest: *const std.Io.Dir = @ptrCast(@alignCast(ctx));
            try atomicWriteAt(dest.*, "copy", "inner");
            const committed = try dest.readFileAlloc(iog.get(), "copy", std.testing.allocator, .limited(64));
            defer std.testing.allocator.free(committed);
            try std.testing.expectEqualStrings("inner", committed);
        }
        fn fail(_: void, file: std.Io.File) !void {
            try file.writeStreamingAll(iog.get(), "partial");
            return error.StopWriting;
        }
        fn cancel(_: *const anyopaque) !void {
            return error.Cancelled;
        }
    };
    try atomicWriteAtGuarded(dir, "copy", "outer", .{ .context = &dir, .check = Nested.publish });
    try std.testing.expectError(error.StopWriting, atomicWriteAtFn(dir, "copy", {}, Nested.fail));
    try std.testing.expectError(error.Cancelled, atomicWriteAtGuarded(dir, "copy", "cancelled", .{ .context = &dir, .check = Nested.cancel }));
    const document = @import("session/document.zig");
    try document.createEmpty(a, dir, "source");
    try std.testing.expectError(error.PathAlreadyExists, document.createEmpty(a, dir, "source"));
    for ([_][]const u8{ "copy", ".copy.tmp", ".source.jsonl.tmp" }, [_][]const u8{ "outer", "neighbor", "other" }) |name, expected| {
        const got = try dir.readFileAlloc(iog.get(), name, a, .limited(64));
        defer a.free(got);
        try std.testing.expectEqualStrings(expected, got);
    }
    var it = dir.iterate();
    var count: usize = 0;
    while (try it.next(iog.get())) |_| count += 1;
    try std.testing.expectEqual(@as(usize, 4), count);
}
