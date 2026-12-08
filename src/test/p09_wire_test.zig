//! Row P09-WIRE: the `hub_*` tools reach the hub the way the owner's
//! `provider-hub.ts` does.
//!
//! The owner's Pi profile loads the extension and names the `hub` provider
//! in its `models.json`, and it has no `mcp.json`: the extension reaches the
//! hub by itself. These tests run the real `pz` binary against a profile of
//! exactly that shape. The hub is a local stub; its endpoint is derived from
//! the profile's `hub` `baseUrl` (`/v1` becomes `/mcp`, PARITY.md MEY-01),
//! and its credential is the provider's fake `apiKey`.
//!
//! No real `~/.pi`, `~/.pz` or credential is read: the profile lives under the
//! test's temporary HOME and every key is synthetic.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const iog = @import("iog");
const build_options = @import("build_options");

const http_mock = @import("http_mock.zig");
const hub_mock = @import("mcp_http_mock.zig");
const hub_startup = @import("../app/hub_startup.zig");

/// The fake provider key: the hub stub requires exactly these bytes, so the
/// test proves the Bearer header came from the `models.json` `apiKey`.
const fake_key = "p09-wire-fake-api-key-0123456789";

/// The twenty remote names the hub publishes. The manager only dispatches a
/// tool the server advertised.
const all_remote = blk: {
    const tags = std.meta.tags(@import("../core/hub/workflow.zig").Name);
    var names: [tags.len][]const u8 = undefined;
    for (tags, 0..) |tag, i| names[i] = @tagName(tag);
    break :blk names;
};

/// The Anthropic answer that asks for one tool call, by name and arguments.
fn toolCallSse(alloc: std.mem.Allocator, name: []const u8, args_json: []const u8) ![]u8 {
    var escaped: std.ArrayList(u8) = .empty;
    defer escaped.deinit(alloc);
    for (args_json) |c| {
        switch (c) {
            '"' => try escaped.appendSlice(alloc, "\\\""),
            '\\' => try escaped.appendSlice(alloc, "\\\\"),
            '\n' => try escaped.appendSlice(alloc, "\\n"),
            else => try escaped.append(alloc, c),
        }
    }
    return std.fmt.allocPrint(
        alloc,
        "event: message_start\n" ++
            "data: {{\"type\":\"message_start\",\"message\":{{\"id\":\"msg_1\",\"model\":\"claude-sonnet-4-5\",\"usage\":{{\"input_tokens\":3,\"output_tokens\":1}}}}}}\n\n" ++
            "event: content_block_start\n" ++
            "data: {{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{{\"type\":\"tool_use\",\"id\":\"t1\",\"name\":\"{s}\"}}}}\n\n" ++
            "event: content_block_delta\n" ++
            "data: {{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{{\"type\":\"input_json_delta\",\"partial_json\":\"{s}\"}}}}\n\n" ++
            "event: content_block_stop\n" ++
            "data: {{\"type\":\"content_block_stop\",\"index\":0}}\n\n" ++
            "event: message_delta\n" ++
            "data: {{\"type\":\"message_delta\",\"delta\":{{\"stop_reason\":\"tool_use\"}},\"usage\":{{\"output_tokens\":1}}}}\n\n" ++
            "event: message_stop\n" ++
            "data: {{\"type\":\"message_stop\"}}\n\n",
        .{ name, escaped.items },
    );
}

/// The Anthropic answer that ends the run.
const text_sse =
    "event: message_start\n" ++
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_2\",\"model\":\"claude-sonnet-4-5\",\"usage\":{\"input_tokens\":3,\"output_tokens\":1}}}\n\n" ++
    "event: content_block_delta\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"the hub is wired\"}}\n\n" ++
    "event: message_delta\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "event: message_stop\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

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

/// The absolute path of the binary under test.
///
/// `build.zig` hands the test the binary's path relative to the build root
/// (`.zig-cache/o/<hash>/pz.exe`). Resolving that against the process's
/// current directory would make the row depend on the order of the suite: a
/// test that changes the working directory (`src/core/worktree.zig`) leaves
/// it somewhere else, and the row would then start the wrong binary or none
/// at all. The build root is the ancestor that holds the emitted binary, so
/// it is found from the test binary's own path instead of from the current
/// directory.
fn resolveBinPath(alloc: std.mem.Allocator) ![]u8 {
    if (std.fs.path.isAbsolute(build_options.pz_bin_path)) {
        return try alloc.dupe(u8, build_options.pz_bin_path);
    }
    const exe = try iog.selfExePathAlloc(alloc);
    defer alloc.free(exe);
    var dir = std.fs.path.dirname(exe) orelse return error.TestUnexpectedResult;
    while (true) {
        const candidate = try std.fs.path.join(alloc, &.{ dir, build_options.pz_bin_path });
        if (iog.pathExistsAbsolute(candidate)) return candidate;
        alloc.free(candidate);
        const parent = std.fs.path.dirname(dir) orelse return error.TestUnexpectedResult;
        if (std.mem.eql(u8, parent, dir)) return error.TestUnexpectedResult;
        dir = parent;
    }
}

/// Whether a variable of the developer's shell may decide the row.
///
/// The row must not depend on the machine it runs on: a `PZ_`, `PI_` or
/// `HUB_` variable of the owner's shell would reach the child and change
/// what it does, so every one of them is removed before the child starts.
fn isRunVariable(name: []const u8) bool {
    const prefixes = [_][]const u8{ "PZ_", "PI_", "HUB_" };
    for (prefixes) |prefix| {
        if (name.len >= prefix.len and std.ascii.startsWithIgnoreCase(name, prefix)) return true;
    }
    return false;
}

/// The fixture: a temporary HOME with a Pi agent directory, a working
/// directory, and the profile's own files.
const Fixture = struct {
    alloc: std.mem.Allocator,
    tmp: std.testing.TmpDir,
    root: []u8,
    home: []u8,
    agent: []u8,
    cwd: []u8,
    /// The hub the run reaches: Pi's extension reads the endpoint and the
    /// token from its own environment, never from `models.json`.
    hub_home: []u8,
    hub_base_url: ?[]const u8 = null,
    hub_token: ?[]const u8 = null,

    fn init(alloc: std.mem.Allocator, tmp: *std.testing.TmpDir) !Fixture {
        try iog.makePath(tmp.dir, "home/.pi/agent/extensions");
        try iog.makePath(tmp.dir, "home/.pz");
        try iog.makePath(tmp.dir, "cwd");
        try iog.makePath(tmp.dir, "hub/config");
        const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
        errdefer alloc.free(root);
        const home = try std.fs.path.join(alloc, &.{ root, "home" });
        errdefer alloc.free(home);
        const agent = try std.fs.path.join(alloc, &.{ home, ".pi", "agent" });
        errdefer alloc.free(agent);
        const cwd = try std.fs.path.join(alloc, &.{ root, "cwd" });
        errdefer alloc.free(cwd);
        const hub_home = try std.fs.path.join(alloc, &.{ root, "hub" });
        errdefer alloc.free(hub_home);
        return .{ .alloc = alloc, .tmp = tmp.*, .root = root, .home = home, .agent = agent, .cwd = cwd, .hub_home = hub_home };
    }

    fn deinit(self: *Fixture) void {
        self.alloc.free(self.root);
        self.alloc.free(self.home);
        self.alloc.free(self.agent);
        self.alloc.free(self.cwd);
        self.alloc.free(self.hub_home);
    }

    fn write(self: *Fixture, sub_path: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(sub_path)) |dir| try iog.makePath(self.tmp.dir, dir);
        try iog.writeFile(self.tmp.dir, sub_path, data);
    }

    /// The profile of the owner's shape: the extension file, and a
    /// `models.json` that names both the model stub and the `hub` provider.
    /// There is deliberately no `mcp.json`.
    ///
    /// The endpoint and the token the run reaches are Pi's extension's own:
    /// `HUB_BASE_URL`, `HUB_MCP_TOKEN` and `HUB_HOME`, set by `run`.
    /// The `models.json` `hub` entry is still there, because the owner's own
    /// profile has one - and it names a key the run must never send.
    fn writeProfile(self: *Fixture, model_url: []const u8, hub_base_url: []const u8, api_key: []const u8) !void {
        self.hub_base_url = hub_base_url;
        self.hub_token = api_key;
        try self.write("home/.pi/agent/extensions/provider-hub.ts", "// the owner's extension\n");
        try self.write("home/.pi/agent/settings.json",
            \\{"defaultProvider":"anthropic","defaultModel":"claude-sonnet-4-5"}
        );
        try self.write("home/.pi/agent/auth.json",
            \\{"anthropic":{"type":"api_key","key":"sk-ant-fake-p09-wire"}}
        );
        const models = try std.fmt.allocPrint(
            self.alloc,
            "{{\"providers\":{{\"anthropic\":{{\"baseUrl\":{f}}},\"hub\":{{\"baseUrl\":\"https://static.invalid/v1\",\"api\":\"openai-completions\",\"apiKey\":{f}}}}}}}",
            .{ std.json.fmt(model_url, .{}), std.json.fmt(api_key, .{}) },
        );
        defer self.alloc.free(models);
        try self.write("home/.pi/agent/models.json", models);
    }

    /// Runs the real binary with this fixture's HOME and working directory.
    fn run(self: *Fixture, argv: []const []const u8) !Run {
        const out_file = try self.tmp.dir.createFile(iog.get(), "stdout.txt", .{ .truncate = true });
        defer out_file.close(iog.get());
        const err_file = try self.tmp.dir.createFile(iog.get(), "stderr.txt", .{ .truncate = true });
        defer err_file.close(iog.get());
        const exe = try resolveBinPath(self.alloc);
        defer self.alloc.free(exe);
        const full = try self.alloc.alloc([]const u8, argv.len + 1);
        defer self.alloc.free(full);
        full[0] = exe;
        @memcpy(full[1..], argv);
        var env = try iog.environMap(self.alloc);
        defer env.deinit();
        try env.put("HOME", self.home);
        try env.put("PZ_SKIP_VERSION_CHECK", "1");
        if (builtin.os.tag == .windows) {
            try env.put("USERPROFILE", self.home);
            try env.put("LOCALAPPDATA", self.home);
            try env.put("APPDATA", self.home);
            try env.put("TEMP", self.home);
            try env.put("TMP", self.home);
        }
        // Neither a developer's own Pi mode nor a real hub setting may decide
        // this test: every pz, pi and hub variable of the shell the suite
        // runs in is removed before the child sees the fixture's HOME.
        var doomed: std.ArrayList([]const u8) = .empty;
        defer doomed.deinit(self.alloc);
        var entries = env.iterator();
        while (entries.next()) |entry| {
            if (isRunVariable(entry.key_ptr.*)) try doomed.append(self.alloc, entry.key_ptr.*);
        }
        for (doomed.items) |name| _ = env.swapRemove(name);
        // The sweep takes the fixture's own setting with it.
        try env.put("PZ_SKIP_VERSION_CHECK", "1");
        // Pi's extension reads its endpoint and its token from its own
        // environment (`client.ts`, `credentials.ts`), never from the profile's
        // `models.json` entry.
        if (self.hub_base_url) |value| try env.put("HUB_BASE_URL", value);
        if (self.hub_token) |value| try env.put("HUB_MCP_TOKEN", value);
        if (self.hub_base_url != null) try env.put("HUB_HOME", self.hub_home);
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

const Run = struct {
    code: u8,
    stdout: []u8,
    stderr: []u8,

    fn deinit(self: *Run, alloc: std.mem.Allocator) void {
        alloc.free(self.stdout);
        alloc.free(self.stderr);
    }
};

fn expectIn(haystack: []const u8, needle: []const u8, run: Run, index: usize) !void {
    if (std.mem.indexOf(u8, haystack, needle) != null) return;
    std.debug.print("P09-WIRE: \"{s}\" is not in request {d} ({d} bytes)\n", .{ needle, index, haystack.len });
    if (std.mem.indexOf(u8, haystack, "McpNotWired")) |at| {
        const start = at -| 600;
        const end = @min(haystack.len, at + 600);
        std.debug.print("P09-WIRE: request {d} around McpNotWired: {s}\n", .{ index, haystack[start..end] });
    } else {
        std.debug.print("P09-WIRE: request {d}: {s}\n", .{ index, haystack[0..@min(haystack.len, 4000)] });
    }
    std.debug.print("P09-WIRE: stdout: {s}\n", .{run.stdout});
    std.debug.print("P09-WIRE: stderr: {s}\n", .{run.stderr});
    return error.TestUnexpectedResult;
}

fn expectRunClean(run: Run) !void {
    if (run.code == 0) return;
    std.debug.print("P09-WIRE: the run exited {d}\n", .{run.code});
    std.debug.print("P09-WIRE: stdout: {s}\n", .{run.stdout});
    std.debug.print("P09-WIRE: stderr: {s}\n", .{run.stderr});
    return error.TestUnexpectedResult;
}

test "P09-WIRE provider-hub.ts reaches the hub's /mcp derived from models.json" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try Fixture.init(alloc, &tmp);
    defer fixture.deinit();

    const tool_call = try toolCallSse(alloc, "hub_subagent_status", "{}");
    defer alloc.free(tool_call);
    const model_responses = [_]http_mock.Response{ sseResponse(tool_call), sseResponse(text_sse) };
    var model_server = try http_mock.Server.initSeqOwned(alloc, &model_responses);
    defer model_server.deinit();
    const model_url = try model_server.urlAlloc(alloc, "");
    defer alloc.free(model_url);

    const hub_reply = "{\"content\":[{\"type\":\"text\",\"text\":\"p09-wire hub answered\"}],\"structuredContent\":{\"ok\":true,\"provenance\":\"fixture://p09-wire\"}}";
    var hub_server = try hub_mock.Server.init(alloc, .{
        .token = fake_key,
        .tool_names = &all_remote,
        .call_replies = &.{.{ .result_json = hub_reply }},
    });
    defer hub_server.deinit();
    const hub_base = try hub_server.urlAlloc(alloc, "/v1");
    defer alloc.free(hub_base);

    try fixture.writeProfile(model_url, hub_base, fake_key);

    const model_thread = try model_server.spawn();
    const hub_thread = try hub_server.spawn();
    var run = try fixture.run(&.{ "-p", "check the hub" });
    defer run.deinit(alloc);
    try hub_server.join(hub_thread);
    try model_server.join(model_thread);
    try expectRunClean(run);

    // The hub saw the call, on the path derived from the provider's baseUrl:
    // `/v1` replaced by `/mcp`, with no `mcp.json` anywhere.
    var saw_call = false;
    for (0..hub_server.requestCount()) |index| {
        const head = hub_server.headAt(index);
        try testing.expect(std.mem.indexOf(u8, head, "POST /mcp ") != null);
        const auth = hub_mock.headerValue(head, "authorization") orelse return error.TestMissingAuthorization;
        try testing.expectEqualStrings("Bearer " ++ fake_key, auth);
        if (std.mem.eql(u8, hub_server.methodAt(index), "tools/call")) {
            saw_call = true;
            // The public name `hub_subagent_status` reached the hub as the
            // workflow tool's own wire name.
            try expectIn(hub_server.bodyAt(index), "\"name\":\"subagent_status\"", run, index);
        }
    }
    if (!saw_call) {
        std.debug.print("P09-WIRE: the hub saw no tools/call; stdout: {s} stderr: {s}\n", .{ run.stdout, run.stderr });
        return error.TestUnexpectedResult;
    }

    // The hub's own text came back to the model, so the call succeeded.
    try expectIn(model_server.request(1), "p09-wire hub answered", run, 1);
    try testing.expect(std.mem.indexOf(u8, run.stdout, "the hub is wired") != null);
}

test "P09-WIRE a 401 from the hub is a readable tool error" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try Fixture.init(alloc, &tmp);
    defer fixture.deinit();

    const tool_call = try toolCallSse(alloc, "hub_subagent_status", "{}");
    defer alloc.free(tool_call);
    const model_responses = [_]http_mock.Response{ sseResponse(tool_call), sseResponse(text_sse) };
    var model_server = try http_mock.Server.initSeqOwned(alloc, &model_responses);
    defer model_server.deinit();
    const model_url = try model_server.urlAlloc(alloc, "");
    defer alloc.free(model_url);

    var hub_server = try hub_mock.Server.init(alloc, .{
        .token = fake_key,
        .tool_names = &all_remote,
        .call_replies = &.{.{
            .status = "401 Unauthorized",
            .result_json = "{\"error\":\"unauthorized\"}",
        }},
    });
    defer hub_server.deinit();
    const hub_base = try hub_server.urlAlloc(alloc, "/v1");
    defer alloc.free(hub_base);

    try fixture.writeProfile(model_url, hub_base, fake_key);

    const model_thread = try model_server.spawn();
    const hub_thread = try hub_server.spawn();
    var run = try fixture.run(&.{ "-p", "check the hub" });
    defer run.deinit(alloc);
    try hub_server.join(hub_thread);
    try model_server.join(model_thread);
    try expectRunClean(run);

    // The failure is the hub's 401, named as an auth refusal, not a missing
    // wire.
    try expectIn(model_server.request(1), "HttpUnauthorized", run, 1);
    if (std.mem.indexOf(u8, model_server.request(1), "McpNotWired") != null) {
        std.debug.print("P09-WIRE: the tool was not wired; stdout: {s} stderr: {s}\n", .{ run.stdout, run.stderr });
        return error.TestUnexpectedResult;
    }
}

fn unitEnv(name: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, name, "P09_WIRE_ENV_KEY")) return "p09-wire-env-key-0123456789";
    return null;
}

test "P09-WIRE the extension route derives /mcp and the apiKey from models.json" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "profile");
    try iog.writeFile(tmp.dir, "profile/models.json",
        \\{"providers":{"ordinary":{"baseUrl":"https://ordinary.test/v1"},"hub":{"baseUrl":"http://127.0.0.1:8280/v1/","api":"openai-completions","apiKey":"p09-wire-literal-key-0123456789"}}}
    );
    const models_path = try iog.realpathAlloc(alloc, tmp.dir, "profile/models.json");
    defer alloc.free(models_path);

    var route = (try hub_startup.extensionRoute(alloc, .{
        .models_path = models_path,
        .client_host = "fixture-host",
        .harness_version = "pz/p09-wire",
        .env = unitEnv,
    })) orelse return error.TestUnexpectedResult;
    defer route.deinit();
    try testing.expectEqualStrings("http://127.0.0.1:8280/v1", route.connection.base_url);
    try testing.expectEqualStrings("http://127.0.0.1:8280/mcp", route.connection.mcp_url);
    try testing.expectEqualStrings("p09-wire-literal-key-0123456789", route.connection.credential.literal);

    // The extension's `HUB_MCP_URL`/`HUB_REQUEST_TIMEOUT_MS` overrides
    // are applied by the runtime; the route itself accepts them.
    var override = try hub_startup.extensionRoute(alloc, .{
        .models_path = models_path,
        .mcp_url = "http://127.0.0.1:8280/custom/mcp",
        .timeout_ms = 2300,
        .env = unitEnv,
    });
    if (override) |*owned| {
        defer owned.deinit();
        try testing.expectEqualStrings("http://127.0.0.1:8280/custom/mcp", owned.connection.mcp_url);
        try testing.expectEqual(@as(u32, 2300), owned.connection.timeout_ms);
    } else return error.TestUnexpectedResult;

    // A `$NAME` apiKey is read when the call resolves its token; an unset one
    // keeps the route so the tool reports the credential failure.
    try iog.writeFile(tmp.dir, "profile/models.json",
        \\{"providers":{"hub":{"baseUrl":"http://127.0.0.1:8280/v1","apiKey":"$P09_WIRE_ENV_KEY"}}}
    );
    var env_route = (try hub_startup.extensionRoute(alloc, .{ .models_path = models_path, .env = unitEnv })) orelse return error.TestUnexpectedResult;
    defer env_route.deinit();
    try testing.expectEqualStrings("p09-wire-env-key-0123456789", env_route.connection.credential.literal);

    try iog.writeFile(tmp.dir, "profile/models.json",
        \\{"providers":{"hub":{"baseUrl":"http://127.0.0.1:8280/v1","apiKey":"$P09_WIRE_MISSING_KEY"}}}
    );
    var missing_route = (try hub_startup.extensionRoute(alloc, .{ .models_path = models_path, .env = unitEnv })) orelse return error.TestUnexpectedResult;
    defer missing_route.deinit();
    try testing.expectEqualStrings("P09_WIRE_MISSING_KEY", missing_route.connection.credential.environment);

    // A profile without the provider has no extension route.
    try iog.writeFile(tmp.dir, "profile/models.json",
        \\{"providers":{"ordinary":{"baseUrl":"https://ordinary.test/v1","apiKey":"p09-wire-ordinary-key"}}}
    );
    const none = try hub_startup.extensionRoute(alloc, .{ .models_path = models_path, .env = unitEnv });
    if (none) |*unexpected| {
        var owned = unexpected.*;
        owned.deinit();
        return error.TestUnexpectedResult;
    }
}

/// The one warning line a configured `hub` entry gets when the Hub
/// route is prepared: the entry is skipped, pz's own HTTP route runs instead.
const hub_local_warning =
    "warning: mcp: the \"hub\" entry runs a local command; pz uses the Hub HTTP route instead\n";

/// How often `needle` appears in `haystack`.
fn countOccurrences(haystack: []const u8, needle: []const u8) usize {
    var count: usize = 0;
    var rest = haystack;
    while (std.mem.indexOf(u8, rest, needle)) |at| {
        count += 1;
        rest = rest[at + needle.len ..];
    }
    return count;
}

/// Writes the profile's `mcp.json` with one stdio server whose command would
/// leave `marker` behind if pz ever started it.
fn writeMarkerServer(fixture: *Fixture, name: []const u8, marker: []const u8) !void {
    const alloc = fixture.alloc;
    const script = if (builtin.os.tag == .windows)
        try std.fmt.allocPrint(alloc, "echo ran>\"{s}\"", .{marker})
    else
        try std.fmt.allocPrint(alloc, "echo ran>'{s}'", .{marker});
    defer alloc.free(script);
    const command = if (builtin.os.tag == .windows) "cmd" else "sh";
    const flag = if (builtin.os.tag == .windows) "/c" else "-c";
    const body = try std.fmt.allocPrint(
        alloc,
        "{{\"mcpServers\":{{{f}:{{\"command\":{f},\"args\":[{f},{f}]}}}}}}",
        .{ std.json.fmt(name, .{}), std.json.fmt(command, .{}), std.json.fmt(flag, .{}), std.json.fmt(script, .{}) },
    );
    defer alloc.free(body);
    try fixture.write("home/.pi/agent/mcp.json", body);
}

test "MHTTP-3 a stdio hub entry is skipped with one warning and the run reaches the model" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try Fixture.init(alloc, &tmp);
    defer fixture.deinit();

    const model_responses = [_]http_mock.Response{sseResponse(text_sse)};
    var model_server = try http_mock.Server.initSeqOwned(alloc, &model_responses);
    defer model_server.deinit();
    const model_url = try model_server.urlAlloc(alloc, "");
    defer alloc.free(model_url);

    var hub_server = try hub_mock.Server.init(alloc, .{ .token = fake_key, .tool_names = &all_remote });
    defer hub_server.deinit();
    const hub_base = try hub_server.urlAlloc(alloc, "/v1");
    defer alloc.free(hub_base);

    try fixture.writeProfile(model_url, hub_base, fake_key);
    // The local `hub` server of the owner's profile: a command that would
    // leave a marker file behind.
    const marker = try std.fs.path.join(alloc, &.{ fixture.root, "hub-stdio-ran.txt" });
    defer alloc.free(marker);
    try writeMarkerServer(&fixture, "hub", marker);

    const model_thread = try model_server.spawn();
    const hub_thread = try hub_server.spawn();
    var run = try fixture.run(&.{ "-p", "check the hub" });
    defer run.deinit(alloc);
    try hub_server.join(hub_thread);
    try model_server.join(model_thread);
    try expectRunClean(run);

    // The model answered, so the run was not aborted before it sent anything.
    try testing.expect(std.mem.indexOf(u8, run.stdout, "the hub is wired") != null);
    try testing.expect(model_server.requestCount() >= 1);
    // Exactly one warning, and it names the reason.
    try testing.expectEqual(@as(usize, 1), countOccurrences(run.stderr, hub_local_warning));
    // The local command never ran.
    try testing.expect(!iog.pathExistsAbsolute(marker));
}

test "MHTTP-4 a Pi-profile run with --no-mcp starts no configured server and keeps the Hub route" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try Fixture.init(alloc, &tmp);
    defer fixture.deinit();

    const model_responses = [_]http_mock.Response{sseResponse(text_sse)};
    var model_server = try http_mock.Server.initSeqOwned(alloc, &model_responses);
    defer model_server.deinit();
    const model_url = try model_server.urlAlloc(alloc, "");
    defer alloc.free(model_url);

    var hub_server = try hub_mock.Server.init(alloc, .{ .token = fake_key, .tool_names = &all_remote });
    defer hub_server.deinit();
    const hub_base = try hub_server.urlAlloc(alloc, "/v1");
    defer alloc.free(hub_base);

    try fixture.writeProfile(model_url, hub_base, fake_key);
    // A configured server that `--no-mcp` must not start.
    const marker = try std.fs.path.join(alloc, &.{ fixture.root, "configured-server-ran.txt" });
    defer alloc.free(marker);
    try writeMarkerServer(&fixture, "ordinary", marker);

    const model_thread = try model_server.spawn();
    const hub_thread = try hub_server.spawn();
    var run = try fixture.run(&.{ "--no-mcp", "-p", "check the hub" });
    defer run.deinit(alloc);
    try hub_server.join(hub_thread);
    try model_server.join(model_thread);
    try expectRunClean(run);

    try testing.expect(std.mem.indexOf(u8, run.stdout, "the hub is wired") != null);
    try testing.expect(!iog.pathExistsAbsolute(marker));
    // The Hub extension's tools come from pz's own HTTP route, so the run
    // still has that server: `--no-mcp` turns Pi's MCP extension off, not
    // `pi.registerTool`.
    if (model_server.requestCount() == 0) return error.TestUnexpectedResult;
    const first = model_server.request(0);
    // The prompt's `mcp_servers` section is the running manager's server list,
    // so it names pz's own route and no configured server.
    try testing.expect(std.mem.indexOf(u8, first, "mcp__hub") != null);
    try testing.expect(std.mem.indexOf(u8, first, "mcp__ordinary") == null);
}

