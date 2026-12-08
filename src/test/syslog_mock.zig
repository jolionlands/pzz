//! Test mock: syslog collector.
//!
//! UDP: one datagram per message. TCP: RFC 6587 octet-counted frames
//! ("<len> <payload>").
//!
//! Shutdown is the delicate part on Windows. Zig 0.17 runs the blocking
//! accept and receive as AFD device controls and treats the
//! STATUS_CANCELLED that a cancelled operation returns as `unreachable`:
//! closing a socket that still has a pending accept or receive panics
//! *inside the stdlib* and kills the test binary. The collectors therefore
//! stop their worker with a wake-up (a throwaway connection or datagram)
//! and only close the socket once the worker has returned.
const std = @import("std");
const iog = @import("iog");
const max_msgs: usize = 16;
const max_msg_len: usize = 4096;

pub const UdpCollector = struct {
    sock: std.Io.net.Socket,
    addr: iog.net.Address,
    goal: usize = 1,
    count: usize = 0,
    bufs: [max_msgs][max_msg_len]u8 = undefined,
    lens: [max_msgs]usize = @splat(0),
    /// Set by deinit(): the worker stops receiving.
    closed: std.atomic.Value(bool) = .init(false),
    /// Set by the worker when it returns.
    finished: std.atomic.Value(bool) = .init(false),
    /// The worker thread, while the collector still owns it.
    thread: ?std.Thread = null,

    pub fn init() !UdpCollector {
        var addr = try iog.net.parseIp("127.0.0.1", 0);
        // 0.17: std.posix.socket/bind/getsockname are gone; bind returns the
        // socket with the kernel-assigned address already resolved.
        const sock = try addr.bind(iog.get(), .{ .mode = .dgram });

        return .{
            .sock = sock,
            .addr = sock.address,
        };
    }

    pub fn deinit(self: *UdpCollector) void {
        self.closed.store(true, .release);
        // Wake a pending receive before the socket is closed: the close
        // itself would cancel the receive, and a cancelled receive is
        // `unreachable` in Zig 0.17's Windows socket implementation.
        self.wakeReceive();
        if (self.thread) |t| {
            // Join only a worker that is still running: the caller may have
            // joined it already, and a second join panics.
            if (!self.finished.load(.acquire)) t.join();
            self.thread = null;
        }
        self.sock.close(iog.get());
        self.* = undefined;
    }

    pub fn port(self: *const UdpCollector) u16 {
        return self.addr.getPort();
    }

    pub fn spawn(self: *UdpCollector) !std.Thread {
        return self.spawnCount(1);
    }

    pub fn spawnCount(self: *UdpCollector, n: usize) !std.Thread {
        if (n == 0 or n > max_msgs) return error.InvalidCount;
        self.goal = n;
        self.count = 0;
        self.lens = @splat(0);
        self.closed = .init(false);
        self.finished = .init(false);
        const t = try std.Thread.spawn(.{}, runUdp, .{self});
        self.thread = t;
        return t;
    }

    pub fn message(self: *const UdpCollector) []const u8 {
        return self.messageAt(0);
    }

    pub fn messageAt(self: *const UdpCollector, idx: usize) []const u8 {
        return self.bufs[idx][0..self.lens[idx]];
    }

    pub fn msgCount(self: *const UdpCollector) usize {
        return self.count;
    }

    /// Send a datagram to the collector's own address so a pending receive
    /// returns. The worker checks `closed` after every receive, so the wake
    /// datagram is never counted as a received message.
    fn wakeReceive(self: *UdpCollector) void {
        self.sock.send(iog.get(), &self.sock.address, "") catch {};
    }
};

pub const TcpCollector = struct {
    server: std.Io.net.Server,
    goal: usize = 1,
    count: usize = 0,
    bufs: [max_msgs][max_msg_len]u8 = undefined,
    lens: [max_msgs]usize = @splat(0),
    /// Set by deinit(): the worker stops accepting.
    closed: std.atomic.Value(bool) = .init(false),
    /// Set by the worker when it returns.
    finished: std.atomic.Value(bool) = .init(false),
    /// The worker thread, while the collector still owns it.
    thread: ?std.Thread = null,

    pub fn init() !TcpCollector {
        const addr = try iog.net.parseIp("127.0.0.1", 0);
        const server = try addr.listen(iog.get(), .{ .reuse_address = true });
        return .{ .server = server };
    }

    pub fn deinit(self: *TcpCollector) void {
        self.closed.store(true, .release);
        // Wake a pending accept before the socket is closed: the close
        // itself would cancel the accept, and a cancelled accept is
        // `unreachable` in Zig 0.17's Windows socket implementation. A
        // throwaway connection makes the accept return normally instead.
        self.wakeAccept();
        if (self.thread) |t| {
            // Join only a worker that is still running: the caller may have
            // joined it already, and a second join panics.
            if (!self.finished.load(.acquire)) t.join();
            self.thread = null;
        }
        self.server.deinit(iog.get());
        self.* = undefined;
    }

    pub fn port(self: *const TcpCollector) u16 {
        return self.server.socket.address.getPort();
    }

    pub fn spawn(self: *TcpCollector) !std.Thread {
        return self.spawnCount(1);
    }

    pub fn spawnCount(self: *TcpCollector, n: usize) !std.Thread {
        if (n == 0 or n > max_msgs) return error.InvalidCount;
        self.goal = n;
        self.count = 0;
        self.lens = @splat(0);
        self.closed = .init(false);
        self.finished = .init(false);
        const t = try std.Thread.spawn(.{}, runTcp, .{self});
        self.thread = t;
        return t;
    }

    pub fn message(self: *const TcpCollector) []const u8 {
        return self.messageAt(0);
    }

    pub fn messageAt(self: *const TcpCollector, idx: usize) []const u8 {
        return self.bufs[idx][0..self.lens[idx]];
    }

    pub fn msgCount(self: *const TcpCollector) usize {
        return self.count;
    }

    /// Connect to the listening port so a pending accept returns. The
    /// connection carries nothing; the worker sees `closed` right after the
    /// accept and leaves.
    fn wakeAccept(self: *TcpCollector) void {
        const addr = iog.net.parseIp("127.0.0.1", self.port()) catch return;
        const cli = addr.connect(iog.get(), .{ .mode = .stream }) catch return;
        cli.close(iog.get());
    }
};

fn runUdp(self: *UdpCollector) void {
    defer self.finished.store(true, .release);
    while (self.count < self.goal) {
        if (self.closed.load(.acquire)) return;
        self.lens[self.count] = recvUdp(self.sock, self.bufs[self.count][0..]) catch return;
        // A wake datagram exists only to unblock the receive above.
        if (self.closed.load(.acquire)) return;
        self.count += 1;
    }
}

fn runTcp(self: *TcpCollector) void {
    defer self.finished.store(true, .release);
    while (self.count < self.goal) {
        if (self.closed.load(.acquire)) return;
        var conn = self.server.accept(iog.get()) catch return;
        defer conn.close(iog.get());
        if (self.closed.load(.acquire)) return;
        var rbuf: [4096]u8 = undefined;
        var r = conn.reader(iog.get(), &rbuf);
        while (self.count < self.goal) {
            if (self.closed.load(.acquire)) return;
            self.lens[self.count] = readOctetFrame(&r.interface, self.bufs[self.count][0..]) catch |err| switch (err) {
                error.EndOfStream => break,
                else => return,
            };
            self.count += 1;
        }
    }
}

fn recvUdp(sock: std.Io.net.Socket, buf: []u8) !usize {
    const msg = try sock.receive(iog.get(), buf);
    return msg.data.len;
}

fn readOctetFrame(r: *std.Io.Reader, buf: []u8) !usize {
    var len_buf: [32]u8 = undefined;
    var len_used: usize = 0;

    while (true) {
        const byte = r.takeByte() catch |err| switch (err) {
            error.EndOfStream => return error.EndOfStream,
            else => return err,
        };
        if (byte == ' ') break;
        if (byte < '0' or byte > '9') return error.InvalidFrame;
        if (len_used >= len_buf.len) return error.FrameTooLarge;
        len_buf[len_used] = byte;
        len_used += 1;
    }
    if (len_used == 0) return error.InvalidFrame;

    const frame_len = try std.fmt.parseInt(usize, len_buf[0..len_used], 10);
    if (frame_len > buf.len) return error.FrameTooLarge;

    var off: usize = 0;
    while (off < frame_len) {
        const got = try r.readSliceShort(buf[off..frame_len]);
        if (got == 0) return error.EndOfStream;
        off += got;
    }
    return frame_len;
}

test "udp collector captures datagram" {
    var collector = try UdpCollector.init();
    defer collector.deinit();

    const t = try collector.spawn();

    var addr = try iog.net.parseIp("127.0.0.1", 0);
    const cli = try addr.bind(iog.get(), .{ .mode = .dgram });
    defer cli.close(iog.get());
    try cli.send(iog.get(), &collector.addr, "udp-mock");

    t.join();
    try std.testing.expectEqualStrings("udp-mock", collector.message());
}

test "udp collector captures multiple datagrams" {
    var collector = try UdpCollector.init();
    defer collector.deinit();

    const t = try collector.spawnCount(2);

    var addr = try iog.net.parseIp("127.0.0.1", 0);
    const cli = try addr.bind(iog.get(), .{ .mode = .dgram });
    defer cli.close(iog.get());
    try cli.send(iog.get(), &collector.addr, "udp-1");
    try cli.send(iog.get(), &collector.addr, "udp-2");

    t.join();
    try std.testing.expectEqual(@as(usize, 2), collector.msgCount());
    try std.testing.expectEqualStrings("udp-1", collector.messageAt(0));
    try std.testing.expectEqualStrings("udp-2", collector.messageAt(1));
}

test "tcp collector captures octet-counted frame" {
    var collector = try TcpCollector.init();
    defer collector.deinit();

    const t = try collector.spawn();

    var addr = try iog.net.parseIp("127.0.0.1", collector.port());
    const s = try addr.connect(iog.get(), .{ .mode = .stream });
    defer s.close(iog.get());
    var wbuf: [64]u8 = undefined;
    var w = s.writer(iog.get(), &wbuf);
    try w.interface.writeAll("8 tcp-mock");
    try w.interface.flush();

    t.join();
    try std.testing.expectEqualStrings("tcp-mock", collector.message());
}

test "tcp collector captures multiple octet-counted frames" {
    var collector = try TcpCollector.init();
    defer collector.deinit();

    const t = try collector.spawnCount(2);

    var addr = try iog.net.parseIp("127.0.0.1", collector.port());
    const s = try addr.connect(iog.get(), .{ .mode = .stream });
    defer s.close(iog.get());
    var wbuf: [64]u8 = undefined;
    var w = s.writer(iog.get(), &wbuf);
    try w.interface.writeAll("5 tcp-1");
    try w.interface.flush();
    try w.interface.writeAll("5 tcp-2");
    try w.interface.flush();

    t.join();
    try std.testing.expectEqual(@as(usize, 2), collector.msgCount());
    try std.testing.expectEqualStrings("tcp-1", collector.messageAt(0));
    try std.testing.expectEqualStrings("tcp-2", collector.messageAt(1));
}

test "tcp collector shuts down while an accept is pending" {
    // Regression: the worker sits inside accept() with no client. Closing
    // the listening socket would cancel that accept, and Zig 0.17's
    // Windows accept treats the cancellation as `unreachable`, which
    // panics inside the stdlib and takes the whole test run down.
    var collector = try TcpCollector.init();
    const t = try collector.spawnCount(1);
    collector.deinit();
    // deinit joined the worker, so the handle must not be joined again.
    _ = t;
}

test "udp collector shuts down while a receive is pending" {
    var collector = try UdpCollector.init();
    const t = try collector.spawnCount(1);
    collector.deinit();
    _ = t;
}
