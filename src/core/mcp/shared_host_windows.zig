//! Win32 operations for the multi-client loopback BMCP lease. Child processes
//! enter their kill-on-close job atomically as a CreateProcess attribute.
const std = @import("std");
const W = std.os.windows;
const H = W.HANDLE;
const SA = W.SECURITY_ATTRIBUTES;
const Allocator = std.mem.Allocator;
const User = @import("../hub/activity_private_win.zig").CurrentUser;
const Hash = std.crypto.hash.sha2.Sha256;

pub const Security = struct {
    user: User,
    integrity: []u8,
    descriptor: *anyopaque,
    sa: SA,

    pub fn init(a: Allocator) !Security {
        var user = try User.init(a);
        errdefer user.deinit();
        var token: H = undefined;
        if (OpenProcessToken(W.GetCurrentProcess(), 8, &token) == 0) return error.SharedTokenQueryFailed;
        defer W.CloseHandle(token);
        const label = try tokenBytes(a, token, 25);
        defer a.free(label);
        const info: *const PtrSid = @ptrCast(label.ptr);
        const integrity = try a.dupe(u8, info.sid[0..GetLengthSid(info.sid)]);
        errdefer a.free(integrity);
        const level = try sidString(a, integrity);
        defer a.free(level);
        const sid = try sidString(a, user.sid);
        defer a.free(sid);
        const rule = try std.fmt.allocPrint(a, "O:{s}D:P(A;;GA;;;{s})S:(ML;;NRNW;;;{s})", .{ sid, sid, level });
        defer a.free(rule);
        const wide = try std.unicode.wtf8ToWtf16LeAllocZ(a, rule);
        defer a.free(wide);
        var sd: *anyopaque = undefined;
        if (ConvertStringSecurityDescriptorToSecurityDescriptorW(wide.ptr, 1, &sd, null) == 0) return error.SharedDescriptorCreationFailed;
        return .{ .user = user, .integrity = integrity, .descriptor = sd, .sa = .{ .nLength = @sizeOf(SA), .lpSecurityDescriptor = sd, .bInheritHandle = .FALSE } };
    }

    pub fn verify(self: *const Security, handle: H) !void {
        // A different principal may have pre-created an identically named
        // object. Check both its owner and its sole allow ACE before use.
        var sd: ?*anyopaque = null;
        var owner: ?*anyopaque = null;
        var acl: ?*Acl = null;
        var labels: ?*Acl = null;
        // OWNER | DACL | LABEL. Requesting the mandatory label only is
        // permitted with READ_CONTROL, including for ordinary desktop users.
        if (GetSecurityInfo(handle, 6, 0x15, &owner, null, &acl, &labels, &sd) != 0) return error.SharedSecurityQueryFailed;
        defer _ = LocalFree(sd);
        const sid = owner orelse return error.SharedObjectNotPrivate;
        const dacl = acl orelse return error.SharedObjectNotPrivate;
        if (EqualSid(self.user.sid.ptr, sid) == 0 or dacl.count != 1) return error.SharedObjectNotPrivate;
        var ace: *const AllowAce = undefined;
        if (GetAce(dacl, 0, &ace) == 0 or ace.kind != 0 or ace.flags != 0 or
            EqualSid(self.user.sid.ptr, &ace.sid_start) == 0) return error.SharedObjectNotPrivate;
        const label_acl = labels orelse return error.SharedIntegrityPolicyMissing;
        if (label_acl.count != 1 or GetAce(label_acl, 0, &ace) == 0 or ace.kind != 0x11 or ace.flags != 0 or
            ace.mask & 3 != 3 or EqualSid(self.integrity.ptr, &ace.sid_start) == 0)
            return error.SharedIntegrityPolicyMissing;
    }

    pub fn deinit(self: *Security) void {
        _ = LocalFree(self.descriptor);
        self.user.allocator.free(self.integrity);
        self.user.deinit();
    }
};

fn sidString(a: Allocator, sid: []const u8) ![]u8 {
    var wide: [*:0]u16 = undefined;
    if (ConvertSidToStringSidW(sid.ptr, &wide) == 0) return error.SharedSidConversionFailed;
    defer _ = LocalFree(wide);
    return std.unicode.wtf16LeToWtf8Alloc(a, std.mem.span(wide));
}

pub fn hashToken(a: Allocator, hash: *Hash) !void {
    var token: H = undefined;
    if (OpenProcessToken(W.GetCurrentProcess(), 8, &token) == 0) return error.SharedTokenQueryFailed;
    defer W.CloseHandle(token);
    // Tokens for different logons, elevations and integrity levels cannot
    // borrow a more privileged server under the same account SID.
    var stat: TokenStatistics = undefined;
    var n: u32 = 0;
    if (GetTokenInformation(token, 10, &stat, @sizeOf(TokenStatistics), &n) == 0) return error.SharedTokenQueryFailed;
    hash.update(std.mem.asBytes(&stat.authentication));
    // A token may have had individual privileges disabled, or groups made
    // deny-only, without changing its account, logon or integrity level.
    const groups = try tokenBytes(a, token, 2);
    defer a.free(groups);
    const group_start = std.mem.alignForward(usize, @sizeOf(u32), @alignOf(PtrSid));
    if (groups.len < group_start) return error.SharedTokenQueryFailed;
    const group_count = std.mem.readInt(u32, groups[0..4], .little);
    if (group_count > (groups.len - group_start) / @sizeOf(PtrSid)) return error.SharedTokenQueryFailed;
    hash.update(groups[0..4]);
    const entries: [*]const PtrSid = @ptrCast(@alignCast(groups.ptr + group_start));
    for (entries[0..group_count]) |entry| {
        hash.update(std.mem.asBytes(&entry.attributes));
        hash.update(entry.sid[0..GetLengthSid(entry.sid)]);
    }
    const privileges = try tokenBytes(a, token, 3);
    defer a.free(privileges);
    hash.update(privileges);
    var elevation: u32 = 0;
    if (GetTokenInformation(token, 18, &elevation, @sizeOf(u32), &n) == 0) return error.SharedTokenQueryFailed;
    hash.update(std.mem.asBytes(&elevation));
    var sandbox: u32 = 0;
    if (GetTokenInformation(token, 29, &sandbox, @sizeOf(u32), &n) == 0 or sandbox != 0 or IsTokenRestricted(token) != 0)
        return error.SharedRestrictedToken;
    if (GetTokenInformation(token, 25, null, 0, &n) != 0 or W.GetLastError() != .INSUFFICIENT_BUFFER or n < @sizeOf(PtrSid) or n > 65536)
        return error.SharedTokenQueryFailed;
    const label = try a.alignedAlloc(u8, .of(PtrSid), n);
    defer a.free(label);
    if (GetTokenInformation(token, 25, label.ptr, n, &n) == 0) return error.SharedTokenQueryFailed;
    const integrity: *const PtrSid = @ptrCast(label.ptr);
    const len = GetLengthSid(integrity.sid);
    hash.update(integrity.sid[0..len]);
}

fn tokenBytes(a: Allocator, token: H, kind: u32) ![]align(@alignOf(PtrSid)) u8 {
    var size: u32 = 0;
    if (GetTokenInformation(token, kind, null, 0, &size) != 0 or W.GetLastError() != .INSUFFICIENT_BUFFER or size < 4 or size > 1024 * 1024)
        return error.SharedTokenQueryFailed;
    const bytes = try a.alignedAlloc(u8, .of(PtrSid), size);
    errdefer a.free(bytes);
    if (GetTokenInformation(token, kind, bytes.ptr, size, &size) == 0 or size != bytes.len) return error.SharedTokenQueryFailed;
    return bytes;
}

pub fn hashPath(a: Allocator, path: []const u8, is_dir: bool, hash: *Hash) !void {
    const wide = try std.unicode.wtf8ToWtf16LeAllocZ(a, path);
    defer a.free(wide);
    const handle = CreateFileW(wide.ptr, 0x80, 7, null, 3, if (is_dir) 0x02000000 else 0, null);
    if (handle == W.INVALID_HANDLE_VALUE) return error.SharedPathOpenFailed;
    defer W.CloseHandle(handle);
    var stat: FileInfo = undefined;
    if (GetFileInformationByHandle(handle, &stat) == 0 or ((stat.attributes & 16) != 0) != is_dir)
        return error.SharedPathIdentityFailed;
    hash.update(std.mem.asBytes(&stat.volume));
    hash.update(std.mem.asBytes(&stat.index_hi));
    hash.update(std.mem.asBytes(&stat.index_lo));
    if (!is_dir) {
        hash.update(std.mem.asBytes(&stat.write));
        hash.update(std.mem.asBytes(&stat.size_hi));
        hash.update(std.mem.asBytes(&stat.size_lo));
    }
}

pub fn openAlive(job: H, pid: u32) !?H {
    const process = OpenProcess(0x100000 | 0x1000, 0, pid) orelse {
        if (W.GetLastError() == .INVALID_PARAMETER) return null;
        return error.SharedProcessQueryFailed;
    };
    errdefer W.CloseHandle(process);
    var inside: i32 = 0;
    if (IsProcessInJob(process, job, &inside) == 0) return error.SharedProcessQueryFailed;
    if (inside != 0 and WaitForSingleObject(process, 0) == 258) return process;
    W.CloseHandle(process);
    return null;
}

pub fn killOnLastHandle(job: H) !void {
    var limits = std.mem.zeroes(ExtendedLimit);
    limits.basic.flags = 0x2000;
    if (SetInformationJobObject(job, 9, &limits, @sizeOf(ExtendedLimit)) == 0) return error.SharedJobConfigurationFailed;
}

pub fn spawn(a: Allocator, security: *const Security, job: H, command: []const u8, cwd: []const u8, env: *const std.process.Environ.Map) !struct { handle: H, pid: u32 } {
    const path = try std.unicode.wtf8ToWtf16LeAllocZ(a, command);
    defer a.free(path);
    const dir = try std.unicode.wtf8ToWtf16LeAllocZ(a, cwd);
    defer a.free(dir);
    // Windows file names cannot contain a double quote. Use a fixed argv[0]
    // so the exact executable path is passed only via lpApplicationName.
    const args = try std.unicode.wtf8ToWtf16LeAllocZ(a, "bmcp --transport=http --listen=127.0.0.1:0");
    defer a.free(args);
    const block = try env.createWindowsBlock(a, .{});
    defer block.deinit(a);
    var bytes: usize = 0;
    if (InitializeProcThreadAttributeList(null, 1, 0, &bytes) != 0 or W.GetLastError() != .INSUFFICIENT_BUFFER or bytes == 0)
        return error.SharedProcessAttributesFailed;
    const attrs = try a.alignedAlloc(u8, .of(usize), bytes);
    defer a.free(attrs);
    if (InitializeProcThreadAttributeList(attrs.ptr, 1, 0, &bytes) == 0) return error.SharedProcessAttributesFailed;
    defer DeleteProcThreadAttributeList(attrs.ptr);
    var assigned = [1]H{job};
    if (UpdateProcThreadAttribute(attrs.ptr, 0, 0x2000d, &assigned, @sizeOf(H), null, null) == 0)
        return error.SharedProcessAttributesFailed;
    var startup = std.mem.zeroes(Startup);
    startup.info.cb = @sizeOf(Startup);
    startup.info.dwFlags = W.STARTF_USESTDHANDLES;
    startup.attrs = attrs.ptr;
    var process: Process = undefined;
    // No inherited handles: a server cannot inadvertently retain its own job
    // or any terminal descriptors. The executable learns only the bearer env.
    if (CreateProcessW(path.ptr, args.ptr, &security.sa, &security.sa, 0, 0x08080400, block.slice.ptr, dir.ptr, &startup, &process) == 0)
        return error.SharedHostSpawnFailed;
    defer W.CloseHandle(process.thread);
    errdefer W.CloseHandle(process.process);
    try security.verify(process.process);
    try security.verify(process.thread);
    return .{ .handle = process.process, .pid = process.pid };
}

pub fn listenerPort(a: Allocator, pid: u32, scratch: *std.ArrayListAligned(u8, .@"4")) !?u16 {
    // Let the OS pick a free port atomically. Query its listener table by PID;
    // this avoids parsing diagnostic streams or racing a probe for a free port.
    while (true) {
        var n: u32 = @intCast(scratch.items.len);
        const status = GetExtendedTcpTable(if (n == 0) null else scratch.items.ptr, &n, 0, 2, 3, 0);
        if (status == 122) {
            if (n < 4 or n > 64 * 1024 * 1024) return error.SharedListenerTableInvalid;
            try scratch.resize(a, n);
            continue;
        }
        if (status != 0 or scratch.items.len < 4) return error.SharedListenerQueryFailed;
        const rows = std.mem.readInt(u32, scratch.items[0..4], .little);
        if (rows > (scratch.items.len - 4) / @sizeOf(TcpRow)) return error.SharedListenerTableInvalid;
        const list: [*]const TcpRow = @ptrCast(@alignCast(scratch.items.ptr + 4));
        for (list[0..rows]) |r| if (r.pid == pid and r.addr == 0x0100007f and r.state == 2) {
            return std.mem.bigToNative(u16, @truncate(r.port));
        };
        return null;
    }
}

test "shared MCP rendezvous refuses a named object with a different access policy" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var private = try Security.init(a);
    defer private.deinit();
    var nonce: [16]u8 = undefined;
    try std.testing.expect(BCryptGenRandom(null, &nonce, nonce.len, 2) == 0);
    const object = try std.fmt.allocPrint(a, "Local\\pz-mcp-test-{s}", .{std.fmt.bytesToHex(nonce, .lower)});
    defer a.free(object);
    const name = try std.unicode.wtf8ToWtf16LeAllocZ(a, object);
    defer a.free(name);
    const open = std.unicode.utf8ToUtf16LeStringLiteral("D:P(A;;GA;;;WD)");
    var broad: *anyopaque = undefined;
    try std.testing.expect(ConvertStringSecurityDescriptorToSecurityDescriptorW(open, 1, &broad, null) != 0);
    defer _ = LocalFree(broad);
    const acl: SA = .{ .nLength = @sizeOf(SA), .lpSecurityDescriptor = broad, .bInheritHandle = .FALSE };
    const first = CreateMutexW(&acl, 0, name.ptr) orelse return error.TestUnexpectedResult;
    const second = CreateMutexW(&private.sa, 0, name.ptr) orelse return error.TestUnexpectedResult;
    W.CloseHandle(first);
    defer W.CloseHandle(second);
    try std.testing.expectError(error.SharedObjectNotPrivate, private.verify(second));
}

test "shared MCP endpoint mapping refuses same-user lower integrity read access" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var private = try Security.init(a);
    defer private.deinit();
    if (private.integrity.len < 4 or std.mem.readInt(u32, private.integrity[private.integrity.len - 4 ..][0..4], .little) <= 4096)
        return error.SkipZigTest;
    var nonce: [16]u8 = undefined;
    try std.testing.expect(BCryptGenRandom(null, &nonce, nonce.len, 2) == 0);
    const object = try std.fmt.allocPrint(a, "Local\\pz-mcp-test-{s}", .{std.fmt.bytesToHex(nonce, .lower)});
    defer a.free(object);
    const name = try std.unicode.wtf8ToWtf16LeAllocZ(a, object);
    defer a.free(name);
    const mapping = CreateFileMappingW(W.INVALID_HANDLE_VALUE, &private.sa, 4, 0, 256, name.ptr) orelse return error.TestUnexpectedResult;
    defer W.CloseHandle(mapping);
    try private.verify(mapping);
    const normal = OpenFileMappingW(4, 0, name.ptr) orelse return error.TestUnexpectedResult;
    W.CloseHandle(normal);

    var original: H = undefined;
    try std.testing.expect(OpenProcessToken(W.GetCurrentProcess(), 0xa, &original) != 0);
    defer W.CloseHandle(original);
    var low: H = undefined;
    try std.testing.expect(DuplicateTokenEx(original, 0x8e, null, 2, 2, &low) != 0);
    defer W.CloseHandle(low);
    var sid: [*]u8 = undefined;
    try std.testing.expect(ConvertStringSidToSidW(std.unicode.utf8ToUtf16LeStringLiteral("S-1-16-4096"), &sid) != 0);
    defer _ = LocalFree(sid);
    var label: PtrSid = .{ .sid = sid, .attributes = 0x20 };
    try std.testing.expect(SetTokenInformation(low, 25, &label, @sizeOf(PtrSid) + GetLengthSid(sid)) != 0);
    try std.testing.expect(ImpersonateLoggedOnUser(low) != 0);
    defer if (RevertToSelf() == 0) @panic("cannot restore test token");
    if (OpenFileMappingW(4, 0, name.ptr)) |unprotected| {
        W.CloseHandle(unprotected);
        return error.SharedMappingAllowedReadUp;
    }
    try std.testing.expectEqual(W.Win32Error.ACCESS_DENIED, W.GetLastError());
}

test "shared MCP context uses stable group and privilege contents across token queries" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    var first = Hash.init(.{});
    try hashToken(std.testing.allocator, &first);
    var second = Hash.init(.{});
    try hashToken(std.testing.allocator, &second);
    try std.testing.expectEqualSlices(u8, &first.finalResult(), &second.finalResult());
}

const PtrSid = extern struct { sid: [*]const u8, attributes: u32 };
const TokenStatistics = extern struct {
    id: u64,
    authentication: u64,
    expires: i64,
    token_type: u32,
    impersonation: u32,
    charged: u32,
    available: u32,
    groups: u32,
    privileges: u32,
    modified: u64,
};
const Acl = extern struct { revision: u8, unused: u8, size: u16, count: u16, reserved: u16 };
const AllowAce = extern struct { kind: u8, flags: u8, size: u16, mask: u32, sid_start: u32 };
const FileInfo = extern struct {
    attributes: u32,
    creation: W.FILETIME,
    access: W.FILETIME,
    write: W.FILETIME,
    volume: u32,
    size_hi: u32,
    size_lo: u32,
    links: u32,
    index_hi: u32,
    index_lo: u32,
};
const TcpRow = extern struct { state: u32, addr: u32, port: u32, remote: u32, remote_port: u32, pid: u32 };
const BasicLimit = extern struct { user_time: i64, job_time: i64, flags: u32, min_set: usize, max_set: usize, processes: u32, affinity: usize, priority: u32, scheduling: u32 };
const ExtendedLimit = extern struct { basic: BasicLimit, io: [6]u64, process_mem: usize, job_mem: usize, process_peak: usize, job_peak: usize };
const Startup = extern struct { info: W.STARTUPINFOW, attrs: ?*anyopaque };
const Process = extern struct { process: H, thread: H, pid: u32, tid: u32 };

pub extern "kernel32" fn WaitForSingleObject(H, u32) callconv(.winapi) u32;
pub extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
pub extern "kernel32" fn Sleep(u32) callconv(.winapi) void;
pub extern "kernel32" fn CreateMutexW(*const SA, i32, [*:0]const u16) callconv(.winapi) ?H;
pub extern "kernel32" fn ReleaseMutex(H) callconv(.winapi) i32;
pub extern "kernel32" fn CreateFileMappingW(H, *const SA, u32, u32, u32, [*:0]const u16) callconv(.winapi) ?H;
pub extern "kernel32" fn MapViewOfFile(H, u32, u32, u32, usize) callconv(.winapi) ?*anyopaque;
pub extern "kernel32" fn UnmapViewOfFile(*anyopaque) callconv(.winapi) i32;
pub extern "kernel32" fn CreateJobObjectW(*const SA, [*:0]const u16) callconv(.winapi) ?H;
pub extern "kernel32" fn OpenJobObjectW(u32, i32, [*:0]const u16) callconv(.winapi) ?H;
pub extern "bcrypt" fn BCryptGenRandom(?*anyopaque, [*]u8, u32, u32) callconv(.winapi) i32;
extern "advapi32" fn OpenProcessToken(H, u32, *H) callconv(.winapi) i32;
extern "advapi32" fn GetTokenInformation(H, u32, ?*anyopaque, u32, *u32) callconv(.winapi) i32;
extern "advapi32" fn GetLengthSid([*]const u8) callconv(.winapi) u32;
extern "advapi32" fn DuplicateTokenEx(H, u32, ?*SA, u32, u32, *H) callconv(.winapi) i32;
extern "advapi32" fn ConvertStringSidToSidW([*:0]const u16, *[*]u8) callconv(.winapi) i32;
extern "advapi32" fn SetTokenInformation(H, u32, *const anyopaque, u32) callconv(.winapi) i32;
extern "advapi32" fn ImpersonateLoggedOnUser(H) callconv(.winapi) i32;
extern "advapi32" fn RevertToSelf() callconv(.winapi) i32;
extern "kernel32" fn OpenFileMappingW(u32, i32, [*:0]const u16) callconv(.winapi) ?H;
extern "advapi32" fn IsTokenRestricted(H) callconv(.winapi) i32;
extern "advapi32" fn ConvertSidToStringSidW([*]const u8, *[*:0]u16) callconv(.winapi) i32;
extern "advapi32" fn ConvertStringSecurityDescriptorToSecurityDescriptorW([*:0]const u16, u32, **anyopaque, ?*u32) callconv(.winapi) i32;
extern "advapi32" fn GetSecurityInfo(H, u32, u32, *?*anyopaque, ?*?*anyopaque, *?*Acl, *?*Acl, *?*anyopaque) callconv(.winapi) u32;
extern "advapi32" fn EqualSid(*const anyopaque, *const anyopaque) callconv(.winapi) i32;
extern "advapi32" fn GetAce(*Acl, u32, **const AllowAce) callconv(.winapi) i32;
extern "kernel32" fn LocalFree(?*anyopaque) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn CreateFileW([*:0]const u16, u32, u32, ?*const SA, u32, u32, ?H) callconv(.winapi) H;
extern "kernel32" fn GetFileInformationByHandle(H, *FileInfo) callconv(.winapi) i32;
extern "kernel32" fn OpenProcess(u32, i32, u32) callconv(.winapi) ?H;
extern "kernel32" fn IsProcessInJob(H, H, *i32) callconv(.winapi) i32;
extern "kernel32" fn SetInformationJobObject(H, u32, *const anyopaque, u32) callconv(.winapi) i32;
extern "kernel32" fn InitializeProcThreadAttributeList(?*anyopaque, u32, u32, *usize) callconv(.winapi) i32;
extern "kernel32" fn UpdateProcThreadAttribute(*anyopaque, u32, usize, *anyopaque, usize, ?*anyopaque, ?*usize) callconv(.winapi) i32;
extern "kernel32" fn DeleteProcThreadAttributeList(*anyopaque) callconv(.winapi) void;
extern "kernel32" fn CreateProcessW([*:0]const u16, [*:0]u16, ?*const SA, ?*const SA, i32, u32, [*]const u16, [*:0]const u16, *Startup, *Process) callconv(.winapi) i32;
extern "iphlpapi" fn GetExtendedTcpTable(?*anyopaque, *u32, i32, u32, u32, u32) callconv(.winapi) u32;
