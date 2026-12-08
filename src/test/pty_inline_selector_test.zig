//! IR-4: a selector in a Pi-profile `--tui-mode regular` run is part of the
//! document, in the editor's slot, exactly as Pi's interactive mode replaces
//! the editor component (`showSelector`, `im:3979-4000`). It is not a cell
//! frame painted over the chat, and it needs neither the alternate screen nor
//! absolute cursor addressing.
//!
//! A real `pz` binary is driven through a terminal (ConPTY on Windows, where
//! the child gets genuine console handles; forkpty on POSIX). The assertions:
//!
//!   * `/model` puts the selector's title and rows on screen;
//!   * `/settings` does the same with pi's settings list;
//!   * Esc closes each of them and the editor block comes back byte-identical,
//!     with the conversation still in the document (nothing above the slot was
//!     ever repainted);
//!   * the run never enters the alternate screen and never clears the
//!     scrollback, and (where the harness sees the child's own bytes, i.e. on
//!     a pty) never addresses the cursor by absolute row/column: regular mode
//!     only moves it relative to where it is (plan hard rule 2).
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const vscreen = @import("../modes/tui/vscreen.zig");
const harness = @import("pty_harness.zig");
const stream = @import("pty_stream_test.zig");

const is_win = builtin.os.tag == .windows;

/// The harness that gives the child a terminal on both ends.
const H = harness.tui;
const InteractiveStep = H.InteractiveStep;
const SlowSse = stream.SlowSse;

/// The startup needle: the Pi profile shows its short help line, the ConPTY
/// screen the footer.
const ready = if (is_win) "%/" else "startup help";
/// The key that submits a line: a console wants CR, a pty wants LF.
const enter = if (is_win) "\r" else "\n";

/// The terminal geometry the test assumes. Both ends are pinned to it so the
/// emulator parses the stream at the width the child wrapped at.
const cols: u16 = 120;
const rows: u16 = 40;

/// The answer the stub streams: it must still be in the document after the
/// selectors have opened and closed.
const answer = "ANSWERONE";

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

/// The index of the last rule row of a grid (`textGrid`, one row per line).
fn lastRuleRow(grid: []const u8) ?usize {
    var found: ?usize = null;
    var it = std.mem.splitScalar(u8, grid, '\n');
    var i: usize = 0;
    while (it.next()) |row| : (i += 1) {
        if (isRuleRow(row)) found = i;
    }
    return found;
}

/// The bottom block of a grid: the editor box's rule rows and everything
/// under them (the footer). Two snapshots with the same bottom block show the
/// same editor.
fn bottomBlock(grid: []const u8) []const u8 {
    const at = lastRuleRow(grid) orelse return "";
    var it = std.mem.splitScalar(u8, grid, '\n');
    var i: usize = 0;
    var offset: usize = 0;
    while (it.next()) |row| : (i += 1) {
        if (i == at) return grid[offset..];
        offset += row.len + 1;
    }
    return "";
}

/// The last non-empty row of a grid: the footer's second line.
fn lastRow(grid: []const u8) []const u8 {
    var found: []const u8 = "";
    var it = std.mem.splitScalar(u8, grid, '\n');
    while (it.next()) |row| {
        if (row.len != 0) found = row;
    }
    return found;
}

/// The number of absolute cursor addresses (`ESC[<row>;<col>H`) in `bytes`.
/// pz's regular-mode renderer never writes one: it moves the cursor only
/// relative to where the hardware cursor already is.
fn countCup(bytes: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, bytes, i, "\x1b[")) |at| {
        var j = at + 2;
        var semi = false;
        while (j < bytes.len and (std.ascii.isDigit(bytes[j]) or bytes[j] == ';')) : (j += 1) {
            if (bytes[j] == ';') semi = true;
        }
        if (semi and j < bytes.len and bytes[j] == 'H') n += 1;
        i = at + 2;
    }
    return n;
}

test "IR4 PTY: /model and /settings open in the editor slot with no alt screen, and Esc restores the editor" {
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

    // One paragraph, streamed as one delta of its own.
    const chunks = [_][]const u8{answer ++ " from the stub\\n\\n"};

    var stub = SlowSse{
        .server = try (try iog.net.parseIp("127.0.0.1", 0)).listen(iog.get(), .{ .reuse_address = true }),
        .gap_ms = 15,
        .words = &.{},
        .raw = &chunks,
    };
    defer stub.server.deinit(iog.get());
    // Two models, so the model selector has a list and not only a title.
    const models = try std.fmt.allocPrint(
        alloc,
        "{{\"providers\":{{\"acme\":{{\"baseUrl\":\"http://127.0.0.1:{d}/v1\",\"api\":\"openai-completions\",\"apiKey\":\"sk-x\"," ++
            "\"models\":[{{\"id\":\"alpha\",\"contextWindow\":32000,\"maxTokens\":4096}}," ++
            "{{\"id\":\"beta\",\"contextWindow\":32000,\"maxTokens\":4096}}]}}}}}}",
        .{stub.port()},
    );
    defer alloc.free(models);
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

    const thread = try std.Thread.spawn(.{}, SlowSse.serve, .{&stub});
    const steps = [_]InteractiveStep{
        .{ .wait_for = .{ .text = ready, .timeout_ms = 20000 } },
        .{ .inject = "go" ++ enter },
        .{ .wait_for = .{ .text = answer, .timeout_ms = 30000 } },
        .{ .sleep = 600 },
        .{ .snapshot = "editor" },
        // Pi's model selector, in the editor's slot.
        .{ .inject = "/model" ++ enter },
        .{ .wait_for = .{ .text = "Select Model", .timeout_ms = 15000 } },
        .{ .sleep = 300 },
        .{ .snapshot = "model" },
        .{ .inject = "\x1b" },
        .{ .sleep = 500 },
        .{ .snapshot = "after_model" },
        // Pi's settings list, the same way.
        .{ .inject = "/settings" ++ enter },
        .{ .wait_for = .{ .text = "Auto-compact", .timeout_ms = 15000 } },
        .{ .sleep = 300 },
        .{ .snapshot = "settings" },
        .{ .inject = "\x1b" },
        .{ .sleep = 500 },
        .{ .snapshot = "after_settings" },
        .{ .inject = "\x03\x03" },
        .{ .sleep = 800 },
    };
    var out = H.runPtyInteractive(alloc, cwd, &env, &.{
        "--pi-profile", profile, "--tui-mode", "regular", "--provider", "acme", "--model", "alpha", "--no-session",
    }, &steps) catch |err| {
        stub.pokeJoin(thread);
        return err;
    };
    defer out.deinit(alloc);
    stub.pokeJoin(thread);

    // ── the run never takes the terminal away, and never addresses a cell
    // by absolute row/column ─────────────────────────────────────────────
    //
    // The POSIX harness hands back the child's own bytes as `raw`; a console
    // already replays the screen as VT, which is its `output`. On POSIX
    // `output` is ANSI-stripped text — one copy of a row per *write*, so a row
    // that is legitimately rewritten (the editor, the footer) appears there
    // once per frame and no terminal ever received it that way (the same rule
    // as `IR1 PTY ...`, pty_inline_test.zig).
    const stream_bytes = if (comptime is_win) out.output else out.raw;
    try std.testing.expect(std.mem.indexOf(u8, stream_bytes, "\x1b[?1049h") == null);
    try std.testing.expect(std.mem.indexOf(u8, stream_bytes, "\x1b[?1049l") == null);
    // Regular mode moves the cursor only relative to where it is and never
    // clears the scrollback (plan rules 2 and 3): `ESC[3J` belongs to pi's
    // full-redraw sequence, which would replay the whole conversation.
    try std.testing.expectEqual(@as(usize, 0), count(stream_bytes, "\x1b[3J"));
    // The absolute-cursor-address check needs the child's own bytes, which a
    // pty hands to the harness, so on POSIX the check is on them. The Windows
    // console re-renders the screen with its own cursor addressing whatever the
    // child wrote (a regular-mode dump is full of `ESC[<row>;<col>H` that pz
    // never emitted), so there the same rule is proven where the frame bytes
    // are still the child's: every `drawMain` frame of the unit tests
    // (`IR4 drawMain: ...`) goes through `hasCup`, and this run proves it at
    // the terminal, where opening and closing the selectors leaves every row
    // above the slot untouched.
    if (comptime !is_win) {
        try std.testing.expectEqual(@as(usize, 0), countCup(stream_bytes));
    }

    try std.testing.expectEqual(@as(usize, 5), out.snapshots.len);
    const editor = out.snapshots[0].grid;
    const model = out.snapshots[1].grid;
    const after_model = out.snapshots[2].grid;
    const settings = out.snapshots[3].grid;
    const after_settings = out.snapshots[4].grid;

    // The conversation is in the document before any selector opens.
    try std.testing.expect(std.mem.indexOf(u8, editor, answer) != null);
    const bottom = bottomBlock(editor);
    try std.testing.expect(bottom.len != 0);

    // ── /model: the selector's text is on screen, the editor's rows are not ─
    try std.testing.expect(std.mem.indexOf(u8, model, "Select Model") != null);
    try std.testing.expect(std.mem.indexOf(u8, model, "beta") != null);
    try std.testing.expect(std.mem.indexOf(u8, model, answer) != null);
    // The editor's box is not in the document while the selector owns the
    // slot: no rule row of the editor is left above the footer.
    try std.testing.expect(lastRuleRow(model) == null);
    // The footer stays the last block.
    try std.testing.expect(std.mem.indexOf(u8, lastRow(model), "%") != null);

    // ── Esc puts the editor back, with the conversation intact ─────────────
    try std.testing.expect(std.mem.indexOf(u8, after_model, "Select Model") == null);
    try std.testing.expect(std.mem.indexOf(u8, after_model, answer) != null);
    try std.testing.expectEqualStrings(bottom, bottomBlock(after_model));

    // ── /settings: pi's settings list, in the same slot ─────────────────────
    try std.testing.expect(std.mem.indexOf(u8, settings, "Auto-compact") != null);
    try std.testing.expect(std.mem.indexOf(u8, settings, answer) != null);
    try std.testing.expect(lastRuleRow(settings) == null);

    // ── and Esc brings the editor back again ───────────────────────────────
    try std.testing.expect(std.mem.indexOf(u8, after_settings, "Auto-compact") == null);
    try std.testing.expect(std.mem.indexOf(u8, after_settings, answer) != null);
    try std.testing.expectEqualStrings(bottom, bottomBlock(after_settings));

    // Read the whole stream as a terminal: the answer is in the document once,
    // and opening and closing the selectors never replayed it.
    var vs = try vscreen.VScreen.init(alloc, cols, rows);
    defer vs.deinit();
    vs.feed(stream_bytes);
    const doc = try vs.docText(alloc);
    defer alloc.free(doc);
    try std.testing.expectEqual(@as(usize, 1), count(doc, answer));
    // The footer is still the last frame row the run drew, and the exit left
    // the transcript in the scrollback above the resume hint.
    try std.testing.expect(std.mem.indexOf(u8, doc, "To resume this session:") != null);
}
