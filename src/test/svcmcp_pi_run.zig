//! SVC-MCP: a bare Pi-profile run publishes the owner's service-tool rows'
//! MCP tools to the model, and a call reaches the server.
//!
//! The test runs the real `pz` binary with a HOME and a Pi agent directory
//! of its own. The profile's `mcp.json` names the repository's own
//! `mcp-mock-server`, told to advertise the captured `bmcp-datetime` catalog
//! and to record the calls it saw; the model's provider is a local stub
//! that answers with one tool call and then with the tool's result. No
//! network is touched: the provider is a stub on the loopback interface and
//! the MCP server is a child process.
//!
//! Pi's two exposures of a server's tools (`extensions/mcp/config.js`,
//! `docs/codemode.md`) are both qualified through the binary:
//!
//! * `direct`: the request declares `mcp__datetime__now_iso` itself, the
//!   model calls it, and the server's own text comes back;
//! * `codemode` (Pi's default): the request declares the `codemode` tool and
//!   its description lists `mcp__datetime__now_iso` in its `Nested tools:`
//!   section (`extensions/codemode/tool.js:209-241`), a script reaches the
//!   tool through the MCP route, and the server's own text comes back.

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const iog = @import("iog");
const build_options = @import("build_options");

const config = @import("../core/mcp/config.zig");
const trust = @import("../core/mcp/trust.zig");
const http_mock = @import("http_mock.zig");

/// The captured `bmcp-datetime` catalog: the four tools
/// the Pi profile inventory names for that server.
const datetime_catalog =
    \\{"tools":[
    \\{"name":"now","description":"Current time in the requested timezone.","inputSchema":{"type":"object","properties":{"tz":{"type":"string","description":"IANA timezone name"}}}},
    \\{"name":"now_iso","description":"Current time in ISO 8601.","inputSchema":{"type":"object","properties":{"tz":{"type":"string","description":"IANA timezone name"}}}},
    \\{"name":"now_unix_ms","description":"Current time in Unix milliseconds.","inputSchema":{"type":"object","properties":{"tz":{"type":"string","description":"IANA timezone name"}}}},
    \\{"name":"now_unix_s","description":"Current time in Unix seconds.","inputSchema":{"type":"object","properties":{"tz":{"type":"string","description":"IANA timezone name"}}}}
    \\]}
;

/// The Anthropic answer that asks for one tool call, by name and arguments.
fn toolCallSse(alloc: std.mem.Allocator, name: []const u8, args_json: []const u8) ![]u8 {
    // The stub speaks Anthropic's SSE: the call's arguments travel as an
    // `input_json_delta` string, so the JSON is escaped for the wire.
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
    return std.fmt.allocPrint(alloc,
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
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"the clock says pong\"}}\n\n" ++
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

/// The fixture: a HOME, a Pi agent directory, a working directory and the
/// paths of the mock server's catalog and record files.
const Fixture = struct {
    alloc: std.mem.Allocator,
    tmp: std.testing.TmpDir,
    root: []u8,
    home: []u8,
    agent: []u8,
    cwd: []u8,
    catalog: []u8,
    record: []u8,
    /// The mock server's absolute path: the run's working directory is not
    /// the build root, so the relative path of the build option does not
    /// resolve there.
    server: []u8,
    /// The `exposure` the profile's `mcp.json` gives the server. Null leaves
    /// the key out, which is Pi's default, `codemode`
    /// (`core/mcp-servers.js:135`).
    exposure: ?[]const u8 = null,
    /// Where the profile's own files live, relative to the temp root. The
    /// default is Pi's `~/.pi/agent`, which a plain run defaults to; a test
    /// that names the profile with `--pi-profile` moves it with
    /// `moveProfile`, so pz's native discovery (which reads `~/.pi/agent`)
    /// cannot find the server by accident.
    agent_sub: []const u8 = "home/.pi/agent",

    fn init(alloc: std.mem.Allocator, tmp: *std.testing.TmpDir) !Fixture {
        try iog.makePath(tmp.dir, "home/.pi/agent");
        try iog.makePath(tmp.dir, "home/.pz");
        try iog.makePath(tmp.dir, "cwd");
        const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
        errdefer alloc.free(root);
        const home = try std.fs.path.join(alloc, &.{ root, "home" });
        errdefer alloc.free(home);
        const agent = try std.fs.path.join(alloc, &.{ home, ".pi", "agent" });
        errdefer alloc.free(agent);
        const cwd = try std.fs.path.join(alloc, &.{ root, "cwd" });
        errdefer alloc.free(cwd);
        const catalog = try std.fs.path.join(alloc, &.{ root, "datetime-catalog.json" });
        errdefer alloc.free(catalog);
        const record = try std.fs.path.join(alloc, &.{ root, "datetime-calls.json" });
        errdefer alloc.free(record);
        const server = try iog.realpathAlloc(alloc, iog.cwd(), build_options.mcp_mock_server_path);
        errdefer alloc.free(server);
        try iog.writeFile(tmp.dir, "datetime-catalog.json", datetime_catalog);
        return .{
            .alloc = alloc,
            .tmp = tmp.*,
            .root = root,
            .home = home,
            .agent = agent,
            .cwd = cwd,
            .catalog = catalog,
            .record = record,
            .server = server,
        };
    }

    fn deinit(self: *Fixture) void {
        self.alloc.free(self.root);
        self.alloc.free(self.home);
        self.alloc.free(self.agent);
        self.alloc.free(self.cwd);
        self.alloc.free(self.catalog);
        self.alloc.free(self.record);
        self.alloc.free(self.server);
    }

    /// The profile's `mcp.json`, in Pi's `mcpServers` shape.
    fn mcpJson(self: *Fixture) ![]u8 {
        const exposure = if (self.exposure) |value|
            try std.fmt.allocPrint(self.alloc, ",\"exposure\":\"{s}\"", .{value})
        else
            try self.alloc.dupe(u8, "");
        defer self.alloc.free(exposure);
        // The paths go in as JSON strings: a Windows path's backslashes must be escaped.
        const json = try std.fmt.allocPrint(self.alloc,
            \\{{"mcpServers":{{"datetime":{{"command":{f},"args":["--catalog",{f},"--record",{f}]{s}}}}}}}
        , .{ std.json.fmt(self.server, .{}), std.json.fmt(self.catalog, .{}), std.json.fmt(self.record, .{}), exposure });
        return json;
    }

    /// The provider, the credential and the endpoint of the stub: the profile
    /// Pi reads before the run.
    fn writeProfile(self: *Fixture, url: []const u8) !void {
        try self.writeProfileFile("settings.json", "{\"defaultProvider\":\"anthropic\",\"defaultModel\":\"claude-sonnet-4-5\"}");
        try self.writeProfileFile("auth.json", "{\"anthropic\":{\"type\":\"api_key\",\"key\":\"sk-ant-fake\"}}");
        const models = try std.fmt.allocPrint(self.alloc, "{{\"providers\":{{\"anthropic\":{{\"baseUrl\":\"{s}\"}}}}}}", .{url});
        defer self.alloc.free(models);
        try self.writeProfileFile("models.json", models);
    }

    /// A file of the profile, relative to the temp root.
    fn agentFile(self: *Fixture, name: []const u8) ![]u8 {
        return std.fmt.allocPrint(self.alloc, "{s}/{s}", .{ self.agent_sub, name });
    }

    /// Writes one file of the profile.
    fn writeProfileFile(self: *Fixture, name: []const u8, data: []const u8) !void {
        const sub_path = try self.agentFile(name);
        defer self.alloc.free(sub_path);
        try iog.writeFile(self.tmp.dir, sub_path, data);
    }

    /// Moves the profile out of `~/.pi/agent`, so the run names it with
    /// `--pi-profile` and pz's native discovery cannot find its servers.
    fn moveProfile(self: *Fixture, sub_path: []const u8) !void {
        try iog.makePath(self.tmp.dir, sub_path);
        self.agent_sub = sub_path;
        self.alloc.free(self.agent);
        self.agent = try std.fs.path.join(self.alloc, &.{ self.root, sub_path });
    }

    /// Writes the profile's `mcp.json`, in Pi's `mcpServers` shape.
    fn writeMcpJson(self: *Fixture) !void {
        const mcp_json = try self.mcpJson();
        defer self.alloc.free(mcp_json);
        const sub_path = try self.agentFile("mcp.json");
        defer self.alloc.free(sub_path);
        try iog.writeFile(self.tmp.dir, sub_path, mcp_json);
    }

    /// `<home>/.pz/mcp-trust.json`: the store the run reads and `approve`
    /// writes.
    fn trustPath(self: *Fixture) ![]u8 {
        return std.fs.path.join(self.alloc, &.{ self.home, ".pz", "mcp-trust.json" });
    }

    /// Writes the profile's `mcp.json` and approves `now_iso` in the approval
    /// store the run reads, so the call reaches the server.
    fn writeMcp(self: *Fixture) !void {
        try self.writeMcpJson();

        const trust_path = try self.trustPath();
        defer self.alloc.free(trust_path);
        const mcp_json = try self.mcpJson();
        defer self.alloc.free(mcp_json);
        var parsed = try config.parseDocument(self.alloc, mcp_json, null);
        defer parsed.deinit();
        const server_cfg = parsed.find("datetime") orelse return error.TestUnexpectedResult;
        var store = trust.Store{ .alloc = self.alloc, .path = trust_path };
        defer store.deinit();
        try store.approve(config.trustRecord(server_cfg), "now_iso");
        try store.save();
    }

    /// The calls the mock server recorded, as the text of its record file.
    fn recordedCalls(self: *Fixture) ![]u8 {
        const file = try iog.openFileAbsolute(self.record, .{});
        defer file.close(iog.get());
        return iog.readFileAllocHandle(self.alloc, file, 64 * 1024);
    }

    /// The text of pz's approval store, `<home>/.pz/mcp-trust.json`: the file
    /// the run reads before a tool may run.
    fn trustStoreText(self: *Fixture) ![]u8 {
        const trust_path = try self.trustPath();
        defer self.alloc.free(trust_path);
        const file = try iog.openFileAbsolute(trust_path, .{});
        defer iog.close(file);
        return iog.readFileAllocHandle(self.alloc, file, 64 * 1024);
    }

    /// Runs the real binary with this fixture's HOME and working directory.
    fn run(self: *Fixture, argv: []const []const u8) !Run {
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
        try env.put("PZ_SKIP_VERSION_CHECK", "1");
        if (builtin.os.tag == .windows) {
            try env.put("USERPROFILE", self.home);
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

/// What a run of the real binary left behind.
const Run = struct {
    code: u8,
    stdout: []u8,
    stderr: []u8,

    fn deinit(self: *Run, alloc: std.mem.Allocator) void {
        alloc.free(self.stdout);
        alloc.free(self.stderr);
    }

    fn output(self: Run, alloc: std.mem.Allocator) ![]u8 {
        return std.fmt.allocPrint(alloc, "{s}{s}", .{ self.stdout, self.stderr });
    }
};

/// A failing expectation that prints the whole run, so a red test says why.
fn expectIn(haystack: []const u8, needle: []const u8, run: Run, index: usize) !void {
    if (std.mem.indexOf(u8, haystack, needle) != null) return;
    std.debug.print("SVC-MCP: \"{s}\" is not in request {d}\n", .{ needle, index });
    std.debug.print("SVC-MCP: request {d}: {s}\n", .{ index, haystack });
    std.debug.print("SVC-MCP: stdout: {s}\n", .{run.stdout});
    std.debug.print("SVC-MCP: stderr: {s}\n", .{run.stderr});
    return error.TestUnexpectedResult;
}

test "SVCMCP-bare-pi-run-publishes-a-direct-server-tool-and-calls-it" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try Fixture.init(alloc, &tmp);
    defer fixture.deinit();
    // Pi's `"exposure": "direct"` declares the server's tools right away.
    fixture.exposure = "direct";

    const call_args = "{\"tz\":\"UTC\"}";
    const call_sse = try toolCallSse(alloc, "mcp__datetime__now_iso", call_args);
    defer alloc.free(call_sse);
    const responses = [_]http_mock.Response{ sseResponse(call_sse), sseResponse(text_sse) };
    var server = try http_mock.Server.initSeqOwned(alloc, &responses);
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "");
    defer alloc.free(url);

    try fixture.writeProfile(url);
    try fixture.writeMcp();

    const thr = try server.spawn();
    var run = try fixture.run(&.{ "-p", "what time is it?" });
    defer run.deinit(alloc);
    try server.join(thr);

    try testing.expectEqual(@as(u8, 0), run.code);
    try testing.expect(server.requestCount() >= 2);
    // The model's request declares the MCP tool itself, under Pi's name, with
    // the server's own description and schema.
    try expectIn(server.request(0), "\"name\":\"mcp__datetime__now_iso\"", run, 0);
    try expectIn(server.request(0), "Current time in ISO 8601.", run, 0);
    // And it does not list it in the codemode description: a declared tool is
    // not a nested one (`tool.js:222`).
    if (std.mem.indexOf(u8, server.request(0), "Nested tools:")) |at| {
        try testing.expect(std.mem.indexOf(u8, server.request(0)[at..], "mcp__datetime__now_iso") == null);
    }
    // The tool's result, the server's own text, is in the next request.
    try expectIn(server.request(1), "now_iso called with", run, 1);
    try expectIn(server.request(1), "UTC", run, 1);
    // The run ends with the model's own answer.
    try testing.expect(std.mem.indexOf(u8, run.stdout, "the clock says pong") != null);

    // The server saw the call with the model's own arguments.
    const calls = try fixture.recordedCalls();
    defer alloc.free(calls);
    try testing.expect(std.mem.indexOf(u8, calls, "now_iso") != null);
    try testing.expect(std.mem.indexOf(u8, calls, "\"tz\":\"UTC\"") != null);
}

test "SVCMCP-bare-pi-run-lists-a-codemode-server-tool-and-reaches-it-from-a-script" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try Fixture.init(alloc, &tmp);
    defer fixture.deinit();
    // No `exposure` key: Pi's default is `codemode` (`core/mcp-servers.js:135`).
    try testing.expect(fixture.exposure == null);

    // The model calls the codemode tool with a script that reaches the MCP
    // tool, which is how Pi reaches a `codemode` server's tools.
    const call_sse = try toolCallSse(alloc, "codemode", "{\"code\":\"return await tools.mcp__datetime__now_iso({tz: \\\"UTC\\\"})\"}");
    defer alloc.free(call_sse);
    const responses = [_]http_mock.Response{ sseResponse(call_sse), sseResponse(text_sse) };
    var server = try http_mock.Server.initSeqOwned(alloc, &responses);
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "");
    defer alloc.free(url);

    try fixture.writeProfile(url);
    try fixture.writeMcp();

    const thr = try server.spawn();
    var run = try fixture.run(&.{ "-p", "what time is it?" });
    defer run.deinit(alloc);
    try server.join(thr);

    try testing.expectEqual(@as(u8, 0), run.code);
    try testing.expect(server.requestCount() >= 2);
    // The request declares the codemode tool, not the MCP tool: Pi registers a
    // `codemode` exposure callable-only (`extensions/mcp/tools.js:25`).
    try expectIn(server.request(0), "\"name\":\"codemode\"", run, 0);
    try testing.expect(std.mem.indexOf(u8, server.request(0), "\"name\":\"mcp__datetime__now_iso\"") == null);
    // The codemode description lists the tool instead (`tool.js:222-232`: every
    // callable tool whose exposure is not `direct` and not `deferred`), with
    // the server's own description under its `Nested tools:` section.
    try expectIn(server.request(0), "Nested tools:", run, 0);
    try expectIn(server.request(0), "### `mcp__datetime__now_iso`", run, 0);
    try expectIn(server.request(0), "Current time in ISO 8601.", run, 0);
    // The script's call reached the server, and its own text came back.
    const calls = try fixture.recordedCalls();
    defer alloc.free(calls);
    try testing.expect(std.mem.indexOf(u8, calls, "now_iso") != null);
    try testing.expect(std.mem.indexOf(u8, calls, "\"tz\":\"UTC\"") != null);
    try expectIn(server.request(1), "now_iso called with", run, 1);
    try expectIn(server.request(1), "UTC", run, 1);
    // The run ends with the model's own answer.
    try testing.expect(std.mem.indexOf(u8, run.stdout, "the clock says pong") != null);
}

// MCP-APPROVE: the approval the run reads is the one `pz mcp approve`
// writes, for a server the Pi profile names.
//
// Before the fix `approve` searched pz's native locations -- `~/.pi/agent`
// and the project's `.pi` -- and answered `error: pz mcp failed:
// UnknownServer` for a server `add` had just written to the profile's
// `mcp.json` and `list` had just reported. The run then refused the tool:
// nothing was approved.
test "MCP-APPROVE-SVCMCP-cli-approve-lets-the-pi-run-call-the-server" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try Fixture.init(alloc, &tmp);
    defer fixture.deinit();
    fixture.exposure = "direct";

    const call_args = "{\"tz\":\"UTC\"}";
    const call_sse = try toolCallSse(alloc, "mcp__datetime__now_iso", call_args);
    defer alloc.free(call_sse);
    const responses = [_]http_mock.Response{ sseResponse(call_sse), sseResponse(text_sse) };
    var server = try http_mock.Server.initSeqOwned(alloc, &responses);
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "");
    defer alloc.free(url);

    // The profile is not `~/.pi/agent`: it is the directory `--pi-profile`
    // names, so pz's native discovery cannot find the server by accident.
    try fixture.moveProfile("home/profile");
    try fixture.writeProfile(url);
    // The profile's mcp.json, and no trust store: the approval has to come
    // from the command line, through the same path an operator takes.
    try fixture.writeMcpJson();

    var approved = try fixture.run(&.{ "--pi-profile", fixture.agent, "mcp", "approve", "datetime", "now_iso" });
    defer approved.deinit(alloc);
    if (approved.code != 0 or std.mem.indexOf(u8, approved.stdout, "approved datetime now_iso") == null) {
        std.debug.print("MCP-APPROVE: approve exited {d}\n", .{approved.code});
        std.debug.print("MCP-APPROVE: stdout: {s}\n", .{approved.stdout});
        std.debug.print("MCP-APPROVE: stderr: {s}\n", .{approved.stderr});
        return error.TestUnexpectedResult;
    }
    // The record landed in the store the run reads, bound to the server's
    // command, which is its identity string.
    const trust_text = try fixture.trustStoreText();
    defer alloc.free(trust_text);
    try testing.expect(std.mem.indexOf(u8, trust_text, "\"now_iso\"") != null);
    try testing.expect(std.mem.indexOf(u8, trust_text, "\"datetime\"") != null);

    // The approved tool reaches the server in a Pi-profile run: the model's
    // call is not refused, and the server's own text comes back.
    const thr = try server.spawn();
    var run = try fixture.run(&.{ "--pi-profile", fixture.agent, "-p", "what time is it?" });
    defer run.deinit(alloc);
    try server.join(thr);

    try testing.expectEqual(@as(u8, 0), run.code);
    try testing.expect(server.requestCount() >= 2);
    try expectIn(server.request(0), "\"name\":\"mcp__datetime__now_iso\"", run, 0);
    try expectIn(server.request(1), "now_iso called with", run, 1);
    const calls = try fixture.recordedCalls();
    defer alloc.free(calls);
    try testing.expect(std.mem.indexOf(u8, calls, "now_iso") != null);
}

// CM-9 (e): the end-to-end run of the real binary. `-p` prints the model's answer, and the JSON
// mode streams the records Pi's session event stream carries (`tool_execution_update` included);
// both go through the same `codemode` row the TUI draws.
test "CM9 e2e print: -p runs a codemode script and the request carries Pi's rewritten declarations" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try Fixture.init(alloc, &tmp);
    defer fixture.deinit();
    // No `exposure` key: Pi's default is `codemode`, so the run declares the script tool and hides
    // the server's tools behind it.
    try testing.expect(fixture.exposure == null);

    const call_sse = try toolCallSse(alloc, "codemode", "{\"code\":\"return await tools.mcp__datetime__now_iso({tz: \\\"UTC\\\"})\"}");
    defer alloc.free(call_sse);
    const responses = [_]http_mock.Response{ sseResponse(call_sse), sseResponse(text_sse) };
    var server = try http_mock.Server.initSeqOwned(alloc, &responses);
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "");
    defer alloc.free(url);

    try fixture.writeProfile(url);
    try fixture.writeMcp();

    const thr = try server.spawn();
    var run = try fixture.run(&.{ "-p", "what time is it?" });
    defer run.deinit(alloc);
    try server.join(thr);

    try testing.expectEqual(@as(u8, 0), run.code);
    // The model's own answer is the print mode's output (`modes/print-mode.js:118-140`), and the
    // script ran: its call reached the server with the arguments the script passed.
    try testing.expect(std.mem.indexOf(u8, run.stdout, "the clock says pong") != null);
    const calls = try fixture.recordedCalls();
    defer alloc.free(calls);
    try testing.expect(std.mem.indexOf(u8, calls, "now_iso") != null);
    try testing.expect(std.mem.indexOf(u8, calls, "\"tz\":\"UTC\"") != null);
    // The request declares the codemode tool and not the server's tool.
    try expectIn(server.request(0), "\"name\":\"codemode\"", run, 0);
    try testing.expect(std.mem.indexOf(u8, server.request(0), "\"name\":\"mcp__datetime__now_iso\"") == null);
    // CM-9 item (b) through the binary: mode `on` rewrote the declared `read` tool's description
    // with Pi's `describeScriptCall` sentence (`extensions/codemode/tool.js:202-207,213-217`).
    try expectIn(server.request(0), "Codemode: `tools.read(args)` resolves to", run, 0);
    try expectIn(server.request(0), "Codemode: `tools.bash(args)` resolves to", run, 0);
    // The script's result reached the model as Pi's text, and its call list is in the details.
    try expectIn(server.request(1), "Script completed", run, 1);
    try expectIn(server.request(1), "now_iso called with", run, 1);
}

test "CM9 e2e json: --mode json streams the row's call list while the script runs" {
    // Pi 1.4.0 `modes/print-mode.js:91-95`: `--mode json` writes every session event, and
    // `agent-session.js:963-972` re-emits a tool's `onUpdate` as `tool_execution_update` with
    // `partialResult`. The codemode executor's snapshots (`execute.js:445-447,463-474`) therefore
    // appear in the stream, each carrying `{content: [], details: {calls}}` — the row's state.
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try Fixture.init(alloc, &tmp);
    defer fixture.deinit();

    const call_sse = try toolCallSse(alloc, "codemode", "{\"code\":\"return await tools.mcp__datetime__now_iso({tz: \\\"UTC\\\"})\"}");
    defer alloc.free(call_sse);
    const responses = [_]http_mock.Response{ sseResponse(call_sse), sseResponse(text_sse) };
    var server = try http_mock.Server.initSeqOwned(alloc, &responses);
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "");
    defer alloc.free(url);

    try fixture.writeProfile(url);
    try fixture.writeMcp();

    const thr = try server.spawn();
    var run = try fixture.run(&.{ "--mode", "json", "-p", "what time is it?" });
    defer run.deinit(alloc);
    try server.join(thr);
    try testing.expectEqual(@as(u8, 0), run.code);

    var updates: usize = 0;
    var calls_updates: usize = 0;
    var text_updates: usize = 0;
    var first_calls = false;
    var saw_running = false;
    var saw_ok = false;
    var saw_result_details = false;
    var lines = std.mem.splitScalar(u8, run.stdout, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        var parsed = std.json.parseFromSlice(std.json.Value, alloc, line, .{}) catch |err| {
            std.debug.print("CM9 e2e json: unparsable line {s}: {s}\n", .{ line, @errorName(err) });
            return error.TestUnexpectedResult;
        };
        defer parsed.deinit();
        const record = parsed.value;
        if (record != .object) continue;
        const kind = record.object.get("type") orelse continue;
        if (kind != .string) continue;
        if (std.mem.eql(u8, kind.string, "tool_execution_update")) {
            const id = record.object.get("toolCallId") orelse continue;
            if (id != .string or !std.mem.eql(u8, id.string, "t1")) continue;
            updates += 1;
            const partial = record.object.get("partialResult") orelse return error.TestUnexpectedResult;
            const details = partial.object.get("details") orelse return error.TestUnexpectedResult;
            const calls = details.object.get("calls") orelse {
                // pz also streams the tool's text as an `output` event (Pi's `bash` does the same
                // for its own progress, `bash.js:186`); those snapshots carry `details: {}`, and a
                // row drawing a partial result ignores the content anyway (`renderer.js:116-118`).
                text_updates += 1;
                continue;
            };
            calls_updates += 1;
            if (calls_updates == 1 and calls.array.items.len == 0) first_calls = true;
            if (calls.array.items.len == 0) continue;
            for (calls.array.items) |call| {
                const status = call.object.get("status") orelse continue;
                if (status != .string) continue;
                if (std.mem.eql(u8, status.string, "running")) saw_running = true;
                if (std.mem.eql(u8, status.string, "ok")) saw_ok = true;
                if (std.mem.eql(u8, call.object.get("name").?.string, "mcp__datetime__now_iso")) {
                    try testing.expect(call.object.get("durationMs") != null or saw_running);
                }
            }
        }
        if (std.mem.eql(u8, kind.string, "tool_execution_end")) {
            const id = record.object.get("toolCallId") orelse continue;
            if (id != .string or !std.mem.eql(u8, id.string, "t1")) continue;
            const result = record.object.get("result") orelse return error.TestUnexpectedResult;
            const details = result.object.get("details") orelse return error.TestUnexpectedResult;
            const calls = details.object.get("calls") orelse return error.TestUnexpectedResult;
            if (calls.array.items.len != 1) continue;
            const status = calls.array.items[0].object.get("status") orelse continue;
            if (status == .string and std.mem.eql(u8, status.string, "ok")) saw_result_details = true;
        }
    }
    // The row's stream: the empty snapshot Pi publishes before the VM starts, then a `running`
    // call line, then the same call `ok` — and the finished result carries the same list.
    try testing.expect(calls_updates >= 2);
    try testing.expect(first_calls);
    try testing.expect(saw_running);
    try testing.expect(saw_ok);
    try testing.expect(saw_result_details);
    try testing.expect(updates == calls_updates + text_updates);
    try testing.expect(std.mem.indexOf(u8, run.stdout, "the clock says pong") != null);
}
