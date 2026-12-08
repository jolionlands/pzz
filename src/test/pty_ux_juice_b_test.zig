//! JUICE-B: the owner's juice pass for tool, code and diff blocks (P-3, P-8,
//! P-11), driven through a real terminal.
//!
//! Every test starts the **real** `pz` binary in a pseudo console (no window
//! is ever opened) against the loopback provider stub of `pty_win_kit.zig`, so
//! no provider is called and no credential is read. The stub scripts the
//! model's turns, so a tool call or a fenced answer reaches the screen exactly
//! as it would from a provider.
//!
//! The three items:
//!
//!   * UXJ-3 (juice P-3): a finished tool block is one header row
//!     (`$ cmd · 0.0s`, the tag dim) with the output indented under it,
//!     instead of `Took 0.0s` on a row of its own;
//!   * UXJ-8 (juice P-8): a fenced code block's info string is a dim tag
//!     right-aligned on the block's first row, and a bare fence gets none;
//!   * UXJ-11 (juice P-11): a diff colours only its `+`/`-` gutter cell, so a
//!     repaint touches less. That one is asserted on the rendered frame's
//!     cells (both TUI modes) in `src/modes/tui/harness.zig`, because the
//!     ConPTY harness hands back a text grid with no attributes.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const harness = @import("pty_harness.zig");
const kit = @import("pty_win_kit.zig");

const is_win = builtin.os.tag == .windows;

/// The harness that gives the child a terminal on both ends.
const H = harness.tui;
const InteractiveStep = H.InteractiveStep;

/// The startup needle: the footer's context percentage.
const ready = "%/";
/// The key that submits a line: a console wants CR.
const enter = "\r";
/// The key that leaves the program.
const ctrl_c = "\x03";

const cols: u16 = 120;
const rows: u16 = 40;

/// A temporary Pi profile with the loopback provider stub, the env the child
/// runs with, and the argv the runs share. Nothing outside the temp dir is
/// read: `HOME` points at it, and the profile is a plain `settings.json` +
/// `models.json`.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    alloc: std.mem.Allocator,
    home: []u8,
    cwd: []u8,
    profile: []u8,
    models: []u8,
    stub: kit.Stub,
    fs_args: [8][]const u8 = undefined,
    inline_args: [10][]const u8 = undefined,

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
        const models = try std.fmt.allocPrint(
            alloc,
            "{{\"providers\":{{\"acme\":{{\"baseUrl\":\"http://127.0.0.1:{d}/v1\",\"api\":\"openai-completions\",\"apiKey\":\"sk-x\"," ++
                "\"models\":[{{\"id\":\"m\",\"contextWindow\":32000,\"maxTokens\":4096}}]}}}}}}",
            .{stub.port()},
        );
        errdefer alloc.free(models);
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/settings.json", .data = "{}" });
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/models.json", .data = models });
        return .{ .tmp = tmp, .alloc = alloc, .home = home, .cwd = cwd, .profile = profile, .models = models, .stub = stub };
    }

    fn deinit(self: *Fixture) void {
        self.stub.deinit();
        self.alloc.free(self.models);
        self.alloc.free(self.home);
        self.alloc.free(self.cwd);
        self.alloc.free(self.profile);
        self.tmp.cleanup();
    }

    /// The argv of a Pi-profile fullscreen run (the default mode).
    fn argvFullscreen(self: *Fixture) []const []const u8 {
        self.fs_args = .{ "--pi-profile", self.profile, "--offline", "--provider", "acme", "--model", "m", "--no-session" };
        return &self.fs_args;
    }

    /// The argv of a Pi-profile inline run (`--tui-mode regular`).
    fn argvInline(self: *Fixture) []const []const u8 {
        self.inline_args = .{ "--pi-profile", self.profile, "--tui-mode", "regular", "--offline", "--provider", "acme", "--model", "m", "--no-session" };
        return &self.inline_args;
    }
};

/// The marker the stubbed bash tool prints.
const uxj3_marker = "UXJ3MARK";

/// The turns of the UXJ-3 run: the model calls `bash`, then answers.
fn uxj3Turns(alloc: std.mem.Allocator) ![2][]u8 {
    const call = try kit.toolCallTurn(alloc, "bash", "{\"command\":\"echo " ++ uxj3_marker ++ "\"}", "call_1");
    errdefer alloc.free(call);
    const texts = [_][]const u8{"UXJ3 done\n"};
    const answer = try kit.textTurn(alloc, &texts);
    return .{ call, answer };
}

// ── UXJ-8 (juice P-8): the code fence's language as a tag ────────────────────

/// The answer the UXJ-8 runs show: one `python` fence and one bare fence.
const uxj8_answer =
    "Here is code:\n" ++
    "\n" ++
    "```python\n" ++
    "def hi():\n" ++
    "    return 1\n" ++
    "```\n" ++
    "\n" ++
    "Bare:\n" ++
    "\n" ++
    "```\n" ++
    "plain text\n" ++
    "```\n";

/// The turns of a UXJ-8 run: the model answers with the two fences.
fn uxj8Turns(alloc: std.mem.Allocator) ![1][]u8 {
    const texts = [_][]const u8{uxj8_answer};
    const answer = try kit.textTurn(alloc, &texts);
    return .{answer};
}

/// Assert the two fence shapes on a screen of `w` columns: the `python` tag is
/// a row of its own, right-aligned at the screen's edge and nothing else on it;
/// the bare fence has no tag; and the code sits in the block's first column.
fn uxj8ExpectScreen(grid: []const u8, w: usize) !void {
    var saw_tag = false;
    var tag_rows: usize = 0;
    var saw_code = false;
    var it = std.mem.splitScalar(u8, grid, '\n');
    while (it.next()) |row| {
        if (std.mem.eql(u8, std.mem.trim(u8, row, " "), "python")) {
            tag_rows += 1;
            // Right-aligned: the word ends at the row's right edge.
            try std.testing.expect(row.len + 2 >= w);
            try std.testing.expect(row.len > "python".len);
            saw_tag = true;
        }
        if (std.mem.startsWith(u8, std.mem.trimStart(u8, row, " "), "def hi():")) {
            // The code is not moved by the tag: it keeps the block's column.
            try std.testing.expectEqual(@as(usize, 1), row.len - std.mem.trimStart(u8, row, " ").len);
            saw_code = true;
        }
    }
    try std.testing.expect(saw_tag);
    // One tag only: the bare fence gets none.
    try std.testing.expectEqual(@as(usize, 1), tag_rows);
    try std.testing.expect(saw_code);
}

test "UXJ-8 PTY fullscreen: the fence tag is right-aligned at 120 and at 40 columns" {
    // The ConPTY harness exists only on Windows: off it the whole body is not
    // analysed, so the Windows-only harness fields need not exist.
    if (comptime !is_win) return error.SkipZigTest;
    const alloc = std.testing.allocator;

    const turns = try uxj8Turns(alloc);
    defer alloc.free(turns[0]);
    var fx = try Fixture.init(alloc, &.{turns[0]});
    defer fx.deinit();
    var env = try H.baseEnv(alloc, fx.home);
    defer env.deinit();
    harness.conpty.screen_cols = cols;
    harness.conpty.screen_rows = rows;

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
        .{ .inject = "go" ++ enter },
        .{ .wait_for = .{ .text = "plain text", .timeout_ms = 30000 } },
        .{ .sleep = 600 },
        .{ .snapshot = "wide" },
        .{ .resize = .{ .cols = 40, .rows = 40 } },
        .{ .sleep = 900 },
        .{ .snapshot = "narrow" },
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
    try uxj8ExpectScreen(out.snapshots[0].grid, cols);
    try uxj8ExpectScreen(out.snapshots[1].grid, 40);
}

test "UXJ-8 PTY inline: the fence tag is right-aligned and the bare fence has none" {
    if (comptime !is_win) return error.SkipZigTest;
    const alloc = std.testing.allocator;

    const turns = try uxj8Turns(alloc);
    defer alloc.free(turns[0]);
    var fx = try Fixture.init(alloc, &.{turns[0]});
    defer fx.deinit();
    var env = try H.baseEnv(alloc, fx.home);
    defer env.deinit();
    harness.conpty.screen_cols = cols;
    harness.conpty.screen_rows = rows;

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
        .{ .inject = "go" ++ enter },
        .{ .wait_for = .{ .text = "plain text", .timeout_ms = 30000 } },
        .{ .sleep = 600 },
        .{ .snapshot = "document" },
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
    try uxj8ExpectScreen(out.snapshots[0].grid, cols);
}


// ── UXJ-3 (juice P-3): one header row per tool block ─────────────────────────

test "UXJ-3 PTY fullscreen: a finished bash row is one header with the duration folded in" {
    // The ConPTY harness exists only on Windows: off it the whole body is not
    // analysed, so the Windows-only harness fields need not exist.
    if (comptime !is_win) return error.SkipZigTest;
    const alloc = std.testing.allocator;

    const turns = try uxj3Turns(alloc);
    defer alloc.free(turns[0]);
    defer alloc.free(turns[1]);
    var fx = try Fixture.init(alloc, &.{ turns[0], turns[1] });
    defer fx.deinit();
    var env = try H.baseEnv(alloc, fx.home);
    defer env.deinit();
    harness.conpty.screen_cols = cols;
    harness.conpty.screen_rows = rows;

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
        .{ .inject = "go" ++ enter },
        .{ .wait_for = .{ .text = uxj3_marker, .timeout_ms = 30000 } },
        .{ .wait_for = .{ .text = "UXJ3 done", .timeout_ms = 30000 } },
        .{ .sleep = 600 },
        .{ .snapshot = "done" },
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

    try std.testing.expectEqual(@as(usize, 1), out.snapshots.len);
    const grid = out.snapshots[0].grid;

    // The header row: the command and its duration, ` · 0.0s`, on one row.
    const head = kit.rowIndexOf(grid, "$ echo " ++ uxj3_marker) orelse return error.NoHeaderRow;
    const head_row = kit.rowAt(grid, head).?;
    try std.testing.expect(std.mem.indexOf(u8, head_row, " \u{00b7} ") != null);
    try std.testing.expect(std.mem.endsWith(u8, head_row, "s"));

    // The timer has no row of its own any more.
    try std.testing.expect(std.mem.indexOf(u8, grid, "Took ") == null);

    // The output is indented under the header: the chat's one padding column
    // plus the block's two.
    const body = kit.rowAt(grid, head + 2) orelse return error.NoOutputRow;
    try std.testing.expect(std.mem.startsWith(u8, body, "   " ++ uxj3_marker));
}

test "UXJ-3 PTY inline: a finished bash row is one header with the duration folded in" {
    if (comptime !is_win) return error.SkipZigTest;
    const alloc = std.testing.allocator;

    const turns = try uxj3Turns(alloc);
    defer alloc.free(turns[0]);
    defer alloc.free(turns[1]);
    var fx = try Fixture.init(alloc, &.{ turns[0], turns[1] });
    defer fx.deinit();
    var env = try H.baseEnv(alloc, fx.home);
    defer env.deinit();
    harness.conpty.screen_cols = cols;
    harness.conpty.screen_rows = rows;

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
        .{ .inject = "go" ++ enter },
        .{ .wait_for = .{ .text = uxj3_marker, .timeout_ms = 30000 } },
        .{ .wait_for = .{ .text = "UXJ3 done", .timeout_ms = 30000 } },
        .{ .sleep = 600 },
        .{ .snapshot = "done" },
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
    const grid = out.snapshots[0].grid;

    const head = kit.rowIndexOf(grid, "$ echo " ++ uxj3_marker) orelse return error.NoHeaderRow;
    const head_row = kit.rowAt(grid, head).?;
    try std.testing.expect(std.mem.indexOf(u8, head_row, " \u{00b7} ") != null);
    try std.testing.expect(std.mem.endsWith(u8, head_row, "s"));
    try std.testing.expect(std.mem.indexOf(u8, grid, "Took ") == null);

    const body = kit.rowAt(grid, head + 2) orelse return error.NoOutputRow;
    try std.testing.expect(std.mem.startsWith(u8, body, "   " ++ uxj3_marker));
}
