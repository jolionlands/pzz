//! TOCTOU-safe path resolution and directory traversal guard.
const builtin = @import("builtin");
const std = @import("std");
const iog = @import("iog");
const posix = std.posix;

const native_os = builtin.os.tag;

/// Windows secure open (reparse-point and final-path checks). Not used on POSIX.
const win = if (native_os == .windows) @import("path_guard_win.zig") else struct {};

pub const RaceHook = struct {
    vt: *const Vt,

    pub const Vt = struct {
        after_open: *const fn (self: *RaceHook, dir: std.Io.Dir, path: []const u8) anyerror!void,
    };

    pub fn call(self: *RaceHook, dir: std.Io.Dir, path: []const u8) !void {
        return self.vt.after_open(self, dir, path);
    }

    pub fn Bind(comptime T: type, comptime after_open_fn: fn (*T, std.Io.Dir, []const u8) anyerror!void) type {
        return struct {
            pub const vt = Vt{
                .after_open = afterOpenFn,
            };
            fn afterOpenFn(rh: *RaceHook, dir: std.Io.Dir, path: []const u8) anyerror!void {
                const self_ptr: *T = @fieldParentPtr("race_hook", rh);
                return after_open_fn(self_ptr, dir, path);
            }
        };
    }
};

var race_mu: std.Io.Mutex = .init;
var race_hook: ?*RaceHook = null;

pub const CwdGuard = struct {
    prev: std.Io.Dir,

    var mu: std.Io.Mutex = .init;

    pub fn enter(dir: std.Io.Dir) !CwdGuard {
        // Cancelable, and the cancellation is the caller's to see: the lock is held for as long
        // as its owner works in the directory, and nothing has been changed yet. Going on
        // without it would change the working directory under the owner.
        try mu.lock(iog.get());
        errdefer mu.unlock(iog.get());

        var prev = try iog.cwd().openDir(iog.get(), ".", .{});
        errdefer prev.close(iog.get());

        try std.process.setCurrentDir(iog.get(), dir);
        return .{ .prev = prev };
    }

    pub fn deinit(self: *CwdGuard) void {
        std.process.setCurrentDir(iog.get(), self.prev) catch |err| {
            std.log.warn("CwdGuard: failed to restore cwd: {}", .{err});
        };
        self.prev.close(iog.get());
        mu.unlock(iog.get());
        self.* = undefined;
    }
};

pub const RaceGuard = struct {
    pub fn deinit(self: *RaceGuard) void {
        race_hook = null;
        race_mu.unlock(iog.get());
        self.* = undefined;
    }
};

pub fn installRaceHook(hook: *RaceHook) RaceGuard {
    race_mu.lockUncancelable(iog.get());
    race_hook = hook;
    return .{};
}

/// Shared deterministic race injection for guarded POSIX opens and Windows
/// publication boundaries. Hooks are installed only by serialized tests.
pub fn afterOpen(dir: std.Io.Dir, path: []const u8) !void {
    if (race_hook) |hook| try hook.call(dir, path);
}

pub fn openDir(alloc: std.mem.Allocator, path: []const u8, opts: std.Io.Dir.OpenOptions) !std.Io.Dir {
    const rel = try relPath(path);
    if (native_os == .windows) {
        const root = try openRootDir();
        defer root.close(iog.get());
        return win.openDirUnder(alloc, root.handle, if (rel.len == 0) "." else rel, opts);
    }
    if (rel.len == 0) return iog.cwd().openDir(iog.get(), ".", opts);

    var parent = try openParentDir(rel);
    errdefer parent.dir.close(iog.get());

    // "." leaves no leaf: the directory itself is the answer.
    const leaf = parent.leaf orelse return parent.dir;
    const dir = parent.dir.openDir(iog.get(), leaf, noFollowDirOpts(opts)) catch |err|
        return mapParentDirErr(parent.dir, leaf, err);
    parent.dir.close(iog.get());
    return dir;
}

/// The directory counterpart of `openFileMode`'s `cwd_wall`: with `cwd_wall` true this is `openDir`
/// (native behavior, paths outside the working directory are refused). With it false (Pi profile, owner
/// ruling T3) an absolute path may lie anywhere, but every other guard of the checked walk stays:
/// device-namespace and DOS-device rejection, per-component validation, links resolved and inspected
/// explicitly (loop limit, stable identity), and the final object must be a directory.
pub fn openDirMode(alloc: std.mem.Allocator, path: []const u8, opts: std.Io.Dir.OpenOptions, cwd_wall: bool) !std.Io.Dir {
    if (cwd_wall) return openDir(alloc, path, opts);
    if (native_os == .windows) return win.openDirPath(alloc, path, opts, false);
    if (!std.fs.path.isAbsolute(path)) return openDir(alloc, path, opts);
    const dir = try openPosixPath(alloc, path, .{ .directory = true, .iterate = opts.iterate });
    return .{ .handle = dir.handle };
}

pub fn openFile(alloc: std.mem.Allocator, path: []const u8, flags: std.Io.Dir.OpenFileOptions) !std.Io.File {
    return openFileMode(alloc, path, flags, true);
}

/// One trusted flag removes only cwd confinement; checked walks retain the device/link floor.
pub fn openFileMode(alloc: std.mem.Allocator, path: []const u8, flags: std.Io.Dir.OpenFileOptions, cwd_wall: bool) !std.Io.File {
    if (!cwd_wall) {
        if (native_os == .windows) return win.openFilePath(alloc, path, flags, cwd_wall);
        return openPosixPath(alloc, path, .{ .open = flags, .mutation = flags.mode != .read_only });
    }
    const rel = try relPath(path);
    if (rel.len == 0) return error.FileNotFound;

    if (native_os == .windows) {
        const root = try openRootDir();
        defer root.close(iog.get());
        return win.openFileUnder(alloc, root.handle, rel, flags);
    }

    var parent = try openParentDir(rel);
    defer parent.dir.close(iog.get());

    const leaf = parent.leaf orelse return error.FileNotFound;
    return openFileAt(parent.dir.handle, leaf, flags);
}

/// File tools retain Windows ancestor/link pins until publication finishes.
/// POSIX keeps its existing checked-descriptor semantics.
pub const FileOp = if (native_os == .windows) win.FileOp else struct {
    file: std.Io.File,

    pub fn deinit(self: *@This()) void {
        self.file.close(iog.get());
        self.* = undefined;
    }

    /// POSIX createFileAt validates the descriptor and pathname before setLength(0);
    /// this wrapper currently has no additional publication gate.
    pub fn beforeWrite(_: *@This()) !void {}
};

pub fn openFileOpMode(alloc: std.mem.Allocator, path: []const u8, flags: std.Io.Dir.OpenFileOptions, cancel: ?*@import("../tools.zig").CancelSrc, cwd_wall: bool) !FileOp {
    if (cancel) |c| if (c.isCanceled()) return error.Cancelled;
    if (native_os != .windows) {
        const file = if (!cwd_wall)
            try openPosixPath(alloc, path, .{ .open = flags, .mutation = flags.mode != .read_only, .cancel = cancel })
        else
            try openFileMode(alloc, path, flags, cwd_wall);
        errdefer file.close(iog.get());
        if (cancel) |c| if (c.isCanceled()) return error.Cancelled;
        return .{ .file = file };
    }
    if (!cwd_wall) return win.openFileOpPath(alloc, path, flags, cancel, cwd_wall);
    const rel = try relPath(path);
    if (rel.len == 0) return error.FileNotFound;
    const root = try openRootDir();
    defer root.close(iog.get());
    return win.openFileOpUnder(alloc, root.handle, rel, flags, cancel);
}

pub fn createFileOpParentsMode(alloc: std.mem.Allocator, path: []const u8, flags: std.Io.Dir.CreateFileOptions, cancel: ?*@import("../tools.zig").CancelSrc, cwd_wall: bool) !FileOp {
    if (native_os != .windows) return .{ .file = try createFileParentsMode(alloc, path, flags, cancel, cwd_wall) };
    if (!cwd_wall) return win.createFileOpPathParents(alloc, path, flags, cancel, cwd_wall);
    const rel = try relPath(path);
    if (rel.len == 0) return error.FileNotFound;
    const root = try win.pinCwd();
    defer root.close(iog.get());
    return win.createFileOpUnderParents(alloc, root.handle, rel, flags, cancel);
}

pub fn openFileInDir(alloc: std.mem.Allocator, dir: std.Io.Dir, name: []const u8, flags: std.Io.Dir.OpenFileOptions) !std.Io.File {
    const leaf = try leafName(name);
    if (native_os == .windows) return win.openFileUnder(alloc, dir.handle, leaf, flags);
    return openFileAt(dir.handle, leaf, flags);
}

pub fn createFileInDir(alloc: std.mem.Allocator, dir: std.Io.Dir, name: []const u8, flags: std.Io.Dir.CreateFileOptions) !std.Io.File {
    const leaf = try leafName(name);
    if (native_os == .windows) return win.createFileUnder(alloc, dir.handle, leaf, flags);
    return createFileAt(dir.handle, leaf, flags);
}

pub fn createFile(alloc: std.mem.Allocator, path: []const u8, flags: std.Io.Dir.CreateFileOptions) !std.Io.File {
    const rel = try relPath(path);
    if (rel.len == 0) return error.FileNotFound;

    if (native_os == .windows) {
        const root = try openRootDir();
        defer root.close(iog.get());
        return win.createFileUnder(alloc, root.handle, rel, flags);
    }

    var parent = try openParentDir(rel);
    defer parent.dir.close(iog.get());

    const leaf = parent.leaf orelse return error.FileNotFound;
    return createFileAt(parent.dir.handle, leaf, flags);
}

/// Creates missing parents without following links. Windows retains every ancestor
/// handle until the checked leaf is open; no absolute-path mkdir precedes pinning.
pub fn createFileParents(alloc: std.mem.Allocator, path: []const u8, flags: std.Io.Dir.CreateFileOptions, cancel: ?*@import("../tools.zig").CancelSrc) !std.Io.File {
    return createFileParentsMode(alloc, path, flags, cancel, true);
}

pub fn createFileParentsMode(alloc: std.mem.Allocator, path: []const u8, flags: std.Io.Dir.CreateFileOptions, cancel: ?*@import("../tools.zig").CancelSrc, cwd_wall: bool) !std.Io.File {
    if (cancel) |c| if (c.isCanceled()) return error.Cancelled;
    if (!cwd_wall) {
        if (native_os == .windows) return win.createFilePathParents(alloc, path, flags, cancel, cwd_wall);
        return openPosixPath(alloc, path, .{ .create = flags, .mutation = true, .make_parents = true, .cancel = cancel });
    }
    const rel = try relPath(path);
    if (rel.len == 0) return error.FileNotFound;
    if (native_os == .windows) {
        const root = try win.pinCwd();
        defer root.close(iog.get());
        return win.createFileUnderParents(alloc, root.handle, rel, flags, cancel);
    }
    // Validate the complete spelling before the first filesystem mutation.
    var check = std.fs.path.componentIterator(rel);
    while (check.next()) |part| if (isDotDot(part.name)) return error.AccessDenied;
    var dir = try openRootDir();
    defer dir.close(iog.get());
    var parts = std.fs.path.componentIterator(rel);
    var leaf: ?[]const u8 = null;
    while (parts.next()) |part| {
        if (cancel) |c| if (c.isCanceled()) return error.Cancelled;
        if (isDot(part.name)) continue;
        if (leaf) |name| {
            const next = dir.openDir(iog.get(), name, .{ .access_sub_paths = true, .follow_symlinks = false }) catch |e| blk: {
                if (e != error.FileNotFound) return mapParentDirErr(dir, name, e);
                dir.createDir(iog.get(), name, .default_dir) catch |mkdir_err| switch (mkdir_err) {
                    error.PathAlreadyExists => {},
                    else => return mkdir_err,
                };
                break :blk try dir.openDir(iog.get(), name, .{ .access_sub_paths = true, .follow_symlinks = false });
            };
            dir.close(iog.get());
            dir = next;
        }
        leaf = part.name;
    }
    if (cancel) |c| if (c.isCanceled()) return error.Cancelled;
    return createFileAtCancelable(dir.handle, leaf orelse return error.FileNotFound, flags, cancel);
}

// Pi removes confinement, not descriptor validation. Resolve links explicitly so
// every link's target device is checked before a mutating leaf can be opened.
// Recursive frames retain source directories and link bytes until the leaf has
// passed the shared stable-file checks. No pathname is reopened for truncation.
const PosixSpec = struct {
    open: std.Io.Dir.OpenFileOptions = .{},
    create: ?std.Io.Dir.CreateFileOptions = null,
    mutation: bool = false,
    make_parents: bool = false,
    directory: bool = false,
    /// The caller wants to list the returned directory, so its handle must be readable
    /// (not Linux's O_PATH): `Dir.iterate` seeks and getdents on it.
    iterate: bool = false,
    expected_device: ?std.os.linux.Statx = null,
    cancel: ?*@import("../tools.zig").CancelSrc = null,
};

fn posixStatAt(dir: std.Io.Dir, name: [:0]const u8, flags: u32) !?std.os.linux.Statx {
    var st = std.mem.zeroes(std.os.linux.Statx);
    const rc = std.c.statx(dir.handle, name.ptr, flags, std.os.linux.STATX.BASIC_STATS, &st);
    switch (posix.errno(rc)) {
        .SUCCESS => {
            // statx may succeed while returning only a subset of the request.
            const required: u32 = 0x107; // TYPE | MODE | NLINK | INO
            const returned: u32 = @bitCast(st.mask); // STATX is packed struct(u32).
            if ((returned & required) != required) return error.AccessDenied;
            return st;
        },
        .NOENT => return null,
        .ACCES, .PERM, .LOOP => return error.AccessDenied,
        .NOTDIR => return error.NotDir,
        else => return error.StatFailed,
    }
}

fn posixHandleStat(dir: std.Io.Dir) !std.os.linux.Statx {
    return (try posixStatAt(dir, "", 0x1000)) orelse error.AccessDenied;
}

fn sameDevice(a: std.os.linux.Statx, b: std.os.linux.Statx) bool {
    return a.dev_major == b.dev_major and a.dev_minor == b.dev_minor;
}

fn checkPosixDevice(spec: PosixSpec, st: std.os.linux.Statx) !void {
    if (spec.expected_device) |source| if (!sameDevice(source, st)) return error.AccessDenied;
}

fn openPosixPath(alloc: std.mem.Allocator, path: []const u8, spec: PosixSpec) !std.Io.File {
    // The checked descriptor implementation uses Linux statx, like the native
    // floor below. Other POSIX ports must supply equivalent identity metadata.
    if (native_os != .linux) return error.UnsupportedPlatform;
    if (std.mem.indexOfScalar(u8, path, 0) != null) return error.AccessDenied;
    const root = try openRootDir();
    defer root.close(iog.get());
    var hops: usize = 0;
    const file = try walkPosixPath(alloc, root, path, spec, &hops, 0);
    errdefer file.close(iog.get());
    if (spec.cancel) |c| if (c.isCanceled()) return error.Cancelled;
    if (spec.create) |flags| if (flags.truncate) try file.setLength(iog.get(), 0);
    return file;
}

fn walkPosixPath(alloc: std.mem.Allocator, base: std.Io.Dir, path: []const u8, spec: PosixSpec, hops: *usize, depth: usize) anyerror!std.Io.File {
    // Bound expanded-path recursion independently of the kernel's link limit.
    if (depth == 1024 or path.len >= std.Io.Dir.max_path_bytes) return error.NameTooLong;
    if (spec.cancel) |c| if (c.isCanceled()) return error.Cancelled;
    if (path.len == 0) return error.FileNotFound;
    if (path[0] == '/') {
        const root = try std.Io.Dir.openDirAbsolute(iog.get(), "/", .{});
        defer root.close(iog.get());
        var rest = path;
        while (rest.len != 0 and rest[0] == '/') rest = rest[1..];
        return walkPosixPath(alloc, root, if (rest.len == 0) "." else rest, spec, hops, depth + 1);
    }
    const end = std.mem.indexOfScalar(u8, path, '/') orelse path.len;
    const name = try alloc.allocSentinel(u8, end, 0);
    defer alloc.free(name);
    @memcpy(name, path[0..end]);
    var rest = path[end..];
    while (rest.len != 0 and rest[0] == '/') rest = rest[1..];
    const directory = rest.len != 0 or spec.directory;
    if (!directory and end != path.len) return error.NotDir;
    var st = try posixStatAt(base, name, 0x100); // AT_SYMLINK_NOFOLLOW
    if (st == null and directory and spec.make_parents) {
        // A missing target underneath a link must not be created on a foreign
        // device. The existing parent is the authority for a new entry.
        try checkPosixDevice(spec, try posixHandleStat(base));
        if (spec.cancel) |c| if (c.isCanceled()) return error.Cancelled;
        base.createDir(iog.get(), name, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
        st = try posixStatAt(base, name, 0x100);
    }
    if (st) |before| {
        if ((before.mode & posix.S.IFMT) == posix.S.IFLNK) {
            if (!directory) if (spec.create) |flags| if (flags.exclusive) return error.PathAlreadyExists;
            if (hops.* == 40) return error.SymLinkLoop;
            hops.* += 1;
            const Libc = struct {
                extern "c" fn readlinkat(c_int, [*:0]const u8, [*]u8, usize) isize;
            };
            const target_buf = try alloc.alloc(u8, std.Io.Dir.max_path_bytes);
            defer alloc.free(target_buf);
            const n = Libc.readlinkat(base.handle, name.ptr, target_buf.ptr, target_buf.len);
            if (n <= 0) return error.AccessDenied;
            const target_len: usize = @intCast(n);
            if (target_len >= target_buf.len) return error.AccessDenied;
            const target = target_buf[0..target_len];
            var target_spec = spec;
            target_spec.directory = directory;
            if (directory) {
                target_spec.create = null;
                target_spec.make_parents = false;
            }
            if (spec.mutation) {
                const source = try posixHandleStat(base);
                try checkPosixDevice(spec, source);
                target_spec.expected_device = source;
            }
            const resolved = try walkPosixPath(alloc, base, target, target_spec, hops, depth + 1);
            errdefer resolved.close(iog.get());
            const actual = try posixHandleStat(.{ .handle = resolved.handle });
            try checkPosixDevice(target_spec, actual);
            // Keep the source link live until the descendant open and its race
            // hook have completed, not merely until its target directory opens.
            var suffix_spec = spec;
            // The link's source-device constraint covers the complete pathname,
            // not only the directory named by the link target.
            suffix_spec.expected_device = target_spec.expected_device;
            const result = if (rest.len == 0) resolved else try walkPosixPath(alloc, .{ .handle = resolved.handle }, rest, suffix_spec, hops, depth + 1);
            errdefer if (rest.len != 0) result.close(iog.get());
            const after = (try posixStatAt(base, name, 0x100)) orelse return error.AccessDenied;
            if (!sameFile(before, after) or before.mode != after.mode) return error.AccessDenied;
            const recheck_buf = try alloc.alloc(u8, std.Io.Dir.max_path_bytes);
            defer alloc.free(recheck_buf);
            const again = Libc.readlinkat(base.handle, name.ptr, recheck_buf.ptr, recheck_buf.len);
            if (again != n or !std.mem.eql(u8, target, recheck_buf[0..@intCast(n)])) return error.AccessDenied;
            if (rest.len != 0) resolved.close(iog.get());
            return result;
        }
        if (directory) {
            if ((before.mode & posix.S.IFMT) != posix.S.IFDIR) return error.NotDir;
        } else {
            // Refuse devices/FIFOs/sockets without opening them for data IO.
            if (!isReg(before.mode) or before.nlink != 1) return error.AccessDenied;
        }
    } else if (directory or spec.create == null) return error.FileNotFound;

    if (directory) {
        const dir = try base.openDir(iog.get(), name, .{ .follow_symlinks = false, .iterate = spec.iterate });
        errdefer dir.close(iog.get());
        const actual = try posixHandleStat(dir);
        const before = st orelse return error.AccessDenied;
        if (!sameFile(before, actual)) return error.AccessDenied;
        if (rest.len == 0) {
            try checkPosixDevice(spec, actual);
            return .{ .handle = dir.handle, .flags = .{ .nonblocking = false } };
        }
        const result = try walkPosixPath(alloc, dir, rest, spec, hops, depth + 1);
        dir.close(iog.get());
        return result;
    }
    try checkPosixDevice(spec, if (st) |before| before else try posixHandleStat(base));
    if (spec.cancel) |c| if (c.isCanceled()) return error.Cancelled;
    const file = if (spec.create) |flags| blk: {
        var checked = flags;
        checked.truncate = false;
        break :blk try createFileAt(base.handle, name, checked);
    } else try openFileAt(base.handle, name, spec.open);
    errdefer file.close(iog.get());
    // Pre-open metadata is not authority after the hook: validate the actual
    // descriptor against both the source device and the observed leaf identity.
    const actual = try posixHandleStat(.{ .handle = file.handle });
    try checkPosixDevice(spec, actual);
    if (st) |before| if (!sameFile(before, actual)) return error.AccessDenied;
    return file;
}

/// The working directory, opened for a walk. Relative paths resolve against it.
fn openRootDir() !std.Io.Dir {
    return iog.cwd().openDir(iog.get(), ".", .{ .access_sub_paths = true });
}

const ParentDir = struct {
    dir: std.Io.Dir,
    leaf: ?[]const u8,
};

fn openParentDir(rel_path: []const u8) !ParentDir {
    var dir = try iog.cwd().openDir(iog.get(), ".", .{ .access_sub_paths = true });
    errdefer dir.close(iog.get());

    var it = std.fs.path.componentIterator(rel_path);
    var leaf: ?[]const u8 = null;
    while (it.next()) |part| {
        if (isDot(part.name)) continue;
        if (isDotDot(part.name)) return error.AccessDenied;

        if (leaf) |name| {
            const next = dir.openDir(iog.get(), name, .{
                .access_sub_paths = true,
                .follow_symlinks = false,
            }) catch |err| return mapParentDirErr(dir, name, err);
            dir.close(iog.get());
            dir = next;
        }
        leaf = part.name;
    }

    return .{
        .dir = dir,
        .leaf = leaf,
    };
}

fn mapParentDirErr(dir: std.Io.Dir, name: []const u8, err: anyerror) anyerror {
    if (err != error.NotDir) return err;
    if (native_os == .windows) return err;

    // 0.17: posix.fstatat is gone; use the libc statx wrapper with
    // AT.SYMLINK_NOFOLLOW to lstat the leaf (linux-only, comptime-gated).
    var st: std.os.linux.Statx = undefined;
    @memset(std.mem.asBytes(&st), 0);
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    if (name.len >= path_buf.len) return err;
    @memcpy(path_buf[0..name.len], name);
    path_buf[name.len] = 0;
    const rc = std.c.statx(@intCast(dir.handle), path_buf[0..name.len :0].ptr, 0x100, std.os.linux.STATX.BASIC_STATS, &st);
    switch (posix.errno(rc)) {
        // The lstat succeeding is this function's whole point: its mode decides below.
        .SUCCESS => {},
        .ACCES, .PERM, .LOOP => return error.AccessDenied,
        .NOENT => return error.FileNotFound,
        else => return err,
    }
    // AT_SYMLINK_NOFOLLOW reports the link's own mode, so a symlinked component is a refusal (the
    // answer Windows gives for a reparse point), never an absent path. Without the SUCCESS arm this
    // check was dead code and Linux reported NotFound for a symlink the wall refused.
    if ((st.mode & posix.S.IFMT) == posix.S.IFLNK) return error.AccessDenied;
    return error.FileNotFound;
}

fn relPath(path: []const u8) ![]const u8 {
    if (!std.fs.path.isAbsolute(path)) return path;

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try iog.cwd().realPath(iog.get(), &root_buf);

    const root = root_buf[0..root_len];
    if (native_os == .windows) return win.relUnderRoot(root, path);
    if (path.len < root.len) return error.AccessDenied;
    if (!std.mem.eql(u8, path[0..root.len], root)) return error.AccessDenied;
    if (path.len == root.len) return "";
    if (!std.fs.path.isSep(path[root.len])) return error.AccessDenied;

    var rel = path[root.len..];
    while (rel.len > 0 and std.fs.path.isSep(rel[0])) rel = rel[1..];
    return rel;
}

/// Opens `name`, an entry that a listing of `dir` reported, for a recursive walk.
/// Links are never entered: POSIX opens with O_NOFOLLOW and Windows refuses
/// any reparse point.
pub fn openSubDirInDir(dir: std.Io.Dir, name: []const u8, opts: std.Io.Dir.OpenOptions) !std.Io.Dir {
    const leaf = try leafName(name);
    if (native_os == .windows) return win.openSubDirUnder(dir.handle, leaf, opts);
    return dir.openDir(iog.get(), leaf, noFollowDirOpts(opts));
}

fn noFollowDirOpts(opts: std.Io.Dir.OpenOptions) std.Io.Dir.OpenOptions {
    var out = opts;
    out.follow_symlinks = false;
    return out;
}

fn isDot(name: []const u8) bool {
    return name.len == 1 and name[0] == '.';
}

fn isDotDot(name: []const u8) bool {
    return name.len == 2 and name[0] == '.' and name[1] == '.';
}

fn leafName(name: []const u8) ![]const u8 {
    if (name.len == 0) return error.AccessDenied;
    if (isDot(name) or isDotDot(name)) return error.AccessDenied;
    for (name) |c| {
        if (std.fs.path.isSep(c)) return error.AccessDenied;
    }
    return name;
}

fn setPortableFlags(os_flags: *posix.O) void {
    if (@hasField(posix.O, "CLOEXEC")) os_flags.CLOEXEC = true;
    if (@hasField(posix.O, "LARGEFILE")) os_flags.LARGEFILE = true;
}

const LockKind = enum { none, shared, exclusive };

fn setFlockOpenFlags(os_flags: *posix.O, lock: LockKind, nonblocking: bool) bool {
    const has = @hasField(posix.O, "EXLOCK");
    if (has) switch (lock) {
        .none => {},
        .shared => {
            os_flags.SHLOCK = true;
            os_flags.NONBLOCK = nonblocking;
        },
        .exclusive => {
            os_flags.EXLOCK = true;
            os_flags.NONBLOCK = nonblocking;
        },
    };
    return has;
}

fn applyFlock(fd: posix.fd_t, has_flock_open_flags: bool, lock: LockKind, nonblocking: bool) !void {
    if (@TypeOf(posix.system.flock) != void and !has_flock_open_flags and lock != .none) {
        // 0.17: posix.flock removed; the libc flock(2) wrapper is equivalent.
        const nb: i32 = if (nonblocking) @intCast(posix.LOCK.NB) else 0;
        const op: i32 = switch (lock) {
            .none => unreachable,
            .shared => @intCast(posix.LOCK.SH),
            .exclusive => @intCast(posix.LOCK.EX),
        };
        const rc = std.c.flock(fd, op | nb);
        if (posix.errno(rc) != .SUCCESS) return error.FlockFailed;
    }

    if (has_flock_open_flags and nonblocking) {
        // 0.17: posix.fcntl removed; variadic libc fcntl (linux-only path).
        const cur = std.c.fcntl(fd, @intCast(std.posix.F.GETFL), @as(c_uint, 0));
        if (posix.errno(cur) != .SUCCESS) return error.FcntlFailed;
        var fl_flags = @as(u32, @bitCast(cur)) & ~@as(u32, 1 << @bitOffsetOf(std.posix.O, "NONBLOCK"));
        fl_flags |= @as(u32, @bitCast(std.posix.O{ .NONBLOCK = true }));
        const set_rc = std.c.fcntl(fd, @intCast(std.posix.F.SETFL), fl_flags);
        if (posix.errno(set_rc) != .SUCCESS) return error.FcntlFailed;
    }
}

fn openFileAt(dir_fd: posix.fd_t, path: []const u8, flags: std.Io.Dir.OpenFileOptions) !std.Io.File {
    var os_flags: posix.O = switch (native_os) {
        .wasi => .{
            .read = flags.mode != .write_only,
            .write = flags.mode != .read_only,
        },
        else => .{
            .ACCMODE = switch (flags.mode) {
                .read_only => .RDONLY,
                .write_only => .WRONLY,
                .read_write => .RDWR,
            },
            .NOFOLLOW = true,
        },
    };
    setPortableFlags(&os_flags);
    if (@hasField(posix.O, "NOCTTY")) os_flags.NOCTTY = !flags.allow_ctty;

    const lock: LockKind = switch (flags.lock) {
        .none => .none,
        .shared => .shared,
        .exclusive => .exclusive,
    };
    const has_flock_open = setFlockOpenFlags(&os_flags, lock, flags.lock_nonblocking);

    const fd = try posix.openat(dir_fd, path, os_flags, 0);
    errdefer _ = posix.system.close(fd);

    try applyFlock(fd, has_flock_open, lock, flags.lock_nonblocking);
    try maybeRace(dir_fd, path);
    try ensureStableFile(dir_fd, path, fd);

    return .{ .handle = fd, .flags = .{ .nonblocking = false } };
}

fn createFileAt(dir_fd: posix.fd_t, path: []const u8, flags: std.Io.Dir.CreateFileOptions) !std.Io.File {
    return createFileAtCancelable(dir_fd, path, flags, null);
}

fn createFileAtCancelable(dir_fd: posix.fd_t, path: []const u8, flags: std.Io.Dir.CreateFileOptions, cancel: ?*@import("../tools.zig").CancelSrc) !std.Io.File {
    if (cancel) |c| if (c.isCanceled()) return error.Cancelled;
    var os_flags: posix.O = .{
        .ACCMODE = if (flags.read) .RDWR else .WRONLY,
        .CREAT = true,
        .TRUNC = false,
        .EXCL = flags.exclusive,
        .NOFOLLOW = true,
    };
    setPortableFlags(&os_flags);

    const lock: LockKind = switch (flags.lock) {
        .none => .none,
        .shared => .shared,
        .exclusive => .exclusive,
    };
    const has_flock_open = setFlockOpenFlags(&os_flags, lock, flags.lock_nonblocking);

    const fd = try posix.openat(dir_fd, path, os_flags, @backingInt(flags.permissions));
    errdefer _ = posix.system.close(fd);

    try applyFlock(fd, has_flock_open, lock, flags.lock_nonblocking);
    try maybeRace(dir_fd, path);
    try ensureStableFile(dir_fd, path, fd);
    if (cancel) |c| if (c.isCanceled()) return error.Cancelled;
    if (flags.truncate) {
        var file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
        try file.setLength(iog.get(), 0);
    }

    return .{ .handle = fd, .flags = .{ .nonblocking = false } };
}

fn maybeRace(dir_fd: posix.fd_t, path: []const u8) !void {
    try afterOpen(.{ .handle = dir_fd }, path);
}

fn ensureStableFile(dir_fd: posix.fd_t, path: []const u8, fd: posix.fd_t) !void {
    // 0.17: posix.fstat/fstatat are gone; use the libc statx wrapper
    // (linux-only path; windows callers are comptime-gated upstream).
    var got: std.os.linux.Statx = std.mem.zeroes(std.os.linux.Statx);
    const got_rc = std.c.statx(@intCast(fd), "", 0x1000, std.os.linux.STATX.BASIC_STATS, &got);
    if (posix.errno(got_rc) != .SUCCESS) return error.AccessDenied;
    if (!isReg(got.mode)) return error.AccessDenied;
    if (got.nlink != 1) return error.AccessDenied;

    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    if (path.len >= path_buf.len) return error.AccessDenied;
    @memcpy(path_buf[0..path.len], path);
    path_buf[path.len] = 0;
    var want: std.os.linux.Statx = std.mem.zeroes(std.os.linux.Statx);
    const want_rc = std.c.statx(@intCast(dir_fd), path_buf[0..path.len :0].ptr, 0x100, std.os.linux.STATX.BASIC_STATS, &want);
    switch (posix.errno(want_rc)) {
        .SUCCESS => {},
        .NOENT, .ACCES, .PERM, .LOOP => return error.AccessDenied,
        else => return error.AccessDenied,
    }
    if (!isReg(want.mode)) return error.AccessDenied;
    if (want.nlink != 1) return error.AccessDenied;
    if (!sameFile(got, want)) return error.AccessDenied;
}

fn isReg(mode: posix.mode_t) bool {
    return (mode & posix.S.IFMT) == posix.S.IFREG;
}

fn sameFile(a: std.os.linux.Statx, b: std.os.linux.Statx) bool {
    return a.ino == b.ino and sameDevice(a, b);
}

/// Resolve `path` component-by-component under `root`, following symlinks at
/// each step via Dir.readLink, and verify the final resolved path stays within
/// `root`. Returns error.AccessDenied if any symlink resolves outside root.
pub fn resolveConfined(
    alloc: std.mem.Allocator,
    root: []const u8,
    path: []const u8,
) ![]u8 {
    if (native_os == .windows) return error.AccessDenied;

    // Normalize root through the same Io adapter used by path fixtures.
    const real_root = try iog.realpathAlloc(alloc, iog.cwd(), root);
    defer alloc.free(real_root);

    // Build resolved path component by component
    var resolved: std.ArrayListUnmanaged(u8) = .empty;
    defer resolved.deinit(alloc);
    try resolved.appendSlice(alloc, real_root);

    var it = std.fs.path.componentIterator(path);
    var hops: usize = 0;
    const max_hops: usize = 40; // symlink follow limit

    while (it.next()) |part| {
        if (isDot(part.name)) continue;
        if (isDotDot(part.name)) {
            // Walk up, but not above root
            if (resolved.items.len > real_root.len) {
                // Strip last component
                while (resolved.items.len > real_root.len and
                    !std.fs.path.isSep(resolved.items[resolved.items.len - 1]))
                {
                    _ = resolved.pop();
                }
                // Strip trailing sep (but keep root)
                while (resolved.items.len > real_root.len and
                    std.fs.path.isSep(resolved.items[resolved.items.len - 1]))
                {
                    _ = resolved.pop();
                }
            }
            continue;
        }

        // Append separator + component
        try resolved.append(alloc, '/');
        try resolved.appendSlice(alloc, part.name);

        // Check if this component is a symlink
        var link_buf: [std.fs.max_path_bytes]u8 = undefined;
        const link_len = iog.cwd().readLink(iog.get(), resolved.items, &link_buf) catch |err| switch (err) {
            error.NotLink => continue, // regular file/dir, keep going
            else => return error.AccessDenied,
        };
        const link_target = link_buf[0..link_len];

        hops += 1;
        if (hops > max_hops) return error.AccessDenied;

        if (std.fs.path.isAbsolute(link_target)) {
            // Absolute symlink: replace resolved entirely
            resolved.clearRetainingCapacity();
            try resolved.appendSlice(alloc, link_target);
        } else {
            // Relative symlink: pop component, append target
            while (resolved.items.len > 0 and
                !std.fs.path.isSep(resolved.items[resolved.items.len - 1]))
            {
                _ = resolved.pop();
            }
            // Keep the separator
            try resolved.appendSlice(alloc, link_target);
        }

        // Re-resolve to realpath to canonicalize
        const canon = iog.realpathAlloc(alloc, iog.cwd(), resolved.items) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.AccessDenied,
        };
        defer alloc.free(canon);
        resolved.clearRetainingCapacity();
        try resolved.appendSlice(alloc, canon);

        // Confinement check
        if (!isConfined(resolved.items, real_root))
            return error.AccessDenied;
    }

    // Final confinement check
    const final_path = iog.realpathAlloc(alloc, iog.cwd(), resolved.items) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.AccessDenied,
    };
    errdefer alloc.free(final_path);

    if (!isConfined(final_path, real_root))
        return error.AccessDenied;

    return final_path;
}

fn isConfined(path: []const u8, root: []const u8) bool {
    if (path.len < root.len) return false;
    if (!std.mem.eql(u8, path[0..root.len], root)) return false;
    if (path.len == root.len) return true;
    return std.fs.path.isSep(path[root.len]);
}

test "resolveConfined allows path within root" {
    if (native_os == .windows or native_os == .wasi) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), "sub/deep");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "sub/deep/file.txt", .data = "ok" });

    const root = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(root);

    const resolved = try resolveConfined(std.testing.allocator, root, "sub/deep/file.txt");
    defer std.testing.allocator.free(resolved);

    const expected = try std.fs.path.join(std.testing.allocator, &.{ root, "sub/deep/file.txt" });
    defer std.testing.allocator.free(expected);

    try std.testing.expectEqualStrings(expected, resolved);
}

fn checkResolveConfinedAllocationFailures(with_link: bool) !void {
    // All fixture setup uses the normal allocator, never the injected one.
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "sub");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "sub/file.txt", .data = "keep" });
    if (with_link) try tmp.dir.symLink(iog.get(), "sub", "link", .{ .is_directory = true });
    const root = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(root);
    const expected = try std.fs.path.join(a, &.{ root, "sub/file.txt" });
    defer a.free(expected);
    const Probe = struct {
        fn run(alloc: std.mem.Allocator, root_path: []const u8, path: []const u8, expected_path: []const u8) !void {
            const resolved = try resolveConfined(alloc, root_path, path);
            defer alloc.free(resolved);
            try std.testing.expectEqualStrings(expected_path, resolved);
        }
    };
    // A successful baseline must resolve to the expected file; every injected
    // allocation failure must propagate OutOfMemory, not a policy denial.
    try std.testing.checkAllAllocationFailures(a, Probe.run, .{ root, if (with_link) "link/file.txt" else "sub/file.txt", expected });
    const kept = try tmp.dir.readFileAlloc(iog.get(), "sub/file.txt", a, .limited(64));
    defer a.free(kept);
    try std.testing.expectEqualStrings("keep", kept);
}

test "resolveConfined Linux final canonicalization allocation failures propagate" {
    if (native_os != .linux) return error.SkipZigTest;
    try checkResolveConfinedAllocationFailures(false);
}

test "resolveConfined Linux intermediate symlink canonicalization allocation failures propagate" {
    if (native_os != .linux) return error.SkipZigTest;
    try checkResolveConfinedAllocationFailures(true);
}

test "resolveConfined denies symlink chain escaping root" {
    if (native_os == .windows or native_os == .wasi) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Create root/jail and an outside directory
    try tmp.dir.createDirPath(iog.get(), "jail/sub");
    try tmp.dir.createDirPath(iog.get(), "outside");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "outside/secret.txt", .data = "stolen" });

    const root = try iog.realpathAlloc(std.testing.allocator, tmp.dir, "jail");
    defer std.testing.allocator.free(root);

    const outside_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, "outside");
    defer std.testing.allocator.free(outside_abs);

    // Create symlink chain: jail/sub/link1 -> link2, jail/sub/link2 -> /outside
    try tmp.dir.symLink(iog.get(), outside_abs, "jail/sub/escape", .{});

    // Attempt to resolve through symlink that escapes
    try std.testing.expectError(
        error.AccessDenied,
        resolveConfined(std.testing.allocator, root, "sub/escape/secret.txt"),
    );
}

test "resolveConfined denies dotdot escape" {
    if (native_os == .windows or native_os == .wasi) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), "jail/sub");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "outside.txt", .data = "secret" });

    const root = try iog.realpathAlloc(std.testing.allocator, tmp.dir, "jail");
    defer std.testing.allocator.free(root);

    // ../../outside.txt should be confined to root (dotdot stops at root)
    // The resolved path would be jail/outside.txt which doesn't exist
    try std.testing.expectError(
        error.AccessDenied,
        resolveConfined(std.testing.allocator, root, "sub/../../outside.txt"),
    );
}

test "openFile denies hardlinked leaf" {
    if (native_os == .windows or native_os == .wasi) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd = try CwdGuard.enter(tmp.dir);
    defer cwd.deinit();

    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "base.txt", .data = "secret\n" });
    const Libc = struct {
        extern "c" fn linkat(c_int, [*:0]const u8, c_int, [*:0]const u8, c_int) c_int;
    };
    if (Libc.linkat(tmp.dir.handle, "base.txt", tmp.dir.handle, "alias.txt", 0) != 0) return error.FixtureLinkFailed;

    try std.testing.expectError(error.AccessDenied, openFile(std.testing.allocator, "alias.txt", .{ .mode = .read_only }));
}

test "createFile denies hardlinked leaf before truncation" {
    if (native_os == .windows or native_os == .wasi) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd = try CwdGuard.enter(tmp.dir);
    defer cwd.deinit();

    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "base.txt", .data = "secret\n" });
    const Libc = struct {
        extern "c" fn linkat(c_int, [*:0]const u8, c_int, [*:0]const u8, c_int) c_int;
    };
    if (Libc.linkat(tmp.dir.handle, "base.txt", tmp.dir.handle, "alias.txt", 0) != 0) return error.FixtureLinkFailed;

    try std.testing.expectError(error.AccessDenied, createFile(std.testing.allocator, "alias.txt", .{ .truncate = true }));
    const kept = try tmp.dir.readFileAlloc(iog.get(), "base.txt", std.testing.allocator, .limited(64));
    defer std.testing.allocator.free(kept);
    try std.testing.expectEqualStrings("secret\n", kept);
}

test "openFile denies replaced leaf after open" {
    if (native_os == .windows or native_os == .wasi) return error.SkipZigTest;

    const Ctx = struct {
        race_hook: RaceHook = .{ .vt = &Bind.vt },
        fn run(_: *@This(), dir: std.Io.Dir, path: []const u8) !void {
            try dir.rename(path, dir, "gone.txt", iog.get());
            try dir.rename("swap.txt", dir, path, iog.get());
        }
        const Bind = RaceHook.Bind(@This(), run);
    };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd = try CwdGuard.enter(tmp.dir);
    defer cwd.deinit();

    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "victim.txt", .data = "keep\n" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "swap.txt", .data = "swap\n" });

    var ctx = Ctx{};
    var guard = installRaceHook(&ctx.race_hook);
    defer guard.deinit();

    try std.testing.expectError(error.AccessDenied, openFile(std.testing.allocator, "victim.txt", .{ .mode = .read_only }));
    const now = try tmp.dir.readFileAlloc(iog.get(), "victim.txt", std.testing.allocator, .limited(64));
    defer std.testing.allocator.free(now);
    try std.testing.expectEqualStrings("swap\n", now);
}

test "createFile denies replaced leaf before truncation" {
    if (native_os == .windows or native_os == .wasi) return error.SkipZigTest;

    const Ctx = struct {
        race_hook: RaceHook = .{ .vt = &Bind.vt },
        fn run(_: *@This(), dir: std.Io.Dir, path: []const u8) !void {
            try dir.rename(path, dir, "gone.txt", iog.get());
            try dir.rename("swap.txt", dir, path, iog.get());
        }
        const Bind = RaceHook.Bind(@This(), run);
    };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd = try CwdGuard.enter(tmp.dir);
    defer cwd.deinit();

    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "victim.txt", .data = "keep\n" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "swap.txt", .data = "swap\n" });

    var ctx = Ctx{};
    var guard = installRaceHook(&ctx.race_hook);
    defer guard.deinit();

    try std.testing.expectError(error.AccessDenied, createFile(std.testing.allocator, "victim.txt", .{ .truncate = true }));
    const now = try tmp.dir.readFileAlloc(iog.get(), "victim.txt", std.testing.allocator, .limited(64));
    defer std.testing.allocator.free(now);
    try std.testing.expectEqualStrings("swap\n", now);
}

test "openDir of the working directory itself succeeds" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd = try CwdGuard.enter(tmp.dir);
    defer cwd.deinit();

    const dot = try openDir(std.testing.allocator, ".", .{ .iterate = true });
    dot.close(iog.get());
}

test "openFile, createFile and openDir refuse a symlinked intermediate directory" {
    if (native_os == .windows or native_os == .wasi) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "outside");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "outside/secret.txt", .data = "secret\n" });
    try tmp.dir.createDirPath(iog.get(), "jail");
    try tmp.dir.symLink(iog.get(), "../outside", "jail/j", .{ .is_directory = true });
    const jail = try tmp.dir.openDir(iog.get(), "jail", .{});
    defer jail.close(iog.get());
    var cwd = try CwdGuard.enter(jail);
    defer cwd.deinit();

    try std.testing.expect(std.meta.isError(openFile(std.testing.allocator, "j/secret.txt", .{ .mode = .read_only })));
    try std.testing.expect(std.meta.isError(createFile(std.testing.allocator, "j/new.txt", .{})));
    try std.testing.expect(std.meta.isError(openDir(std.testing.allocator, "j", .{ .iterate = true })));
    try std.testing.expect(std.meta.isError(openSubDirInDir(jail, "j", .{ .iterate = true })));
    try std.testing.expectError(error.FileNotFound, tmp.dir.openFile(iog.get(), "outside/new.txt", .{}));
}

test "P3-lock CwdGuard: a canceled task does not enter while another holds the working directory" {
    // The guard's lock is held for as long as its owner works in the directory, so a wait for it
    // can be long, and a canceled task is told so (`error.Canceled`) before it changed anything.
    // What it must not do is go on: that changes the working directory under the owner.
    const lock_cancel = @import("../../test/lock_cancel.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const Enter = struct {
        var outcome: []const u8 = "not called";

        fn call(dir: std.Io.Dir) void {
            var guard = CwdGuard.enter(dir) catch |err| {
                outcome = @errorName(err);
                return;
            };
            outcome = "entered";
            guard.deinit();
        }
    };
    Enter.outcome = "not called";
    _ = try lock_cancel.returnsWhileHeld(&CwdGuard.mu, Enter.call, .{tmp.dir});
    try std.testing.expectEqualStrings("Canceled", Enter.outcome);
}
