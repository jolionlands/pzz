//! Real loopback cancellation: the peer keeps the body open after headers.
const std = @import("std");
const iog = @import("iog");
const io = @import("io.zig");
const alloc = std.testing.allocator;

const Stall = struct {
    server: std.Io.net.Server,
    cancel: ?*io.Cancel = null,
    stop: std.atomic.Value(bool) = .init(false),
    started: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    failure: ?anyerror = null,

    fn init(cancel: ?*io.Cancel) !Stall {
        return .{
            .server = try (try iog.net.parseIp("127.0.0.1", 0)).listen(iog.get(), .{ .reuse_address = true }),
            .cancel = cancel,
        };
    }
    fn run(self: *Stall) void {
        defer self.done.store(true, .release);
        self.serve() catch |err| { self.failure = err; };
    }
    fn join(self: *Stall, thread: std.Thread) !void {
        self.stop.store(true, .release);
        if (!self.done.load(.acquire)) {
            var address = self.server.socket.address;
            const poke = try address.connect(iog.get(), .{ .mode = .stream });
            poke.close(iog.get());
        }
        thread.join();
        if (self.failure) |err| return err;
    }
    fn serve(self: *Stall) !void {
        const connection = try self.server.accept(iog.get());
        defer connection.close(iog.get());
        if (self.stop.load(.acquire)) return;
        var read_buf: [4096]u8 = undefined;
        var reader = connection.reader(iog.get(), &read_buf);
        var bytes: usize = 0;
        while (true) {
            const line = try reader.interface.takeDelimiterInclusive('\n');
            bytes = try std.math.add(usize, bytes, line.len);
            if (bytes > read_buf.len) return error.HeaderTooLarge;
            if (std.mem.eql(u8, line, "\r\n")) break;
        }
        var write_buf: [256]u8 = undefined;
        var writer = connection.writer(iog.get(), &write_buf);
        try writer.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: close\r\n\r\na");
        try writer.interface.flush();
        self.started.store(true, .release);
        if (self.cancel) |cancel| cancel.set();
        // A successful cancellation/deadline must return before this peer closes.
        try iog.sleepNs(500 * std.time.ns_per_ms);
    }
};

fn interruptedBody(cancel: ?*io.Cancel) !void {
    var server = try Stall.init(cancel);
    defer server.server.deinit(iog.get());
    const thread = try std.Thread.spawn(.{}, Stall.run, .{&server});
    defer server.join(thread) catch |err| @panic(@errorName(err));
    const url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/body", .{server.server.socket.address.getPort()});
    defer alloc.free(url);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try std.testing.expectError(if (cancel != null) error.Canceled else error.DeadlineExceeded, (io.Ports{}).fetch(alloc, .{
        .url = url,
        .env = &env,
        .cancel = cancel,
        .deadline_ms = if (cancel != null) 2000 else 100,
    }));
    try std.testing.expect(server.started.load(.acquire));
    try std.testing.expect(!server.done.load(.acquire));
}

test "EHIO Http total deadline cancels a stalled response body and joins" {
    try interruptedBody(null);
}

test "EHIO Http in-flight abort cancels a stalled response body and joins" {
    var cancel: io.Cancel = .{};
    try interruptedBody(&cancel);
}
