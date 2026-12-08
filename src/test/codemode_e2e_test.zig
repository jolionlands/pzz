//! CM-9: the Pi-profile wiring, the TUI row and the end-to-end test.
//!
//! Plan: `docs/ux/2026-11-03-codemode-plan.md` §CM-9. Pi source:
//! `pi-coding-agent/dist/extensions/codemode/tool.js` (`CODEMODE_TOOL_NAME`, the
//! `ensureDiscoveryActive` exposure model), `.../codemode/execute.js` (`executeCodemode`) and
//! `.../codemode/renderer.js` (the TUI row, tested in `src/modes/tui/tool_view.zig`).
//!
//! The tests here are the acceptance gate of the package: a **default Pi profile** — one whose
//! `mcp.json` names an MCP server with the default (`codemode`) exposure — declares the `codemode`
//! tool, and a model call that writes a script reaches the server's tool through `tools.*`, gets
//! Pi's result text back as the tool result, and records it in the session. That is the behaviour
//! CM-8's D-11 flip deferred the MCP tools behind, and CM-9 closes it.
//!
//! Selected with `zig build test -Dtest-filter=CM9`.
const std = @import("std");
const iog = @import("iog");

const providers = @import("../core/providers.zig");
const tools = @import("../core/tools.zig");
const builtin_tools = @import("../core/tools/builtin.zig");
const codemode = @import("../core/tools/codemode.zig");
const codemode_catalogue = @import("../core/tools/codemode_catalogue.zig");
const codemode_run = @import("../core/tools/codemode_run.zig");
const codemode_session = @import("../core/tools/codemode_session.zig");
const mcp_tool = @import("../core/tools/mcp_tool.zig");
const mcp_config = @import("../core/mcp/config.zig");
const manager = @import("../core/mcp/manager.zig");
const loop = @import("../core/loop.zig");
const session = @import("../core/session.zig");
const pi_mode = @import("../app/pi_mode.zig");

const mock = @import("mcp_http_mock.zig");
const deadline_mock = @import("mcp_deadline_mock.zig");

const testing = std.testing;

// ------------------------------------------------------------------------------------------
// Fixtures
// ------------------------------------------------------------------------------------------

/// Pi's `mcp.json`: one server with the **default** exposure, which is `codemode`
/// (`core/mcp/config.zig:355`). The URL is the loopback mock's.
fn writeProfile(a: std.mem.Allocator, url: []const u8, options: []const u8) ![]u8 {
    return std.fmt.allocPrint(a,
        \\{{"mcpServers":{{"mock":{{"url":"{s}"}}}}{s}}}
    , .{ url, options });
}

const Approval = struct {
    gate: manager.Gate = .{ .vt = &manager.Gate.Bind(@This(), decide).vt },
    fn decide(_: *@This(), _: []const u8, _: []const u8) !manager.Decision {
        return .allow_once;
    }
};

const Mode = struct {
    mode_sink: loop.ModeSink = .{ .vt = &loop.ModeSink.Bind(@This(), push).vt },
    /// When set, the sink records the provider tool results it forwards. The print sink
    /// (`-p`) and the JSON writer (`--mode json`) both consume exactly this event, so a test
    /// that sees it here sees what those modes would print.
    arena: ?std.mem.Allocator = null,
    tool_results: std.ArrayList([]const u8) = .empty,
    /// CM-9: every `tools.Event.update` the loop forwarded (`ModeEv.tool.update`): the snapshots
    /// Pi's `onUpdate` publishes while a script runs, in order.
    tool_updates: std.ArrayList([]const u8) = .empty,

    fn push(self: *@This(), ev: loop.ModeEv) !void {
        const a = self.arena orelse return;
        switch (ev) {
            .provider => |pev| switch (pev) {
                .tool_result => |tr| try self.tool_results.append(a, try a.dupe(u8, tr.output)),
                else => {},
            },
            .tool => |tev| switch (tev) {
                .update => |u| try self.tool_updates.append(a, try a.dupe(u8, u.details_json)),
                else => {},
            },
            else => {},
        }
    }
};

const NullSink = struct {
    sink: tools.Sink = .{ .vt = &tools.Sink.Bind(@This(), push).vt },
    fn push(_: *@This(), _: tools.Event) !void {}
};

/// One tool result the provider's request carried, copied out of the borrowed request.
const ResultCopy = struct {
    id: []const u8 = "",
    output: []const u8 = "",
    is_err: bool = false,
    details_json: ?[]const u8 = null,
};

/// What the provider saw on one model call.
const RequestCopy = struct {
    tools: [16][]const u8 = undefined,
    tools_len: usize = 0,
    results: [8]ResultCopy = undefined,
    results_len: usize = 0,
};

/// A provider whose stream emits one scripted turn per model call, and that records the tool
/// list and every tool result each request carries.
const Scripted = struct {
    const Stream = struct {
        stream: providers.Stream = .{ .vt = &providers.Stream.Bind(@This(), @This().next, @This().deinit).vt },
        evs: []const providers.Event = &.{},
        idx: usize = 0,
        fn next(self: *@This()) !?providers.Event {
            if (self.idx >= self.evs.len) return null;
            const ev = self.evs[self.idx];
            self.idx += 1;
            return ev;
        }
        fn deinit(_: *@This()) void {}
    };

    provider: providers.Provider = .{ .vt = &providers.Provider.Bind(@This(), @This().start).vt },
    stream_impl: Stream = .{},
    turns: []const []const providers.Event,
    arena: std.mem.Allocator,
    started: usize = 0,
    requests: [4]RequestCopy = undefined,

    fn start(self: *@This(), req: providers.Request) !*providers.Stream {
        if (self.started >= self.turns.len) return error.TestUnexpectedResult;
        var copy = RequestCopy{};
        for (req.tools, 0..) |tool, index| {
            if (index >= copy.tools.len) return error.TestUnexpectedResult;
            copy.tools[index] = try self.arena.dupe(u8, tool.name);
            copy.tools_len += 1;
        }
        for (req.msgs) |msg| for (msg.parts) |part| switch (part) {
            .tool_result => |result| {
                if (copy.results_len >= copy.results.len) return error.TestUnexpectedResult;
                copy.results[copy.results_len] = .{
                    .id = try self.arena.dupe(u8, result.id),
                    .output = try self.arena.dupe(u8, result.output),
                    .is_err = result.is_err,
                    .details_json = if (result.details_json) |json| try self.arena.dupe(u8, json) else null,
                };
                copy.results_len += 1;
            },
            else => {},
        };
        self.requests[self.started] = copy;
        self.stream_impl = .{ .evs = self.turns[self.started] };
        self.started += 1;
        return &self.stream_impl.stream;
    }

    fn request(self: *const @This(), index: usize) RequestCopy {
        return self.requests[index];
    }

    fn hasTool(self: *const @This(), index: usize, name: []const u8) bool {
        const req = self.requests[index];
        for (req.tools[0..req.tools_len]) |tool| {
            if (std.mem.eql(u8, tool, name)) return true;
        }
        return false;
    }
};

/// The session the loop writes: it keeps what CM-9 asserts on — every `tool_result` and every
/// custom entry — and replays nothing (the branch is empty).
const Store = struct {
    const ReaderImpl = struct {
        reader: session.Reader = .{ .vt = &session.Reader.Bind(ReaderImpl, next, ReaderImpl.deinit).vt },
        parent: *Store = undefined,
        slot: [1]session.Event.Custom = undefined,
        cursor: usize = 0,

        /// The branch the hook replays: one event per `codemode-store` entry, in append order.
        fn next(self: *ReaderImpl) !?session.Event {
            const parent = self.parent;
            if (self.cursor >= parent.custom_records.items.len) return null;
            self.slot[0] = parent.custom_records.items[self.cursor];
            self.cursor += 1;
            return .{ .custom = self.slot[0..], .data = .{ .noop = {} } };
        }
        fn deinit(_: *ReaderImpl) void {}
    };

    session_store: session.SessionStore = .{ .vt = &session.SessionStore.Bind(Store, append, replay, deinit).vt },
    reader_impl: ReaderImpl = .{},
    arena: std.mem.Allocator,
    results: std.ArrayList([]const u8) = .empty,
    details: std.ArrayList(?[]const u8) = .empty,
    errors: std.ArrayList(bool) = .empty,
    custom_types: std.ArrayList([]const u8) = .empty,
    custom_data: std.ArrayList([]const u8) = .empty,
    custom_records: std.ArrayList(session.Event.Custom) = .empty,

    fn append(self: *Store, sid: []const u8, event: session.Event) !void {
        _ = sid;
        switch (event.data) {
            .tool_result => |result| {
                try self.results.append(self.arena, try self.arena.dupe(u8, result.output));
                try self.details.append(self.arena, if (result.details_json) |json| try self.arena.dupe(u8, json) else null);
                try self.errors.append(self.arena, result.is_err);
            },
            else => {},
        }
        if (event.custom) |records| for (records) |record| {
            const custom_type = try self.arena.dupe(u8, record.custom_type);
            const data_json = try self.arena.dupe(u8, record.data_json);
            try self.custom_types.append(self.arena, custom_type);
            try self.custom_data.append(self.arena, data_json);
            try self.custom_records.append(self.arena, .{ .custom_type = custom_type, .data_json = data_json });
        };
    }

    fn replay(self: *Store, _: []const u8) !*session.Reader {
        self.reader_impl.parent = self;
        self.reader_impl.cursor = 0;
        return &self.reader_impl.reader;
    }

    fn deinit(_: *Store) void {}

    fn lastResult(self: *const Store) ?[]const u8 {
        if (self.results.items.len == 0) return null;
        return self.results.items[self.results.items.len - 1];
    }
};

/// A configured Pi profile: the `mcp.json` document, the servers it names, the tools Pi selects,
/// and the tool runtime the loop dispatches through.
///
/// The gate and the runtime are heap-owned: the manager keeps the gate's address, and a
/// `Runtime`'s registry rows point at its own `dispatch` field, so neither may move after they
/// are built.
const Profile = struct {
    alloc: std.mem.Allocator,
    doc: []u8,
    cfg: mcp_config.Config,
    gate: *Approval,
    mgr: *manager.Manager,
    selected: pi_mode.Tools,
    runtime: *builtin_tools.Runtime,

    fn init(a: std.mem.Allocator, tmp: *std.testing.TmpDir, url: []const u8, doc_extra: []const u8) !Profile {
        // A real profile file: the run's `mcp.json` is written into the temp profile and parsed
        // back from disk, exactly as pz loads a profile's document.
        const text = try writeProfile(a, url, doc_extra);
        defer a.free(text);
        try iog.writeFile(tmp.dir, "mcp.json", text);
        const doc = try tmp.dir.readFileAlloc(iog.get(), "mcp.json", a, .limited(64 * 1024));
        errdefer a.free(doc);
        var cfg = try mcp_config.parseDocument(a, doc, null);
        errdefer cfg.deinit();
        try testing.expectEqual(@as(usize, 0), cfg.diagnostics.len);
        const gate = try a.create(Approval);
        errdefer a.destroy(gate);
        gate.* = .{};
        const mgr = try manager.Manager.start(a, cfg.servers, .{ .gate = &gate.gate });
        errdefer mgr.deinit();
        var selected = try pi_mode.selectTools(a, null, .{
            // Pi's `ensureDiscoveryActive`: a `codemode` exposure asks for the codemode tool, and
            // the document's `autoEnableCodemode` decides whether the tool is activated.
            .codemode_mcp_tools = mcp_tool.needsCodemode(cfg.servers),
            .deferred_mcp_tools = mcp_tool.needsToolSearch(cfg.servers),
            .auto_enable_codemode = cfg.auto_enable_codemode,
        }, &.{});
        errdefer selected.deinit();
        try testing.expectEqual(@as(?[]const u8, null), selected.unavailable);
        const runtime = try a.create(builtin_tools.Runtime);
        errdefer a.destroy(runtime);
        runtime.* = builtin_tools.Runtime.init(.{
            .alloc = a,
            .mcp = mgr,
            .pi = selected.mode,
        });
        return .{ .alloc = a, .doc = doc, .cfg = cfg, .gate = gate, .mgr = mgr, .selected = selected, .runtime = runtime };
    }

    fn deinit(self: *Profile) void {
        self.runtime.deinit();
        self.alloc.destroy(self.runtime);
        self.selected.deinit();
        self.mgr.deinit();
        self.alloc.destroy(self.gate);
        self.cfg.deinit();
        self.alloc.free(self.doc);
    }
};

// ------------------------------------------------------------------------------------------
// 1. The acceptance gate: a default Pi profile reaches a codemode-exposed MCP tool
// ------------------------------------------------------------------------------------------

test "CM9 e2e: a model call runs a script that calls an MCP mock tool" {
    const a = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const aa = arena_state.allocator();

    var server = try mock.Server.init(a, .{
        .tool_names = &.{"echo"},
        // The script's call must reach this server with `{text:"hi"}`; the reply is what the
        // script resolves to and what Pi's result text carries.
        .call_replies = &.{.{ .result_json = "{\"content\":[{\"type\":\"text\",\"text\":\"hi from the mock\"}]}" }},
    });
    defer server.deinit();
    const url = try server.urlAlloc(a, "/mcp");
    defer a.free(url);
    const thread = try server.spawn();
    defer server.join(thread) catch @panic("CM9 mock join failed");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var profile = try Profile.init(a, &tmp, url, "");
    defer profile.deinit();
    // The document's default exposure really is Pi's `codemode`, and it activates the tool.
    try testing.expect(profile.cfg.auto_enable_codemode);
    try testing.expectEqual(mcp_config.Exposure.codemode, profile.cfg.find("mock").?.exposure);
    try testing.expect(profile.selected.active.len != 0);
    var codemode_active = false;
    for (profile.selected.active) |name| {
        if (std.mem.eql(u8, name, codemode.CODEMODE_TOOL_NAME)) codemode_active = true;
    }
    try testing.expect(codemode_active);

    const reg = profile.runtime.registry();
    // CM-9 closes the D-11 window: the deferred MCP tool is registered again, and only the
    // codemode tool is declared to the model.
    try testing.expect(builtin_tools.codemodeActive(reg));
    try testing.expect(reg.byName("mcp__mock__echo") != null);
    try testing.expect(!reg.byName("mcp__mock__echo").?.declared());
    // Pi's description is the loadout's, not the placeholder.
    const entry = reg.byName(codemode.CODEMODE_TOOL_NAME).?;
    try testing.expect(std.mem.startsWith(u8, entry.spec.desc, codemode.DESCRIPTION_INTRO));
    try testing.expect(std.mem.indexOf(u8, entry.spec.desc, "Globals:") != null);
    try testing.expectEqualStrings(codemode.codemodeSchema, entry.spec.schema_json.?);

    // Turn 1: the model writes a script that calls the server's tool. Turn 2 ends the run.
    const first = [_]providers.Event{
        .{ .tool_call = .{
            .id = "cm9-call-1",
            .name = codemode.CODEMODE_TOOL_NAME,
            .args = "{\"code\":\"return await tools.mcp__mock__echo({text: \\\"hi\\\"});\"}",
        } },
        .{ .stop = .{ .reason = .tool } },
    };
    const second = [_]providers.Event{.{ .stop = .{ .reason = .done } }};
    const turns = [_][]const providers.Event{&first, &second};
    var provider = Scripted{ .turns = &turns, .arena = aa };
    var store = Store{ .arena = aa };
    var mode: Mode = .{ .arena = aa };

    _ = try loop.run(.{
        .alloc = a,
        .sid = "cm9-session",
        .pi_turns = true,
        .cwd = ".",
        .prompt = "call the mock",
        .model = "cm9-model",
        .provider_label = "cm9-provider",
        .provider = &provider.provider,
        .store = &store.session_store,
        .reg = reg,
        .mode = &mode.mode_sink,
        .max_turns = 4,
    });

    // Two model calls; the first declared `codemode` and not the deferred MCP tool.
    try testing.expectEqual(@as(usize, 2), provider.started);
    try testing.expect(provider.hasTool(0, codemode.CODEMODE_TOOL_NAME));
    try testing.expect(!provider.hasTool(0, "mcp__mock__echo"));

    // Turn 2 carried the tool result: Pi's text, with the script's returned value.
    const second_request = provider.request(1);
    try testing.expectEqual(@as(usize, 1), second_request.results_len);
    const result = second_request.results[0];
    try testing.expect(!result.is_err);
    try testing.expect(std.mem.startsWith(u8, result.output, "Script completed\nWall time "));
    try testing.expect(std.mem.indexOf(u8, result.output, "\nOutput:\nhi from the mock") != null);
    try testing.expect(result.details_json != null);
    {
        var parsed = try std.json.parseFromSlice(std.json.Value, a, result.details_json.?, .{});
        defer parsed.deinit();
        const calls = parsed.value.object.get("calls").?.array;
        try testing.expectEqual(@as(usize, 1), calls.items.len);
        try testing.expectEqualStrings("mcp__mock__echo", calls.items[0].object.get("name").?.string);
        try testing.expectEqualStrings("ok", calls.items[0].object.get("status").?.string);
        try testing.expect(calls.items[0].object.get("durationMs") != null);
        try testing.expectEqualStrings(
            "{\"text\":\"hi\"}",
            calls.items[0].object.get("args").?.string,
        );
    }

    // The script's output is also the session's tool result (Pi's `tool_result` entry).
    try testing.expect(store.lastResult() != null);
    try testing.expect(std.mem.indexOf(u8, store.lastResult().?, "\nOutput:\nhi from the mock") != null);
    try testing.expectEqual(@as(usize, 1), store.errors.items.len);
    try testing.expect(!store.errors.items[0]);

    // The print (`-p`) and JSON (`--mode json`) sinks read `ModeEv.provider.tool_result`; the
    // event carries Pi's text, so those modes show the same result the model saw.
    try testing.expectEqual(@as(usize, 1), mode.tool_results.items.len);
    try testing.expect(std.mem.startsWith(u8, mode.tool_results.items[0], "Script completed\nWall time "));
    try testing.expect(std.mem.indexOf(u8, mode.tool_results.items[0], "\nOutput:\nhi from the mock") != null);

    // The MCP tool received the model's arguments: exactly one `tools/call`, with `text: "hi"`.
    var calls_seen: usize = 0;
    for (0..server.requestCount()) |i| {
        if (std.mem.eql(u8, server.methodAt(i), "tools/call")) {
            calls_seen += 1;
            try testing.expect(std.mem.indexOf(u8, server.bodyAt(i), "\"text\":\"hi\"") != null);
        }
    }
    try testing.expectEqual(@as(usize, 1), calls_seen);
}

test "CM9 e2e: a script failure reaches the model as an error result" {
    const a = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const aa = arena_state.allocator();

    var server = try mock.Server.init(a, .{ .tool_names = &.{"echo"} });
    defer server.deinit();
    const url = try server.urlAlloc(a, "/mcp");
    defer a.free(url);
    const thread = try server.spawn();
    defer server.join(thread) catch @panic("CM9 mock join failed");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var profile = try Profile.init(a, &tmp, url, "");
    defer profile.deinit();
    const reg = profile.runtime.registry();

    // The script writes output and then throws: finding F5's shape, through a real loop run.
    const first = [_]providers.Event{
        .{ .tool_call = .{
            .id = "cm9-call-fail",
            .name = codemode.CODEMODE_TOOL_NAME,
            .args = "{\"code\":\"text(\\\"before\\\");\\nthrow new Error(\\\"boom\\\");\"}",
        } },
        .{ .stop = .{ .reason = .tool } },
    };
    const second = [_]providers.Event{.{ .stop = .{ .reason = .done } }};
    const turns = [_][]const providers.Event{&first, &second};
    var provider = Scripted{ .turns = &turns, .arena = aa };
    var store = Store{ .arena = aa };
    var mode: Mode = .{};

    _ = try loop.run(.{
        .alloc = a,
        .sid = "cm9-session-fail",
        .pi_turns = true,
        .cwd = ".",
        .prompt = "fail",
        .model = "cm9-model",
        .provider_label = "cm9-provider",
        .provider = &provider.provider,
        .store = &store.session_store,
        .reg = reg,
        .mode = &mode.mode_sink,
        .max_turns = 4,
    });

    const second_request = provider.request(1);
    try testing.expectEqual(@as(usize, 1), second_request.results_len);
    const result = second_request.results[0];
    try testing.expect(result.is_err);
    try testing.expect(std.mem.startsWith(u8, result.output, "Script failed\nWall time "));
    try testing.expect(std.mem.indexOf(u8, result.output, "\nOutput:\nbefore") != null);
    try testing.expect(std.mem.indexOf(u8, result.output, "Script error:\nError: boom") != null);
    // The failed run is still recorded with `is_err` and its details.
    try testing.expectEqual(@as(usize, 1), store.errors.items.len);
    try testing.expect(store.errors.items[0]);
}

test "CM9 e2e: a script's store writes are replayed by the next call" {
    const a = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const aa = arena_state.allocator();

    var server = try mock.Server.init(a, .{ .tool_names = &.{"echo"} });
    defer server.deinit();
    const url = try server.urlAlloc(a, "/mcp");
    defer a.free(url);
    const thread = try server.spawn();
    defer server.join(thread) catch @panic("CM9 mock join failed");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var profile = try Profile.init(a, &tmp, url, "");
    defer profile.deinit();
    const reg = profile.runtime.registry();

    var store = Store{ .arena = aa };
    // CM-9: the session hook the app attaches to a Pi-profile run (`core.codemode_session`).
    var session_hook = codemode_session.Session.init(a, &store.session_store, "cm9-store");
    defer session_hook.deinit();
    profile.runtime.codemode_hook = &session_hook.codemode_hook;
    defer profile.runtime.codemode_hook = null;

    // Two codemode calls: the first writes `k`, the second reads it. Each call's branch is
    // replayed from the session, so the second script sees the first call's entry.
    const first = [_]providers.Event{
        .{ .tool_call = .{
            .id = "cm9-store-1",
            .name = codemode.CODEMODE_TOOL_NAME,
            .args = "{\"code\":\"store(\\\"k\\\", 7);\\nreturn \\\"wrote\\\";\"}",
        } },
        .{ .stop = .{ .reason = .tool } },
    };
    const second = [_]providers.Event{
        .{ .tool_call = .{
            .id = "cm9-store-2",
            .name = codemode.CODEMODE_TOOL_NAME,
            .args = "{\"code\":\"return String(load(\\\"k\\\"));\"}",
        } },
        .{ .stop = .{ .reason = .tool } },
    };
    const third = [_]providers.Event{.{ .stop = .{ .reason = .done } }};
    const turns = [_][]const providers.Event{&first, &second, &third};
    var provider = Scripted{ .turns = &turns, .arena = aa };
    var mode: Mode = .{};

    _ = try loop.run(.{
        .alloc = a,
        .sid = "cm9-store",
        .pi_turns = true,
        .cwd = ".",
        .prompt = "store and load",
        .model = "cm9-model",
        .provider_label = "cm9-provider",
        .provider = &provider.provider,
        .store = &store.session_store,
        .reg = reg,
        .mode = &mode.mode_sink,
        .max_turns = 6,
    });

    // Pi's `codemode-store` entry: one custom entry, with the `{set, delete}` payload.
    try testing.expectEqual(@as(usize, 1), store.custom_types.items.len);
    try testing.expectEqualStrings("codemode-store", store.custom_types.items[0]);
    try testing.expectEqualStrings("{\"set\":{\"k\":7},\"delete\":[]}", store.custom_data.items[0]);

    // The second call's result carries the value the first one stored.
    try testing.expectEqual(@as(usize, 3), provider.started);
    const last = provider.request(2).results;
    try testing.expectEqual(@as(usize, 2), provider.request(2).results_len);
    const second_result = last[1];
    try testing.expect(!second_result.is_err);
    try testing.expect(std.mem.indexOf(u8, second_result.output, "\nOutput:\n7") != null);
}

test "CM9 e2e: autoEnableCodemode false leaves the deferred tool unreachable and codemode off" {
    const a = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const aa = arena_state.allocator();
    _ = aa;

    var server = try mock.Server.init(a, .{ .tool_names = &.{"echo"} });
    defer server.deinit();
    const url = try server.urlAlloc(a, "/mcp");
    defer a.free(url);
    const thread = try server.spawn();
    defer server.join(thread) catch @panic("CM9 mock join failed");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var profile = try Profile.init(a, &tmp, url, ",\"autoEnableCodemode\":false");
    defer profile.deinit();
    try testing.expectEqual(false, profile.cfg.auto_enable_codemode);
    const reg = profile.runtime.registry();
    // Pi's `ensureDiscoveryActive`: the switch is off, so the codemode tool is not active, and
    // the D-11 deferral leaves the MCP tool registered but declared to nobody.
    try testing.expect(reg.byName(codemode.CODEMODE_TOOL_NAME) == null);
    try testing.expect(reg.byName("mcp__mock__echo") != null);
    try testing.expect(!reg.byName("mcp__mock__echo").?.declared());
    try testing.expect(!builtin_tools.codemodeActive(reg));
}

// ------------------------------------------------------------------------------------------
// 2. Cancellation (Esc / abort) through the real wiring
// ------------------------------------------------------------------------------------------

/// The nested dispatcher a real Pi-profile run supplies: the loop's own `NestedTools`.
fn nestedFor(a: std.mem.Allocator, reg: tools.Registry, mode: *Mode) loop.NestedTools {
    return loop.NestedTools.init(.{
        .alloc = a,
        .sid = "cm9-cancel",
        .pi_turns = true,
        .cwd = ".",
        .prompt = "cancel",
        .model = "cm9-model",
        .provider_label = "cm9-provider",
        .provider = undefined,
        .store = undefined,
        .reg = reg,
        .mode = &mode.mode_sink,
    });
}

test "CM9 cancel: Esc stops a running script and its nested call" {
    const a = testing.allocator;

    // The mock enters `tools/call`, flips the codemode call's own cancel source (Pi's `signal`),
    // and only then answers: the script must stop while its tool is in flight.
    var cancel: deadline_mock.Cancel = .{};
    var server = try deadline_mock.Server.init();
    defer server.deinit();
    server.method = "tools/call";
    server.stage = .body;
    server.delay_ms = 600;
    server.cancel = &cancel;
    var future = try server.start();
    defer server.join(&future) catch @panic("CM9 deadline mock join failed");
    const url = try server.url(a);
    defer a.free(url);

    var approval: Approval = .{};
    const mgr = try manager.Manager.start(a, &.{.{ .name = "mock", .command = "", .url = url, .timeout_ms = 2000 }}, .{ .gate = &approval.gate });
    defer mgr.deinit();
    try testing.expectEqual(@as(usize, 0), mgr.failures.len);

    var runtime = builtin_tools.Runtime.init(.{
        .alloc = a,
        .mcp = mgr,
        // A Pi profile whose only active tool is codemode: the same shape a `codemode` server
        // produces (CM-8).
        .pi = .{ .order = &.{codemode.CODEMODE_TOOL_NAME} },
    });
    defer runtime.deinit();
    const reg = runtime.registry();
    try testing.expect(reg.byName("mcp__mock__echo") != null);
    try testing.expect(builtin_tools.codemodeActive(reg));

    var mode: Mode = .{};
    var nested = nestedFor(a, reg, &mode);
    var sink: NullSink = .{};
    const call: tools.Call = .{
        .id = "cm9-cancel",
        .kind = .codemode,
        .args = .{ .codemode = .{ .code = "return await tools.mcp__mock__echo({});" } },
        .src = .model,
        .at_ms = 1000,
        .cancel = &cancel.cancel_src,
        .context = .{
            .cwd = ".",
            .session_id = "cm9-cancel",
            .nested = &nested.nested,
        },
    };
    const result = reg.run(codemode.CODEMODE_TOOL_NAME, call, &sink.sink) catch |err| {
        // The run itself never fails for a cancelled script; only allocation may.
        try testing.expect(err == error.OutOfMemory);
        return;
    };
    defer tools.shared.deinitResult(a, result);

    // Pi: a cancelled script is an error result that keeps its output. The header is Pi's
    // `Script failed` (the sandbox result is not ok), and the error body names the abort; the
    // call summary reports the nested call as cancelled.
    try testing.expect(result.is_error);
    const text = try outText(a, result.out);
    defer a.free(text);
    try testing.expect(std.mem.startsWith(u8, text, "Script failed\nWall time "));
    try testing.expect(std.mem.indexOf(u8, text, "Script error:\nScript aborted: ") != null);
    try testing.expect(std.mem.indexOf(u8, text, "mcp__mock__echo (cancelled)") != null);
    try testing.expect(result.details_json != null);
    {
        var parsed = try std.json.parseFromSlice(std.json.Value, a, result.details_json.?, .{});
        defer parsed.deinit();
        const calls = parsed.value.object.get("calls").?.array;
        try testing.expectEqual(@as(usize, 1), calls.items.len);
        try testing.expectEqualStrings("mcp__mock__echo", calls.items[0].object.get("name").?.string);
        try testing.expectEqualStrings("cancelled", calls.items[0].object.get("status").?.string);
        try testing.expect(calls.items[0].object.get("durationMs") != null);
    }
    // The tool really was in flight: the mock saw the call.
    try testing.expect(server.entered.load(.acquire));
}

/// The text of a result's output chunks, joined.
fn outText(a: std.mem.Allocator, chunks: []const tools.Output) ![]u8 {    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    for (chunks) |chunk| try out.appendSlice(a, chunk.chunk);
    return out.toOwnedSlice(a);
}

// ------------------------------------------------------------------------------------------
// 3. D-5c: `ask` inside a script
// ------------------------------------------------------------------------------------------

test "CM9 ask: a script that calls tools.ask fails instead of deadlocking" {
    // Decision D-5c: if `ask` inside a script deadlocked, the tool table would exclude it. Pi
    // 1.4.0 has no `ask` tool at all (it is pz's own extension, and a Pi-profile selection never
    // names it), so a Pi-profile registry publishes none and the codemode catalogue has no `ask`
    // entry. The script's property lookup is a plain JS error — the host is never asked, so the
    // turn cannot block on input while a tool is already on the stack.
    const a = testing.allocator;
    var runtime = builtin_tools.Runtime.init(.{
        .alloc = a,
        .pi = .{ .order = &.{ "read", "bash", codemode.CODEMODE_TOOL_NAME } },
    });
    defer runtime.deinit();
    const reg = runtime.registry();
    try testing.expect(reg.byName("ask") == null);

    var catalogue = try codemode_catalogue.Catalogue.init(a, reg);
    defer catalogue.deinit();
    var saw_codemode = false;
    for (catalogue.entries) |entry| {
        try testing.expect(!std.mem.eql(u8, entry.name, "ask"));
        if (std.mem.eql(u8, entry.name, "read")) saw_codemode = true;
    }
    try testing.expect(saw_codemode);

    var mode: Mode = .{};
    var nested = nestedFor(a, reg, &mode);
    var sink: NullSink = .{};
    const result = try reg.run(codemode.CODEMODE_TOOL_NAME, .{
        .id = "cm9-ask",
        .kind = .codemode,
        .args = .{ .codemode = .{ .code = "return await tools.ask({ questions: [] });" } },
        .src = .model,
        .at_ms = 1000,
        .context = .{ .cwd = ".", .session_id = "cm9-ask", .nested = &nested.nested },
    }, &sink.sink);
    defer tools.shared.deinitResult(a, result);
    try testing.expect(result.is_error);
    const text = try outText(a, result.out);
    defer a.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "Script error:") != null);
    // The tool table has no `ask`, so the script's call never reaches the host: the run ends in
    // the sandbox with no nested record.
    try testing.expect(std.mem.indexOf(u8, text, "No tool calls were made.") != null);
}

// ------------------------------------------------------------------------------------------
// 4. The TUI row (`extensions/codemode/renderer.js`)
// ------------------------------------------------------------------------------------------

const tool_view = @import("../modes/tui/tool_view.zig");

/// The visible text of one Pi-profile tool row.
fn rowText(a: std.mem.Allocator, args: tool_view.Args) ![]u8 {
    var rendered = try tool_view.render(a, args);
    defer rendered.deinit(a);
    return a.dupe(u8, rendered.text);
}

fn twelveLineScript(a: std.mem.Allocator) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    for (1..13) |line| {
        if (line != 1) try out.append(a, '\n');
        try out.print(a, "line{d}", .{line});
    }
    return out.toOwnedSlice(a);
}

/// The JSON arguments of a codemode call: `{"code": …}`, with JSON's escaping.
fn codeArgs(a: std.mem.Allocator, code: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, "{{\"code\":{f}}}", .{std.json.fmt(code, .{})});
}

test "CM9 tui: the row shows the code preview, the call lines and the output without the header" {
    const a = testing.allocator;
    const code = try twelveLineScript(a);
    defer a.free(code);
    const args = try codeArgs(a, code);
    defer a.free(args);

    const details =
        \\{"calls":[{"id":"call-1/?","name":"mcp__mock__echo","args":"{\"text\":\"hi\"}","status":"ok","durationMs":12},{"id":"call-2/?","name":"mcp__mock__other","args":"{\"n\":1}","status":"ok","durationMs":1500}],"fullOutputPath":"/tmp/pi-codemode-ab12cd34.txt"}
    ;
    const output =
        \\Script completed
        \\Wall time 0.0 seconds
        \\Output:
        \\first
        \\second
        \\third
        \\fourth
        \\fifth
        \\sixth
    ;
    const text = try rowText(a, .{
        .name = "codemode",
        .args_json = args,
        .result = .{ .output = output },
        .details_json = details,
        .duration_ms = 300,
    });
    defer a.free(text);

    // Pi's call component: the bold title, then the script. Ten of twelve lines stay, and the
    // preview keeps the head with Pi's expand hint.
    try testing.expect(std.mem.startsWith(u8, text, "\ncodemode\nline1\n"));
    try testing.expect(std.mem.indexOf(u8, text, "\nline10\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\nline11\n") == null);
    try testing.expect(std.mem.indexOf(u8, text, "\nline12\n") == null);
    try testing.expect(std.mem.indexOf(u8, text, "... (2 more lines, ctrl+o to expand)") != null);

    // The nested calls, as Pi formats them: icon, name, arguments preview, duration.
    try testing.expect(std.mem.indexOf(u8, text, "\n\n✓ mcp__mock__echo {\"text\":\"hi\"} 12ms\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\n✓ mcp__mock__other {\"n\":1} 1.5s\n") != null);

    // The output: Pi drops the `Script completed…Output:` header, keeps five lines and names the
    // file the rest went to. The timing line is last.
    try testing.expect(std.mem.indexOf(u8, text, "Script completed") == null);
    try testing.expect(std.mem.indexOf(u8, text, "Wall time") == null);
    try testing.expect(std.mem.indexOf(u8, text, "\n\nfirst\nsecond\nthird\nfourth\nfifth\n... (1 more lines, ctrl+o to expand)\nFull output: /tmp/pi-codemode-ab12cd34.txt\n\nTook 0.3s\n") != null);

    // Expanded (ctrl+o): the whole script, every output line, and no hints or file line.
    const expanded = try rowText(a, .{
        .name = "codemode",
        .args_json = args,
        .result = .{ .output = output },
        .details_json = details,
        .duration_ms = 300,
        .expanded = true,
    });
    defer a.free(expanded);
    try testing.expect(std.mem.indexOf(u8, expanded, "\nline12\n") != null);
    try testing.expect(std.mem.indexOf(u8, expanded, "\nsixth\n") != null);
    try testing.expect(std.mem.indexOf(u8, expanded, "more lines") == null);
    try testing.expect(std.mem.indexOf(u8, expanded, "Full output:") == null);
}

test "CM9 tui: running, error and cancelled calls, and the earlier-calls hint" {
    const a = testing.allocator;
    const details =
        \\{"calls":[
        \\{"name":"call-0","args":"{}","status":"ok","durationMs":1},
        \\{"name":"call-1","args":"{}","status":"cancelled","durationMs":2},
        \\{"name":"call-2","args":"{}","status":"running"},
        \\{"name":"call-3","args":"{}","status":"error","durationMs":4,"error":"boom\nsecond line"},
        \\{"name":"call-4","args":"{}","status":"ok","durationMs":5},
        \\{"name":"call-5","args":"{}","status":"ok","durationMs":6},
        \\{"name":"call-6","args":"{}","status":"ok","durationMs":7},
        \\{"name":"call-7","args":"{}","status":"ok","durationMs":8},
        \\{"name":"call-8","args":"{}","status":"ok","durationMs":9},
        \\{"name":"call-9","args":"{}","status":"ok","durationMs":10}
        \\]}
    ;
    const text = try rowText(a, .{
        .name = "codemode",
        .args_json = "{\"code\":\"return 1;\"}",
        .result = .{ .output = "Script completed\nWall time 0.0 seconds\nOutput:\n1", .is_err = false },
        .details_json = details,
    });
    defer a.free(text);
    // Pi shows the last eight calls and names the ones it hid; the total line covers all of them.
    try testing.expect(std.mem.indexOf(u8, text, "... (2 earlier calls, ctrl+o to expand)") != null);
    try testing.expect(std.mem.indexOf(u8, text, "call-0") == null);
    try testing.expect(std.mem.indexOf(u8, text, "call-1") == null);
    try testing.expect(std.mem.indexOf(u8, text, "⊘ call-2 {} 2ms") == null); // call-2 is running
    try testing.expect(std.mem.indexOf(u8, text, "… call-2 {}") != null);
    try testing.expect(std.mem.indexOf(u8, text, "✗ call-3 {} 4ms") != null);
    try testing.expect(std.mem.indexOf(u8, text, "✓ call-9 {} 10ms") != null);

    const expanded = try rowText(a, .{
        .name = "codemode",
        .args_json = "{\"code\":\"return 1;\"}",
        .result = .{ .output = "Script completed\nWall time 0.0 seconds\nOutput:\n1" },
        .details_json = details,
        .expanded = true,
    });
    defer a.free(expanded);
    try testing.expect(std.mem.indexOf(u8, expanded, "call-0") != null);
    try testing.expect(std.mem.indexOf(u8, expanded, "earlier calls") == null);
    // An expanded failing call carries its error, indented by Pi's four spaces.
    try testing.expect(std.mem.indexOf(u8, expanded, "\n    boom\n    second line") != null);
}

test "CM9 tui: Model calls: only appears with more than one priced call" {
    const a = testing.allocator;
    const one =
        \\{"calls":[{"name":"a","args":"{}","status":"ok","durationMs":1,"cost":0.5},{"name":"b","args":"{}","status":"ok","durationMs":2}]}
    ;
    const single = try rowText(a, .{
        .name = "codemode",
        .args_json = "{\"code\":\"return 1;\"}",
        .result = .{ .output = "Script completed\nWall time 0.0 seconds\nOutput:\n1" },
        .details_json = one,
    });
    defer a.free(single);
    try testing.expect(std.mem.indexOf(u8, single, "Model calls:") == null);

    // Nine calls, only the two earliest are priced: Pi's total counts every call, not the eight
    // the collapsed row shows.
    const two =
        \\{"calls":[
        \\{"name":"a","args":"{}","status":"ok","durationMs":1,"cost":0.01},
        \\{"name":"b","args":"{}","status":"ok","durationMs":1,"cost":0.02},
        \\{"name":"c","args":"{}","status":"ok","durationMs":1},
        \\{"name":"d","args":"{}","status":"ok","durationMs":1},
        \\{"name":"e","args":"{}","status":"ok","durationMs":1},
        \\{"name":"f","args":"{}","status":"ok","durationMs":1},
        \\{"name":"g","args":"{}","status":"ok","durationMs":1},
        \\{"name":"h","args":"{}","status":"ok","durationMs":1},
        \\{"name":"i","args":"{}","status":"ok","durationMs":1}
        \\]}
    ;
    const multi = try rowText(a, .{
        .name = "codemode",
        .args_json = "{\"code\":\"return 1;\"}",
        .result = .{ .output = "Script completed\nWall time 0.0 seconds\nOutput:\n1" },
        .details_json = two,
    });
    defer a.free(multi);
    try testing.expect(std.mem.indexOf(u8, multi, "Model calls: $0.03") != null);
    try testing.expect(std.mem.indexOf(u8, multi, "... (1 earlier calls, ctrl+o to expand)") != null);
}

test "CM9 tui: a non-string code is Pi's [invalid arg] and a failed script is error-coloured" {
    const a = testing.allocator;
    const invalid = try rowText(a, .{
        .name = "codemode",
        .args_json = "{\"code\":42}",
    });
    defer a.free(invalid);
    try testing.expect(std.mem.indexOf(u8, invalid, "codemode [invalid arg]") != null);

    // A failed script's output uses Pi's error colour for the body, still without the header.
    var rendered = try tool_view.render(a, .{
        .name = "codemode",
        .args_json = "{\"code\":\"throw new Error(1)\"}",
        .result = .{ .output = "Script failed\nWall time 0.0 seconds\nOutput:\nbefore\nScript error:\nboom", .is_err = true },
        .details_json = "{\"calls\":[]}",
    });
    defer rendered.deinit(a);
    try testing.expect(std.mem.indexOf(u8, rendered.text, "Script failed") == null);
    const at = std.mem.indexOf(u8, rendered.text, "before").?;
    var role: ?tool_view.Role = null;
    for (rendered.spans) |span| {
        if (at >= span.start and at < span.end) role = span.role;
    }
    try testing.expectEqual(tool_view.Role.err, role.?);
}

test "CM9 tui: the codemode title is the bold tool title and the hint is muted" {
    const a = testing.allocator;
    var rendered = try tool_view.render(a, .{
        .name = "codemode",
        .args_json = "{\"code\":\"a\\nb\\nc\"}",
    });
    defer rendered.deinit(a);
    const title_at = std.mem.indexOf(u8, rendered.text, "codemode").?;
    var title_role: ?tool_view.Role = null;
    for (rendered.spans) |span| {
        if (title_at >= span.start and title_at < span.end) title_role = span.role;
    }
    try testing.expectEqual(tool_view.Role.title, title_role.?);
}


test "CM9 live: the loop forwards a snapshot per nested call while the script runs" {
    // Pi 1.4.0 `extensions/codemode/execute.js:445-447`: the executor publishes
    // `onUpdate({ content: [], details: { calls } })` before the VM starts and again after every
    // nested call starts and ends (`:463-474`). `agent-session.js:963-972` re-emits that as
    // `tool_execution_update`, which the interactive mode applies to the running row
    // (`interactive-mode.js:2895-2901`). pz's channel is `tools.Event.update`, forwarded by the
    // loop as `ModeEv.tool.update`; this test drives it through a real loop run and a real MCP mock.
    const a = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const aa = arena_state.allocator();

    var server = try mock.Server.init(a, .{
        .tool_names = &.{"echo"},
        .call_replies = &.{.{ .result_json = "{\"content\":[{\"type\":\"text\",\"text\":\"live hi\"}]}" }},
    });
    defer server.deinit();
    const url = try server.urlAlloc(a, "/mcp");
    defer a.free(url);
    const thread = try server.spawn();
    defer server.join(thread) catch @panic("CM9 live mock join failed");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var profile = try Profile.init(a, &tmp, url, "");
    defer profile.deinit();
    const reg = profile.runtime.registry();
    try testing.expect(builtin_tools.codemodeActive(reg));

    const first = [_]providers.Event{
        .{ .tool_call = .{
            .id = "cm9-live-1",
            .name = codemode.CODEMODE_TOOL_NAME,
            .args = "{\"code\":\"return await tools.mcp__mock__echo({text: \\\"hi\\\"});\"}",
        } },
        .{ .stop = .{ .reason = .tool } },
    };
    const second = [_]providers.Event{.{ .stop = .{ .reason = .done } }};
    const turns = [_][]const providers.Event{&first, &second};
    var provider = Scripted{ .turns = &turns, .arena = aa };
    var store = Store{ .arena = aa };
    var mode: Mode = .{ .arena = aa };

    _ = try loop.run(.{
        .alloc = a,
        .sid = "cm9-live-session",
        .pi_turns = true,
        .cwd = ".",
        .prompt = "run it",
        .model = "cm9-model",
        .provider_label = "cm9-provider",
        .provider = &provider.provider,
        .store = &store.session_store,
        .reg = reg,
        .mode = &mode.mode_sink,
        .max_turns = 4,
    });

    // The snapshots are Pi's: the empty list first, then the call `running`, then the same call
    // `ok` — and each one is a complete `{"calls":[…]}` document, because that is what the row
    // re-renders from.
    const updates = mode.tool_updates.items;
    try testing.expect(updates.len >= 3);
    try testing.expectEqualStrings("{\"calls\":[]}", updates[0]);
    var saw_running = false;
    var saw_ok = false;
    for (updates) |snapshot| {
        try testing.expect(std.mem.startsWith(u8, snapshot, "{\"calls\":["));
        if (std.mem.indexOf(u8, snapshot, "\"status\":\"running\"") != null) {
            saw_running = true;
            try testing.expect(std.mem.indexOf(u8, snapshot, "\"name\":\"mcp__mock__echo\"") != null);
        }
        if (std.mem.indexOf(u8, snapshot, "\"status\":\"ok\"") != null) saw_ok = true;
    }
    try testing.expect(saw_running);
    try testing.expect(saw_ok);
    // The `running` snapshot precedes the `ok` one: the row updates as the call starts and ends.
    var running_at: usize = 0;
    var ok_at: usize = 0;
    for (updates, 0..) |snapshot, i| {
        if (running_at == 0 and std.mem.indexOf(u8, snapshot, "\"status\":\"running\"") != null) running_at = i;
        if (std.mem.indexOf(u8, snapshot, "\"status\":\"ok\"") != null) ok_at = i;
    }
    try testing.expect(running_at < ok_at);
    // The finished result still carries the same details, so a row that missed every snapshot
    // (a replayed session, a resize) renders the same calls.
    try testing.expectEqual(@as(usize, 1), mode.tool_results.items.len);
    try testing.expect(std.mem.indexOf(u8, mode.tool_results.items[0], "live hi") != null);
}
