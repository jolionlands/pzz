//! H3: exercise the existing public request boundary before changing pi_wire.
//! The embedded oracle is the actual pinned Pi 0.85.1 output, never a hand-edited expectation.
const std = @import("std");
const api = @import("api.zig");
const wire = @import("pi_wire.zig");
const models = @import("models_json.zig");
const pj = @import("../pi_stream_json.zig");
const oh = @import("ohsnap"){};
const a = std.testing.allocator;
const Allocator = std.mem.Allocator;
const reference = @embedFile("c06_thinking_history_reference.json");
const reference_sha = "96099c7a729af7688933c2e431fb30d24cca1a59318c618405992d1c46aee804";

// Decode the oracle's tagged JS values, not JSON input to the product. The tags
// preserve UTF-16 units, ordered own fields and IEEE-754 bits independently.
pub fn oracleValue(alloc: Allocator, value: std.json.Value) !pj.Value {
    return switch (value) {
        .null => .null,
        .bool => |b| .{ .bool = b },
        .array => |array| blk: {
            const out = try alloc.alloc(pj.Value, array.items.len);
            for (array.items, out) |item, *dst| dst.* = try oracleValue(alloc, item);
            break :blk .{ .array = out };
        },
        .object => |object| blk: {
            if (object.get("s")) |units| {
                var text: std.ArrayList(u8) = .empty;
                var i: usize = 0;
                while (i < units.array.items.len) {
                    var cp: u21 = @intCast(units.array.items[i].integer);
                    i += 1;
                    if (cp >= 0xd800 and cp <= 0xdbff and i < units.array.items.len) {
                        const low: u21 = @intCast(units.array.items[i].integer);
                        if (low >= 0xdc00 and low <= 0xdfff) {
                            cp = 0x10000 + (cp - 0xd800) * 1024 + low - 0xdc00;
                            i += 1;
                        }
                    }
                    var bytes: [4]u8 = undefined;
                    const len: usize = if (cp >= 0xd800 and cp <= 0xdfff) wtf: {
                        bytes[0] = @intCast(0xe0 | (cp >> 12));
                        bytes[1] = @intCast(0x80 | ((cp >> 6) & 63));
                        bytes[2] = @intCast(0x80 | (cp & 63));
                        break :wtf 3;
                    } else try std.unicode.utf8Encode(cp, &bytes);
                    try text.appendSlice(alloc, bytes[0..len]);
                }
                break :blk .{ .string = try text.toOwnedSlice(alloc) };
            }
            if (object.get("f64")) |bits| break :blk .{ .number = @bitCast(try std.fmt.parseInt(u64, bits.string, 16)) };
            if (object.get("object")) |fields| {
                var out: pj.Object = .{};
                for (fields.array.items) |field| {
                    const pair = field.array.items;
                    if (pair[1] == .object and pair[1].object.contains("undefined")) continue;
                    const key = try oracleValue(alloc, pair[0]);
                    try out.properties.put(alloc, key.string, try oracleValue(alloc, pair[1]));
                }
                break :blk .{ .object = out };
            }
            return error.InvalidOracleFixture;
        },
        else => error.InvalidOracleFixture,
    };
}

pub fn oracle(alloc: Allocator) !std.json.Value {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(reference, &digest, .{});
    try std.testing.expectEqualStrings(reference_sha, &std.fmt.bytesToHex(digest, .lower));
    return std.json.parseFromSliceLeaky(std.json.Value, alloc, reference, .{});
}

const stop_names = std.StaticStringMap(api.StopReason).initComptime(.{
    .{ "stop", .done }, .{ "length", .max_out }, .{ "toolUse", .tool },
    .{ "error", .err }, .{ "aborted", .canceled },
});
const block_names = std.StaticStringMap(enum { text, thinking, tool }).initComptime(.{
    .{ "text", .text }, .{ "thinking", .thinking }, .{ "toolCall", .tool },
});

pub fn assistant(alloc: Allocator, object: pj.Object) !api.PiAssistant {
    const input = object.get("content").?.array;
    const blocks = try alloc.alloc(api.PiContent, input.len);
    for (input, blocks) |block, *dst| {
        const o = block.object;
        dst.* = switch (block_names.get(o.get("type").?.string) orelse return error.InvalidOracleFixture) {
            .text => .{ .text = o.get("text").?.string },
            .thinking => .{ .thinking = .{
                .text = o.get("thinking").?.string,
                .signature = if (o.get("thinkingSignature")) |s| s.string else null,
                .redacted = if (o.get("redacted")) |r| r.bool else null,
            } },
            .tool => .{ .tool_call = .{
                .call = .{ .id = o.get("id").?.string, .name = o.get("name").?.string,
                    .args = "stale-serialized-arguments", .pi_args = o.get("arguments").? },
                .thought_signature = if (o.get("thoughtSignature")) |s| s.string else null,
            } },
        };
    }
    return .{ .api = object.get("api").?.string, .provider = object.get("provider").?.string,
        .model = object.get("model").?.string, .content = blocks,
        .stop_reason = stop_names.get(object.get("stopReason").?.string) orelse return error.InvalidOracleFixture };
}

pub fn request(alloc: Allocator, input: pj.Object) !api.Request {
    const messages = (if (input.get("context")) |context| context.object.get("messages").? else input.get("messages").?).array;
    const out = try alloc.alloc(api.Msg, messages.len);
    for (messages, out, 0..) |message, *dst, i| {
        const snapshot = try alloc.create(api.PiAssistant);
        snapshot.* = try assistant(alloc, message.object);
        // Deliberately conflicting legacy data: the request must consume ONE
        // representation, and cannot accidentally pass while ignoring the carrier.
        dst.* = .{ .role = .assistant, .turn = @intCast(i + 1),
            .parts = &.{.{ .text = "legacy-must-not-leak" }},
            .thinking = &.{.{ .text = "legacy-thought-must-not-leak", .signature = "reasoning" }},
            .pi_assistant = snapshot };
    }
    const model = input.get("model").?.object;
    return .{ .model = model.get("id").?.string, .provider = model.get("provider").?.string, .msgs = out };
}

pub fn resolved(alloc: Allocator, input: pj.Object) !wire.Wire {
    const model = input.get("model").?.object;
    const compat: pj.Object = if (input.get("compat")) |value| value.object else .{};
    const entries = try alloc.alloc(models.CompatEntry, compat.keys().len);
    for (compat.keys(), compat.values(), entries) |key, value, *dst| dst.* = .{ .key = key, .value = .{ .bool = value.bool } };
    return wire.resolve(alloc, .{ .id = model.get("id").?.string, .provider = model.get("provider").?.string,
        .base_url = model.get("baseUrl").?.string, .reasoning = model.get("reasoning").?.bool,
        .compat = .{ .entries = entries } });
}

pub fn sameValue(alloc: Allocator, expected: pj.Value, actual: pj.Value) !void {
    const want = try pj.stringify(alloc, expected, .{ .max_depth = 128 });
    const got = try pj.stringify(alloc, actual, .{ .max_depth = 128 });
    try std.testing.expectEqualStrings(want, got);
}

fn bodyMessages(alloc: Allocator, req: api.Request, spec: wire.Spec) !pj.Value {
    const target = try wire.resolve(alloc, spec);
    const body = try wire.writeBody(alloc, req, &target);
    var parsed = try pj.parseStrict(alloc, body, .{ .max_depth = 128 });
    defer parsed.deinit();
    // Product parse owns a separate arena; retain only the selected result in
    // the test arena before that parser owner is destroyed.
    return valueCopy(alloc, parsed.value.object.get("messages").?);
}

// A test-arena copy, independent of the parser owner's lifetime.
fn valueCopy(alloc: Allocator, value: pj.Value) anyerror!pj.Value {
    return switch (value) {
        .array => |items| blk: {
            const out = try alloc.alloc(pj.Value, items.len);
            for (items, out) |item, *dst| dst.* = try valueCopy(alloc, item);
            break :blk .{ .array = out };
        },
        .object => |object| blk: {
            var out: pj.Object = .{};
            for (object.keys(), object.values()) |key, child| try out.properties.put(alloc, try alloc.dupe(u8, key), try valueCopy(alloc, child));
            break :blk .{ .object = out };
        },
        .string => |s| .{ .string = try alloc.dupe(u8, s) },
        else => value,
    };
}

const fixture_spec: wire.Spec = .{ .id = "fixture", .provider = "fixture", .reasoning = true };

// Public preceding API: these tests use only the already-existing Msg.pi_assistant,
// resolve and writeBody. A compiler error is NOT behavioral RED evidence.
/// Allocation-failure sweeps run over a resize-declining backing: whether an
/// in-place resize/remap succeeds depends on heap layout (notably on Windows),
/// which made std's checker nondeterministic. A plain leak-checked success run
/// keeps the in-place resize path exercised too.
fn sweepDeclining(comptime scenario: anytype) !void {
    var backing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(backing.allocator(), scenario, .{});
    try scenario(std.testing.allocator);
}

test "H3 public writeBody compares all12 actual wire oracle rows" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    const fixture = try oracle(ar);
    var count: usize = 0;
    var failures: usize = 0;
    for (fixture.object.get("rows").?.array.items) |row| {
        if (!std.mem.eql(u8, row.object.get("group").?.string, "wire")) continue;
        const id = row.object.get("id").?.string;
        const input = (try oracleValue(ar, row.object.get("input").?)).object;
        const expected = try oracleValue(ar, row.object.get("result").?);
        const req = try request(ar, input);
        const target = try resolved(ar, input);
        const before = try pj.stringify(ar, .{ .object = input }, .{ .max_depth = 128 });
        const body = try wire.writeBody(ar, req, &target);
        var parsed = try pj.parseStrict(ar, body, .{ .max_depth = 128 });
        defer parsed.deinit();
        sameValue(ar, expected, parsed.value.object.get("messages").?) catch |err| {
            std.debug.print("H3 wire FAIL {s}: {s}\n", .{ id, @errorName(err) });
            failures += 1;
        };
        try std.testing.expectEqualStrings(before, try pj.stringify(ar, .{ .object = input }, .{ .max_depth = 128 }));
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 12), count);
    try std.testing.expectEqual(@as(usize, 0), failures);
}

test "H3 public writeBody uses ordered rich content and actual API provider model identity" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    const blocks = [_]api.PiContent{ .{ .text = "before" }, .{ .thinking = .{ .text = "thought", .signature = "reasoning" } }, .{ .text = "after" } };
    var snapshot: api.PiAssistant = .{ .api = "openai-completions", .provider = "fixture", .model = "fixture", .content = &blocks };
    const messages = [_]api.Msg{.{ .role = .assistant, .parts = &.{.{ .text = "wrong" }}, .pi_assistant = &snapshot }};
    const req: api.Request = .{ .model = "fixture", .msgs = &messages };
    var results: [4]pj.Value = undefined;
    results[0] = try bodyMessages(ar, req, fixture_spec);
    snapshot.api = "other-api";
    results[1] = try bodyMessages(ar, req, fixture_spec);
    snapshot.api = "openai-completions";
    snapshot.provider = "other-provider";
    results[2] = try bodyMessages(ar, req, fixture_spec);
    snapshot.provider = "fixture";
    snapshot.model = "other-model";
    results[3] = try bodyMessages(ar, req, fixture_spec);
    const actual = try pj.stringify(ar, .{ .array = &results }, .{});
    try oh.snap(@src(),
        \\[]u8
        \\  "[[{"role":"assistant","content":"beforeafter","reasoning":"thought"}],[{"role":"assistant","content":"beforethoughtafter"}],[{"role":"assistant","content":"beforethoughtafter"}],[{"role":"assistant","content":"beforethoughtafter"}]]"
    ).expectEqual(actual);
}

test "H3 public writeBody stringifies live arguments only at the request boundary" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    const values = [_]pj.Value{ .{ .number = std.math.nan(f64) }, .{ .number = std.math.inf(f64) }, .{ .number = -0.0 }, .{ .string = "\xed\xa0\x80" } };
    const blocks = [_]api.PiContent{.{ .tool_call = .{ .call = .{ .id = "c", .name = "read", .args = "stale", .pi_args = .{ .array = &values } } } }};
    const snapshot: api.PiAssistant = .{ .api = "openai-completions", .provider = "fixture", .model = "fixture", .content = &blocks };
    const messages = [_]api.Msg{.{ .role = .assistant, .parts = &.{}, .pi_assistant = &snapshot }};
    const req: api.Request = .{ .model = "fixture", .msgs = &messages };
    const actual = try bodyMessages(ar, req, fixture_spec);
    try std.testing.expect(actual.array.len > 0);
    try std.testing.expect(actual.array[0].object.get("tool_calls") != null);
    const call = actual.array[0].object.get("tool_calls").?.array[0].object;
    try std.testing.expectEqualStrings("[null,null,0,\"\\ud800\"]", call.get("function").?.object.get("arguments").?.string);
    try sameValue(ar, actual, try bodyMessages(ar, req, fixture_spec));
    try std.testing.expect(std.math.isNan(values[0].number));
    try std.testing.expectEqual(std.math.inf(f64), values[1].number);
    try std.testing.expectEqual(@as(u64, 0x8000000000000000), @as(u64, @bitCast(values[2].number)));
    try std.testing.expectEqualStrings("\xed\xa0\x80", values[3].string);
}

test "H3 public writeBody skips failed rich snapshots but keeps stop length and tool dispositions" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    const blocks = [_]api.PiContent{.{ .text = "answer" }};
    var snapshot: api.PiAssistant = .{ .api = "openai-completions", .provider = "fixture", .model = "fixture", .content = &blocks };
    const messages = [_]api.Msg{.{ .role = .assistant, .parts = &.{}, .pi_assistant = &snapshot }};
    for ([_]api.StopReason{ .done, .max_out, .tool, .err, .canceled }) |reason| {
        snapshot.stop_reason = reason;
        const got = try bodyMessages(ar, .{ .model = "fixture", .msgs = &messages }, fixture_spec);
        try std.testing.expectEqual(@as(usize, if (reason == .err or reason == .canceled) 0 else 1), got.array.len);
    }
}

test "H3 public writeBody preserves legacy direct thinking fixtures" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    const messages = [_]api.Msg{.{ .role = .assistant, .parts = &.{.{ .text = "answer" }},
        .thinking = &.{.{ .text = "thought", .signature = "reasoning_content" }} }};
    const got = try bodyMessages(ar, .{ .model = "fixture", .msgs = &messages }, fixture_spec);
    try oh.snap(@src(),
        \\[]u8
        \\  "[{"role":"assistant","content":"answer","reasoning_content":"thought"}]"
    ).expectEqual(try pj.stringify(ar, got, .{}));
}

test "H3 whole-turn snapshot replaces earlier chunks and suppresses later legacy chunks" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    const blocks = [_]api.PiContent{.{ .text = "snapshot" }};
    const snapshot: api.PiAssistant = .{ .api = "openai-completions", .provider = "fixture", .model = "fixture", .content = &blocks,
        .usage = .{ .in_tok = 3, .out_tok = 4, .cache_read = 5, .cache_write = 6 } };
    const messages = [_]api.Msg{
        .{ .role = .assistant, .turn = 7, .parts = &.{.{ .text = "before" }}, .failed = true, .usage_tokens = 200 },
        .{ .role = .assistant, .turn = 7, .parts = &.{.{ .text = "duplicate" }}, .pi_assistant = &snapshot },
        .{ .role = .assistant, .turn = 7, .parts = &.{.{ .text = "after" }}, .thinking = &.{.{ .text = "duplicate", .signature = "reasoning" }}, .failed = true, .usage_tokens = 300 },
    };
    const req: api.Request = .{ .model = "fixture", .msgs = &messages };
    try std.testing.expectEqual(@as(u64, 18), try wire.estimateContextTokens(ar, req));
    const got = try bodyMessages(ar, req, fixture_spec);
    try oh.snap(@src(),
        \\[]u8
        \\  "[{"role":"assistant","content":"snapshot"}]"
    ).expectEqual(try pj.stringify(ar, got, .{}));
}

test "H3 reasoning detail guard matrix rejects mixed arrays and invalid common or type fields" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    const cases = [_]struct { signature: []const u8, valid: bool }{
        .{ .signature = "not-json", .valid = false },
        .{ .signature = "[]", .valid = false },
        .{ .signature = "null", .valid = false },
        .{ .signature = "{}", .valid = false },
        .{ .signature = "[null]", .valid = false },
        .{ .signature = "[[]]", .valid = false },
        .{ .signature = "[{\"type\":\"other\",\"text\":\"x\"}]", .valid = false },
        .{ .signature = "[{\"type\":\"reasoning.text\",\"text\":4}]", .valid = false },
        .{ .signature = "[{\"type\":\"reasoning.summary\",\"summary\":null}]", .valid = false },
        .{ .signature = "[{\"type\":\"reasoning.encrypted\",\"data\":false}]", .valid = false },
        .{ .signature = "[{\"type\":\"reasoning.text\",\"text\":\"x\",\"id\":1}]", .valid = false },
        .{ .signature = "[{\"type\":\"reasoning.text\",\"text\":\"x\",\"format\":null}]", .valid = false },
        .{ .signature = "[{\"type\":\"reasoning.text\",\"text\":\"x\",\"index\":\"0\"}]", .valid = false },
        .{ .signature = "[{\"type\":\"reasoning.text\",\"text\":\"x\",\"signature\":false}]", .valid = false },
        .{ .signature = "[{\"type\":\"reasoning.text\",\"text\":\"x\"},{}]", .valid = false },
        .{ .signature = "[{\"type\":\"reasoning.summary\",\"summary\":\"\",\"id\":null,\"format\":\"\",\"index\":1e400}]", .valid = true },
        .{ .signature = "[{\"type\":\"reasoning.text\",\"text\":\"\",\"signature\":null}]", .valid = true },
        .{ .signature = "[{\"type\":\"reasoning.encrypted\",\"data\":\"\"}]", .valid = true },
    };
    for (cases) |case| {
        const blocks = [_]api.PiContent{ .{ .thinking = .{ .text = "", .signature = case.signature } }, .{ .text = "answer" } };
        const snapshot: api.PiAssistant = .{ .api = "openai-completions", .provider = "fixture", .model = "fixture", .content = &blocks };
        const messages = [_]api.Msg{.{ .role = .assistant, .parts = &.{}, .pi_assistant = &snapshot }};
        const got = try bodyMessages(ar, .{ .model = "fixture", .msgs = &messages }, fixture_spec);
        try std.testing.expectEqual(case.valid, got.array[0].object.get("reasoning_details") != null);
    }
}

fn writeWithFailures(alloc: Allocator) !void {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const ar = arena.allocator();
    const values = [_]pj.Value{ .{ .number = std.math.inf(f64) }, .{ .string = "\xed\xa0\x80" } };
    const blocks = [_]api.PiContent{
        .{ .thinking = .{ .text = "thought", .signature = "[{\"type\":\"reasoning.text\",\"text\":\"hidden\"}]" } },
        .{ .text = "answer" },
        .{ .tool_call = .{ .call = .{ .id = "c", .name = "read", .args = "stale", .pi_args = .{ .array = &values } } } },
    };
    const snapshot: api.PiAssistant = .{ .api = "openai-completions", .provider = "fixture", .model = "fixture", .content = &blocks };
    const messages = [_]api.Msg{.{ .role = .assistant, .parts = &.{}, .pi_assistant = &snapshot }};
    const target = try wire.resolve(ar, fixture_spec);
    _ = try wire.writeBody(ar, .{ .model = "fixture", .msgs = &messages }, &target);
}

test "H3 rich wire and parsed replay metadata propagate every allocation failure" {
    try sweepDeclining(writeWithFailures);
}

test "H3 estimator counts original UTF16 thoughts and ignores failed usage anchors" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    const good: api.PiAssistant = .{ .api = "openai-completions", .provider = "fixture", .model = "fixture",
        .content = &.{.{ .text = "answer" }}, .stop_reason = .done,
        .usage = .{ .in_tok = 10, .out_tok = 2, .cache_read = 3, .cache_write = 4 } };
    const failed: api.PiAssistant = .{ .api = "openai-completions", .provider = "fixture", .model = "fixture",
        .content = &.{.{ .thinking = .{ .text = "abc\xed\xa0\x80", .signature = "reasoning", .redacted = true } }},
        .stop_reason = .err, .usage = .{ .in_tok = 900 } };
    const msgs = [_]api.Msg{
        .{ .role = .assistant, .parts = &.{}, .turn = 1, .pi_assistant = &good },
        .{ .role = .assistant, .parts = &.{}, .turn = 2, .pi_assistant = &failed },
        .{ .role = .user, .parts = &.{.{ .text = "z" }} },
    };
    // Original text is four UTF-16 units, regardless of wire dropping a failed
    // or redacted block. Only the earlier successful usage is an anchor.
    try std.testing.expectEqual(@as(u64, 21), try wire.estimateContextTokens(ar, .{ .model = "fixture", .msgs = &msgs }));
    try std.testing.expectEqual(@as(u64, 1), try wire.estimateContextTokens(ar, .{ .model = "fixture", .msgs = msgs[1..2] }));
}

test "H3 estimator rejects unrepresentable usage sums and accumulated estimates" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    var snapshot: api.PiAssistant = .{ .api = "openai-completions", .provider = "fixture", .model = "fixture",
        .content = &.{.{ .text = "answer" }}, .stop_reason = .done,
        .usage = .{ .in_tok = std.math.maxInt(u64), .out_tok = 1 } };
    const msgs = [_]api.Msg{
        .{ .role = .assistant, .parts = &.{}, .turn = 1, .pi_assistant = &snapshot },
        .{ .role = .user, .parts = &.{.{ .text = "z" }} },
    };
    try std.testing.expectError(error.LimitExceeded, wire.estimateContextTokens(ar, .{ .model = "fixture", .msgs = msgs[0..1] }));
    snapshot.usage.?.out_tok = 0;
    try std.testing.expectError(error.LimitExceeded, wire.estimateContextTokens(ar, .{ .model = "fixture", .msgs = &msgs }));
}

test "H3 user and tool text remove lone units and preserve paired Unicode scalars" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    const msgs = [_]api.Msg{
        .{ .role = .user, .parts = &.{.{ .text = "u\xed\xa0\x80\xf0\x9f\x98\x80\xed\xbf\xbfv" }} },
        .{ .role = .tool, .parts = &.{.{ .tool_result = .{ .id = "c", .output = "t\xed\xa0\xbd\xed\xb8\x80\xed\xa0\x80x" } }} },
    };
    const result = try bodyMessages(ar, .{ .model = "fixture", .msgs = &msgs }, fixture_spec);
    try oh.snap(@src(),
        \\[]u8
        \\  "[{"role":"user","content":[{"type":"text","text":"u😀v"}]},{"role":"tool","content":"t😀x","tool_call_id":"c"}]"
    ).expectEqual(try pj.stringify(ar, result, .{}));
}

test "H3 text conversion rejects invalid bytes before lossy or malformed JSON projection" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    const target = try wire.resolve(ar, fixture_spec);
    const msgs = [_]api.Msg{
        .{ .role = .user, .parts = &.{.{ .text = "\xff" }} },
        .{ .role = .assistant, .parts = &.{.{ .text = "\xff" }} },
        .{ .role = .assistant, .parts = &.{.{ .text = "answer" }}, .thinking = &.{.{ .text = "\xff", .signature = "reasoning" }} },
        .{ .role = .tool, .parts = &.{.{ .tool_result = .{ .id = "c", .output = "\xff" } }} },
    };
    for (msgs) |msg| try std.testing.expectError(error.InvalidUtf8, wire.writeBody(ar, .{ .model = "fixture", .msgs = &.{msg} }, &target));
}

test "H3 rich wire propagates live graph and replay signature encoding and resource failures" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    var blocks = [_]api.PiContent{
        .{ .text = "answer" },
        .{ .tool_call = .{ .call = .{ .id = "c", .name = "read", .args = "stale", .pi_args = .{ .string = "\xff" } } } },
    };
    const snapshot: api.PiAssistant = .{ .api = "openai-completions", .provider = "fixture", .model = "fixture", .content = &blocks };
    const messages = [_]api.Msg{.{ .role = .assistant, .parts = &.{}, .pi_assistant = &snapshot }};
    const req: api.Request = .{ .model = "fixture", .msgs = &messages };
    const target = try wire.resolve(ar, fixture_spec);
    try std.testing.expectError(error.InvalidUtf8, wire.writeBody(ar, req, &target));
    blocks[1] = .{ .thinking = .{ .text = "raw", .signature = "\xff" } };
    try std.testing.expectError(error.InvalidUtf8, wire.writeBody(ar, req, &target));
    const too_deep = try ar.alloc(u8, 260);
    @memset(too_deep[0..130], '[');
    @memset(too_deep[130..], ']');
    blocks[1] = .{ .thinking = .{ .text = "raw", .signature = too_deep } };
    try std.testing.expectError(error.LimitExceeded, wire.writeBody(ar, req, &target));
}

// Actual Pi 0.85.1 stdout: bundle-b-numbers-reference.json, numeric rows.
// Both compaction.estimateContextTokens and pi-ai's provider estimator agree;
// reply limits below are actual clampMaxTokensToContext results (5000/1000).
const bundle_b_spec: wire.Spec = .{ .id = "fixture", .provider = "fixture", .reasoning = true,
    .context_window = 5000, .max_tokens = 1000 };
const bundle_b_wide: u64 = 18446744073709549568;

test "Bundle B2 nonzero totalTokens overrides components in estimate and provider reply clamp" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    const target = try wire.resolve(ar, bundle_b_spec);
    // Include the zero-total fallback control so a fix cannot simply use
    // tot_tok unconditionally. Missing totalTokens projects to the same zero.
    for ([_]u64{ 0, 700 }) |total| {
        const snapshot: api.PiAssistant = .{ .api = "openai-completions", .provider = "fixture", .model = "fixture",
            .content = &.{.{ .text = "answer" }}, .stop_reason = .done,
            .usage = .{ .in_tok = 10, .out_tok = 2, .cache_read = 3, .cache_write = 4, .tot_tok = total } };
        const msgs = [_]api.Msg{
            .{ .role = .assistant, .parts = &.{}, .turn = 1, .pi_assistant = &snapshot },
            .{ .role = .user, .parts = &.{.{ .text = "z" }} },
        };
        const req: api.Request = .{ .model = "fixture", .msgs = &msgs };
        try std.testing.expectEqual(@as(u64, if (total == 0) 20 else 701), try wire.estimateContextTokens(ar, req));
        try std.testing.expectEqual(@as(u64, if (total == 0) 884 else 203), try wire.replyLimit(ar, req, &target));
        const body = try wire.writeBody(ar, req, &target);
        var parsed = try pj.parseStrict(ar, body, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(@as(f64, if (total == 0) 884 else 203), parsed.value.object.get("max_completion_tokens").?.number);
    }
}

test "Bundle B2 authoritative totalTokens avoids unused component overflow during grouping" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    const target = try wire.resolve(ar, bundle_b_spec);
    const snapshot: api.PiAssistant = .{ .api = "openai-completions", .provider = "fixture", .model = "fixture",
        .content = &.{.{ .text = "answer" }}, .stop_reason = .done,
        .usage = .{ .in_tok = bundle_b_wide, .out_tok = bundle_b_wide, .cache_read = 3, .cache_write = 4, .tot_tok = 700 } };
    const msgs = [_]api.Msg{
        .{ .role = .assistant, .parts = &.{}, .turn = 1, .pi_assistant = &snapshot },
        .{ .role = .user, .parts = &.{.{ .text = "z" }} },
    };
    const req: api.Request = .{ .model = "fixture", .msgs = &msgs };
    try std.testing.expectEqual(@as(u64, 701), try wire.estimateContextTokens(ar, req));
    try std.testing.expectEqual(@as(u64, 203), try wire.replyLimit(ar, req, &target));
    // Only the token estimate/clamp is compared with Pi here. pz's existing
    // normalized user-part array differs from Pi's source-string shape; that
    // generic representation finding is deferred, not changed by this bundle.
    try oh.snap(@src(),
        \\[]u8
        \\  "[{"role":"assistant","content":"answer"},{"role":"user","content":[{"type":"text","text":"z"}]}]"
    ).expectEqual(try pj.stringify(ar, try bodyMessages(ar, req, bundle_b_spec), .{}));
}

test "Bundle B2 failed and aborted usage overflow cannot reject grouping or next request" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    const target = try wire.resolve(ar, bundle_b_spec);
    const good: api.PiAssistant = .{ .api = "openai-completions", .provider = "fixture", .model = "fixture",
        .content = &.{.{ .text = "answer" }}, .stop_reason = .done, .usage = .{ .in_tok = 17, .tot_tok = 17 } };
    for ([_]api.StopReason{ .err, .canceled }) |stop| {
        const failed: api.PiAssistant = .{ .api = "openai-completions", .provider = "fixture", .model = "fixture",
            .content = &.{.{ .thinking = .{ .text = "abcd", .signature = "reasoning" } }}, .stop_reason = stop,
            .usage = .{ .in_tok = bundle_b_wide, .out_tok = bundle_b_wide, .cache_read = 3, .cache_write = 4 } };
        const msgs = [_]api.Msg{
            .{ .role = .assistant, .parts = &.{}, .turn = 1, .pi_assistant = &good },
            .{ .role = .assistant, .parts = &.{}, .turn = 2, .pi_assistant = &failed },
            .{ .role = .user, .parts = &.{.{ .text = "z" }} },
        };
        for ([_]usize{ 0, 1 }) |start| {
            const req: api.Request = .{ .model = "fixture", .msgs = msgs[start..] };
            // Failed thought counts as one token, but its overflowing usage
            // must never be evaluated. Earlier valid usage is still an anchor.
            try std.testing.expectEqual(@as(u64, if (start == 0) 19 else 2), try wire.estimateContextTokens(ar, req));
            try std.testing.expectEqual(@as(u64, if (start == 0) 885 else 902), try wire.replyLimit(ar, req, &target));
            const got = try bodyMessages(ar, req, bundle_b_spec);
            try std.testing.expectEqual(@as(usize, if (start == 0) 2 else 1), got.array.len);
            const user_parts = got.array[got.array.len - 1].object.get("content").?.array;
            try std.testing.expectEqualStrings("z", user_parts[0].object.get("text").?.string);
        }
    }
}

const bundle_b_owned_spec: wire.Spec = .{
    .api = "openai-completions", .provider = "fixture-owned", .id = "fixture-owned",
    .thinking_level_map = .{ .low = .{ .value = "low-owned" }, .high = .{ .value = "high-owned" } },
    .compat = .{ .entries = &.{
        .{ .key = "chatTemplateKwargs", .value = .{ .object = &.{
            .{ .key = "literal", .value = .{ .string = "owned-literal" } },
            .{ .key = "enabled", .value = .{ .object = &.{.{ .key = "$var", .value = .{ .string = "thinking.enabled" } }} } },
        } } },
        .{ .key = "chatTemplateArgs", .value = .{ .object = &.{.{ .key = "effort", .value = .{ .string = "owned-arg" } }} } },
        .{ .key = "openRouterRouting", .value = .{ .object = &.{.{ .key = "provider", .value = .{ .string = "owned-route" } }} } },
        .{ .key = "thinkingTokenBudgetField", .value = .{ .string = "owned_budget" } },
        .{ .key = "vllmPriority", .value = .{ .integer = 3 } },
    } },
    .sampling_params = &.{
        .{ .key = "temperature", .value = .{ .float = 0.5 } },
        .{ .key = "top_p", .value = .{ .float = 0.9 } },
    },
};

fn bundleBResolveGeneral(alloc: Allocator) !void {
    // Intentionally no ArenaAllocator: resolve itself must roll back every
    // partial allocation when handed a general-purpose allocator.
    var target = try wire.resolve(alloc, bundle_b_owned_spec);
    defer target.deinit(alloc);
    try std.testing.expectEqualStrings("fixture-owned", target.id);
    try std.testing.expectEqualStrings("high-owned", target.levels.?.wire("high").?);
    try std.testing.expectEqualStrings("owned_budget", target.compat.budget_field.?);
    try std.testing.expectEqual(@as(usize, 2), target.sampling.len);
    // The implicit budget-field default must be owned too: deinit cannot free
    // a string literal, and OOM during default construction must roll back.
    var defaults = try wire.resolve(alloc, .{ .id = "defaults", .provider = "fixture", .compat = .{ .entries = &.{
        .{ .key = "supportsThinkingTokenBudget", .value = .{ .bool = true } },
    } } });
    defer defaults.deinit(alloc);
    try std.testing.expectEqualStrings("thinking_token_budget", defaults.compat.budget_field.?);
}

test "Bundle B4 resolve rich owned resources survive general allocator success and every OOM" {
    try bundleBResolveGeneral(a);
    try sweepDeclining(bundleBResolveGeneral);
}

fn bundleBResolveRejected(alloc: Allocator) !void {
    // A late compatibility validation failure follows allocated templates.
    var bad_compat = bundle_b_owned_spec;
    bad_compat.compat = .{ .entries = &.{
        bundle_b_owned_spec.compat.entries[0],
        .{ .key = "thinkingFormat", .value = .{ .string = "made-up" } },
    } };
    if (wire.resolve(alloc, bad_compat)) |value| {
        var target = value;
        target.deinit(alloc);
        return error.ExpectedUnknownCompat;
    } else |err| switch (err) {
        error.UnknownCompat => {},
        else => return err,
    }
    // A later sampling failure follows full compat and one valid sample.
    var bad_sampling = bundle_b_owned_spec;
    bad_sampling.sampling_params = &.{
        bundle_b_owned_spec.sampling_params[0],
        .{ .key = "unsupported", .value = .other },
    };
    if (wire.resolve(alloc, bad_sampling)) |value| {
        var target = value;
        target.deinit(alloc);
        return error.ExpectedUnknownSamplingParam;
    } else |err| switch (err) {
        error.UnknownSamplingParam => {},
        else => return err,
    }
}

test "Bundle B4 resolve late compat and sampling rejection clean all general allocator resources" {
    try sweepDeclining(bundleBResolveRejected);
}
