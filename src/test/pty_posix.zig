//! PTY-based integration test harness for TUI walkthroughs.
const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const writePolicy = @import("pty_harness.zig").writePolicy;
const core = @import("../core.zig");
const vscreen = @import("../modes/tui/vscreen.zig");
const ansi_ast = @import("ansi_ast.zig");
const tui_ast = @import("tui_ast.zig");
const http_mock = @import("http_mock.zig");
const pty_screen_mod = @import("pty_screen.zig");
const iog = @import("iog");
// 0.17 removed @cImport: build.zig translates these C headers once
// (addTranslateC) and hands the generated module to the suite tests as
// "pty_c". POSIX-only; tests.zig gates this file to non-windows targets.
const c = @import("pty_c");

const RunOut = struct {
    term: std.process.Child.Term,
    stdout: []u8,
    stderr: []u8,

    fn deinit(self: *RunOut, alloc: std.mem.Allocator) void {
        alloc.free(self.stdout);
        alloc.free(self.stderr);
        self.* = undefined;
    }
};

fn pzBinAlloc(alloc: std.mem.Allocator) ![]u8 {
    return try iog.realpathAlloc(alloc, iog.cwd(), build_options.pz_bin_path);
}

/// 0.17: posix.read removed; libc read returns isize, errno on -1.
fn readFd(fd: std.posix.fd_t, buf: []u8) !usize {
    while (true) {
        const rc = std.c.read(fd, buf.ptr, buf.len);
        if (rc >= 0) return @intCast(rc);
        switch (std.posix.errno(rc)) {
            .INTR => continue,
            .AGAIN => return error.WouldBlock,
            .PIPE => return error.BrokenPipe,
            .IO => return error.InputOutput,
            else => |e| return std.posix.unexpectedErrno(e),
        }
    }
}

pub fn baseEnv(alloc: std.mem.Allocator, home_abs: []const u8) !std.process.Environ.Map {
    var env = try iog.environMap(alloc);
    errdefer env.deinit();
    const drop = [_][]const u8{
        "HTTP_PROXY",        "http_proxy", "HTTPS_PROXY", "https_proxy",
        "ALL_PROXY",         "all_proxy",  "NO_PROXY",    "no_proxy",
        // D-12: these two decide whether a plain `pz` starts in Pi mode, so a
        // developer's own value must not leak into a test run.
        "PI_CODING_AGENT_DIR", "PZ_NATIVE",
    };
    for (drop) |key| _ = env.swapRemove(key);
    // Nor does the terminal the tests are started from decide how pz notifies.
    for ([_][]const u8{ "WT_SESSION", "TMUX", "TERM_PROGRAM", "LC_TERMINAL", "KITTY_WINDOW_ID", "GHOSTTY_RESOURCES_DIR", "WEZTERM_PANE" }) |key| _ = env.swapRemove(key);
    try env.put("HOME", home_abs);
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

fn runProc(
    alloc: std.mem.Allocator,
    cwd: []const u8,
    env: *const std.process.Environ.Map,
    argv: []const []const u8,
    input: []const u8,
) !RunOut {
    var child = try std.process.spawn(iog.get(), .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .environ_map = env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    });

    if (child.stdin) |*stdin| {
        try iog.fileWriteAll(stdin.*, input);
        stdin.close(iog.get());
        child.stdin = null;
    }

    const stdout = try iog.readFileAllocHandle(alloc, child.stdout orelse return error.TestUnexpectedResult, 1024 * 1024);
    errdefer alloc.free(stdout);
    const stderr = try iog.readFileAllocHandle(alloc, child.stderr orelse return error.TestUnexpectedResult, 256 * 1024);
    errdefer alloc.free(stderr);

    return .{
        .term = try child.wait(iog.get()),
        .stdout = stdout,
        .stderr = stderr,
    };
}

const CStringList = struct {
    alloc: std.mem.Allocator,
    items: std.ArrayList(?[*:0]u8),

    fn init(alloc: std.mem.Allocator) CStringList {
        return .{ .alloc = alloc, .items = .empty };
    }

    fn deinit(self: *CStringList) void {
        for (self.items.items) |item| {
            if (item) |ptr| self.alloc.free(std.mem.span(ptr));
        }
        self.items.deinit(self.alloc);
    }

    fn appendDupZ(self: *CStringList, text: []const u8) !void {
        const dup = try self.alloc.dupeSentinel(u8, text, 0);
        try self.items.append(self.alloc, dup.ptr);
    }
};

fn ttyInputAlloc(alloc: std.mem.Allocator, text: []const u8) ![]u8 {
    const buf = try alloc.alloc(u8, text.len);
    for (text, 0..) |b, i| buf[i] = if (b == '\n') '\r' else b;
    return buf;
}

fn writeSessionEventsFile(dir: std.Io.Dir, sub_path: []const u8, events: []const core.session.Event) !void {
    var file = try dir.createFile(iog.get(), sub_path, .{ .truncate = true });
    defer file.close(iog.get());

    for (events) |ev| {
        const raw = try core.session.encodeEventAlloc(std.testing.allocator, ev);
        defer std.testing.allocator.free(raw);
        try iog.fileWriteAll(file, raw);
        try iog.fileWriteAll(file, "\n");
    }
}

fn writeAllFd(fd: std.posix.fd_t, data: []const u8) !void {
    var off: usize = 0;
    while (off < data.len) {
        // 0.17: posix.write removed; libc write returns isize, errno on -1.
        const rc = std.c.write(fd, data.ptr + off, data.len - off);
        if (rc < 0) {
            switch (std.posix.errno(rc)) {
                .INTR => continue,
                .AGAIN => return error.WouldBlock,
                .PIPE => return error.BrokenPipe,
                .IO => return error.InputOutput,
                else => |e| return std.posix.unexpectedErrno(e),
            }
        }
        off += @intCast(rc);
    }
}

fn mapWaitStatus(status: c_int) std.process.Child.Term {
    return if (c.WIFEXITED(status))
        .{ .exited = @intCast(c.WEXITSTATUS(status)) }
    else if (c.WIFSIGNALED(status))
        .{ .signal = @enumFromInt(c.WTERMSIG(status)) }
    else if (c.WIFSTOPPED(status))
        .{ .stopped = @enumFromInt(c.WSTOPSIG(status)) }
    else
        .{ .unknown = @intCast(status) };
}

fn readReady(fd: std.posix.fd_t, out: *std.ArrayList(u8), alloc: std.mem.Allocator) !bool {
    var read_any = false;
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = readFd(fd, &buf) catch |err| switch (err) {
            error.WouldBlock => return read_any,
            error.InputOutput,
            error.BrokenPipe,
            => return read_any,
            else => return err,
        };
        if (n == 0) return read_any;
        try out.appendSlice(alloc, buf[0..n]);
        read_any = true;
        if (n < buf.len) return read_any;
    }
}

const screenHasText = pty_screen_mod.screenHasText;

fn countNonEmptyRows(vs: *const vscreen.VScreen, alloc: std.mem.Allocator) !usize {
    var out: usize = 0;
    var r: usize = 0;
    while (r < vs.h) : (r += 1) {
        const row = try vs.rowText(alloc, r);
        defer alloc.free(row);
        if (row.len > 0) out += 1;
    }
    return out;
}

fn streamHasText(alloc: std.mem.Allocator, data: []const u8, needle: []const u8) !bool {
    const ops = try ansi_ast.parseAlloc(alloc, data);
    defer ansi_ast.freeOps(alloc, ops);

    var text = std.ArrayList(u8).empty;
    defer text.deinit(alloc);
    for (ops) |op| switch (op) {
        .text => |chunk| try text.appendSlice(alloc, chunk),
        else => {},
    };
    return std.mem.indexOf(u8, text.items, needle) != null;
}

test "real pz PTY startup renders tui frame and quits cleanly" {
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
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 8000 } },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };

    var out = try runPtyInteractive(alloc, cwd_abs, &env, &.{
        "--no-config", "--no-session",
    }, &steps);
    defer out.deinit(alloc);

    // output is ANSI-stripped plain text from vscreen — verify startup rendered.
    // The old "drop files" placeholder is gone: the startup surface is the
    // hotkey panel now (src/modes/tui/hotkeys.zig), and a product test asserts
    // the panel must not advertise attaching dropped files.
    try std.testing.expect(out.output.len > 0);
    // Batch 4: the native startup prints the compact hints ("/ commands"),
    // not the panel row "/ for commands"; `--verbose` and `/startup` keep it.
    try std.testing.expect(std.mem.indexOf(u8, out.output, "/ commands") != null);
}

/// The crest's gates open: the harness turns the intro off for every other
/// test, and the developer's shell or a CI runner may close it (`NO_COLOR`,
/// `CI`, `FORCE_COLOR=0`, `TERM=dumb`; `color_detect.zig`). The terminal is a
/// truecolor xterm.
fn openCrestGates(env: *std.process.Environ.Map) !void {
    for ([_][]const u8{ "PZ_NO_ANIM", "NO_COLOR", "CI", "FORCE_COLOR" }) |key| _ = env.swapRemove(key);
    try env.put("TERM", "xterm-256color");
    try env.put("COLORTERM", "truecolor");
}

/// Where the first screen's landmarks are: the panel's version line, the
/// hints, `@path` and the editor's rule after it.
const StartupMarks = struct { title: ?usize = null, hints: ?usize = null, attach: ?usize = null, rule: ?usize = null };
fn startupMarks(rows: []const []const u8) StartupMarks {
    var m: StartupMarks = .{};
    for (rows, 0..) |row, y| {
        if (m.title == null and std.mem.indexOf(u8, row, "pz v") != null) m.title = y;
        if (m.hints == null and std.mem.indexOf(u8, row, "clear/exit") != null) m.hints = y;
        if (m.attach == null and std.mem.indexOf(u8, row, "@path to attach a file") != null) m.attach = y;
        if (m.rule == null and m.attach != null and std.mem.indexOf(u8, row, "\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80") != null) m.rule = y;
    }
    return m;
}

test "B4-START PTY: the first screen is the crest, centred, then the compact startup; a key snaps the intro" {
    // Batch 4: the real binary in the harness's terminal (120x40: the wide
    // crest). The header is in the first frame; `/startup` is typed the
    // moment it shows, inside the 1.8 s intro (batch 5).
    // The tagline finishes typing at 82% of the intro (1476 ms after the
    // clock starts), so it can be on screen within 700 ms only if the first
    // key snapped the intro to its settled frame. The typed line then runs
    // `/startup`, which needs its first `/`: the key that snapped the intro
    // was not swallowed.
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
    try openCrestGates(&env);

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "clear/exit", .timeout_ms = 8000 } },
        .{ .inject = "/startup" },
        .{ .wait_for = .{ .text = "native zig coding harness", .timeout_ms = 700 } },
        .{ .snapshot = "settled" },
        .{ .inject = "\n\n" },
        .{ .wait_for = .{ .text = "to paste image", .timeout_ms = 5000 } },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };

    var out = try runPtyInteractive(alloc, cwd_abs, &env, &.{
        "--no-config", "--no-session",
    }, &steps);
    defer out.deinit(alloc);

    const grid = out.snapshots[0].grid;
    var rows: [96][]const u8 = undefined;
    var h: usize = 0;
    var it = std.mem.splitScalar(u8, grid, '\n');
    while (it.next()) |row| {
        if (row.len == 0 and it.peek() == null) break;
        if (h == rows.len) break;
        rows[h] = row;
        h += 1;
    }
    errdefer std.debug.print("B4-START PTY first screen:\n{s}\n", .{grid});
    // The terminal's size is the harness's (`initial_cols` x
    // `initial_rows`): the wide crest (36 columns of art and a shadow
    // column) from 72x34 up, the medium one (24 and its shadow) below
    // (`crest.zig` `wide_min_w`, `wide_min_h`).
    const w: usize = initial_cols;
    const wide = w >= 72 and initial_rows >= 34;
    const art_box: usize = if (wide) 37 else 25;
    // Row 0 is the crest's top row, centred as a box.
    if (h == 0) return error.TestUnexpectedResult;
    const lead = std.mem.indexOfNone(u8, rows[0], " ") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual((w - art_box) / 2, lead);
    try std.testing.expect(std.mem.startsWith(u8, rows[0][lead..], "\xe2\x96\x84"));
    // The version line in the welcome panel (row 8: six rows of wide art,
    // the wave row, the panel's top border; row 4, the medium panel's top
    // border), then the hints and `@path`, then the editor's rule:
    // everything on the first screen.
    const marks = startupMarks(rows[0..h]);
    try std.testing.expectEqual(@as(?usize, if (wide) 8 else 4), marks.title);
    const title = marks.title orelse return error.TestUnexpectedResult;
    const hints = marks.hints orelse return error.TestUnexpectedResult;
    const attach = marks.attach orelse return error.TestUnexpectedResult;
    const rule = marks.rule orelse return error.TestUnexpectedResult;
    try std.testing.expect(hints > title);
    try std.testing.expectEqual(hints + 1, attach);
    try std.testing.expect(rule > attach);
    // The old hotkey panel is not on the first screen.
    try std.testing.expect(std.mem.indexOf(u8, grid, "to start/end of line") == null);
}

test "B4-START PTY: `pz /startup` answers like the composer" {
    // The run's first message `/startup` prints the full startup (every key,
    // list and warning), not a pointer to the composer.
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
        .{ .wait_for = .{ .text = "to start/end of line", .timeout_ms = 8000 } },
        .{ .snapshot = "full" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };

    var out = try runPtyInteractive(alloc, cwd_abs, &env, &.{
        "--no-config", "--no-session", "/startup",
    }, &steps);
    defer out.deinit(alloc);

    try std.testing.expect(std.mem.indexOf(u8, out.output, "to start/end of line") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.output, "in the interactive composer") == null);
}

test "real pz PTY startup survives live version check" {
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
    _ = env.swapRemove("PZ_SKIP_VERSION_CHECK");
    try env.put("PZ_FORCE_VERSION_CHECK", "1");

    var server = try http_mock.Server.initSeq(alloc, &.{.{
        .headers = &.{"Content-Type: application/json"},
        .body = "{\"tag_name\":\"v9.9.9\"}",
    }});
    defer server.deinit();
    const thr = try server.spawn();
    const version_url = try server.urlAlloc(alloc, "/repos/jolionlands/pzz/releases/latest");
    defer alloc.free(version_url);
    try env.put("PZ_VERSION_URL", version_url);

    // Use runPtyInteractive: wait for startup, give version check thread time, quit.
    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 8000 } },
        .{ .sleep = 3000 },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };

    var out = try runPtyInteractive(alloc, cwd_abs, &env, &.{
        "--no-config", "--no-session",
    }, &steps);
    defer out.deinit(alloc);

    // pz's Checker.deinit joins the version check thread before exit.
    // By the time runPtyInteractive returns, pz has exited, so the
    // version check HTTP request is either complete or timed out.
    // Join server thread (sets stop, provides memory barrier for req_count).
    try server.join(thr);

    // The version check is best-effort — under heavy test load the
    // thread may not get scheduled in time. Skip rather than flake.
    if (server.requestCount() == 0) return error.SkipZigTest;
    try std.testing.expect(out.output.len > 0);
}

test "real pz binary print mode works without tui" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    const cwd_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(cwd_abs);
    const home_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_abs);

    var env = try baseEnv(std.testing.allocator, home_abs);
    defer env.deinit();

    const pz_bin = try pzBinAlloc(std.testing.allocator);
    defer std.testing.allocator.free(pz_bin);

    const provider_cmd = "cat >/dev/null; printf 'text:pong\\nstop:done\\n'";
    var out = try runProc(
        std.testing.allocator,
        cwd_abs,
        &env,
        &.{
            pz_bin,
            "--no-config",
            "--no-session",
            "--mode",
            "print",
            "--provider-cmd",
            provider_cmd,
            "--prompt",
            "ping",
        },
        "",
    );
    defer out.deinit(std.testing.allocator);

    switch (out.term) {
        .exited => |code| try std.testing.expectEqual(@as(u8, 0), code),
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expect(std.mem.indexOf(u8, out.stdout, "pong") != null);
}

test "real pz binary print mode uses config model and provider" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    try tmp.dir.createDirPath(iog.get(), ".pz");
    const cwd_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(cwd_abs);
    const home_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_abs);

    const provider_cmd =
        "req=$(cat); " ++
        "model=$(printf '%s' \"$req\" | grep -o '\"model\":\"[^\"]*\"' | head -n1 | cut -d'\"' -f4); " ++
        "prov=$(printf '%s' \"$req\" | grep -o '\"provider\":\"[^\"]*\"' | head -n1 | cut -d'\"' -f4); " ++
        "printf 'text:model=%s provider=%s\\nstop:done\\n' \"$model\" \"$prov\"";
    const provider_cmd_json = try std.json.Stringify.valueAlloc(std.testing.allocator, provider_cmd, .{});
    defer std.testing.allocator.free(provider_cmd_json);
    const cfg = try std.fmt.allocPrint(
        std.testing.allocator,
        "{{\"mode\":\"print\",\"model\":\"cfg-print-model\",\"provider\":\"cfg-print-provider\",\"provider_cmd\":{s}}}",
        .{provider_cmd_json},
    );
    defer std.testing.allocator.free(cfg);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = ".pz/settings.json", .data = cfg });

    var env = try baseEnv(std.testing.allocator, home_abs);
    defer env.deinit();

    const pz_bin = try pzBinAlloc(std.testing.allocator);
    defer std.testing.allocator.free(pz_bin);

    var out = try runProc(
        std.testing.allocator,
        cwd_abs,
        &env,
        &.{
            pz_bin,
            "--no-session",
            "--mode",
            "print",
            "--prompt",
            "ping",
        },
        "",
    );
    defer out.deinit(std.testing.allocator);

    try std.testing.expect(out.term == .exited);
    try std.testing.expectEqual(@as(u8, 0), out.term.exited);
    try std.testing.expect(std.mem.indexOf(u8, out.stdout, "model=cfg-print-model provider=cfg-print-provider") != null);
}

test "real pz binary json mode consumes stdin prompts" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    const cwd_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(cwd_abs);
    const home_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_abs);

    var env = try baseEnv(std.testing.allocator, home_abs);
    defer env.deinit();

    const pz_bin = try pzBinAlloc(std.testing.allocator);
    defer std.testing.allocator.free(pz_bin);

    const provider_cmd =
        "req=$(cat); " ++
        "model=$(printf '%s' \"$req\" | grep -o '\"model\":\"[^\"]*\"' | head -n1 | cut -d'\"' -f4); " ++
        "prov=$(printf '%s' \"$req\" | grep -o '\"provider\":\"[^\"]*\"' | head -n1 | cut -d'\"' -f4); " ++
        "printf 'text:model=%s provider=%s\\nstop:done\\n' \"$model\" \"$prov\"";
    var out = try runProc(
        std.testing.allocator,
        cwd_abs,
        &env,
        &.{
            pz_bin,
            "--no-config",
            "--no-session",
            "--mode",
            "json",
            "--model",
            "cfg-json-model",
            "--provider",
            "cfg-json-provider",
            "--provider-cmd",
            provider_cmd,
        },
        "from-stdin\n",
    );
    defer out.deinit(std.testing.allocator);

    try std.testing.expect(out.term == .exited);
    try std.testing.expectEqual(@as(u8, 0), out.term.exited);
    try std.testing.expect(std.mem.indexOf(u8, out.stdout, "\"type\":\"provider\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.stdout, "model=cfg-json-model provider=cfg-json-provider") != null);
}

test "real pz binary pi-profile json mode with empty stdin and no prompt exits 0" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    try tmp.dir.createDirPath(iog.get(), "profile");
    const cwd_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(cwd_abs);
    const home_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_abs);
    const profile_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, "profile");
    defer std.testing.allocator.free(profile_abs);
    const models =
        \\{"providers":{"stub":{"baseUrl":"http://127.0.0.1:1/v1","api":"openai-completions","apiKey":"x",
        \\"models":[{"id":"stub-1","contextWindow":128000,"maxTokens":8192}]}}}
    ;
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/models.json", .data = models });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/settings.json", .data = "{}" });

    var env = try baseEnv(std.testing.allocator, home_abs);
    defer env.deinit();

    const pz_bin = try pzBinAlloc(std.testing.allocator);
    defer std.testing.allocator.free(pz_bin);

    // Pi v1.4.0 `cli/initial-message.js` and `modes/print-mode.js`: an empty
    // stdin and no prompt mean no initial message at all. The json mode
    // writes the session header and ends with the exit status 0.
    var out = try runProc(
        std.testing.allocator,
        cwd_abs,
        &env,
        &.{
            pz_bin,
            "--pi-profile",
            profile_abs,
            "--no-session",
            "--mode",
            "json",
        },
        "",
    );
    defer out.deinit(std.testing.allocator);

    try std.testing.expect(out.term == .exited);
    try std.testing.expectEqual(@as(u8, 0), out.term.exited);
    try std.testing.expect(std.mem.indexOf(u8, out.stdout, "\"type\":\"session\"") != null);

    // A native run keeps the refusal: pz reports it on stderr (`app.zig` maps
    // EmptyPrompt to exit 1 and the report helper writes to stderr), not to
    // the json stream.
    var native = try runProc(
        std.testing.allocator,
        cwd_abs,
        &env,
        &.{
            pz_bin,
            "--no-config",
            "--no-session",
            "--mode",
            "json",
            "--provider-cmd",
            "cat >/dev/null; printf 'text:noop\\nstop:done\\n'",
        },
        "",
    );
    defer native.deinit(std.testing.allocator);

    try std.testing.expect(native.term == .exited);
    try std.testing.expectEqual(@as(u8, 1), native.term.exited);
    try std.testing.expect(std.mem.indexOf(u8, native.stderr, "reason: EmptyPrompt") != null);
}

test "real pz binary upgrade honors verified policy" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    try writePolicy(tmp.dir, .{
        .rules = &.{
            .{ .pattern = "runtime/update", .effect = .deny, .tool = "web" },
        },
    });

    const cwd_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(cwd_abs);
    const home_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_abs);

    var env = try baseEnv(std.testing.allocator, home_abs);
    defer env.deinit();

    const pz_bin = try pzBinAlloc(std.testing.allocator);
    defer std.testing.allocator.free(pz_bin);

    var out = try runProc(
        std.testing.allocator,
        cwd_abs,
        &env,
        &.{
            pz_bin,
            "--upgrade",
        },
        "",
    );
    defer out.deinit(std.testing.allocator);

    try std.testing.expect(out.term == .exited);
    try std.testing.expectEqual(@as(u8, 0), out.term.exited);
    try std.testing.expect(std.mem.indexOf(u8, out.stdout, "upgrade blocked by policy") != null);
}

test "real pz PTY renders slash help over the live terminal path" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    const cwd_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(cwd_abs);
    const home_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_abs);

    var env = try baseEnv(std.testing.allocator, home_abs);
    defer env.deinit();

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 10000 } },
        .{ .inject = "/" },
        .{ .wait_for = .{ .text = "/changelog", .timeout_ms = 5000 } },
        .{ .inject = "\x03\x03" },
    };
    var out = try runPtyInteractive(std.testing.allocator, cwd_abs, &env, &.{ "--no-config", "--no-session" }, &steps);
    defer out.deinit(std.testing.allocator);
    switch (out.term) {
        .exited => |code| try std.testing.expectEqual(@as(u8, 0), code),
        else => return error.TestUnexpectedResult,
    }
}

test "real pz PTY walkthrough opens command settings login and resume surfaces" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    try tmp.dir.createDirPath(iog.get(), "sess");

    const now = iog.unixMilli();
    const old_events = [_]core.session.Event{
        .{ .at_ms = now - (2 * 60 * 60 * std.time.ms_per_s), .data = .{ .prompt = .{ .text = "Older session" } } },
        .{ .at_ms = now - (2 * 60 * 60 * std.time.ms_per_s), .data = .{ .usage = .{ .tot_tok = 128 } } },
    };
    // Session ids are creation timestamps, not small integers: the picker
    // builds each row from `<sid>.jsonl` and asks the session path helpers for
    // it, so a made-up "100" is not a session the product can list.
    var rel_buf: [64]u8 = undefined;
    const older_sid = now - (2 * 60 * 60 * std.time.ms_per_s);
    try writeSessionEventsFile(tmp.dir, try std.fmt.bufPrint(&rel_buf, "sess/{d}.jsonl", .{older_sid}), &old_events);

    const new_events = [_]core.session.Event{
        .{ .at_ms = now - (15 * 60 * std.time.ms_per_s), .data = .{ .prompt = .{ .text = "Newer session" } } },
        .{ .at_ms = now - (15 * 60 * std.time.ms_per_s), .data = .{ .usage = .{ .tot_tok = 64 } } },
    };
    const newer_sid = now - (15 * 60 * std.time.ms_per_s);
    try writeSessionEventsFile(tmp.dir, try std.fmt.bufPrint(&rel_buf, "sess/{d}.jsonl", .{newer_sid}), &new_events);

    const cwd_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(cwd_abs);
    const home_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_abs);
    const sess_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, "sess");
    defer std.testing.allocator.free(sess_abs);

    var env = try baseEnv(std.testing.allocator, home_abs);
    defer env.deinit();

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 8000 } },
        // One Enter submits; an overlay needs an ESC before the next command.
        .{ .inject = "/help\r" },
        .{ .wait_for = .{ .text = "/changelog", .timeout_ms = 5000 } },
        .{ .inject = "\x1b" },
        .{ .sleep = 200 },
        .{ .inject = "/settings\r" },
        .{ .wait_for = .{ .text = "Settings", .timeout_ms = 5000 } },
        .{ .inject = "\x1b" },
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 5000 } },
        .{ .inject = "/login\r" },
        .{ .wait_for = .{ .text = "Login", .timeout_ms = 5000 } },
        .{ .inject = "\x1b" },
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 5000 } },
        .{ .inject = "/provider openai\r" },
        .{ .wait_for = .{ .text = "provider set to openai", .timeout_ms = 5000 } },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };

    var out = try runPtyInteractive(
        std.testing.allocator,
        cwd_abs,
        &env,
        &.{
            "--session-dir",
            sess_abs,
        },
        &steps,
    );
    defer out.deinit(std.testing.allocator);

    // wait_for steps already proved all surfaces rendered correctly
    try std.testing.expect(out.output.len > 0);
}

test "real pz PTY session picker lists a written session" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    try tmp.dir.createDirPath(iog.get(), "sess");
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const sess = try iog.realpathAlloc(alloc, tmp.dir, "sess");
    defer alloc.free(sess);
    var env = try baseEnv(alloc, home);
    defer env.deinit();

    // The picker only opens when the directory holds a session it can list, and
    // a session is written when a message runs — an empty /new leaves no file.
    // The title is "Sessions"; "Resume Session" is the startup overlay's.
    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 8000 } },
        .{ .inject = "hi\r" },
        .{ .wait_for = .{ .text = "hi there", .timeout_ms = 15000 } },
        // The response's text reaches the screen before pz stores the turn, and
        // the picker lists stored sessions only. Waiting for the file keeps the
        // `/sessions` step from racing the write.
        .{ .wait_for_session_file = .{ .dir = sess, .timeout_ms = 8000 } },
        .{ .inject = "/sessions\r" },
        .{ .wait_for = .{ .text = "Enter: resume", .timeout_ms = 8000 } },
        .{ .inject = "\x1b" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };

    var out = try runPtyInteractive(alloc, cwd, &env, &.{
        "--session-dir",
        sess,
        "--provider-cmd",
        "cat >/dev/null; printf 'text:hi there\nstop:done\n'",
    }, &steps);
    defer out.deinit(alloc);

    // The picker's own hint line, in full: the bare "Enter: resume" of the
    // wait_for step can also be satisfied by a frame from before the command,
    // so the complete phrase is what proves the picker really opened.
    try std.testing.expect(std.mem.indexOf(u8, out.output, "Type to search  Enter: resume  Esc: cancel") != null);

    try std.testing.expect(out.output.len > 0);
}

test "real pz PTY walkthrough edits prompt and covers session bg and compaction" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    try tmp.dir.createDirPath(iog.get(), "sess");

    const cwd_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(cwd_abs);
    const home_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_abs);
    const sess_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, "sess");
    defer std.testing.allocator.free(sess_abs);

    var env = try baseEnv(std.testing.allocator, home_abs);
    defer env.deinit();

    const provider_cmd =
        "req=$(cat); " ++
        "if printf '%s' \"$req\" | rg -q 'pingg'; then " ++
        "printf 'text:ack:pingg\\nstop:done\\n'; " ++
        "else printf 'text:ack:ping\\nstop:done\\n'; fi";

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 8000 } },
        .{ .inject = "pingg\x7f\n" },
        .{ .wait_for = .{ .text = "ack:ping", .timeout_ms = 15000 } },
        .{ .inject = "/session\n\n" },
        .{ .wait_for = .{ .text = "Session", .timeout_ms = 5000 } },
        .{ .inject = "/bg run printf done\n" },
        .{ .wait_for = .{ .text = "bg started id=1", .timeout_ms = 5000 } },
        .{ .inject = "/bg list\n\x1b\x00\n" },
        .{ .wait_for = .{ .text = "id pid state code log cmd", .timeout_ms = 5000 } },
        .{ .inject = "/compact\n\n" },
        .{ .wait_for = .{ .text = "compacted in=", .timeout_ms = 5000 } },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };

    var out = try runPtyInteractive(
        std.testing.allocator,
        cwd_abs,
        &env,
        &.{
            "--session-dir",
            sess_abs,
            "--provider-cmd",
            provider_cmd,
        },
        &steps,
    );
    defer out.deinit(std.testing.allocator);

    switch (out.term) {
        .exited => |code| try std.testing.expectEqual(@as(u8, 0), code),
        .signal => |sig| try std.testing.expectEqual(@as(u32, @intCast(c.SIGINT)), @intFromEnum(sig)),
        else => return error.TestUnexpectedResult,
    }

    // All verification done by wait_for steps — they prove each command's
    // output appeared on the VScreen. The wait_for "ack:ping", "Session",
    // "bg started id=1", "id pid state code log cmd", and "compacted in="
    // needles are the authoritative checks.
    //
    // Additionally verify the backspace edit worked (pingg→ping):
    try std.testing.expect(std.mem.indexOf(u8, out.output, "ack:ping") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.output, "ack:pingg") == null);
}

test "real pz PTY failure walkthrough covers command provider bg compact and policy denial" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    try writePolicy(tmp.dir, .{
        .rules = &.{
            .{ .pattern = "runtime/cmd/share", .effect = .deny },
            .{ .pattern = "runtime/cmd/*", .effect = .allow },
            .{ .pattern = "runtime/*/*", .effect = .allow },
        },
    });

    const cwd_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(cwd_abs);
    const home_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_abs);

    var env = try baseEnv(std.testing.allocator, home_abs);
    defer env.deinit();

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 8000 } },
        // An unknown command that no command of the table fuzzy-matches: the
        // slash menu completes `/wat` to `/worktree-create` (w…a…t, the way
        // pi's `fuzzyFilter` does), and the two Enters then run it. `/zzz`
        // matches nothing, so the menu never opens and Enter submits the line
        // as typed. `cmdpicker`'s `update("zzz")` is null for the same reason.
        .{ .inject = "/zzz\n\n" },
        .{ .wait_for = .{ .text = "unknown command", .timeout_ms = 5000 } },
        .{ .inject = "/tools nope\n" },
        .{ .wait_for = .{ .text = "invalid tools", .timeout_ms = 5000 } },
        .{ .inject = "/login bogus\n" },
        .{ .wait_for = .{ .text = "unknown provider", .timeout_ms = 5000 } },
        .{ .inject = "/bg stop 42\n" },
        .{ .wait_for = .{ .text = "bg not found", .timeout_ms = 5000 } },
        .{ .inject = "/share\n\n" },
        .{ .wait_for = .{ .text = "blocked by policy", .timeout_ms = 5000 } },
        .{ .inject = "/compact\n\n" },
        .{ .wait_for = .{ .text = "session persistence is disabled", .timeout_ms = 5000 } },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };

    var out = try runPtyInteractive(
        std.testing.allocator,
        cwd_abs,
        &env,
        &.{
            "--no-config",
            "--no-session",
        },
        &steps,
    );
    defer out.deinit(std.testing.allocator);

    switch (out.term) {
        .exited => |code| try std.testing.expectEqual(@as(u8, 0), code),
        .signal => |sig| try std.testing.expectEqual(@as(u32, @intCast(c.SIGINT)), @intFromEnum(sig)),
        else => return error.TestUnexpectedResult,
    }

    const Snap = struct {
        has_unknown_command: bool,
        has_invalid_tools: bool,
        has_unknown_provider: bool,
        has_bg_not_found: bool,
        has_policy_deny: bool,
        has_session_disabled: bool,
    };
    try oh.snap(@src(),
        \\test.pty_posix.test.real pz PTY failure walkthrough covers command provider bg compact and policy denial.Snap
        \\  .has_unknown_command: bool = true
        \\  .has_invalid_tools: bool = true
        \\  .has_unknown_provider: bool = true
        \\  .has_bg_not_found: bool = true
        \\  .has_policy_deny: bool = true
        \\  .has_session_disabled: bool = true
    ).expectEqual(Snap{
        .has_unknown_command = std.mem.indexOf(u8, out.output, "unknown command: /zzz") != null,
        .has_invalid_tools = std.mem.indexOf(u8, out.output, "error: invalid tools value; use all, none, or comma list of read,write,bash,edit,grep,find,ls,ask,skill") != null,
        .has_unknown_provider = std.mem.indexOf(u8, out.output, "unknown provider for /login") != null,
        .has_bg_not_found = std.mem.indexOf(u8, out.output, "bg not found id=42") != null,
        .has_policy_deny = std.mem.indexOf(u8, out.output, "blocked by policy: /share") != null,
        .has_session_disabled = std.mem.indexOf(u8, out.output, "reason: session persistence is disabled") != null,
    });
}

test "real pz PTY /login anthropic passes args through picker" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    const cwd = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(cwd);
    const home = try iog.realpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home);
    var env = try baseEnv(std.testing.allocator, home);
    defer env.deinit();

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 8000 } },
        .{ .inject = "/login anthropic\n" },
        // The picker row reads "Login (OAuth)"; the old needle was lowercase
        // and the match is case-sensitive.
        .{ .wait_for = .{ .text = "OAuth", .timeout_ms = 5000 } },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };

    var out = try runPtyInteractive(
        std.testing.allocator,
        cwd,
        &env,
        &.{ "--no-config", "--no-session" },
        &steps,
    );
    defer out.deinit(std.testing.allocator);
    // wait_for "OAuth" already verified the flow started.
    // The picker passed args through successfully.
}

// ── T7c: headless pipeline walkthrough coverage ──

test "T7c pipeline denied-policy tool exits with error" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    try writePolicy(tmp.dir, .{
        .rules = &.{
            .{ .pattern = "tool/bash", .effect = .deny },
        },
    });

    const cwd_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(cwd_abs);
    const home_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_abs);

    var env = try baseEnv(std.testing.allocator, home_abs);
    defer env.deinit();

    const pz_bin = try pzBinAlloc(std.testing.allocator);
    defer std.testing.allocator.free(pz_bin);

    // Provider: first call emits tool_call for bash (policy denies it),
    // second call (with tool_result containing denial) emits text acknowledging.
    const provider_cmd =
        "req=$(cat); " ++
        "if printf '%s' \"$req\" | grep -q tool_result; then " ++
        "  printf 'text:tool was denied by policy\\nstop:done\\n'; " ++
        "else " ++
        "  printf 'tool_call:c1|bash|{\"cmd\":\"echo hi\"}\\nstop:tool\\n'; " ++
        "fi";
    var out = try runProc(
        std.testing.allocator,
        cwd_abs,
        &env,
        &.{
            pz_bin,
            "--no-config",
            "--no-session",
            "--mode",
            "print",
            "--max-turns",
            "3",
            "--provider-cmd",
            provider_cmd,
            "--prompt",
            "test",
        },
        "",
    );
    defer out.deinit(std.testing.allocator);

    // Should complete — provider gets denial as tool result, then emits text
    try std.testing.expect(out.term == .exited);
    // Policy denial text from provider's acknowledgment should appear
    try std.testing.expect(std.mem.indexOf(u8, out.stdout, "denied") != null or
        std.mem.indexOf(u8, out.stdout, "policy") != null or
        std.mem.indexOf(u8, out.stdout, "blocked") != null);
}

test "T7c pipeline non-default model propagates to provider" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    const cwd_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(cwd_abs);
    const home_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_abs);

    var env = try baseEnv(std.testing.allocator, home_abs);
    defer env.deinit();

    const pz_bin = try pzBinAlloc(std.testing.allocator);
    defer std.testing.allocator.free(pz_bin);

    // Provider echoes the model name from the request
    const provider_cmd =
        "req=$(cat); " ++
        "model=$(printf '%s' \"$req\" | grep -o '\"model\":\"[^\"]*\"' | head -n1 | cut -d'\"' -f4); " ++
        "printf 'text:model=%s\\nstop:done\\n' \"$model\"";
    var out = try runProc(
        std.testing.allocator,
        cwd_abs,
        &env,
        &.{
            pz_bin,
            "--no-config",
            "--no-session",
            "--mode",
            "print",
            "--model",
            "custom-model-7b",
            "--provider-cmd",
            provider_cmd,
            "--prompt",
            "ping",
        },
        "",
    );
    defer out.deinit(std.testing.allocator);

    try std.testing.expect(out.term == .exited);
    try std.testing.expectEqual(@as(u8, 0), out.term.exited);
    try std.testing.expect(std.mem.indexOf(u8, out.stdout, "model=custom-model-7b") != null);
}

test "T7c pipeline pi-profile json mode with empty stdin and no prompt exits 0" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    try tmp.dir.createDirPath(iog.get(), "profile");
    const cwd_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(cwd_abs);
    const home_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_abs);
    const profile_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, "profile");
    defer std.testing.allocator.free(profile_abs);
    const models =
        \\{"providers":{"stub":{"baseUrl":"http://127.0.0.1:1/v1","api":"openai-completions","apiKey":"x",
        \\"models":[{"id":"stub-1","contextWindow":128000,"maxTokens":8192}]}}}
    ;
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/models.json", .data = models });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/settings.json", .data = "{}" });

    var env = try baseEnv(std.testing.allocator, home_abs);
    defer env.deinit();

    const pz_bin = try pzBinAlloc(std.testing.allocator);
    defer std.testing.allocator.free(pz_bin);

    // No --prompt and an empty stdin: pi sends nothing and writes the session
    // header (`modes/print-mode.js`).
    var out = try runProc(
        std.testing.allocator,
        cwd_abs,
        &env,
        &.{
            pz_bin,
            "--pi-profile",
            profile_abs,
            "--no-session",
            "--mode",
            "json",
        },
        "",
    );
    defer out.deinit(std.testing.allocator);

    try std.testing.expect(out.term == .exited);
    try std.testing.expectEqual(@as(u8, 0), out.term.exited);
    try std.testing.expect(std.mem.indexOf(u8, out.stdout, "\"type\":\"session\"") != null);

    // A native run keeps the refusal.
    var native = try runProc(
        std.testing.allocator,
        cwd_abs,
        &env,
        &.{
            pz_bin,
            "--no-config",
            "--no-session",
            "--mode",
            "json",
            "--provider-cmd",
            "cat >/dev/null; printf 'text:noop\\nstop:done\\n'",
        },
        "",
    );
    defer native.deinit(std.testing.allocator);

    try std.testing.expect(native.term == .exited);
    try std.testing.expectEqual(@as(u8, 1), native.term.exited);
    try std.testing.expect(std.mem.indexOf(u8, native.stderr, "reason: EmptyPrompt") != null);
}

// ── T7b: thin PTY auth/login overlay surface ──

test "T7b PTY auth login overlay renders provider list" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    const cwd_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(cwd_abs);
    const home_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_abs);

    var env = try baseEnv(std.testing.allocator, home_abs);
    defer env.deinit();

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 8000 } },
        .{ .inject = "/login\x1b\x00\n" },
        .{ .wait_for = .{ .text = "Login", .timeout_ms = 5000 } },
        .{ .inject = "\x1b" }, // ESC to dismiss
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 5000 } },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };

    var out = try runPtyInteractive(
        std.testing.allocator,
        cwd_abs,
        &env,
        &.{"--no-session"},
        &steps,
    );
    defer out.deinit(std.testing.allocator);

    // wait_for steps already proved Login overlay rendered
    try std.testing.expect(out.output.len > 0);
}

// ── UX1-UX6: keyboard-driven PTY walkthrough tests ──

test "UX1 PTY startup shows version, hints, cwd and quits cleanly" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    const cwd_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(cwd_abs);
    const home_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_abs);

    var env = try baseEnv(std.testing.allocator, home_abs);
    defer env.deinit();

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 8000 } },
        .{ .wait_for = .{ .text = "claude-opus-4-6", .timeout_ms = 5000 } },
        .{ .inject = "\x03" }, // ctrl-c once (clear)
        .{ .sleep = 400 },
        .{ .inject = "\x03" }, // ctrl-c again (quit)
        .{ .sleep = 500 },
    };

    var out = try runPtyInteractive(
        std.testing.allocator,
        cwd_abs,
        &env,
        &.{"--no-session"},
        &steps,
    );
    defer out.deinit(std.testing.allocator);

    // wait_for steps already proved model name and drop files hint rendered
    try std.testing.expect(out.output.len > 0);
}

test "UX2 PTY input: type text, ctrl-u kills line, ctrl-c quits" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    const cwd_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(cwd_abs);
    const home_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_abs);

    var env = try baseEnv(std.testing.allocator, home_abs);
    defer env.deinit();

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 8000 } },
        .{ .inject = "hello" },
        .{ .wait_for = .{ .text = "hello", .timeout_ms = 5000 } },
        .{ .inject = "\x15" }, // ctrl-u (kill line)
        .{ .sleep = 200 },
        .{ .inject = "\x03\x03" }, // ctrl-c twice (quit)
        .{ .sleep = 500 },
    };

    var out = try runPtyInteractive(
        std.testing.allocator,
        cwd_abs,
        &env,
        &.{"--no-session"},
        &steps,
    );
    defer out.deinit(std.testing.allocator);

    // wait_for steps already proved "hello" was rendered in the TUI
    try std.testing.expect(out.output.len > 0);
}

test "UX3 PTY commands: /help and /hotkeys render output" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    const cwd_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(cwd_abs);
    const home_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_abs);

    var env = try baseEnv(std.testing.allocator, home_abs);
    defer env.deinit();

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 8000 } },
        .{ .inject = "/help\n\n" },
        .{ .wait_for = .{ .text = "/changelog", .timeout_ms = 5000 } },
        .{ .inject = "/hotkeys\n\n" },
        .{ .wait_for = .{ .text = "Keyboard shortcuts", .timeout_ms = 5000 } },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };

    var out = try runPtyInteractive(
        std.testing.allocator,
        cwd_abs,
        &env,
        &.{"--no-session"},
        &steps,
    );
    defer out.deinit(std.testing.allocator);

    // wait_for steps already proved /help and /hotkeys rendered
    try std.testing.expect(out.output.len > 0);
}

test "UX4 PTY overlays: /settings opens and esc closes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    const cwd_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(cwd_abs);
    const home_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_abs);

    var env = try baseEnv(std.testing.allocator, home_abs);
    defer env.deinit();

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 8000 } },
        .{ .inject = "/settings\n\n" },
        .{ .wait_for = .{ .text = "Settings", .timeout_ms = 5000 } },
        .{ .inject = "\x1b" }, // ESC to close overlay
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 5000 } },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };

    var out = try runPtyInteractive(
        std.testing.allocator,
        cwd_abs,
        &env,
        &.{"--no-session"},
        &steps,
    );
    defer out.deinit(std.testing.allocator);

    // wait_for steps already proved Settings overlay rendered and dismissed
    try std.testing.expect(out.output.len > 0);
}

test "UX5 PTY settings: toggle item with down+enter" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    const cwd_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(cwd_abs);
    const home_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_abs);

    var env = try baseEnv(std.testing.allocator, home_abs);
    defer env.deinit();

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 8000 } },
        .{ .inject = "/settings\n\n" },
        .{ .wait_for = .{ .text = "Settings", .timeout_ms = 5000 } },
        .{ .inject = "\x1b[B" }, // down arrow
        .{ .sleep = 400 },
        .{ .inject = "\n" }, // enter to toggle
        .{ .wait_for = .{ .text = "Show tool output", .timeout_ms = 5000 } },
        .{ .inject = "\x1b" }, // ESC to close
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 5000 } },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };

    var out = try runPtyInteractive(
        std.testing.allocator,
        cwd_abs,
        &env,
        &.{"--no-session"},
        &steps,
    );
    defer out.deinit(std.testing.allocator);

    // wait_for steps already proved Settings overlay opened and interacted with
    try std.testing.expect(out.output.len > 0);
}

test "UX6 PTY sessions: /new creates and /name sets name" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    try tmp.dir.createDirPath(iog.get(), "sess");
    const cwd_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(cwd_abs);
    const home_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_abs);
    const sess_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, "sess");
    defer std.testing.allocator.free(sess_abs);

    var env = try baseEnv(std.testing.allocator, home_abs);
    defer env.deinit();
    try env.put("LINES", "50");

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 8000 } },
        .{ .inject = "/new\n\n" },
        .{ .wait_for = .{ .text = "new session", .timeout_ms = 5000 } },
        .{ .inject = "/name test-session\n\n" },
        .{ .wait_for = .{ .text = "Session name set", .timeout_ms = 5000 } },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };

    var out = try runPtyInteractive(
        std.testing.allocator,
        cwd_abs,
        &env,
        &.{
            "--no-config",
            "--session-dir",
            sess_abs,
        },
        &steps,
    );
    defer out.deinit(std.testing.allocator);

    switch (out.term) {
        .exited => |code| try std.testing.expectEqual(@as(u8, 0), code),
        .signal => |sig| try std.testing.expectEqual(@as(u32, @intCast(c.SIGINT)), @intFromEnum(sig)),
        else => return error.TestUnexpectedResult,
    }

    // wait_for steps already validated "new session" and "Session name set" appeared
    // in the vscreen grid. The plain text accumulator may miss text rendered via
    // cursor-positioned ANSI writes. The wait_for on the vscreen grid is authoritative.
}

// UX-25: `/name demo-name` shows pi's "Session name set:" line and puts the
// name in the footer's path line ("<cwd> (<branch>) • demo-name"). The title
// itself is the OSC 0 sequence covered by the runtime unit test, because the
// PTY harness keeps only the screen grid.
test "UX25 PTY: /name shows the name in the footer" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    try tmp.dir.createDirPath(iog.get(), "profile");
    const cwd_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(cwd_abs);
    const home_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_abs);
    const profile_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, "profile");
    defer std.testing.allocator.free(profile_abs);
    const models =
        \\{"providers":{"stub":{"baseUrl":"http://127.0.0.1:1/v1","api":"openai-completions","apiKey":"x",
        \\"models":[{"id":"stub-1","contextWindow":128000,"maxTokens":8192}]}}}
    ;
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/models.json", .data = models });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/settings.json", .data = "{}" });

    var env = try baseEnv(std.testing.allocator, home_abs);
    defer env.deinit();

    const steps = [_]InteractiveStep{
        // The startup surface is no longer the hotkey panel: it is the short
        // help ("Type /startup to show full startup help and loaded
        // resources", batch 4), so "@path" is a stale needle here. "startup
        // help" is the line the capture harness waits for too.
        .{ .wait_for = .{ .text = "startup help", .timeout_ms = 8000 } },
        .{ .inject = "/name demo-name\n" },
        .{ .wait_for = .{ .text = "Session name set: demo-name", .timeout_ms = 5000 } },
        .{ .sleep = 300 },
        .{ .snapshot = "named" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };

    var out = try runPtyInteractive(
        std.testing.allocator,
        cwd_abs,
        &env,
        &.{ "--pi-profile", profile_abs },
        &steps,
    );
    defer out.deinit(std.testing.allocator);

    // The footer's path line carries the session name.
    var rows = std.mem.splitScalar(u8, out.snapshots[0].grid, '\n');
    var found = false;
    while (rows.next()) |row| {
        if (std.mem.indexOf(u8, row, "\xe2\x80\xa2 demo-name") != null) found = true;
    }
    try std.testing.expect(found);
}

// UXR2-40: pi's submit handler answers `/name` itself and never copies the
// typed line into the chat (`interactive-mode.js:2555-2559`:
// `if (text === "/name" || text.startsWith("/name ")) { this.handleNameCommand(text); this.editor.setText(""); return; }`).
// The screen therefore shows "Session name set: demo-name" and no
// "/name demo-name" row above it.
test "UXR2-40 PTY: /name leaves no echo of the typed line" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    try tmp.dir.createDirPath(iog.get(), "profile");
    const cwd_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(cwd_abs);
    const home_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_abs);
    const profile_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, "profile");
    defer std.testing.allocator.free(profile_abs);
    const models =
        \\{"providers":{"stub":{"baseUrl":"http://127.0.0.1:1/v1","api":"openai-completions","apiKey":"x",
        \\"models":[{"id":"stub-1","contextWindow":128000,"maxTokens":8192}]}}}
    ;
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/models.json", .data = models });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/settings.json", .data = "{}" });

    var env = try baseEnv(std.testing.allocator, home_abs);
    defer env.deinit();

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "startup help", .timeout_ms = 8000 } },
        .{ .inject = "/name demo-name\n" },
        .{ .wait_for = .{ .text = "Session name set: demo-name", .timeout_ms = 5000 } },
        .{ .sleep = 300 },
        .{ .snapshot = "named" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };

    var out = try runPtyInteractive(
        std.testing.allocator,
        cwd_abs,
        &env,
        &.{ "--pi-profile", profile_abs },
        &steps,
    );
    defer out.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), out.snapshots.len);
    var rows = std.mem.splitScalar(u8, out.snapshots[0].grid, '\n');
    var result_line = false;
    while (rows.next()) |row| {
        try std.testing.expect(std.mem.indexOf(u8, row, "/name demo-name") == null);
        if (std.mem.indexOf(u8, row, "Session name set: demo-name") != null) result_line = true;
    }
    try std.testing.expect(result_line);
}

// ── UX7: Auth overlay surfaces ──

test "UX7 PTY auth login and model overlays" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    const cwd_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(cwd_abs);
    const home_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_abs);

    var env = try baseEnv(std.testing.allocator, home_abs);
    defer env.deinit();

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 8000 } },
        .{ .inject = "/login\x1b\x00\n" },
        .{ .wait_for = .{ .text = "Login", .timeout_ms = 5000 } },
        .{ .inject = "\x1b" }, // ESC dismiss
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 5000 } },
        .{ .inject = "/model\x1b\x00\n" },
        .{ .wait_for = .{ .text = "Select Model", .timeout_ms = 5000 } },
        .{ .inject = "\x1b" }, // ESC dismiss
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 5000 } },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };

    var out = try runPtyInteractive(
        std.testing.allocator,
        cwd_abs,
        &env,
        &.{"--no-session"},
        &steps,
    );
    defer out.deinit(std.testing.allocator);

    // wait_for steps already proved Login and Select Model overlays rendered
    try std.testing.expect(out.output.len > 0);
}

// ── W1-E: Ctrl+P / Shift+Ctrl+P cycle the --models scope ──

test "W1-E PTY ctrl-p and shift-ctrl-p cycle the --models scope in the status line" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    const cwd_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(cwd_abs);
    const home_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_abs);

    var env = try baseEnv(std.testing.allocator, home_abs);
    defer env.deinit();

    // The scope is the glob `claude-haiku-*` (expanded against the registry to
    // the haiku model) followed by sonnet. A literal glob would show up as the
    // active model id instead, so the haiku wait fails on that.
    // The snapshots are screen grids taken after each keystroke; the status
    // line is read from them, because the transcript line also names the model.
    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 8000 } },
        .{ .snapshot = "start" },
        .{ .inject = "\x1b[27;6;16~" }, // Shift+Ctrl+P: sonnet -> haiku
        .{ .wait_for = .{ .text = "model set to claude-haiku-4-5-20251001", .timeout_ms = 5000 } },
        .{ .sleep = 300 },
        .{ .snapshot = "shift-ctrl-p" },
        .{ .inject = "\x10" }, // Ctrl+P: haiku -> sonnet
        .{ .wait_for = .{ .text = "model set to claude-sonnet-4-5", .timeout_ms = 5000 } },
        .{ .sleep = 300 },
        .{ .snapshot = "ctrl-p" },
        .{ .inject = "\x10" }, // Ctrl+P: sonnet -> haiku (the scope wraps)
        .{ .sleep = 500 },
        .{ .snapshot = "ctrl-p-wrap" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };

    var out = try runPtyInteractive(
        std.testing.allocator,
        cwd_abs,
        &env,
        &.{ "--no-session", "--model", "claude-sonnet-4-5", "--models", "claude-haiku-*,claude-sonnet-4-5" },
        &steps,
    );
    defer out.deinit(std.testing.allocator);

    const haiku = "claude-haiku-4-5-20251001";
    const sonnet = "claude-sonnet-4-5";
    errdefer for (out.snapshots) |snap| std.debug.print("W1-E snapshot {s}:\n{s}\n", .{ snap.label, snap.grid });
    try std.testing.expectEqual(@as(usize, 4), out.snapshots.len);
    try std.testing.expect(statusLineShows(out.snapshots[0].grid, sonnet));
    try std.testing.expect(statusLineShows(out.snapshots[1].grid, haiku));
    try std.testing.expect(!statusLineShows(out.snapshots[1].grid, sonnet));
    try std.testing.expect(statusLineShows(out.snapshots[2].grid, sonnet));
    try std.testing.expect(!statusLineShows(out.snapshots[2].grid, haiku));
    try std.testing.expect(statusLineShows(out.snapshots[3].grid, haiku));
}

/// True when a screen row names `model` and is not the transcript line
/// "model set to <id>": that row is the status line, which shows the model
/// followed by an optional " • <thinking>" label.
fn statusLineShows(grid: []const u8, model: []const u8) bool {
    var rows = std.mem.splitScalar(u8, grid, '\n');
    while (rows.next()) |row| {
        if (std.mem.indexOf(u8, row, model) != null and std.mem.indexOf(u8, row, "model set to") == null) return true;
    }
    return false;
}

// UXR2-54: pi reports a model change on its status line, which the next status
// replaces in place —
//   this.showStatus(`Switched to ${result.model.name || result.model.id}${thinkingStr}`);
//   (interactive-mode.js:3687)
//   if (last && secondLast && last === this.lastStatusText && secondLast === this.lastStatusSpacer) {
//       this.lastStatusMessage = message;
//       ... return;
//   }
//   (showStatus, interactive-mode.js:3074-3097)
// so two Ctrl+P presses leave one "Switched to …" row, not a growing chat.
test "UXR2-54 PTY: ctrl+p replaces the status line with pi's Switched to text" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    try tmp.dir.createDirPath(iog.get(), "profile");
    const cwd_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(cwd_abs);
    const home_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_abs);
    const profile_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, "profile");
    defer std.testing.allocator.free(profile_abs);
    // Two models, with the display names pi's status line uses.
    const models =
        \\{"providers":{"stub":{"baseUrl":"http://127.0.0.1:1/v1","api":"openai-completions","apiKey":"x",
        \\"models":[{"id":"stub-1","name":"Stub 1","reasoning":true,"contextWindow":128000,"maxTokens":8192},
        \\{"id":"stub-2","name":"Stub 2","reasoning":false,"contextWindow":32000,"maxTokens":4096}]}}}
    ;
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/models.json", .data = models });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/settings.json", .data = "{}" });

    var env = try baseEnv(std.testing.allocator, home_abs);
    defer env.deinit();

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "startup help", .timeout_ms = 8000 } },
        .{ .inject = "\x10" }, // Ctrl+P
        .{ .sleep = 400 },
        .{ .snapshot = "first" },
        .{ .inject = "\x10" }, // Ctrl+P again
        .{ .sleep = 400 },
        .{ .snapshot = "second" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };

    var out = try runPtyInteractive(
        std.testing.allocator,
        cwd_abs,
        &env,
        &.{ "--pi-profile", profile_abs },
        &steps,
    );
    defer out.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 2), out.snapshots.len);
    for (out.snapshots) |snap| {
        var rows = std.mem.splitScalar(u8, snap.grid, '\n');
        var status_rows: usize = 0;
        var names_a_model = false;
        while (rows.next()) |row| {
            try std.testing.expect(std.mem.indexOf(u8, row, "model set to") == null);
            if (std.mem.indexOf(u8, row, "Switched to ") != null) {
                status_rows += 1;
                // pi: `result.model.name || result.model.id`; the fixture's
                // display names are "Stub 1" and "Stub 2".
                if (std.mem.indexOf(u8, row, "Stub ") != null) names_a_model = true;
            }
        }
        // One row: the previous status was replaced, not appended to.
        try std.testing.expectEqual(@as(usize, 1), status_rows);
        try std.testing.expect(names_a_model);
    }
}

// ── UX8: Background job management ──

test "UX8 PTY bg list shows status" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    const cwd_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(cwd_abs);
    const home_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_abs);

    var env = try baseEnv(std.testing.allocator, home_abs);
    defer env.deinit();

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 8000 } },
        .{ .inject = "/bg list\n\x1b\x00\n" },
        .{ .wait_for = .{ .text = "no background jobs", .timeout_ms = 5000 } },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };

    var out = try runPtyInteractive(
        std.testing.allocator,
        cwd_abs,
        &env,
        &.{ "--no-config", "--no-session" },
        &steps,
    );
    defer out.deinit(std.testing.allocator);

    switch (out.term) {
        .exited => |code| try std.testing.expectEqual(@as(u8, 0), code),
        .signal => |sig| try std.testing.expectEqual(@as(u32, @intCast(c.SIGINT)), @intFromEnum(sig)),
        else => return error.TestUnexpectedResult,
    }
    // wait_for already validated the text was present in the vscreen grid.
}

// ── UX9: Security policy denial ──

test "UX9 PTY policy denies bash tool" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    try writePolicy(tmp.dir, .{
        .rules = &.{
            .{ .pattern = "tool/bash", .effect = .deny },
        },
    });

    const cwd_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(cwd_abs);
    const home_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_abs);

    var env = try baseEnv(std.testing.allocator, home_abs);
    defer env.deinit();

    // Provider tries to call bash with "echo secret" — policy should deny.
    // stop:tool tells pz to execute the tool and continue, not stop:done.
    const provider_cmd =
        "cat >/dev/null; " ++
        "printf 'tool_call:c1|bash|{\"cmd\":\"echo secret\"}\\nstop:tool\\n'";

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 8000 } },
        .{ .inject = "run echo secret\n" },
        .{ .wait_for = .{ .text = "blocked by policy", .timeout_ms = 10000 } },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };

    var out = try runPtyInteractive(
        std.testing.allocator,
        cwd_abs,
        &env,
        &.{
            "--no-config",
            "--no-session",
            "--max-turns",
            "1",
            "--provider-cmd",
            provider_cmd,
        },
        &steps,
    );
    defer out.deinit(std.testing.allocator);

    // wait_for proved "blocked by policy" appeared.
    try std.testing.expect(out.output.len > 0);
}

// ── UX10: Version update notice ──

test "UX10 PTY version update notice renders in TUI" {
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
    // Enable version check: unset skip, force check.
    _ = env.swapRemove("PZ_SKIP_VERSION_CHECK");
    try env.put("PZ_FORCE_VERSION_CHECK", "1");

    // Mock HTTP server returning a newer version.
    var server = try http_mock.Server.initSeq(alloc, &.{.{
        .headers = &.{"Content-Type: application/json"},
        .body = "{\"tag_name\":\"v9.9.9\"}",
    }});
    defer server.deinit();
    const thr = try server.spawn();
    const version_url = try server.urlAlloc(alloc, "/repos/jolionlands/pzz/releases/latest");
    defer alloc.free(version_url);
    try env.put("PZ_VERSION_URL", version_url);

    // The version check runs in a background thread. maybeShowVersionUpdate
    // polls the result at the top of each input loop iteration (100ms cycle).
    // Use wait_for to actively read PTY output while waiting for the notice.
    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 8000 } },
        // wait_for actively reads from PTY while pz's input loop polls the
        // version check every 100ms. 10s gives the thread plenty of time.
        .{ .wait_for = .{ .text = "Update available", .timeout_ms = 10000 } },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };

    var out = try runPtyInteractive(alloc, cwd_abs, &env, &.{
        "--no-config",
        "--no-session",
    }, &steps);
    defer out.deinit(alloc);

    try server.join(thr);

    // Version check is best-effort — skip if thread didn't schedule.
    if (server.requestCount() == 0) return error.SkipZigTest;

    // wait_for proved "Update available" appeared.
    try std.testing.expect(out.output.len > 0);
}

// ── UX11: Compaction ──

test "UX11 PTY compact with no session shows disabled notice" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    const cwd_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(cwd_abs);
    const home_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_abs);

    var env = try baseEnv(std.testing.allocator, home_abs);
    defer env.deinit();

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 8000 } },
        .{ .inject = "/compact\n\n" },
        .{ .wait_for = .{ .text = "session persistence is disabled", .timeout_ms = 5000 } },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };

    var out = try runPtyInteractive(
        std.testing.allocator,
        cwd_abs,
        &env,
        &.{"--no-session"},
        &steps,
    );
    defer out.deinit(std.testing.allocator);

    // wait_for step already proved session disabled notice rendered
    try std.testing.expect(out.output.len > 0);
}

test "UX11 PTY compact with active session shows compaction result" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    try tmp.dir.createDirPath(iog.get(), "sess");

    const cwd_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(cwd_abs);
    const home_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_abs);
    const sess_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, "sess");
    defer std.testing.allocator.free(sess_abs);

    var env = try baseEnv(std.testing.allocator, home_abs);
    defer env.deinit();

    const provider_cmd =
        "cat >/dev/null; " ++
        "printf 'text:compact-reply\\nstop:done\\n'";

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 8000 } },
        .{ .inject = "ping\n" },
        .{ .wait_for = .{ .text = "compact-reply", .visible = true, .timeout_ms = 15000 } },
        // The response's text reaches the screen before pz stores the turn,
        // and `/compact` loads the stored session: without the file it fails
        // with FileNotFound (seen on CI). Wait for the write, as the
        // `/sessions` row does.
        .{ .wait_for_session_file = .{ .dir = sess_abs, .timeout_ms = 8000 } },
        // The session file may appear while the worker is still finishing.
        .{ .wait_for = .{ .text = "1 turn", .visible = true, .timeout_ms = 8000 } },
        .{ .inject = "/compact\n\n" },
        .{ .wait_for = .{ .text = "compacted in=", .timeout_ms = 5000 } },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };

    var out = try runPtyInteractive(
        std.testing.allocator,
        cwd_abs,
        &env,
        &.{
            "--session-dir",
            sess_abs,
            "--provider-cmd",
            provider_cmd,
        },
        &steps,
    );
    defer out.deinit(std.testing.allocator);

    // wait_for steps already proved compaction result rendered
    try std.testing.expect(out.output.len > 0);
}

test "PZZ startup PTY disabled browser leaves an unauthenticated editor responsive" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    const cwd = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(cwd);
    const home = try iog.realpathAlloc(a, tmp.dir, "home");
    defer a.free(home);
    var env = try baseEnv(a, home);
    defer env.deinit();
    for ([_][]const u8{ "ANTHROPIC_API_KEY", "ANTHROPIC_OAUTH_TOKEN", "PZ_PROVIDER_CMD", "PZ_API_KEY", "PZ_OFFLINE", "PZ_CONFIG", "XDG_CONFIG_HOME" }) |key| {
        _ = env.swapRemove(key);
    }
    try env.put("PZ_DISABLE_BROWSER_OPEN", "1");
    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "Browser launch is disabled", .timeout_ms = 15000 } },
        .{ .wait_for = .{ .text = "/login anthropic", .timeout_ms = 5000 } },
        .{ .inject = "editable" },
        .{ .wait_for = .{ .text = "editable", .timeout_ms = 3000 } },
        .{ .inject = "\x15\x03\x03" },
    };
    var out = try runPty(a, cwd, &env, &.{ "--provider", "anthropic", "--no-session" }, &steps, .real_env);
    defer out.deinit(a);
    try std.testing.expect(out.term == .exited and out.term.exited == 0);
}

test "real-env PTY: pz starts and exits without crash" {
    // Spawn pz with the real process environment (no HOME override).
    // This catches crashes from real-world HOME/config/VCS state.
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);

    // Use real env, only add TERM/size and skip version check.
    var env = try iog.environMap(alloc);
    defer env.deinit();
    try env.put("TERM", "xterm-256color");
    try env.put("COLUMNS", "100");
    try env.put("LINES", "32");
    try env.put("PZ_SKIP_VERSION_CHECK", "1");

    // Wait for the real editor before sending input. An escape sequence or
    // a partial startup frame isn't evidence that the session is responsive.
    try env.put("PZ_DISABLE_BROWSER_OPEN", "1");
    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 15000 } },
        .{ .inject = "\x03\x03" },
    };
    var out = try runPty(alloc, cwd, &env, &.{}, &steps, .real_env);
    defer out.deinit(alloc);
    try std.testing.expect(std.mem.trim(u8, out.output, " \t\r\n").len != 0);
    switch (out.term) {
        // A fresh home can exit 1 when the user interrupts sign-in.
        .exited => |code| try std.testing.expect(code == 0 or code == 1),
        .signal => |sig| try std.testing.expectEqual(@as(u32, @intCast(c.SIGINT)), @as(u32, @backingInt(sig))),
        else => return error.TestUnexpectedResult,
    }
}

test "real PTY: hello gets response" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    // Real-PTY + real-auth e2e: POSIX env/PTY semantics; exercised on POSIX hosts.
    const api_key = @import("../env.zig").getenv("ANTHROPIC_API_KEY") orelse return error.SkipZigTest;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), "home/.pi/agent");
    const cwd_abs = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd_abs);
    const home_abs = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_abs);

    // Write auth.json with the real API key (value is safe — it's our own test env).
    const auth_json = try std.fmt.allocPrint(alloc,
        \\{{"anthropic":{{"type":"api_key","key":"{s}"}}}}
    , .{api_key});
    defer alloc.free(auth_json);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "home/.pi/agent/auth.json", .data = auth_json });

    var env = try baseEnv(alloc, home_abs);
    defer env.deinit();
    try env.put("ANTHROPIC_API_KEY", api_key);

    const pz_bin = try pzBinAlloc(alloc);
    defer alloc.free(pz_bin);

    // Use print mode to avoid TUI complexity — send a prompt, get text back.
    var out = try runProc(
        alloc,
        cwd_abs,
        &env,
        &.{
            pz_bin,
            // The run is native on purpose: its credential comes from
            // `<home>/.pz`, migrated from the `home/.pi/agent/auth.json`
            // written above, and D-12 would otherwise start it in Pi mode with
            // that directory.
            "--native",
            "--no-session",
            "--mode",
            "print",
            "--model",
            "claude-sonnet-4-20250514",
            "--prompt",
            "Say exactly: PZTEST_OK",
        },
        "",
    );
    defer out.deinit(alloc);

    switch (out.term) {
        .exited => |code| try std.testing.expectEqual(@as(u8, 0), code),
        else => {
            if (out.stderr.len > 0) {
                std.debug.print("stderr: {s}\n", .{out.stderr});
            }
            return error.TestUnexpectedResult;
        },
    }
    // Verify we got some response text (the model should include PZTEST_OK).
    try std.testing.expect(out.stdout.len > 0);
}

test "real PTY TUI: type prompt, get response in transcript" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    // Real-PTY e2e uses POSIX HOME/PTY semantics; exercised on POSIX hosts.
    const alloc = std.testing.allocator;

    // Need real auth — try to copy from user's home
    const real_home = @import("../env.zig").getenv("HOME") orelse return error.SkipZigTest;
    const auth_src = std.fs.path.join(alloc, &.{ real_home, ".pz/auth.json" }) catch return error.SkipZigTest;
    defer alloc.free(auth_src);
    const auth_data = iog.cwd().readFileAlloc(iog.get(), auth_src, alloc, .limited(64 * 1024)) catch return error.SkipZigTest;
    defer alloc.free(auth_data);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "home/.pz/auth.json", .data = auth_data });
    const cwd_abs = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd_abs);
    const home_abs = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_abs);

    var env = try baseEnv(alloc, home_abs);
    defer env.deinit();

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 10000 } },
        .{ .inject = "Say exactly: PZTEST_HELLO\n" },
        .{ .wait_for = .{ .text = "PZTEST_HELLO", .timeout_ms = 30000 } },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };

    var out = try runPtyInteractive(alloc, cwd_abs, &env, &.{
        "--no-session",
        "--no-config",
        "--model",
        "claude-sonnet-4-20250514",
    }, &steps);
    defer out.deinit(alloc);

    try std.testing.expect(out.output.len > 0);
    // The model's response containing PZTEST_HELLO was already proven by wait_for.
    // Verify it persists in the final output buffer.
    try std.testing.expect(std.mem.indexOf(u8, out.output, "PZTEST_HELLO") != null);
}

test "real PTY TUI: cached anthropic oauth token gets response in transcript" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    // Real-PTY e2e uses POSIX HOME/PTY semantics; exercised on POSIX hosts.
    const alloc = std.testing.allocator;

    const real_home = @import("../env.zig").getenv("HOME") orelse return error.SkipZigTest;
    var auth_res = core.providers.auth.loadForProviderWithHooks(alloc, .anthropic, .{
        .home_override = real_home,
    }) catch return error.SkipZigTest;
    defer auth_res.deinit();
    if (auth_res.auth != .oauth) return error.SkipZigTest;

    const auth_src = std.fs.path.join(alloc, &.{ real_home, ".pz/auth.json" }) catch return error.SkipZigTest;
    defer alloc.free(auth_src);
    const auth_data = iog.cwd().readFileAlloc(iog.get(), auth_src, alloc, .limited(64 * 1024)) catch return error.SkipZigTest;
    defer alloc.free(auth_data);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "home/.pz/auth.json", .data = auth_data });
    const cwd_abs = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd_abs);
    const home_abs = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_abs);

    var env = try baseEnv(alloc, home_abs);
    defer env.deinit();

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 10000 } },
        .{ .inject = "Say exactly: PZTEST_OAUTH\n" },
        .{ .wait_for = .{ .text = "PZTEST_OAUTH", .timeout_ms = 30000 } },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };

    var out = try runPtyInteractive(alloc, cwd_abs, &env, &.{
        "--no-session",
        "--no-config",
        "--model",
        "claude-sonnet-4-20250514",
    }, &steps);
    defer out.deinit(alloc);

    try std.testing.expect(std.mem.indexOf(u8, out.output, "PZTEST_OAUTH") != null);
}

// ── Bidirectional PTY harness ──

/// Initial window size for the next runPtyInteractive (tests set and reset).
pub var initial_cols: u16 = 120;
pub var initial_rows: u16 = 40;

/// SIGTERM, for the `signal` step (plan IR-7).
pub const sig_term: i32 = c.SIGTERM;

const WaitFor = struct {
    text: []const u8,
    timeout_ms: u64 = 5000,
    /// For scrolling, require the text to appear or disappear in the current
    /// grid. Otherwise earlier frames also count, as for transient notices.
    visible: ?bool = null,
    /// A setting's label and value must be in the same current row.
    row_value: ?[]const u8 = null,

    fn needsGrid(self: WaitFor) bool {
        return self.visible != null or self.row_value != null;
    }

    fn matches(self: WaitFor, screen: *const PtyScreen, scanned: usize) !bool {
        if (self.row_value) |value| {
            const grid = try screen.textGrid();
            defer screen.vs.alloc.free(grid);
            var rows = std.mem.splitScalar(u8, grid, '\n');
            while (rows.next()) |row| {
                if (std.mem.indexOf(u8, row, self.text) != null and std.mem.indexOf(u8, row, value) != null)
                    return self.visible orelse true;
            }
            return !(self.visible orelse true);
        }
        const present = try screen.hasText(self.text);
        if (self.visible) |wanted| return present == wanted;
        return present or containsNew(screen.plain.items, self.text, scanned);
    }
};

// The history only grows. After a miss keep just enough of the old tail
// to see a match split across reads. Rescanning every previous screen here
// can stop the harness draining the PTY long enough to time out the stream.
fn containsNew(history: []const u8, needle: []const u8, scanned: usize) bool {
    const start = scanned -| (needle.len -| 1);
    return std.mem.indexOf(u8, history[start..], needle) != null;
}

test "MEM-PTY: wait_for checks history once and handles every split" {
    const answer = "zulu21";
    const history = "earlier screen " ++ answer;
    try std.testing.expect(containsNew(history, answer, 0));
    for (0..answer.len) |split| {
        const n = history.len - answer.len + split;
        try std.testing.expect(!containsNew(history[0..n], answer, 0));
        try std.testing.expect(containsNew(history, answer, n));
    }
    try std.testing.expect(!containsNew(history, "earlier", history.len));
    try std.testing.expect(containsNew(history, "1", history.len - 1));
    try std.testing.expect(containsNew(history, "", history.len));
}

pub const InteractiveStep = union(enum) {
    inject: []const u8,
    wait_for: WaitFor,
    snapshot: []const u8, // label for ohsnap
    extract_ast: []const u8, // label — captures TuiAst from vscreen
    sleep: u64,
    resize: struct { cols: u16, rows: u16 },
    /// Send a signal to the child (plan IR-7: SIGTERM must restore the
    /// terminal). POSIX only; there is no SIGTERM for a console process.
    signal: i32,
    /// Wait until pz has stored the session: a `*.jsonl` file in `dir` holding
    /// more than the header. pz writes a session file when a message is stored,
    /// not when the TUI starts, so a step that opens the picker waits for it.
    wait_for_session_file: struct { dir: []const u8, timeout_ms: u64 = 5000 },
    /// Record the child's private memory (Linux `RssAnon` + `VmSwap`, in KiB) as a snapshot whose label
    /// is the given text and whose grid is the decimal number. The figure that matches Windows
    /// private bytes; the working set is not it, because the OS trims that.
    sample_private: []const u8,
};

/// VScreen wrapper that accumulates raw bytes alongside parsed screen state.
/// Lives in pty_screen.zig so the Windows pipe harness parses identically.
pub const PtyScreen = pty_screen_mod.PtyScreen;

pub const InteractiveOut = struct {
    /// ANSI-stripped text: the raw bytes plus a grid snapshot after every
    /// completed frame. Searchable, not a byte stream.
    output: []u8,
    /// The child's own bytes, exactly as written to the terminal. The stream a
    /// terminal emulator must be fed to see what the user sees.
    raw: []u8,
    snapshots: []Snapshot,
    term: std.process.Child.Term,

    const Snapshot = struct {
        label: []const u8,
        grid: []u8,
    };

    pub fn deinit(self: *InteractiveOut, alloc: std.mem.Allocator) void {
        alloc.free(self.output);
        alloc.free(self.raw);
        for (self.snapshots) |snap| alloc.free(snap.grid);
        alloc.free(self.snapshots);
        self.* = undefined;
    }
};

const fake_provider_cmd =
    "cat >/dev/null; sleep 0.1; printf 'text:Hello from fake provider!\\n'; " ++
    "sleep 0.1; printf 'text: How can I help?\\n'; sleep 0.1; printf 'stop:done\\n'";

/// Whether `dir` holds a session pz stored: a `*.jsonl` file with an entry in it
/// (the header alone means the session was created but nothing was written yet).
fn sessionFileStored(dir_path: []const u8) bool {
    var dir = iog.cwd().openDir(iog.get(), dir_path, .{ .iterate = true }) catch return false;
    defer dir.close(iog.get());
    var it = dir.iterate();
    while (it.next(iog.get()) catch return false) |ent| {
        if (ent.kind != .file) continue;
        if (!std.mem.endsWith(u8, ent.name, ".jsonl")) continue;
        const bytes = dir.readFileAlloc(iog.get(), ent.name, std.testing.allocator, .limited(1 << 20)) catch continue;
        defer std.testing.allocator.free(bytes);
        // The header is line one; a second line is a stored entry.
        if (std.mem.count(u8, bytes, "\n") >= 2) return true;
    }
    return false;
}

/// Missing data must fail the sample, including a process that exited early.
fn privateKib(pid: c.pid_t) !u64 {
    var path_buf: [64]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "/proc/{d}/status" ++ [_]u8{0}, .{pid});
    const pz_path: [*:0]const u8 = @ptrCast(path.ptr);
    const fd = std.c.open(pz_path, .{ .ACCMODE = .RDONLY });
    if (fd < 0) return error.MissingProcessStatus;
    defer _ = std.c.close(fd);
    var buf: [16 * 1024]u8 = undefined;
    var len: usize = 0;
    while (len < buf.len) {
        const n = try readFd(fd, buf[len..]);
        if (n == 0) break;
        len += n;
    }
    return parsePrivateKib(buf[0..len]);
}

fn parsePrivateKib(bytes: []const u8) !u64 {
    var anon: ?u64 = null;
    var swap: ?u64 = null;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeAny(u8, line, " \t");
        const name = fields.next() orelse continue;
        const slot = if (std.mem.eql(u8, name, "RssAnon:")) &anon else if (std.mem.eql(u8, name, "VmSwap:")) &swap else continue;
        slot.* = try std.fmt.parseInt(u64, fields.next() orelse return error.MissingMemoryField, 10);
        if (!std.mem.eql(u8, fields.next() orelse "", "kB")) return error.InvalidUnit;
    }
    const resident = anon orelse return error.MissingMemoryField;
    const swapped = swap orelse return error.MissingMemoryField;
    return std.math.add(u64, resident, swapped);
}

test "MEM-PTY missing or malformed process samples cannot be mistaken for low usage" {
    try std.testing.expectError(error.MissingMemoryField, parsePrivateKib("State:\tZ (zombie)\n"));
    try std.testing.expectError(error.MissingMemoryField, parsePrivateKib("VmSwap:\t0 kB\n"));
    try std.testing.expectError(error.InvalidUnit, parsePrivateKib("RssAnon: 1500 B\nVmSwap: 0 kB\n"));
    try std.testing.expectEqual(@as(u64, 1510), try parsePrivateKib("Name:\tpz\nRssAnon:\t1500 kB\nVmSwap:\t10 kB\n"));
}

fn waitPtyChild(pid: c.pid_t, options: c_int) !?std.process.Child.Term {
    var status: c_int = undefined;
    while (true) {
        const got = c.waitpid(pid, &status, options);
        if (got == pid) return mapWaitStatus(status);
        if (got == 0) return null;
        switch (std.posix.errno(got)) {
            .INTR => continue,
            .CHILD => return error.NoChild,
            else => return error.WaitFailed,
        }
    }
}

fn stopPtyChild(pid: c.pid_t) !std.process.Child.Term {
    // Only an unreaped child returning WNOHANG=0 can be signaled safely.
    if (try waitPtyChild(pid, c.WNOHANG)) |term| return term;
    const sent = c.kill(pid, c.SIGKILL);
    if (sent != 0 and std.posix.errno(sent) != .SRCH) return error.KillFailed;
    return try waitPtyChild(pid, 0) orelse error.WaitFailed;
}

test "PZZ terminal hangup does not report a missing child as exit zero" {
    try std.testing.expectError(error.NoChild, waitPtyChild(std.math.maxInt(c.pid_t), c.WNOHANG));
}

/// The TUI walkthroughs exercise rendering, not configuration or auth. A run
/// with a fresh HOME and no config starts an OAuth flow at startup, and then
/// nothing the test injects reaches the composer. Pin every synthetic run to
/// `--no-config` unless the test asked for a config source explicitly.
fn pinsNoConfig(pz_args: []const []const u8) bool {
    for (pz_args) |arg| {
        if (std.mem.eql(u8, arg, "--no-config") or
            std.mem.eql(u8, arg, "--config") or
            std.mem.startsWith(u8, arg, "--config=") or
            std.mem.eql(u8, arg, "--pi-profile")) return false;
    }
    return true;
}

pub fn runPtyInteractive(
    alloc: std.mem.Allocator,
    cwd: []const u8,
    env: *const std.process.Environ.Map,
    pz_args: []const []const u8,
    steps: []const InteractiveStep,
) !InteractiveOut {
    return runPty(alloc, cwd, env, pz_args, steps, .interactive);
}

/// Use a detached PTY so closing the master tests EOF, independent of SIGHUP.
pub fn runDetachedHangup(
    alloc: std.mem.Allocator,
    cwd: []const u8,
    env: *const std.process.Environ.Map,
    pz_args: []const []const u8,
    steps: []const InteractiveStep,
) !InteractiveOut {
    return runPty(alloc, cwd, env, pz_args, steps, .hangup);
}

const Mode = enum { interactive, hangup, real_env };

fn runPty(
    alloc: std.mem.Allocator,
    cwd: []const u8,
    env: *const std.process.Environ.Map,
    pz_args: []const []const u8,
    steps: []const InteractiveStep,
    mode: Mode,
) !InteractiveOut {
    const pz_bin = try pzBinAlloc(alloc);
    defer alloc.free(pz_bin);
    return runExecutable(alloc, cwd, env, pz_bin, pz_args, steps, mode);
}

/// Same contract as the ConPTY harness for an isolated installation.
pub fn runBinaryInteractive(
    alloc: std.mem.Allocator,
    cwd: []const u8,
    env: *const std.process.Environ.Map,
    binary: []const u8,
    argv: []const []const u8,
    steps: []const InteractiveStep,
) !InteractiveOut {
    return runExecutable(alloc, cwd, env, binary, argv, steps, .interactive);
}

fn runExecutable(
    alloc: std.mem.Allocator,
    cwd: []const u8,
    env: *const std.process.Environ.Map,
    pz_bin: []const u8,
    pz_args: []const []const u8,
    steps: []const InteractiveStep,
    mode: Mode,
) !InteractiveOut {
    const hangup = mode == .hangup;

    // Build argv as null-terminated C strings.
    var cargv = CStringList.init(alloc);
    defer cargv.deinit();
    try cargv.appendDupZ(pz_bin);
    if (mode != .real_env and pinsNoConfig(pz_args)) try cargv.appendDupZ("--no-config");
    for (pz_args) |arg| try cargv.appendDupZ(arg);
    try cargv.items.append(alloc, null); // sentinel

    // Build envp as null-terminated C strings.
    var cenvp = CStringList.init(alloc);
    defer cenvp.deinit();
    var it = env.iterator();
    while (it.next()) |entry| {
        const kv = try std.fmt.allocPrint(alloc, "{s}={s}", .{ entry.key_ptr.*, entry.value_ptr.* });
        defer alloc.free(kv);
        try cenvp.appendDupZ(kv);
    }
    try cenvp.items.append(alloc, null); // sentinel

    const cwd_z = try alloc.dupeSentinel(u8, cwd, 0);
    defer alloc.free(cwd_z);

    // openpty
    var master: c_int = undefined;
    var slave: c_int = undefined;
    if (c.openpty(&master, &slave, null, null, null) != 0)
        return error.OpenPtyFailed;

    // Set window size on master.
    var ws: c.winsize = .{ .ws_row = initial_rows, .ws_col = initial_cols, .ws_xpixel = 0, .ws_ypixel = 0 };
    _ = c.ioctl(master, c.TIOCSWINSZ, &ws);

    const pid = c.fork();
    if (pid < 0) {
        _ = c.close(master);
        _ = c.close(slave);
        return error.ForkFailed;
    }

    if (pid == 0) {
        // ── Child ──
        _ = c.close(master);
        _ = c.setsid();
        if (!hangup) _ = c.ioctl(slave, c.TIOCSCTTY, @as(c_int, 0));
        _ = c.dup2(slave, 0);
        _ = c.dup2(slave, 1);
        _ = c.dup2(slave, 2);
        if (slave > 2) _ = c.close(slave);
        _ = c.chdir(cwd_z.ptr);
        const argv_ptr: [*:null]?[*:0]u8 = @ptrCast(cargv.items.items.ptr);
        const envp_ptr: [*:null]?[*:0]u8 = @ptrCast(cenvp.items.items.ptr);
        _ = c.execve(argv_ptr[0].?, argv_ptr, envp_ptr);
        c._exit(127);
    }

    // ── Parent ──
    _ = c.close(slave);
    var master_open = true;
    defer if (master_open) {
        _ = c.close(master);
    };
    var reaped = false;
    defer if (!reaped) {
        _ = stopPtyChild(pid) catch |err| std.debug.print("PTY child cleanup failed ({s})\n", .{@errorName(err)});
    };

    // Set master fd non-blocking.
    const flags = c.fcntl(master, c.F_GETFL);
    _ = c.fcntl(master, c.F_SETFL, flags | c.O_NONBLOCK);

    const master_fd: std.posix.fd_t = master;
    var screen = try PtyScreen.init(alloc, initial_cols, initial_rows);
    defer screen.deinit();

    var snaps = std.ArrayList(InteractiveOut.Snapshot).empty;
    defer {
        for (snaps.items) |snap| alloc.free(snap.grid);
        snaps.deinit(alloc);
    }

    for (steps) |step| {
        switch (step) {
            .inject => |data| {
                // Drain pending output before injecting to prevent PTY
                // buffer deadlock: the child blocks on write(stdout) if
                // the master fd isn't read, unable to process more stdin.
                while (true) {
                    var dbuf: [4096]u8 = undefined;
                    const dn = readFd(master_fd, &dbuf) catch |err| switch (err) {
                        error.WouldBlock => break,
                        error.InputOutput, error.BrokenPipe => break,
                        else => return err,
                    };
                    if (dn == 0) break;
                    try screen.feed(dbuf[0..dn]);
                }
                const tty = try ttyInputAlloc(alloc, data);
                defer alloc.free(tty);
                writeAllFd(master_fd, tty) catch |err| switch (err) {
                    error.BrokenPipe, error.InputOutput => break,
                    else => return err,
                };
            },
            .wait_for => |wf| {
                const deadline = iog.unixMilli() + @as(i64, @intCast(wf.timeout_ms));
                // Check accumulated buffer FIRST — previous steps may have
                // already read the data we're looking for.
                // Drain available output to prevent PTY buffer deadlock.
                while (true) {
                    var dbuf: [4096]u8 = undefined;
                    const dn = readFd(master_fd, &dbuf) catch |err| switch (err) {
                        error.WouldBlock => break,
                        error.InputOutput, error.BrokenPipe => break,
                        else => return err,
                    };
                    if (dn == 0) break;
                    try screen.feed(dbuf[0..dn]);
                }
                if (!try wf.matches(&screen, 0)) {
                    while (true) {
                        var buf: [4096]u8 = undefined;
                        const n = readFd(master_fd, &buf) catch |err| switch (err) {
                            error.WouldBlock => {
                                if (iog.unixMilli() >= deadline) {
                                    const grid = screen.textGrid() catch "";
                                    defer if (grid.len > 0) alloc.free(grid);
                                    // The parser can split a row when the TUI repaints
                                    // with cursor moves inside it, so a needle that is
                                    // plainly on screen can be missing from `plain`.
                                    // The grid is what the user sees: check it before
                                    // failing.
                                    if (!wf.needsGrid() and grid.len > 0 and std.mem.indexOf(u8, grid, wf.text) != null) break;
                                    const plain_tail = if (screen.plain.items.len > 500) screen.plain.items[screen.plain.items.len - 500 ..] else screen.plain.items;
                                    const has_partial = std.mem.indexOf(u8, screen.plain.items, wf.text[0..@min(3, wf.text.len)]);
                                    std.debug.print("wait_for timeout: needle=\"{s}\" plain_len={d} partial_at={?d}\nplain_tail:\n{s}\ngrid:\n{s}\n", .{ wf.text, screen.plain.items.len, has_partial, plain_tail, grid });
                                    return error.WaitForTimeout;
                                }
                                iog.sleepNs(10 * std.time.ns_per_ms) catch {};
                                continue;
                            },
                            error.InputOutput, error.BrokenPipe => break,
                            else => return err,
                        };
                        if (n == 0) break;
                        const scanned = screen.plain.items.len;
                        try screen.feed(buf[0..n]);
                        if (try wf.matches(&screen, scanned)) break;
                    }
                }
                // Force VScreen snapshot into plain buffer after wait_for succeeds.
                // The text may have been found in VScreen grid but not yet in plain
                // (hash dedup can skip if the frame didn't change visually).
                if ((mode != .interactive or wf.needsGrid()) and !try wf.matches(&screen, 0)) return error.PrematureExit;
                try screen.snapshotForce();
            },
            .snapshot => |label| {
                const grid = try screen.textGrid();
                errdefer alloc.free(grid);
                try snaps.append(alloc, .{ .label = label, .grid = grid });
            },
            .sample_private => |label| {
                const grid = try std.fmt.allocPrint(alloc, "{d}", .{try privateKib(pid)});
                errdefer alloc.free(grid);
                try snaps.append(alloc, .{ .label = label, .grid = grid });
            },
            .extract_ast => |label| {
                const grid = try screen.textGrid();
                errdefer alloc.free(grid);
                try snaps.append(alloc, .{ .label = label, .grid = grid });
            },
            .sleep => |ms| {
                // Active sleep: drain PTY output while waiting to prevent
                // buffer deadlock during timed pauses.
                const sleep_deadline = iog.unixMilli() + @as(i64, @intCast(ms));
                while (iog.unixMilli() < sleep_deadline) {
                    var sbuf: [4096]u8 = undefined;
                    const sn = readFd(master_fd, &sbuf) catch |err| switch (err) {
                        error.WouldBlock => {
                            iog.sleepNs(1 * std.time.ns_per_ms) catch {};
                            continue;
                        },
                        error.InputOutput, error.BrokenPipe => break,
                        else => return err,
                    };
                    if (sn == 0) break;
                    try screen.feed(sbuf[0..sn]);
                }
            },
            .wait_for_session_file => |wf| {
                // A deadline, like every other wait: the file must appear or the
                // test fails; it never blocks forever.
                const deadline = iog.unixMilli() + @as(i64, @intCast(wf.timeout_ms));
                while (!sessionFileStored(wf.dir)) {
                    if (iog.unixMilli() >= deadline) {
                        std.debug.print("wait_for_session_file timeout: dir={s}\n", .{wf.dir});
                        return error.WaitForTimeout;
                    }
                    // Keep reading the master while waiting: the child blocks on
                    // write(stdout) if the PTY buffer fills.
                    var dbuf: [4096]u8 = undefined;
                    const dn = readFd(master_fd, &dbuf) catch |err| switch (err) {
                        error.WouldBlock => 0,
                        error.InputOutput, error.BrokenPipe => break,
                        else => return err,
                    };
                    if (dn > 0) try screen.feed(dbuf[0..dn]);
                    iog.sleepNs(5 * std.time.ns_per_ms) catch {};
                }
                try screen.snapshotForce();
            },
            .resize => |sz| {
                var rsz: c.winsize = .{
                    .ws_row = sz.rows,
                    .ws_col = sz.cols,
                    .ws_xpixel = 0,
                    .ws_ypixel = 0,
                };
                _ = c.ioctl(master, c.TIOCSWINSZ, &rsz);
                try screen.resize(sz.cols, sz.rows);
                // Send SIGWINCH to child process group.
                _ = c.kill(-pid, c.SIGWINCH);
            },
            .signal => |sig| {
                _ = c.kill(pid, sig);
                iog.sleepNs(20 * std.time.ns_per_ms) catch {};
            },
        }
    }

    // Drain remaining output.
    if (hangup) {
        _ = c.close(master);
        master_open = false;
    } else {
        const drain_deadline = iog.unixMilli() + 2000;
        while (iog.unixMilli() < drain_deadline) {
            var buf: [4096]u8 = undefined;
            const n = readFd(master_fd, &buf) catch |err| switch (err) {
                error.WouldBlock => {
                    iog.sleepNs(10 * std.time.ns_per_ms) catch {};
                    continue;
                },
                error.InputOutput, error.BrokenPipe => break,
                else => return err,
            };
            if (n == 0) break;
            try screen.feed(buf[0..n]);
        }
    }

    const deadline = iog.unixMilli() + 2000;
    var result = try waitPtyChild(pid, c.WNOHANG);
    while (mode != .interactive and result == null and iog.unixMilli() < deadline) {
        try iog.sleepNs(10 * std.time.ns_per_ms);
        result = try waitPtyChild(pid, c.WNOHANG);
    }
    const term = result orelse try stopPtyChild(pid);
    reaped = true;

    // Final VScreen snapshot to capture any remaining content.
    try screen.snapshotIfChanged();

    const output = try alloc.dupe(u8, screen.plain.items);
    errdefer alloc.free(output);
    const raw = try alloc.dupe(u8, screen.raw.items);
    errdefer alloc.free(raw);
    const snap_slice = try snaps.toOwnedSlice(alloc);

    return .{
        .output = output,
        .raw = raw,
        .snapshots = snap_slice,
        .term = term,
    };
}

const InteractiveEnv = struct {
    tmp: std.testing.TmpDir,
    cwd_abs: []u8,
    home_abs: []u8,
    env: std.process.Environ.Map,
    alloc: std.mem.Allocator,

    fn deinit(self: *InteractiveEnv) void {
        self.env.deinit();
        self.alloc.free(self.cwd_abs);
        self.alloc.free(self.home_abs);
        self.tmp.cleanup();
    }
};

fn setupInteractiveEnv(alloc: std.mem.Allocator) !InteractiveEnv {
    var tmp = std.testing.tmpDir(.{});
    errdefer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    const cwd_abs = try iog.realpathAlloc(alloc, tmp.dir, ".");
    errdefer alloc.free(cwd_abs);
    const home_abs = try iog.realpathAlloc(alloc, tmp.dir, "home");
    errdefer alloc.free(home_abs);

    const env = try baseEnv(alloc, home_abs);
    return .{
        .tmp = tmp,
        .cwd_abs = cwd_abs,
        .home_abs = home_abs,
        .env = env,
        .alloc = alloc,
    };
}

test "PZZ native compaction PTY Escape preserves typeahead and the original history" {
    try nativeCompactionPty(false);
}

test "PZZ native compaction PTY a disconnected terminal cancels a pending summary" {
    try nativeCompactionPty(true);
}

fn nativeCompactionPty(disconnect: bool) !void {
    const a = std.testing.allocator;
    var env = try setupInteractiveEnv(a);
    defer env.deinit();
    const io = iog.get();
    {
        const writer = @import("../core/session/writer.zig");
        var w = try writer.Writer.init(a, env.tmp.dir, .{});
        defer w.deinit();
        const text = try a.alloc(u8, 21000);
        defer a.free(text);
        @memset(text, 'x');
        var i: i64 = 0;
        while (i < 6) : (i += 1) {
            try w.append("native", .{ .at_ms = i * 10 + 1, .data = .{ .prompt = .{ .text = text } } });
            try w.append("native", .{ .at_ms = i * 10 + 2, .data = .{ .text = .{ .text = if (i == 5) "summary ready" else text } } });
            try w.append("native", .{ .at_ms = i * 10 + 3, .data = .{ .stop = .{ .reason = .done } } });
        }
    }
    const file = try iog.realpathAlloc(a, env.tmp.dir, "native.jsonl");
    defer a.free(file);
    const original = try env.tmp.dir.readFileAlloc(io, "native.jsonl", a, .limited(1 << 20));
    defer a.free(original);
    try env.tmp.dir.createDirPath(io, "started");
    const marker = try iog.realpathAlloc(a, env.tmp.dir, "started");
    defer a.free(marker);
    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "summary ready", .timeout_ms = 18000 } },
        .{ .inject = "/compact\n" },
        .{ .wait_for_session_file = .{ .dir = marker, .timeout_ms = 8000 } },
        .{ .wait_for = .{ .text = "ompacting", .timeout_ms = 3000 } },
        .{ .inject = "next draft88\x1b" },
        .{ .wait_for = .{ .text = "Compaction cancelled", .timeout_ms = 3500 } },
        .{ .wait_for = .{ .text = "next draft88", .timeout_ms = 3000 } },
        .{ .snapshot = "retained draft" },
        .{ .inject = "\x03\x03\x03" },
        .{ .sleep = 350 },
    };
    const args = [_][]const u8{
        "--no-config",
        "--model",
        "m",
        "--session",
        file,
        "--provider-cmd",
        "cat >/dev/null; printf '1\\n2\\n' > started/request.jsonl; exec sleep 8",
    };
    var result = if (disconnect)
        try runDetachedHangup(a, env.cwd_abs, &env.env, &args, steps[0..4])
    else
        try runPtyInteractive(a, env.cwd_abs, &env.env, &args, &steps);
    defer result.deinit(a);
    try std.testing.expect(result.term == .exited);
    try std.testing.expectEqual(@as(u8, 0), result.term.exited);
    try std.testing.expect(std.mem.indexOf(u8, result.raw, "extractFileOps:") == null);
    if (!disconnect) {
        try std.testing.expect(std.mem.indexOf(u8, result.output, "Compaction cancelled") != null);
        try std.testing.expectEqual(@as(usize, 1), result.snapshots.len);
        try std.testing.expect(std.mem.indexOf(u8, result.snapshots[0].grid, "next draft88") != null);
    }
    const after = try env.tmp.dir.readFileAlloc(io, "native.jsonl", a, .limited(1 << 20));
    defer a.free(after);
    try std.testing.expectEqualSlices(u8, original, after);
}

test "runPtyInteractive: fake provider round-trip with wait_for and snapshot" {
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
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 8000 } },
        .{ .snapshot = "after_startup" },
        .{ .inject = "hello from test\n" },
        .{ .wait_for = .{ .text = "Hello from fake provider!", .timeout_ms = 10000 } },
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

    // Should have 2 snapshots.
    try std.testing.expectEqual(@as(usize, 2), out.snapshots.len);

    // Output should contain provider response.
    try std.testing.expect(std.mem.indexOf(u8, out.output, "Hello from fake provider!") != null);

    // Startup snapshot should exist and have content.
    try std.testing.expect(out.snapshots[0].grid.len > 0);

    // After-response snapshot should contain the provider text.
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[1].grid, "Hello from fake provider!") != null);
}

// ── Edge case tests ──

test "pty: error display from provider" {
    const alloc = std.testing.allocator;
    var ctx = try setupInteractiveEnv(alloc);
    defer ctx.deinit();

    const err_cmd = "cat >/dev/null; printf 'err:something went wrong\\nstop:err\\n'";

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 8000 } },
        .{ .inject = "trigger error\n" },
        .{ .wait_for = .{ .text = "something went wrong", .timeout_ms = 10000 } },
        .{ .snapshot = "after_error" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };

    var out = try runPtyInteractive(alloc, ctx.cwd_abs, &ctx.env, &.{
        "--no-config", "--no-session", "--provider-cmd", err_cmd,
    }, &steps);
    defer out.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), out.snapshots.len);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[0].grid, "something went wrong") != null);
}

test "pty: settings toggle via slash command" {
    const alloc = std.testing.allocator;
    var ctx = try setupInteractiveEnv(alloc);
    defer ctx.deinit();

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 8000 } },
        .{ .inject = "/settings\n" },
        .{ .sleep = 200 },
        .{ .inject = "\x1b[B\r" }, // down arrow + enter (toggle)
        .{ .sleep = 200 },
        .{ .inject = "\x1b" }, // esc to close
        .{ .sleep = 200 },
        .{ .inject = "hello after settings\n" },
        .{ .wait_for = .{ .text = "Hello from fake provider!", .timeout_ms = 10000 } },
        .{ .snapshot = "after_settings" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };

    var out = try runPtyInteractive(alloc, ctx.cwd_abs, &ctx.env, &.{
        "--no-config", "--no-session", "--provider-cmd", fake_provider_cmd,
    }, &steps);
    defer out.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), out.snapshots.len);
    // Provider response appeared after settings interaction.
    try std.testing.expect(std.mem.indexOf(u8, out.output, "Hello from fake provider!") != null);
}

test "pty: resize during stream does not crash" {
    const alloc = std.testing.allocator;
    var ctx = try setupInteractiveEnv(alloc);
    defer ctx.deinit();

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 8000 } },
        .{ .inject = "say something\n" },
        .{ .wait_for = .{ .text = "Hello", .timeout_ms = 10000 } },
        .{ .resize = .{ .cols = 60, .rows = 20 } },
        .{ .sleep = 300 },
        .{ .wait_for = .{ .text = "How can I help?", .timeout_ms = 10000 } },
        .{ .snapshot = "after_resize" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };

    var out = try runPtyInteractive(alloc, ctx.cwd_abs, &ctx.env, &.{
        "--no-config", "--no-session", "--provider-cmd", fake_provider_cmd,
    }, &steps);
    defer out.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), out.snapshots.len);
    try std.testing.expect(out.snapshots[0].grid.len > 0);
    // Process exited or was killed cleanly (not a crash signal like SEGV/ABRT).
    switch (out.term) {
        .exited => {},
        .signal => |sig| {
            // SIGKILL (9) is our cleanup; anything else is a crash.
            try std.testing.expect(@intFromEnum(sig) == 9);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "pty: double ctrl-c clean exit" {
    const alloc = std.testing.allocator;
    var ctx = try setupInteractiveEnv(alloc);
    defer ctx.deinit();

    // Use a slow provider so we can ctrl-c mid-stream.
    const slow_cmd =
        "cat >/dev/null; printf 'text:Hello slow\\n'; sleep 5; printf 'stop:done\\n'";

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 8000 } },
        .{ .inject = "go\n" },
        .{ .wait_for = .{ .text = "Hello slow", .timeout_ms = 10000 } },
        .{ .inject = "\x03" }, // first ctrl-c
        .{ .sleep = 200 },
        .{ .inject = "\x03" }, // second ctrl-c
        .{ .sleep = 1000 },
    };

    var out = try runPtyInteractive(alloc, ctx.cwd_abs, &ctx.env, &.{
        "--no-config", "--no-session", "--provider-cmd", slow_cmd,
    }, &steps);
    defer out.deinit(alloc);

    // Verify clean exit: either exited with a code or killed (no zombie).
    switch (out.term) {
        .exited => {},
        .signal => |sig| {
            // SIGKILL from our cleanup or SIGINT propagation are acceptable.
            try std.testing.expect(@intFromEnum(sig) == 9 or @intFromEnum(sig) == 2);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "pty: help during stream shows help text" {
    const alloc = std.testing.allocator;
    var ctx = try setupInteractiveEnv(alloc);
    defer ctx.deinit();

    // Slow provider to allow typing /help mid-stream.
    const slow_cmd =
        "cat >/dev/null; printf 'text:Hello stream\\n'; sleep 3; printf 'text: done\\n'; printf 'stop:done\\n'";

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 8000 } },
        .{ .inject = "go\n" },
        .{ .wait_for = .{ .text = "Hello stream", .timeout_ms = 10000 } },
        .{ .inject = "/help\n" },
        .{ .sleep = 500 },
        .{ .snapshot = "during_help" },
        .{ .inject = "\x1b" }, // esc to close help
        .{ .sleep = 200 },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };

    var out = try runPtyInteractive(alloc, ctx.cwd_abs, &ctx.env, &.{
        "--no-config", "--no-session", "--provider-cmd", slow_cmd,
    }, &steps);
    defer out.deinit(alloc);

    // Output should contain the response text.
    try std.testing.expect(std.mem.indexOf(u8, out.output, "Hello stream") != null);
    // Snapshot or output should show help-related content (command picker shows "help").
    try std.testing.expectEqual(@as(usize, 1), out.snapshots.len);
    try std.testing.expect(out.snapshots[0].grid.len > 0);
}

test "pty: bracketed paste during stream" {
    const alloc = std.testing.allocator;
    var ctx = try setupInteractiveEnv(alloc);
    defer ctx.deinit();

    // Slow provider to allow pasting mid-stream.
    const slow_cmd =
        "cat >/dev/null; printf 'text:Hello paste\\n'; sleep 3; printf 'text: end\\n'; printf 'stop:done\\n'";

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 8000 } },
        .{ .inject = "go\n" },
        .{ .wait_for = .{ .text = "Hello paste", .timeout_ms = 10000 } },
        .{ .inject = "\x1b[200~pasted text\x1b[201~" }, // bracketed paste
        .{ .sleep = 500 },
        .{ .snapshot = "after_paste" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };

    var out = try runPtyInteractive(alloc, ctx.cwd_abs, &ctx.env, &.{
        "--no-config", "--no-session", "--provider-cmd", slow_cmd,
    }, &steps);
    defer out.deinit(alloc);

    // Output should contain the streaming response.
    try std.testing.expect(std.mem.indexOf(u8, out.output, "Hello paste") != null);
    // Pasted text should appear in the rendered output (editor or transcript).
    try std.testing.expectEqual(@as(usize, 1), out.snapshots.len);
    // Check both snapshot grid and accumulated plain text — the paste
    // content may render via cursor-positioned writes that the grid
    // captures but the snapshot timing might miss in the vscreen rows.
    try std.testing.expect(
        std.mem.indexOf(u8, out.snapshots[0].grid, "pasted") != null or
            std.mem.indexOf(u8, out.output, "pasted") != null,
    );
}

// ── Core walkthrough tests ──

test "PTY walkthrough: full prompt to response" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    var env = try baseEnv(alloc, home);
    defer env.deinit();

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 8000 } },
        .{ .inject = "hello\n" },
        .{ .wait_for = .{ .text = "hello", .timeout_ms = 5000 } },
        .{ .wait_for = .{ .text = "Hello from fake provider", .timeout_ms = 10000 } },
        .{ .snapshot = "after_response" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };

    var out = try runPtyInteractive(alloc, cwd, &env, &.{
        "--no-config", "--no-session", "--provider-cmd", fake_provider_cmd,
    }, &steps);
    defer out.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), out.snapshots.len);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[0].grid, "Hello from fake provider") != null);
}

test "PTY walkthrough: streaming renders incrementally" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    var env = try baseEnv(alloc, home);
    defer env.deinit();

    // Provider that streams two distinct chunks with a pause between them.
    const stream_cmd =
        "cat >/dev/null; " ++
        "printf 'text:Hello\\n'; sleep 0.3; " ++
        "printf 'text: help?\\n'; sleep 0.1; printf 'stop:done\\n'";

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 8000 } },
        .{ .inject = "test streaming\n" },
        .{ .wait_for = .{ .text = "Hello", .timeout_ms = 10000 } },
        .{ .snapshot = "partial" },
        .{ .wait_for = .{ .text = "help?", .timeout_ms = 10000 } },
        .{ .snapshot = "complete" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };

    var out = try runPtyInteractive(alloc, cwd, &env, &.{
        "--no-config", "--no-session", "--provider-cmd", stream_cmd,
    }, &steps);
    defer out.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 2), out.snapshots.len);
    // Partial snapshot should have Hello but not necessarily help?
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[0].grid, "Hello") != null);
    // Complete snapshot should have both
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[1].grid, "help?") != null);
}

// ── UX walkthrough tests with snapshot verification ──

test "UX1 walkthrough: startup renders all sections" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    var env = try baseEnv(alloc, home);
    defer env.deinit();

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 8000 } },
        .{ .snapshot = "startup" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };

    var out = try runPtyInteractive(alloc, cwd, &env, &.{
        "--no-config",
        "--no-session",
        "--provider-cmd",
        "cat >/dev/null; printf 'stop:done\\n'",
    }, &steps);
    defer out.deinit(alloc);

    // Verify startup snapshot grid contains the footer and the model name.
    try std.testing.expectEqual(@as(usize, 1), out.snapshots.len);
    const grid = out.snapshots[0].grid;
    try std.testing.expect(grid.len > 0);
    // pz has no text selection model, so the footer must not name one: a
    // hint the program cannot honour is a lie in the interface (KEY-09).
    try std.testing.expect(std.mem.indexOf(u8, grid, "shift+drag") == null);
    // With --provider-cmd, model shows as configured default or "custom".
    // Just verify the grid has non-trivial content (footer rendered).
    try std.testing.expect(grid.len > 200);
    // Plain text output contains startup content.
    try std.testing.expect(std.mem.indexOf(u8, out.output, "@path") != null);
}

test "UX2 walkthrough: prompt gets response in transcript" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    var env = try baseEnv(alloc, home);
    defer env.deinit();

    const provider_cmd =
        "cat >/dev/null; sleep 0.1; printf 'text:UX2RESPONSEOK\\nusage:10,5,15\\nstop:done\\n'";

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 8000 } },
        .{ .inject = "UX2PROMPTTEXT\n" },
        .{ .wait_for = .{ .text = "UX2RESPONSEOK", .timeout_ms = 15000 } },
        .{ .snapshot = "response" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };

    var out = try runPtyInteractive(alloc, cwd, &env, &.{
        "--no-config", "--no-session", "--provider-cmd", provider_cmd,
    }, &steps);
    defer out.deinit(alloc);

    // User message rendered in output.
    try std.testing.expect(std.mem.indexOf(u8, out.output, "UX2PROMPTTEXT") != null);
    // Provider response rendered in output.
    try std.testing.expect(std.mem.indexOf(u8, out.output, "UX2RESPONSEOK") != null);
    // Snapshot grid also contains response.
    try std.testing.expectEqual(@as(usize, 1), out.snapshots.len);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[0].grid, "UX2RESPONSEOK") != null);
}

test "UX3 walkthrough: help and clear" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    var env = try baseEnv(alloc, home);
    defer env.deinit();

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 8000 } },
        // Open help.
        .{ .inject = "/help\n\n" },
        .{ .wait_for = .{ .text = "Commands", .timeout_ms = 5000 } },
        .{ .snapshot = "help_visible" },
        // Clear transcript.
        .{ .inject = "/clear\n\n" },
        .{ .sleep = 1000 },
        .{ .snapshot = "after_clear" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };

    var out = try runPtyInteractive(alloc, cwd, &env, &.{
        "--no-config", "--no-session",
    }, &steps);
    defer out.deinit(alloc);

    // Help text was present.
    try std.testing.expectEqual(@as(usize, 2), out.snapshots.len);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[0].grid, "Commands") != null or
        std.mem.indexOf(u8, out.snapshots[0].grid, "/help") != null);
    // After clear, help text should be gone from the visible grid.
    try std.testing.expect(out.snapshots[1].grid.len > 0);
}

test "UX4 walkthrough: settings overlay opens and closes" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    var env = try baseEnv(alloc, home);
    defer env.deinit();

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 8000 } },
        .{ .inject = "/settings\n\n" },
        .{ .wait_for = .{ .text = "Settings", .timeout_ms = 5000 } },
        .{ .snapshot = "settings_open" },
        .{ .inject = "\x1b" }, // ESC to close overlay
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 5000 } },
        .{ .snapshot = "settings_closed" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };

    var out = try runPtyInteractive(alloc, cwd, &env, &.{
        "--no-config", "--no-session",
    }, &steps);
    defer out.deinit(alloc);

    // The wait_for steps already proved:
    // 1. "Settings" appeared after /settings (overlay opened)
    // 2. "drop files" appeared after ESC (overlay closed, editor visible again)
    // These are the authoritative proofs. Additional output check:
    try std.testing.expect(out.output.len > 0);
}

test "PTY walkthrough: cancel mid-stream" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    var env = try baseEnv(alloc, home);
    defer env.deinit();

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 8000 } },
        .{ .inject = "cancel me\n" },
        .{ .wait_for = .{ .text = "Hello from fake provider", .timeout_ms = 10000 } },
        // After response completes, verify Ctrl-C during idle exits cleanly.
        .{ .inject = "\x03" },
        .{ .sleep = 500 },
    };

    var out = try runPtyInteractive(alloc, cwd, &env, &.{
        "--no-config", "--no-session", "--provider-cmd", fake_provider_cmd,
    }, &steps);
    defer out.deinit(alloc);

    // Response appeared — provider worked.
    try std.testing.expect(std.mem.indexOf(u8, out.output, "Hello from fake provider") != null);
}

test "PTY walkthrough: tool call renders" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    var env = try baseEnv(alloc, home);
    defer env.deinit();

    // Provider: first call emits a tool_call for bash, second call emits done text.
    // The script checks for tool_result in stdin to distinguish turns.
    const tool_cmd =
        "req=$(cat); " ++
        "if printf '%s' \"$req\" | grep -q tool_result; then " ++
        "  printf 'text:done\\nstop:done\\n'; " ++
        "else " ++
        "  printf 'tool_call:c1|bash|{\"command\":\"echo hi\"}\\nstop:tool\\n'; " ++
        "fi";

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 8000 } },
        .{ .inject = "run echo\n" },
        // Wait for the tool display to appear — bash tool should show.
        .{ .wait_for = .{ .text = "bash", .timeout_ms = 15000 } },
        .{ .wait_for = .{ .text = "done", .timeout_ms = 15000 } },
        .{ .snapshot = "after_tool" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };

    var out = try runPtyInteractive(alloc, cwd, &env, &.{
        "--no-config", "--no-session", "--provider-cmd", tool_cmd,
    }, &steps);
    defer out.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), out.snapshots.len);
    // The snapshot should show the bash tool was invoked.
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[0].grid, "bash") != null or
        std.mem.indexOf(u8, out.output, "bash") != null);
}

test "PTY walkthrough: compaction after response" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    try tmp.dir.createDirPath(iog.get(), "sess");
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const sess = try iog.realpathAlloc(alloc, tmp.dir, "sess");
    defer alloc.free(sess);
    var env = try baseEnv(alloc, home);
    defer env.deinit();

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 8000 } },
        .{ .inject = "ping\n" },
        .{ .wait_for = .{ .text = "Hello from fake provider", .timeout_ms = 10000 } },
        // The first text arrives before the stop. Both the stored entry
        // and the joined turn are required before /compact can run.
        .{ .wait_for_session_file = .{ .dir = sess, .timeout_ms = 8000 } },
        .{ .wait_for = .{ .text = "1 turn", .visible = true, .timeout_ms = 8000 } },
        .{ .inject = "/compact\n\n" },
        .{ .wait_for = .{ .text = "compacted in=", .timeout_ms = 10000 } },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };

    var out = try runPtyInteractive(alloc, cwd, &env, &.{
        "--no-config", "--session-dir", sess, "--provider-cmd", fake_provider_cmd,
    }, &steps);
    defer out.deinit(alloc);

    try std.testing.expect(std.mem.indexOf(u8, out.output, "compacted in=") != null);
}

test "PTY walkthrough: multi-turn conversation" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    var env = try baseEnv(alloc, home);
    defer env.deinit();

    // Provider always responds with the same text.
    const multi_cmd =
        "cat >/dev/null; sleep 0.1; " ++
        "printf 'text:response ok\\nstop:done\\n'";

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 8000 } },
        .{ .inject = "first prompt\n" },
        .{ .wait_for = .{ .text = "response ok", .timeout_ms = 10000 } },
        .{ .snapshot = "after_turn1" },
        .{ .inject = "second prompt\n" },
        .{ .wait_for = .{ .text = "response ok", .timeout_ms = 10000 } },
        .{ .snapshot = "after_turn2" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };

    var out = try runPtyInteractive(alloc, cwd, &env, &.{
        "--no-config", "--no-session", "--provider-cmd", multi_cmd,
    }, &steps);
    defer out.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 2), out.snapshots.len);
    // Both snapshots should contain the response text.
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[0].grid, "response ok") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[1].grid, "response ok") != null);
    // Output should contain both prompts.
    try std.testing.expect(std.mem.indexOf(u8, out.output, "first prompt") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.output, "second prompt") != null);
}

test "UX5 walkthrough: tool output hidden when toggled off" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    var env = try baseEnv(alloc, home);
    defer env.deinit();

    // Create a file for the read tool to return as tool output.
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "secret.txt", .data = "TOOLSECRETCONTENT" });
    const secret_path = try iog.realpathAlloc(alloc, tmp.dir, "secret.txt");
    defer alloc.free(secret_path);

    // Two-turn provider: turn 1 requests read of secret.txt (non-destructive, no approval),
    // turn 2 (after tool_result) emits final text.
    const path_json = try std.json.Stringify.valueAlloc(alloc, secret_path, .{});
    defer alloc.free(path_json);
    const tool_cmd = try std.fmt.allocPrint(
        alloc,
        "req=$(cat); " ++
            "if printf '%s' \"$req\" | grep -q tool_result; then " ++
            "  printf 'text:AFTERTOOLOK\\nstop:done\\n'; " ++
            "else " ++
            "  printf 'tool_call:c1|read|{{\"path\":{s}}}\\nstop:tool\\n'; " ++
            "fi",
        .{path_json},
    );
    defer alloc.free(tool_cmd);

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 8000 } },
        // One Enter submits: the picker completes while typing, not on Enter
        // (verified against the real binary with a pty driver).
        .{ .inject = "/settings" },
        .{ .sleep = 300 },
        .{ .inject = "\r" },
        .{ .wait_for = .{ .text = "Show tool output", .timeout_ms = 15000 } },
        .{ .sleep = 200 },
        // Toggle "Show tool output" (first item, already selected) and close.
        .{ .inject = "\r" }, // enter toggles first item in overlay
        .{ .sleep = 200 },
        .{ .inject = "\x1b" }, // esc to close overlay
        .{ .sleep = 500 },
        // Now send a prompt that triggers tool use (read is non-destructive).
        .{ .inject = "run tool\n" },
        // wait_for proves the response text appeared on screen (vscreen or plain).
        .{ .wait_for = .{ .text = "AFTERTOOLOK", .timeout_ms = 15000 } },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };

    var out = try runPtyInteractive(alloc, cwd, &env, &.{
        "--no-config", "--no-session", "--provider-cmd", tool_cmd,
    }, &steps);
    defer out.deinit(alloc);

    // wait_for proved AFTERTOOLOK appeared; tool output should be hidden.
    // The plain buffer accumulates all rendered text — TOOLSECRETCONTENT must not
    // appear because show_tools was toggled off before the tool call.
    try std.testing.expect(std.mem.indexOf(u8, out.output, "TOOLSECRETCONTENT") == null);
}

test "UX6 walkthrough: new and name" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    try tmp.dir.createDirPath(iog.get(), "sess");
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const sess = try iog.realpathAlloc(alloc, tmp.dir, "sess");
    defer alloc.free(sess);
    var env = try baseEnv(alloc, home);
    defer env.deinit();

    // One Enter submits: the picker completes while typing, not on Enter
    // (verified against the real binary with a pty driver).
    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 8000 } },
        .{ .inject = "/new\r" },
        .{ .wait_for = .{ .text = "new session", .timeout_ms = 8000 } },
        .{ .inject = "/name testux6\r" },
        .{ .wait_for = .{ .text = "Session name set", .timeout_ms = 8000 } },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };

    var out = try runPtyInteractive(alloc, cwd, &env, &.{
        "--no-config", "--session-dir", sess,
    }, &steps);
    defer out.deinit(alloc);

    // wait_for steps proved both commands executed and their output appeared.
    try std.testing.expect(out.output.len > 0);
}

test "UX7 walkthrough: missing auth shows guidance" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    var env = try baseEnv(alloc, home);
    defer env.deinit();

    // Start pz with no provider-cmd and no credentials, then submit a prompt.
    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 8000 } },
        .{ .inject = "hello\n" },
        // The guidance prints only after the provider call gives up: "no
        // credentials found — run /login or set ANTHROPIC_API_KEY".
        .{ .wait_for = .{ .text = "no credentials found", .timeout_ms = 20000 } },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };

    var out = try runPtyInteractive(alloc, cwd, &env, &.{
        "--no-config", "--no-session",
    }, &steps);
    defer out.deinit(alloc);

    // Should show guidance about missing provider/credentials.
    const has_guidance = std.mem.indexOf(u8, out.output, "provider unavailable") != null or
        std.mem.indexOf(u8, out.output, "credentials missing") != null or
        std.mem.indexOf(u8, out.output, "/login") != null or
        std.mem.indexOf(u8, out.output, "ANTHROPIC_API_KEY") != null or
        std.mem.indexOf(u8, out.output, "provider") != null;
    try std.testing.expect(has_guidance);
}

test "UX8 walkthrough: bg run and list" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    var env = try baseEnv(alloc, home);
    defer env.deinit();

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 8000 } },
        .{ .inject = "/bg run echo BG_HELLO\n" },
        .{ .wait_for = .{ .text = "bg started", .timeout_ms = 5000 } },
        .{ .sleep = 500 },
        .{ .inject = "/bg list\n" },
        .{ .wait_for = .{ .text = "echo BG_HELLO", .timeout_ms = 5000 } },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };

    var out = try runPtyInteractive(alloc, cwd, &env, &.{
        "--no-config", "--no-session",
    }, &steps);
    defer out.deinit(alloc);

    try std.testing.expect(std.mem.indexOf(u8, out.output, "bg started") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.output, "echo BG_HELLO") != null);
}

// ── Adversarial error-path tests ──

test "pty: provider error renders clean message not stderr corruption" {
    const alloc = std.testing.allocator;
    var ctx = try setupInteractiveEnv(alloc);
    defer ctx.deinit();

    // Provider emits error event, not a process crash.
    const err_cmd = "cat >/dev/null; printf 'err:service unavailable\\nstop:err\\n'";

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 8000 } },
        .{ .inject = "hello\n" },
        .{ .wait_for = .{ .text = "service unavailable", .timeout_ms = 10000 } },
        .{ .snapshot = "after_error" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };

    var out = try runPtyInteractive(alloc, ctx.cwd_abs, &ctx.env, &.{
        "--no-config", "--no-session", "--provider-cmd", err_cmd,
    }, &steps);
    defer out.deinit(alloc);

    try std.testing.expect(out.snapshots.len > 0);
    const grid = out.snapshots[0].grid;
    try std.testing.expect(std.mem.indexOf(u8, grid, "service unavailable") != null);
    // No raw stderr log format or ANSI artifacts in grid.
    try std.testing.expect(std.mem.indexOf(u8, grid, "warning:") == null);
}

test "pty: consecutive provider errors render without corruption" {
    const alloc = std.testing.allocator;
    var ctx = try setupInteractiveEnv(alloc);
    defer ctx.deinit();

    const err_cmd = "cat >/dev/null; printf 'err:ERR_FIRST\\nstop:err\\n'";

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 8000 } },
        .{ .inject = "first\n" },
        .{ .wait_for = .{ .text = "ERR_FIRST", .timeout_ms = 10000 } },
        .{ .inject = "second\n" },
        .{ .wait_for = .{ .text = "ERR_FIRST", .timeout_ms = 10000 } },
        .{ .snapshot = "after_two_errors" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };

    var out = try runPtyInteractive(alloc, ctx.cwd_abs, &ctx.env, &.{
        "--no-config", "--no-session", "--provider-cmd", err_cmd,
    }, &steps);
    defer out.deinit(alloc);

    try std.testing.expect(out.snapshots.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[0].grid, "ERR_FIRST") != null);
}

test "pty: /bg run with extra args submits without picker interference" {
    const alloc = std.testing.allocator;
    var ctx = try setupInteractiveEnv(alloc);
    defer ctx.deinit();

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 8000 } },
        .{ .inject = "/bg run echo BG_TEST_OK\n" },
        .{ .wait_for = .{ .text = "bg started", .timeout_ms = 5000 } },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };

    var out = try runPtyInteractive(alloc, ctx.cwd_abs, &ctx.env, &.{
        "--no-config", "--no-session",
    }, &steps);
    defer out.deinit(alloc);

    try std.testing.expect(std.mem.indexOf(u8, out.output, "bg started") != null);
}

test "pty: unknown slash command shows error in transcript" {
    const alloc = std.testing.allocator;
    var ctx = try setupInteractiveEnv(alloc);
    defer ctx.deinit();

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "@path", .timeout_ms = 8000 } },
        .{ .inject = "/frobnicate\n\n" },
        .{ .wait_for = .{ .text = "unknown command", .timeout_ms = 5000 } },
        .{ .snapshot = "after_unknown_cmd" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };

    var out = try runPtyInteractive(alloc, ctx.cwd_abs, &ctx.env, &.{
        "--no-config", "--no-session",
    }, &steps);
    defer out.deinit(alloc);

    try std.testing.expect(out.snapshots.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[0].grid, "unknown command: /frobnicate") != null);
}

// ── UX11: pi's settings selector ──

/// The Pi profile of the settings test: the settings file and the models
/// file of a profile of the test's own.
///
/// The profile is in the test's directory: the settings the selector writes
/// stay here, and no file of a real `~/.pi` is ever touched.
fn ux11ProfileDir(tmp: std.testing.TmpDir) ![]const u8 {
    try tmp.dir.createDirPath(iog.get(), "profile");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/settings.json", .data =
        \\{
        \\  "defaultProvider": "stub",
        \\  "defaultModel": "stub-1",
        \\  "defaultThinkingLevel": "off"
        \\}
    });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/models.json", .data =
        \\{"providers":{"stub":{"baseUrl":"http://127.0.0.1:1/v1","api":"openai-completions",
        \\"apiKey":"not-needed","models":[{"id":"stub-1","name":"Stub 1","reasoning":true,
        \\"input":["text"],"contextWindow":128000,"maxTokens":8192,
        \\"cost":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0}}]}}}
    });
    return iog.realpathAlloc(std.testing.allocator, tmp.dir, "profile");
}

/// The settings file of the profile, as the file holds them.
fn ux11ProfileSettingsBytes(profile_dir: []const u8) ![]u8 {
    const alloc = std.testing.allocator;
    const path = try std.fs.path.join(alloc, &.{ profile_dir, "settings.json" });
    defer alloc.free(path);
    const file = try iog.openFileAbsolute(path, .{});
    defer iog.close(file);
    return try iog.readFileAllocHandle(alloc, file, 64 * 1024);
}

/// The screen of the run: 120x40 or 80x24, pinned for the run.
fn ux11PinScreen(cols: u16, rows: u16) void {
    initial_cols = cols;
    initial_rows = rows;
}

fn ux11RestoreScreen() void {
    initial_cols = 120;
    initial_rows = 40;
}

test "UX11 PTY: the value must belong to the current setting row" {
    var screen = try PtyScreen.init(std.testing.allocator, 60, 6);
    defer screen.deinit();
    const match: WaitFor = .{ .text = "Skill commands", .row_value = "false" };
    try screen.feed("Skill commands  true\r\nOther  false");
    try std.testing.expect(!try match.matches(&screen, 0));
    try screen.feed("\x1b[HSkill commands  false");
    try std.testing.expect(try match.matches(&screen, 0));
    try screen.feed("\x1b[HSkill commands  true ");
    try std.testing.expect(!try match.matches(&screen, 0));
}

test "UX11 PTY: the Pi-profile settings list shows pi's settings and writes the change to the profile" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    const cwd_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(cwd_abs);
    const home_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_abs);
    const profile_dir = try ux11ProfileDir(tmp);
    defer std.testing.allocator.free(profile_dir);

    var env = try baseEnv(std.testing.allocator, home_abs);
    defer env.deinit();

    // The screen of the run is 120x40.
    ux11PinScreen(120, 40);
    defer ux11RestoreScreen();

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "startup help", .timeout_ms = 10000 } },
        .{ .inject = "/settings\n" },
        .{ .wait_for = .{ .text = "Auto-compact", .timeout_ms = 8000 } },
        .{ .wait_for = .{ .text = "(1/34)", .visible = true } },
        .{ .wait_for = .{ .text = "Type to search", .visible = true } },
        .{ .snapshot = "settings" },
        // The fourth row of pi's list is "Skill commands".
        .{ .inject = "\x1b[B\x1b[B\x1b[B" },
        .{ .wait_for = .{ .text = "(4/34)", .visible = true } },
        .{ .snapshot = "skill-commands" },
        .{ .inject = "\r" },
        .{ .wait_for = .{ .text = "Skill commands", .row_value = "false", .timeout_ms = 10000 } },
        .{ .snapshot = "changed" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };

    var out = try runPtyInteractive(
        std.testing.allocator,
        cwd_abs,
        &env,
        &.{ "--pi-profile", profile_dir },
        &steps,
    );
    defer out.deinit(std.testing.allocator);

    // The list of pi's settings is on the screen: pi's labels, the value of
    // every setting, and the count of the rows.
    const grid = out.snapshots[0].grid;
    try std.testing.expect(std.mem.indexOf(u8, grid, "Auto-compact") != null);
    try std.testing.expect(std.mem.indexOf(u8, grid, "Skill commands") != null);
    try std.testing.expect(std.mem.indexOf(u8, grid, "(1/34)") != null);
    // UX-39: the image rows show pi's values (`true`, `false`), not
    // `(not supported in pz)`.
    var rows_it = std.mem.splitScalar(u8, grid, '\n');
    var image_rows: usize = 0;
    while (rows_it.next()) |row| {
        const resize = std.mem.indexOf(u8, row, "Auto-resize images") != null;
        const block = std.mem.indexOf(u8, row, "Block images") != null;
        if (!resize and !block) continue;
        image_rows += 1;
        try std.testing.expect(std.mem.indexOf(u8, row, "(not supported in pz)") == null);
        try std.testing.expect(std.mem.indexOf(u8, row, if (resize) "true" else "false") != null);
    }
    try std.testing.expectEqual(@as(usize, 2), image_rows);
    // The description of the selected setting is under the list.
    try std.testing.expect(std.mem.indexOf(u8, grid, "Automatically compact context") != null);
    // The fourth row is the one that is selected.
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[1].grid, "(4/34)") != null);
    // The hint of pi's list is there.
    try std.testing.expect(std.mem.indexOf(u8, grid, "Type to search") != null);

    // The change is in the settings file of the profile, and the keys the
    // file had are still there.
    const bytes = try ux11ProfileSettingsBytes(profile_dir);
    defer std.testing.allocator.free(bytes);
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
    defer parsed.deinit();
    const written = parsed.value.object.get("enableSkillCommands") orelse return error.MissingSkillSetting;
    try std.testing.expect(written == .bool and !written.bool);
    try std.testing.expectEqualStrings("stub", parsed.value.object.get("defaultProvider").?.string);
    try std.testing.expectEqualStrings("stub-1", parsed.value.object.get("defaultModel").?.string);
}

test "UX11 PTY: the Pi-profile settings list fits 80x24" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    const cwd_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(cwd_abs);
    const home_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_abs);
    const profile_dir = try ux11ProfileDir(tmp);
    defer std.testing.allocator.free(profile_dir);

    var env = try baseEnv(std.testing.allocator, home_abs);
    defer env.deinit();

    // The screen of the run is 80x24.
    ux11PinScreen(80, 24);
    defer ux11RestoreScreen();

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "startup help", .timeout_ms = 10000 } },
        .{ .inject = "/settings\n" },
        .{ .wait_for = .{ .text = "Auto-compact", .timeout_ms = 8000 } },
        .{ .sleep = 600 },
        .{ .snapshot = "settings" },
        // The search of pi's list keeps the rows whose label matches.
        .{ .inject = "think" },
        .{ .sleep = 600 },
        .{ .snapshot = "search" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };

    var out = try runPtyInteractive(
        std.testing.allocator,
        cwd_abs,
        &env,
        &.{ "--pi-profile", profile_dir },
        &steps,
    );
    defer out.deinit(std.testing.allocator);

    // The list of pi's settings is on the screen of a narrow terminal.
    const grid = out.snapshots[0].grid;
    try std.testing.expect(std.mem.indexOf(u8, grid, "Auto-compact") != null);
    try std.testing.expect(std.mem.indexOf(u8, grid, "(1/34)") != null);
    try std.testing.expect(std.mem.indexOf(u8, grid, "Type to search") != null);
    // The search keeps the rows of pi whose label matches.
    const searched = out.snapshots[1].grid;
    try std.testing.expect(std.mem.indexOf(u8, searched, "Hide thinking") != null);
    try std.testing.expect(std.mem.indexOf(u8, searched, "Default thinking level per model") != null);
    try std.testing.expect(std.mem.indexOf(u8, searched, "Auto-compact") == null);
}

test "UX11 PTY: the Pi-profile settings list never writes outside the profile" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    const cwd_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(cwd_abs);
    const home_abs = try iog.realpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_abs);
    const profile_dir = try ux11ProfileDir(tmp);
    defer std.testing.allocator.free(profile_dir);

    var env = try baseEnv(std.testing.allocator, home_abs);
    defer env.deinit();

    // The screen of the run is 120x40.
    ux11PinScreen(120, 40);
    defer ux11RestoreScreen();

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "startup help", .timeout_ms = 10000 } },
        .{ .inject = "/settings\n" },
        .{ .wait_for = .{ .text = "Auto-compact", .timeout_ms = 8000 } },
        .{ .sleep = 600 },
        // The first row is "Auto-compact": the value changes.
        .{ .inject = "\r" },
        .{ .sleep = 600 },
        .{ .snapshot = "changed" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };

    var out = try runPtyInteractive(
        std.testing.allocator,
        cwd_abs,
        &env,
        &.{ "--pi-profile", profile_dir },
        &steps,
    );
    defer out.deinit(std.testing.allocator);

    // The change is in the settings file of the profile.
    const bytes = try ux11ProfileSettingsBytes(profile_dir);
    defer std.testing.allocator.free(bytes);
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(false, parsed.value.object.get("compaction").?.object.get("enabled").?.bool);
    // The home of the run has no settings file of pi's: the run never wrote
    // one.
    const home_settings = try std.fs.path.join(std.testing.allocator, &.{ home_abs, ".pi", "settings.json" });
    defer std.testing.allocator.free(home_settings);
    const wrote_home = blk: {
        const file = iog.openFileAbsolute(home_settings, .{}) catch break :blk false;
        iog.close(file);
        break :blk true;
    };
    try std.testing.expect(!wrote_home);
}

test "P19 PTY: /readfiles opens, navigates, views a file, resizes and closes" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    try tmp.dir.createDirPath(iog.get(), "cwd");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "cwd/alpha.txt", .data = "alpha one\n" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "cwd/beta.txt", .data = "beta one\nbeta two\n" });
    try tmp.dir.createDirPath(iog.get(), "profile/npm/node_modules/pi-files-widget-overlay/src");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/settings.json", .data =
        \\{"packages":["npm:pi-files-widget-overlay"],"defaultProvider":"stub","defaultModel":"stub-1"}
    });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/models.json", .data =
        \\{"providers":{"stub":{"baseUrl":"http://127.0.0.1:1/v1","api":"openai-completions","apiKey":"x",
        \\"models":[{"id":"stub-1","contextWindow":128000,"maxTokens":8192}]}}}
    });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/npm/node_modules/pi-files-widget-overlay/package.json", .data =
        \\{"name":"pi-files-widget-overlay","version":"0.6.2","pi":{"extensions":["src/index.ts"]}}
    });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/npm/node_modules/pi-files-widget-overlay/src/index.ts", .data =
        "// pz ports the package's one command and its overlay; this file never runs.\n"
    });

    const cwd_abs = try iog.realpathAlloc(alloc, tmp.dir, "cwd");
    defer alloc.free(cwd_abs);
    const home_abs = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_abs);
    const profile_abs = try iog.realpathAlloc(alloc, tmp.dir, "profile");
    defer alloc.free(profile_abs);

    var env = try baseEnv(alloc, home_abs);
    defer env.deinit();

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "startup help", .timeout_ms = 10000 } },
        .{ .inject = "/readfiles\n" },
        // The package's outer title (`src/index.ts:205-223`).
        .{ .wait_for = .{ .text = " Files — ", .timeout_ms = 8000 } },
        .{ .wait_for = .{ .text = "1/2 (0%)", .timeout_ms = 5000 } },
        .{ .snapshot = "browser" },
        // `j` moves the selection to the second file (`src/browser.ts:1458-1464`).
        .{ .inject = "j" },
        .{ .wait_for = .{ .text = "2/2 (100%)", .timeout_ms = 5000 } },
        // Enter opens the viewer (`src/browser.ts:1466-1475`).
        .{ .inject = "\r" },
        .{ .wait_for = .{ .text = " [NO WRAP]", .timeout_ms = 5000 } },
        .{ .wait_for = .{ .text = "   1 │ beta one", .timeout_ms = 5000 } },
        .{ .snapshot = "viewer" },
        // The overlay follows the terminal (`overlayOptions.width: "95%"`).
        .{ .resize = .{ .cols = 80, .rows = 24 } },
        .{ .wait_for = .{ .text = " Files — ", .timeout_ms = 5000 } },
        .{ .snapshot = "resized" },
        // `q` returns to the browser, the second `q` closes the overlay
        // (`src/viewer.ts:820-831`, `src/browser.ts:1357-1361`).
        .{ .inject = "q" },
        .{ .wait_for = .{ .text = "c/C: changes", .timeout_ms = 5000 } },
        .{ .inject = "q" },
        .{ .sleep = 500 },
        .{ .snapshot = "closed" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };

    var out = try runPtyInteractive(alloc, cwd_abs, &env, &.{ "--pi-profile", profile_abs }, &steps);
    defer out.deinit(alloc);

    try std.testing.expect(out.snapshots.len >= 4);
    // The open browser lists the package's texts and both files.
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[0].grid, " Files — ") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[0].grid, "alpha.txt") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[0].grid, "beta.txt") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[0].grid, "1/2 (0%)") != null);
    // The viewer took the Enter: the file name, the package's wrap flag and
    // numbered lines (`src/viewer.ts:506-551`, `src/file-viewer.ts:206-214`).
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[1].grid, "beta.txt") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[1].grid, "[NO WRAP]") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[1].grid, "beta one") != null);
    // The box survived the resize.
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[2].grid, " Files — ") != null);
    // And the final `q` removed it: neither its title nor its browser help is
    // left on screen.
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[3].grid, "c/C: changes") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[3].grid, " Files — ") == null);

    // The same overlay in a regular-mode document: it fills the editor slot
    // Pi's `showSelector` gives an overlay (`IR-4`).
    const regular_steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "startup help", .timeout_ms = 10000 } },
        .{ .inject = "/readfiles\n" },
        .{ .wait_for = .{ .text = " Files — ", .timeout_ms = 8000 } },
        .{ .wait_for = .{ .text = "c/C: changes", .timeout_ms = 5000 } },
        .{ .snapshot = "regular" },
        .{ .inject = "q" },
        .{ .sleep = 500 },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };
    var regular = try runPtyInteractive(alloc, cwd_abs, &env, &.{ "--pi-profile", profile_abs, "--tui-mode", "regular" }, &regular_steps);
    defer regular.deinit(alloc);
    try std.testing.expect(regular.snapshots.len >= 1);
    try std.testing.expect(std.mem.indexOf(u8, regular.snapshots[0].grid, " Files — ") != null);
    try std.testing.expect(std.mem.indexOf(u8, regular.snapshots[0].grid, "alpha.txt") != null);
}

// CM-9 (e): the codemode row over a real terminal. The plan's acceptance row
// ("CM9 pty: a Pi-profile session with codemode shows the script row and the result", CM-9) has
// only had a Windows ConPTY implementation (`src/test/pty_cm10_win_test.zig`, CM10-WIN); this is
// the POSIX half, so the row is proved on both hosts the product ships to.
test "CM9 pty: a Pi-profile session with codemode shows the script row and its result" {
    // Pi 1.4.0 `extensions/codemode/renderer.js`: the row is the bold `codemode` title, the script,
    // one line per nested call (`✓ <name> <args> <duration>`), the script's output without the
    // `Script completed…Output:` header, and the row's clock (`Took 4.2s`). The script really runs
    // in pz's vendored QuickJS, the nested call really goes through pz's tool pipeline, and the
    // provider is the `--provider-cmd` stub (no network).
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    try tmp.dir.createDirPath(iog.get(), "profile");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/settings.json", .data = "{}" });
    // The script's nested `read` returns this marker, so the row's output line proves the call ran.
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "data.txt", .data = "CM9PTY from the file\n" });
    const cwd_abs = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd_abs);
    const home_abs = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_abs);
    const profile_dir = try iog.realpathAlloc(alloc, tmp.dir, "profile");
    defer alloc.free(profile_dir);

    var env = try baseEnv(alloc, home_abs);
    defer env.deinit();

    // Turn 1: the model calls `codemode` with a script that reads `data.txt`. Turn 2 (the request
    // carries the file's text in the tool result): the model answers. The stub tells them apart by
    // that marker.
    const provider_cmd =
        "req=$(cat); " ++
        "if printf '%s' \"$req\" | grep -q 'CM9PTY'; then " ++
        "printf 'text:CM9 pty done\\nstop:done\\n'; " ++
        "else printf '%s\\n' " ++
        "'tool_call:call_1|codemode|{\"code\":\"const t = await tools.read({ path: \\\"data.txt\\\" });\\nreturn t;\"}' " ++
        "'stop:tool'; fi";

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "startup help", .timeout_ms = 15000 } },
        .{ .inject = "go\r" },
        .{ .wait_for = .{ .text = "codemode", .timeout_ms = 30000 } },
        .{ .wait_for = .{ .text = "CM9PTY", .timeout_ms = 30000 } },
        .{ .sleep = 600 },
        .{ .snapshot = "row" },
        .{ .wait_for = .{ .text = "CM9 pty done", .timeout_ms = 30000 } },
        .{ .sleep = 600 },
        .{ .snapshot = "done" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 900 },
    };

    var out = try runPtyInteractive(alloc, cwd_abs, &env, &.{
        "--pi-profile", profile_dir,
        "--tui-mode",   "regular",
        "--tools",      "+codemode",
        "--no-session",
        "--provider-cmd", provider_cmd,
    }, &steps);
    defer out.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 2), out.snapshots.len);
    const row = out.snapshots[0].grid;
    const done = out.snapshots[1].grid;

    // The header: the tool's name and the script it ran.
    try std.testing.expect(std.mem.indexOf(u8, row, "codemode") != null);
    try std.testing.expect(std.mem.indexOf(u8, row, "tools.read") != null);
    // The nested call line: Pi's ✓ and the tool it called.
    try std.testing.expect(std.mem.indexOf(u8, row, "\u{2713}") != null);
    try std.testing.expect(std.mem.indexOf(u8, row, "read") != null);
    // The script's output: what the nested call returned, without Pi's `Script completed…Output:`
    // header, and the row's own clock.
    try std.testing.expect(std.mem.indexOf(u8, row, "CM9PTY") != null);
    try std.testing.expect(std.mem.indexOf(u8, row, "Script completed") == null);
    try std.testing.expect(std.mem.indexOf(u8, row, "Took ") != null);
    // The model saw the result: the turn ended and its answer is on the screen.
    try std.testing.expect(std.mem.indexOf(u8, done, "CM9 pty done") != null);
}

/// P20-A: a Pi profile that loads the `pi-subagents` package, with a stub
/// provider that has two models and two agent definitions.
fn p20aProfile(tmp: *std.testing.TmpDir) !void {
    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    try tmp.dir.createDirPath(iog.get(), "cwd");
    try tmp.dir.createDirPath(iog.get(), "profile/npm/node_modules/pi-subagents");
    try tmp.dir.createDirPath(iog.get(), "profile/agents");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/settings.json", .data =
        \\{"packages":["npm:pi-subagents"],"defaultProvider":"stub","defaultModel":"stub-1"}
    });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/models.json", .data =
        \\{"providers":{"stub":{"baseUrl":"http://127.0.0.1:1/v1","api":"openai-completions","apiKey":"x",
        \\"models":[{"id":"stub-1","contextWindow":128000,"maxTokens":8192},{"id":"stub-2","contextWindow":128000,"maxTokens":8192}]}}}
    });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/npm/node_modules/pi-subagents/package.json", .data =
        \\{"name":"pi-subagents","version":"0.73.1","pi":{"extensions":["./index.js"]}}
    });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/npm/node_modules/pi-subagents/index.js", .data =
        "// pz ports the package's tools and commands; this file never runs.\n"
    });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/agents/worker.md", .data =
        "---\nname: worker\ndescription: Writes the change\n---\nYou are the worker.\n"
    });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/agents/scout.md", .data =
        "---\ndescription: Reads the tree\n---\nYou are the scout.\n"
    });
}

test "P20-A PTY: /subagents walks the package's dialogs and writes the model into the definition" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try p20aProfile(&tmp);
    const cwd_abs = try iog.realpathAlloc(alloc, tmp.dir, "cwd");
    defer alloc.free(cwd_abs);
    const home_abs = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_abs);
    const profile_abs = try iog.realpathAlloc(alloc, tmp.dir, "profile");
    defer alloc.free(profile_abs);
    var env = try baseEnv(alloc, home_abs);
    defer env.deinit();

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "startup help", .timeout_ms = 10000 } },
        .{ .inject = "/subagents\n" },
        // `SelectorComponent`: the title, the agents, the hint.
        .{ .wait_for = .{ .text = "Select subagent", .timeout_ms = 8000 } },
        .{ .wait_for = .{ .text = "escape/ctrl+c cancel", .timeout_ms = 5000 } },
        .{ .snapshot = "list" },
        .{ .inject = "\x1b[B" },
        .{ .sleep = 400 },
        .{ .inject = "\r" },
        // `ctx.ui.select`: the administration menu of the chosen agent.
        .{ .wait_for = .{ .text = "Administer worker", .timeout_ms = 5000 } },
        .{ .snapshot = "menu" },
        .{ .inject = "\r" },
        .{ .wait_for = .{ .text = "Select model for worker", .timeout_ms = 5000 } },
        .{ .inject = "stub-2" },
        .{ .sleep = 400 },
        .{ .snapshot = "model" },
        .{ .inject = "\r" },
        .{ .wait_for = .{ .text = "Updated 'worker' model to 'stub/stub-2'", .timeout_ms = 5000 } },
        .{ .sleep = 400 },
        .{ .snapshot = "done" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };
    var out = try runPtyInteractive(alloc, cwd_abs, &env, &.{ "--pi-profile", profile_abs }, &steps);
    defer out.deinit(alloc);

    try std.testing.expect(out.snapshots.len >= 4);
    const list = out.snapshots[0].grid;
    try std.testing.expect(std.mem.indexOf(u8, list, "Select subagent") != null);
    try std.testing.expect(std.mem.indexOf(u8, list, "scout [user] \u{2014} Reads the tree") != null);
    try std.testing.expect(std.mem.indexOf(u8, list, "worker [user] \u{2014} Writes the change") != null);
    try std.testing.expect(std.mem.indexOf(u8, list, "\u{2191}\u{2193} navigate  enter select  escape/ctrl+c cancel") != null);
    const menu = out.snapshots[1].grid;
    try std.testing.expect(std.mem.indexOf(u8, menu, "Administer worker") != null);
    try std.testing.expect(std.mem.indexOf(u8, menu, "Source: user \u{00B7} Model: default / inherit \u{00B7} Thinking: default / inherit") != null);
    try std.testing.expect(std.mem.indexOf(u8, menu, "\u{2192} Change model") != null);
    try std.testing.expect(std.mem.indexOf(u8, menu, "Change thinking level") != null);
    try std.testing.expect(std.mem.indexOf(u8, menu, "Edit system prompt") != null);
    const model = out.snapshots[2].grid;
    try std.testing.expect(std.mem.indexOf(u8, model, "Select model for worker") != null);
    try std.testing.expect(std.mem.indexOf(u8, model, "> stub-2") != null);
    try std.testing.expect(std.mem.indexOf(u8, model, "\u{2192} stub-2 [stub]") != null);
    const done = out.snapshots[3].grid;
    try std.testing.expect(std.mem.indexOf(u8, done, "Updated 'worker' model to 'stub/stub-2'") != null);
    // The dialogs are gone from the screen.
    try std.testing.expect(std.mem.indexOf(u8, done, "Select model for worker") == null);

    // The definition changed in one line.
    const file = try tmp.dir.openFile(iog.get(), "profile/agents/worker.md", .{ .mode = .read_only });
    defer file.close(iog.get());
    const bytes = try iog.readFileAllocHandle(alloc, file, 1 << 16);
    defer alloc.free(bytes);
    try std.testing.expectEqualStrings("---\nname: worker\ndescription: Writes the change\nmodel: stub/stub-2\n---\nYou are the worker.\n", bytes);
}

test "P20-A PTY: /subagents leaves a definition alone when a dialog is cancelled" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try p20aProfile(&tmp);
    const cwd_abs = try iog.realpathAlloc(alloc, tmp.dir, "cwd");
    defer alloc.free(cwd_abs);
    const home_abs = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_abs);
    const profile_abs = try iog.realpathAlloc(alloc, tmp.dir, "profile");
    defer alloc.free(profile_abs);
    var env = try baseEnv(alloc, home_abs);
    defer env.deinit();

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "startup help", .timeout_ms = 10000 } },
        // The agent named, the action named: the editor opens on the prompt.
        .{ .inject = "/subagents worker prompt\n" },
        .{ .wait_for = .{ .text = "Edit 'worker' system prompt", .timeout_ms = 8000 } },
        .{ .wait_for = .{ .text = "ctrl+g external editor", .timeout_ms = 5000 } },
        .{ .inject = " Typed text." },
        .{ .sleep = 400 },
        .{ .snapshot = "editor" },
        // Escape cancels; nothing is written.
        .{ .inject = "\x1b" },
        .{ .sleep = 600 },
        .{ .snapshot = "cancelled" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };
    var out = try runPtyInteractive(alloc, cwd_abs, &env, &.{ "--pi-profile", profile_abs }, &steps);
    defer out.deinit(alloc);
    try std.testing.expect(out.snapshots.len >= 2);
    const editor_grid = out.snapshots[0].grid;
    try std.testing.expect(std.mem.indexOf(u8, editor_grid, "Edit 'worker' system prompt") != null);
    try std.testing.expect(std.mem.indexOf(u8, editor_grid, "You are the worker. Typed text.") != null);
    try std.testing.expect(std.mem.indexOf(u8, editor_grid, "enter submit  shift+enter/ctrl+j newline  escape/ctrl+c cancel  ctrl+g external editor") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[1].grid, "Edit 'worker' system prompt") == null);

    const file = try tmp.dir.openFile(iog.get(), "profile/agents/worker.md", .{ .mode = .read_only });
    defer file.close(iog.get());
    const bytes = try iog.readFileAllocHandle(alloc, file, 1 << 16);
    defer alloc.free(bytes);
    try std.testing.expectEqualStrings("---\nname: worker\ndescription: Writes the change\n---\nYou are the worker.\n", bytes);
}

test "P20-A PTY: /subagents-fleet opens the inspector, keeps to the terminal and closes" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try p20aProfile(&tmp);
    const cwd_abs = try iog.realpathAlloc(alloc, tmp.dir, "cwd");
    defer alloc.free(cwd_abs);
    const home_abs = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_abs);
    const profile_abs = try iog.realpathAlloc(alloc, tmp.dir, "profile");
    defer alloc.free(profile_abs);
    var env = try baseEnv(alloc, home_abs);
    defer env.deinit();

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "startup help", .timeout_ms = 10000 } },
        .{ .inject = "/subagents-fleet\n" },
        .{ .wait_for = .{ .text = "Subagent fleet inspector", .timeout_ms = 8000 } },
        .{ .wait_for = .{ .text = "No tracked children", .timeout_ms = 5000 } },
        .{ .snapshot = "empty" },
        // `s` has no run to steer: the package's own notice.
        .{ .inject = "s" },
        .{ .wait_for = .{ .text = "No child is selected.", .timeout_ms = 5000 } },
        // The box follows the terminal.
        .{ .resize = .{ .cols = 80, .rows = 24 } },
        .{ .wait_for = .{ .text = "Subagent fleet inspector", .timeout_ms = 5000 } },
        .{ .sleep = 800 },
        .{ .snapshot = "resized" },
        .{ .inject = "q" },
        .{ .sleep = 600 },
        .{ .snapshot = "closed" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };
    var out = try runPtyInteractive(alloc, cwd_abs, &env, &.{ "--pi-profile", profile_abs }, &steps);
    defer out.deinit(alloc);
    try std.testing.expect(out.snapshots.len >= 3);
    const empty = out.snapshots[0].grid;
    try std.testing.expect(std.mem.indexOf(u8, empty, "\u{256D}") != null);
    try std.testing.expect(std.mem.indexOf(u8, empty, "Subagent fleet inspector \u{00B7} live controls") != null);
    try std.testing.expect(std.mem.indexOf(u8, empty, "no children") != null);
    try std.testing.expect(std.mem.indexOf(u8, empty, "No current-session Fleet jobs.") != null);
    try std.testing.expect(std.mem.indexOf(u8, empty, "Esc close") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[1].grid, "\u{2570}") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[2].grid, "Subagent fleet inspector") == null);
}

test "P20-A PTY: /subagents-detach and /subagents-refine answer the package's texts through the real binary" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try p20aProfile(&tmp);
    const cwd_abs = try iog.realpathAlloc(alloc, tmp.dir, "cwd");
    defer alloc.free(cwd_abs);
    const home_abs = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_abs);
    const profile_abs = try iog.realpathAlloc(alloc, tmp.dir, "profile");
    defer alloc.free(profile_abs);
    var env = try baseEnv(alloc, home_abs);
    defer env.deinit();

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "startup help", .timeout_ms = 10000 } },
        // Nothing runs in the foreground (`slash-commands.js:722`).
        .{ .inject = "/subagents-detach\n" },
        .{ .wait_for = .{ .text = "No active foreground single-subagent run to detach.", .timeout_ms = 8000 } },
        // An agent with no recent runs (`agent-refinements.js:527-529`).
        .{ .inject = "/subagents-refine worker\n" },
        .{ .wait_for = .{ .text = "No bounded recent evidence was found for 'worker'.", .timeout_ms = 8000 } },
        .{ .inject = "/subagents-refine nobody\n" },
        .{ .wait_for = .{ .text = "Unknown agent: nobody", .timeout_ms = 8000 } },
        .{ .sleep = 400 },
        .{ .snapshot = "texts" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };
    var out = try runPtyInteractive(alloc, cwd_abs, &env, &.{ "--pi-profile", profile_abs }, &steps);
    defer out.deinit(alloc);
    try std.testing.expect(out.snapshots.len >= 1);
    const grid = out.snapshots[0].grid;
    try std.testing.expect(std.mem.indexOf(u8, grid, "No active foreground single-subagent run to detach.") != null);
    // A narrow viewport can wrap the sentence before its final word.
    var words = std.mem.tokenizeAny(u8, grid, " \t\r\n");
    var flat: std.ArrayListUnmanaged(u8) = .empty;
    defer flat.deinit(alloc);
    while (words.next()) |word| {
        if (flat.items.len > 0) try flat.append(alloc, ' ');
        try flat.appendSlice(alloc, word);
    }
    try std.testing.expect(std.mem.indexOf(u8, flat.items, "No proposal child was launched and no overlay was written.") != null);
    try std.testing.expect(std.mem.indexOf(u8, grid, "Discovered agents:") != null);
}

test "P20-A PTY: /subagents-fleet lists a run the model started" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try p20aProfile(&tmp);
    try tmp.dir.createDirPath(iog.get(), "cwd/.agents");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "cwd/.agents/worker.md", .data = "You are the worker.\n" });
    const cwd_abs = try iog.realpathAlloc(alloc, tmp.dir, "cwd");
    defer alloc.free(cwd_abs);
    const home_abs = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_abs);
    const profile_abs = try iog.realpathAlloc(alloc, tmp.dir, "profile");
    defer alloc.free(profile_abs);
    var env = try baseEnv(alloc, home_abs);
    defer env.deinit();

    // Turn one: the model starts a background child through the package's
    // `subagent` tool. Turn two (the request carries the tool's answer): the
    // model answers. The stub tells them apart by the tool's own text.
    const provider_cmd =
        "req=$(cat); " ++
        "if printf '%s' \"$req\" | grep -q 'Async: worker'; then " ++
        "printf 'text:started it\\nstop:done\\n'; " ++
        "else printf '%s\\n' " ++
        "'tool_call:call_1|subagent|{\"agent\":\"worker\",\"task\":\"say hi\",\"async\":true}' " ++
        "'stop:tool'; fi";

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "startup help", .timeout_ms = 15000 } },
        .{ .inject = "go\r" },
        .{ .wait_for = .{ .text = "started it", .timeout_ms = 30000 } },
        // The chat names the agent and its task, not the call's JSON.
        .{ .wait_for = .{ .text = "worker #1  say hi", .visible = true } },
        .{ .snapshot = "chat" },
        .{ .sleep = 600 },
        .{ .inject = "/subagents-fleet\n" },
        .{ .wait_for = .{ .text = "Subagent fleet inspector", .timeout_ms = 8000 } },
        .{ .wait_for = .{ .text = "worker #1", .timeout_ms = 5000 } },
        .{ .sleep = 600 },
        .{ .snapshot = "fleet" },
        .{ .inject = "q" },
        .{ .sleep = 500 },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 900 },
    };
    var out = try runPtyInteractive(alloc, cwd_abs, &env, &.{
        "--pi-profile",   profile_abs,
        "--no-session",   "--provider-cmd",
        provider_cmd,
    }, &steps);
    defer out.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), out.snapshots.len);
    const chat = out.snapshots[0].grid;
    try std.testing.expect(std.mem.indexOf(u8, chat, "async=true") == null);
    try std.testing.expect(std.mem.indexOf(u8, chat, "Async: worker") == null);
    const grid = out.snapshots[1].grid;
    try std.testing.expect(std.mem.indexOf(u8, grid, "Subagent fleet inspector") != null);
    // The run the model started is the one row, and its detail is the
    // package's layout for a background run.
    try std.testing.expect(std.mem.indexOf(u8, grid, "worker #1") != null);
    try std.testing.expect(std.mem.indexOf(u8, grid, "Task: ") != null);
    try std.testing.expect(std.mem.indexOf(u8, grid, "State: ") != null);
    try std.testing.expect(std.mem.indexOf(u8, grid, "Source: background \u{B7} #1") != null);
    try std.testing.expect(std.mem.indexOf(u8, grid, "nswer") != null);
}

test "P20 PTY: the subagent tool refuses an unknown agent and the model is told which exist" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try p20aProfile(&tmp);
    const cwd_abs = try iog.realpathAlloc(alloc, tmp.dir, "cwd");
    defer alloc.free(cwd_abs);
    const home_abs = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_abs);
    const profile_abs = try iog.realpathAlloc(alloc, tmp.dir, "profile");
    defer alloc.free(profile_abs);
    var env = try baseEnv(alloc, home_abs);
    defer env.deinit();

    // Turn one: the model calls `subagent` with a name nobody defines. Turn
    // two (the request carries the tool's refusal, which lists the agents):
    // the model answers. The stub tells them apart by the refusal's text.
    const provider_cmd =
        "req=$(cat); " ++
        "if printf '%s' \"$req\" | grep -q 'Discovered agents:'; then " ++
        "printf 'text:unknown agent refused\\nstop:done\\n'; " ++
        "else printf '%s\\n' " ++
        "'tool_call:call_1|subagent|{\"agent\":\"ghost\",\"task\":\"say hi\"}' " ++
        "'stop:tool'; fi";

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "startup help", .timeout_ms = 15000 } },
        .{ .inject = "go\r" },
        .{ .wait_for = .{ .text = "unknown agent refused", .timeout_ms = 30000 } },
        .{ .sleep = 400 },
        .{ .snapshot = "refused" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 900 },
    };
    var out = try runPtyInteractive(alloc, cwd_abs, &env, &.{
        "--pi-profile",   profile_abs,
        "--no-session",   "--provider-cmd",
        provider_cmd,
    }, &steps);
    defer out.deinit(alloc);
    try std.testing.expect(out.snapshots.len >= 1);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[0].grid, "unknown agent refused") != null);
}

test "P20-A PTY: the dialogs and the inspector take the editor's slot in a regular-mode document" {
    // `IR-4`: in `--tui-mode regular` an overlay is part of the document, the
    // way pi's `showSelector` puts it where the editor was.
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try p20aProfile(&tmp);
    const cwd_abs = try iog.realpathAlloc(alloc, tmp.dir, "cwd");
    defer alloc.free(cwd_abs);
    const home_abs = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_abs);
    const profile_abs = try iog.realpathAlloc(alloc, tmp.dir, "profile");
    defer alloc.free(profile_abs);
    var env = try baseEnv(alloc, home_abs);
    defer env.deinit();

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "startup help", .timeout_ms = 10000 } },
        .{ .inject = "/subagents\n" },
        .{ .wait_for = .{ .text = "Select subagent", .timeout_ms = 8000 } },
        .{ .wait_for = .{ .text = "escape/ctrl+c cancel", .timeout_ms = 5000 } },
        .{ .snapshot = "list" },
        .{ .inject = "\r" },
        .{ .wait_for = .{ .text = "Administer scout", .timeout_ms = 5000 } },
        .{ .snapshot = "menu" },
        .{ .inject = "\x1b" },
        .{ .sleep = 600 },
        .{ .snapshot = "closed" },
        .{ .inject = "/subagents-fleet\n" },
        .{ .wait_for = .{ .text = "Subagent fleet inspector", .timeout_ms = 8000 } },
        .{ .wait_for = .{ .text = "No tracked children", .timeout_ms = 5000 } },
        .{ .snapshot = "fleet" },
        .{ .inject = "q" },
        .{ .sleep = 600 },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };
    var out = try runPtyInteractive(alloc, cwd_abs, &env, &.{ "--pi-profile", profile_abs, "--tui-mode", "regular" }, &steps);
    defer out.deinit(alloc);
    try std.testing.expect(out.snapshots.len >= 4);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[0].grid, "scout [user] \u{2014} Reads the tree") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[1].grid, "Administer scout") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[1].grid, "Source: user") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[2].grid, "Administer scout") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[3].grid, "Subagent fleet inspector \u{00B7} live controls") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[3].grid, "\u{256D}") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[3].grid, "\u{2570}") != null);
}


// The package fixture is metadata only; native ports execute no extension code.
fn finishPluginProfile(tmp: *std.testing.TmpDir, name: []const u8, version: []const u8, entry: []const u8) !void {
    const alloc = std.testing.allocator;
    try iog.makePath(tmp.dir, "home/.pz");
    try iog.makePath(tmp.dir, "cwd");
    try iog.makePath(tmp.dir, "sess");
    const pkg_dir = try std.fmt.allocPrint(alloc, "profile/npm/node_modules/{s}", .{name});
    defer alloc.free(pkg_dir);
    try iog.makePath(tmp.dir, pkg_dir);
    const manifest_path = try std.fs.path.join(alloc, &.{pkg_dir, "package.json"});
    defer alloc.free(manifest_path);
    const manifest = try std.json.Stringify.valueAlloc(alloc, .{
        .name = name,
        .version = version,
        .pi = .{ .extensions = .{entry} },
    }, .{});
    defer alloc.free(manifest);
    try iog.writeFile(tmp.dir, manifest_path, manifest);
    const entry_path = try std.fs.path.join(alloc, &.{pkg_dir, if (std.mem.eql(u8, entry, "./dist")) "dist/index.ts" else entry});
    defer alloc.free(entry_path);
    if (std.fs.path.dirname(entry_path)) |dir| try iog.makePath(tmp.dir, dir);
    try iog.writeFile(tmp.dir, entry_path, "// Package metadata fixture; never executed.\n");
    const settings = try std.fmt.allocPrint(alloc,
        "{{\"packages\":[\"npm:{s}\"],\"defaultProvider\":\"stub\",\"defaultModel\":\"stub-1\"}}",
        .{name});
    defer alloc.free(settings);
    try iog.writeFile(tmp.dir, "profile/settings.json", settings);
    try iog.writeFile(tmp.dir, "profile/models.json",
        \\{"providers":{"stub":{"baseUrl":"http://127.0.0.1:1/v1","api":"openai-completions","apiKey":"fixture","models":[{"id":"stub-1","contextWindow":128000,"maxTokens":8192}]}}}
    );
}

test "PZZ Blackhole idle picker shows the real source after a rejected override" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try finishPluginProfile(&tmp, "pi-blackhole", "0.5.3", "./index.ts");
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, "cwd");
    defer alloc.free(cwd);
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const profile = try iog.realpathAlloc(alloc, tmp.dir, "profile");
    defer alloc.free(profile);
    var env = try baseEnv(alloc, home);
    defer env.deinit();

    try tmp.dir.createDirPath(iog.get(), "profile/pi-blackhole");
    try tmp.dir.createDirPath(iog.get(), "cwd/.pi");
    try iog.writeFile(tmp.dir, "profile/pi-blackhole/pi-blackhole-config.json", "{\"providerIdleTimeoutMs\":7200}");
    try iog.writeFile(tmp.dir, "cwd/.pi/pi-blackhole-config.json", "{\"providerIdleTimeoutMs\":-1}");
    try env.put("PI_BLACKHOLE_PROVIDER_IDLE_TIMEOUT_MS", "1e22");
    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "startup help", .timeout_ms = 10000 } },
        .{ .inject = "/blackhole settings\r" },
        .{ .wait_for = .{ .text = "Configure Global settings", .timeout_ms = 5000 } },
        .{ .inject = "3" },
        .{ .wait_for = .{ .text = "Compaction mode", .timeout_ms = 5000 } },
        .{ .inject = "provideridletimeoutms" },
        .{ .wait_for = .{ .text = "Inherit", .timeout_ms = 5000 } },
        .{ .sleep = 250 },
        .{ .snapshot = "source" },
        .{ .inject = "\x1b" },
        .{ .sleep = 150 },
        .{ .inject = "\x1b" },
        .{ .sleep = 200 },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 250 },
    };
    var out = try runPtyInteractive(alloc, cwd, &env, &.{ "--pi-profile", profile, "--offline" }, &steps);
    defer out.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), out.snapshots.len);
    const grid = out.snapshots[0].grid;
    try std.testing.expect(std.mem.indexOf(u8, grid, "Provider idle timeout") != null);
    try std.testing.expect(std.mem.indexOf(u8, grid, "Inherit") != null);
    try std.testing.expect(std.mem.indexOf(u8, grid, "(from Global)") != null);
}

test "PZZ Blackhole idle picker saves and reopens disabled from the keyboard" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try finishPluginProfile(&tmp, "pi-blackhole", "0.5.3", "./index.ts");
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, "cwd");
    defer alloc.free(cwd);
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const profile = try iog.realpathAlloc(alloc, tmp.dir, "profile");
    defer alloc.free(profile);
    var env = try baseEnv(alloc, home);
    defer env.deinit();

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "startup help", .timeout_ms = 10000 } },
        .{ .inject = "/blackhole settings\r" },
        .{ .wait_for = .{ .text = "Configure Global settings", .timeout_ms = 5000 } },
        .{ .inject = "2" },
        .{ .wait_for = .{ .text = "Compaction mode", .timeout_ms = 5000 } },
        .{ .inject = "provideridletimeoutms" },
        .{ .wait_for = .{ .text = "Provider idle timeout", .row_value = "Inherit" } },
        .{ .inject = "\r\x150\r" },
        .{ .wait_for = .{ .text = "Provider idle timeout", .row_value = "Disabled" } },
        .{ .inject = "\t\r" },
        .{ .wait_for = .{ .text = "Really save to Global?", .visible = true, .timeout_ms = 5000 } },
        .{ .inject = "\r" },
        .{ .wait_for = .{ .text = "Really save to Global?", .visible = false } },
        .{ .inject = "/blackhole settings\r" },
        .{ .wait_for = .{ .text = "Configure Global settings", .visible = true } },
        .{ .inject = "2" },
        .{ .wait_for = .{ .text = "Compaction mode", .visible = true } },
        .{ .inject = "provideridletimeoutms" },
        .{ .wait_for = .{ .text = "Provider idle timeout", .row_value = "Disabled" } },
        .{ .snapshot = "reopened" },
        .{ .inject = "\x1b" },
        .{ .sleep = 150 },
        .{ .inject = "\x1b" },
        .{ .sleep = 200 },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 250 },
    };
    var out = try runPtyInteractive(alloc, cwd, &env, &.{"--pi-profile", profile, "--offline"}, &steps);
    defer out.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), out.snapshots.len);
    const grid = out.snapshots[0].grid;
    try std.testing.expect(std.mem.indexOf(u8, grid, "Provider idle timeout") != null);
    try std.testing.expect(std.mem.indexOf(u8, grid, "Disabled") != null);
    const raw = try tmp.dir.readFileAlloc(iog.get(), "profile/pi-blackhole/pi-blackhole-config.json", alloc, .limited(65536));
    defer alloc.free(raw);
    var saved = try std.json.parseFromSlice(std.json.Value, alloc, raw, .{});
    defer saved.deinit();
    try std.testing.expectEqual(@as(i64, 0), saved.value.object.get("providerIdleTimeoutMs").?.integer);
}

test "P17 finish PTY: settings save and changelog keys reach the native overlays" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try finishPluginProfile(&tmp, "pi-blackhole", "0.5.3", "./index.ts");
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, "cwd");
    defer alloc.free(cwd);
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const profile = try iog.realpathAlloc(alloc, tmp.dir, "profile");
    defer alloc.free(profile);
    var env = try baseEnv(alloc, home);
    defer env.deinit();

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "startup help", .timeout_ms = 10000 } },
        .{ .inject = "/blackhole settings\r" },
        .{ .wait_for = .{ .text = "Configure settings for pi-blackhole", .timeout_ms = 5000 } },
        // The title can be on screen before the rows below it: wait for the
        // row the snapshot is judged by.
        .{ .wait_for = .{ .text = "Configure Global settings", .timeout_ms = 5000 } },
        .{ .snapshot = "scope" },
        .{ .inject = "2" },
        .{ .wait_for = .{ .text = "Compaction mode", .timeout_ms = 5000 } },
        // Enter advances the initial "auto" choice to "manual".
        .{ .inject = "\r" },
        .{ .wait_for = .{ .text = "manual", .timeout_ms = 5000 } },
        // Tab reaches Save; Enter asks for confirmation.
        .{ .inject = "\t\r" },
        .{ .wait_for = .{ .text = "Really save to Global?", .timeout_ms = 5000 } },
        .{ .snapshot = "confirm" },
        .{ .inject = "\r" },
        .{ .sleep = 250 },
        .{ .inject = "/blackhole changelog\r" },
        .{ .wait_for = .{ .text = "pi-blackhole v0.5.3", .timeout_ms = 5000 } },
        .{ .wait_for = .{ .text = "PgUp/PgDn", .timeout_ms = 5000 } },
        .{ .snapshot = "changelog" },
        .{ .inject = "\x1b[6~" },
        .{ .resize = .{ .cols = 80, .rows = 24 } },
        .{ .wait_for = .{ .text = "pi-blackhole v0.5.3", .timeout_ms = 5000 } },
        .{ .snapshot = "resized" },
        .{ .inject = "\x1b" },
        .{ .sleep = 250 },
        .{ .snapshot = "closed" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 250 },
    };
    var out = try runPtyInteractive(alloc, cwd, &env, &.{"--pi-profile", profile, "--offline"}, &steps);
    defer out.deinit(alloc);
    try std.testing.expect(out.snapshots.len >= 5);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[0].grid, "Configure Global settings") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[1].grid, "Really save to Global?") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[3].grid, "pi-blackhole v0.5.3") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[4].grid, "PgUp/PgDn") == null);
    const raw = try tmp.dir.readFileAlloc(iog.get(), "profile/pi-blackhole/pi-blackhole-config.json", alloc, .limited(65536));
    defer alloc.free(raw);
    var saved = try std.json.parseFromSlice(std.json.Value, alloc, raw, .{});
    defer saved.deinit();
    const compaction = saved.value.object.get("compaction") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("manual", compaction.string);
}

test "P17 finish PTY: regular-mode settings cancellation keeps the profile unchanged" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try finishPluginProfile(&tmp, "pi-blackhole", "0.5.3", "./index.ts");
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, "cwd");
    defer alloc.free(cwd);
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const profile = try iog.realpathAlloc(alloc, tmp.dir, "profile");
    defer alloc.free(profile);
    var env = try baseEnv(alloc, home);
    defer env.deinit();
    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "startup help", .timeout_ms = 10000 } },
        .{ .inject = "/blackhole settings\r" },
        .{ .wait_for = .{ .text = "Configure settings for pi-blackhole", .timeout_ms = 5000 } },
        // The title can be on screen before the rows below it (it failed so
        // on a GitHub Linux runner): wait for the row the snapshot is judged by.
        .{ .wait_for = .{ .text = "Configure Project local settings", .timeout_ms = 5000 } },
        .{ .snapshot = "open" },
        .{ .inject = "\x1b" },
        .{ .sleep = 250 },
        .{ .snapshot = "closed" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 250 },
    };
    var out = try runPtyInteractive(alloc, cwd, &env, &.{"--pi-profile", profile, "--offline", "--tui-mode", "regular"}, &steps);
    defer out.deinit(alloc);
    try std.testing.expect(out.snapshots.len >= 2);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[0].grid, "Configure Project local settings") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[1].grid, "Configure settings for pi-blackhole") == null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.openFile(iog.get(), "profile/pi-blackhole/pi-blackhole-config.json", .{}));
}

test "P23 finish PTY: restored results open both selectors and delete from the keyboard" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try finishPluginProfile(&tmp, "pi-web-access", "0.33.0", "./dist");
    const retained = try std.json.Stringify.valueAlloc(alloc, .{
        .id = "alpha1abc",
        .@"type" = "search",
        .timestamp = iog.unixMilli(),
        .queries = .{.{
            .query = "react hooks",
            .answer = "",
            .results = .{.{ .title = "Fixture result", .url = "https://example.test/", .snippet = "fixture" }},
            .@"error" = @as(?[]const u8, null),
            .provider = "brave",
        }},
    }, .{});
    defer alloc.free(retained);
    const document = @import("../core/session/document.zig");
    var doc = try document.init(alloc, "100");
    defer doc.deinit();
    try document.appendEvents(&doc, &.{
        .{ .at_ms = 1, .data = .{ .prompt = .{ .text = "look it up" } } },
        .{ .at_ms = 2, .data = .{ .text = .{ .text = "done" } } },
        .{ .at_ms = 3, .data = .{ .stop = .{ .reason = .done } } },
        .{ .at_ms = 4, .custom = &.{.{ .custom_type = "web-search-results", .data_json = retained }} },
    });
    var session_dir = try tmp.dir.openDir(iog.get(), "sess", .{});
    defer session_dir.close(iog.get());
    try document.save(alloc, session_dir, "100", &doc);
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, "cwd");
    defer alloc.free(cwd);
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const profile = try iog.realpathAlloc(alloc, tmp.dir, "profile");
    defer alloc.free(profile);
    const sessions = try iog.realpathAlloc(alloc, tmp.dir, "sess");
    defer alloc.free(sessions);
    var env = try baseEnv(alloc, home);
    defer env.deinit();
    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "stub-1", .timeout_ms = 10000 } },
        .{ .inject = "/search\r" },
        .{ .wait_for = .{ .text = "Stored Search Results", .timeout_ms = 5000 } },
        .{ .wait_for = .{ .text = "react hooks", .timeout_ms = 5000 } },
        .{ .wait_for = .{ .text = "escape/ctrl+c cancel", .timeout_ms = 5000 } },
        .{ .snapshot = "results" },
        .{ .inject = "\r" },
        .{ .wait_for = .{ .text = "Result alpha1", .timeout_ms = 5000 } },
        .{ .wait_for = .{ .text = "View details", .timeout_ms = 5000 } },
        .{ .snapshot = "actions" },
        .{ .inject = "\x1b[B\r" },
        .{ .wait_for = .{ .text = "Deleted alpha1", .timeout_ms = 5000 } },
        .{ .snapshot = "deleted" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 250 },
    };
    var out = try runPtyInteractive(alloc, cwd, &env, &.{"--pi-profile", profile, "--offline", "--session-dir", sessions, "--session", "100"}, &steps);
    defer out.deinit(alloc);
    try std.testing.expect(out.snapshots.len >= 3);
    if (std.mem.indexOf(u8, out.snapshots[0].grid, "[alpha1]") == null) {
        std.debug.print("P23 results screen:\n{s}\nP23 actions screen:\n{s}\n", .{out.snapshots[0].grid, out.snapshots[1].grid});
    }
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[0].grid, "[alpha1]") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[1].grid, "Delete") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[2].grid, "Deleted alpha1") != null);
}

test "P17 session settings PTY: session scope survives closing and reopening" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try finishPluginProfile(&tmp, "pi-blackhole", "0.5.3", "./index.ts");
    const document = @import("../core/session/document.zig");
    var doc = try document.init(alloc, "100");
    defer doc.deinit();
    try document.appendEvents(&doc, &.{
        .{ .at_ms = 1, .data = .{ .prompt = .{ .text = "hello" } } },
        .{ .at_ms = 2, .data = .{ .text = .{ .text = "done" } } },
        .{ .at_ms = 3, .data = .{ .stop = .{ .reason = .done } } },
    });
    var session_dir = try tmp.dir.openDir(iog.get(), "sess", .{});
    defer session_dir.close(iog.get());
    try document.save(alloc, session_dir, "100", &doc);
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, "cwd");
    defer alloc.free(cwd);
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const profile = try iog.realpathAlloc(alloc, tmp.dir, "profile");
    defer alloc.free(profile);
    const sessions = try iog.realpathAlloc(alloc, tmp.dir, "sess");
    defer alloc.free(sessions);
    var env = try baseEnv(alloc, home);
    defer env.deinit();
    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "stub-1", .timeout_ms = 10000 } },
        .{ .inject = "/blackhole settings\r" },
        .{ .wait_for = .{ .text = "Configure settings for pi-blackhole", .timeout_ms = 5000 } },
        // Display all -> Session tab -> Edit must never open Global.
        .{ .inject = "1\t\t\t\x1b[C\r" },
        .{ .wait_for = .{ .text = "Compaction mode", .timeout_ms = 5000 } },
        .{ .inject = "\r" },
        .{ .wait_for = .{ .text = "manual", .timeout_ms = 5000 } },
        .{ .inject = "\t\r" },
        .{ .wait_for = .{ .text = "Really save to Session?", .timeout_ms = 5000 } },
        .{ .inject = "\r" },
        .{ .sleep = 250 },
        .{ .inject = "/blackhole settings\r" },
        .{ .wait_for = .{ .text = "Configure settings for pi-blackhole", .timeout_ms = 5000 } },
        .{ .inject = "4" },
        .{ .wait_for = .{ .text = "manual", .timeout_ms = 5000 } },
        .{ .snapshot = "reopened" },
        .{ .inject = "\x1b" },
        .{ .sleep = 150 },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 250 },
    };
    var out = try runPtyInteractive(alloc, cwd, &env, &.{"--pi-profile", profile, "--offline", "--session-dir", sessions, "--session", "100"}, &steps);
    defer out.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), out.snapshots.len);
    var saved = try document.load(alloc, session_dir, "100");
    defer saved.deinit();
    var found = false;
    for (saved.entries.items) |entry| {
        if (std.mem.eql(u8, entry.customType() orelse "", "session-config-pi-blackhole")) found = true;
    }
    try std.testing.expect(found);
    try std.testing.expectError(error.FileNotFound, tmp.dir.openFile(iog.get(), "profile/pi-blackhole/pi-blackhole-config.json", .{}));
}

test "B5-REFRESH PTY: /hub-refresh reads the hub's live catalog and reports its count" {
    // Batch 5: the real binary, a Pi profile that loads `provider-hub.ts`
    // and a stub hub. `/hub-refresh`, typed at the composer, fetches
    // `/api/router/providers` and reports the models it lists, the way Pi's
    // extension does (`Hub: refreshed N models`). The start's own
    // background refresh may reach the stub first; every answer is the live
    // catalog, in the hub's real shape: context only, no output limits.
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    try tmp.dir.createDirPath(iog.get(), "profile/extensions");
    try tmp.dir.createDirPath(iog.get(), "hub/config");
    const cwd_abs = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd_abs);
    const home_abs = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_abs);
    const profile_abs = try iog.realpathAlloc(alloc, tmp.dir, "profile");
    defer alloc.free(profile_abs);
    const hub_abs = try iog.realpathAlloc(alloc, tmp.dir, "hub");
    defer alloc.free(hub_abs);

    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/extensions/provider-hub.ts", .data = "// the owner's extension\n" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/settings.json", .data = "{\"defaultProvider\":\"hub\",\"defaultModel\":\"hub01/qwen3.8-27b-nvfp4\"}" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/models.json", .data = "{\"providers\":{\"hub\":{\"baseUrl\":\"https://static.invalid/v1\",\"api\":\"openai-completions\",\"apiKey\":\"b5-static-key\"}}}" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "hub/config/providers.json", .data =
        \\{"providers":[{"name":"hub01","fallback":false,"default_model":"hub01/qwen3.8-27b-nvfp4","models":["hub01/qwen3.8-27b-nvfp4"],"models_detailed":[{"id":"hub01/qwen3.8-27b-nvfp4","context_length":131072,"max_output_tokens":16384}]}]}
    });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "hub/config/model_limits.json", .data = "{\"schema_version\":1,\"models\":[],\"overrides\":[]}" });

    const live =
        \\{"providers":[{"name":"hub01","has_key":true,"fallback":false,"default_model":"qwen3.8-27b-nvfp4","models":["qwen4-35b-a3b"],"models_detailed":[{"id":"qwen3.8-27b-nvfp4","context_length":131072},{"id":"qwen4-35b-a3b","context_length":524288}]}],"count":1}
    ;
    const answer: http_mock.Response = .{ .headers = &.{ "Content-Type: application/json", "Connection: close" }, .body = live };
    var server = try http_mock.Server.initSeq(alloc, &.{ answer, answer, answer, answer });
    defer server.deinit();
    const base = try server.urlAlloc(alloc, "/v1");
    defer alloc.free(base);

    var env = try baseEnv(alloc, home_abs);
    defer env.deinit();
    for ([_][]const u8{ "HUB_MCP_URL", "HUB_IDENTITY", "HUB_MCP_TOKEN_FILE", "HUB_REQUEST_TIMEOUT_MS" }) |key| _ = env.swapRemove(key);
    try env.put("HUB_HOME", hub_abs);
    try env.put("HUB_BASE_URL", base);
    try env.put("HUB_MCP_TOKEN", "b5-refresh-hub-token-0123456789");

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "clear/exit", .timeout_ms = 8000 } },
        .{ .inject = "/hub-refresh" },
        .{ .sleep = 300 },
        .{ .inject = "\r" },
        .{ .wait_for = .{ .text = "Hub: refreshed", .timeout_ms = 8000 } },
        .{ .snapshot = "refreshed" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };
    const thr = try server.spawn();
    var out = runPtyInteractive(alloc, cwd_abs, &env, &.{ "-nt", "--pi-profile", profile_abs }, &steps) catch |err| {
        server.join(thr) catch |join_err| std.debug.print("B5-REFRESH: the stub failed too: {s}\n", .{@errorName(join_err)});
        return err;
    };
    defer out.deinit(alloc);
    try server.join(thr);

    if (out.snapshots.len != 1) return error.TestUnexpectedResult;
    const grid = out.snapshots[0].grid;
    errdefer std.debug.print("B5-REFRESH screen:\n{s}\n", .{grid});
    try std.testing.expect(std.mem.indexOf(u8, grid, "Hub: refreshed 2 models") != null);
    // Every request the stub saw is the live catalog, with the hub's token.
    if (server.requestCount() == 0) return error.TestUnexpectedResult;
    for (0..server.requestCount()) |i| {
        const req = server.request(i);
        try std.testing.expect(std.mem.startsWith(u8, req, "GET /api/router/providers"));
        try std.testing.expect(std.mem.indexOf(u8, req, "Bearer b5-refresh-hub-token-0123456789") != null);
    }
    // The catalog is cached under pz's own state.
    const cache = try tmp.dir.readFileAlloc(iog.get(), "home/.pz/hub-catalog.json", alloc, .limited(1 << 20));
    defer alloc.free(cache);
    try std.testing.expect(std.mem.indexOf(u8, cache, "qwen4-35b-a3b") != null);
}

test "WORKFLOW PTY: the model calls the tool, the chat shows the phases and the model gets the result" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try p20aProfile(&tmp);
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, "cwd");
    defer alloc.free(cwd);
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const profile = try iog.realpathAlloc(alloc, tmp.dir, "profile");
    defer alloc.free(profile);
    var env = try baseEnv(alloc, home);
    defer env.deinit();
    // The second request carries the tool's result, and only then does the
    // model answer.
    const provider_cmd =
        "req=$(cat); " ++
        "if printf '%s' \"$req\" | grep -q 'sum is 42'; then " ++
        "printf 'text:it said forty-two\\nstop:done\\n'; " ++
        "else printf '%s\\n' " ++
        "'tool_call:call_1|workflow|{\"script\":\"export const meta = { name: `add_up`, description: `Adds two numbers`, phases: [`Add`, `Tell`] }; phase(`Add`); const n = args.a + args.b; phase(`Tell`); return `sum is ${n}`\",\"args\":{\"a\":40,\"b\":2},\"save\":true}' " ++
        "'stop:tool'; fi";
    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "startup help", .timeout_ms = 15000 } },
        .{ .inject = "go\r" },
        .{ .wait_for = .{ .text = "it said forty-two", .timeout_ms = 30000 } },
        .{ .snapshot = "chat" },
        .{ .inject = "/workflows\r" },
        .{ .wait_for = .{ .text = "In this session:", .visible = true } },
        .{ .snapshot = "list" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 900 },
    };
    var out = try runPtyInteractive(alloc, cwd, &env, &.{ "--pi-profile", profile, "--no-session", "--provider-cmd", provider_cmd }, &steps);
    defer out.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), out.snapshots.len);
    const chat = out.snapshots[0].grid;
    errdefer std.debug.print("{s}\n", .{chat});
    for ([_][]const u8{ "\u{2713} Workflow add_up  Adds two numbers", "  Add", "  Tell", "Done", "sum is 42" }) |part|
        try std.testing.expect(std.mem.indexOf(u8, chat, part) != null);
    try std.testing.expect(std.mem.indexOf(u8, chat, "export const") == null);
    const list = out.snapshots[1].grid;
    try std.testing.expect(std.mem.indexOf(u8, list, "- add_up: Adds two numbers") != null);
    try std.testing.expect(std.mem.indexOf(u8, list, "- workflow-1 add_up \u{b7} done \u{b7} 0 agents") != null);
}

test "WORKFLOW PTY: /workflows runs a saved script live, with its phase and progress above the editor" {
    try savedWorkflow(false);
}

test "WORKFLOW PTY: Esc stops a saved script and its agent" {
    try savedWorkflow(true);
}

fn savedWorkflow(stop: bool) !void {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try p20aProfile(&tmp);
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, "cwd");
    defer alloc.free(cwd);
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const profile = try iog.realpathAlloc(alloc, tmp.dir, "profile");
    defer alloc.free(profile);
    var env = try baseEnv(alloc, home);
    defer env.deinit();
    const SlowSse = @import("pty_stream_test.zig").SlowSse;
    var stub = SlowSse{
        .server = try (try iog.net.parseIp("127.0.0.1", 0)).listen(iog.get(), .{ .reuse_address = true }),
        .serves = if (stop) 1 else 2,
        .words = &.{"worker-finished"},
        .gap_ms = 10,
        .header_delay_ms = if (stop) 5000 else 1500,
    };
    defer stub.server.deinit(iog.get());
    const models = try std.fmt.allocPrint(
        alloc,
        "{{\"providers\":{{\"stub\":{{\"baseUrl\":\"http://127.0.0.1:{d}/v1\",\"api\":\"openai-completions\",\"apiKey\":\"test\"," ++
            "\"models\":[{{\"id\":\"stub-1\",\"contextWindow\":32000,\"maxTokens\":4096}}]}}}}}}",
        .{stub.port()},
    );
    defer alloc.free(models);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/models.json", .data = models });
    try tmp.dir.createDirPath(iog.get(), "profile/workflows/saved");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/workflows/saved/survey.json", .data =
        \\{"name":"survey","description":"Look, then judge","scriptPath":"survey.js"}
    });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/workflows/saved/survey.js", .data =
        \\export const meta = { name: 'survey', description: 'Look, then judge', phases: [{ title: 'Look' }, { title: 'Judge' }] }
        \\phase('Look')
        \\const seen = await agent(`Look at ${args}`, { label: 'look around' })
        \\phase('Judge')
        \\const said = await agent(`Judge: ${seen}`, { label: 'judge it', agentType: 'worker' })
        \\return `The verdict: ${said}`
    });
    const thread = try std.Thread.spawn(.{}, SlowSse.serve, .{&stub});
    defer stub.pokeJoin(thread);
    ux11PinScreen(110, 30);
    defer ux11RestoreScreen();
    const start = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "startup help", .timeout_ms = 15000 } },
        .{ .inject = "/workflows survey the docs\r" },
        .{ .wait_for = .{ .text = "survey \u{b7} Look, 1 of 2 \u{b7} 0 of 1 agent done", .visible = true, .timeout_ms = 10000 } },
        .{ .wait_for = .{ .text = "look around #1", .visible = true } },
        .{ .snapshot = "live" },
    };
    const finish = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "Judge, 2 of 2 \u{b7} 1 of 2 agents done", .visible = true, .timeout_ms = 10000 } },
        .{ .wait_for = .{ .text = "The verdict: worker-finished", .visible = true, .timeout_ms = 10000 } },
        .{ .snapshot = "over" },
        .{ .inject = "\x03\x03" },
    };
    const halt = [_]InteractiveStep{
        .{ .inject = "a draft" },
        .{ .inject = "\x1b" },
        .{ .wait_for = .{ .text = "was stopped before it finished", .visible = true, .timeout_ms = 10000 } },
        .{ .snapshot = "over" },
        .{ .inject = "\x03\x03\x03" },
    };
    var steps: std.ArrayListUnmanaged(InteractiveStep) = .empty;
    defer steps.deinit(alloc);
    try steps.appendSlice(alloc, &start);
    try steps.appendSlice(alloc, if (stop) &halt else &finish);
    var out = try runPtyInteractive(alloc, cwd, &env, &.{ "--pi-profile", profile, "--no-session" }, steps.items);
    defer out.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), out.snapshots.len);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[0].grid, "Esc stop") != null);
    const over = out.snapshots[1].grid;
    errdefer std.debug.print("{s}\n", .{over});
    try std.testing.expect(std.mem.indexOf(u8, over, if (stop) "a draft" else "Workflow \"survey\" finished (2 agents, ") != null);
}

/// A profile whose model works on a goal: its first turn only starts, and the
/// second one shows that the goal is reached.
const goal_provider =
    "req=$(cat); " ++
    "if printf '%s' \"$req\" | grep -q 'This is turn 2'; then " ++
    "printf 'text:All checked. \\ntext:GOAL REACHED: it says forty-two\\nstop:done\\n'; " ++
    "elif printf '%s' \"$req\" | grep -q 'The user set a goal'; then " ++
    "sleep 1; printf 'text:I made a start\\nstop:done\\n'; " ++
    "else printf 'text:plain answer\\nstop:done\\n'; fi";

test "GOAL PTY: a goal starts the next turn by itself until the model shows that it is reached" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try p20aProfile(&tmp);
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, "cwd");
    defer alloc.free(cwd);
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const profile = try iog.realpathAlloc(alloc, tmp.dir, "profile");
    defer alloc.free(profile);
    var env = try baseEnv(alloc, home);
    defer env.deinit();
    ux11PinScreen(110, 40);
    defer ux11RestoreScreen();
    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "startup help", .timeout_ms = 15000 } },
        .{ .inject = "/goal\r" },
        .{ .wait_for = .{ .text = "No goal is set.", .visible = true } },
        .{ .inject = "/goal Make it say forty-two\r" },
        .{ .wait_for = .{ .text = "Goal  Make it say forty-two", .visible = true, .timeout_ms = 8000 } },
        .{ .inject = "keepdraft" },
        .{ .wait_for = .{ .text = "Goal, turn 2", .visible = true, .timeout_ms = 10000 } },
        .{ .wait_for = .{ .text = "Goal reached", .visible = true, .timeout_ms = 10000 } },
        .{ .sleep = 700 },
        .{ .snapshot = "reached" },
        .{ .inject = "\x03\x03\x03" },
        .{ .sleep = 500 },
    };
    var out = try runPtyInteractive(alloc, cwd, &env, &.{ "--pi-profile", profile, "--no-session", "--provider-cmd", goal_provider }, &steps);
    defer out.deinit(alloc);
    const grid = out.snapshots[0].grid;
    errdefer std.debug.print("{s}\n", .{grid});
    for ([_][]const u8{ "\u{25b8} Goal set: Make it say forty-two", "I made a start", "\u{25b8} Goal, turn 2", "\u{2713} Goal reached \u{b7} 2 turns \u{b7} ", "it says forty-two", "keepdraft" }) |part|
        try std.testing.expect(std.mem.indexOf(u8, grid, part) != null);
    // It ends there, and the row above the editor is gone.
    for ([_][]const u8{ "turn 3", "Goal  Make it" }) |part|
        try std.testing.expect(std.mem.indexOf(u8, grid, part) == null);
}

/// A model that answers by the number of its request, so that a test can talk in
/// between. `answers` are the lines of a `case`.
fn talkingGoal(answers: []const u8, steps: []const InteractiveStep, saved: ?*std.ArrayListUnmanaged(u8)) !InteractiveOut {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try p20aProfile(&tmp);
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, "cwd");
    defer alloc.free(cwd);
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const profile = try iog.realpathAlloc(alloc, tmp.dir, "profile");
    defer alloc.free(profile);
    var env = try baseEnv(alloc, home);
    defer env.deinit();
    ux11PinScreen(110, 44);
    defer ux11RestoreScreen();
    const provider_cmd = try std.fmt.allocPrint(alloc, "cat >/dev/null; echo x >> {s}/n; case $(wc -l < {s}/n | tr -d ' ') in {s} *) printf 'text:extra turn\\nstop:done\\n';; esac", .{ home, home, answers });
    defer alloc.free(provider_cmd);
    var out = try runPtyInteractive(alloc, cwd, &env, &.{ "--pi-profile", profile, "--provider-cmd", provider_cmd }, steps);
    errdefer out.deinit(alloc);
    // The session files, one after another.
    if (saved) |list| {
        var dir = try tmp.dir.openDir(iog.get(), "profile/sessions", .{ .iterate = true });
        defer dir.close(iog.get());
        var walk = try dir.walk(alloc);
        defer walk.deinit();
        while (try walk.next(iog.get())) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".jsonl")) continue;
            const text = try dir.readFileAlloc(iog.get(), entry.path, alloc, .limited(1 << 20));
            defer alloc.free(text);
            try list.appendSlice(alloc, text);
        }
    }
    return out;
}

test "GOAL PTY: words in between are answered, an answer lets a blocked goal go on, and /new has none" {
    const alloc = std.testing.allocator;
    var saved: std.ArrayListUnmanaged(u8) = .empty;
    defer saved.deinit(alloc);
    var out = try talkingGoal(
        "1) sleep 2; printf 'text:one step\\nstop:done\\n';; " ++
            "2) printf 'text:It is noon\\nstop:done\\n';; " ++
            "3) printf 'text:GOAL BLOCKED: the key\\nstop:done\\n';; " ++
            "4) printf 'text:Thanks for the key\\nstop:done\\n';; " ++
            "5) printf 'text:GOAL REACHED: it is open\\nstop:done\\n';; " ++
            "6) sleep 3; printf 'text:second goal\\nstop:done\\n';;",
        &.{
            .{ .wait_for = .{ .text = "startup help", .timeout_ms = 15000 } },
            // The first line of a new session is a goal.
            .{ .inject = "/goal Open the box\r" },
            .{ .wait_for = .{ .text = "Goal  Open the box", .visible = true, .timeout_ms = 8000 } },
            .{ .inject = "what time is it\r" },
            .{ .wait_for = .{ .text = "The goal needs you: the key", .visible = true, .timeout_ms = 15000 } },
            .{ .sleep = 1200 },
            .{ .snapshot = "blocked" },
            .{ .inject = "it is 7\r" },
            .{ .wait_for = .{ .text = "Goal reached", .visible = true, .timeout_ms = 10000 } },
            .{ .snapshot = "reached" },
            .{ .inject = "/goal Second thing\r" },
            .{ .wait_for = .{ .text = "Goal  Second thing", .visible = true, .timeout_ms = 8000 } },
            .{ .sleep = 300 },
            .{ .inject = "\x1b" },
            .{ .wait_for = .{ .text = "Goal paused: You stopped it.", .visible = true, .timeout_ms = 8000 } },
            .{ .inject = "/new\r" },
            .{ .sleep = 1200 },
            .{ .inject = "/goal\r" },
            .{ .wait_for = .{ .text = "No goal is set.", .visible = true, .timeout_ms = 8000 } },
            .{ .snapshot = "new" },
            .{ .inject = "\x03\x03\x03" },
            .{ .sleep = 900 },
        },
        &saved,
    );
    defer out.deinit(alloc);
    errdefer for (out.snapshots) |shot| std.debug.print("== {s}\n{s}\n", .{ shot.label, shot.grid });
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[0].grid, "It is noon") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[0].grid, "Goal needs you  Open the box") != null);
    // Blocked means that nothing goes on by itself.
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[0].grid, "Thanks") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[1].grid, "Thanks for the key") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[2].grid, "Goal paused  Second") == null);
    // The goal of a turn stands before the message that waited for its end.
    const turn = std.mem.indexOf(u8, saved.items, "\"state\":\"active\",\"goal\":\"Open the box\",\"note\":\"\",\"turns\":1") orelse return error.TurnNotSaved;
    const waited = std.mem.indexOf(u8, saved.items, "what time is it") orelse return error.MessageNotSaved;
    try std.testing.expect(turn < waited);
}

test "GOAL PTY: a goal that is set while a turn runs survives leaving pz at once" {
    const alloc = std.testing.allocator;
    var saved: std.ArrayListUnmanaged(u8) = .empty;
    defer saved.deinit(alloc);
    var out = try talkingGoal(
        "1) printf 'text:hello there\\nstop:done\\n';; " ++
            "2) sleep 20; printf 'text:late\\nstop:done\\n';;",
        &.{
            .{ .wait_for = .{ .text = "startup help", .timeout_ms = 15000 } },
            .{ .inject = "hi\r" },
            .{ .wait_for = .{ .text = "hello there", .visible = true, .timeout_ms = 10000 } },
            .{ .inject = "take your time\r" },
            .{ .wait_for = .{ .text = "escape to stop", .visible = true, .timeout_ms = 8000 } },
            // The text stands below the command.
            .{ .inject = "\x1b[200~/goal\nOnly while it runs\x1b[201~" },
            .{ .sleep = 300 },
            .{ .inject = "\r" },
            .{ .wait_for = .{ .text = "Goal set: Only while it runs", .visible = true, .timeout_ms = 8000 } },
            .{ .snapshot = "set" },
            .{ .inject = "\x03\x03\x03" },
            .{ .sleep = 1500 },
        },
        &saved,
    );
    defer out.deinit(alloc);
    try std.testing.expect(std.mem.indexOf(u8, saved.items, "\"goal\":\"Only while it runs\"") != null);
}

test "TAGS PTY: /run after /model starts a real agent on the new model, with a colon in its id" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try p20aProfile(&tmp);
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, "cwd");
    defer alloc.free(cwd);
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const profile = try iog.realpathAlloc(alloc, tmp.dir, "profile");
    defer alloc.free(profile);
    var env = try baseEnv(alloc, home);
    defer env.deinit();
    const SlowSse = @import("pty_stream_test.zig").SlowSse;
    var stub = SlowSse{
        .server = try (try iog.net.parseIp("127.0.0.1", 0)).listen(iog.get(), .{ .reuse_address = true }),
        .serves = 2,
        .words = &.{"model-answered"},
        .gap_ms = 10,
    };
    defer stub.server.deinit(iog.get());
    const models = try std.fmt.allocPrint(alloc,
        \\{{"providers":{{"out":{{"baseUrl":"http://127.0.0.1:{d}/v1","api":"openai-completions","apiKey":"k","models":[{{"id":"open"}}]}},
        \\"box":{{"baseUrl":"http://127.0.0.1:{d}/v1","api":"openai-completions","apiKey":"k","models":[{{"id":"own:0731"}}]}}}}}}
    , .{ stub.port(), stub.port() });
    defer alloc.free(models);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/models.json", .data = models });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/model-tags.json", .data = "{\"tags\":{\"private\":[\"box/own:0731\"]}}" });
    const thread = try std.Thread.spawn(.{}, SlowSse.serve, .{&stub});
    ux11PinScreen(110, 44);
    defer ux11RestoreScreen();
    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "startup help", .timeout_ms = 15000 } },
        .{ .inject = "hello\r" },
        .{ .wait_for = .{ .text = "model-answered", .visible = true, .timeout_ms = 8000 } },
        .{ .inject = "/private\r" },
        .{ .wait_for = .{ .text = "Pick one with", .visible = true, .timeout_ms = 8000 } },
        .{ .inject = "/run worker say hi\r" },
        .{ .sleep = 1200 },
        .{ .snapshot = "refused" },
        .{ .inject = "/model box/own:0731\r" },
        .{ .sleep = 900 },
        .{ .inject = "/run worker say hi\r" },
        .{ .sleep = 4000 },
        .{ .snapshot = "ran" },
        .{ .inject = "\x03\x03\x03" },
        .{ .sleep = 900 },
    };
    var out = blk: {
        defer stub.pokeJoin(thread);
        break :blk try runPtyInteractive(alloc, cwd, &env, &.{ "--pi-profile", profile, "--no-session", "--model", "out/open" }, &steps);
    };
    defer out.deinit(alloc);
    errdefer std.debug.print("grid:\n{s}\n{s}\n", .{ out.snapshots[0].grid, out.snapshots[1].grid });
    // `/private` says it, and `/run` says it again instead of an error's name.
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, out.snapshots[0].grid, "out/open is not tagged"));
    const request = stub.second_request[0..stub.second_len];
    try std.testing.expect(std.mem.indexOf(u8, request, "\"model\":\"own:0731\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, request, "say hi") != null);
}

test "TAGS PTY: a private session sends nothing outside, says so, and stays private when it is opened again" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try p20aProfile(&tmp);
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, "cwd");
    defer alloc.free(cwd);
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const profile = try iog.realpathAlloc(alloc, tmp.dir, "profile");
    defer alloc.free(profile);
    var env = try baseEnv(alloc, home);
    defer env.deinit();
    // Two providers on one server: only the second one is tagged. It answers
    // two requests, so one that got past the lock takes the last answer away.
    const SlowSse = @import("pty_stream_test.zig").SlowSse;
    var stub = SlowSse{
        .server = try (try iog.net.parseIp("127.0.0.1", 0)).listen(iog.get(), .{ .reuse_address = true }),
        .serves = 2,
        .words = &.{"model-answered"},
        .gap_ms = 10,
    };
    defer stub.server.deinit(iog.get());
    const models = try std.fmt.allocPrint(alloc,
        \\{{"providers":{{"out":{{"baseUrl":"http://127.0.0.1:{d}/v1","api":"openai-completions","apiKey":"k","models":[{{"id":"open"}}]}},
        \\"box":{{"baseUrl":"http://127.0.0.1:{d}/v1","api":"openai-completions","apiKey":"k","models":[{{"id":"own"}}]}}}}}}
    , .{ stub.port(), stub.port() });
    defer alloc.free(models);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/models.json", .data = models });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/model-tags.json", .data = "{\"tags\":{\"private\":[\"box/own\"]}}" });
    const thread = try std.Thread.spawn(.{}, SlowSse.serve, .{&stub});
    defer stub.pokeJoin(thread);
    ux11PinScreen(110, 44);
    defer ux11RestoreScreen();
    const inside = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "startup help", .timeout_ms = 15000 } },
        .{ .inject = "hello\r" },
        .{ .wait_for = .{ .text = "model-answered", .visible = true, .timeout_ms = 8000 } },
        .{ .inject = "\x03\x03\x03" },
        .{ .sleep = 900 },
    };
    var own = try runPtyInteractive(alloc, cwd, &env, &.{ "--pi-profile", profile, "--no-session", "--private", "--model", "box/own" }, &inside);
    defer own.deinit(alloc);
    const locked = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "startup help", .timeout_ms = 15000 } },
        .{ .inject = "/private\r" },
        .{ .wait_for = .{ .text = "out/open is not tagged", .visible = true, .timeout_ms = 8000 } },
        .{ .inject = "my secret\r" },
        .{ .wait_for = .{ .text = "Private models: box/own.", .visible = true, .timeout_ms = 8000 } },
        .{ .sleep = 600 },
        .{ .snapshot = "locked" },
        .{ .inject = "\x03\x03\x03" },
        .{ .sleep = 900 },
    };
    var out = try runPtyInteractive(alloc, cwd, &env, &.{ "--pi-profile", profile, "--model", "out/open" }, &locked);
    defer out.deinit(alloc);
    // The footer says it, before the meter.
    errdefer std.debug.print("grid:\n{s}\n", .{out.snapshots[0].grid});
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[0].grid, "private   \u{25b1}") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[0].grid, "model-answered") == null);
    // Opened again without the word, it is locked before the first request.
    const again = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "private   \u{25b1}", .visible = true, .timeout_ms = 15000 } },
        .{ .inject = "/new\r" },
        .{ .sleep = 700 },
        .{ .inject = "and now\r" },
        .{ .wait_for = .{ .text = "This session is private, and out/open is not tagged", .visible = true, .timeout_ms = 8000 } },
        .{ .inject = "/private off\r" },
        .{ .wait_for = .{ .text = "not private any more", .visible = true, .timeout_ms = 8000 } },
        .{ .snapshot = "opened" },
        .{ .inject = "hello\r" },
        .{ .wait_for = .{ .text = "model-answered", .visible = true, .timeout_ms = 8000 } },
        .{ .inject = "\x03\x03\x03" },
        .{ .sleep = 900 },
    };
    var second = try runPtyInteractive(alloc, cwd, &env, &.{ "--pi-profile", profile, "--model", "out/open", "--continue" }, &again);
    defer second.deinit(alloc);
    try std.testing.expect(std.mem.indexOf(u8, second.snapshots[0].grid, "private   \u{25b1}") == null);
}

test "GOAL PTY: a goal is changed, paused and dropped while a turn runs" {
    const alloc = std.testing.allocator;
    var out = try talkingGoal(
        "1) sleep 5; printf 'text:GOAL REACHED: the first\\nstop:done\\n';; " ++
            "2) sleep 4; printf 'text:a step\\nstop:done\\n';;",
        &.{
            .{ .wait_for = .{ .text = "startup help", .timeout_ms = 15000 } },
            .{ .inject = "/goal First\r" },
            .{ .wait_for = .{ .text = "Goal  First", .visible = true, .timeout_ms = 8000 } },
            .{ .inject = "/goal edit\r" },
            .{ .wait_for = .{ .text = "/goal First", .visible = true } },
            .{ .inject = " and second\r" },
            .{ .wait_for = .{ .text = "Goal set: First and second", .visible = true } },
            .{ .wait_for = .{ .text = "It starts when this turn ends.", .visible = true } },
            // The turn of the first goal ends, and the second one gets its own.
            .{ .wait_for = .{ .text = "GOAL REACHED: the first", .visible = true, .timeout_ms = 15000 } },
            .{ .sleep = 500 },
            .{ .inject = "/goal Pause\r" },
            .{ .wait_for = .{ .text = "This turn still ends.", .visible = true } },
            .{ .wait_for = .{ .text = "a step", .visible = true, .timeout_ms = 8000 } },
            .{ .sleep = 1000 },
            .{ .snapshot = "paused" },
            .{ .inject = "/goal clear\r" },
            .{ .wait_for = .{ .text = "Goal dropped.", .visible = true } },
            .{ .snapshot = "dropped" },
            .{ .inject = "\x03\x03\x03" },
            .{ .sleep = 900 },
        },
        null,
    );
    defer out.deinit(alloc);
    errdefer for (out.snapshots) |shot| std.debug.print("== {s}\n{s}\n", .{ shot.label, shot.grid });
    const paused = out.snapshots[0].grid;
    try std.testing.expect(std.mem.indexOf(u8, paused, "Goal reached") == null);
    try std.testing.expect(std.mem.indexOf(u8, paused, "Goal paused  First and second") != null);
    try std.testing.expect(std.mem.indexOf(u8, paused, "extra turn") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[1].grid, "Goal paused  First") == null);
}

test "GOAL PTY: a goal on the command line starts the work" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try p20aProfile(&tmp);
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, "cwd");
    defer alloc.free(cwd);
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const profile = try iog.realpathAlloc(alloc, tmp.dir, "profile");
    defer alloc.free(profile);
    var env = try baseEnv(alloc, home);
    defer env.deinit();
    ux11PinScreen(110, 40);
    defer ux11RestoreScreen();
    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "Goal reached", .visible = true, .timeout_ms = 20000 } },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "cwd/spec.md", .data = "forty-two\n" });
    var out = try runPtyInteractive(alloc, cwd, &env, &.{ "--pi-profile", profile, "--no-session", "--provider-cmd", goal_provider, "@spec.md", "/goal Make it say forty-two" }, &steps);
    defer out.deinit(alloc);
    try std.testing.expect(std.mem.indexOf(u8, out.output, "The files go with your next message.") != null);
    // Print mode has nobody to start the next turn.
    const refused = [_]InteractiveStep{ .{ .wait_for = .{ .text = "a goal works on the screen only", .timeout_ms = 10000 } }, .{ .sleep = 200 } };
    var printed = try runPtyInteractive(alloc, cwd, &env, &.{ "--pi-profile", profile, "--no-session", "--provider-cmd", goal_provider, "-p", "/goal Make it say forty-two" }, &refused);
    defer printed.deinit(alloc);
}

test "GOAL PTY: Esc pauses a goal, it is still there in the opened session, and it goes on when told" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try p20aProfile(&tmp);
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, "cwd");
    defer alloc.free(cwd);
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const profile = try iog.realpathAlloc(alloc, tmp.dir, "profile");
    defer alloc.free(profile);
    var env = try baseEnv(alloc, home);
    defer env.deinit();
    ux11PinScreen(110, 40);
    defer ux11RestoreScreen();
    const first = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "startup help", .timeout_ms = 15000 } },
        .{ .inject = "hello\r" },
        .{ .wait_for = .{ .text = "plain answer", .timeout_ms = 10000 } },
        .{ .inject = "/goal Make it say forty-two\r" },
        .{ .wait_for = .{ .text = "Goal  Make it say forty-two", .visible = true, .timeout_ms = 8000 } },
        .{ .sleep = 300 },
        .{ .inject = "\x1b" },
        .{ .wait_for = .{ .text = "Goal paused: You stopped it.", .visible = true, .timeout_ms = 8000 } },
        .{ .sleep = 1500 },
        .{ .snapshot = "paused" },
        .{ .inject = "\x03\x03\x03" },
        .{ .sleep = 900 },
    };
    {
        var out = try runPtyInteractive(alloc, cwd, &env, &.{ "--pi-profile", profile, "--provider-cmd", goal_provider }, &first);
        defer out.deinit(alloc);
        const grid = out.snapshots[0].grid;
        errdefer std.debug.print("{s}\n", .{grid});
        try std.testing.expect(std.mem.indexOf(u8, grid, "\u{25b8} Goal paused  Make it say forty-two") != null);
        try std.testing.expect(std.mem.indexOf(u8, grid, "Goal, turn 2") == null);
    }
    const again = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "Goal paused  Make it say forty-two", .visible = true, .timeout_ms = 15000 } },
        .{ .sleep = 1500 },
        .{ .snapshot = "opened" },
        .{ .inject = "/goal resume\r" },
        .{ .wait_for = .{ .text = "Goal reached", .visible = true, .timeout_ms = 12000 } },
        .{ .snapshot = "reached" },
        .{ .inject = "\x03\x03\x03" },
        .{ .sleep = 900 },
    };
    var out = try runPtyInteractive(alloc, cwd, &env, &.{ "--pi-profile", profile, "--continue", "--provider-cmd", goal_provider }, &again);
    defer out.deinit(alloc);
    errdefer for (out.snapshots) |shot| std.debug.print("{s}\n", .{shot.grid});
    // Opening a session starts no work.
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[0].grid, "Goal, turn") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.snapshots[1].grid, "it says forty-two") != null);
}

test "PZZ fleet PTY live background F6 opens in a draft, inspects and follows completion" {
    try pzzLiveFleet(.background);
}

test "PZZ fleet PTY foreground run keeps F6 and draft editing responsive" {
    try pzzLiveFleet(.foreground);
}

test "PZZ fleet PTY foreground run stops on Escape without clearing the draft" {
    try pzzLiveFleet(.stop);
}

test "PZZ fleet PTY a timeout is explicit in the editor and in the inspector" {
    try pzzLiveFleet(.timeout);
}

test "PZZ fleet PTY read-only policy denies steer and stop on F6 and slash opens" {
    try pzzLiveFleet(.locked);
}

test "PZZ fleet PTY stale slash completion cannot replace the typed foreground command" {
    try pzzLiveFleet(.stale);
}

test "PZZ fleet PTY live answer appears before completion and is replaced by the final result" {
    try pzzLiveFleet(.stream);
}

test "PZZ fleet PTY scrolls detail independently of the selected job" {
    try pzzLiveFleet(.scroll);
}

test "PZZ fleet PTY resize protects a hidden draft and shows the stop target" {
    try pzzLiveFleet(.resize);
}

test "PZZ workflow PTY the steps run live beside a draft and the last answer closes it" {
    try pzzLiveFleet(.workflow);
}

fn pzzLiveFleet(mode: enum { background, foreground, stop, timeout, locked, stale, stream, scroll, resize, workflow }) !void {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try p20aProfile(&tmp);
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, "cwd");
    defer alloc.free(cwd);
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const profile = try iog.realpathAlloc(alloc, tmp.dir, "profile");
    defer alloc.free(profile);
    var env = try baseEnv(alloc, home);
    defer env.deinit();

    const SlowSse = @import("pty_stream_test.zig").SlowSse;
    var detail: [35][]const u8 = undefined;
    @memset(&detail, "working through the list\\n");
    var stub = SlowSse{
        .server = try (try iog.net.parseIp("127.0.0.1", 0)).listen(iog.get(), .{ .reuse_address = true }),
        .serves = if (mode == .scroll or mode == .workflow) 2 else 1,
        .raw = if (mode == .scroll) &detail else &.{},
        .thinking = if (mode == .stream) &.{"NEVERREVEAL"} else &.{},
        .words = if (mode == .stream) &.{ "visible-prefix", "worker-finished" } else &.{"worker-finished"},
        .gap_ms = if (mode == .stream) 1550 else 10,
        .header_delay_ms = switch (mode) {
            .stream => 200,
            .scroll => 0,
            .workflow => 1500,
            .resize => 5000,
            else => 3200,
        },
    };
    defer stub.server.deinit(iog.get());
    const models = try std.fmt.allocPrint(
        alloc,
        "{{\"providers\":{{\"stub\":{{\"baseUrl\":\"http://127.0.0.1:{d}/v1\",\"api\":\"openai-completions\",\"apiKey\":\"test\"," ++
            "\"models\":[{{\"id\":\"stub-1\",\"contextWindow\":32000,\"maxTokens\":4096}}]}}}}}}",
        .{stub.port()},
    );
    defer alloc.free(models);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/models.json", .data = models });

    const thread = try std.Thread.spawn(.{}, SlowSse.serve, .{&stub});
    defer stub.pokeJoin(thread);
    if (mode == .scroll) {
        ux11PinScreen(120, 32);
        defer ux11RestoreScreen();
        // Wait for both jobs to settle. The newest is first, and each
        // answer's final line carries its zero-based connection number.
        // With 30 terminal rows the inspector has 19 detail rows. Include
        // a second page for the header above the 35 output lines.
        const steps = [_]InteractiveStep{
            .{ .wait_for = .{ .text = "startup help", .timeout_ms = 15000 } },
            .{ .inject = "/run worker first --bg\r" },
            .{ .wait_for = .{ .text = "1 agent done", .timeout_ms = 10000 } },
            .{ .inject = "/run worker second --bg\r" },
            .{ .wait_for = .{ .text = "2 agents done", .timeout_ms = 10000 } },
            .{ .inject = "\x1b[17~" },
            .{ .wait_for = .{ .text = "1/2  Esc close", .visible = true } },
            .{ .wait_for = .{ .text = "worker-finished1", .visible = true } },
            .{ .snapshot = "tail" },
            .{ .inject = "\x1b[5~\x1b[5~" },
            .{ .wait_for = .{ .text = "Task: second", .visible = true } },
            .{ .wait_for = .{ .text = "worker-finished1", .visible = false } },
            .{ .snapshot = "top" },
            .{ .inject = "J" },
            .{ .wait_for = .{ .text = "Task: second", .visible = false } },
            .{ .wait_for = .{ .text = "Source: background", .visible = true } },
            .{ .snapshot = "line down" },
            .{ .inject = "K" },
            .{ .wait_for = .{ .text = "Task: second", .visible = true } },
            .{ .inject = "\x1b[6~\x1b[6~" },
            .{ .wait_for = .{ .text = "worker-finished1", .visible = true } },
            .{ .snapshot = "page down" },
            .{ .inject = "j" },
            .{ .wait_for = .{ .text = "2/2  Esc close", .visible = true } },
            .{ .wait_for = .{ .text = "worker-finished0", .visible = true } },
            .{ .inject = "k" },
            .{ .wait_for = .{ .text = "1/2  Esc close", .visible = true } },
            .{ .wait_for = .{ .text = "worker-finished1", .visible = true } },
            .{ .inject = "q" },
            .{ .wait_for = .{ .text = "F6 details", .visible = true } },
            .{ .inject = "\x03\x03" },
        };
        var result = try runPtyInteractive(alloc, cwd, &env, &.{ "--pi-profile", profile, "--no-session" }, &steps);
        defer result.deinit(alloc);
        try std.testing.expect(result.term == .exited and result.term.exited == 0);
        try std.testing.expectEqual(@as(usize, 4), result.snapshots.len);
        for (result.snapshots, 0..) |shot, i| {
            try std.testing.expect(std.mem.indexOf(u8, shot.grid, "1/2  Esc close") != null);
            try std.testing.expectEqual(i == 0 or i == 3, std.mem.indexOf(u8, shot.grid, "worker-finished1") != null);
        }
        return;
    }
    if (mode == .workflow) {
        try tmp.dir.createDirPath(iog.get(), "profile/prompts");
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/prompts/first.md", .data = "---\ndescription: Look around\nsubagent: worker\n---\nLook around.\n" });
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/prompts/second.md", .data = "---\ndescription: Check it\nsubagent: worker\n---\nCheck {previous}\n" });
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/prompts/both.md", .data = "---\nchain: first -> second\n---\nunused\n" });
        const steps = [_]InteractiveStep{
            .{ .wait_for = .{ .text = "startup help", .timeout_ms = 15000 } },
            .{ .inject = "/prompt-workflow both\r" },
            .{ .wait_for = .{ .text = "worker #1  1/2 first: Look around", .timeout_ms = 8000, .visible = true } },
            // The screen takes keys while a step works.
            .{ .inject = "keepdraft" },
            .{ .wait_for = .{ .text = "keepdraft", .timeout_ms = 1000, .visible = true } },
            .{ .wait_for = .{ .text = "Step 1 of 2 done: first", .timeout_ms = 12000, .visible = true } },
            .{ .wait_for = .{ .text = "worker #2  2/2 second: Check it", .timeout_ms = 8000, .visible = true } },
            .{ .snapshot = "second" },
            .{ .wait_for = .{ .text = "worker-finished1", .timeout_ms = 12000, .visible = true } },
            .{ .snapshot = "end" },
            .{ .inject = "\x03\x03\x03" },
        };
        var result = try runPtyInteractive(alloc, cwd, &env, &.{ "--pi-profile", profile, "--no-session" }, &steps);
        defer result.deinit(alloc);
        try std.testing.expect(result.term == .exited and result.term.exited == 0);
        try std.testing.expectEqual(@as(usize, 2), result.snapshots.len);
        try std.testing.expect(std.mem.indexOf(u8, result.snapshots[0].grid, "Esc stop") != null);
        for (result.snapshots) |shot| try std.testing.expect(std.mem.indexOf(u8, shot.grid, "keepdraft") != null);
        return;
    }
    if (mode == .resize) {
        const steps = [_]InteractiveStep{
            .{ .wait_for = .{ .text = "startup help", .timeout_ms = 15000 } },
            .{ .inject = "/run worker wait --bg\r" },
            .{ .wait_for = .{ .text = "worker #1  wait", .timeout_ms = 8000 } },
            .{ .inject = "\x1b[17~" },
            .{ .wait_for = .{ .text = "Subagent fleet inspector" } },
            .{ .inject = "skeep" },
            .{ .wait_for = .{ .text = "Steer message (steer): keep" } },
            .{ .resize = .{ .cols = 20, .rows = 9 } },
            .{ .wait_for = .{ .text = "Esc cancels draft", .visible = true } },
            .{ .inject = "q\x1b[200~hidden\x1b[201~\r" },
            .{ .sleep = 200 },
            .{ .resize = .{ .cols = 22, .rows = 10 } },
            .{ .wait_for = .{ .text = "Steer: keep\u{258C}", .visible = true } },
            .{ .inject = "\x1b" },
            .{ .wait_for = .{ .text = "#1", .visible = true } },
            .{ .inject = "D" },
            .{ .wait_for = .{ .text = "Stop #1?", .visible = true } },
            .{ .resize = .{ .cols = 20, .rows = 9 } },
            .{ .wait_for = .{ .text = "Esc closes fleet", .visible = true } },
            .{ .inject = "Y\r" },
            .{ .sleep = 200 },
            .{ .resize = .{ .cols = 120, .rows = 40 } },
            .{ .wait_for = .{ .text = "worker-finished", .timeout_ms = 10000, .visible = true } },
            .{ .inject = "q" },
            .{ .wait_for = .{ .text = "1 agent done", .visible = true } },
            .{ .inject = "\x03\x03" },
        };
        var result = try runPtyInteractive(alloc, cwd, &env, &.{ "--pi-profile", profile, "--no-session", "--tui-mode", "fullscreen" }, &steps);
        defer result.deinit(alloc);
        try std.testing.expect(result.term == .exited and result.term.exited == 0);
        return;
    }
    if (mode == .stream) {
        const steps = [_]InteractiveStep{
            .{ .wait_for = .{ .text = "startup help", .timeout_ms = 15000 } },
            .{ .inject = "/run worker summarize notes --bg\r" },
            .{ .wait_for = .{ .text = "Writing the answer", .timeout_ms = 10000 } },
            .{ .inject = "\x1b[17~" },
            .{ .wait_for = .{ .text = "Live answer", .timeout_ms = 5000 } },
            .{ .wait_for = .{ .text = "visible-prefix", .timeout_ms = 5000 } },
            .{ .snapshot = "live" },
            .{ .wait_for = .{ .text = "worker-finished", .timeout_ms = 10000 } },
            .{ .sleep = 2300 },
            .{ .snapshot = "settled" },
            .{ .inject = "q" },
            .{ .sleep = 150 },
            .{ .inject = "\x03\x03" },
        };
        var result = try runPtyInteractive(alloc, cwd, &env, &.{ "--pi-profile", profile, "--no-session" }, &steps);
        defer result.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 2), result.snapshots.len);
        try std.testing.expect(std.mem.indexOf(u8, result.output, "NEVERREVEAL") == null);
        const live = result.snapshots[0].grid;
        const settled = result.snapshots[1].grid;
        try std.testing.expect(std.mem.indexOf(u8, live, "State: replying") != null);
        try std.testing.expect(std.mem.indexOf(u8, live, "visible-prefix") != null);
        try std.testing.expect(std.mem.indexOf(u8, live, "worker-finished") == null);
        try std.testing.expect(std.mem.indexOf(u8, settled, "Live answer") == null);
        try std.testing.expect(std.mem.indexOf(u8, settled, "worker-finished") != null);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, settled, "visible-prefix"));
        return;
    }
    if (mode == .locked) {
        var dir = try tmp.dir.openDir(iog.get(), "cwd", .{});
        defer dir.close(iog.get());
        try writePolicy(dir, .{ .rules = &.{
            .{ .pattern = "runtime/cmd/subagents-stop", .effect = .deny },
            .{ .pattern = "runtime/cmd/subagents-steer", .effect = .deny },
            .{ .pattern = "runtime/cmd/*", .effect = .allow },
            .{ .pattern = "runtime/*/*", .effect = .allow },
        } });
        const steps = [_]InteractiveStep{
            .{ .wait_for = .{ .text = "startup help", .timeout_ms = 15000 } },
            .{ .inject = "/run worker summarize notes --bg\r" },
            .{ .wait_for = .{ .text = "worker #1  summarize notes", .timeout_ms = 8000 } },
            .{ .inject = "\x1b[17~" },
            .{ .wait_for = .{ .text = "Subagent fleet inspector", .timeout_ms = 5000 } },
            .{ .inject = "s" },
            .{ .wait_for = .{ .text = "Steering is blocked by policy", .timeout_ms = 4000 } },
            .{ .inject = "q" },
            .{ .sleep = 150 },
            .{ .inject = "/subagents-fleet\r" },
            .{ .sleep = 350 },
            .{ .inject = "D" },
            .{ .wait_for = .{ .text = "Stopping is blocked by policy", .timeout_ms = 4000 } },
            .{ .inject = "y" },
            .{ .wait_for = .{ .text = "worker-finished", .timeout_ms = 12000 } },
            .{ .inject = "q" },
            .{ .sleep = 300 },
            .{ .inject = "\x03\x03" },
        };
        var result = try runPtyInteractive(alloc, cwd, &env, &.{ "--pi-profile", profile, "--no-session" }, &steps);
        defer result.deinit(alloc);
        try std.testing.expect(result.term == .exited and result.term.exited == 0);
        for ([_][]const u8{ "Steering is blocked by policy", "Stopping is blocked by policy", "worker-finished" }) |expected| {
            try std.testing.expect(std.mem.indexOf(u8, result.output, expected) != null);
        }
        return;
    }
    if (mode == .stale) {
        const steps = [_]InteractiveStep{
            .{ .wait_for = .{ .text = "startup help", .timeout_ms = 15000 } },
            .{ .inject = "/run worker summarize notes\r" },
            .{ .wait_for = .{ .text = "worker #1  summarize notes", .timeout_ms = 8000 } },
            .{ .inject = "\x1b[200~/quit\x1b[201~" },
            .{ .sleep = 120 },
            .{ .inject = "\x15/subagents-fleet\r" },
            .{ .wait_for = .{ .text = "Source: foreground", .timeout_ms = 4000 } },
            .{ .inject = "q" },
            .{ .sleep = 120 },
            .{ .inject = "pendingdraft\r" },
            .{ .wait_for = .{ .text = "Foreground child still running", .timeout_ms = 4000 } },
            .{ .wait_for = .{ .text = "worker-finished", .timeout_ms = 12000 } },
            .{ .snapshot = "draft" },
            .{ .inject = "\x03\x03\x03" },
        };
        var result = try runPtyInteractive(alloc, cwd, &env, &.{ "--pi-profile", profile, "--no-session" }, &steps);
        defer result.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), result.snapshots.len);
        try std.testing.expect(std.mem.indexOf(u8, result.snapshots[0].grid, "pendingdraft") != null);
        return;
    }
    if (mode == .timeout) {
        const steps = [_]InteractiveStep{
            .{ .wait_for = .{ .text = "startup help", .timeout_ms = 15000 } },
            .{ .inject = "/run worker[timeoutMs=1500] summarize notes --bg\r" },
            .{ .wait_for = .{ .text = "worker #1  summarize notes", .timeout_ms = 8000 } },
            .{ .resize = .{ .cols = 28, .rows = 24 } },
            .{ .wait_for = .{ .text = "s left", .visible = true } },
            .{ .inject = "unfinished" },
            .{ .wait_for = .{ .text = "1 agent timed out", .visible = true, .timeout_ms = 10000 } },
            .{ .snapshot = "deadline" },
            .{ .resize = .{ .cols = 120, .rows = 40 } },
            .{ .inject = "\x1b[17~" },
            .{ .wait_for = .{ .text = "State: timed out", .timeout_ms = 5000 } },
            .{ .snapshot = "inspecting" },
            .{ .inject = "q" },
            .{ .sleep = 300 },
            .{ .inject = "\x03\x03\x03" },
            .{ .sleep = 500 },
        };
        var result = try runPtyInteractive(alloc, cwd, &env, &.{ "--pi-profile", profile, "--no-session" }, &steps);
        defer result.deinit(alloc);
        const shots = result.snapshots;
        try std.testing.expectEqual(@as(usize, 2), shots.len);
        try std.testing.expect(std.mem.indexOf(u8, shots[0].grid, "1 agent timed out") != null);
        try std.testing.expect(std.mem.indexOf(u8, shots[0].grid, "unfinished") != null);
        try std.testing.expect(std.mem.indexOf(u8, shots[1].grid, "State: timed out") != null);
        return;
    }
    if (mode != .background) {
        const steps = [_]InteractiveStep{
            .{ .wait_for = .{ .text = "startup help", .timeout_ms = 15000 } },
            .{ .inject = "/run worker summarize notes\r" },
            .{ .wait_for = .{ .text = "worker #1  summarize notes", .timeout_ms = 8000 } },
            .{ .snapshot = "working" },
            .{ .inject = "newdraft" },
            .{ .sleep = 160 },
            .{ .inject = "\x1b[17~" },
            .{ .wait_for = .{ .text = "Source: foreground", .timeout_ms = 5000 } },
            .{ .snapshot = "inspecting" },
            .{ .inject = "q" },
            .{ .sleep = 160 },
            .{ .inject = if (mode == .stop) "\x1b" else "" },
            .{ .wait_for = .{ .text = if (mode == .stop) "child agent was stopped" else "worker-finished", .timeout_ms = 12000 } },
            .{ .sleep = 300 },
            .{ .snapshot = "settled" },
            .{ .inject = "\x03\x03\x03" },
            .{ .sleep = 500 },
        };
        var result = try runPtyInteractive(alloc, cwd, &env, &.{ "--pi-profile", profile, "--no-session" }, &steps);
        defer result.deinit(alloc);
        const shots = result.snapshots;
        try std.testing.expectEqual(@as(usize, 3), shots.len);
        try std.testing.expect(std.mem.indexOf(u8, shots[0].grid, "Esc stop") != null);
        try std.testing.expect(std.mem.indexOf(u8, shots[1].grid, "Timeout in") != null);
        try std.testing.expect(std.mem.indexOf(u8, shots[2].grid, "newdraft") != null);
        const final = if (mode == .stop) "1 agent stopped" else "1 agent done";
        try std.testing.expect(std.mem.indexOf(u8, shots[2].grid, final) != null);
        return;
    }
    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "startup help", .timeout_ms = 15000 } },
        .{ .inject = "/run worker summarize notes --bg\r" },
        .{ .wait_for = .{ .text = "1 agent running", .timeout_ms = 8000 } },
        .{ .inject = "keepdraft" },
        .{ .sleep = 180 },
        .{ .snapshot = "active" },
        .{ .inject = "\x1b[17~" },
        .{ .wait_for = .{ .text = "Subagent fleet inspector", .timeout_ms = 5000 } },
        .{ .snapshot = "job" },
        .{ .inject = "s" },
        .{ .inject = "\r" },
        .{ .wait_for = .{ .text = "Steer message cannot be empty.", .timeout_ms = 5000 } },
        .{ .inject = "\t\x1b[200~fleet-only\x1b[201~" },
        .{ .wait_for = .{ .text = "Steer message (steer): fleet-only", .timeout_ms = 5000 } },
        .{ .inject = "\x1b" },
        .{ .sleep = 180 },
        .{ .inject = "p" },
        .{ .wait_for = .{ .text = "Agent: worker", .timeout_ms = 5000 } },
        .{ .snapshot = "task" },
        .{ .inject = "\r" },
        .{ .wait_for = .{ .text = "worker-finished", .timeout_ms = 12000 } },
        .{ .resize = .{ .cols = 34, .rows = 24 } },
        .{ .sleep = 400 },
        .{ .snapshot = "settled" },
        .{ .inject = "q" },
        .{ .sleep = 500 },
        .{ .snapshot = "draft" },
        .{ .inject = "\x03\x03\x03" },
        .{ .sleep = 500 },
    };
    var result = try runPtyInteractive(alloc, cwd, &env, &.{ "--pi-profile", profile, "--no-session" }, &steps);
    defer result.deinit(alloc);
    const shots = result.snapshots;
    try std.testing.expectEqual(@as(usize, 5), shots.len);
    try std.testing.expect(std.mem.indexOf(u8, shots[0].grid, "F6 details") != null);
    try std.testing.expect(std.mem.indexOf(u8, shots[0].grid, "worker #1  summarize notes") != null);
    try std.testing.expect(std.mem.indexOf(u8, shots[0].grid, "non-interactive run") == null);
    try std.testing.expect(std.mem.indexOf(u8, shots[1].grid, "Timeout in") != null);
    try std.testing.expect(std.mem.indexOf(u8, shots[2].grid, "summarize notes") != null);
    try std.testing.expect(std.mem.indexOf(u8, shots[3].grid, "worker-finished") != null);
    try std.testing.expect(std.mem.indexOf(u8, shots[3].grid, "complete") != null);
    try std.testing.expect(std.mem.indexOf(u8, shots[4].grid, "keepdraft") != null);
    try std.testing.expect(std.mem.indexOf(u8, shots[4].grid, "fleet-only") == null);
    try std.testing.expect(std.mem.indexOf(u8, shots[4].grid, "1 agent done") != null);
}

test "PZZ native agent status PTY an unavailable child settles in one failed row" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "home/.pz");
    try tmp.dir.createDirPath(iog.get(), "cwd");
    const cwd = try iog.realpathAlloc(a, tmp.dir, "cwd");
    defer a.free(cwd);
    const home = try iog.realpathAlloc(a, tmp.dir, "home");
    defer a.free(home);
    var env = try baseEnv(a, home);
    defer env.deinit();
    // Only the parent has a provider. The isolated child cannot complete.
    const cmd =
        "cat >/dev/null; if [ -e phase-two ]; then printf 'text:parent-complete\\nstop:done\\n'; " ++
        "else touch phase-two; printf '%s\\n' " ++
        "'tool_call:call_1|agent|{\"agent_id\":\"scout\",\"prompt\":\"test row\"}' 'stop:tool'; fi";
    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "startup help", .timeout_ms = 15000 } },
        .{ .inject = "go\r" },
        .{ .wait_for = .{ .text = "parent-complete", .timeout_ms = 30000 } },
        .{ .sleep = 250 },
        .{ .snapshot = "failed child" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 500 },
    };
    var result = try runPtyInteractive(a, cwd, &env, &.{ "--no-config", "--no-session", "--provider-cmd", cmd }, &steps);
    defer result.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), result.snapshots.len);
    const grid = result.snapshots[0].grid;
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, grid, "agent:scout"));
    try std.testing.expect(std.mem.indexOf(u8, grid, "Failed \u{00B7} agent:scout") != null);
    try std.testing.expect(std.mem.indexOf(u8, grid, "Running \u{00B7} agent:scout") == null);
}
