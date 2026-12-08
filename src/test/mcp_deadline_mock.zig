//! Bounded loopback HTTP MCP fixture. Delays always finish, including on RED.
const std = @import("std");
const iog = @import("iog");
const tools = @import("../core/tools.zig");

pub const Cancel = struct {
    cancel_src: tools.CancelSrc = .{ .vt = &tools.CancelSrc.Bind(@This(), isCanceled).vt },
    canceled: std.atomic.Value(bool) = .init(false),

    fn isCanceled(self: *@This()) bool {
        return self.canceled.load(.acquire);
    }
};

pub const Server = struct {
    pub const Stage = enum { head, body, drip, chunked_sse };
    server: std.Io.net.Server,
    method: []const u8 = "tools/call",
    stage: Stage = .head,
    delay_ms: u64 = 600,
    cancel: ?*Cancel = null,
    bad_id: bool = false,
    notification_reply: bool = false,
    stop: std.atomic.Value(bool) = .init(false),
    entered: std.atomic.Value(bool) = .init(false),
    failure: ?anyerror = null,

    pub fn init() !Server {
        const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        return .{ .server = try addr.listen(iog.get(), .{ .reuse_address = true }) };
    }

    pub fn url(self: *Server, alloc: std.mem.Allocator) ![]u8 {
        return std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/mcp", .{self.server.socket.address.getPort()});
    }

    pub fn deinit(self: *Server) void {
        self.server.deinit(iog.get());
    }

    pub fn run(self: *Server) anyerror!void {
        while (!self.stop.load(.acquire)) {
            const conn = try self.server.accept(iog.get());
            defer conn.close(iog.get());
            if (self.stop.load(.acquire)) return;
            self.handle(conn) catch |err| switch (err) {
                // A canceled client deliberately closes before the late reply.
                error.WriteFailed => {},
                else => return err,
            };
        }
    }

    pub fn start(self: *Server) !std.Io.Future(anyerror!void) {
        return std.Io.concurrent(iog.get(), run, .{self});
    }

    pub fn join(self: *Server, future: *std.Io.Future(anyerror!void)) !void {
        self.stop.store(true, .release);
        // Cancellation unblocks accept and also interrupts a pending delay.
        future.cancel(iog.get()) catch |err| switch (err) {
            error.Canceled => {},
            else => return err,
        };
    }

    fn handle(self: *Server, conn: std.Io.net.Stream) !void {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();
        var rb: [8192]u8 = undefined;
        var reader = conn.reader(iog.get(), &rb);
        var len: usize = 0;
        while (true) {
            const line = try reader.interface.takeDelimiterInclusive('\n');
            if (std.ascii.startsWithIgnoreCase(line, "Content-Length:"))
                len = try std.fmt.parseInt(usize, std.mem.trim(u8, line[15..], " \r\n"), 10);
            if (std.mem.eql(u8, line, "\r\n")) break;
        }
        const body = try alloc.alloc(u8, len);
        try reader.interface.readSliceAll(body);
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
        const method = parsed.value.object.get("method").?.string;
        const id = if (parsed.value.object.get("id")) |v| v.integer else 0;
        const delayed = std.mem.eql(u8, method, self.method);
        if (delayed) {
            self.entered.store(true, .release);
            if (self.stage == .head) {
                try self.triggerCancel();
                try std.Io.sleep(iog.get(), .fromMilliseconds(@intCast(self.delay_ms)), .awake);
            }
        }
        const result: []const u8 = if (std.mem.eql(u8, method, "initialize"))
            "{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{},\"serverInfo\":{\"name\":\"deadline\"}}"
        else if (std.mem.eql(u8, method, "tools/list"))
            "{\"tools\":[{\"name\":\"echo\",\"description\":\"bounded mock\",\"inputSchema\":{\"type\":\"object\"}}]}"
        else
            "{\"content\":[{\"type\":\"text\",\"text\":\"late reply\"}]}";
        const notification = std.mem.eql(u8, method, "notifications/initialized");
        const json = if (self.notification_reply) "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/mock\"}" else if (notification) (if (delayed and self.stage == .body) @as([]const u8, "notification body") else "") else try std.fmt.allocPrint(alloc, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{s}}}", .{ id + @as(i64, if (self.bad_id) 1 else 0), result });
        const chunked = delayed and self.stage == .chunked_sse;
        const payload = if (chunked) try std.fmt.allocPrint(alloc, "data: {s}\n\n", .{json}) else json;
        var wb: [4096]u8 = undefined;
        var writer = conn.writer(iog.get(), &wb);
        const w = &writer.interface;
        try w.print("HTTP/1.1 {s}\r\nConnection: close\r\nContent-Type: {s}\r\n", .{
            if (notification) @as([]const u8, "202 Accepted") else "200 OK",
            if (chunked) @as([]const u8, "text/event-stream") else "application/json",
        });
        if (chunked) try w.writeAll("Transfer-Encoding: chunked\r\n\r\n") else try w.print("Content-Length: {d}\r\n\r\n", .{payload.len});
        try w.flush();
        if (delayed and self.stage == .body) {
            try self.triggerCancel();
            try std.Io.sleep(iog.get(), .fromMilliseconds(@intCast(self.delay_ms)), .awake);
        }
        if (delayed and (self.stage == .drip or chunked)) {
            const split = payload.len / 2;
            if (chunked) try w.print("{x}\r\n", .{split});
            try w.writeAll(payload[0..split]);
            if (chunked) try w.writeAll("\r\n");
            try w.flush();
            try self.triggerCancel();
            try std.Io.sleep(iog.get(), .fromMilliseconds(@intCast(self.delay_ms)), .awake);
            if (chunked) try w.print("{x}\r\n", .{payload.len - split});
            try w.writeAll(payload[split..]);
            if (chunked) try w.writeAll("\r\n0\r\n\r\n");
        } else try w.writeAll(payload);
        try w.flush();
    }

    fn triggerCancel(self: *Server) !void {
        if (self.cancel) |cancel| {
            try std.Io.sleep(iog.get(), .fromMilliseconds(40), .awake);
            cancel.canceled.store(true, .release);
        }
    }
};
