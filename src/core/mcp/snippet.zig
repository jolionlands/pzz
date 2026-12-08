//! The model-facing text of an MCP tool.
//!
//! MCP carries no prompt snippet and no guidelines of its own: a
//! `tools/list` entry has a name, a description and a schema, and nothing
//! else. pz synthesises the text the model sees from what the server did
//! send, and names the server so the model knows where the tool comes from.
//!
//! The function lives in a leaf module because two modules need it: the
//! manager, which is what knows the server a tool belongs to, and the tool
//! registry, which is what shows the text to the model.

const std = @import("std");

/// The model-facing text of one MCP tool.
///
/// The returned bytes belong to the caller.
pub fn synthesise(
    alloc: std.mem.Allocator,
    server: []const u8,
    tool: []const u8,
    description: []const u8,
) ![]u8 {
    const desc = std.mem.trim(u8, description, " \t\r\n");
    if (desc.len == 0) {
        return std.fmt.allocPrint(
            alloc,
            "MCP tool \"{s}/{s}\" of the \"{s}\" server.",
            .{ server, tool, server },
        );
    }
    return std.fmt.allocPrint(
        alloc,
        "{s} (MCP tool \"{s}/{s}\" of the \"{s}\" server.)",
        .{ desc, server, tool, server },
    );
}

// ── Tests ────────────────────────────────────────────────────────────────

const testing = std.testing;

test "mcp: the snippet carries the description and names the server" {
    const text = try synthesise(testing.allocator, "mock", "echo", "Echo arguments.text");
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "Echo arguments.text") != null);
    try testing.expect(std.mem.indexOf(u8, text, "mock/echo") != null);
}

test "mcp: a tool with no description still gets a snippet" {
    const text = try synthesise(testing.allocator, "mock", "echo", "   ");
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "mock/echo") != null);
    try testing.expect(std.mem.indexOf(u8, text, "Echo") == null);
}
