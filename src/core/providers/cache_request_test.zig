//! CACHE-7: the fields of a native chat-completions request that decide
//! caching and routing affinity.
//!
//! A Pi profile run writes pi-ai's request whole (`pi_wire.zig`). A native run
//! writes pz's own body, and until now it sent none of the fields pi sends for
//! the cache: no `prompt_cache_key`, no session-affinity headers, no `store`,
//! and `stream_options` whether the model accepted it or not. These tests pin
//! the native writer to pi's `detectCompat`/`getCompat` answer for the four
//! fields that affect caching and affinity - and to nothing else.
const std = @import("std");
const oc = @import("openai_compat.zig");
const pi_wire = @import("pi_wire.zig");
const models_json = @import("models_json.zig");
const api = @import("api.zig");
const t = std.testing;

const msgs = [_]api.Msg{.{ .role = .user, .parts = &.{.{ .text = "hi" }} }};

/// A native chat-completions client over `base_url`, wired the way the app
/// wires one: pi's cache/routing facts for the model in `Config.cache_facts`.
fn client(alloc: std.mem.Allocator, spec: pi_wire.Spec) !oc.Client {
    return oc.Client.init(alloc, .{
        .dialect = .chat_completions,
        .base_url = spec.base_url,
        .api_key = "fake-key",
        .cache_facts = try pi_wire.cacheFacts(spec),
    });
}

fn hasHeader(hdrs: []const std.http.Header, name: []const u8) bool {
    for (hdrs) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return true;
    return false;
}

/// `unit` repeated `count` times: a session id of a known code-point count.
fn repeat(alloc: std.mem.Allocator, comptime unit: []const u8, count: usize) ![]u8 {
    const out = try alloc.alloc(u8, unit.len * count);
    for (0..count) |i| @memcpy(out[i * unit.len ..][0..unit.len], unit);
    return out;
}

fn hasHeaderValue(hdrs: []const std.http.Header, name: []const u8, value: []const u8) bool {
    for (hdrs) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return std.mem.eql(u8, h.value, value);
    return false;
}

test "CACHE-7a an api.openai.com turn names its prompt cache, clamped as pi clamps it" {
    const alloc = t.allocator;
    // pi: `model.baseUrl.includes("api.openai.com")` turns `prompt_cache_key`
    // on, with the session id clamped to 64 code points.
    const spec: pi_wire.Spec = .{
        .provider = "openai",
        .id = "gpt-5",
        .base_url = "https://api.openai.com/v1",
    };
    const facts = try pi_wire.cacheFacts(spec);
    try t.expect(facts.prompt_cache_key);
    var c = try client(alloc, spec);
    defer c.deinit();

    const named = try c.chatBody(alloc, .{ .model = spec.id, .msgs = &msgs, .session_id = "sess-1" });
    defer alloc.free(named);
    try t.expect(std.mem.indexOf(u8, named, "\"prompt_cache_key\":\"sess-1\"") != null);

    // The clamp counts code points, not bytes: 70 two-byte letters become 64.
    const long = try repeat(alloc, "é", 70);
    defer alloc.free(long);
    const clamped = try c.chatBody(alloc, .{ .model = spec.id, .msgs = &msgs, .session_id = long });
    defer alloc.free(clamped);
    const clave = "\"prompt_cache_key\":\"";
    const at = std.mem.indexOf(u8, clamped, clave) orelse return error.TestUnexpectedResult;
    const got = clamped[at + clave.len ..];
    const want = long[0 .. 64 * "é".len];
    try t.expectEqualStrings(want, got[0..want.len]);
    try t.expect(got.len > want.len and got[want.len] == '"');

    // No session id, no key.
    const anon = try c.chatBody(alloc, .{ .model = spec.id, .msgs = &msgs });
    defer alloc.free(anon);
    try t.expect(std.mem.indexOf(u8, anon, "prompt_cache_key") == null);
}

test "CACHE-7b a vLLM router's turn carries no prompt_cache_key" {
    const alloc = t.allocator;
    // The owner's shape: provider "hub", a vLLM-backed router. pi's
    // condition is the base URL, so no key is written for it.
    const spec: pi_wire.Spec = .{
        .api = "openai-completions",
        .provider = "hub",
        .id = "glm-5.3-flash",
        .base_url = "https://router.example/v1",
    };
    const facts = try pi_wire.cacheFacts(spec);
    try t.expect(!facts.prompt_cache_key);
    var c = try client(alloc, spec);
    defer c.deinit();
    const body = try c.chatBody(alloc, .{ .model = spec.id, .msgs = &msgs, .session_id = "sess-1" });
    defer alloc.free(body);
    try t.expect(std.mem.indexOf(u8, body, "prompt_cache_key") == null);
}

test "CACHE-7c the owner's router gets pi's store and stream_options, and no affinity header" {
    const alloc = t.allocator;
    const spec: pi_wire.Spec = .{
        .api = "openai-completions",
        .provider = "hub",
        .id = "glm-5.3-flash",
        .base_url = "https://router.example/v1",
    };
    // pi's `detectCompat` for a generic provider: both switches on, no
    // session-affinity headers.
    const facts = try pi_wire.cacheFacts(spec);
    try t.expect(facts.store);
    try t.expect(facts.usage_in_streaming);
    try t.expect(!facts.send_affinity);

    var c = try client(alloc, spec);
    defer c.deinit();
    const body = try c.chatBody(alloc, .{ .model = spec.id, .msgs = &msgs, .session_id = "sess-1" });
    defer alloc.free(body);
    try t.expect(std.mem.indexOf(u8, body, "\"store\":false") != null);
    try t.expect(std.mem.indexOf(u8, body, "\"stream_options\":{\"include_usage\":true}") != null);

    // Headers are built in the request's arena, as the client does.
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const hdrs = try c.requestHeaders(arena.allocator(), .{ .model = spec.id, .msgs = &msgs, .session_id = "sess-1" });
    try t.expect(!hasHeader(hdrs.items, "session_id"));
    try t.expect(!hasHeader(hdrs.items, "x-session-id"));
}

test "CACHE-7d a model that turns the switches off sends neither field" {
    const alloc = t.allocator;
    const off = models_json.Compat{ .entries = &.{
        .{ .key = "supportsStore", .value = .{ .bool = false } },
        .{ .key = "supportsUsageInStreaming", .value = .{ .bool = false } },
    } };
    const spec: pi_wire.Spec = .{
        .provider = "hub",
        .id = "glm-5.3-flash",
        .base_url = "https://router.example/v1",
        .compat = off,
    };
    const facts = try pi_wire.cacheFacts(spec);
    try t.expect(!facts.store);
    try t.expect(!facts.usage_in_streaming);
    var c = try client(alloc, spec);
    defer c.deinit();
    const body = try c.chatBody(alloc, .{ .model = spec.id, .msgs = &msgs });
    defer alloc.free(body);
    try t.expect(std.mem.indexOf(u8, body, "\"store\"") == null);
    try t.expect(std.mem.indexOf(u8, body, "stream_options") == null);
}

test "CACHE-7e the session id rides in pi's affinity headers when the dial asks for them" {
    const alloc = t.allocator;
    // OpenRouter's detected dial: one `x-session-id`.
    const or_spec: pi_wire.Spec = .{
        .provider = "openrouter",
        .id = "qwen/qwen3-235b",
        .base_url = "https://openrouter.ai/api/v1",
    };
    const or_facts = try pi_wire.cacheFacts(or_spec);
    try t.expect(or_facts.send_affinity);
    try t.expectEqual(pi_wire.AffinityFormat.openrouter, or_facts.affinity);
    var or_client = try client(alloc, or_spec);
    defer or_client.deinit();
    // Headers are built in the request's arena, as the client does.
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const ar = arena.allocator();
    const or_hdrs = try or_client.requestHeaders(ar, .{ .model = or_spec.id, .msgs = &msgs, .session_id = "sess-7" });
    try t.expect(hasHeaderValue(or_hdrs.items, "x-session-id", "sess-7"));
    try t.expect(!hasHeader(or_hdrs.items, "session_id"));

    // The OpenAI trio, for a model that declares it (pi's Gemini
    // OpenAI-compatible endpoint declares exactly this).
    const trio = models_json.Compat{ .entries = &.{
        .{ .key = "sendSessionAffinityHeaders", .value = .{ .bool = true } },
        .{ .key = "sessionAffinityFormat", .value = .{ .string = "openai" } },
    } };
    const gem_spec: pi_wire.Spec = .{
        .provider = "gemini",
        .id = "gemini-2.5-pro",
        .base_url = "https://generativelanguage.example/v1beta/openai",
        .compat = trio,
    };
    var gem_client = try client(alloc, gem_spec);
    defer gem_client.deinit();
    const gem_hdrs = try gem_client.requestHeaders(ar, .{ .model = gem_spec.id, .msgs = &msgs, .session_id = "sess-7" });
    try t.expect(hasHeaderValue(gem_hdrs.items, "session_id", "sess-7"));
    try t.expect(hasHeaderValue(gem_hdrs.items, "x-client-request-id", "sess-7"));
    try t.expect(hasHeaderValue(gem_hdrs.items, "x-session-affinity", "sess-7"));

    // And no session, no headers.
    const none = try or_client.requestHeaders(ar, .{ .model = or_spec.id, .msgs = &msgs });
    try t.expect(!hasHeader(none.items, "x-session-id"));
}

test "CACHE-7f pi's detectCompat answers for the providers that differ" {
    // DeepSeek: a non-standard provider, so no `store`; usage in streaming
    // still on; no affinity.
    const ds = try pi_wire.cacheFacts(.{
        .provider = "deepseek",
        .id = "deepseek-chat",
        .base_url = "https://api.deepseek.com/v1",
    });
    try t.expect(!ds.store);
    try t.expect(ds.usage_in_streaming);
    try t.expect(!ds.send_affinity);

    // A declared value wins over the detection.
    const declared = models_json.Compat{ .entries = &.{
        .{ .key = "supportsStore", .value = .{ .bool = true } },
    } };
    const ds_on = try pi_wire.cacheFacts(.{
        .provider = "deepseek",
        .id = "deepseek-chat",
        .base_url = "https://api.deepseek.com/v1",
        .compat = declared,
    });
    try t.expect(ds_on.store);

    // A malformed value is refused, as everywhere else in pz's compat reading.
    const broken = models_json.Compat{ .entries = &.{
        .{ .key = "sessionAffinityFormat", .value = .{ .string = "grpc" } },
    } };
    try t.expectError(error.UnknownCompat, pi_wire.cacheFacts(.{
        .provider = "hub",
        .id = "glm-5.3-flash",
        .base_url = "https://router.example/v1",
        .compat = broken,
    }));
}
