//! NET-1: a bounded connect deadline for the provider HTTP connections.
//!
//! Pi runs on Node's fetch (undici), whose `connect.timeout` is 10 s. `std.http`
//! opens the provider connection with no bound at all, so a `baseUrl` that
//! silently drops packets holds the request for the kernel's SYN-retry budget
//! (over 60 s) before anything reaches the user.
//!
//! Zig 0.17 threads every socket operation through `std.Io`, and the connect is
//! `Io.VTable.netConnectIp`. `std.Io.Threaded` has the option of a timeout but
//! does not implement it yet (`netConnectIpPosix` panics with
//! "TODO implement netConnectIpPosix with timeout"), so this module supplies
//! that one entry point: a non-blocking connect plus `poll` (POSIX) or
//! `WSAPoll` (Windows) with the deadline, no busy loop and no thread.
//! Everything else in the vtable is the real io, so the request path — DNS,
//! TLS, proxy tunnelling, reads and writes — is untouched; only the TCP
//! handshake is bounded, and it covers the same 10 s undici gives the socket.
//!
//! Two differences from undici are deliberate and documented here. DNS
//! resolution runs before the connection (`std.http` resolves the host itself),
//! so the deadline starts at the first TCP attempt; and std tries the resolved
//! addresses one after another, each under its own 10 s, where Node's
//! `autoSelectFamily` races them under one budget. Both are bounded, which the
//! unbounded connect was not.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const timing = @import("deadline.zig");
const win_poll = @import("../win_poll.zig");

/// undici's default `connect.timeout`, the value Pi relies on.
pub const default_connect_timeout_ms: u64 = 10_000;

/// The deadline of the connect in flight. Overridable for tests and for a
/// caller that has a narrower budget than Pi's; 0 means no deadline.
var connect_deadline_ms: std.atomic.Value(u64) = .init(default_connect_timeout_ms);

pub fn setTimeout(ms: u64) void {
    connect_deadline_ms.store(ms, .release);
}

pub fn timeoutMs() u64 {
    return connect_deadline_ms.load(.acquire);
}

// ── The io seam ────────────────────────────────────────────────────────

/// The real `netConnectIp`, kept so a non-stream socket mode still goes to the
/// io that knows how to open it. `boundedIo` keeps the original `userdata`, so
/// a forwarded call receives exactly what the real vtable expects.
const ConnectFn = *const fn (?*anyopaque, *const std.Io.net.IpAddress, std.Io.net.IpAddress.ConnectOptions) std.Io.net.IpAddress.ConnectError!std.Io.net.Socket;
var real_net_connect: ConnectFn = undefined;
const providers = @import("api.zig");
const OperateFn = @FieldType(std.Io.VTable, "operate");
var real_operate: OperateFn = undefined;

pub fn interruptSocket(handle: std.Io.net.Socket.Handle) void {
    if (builtin.os.tag == .windows) {
        // Winsock SD_BOTH sends a FIN but leaves an outstanding AFD.RECEIVE
        // waiting for the peer. Abort the connection itself to wake local I/O.
        const windows = std.os.windows;
        const disconnect: windows.AFD.PARTIAL_DISCONNECT_INFO = .{
            .DisconnectMode = .{ .ABORTIVE = true },
            .Timeout = -1,
        };
        _ = iog.get().operate(.{ .device_io_control = .{
            .file = .{ .handle = handle, .flags = .{ .nonblocking = false } },
            .code = windows.IOCTL.AFD.PARTIAL_DISCONNECT,
            .in = std.mem.asBytes(&disconnect),
        } }) catch {};
    } else {
        _ = std.posix.system.shutdown(handle, std.posix.SHUT.RDWR);
    }
}

const SocketInterrupt = struct {
    aborter: providers.Aborter = .{ .vt = &providers.Aborter.Bind(@This(), abort).vt },
    handle: std.Io.net.Socket.Handle,

    fn abort(self: *@This()) void {
        interruptSocket(self.handle);
    }
};

fn operateInterruptible(userdata: ?*anyopaque, op: std.Io.Operation) std.Io.Cancelable!std.Io.Operation.Result {
    const handle = switch (op) {
        .net_read => |read| read.socket_handle,
        .net_write => |write| write.socket_handle,
        else => return real_operate(userdata, op),
    };
    blind = false;
    const deadline = timing.reader;
    if (deadline) |d| try d.enterRead();
    defer if (deadline) |d| d.leaveRead();
    const slot = providers.start_interrupt.slot;
    var wake = SocketInterrupt{ .handle = handle };
    if (slot) |s| s.set(&wake.aborter);
    defer if (slot) |s| s.set(null);
    if (slot != null) if (providers.start_interrupt.cancel) |poll| if (poll.isCanceled()) return error.Canceled;
    if (deadline == null and read_progress == null) return providerOperation(userdata, op);
    return timedOperation(userdata, op, handle) catch |err| switch (err) {
        error.Canceled => |e| return e,
        error.SendProgressUnknown => {
            blind = true;
            return if (op == .net_read) .{ .net_read = error.Unexpected } else .{ .net_write = error.Unexpected };
        },
    };
}

// ── The request body on its way ────────────────────────────────────────
//
// The kernel takes a request body long before a slow uplink has carried it.
// An idle limit that starts when the write returns can therefore run out
// while the peer is still receiving the request. So a read under an idle limit
// first waits until the peer has acknowledged what was written, or has
// something to read. Every byte acknowledged on the way is progress.

const Handle = std.Io.net.Socket.Handle;

const Upload = struct {
    handle: Handle,
    /// Windows: what `acknowledged` reports once all of it has arrived.
    end: u64 = 0,
    /// Written, and not acknowledged when the system was last asked.
    left: u64 = 0,
};

/// What this thread wrote to the socket of its request. Null once the peer has
/// acknowledged all of it.
threadlocal var upload: ?Upload = null;

/// Bytes of the request body not handed to the socket yet, for the display.
pub threadlocal var queued: u64 = 0;

/// The last operation failed because the system would not say how much of the
/// request has arrived. `http_client.readCause` names it.
pub threadlocal var blind: bool = false;

/// How often a wait asks again. An answer or a writable socket ends it at once.
const ask_ms = 50;

/// One TLS record. A blocking write of a whole body would hide its progress.
const write_max = 16 * 1024;

const TimedError = std.Io.Cancelable || error{SendProgressUnknown};

fn timedOperation(userdata: ?*anyopaque, op: std.Io.Operation, handle: Handle) TimedError!std.Io.Operation.Result {
    if (op == .net_write) {
        if (upload == null or upload.?.handle != handle)
            upload = .{ .handle = handle, .end = if (builtin.os.tag == .windows) try acknowledged(handle) else 0 };
        if (!try isReady(handle, win_poll.POLL.OUT, 0)) try awaitPeer(userdata, handle, win_poll.POLL.OUT);
        var slices: [8][]const u8 = undefined;
        const result = try providerOperation(userdata, .{ .net_write = firstPart(op.net_write, &slices) });
        if (result.net_write) |n| {
            upload.?.end += n;
            upload.?.left += n;
            queued -|= n;
            if (n != 0) try noteSent();
        } else |_| {} // The caller receives the original write error.
        return result;
    }
    try awaitPeer(userdata, handle, win_poll.POLL.IN);
    const result = try providerOperation(userdata, op);
    if (result.net_read) |read| {
        if (read.data_len != 0) if (read_progress) |stamp| noteProgress(stamp, awakeMs(), read_idle_ms);
    } else |_| {} // The caller receives the original read error.
    return result;
}

/// Returns when the socket is ready for `events`, or, before a read, when the
/// peer has acknowledged the whole request.
fn awaitPeer(userdata: ?*anyopaque, handle: Handle, events: i16) TimedError!void {
    const up = if (upload) |*u| u else return;
    if (up.handle != handle) return;
    while (true) {
        const left = unacknowledged(up.*) catch |err| {
            // A broken connection is ready, and the operation says what broke.
            if (try isReady(handle, events, 0)) return;
            return err;
        };
        if (left < up.left) {
            up.left = left;
            try noteSent();
        }
        if (left == 0 and events == win_poll.POLL.IN) {
            upload = null;
            return;
        }
        if (try isReady(handle, events, ask_ms)) return;
        try (std.Io{ .userdata = userdata, .vtable = wrapped_source.? }).checkCancel();
        if (providers.start_interrupt.cancel) |poll| if (poll.isCanceled()) return error.Canceled;
    }
}

fn noteSent() std.Io.Cancelable!void {
    if (read_progress) |stamp| noteProgress(stamp, awakeMs(), read_idle_ms);
    const d = timing.reader orelse return;
    if (d.clock) |clock| clock.unsent.store(queued + upload.?.left, .release);
    try d.progress();
}

/// True for a socket that failed or was shut down too: the operation returns.
fn isReady(handle: Handle, events: i16, wait_ms: i32) error{SendProgressUnknown}!bool {
    var fds = [1]win_poll.PollFd{.{ .fd = handle, .events = events, .revents = 0 }};
    return (win_poll.pollFds(&fds, wait_ms) catch return error.SendProgressUnknown) != 0;
}

/// The bytes written to the socket that the peer has not acknowledged, both
/// those in flight and those the kernel has not sent yet.
fn unacknowledged(up: Upload) error{SendProgressUnknown}!u64 {
    switch (builtin.os.tag) {
        .windows => return up.end -| try acknowledged(up.handle),
        .linux => {
            var n: c_int = 0;
            const linux = std.os.linux;
            if (linux.errno(linux.ioctl(up.handle, linux.T.IOCOUTQ, @intFromPtr(&n))) != .SUCCESS or n < 0) return error.SendProgressUnknown;
            return @intCast(n);
        },
        .macos => {
            var n: c_int = 0;
            var len: std.posix.socklen_t = @sizeOf(c_int);
            if (std.c.getsockopt(up.handle, std.posix.SOL.SOCKET, std.c.SO.NWRITE, &n, &len) != 0 or n < 0) return error.SendProgressUnknown;
            return @intCast(n);
        },
        else => @compileError("no query for unacknowledged socket bytes on this system"),
    }
}

/// Windows has no count of the bytes a socket still holds, only totals since
/// the connection was made.
fn acknowledged(handle: Handle) error{SendProgressUnknown}!u64 {
    var version: u32 = 0;
    var info: ws2.TcpInfo = undefined;
    var len: u32 = 0;
    if (ws2.WSAIoctl(@intFromPtr(handle), ws2.SIO_TCP_INFO, &version, @sizeOf(u32), &info, @sizeOf(ws2.TcpInfo), &len, null, null) != 0 or
        len < @sizeOf(ws2.TcpInfo)) return error.SendProgressUnknown;
    return info.bytes_out -| info.bytes_retrans -| info.bytes_in_flight;
}

/// At most `write_max` bytes of a write, in order. A short write is complete
/// for the caller, which comes back with the rest.
fn firstPart(write: std.Io.Operation.NetWrite, slices: *[8][]const u8) std.Io.Operation.NetWrite {
    const last = write.data[write.data.len - 1];
    var total = write.header.len +| (last.len *| write.splat);
    for (write.data[0 .. write.data.len - 1]) |bytes| total +|= bytes.len;
    if (total <= write_max) return write;

    var part = write;
    part.header = write.header[0..@min(write.header.len, write_max)];
    var left = write_max - part.header.len;
    var count: usize = 0;
    for (write.data, 0..) |bytes, i| {
        if (left == 0 or count == slices.len) break;
        if (i == write.data.len - 1 and write.splat == 0) break;
        slices[count] = bytes[0..@min(bytes.len, left)];
        left -= slices[count].len;
        count += 1;
    }
    if (count == 0) {
        slices[0] = "";
        count = 1;
    }
    part.data = slices[0..count];
    part.splat = 1;
    return part;
}

/// Scoped to a synchronous reader so partial SSE lines count as progress.
pub threadlocal var read_progress: ?*std.atomic.Value(i64) = null;
pub threadlocal var read_idle_ms: u64 = 0;

fn noteProgress(stamp: *std.atomic.Value(i64), now: i64, idle_ms: u64) void {
    // Only this reader updates the stamp. A late fragment must not revive
    // a wait that expired before the watchdog got a chance to run.
    const elapsed = now -| stamp.load(.acquire);
    if (idle_ms != 0 and elapsed >= 0 and @as(u64, @intCast(elapsed)) >= idle_ms) return;
    stamp.store(now, .release);
}

test "PZZ idle progress counts fragments but never revives an expired wait" {
    var stamp: std.atomic.Value(i64) = .init(100);
    noteProgress(&stamp, 249, 150);
    try std.testing.expectEqual(@as(i64, 249), stamp.load(.acquire));
    noteProgress(&stamp, 399, 150);
    noteProgress(&stamp, 500, 150);
    try std.testing.expectEqual(@as(i64, 249), stamp.load(.acquire));
    noteProgress(&stamp, 700, 0);
    try std.testing.expectEqual(@as(i64, 700), stamp.load(.acquire));
}

pub fn awakeMs() i64 {
    return @intCast(@divTrunc(std.Io.Clock.now(.awake, iog.get()).nanoseconds, std.time.ns_per_ms));
}

// Threaded.netReadWindows reports a local abort as an unexpected NTSTATUS
// and prints a stack trace over the editor in debug builds. Keep the same
// cancellable AFD receive, translating local disconnects at the I/O boundary.
fn windowsReceive(userdata: ?*anyopaque, read: std.Io.Operation.NetRead) std.Io.Cancelable!std.Io.Operation.Result {
    const win = std.os.windows;
    var buffers: [16]win.AFD.WSABUF(.@"var") = undefined;
    var count: u32 = 0;
    for (read.data) |bytes| {
        if (bytes.len == 0) continue;
        const len = @min(bytes.len, std.math.maxInt(u32));
        buffers[count] = .{ .buf = bytes.ptr, .len = @intCast(len) };
        count += 1;
        if (count == buffers.len or len != bytes.len) break;
    }
    if (count == 0) return .{ .net_read = .{ .data_len = 0 } };
    const info: win.AFD.RECV_INFO = .{
        .BufferArray = &buffers,
        .BufferCount = count,
        .AfdFlags = .{ .NO_FAST_IO = true, .OVERLAPPED = true },
        .TdiFlags = .{ .NORMAL = true },
    };
    const result = try real_operate(userdata, .{ .device_io_control = .{
        .file = .{ .handle = read.socket_handle, .flags = .{ .nonblocking = true } },
        .code = win.IOCTL.AFD.RECEIVE,
        .in = std.mem.asBytes(&info),
    } });
    const status = result.device_io_control;
    return .{ .net_read = switch (status.u.Status) {
        .SUCCESS => .{ .data_len = status.Information },
        .CANCELLED => return error.Canceled,
        .LOCAL_DISCONNECT, .CONNECTION_DISCONNECTED, .CONNECTION_ABORTED,
        .CONNECTION_RESET, .REMOTE_DISCONNECT => error.ConnectionResetByPeer,
        .IO_TIMEOUT => error.ConnectionTimedOut,
        .INSUFFICIENT_RESOURCES => error.SystemResources,
        else => error.Unexpected,
    } };
}

fn providerOperation(userdata: ?*anyopaque, op: std.Io.Operation) std.Io.Cancelable!std.Io.Operation.Result {
    if (builtin.os.tag == .windows and op == .net_read and op.net_read.control.len == 0)
        return windowsReceive(userdata, op.net_read);
    return real_operate(userdata, op);
}

const CloseFn = *const fn (?*anyopaque, []const std.Io.net.Socket) void;
var real_net_close: CloseFn = undefined;
/// The source vtable the copy was taken from; the process usually has one
/// (`main`'s `std.Io.Threaded`, `std.testing.io` in the suite).
var wrapped_source: ?*const std.Io.VTable = null;
var wrapped_vtable: std.Io.VTable = undefined;
var wrap_mutex: std.Io.Mutex = .init;

/// `io` with a bounded TCP connect. Every other operation is the one `io`
/// already had, so a client using this io behaves exactly as before apart from
/// giving up on a connect that never completes.
pub fn boundedIo(io: std.Io) std.Io {
    if (io.vtable.netConnectIp == netConnectBounded) return io;
    // Uncancelable: a short section, and a canceled request that went on without the lock
    // would copy the vtable while another caller does.
    wrap_mutex.lockUncancelable(io);
    defer wrap_mutex.unlock(io);
    if (wrapped_source != io.vtable) {
        wrapped_vtable = io.vtable.*;
        real_net_connect = io.vtable.netConnectIp;
        real_operate = io.vtable.operate;
        wrapped_vtable.operate = operateInterruptible;
        wrapped_vtable.netConnectIp = netConnectBounded;
        real_net_close = io.vtable.netClose;
        if (builtin.os.tag == .windows) wrapped_vtable.netClose = netCloseBounded;
        wrapped_source = io.vtable;
    }
    return .{ .userdata = io.userdata, .vtable = &wrapped_vtable };
}

/// Windows: `windowsConnect` opens Winsock sockets, and Winsock must close what
/// it opened. `std.Io.Threaded` closes every socket with `CloseHandle`, which
/// frees the handle but leaves Winsock's entry behind: a pipe that later gets
/// the same handle value is taken for a socket, and the event loop cannot
/// register it (bash, PowerShell and MCP children then fail with `Io`). So the
/// bounded io closes with `closesocket`, and a handle Winsock does not own (one
/// of std's own AFD sockets) goes to the real close.
fn netCloseBounded(userdata: ?*anyopaque, sockets: []const std.Io.net.Socket) void {
    for (sockets) |socket| {
        if (builtin.os.tag == .windows and ws2.closesocket(@intFromPtr(socket.handle)) == 0) continue;
        real_net_close(userdata, &.{socket});
    }
}

fn netConnectBounded(
    userdata: ?*anyopaque,
    address: *const std.Io.net.IpAddress,
    options: std.Io.net.IpAddress.ConnectOptions,
) std.Io.net.IpAddress.ConnectError!std.Io.net.Socket {
    // Only a stream is a provider connection; anything else (a datagram or raw
    // socket some future caller asks for) keeps the io's own behaviour.
    if (options.mode != .stream) return real_net_connect(userdata, address, options);
    const ms = switch (options.timeout) {
        .none => timeoutMs(),
        .duration => |duration| @as(u64, @intCast(@divTrunc(duration.raw.nanoseconds, std.time.ns_per_ms))),
        .deadline => |deadline| blk: {
            const now = std.Io.Clock.now(deadline.clock, iog.get()).nanoseconds;
            const left = deadline.raw.nanoseconds - now;
            break :blk if (left <= 0) 0 else @as(u64, @intCast(@divTrunc(left, std.time.ns_per_ms)));
        },
    };
    // The new socket can get the handle of the last one.
    upload = null;
    return tcpConnect(address.*, ms);
}

/// The sockaddr of an address as the C ABI spells it.
const SockAddr = struct {
    storage: Storage = .{ .in6 = std.mem.zeroes(std.c.sockaddr.in6) },
    len: std.posix.socklen_t,

    const Storage = union { in: std.c.sockaddr.in, in6: std.c.sockaddr.in6 };

    fn init(address: std.Io.net.IpAddress) SockAddr {
        return switch (address) {
            .ip4 => |a| .{
                .storage = .{ .in = .{
                    .family = std.posix.AF.INET,
                    .port = std.mem.nativeToBig(u16, a.port),
                    .addr = @bitCast(a.bytes),
                    .zero = @splat(0),
                } },
                .len = @sizeOf(std.c.sockaddr.in),
            },
            .ip6 => |a| .{
                .storage = .{ .in6 = .{
                    .family = std.posix.AF.INET6,
                    .port = std.mem.nativeToBig(u16, a.port),
                    .flowinfo = a.flow,
                    .addr = a.bytes,
                    .scope_id = a.interface.index,
                } },
                .len = @sizeOf(std.c.sockaddr.in6),
            },
        };
    }

    fn ptr(self: *const SockAddr) *const std.c.sockaddr {
        return @ptrCast(&self.storage);
    }
};

fn tcpConnect(address: std.Io.net.IpAddress, timeout_ms: u64) std.Io.net.IpAddress.ConnectError!std.Io.net.Socket {
    return if (builtin.os.tag == .windows) windowsConnect(address, timeout_ms) else posixConnect(address, timeout_ms);
}

/// POSIX: a non-blocking `connect` and `poll` on writability. `poll` returning
/// zero is the deadline; a writable socket is checked with `getpeername`,
/// because a failed connect reports writable too.
fn posixConnect(address: std.Io.net.IpAddress, timeout_ms: u64) std.Io.net.IpAddress.ConnectError!std.Io.net.Socket {
    const posix = std.posix;
    const sa = SockAddr.init(address);
    const fd = std.c.socket(@intCast(sa.ptr().family), @intCast(posix.SOCK.STREAM | posix.SOCK.CLOEXEC), @intCast(posix.IPPROTO.TCP));
    if (fd < 0) return posixErrno(posix.errno(fd));
    errdefer _ = std.c.close(fd);

    const flags = std.c.fcntl(fd, posix.F.GETFL, @as(c_int, 0));
    if (flags < 0) return error.Unexpected;
    const nonblock: c_int = @bitCast(posix.O{ .NONBLOCK = true });
    if (std.c.fcntl(fd, posix.F.SETFL, flags | nonblock) < 0) return error.Unexpected;
    // The socket goes back to blocking before std reads and writes with it.
    errdefer _ = std.c.fcntl(fd, posix.F.SETFL, flags);

    switch (posix.errno(std.c.connect(fd, sa.ptr(), sa.len))) {
        .SUCCESS => {
            _ = std.c.fcntl(fd, posix.F.SETFL, flags);
            return .{ .handle = fd, .address = address };
        },
        .INPROGRESS, .AGAIN, .ALREADY, .INTR => {},
        else => |err| return posixErrno(err),
    }

    var fds = [1]posix.pollfd{.{ .fd = fd, .events = posix.POLL.OUT, .revents = 0 }};
    const ready = posix.poll(&fds, waitMs(timeout_ms)) catch return error.SystemResources;
    if (ready == 0) return error.Timeout;
    if (fds[0].revents & (posix.POLL.NVAL) != 0) return error.Unexpected;
    // Connected or refused: the handshake is over either way, and getpeername
    // only succeeds on a socket that completed it.
    var peer: std.c.sockaddr.in6 = undefined;
    var peer_len: posix.socklen_t = @sizeOf(std.c.sockaddr.in6);
    switch (posix.errno(std.c.getpeername(fd, @ptrCast(&peer), &peer_len))) {
        .SUCCESS => {},
        .NOTCONN, .CONNREFUSED => return error.ConnectionRefused,
        else => |err| return posixErrno(err),
    }
    _ = std.c.fcntl(fd, posix.F.SETFL, flags);
    return .{ .handle = fd, .address = address };
}

fn posixErrno(err: std.posix.E) std.Io.net.IpAddress.ConnectError {
    return switch (err) {
        .CONNREFUSED, .NOTCONN => error.ConnectionRefused,
        .CONNRESET => error.ConnectionResetByPeer,
        .HOSTUNREACH => error.HostUnreachable,
        .NETUNREACH, .NETDOWN => error.NetworkUnreachable,
        .TIMEDOUT => error.Timeout,
        .ACCES, .PERM => error.AccessDenied,
        .MFILE => error.ProcessFdQuotaExceeded,
        .NFILE => error.SystemFdQuotaExceeded,
        .NOBUFS, .NOMEM => error.SystemResources,
        .AFNOSUPPORT => error.AddressFamilyUnsupported,
        .PROTONOSUPPORT => error.ProtocolUnsupportedByAddressFamily,
        else => error.Unexpected,
    };
}

// winsock externs (0.17 std.os.windows.ws2_32 no longer declares the fns).
const ws2 = struct {
    const SOCKET_ERROR: isize = -1;
    const WSAEWOULDBLOCK: c_int = 10035;
    const WSAECONNREFUSED: c_int = 10061;
    const WSAETIMEDOUT: c_int = 10060;
    const WSAEHOSTUNREACH: c_int = 10065;
    const WSAENETUNREACH: c_int = 10051;
    const FIONBIO: c_long = -2147195266; // 0x8004667e
    const PollFd = extern struct { fd: usize, events: i16, revents: i16 };
    const POLLOUT: i16 = 0x0010;
    const SOL_SOCKET: c_int = 0xffff;
    const SO_ERROR: c_int = 0x1007;
    /// `_WSAIORW(IOC_VENDOR, 39)`, Windows 10 1703 and later.
    const SIO_TCP_INFO: u32 = 0xd8000027;
    /// `TCP_INFO_v0` of mstcpip.h.
    const TcpInfo = extern struct {
        state: c_int,
        mss: u32,
        connection_time_ms: u64,
        timestamps_enabled: u8,
        rtt_us: u32,
        min_rtt_us: u32,
        bytes_in_flight: u32,
        cwnd: u32,
        snd_wnd: u32,
        rcv_wnd: u32,
        rcv_buf: u32,
        bytes_out: u64,
        bytes_in: u64,
        bytes_reordered: u32,
        bytes_retrans: u32,
        fast_retrans: u32,
        dup_acks_in: u32,
        timeout_episodes: u32,
        syn_retrans: u8,
    };

    extern "ws2_32" fn WSAStartup(version_requested: c_short, lpWSAData: *anyopaque) callconv(.winapi) c_int;
    extern "ws2_32" fn WSAGetLastError() callconv(.winapi) c_int;
    extern "ws2_32" fn socket(af: c_int, kind: c_int, protocol: c_int) callconv(.winapi) usize;
    extern "ws2_32" fn connect(s: usize, name: *const std.c.sockaddr, namelen: c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn closesocket(s: usize) callconv(.winapi) c_int;
    extern "ws2_32" fn ioctlsocket(s: usize, cmd: c_long, argp: *c_ulong) callconv(.winapi) c_int;
    extern "ws2_32" fn getsockopt(s: usize, level: c_int, optname: c_int, optval: *anyopaque, optlen: *c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn WSAIoctl(s: usize, code: u32, in: ?*const anyopaque, in_len: u32, out: ?*anyopaque, out_len: u32, returned: *u32, overlapped: ?*anyopaque, routine: ?*const anyopaque) callconv(.winapi) c_int;
    extern "ws2_32" fn WSAPoll(fd_array: [*]PollFd, fds: u32, timeout: c_int) callconv(.winapi) c_int;
};

/// Windows: the same shape over Winsock, which spells a non-blocking connect
/// `WSAEWOULDBLOCK` and reports the outcome through the socket's pending error.
fn windowsConnect(address: std.Io.net.IpAddress, timeout_ms: u64) std.Io.net.IpAddress.ConnectError!std.Io.net.Socket {
    if (builtin.os.tag != .windows) unreachable;
    var wsa_data: [512]u8 align(8) = @splat(0);
    _ = ws2.WSAStartup(0x0202, @ptrCast(&wsa_data));
    const sa = SockAddr.init(address);
    const raw = ws2.socket(sa.ptr().family, std.posix.SOCK.STREAM, std.posix.IPPROTO.TCP);
    if (raw == @as(usize, @bitCast(ws2.SOCKET_ERROR))) return error.SystemResources;
    errdefer _ = ws2.closesocket(raw);

    var on: c_ulong = 1;
    if (ws2.ioctlsocket(raw, ws2.FIONBIO, &on) != 0) return error.Unexpected;
    if (ws2.connect(raw, sa.ptr(), @intCast(sa.len)) != 0) {
        if (ws2.WSAGetLastError() != ws2.WSAEWOULDBLOCK) return wsaErrno(ws2.WSAGetLastError());
        var fds = [1]ws2.PollFd{.{ .fd = raw, .events = ws2.POLLOUT, .revents = 0 }};
        switch (ws2.WSAPoll(&fds, 1, waitMs(timeout_ms))) {
            0 => return error.Timeout,
            1 => {},
            else => return error.Unexpected,
        }
        // The event only says the attempt finished; the socket's error code
        // says how.
        var code: c_int = 0;
        var code_len: c_int = @sizeOf(c_int);
        if (ws2.getsockopt(raw, ws2.SOL_SOCKET, ws2.SO_ERROR, @ptrCast(&code), &code_len) != 0) return error.Unexpected;
        if (code != 0) return wsaErrno(code);
    }
    var off: c_ulong = 0;
    if (ws2.ioctlsocket(raw, ws2.FIONBIO, &off) != 0) return error.Unexpected;
    // `Socket.handle` is a Win32 HANDLE on windows (a SOCKET value fits it),
    // and an fd on POSIX.
    return .{ .handle = winHandle(raw), .address = address };
}

fn winHandle(raw: usize) @FieldType(std.Io.net.Socket, "handle") {
    if (builtin.os.tag != .windows) unreachable;
    return @ptrFromInt(raw);
}

fn wsaErrno(code: c_int) std.Io.net.IpAddress.ConnectError {
    return switch (code) {
        ws2.WSAECONNREFUSED => error.ConnectionRefused,
        ws2.WSAETIMEDOUT => error.Timeout,
        ws2.WSAEHOSTUNREACH => error.HostUnreachable,
        ws2.WSAENETUNREACH => error.NetworkUnreachable,
        else => error.Unexpected,
    };
}

/// The poll timeout in milliseconds, clamped to what the call takes.
fn waitMs(timeout_ms: u64) i32 {
    if (timeout_ms == 0) return std.math.maxInt(i32);
    return if (timeout_ms > std.math.maxInt(i32)) std.math.maxInt(i32) else @intCast(timeout_ms);
}

// ── Bounding the tests themselves ──────────────────────────────────────

/// A test body that runs on its own thread, so a connect that regressed into
/// the kernel's SYN-retry wait fails the suite in `limit_ms` instead of hanging
/// it. Probes must own their inputs by value. Only a joined probe copies results
/// to the caller. A late worker may outlive the caller and the test allocator.
pub fn Bounded(comptime Ctx: type) type {
    return struct {
        const Shared = struct {
            probe: Ctx,
            left: std.atomic.Value(bool) = .init(false),

            // Exactly two owners. The second to leave frees the probe, even
            // when the worker finishes just as the waiter times out.
            fn release(self: *Shared) void {
                if (self.left.swap(true, .acq_rel)) std.heap.page_allocator.destroy(self);
            }
        };

        result: *Ctx,
        shared: *Shared,
        thread: std.Thread,

        pub fn start(ctx: *Ctx) !@This() {
            const shared = try std.heap.page_allocator.create(Shared);
            errdefer std.heap.page_allocator.destroy(shared);
            shared.* = .{ .probe = ctx.* };
            return .{ .result = ctx, .shared = shared, .thread = try std.Thread.spawn(.{}, call, .{shared}) };
        }

        /// `limit_ms` is only a backstop. A working deadline returns far sooner.
        pub fn wait(self: *@This(), limit_ms: u64) !void {
            defer self.shared.release();
            errdefer self.thread.detach();
            const io = iog.get();
            const until = std.Io.Clock.now(.awake, io).nanoseconds +| @as(i96, limit_ms) * std.time.ns_per_ms;
            while (!self.shared.left.load(.acquire)) {
                if (std.Io.Clock.now(.awake, io).nanoseconds >= until) return error.TestConnectHung;
                try std.Io.sleep(io, .fromMilliseconds(10), .awake);
            }
            self.thread.join();
            self.result.* = self.shared.probe;
        }

        fn call(shared: *Shared) void {
            defer shared.release();
            shared.probe.run();
        }
    };
}

// ── Tests ──────────────────────────────────────────────────────────────

test "NET-2 a late connect cannot write into the caller after the backstop" {
    const Probe = struct {
        changed: bool = false,
        var proceed: std.atomic.Value(bool) = .init(false);
        var wrote: std.atomic.Value(bool) = .init(false);

        fn run(self: *@This()) void {
            while (!proceed.load(.acquire)) std.atomic.spinLoopHint();
            self.changed = true;
            wrote.store(true, .release);
        }
    };

    // Hold the worker behind the deadline. Even a late write must be private.
    var caller: Probe = .{};
    var bounded = try Bounded(Probe).start(&caller);
    const result = bounded.wait(0);
    Probe.proceed.store(true, .release);
    try std.testing.expectError(error.TestConnectHung, result);
    for (0..300) |_| {
        if (Probe.wrote.load(.acquire)) break;
        try std.Io.sleep(iog.get(), .fromMilliseconds(10), .awake);
    }
    try std.testing.expect(Probe.wrote.load(.acquire));
    try std.testing.expect(!caller.changed);
}

/// A listener whose accept queue is full and that never accepts: Linux drops
/// the SYN of the next connect (its `tcp_abort_on_overflow` is 0 on the CI
/// host, so the overflow is silent), and the handshake never finishes. The
/// fills use the same connect, so the setup cannot hang either.
pub const HungListener = struct {
    server: std.Io.net.Server,
    port: u16,
    held: [3]std.Io.net.Stream = undefined,
    held_len: usize = 0,

    pub fn init(io: std.Io) !HungListener {
        const address = try std.Io.net.Ip4Address.parse("127.0.0.1", 0);
        var self: HungListener = .{
            .server = try (std.Io.net.IpAddress{ .ip4 = address }).listen(io, .{
                .kernel_backlog = 1,
                .mode = .stream,
            }),
            .port = 0,
        };
        self.port = self.server.socket.address.ip4.port;
        errdefer self.deinit(io);
        const target = std.Io.net.IpAddress{ .ip4 = try std.Io.net.Ip4Address.parse("127.0.0.1", self.port) };
        while (self.held_len < self.held.len) {
            const socket = tcpConnect(target, 200) catch |err| switch (err) {
                // Filled: from now on the kernel drops our SYNs.
                error.Timeout => break,
                else => return err,
            };
            self.held[self.held_len] = .{ .socket = socket };
            self.held_len += 1;
        }
        if (self.held_len == 0) return error.TestUnexpectedResult;
        return self;
    }

    pub fn deinit(self: *HungListener, io: std.Io) void {
        // The held sockets came from `tcpConnect`, so they close the way it
        // opened them (Winsock's `closesocket` on Windows).
        for (self.held[0..self.held_len]) |stream| stream.close(boundedIo(io));
        self.server.deinit(io);
    }
};

test "PZZ deadline never reuses a retired socket on the next request" {
    const Probe = struct {
        aborter: providers.Aborter = .{ .vt = &providers.Aborter.Bind(@This(), abort).vt },
        count: usize = 0,

        fn abort(self: *@This()) void {
            self.count += 1;
        }
    };
    var clock: timing.RequestClock = .{};
    var d: timing.Deadline = .{};
    var retired = Probe{};
    try d.begin(null, 1000, &clock, null, null);
    d.slot.?.set(&retired.aborter);
    try d.enterRead();
    d.leaveRead();
    d.end();
    try std.testing.expectEqual(@as(i64, 0), clock.read());
    try std.testing.expectEqual(@as(i64, 0), clock.idle_until.load(.acquire));
    try d.begin(5000, 0, null, null, null);
    // Fire during startup, before a socket has been published.
    d.slot.?.abort();
    d.end();
    try std.testing.expectEqual(@as(usize, 0), retired.count);
}

test "NET-1 a provider connect that is never answered ends at the deadline" {
    const io = iog.get();
    var hung = try HungListener.init(io);
    defer hung.deinit(io);

    setTimeout(300);
    defer setTimeout(default_connect_timeout_ms);

    const Probe = struct {
        port: u16,
        outcome: anyerror!void = error.Unexpected,
        elapsed_ns: i96 = 0,

        pub fn run(self: *@This()) void {
            const inner = iog.get();
            // page_allocator, not the test allocator: if the deadline ever
            // regresses this thread is abandoned mid-connect and must not
            // touch the allocator the runner tears down.
            var client: std.http.Client = .{ .allocator = std.heap.page_allocator, .io = boundedIo(inner) };
            defer client.deinit();
            const started = std.Io.Clock.now(.awake, inner).nanoseconds;
            const result = client.connectTcp(.{ .bytes = "127.0.0.1" }, self.port, .plain);
            self.outcome = if (result) |_| {} else |err| err;
            self.elapsed_ns = std.Io.Clock.now(.awake, inner).nanoseconds - started;
        }
    };
    var probe: Probe = .{ .port = hung.port };
    var bounded = try Bounded(Probe).start(&probe);
    try bounded.wait(3_000);

    try std.testing.expectError(error.Timeout, probe.outcome);
    // The kernel's own budget is over a minute; the deadline is what ends it.
    try std.testing.expect(probe.elapsed_ns < 3 * std.time.ns_per_s);
}

test "NET-1 a refused connect fails at once and is not reported as a timeout" {
    const io = iog.get();
    // Nothing listens on the port once the listener is closed.
    var hung = try HungListener.init(io);
    const port = hung.port;
    hung.deinit(io);

    var client: std.http.Client = .{ .allocator = std.testing.allocator, .io = boundedIo(io) };
    defer client.deinit();
    try std.testing.expectError(error.ConnectionRefused, client.connectTcp(.{ .bytes = "127.0.0.1" }, port, .plain));
}

test "P3-lock boundedIo: a canceled task waits for the wrapper's lock" {
    // The first caller copies the io's vtable into a process-wide one under `wrap_mutex`. A
    // request task can be that caller, and a request task is canceled when the turn is.
    const lock_cancel = @import("../../test/lock_cancel.zig");
    const Wrap = struct {
        fn call() void {
            _ = boundedIo(iog.get());
        }
    };
    try std.testing.expect(!try lock_cancel.returnsWhileHeld(&wrap_mutex, Wrap.call, .{}));
}

test "PZZ-10 a write is cut to one record in order" {
    var slices: [8][]const u8 = undefined;
    const long: [40_000]u8 = @splat('b');
    const cut = firstPart(.{ .socket_handle = undefined, .header = "head", .data = &.{ "a", &long, "tail" } }, &slices);
    try std.testing.expectEqualStrings("head", cut.header);
    try std.testing.expectEqual(@as(usize, 2), cut.data.len);
    try std.testing.expectEqualStrings("a", cut.data[0]);
    try std.testing.expectEqual(@as(usize, write_max - 5), cut.data[1].len);
    // A long header leaves no room, and std needs one slice all the same.
    const header = firstPart(.{ .socket_handle = undefined, .header = &long, .data = &.{"tail"} }, &slices);
    try std.testing.expectEqual(@as(usize, write_max), header.header.len);
    try std.testing.expectEqualStrings("", header.data[0]);
    // A repeated pattern: one of it is a valid short write, none of it with splat 0.
    const splat = firstPart(.{ .socket_handle = undefined, .data = &.{ long[0..100], "ab" }, .splat = 10_000 }, &slices);
    try std.testing.expectEqualStrings("ab", splat.data[1]);
    try std.testing.expectEqual(@as(usize, 1), splat.splat);
    const none = firstPart(.{ .socket_handle = undefined, .data = &.{ &long, "ab" }, .splat = 0 }, &slices);
    try std.testing.expectEqual(@as(usize, 1), none.data.len);
    // Small writes stay whole.
    const small = firstPart(.{ .socket_handle = undefined, .header = "head", .data = &.{ "a", "b" }, .splat = 3 }, &slices);
    try std.testing.expectEqual(@as(usize, 3), small.splat);
}

test "PZZ-10 each request on a reused connection is measured on its own" {
    const callback = @import("oauth_callback.zig");
    const Peer = struct {
        listen: callback.Loopback,
        failed: ?anyerror = null,

        fn serve(self: *@This()) void {
            self.answer() catch |err| {
                self.failed = err;
            };
        }
        fn answer(self: *@This()) !void {
            if (!try self.listen.waitReadable(5_000)) return error.NoRequest;
            var peer = try self.listen.accept();
            defer peer.close();
            for (0..2) |_| {
                var buf: [64]u8 = undefined;
                var got: usize = 0;
                while (got < 5) got += try peer.read(buf[got..], 5_000);
                // The wait before the read sees the bytes acknowledged.
                try iog.sleepNs(200 * std.time.ns_per_ms);
                try peer.writeAll("reply");
            }
        }
    };
    var peer: Peer = .{ .listen = try callback.Loopback.init(0) };
    defer peer.listen.deinit();
    const thread = try std.Thread.spawn(.{}, Peer.serve, .{&peer});
    defer thread.join();

    var d: timing.Deadline = .{};
    try d.begin(null, 5_000, null, null, null);
    defer d.end();
    timing.reader = &d;
    defer timing.reader = null;
    const io = boundedIo(iog.get());
    const address = std.Io.net.IpAddress{ .ip4 = try std.Io.net.Ip4Address.parse("127.0.0.1", peer.listen.port()) };
    const stream = try address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    for (0..2) |_| {
        var writer = stream.writer(io, &.{});
        try writer.interface.writeAll("query");
        try std.testing.expect(upload != null);
        try std.testing.expect(upload.?.left <= 5);
        var buf: [5]u8 = undefined;
        var reader = stream.reader(io, &.{});
        try reader.interface.readSliceAll(&buf);
        try std.testing.expectEqualStrings("reply", &buf);
        try std.testing.expect(upload == null);
    }
    if (peer.failed) |err| return err;
}

test "PZZ-10 a handle that cannot tell what was sent is an error with a way out" {
    const hc = @import("http_client.zig");
    if (builtin.os.tag != .windows) {
        var fds: [2]std.posix.fd_t = undefined;
        try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
        defer for (fds) |fd| {
            _ = std.c.close(fd);
        };
        try std.testing.expectError(error.SendProgressUnknown, unacknowledged(.{ .handle = fds[0] }));
    }
    blind = true;
    defer blind = false;
    try std.testing.expectError(error.SendProgressUnknown, @as(hc.SocketCause!void, hc.readCause(null)));
    try std.testing.expectError(error.SendProgressUnknown, @as(hc.SocketCause!void, hc.writeCause(null)));
    const text = @import("pi_http_error.zig").transportText(error.SendProgressUnknown, .request) orelse return error.NoText;
    try std.testing.expect(std.mem.indexOf(u8, text, "httpIdleTimeoutMs") != null);
}
