//! JUICE2-MODEL: the richer `/model` picker (UXJ-15), driven through a ConPTY
//! on the Windows host.
//!
//! The owner's picker lists the whole catalog, so a row now says more than
//! `provider/id`: the model's own facts as dim badges (`think`, `img`, its
//! context window), the provider in its own colour, and a `●` on the model the
//! session is on. The owner's ruling is that every item applies to a native pz
//! run and to a Pi-profile run, in both TUI layouts, so each test drives its
//! scenario through `Mode` below. Nothing here touches a real provider or a
//! real profile: the model is the temp `models.json` of the fixture, backed by
//! the loopback stub of `pty_win_kit.zig`, and the profile is a temp directory.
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

/// The startup needle: the footer's context gauge, which every mode draws on
/// its stats line as soon as the TUI is up.
const ready = "(auto)";

/// Which run a scenario drives.
const Mode = enum {
    /// Native pz: the cell renderer and pz's own texts.
    native_fullscreen,
    /// Pi-profile mode in Pi's full-screen layout.
    pi_fullscreen,
    /// Pi-profile mode in Pi's inline layout (`--tui-mode regular`).
    pi_inline,
};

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

    fn init(alloc: std.mem.Allocator) !Fixture {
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
            .turns = &.{},
            .gap_ms = 15,
        };
        errdefer stub.deinit();
        // Three models, each with a different set of the facts the badges
        // show: reasoning, vision and the context window.
        const models = try std.fmt.allocPrint(
            alloc,
            "{{\"providers\":{{\"acme\":{{\"baseUrl\":\"http://127.0.0.1:{d}/v1\",\"api\":\"openai-completions\",\"apiKey\":\"sk-x\",\"models\":[" ++
                "{{\"id\":\"alpha\",\"name\":\"Alpha\",\"contextWindow\":200000,\"maxTokens\":4096,\"reasoning\":true,\"input\":[\"text\",\"image\"]}}," ++
                "{{\"id\":\"beta\",\"name\":\"Beta\",\"contextWindow\":1000000,\"maxTokens\":4096,\"input\":[\"text\",\"image\"]}}," ++
                "{{\"id\":\"gamma\",\"name\":\"Gamma\",\"contextWindow\":32000,\"maxTokens\":4096}}" ++
                "]}}}}}}",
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
                self.args_native = .{ "--provider", "acme", "--model", "alpha", "--no-session" };
                return &self.args_native;
            },
            .pi_fullscreen, .pi_inline => {
                self.args_pi = .{
                    "--pi-profile", self.profile, "--tui-mode", switch (mode) {
                        .pi_inline => "regular",
                        else => "fullscreen",
                    },
                    "--provider",   "acme",           "--model",  "alpha",
                    "--no-session",
                };
                return &self.args_pi;
            },
        }
    }
};

/// Run one scenario in `mode`: its own temp profile and stub, its own argv.
fn runMode(alloc: std.mem.Allocator, mode: Mode, steps: []const InteractiveStep) !H.InteractiveOut {
    var fx = try Fixture.init(alloc);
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

/// The row of a grid that holds `needle`.
fn rowContaining(grid: []const u8, needle: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, grid, '\n');
    while (it.next()) |row| {
        if (std.mem.indexOf(u8, row, needle) != null) return row;
    }
    return null;
}

test "UXJ-15 PTY: the /model picker shows the model's badges and the current-model bullet in every mode" {
    // `/model` opens the picker with the whole catalog. A row keeps its
    // `provider/id` and gains the model's facts as dim badges after it —
    // `think`, `img` and the context window as `200k`/`1M` — and the session's
    // own model is marked with `●`. Both modes draw the same box, so the same
    // rows are read off the screen in every layout.
    if (comptime !is_win) return error.SkipZigTest;
    const alloc = std.testing.allocator;

    for ([_]Mode{ .native_fullscreen, .pi_fullscreen, .pi_inline }) |mode| {
        std.debug.print("[UXJ-15] mode {s}\n", .{@tagName(mode)});
        const steps = [_]InteractiveStep{
            .{ .wait_for = .{ .text = ready, .timeout_ms = 25000 } },
            .{ .inject = "/model" ++ enter },
            .{ .wait_for = .{ .text = "Select Model", .timeout_ms = 15000 } },
            .{ .wait_for = .{ .text = "think", .timeout_ms = 15000 } },
            .{ .sleep = 300 },
            .{ .snapshot = "model" },
            .{ .inject = "\x1b" },
            .{ .sleep = 300 },
            .{ .inject = ctrl_c ++ ctrl_c },
            .{ .sleep = 500 },
        };
        var out = try runMode(alloc, mode, &steps);
        defer out.deinit(alloc);

        try std.testing.expectEqual(@as(usize, 1), out.snapshots.len);
        const grid = out.snapshots[0].grid;
        // The picker is up.
        try std.testing.expect(std.mem.indexOf(u8, grid, "Select Model") != null);

        // alpha: reasons, takes images, 200k window — and the session's model.
        const alpha = rowContaining(grid, "acme/alpha") orelse {
            std.debug.print("[UXJ-15 {s}] no alpha row:\n{s}\n", .{ @tagName(mode), grid });
            return error.NoModelRow;
        };
        try std.testing.expect(std.mem.indexOf(u8, alpha, "acme/alpha") != null);
        try std.testing.expect(std.mem.indexOf(u8, alpha, "think img 200k") != null);
        try std.testing.expect(std.mem.indexOf(u8, alpha, "\u{25CF}") != null);

        // beta: takes images, a 1M window, and no reasoning badge.
        const beta = rowContaining(grid, "acme/beta") orelse {
            std.debug.print("[UXJ-15 {s}] no beta row:\n{s}\n", .{ @tagName(mode), grid });
            return error.NoModelRow;
        };
        try std.testing.expect(std.mem.indexOf(u8, beta, "acme/beta") != null);
        try std.testing.expect(std.mem.indexOf(u8, beta, "img 1M") != null);
        try std.testing.expect(std.mem.indexOf(u8, beta, "think") == null);
        // Only the session's model carries the bullet.
        try std.testing.expect(std.mem.indexOf(u8, beta, "\u{25CF}") == null);

        // gamma: only its context window is worth a badge.
        const gamma = rowContaining(grid, "acme/gamma") orelse {
            std.debug.print("[UXJ-15 {s}] no gamma row:\n{s}\n", .{ @tagName(mode), grid });
            return error.NoModelRow;
        };
        try std.testing.expect(std.mem.indexOf(u8, gamma, "acme/gamma") != null);
        try std.testing.expect(std.mem.indexOf(u8, gamma, "32k") != null);
        try std.testing.expect(std.mem.indexOf(u8, gamma, "think") == null);
        try std.testing.expect(std.mem.indexOf(u8, gamma, "img") == null);
    }
}
