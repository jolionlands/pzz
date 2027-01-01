//! The shape of what an ACP agent may write, checked by hand against the schema of protocol
//! version 1 (`schema/v1/schema.json`, 1.39.1, of the protocol's repository): which fields a
//! message must have, their types, and the closed sets of names. A field the schema does not
//! know is an error too, because pz has no reason to send one.
const std = @import("std");
const testing = std.testing;
const Value = std.json.Value;

const Type = enum { string, uint, number, object, array, any };
const Field = struct { name: []const u8, type: Type, required: bool = false, one_of: []const []const u8 = &.{} };

const statuses: []const []const u8 = &.{ "pending", "in_progress", "completed", "failed" };
const tool_kinds: []const []const u8 = &.{ "read", "edit", "delete", "move", "search", "execute", "think", "fetch", "switch_mode", "other" };

const chunk: []const Field = &.{
    .{ .name = "sessionUpdate", .type = .string, .required = true },
    .{ .name = "content", .type = .object, .required = true },
    .{ .name = "messageId", .type = .string },
};
const tool_call: []const Field = &.{
    .{ .name = "sessionUpdate", .type = .string, .required = true },
    .{ .name = "toolCallId", .type = .string, .required = true },
    .{ .name = "title", .type = .string, .required = true },
    .{ .name = "name", .type = .string },
    .{ .name = "kind", .type = .string, .one_of = tool_kinds },
    .{ .name = "status", .type = .string, .one_of = statuses },
    .{ .name = "content", .type = .array },
    .{ .name = "locations", .type = .array },
    .{ .name = "rawInput", .type = .any },
    .{ .name = "rawOutput", .type = .any },
};
/// `ToolCallUpdate`, which a request for permission holds without an envelope of its own.
const call_fields: []const Field = &.{
    .{ .name = "toolCallId", .type = .string, .required = true },
    .{ .name = "title", .type = .string },
    .{ .name = "kind", .type = .string, .one_of = tool_kinds },
    .{ .name = "status", .type = .string, .one_of = statuses },
    .{ .name = "content", .type = .array },
    .{ .name = "locations", .type = .array },
    .{ .name = "rawInput", .type = .any },
    .{ .name = "rawOutput", .type = .any },
};
const tool_call_update: []const Field = @as([]const Field, &.{.{ .name = "sessionUpdate", .type = .string, .required = true }}) ++ call_fields;
const usage_update: []const Field = &.{
    .{ .name = "sessionUpdate", .type = .string, .required = true },
    .{ .name = "used", .type = .uint, .required = true },
    .{ .name = "size", .type = .uint, .required = true },
    .{ .name = "cost", .type = .object },
};
/// Only to a client that says it shows notices.
const notice: []const Field = &.{
    .{ .name = "sessionUpdate", .type = .string, .required = true },
    .{ .name = "severity", .type = .string, .required = true, .one_of = &.{ "info", "warning", "error" } },
    .{ .name = "title", .type = .string, .required = true },
    .{ .name = "description", .type = .string },
};

fn expectFields(value: Value, comptime fields: []const Field) !void {
    try testing.expect(value == .object);
    inline for (fields) |field| {
        if (value.object.get(field.name)) |got| {
            switch (field.type) {
                .string => try testing.expect(got == .string),
                .uint => try testing.expect(got == .integer and got.integer >= 0),
                .number => try testing.expect(got == .integer or got == .float),
                .object => try testing.expect(got == .object),
                .array => try testing.expect(got == .array),
                .any => {},
            }
            if (field.one_of.len != 0) {
                for (field.one_of) |name| {
                    if (std.mem.eql(u8, name, got.string)) break;
                } else return error.NameNotInSchema;
            }
        } else if (field.required) return error.RequiredFieldMissing;
    }
    next: for (value.object.keys()) |key| {
        inline for (fields) |field| if (std.mem.eql(u8, key, field.name)) continue :next;
        return error.FieldNotInSchema;
    }
}

fn expectContent(value: Value) !void {
    try testing.expect(value == .object);
    const kind = (value.object.get("type") orelse return error.RequiredFieldMissing).string;
    if (std.mem.eql(u8, kind, "text")) return expectFields(value, &.{
        .{ .name = "type", .type = .string, .required = true },
        .{ .name = "text", .type = .string, .required = true },
    });
    if (std.mem.eql(u8, kind, "image")) return expectFields(value, &.{
        .{ .name = "type", .type = .string, .required = true },
        .{ .name = "data", .type = .string, .required = true },
        .{ .name = "mimeType", .type = .string, .required = true },
    });
    return error.NameNotInSchema;
}

fn expectUpdate(update: Value) !void {
    try testing.expect(update == .object);
    const kind = (update.object.get("sessionUpdate") orelse return error.RequiredFieldMissing).string;
    if (std.mem.eql(u8, kind, "agent_message_chunk") or std.mem.eql(u8, kind, "agent_thought_chunk")) {
        try expectFields(update, chunk);
        return expectContent(update.object.get("content").?);
    }
    if (std.mem.eql(u8, kind, "usage_update")) {
        try expectFields(update, usage_update);
        if (update.object.get("cost")) |cost| try expectFields(cost, &.{
            .{ .name = "amount", .type = .number, .required = true },
            .{ .name = "currency", .type = .string, .required = true },
        });
        return;
    }
    if (std.mem.eql(u8, kind, "notice")) return expectFields(update, notice);
    if (std.mem.eql(u8, kind, "tool_call"))
        try expectFields(update, tool_call)
    else if (std.mem.eql(u8, kind, "tool_call_update"))
        try expectFields(update, tool_call_update)
    else
        return error.NameNotInSchema;
    try expectCallParts(update);
}

fn expectCallParts(update: Value) !void {
    if (update.object.get("content")) |list| for (list.array.items) |entry| {
        try expectFields(entry, &.{
            .{ .name = "type", .type = .string, .required = true, .one_of = &.{"content"} },
            .{ .name = "content", .type = .object, .required = true },
        });
        try expectContent(entry.object.get("content").?);
    };
    if (update.object.get("locations")) |list| for (list.array.items) |entry| {
        try expectFields(entry, &.{
            .{ .name = "path", .type = .string, .required = true },
            .{ .name = "line", .type = .uint },
        });
        try testing.expect(std.fs.path.isAbsolute(entry.object.get("path").?.string));
    };
}

/// `RequestPermissionRequest`, and the three kinds of answers pz offers.
fn expectPermission(params: Value) !void {
    try expectFields(params, &.{
        .{ .name = "sessionId", .type = .string, .required = true },
        .{ .name = "toolCall", .type = .object, .required = true },
        .{ .name = "options", .type = .array, .required = true },
    });
    const call = params.object.get("toolCall").?;
    try expectFields(call, call_fields);
    try expectCallParts(call);
    for (params.object.get("options").?.array.items) |option| try expectFields(option, &.{
        .{ .name = "optionId", .type = .string, .required = true },
        .{ .name = "name", .type = .string, .required = true },
        .{ .name = "kind", .type = .string, .required = true, .one_of = &.{ "allow_once", "allow_always", "reject_once", "reject_always" } },
    });
}

/// One line an agent wrote: a `session/update`, a request for permission or that it needs no
/// answer any more, or an answer with a result or an error.
pub fn expectLine(alloc: std.mem.Allocator, line: []const u8) !void {
    errdefer std.debug.print("not a protocol line: {s}\n", .{line});
    try testing.expect(std.unicode.utf8ValidateSlice(line));
    const parsed = try std.json.parseFromSlice(Value, alloc, line, .{ .duplicate_field_behavior = .@"error" });
    defer parsed.deinit();
    const message = parsed.value;
    try testing.expect(message == .object);
    try testing.expectEqualStrings("2.0", (message.object.get("jsonrpc") orelse return error.RequiredFieldMissing).string);
    if (message.object.get("method")) |method| {
        const asks = std.mem.eql(u8, method.string, "session/request_permission");
        if (asks) {
            try expectFields(message, &.{
                .{ .name = "jsonrpc", .type = .string, .required = true },
                .{ .name = "id", .type = .string, .required = true },
                .{ .name = "method", .type = .string, .required = true },
                .{ .name = "params", .type = .object, .required = true },
            });
            return expectPermission(message.object.get("params").?);
        }
        try expectFields(message, &.{
            .{ .name = "jsonrpc", .type = .string, .required = true },
            .{ .name = "method", .type = .string, .required = true },
            .{ .name = "params", .type = .object, .required = true },
        });
        const params = message.object.get("params").?;
        if (std.mem.eql(u8, method.string, "$/cancel_request")) return expectFields(params, &.{
            .{ .name = "requestId", .type = .string, .required = true },
        });
        try testing.expectEqualStrings("session/update", method.string);
        try expectFields(params, &.{
            .{ .name = "sessionId", .type = .string, .required = true },
            .{ .name = "update", .type = .object, .required = true },
        });
        return expectUpdate(params.object.get("update").?);
    }
    const id = message.object.get("id") orelse return error.RequiredFieldMissing;
    try testing.expect(id == .null or id == .integer or id == .string);
    if (message.object.get("error")) |failure| {
        try testing.expect(message.object.get("result") == null);
        try expectFields(failure, &.{
            .{ .name = "code", .type = .any, .required = true },
            .{ .name = "message", .type = .string, .required = true },
            .{ .name = "data", .type = .any },
        });
        try testing.expect(failure.object.get("code").? == .integer);
        return;
    }
    const result = message.object.get("result") orelse return error.RequiredFieldMissing;
    try testing.expect(result == .object);
    try testing.expectEqual(@as(usize, 3), message.object.count());
    if (result.object.get("stopReason")) |_| return expectFields(result, &.{
        .{ .name = "stopReason", .type = .string, .required = true, .one_of = &.{ "end_turn", "max_tokens", "max_turn_requests", "refusal", "cancelled" } },
    });
    if (result.object.get("sessionId")) |_| {
        try expectFields(result, &.{
            .{ .name = "sessionId", .type = .string, .required = true },
            .{ .name = "modes", .type = .object },
        });
        const modes = result.object.get("modes") orelse return;
        try expectFields(modes, &.{
            .{ .name = "currentModeId", .type = .string, .required = true },
            .{ .name = "availableModes", .type = .array, .required = true },
        });
        for (modes.object.get("availableModes").?.array.items) |mode| try expectFields(mode, &.{
            .{ .name = "id", .type = .string, .required = true },
            .{ .name = "name", .type = .string, .required = true },
            .{ .name = "description", .type = .string },
        });
        return;
    }
    // The answer to `session/set_mode` has no fields.
    if (result.object.count() == 0) return;
    return expectFields(result, &.{
        .{ .name = "protocolVersion", .type = .uint, .required = true },
        .{ .name = "agentCapabilities", .type = .object },
        .{ .name = "agentInfo", .type = .object },
        .{ .name = "authMethods", .type = .array },
    });
}

pub fn expectLines(alloc: std.mem.Allocator, text: []const u8) !void {
    if (text.len == 0) return;
    try testing.expect(text[text.len - 1] == '\n');
    var lines = std.mem.splitScalar(u8, text[0 .. text.len - 1], '\n');
    while (lines.next()) |line| try expectLine(alloc, line);
}

test "PZZ-28 schema check refuses what the protocol does not define" {
    const head = "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"s\",\"update\":";
    const alloc = testing.allocator;
    const Case = struct { line: []const u8, err: anyerror };
    for ([_]Case{
        .{ .line = head ++ "{\"sessionUpdate\":\"usage_update\",\"used\":1}}}", .err = error.RequiredFieldMissing },
        .{ .line = head ++ "{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":\"t\",\"status\":\"cancelled\"}}}", .err = error.NameNotInSchema },
        .{ .line = head ++ "{\"sessionUpdate\":\"tool_progress\"}}}", .err = error.NameNotInSchema },
        .{ .line = head ++ "{\"sessionUpdate\":\"tool_call\",\"toolCallId\":\"t\",\"title\":\"x\",\"args\":1}}}", .err = error.FieldNotInSchema },
    }) |case| {
        const parsed = try std.json.parseFromSlice(Value, alloc, case.line, .{});
        defer parsed.deinit();
        try testing.expectError(case.err, expectUpdate(parsed.value.object.get("params").?.object.get("update").?));
    }
}
