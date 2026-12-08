//! JUICE2-THINK: the thinking block's timer and its collapsed finished form
//! (UXJ-17, UXJ-18), driven through a ConPTY on the Windows host.
//!
//! The owner's juice-pass ruling is that every item applies to a native pz run
//! and to a Pi-profile run, in every TUI layout where the element exists.
//! Native pz keeps its one layout (the cell renderer), a Pi profile has Pi's
//! two, so each test drives its scenario through `Mode` below. Nothing here
//! touches a real provider or a real profile: the model is the loopback SSE
//! stub of `pty_win_kit.zig` and the profile is a temp directory.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const harness = @import("pty_harness.zig");
const kit = @import("pty_win_kit.zig");

const is_win = builtin.os.tag == .windows;

/// The harness that gives the child a terminal on both ends.
const H = harness.tui;
const InteractiveStep = H.InteractiveStep;

/// The key that submits a line: a console wants CR.
const enter = "\r";
/// Two of these leave the program.
const ctrl_c = "\x03";
/// Ctrl+T, pz's thinking-block toggle (Pi's `toggleThinkingBlockVisibility`).
const ctrl_t = "\x14";

/// The terminal geometry every test pins: both ends, so the emulator parses
/// the stream at the width the child wrapped at.
const cols: u16 = 120;
const rows: u16 = 40;

/// The ellipsis and the middle dot the thinking rows are written with.
const ellipsis = "\u{2026}";
const middot = "\u{00b7}";

/// Which run a scenario drives.
const Mode = enum {
    /// Native pz: the cell renderer and pz's own texts.
    native_fullscreen,
    /// Pi-profile mode in Pi's full-screen layout.
    pi_fullscreen,
    /// Pi-profile mode in Pi's inline layout (`--tui-mode regular`).
    pi_inline,
};

/// The startup needle: the footer's context gauge, which every mode draws on
/// its stats line as soon as the TUI is up.
fn readyOf(mode: Mode) []const u8 {
    _ = mode;
    return "(auto)";
}

/// A temp working directory, a temp HOME, a temp Pi profile and the stub
/// model, plus the argv of every mode.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    alloc: std.mem.Allocator,
    home: []u8,
    cwd: []u8,
    profile: []u8,
    models: []u8,
    stub: kit.Stub,
    args_pi: [9][]const u8 = undefined,
    args_native: [5][]const u8 = undefined,

    fn init(alloc: std.mem.Allocator, turns: []const []const u8, gap_ms: u64) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        // Native pz reads `<home>/.pz/models.json`, a Pi profile its own
        // `models.json`; both name the same loopback stub.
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
            .gap_ms = gap_ms,
        };
        errdefer stub.deinit();
        const models = try std.fmt.allocPrint(
            alloc,
            "{{\"providers\":{{\"acme\":{{\"baseUrl\":\"http://127.0.0.1:{d}/v1\",\"api\":\"openai-completions\",\"apiKey\":\"sk-x\"," ++
                "\"models\":[{{\"id\":\"m\",\"contextWindow\":32000,\"maxTokens\":4096}}]}}}}}}",
            .{stub.port()},
        );
        errdefer alloc.free(models);
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = "home/.pz/models.json", .data = models });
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

    /// The argv of one mode over this fixture's stub.
    fn argv(self: *Fixture, mode: Mode) []const []const u8 {
        switch (mode) {
            .native_fullscreen => {
                self.args_native = .{ "--provider", "acme", "--model", "m", "--no-session" };
                return &self.args_native;
            },
            .pi_fullscreen, .pi_inline => {
                self.args_pi = .{
                    "--pi-profile", self.profile, "--tui-mode", switch (mode) {
                        .pi_inline => "regular",
                        else => "fullscreen",
                    },
                    "--provider",   "acme",           "--model",  "m",
                    "--no-session",
                };
                return &self.args_pi;
            },
        }
    }
};

/// Run one scenario in `mode`: its own temp profile and stub, its own argv.
/// The caller owns (and deinits) the returned output.
fn runMode(
    alloc: std.mem.Allocator,
    mode: Mode,
    turns: []const []const u8,
    gap_ms: u64,
    steps: []const InteractiveStep,
) !H.InteractiveOut {
    var fx = try Fixture.init(alloc, turns, gap_ms);
    defer fx.deinit();
    var env = try H.baseEnv(alloc, fx.home);
    defer env.deinit();
    harness.conpty.screen_cols = cols;
    harness.conpty.screen_rows = rows;
    const thread = try std.Thread.spawn(.{}, kit.Stub.serve, .{&fx.stub});
    return H.runPtyInteractive(alloc, fx.cwd, &env, fx.argv(mode), steps) catch |err| {
        fx.stub.pokeJoin(thread);
        return err;
    };
}

/// One turn as the stub serves it: a thinking phase, then the answer.
fn mixedTurn(alloc: std.mem.Allocator, thinking: []const []const u8, texts: []const []const u8) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    for (thinking) |text| {
        const line = try kit.thinkingLine(alloc, text);
        defer alloc.free(line);
        try out.appendSlice(alloc, line);
        try out.append(alloc, '\n');
    }
    for (texts) |text| {
        const line = try kit.textLine(alloc, text);
        defer alloc.free(line);
        try out.appendSlice(alloc, line);
        try out.append(alloc, '\n');
    }
    const end = try kit.finishLine(alloc, "stop");
    defer alloc.free(end);
    try out.appendSlice(alloc, end);
    return out.toOwnedSlice(alloc);
}

// ── grid helpers ─────────────────────────────────────────────────────────────

/// The last row of a grid that holds `needle`, with the transcript's indent
/// and a native run's scrollbar column trimmed off, or null. A regular-mode
/// run prints its document below what it printed before, so the last such row
/// is the one of the document that is on screen now.
fn lastRowWith(grid: []const u8, needle: []const u8) ?[]const u8 {
    var found: ?[]const u8 = null;
    var it = std.mem.splitScalar(u8, grid, '\n');
    while (it.next()) |row| {
        if (std.mem.indexOf(u8, row, needle) == null) continue;
        found = row;
    }
    const row = found orelse return null;
    return std.mem.trim(u8, row, " \u{2591}\u{2502}\u{2503}\u{2588}");
}

/// The `N.Ns` reading a thinking row shows, in tenths: the first such reading
/// in the row. A row may carry a scrollbar column or other decorations after
/// the time, so the reading is found by its shape.
fn tenthsOf(row: []const u8) ?u64 {
    var i: usize = 0;
    while (i < row.len) : (i += 1) {
        if (!std.ascii.isDigit(row[i])) continue;
        var j = i;
        while (j < row.len and std.ascii.isDigit(row[j])) j += 1;
        if (j >= row.len or row[j] != '.') continue;
        j += 1;
        const frac_start = j;
        while (j < row.len and std.ascii.isDigit(row[j])) j += 1;
        if (j == frac_start or j >= row.len or row[j] != 's') continue;
        const dot = std.mem.indexOfScalar(u8, row[i..j], '.') orelse return null;
        const whole = std.fmt.parseInt(u64, row[i .. i + dot], 10) catch return null;
        const frac = std.fmt.parseInt(u64, row[i + dot + 1 .. j], 10) catch return null;
        return whole * 10 + frac;
    }
    return null;
}

// ── UXJ-17: a live thinking timer ────────────────────────────────────────────

test "UXJ-17 PTY: the thinking header counts up while it streams, in every mode" {
    // A thinking block's header row reads `Thinking… 3.2s` while its deltas
    // arrive and `Thought for 12.4s` once the run ends. The reading advances
    // on the frame clock the run already draws on, so two snapshots inside one
    // thinking phase show two different times.
    if (comptime !is_win) return error.SkipZigTest;
    const alloc = std.testing.allocator;

    // 20 thinking deltas, one every 90 ms: the phase lasts long enough for two
    // snapshots to land inside it.
    var word_bufs: [20][8]u8 = undefined;
    var words: [20][]const u8 = undefined;
    for (&words, &word_bufs, 0..) |*w, *buf, i| {
        w.* = try std.fmt.bufPrint(buf, "T{d:0>2} ", .{i});
    }
    const texts = [_][]const u8{"ANSWER ok\n"};
    const turn = try mixedTurn(alloc, &words, &texts);
    defer alloc.free(turn);

    for ([_]Mode{ .native_fullscreen, .pi_fullscreen, .pi_inline }) |mode| {
        std.debug.print("[UXJ-17] mode {s}\n", .{@tagName(mode)});
        const steps = [_]InteractiveStep{
            .{ .wait_for = .{ .text = readyOf(mode), .timeout_ms = 25000 } },
            .{ .inject = "go" ++ enter },
            .{ .wait_for = .{ .text = "T01", .timeout_ms = 25000 } },
            .{ .snapshot = "first" },
            .{ .wait_for = .{ .text = "T16", .timeout_ms = 25000 } },
            .{ .snapshot = "second" },
            .{ .wait_for = .{ .text = "ANSWER ok", .timeout_ms = 25000 } },
            .{ .sleep = 800 },
            .{ .snapshot = "done" },
            .{ .inject = ctrl_c ++ ctrl_c },
            .{ .sleep = 400 },
        };
        var out = try runMode(alloc, mode, &.{turn}, 90, &steps);
        defer out.deinit(alloc);

        try std.testing.expectEqual(@as(usize, 3), out.snapshots.len);
        const first = lastRowWith(out.snapshots[0].grid, "Thinking" ++ ellipsis) orelse {
            std.debug.print("[UXJ-17 {s}] no thinking header while streaming:\n{s}\n", .{ @tagName(mode), out.snapshots[0].grid });
            return error.NoThinkingHeader;
        };
        try std.testing.expect(std.mem.startsWith(u8, first, "Thinking" ++ ellipsis ++ " "));
        const second = lastRowWith(out.snapshots[1].grid, "Thinking" ++ ellipsis) orelse {
            std.debug.print("[UXJ-17 {s}] no thinking header while streaming:\n{s}\n", .{ @tagName(mode), out.snapshots[1].grid });
            return error.NoThinkingHeader;
        };
        const first_tenths = tenthsOf(first) orelse return error.NoThinkingTimer;
        const second_tenths = tenthsOf(second) orelse return error.NoThinkingTimer;
        // The phase is about 1.8 s long: the two readings are inside it and
        // the second one is later than the first.
        try std.testing.expect(first_tenths <= 15);
        try std.testing.expect(second_tenths > first_tenths);

        // The run ended: the header says how long it took, and the thinking
        // that streamed stays on screen (a streaming block is never folded).
        const done = lastRowWith(out.snapshots[2].grid, "Thought for ") orelse {
            std.debug.print("[UXJ-17 {s}] no Thought for row after the run:\n{s}\n", .{ @tagName(mode), out.snapshots[2].grid });
            return error.NoThoughtForText;
        };
        try std.testing.expect(tenthsOf(done) != null);
        try std.testing.expect(std.mem.indexOf(u8, out.snapshots[2].grid, "ANSWER ok") != null);
    }
}

// ── UXJ-18: a collapsed finished thinking block ──────────────────────────────

test "UXJ-18 PTY: a finished thinking block is one dim line until the toggle expands it" {
    // Finished thinking is one row — `Thought for 3.1s · <sixty columns>…` —
    // because the rest of it is folded away. Ctrl+T, the key pz already has
    // for thinking blocks, expands it to the whole block and then hides it.
    if (comptime !is_win) return error.SkipZigTest;
    const alloc = std.testing.allocator;

    // The first line is longer than the sixty columns the folded row keeps, so
    // the marker on the second line can only be on screen when the block is
    // expanded.
    const thinking = [_][]const u8{
        "step one of the reasoning is long enough that the folded row cannot reach the marker at all",
        "\nZEBRA\n",
    };
    const texts = [_][]const u8{"ANSWER ok\n"};
    const turn = try mixedTurn(alloc, &thinking, &texts);
    defer alloc.free(turn);

    for ([_]Mode{ .native_fullscreen, .pi_fullscreen, .pi_inline }) |mode| {
        std.debug.print("[UXJ-18] mode {s}\n", .{@tagName(mode)});
        const steps = [_]InteractiveStep{
            .{ .wait_for = .{ .text = readyOf(mode), .timeout_ms = 25000 } },
            .{ .inject = "go" ++ enter },
            .{ .wait_for = .{ .text = "ANSWER ok", .timeout_ms = 25000 } },
            .{ .sleep = 800 },
            .{ .snapshot = "collapsed" },
            .{ .inject = ctrl_t },
            .{ .sleep = 800 },
            .{ .snapshot = "expanded" },
            .{ .inject = ctrl_t },
            .{ .sleep = 800 },
            .{ .snapshot = "hidden" },
            .{ .inject = ctrl_c ++ ctrl_c },
            .{ .sleep = 400 },
        };
        var out = try runMode(alloc, mode, &.{turn}, 20, &steps);
        defer out.deinit(alloc);

        try std.testing.expectEqual(@as(usize, 3), out.snapshots.len);

        // Collapsed: one row, the duration, the dot, the first sixty columns
        // of the thinking and the ellipsis that says the rest is folded.
        const collapsed = lastRowWith(out.snapshots[0].grid, "Thought for ") orelse {
            std.debug.print("[UXJ-18 {s}] no folded thinking row:\n{s}\n", .{ @tagName(mode), out.snapshots[0].grid });
            return error.NoCollapsedThinking;
        };
        if (std.mem.indexOf(u8, collapsed, " " ++ middot ++ " ") == null or
            !std.mem.endsWith(u8, collapsed, ellipsis) or
            std.mem.indexOf(u8, collapsed, "step one of the reasoning") == null)
        {
            std.debug.print("[UXJ-18 {s}] the folded row is not `Thought for <t> · <summary>…`:\n{s}\n", .{ @tagName(mode), collapsed });
            return error.WrongCollapsedRow;
        }
        if (std.mem.indexOf(u8, out.snapshots[0].grid, "ZEBRA") != null) {
            std.debug.print("[UXJ-18 {s}] the folded block shows its second line:\n{s}\n", .{ @tagName(mode), out.snapshots[0].grid });
            return error.FoldedBlockNotFolded;
        }

        // Expanded: the header keeps the duration and the whole block is drawn
        // under it, marker and all. A regular-mode run cannot erase the lines
        // it already printed, so the row that matters is the last one.
        const expanded = lastRowWith(out.snapshots[1].grid, "Thought for ") orelse {
            std.debug.print("[UXJ-18 {s}] no header on the expanded block:\n{s}\n", .{ @tagName(mode), out.snapshots[1].grid });
            return error.NoExpandedThinking;
        };
        if (std.mem.indexOf(u8, expanded, middot) != null or !std.mem.endsWith(u8, expanded, "s") or
            std.mem.indexOf(u8, out.snapshots[1].grid, "ZEBRA") == null)
        {
            std.debug.print("[UXJ-18 {s}] the block did not expand:\n{s}\n", .{ @tagName(mode), out.snapshots[1].grid });
            return error.NotExpanded;
        }

        // Hidden: the same state the setting leaves thinking in today. A
        // regular-mode run keeps what it printed in the terminal's scrollback,
        // so the absence is only checkable where the screen is the whole
        // conversation; the document painter's own state is covered by the
        // `show_thinking` test in `modes/tui/harness.zig`.
        if (mode != .pi_inline) {
            if (lastRowWith(out.snapshots[2].grid, "Thought") != null or
                std.mem.indexOf(u8, out.snapshots[2].grid, "ZEBRA") != null)
            {
                std.debug.print("[UXJ-18 {s}] the hidden block is still on screen:\n{s}\n", .{ @tagName(mode), out.snapshots[2].grid });
                return error.ThinkingStillVisible;
            }
        }
        try std.testing.expect(std.mem.indexOf(u8, out.snapshots[2].grid, "ANSWER ok") != null);
    }
}
