//! Row P09: the owner's `provider-hub.ts` — the twenty `hub_*` tools it
//! registers, the two `hub-*` commands, and the activity capture.
//!
//! The captured inventory (the Pi profile inventory, row P09) is the only
//! record of the extension: its file name, the twenty tool names, the two
//! command names and the eight event names. The extension's own bytes are the
//! owner's and are not in this tree, so every fixture here is synthetic.
const std = @import("std");
const hubnames = @import("../core/names.zig");
const iog = @import("iog");
const tools = @import("../core/tools.zig");
const builtin_tools = @import("../core/tools/builtin.zig");
const hub_tool = @import("../core/tools/hub_tool.zig");
const hub_provider = @import("../core/providers/hub.zig");
const mcp_manager = @import("../core/mcp/manager.zig");
const pi_mode = @import("../app/pi_mode.zig");
const pi_profile = @import("../app/pi_profile.zig");
const plugin_enable = @import("../app/plugin_enable.zig");
const hub_activity = @import("../app/hub_activity.zig");
const cmdpicker = @import("../modes/tui/cmdpicker.zig");
const mock = @import("mcp_http_mock.zig");
const noop_sink = @import("../core/testutil/noop_sink.zig");

const Allocator = std.mem.Allocator;
const testing = std.testing;

/// A profile file read from the temporary profile; absent is null.
fn readTemporary(_: *anyopaque, alloc: Allocator, path: []const u8, max: usize) pi_profile.ReadError!?[]u8 {
    const file = iog.openFileAbsolute(path, .{}) catch return null;
    defer iog.close(file);
    const bytes = iog.readFileAllocHandle(alloc, file, max + 1) catch return error.ReadFailed;
    if (bytes.len > max) {
        alloc.free(bytes);
        return error.TooLarge;
    }
    return bytes;
}

/// The registry a bare Pi-profile run publishes for a profile root.
///
/// The profile is prepared from the temporary directory, the extensions are
/// resolved against the real filesystem, and pz's Pi registry is built from
/// the result: the same three steps the runtime takes.
fn piProfileRegistry(
    alloc: Allocator,
    root: []const u8,
    runtime: *builtin_tools.Runtime,
    selected: *pi_mode.Tools,
    profile: *pi_profile.Profile,
    resolved: *plugin_enable.Resolved,
) !tools.Registry {
    profile.* = try pi_profile.prepare(alloc, .{
        .profile_dir = root,
        .home_dir = root,
        .project_dir = root,
        .settings_json = "{}",
    }, .{ .context = undefined, .readFn = readTemporary });
    resolved.* = try plugin_enable.resolve(alloc, profile, plugin_enable.SysFs.fs(), .{});
    const extension = try pi_mode.extensionTools(alloc, resolved);
    defer alloc.free(extension);
    selected.* = try pi_mode.selectTools(alloc, null, .{}, extension);
    runtime.* = builtin_tools.Runtime.init(.{
        .alloc = alloc,
        .tool_mask = builtin_tools.mask_all,
        .tool_ceiling = builtin_tools.mask_all,
        .pi = selected.mode,
    });
    return runtime.registry();
}

test "P09C a Pi profile that loads provider-hub.ts publishes the twenty hub tools" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    // The installed shape of the Pi profile inventory row P09: the
    // owner's own extension file in the profile's extensions directory. Every
    // byte is fake: the inventory carries none of the file.
    try iog.makePath(tmp.dir, "extensions");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "extensions/provider-hub.ts", .data = "// the owner's extension\n" });

    var profile: pi_profile.Profile = undefined;
    var resolved: plugin_enable.Resolved = undefined;
    var selected: pi_mode.Tools = undefined;
    var runtime: builtin_tools.Runtime = undefined;
    const registry = try piProfileRegistry(alloc, root, &runtime, &selected, &profile, &resolved);
    defer selected.deinit();
    defer resolved.deinit();
    defer profile.deinit();
    defer runtime.deinit();

    // The extension's file is the gate.
    try testing.expect(resolved.hub);
    try testing.expect(selected.mode.hub);
    // The twenty tools, with the names, the descriptions and the schemas the
    // inventory and the recorded oracle carry.
    try testing.expectEqual(@as(usize, 20), hub_tool.definitions().len);
    for (hub_tool.definitions()) |definition| {
        const entry = registry.byName(definition.public_name) orelse {
            std.debug.print("the registry has no {s}\n", .{definition.public_name});
            return error.TestMissingHubTool;
        };
        try testing.expectEqualStrings(definition.description, entry.spec.desc);
        const schema = entry.spec.schema_json orelse return error.TestMissingHubSchema;
        try testing.expectEqualStrings(definition.schema_json, schema);
        try testing.expectEqual(tools.Kind.mcp, entry.kind);
    }
}

test "P09C a Pi profile without provider-hub.ts publishes no hub tool" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);

    var profile: pi_profile.Profile = undefined;
    var resolved: plugin_enable.Resolved = undefined;
    var selected: pi_mode.Tools = undefined;
    var runtime: builtin_tools.Runtime = undefined;
    const registry = try piProfileRegistry(alloc, root, &runtime, &selected, &profile, &resolved);
    defer selected.deinit();
    defer resolved.deinit();
    defer profile.deinit();
    defer runtime.deinit();

    try testing.expect(!resolved.hub);
    try testing.expect(!selected.mode.hub);
    for (hub_tool.definitions()) |definition| {
        try testing.expect(registry.byName(definition.public_name) == null);
    }
}

/// The admission the native workflow handler runs before the call reaches the
/// service: the arguments come back unchanged.
fn admit(context: ?*anyopaque, alloc: Allocator, remote: []const u8, value: std.json.Value) anyerror!std.json.Value {
    _ = context;
    _ = alloc;
    _ = remote;
    return value;
}

test "P09C a hub tool call reaches the stub Hub endpoint" {
    const alloc = testing.allocator;
    const all_remote = blk: {
        const tags = std.meta.tags(@import("../core/hub/workflow.zig").Name);
        var names: [tags.len][]const u8 = undefined;
        for (tags, 0..) |tag, i| names[i] = @tagName(tag);
        break :blk names;
    };
    const reply = "{\"content\":[{\"type\":\"text\",\"text\":\"information ready\"}],\"structuredContent\":{\"ok\":true,\"provenance\":\"fixture://information\"}}";
    var server = try mock.Server.init(alloc, .{
        .tool_names = &all_remote,
        .call_replies = &.{.{ .result_json = reply }},
    });
    defer server.deinit();
    const thread = try server.spawn();
    defer server.join(thread) catch @panic("the stub endpoint did not stop");

    const url = try server.urlAlloc(alloc, "/mcp");
    defer alloc.free(url);
    var prepared = try hub_provider.prepare(alloc, .{
        .connection = .{
            .base_url = url,
            .mcp_url = url,
            .credential = .{ .environment = "PZ_TEST_HUB_REFERENCE" },
            .identity = "fixture-id",
            .client_host = "fixture-host",
            .harness_version = "pz/test",
        },
        .catalog_json = "{\"providers\":[{\"name\":\"mock\",\"models\":[\"chosen\"]}]}",
        .selected_model = "chosen",
    });
    defer prepared.deinit();

    const Fixture = struct {
        fn read(raw: ?*anyopaque, _: hub_provider.Credential, out: []u8) !usize {
            _ = raw;
            const token = "p09c-synthetic-token";
            @memcpy(out[0..token.len], token);
            return token.len;
        }
    };
    // The manager approves nothing without a gate: the test's gate lets the
    // one call through.
    const Gate = struct {
        gate: mcp_manager.Gate = .{ .vt = &mcp_manager.Gate.Bind(@This(), decide).vt },
        fn decide(self: *@This(), _: []const u8, _: []const u8) !mcp_manager.Decision {
            _ = self;
            return .allow_once;
        }
    };
    var gate: Gate = .{};
    const mgr = try mcp_manager.Manager.start(alloc, &.{.{ .name = hubnames.real("hub"), .command = "", .url = url }}, .{
        .gate = &gate.gate,
        .hub = .{ .connection = prepared.connection, .reader = .{ .context = undefined, .read = Fixture.read } },
    });
    defer mgr.deinit();

    var runtime = builtin_tools.Runtime.init(.{
        .alloc = alloc,
        .tool_mask = builtin_tools.mask_all,
        .tool_ceiling = builtin_tools.mask_all,
        .mcp = mgr,
        .hub_admission = .{ .context = undefined, .admit = admit },
        .pi = .{ .order = &.{"hub_supervisor_config"}, .hub = true },
    });
    defer runtime.deinit();

    const cwd = try iog.cwdAlloc(alloc);
    defer alloc.free(cwd);
    const call = tools.Call{
        .id = "p09c-call",
        .kind = .mcp,
        .src = .model,
        .at_ms = 1,
        .context = .{ .cwd = cwd, .session_id = "p09c-session" },
        .args = .{ .mcp = .{ .server = hubnames.real("hub"), .tool = "supervisor_config", .args_json = "{}" } },
    };
    const sink = noop_sink.sink();
    const result = try runtime.registry().run("hub_supervisor_config", call, sink);
    defer tools.shared.deinitResult(alloc, result);
    if (result.final == .failed) {
        std.debug.print("the hub call failed: {t} ({s})\n", .{ result.final.failed.kind, result.final.failed.msg });
        return error.TestUnexpectedResult;
    }

    // The stub endpoint saw the call, and the tool it names.
    var saw_call = false;
    for (0..server.requestCount()) |index| {
        if (!std.mem.eql(u8, server.methodAt(index), "tools/call")) continue;
        saw_call = true;
    }
    try testing.expect(saw_call);
}

/// The spool the recorder's tests use: the queue's own interface, over a
/// buffer the test reads.
const FakeSpool = struct {
    events: std.ArrayListUnmanaged([]u8) = .empty,
    buffered: usize = 0,
    published: usize = 0,
    drains: usize = 0,

    fn deinit(self: *FakeSpool) void {
        for (self.events.items) |raw| testing.allocator.free(raw);
        self.events.deinit(testing.allocator);
    }

    fn enqueue(context: ?*anyopaque, raw: []const u8) !void {
        const self: *FakeSpool = @ptrCast(@alignCast(context.?));
        const owned = try testing.allocator.dupe(u8, raw);
        errdefer testing.allocator.free(owned);
        try self.events.append(testing.allocator, owned);
        self.buffered += 1;
    }

    fn pump(context: ?*anyopaque) !void {
        const self: *FakeSpool = @ptrCast(@alignCast(context.?));
        self.published += self.buffered;
        self.buffered = 0;
    }

    fn flush(context: ?*anyopaque) !void {
        _ = context;
    }

    fn drain(context: ?*anyopaque, _: u64) !void {
        const self: *FakeSpool = @ptrCast(@alignCast(context.?));
        self.drains += 1;
    }

    fn status(context: ?*anyopaque) hub_activity.Spool.Status {
        const self: *FakeSpool = @ptrCast(@alignCast(context.?));
        return .{ .buffered = self.buffered, .pending = self.published };
    }

    fn expectKind(self: *const FakeSpool, index: usize, want: []const u8) !void {
        var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, self.events.items[index], .{});
        defer parsed.deinit();
        try testing.expectEqualStrings(want, parsed.value.object.get("event_kind").?.string);
    }

    fn expectMethod(self: *const FakeSpool, index: usize, want: []const u8) !void {
        var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, self.events.items[index], .{});
        defer parsed.deinit();
        try testing.expectEqualStrings(want, parsed.value.object.get("capture_method").?.string);
    }
};

test "P09C the eight recorded events reach the capture" {
    var spool: FakeSpool = .{};
    defer spool.deinit();
    var recorder: hub_activity.Recorder = undefined;
    try recorder.init(testing.allocator, .{
        .enabled = true,
        .spool_dir = "/pz/p09c-spool",
        .spool = .{
            .context = &spool,
            .enqueue = FakeSpool.enqueue,
            .pump = FakeSpool.pump,
            .flush = FakeSpool.flush,
            .drain = FakeSpool.drain,
            .status = FakeSpool.status,
        },
        .session_id = "session-a",
        .cwd = "/pz/p09c",
    });
    defer recorder.deinit();
    try testing.expect(recorder.enabled());

    // The eight recorded events, in the order the run reaches them.
    recorder.input();
    recorder.beforeAgentStart();
    recorder.turnStart();
    recorder.toolResult("read", true);
    recorder.messageEnd(.{
        .provider = "fixture-provider",
        .model = "fixture-model",
        .input = .{ .integer = 10 },
        .output = .{ .integer = 4 },
        .cache_read = .{ .integer = 0 },
        .cache_write = .{ .integer = 0 },
        .reasoning = .unknown,
        .input_basis = .cache_inclusive,
    });
    recorder.agentSettled();
    recorder.sessionShutdown(250);

    // The capture's own events, with the capture method each one names.
    try testing.expectEqual(@as(usize, 4), spool.events.items.len);
    try spool.expectKind(0, "session_started");
    try spool.expectMethod(0, "pz.session_start");
    try spool.expectKind(1, "tool_completed");
    try spool.expectMethod(1, "pz.tool_result");
    try spool.expectKind(2, "model_usage");
    try spool.expectMethod(2, "pz.message_end.client_normalized");
    try spool.expectKind(3, "session_ended");
    try spool.expectMethod(3, "pz.session_shutdown");
}

test "same-folder selection rebinds Hub activity to the selected session" {
    var spool: FakeSpool = .{};
    defer spool.deinit();
    var recorder: hub_activity.Recorder = undefined;
    try recorder.init(testing.allocator, .{
        .enabled = true,
        .spool_dir = "/pz/p09c-spool",
        .spool = .{
            .context = &spool,
            .enqueue = FakeSpool.enqueue,
            .pump = FakeSpool.pump,
            .flush = FakeSpool.flush,
            .drain = FakeSpool.drain,
            .status = FakeSpool.status,
        },
        .session_id = "session-a",
        .cwd = "/pz/p09c",
    });
    defer recorder.deinit();
    recorder.selectSession("session-a");
    recorder.selectSession("session-b");
    recorder.selectSession("session-b");
    try testing.expectEqual(@as(usize, 0), spool.drains);
    recorder.toolResult("read", true);
    try testing.expectEqual(@as(usize, 4), spool.events.items.len);
    try spool.expectKind(0, "session_started");
    try spool.expectKind(1, "session_ended");
    try spool.expectKind(2, "session_started");
    try spool.expectKind(3, "tool_completed");
    for (spool.events.items, [_][]const u8{ "session-a", "session-a", "session-b", "session-b" }) |event, sid| {
        var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, event, .{});
        defer parsed.deinit();
        try testing.expectEqualStrings(sid, parsed.value.object.get("client_session_id").?.string);
    }
}

test "P09C the two commands report the capture and publish the spool" {
    var spool: FakeSpool = .{};
    defer spool.deinit();
    var recorder: hub_activity.Recorder = undefined;
    try recorder.init(testing.allocator, .{
        .enabled = true,
        .spool_dir = "/pz/p09c-spool",
        .spool = .{
            .context = &spool,
            .enqueue = FakeSpool.enqueue,
            .pump = FakeSpool.pump,
            .flush = FakeSpool.flush,
            .drain = FakeSpool.drain,
            .status = FakeSpool.status,
        },
        .session_id = "session-a",
        .cwd = "/pz/p09c",
    });
    defer recorder.deinit();
    recorder.toolResult("read", true);

    const status = try recorder.statusText(testing.allocator);
    defer testing.allocator.free(status);
    try testing.expect(std.mem.indexOf(u8, status, "Hub activity capture: enabled") != null);
    // The session's own start and the tool result are both in the spool.
    try testing.expect(std.mem.indexOf(u8, status, "spool: buffered=2") != null);

    const refresh = try recorder.refreshText(testing.allocator);
    defer testing.allocator.free(refresh);
    try testing.expect(std.mem.indexOf(u8, refresh, "published 2 event(s)") != null);
    try testing.expectEqual(@as(usize, 2), spool.published);
}

test "P09C a run without the extension has no capture and says so" {
    var recorder: hub_activity.Recorder = undefined;
    try recorder.init(testing.allocator, .{ .enabled = false });
    defer recorder.deinit();
    try testing.expect(!recorder.enabled());
    const status = try recorder.statusText(testing.allocator);
    defer testing.allocator.free(status);
    try testing.expect(std.mem.indexOf(u8, status, "unavailable") != null);
    try testing.expect(std.mem.indexOf(u8, status, "provider-hub.ts") != null);
    const refresh = try recorder.refreshText(testing.allocator);
    defer testing.allocator.free(refresh);
    try testing.expect(std.mem.indexOf(u8, refresh, "no spool") != null);
}

test "P09C the Pi picker lists the two commands only while the extension is loaded" {
    const without = cmdpicker.Picker.updatePiWith("hub", .{}) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(usize, 0), without.n);
    const with = cmdpicker.Picker.updatePiWith("hub", .{ .hub = true }) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(usize, 2), with.n);
    var saw_status = false;
    var saw_refresh = false;
    for (with.matches[0..with.n]) |index| {
        const name = cmdpicker.pi_all_cmds[index].name;
        if (std.mem.eql(u8, name, hub_activity.status_command)) saw_status = true;
        if (std.mem.eql(u8, name, hub_activity.refresh_command)) saw_refresh = true;
    }
    try testing.expect(saw_status);
    try testing.expect(saw_refresh);
}

test "MEM-RECORDER: the recorder owns the call id it keys a call by" {
    const alloc = std.testing.allocator;
    var rec: hub_activity.Recorder = .{ .alloc = alloc };
    defer rec.deinit();
    // The event's memory is the writer's: it frees and reuses it once the entry is published.
    var id = "call-1".*;
    rec.onSessionEvent(.{ .data = .{ .tool_call = .{ .id = &id, .name = "bash", .args = "{}" } } });
    @memset(&id, 'x');
    try std.testing.expectEqualStrings("bash", rec.calls.get("call-1") orelse return error.TestUnexpectedResult);
    // The same id again replaces the call without leaking the old key or name.
    rec.onSessionEvent(.{ .data = .{ .tool_call = .{ .id = "call-1", .name = "read", .args = "{}" } } });
    try std.testing.expectEqual(@as(usize, 1), rec.calls.count());
    try std.testing.expectEqualStrings("read", rec.calls.get("call-1").?);
    rec.onSessionEvent(.{ .data = .{ .tool_result = .{ .id = "call-1", .output = "" } } });
    try std.testing.expectEqual(@as(usize, 0), rec.calls.count());
    // A call left open is freed by deinit (the testing allocator reports a leak).
    rec.onSessionEvent(.{ .data = .{ .tool_call = .{ .id = "call-2", .name = "bash", .args = "{}" } } });
}
