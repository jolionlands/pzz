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
    const reader = if (op == .net_read) @import("deadline.zig").reader else null;
    if (reader) |d| try d.enterRead();
    defer if (reader) |d| d.leaveRead();
    if (read_progress) |stamp| {
        if (op == .net_read) {
            const result = try operateWithInterrupt(userdata, op);
            if (result.net_read) |read| {
                if (read.data_len != 0) noteProgress(stamp, awakeMs(), read_idle_ms);
            } else |_| {} // The caller receives the original read error.
            return result;
        }
    }
    return operateWithInterrupt(userdata, op);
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

fn operateWithInterrupt(userdata: ?*anyopaque, op: std.Io.Operation) std.Io.Cancelable!std.Io.Operation.Result {
    const slot = providers.start_interrupt.slot orelse return providerOperation(userdata, op);
    const handle = switch (op) {
        .net_read => |read| read.socket_handle,
        .net_write => |write| write.socket_handle,
        else => return real_operate(userdata, op),
    };
    var wake = SocketInterrupt{ .handle = handle };
    slot.set(&wake.aborter);
    defer slot.set(null);
    if (providers.start_interrupt.cancel) |poll| if (poll.isCanceled()) return error.Canceled;
    return providerOperation(userdata, op);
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

    extern "ws2_32" fn WSAStartup(version_requested: c_short, lpWSAData: *anyopaque) callconv(.winapi) c_int;
    extern "ws2_32" fn WSAGetLastError() callconv(.winapi) c_int;
    extern "ws2_32" fn socket(af: c_int, kind: c_int, protocol: c_int) callconv(.winapi) usize;
    extern "ws2_32" fn connect(s: usize, name: *const std.c.sockaddr, namelen: c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn closesocket(s: usize) callconv(.winapi) c_int;
    extern "ws2_32" fn ioctlsocket(s: usize, cmd: c_long, argp: *c_ulong) callconv(.winapi) c_int;
    extern "ws2_32" fn getsockopt(s: usize, level: c_int, optname: c_int, optval: *anyopaque, optlen: *c_int) callconv(.winapi) c_int;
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
    const timing = @import("deadline.zig");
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
