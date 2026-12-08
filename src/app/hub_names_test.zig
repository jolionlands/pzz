//! The names of the hub, the bundled MCP servers and the memory store come from
//! the `hub` block of the user's settings (`core/names.zig`). These tests set a
//! block and check every place that sends or reads such a name.
const std = @import("std");
const names = @import("../core/names.zig");
const hub = @import("../core/providers/hub.zig");
const hub_tool = @import("../core/tools/hub_tool.zig");
const workflow = @import("../core/hub/workflow.zig");
const bmcp_route = @import("bmcp_route.zig");
const memory = @import("../core/tools/plugins/memory.zig");
const mstore = @import("../core/tools/plugins/mstore.zig");
const config = @import("config.zig");

fn restore() void {
    names.reset();
    config.applyHubNames();
}

test "HUBNAMES the tool names, headers, executables and variables follow the settings block" {
    defer restore();
    try names.configure(.{ .hub = "portal", .mcp = "tools", .mem = "recall" });
    config.applyHubNames();

    // The tools the model sees, and the aliases a policy rule or a call may use.
    try std.testing.expectEqualStrings("portal_supervisor_submit", hub_tool.publicNames()[0]);
    try std.testing.expectEqualStrings("portal_subagent_stats", hub_tool.publicNames()[19]);
    try std.testing.expect(workflow.resolve("portal_subagent_spawn") == .subagent_spawn);
    try std.testing.expect(workflow.resolve("mcp__portal__subagent_spawn") == .subagent_spawn);
    try std.testing.expect(workflow.resolve("hub_subagent_spawn") == null);
    try std.testing.expect(workflow.resolve("mcp__hub__subagent_spawn") == null);
    try std.testing.expect(hub_tool.resolve("portal_model_limits") != null);

    // The identity headers the hub reads.
    var route = try hub.prepareRoute(std.testing.allocator, .{
        .base_url = "http://127.0.0.1:8280/v1",
        .timeout_ms = 1000,
        .identity = "who",
        .client_host = "where",
        .harness_version = "pz/1",
        .credential = .{},
    }, .{ .literal = "token-0123456789" });
    defer route.deinit();
    var seen: usize = 0;
    for (route.connection.headers) |header| {
        if (std.mem.eql(u8, header.name, "X-Portal-Identity")) seen += 1;
        if (std.mem.eql(u8, header.name, "X-Portal-Client-Host")) seen += 1;
        if (std.mem.eql(u8, header.name, "X-Portal-Harness-Version")) seen += 1;
        try std.testing.expect(!std.ascii.startsWithIgnoreCase(header.name, "x-hub-"));
    }
    try std.testing.expectEqual(@as(usize, 3), seen);

    // Provider id, model lane prefix, environment, extension file, executables.
    try std.testing.expect(names.isHub("portal"));
    try std.testing.expect(!names.isHub("hub"));
    try std.testing.expectEqualStrings("portal-auto", names.real("hub-auto"));
    try std.testing.expectEqualStrings("PORTAL_MCP_TOKEN_FILE", names.real("HUB_MCP_TOKEN_FILE"));
    try std.testing.expectEqualStrings("provider-portal.ts", names.real("provider-hub.ts"));
    try std.testing.expectEqualStrings("tools-datetime", bmcp_route.rows[0].binary);
    try std.testing.expectEqualStrings("RECALL_REMOTE_CONFIG", memory.remote_config_env);
    try std.testing.expectEqualStrings("recall", memory.remote_client_path[1]);
    try std.testing.expectEqualStrings("RECALL_BIN", mstore.mstore_bin_env);
    try std.testing.expectEqualStrings("recall", mstore.memory_dir[3]);
}

test "HUBNAMES without a block every name is the neutral default" {
    restore();
    try std.testing.expectEqualStrings("hub_supervisor_submit", hub_tool.publicNames()[0]);
    try std.testing.expectEqualStrings("bmcp-datetime", bmcp_route.rows[0].binary);
    try std.testing.expectEqualStrings("MSTORE_BIN", mstore.mstore_bin_env);
    try std.testing.expectEqualStrings("X-Hub-Identity", names.real("X-Hub-Identity"));
}
