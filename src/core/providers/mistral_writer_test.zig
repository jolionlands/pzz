//! Replay of the pi-ai 1.4.0 `mistral-conversations` oracle against pz's writer (P-25).
//!
//! `mistral_140_reference.json` is the output of
//! `tools/mistral_oracle/mistral_oracle.mjs`: the exact bytes pi-ai 1.4.0's
//! `streamSimple` puts on the wire for the `mistral-conversations` dialect,
//! captured through a stub `fetch` and Pi's own `toMistralWirePayload`. Each
//! case is replayed through the same path a session uses: a models.json text,
//! `models_json.parse`, `resolveModelTarget`, `mistral.specFromTarget`, and
//! `mistral.writeBody`. The body is compared byte for byte, key order included.
//!
//! The request a case builds is the shape the loop sends: the leading `.system`
//! message holds the Pi 1.4.0 sections, the tool set rides beside it in
//! `Request.tools`, assistant turns carry their `PiAssistant` snapshot, and one
//! `.tool` message per result follows its call.
const std = @import("std");
const testing = std.testing;
const api = @import("api.zig");
const models_json = @import("models_json.zig");
const mistral = @import("mistral.zig");
const prov = @import("../providers.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;

const fixture_text = @embedFile("mistral_140_reference.json");

fn parseValue(a: Allocator, text: []const u8) !Value {
    return std.json.parseFromSliceLeaky(Value, a, text, .{});
}

fn strOf(o: ObjectMap, key: []const u8) ?[]const u8 {
    switch (o.get(key) orelse return null) {
        .string => |s| return s,
        else => return null,
    }
}

fn intOf(o: ObjectMap, key: []const u8) ?i64 {
    const v = o.get(key) orelse return null;
    return switch (v) {
        .integer => |i| i,
        .float => |f| @intFromFloat(f),
        else => null,
    };
}

fn jsonOf(a: Allocator, v: Value) ![]u8 {
    return std.json.Stringify.valueAlloc(a, v, .{});
}

/// The models.json text a case's model description stands for: the same model
/// settings, named by the dialect the writer serves.
fn modelsJsonForCase(a: Allocator, case: ObjectMap) ![]u8 {
    const model_text = try jsonOf(a, case.get("model").?);
    return std.fmt.allocPrint(a,
        \\{{"providers":{{"mistral":{{"api":"mistral-conversations","baseUrl":"https://api.mistral.ai","models":[{s}]}}}}}}
    , .{model_text});
}

fn toolsOfCase(a: Allocator, case: ObjectMap) ![]api.Tool {
    const list = case.get("tools") orelse return &.{};
    var out: std.ArrayList(api.Tool) = .empty;
    for (list.array.items) |item| {
        const o = item.object;
        const schema = try jsonOf(a, o.get("parameters") orelse return error.BadFixture);
        try out.append(a, .{
            .name = strOf(o, "name") orelse "",
            .desc = strOf(o, "description") orelse "",
            .schema = schema,
        });
    }
    return out.toOwnedSlice(a);
}

/// One Pi content block list (`user` content) as pz parts.
fn userParts(a: Allocator, o: ObjectMap) ![]api.Part {
    var out: std.ArrayList(api.Part) = .empty;
    for (o.get("content").?.array.items) |block| {
        const b = block.object;
        const kind = strOf(b, "type") orelse "";
        if (std.mem.eql(u8, kind, "text")) {
            try out.append(a, .{ .text = strOf(b, "text") orelse "" });
        } else if (std.mem.eql(u8, kind, "image")) {
            try out.append(a, .{ .image = .{
                .mime_type = strOf(b, "mimeType") orelse "",
                .data = strOf(b, "data") orelse "",
            } });
        } else return error.BadFixture;
    }
    return out.toOwnedSlice(a);
}

fn sectionsOf(a: Allocator, o: ObjectMap) ![]const api.Section {
    return sectionsFromValue(a, o.get("sections"));
}

fn toolRefsOf(a: Allocator, o: ObjectMap, key: []const u8) ![]const api.ToolRef {
    const list = o.get(key) orelse return &.{};
    var out: std.ArrayList(api.ToolRef) = .empty;
    for (list.array.items) |item| try out.append(a, .{ .name = strOf(item.object, "name") orelse "" });
    return out.toOwnedSlice(a);
}

fn toolsAddedOf(a: Allocator, o: ObjectMap) ![]const api.Tool {
    const added = o.get("toolsAdded") orelse return &.{};
    var out: std.ArrayList(api.Tool) = .empty;
    for (added.array.items) |item| {
        const t = item.object;
        try out.append(a, .{
            .name = strOf(t, "name") orelse "",
            .desc = strOf(t, "description") orelse "",
            .schema = try jsonOf(a, t.get("parameters") orelse return error.BadFixture),
        });
    }
    return out.toOwnedSlice(a);
}

/// A Pi assistant snapshot from the fixture's content blocks.
fn assistantOf(a: Allocator, o: ObjectMap) !*const api.PiAssistant {
    var content: std.ArrayList(api.PiContent) = .empty;
    for (o.get("content").?.array.items) |block| {
        const b = block.object;
        const kind = strOf(b, "type") orelse "";
        if (std.mem.eql(u8, kind, "text")) {
            try content.append(a, .{ .text = strOf(b, "text") orelse "" });
        } else if (std.mem.eql(u8, kind, "thinking")) {
            try content.append(a, .{ .thinking = .{ .text = strOf(b, "thinking") orelse "" } });
        } else if (std.mem.eql(u8, kind, "toolCall")) {
            try content.append(a, .{ .tool_call = .{
                .call = .{
                    .id = strOf(b, "id") orelse "",
                    .name = strOf(b, "name") orelse "",
                    .args = try jsonOf(a, b.get("arguments") orelse return error.BadFixture),
                },
            } });
        } else return error.BadFixture;
    }
    const snapshot = try a.create(api.PiAssistant);
    snapshot.* = .{
        .api = strOf(o, "api") orelse "",
        .provider = strOf(o, "provider") orelse "",
        .model = strOf(o, "model") orelse "",
        .content = try content.toOwnedSlice(a),
        .stop_reason = if (std.mem.eql(u8, strOf(o, "stopReason") orelse "stop", "toolUse")) .tool else .done,
    };
    return snapshot;
}

/// The sections of a Pi system message, in the order Pi patches them.
fn sectionsFromValue(a: Allocator, value: ?Value) ![]const api.Section {
    const v = value orelse return &.{};
    switch (v) {
        .object => {},
        else => return &.{},
    }
    var out: std.ArrayList(api.Section) = .empty;
    var it = v.object.iterator();
    while (it.next()) |entry| {
        const removed = switch (entry.value_ptr.*) {
            .null => true,
            else => false,
        };
        try out.append(a, .{
            .name = entry.key_ptr.*,
            .text = if (removed) null else entry.value_ptr.*.string,
        });
    }
    return out.toOwnedSlice(a);
}

fn messagesOfCase(a: Allocator, case: ObjectMap) ![]api.Msg {
    var out: std.ArrayList(api.Msg) = .empty;
    // The loop hands the writer a transcript whose leading system message holds
    // the prompt and the sections; the tools ride beside it in the request.
    const system_prompt = strOf(case, "systemPrompt");
    const tools_len = if (case.get("tools")) |tools| tools.array.items.len else 0;
    if (system_prompt != null and (system_prompt.?.len != 0 or tools_len != 0)) {
        try out.append(a, .{
            .role = .system,
            .parts = try a.dupe(api.Part, &.{.{ .text = system_prompt.? }}),
            .sections = try sectionsFromValue(a, case.get("initialSections")),
        });
    }
    for (case.get("messages").?.array.items) |item| {
        const o = item.object;
        const role = strOf(o, "role") orelse return error.BadFixture;
        if (std.mem.eql(u8, role, "system")) {
            const content = strOf(o, "content") orelse "";
            const parts: []const api.Part = if (content.len == 0)
                &.{}
            else
                try a.dupe(api.Part, &.{.{ .text = content }});
            try out.append(a, .{
                .role = .system,
                .parts = parts,
                .sections = try sectionsOf(a, o),
                .tools_added = try toolsAddedOf(a, o),
                .tools_removed = try toolRefsOf(a, o, "toolsRemoved"),
                .timestamp_ms = intOf(o, "timestamp") orelse 0,
            });
            continue;
        }
        if (std.mem.eql(u8, role, "user")) {
            const content = o.get("content") orelse return error.BadFixture;
            const parts: []const api.Part = switch (content) {
                // A user message the wire carries as a string is one text part
                // in pz; the empty prompt keeps its empty text part.
                .string => |s| try a.dupe(api.Part, &.{.{ .text = s }}),
                else => try userParts(a, o),
            };
            try out.append(a, .{ .role = .user, .parts = parts, .at_ms = intOf(o, "timestamp") });
            continue;
        }
        if (std.mem.eql(u8, role, "assistant")) {
            try out.append(a, .{
                .role = .assistant,
                .parts = &.{},
                .pi_assistant = try assistantOf(a, o),
                .usage_tokens = if (o.get("usage")) |usage| @as(u64, @intCast(intOf(usage.object, "totalTokens") orelse 0)) else null,
                .at_ms = intOf(o, "timestamp"),
            });
            continue;
        }
        if (std.mem.eql(u8, role, "toolResult")) {
            var text: std.ArrayList(u8) = .empty;
            var first = true;
            for (o.get("content").?.array.items) |block| {
                const b = block.object;
                if (!std.mem.eql(u8, strOf(b, "type") orelse "", "text")) return error.BadFixture;
                if (!first) try text.append(a, '\n');
                first = false;
                try text.appendSlice(a, strOf(b, "text") orelse "");
            }
            try out.append(a, .{
                .role = .tool,
                .parts = try a.dupe(api.Part, &.{.{ .tool_result = .{
                    .id = strOf(o, "toolCallId") orelse "",
                    .output = try text.toOwnedSlice(a),
                    .is_err = switch (o.get("isError") orelse Value{ .bool = false }) {
                        .bool => |flag| flag,
                        else => false,
                    },
                } }}),
                .at_ms = intOf(o, "timestamp"),
            });
            continue;
        }
        return error.BadFixture;
    }
    return out.toOwnedSlice(a);
}

/// pz carries the thinking level as a budget; this is the level it names back.
fn optsForLevel(level: ?[]const u8, o: ObjectMap) api.Opts {
    var opts: api.Opts = .{};
    if (level) |l| {
        if (std.mem.eql(u8, l, "off")) {
            opts.thinking = .off;
        } else {
            opts.thinking = .budget;
            opts.thinking_budget = if (std.mem.eql(u8, l, "minimal"))
                1024
            else if (std.mem.eql(u8, l, "low"))
                4096
            else if (std.mem.eql(u8, l, "medium"))
                10240
            else
                32768;
        }
    }
    if (intOf(o, "maxTokens")) |max| opts.max_out = @intCast(max);
    if (o.get("temperature")) |t| opts.temp = switch (t) {
        .float => |f| @floatCast(f),
        .integer => |i| @floatFromInt(i),
        else => null,
    };
    return opts;
}

test "PI140-P25-mistral-writer: the wire body is pi-ai 1.4.0's byte for byte" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const fixture = try parseValue(a, fixture_text);
    try testing.expectEqualStrings("mistral-140-writer-v1", strOf(fixture.object, "schema").?);
    const cases = fixture.object.get("cases").?.array.items;
    try testing.expectEqual(@as(usize, 4), cases.len);

    for (cases) |item| {
        const case = item.object;
        const name = strOf(case, "name").?;
        const model_json = case.get("model").?.object;
        const model_id = strOf(model_json, "id").?;

        // models.json -> ModelTarget -> Spec, the path a Pi profile run takes.
        const json = try modelsJsonForCase(a, case);
        var cfg = try models_json.parse(a, json);
        defer cfg.deinit();
        const provider = cfg.get("mistral") orelse return error.BadFixture;
        var target = (try models_json.resolveModelTarget(a, provider, model_id)) orelse return error.BadFixture;
        defer target.deinit(a);
        try testing.expectEqual(models_json.Api.mistral_conversations, target.api);
        var spec = mistral.specFromTarget("mistral", model_id, target);

        const options = case.get("options").?.object;
        const req: api.Request = .{
            .model = model_id,
            .provider = "mistral",
            .msgs = try messagesOfCase(a, case),
            .tools = try toolsOfCase(a, case),
            .opts = optsForLevel(strOf(options, "reasoning"), options),
            .session_id = strOf(options, "sessionId"),
        };

        const body = mistral.writeBody(a, req, &spec) catch |err| {
            std.debug.print("case {s}: writeBody failed: {s}\n", .{ name, @errorName(err) });
            return err;
        };
        const want = strOf(case, "body").?;
        if (!std.mem.eql(u8, body, want)) {
            std.debug.print("case {s}: body mismatch\n--- pi\n{s}\n--- pz\n{s}\n", .{ name, want, body });
            return error.BodyMismatch;
        }

        // The shapes P-25 is for, asserted by name so a regression says which.
        const obj = (try parseValue(a, body)).object;
        // The body carries the wire spelling of the reply length, never pz's.
        try testing.expect(obj.get("max_tokens") != null);
        try testing.expect(obj.get("maxTokens") == null);
        // A reasoning model reasons one of two ways: `reasoning_effort` through
        // the model's level map (falling back to "high"), or `prompt_mode`.
        const level = strOf(options, "reasoning") orelse "";
        const levels = model_json.get("thinkingLevelMap");
        const participated = level.len > 0 and !std.mem.eql(u8, level, "off");
        if (participated and levels != null) {
            try testing.expect(obj.get("reasoning_effort") != null);
            try testing.expect(obj.get("prompt_mode") == null);
            if (std.mem.eql(u8, level, "medium") and levels.?.object.get("medium") == null) {
                try testing.expectEqualStrings("high", strOf(obj, "reasoning_effort").?);
            }
        } else if (participated) {
            try testing.expectEqualStrings("reasoning", strOf(obj, "prompt_mode").?);
            try testing.expect(obj.get("reasoning_effort") == null);
        }
        if (options.get("sessionId")) |sid| {
            try testing.expectEqualStrings(sid.string, strOf(obj, "prompt_cache_key").?);
        } else {
            try testing.expect(obj.get("prompt_cache_key") == null);
        }
        // A sectioned prompt is rendered in place: the leading system message is
        // the full prompt, a later one is the framed section update.
        const prompt = strOf(case, "systemPrompt");
        var systems: usize = 0;
        for (obj.get("messages").?.array.items) |msg| {
            if (!std.mem.eql(u8, strOf(msg.object, "role") orelse "", "system")) continue;
            systems += 1;
            const content = strOf(msg.object, "content").?;
            if (systems == 1) {
                // The leading system message is the case's own prompt, with the
                // sections rendered under it.
                if (prompt) |text| {
                    try testing.expect(std.mem.indexOf(u8, content, text) != null);
                }
            } else {
                try testing.expect(std.mem.indexOf(u8, content, "Updated system prompt section") != null);
            }
        }
        if (std.mem.eql(u8, name, "effort-mapped")) try testing.expectEqual(@as(usize, 2), systems);
        if (std.mem.eql(u8, name, "collapsed-update")) try testing.expectEqual(@as(usize, 1), systems);
    }
}

test "PI140-P25-mistral-writer: a pi profile naming the dialect builds a request" {
    const a = testing.allocator;
    const json =
        \\{"providers":{"mistral":{"baseUrl":"https://api.mistral.ai","api":"mistral-conversations",
        \\  "compat":{"supportsMidConvoSystemMessages":true},
        \\  "models":[{"id":"mistral-large-latest","reasoning":true,"input":["text","image"],
        \\             "contextWindow":131072,"maxTokens":8192,
        \\             "thinkingLevelMap":{"off":null,"low":"low","high":"high"}}]}}}
    ;
    var cfg = try models_json.parse(a, json);
    defer cfg.deinit();
    const provider = cfg.get("mistral") orelse return error.TestUnexpectedResult;
    var target = (try models_json.resolveModelTarget(a, provider, "mistral-large-latest")) orelse return error.TestUnexpectedResult;
    defer target.deinit(a);

    // The gate is open for the dialect, and the registry row names the module
    // that writes it: this is the row P-24 left closed.
    try target.api.requirePi();
    try testing.expect(target.api.hasPiWriter());
    var rowed = false;
    for (models_json.dialects) |dialect| {
        if (dialect.api != .mistral_conversations) continue;
        rowed = true;
        try testing.expectEqualStrings("mistral", dialect.writer.?);
    }
    try testing.expect(rowed);
    try testing.expect(@hasDecl(prov, "mistral"));
    // A classifier dialect is refused for chat by name: its writer landed in
    // P-30a, but pi has no chat provider for it.
    defer models_json.refused_dialect = null;
    try testing.expectError(error.PiDialectNotPorted, models_json.Api.openai_decisions.requirePi());
    try testing.expectEqualStrings("openai-decisions", models_json.lastRefusedDialect().?);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();

    const spec = mistral.specFromTarget("mistral", "mistral-large-latest", target);
    const msgs = [_]api.Msg{
        .{ .role = .system, .parts = &.{.{ .text = "You are pz." }}, .sections = &.{.{ .name = "rules", .text = "Be terse." }} },
        .{ .role = .user, .parts = &.{.{ .text = "hello" }} },
    };
    const req: api.Request = .{
        .model = "mistral-large-latest",
        .provider = "mistral",
        .msgs = &msgs,
        .opts = .{ .thinking = .budget, .thinking_budget = 32768 },
        .session_id = "sess-build",
    };
    const body = try mistral.writeBody(ar, req, &spec);
    const obj = (try parseValue(ar, body)).object;
    try testing.expectEqualStrings("mistral-large-latest", strOf(obj, "model").?);
    try testing.expectEqualStrings("high", strOf(obj, "reasoning_effort").?);
    try testing.expectEqualStrings("sess-build", strOf(obj, "prompt_cache_key").?);
    try testing.expectEqualStrings("You are pz.\n\nBe terse.", strOf(obj.get("messages").?.array.items[0].object, "content").?);
    try testing.expect(obj.get("max_tokens") != null);
}

test "PI140-P25-mistral-writer: a foreign tool call id becomes nine alphanumeric characters" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Pi `deriveMistralToolCallId`: an id that already is nine alphanumerics is
    // kept, and anything else becomes `shortHash(seed)` cut to nine. The
    // expected value is the one the fixture's foreign turn produced.
    try testing.expectEqualStrings("callabcde", try mistral.deriveToolCallId(a, "call-abcde", 0));
    try testing.expectEqualStrings("g8vyt41bj", try mistral.deriveToolCallId(a, "call_abcdefghijklmnop", 0));
}
