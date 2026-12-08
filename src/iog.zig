//! Process-global `std.Io` handle for zig 0.17.
//!
//! 0.17 threads an `Io` instance through every file/socket/process operation.
//! Threading it through ~40 modules' signatures would be a rewrite; pz is a
//! CLI whose io instance is process-global (std.Io.Threaded, set up by main),
//! so we store it once and fetch it at call sites. Tests initialize it from
//! `std.testing.io` in the suite roots.

const std = @import("std");
const builtin = @import("builtin");

var g_io: ?std.Io = null;

/// Called once from main (full `std.process.Init`) before any io use.
pub fn init(io: std.Io) void {
    g_io = io;
}

/// The process-global Io instance. Test builds have no main, so they use the
/// test runner's Io (std.testing.io). Any other build panics if main never
/// initialized it.
pub fn get() std.Io {
    if (g_io) |io| return io;
    if (builtin.is_test) return std.testing.io;
    @panic("iog.get() before iog.init() (main must store the process Io)");
}

/// True when the global io has been initialized (test guards).
pub fn ready() bool {
    return g_io != null;
}

/// iog.cwd() replacement (0.17: Dir.cwd() needs no io; dir ops do).
pub fn cwd() std.Io.Dir {
    return std.Io.Dir.cwd();
}

pub fn stdout() std.Io.File {
    return std.Io.File.stdout();
}

pub fn stderr() std.Io.File {
    return std.Io.File.stderr();
}

pub fn stdin() std.Io.File {
    return std.Io.File.stdin();
}

/// One-call stdout write (replaces deprecatedWriter().writeAll()).
pub fn stdoutWrite(bytes: []const u8) std.Io.File.Writer.Error!void {
    try stdout().writeStreamingAll(get(), bytes);
}

pub fn stderrWrite(bytes: []const u8) std.Io.File.Writer.Error!void {
    if (capture(bytes)) return;
    try stderr().writeStreamingAll(get(), bytes);
}

// While a TUI draws on the terminal, a stderr write lands wherever the TUI
// left the cursor. The renderer's idea of the screen is then wrong, and its
// relative moves leave stale rows behind (a second editor border, a "Working"
// row per tool call). While capture is on, `stderrWrite` and pz's `std.log`
// handler keep the bytes here and the TUI draws them as info lines
// (`takeStderrLines`). The terminal module turns it on with raw mode.
var cap_mu: std.Io.Mutex = .init;
var cap_on: bool = false;
var cap_buf: std.ArrayListUnmanaged(u8) = .empty;
const cap_alloc = std.heap.smp_allocator;

/// Keeps `bytes` while capture is on. False when it is off, and when the
/// buffer cannot grow: the caller then writes to the terminal, so a
/// diagnostic is never lost.
fn capture(bytes: []const u8) bool {
    const io = get();
    cap_mu.lockUncancelable(io);
    defer cap_mu.unlock(io);
    if (!cap_on) return false;
    cap_buf.appendSlice(cap_alloc, bytes) catch return false;
    return true;
}

/// A TUI took the terminal: stderr writes are kept for it to draw.
pub fn beginStderrCapture() void {
    const io = get();
    cap_mu.lockUncancelable(io);
    defer cap_mu.unlock(io);
    cap_on = true;
}

/// The TUI gave the terminal back: what it did not draw goes to stderr now.
pub fn endStderrCapture() std.Io.File.Writer.Error!void {
    const io = get();
    cap_mu.lockUncancelable(io);
    cap_on = false;
    var rest = cap_buf;
    cap_buf = .empty;
    cap_mu.unlock(io);
    defer rest.deinit(cap_alloc);
    if (rest.items.len > 0) try stderr().writeStreamingAll(io, rest.items);
}

/// The complete lines kept so far, joined by '\n' without the last one; a
/// line still being written stays for the next call. Null when there is no
/// complete line. The caller frees the text.
pub fn takeStderrLines(alloc: std.mem.Allocator) std.mem.Allocator.Error!?[]u8 {
    const io = get();
    cap_mu.lockUncancelable(io);
    defer cap_mu.unlock(io);
    const end = std.mem.lastIndexOfScalar(u8, cap_buf.items, '\n') orelse return null;
    const text = try alloc.dupe(u8, cap_buf.items[0..end]);
    const rest = cap_buf.items.len - (end + 1);
    std.mem.copyForwards(u8, cap_buf.items[0..rest], cap_buf.items[end + 1 ..]);
    cap_buf.shrinkRetainingCapacity(rest);
    return text;
}

/// 0.15 std.io.fixedBufferStream replacement (writer side).
/// `buffered()` on the returned writer yields everything written so far
/// (old `getWritten()`), because a fixed writer never drains externally.
pub fn writerFixed(buffer: []u8) std.Io.Writer {
    return std.Io.Writer.fixed(buffer);
}

/// 0.15 std.io.fixedBufferStream replacement (reader side).
pub fn readerFixed(bytes: []const u8) std.Io.Reader {
    return std.Io.Reader.fixed(bytes);
}

/// 0.15 `Dir.realpathAlloc` replacement: realpath into a stack buffer, dupe.
pub fn realpathAlloc(alloc: std.mem.Allocator, dir: std.Io.Dir, sub_path: []const u8) ![]u8 {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = if (std.mem.eql(u8, sub_path, "."))
        try dir.realPath(get(), &buf)
    else
        try dir.realPathFile(get(), sub_path, &buf);
    return alloc.dupe(u8, buf[0..n]);
}

// --- std.fs absolute-path API replacements (0.17 moved these to Io.Dir with io) ---

pub fn openFileAbsolute(path: []const u8, flags: std.Io.Dir.OpenFileOptions) !std.Io.File {
    return std.Io.Dir.openFileAbsolute(get(), path, flags);
}

pub fn createFileAbsolute(path: []const u8, flags: std.Io.Dir.CreateFileOptions) !std.Io.File {
    return std.Io.Dir.createFileAbsolute(get(), path, flags);
}

pub fn accessAbsolute(path: []const u8, flags: std.Io.Dir.AccessOptions) !void {
    return std.Io.Dir.accessAbsolute(get(), path, flags);
}

/// Existence check (files and directories) that avoids `access`.
/// std's Windows `dirAccess` answers `INVALID_INFO_CLASS` on some builds and
/// panics, so existence is probed by opening and by treating `IsDir` as a hit.
pub fn pathExistsAbsolute(path: []const u8) bool {
    var f = openFileAbsolute(path, .{}) catch |err| switch (err) {
        error.IsDir => return true,
        else => return false,
    };
    f.close(get());
    return true;
}

/// 0.15 `std.time.timestamp()` replacement (unix seconds via the global Io).
pub fn unixNow() i64 {
    return @intCast(@divTrunc(nowTs().nanoseconds, std.time.ns_per_s));
}

/// 0.15 `std.time.milliTimestamp()` replacement (unix milliseconds via the global Io).
pub fn unixMicro() i64 {
    return @intCast(@divTrunc(nowTs().nanoseconds, std.time.ns_per_us));
}

pub fn unixMilli() i64 {
    return @intCast(@divTrunc(nowTs().nanoseconds, std.time.ns_per_ms));
}

/// Current wall-clock timestamp (0.17 Io-based time access).
pub fn nowTs() std.Io.Timestamp {
    return std.Io.Clock.now(.real, get());
}

/// Sleep for `ns` nanoseconds on the awake (monotonic) clock.
pub fn sleepNs(ns: u64) std.Io.Cancelable!void {
    return std.Io.sleep(get(), std.Io.Duration.fromNanoseconds(@intCast(ns)), .awake);
}

pub fn makeDirAbsolute(path: []const u8) !void {
    return std.Io.Dir.createDirAbsolute(get(), path, .default_dir);
}

pub fn renameAbsolute(old_path: []const u8, new_path: []const u8) !void {
    return std.Io.Dir.renameAbsolute(old_path, new_path, get());
}

pub fn close(file: std.Io.File) void {
    file.close(get());
}

/// 0.15 `file.readToEndAlloc(alloc, max)` replacement (streaming read).
/// 0.15 `file.read(buf)` replacement (single scatter buffer).
pub fn fileRead(file: std.Io.File, buf: []u8) !usize {
    return file.readStreaming(get(), &.{buf});
}

pub fn readFileAllocHandle(alloc: std.mem.Allocator, file: std.Io.File, max: usize) ![]u8 {
    var buf: [8192]u8 = undefined;
    var r = file.reader(get(), &buf);
    return r.interface.allocRemaining(alloc, .limited(max));
}

pub fn makePath(dir: std.Io.Dir, sub_path: []const u8) !void {
    return dir.createDirPath(get(), sub_path);
}

pub fn access(dir: std.Io.Dir, sub_path: []const u8) !void {
    return dir.access(get(), sub_path, .{});
}

pub fn statFile(dir: std.Io.Dir, sub_path: []const u8) !std.Io.Dir.Stat {
    return dir.statFile(get(), sub_path, .{});
}

pub fn openFile(dir: std.Io.Dir, sub_path: []const u8, flags: std.Io.Dir.OpenFileOptions) !std.Io.File {
    return dir.openFile(get(), sub_path, flags);
}

pub fn writeFile(dir: std.Io.Dir, sub_path: []const u8, data: []const u8) !void {
    return dir.writeFile(get(), .{ .sub_path = sub_path, .data = data });
}

pub fn fileWriteAll(file: std.Io.File, bytes: []const u8) !void {
    try file.writeStreamingAll(get(), bytes);
}

pub fn deleteFileAbsolute(path: []const u8) !void {
    return std.Io.Dir.deleteFileAbsolute(get(), path);
}

/// 0.15 `std.fs.selfExePathAlloc` replacement (io.vtable-based in 0.17).
pub fn selfExePathAlloc(alloc: std.mem.Allocator) ![]u8 {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try std.process.executablePath(get(), &buf);
    return alloc.dupe(u8, buf[0..n]);
}

/// Build a `std.process.Environ.Map` from the process environment
/// (0.17 replacement for the implicit environ in http.Client.initDefaultProxies).
pub fn environMap(alloc: std.mem.Allocator) !std.process.Environ.Map {
    var map = std.process.Environ.Map.init(alloc);
    errdefer map.deinit();
    switch (builtin.os.tag) {
        .windows => try map.putWindowsBlock(.{ .ptr = std.os.windows.peb().ProcessParameters.Environment }),
        else => {
            var n: usize = 0;
            while (std.c.environ[n] != null) n += 1;
            try map.putPosixBlock(.{ .slice = @ptrCast(std.c.environ[0..n :null]) });
        },
    }
    return map;
}

/// 0.15 `std.crypto.random.bytes` replacement (CSPRNG via the global Io).
pub fn randomBytes(buf: []u8) void {
    get().random(buf);
}

/// 0.17 removed std.ascii.indexOfIgnoreCase; case-insensitive substring search.
pub fn indexOfIgnoreCase(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0) return 0;
    if (needle.len > haystack.len) return null;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        var j: usize = 0;
        while (j < needle.len and std.ascii.toLower(haystack[i + j]) == std.ascii.toLower(needle[j])) : (j += 1) {}
        if (j == needle.len) return i;
    }
    return null;
}

/// 0.15 `File.stdout().deprecatedWriter()` replacement: caller keeps the returned
/// File.Writer value alive and passes `&w.interface` where a *Writer is needed.
pub fn stdoutWriter(buf: []u8) std.Io.File.Writer {
    return std.Io.File.stdout().writerStreaming(get(), buf);
}

/// The stderr counterpart of `stdoutWriter`: a caller keeps the returned
/// File.Writer value alive and passes `&w.interface` where a *Writer is needed.
pub fn stderrWriter(buf: []u8) std.Io.File.Writer {
    return std.Io.File.stderr().writerStreaming(get(), buf);
}

pub fn stdinReader(buf: []u8) std.Io.File.Reader {
    return std.Io.File.stdin().readerStreaming(get(), buf);
}

/// 0.15 `std.process.getCwdAlloc` replacement.
pub fn cwdAlloc(alloc: std.mem.Allocator) ![:0]u8 {
    return std.process.currentPathAlloc(get(), alloc);
}

/// 0.15 std.net compat shims (Address/parseIp/initIp4/tcpConnectToAddress).
pub const net = struct {
    pub const Address = std.Io.net.IpAddress;
    pub const Stream = std.Io.net.Stream;
    pub const Server = std.Io.net.Server;

    pub fn parseIp(text: []const u8, port: u16) !std.Io.net.IpAddress {
        if (std.mem.indexOfScalar(u8, text, ':') != null) {
            return .{ .ip6 = try std.Io.net.Ip6Address.parse(text, port) };
        }
        return .{ .ip4 = try std.Io.net.Ip4Address.parse(text, port) };
    }

    pub fn parseIp4(text: []const u8, port: u16) !std.Io.net.IpAddress {
        return .{ .ip4 = try std.Io.net.Ip4Address.parse(text, port) };
    }

    pub fn parseIp6(text: []const u8, port: u16) !std.Io.net.IpAddress {
        return .{ .ip6 = try std.Io.net.Ip6Address.parse(text, port) };
    }

    pub fn initIp6(bytes: [16]u8, port: u16, scope_id: u32) std.Io.net.IpAddress {
        return .{ .ip6 = .{ .bytes = bytes, .port = port, .interface = .{ .index = scope_id } } };
    }

    pub fn initIp4(bytes: [4]u8, port: u16) std.Io.net.IpAddress {
        return .{ .ip4 = .{ .bytes = bytes, .port = port } };
    }

    pub fn tcpConnectToAddress(address: std.Io.net.IpAddress) !std.Io.net.Stream {
        return address.connect(get(), .{ .mode = .stream });
    }
};
