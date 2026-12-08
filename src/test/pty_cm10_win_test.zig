//! CM10-WIN: the Windows sign-off checklist of the codemode row, driven
//! through a ConPTY on the Windows host.
//!
//! `docs/ux/2026-11-03-codemode-plan.md` §6 lists the twelve items the owner
//! signs off by hand on the Windows ARM64 laptop. Items 5, 6 and 9 were the
//! ones still pending: the row's own rendering (the script and the nested
//! call line) and `Ctrl+C` during a running script. This file makes those
//! three mechanical: every test starts the **real** `pz` binary in a pseudo
//! console (no window is ever opened), drives it with keystrokes, and
//! asserts on the **byte stream** the console produced and on the **rendered
//! screen**.
//!
//! The provider is the loopback SSE stub, so no real provider is called, and
//! the codemode engine is pz's own vendored QuickJS, so the script really
//! runs.
//!
//! What the row shows is Pi's `extensions/codemode/renderer.js` as pz ports
//! it (`src/modes/tui/tool_view.zig`):
//!
//!   * the header: `codemode` and the script, ten lines at most;
//!   * the nested calls, one per line, `✓ <name> <args> <duration>`;
//!   * the script's output, without Pi's `Script completed…Output:` header;
//!   * the row's own clock, `Took 4.2s`.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const harness = @import("pty_harness.zig");
const kit = @import("pty_win_kit.zig");

const is_win = builtin.os.tag == .windows;

/// The harness that gives the child a terminal on both ends.
const H = harness.tui;
const InteractiveStep = H.InteractiveStep;

/// The startup needle: the footer of the Pi profile's TUI.
const ready = "%/";
/// The key that submits a line: a console wants CR.
const enter = "\r";
/// The key that cancels the running turn (and, twice, leaves the program).
const ctrl_c = "\x03";
/// Pi 1.4.0's `app.interrupt` (`core/keybindings.js:13`): `escape`, "Cancel or
/// abort". Pi's `app.clear` is `ctrl+c` ("Clear editor", `:14`), so the
/// interrupt of a running script is Escape in Pi and in pz (the startup
/// header says "escape interrupt").
const interrupt = "\x1b";

/// The terminal geometry every test pins.
const cols: u16 = 120;
const rows: u16 = 40;

/// The marker the script reads and the row shows.
const echo_marker = "CM10ECHO";

/// A temp Pi profile with the stub provider, the env the child runs with, and
/// the argv the runs share.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    alloc: std.mem.Allocator,
    home: []u8,
    cwd: []u8,
    profile: []u8,
    models: []u8,
    stub: kit.Stub,
    args: [11][]const u8 = undefined,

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

    /// The argv a Pi-profile inline run with the codemode tool shares.
    /// `--tools +codemode` is Pi's `ensureDiscoveryActive`: the tool is
    /// registered but not active until the run's tool selection names it.
    fn argv(self: *Fixture) []const []const u8 {
        self.args = .{
            "--pi-profile",   self.profile,
            "--tui-mode",     "regular",
            "--provider",     "acme",
            "--model",        "m",
            "--tools",        "+codemode",
            "--no-session",
        };
        return &self.args;
    }

    /// A file in the run's working directory, for the script to read.
    fn writeFile(self: *Fixture, name: []const u8, data: []const u8) !void {
        try self.tmp.dir.writeFile(iog.get(), .{ .sub_path = name, .data = data });
    }
};

// ── 5 and 6: the codemode row ────────────────────────────────────────────────

test "CM10-WIN 5/6: the codemode row shows the script, the nested call line and the echo" {
    // Checklist item 5: the model runs a script, and the row shows the script
    // and the result.
    // Checklist item 6: the script calls another tool, and the nested call
    // line appears with a ✓.
    //
    // The row is Pi's `extensions/codemode/renderer.js` as pz ports it
    // (`src/modes/tui/tool_view.zig`): the `codemode` title, the script, one
    // line per nested call (`✓ <name> <args> <duration>`), the script's
    // output and the row's clock.
    // The ConPTY harness exists only on Windows: off it the whole body is
    // not analysed, so the Windows-only harness fields need not exist.
    if (comptime !is_win) return error.SkipZigTest;
    const alloc = std.testing.allocator;

    // The model's turn: one call to the `codemode` tool with the script.
    const script = "const t = await tools.read({ path: \"data.txt\" });\nreturn t;";
    const args_json = try kit.codemodeArgs(alloc, script);
    defer alloc.free(args_json);
    const call = try kit.toolCallTurn(alloc, "codemode", args_json, "call_1");
    defer alloc.free(call);
    // The model's answer after the tool result.
    const texts = [_][]const u8{"CM10 done\n"};
    const answer = try kit.textTurn(alloc, &texts);
    defer alloc.free(answer);

    var fx = try Fixture.init(alloc, &.{ call, answer });
    defer fx.deinit();
    try fx.writeFile("data.txt", echo_marker ++ "\n");
    var env = try H.baseEnv(alloc, fx.home);
    defer env.deinit();
    harness.conpty.screen_cols = cols;
    harness.conpty.screen_rows = rows;

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
        .{ .inject = "go" ++ enter },
        .{ .wait_for = .{ .text = "codemode", .timeout_ms = 30000 } },
        .{ .sleep = 600 },
        .{ .snapshot = "row" },
        .{ .wait_for = .{ .text = echo_marker, .timeout_ms = 30000 } },
        .{ .sleep = 600 },
        .{ .snapshot = "done" },
        .{ .inject = ctrl_c ++ ctrl_c },
        .{ .sleep = 900 },
    };
    const thread = try std.Thread.spawn(.{}, kit.Stub.serve, .{&fx.stub});
    var out = H.runPtyInteractive(alloc, fx.cwd, &env, fx.argv(), &steps) catch |err| {
        fx.stub.pokeJoin(thread);
        return err;
    };
    defer out.deinit(alloc);
    fx.stub.pokeJoin(thread);

    try std.testing.expectEqual(@as(usize, 2), out.snapshots.len);
    const row = out.snapshots[0].grid;
    const done = out.snapshots[1].grid;

    // The row's header: the tool's name and the script it ran.
    try std.testing.expect(std.mem.indexOf(u8, row, "codemode") != null);
    try std.testing.expect(std.mem.indexOf(u8, row, "tools.read") != null);

    // The nested call line: the ✓ and the tool it called.
    try std.testing.expect(std.mem.indexOf(u8, row, "\u{2713}") != null);
    try std.testing.expect(std.mem.indexOf(u8, row, "read") != null);

    // The script's output: what the nested call returned, without Pi's
    // `Script completed…Output:` header.
    try std.testing.expect(std.mem.indexOf(u8, row, echo_marker) != null);
    try std.testing.expect(std.mem.indexOf(u8, row, "Script completed") == null);

    // The row's own clock, Pi's `toolTimerText`.
    try std.testing.expect(std.mem.indexOf(u8, row, "Took ") != null);

    // The model saw the echo: the turn ended and the answer is on the screen.
    try std.testing.expect(std.mem.indexOf(u8, done, "CM10 done") != null);
}

// ── 9: Ctrl+C during a running script ───────────────────────────────────────

test "CM10-WIN 9: Ctrl+C during a running codemode script aborts it and the prompt returns" {
    // Checklist item 9: `Ctrl+C` during a script stops it (`Script aborted:`),
    // pz stays alive and the session survives.
    //
    // `while(true){}` is the runaway the plan names: without the interrupt
    // it ends with the engine's budget, with the interrupt it ends with
    // `Script aborted: Execution aborted` (`src/core/codemode/render.zig`,
    // Pi's `formatError`).
    // The ConPTY harness exists only on Windows: off it the whole body is
    // not analysed, so the Windows-only harness fields need not exist.
    if (comptime !is_win) return error.SkipZigTest;
    const alloc = std.testing.allocator;

    const args_json = try kit.codemodeArgs(alloc, "while(true){}");
    defer alloc.free(args_json);
    const call = try kit.toolCallTurn(alloc, "codemode", args_json, "call_1");
    defer alloc.free(call);
    const texts = [_][]const u8{"CM10 after abort\n"};
    const answer = try kit.textTurn(alloc, &texts);
    defer alloc.free(answer);

    var fx = try Fixture.init(alloc, &.{ call, answer });
    defer fx.deinit();
    var env = try H.baseEnv(alloc, fx.home);
    defer env.deinit();
    harness.conpty.screen_cols = cols;
    harness.conpty.screen_rows = rows;

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
        .{ .inject = "go" ++ enter },
        // The tool row is on the screen: the script is running.
        .{ .wait_for = .{ .text = "codemode", .timeout_ms = 30000 } },
        .{ .sleep = 200 },
        .{ .inject = interrupt },
        .{ .wait_for = .{ .text = "Script aborted", .timeout_ms = 40000 } },
        .{ .sleep = 800 },
        .{ .snapshot = "aborted" },
        .{ .inject = ctrl_c ++ ctrl_c },
        .{ .sleep = 1200 },
    };
    const thread = try std.Thread.spawn(.{}, kit.Stub.serve, .{&fx.stub});
    var out = H.runPtyInteractive(alloc, fx.cwd, &env, fx.argv(), &steps) catch |err| {
        fx.stub.pokeJoin(thread);
        return err;
    };
    defer out.deinit(alloc);
    fx.stub.pokeJoin(thread);

    // The script was aborted, not the program: pz is still alive and the
    // prompt is back (the editor's box is on the screen again).
    try std.testing.expectEqual(@as(usize, 1), out.snapshots.len);
    const grid = out.snapshots[0].grid;
    try std.testing.expect(std.mem.indexOf(u8, grid, "Script aborted") != null);
    try std.testing.expect(kit.lastRuleRow(grid) != null);
    try std.testing.expect(std.mem.indexOf(u8, kit.lastRow(grid), "%") != null);

    // The session survived: the conversation is still there, and the program
    // exits cleanly on the next Ctrl+C Ctrl+C.
    try std.testing.expect(std.mem.indexOf(u8, grid, "go") != null);
    const code: u8 = switch (out.term orelse return error.TestUnexpectedResult) {
        .exited => |c| c,
        else => 255,
    };
    try std.testing.expectEqual(@as(u8, 0), code);
}
