//! Semantic transport gates for the source-backed scoped request controls.
const std = @import("std");
const iog = @import("iog");
const transport = @import("plugin_http.zig");
const plugin = @import("../core/tools/plugin.zig");
const tools = @import("../core/tools.zig");
const a = std.testing.allocator;
const Fixture = struct {
    server: std.Io.net.Server,
    responses: []const []const u8,
    stop: std.atomic.Value(bool) = .init(false),
    count: std.atomic.Value(usize) = .init(0),
    requests: std.ArrayList([]u8) = .empty,
    fn init(responses: []const []const u8) !Fixture {
        const address = try iog.net.parseIp("127.0.0.1", 0);
        return .{ .server = try address.listen(iog.get(), .{ .reuse_address = true }), .responses = responses };
    }
    fn run(self: *Fixture) void {
        while (!self.stop.load(.acquire)) {
            var conn = self.server.accept(iog.get()) catch return;
            defer conn.close(iog.get());
            if (self.stop.load(.acquire)) return;
            var buf: [4096]u8 = undefined;
            var reader = conn.reader(iog.get(), &buf);
            var head: std.ArrayList(u8) = .empty;
            defer head.deinit(a);
            while (true) {
                const line = reader.interface.takeDelimiterInclusive('\n') catch break;
                head.appendSlice(a, line) catch return;
                if (std.mem.eql(u8, line, "\r\n")) break;
            }
            const raw = head.toOwnedSlice(a) catch return;
            self.requests.append(a, raw) catch {
                a.free(raw);
                return;
            };
            const index = self.count.fetchAdd(1, .release);
            var out: [4096]u8 = undefined;
            var writer = conn.writer(iog.get(), &out);
            writer.interface.writeAll(self.responses[@min(index, self.responses.len - 1)]) catch continue;
            writer.interface.flush() catch continue;
        }
    }
    fn finish(self: *Fixture, thread: std.Thread) void {
        self.stop.store(true, .release);
        if (self.server.socket.address.connect(iog.get(), .{ .mode = .stream })) |poke| poke.close(iog.get()) else |_| {}
        thread.join();
        self.server.deinit(iog.get());
        for (self.requests.items) |raw| a.free(raw);
        self.requests.deinit(a);
    }
    fn url(self: *Fixture, host: []const u8, path: []const u8) ![]u8 {
        return std.fmt.allocPrint(a, "http://{s}:{d}{s}", .{ host, self.server.socket.address.getPort(), path });
    }
};
const ok = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok";
fn request(url: []const u8) plugin.Http.Request {
    return .{ .url = url, .headers = &.{}, .max_redirects = 2, .max_body = 1024, .timeout_ms = 1000 };
}

test "HTTP-FINAL HEAD dispatches genuine HEAD and reads no declared entity" {
    var fixture = try Fixture.init(&.{"HTTP/1.1 200 OK\r\nContent-Length: 999\r\nX-Head: owned\r\nConnection: close\r\n\r\n"});
    const thread = try std.Thread.spawn(.{}, Fixture.run, .{&fixture});
    defer fixture.finish(thread);
    const url = try fixture.url("127.0.0.1", "/head");
    defer a.free(url);
    var req = request(url);
    req.method = .head;
    var client: transport.Client = .{};
    const reply = try client.http.fetch(a, req, null);
    defer reply.deinit(a);
    try std.testing.expect(reply == .response);
    try std.testing.expectEqual(@as(u16, 200), reply.response.status);
    try std.testing.expectEqual(@as(usize, 0), reply.response.body.len);
    try std.testing.expectEqual(@as(?u64, 999), reply.response.content_length);
    try std.testing.expectEqual(@as(usize, 1), fixture.count.load(.acquire));
    try std.testing.expect(std.mem.startsWith(u8, fixture.requests.items[0], "HEAD /head HTTP/1.1\r\n"));
}

test "HTTP-FINAL manual redirect owns Location without dispatching another request" {
    var fixture = try Fixture.init(&.{"HTTP/1.1 302 Found\r\nlOcAtIoN: /next\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"});
    const thread = try std.Thread.spawn(.{}, Fixture.run, .{&fixture});
    var alive = true;
    defer if (alive) fixture.finish(thread);
    const url = try fixture.url("127.0.0.1", "/start");
    defer a.free(url);
    var req = request(url);
    req.redirect = .manual;
    req.max_redirects = 0;
    var client: transport.Client = .{};
    const reply = try client.http.fetch(a, req, null);
    defer reply.deinit(a);
    try std.testing.expect(reply == .response);
    try std.testing.expectEqual(@as(u16, 302), reply.response.status);
    try std.testing.expectEqual(@as(usize, 1), fixture.count.load(.acquire));
    fixture.finish(thread);
    alive = false;
    try std.testing.expectEqualStrings("/next", reply.response.header("LOCATION").?);
}

test "HTTP-FINAL explicit header budget admits large fields and more than 128 names" {
    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(a);
    try wire.appendSlice(a, "HTTP/1.1 200 OK\r\nX-Large: ");
    const big: [12000]u8 = @splat('x');
    try wire.appendSlice(a, &big);
    try wire.appendSlice(a, "\r\n");
    for (0..160) |index| {
        const line = try std.fmt.allocPrint(a, "X-{d}: v\r\n", .{index});
        defer a.free(line);
        try wire.appendSlice(a, line);
    }
    try wire.appendSlice(a, "Content-Length: 2\r\nConnection: close\r\n\r\nok");
    var fixture = try Fixture.init(&.{wire.items});
    const thread = try std.Thread.spawn(.{}, Fixture.run, .{&fixture});
    defer fixture.finish(thread);
    const url = try fixture.url("127.0.0.1", "/large-head");
    defer a.free(url);
    var req = request(url);
    req.max_header_bytes = 4 * 1024 * 1024;
    var client: transport.Client = .{};
    const reply = try client.http.fetch(a, req, null);
    defer reply.deinit(a);
    try std.testing.expect(reply == .response);
    try std.testing.expectEqual(@as(usize, big.len), reply.response.header("x-large").?.len);
    try std.testing.expect(reply.response.headers.len > 128);
    try std.testing.expectEqualStrings("v", reply.response.header("x-159").?);
}

test "HTTP-FINAL explicit proxy is used without resolving the target host" {
    var fixture = try Fixture.init(&.{ok});
    const thread = try std.Thread.spawn(.{}, Fixture.run, .{&fixture});
    defer fixture.finish(thread);
    const proxy = try fixture.url("127.0.0.1", "");
    defer a.free(proxy);
    var req = request("http://public-fixture.invalid/resource?x=1");
    req.proxy = proxy;
    var client: transport.Client = .{};
    const reply = try client.http.fetch(a, req, null);
    defer reply.deinit(a);
    try std.testing.expect(reply == .response);
    try std.testing.expectEqualStrings("ok", reply.response.body);
    try std.testing.expectEqual(@as(usize, 1), fixture.count.load(.acquire));
    try std.testing.expect(std.mem.startsWith(u8, fixture.requests.items[0], "GET http://public-fixture.invalid/resource?x=1 HTTP/1.1\r\n"));
}

test "HTTP-FINAL policy blocks private target before connecting and allowed range opts in" {
    var fixture = try Fixture.init(&.{ok});
    const thread = try std.Thread.spawn(.{}, Fixture.run, .{&fixture});
    defer fixture.finish(thread);
    const url = try fixture.url("127.0.0.1", "/policy");
    defer a.free(url);
    var req = request(url);
    req.proxy = "";
    req.remote_policy = .{};
    var client: transport.Client = .{};
    const denied = try client.http.fetch(a, req, null);
    defer denied.deinit(a);
    try std.testing.expect(denied == .failed);
    try std.testing.expectEqual(@as(usize, 0), fixture.count.load(.acquire));
    req.remote_policy = .{ .allow_ranges = &.{"127.0.0.0/8"} };
    const allowed = try client.http.fetch(a, req, null);
    defer allowed.deinit(a);
    try std.testing.expect(allowed == .response);
    try std.testing.expectEqual(@as(usize, 1), fixture.count.load(.acquire));
}
const Lookup = struct {
    calls: usize = 0,
    mixed: bool = false,
    fn resolve(raw: ?*anyopaque, alloc: std.mem.Allocator, hostname: []const u8, _: ?*tools.CancelSrc) ![]std.Io.net.IpAddress {
        const self: *Lookup = @ptrCast(@alignCast(raw.?));
        try std.testing.expectEqualStrings("public-fixture.invalid", hostname);
        self.calls += 1;
        const addresses = try alloc.alloc(std.Io.net.IpAddress, if (self.mixed) 2 else 1);
        errdefer alloc.free(addresses);
        addresses[0] = try iog.net.parseIp("127.0.0.1", 1); // URL port must win.
        if (self.mixed) addresses[1] = try iog.net.parseIp("10.1.2.3", 1);
        return addresses;
    }
};
test "HTTP-FINAL lookup binds validated addresses while URL retains port authority" {
    var fixture = try Fixture.init(&.{ok});
    const thread = try std.Thread.spawn(.{}, Fixture.run, .{&fixture});
    defer fixture.finish(thread);
    const url = try fixture.url("public-fixture.invalid", "/lookup");
    defer a.free(url);
    var lookup: Lookup = .{};
    var req = request(url);
    req.proxy = "";
    req.remote_policy = .{ .allow_ranges = &.{"127.0.0.0/8"}, .lookup = .{ .context = &lookup, .resolve_fn = Lookup.resolve } };
    var client: transport.Client = .{};
    const reply = try client.http.fetch(a, req, null);
    defer reply.deinit(a);
    try std.testing.expect(reply == .response);
    try std.testing.expectEqual(@as(usize, 1), lookup.calls);
    try std.testing.expectEqual(@as(usize, 1), fixture.count.load(.acquire));
    var headers = std.mem.splitScalar(u8, fixture.requests.items[0], '\n');
    var wire_host: ?[]const u8 = null;
    while (headers.next()) |line| if (std.mem.indexOfScalar(u8, line, ':')) |colon| {
        if (std.ascii.eqlIgnoreCase(line[0..colon], "host")) wire_host = std.mem.trim(u8, line[colon + 1 ..], " \r");
    };
    const authority = try std.fmt.allocPrint(a, "public-fixture.invalid:{d}", .{(try std.Uri.parse(url)).port.?});
    defer a.free(authority);
    try std.testing.expectEqualStrings(authority, wire_host orelse return error.MissingRequestHost);
}

test "HTTP-FINAL every lookup address is validated before any connection" {
    var fixture = try Fixture.init(&.{ok});
    const thread = try std.Thread.spawn(.{}, Fixture.run, .{&fixture});
    defer fixture.finish(thread);
    const url = try fixture.url("public-fixture.invalid", "/mixed");
    defer a.free(url);
    var lookup: Lookup = .{ .mixed = true };
    var req = request(url);
    req.proxy = "";
    req.remote_policy = .{ .allow_ranges = &.{"127.0.0.0/8"}, .lookup = .{ .context = &lookup, .resolve_fn = Lookup.resolve } };
    var client: transport.Client = .{};
    const reply = try client.http.fetch(a, req, null);
    defer reply.deinit(a);
    try std.testing.expect(reply == .failed);
    try std.testing.expectEqual(@as(usize, 1), lookup.calls);
    try std.testing.expectEqual(@as(usize, 0), fixture.count.load(.acquire));
}
const TlsStall = struct {
    server: std.Io.net.Server,
    stop: std.atomic.Value(bool) = .init(false),
    seen: std.atomic.Value(bool) = .init(false),
    fn run(self: *TlsStall) void {
        var conn = self.server.accept(iog.get()) catch return;
        defer conn.close(iog.get());
        if (self.stop.load(.acquire)) return;
        var buf: [4096]u8 = undefined;
        var reader = conn.reader(iog.get(), &buf);
        _ = reader.interface.takeByte() catch return;
        self.seen.store(true, .release);
        while (!self.stop.load(.acquire)) iog.sleepNs(5 * std.time.ns_per_ms) catch return;
    }
    fn finish(self: *TlsStall, thread: std.Thread) void {
        self.stop.store(true, .release);
        if (self.server.socket.address.connect(iog.get(), .{ .mode = .stream })) |poke| poke.close(iog.get()) else |_| {}
        thread.join();
        self.server.deinit(iog.get());
    }
};
test "HTTP-FINAL per request connect deadline overrides default during quiet TLS" {
    const address = try iog.net.parseIp("127.0.0.1", 0);
    var fixture: TlsStall = .{ .server = try address.listen(iog.get(), .{ .reuse_address = true }) };
    const thread = try std.Thread.spawn(.{}, TlsStall.run, .{&fixture});
    defer fixture.finish(thread);
    const url = try std.fmt.allocPrint(a, "https://127.0.0.1:{d}/quiet", .{fixture.server.socket.address.getPort()});
    defer a.free(url);
    var req = request(url);
    // Debug ClientHello preparation alone can exceed 250 ms. Keep the
    // request window distinct from both the default and total deadlines.
    req.timeout_ms = 7_000;
    req.connect_timeout_ms = 1_500;
    var client: transport.Client = .{ .connect_ms = 40 };
    const before = std.Io.Clock.now(.awake, iog.get()).nanoseconds;
    const reply = try client.http.fetch(a, req, null);
    defer reply.deinit(a);
    const elapsed = @divTrunc(std.Io.Clock.now(.awake, iog.get()).nanoseconds - before, std.time.ns_per_ms);
    try std.testing.expect(reply == .failed);
    try std.testing.expectEqual(plugin.Http.FailureReason.timeout, reply.failed.reason);
    try std.testing.expect(fixture.seen.load(.acquire));
    try std.testing.expect(elapsed >= 1_200 and elapsed < 3_500);
}

test "HTTP-FINAL redirect target validates every resolved address before another dispatch" {
    var fixture = try Fixture.init(&.{ok});
    const target = try fixture.url("public-fixture.invalid", "/second");
    defer a.free(target);
    const redirect = try std.fmt.allocPrint(a, "HTTP/1.1 302 Found\r\nLocation: {s}\r\nContent-Length: 999999\r\nConnection: close\r\n\r\n", .{target});
    defer a.free(redirect);
    fixture.responses = &.{ redirect, ok };
    const thread = try std.Thread.spawn(.{}, Fixture.run, .{&fixture});
    defer fixture.finish(thread);
    const url = try fixture.url("127.0.0.1", "/first");
    defer a.free(url);
    var lookup: Lookup = .{ .mixed = true };
    var req = request(url);
    req.proxy = "";
    req.remote_policy = .{ .allow_ranges = &.{"127.0.0.0/8"}, .lookup = .{ .context = &lookup, .resolve_fn = Lookup.resolve } };
    var client: transport.Client = .{};
    const reply = try client.http.fetch(a, req, null);
    defer reply.deinit(a);
    try std.testing.expect(reply == .failed);
    try std.testing.expectEqual(@as(usize, 1), lookup.calls);
    try std.testing.expectEqual(@as(usize, 1), fixture.count.load(.acquire));
}

test "HTTP-FINAL loopback exemption survives only redirects within the original origin" {
    var next = try Fixture.init(&.{ok});
    const next_thread = try std.Thread.spawn(.{}, Fixture.run, .{&next});
    defer next.finish(next_thread);
    const cross = try next.url("127.0.0.1", "/cross");
    defer a.free(cross);
    const redirect = try std.fmt.allocPrint(a, "HTTP/1.1 302 Found\r\nLocation: {s}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{cross});
    defer a.free(redirect);
    var first = try Fixture.init(&.{ "HTTP/1.1 302 Found\r\nLocation: /same\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", redirect });
    const first_thread = try std.Thread.spawn(.{}, Fixture.run, .{&first});
    defer first.finish(first_thread);
    const url = try first.url("127.0.0.1", "/start");
    defer a.free(url);
    var req = request(url);
    req.proxy = "";
    req.max_redirects = 3;
    req.remote_policy = .{ .allow_loopback = true };
    var client: transport.Client = .{};
    const reply = try client.http.fetch(a, req, null);
    defer reply.deinit(a);
    try std.testing.expect(reply == .failed);
    try std.testing.expectEqual(@as(usize, 2), first.count.load(.acquire));
    try std.testing.expect(std.mem.startsWith(u8, first.requests.items[1], "GET /same HTTP/1.1\r\n"));
    try std.testing.expectEqual(@as(usize, 0), next.count.load(.acquire));
}

test "HTTP-FINAL redirect error and exhausted follow limit never consume intermediate entities" {
    var fixture = try Fixture.init(&.{"HTTP/1.1 302 Found\r\nLocation: /forbidden\r\nContent-Length: 999999\r\nConnection: close\r\n\r\n"});
    const thread = try std.Thread.spawn(.{}, Fixture.run, .{&fixture});
    defer fixture.finish(thread);
    const url = try fixture.url("127.0.0.1", "/first");
    defer a.free(url);
    var req = request(url);
    req.proxy = "";
    var client: transport.Client = .{};
    for ([_]plugin.Http.Redirect{ .@"error", .follow }) |behavior| {
        req.redirect = behavior;
        req.max_redirects = 0;
        const reply = try client.http.fetch(a, req, null);
        defer reply.deinit(a);
        try std.testing.expect(reply == .failed);
        try std.testing.expectEqual(plugin.Http.FailureReason.network, reply.failed.reason);
    }
    try std.testing.expectEqual(@as(usize, 2), fixture.count.load(.acquire));
}

const QuietLookup = struct {
    cancel_src: tools.CancelSrc = .{ .vt = &tools.CancelSrc.Bind(@This(), isCanceled).vt },
    requested: std.atomic.Value(bool) = .init(false),
    entered: std.atomic.Value(bool) = .init(false),
    joined: std.atomic.Value(bool) = .init(false),
    cancel_when_entered: bool = false,
    fn isCanceled(self: *@This()) bool {
        return self.requested.load(.acquire);
    }
    fn resolve(raw: ?*anyopaque, _: std.mem.Allocator, _: []const u8, _: ?*tools.CancelSrc) ![]std.Io.net.IpAddress {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        defer self.joined.store(true, .release);
        self.entered.store(true, .release);
        if (self.cancel_when_entered) self.requested.store(true, .release);
        try std.Io.sleep(iog.get(), .fromSeconds(5), .awake);
        return error.UnexpectedLookupCompletion;
    }
};

test "HTTP-FINAL quiet DNS callbacks are canceled and joined for abort and total deadline" {
    for ([_]bool{ false, true }) |cancel| {
        var lookup: QuietLookup = .{ .cancel_when_entered = cancel };
        var req = request("http://public-fixture.invalid:1/dns");
        req.proxy = "";
        req.timeout_ms = 80;
        req.remote_policy = .{ .lookup = .{ .context = &lookup, .resolve_fn = QuietLookup.resolve } };
        var client: transport.Client = .{};
        const start = std.Io.Clock.now(.awake, iog.get());
        const reply = try client.http.fetch(a, req, if (cancel) &lookup.cancel_src else null);
        defer reply.deinit(a);
        try std.testing.expect(reply == .failed);
        try std.testing.expectEqual(if (cancel) plugin.Http.FailureReason.aborted else .timeout, reply.failed.reason);
        try std.testing.expect(lookup.entered.load(.acquire));
        try std.testing.expect(lookup.joined.load(.acquire));
        try std.testing.expect(std.Io.Clock.now(.awake, iog.get()).nanoseconds - start.nanoseconds < 2 * std.time.ns_per_s);
    }
}

test "HTTP-FINAL lookup failure never becomes an empty response and allocation failure propagates" {
    const FailedLookup = struct {
        oom: bool = false,
        calls: usize = 0,
        fn resolve(raw: ?*anyopaque, _: std.mem.Allocator, _: []const u8, _: ?*tools.CancelSrc) ![]std.Io.net.IpAddress {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.calls += 1;
            return if (self.oom) error.OutOfMemory else error.PublicLookupFailure;
        }
    };
    var lookup: FailedLookup = .{};
    var req = request("http://public-fixture.invalid:1/dns");
    req.proxy = "";
    req.remote_policy = .{ .lookup = .{ .context = &lookup, .resolve_fn = FailedLookup.resolve } };
    var client: transport.Client = .{};
    const reply = try client.http.fetch(a, req, null);
    defer reply.deinit(a);
    try std.testing.expect(reply == .failed);
    try std.testing.expectEqual(plugin.Http.FailureReason.network, reply.failed.reason);
    lookup.oom = true;
    try std.testing.expectError(error.OutOfMemory, client.http.fetch(a, req, null));
    try std.testing.expectEqual(@as(usize, 2), lookup.calls);
}
