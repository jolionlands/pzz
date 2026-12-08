const std = @import("std");
const api = @import("api.zig");
const pj = @import("../pi_stream_json.zig");
const a = std.testing.allocator;

fn ownedFixture(alloc: std.mem.Allocator) !api.OwnedPiAssistant {
    var source = std.heap.ArenaAllocator.init(alloc);
    defer source.deinit();
    const ar = source.allocator();
    const values = try ar.alloc(pj.Value, 4);
    values[0] = .{ .number = std.math.nan(f64) };
    values[1] = .{ .number = std.math.inf(f64) };
    values[2] = .{ .number = -0.0 };
    values[3] = .{ .string = try ar.dupe(u8, "\xed\xa0\x80") };
    const content = try ar.alloc(api.PiContent, 3);
    content[0] = .{ .text = try ar.dupe(u8, "answer") };
    content[1] = .{ .thinking = .{ .text = try ar.dupe(u8, "\xed\xbf\xbf"), .signature = try ar.dupe(u8, "reasoning"), .redacted = false } };
    content[2] = .{ .tool_call = .{ .call = .{ .id = try ar.dupe(u8, "c"), .name = try ar.dupe(u8, "read"), .args = try ar.dupe(u8, "[null,null,0,\"\\ud800\"]"), .pi_args = .{ .array = values } }, .thought_signature = try ar.dupe(u8, "legacy") } };
    const borrowed: api.PiAssistant = .{
        .api = try ar.dupe(u8, "openai-completions"),
        .provider = try ar.dupe(u8, "fixture"),
        .model = try ar.dupe(u8, "model"),
        .content = content,
        .stop_reason = .tool,
        .usage = .{ .in_tok = std.math.maxInt(u64), .out_tok = 3 },
        .error_message = try ar.dupe(u8, "partial"),
    };
    return borrowed.clone(alloc, .{});
}

/// Allocation-failure sweeps run over a resize-declining backing: whether an
/// in-place resize/remap succeeds depends on heap layout (notably on Windows),
/// which made std's checker nondeterministic. A plain leak-checked success run
/// keeps the in-place resize path exercised too.
fn sweepDeclining(comptime scenario: anytype) !void {
    var backing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(backing.allocator(), scenario, .{});
    try scenario(std.testing.allocator);
}

test "thinking history snapshot copy owns every string block and live typed graph" {
    var owned = try ownedFixture(a);
    defer owned.deinit();
    // The complete source arena was already torn down inside ownedFixture.
    const got = owned.value;
    try std.testing.expectEqualStrings("openai-completions", got.api);
    try std.testing.expectEqualStrings("fixture", got.provider);
    try std.testing.expectEqualStrings("model", got.model);
    try std.testing.expectEqualStrings("partial", got.error_message.?);
    try std.testing.expectEqual(api.StopReason.tool, got.stop_reason.?);
    try std.testing.expectEqual(std.math.maxInt(u64), got.usage.?.in_tok);
    try std.testing.expectEqualStrings("answer", got.content[0].text);
    try std.testing.expectEqualStrings("\xed\xbf\xbf", got.content[1].thinking.text);
    try std.testing.expectEqualStrings("reasoning", got.content[1].thinking.signature.?);
    try std.testing.expectEqual(false, got.content[1].thinking.redacted.?);
    const call = got.content[2].tool_call;
    try std.testing.expectEqualStrings("legacy", call.thought_signature.?);
    try std.testing.expect(call.call.pi_owner == null); // borrowed from the single snapshot owner
    const values = call.call.pi_args.?.array;
    try std.testing.expect(std.math.isNan(values[0].number));
    try std.testing.expectEqual(std.math.inf(f64), values[1].number);
    try std.testing.expectEqual(@as(u64, 0x8000000000000000), @as(u64, @bitCast(values[2].number)));
    try std.testing.expectEqualStrings("\xed\xa0\x80", values[3].string);
}

test "thinking history snapshot copy rolls back every failed allocation" {
    try sweepDeclining(struct {
        fn check(alloc: std.mem.Allocator) !void {
            var owned = try ownedFixture(alloc);
            defer owned.deinit();
        }
    }.check);
}

test "thinking history snapshot clone uses shared encoding and resource checks" {
    const content = [_]api.PiContent{.{ .thinking = .{ .text = "abcdef", .signature = "reasoning" } }};
    const borrowed: api.PiAssistant = .{ .api = "api", .provider = "provider", .model = "model", .content = &content };
    try std.testing.expectError(error.LimitExceeded, borrowed.clone(a, .{ .max_bytes = 1 }));
    try std.testing.expectError(error.LimitExceeded, borrowed.clone(a, .{ .max_nodes = 1 }));
    try std.testing.expectError(error.LimitExceeded, borrowed.clone(a, .{ .max_depth = 1 }));
    try std.testing.expectError(error.LimitExceeded, borrowed.clone(a, .{ .max_work_bytes = 1 }));
    const bad = [_]api.PiContent{.{ .text = "\xff" }};
    try std.testing.expectError(error.InvalidUtf8, (api.PiAssistant{ .api = "a", .provider = "p", .model = "m", .content = &bad }).clone(a, .{}));
}

test "thinking history internal request snapshot is excluded from existing public Msg JSON" {
    var owned = try ownedFixture(a);
    defer owned.deinit();
    const msg: api.Msg = .{ .role = .assistant, .parts = &.{.{ .text = "answer" }}, .pi_assistant = &owned.value };
    const actual = try std.json.Stringify.valueAlloc(a, msg, .{});
    defer a.free(actual);
    try std.testing.expectEqualStrings("{\"role\":\"assistant\",\"parts\":[{\"text\":\"answer\"}],\"thinking\":[],\"usage_tokens\":null,\"turn\":0,\"failed\":false}", actual);
}

test "thinking history existing Stream Bind defaults to no assistant snapshot" {
    const Native = struct {
        stream: api.Stream = .{ .vt = &api.Stream.Bind(@This(), next, deinit).vt },
        fn next(_: *@This()) anyerror!?api.Event {
            return null;
        }
        fn deinit(_: *@This()) void {}
    };
    var native: Native = .{};
    try std.testing.expect((try native.stream.copyPiAssistant(a)) == null);
    native.stream.deinit();
}

// This codec decodes only the oracle's tagged wire representation. Actual JSON
// parsing stays with std.json; UTF16/f64 tags preserve measured JS values.
fn fixtureValue(alloc: std.mem.Allocator, v: std.json.Value) !pj.Value {
    return switch (v) {
        .null => .null,
        .bool => |b| .{ .bool = b },
        .array => |array| array: {
            const items = try alloc.alloc(pj.Value, array.items.len);
            for (array.items, items) |item, *out| out.* = try fixtureValue(alloc, item);
            break :array .{ .array = items };
        },
        .object => |object| object: {
            if (object.get("s")) |tag| {
                var text: std.ArrayList(u8) = .empty;
                var i: usize = 0;
                while (i < tag.array.items.len) {
                    var cp: u21 = @intCast(tag.array.items[i].integer);
                    i += 1;
                    if (cp >= 0xd800 and cp <= 0xdbff and i < tag.array.items.len) {
                        const low: u21 = @intCast(tag.array.items[i].integer);
                        if (low >= 0xdc00 and low <= 0xdfff) {
                            cp = 0x10000 + (cp - 0xd800) * 1024 + low - 0xdc00;
                            i += 1;
                        }
                    }
                    var bytes: [4]u8 = undefined;
                    if (cp >= 0xd800 and cp <= 0xdfff) {
                        bytes[0] = @intCast(0xe0 | (cp >> 12));
                        bytes[1] = @intCast(0x80 | ((cp >> 6) & 63));
                        bytes[2] = @intCast(0x80 | (cp & 63));
                        try text.appendSlice(alloc, bytes[0..3]);
                    } else {
                        const n = try std.unicode.utf8Encode(cp, &bytes);
                        try text.appendSlice(alloc, bytes[0..n]);
                    }
                }
                break :object .{ .string = try text.toOwnedSlice(alloc) };
            }
            if (object.get("f64")) |tag| break :object .{ .number = @bitCast(try std.fmt.parseInt(u64, tag.string, 16)) };
            if (object.get("object")) |tag| {
                var result: pj.Object = .{};
                for (tag.array.items) |entry| {
                    const fields = entry.array.items;
                    // Undefined own fields are absent from the corresponding
                    // JSON document; all asserted fields distinguish absence.
                    if (fields[1] == .object and fields[1].object.contains("undefined")) continue;
                    const key = try fixtureValue(alloc, fields[0]);
                    try result.properties.put(alloc, key.string, try fixtureValue(alloc, fields[1]));
                }
                break :object .{ .object = result };
            }
            return error.InvalidOracleFixture;
        },
        else => error.InvalidOracleFixture,
    };
}

fn sameString(expected: []const u8, got: []const u8) !void {
    const left = try pj.stringify(a, .{ .string = expected }, .{});
    defer a.free(left);
    const right = try pj.stringify(a, .{ .string = got }, .{});
    defer a.free(right);
    try std.testing.expectEqualStrings(left, right);
}

fn sameValue(expected: pj.Value, got: pj.Value) !void {
    try std.testing.expectEqual(std.meta.activeTag(expected), std.meta.activeTag(got));
    switch (expected) {
        .null => {},
        .bool => |b| try std.testing.expectEqual(b, got.bool),
        .number => |n| try std.testing.expectEqual(@as(u64, @bitCast(n)), @as(u64, @bitCast(got.number))),
        .string => |text| try sameString(text, got.string),
        .array => |items| {
            try std.testing.expectEqual(items.len, got.array.len);
            for (items, got.array) |left, right| try sameValue(left, right);
        },
        .object => |obj| {
            try std.testing.expectEqual(obj.keys().len, got.object.keys().len);
            for (obj.keys(), obj.values()) |key, child| try sameValue(child, got.object.get(key) orelse return error.MissingOwnProperty);
        },
    }
}

fn sameAssistant(expected: pj.Object, got: api.PiAssistant) !void {
    try sameString(expected.get("api").?.string, got.api);
    try sameString(expected.get("provider").?.string, got.provider);
    try sameString(expected.get("model").?.string, got.model);
    const content = expected.get("content").?.array;
    try std.testing.expectEqual(content.len, got.content.len);
    for (content, got.content) |want, actual| {
        const o = want.object;
        const kind = o.get("type").?.string;
        if (std.mem.eql(u8, kind, "text")) {
            try std.testing.expect(actual == .text);
            try sameString(o.get("text").?.string, actual.text);
        } else if (std.mem.eql(u8, kind, "thinking")) {
            try std.testing.expect(actual == .thinking);
            try sameString(o.get("thinking").?.string, actual.thinking.text);
            if (o.get("thinkingSignature")) |signature| {
                try sameString(signature.string, actual.thinking.signature orelse return error.MissingThinkingSignature);
            } else try std.testing.expect(actual.thinking.signature == null);
        } else {
            try std.testing.expectEqualStrings("toolCall", kind);
            try std.testing.expect(actual == .tool_call);
            try sameString(o.get("id").?.string, actual.tool_call.call.id);
            try sameString(o.get("name").?.string, actual.tool_call.call.name);
            try sameValue(o.get("arguments").?, actual.tool_call.call.pi_args orelse return error.MissingLiveArguments);
        }
    }
    const expected_reason = expected.get("stopReason").?.string;
    const reason: api.StopReason = if (std.mem.eql(u8, expected_reason, "stop")) .done else if (std.mem.eql(u8, expected_reason, "length")) .max_out else if (std.mem.eql(u8, expected_reason, "toolUse")) .tool else if (std.mem.eql(u8, expected_reason, "aborted")) .canceled else .err;
    try std.testing.expectEqual(reason, got.stop_reason.?);
    if (expected.get("errorMessage")) |text| try sameString(text.string, got.error_message orelse return error.MissingErrorMessage);
}

test "thinking history actual15 stream and terminal oracle rows retain ordered blocks signatures and live arguments" {
    const compat = @import("openai_compat.zig");
    var fixture = try std.json.parseFromSlice(std.json.Value, a, @embedFile("c06_thinking_history_reference.json"), .{});
    defer fixture.deinit();
    var count: usize = 0;
    for (fixture.value.object.get("rows").?.array.items) |row| {
        const group = row.object.get("group").?.string;
        if (!std.mem.eql(u8, group, "stream") and !std.mem.eql(u8, group, "terminal")) continue;
        std.log.debug("thinking stream oracle {s}", .{row.object.get("id").?.string});
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const ar = arena.allocator();
        const input = (try fixtureValue(ar, row.object.get("input").?)).object;
        const expected = (try fixtureValue(ar, row.object.get("result").?)).object.get("final").?.object;
        var decoder = compat.PiDecoder.init(a, true);
        var decoder_alive = true;
        defer if (decoder_alive) decoder.deinit();
        const model = input.get("model").?.object;
        try decoder.setOrigin(model.get("provider").?.string, model.get("id").?.string);
        for (input.get("chunks").?.array) |chunk| {
            const bytes = try pj.stringify(ar, chunk, .{});
            try decoder.feedData(bytes);
            while (decoder.next() != null) {}
        }
        const cancelled = input.get("cancel").?.bool;
        if (input.get("fail").?.bool or cancelled) {
            try decoder.fail(if (cancelled) "fixture cancelled" else "fixture stream failure");
        } else try decoder.finish();
        var owned = try decoder.copyAssistant(a, if (cancelled) .canceled else null);
        defer owned.deinit();
        decoder.deinit();
        decoder_alive = false;
        try sameAssistant(expected, owned.value);
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 15), count);
    std.debug.print("thinking stream actual_Pi_rows={d} mismatches=0\n", .{count});
}

fn partialSnapshot(alloc: std.mem.Allocator) !void {
    const compat = @import("openai_compat.zig");
    var decoder = compat.PiDecoder.init(alloc, true);
    defer decoder.deinit();
    try decoder.setOrigin("fixture", "model");
    try decoder.feedData("{\"choices\":[{\"delta\":{\"content\":\"A\",\"tool_calls\":[{\"index\":0,\"id\":\"c\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"x\\\":1e400,\\\"z\\\":-0}\"}}]}}]}");
    try decoder.feedData("{\"choices\":[{\"delta\":{\"reasoning\":\"B\",\"reasoning_details\":[{\"type\":\"reasoning.text\",\"text\":\"first\"}]}}]}");
    try decoder.feedData("{\"choices\":[{\"delta\":{\"reasoning_details\":[{\"type\":\"reasoning.text\",\"text\":\"second\",\"id\":\"id\",\"signature\":\"sig\"},{\"type\":\"reasoning.encrypted\",\"data\":\"cipher\"}]}}]}");
    var partial = try decoder.copyAssistant(alloc, null);
    defer partial.deinit();
    try std.testing.expect(partial.value.stop_reason == null);
    try std.testing.expectEqualStrings("reasoning", partial.value.content[2].thinking.signature.?);
    try std.testing.expectEqual(std.math.inf(f64), partial.value.content[1].tool_call.call.pi_args.?.object.get("x").?.number);
    try decoder.fail("failure");
    var final = try decoder.copyAssistant(alloc, null);
    defer final.deinit();
    try std.testing.expectEqual(api.StopReason.err, final.value.stop_reason.?);
    try std.testing.expectEqualStrings("failure", final.value.error_message.?);
    try std.testing.expectEqualStrings("reasoning", partial.value.content[2].thinking.signature.?);
    try std.testing.expectEqualStrings("[{\"type\":\"reasoning.text\",\"text\":\"firstsecond\",\"signature\":\"sig\",\"id\":\"id\"},{\"type\":\"reasoning.encrypted\",\"data\":\"cipher\"}]", final.value.content[2].thinking.signature.?);
}

test "thinking history partial snapshot is stable and finalization does not mutate prior copy" {
    try partialSnapshot(a);
}

test "thinking history stream retention and snapshot roll back every failed allocation" {
    try sweepDeclining(partialSnapshot);
}
