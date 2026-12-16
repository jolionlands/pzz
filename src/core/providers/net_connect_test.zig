//! NET-1: the provider request path itself, not just the io seam.
//!
//! The connect deadline has to reach the request every provider makes through
//! `http_client.retryLoopWithPolicy`, and the failure has to come out as the
//! connection error PROV-6 prints, not as pi's request timeout.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const hc = @import("http_client.zig");
const net_connect = @import("net_connect.zig");
const auth_mod = @import("auth.zig");
const pi_http_error = @import("pi_http_error.zig");
const testing = std.testing;

/// Only the structural fields `retryLoopWithPolicy` consumes, as in
/// `c06_http_policy_test.zig`.
const Stream = struct {
    req: std.http.Client.Request = undefined,
    response: std.http.Client.Response = undefined,
    send_buf: [1024]u8 = undefined,
    transfer_buf: [16384]u8 = undefined,
    redir_buf: [0]u8 = .{},
};

fn rebuildUnsupported(_: *auth_mod.Result, _: std.mem.Allocator) anyerror!std.ArrayListUnmanaged(std.http.Header) {
    return error.UnexpectedAuthRefresh;
}

test "NET-1 the provider request path gives up on a connect at the deadline" {
    const io = iog.get();
    var hung = try net_connect.HungListener.init(io);
    defer hung.deinit(io);

    net_connect.setTimeout(300);
    defer net_connect.setTimeout(net_connect.default_connect_timeout_ms);

    const Probe = struct {
        done: std.atomic.Value(bool) = .init(false),
        port: u16,
        outcome: anyerror!void = error.Unexpected,
        elapsed_ns: i96 = 0,

        pub fn run(self: *@This()) void {
            const inner = iog.get();
            // page_allocator: an abandoned probe thread must not touch the
            // allocator the runner tears down when the deadline regresses.
            var http: std.http.Client = .{ .allocator = std.heap.page_allocator, .io = inner };
            defer http.deinit();
            var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer arena.deinit();
            const ar = arena.allocator();
            var auth: auth_mod.Result = .{
                .arena = std.heap.ArenaAllocator.init(std.heap.page_allocator),
                .auth = .{ .api_key = "loopback-only-key" },
            };
            defer auth.deinit();
            var headers: std.ArrayListUnmanaged(std.http.Header) = .empty;
            var sleeper: hc.RealSleeper = .{};
            var stream: Stream = .{};
            const url = std.fmt.allocPrint(ar, "http://127.0.0.1:{d}/v1/messages", .{self.port}) catch {
                self.outcome = error.OutOfMemory;
                return;
            };
            const uri = std.Uri.parse(url) catch {
                self.outcome = error.InvalidUri;
                return;
            };
            const started = std.Io.Clock.now(.awake, inner).nanoseconds;
            const result = hc.retryLoopWithPolicy(
                &stream, &http, uri, "{}", &headers, &auth,
                std.heap.page_allocator, .anthropic, null, true, ar, &sleeper,
                rebuildUnsupported, null, .{},
            );
            self.elapsed_ns = std.Io.Clock.now(.awake, inner).nanoseconds - started;
            self.outcome = if (result) |_| {} else |err| err;
        }
    };
    var probe: Probe = .{ .port = hung.port };
    var bounded = try net_connect.Bounded(Probe).start(&probe);
    try bounded.wait(3_000);

    // A connect that never completes is a connection error, so the user sees
    // `Connection error.` and PROV-6 adds `Could not reach <host>.`
    try testing.expectError(error.ConnectTimedOut, probe.outcome);
    try testing.expect(probe.elapsed_ns < 3 * std.time.ns_per_s);
    // No request is live after the failure: client.deinit() above asserts that.
    try testing.expectEqualStrings("Connection error.", pi_http_error.transportText(error.ConnectTimedOut, .request) orelse return error.TestUnexpectedResult);
    try testing.expectEqualStrings("terminated", pi_http_error.transportText(error.ConnectTimedOut, .stream) orelse return error.TestUnexpectedResult);
}

/// Reads one whole request, then resets the connection instead of answering:
/// what the client sees when the path to the hub drops while it waits for the
/// response head (a VPN switch, a Wi-Fi handover).
const ResetAfterRequest = struct {
    server: std.Io.net.Server,
    port: u16,

    fn init(io: std.Io) !ResetAfterRequest {
        const address = try std.Io.net.Ip4Address.parse("127.0.0.1", 0);
        const server = try (std.Io.net.IpAddress{ .ip4 = address }).listen(io, .{ .reuse_address = true });
        return .{ .server = server, .port = server.socket.address.ip4.port };
    }

    fn deinit(self: *ResetAfterRequest, io: std.Io) void {
        self.server.deinit(io);
    }

    fn serve(self: *ResetAfterRequest) anyerror!void {
        const io = iog.get();
        const conn = try self.server.accept(io);
        var rb: [4096]u8 = undefined;
        var reader = conn.reader(io, &rb);
        var len: usize = 0;
        while (true) {
            const line = try reader.interface.takeDelimiterInclusive('\n');
            if (std.ascii.startsWithIgnoreCase(line, "Content-Length:"))
                len = try std.fmt.parseInt(usize, std.mem.trim(u8, line[15..], " \r\n"), 10);
            if (std.mem.eql(u8, line, "\r\n")) break;
        }
        try reader.interface.discardAll(len);
        // An abortive close sends RST, not FIN: a FIN is `HttpConnectionClosing`,
        // which never reached the bare `ReadFailed` this test is about.
        if (builtin.os.tag == .windows) {
            net_connect.interruptSocket(conn.socket.handle);
        } else {
            const off: std.posix.linger = .{ .onoff = 1, .linger = 0 };
            try std.posix.setsockopt(conn.socket.handle, std.posix.SOL.SOCKET, std.posix.SO.LINGER, std.mem.asBytes(&off));
        }
        conn.close(io);
    }
};

test "NET-2 a connection reset while the head is awaited is a retryable connection error" {
    const io = iog.get();
    var peer = try ResetAfterRequest.init(io);
    defer peer.deinit(io);
    // A future, not a thread: cancelling it unblocks an `accept` that never
    // returns when the client fails before it connects.
    var server = try std.Io.concurrent(io, ResetAfterRequest.serve, .{&peer});
    var joined = false;
    defer if (!joined) server.cancel(io) catch {};

    const Probe = struct {
        done: std.atomic.Value(bool) = .init(false),
        port: u16,
        outcome: anyerror!void = error.Unexpected,

        pub fn run(self: *@This()) void {
            const inner = iog.get();
            var http: std.http.Client = .{ .allocator = std.heap.page_allocator, .io = inner };
            defer http.deinit();
            var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer arena.deinit();
            const ar = arena.allocator();
            var auth: auth_mod.Result = .{
                .arena = std.heap.ArenaAllocator.init(std.heap.page_allocator),
                .auth = .{ .api_key = "loopback-only-key" },
            };
            defer auth.deinit();
            var headers: std.ArrayListUnmanaged(std.http.Header) = .empty;
            var sleeper: hc.RealSleeper = .{};
            var stream: Stream = .{};
            const url = std.fmt.allocPrint(ar, "http://127.0.0.1:{d}/v1/chat/completions", .{self.port}) catch {
                self.outcome = error.OutOfMemory;
                return;
            };
            const uri = std.Uri.parse(url) catch {
                self.outcome = error.InvalidUri;
                return;
            };
            const result = hc.retryLoopWithPolicy(
                &stream, &http, uri, "{\"model\":\"m\"}", &headers, &auth,
                std.heap.page_allocator, .anthropic, null, true, ar, &sleeper,
                rebuildUnsupported, null, .{},
            );
            self.outcome = if (result) |_| {} else |err| err;
        }
    };
    var probe: Probe = .{ .port = peer.port };
    var bounded = try net_connect.Bounded(Probe).start(&probe);
    try bounded.wait(10_000);
    joined = true;
    // The peer finished its request and its reset; any failure of its own is
    // the test's failure, not the client's.
    try server.cancel(io);

    // The socket's own error, not the std client's bare `ReadFailed`: a bare
    // `ReadFailed` here was fatal (`runtime:provider_start:ReadFailed`) and the
    // agent stopped instead of retrying.
    try testing.expectError(error.ConnectionResetByPeer, probe.outcome);
    const err = if (probe.outcome) |_| unreachable else |e| e;
    try testing.expectEqualStrings("Connection error.", pi_http_error.transportText(err, .request) orelse return error.TestUnexpectedResult);
}

test "NET-2 a request failure with no socket cause keeps its bare name" {
    // TLS records and decoders fail with `ReadFailed` and no socket error; that
    // stays fatal (`pi_http_error.transportText` returns null for it).
    try testing.expectError(error.ReadFailed, @as(hc.SocketCause!void, hc.readCause(null)));
    try testing.expectError(error.WriteFailed, @as(hc.SocketCause!void, hc.writeCause(null)));
    try testing.expect(pi_http_error.transportText(error.ReadFailed, .request) == null);
}

test "NET-1 a provider endpoint that answers is untouched by the deadline" {
    const http_mock = @import("../../test/http_mock.zig");
    var replies = [_]http_mock.Response{.{ .status = "200 OK", .body = "ok" }};
    var mock = try http_mock.Server.initSeq(testing.allocator, &replies);
    defer mock.deinit();
    const thread = try mock.spawn();
    var joined = false;
    defer if (!joined) mock.join(thread) catch {};

    var http: std.http.Client = .{ .allocator = testing.allocator, .io = iog.get() };
    defer http.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    var auth: auth_mod.Result = .{
        .arena = std.heap.ArenaAllocator.init(testing.allocator),
        .auth = .{ .api_key = "loopback-only-key" },
    };
    defer auth.deinit();
    var headers: std.ArrayListUnmanaged(std.http.Header) = .empty;
    var sleeper: hc.RealSleeper = .{};
    var stream: Stream = .{};
    const url = try mock.urlAlloc(ar, "/v1/messages");
    try hc.retryLoopWithPolicy(
        &stream, &http, try std.Uri.parse(url), "{}", &headers, &auth,
        testing.allocator, .anthropic, null, true, ar, &sleeper,
        rebuildUnsupported, null, .{},
    );
    // The caller owns the live request after a successful head.
    defer stream.req.deinit();
    const reader = stream.response.reader(&stream.transfer_buf);
    const body = try reader.allocRemaining(ar, .limited(1024));
    try testing.expectEqualStrings("ok", body);
    mock.join(thread) catch {};
    joined = true;
    try testing.expectEqual(@as(usize, 1), mock.requestCount());
}
