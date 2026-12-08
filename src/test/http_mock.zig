//! Test mock: HTTP request/response stub.
const std = @import("std");
const iog = @import("iog");

pub const Response = struct {
    status: []const u8 = "200 OK",
    headers: []const []const u8 = &.{},
    body: []const u8 = "",
};

pub const Expect = struct {
    method: []const u8 = "GET",
    target: []const u8 = "/",
    host: ?[]const u8 = null,
};

pub const Step = struct {
    expect: Expect = .{},
    resp: Response,
};

pub const Server = struct {
    const max_reqs = 16;
    /// One captured request: its head and its body. A chat-completions body
    /// carries the system prompt and the tool list, so 8 KiB does not hold a
    /// real one, and a test that diffs two turns needs every byte of both. A
    /// Pi-profile run's `codemode` tool comes last and its description lists
    /// the MCP tools (`svcmcp_pi_run`), so 16 KiB cut the body before the one
    /// section such a test asserts on.
    const max_req_bytes = 32768;

    alloc: std.mem.Allocator,
    server: std.Io.net.Server,
    steps: []const Step = &.{},
    resps: []const Response = &.{},
    /// The deep copies of the scripted answers this server owns.
    ///
    /// The array a caller passes (and the literals its fields point at) can be
    /// a temporary of the caller's frame — a helper that returns the `Server`
    /// hands out a pointer into its own dead frame, and `PROV`'s `stub` did
    /// exactly that. The server thread reads the answers after the constructing
    /// call returned, so a borrowed pointer there is a dangling read that the
    /// untouched Linux stack hides and the reused Windows stack does not: the
    /// status line then reads as a bogus slice, and `allocPrint` of it fails
    /// with `OutOfMemory`. Copying on the way in removes the whole class.
    owned_steps: ?[]Step = null,
    owned_resps: ?[]Response = null,
    req_bufs: [max_reqs][max_req_bytes]u8 = undefined,
    req_lens: [max_reqs]usize = @splat(0),
    req_count: usize = 0,
    failure: ?anyerror = null,
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    /// A server over the caller's steps, which it borrows: the caller may still patch them (a
    /// redirect's `Location` that names this server's port) until the server thread reads them.
    pub fn init(alloc: std.mem.Allocator, steps: []const Step) !Server {
        if (steps.len == 0 or steps.len > max_reqs) return error.InvalidResponseCount;
        const addr = try iog.net.parseIp("127.0.0.1", 0);
        const server = try addr.listen(iog.get(), .{ .reuse_address = true });
        return .{ .alloc = alloc, .server = server, .steps = steps };
    }

    /// A server over the caller's responses, which it borrows (see `init`).
    pub fn initSeq(alloc: std.mem.Allocator, resps: []const Response) !Server {
        if (resps.len == 0 or resps.len > max_reqs) return error.InvalidResponseCount;
        const addr = try iog.net.parseIp("127.0.0.1", 0);
        const server = try addr.listen(iog.get(), .{ .reuse_address = true });
        return .{ .alloc = alloc, .server = server, .resps = resps };
    }

    /// `init` over deep copies the server owns: for a caller whose steps are temporaries of a
    /// frame that returns before the server thread reads them.
    pub fn initOwned(alloc: std.mem.Allocator, steps: []const Step) !Server {
        if (steps.len == 0 or steps.len > max_reqs) return error.InvalidResponseCount;
        const owned = try dupSteps(alloc, steps);
        errdefer freeSteps(alloc, owned);
        const addr = try iog.net.parseIp("127.0.0.1", 0);
        const server = try addr.listen(iog.get(), .{ .reuse_address = true });
        errdefer server.deinit(iog.get());
        return .{
            .alloc = alloc,
            .server = server,
            .steps = owned,
            .owned_steps = owned,
        };
    }

    /// `initSeq` over deep copies the server owns (see `initOwned`). The PROV stub returns its
    /// server from a helper whose responses are temporaries; a borrowed pointer there read freed
    /// stack on Windows.
    pub fn initSeqOwned(alloc: std.mem.Allocator, resps: []const Response) !Server {
        if (resps.len == 0 or resps.len > max_reqs) return error.InvalidResponseCount;
        const owned = try dupResponses(alloc, resps);
        errdefer freeResponses(alloc, owned);
        const addr = try iog.net.parseIp("127.0.0.1", 0);
        const server = try addr.listen(iog.get(), .{ .reuse_address = true });
        errdefer server.deinit(iog.get());
        return .{
            .alloc = alloc,
            .server = server,
            .resps = owned,
            .owned_resps = owned,
        };
    }

    pub fn deinit(self: *Server) void {
        self.server.deinit(iog.get());
        if (self.owned_steps) |steps| freeSteps(self.alloc, steps);
        if (self.owned_resps) |resps| freeResponses(self.alloc, resps);
        self.* = undefined;
    }

    pub fn port(self: *const Server) u16 {
        return self.server.socket.address.getPort();
    }

    pub fn spawn(self: *Server) !std.Thread {
        return std.Thread.spawn(.{}, run, .{self});
    }

    pub fn join(self: *Server, thr: std.Thread) !void {
        self.stop.store(true, .release);
        // 0.17: Io.net's listen socket is an AFD handle on windows, so the 0.15
        // poll(2) readiness wait is gone and Server.accept blocks inside the
        // Io. That accept cannot be interrupted either: Group.cancel asserts
        // against an active awaiter and closing the listener trips
        // `unreachable` in netAcceptWindows. Unblock it instead by opening (and
        // immediately closing) a throwaway connection; run() ends on it because
        // it carries no request and `stop` is set (`isPoke`), so no request is
        // recorded and no failure is raised. A request a client sent before
        // this is accepted first and still served.
        var addr: std.Io.net.IpAddress = self.server.socket.address;
        if (addr.connect(iog.get(), .{ .mode = .stream })) |poke| {
            poke.close(iog.get());
        } else |_| {}
        thr.join();
        // The error is what the test reports; name it here too, because a
        // failure raised inside the server thread has no return trace.
        if (self.failure) |err| {
            std.debug.print("http_mock: the stub server failed with {s} after {d} request(s)\n", .{ @errorName(err), self.req_count });
            return err;
        }
    }

    pub fn request(self: *const Server, idx: usize) []const u8 {
        std.debug.assert(idx < self.req_count);
        return self.req_bufs[idx][0..self.req_lens[idx]];
    }

    pub fn requestAt(self: *const Server, idx: usize) []const u8 {
        return self.request(idx);
    }

    pub fn requestCount(self: *const Server) usize {
        return self.req_count;
    }

    pub fn urlAlloc(self: *const Server, alloc: std.mem.Allocator, path: []const u8) ![]u8 {
        return std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}{s}", .{ self.port(), path });
    }
};

/// The deep copies `init`/`initSeq` own, and their release. Every string a
/// scripted answer is made of (the status, each header, the body) and the two
/// list slices themselves are copied, so nothing the server thread reads can
/// point into a caller frame that has since gone.
fn dupResponse(alloc: std.mem.Allocator, resp: Response) !Response {
    const status = try alloc.dupe(u8, resp.status);
    errdefer alloc.free(status);
    const body = try alloc.dupe(u8, resp.body);
    errdefer alloc.free(body);
    const headers = try alloc.alloc([]const u8, resp.headers.len);
    var copied: usize = 0;
    errdefer {
        for (headers[0..copied]) |h| alloc.free(h);
        alloc.free(headers);
    }
    for (resp.headers, 0..) |hdr, i| {
        headers[i] = try alloc.dupe(u8, hdr);
        copied = i + 1;
    }
    return .{ .status = status, .headers = headers, .body = body };
}

fn freeResponse(alloc: std.mem.Allocator, resp: Response) void {
    alloc.free(resp.status);
    alloc.free(resp.body);
    for (resp.headers) |hdr| alloc.free(hdr);
    alloc.free(resp.headers);
}

fn dupResponses(alloc: std.mem.Allocator, resps: []const Response) ![]Response {
    const out = try alloc.alloc(Response, resps.len);
    var done: usize = 0;
    errdefer {
        for (out[0..done]) |resp| freeResponse(alloc, resp);
        alloc.free(out);
    }
    for (resps, 0..) |resp, i| {
        out[i] = try dupResponse(alloc, resp);
        done = i + 1;
    }
    return out;
}

fn freeResponses(alloc: std.mem.Allocator, resps: []Response) void {
    for (resps) |resp| freeResponse(alloc, resp);
    alloc.free(resps);
}

fn dupExpect(alloc: std.mem.Allocator, expect: Expect) !Expect {
    const method = try alloc.dupe(u8, expect.method);
    errdefer alloc.free(method);
    const target = try alloc.dupe(u8, expect.target);
    errdefer alloc.free(target);
    const host: ?[]const u8 = if (expect.host) |h| try alloc.dupe(u8, h) else null;
    return .{ .method = method, .target = target, .host = host };
}

fn freeExpect(alloc: std.mem.Allocator, expect: Expect) void {
    alloc.free(expect.method);
    alloc.free(expect.target);
    if (expect.host) |h| alloc.free(h);
}

fn dupSteps(alloc: std.mem.Allocator, steps: []const Step) ![]Step {
    const out = try alloc.alloc(Step, steps.len);
    var done: usize = 0;
    errdefer {
        for (out[0..done]) |step| {
            freeExpect(alloc, step.expect);
            freeResponse(alloc, step.resp);
        }
        alloc.free(out);
    }
    for (steps, 0..) |step, i| {
        const expect = try dupExpect(alloc, step.expect);
        out[i].expect = expect;
        out[i].resp = dupResponse(alloc, step.resp) catch |err| {
            freeExpect(alloc, expect);
            return err;
        };
        done = i + 1;
    }
    return out;
}

fn freeSteps(alloc: std.mem.Allocator, steps: []Step) void {
    for (steps) |step| {
        freeExpect(alloc, step.expect);
        freeResponse(alloc, step.resp);
    }
    alloc.free(steps);
}

/// Serves the scripted answers in order. `stop` does not end the loop by
/// itself: a request already on the wire when `join` set it is served, and
/// only a connection that carries no request (`join`'s poke, connected after
/// every real one, so accepted after them) ends it. Checking `stop` before
/// the accept dropped a pending request when the thread was slower than the
/// client, and checking it after the accept took that request for the poke.
fn run(self: *Server) void {
    if (self.steps.len != 0) {
        var i: usize = 0;
        while (i < self.steps.len) : (i += 1) {
            var conn = self.server.accept(iog.get()) catch |err| {
                self.failure = err;
                return;
            };
            defer conn.close(iog.get());
            var rbuf: [8192]u8 = undefined;
            var r = conn.reader(iog.get(), &rbuf);

            const len = readRequest(&r.interface, self.req_bufs[i][0..]) catch |err| {
                self.failure = err;
                return;
            };
            if (isPoke(self, len)) return;
            self.req_lens[i] = len;
            self.req_count = i + 1;

            if (!matchesExpect(self.req_bufs[i][0..self.req_lens[i]], self.steps[i].expect)) {
                self.failure = error.UnexpectedRequest;
                return;
            }
            writeResponse(self.alloc, conn, self.steps[i].resp) catch |err| {
                self.failure = err;
                return;
            };
        }
        return;
    }

    for (self.resps, 0..) |resp, i| {
        var conn = self.server.accept(iog.get()) catch |err| {
            self.failure = err;
            return;
        };
        defer conn.close(iog.get());
        var rbuf: [8192]u8 = undefined;
        var r = conn.reader(iog.get(), &rbuf);

        const len = readRequest(&r.interface, self.req_bufs[i][0..]) catch |err| {
            self.failure = err;
            return;
        };
        if (isPoke(self, len)) return;
        self.req_lens[i] = len;
        self.req_count = i + 1;
        writeResponse(self.alloc, conn, resp) catch |err| {
            self.failure = err;
            return;
        };
    }
}

/// Whether a connection that carried `len` bytes of request is `join`'s poke:
/// it is made after `stop` is set and closes without sending anything.
fn isPoke(self: *Server, len: usize) bool {
    return len == 0 and self.stop.load(.acquire);
}

/// Read lines into `buf` up to and including the blank line that ends an
/// HTTP header block. 0.17: Io.Reader.readSliceShort only returns short on
/// EOF, so the header terminator has to be found explicitly.
fn readHead(r: *std.Io.Reader, buf: []u8) !usize {
    var off: usize = 0;
    while (off + 2 <= buf.len) {
        const line = r.takeDelimiterInclusive('\n') catch |err| switch (err) {
            error.EndOfStream => return off,
            else => return err,
        };
        const n = @min(line.len, buf.len - off);
        @memcpy(buf[off .. off + n], line[0..n]);
        off += n;
        if (line.len == 2 and line[0] == '\r') return off; // blank line ends the headers
    }
    return off;
}

/// Read a request: its head, then `content-length` bytes of body. A captured
/// request is what a test diffs, and a body it never read is a body it cannot
/// compare.
fn readRequest(r: *std.Io.Reader, buf: []u8) !usize {
    return readMessage(r, buf);
}

fn readResponse(r: *std.Io.Reader, buf: []u8) !usize {
    return readMessage(r, buf);
}

/// Read a head block and the body its `content-length` announces into `buf`.
///
/// A body longer than `buf` is still read to its end, and the bytes past `buf`
/// are dropped. Windows resets a socket closed with bytes unread, and the reset
/// throws away the reply the client has not read yet: a chat request that
/// carries the whole Hub tool list (P09-WIRE) is longer than one capture.
fn readMessage(r: *std.Io.Reader, buf: []u8) !usize {
    const n = try readHead(r, buf);
    const body_len = if (header(buf[0..n], "content-length")) |raw_len|
        std.fmt.parseInt(usize, raw_len, 10) catch return error.InvalidContentLength
    else
        0;
    var off = n;
    const want = @min(buf.len, n + body_len);
    while (off < want) {
        const got = try r.readSliceShort(buf[off..want]);
        if (got == 0) break;
        off += got;
    }
    var rest = n + body_len - off;
    while (rest > 0) {
        const got = try r.discardShort(rest);
        if (got == 0) break;
        rest -= got;
    }
    return off;
}

pub fn requestLine(raw: []const u8) ?[]const u8 {
    const end = std.mem.indexOf(u8, raw, "\r\n") orelse return null;
    return raw[0..end];
}

/// Every value the request carries for the header `name`, in wire order.
///
/// A header can be on the wire more than once, so a test that requires exactly
/// one reads the whole list rather than the first match: `header` above cannot
/// tell one `User-Agent` from two.
pub fn headerValues(alloc: std.mem.Allocator, raw: []const u8, name: []const u8) ![][]const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer out.deinit(alloc);
    const head = raw[0 .. std.mem.indexOf(u8, raw, "\r\n\r\n") orelse raw.len];
    var it = std.mem.splitSequence(u8, head, "\r\n");
    while (it.next()) |line| {
        const sep = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..sep], " \t"), name)) continue;
        try out.append(alloc, std.mem.trim(u8, line[sep + 1 ..], " \t"));
    }
    return out.toOwnedSlice(alloc);
}

pub fn header(raw: []const u8, name: []const u8) ?[]const u8 {
    const line_end = std.mem.indexOf(u8, raw, "\r\n") orelse return null;
    var pos = line_end + 2;
    while (pos <= raw.len) {
        const end = std.mem.indexOfPos(u8, raw, pos, "\r\n") orelse return null;
        if (end == pos) return null;
        const line = raw[pos..end];
        if (std.mem.indexOfScalar(u8, line, ':')) |sep| {
            const got_name = std.mem.trim(u8, line[0..sep], " \t");
            const got_val = std.mem.trim(u8, line[sep + 1 ..], " \t");
            if (std.ascii.eqlIgnoreCase(got_name, name)) return got_val;
        }
        pos = end + 2;
    }
    return null;
}

fn matchesExpect(raw: []const u8, exp: Expect) bool {
    const line = requestLine(raw) orelse return false;
    var it = std.mem.tokenizeScalar(u8, line, ' ');
    const method = it.next() orelse return false;
    const target = it.next() orelse return false;
    const ver = it.next() orelse return false;
    if (it.next() != null) return false;
    if (!std.mem.eql(u8, exp.method, "*") and !std.mem.eql(u8, method, exp.method)) return false;
    if (!std.mem.eql(u8, exp.target, "*") and !std.mem.eql(u8, target, exp.target)) return false;
    if (!std.mem.eql(u8, ver, "HTTP/1.1")) return false;
    if (exp.host) |host| {
        const got_host = header(raw, "host") orelse return false;
        if (!std.mem.eql(u8, got_host, host)) return false;
    }
    return true;
}

fn writeResponse(alloc: std.mem.Allocator, stream: std.Io.net.Stream, resp: Response) !void {
    var wbuf: [4096]u8 = undefined;
    var w = stream.writer(iog.get(), &wbuf);
    const prefix = try std.fmt.allocPrint(alloc, "HTTP/1.1 {s}\r\n", .{resp.status});
    defer alloc.free(prefix);
    try w.interface.writeAll(prefix);
    try w.interface.flush();
    var saw_len = false;
    for (resp.headers) |hdr| {
        if (std.ascii.startsWithIgnoreCase(hdr, "content-length:")) saw_len = true;
        try w.interface.writeAll(hdr);
        try w.interface.writeAll("\r\n");
        try w.interface.flush();
    }
    if (!saw_len) {
        const len = try std.fmt.allocPrint(alloc, "Content-Length: {d}\r\n", .{resp.body.len});
        defer alloc.free(len);
        try w.interface.writeAll(len);
        try w.interface.flush();
    }
    try w.interface.writeAll("\r\n");
    try w.interface.writeAll(resp.body);
    try w.interface.flush();
}

test "http mock captures ordered requests and returns scripted responses" {
    var server = try Server.init(std.testing.allocator, &.{
        .{
            .expect = .{
                .method = "GET",
                .target = "/health",
                .host = "127.0.0.1",
            },
            .resp = .{
                .status = "302 Found",
                .headers = &.{"Location: /ready"},
            },
        },
        .{
            .expect = .{
                .method = "GET",
                .target = "/ready",
                .host = "127.0.0.1",
            },
            .resp = .{
                .status = "201 Created",
                .headers = &.{"Content-Type: text/plain"},
                .body = "ok",
            },
        },
    });
    defer server.deinit();

    const thr = try server.spawn();

    var addr = try iog.net.parseIp("127.0.0.1", server.port());
    const s0 = try addr.connect(iog.get(), .{ .mode = .stream });
    defer s0.close(iog.get());
    var w0buf: [256]u8 = undefined;
    var w0 = s0.writer(iog.get(), &w0buf);
    try w0.interface.writeAll(
        "GET /health HTTP/1.1\r\n" ++
            "Host: 127.0.0.1\r\n" ++
            "Connection: close\r\n" ++
            "\r\n",
    );
    try w0.interface.flush();

    var buf: [128]u8 = undefined;
    var r0buf: [256]u8 = undefined;
    var r0 = s0.reader(iog.get(), &r0buf);
    const got = try readResponse(&r0.interface, buf[0..]);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..got], "HTTP/1.1 302 Found") != null);

    var addr2 = try iog.net.parseIp("127.0.0.1", server.port());
    const s1 = try addr2.connect(iog.get(), .{ .mode = .stream });
    defer s1.close(iog.get());
    var w1buf: [256]u8 = undefined;
    var w1 = s1.writer(iog.get(), &w1buf);
    try w1.interface.writeAll(
        "GET /ready HTTP/1.1\r\n" ++
            "Host: 127.0.0.1\r\n" ++
            "Connection: close\r\n" ++
            "\r\n",
    );
    try w1.interface.flush();

    var r1buf: [256]u8 = undefined;
    var r1 = s1.reader(iog.get(), &r1buf);
    const got2 = try readResponse(&r1.interface, buf[0..]);
    try server.join(thr);

    try std.testing.expectEqual(@as(usize, 2), server.requestCount());
    try std.testing.expectEqualStrings("GET /health HTTP/1.1", requestLine(server.request(0)).?);
    try std.testing.expectEqualStrings("127.0.0.1", header(server.request(0), "host").?);
    try std.testing.expectEqualStrings("GET /ready HTTP/1.1", requestLine(server.request(1)).?);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..got2], "HTTP/1.1 201 Created") != null);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..got2], "ok") != null);
}

test "http mock reads a body longer than its capture before it answers" {
    // Windows resets a socket closed with bytes still unread, and the reset
    // throws away the reply the client has not read yet. Linux keeps that
    // reply readable, so only a Windows run sees it fail: the client reads
    // after the server has closed.
    var server = try Server.initSeq(std.testing.allocator, &.{.{ .body = "ok" }});
    defer server.deinit();
    const thr = try server.spawn();

    var addr = try iog.net.parseIp("127.0.0.1", server.port());
    const s = try addr.connect(iog.get(), .{ .mode = .stream });
    defer s.close(iog.get());
    const body_len = Server.max_req_bytes * 2;
    var wbuf: [4096]u8 = undefined;
    var w = s.writer(iog.get(), &wbuf);
    try w.interface.print("POST /big HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: {d}\r\n\r\n", .{body_len});
    const chunk: [4096]u8 = @splat('x');
    var left: usize = body_len;
    while (left > 0) {
        const n = @min(left, chunk.len);
        try w.interface.writeAll(chunk[0..n]);
        left -= n;
    }
    try w.interface.flush();
    try server.join(thr);

    var buf: [256]u8 = undefined;
    var rbuf: [512]u8 = undefined;
    var r = s.reader(iog.get(), &rbuf);
    const got = try readResponse(&r.interface, buf[0..]);
    try std.testing.expect(std.mem.startsWith(u8, buf[0..got], "HTTP/1.1 200 OK"));
    try std.testing.expectEqualStrings("POST /big HTTP/1.1", requestLine(server.request(0)).?);
}

test "http mock answers a request sent before join stopped it" {
    // `join` sets `stop` and then wakes the accept with a throwaway
    // connection. A server thread that reached its first accept only after
    // that dropped the request already on the wire, and the client waited for
    // a reply nobody would send: the Windows hang of the test above, whose
    // 64 KiB body fits the loopback buffers before a slow thread runs. Here
    // `stop` is set before the thread starts, so the order is certain, and the
    // count is read before the reply, so a dropped request fails by name.
    var server = try Server.initSeq(std.testing.allocator, &.{.{ .body = "ok" }});
    defer server.deinit();
    var addr = try iog.net.parseIp("127.0.0.1", server.port());
    const s = try addr.connect(iog.get(), .{ .mode = .stream });
    defer s.close(iog.get());
    var wbuf: [256]u8 = undefined;
    var w = s.writer(iog.get(), &wbuf);
    try w.interface.writeAll("GET /early HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n");
    try w.interface.flush();
    server.stop.store(true, .release);
    const thr = try server.spawn();
    try server.join(thr);
    try std.testing.expectEqual(@as(usize, 1), server.requestCount());

    var buf: [256]u8 = undefined;
    var rbuf: [512]u8 = undefined;
    var r = s.reader(iog.get(), &rbuf);
    const got = try readResponse(&r.interface, buf[0..]);
    try std.testing.expect(std.mem.startsWith(u8, buf[0..got], "HTTP/1.1 200 OK"));
}

test "http mock serves sequential responses and captures each request" {
    const resps = [_]Response{
        .{
            .status = "302 Found",
            .headers = &.{"Location: /next"},
        },
        .{
            .status = "200 OK",
            .headers = &.{"Content-Type: text/plain"},
            .body = "done",
        },
    };
    var server = try Server.initSeq(std.testing.allocator, &resps);
    defer server.deinit();

    const thr = try server.spawn();

    var addr = try iog.net.parseIp("127.0.0.1", server.port());
    const s0 = try addr.connect(iog.get(), .{ .mode = .stream });
    defer s0.close(iog.get());
    var w0buf: [256]u8 = undefined;
    var w0 = s0.writer(iog.get(), &w0buf);
    try w0.interface.writeAll(
        "GET /start HTTP/1.1\r\n" ++
            "Host: 127.0.0.1\r\n" ++
            "\r\n",
    );
    try w0.interface.flush();
    var buf0: [256]u8 = undefined;
    var r0buf: [512]u8 = undefined;
    var r0 = s0.reader(iog.get(), &r0buf);
    const got0 = try readResponse(&r0.interface, buf0[0..]);

    var addr1 = try iog.net.parseIp("127.0.0.1", server.port());
    const s1 = try addr1.connect(iog.get(), .{ .mode = .stream });
    defer s1.close(iog.get());
    var w1buf: [256]u8 = undefined;
    var w1 = s1.writer(iog.get(), &w1buf);
    try w1.interface.writeAll(
        "GET /next HTTP/1.1\r\n" ++
            "Host: 127.0.0.1\r\n" ++
            "\r\n",
    );
    try w1.interface.flush();
    var buf1: [256]u8 = undefined;
    var r1buf: [512]u8 = undefined;
    var r1 = s1.reader(iog.get(), &r1buf);
    const got1 = try readResponse(&r1.interface, buf1[0..]);

    try server.join(thr);

    try std.testing.expectEqual(@as(usize, 2), server.requestCount());
    try std.testing.expect(std.mem.indexOf(u8, server.requestAt(0), "GET /start HTTP/1.1") != null);
    try std.testing.expect(std.mem.indexOf(u8, server.requestAt(1), "GET /next HTTP/1.1") != null);
    try std.testing.expect(std.mem.indexOf(u8, buf0[0..got0], "HTTP/1.1 302 Found") != null);
    try std.testing.expect(std.mem.indexOf(u8, buf1[0..got1], "HTTP/1.1 200 OK") != null);
    try std.testing.expect(std.mem.indexOf(u8, buf1[0..got1], "done") != null);
}
