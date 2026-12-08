//! UXJ-14: say what MCP is doing.
//!
//! One dim status row, where pz shows its other transient status, driven by
//! the frame clock the TUI already has:
//!
//!   * while servers connect: `⠋ connecting 1 MCP server…` with the existing
//!     spinner;
//!   * when every server is connected: `✓ 1 MCP server · 6 tools` for a few
//!     frames, then nothing;
//!   * with a failure: `0/1 MCP servers · 1 failed: broken (CommandFailed)`,
//!     which stays until the next prompt;
//!   * no servers at all: nothing.
//!
//! Every test runs the real `pz` binary in a pseudo console, against the
//! loopback provider stub and a stdio MCP server from
//! `src/test/mcp_mock_server.zig`. No provider is called and no credential is
//! read.
const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const iog = @import("iog");
const harness = @import("pty_harness.zig");
const kit = @import("pty_win_kit.zig");

const is_win = builtin.os.tag == .windows;
const H = harness.tui;
const InteractiveStep = H.InteractiveStep;

const ready = "%/";
const ctrl_c = "\x03";
const cols: u16 = 120;
const rows: u16 = 40;

/// The row texts this item is about. `\u{2026}` is Pi's ellipsis.
const connecting_text = "connecting 1 MCP server\u{2026}";
const check_text = "\u{2713} 1 MCP server \u{00b7} 6 tools";

const Fixture = struct {
    tmp: std.testing.TmpDir,
    alloc: std.mem.Allocator,
    home: []u8,
    cwd: []u8,
    profile: []u8,
    models: []u8,
    /// The absolute path of the MCP document, when the fixture wrote one.
    mcp_path: []u8,
    fs_args: [12][]const u8 = undefined,
    quiet_args: [11][]const u8 = undefined,
    inline_args: [12][]const u8 = undefined,
    stub: kit.Stub,

    /// `kind` picks the MCP document: a server that waits a second and a half,
    /// a server whose command does not exist, or no server at all.
    const Kind = enum { slow, broken, none };

    fn init(alloc: std.mem.Allocator, turns: []const []const u8, kind: Kind) !Fixture {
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
        const models = try std.fmt.allocPrint(
            alloc,
            "{{\"providers\":{{\"acme\":{{\"baseUrl\":\"http://127.0.0.1:{d}/v1\",\"api\":\"openai-completions\",\"apiKey\":\"sk-x\"," ++
                "\"models\":[{{\"id\":\"m\",\"contextWindow\":32000,\"maxTokens\":4096}}]}}}}}}",
            .{stub.port()},
        );
        errdefer alloc.free(models);
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/settings.json", .data = "{}" });
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/models.json", .data = models });
        switch (kind) {
            .none => {},
            .slow => {
                const server_path = try iog.realpathAlloc(alloc, iog.cwd(), build_options.mcp_mock_server_path);
                defer alloc.free(server_path);
                const quoted = try std.json.Stringify.valueAlloc(alloc, server_path, .{});
                defer alloc.free(quoted);
                const doc = try std.fmt.allocPrint(
                    alloc,
                    "{{\"mcpServers\":{{\"slow\":{{\"command\":{s},\"args\":[\"--slow\",\"1500\"]," ++
                        "\"exposure\":\"direct\",\"timeout\":20}}}}}}",
                    .{quoted},
                );
                defer alloc.free(doc);
                try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/mcp.json", .data = doc });
            },
            .broken => {
                const doc =
                    "{\"mcpServers\":{\"broken\":{\"command\":\"PZ_UXJ14_MUST_NOT_EXIST\"," ++
                    "\"exposure\":\"direct\",\"timeout\":5}}}";
                try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/mcp.json", .data = doc });
            },
        }
        const mcp_path = try std.fs.path.join(alloc, &.{ profile, "mcp.json" });
        errdefer alloc.free(mcp_path);
        return .{ .tmp = tmp, .alloc = alloc, .home = home, .cwd = cwd, .profile = profile, .models = models, .mcp_path = mcp_path, .stub = stub };
    }

    fn deinit(self: *Fixture) void {
        self.stub.deinit();
        self.alloc.free(self.mcp_path);
        self.alloc.free(self.models);
        self.alloc.free(self.home);
        self.alloc.free(self.cwd);
        self.alloc.free(self.profile);
        self.tmp.cleanup();
    }

    fn argvFullscreen(self: *Fixture, with_mcp: bool) []const []const u8 {
        if (with_mcp) {
            self.fs_args = .{ "--pi-profile", self.profile, "--tui-mode", "fullscreen", "--offline", "--provider", "acme", "--model", "m", "--no-session", "-e", self.mcp_path };
            return &self.fs_args;
        }
        self.quiet_args = .{ "--pi-profile", self.profile, "--tui-mode", "fullscreen", "--offline", "--provider", "acme", "--model", "m", "--no-session", "--no-mcp" };
        return &self.quiet_args;
    }

    fn argvInline(self: *Fixture) []const []const u8 {
        self.inline_args = .{ "--pi-profile", self.profile, "--tui-mode", "regular", "--offline", "--provider", "acme", "--model", "m", "--no-session", "-e", self.mcp_path };
        return &self.inline_args;
    }
};

test "UXJ-14 PTY fullscreen: connecting, then the check line, then nothing" {
    if (comptime !is_win) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var fx = try Fixture.init(alloc, &.{}, .slow);
    defer fx.deinit();
    var env = try H.baseEnv(alloc, fx.home);
    defer env.deinit();
    harness.conpty.screen_cols = cols;
    harness.conpty.screen_rows = rows;

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
        .{ .wait_for = .{ .text = connecting_text, .timeout_ms = 15000 } },
        .{ .snapshot = "connecting" },
        .{ .wait_for = .{ .text = check_text, .timeout_ms = 20000 } },
        .{ .snapshot = "check" },
        // A few frames of the clock the run already has, then the row is
        // gone: `a few ticks` of the spinner, not a timer of its own.
        .{ .sleep = 1500 },
        .{ .snapshot = "gone" },
        .{ .inject = ctrl_c ++ ctrl_c },
        .{ .sleep = 900 },
    };
    const thread = try std.Thread.spawn(.{}, kit.Stub.serve, .{&fx.stub});
    var out = H.runPtyInteractive(alloc, fx.cwd, &env, fx.argvFullscreen(true), &steps) catch |err| {
        fx.stub.pokeJoin(thread);
        return err;
    };
    defer out.deinit(alloc);
    fx.stub.pokeJoin(thread);

    try std.testing.expectEqual(@as(usize, 3), out.snapshots.len);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[0].grid, connecting_text) != null);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[1].grid, check_text) != null);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[2].grid, "MCP server") == null);
}

test "UXJ-14 PTY inline: connecting, then the check line" {
    if (comptime !is_win) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var fx = try Fixture.init(alloc, &.{}, .slow);
    defer fx.deinit();
    var env = try H.baseEnv(alloc, fx.home);
    defer env.deinit();
    harness.conpty.screen_cols = cols;
    harness.conpty.screen_rows = rows;

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
        .{ .wait_for = .{ .text = connecting_text, .timeout_ms = 15000 } },
        .{ .snapshot = "connecting" },
        .{ .wait_for = .{ .text = check_text, .timeout_ms = 20000 } },
        .{ .snapshot = "check" },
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

    try std.testing.expectEqual(@as(usize, 2), out.snapshots.len);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[0].grid, connecting_text) != null);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[1].grid, check_text) != null);
}

test "UXJ-14 PTY fullscreen: a failed server keeps its row until the next prompt" {
    if (comptime !is_win) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var fx = try Fixture.init(alloc, &.{}, .broken);
    defer fx.deinit();
    var env = try H.baseEnv(alloc, fx.home);
    defer env.deinit();
    harness.conpty.screen_cols = cols;
    harness.conpty.screen_rows = rows;

    const failed_text = "0/1 MCP servers \u{00b7} 1 failed: broken (";
    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
        .{ .wait_for = .{ .text = failed_text, .timeout_ms = 20000 } },
        .{ .snapshot = "failed" },
        .{ .sleep = 1200 },
        .{ .snapshot = "still" },
        .{ .inject = ctrl_c ++ ctrl_c },
        .{ .sleep = 900 },
    };
    const thread = try std.Thread.spawn(.{}, kit.Stub.serve, .{&fx.stub});
    var out = H.runPtyInteractive(alloc, fx.cwd, &env, fx.argvFullscreen(true), &steps) catch |err| {
        fx.stub.pokeJoin(thread);
        return err;
    };
    defer out.deinit(alloc);
    fx.stub.pokeJoin(thread);

    try std.testing.expectEqual(@as(usize, 2), out.snapshots.len);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[0].grid, failed_text) != null);
    // Still there after the clock moved on: the row waits for the prompt.
    const still = out.snapshots[1].grid;
    const row = std.mem.indexOf(u8, still, "1 failed: broken (") orelse return error.NoFailedRow;
    // The reason is one of pz's own error names (`FileNotFound` for a command
    // that does not exist), not a new text.
    const after = still[row + "1 failed: broken (".len ..];
    const close = std.mem.indexOfScalar(u8, after, ')') orelse return error.NoFailureReason;
    try std.testing.expect(close > 0);
}

test "UXJ-14 PTY inline: a failed server keeps its row until the next prompt" {
    if (comptime !is_win) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var fx = try Fixture.init(alloc, &.{}, .broken);
    defer fx.deinit();
    var env = try H.baseEnv(alloc, fx.home);
    defer env.deinit();
    harness.conpty.screen_cols = cols;
    harness.conpty.screen_rows = rows;

    const failed_text = "0/1 MCP servers \u{00b7} 1 failed: broken (";
    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
        .{ .wait_for = .{ .text = failed_text, .timeout_ms = 20000 } },
        .{ .snapshot = "failed" },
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

    try std.testing.expectEqual(@as(usize, 1), out.snapshots.len);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[0].grid, failed_text) != null);
}

test "UXJ-14 PTY fullscreen: no MCP server means no status row" {
    if (comptime !is_win) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var fx = try Fixture.init(alloc, &.{}, .none);
    defer fx.deinit();
    var env = try H.baseEnv(alloc, fx.home);
    defer env.deinit();
    harness.conpty.screen_cols = cols;
    harness.conpty.screen_rows = rows;

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
        .{ .sleep = 1200 },
        .{ .snapshot = "quiet" },
        .{ .inject = ctrl_c ++ ctrl_c },
        .{ .sleep = 900 },
    };
    const thread = try std.Thread.spawn(.{}, kit.Stub.serve, .{&fx.stub});
    var out = H.runPtyInteractive(alloc, fx.cwd, &env, fx.argvFullscreen(false), &steps) catch |err| {
        fx.stub.pokeJoin(thread);
        return err;
    };
    defer out.deinit(alloc);
    fx.stub.pokeJoin(thread);

    try std.testing.expectEqual(@as(usize, 1), out.snapshots.len);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[0].grid, "MCP server") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[0].grid, "connecting") == null);
}
