//! End-to-end tests for the MCP surface.
//!
//! These tests start real MCP server processes. Two targets are used:
//!
//! - The repository's own `mcp-mock-server` fixture, built by `zig build`.
//!   It is always present, so the deterministic tests run everywhere.
//! - A real `bmcp` server binary, when one is on this machine. The path
//!   comes from `PZ_TEST_BMCP_BIN`, or from the default location of the
//!   user's bmcp checkout. When neither exists the live test is skipped
//!   rather than failed, so the suite stays green on a machine that has no
//!   bmcp build.
//!
//! What is proven here:
//! - a server is started, initializes, and publishes its tools;
//! - one of its tools can be called;
//! - an unapproved tool never reaches the server;
//! - the tools reach the model's tool list under a namespaced name;
//! - the child process is gone once the manager is closed.

const std = @import("std");
const hubnames = @import("../names.zig");
const builtin = @import("builtin");
const testing = std.testing;
const iog = @import("iog");
const build_options = @import("build_options");

const config = @import("config.zig");
const manager = @import("manager.zig");
const pins = @import("pins.zig");
const trust = @import("trust.zig");
const mcp_tool = @import("../tools/mcp_tool.zig");
const tools = @import("../tools.zig");
const builtin_tools = @import("../tools/builtin.zig");
const loop = @import("../loop.zig");
const noop = @import("../testutil/noop_sink.zig");

// ── Test doubles ────────────────────────────────────────────────────────

const AllowGate = struct {
    gate: manager.Gate = .{ .vt = &Bind.vt },
    calls: usize = 0,

    const Bind = manager.Gate.Bind(AllowGate, decide);

    fn decide(self: *AllowGate, _: []const u8, _: []const u8) anyerror!manager.Decision {
        self.calls += 1;
        return .allow_once;
    }
};

const DenyGate = struct {
    gate: manager.Gate = .{ .vt = &Bind.vt },
    calls: usize = 0,

    const Bind = manager.Gate.Bind(DenyGate, decide);

    fn decide(self: *DenyGate, _: []const u8, _: []const u8) anyerror!manager.Decision {
        self.calls += 1;
        return .deny;
    }
};

/// Approves and remembers: the approval is written to the trust store.
const PersistGate = struct {
    gate: manager.Gate = .{ .vt = &Bind.vt },
    calls: usize = 0,

    const Bind = manager.Gate.Bind(PersistGate, decide);

    fn decide(self: *PersistGate, _: []const u8, _: []const u8) anyerror!manager.Decision {
        self.calls += 1;
        return .allow_always;
    }
};

// ── Helpers ─────────────────────────────────────────────────────────────

fn mockServerConfig() config.ServerConfig {
    return .{
        .name = "mock",
        .command = build_options.mcp_mock_server_path,
        .args = &.{},
        .env_names = &.{"PZ_MCP_TOKEN"},
        .timeout_ms = 10_000,
    };
}

test "UXJ-quit reaps the stdio server during its initialize request" {
    const a = std.heap.smp_allocator;
    var cfg = mockServerConfig();
    cfg.args = &.{ "--slow", "3000" };
    cfg.timeout_ms = 2000;
    const mgr = try manager.Manager.startBackground(a, &.{cfg}, .{});
    var closed = false;
    defer if (!closed) mgr.deinit();

    // Wait until the connector has actually written initialize and registered
    // its waiter. A quit before the connector starts does not exercise this.
    const io = iog.get();
    const start = std.Io.Clock.now(.awake, io);
    const srv = &mgr.servers[0];
    const child = while (start.durationTo(std.Io.Clock.now(.awake, io)).toMilliseconds() < 5000) {
        if (srv.state.load(.acquire) == @intFromEnum(manager.State.connecting)) {
            const conn = srv.conn.?.stdio;
            conn.mu.lockUncancelable(io);
            defer conn.mu.unlock(io);
            if (conn.pending.count() != 0) break conn.child.?.id.?;
        }
        try iog.sleepNs(5 * std.time.ns_per_ms);
    } else return error.InitializeNeverStarted;
    const pid = if (builtin.os.tag == .windows) GetProcessId(child) else child;
    const quit = std.Io.Clock.now(.awake, io);
    mgr.deinit();
    closed = true;
    if (builtin.os.tag == .windows) {
        try testing.expect(!processAlive(pid));
    } else {
        try testing.expectError(error.ProcessNotFound, std.posix.kill(pid, @enumFromInt(0)));
    }
    try testing.expect(quit.durationTo(std.Io.Clock.now(.awake, io)).toMilliseconds() < 1000);
}

test "UXJ-quit interrupts a loopback server during tools list" {
    const fixture = @import("../../test/mcp_deadline_mock.zig");
    var server = try fixture.Server.init();
    defer server.deinit();
    server.method = "tools/list";
    server.delay_ms = 3000;
    var future = try server.start();
    defer server.join(&future) catch @panic("mock server join failed");
    const url = try server.url(testing.allocator);
    defer testing.allocator.free(url);
    const mgr = try manager.Manager.startBackground(std.heap.smp_allocator, &.{.{
        .name = "delayed", .command = "", .url = url, .timeout_ms = 2000,
    }}, .{});
    var closed = false;
    defer if (!closed) mgr.deinit();
    const io = iog.get();
    const start = std.Io.Clock.now(.awake, io);
    while (!server.entered.load(.acquire)) {
        if (start.durationTo(std.Io.Clock.now(.awake, io)).toMilliseconds() >= 5000)
            return error.ListNeverStarted;
        try iog.sleepNs(5 * std.time.ns_per_ms);
    }
    const quit = std.Io.Clock.now(.awake, io);
    mgr.deinit();
    closed = true;
    try testing.expect(quit.durationTo(std.Io.Clock.now(.awake, io)).toMilliseconds() < 1000);
}

/// Path of a real MCP server binary, or null when there is none.
fn liveServerPath(alloc: std.mem.Allocator) !?[]u8 {
    var env = try iog.environMap(alloc);
    defer env.deinit();
    if (env.get("PZ_TEST_BMCP_BIN")) |p| {
        if (p.len == 0) return null;
        return try alloc.dupe(u8, p);
    }
    const home = env.get("USERPROFILE") orelse env.get("HOME") orelse return null;
    return try std.fs.path.join(alloc, &.{
        home, "Development", "jolionlands", "bmcp", "zig-out", "bin", "bmcp-datetime.exe",
    });
}

fn fileExists(path: []const u8) bool {
    iog.accessAbsolute(path, .{}) catch return false;
    return true;
}

/// The value of one environment variable, or null when it is not set. The
/// caller frees it. Used by the live tests, which are skipped when the
/// environment does not name what they need.
fn liveEnv(alloc: std.mem.Allocator, name: []const u8) !?[]u8 {
    var env = try iog.environMap(alloc);
    defer env.deinit();
    const value = env.get(name) orelse return null;
    if (value.len == 0) return null;
    return try alloc.dupe(u8, value);
}

// ── Tests ────────────────────────────────────────────────────────────────

test "managed shared MCP leases release only the closing manager's session" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const alloc = testing.allocator;
    const exe = (try liveEnv(alloc, "PZ_TEST_SHARED_BMCP_BIN")) orelse return error.SkipZigTest;
    defer alloc.free(exe);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const profile = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(profile);
    const servers = [_]config.ServerConfig{.{ .name = "shared", .command = exe, .shared_executable = exe }};
    const opts: manager.StartOptions = .{ .agent_dir = profile };
    var first: ?*manager.Manager = try manager.Manager.start(alloc, &servers, opts);
    defer if (first) |m| m.deinit();
    const second = try manager.Manager.start(alloc, &servers, opts);
    defer second.deinit();
    if (first.?.failures.len != 0) return first.?.failures[0].err;
    if (second.failures.len != 0) return second.failures[0].err;
    const first_server = first.?.findServer("shared").?;
    const one = first_server.conn.?.http;
    const two = second.findServer("shared").?.conn.?.http;
    try testing.expectEqualStrings(exe, config.identityString(first_server.cfg));
    try testing.expectEqualStrings(one.url, two.url);
    try testing.expect(!std.mem.eql(u8, one.session_id.?, two.session_id.?));
    const previous = try alloc.dupe(u8, one.session_id.?);
    defer alloc.free(previous);
    first.?.deinit();
    first = null;
    const listed = try two.listTools(alloc);
    switch (listed) {
        .tools => |list| {
            defer @import("client.zig").freeTools(alloc, list);
            try testing.expect(list.len != 0);
        },
        else => return error.ExpectedTools,
    }
    // The original session must be gone even though the other lease holds the host.
    const closed = try two.http.fetch(.{
        .location = .{ .url = two.url },
        .method = .POST,
        .payload = "{\"jsonrpc\":\"2.0\",\"method\":\"tools/list\",\"id\":1}",
        .extra_headers = &.{
            .{ .name = "Content-Type", .value = "application/json" },
            .{ .name = "Accept", .value = "application/json, text/event-stream" },
            .{ .name = "Authorization", .value = two.auth.? },
            .{ .name = "Mcp-Session-Id", .value = previous },
            .{ .name = "MCP-Protocol-Version", .value = two.protocol.? },
        },
        .redirect_behavior = .not_allowed,
        .keep_alive = false,
    });
    try testing.expectEqual(.not_found, closed.status);
}

test "mcp manager starts a server, lists its tools and calls one" {
    const alloc = testing.allocator;
    var allow = AllowGate{};
    const mgr = try manager.Manager.start(alloc, &.{mockServerConfig()}, .{ .gate = &allow.gate });
    defer mgr.deinit();

    try testing.expectEqual(@as(usize, 0), mgr.failures.len);
    try testing.expectEqual(@as(usize, 1), mgr.servers.len);
    const srv = &mgr.servers[0];
    try testing.expectEqualStrings("mock", srv.name);
    // The mock publishes its tools across two pages.
    try testing.expectEqual(@as(usize, 6), srv.tools.len);
    try testing.expect(mgr.findTool(srv, "echo") != null);

    const outcome = try mgr.callTool(alloc, "mock", "echo", "{\"text\":\"hello mcp\"}", .{});
    defer outcome.deinit(alloc);
    switch (outcome) {
        .ran => |res| {
            try testing.expect(!res.is_error);
            try testing.expectEqualStrings("hello mcp", res.text);
        },
        .refused => return error.TestUnexpectedResult,
    }
}

test "an unapproved MCP tool does not run" {
    const alloc = testing.allocator;
    var deny = DenyGate{};
    const mgr = try manager.Manager.start(alloc, &.{mockServerConfig()}, .{ .gate = &deny.gate });
    defer mgr.deinit();

    const srv = &mgr.servers[0];
    const before = srv.conn.?.requestsSent();

    const outcome = try mgr.callTool(alloc, "mock", "echo", "{\"text\":\"must not run\"}", .{});
    defer outcome.deinit(alloc);
    switch (outcome) {
        .refused => |why| try testing.expectEqual(manager.Refusal.not_approved, why),
        .ran => return error.TestUnexpectedResult,
    }

    // The gate was asked once and the server was never asked anything.
    try testing.expectEqual(@as(usize, 1), deny.calls);
    try testing.expectEqual(before, srv.conn.?.requestsSent());
}

test "a manager without a gate refuses every tool" {
    const alloc = testing.allocator;
    const mgr = try manager.Manager.start(alloc, &.{mockServerConfig()}, .{});
    defer mgr.deinit();

    const srv = &mgr.servers[0];
    const before = srv.conn.?.requestsSent();
    const outcome = try mgr.callTool(alloc, "mock", "echo", "{\"text\":\"nope\"}", .{});
    defer outcome.deinit(alloc);
    switch (outcome) {
        .refused => |why| try testing.expectEqual(manager.Refusal.not_approved, why),
        .ran => return error.TestUnexpectedResult,
    }
    try testing.expectEqual(before, srv.conn.?.requestsSent());
}

test "a call for an unknown server or tool is refused" {
    const alloc = testing.allocator;
    var allow = AllowGate{};
    const mgr = try manager.Manager.start(alloc, &.{mockServerConfig()}, .{ .gate = &allow.gate });
    defer mgr.deinit();

    const srv = &mgr.servers[0];
    const before = srv.conn.?.requestsSent();

    const no_server = try mgr.callTool(alloc, "nope", "echo", "{}", .{});
    defer no_server.deinit(alloc);
    switch (no_server) {
        .refused => |why| try testing.expectEqual(manager.Refusal.unknown_server, why),
        .ran => return error.TestUnexpectedResult,
    }
    const no_tool = try mgr.callTool(alloc, "mock", "nope", "{}", .{});
    defer no_tool.deinit(alloc);
    switch (no_tool) {
        .refused => |why| try testing.expectEqual(manager.Refusal.unknown_tool, why),
        .ran => return error.TestUnexpectedResult,
    }
    try testing.expectEqual(before, srv.conn.?.requestsSent());
}

test "the tool name is part of the trust key" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    const trust_path = try std.fs.path.join(alloc, &.{ dir, "mcp-trust.json" });
    defer alloc.free(trust_path);

    // The first manager approves one tool of the server and nothing else.
    {
        var allow = PersistGate{};
        const mgr = try manager.Manager.start(alloc, &.{mockServerConfig()}, .{
            .gate = &allow.gate,
            .trust_path = trust_path,
        });
        defer mgr.deinit();
        const outcome = try mgr.callTool(alloc, "mock", "echo", "{\"text\":\"first\"}", .{});
        defer outcome.deinit(alloc);
        switch (outcome) {
            .ran => {},
            .refused => return error.TestUnexpectedResult,
        }
    }

    // The second manager has no gate: only the tool that was approved runs.
    {
        const mgr = try manager.Manager.start(alloc, &.{mockServerConfig()}, .{
            .trust_path = trust_path,
        });
        defer mgr.deinit();

        const approved = try mgr.callTool(alloc, "mock", "echo", "{\"text\":\"second\"}", .{});
        defer approved.deinit(alloc);
        switch (approved) {
            .ran => |res| {
                    try testing.expectEqualStrings("second", res.text);
            },
            .refused => return error.TestUnexpectedResult,
        }

        // The other tool of the same server was never approved, so it is
        // refused: the key is the tool, not the server.
        const other = try mgr.callTool(alloc, "mock", "env", "{}", .{});
        defer other.deinit(alloc);
        switch (other) {
            .refused => |why| try testing.expectEqual(manager.Refusal.not_approved, why),
            .ran => return error.TestUnexpectedResult,
        }
    }
}

test "a project-scoped server always asks" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    const trust_path = try std.fs.path.join(alloc, &.{ dir, "mcp-trust.json" });
    defer alloc.free(trust_path);

    var cfg = mockServerConfig();
    cfg.project_scoped = true;

    // The approval is in the store, put there by hand: a project-scoped
    // server must not be able to lean on it.
    {
        var store = trust.Store.load(alloc, trust_path);
        defer store.deinit();
        store.approve(config.trustRecord(cfg), "echo") catch return error.TestUnexpectedResult;
        store.save() catch return error.TestUnexpectedResult;
    }

    // The manager finds the approval in the store, and asks anyway.
    {
        var allow = AllowGate{};
        const mgr = try manager.Manager.start(alloc, &.{cfg}, .{
            .gate = &allow.gate,
            .trust_path = trust_path,
        });
        defer mgr.deinit();
        const outcome = try mgr.callTool(alloc, "mock", "echo", "{\"text\":\"second\"}", .{});
        defer outcome.deinit(alloc);
        switch (outcome) {
            .ran => |res| {
                    try testing.expectEqualStrings("second", res.text);
            },
            .refused => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(@as(usize, 1), allow.calls);
    }

    // The same server without the project scope does not ask: the store
    // answers for it. This is what makes the check above meaningful.
    {
        var allow = AllowGate{};
        const mgr = try manager.Manager.start(alloc, &.{mockServerConfig()}, .{
            .gate = &allow.gate,
            .trust_path = trust_path,
        });
        defer mgr.deinit();
        const outcome = try mgr.callTool(alloc, "mock", "echo", "{\"text\":\"third\"}", .{});
        defer outcome.deinit(alloc);
        switch (outcome) {
            .ran => {},
            .refused => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(@as(usize, 0), allow.calls);
    }
}

test "an approved tool is remembered across a manager restart" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    const trust_path = try std.fs.path.join(alloc, &.{ dir, "mcp-trust.json" });
    defer alloc.free(trust_path);

    // First manager: the gate allows, the approval is persisted.
    {
        var allow = PersistGate{};
        const mgr = try manager.Manager.start(alloc, &.{mockServerConfig()}, .{
            .gate = &allow.gate,
            .trust_path = trust_path,
        });
        defer mgr.deinit();
        const outcome = try mgr.callTool(alloc, "mock", "echo", "{\"text\":\"first\"}", .{});
        defer outcome.deinit(alloc);
        switch (outcome) {
            .ran => {},
            .refused => return error.TestUnexpectedResult,
        }
    }

    // Second manager: no gate at all, the persisted approval carries it.
    {
        const mgr = try manager.Manager.start(alloc, &.{mockServerConfig()}, .{
            .trust_path = trust_path,
        });
        defer mgr.deinit();
        const outcome = try mgr.callTool(alloc, "mock", "echo", "{\"text\":\"second\"}", .{});
        defer outcome.deinit(alloc);
        switch (outcome) {
            .ran => |res| {
                    try testing.expectEqualStrings("second", res.text);
            },
            .refused => return error.TestUnexpectedResult,
        }
    }
}

test "MCP tools reach the model tool list under a namespaced name" {
    const alloc = testing.allocator;
    var allow = AllowGate{};
    const mgr = try manager.Manager.start(alloc, &.{mockServerConfig()}, .{ .gate = &allow.gate });
    defer mgr.deinit();

    var rt = builtin_tools.Runtime.init(.{
        .alloc = alloc,
        .mcp = mgr,
    });
    defer rt.deinit();

    const reg = rt.registry();
    const entry = reg.byName("mcp__mock__echo") orelse return error.TestUnexpectedResult;
    try testing.expectEqual(tools.Kind.mcp, entry.kind);
    // The model-facing text is the server's own description, with the
    // server the tool comes from.
    try testing.expect(std.mem.indexOf(u8, entry.spec.desc, "Echo arguments.text") != null);
    try testing.expect(std.mem.indexOf(u8, entry.spec.desc, "mock/echo") != null);
    // The server's own schema is what the model is shown.
    try testing.expect(entry.spec.schema_json != null);
    try testing.expect(std.mem.indexOf(u8, entry.spec.schema_json.?, "object") != null);

    // The model's tool list is built from the registry.
    const req_tools = try loop.buildReqTools(alloc, reg);
    defer {
        for (req_tools) |t| alloc.free(t.schema);
        alloc.free(req_tools);
    }
    var found = false;
    for (req_tools) |t| {
        if (!std.mem.eql(u8, t.name, "mcp__mock__echo")) continue;
        found = true;
        try testing.expectEqualStrings("mcp__mock__echo", t.name);
    }
    try testing.expect(found);
}

test "the MCP child process is gone once the manager is closed" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const alloc = testing.allocator;
    var allow = AllowGate{};
    const mgr = try manager.Manager.start(alloc, &.{mockServerConfig()}, .{ .gate = &allow.gate });
    const pid = GetProcessId(mgr.servers[0].conn.?.stdio.child.?.id.?);
    try testing.expect(pid != 0);
    try testing.expect(processAlive(pid));
    mgr.deinit();
    try testing.expect(!processAlive(pid));
}

test "a server that fails to start is reported and registers no tool" {
    const alloc = testing.allocator;
    var allow = AllowGate{};
    // A command that does not exist cannot be started.
    const broken = config.ServerConfig{
        .name = "broken",
        .command = "pz-mcp-server-that-does-not-exist",
        .timeout_ms = 5_000,
    };
    const mgr = try manager.Manager.start(alloc, &.{broken}, .{ .gate = &allow.gate });
    defer mgr.deinit();

    // The failure is reported, with the name of the server that failed.
    try testing.expectEqual(@as(usize, 1), mgr.failures.len);
    try testing.expectEqualStrings("broken", mgr.failures[0].name);
    // There is no server, so there is no tool either.
    try testing.expectEqual(@as(usize, 0), mgr.servers.len);

    var rt = builtin_tools.Runtime.init(.{ .alloc = alloc, .mcp = mgr });
    defer rt.deinit();
    const reg = rt.registry();
    try testing.expect(reg.byName("mcp__broken__echo") == null);
    // Not one MCP tool made it into the registry.
    for (reg.entries) |entry| {
        try testing.expect(entry.kind != tools.Kind.mcp);
    }
    // The built-in tools are still there.
    try testing.expect(reg.byName("read") != null);
}

test "an HTTP server that refuses the connection is reported and registers no tool" {
    const alloc = testing.allocator;
    var allow = AllowGate{};

    // A port nothing listens on: the connection cannot be made.
    const dead = config.ServerConfig{
        .name = "dead",
        .command = "",
        .url = "http://127.0.0.1:1/mcp",
        .timeout_ms = 2_000,
    };
    const mgr = try manager.Manager.start(alloc, &.{dead}, .{ .gate = &allow.gate });
    defer mgr.deinit();

    try testing.expectEqual(@as(usize, 1), mgr.failures.len);
    try testing.expectEqualStrings("dead", mgr.failures[0].name);
    try testing.expectEqual(@as(usize, 0), mgr.servers.len);

    var rt = builtin_tools.Runtime.init(.{ .alloc = alloc, .mcp = mgr });
    defer rt.deinit();
    const reg = rt.registry();
    for (reg.entries) |entry| {
        try testing.expect(entry.kind != tools.Kind.mcp);
    }
}

test "a real MCP server is reachable: initialize, list tools, call one" {
    const alloc = testing.allocator;
    const bin = (try liveServerPath(alloc)) orelse return error.SkipZigTest;
    defer alloc.free(bin);
    if (!fileExists(bin)) {
        // No real server on this machine: skip rather than fail, so the
        // suite stays green where bmcp was never built.
        std.log.info("mcp live test skipped: {s} does not exist", .{bin});
        return error.SkipZigTest;
    }

    var allow = AllowGate{};
    const cfg = config.ServerConfig{
        .name = "datetime",
        .command = bin,
        .timeout_ms = 20_000,
    };
    const mgr = try manager.Manager.start(alloc, &.{cfg}, .{ .gate = &allow.gate });
    defer mgr.deinit();

    try testing.expectEqual(@as(usize, 0), mgr.failures.len);
    try testing.expectEqual(@as(usize, 1), mgr.servers.len);
    const srv = &mgr.servers[0];
    try testing.expect(srv.tools.len >= 1);
    std.log.info("mcp live test reached {s} with {d} tools", .{ srv.name, srv.tools.len });

    // The namespaced name is deterministic and reversible.
    const name = try mcp_tool.namespacedName(alloc, "datetime", "now_iso");
    defer alloc.free(name);
    try testing.expectEqualStrings("mcp__datetime__now_iso", name);
    const split = mcp_tool.splitName(name) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("datetime", split.server);
    try testing.expectEqualStrings("now_iso", split.tool);

    // Call one of the real server's tools.
    const outcome = try mgr.callTool(alloc, "datetime", "now_iso", "{}", .{});
    defer outcome.deinit(alloc);
    switch (outcome) {
        .ran => |res| {
            try testing.expect(res.text.len > 0);
        },
        .refused => return error.TestUnexpectedResult,
    }
}

test "mcp: a server's tool is published and can be called" {
    const alloc = testing.allocator;
    var allow = AllowGate{};
    const mgr = try manager.Manager.start(alloc, &.{mockServerConfig()}, .{ .gate = &allow.gate });
    defer mgr.deinit();

    var rt = builtin_tools.Runtime.init(.{ .alloc = alloc, .mcp = mgr });
    defer rt.deinit();
    const reg = rt.registry();
    // The tool is in the model's tool list.
    const entry = reg.byName("mcp__mock__echo") orelse return error.TestUnexpectedResult;
    try testing.expectEqual(tools.Kind.mcp, entry.kind);

    // And it runs.
    const outcome = try mgr.callTool(alloc, "mock", "echo", "{\"text\":\"published\"}", .{});
    defer outcome.deinit(alloc);
    switch (outcome) {
        .ran => |res| {
            try testing.expectEqualStrings("published", res.text);
        },
        .refused => return error.TestUnexpectedResult,
    }
}

test "mcp: a tool the definition excludes is not published, and a tool switched off is not published" {
    const alloc = testing.allocator;
    var allow = AllowGate{};
    var cfg = mockServerConfig();
    cfg.exclude_tools = &.{"env"};
    const mgr = try manager.Manager.start(alloc, &.{cfg}, .{ .gate = &allow.gate });
    defer mgr.deinit();

    // The excluded tool is not published.
    {
        var rt = builtin_tools.Runtime.init(.{ .alloc = alloc, .mcp = mgr });
        defer rt.deinit();
        const reg = rt.registry();
        try testing.expect(reg.byName("mcp__mock__echo") != null);
        try testing.expect(reg.byName("mcp__mock__env") == null);
    }

    // A tool that is switched off for the session is not published either,
    // and it cannot be called.
    try mgr.setToolEnabled("mock", "echo", false);
    {
        var rt = builtin_tools.Runtime.init(.{ .alloc = alloc, .mcp = mgr });
        defer rt.deinit();
        const reg = rt.registry();
        try testing.expect(reg.byName("mcp__mock__echo") == null);
    }
    const outcome = try mgr.callTool(alloc, "mock", "echo", "{}", .{});
    defer outcome.deinit(alloc);
    switch (outcome) {
        .refused => |why| try testing.expectEqual(manager.Refusal.tool_disabled, why),
        .ran => return error.TestUnexpectedResult,
    }

    // Switching it on again puts it back.
    try mgr.setToolEnabled("mock", "echo", true);
    {
        var rt = builtin_tools.Runtime.init(.{ .alloc = alloc, .mcp = mgr });
        defer rt.deinit();
        const reg = rt.registry();
        try testing.expect(reg.byName("mcp__mock__echo") != null);
    }
}

test "mcp: the model-facing snippet is synthesised from the server's description" {
    const alloc = testing.allocator;
    var allow = AllowGate{};
    const mgr = try manager.Manager.start(alloc, &.{mockServerConfig()}, .{ .gate = &allow.gate });
    defer mgr.deinit();

    var rt = builtin_tools.Runtime.init(.{ .alloc = alloc, .mcp = mgr });
    defer rt.deinit();
    const reg = rt.registry();
    const entry = reg.byName("mcp__mock__echo") orelse return error.TestUnexpectedResult;
    // The server's own description is in the snippet, and the snippet names
    // the server the tool comes from.
    try testing.expect(std.mem.indexOf(u8, entry.spec.desc, "Echo arguments.text") != null);
    try testing.expect(std.mem.indexOf(u8, entry.spec.desc, "mock/echo") != null);
}

test "mcp: a tool whose definition changed since it was pinned is withheld" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    const pin_path = try std.fs.path.join(alloc, &.{ dir, "mcp-pins.json" });
    defer alloc.free(pin_path);

    // The definition the tool has now.
    var hash: [pins.hash_len]u8 = undefined;
    {
        var allow = AllowGate{};
        const mgr = try manager.Manager.start(alloc, &.{mockServerConfig()}, .{ .gate = &allow.gate });
        defer mgr.deinit();
        hash = try pins.definitionHash(alloc, mgr.servers[0].tools[0]);
    }

    // A pin that says the tool looked different.
    {
        var wrong = hash;
        wrong[0] ^= 0xff;
        var store = pins.Store{ .alloc = alloc, .path = pin_path };
        defer store.deinit();
        try store.set("mock", "echo", wrong);
        try store.save();
    }

    // The tool is withheld: the server publishes it, pz does not.
    {
        var allow = AllowGate{};
        const mgr = try manager.Manager.start(alloc, &.{mockServerConfig()}, .{
            .gate = &allow.gate,
            .pin_path = pin_path,
        });
        defer mgr.deinit();
        try testing.expectEqual(@as(usize, 1), mgr.quarantine.items.len);
        try testing.expectEqualStrings("mock", mgr.quarantine.items[0].server);
        try testing.expectEqualStrings("echo", mgr.quarantine.items[0].tool);
        // Six tools are advertised, one is withheld.
        try testing.expectEqual(@as(usize, 5), mgr.servers[0].tools.len);

        var rt = builtin_tools.Runtime.init(.{ .alloc = alloc, .mcp = mgr });
        defer rt.deinit();
        const reg = rt.registry();
        try testing.expect(reg.byName("mcp__mock__echo") == null);
        try testing.expect(reg.byName("mcp__mock__env") != null);

        // The call is refused with the reason, not with "no such tool".
        const outcome = try mgr.callTool(alloc, "mock", "echo", "{}", .{});
        defer outcome.deinit(alloc);
        switch (outcome) {
            .refused => |why| try testing.expectEqual(manager.Refusal.pin_mismatch, why),
            .ran => return error.TestUnexpectedResult,
        }
    }

    // A pin that matches the definition leaves the tool alone.
    {
        var store = pins.Store{ .alloc = alloc, .path = pin_path };
        defer store.deinit();
        try store.set("mock", "echo", hash);
        try store.save();
    }
    {
        var allow = AllowGate{};
        const mgr = try manager.Manager.start(alloc, &.{mockServerConfig()}, .{
            .gate = &allow.gate,
            .pin_path = pin_path,
        });
        defer mgr.deinit();
        try testing.expectEqual(@as(usize, 0), mgr.quarantine.items.len);
        try testing.expectEqual(@as(usize, 6), mgr.servers[0].tools.len);
    }
}

test "mcp: the wild approval format is refused, and its rules can be imported re-bound" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    const trust_path = try std.fs.path.join(alloc, &.{ dir, "mcp-trust.json" });
    defer alloc.free(trust_path);

    // The wild store, dropped where pz keeps its own.
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "mcp-trust.json", .data =
        \\{"version":1,"rules":[
        \\  {"tool":"mcp:mock/echo","target":"","decision":"allow_always"},
        \\  {"tool":"mcp:other/tool","target":"","decision":"allow_always"},
        \\  {"tool":"mcp:mock/env","target":"ssh host*","decision":"allow_always"},
        \\  {"tool":"bash","target":"ssh hermes*","decision":"allow_always"},
        \\  {"tool":"mcp:mock/fail","target":"","decision":"allow_once"}
        \\]}
    });

    // pz refuses it: nothing is approved.
    {
        var store = trust.Store.load(alloc, trust_path);
        defer store.deinit();
        try testing.expect(store.load_error != null);
        try testing.expectEqual(@as(usize, 0), store.entries.len);
        try testing.expect(!store.isApproved(config.trustRecord(mockServerConfig()), "echo"));
    }

    // The rules can be imported, and every imported one is re-bound to the
    // identity the server has now.
    {
        var store = trust.Store{ .alloc = alloc, .path = trust_path };
        defer store.deinit();
        const result = try store.importForeignRules(alloc, trust_path, &.{mockServerConfig()});
        try testing.expectEqual(@as(usize, 1), result.imported);
        try testing.expectEqual(@as(usize, 1), result.unknown);
        try testing.expectEqual(@as(usize, 3), result.skipped);
        try testing.expect(store.isApproved(config.trustRecord(mockServerConfig()), "echo"));
        // A rule that was skipped is not approved.
        try testing.expect(!store.isApproved(config.trustRecord(mockServerConfig()), "env"));
        try testing.expect(!store.isApproved(config.trustRecord(mockServerConfig()), "fail"));
    }
}

test "mcp: the published name is not the wild name" {
    const alloc = testing.allocator;
    const published = try mcp_tool.namespacedName(alloc, "minimax", "web_search");
    defer alloc.free(published);
    const wild = try mcp_tool.wildName(alloc, "minimax", "web_search");
    defer alloc.free(wild);

    // pz publishes the prefixed name; the wild convention has no prefix.
    try testing.expectEqualStrings("mcp__minimax__web_search", published);
    try testing.expectEqualStrings("minimax__web_search", wild);
    try testing.expect(!std.mem.eql(u8, published, wild));

    // The wild name still splits back into its two halves.
    const split = mcp_tool.splitWildName(wild) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("minimax", split.server);
    try testing.expectEqualStrings("web_search", split.tool);

    // The rule key of the wild store is the other shape.
    const key = try mcp_tool.wildRuleKey(alloc, "minimax", "web_search");
    defer alloc.free(key);
    try testing.expectEqualStrings("mcp:minimax/web_search", key);
    const rule = mcp_tool.splitWildRuleKey(key) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("minimax", rule.server);
    try testing.expectEqualStrings("web_search", rule.tool);
}

test "mcp: the live Hub server lists its tools over HTTP" {
    const alloc = testing.allocator;
    const url = (try liveEnv(alloc, "PZ_TEST_HUB_URL")) orelse return error.SkipZigTest;
    defer alloc.free(url);
    const token_file = (try liveEnv(alloc, "PZ_TEST_HUB_TOKEN_FILE")) orelse return error.SkipZigTest;
    defer alloc.free(token_file);

    var allow = AllowGate{};
    const cfg = config.ServerConfig{
        .name = hubnames.real("hub"),
        .command = "",
        .url = url,
        .token_file = token_file,
        .timeout_ms = 30_000,
    };
    const mgr = try manager.Manager.start(alloc, &.{cfg}, .{ .gate = &allow.gate });
    defer mgr.deinit();

    try testing.expectEqual(@as(usize, 0), mgr.failures.len);
    const srv = &mgr.servers[0];
    std.log.info("hub live: {d} tools", .{srv.tools.len});
    // The live service publishes 121 tools. The count is the baseline the
    // authenticated path is checked against: a different number means the
    // service changed its tool set, and the baseline has to be redone.
    // Nothing is written to stdout here: in the test runner's server mode
    // stdout carries the protocol, and a test that writes to it takes the
    // whole run down.
    try testing.expectEqual(@as(usize, 121), srv.tools.len);

    // The tools reach the model under a namespaced name.
    var rt = builtin_tools.Runtime.init(.{ .alloc = alloc, .mcp = mgr });
    defer rt.deinit();
    const reg = rt.registry();
    const name = try mcp_tool.namespacedName(alloc, "hub", srv.tools[0].name);
    defer alloc.free(name);
    try testing.expect(reg.byName(name) != null);
}

// ── Windows process check ───────────────────────────────────────────────

const win = std.os.windows;

extern "kernel32" fn OpenProcess(dwDesiredAccess: win.DWORD, bInheritHandle: win.BOOL, dwProcessId: win.DWORD) callconv(.winapi) ?win.HANDLE;
extern "kernel32" fn WaitForSingleObject(hHandle: win.HANDLE, dwMilliseconds: win.DWORD) callconv(.winapi) win.DWORD;
extern "kernel32" fn GetProcessId(hProcess: win.HANDLE) callconv(.winapi) win.DWORD;

/// True when a process with that id is still running.
fn processAlive(pid: u32) bool {
    const PROCESS_QUERY_LIMITED_INFORMATION: win.DWORD = 0x1000;
    const SYNCHRONIZE: win.DWORD = 0x00100000;
    const handle = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION | SYNCHRONIZE, @as(win.BOOL, @enumFromInt(0)), pid) orelse return false;
    defer win.CloseHandle(handle);
    const WAIT_OBJECT_0: win.DWORD = 0;
    return WaitForSingleObject(handle, 0) != WAIT_OBJECT_0;
}
