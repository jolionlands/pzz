//! Shared poll shim: WSAPoll on windows, std.posix.poll elsewhere.
//!
//! 0.17 std.os.windows.ws2_32 dropped the poll API (WSAPoll, WSAPOLLFD and
//! the POLL* bits), and std.posix.pollfd resolves to the removed
//! ws2_32.pollfd, so the WinSock ABI is declared locally here. WSAPOLLFD
//! field order per the Windows SDK (winsock2.h): SOCKET fd; SHORT events;
//! SHORT revents; POLLIN is POLLRDNORM|POLLRDBAND (0x0100|0x0200 = 0x0300).
//! fd is pointer-sized (fd_t is a HANDLE on windows), so the element is 16
//! bytes on 64-bit Windows like the SDK struct; a 32-bit fd field makes
//! WSAPoll read and write past each element.
//! The posix branch still calls std.posix.poll with std.posix.POLL, unchanged.
const builtin = @import("builtin");
const std = @import("std");
const wake_pair = @import("wake_pair.zig");

pub const PollFd = extern struct { fd: std.posix.fd_t, events: i16, revents: i16 };

pub const POLL = if (builtin.os.tag == .windows)
    struct {
        pub const IN: i16 = 0x0300;
        pub const OUT: i16 = 0x0010;
        pub const ERR: i16 = 0x0001;
        pub const HUP: i16 = 0x0002;
        pub const NVAL: i16 = 0x0004;
    }
else
    std.posix.POLL;

/// Winsock error codes (winsock2.h) that the socket callers tell apart.
pub const WSA = struct {
    pub const EINTR: i32 = 10004;
    pub const EBADF: i32 = 10009;
    pub const EINVAL: i32 = 10022;
    pub const ENOTSOCK: i32 = 10038;
    pub const ENOBUFS: i32 = 10055;
    pub const ECONNRESET: i32 = 10054;
    pub const ETIMEDOUT: i32 = 10060;
};

/// One error set for both platforms. The names are the POSIX ones the event
/// loop and the socket callers already match on (BadFd, InvalidArg, ...).
pub const PollError = error{ Interrupted, BadFd, InvalidArg, OutOfMemory, ConnectionResetByPeer, TimedOut, Unexpected };

/// Map a WSAGetLastError() code onto PollError. ENOTSOCK and EBADF are the
/// bad-descriptor answer (POSIX poll/epoll give BadFd for the same thing),
/// EINTR restarts the wait, and anything unlisted is Unexpected.
pub fn mapWsaError(code: i32) PollError {
    return switch (code) {
        WSA.EINTR => error.Interrupted,
        WSA.EBADF, WSA.ENOTSOCK => error.BadFd,
        WSA.EINVAL => error.InvalidArg,
        WSA.ENOBUFS => error.OutOfMemory,
        WSA.ECONNRESET => error.ConnectionResetByPeer,
        WSA.ETIMEDOUT => error.TimedOut,
        else => error.Unexpected,
    };
}

extern "ws2_32" fn WSAPoll(fdArray: [*]PollFd, fds: u32, timeout: i32) callconv(.winapi) i32;
extern "ws2_32" fn WSAGetLastError() callconv(.winapi) i32;

/// Poll fds with a millisecond timeout (-1 infinite, 0 immediate). Windows
/// failures are reported as PollError via WSAGetLastError; POSIX failures
/// keep the std.posix.PollError set. A failed poll call on windows
/// (WSAPoll < 0) returns error.PollFailed. The oauth listener propagates it,
/// so a failed poll is an error, not the timeout that falls back to pasting
/// the callback URL.
pub fn pollFds(fds: []PollFd, timeout: i32) !usize {
    if (builtin.os.tag == .windows) {
        const rc = WSAPoll(fds.ptr, @intCast(fds.len), timeout);
        if (rc < 0) return mapWsaError(WSAGetLastError());
        return @intCast(rc);
    }
    if (builtin.os.tag != .windows) return pollPosix(fds, timeout);
    unreachable;
}

fn pollPosix(fds: []PollFd, timeout: i32) !usize {
    return std.posix.poll(@ptrCast(fds), timeout);
}

test "pollFds reads readiness from a real socket handle" {
    // wake_pair is a connected socket pair on windows, so these are SOCKET
    // values that must reach WSAPoll whole (a 32-bit fd truncates them).
    const pair = try wake_pair.make();
    defer wake_pair.close(pair[0]);
    defer wake_pair.close(pair[1]);

    var fds = [_]PollFd{.{ .fd = pair[0], .events = POLL.IN, .revents = 0 }};
    try std.testing.expectEqual(@as(usize, 0), try pollFds(&fds, 0));
    wake_pair.signal(pair[1]);
    try std.testing.expectEqual(@as(usize, 1), try pollFds(&fds, 1000));
}

fn expectMapped(code: i32, want: PollError) !void {
    try std.testing.expectEqual(want, mapWsaError(code));
}

test "mapWsaError maps bad descriptors to BadFd" {
    try expectMapped(WSA.ENOTSOCK, error.BadFd);
    try expectMapped(WSA.EBADF, error.BadFd);
}

test "mapWsaError keeps reset and timeout distinct from unexpected failures" {
    try expectMapped(WSA.ECONNRESET, error.ConnectionResetByPeer);
    try expectMapped(WSA.ETIMEDOUT, error.TimedOut);
    try expectMapped(WSA.EINVAL, error.InvalidArg);
    try expectMapped(WSA.ENOBUFS, error.OutOfMemory);
    try expectMapped(WSA.EINTR, error.Interrupted);
    try expectMapped(10093, error.Unexpected); // WSANOTINITIALISED
}

extern "kernel32" fn CreateEventExW(lpEventAttributes: ?*anyopaque, lpName: ?[*:0]const u16, dwFlags: u32, dwDesiredAccess: u32) callconv(.winapi) ?std.posix.fd_t;
extern "kernel32" fn CloseHandle(hObject: std.posix.fd_t) callconv(.winapi) i32;
extern "ws2_32" fn WSAStartup(version_requested: u16, lpWSAData: *anyopaque) callconv(.winapi) i32;

test "pollFds on a kernel handle reports BadFd (WSAENOTSOCK)" {
    if (builtin.os.tag == .windows) {
        // WSADATA is 408 bytes on x64 (400 on x86) and holds pointers: align 8, with slack.
        var wsa_data: [512]u8 align(8) = @splat(0);
        _ = WSAStartup(0x0202, @ptrCast(&wsa_data)); // idempotent; poll needs it
        const ev = CreateEventExW(null, null, 0, 0x00100000) orelse return error.CreateEventFailed; // SYNCHRONIZE
        defer _ = CloseHandle(ev);
        var fds = [_]PollFd{.{ .fd = ev, .events = POLL.IN, .revents = 0 }};
        try std.testing.expectError(error.BadFd, pollFds(&fds, 0));
    } else {
        return error.SkipZigTest;
    }
}
