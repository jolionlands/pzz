//! P-44b: Pi 1.4.0's `_isAllowedTool` / `_isActivatable` rules for MCP tools, and the
//! `autoEnableCodemode` flag the MCP manager carries.
//!
//! Pi source: `core/agent-session.js:1136-1155` (`_isAllowedTool`, `_isActivatable`,
//! `_getToolExposure`), `:145-152` (`_allowlistFiltersMcp`) and `core/mcp-servers.js:38-41`
//! (`isMcpToolName`). The rule:
//!
//! * `--exclude-tools` always wins (`_excludedTools?.(name)` → false).
//! * no allowlist, or the allowlist matches the name → allowed.
//! * otherwise an MCP tool stays registered unless the allowlist filters MCP tools, which it does
//!   when it is empty (`--no-tools`) or when one of its entries starts with `mcp__`.
//! * such a tool (registered through the MCP exemption) may be declared only when `tool_search`
//!   can load it: a non-`direct` exposure and a registered `tool_search` tool.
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

const Seen = struct {
    /// The MCP tool names the registry kept, comma-joined in registry order.
    registered: []const u8 = "",
    /// The MCP tool names the next model request declares, comma-joined.
    declared: []const u8 = "",
};

fn joinNames(a: std.mem.Allocator, names: []const []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (names) |name| {
        if (out.items.len != 0) try out.append(a, ',');
        try out.appendSlice(a, name);
    }
    return out.toOwnedSlice(a);
}

fn surface(
    a: std.mem.Allocator,
    url: []const u8,
    cfg: config.ServerConfig,
    pi: tools.builtin.PiMode,
) !Seen {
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
        .pi = pi,
    });
    defer runtime.deinit();
    const reg = runtime.registry();
    var registered: std.ArrayList([]const u8) = .empty;
    for (reg.entries) |entry| {
        if (entry.kind == .mcp) try registered.append(a, entry.name);
    }
    const declared_tools = try loop.buildReqTools(a, reg);
    var declared: std.ArrayList([]const u8) = .empty;
    for (declared_tools) |tool_def| {
        if (std.mem.startsWith(u8, tool_def.name, "mcp__")) try declared.append(a, tool_def.name);
    }
    return .{
        .registered = try joinNames(a, registered.items),
        .declared = try joinNames(a, declared.items),
    };
}

test "PI140-P44b-allowlist" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var server = try mock.Server.init(a, .{});
    defer server.deinit();
    const url = try server.urlAlloc(a, "/mcp");
    const thread = try server.spawn();
    defer server.join(thread) catch @panic("P44b mock join failed");

    const codemode_server = config.ServerConfig{ .name = "s", .command = "" };
    const direct_server = config.ServerConfig{ .name = "s", .command = "", .exposure = .direct };

    // No allowlist and no exclusion: everything is registered and, for `direct`, declared.
    const open_direct = try surface(a, url, direct_server, .{ .order = &.{} });
    try std.testing.expectEqualStrings("mcp__s__echo,mcp__s__now", open_direct.registered);
    try std.testing.expectEqualStrings("mcp__s__echo,mcp__s__now", open_direct.declared);

    // (1) `--tools=read` names no MCP tool: `_allowlistFiltersMcp` is false, so every MCP tool
    // stays registered. `_isActivatable` is false for them (no `tool_search` in pz yet, P-48), so
    // even a `direct` tool is not declared.
    const read_only = try surface(a, url, direct_server, .{ .order = &.{}, .allow = &.{"read"} });
    try std.testing.expectEqualStrings("mcp__s__echo,mcp__s__now", read_only.registered);
    try std.testing.expectEqualStrings("", read_only.declared);
    // The default `codemode` exposure is deferred either way.
    const read_only_codemode = try surface(a, url, codemode_server, .{ .order = &.{}, .allow = &.{"read"} });
    try std.testing.expectEqualStrings("mcp__s__echo,mcp__s__now", read_only_codemode.registered);
    try std.testing.expectEqualStrings("", read_only_codemode.declared);

    // (2) An allowlist that names an MCP tool filters MCP tools: the ones it does not name are not
    // registered at all. The named one is declared because the list matches it.
    const named = try surface(a, url, direct_server, .{ .order = &.{}, .allow = &.{ "read", "mcp__s__echo" } });
    try std.testing.expectEqualStrings("mcp__s__echo", named.registered);
    try std.testing.expectEqualStrings("mcp__s__echo", named.declared);

    // (3) `--no-tools` is an empty allowlist, which filters MCP tools like everything else.
    const none = try surface(a, url, direct_server, .{ .order = &.{}, .allow = &.{} });
    try std.testing.expectEqualStrings("", none.registered);
    try std.testing.expectEqualStrings("", none.declared);

    // (4) `--exclude-tools` wins over the exemption, by name and by pattern.
    const excluded_one = try surface(a, url, direct_server, .{ .order = &.{}, .exclude = &.{"mcp__s__echo"} });
    try std.testing.expectEqualStrings("mcp__s__now", excluded_one.registered);
    const excluded_all = try surface(a, url, direct_server, .{ .order = &.{}, .allow = &.{"read"}, .exclude = &.{"mcp__*"} });
    try std.testing.expectEqualStrings("", excluded_all.registered);

    // (5) A pattern in the allowlist matches, and its `mcp__` prefix filters MCP tools.
    const pattern = try surface(a, url, direct_server, .{ .order = &.{}, .allow = &.{ "read", "mcp__s_*" } });
    try std.testing.expectEqualStrings("mcp__s__echo,mcp__s__now", pattern.registered);
    try std.testing.expectEqualStrings("mcp__s__echo,mcp__s__now", pattern.declared);
}

test "PI140-P44b-auto-enable-codemode" {
    // Pi `extensions/mcp/config.js:28`: the document-level `autoEnableCodemode` (default true)
    // is the switch that lets a `codemode` server activate the codemode tool. pz reads it while
    // parsing `mcp.json` and the manager carries it; the effect belongs to P-51.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var server = try mock.Server.init(a, .{});
    defer server.deinit();
    const url = try server.urlAlloc(a, "/mcp");
    const thread = try server.spawn();
    defer server.join(thread) catch @panic("P44b mock join failed");

    var cfg = config.ServerConfig{ .name = "s", .command = "" };
    cfg.url = url;
    cfg.timeout_ms = 2000;

    const on = try manager.Manager.start(a, &.{cfg}, .{});
    defer on.deinit();
    try std.testing.expect(on.auto_enable_codemode);

    const off = try manager.Manager.start(a, &.{cfg}, .{ .auto_enable_codemode = false });
    defer off.deinit();
    try std.testing.expect(!off.auto_enable_codemode);

    // The document is where the value comes from, and it says whether it named the key.
    var parsed = try config.parseDocument(a, "{\"autoEnableCodemode\":false,\"mcpServers\":{}}", null);
    defer parsed.deinit();
    try std.testing.expect(!parsed.auto_enable_codemode);
    try std.testing.expect(parsed.auto_enable_codemode_named);
    var plain = try config.parseDocument(a, "{\"mcpServers\":{}}", null);
    defer plain.deinit();
    try std.testing.expect(plain.auto_enable_codemode);
    try std.testing.expect(!plain.auto_enable_codemode_named);
}
