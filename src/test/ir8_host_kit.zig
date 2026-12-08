//! IR8-HOST: the *parent process* half of the Windows sign-off checklist.
//!
//! `docs/ux/2026-11-03-inline-renderer-plan.md` §7 item 8 asks for items 1-7
//! to be repeated (a) under `cmd.exe` in the legacy console host and (b) under
//! `pwsh` inside Windows Terminal. Windows Terminal's console host is the
//! same ConPTY engine the harness already uses, so what item 8 changes is the
//! **parent process**: pz is no longer the pseudo console's direct child but
//! the child of a shell that owns the console. The legacy conhost is a
//! different host altogether: there is no VT stream to read, only that
//! console's screen buffer.
//!
//! This module holds the pieces the two test files share, so that the
//! assertions of `IR8-WIN 1` … `IR8-WIN 7` are **not copied** for the new
//! hosts: the item, its keystrokes and its checks live here once, and only the
//! launcher changes.
//!
//! * `win_conpty` — pz directly in the pseudo console (the `IR8-WIN` host).
//! * `pwsh7`, `pwsh5`, `cmd` — the same pseudo console, but pz is started by a
//!   shell (`& '<pz>' …; Write-Output AFTER-PZ` / `<pz> … & echo AFTER-PZ`),
//!   and the shell's own next output must still land on the row after pz's
//!   resume hint.
//! * `conhost_cmd` — `conhost.exe cmd.exe …`: the classic console host, read
//!   and driven through `AttachConsole` by `src/test/conhost_helper.zig`
//!   (`build_options.conhost_helper_path`), because the test runner must never
//!   `FreeConsole` its own stdio.
//!
//! A temporary Pi profile and a temporary HOME are used, the model is the
//! loopback SSE stub, and no real `~/.pi` or `~/.pz` is read.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const env_mod = @import("../env.zig");
const harness = @import("pty_harness.zig");
const kit = @import("pty_win_kit.zig");
const build_options = @import("build_options");

pub const is_win = builtin.os.tag == .windows;

/// The harness that gives the child a terminal on both ends.
const H = harness.tui;
pub const InteractiveStep = H.InteractiveStep;

/// The startup needle: the footer of the Pi profile's TUI.
const ready = "%/";
/// The key that submits a line: a console wants CR.
const enter = "\r";
/// The key that leaves a selector or a menu.
const esc = "\x1b";
/// The keys that end pz (Pi's Ctrl+C Ctrl+C).
const quit = "\x03\x03";

/// The terminal geometry every test pins: both ends, so the emulator parses
/// the stream at the width the child wrapped at. The legacy conhost is resized
/// to the same window before pz starts.
pub const cols: u16 = 120;
pub const rows: u16 = 40;

/// The line the shell prints after pz exited: item 8's own check is that this
/// output still lands on the right row of the console.
pub const after_needle = "AFTER-PZ";

/// The hint pz prints when it exits: item 7's snapshot after the exit waits
/// for it.
const resume_needle = "To resume this session:";

/// The file the test writes when it has read the legacy console for the last
/// time: the batch keeps the console alive until it exists.
const done_name = "ir8-host.done";

/// The portable PowerShell 7 of this machine; `PZ_TEST_PWSH` names another.
pub const default_pwsh = "C:\\pz\\pwsh7\\pwsh.exe";

// ── the hosts ────────────────────────────────────────────────────────────────

pub const Kind = enum { conpty, conhost };

/// The shell that becomes pz's parent.
pub const Shell = enum { none, pwsh7, pwsh5, cmd };

/// One (parent process, console host) pair of the checklist.
pub const Host = enum {
    /// `IR8-WIN`: pz is the pseudo console's own child.
    win_conpty,
    pwsh7,
    pwsh5,
    cmd,
    /// `cmd.exe` under the classic console host, read from its screen buffer.
    conhost_cmd,

    pub fn kind(self: Host) Kind {
        return switch (self) {
            .conhost_cmd => .conhost,
            else => .conpty,
        };
    }

    pub fn shell(self: Host) Shell {
        return switch (self) {
            .win_conpty => .none,
            .pwsh7 => .pwsh7,
            .pwsh5 => .pwsh5,
            .cmd, .conhost_cmd => .cmd,
        };
    }

    /// The tag the test names use.
    pub fn tag(self: Host) []const u8 {
        return switch (self) {
            .win_conpty => "win",
            .pwsh7 => "pwsh7",
            .pwsh5 => "pwsh5",
            .cmd => "cmd",
            .conhost_cmd => "conhost",
        };
    }
};

/// Checklist items 1-7 (the ones item 8 repeats).
pub const Item = enum {
    item1,
    item2,
    item3,
    item4,
    item5,
    item6,
    item7,

    pub fn number(self: Item) u8 {
        return switch (self) {
            .item1 => 1,
            .item2 => 2,
            .item3 => 3,
            .item4 => 4,
            .item5 => 5,
            .item6 => 6,
            .item7 => 7,
        };
    }

    /// Whether the run needs a session on disk (`/resume` lists sessions).
    pub fn withSession(self: Item) bool {
        return self == .item5;
    }
};

// ── results ──────────────────────────────────────────────────────────────────

pub const Snapshot = struct {
    label: []const u8,
    grid: []u8,
    /// The first visible row of the console window (0 for a frame-based host).
    window_top: usize = 0,
};

/// What one run produced. `output` is the console's byte stream where the host
/// gives one (the ConPTY hosts); the legacy conhost has none, so its checks
/// read `snapshots` alone.
pub const Outcome = struct {
    alloc: std.mem.Allocator,
    output: []u8 = &.{},
    snapshots: []Snapshot = &.{},
    term: ?std.process.Child.Term = null,

    pub fn deinit(self: *Outcome) void {
        if (self.output.len != 0) self.alloc.free(self.output);
        for (self.snapshots) |snap| self.alloc.free(snap.grid);
        if (self.snapshots.len != 0) self.alloc.free(self.snapshots);
        self.* = undefined;
    }
};

// ── the fixture ──────────────────────────────────────────────────────────────

/// A temp Pi profile with the stub provider, the env the child runs with, and
/// the argv the runs share.
pub const Fixture = struct {
    tmp: std.testing.TmpDir,
    alloc: std.mem.Allocator,
    home: []u8,
    cwd: []u8,
    profile: []u8,
    models: []u8,
    stub: kit.Stub,
    args: [9][]const u8 = undefined,
    args_short: [8][]const u8 = undefined,

    pub fn init(alloc: std.mem.Allocator, turns: []const []const u8) !Fixture {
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

    pub fn deinit(self: *Fixture) void {
        self.stub.deinit();
        self.alloc.free(self.models);
        self.alloc.free(self.home);
        self.alloc.free(self.cwd);
        self.alloc.free(self.profile);
        self.tmp.cleanup();
    }

    /// The argv a Pi-profile inline run shares.
    pub fn argv(self: *Fixture) []const []const u8 {
        self.args = .{ "--pi-profile", self.profile, "--tui-mode", "regular", "--provider", "acme", "--model", "m", "--no-session" };
        return &self.args;
    }

    /// The same, in Pi's full-screen layout (item 1's positive control).
    pub fn argvFullscreen(self: *Fixture) []const []const u8 {
        self.args = .{ "--pi-profile", self.profile, "--tui-mode", "fullscreen", "--provider", "acme", "--model", "m", "--no-session" };
        return &self.args;
    }

    /// The same, but with a session: `/resume` lists the sessions of the
    /// session directory, and a run with `--no-session` writes none, so the
    /// picker would have nothing to show.
    pub fn argvWithSession(self: *Fixture) []const []const u8 {
        self.args_short = .{ "--pi-profile", self.profile, "--tui-mode", "regular", "--provider", "acme", "--model", "m" };
        return &self.args_short;
    }

    /// A file in the run's working directory, for a tool call that reads one.
    pub fn writeFile(self: *Fixture, name: []const u8, data: []const u8) !void {
        try self.tmp.dir.writeFile(iog.get(), .{ .sub_path = name, .data = data });
    }
};

/// The exit code of a harness run (255 when the child did not exit normally).
pub fn exitedCode(term: anytype) u8 {
    const t: std.process.Child.Term = if (@typeInfo(@TypeOf(term)) == .optional)
        (term orelse return 255)
    else
        term;
    return switch (t) {
        .exited => |code| code,
        else => 255,
    };
}

// ── the item's script ────────────────────────────────────────────────────────

/// The stub's answer for an item: one SSE turn, exactly the text the item's
/// assertions look for (the same turns the `IR8-WIN` rows use).
pub fn turnAlloc(alloc: std.mem.Allocator, item: Item) ![]u8 {
    switch (item) {
        // Sixty lines: more than the screen holds, so the inline run has to
        // scroll it into the terminal's own scrollback.
        .item1 => {
            const total: usize = 60;
            var bufs: [total][24]u8 = undefined;
            var texts: [total][]const u8 = undefined;
            for (0..total) |i| texts[i] = try std.fmt.bufPrint(&bufs[i], "IR8A{d}.\n\n", .{i});
            return kit.textTurn(alloc, &texts);
        },
        .item2 => {
            const total: usize = 150;
            var bufs: [total][24]u8 = undefined;
            var texts: [total][]const u8 = undefined;
            for (0..total) |i| texts[i] = try std.fmt.bufPrint(&bufs[i], "IR8L{d}.\n\n", .{i});
            return kit.textTurn(alloc, &texts);
        },
        .item3 => return kit.textTurn(alloc, &.{ "IR8 chat A\n\n", "IR8 chat B\n\n", "IR8 chat C\n\n" }),
        .item4 => return kit.textTurn(alloc, &.{ "IR8R0.\n\n", "IR8R1.\n\n", "IR8R2.\n\n", "IR8R3.\n\n" }),
        .item5, .item6, .item7 => return kit.textTurn(alloc, &.{"IR8 answer\n\n"}),
    }
}

/// The keystrokes and snapshots of one item under `host`, plus (for the hosts
/// that start a shell) the tail that waits for the shell's own output after pz
/// exited.
pub fn stepsFor(comptime host: Host, comptime item: Item) []const InteractiveStep {
    const with_tail = host != .win_conpty;
    const head: []const InteractiveStep = switch (item) {
        .item1 => &.{
            .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
            .{ .sleep = 400 },
            .{ .inject = "go" ++ enter },
            .{ .wait_for = .{ .text = "IR8A59.", .timeout_ms = 40000 } },
            .{ .sleep = 400 },
            .{ .inject = quit },
            .{ .sleep = 800 },
        },
        // Every snapshot waits for what it shows: the text it needs, the
        // selector a key closed gone, or on a pseudo console the frame a resize
        // redraws (`afterResize`), then a frame the console finished writing. A fixed pause was a guess a
        // loaded machine lost. The pauses left precede a key or the end of the
        // run, which no snapshot reads.
        .item2 => &.{
            .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
            .{ .inject = "go" ++ enter },
            .{ .wait_for = .{ .text = "IR8L149.", .timeout_ms = 60000 } },
            .{ .settle = .{} },
            .{ .snapshot = "end" },
            .{ .inject = quit },
            .{ .sleep = 900 },
        },
        .item3 => &.{
            .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
            .{ .inject = "go" ++ enter },
            .{ .wait_for = .{ .text = "IR8 chat A", .timeout_ms = 30000 } },
            .{ .settle = .{} },
            .{ .snapshot = "a" },
            .{ .wait_for = .{ .text = "IR8 chat B", .timeout_ms = 30000 } },
            .{ .settle = .{} },
            .{ .snapshot = "b" },
            .{ .wait_for = .{ .text = "IR8 chat C", .timeout_ms = 30000 } },
            .{ .settle = .{} },
            .{ .snapshot = "c" },
            .{ .inject = quit },
            .{ .sleep = 800 },
        },
        .item4 => item4: {
            const steps = comptime [_]InteractiveStep{
                .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
                .{ .inject = "go" ++ enter },
                .{ .wait_for = .{ .text = "IR8R3.", .timeout_ms = 30000 } },
                .{ .settle = .{} },
                .{ .snapshot = "before" },
                .{ .resize = .{ .cols = 90, .rows = 30 } },
            } ++ afterResize(host, 90) ++ [_]InteractiveStep{
                .{ .snapshot = "narrow" },
                .{ .resize = .{ .cols = 120, .rows = 40 } },
            } ++ afterResize(host, 120) ++ [_]InteractiveStep{
                .{ .snapshot = "wide" },
                .{ .inject = quit },
                .{ .sleep = 900 },
            };
            break :item4 &steps;
        },
        .item5 => &.{
            .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
            .{ .inject = "go" ++ enter },
            .{ .wait_for = .{ .text = "IR8 answer", .timeout_ms = 30000 } },
            .{ .settle = .{} },
            .{ .snapshot = "editor" },
            .{ .inject = "/settings" ++ enter },
            .{ .wait_for = .{ .text = "Auto-compact", .timeout_ms = 15000 } },
            .{ .settle = .{} },
            .{ .snapshot = "settings" },
            .{ .inject = esc },
            .{ .wait_gone = .{ .text = "Auto-compact", .timeout_ms = 15000 } },
            .{ .settle = .{} },
            .{ .snapshot = "after_settings" },
            .{ .inject = "/model" ++ enter },
            .{ .wait_for = .{ .text = "Select Model", .timeout_ms = 15000 } },
            .{ .settle = .{} },
            .{ .snapshot = "model" },
            .{ .inject = esc },
            .{ .wait_gone = .{ .text = "Select Model", .timeout_ms = 15000 } },
            .{ .settle = .{} },
            .{ .snapshot = "after_model" },
            .{ .inject = "/resume" ++ enter },
            .{ .wait_for = .{ .text = "Resume Session", .timeout_ms = 15000 } },
            .{ .settle = .{} },
            .{ .snapshot = "resume" },
            .{ .inject = esc },
            .{ .wait_gone = .{ .text = "Resume Session", .timeout_ms = 15000 } },
            .{ .settle = .{} },
            .{ .snapshot = "after_resume" },
            .{ .inject = "\x1b[D" },
            .{ .wait_for = .{ .text = "Agent command center", .timeout_ms = 15000 } },
            .{ .inject = esc },
            .{ .sleep = 300 },
            .{ .inject = quit },
            .{ .sleep = 800 },
        },
        .item6 => &.{
            .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
            .{ .inject = "go" ++ enter },
            .{ .wait_for = .{ .text = "IR8 answer", .timeout_ms = 30000 } },
            .{ .settle = .{} },
            .{ .snapshot = "editor" },
            .{ .inject = "/" },
            .{ .wait_for = .{ .text = "/model", .timeout_ms = 15000 } },
            .{ .settle = .{} },
            .{ .snapshot = "menu" },
            .{ .inject = esc },
            .{ .wait_gone = .{ .text = "/model", .timeout_ms = 15000 } },
            .{ .settle = .{} },
            .{ .snapshot = "closed" },
            .{ .inject = quit },
            .{ .sleep = 800 },
        },
        .item7 => &.{
            .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
            .{ .inject = "go" ++ enter },
            .{ .wait_for = .{ .text = "IR8 answer", .timeout_ms = 30000 } },
            .{ .settle = .{} },
            .{ .snapshot = "before" },
            .{ .inject = quit },
            .{ .wait_for = .{ .text = resume_needle, .timeout_ms = 15000 } },
            .{ .settle = .{} },
            .{ .snapshot = "after" },
        },
    };
    if (!with_tail) return head;
    const tail = [_]InteractiveStep{
        .{ .wait_for = .{ .text = after_needle, .timeout_ms = 30000 } },
        .{ .settle = .{} },
        .{ .snapshot = "after-exit" },
    };
    const joined = comptime blk: {
        var arr: [head.len + tail.len]InteractiveStep = undefined;
        for (head, 0..) |step, i| arr[i] = step;
        for (tail, 0..) |step, i| arr[head.len + i] = step;
        break :blk arr;
    };
    const stored = joined;
    return &stored;
}

/// What item 4 waits for after its resize to `width` columns.
///
/// On a pseudo console: the frame pz redraws at the new width (`resizedTo`),
/// then a finished frame. The console's own reflow of the old frame shows the
/// same lines, so no single text marks the redraw.
///
/// On the legacy console only a finished frame (`settle`): nothing in its
/// snapshot tells pz's redraw from the console's own resize.
/// `SetConsoleScreenBufferSize` cuts every row to the new width, so narrowing
/// turns the old full-width rule into one of exactly the new width, and the
/// helper trims trailing blanks and the test strips the geometry, so no
/// padding shows the width either. `check4` says what that leaves it proving.
fn afterResize(comptime host: Host, comptime width: usize) [if (host.kind() == .conpty) 2 else 1]InteractiveStep {
    if (comptime host.kind() == .conpty) return .{
        .{ .wait_until = .{ .what = std.fmt.comptimePrint("the frame redrawn at {d} columns", .{width}), .check = resizedTo(width) } },
        .{ .settle = .{} },
    };
    return .{.{ .settle = .{} }};
}

/// Item 4's frame on a pseudo console after a resize to `width` columns, as
/// `check4` reads it: the history kept, the footer on the last row, and the
/// editor rule redrawn at the new width.
fn resizedTo(comptime width: usize) *const fn ([]const u8) bool {
    return struct {
        fn check(grid: []const u8) bool {
            if (std.mem.indexOf(u8, grid, "IR8R0.") == null or std.mem.indexOf(u8, grid, "IR8R3.") == null) return false;
            if (std.mem.indexOf(u8, kit.lastRow(grid), "%") == null) return false;
            const index = kit.lastRuleRow(grid) orelse return false;
            const row = kit.rowAt(grid, index) orelse return false;
            return kit.count(row, "─") == width;
        }
    }.check;
}

// ── the driver ───────────────────────────────────────────────────────────────

/// Run one checklist item under one host and assert what the `IR8-WIN` rows
/// assert, adapted to what the host can show.
pub fn hostItem(comptime host: Host, comptime item: Item) !void {
    if (comptime is_win) return hostItemWin(host, item);
    return error.SkipZigTest;
}

fn hostItemWin(comptime host: Host, comptime item: Item) !void {
    const alloc = std.testing.allocator;

    // PowerShell 7 is a portable install: when the binary is not there, the
    // test skips **by name** instead of failing, so a machine without it still
    // runs every other row.
    if (comptime host == .pwsh7) {
        const pwsh = try shellPathAlloc(alloc, .pwsh7);
        defer alloc.free(pwsh);
        if (!iog.pathExistsAbsolute(pwsh)) {
            std.debug.print("IR8-HOST pwsh7: {s} does not exist; set PZ_TEST_PWSH to a PowerShell 7\n", .{pwsh});
            return error.SkipZigTest;
        }
    }

    const turn = try turnAlloc(alloc, item);
    defer alloc.free(turn);

    // Item 1's positive control needs a second run: the same program in Pi's
    // full-screen layout, which is what proves the byte stream carries the
    // sequences when the program asks for them.
    if (comptime item == .item1 and host.kind() == .conpty) {
        const control_turn = try turnAlloc(alloc, item);
        defer alloc.free(control_turn);
        var fx = try Fixture.init(alloc, &.{turn});
        defer fx.deinit();
        var ctl_fx = try Fixture.init(alloc, &.{control_turn});
        defer ctl_fx.deinit();
        var out = try runHost(host, alloc, &fx, item, false);
        defer out.deinit();
        var control = try runHost(host, alloc, &ctl_fx, item, true);
        defer control.deinit();
        var baseline = try runBaseline(host, alloc, &fx);
        defer baseline.deinit();
        return checkItem(alloc, host, item, &out, &control, &baseline);
    }

    var fx = try Fixture.init(alloc, &.{turn});
    defer fx.deinit();
    var out = try runHost(host, alloc, &fx, item, false);
    defer out.deinit();
    return checkItem(alloc, host, item, &out, null, null);
}

/// What the console host writes on its own: the same launcher and pseudo
/// console, with a child that asks for no terminal mode (`pz --version`).
/// Item 1 counts a sequence against pz only when the inline run carries it
/// more often than this run: the ConPTY of GitHub's Windows runners asks the
/// terminal for focus events (`?1004h`) itself, where the Windows 11 host
/// these rows were written on did not.
fn runBaseline(comptime host: Host, alloc: std.mem.Allocator, fx: *Fixture) !Outcome {
    const steps = [_]InteractiveStep{.{ .settle = .{ .quiet_ms = 500, .timeout_ms = 10000 } }};
    return runConpty(host, alloc, fx, &.{"--version"}, &steps);
}

/// Run the item's script under the host, with the stub serving the turn.
fn runHost(comptime host: Host, alloc: std.mem.Allocator, fx: *Fixture, comptime item: Item, fullscreen: bool) !Outcome {
    const steps = stepsFor(host, item);
    const thread = try std.Thread.spawn(.{}, kit.Stub.serve, .{&fx.stub});
    const out = runHostNoStub(host, alloc, fx, steps, fullscreen, item) catch |err| {
        fx.stub.pokeJoin(thread);
        return err;
    };
    fx.stub.pokeJoin(thread);
    return out;
}

fn runHostNoStub(comptime host: Host, alloc: std.mem.Allocator, fx: *Fixture, steps: []const InteractiveStep, fullscreen: bool, comptime item: Item) !Outcome {
    const argv = if (comptime item.withSession()) fx.argvWithSession() else if (fullscreen) fx.argvFullscreen() else fx.argv();
    return switch (comptime host.kind()) {
        .conpty => runConpty(host, alloc, fx, argv, steps),
        .conhost => runConhost(alloc, fx, argv, steps),
    };
}

// ── the ConPTY hosts (pz, or a shell, inside the pseudo console) ─────────────

fn runConpty(comptime host: Host, alloc: std.mem.Allocator, fx: *Fixture, argv: []const []const u8, steps: []const InteractiveStep) !Outcome {
    var env = try H.baseEnv(alloc, fx.home);
    defer env.deinit();
    harness.conpty.screen_cols = cols;
    harness.conpty.screen_rows = rows;

    const line = try commandLineAlloc(alloc, host, fx, argv);
    defer alloc.free(line);
    var raw = try harness.conpty.runCommandLineInteractive(alloc, fx.cwd, &env, line, steps);
    defer {
        alloc.free(raw.stderr);
        raw.stderr = &.{};
    }
    var out = Outcome{
        .alloc = alloc,
        .output = raw.output,
        .snapshots = try alloc.alloc(Snapshot, raw.snapshots.len),
        .term = raw.term,
    };
    errdefer out.deinit();
    for (raw.snapshots, 0..) |snap, i| {
        out.snapshots[i] = .{ .label = snap.label, .grid = snap.grid };
        raw.snapshots[i].grid = &.{};
    }
    alloc.free(raw.snapshots);
    return out;
}

/// The shell that starts pz: its path, or the system default.
fn shellPathAlloc(alloc: std.mem.Allocator, shell: Shell) ![]u8 {
    switch (shell) {
        .none => return alloc.dupe(u8, ""),
        .pwsh7 => {
            if (env_mod.getenv("PZ_TEST_PWSH")) |from_env| return alloc.dupe(u8, from_env);
            return alloc.dupe(u8, default_pwsh);
        },
        .pwsh5 => {
            const root = env_mod.getenv("SystemRoot") orelse "C:\\Windows";
            return std.fmt.allocPrint(alloc, "{s}\\System32\\WindowsPowerShell\\v1.0\\powershell.exe", .{root});
        },
        .cmd => {
            const comspec = env_mod.getenv("COMSPEC") orelse "C:\\Windows\\System32\\cmd.exe";
            return alloc.dupe(u8, comspec);
        },
    }
}

fn conhostPathAlloc(alloc: std.mem.Allocator) ![]u8 {
    const root = env_mod.getenv("SystemRoot") orelse "C:\\Windows";
    return std.fmt.allocPrint(alloc, "{s}\\System32\\conhost.exe", .{root});
}

fn pzPathAlloc(alloc: std.mem.Allocator) ![]u8 {
    return iog.realpathAlloc(alloc, iog.cwd(), build_options.pz_bin_path);
}

/// A Windows command line (the CRT rules `CreateProcessW` parses): every
/// argument quoted, so a temp path with a space cannot split the line.
fn quoteArg(alloc: std.mem.Allocator, out: *std.ArrayList(u8), arg: []const u8) !void {
    try out.append(alloc, '"');
    var backslashes: usize = 0;
    for (arg) |c| {
        if (c == '\\') {
            backslashes += 1;
            continue;
        }
        if (c == '"') {
            try out.appendNTimes(alloc, '\\', backslashes * 2 + 1);
        } else {
            try out.appendNTimes(alloc, '\\', backslashes);
        }
        backslashes = 0;
        try out.append(alloc, c);
    }
    try out.appendNTimes(alloc, '\\', backslashes * 2);
    try out.append(alloc, '"');
}

/// The whole command line the console runs: the shell, pz under it, and the
/// shell's own output after pz exited.
///
/// The legacy conhost gets a **batch file** rather than a nested `/d /s /c`
/// line: `conhost.exe` rebuilds its client's command line from its own
/// arguments, so the `""<pz>" …"` form that `cmd /s /c` takes apart correctly
/// arrives at cmd mangled (pz answered `run command failed: SyntaxError`).
/// A one-line `ir8-host.cmd` in the fixture's own directory has no nesting at
/// all, and it is deleted with the fixture.
fn commandLineAlloc(alloc: std.mem.Allocator, host: Host, fx: *Fixture, argv: []const []const u8) ![]u8 {
    const pz = try pzPathAlloc(alloc);
    defer alloc.free(pz);
    const shell = host.shell();
    if (shell == .none) {
        var line: std.ArrayList(u8) = .empty;
        errdefer line.deinit(alloc);
        try quoteArg(alloc, &line, pz);
        for (argv) |arg| {
            try line.append(alloc, ' ');
            try quoteArg(alloc, &line, arg);
        }
        return line.toOwnedSlice(alloc);
    }

    const exe = try shellPathAlloc(alloc, shell);
    defer alloc.free(exe);

    // The batch the legacy conhost's cmd runs.
    if (host.kind() == .conhost) {
        const batch_path = try writeHostBatch(alloc, fx, pz, argv);
        defer alloc.free(batch_path);
        const conhost_exe = try conhostPathAlloc(alloc);
        defer alloc.free(conhost_exe);
        var line: std.ArrayList(u8) = .empty;
        errdefer line.deinit(alloc);
        try quoteArg(alloc, &line, conhost_exe);
        try line.append(alloc, ' ');
        try quoteArg(alloc, &line, exe);
        try line.appendSlice(alloc, " /d /c ");
        try quoteArg(alloc, &line, batch_path);
        return line.toOwnedSlice(alloc);
    }

    var line: std.ArrayList(u8) = .empty;
    errdefer line.deinit(alloc);
    try quoteArg(alloc, &line, exe);
    switch (shell) {
        .pwsh7, .pwsh5 => {
            try line.appendSlice(alloc, " -NoLogo -NoProfile -Command ");
            try line.append(alloc, '"');
            try line.appendSlice(alloc, "& '");
            try line.appendSlice(alloc, pz);
            try line.append(alloc, '\'');
            for (argv) |arg| {
                try line.appendSlice(alloc, " '");
                try line.appendSlice(alloc, arg);
                try line.append(alloc, '\'');
            }
            try line.appendSlice(alloc, "; Write-Output ");
            try line.appendSlice(alloc, after_needle);
            try line.append(alloc, '"');
        },
        .cmd => {
            try line.appendSlice(alloc, " /d /s /c \"");
            try quoteArg(alloc, &line, pz);
            for (argv) |arg| {
                try line.append(alloc, ' ');
                try quoteArg(alloc, &line, arg);
            }
            try line.appendSlice(alloc, " & echo ");
            try line.appendSlice(alloc, after_needle);
            try line.append(alloc, '"');
        },
        .none => unreachable,
    }
    return line.toOwnedSlice(alloc);
}

/// The batch file the legacy conhost runs, in the fixture's directory: pz with
/// its arguments, then the shell's own line, then a wait that keeps the
/// console alive until the test has read it for the last time (`done_name`,
/// written by `runConhost`). A fixed pause closed the console under a slow
/// snapshot: `AttachConsole` then answers 87. The wait looks for the file
/// about once a second and gives up after two minutes, so a test that never
/// writes it cannot keep the console forever (the job object ends it anyway).
fn writeHostBatch(alloc: std.mem.Allocator, fx: *Fixture, pz: []const u8, argv: []const []const u8) ![]u8 {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    try text.appendSlice(alloc, "@echo off\r\n");
    try quoteArg(alloc, &text, pz);
    for (argv) |arg| {
        try text.append(alloc, ' ');
        try quoteArg(alloc, &text, arg);
    }
    try text.appendSlice(alloc, "\r\necho ");
    try text.appendSlice(alloc, after_needle);
    try text.appendSlice(alloc, "\r\nset /a ir8_polls=0\r\n:ir8_wait\r\nif exist " ++ done_name ++ " goto ir8_end\r\n" ++
        "set /a ir8_polls+=1\r\nif %ir8_polls% geq 120 goto ir8_end\r\nping -n 2 127.0.0.1 >nul\r\ngoto ir8_wait\r\n:ir8_end\r\n");
    try fx.tmp.dir.writeFile(iog.get(), .{ .sub_path = "ir8-host.cmd", .data = text.items });
    return std.fmt.allocPrint(alloc, "{s}\\ir8-host.cmd", .{fx.cwd});
}

// ── the legacy conhost host ──────────────────────────────────────────────────

const win = std.os.windows;
const HANDLE = win.HANDLE;
const DWORD = u32;
const BOOL = i32;
const HPCON = *anyopaque;

const COORD = extern struct { x: i16, y: i16 };
const STARTUPINFOW = extern struct {
    cb: DWORD,
    lpReserved: ?[*:0]u16 = null,
    lpDesktop: ?[*:0]u16 = null,
    lpTitle: ?[*:0]u16 = null,
    dwX: DWORD = 0,
    dwY: DWORD = 0,
    dwXSize: DWORD = 0,
    dwYSize: DWORD = 0,
    dwXCountChars: DWORD = 0,
    dwYCountChars: DWORD = 0,
    dwFillAttribute: DWORD = 0,
    dwFlags: DWORD = 0,
    wShowWindow: u16 = 0,
    cbReserved2: u16 = 0,
    lpReserved2: ?*u8 = null,
    hStdInput: ?HANDLE = null,
    hStdOutput: ?HANDLE = null,
    hStdError: ?HANDLE = null,
};
const PROCESS_INFORMATION = extern struct {
    hProcess: ?HANDLE = null,
    hThread: ?HANDLE = null,
    dwProcessId: DWORD = 0,
    dwThreadId: DWORD = 0,
};
const IO_COUNTERS = extern struct {
    ReadOperationCount: u64,
    WriteOperationCount: u64,
    OtherOperationCount: u64,
    ReadTransferCount: u64,
    WriteTransferCount: u64,
    OtherTransferCount: u64,
};
const JOBOBJECT_BASIC_LIMIT_INFORMATION = extern struct {
    PerProcessUserTimeLimit: i64,
    PerJobUserTimeLimit: i64,
    LimitFlags: DWORD,
    MinimumWorkingSetSize: usize,
    MaximumWorkingSetSize: usize,
    ActiveProcessLimit: DWORD,
    Affinity: usize,
    PriorityClass: DWORD,
    SchedulingClass: DWORD,
};
const JOBOBJECT_EXTENDED_LIMIT_INFORMATION = extern struct {
    BasicLimitInformation: JOBOBJECT_BASIC_LIMIT_INFORMATION,
    IoInfo: IO_COUNTERS,
    ProcessMemoryLimit: usize,
    JobMemoryLimit: usize,
    PeakProcessMemoryUsed: usize,
    PeakJobMemoryUsed: usize,
};

const CREATE_UNICODE_ENVIRONMENT: DWORD = 0x00000400;
const WAIT_OBJECT_0: DWORD = 0;
const JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE: DWORD = 0x00002000;
const JobObjectExtendedLimitInformation: DWORD = 9;

extern "kernel32" fn CreateProcessW(
    app: ?[*:0]const u16,
    cmd: ?[*:0]u16,
    pattrs: ?*anyopaque,
    tattrs: ?*anyopaque,
    inherit: BOOL,
    flags: DWORD,
    env: ?*anyopaque,
    cwd: ?[*:0]const u16,
    si: *STARTUPINFOW,
    pi: *PROCESS_INFORMATION,
) callconv(.winapi) BOOL;
extern "kernel32" fn CreateJobObjectW(attrs: ?*anyopaque, name: ?[*:0]const u16) callconv(.winapi) ?HANDLE;
extern "kernel32" fn SetInformationJobObject(job: HANDLE, class: DWORD, info: *anyopaque, len: DWORD) callconv(.winapi) BOOL;
extern "kernel32" fn AssignProcessToJobObject(job: HANDLE, proc: HANDLE) callconv(.winapi) BOOL;
extern "kernel32" fn TerminateJobObject(job: HANDLE, code: u32) callconv(.winapi) BOOL;
extern "kernel32" fn TerminateProcess(proc: HANDLE, code: u32) callconv(.winapi) BOOL;
extern "kernel32" fn WaitForSingleObject(h: HANDLE, ms: DWORD) callconv(.winapi) DWORD;
extern "kernel32" fn GetExitCodeProcess(proc: HANDLE, code: *DWORD) callconv(.winapi) BOOL;
extern "kernel32" fn CloseHandle(h: HANDLE) callconv(.winapi) BOOL;
extern "kernel32" fn GetLastError() callconv(.winapi) DWORD;

fn sleepMs(ms: u64) void {
    iog.sleepNs(ms * std.time.ns_per_ms) catch {};
}

/// `conhost.exe cmd.exe …`, a job object that kills the whole tree when it is
/// closed (so a failed test cannot leave a console window behind), and the
/// helper's answer about which console to read.
const LegacyConsole = struct {
    conhost: HANDLE,
    job: ?HANDLE,
    cmd_pid: DWORD,

    fn killTree(self: *LegacyConsole) void {
        if (self.job) |job| {
            // KILL_ON_JOB_CLOSE also fires here; the explicit call is what
            // reaches a conhost that outlived its client.
            _ = TerminateJobObject(job, 1);
        } else {
            _ = TerminateProcess(self.conhost, 1);
        }
    }
};

fn runConhost(alloc: std.mem.Allocator, fx: *Fixture, argv: []const []const u8, steps: []const InteractiveStep) !Outcome {
    const helper = try helperPathAlloc(alloc);
    defer alloc.free(helper);
    const line = try commandLineAlloc(alloc, .conhost_cmd, fx, argv);
    defer alloc.free(line);
    const line16 = try std.unicode.utf8ToUtf16LeAllocZ(alloc, line);
    defer alloc.free(line16);
    const cwd16 = try std.unicode.utf8ToUtf16LeAllocZ(alloc, fx.cwd);
    defer alloc.free(cwd16);

    // The env block: "k=v\0…\0\0" in UTF-16.
    var env = try H.baseEnv(alloc, fx.home);
    defer env.deinit();
    var env8: std.ArrayList(u8) = .empty;
    defer env8.deinit(alloc);
    for (env.keys(), env.values()) |k, v| {
        try env8.appendSlice(alloc, k);
        try env8.append(alloc, '=');
        try env8.appendSlice(alloc, v);
        try env8.append(alloc, 0);
    }
    try env8.append(alloc, 0);
    const env16 = try std.unicode.utf8ToUtf16LeAlloc(alloc, env8.items);
    defer alloc.free(env16);

    // No inherited std handles: this console is its own host, and the runner's
    // stdio must not be touched.
    var si = STARTUPINFOW{ .cb = @sizeOf(STARTUPINFOW) };
    var pi = PROCESS_INFORMATION{};
    if (CreateProcessW(null, line16.ptr, null, null, 0, CREATE_UNICODE_ENVIRONMENT, env16.ptr, cwd16.ptr, &si, &pi) == 0) {
        std.debug.print("[IR8-HOST] CreateProcessW failed GetLastError={d} cmd={s}\n", .{ GetLastError(), line });
        return error.LegacyConsoleFailed;
    }
    _ = CloseHandle(pi.hThread.?);
    var console = LegacyConsole{ .conhost = pi.hProcess.?, .job = null, .cmd_pid = 0 };
    defer {
        console.killTree();
        if (console.job) |job| _ = CloseHandle(job);
        _ = CloseHandle(console.conhost);
    }

    // Best effort job: without it the cleanup is the single TerminateProcess.
    var limits = JOBOBJECT_EXTENDED_LIMIT_INFORMATION{
        .BasicLimitInformation = std.mem.zeroes(JOBOBJECT_BASIC_LIMIT_INFORMATION),
        .IoInfo = std.mem.zeroes(IO_COUNTERS),
        .ProcessMemoryLimit = 0,
        .JobMemoryLimit = 0,
        .PeakProcessMemoryUsed = 0,
        .PeakJobMemoryUsed = 0,
    };
    limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    if (CreateJobObjectW(null, null)) |job| {
        if (SetInformationJobObject(job, JobObjectExtendedLimitInformation, &limits, @sizeOf(JOBOBJECT_EXTENDED_LIMIT_INFORMATION)) != 0 and
            AssignProcessToJobObject(job, console.conhost) != 0)
        {
            console.job = job;
        } else {
            _ = CloseHandle(job);
        }
    }

    console.cmd_pid = try helperFind(alloc, helper, pi.dwProcessId, "cmd.exe");
    // The conhost default window of this machine is 120x30; every other host of
    // the checklist is 120x40.
    try helperResize(alloc, helper, console.cmd_pid, cols, rows);

    var snaps: std.ArrayList(Snapshot) = .empty;
    defer {
        for (snaps.items) |snap| alloc.free(snap.grid);
        snaps.deinit(alloc);
    }

    var steps_err: ?anyerror = null;
    runConhostSteps(alloc, helper, console.cmd_pid, fx, steps, &snaps) catch |err| {
        steps_err = err;
    };
    if (steps_err) |err| {
        // Say what the console showed when the step failed: a legacy conhost
        // gives no byte stream to read back.
        if (helperSnapshot(alloc, helper, console.cmd_pid, fx, 999)) |grid| {
            std.debug.print("[IR8-HOST conhost] the console when {s} was reached:\n{s}\n", .{ @errorName(err), grid.grid });
            alloc.free(grid.grid);
        } else |_| {
            std.debug.print("[IR8-HOST conhost] no snapshot of the console either ({s})\n", .{@errorName(err)});
        }
        if (snaps.items.len != 0) {
            std.debug.print("[IR8-HOST conhost] last snapshot ({s}):\n{s}\n", .{ snaps.items[snaps.items.len - 1].label, snaps.items[snaps.items.len - 1].grid });
        }
        return err;
    }
    // Every snapshot is taken: let the batch end, and the console with it.
    try fx.tmp.dir.writeFile(iog.get(), .{ .sub_path = done_name, .data = "" });

    // The console ends when its last client ends. A failure here is a leak,
    // not a result: kill the tree so no window stays alive.
    var term: ?std.process.Child.Term = null;
    if (WaitForSingleObject(console.conhost, 20000) != WAIT_OBJECT_0) {
        std.debug.print("[IR8-HOST conhost] the console did not close within 20 s; killing it\n", .{});
        console.killTree();
        _ = WaitForSingleObject(console.conhost, 5000);
    } else {
        var code: DWORD = 0;
        _ = GetExitCodeProcess(console.conhost, &code);
        term = .{ .exited = @truncate(code) };
    }

    return .{ .alloc = alloc, .output = try alloc.alloc(u8, 0), .snapshots = try snaps.toOwnedSlice(alloc), .term = term };
}

fn runConhostSteps(
    alloc: std.mem.Allocator,
    helper: []const u8,
    pid: DWORD,
    fx: *Fixture,
    steps: []const InteractiveStep,
    snaps: *std.ArrayList(Snapshot),
) !void {
    for (steps, 0..) |step, index| switch (step) {
        .inject => |data| try helperKeys(alloc, helper, pid, data),
        .wait_for => |w| try helperWait(alloc, helper, pid, w.text, w.timeout_ms),
        .wait_gone => |w| try conhostWaitGone(alloc, helper, pid, fx, w.text, w.timeout_ms),
        .settle => |s| try conhostSettle(alloc, helper, pid, fx, s.quiet_ms, s.timeout_ms),
        .wait_until => |w| try conhostWaitUntil(alloc, helper, pid, fx, w.what, w.check, w.timeout_ms),
        .snapshot => |label| {
            const grid = try helperSnapshot(alloc, helper, pid, fx, index);
            errdefer alloc.free(grid.grid);
            try snaps.append(alloc, .{ .label = label, .grid = grid.grid, .window_top = grid.window_top });
        },
        .extract_ast => |label| {
            const grid = try helperSnapshot(alloc, helper, pid, fx, index);
            errdefer alloc.free(grid.grid);
            try snaps.append(alloc, .{ .label = label, .grid = grid.grid, .window_top = grid.window_top });
        },
        .sleep => |ms| sleepMs(ms),
        .resize => |r| try helperResize(alloc, helper, pid, r.cols, r.rows),
        // A console process has no SIGTERM to send; nothing to do.
        .signal => sleepMs(20),
    };
}

/// The snapshot file the three polls below overwrite (`helperSnapshot`'s index).
const poll_index: usize = 990;

/// `wait_gone` on the legacy console: its buffer is read again until `text` is
/// not in it, at most `timeout_ms`.
fn conhostWaitGone(alloc: std.mem.Allocator, helper: []const u8, pid: DWORD, fx: *Fixture, text: []const u8, timeout_ms: u64) !void {
    const deadline = iog.unixMilli() + @as(i64, @intCast(timeout_ms));
    while (true) {
        const grid = try helperSnapshot(alloc, helper, pid, fx, poll_index);
        const has = std.mem.indexOf(u8, grid.grid, text) != null;
        alloc.free(grid.grid);
        if (!has) return;
        if (iog.unixMilli() >= deadline) {
            std.debug.print("[IR8-HOST conhost] '{s}' is still on the console after {d} ms\n", .{ text, timeout_ms });
            return error.WaitGoneTimedOut;
        }
        sleepMs(50);
    }
}

/// `wait_until` on the legacy console: its buffer is read again until `check`
/// holds, at most `timeout_ms`.
fn conhostWaitUntil(alloc: std.mem.Allocator, helper: []const u8, pid: DWORD, fx: *Fixture, what: []const u8, check: *const fn ([]const u8) bool, timeout_ms: u64) !void {
    const deadline = iog.unixMilli() + @as(i64, @intCast(timeout_ms));
    while (true) {
        const grid = try helperSnapshot(alloc, helper, pid, fx, poll_index);
        const holds = check(grid.grid);
        alloc.free(grid.grid);
        if (holds) return;
        if (iog.unixMilli() >= deadline) {
            std.debug.print("[IR8-HOST conhost] not reached after {d} ms: {s}\n", .{ timeout_ms, what });
            return error.WaitUntilTimedOut;
        }
        sleepMs(50);
    }
}

/// `settle` on the legacy console: it gives no byte stream to watch, so the
/// buffer is read until two reads `quiet_ms` apart are the same, at most
/// `timeout_ms`.
fn conhostSettle(alloc: std.mem.Allocator, helper: []const u8, pid: DWORD, fx: *Fixture, quiet_ms: u64, timeout_ms: u64) !void {
    const deadline = iog.unixMilli() + @as(i64, @intCast(timeout_ms));
    var last = (try helperSnapshot(alloc, helper, pid, fx, poll_index)).grid;
    defer alloc.free(last);
    while (true) {
        sleepMs(quiet_ms);
        const next = (try helperSnapshot(alloc, helper, pid, fx, poll_index)).grid;
        if (std.mem.eql(u8, last, next)) {
            alloc.free(next);
            return;
        }
        alloc.free(last);
        last = next;
        if (iog.unixMilli() >= deadline) {
            std.debug.print("[IR8-HOST conhost] the console kept changing for {d} ms\n", .{timeout_ms});
            return error.SettleTimedOut;
        }
    }
}

// ── the conhost helper ───────────────────────────────────────────────────────

fn helperPathAlloc(alloc: std.mem.Allocator) ![]u8 {
    if (!@hasDecl(build_options, "conhost_helper_path")) return error.ConhostHelperMissing;
    return iog.realpathAlloc(alloc, iog.cwd(), build_options.conhost_helper_path);
}

const HelperResult = struct {
    code: u8,
    stdout: []u8,

    fn deinit(self: *HelperResult, alloc: std.mem.Allocator) void {
        if (self.stdout.len != 0) alloc.free(self.stdout);
    }
};

/// One helper invocation: a separate process, so the runner's own stdio is
/// never detached from its console.
fn helperRun(alloc: std.mem.Allocator, helper: []const u8, args: []const []const u8) !HelperResult {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(alloc);
    try argv.append(alloc, helper);
    for (args) |arg| try argv.append(alloc, arg);
    var child = try std.process.spawn(iog.get(), .{
        .argv = argv.items,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .inherit,
    });
    var stdout: []u8 = &.{};
    if (child.stdout) |f| {
        child.stdout = null;
        stdout = iog.readFileAllocHandle(alloc, f, 4096) catch &.{};
        iog.close(f);
    }
    const term = child.wait(iog.get()) catch std.process.Child.Term{ .exited = 255 };
    return .{ .code = exitedCode(term), .stdout = stdout };
}

fn helperFind(alloc: std.mem.Allocator, helper: []const u8, parent: DWORD, exe_name: []const u8) !DWORD {
    var parent_buf: [16]u8 = undefined;
    const parent_text = try std.fmt.bufPrint(&parent_buf, "{d}", .{parent});
    var res = try helperRun(alloc, helper, &.{ "find", parent_text, exe_name });
    defer res.deinit(alloc);
    if (res.code != 0) return error.ConhostClientMissing;
    const text = std.mem.trim(u8, res.stdout, " \r\n");
    return std.fmt.parseInt(DWORD, text, 10) catch error.ConhostClientMissing;
}

fn helperWait(alloc: std.mem.Allocator, helper: []const u8, pid: DWORD, needle: []const u8, timeout_ms: u64) !void {
    var pid_buf: [16]u8 = undefined;
    var ms_buf: [16]u8 = undefined;
    const pid_text = try std.fmt.bufPrint(&pid_buf, "{d}", .{pid});
    const ms_text = try std.fmt.bufPrint(&ms_buf, "{d}", .{timeout_ms});
    var res = try helperRun(alloc, helper, &.{ "wait", pid_text, ms_text, needle });
    defer res.deinit(alloc);
    if (res.code == 0) return;
    std.debug.print("[IR8-HOST conhost] waiting for '{s}' failed (helper exit {d})\n", .{ needle, res.code });
    return error.WaitForTimedOut;
}

const Grid = struct { grid: []u8, window_top: usize };

fn helperSnapshot(alloc: std.mem.Allocator, helper: []const u8, pid: DWORD, fx: *Fixture, index: usize) !Grid {
    const path = try std.fmt.allocPrint(alloc, "{s}\\ir8-snap-{d}.txt", .{ fx.cwd, index });
    defer alloc.free(path);
    var pid_buf: [16]u8 = undefined;
    const pid_text = try std.fmt.bufPrint(&pid_buf, "{d}", .{pid});
    var res = try helperRun(alloc, helper, &.{ "snapshot", pid_text, path });
    defer res.deinit(alloc);
    if (res.code != 0) return error.ConhostSnapshotFailed;

    const file = try iog.openFile(std.Io.Dir.cwd(), path, .{});
    defer iog.close(file);
    const raw = try iog.readFileAllocHandle(alloc, file, 4 * 1024 * 1024);
    defer alloc.free(raw);
    return parseSnapshot(alloc, raw);
}

/// The helper writes a `META …` line (the window's top row and the geometry)
/// followed by the whole buffer. Trailing blank rows are cut so that the grid
/// ends where the frame ends, as the frame-based hosts' grids do.
fn parseSnapshot(alloc: std.mem.Allocator, raw: []const u8) !Grid {
    const nl = std.mem.indexOfScalar(u8, raw, '\n') orelse return error.ConhostSnapshotFailed;
    const meta = raw[0..nl];
    var window_top: usize = 0;
    if (std.mem.indexOf(u8, meta, " top=")) |at| {
        const rest = meta[at + " top=".len ..];
        const end = std.mem.indexOfScalar(u8, rest, ' ') orelse rest.len;
        window_top = std.fmt.parseInt(usize, rest[0..end], 10) catch 0;
    }
    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(alloc);
    var it = std.mem.splitScalar(u8, raw[nl + 1 ..], '\n');
    while (it.next()) |line| try lines.append(alloc, line);
    var end = lines.items.len;
    while (end > 0 and lines.items[end - 1].len == 0) end -= 1;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    for (lines.items[0..end], 0..) |line, i| {
        if (i > 0) try out.append(alloc, '\n');
        try out.appendSlice(alloc, line);
    }
    return .{ .grid = try out.toOwnedSlice(alloc), .window_top = window_top };
}

/// The keystrokes of an `.inject` step as console input records: a printable
/// run goes as text, the control keys as their own key event.
fn helperKeys(alloc: std.mem.Allocator, helper: []const u8, pid: DWORD, data: []const u8) !void {
    var pid_buf: [16]u8 = undefined;
    const pid_text = try std.fmt.bufPrint(&pid_buf, "{d}", .{pid});
    var i: usize = 0;
    while (i < data.len) {
        const left = std.mem.startsWith(u8, data[i..], "\x1b[D");
        const single: ?[]const u8 = if (left) "left" else switch (data[i]) {
            '\r' => "enter",
            0x1b => "esc",
            0x03 => "ctrlc",
            0x0f => "ctrlo",
            else => null,
        };
        if (single) |spec| {
            var res = try helperRun(alloc, helper, &.{ "keys", pid_text, spec });
            defer res.deinit(alloc);
            if (res.code != 0) return error.ConhostKeyFailed;
            i += if (left) @as(usize, 3) else 1;
            continue;
        }
        const start = i;
        while (i < data.len and data[i] != '\r' and data[i] != 0x1b and data[i] != 0x03 and data[i] != 0x0f) i += 1;
        const spec = try std.fmt.allocPrint(alloc, "text:{s}", .{data[start..i]});
        defer alloc.free(spec);
        var res = try helperRun(alloc, helper, &.{ "keys", pid_text, spec });
        defer res.deinit(alloc);
        if (res.code != 0) return error.ConhostKeyFailed;
    }
}

fn helperResize(alloc: std.mem.Allocator, helper: []const u8, pid: DWORD, w: u16, h: u16) !void {
    var pid_buf: [16]u8 = undefined;
    var w_buf: [8]u8 = undefined;
    var h_buf: [8]u8 = undefined;
    const pid_text = try std.fmt.bufPrint(&pid_buf, "{d}", .{pid});
    const w_text = try std.fmt.bufPrint(&w_buf, "{d}", .{w});
    const h_text = try std.fmt.bufPrint(&h_buf, "{d}", .{h});
    var res = try helperRun(alloc, helper, &.{ "resize", pid_text, w_text, h_text });
    defer res.deinit(alloc);
    if (res.code != 0) {
        std.debug.print("[IR8-HOST conhost] the console refused the resize to {d}x{d} (helper exit {d})\n", .{ w, h, res.code });
        return error.ConhostResizeFailed;
    }
}

// The console's own mode is not asserted here; `conhost_helper.zig` has an
// `outmode <pid>` command that prints it (`outmode=0x3` before pz starts on
// this host, `0x7` while pz runs), which is what named the item-7 difference
// the plan §7.1 records.


// ── the checks ───────────────────────────────────────────────────────────────

fn failInt(comptime item: Item, comptime host: Host, what: []const u8) error{TestUnexpectedResult} {
    std.debug.print("IR8-HOST {s} {d}: {s}\n", .{ host.tag(), item.number(), what });
    return error.TestUnexpectedResult;
}

const CheckErr = error{TestUnexpectedResult};

fn checkItem(alloc: std.mem.Allocator, comptime host: Host, comptime item: Item, out: *const Outcome, control: ?*const Outcome, baseline: ?*const Outcome) !void {
    switch (item) {
        .item1 => try check1(host, out, control, baseline),
        .item2 => try check2(host, item, out),
        .item3 => try check3(host, item, out),
        .item4 => try check4(host, item, out),
        .item5 => try check5(host, item, out),
        .item6 => try check6(alloc, host, item, out),
        .item7 => try check7(alloc, host, item, out),
    }
}

/// Item 1: no alternate screen and no mouse tracking; the output stays in the
/// terminal's own scrollback.
fn check1(comptime host: Host, out: *const Outcome, control: ?*const Outcome, baseline: ?*const Outcome) !void {
    if (comptime host.kind() == .conhost) {
        if (out.snapshots.len == 0) return failInt(.item1, host, "no snapshot of the console");
    }
    if (comptime host.kind() == .conpty) {
        // What the console host writes without being asked (`runBaseline`):
        // a sequence is the program's only where a run carries it more often.
        const base = baseline orelse return failInt(.item1, host, "no baseline run of the console host");
        // The positive control: the console stream carries the mouse-enable
        // sequences when the program asks for them, so their absence in the
        // inline run means something.
        const full = control orelse return failInt(.item1, host, "no full-screen control run");
        for ([_][]const u8{ "\x1b[?1000h", "\x1b[?1002h", "\x1b[?1003h", "\x1b[?1004h", "\x1b[?1006h", "\x1b[?7l", "\x1b[?9001h", "\x1b[?1004l", "\x1b[?1049h" }) |seq| {
            std.debug.print("EVIDENCE IR8 {s} 1: {s}: inline={d} full={d} baseline={d} (bytes inline={d} full={d} baseline={d})\n", .{ host.tag(), seq[1..], kit.count(out.output, seq), kit.count(full.output, seq), kit.count(base.output, seq), out.output.len, full.output.len, base.output.len });
        }
        for ([_]*const Outcome{ base, out }, [_][]const u8{ "baseline", "inline" }) |run, label| {
            std.debug.print("EVIDENCE IR8 {s} 1: {s} head: ", .{ host.tag(), label });
            for (run.output[0..@min(run.output.len, 300)]) |c| switch (c) {
                0x1b => std.debug.print("\\e", .{}),
                0x20...0x7e => std.debug.print("{c}", .{c}),
                else => std.debug.print("\\x{x:0>2}", .{c}),
            };
            std.debug.print("\n", .{});
        }
        if (kit.count(full.output, "\x1b[?1000h") <= kit.count(base.output, "\x1b[?1000h") or
            kit.count(full.output, "\x1b[?1006h") <= kit.count(base.output, "\x1b[?1006h"))
        {
            return failInt(.item1, host, "the full-screen run's stream carries no mouse-enable sequence of its own");
        }
        for ([_][]const u8{ "\x1b[?1000h", "\x1b[?1002h", "\x1b[?1003h", "\x1b[?1004h", "\x1b[?1006h", "\x1b[?7l" }) |absent| {
            const sent = kit.count(out.output, absent);
            const by_host = kit.count(base.output, absent);
            if (sent > by_host) {
                std.debug.print("IR8-HOST {s} 1: the inline run's stream carries {s} {d} time(s), the console host alone {d}\n", .{ host.tag(), absent, sent, by_host });
                return error.TestUnexpectedResult;
            }
        }
        // conhost consumes the alternate screen choice itself, so the absence
        // of 1049 is only an absence; the *effect* is what is checked below.
        try std.testing.expect(std.mem.indexOf(u8, out.output, "\x1b[?1049h") == null);
        try std.testing.expect(std.mem.indexOf(u8, out.output, "\x1b[?1049l") == null);

        // Every line of the answer was written once: the inline run appended
        // it to the scrollback instead of repainting the screen, while the
        // full-screen run rewrote it in place.
        var repainted = false;
        for (0..60) |i| {
            var needle_buf: [24]u8 = undefined;
            const needle = std.fmt.bufPrint(&needle_buf, "IR8A{d}.", .{i}) catch unreachable;
            const inline_writes = kit.count(out.output, needle);
            if (inline_writes != 1) {
                std.debug.print("IR8-HOST {s} 1: the inline run wrote '{s}' {d} times (expected 1)\n", .{ host.tag(), needle, inline_writes });
                return error.TestUnexpectedResult;
            }
            if (kit.count(full.output, needle) > 1) repainted = true;
        }
        if (!repainted) return failInt(.item1, host, "the full-screen run never rewrote the answer; the two layouts look the same");
        return;
    }

    // The legacy conhost has no byte stream. What it does show is the effect
    // the item is about: the answer is in the console's own buffer *above the
    // visible window* (only the normal buffer scrolls there, and an alternate
    // screen would have been discarded when pz exited), and the frame pz left
    // is still there afterwards.
    const last = out.snapshots[out.snapshots.len - 1];
    const grid = last.grid;
    const first_row = kit.rowIndexOf(grid, "IR8A0.") orelse return failInt(.item1, host, "the first answer line is not in the console buffer: the console did not keep the scrollback");
    const last_row = kit.rowIndexOf(grid, "IR8A59.") orelse return failInt(.item1, host, "the last answer line is not in the console buffer");
    if (first_row >= last.window_top) return failInt(.item1, host, "the first answer line is still inside the visible window: nothing scrolled");
    if (last_row < last.window_top) return failInt(.item1, host, "the last answer line is not on the visible window");
    // The frame pz left behind: the resume hint after it.
    if (std.mem.indexOf(u8, grid, "To resume this session:") == null) return failInt(.item1, host, "no resume hint in the console buffer");
}

/// Item 2: a 150-line reply is written once and scrolls; it is not redrawn.
fn check2(comptime host: Host, comptime item: Item, out: *const Outcome) !void {
    if (comptime host.kind() == .conpty) {
        if (out.snapshots.len < 1) return failInt(item, host, "no 'end' snapshot");
        const grid = out.snapshots[0].grid;
        try std.testing.expect(std.mem.indexOf(u8, grid, "IR8L149.") != null);
        try std.testing.expect(std.mem.indexOf(u8, grid, "IR8L0.") == null);
        for (0..150) |i| {
            var needle_buf: [24]u8 = undefined;
            const needle = std.fmt.bufPrint(&needle_buf, "IR8L{d}.", .{i}) catch unreachable;
            const seen = kit.count(out.output, needle);
            if (seen != 1) {
                std.debug.print("IR8-HOST {s} 2: '{s}' was written {d} times\n", .{ host.tag(), needle, seen });
                return error.TestUnexpectedResult;
            }
        }
        try std.testing.expectEqual(@as(usize, 0), kit.count(out.output, "\x1b[3J"));
        return;
    }

    // The legacy conhost keeps its scrollback in the screen buffer, so the
    // *whole* reply is readable there: the early lines are above the window and
    // every line occurs exactly once (a redraw in place or a smear would show
    // a line twice or a fragment).
    const last = out.snapshots[out.snapshots.len - 1];
    const grid = last.grid;
    const first_row = kit.rowIndexOf(grid, "IR8L0.") orelse return failInt(item, host, "IR8L0. is not in the console buffer");
    const last_row = kit.rowIndexOf(grid, "IR8L149.") orelse return failInt(item, host, "IR8L149. is not in the console buffer");
    if (first_row >= last.window_top) return failInt(item, host, "IR8L0. never left the visible window");
    if (last_row < last.window_top) return failInt(item, host, "IR8L149. is not on the visible window");
    for (0..150) |i| {
        var needle_buf: [24]u8 = undefined;
        const needle = std.fmt.bufPrint(&needle_buf, "IR8L{d}.", .{i}) catch unreachable;
        const seen = kit.count(grid, needle);
        if (seen != 1) {
            std.debug.print("IR8-HOST {s} 2: '{s}' occurs {d} times in the console buffer\n", .{ host.tag(), needle, seen });
            std.debug.print("--- console buffer ---\n{s}\n", .{grid});
            return error.TestUnexpectedResult;
        }
    }
}

/// Item 3: streaming rewrites no chat row; the footer keeps its rows.
fn check3(comptime host: Host, comptime item: Item, out: *const Outcome) !void {
    if (out.snapshots.len < 3) return failInt(item, host, "expected three streaming snapshots");
    const a = out.snapshots[0].grid;
    const b = out.snapshots[1].grid;
    const c = out.snapshots[2].grid;

    const a_at = kit.rowIndexOf(a, "IR8 chat A") orelse return failInt(item, host, "no 'IR8 chat A' in the first snapshot");
    const b_at = kit.rowIndexOf(b, "IR8 chat A") orelse return failInt(item, host, "no 'IR8 chat A' in the second snapshot");
    const c_at = kit.rowIndexOf(c, "IR8 chat A") orelse return failInt(item, host, "no 'IR8 chat A' in the third snapshot");
    try std.testing.expectEqual(a_at, b_at);
    try std.testing.expectEqual(a_at, c_at);
    try std.testing.expectEqualStrings(kit.rowAt(a, a_at).?, kit.rowAt(c, c_at).?);

    for ([_][]const u8{ a, b, c }) |grid| {
        if (std.mem.indexOf(u8, kit.lastRow(grid), "%") == null) {
            std.debug.print("--- console ---\n{s}\n", .{grid});
            return failInt(item, host, "the footer is not the last row");
        }
    }
}

/// Item 4: a narrower and a wider resize, no stray fragments, history intact.
///
/// On the legacy console this proves the history and the footer, not that pz
/// redrew the frame at the new width: its buffer cannot tell the redraw from
/// the console's own cut of each row (`afterResize`), so the frame before the
/// redraw passes the same checks.
fn check4(comptime host: Host, comptime item: Item, out: *const Outcome) !void {
    if (out.snapshots.len < 3) return failInt(item, host, "expected three snapshots (before, narrow, wide)");
    for (out.snapshots[0..3]) |snap| {
        if (std.mem.indexOf(u8, snap.grid, "IR8R3.") == null or std.mem.indexOf(u8, snap.grid, "IR8R0.") == null) {
            std.debug.print("--- console ({s}) ---\n{s}\n", .{ snap.label, snap.grid });
            return failInt(item, host, "the history is not intact after the resize");
        }
        if (std.mem.indexOf(u8, kit.lastRow(snap.grid), "%") == null) {
            std.debug.print("--- console ({s}) ---\n{s}\n", .{ snap.label, snap.grid });
            return failInt(item, host, "the footer is not the last row after the resize: a stray fragment is below it");
        }
    }
    if (comptime host.kind() == .conpty) {
        // This transcript fits in both viewports. Verify the editor was laid
        // out at each width and that the shell's scrollback survived.
        for (out.snapshots[1..3], [_]usize{ 90, 120 }) |snap, width| {
            const index = kit.lastRuleRow(snap.grid) orelse return failInt(item, host, "missing editor rule after resize");
            const rule = kit.rowAt(snap.grid, index) orelse return error.TestUnexpectedResult;
            try std.testing.expectEqual(width, kit.count(rule, "─"));
        }
        try std.testing.expectEqual(@as(usize, 0), kit.count(out.output, "\x1b[3J"));
    }
}

/// Item 5: the three selectors open in the editor slot; Esc restores it.
fn check5(comptime host: Host, comptime item: Item, out: *const Outcome) !void {
    if (out.snapshots.len < 7) return failInt(item, host, "expected seven snapshots");
    const editor = out.snapshots[0].grid;
    const settings = out.snapshots[1].grid;
    const after_settings = out.snapshots[2].grid;
    const model = out.snapshots[3].grid;
    const after_model = out.snapshots[4].grid;
    const resume_grid = out.snapshots[5].grid;
    const after_resume = out.snapshots[6].grid;

    for ([_][]const u8{ editor, settings, after_settings, model, after_model, resume_grid, after_resume }) |grid| {
        try std.testing.expect(std.mem.indexOf(u8, grid, "IR8 answer") != null);
    }
    const bottom = kit.bottomBlock(editor);
    if (bottom.len == 0) {
        std.debug.print("--- console ---\n{s}\n", .{editor});
        return failInt(item, host, "the editor has no bottom rule to compare");
    }
    for ([_][]const u8{ settings, model, resume_grid }) |grid| {
        try std.testing.expect(kit.lastRuleRow(grid) == null);
        try std.testing.expect(std.mem.indexOf(u8, kit.lastRow(grid), "%") != null);
    }
    try std.testing.expect(std.mem.indexOf(u8, settings, "Auto-compact") != null);
    try std.testing.expect(std.mem.indexOf(u8, model, "Select Model") != null);
    try std.testing.expect(std.mem.indexOf(u8, resume_grid, "Resume Session (Current Folder)") != null);

    try std.testing.expect(std.mem.indexOf(u8, after_settings, "Auto-compact") == null);
    try std.testing.expectEqualStrings(std.mem.trimEnd(u8, bottom, "\n"), std.mem.trimEnd(u8, kit.bottomBlock(after_settings), "\n"));
    try std.testing.expect(std.mem.indexOf(u8, after_model, "Select Model") == null);
    try std.testing.expectEqualStrings(std.mem.trimEnd(u8, bottom, "\n"), std.mem.trimEnd(u8, kit.bottomBlock(after_model), "\n"));
    try std.testing.expect(std.mem.indexOf(u8, after_resume, "Resume Session") == null);
    try std.testing.expectEqualStrings(std.mem.trimEnd(u8, bottom, "\n"), std.mem.trimEnd(u8, kit.bottomBlock(after_resume), "\n"));
}

/// Item 6: `/` opens the menu under the editor, Esc closes it, no chat row
/// changes.
fn check6(alloc: std.mem.Allocator, comptime host: Host, comptime item: Item, out: *const Outcome) !void {
    if (out.snapshots.len < 3) return failInt(item, host, "expected three snapshots");
    const editor = out.snapshots[0].grid;
    const menu = out.snapshots[1].grid;
    const closed = out.snapshots[2].grid;

    const rule = kit.lastRuleRow(menu) orelse {
        std.debug.print("--- console ---\n{s}\n", .{menu});
        return failInt(item, host, "the menu has no editor rule above it");
    };
    const entry = kit.rowIndexOf(menu, "/model") orelse {
        std.debug.print("--- console ---\n{s}\n", .{menu});
        return failInt(item, host, "the menu has no /model row");
    };
    const footer = kit.rowIndexOf(menu, "%") orelse return failInt(item, host, "no footer row");
    try std.testing.expect(rule < entry);
    try std.testing.expect(entry < footer);

    const answer_at = kit.rowIndexOf(editor, "IR8 answer") orelse return failInt(item, host, "no answer row in the editor snapshot");
    const menu_answer_at = kit.rowIndexOf(menu, "IR8 answer") orelse return failInt(item, host, "no answer row in the menu snapshot");
    try std.testing.expectEqual(answer_at, menu_answer_at);
    try std.testing.expectEqualStrings(kit.rowAt(editor, answer_at).?, kit.rowAt(menu, menu_answer_at).?);

    try std.testing.expect(kit.rowIndexOf(closed, "/model") == null);
    const under_editor = try lastRowsAlloc(alloc, editor, 2);
    defer alloc.free(under_editor);
    const under_closed = try lastRowsAlloc(alloc, closed, 2);
    defer alloc.free(under_closed);
    try std.testing.expectEqualStrings(under_editor, under_closed);
}

/// Item 7: Ctrl+C twice leaves the frame and prints the hint; the shell's own
/// next output lands on the row under the hint.
fn check7(alloc: std.mem.Allocator, comptime host: Host, comptime item: Item, out: *const Outcome) !void {
    if (out.snapshots.len < 2) return failInt(item, host, "expected a before and an after snapshot");
    if (exitedCode(out.term) != 0) {
        std.debug.print("IR8-HOST {s} 7: the run ended with code {d}\n", .{ host.tag(), exitedCode(out.term) });
        return error.TestUnexpectedResult;
    }
    const before = out.snapshots[0].grid;
    const after = out.snapshots[1].grid;
    if (std.mem.indexOf(u8, before, "IR8 answer") == null) return failInt(item, host, "the answer is not on the screen before the exit");
    if (std.mem.indexOf(u8, after, "IR8 answer") == null) {
        std.debug.print("--- console after the exit ---\n{s}\n", .{after});
        return failInt(item, host, "the answer is not on the screen after the exit");
    }
    if (std.mem.indexOf(u8, kit.lastRow(before), "%") == null) {
        std.debug.print("--- console before the exit ---\n{s}\n", .{before});
        return failInt(item, host, "the footer is not the last row before the exit");
    }
    if (std.mem.indexOf(u8, after, "0.0%") == null) {
        std.debug.print("--- console after the exit ---\n{s}\n", .{after});
        return failInt(item, host, "the footer is not on the screen after the exit");
    }

    const hint_at = std.mem.indexOf(u8, after, "To resume this session:") orelse {
        std.debug.print("--- console ---\n{s}\n", .{after});
        return failInt(item, host, "no resume hint on the screen");
    };
    if (std.mem.indexOf(u8, after, "0.0%")) |footer_at| try std.testing.expect(footer_at < hint_at);

    if (comptime host != .win_conpty) {
        // Item 8's own check: the shell's output after pz exited is on the row
        // under the resume hint, so pz neither left the cursor in the wrong
        // place nor left console modes that garble the shell's line.
        const last = out.snapshots[out.snapshots.len - 1].grid;
        const hint_row = kit.rowIndexOf(last, "To resume this session:") orelse return failInt(item, host, "the resume hint is not in the final console");
        const after_row = kit.rowIndexOf(last, after_needle) orelse {
            std.debug.print("--- console ---\n{s}\n", .{last});
            return failInt(item, host, "the shell's own output after pz is not in the console");
        };
        if (after_row != hint_row + 1) {
            std.debug.print("IR8-HOST {s} 7: '{s}' is on row {d}, the resume hint on row {d}\n", .{ host.tag(), after_needle, after_row, hint_row });
            std.debug.print("--- console ---\n{s}\n", .{last});
            return error.TestUnexpectedResult;
        }
    }
    _ = alloc;
}

/// The last `n` rows of a grid (one row per line), joined by newlines.
fn lastRowsAlloc(alloc: std.mem.Allocator, grid: []const u8, n: usize) ![]u8 {
    var lines: std.ArrayListUnmanaged([]const u8) = .empty;
    defer lines.deinit(alloc);
    var it = std.mem.splitScalar(u8, grid, '\n');
    while (it.next()) |line| try lines.append(alloc, line);
    if (lines.items.len == 0) return alloc.dupe(u8, "");
    const from = if (lines.items.len > n) lines.items.len - n else 0;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    for (lines.items[from..], 0..) |line, i| {
        if (i > 0) try out.append(alloc, '\n');
        try out.appendSlice(alloc, line);
    }
    return out.toOwnedSlice(alloc);
}
