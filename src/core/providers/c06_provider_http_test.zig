//! Task3 uses real loopback sockets and the production provider/retry loop.
//! The oracle covers P-HTTP15 + P-HTTP-EDGE8, not P-NET7/P-ABT6.
const std = @import("std");
const c = @import("openai_compat.zig");
const api = @import("api.zig");
const h = @import("pi_http_error.zig");
const pj = @import("../pi_stream_json.zig");
const errors = @import("../pi_errors.zig");
const mock_http = @import("../../test/http_mock.zig");
const oh = @import("ohsnap"){};
const t = std.testing;
const a = t.allocator;

/// The Pi 1.4.0 overflow oracle (`core06_overflow_140_reference.json`). Pi 1.4.0
/// moved the bodyless 400/413 pattern behind `provider === "cerebras"`, so the
/// frozen Pi 0.85.1 `contextOverflow` of the two bodyless-400 vectors is `false`
/// under Pi 1.4.0. The answer of Pi 1.4.0 for an error text is read from there;
/// the frozen 0.85.1 answer still gates every text Pi 1.4.0 leaves alone.
const overflow_140 = @embedFile("core06_overflow_140_reference.json");

/// The Pi 1.4.0 answer for the error text of a provider, or null when the Pi
/// 1.4.0 oracle does not classify that text.
fn overflow140(text: []const u8, provider: []const u8) !?bool {
    var parsed = try pj.parseStrict(a, overflow_140, .{ .max_bytes = 2 * 1024 * 1024, .max_depth = 128, .max_nodes = 200000, .max_work_bytes = 64 * 1024 * 1024 });
    defer parsed.deinit();
    for ((try field(parsed.value, "cases")).array) |item| {
        const case = item.object;
        const input = (case.get("input") orelse continue).object;
        const message = (input.get("message") orelse continue).object;
        const text140 = message.get("errorMessage") orelse continue;
        if (text140 != .string or !std.mem.eql(u8, text140.string, text)) continue;
        const provider140 = message.get("provider") orelse continue;
        if (provider140 != .string or !std.mem.eql(u8, provider140.string, provider)) continue;
        const output = (case.get("output") orelse continue).object;
        const flag_value = output.get("isContextOverflow") orelse continue;
        if (flag_value != .bool) continue;
        return flag_value.bool;
    }
    return null;
}

const Sleeper = struct {
    delays: [8]u64 = undefined,
    len: usize = 0,
    pub fn sleep(self: *@This(), delay: u64) void {
        std.debug.assert(self.len < self.delays.len);
        self.delays[self.len] = delay;
        self.len += 1;
    }
};

const Cancel = struct {
    cancel_poll: api.CancelPoll = .{ .vt = &api.CancelPoll.Bind(@This(), isCanceled).vt },
    fn isCanceled(_: *@This()) bool {
        return true;
    }
};

const Result = struct {
    text: []u8,
    err_text: ?[]u8 = null,
    errs: usize = 0,
    stops: usize = 0,
    stop: ?api.StopReason = null,
    requests: usize = 0,
    sleeper: Sleeper = .{},
    order: [8]u8 = undefined,
    order_len: usize = 0,
    fn record(self: *@This(), event: u8) void {
        std.debug.assert(self.order_len < self.order.len);
        self.order[self.order_len] = event;
        self.order_len += 1;
    }
    fn deinit(self: *@This()) void {
        a.free(self.text);
        if (self.err_text) |s| a.free(s);
    }
};

const Mode = enum { pi, native, responses };

fn runWithAllocator(alloc: std.mem.Allocator, response: mock_http.Response, mode: Mode, cancel: bool, abort: bool) !Result {
    // Four spare replies let wrong retry behavior terminate. join uses a poke
    // to wake unused accepts and excludes the poke from its request count.
    const replies: [4]mock_http.Response = @splat(response);
    var mock = try mock_http.Server.initSeq(a, &replies);
    defer mock.deinit();
    const thread = try mock.spawn();
    var joined = false;
    defer if (!joined) mock.join(thread) catch {};
    const base = try mock.urlAlloc(a, "/v1");
    defer a.free(base);
    var client = try c.Client.init(alloc, .{
        .dialect = if (mode == .responses) .responses else .chat_completions,
        .base_url = base,
        .api_key = "loopback-only",
        .pi = if (mode == .pi) .{ .id = "oracle-model", .provider = "oracle", .base_url = base, .context_window = 32000, .max_tokens = 4096 } else null,
    });
    defer client.deinit(); // Also asserts no request remains acquired on error.
    var canceled: Cancel = .{};
    if (cancel) client.cancel = &canceled.cancel_poll;
    var sleeper: Sleeper = .{};
    const stream = try client.startWithSleeper(.{ .model = "oracle-model", .msgs = &.{.{ .role = .user, .parts = &.{.{ .text = "go" }} }} }, &sleeper);
    defer stream.deinit();
    if (abort) stream.aborter().?.abort();
    var text: std.ArrayListUnmanaged(u8) = .empty;
    defer text.deinit(a);
    var result: Result = .{ .text = undefined };
    errdefer if (result.err_text) |s| a.free(s);
    while (try stream.next()) |ev| switch (ev) {
        .text => |s| {
            result.record('t');
            try text.appendSlice(a, s);
        },
        .err => |s| {
            result.record('e');
            result.errs += 1;
            if (result.err_text == null) result.err_text = try a.dupe(u8, s);
        },
        .stop => |s| {
            result.record('s');
            result.stops += 1;
            result.stop = s.reason;
        },
        else => return error.UnexpectedEvent,
    };
    try t.expect((try stream.next()) == null);
    joined = true;
    try mock.join(thread);
    result.requests = mock.requestCount();
    result.sleeper = sleeper;
    result.text = try text.toOwnedSlice(a);
    return result;
}

fn run(response: mock_http.Response, mode: Mode) !Result {
    return runWithAllocator(a, response, mode, false, false);
}

fn refuse(expected: anyerror, response: mock_http.Response) !void {
    if (run(response, .pi)) |success| {
        var result = success;
        result.deinit();
        return error.TestExpectedError;
    } else |err| try t.expectEqual(expected, err);
}

fn field(v: pj.Value, name: []const u8) !pj.Value {
    if (v != .object) return error.BadFixture;
    return v.object.get(name) orelse error.BadFixture;
}
fn str(v: pj.Value) ![]const u8 {
    if (v != .string) return error.BadFixture;
    return v.string;
}
fn boolean(v: pj.Value) !bool {
    if (v != .bool) return error.BadFixture;
    return v.bool;
}

fn equalUnits(expected: []const u8, actual: []const u8) !void {
    const want = try std.unicode.wtf8ToWtf16LeAlloc(a, expected);
    defer a.free(want);
    const got = try std.unicode.wtf8ToWtf16LeAlloc(a, actual);
    defer a.free(got);
    try t.expectEqualSlices(u16, want, got);
}

fn replay(v: pj.Value) !void {
    const input = (try field(v, "input")).object;
    const script = (try field(try field(v, "input"), "scripts")).array[0];
    const code: u16 = @intFromFloat((try field(script, "status")).number);
    const status = try std.fmt.allocPrint(a, "{d} Fixture", .{code});
    defer a.free(status);
    const content_type = if (script.object.get("contentType")) |ct| try str(ct) else "text/plain";
    const header = try std.fmt.allocPrint(a, "Content-Type: {s}", .{content_type});
    defer a.free(header);
    try t.expectEqualStrings("utf8", try str(try field(script, "wireBodyEncoding")));
    var got = try run(.{ .status = status, .headers = &.{header}, .body = try str(try field(script, "wireBody")) }, .pi);
    defer got.deinit();
    const output = try field(v, "output");
    const expected = try str(try field(try field(output, "message"), "errorMessage"));
    try equalUnits(expected, got.err_text orelse return error.MissingError);
    try t.expectEqual(@as(usize, 1), got.errs);
    try t.expectEqual(@as(usize, 1), got.stops);
    try t.expectEqual(api.StopReason.err, got.stop.?);
    try t.expectEqualStrings("es", got.order[0..got.order_len]);
    try t.expectEqual(@as(usize, 1), got.requests);
    try t.expectEqual(@as(usize, 0), got.sleeper.len);
    try t.expectEqual(try boolean(try field(output, "retryable")), errors.isRetryable(got.err_text.?));
    // Pi 1.4.0 is the ported behaviour: its answer for the error text replaces the
    // frozen Pi 0.85.1 one where the two differ, and the frozen answer still
    // gates every other text.
    const provider = (try field(input.get("model") orelse return error.BadFixture, "provider")).string;
    const want_overflow = (try overflow140(got.err_text.?, provider)) orelse (try boolean(try field(output, "contextOverflow")));
    try t.expectEqual(want_overflow, errors.isContextOverflow("error", got.err_text.?, 0, 0, 0, 32000));
}

test "C06 provider HTTP frozen text and classification 23 vectors" {
    // Parse the WHOLE frozen document with strict JS values, including all
    // HTTP edge cases and lone UTF16 units. No std.json prefix truncation.
    var parsed = try pj.parseStrict(a, @embedFile("core06b_provider_reference.json"), .{ .max_bytes = 2 * 1024 * 1024, .max_depth = 128, .max_nodes = 200000, .max_work_bytes = 64 * 1024 * 1024 });
    defer parsed.deinit();
    var count: usize = 0;
    var mismatches: usize = 0;
    for ((try field(parsed.value, "cases")).array) |v| {
        const group = try str(try field(v, "group"));
        if (!std.mem.eql(u8, group, "P-HTTP") and !std.mem.eql(u8, group, "P-HTTP-EDGE")) continue;
        count += 1;
        replay(v) catch |err| {
            mismatches += 1;
            std.debug.print("HTTP vector {s}: {s}\n", .{ try str(try field(v, "id")), @errorName(err) });
        };
    }
    std.debug.print("HTTP frozen vectors: {d}, mismatches: {d}\n", .{ count, mismatches });
    try t.expectEqual(@as(usize, 23), count);
    try t.expectEqual(@as(usize, 0), mismatches);
}

test "C06 provider HTTP Pi single request native retries without sleeps" {
    for ([_][]const u8{ "429 Too Many Requests", "503 Service Unavailable" }) |status| {
        var pi = try run(.{ .status = status, .body = "busy" }, .pi);
        defer pi.deinit();
        try t.expectEqual(@as(usize, 1), pi.requests);
        try t.expectEqual(@as(usize, 0), pi.sleeper.len);
        var native = try run(.{ .status = status, .body = "busy" }, .native);
        defer native.deinit();
        try t.expectEqual(@as(usize, 4), native.requests);
        try t.expectEqualSlices(u64, &.{ 2000, 4000, 8000 }, native.sleeper.delays[0..native.sleeper.len]);
        // Native formatter remains its original space-separated full text.
        const want = try std.fmt.allocPrint(a, "{s} busy", .{status[0..3]});
        defer a.free(want);
        try t.expectEqualStrings(want, native.err_text.?);
    }
    var responses = try run(.{ .status = "503 Service Unavailable", .body = "busy" }, .responses);
    defer responses.deinit();
    try t.expectEqual(@as(usize, 4), responses.requests);
    try t.expectEqualSlices(u64, &.{ 2000, 4000, 8000 }, responses.sleeper.delays[0..responses.sleeper.len]);
    try t.expectEqualStrings("503 busy", responses.err_text.?);
}

test "C06 provider HTTP all 2xx includes 201 SSE and 204 stopless" {
    var created = try run(.{ .status = "201 Created", .headers = &.{"Content-Type: text/event-stream"}, .body = "data: {\"choices\":[{\"delta\":{\"content\":\"hi\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n" }, .pi);
    defer created.deinit();
    try t.expectEqualStrings("hi", created.text);
    try t.expectEqual(@as(usize, 0), created.errs);
    try t.expectEqual(@as(usize, 1), created.stops);
    try t.expectEqual(api.StopReason.done, created.stop.?);
    const summary = try std.fmt.allocPrint(a, "text={s} err={d} stop={d}:{s}", .{ created.text, created.errs, created.stops, @tagName(created.stop.?) });
    defer a.free(summary);
    try oh.snap(@src(),
        \\[]u8
        \\  "text=hi err=0 stop=1:done"
    ).expectEqual(summary);
    var empty = try run(.{ .status = "204 No Content" }, .pi);
    defer empty.deinit();
    try t.expectEqualStrings(errors.stream_ended_without_finish, empty.err_text.?);
    try t.expectEqual(@as(usize, 1), empty.errs);
    try t.expectEqual(@as(usize, 1), empty.stops);
    try t.expectEqual(api.StopReason.err, empty.stop.?);
    var native = try run(.{ .status = "201 Created", .body = "native" }, .native);
    defer native.deinit();
    try t.expectEqualStrings("201 native", native.err_text.?);
}

test "C06 provider HTTP classification sees raw metadata Unicode and quota exclusion" {
    const cases = [_]struct { []const u8, bool, bool }{
        .{ "{\"error\":{\"message\":\"busy\",\"metadata\":{\"raw\":\"insufficient_quota 503 rate limit sk-secret-abcdefghijklmnopqrstuvwxyz\"}}}", false, false },
        .{ "{\"error\":{\"message\":\"bad\",\"metadata\":{\"raw\":\"maximum context length exceeded\"}}}", false, true },
        .{ "{\"error\":{\"message\":\"bad\",\"metadata\":{\"raw\":[1e400,null,-1e400,\"\\ud800\"]}}}", false, false },
    };
    for (cases) |case| {
        var got = try run(.{ .status = "400 Bad Request", .body = case[0] }, .pi);
        defer got.deinit();
        const expected = try h.formatStatus(a, 400, case[0]);
        defer a.free(expected);
        try equalUnits(expected, got.err_text.?);
        try t.expectEqual(case[1], errors.isRetryable(got.err_text.?));
        try t.expectEqual(case[2], errors.isOverflowText(got.err_text.?));
    }
}

test "C06 provider HTTP bounded decompression exactly 1 MiB and overflow" {
    const body = try a.alloc(u8, h.max_body_bytes + 1);
    defer a.free(body);
    @memset(body, 'x');
    var exact = try run(.{ .status = "400 Bad Request", .body = body[0..h.max_body_bytes] }, .pi);
    defer exact.deinit();
    try t.expectEqual(@as(usize, h.max_body_bytes + 4), exact.err_text.?.len);
    try t.expectEqualStrings("400 ", exact.err_text.?[0..4]);
    var compressed = try run(.{ .status = "400 Bad Request", .headers = &.{"Content-Encoding: gzip"}, .body = gzip_at_limit }, .pi);
    defer compressed.deinit();
    try t.expectEqualStrings(exact.err_text.?, compressed.err_text.?);
    try refuse(error.ErrorBodyTooLarge, .{ .status = "400 Bad Request", .body = body });
    try refuse(error.ErrorBodyTooLarge, .{ .status = "400 Bad Request", .headers = &.{"Content-Encoding: gzip"}, .body = gzip_over_limit });
}

test "C06 provider HTTP fatal body coercion read and cancel remain distinct" {
    try refuse(error.PiRawMetadataTypeError, .{ .status = "400 Bad Request", .body = "{\"error\":{\"metadata\":{\"raw\":{\"toString\":0}}}}" });
    try refuse(error.ReadFailed, .{ .status = "400 Bad Request", .headers = &.{"Content-Length: 100"}, .body = "short" });
    try refuse(error.ReadFailed, .{ .status = "400 Bad Request", .headers = &.{"Content-Encoding: gzip"}, .body = "broken" });
    try refuse(error.ReadFailed, .{ .status = "400 Bad Request", .headers = &.{ "Content-Encoding: gzip", "Content-Length: 2000" }, .body = gzip_at_limit });
    try refuse(error.ReadFailed, .{ .status = "400 Bad Request", .headers = &.{"Transfer-Encoding: chunked"}, .body = "1\r\nx" });
    try t.expectError(error.Canceled, runWithAllocator(a, .{}, .pi, true, false));
    var aborted = try runWithAllocator(a, .{ .headers = &.{"Content-Type: text/event-stream"}, .body = "data: [DONE]\n\n" }, .pi, false, true);
    defer aborted.deinit();
    try t.expectEqual(@as(usize, 0), aborted.errs);
    try t.expectEqual(@as(usize, 0), aborted.stops);
    for ([_]anyerror{ error.OutOfMemory, error.ErrorBodyTooLarge, error.LimitExceeded, error.PiRawMetadataTypeError, error.Canceled }) |err| {
        try t.expect(h.transportText(err, .request) == null);
        try t.expect(h.transportText(err, .stream) == null);
    }
}

fn allocationSweep(alloc: std.mem.Allocator) !void {
    var result = try runWithAllocator(alloc, .{ .status = "400 Bad Request", .body = "{\"error\":{\"message\":\"bad\",\"metadata\":{\"raw\":\"upstream \\\"busy\\\"\"}}}" }, .pi, false, false);
    defer result.deinit();
    try t.expectEqual(@as(usize, 1), result.errs);
    var compressed = try runWithAllocator(alloc, .{ .status = "400 Bad Request", .headers = &.{"Content-Encoding: gzip"}, .body = gzip_a ++ gzip_b }, .pi, false, false);
    defer compressed.deinit();
    try t.expectEqualStrings("400 ab", compressed.err_text.?);
}

test "C06 provider HTTP OOM sweep releases acquired requests and decoder storage" {
    try t.checkAllAllocationFailures(a, allocationSweep, .{});
}

test "C06 provider HTTP integrity gzip CRC corruption is fatal" {
    var corrupt = gzip_ab.*;
    corrupt[corrupt.len - 8] ^= 1;
    try refuse(error.ReadFailed, .{ .status = "400 Bad Request", .headers = &.{"Content-Encoding: gzip"}, .body = &corrupt });
}

test "C06 provider HTTP integrity gzip ISIZE corruption is fatal" {
    var corrupt = gzip_ab.*;
    corrupt[corrupt.len - 4] ^= 1;
    try refuse(error.ReadFailed, .{ .status = "400 Bad Request", .headers = &.{"Content-Encoding: gzip"}, .body = &corrupt });
}

test "C06 provider HTTP integrity zlib Adler corruption is fatal" {
    var valid = try run(.{ .status = "400 Bad Request", .headers = &.{"Content-Encoding: deflate"}, .body = zlib_ab }, .pi);
    defer valid.deinit();
    try t.expectEqualStrings("400 ab", valid.err_text.?);
    var corrupt = zlib_ab.*;
    corrupt[corrupt.len - 1] ^= 1;
    try refuse(error.ReadFailed, .{ .status = "400 Bad Request", .headers = &.{"Content-Encoding: deflate"}, .body = &corrupt });
}

test "C06 provider HTTP integrity gzip concatenated members preserve both bodies" {
    const wire = try std.mem.concat(a, u8, &.{ gzip_a, gzip_b });
    defer a.free(wire);
    var got = try run(.{ .status = "400 Bad Request", .headers = &.{"Content-Encoding: gzip"}, .body = wire }, .pi);
    defer got.deinit();
    try t.expectEqualStrings("400 ab", got.err_text.?);
    try t.expectEqualStrings("es", got.order[0..got.order_len]);
}

test "C06 provider HTTP integrity gzip concatenated total observes decompressed cap" {
    const wire = try std.mem.concat(a, u8, &.{ gzip_at_limit, gzip_b });
    defer a.free(wire);
    try refuse(error.ErrorBodyTooLarge, .{ .status = "400 Bad Request", .headers = &.{"Content-Encoding: gzip"}, .body = wire });
}

test "C06 provider HTTP integrity gzip accepts zero padding and refuses trailing junk" {
    const padded = try std.mem.concat(a, u8, &.{ gzip_ab, "\x00\x00\x00\x00" });
    defer a.free(padded);
    var got = try run(.{ .status = "400 Bad Request", .headers = &.{"Content-Encoding: gzip"}, .body = padded }, .pi);
    defer got.deinit();
    try t.expectEqualStrings("400 ab", got.err_text.?);
    const zero_then_junk = try std.mem.concat(a, u8, &.{ gzip_ab, "\x00junk" });
    defer a.free(zero_then_junk);
    var ignored = try run(.{ .status = "400 Bad Request", .headers = &.{"Content-Encoding: gzip"}, .body = zero_then_junk }, .pi);
    defer ignored.deinit();
    try t.expectEqualStrings("400 ab", ignored.err_text.?);
    const junk = try std.mem.concat(a, u8, &.{ gzip_ab, "junk" });
    defer a.free(junk);
    try refuse(error.ReadFailed, .{ .status = "400 Bad Request", .headers = &.{"Content-Encoding: gzip"}, .body = junk });
}

test "C06 provider HTTP integrity raw deflate and zlib concatenation match Node" {
    const wire = try std.mem.concat(a, u8, &.{ zlib_ab, zlib_ab });
    defer a.free(wire);
    var joined = try run(.{ .status = "400 Bad Request", .headers = &.{"Content-Encoding: deflate"}, .body = wire }, .pi);
    defer joined.deinit();
    try t.expectEqualStrings("400 ab", joined.err_text.?);
    var raw = try run(.{ .status = "400 Bad Request", .headers = &.{"Content-Encoding: deflate"}, .body = raw_deflate_ab }, .pi);
    defer raw.deinit();
    try t.expectEqualStrings("400 ab", raw.err_text.?);
}

// Frozen gzip stream generated by Python gzip.compress(b'x' * 1048577, mtime=0).
// Its decompressed size exceeds the cap while the wire body is about 1 KiB.
const gzip_over_limit = 
    "\x1f\x8b\x08\x00\x00\x00\x00\x00\x02\xff\xed\xc1\x31\x01\x00\x00\x00\xc2\xa0\xda\x8b\x6f\x08\x5f" ++
    "\xa0\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x4e\x03\x9f\x7c\x1e\x44\x01\x00\x10\x00";

// Same gzip recipe at exactly 1048576 decompressed bytes.
const gzip_at_limit =
    "\x1f\x8b\x08\x00\x00\x00\x00\x00\x02\xff\xed\xc1\x31\x01\x00\x00\x00\xc2\xa0\xda\x8b\x6f\x08\x5f" ++
    "\xa0\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x3e\x03\x32\x9c\x3b\x15\x00\x00\x10\x00";

const gzip_a = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x02\xff\x4b\x04\x00\x43\xbe\xb7\xe8\x01\x00\x00\x00";

const gzip_b = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x02\xff\x4b\x02\x00\xf9\xef\xbe\x71\x01\x00\x00\x00";

const gzip_ab = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x02\xff\x4b\x4c\x02\x00\x6d\x48\x83\x9e\x02\x00\x00\x00";

const zlib_ab = "\x78\x9c\x4b\x4c\x02\x00\x01\x26\x00\xc4";

const raw_deflate_ab = "\x4b\x4c\x02\x00";
