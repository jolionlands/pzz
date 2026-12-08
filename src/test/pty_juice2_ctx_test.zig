//! JUICE2-CTX: the status row's context meter (UXJ-16), driven through a
//! ConPTY on the Windows host.
//!
//! Ten cells sit left of pi's own `%/window` text and fill with the share of
//! the window the last turn used. The owner's juice ruling applies the item to
//! both modes, so the meter is read off a native pz run and off a Pi profile in
//! both of Pi's layouts. Nothing here touches a real provider or a real
//! profile: the model is the loopback SSE stub of `pty_win_kit.zig` and the
//! profile is a temp directory with a 32000-token window.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const harness = @import("pty_harness.zig");
const kit = @import("pty_win_kit.zig");

const is_win = builtin.os.tag == .windows;

/// The harness that gives the child a terminal on both ends.
const H = harness.tui;
const InteractiveStep = H.InteractiveStep;

const enter = "\r";
const ctrl_c = "\x03";

const cols: u16 = 120;
const rows: u16 = 40;

/// The meter's filled cell, `▰`, and its empty one, `▱`.
const filled = "\u{25B0}";
const empty = "\u{25B1}";

/// Which run a scenario drives.
const Mode = enum {
    /// Native pz: pz's own model table, which does not know the stub's model,
    /// so its window is 0 and its gauge reads `0.0%/0`.
    native_fullscreen,
    /// Pi-profile mode in Pi's full-screen layout.
    pi_fullscreen,
    /// Pi-profile mode in Pi's inline layout (`--tui-mode regular`).
    pi_inline,
};

/// The status row of a grid: the row that holds pi's `%/window` gauge.
fn statsRow(grid: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, grid, '\n');
    while (it.next()) |row| {
        if (std.mem.indexOf(u8, row, "%/") != null and
            std.mem.indexOf(u8, row, "(auto)") != null) return row;
    }
    return null;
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
        // `models.json`; both name the same loopback stub, and the profile's
        // window is the 32000 tokens the meter is read against.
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
/// `no_color` drops the TUI's colours for the whole run, the way `NO_COLOR=1`
/// in the environment does.
fn runMode(
    alloc: std.mem.Allocator,
    mode: Mode,
    turns: []const []const u8,
    gap_ms: u64,
    no_color: bool,
    steps: []const InteractiveStep,
) !H.InteractiveOut {
    var fx = try Fixture.init(alloc, turns, gap_ms);
    defer fx.deinit();
    var env = try H.baseEnv(alloc, fx.home);
    defer env.deinit();
    if (no_color) try env.put("NO_COLOR", "1");
    harness.conpty.screen_cols = cols;
    harness.conpty.screen_rows = rows;
    const thread = try std.Thread.spawn(.{}, kit.Stub.serve, .{&fx.stub});
    return H.runPtyInteractive(alloc, fx.cwd, &env, fx.argv(mode), steps) catch |err| {
        fx.stub.pokeJoin(thread);
        return err;
    };
}

/// A whole turn that answers `text` and then reports its usage: the model's
/// text delta, the `include_usage` chunk and the line that ends the stream.
fn usageTurn(alloc: std.mem.Allocator, text: []const u8, prompt: u64, completion: u64) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    const line = try kit.textLine(alloc, text);
    defer alloc.free(line);
    try out.appendSlice(alloc, line);
    try out.append(alloc, '\n');
    const usage = try kit.usageLine(alloc, prompt, completion);
    defer alloc.free(usage);
    try out.appendSlice(alloc, usage);
    try out.append(alloc, '\n');
    const end = try kit.finishLine(alloc, "stop");
    defer alloc.free(end);
    try out.appendSlice(alloc, end);
    return out.toOwnedSlice(alloc);
}

test "UXJ-16 PTY: the meter fills with the context percentage, in both TUI modes" {
    // The status row carries ten cells left of pi's own gauge. Empty at 0 %,
    // one cell at 3 %, six at 55 % and nine at 90 % of the profile's
    // 32000-token window; pi's text keeps its own columns throughout. The
    // three turns report 960, 17600 and 28800 tokens, so the gauge reads
    // `3.0%/32k`, `55.0%/32k` and `90.0%/32k` in that order.
    //
    // Native pz cannot reach a percentage here: its own table does not know
    // the stub's model, so its window is 0 and its gauge stays `0.0%/0`. It
    // still draws the meter, which is what its block below pins.
    if (comptime !is_win) return error.SkipZigTest;
    const alloc = std.testing.allocator;

    const first = try usageTurn(alloc, "METER one\n", 900, 60); // 960 tokens
    defer alloc.free(first);
    const second = try usageTurn(alloc, "METER two\n", 17_000, 600); // 17600 tokens
    defer alloc.free(second);
    const third = try usageTurn(alloc, "METER three\n", 28_000, 800); // 28800 tokens
    defer alloc.free(third);

    for ([_]Mode{ .pi_fullscreen, .pi_inline }) |mode| {
        std.debug.print("[UXJ-16] mode {s}\n", .{@tagName(mode)});
        const steps = [_]InteractiveStep{
            .{ .wait_for = .{ .text = "(auto)", .timeout_ms = 25000 } },
            .{ .snapshot = "0" },
            .{ .inject = "go" ++ enter },
            .{ .wait_for = .{ .text = "METER one", .timeout_ms = 20000 } },
            .{ .sleep = 900 },
            .{ .snapshot = "3" },
            .{ .inject = "go" ++ enter },
            .{ .wait_for = .{ .text = "METER two", .timeout_ms = 20000 } },
            .{ .sleep = 900 },
            .{ .snapshot = "55" },
            .{ .inject = "go" ++ enter },
            .{ .wait_for = .{ .text = "METER three", .timeout_ms = 20000 } },
            .{ .sleep = 900 },
            .{ .snapshot = "90" },
            .{ .inject = ctrl_c ++ ctrl_c },
            .{ .sleep = 400 },
        };
        var out = try runMode(alloc, mode, &.{ first, second, third }, 15, false, &steps);
        defer out.deinit(alloc);

        try std.testing.expectEqual(@as(usize, 4), out.snapshots.len);
        const want = [_][]const u8{
            // 0 %: ten empty cells, then pi's own text.
            empty ++ empty ++ empty ++ empty ++ empty ++ empty ++ empty ++ empty ++ empty ++ empty ++ " 0.0%/32k (auto)",
            // 3 %: one cell.
            filled ++ empty ++ empty ++ empty ++ empty ++ empty ++ empty ++ empty ++ empty ++ empty ++ " 3.0%/32k (auto)",
            // 55 %: six cells.
            filled ++ filled ++ filled ++ filled ++ filled ++ filled ++ empty ++ empty ++ empty ++ empty ++ " 55.0%/32k (auto)",
            // 90 %: nine cells.
            filled ++ filled ++ filled ++ filled ++ filled ++ filled ++ filled ++ filled ++ filled ++ empty ++ " 90.0%/32k (auto)",
        };
        for (want, 0..) |row_text, i| {
            const row = statsRow(out.snapshots[i].grid) orelse {
                std.debug.print("[UXJ-16 {s}] no status row after `{s}`:\n{s}\n", .{ @tagName(mode), out.snapshots[i].label, out.snapshots[i].grid });
                return error.NoStatusRow;
            };
            if (std.mem.indexOf(u8, row, row_text) == null) {
                std.debug.print("[UXJ-16 {s}] `{s}` is not on `{s}`\n", .{ @tagName(mode), row_text, row });
                return error.NoMeterOnStatusRow;
            }
        }
    }

    // Native pz: the same ten cells, at the zero its own window gives it.
    {
        std.debug.print("[UXJ-16] mode native_fullscreen\n", .{});
        const steps = [_]InteractiveStep{
            .{ .wait_for = .{ .text = "(auto)", .timeout_ms = 25000 } },
            .{ .snapshot = "0" },
            .{ .inject = ctrl_c ++ ctrl_c },
            .{ .sleep = 400 },
        };
        var out = try runMode(alloc, .native_fullscreen, &.{}, 15, false, &steps);
        defer out.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), out.snapshots.len);
        const row = statsRow(out.snapshots[0].grid) orelse {
            std.debug.print("[UXJ-16 native] no status row:\n{s}\n", .{out.snapshots[0].grid});
            return error.NoStatusRow;
        };
        const want = empty ++ empty ++ empty ++ empty ++ empty ++ empty ++ empty ++ empty ++ empty ++ empty ++ " 0.0%/0 (auto)";
        if (std.mem.indexOf(u8, row, want) == null) {
            std.debug.print("[UXJ-16 native] the meter is not on `{s}`\n", .{row});
            return error.NoMeterOnStatusRow;
        }
    }
}

test "UXJ-16 PTY: a NO_COLOR run still shows the meter" {
    // Colour-less output keeps the reading: the same ten cells and pi's text,
    // on the row, with no colour to lean on.
    if (comptime !is_win) return error.SkipZigTest;
    const alloc = std.testing.allocator;

    const turn = try usageTurn(alloc, "METER plain\n", 900, 60); // 3.0 % of 32000
    defer alloc.free(turn);

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "(auto)", .timeout_ms = 25000 } },
        .{ .inject = "go" ++ enter },
        .{ .wait_for = .{ .text = "METER plain", .timeout_ms = 20000 } },
        .{ .sleep = 900 },
        .{ .snapshot = "3" },
        .{ .inject = ctrl_c ++ ctrl_c },
        .{ .sleep = 400 },
    };
    var out = try runMode(alloc, .pi_fullscreen, &.{turn}, 15, true, &steps);
    defer out.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), out.snapshots.len);
    const row = statsRow(out.snapshots[0].grid) orelse {
        std.debug.print("[UXJ-16 NO_COLOR] no status row:\n{s}\n", .{out.snapshots[0].grid});
        return error.NoStatusRow;
    };
    const want = filled ++ empty ++ empty ++ empty ++ empty ++ empty ++ empty ++ empty ++ empty ++ empty ++ " 3.0%/32k (auto)";
    if (std.mem.indexOf(u8, row, want) == null) {
        std.debug.print("[UXJ-16 NO_COLOR] `{s}` is not on `{s}`\n", .{ want, row });
        return error.NoMeterWithoutColour;
    }
}
