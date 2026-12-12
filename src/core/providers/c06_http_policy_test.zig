//! CORE06 Task3 shared HTTP retry-policy behavioral tests.
//! Import this file from the root test harness; no root registration is owned here.
const std = @import("std");
const iog = @import("iog");
const hc = @import("http_client.zig");
const pi_retry = @import("pi_retry.zig");
const auth_mod = @import("auth.zig");
const providers = @import("api.zig");
const mock_http = @import("../../test/http_mock.zig");
const testing = std.testing;

const Cancel = struct {
    cancel_poll: providers.CancelPoll = .{ .vt = &providers.CancelPoll.Bind(@This(), isCanceled).vt },
    canceled: bool = false,

    fn isCanceled(self: *@This()) bool {
        return self.canceled;
    }
};

const Sleeper = struct {
    delays: [16]u64 = undefined,
    len: usize = 0,
    cancel_on_sleep: ?*Cancel = null,

    pub fn sleep(self: *@This(), ms: u64) void {
        std.debug.assert(self.len < self.delays.len);
        self.delays[self.len] = ms;
        self.len += 1;
        if (self.cancel_on_sleep) |cancel| cancel.canceled = true;
    }
};

// Only the structural fields consumed by retryLoopWithPolicy/drainResponse.
// This is not a substitute retry loop or a mocked HTTP client.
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

const Cancellation = enum { none, before_request, during_sleep, delay_exceeded };

fn exercise(
    status: []const u8,
    count: ?u32,
    want_requests: usize,
    want_delays: []const u64,
    cancellation: Cancellation,
) !void {
    return exerciseHeaders(status, count, want_requests, want_delays, cancellation, &.{});
}

fn exerciseHeaders(
    status: []const u8,
    count: ?u32,
    want_requests: usize,
    want_delays: []const u64,
    cancellation: Cancellation,
    response_headers: []const []const u8,
) !void {
    // Spare responses allow a wrong implementation to finish instead of
    // hanging waiting for a reply. join() wakes an unused accept with a poke,
    // which the existing mock explicitly excludes from its recorded count.
    var replies: [16]mock_http.Response = undefined;
    for (&replies) |*reply| reply.* = .{ .status = status, .headers = response_headers, .body = "policy-response" };
    var mock = try mock_http.Server.initSeq(testing.allocator, &replies);
    defer mock.deinit();
    const thread = try mock.spawn();
    var joined = false;
    defer if (!joined) mock.join(thread) catch {};

    var http: std.http.Client = .{ .allocator = testing.allocator, .io = iog.get() };
    // An active request on any error/cancel path trips Client.deinit's assert;
    // the testing allocator also checks the client/arena allocations for leaks.
    defer http.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    var auth: auth_mod.Result = .{
        .arena = std.heap.ArenaAllocator.init(testing.allocator),
        .auth = .{ .api_key = "test-key" },
    };
    defer auth.deinit();
    var headers: std.ArrayListUnmanaged(std.http.Header) = .empty;
    try headers.append(ar, .{ .name = "x-policy-control", .value = "preserved" });
    const url = try mock.urlAlloc(ar, "/policy");
    var stream: Stream = .{};
    var cancel: Cancel = .{ .canceled = cancellation == .before_request };
    var sleeper: Sleeper = .{
        .cancel_on_sleep = if (cancellation == .during_sleep) &cancel else null,
    };
    var policy: hc.RequestPolicy = .{};
    if (count) |n| policy.max_retries = n;
    const result = hc.retryLoopWithPolicy(
        &stream, &http, try std.Uri.parse(url), "", &headers, &auth,
        testing.allocator, .openai, null, true, ar, &sleeper,
        rebuildUnsupported, &cancel.cancel_poll, policy,
    );
    if (result) |_| {
        // Success transfers the final live request to the caller. Verify its
        // body remains readable after retryLoopWithPolicy has returned, then
        // release it exactly once before the HTTP client is destroyed.
        defer stream.req.deinit();
        try testing.expect(cancellation == .none);
        const reader = stream.response.reader(&stream.transfer_buf);
        const body = try reader.allocRemaining(ar, .limited(1024));
        try testing.expectEqualStrings("policy-response", body);
        const code = try std.fmt.parseInt(u16, status[0..3], 10);
        try testing.expectEqual(code, @as(u16, @intFromEnum(stream.response.head.status)));
    } else |err| {
        // The loop owns cleanup on errors: deliberately do NOT deinit req.
        try testing.expect(cancellation != .none);
        try testing.expectEqual(if (cancellation == .delay_exceeded) @as(anyerror, error.ProviderRetryDelayExceeded) else error.Canceled, err);
    }

    // Set this first: join always joins even when reporting mock failure.
    joined = true;
    try mock.join(thread);
    try testing.expectEqual(want_requests, mock.requestCount());
    try testing.expectEqualSlices(u64, want_delays, sleeper.delays[0..sleeper.len]);
    for (0..mock.requestCount()) |i| {
        const request = mock.request(i);
        try testing.expectEqualStrings("POST /policy HTTP/1.1", mock_http.requestLine(request).?);
        try testing.expectEqualStrings("preserved", mock_http.header(request, "x-policy-control").?);
    }
}

test "c06 http policy: zero retries on 429 is one request and no sleeps" {
    try exercise("429 Too Many Requests", 0, 1, &.{}, .none);
}

test "c06 http policy: zero retries on 503 is one request and no sleeps" {
    try exercise("503 Service Unavailable", 0, 1, &.{}, .none);
}

test "c06 http policy: default 429 preserves four requests and native backoff" {
    try exercise("429 Too Many Requests", null, 4, &.{ 2000, 4000, 8000 }, .none);
}

test "c06 http policy: default 503 preserves four requests and native backoff" {
    try exercise("503 Service Unavailable", null, 4, &.{ 2000, 4000, 8000 }, .none);
}

test "c06 http policy: one retry override is two requests" {
    try exercise("429 Too Many Requests", 1, 2, &.{2000}, .none);
    try exercise("503 Service Unavailable", 1, 2, &.{2000}, .none);
}

test "c06 http policy: larger override crosses backoff cap without limiting retries" {
    try exercise("503 Service Unavailable", 7, 8, &.{ 2000, 4000, 8000, 16000, 32000, 60000, 60000 }, .none);
}

test "c06 http policy: max u32 budget remains cancellable" {
    try exercise("503 Service Unavailable", std.math.maxInt(u32), 1, &.{2000}, .during_sleep);
}

test "c06 http policy: 2xx never retries with zero or default policy" {
    try exercise("200 OK", 0, 1, &.{}, .none);
    try exercise("201 Created", null, 1, &.{}, .none);
}

test "c06 http policy: nonretryable 400 and nonOAuth 401 transfer final request" {
    try exercise("400 Bad Request", null, 1, &.{}, .none);
    try exercise("401 Unauthorized", null, 1, &.{}, .none);
}

test "c06 http policy: cancellation before request owns no request" {
    try exercise("503 Service Unavailable", null, 0, &.{}, .before_request);
}

test "c06 http policy: cancellation during recorded sleep releases retry request" {
    try exercise("503 Service Unavailable", null, 1, &.{2000}, .during_sleep);
}

test "PZZ retries respect the explicit Pi budget and server directions" {
    const previous = providers.start_interrupt;
    defer providers.start_interrupt = previous;
    providers.start_interrupt.provider_retry = .{ .max_retries = 2 };
    try exerciseHeaders("429 Busy", 0, 3, &.{ 23, 23 }, .none, &.{ "Retry-After: 2", "Retry-After-Ms: 23" });
    try exerciseHeaders("409 Conflict", 0, 3, &.{ 250, 250 }, .none, &.{"Retry-After: 0.25"});
    try exerciseHeaders("500 Busy", 3, 1, &.{}, .none, &.{"X-Should-Retry: false"});
    try exerciseHeaders("200 OK", 0, 1, &.{}, .none, &.{"X-Should-Retry: true"});
    try exerciseHeaders("503 Busy", 0, 1, &.{23}, .during_sleep, &.{"Retry-After-Ms: 23"});
    try exerciseHeaders("429 Busy", 0, 1, &.{}, .delay_exceeded, &.{"Retry-After: 61"});
    providers.start_interrupt.provider_retry.max_retries = 0;
    try exercise("429 Busy", 3, 1, &.{}, .none);
}

test "PZZ retries apply the server cap, priority and veto to HTTP dates" {
    const previous = providers.start_interrupt;
    defer providers.start_interrupt = previous;
    providers.start_interrupt.provider_retry = .{ .max_retries = 1 };
    const expired = "Retry-After: Sun, 06 Nov 1994 08:49:37 GMT";
    const distant = "rEtRy-AfTeR: Fri, 31 Dec 9999 23:59:59 GMT";
    try exerciseHeaders("429 Busy", 0, 2, &.{}, .none, &.{expired});
    try exerciseHeaders("503 Busy", 0, 1, &.{}, .delay_exceeded, &.{distant});
    try exerciseHeaders("503 Busy", 0, 1, &.{}, .delay_exceeded, &.{ "Retry-After-Ms: invalid", distant });
    try exerciseHeaders("429 Busy", 0, 2, &.{17}, .none, &.{ "Retry-After-Ms: 17", distant });
    try exerciseHeaders("503 Busy", 0, 1, &.{}, .none, &.{ distant, "X-Should-Retry: false" });
    providers.start_interrupt.provider_retry.max_retry_delay_ms = 0;
    try exerciseHeaders("429 Busy", 0, 2, &.{61000}, .none, &.{"Retry-After: 61"});
    try exerciseHeaders("429 Busy", 0, 2, &.{1}, .none, &.{distant});
    providers.start_interrupt.provider_retry.max_retries = 0;
    try exerciseHeaders("429 Busy", 3, 1, &.{}, .none, &.{distant});

    // Default native policy ignores server directions.
    providers.start_interrupt.provider_retry.max_retries = null;
    try exerciseHeaders("429 Busy", 1, 2, &.{2000}, .none, &.{distant});
}

test "PZZ retries compute HTTP dates relative to the wall clock in milliseconds" {
    const target = 784111777000;
    const dates = [_][]const u8{
        "Sun, 06 Nov 1994 08:49:37 GMT",
        "Sunday, 06-Nov-94 08:49:37 GMT",
        "Sun Nov  6 08:49:37 1994",
    };
    for (dates) |date| {
        try testing.expectEqual(@as(f64, 1234), pi_retry.serverDelayMs(null, date, target - 1234).?);
        try testing.expectEqual(@as(f64, 0), pi_retry.serverDelayMs(null, date, target).?);
        try testing.expectEqual(@as(f64, 0), pi_retry.serverDelayMs(null, date, target + 1).?);
    }
    try testing.expectEqual(@as(f64, 1000), pi_retry.serverDelayMs(null, "Tue, 29 Feb 2000 00:00:01 GMT", 951782400000).?);
    try testing.expectEqual(@as(f64, 1000), pi_retry.serverDelayMs(null, "Thursday, 01-Jan-70 00:00:01 GMT", 0).?);
    try testing.expectEqual(@as(f64, 250), pi_retry.serverDelayMs("NaN", "0.25", target).?);
    try testing.expectEqual(@as(f64, 2000), pi_retry.serverDelayMs(null, "2", target).?);
    try testing.expectEqual(@as(f64, 0), pi_retry.serverDelayMs("0", dates[0], target - 1000).?);
    try testing.expectEqual(@as(f64, 0), pi_retry.serverDelayMs(null, "-1", target).?);
}

test "PZZ retries ignore malformed delay hints and retain jitter" {
    const invalid = [_][]const u8{
        "",
        "later",
        "NaN",
        "Infinity",
        "1e400",
        "Sun, 06 Nov 1994",
        "Bog, 06 Nov 1994 08:49:37 GMT",
        "Sun, 06 Foo 1994 08:49:37 GMT",
        "Sun, 31 Apr 1994 08:49:37 GMT",
        "Sun, 29 Feb 2100 08:49:37 GMT",
        "Sun, 00 Nov 1994 08:49:37 GMT",
        "Sun, 06 Nov 19_4 08:49:37 GMT",
        "Sun, 06 Nov 1994 24:49:37 GMT",
        "Sun, 06 Nov 1994 08:60:37 GMT",
        "Sun, 06 Nov 1994 08:49:60 GMT",
        "Sun, 06 Nov 1994 08:49:37 PST",
        "Sun, 06 Nov 1994 08:49:37 GMT trailing",
        "Sunday, 06-Nov-94 08:49:37 UTC",
    };
    for (invalid) |value| {
        const delay = pi_retry.serverDelayMs("invalid", value, 0);
        try testing.expect(delay == null);
        const result = pi_retry.step(.{}, 1, .{ .status = 429, .server_delay_ms = delay }, &.{}, 0.5);
        try testing.expectEqual(@as(f64, 437.5), result.retry_after_ms);
    }
}
