//! UXF-F: the footer, the thinking level and the model cycle over a real
//! terminal.
//!
//! A Pi-profile `pz` binary is driven through a terminal (ConPTY on Windows,
//! forkpty on POSIX) and the footer is read off the screen after every key,
//! the way the side-by-side audit reads Pi's:
//!
//!   * UX-43: one provider that offers models -> pi's footer names no
//!     provider (`alpha • thinking off`, never `(acme) alpha • thinking off`);
//!     `footer.js`: "Prepend the provider in parentheses if there are multiple
//!     providers and there's enough room".
//!   * UX-42/UX-30: Shift+Tab walks the levels the model supports and wraps:
//!     minimal, low, medium, high, then off, with pi's status line
//!     (`Thinking level: low`, `interactive-mode.js` `cycleThinkingLevel`).
//!   * UX-29: the first Ctrl+P moves to the *next* model, as pi's
//!     `_cycleScopedModel` does (`Switched to Beta Two` from alpha), and the
//!     footer follows.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const harness = @import("pty_harness.zig");

const is_win = builtin.os.tag == .windows;

/// The harness that gives the child a terminal on both ends.
const H = harness.tui;
const InteractiveStep = H.InteractiveStep;

/// The startup needle: the Pi profile shows its short help line, the ConPTY
/// screen the footer.
const ready = if (is_win) "%/" else "startup help";

const cols: u16 = 120;
const rows: u16 = 40;

/// The last non-empty row of a grid: the footer's second line, which holds the
/// context gauge on the left and the model (with pi's thinking level) on the
/// right.
fn lastRow(grid: []const u8) []const u8 {
    var found: []const u8 = "";
    var it = std.mem.splitScalar(u8, grid, '\n');
    while (it.next()) |row| {
        if (row.len != 0) found = row;
    }
    return found;
}

test "UXR2-43/42/29 PTY: the footer names one provider, Shift+Tab cycles the model's levels, Ctrl+P steps forward" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "home/.pz");
    try iog.makePath(tmp.dir, "profile");
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const profile = try iog.realpathAlloc(alloc, tmp.dir, "profile");
    defer alloc.free(profile);

    // One provider with two models: the first reasons, the second does not
    // (the audit's `stub-1` / `stub-2`). No request is ever sent, so the
    // endpoint is never reached.
    const models =
        \\{"providers":{"acme":{"baseUrl":"http://127.0.0.1:1/v1","api":"openai-completions","apiKey":"sk-x",
        \\"models":[{"id":"alpha","name":"Alpha One","reasoning":true,"contextWindow":32000,"maxTokens":4096},
        \\{"id":"beta","name":"Beta Two","reasoning":false,"contextWindow":32000,"maxTokens":4096}]}}}
    ;
    // `defaultThinkingLevel` is pi's own settings key; the audit's Pi profile
    // sets it to `off` (`tools/ux/setup_profile.py`), so the run starts where
    // pi's footer says `thinking off`.
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/settings.json", .data = "{\"defaultThinkingLevel\":\"off\"}" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/models.json", .data = models });

    var env = try H.baseEnv(alloc, home);
    defer env.deinit();

    if (comptime is_win) {
        harness.conpty.screen_cols = cols;
        harness.conpty.screen_rows = rows;
    } else {
        harness.tui.initial_cols = cols;
        harness.tui.initial_rows = rows;
    }

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
        .{ .sleep = 400 },
        .{ .snapshot = "startup" },
        // pi's `app.thinking.cycle` (Shift+Tab): minimal, low, medium, high,
        // then the wrap back to off for a model with no `thinkingLevelMap`.
        .{ .inject = "\x1b[Z" },
        .{ .wait_for = .{ .text = "Thinking level: minimal", .timeout_ms = 15000 } },
        .{ .sleep = 200 },
        .{ .snapshot = "thinking-minimal" },
        .{ .inject = "\x1b[Z" },
        .{ .wait_for = .{ .text = "Thinking level: low", .timeout_ms = 15000 } },
        .{ .sleep = 200 },
        .{ .snapshot = "thinking-low" },
        .{ .inject = "\x1b[Z" },
        .{ .wait_for = .{ .text = "Thinking level: medium", .timeout_ms = 15000 } },
        .{ .sleep = 200 },
        .{ .snapshot = "thinking-medium" },
        .{ .inject = "\x1b[Z" },
        .{ .wait_for = .{ .text = "Thinking level: high", .timeout_ms = 15000 } },
        .{ .sleep = 200 },
        .{ .snapshot = "thinking-high" },
        // The wrap: pi's list ends at the highest level the model supports, so
        // the next press is `off` again -- never pz's `adaptive`.
        .{ .inject = "\x1b[Z" },
        .{ .wait_for = .{ .text = "Thinking level: off", .timeout_ms = 15000 } },
        .{ .sleep = 200 },
        .{ .snapshot = "thinking-off" },
        // pi's `app.model.cycleForward` (Ctrl+P): the first press moves to the
        // next model, `Switched to ${model.name || model.id}`.
        .{ .inject = "\x10" },
        .{ .wait_for = .{ .text = "Switched to Beta Two", .timeout_ms = 15000 } },
        .{ .sleep = 200 },
        .{ .snapshot = "model-beta" },
        .{ .inject = "\x10" },
        .{ .wait_for = .{ .text = "Switched to Alpha One", .timeout_ms = 15000 } },
        .{ .sleep = 200 },
        .{ .snapshot = "model-alpha" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 800 },
    };
    var out = H.runPtyInteractive(alloc, cwd, &env, &.{
        "--pi-profile", profile, "--tui-mode", "regular", "--provider", "acme", "--model", "alpha", "--no-session",
    }, &steps) catch |err| return err;
    defer out.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 8), out.snapshots.len);

    // ── UX-43: one provider, so pi names no provider ──────────────────────
    const startup = lastRow(out.snapshots[0].grid);
    try std.testing.expect(std.mem.indexOf(u8, startup, "alpha") != null);
    try std.testing.expect(std.mem.indexOf(u8, startup, "thinking off") != null);
    try std.testing.expect(std.mem.indexOf(u8, startup, "(acme)") == null);

    // ── UX-42/UX-30: the footer follows the model's own levels ────────────
    const minimal = lastRow(out.snapshots[1].grid);
    try std.testing.expect(std.mem.indexOf(u8, minimal, "alpha • minimal") != null);
    const low = lastRow(out.snapshots[2].grid);
    try std.testing.expect(std.mem.indexOf(u8, low, "alpha • low") != null);
    const medium = lastRow(out.snapshots[3].grid);
    try std.testing.expect(std.mem.indexOf(u8, medium, "alpha • medium") != null);
    const high = lastRow(out.snapshots[4].grid);
    try std.testing.expect(std.mem.indexOf(u8, high, "alpha • high") != null);
    const off = lastRow(out.snapshots[5].grid);
    try std.testing.expect(std.mem.indexOf(u8, off, "alpha • thinking off") != null);
    // pz's own level never appears: pi has no `adaptive`.
    try std.testing.expect(std.mem.indexOf(u8, out.output, "adaptive") == null);

    // ── UX-29: the first Ctrl+P is the next model, not the current one ────
    const beta = lastRow(out.snapshots[6].grid);
    try std.testing.expect(std.mem.indexOf(u8, beta, "beta") != null);
    // `beta` does not reason, so pi's footer shows no level for it.
    try std.testing.expect(std.mem.indexOf(u8, beta, "thinking") == null);
    try std.testing.expect(std.mem.indexOf(u8, beta, "(acme)") == null);
    // A second press comes back to the first model -- one press, one model.
    const alpha = lastRow(out.snapshots[7].grid);
    try std.testing.expect(std.mem.indexOf(u8, alpha, "alpha") != null);
}

// UXF-J / UX-T1: a Pi-profile run whose settings name no `defaultThinkingLevel`
// starts where pi starts. pi's `core/defaults.js`:
//   `export const DEFAULT_THINKING_LEVEL = "medium";`
// and `core/sdk.js`:
//   `thinkingLevel = settingsManager.getDefaultThinkingLevel() ?? DEFAULT_THINKING_LEVEL;`
//   `thinkingLevel = clampThinkingLevel(model, thinkingLevel);`
// so the footer says `alpha • medium`, never pz's `alpha • adaptive` (pi has
// no `adaptive` level at all).
test "UXR2-T1 PTY: a Pi profile with no defaultThinkingLevel starts at pi's medium" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "home/.pz");
    try iog.makePath(tmp.dir, "profile");
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const profile = try iog.realpathAlloc(alloc, tmp.dir, "profile");
    defer alloc.free(profile);

    // `alpha` reasons and has no `thinkingLevelMap`, so pi's supported levels
    // are off..high and `medium` is one of them. `beta` does not reason.
    const models =
        \\{"providers":{"acme":{"baseUrl":"http://127.0.0.1:1/v1","api":"openai-completions","apiKey":"sk-x",
        \\"models":[{"id":"alpha","name":"Alpha One","reasoning":true,"contextWindow":32000,"maxTokens":4096},
        \\{"id":"beta","name":"Beta Two","reasoning":false,"contextWindow":32000,"maxTokens":4096}]}}}
    ;
    // The settings file exists but names no thinking level: pi's own default
    // decides, which is the state the audit captured.
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/settings.json", .data = "{}" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/models.json", .data = models });

    var env = try H.baseEnv(alloc, home);
    defer env.deinit();

    if (comptime is_win) {
        harness.conpty.screen_cols = cols;
        harness.conpty.screen_rows = rows;
    } else {
        harness.tui.initial_cols = cols;
        harness.tui.initial_rows = rows;
    }

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
        .{ .sleep = 400 },
        .{ .snapshot = "startup" },
        // The clamp's own direction: from `medium` the next supported level is
        // `high`, so the cycle proves the start really was `medium`.
        .{ .inject = "\x1b[Z" },
        .{ .wait_for = .{ .text = "Thinking level", .timeout_ms = 15000 } },
        .{ .sleep = 200 },
        .{ .snapshot = "thinking-high" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 800 },
    };
    var out = H.runPtyInteractive(alloc, cwd, &env, &.{
        "--pi-profile", profile, "--tui-mode", "regular", "--provider", "acme", "--model", "alpha", "--no-session",
    }, &steps) catch |err| return err;
    defer out.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 2), out.snapshots.len);
    const startup = lastRow(out.snapshots[0].grid);
    try std.testing.expect(std.mem.indexOf(u8, startup, "alpha • medium") != null);
    // pz's own level never appears in a Pi-profile run.
    try std.testing.expect(std.mem.indexOf(u8, out.output, "adaptive") == null);
    const high = lastRow(out.snapshots[1].grid);
    try std.testing.expect(std.mem.indexOf(u8, high, "alpha • high") != null);
}
