//! CORE06 helper tests. Actual P-HTTP/P-HTTP-EDGE loopback replay is in
//! c06_provider_http_test.zig. These cases cite Pi 0.85.1 error-body.js:16-123,
//! openai 6.40.0 core/error.mjs:17-34 and client.mjs:438-449. Integration,
//! real sockets and retry decisions remain outside this helper's tests.
const std = @import("std");
const h = @import("pi_http_error.zig");
const t = std.testing;

fn status(a: std.mem.Allocator, code: u16, body: []const u8, want: []const u8) !void {
    const got = try h.formatStatus(a, code, body);
    defer a.free(got);
    try t.expectEqualStrings(want, got);
}

test "CORE06 HTTP status source cases" {
    const cases = [_]struct { u16, []const u8, []const u8 }{
        .{400, "{\"error\":{\"message\":\"bad\",\"code\":\"invalid\"}}", "400: {\"message\":\"bad\",\"code\":\"invalid\"}"},
        .{401, "{\"error\":{\"message\":\"unauthorized\"}}", "401: {\"message\":\"unauthorized\"}"},
        .{403, "{\"message\":\"hidden\"}", "403 status code (no body)"},
        .{404, "Not found", "404 Not found"},
        .{408, "{\"error\":\"slow\"}", "408 \"slow\""},
        .{409, "{\"error\":{}}", "409 {}"},
        .{413, "{\"error\":[]}", "413 []"},
        .{422, "{\"error\":false}", "422 status code (no body)"},
        .{429, "{\"error\":{\"code\":\"insufficient_quota\",\"message\":\"rate limit\"}}", "429: {\"code\":\"insufficient_quota\",\"message\":\"rate limit\"}"},
        .{500, "Bad Gateway", "500 Bad Gateway"},
        .{502, "<html>bad</html>", "502 <html>bad</html>"},
        .{503, "", "503 status code (no body)"},
        .{400, "[]", "400 status code (no body)"},
        .{400, "42", "400 status code (no body)"},
        .{400, "null", "400 null"},
        .{400, "false", "400 false"},
        .{400, "0", "400 0"},
        .{400, " \n", "400  \n"},
        .{400, "{broken", "400 {broken"},
        .{400, "{\"error\":{\"message\":true}}", "400: {\"message\":true}"},
        .{400, "{\"error\":{\"message\":\"\",\"code\":\"x\"}}", "400 {\"message\":\"\",\"code\":\"x\"}"},
    };
    for (cases) |c| try status(t.allocator, c[0], c[1], c[2]);
}

test "CORE06 HTTP JSON stringify order rounding and Unicode" {
    try status(t.allocator, 400, "{\"error\":{\"b\":1.0,\"10\":2,\"2\":3,\"a\":9007199254740993,\"emoji\":\"😀\"}}",
        "400 {\"2\":3,\"10\":2,\"b\":1,\"a\":9007199254740992,\"emoji\":\"😀\"}");
    try status(t.allocator, 400, "{\"error\":{\"a\":1e-7,\"b\":1e21,\"c\":0.000001,\"d\":-0}}", "400 {\"a\":1e-7,\"b\":1e+21,\"c\":0.000001,\"d\":0}");
    try status(t.allocator, 400, "{\"error\":{\"a\":1,\"a\":2}}", "400 {\"a\":2}");
}

test "CORE06 HTTP OpenRouter raw append and duplicate exclusion" {
    try status(t.allocator, 502, "{\"error\":{\"message\":\"bad\",\"metadata\":{\"raw\":\"upstream \\\"bad\\\"\"}}}",
        "502: {\"message\":\"bad\",\"metadata\":{\"raw\":\"upstream \\\"bad\\\"\"}}\nupstream \"bad\"");
    try status(t.allocator, 502, "{\"error\":{\"metadata\":{\"raw\":\"already here\"}}}", "502 {\"metadata\":{\"raw\":\"already here\"}}");
}

test "CORE06 HTTP UTF8 decoding matches Response text replacement" {
    try status(t.allocator, 500, "\xef\xbb\xbfhello\xff\xe2\x82!", "500 hello��!");
    try status(t.allocator, 500, "\xc0\xaf\xed\xa0\x80\xf4\x90\x80\x80", "500 ���������");
    try status(t.allocator, 400, "{\"error\":{\"message\":\"\\ud83d\\ude00\"}}", "400: {\"message\":\"😀\"}");
}

test "CORE06 HTTP raw numeric String differs from JSON stringify" {
    try status(t.allocator, 400, "{\"error\":{\"metadata\":{\"raw\":1e999}}}", "400 {\"metadata\":{\"raw\":null}}\nInfinity");
    try status(t.allocator, 400, "{\"error\":{\"metadata\":{\"raw\":-1e999}}}", "400 {\"metadata\":{\"raw\":null}}\n-Infinity");
    try status(t.allocator, 400, "{\"error\":{\"metadata\":{\"raw\":[1e999,[-1e999,null,1e20]]}}}",
        "400 {\"metadata\":{\"raw\":[null,[null,null,100000000000000000000]]}}\nInfinity,-Infinity,,100000000000000000000");
    // The SDK message and provider body continue to use JSON.stringify.
    try status(t.allocator, 400, "{\"error\":{\"message\":1e999}}", "400: {\"message\":null}");
    try status(t.allocator, 400, "{\"error\":{\"message\":-1e999}}", "400: {\"message\":null}");
}

test "CORE06 HTTP raw object coercion preserves Pi TypeError" {
    // All JSON-domain own toString values are noncallable. OrdinaryToPrimitive
    // then exhausts valueOf without a primitive and Pi throws this TypeError.
    const inputs = [_][]const u8{
        "{\"error\":{\"metadata\":{\"raw\":{\"toString\":null}}}}",
        "{\"error\":{\"metadata\":{\"raw\":{\"toString\":\"custom\"}}}}",
        "{\"error\":{\"metadata\":{\"raw\":{\"toString\":false,\"valueOf\":1}}}}",
        "{\"error\":{\"metadata\":{\"raw\":[[{\"toString\":{}}]]}}}",
    };
    for (inputs) |body| {
        if (h.formatStatus(t.allocator, 400, body)) |unexpected| {
            defer t.allocator.free(unexpected);
            return error.TestExpectedError;
        } else |err| try t.expectEqual(error.PiRawMetadataTypeError, err);
    }
    try status(t.allocator, 400, "{\"error\":{\"metadata\":{\"raw\":{\"valueOf\":null}}}}",
        "400 {\"metadata\":{\"raw\":{\"valueOf\":null}}}\n[object Object]");
    try status(t.allocator, 400, "{\"error\":{\"metadata\":{\"raw\":{\"__proto__\":{\"toString\":null}}}}}",
        "400 {\"metadata\":{\"raw\":{\"__proto__\":{\"toString\":null}}}}\n[object Object]");
}

test "CORE06 HTTP bounded body refuses overflow" {
    const body = try t.allocator.alloc(u8, h.max_body_bytes + 1);
    defer t.allocator.free(body);
    @memset(body, 'x');
    if (h.formatStatus(t.allocator, 500, body)) |unexpected| {
        defer t.allocator.free(unexpected);
        return error.TestExpectedError;
    } else |err| try t.expectEqual(error.ErrorBodyTooLarge, err);
    const got = try h.formatStatus(t.allocator, 500, body[0..h.max_body_bytes]);
    defer t.allocator.free(got);
    try t.expectEqual(h.max_body_bytes + 4, got.len);
}

test "CORE06 HTTP JSON body UTF16 truncation" {
    var body: std.Io.Writer.Allocating = .init(t.allocator);
    defer body.deinit();
    try body.writer.writeAll("{\"error\":{\"message\":\"");
    try body.writer.splatByteAll('x', 4001);
    try body.writer.writeAll("\"}}");
    const got = try h.formatStatus(t.allocator, 400, body.written());
    defer t.allocator.free(got);
    try t.expect(std.mem.endsWith(u8, got, "... [truncated 15 chars]"));
    try t.expectEqual(@as(usize, 4000 + 5 + 24), got.len);
}

test "CORE06 HTTP UTF16 truncation can split an astral character" {
    var body: std.Io.Writer.Allocating = .init(t.allocator);
    defer body.deinit();
    try body.writer.writeAll("{\"error\":{\"message\":\"");
    try body.writer.splatByteAll('x', 3987);
    try body.writer.writeAll("😀tail\"}}");
    const got = try h.formatStatus(t.allocator, 400, body.written());
    defer t.allocator.free(got);
    try t.expect(std.mem.endsWith(u8, got, "x\xed\xa0\xbd... [truncated 7 chars]"));
    try t.expectEqual(@as(usize, 4005 + 2 + 23), got.len);
}

test "CORE06 HTTP JSON nesting is explicitly bounded" {
    var body: [257]u8 = undefined;
    @memset(body[0..128], '[');
    body[128] = '0';
    @memset(body[129..], ']');
    try status(t.allocator, 400, &body, "400 status code (no body)");
    body[128] = '[';
    if (h.formatStatus(t.allocator, 400, &body)) |unexpected| {
        defer t.allocator.free(unexpected);
        return error.TestExpectedError;
    } else |err| try t.expectEqual(error.ErrorBodyTooDeep, err);
}

test "CORE06 HTTP escaped lone surrogates use shared strict JSON" {
    const inputs = [_]struct { []const u8, []const u8 }{
        .{ "{\"error\":{\"message\":\"\\ud800\"}}", "400: {\"message\":\"\\ud800\"}" },
        .{ "{\"error\":{\"message\":\"\\udc00\"}}", "400: {\"message\":\"\\udc00\"}" },
    };
    for (inputs) |case| try status(t.allocator, 400, case[0], case[1]);
    // A literal backslash-u is supported; it is not an escaped surrogate.
    try status(t.allocator, 400, "{\"error\":{\"message\":\"\\\\ud800\"}}", "400: {\"message\":\"\\\\ud800\"}");
}

test "CORE06 HTTP strict binary64 raw String and WTF8 metadata share SSE semantics" {
    try status(t.allocator, 400, "{\"error\":{\"metadata\":{\"raw\":[1e400,null,-1e400]}}}",
        "400 {\"metadata\":{\"raw\":[null,null,null]}}\nInfinity,,-Infinity");
    try status(t.allocator, 400, "{\"error\":{\"metadata\":{\"raw\":\"\\ud800\"}}}",
        "400 {\"metadata\":{\"raw\":\"\\ud800\"}}\n\xed\xa0\x80");
}

test "CORE06 HTTP strict syntax fallback and resource failures stay separate" {
    try status(t.allocator, 400, "{\"error\":\"\\ud800\" broken", "400 {\"error\":\"\\ud800\" broken");
    var body: std.Io.Writer.Allocating = .init(t.allocator);
    defer body.deinit();
    try body.writer.writeAll("{\"error\":[");
    for (0..65536) |i| {
        if (i != 0) try body.writer.writeByte(',');
        try body.writer.writeByte('0');
    }
    try body.writer.writeAll("]}");
    try t.expectError(error.LimitExceeded, h.formatStatus(t.allocator, 400, body.written()));
    const invalid = try t.allocator.alloc(u8, h.max_body_bytes);
    defer t.allocator.free(invalid);
    @memset(invalid, 0xff);
    const decoded = try h.formatStatus(t.allocator, 400, invalid);
    defer t.allocator.free(decoded);
    try t.expectEqual(@as(usize, 3 * h.max_body_bytes + 4), decoded.len);
}

test "CORE06 HTTP raw classification precedes redaction" {
    try status(t.allocator, 429, "{\"error\":{\"message\":\"billing sk-private rate limit\"}}", "429: {\"message\":\"billing sk-private rate limit\"}");
}

test "CORE06 HTTP transport whitelist preserves fatal errors" {
    try t.expectEqualStrings("Connection error.", h.transportText(error.ConnectionRefused, .request) orelse return error.TestUnexpectedResult);
    try t.expectEqualStrings("terminated", h.transportText(error.ConnectionResetByPeer, .stream) orelse return error.TestUnexpectedResult);
    try t.expectEqualStrings("Request timed out.", h.transportText(error.Timeout, .request) orelse return error.TestUnexpectedResult);
    // NET-1: the connect deadline is a connection that did not happen, so it
    // takes the connection text, not the request-timeout one.
    try t.expectEqualStrings("Connection error.", h.transportText(error.ConnectTimedOut, .request) orelse return error.TestUnexpectedResult);
    try t.expectEqualStrings("terminated", h.transportText(error.ConnectTimedOut, .stream) orelse return error.TestUnexpectedResult);
    try t.expect(h.transportText(error.OutOfMemory, .request) == null);
    try t.expect(h.transportText(error.InvalidJson, .stream) == null);
    try t.expect(h.transportText(error.ErrorBodyLoneSurrogate, .stream) == null);
    try t.expect(h.transportText(error.PiRawMetadataTypeError, .stream) == null);
    try t.expect(h.transportText(error.ReadFailed, .request) == null);
    try t.expect(h.transportText(error.Canceled, .request) == null);
    try t.expect(h.transportText(error.SystemResources, .request) == null);
    try t.expectEqualStrings("Connection error.", h.transportText(error.NoAddressReturned, .request) orelse return error.TestUnexpectedResult);
    try t.expectEqualStrings("terminated", h.transportText(error.ReadFailed, .stream) orelse return error.TestUnexpectedResult);
    try t.expectEqualStrings("Request aborted", h.cancelText(.request));
    try t.expectEqualStrings("Request was aborted", h.cancelText(.stream));
}

test "PROV-6 a socket failure nothing else names is a connection error" {
    // The Windows socket layer folds an unmapped WSA code into
    // `win_poll.mapWsaError`'s `Unexpected`, and a blackholed endpoint is the
    // ordinary way to reach it. pi reports a connection that did not happen,
    // not an internal error code.
    try t.expectEqualStrings("Connection error.", h.transportText(error.Unexpected, .request) orelse return error.TestUnexpectedResult);
    try t.expectEqualStrings("terminated", h.transportText(error.Unexpected, .stream) orelse return error.TestUnexpectedResult);
    // A programming error is still not a transport failure.
    try t.expect(h.transportText(error.OutOfMemory, .request) == null);
}

fn allocations(a: std.mem.Allocator) !void {
    try status(a, 502, "{\"error\":{\"message\":\"bad\",\"metadata\":{\"raw\":\"quote \\\"raw\\\"\"}}}",
        "502: {\"message\":\"bad\",\"metadata\":{\"raw\":\"quote \\\"raw\\\"\"}}\nquote \"raw\"");
    try status(a, 400, "{broken\xff", "400 {broken�");
    try status(a, 400, "{\"error\":{\"metadata\":{\"raw\":[1e999,[-1e999,null,1e20]]}}}",
        "400 {\"metadata\":{\"raw\":[null,[null,null,100000000000000000000]]}}\nInfinity,-Infinity,,100000000000000000000");
    if (h.formatStatus(a, 400, "{\"error\":{\"metadata\":{\"raw\":[[{\"toString\":null}]]}}}")) |unexpected| {
        defer a.free(unexpected);
        return error.TestExpectedError;
    } else |err| switch (err) {
        error.PiRawMetadataTypeError => {},
        else => return err,
    }
}

test "CORE06 HTTP allocation failures propagate without leaks" {
    try t.checkAllAllocationFailures(t.allocator, allocations, .{});
}

test "CORE06 HTTP shared SSE formatter owns output and validates bounded typed input" {
    const pj = @import("../pi_stream_json.zig");
    const got = blk: {
        var parsed = try pj.parseStrict(t.allocator, "{\"message\":\"\\ud800\",\"metadata\":{\"raw\":[1e400,null]}}", .{});
        defer parsed.deinit();
        break :blk try h.formatStreamError(t.allocator, parsed.value);
    };
    defer t.allocator.free(got);
    try t.expectEqualStrings("\xed\xa0\x80\nInfinity,", got);
    try t.expectError(error.InvalidUtf8, h.formatStreamError(t.allocator, .{ .string = "\xff" }));
    const big = try t.allocator.alloc(u8, 1024 * 1024 + 1);
    defer t.allocator.free(big);
    @memset(big, 'x');
    try t.expectError(error.LimitExceeded, h.formatStreamError(t.allocator, .{ .string = big }));
}

// Actual pinned Pi provider stream vectors: Node v25.9.0, Pi 0.85.1.
// Compare UTF-16 units so either half of a canonical astral scalar can match.
const IncludesCase = struct { id: []const u8, body: []const u8, units: []const u16 };
const includes_cases = [_]IncludesCase{
    .{ .id = "high-inside-pair", .body = "{\"message\":\"\\ud800\\udc00\",\"metadata\":{\"raw\":\"\\ud800\"}}", .units = &.{ 55296, 56320 } },
    .{ .id = "low-inside-pair", .body = "{\"message\":\"\\ud800\\udc00\",\"metadata\":{\"raw\":\"\\udc00\"}}", .units = &.{ 55296, 56320 } },
    .{ .id = "pair-exact", .body = "{\"message\":\"\\ud800\\udc00\",\"metadata\":{\"raw\":\"\\ud800\\udc00\"}}", .units = &.{ 55296, 56320 } },
    .{ .id = "low-followed-by-text", .body = "{\"message\":\"\\ud800\\udc00x\",\"metadata\":{\"raw\":\"\\udc00x\"}}", .units = &.{ 55296, 56320, 120 } },
    .{ .id = "text-followed-by-high", .body = "{\"message\":\"x\\ud800\\udc00\",\"metadata\":{\"raw\":\"x\\ud800\"}}", .units = &.{ 120, 55296, 56320 } },
    .{ .id = "low-high-across-pairs", .body = "{\"message\":\"\\ud800\\udc00\\ud801\\udc01\",\"metadata\":{\"raw\":\"\\udc00\\ud801\"}}", .units = &.{ 55296, 56320, 55297, 56321 } },
    .{ .id = "different-high", .body = "{\"message\":\"\\ud800\\udc00\",\"metadata\":{\"raw\":\"\\ud801\"}}", .units = &.{ 55296, 56320, 10, 55297 } },
    .{ .id = "different-low", .body = "{\"message\":\"\\ud800\\udc00\",\"metadata\":{\"raw\":\"\\udc01\"}}", .units = &.{ 55296, 56320, 10, 56321 } },
    .{ .id = "pair-not-created-across-gap", .body = "{\"message\":\"\\ud800x\\udc00\",\"metadata\":{\"raw\":\"\\ud800\\udc00\"}}", .units = &.{ 55296, 120, 56320, 10, 55296, 56320 } },
    .{ .id = "bmp-match", .body = "{\"message\":\"pre caf\\u00e9 post\",\"metadata\":{\"raw\":\"caf\\u00e9\"}}", .units = &.{ 112, 114, 101, 32, 99, 97, 102, 233, 32, 112, 111, 115, 116 } },
    .{ .id = "nul-unit", .body = "{\"message\":\"x\\u0000y\",\"metadata\":{\"raw\":\"\\u0000\"}}", .units = &.{ 120, 0, 121 } },
    .{ .id = "lone-exact", .body = "{\"message\":\"\\ud800\",\"metadata\":{\"raw\":\"\\ud800\"}}", .units = &.{ 55296 } },
};

fn includesCase(alloc: std.mem.Allocator, item: IncludesCase, provider: bool) !void {
    const pj = @import("../pi_stream_json.zig");
    const got = if (provider) blk: {
        const compat = @import("openai_compat.zig");
        var d = compat.PiDecoder.init(alloc, true);
        defer d.deinit();
        const outer = try std.fmt.allocPrint(alloc, "{{\"error\":{s}}}", .{item.body});
        defer alloc.free(outer);
        try d.feedData(outer);
        const ev = d.next() orelse return error.TestUnexpectedResult;
        try t.expect(ev == .err);
        const stop = d.next() orelse return error.TestUnexpectedResult;
        try t.expect(stop == .stop and stop.stop.reason == .err);
        try t.expect(d.next() == null);
        break :blk try alloc.dupe(u8, ev.err);
    } else blk: {
        var parsed = try pj.parseStrict(alloc, item.body, .{});
        defer parsed.deinit();
        break :blk try h.formatStreamError(alloc, parsed.value);
    };
    defer alloc.free(got);
    const units = try std.unicode.wtf8ToWtf16LeAlloc(alloc, got);
    defer alloc.free(units);
    try t.expectEqualSlices(u16, item.units, units);
}

fn includesVectors(provider: bool) !void {
    var mismatches: usize = 0;
    for (includes_cases) |item| {
        includesCase(t.allocator, item, provider) catch |err| {
            std.debug.print("UTF16 includes {s}: {s}\n", .{ item.id, @errorName(err) });
            mismatches += 1;
        };
    }
    std.debug.print("UTF16 includes provider={any} cases={d} mismatches={d}\n", .{ provider, includes_cases.len, mismatches });
    try t.expectEqual(@as(usize, 0), mismatches);
}

test "CORE06 HTTP SSE UTF16 duplicate containment formatter oracle vectors" {
    try includesVectors(false);
}

test "CORE06 HTTP SSE UTF16 duplicate containment provider oracle vectors" {
    try includesVectors(true);
}

fn includesAllocations(alloc: std.mem.Allocator) !void {
    try includesCase(alloc, includes_cases[0], false);
    try includesCase(alloc, includes_cases[1], true);
    try includesCase(alloc, includes_cases[6], false);
    const pj = @import("../pi_stream_json.zig");
    var prefix: [2048]u8 = undefined;
    @memset(&prefix, 'x');
    const body = try std.fmt.allocPrint(alloc, "{{\"message\":\"{s}\\ud800\\udc00\",\"metadata\":{{\"raw\":\"\\ud800\"}}}}", .{&prefix});
    defer alloc.free(body);
    var parsed = try pj.parseStrict(alloc, body, .{});
    defer parsed.deinit();
    const got = try h.formatStreamError(alloc, parsed.value);
    defer alloc.free(got);
    try t.expectEqual(prefix.len + 4, got.len);
    try t.expectEqualStrings(&prefix, got[0..prefix.len]);
    try t.expectEqualStrings("\xf0\x90\x80\x80", got[prefix.len..]);
}

test "CORE06 HTTP SSE UTF16 containment all allocation failures release storage" {
    var backing = t.FailingAllocator.init(t.allocator, .{ .resize_fail_index = 0 });
    try t.checkAllAllocationFailures(backing.allocator(), includesAllocations, .{});
}

// ── ERRTXT: pi 1.4.0's provider error text, one composition per dialect ────
//
// Ground truth: pi's own `utils/error-body.js` driven with the SDK error
// objects the vendored SDKs build — openai 7.19.0's `APIError`,
// @anthropic-ai/sdk 0.129.0's, @google/genai 2.21.0's `ApiError`, and pi-ai's
// own plain `Error`/`MistralHttpError`. Node produced the expected strings
// below from those objects, and each case names the line that composes them.
//
// The text here is RAW, as it leaves pi's composition: the credential an
// endpoint echoes back is still in it. Redaction is the caller's (PROV-3).

fn dialect(a: std.mem.Allocator, kind: h.Kind, opts: h.Options, want: []const u8) !void {
    const got = try h.format(a, kind, opts);
    defer a.free(got);
    try t.expectEqualStrings(want, got);
}

/// The openai 401 body as the API sends it: pretty-printed, echoing the key.
const openai_401 =
    \\{
    \\  "error": {
    \\    "message": "Incorrect API key provided: sk-proj-fake-key-123. You can find your API key at https://platform.openai.com/account/api-keys.",
    \\    "type": "invalid_request_error",
    \\    "param": null,
    \\    "code": "invalid_api_key"
    \\  }
    \\}
;

/// That body's `error` object, compactly, which is what the SDK keeps.
const openai_401_error =
    \\{"message":"Incorrect API key provided: sk-proj-fake-key-123. You can find your API key at https://platform.openai.com/account/api-keys.","type":"invalid_request_error","param":null,"code":"invalid_api_key"}
;

/// The anthropic 401 body: compact, as the Messages API sends it.
const anthropic_401 = "{\"type\":\"error\",\"error\":{\"type\":\"authentication_error\",\"message\":\"invalid x-api-key\"}}";

/// The google 400 body, pretty-printed as the API sends it.
const google_400 =
    \\{
    \\  "error": {
    \\    "code": 400,
    \\    "message": "API key not valid. Please pass a valid API key.",
    \\    "status": "INVALID_ARGUMENT",
    \\    "details": [
    \\      {
    \\        "@type": "type.googleapis.com/google.rpc.ErrorInfo",
    \\        "reason": "API_KEY_INVALID",
    \\        "domain": "googleapis.com",
    \\        "metadata": {
    \\          "service": "generativelanguage.googleapis.com"
    \\        }
    \\      }
    \\    ]
    \\  }
    \\}
;

test "ERRTXT a 401 is the openai SDK's message, prefixed per dialect" {
    // openai-completions: `formatProviderError(normalizeProviderError(error))`
    // with no prefix is `<status>: <body>` (openai-completions.js:505).
    try dialect(t.allocator, .openai_completions, .{ .status = 401, .body = openai_401 }, "401: " ++ openai_401_error);
    // openai-responses adds the provider's prefix (openai-responses.js:182).
    try dialect(t.allocator, .openai_responses, .{ .status = 401, .body = openai_401, .provider = "openai" }, "OpenAI API error (401): " ++ openai_401_error);
    try dialect(t.allocator, .openai_responses, .{ .status = 401, .body = openai_401, .provider = "stub" }, "stub API error (401): " ++ openai_401_error);
    // azure-openai-responses has its own (azure-openai-responses.js:18).
    try dialect(t.allocator, .azure_openai_responses, .{ .status = 401, .body = openai_401 }, "Azure OpenAI API error (401): " ++ openai_401_error);
}

test "ERRTXT an anthropic 401 is the status and the WHOLE body" {
    // @anthropic-ai/sdk's APIError.generate keeps `errorResponse` itself on
    // `this.error` (`let error=errorResponse`), so `makeMessage` has no
    // `error.message` to read and stringifies the body. pi prints that message
    // unchanged (anthropic-messages.js:717).
    try dialect(t.allocator, .anthropic_messages, .{ .status = 401, .body = anthropic_401 }, "401 " ++ anthropic_401);
    // A body with its own top-level `message` uses it, as makeMessage does.
    try dialect(t.allocator, .anthropic_messages, .{ .status = 403, .body = "{\"message\":\"hidden\"}" }, "403 hidden");
    // Not JSON: the SDK treats the text as the message.
    try dialect(t.allocator, .anthropic_messages, .{ .status = 502, .body = "<html>bad</html>" }, "502 <html>bad</html>");
    // Nothing at all.
    try dialect(t.allocator, .anthropic_messages, .{ .status = 500, .body = "" }, "500 status code (no body)");
}

test "ERRTXT a google error is the SDK's message alone: the compact body, no status prefix" {
    // @google/genai's ApiError message is `JSON.stringify(errorBody)`; pi's
    // formatProviderError returns it verbatim because the ApiError carries no
    // body field of its own (google-generative-ai.js:229).
    try dialect(t.allocator, .google_generative_ai, .{ .status = 400, .body = google_400, .json_content_type = true },
        "{\"error\":{\"code\":400,\"message\":\"API key not valid. Please pass a valid API key.\",\"status\":\"INVALID_ARGUMENT\"," ++
            "\"details\":[{\"@type\":\"type.googleapis.com/google.rpc.ErrorInfo\",\"reason\":\"API_KEY_INVALID\"," ++
            "\"domain\":\"googleapis.com\",\"metadata\":{\"service\":\"generativelanguage.googleapis.com\"}}]}}");
    // A non-JSON error body is wrapped by the client itself.
    try dialect(t.allocator, .google_generative_ai, .{ .status = 400, .status_text = "Bad Request", .body = "<html>bad</html>", .json_content_type = false },
        "{\"error\":{\"message\":\"<html>bad</html>\",\"code\":400,\"status\":\"Bad Request\"}}");
}

test "ERRTXT a codex error is parseErrorResponse's message" {
    // pi-ai throws a plain `Error(info.friendlyMessage || info.message)`, so
    // the text is that message (openai-codex-responses.js:350, :1247).
    try dialect(t.allocator, .openai_codex_responses, .{
        .status = 401,
        .status_text = "Unauthorized",
        .body = "{\"error\":{\"message\":\"Your session has expired. Please sign in again.\",\"type\":\"invalid_request_error\"}}",
    }, "Your session has expired. Please sign in again.");
    // No JSON: the raw body.
    try dialect(t.allocator, .openai_codex_responses, .{ .status = 502, .status_text = "Bad Gateway", .body = "<html>bad</html>" }, "<html>bad</html>");
    // An empty body falls back to the status text.
    try dialect(t.allocator, .openai_codex_responses, .{ .status = 502, .status_text = "Bad Gateway", .body = "" }, "Bad Gateway");
    // A usage limit becomes pi's own line, with the plan and the wait.
    try dialect(t.allocator, .openai_codex_responses, .{
        .status = 429,
        .status_text = "Too Many Requests",
        .body = "{\"error\":{\"code\":\"usage_limit_reached\",\"message\":\"limit\",\"plan_type\":\"Plus\",\"resets_at\":1700000600}}",
        .now_ms = 1_700_000_000_000,
    }, "You have hit your ChatGPT usage limit (plus plan). Try again in ~10 min.");
}

test "ERRTXT a mistral error is the raw body under the status" {
    // formatMistralError (mistral-conversations.js:140-152).
    try dialect(t.allocator, .mistral_conversations, .{ .status = 401, .status_text = "Unauthorized", .body = "{\"message\":\"Unauthorized\"}" },
        "Mistral API error (401): {\"message\":\"Unauthorized\"}");
    try dialect(t.allocator, .mistral_conversations, .{ .status = 500, .status_text = "Internal Server Error", .body = "  <html>bad</html>\n" },
        "Mistral API error (500): <html>bad</html>");
    // No body: the SDK's own message, which is the status text.
    try dialect(t.allocator, .mistral_conversations, .{ .status = 503, .status_text = "Service Unavailable", .body = " \n" },
        "Mistral API error (503): Service Unavailable");
    try dialect(t.allocator, .mistral_conversations, .{ .status = 503, .body = "" }, "Mistral API error (503): Request failed with status 503");
}

test "ERRTXT a pi-messages error is status, statusText and the provider's message" {
    // formatPiMessagesResponseError (pi-messages.js:41-47).
    try dialect(t.allocator, .pi_messages, .{
        .status = 401,
        .status_text = "Unauthorized",
        .body = "{\"error\":{\"message\":\"invalid token\",\"code\":\"invalid_api_key\"}}",
    }, "401 Unauthorized: invalid token (invalid_api_key)");
    try dialect(t.allocator, .pi_messages, .{ .status = 502, .status_text = "Bad Gateway", .body = "<html>bad</html>" }, "502 Bad Gateway: <html>bad</html>");
    try dialect(t.allocator, .pi_messages, .{ .status = 500, .status_text = "Internal Server Error", .body = "" }, "500 Internal Server Error: ");
}

test "ERRTXT a bedrock error is the exception's prefix and the raw body" {
    // formatBedrockError (bedrock-converse-stream.js:274-290): the raw
    // `$response.body` under `<status>: ` when the SDK message does not carry
    // it, the exception name's human prefix, and the retention hint.
    try dialect(t.allocator, .bedrock_converse_stream, .{
        .status = 403,
        .message = "Forbidden",
        .body = "{\"message\":\"slow down\"}",
        .bedrock_name = "ThrottlingException",
    }, "Throttling error: 403: {\"message\":\"slow down\"}");
    // A message that already carries the body keeps it, without the status.
    try dialect(t.allocator, .bedrock_converse_stream, .{
        .status = 400,
        .message = "Validation error: bad model id",
        .body = "bad model id",
        .bedrock_name = "ValidationException",
    }, "Validation error: Validation error: bad model id");
    // The data-retention hint is appended when the model refused the mode.
    try dialect(t.allocator, .bedrock_converse_stream, .{
        .status = 400,
        .message = "data retention mode 'default' is not available for this model",
        .body = "",
        .bedrock_name = "ValidationException",
    }, "Validation error: data retention mode 'default' is not available for this model" ++
        " See https://docs.aws.amazon.com/bedrock/latest/userguide/data-retention.html for supported data retention modes.");
}

test "ERRTXT a non-JSON body takes each dialect's own fallback" {
    // openai: the SDK message is `<status> <text>`; the provider's prefix goes
    // in front of it, so the status appears twice (openai-responses.js:182).
    try dialect(t.allocator, .openai_responses, .{ .status = 502, .body = "<html>bad</html>", .provider = "openai" },
        "OpenAI API error (502): 502 <html>bad</html>");
    // openai-completions has no prefix, so the SDK message stands alone.
    try dialect(t.allocator, .openai_completions, .{ .status = 502, .body = "<html>bad</html>" }, "502 <html>bad</html>");
    // An empty body is the SDK's "no body" line, prefix and all.
    try dialect(t.allocator, .openai_responses, .{ .status = 500, .body = "", .provider = "openai" },
        "OpenAI API error (500): 500 status code (no body)");
    // A body over the module's bound is refused, never truncated.
    const big = try t.allocator.alloc(u8, h.max_body_bytes + 1);
    defer t.allocator.free(big);
    @memset(big, 'x');
    try t.expectError(error.ErrorBodyTooLarge, h.format(t.allocator, .google_generative_ai, .{ .status = 500, .body = big }));
}

