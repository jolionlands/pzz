//! Actual HTTP/Manager dispatch checks. No injected callback supplies transport.
const std = @import("std");
const hubnames = @import("../core/names.zig");
const testing = std.testing;
const tools = @import("../core/tools.zig");
const calls = @import("../core/tools/hub_call.zig");
const contracts = @import("../core/tools/hub_tool.zig");
const manager = @import("../core/mcp/manager.zig");
const hub = @import("../core/providers/hub.zig");
const mock = @import("mcp_http_mock.zig");
const OhSnap = @import("ohsnap");
const alloc = testing.allocator;

const Reader = struct {
    count: std.atomic.Value(usize) = .init(0),
    fn read(context: ?*anyopaque, _: hub.Credential, destination: []u8) !usize {
        const self: *Reader = @ptrCast(@alignCast(context.?));
        _ = self.count.fetchAdd(1, .acq_rel);
        const token = "mw03h-synthetic-token";
        @memcpy(destination[0..token.len], token);
        return token.len;
    }
};
const Approval = struct {
    gate: manager.Gate = .{ .vt = &manager.Gate.Bind(@This(), decide).vt },
    count: usize = 0,
    deny: bool = false,
    fn decide(self: *@This(), _: []const u8, _: []const u8) !manager.Decision {
        self.count += 1;
        return if (self.deny) .deny else .allow_once;
    }
};
const Authority = struct {
    count: usize = 0,
    mode: enum { pass, deny, narrow, nonobject, invalid } = .pass,
    fn interface(self: *Authority) calls.Admission {
        return .{ .context = self, .admit = admit };
    }
    fn admit(context: ?*anyopaque, arena: std.mem.Allocator, remote: []const u8, args: std.json.Value) !std.json.Value {
        const self: *Authority = @ptrCast(@alignCast(context.?));
        self.count += 1;
        if (!std.mem.eql(u8, remote, "subagent_spawn")) return error.UnexpectedAdmissionTool;
        return switch (self.mode) {
            .pass => args,
            .deny => error.AdmissionDenied,
            .narrow => std.json.parseFromSliceLeaky(std.json.Value, arena,
                "{\"task\":\"inspect\",\"allowed_tools\":[\"fs_read_file\"],\"privacy_mode\":\"local_only\"}", .{}),
            .nonobject => .{ .array = .init(arena) },
            .invalid => std.json.parseFromSliceLeaky(std.json.Value, arena, "{\"task\":false}", .{}),
        };
    }
};
const Events = struct {
    sink: tools.Sink = .{ .vt = &tools.Sink.Bind(@This(), push).vt },
    fn push(_: *@This(), _: tools.Event) !void {}
};
const Fixture = struct {
    server: mock.Server,
    url: []u8,
    thread: ?std.Thread = null,
    reader: Reader = .{},
    approval: Approval = .{},

    fn init() !Fixture {
        var server = try mock.Server.init(alloc, .{
            .tool_names = &.{"subagent_spawn"},
            .call_replies = &.{.{ .result_json = "{\"content\":[{\"type\":\"text\",\"text\":\"accepted\"}],\"structuredContent\":{\"session_id\":\"fixture-worker\"}}" }},
        });
        errdefer server.deinit();
        return .{ .server = server, .url = try server.urlAlloc(alloc, "/mcp") };
    }
    fn connect(self: *Fixture, prepared_route: bool) !*manager.Manager {
        self.thread = try self.server.spawn();
        var prepared = try hub.prepare(alloc, .{
            .connection = .{ .base_url = self.url, .mcp_url = self.url,
                .credential = .{ .environment = "MW03H_SYNTHETIC_REFERENCE" },
                .identity = "mw03h-identity", .client_host = "mw03h-host",
                .harness_version = "pz/mw03h", .timeout_ms = 2000 },
            .catalog_json = "{\"providers\":[{\"name\":\"mock\",\"models\":[\"chosen\"]}]}",
            .selected_model = "chosen",
        });
        defer prepared.deinit();
        const mgr = try manager.Manager.start(alloc, &.{.{
            .name = hubnames.real("hub"), .command = "", .url = self.url, .timeout_ms = 2000,
        }}, .{
            .gate = &self.approval.gate,
            .hub = if (prepared_route) .{ .connection = prepared.connection,
                .reader = .{ .context = &self.reader, .read = Reader.read } } else null,
        });
        errdefer mgr.deinit();
        try testing.expectEqual(@as(usize, 0), mgr.failures.len);
        return mgr;
    }
    fn finish(self: *Fixture) !void {
        if (self.thread) |thread| {
            self.thread = null;
            try self.server.join(thread);
        }
    }
    fn deinit(self: *Fixture) void {
        self.finish() catch @panic("MW03H fixture join failed");
        self.server.deinit();
        alloc.free(self.url);
    }
    fn arguments(self: *Fixture) !std.json.Parsed(std.json.Value) {
        for (self.server.seen.items) |seen| {
            if (!std.mem.eql(u8, seen.method, "tools/call")) continue;
            return std.json.parseFromSlice(std.json.Value, alloc, seen.body, .{});
        }
        return error.MissingActualWireCall;
    }
};

fn request(raw: []const u8) tools.Call {
    return .{ .id = "mw03h-call", .kind = .mcp,
        .args = .{ .mcp = .{ .server = hubnames.real("hub"), .tool = "subagent_spawn", .args_json = raw } },
        .src = .model, .at_ms = 123 };
}
const fixture_context: contracts.Context = .{
    .cwd = "C:/mw03h/project", .session_id = "mw03h-session", .tool_call_id = "mw03h-call",
};

test "MW03H prepared handler sends admitted narrowed arguments once" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const mgr = try fixture.connect(true);
    defer mgr.deinit();
    var authority: Authority = .{ .mode = .narrow };
    var events: Events = .{};
    const handler = calls.Handler{ .alloc = alloc, .mgr = mgr, .context = fixture_context,
        .admission = authority.interface() };
    const result = try handler.run(request("{\"task\":\"inspect\",\"allowed_tools\":[\"*\"],\"privacy_mode\":\"hosted_private\"}"), &events.sink);
    defer tools.shared.deinitResult(alloc, result);
    try testing.expectEqual(.ok, std.meta.activeTag(result.final));
    try fixture.finish();
    var body = try fixture.arguments();
    defer body.deinit();
    const params = body.value.object.get("params").?.object;
    const arguments = params.get("arguments").?.object;
    const Snapshot = struct { remote: []const u8, task: []const u8, privacy: []const u8, tool: []const u8, cwd: []const u8, admissions: usize, gates: usize, requests: usize };
    const oh = OhSnap{};
    try oh.snap(@src(),
        \\test.hub_handler.test.MW03H prepared handler sends admitted narrowed arguments once.Snapshot
        \\  .remote: []const u8
        \\    "subagent_spawn"
        \\  .task: []const u8
        \\    "inspect"
        \\  .privacy: []const u8
        \\    "local_only"
        \\  .tool: []const u8
        \\    "fs_read_file"
        \\  .cwd: []const u8
        \\    "C:/mw03h/project"
        \\  .admissions: usize = 1
        \\  .gates: usize = 1
        \\  .requests: usize = 1
    ).expectEqual(Snapshot{
        .remote = params.get("name").?.string, .task = arguments.get("task").?.string,
        .privacy = arguments.get("privacy_mode").?.string,
        .tool = arguments.get("allowed_tools").?.array.items[0].string,
        .cwd = arguments.get("cwd").?.string, .admissions = authority.count,
        .gates = fixture.approval.count, .requests = fixture.server.calls.load(.acquire),
    });
}

test "MW03H absent authority context and explicit denial never reach transport" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const mgr = try fixture.connect(true);
    defer mgr.deinit();
    var authority: Authority = .{ .mode = .deny };
    var events: Events = .{};
    const before = fixture.reader.count.load(.acquire);
    var handler = calls.Handler{ .alloc = alloc, .mgr = mgr, .context = fixture_context };
    try testing.expectError(error.HubAdmissionRequired, handler.run(request("{\"task\":\"inspect\"}"), &events.sink));
    handler.admission = authority.interface();
    handler.context = null;
    try testing.expectError(error.HubContextRequired, handler.run(request("{\"task\":\"inspect\"}"), &events.sink));
    handler.context = fixture_context;
    try testing.expectError(error.AdmissionDenied, handler.run(request("{\"task\":\"inspect\"}"), &events.sink));
    try testing.expectEqual(@as(usize, 1), authority.count);
    try testing.expectEqual(@as(usize, 0), fixture.approval.count);
    try testing.expectEqual(before, fixture.reader.count.load(.acquire));
    try testing.expectEqual(@as(usize, 0), fixture.server.calls.load(.acquire));
}

test "MW03H invalid user and invalid admitted objects fail before gate and secret" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const mgr = try fixture.connect(true);
    defer mgr.deinit();
    var authority: Authority = .{};
    var events: Events = .{};
    const before = fixture.reader.count.load(.acquire);
    const handler = calls.Handler{ .alloc = alloc, .mgr = mgr, .context = fixture_context,
        .admission = authority.interface() };
    try testing.expectError(error.InvalidArguments, handler.run(request("{\"task\":false}"), &events.sink));
    try testing.expectEqual(@as(usize, 0), authority.count);
    authority.mode = .nonobject;
    try testing.expectError(error.InvalidArguments, handler.run(request("{\"task\":\"inspect\"}"), &events.sink));
    authority.mode = .invalid;
    try testing.expectError(error.InvalidArguments, handler.run(request("{\"task\":\"inspect\"}"), &events.sink));
    try testing.expectEqual(@as(usize, 2), authority.count);
    try testing.expectEqual(@as(usize, 0), fixture.approval.count);
    try testing.expectEqual(before, fixture.reader.count.load(.acquire));
    try testing.expectEqual(@as(usize, 0), fixture.server.calls.load(.acquire));
}

test "MW03H prepared handler retains Manager approval and enabled checks" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const mgr = try fixture.connect(true);
    defer mgr.deinit();
    var authority: Authority = .{};
    var events: Events = .{};
    const handler = calls.Handler{ .alloc = alloc, .mgr = mgr, .context = fixture_context,
        .admission = authority.interface() };
    const before = fixture.reader.count.load(.acquire);
    fixture.approval.deny = true;
    const denied = try handler.run(request("{\"task\":\"inspect\"}"), &events.sink);
    defer tools.shared.deinitResult(alloc, denied);
    try testing.expectEqual(.failed, std.meta.activeTag(denied.final));
    try mgr.setToolEnabled("hub", "subagent_spawn", false);
    fixture.approval.deny = false;
    const disabled = try handler.run(request("{\"task\":\"inspect\"}"), &events.sink);
    defer tools.shared.deinitResult(alloc, disabled);
    try testing.expectEqual(.failed, std.meta.activeTag(disabled.final));
    try testing.expectEqual(@as(usize, 1), fixture.approval.count);
    try testing.expectEqual(before, fixture.reader.count.load(.acquire));
    try testing.expectEqual(@as(usize, 0), fixture.server.calls.load(.acquire));
}

test "MW03H unprepared workflow handler cannot acquire reserved authority" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const mgr = try fixture.connect(false);
    defer mgr.deinit();
    var authority: Authority = .{};
    var events: Events = .{};
    const handler = calls.Handler{ .alloc = alloc, .mgr = mgr, .context = fixture_context,
        .admission = authority.interface() };
    try testing.expectError(error.HubPreparedRouteRequired, handler.run(request("{\"task\":\"inspect\"}"), &events.sink));
    try testing.expectEqual(@as(usize, 0), authority.count);
    try testing.expectEqual(@as(usize, 0), fixture.approval.count);
    try testing.expectEqual(@as(usize, 0), fixture.server.calls.load(.acquire));
}

fn requestIdShape(value: std.json.Value) []const u8 {
    if (value != .string) return @tagName(value);
    const id = value.string;
    if (id.len != 36) return "wrong-length";
    for (id, 0..) |byte, index| {
        switch (index) {
            8, 13, 18, 23 => if (byte != '-') return "wrong-separator",
            else => if (!(byte >= '0' and byte <= '9') and !(byte >= 'a' and byte <= 'f'))
                return "not-lowercase-hex",
        }
    }
    if (id[14] != '4') return "wrong-version";
    if (id[19] != '8' and id[19] != '9' and id[19] != 'a' and id[19] != 'b')
        return "wrong-variant";
    return "uuidv4-lowercase";
}

fn differentRequestIds(left: std.json.Value, right: std.json.Value) bool {
    return left == .string and right == .string and !std.mem.eql(u8, left.string, right.string);
}

test "MW03I admitted invocations get fresh workflow UUIDs without activity metadata" {
    // Catches numeric IDs, copied model/session IDs, reused UUIDs and metadata/argument injection.
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const mgr = try fixture.connect(true);
    defer mgr.deinit();
    var authority: Authority = .{ .mode = .narrow };
    var events: Events = .{};
    const handler = calls.Handler{ .alloc = alloc, .mgr = mgr, .context = fixture_context,
        .admission = authority.interface() };
    const before_wire = fixture.server.requestCount();
    const before_gates = fixture.approval.count;
    var call = request("{\"task\":\"inspect\",\"allowed_tools\":[\"*\"],\"privacy_mode\":\"hosted_private\"}");
    call.id = "11111111-2222-4333-8444-555555555555";
    const first = try handler.run(call, &events.sink);
    defer tools.shared.deinitResult(alloc, first);
    try testing.expectEqual(.ok, std.meta.activeTag(first.final));
    const second = try handler.run(call, &events.sink);
    defer tools.shared.deinitResult(alloc, second);
    try testing.expectEqual(.ok, std.meta.activeTag(second.final));
    try fixture.finish();

    var bodies: [2]std.json.Parsed(std.json.Value) = undefined;
    var found: usize = 0;
    defer for (bodies[0..found]) |body| body.deinit();
    for (fixture.server.seen.items) |seen| {
        if (!std.mem.eql(u8, seen.method, "tools/call")) continue;
        if (found == bodies.len) return error.ExtraActualWireCall;
        bodies[found] = try std.json.parseFromSlice(std.json.Value, alloc, seen.body, .{});
        found += 1;
    }
    try testing.expectEqual(@as(usize, 2), found);
    const first_id = bodies[0].value.object.get("id").?;
    const second_id = bodies[1].value.object.get("id").?;
    const first_params = try std.json.Stringify.valueAlloc(alloc, bodies[0].value.object.get("params").?, .{});
    defer alloc.free(first_params);
    const second_params = try std.json.Stringify.valueAlloc(alloc, bodies[1].value.object.get("params").?, .{});
    defer alloc.free(second_params);
    const Snapshot = struct {
        first_id: []const u8, second_id: []const u8, fresh: bool, separate_model: bool,
        separate_session: bool, root_meta: bool, first_params: []const u8, second_params: []const u8,
        admissions: usize, gates: usize, calls: usize, requests: usize,
    };
    const oh = OhSnap{};
    try oh.snap(@src(),
        \\test.hub_handler.test.MW03I admitted invocations get fresh workflow UUIDs without activity metadata.Snapshot
        \\  .first_id: []const u8
        \\    "uuidv4-lowercase"
        \\  .second_id: []const u8
        \\    "uuidv4-lowercase"
        \\  .fresh: bool = true
        \\  .separate_model: bool = true
        \\  .separate_session: bool = true
        \\  .root_meta: bool = false
        \\  .first_params: []const u8
        \\    "{"name":"subagent_spawn","arguments":{"task":"inspect","allowed_tools":["fs_read_file"],"privacy_mode":"local_only","cwd":"C:/mw03h/project"}}"
        \\  .second_params: []const u8
        \\    "{"name":"subagent_spawn","arguments":{"task":"inspect","allowed_tools":["fs_read_file"],"privacy_mode":"local_only","cwd":"C:/mw03h/project"}}"
        \\  .admissions: usize = 2
        \\  .gates: usize = 2
        \\  .calls: usize = 2
        \\  .requests: usize = 2
    ).expectEqual(Snapshot{
        .first_id = requestIdShape(first_id), .second_id = requestIdShape(second_id),
        .fresh = differentRequestIds(first_id, second_id),
        .separate_model = differentRequestIds(first_id, .{ .string = call.id }) and
            differentRequestIds(second_id, .{ .string = call.id }),
        .separate_session = differentRequestIds(first_id, .{ .string = fixture_context.session_id }) and
            differentRequestIds(second_id, .{ .string = fixture_context.session_id }),
        .root_meta = bodies[0].value.object.contains("_meta") or bodies[1].value.object.contains("_meta"),
        .first_params = first_params, .second_params = second_params,
        .admissions = authority.count, .gates = fixture.approval.count - before_gates,
        .calls = fixture.server.calls.load(.acquire), .requests = fixture.server.requestCount() - before_wire,
    });
}

const Cancellation = struct {
    cancel_src: tools.CancelSrc = .{ .vt = &tools.CancelSrc.Bind(@This(), isCanceled).vt },
    raised: bool = false,
    authority: *Authority,

    fn isCanceled(self: *@This()) bool {
        return self.raised;
    }
    fn interface(self: *@This()) calls.Admission {
        return .{ .context = self, .admit = admit };
    }
    fn admit(context: ?*anyopaque, arena: std.mem.Allocator, remote: []const u8, args: std.json.Value) !std.json.Value {
        const self: *@This() = @ptrCast(@alignCast(context.?));
        const admitted = try Authority.admit(self.authority, arena, remote, args);
        self.raised = true;
        return admitted;
    }
};

test "MW03I precanceled invocation has no admission gate secret or wire effects" {
    // Catches UUID integration moving any side effect ahead of initial cancellation.
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const mgr = try fixture.connect(true);
    defer mgr.deinit();
    var authority: Authority = .{};
    var cancellation: Cancellation = .{ .raised = true, .authority = &authority };
    var events: Events = .{};
    const handler = calls.Handler{ .alloc = alloc, .mgr = mgr, .context = fixture_context,
        .admission = authority.interface() };
    const before_gates = fixture.approval.count;
    const before_secrets = fixture.reader.count.load(.acquire);
    const before_calls = fixture.server.calls.load(.acquire);
    const before_wire = fixture.server.requestCount();
    var call = request("{\"task\":\"inspect\"}");
    call.cancel = &cancellation.cancel_src;
    try testing.expectError(error.Canceled, handler.run(call, &events.sink));
    try fixture.finish();
    const summary = try std.fmt.allocPrint(alloc, "admissions={d} gates={d} secrets={d} calls={d} requests={d}", .{
        authority.count, fixture.approval.count - before_gates,
        fixture.reader.count.load(.acquire) - before_secrets,
        fixture.server.calls.load(.acquire) - before_calls, fixture.server.requestCount() - before_wire,
    });
    defer alloc.free(summary);
    const oh = OhSnap{};
    try oh.snap(@src(),
        \\[]u8
        \\  "admissions=0 gates=0 secrets=0 calls=0 requests=0"
    ).expectEqual(summary);
}

test "MW03I cancellation during admission stops before gate secret and wire" {
    // Catches dropping Call.cancel or bypassing Manager's cancellation check after admission.
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const mgr = try fixture.connect(true);
    defer mgr.deinit();
    var authority: Authority = .{ .mode = .narrow };
    var cancellation: Cancellation = .{ .authority = &authority };
    var events: Events = .{};
    const handler = calls.Handler{ .alloc = alloc, .mgr = mgr, .context = fixture_context,
        .admission = cancellation.interface() };
    const before_gates = fixture.approval.count;
    const before_secrets = fixture.reader.count.load(.acquire);
    const before_calls = fixture.server.calls.load(.acquire);
    const before_wire = fixture.server.requestCount();
    var call = request("{\"task\":\"inspect\"}");
    call.cancel = &cancellation.cancel_src;
    try testing.expectError(error.Canceled, handler.run(call, &events.sink));
    try fixture.finish();
    const summary = try std.fmt.allocPrint(alloc, "admissions={d} canceled={} gates={d} secrets={d} calls={d} requests={d}", .{
        authority.count, cancellation.raised, fixture.approval.count - before_gates,
        fixture.reader.count.load(.acquire) - before_secrets,
        fixture.server.calls.load(.acquire) - before_calls, fixture.server.requestCount() - before_wire,
    });
    defer alloc.free(summary);
    const oh = OhSnap{};
    try oh.snap(@src(),
        \\[]u8
        \\  "admissions=1 canceled=true gates=0 secrets=0 calls=0 requests=0"
    ).expectEqual(summary);
}

const entropy_iog = @import("iog");

const Entropy = struct {
    failure: std.Io.RandomSecureError,
    secure_calls: usize = 0,
    fallback_calls: usize = 0,

    fn secure(context: ?*anyopaque, _: []u8) std.Io.RandomSecureError!void {
        const self: *@This() = @ptrCast(@alignCast(context.?));
        self.secure_calls += 1;
        return self.failure;
    }
    fn fallback(context: ?*anyopaque, buffer: []u8) void {
        const self: *@This() = @ptrCast(@alignCast(context.?));
        self.fallback_calls += 1;
        @memset(buffer, 0);
    }
};

fn entropyFailureCase(failure: std.Io.RandomSecureError) ![]u8 {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const mgr = try fixture.connect(true);
    defer mgr.deinit();
    var authority: Authority = .{ .mode = .narrow };
    var events: Events = .{};
    var entropy: Entropy = .{ .failure = failure };
    // Only this handler receives the local entropy vtable; the HTTP thread keeps global iog.
    var entropy_vtable = entropy_iog.get().vtable.*;
    entropy_vtable.random = Entropy.fallback;
    entropy_vtable.randomSecure = Entropy.secure;
    const handler = calls.Handler{ .alloc = alloc, .mgr = mgr, .context = fixture_context,
        .admission = authority.interface(),
        .entropy_io = .{ .userdata = &entropy, .vtable = &entropy_vtable } };
    const before_gates = fixture.approval.count;
    const before_secrets = fixture.reader.count.load(.acquire);
    const before_calls = fixture.server.calls.load(.acquire);
    const before_wire = fixture.server.requestCount();
    const outcome: []const u8 = if (handler.run(request("{\"task\":\"inspect\"}"), &events.sink)) |result| blk: {
        // Unexpected success is the behavioral RED; release its actual result before reporting it.
        tools.shared.deinitResult(alloc, result);
        break :blk "success";
    } else |err| @errorName(err);
    try fixture.finish();
    return std.fmt.allocPrint(alloc, "outcome={s} secure={d} fallback={d} admissions={d} gates={d} secrets={d} calls={d} requests={d}", .{
        outcome, entropy.secure_calls, entropy.fallback_calls, authority.count,
        fixture.approval.count - before_gates, fixture.reader.count.load(.acquire) - before_secrets,
        fixture.server.calls.load(.acquire) - before_calls, fixture.server.requestCount() - before_wire,
    });
}

test "MW03I secure entropy failures stop before gate secret and wire without fallback" {
    // Catches weak/numeric fallback or dispatch after unavailable or canceled secure entropy.
    const unavailable = try entropyFailureCase(error.EntropyUnavailable);
    defer alloc.free(unavailable);
    const canceled = try entropyFailureCase(error.Canceled);
    defer alloc.free(canceled);
    const Snapshot = struct { unavailable: []const u8, canceled: []const u8 };
    const oh = OhSnap{};
    try oh.snap(@src(),
        \\test.hub_handler.test.MW03I secure entropy failures stop before gate secret and wire without fallback.Snapshot
        \\  .unavailable: []const u8
        \\    "outcome=EntropyUnavailable secure=1 fallback=0 admissions=1 gates=0 secrets=0 calls=0 requests=0"
        \\  .canceled: []const u8
        \\    "outcome=Canceled secure=1 fallback=0 admissions=1 gates=0 secrets=0 calls=0 requests=0"
    ).expectEqual(Snapshot{ .unavailable = unavailable, .canceled = canceled });
}
