//! UXJ-13: draw first, connect concurrently, wait like Pi.
//!
//! The real `pz` binary runs in a pseudo console against the loopback
//! provider stub of `pty_win_kit.zig`, with a stdio MCP server from
//! `src/test/mcp_mock_server.zig` that waits three seconds before every
//! reply. No provider is called and no credential is read.
//!
//! The item: pz used to connect every MCP server before it drew anything, so
//! the first frame waited for the slowest server. Pi 1.4.0
//! (`dist/extensions/mcp/index.js:971-1062`) connects in the background, so
//! the first frame is up before any server is contacted; the first prompt
//! waits for the servers whose tools are declared directly, at most 10 s.
//!
//! `-p` keeps its old output: the print mode starts the servers
//! synchronously and prints exactly what it printed before.
const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const iog = @import("iog");
const harness = @import("pty_harness.zig");
const kit = @import("pty_win_kit.zig");

const is_win = builtin.os.tag == .windows;
const H = harness.tui;
const InteractiveStep = H.InteractiveStep;

/// The startup needle: the footer's context percentage.
const ready = "%/";
const ctrl_c = "\x03";
const cols: u16 = 120;
const rows: u16 = 40;

/// How long the stub server waits before answering: long enough that the
/// first frame and its status row are on screen while it is still silent.
const slow_ms = "3000";

const Fixture = struct {
    tmp: std.testing.TmpDir,
    alloc: std.mem.Allocator,
    home: []u8,
    cwd: []u8,
    profile: []u8,
    model_json: []u8,
    mcp_json: []u8,
    mcp_path: []u8,
    stub: kit.Stub,
    fs_args: [12][]const u8 = undefined,
    inline_args: [12][]const u8 = undefined,
    print_args: [12][]const u8 = undefined,

    fn init(alloc: std.mem.Allocator, turns: []const []const u8) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try iog.makePath(tmp.dir, "home/.pz");
        try iog.makePath(tmp.dir, "profile");
        const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
        errdefer alloc.free(cwd);
        const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
        errdefer alloc.free(home);
        const profile = try iog.realpathAlloc(alloc, tmp.dir, "profile");
        errdefer alloc.free(profile);
        var stub = kit.Stub{
            .server = try (try iog.net.parseIp("127.0.0.1", 0)).listen(iog.get(), .{ .reuse_address = true }),
            .turns = turns,
        };
        errdefer stub.deinit();
        const model_json = try std.fmt.allocPrint(
            alloc,
            "{{\"providers\":{{\"acme\":{{\"baseUrl\":\"http://127.0.0.1:{d}/v1\",\"api\":\"openai-completions\",\"apiKey\":\"sk-x\"," ++
                "\"models\":[{{\"id\":\"m\",\"contextWindow\":32000,\"maxTokens\":4096}}]}}}}}}",
            .{stub.port()},
        );
        errdefer alloc.free(model_json);
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/settings.json", .data = "{}" });
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/models.json", .data = model_json });
        // One stdio server, its tools declared to the model directly, that
        // waits `slow_ms` before every reply.
        const server_path = try iog.realpathAlloc(alloc, iog.cwd(), build_options.mcp_mock_server_path);
        defer alloc.free(server_path);
        const quoted_path = try std.json.Stringify.valueAlloc(alloc, server_path, .{});
        defer alloc.free(quoted_path);
        const mcp_json = try std.fmt.allocPrint(
            alloc,
            "{{\"mcpServers\":{{\"slow\":{{\"command\":{s},\"args\":[\"--slow\",\"{s}\"]," ++
                "\"exposure\":\"direct\",\"timeout\":20}}}}}}",
            .{ quoted_path, slow_ms },
        );
        errdefer alloc.free(mcp_json);
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/mcp.json", .data = mcp_json });
        const mcp_path = try std.fs.path.join(alloc, &.{ profile, "mcp.json" });
        errdefer alloc.free(mcp_path);
        return .{ .tmp = tmp, .alloc = alloc, .home = home, .cwd = cwd, .profile = profile, .model_json = model_json, .mcp_json = mcp_json, .mcp_path = mcp_path, .stub = stub };
    }

    fn deinit(self: *Fixture) void {
        self.stub.deinit();
        self.alloc.free(self.mcp_path);
        self.alloc.free(self.mcp_json);
        self.alloc.free(self.model_json);
        self.alloc.free(self.home);
        self.alloc.free(self.cwd);
        self.alloc.free(self.profile);
        self.tmp.cleanup();
    }

    fn argvFullscreen(self: *Fixture) []const []const u8 {
        self.fs_args = .{ "--pi-profile", self.profile, "--tui-mode", "fullscreen", "--offline", "--provider", "acme", "--model", "m", "--no-session", "-e", self.mcp_path };
        return &self.fs_args;
    }

    fn argvInline(self: *Fixture) []const []const u8 {
        self.inline_args = .{ "--pi-profile", self.profile, "--tui-mode", "regular", "--offline", "--provider", "acme", "--model", "m", "--no-session", "-e", self.mcp_path };
        return &self.inline_args;
    }
};

/// The turns of a print-mode run: one answer, no tool call.
fn printTurns(alloc: std.mem.Allocator) ![]u8 {
    const texts = [_][]const u8{"Stub reply: ok.\n"};
    return kit.textTurn(alloc, &texts);
}

test "UXJ-13 PTY fullscreen: the first frame is drawn while a slow server is still connecting" {
    if (comptime !is_win) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var fx = try Fixture.init(alloc, &.{});
    defer fx.deinit();
    var env = try H.baseEnv(alloc, fx.home);
    defer env.deinit();
    harness.conpty.screen_cols = cols;
    harness.conpty.screen_rows = rows;

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
        // The server answers three seconds after it is contacted, so the
        // status row below is on screen while it is still silent: pz drew its
        // frame before the server connected.
        .{ .wait_for = .{ .text = "connecting 1 MCP server", .timeout_ms = 15000 } },
        .{ .snapshot = "first" },
        .{ .wait_for = .{ .text = "1 MCP server \u{00b7}", .timeout_ms = 25000 } },
        .{ .snapshot = "connected" },
        .{ .inject = ctrl_c ++ ctrl_c },
        .{ .sleep = 900 },
    };
    const thread = try std.Thread.spawn(.{}, kit.Stub.serve, .{&fx.stub});
    var out = H.runPtyInteractive(alloc, fx.cwd, &env, fx.argvFullscreen(), &steps) catch |err| {
        fx.stub.pokeJoin(thread);
        return err;
    };
    defer out.deinit(alloc);
    fx.stub.pokeJoin(thread);

    try std.testing.expectEqual(@as(usize, 2), out.snapshots.len);
    const first = out.snapshots[0].grid;
    try std.testing.expect(std.mem.indexOf(u8, first, "connecting 1 MCP server") != null);
    try std.testing.expect(std.mem.indexOf(u8, first, "1 MCP server \u{00b7}") == null);
    const connected = out.snapshots[1].grid;
    try std.testing.expect(std.mem.indexOf(u8, connected, "\u{2713} 1 MCP server \u{00b7} 6 tools") != null);
}

test "UXJ-13 PTY inline: the first frame is drawn while a slow server is still connecting" {
    const alloc = std.testing.allocator;
    var fx = try Fixture.init(alloc, &.{});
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

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
        .{ .wait_for = .{ .text = "connecting 1 MCP server", .timeout_ms = 15000 } },
        .{ .snapshot = "first" },
        .{ .wait_for = .{ .text = "1 MCP server \u{00b7}", .timeout_ms = 25000 } },
        .{ .snapshot = "connected" },
        .{ .sleep = 400 },
        .{ .snapshot = "readable" },
        .{ .inject = ctrl_c ++ ctrl_c },
        .{ .sleep = 900 },
    };
    const thread = try std.Thread.spawn(.{}, kit.Stub.serve, .{&fx.stub});
    var out = H.runPtyInteractive(alloc, fx.cwd, &env, fx.argvInline(), &steps) catch |err| {
        fx.stub.pokeJoin(thread);
        return err;
    };
    defer out.deinit(alloc);
    fx.stub.pokeJoin(thread);

    try std.testing.expectEqual(@as(usize, 3), out.snapshots.len);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[0].grid, "connecting 1 MCP server") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[1].grid, "\u{2713} 1 MCP server \u{00b7} 6 tools") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[2].grid, "\u{2713} 1 MCP server \u{00b7} 6 tools") != null);
}

test "UXJ-13 print mode: a slow MCP server does not change -p output" {
    if (comptime !is_win) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const turn = try printTurns(alloc);
    defer alloc.free(turn);
    var fx = try Fixture.init(alloc, &.{turn});
    defer fx.deinit();
    var env = try H.baseEnv(alloc, fx.home);
    defer env.deinit();

    const exe = try iog.realpathAlloc(alloc, iog.cwd(), build_options.pz_bin_path);
    defer alloc.free(exe);
    const argv = [_][]const u8{
        exe,          "--pi-profile", fx.profile, "--offline", "--provider", "acme",
        "--model",    "m",            "--no-session", "-e",     fx.mcp_path,
        "-p",         "hi",
    };
    const thread = try std.Thread.spawn(.{}, kit.Stub.serve, .{&fx.stub});
    const out_file = try fx.tmp.dir.createFile(iog.get(), "stdout.txt", .{ .truncate = true });
    defer out_file.close(iog.get());
    const err_file = try fx.tmp.dir.createFile(iog.get(), "stderr.txt", .{ .truncate = true });
    defer err_file.close(iog.get());
    var child = std.process.spawn(iog.get(), .{
        .argv = &argv,
        .cwd = .{ .path = fx.cwd },
        .environ_map = &env,
        .stdin = .ignore,
        .stdout = .{ .file = out_file },
        .stderr = .{ .file = err_file },
    }) catch |err| {
        fx.stub.pokeJoin(thread);
        return err;
    };
    const term = child.wait(iog.get()) catch |err| {
        fx.stub.pokeJoin(thread);
        return err;
    };
    fx.stub.pokeJoin(thread);
    switch (term) {
        .exited => |code| try std.testing.expectEqual(@as(u8, 0), code),
        else => return error.TestUnexpectedResult,
    }
    const stdout_text = try fx.tmp.dir.readFileAlloc(iog.get(), "stdout.txt", alloc, .limited(256 * 1024));
    defer alloc.free(stdout_text);
    // The answer, and nothing the new status row could have added: a print
    // run never draws a status row.
    try std.testing.expect(std.mem.indexOf(u8, stdout_text, "MCP server") == null);
    try std.testing.expect(std.mem.indexOf(u8, stdout_text, "connecting") == null);
    try std.testing.expect(std.mem.indexOf(u8, stdout_text, "Stub reply: ok.") != null);
}
