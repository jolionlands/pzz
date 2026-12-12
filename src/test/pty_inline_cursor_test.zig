//! IR-5: the cursor in a Pi-profile `--tui-mode regular` run is Pi's.
//!
//! D2: pi hides the hardware cursor and draws the cell under the editor's
//! cursor in reverse video (`tui:1087-1094`, `edit:437-460`); it shows the
//! terminal's own cursor instead when `showHardwareCursor` or
//! `PI_HARDWARE_CURSOR=1` asks for it (`core/settings-manager.js:1089-1091`).
//! Either way the hardware cursor is *moved* to the editor's cursor cell on
//! every frame, so an IME candidate window opens in the editor
//! (`positionHardwareCursor`, `tms:564-593`).
//!
//! A real `pz` binary is driven through a terminal: the ConPTY on Windows,
//! where the child gets genuine console handles, and forkpty on POSIX. The same
//! short session runs twice — once with the environment as it is, once with
//! `PI_HARDWARE_CURSOR=1` — and both runs type `hi` into the editor without
//! submitting anything.
//!
//! What the assertions read:
//!
//!   * the typed text is in the editor's row on the screen;
//!   * the frame carries a reverse-video cell (`ESC[7m`, pi's
//!     `FAKE_CURSOR_START`) right after the text: pi's fake cursor. It is the
//!     only reverse-video cell pz draws in regular mode;
//!   * with `PI_HARDWARE_CURSOR=1` there is no reverse-video cell at all: the
//!     terminal's own cursor marks the cell instead, which is what the frames
//!     do with `ESC[?25h` where they otherwise write `ESC[?25l`;
//!   * typing moves that cell without replaying the document: the rows above
//!     the editor box are byte-identical before and after the keystrokes.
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

/// The terminal geometry: wide enough that the footer is two rows and the
/// document starts at the top of the screen.
const cols: u16 = 120;
const rows: u16 = 40;

fn count(haystack: []const u8, needle: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, haystack, i, needle)) |at| {
        n += 1;
        i = at + needle.len;
    }
    return n;
}

/// True when the whole row is the editor box's rule (`─`). Pi's editor draws
/// one above and one below the editor; a selector's box has corners and a
/// title, so neither of its borders is a rule.
fn isRuleRow(row: []const u8) bool {
    if (row.len == 0) return false;
    var view = std.unicode.Utf8View.init(row) catch return false;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp != 0x2500) return false;
    }
    return true;
}

/// Everything above the editor's top border: the conversation and the startup
/// panel. Typing may not touch any of it.
fn documentAbove(grid: []const u8) []const u8 {
    var offset: usize = 0;
    var it = std.mem.splitScalar(u8, grid, '\n');
    while (it.next()) |row| {
        if (isRuleRow(row)) return grid[0..offset];
        offset += row.len + 1;
    }
    return grid;
}

/// The editor's first text row: the row directly under the editor box's top
/// border (the first all-`─` row of the grid).
fn editorRow(grid: []const u8) ?[]const u8 {
    var seen_border = false;
    var it = std.mem.splitScalar(u8, grid, '\n');
    while (it.next()) |row| {
        if (!seen_border) {
            if (isRuleRow(row)) seen_border = true;
            continue;
        }
        return row;
    }
    return null;
}

/// One run of the session: the terminal's byte stream and the snapshots.
const Session = struct {
    out: H.InteractiveOut,
    /// The bytes a terminal emulator has to be fed to see what the user saw:
    /// the child's own stream on a pty; the console's replay of the screen on a
    /// ConPTY. Both carry the reverse-video cell.
    ///
    /// On POSIX that stream is `InteractiveOut.raw`. The forkpty harness also
    /// keeps `output`, but that one is the *ANSI-stripped* text it searches
    /// for `wait_for` needles (`pty_posix.zig:2111-2117`, `pty_screen.zig:52`):
    /// every escape sequence is dropped on the way in, so no SGR — and so no
    /// `ESC[7m` — ever appears in it. A ConPTY has no such buffer: its
    /// `output` is what the console re-emits, escapes included
    /// (`pty_conpty.zig:563`), so the Windows run keeps reading that.
    bytes: []const u8,

    fn deinit(self: *Session, alloc: std.mem.Allocator) void {
        self.out.deinit(alloc);
        self.* = undefined;
    }
};

/// Run the same short session: wait for the editor, type `hi`, quit.
fn session(
    alloc: std.mem.Allocator,
    tmp: *std.testing.TmpDir,
    cwd: []const u8,
    profile: []const u8,
    home: []const u8,
    hardware_cursor: bool,
) !Session {
    var env = try H.baseEnv(alloc, home);
    defer env.deinit();
    // D2: `PI_HARDWARE_CURSOR=1` is pi's own switch for the terminal's cursor;
    // the setting would do the same through settings.json.
    if (hardware_cursor) try env.put("PI_HARDWARE_CURSOR", "1");
    _ = tmp;

    if (comptime is_win) {
        harness.conpty.screen_cols = cols;
        harness.conpty.screen_rows = rows;
    } else {
        harness.tui.initial_cols = cols;
        harness.tui.initial_rows = rows;
    }

    const fill: [cols - 3]u8 = @splat('k');
    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
        // Long enough for the startup panel (and the changelog note pz prints
        // once) to be on the screen and settled: the snapshots below compare
        // the document, and only the keystrokes may change it.
        .{ .sleep = 1500 },
        .{ .snapshot = "empty" },
        .{ .inject = "hi" },
        .{ .sleep = 700 },
        .{ .snapshot = "typed" },
        // Fill the rest of the first editor row, then move back onto the first
        // glyph of the next row. Up should now reach column zero of row one.
        .{ .inject = "\x1b[200~" ++ fill ++ "Z\x1b[201~" },
        .{ .wait_for = .{ .text = "kkkkkkkk", .timeout_ms = 3000 } },
        .{ .inject = "\x1b[D\x1b[AX" },
        .{ .wait_for = .{ .text = "Xhikk", .timeout_ms = 3000 } },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 800 },
    };
    const out = try H.runPtyInteractive(alloc, cwd, &env, &.{
        "--pi-profile", profile, "--tui-mode", "regular", "--provider", "acme", "--model", "m", "--no-session",
    }, &steps);
    return .{ .out = out, .bytes = if (comptime is_win) out.output else out.raw };
}
test "IR5 ConPTY: the editor cursor is a reverse-video cell, and PI_HARDWARE_CURSOR=1 shows the terminal's own cursor" {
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

    try writeProfile(&tmp);

    // ── the default: pi's own cursor ───────────────────────────────────────
    var plain = try session(alloc, &tmp, cwd, profile, home, false);
    defer plain.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), plain.out.snapshots.len);
    const plain_empty = plain.out.snapshots[0].grid;
    const plain_typed = plain.out.snapshots[1].grid;

    // The typed characters are in the editor's row, and typing did not touch
    // the document above it: the frames only rewrote the editor's own row.
    const plain_row = editorRow(plain_typed) orelse {
        std.debug.print("IR5: the editor row is missing from the screen:\n{s}\n", .{plain_typed});
        return error.TestUnexpectedResult;
    };
    try std.testing.expectEqualStrings(" hi", std.mem.trimEnd(u8, plain_row, " "));
    try std.testing.expectEqualStrings(documentAbove(plain_empty), documentAbove(plain_typed));

    // pi's fake cursor: the frame draws the cell under the cursor in reverse
    // video. The editor's cursor is at the end of the typed text, so the cell
    // is the space pi adds there ("add highlighted space", `edit:455-460`), and
    // the frame writes `ESC[7m` + that space right after the text.
    if (std.mem.indexOf(u8, plain.bytes, " hi\x1b[7m ") == null) {
        std.debug.print("IR5: no reverse-video cursor cell after the typed text. ESC[7m runs: {d}\n", .{count(plain.bytes, "\x1b[7m")});
        return error.TestUnexpectedResult;
    }
    // It is a reverse-video cell of the editor, not of anything else: no other
    // part of a regular-mode document is drawn in reverse video, and the run's
    // only reverse-video runs are the editor's own frames (the empty editor
    // carries one too, before the first keystroke).
    try std.testing.expect(count(plain.bytes, "\x1b[7m") >= 1);
    // Every frame of the session hides the terminal's cursor: the fake cell is
    // what marks the cursor (`ESC[?25l`). The one `ESC[?25h` is the teardown,
    // which puts the cursor back for the shell (`tui:646`).
    try std.testing.expectEqual(@as(usize, 1), count(plain.bytes, "\x1b[?25h"));

    // ── PI_HARDWARE_CURSOR=1: the terminal's own cursor ───────────────────
    var shown = try session(alloc, &tmp, cwd, profile, home, true);
    defer shown.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), shown.out.snapshots.len);
    const shown_empty = shown.out.snapshots[0].grid;
    const shown_typed = shown.out.snapshots[1].grid;

    // The editor shows the same text, so the only difference between the two
    // runs is the cursor. (The document above the editor is not compared across
    // runs: pz's one-time changelog note belongs to the first run of a home.)
    const shown_row = editorRow(shown_typed) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(" hi", std.mem.trimEnd(u8, shown_row, " "));
    try std.testing.expectEqualStrings(documentAbove(shown_empty), documentAbove(shown_typed));

    // No fake cursor at all: with the hardware cursor shown, pi drops the
    // reverse-video cell (`resolveFakeCursors`) and the terminal draws the
    // cursor on the same cell instead.
    if (count(shown.bytes, "\x1b[7m") != 0) {
        std.debug.print("IR5: PI_HARDWARE_CURSOR=1 still drew {d} reverse-video cell(s)\n", .{count(shown.bytes, "\x1b[7m")});
        return error.TestUnexpectedResult;
    }

    // Both runs leave the same document on the screen, including the editor's
    // own row: the cursor is drawn on the cell, never as an extra character.
    try std.testing.expectEqualStrings(plain_row, shown_row);
}

fn writeProfile(tmp: *std.testing.TmpDir) !void {
    // A provider and a model so the run has somewhere to submit to; nothing is
    // submitted, so no request is made.
    const models =
        "{\"providers\":{\"acme\":{\"baseUrl\":\"http://127.0.0.1:1/v1\",\"api\":\"openai-completions\",\"apiKey\":\"sk-x\"," ++
        "\"models\":[{\"id\":\"m\",\"contextWindow\":32000,\"maxTokens\":4096}]}}}";
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/settings.json", .data = "{}" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/models.json", .data = models });
}

test "PZZ word shortcuts move and delete in both directions in the Pi editor" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "home/.pz");
    try iog.makePath(tmp.dir, "profile");
    try writeProfile(&tmp);
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const profile = try iog.realpathAlloc(alloc, tmp.dir, "profile");
    defer alloc.free(profile);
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
        .{ .inject = "apple berry cedar" },
        .{ .wait_for = .{ .text = "apple berry cedar", .timeout_ms = 5000 } },
        // Alt+Left twice, Alt+Delete, then type a replacement.
        .{ .inject = "\x1b[1;3D\x1b[1;3D\x1b[3;3~pear" },
        .{ .wait_for = .{ .text = "apple pear cedar", .timeout_ms = 5000 } },
        // Alt+Right, Alt+Backspace. Keep the cursor before the last word.
        .{ .inject = if (is_win) "\x1b[1;3C\x1b\x08" else "\x1b[1;3C\x1b\x7f" },
        .{ .wait_for = .{ .text = "apple cedar", .timeout_ms = 5000 } },
        .{ .snapshot = "deleted" },
        // A fresh suffix proves Ctrl+Y restored the word at the cursor.
        // POSIX wait_for can match a previous frame in accumulated output.
        .{ .inject = "\x19oak " },
        .{ .wait_for = .{ .text = "apple pear oak cedar", .timeout_ms = 5000 } },
        .{ .snapshot = "restored" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 800 },
    };
    var out = try H.runPtyInteractive(alloc, cwd, &env, &.{
        "--pi-profile", profile, "--tui-mode", "regular", "--provider", "acme", "--model", "m", "--no-session",
    }, &steps);
    defer out.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), out.snapshots.len);
    for (out.snapshots, [_][]const u8{ "apple cedar", "apple pear oak cedar" }) |snap, expected| {
        const row = editorRow(snap.grid) orelse return error.TestUnexpectedResult;
        try std.testing.expect(std.mem.indexOf(u8, row, expected) != null);
    }
}
