const std = @import("std");
const iog = @import("iog");
const io = @import("io.zig");
const mock = @import("../../test/http_mock.zig");
const alloc = std.testing.allocator;

test "EHIO Http NO_PROXY matches domains ports IPv6 and lowercase precedence" {
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HTTP_PROXY", "http://127.0.0.1:1");
    try env.put("ALL_PROXY", "http://127.0.0.1:2");
    try env.put("NO_PROXY", "example.com:80, .internal [::1]:81");
    for ([_][]const u8{ "http://example.com/", "http://example.com:0/", "http://sub.example.com/", "http://a.internal/", "http://[::1]:81/" }) |url| {
        const result = try io.Http.proxyFor(alloc, url, &env);
        defer if (result) |value| alloc.free(value);
        try std.testing.expect(result == null);
    }
    const proxy = (try io.Http.proxyFor(alloc, "http://notexample.com/", &env)) orelse return error.TestUnexpectedResult;
    defer alloc.free(proxy);
    try std.testing.expectEqualStrings("http://127.0.0.1:1", proxy);
    try env.put("NO_PROXY", "*");
    try std.testing.expect((try io.Http.proxyFor(alloc, "http://elsewhere/", &env)) == null);
    // The Env.Map is case-insensitive on Windows, just like process.env there.
    try env.put("NO_PROXY", "");
    try env.put("no_proxy", "");
    try env.put("http_proxy", "localhost:7");
    const lower = (try io.Http.proxyFor(alloc, "http://elsewhere/", &env)) orelse return error.TestUnexpectedResult;
    defer alloc.free(lower);
    try std.testing.expectEqualStrings("http://localhost:7", lower);
}

test "EHIO Http NO_PROXY splits ECMAScript Unicode whitespace" {
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HTTP_PROXY", "http://127.0.0.1:1");
    for ([_][]const u8{
        "unrelated\u{a0}example.com\u{feff}other",
        "\u{2028}example.com\u{2029}",
        "other\u{3000}.example.com",
    }) |list| {
        try env.put("NO_PROXY", list);
        const proxy = try io.Http.proxyFor(alloc, "http://sub.example.com/", &env);
        defer if (proxy) |value| alloc.free(value);
        try std.testing.expect(proxy == null);
    }
}

test "EHIO Http NO_PROXY uses normalized WHATWG target hostnames" {
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HTTP_PROXY", "http://127.0.0.1:1");
    try env.put("NO_PROXY", "example.com 127.0.0.1 [::1]");
    for ([_][]const u8{
        "http://%65xample.com/",
        "http://EXAMPLE.com:80/",
        "http://127.1/",
        "http://0x7f000001/",
        "http://[0:0:0:0:0:0:0:1]/",
    }) |url| {
        const proxy = try io.Http.proxyFor(alloc, url, &env);
        defer if (proxy) |value| alloc.free(value);
        try std.testing.expect(proxy == null);
    }
    try std.testing.expectError(error.InvalidUrl, io.Http.proxyFor(alloc, "http://%00example.com/", &env));
}

test "EHIO Http real loopback POST bypasses proxy via NO_PROXY" {
    // This fixture consumes the POST body, unlike the existing GET-only mock.
    var server = try PostServer.init();
    defer server.server.deinit(iog.get());
    const thread = try std.Thread.spawn(.{}, PostServer.run, .{&server});
    var joined = false;
    defer if (!joined) server.join(thread);
    const url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/rpc", .{server.server.socket.address.getPort()});
    defer alloc.free(url);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HTTP_PROXY", "http://127.0.0.1:1");
    try env.put("NO_PROXY", "127.0.0.1");
    const result = try (io.Ports{ .offline = true, .phase = .runtime }).fetch(alloc, .{ .url = url, .method = .POST, .body = "{\"hello\":1}", .env = &env, .deadline_ms = 1000 });
    defer result.deinit(alloc);
    try std.testing.expectEqual(@as(u16, 201), result.status);
    try std.testing.expectEqualStrings("ok", result.body);
    server.join(thread);
    joined = true;
    try std.testing.expectEqualStrings("{\"hello\":1}", server.body[0..server.len]);
    if (server.failure) |err| return err;
}

const PostServer = struct {
    server: std.Io.net.Server,
    body: [128]u8 = undefined,
    len: usize = 0,
    failure: ?anyerror = null,
    stop: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    fn init() !@This() {
        return .{ .server = try (try iog.net.parseIp("127.0.0.1", 0)).listen(iog.get(), .{ .reuse_address = true }) };
    }
    fn run(self: *@This()) void {
        defer self.done.store(true, .release);
        self.serve() catch |err| { if (!self.stop.load(.acquire)) self.failure = err; };
    }
    fn join(self: *@This(), thread: std.Thread) void {
        self.stop.store(true, .release);
        if (!self.done.load(.acquire)) {
            var address = self.server.socket.address;
            const poke = address.connect(iog.get(), .{ .mode = .stream }) catch |err| @panic(@errorName(err));
            poke.close(iog.get());
        }
        thread.join();
    }
    fn serve(self: *@This()) !void {
        const conn = try self.server.accept(iog.get());
        defer conn.close(iog.get());
        if (self.stop.load(.acquire)) return;
        var buf: [4096]u8 = undefined;
        var reader = conn.reader(iog.get(), &buf);
        const r = &reader.interface;
        const line = try r.takeDelimiterInclusive('\n');
        if (!std.mem.eql(u8, line, "POST /rpc HTTP/1.1\r\n")) return error.BadMethod;
        var length: usize = 0;
        while (true) {
            const h = try r.takeDelimiterInclusive('\n');
            if (std.mem.eql(u8, h, "\r\n")) break;
            if (std.ascii.startsWithIgnoreCase(h, "content-length:")) length = try std.fmt.parseInt(usize, std.mem.trim(u8, h[15..], " \r\n"), 10);
        }
        if (length > self.body.len) return error.BodyTooLarge;
        try r.readSliceAll(self.body[0..length]);
        self.len = length;
        var wbuf: [256]u8 = undefined;
        var writer = conn.writer(iog.get(), &wbuf);
        try writer.interface.writeAll("HTTP/1.1 201 Created\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok");
        try writer.interface.flush();
    }
};

test "EHIO R4 Http cleanup before client connection is bounded" {
    var server = try PostServer.init();
    defer server.server.deinit(iog.get());
    const thread = try std.Thread.spawn(.{}, PostServer.run, .{&server});
    var joined = false;
    // The outer test owns a fallback even in the intentionally failing control.
    defer if (!joined) server.join(thread);
    try cleanupBeforeConnect(&server, thread, &joined, Rescue.spawn);
}
const Rescue = struct {
    fn run(address: std.Io.net.IpAddress) void {
        iog.sleepNs(250 * std.time.ns_per_ms) catch |e| @panic(@errorName(e));
        var addr = address;
        const poke = addr.connect(iog.get(), .{ .mode = .stream }) catch return;
        poke.close(iog.get());
    }
    fn spawn(address: std.Io.net.IpAddress) !std.Thread { return std.Thread.spawn(.{}, run, .{address}); }
};
fn cleanupBeforeConnect(server: *PostServer, thread: std.Thread, joined: *bool, spawn: *const fn (std.Io.net.IpAddress) anyerror!std.Thread) !void {
    errdefer if (!joined.*) {
        server.join(thread);
        joined.* = true;
    };
    const rescue = try spawn(server.server.socket.address);
    defer rescue.join();
    const start = std.Io.Clock.now(.awake, iog.get()).nanoseconds;
    server.join(thread);
    joined.* = true;
    const elapsed = std.Io.Clock.now(.awake, iog.get()).nanoseconds - start;
    try std.testing.expect(elapsed < 150 * std.time.ns_per_ms);
}

test "EHIO R5 Http rescue spawn failure joins the already running server" {
    var server = try PostServer.init();
    defer server.server.deinit(iog.get());
    const thread = try std.Thread.spawn(.{}, PostServer.run, .{&server});
    var joined = false;
    defer if (!joined) server.join(thread);
    const Fail = struct {
        fn spawn(_: std.Io.net.IpAddress) !std.Thread { return error.SystemResources; }
    };
    try std.testing.expectError(error.SystemResources, cleanupBeforeConnect(&server, thread, &joined, Fail.spawn));
    try std.testing.expect(joined);
    try std.testing.expect(server.done.load(.acquire));
}

test "EHIO Http redirect refusal and response body limit are named" {
    const resps = [_]mock.Response{ .{ .status = "302 Found", .headers = &.{"Location: /must-not-follow"} }, .{ .body = "123456" } };
    var server = try mock.Server.initSeq(alloc, &resps);
    defer server.deinit();
    const thread = try server.spawn();
    defer server.join(thread) catch |err| @panic(@errorName(err));
    const url = try server.urlAlloc(alloc, "/redirect");
    defer alloc.free(url);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try std.testing.expectError(error.RedirectRefused, (io.Ports{}).fetch(alloc, .{ .url = url, .env = &env }));
    try std.testing.expectError(error.BodyTooLarge, (io.Ports{}).fetch(alloc, .{ .url = url, .env = &env, .max_body = 5 }));
}

test "EHIO Http total deadline interrupts a blocked response head" {
    var server = try PostServer.init();
    defer server.server.deinit(iog.get());
    const Worker = struct {
        fn run(s: *PostServer) void {
            defer s.done.store(true, .release);
            const conn = s.server.accept(iog.get()) catch |err| { s.failure = err; return; };
            defer conn.close(iog.get());
            if (s.stop.load(.acquire)) return;
            iog.sleepNs(150 * std.time.ns_per_ms) catch |err| { s.failure = err; };
        }
    };
    const thread = try std.Thread.spawn(.{}, Worker.run, .{&server});
    defer server.join(thread);
    const url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/wait", .{server.server.socket.address.getPort()});
    defer alloc.free(url);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try std.testing.expectError(error.DeadlineExceeded, (io.Ports{}).fetch(alloc, .{ .url = url, .env = &env, .deadline_ms = 40 }));
}
