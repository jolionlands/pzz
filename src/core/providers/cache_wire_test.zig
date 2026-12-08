//! CACHE-6: the assistant turn on the wire.
//!
//! A chat-completions server caches the prompt it was given. The prompt of a
//! replayed turn has to be the prompt the model produced: one assistant
//! message carrying that turn's text and its tool calls, the way pi-ai's
//! `convertMessages` writes it. pz's native history keeps one entry per
//! streamed part (text, then the calls), so the writer is where the parts of
//! one turn become one message again.
const std = @import("std");
const c = @import("openai_compat.zig");
const api = @import("api.zig");
const t = std.testing;

test "CACHE-6 one assistant turn is one message: its text and its tool calls" {
    const alloc = t.allocator;
    const sys = [_]api.Part{.{ .text = "sys" }};
    const user = [_]api.Part{.{ .text = "read a.txt" }};
    const said = [_]api.Part{.{ .text = "let me look" }};
    const called = [_]api.Part{.{ .tool_call = .{ .id = "call_1", .name = "read", .args = "{\"path\":\"a.txt\"}" } }};
    const result = [_]api.Part{.{ .tool_result = .{ .id = "call_1", .output = "hello" } }};
    // The native history keeps one entry per streamed part, so a turn that
    // spoke and then called a tool reaches the writer as two messages.
    const msgs = [_]api.Msg{
        .{ .role = .system, .parts = &sys },
        .{ .role = .user, .parts = &user },
        .{ .role = .assistant, .parts = &said },
        .{ .role = .assistant, .parts = &called },
        .{ .role = .tool, .parts = &result },
    };
    const body = try c.writeChatBody(alloc, .{ .model = "glm-5.3-flash", .msgs = &msgs }, .{});
    defer alloc.free(body);

    // pi's `convertMessages` writes one assistant message per turn: the text
    // and the tool calls belong to the same message the model produced.
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, body, "\"role\":\"assistant\""));
    try t.expect(std.mem.indexOf(u8, body, "\"role\":\"assistant\",\"content\":\"let me look\",\"tool_calls\":") != null);
    // And the tool result still answers that call.
    try t.expect(std.mem.indexOf(u8, body, "\"role\":\"tool\",\"tool_call_id\":\"call_1\"") != null);
    // The shape of the request without the split: system, user, one assistant,
    // one tool message.
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, body, "\"role\":\"tool\""));
}

test "CACHE-6b parallel tool calls of one turn ride on that one message" {
    const alloc = t.allocator;
    const user = [_]api.Part{.{ .text = "read both" }};
    const first = [_]api.Part{.{ .tool_call = .{ .id = "call_1", .name = "read", .args = "{\"path\":\"a.txt\"}" } }};
    const second = [_]api.Part{.{ .tool_call = .{ .id = "call_2", .name = "read", .args = "{\"path\":\"b.txt\"}" } }};
    const r1 = [_]api.Part{.{ .tool_result = .{ .id = "call_1", .output = "a" } }};
    const r2 = [_]api.Part{.{ .tool_result = .{ .id = "call_2", .output = "b" } }};
    const msgs = [_]api.Msg{
        .{ .role = .user, .parts = &user },
        .{ .role = .assistant, .parts = &first },
        .{ .role = .assistant, .parts = &second },
        .{ .role = .tool, .parts = &r1 },
        .{ .role = .tool, .parts = &r2 },
    };
    const body = try c.writeChatBody(alloc, .{ .model = "glm-5.3-flash", .msgs = &msgs }, .{});
    defer alloc.free(body);

    try t.expectEqual(@as(usize, 1), std.mem.count(u8, body, "\"role\":\"assistant\""));
    try t.expect(std.mem.indexOf(u8, body, "\"id\":\"call_1\"") != null);
    try t.expect(std.mem.indexOf(u8, body, "\"id\":\"call_2\"") != null);
    // Both calls answer from their own tool message, in order.
    try t.expect(std.mem.indexOf(u8, body, "\"role\":\"tool\",\"tool_call_id\":\"call_1\"") != null);
    try t.expect(std.mem.indexOf(u8, body, "\"role\":\"tool\",\"tool_call_id\":\"call_2\"") != null);
}

test "CACHE-6c a lone assistant message keeps its own shape" {
    const alloc = t.allocator;
    const user = [_]api.Part{.{ .text = "hi" }};
    const said = [_]api.Part{.{ .text = "hello" }};
    const called = [_]api.Part{.{ .tool_call = .{ .id = "c", .name = "read", .args = "{}" } }};
    const empty = [_]api.Part{.{ .text = "" }};
    // A turn that spoke only, a turn that called only, and the empty item the
    // loop appends when a response ends: each keeps the shape it had.
    const msgs = [_]api.Msg{
        .{ .role = .user, .parts = &user },
        .{ .role = .assistant, .parts = &said },
        .{ .role = .assistant, .parts = &called },
        .{ .role = .assistant, .parts = &empty },
    };
    const body = try c.writeChatBody(alloc, .{ .model = "m", .msgs = &msgs }, .{});
    defer alloc.free(body);
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, body, "\"role\":\"assistant\""));
    // Text and call together, and no empty assistant message behind them.
    try t.expect(std.mem.indexOf(u8, body, "\"role\":\"assistant\",\"content\":\"hello\",\"tool_calls\":") != null);
    try t.expectEqual(@as(usize, 0), std.mem.count(u8, body, "\"content\":\"\""));
}

test "CACHE-6d an assistant item that says nothing never reaches the wire" {
    const alloc = t.allocator;
    const user = [_]api.Part{.{ .text = "hi" }};
    const empty = [_]api.Part{.{ .text = "" }};
    const blank = [_]api.Part{.{ .text = "  \t \n " }};
    const said = [_]api.Part{.{ .text = "one" }};
    const other = [_]api.Part{.{ .text = "two" }};
    // pi's `convertMessages` (`convertAssistant`) returns null for an assistant
    // message with no content and no tool calls, and `convert` then `continue`s:
    // the item is dropped, not sent. The native history gets one such item per
    // response that ended without text, and they must not become messages.
    const msgs = [_]api.Msg{
        .{ .role = .user, .parts = &user },
        .{ .role = .assistant, .parts = &empty },
        .{ .role = .assistant, .parts = &blank },
        .{ .role = .assistant, .parts = &said },
        .{ .role = .user, .parts = &user },
        .{ .role = .assistant, .parts = &other },
    };
    const body = try c.writeChatBody(alloc, .{ .model = "m", .msgs = &msgs }, .{});
    defer alloc.free(body);
    // Two turns, both spoken: two assistant messages, in order. The empty and
    // the whitespace-only items are gone.
    try t.expectEqual(@as(usize, 2), std.mem.count(u8, body, "\"role\":\"assistant\""));
    try t.expect(std.mem.indexOf(u8, body, "\"role\":\"assistant\",\"content\":\"one\"") != null);
    try t.expect(std.mem.indexOf(u8, body, "\"role\":\"assistant\",\"content\":\"two\"") != null);
    try t.expectEqual(@as(usize, 0), std.mem.count(u8, body, "\"content\":\"\""));
    try t.expect(std.mem.indexOf(u8, body, "  \\t ") == null);
}
