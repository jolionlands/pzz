//! pi-ai 1.4.0 `resolveSamplingParams` (`dist/api/simple-options.js`):
//! `{...model.samplingParams, ...model.samplingParamsByThinkingLevel?.[clampThinkingLevel(model, level)], ...requestParams}`
//! assigned last onto the body (`Object.assign(params, samplingParams)`, openai-completions.js:752).
const std = @import("std");
const testing = std.testing;
const providers = @import("api.zig");
const models_json = @import("models_json.zig");
const pi_wire = @import("pi_wire.zig");

const models =
    \\{"providers":{"p":{"baseUrl":"http://127.0.0.1:1/v1","api":"openai-completions","models":[
    \\ {"id":"r","reasoning":true,
    \\  "samplingParams":{"temperature":0.5,"top_p":0.9},
    \\  "samplingParamsByThinkingLevel":{"off":{"top_k":5},"high":{"temperature":0.2,"min_p":0.1}}},
    \\ {"id":"plain","samplingParams":{"temperature":0.5},
    \\  "samplingParamsByThinkingLevel":{"off":{"top_k":7},"high":{"top_k":99}}}]}}}
;

fn body(a: std.mem.Allocator, cfg: models_json.Config, id: []const u8, opts: providers.Opts) ![]u8 {
    const target = (try models_json.resolveModelTarget(a, cfg.get("p").?, id)).?;
    const wire = try pi_wire.resolve(a, pi_wire.specFromTarget("p", id, target));
    const msgs = [_]providers.Msg{.{ .role = .user, .parts = &.{.{ .text = "hi" }} }};
    return pi_wire.writeBody(a, .{ .model = id, .msgs = &msgs, .opts = opts }, &wire);
}

test "C14 samplingParamsByThinkingLevel merges over samplingParams at the clamped level" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cfg = try models_json.parse(a, models);
    // high: {temperature:.5,top_p:.9} <- {temperature:.2,min_p:.1}
    const high = try body(a, cfg, "r", .{ .thinking = .budget, .thinking_budget = 32768 });
    defer a.free(high);
    try testing.expect(std.mem.indexOf(u8, high, "\"temperature\":0.2") != null);
    try testing.expect(std.mem.indexOf(u8, high, "\"top_p\":0.9") != null);
    try testing.expect(std.mem.indexOf(u8, high, "\"min_p\":0.1") != null);
    try testing.expect(std.mem.indexOf(u8, high, "top_k") == null);
    // off (`options.reasoning ?? "off"`)
    const off = try body(a, cfg, "r", .{ .thinking = .off });
    defer a.free(off);
    try testing.expect(std.mem.indexOf(u8, off, "\"temperature\":0.5") != null);
    try testing.expect(std.mem.indexOf(u8, off, "\"top_k\":5") != null);
    try testing.expect(std.mem.indexOf(u8, off, "min_p") == null);
    // a level with no entry: only samplingParams
    const low = try body(a, cfg, "r", .{ .thinking = .budget, .thinking_budget = 4096 });
    defer a.free(low);
    try testing.expect(std.mem.indexOf(u8, low, "\"temperature\":0.5") != null);
    try testing.expect(std.mem.indexOf(u8, low, "top_k") == null);
    // clampThinkingLevel: a non-reasoning model is clamped to off, so the off entry applies
    const plain = try body(a, cfg, "plain", .{ .thinking = .budget, .thinking_budget = 32768 });
    defer a.free(plain);
    try testing.expect(std.mem.indexOf(u8, plain, "\"top_k\":7") != null);
    try testing.expect(std.mem.indexOf(u8, plain, "99") == null);
}

// C.1.7: pi-ai 1.4.0 removed deferredToolsMode/supportsToolReferences
// (utils/deferred-tools.js is gone); the key is ignored, the request identical.
test "C17 deferredToolsMode compat key does not change the Pi 1.4.0 request" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const with = "{\"providers\":{\"p\":{\"baseUrl\":\"http://127.0.0.1:1/v1\",\"api\":\"openai-completions\",\"compat\":{\"deferredToolsMode\":\"kimi\",\"supportsToolReferences\":true},\"models\":[{\"id\":\"m\"}]}}}";
    const without = "{\"providers\":{\"p\":{\"baseUrl\":\"http://127.0.0.1:1/v1\",\"api\":\"openai-completions\",\"models\":[{\"id\":\"m\"}]}}}";
    const b1 = try body(a, try models_json.parse(a, with), "m", .{});
    const b2 = try body(a, try models_json.parse(a, without), "m", .{});
    try testing.expectEqualStrings(b2, b1);
    try testing.expect(std.mem.indexOf(u8, b1, "tool_reference") == null);
    try testing.expect(std.mem.indexOf(u8, b1, "defer_loading") == null);
}

test "C14 modelOverrides merge samplingParamsByThinkingLevel per level" {
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const base = [_]models_json.LevelSamplingParams{.{ .level = "high", .params = &.{
        .{ .key = "a", .value = .{ .integer = 1 } },
        .{ .key = "b", .value = .{ .integer = 2 } },
    } }};
    const over = [_]models_json.LevelSamplingParams{
        .{ .level = "high", .params = &.{.{ .key = "b", .value = .{ .integer = 3 } }} },
        .{ .level = "low", .params = &.{.{ .key = "c", .value = .{ .integer = 4 } }} },
    };
    const m = try models_json.mergeSamplingParamsByLevel(arena.allocator(), &base, &over);
    try testing.expectEqual(@as(usize, 2), m.len);
    try testing.expectEqual(@as(usize, 2), m[0].params.len);
    try testing.expectEqual(@as(i64, 3), m[0].params[1].value.integer);
    try testing.expectEqualStrings("low", m[1].level);
}
