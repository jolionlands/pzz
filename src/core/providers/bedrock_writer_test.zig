//! P-26 acceptance: the `bedrock-converse-stream` request body.
//!
//! The writer is a port of pi-ai 1.4.0 `dist/api/bedrock-converse-stream.js`
//! (`stream`'s `commandInput`, i.e. the Converse command the AWS SDK serialises)
//! over pz's provider `Request`. Each case below builds the request the loop
//! builds - a leading `.system` message holding the Pi 1.4.0 sections, one
//! `.user` turn, assistant turns carrying their `PiAssistant` snapshot, and one
//! `.tool` message per result - resolves a `Spec` through the same models.json
//! path a Pi profile takes, and asserts the body pi writes.
//!
//! The cases the package's acceptance names: `inferenceConfig.maxTokens` is the
//! Claude model's own, a `cachePoint` carries `ttl:"one_hour"` under long
//! retention, adaptive thinking carries
//! `thinking.block_binding.prefix_mismatch_behavior = "drop_block"` and the
//! `thinking-binding-controls-2026-08-01` beta for the models that accept it
//! (and neither for an older one), and the leading system message is removed
//! from the message list and replayed as the `system` block.
const std = @import("std");
const testing = std.testing;
const api = @import("api.zig");
const models_json = @import("models_json.zig");
const bedrock = @import("bedrock.zig");
const prov = @import("../providers.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;

/// One provider of the dialect, with a Claude model of each thinking generation
/// and one non-Claude model.
const models_json_text =
    \\{"providers":{"amazon-bedrock":{
    \\  "baseUrl":"https://bedrock-runtime.us-east-1.amazonaws.com",
    \\  "api":"bedrock-converse-stream",
    \\  "models":[
    \\    {"id":"anthropic.claude-opus-4-7-v1:0","name":"Claude Opus 4.7","reasoning":true,"input":["text","image"],"contextWindow":200000,"maxTokens":64000},
    \\    {"id":"anthropic.claude-sonnet-4-6-v1:0","name":"Claude Sonnet 4.6","reasoning":true,"input":["text","image"],"contextWindow":200000,"maxTokens":64000},
    \\    {"id":"anthropic.claude-3-5-sonnet-20241022-v2:0","reasoning":true,"input":["text","image"],"contextWindow":200000,"maxTokens":8192},
    \\    {"id":"amazon.nova-pro-v1:0","reasoning":false,"input":["text","image"],"contextWindow":300000,"maxTokens":5000}
    \\  ]}}}
;

fn specFor(a: Allocator, model_id: []const u8) !bedrock.Spec {
    var cfg = try models_json.parse(a, models_json_text);
    const provider = cfg.get("amazon-bedrock") orelse return error.TestUnexpectedResult;
    const target = (try models_json.resolveModelTarget(a, provider, model_id)) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(models_json.Api.bedrock_converse_stream, target.api);
    return bedrock.specFromTarget("amazon-bedrock", model_id, target);
}

fn bodyOf(a: Allocator, req: api.Request, spec: *const bedrock.Spec) !ObjectMap {
    const body = try bedrock.writeBody(a, req, spec);
    const parsed = try std.json.parseFromSliceLeaky(Value, a, body, .{});
    return parsed.object;
}

fn field(o: ObjectMap, key: []const u8) Value {
    return o.get(key) orelse @panic("missing field");
}

fn objOf(o: ObjectMap, key: []const u8) ObjectMap {
    return switch (field(o, key)) {
        .object => |m| m,
        else => @panic("not an object"),
    };
}

fn arrOf(o: ObjectMap, key: []const u8) []Value {
    return switch (field(o, key)) {
        .array => |arr| arr.items,
        else => @panic("not an array"),
    };
}

fn intOf(o: ObjectMap, key: []const u8) i64 {
    return switch (field(o, key)) {
        .integer => |i| i,
        else => @panic("not an integer"),
    };
}

fn strOf(o: ObjectMap, key: []const u8) []const u8 {
    return switch (field(o, key)) {
        .string => |s| s,
        else => @panic("not a string"),
    };
}

fn has(o: ObjectMap, key: []const u8) bool {
    return o.get(key) != null;
}

/// The prompt the loop sends: the Pi 1.4.0 sections ride on the system message.
fn promptMessages() [2]api.Msg {
    return .{
        .{ .role = .system, .parts = &.{.{ .text = "You are pz." }}, .sections = &.{.{ .name = "rules", .text = "Be terse." }} },
        .{ .role = .user, .parts = &.{.{ .text = "hello" }} },
    };
}

fn cachePointOf(blocks: []const Value) ObjectMap {
    for (blocks) |block| {
        switch (block) {
            .object => |o| if (o.get("cachePoint")) |cp| return cp.object,
            else => {},
        }
    }
    @panic("no cachePoint");
}

fn hasCachePoint(blocks: []const Value) bool {
    for (blocks) |block| {
        switch (block) {
            .object => |o| if (o.get("cachePoint") != null) return true,
            else => {},
        }
    }
    return false;
}

test "PI140-P26-bedrock-writer: the converse body is pi-ai 1.4.0's shape" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // ── A current Claude model, long retention, reasoning "high" ────────
    {
        var spec = try specFor(a, "anthropic.claude-opus-4-7-v1:0");
        const msgs = promptMessages();
        const req: api.Request = .{
            .model = "anthropic.claude-opus-4-7-v1:0",
            .provider = "amazon-bedrock",
            .msgs = &msgs,
            .opts = .{ .thinking = .budget, .thinking_budget = 32768 },
            .session_id = "sess-p26",
            .cache_long = true,
        };
        const body = try bodyOf(a, req, &spec);

        // `option.maxTokens ?? model.maxTokens` for a Claude model: the model's own.
        const inference = objOf(body, "inferenceConfig");
        try testing.expectEqual(@as(i64, 64000), intOf(inference, "maxTokens"));

        // The leading system message is gone from `messages` and comes back as
        // the `system` blocks: the rendered prompt, then the cache point.
        for (arrOf(body, "messages")) |msg| {
            try testing.expect(!std.mem.eql(u8, strOf(msg.object, "role"), "system"));
        }
        const system = arrOf(body, "system");
        try testing.expectEqual(@as(usize, 2), system.len);
        try testing.expectEqualStrings("You are pz.\n\nBe terse.", strOf(system[0].object, "text"));
        const head_cache = cachePointOf(system);
        try testing.expectEqualStrings("default", strOf(head_cache, "type"));
        try testing.expectEqualStrings("one_hour", strOf(head_cache, "ttl"));

        // The user turn, and the same cache point on the last user message.
        const messages = arrOf(body, "messages");
        try testing.expectEqual(@as(usize, 1), messages.len);
        try testing.expectEqualStrings("user", strOf(messages[0].object, "role"));
        try testing.expectEqualStrings("hello", strOf(arrOf(messages[0].object, "content")[0].object, "text"));
        const tail_cache = cachePointOf(arrOf(messages[0].object, "content"));
        try testing.expectEqualStrings("one_hour", strOf(tail_cache, "ttl"));

        // Adaptive thinking with the block binding gate open.
        const extra = objOf(body, "additionalModelRequestFields");
        const thinking = objOf(extra, "thinking");
        try testing.expectEqualStrings("adaptive", strOf(thinking, "type"));
        try testing.expectEqualStrings("summarized", strOf(thinking, "display"));
        try testing.expectEqualStrings("drop_block", strOf(objOf(thinking, "block_binding"), "prefix_mismatch_behavior"));
        try testing.expectEqualStrings("high", strOf(objOf(extra, "output_config"), "effort"));
        const beta = arrOf(extra, "anthropic_beta");
        try testing.expectEqual(@as(usize, 1), beta.len);
        try testing.expectEqualStrings("thinking-binding-controls-2026-08-01", beta[0].string);
    }

    // ── Sonnet 4.6: adaptive thinking, but no block binding ────────────
    {
        var spec = try specFor(a, "anthropic.claude-sonnet-4-6-v1:0");
        const msgs = promptMessages();
        const req: api.Request = .{
            .model = "anthropic.claude-sonnet-4-6-v1:0",
            .provider = "amazon-bedrock",
            .msgs = &msgs,
            .opts = .{ .thinking = .budget, .thinking_budget = 10240 },
        };
        const body = try bodyOf(a, req, &spec);
        const extra = objOf(body, "additionalModelRequestFields");
        const thinking = objOf(extra, "thinking");
        try testing.expectEqualStrings("adaptive", strOf(thinking, "type"));
        // Opus 4.6 and Sonnet 4.6 reject `thinking.adaptive.block_binding`.
        try testing.expect(!has(thinking, "block_binding"));
        try testing.expectEqualStrings("medium", strOf(objOf(extra, "output_config"), "effort"));
        // Adaptive without the binding asks for no beta at all: pi only adds the
        // interleaved-thinking one to a token-budget turn.
        try testing.expect(!has(extra, "anthropic_beta"));

        // Short retention: the cache point carries no ttl.
        const head_cache = cachePointOf(arrOf(body, "system"));
        try testing.expect(!has(head_cache, "ttl"));
    }

    // ── An older Claude model: a token budget, no binding ─────────────
    {
        var spec = try specFor(a, "anthropic.claude-3-5-sonnet-20241022-v2:0");
        const msgs = promptMessages();
        const req: api.Request = .{
            .model = "anthropic.claude-3-5-sonnet-20241022-v2:0",
            .provider = "amazon-bedrock",
            .msgs = &msgs,
            .opts = .{ .thinking = .budget, .thinking_budget = 32768 },
        };
        const body = try bodyOf(a, req, &spec);
        const extra = objOf(body, "additionalModelRequestFields");
        const thinking = objOf(extra, "thinking");
        try testing.expectEqualStrings("enabled", strOf(thinking, "type"));
        try testing.expectEqual(@as(i64, 16384), intOf(thinking, "budget_tokens"));
        try testing.expectEqualStrings("summarized", strOf(thinking, "display"));
        try testing.expect(!has(thinking, "block_binding"));
        try testing.expect(!has(extra, "output_config"));
        try testing.expectEqualStrings("interleaved-thinking-2025-05-14", arrOf(extra, "anthropic_beta")[0].string);
    }

    // ── A non-Claude model: no cache point, no model reply length ─────
    {
        var spec = try specFor(a, "amazon.nova-pro-v1:0");
        const msgs = promptMessages();
        const req: api.Request = .{
            .model = "amazon.nova-pro-v1:0",
            .provider = "amazon-bedrock",
            .msgs = &msgs,
            .opts = .{ .thinking = .off },
            .cache_long = true,
        };
        const body = try bodyOf(a, req, &spec);
        // `isAnthropicClaudeModel` is false, so no model length and no cache point.
        try testing.expect(!has(objOf(body, "inferenceConfig"), "maxTokens"));
        const system = arrOf(body, "system");
        try testing.expectEqual(@as(usize, 1), system.len);
        try testing.expect(!hasCachePoint(system));
        try testing.expect(!hasCachePoint(arrOf(arrOf(body, "messages")[0].object, "content")));
        // No reasoning turn: no `additionalModelRequestFields` at all.
        try testing.expect(!has(body, "additionalModelRequestFields"));

        // The caller's own reply length is written for any model.
        const with_max: api.Request = .{ .model = req.model, .provider = req.provider, .msgs = &msgs, .opts = .{ .thinking = .off, .max_out = 1234, .temp = 0.2 } };
        const scaled = try bodyOf(a, with_max, &spec);
        const inference = objOf(scaled, "inferenceConfig");
        try testing.expectEqual(@as(i64, 1234), intOf(inference, "maxTokens"));
        try testing.expectEqual(@as(f64, 0.2), switch (field(inference, "temperature")) {
            .float => |f| f,
            .integer => |i| @as(f64, @floatFromInt(i)),
            else => @panic("temperature is not a number"),
        });
    }

    // ── Retention "none": no cache point anywhere ─────────────────────
    {
        var spec = try specFor(a, "anthropic.claude-opus-4-7-v1:0");
        const msgs = promptMessages();
        const req: api.Request = .{
            .model = "anthropic.claude-opus-4-7-v1:0",
            .provider = "amazon-bedrock",
            .msgs = &msgs,
            .opts = .{ .thinking = .off },
            .cache_none = true,
        };
        const body = try bodyOf(a, req, &spec);
        try testing.expect(!hasCachePoint(arrOf(body, "system")));
        try testing.expect(!hasCachePoint(arrOf(arrOf(body, "messages")[0].object, "content")));
    }
}

test "PI140-P26-bedrock-writer: a tool turn is a toolConfig and grouped tool results" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var spec = try specFor(a, "anthropic.claude-opus-4-7-v1:0");
    const tools = [_]api.Tool{.{ .name = "bash", .desc = "Run a command", .schema = "{\"type\":\"object\",\"properties\":{\"command\":{\"type\":\"string\"}}}" }};
    // A turn from another provider: pi normalises its tool-call ids with Bedrock's
    // own `normalizeToolCallId` before replaying it.
    const call = api.PiAssistant{
        .api = "openai-codex-responses",
        .provider = "openai-codex",
        .model = "gpt-5.2",
        .content = &.{.{
            .tool_call = .{ .call = .{
                .id = "toolu.1|x",
                .name = "bash",
                .args = "{\"command\":\"ls\",\"\":\"dropped\"}",
            } },
        }},
        .stop_reason = .tool,
    };
    const msgs = [_]api.Msg{
        .{ .role = .system, .parts = &.{.{ .text = "You are pz." }} },
        .{ .role = .user, .parts = &.{.{ .text = "list" }} },
        .{ .role = .assistant, .parts = &.{}, .pi_assistant = &call, .turn = 1 },
        .{ .role = .tool, .parts = &.{.{ .tool_result = .{ .id = "toolu.1|x", .output = "a.txt" } }} },
        .{ .role = .tool, .parts = &.{.{ .tool_result = .{ .id = "toolu.2", .output = "boom", .is_err = true }} } },
    };
    const req: api.Request = .{
        .model = "anthropic.claude-opus-4-7-v1:0",
        .provider = "amazon-bedrock",
        .msgs = &msgs,
        .tools = &tools,
        .opts = .{ .thinking = .off },
    };
    const body = try bodyOf(a, req, &spec);

    // The tools ride in `toolConfig.tools[].toolSpec`.
    const tool_spec = objOf(arrOf(objOf(body, "toolConfig"), "tools")[0].object, "toolSpec");
    try testing.expectEqualStrings("bash", strOf(tool_spec, "name"));
    try testing.expectEqualStrings("Run a command", strOf(tool_spec, "description"));
    const schema = objOf(tool_spec, "inputSchema");
    try testing.expectEqualStrings("object", strOf(objOf(schema, "json"), "type"));

    const messages = arrOf(body, "messages");
    try testing.expectEqual(@as(usize, 3), messages.len);
    // The assistant turn: a `toolUse` block whose id is the Bedrock-sanitised
    // tool-call id and whose input lost the empty key.
    const use = objOf(arrOf(messages[1].object, "content")[0].object, "toolUse");
    try testing.expectEqualStrings("toolu_1_x", strOf(use, "toolUseId"));
    try testing.expectEqualStrings("bash", strOf(use, "name"));
    const input = objOf(use, "input");
    try testing.expectEqualStrings("ls", strOf(input, "command"));
    try testing.expect(!has(input, ""));
    // Both results are one user message, in Bedrock's `toolResult` blocks, and
    // the trailing cache point follows them (pi patches the last user message).
    try testing.expectEqualStrings("user", strOf(messages[2].object, "role"));
    const results = arrOf(messages[2].object, "content");
    try testing.expectEqual(@as(usize, 3), results.len);
    try testing.expect(hasCachePoint(results));
    const first = objOf(results[0].object, "toolResult");
    try testing.expectEqualStrings("toolu_1_x", strOf(first, "toolUseId"));
    try testing.expectEqualStrings("success", strOf(first, "status"));
    const second = objOf(results[1].object, "toolResult");
    try testing.expectEqualStrings("toolu.2", strOf(second, "toolUseId"));
    try testing.expectEqualStrings("error", strOf(second, "status"));
    try testing.expectEqualStrings("boom", strOf(arrOf(second, "content")[0].object, "text"));
}

test "PI140-P26-bedrock-gate: a Pi profile naming the dialect builds pi's request" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    defer models_json.refused_dialect = null;

    // The registry row names this module, and the gate admits the dialect.
    var rowed = false;
    for (models_json.dialects) |dialect| {
        if (dialect.api != .bedrock_converse_stream) continue;
        rowed = true;
        try testing.expectEqualStrings("bedrock", dialect.writer.?);
    }
    try testing.expect(rowed);
    try testing.expect(@hasDecl(prov, "bedrock"));
    try models_json.Api.bedrock_converse_stream.requirePi();
    try testing.expect(models_json.Api.bedrock_converse_stream.hasPiWriter());
    try testing.expectEqualStrings("bedrock-converse-stream", models_json.Api.bedrock_converse_stream.dialectId());

    // The chat gate is not "has a writer": `openai-responses` has one (P-20)
    // and is admitted, while a classifier dialect is refused although its
    // writer landed too, because pi has no chat provider for it.
    try models_json.Api.openai_responses.requirePi();
    try testing.expectError(error.PiDialectNotPorted, models_json.Api.openai_decisions.requirePi());
    try testing.expectEqualStrings("openai-decisions", models_json.lastRefusedDialect().?);
    try testing.expectEqualStrings(
        "No API provider registered for api: openai-decisions",
        try models_json.piRefusalMessage(a, "openai-decisions"),
    );
    models_json.refused_dialect = null;

    // A Pi profile that names the dialect resolves the model and writes the body.
    var cfg = try models_json.parse(a, models_json_text);
    const provider = cfg.get("amazon-bedrock") orelse return error.TestUnexpectedResult;
    const target = (try models_json.resolveModelTarget(a, provider, "anthropic.claude-opus-4-7-v1:0")) orelse return error.TestUnexpectedResult;
    try target.api.requirePi();
    var spec = bedrock.specFromTarget("amazon-bedrock", "anthropic.claude-opus-4-7-v1:0", target);
    const msgs = promptMessages();
    const body = try bedrock.writeBody(a, .{
        .model = "anthropic.claude-opus-4-7-v1:0",
        .provider = "amazon-bedrock",
        .msgs = &msgs,
        .opts = .{ .thinking = .off },
        .pi_profile = true,
    }, &spec);
    const parsed = try std.json.parseFromSliceLeaky(Value, a, body, .{});
    // The model id is the path label, not a body member, and the body carries
    // the prompt, the message list and the inference config.
    try testing.expect(parsed.object.get("modelId") == null);
    try testing.expectEqualStrings(
        "/model/anthropic.claude-opus-4-7-v1%3A0/converse-stream",
        try bedrock.conversePath(a, "anthropic.claude-opus-4-7-v1:0"),
    );
    try testing.expectEqualStrings(
        "/model/arn%3Aaws%3Abedrock%3Aus-east-1%3A111111111111%3Ainference-profile%2Fabc/converse-stream",
        try bedrock.conversePath(a, "arn:aws:bedrock:us-east-1:111111111111:inference-profile/abc"),
    );
    try testing.expect(objOf(parsed.object, "inferenceConfig").get("maxTokens") != null);
    try testing.expectEqualStrings("user", strOf(arrOf(parsed.object, "messages")[0].object, "role"));
}

test "PI140-P26-bedrock-stream-shape: the converse stop reasons map the way pi maps them" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // pi's `mapStopReason`, over the `StopReason` values Bedrock reports.
    try testing.expectEqual(api.StopReason.done, (try bedrock.mapStopReason(a, "end_turn")).stop_reason);
    try testing.expectEqual(api.StopReason.done, (try bedrock.mapStopReason(a, "stop_sequence")).stop_reason);
    try testing.expectEqual(api.StopReason.max_out, (try bedrock.mapStopReason(a, "max_tokens")).stop_reason);
    try testing.expectEqual(api.StopReason.max_out, (try bedrock.mapStopReason(a, "model_context_window_exceeded")).stop_reason);
    try testing.expectEqual(api.StopReason.tool, (try bedrock.mapStopReason(a, "tool_use")).stop_reason);
    const failed = try bedrock.mapStopReason(a, "guardrail_intervened");
    try testing.expectEqual(api.StopReason.err, failed.stop_reason);
    try testing.expectEqualStrings("Provider stopped with: guardrail_intervened", failed.message.?);
    // An absent reason carries no message at all.
    const none = try bedrock.mapStopReason(a, "");
    try testing.expectEqual(api.StopReason.err, none.stop_reason);
    try testing.expect(none.message == null);
}
