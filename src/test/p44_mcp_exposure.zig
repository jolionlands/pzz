//! P-44: MCP exposure model. Pi 1.4.0 `getMcpToolExposure` + `toToolExposure` +
//! agent-session `_isDeclarable`: codemode (default) and deferred tools are callable but not
//! declared to the model, direct tools are declared, hidden tools are unreachable.
const std = @import("std");
const tools = @import("../core/tools.zig");
const manager = @import("../core/mcp/manager.zig");
const config = @import("../core/mcp/config.zig");
const loop = @import("../core/loop.zig");
const mock = @import("mcp_http_mock.zig");

const Approval = struct {
    gate: manager.Gate = .{ .vt = &manager.Gate.Bind(@This(), decide).vt },
    fn decide(_: *@This(), _: []const u8, _: []const u8) !manager.Decision {
        return .allow_once;
    }
};

const Surface = struct {
    callable: usize = 0,
    declared: usize = 0,
    echo_callable: bool = false,
    echo_declared: bool = false,
    now_callable: bool = false,
    now_declared: bool = false,
};

fn surface(a: std.mem.Allocator, url: []const u8, cfg: config.ServerConfig, pi: bool) !Surface {
    var approval: Approval = .{};
    var c = cfg;
    c.url = url;
    c.timeout_ms = 2000;
    const mgr = try manager.Manager.start(a, &.{c}, .{ .gate = &approval.gate });
    defer mgr.deinit();
    try std.testing.expectEqual(@as(usize, 0), mgr.failures.len);
    var runtime = tools.builtin.Runtime.init(.{
        .alloc = a,
        .mcp = mgr,
        .pi = if (pi) .{ .order = &.{} } else null,
    });
    defer runtime.deinit();
    const reg = runtime.registry();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const declared = try loop.buildReqTools(arena.allocator(), reg);
    var s: Surface = .{};
    for (declared) |t| {
        if (std.mem.startsWith(u8, t.name, "mcp__")) s.declared += 1;
    }
    for (reg.entries) |e| {
        if (e.kind == .mcp) s.callable += 1;
    }
    s.echo_callable = reg.byName("mcp__s__echo") != null;
    s.now_callable = reg.byName("mcp__s__now") != null;
    for (declared) |t| {
        if (std.mem.eql(u8, t.name, "mcp__s__echo")) s.echo_declared = true;
        if (std.mem.eql(u8, t.name, "mcp__s__now")) s.now_declared = true;
    }
    return s;
}

test "PI140-P44-mcp-exposure" {
    const a = std.testing.allocator;
    var server = try mock.Server.init(a, .{});
    defer server.deinit();
    const url = try server.urlAlloc(a, "/mcp");
    defer a.free(url);
    const thread = try server.spawn();
    defer server.join(thread) catch @panic("P44 mock join failed");

    // Default (`codemode`): Pi reaches these tools from codemode scripts. The sandbox exists since
    // CM-1..CM-7, so D-11 is flipped (CM-8): the tools are callable through codemode and not
    // declared to the model.
    const def = try surface(a, url, .{ .name = "s", .command = "" }, true);
    try std.testing.expectEqual(@as(usize, 2), def.callable);
    try std.testing.expectEqual(@as(usize, 0), def.declared);
    try std.testing.expect(def.echo_callable and !def.echo_declared);

    // `direct`: both tools declared.
    const direct = try surface(a, url, .{ .name = "s", .command = "", .exposure = .direct }, true);
    try std.testing.expectEqual(@as(usize, 2), direct.callable);
    try std.testing.expectEqual(@as(usize, 2), direct.declared);

    // `deferred` waits for `tool_search`: callable, not declared.
    const deferred = try surface(a, url, .{ .name = "s", .command = "", .exposure = .deferred }, true);
    try std.testing.expectEqual(@as(usize, 2), deferred.callable);
    try std.testing.expectEqual(@as(usize, 0), deferred.declared);

    // `hidden`: unreachable.
    const hidden = try surface(a, url, .{ .name = "s", .command = "", .exposure = .hidden }, true);
    try std.testing.expectEqual(@as(usize, 0), hidden.callable);
    try std.testing.expectEqual(@as(usize, 0), hidden.declared);

    // A per-tool `toolExposure` overrides the server's exposure, both ways.
    const up = try surface(a, url, .{
        .name = "s", .command = "", .exposure = .deferred,
        .tool_exposures = &.{.{ .pattern = "echo", .exposure = .direct }},
    }, true);
    try std.testing.expect(up.echo_declared and up.echo_callable);
    try std.testing.expect(up.now_callable and !up.now_declared);
    const down = try surface(a, url, .{
        .name = "s", .command = "", .exposure = .direct,
        .tool_exposures = &.{.{ .pattern = "now", .exposure = .hidden }},
    }, true);
    try std.testing.expect(down.echo_declared);
    try std.testing.expect(!down.now_callable and !down.now_declared);
}

test "PI140-P44-native-mcp-unchanged" {
    const a = std.testing.allocator;
    var server = try mock.Server.init(a, .{});
    defer server.deinit();
    const url = try server.urlAlloc(a, "/mcp");
    defer a.free(url);
    const thread = try server.spawn();
    defer server.join(thread) catch @panic("P44 mock join failed");

    // Native pz ignores exposure: every enabled tool is published direct, even `hidden`.
    for ([_]config.Exposure{ .codemode, .deferred, .direct, .hidden }) |exposure| {
        const s = try surface(a, url, .{ .name = "s", .command = "", .exposure = exposure }, false);
        try std.testing.expectEqual(@as(usize, 2), s.callable);
        try std.testing.expectEqual(@as(usize, 2), s.declared);
    }
}
