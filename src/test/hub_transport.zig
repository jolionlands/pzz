//! MW02 actual loopback transport tests. Expectations are independent wire fixtures.
const std = @import("std");
const hubnames = @import("../core/names.zig");
const testing = std.testing;
const iog = @import("iog");
const http = @import("../core/mcp/http_client.zig");
const client = @import("../core/mcp/client.zig");
const manager = @import("../core/mcp/manager.zig");
const hub = @import("../core/providers/hub.zig");
const handler_mod = @import("../core/tools/mcp_tool.zig");
const shared = @import("../core/tools/shared.zig");
const mock = @import("mcp_http_mock.zig");
const deadline_mock = @import("mcp_deadline_mock.zig");
const OhSnap = @import("ohsnap");

const alloc = testing.allocator;
const request_id = "76aca87d-4c7a-40d2-833a-41fca9c08a55";
const text_result = "{\"content\":[{\"type\":\"text\",\"text\":\"answer\"}]}";

const Fixture = struct {
    server: mock.Server,
    thread: ?std.Thread = null,
    url: []u8,

    fn init(replies: []const mock.CallReply) !Fixture {
        var server = try mock.Server.init(alloc, .{ .call_replies = replies });
        errdefer server.deinit();
        return .{ .server = server, .url = try server.urlAlloc(alloc, "/mcp") };
    }

    fn start(self: *Fixture) !void {
        self.thread = try self.server.spawn();
    }

    fn finish(self: *Fixture) !void {
        if (self.thread) |thread| {
            self.thread = null;
            try self.server.join(thread);
        }
    }

    fn deinit(self: *Fixture) void {
        self.finish() catch @panic("MW02 mock failed");
        self.server.deinit();
        alloc.free(self.url);
    }

    fn connect(self: *Fixture, timeout_ms: u64) !*http.Client {
        return http.Client.start(alloc, .{ .name = "mock", .command = "", .url = self.url, .timeout_ms = timeout_ms }, .{});
    }

    fn prepared(self: *Fixture, timeout_ms: u32) !hub.Prepared {
        return hub.prepare(alloc, .{
            .connection = .{
                .base_url = self.url, .mcp_url = self.url,
                .credential = .{ .environment = "MW02_SYNTHETIC_REFERENCE" },
                .identity = "mw02-identity", .client_host = "mw02-host",
                .harness_version = "pz/mw02", .timeout_ms = timeout_ms,
            },
            .catalog_json = "{\"providers\":[{\"name\":\"mock\",\"models\":[\"chosen\"]}]}",
            .selected_model = "chosen",
        });
    }

    fn connectPrepared(self: *Fixture, reader: *Reader, timeout_ms: u32) !*http.Client {
        var state = try self.prepared(timeout_ms);
        defer state.deinit();
        return http.Client.start(alloc, .{ .name = hubnames.real("hub"), .command = "", .url = self.url }, .{
            .hub = .{ .connection = state.connection, .reader = reader.interface() },
        });
    }
};

const Reader = struct {
    calls: std.atomic.Value(usize) = .init(0),
    fn read(context: ?*anyopaque, _: hub.Credential, destination: []u8) !usize {
        const self: *Reader = @ptrCast(@alignCast(context.?));
        _ = self.calls.fetchAdd(1, .acq_rel);
        const token = "mw02-synthetic-token";
        @memcpy(destination[0..token.len], token);
        return token.len;
    }
    fn interface(self: *Reader) hub.SecretReader {
        return .{ .context = self, .read = read };
    }
};

const Approval = struct {
    gate: manager.Gate = .{ .vt = &manager.Gate.Bind(@This(), decide).vt },
    fn decide(_: *@This(), _: []const u8, _: []const u8) !manager.Decision {
        return .allow_once;
    }
};

fn expectError(want: anyerror, actual: anyerror!client.CallOutcome) !void {
    if (actual) |outcome| {
        outcome.deinit(alloc);
        return error.TestUnexpectedSuccess;
    } else |err| try testing.expectEqual(want, err);
}

fn expectOk(actual: client.CallOutcome) !void {
    defer actual.deinit(alloc);
    switch (actual) {
        .ok => |result| try testing.expect(!result.is_error),
        .rpc_error => return error.TestUnexpectedRpcError,
    }
}

fn callBody(server: *const mock.Server, ordinal: usize) !std.json.Parsed(std.json.Value) {
    var index: usize = 0;
    for (server.seen.items) |seen| {
        if (!std.mem.eql(u8, seen.method, "tools/call")) continue;
        if (index == ordinal) return std.json.parseFromSlice(std.json.Value, alloc, seen.body, .{ .allocate = .alloc_always });
        index += 1;
    }
    return error.TestMissingCall;
}

test "MW02 requested string identity is emitted on actual JSON HTTP" {
    var fixture = try Fixture.init(&.{.{ .result_json = text_result }});
    defer fixture.deinit();
    try fixture.start();
    const connection = try fixture.connect(2000);
    defer connection.close();
    try expectOk(try connection.callTool(alloc, "echo", null, .{ .request_id = request_id }));
    try fixture.finish();
    var body = try callBody(&fixture.server, 0);
    defer body.deinit();
    const id_json = try std.json.Stringify.valueAlloc(alloc, body.value.object.get("id").?, .{});
    defer alloc.free(id_json);
    const oh = OhSnap{};
    try oh.snap(@src(),
        \\[]u8
        \\  ""76aca87d-4c7a-40d2-833a-41fca9c08a55""
    ).expectEqual(id_json);
    try testing.expectEqual(@as(usize, 1), fixture.server.calls.load(.acquire));
}

test "MW02 matching string JSON and SSE replies are accepted" {
    for ([_]bool{ false, true }) |sse| {
        var fixture = try Fixture.init(&.{.{ .result_json = text_result, .id_json = "\"76aca87d-4c7a-40d2-833a-41fca9c08a55\"", .sse = sse }});
        defer fixture.deinit();
        try fixture.start();
        const connection = try fixture.connect(2000);
        defer connection.close();
        try expectOk(try connection.callTool(alloc, "echo", null, .{ .request_id = request_id }));
        try fixture.finish();
        try testing.expectEqual(@as(usize, 1), fixture.server.calls.load(.acquire));
    }
}

test "MW02 wrong string or integer JSON identity never publishes success" {
    for ([_][]const u8{ "\"wrong\"", "2" }) |id| {
        var fixture = try Fixture.init(&.{.{ .result_json = text_result, .id_json = id }});
        defer fixture.deinit();
        try fixture.start();
        const connection = try fixture.connect(2000);
        defer connection.close();
        try expectError(error.UnexpectedResponse, connection.callTool(alloc, "echo", null, .{ .request_id = "2" }));
        try fixture.finish();
        try testing.expectEqual(@as(usize, 1), fixture.server.calls.load(.acquire));
    }
}

test "MW02 SSE ignores unrelated typed IDs and matches exact string" {
    const unrelated = "data: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\"}\n\ndata: {\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"wrong integer\"}]}}\n\ndata: {\"jsonrpc\":\"2.0\",\"id\":\"other\",\"result\":{}}\n\n";
    var fixture = try Fixture.init(&.{.{ .result_json = text_result, .id_json = "\"2\"", .sse = true, .prefix = unrelated, .suffix = "data: [DONE]\n\n" }});
    defer fixture.deinit();
    try fixture.start();
    const connection = try fixture.connect(2000);
    defer connection.close();
    const outcome = try connection.callTool(alloc, "echo", null, .{ .request_id = "2" });
    defer outcome.deinit(alloc);
    const result = switch (outcome) { .ok => |value| value, .rpc_error => return error.TestUnexpectedRpcError };
    const oh = OhSnap{};
    try oh.snap(@src(),
        \\[]const u8
        \\  "answer"
    ).expectEqual(@as([]const u8, result.text));
}

test "MW02 HTTP SSE DONE EOF and wrong-only events have no reply" {
    for ([_][]const u8{
        "data: [DONE]\n\n",
        "data: {\"jsonrpc\":\"2.0\",\"id\":\"other\",\"result\":{}}\n\n",
        "data: {\"jsonrpc\":\"2.0\",\"id\":\"wanted\",\"result\":{}}",
        "data: {\"jsonrpc\":\"1.0\",\"id\":\"wanted\",\"result\":{}}\n\n",
    }) |body| {
        var fixture = try Fixture.init(&.{.{ .raw_body = body, .sse = true }});
        defer fixture.deinit();
        try fixture.start();
        const connection = try fixture.connect(2000);
        defer connection.close();
        try expectError(error.NoReply, connection.callTool(alloc, "echo", null, .{ .request_id = "wanted" }));
    }
}

test "MW02 ordinary integer JSON and SSE calls retain typed identity" {
    for ([_]bool{ false, true }) |sse| {
        var fixture = try Fixture.init(&.{.{ .result_json = text_result, .sse = sse }});
        defer fixture.deinit();
        try fixture.start();
        const connection = try fixture.connect(2000);
        defer connection.close();
        try expectOk(try connection.callTool(alloc, "echo", null, .{}));
        try fixture.finish();
        var body = try callBody(&fixture.server, 0);
        defer body.deinit();
        try testing.expect(body.value.object.get("id").? == .integer);
        try testing.expectEqual(@as(i64, 2), body.value.object.get("id").?.integer);
    }
}

test "MW02 reserved activity uses prepared identity and exact RPC correlation" {
    var fixture = try Fixture.init(&.{.{ .result_json = text_result }});
    defer fixture.deinit();
    try fixture.start();
    var reader: Reader = .{};
    const connection = try fixture.connectPrepared(&reader, 2000);
    defer connection.close();
    var activity = try std.json.parseFromSlice(std.json.Value, alloc, "{\"source_kind\":\"pz\",\"session_id\":\"session-a\",\"client_request_id\":\"caller-wrong\"}", .{});
    defer activity.deinit();
    try expectOk(try connection.callTool(alloc, "echo", null, .{ .request_id = request_id, .hub_activity = activity.value }));
    try fixture.finish();
    var body = try callBody(&fixture.server, 0);
    defer body.deinit();
    const params = body.value.object.get("params").?;
    const meta = params.object.get("_meta") orelse return error.TestMissingMetadata;
    const activity_wire = meta.object.get("hub_activity").?;
    const summary = try std.json.Stringify.valueAlloc(alloc, .{
        .rpc_id = body.value.object.get("id").?,
        .activity = activity_wire,
        .input_id = activity.value.object.get("client_request_id").?,
        .identity = mock.headerValue(fixture.server.headAt(2), "x-hub-identity"),
        .host = mock.headerValue(fixture.server.headAt(2), "x-hub-client-host"),
        .harness = mock.headerValue(fixture.server.headAt(2), "x-hub-harness-version"),
    }, .{});
    defer alloc.free(summary);
    const oh = OhSnap{};
    try oh.snap(@src(),
        \\[]u8
        \\  "{"rpc_id":"76aca87d-4c7a-40d2-833a-41fca9c08a55","activity":{"source_kind":"pz","session_id":"session-a","client_request_id":"76aca87d-4c7a-40d2-833a-41fca9c08a55"},"input_id":"caller-wrong","identity":"mw02-identity","host":"mw02-host","harness":"pz/mw02"}"
    ).expectEqual(summary);
}

test "MW02 long request override does not change the next base deadline" {
    var fixture = try Fixture.init(&.{
        .{ .result_json = text_result, .delay_ms = 300, .allow_disconnect = true },
        .{ .result_json = text_result, .delay_ms = 300, .allow_disconnect = true },
    });
    defer fixture.deinit();
    try fixture.start();
    const connection = try fixture.connect(2000);
    defer connection.close();
    // Inject the short base after startup so this test measures tools/call.
    connection.timeout_ms = 100;
    try expectOk(try connection.callTool(alloc, "echo", null, .{ .timeout_ms = 1000 }));
    try testing.expectEqual(@as(u64, 100), connection.timeout_ms);
    const before = std.Io.Clock.now(.awake, iog.get());
    try expectError(error.Timeout, connection.callTool(alloc, "echo", null, .{}));
    try testing.expect(before.durationTo(std.Io.Clock.now(.awake, iog.get())).nanoseconds < 250 * std.time.ns_per_ms);
    try expectError(error.ClientClosed, connection.callTool(alloc, "echo", null, .{}));
    try fixture.finish();
    try testing.expectEqual(@as(usize, 2), fixture.server.calls.load(.acquire));
}

test "MW02 short override bounds head body and dripping SSE with one deadline" {
    const stages = [_]@FieldType(mock.CallReply, "stage"){ .head, .body, .drip };
    for (stages) |stage| {
        var fixture = try Fixture.init(&.{.{ .result_json = text_result, .sse = stage == .drip, .stage = stage, .delay_ms = 300, .allow_disconnect = true }});
        defer fixture.deinit();
        try fixture.start();
        const connection = try fixture.connect(2000);
        defer connection.close();
        const before = std.Io.Clock.now(.awake, iog.get());
        try expectError(error.Timeout, connection.callTool(alloc, "echo", null, .{ .timeout_ms = 80 }));
        try testing.expect(before.durationTo(std.Io.Clock.now(.awake, iog.get())).nanoseconds < 250 * std.time.ns_per_ms);
        try fixture.finish();
        try testing.expectEqual(@as(usize, 1), fixture.server.calls.load(.acquire));
    }
}

test "MW02 actual HTTP body limit rejects over sixteen MiB" {
    const oversized = try alloc.alloc(u8, http.max_body_bytes + 1);
    defer alloc.free(oversized);
    @memset(oversized, 'x');
    for ([_]bool{ false, true }) |sse| {
        var fixture = try Fixture.init(&.{.{ .raw_body = oversized, .sse = sse, .allow_disconnect = true }});
        defer fixture.deinit();
        try fixture.start();
        const connection = try fixture.connect(5000);
        defer connection.close();
        try expectError(error.BodyTooLarge, connection.callTool(alloc, "echo", null, .{}));
    }
}

test "MW02 invalid options precede secret resolution request count and network" {
    var fixture = try Fixture.init(&.{});
    defer fixture.deinit();
    try fixture.start();
    var reader: Reader = .{};
    const connection = try fixture.connectPrepared(&reader, 2000);
    defer connection.close();
    const reads = reader.calls.load(.acquire);
    const requests = connection.requests_sent;
    var empty_activity = try std.json.parseFromSlice(std.json.Value, alloc, "{}", .{});
    defer empty_activity.deinit();
    const invalid = [_]client.CallOptions{
        .{ .request_id = "" },
        .{ .timeout_ms = 0 },
        .{ .timeout_ms = std.math.maxInt(u64) },
        .{ .request_id = request_id, .hub_activity = .{ .bool = true } },
        .{ .hub_activity = empty_activity.value },
    };
    for (invalid) |options| try expectError(error.InvalidCallOptions, connection.callTool(alloc, "echo", null, options));
    try testing.expectEqual(reads, reader.calls.load(.acquire));
    try testing.expectEqual(requests, connection.requests_sent);
    try fixture.finish();
    try testing.expectEqual(@as(usize, 0), fixture.server.calls.load(.acquire));
}

test "MW02 activity metadata cannot use an arbitrary generic HTTP route" {
    var fixture = try Fixture.init(&.{});
    defer fixture.deinit();
    try fixture.start();
    const connection = try fixture.connect(2000);
    defer connection.close();
    var activity = try std.json.parseFromSlice(std.json.Value, alloc, "{\"source_kind\":\"pz\"}", .{});
    defer activity.deinit();
    const requests = connection.requests_sent;
    try expectError(error.InvalidCallOptions, connection.callTool(alloc, "echo", null, .{ .request_id = request_id, .hub_activity = activity.value }));
    try testing.expectEqual(requests, connection.requests_sent);
    try fixture.finish();
    try testing.expectEqual(@as(usize, 0), fixture.server.calls.load(.acquire));
}

test "MW02 cancellation before dispatch leaves secret and network untouched" {
    var fixture = try Fixture.init(&.{});
    defer fixture.deinit();
    try fixture.start();
    var reader: Reader = .{};
    const connection = try fixture.connectPrepared(&reader, 2000);
    defer connection.close();
    var source: deadline_mock.Cancel = .{};
    source.canceled.store(true, .release);
    const reads = reader.calls.load(.acquire);
    const requests = connection.requests_sent;
    try expectError(error.Canceled, connection.callTool(alloc, "echo", null, .{ .cancel = &source.cancel_src }));
    try testing.expectEqual(reads, reader.calls.load(.acquire));
    try testing.expectEqual(requests, connection.requests_sent);
    try expectOk(try connection.callTool(alloc, "echo", null, .{}));
    try fixture.finish();
    try testing.expectEqual(@as(usize, 1), fixture.server.calls.load(.acquire));
}

fn triggerCancel(context: ?*anyopaque) void {
    const source: *deadline_mock.Cancel = @ptrCast(@alignCast(context.?));
    source.canceled.store(true, .release);
}

test "MW02 canceled blocked HTTP requires explicit restart and never retries" {
    for ([_]@FieldType(mock.CallReply, "stage"){ .head, .body }) |stage| {
        var source: deadline_mock.Cancel = .{};
        var fixture = try Fixture.init(&.{.{ .result_json = text_result, .stage = stage, .delay_ms = 300, .cancel_context = &source, .cancel = triggerCancel, .allow_disconnect = true }});
        defer fixture.deinit();
        try fixture.start();
        const connection = try fixture.connect(2000);
        defer connection.close();
        const before = std.Io.Clock.now(.awake, iog.get());
        try expectError(error.Canceled, connection.callTool(alloc, "echo", null, .{ .cancel = &source.cancel_src }));
        try testing.expect(before.durationTo(std.Io.Clock.now(.awake, iog.get())).nanoseconds < 250 * std.time.ns_per_ms);
        try expectError(error.ClientClosed, connection.callTool(alloc, "echo", null, .{}));
        const restarted = try fixture.connect(2000);
        defer restarted.close();
        try expectOk(try restarted.callTool(alloc, "echo", null, .{}));
        try fixture.finish();
        try testing.expectEqual(@as(usize, 2), fixture.server.calls.load(.acquire));
    }
}

test "MW02 HTTP errors and redirects cannot become tool success" {
    for ([_][]const u8{ "401 Unauthorized", "403 Forbidden", "302 Found" }) |status| {
        var fixture = try Fixture.init(&.{.{ .status = status, .headers = &.{"Location: http://127.0.0.1:1/never-follow"} }});
        defer fixture.deinit();
        try fixture.start();
        var reader: Reader = .{};
        const connection = try fixture.connectPrepared(&reader, 2000);
        defer connection.close();
        const reads = reader.calls.load(.acquire);
        const expected: anyerror = if (std.mem.startsWith(u8, status, "302"))
            error.TooManyHttpRedirects
        else if (std.mem.startsWith(u8, status, "401"))
            error.HttpUnauthorized
        else
            error.HttpStatus;
        try expectError(expected, connection.callTool(alloc, "echo", null, .{}));
        try testing.expectEqual(reads + 1, reader.calls.load(.acquire));
        try fixture.finish();
        try testing.expectEqual(@as(usize, 1), fixture.server.calls.load(.acquire));
    }
}

test "MW02 generic structured content and raw blocks are independently owned" {
    const content = "[{\"type\":\"text\",\"text\":\"answer\"},{\"type\":\"resource_link\",\"uri\":\"artifact://run-1/result\",\"name\":\"result\"}]";
    const details = "{\"ok\":false,\"error\":\"ordinary application data\",\"artifact\":\"artifact://run-1/result\",\"provenance\":{\"source\":\"untrusted\"}}";
    const wire = "{\"content\":" ++ content ++ ",\"structuredContent\":" ++ details ++ "}";
    var fixture = try Fixture.init(&.{.{ .result_json = wire }});
    defer fixture.deinit();
    try fixture.start();
    const connection = try fixture.connect(2000);
    const outcome = connection.callTool(alloc, "echo", null, .{}) catch |err| {
        connection.close();
        return err;
    };
    defer outcome.deinit(alloc);
    connection.close();
    const result = switch (outcome) { .ok => |value| value, .rpc_error => return error.TestUnexpectedRpcError };
    const summary = try std.json.Stringify.valueAlloc(alloc, .{ .text = result.text, .is_error = result.is_error, .details = result.details_json, .content = result.content_json }, .{});
    defer alloc.free(summary);
    const oh = OhSnap{};
    try oh.snap(@src(),
        \\[]u8
        \\  "{"text":"answer\n[resource_link]","is_error":false,"details":"{\"ok\":false,\"error\":\"ordinary application data\",\"artifact\":\"artifact://run-1/result\",\"provenance\":{\"source\":\"untrusted\"}}","content":"[{\"type\":\"text\",\"text\":\"answer\"},{\"type\":\"resource_link\",\"uri\":\"artifact://run-1/result\",\"name\":\"result\"}]"}"
    ).expectEqual(summary);
}

test "MW02 generic JSON text stays plain and nontext placeholders remain honest" {
    var fixture = try Fixture.init(&.{.{ .result_json = "{\"content\":[{\"type\":\"text\",\"text\":\"{\\\"ok\\\":false}\"},{\"type\":\"image\",\"data\":\"not-loaded\"}]}" }});
    defer fixture.deinit();
    try fixture.start();
    const connection = try fixture.connect(2000);
    defer connection.close();
    const outcome = try connection.callTool(alloc, "echo", null, .{});
    defer outcome.deinit(alloc);
    const result = switch (outcome) { .ok => |value| value, .rpc_error => return error.TestUnexpectedRpcError };
    const summary = try std.json.Stringify.valueAlloc(alloc, .{ .text = result.text, .is_error = result.is_error, .details = result.details_json }, .{});
    defer alloc.free(summary);
    const oh = OhSnap{};
    try oh.snap(@src(),
        \\[]u8
        \\  "{"text":"{\"ok\":false}\n[image]","is_error":false,"details":null}"
    ).expectEqual(summary);
}

test "MW02 Manager and generic Handler transfer structured details through output limits" {
    var fixture = try Fixture.init(&.{.{ .result_json = "{\"content\":[{\"type\":\"text\",\"text\":\"long answer\"}],\"structuredContent\":{\"artifact\":\"artifact://owned\",\"submitted\":1,\"rejected\":2}}" }});
    defer fixture.deinit();
    try fixture.start();
    var approval: Approval = .{};
    const mgr = try manager.Manager.start(alloc, &.{.{ .name = "mock", .command = "", .url = fixture.url, .timeout_ms = 2000 }}, .{ .gate = &approval.gate });
    defer mgr.deinit();
    try testing.expectEqual(@as(usize, 0), mgr.failures.len);
    // No writer for the full output: the limited text then names that, and the test leaves no
    // file behind. The limit is Pi 1.4.0's `limitMcpContent` (`mcp_tool.limit`): the warning,
    // the start and the end of the text, and the line about the full output.
    const handler = handler_mod.Handler.init(.{ .alloc = alloc, .mgr = mgr, .max_bytes = 4, .save_output = null });
    const result = try handler.run(.{ .id = "model-tool-id", .kind = .mcp, .src = .model, .at_ms = 0, .args = .{ .mcp = .{ .server = "mock", .tool = "echo", .args_json = "{}" } } }, shared.noopSink());
    defer handler.deinitResult(result);
    const summary = try std.json.Stringify.valueAlloc(alloc, .{
        .failed = result.final == .failed, .details_owned = result.details_owned,
        .details = result.details_json, .truncated = result.out[0].truncated,
        .text = result.out[0].chunk,
    }, .{});
    defer alloc.free(summary);
    const oh = OhSnap{};
    try oh.snap(@src(),
        \\[]u8
        \\  "{"failed":false,"details_owned":true,"details":"{\"artifact\":\"artifact://owned\",\"submitted\":1,\"rejected\":2}","truncated":true,"text":"Warning: truncated output (original token count: 3)\nTotal output lines: 1\n\nlo…7 chars truncated…er\n\n[Could not save the full output: NoOutputWriter]"}"
    ).expectEqual(summary);
    try fixture.finish();
    try testing.expectEqual(@as(usize, 1), fixture.server.calls.load(.acquire));
}

test "MW02 generic tool and RPC errors preserve failure ownership" {
    var fixture = try Fixture.init(&.{
        .{ .result_json = "{\"content\":[{\"type\":\"text\",\"text\":\"failed\"}],\"isError\":true,\"structuredContent\":{\"reason\":\"no\"}}" },
        .{ .rpc_error_json = "{\"code\":-32001,\"message\":\"refused\"}" },
    });
    defer fixture.deinit();
    try fixture.start();
    const connection = try fixture.connect(2000);
    defer connection.close();
    const tool_error = try connection.callTool(alloc, "echo", null, .{});
    defer tool_error.deinit(alloc);
    switch (tool_error) {
        .ok => |result| try testing.expect(result.is_error),
        .rpc_error => return error.TestUnexpectedRpcError,
    }
    const rpc_error = try connection.callTool(alloc, "echo", null, .{});
    defer rpc_error.deinit(alloc);
    switch (rpc_error) {
        .ok => return error.TestUnexpectedSuccess,
        .rpc_error => |result| try testing.expectEqual(@as(i64, -32001), result.code),
    }
}

test "MW02 Manager refuses unknown and disabled tools without secret or HTTP calls" {
    var fixture = try Fixture.init(&.{});
    defer fixture.deinit();
    try fixture.start();
    var reader: Reader = .{};
    var prepared = try fixture.prepared(2000);
    defer prepared.deinit();
    const mgr = try manager.Manager.start(alloc, &.{.{ .name = hubnames.real("hub"), .command = "", .url = fixture.url }}, .{ .hub = .{ .connection = prepared.connection, .reader = reader.interface() } });
    defer mgr.deinit();
    try testing.expectEqual(@as(usize, 0), mgr.failures.len);
    const reads = reader.calls.load(.acquire);
    const requests = mgr.servers[0].conn.?.requestsSent();
    const denied = try mgr.callTool(alloc, "hub", "echo", "{}", .{});
    defer denied.deinit(alloc);
    try testing.expect(denied == .refused);
    const unknown = try mgr.callTool(alloc, "hub", "absent", "{}", .{});
    defer unknown.deinit(alloc);
    try testing.expect(unknown == .refused);
    try mgr.setToolEnabled("hub", "echo", false);
    const disabled = try mgr.callTool(alloc, "hub", "echo", "{}", .{});
    defer disabled.deinit(alloc);
    try testing.expect(disabled == .refused);
    try testing.expectEqual(reads, reader.calls.load(.acquire));
    try testing.expectEqual(requests, mgr.servers[0].conn.?.requestsSent());
    try fixture.finish();
    try testing.expectEqual(@as(usize, 0), fixture.server.calls.load(.acquire));
}

test "MW02 stdio rejects new HTTP options without changing normal cancellation" {
    const build_options = @import("build_options");
    const connection = try client.Client.start(alloc, .{
        .name = "mock", .command = build_options.mcp_mock_server_path, .timeout_ms = 2000,
    }, .{});
    var transport: manager.Conn = .{ .stdio = connection };
    defer transport.close();
    var source: deadline_mock.Cancel = .{};
    try expectOk(try transport.callTool(alloc, "echo", null, .{ .cancel = &source.cancel_src }));
    const requests = transport.requestsSent();
    var activity = try std.json.parseFromSlice(std.json.Value, alloc, "{}", .{});
    defer activity.deinit();
    for ([_]client.CallOptions{
        .{ .request_id = request_id },
        .{ .timeout_ms = 1000 },
        .{ .request_id = request_id, .hub_activity = activity.value },
    }) |options| try expectError(error.UnsupportedCallOptions, transport.callTool(alloc, "echo", null, options));
    try testing.expectEqual(requests, transport.requestsSent());
    source.canceled.store(true, .release);
    try expectError(error.Canceled, transport.callTool(alloc, "echo", null, .{ .cancel = &source.cancel_src }));
    try testing.expectEqual(requests, transport.requestsSent());
}

test "MW02 malformed JSON RPC versions and response types fail actual HTTP" {
    const cases = [_]struct { body: []const u8, err: anyerror }{
        .{ .body = "{\"jsonrpc\":\"1.0\",\"id\":2,\"result\":{}}", .err = error.WrongVersion },
        .{ .body = "{\"id\":2,\"result\":{}}", .err = error.MissingVersion },
        .{ .body = "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/mock\"}", .err = error.UnexpectedResponse },
        .{ .body = "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"content\":[],\"isError\":\"true\"}}", .err = error.MalformedResponse },
    };
    for (cases) |case| {
        var fixture = try Fixture.init(&.{.{ .raw_body = case.body }});
        defer fixture.deinit();
        try fixture.start();
        const connection = try fixture.connect(2000);
        defer connection.close();
        try expectError(case.err, connection.callTool(alloc, "echo", null, .{}));
    }
}

test "MW02 Manager retains owned raw content before Handler consumption" {
    var fixture = try Fixture.init(&.{.{ .result_json = "{\"content\":[{\"type\":\"resource_link\",\"uri\":\"artifact://raw\"}],\"structuredContent\":{\"accepted\":[\"session-1\"],\"rejected\":1}}" }});
    defer fixture.deinit();
    try fixture.start();
    var approval: Approval = .{};
    const mgr = try manager.Manager.start(alloc, &.{.{ .name = "mock", .command = "", .url = fixture.url, .timeout_ms = 2000 }}, .{ .gate = &approval.gate });
    defer mgr.deinit();
    try testing.expectEqual(@as(usize, 0), mgr.failures.len);
    const outcome = try mgr.callTool(alloc, "mock", "echo", "{}", .{});
    defer outcome.deinit(alloc);
    const result = switch (outcome) { .ran => |value| value, .refused => return error.TestUnexpectedRefusal };
    const summary = try std.json.Stringify.valueAlloc(alloc, .{ .content = result.content_json, .details = result.details_json, .is_error = result.is_error }, .{});
    defer alloc.free(summary);
    const oh = OhSnap{};
    try oh.snap(@src(),
        \\[]u8
        \\  "{"content":"[{\"type\":\"resource_link\",\"uri\":\"artifact://raw\"}]","details":"{\"accepted\":[\"session-1\"],\"rejected\":1}","is_error":false}"
    ).expectEqual(summary);
}

fn allocationCase(fault_alloc: std.mem.Allocator) !void {
    var fixture = try Fixture.init(&.{.{ .result_json = "{\"content\":[{\"type\":\"text\",\"text\":\"owned answer\"},{\"type\":\"resource_link\",\"uri\":\"artifact://owned\"}],\"structuredContent\":{\"artifact\":\"artifact://owned\"}}" }});
    defer fixture.deinit();
    try fixture.start();
    const connection = try fixture.connect(2000);
    defer connection.close();
    const outcome = try connection.callTool(fault_alloc, "echo", null, .{});
    defer outcome.deinit(fault_alloc);
    try testing.expect(outcome == .ok);
}

test "MW02 actual HTTP output allocation failures clean owned result fields" {
    try testing.checkAllAllocationFailures(alloc, allocationCase, .{});
}

test "MW02 prepared Manager restart recovers canceled head and body without replay" {
    const CountingApproval = struct {
        gate: manager.Gate = .{ .vt = &manager.Gate.Bind(@This(), decide).vt },
        calls: usize = 0,
        fn decide(self: *@This(), server: []const u8, tool: []const u8) !manager.Decision {
            if (!hubnames.isHub(server) or !std.mem.eql(u8, tool, "echo")) return error.TestUnexpectedApproval;
            self.calls += 1;
            return .allow_once;
        }
    };
    for ([_]@FieldType(mock.CallReply, "stage"){ .head, .body }) |stage| {
        var source: deadline_mock.Cancel = .{};
        var fixture = try Fixture.init(&.{
            .{ .result_json = text_result, .stage = stage, .delay_ms = 300, .cancel_context = &source, .cancel = triggerCancel, .allow_disconnect = true },
            .{ .result_json = "{\"content\":[{\"type\":\"text\",\"text\":\"recovered answer\"}],\"structuredContent\":{\"artifact\":\"artifact://recovered\",\"run_id\":\"run-recovered\"}}" },
        });
        defer fixture.deinit();
        try fixture.start();
        var reader: Reader = .{};
        var prepared = try fixture.prepared(2000);
        defer prepared.deinit();
        var approval: CountingApproval = .{};
        var mgr: ?*manager.Manager = try manager.Manager.start(alloc, &.{.{
            .name = hubnames.real("hub"), .command = "", .url = fixture.url, .tools = &.{"echo"},
        }}, .{ .gate = &approval.gate, .hub = .{ .connection = prepared.connection, .reader = reader.interface() } });
        defer if (mgr) |value| value.deinit();
        try testing.expectEqual(@as(usize, 0), mgr.?.failures.len);
        try testing.expectEqual(@as(usize, 1), mgr.?.servers.len);
        try testing.expectEqual(@as(usize, 1), mgr.?.servers[0].tools.len);
        try testing.expectEqual(@as(usize, 3), reader.calls.load(.acquire));
        try testing.expectEqual(@as(usize, 0), approval.calls);
        // The server invokes cancellation only after recording the complete request.
        if (mgr.?.callTool(alloc, "hub", "echo", "{\"request\":\"ambiguous\"}", .{ .cancel = &source.cancel_src })) |outcome| {
            outcome.deinit(alloc);
            return error.TestUnexpectedSuccess;
        } else |err| try testing.expectEqual(error.Canceled, err);
        try testing.expectEqual(@as(usize, 1), approval.calls);
        try testing.expectEqual(@as(usize, 4), reader.calls.load(.acquire));
        try testing.expectEqual(@as(usize, 1), fixture.server.calls.load(.acquire));
        if (mgr.?.callTool(alloc, "hub", "echo", "{\"request\":\"closed\"}", .{})) |outcome| {
            outcome.deinit(alloc);
            return error.TestUnexpectedSuccess;
        } else |err| try testing.expectEqual(error.ClientClosed, err);
        try testing.expectEqual(@as(usize, 4), reader.calls.load(.acquire));
        try testing.expectEqual(@as(usize, 1), fixture.server.calls.load(.acquire));
        mgr.?.deinit();
        mgr = null;

        // Recovery is an explicit new manager and a separately requested call.
        mgr = try manager.Manager.start(alloc, &.{.{
            .name = hubnames.real("hub"), .command = "", .url = fixture.url, .tools = &.{"echo"},
        }}, .{ .gate = &approval.gate, .hub = .{ .connection = prepared.connection, .reader = reader.interface() } });
        try testing.expectEqual(@as(usize, 0), mgr.?.failures.len);
        try testing.expectEqual(@as(usize, 1), mgr.?.servers.len);
        try testing.expectEqual(@as(usize, 1), mgr.?.servers[0].tools.len);
        try testing.expectEqual(@as(usize, 7), reader.calls.load(.acquire));
        const outcome = try mgr.?.callTool(alloc, "hub", "echo", "{\"request\":\"fresh\"}", .{});
        defer outcome.deinit(alloc);
        const result = switch (outcome) { .ran => |value| value, .refused => return error.TestUnexpectedRefusal };
        try testing.expectEqual(@as(usize, 3), approval.calls);
        try testing.expectEqual(@as(usize, 8), reader.calls.load(.acquire));
        // Result buffers remain owned by the caller after manager teardown.
        mgr.?.deinit();
        mgr = null;
        try fixture.finish();
        try testing.expectEqual(@as(usize, 2), fixture.server.calls.load(.acquire));
        for (fixture.server.seen.items) |seen| {
            const identity = mock.headerValue(seen.head, "x-hub-identity") orelse return error.TestMissingIdentity;
            const host = mock.headerValue(seen.head, "x-hub-client-host") orelse return error.TestMissingIdentity;
            const harness = mock.headerValue(seen.head, "x-hub-harness-version") orelse return error.TestMissingIdentity;
            try testing.expect(std.mem.eql(u8, identity, "mw02-identity"));
            try testing.expect(std.mem.eql(u8, host, "mw02-host"));
            try testing.expect(std.mem.eql(u8, harness, "pz/mw02"));
        }
        var first = try callBody(&fixture.server, 0);
        defer first.deinit();
        var second = try callBody(&fixture.server, 1);
        defer second.deinit();
        const summary = try std.json.Stringify.valueAlloc(alloc, .{
            .first = first.value.object.get("params").?.object.get("arguments").?,
            .second = second.value.object.get("params").?.object.get("arguments").?,
            .text = result.text, .is_error = result.is_error, .details = result.details_json,
            .content = result.content_json,
        }, .{});
        defer alloc.free(summary);
        const oh = OhSnap{};
        try oh.snap(@src(),
            \\[]u8
            \\  "{"first":{"request":"ambiguous"},"second":{"request":"fresh"},"text":"recovered answer","is_error":false,"details":"{\"artifact\":\"artifact://recovered\",\"run_id\":\"run-recovered\"}","content":"[{\"type\":\"text\",\"text\":\"recovered answer\"}]"}"
        ).expectEqual(summary);
    }
}
