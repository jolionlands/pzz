//! Provider-only CORE06 Task2. Live consumer/held-dispatch parity is a later gate.
const std = @import("std");
const oh = @import("ohsnap"){};
const c = @import("openai_compat.zig");
const api = @import("api.zig");
const pj = @import("../pi_stream_json.zig");
const h = @import("pi_http_error.zig");
const a = std.testing.allocator;

comptime {
    _ = @import("c06_decoder_test.zig");
    _ = @import("pi_http_error_test.zig");
    _ = @import("../pi_stream_json_test.zig");
}

fn nextCall(d: *c.PiDecoder) !api.ToolCall {
    while (d.next()) |ev| if (ev == .tool_call) return ev.tool_call;
    return error.TestUnexpectedResult;
}
fn expectText(want: []const u8, got: []const u8) !void {
    const snap = try std.fmt.allocPrint(a, "[]const u8\n  \"{s}\"", .{want});
    defer a.free(snap);
    try oh.snap(@src(), snap).expectEqual(@as([]const u8, got));
}
fn field(v: pj.Value, key: []const u8) !pj.Value {
    if (v != .object) return error.TestUnexpectedResult;
    return v.object.get(key) orelse error.TestUnexpectedResult;
}

test "C06 wiring partial arguments are typed and projected without live narrowing" {
    var d = c.PiDecoder.init(a, true);
    defer d.deinit();
    try d.feedData("{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"v\\\":[Infinity,-Infinity,NaN,-0]}\"}}]},\"finish_reason\":\"tool_calls\"}]}");
    try d.finish();
    const call = try nextCall(&d);
    // Pi 1.4.0 parseToolCallArguments is strict JSON (+repair): Infinity/NaN
    // are not JSON, so the finished call is `{}` with argumentsError.
    try std.testing.expect(call.arguments_error != null);
    try expectText("{}", call.args);
}

test "C06 wiring strict outer UTF16 survives split fragments input reuse and provider teardown" {
    var copy = blk: {
        var d = c.PiDecoder.init(a, true);
        defer d.deinit();
        const first = "{\"choices\":[{\"delta\":{\"content\":\"text\",\"tool_calls\":[{\"index\":0,\"id\":\"call\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"x\\\":\\\"\\ud800\"}}]}}]}";
        const input = try a.dupe(u8, first);
        defer a.free(input);
        try d.feedData(input);
        @memset(input, 'x');
        try d.feedData("{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"\\udc00\\\",\\\"\\ud800\\\":\\\"\\udc00\\\"}\"}}]},\"finish_reason\":\"tool_calls\"}]}");
        try d.finish();
        const text = d.next() orelse return error.TestUnexpectedResult;
        try std.testing.expect(text == .text);
        try std.testing.expectEqualStrings("text", text.text);
        const call = try nextCall(&d);
        try std.testing.expectEqualStrings("call", call.id);
        try std.testing.expectEqualStrings("read", call.name);
        const node = call.pi_args orelse return error.TestUnexpectedResult;
        break :blk try pj.clone(a, node, .{});
    };
    defer copy.deinit();
    try std.testing.expectEqualStrings("\xf0\x90\x80\x80", (try field(copy.value, "x")).string);
    try std.testing.expectEqualStrings("\xed\xb0\x80", (try field(copy.value, "\xed\xa0\x80")).string);
}

test "C06 wiring strict malformed outer never repairs terminal input" {
    for ([_][]const u8{ "{\"choices\":", "{\"choices\":[],}", "{\"x\":\"bad\\q\"}", "{} garbage" }) |bad| {
        var d = c.PiDecoder.init(a, false);
        defer d.deinit();
        try d.feedData(bad);
        const ev = d.next() orelse return error.TestUnexpectedResult;
        try std.testing.expect(ev == .err);
        const stop = d.next() orelse return error.TestUnexpectedResult;
        try std.testing.expect(stop == .stop and stop.stop.reason == .err);
        try d.feedData("{\"choices\":[{\"delta\":{\"content\":\"late\"}}]}");
        try d.finish();
        try std.testing.expect(d.next() == null);
    }
}

test "C06 wiring SSE raw metadata shares HTTP String coercion and fatal TypeError" {
    const Case = struct { input: []const u8, want: []const u8 };
    for ([_]Case{
        .{ .input = "{\"error\":{\"message\":\"bad\",\"metadata\":{\"raw\":[1e400,[-1e400,null,1e20]]}}}", .want = "bad\nInfinity,-Infinity,,100000000000000000000" },
        .{ .input = "{\"error\":{\"message\":\"[object Object]\",\"metadata\":{\"raw\":{\"nested\":{\"toString\":null}}}}}", .want = "[object Object]" },
        .{ .input = "{\"error\":{\"message\":\"bad\",\"metadata\":{\"raw\":{\"valueOf\":false}}}}", .want = "bad\n[object Object]" },
        .{ .input = "{\"error\":{\"message\":\"\\ud800\",\"metadata\":{\"raw\":\"\\udc00\"}}}", .want = "\xed\xa0\x80\n\xed\xb0\x80" },
    }) |v| {
        var d = c.PiDecoder.init(a, true);
        defer d.deinit();
        try d.feedData(v.input);
        const ev = d.next() orelse return error.TestUnexpectedResult;
        try std.testing.expect(ev == .err);
        try expectText(v.want, ev.err);
        const stop = d.next() orelse return error.TestUnexpectedResult;
        try std.testing.expect(stop == .stop and stop.stop.reason == .err);
        try std.testing.expect(d.next() == null);
    }
    for ([_][]const u8{ "null", "0", "[]", "\"shadow\"" }) |shadow| {
        const input = try std.fmt.allocPrint(a, "{{\"error\":{{\"message\":\"bad\",\"metadata\":{{\"raw\":[[{{\"toString\":{s}}}]]}}}}}}", .{shadow});
        defer a.free(input);
        var d = c.PiDecoder.init(a, true);
        defer d.deinit();
        try std.testing.expectError(error.PiRawMetadataTypeError, d.feedData(input));
        try std.testing.expect(d.next() == null);
        try std.testing.expect(h.transportText(error.PiRawMetadataTypeError, .stream) == null);
    }
}

test "C06 wiring native arguments settle strictly and optional live field stays null" {
    var stream = c.ChatStream.initFields(a);
    defer {
        stream.ext.tool_calls.deinit(a);
        stream.queue.deinit(a);
        stream.tool_name.deinit(a);
        stream.tool_args.deinit(a);
        stream.arena.deinit();
    }
    _ = try stream.parseSseData("{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"n\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"x\\\":\"}}]}}]}");
    const ev = (try stream.parseSseData("{\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}]}")) orelse return error.TestUnexpectedResult;
    try std.testing.expect(ev == .tool_call);
    // pi-ai 1.4.0 `Object.assign(block, parseToolCallArguments(block.partialArgs))`
    // (`openai-completions.js:261`): a finished call is settled by the strict
    // parse on every decoder, so a truncated argument list is `{}` plus an
    // `argumentsError` rather than the raw text. The native decoder still keeps
    // no live value; only the Pi one retains `pi_args`.
    try std.testing.expectEqualStrings("{}", ev.tool_call.args);
    try std.testing.expect(ev.tool_call.arguments_error != null);
    try std.testing.expect(ev.tool_call.pi_args == null);
}

fn allocations(alloc: std.mem.Allocator) !void {
    var d = c.PiDecoder.init(alloc, true);
    defer d.deinit();
    try d.feedData("{\"choices\":[{\"delta\":{\"content\":\"a\",\"reasoning\":\"b\",\"tool_calls\":[{\"index\":0,\"id\":\"c\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"s\\\":\\\"\\ud800\\\"}\"}}]},\"finish_reason\":\"tool_calls\"}]}");
    try d.finish();
    const call = try nextCall(&d);
    var copy = try pj.clone(alloc, call.pi_args orelse return error.TestUnexpectedResult, .{});
    defer copy.deinit();
    var error_decoder = c.PiDecoder.init(alloc, true);
    defer error_decoder.deinit();
    try error_decoder.feedData("{\"error\":{\"message\":\"bad\",\"metadata\":{\"raw\":[1e400,[-1e400,null]]}}}");
    var throwing = c.PiDecoder.init(alloc, true);
    defer throwing.deinit();
    if (throwing.feedData("{\"error\":{\"metadata\":{\"raw\":[{\"toString\":null}]}}}")) |_| return error.TestExpectedError else |err| switch (err) {
        error.PiRawMetadataTypeError => {},
        else => return err,
    }
}

test "C06 wiring allocation failures propagate through strict args projection and error tails" {
    var backing = std.testing.FailingAllocator.init(a, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(backing.allocator(), allocations, .{});
}

test "C06 wiring stream index retains every JSON number and JS map aliases" {
    // Pinned ensureToolCallBlock uses typeof index === number, not an integer test.
    for ([_][]const u8{ "-1", "0.5", "1e400", "-0" }) |index| {
        var d = c.PiDecoder.init(a, false);
        defer d.deinit();
        const first = try std.fmt.allocPrint(a, "{{\"choices\":[{{\"delta\":{{\"tool_calls\":[{{\"index\":{s},\"id\":\"c\",\"function\":{{\"name\":\"read\",\"arguments\":\"{{\\\"x\\\":\"}}}}]}}}}]}}", .{index});
        defer a.free(first);
        try d.feedData(first);
        const second = try std.fmt.allocPrint(a, "{{\"choices\":[{{\"delta\":{{\"tool_calls\":[{{\"index\":{s},\"function\":{{\"arguments\":\"1}}\"}}}}]}}}}]}}", .{if (std.mem.eql(u8, index, "-0")) "0" else index});
        defer a.free(second);
        try d.feedData(second);
        try d.finish();
        const call = try nextCall(&d);
        try expectText("{\"x\":1}", call.args);
        try std.testing.expectEqual(@as(f64, 1), (try field(call.pi_args.?, "x")).number);
        const stop = d.next() orelse return error.TestUnexpectedResult;
        try std.testing.expect(stop == .stop and stop.stop.reason == .tool);
        try std.testing.expect(d.next() == null);
    }
}

test "C06 wiring resource and carrier failures remain fatal without error tails" {
    const big = try a.alloc(u8, 1024 * 1024 + 1);
    defer a.free(big);
    @memset(big, ' ');
    var deep: [131]u8 = undefined;
    @memset(deep[0..65], '[');
    deep[65] = '0';
    @memset(deep[66..], ']');
    for ([_]struct { data: []const u8, err: anyerror }{
        .{ .data = "{\"x\":\"\xff\"}", .err = error.InvalidUtf8 },
        .{ .data = big, .err = error.LimitExceeded },
        .{ .data = &deep, .err = error.LimitExceeded },
    }) |item| {
        var d = c.PiDecoder.init(a, false);
        defer d.deinit();
        try std.testing.expectError(item.err, d.feedData(item.data));
        try std.testing.expect(d.next() == null);
    }
    var d = c.PiDecoder.init(a, false);
    defer d.deinit();
    const fragment = try a.alloc(u8, 600000);
    defer a.free(fragment);
    @memset(fragment, 'a');
    const chunk = try std.fmt.allocPrint(a, "{{\"choices\":[{{\"delta\":{{\"tool_calls\":[{{\"index\":0,\"function\":{{\"arguments\":\"{s}\"}}}}]}}}}]}}", .{fragment});
    defer a.free(chunk);
    try d.feedData(chunk);
    try std.testing.expectError(error.LimitExceeded, d.feedData(chunk));
    try std.testing.expect(d.next() == null);
}

test "C06 wiring root values binary64 JS keys and partial proto retain typed semantics" {
    const Case = struct { input: []const u8, projection: []const u8, kind: enum { rounded, negzero, inf, nan, array, proto_ignored, proto_own, keys } };
    for ([_]Case{
        .{ .input = "9007199254740993", .projection = "9007199254740992", .kind = .rounded },
        .{ .input = "-0", .projection = "0", .kind = .negzero },
        .{ .input = "Infinity", .projection = "null", .kind = .inf },
        .{ .input = "NaN", .projection = "null", .kind = .nan },
        .{ .input = "[1,Infinity", .projection = "[1,null]", .kind = .array },
        .{ .input = "{\"__proto__\":1,", .projection = "{}", .kind = .proto_ignored },
        .{ .input = "{\"__proto__\":null,\"__proto__\":5,", .projection = "{\"__proto__\":5}", .kind = .proto_own },
        .{ .input = "{\"b\":0,\"10\":1,\"2\":2}", .projection = "{\"2\":2,\"10\":1,\"b\":0}", .kind = .keys },
    }) |item| {
        const quoted = try std.json.Stringify.valueAlloc(a, item.input, .{});
        defer a.free(quoted);
        const chunk = try std.fmt.allocPrint(a, "{{\"choices\":[{{\"delta\":{{\"tool_calls\":[{{\"id\":\"c\",\"function\":{{\"name\":\"read\",\"arguments\":{s}}}}}]}}}}]}}", .{quoted});
        defer a.free(chunk);
        var d = c.PiDecoder.init(a, false);
        defer d.deinit();
        try d.feedData(chunk);
        try d.finish();
        const call = try nextCall(&d);
        if (item.kind != .keys) {
            // Pi 1.4.0: finished calls are strict (parseToolCallArguments);
            // non-object or non-strict input is `{}` + argumentsError.
            try std.testing.expect(call.arguments_error != null);
            try expectText("{}", call.args);
            continue;
        }
        try expectText(item.projection, call.args);
        const value = call.pi_args orelse return error.TestUnexpectedResult;
        switch (item.kind) {
            .rounded => try std.testing.expectEqual(@as(f64, 9007199254740992), value.number),
            .negzero => try std.testing.expect(value.number == 0 and std.math.signbit(value.number)),
            .inf => try std.testing.expect(std.math.isInf(value.number)),
            .nan => try std.testing.expect(std.math.isNan(value.number)),
            .array => try std.testing.expect(value.array.len == 2 and std.math.isInf(value.array[1].number)),
            .proto_ignored => try std.testing.expect(value.object.get("__proto__") == null),
            .proto_own => try std.testing.expectEqual(@as(f64, 5), (try field(value, "__proto__")).number),
            .keys => {
                // Live own-property insertion order is preserved independently.
                try std.testing.expectEqualStrings("b", value.object.keys()[0]);
                try std.testing.expectEqualStrings("10", value.object.keys()[1]);
                try std.testing.expectEqualStrings("2", value.object.keys()[2]);
            },
        }
    }
}
