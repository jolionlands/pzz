//! Windows interactive harness: the PTY layer for Windows targets.
//!
//! Windows has no forkpty(3). A Windows Terminal session is byte-oriented:
//! the terminal writes the key's byte sequence into the console input
//! stream, and the program writes VT bytes back. The Windows equivalent of
//! a PTY is therefore a pair of anonymous pipes - the child gets the read
//! end of one as stdin and the write end of the other as stdout, the same
//! handles a ConPTY hands over. The test drives the real `pz` binary and
//! parses the ANSI stream with the shared vscreen wrapper, so the
//! assertions match the POSIX harness byte for byte.
//!
//! Known difference: a pipe has no window size, so the child renders at the
//! 80x24 fallback of `tui_term.size` and `resize` steps are ignored. The
//! screen is parsed at 120x40 to keep long lines from wrapping in the
//! harness grid.
const std = @import("std");
const builtin = @import("builtin");
const win = std.os.windows;
const build_options = @import("build_options");
const iog = @import("iog");
const core_clipboard = @import("../core/clipboard.zig");
const core_clipboard_image = @import("../core/clipboard_image.zig");
const pty_screen_mod = @import("pty_screen.zig");

const PtyScreen = pty_screen_mod.PtyScreen;

extern "kernel32" fn PeekNamedPipe(
    hNamedPipe: win.HANDLE,
    lpBuffer: ?[*]u8,
    nBufferSize: win.DWORD,
    lpBytesRead: ?*win.DWORD,
    lpTotalBytesAvail: ?*win.DWORD,
    lpBytesLeftThisMessage: ?*win.DWORD,
) callconv(.winapi) c_int;
extern "kernel32" fn WaitForSingleObject(hObject: win.HANDLE, dwMilliseconds: win.DWORD) callconv(.winapi) win.DWORD;

const WAIT_OBJECT_0: win.DWORD = 0;
const WAIT_TIMEOUT: win.DWORD = 258;

/// Screen geometry of the harness grid.
pub const screen_cols: usize = 120;
pub const screen_rows: usize = 40;

pub const InteractiveStep = union(enum) {
    inject: []const u8,
    wait_for: struct { text: []const u8, timeout_ms: u64 = 5000 },
    snapshot: []const u8,
    extract_ast: []const u8,
    sleep: u64,
    resize: struct { cols: u16, rows: u16 },
};

pub const InteractiveOut = struct {
    output: []u8,
    stderr: []u8,
    snapshots: []Snapshot,
    /// The child's exit, null when the harness killed it: `kill` takes the
    /// child id with it, so there is nothing left to wait for.
    term: ?std.process.Child.Term,

    pub const Snapshot = struct {
        label: []const u8,
        grid: []u8,
    };

    pub fn deinit(self: *InteractiveOut, alloc: std.mem.Allocator) void {
        alloc.free(self.output);
        alloc.free(self.stderr);
        for (self.snapshots) |snap| alloc.free(snap.grid);
        alloc.free(self.snapshots);
        self.* = undefined;
    }
};

fn pzBinAlloc(alloc: std.mem.Allocator) ![]u8 {
    return try iog.realpathAlloc(alloc, iog.cwd(), build_options.pz_bin_path);
}

/// Environment for a test child: the parent environment minus the proxy
/// variables, plus the terminal hints pz reads.
pub fn baseEnv(alloc: std.mem.Allocator, home_abs: []const u8) !std.process.Environ.Map {
    var env = try iog.environMap(alloc);
    errdefer env.deinit();
    const drop = [_][]const u8{
        "HTTP_PROXY",  "http_proxy",  "HTTPS_PROXY", "https_proxy",
        "ALL_PROXY",   "all_proxy",   "NO_PROXY",    "no_proxy",
    };
    for (drop) |key| _ = env.swapRemove(key);
    try env.put("HOME", home_abs);
    try env.put("USERPROFILE", home_abs);
    try env.put("TERM", "xterm-256color");
    try env.put("COLUMNS", "100");
    try env.put("LINES", "32");
    try env.put("PZ_SKIP_VERSION_CHECK", "1");
    // The startup crest's intro is off for the walkthroughs: their screens
    // and their `settle` steps do not depend on the terminal's colours (the
    // build runner's environment closes the crest's gate on one host and
    // not on another). The crest's own tests remove it.
    try env.put("PZ_NO_ANIM", "1");
    return env;
}

/// Read whatever the child has written so far, without blocking.
///
/// The stderr is drained with the stdout: a Pi-profile run draws its TUI on
/// stderr when stdout is a pipe (`cli.tuiDrawsOnStderr`), so the terminal
/// setup bytes are there, and a pipe that is never read fills up and stops
/// the child from writing.
fn drain(
    stdout_file: *std.Io.File,
    stderr_file: *std.Io.File,
    screen: *PtyScreen,
    raw: *std.ArrayList(u8),
    stderr_raw: *std.ArrayList(u8),
    alloc: std.mem.Allocator,
) !void {
    try drainPipe(stdout_file, screen, raw, alloc, true);
    try drainPipe(stderr_file, null, stderr_raw, alloc, false);
}

/// Drain a pipe without blocking. The stderr pipe is drained the same way:
/// a blocking read there would hang when the child is still alive. It has no
/// screen to feed, so the screen is null there.
fn drainPipe(
    file: *std.Io.File,
    screen: ?*PtyScreen,
    raw: *std.ArrayList(u8),
    alloc: std.mem.Allocator,
    feed_screen: bool,
) !void {
    while (true) {
        var avail: win.DWORD = 0;
        if (PeekNamedPipe(file.handle, null, 0, null, &avail, null) == 0) return;
        if (avail == 0) return;
        var buf: [8192]u8 = undefined;
        const want = @min(avail, buf.len);
        const n = file.readStreaming(iog.get(), &.{buf[0..want]}) catch |err| switch (err) {
            error.EndOfStream => return,
            else => return err,
        };
        if (n == 0) return;
        try raw.appendSlice(alloc, buf[0..n]);
        if (feed_screen) {
            if (screen) |s| try s.feed(buf[0..n]);
        }
    }
}

fn childExited(child: *std.process.Child) bool {
    const h = child.id orelse return true;
    return WaitForSingleObject(h, 0) == WAIT_OBJECT_0;
}

fn sleepMs(ms: u64) void {
    iog.sleepNs(ms * std.time.ns_per_ms) catch {};
}

/// The report of a `wait_for` that ran out of time.
///
/// The needle it waited for and the screen that was there go to stderr. The
/// pipe harness runs pz in its line-buffered mode, where a command's plain
/// output is painted over by the next frame, so a needle that never shows up
/// is not always a bug: the report says what was waited for and what was on
/// screen, so the next failure of this kind reads at once.
fn reportWaitTimeout(alloc: std.mem.Allocator, screen: *PtyScreen, text: []const u8, timeout_ms: u64) void {
    std.debug.print("[pty] wait_for timed out after {d} ms, waiting for: {s}\n", .{ timeout_ms, text });
    if (screen.textGrid()) |grid| {
        defer alloc.free(grid);
        std.debug.print("[pty] screen:\n{s}\n", .{grid});
    } else |_| {}
}

/// Drive the real `pz` binary over a pipe pair and return the captured
/// output plus the requested screen snapshots.
pub fn runPtyInteractive(
    alloc: std.mem.Allocator,
    cwd: []const u8,
    env: *const std.process.Environ.Map,
    pz_args: []const []const u8,
    steps: []const InteractiveStep,
) !InteractiveOut {
    const pz_bin = try pzBinAlloc(alloc);
    defer alloc.free(pz_bin);

    var argv = std.ArrayList([]const u8).empty;
    defer argv.deinit(alloc);
    try argv.append(alloc, pz_bin);
    for (pz_args) |arg| try argv.append(alloc, arg);

    var child = try std.process.spawn(iog.get(), .{
        .argv = argv.items,
        .cwd = .{ .path = cwd },
        .environ_map = env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    });

    var stdin_file = child.stdin orelse return error.TestUnexpectedResult;
    var stdout_file = child.stdout orelse return error.TestUnexpectedResult;
    var stderr_file = child.stderr orelse return error.TestUnexpectedResult;
    child.stdin = null;
    child.stdout = null;
    child.stderr = null;

    var screen = try PtyScreen.init(alloc, screen_cols, screen_rows);
    defer screen.deinit();

    var raw = std.ArrayList(u8).empty;
    defer raw.deinit(alloc);

    // The child's stderr is drained as we go: a child that dies early says
    // why there, and the test needs that text.
    var stderr_raw = std.ArrayList(u8).empty;
    defer stderr_raw.deinit(alloc);

    var snaps = std.ArrayList(InteractiveOut.Snapshot).empty;
    defer {
        for (snaps.items) |snap| alloc.free(snap.grid);
        snaps.deinit(alloc);
    }

    var finished = false;
    defer if (!finished) {
        // `kill` takes the child id with it: waiting after a kill is an
        // error, not a reap.
        if (child.id != null) child.kill(iog.get());
    };

    for (steps) |step| {
        switch (step) {
            .inject => |data| {
                // Drain first: the child blocks on write(stdout) once the pipe
                // buffer is full, so it could not read the injected bytes.
                try drain(&stdout_file, &stderr_file, &screen, &raw, &stderr_raw, alloc);
                stdin_file.writeStreamingAll(iog.get(), data) catch |err| {
                    // The child is gone. Say so, with what it wrote on stderr,
                    // instead of panicking inside the write.
                    try drainPipe(&stderr_file, null, &stderr_raw, alloc, false);
                    std.debug.print("\n[pty] inject failed: {s}\n[pty] stderr: {s}\n", .{ @errorName(err), stderr_raw.items });
                    return err;
                };
            },
            .wait_for => |w| {
                const deadline = iog.unixMilli() + @as(i64, @intCast(w.timeout_ms));
                while (true) {
                    try drain(&stdout_file, &stderr_file, &screen, &raw, &stderr_raw, alloc);
                    // The grid is what the user sees; the plain text is what
                    // the child wrote, including the lines a repaint covered
                    // (the POSIX harness looks at both).
                    if (try screen.hasText(w.text)) break;
                    if (std.mem.indexOf(u8, screen.plain.items, w.text) != null) break;
                    if (iog.unixMilli() >= deadline) {
                        // The timeout is reported, never swallowed: the
                        // needle and the screen that was there go to stderr,
                        // so the next failure of this kind reads at once.
                        reportWaitTimeout(alloc, &screen, w.text, w.timeout_ms);
                        break;
                    }
                    sleepMs(10);
                }
            },
            .snapshot => |label| {
                try drain(&stdout_file, &stderr_file, &screen, &raw, &stderr_raw, alloc);
                const grid = try screen.textGrid();
                errdefer alloc.free(grid);
                try snaps.append(alloc, .{ .label = label, .grid = grid });
            },
            .extract_ast => |label| {
                try drain(&stdout_file, &stderr_file, &screen, &raw, &stderr_raw, alloc);
                const grid = try screen.textGrid();
                errdefer alloc.free(grid);
                try snaps.append(alloc, .{ .label = label, .grid = grid });
            },
            .sleep => |ms| {
                try drain(&stdout_file, &stderr_file, &screen, &raw, &stderr_raw, alloc);
                sleepMs(ms);
            },
            .resize => |r| {
                // A pipe carries no window size; the child keeps its 80x24
                // fallback. Recorded as a no-op instead of a silent lie.
                _ = r;
            },
        }
    }

    // Close stdin so the child sees EOF and exits, then drain the rest.
    stdin_file.close(iog.get());
    var waited_ms: u64 = 0;
    while (waited_ms < 2000) : (waited_ms += 10) {
        try drain(&stdout_file, &stderr_file, &screen, &raw, &stderr_raw, alloc);
        if (childExited(&child)) break;
        sleepMs(10);
    }
    const killed = !childExited(&child);
    if (killed) {
        // The child ignored the quit keys: kill it so the test cannot hang.
        // `kill` takes the child id with it, so there is nothing left to
        // wait for: waiting after a kill is an error, not a reap.
        child.kill(iog.get());
    }
    try drain(&stdout_file, &stderr_file, &screen, &raw, &stderr_raw, alloc);

    // Collect stderr (the child logs policy denials there). Drained without
    // blocking: a blocking read would hang while the child is alive.
    try drainPipe(&stderr_file, null, &stderr_raw, alloc, false);
    const term: ?std.process.Child.Term = if (killed) null else try child.wait(iog.get());
    // The child is reaped: the defer must not wait for it a second time.
    finished = true;
    // The child is gone now: take whatever is left.
    try drainPipe(&stderr_file, null, &stderr_raw, alloc, false);
    stderr_file.close(iog.get());
    stdout_file.close(iog.get());

    return .{
        .output = try raw.toOwnedSlice(alloc),
        .stderr = try stderr_raw.toOwnedSlice(alloc),
        .snapshots = try snaps.toOwnedSlice(alloc),
        .term = term,
    };
}

const fake_provider_cmd =
    "cat >/dev/null; sleep 0.1; printf 'text:Hello from fake provider!\n'; " ++
    "sleep 0.1; printf 'text: How can I help?\n'; sleep 0.1; printf 'stop:done\n'";

/// A provider that fills the transcript, so the wheel has something to
/// scroll.
const long_provider_cmd =
    "cat >/dev/null; sleep 0.1; " ++
    "i=0; while [ $i -lt 40 ]; do printf 'text:line %s of the transcript\\n' $i; i=$((i+1)); done; " ++
    "sleep 0.1; printf 'stop:done\n'";

test "pty win: fake provider round-trip with wait_for and snapshot" {
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    const cwd_abs = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd_abs);
    const home_abs = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_abs);

    var env = try baseEnv(alloc, home_abs);
    defer env.deinit();

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 20000 } },
        .{ .snapshot = "after_startup" },
        .{ .inject = "hello from test\n" },
        .{ .wait_for = .{ .text = "Hello from fake provider!", .timeout_ms = 20000 } },
        .{ .snapshot = "after_response" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };

    var out = try runPtyInteractive(
        alloc,
        cwd_abs,
        &env,
        &.{
            "--no-config",
            "--no-session",
            "--provider-cmd",
            fake_provider_cmd,
        },
        &steps,
    );
    defer out.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 2), out.snapshots.len);
    try std.testing.expect(std.mem.indexOf(u8, out.output, "Hello from fake provider!") != null);
    try std.testing.expect(out.snapshots[0].grid.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[1].grid, "Hello from fake provider!") != null);
}

/// The last row of the grid that has something on it.
///
/// The grid is wider and taller than the terminal the child renders on (a
/// pipe carries no window size, so the child uses its 80x24 fallback), so
/// the trailing rows are empty. The footer is the last row with text.
fn lastRow(grid: []const u8) []const u8 {
    var rest = grid;
    while (true) {
        const row = if (std.mem.indexOfScalar(u8, rest, '\n')) |nl| rest[0..nl] else rest;
        if (std.mem.trim(u8, row, " \t").len > 0) return row;
        if (std.mem.indexOfScalar(u8, rest, '\n')) |nl| {
            rest = rest[nl + 1 ..];
        } else return "";
    }
}

test "pty win: the real binary asks the terminal for mouse reports" {
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    const cwd_abs = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd_abs);
    const home_abs = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_abs);

    var env = try baseEnv(alloc, home_abs);
    defer env.deinit();

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 20000 } },
        .{ .inject = "/hotkeys \n" },
        .{ .wait_for = .{ .text = "Keyboard shortcuts", .timeout_ms = 20000 } },
        .{ .sleep = 300 },
        .{ .snapshot = "hotkeys" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };

    var out = try runPtyInteractive(
        alloc,
        cwd_abs,
        &env,
        &.{ "--no-config", "--no-session", "--provider-cmd", fake_provider_cmd },
        &steps,
    );
    defer out.deinit(alloc);

    // The renderer asks the terminal for mouse reports, so the advertised
    // wheel scroll can fire.
    try std.testing.expect(std.mem.indexOf(u8, out.output, "\x1b[?1000h") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.output, "\x1b[?1006h") != null);

    // The hotkeys screen itself is not read here: a pipe on stdin puts pz
    // in its line-buffered mode, where the command output is not kept on
    // the screen. The screen is covered by the mock terminal test
    // ("UX10: /hotkeys lists only bindings the input decoder recognises").
}

test "pty win: --tui-mode fullscreen uses the alternate screen and regular does not" {
    // The layout flag must reach the terminal, not just the parser: the
    // fullscreen layout owns the alternate screen buffer, the regular layout
    // draws into the normal screen buffer (OPT-29, S2-33).
    //
    // This is pz's own layout: the cell renderer without the alternate
    // screen. Pi's regular mode (the inline renderer) is the IR8 row below.
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    const cwd_abs = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd_abs);
    const home_abs = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_abs);

    var env = try baseEnv(alloc, home_abs);
    defer env.deinit();

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 20000 } },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };

    var full = try runPtyInteractive(
        alloc,
        cwd_abs,
        &env,
        &.{ "--no-config", "--no-session", "--provider-cmd", fake_provider_cmd, "--tui-mode", "fullscreen" },
        &steps,
    );
    defer full.deinit(alloc);
    try std.testing.expect(std.mem.indexOf(u8, full.output, "\x1b[?1049h") != null);

    var regular = try runPtyInteractive(
        alloc,
        cwd_abs,
        &env,
        &.{ "--no-config", "--no-session", "--provider-cmd", fake_provider_cmd, "--tui-mode", "regular" },
        &steps,
    );
    defer regular.deinit(alloc);
    try std.testing.expect(std.mem.indexOf(u8, regular.output, "\x1b[?1049h") == null);
}

test "IR8 pty_win: --tui-mode regular uses no alt screen and no mouse; fullscreen uses both" {
    // The plan's row (docs/ux/2026-11-03-inline-renderer-plan.md §7, IR-8):
    // what lets Windows Terminal's own wheel scrolling and drag-select/copy
    // work is that Pi's regular mode never takes the terminal away and never
    // asks for mouse reports. The full-screen layout does both.
    //
    // The run is a Pi-profile run, because that is where Pi's regular mode
    // is: the inline renderer (`src/app/runtime.zig`: `use_main` is a
    // profile run in the regular layout). `--tui` keeps the TUI although the
    // harness gives the child pipes, and a Pi profile draws its TUI on
    // stderr when stdout is not a terminal (`cli.tuiDrawsOnStderr`), so the
    // terminal setup bytes are read from the stderr.
    //
    // The pipe harness, not the ConPTY one: conhost implements the alternate
    // screen and consumes `ESC[?1049h`, so the byte never reaches the
    // stream the ConPTY harness reads (plan risk R-W1). Over a pipe the
    // child's own bytes are visible.
    //
    // The full-screen run is the positive control: it proves the stream
    // carries the sequences when the program uses them, so their absence in
    // the regular run means something.
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    try tmp.dir.createDirPath(iog.get(), "profile");
    const cwd_abs = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd_abs);
    const home_abs = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_abs);
    const profile_abs = try iog.realpathAlloc(alloc, tmp.dir, "profile");
    defer alloc.free(profile_abs);

    // The profile's catalog: one model, so the run has a model to name. No
    // turn runs, so no endpoint is ever called.
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/models.json", .data =
        \\{"providers":{"stub":{"baseUrl":"http://127.0.0.1:1/v1","api":"openai-completions","apiKey":"x",
        \\"models":[{"id":"stub-1","contextWindow":128000,"maxTokens":8192}]}}}
    });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/settings.json", .data = "{}" });

    var env = try baseEnv(alloc, home_abs);
    defer env.deinit();

    const steps = [_]InteractiveStep{
        .{ .sleep = 2500 },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };

    var full = try runPtyInteractive(
        alloc,
        cwd_abs,
        &env,
        &.{ "--pi-profile", profile_abs, "--tui", "--provider-cmd", fake_provider_cmd, "--model", "stub-1", "--no-session", "--tui-mode", "fullscreen" },
        &steps,
    );
    defer full.deinit(alloc);
    try std.testing.expect(std.mem.indexOf(u8, full.stderr, "\x1b[?1049h") != null);
    // The full-screen renderer asks for mouse reports, so the wheel scrolls
    // the transcript instead of the terminal's own scrollback.
    try std.testing.expect(std.mem.indexOf(u8, full.stderr, "\x1b[?1000h") != null);
    try std.testing.expect(std.mem.indexOf(u8, full.stderr, "\x1b[?1006h") != null);

    var regular = try runPtyInteractive(
        alloc,
        cwd_abs,
        &env,
        &.{ "--pi-profile", profile_abs, "--tui", "--provider-cmd", fake_provider_cmd, "--model", "stub-1", "--no-session", "--tui-mode", "regular" },
        &steps,
    );
    defer regular.deinit(alloc);
    // The regular layout draws into the normal screen buffer: the terminal
    // keeps its own scrollback, and the answer stays selectable.
    try std.testing.expect(std.mem.indexOf(u8, regular.stderr, "\x1b[?1049h") == null);
    // And it asks for no mouse report at all, so the terminal keeps the
    // wheel and the drag-select (the ConPTY row checks the same list).
    for ([_][]const u8{ "\x1b[?1000h", "\x1b[?1002h", "\x1b[?1003h", "\x1b[?1004h", "\x1b[?1006h" }) |absent| {
        if (std.mem.indexOf(u8, regular.stderr, absent) != null) {
            std.debug.print("IR8 pty_win: the regular run's stream carries {s}\n", .{absent});
            return error.TestUnexpectedResult;
        }
    }
}

test "pty win: the mouse wheel scrolls the transcript" {
    // A pipe on stdin puts pz in its line-buffered mode, not the
    // interactive TUI: the keys, the mouse and the overlays need a real
    // console. A ConPTY harness has to come for this row; the pipe
    // harness cannot reach the interactive path.
    return error.SkipZigTest;
}

test "pty win: alt+p reverses the model cycle" {
    // A pipe on stdin puts pz in its line-buffered mode, not the
    // interactive TUI: the keys, the mouse and the overlays need a real
    // console. A ConPTY harness has to come for this row; the pipe
    // harness cannot reach the interactive path.
    return error.SkipZigTest;
}

test "pty win: a slash command runs in the real binary" {
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    const cwd_abs = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd_abs);
    const home_abs = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_abs);

    var env = try baseEnv(alloc, home_abs);
    defer env.deinit();

    const conpty = @import("pty_conpty.zig");
    const steps = [_]conpty.InteractiveStep{
        .{ .wait_for = .{ .text = "ctrl+o", .timeout_ms = 20000 } },
        .{ .inject = "/name my-project\r" },
        .{ .wait_for = .{ .text = "Session name set: my-project", .timeout_ms = 20000 } },
        .{ .inject = "/name\r" },
        .{ .wait_for = .{ .text = "Session name: my-project", .timeout_ms = 20000 } },
        .{ .inject = "/quit\r" },
    };

    var out = try conpty.runPtyInteractive(
        alloc,
        cwd_abs,
        &env,
        &.{ "--native", "--no-config", "--no-mcp", "--provider-cmd", fake_provider_cmd },
        &steps,
    );
    defer out.deinit(alloc);

    // Each strict ConPTY wait observed the message while it was on screen.
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, out.term orelse return error.ChildDidNotExit);
}

test "pty win: alt+v pastes the clipboard image and /copy writes the windows clipboard" {
    // A pipe on stdin puts pz in its line-buffered mode, not the
    // interactive TUI: the keys, the mouse and the overlays need a real
    // console. A ConPTY harness has to come for this row; the pipe
    // harness cannot reach the interactive path.
    return error.SkipZigTest;
}

test "pty win: --resume opens the session picker" {
    // A pipe on stdin puts pz in its line-buffered mode, not the
    // interactive TUI: the keys, the mouse and the overlays need a real
    // console. A ConPTY harness has to come for this row; the pipe
    // harness cannot reach the interactive path.
    return error.SkipZigTest;
}

test "pty win: /tree shows the fork branch and picking a node changes the active session" {
    // A pipe on stdin puts pz in its line-buffered mode, not the
    // interactive TUI: the keys, the mouse and the overlays need a real
    // console. A ConPTY harness has to come for this row; the pipe
    // harness cannot reach the interactive path.
    return error.SkipZigTest;
}
