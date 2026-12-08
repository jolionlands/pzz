//! UX-41/UX-28: `/login` and `/logout` in a Pi-profile run, driven through a
//! real terminal.
//!
//! Pi 1.4.0 answers `/login` with its authentication-method menu
//! (`pi-coding-agent/dist/modes/interactive/interactive-mode.js:4840`
//! `handleLoginCommand` → `showLoginAuthTypeSelector`, `:4906`
//! `"Select authentication method:"`) and `/logout` with a status line when
//! nothing is stored (`:4966` `showOAuthSelector`: `"No stored credentials to
//! remove. /logout only removes credentials saved by /login; environment
//! variables and models.json config are unchanged."`). pz showed only the
//! echo of the typed line and its own `no providers logged in`.
//!
//! The run is the real `pz` binary in a pseudo console (no window is ever
//! opened), in a temporary Pi profile with a loopback provider stub: no real
//! credential is read or written and no network is touched.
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
/// The key that leaves a selector or a menu.
const esc = "\x1b";

const cols: u16 = 120;
const rows: u16 = 40;

/// A temporary Pi profile with the loopback provider stub, the env the child
/// runs with, and the argv the run uses. Nothing outside the temp dir is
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
    args: [9][]const u8 = undefined,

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

    /// The argv a Pi-profile inline run shares.
    fn argv(self: *Fixture) []const []const u8 {
        self.args = .{ "--pi-profile", self.profile, "--tui-mode", "regular", "--provider", "acme", "--model", "m", "--no-session" };
        return &self.args;
    }
};

test "UXR2-41/28 /login shows pi's method menu, Esc closes it, /logout prints pi's text" {
    // The ConPTY harness exists only on Windows: off it the whole body is not
    // analysed, so the Windows-only harness fields need not exist.
    if (comptime !is_win) return error.SkipZigTest;
    const alloc = std.testing.allocator;

    const texts = [_][]const u8{"UXR2 answer\n\n"};
    const turn = try kit.textTurn(alloc, &texts);
    defer alloc.free(turn);

    var fx = try Fixture.init(alloc, &.{turn});
    defer fx.deinit();
    var env = try H.baseEnv(alloc, fx.home);
    defer env.deinit();
    harness.conpty.screen_cols = cols;
    harness.conpty.screen_rows = rows;

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
        .{ .sleep = 300 },
        // One turn first, so the run is a session with a transcript (the same
        // shape the audit captured).
        .{ .inject = "go" ++ enter },
        .{ .wait_for = .{ .text = "UXR2 answer", .timeout_ms = 30000 } },
        .{ .sleep = 500 },
        // `/login`: pi's authentication-method menu, in place of the editor.
        .{ .inject = "/login" ++ enter },
        .{ .wait_for = .{ .text = "Select authentication method:", .timeout_ms = 15000 } },
        .{ .sleep = 300 },
        .{ .snapshot = "login" },
        // Esc cancels: the menu is gone and the editor is back.
        .{ .inject = esc },
        .{ .sleep = 500 },
        .{ .snapshot = "after_login" },
        // `/logout` with nothing stored: pi's status line, word for word.
        .{ .inject = "/logout" ++ enter },
        .{ .wait_for = .{ .text = "No stored credentials to remove.", .timeout_ms = 15000 } },
        .{ .sleep = 300 },
        .{ .snapshot = "logout" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 800 },
    };
    const thread = try std.Thread.spawn(.{}, kit.Stub.serve, .{&fx.stub});
    var out = H.runPtyInteractive(alloc, fx.cwd, &env, fx.argv(), &steps) catch |err| {
        fx.stub.pokeJoin(thread);
        return err;
    };
    defer out.deinit(alloc);
    fx.stub.pokeJoin(thread);

    try std.testing.expectEqual(@as(usize, 3), out.snapshots.len);
    const login = out.snapshots[0].grid;
    const after_login = out.snapshots[1].grid;
    const logout = out.snapshots[2].grid;


    // Pi's method menu: the title, the three options and the hint
    // (`extension-selector.js`: `"↑↓" navigate`, `enter select`,
    // `escape/ctrl+c cancel`).
    try std.testing.expect(std.mem.indexOf(u8, login, "Select authentication method:") != null);
    try std.testing.expect(std.mem.indexOf(u8, login, "\xe2\x86\x92 Sign in with an account") != null);
    try std.testing.expect(std.mem.indexOf(u8, login, "  Sign in with an API key") != null);
    try std.testing.expect(std.mem.indexOf(u8, login, "  Sign in with Radius \xe2\x80\xa2 not configured") != null);
    try std.testing.expect(std.mem.indexOf(u8, login, "\xe2\x86\x91\xe2\x86\x93 navigate  enter select  escape/ctrl+c cancel") != null);
    // pi leaves no echo of the line it answers.
    try std.testing.expect(std.mem.indexOf(u8, login, "/login") == null);

    // Esc closed it.
    try std.testing.expect(std.mem.indexOf(u8, after_login, "Select authentication method:") == null);
    try std.testing.expect(std.mem.indexOf(u8, after_login, "Sign in with an account") == null);

    // `/logout` with nothing stored: pi's sentence, no pz phrasing and no
    // credential text. The sentence wraps at the screen's width, so its two
    // halves are looked up separately.
    try std.testing.expect(std.mem.indexOf(u8, logout, "No stored credentials to remove. /logout only removes credentials saved by /login; environment variables and") != null);
    try std.testing.expect(std.mem.indexOf(u8, logout, "models.json config are unchanged.") != null);
    try std.testing.expect(std.mem.indexOf(u8, logout, "no providers logged in") == null);
    try std.testing.expect(std.mem.indexOf(u8, logout, "sk-") == null);
}
