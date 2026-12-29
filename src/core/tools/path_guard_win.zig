//! Windows secure open for path_guard.
//!
//! Each component is opened relative to a retained parent with
//! FILE_OPEN_REPARSE_POINT. Only a read-only session snapshot shares DELETE
//! on its leaf so an atomic replacement can leave the old handle valid.
//! Native mode refuses reparses and confines the walk. Pi mode inspects
//! known link targets.
//! The operation retains every spelling/target frame through locking, the
//! after-open hook, rechecking and any truncation. Reparse bytes are rechecked
//! too: denying DELETE sharing does not prevent reparse-data mutation.
//!
//! Both modes refuse device names, hardlinked files and case-sensitive
//! directories. Pi mutations also refuse every cross-volume/device transition;
//! reads may cross volumes. Unknown reparse tags always fail closed.

const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const windows = std.os.windows;

const pg = @import("path_guard.zig");
const path_alloc = @import("path_alloc.zig");

const HANDLE = windows.HANDLE;

// Access rights, spelled out so that each open asks for exactly what it uses.
const FILE_READ_DATA: u32 = 0x0001; // FILE_LIST_DIRECTORY on directories
const FILE_WRITE_DATA: u32 = 0x0002;
const FILE_TRAVERSE: u32 = 0x0020;
const FILE_READ_ATTRIBUTES: u32 = 0x0080;
const SYNCHRONIZE: u32 = 0x0010_0000;
pub const read_control: u32 = 0x0002_0000;
const dir_walk_access: u32 = FILE_TRAVERSE | FILE_READ_ATTRIBUTES | SYNCHRONIZE;

const FILE_ATTRIBUTE_REPARSE_POINT: u32 = 0x0400;
const STATUS_REPARSE_POINT_ENCOUNTERED: u32 = 0xC000_050B;

const max_name_bytes = 255;
const max_final_units = 4096;

const ByHandleInfo = extern struct {
    dwFileAttributes: u32,
    ftCreationTime: [2]u32,
    ftLastAccessTime: [2]u32,
    ftLastWriteTime: [2]u32,
    dwVolumeSerialNumber: u32,
    nFileSizeHigh: u32,
    nFileSizeLow: u32,
    nNumberOfLinks: u32,
    nFileIndexHigh: u32,
    nFileIndexLow: u32,
};

extern "kernel32" fn GetFileInformationByHandle(h: HANDLE, info: *ByHandleInfo) callconv(.winapi) c_int;
extern "kernel32" fn GetFinalPathNameByHandleW(h: HANDLE, buf: [*]u16, len: u32, flags: u32) callconv(.winapi) u32;
extern "kernel32" fn GetVolumeInformationByHandleW(h: HANDLE, name: ?[*]u16, name_len: u32, serial: ?*u32, max_component: ?*u32, flags: ?*u32, filesystem: ?[*]u16, filesystem_len: u32) callconv(.winapi) c_int;
extern "advapi32" fn GetSecurityInfo(h: HANDLE, object_type: u32, information: u32, owner: ?*?*anyopaque, group: ?*?*anyopaque, dacl: ?*?*anyopaque, sacl: ?*?*anyopaque, descriptor: *?*anyopaque) callconv(.winapi) u32;
extern "advapi32" fn SetSecurityInfo(h: HANDLE, object_type: u32, information: u32, owner: ?*anyopaque, group: ?*anyopaque, dacl: ?*anyopaque, sacl: ?*anyopaque) callconv(.winapi) u32;
extern "advapi32" fn GetSecurityDescriptorControl(descriptor: *anyopaque, control: *u16, revision: *u32) callconv(.winapi) c_int;
extern "advapi32" fn EqualSid(a: *anyopaque, b: *anyopaque) callconv(.winapi) c_int;
extern "kernel32" fn LocalFree(memory: ?*anyopaque) callconv(.winapi) ?*anyopaque;

/// What the caller does with the object at one step of the walk.
const Spec = struct {
    access: u32,
    disposition: windows.FILE.CREATE_DISPOSITION,
    is_dir: bool,
    check_link: bool = true,
    no_sharing: bool = false,
    share: enum { read_write, read, snapshot } = .read_write,
    /// Native refuses links; Pi follows inspected links without a cwd wall.
    /// Only mutation transitions must stay on their source volume/device.
    cwd_wall: bool = true,
    mutation: bool = false,
    make_parents: bool = false,
    /// How every directory of the walk answers the case-sensitivity query when its filesystem has no answer.
    case: CaseInfo = .lenient,
    /// Set only after AccessRoot has validated a drive/UNC root spelling.
    allow_root: bool = false,
    cancel: ?*@import("../tools.zig").CancelSrc = null,
};

pub const ExistingKind = enum { pinned_file, read_file, directory };
pub const ObjectId = struct {
    volume_guid: [36]u8,
    file_index: u64,
    kind: enum { file, directory },
};

/// Existing-only owned binding. Accessors borrow; callers must serialize use/deinit.
pub const ExistingPath = struct {
    allocator: std.mem.Allocator,
    storage: []u8,
    root: HANDLE,
    walk: PinnedPath,
    leaf_handle: HANDLE,
    chain: []ObjectId,
    serial: u32,
    kind: ExistingKind,

    pub fn open(allocator: std.mem.Allocator, absolute_path: []const u8, kind: ExistingKind) anyerror!ExistingPath {
        if (builtin.os.tag != .windows) return error.UnsupportedPlatform;
        if (absolute_path.len < 4 or absolute_path.len > 2048 or !std.unicode.utf8ValidateSlice(absolute_path) or
            !std.ascii.isAlphabetic(absolute_path[0]) or absolute_path[1] != ':' or !isSep(absolute_path[2]) or
            isSep(absolute_path[absolute_path.len - 1])) return error.AccessDenied;
        for (absolute_path) |byte| if (byte == 127) return error.AccessDenied;
        const storage = try allocator.dupe(u8, absolute_path);
        errdefer allocator.free(storage);
        // Only this initial drive-root open consults the DOS drive mapping.
        // The root-relative native walk never reopens any absolute pathname.
        const drive = [_:0]u16{ std.ascii.toUpper(storage[0]), ':', '\\' };
        const root = CreateFileW(&drive, dir_walk_access, 3, null, 3, 0x0220_0000, null);
        if (root == windows.INVALID_HANDLE_VALUE) return switch (windows.GetLastError()) {
            .FILE_NOT_FOUND, .PATH_NOT_FOUND => error.FileNotFound,
            .SHARING_VIOLATION => error.FileBusy,
            .ACCESS_DENIED => error.AccessDenied,
            else => error.DriveRootOpenFailed,
        };
        errdefer windows.CloseHandle(root);
        const domain = try existingRootDomain(root);
        var walk = try PinnedPath.initWith(allocator, root, storage[3..], true);
        errdefer walk.deinit();
        if (!walk.complete()) return error.FileNotFound;
        const directory = kind == .directory;
        const access = FILE_READ_ATTRIBUTES | SYNCHRONIZE | switch (kind) {
            .pinned_file => FILE_READ_DATA,
            .read_file => FILE_READ_DATA | read_control,
            .directory => FILE_READ_DATA | FILE_TRAVERSE | read_control,
        };
        const leaf = try openChild(walk.parent(), walk.leaf(), .{
            .access = access, .disposition = .OPEN, .is_dir = directory,
            .share = if (kind == .read_file) .read else .read_write,
        });
        errdefer windows.CloseHandle(leaf);
        if (directory) try rejectCaseSensitiveDirectory(leaf, .strict);
        const chain = try allocator.alloc(ObjectId, walk.count + 2);
        errdefer allocator.free(chain);
        chain[0] = try existingId(root, domain.guid, domain.serial, true);
        for (walk.dirs[0..walk.count], 1..) |h, index| chain[index] = try existingId(h, domain.guid, domain.serial, true);
        chain[chain.len - 1] = try existingId(leaf, domain.guid, domain.serial, directory);
        return .{ .allocator = allocator, .storage = storage, .root = root, .walk = walk, .leaf_handle = leaf, .chain = chain, .serial = domain.serial, .kind = kind };
    }
    pub fn handle(self: *const ExistingPath) HANDLE { return self.leaf_handle; }
    pub fn ids(self: *const ExistingPath) []const ObjectId { return self.chain; }
    pub fn recheck(self: *const ExistingPath) anyerror!void {
        const domain = try existingRootDomain(self.root);
        if (domain.serial != self.serial or !std.mem.eql(u8, &domain.guid, &self.chain[0].volume_guid)) return error.ConcurrentModification;
        try self.walk.recheck();
        try self.checkId(self.root, 0, true);
        for (self.walk.dirs[0..self.walk.count], 1..) |h, index| try self.checkId(h, index, true);
        try self.checkId(self.leaf_handle, self.chain.len - 1, self.kind == .directory);
        if (self.kind == .directory) try rejectCaseSensitiveDirectory(self.leaf_handle, .strict);
    }
    fn checkId(self: *const ExistingPath, h: HANDLE, index: usize, directory: bool) !void {
        try rejectLink(h, directory);
        const actual = try existingId(h, self.chain[0].volume_guid, self.serial, directory);
        const expected = self.chain[index];
        if (actual.file_index != expected.file_index or actual.kind != expected.kind) return error.ConcurrentModification;
    }
    pub fn deinit(self: *ExistingPath) void {
        windows.CloseHandle(self.leaf_handle);
        self.walk.deinit();
        windows.CloseHandle(self.root);
        self.allocator.free(self.chain);
        self.allocator.free(self.storage);
        self.* = undefined;
    }
};

const ExistingDomain = struct { guid: [36]u8, serial: u32 };

fn existingRootDomain(root: HANDLE) !ExistingDomain {
    try rejectLink(root, true);
    try rejectCaseSensitiveDirectory(root, .strict);
    var info: ByHandleInfo = undefined;
    if (GetFileInformationByHandle(root, &info) == 0) return error.FileInformationQueryFailed;
    if ((info.dwFileAttributes & 0x10) == 0) return error.UnsupportedDriveRoot;
    var device: windows.FILE.FS_DEVICE_INFORMATION = undefined;
    var iosb: windows.IO_STATUS_BLOCK = undefined;
    if (windows.ntdll.NtQueryVolumeInformationFile(root, &iosb, &device, @sizeOf(@TypeOf(device)), .Device) != .SUCCESS) return error.VolumeDeviceQueryFailed;
    if ((device.Characteristics & 0x10) != 0) return error.RemoteFilesystem;
    if (@as(u32, @bitCast(device.DeviceType)) != 7) return error.UnsupportedVolumeDevice;
    var filesystem: [32]u16 = @splat(0);
    var serial: u32 = 0;
    var flags: u32 = 0;
    if (GetVolumeInformationByHandleW(root, null, 0, &serial, null, &flags, &filesystem, filesystem.len) == 0) return error.VolumeInformationQueryFailed;
    const len = std.mem.indexOfScalar(u16, &filesystem, 0) orelse return error.UnsupportedFilesystem;
    if (!std.mem.eql(u16, filesystem[0..len], &.{ 'N', 'T', 'F', 'S' })) return error.UnsupportedFilesystem;
    if ((flags & 8) == 0) return error.PersistentAclUnavailable;
    if (serial != info.dwVolumeSerialNumber) return error.ConcurrentModification;
    var path: [max_final_units]u16 = undefined;
    const n = GetFinalPathNameByHandleW(root, &path, path.len, 1); // normalized VOLUME_NAME_GUID
    const prefix = [_]u16{ '\\', '\\', '?', '\\', 'V', 'o', 'l', 'u', 'm', 'e', '{' };
    if (n != 49 or !std.mem.eql(u16, path[0..11], &prefix) or path[47] != '}' or path[48] != '\\') return error.UnsupportedDriveRoot;
    var guid: [36]u8 = undefined;
    for (path[11..47], 0..) |unit, index| {
        if (unit > 127) return error.UnsupportedDriveRoot;
        const byte: u8 = @intCast(unit);
        switch (index) {
            8, 13, 18, 23 => if (byte != '-') return error.UnsupportedDriveRoot,
            else => if (!std.ascii.isHex(byte)) return error.UnsupportedDriveRoot,
        }
        guid[index] = std.ascii.toLower(byte);
    }
    return .{ .guid = guid, .serial = serial };
}

fn existingId(h: HANDLE, guid: [36]u8, serial: u32, directory: bool) !ObjectId {
    var info: ByHandleInfo = undefined;
    if (GetFileInformationByHandle(h, &info) == 0) return error.FileInformationQueryFailed;
    if (info.dwVolumeSerialNumber != serial) return error.ConcurrentModification;
    if ((info.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0) return error.SymLinkLoop;
    if (((info.dwFileAttributes & 0x10) != 0) != directory) return error.ConcurrentModification;
    if (!directory and info.nNumberOfLinks != 1) return error.AccessDenied;
    return .{ .volume_guid = guid, .file_index = (@as(u64, info.nFileIndexHigh) << 32) | info.nFileIndexLow, .kind = if (directory) .directory else .file };
}

/// Maps an absolute `path` onto a root-relative one. `root` is the real path of
/// the working directory. Windows compares drive letters and names without
/// regard to case and treats '/' like '\'.
pub fn relUnderRoot(root: []const u8, path: []const u8) error{AccessDenied}![]const u8 {
    if (root.len == 0 or path.len < root.len) return error.AccessDenied;
    for (root, path[0..root.len]) |r, p| {
        if (foldChar(r) != foldChar(p)) return error.AccessDenied;
    }
    const rest = path[root.len..];
    if (rest.len == 0) return rest;
    // A root that already ends in a separator (a drive root) needs none more.
    if (!isSep(root[root.len - 1]) and !isSep(rest[0])) return error.AccessDenied;
    var out = rest;
    while (out.len > 0 and isSep(out[0])) out = out[1..];
    return out;
}

/// Opens `rel` under `root` for reading and/or writing, with the same options
/// std.Io.Dir.openFile takes.
pub fn openFileUnder(alloc: std.mem.Allocator, root: HANDLE, rel: []const u8, flags: std.Io.Dir.OpenFileOptions) !std.Io.File {
    return openFileUnderMode(alloc, root, rel, flags, true, false);
}

/// Only the returned object is read. No mutation or subsequent lookup may
/// depend on its name still referring to the same file.
pub fn openSnapshotUnder(alloc: std.mem.Allocator, root: HANDLE, rel: []const u8) !std.Io.File {
    var walk = try RetainedWalk.init(alloc, root, rel, .{
        .access = FILE_READ_DATA | FILE_READ_ATTRIBUTES | SYNCHRONIZE,
        .disposition = .OPEN,
        .is_dir = false,
        .share = .snapshot,
    });
    defer walk.deinit();
    return walk.finishFile(.none, false);
}

/// A mutator owns the entire walk until publication completes, not just open.
pub const FileOp = struct {
    file: std.Io.File,
    walk: RetainedWalk,
    /// The open asked for truncation. It is carried out by beforeWrite(), which is the only place that does it.
    truncate: bool = false,

    pub fn deinit(self: *FileOp) void {
        self.walk.deinit(); // owns and closes the leaf too
        self.* = undefined;
    }

    /// The last gate before the first byte of the target changes: recheck every retained identity, sample
    /// cancellation, and only then carry out the truncation the open asked for. Nothing between this call
    /// and the caller's write may recheck or sample cancellation, so no failure can leave the target emptied
    /// (Pi core/tools/write.js:43-49 aborts before its truncating writeFile and after it, never inside).
    pub fn beforeWrite(self: *FileOp) !void {
        try self.walk.recheck();
        try self.walk.checkCancelled();
        if (self.truncate) {
            try self.file.setLength(iog.get(), 0);
            self.truncate = false;
        }
    }

    fn release(self: *FileOp) std.Io.File {
        const file = self.file;
        self.walk.frames.items[self.walk.leaf].owned = false;
        self.deinit();
        return file;
    }
};

fn openFileUnderMode(alloc: std.mem.Allocator, root: HANDLE, rel: []const u8, flags: std.Io.Dir.OpenFileOptions, cwd_wall: bool, validated_root: bool) !std.Io.File {
    var op = try openFileOpUnderMode(alloc, root, rel, flags, null, cwd_wall, validated_root);
    return op.release();
}

pub fn openFileOpUnder(alloc: std.mem.Allocator, root: HANDLE, rel: []const u8, flags: std.Io.Dir.OpenFileOptions, cancel: ?*@import("../tools.zig").CancelSrc) !FileOp {
    return openFileOpUnderMode(alloc, root, rel, flags, cancel, true, false);
}

fn openFileOpUnderMode(alloc: std.mem.Allocator, root: HANDLE, rel: []const u8, flags: std.Io.Dir.OpenFileOptions, cancel: ?*@import("../tools.zig").CancelSrc, cwd_wall: bool, validated_root: bool) !FileOp {
    const data: u32 = switch (flags.mode) {
        .read_only => FILE_READ_DATA,
        .write_only => FILE_WRITE_DATA,
        .read_write => FILE_READ_DATA | FILE_WRITE_DATA,
    };
    var walk = try RetainedWalk.init(alloc, root, rel, .{
        .access = data | FILE_READ_ATTRIBUTES | SYNCHRONIZE,
        .disposition = .OPEN,
        .is_dir = false,
        .cwd_wall = cwd_wall,
        .mutation = flags.mode != .read_only,
        .allow_root = validated_root,
        .cancel = cancel,
    });
    errdefer walk.deinit();
    return .{ .file = try walk.checkedFile(flags.lock, flags.lock_nonblocking), .walk = walk };
}

/// Creates or opens `rel` under `root`. The entire walk remains pinned through
/// locking, the hook, rechecks and cancellation before any truncation.
pub fn createFileUnder(alloc: std.mem.Allocator, root: HANDLE, rel: []const u8, flags: std.Io.Dir.CreateFileOptions) !std.Io.File {
    return createFileUnderMode(alloc, root, rel, flags, null, true, false, false);
}

pub fn createFileUnderParents(alloc: std.mem.Allocator, root: HANDLE, rel: []const u8, flags: std.Io.Dir.CreateFileOptions, cancel: ?*@import("../tools.zig").CancelSrc) !std.Io.File {
    return createFileUnderMode(alloc, root, rel, flags, cancel, true, true, false);
}

pub fn createFileOpUnderParents(alloc: std.mem.Allocator, root: HANDLE, rel: []const u8, flags: std.Io.Dir.CreateFileOptions, cancel: ?*@import("../tools.zig").CancelSrc) !FileOp {
    return createFileOpUnderMode(alloc, root, rel, flags, cancel, true, true, false);
}

fn createFileUnderMode(alloc: std.mem.Allocator, root: HANDLE, rel: []const u8, flags: std.Io.Dir.CreateFileOptions, cancel: ?*@import("../tools.zig").CancelSrc, cwd_wall: bool, make_parents: bool, validated_root: bool) !std.Io.File {
    var op = try createFileOpUnderMode(alloc, root, rel, flags, cancel, cwd_wall, make_parents, validated_root);
    errdefer op.deinit();
    // The requested truncation happens here, after the final recheck and cancel sample, as for FileOp users.
    try op.beforeWrite();
    return op.release();
}

fn createFileOpUnderMode(alloc: std.mem.Allocator, root: HANDLE, rel: []const u8, flags: std.Io.Dir.CreateFileOptions, cancel: ?*@import("../tools.zig").CancelSrc, cwd_wall: bool, make_parents: bool, validated_root: bool) !FileOp {
    const data: u32 = if (flags.read) FILE_READ_DATA | FILE_WRITE_DATA else FILE_WRITE_DATA;
    var walk = try RetainedWalk.init(alloc, root, rel, .{
        .access = data | FILE_READ_ATTRIBUTES | SYNCHRONIZE,
        .disposition = if (flags.exclusive) .CREATE else .OPEN_IF,
        .is_dir = false,
        .cwd_wall = cwd_wall,
        .mutation = true,
        .make_parents = make_parents,
        // Native write (parents) keeps the base's strictness (pinCwd + PinnedPath); everything else is lenient.
        .case = if (cwd_wall and make_parents) .strict else .lenient,
        .allow_root = validated_root,
        .cancel = cancel,
    });
    errdefer walk.deinit();
    return .{ .file = try walk.checkedFile(flags.lock, flags.lock_nonblocking), .walk = walk, .truncate = flags.truncate };
}

/// Why the root of an absolute path could not be opened, by cause. A drive, share or host that is not there is
/// not a permission failure. A missing drive is ENOENT in Node (measured with the installed Node 25.9.0: open
/// and mkdir of `Z:\x`, with no Z:, say `ENOENT`); a missing share or host is the same kind of "not there"
/// (Node words it `UNKNOWN: unknown error`; pz reports it as not found, the class the model acts on). Access
/// denied stays denied and a sharing conflict stays busy. Any other cause is the named error that the
/// existing-path binding already uses, never AccessDenied.
fn rootOpenError(code: windows.Win32Error) anyerror {
    return switch (code) {
        .FILE_NOT_FOUND, .PATH_NOT_FOUND, .INVALID_DRIVE, .BAD_PATHNAME, .INVALID_NAME, .DEV_NOT_EXIST => error.FileNotFound,
        .BAD_NETPATH, .BAD_NET_NAME, .NETWORK_UNREACHABLE, .NETNAME_DELETED => error.FileNotFound,
        .ACCESS_DENIED => error.AccessDenied,
        .SHARING_VIOLATION => error.FileBusy,
        else => error.DriveRootOpenFailed,
    };
}

test "c05b-r5 root open failures are classified by cause, not all denied" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const rows = [_]struct { name: []const u8, code: windows.Win32Error }{
        .{ .name = "no such drive", .code = .PATH_NOT_FOUND },
        .{ .name = "invalid drive", .code = .INVALID_DRIVE },
        .{ .name = "host not found", .code = .BAD_NETPATH },
        .{ .name = "share not found", .code = .BAD_NET_NAME },
        .{ .name = "network unreachable", .code = .NETWORK_UNREACHABLE },
        .{ .name = "access denied", .code = .ACCESS_DENIED },
        .{ .name = "sharing violation", .code = .SHARING_VIOLATION },
        .{ .name = "device not ready", .code = .NOT_READY },
    };
    for (rows) |row| try out.writer.print("{s}: {s}\n", .{ row.name, @errorName(rootOpenError(row.code)) });
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "no such drive: FileNotFound
        \\invalid drive: FileNotFound
        \\host not found: FileNotFound
        \\share not found: FileNotFound
        \\network unreachable: FileNotFound
        \\access denied: AccessDenied
        \\sharing violation: FileBusy
        \\device not ready: DriveRootOpenFailed
        \\"
    ).expectEqual(out.written());
}

/// The filesystem root of an already Node-resolved absolute path, not the process cwd.
/// Device namespaces and DOS device components are rejected before opening any handle.
const AccessRoot = struct {
    alloc: std.mem.Allocator,
    dir: std.Io.Dir,
    storage: []u8,
    rel: []const u8,

    fn rootEnd(path: []const u8) !usize {
        if (path.len < 3 or path.len > 32767) return error.AccessDenied;
        if (std.ascii.isAlphabetic(path[0]) and path[1] == ':' and isSep(path[2])) return 3;
        if (!isSep(path[0]) or !isSep(path[1])) return error.AccessDenied;
        var at: usize = 2;
        var components: usize = 0;
        while (at < path.len and components < 2) : (components += 1) {
            const start = at;
            while (at < path.len and !isSep(path[at])) : (at += 1) {}
            if (at == start) return error.AccessDenied;
            try checkChars(path[start..at]);
            try checkName(path[start..at]);
            if (at < path.len) at += 1;
        }
        if (components != 2) return error.AccessDenied;
        return at;
    }

    fn init(alloc: std.mem.Allocator, path: []const u8) !AccessRoot {
        const end = try rootEnd(path);
        if (!std.unicode.utf8ValidateSlice(path)) return error.AccessDenied;
        if (path[end..].len != 0) try checkChars(path[end..]);
        var parts: Parts = .{ .rest = path[end..], .allow_dotdot = true };
        while (try parts.next()) |_| {}
        // Node-resolved inputs are already absolute. Normalize link targets' dots
        // lexically too; NT relative opens do not interpret "." or "..".
        // Counted storage: std's resolve grows a list and remaps it, so its
        // allocation sequence depends on the Windows heap and path length.
        const storage = try path_alloc.resolve(alloc, &.{path}, true);
        errdefer alloc.free(storage);
        const root_end = try rootEnd(storage);
        var wide: [32768]u16 = undefined;
        const n = std.unicode.utf8ToUtf16Le(&wide, storage[0..root_end]) catch return error.AccessDenied;
        wide[n] = 0;
        // Open the root itself, never an implicitly followed reparse point.
        // No DELETE sharing: it stays pinned through the operation's boundary.
        const handle = CreateFileW(@ptrCast(&wide), dir_walk_access, 3, null, 3, 0x0220_0000, null);
        if (handle == windows.INVALID_HANDLE_VALUE) return rootOpenError(windows.GetLastError());
        return .{ .alloc = alloc, .dir = .{ .handle = handle }, .storage = storage, .rel = storage[root_end..] };
    }

    fn deinit(self: AccessRoot) void {
        self.dir.close(iog.get());
        self.alloc.free(self.storage);
    }
};

pub fn openFilePath(alloc: std.mem.Allocator, path: []const u8, flags: std.Io.Dir.OpenFileOptions, cwd_wall: bool) !std.Io.File {
    const root = try AccessRoot.init(alloc, path);
    defer root.deinit();
    return openFileUnderMode(alloc, root.dir.handle, root.rel, flags, cwd_wall, true);
}

pub fn openFileOpPath(alloc: std.mem.Allocator, path: []const u8, flags: std.Io.Dir.OpenFileOptions, cancel: ?*@import("../tools.zig").CancelSrc, cwd_wall: bool) !FileOp {
    const root = try AccessRoot.init(alloc, path);
    defer root.deinit();
    return openFileOpUnderMode(alloc, root.dir.handle, root.rel, flags, cancel, cwd_wall, true);
}

pub fn createFileOpPathParents(alloc: std.mem.Allocator, path: []const u8, flags: std.Io.Dir.CreateFileOptions, cancel: ?*@import("../tools.zig").CancelSrc, cwd_wall: bool) !FileOp {
    const root = try AccessRoot.init(alloc, path);
    defer root.deinit();
    return createFileOpUnderMode(alloc, root.dir.handle, root.rel, flags, cancel, cwd_wall, true, true);
}

pub fn createFilePathParents(alloc: std.mem.Allocator, path: []const u8, flags: std.Io.Dir.CreateFileOptions, cancel: ?*@import("../tools.zig").CancelSrc, cwd_wall: bool) !std.Io.File {
    const root = try AccessRoot.init(alloc, path);
    defer root.deinit();
    return createFileUnderMode(alloc, root.dir.handle, root.rel, flags, cancel, cwd_wall, true, true);
}

/// Opens the directory `rel` under `root`. A path that names only "." reopens
/// the supplied root, never the process cwd. path_guard maps an empty cwd
/// spelling to "." so it passes through the same checked directory open.
pub fn openDirUnder(alloc: std.mem.Allocator, root: HANDLE, rel: []const u8, opts: std.Io.Dir.OpenOptions) !std.Io.Dir {
    try checkChars(rel);
    var parts: Parts = .{ .rest = rel };
    const list: u32 = if (opts.iterate) FILE_READ_DATA else 0;
    if ((try parts.next()) == null) {
        const h = try openChild(root, "", .{
            .access = dir_walk_access | list,
            .disposition = .OPEN,
            .is_dir = true,
        });
        errdefer windows.CloseHandle(h);
        try rejectCaseSensitiveDirectory(h, .lenient);
        return .{ .handle = h };
    }

    const h = try openUnder(alloc, root, rel, .{
        .access = dir_walk_access | list,
        .disposition = .OPEN,
        .is_dir = true,
    });
    return .{ .handle = h };
}

/// Opens the directory named by the absolute `path` (drive or UNC root, no device namespace) with the
/// same checked walk as the file opens. `cwd_wall` false lets reparse points be followed through the
/// retained, inspected walk, as `openFilePath` does; the root spelling, DOS-device names, characters
/// and the final directory kind are validated either way.
pub fn openDirPath(alloc: std.mem.Allocator, path: []const u8, opts: std.Io.Dir.OpenOptions, cwd_wall: bool) !std.Io.Dir {
    const root = try AccessRoot.init(alloc, path);
    defer root.deinit();
    const list: u32 = if (opts.iterate) FILE_READ_DATA else 0;
    const spec: Spec = .{
        .access = dir_walk_access | list,
        .disposition = .OPEN,
        .is_dir = true,
        .cwd_wall = cwd_wall,
        .allow_root = true,
    };
    var parts: Parts = .{ .rest = root.rel };
    if ((try parts.next()) == null) {
        // The drive or share root itself.
        return .{ .handle = try openChild(root.dir.handle, "", spec) };
    }
    return .{ .handle = try openUnder(alloc, root.dir.handle, root.rel, spec) };
}

/// Opens `name`, one entry that a directory listing reported in `parent`. The
/// walk never enters a reparse point here, so a junction listed as a directory
/// is refused with SymLinkLoop, not opened.
pub fn openSubDirUnder(parent: HANDLE, name: []const u8, opts: std.Io.Dir.OpenOptions) !std.Io.Dir {
    try rejectLink(parent, true);
    try rejectCaseSensitiveDirectory(parent, .lenient);
    try checkName(name);
    const list: u32 = if (opts.iterate) FILE_READ_DATA else 0;
    const h = try openChild(parent, name, .{
        .access = dir_walk_access | list,
        .disposition = .OPEN,
        .is_dir = true,
    });
    return .{ .handle = h };
}

fn applyLock(file: *std.Io.File, lock: std.Io.File.Lock, nonblocking: bool) !void {
    if (lock == .none) return;
    if (!nonblocking) return file.lock(iog.get(), lock);
    const locked = try file.tryLock(iog.get(), lock);
    if (!locked) return error.FlockFailed;
}

/// A mutation keeps this root and every ancestor in PinnedPath open without
/// FILE_SHARE_DELETE. The cwd handle is borrowed only for this relative open.
pub fn pinCwd() !std.Io.Dir {
    // NT does not normalize a single "." component. An empty relative name
    // reopens RootDirectory itself without looking up a process-global path.
    const h = try openChild(iog.cwd().handle, "", .{
        .access = dir_walk_access,
        .disposition = .OPEN,
        .is_dir = true,
    });
    errdefer windows.CloseHandle(h);
    try rejectCaseSensitiveDirectory(h, .strict);
    return .{ .handle = h };
}

pub fn pathAlloc(alloc: std.mem.Allocator, h: HANDLE) ![]u8 {
    var buf: [max_final_units]u16 = undefined;
    var path = try finalPath(h, &buf);
    // Only local DOS drive paths are supported. UNC/device namespaces are not
    // accepted as a different spelling of a confined root.
    if (std.mem.startsWith(u16, path, &.{ '\\', '\\', '?', '\\' })) path = path[4..];
    if (path.len < 3 or path[1] != ':' or path[2] != '\\' or !std.ascii.isAlphabetic(@intCast(path[0]))) return error.UnsupportedFilesystem;
    return std.unicode.utf16LeToUtf8Alloc(alloc, path);
}

/// Windows uses the NT invariant uppercase table, not ASCII or locale folding.
/// The same operation is applied to filesystem paths and policy glob patterns.
pub fn foldPathAlloc(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    const wide = std.unicode.utf8ToUtf16LeAlloc(alloc, path) catch |err| switch (err) {
        error.InvalidUtf8 => return error.AccessDenied,
        else => return err,
    };
    defer alloc.free(wide);
    for (wide) |*unit| unit.* = if (unit.* == '\\') '/' else windows.toUpperWtf16(unit.*);
    return std.unicode.utf16LeToUtf8Alloc(alloc, wide);
}

pub fn relativeAlloc(alloc: std.mem.Allocator, root: []const u8, absolute: []const u8) ![]u8 {
    const rw = try std.unicode.utf8ToUtf16LeAlloc(alloc, root);
    defer alloc.free(rw);
    const pw = std.unicode.utf8ToUtf16LeAlloc(alloc, absolute) catch |err| switch (err) {
        error.InvalidUtf8 => return error.AccessDenied,
        else => return err,
    };
    defer alloc.free(pw);
    for (rw) |*unit| if (unit.* == '/') {
        unit.* = '\\';
    };
    for (pw) |*unit| if (unit.* == '/') {
        unit.* = '\\';
    };
    var root_len = rw.len;
    while (root_len > 0 and rw[root_len - 1] == '\\') root_len -= 1;
    if (pw.len <= root_len or pw[root_len] != '\\' or !windows.eqlIgnoreCaseWtf16(rw[0..root_len], pw[0..root_len])) return error.AccessDenied;
    return std.unicode.utf16LeToUtf8Alloc(alloc, pw[root_len + 1 ..]);
}

pub fn normalizeAlloc(alloc: std.mem.Allocator, root: []const u8, path: []const u8) ![]u8 {
    if (path.len == 0 or !std.unicode.utf8ValidateSlice(path)) return error.AccessDenied;
    const absolute = path.len >= 3 and std.ascii.isAlphabetic(path[0]) and path[1] == ':' and isSep(path[2]);
    const relative = if (absolute) try relativeAlloc(alloc, root, path) else try alloc.dupe(u8, path);
    defer alloc.free(relative);
    try checkChars(relative);
    var parts: Parts = .{ .rest = relative };
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    while (try parts.next()) |part| {
        if (out.items.len != 0) try out.append(alloc, '/');
        try out.appendSlice(alloc, part);
    }
    if (out.items.len == 0) return error.AccessDenied;
    return out.toOwnedSlice(alloc);
}

/// Opened ancestors are retained until deinit, including those preceding the
/// immediate parent. All allocations and name validation precede mkdir/staging.
pub const PinnedPath = struct {
    alloc: std.mem.Allocator,
    root: HANDLE,
    rel: []const u8,
    parts: [][]const u8,
    dirs: []HANDLE,
    created: []bool,
    count: usize = 0,
    check_under: bool = true,

    pub fn init(alloc: std.mem.Allocator, root: HANDLE, rel: []const u8) !PinnedPath {
        return initWith(alloc, root, rel, false);
    }

    fn initWith(alloc: std.mem.Allocator, root: HANDLE, rel: []const u8, existing: bool) !PinnedPath {
        try checkChars(rel);
        var names: std.ArrayListUnmanaged([]const u8) = .empty;
        errdefer names.deinit(alloc);
        var parts: Parts = .{ .rest = rel, .strict = existing };
        while (try parts.next()) |part| try names.append(alloc, part);
        if (names.items.len == 0) return error.AccessDenied;
        const buffers = blk: {
            const owned_names = try names.toOwnedSlice(alloc);
            errdefer alloc.free(owned_names);
            const dirs = try alloc.alloc(HANDLE, owned_names.len - 1);
            errdefer alloc.free(dirs);
            const created = try alloc.alloc(bool, dirs.len);
            break :blk .{ owned_names, dirs, created };
        };
        const owned_names = buffers[0];
        const dirs = buffers[1];
        const created = buffers[2];
        @memset(created, false);
        var self: PinnedPath = .{ .alloc = alloc, .root = root, .rel = rel, .parts = owned_names, .dirs = dirs, .created = created, .check_under = !existing };
        errdefer self.deinit();
        while (self.count < self.dirs.len) {
            const h = openChild(self.parent(), self.parts[self.count], .{ .access = dir_walk_access, .disposition = .OPEN, .is_dir = true }) catch |err| switch (err) {
                error.FileNotFound => break,
                else => return err,
            };
            self.dirs[self.count] = h;
            self.count += 1;
            if (self.check_under) try verifyUnder(root, h);
            try rejectCaseSensitiveDirectory(h, .strict);
        }
        return self;
    }

    pub fn deinit(self: *PinnedPath) void {
        while (self.count > 0) {
            self.count -= 1;
            windows.CloseHandle(self.dirs[self.count]);
        }
        self.alloc.free(self.parts);
        self.alloc.free(self.dirs);
        self.alloc.free(self.created);
        self.* = undefined;
    }

    pub fn parent(self: *const PinnedPath) HANDLE {
        return if (self.count == 0) self.root else self.dirs[self.count - 1];
    }

    pub fn leaf(self: *const PinnedPath) []const u8 {
        return self.parts[self.parts.len - 1];
    }

    pub fn complete(self: *const PinnedPath) bool {
        return self.count == self.dirs.len;
    }

    pub fn recheck(self: *const PinnedPath) !void {
        try rejectLink(self.root, true);
        try rejectCaseSensitiveDirectory(self.root, .strict);
        for (self.dirs[0..self.count]) |h| {
            try rejectLink(h, true);
            if (self.check_under) try verifyUnder(self.root, h);
            try rejectCaseSensitiveDirectory(h, .strict);
        }
    }

    pub fn openLeaf(self: *const PinnedPath, access: u32) !std.Io.File {
        if (!self.complete()) return error.FileNotFound;
        const h = try openChild(self.parent(), self.leaf(), .{ .access = access | FILE_READ_ATTRIBUTES | SYNCHRONIZE, .disposition = .OPEN, .is_dir = false });
        errdefer windows.CloseHandle(h);
        try verifyUnder(self.root, h);
        return .{ .handle = h, .flags = .{ .nonblocking = false } };
    }

    pub fn readFile(self: *const PinnedPath) !std.Io.File {
        return self.openLeaf(FILE_READ_DATA);
    }

    pub fn deleteFile(self: *const PinnedPath) !std.Io.File {
        return self.openLeaf(0x0001_0000); // DELETE, retained through unlink.
    }

    pub fn canonicalAlloc(self: *const PinnedPath) ![]u8 {
        if (self.complete()) {
            const file = self.openLeaf(0) catch |err| switch (err) {
                error.FileNotFound => return self.unopenedAlloc(),
                else => return err,
            };
            defer file.close(iog.get());
            return pathAlloc(self.alloc, file.handle);
        }
        return self.unopenedAlloc();
    }

    fn unopenedAlloc(self: *const PinnedPath) ![]u8 {
        const prefix = try pathAlloc(self.alloc, self.parent());
        defer self.alloc.free(prefix);
        var out: std.ArrayListUnmanaged(u8) = .empty;
        errdefer out.deinit(self.alloc);
        try out.appendSlice(self.alloc, prefix);
        for (self.parts[self.count..]) |part| {
            if (out.items.len > 0 and !isSep(out.items[out.items.len - 1])) try out.append(self.alloc, '/');
            try out.appendSlice(self.alloc, part);
        }
        return out.toOwnedSlice(self.alloc);
    }

    pub fn extend(self: *PinnedPath) !void {
        std.debug.assert(!self.complete());
        var made = true;
        const h = openChild(self.parent(), self.parts[self.count], .{ .access = dir_walk_access | 0x0001_0000, .disposition = .CREATE, .is_dir = true, .check_link = false }) catch |err| switch (err) {
            error.PathAlreadyExists => blk: {
                made = false;
                break :blk try openChild(self.parent(), self.parts[self.count], .{ .access = dir_walk_access, .disposition = .OPEN, .is_dir = true });
            },
            else => return err,
        };
        self.dirs[self.count] = h;
        self.created[self.count] = made;
        self.count += 1;
        try rejectLink(h, true);
        try rejectCaseSensitiveDirectory(h, .strict);
        try verifyUnder(self.root, h);
    }

    pub const CleanupError = struct { index: usize, err: anyerror };

    /// Reverse cleanup uses only the retained directory handles. Failure is
    /// returned explicitly; callers retain the path before freeing this walk.
    pub fn rollback(self: *PinnedPath) ?CleanupError {
        var failure: ?CleanupError = null;
        while (self.count > 0) {
            self.count -= 1;
            const h = self.dirs[self.count];
            if (self.created[self.count]) {
                unlinkHandle(h) catch |err| {
                    if (failure == null) failure = .{ .index = self.count, .err = err };
                };
            }
            windows.CloseHandle(h);
        }
        return failure;
    }

    pub fn parentPrefix(self: *const PinnedPath, index: usize) []const u8 {
        const last = self.parts[index];
        const end = @intFromPtr(last.ptr) - @intFromPtr(self.rel.ptr) + last.len;
        return self.rel[0..end];
    }

    pub fn stage(self: *const PinnedPath, name: []const u8) !std.Io.File {
        std.debug.assert(self.complete());
        try checkName(name);
        const h = try openChild(self.parent(), name, .{
            .access = FILE_WRITE_DATA | FILE_READ_ATTRIBUTES | 0x0100 | SYNCHRONIZE | 0x0001_0000 | 0x0002_0000 | 0x0004_0000,
            .disposition = .CREATE,
            .is_dir = false,
            .check_link = false,
            .no_sharing = true,
        });
        // No fallible work after exclusive creation: the adapter now owns this
        // handle and must unlink it on every failure before publication.
        return .{ .handle = h, .flags = .{ .nonblocking = false } };
    }

    pub fn publish(self: *const PinnedPath, staged: std.Io.File, replace: bool) !void {
        try self.recheck();
        try rejectLink(staged.handle, false);
        try verifyUnder(self.root, staged.handle);
        var wide_buf: [max_name_bytes]u16 = undefined;
        const len = try std.unicode.utf8ToUtf16Le(&wide_buf, self.leaf());
        var info: windows.FILE.RENAME_INFORMATION = .init(.{
            .RootDirectory = self.parent(),
            .FileName = wide_buf[0..len],
            .Flags = .{ .REPLACE_IF_EXISTS = replace, .POSIX_SEMANTICS = true },
        });
        const buf = info.toBuffer();
        var iosb: windows.IO_STATUS_BLOCK = undefined;
        try mutationStatus(windows.ntdll.NtSetInformationFile(staged.handle, &iosb, buf.ptr, @intCast(buf.len), .RenameEx));
    }
};

pub fn unlinkHandle(handle: HANDLE) !void {
    var iosb: windows.IO_STATUS_BLOCK = undefined;
    var info: windows.FILE.DISPOSITION.INFORMATION.EX = .{ .Flags = .{ .DELETE = true, .POSIX_SEMANTICS = true } };
    try mutationStatus(windows.ntdll.NtSetInformationFile(handle, &iosb, &info, @sizeOf(@TypeOf(info)), .DispositionEx));
}

pub fn checkFile(root: HANDLE, file: std.Io.File) !void {
    try rejectLink(file.handle, false);
    try verifyUnder(root, file.handle);
}

/// Replacement preserves the original owner and DACL, including its inheritance
/// protection bit. A different owner from the new caller-owned file is rejected
/// rather than requesting restore privileges or broadening the security model.
pub const FileProtection = struct {
    descriptor: *anyopaque,
    owner: ?*anyopaque,
    dacl: ?*anyopaque,
    protected_dacl: bool,
    info: ByHandleInfo,

    pub fn capture(handle: HANDLE) !FileProtection {
        var info: ByHandleInfo = undefined;
        if (GetFileInformationByHandle(handle, &info) == 0) return error.AccessDenied;
        if ((info.dwFileAttributes & 1) != 0) return error.AccessDenied;
        // Safe basic attributes: archive, hidden, system, normal, not-indexed.
        // Encrypted/compressed/sparse/integrity/cloud/reparse and unknown bits
        // cannot be copied by a basic replacement and are explicitly refused.
        if ((info.dwFileAttributes & ~@as(u32, 0x0000_20a6)) != 0) return error.UnsupportedFileProtection;
        try rejectUncopiedMetadata(handle);
        var owner: ?*anyopaque = null;
        var dacl: ?*anyopaque = null;
        var descriptor: ?*anyopaque = null;
        if (GetSecurityInfo(handle, 1, 0x5, &owner, null, &dacl, null, &descriptor) != 0) return error.UnsupportedFileProtection;
        const sd = descriptor orelse return error.UnsupportedFileProtection;
        errdefer _ = LocalFree(sd);
        var control: u16 = undefined;
        var revision: u32 = undefined;
        if (GetSecurityDescriptorControl(sd, &control, &revision) == 0) return error.UnsupportedFileProtection;
        return .{ .descriptor = sd, .owner = owner, .dacl = dacl, .protected_dacl = (control & 0x1000) != 0, .info = info };
    }

    pub fn deinit(self: *FileProtection) void {
        _ = LocalFree(self.descriptor);
        self.* = undefined;
    }

    pub fn acl(self: *const FileProtection) []const u8 {
        const p: [*]const u8 = @ptrCast(self.dacl orelse return &.{});
        const len = std.mem.readInt(u16, p[2..4], .little);
        return p[0..len];
    }

    pub fn sameOwner(self: *const FileProtection, other: *const FileProtection) bool {
        if (self.owner == null or other.owner == null) return self.owner == other.owner;
        return EqualSid(self.owner.?, other.owner.?) != 0;
    }

    pub fn verify(self: *const FileProtection, handle: HANDLE) !void {
        var latest = try capture(handle);
        defer latest.deinit();
        if (self.info.dwVolumeSerialNumber != latest.info.dwVolumeSerialNumber or self.info.nFileIndexHigh != latest.info.nFileIndexHigh or self.info.nFileIndexLow != latest.info.nFileIndexLow or self.info.dwFileAttributes != latest.info.dwFileAttributes or self.protected_dacl != latest.protected_dacl or !self.sameOwner(&latest) or !std.mem.eql(u8, self.acl(), latest.acl())) return error.ConcurrentModification;
    }

    pub fn apply(self: *const FileProtection, staged: std.Io.File) !void {
        var current = try capture(staged.handle);
        defer current.deinit();
        if (!self.sameOwner(&current)) return error.UnsupportedSecurityOwner;
        const inheritance: u32 = if (self.protected_dacl) 0x8000_0000 else 0x2000_0000;
        if (SetSecurityInfo(staged.handle, 1, 0x4 | inheritance, null, null, self.dacl, null) != 0) return error.UnsupportedFileProtection;
        var info: windows.FILE.BASIC_INFORMATION = std.mem.zeroes(windows.FILE.BASIC_INFORMATION);
        // Archive remains set for changed contents; timestamps stay at their new
        // write values instead of disguising a content change as the old file.
        info.FileAttributes = @bitCast((self.info.dwFileAttributes & 0x2006) | @as(u32, 0x20));
        var iosb: windows.IO_STATUS_BLOCK = undefined;
        try mutationStatus(windows.ntdll.NtSetInformationFile(staged.handle, &iosb, &info, @sizeOf(@TypeOf(info)), .Basic));
        // Setting an unprotected ACL can incorporate the current parent's
        // inherited entries. Refuse any resulting permissions change before
        // the stage receives replacement bytes.
        var applied = try capture(staged.handle);
        defer applied.deinit();
        if (!self.sameOwner(&applied) or self.protected_dacl != applied.protected_dacl or !std.mem.eql(u8, self.acl(), applied.acl())) return error.UnsupportedFileProtection;
    }
};

/// Basic replacement cannot preserve NTFS named streams or extended attributes.
/// Refuse them before staging instead of silently discarding their contents.
fn rejectUncopiedMetadata(handle: HANDLE) !void {
    var iosb: windows.IO_STATUS_BLOCK = undefined;
    var ea: extern struct { size: u32 } = undefined;
    if (windows.ntdll.NtQueryInformationFile(handle, &iosb, &ea, @sizeOf(@TypeOf(ea)), .Ea) != .SUCCESS or ea.size != 0) return error.UnsupportedFileProtection;

    // FILE_STREAM_INFORMATION: two u32 fields, two i64 fields, then a UTF-16
    // name measured in bytes. A single unnamed data stream is the only
    // metadata shape that this adapter can reproduce. Overflow also refuses.
    var streams: [512]u8 align(8) = undefined;
    if (windows.ntdll.NtQueryInformationFile(handle, &iosb, &streams, streams.len, .Stream) != .SUCCESS) return error.UnsupportedFileProtection;
    const default_name = [_]u16{ ':', ':', '$', 'D', 'A', 'T', 'A' };
    const name_bytes = std.mem.sliceAsBytes(default_name[0..]);
    if (iosb.Information < 24 + name_bytes.len or iosb.Information > streams.len or std.mem.readInt(u32, streams[0..4], .little) != 0 or std.mem.readInt(u32, streams[4..8], .little) != name_bytes.len or !std.mem.eql(u8, streams[24..][0..name_bytes.len], name_bytes)) return error.UnsupportedFileProtection;
}

fn mutationStatus(status: windows.NTSTATUS) !void {
    return switch (status) {
        .SUCCESS => {},
        .ACCESS_DENIED, .CANNOT_DELETE => error.AccessDenied,
        .SHARING_VIOLATION, .DELETE_PENDING => error.FileBusy,
        .OBJECT_NAME_COLLISION => error.PathAlreadyExists,
        .OBJECT_NAME_NOT_FOUND, .OBJECT_PATH_NOT_FOUND, .NO_SUCH_FILE => error.FileNotFound,
        .DIRECTORY_NOT_EMPTY => error.DirNotEmpty,
        .INVALID_PARAMETER, .INVALID_INFO_CLASS, .NOT_SUPPORTED, .NOT_IMPLEMENTED => error.UnsupportedFilesystem,
        .DISK_FULL => error.NoSpaceLeft,
        else => windows.unexpectedStatus(status),
    };
}

/// Whether a directory compares names case sensitively is an NTFS per-directory switch (Windows 10 1803 and
/// later), read with FileCaseSensitiveInformation. The guard refuses a directory with the switch on, in every
/// mode and on every volume: the path policy and the root checks fold case (foldPathAlloc, relUnderRoot,
/// verifyUnder), and in a case-sensitive directory "A" and "a" are two objects that the fold treats as one.
///
/// A filesystem without the switch answers the query with an "unsupported" status instead of a flag. Measured
/// on a Windows 11 23H2 host: STATUS_INVALID_PARAMETER (0xC000000D) on exFAT and on FAT32, and
/// STATUS_NOT_SUPPORTED (0xC00000BB) over an SMB share; ReFS and Dev Drive are expected to answer likewise
/// but were not measured. FAT and exFAT are always case-insensitive and case-preserving, and a redirector has
/// no switch to report, so none of them holds a case-sensitive directory that the fold could mistake for a
/// case-insensitive one: "unsupported" means "not case-sensitive". `.lenient` reads it that way, so reads and
/// Pi's mutations work on such a volume, as Pi's do (core/tools/write.js:45-48 is a recursive mkdir and a
/// writeFile; Node never asks the question). A status that is not
/// "unsupported" (access denied, a vanished object, any other failure) is never read as "no switch".
///
/// `.strict` keeps what the base had for native `write` (pinCwd, PinnedPath, ExistingPath): the answer must
/// exist, so an unsupported one is UnsupportedFilesystem. A server with case-sensitive names behind an SMB
/// share (Samba, a case-sensitive directory on a Windows server) reports the same unsupported status and
/// cannot be told apart from a case-insensitive one. Lenient mode accepts such a share; native write, whose
/// guarantee is the tight one, does not.
const CaseInfo = enum { strict, lenient };

/// What the answer (`status`, and `flags` when it succeeded) means for a directory.
fn caseVerdict(status: windows.NTSTATUS, flags: u32, mode: CaseInfo) !void {
    switch (status) {
        .SUCCESS => if (flags != 0) return error.UnsupportedCaseSensitiveDirectory,
        .INVALID_PARAMETER, .INVALID_INFO_CLASS, .NOT_SUPPORTED, .NOT_IMPLEMENTED => if (mode == .strict) return error.UnsupportedFilesystem,
        else => try mutationStatus(status),
    }
}

fn rejectCaseSensitiveDirectory(handle: HANDLE, mode: CaseInfo) !void {
    var info: extern struct { flags: u32 } = .{ .flags = 0 };
    var iosb: windows.IO_STATUS_BLOCK = undefined;
    const status = windows.ntdll.NtQueryInformationFile(handle, &iosb, &info, @sizeOf(@TypeOf(info)), .CaseSensitive);
    return caseVerdict(status, info.flags, mode);
}

test "c05b-r5-q2 case-sensitivity answers: unsupported means not case-sensitive except for native write" {
    // Statuses measured on buildbox (Windows 11 23H2): exFAT and FAT32 0xC000000D, an SMB loopback share 0xC00000BB.
    const Row = struct { name: []const u8, status: u32, flags: u32 = 0 };
    const rows = [_]Row{
        .{ .name = "NTFS flag off", .status = 0 },
        .{ .name = "NTFS flag on", .status = 0, .flags = 1 },
        .{ .name = "exFAT/FAT32 invalid parameter", .status = 0xC000000D },
        .{ .name = "SMB not supported", .status = 0xC00000BB },
        .{ .name = "invalid info class", .status = 0xC0000003 },
        .{ .name = "not implemented", .status = 0xC0000002 },
        .{ .name = "access denied", .status = 0xC0000022 },
        .{ .name = "name not found", .status = 0xC0000034 },
    };
    var report: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer report.deinit();
    for (rows) |row| {
        const status: windows.NTSTATUS = @enumFromInt(row.status);
        try report.writer.print("{s}:", .{row.name});
        for ([_]CaseInfo{ .strict, .lenient }) |mode| {
            const verdict = if (caseVerdict(status, row.flags, mode)) |_| "allowed" else |err| @errorName(err);
            try report.writer.print(" {s}={s}", .{ @tagName(mode), verdict });
        }
        try report.writer.writeByte('\n');
    }
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "NTFS flag off: strict=allowed lenient=allowed
        \\NTFS flag on: strict=UnsupportedCaseSensitiveDirectory lenient=UnsupportedCaseSensitiveDirectory
        \\exFAT/FAT32 invalid parameter: strict=UnsupportedFilesystem lenient=allowed
        \\SMB not supported: strict=UnsupportedFilesystem lenient=allowed
        \\invalid info class: strict=UnsupportedFilesystem lenient=allowed
        \\not implemented: strict=UnsupportedFilesystem lenient=allowed
        \\access denied: strict=AccessDenied lenient=AccessDenied
        \\name not found: strict=FileNotFound lenient=FileNotFound
        \\"
    ).expectEqual(report.written());
}

/// Attribute bits that say what a frame IS: a directory, a reparse point. Every other bit changes under a
/// handle that stays valid and says nothing about which object it is: a write sets ARCHIVE, a backup run
/// clears it, the indexer sets NOT_CONTENT_INDEXED, an administrator sets HIDDEN.
const frame_kind_mask: u32 = 0x0010 | FILE_ATTRIBUTE_REPARSE_POINT;

/// True while `now` is still the object `before` described: same volume and file index (the identity of
/// an open handle) and the same kind. A hard link is rechecked separately, by its link count.
fn sameFrame(before: ByHandleInfo, now: ByHandleInfo) bool {
    return before.dwVolumeSerialNumber == now.dwVolumeSerialNumber and
        before.nFileIndexHigh == now.nFileIndexHigh and before.nFileIndexLow == now.nFileIndexLow and
        (before.dwFileAttributes ^ now.dwFileAttributes) & frame_kind_mask == 0;
}

test "c05b-r5-q1 recheck compares identity and kind, not every attribute" {
    const base: ByHandleInfo = .{
        .dwFileAttributes = 0x20, // ARCHIVE
        .ftCreationTime = .{ 0, 0 },
        .ftLastAccessTime = .{ 0, 0 },
        .ftLastWriteTime = .{ 0, 0 },
        .dwVolumeSerialNumber = 7,
        .nFileSizeHigh = 0,
        .nFileSizeLow = 0,
        .nNumberOfLinks = 1,
        .nFileIndexHigh = 1,
        .nFileIndexLow = 2,
    };
    var report: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer report.deinit();
    const rows = [_]struct { name: []const u8, attributes: ?u32 = null, serial: ?u32 = null, high: ?u32 = null, low: ?u32 = null }{
        .{ .name = "same" },
        .{ .name = "archive cleared", .attributes = 0x80 },
        .{ .name = "hidden and not-indexed instead of archive", .attributes = 0x2 | 0x2000 },
        .{ .name = "read-only compressed archive", .attributes = 0x1 | 0x800 | 0x20 },
        .{ .name = "became a directory", .attributes = 0x20 | 0x10 },
        .{ .name = "became a reparse point", .attributes = 0x20 | 0x400 },
        .{ .name = "other volume serial", .serial = 8 },
        .{ .name = "other index high", .high = 9 },
        .{ .name = "other index low", .low = 9 },
    };
    for (rows) |row| {
        var now = base;
        if (row.attributes) |value| now.dwFileAttributes = value;
        if (row.serial) |value| now.dwVolumeSerialNumber = value;
        if (row.high) |value| now.nFileIndexHigh = value;
        if (row.low) |value| now.nFileIndexLow = value;
        try report.writer.print("{s}: {s}\n", .{ row.name, if (sameFrame(base, now)) "same" else "different" });
    }
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "same: same
        \\archive cleared: same
        \\hidden and not-indexed instead of archive: same
        \\read-only compressed archive: same
        \\became a directory: different
        \\became a reparse point: different
        \\other volume serial: different
        \\other index high: different
        \\other index low: different
        \\"
    ).expectEqual(report.written());
}

/// An operation owns every source spelling, target root and traversed directory.
/// In particular, following a link never releases its spelling handle, and the
/// reparse budget belongs to the operation, not to a recursive branch.
const RetainedWalk = struct {
    const Frame = struct {
        handle: HANDLE,
        info: ByHandleInfo,
        path: []u16,
        parent: ?usize,
        link: ?ReparseSnapshot,
        owned: bool = true,
    };

    alloc: std.mem.Allocator,
    frames: std.ArrayListUnmanaged(Frame) = .empty,
    spec: Spec,
    rel: []u8,
    leaf: usize = undefined,
    reparses: usize = 0,

    fn init(alloc: std.mem.Allocator, root: HANDLE, rel: []const u8, spec: Spec) !RetainedWalk {
        if (rel.len > 32767) return error.AccessDenied;
        var self: RetainedWalk = .{ .alloc = alloc, .spec = spec, .rel = try alloc.dupe(u8, rel) };
        errdefer self.deinit();
        try self.checkCancelled();
        // The root frame plus one per component (at least the empty leaf).
        var frames_needed: usize = 1;
        if (rel.len == 0) {
            if (!spec.allow_root) return error.FileNotFound;
            frames_needed += 1;
        } else {
            try checkChars(rel);
            // Validate the entire spelling before mkdir or creation can occur.
            var checked: Parts = .{ .rest = rel };
            while (try checked.next()) |_| frames_needed += 1;
        }
        // Exact when no link is followed: one allocation sized by the validated
        // spelling, not growth by path depth. followLink() retains the target
        // root and its components too, and those appends may grow the list;
        // each append is allocation-failure clean (retain owns the handle).
        self.frames = try .initCapacity(alloc, frames_needed);
        // Borrowing a cwd handle is not a pin: reopen the root without DELETE
        // sharing and retain it even if the caller's handle permits renames.
        const h = try openChild(root, "", .{
            .access = dir_walk_access,
            .disposition = .OPEN,
            .is_dir = true,
            .cwd_wall = spec.cwd_wall,
            .check_link = false,
        });
        _ = try self.retain(h, true, null, false);
        self.leaf = try self.walkFrom(0, rel, spec);
        return self;
    }

    fn deinit(self: *RetainedWalk) void {
        var n = self.frames.items.len;
        while (n != 0) {
            n -= 1;
            const frame = &self.frames.items[n];
            if (frame.owned) windows.CloseHandle(frame.handle);
            self.alloc.free(frame.path);
            if (frame.link) |link| link.deinit(self.alloc);
        }
        self.frames.deinit(self.alloc);
        self.alloc.free(self.rel);
        self.* = undefined;
    }

    fn checkCancelled(self: *const RetainedWalk) !void {
        if (self.spec.cancel) |c| if (c.isCanceled()) return error.Cancelled;
    }

    /// Takes ownership on success AND error, including allocation failures.
    fn retain(self: *RetainedWalk, h: HANDLE, is_dir: bool, parent: ?usize, allow_link: bool) !usize {
        errdefer windows.CloseHandle(h);
        var info: ByHandleInfo = undefined;
        if (GetFileInformationByHandle(h, &info) == 0) return error.AccessDenied;
        if (((info.dwFileAttributes & 0x0010) != 0) != is_dir) {
            return if (is_dir) error.NotDir else error.IsDir;
        }
        if (!is_dir and info.nNumberOfLinks != 1) return error.AccessDenied;
        if (is_dir) try rejectCaseSensitiveDirectory(h, self.spec.case);
        var link: ?ReparseSnapshot = null;
        errdefer if (link) |snapshot| snapshot.deinit(self.alloc);
        if ((info.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0) {
            if (self.spec.cwd_wall or !allow_link) return error.SymLinkLoop;
            if (self.reparses >= 32) return error.SymLinkLoop;
            self.reparses += 1;
            link = try readReparseSnapshot(self.alloc, h);
        }
        if (parent) |index| {
            if (self.spec.mutation) try verifyVolume(self.frames.items[index].handle, h);
            if (self.spec.cwd_wall) try verifyUnder(self.frames.items[0].handle, h);
        }
        var buf: [max_final_units]u16 = undefined;
        const path = try self.alloc.dupe(u16, try finalPath(h, &buf));
        errdefer self.alloc.free(path);
        const index = self.frames.items.len;
        try self.frames.append(self.alloc, .{ .handle = h, .info = info, .path = path, .parent = parent, .link = link });
        return index;
    }

    fn walkFrom(self: *RetainedWalk, root: usize, rel: []const u8, spec: Spec) anyerror!usize {
        if (rel.len == 0) {
            if (!spec.allow_root) return error.FileNotFound;
            // Only AccessRoot-validated drive/UNC roots may use the empty NT
            // relative name. A file open reports IsDir, not AccessDenied.
            return self.openEntry(root, "", spec);
        }
        try checkChars(rel);
        var parts: Parts = .{ .rest = rel };
        var name = (try parts.next()) orelse return error.FileNotFound;
        var parent = root;
        while (try parts.next()) |next| {
            parent = try self.openEntry(parent, name, .{
                .access = dir_walk_access,
                .disposition = if (spec.make_parents) .OPEN_IF else .OPEN,
                .is_dir = true,
                .cwd_wall = spec.cwd_wall,
                .mutation = spec.mutation,
            });
            name = next;
        }
        return self.openEntry(parent, name, spec);
    }

    fn openEntry(self: *RetainedWalk, parent: usize, name: []const u8, spec: Spec) anyerror!usize {
        try self.checkCancelled();
        var raw = spec;
        raw.check_link = false; // retain() inspects; the kernel must not follow.
        const h = try openChild(self.frames.items[parent].handle, name, raw);
        const index = try self.retain(h, spec.is_dir, parent, true);
        if (self.frames.items[index].link != null) return self.followLink(parent, index, spec);
        return index;
    }

    fn followLink(self: *RetainedWalk, parent: usize, index: usize, spec: Spec) anyerror!usize {
        // Copy slices, not a pointer into frames: subsequent appends may move it.
        const target = self.frames.items[index].link.?.target;
        const absolute = if (target.relative) blk: {
            try checkChars(target.path);
            var checked: Parts = .{ .rest = target.path, .allow_dotdot = true };
            while (try checked.next()) |_| {}
            var buf: [max_final_units]u16 = undefined;
            const wide = try finalPath(self.frames.items[parent].handle, &buf);
            const utf8 = try std.unicode.utf16LeToUtf8Alloc(self.alloc, wide);
            defer self.alloc.free(utf8);
            const dos = try dosPath(self.alloc, utf8);
            defer self.alloc.free(dos);
            break :blk try path_alloc.resolve(self.alloc, &.{ dos, target.path }, true);
        } else try dosPath(self.alloc, target.path);
        defer self.alloc.free(absolute);
        try self.checkCancelled();
        const target_root = try AccessRoot.init(self.alloc, absolute);
        // retain() owns the handle even on error. Storage is needed only until
        // this recursive walk finishes, not by the retained handle snapshots.
        defer self.alloc.free(target_root.storage);
        const root = try self.retain(target_root.dir.handle, true, index, false);
        var next = spec;
        next.disposition = .OPEN; // dangling links must never create targets
        next.make_parents = false;
        next.allow_root = true; // AccessRoot validated even an empty target rel
        return self.walkFrom(root, target_root.rel, next);
    }

    fn recheck(self: *const RetainedWalk) !void {
        for (self.frames.items, 0..) |frame, index| {
            var info: ByHandleInfo = undefined;
            if (GetFileInformationByHandle(frame.handle, &info) == 0) return error.AccessDenied;
            if (!sameFrame(frame.info, info)) return error.AccessDenied;
            const is_dir = (info.dwFileAttributes & 0x0010) != 0;
            if (is_dir) {
                try rejectCaseSensitiveDirectory(frame.handle, self.spec.case);
            } else if (info.nNumberOfLinks != 1) return error.AccessDenied;
            if (frame.link) |before| {
                const after = try readReparseSnapshot(self.alloc, frame.handle);
                defer after.deinit(self.alloc);
                if (!std.mem.eql(u8, before.bytes, after.bytes) or before.target.relative != after.target.relative or
                    !std.mem.eql(u8, before.target.path, after.target.path)) return error.AccessDenied;
            } else if ((info.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0) return error.AccessDenied;
            var buf: [max_final_units]u16 = undefined;
            if (!std.mem.eql(u16, frame.path, try finalPath(frame.handle, &buf))) return error.AccessDenied;
            if (frame.parent) |parent| {
                if (self.spec.mutation) try verifyVolume(self.frames.items[parent].handle, frame.handle);
                if (self.spec.cwd_wall) try verifyUnder(self.frames.items[0].handle, frame.handle);
            } else if (index != 0) return error.RetainedWalkCorrupt; // only the root frame has no parent
        }
    }

    /// The leaf, locked as asked and rechecked after the race hook. Truncation is not done here: it belongs
    /// to FileOp.beforeWrite(), behind the last recheck and cancel sample.
    fn checkedFile(self: *RetainedWalk, lock: std.Io.File.Lock, nonblocking: bool) !std.Io.File {
        var file: std.Io.File = .{ .handle = self.frames.items[self.leaf].handle, .flags = .{ .nonblocking = false } };
        try applyLock(&file, lock, nonblocking);
        try pg.afterOpen(.{ .handle = self.frames.items[0].handle }, self.rel);
        try self.recheck();
        try self.checkCancelled();
        return file;
    }

    fn finishFile(self: *RetainedWalk, lock: std.Io.File.Lock, nonblocking: bool) !std.Io.File {
        const file = try self.checkedFile(lock, nonblocking);
        self.frames.items[self.leaf].owned = false;
        return file;
    }
};

const ReparseSnapshot = struct {
    bytes: []u8,
    target: LinkTarget,

    fn deinit(self: ReparseSnapshot, alloc: std.mem.Allocator) void {
        alloc.free(self.target.path);
        alloc.free(self.bytes);
    }
};

fn readReparseSnapshot(alloc: std.mem.Allocator, link: HANDLE) !ReparseSnapshot {
    var data: [16384]u8 = undefined; // MAXIMUM_REPARSE_DATA_BUFFER_SIZE
    var n: u32 = 0;
    if (DeviceIoControl(link, 0x000900A8, null, 0, &data, data.len, &n, null) == 0 or n > data.len) return error.AccessDenied;
    const bytes = try alloc.dupe(u8, data[0..n]);
    errdefer alloc.free(bytes);
    return .{ .bytes = bytes, .target = try reparseTarget(alloc, bytes) };
}

fn openUnder(alloc: std.mem.Allocator, root: HANDLE, rel: []const u8, leaf: Spec) !HANDLE {
    var walk = try RetainedWalk.init(alloc, root, rel, leaf);
    defer walk.deinit();
    return (try walk.finishFile(.none, false)).handle;
}

/// Opens one component relative to `parent` and checks the object it opened.
fn openChild(parent: HANDLE, name: []const u8, spec: Spec) !HANDLE {
    var wide_buf: [max_name_bytes]u16 = undefined;
    const n = std.unicode.utf8ToUtf16Le(&wide_buf, name) catch return error.AccessDenied;
    var uni = windows.UNICODE_STRING.init(wide_buf[0..n]);
    const attr: windows.OBJECT.ATTRIBUTES = .{
        .RootDirectory = parent,
        .ObjectName = &uni,
        .Attributes = .{ .DONT_REPARSE = spec.cwd_wall },
    };

    var iosb: windows.IO_STATUS_BLOCK = undefined;
    var h: HANDLE = undefined;
    const status = windows.ntdll.NtCreateFile(
        &h,
        @bitCast(spec.access),
        &attr,
        &iosb,
        null,
        .{ .NORMAL = true },
        if (spec.no_sharing) .{} else .{ .READ = true, .WRITE = spec.share != .read, .DELETE = spec.share == .snapshot },
        spec.disposition,
        .{
            .DIRECTORY_FILE = spec.is_dir,
            .NON_DIRECTORY_FILE = !spec.is_dir,
            .IO = .SYNCHRONOUS_NONALERT,
            .OPEN_REPARSE_POINT = true,
        },
        null,
        0,
    );
    switch (status) {
        .SUCCESS => {},
        .OBJECT_NAME_NOT_FOUND, .OBJECT_PATH_NOT_FOUND, .NO_SUCH_FILE => return error.FileNotFound,
        .OBJECT_NAME_COLLISION => return error.PathAlreadyExists,
        .NOT_A_DIRECTORY => return error.NotDir,
        .FILE_IS_A_DIRECTORY => return error.IsDir,
        .ACCESS_DENIED, .OBJECT_NAME_INVALID => return error.AccessDenied,
        .SHARING_VIOLATION => return error.FileBusy,
        else => {
            if (@backingInt(status) == STATUS_REPARSE_POINT_ENCOUNTERED) return error.AccessDenied;
            return windows.unexpectedStatus(status);
        },
    }
    errdefer windows.CloseHandle(h);
    // The retained walker inspects raw handles itself. Never follow here: that
    // would discard source frames and reset the operation-wide reparse budget.
    if (spec.check_link) {
        try rejectLink(h, spec.is_dir);
        if (spec.is_dir) try rejectCaseSensitiveDirectory(h, spec.case);
    }
    return h;
}

fn dosPath(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    if (!std.mem.startsWith(u8, path, "\\??\\") and !std.mem.startsWith(u8, path, "\\\\?\\")) return error.AccessDenied;
    const body = path[4..];
    if (body.len >= 4 and std.ascii.eqlIgnoreCase(body[0..4], "UNC\\")) return std.fmt.allocPrint(alloc, "\\\\{s}", .{body[4..]});
    if (body.len < 3 or !std.ascii.isAlphabetic(body[0]) or body[1] != ':' or !isSep(body[2])) return error.AccessDenied;
    return alloc.dupe(u8, body);
}

/// Handle identities, not drive letters: a direct D: path is allowed, a C: junction to D: is not.
fn verifyVolume(parent: HANDLE, child: HANDLE) error{AccessDenied}!void {
    var a: ByHandleInfo = undefined;
    var b: ByHandleInfo = undefined;
    if (GetFileInformationByHandle(parent, &a) == 0 or GetFileInformationByHandle(child, &b) == 0) return error.AccessDenied;
    var a_buf: [max_final_units]u16 = undefined;
    var b_buf: [max_final_units]u16 = undefined;
    const an: usize = GetFinalPathNameByHandleW(parent, &a_buf, a_buf.len, 2); // VOLUME_NAME_NT
    const bn: usize = GetFinalPathNameByHandleW(child, &b_buf, b_buf.len, 2);
    if (an == 0 or an >= a_buf.len or bn == 0 or bn >= b_buf.len) return error.AccessDenied;
    if (!sameVolume(a.dwVolumeSerialNumber, a_buf[0..an], b.dwVolumeSerialNumber, b_buf[0..bn])) return error.AccessDenied;
}

fn devicePart(path: []const u16) []const u16 {
    // Local: \\Device\\HarddiskVolumeN. UNC: \\Device\\Mup\\server\\share.
    const mup = std.unicode.utf8ToUtf16LeStringLiteral("\\Device\\Mup\\");
    const count: usize = if (std.mem.startsWith(u16, path, mup)) 5 else 3;
    var seen: usize = 0;
    for (path, 0..) |unit, i| if (unit == '\\') {
        seen += 1;
        if (seen == count) return path[0..i];
    };
    return path;
}

fn sameVolume(a_serial: u32, a_path: []const u16, b_serial: u32, b_path: []const u16) bool {
    return a_serial == b_serial and std.mem.eql(u16, devicePart(a_path), devicePart(b_path));
}

test "c05b volume floor compares each source transition not cwd or drive letters" {
    const wide = std.unicode.utf8ToUtf16LeStringLiteral;
    const a = wide("\\Device\\HarddiskVolume3\\workspace\\link");
    const b = wide("\\Device\\HarddiskVolume3\\outside\\file");
    const other = wide("\\Device\\HarddiskVolume4\\outside\\file");
    // Same-volume targets outside cwd are allowed, even under another DOS alias.
    try std.testing.expect(sameVolume(11, a, 11, b));
    // Serial collisions alone cannot make a different device safe.
    try std.testing.expect(!sameVolume(11, a, 11, other));
    try std.testing.expect(!sameVolume(11, a, 12, b));
    // A direct other-volume path starts a new domain; its own transitions are safe.
    try std.testing.expect(sameVolume(12, other, 12, other));
    try std.testing.expect(!sameVolume(11, a, 12, other)); // crossing out
    try std.testing.expect(!sameVolume(12, other, 11, a)); // crossing back is also refused
    const share = wide("\\Device\\Mup\\server\\share\\directory");
    try std.testing.expect(sameVolume(7, share, 7, wide("\\Device\\Mup\\server\\share\\other")));
    try std.testing.expect(!sameVolume(7, share, 7, wide("\\Device\\Mup\\server\\other-share\\file")));
}

const LinkTarget = struct { path: []u8, relative: bool };

fn reparseTarget(alloc: std.mem.Allocator, data: []const u8) !LinkTarget {
    if (data.len < 16 or data.len > 16384) return error.AccessDenied;
    const declared: usize = std.mem.readInt(u16, data[4..6], .little);
    if (declared > data.len - 8) return error.AccessDenied;
    const tag = std.mem.readInt(u32, data[0..4], .little);
    const start: usize = switch (tag) {
        0xA0000003 => 16, // IO_REPARSE_TAG_MOUNT_POINT
        0xA000000C => 20, // IO_REPARSE_TAG_SYMLINK
        else => return error.AccessDenied,
    };
    if (8 + declared < start) return error.AccessDenied;
    const paths = data[start .. 8 + declared];
    const off: usize = std.mem.readInt(u16, data[8..10], .little);
    const len: usize = std.mem.readInt(u16, data[10..12], .little);
    if (len == 0 or off % 2 != 0 or len % 2 != 0 or off > paths.len or len > paths.len - off) return error.AccessDenied;
    const flags = if (tag == 0xA000000C) std.mem.readInt(u32, data[16..20], .little) else 0;
    if (flags > 1) return error.AccessDenied;
    const wide = try alloc.alloc(u16, len / 2);
    defer alloc.free(wide);
    for (wide, 0..) |*unit, i| {
        unit.* = std.mem.readInt(u16, paths[off + i * 2 ..][0..2], .little);
        if (unit.* == 0) return error.AccessDenied;
    }
    const path = std.unicode.utf16LeToUtf8Alloc(alloc, wide) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.AccessDenied,
    };
    return .{ .path = path, .relative = flags == 1 };
}

test "c05b reparse targets validate lengths flags and NT path forms" {
    const a = std.testing.allocator;
    var data: [128]u8 = @splat(0);
    const target = std.unicode.utf8ToUtf16LeStringLiteral("\\??\\C:\\fixture\\target");
    std.mem.writeInt(u32, data[0..4], 0xA0000003, .little);
    std.mem.writeInt(u16, data[4..6], @intCast(8 + target.len * 2), .little);
    std.mem.writeInt(u16, data[10..12], @intCast(target.len * 2), .little);
    @memcpy(data[16..][0 .. target.len * 2], std.mem.sliceAsBytes(target));
    const valid = data[0 .. 16 + target.len * 2];
    const decoded = try reparseTarget(a, valid);
    defer a.free(decoded.path);
    try std.testing.expectEqualStrings("\\??\\C:\\fixture\\target", decoded.path);
    try std.testing.expect(!decoded.relative);
    try std.testing.expectError(error.AccessDenied, reparseTarget(a, valid[0 .. valid.len - 1]));
    std.mem.writeInt(u16, data[8..10], 65534, .little);
    try std.testing.expectError(error.AccessDenied, reparseTarget(a, valid));
    std.mem.writeInt(u16, data[8..10], 0, .little);
    std.mem.writeInt(u32, data[0..4], 0x9000001A, .little); // Cloud/unknown tags are not path links.
    try std.testing.expectError(error.AccessDenied, reparseTarget(a, valid));
}

/// Refuses any reparse point, and for a file any second hard link. The
/// attributes come from the open handle, so they describe the object the
/// caller will use. A reparse point is SymLinkLoop, the error that POSIX
/// O_NOFOLLOW gives for a symlink, so callers treat a link the same way on both
/// platforms. A hard link is AccessDenied on both.
fn rejectLink(h: HANDLE, is_dir: bool) error{ AccessDenied, SymLinkLoop }!void {
    var info: ByHandleInfo = undefined;
    if (GetFileInformationByHandle(h, &info) == 0) return error.AccessDenied;
    if ((info.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0) return error.SymLinkLoop;
    if (!is_dir and info.nNumberOfLinks != 1) return error.AccessDenied;
}

/// The leaf's final path must lie under the root's final path. Both come from
/// the OS for open handles, so both spell the real on-disk location.
fn verifyUnder(root: HANDLE, leaf: HANDLE) error{AccessDenied}!void {
    var root_buf: [max_final_units]u16 = undefined;
    var leaf_buf: [max_final_units]u16 = undefined;
    var root_path = try finalPath(root, &root_buf);
    if (root_path.len > 0 and root_path[root_path.len - 1] == '\\') {
        root_path = root_path[0 .. root_path.len - 1];
    }
    const leaf_path = try finalPath(leaf, &leaf_buf);
    if (leaf_path.len <= root_path.len + 1) return error.AccessDenied;
    if (leaf_path[root_path.len] != '\\') return error.AccessDenied;
    if (!std.mem.eql(u16, leaf_path[0..root_path.len], root_path)) return error.AccessDenied;
}

fn finalPath(h: HANDLE, buf: []u16) error{AccessDenied}![]u16 {
    const n: usize = GetFinalPathNameByHandleW(h, buf.ptr, @intCast(buf.len), 0);
    if (n == 0 or n >= buf.len) return error.AccessDenied;
    return buf[0..n];
}

fn isSep(c: u8) bool {
    return c == '/' or c == '\\';
}

fn foldChar(c: u8) u8 {
    if (isSep(c)) return '\\';
    return std.ascii.toLower(c);
}

test "c05b-r3-08 reject oversized relative inputs before walking or mkdir" {
    const path: [32768]u8 = @splat('x');
    try std.testing.expectError(error.AccessDenied, checkChars(&path));
}

/// Rejects, before anything is opened, the text forms that name something other
/// than a plain relative path: rooted, UNC and device-namespace prefixes,
/// drive-relative and stream syntax, and characters Win32 forbids in names.
fn checkChars(rel: []const u8) error{AccessDenied}!void {
    if (rel.len == 0 or rel.len > 32767 or isSep(rel[0])) return error.AccessDenied;
    for (rel) |c| switch (c) {
        ':', '*', '?', '"', '<', '>', '|', 0...31 => return error.AccessDenied,
        else => {},
    };
}

/// Splits a checked relative path on either separator, skipping empty and "."
/// parts and checking every name it returns.
const Parts = struct {
    rest: []const u8,
    strict: bool = false,
    allow_dotdot: bool = false,

    fn next(self: *Parts) error{AccessDenied}!?[]const u8 {
        while (self.rest.len > 0) {
            const end = std.mem.indexOfAny(u8, self.rest, "/\\") orelse self.rest.len;
            const part = self.rest[0..end];
            self.rest = self.rest[@min(end + 1, self.rest.len)..];
            if (part.len == 0 or std.mem.eql(u8, part, ".")) {
                if (self.strict) return error.AccessDenied;
                continue;
            }
            if (!(self.allow_dotdot and std.mem.eql(u8, part, ".."))) try checkName(part);
            return part;
        }
        return null;
    }
};

fn checkName(name: []const u8) error{AccessDenied}!void {
    if (name.len > max_name_bytes) return error.AccessDenied;
    if (std.mem.eql(u8, name, "..")) return error.AccessDenied;
    // Win32 silently strips trailing dots and spaces, so "a." and "a " name "a".
    const last = name[name.len - 1];
    if (last == '.' or last == ' ') return error.AccessDenied;
    if (isDeviceName(name)) return error.AccessDenied;
}

/// A name whose part before the first dot is a Win32 device name opens the
/// device: "NUL.txt" and "con .log" are devices too.
fn isDeviceName(name: []const u8) bool {
    const dot = std.mem.indexOfScalar(u8, name, '.') orelse name.len;
    const stem = std.mem.trimEnd(u8, name[0..dot], " ");
    const fixed = [_][]const u8{ "CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$" };
    for (fixed) |d| {
        if (std.ascii.eqlIgnoreCase(stem, d)) return true;
    }
    if (stem.len < 4) return false;
    const prefix = stem[0..3];
    if (!std.ascii.eqlIgnoreCase(prefix, "COM") and !std.ascii.eqlIgnoreCase(prefix, "LPT")) return false;
    const digit = stem[3..];
    if (digit.len == 1) return digit[0] >= '0' and digit[0] <= '9';
    // The superscript digits U+00B9, U+00B2, U+00B3 name COM1..COM3 and LPT1..LPT3.
    return std.mem.eql(u8, digit, "\xc2\xb9") or std.mem.eql(u8, digit, "\xc2\xb2") or std.mem.eql(u8, digit, "\xc2\xb3");
}

// ---------------------------------------------------------------------------
// Tests (Windows only; they skip elsewhere)
// ---------------------------------------------------------------------------

const reparse_mount_point_tag: u32 = 0xA000_0003;
const fsctl_set_reparse_point: u32 = 0x0009_00A4;
const generic_write: u32 = 0x4000_0000;
const file_share_all: u32 = 0x7;
const open_existing: u32 = 3;
const file_flag_backup_semantics: u32 = 0x0200_0000;
const file_flag_open_reparse_point: u32 = 0x0020_0000;

extern "kernel32" fn CreateFileW(
    name: [*:0]const u16,
    access: u32,
    share: u32,
    security: ?*anyopaque,
    disposition: u32,
    flags: u32,
    template: ?HANDLE,
) callconv(.winapi) HANDLE;
extern "kernel32" fn DeviceIoControl(
    h: HANDLE,
    code: u32,
    in_buf: ?*const anyopaque,
    in_len: u32,
    out_buf: ?*anyopaque,
    out_len: u32,
    returned: ?*u32,
    overlapped: ?*anyopaque,
) callconv(.winapi) c_int;

/// Makes `link_name` (under `dir`) an NTFS junction to the absolute path
/// `target`. Junctions need no privilege, so this works on any account.
pub fn makeJunction(alloc: std.mem.Allocator, dir: std.Io.Dir, link_name: []const u8, target: []const u8) !void {
    try dir.createDirPath(iog.get(), link_name);
    const link_abs = try iog.realpathAlloc(alloc, dir, link_name);
    defer alloc.free(link_abs);
    const link_w = try std.unicode.utf8ToUtf16LeAllocZ(alloc, link_abs);
    defer alloc.free(link_w);

    const h = CreateFileW(link_w.ptr, generic_write, file_share_all, null, open_existing, file_flag_backup_semantics | file_flag_open_reparse_point, null);
    if (h == windows.INVALID_HANDLE_VALUE) return error.JunctionCreateFailed;
    defer windows.CloseHandle(h);

    const sub = try std.fmt.allocPrint(alloc, "\\??\\{s}", .{target});
    defer alloc.free(sub);
    const sub_w = try std.unicode.utf8ToUtf16LeAlloc(alloc, sub);
    defer alloc.free(sub_w);
    const print_w = try std.unicode.utf8ToUtf16LeAlloc(alloc, target);
    defer alloc.free(print_w);

    // REPARSE_DATA_BUFFER for a mount point: tag, length, reserved, then the
    // substitute and print names as offsets and lengths into one wide buffer.
    const path_bytes = (sub_w.len + 1 + print_w.len + 1) * 2;
    var buf: [4096]u8 = undefined;
    if (16 + path_bytes > buf.len) return error.JunctionCreateFailed;
    std.mem.writeInt(u32, buf[0..4], reparse_mount_point_tag, .little);
    std.mem.writeInt(u16, buf[4..6], @intCast(8 + path_bytes), .little);
    std.mem.writeInt(u16, buf[6..8], 0, .little);
    std.mem.writeInt(u16, buf[8..10], 0, .little);
    std.mem.writeInt(u16, buf[10..12], @intCast(sub_w.len * 2), .little);
    std.mem.writeInt(u16, buf[12..14], @intCast((sub_w.len + 1) * 2), .little);
    std.mem.writeInt(u16, buf[14..16], @intCast(print_w.len * 2), .little);
    var off: usize = 16;
    @memcpy(buf[off..][0 .. sub_w.len * 2], std.mem.sliceAsBytes(sub_w));
    off += sub_w.len * 2 + 2;
    @memcpy(buf[off..][0 .. print_w.len * 2], std.mem.sliceAsBytes(print_w));
    off += print_w.len * 2 + 2;

    var returned: u32 = 0;
    if (DeviceIoControl(h, fsctl_set_reparse_point, &buf, @intCast(off), null, 0, &returned, null) == 0) {
        return error.JunctionCreateFailed;
    }
}

extern "kernel32" fn CreateHardLinkW(new_name: [*:0]const u16, existing: [*:0]const u16, security: ?*anyopaque) callconv(.winapi) c_int;

/// Creates the hard link `new_name` for the existing file `existing`, both under
/// `dir`. std.Io.Dir.hardLink reports OperationUnsupported on Windows.
pub fn makeHardLink(alloc: std.mem.Allocator, dir: std.Io.Dir, existing: []const u8, new_name: []const u8) !void {
    const root = try iog.realpathAlloc(alloc, dir, ".");
    defer alloc.free(root);
    const old_path = try std.fmt.allocPrint(alloc, "{s}\\{s}", .{ root, existing });
    defer alloc.free(old_path);
    const new_path = try std.fmt.allocPrint(alloc, "{s}\\{s}", .{ root, new_name });
    defer alloc.free(new_path);
    const old_w = try std.unicode.utf8ToUtf16LeAllocZ(alloc, old_path);
    defer alloc.free(old_w);
    const new_w = try std.unicode.utf8ToUtf16LeAllocZ(alloc, new_path);
    defer alloc.free(new_w);
    if (CreateHardLinkW(new_w.ptr, old_w.ptr, null) == 0) return error.HardLinkFailed;
}

test "windows secure open: plain files and directories open" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd = try pg.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();

    try tmp.dir.createDirPath(iog.get(), "sub/deep");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "sub/deep/ok.txt", .data = "ok\n" });

    const file = try pg.openFile(std.testing.allocator, "sub/deep/ok.txt", .{ .mode = .read_only });
    defer file.close(iog.get());
    const got = try iog.readFileAllocHandle(std.testing.allocator, file, 64);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("ok\n", got);

    const sub = try pg.openDir(std.testing.allocator, "sub", .{ .iterate = true });
    sub.close(iog.get());
}

test "windows secure open: rejects dot-dot escapes" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "jail/sub");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "jail/ok.txt", .data = "ok\n" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "outside.txt", .data = "secret\n" });
    const jail = try tmp.dir.openDir(iog.get(), "jail", .{});
    defer jail.close(iog.get());
    var cwd = try pg.CwdGuard.enter(jail);
    defer cwd.deinit();

    const ok = try pg.openFile(std.testing.allocator, "ok.txt", .{ .mode = .read_only });
    ok.close(iog.get());
    try std.testing.expectError(error.AccessDenied, pg.openFile(std.testing.allocator, "../outside.txt", .{ .mode = .read_only }));
    try std.testing.expectError(error.AccessDenied, pg.openFile(std.testing.allocator, "sub/../../outside.txt", .{ .mode = .read_only }));
    try std.testing.expectError(error.AccessDenied, pg.openFile(std.testing.allocator, "..\\outside.txt", .{ .mode = .read_only }));
    try std.testing.expectError(error.AccessDenied, pg.openDir(std.testing.allocator, "..", .{}));
}

test "windows secure open: refuses junctions as intermediate and leaf components" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "outside");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "outside/secret.txt", .data = "secret\n" });
    try tmp.dir.createDirPath(iog.get(), "jail");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "jail/ok.txt", .data = "ok\n" });
    const outside_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, "outside");
    defer std.testing.allocator.free(outside_abs);
    try makeJunction(std.testing.allocator, tmp.dir, "jail/j", outside_abs);

    const jail = try tmp.dir.openDir(iog.get(), "jail", .{});
    defer jail.close(iog.get());
    var cwd = try pg.CwdGuard.enter(jail);
    defer cwd.deinit();

    const ok = try pg.openFile(std.testing.allocator, "ok.txt", .{ .mode = .read_only });
    ok.close(iog.get());
    try std.testing.expectError(error.SymLinkLoop, pg.openFile(std.testing.allocator, "j/secret.txt", .{ .mode = .read_only }));
    // Opened as a non-directory, a junction is refused by the OS before the
    // reparse check, so this asserts only that the open fails.
    try std.testing.expect(std.meta.isError(pg.openFile(std.testing.allocator, "j", .{ .mode = .read_only })));
    try std.testing.expectError(error.SymLinkLoop, pg.openDir(std.testing.allocator, "j", .{ .iterate = true }));
    try std.testing.expectError(error.SymLinkLoop, pg.createFile(std.testing.allocator, "j/new.txt", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.openFile(iog.get(), "outside/new.txt", .{}));
}

test "windows secure open: createFile never truncates through a junction" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "outside");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "outside/victim.txt", .data = "keep\n" });
    try tmp.dir.createDirPath(iog.get(), "jail");
    const outside_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, "outside");
    defer std.testing.allocator.free(outside_abs);
    try makeJunction(std.testing.allocator, tmp.dir, "jail/j", outside_abs);

    const jail = try tmp.dir.openDir(iog.get(), "jail", .{});
    defer jail.close(iog.get());
    var cwd = try pg.CwdGuard.enter(jail);
    defer cwd.deinit();

    const ok = try pg.createFile(std.testing.allocator, "fresh.txt", .{ .truncate = true });
    ok.close(iog.get());
    try std.testing.expectError(error.SymLinkLoop, pg.createFile(std.testing.allocator, "j/victim.txt", .{ .truncate = true }));
    const kept = try tmp.dir.readFileAlloc(iog.get(), "outside/victim.txt", std.testing.allocator, .limited(64));
    defer std.testing.allocator.free(kept);
    try std.testing.expectEqualStrings("keep\n", kept);
}

test "windows secure open: refuses symbolic links" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const symlink = @import("../testutil/symlink.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "jail/sub");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "jail/ok.txt", .data = "ok\n" });
    const jail = try tmp.dir.openDir(iog.get(), "jail", .{});
    defer jail.close(iog.get());
    var cwd = try pg.CwdGuard.enter(jail);
    defer cwd.deinit();

    const ok = try pg.openFile(std.testing.allocator, "ok.txt", .{ .mode = .read_only });
    ok.close(iog.get());

    // Creating symlinks needs SeCreateSymbolicLinkPrivilege or Developer Mode.
    try symlink.createFile(tmp.dir, "ok.txt", "jail/file_link");
    try symlink.createDir(tmp.dir, "sub", "jail/dir_link");
    try std.testing.expectError(error.SymLinkLoop, pg.openFile(std.testing.allocator, "file_link", .{ .mode = .read_only }));
    try std.testing.expectError(error.SymLinkLoop, pg.openFile(std.testing.allocator, "dir_link/ok.txt", .{ .mode = .read_only }));
    try std.testing.expectError(error.SymLinkLoop, pg.openDir(std.testing.allocator, "dir_link", .{}));
}

test "windows secure open: refuses hard-linked files" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "base.txt", .data = "secret\n" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "ok.txt", .data = "ok\n" });
    try makeHardLink(std.testing.allocator, tmp.dir, "base.txt", "alias.txt");
    var cwd = try pg.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();

    const ok = try pg.openFile(std.testing.allocator, "ok.txt", .{ .mode = .read_only });
    ok.close(iog.get());
    try std.testing.expectError(error.AccessDenied, pg.openFile(std.testing.allocator, "alias.txt", .{ .mode = .read_only }));
    try std.testing.expectError(error.AccessDenied, pg.openFile(std.testing.allocator, "base.txt", .{ .mode = .read_only }));
}

test "windows secure open: rejects drive-relative, rooted, UNC and device-namespace paths" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "ok.txt", .data = "ok\n" });
    var cwd = try pg.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();
    const root = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(root);
    const inside = try std.fmt.allocPrint(std.testing.allocator, "{s}\\ok.txt", .{root});
    defer std.testing.allocator.free(inside);

    const ok = try pg.openFile(std.testing.allocator, inside, .{ .mode = .read_only });
    ok.close(iog.get());
    try std.testing.expectError(error.AccessDenied, pg.openFile(std.testing.allocator, "C:ok.txt", .{ .mode = .read_only }));
    try std.testing.expectError(error.AccessDenied, pg.openFile(std.testing.allocator, "\\ok.txt", .{ .mode = .read_only }));
    try std.testing.expectError(error.AccessDenied, pg.openFile(std.testing.allocator, "/ok.txt", .{ .mode = .read_only }));
    try std.testing.expectError(error.AccessDenied, pg.openFile(std.testing.allocator, "\\\\server\\share\\ok.txt", .{ .mode = .read_only }));
    try std.testing.expectError(error.AccessDenied, pg.openFile(std.testing.allocator, "\\\\?\\C:\\Windows\\win.ini", .{ .mode = .read_only }));
    try std.testing.expectError(error.AccessDenied, pg.openFile(std.testing.allocator, "\\\\.\\NUL", .{ .mode = .read_only }));
    try std.testing.expectError(error.AccessDenied, pg.openFile(std.testing.allocator, "C:\\Windows\\win.ini", .{ .mode = .read_only }));
}

test "windows secure open: rejects Win32 device names and trailing dot or space" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "ok.txt", .data = "ok\n" });
    try tmp.dir.createDirPath(iog.get(), "sub");
    var cwd = try pg.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();

    const ok = try pg.openFile(std.testing.allocator, "ok.txt", .{ .mode = .read_only });
    ok.close(iog.get());
    const names = [_][]const u8{
        "NUL",    "nul.txt",  "Con",         "aux.log", "COM1",    "lpt9.txt",
        "CONIN$", "sub\\CON", "COM\xc2\xb9", "NUL.tar", "ok.txt.", "ok.txt ",
    };
    for (names) |name| {
        try std.testing.expectError(error.AccessDenied, pg.openFile(std.testing.allocator, name, .{ .mode = .read_only }));
        try std.testing.expectError(error.AccessDenied, pg.createFile(std.testing.allocator, name, .{}));
    }
}

test "windows secure open: rejects alternate data streams" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "ok.txt", .data = "ok\n" });
    var cwd = try pg.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();

    const ok = try pg.openFile(std.testing.allocator, "ok.txt", .{ .mode = .read_only });
    ok.close(iog.get());
    try std.testing.expectError(error.AccessDenied, pg.openFile(std.testing.allocator, "ok.txt:secret", .{ .mode = .read_only }));
    try std.testing.expectError(error.AccessDenied, pg.openFile(std.testing.allocator, "ok.txt::$DATA", .{ .mode = .read_only }));
    try std.testing.expectError(error.AccessDenied, pg.createFile(std.testing.allocator, "ok.txt:evil", .{}));
    const kept = try tmp.dir.readFileAlloc(iog.get(), "ok.txt", std.testing.allocator, .limited(64));
    defer std.testing.allocator.free(kept);
    try std.testing.expectEqualStrings("ok\n", kept);
}

test "windows secure open: an open leaf cannot be renamed out from under the caller" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "pinned.txt", .data = "one\n" });
    var cwd = try pg.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();

    const file = try pg.openFile(std.testing.allocator, "pinned.txt", .{ .mode = .read_only });
    // The handle was opened without FILE_SHARE_DELETE, so the name cannot move
    // while it is held: the rename fails, and succeeds once it is closed.
    const moved_while_open = tmp.dir.rename("pinned.txt", tmp.dir, "moved.txt", iog.get());
    try std.testing.expect(std.meta.isError(moved_while_open));
    file.close(iog.get());
    try tmp.dir.rename("pinned.txt", tmp.dir, "moved.txt", iog.get());
}

test "windows secure open: createFile denies a hard-linked leaf before truncation" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "base.txt", .data = "secret\n" });
    try makeHardLink(std.testing.allocator, tmp.dir, "base.txt", "alias.txt");
    var cwd = try pg.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();

    try std.testing.expectError(error.AccessDenied, pg.createFile(std.testing.allocator, "alias.txt", .{ .truncate = true }));
    const kept = try tmp.dir.readFileAlloc(iog.get(), "base.txt", std.testing.allocator, .limited(64));
    defer std.testing.allocator.free(kept);
    try std.testing.expectEqualStrings("secret\n", kept);
}

test "windows checked create: a refused nonblocking lock preserves bytes and releases pins" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "sub");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "sub/victim.txt", .data = "keep these bytes\n" });

    {
        const holder = try tmp.dir.openFile(iog.get(), "sub/victim.txt", .{ .mode = .read_write });
        defer holder.close(iog.get());
        try holder.lock(iog.get(), .exclusive);
        try std.testing.expectError(error.FlockFailed, createFileUnder(std.testing.allocator, tmp.dir.handle, "sub/victim.txt", .{
            .read = true,
            .truncate = true,
            .lock = .exclusive,
            .lock_nonblocking = true,
        }));
    }

    // Neither the failed leaf open nor its traversal may leave a name pinned.
    try tmp.dir.rename("sub/victim.txt", tmp.dir, "sub/after.txt", iog.get());
    try tmp.dir.rename("sub", tmp.dir, "after", iog.get());
    const kept = try tmp.dir.readFileAlloc(iog.get(), "after/after.txt", std.testing.allocator, .limited(64));
    defer std.testing.allocator.free(kept);
    try std.testing.expectEqualStrings("keep these bytes\n", kept);
}

test "windows checked create: a successful truncate holds its requested lock until close" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "locked.txt", .data = "old contents\n" });

    {
        const file = try createFileUnder(std.testing.allocator, tmp.dir.handle, "locked.txt", .{
            .read = true,
            .truncate = true,
            .lock = .exclusive,
            .lock_nonblocking = true,
        });
        defer file.close(iog.get());
        try std.testing.expectError(error.FlockFailed, openFileUnder(std.testing.allocator, tmp.dir.handle, "locked.txt", .{
            .mode = .read_write,
            .lock = .exclusive,
            .lock_nonblocking = true,
        }));
    }

    const next = try openFileUnder(std.testing.allocator, tmp.dir.handle, "locked.txt", .{
        .mode = .read_write,
        .lock = .exclusive,
        .lock_nonblocking = true,
    });
    next.close(iog.get());
    const empty = try tmp.dir.readFileAlloc(iog.get(), "locked.txt", std.testing.allocator, .limited(64));
    defer std.testing.allocator.free(empty);
    try std.testing.expectEqualStrings("", empty);
}

test "windows verifyUnder refuses leaves outside the root and a sibling named with the root as prefix" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "a");
    try tmp.dir.createDirPath(iog.get(), "ab");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "a/in.txt", .data = "in\n" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "ab/sib.txt", .data = "sib\n" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "top.txt", .data = "top\n" });

    const root = try tmp.dir.openDir(iog.get(), "a", .{});
    defer root.close(iog.get());
    const inside = try root.openFile(iog.get(), "in.txt", .{});
    defer inside.close(iog.get());
    try verifyUnder(root.handle, inside.handle);

    const sibling = try tmp.dir.openFile(iog.get(), "ab/sib.txt", .{});
    defer sibling.close(iog.get());
    try std.testing.expectError(error.AccessDenied, verifyUnder(root.handle, sibling.handle));

    const outside = try tmp.dir.openFile(iog.get(), "top.txt", .{});
    defer outside.close(iog.get());
    try std.testing.expectError(error.AccessDenied, verifyUnder(root.handle, outside.handle));
}

test "windows secure open: a listed junction is refused as a directory, a real subdirectory opens" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "outside");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "outside/secret.txt", .data = "secret\n" });
    try tmp.dir.createDirPath(iog.get(), "jail/sub");
    const outside_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, "outside");
    defer std.testing.allocator.free(outside_abs);
    try makeJunction(std.testing.allocator, tmp.dir, "jail/j", outside_abs);

    const jail = try tmp.dir.openDir(iog.get(), "jail", .{ .iterate = true });
    defer jail.close(iog.get());
    const sub = try pg.openSubDirInDir(jail, "sub", .{ .iterate = true });
    sub.close(iog.get());
    try std.testing.expectError(error.SymLinkLoop, pg.openSubDirInDir(jail, "j", .{ .iterate = true }));
    try std.testing.expectError(error.AccessDenied, pg.openSubDirInDir(jail, "..", .{ .iterate = true }));
}

// MW04D2 frozen test/helper suffix begins here.
const BoundTest = struct {
    const a = std.testing.allocator;
    extern "kernel32" fn MoveFileExW([*:0]const u16, [*:0]const u16, u32) callconv(.winapi) c_int;
    extern "kernel32" fn DeleteFileW([*:0]const u16) callconv(.winapi) c_int;
    extern "kernel32" fn GetProcessHandleCount(HANDLE, *u32) callconv(.winapi) c_int;

    const Fixture = struct {
        arena: std.heap.ArenaAllocator,
        base: []const u8,
        dir: std.Io.Dir,
        fn init(label: []const u8) !Fixture {
            if (builtin.os.tag != .windows) return error.SkipZigTest;
            var arena = std.heap.ArenaAllocator.init(a);
            errdefer arena.deinit();
            const mem = arena.allocator();
            var env = try iog.environMap(a);
            defer env.deinit();
            // The protected fixture is provisioned outside the repository (a protected volume
            // carrying `.mw04-owned-fixture`). Without it these tests cannot run anywhere, so
            // they skip instead of reporting a product failure.
            const root = env.get("PZ_MW04_FIXTURE_ROOT") orelse return error.SkipZigTest;
            if (!std.fs.path.isAbsolute(root)) return error.InvalidProtectedFixture;
            const parent = try std.Io.Dir.openDirAbsolute(iog.get(), root, .{ .follow_symlinks = false });
            defer parent.close(iog.get());
            const marker = try parent.readFileAlloc(iog.get(), ".mw04-owned-fixture", mem, .limited(128));
            if (!std.mem.eql(u8, marker, "pz-mw04-synthetic-v1\n")) return error.InvalidProtectedFixture;
            const relative = try std.fs.path.join(mem, &.{ "cases", label });
            try parent.createDir(iog.get(), relative, .default_dir);
            const dir = try parent.openDir(iog.get(), relative, .{ .follow_symlinks = false });
            errdefer dir.close(iog.get());
            const base = try std.fs.path.join(mem, &.{ root, relative });
            return .{ .arena = arena, .base = base, .dir = dir };
        }
        fn deinit(self: *Fixture) void { self.dir.close(iog.get()); self.arena.deinit(); }
        fn path(self: *Fixture, name: []const u8) ![]const u8 { return std.fs.path.join(self.arena.allocator(), &.{ self.base, name }); }
        fn wide(self: *Fixture, name: []const u8) ![:0]u16 { return std.unicode.utf8ToUtf16LeAllocZ(self.arena.allocator(), try self.path(name)); }
        fn write(self: *Fixture, name: []const u8, bytes: []const u8) !void { try self.dir.writeFile(iog.get(), .{ .sub_path = name, .data = bytes }); }
        fn mkdir(self: *Fixture, name: []const u8) !void { try self.dir.createDirPath(iog.get(), name); }
        fn unchanged(self: *Fixture, name: []const u8, expected: []const u8) !void {
            const bytes = try self.dir.readFileAlloc(iog.get(), name, a, .limited(128));
            defer a.free(bytes);
            try std.testing.expectEqualStrings(expected, bytes);
        }
        fn rename(self: *Fixture, from: []const u8, to: []const u8, blocked: bool) !void {
            const result = MoveFileExW((try self.wide(from)).ptr, (try self.wide(to)).ptr, 1);
            if (blocked) {
                try std.testing.expectEqual(@as(c_int, 0), result);
                try std.testing.expectEqual(@as(u32, 32), @intFromEnum(windows.GetLastError()));
            } else if (result == 0) return error.FixtureRenameFailed;
        }
        fn writeOpen(self: *Fixture, name: []const u8) !bool {
            const h = CreateFileW((try self.wide(name)).ptr, 0x4000_0000, 7, null, 3, file_flag_open_reparse_point, null);
            if (h == windows.INVALID_HANDLE_VALUE) {
                try std.testing.expectEqual(@as(u32, 32), @intFromEnum(windows.GetLastError()));
                return false;
            }
            windows.CloseHandle(h);
            return true;
        }
    };
    fn handles() !u32 {
        var count: u32 = 0;
        if (GetProcessHandleCount(windows.GetCurrentProcess(), &count) == 0) return error.FixtureHandleCountFailed;
        return count;
    }
    fn refused(path: []const u8, kind: ExistingKind) ![]const u8 {
        var bound = ExistingPath.open(a, path, kind) catch |err| return @errorName(err);
        bound.deinit();
        return error.TestUnexpectedResult;
    }
};

// Break caught: caller path lifetime, incorrect GUID/index domain, weak config
// sharing, or closing ancestors while the returned leaf remains live.
test "MW04D2 ExistingPath owns chain GUID identity and restrictive read sharing" {
    var f = try BoundTest.Fixture.init("mw04d2-guard-pins");
    defer f.deinit();
    try f.mkdir("parent");
    try f.write("parent/leaf.txt", "sentinel\n");
    var bound = blk: {
        const path = try BoundTest.a.dupe(u8, try f.path("parent/leaf.txt"));
        defer BoundTest.a.free(path);
        const value = try ExistingPath.open(BoundTest.a, path, .read_file);
        @memset(path, 'x');
        break :blk value;
    };
    var active = true;
    defer if (active) bound.deinit();
    try bound.recheck();
    try bound.recheck();
    const ids = bound.ids();
    try std.testing.expect(ids.len > 3);
    for (ids[0 .. ids.len - 1]) |id| {
        try std.testing.expect(id.kind == .directory);
        try std.testing.expectEqualSlices(u8, &ids[0].volume_guid, &id.volume_guid);
    }
    try std.testing.expect(ids[ids.len - 1].kind == .file);
    var info: ByHandleInfo = undefined;
    try std.testing.expectEqual(@as(c_int, 1), GetFileInformationByHandle(bound.handle(), &info));
    try std.testing.expectEqual((@as(u64, info.nFileIndexHigh) << 32) | info.nFileIndexLow, ids[ids.len - 1].file_index);
    var actual: [4096]u16 = undefined;
    const n = GetFinalPathNameByHandleW(bound.handle(), &actual, actual.len, 1);
    try std.testing.expect(n > 49 and n < actual.len);
    const text = try std.unicode.utf16LeToUtf8Alloc(BoundTest.a, actual[0..n]);
    defer BoundTest.a.free(text);
    try std.testing.expect(std.mem.startsWith(u8, text, "\\\\?\\Volume{"));
    try std.testing.expectEqual(@as(u8, '}'), text[47]);
    try std.testing.expectEqual(@as(u8, '\\'), text[48]);
    try std.testing.expect(std.ascii.eqlIgnoreCase(text[11..47], &ids[0].volume_guid));
    var descriptor: ?*anyopaque = null;
    try std.testing.expectEqual(@as(u32, 0), GetSecurityInfo(bound.handle(), 1, 5, null, null, null, null, &descriptor));
    _ = LocalFree(descriptor);
    try f.rename("parent/leaf.txt", "parent/moved.txt", true);
    try f.rename("parent", "moved-parent", true);
    try std.testing.expectEqual(@as(c_int, 0), BoundTest.DeleteFileW((try f.wide("parent/leaf.txt")).ptr));
    try std.testing.expectEqual(@as(u32, 32), @intFromEnum(windows.GetLastError()));
    try std.testing.expect(!try f.writeOpen("parent/leaf.txt"));
    try f.unchanged("parent/leaf.txt", "sentinel\n");
    bound.deinit();
    active = false;
    try std.testing.expect(try f.writeOpen("parent/leaf.txt"));
    try f.rename("parent/leaf.txt", "parent/moved.txt", false);
    try f.rename("parent", "moved-parent", false);
    try std.testing.expectEqual(@as(c_int, 1), BoundTest.DeleteFileW((try f.wide("moved-parent/moved.txt")).ptr));
    // The established API's READ|WRITE default remains compatible.
    try f.write("default.txt", "old-api\n");
    const old = try openFileUnder(std.testing.allocator, f.dir.handle, "default.txt", .{});
    defer old.close(iog.get());
    try std.testing.expect(try f.writeOpen("default.txt"));
}

// Break caught: a metadata-only leaf bypassing sharing despite no DELETE share.
// The foreign pin permits writes, but it must keep the observed name in place.
test "MW04D2 ExistingPath pinned file blocks DELETE rename and delete until release" {
    var f = try BoundTest.Fixture.init("mw04d2-guard-foreign-pin");
    defer f.deinit();
    try f.mkdir("parent");
    try f.write("parent/leaf.txt", "sentinel\n");
    var bound = try ExistingPath.open(BoundTest.a, try f.path("parent/leaf.txt"), .pinned_file);
    var active = true;
    defer if (active) bound.deinit();
    // READ|WRITE sharing allows real foreign payload writes through another handle.
    {
        const writer = CreateFileW((try f.wide("parent/leaf.txt")).ptr, FILE_WRITE_DATA, 7, null, 3, file_flag_open_reparse_point, null);
        if (writer == windows.INVALID_HANDLE_VALUE) return error.FixtureWriteOpenFailed;
        defer windows.CloseHandle(writer);
        try iog.fileWriteAll(.{ .handle = writer, .flags = .{ .nonblocking = false } }, "updated!\n");
    }
    try f.unchanged("parent/leaf.txt", "updated!\n");
    const delete_handle = CreateFileW((try f.wide("parent/leaf.txt")).ptr, 0x0001_0000, 7, null, 3, file_flag_open_reparse_point, null);
    if (delete_handle != windows.INVALID_HANDLE_VALUE) {
        windows.CloseHandle(delete_handle);
        return error.TestUnexpectedResult;
    }
    try std.testing.expectEqual(windows.Win32Error.SHARING_VIOLATION, windows.GetLastError());
    try f.rename("parent/leaf.txt", "parent/moved.txt", true);
    try std.testing.expectEqual(@as(c_int, 0), BoundTest.DeleteFileW((try f.wide("parent/leaf.txt")).ptr));
    try std.testing.expectEqual(windows.Win32Error.SHARING_VIOLATION, windows.GetLastError());
    try bound.recheck();
    bound.deinit();
    active = false;
    const released = CreateFileW((try f.wide("parent/leaf.txt")).ptr, 0x0001_0000, 7, null, 3, file_flag_open_reparse_point, null);
    if (released == windows.INVALID_HANDLE_VALUE) return error.FixtureDeleteOpenFailed;
    windows.CloseHandle(released);
    try f.rename("parent/leaf.txt", "parent/moved.txt", false);
    try f.unchanged("parent/moved.txt", "updated!\n");
    try std.testing.expectEqual(@as(c_int, 1), BoundTest.DeleteFileW((try f.wide("parent/moved.txt")).ptr));
    try f.rename("parent", "released-parent", false);
}

// Break caught: accepting reparse components, hardlinks, ambiguous syntax,
// absent objects or wrong kinds in the reusable existing-only abstraction.
test "MW04D2 ExistingPath rejects linked wrong missing and invalid paths" {
    var f = try BoundTest.Fixture.init("mw04d2-guard-refusals");
    defer f.deinit();
    try f.mkdir("target/middle/end");
    try f.write("target/middle/end/sentinel", "untouched\n");
    try f.write("hard.txt", "hard-sentinel\n");
    try makeHardLink(BoundTest.a, f.dir, "hard.txt", "hard-alias.txt");
    try makeJunction(BoundTest.a, f.dir, "first", try f.path("target"));
    try f.mkdir("plain");
    try makeJunction(BoundTest.a, f.dir, "plain/middle", try f.path("target/middle"));
    try f.mkdir("plain/direct");
    try makeJunction(BoundTest.a, f.dir, "plain/direct/end", try f.path("target/middle/end"));
    for ([_][]const u8{ "first/middle/end/sentinel", "plain/middle/end/sentinel", "plain/direct/end/sentinel", "first" }) |name| {
        const result = try BoundTest.refused(try f.path(name), if (std.mem.eql(u8, name, "first")) .directory else .pinned_file);
        try std.testing.expect(std.mem.eql(u8, result, "SymLinkLoop") or std.mem.eql(u8, result, "AccessDenied"));
    }
    try std.testing.expectEqualStrings("AccessDenied", try BoundTest.refused(try f.path("hard.txt"), .pinned_file));
    try std.testing.expectEqualStrings("FileNotFound", try BoundTest.refused(try f.path("absent/leaf"), .pinned_file));
    try std.testing.expectEqualStrings("FileNotFound", try BoundTest.refused(try f.path("missing"), .directory));
    try std.testing.expectEqualStrings("IsDir", try BoundTest.refused(try f.path("target"), .read_file));
    try std.testing.expectEqualStrings("NotDir", try BoundTest.refused(try f.path("hard.txt"), .directory));
    const invalid = [_][]const u8{ "C:relative", "/rooted", "\\\\server\\share\\file", "\\\\?\\C:\\file", "\\\\.\\C:\\file", "C:/a/../b", "C:/a/./b", "C:/a:stream", "C:/NUL.txt", "C:/a.", "C:/a " };
    for (invalid) |path| _ = try BoundTest.refused(path, .pinned_file);
    try f.unchanged("target/middle/end/sentinel", "untouched\n");
    try f.unchanged("hard.txt", "hard-sentinel\n");
}

// Break caught: returning borrowed directory/alias storage or leaking any
// partially acquired chain while traversing allocation failures.
test "MW04D2 ExistingPath directory aliases recheck and allocation cleanup" {
    var f = try BoundTest.Fixture.init("mw04d2-guard-allocations");
    defer f.deinit();
    try f.mkdir("parent/child");
    const path = try f.path("parent/child");
    const alias = try BoundTest.a.dupe(u8, path);
    defer BoundTest.a.free(alias);
    for (alias) |*byte| byte.* = if (byte.* == '\\') '/' else std.ascii.toUpper(byte.*);
    {
        var original = try ExistingPath.open(BoundTest.a, path, .directory);
        defer original.deinit();
        var alternate = try ExistingPath.open(BoundTest.a, alias, .directory);
        defer alternate.deinit();
        try original.recheck();
        try alternate.recheck();
        try std.testing.expectEqualSlices(u8, &original.ids()[0].volume_guid, &alternate.ids()[0].volume_guid);
        try std.testing.expectEqual(original.ids()[original.ids().len - 1].file_index, alternate.ids()[alternate.ids().len - 1].file_index);
        try f.rename("parent", "renamed", true);
        try f.rename("parent/child", "parent/renamed", true);
    }
    var warm_failure = std.testing.FailingAllocator.init(BoundTest.a, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, warm_failure.allocator().alloc(u8, 1));
    const baseline = try BoundTest.handles();
    var succeeded = false;
    for (0..128) |index| {
        var failing = std.testing.FailingAllocator.init(BoundTest.a, .{ .fail_index = index });
        if (ExistingPath.open(failing.allocator(), path, .directory)) |value| {
            var owned = value;
            try owned.recheck();
            owned.deinit();
            succeeded = true;
            try std.testing.expect(!failing.has_induced_failure);
        } else |err| try std.testing.expectEqual(error.OutOfMemory, @as(anyerror, err));
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        try std.testing.expectEqual(baseline, try BoundTest.handles());
        try f.rename("parent", "renamed", false);
        try f.rename("renamed", "parent", false);
        if (succeeded) break;
    }
    try std.testing.expect(succeeded);
}

// Review 2 Q5: RetainedWalk and AccessRoot took std.heap.page_allocator, so a leak or a half-unwound walk on an
// allocation failure was invisible to every test. They take the caller's allocator now: every allocation of
// each operation fails once, and nothing may leak, double free or leave a handle open.
test "c05b-r5 retained walk and access root unwind every allocation failure" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "a/b");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "a/b/f.txt", .data = "alpha\n" });
    const root = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(root);
    const link_target = try std.fs.path.join(a, &.{ root, "a" });
    defer a.free(link_target);
    try makeJunction(a, tmp.dir, "link", link_target);
    const existing = try std.fs.path.join(a, &.{ root, "a", "b", "f.txt" });
    defer a.free(existing);
    const fresh = try std.fs.path.join(a, &.{ root, "n1", "n2", "new.txt" });
    defer a.free(fresh);
    const through_link = try std.fs.path.join(a, &.{ root, "link", "b", "f.txt" });
    defer a.free(through_link);
    var cwd = try pg.CwdGuard.enter(tmp.dir);
    defer cwd.deinit();

    const Op = struct {
        fn open(alloc: std.mem.Allocator, path: []const u8) !void {
            var op = try openFileOpPath(alloc, path, .{ .mode = .read_write }, null, false);
            op.deinit();
        }
        fn create(alloc: std.mem.Allocator, path: []const u8) !void {
            var op = try createFileOpPathParents(alloc, path, .{ .truncate = true }, null, false);
            op.deinit();
        }
        fn plain(alloc: std.mem.Allocator, path: []const u8) !void {
            const file = try openFilePath(alloc, path, .{ .mode = .read_only }, false);
            file.close(iog.get());
        }
    };
    const cases = [_]struct { name: []const u8, path: []const u8, run: *const fn (std.mem.Allocator, []const u8) anyerror!void }{
        .{ .name = "open existing", .path = existing, .run = Op.open },
        .{ .name = "create with new parents", .path = fresh, .run = Op.create },
        .{ .name = "open through a junction", .path = through_link, .run = Op.open },
        .{ .name = "plain read", .path = existing, .run = Op.plain },
    };
    // Warm the allocator-independent state (the first pass may create directories) before counting handles.
    for (cases) |case| try case.run(a, case.path);
    const baseline = try BoundTest.handles();
    var report: std.Io.Writer.Allocating = .init(a);
    defer report.deinit();
    for (cases) |case| {
        var failures: usize = 0;
        var index: usize = 0;
        while (true) : (index += 1) {
            var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = index });
            if (case.run(failing.allocator(), case.path)) |_| {
                try std.testing.expect(!failing.has_induced_failure);
            } else |err| {
                try std.testing.expectEqual(error.OutOfMemory, @as(anyerror, err));
                failures += 1;
            }
            try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
            try std.testing.expectEqual(baseline, try BoundTest.handles());
            if (!failing.has_induced_failure) break;
        }
        try report.writer.print("{s}: allocation failures unwound={}\n", .{ case.name, failures >= 3 });
    }
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "open existing: allocation failures unwound=true
        \\create with new parents: allocation failures unwound=true
        \\open through a junction: allocation failures unwound=true
        \\plain read: allocation failures unwound=true
        \\"
    ).expectEqual(report.written());
}

test "c05b-r5 a retained walk whose leaf frame lost its parent is corrupt, not unreachable" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    // Review 2 Q5: recheck ended with `else if (index != 0) unreachable`. A frame other than the root that has no
    // parent can only come from a bug in the walk; it must be a named error in every build mode.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "f.txt", .data = "x" });
    var walk = try RetainedWalk.init(std.testing.allocator, tmp.dir.handle, "f.txt", .{
        .access = FILE_READ_DATA | FILE_READ_ATTRIBUTES | SYNCHRONIZE,
        .disposition = .OPEN,
        .is_dir = false,
    });
    defer walk.deinit();
    try walk.recheck();
    walk.frames.items[walk.leaf].parent = null;
    try std.testing.expectError(error.RetainedWalkCorrupt, walk.recheck());
}

// Break caught: accepting a directory whose name comparison rules undermine
// the existing case-insensitive path validation and identity walk contract.
// Tests-only C05b follow-up: the existing verdict is correct, but these two
// public directory entrypoints must actually consult it. Only an owned empty
// directory's flag changes, and it is restored before fixture cleanup.
fn floorSensitiveFixture(dir: std.Io.Dir) !HANDLE {
    try dir.createDir(iog.get(), "sensitive", .default_dir);
    const path = try iog.realpathAlloc(std.testing.allocator, dir, "sensitive");
    defer std.testing.allocator.free(path);
    const wide = try std.unicode.utf8ToUtf16LeAllocZ(std.testing.allocator, path);
    defer std.testing.allocator.free(wide);
    const h = CreateFileW(wide.ptr, 0x0180, 7, null, 3, file_flag_backup_semantics | file_flag_open_reparse_point, null);
    if (h == windows.INVALID_HANDLE_VALUE) return error.FixtureCaseSensitiveOpenFailed;
    errdefer windows.CloseHandle(h);
    var flags: extern struct { flags: u32 } = .{ .flags = 1 };
    var iosb: windows.IO_STATUS_BLOCK = undefined;
    const status = windows.ntdll.NtSetInformationFile(h, &iosb, &flags, @sizeOf(@TypeOf(flags)), .CaseSensitive);
    if (status != .SUCCESS) {
        std.debug.print("c05b-floor LIMIT: cannot set owned directory case flag: {s}\n", .{@tagName(status)});
        return error.SkipZigTest;
    }
    // Verify the filesystem actually reports the flag; unsupported is not RED.
    try std.testing.expectError(error.UnsupportedCaseSensitiveDirectory, rejectCaseSensitiveDirectory(h, .lenient));
    return h;
}

fn floorRestoreSensitive(h: HANDLE) void {
    var flags: extern struct { flags: u32 } = .{ .flags = 0 };
    var iosb: windows.IO_STATUS_BLOCK = undefined;
    if (windows.ntdll.NtSetInformationFile(h, &iosb, &flags, @sizeOf(@TypeOf(flags)), .CaseSensitive) != .SUCCESS) @panic("owned case-sensitive fixture restoration failed");
    windows.CloseHandle(h);
}

test "c05b-floor Windows listed subdirectory refuses reported case sensitivity" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const h = try floorSensitiveFixture(tmp.dir);
    defer floorRestoreSensitive(h);
    const result = pg.openSubDirInDir(tmp.dir, "sensitive", .{ .iterate = true });
    defer if (result) |dir| dir.close(iog.get()) else |_| {};
    try std.testing.expectError(error.UnsupportedCaseSensitiveDirectory, result);
}

test "c05b-floor Windows empty relative directory refuses reported case sensitivity" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const h = try floorSensitiveFixture(tmp.dir);
    defer floorRestoreSensitive(h);
    const sensitive = try tmp.dir.openDir(iog.get(), "sensitive", .{});
    defer sensitive.close(iog.get());
    var cwd = try pg.CwdGuard.enter(sensitive);
    defer cwd.deinit();
    const result = pg.openDir(std.testing.allocator, "", .{ .iterate = true });
    defer if (result) |dir| dir.close(iog.get()) else |_| {};
    try std.testing.expectError(error.UnsupportedCaseSensitiveDirectory, result);
}

test "MW04D2 ExistingPath rejects actual case sensitive directory" {
    var f = try BoundTest.Fixture.init("mw04d2-guard-case-sensitive");
    defer f.deinit();
    try f.mkdir("sensitive");
    const h = CreateFileW((try f.wide("sensitive")).ptr, 0x0180, 7, null, 3, file_flag_backup_semantics | file_flag_open_reparse_point, null);
    if (h == windows.INVALID_HANDLE_VALUE) return error.FixtureCaseSensitiveOpenFailed;
    defer windows.CloseHandle(h);
    var flags: extern struct { flags: u32 } = .{ .flags = 1 };
    var iosb: windows.IO_STATUS_BLOCK = undefined;
    const status = windows.ntdll.NtSetInformationFile(h, &iosb, &flags, @sizeOf(@TypeOf(flags)), .CaseSensitive);
    if (status != .SUCCESS) {
        std.debug.print("MW04D2 LIMIT: setting actual directory case sensitivity unavailable: {s}\n", .{@tagName(status)});
        return error.SkipZigTest;
    }
    defer {
        flags.flags = 0;
        if (windows.ntdll.NtSetInformationFile(h, &iosb, &flags, @sizeOf(@TypeOf(flags)), .CaseSensitive) != .SUCCESS) @panic("owned case-sensitive fixture restoration failed");
    }
    try std.testing.expectEqualStrings("UnsupportedCaseSensitiveDirectory", try BoundTest.refused(try f.path("sensitive"), .directory));
}
