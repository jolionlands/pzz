//! Replay of the pi-ai 0.85.1 `openai-completions` oracles against pz's Pi-profile request (CORE A2).
//!
//! * `pi_wire_reference.json` is `request-diff-r1/oracle/openai_completions_reference.json` byte for
//!   byte: 202 wire bodies from the installed `streamSimple` over 23 model families, 10 context shapes
//!   and 7 reasoning levels.
//! * `pi_wire_extra_reference.json` is the output of `tools/pi_wire_oracle/extra_oracle.mjs`: the shapes
//!   a pz session produces that the base oracle lacks (several tool calls in a turn, orphaned calls,
//!   thinking replay, every compat key pz implements, every thinking format, provider detection, the
//!   usage branch of the reply-length estimate) plus direct `clampMaxTokensToContext` vectors.
//!
//! Every case is replayed from its model JSON through the same path a session uses: a models.json text,
//! `models_json.parse`, `resolveModelTarget`, `pi_wire.specFromTarget`, `openai_compat.Client.init` and
//! `Client.chatBody`. The request is built twice: `plain` (one pz message per pi message) and `pz` (the
//! shape the loop stores: one message per text chunk, one per tool call, the tool result right after its
//! call, a turn number on every assistant message). Bodies are compared as parsed JSON (key order is not
//! model-visible); tool-call `arguments` are strings, so they are compared byte for byte.
//!
//! The `<untrusted-input>` guard is not in these requests: the replay builds the request itself, which is
//! the guard switched off (`skip_prompt_guard` removes it from user prompts and the guard line; the loop
//! still wraps tool results, and the replay passes them unwrapped).
//!
//! Both fixtures are pi-ai 0.85.1 oracles. P-19 moved the writer to pi-ai 1.4.0's compat defaults,
//! whose only body-visible change for these cases is `supportsStrictMode: false` for every provider
//! (`apply140CompatDefaults`, pinned by `PI140-P19 the oracle's strict default is the only adjusted key`).
const std = @import("std");
const testing = std.testing;
const providers = @import("api.zig");
const models_json = @import("models_json.zig");
const pi_wire = @import("pi_wire.zig");
const oc = @import("openai_compat.zig");
const pi_args = @import("../tools/pi_args.zig");

const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;
const Allocator = std.mem.Allocator;

const base_text = @embedFile("pi_wire_reference.json");
const extra_text = @embedFile("pi_wire_extra_reference.json");
const base_sha = "fd8813c514bf861251b007b650bf7446edcd078d2a7631d87cea35f45da4e3a5";
const extra_sha = "5af7f2fd339a150f524e4463bb00fcad949d4bf6b20333bb5fe2741fc357bce2";
const base_cases: usize = 202;
const extra_cases: usize = 374;
const clamp_vectors: usize = 10;
/// Oracle cases whose user message is a bare string: pz's messages are always parts.
const string_user_cases: usize = 3;

// ---- small JSON helpers -----------------------------------------------------------------------

fn parseValue(a: Allocator, text: []const u8) !Value {
    return std.json.parseFromSliceLeaky(Value, a, text, .{});
}

fn strOf(o: ObjectMap, key: []const u8) ?[]const u8 {
    const v = o.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn intOf(o: ObjectMap, key: []const u8) ?i64 {
    const v = o.get(key) orelse return null;
    return switch (v) {
        .integer => |i| i,
        .float => |f| @intFromFloat(f),
        else => null,
    };
}

fn numEql(a: Value, b: Value) bool {
    const x: f64 = switch (a) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch return false,
        else => return false,
    };
    const y: f64 = switch (b) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch return false,
        else => return false,
    };
    return x == y;
}

fn isNum(v: Value) bool {
    return v == .integer or v == .float or v == .number_string;
}

fn jsonEql(a: Value, b: Value) bool {
    if (isNum(a) or isNum(b)) return isNum(a) and isNum(b) and numEql(a, b);
    return switch (a) {
        .null => b == .null,
        .bool => |x| b == .bool and b.bool == x,
        .string => |x| b == .string and std.mem.eql(u8, x, b.string),
        .array => |x| blk: {
            if (b != .array or x.items.len != b.array.items.len) break :blk false;
            for (x.items, b.array.items) |l, r| if (!jsonEql(l, r)) break :blk false;
            break :blk true;
        },
        .object => |x| blk: {
            if (b != .object or x.count() != b.object.count()) break :blk false;
            for (x.keys(), x.values()) |k, v| {
                const other = b.object.get(k) orelse break :blk false;
                if (!jsonEql(v, other)) break :blk false;
            }
            break :blk true;
        },
        else => false,
    };
}

/// The path of the first difference, for the failure message.
fn diffPath(a: Allocator, got: Value, want: Value, path: []const u8) Allocator.Error![]const u8 {
    if (jsonEql(got, want)) return "";
    if (got == .object and want == .object) {
        for (want.object.keys(), want.object.values()) |k, w| {
            const g = got.object.get(k) orelse return std.fmt.allocPrint(a, "{s}.{s}: missing (want {s})", .{ path, k, try brief(a, w) });
            if (!jsonEql(g, w)) return diffPath(a, g, w, try std.fmt.allocPrint(a, "{s}.{s}", .{ path, k }));
        }
        for (got.object.keys(), got.object.values()) |k, g| {
            if (want.object.get(k) == null) return std.fmt.allocPrint(a, "{s}.{s}: unexpected (got {s})", .{ path, k, try brief(a, g) });
        }
    }
    if (got == .array and want == .array) {
        if (got.array.items.len != want.array.items.len) {
            return std.fmt.allocPrint(a, "{s}: {d} items, want {d}; got {s}; want {s}", .{ path, got.array.items.len, want.array.items.len, try brief(a, got), try brief(a, want) });
        }
        for (got.array.items, want.array.items, 0..) |g, w, i| {
            if (!jsonEql(g, w)) return diffPath(a, g, w, try std.fmt.allocPrint(a, "{s}[{d}]", .{ path, i }));
        }
    }
    return std.fmt.allocPrint(a, "{s}: got {s}; want {s}", .{ path, try brief(a, got), try brief(a, want) });
}

fn brief(a: Allocator, v: Value) Allocator.Error![]const u8 {
    const text = std.json.Stringify.valueAlloc(a, v, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
    };
    return if (text.len > 600) text[0..600] else text;
}

fn pretty(a: Allocator, v: Value) ![]const u8 {
    return std.json.Stringify.valueAlloc(a, v, .{ .whitespace = .indent_2 });
}

// ---- case -> pz request -------------------------------------------------------------------------

const Shape = enum { plain, pz };

const CaseOpts = struct { level: ?[]const u8 = null, max_tokens: ?u32 = null, temperature: ?f32 = null };

fn caseOpts(c: ObjectMap) CaseOpts {
    var out: CaseOpts = .{};
    if (c.get("options")) |ov| {
        if (ov == .object) {
            out.level = strOf(ov.object, "reasoning");
            if (intOf(ov.object, "maxTokens")) |n| out.max_tokens = @intCast(n);
            if (ov.object.get("temperature")) |t| switch (t) {
                .float => |f| out.temperature = @floatCast(f),
                .integer => |i| out.temperature = @floatFromInt(i),
                else => {},
            };
        }
    } else {
        out.level = strOf(c, "reasoning");
    }
    return out;
}

fn budgetOf(level: []const u8) u32 {
    const table = [_]struct { []const u8, u32 }{
        .{ "minimal", 1024 }, .{ "low", 4096 },    .{ "medium", 10240 },
        .{ "high", 32768 },   .{ "xhigh", 65536 }, .{ "max", 131072 },
    };
    for (table) |e| if (std.mem.eql(u8, e[0], level)) return e[1];
    unreachable;
}

fn optsFor(co: CaseOpts) providers.Opts {
    var o: providers.Opts = .{ .max_out = co.max_tokens, .temp = co.temperature };
    if (co.level) |lv| {
        o.thinking = .budget;
        o.thinking_budget = budgetOf(lv);
    } else o.thinking = .off;
    return o;
}

const Builder = struct {
    a: Allocator,
    shape: Shape,
    provider: []const u8,
    api: []const u8,
    id: []const u8,
    raw: ?ObjectMap,
    msgs: std.ArrayList(providers.Msg) = .empty,
    turn: u32 = 0,

    fn parts(self: *Builder, items: []const providers.Part) ![]const providers.Part {
        return self.a.dupe(providers.Part, items);
    }

    fn argsText(self: *Builder, id: []const u8, arguments: Value) ![]const u8 {
        if (self.raw) |r| if (strOf(r, id)) |text| return text;
        return pretty(self.a, arguments);
    }

    fn user(self: *Builder, m: ObjectMap) !void {
        self.turn += 1;
        var list: std.ArrayList(providers.Part) = .empty;
        const content = m.get("content").?;
        switch (content) {
            .string => |s| try list.append(self.a, .{ .text = s }),
            .array => |blocks| for (blocks.items) |b| {
                const bo = b.object;
                if (std.mem.eql(u8, strOf(bo, "type").?, "text")) {
                    try list.append(self.a, .{ .text = strOf(bo, "text").? });
                } else {
                    try list.append(self.a, .{ .image = .{ .mime_type = strOf(bo, "mimeType").?, .data = strOf(bo, "data").? } });
                }
            },
            else => return error.BadCase,
        }
        try self.msgs.append(self.a, .{ .role = .user, .parts = try list.toOwnedSlice(self.a) });
    }

    fn toolResult(self: *Builder, m: ObjectMap) !void {
        var text: std.ArrayList(u8) = .empty;
        var first = true;
        for (m.get("content").?.array.items) |b| {
            if (!first) try text.append(self.a, '\n');
            first = false;
            try text.appendSlice(self.a, strOf(b.object, "text") orelse return error.UnsupportedToolResultImage);
        }
        const part: providers.Part = .{ .tool_result = .{
            .id = strOf(m, "toolCallId").?,
            .output = try text.toOwnedSlice(self.a),
            .is_err = (m.get("isError") orelse Value{ .bool = false }).bool,
        } };
        try self.msgs.append(self.a, .{ .role = .tool, .parts = try self.parts(&.{part}) });
    }

    fn usageTokens(m: ObjectMap) ?u64 {
        const usage = (m.get("usage") orelse return null).object;
        const n = intOf(usage, "totalTokens") orelse return null;
        return if (n > 0) @intCast(n) else null;
    }

    /// An assistant message and the tool results that follow it.
    fn assistant(self: *Builder, m: ObjectMap, results: []const Value) !void {
        self.turn += 1;
        const turn = self.turn;
        const foreign = !(std.mem.eql(u8, strOf(m, "provider") orelse "", self.provider) and
            std.mem.eql(u8, strOf(m, "api") orelse "", self.api) and
            std.mem.eql(u8, strOf(m, "model") orelse "", self.id));
        var thinking: std.ArrayList(providers.Thinking) = .empty;
        for (m.get("content").?.array.items) |b| {
            if (!std.mem.eql(u8, strOf(b.object, "type").?, "thinking")) continue;
            try thinking.append(self.a, .{
                .text = strOf(b.object, "thinking").?,
                .signature = strOf(b.object, "thinkingSignature") orelse "",
                .foreign = foreign,
            });
        }
        const usage = usageTokens(m);
        const first_msg = self.msgs.items.len;
        switch (self.shape) {
            .plain => {
                var list: std.ArrayList(providers.Part) = .empty;
                for (m.get("content").?.array.items) |b| {
                    const t = strOf(b.object, "type").?;
                    if (std.mem.eql(u8, t, "text")) {
                        try list.append(self.a, .{ .text = strOf(b.object, "text").? });
                    } else if (std.mem.eql(u8, t, "toolCall")) {
                        const id = strOf(b.object, "id").?;
                        try list.append(self.a, .{ .tool_call = .{
                            .id = id,
                            .name = strOf(b.object, "name").?,
                            .args = try self.argsText(id, b.object.get("arguments").?),
                        } });
                    }
                }
                try self.msgs.append(self.a, .{ .role = .assistant, .parts = try list.toOwnedSlice(self.a), .thinking = try thinking.toOwnedSlice(self.a), .usage_tokens = usage, .turn = turn });
                for (results) |r| try self.toolResult(r.object);
            },
            .pz => {
                var next_result: usize = 0;
                var pending_thinking = try thinking.toOwnedSlice(self.a);
                for (m.get("content").?.array.items) |b| {
                    const t = strOf(b.object, "type").?;
                    if (std.mem.eql(u8, t, "text")) {
                        const text = strOf(b.object, "text").?;
                        var at: usize = 0;
                        while (at < text.len) {
                            var end = @min(at + 3, text.len);
                            while (end < text.len and (text[end] & 0xC0) == 0x80) end += 1;
                            try self.msgs.append(self.a, .{ .role = .assistant, .parts = try self.parts(&.{.{ .text = text[at..end] }}), .thinking = pending_thinking, .turn = turn });
                            pending_thinking = &.{};
                            at = end;
                        }
                    } else if (std.mem.eql(u8, t, "toolCall")) {
                        const id = strOf(b.object, "id").?;
                        try self.msgs.append(self.a, .{ .role = .assistant, .parts = try self.parts(&.{.{ .tool_call = .{
                            .id = id,
                            .name = strOf(b.object, "name").?,
                            .args = try self.argsText(id, b.object.get("arguments").?),
                        } }}), .thinking = pending_thinking, .turn = turn });
                        pending_thinking = &.{};
                        if (next_result < results.len and std.mem.eql(u8, strOf(results[next_result].object, "toolCallId").?, id)) {
                            try self.toolResult(results[next_result].object);
                            next_result += 1;
                        }
                    }
                }
                if (pending_thinking.len > 0 or self.msgs.items.len == first_msg) {
                    try self.msgs.append(self.a, .{ .role = .assistant, .parts = &.{}, .thinking = pending_thinking, .turn = turn });
                }
                for (results[next_result..]) |r| try self.toolResult(r.object);
                // The usage rides on the last assistant message of the turn, the way the loop stores it.
                if (usage != null) {
                    var k = self.msgs.items.len;
                    while (k > first_msg) {
                        k -= 1;
                        if (self.msgs.items[k].role == .assistant) {
                            self.msgs.items[k].usage_tokens = usage;
                            break;
                        }
                    }
                }
            },
        }
        const stop = strOf(m, "stopReason") orelse "";
        const failed = std.mem.eql(u8, stop, "error") or std.mem.eql(u8, stop, "aborted");
        for (self.msgs.items[first_msg..]) |*msg| {
            if (msg.role == .assistant) msg.failed = failed;
        }
    }
};

fn buildRequest(a: Allocator, shape: Shape, model: ObjectMap, ctx: ObjectMap, co: CaseOpts, raw: ?Value) !providers.Request {
    var b: Builder = .{
        .a = a,
        .shape = shape,
        .provider = strOf(model, "provider").?,
        .api = strOf(model, "api").?,
        .id = strOf(model, "id").?,
        .raw = if (raw) |r| (if (r == .object) r.object else null) else null,
    };
    if (ctx.get("systemPrompt")) |sp| {
        try b.msgs.append(a, .{ .role = .system, .parts = try b.parts(&.{.{ .text = sp.string }}) });
    }
    const messages = ctx.get("messages").?.array.items;
    var i: usize = 0;
    while (i < messages.len) : (i += 1) {
        const m = messages[i].object;
        const role = strOf(m, "role").?;
        if (std.mem.eql(u8, role, "user")) {
            try b.user(m);
        } else if (std.mem.eql(u8, role, "assistant")) {
            var j = i + 1;
            while (j < messages.len and std.mem.eql(u8, strOf(messages[j].object, "role").?, "toolResult")) j += 1;
            try b.assistant(m, messages[i + 1 .. j]);
            i = j - 1;
        } else {
            try b.toolResult(m);
        }
    }
    var tools: std.ArrayList(providers.Tool) = .empty;
    if (ctx.get("tools")) |tv| for (tv.array.items) |t| {
        try tools.append(a, .{
            .name = strOf(t.object, "name").?,
            .desc = strOf(t.object, "description") orelse "",
            .schema = try pretty(a, t.object.get("parameters").?),
        });
    };
    return .{
        .model = b.id,
        .msgs = try b.msgs.toOwnedSlice(a),
        .tools = try tools.toOwnedSlice(a),
        .opts = optsFor(co),
        .session_id = "oracle-session",
    };
}

// ---- case -> pz client ----------------------------------------------------------------------------

/// The models.json a user would write for the oracle's model.
fn modelsJsonText(a: Allocator, model: ObjectMap) ![]const u8 {
    var m: ObjectMap = .empty;
    try m.put(a, "id", model.get("id").?);
    for ([_][]const u8{ "reasoning", "input", "contextWindow", "maxTokens", "compat", "thinkingLevelMap", "samplingParams" }) |key| {
        if (model.get(key)) |v| try m.put(a, key, v);
    }
    var list: std.json.Array = .init(a);
    try list.append(.{ .object = m });
    var p: ObjectMap = .empty;
    try p.put(a, "baseUrl", model.get("baseUrl").?);
    try p.put(a, "api", .{ .string = "openai-completions" });
    try p.put(a, "models", .{ .array = list });
    var providers_map: ObjectMap = .empty;
    try providers_map.put(a, strOf(model, "provider").?, .{ .object = p });
    var root: ObjectMap = .empty;
    try root.put(a, "providers", .{ .object = providers_map });
    return std.json.Stringify.valueAlloc(a, Value{ .object = root }, .{});
}

fn bodyViaClient(a: Allocator, model: ObjectMap, req: providers.Request) ![]u8 {
    const text = try modelsJsonText(a, model);
    var cfg = try models_json.parse(testing.allocator, text);
    defer cfg.deinit();
    const provider_name = strOf(model, "provider").?;
    const id = strOf(model, "id").?;
    var target = (try models_json.resolveModelTarget(testing.allocator, cfg.get(provider_name).?, id)).?;
    defer target.deinit(testing.allocator);
    var spec = pi_wire.specFromTarget(provider_name, id, target);
    // models.json cannot say `maxTokens: 0` (Pi refuses it; pz reads 0 as "not written").
    if ((intOf(model, "maxTokens") orelse 1) == 0) spec.max_tokens = 0;
    var client = try oc.Client.init(testing.allocator, .{ .dialect = .chat_completions, .base_url = target.base_url, .pi = spec });
    defer client.deinit();
    return client.chatBody(a, req);
}

fn hasStringUser(ctx: ObjectMap) bool {
    for (ctx.get("messages").?.array.items) |m| {
        if (!std.mem.eql(u8, strOf(m.object, "role").?, "user")) continue;
        if (m.object.get("content").? == .string) return true;
    }
    return false;
}

/// Replace every bare-string user content of the expected body by the one-part array pz sends.
fn wrapStringUsers(a: Allocator, want: Value) !void {
    const messages = want.object.get("messages").?;
    for (messages.array.items) |*msg| {
        if (!std.mem.eql(u8, strOf(msg.object, "role") orelse "", "user")) continue;
        const content = msg.object.getPtr("content").?;
        if (content.* != .string) continue;
        var part: ObjectMap = .empty;
        try part.put(a, "type", .{ .string = "text" });
        try part.put(a, "text", content.*);
        var list: std.json.Array = .init(a);
        try list.append(.{ .object = part });
        content.* = .{ .array = list };
    }
}

/// Null when pz's body equals the oracle's, else a description of the first difference.
fn checkCase(a: Allocator, shape: Shape, c: ObjectMap) !?[]const u8 {
    var cs = std.heap.ArenaAllocator.init(testing.allocator);
    defer cs.deinit();
    const ca = cs.allocator();
    const model = c.get("model").?.object;
    const ctx = c.get("contextInput").?.object;
    const req = try buildRequest(ca, shape, model, ctx, caseOpts(c), c.get("rawArguments"));
    const body = bodyViaClient(ca, model, req) catch |err| return try std.fmt.allocPrint(a, "pz failed: {s}", .{@errorName(err)});
    const got = parseValue(ca, body) catch return try std.fmt.allocPrint(a, "pz body is not JSON: {s}", .{if (body.len > 200) body[0..200] else body});
    const want = c.get("body").?;
    if (want == .null) return "oracle has no body";
    if (hasStringUser(ctx)) try wrapStringUsers(a, want);
    try apply140CompatDefaults(want, model);
    if (jsonEql(got, want)) return null;
    return try diffPath(a, got, want, "body");
}

/// pi 1.4.0 C.2: `detectCompat` sets `supportsStrictMode: false` for every provider, so the
/// request's tool definitions carry no `strict` flag unless the model declares
/// `compat.supportsStrictMode: true`. The fixtures are the 0.85.1 oracles (file header), which
/// recorded the old default; the flag they hold is the one documented difference.
fn apply140CompatDefaults(want: Value, model: ObjectMap) !void {
    if (declaresStrictMode(model)) return;
    const tools = want.object.get("tools") orelse return;
    if (tools != .array) return;
    for (tools.array.items) |tool| {
        if (tool != .object) continue;
        const function = tool.object.getPtr("function") orelse continue;
        if (function.* != .object) continue;
        _ = function.object.orderedRemove("strict");
        // pi 1.4.0 also leaves a tool's `strict` out of `cache_control`-free definitions, so
        // the only recorded difference is the key itself.
    }
}

fn declaresStrictMode(model: ObjectMap) bool {
    const compat = model.get("compat") orelse return false;
    if (compat != .object) return false;
    const v = compat.object.get("supportsStrictMode") orelse return false;
    return v == .bool and v.bool;
}

fn replay(text: []const u8, shape: Shape, expect_cases: usize) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try parseValue(a, text);
    const cases = root.object.get("cases").?.array.items;
    try testing.expectEqual(expect_cases, cases.len);
    var failed: usize = 0;
    for (cases) |cv| {
        if (cv.object.get("error")) |e| if (e != .null) return error.OracleCaseErrored;
        if (try checkCase(a, shape, cv.object)) |msg| {
            failed += 1;
            if (failed <= 8) std.debug.print("CA2 [{s}] {s}: {s}\n", .{ @tagName(shape), strOf(cv.object, "name").?, msg });
        }
    }
    if (failed != 0) {
        std.debug.print("CA2 [{s}] {d} of {d} cases differ\n", .{ @tagName(shape), failed, cases.len });
        return error.OracleMismatch;
    }
}

// CORE-06: replay the verified increment-0 R contexts (including failed content/usage)
// through the same client path, in both message shapes. No decoder semantics are synthesized here.
fn c06Replay(shape: Shape) !void {
    const text = @embedFile("core06_turn_reference.json");
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(text, &digest, .{});
    try testing.expectEqualStrings("710fced89ea9b2b51c007b660488adae59fc0ed5dbc747d3e23ffd6718a23bea", &std.fmt.bytesToHex(digest, .lower));
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = (try parseValue(a, text)).object;
    try testing.expectEqual(@as(i64, 39), intOf(root, "caseCount").?);
    var cases: usize = 0;
    var requests: usize = 0;
    var estimates: usize = 0;
    var bad: usize = 0;
    for (root.get("cases").?.array.items) |cv| {
        const c = cv.object;
        if (!std.mem.startsWith(u8, strOf(c, "group").?, "R-")) continue;
        cases += 1;
        const model = c.get("input").?.object.get("model").?.object;
        const streams = c.get("streamCalls").?.array.items;
        for (c.get("requests").?.array.items) |rv| {
            const r = rv.object;
            const index: usize = @intCast(intOf(r, "streamCall").? - 1);
            const stream = streams[index].object;
            const req = try buildRequest(a, shape, model, stream.get("context").?.object, .{}, null);
            const body = try bodyViaClient(a, model, req);
            const got = try parseValue(a, body);
            const want = r.get("body").?;
            // Same 1.4.0 compat delta as the CA2 replay above.
            try apply140CompatDefaults(want, model);
            if (!jsonEql(got, want)) {
                bad += 1;
                std.debug.print("C06 [{s}] {s} request {d}: {s}\n", .{ @tagName(shape), strOf(c, "id").?, index + 1, try diffPath(a, got, want, "body") });
            }
            requests += 1;
            if (std.mem.eql(u8, strOf(c, "group").?, "R-EST")) {
                const expected: u64 = @intCast(intOf(stream.get("estimate").?.object, "tokens").?);
                try testing.expectEqual(expected, try pi_wire.estimateContextTokens(a, req));
                estimates += 1;
            }
        }
    }
    try testing.expectEqual(@as(usize, 0), bad);
    // R-CONT is included in the inventory but deliberately makes no request.
    const summary = try std.fmt.allocPrint(a, "cases={d} requests={d} estimates={d}", .{ cases, requests, estimates });
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "cases=17 requests=31 estimates=4"
    ).expectEqual(summary);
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

test "C06 R request exclusion and pre-filter estimates plain" {
    try c06Replay(.plain);
}

test "C06 R request exclusion and pre-filter estimates streamed" {
    try c06Replay(.pz);
}

// ---- tests --------------------------------------------------------------------------------------

test "CA2 oracle fixtures are pinned" {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(base_text, &digest, .{});
    try testing.expectEqualStrings(base_sha, &std.fmt.bytesToHex(digest, .lower));
    std.crypto.hash.sha2.Sha256.hash(extra_text, &digest, .{});
    try testing.expectEqualStrings(extra_sha, &std.fmt.bytesToHex(digest, .lower));

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = (try parseValue(a, base_text)).object;
    try testing.expectEqual(@as(i64, base_cases), intOf(base, "total").?);
    try testing.expectEqual(base_cases, base.get("cases").?.array.items.len);
    var strings: usize = 0;
    for (base.get("cases").?.array.items) |c| {
        if (hasStringUser(c.object.get("contextInput").?.object)) strings += 1;
    }
    try testing.expectEqual(string_user_cases, strings);
    const extra = (try parseValue(a, extra_text)).object;
    try testing.expectEqual(@as(i64, extra_cases), intOf(extra, "total").?);
    try testing.expectEqual(extra_cases, extra.get("cases").?.array.items.len);
    try testing.expectEqual(@as(i64, clamp_vectors), intOf(extra, "clampTotal").?);
    try testing.expectEqual(clamp_vectors, extra.get("clamps").?.array.items.len);
}

// P-19 / C.2: the 1.4.0 `supportsStrictMode: false` default is the one place the 0.85.1
// oracles' bodies are adjusted before comparison. Pin how many cases it touches and that no
// fixture model declares the flag, so the adjustment can never hide a second difference.
test "PI140-P19 the oracle's strict default is the only adjusted key" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const expected = [_]struct { text: []const u8, cases: usize }{
        .{ .text = base_text, .cases = 41 },
        .{ .text = extra_text, .cases = 157 },
    };
    for (expected) |fx| {
        var carrying: usize = 0;
        var declared: usize = 0;
        for ((try parseValue(a, fx.text)).object.get("cases").?.array.items) |cv| {
            const c = cv.object;
            const body = c.get("body") orelse continue;
            if (body == .null) continue;
            if (declaresStrictMode(c.get("model").?.object)) declared += 1;
            const tools = body.object.get("tools") orelse continue;
            if (tools != .array) continue;
            var any = false;
            for (tools.array.items) |t| {
                if (t != .object) continue;
                const f = t.object.get("function") orelse continue;
                if (f == .object and f.object.get("strict") != null) any = true;
            }
            if (any) carrying += 1;
        }
        try testing.expectEqual(fx.cases, carrying);
        try testing.expectEqual(@as(usize, 0), declared);
    }
}

test "CA2 replay: all 202 oracle bodies, one pz message per pi message" {
    try replay(base_text, .plain, base_cases);
}

test "CA2 replay: all 202 oracle bodies, messages shaped the way the loop stores them" {
    try replay(base_text, .pz, base_cases);
}

test "CA2 replay: extra oracle bodies, one pz message per pi message" {
    try replay(extra_text, .plain, extra_cases);
}

test "CA2 replay: extra oracle bodies, messages shaped the way the loop stores them" {
    try replay(extra_text, .pz, extra_cases);
}

test "CA2 reply length and context estimate equal pi-ai's clampMaxTokensToContext vectors" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = (try parseValue(a, extra_text)).object;
    var bad: usize = 0;
    for (root.get("clamps").?.array.items) |vv| {
        const v = vv.object;
        const model = v.get("model").?.object;
        const spec: pi_wire.Spec = .{
            .id = strOf(model, "id").?,
            .provider = strOf(model, "provider").?,
            .base_url = strOf(model, "baseUrl").?,
            .context_window = @intCast(intOf(model, "contextWindow").?),
            .max_tokens = @intCast(intOf(model, "maxTokens").?),
        };
        const wire = try pi_wire.resolve(a, spec);
        var req = try buildRequest(a, .plain, model, v.get("contextInput").?.object, .{}, null);
        req.opts.max_out = @intCast(intOf(v, "maxTokens").?);
        const tokens = try pi_wire.estimateContextTokens(a, req);
        const limit = try pi_wire.replyLimit(a, req, &wire);
        if (tokens != @as(u64, @intCast(intOf(v, "tokens").?)) or limit != @as(u64, @intCast(intOf(v, "clamped").?))) {
            bad += 1;
            std.debug.print("CA2 clamp {s}: tokens {d} want {d}, limit {d} want {d}\n", .{ strOf(v, "name").?, tokens, intOf(v, "tokens").?, limit, intOf(v, "clamped").? });
        }
    }
    try testing.expectEqual(@as(usize, 0), bad);
}

test "C28 Pi usage timestamp fence preserves unknown times and stays off public JSON and wire" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const wire = try pi_wire.resolve(a, .{
        .id = "m", .provider = "fixture", .context_window = 32000, .max_tokens = 4096,
    });
    const cases = [_]struct { name: []const u8, prefix: ?i64, assistant: ?i64 }{
        .{ .name = "older", .prefix = 20, .assistant = 19 },
        .{ .name = "equal", .prefix = 20, .assistant = 20 },
        .{ .name = "newer", .prefix = 20, .assistant = 21 },
        .{ .name = "unknown", .prefix = null, .assistant = null },
        .{ .name = "unknown-assistant", .prefix = 20, .assistant = null },
        .{ .name = "unknown-prefix", .prefix = null, .assistant = 19 },
    };
    var out: std.Io.Writer.Allocating = .init(a);
    for (cases) |case| {
        const msgs = [_]providers.Msg{
            .{ .role = .user, .parts = &.{.{ .text = "new prefix" }}, .at_ms = case.prefix },
            .{ .role = .assistant, .parts = &.{.{ .text = "retained answer" }}, .usage_tokens = 31008, .at_ms = case.assistant },
            .{ .role = .user, .parts = &.{.{ .text = "probe" }}, .at_ms = 30 },
        };
        const public = try std.json.Stringify.valueAlloc(a, msgs[1], .{});
        const body = try pi_wire.writeBody(a, .{ .model = "m", .msgs = &msgs }, &wire);
        const parsed = try parseValue(a, body);
        const limit = parsed.object.get("max_completion_tokens").?.integer;
        try out.writer.print("{s} limit={d} usage={d} public_stamp={} wire_stamp={}\n", .{
            case.name, limit, msgs[1].usage_tokens.?,
            std.mem.indexOf(u8, public, "at_ms") != null,
            std.mem.indexOf(u8, body, "at_ms") != null,
        });
    }
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "older limit=4096 usage=31008 public_stamp=false wire_stamp=false
        \\equal limit=1 usage=31008 public_stamp=false wire_stamp=false
        \\newer limit=1 usage=31008 public_stamp=false wire_stamp=false
        \\unknown limit=1 usage=31008 public_stamp=false wire_stamp=false
        \\unknown-assistant limit=1 usage=31008 public_stamp=false wire_stamp=false
        \\unknown-prefix limit=1 usage=31008 public_stamp=false wire_stamp=false
        \\"
    ).expectEqual(out.written());
}

test "CA2 the comparison sees a one-byte difference and names where it is" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const want = try parseValue(a, "{\"messages\":[{\"role\":\"user\",\"content\":\"abc\"}],\"n\":4096,\"keep\":{\"x\":[1,2]}}");
    const same = try parseValue(a, "{\"keep\":{\"x\":[1.0,2]},\"n\":4096.0,\"messages\":[{\"content\":\"abc\",\"role\":\"user\"}]}");
    try testing.expect(jsonEql(same, want));
    const text = try parseValue(a, "{\"messages\":[{\"role\":\"user\",\"content\":\"abd\"}],\"n\":4096,\"keep\":{\"x\":[1,2]}}");
    try testing.expect(!jsonEql(text, want));
    try testing.expect(std.mem.startsWith(u8, try diffPath(a, text, want, "body"), "body.messages[0].content: got"));
    const extra = try parseValue(a, "{\"messages\":[{\"role\":\"user\",\"content\":\"abc\"}],\"n\":4096,\"keep\":{\"x\":[1,2]},\"store\":false}");
    try testing.expectEqualStrings("body.store: unexpected (got false)", try diffPath(a, extra, want, "body"));
    const short = try parseValue(a, "{\"messages\":[{\"role\":\"user\",\"content\":\"abc\"}],\"n\":4096,\"keep\":{\"x\":[1]}}");
    try testing.expect(!jsonEql(short, want));
}

test "CA2 the loop shape of a request differs from the plain one in the ways the writer must undo" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = (try parseValue(a, extra_text)).object;
    var checked = false;
    for (root.get("cases").?.array.items) |cv| {
        const c = cv.object;
        if (!std.mem.eql(u8, strOf(c, "name").?, "multi-call")) continue;
        const model = c.get("model").?.object;
        const ctx = c.get("contextInput").?.object;
        const plain = try buildRequest(a, .plain, model, ctx, caseOpts(c), null);
        const pz = try buildRequest(a, .pz, model, ctx, caseOpts(c), null);
        // plain: system, user, one assistant, two results. pz: system, user, 4 text chunks of
        // "Two reads.", then call, result, call, result.
        try testing.expectEqual(@as(usize, 5), plain.msgs.len);
        try testing.expectEqual(@as(usize, 2 + 4 + 4), pz.msgs.len);
        try testing.expectEqual(providers.Role.assistant, pz.msgs[2].role);
        try testing.expect(pz.msgs[2].turn != 0);
        // The second call comes after the first call's result and carries the same turn.
        const second_call = pz.msgs[pz.msgs.len - 2];
        try testing.expectEqual(providers.Role.assistant, second_call.role);
        try testing.expectEqual(pz.msgs[2].turn, second_call.turn);
        try testing.expectEqual(providers.Role.tool, pz.msgs[pz.msgs.len - 3].role);
        checked = true;
    }
    try testing.expect(checked);
}

test "CA2 a bare-string user message is the one oracle shape pz cannot send" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = (try parseValue(a, base_text)).object;
    var seen: usize = 0;
    for (root.get("cases").?.array.items) |cv| {
        const c = cv.object;
        if (!hasStringUser(c.get("contextInput").?.object)) continue;
        seen += 1;
        // The oracle sends the string; pz sends the same text as one `text` part.
        try testing.expectEqualStrings("plain string", strOf(c.get("body").?.object.get("messages").?.array.items[1].object, "content").?);
        const model = c.get("model").?.object;
        const req = try buildRequest(a, .plain, model, c.get("contextInput").?.object, caseOpts(c), null);
        const got = try parseValue(a, try bodyViaClient(a, model, req));
        const messages = got.object.get("messages") orelse return error.TestUnexpectedResult;
        if (messages != .array or messages.array.items.len < 2) return error.TestUnexpectedResult;
        const content = messages.array.items[1].object.get("content") orelse return error.TestUnexpectedResult;
        if (content != .array or content.array.items.len != 1) return error.TestUnexpectedResult;
        try testing.expectEqualStrings("plain string", strOf(content.array.items[0].object, "text") orelse return error.TestUnexpectedResult);
    }
    try testing.expectEqual(string_user_cases, seen);
}

test "CA2 specFromTarget gives a model Pi's defaults and Pi's window and output limits" {
    const a = testing.allocator;
    var cfg = try models_json.parse(a,
        \\{"providers":{"acme":{"baseUrl":"http://127.0.0.1:1/v1","api":"openai-completions","models":[
        \\ {"id":"bare"},
        \\ {"id":"full","reasoning":true,"input":["text","image"],"contextWindow":200000,"maxTokens":8192}]}}}
    );
    defer cfg.deinit();
    var bare_t = (try models_json.resolveModelTarget(a, cfg.get("acme").?, "bare")).?;
    defer bare_t.deinit(a);
    const bare = pi_wire.specFromTarget("acme", "bare", bare_t);
    try testing.expectEqual(@as(u64, 128000), bare.context_window);
    try testing.expectEqual(@as(u64, 16384), bare.max_tokens);
    try testing.expect(!bare.reasoning);
    try testing.expect(!bare.image_input);
    var full_t = (try models_json.resolveModelTarget(a, cfg.get("acme").?, "full")).?;
    defer full_t.deinit(a);
    const full = pi_wire.specFromTarget("acme", "full", full_t);
    try testing.expectEqual(@as(u64, 200000), full.context_window);
    try testing.expectEqual(@as(u64, 8192), full.max_tokens);
    try testing.expect(full.reasoning);
    try testing.expect(full.image_input);
    try testing.expectEqualStrings("http://127.0.0.1:1/v1", full.base_url);
}

test "CA2 a compat setting pz cannot honour refuses the client at init" {
    const a = testing.allocator;
    const cases = [_]struct { json: []const u8 }{
        .{ .json = "{\"thinkingFormat\":\"made-up\"}" },
        .{ .json = "{\"supportsStore\":\"yes\"}" },
        .{ .json = "{\"maxTokensField\":\"omit\"}" },
        .{ .json = "{\"cacheControlFormat\":\"other\"}" },
        .{ .json = "{\"thinkingFormat\":\"chat-template\",\"chatTemplateKwargs\":{\"a\":[1]}}" },
    };
    for (cases) |case| {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(a);
        try text.appendSlice(a, "{\"providers\":{\"p\":{\"baseUrl\":\"http://127.0.0.1:1/v1\",\"api\":\"openai-completions\",\"compat\":");
        try text.appendSlice(a, case.json);
        try text.appendSlice(a, ",\"models\":[{\"id\":\"m\",\"reasoning\":true}]}}}");
        var cfg = try models_json.parse(a, text.items);
        defer cfg.deinit();
        var target = (try models_json.resolveModelTarget(a, cfg.get("p").?, "m")).?;
        defer target.deinit(a);
        const spec = pi_wire.specFromTarget("p", "m", target);
        errdefer std.debug.print("CA2 compat {s} was accepted\n", .{case.json});
        try testing.expectError(error.UnknownCompat, oc.Client.init(a, .{ .dialect = .chat_completions, .base_url = target.base_url, .pi = spec }));
    }
}

test "CA2 a compat key pi-ai does not know is ignored, as pi-ai ignores it" {
    const a = testing.allocator;
    var cfg = try models_json.parse(a,
        \\{"providers":{"p":{"baseUrl":"http://127.0.0.1:1/v1","api":"openai-completions","compat":{"wire":"chat","sendSessionAffinityHeaders":true},"models":[{"id":"m"}]}}}
    );
    defer cfg.deinit();
    var target = (try models_json.resolveModelTarget(a, cfg.get("p").?, "m")).?;
    defer target.deinit(a);
    var client = try oc.Client.init(a, .{ .dialect = .chat_completions, .base_url = target.base_url, .pi = pi_wire.specFromTarget("p", "m", target) });
    defer client.deinit();
    try testing.expect(client.pi != null);
}

test "CA2 the Responses dialect keeps its own body in a Pi profile run" {
    const a = testing.allocator;
    var client = try oc.Client.init(a, .{ .dialect = .responses, .base_url = "http://127.0.0.1:1/v1", .pi = .{ .id = "m", .provider = "p", .base_url = "http://127.0.0.1:1/v1" } });
    defer client.deinit();
    try testing.expect(client.pi == null);
}

test "CA2 a client without a Pi spec writes the native body unchanged" {
    const a = testing.allocator;
    var client = try oc.Client.init(a, .{ .dialect = .chat_completions, .base_url = "http://127.0.0.1:1/v1", .max_tokens_field = .max_tokens });
    defer client.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const msgs = [_]providers.Msg{.{ .role = .user, .parts = &.{.{ .text = "hi" }}, .at_ms = 10 }};
    const body = try client.chatBody(arena.allocator(), .{ .model = "m", .msgs = &msgs });
    try testing.expectEqualStrings(
        "{\"model\":\"m\",\"stream\":true,\"stream_options\":{\"include_usage\":true},\"max_tokens\":16384,\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}",
        body,
    );
}

test "CA2 tool-call arguments echo JSON.stringify(JSON.parse(text)) byte for byte" {
    const a = testing.allocator;
    const cases = [_]struct { in: []const u8, out: []const u8 }{
        .{ .in = " { \"b\" : 1 ,\n \"a\" : [ 1 , 2 ] } ", .out = "{\"b\":1,\"a\":[1,2]}" },
        .{ .in = "{\"2\":0,\"b\":1,\"1\":2}", .out = "{\"1\":2,\"2\":0,\"b\":1}" },
        .{ .in = "{\"k\":1,\"k\":2}", .out = "{\"k\":2}" },
        .{ .in = "{\"n\":1.0,\"e\":1E+2,\"z\":-0,\"s\":1e21,\"t\":1e-7,\"u\":123456789012345678901}", .out = "{\"n\":1,\"e\":100,\"z\":0,\"s\":1e+21,\"t\":1e-7,\"u\":123456789012345680000}" },
        .{ .in = "{\"s\":\"\\u00e9\\u0001\\u007f\\u2028\\ud83d\\ude00\\n\\\"\\\\\\/\"}", .out = "{\"s\":\"\u{e9}\\u0001\x7f\u{2028}\u{1F600}\\n\\\"\\\\/\"}" },
        .{ .in = "[]", .out = "[]" },
        .{ .in = "\"text\"", .out = "\"text\"" },
        .{ .in = "null", .out = "null" },
    };
    for (cases) |case| {
        const got = try pi_args.echo(a, case.in);
        defer a.free(got);
        try testing.expectEqualStrings(case.out, got);
    }
    try testing.expectError(error.InvalidValue, pi_args.echo(a, "{\"a\":"));
    try testing.expectError(error.InvalidValue, pi_args.echo(a, ""));
}

test "CA2 tool-call arguments nested deeper than 512 are sent as they are, not parsed" {
    const a = testing.allocator;
    const open: [512]u8 = @splat('[');
    const close: [512]u8 = @splat(']');
    const ok = open ++ close;
    const deep = "[" ++ open ++ close ++ "]";
    const got = try pi_args.echo(a, &ok);
    defer a.free(got);
    try testing.expectEqualStrings(&ok, got);
    try testing.expectError(error.InvalidValue, pi_args.echo(a, deep));
    // A string full of brackets is not nesting.
    const brackets: [600]u8 = @splat('[');
    const quoted_in = "\"" ++ brackets ++ "\"";
    const quoted = try pi_args.echo(a, quoted_in);
    defer a.free(quoted);
    try testing.expectEqualStrings(quoted_in, quoted);
}

test "CA2 a long streamed answer becomes one text block without copying it once per chunk" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const chunks: usize = 30000;
    var msgs: std.ArrayList(providers.Msg) = .empty;
    try msgs.append(a, .{ .role = .user, .parts = &.{.{ .text = "go" }} });
    for (0..chunks) |_| try msgs.append(a, .{ .role = .assistant, .parts = &.{.{ .text = "x" }}, .turn = 2 });
    try msgs.append(a, .{ .role = .user, .parts = &.{.{ .text = "again" }} });
    var wire = try pi_wire.resolve(a, .{ .id = "m", .provider = "p", .base_url = "http://127.0.0.1:1/v1" });
    const before = arena.queryCapacity();
    const body = try pi_wire.writeBody(a, .{ .model = "m", .msgs = msgs.items }, &wire);
    // The text is written once; copying it per chunk would need chunks * chunks / 2 bytes.
    try testing.expect(arena.queryCapacity() - before < 8 * 1024 * 1024);
    const parsed = try parseValue(a, body);
    const messages = parsed.object.get("messages") orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(usize, 3), messages.array.items.len);
    try testing.expectEqual(chunks, messages.array.items[1].object.get("content").?.string.len);
}

test "CA2 pz's unset thinking level is Pi's default level, medium, on the wire" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const msgs = [_]providers.Msg{.{ .role = .user, .parts = &.{.{ .text = "hi" }} }};
    const reasoner = try pi_wire.resolve(a, .{ .id = "m", .provider = "p", .base_url = "http://127.0.0.1:1/v1", .reasoning = true });
    const plain = try pi_wire.resolve(a, .{ .id = "m", .provider = "p", .base_url = "http://127.0.0.1:1/v1" });
    const unset = try pi_wire.writeBody(a, .{ .model = "m", .msgs = &msgs, .opts = .{ .thinking = .adaptive } }, &reasoner);
    const medium = try pi_wire.writeBody(a, .{ .model = "m", .msgs = &msgs, .opts = .{ .thinking = .budget, .thinking_budget = 10240 } }, &reasoner);
    try testing.expectEqualStrings(medium, unset);
    try testing.expect(std.mem.indexOf(u8, unset, "\"reasoning_effort\":\"medium\"") != null);
    // `off` stays off, and a model that cannot reason gets no level at all.
    const off = try pi_wire.writeBody(a, .{ .model = "m", .msgs = &msgs, .opts = .{ .thinking = .off } }, &reasoner);
    try testing.expect(std.mem.indexOf(u8, off, "reasoning_effort") == null);
    const none = try pi_wire.writeBody(a, .{ .model = "m", .msgs = &msgs, .opts = .{ .thinking = .adaptive } }, &plain);
    try testing.expect(std.mem.indexOf(u8, none, "reasoning_effort") == null);
}

fn initWithPiSpec(alloc: Allocator) !void {
    const kwargs = [_]models_json.CompatEntry{
        .{ .key = "enable_thinking", .value = .{ .object = &.{.{ .key = "$var", .value = .{ .string = "thinking.enabled" } }} } },
        .{ .key = "fixed", .value = .{ .string = "keep" } },
    };
    const entries = [_]models_json.CompatEntry{
        .{ .key = "thinkingFormat", .value = .{ .string = "chat-template" } },
        .{ .key = "chatTemplateKwargs", .value = .{ .object = &kwargs } },
        .{ .key = "openRouterRouting", .value = .{ .object = &.{.{ .key = "allow_fallbacks", .value = .{ .bool = false } }} } },
        .{ .key = "vllmPriority", .value = .{ .integer = 3 } },
        .{ .key = "thinkingTokenBudgetField", .value = .{ .string = "thinking_budget" } },
    };
    const params = [_]models_json.SamplingParam{
        .{ .key = "temperature", .value = .{ .float = 0.5 } },
        .{ .key = "extra", .value = .{ .object = &.{.{ .key = "a", .value = .{ .string = "b" } }} } },
    };
    var client = try oc.Client.init(alloc, .{
        .dialect = .chat_completions,
        .base_url = "http://127.0.0.1:1/v1",
        .pi = .{
            .id = "m",
            .provider = "acme",
            .base_url = "http://127.0.0.1:1/v1",
            .reasoning = true,
            .thinking_level_map = .{ .high = .{ .value = "hi" }, .max = .unsupported },
            .compat = .{ .entries = &entries },
            .sampling_params = &params,
        },
    });
    defer client.deinit();
    try testing.expect(client.pi != null);
}

test "CA2 init with a Pi spec releases everything it allocated on every allocation failure" {
    try sweepDeclining(initWithPiSpec);
}
