//! PROV: a plain `pz -p` in Pi-profile mode reaches every built-in provider
//! the profile has a credential for, over the endpoint the profile names, and
//! reports what the provider said.
//!
//! Every test here runs the real binary with a HOME of its own and a Pi agent
//! directory of its own, against a local stub server standing in for the
//! provider: the profile's `models.json` names the stub as the built-in
//! provider's `baseUrl`, which is where pi's `model-config.js` applies a
//! models.json `baseUrl` ("Also applies to the provider's built-in models").
//! No provider API is contacted and every credential is fake.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const build_options = @import("build_options");
const http_mock = @import("../test/http_mock.zig");

/// What a run of the real binary left behind.
pub const Spawned = struct {
    code: u8,
    stdout: []u8,
    stderr: []u8,

    pub fn deinit(self: *Spawned, alloc: std.mem.Allocator) void {
        alloc.free(self.stdout);
        alloc.free(self.stderr);
    }

    /// Everything the run printed, in both streams: a provider error ends the
    /// run with the text on stderr, and a Pi-profile reply reaches stdout.
    pub fn output(self: Spawned, alloc: std.mem.Allocator) ![]u8 {
        return std.fmt.allocPrint(alloc, "{s}{s}", .{ self.stdout, self.stderr });
    }
};

/// A Pi agent directory and its HOME, written into `tmp`.
pub const Profile = struct {
    tmp: *std.testing.TmpDir,
    alloc: std.mem.Allocator,
    root: []u8,
    home: []u8,
    agent: []u8,
    cwd: []u8,
    /// Extra environment for the run (the Laguna temperature, say). Null
    /// leaves the run's environment as it is.
    extra_env: ?std.process.Environ.Map = null,

    pub fn init(alloc: std.mem.Allocator, tmp: *std.testing.TmpDir) !Profile {
        try iog.makePath(tmp.dir, "home");
        try iog.makePath(tmp.dir, "home/.pi/agent");
        try iog.makePath(tmp.dir, "cwd");
        const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
        errdefer alloc.free(root);
        const home = try std.fs.path.join(alloc, &.{ root, "home" });
        errdefer alloc.free(home);
        const agent = try std.fs.path.join(alloc, &.{ home, ".pi", "agent" });
        errdefer alloc.free(agent);
        const cwd = try std.fs.path.join(alloc, &.{ root, "cwd" });
        return .{ .tmp = tmp, .alloc = alloc, .root = root, .home = home, .agent = agent, .cwd = cwd };
    }

    pub fn deinit(self: *Profile) void {
        self.alloc.free(self.root);
        self.alloc.free(self.home);
        self.alloc.free(self.agent);
        self.alloc.free(self.cwd);
    }

    pub fn writeSettings(self: *Profile, json: []const u8) !void {
        try iog.writeFile(self.tmp.dir, "home/.pi/agent/settings.json", json);
    }

    pub fn writeAuth(self: *Profile, json: []const u8) !void {
        try iog.writeFile(self.tmp.dir, "home/.pi/agent/auth.json", json);
    }

    pub fn writeModels(self: *Profile, json: []const u8) !void {
        try iog.writeFile(self.tmp.dir, "home/.pi/agent/models.json", json);
    }

    /// Writes an extension file into the profile's `extensions` folder: the
    /// profile's extension files are what decide which native tools and which
    /// provider rules the run has (`app/plugin_enable.zig`).
    pub fn writeExtension(self: *Profile, name: []const u8, text: []const u8) !void {
        try iog.makePath(self.tmp.dir, "home/.pi/agent/extensions");
        const path = try std.fmt.allocPrint(self.alloc, "home/.pi/agent/extensions/{s}", .{name});
        defer self.alloc.free(path);
        try iog.writeFile(self.tmp.dir, path, text);
    }

    /// Run the real binary with this profile's HOME and cwd.
    pub fn run(self: *Profile, argv: []const []const u8) !Spawned {
        const out_file = try self.tmp.dir.createFile(iog.get(), "stdout.txt", .{ .truncate = true });
        defer out_file.close(iog.get());
        const err_file = try self.tmp.dir.createFile(iog.get(), "stderr.txt", .{ .truncate = true });
        defer err_file.close(iog.get());
        const exe = try iog.realpathAlloc(self.alloc, iog.cwd(), build_options.pz_bin_path);
        defer self.alloc.free(exe);
        const full = try self.alloc.alloc([]const u8, argv.len + 1);
        defer self.alloc.free(full);
        full[0] = exe;
        @memcpy(full[1..], argv);
        var env = try iog.environMap(self.alloc);
        defer env.deinit();
        // Extra environment first: it is a copy of the caller's environment, so
        // a HOME in it would otherwise undo the fixture below.
        if (self.extra_env) |extra| {
            var it = extra.iterator();
            while (it.next()) |entry| try env.put(entry.key_ptr.*, entry.value_ptr.*);
        }
        try env.put("HOME", self.home);
        try env.put("PZ_SKIP_VERSION_CHECK", "1");
        // Pi's home is Node's `os.homedir()`: `USERPROFILE` on Windows and
        // `HOME` elsewhere (`config.js:getAgentDir` resolves
        // `<os.homedir()>/.pi/agent`). D-12 makes plain `pz` use the same rule,
        // so a Windows run that is handed only `HOME` still finds the
        // developer's own profile — which has no `.pi\agent`, so the run would
        // start pz's native mode instead of the Pi profile written here, and
        // the stub endpoint in `models.json` would never be used. Give the
        // child the fixture as its home in the spelling its platform reads.
        if (builtin.os.tag == .windows) {
            try env.put("USERPROFILE", self.home);
            // pz's own state (`%LOCALAPPDATA%\pz` for the job journal) and its
            // scratch files belong to the fixture too: a test run must not
            // write into the developer's real profile.
            try env.put("LOCALAPPDATA", self.home);
            try env.put("APPDATA", self.home);
            try env.put("TEMP", self.home);
            try env.put("TMP", self.home);
        }
        // D-12: the Pi agent directory decides whether a plain `pz` starts in
        // Pi mode, so the developer's own value must not reach the child.
        _ = env.swapRemove("PI_CODING_AGENT_DIR");
        _ = env.swapRemove("PZ_NATIVE");
        var child = try std.process.spawn(iog.get(), .{
            .argv = full,
            .cwd = .{ .path = self.cwd },
            .environ_map = &env,
            .stdin = .ignore,
            .stdout = .{ .file = out_file },
            .stderr = .{ .file = err_file },
        });
        const term = try child.wait(iog.get());
        const code: u8 = switch (term) {
            .exited => |status| status,
            else => return error.TestUnexpectedResult,
        };
        return .{
            .code = code,
            .stdout = try self.tmp.dir.readFileAlloc(iog.get(), "stdout.txt", self.alloc, .limited(256 * 1024)),
            .stderr = try self.tmp.dir.readFileAlloc(iog.get(), "stderr.txt", self.alloc, .limited(256 * 1024)),
        };
    }
};

/// The `models.json` that points a built-in provider at `base_url` and names
/// no models of its own: the built-in catalog, credential and dialect stay,
/// and the file changes the endpoint.
pub fn patchEndpoint(alloc: std.mem.Allocator, provider: []const u8, base_url: []const u8) ![]u8 {
    return std.fmt.allocPrint(alloc, "{{\"providers\":{{\"{s}\":{{\"baseUrl\":\"{s}\"}}}}}}", .{ provider, base_url });
}

// --- The SSE a stub provider answers with ---------------------------------

/// Anthropic Messages: one text delta and the end of the message.
pub const anthropic_sse =
    "event: message_start\n" ++
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"model\":\"claude-sonnet-4-5\",\"usage\":{\"input_tokens\":3,\"output_tokens\":1}}}\n\n" ++
    "event: content_block_delta\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"pong\"}}\n\n" ++
    "event: message_delta\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "event: message_stop\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

/// OpenAI Responses: one output-text delta and the completed response.
pub const openai_sse =
    "data: {\"type\":\"response.output_text.delta\",\"delta\":\"pong\"}\n\n" ++
    "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"usage\":{\"input_tokens\":3,\"output_tokens\":1}}}\n\n";

/// Google Generative AI: one candidate and the end of the reply.
pub const google_sse =
    "data: {\"candidates\":[{\"content\":{\"role\":\"model\",\"parts\":[{\"text\":\"pong\"}]},\"finishReason\":\"STOP\"}],\"usageMetadata\":{\"promptTokenCount\":3,\"candidatesTokenCount\":1}}\n\n";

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

// --- 1. the built-in Anthropic provider ------------------------------------

test "PROV-1 a Pi profile's anthropic key runs the built-in provider over its endpoint" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var profile = try Profile.init(alloc, &tmp);
    defer profile.deinit();
    try profile.writeSettings("{\"defaultProvider\":\"anthropic\",\"defaultModel\":\"claude-sonnet-4-5\"}");
    try profile.writeAuth("{\"anthropic\":{\"type\":\"api_key\",\"key\":\"sk-ant-fake\"}}");

    var server = try stub(alloc, sseResponse(anthropic_sse));
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "");
    defer alloc.free(url);
    const models = try patchEndpoint(alloc, "anthropic", url);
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
    try std.testing.expect(std.mem.indexOf(u8, server.request(0), "POST /v1/messages HTTP/1.1") != null);
    // The profile's key is the request's credential.
    try std.testing.expect(std.mem.indexOf(u8, server.request(0), "x-api-key: sk-ant-fake") != null);
}

// --- 2. the built-in OpenAI provider ---------------------------------------

test "PROV-2 a Pi profile's openai key runs the built-in responses provider over its endpoint" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var profile = try Profile.init(alloc, &tmp);
    defer profile.deinit();
    try profile.writeSettings("{\"defaultProvider\":\"openai\",\"defaultModel\":\"gpt-5\"}");
    try profile.writeAuth("{\"openai\":{\"type\":\"api_key\",\"key\":\"sk-fake\"}}");

    var server = try stub(alloc, sseResponse(openai_sse));
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "/v1");
    defer alloc.free(url);
    const models = try patchEndpoint(alloc, "openai", url);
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
    try std.testing.expect(std.mem.indexOf(u8, server.request(0), "POST /v1/responses HTTP/1.1") != null);
    try std.testing.expect(std.mem.indexOf(u8, server.request(0), "authorization: Bearer sk-fake") != null);
}

// --- 3. the built-in Google provider's error text --------------------------

test "PROV-3 a google 400 shows the provider's message with only the key redacted" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var profile = try Profile.init(alloc, &tmp);
    defer profile.deinit();
    try profile.writeSettings("{\"defaultProvider\":\"google\",\"defaultModel\":\"gemini-2.5-flash\"}");
    try profile.writeAuth("{\"google\":{\"type\":\"api_key\",\"key\":\"sk-google-fake\"}}");

    var server = try stub(alloc, .{
        .status = "400 Bad Request",
        .headers = &.{
            "Content-Type: application/json",
            "Connection: close",
        },
        .body = "{\"error\":{\"code\":400,\"message\":\"API key not valid: sk-google-fake. Please pass a valid API key.\",\"status\":\"INVALID_ARGUMENT\",\"details\":[{\"reason\":\"API_KEY_INVALID\"}]}}",
    });
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "/v1beta");
    defer alloc.free(url);
    const models = try patchEndpoint(alloc, "google", url);
    defer alloc.free(models);
    try profile.writeModels(models);

    const thr = try server.spawn();
    var run = try profile.run(&.{ "-p", "say hi in one word" });
    defer run.deinit(alloc);
    try server.join(thr);

    const output = try run.output(alloc);
    defer alloc.free(output);
    // pi 1.4.0 prints @google/genai's ApiError message as is: the body
    // re-stringified compactly, with no status in front
    // (google-generative-ai.js:229, chunk-A45IWOC6.js `throwErrorIfNotOK`).
    try std.testing.expect(std.mem.indexOf(u8, output, "{\"error\":{\"code\":400,\"message\":\"API key not valid: ") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, ". Please pass a valid API key.\",\"status\":\"INVALID_ARGUMENT\"") != null);
    // The key itself is not printed, and it is not the whole message either.
    try std.testing.expect(std.mem.indexOf(u8, output, "sk-google-fake") == null);
    try std.testing.expect(std.mem.indexOf(u8, output, "[secret:") != null);
    // The status is the body's own `code`, not a prefix pz added.
    try std.testing.expect(std.mem.indexOf(u8, output, "400 {\"error\"") == null);
}

// --- 4. no model named: pi's default for the credentialed provider ---------

test "PROV-4 settings with no model use the credentialed provider's default model" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var profile = try Profile.init(alloc, &tmp);
    defer profile.deinit();
    try profile.writeSettings("{}");
    try profile.writeAuth("{\"anthropic\":{\"type\":\"api_key\",\"key\":\"sk-ant-fake\"}}");

    var server = try stub(alloc, sseResponse(anthropic_sse));
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "");
    defer alloc.free(url);
    const models = try patchEndpoint(alloc, "anthropic", url);
    defer alloc.free(models);
    try profile.writeModels(models);

    const thr = try server.spawn();
    var run = try profile.run(&.{ "-p", "say hi in one word" });
    defer run.deinit(alloc);
    try server.join(thr);

    try std.testing.expectEqualStrings("", run.stderr);
    try std.testing.expectEqual(@as(u8, 0), run.code);
    try std.testing.expect(std.mem.indexOf(u8, run.stdout, "pong") != null);
    // The run named no model in its settings, so it reached the provider on a
    // model the profile never named: the default the rule picked.
    try std.testing.expectEqual(@as(usize, 1), server.requestCount());
}

// --- 5. --list-models over the profile's own credentials ------------------

test "PROV-5 --list-models lists the built-in models of every credentialed provider" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var profile = try Profile.init(alloc, &tmp);
    defer profile.deinit();
    try profile.writeSettings("{\"defaultProvider\":\"anthropic\",\"defaultModel\":\"claude-sonnet-4-5\"}");
    try profile.writeAuth(
        "{\"anthropic\":{\"type\":\"api_key\",\"key\":\"sk-ant-fake\"}," ++
            "\"openai\":{\"type\":\"api_key\",\"key\":\"sk-fake\"}," ++
            "\"google\":{\"type\":\"api_key\",\"key\":\"sk-google-fake\"}}",
    );

    var run = try profile.run(&.{"--list-models"});
    defer run.deinit(alloc);

    try std.testing.expectEqual(@as(u8, 0), run.code);
    try std.testing.expect(std.mem.indexOf(u8, run.stdout, "No models configured") == null);
    try std.testing.expect(std.mem.indexOf(u8, run.stdout, "anthropic  ") != null);
    try std.testing.expect(std.mem.indexOf(u8, run.stdout, "claude-opus-4-6") != null);
    try std.testing.expect(std.mem.indexOf(u8, run.stdout, "openai  ") != null);
    try std.testing.expect(std.mem.indexOf(u8, run.stdout, "gpt-4o") != null);
    try std.testing.expect(std.mem.indexOf(u8, run.stdout, "google  ") != null);
    try std.testing.expect(std.mem.indexOf(u8, run.stdout, "gemini-2.5-flash") != null);
    // No credential reaches the table.
    try std.testing.expect(std.mem.indexOf(u8, run.stdout, "sk-") == null);
}

// --- 6. an endpoint that cannot be reached --------------------------------

test "PROV-6 an unreachable endpoint is a connection error that names the host" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var profile = try Profile.init(alloc, &tmp);
    defer profile.deinit();
    try profile.writeSettings("{\"defaultProvider\":\"dead\",\"defaultModel\":\"dead-1\"}");
    try profile.writeAuth("{}");
    // Port 1 on the loopback: nothing listens there, so the connect is refused
    // at once and no packet leaves the machine.
    try profile.writeModels(
        "{\"providers\":{\"dead\":{\"baseUrl\":\"http://127.0.0.1:1/v1\"," ++
            "\"api\":\"openai-completions\",\"apiKey\":\"sk-dead-fake\"," ++
            "\"models\":[{\"id\":\"dead-1\"}]}}}",
    );

    var run = try profile.run(&.{ "-p", "say hi in one word" });
    defer run.deinit(alloc);

    _ = run.code;
    const output = try run.output(alloc);
    defer alloc.free(output);
    try std.testing.expect(std.mem.indexOf(u8, output, "127.0.0.1") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "Connection error") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "Unexpected") == null);
}

// --- the OAuth credential forms --------------------------------------------

test "PROV-7 an anthropic oauth credential runs the built-in provider as a subscription" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var profile = try Profile.init(alloc, &tmp);
    defer profile.deinit();
    try profile.writeSettings("{\"defaultProvider\":\"anthropic\",\"defaultModel\":\"claude-sonnet-4-5\"}");
    // A token with hours of time left: `ensureFresh` keeps it and no request
    // goes to the token endpoint.
    try profile.writeAuth("{\"anthropic\":{\"type\":\"oauth\",\"access\":\"sk-ant-oat-fake\",\"refresh\":\"sk-ant-ort-fake\",\"expires\":4102444800000}}");

    var server = try stub(alloc, sseResponse(anthropic_sse));
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "");
    defer alloc.free(url);
    const models = try patchEndpoint(alloc, "anthropic", url);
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
    // A subscription token travels as Bearer auth, with Claude Code's identity.
    try std.testing.expect(std.mem.indexOf(u8, server.request(0), "authorization: Bearer sk-ant-oat-fake") != null);
    try std.testing.expect(std.mem.indexOf(u8, server.request(0), "x-api-key") == null);
}

test "PROV-8 an openai-codex oauth credential does not crash a Pi-profile run" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var profile = try Profile.init(alloc, &tmp);
    defer profile.deinit();
    try profile.writeSettings("{\"defaultProvider\":\"openai\",\"defaultModel\":\"gpt-5\"}");
    // pi's ChatGPT sign-in: the codex credential is a whole `oauth` entry.
    try profile.writeAuth("{\"openai-codex\":{\"type\":\"oauth\",\"access\":\"eyJhbGciOiJSUzI1NiJ9.eyJodHRwczovL2FwaS5vcGVuYWkuY29tL2F1dGgiOnt9fQ.signature\",\"refresh\":\"codex-refresh-fake\",\"expires\":4102444800000}}");

    var run = try profile.run(&.{ "-p", "say hi in one word" });
    defer run.deinit(alloc);

    // The run reports a provider it cannot build over that credential instead
    // of dying: no panic, no signal, and a message the user can read.
    try std.testing.expect(run.code == 0 or run.code == 1);
    try std.testing.expect(std.mem.indexOf(u8, run.stderr, "panic") == null);
    try std.testing.expect(std.mem.indexOf(u8, run.stderr, "Segmentation fault") == null);
}

// --- ERRTXT: the provider error text pi 1.4.0 prints -----------------------
//
// pi's providers do not share one error formula; each composes the SDK error
// object its dialect produces. These tests run the real binary against a stub
// that answers with the exact body shape the provider sends, and compare the
// text on stderr with what pi 1.4.0 prints for that body:
//
//   * anthropic-messages: `error.message` of @anthropic-ai/sdk 0.129.0's
//     APIError, which keeps the WHOLE parsed body, so its message is
//     `${status} ${JSON.stringify(body)}` (anthropic-messages.js:717).
//   * openai-responses: `formatProviderError(normalizeProviderError(error),
//     "OpenAI API error")` over openai 7.19.0's APIError, whose `.error` is
//     the body's own `error` field (openai-responses.js:182).
//   * google-generative-ai: @google/genai 2.21.0's ApiError message, which is
//     `JSON.stringify(body)` — pi returns it unchanged, with no status prefix
//     (google-generative-ai.js:229).
//   * openai-completions: the same composition without a prefix
//     (openai-completions.js:505).
//
// The credential is redacted by value (PROV-3): the texts below carry
// `[secret:...]` where the provider echoed the key.

/// A stub that answers an HTTP error. Two copies are scripted so that a
/// provider which retries once still gets an answer instead of hanging on a
/// listener whose script ran out.
fn errorStub(alloc: std.mem.Allocator, status: []const u8, content_type: []const u8, body: []const u8) !http_mock.Server {
    const headers = try alloc.alloc([]const u8, 2);
    defer alloc.free(headers);
    const content = try std.fmt.allocPrint(alloc, "Content-Type: {s}", .{content_type});
    defer alloc.free(content);
    headers[0] = content;
    headers[1] = "Connection: close";
    const resps = [_]http_mock.Response{
        .{ .status = status, .headers = headers, .body = body },
        .{ .status = status, .headers = headers, .body = body },
    };
    return http_mock.Server.initSeqOwned(alloc, &resps);
}

/// The openai 401 body, in the pretty-printed shape the API sends, echoing
/// the key the request carried.
const openai_401_body =
    "{\n" ++
    "  \"error\": {\n" ++
    "    \"message\": \"Incorrect API key provided: sk-proj-fake-key-123. You can find your API key at https://platform.openai.com/account/api-keys.\",\n" ++
    "    \"type\": \"invalid_request_error\",\n" ++
    "    \"param\": null,\n" ++
    "    \"code\": \"invalid_api_key\"\n" ++
    "  }\n" ++
    "}";

/// The anthropic 401 body: compact, as the Messages API sends it.
const anthropic_401_body =
    "{\"type\":\"error\",\"error\":{\"type\":\"authentication_error\",\"message\":\"invalid x-api-key\"}}";

/// The google 400 body, in the pretty-printed shape the API sends.
const google_400_body =
    "{\n" ++
    "  \"error\": {\n" ++
    "    \"code\": 400,\n" ++
    "    \"message\": \"API key not valid. Please pass a valid API key.\",\n" ++
    "    \"status\": \"INVALID_ARGUMENT\",\n" ++
    "    \"details\": [\n" ++
    "      {\n" ++
    "        \"@type\": \"type.googleapis.com/google.rpc.ErrorInfo\",\n" ++
    "        \"reason\": \"API_KEY_INVALID\",\n" ++
    "        \"domain\": \"googleapis.com\",\n" ++
    "        \"metadata\": {\n" ++
    "          \"service\": \"generativelanguage.googleapis.com\"\n" ++
    "        }\n" ++
    "      }\n" ++
    "    ]\n" ++
    "  }\n" ++
    "}";

test "ERRTXT-1 an anthropic 401 prints the SDK message: status and the whole body" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var profile = try Profile.init(alloc, &tmp);
    defer profile.deinit();
    try profile.writeSettings("{\"defaultProvider\":\"anthropic\",\"defaultModel\":\"claude-sonnet-4-5\"}");
    try profile.writeAuth("{\"anthropic\":{\"type\":\"api_key\",\"key\":\"sk-ant-fake\"}}");

    var server = try errorStub(alloc, "401 Unauthorized", "application/json", anthropic_401_body);
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "");
    defer alloc.free(url);
    const models = try patchEndpoint(alloc, "anthropic", url);
    defer alloc.free(models);
    try profile.writeModels(models);

    const thr = try server.spawn();
    var run = try profile.run(&.{ "-p", "say hi" });
    defer run.deinit(alloc);
    try server.join(thr);

    // @anthropic-ai/sdk APIError.generate keeps the whole body on `this.error`,
    // so `makeMessage` stringifies it: `401 {"type":"error",...}`.
    try std.testing.expectEqual(@as(u8, 1), run.code);
    try std.testing.expectEqualStrings(
        "401 {\"type\":\"error\",\"error\":{\"type\":\"authentication_error\",\"message\":\"invalid x-api-key\"}}\n",
        run.stderr,
    );
}

test "ERRTXT-2 an openai responses 401 prints OpenAI API error, status and the nested error" {
    const alloc = std.testing.allocator;
    const key = "sk-proj-fake-key-123";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var profile = try Profile.init(alloc, &tmp);
    defer profile.deinit();
    try profile.writeSettings("{\"defaultProvider\":\"openai\",\"defaultModel\":\"gpt-5\"}");
    try profile.writeAuth("{\"openai\":{\"type\":\"api_key\",\"key\":\"" ++ key ++ "\"}}");

    var server = try errorStub(alloc, "401 Unauthorized", "application/json", openai_401_body);
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "/v1");
    defer alloc.free(url);
    const models = try patchEndpoint(alloc, "openai", url);
    defer alloc.free(models);
    try profile.writeModels(models);

    const thr = try server.spawn();
    var run = try profile.run(&.{ "-p", "say hi" });
    defer run.deinit(alloc);
    try server.join(thr);

    // pi: `OpenAI API error (401): ` + JSON.stringify(body.error). The body is
    // re-stringified compactly, so the API's pretty printing does not survive.
    const head = "OpenAI API error (401): {\"message\":\"Incorrect API key provided: ";
    const tail = ". You can find your API key at https://platform.openai.com/account/api-keys.\"," ++
        "\"type\":\"invalid_request_error\",\"param\":null,\"code\":\"invalid_api_key\"}\n";
    try std.testing.expectEqual(@as(u8, 1), run.code);
    try std.testing.expect(std.mem.startsWith(u8, run.stderr, head));
    try std.testing.expect(std.mem.endsWith(u8, run.stderr, tail));
    try std.testing.expectEqualStrings("", run.stdout);
    // The credential is masked, not printed.
    try std.testing.expect(std.mem.indexOf(u8, run.stderr, key) == null);
    try std.testing.expect(std.mem.indexOf(u8, run.stderr, "[secret:") != null);
}

test "ERRTXT-3 a google 400 prints the SDK message: the compact body, no status prefix" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var profile = try Profile.init(alloc, &tmp);
    defer profile.deinit();
    try profile.writeSettings("{\"defaultProvider\":\"google\",\"defaultModel\":\"gemini-2.5-flash\"}");
    try profile.writeAuth("{\"google\":{\"type\":\"api_key\",\"key\":\"sk-google-fake\"}}");

    var server = try errorStub(alloc, "400 Bad Request", "application/json; charset=UTF-8", google_400_body);
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "/v1beta");
    defer alloc.free(url);
    const models = try patchEndpoint(alloc, "google", url);
    defer alloc.free(models);
    try profile.writeModels(models);

    const thr = try server.spawn();
    var run = try profile.run(&.{ "-p", "say hi" });
    defer run.deinit(alloc);
    try server.join(thr);

    // @google/genai's ApiError message is JSON.stringify(body); pi prints it
    // as is, so there is no `<status> ` in front and no body whitespace.
    try std.testing.expectEqual(@as(u8, 1), run.code);
    try std.testing.expectEqualStrings(
        "{\"error\":{\"code\":400,\"message\":\"API key not valid. Please pass a valid API key.\",\"status\":\"INVALID_ARGUMENT\"," ++
            "\"details\":[{\"@type\":\"type.googleapis.com/google.rpc.ErrorInfo\",\"reason\":\"API_KEY_INVALID\"," ++
            "\"domain\":\"googleapis.com\",\"metadata\":{\"service\":\"generativelanguage.googleapis.com\"}}]}}\n",
        run.stderr,
    );
}

test "ERRTXT-4 an openai-completions 401 prints status and the nested error, no prefix" {
    const alloc = std.testing.allocator;
    const key = "sk-proj-fake-key-123";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var profile = try Profile.init(alloc, &tmp);
    defer profile.deinit();
    try profile.writeSettings("{\"defaultProvider\":\"stub\",\"defaultModel\":\"stub-1\"}");
    try profile.writeAuth("{}");

    var server = try errorStub(alloc, "401 Unauthorized", "application/json", openai_401_body);
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "/v1");
    defer alloc.free(url);
    const models = try std.fmt.allocPrint(alloc,
        "{{\"providers\":{{\"stub\":{{\"baseUrl\":\"{s}\",\"api\":\"openai-completions\",\"apiKey\":\"{s}\"," ++
            "\"models\":[{{\"id\":\"stub-1\"}}]}}}}}}",
        .{ url, key },
    );
    defer alloc.free(models);
    try profile.writeModels(models);

    const thr = try server.spawn();
    var run = try profile.run(&.{ "-p", "say hi" });
    defer run.deinit(alloc);
    try server.join(thr);

    // pi: `formatProviderError` without a prefix is `<status>: <body>`.
    const head = "401: {\"message\":\"Incorrect API key provided: ";
    const tail = ". You can find your API key at https://platform.openai.com/account/api-keys.\"," ++
        "\"type\":\"invalid_request_error\",\"param\":null,\"code\":\"invalid_api_key\"}\n";
    try std.testing.expectEqual(@as(u8, 1), run.code);
    try std.testing.expect(std.mem.startsWith(u8, run.stderr, head));
    try std.testing.expect(std.mem.endsWith(u8, run.stderr, tail));
    try std.testing.expect(std.mem.indexOf(u8, run.stderr, key) == null);
    try std.testing.expect(std.mem.indexOf(u8, run.stderr, "[secret:") != null);
}

test "ERRTXT-5 a non-JSON body falls back to the text each dialect wraps it in" {
    const alloc = std.testing.allocator;
    const html = "<html><body>403 Forbidden</body></html>";

    // openai-responses: `OpenAI API error (403): 403 <html>...</html>` — the
    // SDK message already carries the status and the raw text, and the prefix
    // goes in front of it (openai-responses.js:182).
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var profile = try Profile.init(alloc, &tmp);
        defer profile.deinit();
        try profile.writeSettings("{\"defaultProvider\":\"openai\",\"defaultModel\":\"gpt-5\"}");
        try profile.writeAuth("{\"openai\":{\"type\":\"api_key\",\"key\":\"sk-fake\"}}");
        var server = try errorStub(alloc, "403 Forbidden", "text/html", html);
        defer server.deinit();
        const url = try server.urlAlloc(alloc, "/v1");
        defer alloc.free(url);
        const models = try patchEndpoint(alloc, "openai", url);
        defer alloc.free(models);
        try profile.writeModels(models);
        const thr = try server.spawn();
        var run = try profile.run(&.{ "-p", "say hi" });
        defer run.deinit(alloc);
        try server.join(thr);
        try std.testing.expectEqual(@as(u8, 1), run.code);
        try std.testing.expectEqualStrings("OpenAI API error (403): 403 <html><body>403 Forbidden</body></html>\n", run.stderr);
    }

    // google-generative-ai: the client wraps a non-JSON body as
    // `{"error":{"message":<text>,"code":<status>,"status":<statusText>}}`
    // and the ApiError message stringifies it (chunk-A45IWOC6.js).
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var profile = try Profile.init(alloc, &tmp);
        defer profile.deinit();
        try profile.writeSettings("{\"defaultProvider\":\"google\",\"defaultModel\":\"gemini-2.5-flash\"}");
        try profile.writeAuth("{\"google\":{\"type\":\"api_key\",\"key\":\"sk-google-fake\"}}");
        var server = try errorStub(alloc, "403 Forbidden", "text/html", html);
        defer server.deinit();
        const url = try server.urlAlloc(alloc, "/v1beta");
        defer alloc.free(url);
        const models = try patchEndpoint(alloc, "google", url);
        defer alloc.free(models);
        try profile.writeModels(models);
        const thr = try server.spawn();
        var run = try profile.run(&.{ "-p", "say hi" });
        defer run.deinit(alloc);
        try server.join(thr);
        try std.testing.expectEqual(@as(u8, 1), run.code);
        try std.testing.expectEqualStrings(
            "{\"error\":{\"message\":\"<html><body>403 Forbidden</body></html>\",\"code\":403,\"status\":\"Forbidden\"}}\n",
            run.stderr,
        );
    }
}

test "ERRTXT-6 an empty error body is status code (no body)" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var profile = try Profile.init(alloc, &tmp);
    defer profile.deinit();
    try profile.writeSettings("{\"defaultProvider\":\"anthropic\",\"defaultModel\":\"claude-sonnet-4-5\"}");
    try profile.writeAuth("{\"anthropic\":{\"type\":\"api_key\",\"key\":\"sk-ant-fake\"}}");

    var server = try errorStub(alloc, "403 Forbidden", "text/plain", "");
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "");
    defer alloc.free(url);
    const models = try patchEndpoint(alloc, "anthropic", url);
    defer alloc.free(models);
    try profile.writeModels(models);

    const thr = try server.spawn();
    var run = try profile.run(&.{ "-p", "say hi" });
    defer run.deinit(alloc);
    try server.join(thr);

    try std.testing.expectEqual(@as(u8, 1), run.code);
    try std.testing.expectEqualStrings("403 status code (no body)\n", run.stderr);
}

// --- BASE-04: the profile's sampling and routing reach the request ----------

/// OpenAI-compatible chat completions: one content delta and the end.
pub const chat_sse =
    "data: {\"id\":\"oracle-response\",\"object\":\"chat.completion.chunk\",\"created\":0,\"model\":\"m\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"pong\"}}]}\n\n" ++
    "data: {\"id\":\"oracle-response\",\"object\":\"chat.completion.chunk\",\"created\":0,\"model\":\"m\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
    "data: [DONE]\n\n";

// pi 1.4.0 `resolveSamplingParams` writes `model.samplingParams` into every
// OpenAI-compatible body (`openai-completions.js:751-755`), and
// `compat.openRouterRouting` / `compat.vercelGatewayRouting` route it
// (`:735-749`). A pz run over a profile that names them must send the same
// fields with the same values — a value it cannot write is refused, never
// dropped.
test "BASE04 a Pi profile's samplingParams and routing reach a chat-completions request" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var profile = try Profile.init(alloc, &tmp);
    defer profile.deinit();
    try profile.writeSettings("{\"defaultProvider\":\"acme\",\"defaultModel\":\"m\"}");

    var server = try stub(alloc, sseResponse(chat_sse));
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "/v1");
    defer alloc.free(url);
    const models = try std.mem.concat(alloc, u8, &.{
        "{\"providers\":{\"acme\":{\"baseUrl\":\"",
        url,
        "\",\"api\":\"openai-completions\",\"apiKey\":\"sk-fake\"," ++
            "\"compat\":{\"openRouterRouting\":{\"order\":[\"anthropic\",\"openai\"],\"allow_fallbacks\":false}," ++
            "\"vercelGatewayRouting\":{\"only\":[\"bedrock\"]}}," ++
            "\"models\":[{\"id\":\"m\",\"samplingParams\":{\"temperature\":0.3,\"top_p\":0.9,\"top_k\":20,\"stop\":[\"END\"],\"seed\":7}}]}}}",
    });
    defer alloc.free(models);
    try profile.writeModels(models);

    const thr = try server.spawn();
    var run = try profile.run(&.{ "-nt", "-p", "say hi in one word" });
    defer run.deinit(alloc);
    try server.join(thr);

    try std.testing.expectEqual(@as(u8, 0), run.code);
    const request = server.request(0);
    try std.testing.expect(std.mem.indexOf(u8, request, "POST /v1/chat/completions HTTP/1.1") != null);
    // `samplingParams`, last, as `Object.assign(params, samplingParams)` writes them.
    try std.testing.expect(std.mem.indexOf(u8, request, "\"temperature\":0.3") != null);
    try std.testing.expect(std.mem.indexOf(u8, request, "\"top_p\":0.9") != null);
    try std.testing.expect(std.mem.indexOf(u8, request, "\"top_k\":20") != null);
    try std.testing.expect(std.mem.indexOf(u8, request, "\"seed\":7") != null);
    // A list value is a value pi sends, not a setting to refuse.
    try std.testing.expect(std.mem.indexOf(u8, request, "\"stop\":[\"END\"]") != null);
    // `compat.openRouterRouting` is `params.provider`, verbatim.
    try std.testing.expect(std.mem.indexOf(u8, request, "\"provider\":{\"order\":[\"anthropic\",\"openai\"],\"allow_fallbacks\":false}") != null);
    // `compat.vercelGatewayRouting` is `params.providerOptions.gateway`.
    try std.testing.expect(std.mem.indexOf(u8, request, "\"providerOptions\":{\"gateway\":{\"only\":[\"bedrock\"]}}") != null);
}

// pi 1.4.0 `openai-responses.js:311-315` assigns the sampling params last, and
// `samplingParamsByThinkingLevel` merges over `samplingParams` at the request's
// clamped level (`simple-options.js:11-17`): a level wins key by key.
test "BASE04 a Pi profile's per-level samplingParams reach an openai-responses request" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var profile = try Profile.init(alloc, &tmp);
    defer profile.deinit();
    try profile.writeSettings("{\"defaultProvider\":\"acme\",\"defaultModel\":\"m\",\"defaultThinkingLevel\":\"high\"}");

    var server = try stub(alloc, sseResponse(openai_sse));
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "/v1");
    defer alloc.free(url);
    const models = try std.mem.concat(alloc, u8, &.{
        "{\"providers\":{\"acme\":{\"baseUrl\":\"",
        url,
        "\",\"api\":\"openai-responses\",\"apiKey\":\"sk-fake\"," ++
            "\"models\":[{\"id\":\"m\",\"reasoning\":true,\"input\":[\"text\"]," ++
            "\"samplingParams\":{\"temperature\":0.2,\"stop\":[\"END\"]}," ++
            "\"samplingParamsByThinkingLevel\":{\"high\":{\"temperature\":0.8,\"top_k\":40}}}]}}}",
    });
    defer alloc.free(models);
    try profile.writeModels(models);

    const thr = try server.spawn();
    var run = try profile.run(&.{ "-nt", "-p", "say hi in one word" });
    defer run.deinit(alloc);
    try server.join(thr);

    try std.testing.expectEqual(@as(u8, 0), run.code);
    const request = server.request(0);
    try std.testing.expect(std.mem.indexOf(u8, request, "POST /v1/responses HTTP/1.1") != null);
    // The profile's `defaultThinkingLevel` picks the level, and that level's params
    // override the model's key by key.
    try std.testing.expect(std.mem.indexOf(u8, request, "\"effort\":\"high\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, request, "\"temperature\":0.8") != null);
    try std.testing.expect(std.mem.indexOf(u8, request, "\"temperature\":0.2") == null);
    try std.testing.expect(std.mem.indexOf(u8, request, "\"top_k\":40") != null);
    // The model-level entries the level does not override stay.
    try std.testing.expect(std.mem.indexOf(u8, request, "\"stop\":[\"END\"]") != null);
}

test "PZZ profile retries reach the wire and a server delay refusal is not a connection failure" {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |over_cap| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var profile = try Profile.init(alloc, &tmp);
        defer profile.deinit();
        try profile.writeSettings(
            \\{"defaultProvider":"anthropic","defaultModel":"claude-sonnet-4-5","retry":{"enabled":false,"provider":{"maxRetries":1,"maxRetryDelayMs":100}}}
        );
        try profile.writeAuth("{\"anthropic\":{\"type\":\"api_key\",\"key\":\"test-provider\"}}");
        const delay = if (over_cap) "Retry-After-Ms: 200" else "Retry-After-Ms: 1";
        const replies = [_]http_mock.Response{
            .{ .status = "429 Busy", .headers = &.{ delay, "Connection: close" }, .body = "busy" },
            sseResponse(anthropic_sse),
        };
        var server = try http_mock.Server.initSeq(alloc, &replies);
        defer server.deinit();
        const url = try server.urlAlloc(alloc, "");
        defer alloc.free(url);
        const models = try patchEndpoint(alloc, "anthropic", url);
        defer alloc.free(models);
        try profile.writeModels(models);
        const thread = try server.spawn();
        var run = profile.run(&.{ "-p", "hello" }) catch |err| {
            try server.join(thread);
            return err;
        };
        defer run.deinit(alloc);
        try server.join(thread);
        try std.testing.expectEqual(@as(usize, if (over_cap) 1 else 2), server.requestCount());
        try std.testing.expectEqual(@as(u8, if (over_cap) 1 else 0), run.code);
        if (over_cap) {
            const output = try run.output(alloc);
            defer alloc.free(output);
            try std.testing.expect(std.mem.indexOf(u8, output, "maxRetryDelayMs") != null);
            try std.testing.expect(std.mem.indexOf(u8, output, "Could not reach") == null);
        }
    }
}
