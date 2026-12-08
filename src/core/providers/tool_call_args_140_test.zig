//! PI140-P32: `parseToolCallArguments` in every decoder.
//!
//! pi-ai 1.4.0 parses a *finished* tool call with `parseToolCallArguments`
//! (`utils/json-parse.js`), not with the partial parser the streaming deltas
//! use: once the call is done, text that is not a JSON object is malformed
//! arguments, and the call settles as `{}` plus an `argumentsError` that
//! carries the reason and the text the model sent. `validateToolArguments`
//! (`utils/validation.js`) then reports it as
//! `Invalid arguments for tool "<name>": <argumentsError>`.
//!
//! The sites, from pi's own source:
//!   * `openai-completions.js:261`      `Object.assign(block, parseToolCallArguments(block.partialArgs))`
//!   * `openai-responses-shared.js:676` `Object.assign(slot.block, parseToolCallArguments(item.arguments || slot.block.partialJson))`
//!   * `anthropic-messages.js:628`      `Object.assign(block, parseToolCallArguments(block.partialJson))`
//!   * `openai-codex-responses.js`      the same `openai-responses-shared` path
//!   * `google-generative-ai.js:147`    `arguments: part.functionCall.args ?? {}` — Google
//!     sends the arguments already parsed, so there is no text to parse there.
//!
//! `mistral-conversations.js:588` and `bedrock-converse-stream.js:573` call it
//! too; pz has no client for those dialects yet (P-24).
const std = @import("std");
const testing = std.testing;

const providers = @import("api.zig");
const hc = @import("http_client.zig");
const anthropic = @import("anthropic.zig");
const google = @import("google.zig");
const openai = @import("openai.zig");
const openai_compat = @import("openai_compat.zig");
const codex = @import("codex.zig");
const loop = @import("../loop.zig");
const tools = @import("../tools.zig");

const Allocator = std.mem.Allocator;

/// The two argument texts every text decoder is fed: a JSON object, and text
/// that is not one (a truncated object, which `repairJson` cannot rescue).
const strict_args = "{\"path\":\"a.txt\"}";
const nonstrict_args = "{\"path\":\"a.tx";

fn jsonQuote(a: Allocator, raw: []const u8) ![]u8 {
    return std.json.Stringify.valueAlloc(a, raw, .{});
}

fn expectSettled(call: providers.ToolCall, raw: []const u8) !void {
    if (std.json.parseFromSlice(std.json.Value, testing.allocator, raw, .{})) |parsed| {
        defer parsed.deinit();
        if (parsed.value == .object) {
            try testing.expectEqualStrings(raw, call.args);
            try testing.expect(call.arguments_error == null);
            return;
        }
    } else |_| {}
    // pi: `arguments = {}` and an `argumentsError` naming the text it got.
    try testing.expectEqualStrings("{}", call.args);
    const message = call.arguments_error orelse return error.MissingArgumentsError;
    try testing.expect(std.mem.endsWith(u8, message, raw));
    try testing.expect(std.mem.indexOf(u8, message, "\n\nReceived arguments:\n") != null);
}

// ── one driver per decoder ─────────────────────────────────────────────

/// `openai-completions`, the Pi-profile decoder.
fn chatPi(a: Allocator, raw: []const u8) !providers.ToolCall {
    var decoder = openai_compat.PiDecoder.init(a, true);
    defer decoder.deinit();
    const quoted = try jsonQuote(a, raw);
    defer a.free(quoted);
    const chunk = try std.fmt.allocPrint(
        a,
        "{{\"choices\":[{{\"delta\":{{\"tool_calls\":[{{\"index\":0,\"id\":\"c1\",\"function\":{{\"name\":\"read\",\"arguments\":{s}}}}}]}},\"finish_reason\":\"tool_calls\"}}]}}",
        .{quoted},
    );
    defer a.free(chunk);
    try decoder.feedData(chunk);
    try decoder.finish();
    while (decoder.next()) |ev| {
        if (ev == .tool_call) return ev.tool_call.clone(a);
    }
    return error.MissingToolCall;
}

/// `openai-completions`, pz's native decoder (the same dialect, the same rule).
fn chatNative(a: Allocator, raw: []const u8) !providers.ToolCall {
    var stream = openai_compat.testChatStream();
    defer stream.arena.deinit();
    defer stream.ext.tool_calls.deinit(a);
    defer stream.queue.deinit(a);
    const quoted = try jsonQuote(a, raw);
    defer a.free(quoted);
    const chunk = try std.fmt.allocPrint(
        a,
        "{{\"choices\":[{{\"delta\":{{\"tool_calls\":[{{\"index\":0,\"id\":\"c1\",\"function\":{{\"name\":\"read\",\"arguments\":{s}}}}}]}},\"finish_reason\":\"tool_calls\"}}]}}",
        .{quoted},
    );
    defer a.free(chunk);
    const ev = (try openai_compat.testChatParse(&stream, chunk)) orelse return error.MissingToolCall;
    if (ev != .tool_call) return error.MissingToolCall;
    return ev.tool_call.clone(a);
}

/// `anthropic-messages`.
fn anthropicCall(a: Allocator, raw: []const u8) !providers.ToolCall {
    var stream = hc.testStream(anthropic.Cfg);
    defer stream.arena.deinit();
    defer stream.ext.tool_id.deinit(a);
    defer stream.tool_name.deinit(a);
    defer stream.tool_args.deinit(a);
    _ = try hc.testParse(anthropic.Cfg, &stream, "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"t1\",\"name\":\"read\"}}");
    const quoted = try jsonQuote(a, raw);
    defer a.free(quoted);
    if (raw.len > 0) {
        const delta = try std.fmt.allocPrint(
            a,
            "{{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{{\"type\":\"input_json_delta\",\"partial_json\":{s}}}}}",
            .{quoted},
        );
        defer a.free(delta);
        _ = try hc.testParse(anthropic.Cfg, &stream, delta);
    }
    const ev = (try hc.testParse(anthropic.Cfg, &stream, "{\"type\":\"content_block_stop\",\"index\":0}")) orelse return error.MissingToolCall;
    if (ev != .tool_call) return error.MissingToolCall;
    return ev.tool_call.clone(a);
}

/// `openai-responses`.
fn responsesCall(a: Allocator, raw: []const u8) !providers.ToolCall {
    var stream = hc.testStream(openai.Cfg);
    defer stream.arena.deinit();
    defer stream.ext.tool_call_id.deinit(a);
    defer stream.tool_name.deinit(a);
    defer stream.tool_args.deinit(a);
    _ = try hc.testParse(openai.Cfg, &stream, "{\"type\":\"response.output_item.added\",\"item\":{\"type\":\"function_call\",\"call_id\":\"call-1\",\"name\":\"read\"}}");
    const quoted = try jsonQuote(a, raw);
    defer a.free(quoted);
    if (raw.len > 0) {
        const delta = try std.fmt.allocPrint(
            a,
            "{{\"type\":\"response.function_call_arguments.done\",\"arguments\":{s}}}",
            .{quoted},
        );
        defer a.free(delta);
        _ = try hc.testParse(openai.Cfg, &stream, delta);
    }
    const ev = (try hc.testParse(openai.Cfg, &stream, "{\"type\":\"response.output_item.done\",\"item\":{\"type\":\"function_call\",\"call_id\":\"call-1\",\"name\":\"read\"}}")) orelse return error.MissingToolCall;
    if (ev != .tool_call) return error.MissingToolCall;
    return ev.tool_call.clone(a);
}

/// `openai-codex-responses` (pi's `openai-responses-shared` stream).
fn codexCall(a: Allocator, raw: []const u8) !providers.ToolCall {
    var decoder = codex.Decoder.init(a);
    defer decoder.deinit();
    _ = try decoder.feed("{\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"id\":\"fc_1\",\"call_id\":\"call_1\",\"name\":\"read\"}}");
    const quoted = try jsonQuote(a, raw);
    defer a.free(quoted);
    if (raw.len > 0) {
        const delta = try std.fmt.allocPrint(
            a,
            "{{\"type\":\"response.function_call_arguments.delta\",\"output_index\":0,\"delta\":{s}}}",
            .{quoted},
        );
        defer a.free(delta);
        _ = try decoder.feed(delta);
    }
    const decoded = try decoder.feed("{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"id\":\"fc_1\",\"call_id\":\"call_1\",\"name\":\"read\"}}");
    if (decoded != .tool_call) return error.MissingToolCall;
    return decoded.tool_call.clone(a);
}

/// `google-generative-ai`: the arguments arrive already parsed, so the object
/// the model sent is what the call settles with (`arguments: args ?? {}`).
fn googleCall(a: Allocator, args_json: []const u8) !providers.ToolCall {
    var stream = hc.testStream(google.Cfg);
    defer stream.arena.deinit();
    const chunk = try std.fmt.allocPrint(
        a,
        "{{\"candidates\":[{{\"content\":{{\"parts\":[{{\"functionCall\":{{\"name\":\"read\",\"args\":{s}}}}}]}}}}]}}",
        .{args_json},
    );
    defer a.free(chunk);
    const ev = (try hc.testParse(google.Cfg, &stream, chunk)) orelse return error.MissingToolCall;
    if (ev != .tool_call) return error.MissingToolCall;
    return ev.tool_call.clone(a);
}

/// The loop's tool dispatch: `validateToolArguments` fails the call before it
/// runs, with pi's message.
const ToolSink = struct {
    mode_sink: loop.ModeSink = .{ .vt = &loop.ModeSink.Bind(@This(), @This().push).vt },

    fn push(_: *@This(), _: loop.ModeEv) !void {}
};

test "PI140-P32-parse-tool-call-arguments" {
    const a = testing.allocator;

    // Every text decoder: the strict text settles as its own JSON projection
    // with no error, and the non-strict text settles as `{}` + an error.
    for ([_]struct {
        name: []const u8,
        run: *const fn (Allocator, []const u8) anyerror!providers.ToolCall,
    }{
        .{ .name = "openai-completions (pi)", .run = chatPi },
        .{ .name = "openai-completions (native)", .run = chatNative },
        .{ .name = "anthropic-messages", .run = anthropicCall },
        .{ .name = "openai-responses", .run = responsesCall },
        .{ .name = "openai-codex-responses", .run = codexCall },
    }) |decoder| {
        const strict = try decoder.run(a, strict_args);
        defer strict.deinit(a);
        try testing.expectEqualStrings("read", strict.name);
        try expectSettled(strict, strict_args);

        const loose = try decoder.run(a, nonstrict_args);
        defer loose.deinit(a);
        try testing.expectEqualStrings("read", loose.name);
        try expectSettled(loose, nonstrict_args);
        // The reason is pi's message, not V8's wording.
        try testing.expect(std.mem.startsWith(u8, loose.arguments_error.?, "UnexpectedEndOfInput"));
    }

    // A call that streamed no arguments is `{}` with no error at all.
    for ([_]struct {
        name: []const u8,
        run: *const fn (Allocator, []const u8) anyerror!providers.ToolCall,
    }{
        .{ .name = "openai-completions (pi)", .run = chatPi },
        .{ .name = "openai-completions (native)", .run = chatNative },
        .{ .name = "anthropic-messages", .run = anthropicCall },
        .{ .name = "openai-responses", .run = responsesCall },
        .{ .name = "openai-codex-responses", .run = codexCall },
    }) |decoder| {
        const empty = try decoder.run(a, "");
        defer empty.deinit(a);
        try testing.expectEqualStrings("{}", empty.args);
        try testing.expect(empty.arguments_error == null);
    }

    // google-generative-ai: the arguments are already a JSON object.
    {
        const call = try googleCall(a, "{\"path\":\"a.txt\"}");
        defer call.deinit(a);
        try testing.expectEqualStrings("read", call.name);
        try testing.expectEqualStrings("{\"path\":\"a.txt\"}", call.args);
        try testing.expect(call.arguments_error == null);
    }

    // The loop's validation message names the tool, as `validation.js` does.
    {
        const entries = [_]tools.Entry{.{
            .name = "read",
            .kind = .read,
            .dispatch = undefined,
            .spec = .{ .kind = .read, .desc = "test", .params = &.{}, .out = .{ .max_bytes = 100, .stream = false }, .timeout_ms = 0, .destructive = false },
        }};
        var sink: ToolSink = .{};
        const loose = try anthropicCall(a, nonstrict_args);
        defer loose.deinit(a);
        const result = try loop.runTool(.{
            .alloc = a,
            .sid = "p32",
            .prompt = "test",
            .model = "test",
            .provider = undefined,
            .store = undefined,
            .reg = tools.Registry.init(&entries),
            .mode = &sink.mode_sink,
        }, loose);
        defer a.free(result.id);
        defer a.free(result.output);
        defer if (result.details_json) |d| a.free(d);
        try testing.expect(result.is_err);
        try testing.expect(std.mem.startsWith(u8, result.output, "Invalid arguments for tool \"read\": "));
        try testing.expect(std.mem.endsWith(u8, result.output, nonstrict_args));
    }
}
