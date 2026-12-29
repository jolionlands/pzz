//! MCP lazy start through the real binary (plan batch 3).
//!
//! The tests run the built `pz` in print mode with a HOME and a Pi agent directory of their own.
//! The profile's `mcp.json` names the repository's stdio stub (`mcp_mock_server.zig`), which leaves
//! one file per process in a directory (`--starts`); the model is a local stub that answers in
//! Anthropic's SSE. Nothing leaves the machine.
//!
//! What a run must show:
//! * the first run starts every server, to fill the tool cache, and says so on stderr;
//! * the next run declares the cached tools to the model and starts no server, and a call of one
//!   tool starts exactly that tool's server;
//! * `mcpStart: "eager"` in pz's own settings starts every server, as before;
//! * a server that cannot start answers the model's call with a tool error that names it;
//! * Pi's unreachable-tools warning prints whether the servers started at launch or not, and not
//!   under `--no-mcp` (batch 2's fix).
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const iog = @import("iog");
const build_options = @import("build_options");

const config = @import("../core/mcp/config.zig");
const trust = @import("../core/mcp/trust.zig");
const tool_cache = @import("../core/mcp/tool_cache.zig");
const http_mock = @import("http_mock.zig");

/// The Anthropic answer that asks for one tool call.
fn toolCallSse(alloc: std.mem.Allocator, name: []const u8, args_json: []const u8) ![]u8 {
    var escaped: std.ArrayList(u8) = .empty;
    defer escaped.deinit(alloc);
    for (args_json) |c| {
        switch (c) {
            '"' => try escaped.appendSlice(alloc, "\\\""),
            '\\' => try escaped.appendSlice(alloc, "\\\\"),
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

/// The Anthropic answer that ends a run.
const text_sse =
    "event: message_start\n" ++
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_2\",\"model\":\"claude-sonnet-4-5\",\"usage\":{\"input_tokens\":3,\"output_tokens\":1}}}\n\n" ++
    "event: content_block_delta\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"lazy done\"}}\n\n" ++
    "event: message_delta\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "event: message_stop\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

fn sseResponse(body: []const u8) http_mock.Response {
    return .{
        .status = "200 OK",
        .headers = &.{ "Content-Type: text/event-stream", "Connection: close" },
        .body = body,
    };
}

/// What a run left behind.
const Run = struct {
    code: u8,
    stdout: []u8,
    stderr: []u8,

    fn deinit(self: *Run, alloc: std.mem.Allocator) void {
        alloc.free(self.stdout);
        alloc.free(self.stderr);
    }

    fn show(self: Run, label: []const u8) void {
        std.debug.print("MCP-LAZY-RUN {s}: exit {d}\nstdout: {s}\nstderr: {s}\n", .{ label, self.code, self.stdout, self.stderr });
    }
};

/// A HOME with a Pi agent directory (`~/.pi/agent`, the profile a plain run takes), a working
/// directory, and the stub's start directory.
const Fixture = struct {
    alloc: std.mem.Allocator,
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    root: []const u8,
    home: []const u8,
    cwd: []const u8,
    starts_dir: []const u8,
    server: []const u8,

    fn init(alloc: std.mem.Allocator) !Fixture {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try iog.makePath(tmp.dir, "home/.pi/agent");
        try iog.makePath(tmp.dir, "home/.pz");
        try iog.makePath(tmp.dir, "cwd");
        try iog.makePath(tmp.dir, "starts");
        var arena = std.heap.ArenaAllocator.init(alloc);
        errdefer arena.deinit();
        const a = arena.allocator();
        const root = try iog.realpathAlloc(a, tmp.dir, ".");
        return .{
            .alloc = alloc,
            .tmp = tmp,
            .arena = arena,
            .root = root,
            .home = try std.fs.path.join(a, &.{ root, "home" }),
            .cwd = try std.fs.path.join(a, &.{ root, "cwd" }),
            .starts_dir = try std.fs.path.join(a, &.{ root, "starts" }),
            .server = try iog.realpathAlloc(a, iog.cwd(), build_options.mcp_mock_server_path),
        };
    }

    fn deinit(self: *Fixture) void {
        self.arena.deinit();
        self.tmp.cleanup();
    }

    fn path(self: *Fixture, name: []const u8) ![]const u8 {
        return std.fs.path.join(self.arena.allocator(), &.{ self.root, name });
    }

    /// The provider, its credential and the stub's endpoint.
    fn writeProfile(self: *Fixture, url: []const u8) !void {
        try iog.writeFile(self.tmp.dir, "home/.pi/agent/settings.json", "{\"defaultProvider\":\"anthropic\",\"defaultModel\":\"claude-sonnet-4-5\"}");
        try iog.writeFile(self.tmp.dir, "home/.pi/agent/auth.json", "{\"anthropic\":{\"type\":\"api_key\",\"key\":\"sk-ant-fake\"}}");
        const models = try std.fmt.allocPrint(self.alloc, "{{\"providers\":{{\"anthropic\":{{\"baseUrl\":\"{s}\"}}}}}}", .{url});
        defer self.alloc.free(models);
        try iog.writeFile(self.tmp.dir, "home/.pi/agent/models.json", models);
    }

    /// The profile's `mcp.json`: one stub per name, each recording its starts; `extra` is
    /// appended to every server's arguments as `<flag> <root>/<name>.<suffix>` when set.
    fn writeMcp(self: *Fixture, names: []const []const u8, exposure: ?[]const u8, exit_flag: bool) !void {
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer out.deinit();
        try out.writer.writeAll("{\"mcpServers\":{");
        for (names, 0..) |name, at| {
            if (at != 0) try out.writer.writeAll(",");
            try out.writer.print("\"{s}\":{{\"command\":{f},\"args\":[\"--starts\",{f}", .{ name, std.json.fmt(self.server, .{}), std.json.fmt(self.starts_dir, .{}) });
            if (exit_flag) {
                const flag = try std.fmt.allocPrint(self.arena.allocator(), "{s}.flag", .{name});
                try out.writer.print(",\"--exit-if\",{f}", .{std.json.fmt(try self.path(flag), .{})});
            }
            try out.writer.writeAll("]");
            if (exposure) |value| try out.writer.print(",\"exposure\":\"{s}\"", .{value});
            try out.writer.writeAll("}");
        }
        try out.writer.writeAll("}}");
        try iog.writeFile(self.tmp.dir, "home/.pi/agent/mcp.json", out.written());
    }

    /// Approves one tool of one configured server in pz's approval store, from the same document
    /// the run reads, so the trust record is the run's.
    fn approve(self: *Fixture, server: []const u8, tool: []const u8) !void {
        const doc = try self.tmp.dir.readFileAlloc(iog.get(), "home/.pi/agent/mcp.json", self.alloc, .limited(64 * 1024));
        defer self.alloc.free(doc);
        var parsed = try config.parseDocument(self.alloc, doc, null);
        defer parsed.deinit();
        const cfg = parsed.find(server) orelse return error.TestUnexpectedResult;
        const trust_path = try std.fs.path.join(self.alloc, &.{ self.home, trust.trust_rel_path });
        defer self.alloc.free(trust_path);
        var store = trust.Store.load(self.alloc, trust_path);
        defer store.deinit();
        try store.approve(config.trustRecord(cfg), tool);
        try store.save();
    }

    fn starts(self: *Fixture) !usize {
        var dir = try iog.cwd().openDir(iog.get(), self.starts_dir, .{ .iterate = true });
        defer dir.close(iog.get());
        var n: usize = 0;
        var it = dir.iterate();
        while (try it.next(iog.get())) |entry| {
            if (std.mem.startsWith(u8, entry.name, "start-")) n += 1;
        }
        return n;
    }

    fn clearStarts(self: *Fixture) !void {
        var names: std.ArrayList([]const u8) = .empty;
        defer names.deinit(self.alloc);
        var dir = try iog.cwd().openDir(iog.get(), self.starts_dir, .{ .iterate = true });
        defer dir.close(iog.get());
        var it = dir.iterate();
        while (try it.next(iog.get())) |entry| try names.append(self.alloc, try self.arena.allocator().dupe(u8, entry.name));
        for (names.items) |name| try dir.deleteFile(iog.get(), name);
    }

    fn cacheText(self: *Fixture) ![]u8 {
        return self.tmp.dir.readFileAlloc(iog.get(), "home/" ++ tool_cache.rel_path, self.alloc, .limited(4 << 20));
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
        // The developer's own profile and MCP routes must not reach the child.
        _ = env.swapRemove("PI_CODING_AGENT_DIR");
        _ = env.swapRemove("PZ_NATIVE");
        _ = env.swapRemove("PZ_BMCP_DIR");
        _ = env.swapRemove("PZ_SHARED_MCP_DIR");
        _ = env.swapRemove("PZ_SHARED_MCP_BIN_DIR");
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

    /// One print run against a fresh provider stub that gives `responses` in order. The requests
    /// the stub saw come back in `requests` (owned by the caller).
    fn runWith(self: *Fixture, responses: []const http_mock.Response, argv: []const []const u8, requests: *std.ArrayList([]u8)) !Run {
        var server = try http_mock.Server.initSeqOwned(self.alloc, responses);
        defer server.deinit();
        const url = try server.urlAlloc(self.alloc, "");
        defer self.alloc.free(url);
        try self.writeProfile(url);
        const thread = try server.spawn();
        const result = self.run(argv);
        server.join(thread) catch |err| {
            if (result) |value| {
                var owned = value;
                owned.deinit(self.alloc);
            } else |_| {}
            return err;
        };
        for (0..server.requestCount()) |at| try requests.append(self.alloc, try self.alloc.dupe(u8, server.request(at)));
        return result;
    }
};

fn freeRequests(alloc: std.mem.Allocator, requests: *std.ArrayList([]u8)) void {
    for (requests.items) |req| alloc.free(req);
    requests.deinit(alloc);
}

fn expectIn(haystack: []const u8, needle: []const u8, run: Run, label: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) != null) return;
    std.debug.print("MCP-LAZY-RUN: \"{s}\" is not in {s}\n", .{ needle, label });
    run.show(label);
    return error.TestUnexpectedResult;
}

fn expectNotIn(haystack: []const u8, needle: []const u8, run: Run, label: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) == null) return;
    std.debug.print("MCP-LAZY-RUN: \"{s}\" is in {s}\n", .{ needle, label });
    run.show(label);
    return error.TestUnexpectedResult;
}

test "MCP-LAZY-RUN-1 a print run declares cached tools, starts no server, and a call starts exactly one" {
    const alloc = testing.allocator;
    var fx = try Fixture.init(alloc);
    defer fx.deinit();
    const names = [_][]const u8{ "one", "two", "three" };
    try fx.writeMcp(&names, "direct", false);
    try fx.approve("two", "echo");

    // First run: no cache, so every server starts at launch to fill it, and stderr says so.
    {
        var requests: std.ArrayList([]u8) = .empty;
        defer freeRequests(alloc, &requests);
        var run = try fx.runWith(&.{sseResponse(text_sse)}, &.{ "-p", "warm up" }, &requests);
        defer run.deinit(alloc);
        if (run.code != 0) run.show("fill");
        try testing.expectEqual(@as(u8, 0), run.code);
        try testing.expectEqual(@as(usize, 3), try fx.starts());
        try expectIn(run.stderr, "mcp: 3 servers started at launch to fill the tool cache; not cached yet: one, two, three", run, "the fill run's stderr");
    }
    const cache_after_fill = try fx.cacheText();
    defer alloc.free(cache_after_fill);
    try fx.clearStarts();

    // Second run: the tools come from the cache, and the model's call starts `two` alone.
    {
        const call_sse = try toolCallSse(alloc, "mcp__two__echo", "{\"text\":\"lazy hello\"}");
        defer alloc.free(call_sse);
        var requests: std.ArrayList([]u8) = .empty;
        defer freeRequests(alloc, &requests);
        var run = try fx.runWith(&.{ sseResponse(call_sse), sseResponse(text_sse) }, &.{ "-p", "say hello through two" }, &requests);
        defer run.deinit(alloc);
        if (run.code != 0) run.show("lazy");
        try testing.expectEqual(@as(u8, 0), run.code);
        try testing.expect(requests.items.len >= 2);
        // Every server's tools are declared, though none of them runs.
        for (names) |name| {
            const declared = try std.fmt.allocPrint(alloc, "\"name\":\"mcp__{s}__echo\"", .{name});
            defer alloc.free(declared);
            try expectIn(requests.items[0], declared, run, "the first request");
        }
        try expectIn(requests.items[1], "lazy hello", run, "the second request");
        try expectNotIn(run.stderr, "started at launch", run, "the lazy run's stderr");
        try testing.expectEqual(@as(usize, 1), try fx.starts());
    }
    try fx.clearStarts();

    // Third run: pz's own settings opt out. Every server starts, and the cache is left alone.
    try iog.writeFile(fx.tmp.dir, "home/.pz/settings.json", "{\"mcpStart\":\"eager\"}");
    const cache_before_eager = try fx.cacheText();
    defer alloc.free(cache_before_eager);
    {
        var requests: std.ArrayList([]u8) = .empty;
        defer freeRequests(alloc, &requests);
        var run = try fx.runWith(&.{sseResponse(text_sse)}, &.{ "-p", "eager now" }, &requests);
        defer run.deinit(alloc);
        if (run.code != 0) run.show("eager");
        try testing.expectEqual(@as(u8, 0), run.code);
        try testing.expectEqual(@as(usize, 3), try fx.starts());
        try expectNotIn(run.stderr, "fill the tool cache", run, "the eager run's stderr");
    }
    const cache_after_eager = try fx.cacheText();
    defer alloc.free(cache_after_eager);
    try testing.expectEqualStrings(cache_before_eager, cache_after_eager);
}

test "MCP-ASK-RUN a print run has nobody to ask, so an unapproved tool is refused and nothing starts" {
    const alloc = testing.allocator;
    var fx = try Fixture.init(alloc);
    defer fx.deinit();
    try fx.writeMcp(&.{"docs"}, "direct", false);
    {
        var requests: std.ArrayList([]u8) = .empty;
        defer freeRequests(alloc, &requests);
        var run = try fx.runWith(&.{sseResponse(text_sse)}, &.{ "-p", "warm up" }, &requests);
        defer run.deinit(alloc);
        if (run.code != 0) run.show("fill");
        try testing.expectEqual(@as(u8, 0), run.code);
    }
    try fx.clearStarts();
    const call_sse = try toolCallSse(alloc, "mcp__docs__echo", "{\"text\":\"hi\"}");
    defer alloc.free(call_sse);
    for ([_][]const []const u8{ &.{ "-p", "call docs" }, &.{ "--mode", "json", "call docs" } }) |argv| {
        var requests: std.ArrayList([]u8) = .empty;
        defer freeRequests(alloc, &requests);
        var run = try fx.runWith(&.{ sseResponse(call_sse), sseResponse(text_sse) }, argv, &requests);
        defer run.deinit(alloc);
        if (run.code != 0) run.show("refused");
        try testing.expectEqual(@as(u8, 0), run.code);
        try testing.expectEqual(@as(usize, 2), requests.items.len);
        try expectIn(requests.items[1], "mcp: tool not approved", run, "the second request");
        try testing.expectEqual(@as(usize, 0), try fx.starts());
    }
}

test "MCP-LAZY-RUN-2 a server that cannot start answers the model's call with an error that names it" {
    const alloc = testing.allocator;
    var fx = try Fixture.init(alloc);
    defer fx.deinit();
    try fx.writeMcp(&.{"broken"}, "direct", true);
    try fx.approve("broken", "echo");
    {
        var requests: std.ArrayList([]u8) = .empty;
        defer freeRequests(alloc, &requests);
        var run = try fx.runWith(&.{sseResponse(text_sse)}, &.{ "-p", "warm up" }, &requests);
        defer run.deinit(alloc);
        if (run.code != 0) run.show("fill");
        try testing.expectEqual(@as(u8, 0), run.code);
    }
    // Cached, and now it exits as soon as it starts.
    try iog.writeFile(fx.tmp.dir, "broken.flag", "exit");
    const call_sse = try toolCallSse(alloc, "mcp__broken__echo", "{\"text\":\"anyone there\"}");
    defer alloc.free(call_sse);
    var requests: std.ArrayList([]u8) = .empty;
    defer freeRequests(alloc, &requests);
    var run = try fx.runWith(&.{ sseResponse(call_sse), sseResponse(text_sse) }, &.{ "-p", "call broken" }, &requests);
    defer run.deinit(alloc);
    if (run.code != 0) run.show("broken");
    try testing.expectEqual(@as(u8, 0), run.code);
    try testing.expect(requests.items.len >= 2);
    // The tool result the model gets back names the server and says it could not start.
    try expectIn(requests.items[1], "mcp: server \\\"broken\\\" could not start: ", run, "the second request");
}

test "MCP-LAZY-RUN-3 the unreachable-tools warning prints whether the servers started or not" {
    const alloc = testing.allocator;
    var fx = try Fixture.init(alloc);
    defer fx.deinit();
    // Pi's default exposure, `codemode`, and a tool list without the codemode tool.
    try fx.writeMcp(&.{ "quiet", "calm" }, null, false);
    const warning = "MCP tools are only reachable from the codemode or tool_search tool, but neither is active; they cannot be called.";
    // Configured and started at launch (the cache is empty).
    {
        var requests: std.ArrayList([]u8) = .empty;
        defer freeRequests(alloc, &requests);
        var run = try fx.runWith(&.{sseResponse(text_sse)}, &.{ "--tools", "read", "-p", "hi" }, &requests);
        defer run.deinit(alloc);
        if (run.code != 0) run.show("started");
        try testing.expectEqual(@as(u8, 0), run.code);
        try testing.expectEqual(@as(usize, 2), try fx.starts());
        try expectIn(run.stderr, warning, run, "the stderr of a run whose servers started");
    }
    try fx.clearStarts();
    // Configured and declared from the cache: nothing starts, and the warning is the same.
    {
        var requests: std.ArrayList([]u8) = .empty;
        defer freeRequests(alloc, &requests);
        var run = try fx.runWith(&.{sseResponse(text_sse)}, &.{ "--tools", "read", "-p", "hi" }, &requests);
        defer run.deinit(alloc);
        if (run.code != 0) run.show("cached");
        try testing.expectEqual(@as(u8, 0), run.code);
        try testing.expectEqual(@as(usize, 0), try fx.starts());
        try expectIn(run.stderr, warning, run, "the stderr of a run whose servers did not start");
    }
    // `--no-mcp`: no configured server at all, so no warning about them.
    {
        var requests: std.ArrayList([]u8) = .empty;
        defer freeRequests(alloc, &requests);
        var run = try fx.runWith(&.{sseResponse(text_sse)}, &.{ "--no-mcp", "--tools", "read", "-p", "hi" }, &requests);
        defer run.deinit(alloc);
        if (run.code != 0) run.show("no-mcp");
        try testing.expectEqual(@as(u8, 0), run.code);
        try testing.expectEqual(@as(usize, 0), try fx.starts());
        try expectNotIn(run.stderr, "MCP tools are only reachable", run, "the stderr of a --no-mcp run");
    }
}
