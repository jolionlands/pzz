//! IR8-WIN: the Windows sign-off checklist of the inline (regular) renderer,
//! driven through a ConPTY on the Windows host.
//!
//! `docs/ux/2026-11-03-inline-renderer-plan.md` §7 lists the ten items the
//! owner signs off by hand in a Windows Terminal tab. This file makes the
//! mechanical part of that list mechanical: every test starts the **real**
//! `pz` binary in a pseudo console (no window is ever opened), drives it with
//! keystrokes, and asserts on the **byte stream** the console produced and on
//! the **rendered screen**.
//!
//! Items 1-7 are run by `src/test/ir8_host_kit.zig`, which holds the script
//! and the assertions **once** so that item 8 (the same items under a shell,
//! and under the legacy conhost) reuses them instead of copying them: see
//! `src/test/pty_ir8_host_test.zig` for the `IR8-HOST` rows.
//!
//! What the ConPTY can and cannot show (plan risk R-W1):
//!
//!   * the console re-serialises what the child wrote, so the byte stream is
//!     the *terminal's* stream, not pz's. Every absence check here is paired
//!     with a positive control (the same run in the other layout), so a
//!     stream that never carries the sequence cannot make the check pass by
//!     accident;
//!   * the console does not replay its scrollback, so a line that scrolled
//!     off the top is not in the document the harness can read. What the
//!     stream *does* show is how often a line was written: a line written
//!     once was never redrawn in place, and a line written twice was
//!     replayed by a full redraw.
//!
//! The harness is the ConPTY one (`src/test/pty_conpty.zig`), which hands the
//! child genuine console handles; the provider is the loopback SSE stub, so no
//! real provider is called.
const std = @import("std");
const iog = @import("iog");
const harness = @import("pty_harness.zig");
const kit = @import("pty_win_kit.zig");
const ir8 = @import("ir8_host_kit.zig");

const is_win = ir8.is_win;

/// The harness that gives the child a terminal on both ends.
const H = harness.tui;
const InteractiveStep = H.InteractiveStep;

/// The startup needle: the footer of the Pi profile's TUI.
const ready = "%/";
/// The key that submits a line: a console wants CR.
const enter = "\r";
/// The key that expands every tool block (Pi's `toggleToolOutputExpansion`).
const ctrl_o = "\x0f";

/// The terminal geometry every test pins: both ends, so the emulator parses
/// the stream at the width the child wrapped at.
const cols = ir8.cols;
const rows = ir8.rows;

/// The exit code of a harness run (255 when the child did not exit normally).
const exitedCode = ir8.exitedCode;

// ── 1-7. what the checklist items assert, run on the ConPTY host ─────────────
//
// The item, its keystrokes and its assertions live in `ir8_host_kit.zig`;
// `IR8-HOST <shell> 1-7` run the very same code with a launcher that puts a
// shell (or the legacy conhost) between the console and pz.

test "IR8-WIN 1: an inline start takes no alternate screen and no mouse tracking" {
    // Checklist item 1 and 2: what lets Windows Terminal's own wheel
    // scrolling and drag-select/copy work is that the program never takes
    // the terminal away and never asks for mouse reports. The full-screen run
    // is the positive control, and every line of a sixty-line answer being
    // written exactly once is what proves the inline run appended to the
    // scrollback instead of repainting the screen.
    try ir8.hostItem(.win_conpty, .item1);
}

test "IR8-WIN 2: a 150-line reply is written once and scrolls, it is not redrawn in place" {
    // Checklist item 2: a reply of 150 lines leaves the earlier lines in the
    // terminal's own scrollback, so the owner can drag-select and copy them.
    try ir8.hostItem(.win_conpty, .item2);
}

test "IR8-WIN 3: streaming rewrites no chat row and the footer keeps its rows" {
    // Checklist item 3: during the stream the footer does not flicker and the
    // chat rows above it are never rewritten.
    try ir8.hostItem(.win_conpty, .item3);
}

test "IR8-WIN 4: a narrower and a wider resize redraw once each and keep the history" {
    // Checklist item 4: dragging the window narrower and wider gives one
    // redraw each, no stray fragments, and the history is intact.
    try ir8.hostItem(.win_conpty, .item4);
}

test "IR8-WIN 5: /settings, /model and /resume open in the editor slot and Esc restores the editor" {
    // Checklist item 5: the three selectors appear in the editor's slot, and
    // Esc puts the editor back. The conversation above the slot never
    // changes.
    try ir8.hostItem(.win_conpty, .item5);
}

test "IR8-WIN 6: / opens the menu under the editor, Esc closes it, no chat row changes" {
    // Checklist item 6: the slash menu appears under the editor and
    // disappears on Esc; the chat above it never changes.
    try ir8.hostItem(.win_conpty, .item6);
}

test "IR8-WIN 7: Ctrl+C twice leaves the footer and the editor and prints the resume hint" {
    // Checklist item 7: the footer and the editor box stay in the scrollback,
    // the prompt returns one row below them, and the dim resume line is
    // printed.
    try ir8.hostItem(.win_conpty, .item7);
}

// ── 8. Ctrl+O above the viewport ─────────────────────────────────────────────

test "IR8-WIN 8: Ctrl+O expanding a tool block above the viewport redraws once" {
    // Checklist item 9: expanding a tool block that has scrolled off gives
    // one full clear-and-redraw and no duplicated history.
    //
    // The tool call comes first and the answer is long enough to push the
    // tool block above the viewport, so the expansion changes a row the
    // terminal cannot rewrite: Pi answers it with a full redraw.
    // The ConPTY harness exists only on Windows: off it the whole body is
    // not analysed, so the Windows-only harness fields need not exist.
    if (comptime !is_win) return error.SkipZigTest;
    const alloc = std.testing.allocator;

    // The tool call: a `read` of a file with twenty lines, so the collapsed
    // row shows ten of them and the expanded row all twenty.
    const call = try kit.toolCallTurn(alloc, "read", "{\"path\":\"data.txt\"}", "call_1");
    defer alloc.free(call);
    const answer_lines: usize = 60;
    var bufs: [answer_lines][24]u8 = undefined;
    var texts: [answer_lines][]const u8 = undefined;
    for (0..answer_lines) |i| texts[i] = try std.fmt.bufPrint(&bufs[i], "IR8T{d}.\n\n", .{i});
    const answer_turn = try kit.textTurn(alloc, &texts);
    defer alloc.free(answer_turn);

    var fx = try ir8.Fixture.init(alloc, &.{ call, answer_turn });
    defer fx.deinit();
    var file_text: [20 * 8]u8 = undefined;
    var file_len: usize = 0;
    for (0..20) |i| {
        file_len += (try std.fmt.bufPrint(file_text[file_len..], "IR8F{d}\n", .{i})).len;
    }
    try fx.writeFile("data.txt", file_text[0..file_len]);
    var env = try H.baseEnv(alloc, fx.home);
    defer env.deinit();
    harness.conpty.screen_cols = cols;
    harness.conpty.screen_rows = rows;

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
        .{ .inject = "go" ++ enter },
        .{ .wait_for = .{ .text = "IR8T59.", .timeout_ms = 40000 } },
        .{ .sleep = 600 },
        .{ .snapshot = "before" },
        .{ .inject = ctrl_o },
        .{ .sleep = 1200 },
        .{ .snapshot = "after" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 900 },
    };
    const thread = try std.Thread.spawn(.{}, kit.Stub.serve, .{&fx.stub});
    var out = H.runPtyInteractive(alloc, fx.cwd, &env, fx.argv(), &steps) catch |err| {
        fx.stub.pokeJoin(thread);
        return err;
    };
    defer out.deinit(alloc);
    fx.stub.pokeJoin(thread);

    try std.testing.expectEqual(@as(usize, 2), out.snapshots.len);
    const before = out.snapshots[0].grid;
    const after = out.snapshots[1].grid;

    // The answer is on the screen, and the tool block is not any more: it
    // scrolled off the top.
    try std.testing.expect(std.mem.indexOf(u8, before, "IR8T59.") != null);
    try std.testing.expect(std.mem.indexOf(u8, before, "IR8F19") == null);
    try std.testing.expect(std.mem.indexOf(u8, after, "IR8T59.") != null);
    try std.testing.expect(std.mem.indexOf(u8, kit.lastRow(after), "%") != null);

    // Exactly one full clear-and-redraw: the scrollback was cleared once,
    // and the answer was replayed exactly once with it.
    const redraws = kit.count(out.output, "\x1b[3J");
    if (redraws != 1) {
        std.debug.print("IR8-WIN 8: the stream carries {d} scrollback clears (expected 1)\n", .{redraws});
        return error.TestUnexpectedResult;
    }
    const first_line = kit.count(out.output, "IR8T0.");
    if (first_line != 2) {
        std.debug.print("IR8-WIN 8: the first answer line was written {d} times (expected 2: the answer and one redraw)\n", .{first_line});
        return error.TestUnexpectedResult;
    }
}

// ── 9. --native is unchanged ─────────────────────────────────────────────────

test "IR8-WIN 9: --native still behaves as before" {
    // Checklist item 10: the native pz is untouched by the inline renderer.
    // It starts its own TUI, keeps its own layout and exits cleanly on the
    // same Ctrl+C Ctrl+C.
    // The ConPTY harness exists only on Windows: off it the whole body is
    // not analysed, so the Windows-only harness fields need not exist.
    if (comptime !is_win) return error.SkipZigTest;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "home/.pz");
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);

    var env = try H.baseEnv(alloc, home);
    defer env.deinit();
    harness.conpty.screen_cols = cols;
    harness.conpty.screen_rows = rows;

    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = "0.0%", .timeout_ms = 20000 } },
        .{ .sleep = 600 },
        .{ .snapshot = "native" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 1200 },
    };
    var out = H.runPtyInteractive(alloc, cwd, &env, &.{
        "--native", "--no-config", "--no-session",
    }, &steps) catch |err| return err;
    defer out.deinit(alloc);

    // The native run ends on its own, cleanly.
    try std.testing.expectEqual(@as(u8, 0), exitedCode(out.term));
    try std.testing.expectEqual(@as(usize, 1), out.snapshots.len);
    const grid = out.snapshots[0].grid;
    try std.testing.expect(grid.len != 0);
    // The native TUI is on the screen: it has its own footer.
    try std.testing.expect(std.mem.indexOf(u8, grid, "%") != null);
}
