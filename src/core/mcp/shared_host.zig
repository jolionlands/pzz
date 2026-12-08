//! One authenticated loopback BMCP instance per matching local launch context.
//! Only the caller's audited, multi-client servers may use this lease.
const std = @import("std");
const hubnames = @import("../names.zig");
const builtin = @import("builtin");
const win = @import("shared_host_windows.zig");
const W = std.os.windows;
const Allocator = std.mem.Allocator;
const Env = std.process.Environ.Map;
const Hash = std.crypto.hash.sha2.Sha256;
const Cancel = ?*const std.atomic.Value(bool);

pub const Lease = struct {
    allocator: Allocator,
    url: []const u8,
    token: []const u8,
    job: W.HANDLE,
    mapping: W.HANDLE,
    process: W.HANDLE,

    pub fn checkAlive(self: *const Lease) !void {
        if (builtin.os.tag != .windows) return error.UnsupportedPlatform;
        if (win.WaitForSingleObject(self.process, 0) != 258) return error.SharedHostExited;
    }

    pub fn deinit(self: *Lease) void {
        if (builtin.os.tag == .windows) {
            W.CloseHandle(self.process);
            W.CloseHandle(self.mapping);
            // Windows releases the job and its children when the last lease closes.
            W.CloseHandle(self.job);
        }
        std.crypto.secureZero(u8, @constCast(self.token));
        self.allocator.free(self.token);
        self.allocator.free(self.url);
        self.* = undefined;
    }
};

const Info = extern struct {
    pid: u32,
    port: u16,
    token: [64]u8,
};

fn name(a: Allocator, kind: []const u8, key: []const u8) ![:0]u16 {
    const ascii = try std.fmt.allocPrint(a, "Local\\pz-mcp-v1-{s}-{s}", .{ kind, key });
    defer a.free(ascii);
    return std.unicode.wtf8ToWtf16LeAllocZ(a, ascii);
}

fn jobName(a: Allocator, token: *const [64]u8) ![:0]u16 {
    // Object names can be enumerated. Never place the bearer in a name.
    var digest: [32]u8 = undefined;
    Hash.hash(token, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    return name(a, "job", &hex);
}

fn field(hash: *Hash, bytes: []const u8) void {
    const len: u64 = bytes.len;
    hash.update(std.mem.asBytes(&len));
    hash.update(bytes);
}

fn terminalVariable(k: []const u8) bool {
    // A shared child has no terminal. Remove instance identifiers from both
    // the actual child's environment and the identity used to find it.
    for ([_][]const u8{
        "WT_SESSION",   "WEZTERM_PANE",   "WEZTERM_UNIX_SOCKET",  "TERM_SESSION_ID",
        "WINDOWID",     "TERM_PROGRAM",   "TERM_PROGRAM_VERSION", "WT_PROFILE_ID",
        "ZIG_PROGRESS", "PZ_INPUT_TRACE",
    }) |ignored| if (std.ascii.eqlIgnoreCase(k, ignored)) return true;
    return false;
}

fn less(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn childEnvironment(a: Allocator, source: *const Env) !Env {
    var out = Env.init(a);
    errdefer out.deinit();
    // Environ.Map preserves insertion order. Sort before hashing so two
    // equivalent environments built in a different order can rendezvous.
    const keys = try a.dupe([]const u8, source.keys());
    defer a.free(keys);
    std.mem.sort([]const u8, keys, {}, less);
    for (keys) |k| if (!terminalVariable(k)) try out.put(k, source.get(k).?);
    return out;
}

fn checkCancel(cancel: Cancel) !void {
    if (cancel) |flag| if (flag.load(.acquire)) return error.Cancelled;
}

pub fn acquire(a: Allocator, command: []const u8, source_command: []const u8, cwd: []const u8, profile: []const u8, env: *const Env, cancel: Cancel) !Lease {
    if (builtin.os.tag != .windows) return error.UnsupportedPlatform;
    try checkCancel(cancel);
    if (!std.fs.path.isAbsolute(command) or !std.fs.path.isAbsolute(cwd) or !std.fs.path.isAbsolute(profile)) return error.SharedHostRequiresAbsolutePaths;
    var child_env = try childEnvironment(a, env);
    defer child_env.deinit();
    var security = try win.Security.init(a);
    defer security.deinit();
    var hash = Hash.init(.{});
    field(&hash, security.user.sid);
    try win.hashToken(a, &hash);
    // Include the actual path as well as file identity. Hardlinked executables
    // may still locate adjacent resources relative to their launch pathname.
    field(&hash, command);
    try win.hashPath(a, command, false, &hash);
    field(&hash, source_command);
    if (!std.mem.eql(u8, command, source_command)) {
        if (!std.fs.path.isAbsolute(source_command)) return error.SharedHostRequiresAbsolutePaths;
        try win.hashPath(a, source_command, false, &hash);
    }
    // Different junction paths to the same folder can give '..' a different
    // meaning to a child resolving relative paths.
    field(&hash, cwd);
    try win.hashPath(a, cwd, true, &hash);
    field(&hash, profile);
    try win.hashPath(a, profile, true, &hash);
    for (child_env.keys(), child_env.values()) |k, v| {
        field(&hash, k);
        field(&hash, v);
    }
    const key = std.fmt.bytesToHex(hash.finalResult(), .lower);
    const mutex_name = try name(a, "mutex", &key);
    defer a.free(mutex_name);
    const mutex = win.CreateMutexW(&security.sa, 0, mutex_name.ptr) orelse return error.SharedMutexOpenFailed;
    defer W.CloseHandle(mutex);
    try security.verify(mutex);
    const started = win.GetTickCount64();
    while (true) {
        try checkCancel(cancel);
        switch (win.WaitForSingleObject(mutex, 20)) {
            0, 0x80 => break, // Acquired, including an abandoned initializer.
            258 => if (win.GetTickCount64() -% started > 15000) return error.SharedHostBusy,
            else => return error.SharedMutexWaitFailed,
        }
    }
    defer _ = win.ReleaseMutex(mutex);
    const map_name = try name(a, "endpoint", &key);
    defer a.free(map_name);
    const mapping = win.CreateFileMappingW(W.INVALID_HANDLE_VALUE, &security.sa, 4, 0, @sizeOf(Info), map_name.ptr) orelse return error.SharedEndpointOpenFailed;
    errdefer W.CloseHandle(mapping);
    try security.verify(mapping);
    const view = win.MapViewOfFile(mapping, 6, 0, 0, @sizeOf(Info)) orelse return error.SharedEndpointMapFailed;
    defer _ = win.UnmapViewOfFile(view);
    const info: *Info = @ptrCast(@alignCast(view));
    if (info.pid != 0) {
        const job_name = try jobName(a, &info.token);
        defer a.free(job_name);
        if (win.OpenJobObjectW(0x20004, 0, job_name.ptr)) |job| {
            errdefer W.CloseHandle(job);
            try security.verify(job);
            if (try win.openAlive(job, info.pid)) |handle| {
                errdefer W.CloseHandle(handle);
                return makeLease(a, mapping, job, handle, info.*);
            }
            W.CloseHandle(job);
        } else if (W.GetLastError() != .FILE_NOT_FOUND) return error.SharedJobOpenFailed;
    }
    try checkCancel(cancel);
    var random: [32]u8 = undefined;
    if (win.BCryptGenRandom(null, &random, random.len, 2) != 0) return error.SharedTokenGenerationFailed;
    const token = std.fmt.bytesToHex(random, .lower);
    // The token also identifies the lifetime of one job. A failed/crashed host
    // gets a new generation even if a peer still owns an old lease.
    const job_name = try jobName(a, &token);
    defer a.free(job_name);
    const job = win.CreateJobObjectW(&security.sa, job_name.ptr) orelse return error.SharedJobCreateFailed;
    errdefer W.CloseHandle(job);
    if (W.GetLastError() == .ALREADY_EXISTS) return error.SharedJobNameCollision;
    try security.verify(job);
    try win.killOnLastHandle(job);
    try child_env.put(hubnames.real("BMCP_TOKEN"), &token);
    const proc = try win.spawn(a, &security, job, command, cwd, &child_env);
    errdefer W.CloseHandle(proc.handle);
    const launch_time = win.GetTickCount64();
    var scratch: std.ArrayListAligned(u8, .@"4") = .empty;
    defer scratch.deinit(a);
    while (true) {
        try checkCancel(cancel);
        if (win.WaitForSingleObject(proc.handle, 0) != 258) return error.SharedHostExited;
        if (try win.listenerPort(a, proc.pid, &scratch)) |port| {
            const next: Info = .{ .pid = proc.pid, .port = port, .token = token };
            const lease = try makeLease(a, mapping, job, proc.handle, next);
            info.* = next;
            return lease;
        }
        if (win.GetTickCount64() -% launch_time > 5000) return error.SharedHostStartupTimeout;
        win.Sleep(12);
    }
}

fn makeLease(a: Allocator, mapping: W.HANDLE, job: W.HANDLE, process: W.HANDLE, info: Info) !Lease {
    const url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/mcp", .{info.port});
    errdefer a.free(url);
    return .{ .allocator = a, .url = url, .token = try a.dupe(u8, &info.token), .job = job, .mapping = mapping, .process = process };
}

test "cancelled shared MCP startup does not start any server" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var env = Env.init(a);
    defer env.deinit();
    var cancelled = std.atomic.Value(bool).init(true);
    try std.testing.expectError(error.Cancelled, acquire(a, "missing", "missing", ".", ".", &env, &cancelled));
}

test "shared BMCP child identity ignores only terminal instance state and sorts environment" {
    const a = std.testing.allocator;
    var env = Env.init(a);
    defer env.deinit();
    try env.put("Z_VALUE", "project");
    try env.put("WT_SESSION", "tab");
    try env.put("A_VALUE", "credential");
    var child = try childEnvironment(a, &env);
    defer child.deinit();
    try std.testing.expect(child.get("WT_SESSION") == null);
    try std.testing.expectEqualStrings("A_VALUE", child.keys()[0]);
    try std.testing.expectEqualStrings("project", child.get("Z_VALUE").?);
    try std.testing.expectEqualStrings("credential", child.get("A_VALUE").?);
}
