//! CORE06 increment 2 decoder only. Frozen Pi data, no live oracle/network.
const std = @import("std");
const oh = @import("ohsnap"){};
const compat = @import("openai_compat.zig");
const api = @import("api.zig");
const a = std.testing.allocator;
const V = std.json.Value;

fn field(v: V, key: []const u8) V {
    return v.object.get(key) orelse .null;
}
fn str(v: V) []const u8 {
    return if (v == .string) v.string else "";
}
fn num(v: V) u64 {
    return if (v == .integer and v.integer >= 0) @intCast(v.integer) else 0;
}
const Summary = struct {
    text: std.ArrayListUnmanaged(u8) = .empty,
    thinking: std.ArrayListUnmanaged(u8) = .empty,
    calls: std.ArrayListUnmanaged(api.ToolCall) = .empty,
    stop: ?api.StopReason = null,
    err: []const u8 = "",
    usage: api.Usage = .{},
    stops: usize = 0,
    errors: usize = 0,
    fn deinit(s: *Summary, alloc: std.mem.Allocator) void {
        s.text.deinit(alloc);
        s.thinking.deinit(alloc);
        s.calls.deinit(alloc);
    }
    fn add(s: *Summary, alloc: std.mem.Allocator, ev: api.Event) !void {
        switch (ev) {
            .text => |t| try s.text.appendSlice(alloc, t),
            .thinking => |t| try s.thinking.appendSlice(alloc, t),
            .tool_call => |t| try s.calls.append(alloc, t),
            .stop => |t| {
                s.stop = t.reason;
                s.stops += 1;
            },
            .err => |t| {
                s.err = t;
                s.errors += 1;
            },
            .usage => |u| s.usage = u,
            else => return error.UnexpectedEvent,
        }
    }
};
const reasons = std.StaticStringMap(api.StopReason).initComptime(.{
    .{ "stop", .done }, .{ "toolUse", .tool }, .{ "length", .max_out }, .{ "error", .err },
});

fn replay(c: V) !void {
    const input = field(c, "input");
    const model_compat = field(field(input, "model"), "compat");
    const supports = if (model_compat == .object) field(model_compat, "supportsFinishReason") else V.null;
    var stream = compat.ChatStream.initFields(a);
    compat.enablePiDecoding(&stream, if (supports == .bool) supports.bool else true);
    defer deinitTestStream(&stream);
    const scripts = field(input, "scripts");
    const body = str(field(scripts.array.items[0], "wireBody"));
    var reader = std.Io.Reader.fixed(body);
    stream.body_rdr = &reader;
    var got: Summary = .{};
    defer got.deinit(a);
    while (try stream.stream.next()) |ev| try got.add(a, ev);
    const msg = field(field(c, "output"), "message");
    const want_stop = reasons.get(str(field(msg, "stopReason"))) orelse return error.BadFixture;
    try std.testing.expectEqual(want_stop, got.stop);
    try std.testing.expectEqual(@as(usize, 1), got.stops);
    try std.testing.expectEqualStrings(str(field(msg, "errorMessage")), got.err);
    try std.testing.expectEqual(@as(usize, if (want_stop == .err) 1 else 0), got.errors);
    var want_text: std.ArrayListUnmanaged(u8) = .empty;
    defer want_text.deinit(a);
    var want_thinking: std.ArrayListUnmanaged(u8) = .empty;
    defer want_thinking.deinit(a);
    const kinds = std.StaticStringMap(enum { text, thinking, tool_call }).initComptime(.{
        .{ "text", .text }, .{ "thinking", .thinking }, .{ "toolCall", .tool_call },
    });
    var calls: usize = 0;
    for (field(msg, "content").array.items) |block| switch (kinds.get(str(field(block, "type"))) orelse return error.BadFixture) {
        .text => try want_text.appendSlice(a, str(field(block, "text"))),
        .thinking => try want_thinking.appendSlice(a, str(field(block, "thinking"))),
        .tool_call => {
            if (want_stop == .err) continue;
            try std.testing.expect(calls < got.calls.items.len);
            const call = got.calls.items[calls];
            try std.testing.expectEqualStrings(str(field(block, "id")), call.id);
            try std.testing.expectEqualStrings(str(field(block, "name")), call.name);
            // Every frozen call is compared; partial/control/bad-escape cases
            // have no deferred-ID exemption after increment 2b wiring.
            const parsed = try std.json.parseFromSlice(V, a, call.args, .{});
            defer parsed.deinit();
            // Pi 1.4.0 (openai-completions.js:261) parses a finished call with
            // parseToolCallArguments: a non-strict (e.g. truncated) argument
            // string is `{}` + argumentsError, not the 0.85.1 partial prefix.
            if (call.arguments_error) |arg_msg| {
                try std.testing.expectEqualStrings("{}", call.args);
                try std.testing.expect(std.mem.indexOf(u8, arg_msg, "\n\nReceived arguments:\n") != null);
                calls += 1;
                continue;
            }
            const expected = try std.json.Stringify.valueAlloc(a, field(block, "arguments"), .{});
            defer a.free(expected);
            const actual = try std.json.Stringify.valueAlloc(a, parsed.value, .{});
            defer a.free(actual);
            try std.testing.expectEqualStrings(expected, actual);
            calls += 1;
        },
    };
    try std.testing.expectEqualStrings(want_text.items, got.text.items);
    try std.testing.expectEqualStrings(want_thinking.items, got.thinking.items);
    try std.testing.expectEqual(calls, got.calls.items.len);
    const usage = field(msg, "usage");
    try std.testing.expectEqual(num(field(usage, "input")), got.usage.in_tok);
    try std.testing.expectEqual(num(field(usage, "output")), got.usage.out_tok);
    try std.testing.expectEqual(num(field(usage, "totalTokens")), got.usage.tot_tok);
    try std.testing.expectEqual(num(field(usage, "cacheRead")), got.usage.cache_read);
    try std.testing.expectEqual(num(field(usage, "cacheWrite")), got.usage.cache_write);
}

/// Allocation-failure sweeps run over a resize-declining backing: whether an
/// in-place resize/remap succeeds depends on heap layout (notably on Windows),
/// which made std's checker nondeterministic. A plain leak-checked success run
/// keeps the in-place resize path exercised too.
fn sweepDeclining(comptime scenario: anytype) !void {
    var backing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(backing.allocator(), scenario, .{});
    try scenario(std.testing.allocator);
}

test "C06 CE4 frozen provider FIN EOF TOOL ERR vectors (40)" {
    // Only parse the contiguous first 40 cases: later HTTP-edge fixtures deliberately
    // contain lone UTF-16 surrogates that std.json rejects (outside this lane).
    const raw = @embedFile("core06b_provider_reference.json");
    const end = std.mem.indexOf(u8, raw, "    {\n      \"group\": \"P-HTTP\"") orelse return error.BadFixture;
    const prefix = std.mem.trimEnd(u8, raw[0..end], ", \r\n");
    const selected = try std.fmt.allocPrint(a, "{s}]}}", .{prefix});
    defer a.free(selected);
    const parsed = try std.json.parseFromSlice(V, a, selected, .{});
    defer parsed.deinit();
    const groups = std.StaticStringMap(void).initComptime(.{ .{ "P-FIN", {} }, .{ "P-EOF", {} }, .{ "P-TOOL", {} }, .{ "P-ERR", {} } });
    var count: usize = 0;
    var failures: usize = 0;
    for (field(parsed.value, "cases").array.items) |c| {
        if (!groups.has(str(field(c, "group")))) continue;
        count += 1;
        replay(c) catch |err| {
            std.debug.print("C06 vector {s}: {s}\n", .{ str(field(c, "id")), @errorName(err) });
            failures += 1;
        };
    }
    std.debug.print("C06 CE4 vectors: {d}, mismatches: {d}\n", .{ count, failures });
    try std.testing.expectEqual(@as(usize, 40), count);
    try std.testing.expectEqual(@as(usize, 0), failures);
}

test "C06 CE4 terminal ordering usage last and last finish wins" {
    var d = compat.PiDecoder.init(a, true);
    defer d.deinit();
    try d.feedLine("data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c\",\"function\":{\"name\":\"read\",\"arguments\":\"{}\"}}]},\"finish_reason\":\"stop\"}]}");
    try std.testing.expect(d.next() == null);
    try d.feedLine("data: {\"choices\":[{\"finish_reason\":\"length\"}],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":2,\"total_tokens\":12}}");
    try std.testing.expect(d.next() == null);
    try d.finish();
    var trace: std.ArrayListUnmanaged(u8) = .empty;
    defer trace.deinit(a);
    while (d.next()) |ev| switch (ev) {
        .tool_call => |t| {
            try trace.appendSlice(a, "call:");
            try trace.appendSlice(a, t.id);
            try trace.append(a, ';');
        },
        .stop => |s| {
            try trace.appendSlice(a, @tagName(s.reason));
            try trace.append(a, ';');
        },
        .usage => |u| {
            try std.testing.expectEqual(@as(u64, 12), u.tot_tok);
            try trace.appendSlice(a, "usage");
        },
        else => return error.UnexpectedEvent,
    };
    try oh.snap(@src(),
        \\[]u8
        \\  "call:c;max_out;usage"
    ).expectEqual(trace.items);
    try d.finish();
    try d.feedLine("data: {\"error\":\"late\"}");
    try std.testing.expect(d.next() == null);
}

test "C06 CE15 errors are terminal and truthy SDK error shapes" {
    const cases = [_]struct { data: []const u8, want: []const u8 }{
        .{ .data = "{\"error\":42}", .want = "42" },
        .{ .data = "{\"error\":{\"message\":true}}", .want = "true" },
        .{ .data = "{\"error\":{\"message\":\"\"}}", .want = "{\"message\":\"\"}" },
        .{ .data = "{\"error\":{}}", .want = "{}" },
        .{ .data = "{\"choices\":", .want = "Unexpected end of JSON input" },
    };
    for (cases) |c| {
        var d = compat.PiDecoder.init(a, false);
        defer d.deinit();
        const line = try std.fmt.allocPrint(a, "data: {s}", .{c.data});
        defer a.free(line);
        try d.feedLine(line);
        try d.feedLine("data: {\"choices\":[{\"delta\":{\"content\":\"unreachable\"},\"finish_reason\":\"stop\"}]}");
        try d.finish();
        var s: Summary = .{};
        defer s.deinit(a);
        while (d.next()) |ev| try s.add(a, ev);
        try std.testing.expectEqualStrings(c.want, s.err);
        try std.testing.expectEqual(api.StopReason.err, s.stop);
        try std.testing.expectEqual(@as(usize, 1), s.errors);
        try std.testing.expectEqual(@as(usize, 0), s.text.items.len);
    }
}

fn allocationScenario(alloc: std.mem.Allocator) !void {
    const tails = [_][]const u8{
        "data: {\"choices\":[{\"finish_reason\":\"tool_calls\"}]}",
        "data: {\"choices\":[{\"finish_reason\":\"content_filter\"}]}",
        "data: {\"error\":{\"message\":{\"why\":\"no\"},\"metadata\":{\"raw\":[\"detail\",null,{\"code\":4}]}}}",
        "data: {\"choices\":",
        "data: {}",
    };
    for (tails) |tail| {
        var d = compat.PiDecoder.init(alloc, true);
        defer d.deinit();
        try d.feedLine("data: {\"choices\":[{\"delta\":{\"content\":\"partial\",\"tool_calls\":[{\"id\":\"c\",\"function\":{\"name\":\"read\",\"arguments\":\"{\"}}]}}]}");
        while (d.next()) |_| {}
        try d.feedLine("data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"id\":\"c\",\"function\":{\"arguments\":\"}\"}}]}}],\"usage\":{\"total_tokens\":7}}");
        try d.feedLine(tail);
        try d.finish();
        var s: Summary = .{};
        defer s.deinit(alloc);
        while (d.next()) |ev| try s.add(alloc, ev);
        try std.testing.expectEqual(@as(usize, 1), s.stops);
    }
}

test "C06 CE15 all decoder allocation failures" {
    try sweepDeclining(allocationScenario);
}

// Test streams have no HTTP Request. Release only initialized fields, not req.
fn deinitTestStream(s: *compat.ChatStream) void {
    if (s.ext.pi) |*d| d.deinit();
    s.queue.deinit(s.alloc);
    s.tool_name.deinit(s.alloc);
    s.tool_args.deinit(s.alloc);
    s.arena.deinit();
}

test "C06 CE14 native stream still flushes inline unknown is done and enum stable" {
    var stream = compat.ChatStream.initFields(a);
    defer deinitTestStream(&stream);
    const first = try stream.parseSseData("{\"choices\":[{\"delta\":{\"tool_calls\":[{\"id\":\"c\",\"index\":0,\"function\":{\"name\":\"read\",\"arguments\":\"{}\"}}]},\"finish_reason\":\"eos\"}]}");
    const call = first orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("c", call.tool_call.id);
    const stop = try stream.stream.next() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(api.StopReason.done, stop.stop.reason);
    try std.testing.expectEqual(api.StopReason.done, compat.stopReason("content_filter"));
    try std.testing.expectEqual(@as(u3, 4), @intFromEnum(api.StopReason.err));
    // Legacy lists are empty after native finish; release their retained capacity.
    stream.ext.tool_calls.deinit(a);
}

test "C06 CE15 stream EOF null reader HTTP error and read failure" {
    var missing = compat.ChatStream.initFields(a);
    compat.enablePiDecoding(&missing, true);
    defer deinitTestStream(&missing);
    const err = try missing.stream.next() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("Stream ended without finish_reason", err.err);
    const stop = try missing.stream.next() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(api.StopReason.err, stop.stop.reason);
    try std.testing.expect(try missing.stream.next() == null);

    var http = compat.ChatStream.initFields(a);
    compat.enablePiDecoding(&http, true);
    defer deinitTestStream(&http);
    http.err_mode = true;
    http.err_text = "400 existing HTTP text";
    try std.testing.expectEqualStrings("400 existing HTTP text", (try http.stream.next() orelse return error.TestUnexpectedResult).err);
    try std.testing.expectEqual(api.StopReason.err, (try http.stream.next() orelse return error.TestUnexpectedResult).stop.reason);
    try std.testing.expect(try http.stream.next() == null);

    var broken = compat.ChatStream.initFields(a);
    compat.enablePiDecoding(&broken, false);
    defer deinitTestStream(&broken);
    var r: std.Io.Reader = .{ .vtable = &.{ .stream = struct {
        fn read(_: *std.Io.Reader, _: *std.Io.Writer, _: std.Io.Limit) std.Io.Reader.StreamError!usize {
            return error.ReadFailed;
        }
    }.read }, .buffer = &.{}, .seek = 0, .end = 0 };
    broken.body_rdr = &r;
    try std.testing.expectEqualStrings("terminated", (try broken.stream.next() orelse return error.TestUnexpectedResult).err);
    try std.testing.expectEqual(api.StopReason.err, (try broken.stream.next() orelse return error.TestUnexpectedResult).stop.reason);
    try std.testing.expect(try broken.stream.next() == null);
}

test "thinking history A4 HTTP failure snapshot retains reason and exact diagnostic" {
    var http = compat.ChatStream.initFields(a);
    compat.enablePiDecoding(&http, true);
    defer deinitTestStream(&http);
    http.err_mode = true;
    http.err_text = "400 existing HTTP text";
    const first = try http.stream.next() orelse return error.MissingHttpError;
    try std.testing.expectEqualStrings("400 existing HTTP text", first.err);
    var before = (try http.stream.copyPiAssistant(a)) orelse return error.MissingSnapshot;
    defer before.deinit();
    try std.testing.expect(before.value.stop_reason == .err);
    try std.testing.expectEqualStrings("400 existing HTTP text", before.value.error_message orelse return error.MissingHttpDiagnostic);
    const stop = try http.stream.next() orelse return error.MissingHttpStop;
    try std.testing.expectEqual(api.StopReason.err, stop.stop.reason);
    try std.testing.expect(try http.stream.next() == null);
    var after = (try http.stream.copyPiAssistant(a)) orelse return error.MissingSnapshot;
    defer after.deinit();
    try std.testing.expect(after.value.stop_reason == .err);
    try std.testing.expectEqualStrings("400 existing HTTP text", after.value.error_message orelse return error.MissingHttpDiagnostic);
}

test "thinking history transport exception snapshot finalizes private details without extra display events" {
    var s = compat.ChatStream.initFields(a);
    compat.enablePiDecoding(&s, true);
    defer deinitTestStream(&s);
    var reader = std.Io.Reader.fixed(
        "data: {\"choices\":[{\"delta\":{\"reasoning_details\":[{\"type\":\"reasoning.encrypted\",\"data\":\"opaque\"}]}}]}\n\n" ++
        "data: {\"usage\":{\"prompt_tokens\":1e400},\"choices\":[]}\n\n");
    s.body_rdr = &reader;
    try std.testing.expectError(error.InvalidProviderUsage, s.stream.next());
    var owned = (try s.stream.copyPiAssistant(a)) orelse return error.MissingSnapshot;
    defer owned.deinit();
    try std.testing.expect(owned.value.stop_reason == .err);
    try std.testing.expectEqualStrings("[{\"type\":\"reasoning.encrypted\",\"data\":\"opaque\"}]", owned.value.content[0].thinking.signature orelse return error.MissingFinalDetails);
}

fn clientOriginAllocations(alloc: std.mem.Allocator) !void {
    const provider: [8192]u8 = @splat('p');
    var client = try compat.Client.init(alloc, .{
        .dialect = .chat_completions, .base_url = "https://decoder.invalid/v1",
        .pi = .{ .provider = &provider, .id = "model" },
    });
    defer client.deinit();
    try std.testing.expectEqualStrings(&provider, client.pi_provider);
    try std.testing.expect(client.pi_provider.ptr != &provider);
}

test "thinking history client origin remains owned when identity grows arena and on OOM" {
    try sweepDeclining(clientOriginAllocations);
}

fn clientAllocations(alloc: std.mem.Allocator) !void {
    var client = try compat.Client.init(alloc, .{
        .dialect = .chat_completions, .base_url = "https://decoder.invalid/v1",
        .pi = .{ .compat = .{ .entries = &.{.{ .key = "supportsFinishReason", .value = .{ .bool = false } }} } },
    });
    defer client.deinit();
    try std.testing.expect(!client.pi_supports_finish_reason);
    try std.testing.expect(client.pi != null);
}

test "C06 capability defaults override null refusal and client lifetime allocation failures" {
    try std.testing.expect(try compat.piSupportsFinishReason(.{}));
    try std.testing.expect(try compat.piSupportsFinishReason(.{ .entries = &.{.{ .key = "supportsFinishReason", .value = .null }} }));
    try std.testing.expectError(error.UnknownCompat, compat.piSupportsFinishReason(.{ .entries = &.{.{ .key = "supportsFinishReason", .value = .{ .string = "false" } }} }));
    try sweepDeclining(clientAllocations);
}

fn adapterAllocations(alloc: std.mem.Allocator) !void {
    var s = compat.ChatStream.initFields(alloc);
    compat.enablePiDecoding(&s, true);
    defer deinitTestStream(&s);
    var reader = std.Io.Reader.fixed("data: {\"choices\":[{\"delta\":{\"content\":\"partial\"},\"finish_reason\":\"stop\"}]}\n\ndata: {\"error\":\"after finish\"}\n\n");
    s.body_rdr = &reader;
    var summary: Summary = .{};
    defer summary.deinit(alloc);
    while (try s.stream.next()) |ev| try summary.add(alloc, ev);
    try std.testing.expectEqual(api.StopReason.err, summary.stop);
    try std.testing.expectEqualStrings("\"after finish\"", summary.err);
}

test "C06 CE15 stream adapter allocation failures" {
    try sweepDeclining(adapterAllocations);
}

test "C06 CE15 boundary falsy errors duplicate keys usage fallback and borrowed input" {
    var d = compat.PiDecoder.init(a, true);
    defer d.deinit();
    for ([_][]const u8{ "null", "false", "0", "\"\"" }) |value| {
        const line = try std.fmt.allocPrint(a, "data: {{\"error\":{s}}}", .{value});
        defer a.free(line);
        try d.feedLine(line);
        try std.testing.expect(d.next() == null);
    }
    var buf: [512]u8 = undefined;
    const line = try std.fmt.bufPrint(&buf, "data: {{\"choices\":[{{\"delta\":{{\"content\":\"old\",\"content\":\"kept\",\"reasoning_content\":\"\",\"reasoning\":\"why\",\"reasoning_text\":\"duplicate\"}},\"usage\":{{\"prompt_tokens\":10,\"prompt_tokens_details\":{{\"cached_tokens\":3,\"cache_write_tokens\":2}},\"completion_tokens\":1}},\"finish_reason\":\"stop\"}}]}}", .{});
    try d.feedLine(line);
    @memset(&buf, 'x');
    try d.finish();
    var summary: Summary = .{};
    defer summary.deinit(a);
    while (d.next()) |ev| try summary.add(a, ev);
    const rendered = try std.fmt.allocPrint(a, "text={s};thinking={s};input={d};output={d};read={d};write={d};total={d};stop={s}", .{ summary.text.items, summary.thinking.items, summary.usage.in_tok, summary.usage.out_tok, summary.usage.cache_read, summary.usage.cache_write, summary.usage.tot_tok, @tagName(summary.stop orelse return error.TestUnexpectedResult) });
    defer a.free(rendered);
    try oh.snap(@src(),
        \\[]u8
        \\  "text=kept;thinking=why;input=5;output=1;read=3;write=2;total=11;stop=done"
    ).expectEqual(rendered);
}

test "C06 CE15 malformed class never becomes success and read line boundary fails closed" {
    var d = compat.PiDecoder.init(a, false);
    defer d.deinit();
    try d.feedLine("data: nope");
    try d.finish();
    const e = d.next() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("Invalid JSON in SSE data", e.err);
    try std.testing.expectEqual(api.StopReason.err, (d.next() orelse return error.TestUnexpectedResult).stop.reason);
    var stream = compat.ChatStream.initFields(a);
    compat.enablePiDecoding(&stream, false);
    defer deinitTestStream(&stream);
    var tiny = [_]u8{ 'd', 'a', 't', 'a' };
    var r: std.Io.Reader = .{ .vtable = &.{ .stream = struct {
        fn read(_: *std.Io.Reader, _: *std.Io.Writer, _: std.Io.Limit) std.Io.Reader.StreamError!usize {
            return error.ReadFailed;
        }
    }.read }, .buffer = &tiny, .seek = 0, .end = tiny.len };
    stream.body_rdr = &r;
    try std.testing.expectEqualStrings("terminated", (try stream.stream.next() orelse return error.TestUnexpectedResult).err);
    try std.testing.expectEqual(api.StopReason.err, (try stream.stream.next() orelse return error.TestUnexpectedResult).stop.reason);
    try std.testing.expect(try stream.stream.next() == null);
}

test "C06 CE4 late ID latest alias and first-seen block order" {
    var d = compat.PiDecoder.init(a, false);
    defer d.deinit();
    try d.feedData("{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":9,\"function\":{\"name\":\"read\",\"arguments\":\"{\"}},{\"index\":2,\"id\":\"shared\",\"function\":{\"name\":\"write\",\"arguments\":\"{}\"}}]}}]}");
    try d.feedData("{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":9,\"id\":\"late\",\"function\":{\"arguments\":\"}\"}},{\"index\":9,\"id\":\"shared\"}]}}]}");
    try d.feedData("{\"choices\":[{\"delta\":{\"tool_calls\":[{\"id\":\"shared\",\"function\":{\"arguments\":\" \"}}]}}]}");
    // The latest alias still appends to the first block. Serialization below
    // projects its parsed value, so assert raw accumulation independently.
    try std.testing.expectEqualStrings("{} ", d.tools.items[0].args.items);
    try std.testing.expectEqualStrings("{}", d.tools.items[1].args.items);
    try d.finish();
    var trace: std.ArrayListUnmanaged(u8) = .empty;
    defer trace.deinit(a);
    while (d.next()) |ev| switch (ev) {
        .tool_call => |t| {
            const row = try std.fmt.allocPrint(a, "{s}:{s}:{s};", .{ t.id, t.name, t.args });
            defer a.free(row);
            try trace.appendSlice(a, row);
        },
        .stop => |s| try trace.appendSlice(a, @tagName(s.reason)),
        else => return error.UnexpectedEvent,
    };
    try oh.snap(@src(),
        \\[]u8
        \\  "late:read:{};shared:write:{};tool"
    ).expectEqual(trace.items);
}

test "C06 CE15 nullish cache usage selects both fallback levels" {
    const chunks = [_][]const u8{
        "{\"prompt_tokens\":10,\"prompt_tokens_details\":{\"cached_tokens\":null},\"prompt_cache_hit_tokens\":4}",
        "{\"prompt_tokens\":10,\"prompt_tokens_details\":{\"cached_tokens\":null},\"prompt_cache_hit_tokens\":null,\"cached_tokens\":4}",
    };
    for (chunks) |chunk| {
        var d = compat.PiDecoder.init(a, false);
        defer d.deinit();
        const data = try std.fmt.allocPrint(a, "{{\"usage\":{s}}}", .{chunk});
        defer a.free(data);
        try d.feedData(data);
        try d.finish();
        var summary: Summary = .{};
        defer summary.deinit(a);
        while (d.next()) |ev| try summary.add(a, ev);
        const rendered = try std.fmt.allocPrint(a, "input={d};read={d};total={d};stop={s}", .{ summary.usage.in_tok, summary.usage.cache_read, summary.usage.tot_tok, @tagName(summary.stop orelse return error.TestUnexpectedResult) });
        defer a.free(rendered);
        try oh.snap(@src(),
            \\[]u8
            \\  "input=6;read=4;total=10;stop=done"
        ).expectEqual(rendered);
    }
}

test "C06 CE15 local abort ends silently instead of stopless EOF" {
    const Wake = struct {
        var calls: usize = 0;
        fn abort(_: *api.Aborter) void {
            calls += 1;
        }
    };
    Wake.calls = 0;
    var s = compat.ChatStream.initFields(a);
    // No HTTP Request in this test: stand in for the transport's wakeup aborter.
    s.aborter.vt = &.{ .abort = Wake.abort };
    compat.enablePiDecoding(&s, true);
    defer deinitTestStream(&s);
    const aborter = s.stream.aborter() orelse return error.TestUnexpectedResult;
    aborter.abort();
    try std.testing.expectEqual(@as(usize, 1), Wake.calls);
    try std.testing.expect(try s.stream.next() == null);
    try std.testing.expect(try s.stream.next() == null);

    var during = compat.ChatStream.initFields(a);
    during.aborter.vt = &.{ .abort = Wake.abort };
    compat.enablePiDecoding(&during, true);
    defer deinitTestStream(&during);
    const AbortingReader = struct {
        reader: std.Io.Reader,
        aborter: *api.Aborter,
        fn read(r: *std.Io.Reader, _: *std.Io.Writer, _: std.Io.Limit) std.Io.Reader.StreamError!usize {
            const self: *@This() = @fieldParentPtr("reader", r);
            self.aborter.abort();
            return error.ReadFailed;
        }
    };
    var reader: AbortingReader = .{
        .reader = .{ .vtable = &.{ .stream = AbortingReader.read }, .buffer = &.{}, .seek = 0, .end = 0 },
        .aborter = during.stream.aborter() orelse return error.TestUnexpectedResult,
    };
    during.body_rdr = &reader.reader;
    try std.testing.expect(try during.stream.next() == null);
    try std.testing.expectEqual(@as(usize, 2), Wake.calls);
}

test "C06 CE15 usage exceeds integer event capacity fails closed" {
    var d = compat.PiDecoder.init(a, false);
    defer d.deinit();
    // Event.Usage uses u64, unlike JS Number. Reject rather than trap or wrap.
    try std.testing.expectError(error.InvalidProviderUsage, d.feedData("{\"usage\":{\"prompt_tokens\":1e100}}"));
}

test "thinking history F2 usage sums that exceed the exportable domain are rejected at decode" {
    // Two valid counters near 1e19 overflow u64 when summed: no saturation.
    var s = compat.ChatStream.initFields(a);
    compat.enablePiDecoding(&s, true);
    defer deinitTestStream(&s);
    var reader = std.Io.Reader.fixed("data: {\"usage\":{\"prompt_tokens\":1e19,\"completion_tokens\":1e19},\"choices\":[]}\n\n");
    s.body_rdr = &reader;
    try std.testing.expectError(error.InvalidProviderUsage, s.stream.next());
    var owned = (try s.stream.copyPiAssistant(a)) orelse return error.MissingSnapshot;
    defer owned.deinit();
    try std.testing.expect(owned.value.usage == null);
    // A single counter at the largest binary64 below 2^64 is still accepted.
    var ok = compat.PiDecoder.init(a, false);
    defer ok.deinit();
    try ok.feedData("{\"usage\":{\"prompt_tokens\":18446744073709549568}}");
    // A sum that fits u64 but rounds to 2^64 as binary64 is not exportable.
    var rounded = compat.PiDecoder.init(a, false);
    defer rounded.deinit();
    try std.testing.expectError(error.InvalidProviderUsage, rounded.feedData("{\"usage\":{\"prompt_tokens\":18446744073709549568,\"completion_tokens\":2047}}"));
}

test "thinking history F6 HTTP error mode without text is an invariant failure" {
    var http = compat.ChatStream.initFields(a);
    compat.enablePiDecoding(&http, true);
    defer deinitTestStream(&http);
    http.err_mode = true;
    http.err_text = null;
    try std.testing.expectError(error.MissingHttpErrorText, http.stream.next());
}

test "C06 CE4 SSE raw metadata appended once" {
    const cases = [_]struct { data: []const u8, want: []const u8 }{
        .{ .data = "{\"error\":{\"message\":\"bad\",\"metadata\":{\"raw\":\"detail\"}}}", .want = "bad\ndetail" },
        .{ .data = "{\"error\":{\"message\":\"bad detail\",\"metadata\":{\"raw\":\"detail\"}}}", .want = "bad detail" },
        .{ .data = "{\"error\":{\"message\":\"bad\",\"metadata\":{\"raw\":[\"detail\",null,{}]}}}", .want = "bad\ndetail,,[object Object]" },
    };
    for (cases) |c| {
        var d = compat.PiDecoder.init(a, true);
        defer d.deinit();
        try d.feedData(c.data);
        try std.testing.expectEqualStrings(c.want, (d.next() orelse return error.TestUnexpectedResult).err);
        try std.testing.expectEqual(api.StopReason.err, (d.next() orelse return error.TestUnexpectedResult).stop.reason);
        try std.testing.expect(d.next() == null);
    }
}

// A server that splits `<think>` itself sends the end of the reasoning and the
// start of the answer in one delta when the closing tag falls inside a chunk.
// Decoded text first, the answer was split around the thinking block: "Hal",
// then the thinking, then "agarad" in a block of its own.
test "C06 a delta that carries reasoning and text yields the reasoning first" {
    var d = compat.PiDecoder.init(a, true);
    defer d.deinit();
    try d.feedLine("data: {\"choices\":[{\"delta\":{\"content\":\"Hal\",\"reasoning_content\":\"No tools needed.\"}}]}");
    try d.feedLine("data: {\"choices\":[{\"delta\":{\"content\":\"agarad\"},\"finish_reason\":\"stop\"}]}");
    try d.finish();
    var order: std.ArrayListUnmanaged(u8) = .empty;
    defer order.deinit(a);
    var text: std.ArrayListUnmanaged(u8) = .empty;
    defer text.deinit(a);
    while (d.next()) |ev| switch (ev) {
        .thinking => try order.append(a, 'k'),
        .text => |t| {
            try order.append(a, 't');
            try text.appendSlice(a, t);
        },
        else => {},
    };
    try std.testing.expectEqualStrings("ktt", order.items);
    try std.testing.expectEqualStrings("Halagarad", text.items);
}

test "C06 the native stream yields a delta's reasoning before its text" {
    var stream = compat.ChatStream.initFields(a);
    defer deinitTestStream(&stream);
    const first = try stream.parseSseData("{\"choices\":[{\"delta\":{\"content\":\"Hal\",\"reasoning_content\":\"No tools needed.\"}}]}") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("No tools needed.", first.thinking);
    const second = try stream.stream.next() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("Hal", second.text);
}


