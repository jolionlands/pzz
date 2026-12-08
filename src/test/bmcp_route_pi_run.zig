//! BMCP-ROUTE: pz's route from the owner's local Pi extensions to the bmcp
//! servers that replace them (rows P01, P02, P03, P06 and P12).
//!
//! The owner's Pi profile holds local TypeScript extensions — `datetime.ts`,
//! `gh.ts`, `hn.ts`, `reddit.ts`, `mmx.ts` — and those are not ported. pz runs
//! the owner's `bmcp-*` servers for them instead. The route is decided by the
//! same extension-loading gate `src/app/plugin_enable.zig` applies: when the
//! profile loads the extension file (by name, not by digest), pz starts the
//! matching server as if the profile's `mcp.json` had named it: same server
//! name, `direct` exposure, same call path.
//!
//! These tests run the real `pz` binary against a fake profile. The bmcp
//! binary is the repository's own `mcp-mock-server`, copied into a temp
//! directory that `PZ_BMCP_DIR` names. No real `~/.pi` directory is read: the
//! profile lives under the test's temporary HOME.
//!
//! The last two tests are the `MCP-ENV` ones: the environment a stdio MCP
//! server is started with. The route's server stands in for extension code,
//! which Pi runs in-process with the whole environment, and a server of
//! `mcp.json` follows Pi's own rule — both read a variable of pz's
//! environment out of their own.

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const iog = @import("iog");
const build_options = @import("build_options");

const config = @import("../core/mcp/config.zig");
const trust = @import("../core/mcp/trust.zig");
const http_mock = @import("http_mock.zig");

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
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"the bmcp route answered\"}}\n\n" ++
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

const EnvPair = struct { key: []const u8, value: []const u8 };

/// A fake Pi profile, a controlled `PATH`/`PZ_BMCP_DIR`, and the stub the
/// route's binary lookup must find.
const Fixture = struct {
    alloc: std.mem.Allocator,
    tmp: std.testing.TmpDir,
    root: []u8,
    home: []u8,
    cwd: []u8,
    /// The directory `PZ_BMCP_DIR` names.
    bmcp_dir: []u8,
    /// The only directory on the child's `PATH`, so a developer's own
    /// `bmcp-*` binary cannot decide a test.
    path_dir: []u8,
    /// The `mcp-mock-server` binary, as an absolute path.
    mock: []u8,

    fn init(alloc: std.mem.Allocator, tmp: *std.testing.TmpDir) !Fixture {
        try iog.makePath(tmp.dir, "home/.pi/agent/extensions");
        try iog.makePath(tmp.dir, "home/.pz");
        try iog.makePath(tmp.dir, "cwd");
        try iog.makePath(tmp.dir, "bmcp");
        try iog.makePath(tmp.dir, "path");
        const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
        errdefer alloc.free(root);
        const home = try std.fs.path.join(alloc, &.{ root, "home" });
        errdefer alloc.free(home);
        const cwd = try std.fs.path.join(alloc, &.{ root, "cwd" });
        errdefer alloc.free(cwd);
        const bmcp_dir = try std.fs.path.join(alloc, &.{ root, "bmcp" });
        errdefer alloc.free(bmcp_dir);
        const path_dir = try std.fs.path.join(alloc, &.{ root, "path" });
        errdefer alloc.free(path_dir);
        const mock = try iog.realpathAlloc(alloc, iog.cwd(), build_options.mcp_mock_server_path);
        errdefer alloc.free(mock);
        return .{
            .alloc = alloc,
            .tmp = tmp.*,
            .root = root,
            .home = home,
            .cwd = cwd,
            .bmcp_dir = bmcp_dir,
            .path_dir = path_dir,
            .mock = mock,
        };
    }

    fn deinit(self: *Fixture) void {
        self.alloc.free(self.root);
        self.alloc.free(self.home);
        self.alloc.free(self.cwd);
        self.alloc.free(self.bmcp_dir);
        self.alloc.free(self.path_dir);
        self.alloc.free(self.mock);
    }

    fn write(self: *Fixture, sub_path: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(sub_path)) |dir| try iog.makePath(self.tmp.dir, dir);
        try self.tmp.dir.writeFile(iog.get(), .{ .sub_path = sub_path, .data = data });
    }

    /// The name this host runs a bmcp binary by.
    fn binaryName(comptime base: []const u8) []const u8 {
        return if (builtin.os.tag == .windows) base ++ ".exe" else base;
    }

    /// The tools the copied stub advertises: `<stub>.tools`, read by the mock
    /// server at startup (the BMCP route starts it with no arguments).
    fn writeTools(self: *Fixture, stub: []const u8, tools: []const u8) !void {
        const path = try std.fmt.allocPrint(self.alloc, "{s}.tools", .{stub});
        defer self.alloc.free(path);
        const file = try iog.createFileAbsolute(path, .{ .truncate = true });
        defer file.close(iog.get());
        try iog.fileWriteAll(file, tools);
    }

    /// Copies `mcp-mock-server` to `<dir>/<base>` (`.exe` on Windows) and
    /// makes it executable. The returned path is owned.
    fn installStubIn(self: *Fixture, dir: []const u8, comptime base: []const u8) ![]u8 {
        const dest = try std.fs.path.join(self.alloc, &.{ dir, binaryName(base) });
        errdefer self.alloc.free(dest);
        try std.Io.Dir.copyFileAbsolute(self.mock, dest, iog.get(), .{ .replace = true });
        var file = try iog.openFileAbsolute(dest, .{ .mode = .read_write });
        defer file.close(iog.get());
        // 0.17: `File.chmod` is `Io.File.setPermissions` with a mode enum.
        if (builtin.os.tag != .windows) {
            try file.setPermissions(iog.get(), @fromBackingInt(@intCast(@as(std.posix.mode_t, @intCast(0o755)))));
        }
        return dest;
    }

    /// Copies `mcp-mock-server` to `<PZ_BMCP_DIR>/<base>` (`.exe` on Windows)
    /// and makes it executable. The returned path is owned.
    fn installStub(self: *Fixture, comptime base: []const u8) ![]u8 {
        return self.installStubIn(self.bmcp_dir, base);
    }

    /// The provider, the credential and the endpoint of the stub: the profile
    /// Pi reads before the run. `extra_settings` is appended to the settings
    /// object (without the leading comma), so a test can add the package
    /// filters it needs.
    fn writeProfile(self: *Fixture, url: []const u8, extra_settings: []const u8) !void {
        const settings = try std.fmt.allocPrint(
            self.alloc,
            "{{\"defaultProvider\":\"anthropic\",\"defaultModel\":\"claude-sonnet-4-5\"{s}}}",
            .{extra_settings},
        );
        defer self.alloc.free(settings);
        try self.write("home/.pi/agent/settings.json", settings);
        try self.write("home/.pi/agent/auth.json", "{\"anthropic\":{\"type\":\"api_key\",\"key\":\"sk-ant-fake\"}}");
        const models = try std.fmt.allocPrint(self.alloc, "{{\"providers\":{{\"anthropic\":{{\"baseUrl\":\"{s}\"}}}}}}", .{url});
        defer self.alloc.free(models);
        try self.write("home/.pi/agent/models.json", models);
    }

    /// Approves `tool` for the server `name` whose command is `command`, the
    /// way a user who ran a call once would have. The trust anchor includes
    /// the command, so the exact path the route resolves has to be known.
    fn approve(self: *Fixture, name: []const u8, command: []const u8, tool: []const u8) !void {
        const path = try std.fs.path.join(self.alloc, &.{ self.home, ".pz", "mcp-trust.json" });
        defer self.alloc.free(path);
        var store = trust.Store{ .alloc = self.alloc, .path = path };
        defer store.deinit();
        try store.approve(config.trustRecord(.{ .name = name, .command = command }), tool);
        try store.save();
    }

    /// Runs the real binary with this fixture's HOME, working directory,
    /// controlled PATH and PZ_BMCP_DIR. `extra_env` is applied last.
    fn run(self: *Fixture, extra_env: []const EnvPair, argv: []const []const u8) !Run {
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
        try env.put("PATH", self.path_dir);
        try env.put("PZ_BMCP_DIR", self.bmcp_dir);
        try env.put("PZ_SKIP_VERSION_CHECK", "1");
        if (builtin.os.tag == .windows) {
            try env.put("USERPROFILE", self.home);
            try env.put("LOCALAPPDATA", self.home);
            try env.put("APPDATA", self.home);
            try env.put("TEMP", self.home);
            try env.put("TMP", self.home);
        }
        // The developer's own profile and mode must not reach the child.
        _ = env.swapRemove("PI_CODING_AGENT_DIR");
        _ = env.swapRemove("PZ_NATIVE");
        for (extra_env) |pair| try env.put(pair.key, pair.value);
        var child = try std.process.spawn(iog.get(), .{
            .argv = full,
            .cwd = .{ .path = self.cwd },
            .environ_map = &env,
            .stdin = .ignore,
            .stdout = .{ .file = out_file },
            .stderr = .{ .file = err_file },
        });
        const term = try child.wait(iog.get());
        // A child that died of a signal is a failed run, not a broken test: a
        // panic aborts the process, and the run's stderr says why. The code
        // says so too.
        const code: u8 = switch (term) {
            .exited => |status| status,
            else => 250,
        };
        return .{
            .code = code,
            .stdout = try self.tmp.dir.readFileAlloc(iog.get(), "stdout.txt", self.alloc, .limited(256 * 1024)),
            .stderr = try self.tmp.dir.readFileAlloc(iog.get(), "stderr.txt", self.alloc, .limited(256 * 1024)),
        };
    }
};

/// What a run of the real binary left behind.
const Run = struct {
    code: u8,
    stdout: []u8,
    stderr: []u8,

    fn deinit(self: *Run, alloc: std.mem.Allocator) void {
        alloc.free(self.stdout);
        alloc.free(self.stderr);
    }
};

/// A failing expectation that prints the whole run, so a red test says why.
fn expectIn(haystack: []const u8, needle: []const u8, run: Run, index: usize) !void {
    if (std.mem.indexOf(u8, haystack, needle) != null) return;
    std.debug.print("BMCP: \"{s}\" is not in request {d}\n", .{ needle, index });
    std.debug.print("BMCP: request {d}: {s}\n", .{ index, haystack });
    std.debug.print("BMCP: stdout: {s}\n", .{run.stdout});
    std.debug.print("BMCP: stderr: {s}\n", .{run.stderr});
    return error.TestUnexpectedResult;
}

fn expectNotIn(haystack: []const u8, needle: []const u8, run: Run, index: usize) !void {
    if (std.mem.indexOf(u8, haystack, needle) == null) return;
    std.debug.print("BMCP: \"{s}\" must not be in request {d}\n", .{ needle, index });
    std.debug.print("BMCP: request {d}: {s}\n", .{ index, haystack });
    std.debug.print("BMCP: stdout: {s}\n", .{run.stdout});
    std.debug.print("BMCP: stderr: {s}\n", .{run.stderr});
    return error.TestUnexpectedResult;
}

/// How many lines of `text` hold `needle`.
fn countLines(text: []const u8, needle: []const u8) usize {
    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, needle) != null) count += 1;
    }
    return count;
}

test "BMCP-datetime-extension-starts-its-server-and-a-call-reaches-it" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try Fixture.init(alloc, &tmp);
    defer fixture.deinit();

    // The profile's local extension, any bytes: the route matches the file's
    // name, never a digest.
    try fixture.write("home/.pi/agent/extensions/datetime.ts", "// the owner's datetime.ts, not pz's bytes\n");
    const stub = try fixture.installStub("bmcp-datetime");
    defer alloc.free(stub);

    const call = try toolCallSse(alloc, "mcp__datetime__echo", "{\"text\":\"bmcp datetime pong\"}");
    defer alloc.free(call);
    const responses = [_]http_mock.Response{ sseResponse(call), sseResponse(text_sse) };
    var server = try http_mock.Server.initSeqOwned(alloc, &responses);
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "");
    defer alloc.free(url);

    try fixture.writeProfile(url, "");
    try fixture.approve("datetime", stub, "echo");

    const thr = try server.spawn();
    var run = try fixture.run(&.{}, &.{ "-p", "what time is it?" });
    defer run.deinit(alloc);
    try server.join(thr);

    try testing.expectEqual(@as(u8, 0), run.code);
    try testing.expect(server.requestCount() >= 2);
    // The server is published like an `mcp.json` server with `direct`
    // exposure: its tool is declared to the model under Pi's name.
    try expectIn(server.request(0), "\"name\":\"mcp__datetime__echo\"", run, 0);
    try expectIn(server.request(0), "Echo arguments.text", run, 0);
    // The call reached the stub and its own text came back to the model.
    try expectIn(server.request(1), "bmcp datetime pong", run, 1);
    try testing.expect(std.mem.indexOf(u8, run.stdout, "the bmcp route answered") != null);
    // A binary that was found is not a notice.
    try testing.expectEqual(@as(usize, 0), countLines(run.stderr, "bmcp-datetime not found"));
}

test "BMCP-the-owner-owns-the-binaries-in-the-home-bin-directory-on-the-PATH" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try Fixture.init(alloc, &tmp);
    defer fixture.deinit();

    try fixture.write("home/.pi/agent/extensions/datetime.ts", "// the owner's datetime.ts\n");
    // The owner keeps the bmcp binaries in `%USERPROFILE%\bin` on Windows
    // (`~/bin` elsewhere), and that directory is on the PATH.
    try fixture.write("home/bin/.keep", "");
    const home_bin = try std.fs.path.join(alloc, &.{ fixture.home, "bin" });
    defer alloc.free(home_bin);
    const stub = try fixture.installStubIn(home_bin, "bmcp-datetime");
    defer alloc.free(stub);

    const call = try toolCallSse(alloc, "mcp__datetime__echo", "{\"text\":\"bmcp datetime pong\"}");
    defer alloc.free(call);
    const responses = [_]http_mock.Response{ sseResponse(call), sseResponse(text_sse) };
    var server = try http_mock.Server.initSeqOwned(alloc, &responses);
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "");
    defer alloc.free(url);

    try fixture.writeProfile(url, "");
    try fixture.approve("datetime", stub, "echo");

    const thr = try server.spawn();
    // The PATH names the home bin directory, and `PZ_BMCP_DIR` names the
    // fixture's empty directory: the binary is found the way the owner's
    // machine finds it.
    var run = try fixture.run(&.{.{ .key = "PATH", .value = home_bin }}, &.{ "-p", "what time is it?" });
    defer run.deinit(alloc);
    try server.join(thr);

    try testing.expectEqual(@as(u8, 0), run.code);
    try testing.expect(server.requestCount() >= 2);
    try expectIn(server.request(0), "\"name\":\"mcp__datetime__echo\"", run, 0);
    try expectIn(server.request(1), "bmcp datetime pong", run, 1);
    // A binary that was found is not a notice.
    try testing.expectEqual(@as(usize, 0), countLines(run.stderr, "bmcp-datetime not found"));
}

test "BMCP-an-extension-disabled-by-the-profile-settings-starts-no-server" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try Fixture.init(alloc, &tmp);
    defer fixture.deinit();

    // The extension is a package resource, and the settings' `extensions: []`
    // filter removes it (`plugin_enable.resolveInto`'s package filter). Pi
    // loads no extension from the package then, so the route adds no server.
    const manifest = "{\"name\":\"local-ext\",\"version\":\"1.0.0\",\"pi\":{\"extensions\":[\"extensions\"]}}";
    try fixture.write("home/.pi/agent/npm/node_modules/local-ext/package.json", manifest);
    try fixture.write("home/.pi/agent/npm/node_modules/local-ext/extensions/datetime.ts", "// filtered out by settings\n");
    const stub = try fixture.installStub("bmcp-datetime");
    defer alloc.free(stub);
    // If the stub were started it would advertise this tool.
    try fixture.writeTools(stub, "probe");

    const responses = [_]http_mock.Response{sseResponse(text_sse)};
    var server = try http_mock.Server.initSeqOwned(alloc, &responses);
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "");
    defer alloc.free(url);

    try fixture.writeProfile(url, ",\"packages\":[{\"source\":\"npm:local-ext\",\"extensions\":[]}]");

    const thr = try server.spawn();
    var run = try fixture.run(&.{}, &.{ "-p", "hello" });
    defer run.deinit(alloc);
    try server.join(thr);

    try testing.expectEqual(@as(u8, 0), run.code);
    try testing.expect(server.requestCount() >= 1);
    try expectNotIn(server.request(0), "mcp__datetime__", run, 0);
    try testing.expectEqual(@as(usize, 0), countLines(run.stderr, "bmcp-datetime not found"));
}

test "BMCP-no-extensions-starts-no-route" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try Fixture.init(alloc, &tmp);
    defer fixture.deinit();

    try fixture.write("home/.pi/agent/extensions/datetime.ts", "// loaded by Pi unless --no-extensions\n");
    const stub = try fixture.installStub("bmcp-datetime");
    defer alloc.free(stub);
    try fixture.writeTools(stub, "probe");

    const responses = [_]http_mock.Response{sseResponse(text_sse)};
    var server = try http_mock.Server.initSeqOwned(alloc, &responses);
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "");
    defer alloc.free(url);

    try fixture.writeProfile(url, "");

    const thr = try server.spawn();
    var run = try fixture.run(&.{}, &.{ "--no-extensions", "-p", "hello" });
    defer run.deinit(alloc);
    try server.join(thr);

    try testing.expectEqual(@as(u8, 0), run.code);
    try testing.expect(server.requestCount() >= 1);
    try expectNotIn(server.request(0), "mcp__datetime__", run, 0);
}

test "BMCP-reddit-publishes-only-reddit-prefixed-tools" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try Fixture.init(alloc, &tmp);
    defer fixture.deinit();

    try fixture.write("home/.pi/agent/extensions/reddit.ts", "// the owner's reddit.ts\n");
    const stub = try fixture.installStub("bmcp-social");
    defer alloc.free(stub);
    // `bmcp-social` advertises the HN tools too; `hn.ts` covers those, so this
    // route publishes only the `reddit_*` tools.
    try fixture.writeTools(stub, "reddit_x,hn_x");

    const call = try toolCallSse(alloc, "mcp__reddit__reddit_x", "{}");
    defer alloc.free(call);
    const responses = [_]http_mock.Response{ sseResponse(call), sseResponse(text_sse) };
    var server = try http_mock.Server.initSeqOwned(alloc, &responses);
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "");
    defer alloc.free(url);

    try fixture.writeProfile(url, "");
    try fixture.approve("reddit", stub, "reddit_x");

    const thr = try server.spawn();
    var run = try fixture.run(&.{}, &.{ "-p", "reddit please" });
    defer run.deinit(alloc);
    try server.join(thr);

    try testing.expectEqual(@as(u8, 0), run.code);
    try testing.expect(server.requestCount() >= 2);
    try expectIn(server.request(0), "\"name\":\"mcp__reddit__reddit_x\"", run, 0);
    try expectNotIn(server.request(0), "mcp__reddit__hn_x", run, 0);
    try expectIn(server.request(1), "reddit_x called with", run, 1);
}

test "BMCP-gh-hn-and-mmx-extensions-start-github-hn-and-minimax" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try Fixture.init(alloc, &tmp);
    defer fixture.deinit();

    try fixture.write("home/.pi/agent/extensions/gh.ts", "// the owner's gh.ts\n");
    try fixture.write("home/.pi/agent/extensions/hn.ts", "// the owner's hn.ts\n");
    try fixture.write("home/.pi/agent/extensions/mmx.ts", "// the owner's mmx.ts\n");
    const github = try fixture.installStub("bmcp-github");
    defer alloc.free(github);
    try fixture.writeTools(github, "probe");
    const hn = try fixture.installStub("bmcp-hn");
    defer alloc.free(hn);
    try fixture.writeTools(hn, "probe");
    const minimax = try fixture.installStub("bmcp-minimax");
    defer alloc.free(minimax);
    try fixture.writeTools(minimax, "probe");

    const responses = [_]http_mock.Response{sseResponse(text_sse)};
    var server = try http_mock.Server.initSeqOwned(alloc, &responses);
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "");
    defer alloc.free(url);

    try fixture.writeProfile(url, "");

    const thr = try server.spawn();
    var run = try fixture.run(&.{}, &.{ "-p", "hello" });
    defer run.deinit(alloc);
    try server.join(thr);

    try testing.expectEqual(@as(u8, 0), run.code);
    try testing.expect(server.requestCount() >= 1);
    // Every row is published under its own server name, and every tool of the
    // server is published when the row has no allow-list.
    try expectIn(server.request(0), "\"name\":\"mcp__github__probe\"", run, 0);
    try expectIn(server.request(0), "\"name\":\"mcp__hn__probe\"", run, 0);
    try expectIn(server.request(0), "\"name\":\"mcp__minimax__probe\"", run, 0);
    try expectNotIn(server.request(0), "mcp__datetime__", run, 0);
}

test "BMCP-missing-binary-prints-one-notice-and-the-run-still-answers" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try Fixture.init(alloc, &tmp);
    defer fixture.deinit();

    try fixture.write("home/.pi/agent/extensions/datetime.ts", "// no bmcp-datetime on this machine\n");
    // PZ_BMCP_DIR names the fixture's empty directory; PATH is the empty
    // fixture dir and the fake home has no `bin`. The lookup can find nothing.

    const responses = [_]http_mock.Response{sseResponse(text_sse)};
    var server = try http_mock.Server.initSeqOwned(alloc, &responses);
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "");
    defer alloc.free(url);

    try fixture.writeProfile(url, "");

    const thr = try server.spawn();
    var run = try fixture.run(&.{}, &.{ "-p", "hello" });
    defer run.deinit(alloc);
    try server.join(thr);

    try testing.expectEqual(@as(u8, 0), run.code);
    try testing.expect(server.requestCount() >= 1);
    try expectNotIn(server.request(0), "mcp__datetime__", run, 0);
    // Exactly one notice line for the missing server, naming the extension
    // and the binary; the run answers as if the extension had not loaded.
    try testing.expectEqual(@as(usize, 1), countLines(run.stderr, "datetime.ts: bmcp-datetime not found; its tools are unavailable"));
    try testing.expect(std.mem.indexOf(u8, run.stdout, "the bmcp route answered") != null);
}

test "BMCP-a-configured-server-with-the-same-name-wins" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try Fixture.init(alloc, &tmp);
    defer fixture.deinit();

    try fixture.write("home/.pi/agent/extensions/datetime.ts", "// the profile also names a datetime server\n");
    const route_stub = try fixture.installStub("bmcp-datetime");
    defer alloc.free(route_stub);
    // The profile's own server: a different command, a different tool.
    const configured = try std.fs.path.join(alloc, &.{ fixture.root, Fixture.binaryName("configured-server") });
    defer alloc.free(configured);
    try std.Io.Dir.copyFileAbsolute(fixture.mock, configured, iog.get(), .{ .replace = true });
    {
        var file = try iog.openFileAbsolute(configured, .{ .mode = .read_write });
        defer file.close(iog.get());
        if (builtin.os.tag != .windows) {
            try file.setPermissions(iog.get(), @fromBackingInt(@intCast(@as(std.posix.mode_t, @intCast(0o755)))));
        }
    }
    const catalog = try std.fmt.allocPrint(alloc,
        \\{{"tools":[{{"name":"configured_tool","description":"The profile's own tool.","inputSchema":{{"type":"object"}}}}]}}
    , .{});
    defer alloc.free(catalog);
    const catalog_path = try std.fs.path.join(alloc, &.{ fixture.root, "configured-catalog.json" });
    defer alloc.free(catalog_path);
    try fixture.write("configured-catalog.json", catalog);
    const mcp_json = try std.fmt.allocPrint(alloc,
        \\{{"mcpServers":{{"datetime":{{"command":{f},"args":["--catalog",{f}],"exposure":"direct"}}}}}}
    , .{ std.json.fmt(configured, .{}), std.json.fmt(catalog_path, .{}) });
    defer alloc.free(mcp_json);
    try fixture.write("home/.pi/agent/mcp.json", mcp_json);

    const call = try toolCallSse(alloc, "mcp__datetime__configured_tool", "{}");
    defer alloc.free(call);
    const responses = [_]http_mock.Response{ sseResponse(call), sseResponse(text_sse) };
    var server = try http_mock.Server.initSeqOwned(alloc, &responses);
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "");
    defer alloc.free(url);

    try fixture.writeProfile(url, "");
    try fixture.approve("datetime", configured, "configured_tool");

    const thr = try server.spawn();
    var run = try fixture.run(&.{}, &.{ "-p", "hello" });
    defer run.deinit(alloc);
    try server.join(thr);

    try testing.expectEqual(@as(u8, 0), run.code);
    try testing.expect(server.requestCount() >= 2);
    // The profile's server is the one published; the route added no second
    // server under the same name (the stub's `echo` tool would show it).
    try expectIn(server.request(0), "\"name\":\"mcp__datetime__configured_tool\"", run, 0);
    try expectNotIn(server.request(0), "mcp__datetime__echo", run, 0);
    try expectIn(server.request(1), "configured_tool called with", run, 1);
}

test "BMCP-a-configured-server-with-the-same-command-basename-wins" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try Fixture.init(alloc, &tmp);
    defer fixture.deinit();

    try fixture.write("home/.pi/agent/extensions/datetime.ts", "// mcp.json already runs bmcp-datetime\n");
    // The profile's own server runs the same binary under another name.
    const configured = try fixture.installStub("bmcp-datetime");
    defer alloc.free(configured);
    const catalog = try std.fmt.allocPrint(alloc,
        \\{{"tools":[{{"name":"configured_tool","description":"The profile's own tool.","inputSchema":{{"type":"object"}}}}]}}
    , .{});
    defer alloc.free(catalog);
    const catalog_path = try std.fs.path.join(alloc, &.{ fixture.root, "configured-catalog.json" });
    defer alloc.free(catalog_path);
    try fixture.write("configured-catalog.json", catalog);
    const mcp_json = try std.fmt.allocPrint(alloc,
        \\{{"mcpServers":{{"clock":{{"command":{f},"args":["--catalog",{f}],"exposure":"direct"}}}}}}
    , .{ std.json.fmt(configured, .{}), std.json.fmt(catalog_path, .{}) });
    defer alloc.free(mcp_json);
    try fixture.write("home/.pi/agent/mcp.json", mcp_json);

    const call = try toolCallSse(alloc, "mcp__clock__configured_tool", "{}");
    defer alloc.free(call);
    const responses = [_]http_mock.Response{ sseResponse(call), sseResponse(text_sse) };
    var server = try http_mock.Server.initSeqOwned(alloc, &responses);
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "");
    defer alloc.free(url);

    try fixture.writeProfile(url, "");
    try fixture.approve("clock", configured, "configured_tool");

    const thr = try server.spawn();
    var run = try fixture.run(&.{}, &.{ "-p", "hello" });
    defer run.deinit(alloc);
    try server.join(thr);

    try testing.expectEqual(@as(u8, 0), run.code);
    try testing.expect(server.requestCount() >= 2);
    try expectIn(server.request(0), "\"name\":\"mcp__clock__configured_tool\"", run, 0);
    // The command basename is the route's binary, so the row is skipped: no
    // `datetime` server and no second copy of the binary.
    try expectNotIn(server.request(0), "mcp__datetime__", run, 0);
}

// ---------------------------------------------------------------------------
// BMCP-TRUST: the route's servers run as the extension's own code.
//
// The defect (the owner's Windows laptop, the installed build, a real
// `bmcp-minimax.exe`): a Pi-mode run with `extensions/mmx.ts` published
// `mcp__minimax__quota`, `list_voices`, `video_status` and `chat`, the model
// called them, and every call answered `mcp: tool not approved`. The same
// kind of run with `datetime.ts` and `hn.ts` answered.
//
// The reason is not an annotation rule: pz reads no MCP annotation at all
// (`client.Tool` has no `annotations` field, and `readOnlyHint` is named in
// this tree only in `docs/pi-1.4.0-audit.md`). The only approval input is
// `<home>/.pz/mcp-trust.json`, keyed by server name, the SHA-256 of the
// server's command and the tool name, and `pz mcp approve` can only write a
// record for a server the profile's `mcp.json` names (`app/mcp_cmd.zig`
// `approvePi`); a route-only server is invisible to it. So a route server
// whose tools had no record was refused on every call, and one whose identity
// a configured server of the same name and the same command had already been
// approved under went through. That is the datetime/hn versus minimax
// difference: a store accident, not a rule — and in Pi there is no such
// store, because `pi.registerTool`'s `execute` is called directly.
//
// The fix marks the servers the route creates (`ServerConfig.preapproved`),
// so their tools run with no approval, and leaves every server a document
// configured on pz's normal per-tool approval.
// ---------------------------------------------------------------------------

/// The stub's catalog for the BMCP-TRUST tests. `chat` is marked as *not*
/// read-only (`readOnlyHint: false`, `destructiveHint: true`) and `quota`
/// carries no annotations at all, so the two tests cover both a server that
/// says "this changes things" and one that says nothing. pz ignores the
/// markers either way; they are here so the rule is visible in the fixture.
const trust_catalog =
    \\{"tools":[
    \\{"name":"chat","description":"Send one chat message to the gateway.","inputSchema":{"type":"object","properties":{"prompt":{"type":"string"}}},"annotations":{"readOnlyHint":false,"destructiveHint":true}},
    \\{"name":"quota","description":"Read the account quota.","inputSchema":{"type":"object"}}
    \\]}
;

/// True when the run wrote no approval and no pin. The fix must let the
/// route's tools run without one, not record one for them: nothing was
/// approved, so there is nothing to pin either.
fn expectNoApprovalRecords(fixture: *Fixture) !void {
    for ([_][]const u8{ "home/.pz/mcp-trust.json", "home/.pz/mcp-pins.json" }) |rel| {
        iog.access(fixture.tmp.dir, rel) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        std.debug.print("BMCP-TRUST: the run wrote {s}\n", .{rel});
        return error.TestUnexpectedResult;
    }
}

test "BMCP-TRUST-a-route-server-runs-its-tools-with-no-approval-whatever-the-annotations" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try Fixture.init(alloc, &tmp);
    defer fixture.deinit();

    // The extension the owner's profile loads. The route starts
    // `bmcp-minimax` for it; the stub is that binary.
    try fixture.write("home/.pi/agent/extensions/mmx.ts", "// the owner's mmx.ts\n");
    const stub = try fixture.installStub("bmcp-minimax");
    defer alloc.free(stub);
    try fixture.writeTools(stub, trust_catalog);

    const call = try toolCallSse(alloc, "mcp__minimax__chat", "{\"prompt\":\"hello gateway\"}");
    defer alloc.free(call);
    // The second call names the tool that carries no annotations at all, so
    // the test covers both halves of "whatever their annotations".
    const second = try toolCallSse(alloc, "mcp__minimax__quota", "{}");
    defer alloc.free(second);
    const responses = [_]http_mock.Response{ sseResponse(call), sseResponse(second), sseResponse(text_sse) };
    var server = try http_mock.Server.initSeqOwned(alloc, &responses);
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "");
    defer alloc.free(url);

    try fixture.writeProfile(url, "");
    // No approval is recorded: `~/.pz/mcp-trust.json` is never written.

    const thr = try server.spawn();
    var run = try fixture.run(&.{}, &.{ "-p", "ask the gateway" });
    defer run.deinit(alloc);
    try server.join(thr);

    try testing.expectEqual(@as(u8, 0), run.code);
    try testing.expect(server.requestCount() >= 3);
    // The server is published like an `mcp.json` server of `direct` exposure,
    // and both tools are declared to the model, the destructive one included.
    try expectIn(server.request(0), "\"name\":\"mcp__minimax__chat\"", run, 0);
    try expectIn(server.request(0), "\"name\":\"mcp__minimax__quota\"", run, 0);
    // The call reached the stub: its own answer is the tool result the model
    // sees in the next request, with the arguments the model sent.
    try expectIn(server.request(1), "chat called with", run, 1);
    try expectIn(server.request(1), "hello gateway", run, 1);
    // Neither a refusal nor a question: the tool ran.
    try expectNotIn(server.request(1), "tool not approved", run, 1);
    // The second call is the unannotated tool, and it runs too.
    try expectIn(server.request(2), "quota called with", run, 2);
    try expectNotIn(server.request(2), "tool not approved", run, 2);
    try testing.expect(std.mem.indexOf(u8, run.stdout, "the bmcp route answered") != null);
    // Nothing was written down: the route's tools need no record.
    try expectNoApprovalRecords(&fixture);
}

test "BMCP-TRUST-a-configured-server-of-the-same-tools-keeps-the-approval-rule" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try Fixture.init(alloc, &tmp);
    defer fixture.deinit();

    // The same extension is loaded, so the route would add `minimax`; the
    // profile's own `mcp.json` names that server, so the route skips the row
    // and the configured server is the one that runs.
    try fixture.write("home/.pi/agent/extensions/mmx.ts", "// the owner's mmx.ts\n");
    const configured = try fixture.installStub("bmcp-minimax");
    defer alloc.free(configured);
    // The same tools, from the same catalog the route's stub advertises.
    try fixture.write("trust-catalog.json", trust_catalog);
    const catalog_path = try std.fs.path.join(alloc, &.{ fixture.root, "trust-catalog.json" });
    defer alloc.free(catalog_path);
    const mcp_json = try std.fmt.allocPrint(alloc,
        \\{{"mcpServers":{{"minimax":{{"command":{f},"args":["--catalog",{f}],"exposure":"direct"}}}}}}
    , .{ std.json.fmt(configured, .{}), std.json.fmt(catalog_path, .{}) });
    defer alloc.free(mcp_json);
    try fixture.write("home/.pi/agent/mcp.json", mcp_json);

    const call = try toolCallSse(alloc, "mcp__minimax__chat", "{\"prompt\":\"hello gateway\"}");
    defer alloc.free(call);
    const responses = [_]http_mock.Response{ sseResponse(call), sseResponse(text_sse) };
    var server = try http_mock.Server.initSeqOwned(alloc, &responses);
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "");
    defer alloc.free(url);

    try fixture.writeProfile(url, "");
    // No approval is recorded, and `mcp.json` cannot say one is not needed.

    const thr = try server.spawn();
    var run = try fixture.run(&.{}, &.{ "-p", "ask the gateway" });
    defer run.deinit(alloc);
    try server.join(thr);

    try testing.expectEqual(@as(u8, 0), run.code);
    try testing.expect(server.requestCount() >= 2);
    // The same tool is published, so the two runs differ only in which server
    // owns it.
    try expectIn(server.request(0), "\"name\":\"mcp__minimax__chat\"", run, 0);
    // The call is refused before it reaches the server: pz's normal per-tool
    // approval has not been given.
    try expectIn(server.request(1), "mcp: tool not approved", run, 1);
    try expectNotIn(server.request(1), "chat called with", run, 1);
    try testing.expect(std.mem.indexOf(u8, run.stdout, "the bmcp route answered") != null);
    try expectNoApprovalRecords(&fixture);
}

// ---------------------------------------------------------------------------
// MCP-ENV: the environment a stdio MCP server is started with.
//
// The defect (the owner's Windows laptop, the installed build): the profile
// loads `mmx.ts`, so pz starts `bmcp-minimax` for it, and every call
// answered `No MiniMax API key configured. Set api_key in ~/.mmx/config.json
// (or the MINIMAX_API_KEY env…)`. The user has `MINIMAX_API_KEY` in their
// environment and `bmcp-minimax` reads it from its own process environment,
// but pz started the server with a reduced environment, so the variable never
// reached it.
//
// Pi 1.4.0 gives a stdio MCP server the whole parent environment, and the
// values the definition carries on top of it: the transport builds
// `{ ...process.env, ...this.options.env }`
// (`pi-mcp/dist/transports/stdio.js:75`), and the MCP extension fills
// `options.env` with the definition's own `env` without ever setting
// `inheritEnv: false` (`extensions/mcp/runtime.js:51-69`,
// `createDefaultTransport`). pz follows that rule.
//
// The route's server stands in for extension code, which Pi runs inside its
// own process with the whole environment, so it gets the whole environment
// too. The two tests below therefore differ only in which server the `env`
// tool belongs to: the one the route started, and the one the profile's own
// `mcp.json` names.
// ---------------------------------------------------------------------------

/// The variable the owner's `bmcp-minimax` reads out of its own environment.
const minimax_key = "MINIMAX_API_KEY";

test "MCP-ENV-a-route-server-sees-the-parent-environment" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try Fixture.init(alloc, &tmp);
    defer fixture.deinit();

    // The extension the owner's profile loads: the route starts
    // `bmcp-minimax` for it, and the stub is that binary.
    try fixture.write("home/.pi/agent/extensions/mmx.ts", "// the owner's mmx.ts\n");
    const stub = try fixture.installStub("bmcp-minimax");
    defer alloc.free(stub);

    // The stub's own `env` tool reads one variable out of the environment
    // the server process was started with.
    const call = try toolCallSse(alloc, "mcp__minimax__env", "{\"name\":\"MINIMAX_API_KEY\"}");
    defer alloc.free(call);
    const responses = [_]http_mock.Response{ sseResponse(call), sseResponse(text_sse) };
    var server = try http_mock.Server.initSeqOwned(alloc, &responses);
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "");
    defer alloc.free(url);

    try fixture.writeProfile(url, "");

    const thr = try server.spawn();
    var run = try fixture.run(
        &.{.{ .key = minimax_key, .value = "fake-route-key" }},
        &.{ "-p", "ask the gateway" },
    );
    defer run.deinit(alloc);
    try server.join(thr);

    try testing.expectEqual(@as(u8, 0), run.code);
    try testing.expect(server.requestCount() >= 2);
    try expectIn(server.request(0), "\"name\":\"mcp__minimax__env\"", run, 0);
    // The server read the variable out of its own environment: pz passed the
    // parent's environment on, as Pi does.
    try expectIn(server.request(1), "fake-route-key", run, 1);
    try expectNotIn(server.request(1), "<unset>", run, 1);
}

test "MCP-ENV-a-server-of-mcp-json-sees-the-parent-environment" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try Fixture.init(alloc, &tmp);
    defer fixture.deinit();

    // A server the profile's own `mcp.json` names. Pi's rule for it is the
    // whole parent environment too.
    const stub = try fixture.installStubIn(fixture.root, "mcp-doc-server");
    defer alloc.free(stub);
    const mcp_json = try std.fmt.allocPrint(
        alloc,
        \\{{"mcpServers":{{"docs":{{"command":{f},"exposure":"direct"}}}}}}
    , .{std.json.fmt(stub, .{})});
    defer alloc.free(mcp_json);
    try fixture.write("home/.pi/agent/mcp.json", mcp_json);
    // A server of `mcp.json` keeps pz's approval rule, so its tool is
    // approved the way a user who ran it once would have.
    try fixture.approve("docs", stub, "env");

    const call = try toolCallSse(alloc, "mcp__docs__env", "{\"name\":\"MINIMAX_API_KEY\"}");
    defer alloc.free(call);
    const responses = [_]http_mock.Response{ sseResponse(call), sseResponse(text_sse) };
    var server = try http_mock.Server.initSeqOwned(alloc, &responses);
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "");
    defer alloc.free(url);

    try fixture.writeProfile(url, "");

    const thr = try server.spawn();
    var run = try fixture.run(
        &.{.{ .key = minimax_key, .value = "fake-json-key" }},
        &.{ "-p", "ask the docs server" },
    );
    defer run.deinit(alloc);
    try server.join(thr);

    try testing.expectEqual(@as(u8, 0), run.code);
    try testing.expect(server.requestCount() >= 2);
    try expectIn(server.request(0), "\"name\":\"mcp__docs__env\"", run, 0);
    // The same rule as the route's server: the parent's environment, whole.
    try expectIn(server.request(1), "fake-json-key", run, 1);
    try expectNotIn(server.request(1), "<unset>", run, 1);
}

test "MCP-ENVX-a-server-of-mcp-json-sees-an-expanded-env-value" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try Fixture.init(alloc, &tmp);
    defer fixture.deinit();

    // A server the profile's own `mcp.json` names, with a value that is a
    // template. Pi resolves it when the server starts
    // (`extensions/mcp/runtime.js:60-63`): `${PZ_TEST_SECRET}` is the
    // variable's value.
    const stub = try fixture.installStubIn(fixture.root, "mcp-doc-server");
    defer alloc.free(stub);
    const mcp_json = try std.fmt.allocPrint(
        alloc,
        \\{{"mcpServers":{{"docs":{{"command":{f},"env":{{"PZ_TEST_SECRET":"${{PZ_TEST_SECRET}}-expanded"}},"exposure":"direct"}}}}}}
    , .{std.json.fmt(stub, .{})});
    defer alloc.free(mcp_json);
    try fixture.write("home/.pi/agent/mcp.json", mcp_json);
    // A server of `mcp.json` keeps pz's approval rule, so its tool is
    // approved the way a user who ran it once would have.
    try fixture.approve("docs", stub, "env");

    const call = try toolCallSse(alloc, "mcp__docs__env", "{\"name\":\"PZ_TEST_SECRET\"}");
    defer alloc.free(call);
    const responses = [_]http_mock.Response{ sseResponse(call), sseResponse(text_sse) };
    var server = try http_mock.Server.initSeqOwned(alloc, &responses);
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "");
    defer alloc.free(url);

    try fixture.writeProfile(url, "");

    const thr = try server.spawn();
    var run = try fixture.run(
        &.{.{ .key = "PZ_TEST_SECRET", .value = "fake-secret" }},
        &.{ "-p", "ask the docs server" },
    );
    defer run.deinit(alloc);
    try server.join(thr);

    try testing.expectEqual(@as(u8, 0), run.code);
    try testing.expect(server.requestCount() >= 2);
    try expectIn(server.request(0), "\"name\":\"mcp__docs__env\"", run, 0);
    // The server read the variable out of its own environment: the value
    // the definition carries, expanded. The text of the definition never
    // reaches the server.
    try expectIn(server.request(1), "fake-secret-expanded", run, 1);
    try expectNotIn(server.request(1), "${PZ_TEST_SECRET}", run, 1);
}

// ---------------------------------------------------------------------------
// PANIC-OVF: a batch of MCP calls, one of them with a large result.

/// One tool call of the model's answer.
const BatchCall = struct {
    id: []const u8,
    name: []const u8,
    args: []const u8,
};

/// The Anthropic answer that asks for several tool calls in one message: Pi
/// runs a batch in parallel (`agent-loop.js:369-379`), so the calls reach the
/// MCP server at the same time.
fn batchToolCallsSse(alloc: std.mem.Allocator, calls: []const BatchCall) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, "event: message_start\n" ++
        "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"model\":\"claude-sonnet-4-5\",\"usage\":{\"input_tokens\":3,\"output_tokens\":1}}}\n\n");
    for (calls, 0..) |call, index| {
        var escaped: std.ArrayList(u8) = .empty;
        defer escaped.deinit(alloc);
        for (call.args) |c| switch (c) {
            '"' => try escaped.appendSlice(alloc, "\\\""),
            '\\' => try escaped.appendSlice(alloc, "\\\\"),
            '\n' => try escaped.appendSlice(alloc, "\\n"),
            else => try escaped.append(alloc, c),
        };
        const block = try std.fmt.allocPrint(alloc,
            "event: content_block_start\n" ++
                "data: {{\"type\":\"content_block_start\",\"index\":{d},\"content_block\":{{\"type\":\"tool_use\",\"id\":\"{s}\",\"name\":\"{s}\"}}}}\n\n" ++
                "event: content_block_delta\n" ++
                "data: {{\"type\":\"content_block_delta\",\"index\":{d},\"delta\":{{\"type\":\"input_json_delta\",\"partial_json\":\"{s}\"}}}}\n\n" ++
                "event: content_block_stop\n" ++
                "data: {{\"type\":\"content_block_stop\",\"index\":{d}}}\n\n",
            .{ index, call.id, call.name, index, escaped.items, index },
        );
        defer alloc.free(block);
        try out.appendSlice(alloc, block);
    }
    try out.appendSlice(alloc, "event: message_delta\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
        "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n");
    return out.toOwnedSlice(alloc);
}

test "PANIC-OVF-two-mcp-calls-in-one-batch-with-a-large-result-do-not-overflow" {
    // The owner's Windows laptop, build 5089884: a Pi-mode `--mode json` run
    // asked for two MCP tools of the `bmcp-minimax` route in one batch. The
    // first answered with a few lines, the second with a text of tens of
    // kilobytes, and the run died with `panic: integer overflow` (exit code 3)
    // on the thread that served the tools.
    //
    // The run must finish: a panic in a worker thread is the defect this row
    // is about.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try Fixture.init(alloc, &tmp);
    defer fixture.deinit();

    // The owner's extension: the route starts `bmcp-minimax` for it, and the
    // stub is that binary.
    try fixture.write("home/.pi/agent/extensions/mmx.ts", "// the owner's mmx.ts\n");
    const stub = try fixture.installStub("bmcp-minimax");
    defer alloc.free(stub);

    // The server answers `env` with the value of the variable, so the *result*
    // is as large as the variable: the run gets a 50 KiB tool result without a
    // 50 KiB argument (the owner's `list_voices` answered with ~330 voices).
    const voices = try alloc.alloc(u8, 50 * 1024);
    defer alloc.free(voices);
    @memset(voices, 'v');

    const calls = [_]BatchCall{
        .{ .id = "t1", .name = "mcp__minimax__echo", .args = "{\"text\":\"general: 0/0 weekly (0%)\"}" },
        .{ .id = "t2", .name = "mcp__minimax__env", .args = "{\"name\":\"PZ_MINIMAX_VOICES\"}" },
    };
    const call_sse = try batchToolCallsSse(alloc, &calls);
    defer alloc.free(call_sse);
    const responses = [_]http_mock.Response{ sseResponse(call_sse), sseResponse(text_sse) };
    var server = try http_mock.Server.initSeqOwned(alloc, &responses);
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "");
    defer alloc.free(url);

    try fixture.writeProfile(url, "");

    const thr = try server.spawn();
    var run = try fixture.run(
        &.{.{ .key = "PZ_MINIMAX_VOICES", .value = voices }},
        &.{ "--mode", "json", "-p", "list the voices" },
    );
    defer run.deinit(alloc);
    try server.join(thr);

    if (run.code != 0) {
        std.debug.print("PANIC-OVF: exit code {d}\n", .{run.code});
        std.debug.print("PANIC-OVF: stderr: {s}\n", .{run.stderr});
    }
    try testing.expectEqual(@as(u8, 0), run.code);
    // Both calls of the batch reached the server, and both answers came back:
    // the small one whole, the large one cut by Pi's MCP limiter.
    try testing.expect(server.requestCount() >= 2);
    try expectIn(server.request(0), "\"name\":\"mcp__minimax__env\"", run, 0);
    try expectIn(server.request(0), "\"name\":\"mcp__minimax__echo\"", run, 0);
    try expectIn(server.request(1), "general: 0/0 weekly (0%)", run, 1);
    try expectIn(server.request(1), "Warning: truncated output", run, 1);
    // The run answered the model and ended.
    try expectIn(run.stdout, "the bmcp route answered", run, 0);
}
