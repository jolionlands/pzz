//! P-46: the MCP resource tools.
//!
//! Pi source: `core/mcp-servers.js:26-30` (the three names and `isMcpToolName`),
//! `extensions/mcp/resources.js` (the tools), `extensions/mcp/runtime.js:313`
//! (`hasResources = client.serverCapabilities?.resources !== undefined`) and
//! `extensions/mcp/index.js:356-378` (`serversWithResources`, `syncResourceTools`: the tools take
//! the widest exposure of the servers they reach and are hidden when no server has resources).
//!
//! The test drives the real `mcp-mock-server` fixture with `--resources` on and off.
const std = @import("std");
const testing = std.testing;
const build_options = @import("build_options");

const tools = @import("../core/tools.zig");
const manager = @import("../core/mcp/manager.zig");
const config = @import("../core/mcp/config.zig");
const resources = @import("../core/mcp/resources.zig");
const mcp_tool = @import("../core/tools/mcp_tool.zig");
const loop = @import("../core/loop.zig");
const shared = @import("../core/tools/shared.zig");

const Approval = struct {
    gate: manager.Gate = .{ .vt = &manager.Gate.Bind(@This(), decide).vt },
    fn decide(_: *@This(), _: []const u8, _: []const u8) !manager.Decision {
        return .allow_once;
    }
};

fn mockConfig(args: []const []const u8) config.ServerConfig {
    return .{
        .name = "mock",
        .command = build_options.mcp_mock_server_path,
        .args = args,
        .timeout_ms = 10_000,
    };
}

fn resourceNames(a: std.mem.Allocator, reg: tools.Registry) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (reg.entries) |entry| {
        if (resources.isResourceTool(entry.name)) try out.append(a, entry.name);
    }
    return out.toOwnedSlice(a);
}

fn call(a: std.mem.Allocator, tool: []const u8, args_json: []const u8) !tools.Call {
    return .{
        .id = "call-1",
        .kind = .mcp,
        .args = .{ .mcp = try loop.parseMcpArgsForTest(a, tool, args_json) },
        .src = .model,
        .at_ms = 0,
    };
}

fn runResource(alloc: std.mem.Allocator, mgr: *manager.Manager, tool: []const u8, args_json: []const u8) ![]const u8 {
    var handler = mcp_tool.Handler.init(.{ .alloc = alloc, .mgr = mgr });
    const res = try handler.runResource(try call(alloc, tool, args_json), shared.noopSink());
    try testing.expectEqual(@as(usize, 1), res.out.len);
    return res.out[0].chunk;
}

test "PI140-P46-mcp-resource-tools" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // A server without the `resources` capability publishes no resource tool: the three tools stay
    // hidden, as in Pi (`syncResourceTools` keeps them hidden until a server has resources).
    {
        var approval: Approval = .{};
        const mgr = try manager.Manager.start(a, &.{mockConfig(&.{})}, .{ .gate = &approval.gate });
        defer mgr.deinit();
        try testing.expectEqual(@as(usize, 0), mgr.failures.len);
        try testing.expect(!mgr.servers[0].has_resources);
        var runtime = tools.builtin.Runtime.init(.{ .alloc = a, .mcp = mgr, .pi = .{ .order = &.{} } });
        defer runtime.deinit();
        try testing.expectEqual(@as(usize, 0), (try resourceNames(a, runtime.registry())).len);
    }

    var approval: Approval = .{};
    const mgr = try manager.Manager.start(a, &.{mockConfig(&.{ "--resources" })}, .{ .gate = &approval.gate });
    defer mgr.deinit();
    try testing.expectEqual(@as(usize, 0), mgr.failures.len);
    try testing.expect(mgr.servers[0].has_resources);

    // `syncResourceTools`: the three tools, in Pi's order.
    var runtime = tools.builtin.Runtime.init(.{ .alloc = a, .mcp = mgr, .pi = .{ .order = &.{} } });
    defer runtime.deinit();
    const names = try resourceNames(a, runtime.registry());
    try testing.expectEqualStrings(resources.list_resources, names[0]);
    try testing.expectEqualStrings(resources.list_resource_templates, names[1]);
    try testing.expectEqualStrings(resources.read_resource, names[2]);
    // Pi's description and parameters, verbatim.
    const read_entry = runtime.registry().byName(resources.read_resource).?;
    try testing.expectEqualStrings(
        "Read a specific resource from an MCP server given the server name and resource URI.",
        read_entry.spec.desc,
    );
    try testing.expect(std.mem.indexOf(u8, read_entry.spec.schema_json.?, "\"uri\"") != null);
    try testing.expect(std.mem.indexOf(u8, read_entry.spec.schema_json.?, "\"server\"") != null);
    try testing.expect(!read_entry.spec.destructive);

    // The default `codemode` exposure: Pi reaches the resource tools from codemode scripts. Since
    // CM-8's D-11 flip the runtime exists, so they are callable-only, like a `deferred` server's.
    var declared = try loop.buildReqTools(a, runtime.registry());
    var resource_declared: usize = 0;
    for (declared) |tool_def| {
        if (resources.isResourceTool(tool_def.name)) resource_declared += 1;
    }
    try testing.expectEqual(@as(usize, 0), resource_declared);
    try testing.expectEqual(tools.Exposure.deferred, mcp_tool.resourceExposure(mgr).?);

    // `read_mcp_resource` reads a resource by URI.
    const read_text = try runResource(a, mgr, resources.read_resource, "{\"server\":\"mock\",\"uri\":\"file:///notes.txt\"}");
    try testing.expectEqualStrings("hello from file:///notes.txt", read_text);

    // A URI the server does not know is an error result, not a crash.
    var handler = mcp_tool.Handler.init(.{ .alloc = a, .mgr = mgr });
    const missing = try handler.runResource(
        try call(a, resources.read_resource, "{\"server\":\"mock\",\"uri\":\"file:///nope\"}"),
        shared.noopSink(),
    );
    try testing.expect(missing.final == .failed);

    // `list_mcp_resources` lists every server's resources as JSON, each tagged with its server.
    const list_text = try runResource(a, mgr, resources.list_resources, "{}");
    try testing.expect(std.mem.indexOf(u8, list_text, "\"server\":\"mock\"") != null);
    try testing.expect(std.mem.indexOf(u8, list_text, "\"uri\":\"file:///notes.txt\"") != null);
    try testing.expect(std.mem.indexOf(u8, list_text, "\"name\":\"notes\"") != null);

    // `list_mcp_resource_templates` lists the templates under Pi's key.
    const templates_text = try runResource(a, mgr, resources.list_resource_templates, "{}");
    try testing.expect(std.mem.indexOf(u8, templates_text, "\"resourceTemplates\"") != null);
    try testing.expect(std.mem.indexOf(u8, templates_text, "\"uriTemplate\":\"file:///{name}.txt\"") != null);

    // A `direct` server with resources declares them, because `direct` is the widest exposure.
    {
        var direct_approval: Approval = .{};
        var cfg = mockConfig(&.{"--resources"});
        cfg.exposure = .direct;
        const direct_mgr = try manager.Manager.start(a, &.{cfg}, .{ .gate = &direct_approval.gate });
        defer direct_mgr.deinit();
        var direct_runtime = tools.builtin.Runtime.init(.{ .alloc = a, .mcp = direct_mgr, .pi = .{ .order = &.{} } });
        defer direct_runtime.deinit();
        declared = try loop.buildReqTools(a, direct_runtime.registry());
        var seen: usize = 0;
        for (declared) |tool_def| {
            if (resources.isResourceTool(tool_def.name)) seen += 1;
        }
        try testing.expectEqual(@as(usize, 3), seen);
        const entry = direct_runtime.registry().byName(resources.list_resources).?;
        try testing.expectEqual(tools.Exposure.direct, entry.exposure);
    }

    // A `hidden` server with resources is not reached by the resource tools either.
    {
        var hidden_approval: Approval = .{};
        var cfg = mockConfig(&.{"--resources"});
        cfg.exposure = .hidden;
        const hidden_mgr = try manager.Manager.start(a, &.{cfg}, .{ .gate = &hidden_approval.gate });
        defer hidden_mgr.deinit();
        var hidden_runtime = tools.builtin.Runtime.init(.{ .alloc = a, .mcp = hidden_mgr, .pi = .{ .order = &.{} } });
        defer hidden_runtime.deinit();
        try testing.expectEqual(@as(usize, 0), (try resourceNames(a, hidden_runtime.registry())).len);
    }
}

test "MCP-RES-MSG a refused resource call keeps its message after the call returns" {
    // The handler builds the message in an arena of its own and frees the arena when the call
    // returns; the result's failure message has to outlive that. With the testing allocator a
    // freed byte reads 0xaa, so a message that points into the arena reads as garbage here.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var approval: Approval = .{};
    const mgr = try manager.Manager.start(testing.allocator, &.{mockConfig(&.{"--resources"})}, .{ .gate = &approval.gate });
    defer mgr.deinit();
    var handler = mcp_tool.Handler.init(.{ .alloc = testing.allocator, .mgr = mgr });
    const missing = try handler.runResource(try call(a, resources.read_resource, "{}"), shared.noopSink());
    defer handler.deinitResult(missing);
    const unknown = try handler.runResource(try call(a, resources.list_resources, "{\"server\":\"nope\"}"), shared.noopSink());
    defer handler.deinitResult(unknown);
    var rows: std.ArrayList(u8) = .empty;
    defer rows.deinit(testing.allocator);
    for ([_]tools.Result{ missing, unknown }) |res| {
        const msg = switch (res.final) {
            .failed => |f| f.msg,
            else => "(not a failure)",
        };
        try rows.print(testing.allocator, "{s}\n", .{msg});
    }
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "server must be provided
        \\MCP server "nope" has no resources. Servers with resources: mock
        \\"
    ).expectEqual(rows.items);
}
