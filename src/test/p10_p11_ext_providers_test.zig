//! P10-NIM / P11-OLLAMA: the two providers the owner's Pi profile gets from
//! its own TypeScript extension files (`provider-nvidia-nim.ts` and
//! `provider-ollama-cloud.ts`), qualified end to end.
//!
//! pz cannot run a TypeScript extension, so it ships both providers itself
//! (`src/core/providers/pi_ext_providers.zig`): the profile's extension file
//! is what says the provider exists, pz's own table says which endpoint and
//! which dialect it speaks, and the profile's `models.json` names its models,
//! its endpoint override and its key.
//!
//! Every test runs the real binary with a HOME of its own and a Pi agent
//! directory of its own, against a local stub standing in for the provider. No
//! provider API is contacted and every credential is fake.
//!
//! The pi-ai 1.4.0 facts the expectations come from are named at each
//! assertion. The reference is pi-ai's own `dist/api/openai-completions.js`
//! and `dist/utils/identity.js` (the `.pi-ref/1.4.0/pi-ai` tree of commit
//! 427abea), and pi-coding-agent's `dist/core/model-config.js` for the
//! `models.json` rules.
const std = @import("std");
const iog = @import("iog");
const http_mock = @import("http_mock.zig");
const e2e = @import("../app/pi_provider_e2e_test.zig");
const models_json = @import("../core/providers/models_json.zig");
const ext_providers = @import("../core/providers/pi_ext_providers.zig");

const Profile = e2e.Profile;
const Allocator = std.mem.Allocator;

// ── Fixtures ────────────────────────────────────────────────────────────

/// The key the stub sees. Every credential in this file is fake.
const fake_key = "nvapi-fake-ollama";
/// The environment variable the profile's `apiKey` names.
const fake_env = "FAKE_ENV";

/// The SSE a chat-completions provider answers with: two text deltas, the end
/// of the reply, and the stream's usage chunk.
const multi_sse =
    "data: {\"id\":\"r1\",\"object\":\"chat.completion.chunk\",\"created\":0,\"model\":\"m\"," ++
    "\"choices\":[{\"index\":0,\"delta\":{\"content\":\"po\"}}]}\n\n" ++
    "data: {\"id\":\"r1\",\"object\":\"chat.completion.chunk\",\"created\":0,\"model\":\"m\"," ++
    "\"choices\":[{\"index\":0,\"delta\":{\"content\":\"ng\"}}]}\n\n" ++
    "data: {\"id\":\"r1\",\"object\":\"chat.completion.chunk\",\"created\":0,\"model\":\"m\"," ++
    "\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
    "data: {\"id\":\"r1\",\"object\":\"chat.completion.chunk\",\"created\":0,\"model\":\"m\",\"choices\":[]," ++
    "\"usage\":{\"prompt_tokens\":11,\"completion_tokens\":7,\"total_tokens\":18}}\n\n" ++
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

/// The stub's answers, served in order. The server owns its own copies, so a
/// caller's temporaries are safe.
fn stub(resps: []const http_mock.Response) !http_mock.Server {
    return http_mock.Server.initSeqOwned(std.testing.allocator, resps);
}

/// Append a JSON string. The values are the test's own ASCII (provider ids,
/// URLs, model ids, key specs), so no escaping is needed.
fn appendJsonString(list: *std.ArrayListUnmanaged(u8), alloc: Allocator, text: []const u8) !void {
    try list.append(alloc, '"');
    try list.appendSlice(alloc, text);
    try list.append(alloc, '"');
}

/// The profile's `settings.json`: the provider and the model the run uses.
fn settingsJson(alloc: Allocator, provider: []const u8, model: []const u8) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, "{\"defaultProvider\":");
    try appendJsonString(&out, alloc, provider);
    try out.appendSlice(alloc, ",\"defaultModel\":");
    try appendJsonString(&out, alloc, model);
    try out.append(alloc, '}');
    return out.toOwnedSlice(alloc);
}

/// The profile's `settings.json` with pi's agent-level retry delay shortened,
/// so a test that watches a retry does not wait for pi's own backoff.
fn fastRetrySettings(alloc: Allocator, provider: []const u8, model: []const u8) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, "{\"defaultProvider\":");
    try appendJsonString(&out, alloc, provider);
    try out.appendSlice(alloc, ",\"defaultModel\":");
    try appendJsonString(&out, alloc, model);
    try out.appendSlice(alloc, ",\"retry\":{\"baseDelayMs\":1,\"maxRetries\":3}}");
    return out.toOwnedSlice(alloc);
}

/// The profile's `models.json`: the provider's model, the endpoint the stub
/// answers on, and the key.
///
/// The entry names no dialect: pz's own provider supplies it, the way pi's
/// built-in provider does (`model-config.js`: a provider's `baseUrl` "Also
/// applies to the provider's built-in models"). The key spec is the owner's
/// own shape: a `$NAME` the environment holds.
fn modelsJson(alloc: Allocator, provider: []const u8, base_url: []const u8, model: []const u8, key_spec: []const u8) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, "{\"providers\":{");
    try appendJsonString(&out, alloc, provider);
    try out.appendSlice(alloc, ":{\"apiKey\":");
    try appendJsonString(&out, alloc, key_spec);
    try out.appendSlice(alloc, ",\"baseUrl\":");
    try appendJsonString(&out, alloc, base_url);
    try out.appendSlice(alloc, ",\"models\":[{\"id\":");
    try appendJsonString(&out, alloc, model);
    try out.appendSlice(alloc, ",\"reasoning\":true,\"contextWindow\":128000,\"maxTokens\":4096}]}}}");
    return out.toOwnedSlice(alloc);
}

/// The body of the captured request.
fn bodyOf(request: []const u8) []const u8 {
    const split = std.mem.indexOf(u8, request, "\r\n\r\n") orelse return "";
    return request[split + 4 ..];
}

/// The body of the captured request, parsed.
fn bodyJson(alloc: Allocator, request: []const u8) !std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, alloc, bodyOf(request), .{ .allocate = .alloc_always, .parse_numbers = false });
}

/// A number the body carries, read the way the body writes it.
fn numberOf(value: std.json.Value) !f64 {
    return switch (value) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        .number_string => |s| std.fmt.parseFloat(f64, s),
        else => error.NotANumber,
    };
}

/// The role the first message of the body carries.
fn firstRole(body: std.json.Value) ![]const u8 {
    const messages = body.object.get("messages").?.array;
    return switch (messages.items[0]) {
        .object => |o| switch (o.get("role").?) {
            .string => |s| s,
            else => error.NotAString,
        },
        else => error.NotAnObject,
    };
}

/// The provider's credential in the environment, so a `$NAME` key spec
/// resolves. The caller owns the map and frees it when the run is over.
fn fakeKeyEnv(alloc: Allocator) !std.process.Environ.Map {
    var extra = try iog.environMap(alloc);
    errdefer extra.deinit();
    try extra.put(fake_env, fake_key);
    return extra;
}

// ── P10: the NVIDIA NIM provider ────────────────────────────────────────

test "P10-NIM-1 the nvidia extension file is what makes the provider exist" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var profile = try Profile.init(alloc, &tmp);
    defer profile.deinit();
    var extra = try fakeKeyEnv(alloc);
    defer extra.deinit();
    profile.extra_env = extra;
    try profile.writeAuth("{}");
    const settings = try settingsJson(alloc, "nvidia", "nim-test-model");
    defer alloc.free(settings);
    try profile.writeSettings(settings);
    const models = try modelsJson(alloc, "nvidia", "http://127.0.0.1:1/v1", "nim-test-model", "$" ++ fake_env);
    defer alloc.free(models);
    try profile.writeModels(models);
    // The extension file: pi loads every `*.ts` in the profile's `extensions`
    // folder, and pz matches the name pi would load it by.
    try profile.writeExtension("provider-nvidia-nim.ts", "// the owner's provider extension\n");

    var run = try profile.run(&.{"--list-models"});
    defer run.deinit(alloc);
    try std.testing.expectEqual(@as(u8, 0), run.code);
    // The provider and its model are listed.
    try std.testing.expect(std.mem.indexOf(u8, run.stdout, "nvidia") != null);
    try std.testing.expect(std.mem.indexOf(u8, run.stdout, "nim-test-model") != null);
    // No credential reaches the table.
    try std.testing.expect(std.mem.indexOf(u8, run.stdout, fake_key) == null);
}

test "P10-NIM-2 without the extension file the provider is named, not silently dropped" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var profile = try Profile.init(alloc, &tmp);
    defer profile.deinit();
    var extra = try fakeKeyEnv(alloc);
    defer extra.deinit();
    profile.extra_env = extra;
    try profile.writeAuth("{}");
    const settings = try settingsJson(alloc, "nvidia", "nim-test-model");
    defer alloc.free(settings);
    try profile.writeSettings(settings);
    const models = try modelsJson(alloc, "nvidia", "http://127.0.0.1:1/v1", "nim-test-model", "$" ++ fake_env);
    defer alloc.free(models);
    try profile.writeModels(models);
    // No extension file: the provider is one pz cannot host, and the file
    // names no dialect for it.

    var run = try profile.run(&.{"--list-models"});
    defer run.deinit(alloc);
    const output = try run.output(alloc);
    defer alloc.free(output);
    // The provider is named, with the reason it cannot be used.
    try std.testing.expect(std.mem.indexOf(u8, output, "nvidia") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "cannot be used") != null);
    // And its model is not listed.
    try std.testing.expect(std.mem.indexOf(u8, output, "nim-test-model") == null);
}

test "P10-NIM-3 --no-extensions switches the provider off again" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var profile = try Profile.init(alloc, &tmp);
    defer profile.deinit();
    var extra = try fakeKeyEnv(alloc);
    defer extra.deinit();
    profile.extra_env = extra;
    try profile.writeAuth("{}");
    const settings = try settingsJson(alloc, "nvidia", "nim-test-model");
    defer alloc.free(settings);
    try profile.writeSettings(settings);
    const models = try modelsJson(alloc, "nvidia", "http://127.0.0.1:1/v1", "nim-test-model", "$" ++ fake_env);
    defer alloc.free(models);
    try profile.writeModels(models);
    // The file is there, but the run says it loads no extensions.
    try profile.writeExtension("provider-nvidia-nim.ts", "// the owner's provider extension\n");

    var run = try profile.run(&.{ "--no-extensions", "--list-models" });
    defer run.deinit(alloc);
    const output = try run.output(alloc);
    defer alloc.free(output);
    try std.testing.expect(std.mem.indexOf(u8, output, "nvidia") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "cannot be used") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "nim-test-model") == null);
}

test "P10-NIM-4 the declaration-only entry takes pz's own endpoint and dialect" {
    const alloc = std.testing.allocator;
    // The owner's own shape: a provider entry with an apiKey and nothing else.
    const declaration = "{\"providers\":{\"nvidia\":{\"apiKey\":\"$" ++ fake_env ++ "\"}}}";
    const natives = try ext_providers.nativesFor(alloc, &.{"nvidia"});
    defer alloc.free(natives);

    // With the extension registered, the provider's own endpoint and dialect
    // stand where the file names none.
    var cfg = try models_json.parseWithNatives(alloc, declaration, natives);
    defer cfg.deinit();
    const provider = cfg.get("nvidia").?;
    try std.testing.expectEqualStrings("https://integrate.api.nvidia.com/v1", provider.base_url.?);
    try std.testing.expectEqual(models_json.Api.openai_completions, provider.api.?);
    try std.testing.expectEqualStrings("$" ++ fake_env, provider.api_key.?);
    // The file's own models stay the profile's: pz cannot read the extension's
    // model list.
    try std.testing.expectEqual(@as(usize, 0), provider.models.len);

    // Without it, the same entry owns no endpoint and no dialect, so it is a
    // declaration of a provider pz cannot host.
    var bare = try models_json.parseWithNatives(alloc, declaration, &.{});
    defer bare.deinit();
    const bare_provider = bare.get("nvidia").?;
    try std.testing.expect(bare_provider.base_url == null);
    try std.testing.expect(bare_provider.api == null);
}

test "P10-NIM-5 the key reaches the provider as a bearer token" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var profile = try Profile.init(alloc, &tmp);
    defer profile.deinit();
    var extra = try fakeKeyEnv(alloc);
    defer extra.deinit();
    profile.extra_env = extra;
    try profile.writeAuth("{}");
    const settings = try settingsJson(alloc, "nvidia", "nim-test-model");
    defer alloc.free(settings);
    try profile.writeSettings(settings);

    var server = try stub(&.{sseResponse(multi_sse)});
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "/v1");
    defer alloc.free(url);
    // The profile's entry: the key comes from the environment, the endpoint
    // from the file (pi's rule: a provider's `baseUrl` "Also applies to the
    // provider's built-in models", `model-config.js`).
    const models = try modelsJson(alloc, "nvidia", url, "nim-test-model", "$" ++ fake_env);
    defer alloc.free(models);
    try profile.writeModels(models);
    try profile.writeExtension("provider-nvidia-nim.ts", "// the owner's provider extension\n");

    const thr = try server.spawn();
    var run = try profile.run(&.{ "-nt", "-p", "say hi in one word" });
    defer run.deinit(alloc);
    try server.join(thr);

    try std.testing.expectEqual(@as(u8, 0), run.code);
    try std.testing.expectEqual(@as(usize, 1), server.requestCount());
    const request = server.request(0);
    // The chat-completions dialect, over the endpoint the file named.
    try std.testing.expect(std.mem.indexOf(u8, request, "POST /v1/chat/completions HTTP/1.1") != null);
    // The profile's key is the request's credential.
    try std.testing.expectEqualStrings("Bearer " ++ fake_key, http_mock.header(request, "authorization").?);
    // The key is never printed.
    const output = try run.output(alloc);
    defer alloc.free(output);
    try std.testing.expect(std.mem.indexOf(u8, output, fake_key) == null);
}

test "P10-NIM-6 the request carries pi-ai's nvidia body" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var profile = try Profile.init(alloc, &tmp);
    defer profile.deinit();
    var extra = try fakeKeyEnv(alloc);
    defer extra.deinit();
    profile.extra_env = extra;
    try profile.writeAuth("{}");
    const settings = try settingsJson(alloc, "nvidia", "nim-test-model");
    defer alloc.free(settings);
    try profile.writeSettings(settings);

    var server = try stub(&.{sseResponse(multi_sse)});
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "/v1");
    defer alloc.free(url);
    const models = try modelsJson(alloc, "nvidia", url, "nim-test-model", "$" ++ fake_env);
    defer alloc.free(models);
    try profile.writeModels(models);
    try profile.writeExtension("provider-nvidia-nim.ts", "// the owner's provider extension\n");

    const thr = try server.spawn();
    var run = try profile.run(&.{ "-nt", "-p", "say hi in one word" });
    defer run.deinit(alloc);
    try server.join(thr);
    try std.testing.expectEqual(@as(u8, 0), run.code);

    const request = server.request(0);
    var body = try bodyJson(alloc, request);
    defer body.deinit();
    const fields = body.value.object;
    // The model the profile named.
    try std.testing.expectEqualStrings("nim-test-model", fields.get("model").?.string);
    // pi-ai `buildParams` (openai-completions.js:568): the stream and its
    // usage are always asked for (`:579`, `:587`).
    try std.testing.expect(fields.get("stream").?.bool);
    try std.testing.expect(fields.get("stream_options").? == .object);
    // pi-ai `detectCompat` (openai-completions.js:1229): nvidia is a
    // non-standard provider (`:1241`, `:1245`), so it does not take `store`
    // (`:1271`, written at `:590`) ...
    try std.testing.expect(fields.get("store") == null);
    // ... and it takes the reply ceiling in `max_tokens` (`:1259`, `:1276`,
    // written at `:593`).
    try std.testing.expectEqual(@as(i64, 4096), try numberOf(fields.get("max_tokens").?));
    try std.testing.expect(fields.get("max_completion_tokens") == null);
    // pi-ai `buildParams` (openai-completions.js:905): the instruction travels
    // as a `system` message for a provider that does not support the
    // `developer` role (`detectCompat` `:1272`).
    try std.testing.expectEqualStrings("system", try firstRole(body.value));
    // pi-ai `detectCompat` (openai-completions.js:1273): nvidia does not take
    // a reasoning effort, so the request carries none.
    try std.testing.expect(fields.get("reasoning_effort") == null);

    // pi-ai `utils/identity.js` `getAttributionHeaders` (`:65`): the NVIDIA
    // NIM rule (`:59`, `:78`) sends the capitalized origin.
    const origins = try http_mock.headerValues(alloc, request, "x-billing-invoke-origin");
    defer alloc.free(origins);
    try std.testing.expectEqual(@as(usize, 1), origins.len);
    try std.testing.expectEqualStrings("Pi", origins[0]);
    // pi-ai `getIdentityHeaders` (`:98`): the client identity is in front, and
    // it is the *only* `User-Agent` on the wire. Pi sends one header (`:97-99`
    // builds the list, and its `fetch` adds no second one); the std client's
    // own `zig/<version> (std.http)` must not ride along beside Pi's.
    const user_agents = try http_mock.headerValues(alloc, request, "user-agent");
    defer alloc.free(user_agents);
    try std.testing.expectEqual(@as(usize, 1), user_agents.len);
    try std.testing.expect(std.mem.startsWith(u8, user_agents[0], "pi/1.4.0 ("));
}

test "P10-NIM-7 the model's own sampling and provider options reach the body" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var profile = try Profile.init(alloc, &tmp);
    defer profile.deinit();
    var extra = try fakeKeyEnv(alloc);
    defer extra.deinit();
    profile.extra_env = extra;
    try profile.writeAuth("{}");
    const settings = try settingsJson(alloc, "nvidia", "nim-test-model");
    defer alloc.free(settings);
    try profile.writeSettings(settings);

    var server = try stub(&.{sseResponse(multi_sse)});
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "/v1");
    defer alloc.free(url);
    // The model's own options: the sampling defaults, the sampling defaults
    // of the thinking level the request lands on, and the provider routing
    // preferences.
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(alloc);
    try out.appendSlice(alloc, "{\"providers\":{\"nvidia\":{\"apiKey\":\"$" ++ fake_env ++ "\",\"baseUrl\":\"");
    try out.appendSlice(alloc, url);
    try out.appendSlice(alloc, "\",\"models\":[{\"id\":\"nim-test-model\",\"reasoning\":true,\"contextWindow\":128000,\"maxTokens\":4096," ++
        "\"samplingParams\":{\"temperature\":0.3,\"top_k\":5}," ++
        "\"samplingParamsByThinkingLevel\":{\"medium\":{\"top_k\":7}}," ++
        "\"compat\":{\"vercelGatewayRouting\":{\"only\":[\"nvidia\"],\"order\":[\"nvidia\"]}}}]}}}");
    const models = try out.toOwnedSlice(alloc);
    defer alloc.free(models);
    try profile.writeModels(models);
    try profile.writeExtension("provider-nvidia-nim.ts", "// the owner's provider extension\n");

    const thr = try server.spawn();
    var run = try profile.run(&.{ "-nt", "-p", "say hi in one word" });
    defer run.deinit(alloc);
    try server.join(thr);
    try std.testing.expectEqual(@as(u8, 0), run.code);

    var body = try bodyJson(alloc, server.request(0));
    defer body.deinit();
    const fields = body.value.object;
    // pi-ai `buildParams` (openai-completions.js:752): the model's own
    // sampling params are assigned into the body.
    try std.testing.expectEqual(@as(f64, 0.3), try numberOf(fields.get("temperature").?));
    // pi-ai `resolveSamplingParams`: the clamped level's params are merged
    // over the model's own, so `top_k` is the level's.
    try std.testing.expectEqual(@as(f64, 7), try numberOf(fields.get("top_k").?));
    // pi-ai `buildParams` (openai-completions.js:741-748): the Vercel gateway
    // routing preferences travel as the provider options.
    const options = fields.get("providerOptions").?.object;
    const gateway = options.get("gateway").?.object;
    try std.testing.expectEqualStrings("nvidia", gateway.get("only").?.array.items[0].string);
    try std.testing.expectEqualStrings("nvidia", gateway.get("order").?.array.items[0].string);
}

test "P10-NIM-8 the stream renders every delta and the usage" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var profile = try Profile.init(alloc, &tmp);
    defer profile.deinit();
    var extra = try fakeKeyEnv(alloc);
    defer extra.deinit();
    profile.extra_env = extra;
    try profile.writeAuth("{}");
    const settings = try settingsJson(alloc, "nvidia", "nim-test-model");
    defer alloc.free(settings);
    try profile.writeSettings(settings);

    var server = try stub(&.{sseResponse(multi_sse)});
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "/v1");
    defer alloc.free(url);
    const models = try modelsJson(alloc, "nvidia", url, "nim-test-model", "$" ++ fake_env);
    defer alloc.free(models);
    try profile.writeModels(models);
    try profile.writeExtension("provider-nvidia-nim.ts", "// the owner's provider extension\n");

    const thr = try server.spawn();
    var run = try profile.run(&.{ "-nt", "-p", "say hi in one word" });
    defer run.deinit(alloc);
    try server.join(thr);

    try std.testing.expectEqual(@as(u8, 0), run.code);
    try std.testing.expectEqualStrings("", run.stderr);
    // Both deltas, in order: pi's text print mode writes the text of the last
    // assistant message (`modes/print-mode.js:119-128`).
    try std.testing.expect(std.mem.indexOf(u8, run.stdout, "pong") != null);

    // The usage the last chunk carried is in the JSON event stream: pi's
    // `modes/json-event.js` carries it on the `message_update` record.
    var json_server = try stub(&.{sseResponse(multi_sse)});
    defer json_server.deinit();
    const json_url = try json_server.urlAlloc(alloc, "/v1");
    defer alloc.free(json_url);
    const json_models = try modelsJson(alloc, "nvidia", json_url, "nim-test-model", "$" ++ fake_env);
    defer alloc.free(json_models);
    try profile.writeModels(json_models);
    const json_thr = try json_server.spawn();
    var json_run = try profile.run(&.{ "-nt", "--mode", "json", "--prompt", "say hi in one word" });
    defer json_run.deinit(alloc);
    try json_server.join(json_thr);

    try std.testing.expectEqual(@as(u8, 0), json_run.code);
    try std.testing.expect(std.mem.indexOf(u8, json_run.stdout, "\"input\":11") != null);
    try std.testing.expect(std.mem.indexOf(u8, json_run.stdout, "\"output\":7") != null);
    try std.testing.expect(std.mem.indexOf(u8, json_run.stdout, "\"totalTokens\":18") != null);
}

test "P10-NIM-9 the provider's errors surface without a hang" {
    const alloc = std.testing.allocator;
    // pi's own rules decide what happens to a provider error
    // (`pi-ai/dist/utils/retry.js`: `isRetryableAssistantError`): a 401 is
    // final, a 429 and a 500 are retryable, and the turn is asked again up to
    // pi's own budget of three retries (`settings.retry.maxRetries`).
    const cases = [_]struct {
        status: []const u8,
        headers: []const []const u8,
        body: []const u8,
        needle: []const u8,
        requests: usize,
    }{
        .{
            .status = "401 Unauthorized",
            .headers = &.{ "Content-Type: application/json", "Connection: close" },
            .body = "{\"error\":{\"code\":401,\"message\":\"API key not valid\"}}",
            .needle = "API key not valid",
            .requests = 1,
        },
        .{
            .status = "429 Too Many Requests",
            .headers = &.{ "Content-Type: application/json", "Connection: close", "Retry-After: 1" },
            .body = "{\"error\":{\"message\":\"rate limit exceeded\"}}",
            .needle = "rate limit exceeded",
            .requests = 4,
        },
        .{
            .status = "500 Internal Server Error",
            .headers = &.{ "Content-Type: application/json", "Connection: close" },
            .body = "{\"error\":{\"message\":\"the provider failed\"}}",
            .needle = "the provider failed",
            .requests = 4,
        },
    };
    for (cases) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var profile = try Profile.init(alloc, &tmp);
        defer profile.deinit();
        var extra = try fakeKeyEnv(alloc);
        defer extra.deinit();
        profile.extra_env = extra;
        try profile.writeAuth("{}");
        const settings = try fastRetrySettings(alloc, "nvidia", "nim-test-model");
        defer alloc.free(settings);
        try profile.writeSettings(settings);

        // One answer per request the run may make, so a retry is answered
        // instead of hanging.
        var answers: [8]http_mock.Response = undefined;
        for (&answers) |*answer| {
            answer.* = .{ .status = case.status, .headers = case.headers, .body = case.body };
        }
        var server = try stub(&answers);
        defer server.deinit();
        const url = try server.urlAlloc(alloc, "/v1");
        defer alloc.free(url);
        const models = try modelsJson(alloc, "nvidia", url, "nim-test-model", "$" ++ fake_env);
        defer alloc.free(models);
        try profile.writeModels(models);
        try profile.writeExtension("provider-nvidia-nim.ts", "// the owner's provider extension\n");

        const thr = try server.spawn();
        var run = try profile.run(&.{ "-nt", "-p", "say hi in one word" });
        defer run.deinit(alloc);
        try server.join(thr);

        // The run ends, and it ends with an error.
        try std.testing.expectEqual(@as(u8, 1), run.code);
        // The requests pi's retry rule makes: a 401 once, a retryable status
        // once plus pi's three retries.
        try std.testing.expectEqual(case.requests, server.requestCount());
        const output = try run.output(alloc);
        defer alloc.free(output);
        // The provider's own message, with the status in front of it.
        try std.testing.expect(std.mem.indexOf(u8, output, case.needle) != null);
        try std.testing.expect(std.mem.indexOf(u8, output, "401") != null or
            std.mem.indexOf(u8, output, "429") != null or
            std.mem.indexOf(u8, output, "500") != null);
        // The key is never printed.
        try std.testing.expect(std.mem.indexOf(u8, output, fake_key) == null);
    }
}

// ── P11: the ollama-cloud provider ──────────────────────────────────────

test "P11-OLLAMA-1 the ollama-cloud extension file is what makes the provider exist" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var profile = try Profile.init(alloc, &tmp);
    defer profile.deinit();
    var extra = try fakeKeyEnv(alloc);
    defer extra.deinit();
    profile.extra_env = extra;
    try profile.writeAuth("{}");
    const settings = try settingsJson(alloc, "ollama-cloud", "deepseek-v4-flash:0731");
    defer alloc.free(settings);
    try profile.writeSettings(settings);
    const models = try modelsJson(alloc, "ollama-cloud", "http://127.0.0.1:1/v1", "deepseek-v4-flash:0731", "$" ++ fake_env);
    defer alloc.free(models);
    try profile.writeModels(models);
    try profile.writeExtension("provider-ollama-cloud.ts", "// the owner's provider extension\n");

    var run = try profile.run(&.{"--list-models"});
    defer run.deinit(alloc);
    try std.testing.expectEqual(@as(u8, 0), run.code);
    try std.testing.expect(std.mem.indexOf(u8, run.stdout, "ollama-cloud") != null);
    try std.testing.expect(std.mem.indexOf(u8, run.stdout, "deepseek-v4-flash:0731") != null);
    try std.testing.expect(std.mem.indexOf(u8, run.stdout, fake_key) == null);
}

test "P11-OLLAMA-2 without the extension file the provider is named, not silently dropped" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var profile = try Profile.init(alloc, &tmp);
    defer profile.deinit();
    var extra = try fakeKeyEnv(alloc);
    defer extra.deinit();
    profile.extra_env = extra;
    try profile.writeAuth("{}");
    const settings = try settingsJson(alloc, "ollama-cloud", "deepseek-v4-flash:0731");
    defer alloc.free(settings);
    try profile.writeSettings(settings);
    const models = try modelsJson(alloc, "ollama-cloud", "http://127.0.0.1:1/v1", "deepseek-v4-flash:0731", "$" ++ fake_env);
    defer alloc.free(models);
    try profile.writeModels(models);

    var run = try profile.run(&.{"--list-models"});
    defer run.deinit(alloc);
    const output = try run.output(alloc);
    defer alloc.free(output);
    try std.testing.expect(std.mem.indexOf(u8, output, "ollama-cloud") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "cannot be used") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "deepseek-v4-flash:0731") == null);
}

test "P11-OLLAMA-3 --no-extensions switches the provider off again" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var profile = try Profile.init(alloc, &tmp);
    defer profile.deinit();
    var extra = try fakeKeyEnv(alloc);
    defer extra.deinit();
    profile.extra_env = extra;
    try profile.writeAuth("{}");
    const settings = try settingsJson(alloc, "ollama-cloud", "deepseek-v4-flash:0731");
    defer alloc.free(settings);
    try profile.writeSettings(settings);
    const models = try modelsJson(alloc, "ollama-cloud", "http://127.0.0.1:1/v1", "deepseek-v4-flash:0731", "$" ++ fake_env);
    defer alloc.free(models);
    try profile.writeModels(models);
    try profile.writeExtension("provider-ollama-cloud.ts", "// the owner's provider extension\n");

    var run = try profile.run(&.{ "--no-extensions", "--list-models" });
    defer run.deinit(alloc);
    const output = try run.output(alloc);
    defer alloc.free(output);
    try std.testing.expect(std.mem.indexOf(u8, output, "ollama-cloud") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "cannot be used") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "deepseek-v4-flash:0731") == null);
}

test "P11-OLLAMA-4 the declaration-only entry takes pz's own endpoint and dialect" {
    const alloc = std.testing.allocator;
    const declaration = "{\"providers\":{\"ollama-cloud\":{\"apiKey\":\"$" ++ fake_env ++ "\"}}}";
    const natives = try ext_providers.nativesFor(alloc, &.{"ollama-cloud"});
    defer alloc.free(natives);

    var cfg = try models_json.parseWithNatives(alloc, declaration, natives);
    defer cfg.deinit();
    const provider = cfg.get("ollama-cloud").?;
    try std.testing.expectEqualStrings("https://ollama.com/v1", provider.base_url.?);
    try std.testing.expectEqual(models_json.Api.openai_completions, provider.api.?);
    try std.testing.expectEqualStrings("$" ++ fake_env, provider.api_key.?);
    try std.testing.expectEqual(@as(usize, 0), provider.models.len);

    var bare = try models_json.parseWithNatives(alloc, declaration, &.{});
    defer bare.deinit();
    const bare_provider = bare.get("ollama-cloud").?;
    try std.testing.expect(bare_provider.base_url == null);
    try std.testing.expect(bare_provider.api == null);
}

test "P11-OLLAMA-5 the key reaches the provider as a bearer token" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var profile = try Profile.init(alloc, &tmp);
    defer profile.deinit();
    var extra = try fakeKeyEnv(alloc);
    defer extra.deinit();
    profile.extra_env = extra;
    try profile.writeAuth("{}");
    const settings = try settingsJson(alloc, "ollama-cloud", "deepseek-v4-flash:0731");
    defer alloc.free(settings);
    try profile.writeSettings(settings);

    var server = try stub(&.{sseResponse(multi_sse)});
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "/v1");
    defer alloc.free(url);
    const models = try modelsJson(alloc, "ollama-cloud", url, "deepseek-v4-flash:0731", "$" ++ fake_env);
    defer alloc.free(models);
    try profile.writeModels(models);
    try profile.writeExtension("provider-ollama-cloud.ts", "// the owner's provider extension\n");

    const thr = try server.spawn();
    var run = try profile.run(&.{ "-nt", "-p", "say hi in one word" });
    defer run.deinit(alloc);
    try server.join(thr);

    try std.testing.expectEqual(@as(u8, 0), run.code);
    try std.testing.expectEqual(@as(usize, 1), server.requestCount());
    const request = server.request(0);
    try std.testing.expect(std.mem.indexOf(u8, request, "POST /v1/chat/completions HTTP/1.1") != null);
    try std.testing.expectEqualStrings("Bearer " ++ fake_key, http_mock.header(request, "authorization").?);
    const output = try run.output(alloc);
    defer alloc.free(output);
    try std.testing.expect(std.mem.indexOf(u8, output, fake_key) == null);
}

test "P11-OLLAMA-6 the request carries pi-ai's standard openai body" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var profile = try Profile.init(alloc, &tmp);
    defer profile.deinit();
    var extra = try fakeKeyEnv(alloc);
    defer extra.deinit();
    profile.extra_env = extra;
    try profile.writeAuth("{}");
    const settings = try settingsJson(alloc, "ollama-cloud", "deepseek-v4-flash:0731");
    defer alloc.free(settings);
    try profile.writeSettings(settings);

    var server = try stub(&.{sseResponse(multi_sse)});
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "/v1");
    defer alloc.free(url);
    const models = try modelsJson(alloc, "ollama-cloud", url, "deepseek-v4-flash:0731", "$" ++ fake_env);
    defer alloc.free(models);
    try profile.writeModels(models);
    try profile.writeExtension("provider-ollama-cloud.ts", "// the owner's provider extension\n");

    const thr = try server.spawn();
    var run = try profile.run(&.{ "-nt", "-p", "say hi in one word" });
    defer run.deinit(alloc);
    try server.join(thr);
    try std.testing.expectEqual(@as(u8, 0), run.code);

    const request = server.request(0);
    var body = try bodyJson(alloc, request);
    defer body.deinit();
    const fields = body.value.object;
    try std.testing.expectEqualStrings("deepseek-v4-flash:0731", fields.get("model").?.string);
    try std.testing.expect(fields.get("stream").?.bool);
    // pi-ai `detectCompat` (openai-completions.js:1229): a provider that is
    // not one of the named ones is a standard one, so it takes `store`
    // (`:1271`, written at `:590`) ...
    try std.testing.expect(!fields.get("store").?.bool);
    // ... and the reply ceiling in `max_completion_tokens` (`:1276`, written
    // at `:598`).
    try std.testing.expectEqual(@as(i64, 4096), try numberOf(fields.get("max_completion_tokens").?));
    try std.testing.expect(fields.get("max_tokens") == null);
    // pi-ai `buildParams` (openai-completions.js:905): a standard provider
    // supports the `developer` role (`detectCompat` `:1272`), so the
    // instruction travels as one.
    try std.testing.expectEqualStrings("developer", try firstRole(body.value));
    // pi-ai `detectCompat` (openai-completions.js:1273): a standard provider
    // takes the reasoning effort the level asks for.
    try std.testing.expectEqualStrings("medium", fields.get("reasoning_effort").?.string);
    // pi-ai `utils/identity.js` `getAttributionHeaders` (`:65`): only
    // OpenRouter, NVIDIA and OpenCode have a rule, so this one has none.
    const origins = try http_mock.headerValues(alloc, request, "x-billing-invoke-origin");
    defer alloc.free(origins);
    try std.testing.expectEqual(@as(usize, 0), origins.len);
    // pi-ai `getIdentityHeaders` (`:98`): the client identity is in front, and
    // it is the *only* `User-Agent` on the wire. Pi sends one header (`:97-99`
    // builds the list, and its `fetch` adds no second one); the std client's
    // own `zig/<version> (std.http)` must not ride along beside Pi's.
    const user_agents = try http_mock.headerValues(alloc, request, "user-agent");
    defer alloc.free(user_agents);
    try std.testing.expectEqual(@as(usize, 1), user_agents.len);
    try std.testing.expect(std.mem.startsWith(u8, user_agents[0], "pi/1.4.0 ("));
}

test "P11-OLLAMA-7 the stream renders every delta and the usage" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var profile = try Profile.init(alloc, &tmp);
    defer profile.deinit();
    var extra = try fakeKeyEnv(alloc);
    defer extra.deinit();
    profile.extra_env = extra;
    try profile.writeAuth("{}");
    const settings = try settingsJson(alloc, "ollama-cloud", "deepseek-v4-flash:0731");
    defer alloc.free(settings);
    try profile.writeSettings(settings);

    var server = try stub(&.{sseResponse(multi_sse)});
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "/v1");
    defer alloc.free(url);
    const models = try modelsJson(alloc, "ollama-cloud", url, "deepseek-v4-flash:0731", "$" ++ fake_env);
    defer alloc.free(models);
    try profile.writeModels(models);
    try profile.writeExtension("provider-ollama-cloud.ts", "// the owner's provider extension\n");

    const thr = try server.spawn();
    var run = try profile.run(&.{ "-nt", "-p", "say hi in one word" });
    defer run.deinit(alloc);
    try server.join(thr);

    try std.testing.expectEqual(@as(u8, 0), run.code);
    try std.testing.expectEqualStrings("", run.stderr);
    try std.testing.expect(std.mem.indexOf(u8, run.stdout, "pong") != null);

    // The usage the last chunk carried is in the JSON event stream: pi's
    // `modes/json-event.js` carries it on the `message_update` record.
    var json_server = try stub(&.{sseResponse(multi_sse)});
    defer json_server.deinit();
    const json_url = try json_server.urlAlloc(alloc, "/v1");
    defer alloc.free(json_url);
    const json_models = try modelsJson(alloc, "ollama-cloud", json_url, "deepseek-v4-flash:0731", "$" ++ fake_env);
    defer alloc.free(json_models);
    try profile.writeModels(json_models);
    const json_thr = try json_server.spawn();
    var json_run = try profile.run(&.{ "-nt", "--mode", "json", "--prompt", "say hi in one word" });
    defer json_run.deinit(alloc);
    try json_server.join(json_thr);

    try std.testing.expectEqual(@as(u8, 0), json_run.code);
    try std.testing.expect(std.mem.indexOf(u8, json_run.stdout, "\"input\":11") != null);
    try std.testing.expect(std.mem.indexOf(u8, json_run.stdout, "\"output\":7") != null);
    try std.testing.expect(std.mem.indexOf(u8, json_run.stdout, "\"totalTokens\":18") != null);
}

test "P11-OLLAMA-8 the provider's errors surface without a hang" {
    const alloc = std.testing.allocator;
    // pi's own rules decide what happens to a provider error
    // (`pi-ai/dist/utils/retry.js`: `isRetryableAssistantError`): a 401 is
    // final, a 429 and a 500 are retryable, and the turn is asked again up to
    // pi's own budget of three retries (`settings.retry.maxRetries`).
    const cases = [_]struct {
        status: []const u8,
        headers: []const []const u8,
        body: []const u8,
        needle: []const u8,
        requests: usize,
    }{
        .{
            .status = "401 Unauthorized",
            .headers = &.{ "Content-Type: application/json", "Connection: close" },
            .body = "{\"error\":{\"code\":401,\"message\":\"API key not valid\"}}",
            .needle = "API key not valid",
            .requests = 1,
        },
        .{
            .status = "429 Too Many Requests",
            .headers = &.{ "Content-Type: application/json", "Connection: close", "Retry-After: 1" },
            .body = "{\"error\":{\"message\":\"rate limit exceeded\"}}",
            .needle = "rate limit exceeded",
            .requests = 4,
        },
        .{
            .status = "500 Internal Server Error",
            .headers = &.{ "Content-Type: application/json", "Connection: close" },
            .body = "{\"error\":{\"message\":\"the provider failed\"}}",
            .needle = "the provider failed",
            .requests = 4,
        },
    };
    for (cases) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var profile = try Profile.init(alloc, &tmp);
        defer profile.deinit();
        var extra = try fakeKeyEnv(alloc);
        defer extra.deinit();
        profile.extra_env = extra;
        try profile.writeAuth("{}");
        const settings = try fastRetrySettings(alloc, "ollama-cloud", "deepseek-v4-flash:0731");
        defer alloc.free(settings);
        try profile.writeSettings(settings);

        // One answer per request the run may make, so a retry is answered
        // instead of hanging.
        var answers: [8]http_mock.Response = undefined;
        for (&answers) |*answer| {
            answer.* = .{ .status = case.status, .headers = case.headers, .body = case.body };
        }
        var server = try stub(&answers);
        defer server.deinit();
        const url = try server.urlAlloc(alloc, "/v1");
        defer alloc.free(url);
        const models = try modelsJson(alloc, "ollama-cloud", url, "deepseek-v4-flash:0731", "$" ++ fake_env);
        defer alloc.free(models);
        try profile.writeModels(models);
        try profile.writeExtension("provider-ollama-cloud.ts", "// the owner's provider extension\n");

        const thr = try server.spawn();
        var run = try profile.run(&.{ "-nt", "-p", "say hi in one word" });
        defer run.deinit(alloc);
        try server.join(thr);

        try std.testing.expectEqual(@as(u8, 1), run.code);
        // The requests pi's retry rule makes: a 401 once, a retryable status
        // once plus pi's three retries.
        try std.testing.expectEqual(case.requests, server.requestCount());
        const output = try run.output(alloc);
        defer alloc.free(output);
        try std.testing.expect(std.mem.indexOf(u8, output, case.needle) != null);
        try std.testing.expect(std.mem.indexOf(u8, output, fake_key) == null);
    }
}
