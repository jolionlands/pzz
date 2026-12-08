//! P04: the owner's `laguna-sampling.ts` extension, native.
//!
//! The captured inventory (the Pi profile inventory, row P04) records the
//! extension's registration — the event `before_provider_request`, no tool and
//! no command — and the acceptance "A mock endpoint observes the same
//! applicable sampling fields and model selection rules."
//!
//! The rule is the captured extension's own transform
//! (`src/core/ext/ports/laguna_reference.json`, the oracle of the installed
//! extension, and the native port that replays it,
//! `src/core/ext/ports/laguna.zig`). The extension host is never started by an
//! app run, so that port never reached a request; the rule now runs over pz's
//! own request path (`src/core/providers/laguna_sampling.zig`,
//! `src/core/providers/pi_wire.zig`).
//!
//! Every test here runs the real binary against a local stub: the profile
//! names the Laguna provider and model, and the profile's `extensions` folder
//! holds — or does not hold — the extension file that decides whether the rule
//! applies at all. No provider API is contacted and the credential is fake.
const std = @import("std");
const iog = @import("iog");
const http_mock = @import("http_mock.zig");
const e2e = @import("../app/pi_provider_e2e_test.zig");

const Profile = e2e.Profile;

/// The stub's answer: one content delta and the end of the reply.
const chat_sse = e2e.chat_sse;

/// One stub answer, served once, that the run must reach.
fn stub(alloc: std.mem.Allocator) !http_mock.Server {
    const resps = [_]http_mock.Response{.{
        .status = "200 OK",
        .headers = &.{
            "Content-Type: text/event-stream",
            "Connection: close",
        },
        .body = chat_sse,
    }};
    return http_mock.Server.initSeqOwned(alloc, &resps);
}

/// The models.json of a profile whose Laguna provider answers at the stub.
fn lagunaModels(alloc: std.mem.Allocator, base_url: []const u8, model: []const u8) ![]u8 {
    return std.fmt.allocPrint(alloc,
        "{{\"providers\":{{\"laguna-lan\":{{\"baseUrl\":\"{s}\",\"api\":\"openai-completions\",\"apiKey\":\"sk-fake\",\"models\":[{{\"id\":\"{s}\",\"contextWindow\":128000,\"maxTokens\":16384}}]}}}}}}",
        .{ base_url, model },
    );
}

/// The body of the captured request.
fn bodyOf(request: []const u8) []const u8 {
    const split = std.mem.indexOf(u8, request, "\r\n\r\n") orelse return "";
    return request[split + 4 ..];
}

/// The body of the captured request, parsed.
fn bodyJson(alloc: std.mem.Allocator, request: []const u8) !std.json.Parsed(std.json.Value) {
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

/// An integer the body carries, read the way the body writes it.
fn integerOf(value: std.json.Value) !i64 {
    return switch (value) {
        .integer => |i| i,
        .float => |f| @intFromFloat(f),
        .number_string => |s| std.fmt.parseInt(i64, s, 10),
        else => error.NotANumber,
    };
}

test "P04 the Laguna rule reaches the request for the Laguna model" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var profile = try Profile.init(alloc, &tmp);
    defer profile.deinit();
    try profile.writeSettings("{\"defaultProvider\":\"laguna-lan\",\"defaultModel\":\"laguna-s-2.1-int4\"}");

    var server = try stub(alloc);
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "/v1");
    defer alloc.free(url);
    const models = try lagunaModels(alloc, url, "laguna-s-2.1-int4");
    defer alloc.free(models);
    try profile.writeModels(models);
    // The profile loads the extension: the file's name is what decides.
    try profile.writeExtension("laguna-sampling.ts", "// the owner's extension\n");

    const thr = try server.spawn();
    var run = try profile.run(&.{ "-nt", "-p", "say hi in one word" });
    defer run.deinit(alloc);
    try server.join(thr);
    try std.testing.expectEqual(@as(u8, 0), run.code);

    const request = server.request(0);
    try std.testing.expect(std.mem.indexOf(u8, request, "POST /v1/chat/completions HTTP/1.1") != null);
    var body = try bodyJson(alloc, request);
    defer body.deinit();
    const fields = body.value.object;
    // The captured rule's own values.
    try std.testing.expectEqual(@as(f64, 0.7), try numberOf(fields.get("temperature").?));
    try std.testing.expectEqual(@as(f64, 0.95), try numberOf(fields.get("top_p").?));
    try std.testing.expectEqual(@as(i64, 20), try integerOf(fields.get("top_k").?));
    try std.testing.expect(!fields.get("parallel_tool_calls").?.bool);
    const kwargs = fields.get("chat_template_kwargs").?.object;
    try std.testing.expect(kwargs.get("enable_thinking").?.bool);
    try std.testing.expect(kwargs.get("preserve_thinking").?.bool);
    // The reply ceiling the rule writes. pi-ai's openai-completions writer
    // names the field through the model's compat (`maxTokensField`); for a
    // provider pz does not recognise that field is `max_completion_tokens`
    // (`pi_wire.zig` `detectCompat`). The captured rule caps the field the
    // request already carries (`laguna_reference.json` `extra-*` cases), so the
    // ceiling arrives in `max_completion_tokens`.
    try std.testing.expectEqual(@as(i64, 8192), try integerOf(fields.get("max_completion_tokens").?));
}

test "P04 the rule reaches only the Laguna model" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var profile = try Profile.init(alloc, &tmp);
    defer profile.deinit();
    try profile.writeSettings("{\"defaultProvider\":\"laguna-lan\",\"defaultModel\":\"other-model\"}");

    var server = try stub(alloc);
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "/v1");
    defer alloc.free(url);
    const models = try lagunaModels(alloc, url, "other-model");
    defer alloc.free(models);
    try profile.writeModels(models);
    try profile.writeExtension("laguna-sampling.ts", "// the owner's extension\n");

    // Name a trace file too: a model the rule does not match writes nothing.
    var extra = try iog.environMap(alloc);
    defer extra.deinit();
    try extra.put("PI_LAGUNA_TRACE_FILE", "laguna-trace.jsonl");
    profile.extra_env = extra;

    const thr = try server.spawn();
    var run = try profile.run(&.{ "-nt", "-p", "say hi in one word" });
    defer run.deinit(alloc);
    try server.join(thr);
    try std.testing.expectEqual(@as(u8, 0), run.code);

    const request = server.request(0);
    var body = try bodyJson(alloc, request);
    defer body.deinit();
    const fields = body.value.object;
    // Another model of the same provider is another model: the rule is for
    // the Laguna model alone.
    try std.testing.expect(fields.get("top_k") == null);
    try std.testing.expect(fields.get("parallel_tool_calls") == null);
    try std.testing.expect(fields.get("chat_template_kwargs") == null);
    try std.testing.expect(fields.get("temperature") == null);
    // The trace names a file, and no line is written for another model.
    try std.testing.expectError(error.FileNotFound, iog.access(tmp.dir, "cwd/laguna-trace.jsonl"));
}

test "P04 another model keeps its samplingParams while the extension is loaded" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var profile = try Profile.init(alloc, &tmp);
    defer profile.deinit();
    try profile.writeSettings("{\"defaultProvider\":\"laguna-lan\",\"defaultModel\":\"other-model\"}");

    var server = try stub(alloc);
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "/v1");
    defer alloc.free(url);
    // The model's own sampling (BASE-04), on a model the Laguna rule does not
    // name: the two rules must not interfere.
    const models = try std.fmt.allocPrint(alloc,
        "{{\"providers\":{{\"laguna-lan\":{{\"baseUrl\":\"{s}\",\"api\":\"openai-completions\",\"apiKey\":\"sk-fake\",\"models\":[{{\"id\":\"other-model\",\"contextWindow\":128000,\"maxTokens\":16384,\"samplingParams\":{{\"temperature\":0.3,\"top_p\":0.9,\"top_k\":7,\"seed\":7}}}}]}}}}}}",
        .{url},
    );
    defer alloc.free(models);
    try profile.writeModels(models);
    try profile.writeExtension("laguna-sampling.ts", "// the owner's extension\n");

    const thr = try server.spawn();
    var run = try profile.run(&.{ "-nt", "-p", "say hi in one word" });
    defer run.deinit(alloc);
    try server.join(thr);
    try std.testing.expectEqual(@as(u8, 0), run.code);

    const request = server.request(0);
    var body = try bodyJson(alloc, request);
    defer body.deinit();
    const fields = body.value.object;
    try std.testing.expectEqual(@as(f64, 0.3), try numberOf(fields.get("temperature").?));
    try std.testing.expectEqual(@as(f64, 0.9), try numberOf(fields.get("top_p").?));
    try std.testing.expectEqual(@as(i64, 7), try integerOf(fields.get("top_k").?));
    try std.testing.expectEqual(@as(i64, 7), try integerOf(fields.get("seed").?));
    // None of the Laguna rule's own fields appear, and the reply ceiling is
    // the model's.
    try std.testing.expect(fields.get("parallel_tool_calls") == null);
    try std.testing.expect(fields.get("chat_template_kwargs") == null);
    try std.testing.expectEqual(@as(i64, 16384), try integerOf(fields.get("max_completion_tokens").?));
}

test "P04 nothing changes without the extension" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var profile = try Profile.init(alloc, &tmp);
    defer profile.deinit();
    try profile.writeSettings("{\"defaultProvider\":\"laguna-lan\",\"defaultModel\":\"laguna-s-2.1-int4\"}");

    var server = try stub(alloc);
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "/v1");
    defer alloc.free(url);
    const models = try lagunaModels(alloc, url, "laguna-s-2.1-int4");
    defer alloc.free(models);
    try profile.writeModels(models);
    // No extension file: the profile does not load the rule.

    const thr = try server.spawn();
    var run = try profile.run(&.{ "-nt", "-p", "say hi in one word" });
    defer run.deinit(alloc);
    try server.join(thr);
    try std.testing.expectEqual(@as(u8, 0), run.code);

    const request = server.request(0);
    var body = try bodyJson(alloc, request);
    defer body.deinit();
    const fields = body.value.object;
    try std.testing.expect(fields.get("temperature") == null);
    try std.testing.expect(fields.get("top_p") == null);
    try std.testing.expect(fields.get("top_k") == null);
    try std.testing.expect(fields.get("parallel_tool_calls") == null);
    try std.testing.expect(fields.get("chat_template_kwargs") == null);
    // The model's own reply ceiling stands. The writer names the field
    // `max_completion_tokens` for this provider (see the first test), and a
    // run without the extension leaves it alone.
    try std.testing.expectEqual(@as(i64, 16384), try integerOf(fields.get("max_completion_tokens").?));
}

test "P04 the environment overrides the temperature within its bounds" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var profile = try Profile.init(alloc, &tmp);
    defer profile.deinit();
    try profile.writeSettings("{\"defaultProvider\":\"laguna-lan\",\"defaultModel\":\"laguna-s-2.1-int4\"}");

    var server = try stub(alloc);
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "/v1");
    defer alloc.free(url);
    const models = try lagunaModels(alloc, url, "laguna-s-2.1-int4");
    defer alloc.free(models);
    try profile.writeModels(models);
    try profile.writeExtension("laguna-sampling.ts", "// the owner's extension\n");

    var extra = try iog.environMap(alloc);
    defer extra.deinit();
    try extra.put("PI_LAGUNA_TEMPERATURE", "1.25");
    profile.extra_env = extra;

    const thr = try server.spawn();
    var run = try profile.run(&.{ "-nt", "-p", "say hi in one word" });
    defer run.deinit(alloc);
    try server.join(thr);
    try std.testing.expectEqual(@as(u8, 0), run.code);

    const request = server.request(0);
    var body = try bodyJson(alloc, request);
    defer body.deinit();
    const fields = body.value.object;
    // The temperature the environment names, and the rest of the rule.
    try std.testing.expectEqual(@as(f64, 1.25), try numberOf(fields.get("temperature").?));
    try std.testing.expectEqual(@as(f64, 0.95), try numberOf(fields.get("top_p").?));
    try std.testing.expectEqual(@as(i64, 20), try integerOf(fields.get("top_k").?));
}

test "P04 a temperature outside its bounds fails the request" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var profile = try Profile.init(alloc, &tmp);
    defer profile.deinit();
    try profile.writeSettings("{\"defaultProvider\":\"laguna-lan\",\"defaultModel\":\"laguna-s-2.1-int4\"}");

    var server = try stub(alloc);
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "/v1");
    defer alloc.free(url);
    const models = try lagunaModels(alloc, url, "laguna-s-2.1-int4");
    defer alloc.free(models);
    try profile.writeModels(models);
    try profile.writeExtension("laguna-sampling.ts", "// the owner's extension\n");

    var extra = try iog.environMap(alloc);
    defer extra.deinit();
    try extra.put("PI_LAGUNA_TEMPERATURE", "2.5");
    profile.extra_env = extra;

    const thr = try server.spawn();
    var run = try profile.run(&.{ "-nt", "-p", "say hi in one word" });
    defer run.deinit(alloc);
    try server.join(thr);
    // The rule refuses the request with the captured extension's own wording
    // (`laguna_reference.json` `temperature-*` cases): a temperature that is
    // not a number between 0 and 2 throws.
    try std.testing.expect(run.code != 0);
    const output = try run.output(alloc);
    defer alloc.free(output);
    try std.testing.expect(std.mem.indexOf(u8, output, "PI_LAGUNA_TEMPERATURE must be a number between 0 and 2") != null);
    try std.testing.expectEqual(@as(usize, 0), server.requestCount());
}

test "P04 the rule writes the trace line the extension records" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var profile = try Profile.init(alloc, &tmp);
    defer profile.deinit();
    try profile.writeSettings("{\"defaultProvider\":\"laguna-lan\",\"defaultModel\":\"laguna-s-2.1-int4\"}");

    var server = try stub(alloc);
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "/v1");
    defer alloc.free(url);
    const models = try lagunaModels(alloc, url, "laguna-s-2.1-int4");
    defer alloc.free(models);
    try profile.writeModels(models);
    try profile.writeExtension("laguna-sampling.ts", "// the owner's extension\n");

    var extra = try iog.environMap(alloc);
    defer extra.deinit();
    // The oracle's own trace case names a path relative to the working
    // directory; Pi's appendFileSync resolves it there, and so must pz.
    try extra.put("PI_LAGUNA_TRACE_FILE", "laguna-trace.jsonl");
    profile.extra_env = extra;

    const thr = try server.spawn();
    var run = try profile.run(&.{ "-nt", "-p", "say hi in one word" });
    defer run.deinit(alloc);
    try server.join(thr);
    try std.testing.expectEqual(@as(u8, 0), run.code);

    const line = try tmp.dir.readFileAlloc(iog.get(), "cwd/laguna-trace.jsonl", alloc, .limited(64 * 1024));
    defer alloc.free(line);
    try std.testing.expect(std.mem.endsWith(u8, line, "\n"));
    var trace = try std.json.parseFromSlice(std.json.Value, alloc, line, .{ .allocate = .alloc_always, .parse_numbers = false });
    defer trace.deinit();
    const fields = trace.value.object;
    // The fields the oracle records, in its own order (`extra-*` cases).
    try std.testing.expectEqualStrings("laguna-s-2.1-int4", fields.get("model").?.string);
    try std.testing.expectEqual(@as(f64, 0.7), try numberOf(fields.get("temperature").?));
    try std.testing.expectEqual(@as(f64, 0.95), try numberOf(fields.get("top_p").?));
    try std.testing.expectEqual(@as(i64, 20), try integerOf(fields.get("top_k").?));
    try std.testing.expectEqual(@as(i64, 8192), try integerOf(fields.get("max_completion_tokens").?));
    try std.testing.expect(!fields.get("parallel_tool_calls").?.bool);
    const kwargs = fields.get("chat_template_kwargs").?.object;
    try std.testing.expect(kwargs.get("enable_thinking").?.bool);
    try std.testing.expect(kwargs.get("preserve_thinking").?.bool);
    try std.testing.expectEqual(@as(i64, 0), try integerOf(fields.get("toolCount").?));
}

test "P04 the rule wins over the Laguna model's own samplingParams" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var profile = try Profile.init(alloc, &tmp);
    defer profile.deinit();
    try profile.writeSettings("{\"defaultProvider\":\"laguna-lan\",\"defaultModel\":\"laguna-s-2.1-int4\"}");

    var server = try stub(alloc);
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "/v1");
    defer alloc.free(url);
    const models = try std.fmt.allocPrint(alloc,
        "{{\"providers\":{{\"laguna-lan\":{{\"baseUrl\":\"{s}\",\"api\":\"openai-completions\",\"apiKey\":\"sk-fake\",\"models\":[{{\"id\":\"laguna-s-2.1-int4\",\"contextWindow\":128000,\"maxTokens\":16384,\"samplingParams\":{{\"temperature\":0.3,\"top_p\":0.9,\"top_k\":7,\"seed\":7}}}}]}}}}}}",
        .{url},
    );
    defer alloc.free(models);
    try profile.writeModels(models);
    try profile.writeExtension("laguna-sampling.ts", "// the owner's extension\n");

    const thr = try server.spawn();
    var run = try profile.run(&.{ "-nt", "-p", "say hi in one word" });
    defer run.deinit(alloc);
    try server.join(thr);
    try std.testing.expectEqual(@as(u8, 0), run.code);

    const request = server.request(0);
    var body = try bodyJson(alloc, request);
    defer body.deinit();
    const fields = body.value.object;
    // A `before_provider_request` handler sees the built request and returns a
    // replacement, so the extension's values win over `samplingParams`; the
    // settings the rule does not name stay.
    try std.testing.expectEqual(@as(f64, 0.7), try numberOf(fields.get("temperature").?));
    try std.testing.expectEqual(@as(f64, 0.95), try numberOf(fields.get("top_p").?));
    try std.testing.expectEqual(@as(i64, 20), try integerOf(fields.get("top_k").?));
    try std.testing.expectEqual(@as(i64, 7), try integerOf(fields.get("seed").?));
}

test "P04 --no-extensions turns the rule off even with the file in the profile" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var profile = try Profile.init(alloc, &tmp);
    defer profile.deinit();
    try profile.writeSettings("{\"defaultProvider\":\"laguna-lan\",\"defaultModel\":\"laguna-s-2.1-int4\"}");

    var server = try stub(alloc);
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "/v1");
    defer alloc.free(url);
    const models = try lagunaModels(alloc, url, "laguna-s-2.1-int4");
    defer alloc.free(models);
    try profile.writeModels(models);
    try profile.writeExtension("laguna-sampling.ts", "// the owner's extension\n");

    var extra = try iog.environMap(alloc);
    defer extra.deinit();
    try extra.put("PI_LAGUNA_TRACE_FILE", "laguna-trace.jsonl");
    profile.extra_env = extra;

    const thr = try server.spawn();
    var run = try profile.run(&.{ "--no-extensions", "-nt", "-p", "say hi in one word" });
    defer run.deinit(alloc);
    try server.join(thr);
    try std.testing.expectEqual(@as(u8, 0), run.code);

    const request = server.request(0);
    var body = try bodyJson(alloc, request);
    defer body.deinit();
    const fields = body.value.object;
    // Pi's switch loads no extension, so the rule never runs: the model's own
    // reply ceiling stands and no sampling field appears.
    try std.testing.expectEqual(@as(i64, 16384), try integerOf(fields.get("max_completion_tokens").?));
    try std.testing.expect(fields.get("temperature") == null);
    try std.testing.expect(fields.get("top_p") == null);
    try std.testing.expect(fields.get("top_k") == null);
    try std.testing.expect(fields.get("chat_template_kwargs") == null);
    try std.testing.expectError(error.FileNotFound, iog.access(tmp.dir, "cwd/laguna-trace.jsonl"));
}

test "P04 a trace file that cannot be written fails the request" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var profile = try Profile.init(alloc, &tmp);
    defer profile.deinit();
    try profile.writeSettings("{\"defaultProvider\":\"laguna-lan\",\"defaultModel\":\"laguna-s-2.1-int4\"}");

    var server = try stub(alloc);
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "/v1");
    defer alloc.free(url);
    const models = try lagunaModels(alloc, url, "laguna-s-2.1-int4");
    defer alloc.free(models);
    try profile.writeModels(models);
    try profile.writeExtension("laguna-sampling.ts", "// the owner's extension\n");

    var extra = try iog.environMap(alloc);
    defer extra.deinit();
    // The parent of the trace file is not there: the oracle's `trace-failed`
    // case records that the extension's own append throws.
    try extra.put("PI_LAGUNA_TRACE_FILE", "missing-parent/trace.jsonl");
    profile.extra_env = extra;

    const thr = try server.spawn();
    var run = try profile.run(&.{ "-nt", "-p", "say hi in one word" });
    defer run.deinit(alloc);
    try server.join(thr);
    try std.testing.expect(run.code != 0);
    const output = try run.output(alloc);
    defer alloc.free(output);
    try std.testing.expect(std.mem.indexOf(u8, output, "the laguna-sampling.ts rule could not write its trace file") != null);
    try std.testing.expectEqual(@as(usize, 0), server.requestCount());
}
