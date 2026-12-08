//! Wake-channel primitive: a nonblocking, close-on-exec fd pair [read, write].
//!
//! POSIX: anonymous pipe via pipe2(.{ .NONBLOCK, .CLOEXEC }) — byte-identical
//! semantics to the direct pipe2 calls this module replaces.
//!
//! Windows: there is no pipe2 and CRT pipes are neither nonblocking nor
//! WSAPoll-able, so the pair is a self-connected loopback UDP socketpair (the
//! advisor-approved wake-channel design in PORTING-WINDOWS.md). Sockets are
//! stored as std.posix.fd_t (a Win32 HANDLE there) so existing fd_t APIs keep
//! compiling; use asSocket() before ws2_32/pollfd calls on windows.
const builtin = @import("builtin");
const std = @import("std");
const iog = @import("iog");

pub const Fd = std.posix.fd_t;
pub const Socket = std.posix.socket_t;

pub fn asFd(sock: Socket) Fd {
    return sock;
}

pub fn asSocket(fd: Fd) Socket {
    return fd;
}

// winsock externs (0.17 std.os.windows.ws2_32 no longer declares the fns).
pub const ws2 = struct {
    pub const SOCKET_ERROR: usize = @bitCast(@as(isize, -1));
    pub extern "ws2_32" fn WSAStartup(version_requested: c_short, lpWSAData: *anyopaque) c_int;
    pub extern "ws2_32" fn socket(af: c_int, kind: c_int, protocol: c_int) usize;
    pub extern "ws2_32" fn bind(s: usize, name: *const std.c.sockaddr, namelen: c_int) c_int;
    pub extern "ws2_32" fn connect(s: usize, name: *const std.c.sockaddr, namelen: c_int) c_int;
    pub extern "ws2_32" fn getsockname(s: usize, name: *std.c.sockaddr, namelen: *c_int) c_int;
    pub extern "ws2_32" fn closesocket(s: usize) c_int;
    pub extern "ws2_32" fn send(s: usize, buf: [*]const u8, len: c_int, flags: c_int) c_int;
    pub extern "ws2_32" fn recv(s: usize, buf: [*]u8, len: c_int, flags: c_int) c_int;
    pub extern "ws2_32" fn ioctlsocket(s: usize, cmd: c_long, argp: *c_ulong) c_int;
};
const FIONBIO: c_long = -2147195266; // 0x8004667e
/// Create a wake pair [read, write]. Both ends are nonblocking.
pub fn make() ![2]Fd {
    if (builtin.os.tag == .windows) {
        var wsa_data: [400]u8 align(4) = @splat(0);
        _ = ws2.WSAStartup(0x0202, @ptrCast(&wsa_data));
        // Bind to 127.0.0.1:0 and connect the write end to the address
        // getsockname reports. sockaddr.in fields hold NETWORK-order bytes;
        // the u32 addr field must be assigned the byte-swapped value
        // (0x0100007F on LE hosts) so memory contains 7f 00 00 01.
        var sa: std.c.sockaddr.in = .{ .addr = 0x0100007F, .port = 0 };
        const r = ws2.socket(std.posix.AF.INET, std.posix.SOCK.DGRAM, std.posix.IPPROTO.UDP);
        if (r == ws2.SOCKET_ERROR) return error.WakeSocketR;
        errdefer close(@ptrFromInt(r));
        var one: c_ulong = 1;
        _ = ws2.ioctlsocket(r, FIONBIO, &one);
        const slen: c_int = @sizeOf(std.c.sockaddr.in);
        if (ws2.bind(r, @ptrCast(&sa), slen) == -1) return error.WakeBindFailed;
        var bound_sa: std.c.sockaddr.in = .{ .addr = 0, .port = 0 };
        var bound_len: c_int = @sizeOf(std.c.sockaddr.in);
        if (ws2.getsockname(r, @ptrCast(&bound_sa), &bound_len) == -1) return error.WakeGetSockName;
        const w = ws2.socket(std.posix.AF.INET, std.posix.SOCK.DGRAM, std.posix.IPPROTO.UDP);
        if (w == ws2.SOCKET_ERROR) return error.WakeSocketW;
        errdefer close(@ptrFromInt(w));
        var sa2: std.c.sockaddr.in = .{ .addr = if (bound_sa.addr == 0) 0x0100007F else bound_sa.addr, .port = bound_sa.port };
        if (ws2.connect(w, @ptrCast(&sa2), slen) == -1) return error.WakeConnect;
        return .{ @ptrFromInt(r), @ptrFromInt(w) };
    }
    // 0.17: posix.pipe2 removed; the raw linux syscall returns usize where
    // errors are negative-errno encoded (E.init(rc) != .SUCCESS).
    var pipe_fds: [2]std.posix.fd_t = undefined;
    const rc = std.os.linux.pipe2(&pipe_fds, .{ .NONBLOCK = true, .CLOEXEC = true });
    if (std.os.linux.errno(rc) != .SUCCESS) return error.WakePipe;
    return .{ pipe_fds[0], pipe_fds[1] };
}

pub fn close(fd: Fd) void {
    if (builtin.os.tag == .windows) {
        _ = ws2.closesocket(@intFromPtr(fd));
        return;
    }
    _ = std.c.close(fd);
}

/// Best-effort 1-byte wake write. Errors are ignored (same contract as the
/// previous `std.c.write(fd, "\x01", 1)` call sites).
pub fn signal(fd: Fd) void {
    if (builtin.os.tag == .windows) {
        _ = ws2.send(@intFromPtr(fd), "\x01", 1, 0);
        return;
    }
    _ = std.c.write(fd, "\x01", 1); // cleanup: propagation impossible
}

/// Write all of `bytes` to a wake fd. Use this instead of iog.fileWriteAll on
/// a wake fd: on windows the fd is a UDP socket, and NtWriteFile rejects it
/// with STATUS_INVALID_PARAMETER, so the bytes go through ws2 send().
pub fn writeAll(fd: Fd, bytes: []const u8) !void {
    if (builtin.os.tag == .windows) {
        var sent: usize = 0;
        while (sent < bytes.len) {
            const n = ws2.send(@intFromPtr(fd), bytes[sent..].ptr, @intCast(bytes.len - sent), 0);
            if (n < 0) return error.WakeWriteFailed;
            sent += @intCast(n);
        }
        return;
    }
    const n = std.c.write(fd, bytes.ptr, bytes.len);
    if (n < 0 or @as(usize, @intCast(n)) != bytes.len) return error.WakeWriteFailed;
}

/// Drain pending wake bytes until the fd would block (nonblocking fd).
pub fn drain(fd: Fd) void {
    var buf: [32]u8 = undefined;
    while (true) {
        if (builtin.os.tag == .windows) {
            // recv: >0 bytes, 0 closed, SOCKET_ERROR (-1) wouldblock/error.
            const n = ws2.recv(@intFromPtr(fd), &buf, @intCast(buf.len), 0);
            if (n <= 0) return;
            continue;
        }
        _ = std.posix.read(fd, &buf) catch |err| switch (err) {
            error.WouldBlock => return,
            else => return,
        };
    }
}
