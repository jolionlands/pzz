//! The Agent Client Protocol's `session/update` payloads (PZZ-17).
//! `acp.zig` frames them as JSON-RPC notifications; this file owns the shapes
//! and their exact field names so a replay can be compared byte for byte.
const std = @import("std");

/// The `update` object of one `session/update` notification.
pub const Update = union(enum) {
    agent_message_chunk: []const u8,
    agent_thought_chunk: []const u8,
    tool_call: struct {
        tool_call_id: []const u8,
        title: []const u8,
        kind: ToolKind = .other,
        status: ToolCallStatus = .in_progress,
        raw_input: ?[]const u8 = null,
    },
    tool_call_update: struct {
        tool_call_id: []const u8,
        status: ?ToolCallStatus = null,
        content: ?[]const u8 = null,
    },
    /// ACP `usage_update`: context tokens used and the context window size.
    usage_update: struct {
        used: u64,
        size: u64,
    },

    pub fn writeJson(self: Update, w: *std.Io.Writer) !void {
        try w.writeAll("{\"sessionUpdate\":");
        switch (self) {
            .agent_message_chunk => |text| {
                try w.writeAll("\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":");
                try writeJsonString(w, text);
                try w.writeByte('}');
            },
            .agent_thought_chunk => |text| {
                try w.writeAll("\"agent_thought_chunk\",\"content\":{\"type\":\"text\",\"text\":");
                try writeJsonString(w, text);
                try w.writeByte('}');
            },
            .tool_call => |c| {
                try w.writeAll("\"tool_call\",\"toolCallId\":");
                try writeJsonString(w, c.tool_call_id);
                try w.writeAll(",\"title\":");
                try writeJsonString(w, c.title);
                try w.print(",\"kind\":\"{s}\",\"status\":\"{s}\"", .{ c.kind.label(), c.status.label() });
                if (c.raw_input) |raw| {
                    try w.writeAll(",\"rawInput\":");
                    try w.writeAll(raw);
                }
            },
            .tool_call_update => |u| {
                try w.writeAll("\"tool_call_update\",\"toolCallId\":");
                try writeJsonString(w, u.tool_call_id);
                if (u.status) |s| try w.print(",\"status\":\"{s}\"", .{s.label()});
                if (u.content) |text| {
                    try w.writeAll(",\"content\":[{\"type\":\"content\",\"content\":{\"type\":\"text\",\"text\":");
                    try writeJsonString(w, text);
                    try w.writeAll("}}]");
                }
            },
            .usage_update => |u| {
                try w.print("\"usage_update\",\"used\":{d},\"size\":{d}", .{ u.used, u.size });
            },
        }
        try w.writeByte('}');
    }
};

pub const ToolKind = enum {
    read,
    edit,
    delete,
    move,
    search,
    execute,
    think,
    fetch,
    other,

    pub fn label(self: ToolKind) []const u8 {
        return @tagName(self);
    }
};

pub const ToolCallStatus = enum {
    pending,
    in_progress,
    completed,
    failed,

    pub fn label(self: ToolCallStatus) []const u8 {
        return @tagName(self);
    }
};

pub fn kindForTool(name: []const u8) ToolKind {
    if (std.mem.eql(u8, name, "read") or std.mem.eql(u8, name, "read_file")) return .read;
    if (std.mem.eql(u8, name, "bash") or std.mem.eql(u8, name, "shell")) return .execute;
    if (std.mem.eql(u8, name, "grep") or std.mem.eql(u8, name, "find") or std.mem.eql(u8, name, "ls")) return .search;
    if (std.mem.eql(u8, name, "write") or std.mem.eql(u8, name, "edit") or std.mem.eql(u8, name, "apply_patch")) return .edit;
    if (std.mem.eql(u8, name, "delete") or std.mem.eql(u8, name, "remove")) return .delete;
    if (std.mem.eql(u8, name, "web_fetch") or std.mem.eql(u8, name, "fetch")) return .fetch;
    return .other;
}

/// Writes `"`-quoted JSON text. The protocol's own escaping, so a chunk with a
/// quote or a newline stays one line.
pub fn writeJsonString(w: *std.Io.Writer, s: []const u8) !void {
    try w.writeByte('"');
    for (s) |c| switch (c) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        '\n' => try w.writeAll("\\n"),
        '\r' => try w.writeAll("\\r"),
        '\t' => try w.writeAll("\\t"),
        0...8, 11, 12, 14...0x1f => try w.print("\\u{x:0>4}", .{c}),
        else => try w.writeByte(c),
    };
    try w.writeByte('"');
}

test "acp-event: an agent message chunk keeps the protocol's field names" {
    var buf: [512]u8 = undefined;
    var out = std.Io.Writer.fixed(&buf);
    try (Update{ .agent_message_chunk = "pong" }).writeJson(&out);
    try std.testing.expectEqualStrings("{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"pong\"}}", out.buffered());
}

test "acp-event: thought chunk escaping stays on one line" {
    var buf: [512]u8 = undefined;
    var out = std.Io.Writer.fixed(&buf);
    try (Update{ .agent_thought_chunk = "a\"b\nc" }).writeJson(&out);
    try std.testing.expectEqualStrings("{\"sessionUpdate\":\"agent_thought_chunk\",\"content\":{\"type\":\"text\",\"text\":\"a\\\"b\\nc\"}}", out.buffered());
}

test "acp-event: tool call and update carry the same id" {
    var buf: [512]u8 = undefined;
    var out = std.Io.Writer.fixed(&buf);
    try (Update{ .tool_call = .{ .tool_call_id = "call-1", .title = "bash", .kind = .execute } }).writeJson(&out);
    try std.testing.expectEqualStrings("{\"sessionUpdate\":\"tool_call\",\"toolCallId\":\"call-1\",\"title\":\"bash\",\"kind\":\"execute\",\"status\":\"in_progress\"}", out.buffered());
    var buf2: [512]u8 = undefined;
    var out2 = std.Io.Writer.fixed(&buf2);
    try (Update{ .tool_call_update = .{ .tool_call_id = "call-1", .status = .completed, .content = "hi" } }).writeJson(&out2);
    try std.testing.expectEqualStrings("{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":\"call-1\",\"status\":\"completed\",\"content\":[{\"type\":\"content\",\"content\":{\"type\":\"text\",\"text\":\"hi\"}}]}", out2.buffered());
}

test "acp-event: usage update carries used and size" {
    var buf: [256]u8 = undefined;
    var out = std.Io.Writer.fixed(&buf);
    try (Update{ .usage_update = .{ .used = 12, .size = 200000 } }).writeJson(&out);
    try std.testing.expectEqualStrings("{\"sessionUpdate\":\"usage_update\",\"used\":12,\"size\":200000}", out.buffered());
}
