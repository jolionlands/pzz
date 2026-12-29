//! The approval question of an MCP tool, answered from the keyboard of a real
//! terminal.
//!
//! The real `pz` binary runs with one configured stdio server (the repository's
//! stub, `mcp_mock_server.zig`, which leaves one file per process in a
//! directory), the loopback chat-completions stub of `pty_win_kit.zig` and no
//! approval at all. ConPTY on Windows, forkpty on POSIX.
const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const iog = @import("iog");
const harness = @import("pty_harness.zig");
const kit = @import("pty_win_kit.zig");

const is_win = builtin.os.tag == .windows;
const H = harness.tui;
const Step = H.InteractiveStep;

/// The startup needle (`pty_footer_cycle_test.zig`).
const ready = if (is_win) "%/" else "startup help";
const enter = if (is_win) "\r" else "\n";
/// The question's last row is one step up from its first.
const to_submit = "\x1b[A";
const ctrl_c = "\x03";

const Fixture = struct {
    tmp: std.testing.TmpDir,
    arena: std.mem.Allocator,
    env: std.process.Environ.Map,
    args: []const []const u8,

    fn path(self: *Fixture, sub: []const u8) ![]const u8 {
        return iog.realpathAlloc(self.arena, self.tmp.dir, sub);
    }

    fn init(arena: std.mem.Allocator) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        for ([_][]const u8{ "home/.pz", "profile", "starts", "site/.git", "site/src", "other" }) |dir| try iog.makePath(tmp.dir, dir);
        const profile = try iog.realpathAlloc(arena, tmp.dir, "profile");
        const mcp = try std.fs.path.join(arena, &.{ profile, "mcp.json" });
        for ([_][2][]const u8{
            .{ "profile/settings.json", "{}" },
            .{ "profile/mcp.json", try std.fmt.allocPrint(arena, "{{\"mcpServers\":{{\"docs\":{{\"command\":{f},\"args\":[\"--starts\",{f}],\"exposure\":\"direct\",\"timeout\":20}}}}}}", .{
                std.json.fmt(try iog.realpathAlloc(arena, iog.cwd(), build_options.mcp_mock_server_path), .{}),
                std.json.fmt(try iog.realpathAlloc(arena, tmp.dir, "starts"), .{}),
            }) },
        }) |file| try tmp.dir.writeFile(iog.get(), .{ .sub_path = file[0], .data = file[1] });
        if (comptime is_win) {
            harness.conpty.screen_cols = 120;
            harness.conpty.screen_rows = 40;
        } else {
            harness.tui.initial_cols = 120;
            harness.tui.initial_rows = 40;
        }
        return .{
            .tmp = tmp,
            .arena = arena,
            .env = try H.baseEnv(std.testing.allocator, try iog.realpathAlloc(arena, tmp.dir, "home")),
            .args = try arena.dupe([]const u8, &.{ "--pi-profile", profile, "--offline", "--provider", "acme", "--model", "m", "--no-session", "-e", mcp }),
        };
    }

    fn deinit(self: *Fixture) void {
        self.env.deinit();
        self.tmp.cleanup();
    }

    /// One session in `cwd`: every step list is one prompt, sent when the one
    /// before is through, and the model calls the tool for each. The last
    /// screen comes back.
    fn session(self: *Fixture, cwd: []const u8, prompts: []const []const Step) ![]const u8 {
        // A model of its own: a session that closes its connection hard ends
        // the stub it talked to.
        var turns: std.ArrayList([]const u8) = .empty;
        for (0..prompts.len) |at| try turns.appendSlice(self.arena, &.{
            try kit.toolCallTurn(self.arena, "mcp__docs__echo", "{\"text\":\"from the terminal\"}", "call_1"),
            try kit.textTurn(self.arena, &.{try std.fmt.allocPrint(self.arena, "Answer {d}.", .{at + 1})}),
        });
        var stub = kit.Stub{
            .server = try (try iog.net.parseIp("127.0.0.1", 0)).listen(iog.get(), .{ .reuse_address = true }),
            .turns = turns.items,
        };
        defer stub.deinit();
        const models = try std.fmt.allocPrint(self.arena, "{{\"providers\":{{\"acme\":{{\"baseUrl\":\"http://127.0.0.1:{d}/v1\",\"api\":\"openai-completions\",\"apiKey\":\"sk-x\"," ++
            "\"models\":[{{\"id\":\"m\",\"contextWindow\":32000,\"maxTokens\":4096}}]}}}}}}", .{stub.port()});
        try self.tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/models.json", .data = models });
        const thread = try std.Thread.spawn(.{}, kit.Stub.serve, .{&stub});
        defer stub.pokeJoin(thread);

        var steps: std.ArrayList(Step) = .empty;
        try steps.append(self.arena, .{ .wait_for = .{ .text = ready, .timeout_ms = 30000 } });
        for (prompts) |prompt| {
            try steps.appendSlice(self.arena, &.{ .{ .inject = "use the docs" }, .{ .sleep = 300 }, .{ .inject = enter } });
            try steps.appendSlice(self.arena, prompt);
        }
        try steps.appendSlice(self.arena, &.{ .{ .snapshot = "end" }, .{ .inject = ctrl_c ++ ctrl_c }, .{ .sleep = 900 } });
        var out = try H.runPtyInteractive(std.testing.allocator, try self.path(cwd), &self.env, self.args, steps.items);
        defer out.deinit(std.testing.allocator);
        return self.arena.dupe(u8, out.snapshots[out.snapshots.len - 1].grid);
    }

    /// The servers started since the last call.
    fn starts(self: *Fixture) !usize {
        var dir = try self.tmp.dir.openDir(iog.get(), "starts", .{ .iterate = true });
        defer dir.close(iog.get());
        var names: std.ArrayList([]const u8) = .empty;
        var it = dir.iterate();
        while (try it.next(iog.get())) |entry| try names.append(self.arena, try self.arena.dupe(u8, entry.name));
        for (names.items) |name| try dir.deleteFile(iog.get(), name);
        return names.items.len;
    }
};

test "MCP-ASK-PTY an unapproved tool asks, always holds in its project, and refuse starts nothing" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fx = try Fixture.init(arena);
    defer fx.deinit();

    // The question names the tool, its arguments and the three answers. "Always"
    // covers the second call of the same session.
    const first = try fx.session("site/src", &.{
        &.{
            .{ .wait_for = .{ .text = "Allow this MCP tool?", .timeout_ms = 30000 } },
            .{ .wait_for = .{ .text = "Run mcp docs echo with {\"text\":\"from the terminal\"}?", .timeout_ms = 5000 } },
            .{ .wait_for = .{ .text = "[ ] Allow once", .timeout_ms = 5000 } },
            .{ .wait_for = .{ .text = "[ ] Refuse", .timeout_ms = 5000 } },
            .{ .inject = "2" },
            .{ .wait_for = .{ .text = "[x] Allow always in this project", .timeout_ms = 5000 } },
            .{ .inject = to_submit },
            .{ .sleep = 200 },
            .{ .inject = enter },
            .{ .wait_for = .{ .text = "Answer 1.", .timeout_ms = 30000 } },
        },
        &.{.{ .wait_for = .{ .text = "Answer 2.", .timeout_ms = 30000 } }},
    });
    try std.testing.expect(std.mem.indexOf(u8, first, "tool not approved") == null);
    try std.testing.expect(try fx.starts() > 0);

    // The answer is on disk, for the repository around the working directory.
    const raw = try fx.tmp.dir.readFileAlloc(iog.get(), "home/.pz/mcp-trust.json", arena, .limited(64 * 1024));
    const store = (try std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{})).object;
    try std.testing.expectEqual(@as(usize, 0), store.get("servers").?.object.count());
    const projects = store.get("projects").?.object;
    try std.testing.expectEqual(@as(usize, 1), projects.count());
    const tools = projects.get(try fx.path("site")).?.object.get("docs").?.object.get("tools").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), tools.len);
    try std.testing.expectEqualStrings("echo", tools[0].string);

    // A new session of the project does not ask.
    _ = try fx.session("site", &.{&.{.{ .wait_for = .{ .text = "Answer 1.", .timeout_ms = 30000 } }}});
    try std.testing.expectEqual(@as(usize, 1), try fx.starts());

    // Another directory asks again. Refused, the server is not even started.
    const refused = try fx.session("other", &.{&.{
        .{ .wait_for = .{ .text = "Allow this MCP tool?", .timeout_ms = 30000 } },
        .{ .inject = "3" },
        .{ .wait_for = .{ .text = "[x] Refuse", .timeout_ms = 5000 } },
        .{ .inject = to_submit },
        .{ .sleep = 200 },
        .{ .inject = enter },
        .{ .wait_for = .{ .text = "Answer 1.", .timeout_ms = 30000 } },
    }});
    try std.testing.expect(std.mem.indexOf(u8, refused, "mcp: tool not approved") != null);
    try std.testing.expectEqual(@as(usize, 0), try fx.starts());
}
