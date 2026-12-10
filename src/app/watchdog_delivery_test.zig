//! Pinned sendCustomMessage queue semantics exercised through the real loop.
const std = @import("std");
const iog = @import("iog");
const loop = @import("../core/loop.zig");
const providers = @import("../core/providers.zig");
const session = @import("../core/session.zig");
const tools = @import("../core/tools.zig");
const wd = @import("subagent_watchdog.zig");
const Bridge = @import("watchdog_delivery.zig").Bridge;
const a = std.testing.allocator;
const done = [_]providers.Event{.{ .stop = .{ .reason = .done } }};
const warning = "<subagent_watchdog severity=\"blocker\" source=\"main\">public fixture</subagent_watchdog>";

const Fixture = struct {
    provider: providers.Provider = .{ .vt = &providers.Provider.Bind(@This(), start).vt },
    stream: providers.Stream = .{ .vt = &providers.Stream.Bind(@This(), next, nop).vt },
    session_store: session.SessionStore = .{ .vt = &session.SessionStore.Bind(@This(), append, replay, nop).vt },
    reader: session.Reader = .{ .vt = &session.Reader.Bind(@This(), read, nop).vt },
    mode_sink: loop.ModeSink = .{ .vt = &loop.ModeSink.Bind(@This(), push).vt },
    bridge: ?*Bridge = null,
    backing: ?*session.SessionStore = null,
    events: std.ArrayList(session.Event) = .empty,
    texts: [8]?[]u8 = @splat(null),
    scripts: [8][]const providers.Event = @splat(&done),
    starts: usize = 0,
    next_index: usize = 0,
    replay_index: usize = 0,
    replay_limit: usize = 0,
    depth: usize = 0,
    max_depth: usize = 0,
    queued: bool = false,
    enqueue_on_stop: bool = true,
    delivery: wd.Delivery = .{},
    second_message: ?[]const u8 = null,
    second_delivery: wd.Delivery = .{},
    custom_count: usize = 0,
    render_count: usize = 0,
    enqueue_on_custom: ?[]const u8 = null,
    custom_queued: bool = false,
    fail_store: bool = false,
    fail_render: bool = false,
    hook_start: usize = 0,
    hook_prepare: usize = 0,
    hook_finish: usize = 0,

    fn deinit(self: *@This()) void {
        for (self.events.items) |ev| ev.free(a);
        self.events.deinit(a);
        for (self.texts) |text| if (text) |value| a.free(value);
    }
    fn nop(_: *@This()) void {}
    fn start(self: *@This(), req: providers.Request) !*providers.Stream {
        if (self.starts == self.texts.len) return error.UnexpectedContinuation;
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(a);
        for (req.msgs) |msg| for (msg.parts) |part| switch (part) {
            .text => |text| {
                try out.appendSlice(a, text);
                try out.append(a, '\n');
            },
            else => {},
        };
        self.texts[self.starts] = try out.toOwnedSlice(a);
        self.starts += 1;
        self.next_index = 0;
        return &self.stream;
    }
    fn next(self: *@This()) !?providers.Event {
        const script = self.scripts[self.starts - 1];
        if (self.next_index >= script.len) return null;
        defer self.next_index += 1;
        return script[self.next_index];
    }
    fn append(self: *@This(), _: []const u8, ev: session.Event) !void {
        self.depth += 1;
        defer self.depth -= 1;
        self.max_depth = @max(self.depth, self.max_depth);
        if (ev.custom != null) {
            if (self.fail_store) return error.FixtureStoreFailed;
            self.custom_count += 1;
            if (self.enqueue_on_custom) |text| if (!self.custom_queued) {
                self.custom_queued = true;
                const sink = self.bridge.?.sink();
                try sink.send_fn(sink.context, text, .{});
            };
        }
        try self.events.append(a, try ev.dupe(a));
        if (self.backing) |store| try store.append("public-watchdog-fixture", ev);
        if (self.enqueue_on_stop and !self.queued and ev.data == .stop) {
            self.queued = true;
            const sink = self.bridge.?.sink();
            try sink.send_fn(sink.context, warning, self.delivery);
            if (self.second_message) |text| try sink.send_fn(sink.context, text, self.second_delivery);
        }
    }
    fn replay(self: *@This(), _: []const u8) !*session.Reader {
        if (self.backing) |store| return store.replay("public-watchdog-fixture");
        self.replay_index = 0;
        self.replay_limit = self.events.items.len;
        return &self.reader;
    }
    fn read(self: *@This()) !?session.Event {
        if (self.replay_index == self.replay_limit) return null;
        defer self.replay_index += 1;
        return self.events.items[self.replay_index];
    }
    fn push(self: *@This(), ev: loop.ModeEv) !void {
        if (ev == .session and ev.session.custom != null) {
            self.render_count += 1;
            if (self.fail_render) return error.FixtureRenderFailed;
        }
    }
    fn before(ctx: ?*anyopaque, _: *const loop.StartInfo) anyerror!?[]const u8 {
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        self.hook_start += 1;
        return "preserved system";
    }
    fn prepare(ctx: ?*anyopaque, _: *const loop.PrepareRequest) anyerror!?loop.RequestUpdate {
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        self.hook_prepare += 1;
        return null;
    }
    fn finish(ctx: ?*anyopaque, _: *const loop.CompletedTurn) anyerror!?loop.TurnDecision {
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        self.hook_finish += 1;
        return null;
    }
    fn run(self: *@This(), bridge: *Bridge) !void {
        self.bridge = bridge;
        _ = try loop.run(.{
            .alloc = a,
            .sid = "public-watchdog-fixture",
            .prompt = "go",
            .model = "m",
            .provider = &self.provider,
            .store = &self.session_store,
            .mode = &self.mode_sink,
            .reg = tools.Registry.init(&.{}),
            .pi_turns = true,
            .messages = bridge.source(),
            .hooks = .{ .context = self, .before_agent_start = before, .prepare_request = prepare, .finish_turn = finish },
        });
        try bridge.checkError();
    }
};

test "P20-delivery-warning reaches next provider request and preserves hooks" {
    var bridge = Bridge.init(a);
    defer bridge.deinit();
    var f = Fixture{};
    defer f.deinit();
    try f.run(&bridge);
    try std.testing.expectEqual(@as(usize, 2), f.starts);
    try std.testing.expect(std.mem.indexOf(u8, f.texts[1].?, warning) != null);
    try std.testing.expectEqual(@as(usize, 1), f.custom_count);
    try std.testing.expectEqual(@as(usize, 1), f.max_depth);
    try std.testing.expectEqual(@as(usize, 1), f.render_count);
    try std.testing.expectEqual(@as(usize, 1), f.hook_start);
    try std.testing.expectEqual(@as(usize, 2), f.hook_prepare);
    try std.testing.expectEqual(@as(usize, 2), f.hook_finish);
    const record = for (f.events.items) |ev| {
        if (ev.custom) |records| break records[0];
    } else return error.MissingCustomMessage;
    try std.testing.expectEqualStrings("subagent_watchdog_warning", record.custom_type);
    try std.testing.expect(record.message and record.display);
    const text = try std.json.parseFromSlice([]const u8, a, record.data_json, .{});
    defer text.deinit();
    try std.testing.expectEqualStrings(warning, text.value);
}

test "P20-delivery-triggerfalse persists without extra provider request" {
    var bridge = Bridge.init(a);
    defer bridge.deinit();
    var f = Fixture{ .delivery = .{ .deliver_as = .steer, .trigger_turn = false } };
    defer f.deinit();
    try f.run(&bridge);
    try std.testing.expectEqual(@as(usize, 1), f.starts);
    try std.testing.expectEqual(@as(usize, 1), f.custom_count);
    try std.testing.expectEqual(@as(usize, 1), f.render_count);
}

test "P20-delivery-native custom message survives replay and ignores custom state" {
    var bridge = Bridge.init(a);
    defer bridge.deinit();
    var f = Fixture{ .enqueue_on_stop = false };
    defer f.deinit();
    const records = [_]session.Event.Custom{.{ .custom_type = "subagent_watchdog_warning", .data_json = "\"saved public warning\"", .message = true, .display = true }};
    const state = [_]session.Event.Custom{.{ .custom_type = "watchdog-state", .data_json = "\"secret state fixture\"" }};
    try f.events.append(a, try (session.Event{ .custom = &records }).dupe(a));
    try f.events.append(a, try (session.Event{ .custom = &state }).dupe(a));
    try f.run(&bridge);
    try std.testing.expect(std.mem.indexOf(u8, f.texts[0].?, "saved public warning") != null);
    try std.testing.expect(std.mem.indexOf(u8, f.texts[0].?, "secret state fixture") == null);
}

test "P20-delivery-store failure is loud and retains queued message" {
    var bridge = Bridge.init(a);
    defer bridge.deinit();
    var f = Fixture{ .fail_store = true };
    defer f.deinit();
    try std.testing.expectError(error.FixtureStoreFailed, f.run(&bridge));
    try std.testing.expectEqual(@as(usize, 1), bridge.pendingCount());
    f.fail_store = false;
    const before_count = f.custom_count;
    try f.run(&bridge);
    try std.testing.expectEqual(before_count + 1, f.custom_count);
}

test "P20-delivery-render failure propagates at run boundary" {
    var bridge = Bridge.init(a);
    defer bridge.deinit();
    var f = Fixture{ .fail_render = true };
    defer f.deinit();
    try std.testing.expectError(error.FixtureRenderFailed, f.run(&bridge));
    try std.testing.expectEqual(@as(usize, 0), bridge.pendingCount());
    try std.testing.expectEqual(@as(usize, 1), f.custom_count);
    f.fail_render = false;
    try f.run(&bridge);
    try std.testing.expectEqual(@as(usize, 1), f.custom_count);
}

test "P20-delivery-owned callback copy and clarification type" {
    var bridge = Bridge.init(a);
    defer bridge.deinit();
    bridge.source().setActive(true);
    defer bridge.source().setActive(false);
    const sink = bridge.sink();
    var text = [_]u8{ 'h', 'e', 'l', 'p' };
    try sink.send_fn(sink.context, &text, .{ .kind = .clarification, .deliver_as = .steer });
    @memset(&text, 'x');
    const Consumer = struct {
        called: usize = 0,
        fn put(ctx: ?*anyopaque, msg: loop.QueuedMessage, committed: *bool) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            try std.testing.expectEqualStrings("help", msg.text);
            try std.testing.expectEqualStrings("subagent_watchdog_clarification", msg.custom_type);
            self.called += 1;
            committed.* = true;
        }
    };
    var consumer = Consumer{};
    _ = try bridge.source().drain(.steering, .{ .context = &consumer, .put_fn = Consumer.put });
    try std.testing.expectEqual(@as(usize, 1), consumer.called);
}

const tool_turn = [_]providers.Event{
    .{ .tool_call = .{ .id = "fixture-tool-1", .name = "public_missing_fixture", .args = "{}" } },
    .{ .tool_call = .{ .id = "fixture-tool-2", .name = "public_missing_fixture", .args = "{}" } },
    .{ .stop = .{ .reason = .tool } },
};

fn expectToolsBeforeCustom(f: *const Fixture) !void {
    var results: usize = 0;
    for (f.events.items) |ev| {
        if (ev.data == .tool_result) results += 1;
        if (ev.custom != null) try std.testing.expectEqual(@as(usize, 2), results);
    }
}

test "P20-delivery-steering follows entire tool batch and followup waits for idle boundary" {
    var bridge = Bridge.init(a);
    defer bridge.deinit();
    var f = Fixture{
        .delivery = .{ .deliver_as = .follow_up },
        .second_message = "steering fixture",
        .second_delivery = .{ .deliver_as = .steer },
    };
    defer f.deinit();
    f.scripts[0] = &tool_turn;
    try f.run(&bridge);
    try std.testing.expectEqual(@as(usize, 3), f.starts);
    try std.testing.expect(std.mem.indexOf(u8, f.texts[1].?, "steering fixture") != null);
    try std.testing.expect(std.mem.indexOf(u8, f.texts[1].?, warning) == null);
    try std.testing.expect(std.mem.indexOf(u8, f.texts[2].?, warning) != null);
    try expectToolsBeforeCustom(&f);
    try std.testing.expectEqual(@as(usize, 2), f.custom_count);
}

test "P20-delivery-context-only message waits for tool results and reaches natural next request" {
    var bridge = Bridge.init(a);
    defer bridge.deinit();
    var f = Fixture{ .delivery = .{ .deliver_as = .steer, .trigger_turn = false } };
    defer f.deinit();
    f.scripts[0] = &tool_turn;
    try f.run(&bridge);
    try std.testing.expectEqual(@as(usize, 2), f.starts);
    try std.testing.expect(std.mem.indexOf(u8, f.texts[1].?, warning) != null);
    try expectToolsBeforeCustom(&f);
    try std.testing.expectEqual(@as(usize, 1), f.custom_count);
}

test "P20-delivery-file store and Pi custom message roundtrip" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.openDir(iog.get(), ".", .{});
    var store = try session.FsStore.init(.{ .alloc = a, .dir = dir });
    defer store.deinit();
    var bridge = Bridge.init(a);
    defer bridge.deinit();
    var first = Fixture{ .backing = store.sessionStore() };
    defer first.deinit();
    try first.run(&bridge);
    try std.testing.expectEqual(@as(usize, 1), first.custom_count);
    try store.flushAll();
    var next_bridge = Bridge.init(a);
    defer next_bridge.deinit();
    var second = Fixture{ .backing = store.sessionStore(), .enqueue_on_stop = false };
    defer second.deinit();
    try second.run(&next_bridge);
    try std.testing.expect(std.mem.indexOf(u8, second.texts[0].?, warning) != null);
    var pi = try session.pi_interop.exportSession(a, first.events.items, .{
        .session_id = "public-watchdog-fixture",
        .cwd = "/public-fixture",
        .timestamp = "2026-11-04T00:00:00.000Z",
    });
    defer pi.deinit();
    var custom: usize = 0;
    var duplicate_user: usize = 0;
    for (pi.entries.items) |entry| {
        if (entry.kind == .custom_message) {
            custom += 1;
            try std.testing.expectEqualStrings("subagent_watchdog_warning", entry.customType().?);
            try std.testing.expectEqualStrings(warning, entry.field("content").?.string);
        }
        if (entry.kind == .message) {
            const msg = entry.field("message").?.object;
            const content = msg.get("content") orelse continue;
            if (content == .string and std.mem.eql(u8, content.string, warning)) duplicate_user += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), custom);
    try std.testing.expectEqual(@as(usize, 0), duplicate_user);
}

test "P20-delivery-FIFO drains with unlocked consumer callback" {
    var bridge = Bridge.init(a);
    bridge.setModes(.all, .all);
    defer bridge.deinit();
    bridge.source().setActive(true);
    defer bridge.source().setActive(false);
    const sink = bridge.sink();
    try sink.send_fn(sink.context, "first", .{});
    try sink.send_fn(sink.context, "second", .{});
    const Consumer = struct {
        bridge: *Bridge,
        count: usize = 0,
        fn put(ctx: ?*anyopaque, msg: loop.QueuedMessage, committed: *bool) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            const expected = [_][]const u8{ "first", "second", "third" };
            try std.testing.expect(self.count < expected.len);
            try std.testing.expectEqualStrings(expected[self.count], msg.text);
            if (self.count == 0) {
                const inner = self.bridge.sink();
                try inner.send_fn(inner.context, "third", .{});
            }
            self.count += 1;
            committed.* = true;
        }
    };
    var consumer = Consumer{ .bridge = &bridge };
    _ = try bridge.source().drain(.steering, .{ .context = &consumer, .put_fn = Consumer.put });
    try std.testing.expectEqual(@as(usize, 2), consumer.count);
    try std.testing.expectEqual(@as(usize, 1), bridge.pendingCount());
    _ = try bridge.source().drain(.steering, .{ .context = &consumer, .put_fn = Consumer.put });
    try std.testing.expectEqual(@as(usize, 3), consumer.count);
}

test "P20-delivery-snapshot defers callback-enqueued steering until following request" {
    var bridge = Bridge.init(a);
    defer bridge.deinit();
    bridge.setModes(.all, .all);
    var f = Fixture{ .enqueue_on_custom = "later queued warning" };
    defer f.deinit();
    try f.run(&bridge);
    try std.testing.expectEqual(@as(usize, 3), f.starts);
    try std.testing.expect(std.mem.indexOf(u8, f.texts[1].?, warning) != null);
    try std.testing.expect(std.mem.indexOf(u8, f.texts[1].?, "later queued warning") == null);
    try std.testing.expect(std.mem.indexOf(u8, f.texts[2].?, "later queued warning") != null);
    try std.testing.expectEqual(@as(usize, 1), f.max_depth);
}

test "P20-delivery-default queue modes take one message per provider request" {
    for ([_]wd.DeliverAs{ .default, .follow_up }) |delivery| {
        var bridge = Bridge.init(a);
        defer bridge.deinit();
        var f = Fixture{
            .second_message = "second queued warning",
            .delivery = .{ .deliver_as = delivery },
            .second_delivery = .{ .deliver_as = delivery },
        };
        defer f.deinit();
        try f.run(&bridge);
        try std.testing.expectEqual(@as(usize, 3), f.starts);
        try std.testing.expect(std.mem.indexOf(u8, f.texts[1].?, warning) != null);
        try std.testing.expect(std.mem.indexOf(u8, f.texts[1].?, "second queued warning") == null);
        try std.testing.expect(std.mem.indexOf(u8, f.texts[2].?, "second queued warning") != null);
    }
}

test "P20-delivery-all queue modes batch messages present at the boundary" {
    for ([_]wd.DeliverAs{ .default, .follow_up }) |delivery| {
        var bridge = Bridge.init(a);
        defer bridge.deinit();
        bridge.setModes(.all, .all);
        var f = Fixture{
            .second_message = "second queued warning",
            .delivery = .{ .deliver_as = delivery },
            .second_delivery = .{ .deliver_as = delivery },
        };
        defer f.deinit();
        try f.run(&bridge);
        try std.testing.expectEqual(@as(usize, 2), f.starts);
        try std.testing.expect(std.mem.indexOf(u8, f.texts[1].?, warning) != null);
        try std.testing.expect(std.mem.indexOf(u8, f.texts[1].?, "second queued warning") != null);
    }
}

const CustomStart = struct {
    before_count: usize = 0,
    agent_count: usize = 0,
    custom_seen: bool = false,
    fixture: *Fixture,
    bridge: ?*Bridge = null,
    message: loop.QueuedMessage = .{ .custom_type = "subagent_watchdog_warning", .text = warning },

    fn before(ctx: ?*anyopaque, info: *const loop.StartInfo) anyerror!?[]const u8 {
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        self.before_count += 1;
        self.custom_seen = info.start == .custom and info.prompt.len == 0 and info.images.len == 0;
        try std.testing.expectEqual(@as(usize, 0), self.fixture.custom_count);
        return "custom system";
    }
    fn agent(ctx: ?*anyopaque) anyerror!void {
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        self.agent_count += 1;
        try std.testing.expectEqual(@as(usize, 1), self.before_count);
        try std.testing.expectEqual(@as(usize, 0), self.fixture.custom_count);
    }
    fn run(self: *@This(), receipt: *bool) !void {
        _ = try loop.run(.{
            .alloc = a,
            .sid = "public-watchdog-fixture",
            .start = .{ .custom = self.message },
            .start_committed = receipt,
            .messages = if (self.bridge) |bridge| bridge.source() else null,
            .model = "m",
            .provider = &self.fixture.provider,
            .store = &self.fixture.session_store,
            .mode = &self.fixture.mode_sink,
            .reg = tools.Registry.init(&.{}),
            .pi_turns = true,
            .hooks = .{ .context = self, .before_agent_start = before, .agent_start = agent },
        });
    }
};

test "P20-IDLE custom start preserves hooks and writes no user prompt" {
    var f: Fixture = .{ .enqueue_on_stop = false };
    defer f.deinit();
    var hooks: CustomStart = .{ .fixture = &f };
    var committed = false;
    try hooks.run(&committed);
    var prompt_count: usize = 0;
    for (f.events.items) |ev| if (ev.data == .prompt) {
        prompt_count += 1;
    };
    const summary: []const u8 = try std.fmt.allocPrint(a, "before={d};agent={d};custom={};committed={};prompts={d};stored={d};rendered={d};requests={d}", .{ hooks.before_count, hooks.agent_count, hooks.custom_seen, committed, prompt_count, f.custom_count, f.render_count, f.starts });
    defer a.free(summary);
    const oh = @import("ohsnap"){};
    try oh.snap(@src(),
        \\[]const u8
        \\  "before=1;agent=1;custom=true;committed=true;prompts=0;stored=1;rendered=1;requests=1"
    ).expectEqual(summary);
    const first = f.texts[0].?;
    try std.testing.expect(std.mem.indexOf(u8, first, warning) != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, first, warning));
}

test "P20-IDLE custom start store failure retains uncommitted receipt and never starts provider" {
    var f: Fixture = .{ .enqueue_on_stop = false, .fail_store = true };
    defer f.deinit();
    var hooks: CustomStart = .{ .fixture = &f };
    var committed = false;
    try std.testing.expectError(error.FixtureStoreFailed, hooks.run(&committed));
    try std.testing.expect(!committed);
    try std.testing.expectEqual(@as(usize, 0), f.starts);
}

test "P20-IDLE custom start render failure preserves durable receipt and never starts provider" {
    var f: Fixture = .{ .enqueue_on_stop = false, .fail_render = true };
    defer f.deinit();
    var hooks: CustomStart = .{ .fixture = &f };
    var committed = false;
    try std.testing.expectError(error.FixtureRenderFailed, hooks.run(&committed));
    try std.testing.expect(committed);
    try std.testing.expectEqual(@as(usize, 1), f.custom_count);
    try std.testing.expectEqual(@as(usize, 0), f.starts);
}

const IdleConsumer = struct {
    fixture: *Fixture,
    fn consumer(self: *@This()) loop.MessageConsumer {
        return .{ .context = self, .put_fn = put };
    }
    fn put(raw: ?*anyopaque, message: loop.QueuedMessage, receipt: *bool) !void {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        try loop.appendCustom(a, "public-watchdog-fixture", &self.fixture.session_store, &self.fixture.mode_sink, 1234, message, receipt);
    }
};
const WakeCounter = struct {
    count: usize = 0,
    fn notifier(self: *@This()) Bridge.Notifier {
        return .{ .context = self, .notify_fn = wake };
    }
    fn wake(raw: ?*anyopaque) void {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        self.count += 1;
    }
};

test "P20-IDLE unset and false idle messages persist and render without model run" {
    for ([_]?bool{ null, false }) |trigger| {
        var bridge = Bridge.init(a);
        defer bridge.deinit();
        var f: Fixture = .{ .enqueue_on_stop = false };
        defer f.deinit();
        var consumer: IdleConsumer = .{ .fixture = &f };
        const sink = bridge.sink();
        try sink.send_fn(sink.context, warning, .{ .trigger_turn = trigger });
        try std.testing.expect((try bridge.idle(consumer.consumer())) == null);
        try std.testing.expectEqual(@as(usize, 1), f.custom_count);
        try std.testing.expectEqual(@as(usize, 1), f.render_count);
        try std.testing.expectEqual(@as(usize, 0), f.starts);
        try std.testing.expectEqual(@as(usize, 0), bridge.pendingCount());
    }
}

test "P20-IDLE explicit idle trigger reserves custom start and classifies later enqueue active" {
    var bridge = Bridge.init(a);
    defer bridge.deinit();
    var f: Fixture = .{ .enqueue_on_stop = false };
    defer f.deinit();
    f.bridge = &bridge;
    var consumer: IdleConsumer = .{ .fixture = &f };
    const sink = bridge.sink();
    try sink.send_fn(sink.context, warning, .{ .trigger_turn = true });
    try sink.send_fn(sink.context, "arrived while preparing", .{});
    const claim = (try bridge.idle(consumer.consumer())) orelse return error.ExpectedIdleStart;
    try std.testing.expectEqual(@as(usize, 0), f.custom_count);
    var hooks: CustomStart = .{ .fixture = &f, .bridge = &bridge, .message = claim.message };
    var committed = false;
    try hooks.run(&committed);
    try bridge.finishStart(claim.id, committed);
    try std.testing.expectEqual(@as(usize, 1), f.starts);
    try std.testing.expectEqual(@as(usize, 2), f.custom_count);
    try std.testing.expectEqual(@as(usize, 0), bridge.pendingCount());
    try std.testing.expect(std.mem.indexOf(u8, f.texts[0].?, "arrived while preparing") != null);
    try std.testing.expect((try bridge.idle(consumer.consumer())) == null);
}

test "P20-IDLE failed start retains uncommitted queue without auto retry and removes durable render failure" {
    for ([_]bool{ false, true }) |render| {
        var bridge = Bridge.init(a);
        defer bridge.deinit();
        var f: Fixture = .{ .enqueue_on_stop = false, .fail_store = !render, .fail_render = render };
        defer f.deinit();
        f.bridge = &bridge;
        var consumer: IdleConsumer = .{ .fixture = &f };
        const sink = bridge.sink();
        try sink.send_fn(sink.context, warning, .{ .trigger_turn = true });
        const claim = (try bridge.idle(consumer.consumer())) orelse return error.ExpectedIdleStart;
        var hooks: CustomStart = .{ .fixture = &f, .bridge = &bridge, .message = claim.message };
        var committed = false;
        try std.testing.expectError(if (render) error.FixtureRenderFailed else error.FixtureStoreFailed, hooks.run(&committed));
        try bridge.finishStart(claim.id, committed);
        try std.testing.expect(committed == render);
        try std.testing.expectEqual(@as(usize, if (render) 0 else 1), bridge.pendingCount());
        try std.testing.expect((try bridge.idle(consumer.consumer())) == null);
        f.fail_store = false;
        f.fail_render = false;
        try f.run(&bridge);
        try std.testing.expectEqual(@as(usize, 1), f.custom_count);
        try std.testing.expectEqual(@as(usize, 0), bridge.pendingCount());
    }
}

test "P20-IDLE notifier signals enqueues and pending attachment and stays detached" {
    var bridge = Bridge.init(a);
    defer bridge.deinit();
    var counter: WakeCounter = .{};
    const sink = bridge.sink();
    try sink.send_fn(sink.context, "queued before attachment", .{});
    _ = bridge.setNotifier(counter.notifier());
    defer _ = bridge.setNotifier(null);
    try std.testing.expectEqual(@as(usize, 1), counter.count);
    try sink.send_fn(sink.context, "queued with attachment", .{});
    try std.testing.expectEqual(@as(usize, 2), counter.count);
    _ = bridge.setNotifier(null);
    try sink.send_fn(sink.context, "queued after detach", .{});
    try std.testing.expectEqual(@as(usize, 2), counter.count);
}

test "P20-IDLE notifier detach waits for an in-flight producer callback" {
    var bridge = Bridge.init(a);
    defer bridge.deinit();
    const Race = struct {
        bridge: *Bridge,
        mu: std.Io.Mutex = .init,
        cv: std.Io.Condition = .init,
        entered: bool = false,
        release: bool = false,
        detaching: bool = false,
        detached: bool = false,
        count: usize = 0,
        failure: ?anyerror = null,
        fn notify(ctx: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.mu.lockUncancelable(iog.get());
            defer self.mu.unlock(iog.get());
            self.count += 1;
            self.entered = true;
            self.cv.broadcast(iog.get());
            while (!self.release) self.cv.wait(iog.get(), &self.mu) catch {};
        }
        fn post(self: *@This()) void {
            const sink = self.bridge.sink();
            sink.send_fn(sink.context, "public concurrent message", .{}) catch |err| {
                self.failure = err;
            };
        }
        fn detach(self: *@This()) void {
            self.mu.lockUncancelable(iog.get());
            self.detaching = true;
            self.cv.broadcast(iog.get());
            self.mu.unlock(iog.get());
            _ = self.bridge.setNotifier(null);
            self.mu.lockUncancelable(iog.get());
            self.detached = true;
            self.cv.broadcast(iog.get());
            self.mu.unlock(iog.get());
        }
    };
    var race: Race = .{ .bridge = &bridge };
    _ = bridge.setNotifier(.{ .context = &race, .notify_fn = Race.notify });
    defer _ = bridge.setNotifier(null);
    const producer = try std.Thread.spawn(.{}, Race.post, .{&race});
    race.mu.lockUncancelable(iog.get());
    while (!race.entered) race.cv.wait(iog.get(), &race.mu) catch {};
    race.mu.unlock(iog.get());
    const detacher = try std.Thread.spawn(.{}, Race.detach, .{&race});
    race.mu.lockUncancelable(iog.get());
    while (!race.detaching) race.cv.wait(iog.get(), &race.mu) catch {};
    const returned_while_callback_alive = race.detached;
    race.release = true;
    race.cv.broadcast(iog.get());
    race.mu.unlock(iog.get());
    producer.join();
    detacher.join();
    if (race.failure) |err| return err;
    try std.testing.expect(!returned_while_callback_alive);
    try std.testing.expect(race.detached);
    const sink = bridge.sink();
    try sink.send_fn(sink.context, "after notifier target lifetime", .{});
    try std.testing.expectEqual(@as(usize, 1), race.count);
}

test "P20-IDLE custom WTF8 content uses canonical JSON and survives replay" {
    var bridge = Bridge.init(a);
    defer bridge.deinit();
    var f: Fixture = .{ .enqueue_on_stop = false };
    defer f.deinit();
    const text = &[_]u8{ 'x', 0xed, 0xa0, 0x80, 'y' };
    var start: CustomStart = .{ .fixture = &f, .message = .{ .text = text, .custom_type = "subagent_watchdog_warning" } };
    var committed = false;
    try start.run(&committed);
    try std.testing.expect(committed);
    var json: ?[]const u8 = null;
    for (f.events.items) |event| if (event.custom) |custom| {
        if (custom.len > 0) json = custom[0].data_json;
    };
    const expected = [_]u8{ 34, 120, 92, 117, 100, 56, 48, 48, 121, 34 };
    try std.testing.expectEqualStrings(&expected, json orelse return error.MissingCustom);
    try f.run(&bridge);
    try std.testing.expect(std.mem.indexOf(u8, f.texts[1].?, text) != null);
    try std.testing.expectEqual(@as(usize, 1), f.custom_count);
}

test "P20-INIT rejected custom start resets an earlier committed receipt" {
    var f: Fixture = .{ .enqueue_on_stop = false };
    defer f.deinit();
    var receipt = true;
    try std.testing.expectError(error.EmptySessionId, loop.LoopCtx.init(.{
        .alloc = a,
        .sid = "",
        .start = .{ .custom = .{ .custom_type = "warning", .text = warning } },
        .start_committed = &receipt,
        .model = "m",
        .provider = &f.provider,
        .store = &f.session_store,
        .mode = &f.mode_sink,
        .reg = tools.Registry.init(&.{}),
    }));
    try std.testing.expect(!receipt);
    try std.testing.expectEqual(@as(usize, 0), f.starts);
    try std.testing.expectEqual(@as(usize, 0), f.custom_count);
}

test "P20-NOTIFY an idle notice starts a turn, a busy one waits for the follow-up boundary, a late one wakes the idle session" {
    var bridge = Bridge.init(a);
    defer bridge.deinit();
    var f: Fixture = .{ .enqueue_on_stop = false };
    defer f.deinit();
    f.bridge = &bridge;
    var consumer: IdleConsumer = .{ .fixture = &f };
    var counter: WakeCounter = .{};
    _ = bridge.setNotifier(counter.notifier());
    defer _ = bridge.setNotifier(null);
    const notices = bridge.noticeSink();
    const source = bridge.source();

    // Idle: the notice reserves the start of a turn, as `subagent-notify`.
    try notices.post("idle notice");
    try std.testing.expectEqual(@as(usize, 1), counter.count);
    const claim = (try bridge.idle(consumer.consumer())) orelse return error.ExpectedIdleStart;
    try std.testing.expectEqualStrings("subagent-notify", claim.message.custom_type);
    try std.testing.expectEqualStrings("idle notice", claim.message.text);
    try std.testing.expect(claim.message.display);
    try bridge.finishStart(claim.id, true);
    try std.testing.expectEqual(@as(usize, 0), bridge.pendingCount());

    // Busy: no start of its own; the turn's follow-up boundary takes it, and
    // its steering boundary does not.
    source.setActive(true);
    try notices.post("busy notice");
    try std.testing.expect((try bridge.idle(consumer.consumer())) == null);
    try std.testing.expectEqual(@as(usize, 0), (try source.drain(.steering, consumer.consumer())).count);
    try std.testing.expectEqual(@as(usize, 1), (try source.drain(.follow_up, consumer.consumer())).count);
    try std.testing.expectEqual(@as(usize, 1), f.custom_count);
    source.setActive(false);
    try std.testing.expect((try bridge.idle(consumer.consumer())) == null);
    try std.testing.expectEqual(@as(usize, 0), bridge.pendingCount());

    // Late: it came after the boundary of a turn that was ending. The session
    // is woken for it once the turn is over, and it starts the next turn.
    source.setActive(true);
    try notices.post("late notice");
    const woken = counter.count;
    source.setActive(false);
    try std.testing.expectEqual(woken + 1, counter.count);
    const late = (try bridge.idle(consumer.consumer())) orelse return error.ExpectedLateStart;
    try std.testing.expectEqualStrings("late notice", late.message.text);
    try bridge.finishStart(late.id, true);
    try std.testing.expectEqual(@as(usize, 0), bridge.pendingCount());

    // A late notice whose start failed waits for the next intentional run:
    // no retry loop.
    source.setActive(true);
    try notices.post("unlucky notice");
    source.setActive(false);
    const unlucky = (try bridge.idle(consumer.consumer())) orelse return error.ExpectedLateStart;
    try bridge.finishStart(unlucky.id, false);
    source.setActive(true);
    source.setActive(false);
    try std.testing.expect((try bridge.idle(consumer.consumer())) == null);
    try std.testing.expectEqual(@as(usize, 1), bridge.pendingCount());
    try std.testing.expectEqual(@as(usize, 1), (try source.drain(.follow_up, consumer.consumer())).count);

    // A watchdog message a turn left over still waits for the next intentional
    // run, as before.
    source.setActive(true);
    const sink = bridge.sink();
    try sink.send_fn(sink.context, warning, .{ .deliver_as = .follow_up, .trigger_turn = true });
    source.setActive(false);
    try std.testing.expect((try bridge.idle(consumer.consumer())) == null);
    try std.testing.expectEqual(@as(usize, 1), bridge.pendingCount());
}

test "P20-NOTIFY a notice that could not be queued fails the consumer once" {
    var bridge = Bridge.init(a);
    defer bridge.deinit();
    var counter: WakeCounter = .{};
    _ = bridge.setNotifier(counter.notifier());
    defer _ = bridge.setNotifier(null);
    bridge.noticeSink().fail(error.DeliberateNoticeFailure);
    bridge.noticeSink().fail(error.SecondNoticeFailure);
    // The session is woken to meet the failure.
    try std.testing.expectEqual(@as(usize, 2), counter.count);
    try std.testing.expectError(error.DeliberateNoticeFailure, bridge.checkError());
    try bridge.checkError();
}

/// A settle hook that stands in for `Run.settle`: a background job ends during
/// the wait and queues its notice.
const NoticeOnSettle = struct {
    bridge: *Bridge,
    calls: usize = 0,
    cancel_seen: bool = false,

    fn hook(self: *NoticeOnSettle) Bridge.Settle {
        return .{ .context = self, .settle_fn = settle };
    }

    fn settle(ctx: ?*anyopaque, cancel: ?*loop.CancelSrc) anyerror!void {
        const self: *NoticeOnSettle = @ptrCast(@alignCast(ctx.?));
        self.calls += 1;
        if (cancel != null) self.cancel_seen = true;
        if (self.calls == 1) try self.bridge.noticeSink().post("Background task completed: **scout** (subagent-1)\n\nsettled answer");
    }
};

test "P20-SETTLE a headless loop settles its background work before its last follow-up check and answers the notice" {
    var bridge = Bridge.init(a);
    defer bridge.deinit();
    var waiter: NoticeOnSettle = .{ .bridge = &bridge };
    bridge.settle_hook = waiter.hook();
    var f: Fixture = .{ .enqueue_on_stop = false };
    defer f.deinit();
    try f.run(&bridge);
    // The first request ends the run's work; the wait queues the notice, the
    // follow-up check takes it, and a second request answers it. The second
    // boundary settles again and finds nothing.
    try std.testing.expectEqual(@as(usize, 2), f.starts);
    try std.testing.expectEqual(@as(usize, 2), waiter.calls);
    try std.testing.expect(std.mem.indexOf(u8, f.texts[0].?, "settled answer") == null);
    try std.testing.expect(std.mem.indexOf(u8, f.texts[1].?, "settled answer") != null);
    try std.testing.expectEqual(@as(usize, 1), f.custom_count);
    try std.testing.expectEqual(@as(usize, 0), bridge.pendingCount());

    // Without a hook (an interactive session) the loop does not wait.
    var plain = Bridge.init(a);
    defer plain.deinit();
    var g: Fixture = .{ .enqueue_on_stop = false };
    defer g.deinit();
    try g.run(&plain);
    try std.testing.expectEqual(@as(usize, 1), g.starts);
}
