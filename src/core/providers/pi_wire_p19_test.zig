//! P-19: pi-ai 1.4.0 `openai-completions` compat defaults, session affinity and
//! mid-conversation system messages (`docs/pi-1.4.0-audit.md` C.2).
//!
//! `pi_wire_p19_140_reference.json` holds these cases' request bodies and session-affinity
//! headers as Pi 1.4.0's own writer emits them (`tools/pi_wire_oracle/p19_140_oracle.mjs`).
const std = @import("std");
const testing = std.testing;
const providers = @import("api.zig");
const models_json = @import("models_json.zig");
const pi_wire = @import("pi_wire.zig");
const oc = @import("openai_compat.zig");
const text_mod = @import("text.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;

const fixture_text = @embedFile("pi_wire_p19_140_reference.json");
const fixture_sha = "217efdf32e8f5221ed6182af9502f21ab59402a891c645f354ed5a62e043a688";
const fixture_cases: usize = 10;

// ---- JSON helpers -----------------------------------------------------------------------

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

fn numEql(x: Value, y: Value) bool {
    const toF = struct {
        fn f(v: Value) ?f64 {
            return switch (v) {
                .integer => |i| @floatFromInt(i),
                .float => |n| n,
                .number_string => |s| std.fmt.parseFloat(f64, s) catch null,
                else => null,
            };
        }
    }.f;
    const a = toF(x) orelse return false;
    const b = toF(y) orelse return false;
    return a == b;
}

/// Key-order-insensitive comparison: pi's body key order is not model-visible.
fn jsonEql(a: Value, b: Value) bool {
    if (a == .integer or a == .float or a == .number_string or b == .integer or b == .float or b == .number_string) {
        return numEql(a, b);
    }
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

fn pretty(a: Allocator, v: Value) ![]const u8 {
    return std.json.Stringify.valueAlloc(a, v, .{ .whitespace = .indent_2 });
}

/// The first path at which `got` and `want` differ, or "" when they are equal.
fn diffPath(a: Allocator, got: Value, want: Value, path: []const u8) Allocator.Error![]const u8 {
    if (jsonEql(got, want)) return "";
    if (got == .object and want == .object) {
        for (want.object.keys(), want.object.values()) |k, w| {
            const g = got.object.get(k) orelse return std.fmt.allocPrint(a, "{s}.{s}: missing", .{ path, k });
            if (!jsonEql(g, w)) return diffPath(a, g, w, try std.fmt.allocPrint(a, "{s}.{s}", .{ path, k }));
        }
        for (got.object.keys()) |k| {
            if (want.object.get(k) == null) return std.fmt.allocPrint(a, "{s}.{s}: unexpected", .{ path, k });
        }
    }
    if (got == .array and want == .array) {
        if (got.array.items.len != want.array.items.len) {
            return std.fmt.allocPrint(a, "{s}: {d} items, want {d}", .{ path, got.array.items.len, want.array.items.len });
        }
        for (got.array.items, want.array.items, 0..) |g, w, i| {
            if (!jsonEql(g, w)) return diffPath(a, g, w, try std.fmt.allocPrint(a, "{s}[{d}]", .{ path, i }));
        }
    }
    const gs = try std.json.Stringify.valueAlloc(a, got, .{});
    const ws = try std.json.Stringify.valueAlloc(a, want, .{});
    return std.fmt.allocPrint(a, "{s}: got {s}; want {s}", .{ path, gs, ws });
}

// ---- request building -------------------------------------------------------------------

/// pi's level -> pz thinking budget, so `pi_wire` recovers the requested level.
fn budgetOf(level: []const u8) u32 {
    const table = [_]struct { []const u8, u32 }{
        .{ "minimal", 1024 }, .{ "low", 4096 },    .{ "medium", 10240 },
        .{ "high", 32768 },   .{ "xhigh", 65536 }, .{ "max", 131072 },
    };
    for (table) |e| if (std.mem.eql(u8, e[0], level)) return e[1];
    unreachable;
}

fn sectionsOf(a: Allocator, v: Value) ![]const providers.Section {
    if (v != .object) return &.{};
    const o = v.object;
    const out = try a.alloc(providers.Section, o.count());
    var i: usize = 0;
    for (o.keys(), o.values()) |k, s| {
        out[i] = .{ .name = k, .text = if (s == .null) null else s.string };
        i += 1;
    }
    return out;
}

fn partsOf(a: Allocator, content: Value) ![]const providers.Part {
    switch (content) {
        .string => |s| {
            const parts = try a.alloc(providers.Part, 1);
            parts[0] = .{ .text = s };
            return parts;
        },
        .array => |blocks| {
            const parts = try a.alloc(providers.Part, blocks.items.len);
            for (blocks.items, parts) |b, *slot| {
                const t = strOf(b.object, "type").?;
                slot.* = if (std.mem.eql(u8, t, "text"))
                    .{ .text = strOf(b.object, "text").? }
                else
                    .{ .image = .{ .mime_type = strOf(b.object, "mimeType").?, .data = strOf(b.object, "data").? } };
            }
            return parts;
        },
        else => return error.BadCase,
    }
}

/// The models.json a user would write for the fixture's provider and model.
fn modelsJsonText(a: Allocator, provider: ObjectMap, model: ObjectMap) ![]const u8 {
    var m: ObjectMap = .empty;
    try m.put(a, "id", model.get("id").?);
    for ([_][]const u8{ "reasoning", "input", "contextWindow", "maxTokens" }) |key| {
        if (model.get(key)) |v| try m.put(a, key, v);
    }
    var list: std.json.Array = .init(a);
    try list.append(.{ .object = m });
    var p: ObjectMap = .empty;
    try p.put(a, "baseUrl", provider.get("baseUrl").?);
    try p.put(a, "api", .{ .string = "openai-completions" });
    if (provider.get("compat")) |v| try p.put(a, "compat", v);
    try p.put(a, "models", .{ .array = list });
    var providers_map: ObjectMap = .empty;
    try providers_map.put(a, strOf(provider, "provider").?, .{ .object = p });
    var root: ObjectMap = .empty;
    try root.put(a, "providers", .{ .object = providers_map });
    return std.json.Stringify.valueAlloc(a, Value{ .object = root }, .{});
}

const Built = struct { client: oc.Client, req: providers.Request };

/// The same request a session sends for a fixture case, through the same client path.
fn caseRequest(gpa: Allocator, a: Allocator, provider: ObjectMap, model: ObjectMap, ctx: ObjectMap, options: ?ObjectMap) !Built {
    const text = try modelsJsonText(a, provider, model);
    var cfg = try models_json.parse(gpa, text);
    defer cfg.deinit();
    const provider_name = strOf(provider, "provider").?;
    const id = strOf(model, "id").?;
    var target = (try models_json.resolveModelTarget(gpa, cfg.get(provider_name).?, id)).?;
    defer target.deinit(gpa);
    const spec = pi_wire.specFromTarget(provider_name, id, target);
    const client = try oc.Client.init(a, .{ .dialect = .chat_completions, .base_url = target.base_url, .pi = spec });

    var msgs: std.ArrayList(providers.Msg) = .empty;
    if (ctx.get("systemPrompt")) |sp| {
        const parts = try a.alloc(providers.Part, 1);
        parts[0] = .{ .text = sp.string };
        try msgs.append(a, .{ .role = .system, .parts = parts });
    }
    for (ctx.get("messages").?.array.items) |mv| {
        const m = mv.object;
        const role = strOf(m, "role").?;
        if (std.mem.eql(u8, role, "system")) {
            try msgs.append(a, .{
                .role = .system,
                .parts = try partsOf(a, m.get("content") orelse Value{ .string = "" }),
                .sections = if (m.get("sections")) |s| try sectionsOf(a, s) else &.{},
            });
        } else if (std.mem.eql(u8, role, "user")) {
            try msgs.append(a, .{ .role = .user, .parts = try partsOf(a, m.get("content").?) });
        } else return error.UnsupportedCase;
    }

    var tools: std.ArrayList(providers.Tool) = .empty;
    if (ctx.get("tools")) |tv| for (tv.array.items) |t| {
        try tools.append(a, .{
            .name = strOf(t.object, "name").?,
            .desc = strOf(t.object, "description") orelse "",
            .schema = try pretty(a, t.object.get("parameters").?),
        });
    };

    var opts: providers.Opts = .{};
    var session_id: ?[]const u8 = null;
    if (options) |o| {
        if (strOf(o, "sessionId")) |sid| session_id = sid;
        if (intOf(o, "maxTokens")) |n| opts.max_out = @intCast(n);
        if (strOf(o, "reasoning")) |level| {
            opts.thinking = .budget;
            opts.thinking_budget = budgetOf(level);
        }
    }
    return .{
        .client = client,
        .req = .{
            .model = id,
            .msgs = try msgs.toOwnedSlice(a),
            .tools = try tools.toOwnedSlice(a),
            .opts = opts,
            .session_id = session_id,
        },
    };
}

// ---- tests ------------------------------------------------------------------------------

// C.2: `supportsStrictMode: false` is unconditional in 1.4.0's `detectCompat`, while an
// explicit `compat.supportsStrictMode` still turns the flag on.
test "PI140-P19-openai-compat-defaults" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const Probe = struct { provider: []const u8, base_url: []const u8 };
    const probes = [_]Probe{
        .{ .provider = "custom", .base_url = "http://127.0.0.1:9/v1" },
        .{ .provider = "openrouter", .base_url = "https://openrouter.ai/api/v1" },
        .{ .provider = "nvidia", .base_url = "https://integrate.api.nvidia.com/v1" },
        .{ .provider = "moonshotai", .base_url = "https://api.moonshot.ai/v1" },
        .{ .provider = "together", .base_url = "https://api.together.xyz/v1" },
        .{ .provider = "cloudflare-ai-gateway", .base_url = "https://gateway.ai.cloudflare.com/v1/a/b/openai" },
        .{ .provider = "deepseek", .base_url = "https://api.deepseek.com/v1" },
        .{ .provider = "zai", .base_url = "https://api.z.ai/api/paas/v4" },
        .{ .provider = "xai", .base_url = "https://api.x.ai/v1" },
    };
    const tool = providers.Tool{
        .name = "read",
        .desc = "Read file contents",
        .schema = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}}}",
    };
    const msgs = [_]providers.Msg{.{ .role = .user, .parts = &.{.{ .text = "hi" }} }};
    for (probes) |probe| {
        for ([_]bool{ false, true }) |reasoning| {
            const text = try std.fmt.allocPrint(a,
                \\{{"providers":{{"{s}":{{"baseUrl":"{s}","api":"openai-completions","models":[{{"id":"m","reasoning":{s}}}]}}}}}}
            , .{ probe.provider, probe.base_url, if (reasoning) "true" else "false" });
            var cfg = try models_json.parse(a, text);
            defer cfg.deinit();
            const target = (try models_json.resolveModelTarget(a, cfg.get(probe.provider).?, "m")).?;
            const wire = try pi_wire.resolve(a, pi_wire.specFromTarget(probe.provider, "m", target));
            try testing.expectEqual(false, wire.compat.supports_strict_mode);
            try testing.expectEqual(false, wire.compat.supports_mid_convo_system_messages);
            try testing.expectEqual(probe.provider.len > 0 and std.mem.eql(u8, probe.provider, "openrouter"), wire.compat.send_session_affinity_headers);
            const body = try pi_wire.writeBody(a, .{ .model = "m", .msgs = &msgs, .tools = &.{tool} }, &wire);
            if (std.mem.indexOf(u8, body, "\"strict\"")) |_| {
                std.debug.print("P19 strict present for {s} (reasoning={})\n", .{ probe.provider, reasoning });
                return error.StrictModeLeaked;
            }
        }
    }

    // An explicit compat value still turns it on (pi `model.compat.supportsStrictMode ?? detected`).
    const declared = try std.fmt.allocPrint(a,
        \\{{"providers":{{"p":{{"baseUrl":"http://127.0.0.1:9/v1","api":"openai-completions","compat":{{"supportsStrictMode":true}},"models":[{{"id":"m"}}]}}}}}}
    , .{});
    var cfg = try models_json.parse(a, declared);
    defer cfg.deinit();
    const target = (try models_json.resolveModelTarget(a, cfg.get("p").?, "m")).?;
    const wire = try pi_wire.resolve(a, pi_wire.specFromTarget("p", "m", target));
    try testing.expectEqual(true, wire.compat.supports_strict_mode);
    const body = try pi_wire.writeBody(a, .{ .model = "m", .msgs = &msgs, .tools = &.{tool} }, &wire);
    try testing.expect(std.mem.indexOf(u8, body, "\"strict\":false") != null);

    // Session affinity: `x-session-id` only for the OpenRouter dialect (pi `createClient`).
    try testing.expectEqual(false, (try providerWire(a, "custom", "http://127.0.0.1:9/v1", "{}")).compat.send_session_affinity_headers);
    const or_wire = try providerWire(a, "openrouter", "https://openrouter.ai/api/v1", "{}");
    const or_affinity = pi_wire.sessionAffinity(or_wire.compat, "sess-1");
    try testing.expectEqual(@as(usize, 1), or_affinity.len);
    try testing.expectEqualStrings("x-session-id", or_affinity.items[0].name);
    try testing.expectEqualStrings("sess-1", or_affinity.items[0].value);
    const none = pi_wire.sessionAffinity(or_wire.compat, null);
    try testing.expectEqual(@as(usize, 0), none.len);

    const openai_format = try providerWire(a, "custom", "http://127.0.0.1:9/v1",
        "{\"sendSessionAffinityHeaders\":true,\"sessionAffinityFormat\":\"openai\"}");
    const three = pi_wire.sessionAffinity(openai_format.compat, "sess-2");
    try testing.expectEqual(@as(usize, 3), three.len);
    try testing.expectEqualStrings("session_id", three.items[0].name);
    try testing.expectEqualStrings("x-client-request-id", three.items[1].name);
    try testing.expectEqualStrings("x-session-affinity", three.items[2].name);

    // A declared header of the same name is replaced, not duplicated (pi merges affinity last).
    var hdrs: std.ArrayListUnmanaged(std.http.Header) = .empty;
    try hdrs.append(a, .{ .name = "content-type", .value = "application/json" });
    try hdrs.append(a, .{ .name = "x-session-id", .value = "declared" });
    try pi_wire.applySessionAffinity(or_wire.compat, "sess-3", &hdrs, a);
    try testing.expectEqual(@as(usize, 2), hdrs.items.len);
    try testing.expectEqualStrings("sess-3", hdrs.items[1].value);

    // Mid-conversation system messages: the leading prompt plus Pi's update rendering.
    const leading_sections = [_]providers.Section{ .{ .name = "preamble", .text = "P" }, .{ .name = "docs", .text = "D" } };
    const flat = try text_mod.getSystemMessageText(a, .{ .role = .system, .parts = &.{}, .sections = &leading_sections });
    try testing.expectEqualStrings("P\n\nD", flat);
    const leading_parts = [_]providers.Part{.{ .text = flat }};
    const update_sections = [_]providers.Section{ .{ .name = "docs", .text = "D2" }, .{ .name = "gone", .text = null } };
    const convo = [_]providers.Msg{
        .{ .role = .system, .parts = &leading_parts, .sections = &leading_sections },
        .{ .role = .user, .parts = &.{.{ .text = "one" }} },
        .{ .role = .system, .parts = &.{}, .sections = &update_sections },
        .{ .role = .user, .parts = &.{.{ .text = "two" }} },
    };

    const plain_wire = try providerWire(a, "custom", "http://127.0.0.1:9/v1", "{}");
    const collapsed = try pi_wire.writeBody(a, .{ .model = "m", .msgs = &convo }, &plain_wire);
    try testing.expect(std.mem.indexOf(u8, collapsed, "Updated system prompt section") == null);
    const collapsed_json = try parseValue(a, collapsed);
    var systems: usize = 0;
    for (collapsed_json.object.get("messages").?.array.items) |m| {
        if (!std.mem.eql(u8, strOf(m.object, "role").?, "system")) continue;
        systems += 1;
        try testing.expectEqualStrings("P\n\nD2", m.object.get("content").?.string);
    }
    try testing.expectEqual(@as(usize, 1), systems);

    const mid_wire = try providerWire(a, "custom", "http://127.0.0.1:9/v1",
        "{\"supportsMidConvoSystemMessages\":true}");
    const updates = try pi_wire.writeBody(a, .{ .model = "m", .msgs = &convo }, &mid_wire);
    const updates_json = try parseValue(a, updates);
    const out_msgs = updates_json.object.get("messages").?.array.items;
    try testing.expectEqual(@as(usize, 4), out_msgs.len);
    try testing.expectEqualStrings("system", strOf(out_msgs[0].object, "role").?);
    try testing.expectEqualStrings("P\n\nD", out_msgs[0].object.get("content").?.string);
    try testing.expectEqualStrings("system", strOf(out_msgs[2].object, "role").?);
    try testing.expectEqualStrings(
        "Updated system prompt section \"docs\":\n\nD2\n\nRemoved system prompt section \"gone\".",
        out_msgs[2].object.get("content").?.string,
    );

    // pz cannot write pi's mid-conversation `tools` system messages, so a model that asks for
    // them is refused rather than silently sent a different request.
    const refused = pi_wire.resolve(a, .{
        .id = "m",
        .provider = "custom",
        .compat = try compatFromJson(a, "{\"supportsMidConvoToolAdditions\":true}"),
    });
    try testing.expectError(error.UnknownCompat, refused);
    const accepted = try pi_wire.resolve(a, .{
        .id = "m",
        .provider = "custom",
        .compat = try compatFromJson(a, "{\"supportsMidConvoToolAdditions\":false}"),
    });
    try testing.expectEqual(false, accepted.compat.supports_mid_convo_tool_additions);
}

fn compatFromJson(a: Allocator, text: []const u8) !models_json.Compat {
    const o = (try parseValue(a, text)).object;
    const entries = try a.alloc(models_json.CompatEntry, o.count());
    var i: usize = 0;
    for (o.keys(), o.values()) |k, val| {
        entries[i] = .{ .key = k, .value = switch (val) {
            .bool => |b| .{ .bool = b },
            .string => |s| .{ .string = s },
            .integer => |n| .{ .integer = n },
            .null => .null,
            else => return error.UnknownCompat,
        } };
        i += 1;
    }
    return .{ .entries = entries };
}

fn providerWire(a: Allocator, provider: []const u8, base_url: []const u8, compat: []const u8) !pi_wire.Wire {
    const text = try std.fmt.allocPrint(a,
        \\{{"providers":{{"{s}":{{"baseUrl":"{s}","api":"openai-completions","compat":{s},"models":[{{"id":"m"}}]}}}}}}
    , .{ provider, base_url, compat });
    var cfg = try models_json.parse(a, text);
    defer cfg.deinit();
    const target = (try models_json.resolveModelTarget(a, cfg.get(provider).?, "m")).?;
    return pi_wire.resolve(a, pi_wire.specFromTarget(provider, "m", target));
}

// The fixture replay: every case's body and affinity headers are Pi 1.4.0's own output.
test "PI140-P19-writer-parity" {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(fixture_text, &digest, .{});
    try testing.expectEqualStrings(fixture_sha, &std.fmt.bytesToHex(digest, .lower));

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = (try parseValue(a, fixture_text)).object;
    try testing.expectEqual(@as(i64, fixture_cases), intOf(root, "caseCount").?);
    const cases = root.get("cases").?.array.items;
    try testing.expectEqual(fixture_cases, cases.len);

    var failed: usize = 0;
    for (cases) |cv| {
        const c = cv.object;
        const name = strOf(c, "name").?;
        var built = try caseRequest(testing.allocator, a, c.get("provider").?.object, c.get("model").?.object, c.get("contextInput").?.object, if (c.get("options")) |o| o.object else null);
        defer built.client.deinit();
        const body = built.client.chatBody(a, built.req) catch |err| {
            failed += 1;
            std.debug.print("P19 [{s}] pz failed: {s}\n", .{ name, @errorName(err) });
            continue;
        };
        const got = parseValue(a, body) catch {
            failed += 1;
            std.debug.print("P19 [{s}] body is not JSON\n", .{name});
            continue;
        };
        const want = c.get("body").?;
        const diff = try diffPath(a, got, want, "body");
        if (diff.len > 0) {
            failed += 1;
            std.debug.print("P19 [{s}] {s}\n", .{ name, diff });
        }

        // The affinity headers pi's client would send for this case.
        var hdrs = try built.client.requestHeaders(a, built.req);
        defer hdrs.deinit(a);
        const want_headers = c.get("headers").?.object;
        for (want_headers.keys(), want_headers.values()) |k, v| {
            var found = false;
            for (hdrs.items) |h| {
                if (!std.ascii.eqlIgnoreCase(h.name, k)) continue;
                found = true;
                if (!std.mem.eql(u8, h.value, v.string)) {
                    failed += 1;
                    std.debug.print("P19 [{s}] header {s}: got {s}; want {s}\n", .{ name, k, h.value, v.string });
                }
            }
            if (!found) {
                failed += 1;
                std.debug.print("P19 [{s}] header {s} missing\n", .{ name, k });
            }
        }
        for (hdrs.items) |h| {
            const affinity = std.ascii.eqlIgnoreCase(h.name, "x-session-id") or
                std.ascii.eqlIgnoreCase(h.name, "x-client-request-id") or
                std.ascii.eqlIgnoreCase(h.name, "x-session-affinity") or
                std.ascii.eqlIgnoreCase(h.name, "session_id");
            if (!affinity) continue;
            var expected = false;
            for (want_headers.keys()) |k| if (std.ascii.eqlIgnoreCase(k, h.name)) {
                expected = true;
            };
            if (!expected) {
                failed += 1;
                std.debug.print("P19 [{s}] unexpected affinity header {s}\n", .{ name, h.name });
            }
        }
    }
    try testing.expectEqual(@as(usize, 0), failed);
}
