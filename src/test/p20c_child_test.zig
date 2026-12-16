//! P20C: the child agent mode of pz, end to end.
//!
//! The parent run starts the real `pz` binary as its child agent
//! (`core/agent.zig`, `ChildProc.spawnAgent`), the child talks to the stub
//! provider over the mock server, and the answer comes back to the parent.
//!
//! Before the child mode existed, the real binary had no `--child`: the child
//! exited at once and the handshake of the parent failed, so the `agent` tool
//! and the `subagent` tool of row P20 could only ever run against the test
//! harness. These tests run the binary the build produced.

const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const build_options = @import("build_options");
const http_mock = @import("http_mock.zig");
const core = @import("../core.zig");
const config = @import("../app/config.zig");

/// What a run of the real binary left behind.
const Spawned = struct {
    code: u8,
    stdout: []u8,
    stderr: []u8,

    fn deinit(self: *Spawned, alloc: std.mem.Allocator) void {
        alloc.free(self.stdout);
        alloc.free(self.stderr);
    }

    /// Everything the run printed, in both streams.
    fn output(self: Spawned, alloc: std.mem.Allocator) ![]u8 {
        return std.fmt.allocPrint(alloc, "{s}{s}", .{ self.stdout, self.stderr });
    }
};

/// A home of its own and a working directory of its own, so the run never
/// reads the developer's own profile and never writes into it.
const Fixture = struct {
    tmp: *std.testing.TmpDir,
    alloc: std.mem.Allocator,
    root: []u8,
    home: []u8,
    cwd: []u8,

    fn init(alloc: std.mem.Allocator, tmp: *std.testing.TmpDir) !Fixture {
        try iog.makePath(tmp.dir, "home");
        try iog.makePath(tmp.dir, "home/.pz");
        try iog.makePath(tmp.dir, "cwd");
        const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
        errdefer alloc.free(root);
        const home = try std.fs.path.join(alloc, &.{ root, "home" });
        errdefer alloc.free(home);
        const cwd = try std.fs.path.join(alloc, &.{ root, "cwd" });
        errdefer alloc.free(cwd);
        return .{ .tmp = tmp, .alloc = alloc, .root = root, .home = home, .cwd = cwd };
    }

    fn deinit(self: *Fixture) void {
        self.alloc.free(self.root);
        self.alloc.free(self.home);
        self.alloc.free(self.cwd);
    }

    /// The models.json that points the anthropic provider at the stub. The
    /// built-in catalog, the credential and the dialect stay; only the
    /// endpoint changes.
    fn writeModels(self: *Fixture, base_url: []const u8) !void {
        const json = try std.fmt.allocPrint(self.alloc, "{{\"providers\":{{\"anthropic\":{{\"baseUrl\":\"{s}\"}}}}}}", .{base_url});
        defer self.alloc.free(json);
        try iog.writeFile(self.tmp.dir, "home/.pz/models.json", json);
    }

    /// Runs the real binary with this fixture's home and working directory.
    fn run(self: *Fixture, argv: []const []const u8) !Spawned {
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
        try env.put("HOME", self.home);
        try env.put("ANTHROPIC_API_KEY", "sk-ant-fake");
        try env.put("PZ_SKIP_VERSION_CHECK", "1");
        if (builtin.os.tag == .windows) {
            // The home of a Windows run is `USERPROFILE`, and the state of
            // pz itself belongs to the fixture too.
            try env.put("USERPROFILE", self.home);
            try env.put("LOCALAPPDATA", self.home);
            try env.put("APPDATA", self.home);
            try env.put("TEMP", self.home);
            try env.put("TMP", self.home);
        }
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

/// The Anthropic Messages stream of one text answer.
fn textSse(comptime text: []const u8) []const u8 {
    return "event: message_start\n" ++
        "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"model\":\"claude-sonnet-4-5\",\"usage\":{\"input_tokens\":3,\"output_tokens\":1}}}\n\n" ++
        "event: content_block_delta\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"" ++ text ++ "\"}}\n\n" ++
        "event: message_delta\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
        "event: message_stop\n" ++
        "data: {\"type\":\"message_stop\"}\n\n";
}

/// The Anthropic Messages stream of one tool call: the `agent` tool, with
/// the task the child agent works on.
const agent_call_sse =
    "event: message_start\n" ++
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"model\":\"claude-sonnet-4-5\",\"usage\":{\"input_tokens\":3,\"output_tokens\":1}}}\n\n" ++
    "event: content_block_start\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_1\",\"name\":\"agent\",\"input\":{}}}\n\n" ++
    "event: content_block_delta\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"agent_id\\\":\\\"worker\\\",\\\"prompt\\\":\\\"the child task\\\"}\"}}\n\n" ++
    "event: content_block_stop\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "event: message_delta\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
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

test "P20C the real binary starts a child agent and the answer comes back" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try Fixture.init(alloc, &tmp);
    defer fixture.deinit();

    // Three answers: the tool call of the parent, the answer of the child,
    // and the last turn of the parent.
    var server = try http_mock.Server.initSeqOwned(alloc, &.{
        sseResponse(agent_call_sse),
        sseResponse(textSse("pong")),
        sseResponse(textSse("the parent is done")),
    });
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "");
    defer alloc.free(url);
    try fixture.writeModels(url);

    const thr = try server.spawn();
    var run = try fixture.run(&.{ "-p", "start a child agent", "--provider", "anthropic", "--model", "claude-sonnet-4-5" });
    defer run.deinit(alloc);
    try server.join(thr);

    // The parent asked the provider, the child asked the provider, and the
    // parent asked again with the answer of the child.
    try std.testing.expectEqual(@as(usize, 3), server.requestCount());
    // The child's own request carries the task the parent gave it: the child
    // ran a turn of its own.
    try std.testing.expect(std.mem.indexOf(u8, server.request(1), "the child task") != null);
    // The answer of the child is in the second request of the parent.
    try std.testing.expect(std.mem.indexOf(u8, server.request(2), "pong") != null);
    // The run ends with the text of the provider.
    try std.testing.expectEqual(@as(u8, 0), run.code);
    try std.testing.expect(std.mem.indexOf(u8, run.stdout, "the parent is done") != null);
}

test "P20C the child answers the handshake and honours a cancel" {
    const alloc = std.testing.allocator;

    // The hash of the policy of this run: the child checks it against the
    // policy it loads itself, and refuses to work when they differ.
    var env = try config.Env.fromProcess(alloc);
    defer env.deinit(alloc);
    const cwd = try iog.cwdAlloc(alloc);
    defer alloc.free(cwd);
    const resolved = try core.policy.loadResolved(alloc, cwd, env.home);
    defer core.policy.deinitResolved(alloc, resolved);

    const exe = try iog.realpathAlloc(alloc, iog.cwd(), build_options.pz_bin_path);
    defer alloc.free(exe);
    var child = try core.agent.ChildProc.spawnAgentAt(alloc, exe, "worker", resolved.hash_hex[0..]);
    defer child.deinit();

    // The handshake: the child answers with its own hello, and the policy
    // hash it carries is the one the parent named.
    const hello = try child.connect();
    try std.testing.expectEqualStrings("worker", hello.agent_id);
    try std.testing.expectEqualStrings(resolved.hash_hex[0..], hello.policy_hash);

    // Keep the provider local and pending until cancellation. Advancing
    // just the parent's stub sends no request, so the child must ignore a
    // cancel for that unknown ID.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var server = try (try iog.net.parseIp("127.0.0.1", 0)).listen(iog.get(), .{ .reuse_address = true });
    defer server.deinit(iog.get());
    const profile = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(profile);
    const models = try std.fmt.allocPrint(
        alloc,
        "{{\"providers\":{{\"acme\":{{\"baseUrl\":\"http://127.0.0.1:{d}/v1\",\"api\":\"openai-completions\",\"apiKey\":\"test\"," ++
            "\"models\":[{{\"id\":\"m\",\"contextWindow\":32000,\"maxTokens\":4096}}]}}}}}}",
        .{server.socket.address.getPort()},
    );
    defer alloc.free(models);
    try iog.writeFile(tmp.dir, "models.json", models);
    const frame = try child.stub.run(.{
        .id = "subagent-0",
        .prompt = "the child task",
        .model = "acme/m",
        .pi_profile = profile,
    });
    const line = try core.agent.encodeLineAlloc(alloc, frame);
    defer alloc.free(line);
    try child.stdin_file.writeStreamingAll(iog.get(), line);
    const done = try child.cancelReq();
    try std.testing.expectEqualStrings("subagent-0", done.id);
    try std.testing.expectEqual(core.agent.Stop.canceled, done.stop);
}
