//! WB1: a turn that runs several tools must leave no stale copy of the
//! editor's "Working" border in the document (scrollback plus screen).
//!
//! The owner's Windows screenshot shows a border row left behind after each
//! tool row. Two hypotheses, which the failure output tells apart:
//!
//!   (A) a full redraw (`ESC[2J ESC[H ESC[3J` plus a replay) whose clear lands
//!       in scrollback on that host: the counts of `ESC[2J`/`ESC[3J` in the
//!       stream are then non-zero, about one per tool row;
//!   (B) cursor drift from a stray write or a width mismatch: the counts are
//!       zero and the stripped stream holds text that is not frame content
//!       (`warning:` lines).
//!
//! The document is read from the child's own bytes (`raw` on POSIX, the
//! console's VT stream on ConPTY), as `pty_inline_test.zig` explains.
const std = @import("std");
const builtin = @import("builtin");
const vscreen = @import("../modes/tui/vscreen.zig");
const harness = @import("pty_harness.zig");
const kit = @import("pty_win_kit.zig");
const ir8 = @import("ir8_host_kit.zig");

const is_win = builtin.os.tag == .windows;
const H = harness.tui;
const InteractiveStep = H.InteractiveStep;
const ready = if (is_win) "%/" else "startup help";
const enter = if (is_win) "\r" else "\n";
const cols: u16 = 80;

/// How many rows of `doc` hold `needle`.
fn rowsWith(doc: []const u8, needle: []const u8) usize {
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, doc, '\n');
    while (it.next()) |row| {
        if (std.mem.indexOf(u8, row, needle) != null) n += 1;
    }
    return n;
}

/// The stream with CSI, OSC and two-byte escapes removed, so text that is not
/// frame content can be searched for.
fn stripEscapes(alloc: std.mem.Allocator, s: []const u8) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] != 0x1b) {
            try out.append(alloc, s[i]);
            continue;
        }
        if (i + 1 >= s.len) break;
        const k = s[i + 1];
        if (k == '[') {
            i += 2;
            while (i < s.len and !(s[i] >= 0x40 and s[i] <= 0x7e)) i += 1;
        } else if (k == ']') {
            i += 2;
            while (i < s.len and s[i] != 0x07 and !(s[i] == 0x1b and i + 1 < s.len and s[i + 1] == '\\')) i += 1;
            if (i < s.len and s[i] == 0x1b) i += 1;
        } else {
            i += 1;
        }
    }
    return out.toOwnedSlice(alloc);
}


/// The SSE `data:` line of one assistant message with `n` parallel bash calls
/// (`sleep 3`), each its own entry of `tool_calls`.
fn batchLine(a: std.mem.Allocator, n: usize) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, "data: {\"id\":\"b\",\"object\":\"chat.completion.chunk\",\"created\":0,\"model\":\"stub\",\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"tool_calls\":[");
    for (0..n) |i| {
        if (i != 0) try out.append(a, ',');
        const piece = try std.fmt.allocPrint(a, "{{\"index\":{d},\"id\":\"bc{d}\",\"type\":\"function\",\"function\":{{\"name\":\"bash\",\"arguments\":\"{{\\\"command\\\":\\\"sleep 3; echo WB1B{d}\\\"}}\"}}}}", .{ i, i, i });
        defer a.free(piece);
        try out.appendSlice(a, piece);
    }
    try out.appendSlice(a, "]},\"finish_reason\":\"tool_calls\"}]}");
    return out.toOwnedSlice(a);
}

/// Document rows that start with a border rule (the Working box's rows, and
/// the editor's two rules on the final screen).
fn ruleRows(doc: []const u8) usize {
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, doc, '\n');
    while (it.next()) |row| {
        if (std.mem.startsWith(u8, row, "\u{2500}\u{2500}")) n += 1;
    }
    return n;
}

fn run(n_tools: usize, rows: u16, batch: usize) !void {
    const alloc = std.testing.allocator;
    var turn_bufs: [24][]u8 = undefined;
    var made: usize = 0;
    defer for (turn_bufs[0..made]) |t| alloc.free(t);
    var turns: [25][]const u8 = undefined;
    std.debug.assert(n_tools <= 24);
    var batch_turn: ?[]u8 = null;
    defer if (batch_turn) |b| alloc.free(b);
    if (batch != 0) {
        batch_turn = try batchLine(alloc, batch);
        turns[0] = batch_turn.?;
    }
    if (batch == 0) {
    for (0..n_tools) |i| {
        var id: [16]u8 = undefined;
        const idn = try std.fmt.bufPrint(&id, "call_{d}", .{i});
        turn_bufs[i] = try kit.toolCallTurn(alloc, "read", "{\"path\":\"data.txt\"}", idn);
        made += 1;
        turns[i] = turn_bufs[i];
    }
    }
    const final_turn = try kit.textTurn(alloc, &.{"WB1 final answer.\n"});
    defer alloc.free(final_turn);
    if (batch == 0) turns[n_tools] = final_turn;
    const n_turns: usize = if (batch != 0) 2 else n_tools + 1;
    if (batch != 0) turns[1] = final_turn;

    var fx = try ir8.Fixture.init(alloc, turns[0..n_turns]);
    defer fx.deinit();
    try fx.writeFile("data.txt", "WB1F0\nWB1F1\nWB1F2\n");
    var env = try H.baseEnv(alloc, fx.home);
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
        .{ .inject = "go" ++ enter },
        .{ .wait_for = .{ .text = "WB1 final answer", .timeout_ms = 60000 } },
        .{ .sleep = 1500 },
        .{ .snapshot = "end" },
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

    const bytes = if (comptime is_win) out.output else out.raw;
    var vs = try vscreen.VScreen.init(alloc, cols, rows);
    defer vs.deinit();
    vs.feed(bytes);
    const doc = try vs.docText(alloc);
    defer alloc.free(doc);

    try std.testing.expectEqual(@as(usize, 1), out.snapshots.len);
    const grid = out.snapshots[0].grid;
    // Non-vacuous: the turn ran to its end and its answer is in the document.
    try std.testing.expect(std.mem.indexOf(u8, doc, "WB1 final answer") != null);

    const doc_working = rowsWith(doc, "Working");
    const grid_working = rowsWith(grid, "Working");
    const clears = kit.count(bytes, "\x1b[2J");
    const clears3 = kit.count(bytes, "\x1b[3J");
    const stream_working = kit.count(bytes, "Working");
    // Positive control: the box did draw "Working" while the turn ran, so a
    // zero above is not a stream that never carried the label.
    std.debug.print("WB1 control ({s}): stream mentions Working {d} times\n", .{ @tagName(builtin.os.tag), stream_working });
    try std.testing.expect(stream_working > 0);
    if (doc_working != 0 or grid_working != 0) {
        const stripped = try stripEscapes(alloc, bytes);
        defer alloc.free(stripped);
        std.debug.print(
            "WB1 FAIL ({s}, {d}x{d}, {d} tools): 'Working' rows: document {d}, final screen {d}; stream mentions {d}\n" ++
                "WB1 counts: ESC[2J={d} ESC[3J={d} scrollback rows={d} stream bytes={d}\n",
            .{ @tagName(builtin.os.tag), cols, rows, n_tools, doc_working, grid_working, stream_working, clears, clears3, vs.scrollback.items.len, bytes.len },
        );
        for ([_][]const u8{ "warning:", "error:", "debug:", "info:", "warn" }) |needle| {
            var at: usize = 0;
            var shown: usize = 0;
            while (std.mem.indexOfPos(u8, stripped, at, needle)) |p| : (at = p + needle.len) {
                if (shown >= 3) break;
                shown += 1;
                const lo = p -| 60;
                const hi = @min(stripped.len, p + 100);
                std.debug.print("WB1 stray text '{s}': {s}\n", .{ needle, stripped[lo..hi] });
            }
        }
        std.debug.print("WB1 summary ({s}, {d}x{d}, batch {d}): ESC[2J={d} ESC[3J={d} Working rows={d} rule rows={d}\n", .{ @tagName(builtin.os.tag), cols, rows, batch, clears, clears3, doc_working, ruleRows(doc) });
        std.debug.print("WB1 document:\n{s}\nWB1 end of document\n", .{doc});
        return error.TestUnexpectedResult;
    }
    std.debug.print("WB1 summary ({s}, {d}x{d}, batch {d}): ESC[2J={d} ESC[3J={d} Working rows={d} rule rows={d}\n", .{ @tagName(builtin.os.tag), cols, rows, batch, clears, clears3, doc_working, ruleRows(doc) });
    std.debug.print("WB1 ok ({s}, {d}x{d}, {d} tools): ESC[2J={d} ESC[3J={d} scrollback rows={d}\n", .{ @tagName(builtin.os.tag), cols, rows, n_tools, clears, clears3, vs.scrollback.items.len });
}

test "WB1a: ten tool turns at 80x16 leave no Working border in the document" {
    try run(10, 16, 0);
}

test "WB1b: sixteen tool turns at 80x10 leave no Working border in the document" {
    try run(16, 10, 0);
}

test "WB1c: four parallel slow bash calls at 80x8 leave no Working border in the document" {
    try run(0, 8, 4);
}
