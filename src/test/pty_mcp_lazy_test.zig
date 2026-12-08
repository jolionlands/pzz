//! MCP lazy start over a real terminal (plan batch 3).
//!
//! The real `pz` binary runs with twelve configured stdio servers (the repository's stub,
//! `mcp_mock_server.zig`, which leaves one file per process in a directory) and the loopback
//! chat-completions stub of `pty_win_kit.zig`. ConPTY on Windows, forkpty on POSIX.
//!
//! One print run fills the tool cache. Then:
//! * a session that uses no tool starts no MCP server at all, and its status row says the twelve
//!   servers are not started;
//! * a session whose model calls one tool starts exactly that tool's server.
const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const iog = @import("iog");
const harness = @import("pty_harness.zig");
const kit = @import("pty_win_kit.zig");
const config = @import("../core/mcp/config.zig");
const trust = @import("../core/mcp/trust.zig");

const is_win = builtin.os.tag == .windows;
const H = harness.tui;
const InteractiveStep = H.InteractiveStep;

/// The startup needle: the ConPTY screen shows the footer's context gauge, the POSIX one Pi's
/// short help line (`pty_footer_cycle_test.zig`).
const ready = if (is_win) "%/" else "startup help";
const enter = if (is_win) "\r" else "\n";
const ctrl_c = "\x03";
const cols: u16 = 120;
const rows: u16 = 40;
const server_count = 12;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    home: []const u8,
    cwd: []const u8,
    profile: []const u8,
    starts_dir: []const u8,
    mcp_path: []const u8,
    stub: kit.Stub,
    args: [12][]const u8 = undefined,

    fn init(alloc: std.mem.Allocator, turns: []const []const u8) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try iog.makePath(tmp.dir, "home/.pz");
        try iog.makePath(tmp.dir, "profile");
        try iog.makePath(tmp.dir, "starts");
        var arena = std.heap.ArenaAllocator.init(alloc);
        errdefer arena.deinit();
        const a = arena.allocator();
        const cwd = try iog.realpathAlloc(a, tmp.dir, ".");
        const home = try iog.realpathAlloc(a, tmp.dir, "home");
        const profile = try iog.realpathAlloc(a, tmp.dir, "profile");
        const starts_dir = try iog.realpathAlloc(a, tmp.dir, "starts");
        var stub = kit.Stub{
            .server = try (try iog.net.parseIp("127.0.0.1", 0)).listen(iog.get(), .{ .reuse_address = true }),
            .turns = turns,
        };
        errdefer stub.deinit();
        const model_json = try std.fmt.allocPrint(
            a,
            "{{\"providers\":{{\"acme\":{{\"baseUrl\":\"http://127.0.0.1:{d}/v1\",\"api\":\"openai-completions\",\"apiKey\":\"sk-x\"," ++
                "\"models\":[{{\"id\":\"m\",\"contextWindow\":32000,\"maxTokens\":4096}}]}}}}}}",
            .{stub.port()},
        );
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/settings.json", .data = "{}" });
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/models.json", .data = model_json });
        // Twelve servers, their tools declared to the model directly, each recording its starts.
        const server_path = try iog.realpathAlloc(a, iog.cwd(), build_options.mcp_mock_server_path);
        var doc: std.Io.Writer.Allocating = .init(a);
        try doc.writer.writeAll("{\"mcpServers\":{");
        for (0..server_count) |at| {
            if (at != 0) try doc.writer.writeAll(",");
            try doc.writer.print("\"s{d:0>2}\":{{\"command\":{f},\"args\":[\"--starts\",{f}],\"exposure\":\"direct\",\"timeout\":20}}", .{
                at + 1, std.json.fmt(server_path, .{}), std.json.fmt(starts_dir, .{}),
            });
        }
        try doc.writer.writeAll("}}");
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/mcp.json", .data = doc.written() });
        // The model's one call is to `s07`'s `echo`, which the operator approved.
        var parsed = try config.parseDocument(a, doc.written(), null);
        defer parsed.deinit();
        const cfg = parsed.find("s07") orelse return error.TestUnexpectedResult;
        var store = trust.Store{ .alloc = a, .path = try std.fs.path.join(a, &.{ home, trust.trust_rel_path }) };
        try store.approve(config.trustRecord(cfg), "echo");
        try store.save();
        return .{
            .tmp = tmp,
            .arena = arena,
            .home = home,
            .cwd = cwd,
            .profile = profile,
            .starts_dir = starts_dir,
            .mcp_path = try std.fs.path.join(a, &.{ profile, "mcp.json" }),
            .stub = stub,
        };
    }

    fn deinit(self: *Fixture) void {
        self.stub.deinit();
        self.arena.deinit();
        self.tmp.cleanup();
    }

    fn argv(self: *Fixture) []const []const u8 {
        self.args = .{ "--pi-profile", self.profile, "--tui-mode", "regular", "--offline", "--provider", "acme", "--model", "m", "--no-session", "-e", self.mcp_path };
        return &self.args;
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
        defer names.deinit(std.testing.allocator);
        var dir = try iog.cwd().openDir(iog.get(), self.starts_dir, .{ .iterate = true });
        defer dir.close(iog.get());
        var it = dir.iterate();
        while (try it.next(iog.get())) |entry| try names.append(std.testing.allocator, try self.arena.allocator().dupe(u8, entry.name));
        for (names.items) |name| try dir.deleteFile(iog.get(), name);
    }

    /// The print run that fills the cache: every server starts once.
    fn fill(self: *Fixture, alloc: std.mem.Allocator, env: *const std.process.Environ.Map) !void {
        const exe = try iog.realpathAlloc(alloc, iog.cwd(), build_options.pz_bin_path);
        defer alloc.free(exe);
        var full: [15][]const u8 = undefined;
        full[0] = exe;
        @memcpy(full[1..13], self.argv());
        full[13] = "-p";
        full[14] = "warm up";
        const out_file = try self.tmp.dir.createFile(iog.get(), "fill-stdout.txt", .{ .truncate = true });
        defer out_file.close(iog.get());
        const err_file = try self.tmp.dir.createFile(iog.get(), "fill-stderr.txt", .{ .truncate = true });
        defer err_file.close(iog.get());
        var child = try std.process.spawn(iog.get(), .{
            .argv = &full,
            .cwd = .{ .path = self.cwd },
            .environ_map = env,
            .stdin = .ignore,
            .stdout = .{ .file = out_file },
            .stderr = .{ .file = err_file },
        });
        const term = try child.wait(iog.get());
        switch (term) {
            .exited => |code| if (code != 0) {
                const text = try self.tmp.dir.readFileAlloc(iog.get(), "fill-stderr.txt", alloc, .limited(64 * 1024));
                defer alloc.free(text);
                std.debug.print("MCP-LAZY-PTY: the fill run exited {d}: {s}\n", .{ code, text });
                return error.TestUnexpectedResult;
            },
            else => return error.TestUnexpectedResult,
        }
    }
};

test "MCP-LAZY-PTY no MCP server starts until a tool is used, then only that tool's server" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    // Turn 1 answers the fill run; turns 2 and 3 are the second session's tool call and answer.
    const turns = [_][]const u8{
        try kit.textTurn(a, &.{"Warm."}),
        try kit.toolCallTurn(a, "mcp__s07__echo", "{\"text\":\"pty lazy\"}", "call_1"),
        try kit.textTurn(a, &.{"PTY lazy done."}),
    };
    var fx = try Fixture.init(alloc, &turns);
    defer fx.deinit();
    var env = try H.baseEnv(alloc, fx.home);
    defer env.deinit();
    if (comptime is_win) {
        harness.conpty.screen_cols = cols;
        harness.conpty.screen_rows = rows;
    } else {
        harness.tui.initial_cols = cols;
        harness.tui.initial_rows = rows;
    }
    const thread = try std.Thread.spawn(.{}, kit.Stub.serve, .{&fx.stub});
    var joined = false;
    defer if (!joined) fx.stub.pokeJoin(thread);

    try fx.fill(alloc, &env);
    try std.testing.expectEqual(@as(usize, server_count), try fx.starts());
    try fx.clearStarts();

    // A session that calls no tool: the cache declares the tools and nothing starts.
    const idle_steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
        .{ .wait_for = .{ .text = "12 not started", .timeout_ms = 15000 } },
        .{ .snapshot = "idle" },
        // Time for any start that would have been launched anyway.
        .{ .sleep = 1500 },
        .{ .inject = ctrl_c ++ ctrl_c },
        .{ .sleep = 900 },
    };
    var idle = try H.runPtyInteractive(alloc, fx.cwd, &env, fx.argv(), &idle_steps);
    defer idle.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), idle.snapshots.len);
    try std.testing.expect(std.mem.indexOf(u8, idle.snapshots[0].grid, "\u{2713} 12 MCP servers \u{00b7} 72 tools \u{00b7} 12 not started") != null);
    try std.testing.expectEqual(@as(usize, 0), try fx.starts());

    // A session whose model calls `s07`'s `echo`: that server, and only that one, starts.
    const call_steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
        .{ .inject = "use the echo tool" },
        .{ .sleep = 300 },
        .{ .inject = enter },
        .{ .wait_for = .{ .text = "PTY lazy done.", .timeout_ms = 30000 } },
        .{ .snapshot = "called" },
        .{ .inject = ctrl_c ++ ctrl_c },
        .{ .sleep = 900 },
    };
    var called = try H.runPtyInteractive(alloc, fx.cwd, &env, fx.argv(), &call_steps);
    defer called.deinit(alloc);
    fx.stub.pokeJoin(thread);
    joined = true;
    try std.testing.expectEqual(@as(usize, 1), called.snapshots.len);
    try std.testing.expect(std.mem.indexOf(u8, called.snapshots[0].grid, "PTY lazy done.") != null);
    try std.testing.expectEqual(@as(usize, 1), try fx.starts());
}
