//! Metadata-only proof for already open, dedicated native activity objects.
//! A proof is a snapshot; it does not bind a pathname or authorize later I/O.
const std = @import("std");
const builtin = @import("builtin");
const windows = std.os.windows;
const Allocator = std.mem.Allocator;

pub const Kind = enum { file, directory };
pub const Proof = struct {
    volume_serial: u32,
    file_index: u64,
    kind: Kind,
};

pub const CurrentUser = struct {
    allocator: Allocator,
    sid: []u8,

    pub fn init(allocator: Allocator) !CurrentUser {
        if (builtin.os.tag != .windows) return error.UnsupportedPlatform;
        try requireProcessContext();
        var token: windows.HANDLE = undefined;
        if (Native.OpenProcessToken(windows.GetCurrentProcess(), 8, &token) == 0) return error.ProcessTokenOpenFailed;
        defer windows.CloseHandle(token);
        var needed: u32 = 0;
        if (Native.GetTokenInformation(token, 1, null, 0, &needed) != 0 or windows.GetLastError() != .INSUFFICIENT_BUFFER) return error.TokenSizeQueryFailed;
        if (needed < @sizeOf(Native.TokenUser) or needed > 65536) return error.InvalidTokenUser;
        const buffer = try allocator.alignedAlloc(u8, .of(Native.TokenUser), needed);
        defer allocator.free(buffer);
        if (Native.GetTokenInformation(token, 1, buffer.ptr, needed, &needed) == 0) return error.TokenUserQueryFailed;
        if (needed < @sizeOf(Native.TokenUser) or needed > buffer.len) return error.InvalidTokenUser;
        const info: *const Native.TokenUser = @ptrCast(buffer.ptr);
        const first = @intFromPtr(buffer.ptr);
        const address = @intFromPtr(info.sid);
        if (address < first or address - first >= needed) return error.InvalidTokenUser;
        if (address - first < @sizeOf(Native.TokenUser) or address % 4 != 0) return error.InvalidTokenUser;
        const sid = sidAt(buffer[0..needed], address - first) catch return error.InvalidTokenUser;
        // Native validation is safe only after the complete SID fits the buffer.
        if (Native.IsValidSid(sid.ptr) == 0 or Native.GetLengthSid(sid.ptr) != sid.len) return error.InvalidTokenUser;
        return .{ .allocator = allocator, .sid = try allocator.dupe(u8, sid) };
    }

    pub fn deinit(self: *CurrentUser) void {
        self.allocator.free(self.sid);
        self.* = undefined;
    }
};

fn requireProcessContext() !void {
    var token: windows.HANDLE = undefined;
    if (Native.OpenThreadToken(windows.GetCurrentThread(), 8, 1, &token) != 0) {
        windows.CloseHandle(token);
        return error.UnsupportedIdentityContext;
    }
    if (windows.GetLastError() != .NO_TOKEN) return error.ThreadTokenQueryFailed;
}

/// Both inputs are bounded bytes, never unbounded native pointers.
pub fn classifyDescriptor(bytes: []const u8, caller_sid: []const u8, kind: Kind) !void {
    if (bytes.len < 20 or bytes.len > 1024 * 1024 or bytes[0] != 1 or bytes[1] != 0) return error.MalformedDescriptor;
    const control = read16(bytes, 2);
    if ((control & 0x8000) == 0 or (control & 0x00c0) != 0) return error.MalformedDescriptor;
    const caller = try sidAt(caller_sid, 0);
    if (caller.len != caller_sid.len) return error.MalformedDescriptor;
    const owner_offset = read32(bytes, 4);
    const group_offset = read32(bytes, 8);
    const sacl_offset = read32(bytes, 12);
    const dacl_offset = read32(bytes, 16);
    const owner = try descriptorSid(bytes, owner_offset);
    const group = try descriptorSid(bytes, group_offset);
    const sacl = try descriptorAcl(bytes, sacl_offset);
    const dacl = try descriptorAcl(bytes, dacl_offset);
    // Reject offset aliasing into another structure. Equal owner/group SIDs may
    // share one complete range, but an ACL must never overlap a SID or other ACL.
    if (overlap(owner_offset, owner.len, group_offset, group.len) and
        !(owner_offset == group_offset and owner.len == group.len)) return error.MalformedDescriptor;
    if (overlap(owner_offset, owner.len, dacl_offset, dacl.len) or
        overlap(owner_offset, owner.len, sacl_offset, sacl.len) or
        overlap(group_offset, group.len, dacl_offset, dacl.len) or
        overlap(group_offset, group.len, sacl_offset, sacl.len) or
        overlap(dacl_offset, dacl.len, sacl_offset, sacl.len)) return error.MalformedDescriptor;
    if (!std.mem.eql(u8, owner, caller) or (control & 0x1004) != 0x1004 or dacl.len == 0) return error.PrivatePolicyRejected;
    // No optional audit/resource-manager descriptor layout is needed by this
    // dedicated installation policy. Refuse it instead of asserting privacy.
    if (sacl.len != 0 or (control & 0x4010) != 0) return error.PrivatePolicyRejected;
    if (read16(dacl, 4) != 1) return error.PrivatePolicyRejected;
    const ace_size = read16(dacl, 10);
    const ace = dacl[8..][0..ace_size];
    const flags: u8 = if (kind == .directory) 3 else 0;
    if (ace[0] != 0 or ace[1] != flags) return error.PrivatePolicyRejected;
    if (read32(ace, 4) != 0x001f_01ff) return error.PrivatePolicyRejected;
    if (!std.mem.eql(u8, try sidAt(ace, 8), caller)) return error.PrivatePolicyRejected;
}

fn read16(bytes: []const u8, offset: usize) u16 {
    return std.mem.readInt(u16, bytes[offset..][0..2], .little);
}

fn read32(bytes: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, bytes[offset..][0..4], .little);
}

fn sidAt(bytes: []const u8, offset: usize) error{MalformedDescriptor}![]const u8 {
    if (offset > bytes.len or bytes.len - offset < 8) return error.MalformedDescriptor;
    const rest = bytes[offset..];
    if (rest[0] != 1 or rest[1] > 15) return error.MalformedDescriptor;
    const size = 8 + @as(usize, rest[1]) * 4;
    if (size > rest.len) return error.MalformedDescriptor;
    return rest[0..size];
}

fn descriptorSid(bytes: []const u8, offset: usize) ![]const u8 {
    if (offset == 0) return &.{};
    if (offset < 20 or offset % 4 != 0) return error.MalformedDescriptor;
    return sidAt(bytes, offset);
}

fn descriptorAcl(bytes: []const u8, offset: usize) ![]const u8 {
    if (offset == 0) return &.{};
    if (offset < 20 or offset % 4 != 0 or offset > bytes.len or bytes.len - offset < 8) return error.MalformedDescriptor;
    const rest = bytes[offset..];
    if ((rest[0] != 2 and rest[0] != 4) or rest[1] != 0 or read16(rest, 6) != 0) return error.MalformedDescriptor;
    const size = read16(rest, 2);
    if (size < 8 or size > rest.len or size % 4 != 0) return error.MalformedDescriptor;
    const acl = rest[0..size];
    var cursor: usize = 8;
    for (0..read16(acl, 4)) |_| {
        if (acl.len - cursor < 4) return error.MalformedDescriptor;
        const ace_size = read16(acl, cursor + 2);
        if (ace_size < 4 or ace_size % 4 != 0 or ace_size > acl.len - cursor) return error.MalformedDescriptor;
        const ace = acl[cursor..][0..ace_size];
        // Standard allow/deny/audit/alarm ACEs have a mask and one complete SID.
        // Other ACE types remain structurally bounded and are refused by policy.
        if (ace[0] <= 3) {
            if (ace_size < 16) return error.MalformedDescriptor;
            const sid = try sidAt(ace, 8);
            if (sid.len != ace.len - 8) return error.MalformedDescriptor;
        }
        cursor += ace_size;
    }
    return acl;
}

fn overlap(a: usize, a_len: usize, b: usize, b_len: usize) bool {
    // Every nonempty range was bounded above against the same descriptor.
    return a_len != 0 and b_len != 0 and a < b + b_len and b < a + a_len;
}

/// The caller retains the handle. No payload or pathname is accessed here.
pub fn inspect(handle: windows.HANDLE, kind: Kind, user: *const CurrentUser) !Proof {
    if (builtin.os.tag != .windows) return error.UnsupportedPlatform;
    try requireProcessContext();
    if (handle == windows.INVALID_HANDLE_VALUE or @intFromPtr(handle) == 0) return error.InvalidHandle;
    const file_type = Native.GetFileType(handle);
    if (file_type == 0 and windows.GetLastError() == .INVALID_HANDLE) return error.InvalidHandle;
    if (file_type != 1) return error.UnsupportedObjectType;
    const before = try handleInfo(handle, kind);
    var device: windows.FILE.FS_DEVICE_INFORMATION = undefined;
    var iosb: windows.IO_STATUS_BLOCK = undefined;
    if (windows.ntdll.NtQueryVolumeInformationFile(handle, &iosb, &device, @sizeOf(@TypeOf(device)), .Device) != .SUCCESS) return error.VolumeDeviceQueryFailed;
    if ((device.Characteristics & 0x10) != 0) return error.RemoteFilesystem;
    if (@as(u32, @bitCast(device.DeviceType)) != 7) return error.UnsupportedVolumeDevice;
    var filesystem: [32]u16 = @splat(0);
    var serial: u32 = 0;
    var flags: u32 = 0;
    if (Native.GetVolumeInformationByHandleW(handle, null, 0, &serial, null, &flags, &filesystem, filesystem.len) == 0) return error.VolumeInformationQueryFailed;
    const name_len = std.mem.indexOfScalar(u16, &filesystem, 0) orelse return error.UnsupportedFilesystem;
    if (!std.mem.eql(u16, filesystem[0..name_len], &.{ 'N', 'T', 'F', 'S' })) return error.UnsupportedFilesystem;
    if ((flags & 8) == 0) return error.PersistentAclUnavailable;
    if (serial != before.volume_serial) return error.ConcurrentModification;
    var descriptor: ?*anyopaque = null;
    defer if (descriptor) |value| { _ = Native.LocalFree(value); };
    if (Native.GetSecurityInfo(handle, 1, 5, null, null, null, null, &descriptor) != 0) return error.SecurityQueryFailed;
    const sd = descriptor orelse return error.SecurityQueryFailed;
    // GetSecurityInfo transfers a LocalAlloc self-relative descriptor. Bound its
    // backing allocation before any offset parsing or native length traversal.
    const allocated = Native.LocalSize(sd);
    if (allocated < 20 or allocated > 1024 * 1024) return error.SecurityDescriptorSizeFailed;
    const raw: [*]const u8 = @ptrCast(sd);
    try classifyDescriptor(raw[0..allocated], user.sid, kind);
    const length = Native.GetSecurityDescriptorLength(sd);
    if (length < 20 or length > allocated) return error.SecurityDescriptorSizeFailed;
    try classifyDescriptor(raw[0..length], user.sid, kind);
    const after = try handleInfo(handle, kind);
    if (before.volume_serial != after.volume_serial or before.file_index_high != after.file_index_high or
        before.file_index_low != after.file_index_low or before.attributes != after.attributes or
        before.links != after.links) return error.ConcurrentModification;
    return .{ .volume_serial = after.volume_serial, .file_index = (@as(u64, after.file_index_high) << 32) | after.file_index_low, .kind = kind };
}

fn handleInfo(handle: windows.HANDLE, kind: Kind) !Native.ByHandleInfo {
    var info: Native.ByHandleInfo = undefined;
    if (Native.GetFileInformationByHandle(handle, &info) == 0) {
        if (windows.GetLastError() == .INVALID_HANDLE) return error.InvalidHandle;
        return error.FileInformationQueryFailed;
    }
    if ((info.attributes & 0x400) != 0) return error.ReparsePoint;
    const is_directory = (info.attributes & 0x10) != 0;
    if (is_directory != (kind == .directory)) return error.WrongKind;
    if (kind == .file and info.links != 1) return error.MultipleLinks;
    return info;
}

// Narrow ABI declarations from Windows SDK 10.0.26100.0. Native allocation and
// token handles never escape; the only retained allocation is CurrentUser.sid.
const Native = struct {
    const TokenUser = extern struct { sid: *anyopaque, attributes: u32 };
    const ByHandleInfo = extern struct {
        attributes: u32,
        creation_time: [2]u32,
        access_time: [2]u32,
        write_time: [2]u32,
        volume_serial: u32,
        size_high: u32,
        size_low: u32,
        links: u32,
        file_index_high: u32,
        file_index_low: u32,
    };
    extern "advapi32" fn OpenProcessToken(windows.HANDLE, u32, *windows.HANDLE) callconv(.winapi) c_int;
    extern "advapi32" fn OpenThreadToken(windows.HANDLE, u32, c_int, *windows.HANDLE) callconv(.winapi) c_int;
    extern "advapi32" fn GetTokenInformation(windows.HANDLE, u32, ?*anyopaque, u32, *u32) callconv(.winapi) c_int;
    extern "advapi32" fn IsValidSid(*const anyopaque) callconv(.winapi) c_int;
    extern "advapi32" fn GetLengthSid(*const anyopaque) callconv(.winapi) u32;
    extern "advapi32" fn GetSecurityInfo(windows.HANDLE, u32, u32, ?*?*anyopaque, ?*?*anyopaque, ?*?*anyopaque, ?*?*anyopaque, *?*anyopaque) callconv(.winapi) u32;
    extern "advapi32" fn GetSecurityDescriptorLength(*const anyopaque) callconv(.winapi) u32;
    extern "kernel32" fn GetFileType(windows.HANDLE) callconv(.winapi) u32;
    extern "kernel32" fn GetFileInformationByHandle(windows.HANDLE, *ByHandleInfo) callconv(.winapi) c_int;
    extern "kernel32" fn GetVolumeInformationByHandleW(windows.HANDLE, ?[*]u16, u32, ?*u32, ?*u32, ?*u32, ?[*]u16, u32) callconv(.winapi) c_int;
    extern "kernel32" fn LocalFree(?*anyopaque) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn LocalSize(*anyopaque) callconv(.winapi) usize;
};

// Test construction only. Windows SDK 10.0.26100.0: processthreadsapi.h,
// securitybaseapi.h, shared/sddl.h, fileapi.h and winnt.h. No fixture marker is proof.
const T = struct {
    const a = std.testing.allocator;
    const iog = @import("iog");
    extern "advapi32" fn OpenProcessToken(windows.HANDLE, u32, *windows.HANDLE) callconv(.winapi) c_int;
    extern "advapi32" fn OpenThreadToken(windows.HANDLE, u32, c_int, *windows.HANDLE) callconv(.winapi) c_int;
    extern "advapi32" fn GetTokenInformation(windows.HANDLE, u32, ?*anyopaque, u32, *u32) callconv(.winapi) c_int;
    extern "advapi32" fn IsValidSid(*const anyopaque) callconv(.winapi) c_int;
    extern "advapi32" fn GetLengthSid(*const anyopaque) callconv(.winapi) u32;
    extern "advapi32" fn ConvertSidToStringSidW(*const anyopaque, *?[*:0]u16) callconv(.winapi) c_int;
    extern "advapi32" fn ConvertStringSecurityDescriptorToSecurityDescriptorW([*:0]const u16, u32, *?*anyopaque, *u32) callconv(.winapi) c_int;
    extern "advapi32" fn GetSecurityDescriptorDacl(*anyopaque, *c_int, *?*anyopaque, *c_int) callconv(.winapi) c_int;
    extern "advapi32" fn SetSecurityInfo(windows.HANDLE, u32, u32, ?*anyopaque, ?*anyopaque, ?*anyopaque, ?*anyopaque) callconv(.winapi) u32;
    extern "advapi32" fn ImpersonateSelf(u32) callconv(.winapi) c_int;
    extern "advapi32" fn RevertToSelf() callconv(.winapi) c_int;
    extern "kernel32" fn LocalFree(?*anyopaque) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn GetProcessHandleCount(windows.HANDLE, *u32) callconv(.winapi) c_int;
    extern "kernel32" fn CreateFileW([*:0]const u16, u32, u32, ?*anyopaque, u32, u32, ?windows.HANDLE) callconv(.winapi) windows.HANDLE;
    extern "kernel32" fn CreateHardLinkW([*:0]const u16, [*:0]const u16, ?*anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn SetFileAttributesW([*:0]const u16, u32) callconv(.winapi) c_int;

    const TokenUser = extern struct { sid: *anyopaque, attributes: u32 };
    const Descriptor = struct {
        raw: *anyopaque,
        bytes: []u8,
        fn deinit(self: Descriptor) void { _ = LocalFree(self.raw); }
    };

    fn native() !void {
        if (builtin.os.tag != .windows) return error.SkipZigTest;
    }

    fn currentUser(allocator: Allocator) !CurrentUser {
        return CurrentUser.init(allocator) catch |err| {
            try std.testing.expectEqualStrings("accepted", @errorName(err));
            return err;
        };
    }

    /// Independent test oracle: query the real process token, validate, and copy.
    fn processSid() ![]u8 {
        var token: windows.HANDLE = undefined;
        if (OpenProcessToken(windows.GetCurrentProcess(), 8, &token) == 0) return error.FixtureTokenOpenFailed;
        defer windows.CloseHandle(token);
        var needed: u32 = 0;
        if (GetTokenInformation(token, 1, null, 0, &needed) != 0 or windows.GetLastError() != .INSUFFICIENT_BUFFER) return error.FixtureTokenSizeFailed;
        if (needed < @sizeOf(TokenUser) or needed > 65536) return error.FixtureTokenSizeFailed;
        const buffer = try a.alignedAlloc(u8, .of(TokenUser), needed);
        defer a.free(buffer);
        if (GetTokenInformation(token, 1, buffer.ptr, needed, &needed) == 0) return error.FixtureTokenQueryFailed;
        const info: *const TokenUser = @ptrCast(buffer.ptr);
        const start = @intFromPtr(buffer.ptr);
        const sid_start = @intFromPtr(info.sid);
        if (sid_start < start or sid_start - start > buffer.len - 8) return error.FixtureSidInvalid;
        const offset = sid_start - start;
        const sid_len = 8 + @as(usize, buffer[offset + 1]) * 4;
        if (sid_len > buffer.len - offset or IsValidSid(info.sid) == 0 or GetLengthSid(info.sid) != sid_len) return error.FixtureSidInvalid;
        return a.dupe(u8, buffer[offset..][0..sid_len]);
    }

    fn sidText(sid: []const u8) ![]u8 {
        var raw: ?[*:0]u16 = null;
        if (ConvertSidToStringSidW(sid.ptr, &raw) == 0) return error.FixtureSidConversionFailed;
        defer _ = LocalFree(@ptrCast(raw.?));
        return std.unicode.utf16LeToUtf8Alloc(a, std.mem.span(raw.?));
    }

    fn convert(sddl: []const u8) !Descriptor {
        const wide = try std.unicode.utf8ToUtf16LeAllocZ(a, sddl);
        defer a.free(wide);
        var raw: ?*anyopaque = null;
        var size: u32 = 0;
        if (ConvertStringSecurityDescriptorToSecurityDescriptorW(wide.ptr, 1, &raw, &size) == 0) return error.FixtureDescriptorConversionFailed;
        errdefer _ = LocalFree(raw);
        if (size < 20 or size > 65536) return error.FixtureDescriptorSizeFailed;
        const bytes: [*]u8 = @ptrCast(raw.?);
        return .{ .raw = raw.?, .bytes = bytes[0..size] };
    }

    fn descriptor(sid: []const u8, kind: Kind, policy: []const u8) !Descriptor {
        const name = try sidText(sid);
        defer a.free(name);
        const flags: []const u8 = if (kind == .directory) "OICI" else "";
        const sddl = try std.fmt.allocPrint(a, "O:{s}D:{s}(A;{s};FA;;;{s})", .{ name, policy, flags, name });
        defer a.free(sddl);
        return convert(sddl);
    }

    fn u32at(bytes: []const u8, offset: usize) u32 { return std.mem.readInt(u32, bytes[offset..][0..4], .little); }
    fn u16at(bytes: []const u8, offset: usize) u16 { return std.mem.readInt(u16, bytes[offset..][0..2], .little); }
    fn put32(bytes: []u8, offset: usize, value: u32) void { std.mem.writeInt(u32, bytes[offset..][0..4], value, .little); }
    fn put16(bytes: []u8, offset: usize, value: u16) void { std.mem.writeInt(u16, bytes[offset..][0..2], value, .little); }

    fn handleCount() !u32 {
        var value: u32 = 0;
        if (GetProcessHandleCount(windows.GetCurrentProcess(), &value) == 0) return error.FixtureHandleCountFailed;
        return value;
    }

    const Fixture = struct {
        root: []u8,
        path: []u8,
        dir: std.Io.Dir,
        fn init(label: []const u8) !Fixture {
            var env = try iog.environMap(a);
            defer env.deinit();
            // The protected fixture is provisioned outside the repository (a
            // protected volume carrying `.mw04-owned-fixture`). Without it
            // these tests cannot run anywhere, so they skip instead of
            // reporting a product failure.
            const root = try a.dupe(u8, env.get("PZ_MW04_FIXTURE_ROOT") orelse return error.SkipZigTest);
            errdefer a.free(root);
            if (!std.fs.path.isAbsolute(root)) return error.InvalidProtectedFixture;
            const parent = try std.Io.Dir.openDirAbsolute(iog.get(), root, .{ .follow_symlinks = false });
            defer parent.close(iog.get());
            const marker = try parent.readFileAlloc(iog.get(), ".mw04-owned-fixture", a, .limited(128));
            defer a.free(marker);
            if (!std.mem.eql(u8, marker, "pz-mw04-synthetic-v1\n")) return error.InvalidProtectedFixture;
            const relative = try std.fs.path.join(a, &.{ "cases", label });
            defer a.free(relative);
            try parent.createDir(iog.get(), relative, .default_dir);
            const dir = try parent.openDir(iog.get(), relative, .{ .follow_symlinks = false });
            errdefer dir.close(iog.get());
            const path = try std.fs.path.join(a, &.{ root, relative });
            return .{ .root = root, .path = path, .dir = dir };
        }
        fn deinit(self: *Fixture) void {
            self.dir.close(iog.get());
            a.free(self.root);
            a.free(self.path);
        }
        fn wide(self: *const Fixture, name: []const u8) ![:0]u16 {
            const path = try std.fs.path.join(a, &.{ self.path, name });
            defer a.free(path);
            return std.unicode.utf8ToUtf16LeAllocZ(a, path);
        }
        fn open(self: *const Fixture, name: []const u8, access: u32) !windows.HANDLE {
            const path = try self.wide(name);
            defer a.free(path);
            const handle = CreateFileW(path.ptr, access, 7, null, 3, 0x0220_0000, null);
            if (handle == windows.INVALID_HANDLE_VALUE) return error.FixtureOpenFailed;
            return handle;
        }
        fn write(self: *const Fixture, name: []const u8, bytes: []const u8) !void {
            try self.dir.writeFile(iog.get(), .{ .sub_path = name, .data = bytes });
        }
        fn unchanged(self: *const Fixture, name: []const u8, bytes: []const u8) !void {
            const actual = try self.dir.readFileAlloc(iog.get(), name, a, .limited(128));
            defer a.free(actual);
            try std.testing.expectEqualStrings(bytes, actual);
        }
    };

    fn apply(handle: windows.HANDLE, descriptor_value: Descriptor, protected: bool) !void {
        var present: c_int = 0;
        var defaulted: c_int = 0;
        var dacl: ?*anyopaque = null;
        if (GetSecurityDescriptorDacl(descriptor_value.raw, &present, &dacl, &defaulted) == 0 or present == 0) return error.FixtureDaclFailed;
        const flags: u32 = if (protected) 0x8000_0004 else 0x2000_0004;
        if (SetSecurityInfo(handle, 1, flags, null, null, dacl, null) != 0) return error.FixtureSetSecurityFailed;
    }

    fn outcome(handle: windows.HANDLE, kind: Kind, user: *const CurrentUser) []const u8 {
        _ = inspect(handle, kind, user) catch |err| return @errorName(err);
        return "accepted";
    }
    fn classified(bytes: []const u8, sid: []const u8, kind: Kind) []const u8 {
        classifyDescriptor(bytes, sid, kind) catch |err| return @errorName(err);
        return "accepted";
    }
};

test "MW04D1 current identity owns actual TokenUser and survives temporary evidence destruction" {
    try T.native();
    var first = try T.currentUser(T.a);
    defer first.deinit();
    var second = try T.currentUser(T.a);
    defer second.deinit();
    const actual = try T.processSid();
    defer T.a.free(actual);
    try std.testing.expectEqual(@as(c_int, 1), T.IsValidSid(first.sid.ptr));
    try std.testing.expectEqual(@as(usize, T.GetLengthSid(first.sid.ptr)), first.sid.len);
    try std.testing.expectEqualSlices(u8, actual, first.sid);
    try std.testing.expectEqualSlices(u8, first.sid, second.sid);
    try std.testing.expect(first.sid.ptr != second.sid.ptr);
    {
        const temporary = try T.a.dupe(u8, actual);
        defer T.a.free(temporary);
        const descriptor_value = try T.descriptor(temporary, .file, "P");
        defer descriptor_value.deinit();
        try classifyDescriptor(descriptor_value.bytes, temporary, .file);
        @memset(temporary, 0);
        @memset(descriptor_value.bytes, 0);
    }
    try std.testing.expectEqualSlices(u8, actual, first.sid);
    const before = try T.handleCount();
    var reached_success = false;
    for (0..64) |fail_index| {
        var failing = std.testing.FailingAllocator.init(T.a, .{ .fail_index = fail_index });
        if (CurrentUser.init(failing.allocator())) |value| {
            {
                var user = value;
                defer user.deinit();
                try std.testing.expectEqualSlices(u8, actual, user.sid);
            }
            try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
            try std.testing.expect(!failing.has_induced_failure);
            reached_success = true;
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, @as(anyerror, err));
            try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        }
        try std.testing.expectEqual(before, try T.handleCount());
    }
    try std.testing.expect(reached_success);
    try std.testing.expectEqual(before, try T.handleCount());
}

test "MW04D1 self impersonation refuses thread identity and reverts" {
    try T.native();
    var token: windows.HANDLE = undefined;
    if (T.OpenThreadToken(windows.GetCurrentThread(), 8, 1, &token) != 0) {
        windows.CloseHandle(token);
        return error.FixtureAlreadyImpersonating;
    }
    if (windows.GetLastError() != .NO_TOKEN) return error.FixtureThreadTokenProbeFailed;
    if (T.ImpersonateSelf(2) == 0) return error.FixtureImpersonationUnavailable;
    {
        defer if (T.RevertToSelf() == 0) @panic("fixture must revert self impersonation");
        if (CurrentUser.init(T.a)) |value| {
            var user = value;
            user.deinit();
            return error.TestUnexpectedResult;
        } else |err| try std.testing.expectEqual(error.UnsupportedIdentityContext, @as(anyerror, err));
    }
    var user = try T.currentUser(T.a);
    defer user.deinit();
}

test "MW04D1 descriptor accepts exact caller file and directory policy" {
    try T.native();
    const sid = try T.processSid();
    defer T.a.free(sid);
    const file = try T.descriptor(sid, .file, "P");
    defer file.deinit();
    const directory = try T.descriptor(sid, .directory, "P");
    defer directory.deinit();
    const summary = try std.fmt.allocPrint(T.a, "file={s} directory={s}", .{ T.classified(file.bytes, sid, .file), T.classified(directory.bytes, sid, .directory) });
    defer T.a.free(summary);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "file=accepted directory=accepted"
    ).expectEqual(summary);
}

test "MW04D1 descriptor refuses ambiguous ownership permissions and ACE forms" {
    try T.native();
    const sid = try T.processSid();
    defer T.a.free(sid);
    const text = try T.sidText(sid);
    defer T.a.free(text);
    const templates = [_][]const u8{
        "O:SYD:P(A;;FA;;;{s})", // foreign owner
        "D:P(A;;FA;;;{s})", // absent owner
        "O:{s}D:NO_ACCESS_CONTROL", // null DACL
        "O:{s}", // absent DACL
        "O:{s}D:(A;;FA;;;{s})", // unprotected
        "O:{s}D:P", // empty ACL
        "O:{s}D:P(A;;FA;;;{s})(A;;FA;;;SY)",
        "O:{s}D:P(A;;FA;;;{s})(A;;FR;;;{s})",
        "O:{s}D:P(A;;FA;;;BA)",
        "O:{s}D:P(A;;FA;;;BU)",
        "O:{s}D:P(A;;FA;;;WD)",
        "O:{s}D:P(D;;FA;;;{s})", // deny
        "O:{s}D:P(A;ID;FA;;;{s})", // inherited
        "O:{s}D:P(A;OI;FA;;;{s})", // wrong flags
        "O:{s}D:P(A;;FR;;;{s})", // weaker mask
        "O:{s}D:P(A;;0x011f01ff;;;{s})", // extra access bit
    };
    for (templates) |template| {
        // Runtime templates have one or two SID substitutions; no policy logic.
        var parts: std.Io.Writer.Allocating = .init(T.a);
        defer parts.deinit();
        var rest = template;
        while (std.mem.indexOf(u8, rest, "{s}")) |at| {
            try parts.writer.writeAll(rest[0..at]);
            try parts.writer.writeAll(text);
            rest = rest[at + 3..];
        }
        try parts.writer.writeAll(rest);
        const descriptor_value = try T.convert(parts.written());
        defer descriptor_value.deinit();
        try std.testing.expectError(error.PrivatePolicyRejected, classifyDescriptor(descriptor_value.bytes, sid, .file));
    }
    const baseline = try T.descriptor(sid, .file, "P");
    defer baseline.deinit();
    const null_dacl = try T.a.dupe(u8, baseline.bytes);
    defer T.a.free(null_dacl);
    T.put32(null_dacl, 16, 0);
    try std.testing.expectError(error.PrivatePolicyRejected, classifyDescriptor(null_dacl, sid, .file));
    const acl = T.u32at(baseline.bytes, 16);
    for ([_]u8{ 2, 5, 9, 0xff }) |ace_type| {
        const modified = try T.a.dupe(u8, baseline.bytes);
        defer T.a.free(modified);
        modified[acl + 8] = ace_type;
        try std.testing.expectError(error.PrivatePolicyRejected, classifyDescriptor(modified, sid, .file));
    }
    try std.testing.expectError(error.PrivatePolicyRejected, classifyDescriptor(baseline.bytes, sid, .directory));
    const directory = try T.descriptor(sid, .directory, "P");
    defer directory.deinit();
    try std.testing.expectError(error.PrivatePolicyRejected, classifyDescriptor(directory.bytes, sid, .file));
}

test "MW04D1 bounded descriptor rejects truncated overflow and invalid SID ACL ACE layout" {
    try T.native();
    const sid = try T.processSid();
    defer T.a.free(sid);
    const base = try T.descriptor(sid, .file, "P");
    defer base.deinit();
    const owner: usize = T.u32at(base.bytes, 4);
    const acl: usize = T.u32at(base.bytes, 16);
    const ace = acl + 8;
    const ace_sid = ace + 8;
    const cuts = [_]usize{ 0, 1, 19, owner + 7, owner + sid.len - 1, acl + 7, acl + T.u16at(base.bytes, acl + 2) - 1, ace + 3, ace_sid + 7 };
    for (cuts) |cut| try std.testing.expectError(error.MalformedDescriptor, classifyDescriptor(base.bytes[0..cut], sid, .file));
    const Mutation = struct { offset: usize, width: u8, value: u32 };
    const mutations = [_]Mutation{
        .{ .offset = 0, .width = 1, .value = 2 },
        .{ .offset = 2, .width = 2, .value = 0x1004 }, // absolute layout
        .{ .offset = 4, .width = 4, .value = 0xffff_fffc },
        .{ .offset = 4, .width = 4, .value = 19 }, // unaligned/in-header
        .{ .offset = 8, .width = 4, .value = 0xffff_ffff }, // group still bounded
        .{ .offset = 12, .width = 4, .value = 0xffff_ffff }, // SACL still bounded
        .{ .offset = 16, .width = 4, .value = 0xffff_fffc },
        .{ .offset = acl, .width = 1, .value = 0xff },
        .{ .offset = acl + 2, .width = 2, .value = 7 },
        .{ .offset = acl + 2, .width = 2, .value = 0xffff },
        .{ .offset = acl + 4, .width = 2, .value = 0xffff },
        .{ .offset = ace + 2, .width = 2, .value = 0 },
        .{ .offset = ace + 2, .width = 2, .value = 7 },
        .{ .offset = ace + 2, .width = 2, .value = 0xffff },
        .{ .offset = owner, .width = 1, .value = 2 },
        .{ .offset = owner + 1, .width = 1, .value = 0xff },
        .{ .offset = ace_sid, .width = 1, .value = 2 },
        .{ .offset = ace_sid + 1, .width = 1, .value = 0xff },
    };
    for (mutations) |mutation| {
        const changed = try T.a.dupe(u8, base.bytes);
        defer T.a.free(changed);
        switch (mutation.width) {
            1 => changed[mutation.offset] = @intCast(mutation.value),
            2 => T.put16(changed, mutation.offset, @intCast(mutation.value)),
            4 => T.put32(changed, mutation.offset, mutation.value),
            else => return error.InvalidFixtureMutation,
        }
        try std.testing.expectError(error.MalformedDescriptor, classifyDescriptor(changed, sid, .file));
    }
    try std.testing.expectError(error.MalformedDescriptor, classifyDescriptor(base.bytes, sid[0..7], .file));
}

test "MW04D1 held private file and directory repeat identity without payload mutation" {
    try T.native();
    var fixture = try T.Fixture.init("mw04d1-private");
    defer fixture.deinit();
    var user = try T.currentUser(T.a);
    defer user.deinit();
    try fixture.write("private.txt", "existing-content\n");
    const file = try fixture.open("private.txt", 0x8006_0100);
    defer windows.CloseHandle(file);
    const directory = try fixture.open("", 0x0006_0080);
    defer windows.CloseHandle(directory);
    const file_sd = try T.descriptor(user.sid, .file, "P");
    defer file_sd.deinit();
    const dir_sd = try T.descriptor(user.sid, .directory, "P");
    defer dir_sd.deinit();
    try T.apply(file, file_sd, true);
    try T.apply(directory, dir_sd, true);
    const first = try inspect(file, .file, &user);
    const repeated = try inspect(file, .file, &user);
    const dir_first = try inspect(directory, .directory, &user);
    const dir_repeated = try inspect(directory, .directory, &user);
    const read_only = try fixture.wide("private.txt");
    defer T.a.free(read_only);
    if (T.SetFileAttributesW(read_only.ptr, 0x21) == 0) return error.FixtureAttributesFailed;
    defer if (T.SetFileAttributesW(read_only.ptr, 0x20) == 0) @panic("fixture readonly cleanup failed");
    const readonly = try inspect(file, .file, &user);
    const summary = try std.fmt.allocPrint(T.a, "file_stable={} dir_stable={} distinct={} same_volume={} kinds={s}/{s} readonly_stable={}", .{
        first.file_index == repeated.file_index and first.volume_serial == repeated.volume_serial,
        dir_first.file_index == dir_repeated.file_index and dir_first.volume_serial == dir_repeated.volume_serial,
        first.file_index != dir_first.file_index, first.volume_serial == dir_first.volume_serial,
        @tagName(first.kind), @tagName(dir_first.kind), readonly.file_index == first.file_index and readonly.volume_serial == first.volume_serial,
    });
    defer T.a.free(summary);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "file_stable=true dir_stable=true distinct=true same_volume=true kinds=file/directory readonly_stable=true"
    ).expectEqual(summary);
    try fixture.unchanged("private.txt", "existing-content\n");
}

test "MW04D1 real ACLs reject permissive extra principal unprotected and changed security" {
    try T.native();
    var fixture = try T.Fixture.init("mw04d1-acls");
    defer fixture.deinit();
    var user = try T.currentUser(T.a);
    defer user.deinit();
    try fixture.write("mutable.txt", "untouched\n");
    const file = try fixture.open("mutable.txt", 0x8006_0180);
    defer windows.CloseHandle(file);
    const private = try T.descriptor(user.sid, .file, "P");
    defer private.deinit();
    const sid = try T.sidText(user.sid);
    defer T.a.free(sid);
    const everyone_text = try std.fmt.allocPrint(T.a, "O:{s}D:P(A;;FA;;;WD)", .{sid});
    defer T.a.free(everyone_text);
    const everyone = try T.convert(everyone_text);
    defer everyone.deinit();
    const extra_text = try std.fmt.allocPrint(T.a, "O:{s}D:P(A;;FA;;;{s})(A;;FA;;;SY)", .{sid, sid});
    defer T.a.free(extra_text);
    const extra = try T.convert(extra_text);
    defer extra.deinit();
    try T.apply(file, private, true);
    _ = try inspect(file, .file, &user);
    try T.apply(file, everyone, true);
    try std.testing.expectError(error.PrivatePolicyRejected, inspect(file, .file, &user));
    try T.apply(file, extra, true);
    try std.testing.expectError(error.PrivatePolicyRejected, inspect(file, .file, &user));
    try T.apply(file, private, false);
    try std.testing.expectError(error.PrivatePolicyRejected, inspect(file, .file, &user));
    try T.apply(file, private, true);
    _ = try inspect(file, .file, &user);
    // A metadata-only handle cannot query owner/DACL: query failure is explicit.
    const no_security = try fixture.open("mutable.txt", 0x80);
    defer windows.CloseHandle(no_security);
    try std.testing.expectError(error.SecurityQueryFailed, inspect(no_security, .file, &user));
    try fixture.unchanged("mutable.txt", "untouched\n");
}

test "MW04D1 held leaf reparse hardlink wrong kind invalid handle refuse with sentinel intact" {
    try T.native();
    var fixture = try T.Fixture.init("mw04d1-links");
    defer fixture.deinit();
    var user = try T.currentUser(T.a);
    defer user.deinit();
    try fixture.write("single.txt", "hardlink-sentinel\n");
    const file = try fixture.open("single.txt", 0x8006_0080);
    defer windows.CloseHandle(file);
    const descriptor_value = try T.descriptor(user.sid, .file, "P");
    defer descriptor_value.deinit();
    try T.apply(file, descriptor_value, true);
    _ = try inspect(file, .file, &user);
    const source = try fixture.wide("single.txt");
    defer T.a.free(source);
    const alias = try fixture.wide("alias.txt");
    defer T.a.free(alias);
    if (T.CreateHardLinkW(alias.ptr, source.ptr, null) == 0) return error.FixtureHardlinkUnavailable;
    const hardlink = T.outcome(file, .file, &user);
    const wrong_kind = T.outcome(file, .directory, &user);
    const directory = try fixture.open("", 0x80);
    defer windows.CloseHandle(directory);
    const directory_as_file = T.outcome(directory, .file, &user);
    const link_path = try std.fs.path.join(T.a, &.{ fixture.root, "link_fixture", "redirect" });
    defer T.a.free(link_path);
    const link_wide = try std.unicode.utf8ToUtf16LeAllocZ(T.a, link_path);
    defer T.a.free(link_wide);
    const link = T.CreateFileW(link_wide.ptr, 0x80, 7, null, 3, 0x0220_0000, null);
    if (link == windows.INVALID_HANDLE_VALUE) return error.FixtureReparseOpenFailed;
    defer windows.CloseHandle(link);
    const summary = try std.fmt.allocPrint(T.a, "hardlink={s} file_as_dir={s} dir_as_file={s} reparse={s} invalid={s}", .{
        hardlink, wrong_kind, directory_as_file, T.outcome(link, .directory, &user), T.outcome(windows.INVALID_HANDLE_VALUE, .file, &user),
    });
    defer T.a.free(summary);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "hardlink=MultipleLinks file_as_dir=WrongKind dir_as_file=WrongKind reparse=ReparsePoint invalid=InvalidHandle"
    ).expectEqual(summary);
    try fixture.unchanged("single.txt", "hardlink-sentinel\n");
    try fixture.unchanged("alias.txt", "hardlink-sentinel\n");
    const outside = try std.Io.Dir.openDirAbsolute(T.iog.get(), fixture.root, .{});
    defer outside.close(T.iog.get());
    const sentinel = try outside.readFileAlloc(T.iog.get(), "link_target/marker.txt", T.a, .limited(128));
    defer T.a.free(sentinel);
    try std.testing.expectEqualStrings("mw04-link-target\n", sentinel);
}
