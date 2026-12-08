//! A local snapshot of this session's MCP connections. Taking it never waits for a handshake.
const std = @import("std");
const mcp = @import("../core.zig").mcp.manager;
const sanitizeLabel = @import("../modes/tui/files_widget.zig").sanitizeTerminalLabel;

pub fn write(
    alloc: std.mem.Allocator,
    out: *std.Io.Writer,
    mgr: ?*mcp.Manager,
    disabled: []const []const u8,
    query: []const u8,
) !void {
    const all = query.len == 0;
    if (all) try out.writeAll("MCP servers\n");
    var found = false;
    if (mgr) |manager| {
        // A server that starts on first use replaces its tool list under the
        // publication lock, so the lists are read under it.
        manager.lockPublication();
        defer manager.unlockPublication();
        for (manager.servers) |*srv| {
            if (!all and !std.mem.eql(u8, query, srv.name)) continue;
            found = true;
            try writeName(alloc, out, srv.name);
            const state: mcp.State = @fromBackingInt(@intCast(srv.state.load(.acquire)));
            switch (state) {
                .pending, .connecting => try out.print("  {s}\n", .{@tagName(state)}),
                .failed => try out.print("  failed ({s})\n", .{@errorName(srv.failure())}),
                // Lazy start: not running, its tools declared from the tool
                // cache. Not a failure, and not a connection.
                .idle => try out.print("  not started ({d} tool{s})\n", .{ srv.tools.len, if (srv.tools.len == 1) "" else "s" }),
                .ready => try out.print("  connected ({d} tool{s})\n", .{ srv.tools.len, if (srv.tools.len == 1) "" else "s" }),
            }
            if (all) continue;
            switch (srv.origin) {
                .eager, .http => {},
                .cache => try out.writeAll(if (state == .idle) "  starts on first use\n" else "  started on first use\n"),
                .fill => |why| try out.print("  started at launch: {s}\n", .{why.text()}),
            }
            if (state == .ready or state == .idle) for (srv.tools) |tool| {
                try out.writeAll("  ");
                try writeName(alloc, out, tool.name);
                try out.writeByte('\n');
            };
        }
        const cache_code = manager.cache_failure.load(.acquire);
        if (all and cache_code != 0) try out.print("Tool cache not written ({s})\n", .{@errorName(@as(anyerror, @errorFromInt(cache_code)))});
        // Synchronous startup keeps failed connections outside the live slots.
        for (manager.failures) |failure| {
            if (!all and !std.mem.eql(u8, query, failure.name)) continue;
            found = true;
            try writeName(alloc, out, failure.name);
            try out.print("  failed ({s})\n", .{@errorName(failure.err)});
        }
    }
    for (disabled) |name| {
        if (!all and !std.mem.eql(u8, query, name)) continue;
        found = true;
        try writeName(alloc, out, name);
        try out.writeAll("  disabled\n");
    }
    if (!found) {
        try out.writeAll(if (all) "No MCP servers in this session.\n" else "Unknown MCP server. Use /mcp to list servers.\n");
    } else if (all) {
        try out.writeAll("Use /mcp <server> to list its tools.\n");
    }
}

fn writeName(alloc: std.mem.Allocator, out: *std.Io.Writer, name: []const u8) !void {
    const label = try sanitizeLabel(alloc, name);
    defer alloc.free(label);
    try out.writeAll(label);
}

test "MCP status lists disabled servers and escapes terminal control characters" {
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    try write(std.testing.allocator, &output.writer, null, &.{"demo\x1b[2J"}, "");
    try std.testing.expectEqualStrings("MCP servers\ndemo\u{fffd}[2J  disabled\nUse /mcp <server> to list its tools.\n", output.written());
}
