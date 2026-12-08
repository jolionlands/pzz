//! PROVCFG: the providers the owner's Pi gets from TypeScript extensions are
//! native in a Pi-profile run (rows P10 and P11, and BASE-05).
//!
//! pz cannot run a TypeScript extension, so a Pi-profile run used to lose the
//! two providers the owner's profile registers that way:
//! `provider-nvidia-nim.ts` and `provider-ollama-cloud.ts`. pz ships them
//! natively: the endpoint, the dialect and the credential are pz's own, the
//! models are the profile's own, and the profile's extension file is what
//! says the provider exists at all.
//!
//! Every test here runs the real binary with a HOME of its own and a Pi agent
//! directory of its own, against a local stub server standing in for the
//! provider: the profile's `models.json` names the stub as the provider's
//! `baseUrl`, which is where pi's `model-config.js` applies a models.json
//! `baseUrl` ("Also applies to the provider's built-in models"). No provider
//! API is contacted and every credential is fake.
const std = @import("std");
const iog = @import("iog");
const http_mock = @import("../test/http_mock.zig");
const e2e = @import("pi_provider_e2e_test.zig");

const Profile = e2e.Profile;

/// The SSE a chat-completions provider answers with: one text delta, the
/// end of the reply, and the stream's end.
pub const chat_sse =
    "data: {\"id\":\"r1\",\"object\":\"chat.completion.chunk\",\"created\":0,\"model\":\"m\"," ++
    "\"choices\":[{\"index\":0,\"delta\":{\"content\":\"pong\"}}]}\n\n" ++
    "data: {\"id\":\"r1\",\"object\":\"chat.completion.chunk\",\"created\":0,\"model\":\"m\"," ++
    "\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
    "data: [DONE]\n\n";

fn sseResponse(body: []const u8) http_mock.Response {
    return .{
        .status = "200 OK",
        .headers = &.{
            "Content-Type: text/event-stream",
            "Connection: close",
        },
        .body = body,
    };
}

/// One stub answer, served once, that the run must reach.
fn stub(alloc: std.mem.Allocator, resp: http_mock.Response) !http_mock.Server {
    _ = alloc;
    const resps = [_]http_mock.Response{resp};
    return http_mock.Server.initSeqOwned(std.testing.allocator, &resps);
}

/// The extension file that registers the provider, as the owner's profile
/// holds it. pz matches the name pi would load the file by.
fn writeExtension(profile: *Profile, name: []const u8) !void {
    try iog.makePath(profile.tmp.dir, "home/.pi/agent/extensions");
    const path = try std.fmt.allocPrint(profile.alloc, "home/.pi/agent/extensions/{s}", .{name});
    defer profile.alloc.free(path);
    try iog.writeFile(profile.tmp.dir, path, "// the owner's provider extension\n");
}

/// The `models.json` of a profile that names the provider's models and its
/// endpoint, and no dialect: the native one stands.
fn providerModels(alloc: std.mem.Allocator, provider: []const u8, base_url: []const u8, model: []const u8) ![]u8 {
    return std.fmt.allocPrint(alloc,
        \\{{"providers":{{"{s}":{{"baseUrl":"{s}","models":[{{"id":"{s}","name":"{s} Model",
        \\ "reasoning":true,"contextWindow":128000,"maxTokens":4096}}]}}}}}}
    , .{ provider, base_url, model, model });
}

// --- 1. the models are listed ---------------------------------------------

test "PROVCFG-1 a Pi profile's nvidia extension lists the provider's models" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var profile = try Profile.init(alloc, &tmp);
    defer profile.deinit();
    try writeExtension(&profile, "provider-nvidia-nim.ts");
    try profile.writeSettings("{\"defaultProvider\":\"nvidia\",\"defaultModel\":\"nim-test-model\"}");
    // The profile's own credential store: pi reads `<agent dir>/auth.json`,
    // and the provider id is the key it stores the credential under.
    try profile.writeAuth("{\"nvidia\":{\"type\":\"api_key\",\"key\":\"nvapi-fake\"}}");
    const models = try providerModels(alloc, "nvidia", "http://127.0.0.1:1/v1", "nim-test-model");
    defer alloc.free(models);
    try profile.writeModels(models);

    var run = try profile.run(&.{"--list-models"});
    defer run.deinit(alloc);

    try std.testing.expectEqual(@as(u8, 0), run.code);
    // The provider and its model are listed, with the options the profile
    // gave the model.
    try std.testing.expect(std.mem.indexOf(u8, run.stdout, "nvidia") != null);
    try std.testing.expect(std.mem.indexOf(u8, run.stdout, "nim-test-model") != null);
    try std.testing.expect(std.mem.indexOf(u8, run.stdout, "128K") != null);
    // No credential reaches the table.
    try std.testing.expect(std.mem.indexOf(u8, run.stdout, "nvapi-fake") == null);
}

// --- 2. the request reaches the provider ----------------------------------

test "PROVCFG-2 a Pi profile's nvidia extension runs the provider over its endpoint" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var profile = try Profile.init(alloc, &tmp);
    defer profile.deinit();
    try writeExtension(&profile, "provider-nvidia-nim.ts");
    try profile.writeSettings("{\"defaultProvider\":\"nvidia\",\"defaultModel\":\"nim-test-model\"}");
    try profile.writeAuth("{\"nvidia\":{\"type\":\"api_key\",\"key\":\"nvapi-fake\"}}");

    var server = try stub(alloc, sseResponse(chat_sse));
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "/v1");
    defer alloc.free(url);
    const models = try providerModels(alloc, "nvidia", url, "nim-test-model");
    defer alloc.free(models);
    try profile.writeModels(models);

    const thr = try server.spawn();
    var run = try profile.run(&.{ "-p", "say hi in one word" });
    defer run.deinit(alloc);
    try server.join(thr);

    try std.testing.expectEqualStrings("", run.stderr);
    try std.testing.expectEqual(@as(u8, 0), run.code);
    try std.testing.expect(std.mem.indexOf(u8, run.stdout, "pong") != null);
    try std.testing.expectEqual(@as(usize, 1), server.requestCount());
    // The chat-completions dialect of the provider, over the endpoint the
    // profile named.
    try std.testing.expect(std.mem.indexOf(u8, server.request(0), "POST /v1/chat/completions HTTP/1.1") != null);
    // The profile's key is the request's credential.
    try std.testing.expect(std.mem.indexOf(u8, server.request(0), "authorization: Bearer nvapi-fake") != null);
    // The body names the model and asks for a stream.
    try std.testing.expect(std.mem.indexOf(u8, server.request(0), "\"model\":\"nim-test-model\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, server.request(0), "\"stream\":true") != null);
}

// --- 3. the provider's error is readable -----------------------------------

test "PROVCFG-3 a nvidia provider's error names the status and hides the key" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var profile = try Profile.init(alloc, &tmp);
    defer profile.deinit();
    try writeExtension(&profile, "provider-nvidia-nim.ts");
    try profile.writeSettings("{\"defaultProvider\":\"nvidia\",\"defaultModel\":\"nim-test-model\"}");
    try profile.writeAuth("{\"nvidia\":{\"type\":\"api_key\",\"key\":\"nvapi-fake\"}}");

    var server = try stub(alloc, .{
        .status = "401 Unauthorized",
        .headers = &.{
            "Content-Type: application/json",
            "Connection: close",
        },
        .body = "{\"error\":{\"code\":401,\"message\":\"API key not valid: nvapi-fake\"}}",
    });
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "/v1");
    defer alloc.free(url);
    const models = try providerModels(alloc, "nvidia", url, "nim-test-model");
    defer alloc.free(models);
    try profile.writeModels(models);

    const thr = try server.spawn();
    var run = try profile.run(&.{ "-p", "say hi in one word" });
    defer run.deinit(alloc);
    try server.join(thr);

    const output = try run.output(alloc);
    defer alloc.free(output);
    // The provider's own message, with the status in front of it.
    try std.testing.expect(std.mem.indexOf(u8, output, "401") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "API key not valid") != null);
    // The key itself is not printed.
    try std.testing.expect(std.mem.indexOf(u8, output, "nvapi-fake") == null);
}

// --- 4. without the extension the provider does not exist ------------------

test "PROVCFG-4 a profile without the nvidia extension names the provider it cannot use" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var profile = try Profile.init(alloc, &tmp);
    defer profile.deinit();
    // No extension file: the provider is one pz cannot host.
    try profile.writeSettings("{\"defaultProvider\":\"nvidia\",\"defaultModel\":\"nim-test-model\"}");
    try profile.writeAuth("{\"nvidia\":{\"type\":\"api_key\",\"key\":\"nvapi-fake\"}}");
    const models = try providerModels(alloc, "nvidia", "http://127.0.0.1:1/v1", "nim-test-model");
    defer alloc.free(models);
    try profile.writeModels(models);

    var run = try profile.run(&.{"--list-models"});
    defer run.deinit(alloc);

    const output = try run.output(alloc);
    defer alloc.free(output);
    // The provider is named, with the reason it cannot be used: never a
    // silent drop.
    try std.testing.expect(std.mem.indexOf(u8, output, "nvidia") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "cannot be used") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "nim-test-model") == null);
}

// --- 5. the second extension provider -------------------------------------

test "PROVCFG-5 a Pi profile's ollama-cloud extension lists and runs the provider" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var profile = try Profile.init(alloc, &tmp);
    defer profile.deinit();
    try writeExtension(&profile, "provider-ollama-cloud.ts");
    try profile.writeSettings("{\"defaultProvider\":\"ollama-cloud\",\"defaultModel\":\"deepseek-v4-flash:0731\"}");
    try profile.writeAuth("{\"ollama-cloud\":{\"type\":\"api_key\",\"key\":\"ollama-fake\"}}");

    var server = try stub(alloc, sseResponse(chat_sse));
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "/v1");
    defer alloc.free(url);
    const models = try providerModels(alloc, "ollama-cloud", url, "deepseek-v4-flash:0731");
    defer alloc.free(models);
    try profile.writeModels(models);

    const thr = try server.spawn();
    var run = try profile.run(&.{ "-p", "say hi in one word" });
    defer run.deinit(alloc);
    try server.join(thr);

    try std.testing.expectEqualStrings("", run.stderr);
    try std.testing.expectEqual(@as(u8, 0), run.code);
    try std.testing.expect(std.mem.indexOf(u8, run.stdout, "pong") != null);
    try std.testing.expect(std.mem.indexOf(u8, server.request(0), "POST /v1/chat/completions HTTP/1.1") != null);
    try std.testing.expect(std.mem.indexOf(u8, server.request(0), "authorization: Bearer ollama-fake") != null);
    try std.testing.expect(std.mem.indexOf(u8, server.request(0), "\"model\":\"deepseek-v4-flash:0731\"") != null);
}

// --- 6. BASE-05: the seven catalog keys work in Pi mode --------------------

test "PROVCFG-6 the seven catalog keys of the audit work in a Pi profile" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var profile = try Profile.init(alloc, &tmp);
    defer profile.deinit();
    // The seven provider keys the 10-20 audit names, as a profile's file
    // declares them: each names its own endpoint, its own dialect and its
    // own model.
    try profile.writeSettings("{}");
    try profile.writeAuth("{}");
    const models = try std.fmt.allocPrint(alloc,
        \\{{"providers":{{
        \\ "qwen38-gateway":{{"baseUrl":"http://127.0.0.1:1/v1","api":"openai-completions","apiKey":"k","models":[{{"id":"qwen38-gateway-1"}}]}},
        \\ "qwen38-gateway-lan":{{"baseUrl":"http://127.0.0.1:2/v1","api":"openai-completions","apiKey":"k","models":[{{"id":"qwen38-gateway-lan-1"}}]}},
        \\ "glm53-gateway":{{"baseUrl":"http://127.0.0.1:3/v1","api":"openai-completions","apiKey":"k","models":[{{"id":"glm53-gateway-1"}}]}},
        \\ "glm53-gateway-lan":{{"baseUrl":"http://127.0.0.1:4/v1","api":"openai-completions","apiKey":"k","models":[{{"id":"glm53-gateway-lan-1"}}]}},
        \\ "fleet-ling":{{"baseUrl":"http://127.0.0.1:5/v1","api":"openai-completions","apiKey":"k","models":[{{"id":"fleet-ling-1"}}]}},
        \\ "fleet-ling-p100":{{"baseUrl":"http://127.0.0.1:6/v1","api":"openai-completions","apiKey":"k","models":[{{"id":"fleet-ling-p100-1"}}]}},
        \\ "lattice":{{"baseUrl":"http://127.0.0.1:7/v1","api":"openai-completions","apiKey":"k","models":[{{"id":"lattice-1"}}]}}
        \\}}}}
    , .{});
    defer alloc.free(models);
    try profile.writeModels(models);

    var run = try profile.run(&.{"--list-models"});
    defer run.deinit(alloc);

    try std.testing.expectEqual(@as(u8, 0), run.code);
    // Every key is listed with its model: a profile's file that names a
    // dialect pz speaks works in Pi mode.
    for ([_][]const u8{
        "qwen38-gateway",
        "qwen38-gateway-lan",
        "glm53-gateway",
        "glm53-gateway-lan",
        "fleet-ling",
        "fleet-ling-p100",
        "lattice",
    }) |key| {
        try std.testing.expect(std.mem.indexOf(u8, run.stdout, key) != null);
    }
    try std.testing.expect(std.mem.indexOf(u8, run.stdout, "qwen38-gateway-1") != null);
    try std.testing.expect(std.mem.indexOf(u8, run.stdout, "lattice-1") != null);
}

// --- 7. BASE-05: a provider kind pz cannot speak is named ------------------

test "PROVCFG-7 a provider kind pz cannot speak is named with the reason" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var profile = try Profile.init(alloc, &tmp);
    defer profile.deinit();
    // A dialect pz does not know: the provider is refused, and the refusal
    // names it.
    try profile.writeSettings("{\"defaultProvider\":\"qwen38-gateway\",\"defaultModel\":\"m\"}");
    try profile.writeAuth("{\"qwen38-gateway\":{\"type\":\"api_key\",\"key\":\"k\"}}");
    try profile.writeModels(
        "{\"providers\":{\"qwen38-gateway\":{\"baseUrl\":\"http://127.0.0.1:1/v1\",\"api\":\"google-vertex\",\"apiKey\":\"k\",\"models\":[{\"id\":\"m\"}]}}}",
    );

    var run = try profile.run(&.{ "-p", "say hi in one word" });
    defer run.deinit(alloc);

    const output = try run.output(alloc);
    defer alloc.free(output);
    try std.testing.expect(std.mem.indexOf(u8, output, "qwen38-gateway") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "cannot be used") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "google-vertex") != null);
}
