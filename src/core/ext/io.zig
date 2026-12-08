//! Pi-profile extension I/O only. Not constructed by native pz.
//! Contract/evidence and integration boundaries: IO.md.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const secure = @import("../fs_secure.zig");
const Allocator = std.mem.Allocator;

pub const Proc = @import("io_proc.zig").Proc;
pub const Http = @import("io_http.zig").Http;

pub const Cancel = struct {
    value: std.atomic.Value(bool) = .init(false),
    pub fn set(self: *Cancel) void { self.value.store(true, .release); }
    pub fn isSet(self: *const Cancel) bool { return self.value.load(.acquire); }
};

/// X3 supplies its exec-lock operations. No worker may manufacture a lease.
/// A wait releases the lock once, then reacquires even if the operation failed.
pub const Yield = struct {
    context: *anyopaque,
    generation: u64,
    release_fn: *const fn (*anyopaque) anyerror!void,
    acquire_fn: *const fn (*anyopaque) void,
    generation_fn: *const fn (*anyopaque) u64,
    threadlocal var in_handler: usize = 0;

    pub const Handler = struct {
        pub fn end(_: *Handler) void { in_handler -= 1; }
    };
    pub fn handler() Handler {
        in_handler += 1;
        return .{};
    }
    pub const Guard = struct {
        lease: ?Yield = null,
        pub fn end(self: *Guard) !void {
            const lease = self.lease orelse return;
            self.lease = null;
            lease.acquire_fn(lease.context);
            if (lease.generation_fn(lease.context) != lease.generation) return error.Stale;
        }
    };
    fn begin(self: Yield) !Guard {
        if (self.generation_fn(self.context) != self.generation) return error.Stale;
        try self.release_fn(self.context);
        return .{ .lease = self };
    }
};

pub const Env = struct {
    context: ?*anyopaque = null,
    get_fn: *const fn (?*anyopaque, Allocator, []const u8) anyerror!?[]u8 = nativeGet,
    pub const max_bytes = 1024 * 1024;
    pub const Snapshot = struct {
        map: std.process.Environ.Map,
        pub fn deinit(self: *Snapshot) void { self.map.deinit(); }
        pub fn get(self: *const Snapshot, key: []const u8) ?[]const u8 { return self.map.get(key); }
    };
    pub fn get(self: Env, alloc: Allocator, key: []const u8) !?[]u8 {
        if (key.len > 32767 or std.mem.indexOfScalar(u8, key, 0) != null) return error.InvalidEnvironment;
        return self.get_fn(self.context, alloc, key);
    }
    pub fn capture(alloc: Allocator) !Snapshot {
        var map = try iog.environMap(alloc);
        errdefer map.deinit();
        try check(&map);
        return .{ .map = map };
    }
    pub fn freeze(alloc: Allocator, source: *const std.process.Environ.Map) !Snapshot {
        try check(source);
        var map = std.process.Environ.Map.init(alloc);
        errdefer map.deinit();
        var it = source.iterator();
        while (it.next()) |entry| try map.put(entry.key_ptr.*, entry.value_ptr.*);
        return .{ .map = map };
    }
    pub fn check(map: *const std.process.Environ.Map) !void {
        var bytes: usize = 0;
        var it = map.iterator();
        while (it.next()) |entry| {
            bytes = std.math.add(usize, bytes, entry.key_ptr.len) catch return error.EnvironmentTooLarge;
            bytes = std.math.add(usize, bytes, entry.value_ptr.len) catch return error.EnvironmentTooLarge;
            if (bytes > max_bytes) return error.EnvironmentTooLarge;
            if (std.mem.indexOfScalar(u8, entry.key_ptr.*, 0) != null or std.mem.indexOfScalar(u8, entry.value_ptr.*, 0) != null) return error.InvalidEnvironment;
        }
    }
    fn nativeGet(_: ?*anyopaque, alloc: Allocator, key: []const u8) !?[]u8 {
        var snapshot = try capture(alloc);
        defer snapshot.deinit();
        return if (snapshot.get(key)) |value| try alloc.dupe(u8, value) else null;
    }
};

pub const Home = struct {
    context: ?*anyopaque = null,
    get_fn: *const fn (?*anyopaque, Allocator) anyerror![]u8 = nativeGet,
    pub fn get(self: Home, alloc: Allocator) ![]u8 { return self.get_fn(self.context, alloc); }
    pub fn fromEnv(_: Home, alloc: Allocator, env: *const std.process.Environ.Map) ![]u8 {
        try Env.check(env);
        const key = if (builtin.os.tag == .windows) "USERPROFILE" else "HOME";
        // Node's uv_os_homedir uses a nonempty override, otherwise OS account data.
        if (env.get(key)) |path| if (path.len != 0) return alloc.dupe(u8, path);
        return accountHome(alloc);
    }
    fn nativeGet(_: ?*anyopaque, alloc: Allocator) ![]u8 {
        var env = try Env.capture(alloc);
        defer env.deinit();
        return (Home{}).fromEnv(alloc, &env.map);
    }
    fn accountHome(alloc: Allocator) ![]u8 {
        if (builtin.os.tag == .windows) {
            // Unlike HOME, this is the Windows account profile, also used by libuv.
            var token: std.os.windows.HANDLE = undefined;
            if (Account.OpenProcessToken(Account.GetCurrentProcess(), 8, &token) == 0) return error.HomeUnavailable;
            defer std.os.windows.CloseHandle(token);
            var buf: [32768]u16 = undefined;
            var len: u32 = buf.len;
            if (Account.GetUserProfileDirectoryW(token, &buf, &len) == 0 or len == 0 or len > buf.len) return error.HomeUnavailable;
            return std.unicode.utf16LeToUtf8Alloc(alloc, buf[0 .. len - 1]);
        } else {
            var buf: [65536]u8 = undefined;
            var pwd: Account.Passwd = undefined;
            var found: ?*Account.Passwd = null;
            const rc = Account.getpwuid_r(std.c.getuid(), &pwd, &buf, buf.len, &found);
            if (rc != 0 or found == null) return error.HomeUnavailable;
            const dir = pwd.dir orelse return error.HomeUnavailable;
            return alloc.dupe(u8, std.mem.span(dir));
        }
    }
    const Account = struct {
        extern "kernel32" fn GetCurrentProcess() callconv(.winapi) std.os.windows.HANDLE;
        extern "advapi32" fn OpenProcessToken(std.os.windows.HANDLE, u32, *std.os.windows.HANDLE) callconv(.winapi) c_int;
        extern "userenv" fn GetUserProfileDirectoryW(std.os.windows.HANDLE, [*]u16, *u32) callconv(.winapi) c_int;
        const Passwd = if (builtin.os.tag == .macos) extern struct {
            name: ?[*:0]u8, passwd: ?[*:0]u8, uid: u32, gid: u32, change: i64,
            class: ?[*:0]u8, gecos: ?[*:0]u8, dir: ?[*:0]u8, shell: ?[*:0]u8, expire: i64, fields: c_int,
        } else extern struct {
            name: ?[*:0]u8, passwd: ?[*:0]u8, uid: u32, gid: u32, gecos: ?[*:0]u8, dir: ?[*:0]u8, shell: ?[*:0]u8,
        };
        extern "c" fn getpwuid_r(u32, *Passwd, [*]u8, usize, *?*Passwd) c_int;
    };
};

pub const Clock = struct {
    context: ?*anyopaque = null,
    sample_fn: *const fn (?*anyopaque) Sample = nativeSample,
    sleep_fn: *const fn (?*anyopaque, u32) anyerror!void = nativeSleep,
    pub const Sample = struct { wall_ms: i64, monotonic_ns: i128 };
    pub fn sample(self: Clock) Sample { return self.sample_fn(self.context); }
    pub fn sleep(self: Clock, milliseconds: f64) !void { try self.sleep_fn(self.context, timerDelay(milliseconds)); }
    pub fn timerDelay(ms: f64) u32 {
        if (!std.math.isFinite(ms) or ms < 1 or ms > 2147483647) return 1;
        return @intFromFloat(@trunc(ms));
    }
    fn nativeSample(_: ?*anyopaque) Sample {
        return .{ .wall_ms = iog.unixMilli(), .monotonic_ns = std.Io.Clock.now(.awake, iog.get()).nanoseconds };
    }
    fn nativeSleep(_: ?*anyopaque, ms: u32) !void { try iog.sleepNs(@as(u64, ms) * std.time.ns_per_ms); }
};

pub const Fs = struct {
    cwd: ?[]const u8 = null,
    context: ?*anyopaque = null,
    read_fn: *const fn (Fs, Allocator, []const u8, usize) anyerror![]u8 = nativeRead,
    write_fn: *const fn (Fs, Allocator, []const u8, []const u8) anyerror!void = nativeWrite,
    exists_fn: *const fn (Fs, Allocator, []const u8) anyerror!bool = nativeExists,
    pub const max_bytes = 16 * 1024 * 1024;
    fn path(self: Fs, alloc: Allocator, name: []const u8) ![]u8 {
        if (name.len == 0 or name.len > 32767 or std.mem.indexOfScalar(u8, name, 0) != null) return error.InvalidPath;
        return if (std.fs.path.isAbsolute(name) or self.cwd == null) alloc.dupe(u8, name) else std.fs.path.join(alloc, &.{ self.cwd.?, name });
    }
    fn nativeRead(self: Fs, alloc: Allocator, name: []const u8, max: usize) ![]u8 {
        if (max > max_bytes) return error.FileTooLarge;
        const p = try self.path(alloc, name);
        defer alloc.free(p);
        const f = try iog.cwd().openFile(iog.get(), p, .{});
        defer f.close(iog.get());
        return iog.readFileAllocHandle(alloc, f, max) catch |err| switch (err) {
            error.StreamTooLong => error.FileTooLarge,
            else => err,
        };
    }
    fn nativeWrite(self: Fs, alloc: Allocator, name: []const u8, data: []const u8) !void {
        if (data.len > max_bytes) return error.FileTooLarge;
        const p = try self.path(alloc, name);
        defer alloc.free(p);
        var parent = try iog.cwd().openDir(iog.get(), std.fs.path.dirname(p) orelse ".", .{});
        defer parent.close(iog.get());
        try secure.atomicWriteAt(parent, std.fs.path.basename(p), data);
    }
    fn nativeExists(self: Fs, alloc: Allocator, name: []const u8) !bool {
        const p = try self.path(alloc, name);
        defer alloc.free(p);
        _ = iog.cwd().statFile(iog.get(), p, .{}) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return false,
            else => return err,
        };
        return true;
    }
};

/// Factory ports are usable before actions are bound. T7 skips only factory
/// network work; the same Http port remains available to runtime tools.
pub const Ports = struct {
    trace: Trace = .{},
    proc: Proc = .{}, fs: Fs = .{}, home: Home = .{}, env: Env = .{}, clock: Clock = .{}, http: Http = .{},
    phase: enum { factory, runtime } = .factory,
    offline: bool = false,
    yield: ?Yield = null,
    pub const not_initialized = "Extension runtime not initialized. Action methods cannot be called during extension loading.";
    pub const stale = "This extension ctx is stale after session replacement or reload. Do not use a captured pi or command ctx after ctx.newSession(), ctx.fork(), ctx.switchSession(), or ctx.reload(). For newSession, fork, and switchSession, move post-replacement work into withSession and use the ctx passed to withSession. For reload, do not use the old ctx after await ctx.reload().";
    pub fn bound(self: Ports, lease: ?Yield) Ports {
        var out = self;
        out.phase = .runtime;
        out.yield = lease;
        return out;
    }
    pub fn action(self: Ports) !void {
        if (self.phase == .factory) return error.NotInitialized;
        // Synchronous actions retain execution ownership; validating the lease
        // must not release the lock or begin an I/O wait.
        if (self.yield) |lease| {
            if (lease.generation_fn(lease.context) != lease.generation) return error.Stale;
        } else if (Yield.in_handler != 0) return error.YieldRequired;
    }
    pub fn networkAllowed(self: Ports) bool { return !(self.phase == .factory and self.offline); }
    pub fn begin(self: Ports) !Yield.Guard {
        if (self.yield) |lease| return lease.begin();
        if (Yield.in_handler != 0) return error.YieldRequired;
        return .{};
    }
    pub fn appendTrace(self: Ports, alloc: Allocator, path: []const u8, line: []const u8) !?[]u8 {
        var guard = try self.begin();
        const result = self.trace.append(alloc, path, line) catch |err| { try guard.end(); return err; };
        errdefer if (result) |message| alloc.free(message);
        // Reacquire first; stale-session failure supersedes the old I/O result.
        try guard.end();
        return result;
    }
    pub fn read(self: Ports, alloc: Allocator, path: []const u8, max: usize) ![]u8 {
        var guard = try self.begin();
        const result = self.fs.read_fn(self.fs, alloc, path, max) catch |err| { try guard.end(); return err; };
        errdefer alloc.free(result);
        try guard.end();
        return result;
    }
    pub fn write(self: Ports, alloc: Allocator, path: []const u8, data: []const u8) !void {
        var guard = try self.begin();
        self.fs.write_fn(self.fs, alloc, path, data) catch |err| { try guard.end(); return err; };
        try guard.end();
    }
    pub fn exists(self: Ports, alloc: Allocator, path: []const u8) !bool {
        var guard = try self.begin();
        const result = self.fs.exists_fn(self.fs, alloc, path) catch |err| { try guard.end(); return err; };
        try guard.end();
        return result;
    }
    pub fn exec(self: Ports, alloc: Allocator, request: Proc.Request) !Proc.Result {
        var guard = try self.begin();
        const result = self.proc.exec_fn(self.proc, alloc, request) catch |err| { try guard.end(); return err; };
        errdefer result.deinit(alloc);
        try guard.end();
        return result;
    }
    pub fn detached(self: Ports, alloc: Allocator, request: Proc.Request) !Proc.Detached {
        var guard = try self.begin();
        var result = self.proc.detached_fn(self.proc, alloc, request) catch |err| { try guard.end(); return err; };
        // Even on Stale, the caller must own/reap a process it already started.
        guard.end() catch |err| { result.kill(); return err; };
        return result;
    }
    pub fn fetch(self: Ports, alloc: Allocator, request: Http.Request) !Http.Response {
        if (!self.networkAllowed()) return error.StartupNetworkSkipped;
        var guard = try self.begin();
        const result = self.http.fetch_fn(self.http, alloc, request) catch |err| { try guard.end(); return err; };
        errdefer result.deinit(alloc);
        try guard.end();
        return result;
    }
    pub fn getenv(self: Ports, alloc: Allocator, key: []const u8) !?[]u8 {
        var guard = try self.begin();
        const result = self.env.get(alloc, key) catch |err| { try guard.end(); return err; };
        errdefer if (result) |value| alloc.free(value);
        try guard.end();
        return result;
    }
    pub fn homePath(self: Ports, alloc: Allocator) ![]u8 {
        var guard = try self.begin();
        const result = self.home.get(alloc) catch |err| { try guard.end(); return err; };
        errdefer alloc.free(result);
        try guard.end();
        return result;
    }
    pub fn sleep(self: Ports, milliseconds: f64) !void {
        var guard = try self.begin();
        self.clock.sleep(milliseconds) catch |err| { try guard.end(); return err; };
        try guard.end();
    }
};

pub const Trace = struct {
    ptr: ?*anyopaque = null,
    // Success = null; error text is owned by the supplied allocator. Injected
    // callbacks must copy static text too. Caller frees every non-null result.
    appendFn: *const fn (?*anyopaque, std.mem.Allocator, []const u8, []const u8) anyerror!?[]u8 = appendFile,
    pub fn append(self: Trace, a: std.mem.Allocator, path: []const u8, line: []const u8) !?[]u8 {
        return self.appendFn(self.ptr, a, path, line);
    }
};
// Serialize our trace appends across hosts, including handlers that have yielded the exec lock.
var trace_mu: std.Io.Mutex = .init;
fn appendFile(_: ?*anyopaque, a: std.mem.Allocator, path: []const u8, line: []const u8) !?[]u8 {
    trace_mu.lockUncancelable(iog.get());
    defer trace_mu.unlock(iog.get());
    const file = std.Io.Dir.cwd().createFile(iog.get(), path, .{ .truncate = false }) catch |e| return try fsError(a, e, path, "open");
    defer file.close(iog.get());
    // Windows full stat requests metadata unavailable to this write-only
    // handle. Query only the length, without granting unnecessary read access.
    const length = file.length(iog.get()) catch |e| return try fsError(a, e, path, "fstat");
    if (line.len > std.math.maxInt(u64) - length) return error.ExtTraceTooLarge;
    file.writePositionalAll(iog.get(), line, length) catch |e| return try fsError(a, e, path, "write");
    return null;
}
fn fsError(a: std.mem.Allocator, e: anyerror, path: []const u8, syscall: []const u8) ![]u8 {
    const Text = struct { code: []const u8, text: []const u8 };
    const info: Text = switch (e) {
        error.FileNotFound => .{ .code = "ENOENT", .text = "no such file or directory" },
        error.AccessDenied, error.PermissionDenied => .{ .code = "EACCES", .text = "permission denied" },
        error.IsDir => .{ .code = "EISDIR", .text = "illegal operation on a directory" },
        error.NotDir => .{ .code = "ENOTDIR", .text = "not a directory" },
        error.NameTooLong => .{ .code = "ENAMETOOLONG", .text = "name too long" },
        error.NoSpaceLeft => .{ .code = "ENOSPC", .text = "no space left on device" },
        error.InvalidPath, error.BadPathName => .{ .code = "EINVAL", .text = "invalid argument" },
        else => return e,
    };
    return std.fmt.allocPrint(a, "{s}: {s}, {s} '{s}'", .{ info.code, info.text, syscall, path });
}
