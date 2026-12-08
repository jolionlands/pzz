//! Test mock: an MCP server that speaks JSON-RPC over HTTP.
//!
//! It answers the four messages pz sends: `initialize`, the
//! `notifications/initialized` notification, `tools/list` and `tools/call`.
//! The answer can be turned into an event stream, and the server can insist
//! on a bearer token. Every request is recorded so a test can look at the
//! headers pz sent.
const std = @import("std");
const iog = @import("iog");

pub const CallReply = struct {
    result_json: []const u8 = "{\"content\":[{\"type\":\"text\",\"text\":\"hello from the mock\"}]}",
    /// A literal JSON ID overrides the echoed request ID.
    id_json: ?[]const u8 = null,
    rpc_error_json: ?[]const u8 = null,
    /// A complete response body, including SSE framing when sse=true.
    raw_body: ?[]const u8 = null,
    sse: bool = false,
    prefix: []const u8 = "",
    suffix: []const u8 = "",
    status: []const u8 = "200 OK",
    headers: []const []const u8 = &.{},
    stage: enum { head, body, drip } = .head,
    delay_ms: u32 = 0,
    cancel_context: ?*anyopaque = null,
    cancel: ?*const fn (?*anyopaque) void = null,
    allow_disconnect: bool = false,
};

/// What the mock answers.
pub const Options = struct {
    /// Synthetic initialize metadata; independent of the configured route name.
    server_name: []const u8 = "mcp-http-mock",
    /// The bearer token every request must carry. Null accepts any.
    token: ?[]const u8 = null,
    /// The protocol version the initialize reply names.
    protocol: []const u8 = "2025-06-18",
    /// Answer with an event stream instead of a JSON body.
    sse: bool = false,
    /// End the event stream with the `[DONE]` marker.
    done: bool = false,
    /// The tools the mock publishes.
    tool_names: []const []const u8 = &.{ "echo", "now" },
    /// Refuse every request with this status line. Null answers normally.
    refuse: ?[]const u8 = null,
    /// Applied only to tools/call, in order. Later calls use normal replies.
    call_replies: []const CallReply = &.{},
};

/// One request the mock saw.
pub const Seen = struct {
    /// The JSON-RPC method of the request.
    method: []u8,
    /// The raw request head.
    head: []u8,
    body: []u8,
};

pub const Server = struct {
    alloc: std.mem.Allocator,
    server: std.Io.net.Server,
    opts: Options,
    seen: std.ArrayList(Seen) = .empty,
    failure: ?anyerror = null,
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    calls: std.atomic.Value(usize) = .init(0),

    pub fn init(alloc: std.mem.Allocator, opts: Options) !Server {
        const addr = try iog.net.parseIp("127.0.0.1", 0);
        const server = try addr.listen(iog.get(), .{ .reuse_address = true });
        return .{ .alloc = alloc, .server = server, .opts = opts };
    }

    pub fn deinit(self: *Server) void {
        for (self.seen.items) |s| {
            self.alloc.free(s.method);
            self.alloc.free(s.head);
            self.alloc.free(s.body);
        }
        self.seen.deinit(self.alloc);
        self.server.deinit(iog.get());
        self.* = undefined;
    }

    pub fn port(self: *const Server) u16 {
        return self.server.socket.address.getPort();
    }

    pub fn urlAlloc(self: *const Server, alloc: std.mem.Allocator, path: []const u8) ![]u8 {
        return std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}{s}", .{ self.port(), path });
    }

    pub fn spawn(self: *Server) !std.Thread {
        return std.Thread.spawn(.{}, run, .{self});
    }

    pub fn join(self: *Server, thr: std.Thread) !void {
        self.stop.store(true, .release);
        // The accept cannot be interrupted; unblock it with a throwaway
        // connection. run() drops it because `stop` is set, so no request is
        // recorded and no failure is raised.
        var addr: std.Io.net.IpAddress = self.server.socket.address;
        if (addr.connect(iog.get(), .{ .mode = .stream })) |poke| {
            poke.close(iog.get());
        } else |_| {}
        thr.join();
        if (self.failure) |err| return err;
    }

    pub fn requestCount(self: *const Server) usize {
        return self.seen.items.len;
    }

    pub fn methodAt(self: *const Server, idx: usize) []const u8 {
        std.debug.assert(idx < self.seen.items.len);
        return self.seen.items[idx].method;
    }

    pub fn headAt(self: *const Server, idx: usize) []const u8 {
        std.debug.assert(idx < self.seen.items.len);
        return self.seen.items[idx].head;
    }

    pub fn bodyAt(self: *const Server, idx: usize) []const u8 {
        std.debug.assert(idx < self.seen.items.len);
        return self.seen.items[idx].body;
    }
};

fn run(self: *Server) void {
    while (true) {
        if (self.stop.load(.acquire)) return;
        var conn = self.server.accept(iog.get()) catch |err| {
            self.failure = err;
            return;
        };
        if (self.stop.load(.acquire)) { // join()'s unblock poke: drop it
            conn.close(iog.get());
            return;
        }
        defer conn.close(iog.get());
        handle(self, conn) catch |err| {
            self.failure = err;
            return;
        };
    }
}

fn handle(self: *Server, conn: std.Io.net.Stream) !void {
    var arena = std.heap.ArenaAllocator.init(self.alloc);
    defer arena.deinit();
    const aa = arena.allocator();

    var rbuf: [8192]u8 = undefined;
    var r = conn.reader(iog.get(), &rbuf);
    const head = try readHead(&r.interface, aa);
    const body = try readBody(&r.interface, aa, head);

    const method = methodOf(aa, body) catch {
        try writeResponse(conn, "400 Bad Request", "application/json", &.{}, "{\"error\":\"no method\"}");
        return;
    };
    try record(self, method, head, body);

    if (self.opts.refuse) |status| {
        try writeResponse(conn, status, "application/json", &.{}, "{\"error\":\"refused\"}");
        return;
    }
    if (self.opts.token) |want| {
        const got = headerValue(head, "authorization") orelse {
            try writeResponse(conn, "401 Unauthorized", "application/json", &.{}, "{\"error\":\"no token\"}");
            return;
        };
        // The client sends "Bearer <token>".
        const token = if (std.mem.startsWith(u8, got, "Bearer ")) got["Bearer ".len..] else got;
        if (!std.mem.eql(u8, token, want)) {
            try writeResponse(conn, "403 Forbidden", "application/json", &.{}, "{\"error\":\"bad token\"}");
            return;
        }
    }

    const id = idOf(aa, body);
    if (std.mem.eql(u8, method, "initialize")) {
        const server_name = try std.json.Stringify.valueAlloc(aa, self.opts.server_name, .{});
        const result = try std.fmt.allocPrint(aa,
            \\{{"protocolVersion":"{s}","capabilities":{{"tools":{{}}}},"serverInfo":{{"name":{s},"version":"0.1.0"}}}}
        , .{ self.opts.protocol, server_name });
        const extra = [_][]const u8{"Mcp-Session-Id: mock-session"};
        try answer(self, conn, try replyJson(aa, id, result), &extra);
        return;
    }
    if (std.mem.eql(u8, method, "notifications/initialized")) {
        try writeResponse(conn, "202 Accepted", null, &.{}, "");
        return;
    }
    if (std.mem.eql(u8, method, "tools/list")) {
        var aw = std.Io.Writer.Allocating.init(aa);
        const w = &aw.writer;
        try w.writeAll("{\"tools\":[");
        for (self.opts.tool_names, 0..) |name, i| {
            if (i != 0) try w.writeAll(",");
            try w.print(
                "{{\"name\":\"{s}\",\"description\":\"Mock tool {s}\",\"inputSchema\":{{\"type\":\"object\",\"properties\":{{}}}}}}",
                .{ name, name },
            );
        }
        try w.writeAll("]}");
        try answer(self, conn, try replyJson(aa, id, aw.written()), &.{});
        return;
    }
    if (std.mem.eql(u8, method, "tools/call")) {
        const index = self.calls.fetchAdd(1, .acq_rel);
        if (index < self.opts.call_replies.len) {
            const script = self.opts.call_replies[index];
            scriptedAnswer(aa, conn, id, script) catch |err| {
                if (script.allow_disconnect and err == error.WriteFailed) return;
                return err;
            };
            return;
        }
        const result = "{\"content\":[{\"type\":\"text\",\"text\":\"hello from the mock\"}]}";
        try answer(self, conn, try replyJson(aa, id, result), &.{});
        return;
    }
    try writeResponse(conn, "404 Not Found", "application/json", &.{}, "{\"error\":\"unknown method\"}");
}

fn record(self: *Server, method: []const u8, head: []const u8, body: []const u8) !void {
    const method_owned = try self.alloc.dupe(u8, method);
    errdefer self.alloc.free(method_owned);
    const head_owned = try self.alloc.dupe(u8, head);
    errdefer self.alloc.free(head_owned);
    const body_owned = try self.alloc.dupe(u8, body);
    errdefer self.alloc.free(body_owned);
    try self.seen.append(self.alloc, .{ .method = method_owned, .head = head_owned, .body = body_owned });
}

fn scriptedAnswer(alloc: std.mem.Allocator, conn: std.Io.net.Stream, request_id: ?std.json.Value, script: CallReply) !void {
    const id = if (script.id_json) |raw| (try std.json.parseFromSlice(std.json.Value, alloc, raw, .{})).value else request_id;
    const reply = if (script.rpc_error_json) |rpc_error| blk: {
        const id_text = try std.json.Stringify.valueAlloc(alloc, id, .{});
        break :blk try std.fmt.allocPrint(alloc, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{s}}}", .{ id_text, rpc_error });
    } else try replyJson(alloc, id, script.result_json);
    const payload = script.raw_body orelse if (script.sse)
        try std.fmt.allocPrint(alloc, "{s}data: {s}\n\n{s}", .{ script.prefix, reply, script.suffix })
    else
        reply;
    if (script.stage == .head) try pause(script);
    var wbuf: [4096]u8 = undefined;
    var writer = conn.writer(iog.get(), &wbuf);
    const w = &writer.interface;
    try w.print("HTTP/1.1 {s}\r\nConnection: close\r\nContent-Type: {s}\r\n", .{ script.status, if (script.sse) @as([]const u8, "text/event-stream") else "application/json" });
    for (script.headers) |header| try w.print("{s}\r\n", .{header});
    try w.print("Content-Length: {d}\r\n\r\n", .{payload.len});
    try w.flush();
    if (script.stage == .body) try pause(script);
    if (script.stage == .drip) {
        const split = payload.len / 2;
        try w.writeAll(payload[0..split]);
        try w.flush();
        try pause(script);
        try w.writeAll(payload[split..]);
    } else try w.writeAll(payload);
    try w.flush();
}

fn pause(script: CallReply) !void {
    if (script.cancel) |cancel| cancel(script.cancel_context);
    if (script.delay_ms != 0) try std.Io.sleep(iog.get(), .fromMilliseconds(script.delay_ms), .awake);
}

/// Sends the reply, as a JSON body or as an event stream.
fn answer(self: *Server, conn: std.Io.net.Stream, reply: []const u8, extra: []const []const u8) !void {
    if (!self.opts.sse) {
        try writeResponse(conn, "200 OK", "application/json", extra, reply);
        return;
    }
    var aw = std.Io.Writer.Allocating.init(self.alloc);
    defer aw.deinit();
    try aw.writer.writeAll("event: message\ndata: ");
    try aw.writer.writeAll(reply);
    try aw.writer.writeAll("\n\n");
    if (self.opts.done) try aw.writer.writeAll("data: [DONE]\n\n");
    try writeResponse(conn, "200 OK", "text/event-stream", extra, aw.written());
}

fn writeResponse(
    conn: std.Io.net.Stream,
    status: []const u8,
    content_type: ?[]const u8,
    extra: []const []const u8,
    body: []const u8,
) !void {
    var wbuf: [4096]u8 = undefined;
    var w = conn.writer(iog.get(), &wbuf);
    try w.interface.print("HTTP/1.1 {s}\r\n", .{status});
    if (content_type) |ct| try w.interface.print("Content-Type: {s}\r\n", .{ct});
    for (extra) |h| try w.interface.print("{s}\r\n", .{h});
    try w.interface.print("Content-Length: {d}\r\n\r\n", .{body.len});
    try w.interface.writeAll(body);
    try w.interface.flush();
}

/// Reads the request head into the arena.
fn readHead(r: *std.Io.Reader, alloc: std.mem.Allocator) ![]u8 {
    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(alloc);
    while (true) {
        const line = r.takeDelimiterInclusive('\n') catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        try buf.appendSlice(alloc, line);
        if (line.len == 2 and line[0] == '\r') break;
        if (buf.items.len > 64 * 1024) return error.HeadTooLong;
    }
    return buf.toOwnedSlice(alloc);
}

/// Reads the request body, whose length the head names.
fn readBody(r: *std.Io.Reader, alloc: std.mem.Allocator, head: []const u8) ![]u8 {
    const len = if (headerValue(head, "content-length")) |raw|
        std.fmt.parseInt(usize, raw, 10) catch return error.InvalidContentLength
    else
        0;
    if (len > 1024 * 1024) return error.BodyTooLong;
    const buf = try alloc.alloc(u8, len);
    var off: usize = 0;
    while (off < len) {
        const got = try r.readSliceShort(buf[off..]);
        if (got == 0) break;
        off += got;
    }
    return buf[0..off];
}

fn methodOf(alloc: std.mem.Allocator, body: []const u8) ![]const u8 {
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{ .allocate = .alloc_always });
    const obj = switch (parsed.value) {
        .object => |o| o,
        else => return error.NoMethod,
    };
    const m = obj.get("method") orelse return error.NoMethod;
    if (m != .string) return error.NoMethod;
    return m.string;
}

fn idOf(alloc: std.mem.Allocator, body: []const u8) ?std.json.Value {
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, body, .{ .allocate = .alloc_always }) catch return null;
    const obj = switch (parsed.value) {
        .object => |o| o,
        else => return null,
    };
    return obj.get("id");
}

/// Wraps a result in a JSON-RPC reply that carries the request id.
fn replyJson(alloc: std.mem.Allocator, id: ?std.json.Value, result: []const u8) ![]u8 {
    var aw = std.Io.Writer.Allocating.init(alloc);
    const w = &aw.writer;
    try w.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
    if (id) |v| {
        try std.json.Stringify.value(v, .{}, w);
    } else {
        try w.writeAll("null");
    }
    try w.writeAll(",\"result\":");
    try w.writeAll(result);
    try w.writeAll("}");
    return aw.toOwnedSlice();
}

/// The value of one header in a raw header block. Null when the header is
/// not there.
pub fn headerValue(raw: []const u8, name: []const u8) ?[]const u8 {
    var it = std.mem.splitSequence(u8, raw, "\r\n");
    _ = it.next(); // the request line
    while (it.next()) |line| {
        if (line.len == 0) return null;
        const sep = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..sep], " \t"), name)) continue;
        return std.mem.trim(u8, line[sep + 1 ..], " \t");
    }
    return null;
}
