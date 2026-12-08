//! JUICE-A: progress and status polish on the interactive screen (UXJ-1,
//! UXJ-9, UXJ-12), driven through a ConPTY on the Windows host.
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

/// The terminal geometry every test pins: both ends, so the emulator parses
/// the stream at the width the child wrapped at.
const cols: u16 = 120;
const rows: u16 = 40;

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
/// its stats line as soon as the TUI is up (`0.0%/0 (auto)` natively,
/// `0.0%/32k (auto)` in a Pi profile).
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

// ── the numbers a border shows ───────────────────────────────────────────────

/// A count as `formatTokens` prints it: `850`, `1.2k`, `12.3k`, `45k`, `2M`.
fn parseCount(text: []const u8) ?u64 {
    if (text.len == 0) return null;
    var body = text;
    var mult: u64 = 1;
    if (body[body.len - 1] == 'k') {
        mult = 1000;
        body = body[0 .. body.len - 1];
    } else if (body[body.len - 1] == 'M') {
        mult = 1_000_000;
        body = body[0 .. body.len - 1];
    }
    var whole: u64 = 0;
    var i: usize = 0;
    while (i < body.len and std.ascii.isDigit(body[i])) : (i += 1) {
        whole = whole * 10 + (body[i] - '0');
    }
    if (i == 0) return null;
    var tenth: u64 = 0;
    if (i < body.len and body[i] == '.') {
        i += 1;
        var digits: usize = 0;
        while (i < body.len and std.ascii.isDigit(body[i])) : (i += 1) {
            if (digits == 0) tenth = body[i] - '0';
            digits += 1;
        }
        if (digits == 0) return null;
    }
    if (i != body.len) return null;
    return whole * mult + tenth * (mult / 10);
}

/// The number that precedes `marker` in `row`, its digits, `.` and unit
/// walking back over the spaces in between: the `1.2k` of `1.2k tok · …`.
fn countBefore(row: []const u8, marker: []const u8) ?u64 {
    const at = std.mem.indexOf(u8, row, marker) orelse return null;
    var end = at;
    while (end > 0 and row[end - 1] == ' ') end -= 1;
    var start = end;
    while (start > 0) : (start -= 1) {
        const c = row[start - 1];
        if (!std.ascii.isDigit(c) and c != '.' and c != 'k' and c != 'M') break;
    }
    return parseCount(row[start..end]);
}

/// The row of a grid that holds the streamed progress, if any. The runes in
/// front of it (`── ⠋ Working …` or `── streaming ⠋ …`) differ per mode; the
/// progress itself is `<tokens> tok · <rate> tok/s` in both.
fn progressRow(grid: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, grid, '\n');
    while (it.next()) |row| {
        if (std.mem.indexOf(u8, row, " tok/s") != null and
            std.mem.indexOf(u8, row, " tok \u{00b7} ") != null) return row;
    }
    return null;
}

// ── UXJ-1: progress next to the spinner ──────────────────────────────────────

test "UXJ-1 PTY: the border counts the stream's tokens and its rate, in every mode" {
    // One dim `12.3k tok · 34 tok/s` after the spinner, repainted by the
    // spinner's own frame clock: the count is the streamed answer's tokens and
    // the rate is that count over the time since the turn's first delta. Both
    // snapshots are taken while the turn is still streaming, so the numbers
    // have moved.
    if (comptime !is_win) return error.SkipZigTest;
    const alloc = std.testing.allocator;

    // 24 deltas, one every 90 ms: the stream lasts long enough for two
    // snapshots to land inside it.
    var word_bufs: [24][8]u8 = undefined;
    var words: [24][]const u8 = undefined;
    for (&words, &word_bufs, 0..) |*w, *buf, i| {
        w.* = try std.fmt.bufPrint(buf, "w{d:0>2}", .{i});
    }
    const turn = try kit.textTurn(alloc, &words);
    defer alloc.free(turn);

    for ([_]Mode{ .native_fullscreen, .pi_fullscreen, .pi_inline }) |mode| {
        std.debug.print("[UXJ-1] mode {s}\n", .{@tagName(mode)});
        const steps = [_]InteractiveStep{
            .{ .wait_for = .{ .text = readyOf(mode), .timeout_ms = 25000 } },
            .{ .inject = "go" ++ enter },
            .{ .wait_for = .{ .text = "w03", .timeout_ms = 20000 } },
            .{ .snapshot = "first" },
            .{ .wait_for = .{ .text = "w20", .timeout_ms = 20000 } },
            .{ .snapshot = "second" },
            .{ .inject = ctrl_c ++ ctrl_c },
            .{ .sleep = 400 },
        };
        var out = try runMode(alloc, mode, &.{turn}, 90, &steps);
        defer out.deinit(alloc);

        try std.testing.expectEqual(@as(usize, 2), out.snapshots.len);
        const first = progressRow(out.snapshots[0].grid) orelse {
            std.debug.print("[UXJ-1 {s}] no progress on the border:\n{s}\n", .{ @tagName(mode), out.snapshots[0].grid });
            return error.NoProgressOnBorder;
        };
        const second = progressRow(out.snapshots[1].grid) orelse {
            std.debug.print("[UXJ-1 {s}] no progress on the border:\n{s}\n", .{ @tagName(mode), out.snapshots[1].grid });
            return error.NoProgressOnBorder;
        };

        const first_tok = countBefore(first, " tok \u{00b7} ") orelse return error.NoTokenCount;
        const second_tok = countBefore(second, " tok \u{00b7} ") orelse return error.NoTokenCount;
        // Each delta is four bytes and a space: about one token each, so the
        // count tracks the stream and never runs ahead of it.
        try std.testing.expect(first_tok >= 2);
        try std.testing.expect(second_tok > first_tok);
        try std.testing.expect(second_tok <= 24);

        // The rate is a count per second, printed the same way.
        const rate = countBefore(second, " tok/s") orelse return error.NoTokenRate;
        try std.testing.expect(rate > 0);
    }
}

// ── UXJ-9: a line counter on long answers ────────────────────────────────────

/// The line counter's row in a grid: `… 200 lines`, in the transcript area.
fn counterRow(grid: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, grid, '\n');
    while (it.next()) |row| {
        if (std.mem.indexOf(u8, row, "\u{2026} ") != null and
            std.mem.indexOf(u8, row, " lines") != null) return row;
    }
    return null;
}

test "UXJ-9 PTY: a long answer shows one line counter while it streams, a short one never" {
    // A dim `… 200 lines` row at the bottom of the transcript area, once the
    // streaming answer is taller than the area, gone the moment it ends; a
    // short answer never gets one. Every delta is its own paragraph
    // (`L000\n\n`), so the answer is as many rows as deltas.
    if (comptime !is_win) return error.SkipZigTest;
    const alloc = std.testing.allocator;

    const long_lines: usize = 200;
    var line_bufs: [long_lines][8]u8 = undefined;
    var long_lines_text: [long_lines][]const u8 = undefined;
    for (&long_lines_text, &line_bufs, 0..) |*t, *buf, i| {
        t.* = try std.fmt.bufPrint(buf, "L{d:0>3}\n\n", .{i});
    }
    const long_turn = try kit.textTurn(alloc, &long_lines_text);
    defer alloc.free(long_turn);

    const short_texts = [_][]const u8{ "S0\n\n", "S1\n\n", "S2\n\n", "S3\n\n", "S4\n\n" };
    const short_turn = try kit.textTurn(alloc, &short_texts);
    defer alloc.free(short_turn);

    for ([_]Mode{ .native_fullscreen, .pi_fullscreen, .pi_inline }) |mode| {
        std.debug.print("[UXJ-9] mode {s}\n", .{@tagName(mode)});
        const steps = [_]InteractiveStep{
            .{ .wait_for = .{ .text = readyOf(mode), .timeout_ms = 25000 } },
            .{ .inject = "go" ++ enter },
            .{ .wait_for = .{ .text = "L060", .timeout_ms = 25000 } },
            .{ .snapshot = "streaming" },
            .{ .wait_for = .{ .text = "L199", .timeout_ms = 30000 } },
            .{ .sleep = 800 },
            .{ .snapshot = "done" },
            .{ .inject = ctrl_c ++ ctrl_c },
            .{ .sleep = 400 },
        };
        var out = try runMode(alloc, mode, &.{long_turn}, 15, &steps);
        defer out.deinit(alloc);

        try std.testing.expectEqual(@as(usize, 2), out.snapshots.len);
        const streaming = counterRow(out.snapshots[0].grid) orelse {
            std.debug.print("[UXJ-9 {s}] no counter while streaming:\n{s}\n", .{ @tagName(mode), out.snapshots[0].grid });
            return error.NoLineCounter;
        };
        const count = countBefore(streaming, " lines") orelse return error.NoCounterCount;
        // The answer is taller than the area by then, and the number is what
        // has arrived so far, not the whole answer.
        try std.testing.expect(count > 30);
        try std.testing.expect(count <= long_lines);
        // The answer ends: the counter goes away.
        try std.testing.expect(counterRow(out.snapshots[1].grid) == null);
    }

    // A five-line answer is shorter than the area: no counter at all.
    {
        std.debug.print("[UXJ-9] mode native_fullscreen, short answer\n", .{});
        const steps = [_]InteractiveStep{
            .{ .wait_for = .{ .text = readyOf(.native_fullscreen), .timeout_ms = 25000 } },
            .{ .inject = "go" ++ enter },
            .{ .wait_for = .{ .text = "S3", .timeout_ms = 20000 } },
            .{ .snapshot = "streaming" },
            .{ .sleep = 600 },
            .{ .snapshot = "done" },
            .{ .inject = ctrl_c ++ ctrl_c },
            .{ .sleep = 400 },
        };
        var out = try runMode(alloc, .native_fullscreen, &.{short_turn}, 60, &steps);
        defer out.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 2), out.snapshots.len);
        try std.testing.expect(counterRow(out.snapshots[0].grid) == null);
        try std.testing.expect(counterRow(out.snapshots[1].grid) == null);
    }
}

// ── UXJ-12: the turn's token delta in the status row ─────────────────────────

/// A whole turn that answers and then reports its usage: the model's text
/// deltas, the `include_usage` chunk and the line that ends the stream.
fn usageTurn(
    alloc: std.mem.Allocator,
    texts: []const []const u8,
    prompt: u64,
    completion: u64,
) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    for (texts) |text| {
        const line = try kit.textLine(alloc, text);
        defer alloc.free(line);
        try out.appendSlice(alloc, line);
        try out.append(alloc, '\n');
    }
    const usage = try kit.usageLine(alloc, prompt, completion);
    defer alloc.free(usage);
    try out.appendSlice(alloc, usage);
    try out.append(alloc, '\n');
    const end = try kit.finishLine(alloc, "stop");
    defer alloc.free(end);
    try out.appendSlice(alloc, end);
    return out.toOwnedSlice(alloc);
}

test "UXJ-12 PTY: the status row adds the turn's token delta after the turn" {
    // The status row carries the context gauge on its own; after each
    // completed turn it gains the tokens that turn added to the context, dim
    // and in the same right-aligned row (`3.8%/32k (auto) +1.2k`). Nothing
    // before the first turn.
    //
    // The stub's usage is 1000 prompt + 200 completion tokens: the context
    // gauge becomes `3.8%/32k` of the profile's 32000-token window and the
    // delta is `+1.2k`. Native pz builds the window from its own table, which
    // does not know the stub's model, so its gauge reads `0.0%/0`; the delta
    // is the same 1200 tokens.
    if (comptime !is_win) return error.SkipZigTest;
    const alloc = std.testing.allocator;

    const texts = [_][]const u8{"USAGE ok\n"};
    const turn = try usageTurn(alloc, &texts, 1000, 200);
    defer alloc.free(turn);

    for ([_]Mode{ .native_fullscreen, .pi_inline }) |mode| {
        std.debug.print("[UXJ-12] mode {s}\n", .{@tagName(mode)});
        const steps = [_]InteractiveStep{
            .{ .wait_for = .{ .text = readyOf(mode), .timeout_ms = 25000 } },
            .{ .snapshot = "before" },
            .{ .inject = "go" ++ enter },
            .{ .wait_for = .{ .text = "USAGE ok", .timeout_ms = 20000 } },
            .{ .sleep = 900 },
            .{ .snapshot = "after" },
            .{ .inject = ctrl_c ++ ctrl_c },
            .{ .sleep = 400 },
        };
        var out = try runMode(alloc, mode, &.{turn}, 30, &steps);
        defer out.deinit(alloc);

        try std.testing.expectEqual(@as(usize, 2), out.snapshots.len);
        const before = kit.lastRow(out.snapshots[0].grid);
        try std.testing.expect(std.mem.indexOf(u8, before, "(auto)") != null);
        try std.testing.expect(std.mem.indexOf(u8, before, "+") == null);

        const after = kit.lastRow(out.snapshots[1].grid);
        if (std.mem.indexOf(u8, after, "(auto) +1.2k") == null) {
            std.debug.print("[UXJ-12 {s}] the status row after the turn:\n{s}\n", .{ @tagName(mode), after });
            return error.NoTurnDelta;
        }
        // The gauge itself is the profile's window in a Pi-profile run.
        if (mode != .native_fullscreen) {
            try std.testing.expect(std.mem.indexOf(u8, after, "3.8%/32k (auto) +1.2k") != null);
        }
    }
}

