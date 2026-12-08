//! Local HTTP server for OAuth redirect callback.
const std = @import("std");
const posix = std.posix;
const iog = @import("iog");
const builtin = @import("builtin");
const win_poll = @import("../win_poll.zig");

// ── Windows: raw WinSock sockets ─────────────────────────────────────────
//
// std.Io.net creates AFD handles on windows, not WinSock SOCKETs. WSAPoll
// cannot poll an AFD handle (it fails with WSAENOTSOCK, which
// win_poll.mapWsaError maps to error.BadFd) and ws2.recv / ws2.send reject
// it as well, so a listener built on std.Io.net could neither wait for a
// connection nor talk to one on windows.
//
// The listener therefore runs on raw WinSock sockets: the listening socket,
// the accepted socket, recv/send and SO_RCVTIMEO all work on a real
// SOCKET. 0.17 std.os.windows.ws2_32 declares the socket types but no
// longer the functions, so the ones we need are declared here, the same way
// wake_pair.zig does.
const ws2 = struct {
    /// socket()/accept() failure value (INVALID_SOCKET).
    pub const INVALID_SOCKET: usize = @bitCast(@as(isize, -1));
    /// recv()/send() failure value (SOCKET_ERROR).
    pub const SOCKET_ERROR: c_int = -1;

    pub extern "ws2_32" fn WSAStartup(version_requested: c_short, lpWSAData: *anyopaque) c_int;
    pub extern "ws2_32" fn WSAGetLastError() c_int;
    pub extern "ws2_32" fn socket(af: c_int, kind: c_int, protocol: c_int) usize;
    pub extern "ws2_32" fn bind(s: usize, name: *const std.c.sockaddr, namelen: c_int) c_int;
    pub extern "ws2_32" fn listen(s: usize, backlog: c_int) c_int;
    pub extern "ws2_32" fn accept(s: usize, name: ?*std.c.sockaddr, namelen: ?*c_int) usize;
    pub extern "ws2_32" fn connect(s: usize, name: *const std.c.sockaddr, namelen: c_int) c_int;
    pub extern "ws2_32" fn getsockname(s: usize, name: *std.c.sockaddr, namelen: *c_int) c_int;
    pub extern "ws2_32" fn getpeername(s: usize, name: *std.c.sockaddr, namelen: *c_int) c_int;
    pub extern "ws2_32" fn setsockopt(s: usize, level: c_int, optname: c_int, optval: [*]const u8, optlen: c_int) c_int;
    pub extern "ws2_32" fn closesocket(s: usize) c_int;
    pub extern "ws2_32" fn recv(s: usize, buf: [*]u8, len: c_int, flags: c_int) c_int;
    pub extern "ws2_32" fn send(s: usize, buf: [*]const u8, len: c_int, flags: c_int) c_int;
};

/// Winsock error codes (winsock2.h) the socket helpers tell apart.
const WSA = struct {
    pub const EWOULDBLOCK: i32 = 10035;
    pub const ENOTSOCK: i32 = 10038;
    pub const ECONNABORTED: i32 = 10053;
    pub const ECONNRESET: i32 = 10054;
    pub const ETIMEDOUT: i32 = 10060;
};

/// Winsock socket option level and names (winsock2.h).
const SOL_SOCKET: c_int = 0xFFFF;
const SO_REUSEADDR: c_int = 0x0004;
const SO_RCVTIMEO: c_int = 0x1006;

/// 127.0.0.1 as the network-order word a sockaddr.in holds.
const loopback_addr: u32 = @bitCast([4]u8{ 127, 0, 0, 1 });

fn sockFd(s: std.Io.net.Socket) i32 {
    if (builtin.os.tag == .windows) return @intCast(@as(usize, @intFromPtr(s.handle)));
    return @intCast(s.handle);
}

fn pollPosix(fds: []win_poll.PollFd, timeout: i32) !usize {
    var pfd = [_]posix.pollfd{.{ .fd = fds[0].fd, .events = posix.POLL.IN, .revents = 0 }};
    return posix.poll(&pfd, timeout);
}

pub const Opts = struct {
    bind_ip: []const u8 = "127.0.0.1",
    redirect_host: []const u8 = "127.0.0.1",
    path: []const u8 = "/callback",
    /// The port to listen on. Zero lets the OS pick one, which is what a
    /// provider login does; an MCP server whose OAuth registration names a
    /// callback port needs that exact port, so the MCP flow passes it.
    port: u16 = 0,
    success_redirect_url: ?[]const u8 = null,
    /// Per-connection read deadline in milliseconds.
    read_deadline_ms: u32 = 5_000,
};

pub const CodeState = struct {
    code: []u8,
    state: []u8,

    pub fn deinit(self: *CodeState, alloc: std.mem.Allocator) void {
        alloc.free(self.code);
        alloc.free(self.state);
        self.* = undefined;
    }
};

/// The listening socket. Windows runs on a raw WinSock socket (an
/// std.Io.net server cannot be polled there); POSIX keeps the std.Io.net
/// server it has always used, unchanged.
const Listen = switch (builtin.os.tag) {
    .windows => WinListen,
    else => PosixListen,
};

/// How the callback server reads a connection read failure.
const ReadFailure = enum {
    /// The read budget ran out: the deadline passed without data.
    timeout,
    /// A genuine failure: a read error, a connection reset, a bad request.
    other,
};

/// Classify a connection read failure. Only a timeout is retryable. The
/// recv path reports a spent budget as error.WouldBlock (WSA.ETIMEDOUT and
/// WSA.EWOULDBLOCK); the poll level (win_poll.mapWsaError) reports a
/// WSAPoll-level WSAETIMEDOUT as error.TimedOut. Both mean the same thing
/// here - the deadline passed without data - so both are a read timeout.
/// Every other failure keeps its own meaning, so the server fails closed on
/// a genuine read error or a reset.
fn classifyReadFailure(err: anyerror) ReadFailure {
    return switch (err) {
        error.WouldBlock, error.TimedOut => .timeout,
        else => .other,
    };
}

/// The failures the callback server retries: a bad request, a wrong path, a
/// missing parameter, a non-loopback peer, or a read timeout (a spent read
/// budget). Every other failure aborts the wait, so the server fails
/// closed on a genuine failure.
fn isRetryable(err: anyerror) bool {
    return switch (err) {
        error.InvalidOAuthCallbackRequest,
        error.NonLoopbackPeer,
        error.OAuthReadTimeout,
        => true,
        else => false,
    };
}

pub const Listener = struct {
    alloc: std.mem.Allocator,
    listen: Listen,
    redirect_uri: []u8,
    path: []u8,
    success_redirect_url: ?[]u8,
    read_deadline_ms: u32,

    pub fn init(alloc: std.mem.Allocator, opts: Opts) !Listener {
        var listen = try Listen.init(opts.bind_ip, opts.port);
        errdefer listen.deinit();

        const redirect_uri = try std.fmt.allocPrint(alloc, "http://{s}:{d}{s}", .{
            opts.redirect_host,
            listen.port(),
            opts.path,
        });
        errdefer alloc.free(redirect_uri);

        const path = try alloc.dupe(u8, opts.path);
        errdefer alloc.free(path);
        const success_redirect_url = if (opts.success_redirect_url) |url|
            try alloc.dupe(u8, url)
        else
            null;
        errdefer if (success_redirect_url) |url| alloc.free(url);

        return .{
            .alloc = alloc,
            .listen = listen,
            .redirect_uri = redirect_uri,
            .path = path,
            .success_redirect_url = success_redirect_url,
            .read_deadline_ms = opts.read_deadline_ms,
        };
    }

    pub fn deinit(self: *Listener) void {
        self.listen.deinit();
        self.alloc.free(self.redirect_uri);
        self.alloc.free(self.path);
        if (self.success_redirect_url) |url| self.alloc.free(url);
        self.* = undefined;
    }

    pub fn port(self: *const Listener) u16 {
        return self.listen.port();
    }

    pub fn waitForCodeState(
        self: *Listener,
        alloc: std.mem.Allocator,
        timeout_ms: i32,
    ) !CodeState {
        const start_ms = iog.unixMilli();
        const deadline_ms: i64 = if (timeout_ms > 0) start_ms + @as(i64, timeout_ms) else 0;

        while (true) {
            // Compute remaining poll timeout from overall deadline.
            const remaining_ms: i32 = if (timeout_ms <= 0)
                timeout_ms // 0 = immediate, negative = infinite
            else blk: {
                // The deadline is an absolute timestamp, so the time left is
                // the deadline minus now. Subtracting the elapsed time
                // instead left the whole epoch in the budget, and the poll
                // then waited maxInt(i32) ms instead of the timeout.
                const now_ms = iog.unixMilli();
                if (now_ms >= deadline_ms) return error.OAuthCallbackTimeout;
                const left_ms = deadline_ms - now_ms;
                break :blk if (left_ms > std.math.maxInt(i32))
                    std.math.maxInt(i32)
                else
                    @intCast(left_ms);
            };

            // Wait for a pending connection. Zero means the wait timed out.
            const ready = try self.listen.waitReadable(remaining_ms);
            if (ready == 0) return error.OAuthCallbackTimeout;

            if (self.tryAcceptOne(alloc, if (timeout_ms > 0) deadline_ms else null)) |out| {
                return out;
            } else |err| {
                // Retryable: bad request, wrong path, missing params, non-loopback,
                // stalled client. Loop back and wait for next connection.
                if (isRetryable(err)) continue;
                return err;
            }
        }
    }

    /// Accept a single connection and try to extract code+state from it.
    fn tryAcceptOne(self: *Listener, alloc: std.mem.Allocator, overall_deadline_ms: ?i64) !CodeState {
        var conn = try self.listen.acceptOne();
        defer conn.close();

        // Reject non-loopback peers.
        if (!isLoopback(conn.peer)) return error.NonLoopbackPeer;

        var req_buf: [8192]u8 = undefined;
        var req_len: usize = 0;
        // One deadline for the whole request: a trickling client cannot extend it read by read.
        const read_deadline_ms = iog.unixMilli() + @as(i64, self.read_deadline_ms);
        const conn_deadline_ms = if (overall_deadline_ms) |end|
            @min(read_deadline_ms, end)
        else
            read_deadline_ms;
        while (req_len < req_buf.len) {
            const left_ms = conn_deadline_ms - iog.unixMilli();
            if (left_ms <= 0) return error.OAuthReadTimeout;
            // Bound both the readiness wait and the blocking recv backup by
            // the remaining total budget, including time spent on earlier clients.
            try conn.setRecvTimeout(@intCast(left_ms));
            const n = conn.read(req_buf[req_len..], left_ms) catch |err| {
                // A spent read budget is a read timeout. Every other failure
                // keeps its own meaning: a genuine read error, a reset or a
                // bad request is never retried.
                if (classifyReadFailure(err) == .timeout) return error.OAuthReadTimeout;
                return err;
            };
            if (n == 0) break;
            req_len += n;
            if (std.mem.indexOf(u8, req_buf[0..req_len], "\r\n\r\n") != null) break;
        }
        if (req_len == 0) {
            try writeHtml(&conn, "400 Bad Request", callback_error_body);
            return error.InvalidOAuthCallbackRequest;
        }

        const query = parseQueryFromHttpRequest(req_buf[0..req_len], self.path) catch {
            try writeHtml(&conn, "400 Bad Request", callback_error_body);
            return error.InvalidOAuthCallbackRequest;
        };
        var out = parseCodeStateQuery(alloc, query) catch {
            try writeHtml(&conn, "400 Bad Request", callback_error_body);
            return error.InvalidOAuthCallbackRequest;
        };
        errdefer out.deinit(alloc);

        if (out.code.len == 0 or out.state.len == 0) {
            try writeHtml(&conn, "400 Bad Request", callback_error_body);
            return error.InvalidOAuthCallbackRequest;
        }

        if (self.success_redirect_url) |url| {
            try writeRedirect(&conn, url);
        } else {
            try writeHtml(&conn, "200 OK", callback_ok_body);
        }
        return out;
    }
};

/// The POSIX listener: the std.Io.net server, unchanged.
const PosixListen = struct {
    server: std.Io.net.Server,

    fn init(bind_ip: []const u8, listen_port: u16) !PosixListen {
        const addr = try iog.net.parseIp(bind_ip, listen_port);
        const server = try addr.listen(iog.get(), .{ .reuse_address = true });
        return .{ .server = server };
    }

    fn deinit(self: *PosixListen) void {
        self.server.deinit(iog.get());
    }

    fn port(self: *const PosixListen) u16 {
        return self.server.socket.address.getPort();
    }

    /// Wait for a pending connection. Zero means the wait timed out.
    fn waitReadable(self: *PosixListen, timeout_ms: i32) !usize {
        var fds = [_]win_poll.PollFd{.{ .fd = sockFd(self.server.socket), .events = 0x0001, .revents = 0 }};
        return pollPosix(&fds, timeout_ms);
    }

    fn acceptOne(self: *PosixListen) !Conn {
        const stream = try self.server.accept(iog.get());
        return .{
            .handle = stream.socket.handle,
            .peer = stream.socket.address,
            .stream = stream,
        };
    }
};

/// The windows listener: a raw WinSock socket bound to the loopback
/// address. WSAPoll, recv, send and SO_RCVTIMEO all work on it.
const WinListen = struct {
    /// The listening SOCKET, kept in an fd_t so win_poll can poll it (a
    /// SOCKET is pointer-sized, like the fd_t of a PollFd).
    sock: std.posix.fd_t,
    /// The ephemeral port the OS assigned.
    listen_port: u16,

    fn init(bind_ip: []const u8, listen_port: u16) !WinListen {
        ensureWinsock();
        const addr = try parseIpv4(bind_ip);
        const s = ws2.socket(std.posix.AF.INET, std.posix.SOCK.STREAM, std.posix.IPPROTO.TCP);
        if (s == ws2.INVALID_SOCKET) return error.ListenerSocketFailed;
        errdefer _ = ws2.closesocket(s);
        var one: c_int = 1;
        if (ws2.setsockopt(s, SOL_SOCKET, SO_REUSEADDR, @ptrCast(&one), @sizeOf(c_int)) == ws2.SOCKET_ERROR) {
            return error.ListenerSocketFailed;
        }
        var sa: std.c.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, listen_port), .addr = addr };
        if (ws2.bind(s, @ptrCast(&sa), @sizeOf(std.c.sockaddr.in)) == ws2.SOCKET_ERROR) {
            return error.ListenerBindFailed;
        }
        if (ws2.listen(s, 16) == ws2.SOCKET_ERROR) return error.ListenerListenFailed;
        var bound: std.c.sockaddr.in = undefined;
        var bound_len: c_int = @sizeOf(std.c.sockaddr.in);
        if (ws2.getsockname(s, @ptrCast(&bound), &bound_len) == ws2.SOCKET_ERROR) {
            return error.ListenerBindFailed;
        }
        return .{
            .sock = @ptrFromInt(s),
            .listen_port = std.mem.bigToNative(u16, bound.port),
        };
    }

    fn deinit(self: *WinListen) void {
        _ = ws2.closesocket(@intFromPtr(self.sock));
    }

    fn port(self: *const WinListen) u16 {
        return self.listen_port;
    }

    /// Wait for a pending connection. Zero means the wait timed out.
    fn waitReadable(self: *WinListen, timeout_ms: i32) !usize {
        while (true) {
            var fds = [_]win_poll.PollFd{.{ .fd = self.sock, .events = win_poll.POLL.IN, .revents = 0 }};
            const rc = win_poll.pollFds(&fds, timeout_ms) catch |err| switch (err) {
                error.Interrupted => continue,
                // A failed poll here is not a read timeout: this waits for a
                // connection, not for the bytes of one, so the failure is
                // propagated (win_poll: a failed poll is an error). The read
                // path is where a poll-level timeout becomes a read timeout.
                else => return err,
            };
            return rc;
        }
    }

    fn acceptOne(self: *WinListen) !Conn {
        const s = ws2.accept(@intFromPtr(self.sock), null, null);
        if (s == ws2.INVALID_SOCKET) return error.AcceptFailed;
        errdefer _ = ws2.closesocket(s);
        var peer: std.c.sockaddr.in = undefined;
        var peer_len: c_int = @sizeOf(std.c.sockaddr.in);
        if (ws2.getpeername(s, @ptrCast(&peer), &peer_len) == ws2.SOCKET_ERROR) {
            return error.AcceptFailed;
        }
        const peer_bytes: [4]u8 = @bitCast(peer.addr);
        return .{
            .handle = @ptrFromInt(s),
            .peer = iog.net.initIp4(peer_bytes, std.mem.bigToNative(u16, peer.port)),
            .stream = null,
        };
    }
};

/// One accepted connection. On windows this is a raw WinSock SOCKET; on
/// POSIX it is the fd of the std.Io.net stream the server accepted.
const Conn = struct {
    /// The accepted descriptor: a WinSock SOCKET on windows, an fd on POSIX.
    handle: std.posix.fd_t,
    /// The peer address, checked against the loopback rule.
    peer: iog.net.Address,
    /// POSIX: the accepted stream, closed through the io.
    stream: ?std.Io.net.Stream,

    fn close(self: *Conn) void {
        if (builtin.os.tag == .windows) {
            _ = ws2.closesocket(@intFromPtr(self.handle));
            return;
        }
        if (self.stream) |s| s.socket.close(iog.get());
    }

    fn setRecvTimeout(self: *Conn, ms: u32) !void {
        if (builtin.os.tag == .windows) return winSetRecvTimeout(self.handle, ms);
        return setRecvTimeoutPosix(self.handle, ms);
    }

    /// One read on the connection, bounded by timeout_ms. On windows the
    /// connection is a raw WinSock socket, so the read goes through
    /// ws2.recv and the deadline is enforced; on POSIX it is a plain fd.
    fn read(self: *Conn, buf: []u8, timeout_ms: i64) !usize {
        if (builtin.os.tag == .windows) return winRecv(self.handle, buf, timeout_ms);
        return sockRead(self.handle, buf, timeout_ms);
    }

    fn write(self: *Conn, bytes: []const u8) !usize {
        if (builtin.os.tag == .windows) return winSend(self.handle, bytes);
        return sockWrite(self.handle, bytes);
    }
};

/// A TCP server bound to 127.0.0.1 only, for the local HTTP surfaces that are
/// not the OAuth redirect (the `pi-web-access` curator, row P23). It is the same
/// listener the redirect uses, so Windows gets the raw WinSock one; the HTTP on
/// top is the caller's. A connection from an address that is not loopback is
/// the caller's to refuse (`Peer.isLoopbackPeer`).
pub const Loopback = struct {
    listen: Listen,

    /// Binds 127.0.0.1 on `listen_port` (0: the OS picks one).
    pub fn init(listen_port: u16) !Loopback {
        return .{ .listen = try Listen.init("127.0.0.1", listen_port) };
    }

    pub fn deinit(self: *Loopback) void {
        self.listen.deinit();
    }

    pub fn port(self: *const Loopback) u16 {
        return self.listen.port();
    }

    /// True when a connection is waiting, false when `timeout_ms` passed.
    pub fn waitReadable(self: *Loopback, timeout_ms: i32) !bool {
        return (try self.listen.waitReadable(timeout_ms)) != 0;
    }

    /// The next connection; call it after `waitReadable` said one is waiting.
    pub fn accept(self: *Loopback) !Peer {
        return .{ .conn = try self.listen.acceptOne() };
    }
};

/// One accepted connection of a `Loopback`.
pub const Peer = struct {
    conn: Conn,

    pub fn close(self: *Peer) void {
        self.conn.close();
    }

    /// True for IPv4 127.0.0.0/8 and IPv6 ::1.
    pub fn isLoopbackPeer(self: *const Peer) bool {
        return isLoopback(self.conn.peer);
    }

    /// One read, waiting up to `timeout_ms` for data: `error.WouldBlock` when
    /// none came, 0 at the end of the stream.
    pub fn read(self: *Peer, buf: []u8, timeout_ms: i64) !usize {
        return self.conn.read(buf, timeout_ms);
    }

    /// Every byte of `bytes`, or an error: a peer that went away is
    /// `error.ConnectionReset` or `error.WriteFailed`.
    pub fn writeAll(self: *Peer, bytes: []const u8) !void {
        if (builtin.os.tag == .windows) {
            _ = try self.conn.write(bytes);
            return;
        }
        var sent: usize = 0;
        while (sent < bytes.len) {
            const rc = std.c.write(self.conn.handle, bytes[sent..].ptr, bytes.len - sent);
            switch (posix.errno(rc)) {
                .SUCCESS => {
                    if (rc == 0) return error.WriteFailed;
                    sent += @intCast(rc);
                },
                .INTR => continue,
                // A full send buffer: wait for room, bounded.
                .AGAIN => {
                    var fds = [_]win_poll.PollFd{.{ .fd = self.conn.handle, .events = win_poll.POLL.OUT, .revents = 0 }};
                    if ((try win_poll.pollFds(&fds, 10_000)) == 0) return error.WouldBlock;
                },
                .PIPE, .CONNRESET => return error.ConnectionReset,
                else => return error.WriteFailed,
            }
        }
    }
};

pub fn parseCodeStateQuery(alloc: std.mem.Allocator, query: []const u8) !CodeState {
    var code: ?[]u8 = null;
    errdefer if (code) |v| alloc.free(v);
    var state: ?[]u8 = null;
    errdefer if (state) |v| alloc.free(v);

    var it = std.mem.splitScalar(u8, query, '&');
    while (it.next()) |pair| {
        if (pair.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        const name = pair[0..eq];
        const value = pair[eq + 1 ..];

        if (std.mem.eql(u8, name, "code") and code == null) {
            code = try decodeQueryValue(alloc, value);
            continue;
        }
        if (std.mem.eql(u8, name, "state") and state == null) {
            state = try decodeQueryValue(alloc, value);
            continue;
        }
    }

    return .{
        .code = code orelse return error.InvalidOAuthInput,
        .state = state orelse return error.InvalidOAuthInput,
    };
}

fn parseQueryFromHttpRequest(request: []const u8, expected_path: []const u8) ![]const u8 {
    const line_end = std.mem.indexOf(u8, request, "\r\n") orelse return error.InvalidOAuthCallbackRequest;
    const line = request[0..line_end];
    if (!std.mem.startsWith(u8, line, "GET ")) return error.InvalidOAuthCallbackRequest;

    const rest = line["GET ".len..];
    const sp = std.mem.indexOfScalar(u8, rest, ' ') orelse return error.InvalidOAuthCallbackRequest;
    const target = rest[0..sp];

    const q = std.mem.indexOfScalar(u8, target, '?') orelse return error.InvalidOAuthCallbackRequest;
    if (q != expected_path.len) return error.InvalidOAuthCallbackRequest;
    if (!std.mem.eql(u8, target[0..q], expected_path)) return error.InvalidOAuthCallbackRequest;
    return target[q + 1 ..];
}

const decodeQueryValue = @import("../url.zig").decodeQueryValue;

/// True if the peer address is IPv4 127.0.0.0/8 or IPv6 ::1.
fn isLoopback(addr: iog.net.Address) bool {
    return switch (addr) {
        .ip4 => |a| a.bytes[0] == 127,
        // The first 15 bytes must be zero and the last one 1 (::1). The
        // comparison needs a 15 byte pattern: with a 16 byte one it never
        // matched and ::1 was rejected as a non-loopback peer.
        .ip6 => |a| std.mem.eql(u8, a.bytes[0..15], &([_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 })) and a.bytes[15] == 1,
    };
}

/// One read on an accepted connection, after waiting up to timeout_ms for
/// data. The caller passes the time left before the connection deadline, so
/// the whole request is bounded. A spent budget counts as a read timeout.
/// Public so the local mock HTTP server in openai_compat.zig can reuse it.
pub fn sockRead(fd: std.posix.fd_t, buf: []u8, timeout_ms: i64) !usize {
    if (timeout_ms <= 0) return error.WouldBlock;
    if (builtin.os.tag == .windows) {
        // An std.Io.net handle: on windows that is an AFD handle, which
        // ws2.recv rejects with WSAENOTSOCK, so read through the same
        // stdlib socket path that created the handle. The stdlib has no
        // per-socket receive timeout for an AFD handle, so the deadline
        // cannot be enforced here: the callers bound the wait. The oauth
        // listener does not use this path: it runs on raw WinSock sockets
        // (see winRecv).
        return sockReadStdIo(fd, buf);
    }
    var fds = [_]win_poll.PollFd{.{ .fd = fd, .events = win_poll.POLL.IN, .revents = 0 }};
    const wait_ms: i32 = @intCast(@min(timeout_ms, std.math.maxInt(i32)));
    if ((try win_poll.pollFds(&fds, wait_ms)) == 0) return error.WouldBlock;
    return std.posix.read(fd, buf);
}

/// Read through the stdlib socket path. On windows that path hands out
/// AFD handles, which have no per-socket receive timeout, so the deadline
/// cannot be enforced here: the callers bound the wait themselves.
fn sockReadStdIo(fd: std.posix.fd_t, buf: []u8) !usize {
    const stream = std.Io.net.Stream{ .socket = .{ .handle = fd, .address = .{ .ip4 = .unspecified(0) } } };
    var data = [_][]u8{buf};
    const read = try stream.readWithControl(iog.get(), &data, &.{});
    return read.data_len;
}

/// One read on a raw WinSock socket, bounded by timeout_ms.
fn winRecv(sock: std.posix.fd_t, buf: []u8, timeout_ms: i64) !usize {
    if (timeout_ms <= 0) return error.WouldBlock;
    const wait_ms: i32 = @intCast(@min(timeout_ms, std.math.maxInt(i32)));
    while (true) {
        var fds = [_]win_poll.PollFd{.{ .fd = sock, .events = win_poll.POLL.IN, .revents = 0 }};
        const ready = win_poll.pollFds(&fds, wait_ms) catch |err| switch (err) {
            error.Interrupted => continue,
            else => return err,
        };
        if (ready == 0) return error.WouldBlock;
        break;
    }
    const n = ws2.recv(@intFromPtr(sock), buf.ptr, @intCast(buf.len), 0);
    if (n == ws2.SOCKET_ERROR) {
        return switch (ws2.WSAGetLastError()) {
            WSA.EWOULDBLOCK, WSA.ETIMEDOUT => error.WouldBlock,
            WSA.ECONNRESET, WSA.ECONNABORTED => error.ConnectionReset,
            else => error.ReadFailed,
        };
    }
    return @intCast(n);
}

pub fn sockWrite(fd: std.posix.fd_t, bytes: []const u8) !usize {
    if (builtin.os.tag == .windows) {
        // An std.Io.net handle: an AFD handle, which ws2.send rejects with
        // WSAENOTSOCK, so write through the same stdlib socket path that
        // created the handle. The oauth listener does not use this path: it
        // runs on raw WinSock sockets (see winSend).
        const stream = std.Io.net.Stream{ .socket = .{ .handle = fd, .address = .{ .ip4 = .unspecified(0) } } };
        var buf: [4096]u8 = undefined;
        var w = stream.writer(iog.get(), &buf);
        try w.interface.writeAll(bytes);
        try w.interface.flush();
        return bytes.len;
    }
    var n2: usize = 0;
    const rc = std.c.write(fd, bytes.ptr, bytes.len);
    if (rc < 0) return error.WriteFailed;
    n2 = @intCast(rc);
    return n2;
}

/// Send on a raw WinSock socket.
fn winSend(sock: std.posix.fd_t, bytes: []const u8) !usize {
    var sent: usize = 0;
    while (sent < bytes.len) {
        const n = ws2.send(@intFromPtr(sock), bytes[sent..].ptr, @intCast(bytes.len - sent), 0);
        if (n == ws2.SOCKET_ERROR) {
            if (sent == 0) {
                return switch (ws2.WSAGetLastError()) {
                    WSA.ECONNRESET, WSA.ECONNABORTED => error.ConnectionReset,
                    else => error.WriteFailed,
                };
            }
            return error.WriteFailed;
        }
        if (n == 0) return error.WriteFailed;
        sent += @intCast(n);
    }
    return sent;
}

/// Set the per-socket receive timeout. On windows SO_RCVTIMEO takes a
/// DWORD of milliseconds, not a timeval.
fn winSetRecvTimeout(sock: std.posix.fd_t, ms: u32) !void {
    var opt: u32 = ms;
    if (ws2.setsockopt(@intFromPtr(sock), SOL_SOCKET, SO_RCVTIMEO, std.mem.asBytes(&opt)[0..4], 4) == ws2.SOCKET_ERROR) {
        return error.SetRecvTimeoutFailed;
    }
}

fn setRecvTimeoutPosix(fd: std.posix.fd_t, ms: u32) !void {
    const tv = std.posix.timeval{
        .sec = @intCast(ms / 1000),
        .usec = @intCast(@as(u32, ms % 1000) * 1000),
    };
    try std.posix.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&tv));
}

fn writeHtml(conn: *Conn, status: []const u8, body: []const u8) !void {
    var header: [256]u8 = undefined;
    const hdr = try std.fmt.bufPrint(
        &header,
        "HTTP/1.1 {s}\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
        .{ status, body.len },
    );
    _ = conn.write(hdr) catch {}; // cleanup: propagation impossible
    _ = conn.write(body) catch {}; // cleanup: propagation impossible
}

fn writeRedirect(conn: *Conn, location: []const u8) !void {
    const body = "<!doctype html><html><body><h1>Redirecting…</h1></body></html>";
    var header: [512]u8 = undefined;
    const hdr = try std.fmt.bufPrint(
        &header,
        "HTTP/1.1 302 Found\r\nLocation: {s}\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
        .{ location, body.len },
    );
    _ = conn.write(hdr) catch {}; // cleanup: propagation impossible
    _ = conn.write(body) catch {}; // cleanup: propagation impossible
}

const callback_ok_body =
    "<!doctype html><html><body><h1>Login complete</h1><p>You can return to pz.</p></body></html>";
const callback_error_body =
    "<!doctype html><html><body><h1>Login failed</h1><p>Missing or invalid OAuth callback parameters.</p></body></html>";

/// WSAStartup is reference counted and idempotent. The stdlib calls it too,
/// but the listener may be the first socket in the process.
fn ensureWinsock() void {
    // WSADATA is 408 bytes on x64 (400 on x86) and holds pointers: align 8, with slack.
    var wsa_data: [512]u8 align(8) = @splat(0);
    _ = ws2.WSAStartup(0x0202, @ptrCast(&wsa_data));
}

/// Parse a dotted-quad IPv4 address into the network-order word a
/// sockaddr.in holds (the address bytes as they sit in memory).
fn parseIpv4(text: []const u8) !u32 {
    var bytes: [4]u8 = undefined;
    var it = std.mem.splitScalar(u8, text, '.');
    for (&bytes) |*b| {
        const part = it.next() orelse return error.InvalidBindAddress;
        b.* = std.fmt.parseInt(u8, part, 10) catch return error.InvalidBindAddress;
    }
    if (it.next() != null) return error.InvalidBindAddress;
    return @bitCast(bytes);
}

/// A test client socket. The listener answers on a real socket, so the
/// client uses one too, and the read is bounded: a server that never
/// answers must fail the test, not hang the suite.
const TestClient = struct {
    /// The connection: a WinSock SOCKET on windows, an fd on POSIX.
    fd: std.posix.fd_t,
    /// POSIX: the io stream, closed through the io.
    stream: ?std.Io.net.Stream,

    fn connect(port: u16) !TestClient {
        if (builtin.os.tag == .windows) {
            ensureWinsock();
            const s = ws2.socket(std.posix.AF.INET, std.posix.SOCK.STREAM, std.posix.IPPROTO.TCP);
            if (s == ws2.INVALID_SOCKET) return error.ConnectFailed;
            errdefer _ = ws2.closesocket(s);
            var sa: std.c.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, port), .addr = loopback_addr };
            if (ws2.connect(s, @ptrCast(&sa), @sizeOf(std.c.sockaddr.in)) == ws2.SOCKET_ERROR) {
                return error.ConnectFailed;
            }
            return .{ .fd = @ptrFromInt(s), .stream = null };
        }
        const addr = try iog.net.parseIp("127.0.0.1", port);
        const stream = try iog.net.tcpConnectToAddress(addr);
        return .{ .fd = stream.socket.handle, .stream = stream };
    }

    fn close(self: *TestClient) void {
        // The socket is owned by the io stream on POSIX and by the raw
        // WinSock SOCKET on windows. closesocket takes the SOCKET, and
        // std.posix.fd_t is a pointer-sized handle on windows but an i32 on
        // POSIX, so the @intFromPtr cast only typechecks on windows: the
        // two platforms need their own close call.
        if (builtin.os.tag == .windows) {
            if (self.stream) |s| {
                s.close(iog.get());
                return;
            }
            _ = ws2.closesocket(@intFromPtr(self.fd));
            return;
        }
        if (self.stream) |s| s.close(iog.get());
    }

    fn write(self: *TestClient, bytes: []const u8) !void {
        if (builtin.os.tag == .windows) {
            // Windows: the client talks to the listener over a raw WinSock
            // socket, so the write goes through ws2.send.
            _ = try winSend(self.fd, bytes);
            return;
        }
        if (self.stream) |s| {
            var wbuf: [256]u8 = undefined;
            var w = s.writer(iog.get(), &wbuf);
            try w.interface.writeAll(bytes);
            try w.interface.flush();
            return;
        }
        _ = try sockWrite(self.fd, bytes);
    }

    fn read(self: *TestClient, buf: []u8, timeout_ms: i64) !usize {
        // Windows: the client talks to the listener over a raw WinSock
        // socket, so the read is a bounded ws2.recv.
        if (builtin.os.tag == .windows) return winRecv(self.fd, buf, timeout_ms);
        return sockRead(self.fd, buf, timeout_ms);
    }
};

/// Send a callback request and drain the answer. The read is bounded, so a
/// server that never answers fails the test instead of hanging the suite.
fn sendTestCallback(port: u16, req: []const u8) void {
    iog.sleepNs(20 * std.time.ns_per_ms) catch return; // cancelled: nothing to send
    var client = TestClient.connect(port) catch return;
    defer client.close();
    client.write(req) catch return;
    var sink: [256]u8 = undefined;
    _ = client.read(&sink, 2_000) catch return; // drain; nothing follows
}

fn sendTestCallbackReadAlloc(alloc: std.mem.Allocator, port: u16, req: []const u8) ![]u8 {
    var client = try TestClient.connect(port);
    defer client.close();
    try client.write(req);
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    const deadline_ms = iog.unixMilli() + 2_000;
    while (true) {
        const left_ms = deadline_ms - iog.unixMilli();
        if (left_ms <= 0) break;
        var buf: [1024]u8 = undefined;
        const n = client.read(&buf, left_ms) catch |err| switch (err) {
            // No more data within the budget: stop reading.
            error.WouldBlock => 0,
            else => return err,
        };
        if (n == 0) break;
        try out.appendSlice(alloc, buf[0..n]);
    }
    return try out.toOwnedSlice(alloc);
}

test "parseCodeStateQuery decodes URL-encoded params" {
    var got = try parseCodeStateQuery(std.testing.allocator, "code=abc123&state=state%20456");
    defer got.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("abc123", got.code);
    try std.testing.expectEqualStrings("state 456", got.state);
}

test "parseCodeStateQuery rejects missing state" {
    try std.testing.expectError(error.InvalidOAuthInput, parseCodeStateQuery(std.testing.allocator, "code=abc123"));
}

test "listener captures callback code and state" {
    var listener = try Listener.init(std.testing.allocator, .{});
    defer listener.deinit();

    const req = "GET /callback?code=abc&state=def HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n";
    const t = try std.Thread.spawn(.{}, sendTestCallback, .{ listener.port(), req });
    defer t.join();

    var got = try listener.waitForCodeState(std.testing.allocator, 3000);
    defer got.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("abc", got.code);
    try std.testing.expectEqualStrings("def", got.state);
}

test "oauth listener captures a callback on a real socket (windows regression)" {
    // Regression: on windows the listener was built on an std.Io.net
    // handle, which WSAPoll cannot poll (WSAENOTSOCK -> error.BadFd), so
    // waitForCodeState failed with error.BadFd instead of waiting for the
    // browser callback. The listener now runs on a raw WinSock socket, so
    // the callback is captured on every platform.
    var listener = try Listener.init(std.testing.allocator, .{});
    defer listener.deinit();

    const t = try std.Thread.spawn(.{}, struct {
        fn run(p: u16) void {
            var client = TestClient.connect(p) catch return;
            defer client.close();
            client.write("GET /callback?code=regression&state=regression-state HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n") catch return;
            var sink: [256]u8 = undefined;
            _ = client.read(&sink, 2_000) catch return;
        }
    }.run, .{listener.port()});
    defer t.join();

    var got = try listener.waitForCodeState(std.testing.allocator, 3000);
    defer got.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("regression", got.code);
    try std.testing.expectEqualStrings("regression-state", got.state);
}

test "oauth listener read deadline: a silent client does not wedge the listener (windows regression)" {
    // The listener must give up on a client that connects and never
    // speaks. Without the read deadline it would sit in the read forever
    // and never serve the next callback.
    var listener = try Listener.init(std.testing.allocator, .{ .read_deadline_ms = 50 });
    defer listener.deinit();

    // A client that connects and says nothing.
    const silent = try std.Thread.spawn(.{}, struct {
        fn run(p: u16) void {
            var client = TestClient.connect(p) catch return;
            defer client.close();
            iog.sleepNs(300 * std.time.ns_per_ms) catch return; // hold it open
        }
    }.run, .{listener.port()});
    defer silent.join();

    // A valid callback that arrives while the silent client is still
    // connected must still be served.
    const good = try std.Thread.spawn(.{}, struct {
        fn run(p: u16) void {
            iog.sleepNs(120 * std.time.ns_per_ms) catch return;
            var client = TestClient.connect(p) catch return;
            defer client.close();
            client.write("GET /callback?code=after-silence&state=still-alive HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n") catch return;
            var sink: [256]u8 = undefined;
            _ = client.read(&sink, 2_000) catch return;
        }
    }.run, .{listener.port()});
    defer good.join();

    var got = try listener.waitForCodeState(std.testing.allocator, 5000);
    defer got.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("after-silence", got.code);
    try std.testing.expectEqualStrings("still-alive", got.state);
}

test "w01 callback overall timeout bounds a real stalled Winsock client read" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var listener = try Listener.init(std.testing.allocator, .{ .read_deadline_ms = 2000 });
    defer listener.deinit();
    // Queue a real connection before waiting, so the listener must enter recv.
    var stalled = try TestClient.connect(listener.port());
    defer stalled.close();

    const started = iog.unixMilli();
    try std.testing.expectError(error.OAuthCallbackTimeout, listener.waitForCodeState(std.testing.allocator, 75));
    const elapsed = iog.unixMilli() - started;
    try std.testing.expect(elapsed >= 50);
    try std.testing.expect(elapsed < 1000);
    // The accepted socket must have closed before waitForCodeState returns.
    var buf: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), try stalled.read(&buf, 250));
}

test "listener redirects browser to success url after valid callback" {
    var listener = try Listener.init(std.testing.allocator, .{
        .success_redirect_url = "https://console.anthropic.com/oauth/code/success?app=claude-code",
    });
    defer listener.deinit();

    const req = "GET /callback?code=abc&state=def HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n";

    const t = try std.Thread.spawn(.{}, struct {
        fn run(p: u16) void {
            iog.sleepNs(20 * std.time.ns_per_ms) catch return; // cancelled: no request
            const resp = sendTestCallbackReadAlloc(std.testing.allocator, p, req) catch return;
            defer std.testing.allocator.free(resp);
            std.testing.expect(std.mem.indexOf(u8, resp, "HTTP/1.1 302 Found") != null) catch return;
            std.testing.expect(std.mem.indexOf(u8, resp, "Location: https://console.anthropic.com/oauth/code/success?app=claude-code") != null) catch return;
        }
    }.run, .{listener.port()});
    defer t.join();

    var got = try listener.waitForCodeState(std.testing.allocator, 3000);
    defer got.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("abc", got.code);
    try std.testing.expectEqualStrings("def", got.state);
}

test "listener times out when callback is not received" {
    var listener = try Listener.init(std.testing.allocator, .{});
    defer listener.deinit();

    try std.testing.expectError(error.OAuthCallbackTimeout, listener.waitForCodeState(std.testing.allocator, 25));
}

test "listener retries on wrong path then times out" {
    var listener = try Listener.init(std.testing.allocator, .{});
    defer listener.deinit();

    const req = "GET /callbackx?code=abc&state=def HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n";
    const t = try std.Thread.spawn(.{}, sendTestCallback, .{ listener.port(), req });
    defer t.join();

    // Invalid path is retried; with no valid follow-up, overall timeout fires.
    try std.testing.expectError(error.OAuthCallbackTimeout, listener.waitForCodeState(std.testing.allocator, 200));
}

test "listener retries on missing state then times out" {
    var listener = try Listener.init(std.testing.allocator, .{});
    defer listener.deinit();

    const req = "GET /callback?code=abc HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n";
    const t = try std.Thread.spawn(.{}, sendTestCallback, .{ listener.port(), req });
    defer t.join();

    // Missing state is retried; with no valid follow-up, overall timeout fires.
    try std.testing.expectError(error.OAuthCallbackTimeout, listener.waitForCodeState(std.testing.allocator, 200));
}

test "listener retries invalid then accepts valid callback" {
    var listener = try Listener.init(std.testing.allocator, .{});
    defer listener.deinit();

    const bad_req = "GET /wrong?code=abc&state=def HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n";
    const good_req = "GET /callback?code=real&state=csrf HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n";

    // Send bad then good with a small delay between.
    const t = try std.Thread.spawn(.{}, struct {
        fn run(p: u16) void {
            // First: invalid path
            sendTestCallback(p, bad_req);
            // Second: valid callback
            sendTestCallback(p, good_req);
        }
    }.run, .{listener.port()});
    defer t.join();

    var got = try listener.waitForCodeState(std.testing.allocator, 5000);
    defer got.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("real", got.code);
    try std.testing.expectEqualStrings("csrf", got.state);
}

test "isLoopback accepts 127.x.x.x" {
    const lo = try iog.net.parseIp("127.0.0.1", 0);
    try std.testing.expect(isLoopback(lo));
    const lo2 = try iog.net.parseIp("127.255.0.1", 0);
    try std.testing.expect(isLoopback(lo2));
}

test "isLoopback rejects non-loopback IPv4" {
    const ext = try iog.net.parseIp("192.168.1.1", 0);
    try std.testing.expect(!isLoopback(ext));
}

test "isLoopback accepts ::1" {
    const lo6 = try iog.net.parseIp("::1", 0);
    try std.testing.expect(isLoopback(lo6));
}

test "isLoopback rejects non-loopback IPv6" {
    const ext6 = try iog.net.parseIp("::2", 0);
    try std.testing.expect(!isLoopback(ext6));
}

test "listener stalled client retried then times out" {
    var listener = try Listener.init(std.testing.allocator, .{ .read_deadline_ms = 50 });
    defer listener.deinit();

    // Connect but send nothing; read deadline fires, retry loop exhausts overall timeout.
    const t = try std.Thread.spawn(.{}, struct {
        fn run(p: u16) void {
            iog.sleepNs(20 * std.time.ns_per_ms) catch return; // cancelled: no request
            const addr = iog.net.parseIp("127.0.0.1", p) catch return;
            var stream = iog.net.tcpConnectToAddress(addr) catch return;
            // Hold connection open without sending.
            iog.sleepNs(1 * std.time.ns_per_s) catch {
                stream.close(iog.get());
                return;
            };
            stream.close(iog.get());
        }
    }.run, .{listener.port()});
    defer t.join();

    const err = listener.waitForCodeState(std.testing.allocator, 300);
    try std.testing.expectError(error.OAuthCallbackTimeout, err);
}

test "a poll-level timeout is a read timeout, not a read failure" {
    // The poll level maps a WSAPoll-level WSAETIMEDOUT onto error.TimedOut.
    const poll_err: win_poll.PollError = win_poll.mapWsaError(win_poll.WSA.ETIMEDOUT);
    try std.testing.expectEqual(win_poll.PollError.TimedOut, poll_err);

    // The callback server has to read that as a spent read budget, the same
    // condition the recv path reports as error.WouldBlock. A poll-level
    // timeout that stayed a plain error would escape the read path and kill
    // the server instead of letting it wait for the next connection.
    try std.testing.expectEqual(ReadFailure.timeout, classifyReadFailure(poll_err));
    try std.testing.expectEqual(ReadFailure.timeout, classifyReadFailure(error.WouldBlock));

    // A genuine read failure keeps its own meaning: it is not a timeout.
    try std.testing.expectEqual(ReadFailure.other, classifyReadFailure(error.ReadFailed));
    try std.testing.expectEqual(ReadFailure.other, classifyReadFailure(error.ConnectionReset));
}

test "the callback server retries a read timeout but not a read failure" {
    // A read timeout is the retryable failure: the server loops back and
    // waits for the next connection instead of dying on a stalled client.
    try std.testing.expect(isRetryable(error.OAuthReadTimeout));

    // The other retryables are unchanged.
    try std.testing.expect(isRetryable(error.InvalidOAuthCallbackRequest));
    try std.testing.expect(isRetryable(error.NonLoopbackPeer));

    // Fail closed: a genuine read failure and a reset abort the wait.
    try std.testing.expect(!isRetryable(error.ReadFailed));
    try std.testing.expect(!isRetryable(error.ConnectionReset));
}
