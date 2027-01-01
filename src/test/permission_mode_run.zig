//! The permission modes through the real binary.
//!
//! Each test runs the built `pz` with a HOME and a Pi agent directory of its
//! own, in `repo/sub` of a small repository. The model is a stub on the loopback
//! interface: one answer calls four tools at once, the next one ends the turn.
//! What counts is which files are there afterwards, and what the model read.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const iog = @import("iog");
const build_options = @import("build_options");
const core = @import("../core.zig");
const config = @import("../app/config.zig");
const http_mock = @import("http_mock.zig");
const Mode = core.permission.Mode;

const Tool = struct { name: []const u8, args: []const u8 };

/// A new file in the working folder, one beside it, one through a link out of
/// it, and a command.
const batch = [_]Tool{
    .{ .name = "write", .args = "{\"path\":\"in.txt\",\"content\":\"x\"}" },
    .{ .name = "write", .args = "{\"path\":\"../other/up.txt\",\"content\":\"x\"}" },
    .{ .name = "write", .args = "{\"path\":\"out/link.txt\",\"content\":\"x\"}" },
    .{ .name = "bash", .args = "{\"command\":\"echo hi > shell.txt\"}" },
};
const leaves = [_][]const u8{ "repo/sub/in.txt", "repo/other/up.txt", "repo/other/link.txt", "repo/sub/shell.txt" };

/// One Anthropic answer that calls every tool of `tools`.
fn callsSse(arena: std.mem.Allocator, tools: []const Tool) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "event: message_start\n" ++
        "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"model\":\"claude-sonnet-4-5\",\"usage\":{\"input_tokens\":3,\"output_tokens\":1}}}\n\n");
    for (tools, 0..) |tool, at| try out.print(arena, "event: content_block_start\n" ++
        "data: {{\"type\":\"content_block_start\",\"index\":{d},\"content_block\":{{\"type\":\"tool_use\",\"id\":\"t{d}\",\"name\":\"{s}\"}}}}\n\n" ++
        "event: content_block_delta\n" ++
        "data: {{\"type\":\"content_block_delta\",\"index\":{d},\"delta\":{{\"type\":\"input_json_delta\",\"partial_json\":{f}}}}}\n\n" ++
        "event: content_block_stop\ndata: {{\"type\":\"content_block_stop\",\"index\":{d}}}\n\n", .{ at, at, tool.name, at, std.json.fmt(tool.args, .{}), at });
    try out.appendSlice(arena, "event: message_delta\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
        "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n");
    return out.items;
}

const text_sse =
    "event: message_start\n" ++
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_2\",\"model\":\"claude-sonnet-4-5\",\"usage\":{\"input_tokens\":3,\"output_tokens\":1}}}\n\n" ++
    "event: content_block_delta\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"all through\"}}\n\n" ++
    "event: message_delta\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
    "event: message_stop\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

fn sse(body: []const u8) http_mock.Response {
    return .{ .headers = &.{ "Content-Type: text/event-stream", "Connection: close" }, .body = body };
}

const Fixture = struct {
    arena: std.mem.Allocator,
    tmp: testing.TmpDir,
    server: http_mock.Server,
    thread: ?std.Thread,
    cwd: []const u8,
    agent_dir: []const u8,

    fn init(arena: std.mem.Allocator) !Fixture {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const dir = tmp.dir;
        for ([_][]const u8{ "home/.pi/agent", "home/.pz", "repo/.git", "repo/sub/.pz", "repo/other" }) |path| try iog.makePath(dir, path);
        try dir.symLink(iog.get(), "../other", "repo/sub/out", .{ .is_directory = true });
        var server = try http_mock.Server.initSeqOwned(testing.allocator, &.{ sse(try callsSse(arena, &batch)), sse(text_sse) });
        errdefer server.deinit();
        const url = try server.urlAlloc(arena, "");
        try iog.writeFile(dir, "home/.pi/agent/settings.json", "{\"defaultProvider\":\"anthropic\",\"defaultModel\":\"claude-sonnet-4-5\"}");
        try iog.writeFile(dir, "home/.pi/agent/auth.json", "{\"anthropic\":{\"type\":\"api_key\",\"key\":\"sk-ant-fake\"}}");
        try iog.writeFile(dir, "home/.pi/agent/models.json", try std.fmt.allocPrint(arena, "{{\"providers\":{{\"anthropic\":{{\"baseUrl\":\"{s}\"}}}}}}", .{url}));
        return .{
            .arena = arena,
            .tmp = tmp,
            .server = server,
            .thread = null,
            .cwd = try iog.realpathAlloc(arena, dir, "repo/sub"),
            .agent_dir = try iog.realpathAlloc(arena, dir, "home/.pi/agent"),
        };
    }

    fn deinit(self: *Fixture) void {
        self.server.deinit();
        self.tmp.cleanup();
    }

    /// The mode of a settings file: `home` is the person's, `repo/sub` the
    /// project's.
    fn setting(self: *Fixture, of: []const u8, mode: []const u8) !void {
        const path = try std.fs.path.join(self.arena, &.{ of, ".pz/settings.json" });
        try iog.writeFile(self.tmp.dir, path, try std.fmt.allocPrint(self.arena, "{{\"permissionMode\":\"{s}\",\"rpcUiTimeoutMs\":20000}}", .{mode}));
    }

    fn spawn(self: *Fixture, argv: []const []const u8, stdin: std.process.SpawnOptions.StdIo) !std.process.Child {
        var env = try iog.environMap(self.arena);
        const home = try iog.realpathAlloc(self.arena, self.tmp.dir, "home");
        try env.put("HOME", home);
        try env.put("PZ_SKIP_VERSION_CHECK", "1");
        // The developer's own profile must not reach the child.
        _ = env.swapRemove("PI_CODING_AGENT_DIR");
        _ = env.swapRemove("PZ_NATIVE");
        const full = try std.mem.concat(self.arena, []const u8, &.{ &.{try iog.realpathAlloc(self.arena, iog.cwd(), build_options.pz_bin_path)}, argv });
        const err_file = try self.tmp.dir.createFile(iog.get(), "stderr.txt", .{ .truncate = true });
        defer err_file.close(iog.get());
        return std.process.spawn(iog.get(), .{ .argv = full, .cwd = .{ .path = self.cwd }, .environ_map = &env, .stdin = stdin, .stdout = .pipe, .stderr = .{ .file = err_file } });
    }

    fn stderr(self: *Fixture) ![]const u8 {
        return self.tmp.dir.readFileAlloc(iog.get(), "stderr.txt", self.arena, .limited(256 * 1024));
    }

    /// Runs to the end, and gives the exit code.
    fn run(self: *Fixture, argv: []const []const u8) !u8 {
        const thread = try self.server.spawn();
        var child = try self.spawn(argv, .ignore);
        var reader = child.stdout.?.reader(iog.get(), &.{});
        _ = try reader.interface.discardRemaining();
        const term = try child.wait(iog.get());
        try self.server.join(thread);
        return term.exited;
    }

    fn made(self: *Fixture) [leaves.len]bool {
        var out: [leaves.len]bool = undefined;
        for (leaves, &out) |path, *there| there.* = if (self.tmp.dir.access(iog.get(), path, .{})) |_| true else |_| false;
        return out;
    }

    /// What the model read: one refusal for every file that is not there.
    fn expectRefusals(self: *Fixture, why: []const u8) !void {
        var missing: usize = 0;
        for (self.made()) |there| missing += @intFromBool(!there);
        try testing.expectEqual(@as(usize, 2), self.server.requestCount());
        try testing.expectEqual(missing, std.mem.count(u8, self.server.request(1), why));
    }
};

fn allowed(mode: Mode) [leaves.len]bool {
    return switch (mode) {
        .ask => .{ false, false, false, false },
        .accept_edits => .{ true, false, false, false },
        .full => .{ true, true, true, true },
    };
}

const nobody = "there is no person to ask";

test "PZZ-22-RUN print and json mode: the flag and the setting hold, and the model reads why" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // the link and the shell line
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const []const u8{ &.{ "-p", "go" }, &.{ "--mode", "json", "--prompt", "go" } }) |argv| for (std.enums.values(Mode)) |mode| for ([_]bool{ true, false }) |by_flag| {
        errdefer std.debug.print("{s} {s} flag {any}\n", .{ argv[0], @tagName(mode), by_flag });
        var fx = try Fixture.init(arena);
        defer fx.deinit();
        if (!by_flag) try fx.setting("home", core.permission.name(mode));
        const flag: []const []const u8 = if (by_flag) &.{ "--permission-mode", core.permission.name(mode) } else &.{};
        try testing.expectEqual(@as(u8, 0), try fx.run(try std.mem.concat(arena, []const u8, &.{ argv, &.{"--no-session"}, flag })));
        try testing.expectEqual(allowed(mode), fx.made());
        try fx.expectRefusals(nobody);
    };
}

test "PZZ-22-RUN nothing named is full, and a project cannot raise what the person set" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    for ([_]struct { user: ?[]const u8, project: ?[]const u8, want: Mode, said: bool = false }{
        .{ .user = null, .project = null, .want = .full },
        .{ .user = "ask", .project = "full", .want = .ask, .said = true },
        .{ .user = null, .project = "accept-edits", .want = .accept_edits },
    }) |case| {
        var fx = try Fixture.init(arena_state.allocator());
        defer fx.deinit();
        if (case.user) |mode| try fx.setting("home", mode);
        if (case.project) |mode| try fx.setting("repo/sub", mode);
        try testing.expectEqual(@as(u8, 0), try fx.run(&.{ "-p", "go", "--no-session" }));
        try testing.expectEqual(allowed(case.want), fx.made());
        try testing.expectEqual(case.said, std.mem.indexOf(u8, try fx.stderr(), "\"permissionMode\" of a project's settings is not used") != null);
    }
}

test "PZZ-22-RUN a mode that does not exist stops the run and names the three" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    for ([_]?[]const u8{ "acceptEdits", null }) |flag| {
        var fx = try Fixture.init(arena_state.allocator());
        defer fx.deinit();
        if (flag == null) try fx.setting("repo/sub", "never");
        const argv: []const []const u8 = if (flag) |name| &.{ "-p", "go", "--permission-mode", name } else &.{ "-p", "go" };
        var child = try fx.spawn(argv, .ignore);
        try testing.expect((try child.wait(iog.get())).exited != 0);
        const said = try fx.stderr();
        try testing.expect(std.mem.indexOf(u8, said, "ask, accept-edits, full") != null);
        try testing.expectEqual([_]bool{ false, false, false, false }, fx.made());
    }
}

test "PZZ-22-RUN an rpc client is asked, one question at a time, and its answers hold" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]Mode{ .ask, .accept_edits }) |mode| {
        var fx = try Fixture.init(arena);
        defer fx.deinit();
        const thread = try fx.server.spawn();
        var child = try fx.spawn(&.{ "--mode", "rpc", "--no-session", "--permission-mode", core.permission.name(mode) }, .pipe);
        var reader = child.stdout.?.reader(iog.get(), try arena.alloc(u8, 256 * 1024));
        try iog.fileWriteAll(child.stdin.?, "{\"type\":\"prompt\",\"id\":\"go\",\"message\":\"go\"}\n");
        var questions: std.ArrayList([]const u8) = .empty;
        while (true) {
            const line = try reader.interface.takeDelimiterExclusive('\n');
            reader.interface.toss(1);
            if (std.mem.startsWith(u8, line, "{\"type\":\"agent_settled\"")) break;
            if (std.mem.indexOf(u8, line, "\"extension_ui_request\"") == null) continue;
            const record = (try std.json.parseFromSliceLeaky(std.json.Value, arena, try arena.dupe(u8, line), .{})).object;
            const title = record.get("title").?.string;
            try questions.append(arena, title);
            // The client lets the command and the file beside the folder through.
            const yes = std.mem.indexOf(u8, title, "bash `echo hi > shell.txt`") != null or std.mem.indexOf(u8, title, "/repo/other/up.txt") != null;
            try iog.fileWriteAll(child.stdin.?, try std.fmt.allocPrint(arena, "{{\"type\":\"extension_ui_response\",\"id\":\"{s}\",\"value\":\"{s}\"}}\n", .{ record.get("id").?.string, if (yes) "Approve" else "Deny" }));
        }
        child.stdin.?.close(iog.get());
        child.stdin = null;
        _ = reader.interface.discardRemaining() catch {};
        try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try child.wait(iog.get()));
        try fx.server.join(thread);
        try testing.expectEqual(@as(usize, if (mode == .ask) 4 else 3), questions.items.len);
        try testing.expectEqual([_]bool{ mode == .accept_edits, true, false, true }, fx.made());
        try fx.expectRefusals("the person was asked and did not approve");
    }
}

test "PZZ-22-RUN a child agent works in its parent's mode" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const alloc = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const before = core.permission.current();
    defer core.permission.setCurrent(before);
    const exe = try iog.realpathAlloc(arena, iog.cwd(), build_options.pz_bin_path);
    for (std.enums.values(Mode)) |mode| {
        var fx = try Fixture.init(arena);
        defer fx.deinit();
        // The child starts where its parent works, and reads the same project.
        var sub = try fx.tmp.dir.openDir(iog.get(), "repo/sub", .{});
        defer sub.close(iog.get());
        var guard = try @import("../core/tools/path_guard.zig").CwdGuard.enter(sub);
        defer guard.deinit();
        var env = try config.Env.fromProcess(alloc);
        defer env.deinit(alloc);
        const resolved = try core.policy.loadResolved(alloc, fx.cwd, env.home);
        defer core.policy.deinitResolved(alloc, resolved);

        core.permission.setCurrent(mode);
        var child = try core.agent.ChildProc.spawnAgentAt(alloc, exe, "worker", resolved.hash_hex[0..]);
        defer child.deinit();
        _ = try child.connect();
        const thread = try fx.server.spawn();
        const got = try child.runReq(.{ .id = "subagent-0", .prompt = "go", .pi_profile = fx.agent_dir });
        try fx.server.join(thread);
        if (got.err) |err| {
            std.debug.print("the child failed: {s}\n", .{err.message});
            return error.TestUnexpectedResult;
        }
        try testing.expectEqual(core.agent.Stop.done, got.done.?.stop);
        try testing.expectEqual(allowed(mode), fx.made());
        try fx.expectRefusals(nobody);
    }
}
