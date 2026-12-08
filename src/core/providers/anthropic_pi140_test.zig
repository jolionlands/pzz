//! Pi 1.4.0's Anthropic Messages request: the oracle replay.
//!
//! `pi140_anthropic_messages_reference.json` holds the bytes Pi 1.4.0's own
//! writer produces for the requests in the fixture: the request body and the
//! `anthropic-beta` header. The fixture was produced by running pi-ai 1.4.0's
//! `buildParams` (pi-ai/dist/api/anthropic-messages.js) over the same
//! requests; see the sibling `.provenance.json`.
//!
//! pz's writer must produce those bytes exactly.
const std = @import("std");
const providers = @import("api.zig");
const auth = @import("auth.zig");
const anthropic = @import("anthropic.zig");
const anthropic_pi = @import("anthropic_pi.zig");

const testing = std.testing;
const fixture_text = @embedFile("pi140_anthropic_messages_reference.json");

fn field(v: std.json.Value, key: []const u8) ?std.json.Value {
    if (v != .object) return null;
    return v.object.get(key);
}

fn strField(v: std.json.Value, key: []const u8) []const u8 {
    const got = field(v, key) orelse return "";
    return if (got == .string) got.string else "";
}

fn boolField(v: std.json.Value, key: []const u8) bool {
    const got = field(v, key) orelse return false;
    return if (got == .bool) got.bool else false;
}

fn intField(v: std.json.Value, key: []const u8) ?i64 {
    const got = field(v, key) orelse return null;
    return if (got == .integer) got.integer else null;
}

/// The fixture's request, in pz's shape.
fn buildRequest(ar: std.mem.Allocator, case: std.json.Value) !providers.Request {
    const request = field(case, "request").?;

    const tools: []const providers.Tool = blk: {
        const tv = field(request, "tools") orelse break :blk &.{};
        if (tv != .array) break :blk &.{};
        const list = try ar.alloc(providers.Tool, tv.array.items.len);
        for (tv.array.items, list) |item, *dst| {
            dst.* = .{
                .name = strField(item, "name"),
                .desc = strField(item, "desc"),
                .schema = strField(item, "schema"),
            };
        }
        break :blk list;
    };

    var opts: providers.Opts = .{};
    if (field(request, "opts")) |ov| {
        const mode = strField(ov, "thinking");
        if (std.mem.eql(u8, mode, "off")) {
            opts.thinking = .off;
        } else if (std.mem.eql(u8, mode, "adaptive")) {
            opts.thinking = .adaptive;
        } else {
            opts.thinking = .budget;
        }
        if (intField(ov, "thinking_budget")) |v| opts.thinking_budget = @intCast(@max(v, 0));
        if (intField(ov, "max_out")) |v| opts.max_out = @intCast(@max(v, 0));
    }

    const msgs_value = field(request, "msgs").?;
    const msgs = try ar.alloc(providers.Msg, msgs_value.array.items.len);
    for (msgs_value.array.items, msgs) |item, *dst| {
        dst.* = try buildMessage(ar, item);
    }

    return .{
        .model = strField(request, "model"),
        .provider = "anthropic",
        .msgs = msgs,
        .tools = tools,
        .opts = opts,
        .pi_profile = true,
    };
}

fn buildMessage(ar: std.mem.Allocator, item: std.json.Value) !providers.Msg {
    const role = strField(item, "role");
    if (std.mem.eql(u8, role, "system")) {
        const parts = try ar.alloc(providers.Part, 1);
        parts[0] = .{ .text = strField(item, "text") };
        const tools_added: []const providers.Tool = blk: {
            const tv = field(item, "tools_added") orelse break :blk &.{};
            if (tv != .array) break :blk &.{};
            const list = try ar.alloc(providers.Tool, tv.array.items.len);
            for (tv.array.items, list) |tool, *dst| {
                dst.* = .{
                    .name = strField(tool, "name"),
                    .desc = strField(tool, "desc"),
                    .schema = strField(tool, "schema"),
                };
            }
            break :blk list;
        };
        const tools_removed: []const providers.ToolRef = blk: {
            const rv = field(item, "tools_removed") orelse break :blk &.{};
            if (rv != .array) break :blk &.{};
            const list = try ar.alloc(providers.ToolRef, rv.array.items.len);
            for (rv.array.items, list) |ref, *dst| {
                dst.* = .{ .name = if (ref == .string) ref.string else strField(ref, "name") };
            }
            break :blk list;
        };
        return .{ .role = .system, .parts = parts, .tools_added = tools_added, .tools_removed = tools_removed };
    }
    if (std.mem.eql(u8, role, "user")) {
        const parts = try ar.alloc(providers.Part, 1);
        parts[0] = .{ .text = strField(item, "text") };
        return .{ .role = .user, .parts = parts };
    }
    if (std.mem.eql(u8, role, "assistant")) {
        const blocks = field(item, "blocks").?;
        const parts = try ar.alloc(providers.Part, blocks.array.items.len);
        for (blocks.array.items, parts) |block, *dst| {
            const kind = strField(block, "type");
            if (std.mem.eql(u8, kind, "text")) {
                dst.* = .{ .text = strField(block, "text") };
            } else if (std.mem.eql(u8, kind, "tool_call")) {
                dst.* = .{ .tool_call = .{
                    .id = strField(block, "id"),
                    .name = strField(block, "name"),
                    .args = strField(block, "args"),
                } };
            } else {
                dst.* = .{ .text = "" };
            }
        }
        return .{ .role = .assistant, .parts = parts };
    }
    // A tool result.
    const parts = try ar.alloc(providers.Part, 1);
    parts[0] = .{ .tool_result = .{
        .id = strField(item, "tool_call_id"),
        .output = strField(item, "output"),
        .is_err = boolField(item, "is_error"),
    } };
    return .{ .role = .tool, .parts = parts };
}

fn specFor(case: std.json.Value) anthropic_pi.Spec {
    const retention = strField(case, "cache_retention");
    if (std.mem.eql(u8, retention, "long")) return .{ .cache_retention = .long };
    if (std.mem.eql(u8, retention, "none")) return .{ .cache_retention = .none };
    return .{ .cache_retention = .short };
}

fn expectSame(expected: []const u8, actual: []const u8, id: []const u8) !void {
    if (std.mem.eql(u8, expected, actual)) return;
    std.debug.print("fixture case {s}\n  expected: {s}\n  actual:   {s}\n", .{ id, expected, actual });
    return error.TestExpectedEqual;
}

fn countOf(haystack: []const u8, needle: []const u8) usize {
    var count: usize = 0;
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, haystack, at, needle)) |index| {
        count += 1;
        at = index + needle.len;
    }
    return count;
}

/// pz's model table must agree with the model object Pi's catalog declares.
fn expectModelMatches(case: std.json.Value) !void {
    const id = strField(case, "id");
    const model = field(case, "model").?;
    const compat = field(model, "compat");
    const map = field(model, "thinkingLevelMap");

    const thinking_off = if (map) |m| blk: {
        const off = field(m, "off") orelse break :blk true;
        break :blk !(off == .null);
    } else true;

    const flags = anthropic_pi.modelFor(strField(model, "id"));
    try testing.expectEqual(boolField(model, "reasoning"), flags.reasoning);
    try testing.expectEqual(thinking_off, flags.thinking_off);
    try testing.expectEqual(compatBool(compat, "supportsMidConvoSystemMessages"), flags.supports_mid_convo_system_messages);
    try testing.expectEqual(compatBool(compat, "supportsMidConvoToolChanges"), flags.supports_mid_convo_tool_changes);
    try testing.expectEqual(compatBool(compat, "supportsMidConvoEffort"), flags.supports_mid_convo_effort);
    try testing.expectEqual(compatBool(compat, "forceAdaptiveThinking"), flags.force_adaptive_thinking);
    try testing.expectEqual(compatBoolDefault(compat, "supportsTemperature", true), flags.supports_temperature);
    if (intField(model, "maxTokens")) |v| {
        try testing.expectEqual(@as(u32, @intCast(v)), flags.max_tokens);
    }
    _ = id;
}

fn compatBool(compat: ?std.json.Value, key: []const u8) bool {
    const c = compat orelse return false;
    const got = field(c, key) orelse return false;
    return if (got == .bool) got.bool else false;
}

fn compatBoolDefault(compat: ?std.json.Value, key: []const u8, default: bool) bool {
    const c = compat orelse return default;
    const got = field(c, key) orelse return default;
    return if (got == .bool) got.bool else default;
}

test "PI140-P21-anthropic-tool-addition" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();

    var parsed = try std.json.parseFromSlice(std.json.Value, ar, fixture_text, .{});
    defer parsed.deinit();

    const cases = parsed.value.object.get("cases").?.array.items;
    try testing.expectEqual(@as(usize, 7), cases.len);

    for (cases) |case| {
        const id = strField(case, "id");
        const oauth = boolField(case, "oauth");
        const req = try buildRequest(ar, case);
        const spec = specFor(case);

        try expectModelMatches(case);

        const body = try anthropic_pi.buildBody(ar, req, spec, oauth);
        const expect = field(case, "expect").?;
        try expectSame(strField(expect, "body"), body, id);

        const beta = try anthropic_pi.betaHeaderFor(ar, req, oauth);
        try expectSame(strField(expect, "beta_header"), beta, id);
    }

    // The OAuth variant: the Claude Code identity, the Claude Code tool
    // names, and the tool change blocks.
    const oauth_case = cases[0];
    const oauth_id = strField(oauth_case, "id");
    try testing.expectEqualStrings("P21-oauth-tool-addition", oauth_id);
    const oauth_req = try buildRequest(ar, oauth_case);
    const oauth_body = try anthropic_pi.buildBody(ar, oauth_req, specFor(oauth_case), true);
    try testing.expect(std.mem.indexOf(u8, oauth_body, "\"type\":\"tool_addition\"") != null);
    try testing.expect(std.mem.indexOf(u8, oauth_body, "\"type\":\"tool_removal\"") != null);
    try testing.expect(std.mem.indexOf(u8, oauth_body, anthropic_pi.claude_code_identity) != null);
    // The OAuth request renames the tools the way Claude Code does.
    try testing.expect(std.mem.indexOf(u8, oauth_body, "\"name\":\"Read\"") != null);
    try testing.expect(std.mem.indexOf(u8, oauth_body, "\"name\":\"read\"") == null);
    // The placeholder is there exactly once, at the end of the tool list.
    try testing.expectEqual(@as(usize, 1), countOf(oauth_body, anthropic_pi.deferred_placeholder_name));
    try testing.expect(std.mem.indexOf(u8, oauth_body, "\"defer_loading\":true") != null);
    // The beta header names the inline tools beta.
    const oauth_beta = try anthropic_pi.betaHeaderFor(ar, oauth_req, true);
    try testing.expect(std.mem.indexOf(u8, oauth_beta, anthropic_pi.inline_tools_beta) != null);
    try testing.expect(std.mem.indexOf(u8, oauth_beta, "claude-code-20250219") != null);

    // A model without native tool changes sends no placeholder and no inline
    // tools beta; its later system message folds into the prompt.
    const plain_case = cases[2];
    const plain_req = try buildRequest(ar, plain_case);
    const plain_body = try anthropic_pi.buildBody(ar, plain_req, specFor(plain_case), false);
    try testing.expect(std.mem.indexOf(u8, plain_body, anthropic_pi.deferred_placeholder_name) == null);
    try testing.expect(std.mem.indexOf(u8, plain_body, "\"type\":\"tool_addition\"") == null);
    try testing.expect(std.mem.indexOf(u8, plain_body, "You are pi.\\n\\nThe rules changed.") != null);
    const plain_beta = try anthropic_pi.betaHeaderFor(ar, plain_req, false);
    try testing.expect(std.mem.indexOf(u8, plain_beta, anthropic_pi.inline_tools_beta) == null);

    // The native writer is untouched: a request that is not a Pi profile
    // keeps pz's own shape.
    var native = oauth_req;
    native.pi_profile = false;
    const native_body = try anthropic.Cfg.buildBody(ar, native, true);
    try testing.expect(std.mem.indexOf(u8, native_body, "\"type\":\"tool_addition\"") == null);
    try testing.expect(std.mem.indexOf(u8, native_body, anthropic_pi.deferred_placeholder_name) == null);
    // The Pi profile gets Pi's request.
    const pi_body = try anthropic.Cfg.buildBody(ar, oauth_req, true);
    try testing.expect(std.mem.indexOf(u8, pi_body, "\"type\":\"tool_addition\"") != null);

    // The client sends the beta header the Pi writer computed, in place of
    // the native static list, and keeps the OAuth request's own headers.
    var oauth_auth: auth.Result = .{
        .arena = std.heap.ArenaAllocator.init(ar),
        .auth = .{ .oauth = .{ .access = "sk-ant-oat-test", .refresh = "r", .expires = 0 } },
    };
    defer oauth_auth.deinit();
    const hdrs = try anthropic.Cfg.buildAuthHeadersFor(&oauth_auth, oauth_req, ar);
    var seen_beta: ?[]const u8 = null;
    var seen_bearer = false;
    var seen_app = false;
    for (hdrs.items) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "anthropic-beta")) seen_beta = h.value;
        if (std.ascii.eqlIgnoreCase(h.name, "authorization")) seen_bearer = true;
        if (std.ascii.eqlIgnoreCase(h.name, "x-app")) seen_app = true;
    }
    try testing.expectEqualStrings(try anthropic_pi.betaHeaderFor(ar, oauth_req, true), seen_beta.?);
    try testing.expect(std.mem.indexOf(u8, seen_beta.?, anthropic_pi.inline_tools_beta) != null);
    try testing.expect(seen_bearer);
    try testing.expect(seen_app);
}

test "PI140-P22-anthropic-thinking" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();

    var parsed = try std.json.parseFromSlice(std.json.Value, ar, fixture_text, .{});
    defer parsed.deinit();

    const cases = parsed.value.object.get("cases").?.array.items;

    // The thinking switch wins: a model whose level map allows "off" is told
    // the thinking is disabled, and carries no budget.
    const off_case = cases[3];
    const off_req = try buildRequest(ar, off_case);
    const off_body = try anthropic_pi.buildBody(ar, off_req, specFor(off_case), true);
    try testing.expect(std.mem.indexOf(u8, off_body, "\"thinking\":{\"type\":\"disabled\"}") != null);
    try testing.expect(std.mem.indexOf(u8, off_body, "budget_tokens") == null);

    // A model whose level map names `off: null` cannot be told to stop
    // thinking: its request keeps the model's own thinking.
    const unsupported_case = cases[4];
    const unsupported_req = try buildRequest(ar, unsupported_case);
    const unsupported_body = try anthropic_pi.buildBody(ar, unsupported_req, specFor(unsupported_case), false);
    try testing.expect(std.mem.indexOf(u8, unsupported_body, "\"type\":\"disabled\"") == null);
    try testing.expect(std.mem.indexOf(u8, unsupported_body, "\"thinking\":{\"type\":\"adaptive\"") != null);

    // The default budget is 1024, not pz's 4096.
    const budget_case = cases[5];
    const budget_req = try buildRequest(ar, budget_case);
    const budget_body = try anthropic_pi.buildBody(ar, budget_req, specFor(budget_case), false);
    try testing.expect(std.mem.indexOf(u8, budget_body, "\"budget_tokens\":1024") != null);

    // Long retention: the breakpoint asks for the one-hour retention.
    const cache_case = cases[6];
    const cache_req = try buildRequest(ar, cache_case);
    const cache_body = try anthropic_pi.buildBody(ar, cache_req, specFor(cache_case), false);
    try testing.expect(std.mem.indexOf(u8, cache_body, "\"cache_control\":{\"type\":\"ephemeral\",\"ttl\":\"1h\"}") != null);
    // The breakpoint may sit on a system message.
    const cache_spec = specFor(cache_case);
    try testing.expectEqual(anthropic_pi.Retention.long, cache_spec.cache_retention);
}
