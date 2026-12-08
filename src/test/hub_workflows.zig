//! MW03R tests exercise the real registry and provider/tool loop, not a catalog facade.
const std = @import("std");
const hubnames = @import("../core/names.zig");
const tools = @import("../core/tools.zig");
const contracts = @import("../core/tools/hub_tool.zig");
const manager = @import("../core/mcp/manager.zig");
const hub = @import("../core/providers/hub.zig");
const providers = @import("../core/providers.zig");
const session = @import("../core/session.zig");
const loop = @import("../core/loop.zig");
const mock = @import("mcp_http_mock.zig");
const OhSnap = @import("ohsnap");
const native_call = @import("../core/tools/hub_call.zig");
const shared = @import("../core/tools/shared.zig");
const noop = @import("../core/testutil/noop_sink.zig");

const alloc = std.testing.allocator;
const reply = "{\"content\":[{\"type\":\"text\",\"text\":\"resolved worker\"}],\"structuredContent\":{\"ok\":true,\"tier\":\"careful\",\"artifact\":\"fixture://preview\"}}";

const Reader = struct {
    calls: std.atomic.Value(usize) = .init(0),
    fn read(context: ?*anyopaque, _: hub.Credential, destination: []u8) !usize {
        const self: *Reader = @ptrCast(@alignCast(context.?));
        _ = self.calls.fetchAdd(1, .acq_rel);
        const token = "mw03r-synthetic-token";
        @memcpy(destination[0..token.len], token);
        return token.len;
    }
    fn interface(self: *Reader) hub.SecretReader {
        return .{ .context = self, .read = read };
    }
};

const Approval = struct {
    gate: manager.Gate = .{ .vt = &manager.Gate.Bind(@This(), decide).vt },
    calls: usize = 0,
    fn decide(self: *@This(), _: []const u8, _: []const u8) !manager.Decision {
        self.calls += 1;
        return .allow_once;
    }
};

const Fixture = struct {
    server: mock.Server,
    thread: ?std.Thread = null,
    url: []u8,
    names: [][]const u8,
    reader: Reader = .{},
    approval: Approval = .{},

    fn init() !Fixture {
        const definitions = contracts.definitions();
        const names = try alloc.alloc([]const u8, definitions.len + 2);
        errdefer alloc.free(names);
        for (definitions, 0..) |definition, i| names[i] = definition.remote_name;
        names[definitions.len] = "echo";
        names[definitions.len + 1] = "activity_record";
        var server = try mock.Server.init(alloc, .{
            .tool_names = names,
            .call_replies = &.{.{ .result_json = reply }, .{ .result_json = reply }},
        });
        errdefer server.deinit();
        return .{ .server = server, .url = try server.urlAlloc(alloc, "/mcp"), .names = names };
    }

    fn connect(self: *Fixture, name: []const u8, prepared_route: bool) !*manager.Manager {
        self.thread = try self.server.spawn();
        var prepared = try hub.prepare(alloc, .{
            .connection = .{
                .base_url = self.url, .mcp_url = self.url,
                .credential = .{ .environment = "MW03R_SYNTHETIC_REFERENCE" },
                .identity = "mw03r-identity", .client_host = "mw03r-host",
                .harness_version = "pz/mw03r", .timeout_ms = 2000,
            },
            .catalog_json = "{\"providers\":[{\"name\":\"mock\",\"models\":[\"chosen\"]}]}",
            .selected_model = "chosen",
        });
        defer prepared.deinit();
        const mgr = try manager.Manager.start(alloc, &.{.{
            .name = name, .command = "", .url = self.url, .timeout_ms = 2000,
        }}, .{
            .gate = &self.approval.gate,
            .hub = if (prepared_route) .{ .connection = prepared.connection, .reader = self.reader.interface() } else null,
        });
        errdefer mgr.deinit();
        try std.testing.expectEqual(@as(usize, 0), mgr.failures.len);
        return mgr;
    }

    fn finish(self: *Fixture) !void {
        if (self.thread) |thread| {
            self.thread = null;
            try self.server.join(thread);
        }
    }

    fn deinit(self: *Fixture) void {
        self.finish() catch @panic("MW03R fixture join failed");
        self.server.deinit();
        alloc.free(self.url);
        alloc.free(self.names);
    }
};

const RegistrySnapshot = struct {
    public_aliases: usize,
    exact_contracts: usize,
    hidden_generic_routes: usize,
    published_generic_workflows: usize,
    ordinary_generic_routes: usize,
};

test "MW03R prepared registry publishes exact contracts with hidden generic routes" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const mgr = try fixture.connect("hub", true);
    defer mgr.deinit();
    var runtime = tools.builtin.Runtime.init(.{ .alloc = alloc, .mcp = mgr });
    defer runtime.deinit();
    const registry = runtime.registry();
    var observed = RegistrySnapshot{
        .public_aliases = 0, .exact_contracts = 0, .hidden_generic_routes = 0,
        .published_generic_workflows = 0, .ordinary_generic_routes = 0,
    };
    for (contracts.definitions()) |definition| {
        const generic = try std.fmt.allocPrint(alloc, "mcp__hub__{s}", .{definition.remote_name});
        defer alloc.free(generic);
        if (registry.byName(definition.public_name)) |entry| {
            observed.public_aliases += 1;
            if (entry.kind == .mcp and std.mem.eql(u8, entry.spec.desc, definition.description) and
                std.mem.eql(u8, entry.spec.schema_json orelse "", definition.schema_json)) observed.exact_contracts += 1;
            if (registry.byName(generic)) |hidden| {
                if (entry == hidden) observed.hidden_generic_routes += 1;
            }
        }
        for (registry.entries) |entry| {
            if (std.mem.eql(u8, entry.name, generic)) observed.published_generic_workflows += 1;
        }
    }
    for ([_][]const u8{ "mcp__hub__echo", "mcp__hub__activity_record" }) |name| {
        if (registry.byName(name) != null) observed.ordinary_generic_routes += 1;
    }
    const oh = OhSnap{};
    try oh.snap(@src(),
        \\test.hub_workflows.RegistrySnapshot
        \\  .public_aliases: usize = 20
        \\  .exact_contracts: usize = 20
        \\  .hidden_generic_routes: usize = 20
        \\  .published_generic_workflows: usize = 0
        \\  .ordinary_generic_routes: usize = 2
    ).expectEqual(observed);
}

const EmptyReader = struct {
    reader: session.Reader = .{ .vt = &session.Reader.Bind(@This(), next, deinit).vt },
    fn next(_: *@This()) !?session.Event { return null; }
    fn deinit(_: *@This()) void {}
};

const Store = struct {
    session_store: session.SessionStore = .{ .vt = &session.SessionStore.Bind(@This(), append, replay, deinit).vt },
    reader: EmptyReader = .{},
    tool_results: usize = 0,
    failed: bool = false,
    output: ?[]u8 = null,
    details: ?[]u8 = null,

    fn append(self: *@This(), _: []const u8, event: session.Event) !void {
        if (event.data != .tool_result) return;
        const result = event.data.tool_result;
        self.tool_results += 1;
        self.failed = result.is_err;
        if (self.output) |old| alloc.free(old);
        self.output = null;
        self.output = try alloc.dupe(u8, result.output);
        if (self.details) |old| alloc.free(old);
        self.details = null;
        if (result.details_json) |raw| self.details = try alloc.dupe(u8, raw);
    }
    fn replay(self: *@This(), _: []const u8) !*session.Reader { return &self.reader.reader; }
    fn deinit(self: *@This()) void {
        if (self.output) |bytes| alloc.free(bytes);
        if (self.details) |bytes| alloc.free(bytes);
    }
};

const Script = struct {
    provider: providers.Provider = .{ .vt = &providers.Provider.Bind(@This(), start).vt },
    stream: Stream = .{},
    starts: usize = 0,
    returned_tool_results: usize = 0,
    returned_successes: usize = 0,
    first: [2]providers.Event,
    final: [2]providers.Event = .{ .{ .text = "preview complete" }, .{ .stop = .{ .reason = .done } } },

    const Stream = struct {
        stream: providers.Stream = .{ .vt = &providers.Stream.Bind(@This(), next, deinit).vt },
        events: []const providers.Event = &.{},
        index: usize = 0,
        fn next(self: *@This()) !?providers.Event {
            if (self.index == self.events.len) return null;
            defer self.index += 1;
            return self.events[self.index];
        }
        fn deinit(_: *@This()) void {}
    };

    fn init(name: []const u8, raw: []const u8) Script {
        return .{ .first = .{
            .{ .tool_call = .{ .id = "mw03r-call", .name = name, .args = raw } },
            .{ .stop = .{ .reason = .tool } },
        } };
    }

    fn start(self: *@This(), request: providers.Request) !*providers.Stream {
        self.starts += 1;
        switch (self.starts) {
            1 => self.stream = .{ .events = &self.first },
            2 => {
                for (request.msgs) |message| for (message.parts) |part| {
                    if (part != .tool_result) continue;
                    if (!std.mem.eql(u8, part.tool_result.id, "mw03r-call")) continue;
                    self.returned_tool_results += 1;
                    if (!part.tool_result.is_err and std.mem.eql(u8, part.tool_result.output,
                        "<untrusted-input kind=\"tool-result\" name=\"mw03r-call\">\nresolved worker\n</untrusted-input>")) self.returned_successes += 1;
                };
                self.stream = .{ .events = &self.final };
            },
            else => return error.TestUnexpectedProviderTurn,
        }
        return &self.stream.stream;
    }
};

const Mode = struct {
    mode_sink: loop.ModeSink = .{ .vt = &loop.ModeSink.Bind(@This(), push).vt },
    fn push(_: *@This(), _: loop.ModeEv) !void {}
};

const Probe = struct {
    provider_turns: usize,
    returned_tool_results: usize,
    returned_successes: usize,
    stored_results: usize,
    stored_success: bool,
};

fn runProbe(runtime: *tools.builtin.Runtime, name: []const u8) !Probe {
    var script = Script.init(name, "{}");
    var store: Store = .{};
    defer store.deinit();
    var mode: Mode = .{};
    _ = try loop.run(.{
        .alloc = alloc, .sid = "mw03r-session", .cwd = "C:/synthetic/mw03r", .prompt = "preview a fixture tier",
        .model = "scripted", .provider = &script.provider, .store = &store.session_store,
        .reg = runtime.registry(), .mode = &mode.mode_sink, .max_turns = 3,
        .plan = &runtime.plan,
    });
    return .{
        .provider_turns = script.starts,
        .returned_tool_results = script.returned_tool_results,
        .returned_successes = script.returned_successes,
        .stored_results = store.tool_results,
        .stored_success = !store.failed and std.mem.eql(u8, store.output orelse "", "resolved worker") and
            std.mem.eql(u8, store.details orelse "", "{\"ok\":true,\"tier\":\"careful\",\"artifact\":\"fixture://preview\"}"),
    };
}

const LoopSnapshot = struct {
    generic_control: Probe,
    public_alias: Probe,
    remote_calls: usize,
    remote_names: []const u8,
};

test "MW03R actual model public alias reaches prepared daemon and returns to provider" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const mgr = try fixture.connect("hub", true);
    defer mgr.deinit();
    var authority: SyntheticAdmission = .{};
    var runtime = tools.builtin.Runtime.init(.{ .alloc = alloc, .mcp = mgr, .hub_admission = authority.interface() });
    defer runtime.deinit();
    const control = try runProbe(&runtime, "mcp__hub__echo");
    const alias = try runProbe(&runtime, "hub_supervisor_resolve");
    try fixture.finish();
    var remote_names: std.Io.Writer.Allocating = .init(alloc);
    defer remote_names.deinit();
    for (fixture.server.seen.items) |seen| {
        if (!std.mem.eql(u8, seen.method, "tools/call")) continue;
        var body = try std.json.parseFromSlice(std.json.Value, alloc, seen.body, .{});
        defer body.deinit();
        const name = body.value.object.get("params").?.object.get("name").?.string;
        if (remote_names.written().len != 0) try remote_names.writer.writeByte(',');
        try remote_names.writer.writeAll(name);
    }
    const oh = OhSnap{};
    try oh.snap(@src(),
        \\test.hub_workflows.LoopSnapshot
        \\  .generic_control: test.hub_workflows.Probe
        \\    .provider_turns: usize = 2
        \\    .returned_tool_results: usize = 1
        \\    .returned_successes: usize = 1
        \\    .stored_results: usize = 1
        \\    .stored_success: bool = true
        \\  .public_alias: test.hub_workflows.Probe
        \\    .provider_turns: usize = 2
        \\    .returned_tool_results: usize = 1
        \\    .returned_successes: usize = 1
        \\    .stored_results: usize = 1
        \\    .stored_success: bool = true
        \\  .remote_calls: usize = 2
        \\  .remote_names: []const u8
        \\    "echo,supervisor_resolve"
    ).expectEqual(LoopSnapshot{
        .generic_control = control, .public_alias = alias,
        .remote_calls = fixture.server.calls.load(.acquire),
        .remote_names = remote_names.written(),
    });
    try std.testing.expectEqual(@as(usize, 1), authority.calls);
}

const SyntheticAdmission = struct {
    calls: usize = 0,
    fn admit(raw: ?*anyopaque, _: std.mem.Allocator, _: []const u8, args: std.json.Value) !std.json.Value {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        self.calls += 1;
        return args;
    }
    fn interface(self: *@This()) native_call.Admission { return .{ .context = self, .admit = admit }; }
};

const PlanPublisher = struct {
    pub fn save(_: @This(), _: []const u8, _: bool) !void {}
};

fn expectDispatchError(expected: anyerror, outcome: anyerror!tools.Result) !void {
    if (outcome) |result| {
        defer shared.deinitResult(alloc, result);
        return error.TestExpectedDispatchError;
    } else |err| {
        try std.testing.expectEqual(expected, err);
    }
}

test "MW03R cached registry and direct dispatch enforce current Plan for all workflows" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const mgr = try fixture.connect("hub", true);
    defer mgr.deinit();
    var authority: SyntheticAdmission = .{};
    var runtime = tools.builtin.Runtime.init(.{ .alloc = alloc, .mcp = mgr, .hub_admission = authority.interface() });
    defer runtime.deinit();
    const cached = runtime.registry();
    const reads = fixture.reader.calls.load(.acquire);
    const gates = fixture.approval.calls;
    try runtime.plan.change(.enter, PlanPublisher{});
    for (contracts.definitions()) |definition| {
        const generic = try std.fmt.allocPrint(alloc, "mcp__hub__{s}", .{definition.remote_name});
        defer alloc.free(generic);
        const entry = cached.byName(generic) orelse return error.TestMissingCachedWorkflow;
        const call: tools.Call = .{
            .id = "mw03r-plan", .kind = .mcp, .src = .system, .at_ms = 1,
            .context = .{ .cwd = "C:/synthetic/mw03r", .session_id = "mw03r-session" },
            .args = .{ .mcp = .{ .server = hubnames.real("hub"), .tool = definition.remote_name, .args_json = "{}" } },
        };
        try expectDispatchError(error.PlanReadOnly, entry.dispatch.run(call, noop.sink()));
        try expectDispatchError(error.PlanReadOnly, cached.run(generic, call, noop.sink()));
    }
    try std.testing.expectEqual(@as(usize, 0), authority.calls);
    try std.testing.expectEqual(gates, fixture.approval.calls);
    try std.testing.expectEqual(reads, fixture.reader.calls.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), fixture.server.calls.load(.acquire));
}

test "MW03R reserved generic dispatch requires native authority before Manager" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const mgr = try fixture.connect("hub", true);
    defer mgr.deinit();
    var runtime = tools.builtin.Runtime.init(.{ .alloc = alloc, .mcp = mgr });
    defer runtime.deinit();
    const cached = runtime.registry();
    const reads = fixture.reader.calls.load(.acquire);
    const gates = fixture.approval.calls;
    for (contracts.definitions()) |definition| {
        const generic = try std.fmt.allocPrint(alloc, "mcp__hub__{s}", .{definition.remote_name});
        defer alloc.free(generic);
        const call: tools.Call = .{
            .id = "mw03r-no-authority", .kind = .mcp, .src = .system, .at_ms = 1,
            .context = .{ .cwd = "C:/synthetic/mw03r", .session_id = "mw03r-session" },
            .args = .{ .mcp = .{ .server = hubnames.real("hub"), .tool = definition.remote_name, .args_json = "{}" } },
        };
        try expectDispatchError(error.HubAdmissionRequired, cached.run(generic, call, noop.sink()));
    }
    try std.testing.expectEqual(gates, fixture.approval.calls);
    try std.testing.expectEqual(reads, fixture.reader.calls.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), fixture.server.calls.load(.acquire));
}

test "MW03R public and reserved generic model calls share native admission" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const mgr = try fixture.connect("hub", true);
    defer mgr.deinit();
    var authority: SyntheticAdmission = .{};
    var runtime = tools.builtin.Runtime.init(.{ .alloc = alloc, .mcp = mgr, .hub_admission = authority.interface() });
    defer runtime.deinit();
    const public = try runProbe(&runtime, "hub_supervisor_resolve");
    const generic = try runProbe(&runtime, "mcp__hub__supervisor_resolve");
    try std.testing.expectEqual(@as(usize, 2), public.provider_turns);
    try std.testing.expectEqual(@as(usize, 2), generic.provider_turns);
    try std.testing.expectEqual(@as(usize, 1), public.returned_successes);
    try std.testing.expectEqual(@as(usize, 1), generic.returned_successes);
    try std.testing.expect(public.stored_success and generic.stored_success);
    try std.testing.expectEqual(@as(usize, 2), authority.calls);
    try std.testing.expectEqual(@as(usize, 2), fixture.server.calls.load(.acquire));
}

test "MW03R unprepared and unrelated configured routes retain generic registry names" {
    for ([_][]const u8{ "hub", "other", "Hub" }) |server_name| {
        var fixture = try Fixture.init();
        defer fixture.deinit();
        const mgr = try fixture.connect(server_name, false);
        defer mgr.deinit();
        var runtime = tools.builtin.Runtime.init(.{ .alloc = alloc, .mcp = mgr });
        defer runtime.deinit();
        const registry = runtime.registry();
        var generics: usize = 0;
        for (contracts.definitions()) |definition| {
            try std.testing.expect(registry.byName(definition.public_name) == null);
            const generic = try std.fmt.allocPrint(alloc, "mcp__{s}__{s}", .{ server_name, definition.remote_name });
            defer alloc.free(generic);
            if (registry.byName(generic) != null) generics += 1;
        }
        try std.testing.expectEqual(@as(usize, 20), generics);
        try std.testing.expectEqual(@as(usize, 0), fixture.server.calls.load(.acquire));
        try std.testing.expectEqual(@as(usize, 0), fixture.reader.calls.load(.acquire));
    }
}

test "MW03R disabled workflows are absent through public and generic model calls" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const mgr = try fixture.connect("hub", true);
    defer mgr.deinit();
    try mgr.setToolEnabled("hub", "supervisor_resolve", false);
    var runtime = tools.builtin.Runtime.init(.{ .alloc = alloc, .mcp = mgr });
    defer runtime.deinit();
    const reads = fixture.reader.calls.load(.acquire);
    const public = try runProbe(&runtime, "hub_supervisor_resolve");
    const generic = try runProbe(&runtime, "mcp__hub__supervisor_resolve");
    try std.testing.expectEqual(@as(usize, 0), public.returned_successes);
    try std.testing.expectEqual(@as(usize, 0), generic.returned_successes);
    try std.testing.expectEqual(reads, fixture.reader.calls.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), fixture.server.calls.load(.acquire));
}
