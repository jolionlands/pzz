//! IR-6: the transcript's per-block line cache, the frame budget for long
//! transcripts, the streaming path and the frozen running-tool timer.
//!
//! Every test here is named `IR6 ...` so `zig build test -Dtest-filter=IR6`
//! selects the package (plan section 0, hard rule 5).
const std = @import("std");
const iog = @import("iog");
const transcript = @import("transcript.zig");
const main_screen = @import("main_screen.zig");
const vscreen = @import("vscreen.zig");
const theme = @import("theme.zig");
const hes = @import("harness.zig");
const TestBuf = @import("test_buf.zig").TestBuf;

const LineList = transcript.LineList;
const LineOpts = transcript.LineOpts;

/// One `MainScreen` frame rendered through the transcript's line cache, with a
/// virtual terminal keeping the screen state: the shape `Ui.drawMain` uses.
const Rig = struct {
    alloc: std.mem.Allocator,
    w: usize,
    h: usize,
    ms: main_screen.MainScreen,
    vs: vscreen.VScreen,
    raw: [1 << 16]u8 = undefined,
    out: TestBuf = undefined,

    fn init(alloc: std.mem.Allocator, w: usize, h: usize) !Rig {
        var rig = Rig{
            .alloc = alloc,
            .w = w,
            .h = h,
            .ms = main_screen.MainScreen.init(alloc),
            .vs = try vscreen.VScreen.init(alloc, w, h),
        };
        rig.out = TestBuf.init(rig.raw[0..]);
        return rig;
    }

    fn deinit(self: *Rig) void {
        self.ms.deinit();
        self.vs.deinit();
    }

    /// Draw one frame and return the bytes it wrote.
    fn frame(self: *Rig, ll: *LineList, cursor: ?main_screen.Cursor) ![]const u8 {
        self.out.clear();
        try self.ms.renderIds(&self.out, ll.lines.items, ll.ids.items, cursor, self.w, self.h);
        self.vs.feed(self.out.view());
        return self.out.view();
    }
};

fn countOccurrences(haystack: []const u8, needle: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, haystack, i, needle)) |at| {
        n += 1;
        i = at + needle.len;
    }
    return n;
}

/// Does any line of `ll` contain `needle`?
fn anyLineContains(ll: *const LineList, needle: []const u8) bool {
    for (ll.lines.items) |line| {
        if (std.mem.indexOf(u8, line, needle) != null) return true;
    }
    return false;
}

/// The same document, painted without the cache, must be byte for byte the
/// same thing (the cache must be invisible: plan IR-6 "safety rule").
fn expectSameAsUncached(alloc: std.mem.Allocator, tr: *transcript.Transcript, ll: *LineList, opts: LineOpts) !void {
    var plain = LineList.init(alloc);
    defer plain.deinit();
    var o = opts;
    o.no_cache = true;
    try tr.renderLines(&plain, o);
    try std.testing.expectEqual(plain.count(), ll.count());
    for (plain.lines.items, ll.lines.items, 0..) |want, got, i| {
        std.testing.expectEqualStrings(want, got) catch |err| {
            std.debug.print("line {d} differs: cached={s} uncached={s}\n", .{ i, got, want });
            return err;
        };
    }
}

test "IR6 transcript: a cache hit repaints nothing and a miss repaints one block" {
    const alloc = std.testing.allocator;
    var tr = transcript.Transcript.init(alloc);
    defer tr.deinit();
    tr.pi = true;
    try tr.userText("hello");
    try tr.appendSeqAt(2, .{ .text = "the first answer" }, 0);

    var ll = LineList.init(alloc);
    defer ll.deinit();
    const opts: LineOpts = .{ .width = 40 };

    // First frame: every block is painted, nothing is served from the cache.
    try tr.renderLines(&ll, opts);
    try std.testing.expectEqual(@as(usize, 2), ll.stats.built);
    try std.testing.expectEqual(@as(usize, 0), ll.stats.hit);
    try std.testing.expect(ll.count() >= 3);
    try std.testing.expect(anyLineContains(&ll, "hello"));
    try std.testing.expect(anyLineContains(&ll, "the first answer"));

    const first_lines = try alloc.dupe([]const u8, ll.lines.items);
    defer alloc.free(first_lines);
    const first_ids = try alloc.dupe(u64, ll.ids.items);
    defer alloc.free(first_ids);

    // Second frame, same document: two cache hits, zero builds, and the rows
    // are the very same buffers with the very same tokens. Nothing is wrapped
    // again (`wrap_computations` counts the wrap work the renderer does).
    const wraps = transcript.Transcript.wrap_computations;
    ll.clearRetainingCapacity();
    try tr.renderLines(&ll, opts);
    try std.testing.expectEqual(@as(usize, 0), ll.stats.built);
    try std.testing.expectEqual(@as(usize, 2), ll.stats.hit);
    try std.testing.expectEqual(wraps, transcript.Transcript.wrap_computations);
    try std.testing.expectEqual(first_lines.len, ll.count());
    for (ll.lines.items, first_lines, ll.ids.items, first_ids) |got, want, gid, wid| {
        try std.testing.expectEqualStrings(want, got);
        try std.testing.expectEqual(wid, gid);
        try std.testing.expectEqual(@intFromPtr(want.ptr), @intFromPtr(got.ptr));
    }

    // One delta into the last block: exactly one block is rebuilt, and the
    // block above it keeps its buffers and tokens.
    try tr.appendSeqAt(3, .{ .text = " grows" }, 0);
    ll.clearRetainingCapacity();
    try tr.renderLines(&ll, opts);
    try std.testing.expectEqual(@as(usize, 1), ll.stats.built);
    try std.testing.expectEqual(@as(usize, 1), ll.stats.hit);
    try std.testing.expectEqual(@intFromPtr(first_lines[0].ptr), @intFromPtr(ll.lines.items[0].ptr));
    try std.testing.expectEqual(first_ids[0], ll.ids.items[0]);
    try std.testing.expect(anyLineContains(&ll, "the first answer grows"));

    // And the cached document still equals the uncached one.
    try expectSameAsUncached(alloc, &tr, &ll, opts);
}

test "IR6 a rejected frame leaves the previously displayed lines available for retry" {
    var screen = main_screen.MainScreen.init(std.testing.allocator);
    defer screen.deinit();
    var buf: [1024]u8 = undefined;
    var out = TestBuf.init(&buf);
    const original = [_][]const u8{ "first", "second", "third" };
    try screen.renderIds(&out, &original, &.{ 1, 2, 3 }, null, 80, 24);

    // The first row is the shared prefix, the third is an unchanged row after
    // the edit. A writer that rejects the batch has shown neither the edit nor
    // any cursor movement. Compare against that actual display without tokens.
    var short = TestBuf.init(buf[0..0]);
    try std.testing.expectError(error.NoSpaceLeft, screen.renderIds(&short, &.{ "first", "changed", "third" }, &.{ 1, 4, 3 }, null, 80, 24));
    out.clear();
    try screen.render(&out, &original, null, 80, 24);
    try std.testing.expectEqualStrings("\x1b[?25l", out.view());
}

test "IR6 perf: a 1000-block transcript builds no line twice when nothing changed" {
    const alloc = std.testing.allocator;
    var tr = transcript.Transcript.init(alloc);
    defer tr.deinit();
    tr.pi = true;

    var i: usize = 0;
    var buf: [64]u8 = undefined;
    while (i < 1000) : (i += 1) {
        try tr.infoText(try std.fmt.bufPrint(&buf, "history row {d}", .{i}));
    }

    var ll = LineList.init(alloc);
    defer ll.deinit();
    const opts: LineOpts = .{ .width = 80 };

    // The first frame converts the whole document once: one build per block.
    try tr.renderLines(&ll, opts);
    try std.testing.expectEqual(@as(usize, 1000), ll.stats.built);
    try std.testing.expectEqual(@as(usize, 0), ll.stats.hit);
    const rows = ll.count();
    try std.testing.expect(rows >= 1000);
    try std.testing.expect(anyLineContains(&ll, "history row 999"));

    // Every later frame of an unchanged document builds *nothing*: the count
    // of line builds is the frame's work, so this is the whole budget.
    ll.clearRetainingCapacity();
    try tr.renderLines(&ll, opts);
    try std.testing.expectEqual(@as(usize, 0), ll.stats.built);
    try std.testing.expectEqual(@as(usize, 1000), ll.stats.hit);
    try std.testing.expectEqual(rows, ll.count());

    // A streamed delta into one new block costs exactly one rebuild, however
    // many blocks the transcript already holds.
    try tr.appendSeqAt(5000, .{ .text = "streamed text" }, 0);
    ll.clearRetainingCapacity();
    try tr.renderLines(&ll, opts);
    try std.testing.expectEqual(@as(usize, 1), ll.stats.built);
    try std.testing.expectEqual(@as(usize, 1000), ll.stats.hit);
    try std.testing.expect(anyLineContains(&ll, "streamed text"));
}

test "IR6 stream: 200 deltas into the last block never trigger a full redraw" {
    const alloc = std.testing.allocator;
    const w = 60;
    const h = 24;

    var tr = transcript.Transcript.init(alloc);
    defer tr.deinit();
    tr.pi = true;

    var buf: [64]u8 = undefined;
    var i: usize = 0;
    while (i < 20) : (i += 1) {
        try tr.infoText(try std.fmt.bufPrint(&buf, "earlier row {d}", .{i}));
    }
    try tr.appendSeqAt(100, .{ .text = "answer:" }, 0);

    var ll = LineList.init(alloc);
    defer ll.deinit();
    var rig = try Rig.init(alloc, w, h);
    defer rig.deinit();

    var seq: u64 = 101;
    var frame: usize = 0;
    while (frame < 200) : (frame += 1) {
        try tr.appendSeqAt(seq, .{ .text = " xy" }, 0);
        seq += 1;

        ll.clearRetainingCapacity();
        try tr.renderLines(&ll, .{ .width = w, .viewport_top = rig.ms.prev_viewport_top });
        const bytes = try rig.frame(&ll, null);

        if (frame > 0) {
            // Only the last block is rebuilt, so only its last rows are written
            // and the frame never replays the document.
            try std.testing.expectEqual(@as(usize, 1), ll.stats.built);
            try std.testing.expectEqual(@as(usize, 1), rig.ms.full_redraws);
            try std.testing.expect(std.mem.indexOf(u8, bytes, "\x1b[2J") == null);
            try std.testing.expect(std.mem.indexOf(u8, bytes, "\x1b[3J") == null);
            try std.testing.expect(bytes.len <= 2048);
        }
    }

    // The whole stream made it to the terminal, once, with no duplicates.
    try std.testing.expectEqual(@as(usize, 1), rig.ms.full_redraws);
    const doc = try rig.vs.docText(alloc);
    defer alloc.free(doc);
    try std.testing.expect(std.mem.indexOf(u8, doc, "earlier row 19") != null);
    try std.testing.expectEqual(@as(usize, 1), countOccurrences(doc, "answer:"));
    // Every one of the 200 deltas is on screen exactly once (the line wraps,
    // so the deltas are counted instead of the whole string).
    try std.testing.expectEqual(@as(usize, 200), countOccurrences(doc, " xy"));
}

test "IR6 timer: a running tool above the viewport does not change the bytes above it" {
    const alloc = std.testing.allocator;
    const w = 40;
    const h = 10;

    // ── Frozen: the tool runs, 60 lines of output push it into scrollback ──
    {
        var tr = transcript.Transcript.init(alloc);
        defer tr.deinit();
        tr.pi = true;
        try tr.appendSeqAt(1, .{ .tool_call = .{
            .id = "c1",
            .name = "bash",
            .args = "{\"command\":\"sleep 60\"}",
        } }, 1000);
        var out_buf: [4096]u8 = undefined;
        const many = manyLines(&out_buf, 60);
        try tr.appendSeqAt(2, .{ .text = many }, 0);

        var ll = LineList.init(alloc);
        defer ll.deinit();
        var rig = try Rig.init(alloc, w, h);
        defer rig.deinit();

        // Frame 1: the tool block is on screen and shows its first reading.
        try tr.renderLines(&ll, .{ .width = w, .viewport_top = rig.ms.prev_viewport_top, .now_ms = 1000 });
        _ = try rig.frame(&ll, null);
        try std.testing.expectEqual(@as(usize, 1), rig.ms.full_redraws);
        try std.testing.expect(std.mem.indexOf(u8, tr.blocks.items[0].text(), "Elapsed 0.0s") != null);

        // The 60 lines below scrolled the tool block away: its first row is
        // above the viewport now.
        try std.testing.expect(rig.ms.prev_viewport_top > 0);

        // Five one-second ticks: the header is above the viewport, so the
        // clock must not touch it. A single changed row up there would replay
        // the whole document (clear + `ESC[3J`).
        var tick: usize = 0;
        while (tick < 5) : (tick += 1) {
            const now = 2000 + @as(i64, @intCast(tick)) * 1000;
            ll.clearRetainingCapacity();
            try tr.renderLines(&ll, .{ .width = w, .viewport_top = rig.ms.prev_viewport_top, .now_ms = now });
            try std.testing.expectEqual(@as(usize, 0), ll.stats.built);
            const bytes = try rig.frame(&ll, null);
            // Nothing at all is written but the cursor hide.
            try std.testing.expectEqualStrings("\x1b[?25l", bytes);
            try std.testing.expectEqual(@as(usize, 1), rig.ms.full_redraws);
            try std.testing.expectEqual(@as(usize, 0), countOccurrences(bytes, "\x1b[2J"));
            try std.testing.expectEqual(@as(usize, 0), countOccurrences(bytes, "\x1b[2K"));
        }
        // The block kept the reading it had when it left the screen.
        try std.testing.expect(std.mem.indexOf(u8, tr.blocks.items[0].text(), "Elapsed 0.0s") != null);
        try std.testing.expect(std.mem.indexOf(u8, tr.blocks.items[0].text(), "Elapsed 4.0s") == null);
    }

    // ── Control: the same tool block at the bottom of the document is on
    // screen, so a tick does follow the clock (otherwise the test above would
    // prove nothing).
    {
        var tr = transcript.Transcript.init(alloc);
        defer tr.deinit();
        tr.pi = true;
        try tr.appendSeqAt(1, .{ .tool_call = .{
            .id = "c1",
            .name = "bash",
            .args = "{\"command\":\"sleep 60\"}",
        } }, 1000);

        var ll = LineList.init(alloc);
        defer ll.deinit();
        var rig = try Rig.init(alloc, w, h);
        defer rig.deinit();

        try tr.renderLines(&ll, .{ .width = w, .viewport_top = rig.ms.prev_viewport_top, .now_ms = 1000 });
        _ = try rig.frame(&ll, null);
        try std.testing.expectEqual(@as(usize, 1), rig.ms.full_redraws);

        ll.clearRetainingCapacity();
        try tr.renderLines(&ll, .{ .width = w, .viewport_top = rig.ms.prev_viewport_top, .now_ms = 2000 });
        try std.testing.expectEqual(@as(usize, 1), ll.stats.built);
        const bytes = try rig.frame(&ll, null);
        try std.testing.expect(std.mem.indexOf(u8, bytes, "Elapsed 1.0s") != null);
        try std.testing.expect(std.mem.indexOf(u8, tr.blocks.items[0].text(), "Elapsed 1.0s") != null);
        // The change sits inside the viewport: the row is rewritten in place.
        try std.testing.expectEqual(@as(usize, 1), rig.ms.full_redraws);
    }
}

test "IR6 main_screen: identical line tokens skip the byte compare" {
    const alloc = std.testing.allocator;
    const n = 500;
    var bufs: [n][24]u8 = undefined;
    var lines: [n][]const u8 = undefined;
    var ids: [n]u64 = undefined;
    for (&bufs, 0..) |*b, i| {
        lines[i] = std.fmt.bufPrint(b, "line {d}", .{i}) catch unreachable;
        ids[i] = @as(u64, i) + 1;
    }

    var ms = main_screen.MainScreen.init(alloc);
    defer ms.deinit();
    var raw: [1 << 16]u8 = undefined;
    var out = TestBuf.init(raw[0..]);

    // First frame: the whole document, no scan to do.
    try ms.renderIds(&out, &lines, &ids, null, 80, 24);
    try std.testing.expectEqual(@as(usize, 1), ms.full_redraws);
    try std.testing.expectEqual(@as(usize, 0), ms.compare_calls);

    // Second frame, same tokens: the scan is O(lines) in pointers and compares
    // no bytes at all.
    out.clear();
    try ms.renderIds(&out, &lines, &ids, null, 80, 24);
    try std.testing.expectEqual(@as(usize, 0), ms.compare_calls);
    try std.testing.expectEqualStrings("\x1b[?25l", out.view());

    // One line inside the viewport changes (and with it its token): exactly one
    // byte compare. A line above the viewport would replay the document instead
    // (Pi's rule, IR-2), which is why the change sits near the bottom.
    lines[490] = "line 490!";
    ids[490] = n + 1;
    out.clear();
    try ms.renderIds(&out, &lines, &ids, null, 80, 24);
    try std.testing.expectEqual(@as(usize, 1), ms.compare_calls);
    try std.testing.expectEqual(@as(usize, 1), countOccurrences(out.view(), "\x1b[2K"));
    try std.testing.expect(std.mem.indexOf(u8, out.view(), "line 490!") != null);

    // Without tokens the same frame compares every line: that is the O(document)
    // work the tokens remove.
    var ms_plain = main_screen.MainScreen.init(alloc);
    defer ms_plain.deinit();
    try ms_plain.render(&out, &lines, null, 80, 24);
    const first = ms_plain.compare_calls;
    out.clear();
    try ms_plain.render(&out, &lines, null, 80, 24);
    try std.testing.expect(first == 0);
    try std.testing.expectEqual(@as(usize, n), ms_plain.compare_calls);
}

test "IR6 transcript: cached lines equal uncached lines over 300 random operations" {
    const alloc = std.testing.allocator;
    var tr = transcript.Transcript.init(alloc);
    defer tr.deinit();
    tr.pi = true;

    var ll = LineList.init(alloc);
    defer ll.deinit();

    var prng = std.Random.DefaultPrng.init(0x1_6);
    const rnd = prng.random();

    const saved_theme = theme.get();
    defer theme.setActive(saved_theme);

    var width: usize = 40;
    var now: i64 = 1_000;
    var seq: u64 = 1;
    var tool_id: usize = 0;
    var open_tool: ?[]u8 = null;
    defer if (open_tool) |t| alloc.free(t);

    var op: usize = 0;
    while (op < 300) : (op += 1) {
        switch (rnd.intRangeLessThan(u8, 0, 14)) {
            0 => {
                try tr.appendSeqAt(seq, .{ .text = " streamed text that wraps a little\n" }, now);
                seq += 1;
            },
            1 => try tr.userText("a user message"),
            2 => try tr.infoText("an info row"),
            3 => try tr.piShowStatus("a status line"),
            4 => {
                // A tool call, kept open for a while and then finished.
                if (open_tool == null) {
                    tool_id += 1;
                    const id = try std.fmt.allocPrint(alloc, "tool-{d}", .{tool_id});
                    defer alloc.free(id);
                    try tr.appendSeqAt(seq, .{ .tool_call = .{
                        .id = id,
                        .name = "bash",
                        .args = "{\"command\":\"seq 1 40\"}",
                    } }, now);
                    seq += 1;
                    open_tool = try std.fmt.allocPrint(alloc, "{d}", .{tool_id});
                } else {
                    const result = try std.fmt.allocPrint(alloc, "1\n2\n3\n4\n5\n6\n7\n8\n{d}\n", .{op});
                    defer alloc.free(result);
                    const id = try std.fmt.allocPrint(alloc, "tool-{s}", .{open_tool.?});
                    defer alloc.free(id);
                    try tr.appendSeqAt(seq, .{ .tool_result = .{
                        .id = id,
                        .output = result,
                        .is_err = false,
                    } }, now + 500);
                    seq += 1;
                    alloc.free(open_tool.?);
                    open_tool = null;
                }
            },
            5 => {
                if (open_tool) |t| alloc.free(t);
                open_tool = null;
                _ = try tr.toggleToolExpansion();
            },
            6 => tr.show_tools = !tr.show_tools,
            7 => tr.show_thinking = !tr.show_thinking,
            8 => {
                try tr.appendSeqAt(seq, .{ .err = "an error line" }, now);
                seq += 1;
            },
            9 => {
                width = 20 + rnd.intRangeLessThan(usize, 0, 60);
            },
            10 => {
                now += 1000;
            },
            11 => {
                const pick = rnd.intRangeLessThan(u8, 0, 3);
                theme.setActive(switch (pick) {
                    0 => &theme.dark,
                    1 => &theme.light,
                    else => &theme.pi,
                });
            },
            12 => try tr.agentBlock("agent-a", .running),
            13 => {
                try tr.updateAgent("agent-a", .done);
                if (tr.count() > 0 and rnd.intRangeLessThan(u8, 0, 4) == 0) tr.dropLastBlock();
            },
            else => unreachable,
        }

        ll.clearRetainingCapacity();
        try tr.renderLines(&ll, .{ .width = width, .viewport_top = 0, .now_ms = now });
        try expectSameAsUncached(alloc, &tr, &ll, .{ .width = width, .viewport_top = 0, .now_ms = now });
    }
}

test "IR6 drawMain: 80 streamed deltas of one growing block leave a clean document" {
    // The unit-level shape of `IR1 PTY: ... streams 80 lines into scrollback`:
    // one text block grows by two rows per delta while `Ui.draw` writes a frame
    // each time. Nothing may be written twice and nothing may be lost.
    const alloc = std.testing.allocator;
    const w = 40;
    const h = 40;
    var ui = try hes.Ui.initFull(alloc, w, h, "m", "p", "/tmp", "main", "dark");
    defer ui.deinit();
    ui.setPiMode(true);
    ui.enableMainScreen();

    var raw: [1 << 16]u8 = undefined;
    var out = TestBuf.init(raw[0..]);
    var vs = try vscreen.VScreen.init(alloc, w, h);
    defer vs.deinit();

    var i: usize = 0;
    while (i < 80) : (i += 1) {
        var buf: [24]u8 = undefined;
        try ui.tr.appendSeqAt(i + 1, .{ .text = try std.fmt.bufPrint(&buf, "line {d}\n\n", .{i}) }, 0);
        out.clear();
        try ui.draw(&out);
        vs.feed(out.view());
    }

    const doc = try vs.docText(alloc);
    defer alloc.free(doc);
    // Each streamed line appears exactly once, in order, with no duplicates.
    // The needle ends at the row break so `line 1` does not match `line 10`.
    var at: usize = 0;
    i = 0;
    while (i < 80) : (i += 1) {
        var buf: [24]u8 = undefined;
        const needle = try std.fmt.bufPrint(&buf, "line {d}\n", .{i});
        const found = std.mem.indexOfPos(u8, doc, at, needle) orelse {
            std.debug.print("IR6: '{s}' is missing from the document:\n{s}\n", .{ needle, doc });
            return error.TestUnexpectedResult;
        };
        try std.testing.expectEqual(@as(usize, 1), countOccurrences(doc, needle));
        at = found + needle.len;
    }
}

/// 60 short lines of transcript text.
fn manyLines(buf: []u8, n: usize) []const u8 {
    var len: usize = 0;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const row = std.fmt.bufPrint(buf[len..], "output line {d}\n", .{i}) catch break;
        len += row.len;
    }
    return buf[0..len];
}

test "IR6 main_screen: identity tokens change no byte of a frame" {
    // The IR-2 goldens replay Pi's own bytes through `render`, which carries no
    // tokens. This drives the two paths side by side over the same document:
    // one screen gets the cache's tokens (`renderIds`), one gets none (the IR-2
    // path). Every frame must be byte-identical, through appends, edits, a
    // shrink, the "nothing changed" frame and the change-above-the-viewport
    // replay: the tokens may only skip work (plan IR-6).
    const alloc = std.testing.allocator;
    const w = 40;
    const h = 12;

    var tr = transcript.Transcript.init(alloc);
    defer tr.deinit();
    tr.pi = true;
    try tr.userText("hello");
    try tr.appendSeqAt(2, .{ .text = "the answer" }, 0);

    var ll = LineList.init(alloc);
    defer ll.deinit();

    var with_ids = main_screen.MainScreen.init(alloc);
    defer with_ids.deinit();
    var no_ids = main_screen.MainScreen.init(alloc);
    defer no_ids.deinit();
    var with_ids_vs = try vscreen.VScreen.init(alloc, w, h);
    defer with_ids_vs.deinit();
    var no_ids_vs = try vscreen.VScreen.init(alloc, w, h);
    defer no_ids_vs.deinit();
    var with_ids_raw: [1 << 16]u8 = undefined;
    var no_ids_raw: [1 << 16]u8 = undefined;
    var with_ids_out = TestBuf.init(with_ids_raw[0..]);
    var no_ids_out = TestBuf.init(no_ids_raw[0..]);

    var seq: u64 = 3;
    var step: usize = 0;
    var changes: usize = 0;
    while (step < 48) : (step += 1) {
        switch (step % 8) {
            0, 1, 5 => try tr.appendSeqAt(seq, .{ .text = " more text" }, 0),
            2 => try tr.infoText("an info row long enough to wrap at forty columns"),
            3 => {}, // nothing changed: the frame must write no row at all
            4 => if (tr.count() > 1) tr.dropLastBlock(),
            else => try tr.userText("a second message"),
        }
        seq += 1;

        ll.clearRetainingCapacity();
        try tr.renderLines(&ll, .{
            .width = w,
            .viewport_top = with_ids.prev_viewport_top,
            .now_ms = 1_000,
        });

        with_ids_out.clear();
        try with_ids.renderIds(&with_ids_out, ll.lines.items, ll.ids.items, null, w, h);
        with_ids_vs.feed(with_ids_out.view());

        no_ids_out.clear();
        try no_ids.renderIds(&no_ids_out, ll.lines.items, &.{}, null, w, h);
        no_ids_vs.feed(no_ids_out.view());

        // The same document, the same frame, byte for byte.
        try std.testing.expectEqualStrings(no_ids_out.view(), with_ids_out.view());
        if (with_ids_out.view().len > "\x1b[?25l".len) changes += 1;
    }
    // The loop really did write frames (otherwise the comparison proves
    // nothing), and the two terminals ended up identical.
    try std.testing.expect(changes > 10);
    const want = try no_ids_vs.docText(alloc);
    defer alloc.free(want);
    const got = try with_ids_vs.docText(alloc);
    defer alloc.free(got);
    try std.testing.expectEqualStrings(want, got);
}

// -- UXR2-48: tool output whitespace (audit row UX-48) -----------------------

const frame_mod = @import("frame.zig");
const render_mod = @import("render.zig");

/// The plain text of `frm` row `y`.
fn rowText(alloc: std.mem.Allocator, frm: *const frame_mod.Frame, y: usize) ![]u8 {
    return render_mod.rowToLine(alloc, frm, y, .truecolor);
}

test "UXR2-48 pi-profile tool output keeps Pi's column alignment, tabs and drops control bytes" {
    // Pi 1.4.0 keeps the column runs of a tool result:
    //   * `pi-tui/dist/components/text.js:52` — `const normalizedText = this.text.replace(/\t/g, "   ")`:
    //     a tab is three spaces, never one;
    //   * `pi-tui/dist/utils.js` `wrapTextWithAnsi`/`wrapSingleLine` return a line whose
    //     `visibleWidth` fits unchanged, so `swarm swarm   4096` and `Nov  7` keep their spaces;
    //   * `core/tools/render-utils.js:60-78` `getTextOutput` —
    //     `sanitizeBinaryOutput(stripAnsi(text)).replace(/\r/g, "")` — the escape sequences and
    //     the control characters a cell cannot draw never reach the screen.
    const a = std.testing.allocator;
    var tr = transcript.Transcript.init(a);
    defer tr.deinit();
    tr.pi = true;

    const listing = "drwxrwxr-x 7 swarm swarm   4096 Nov  7 08:46 ..\n" ++
        "-rw-rw-r-- 1 swarm swarm   1234 Nov  7 08:41 notes.txt\n" ++
        "col\tcol\n" ++
        "\x1b[31mred\x1b[0m and bell\x07";
    try tr.appendSeqAt(1, .{ .tool_call = .{
        .id = "ls-1",
        .name = "bash",
        .args = "{\"command\":\"ls -la\"}",
    } }, 0);
    try tr.appendSeqAt(2, .{ .tool_result = .{ .id = "ls-1", .output = listing } }, 10);

    var frm = try frame_mod.Frame.init(a, 120, 12);
    defer frm.deinit(a);
    try tr.render(&frm, .{ .x = 0, .y = 0, .w = 120, .h = 12 });
    var joined: std.ArrayListUnmanaged(u8) = .empty;
    defer joined.deinit(a);
    var control_bytes: usize = 0;
    for (0..12) |y| {
        const row = try rowText(a, &frm, y);
        defer a.free(row);
        try joined.appendSlice(a, row);
        try joined.append(a, '\n');
        // The cell buffer is what the terminal draws: no ESC and no BEL may reach it.
        for (0..120) |x| {
            const cell = try frm.cell(x, y);
            if (cell.cp == 0x1b or cell.cp == 0x07) control_bytes += 1;
        }
    }
    const screen = joined.items;

    // The two space runs of the audit's `ls -la` row survive untouched.
    try std.testing.expect(std.mem.indexOf(u8, screen, "swarm swarm   4096") != null);
    try std.testing.expect(std.mem.indexOf(u8, screen, "Nov  7 08:46 ..") != null);
    // A tab is Pi's three spaces ("col   col"), not one.
    try std.testing.expect(std.mem.indexOf(u8, screen, "col   col") != null);
    // ANSI is stripped and the BEL never reaches the screen.
    try std.testing.expect(std.mem.indexOf(u8, screen, "red and bell") != null);
    try std.testing.expectEqual(@as(usize, 0), control_bytes);
}

// -- UXR2-50 / UX-20: paging and the scroll indicators ----------------------

test "UXR2-50 pi-profile PageUp moves Pi's viewportHeight - 4 rows" {
    // `pi-tui/dist/tui-alt-screen.js:25,561-563`:
    //   const PAGE_SCROLL_OVERLAP = 4;
    //   this.scrollBy(-Math.max(1, this.getPrimaryScrollView().viewportHeight - PAGE_SCROLL_OVERLAP));
    try std.testing.expectEqual(@as(usize, 15), transcript.Transcript.pageLines(19));
    try std.testing.expectEqual(@as(usize, 16), transcript.Transcript.pageLines(20));
    // Never zero, however short the viewport is.
    try std.testing.expectEqual(@as(usize, 1), transcript.Transcript.pageLines(0));
    try std.testing.expectEqual(@as(usize, 1), transcript.Transcript.pageLines(4));
}

/// A Pi-profile transcript of `lines` one-row text lines.
fn longTranscript(a: std.mem.Allocator, tr: *transcript.Transcript, lines: usize) !void {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(a);
    for (0..lines) |i| {
        var line_buf: [32]u8 = undefined;
        try buf.appendSlice(a, try std.fmt.bufPrint(&line_buf, "row {d}\n", .{i}));
    }
    tr.pi = true;
    try tr.appendSeqAt(1, .{ .text = buf.items }, 0);
}

test "UXR2-20 pi-profile draws the │/┃ scrollbar and the jump-to-latest pill while scrolled up" {
    // `pi-tui/dist/layout.js:183-233` (`getScrollbarGeometry`, `paintScrollbar`): the bar sits in
    // the viewport's last column, the thumb is `┃` and the track `│`, it is painted only while
    // `scrollTop > 0`, and `thumbHeight = max(min(2, h), round(h*h/content))`.
    // `tui-alt-screen.js:1406-1432` (`compositeScrollToEndIndicator`): the label
    // ` ↓ Jump to latest message · Ctrl+End ` is centred on the viewport's bottom row, cut before
    // the scrollbar's column.
    const a = std.testing.allocator;
    var tr = transcript.Transcript.init(a);
    defer tr.deinit();
    try longTranscript(a, &tr, 200);

    var frm = try frame_mod.Frame.init(a, 120, 20);
    defer frm.deinit(a);

    // Following the end: no scrollbar column, no pill (Pi's `isFollowingEnd`).
    try tr.render(&frm, .{ .x = 0, .y = 0, .w = 120, .h = 20 });
    const at_end = try rowText(a, &frm, 19);
    defer a.free(at_end);
    try std.testing.expect(std.mem.indexOf(u8, at_end, "Jump to latest message") == null);
    try std.testing.expect(std.mem.indexOf(u8, at_end, "\u{2503}") == null);

    // Scrolled up: the scrollbar is in column 119, a thumb row first, and the pill is on the
    // bottom row (centred, so well right of column 0 and left of the scrollbar).
    tr.scrollUp(transcript.Transcript.pageLines(20));
    tr.scrollUp(transcript.Transcript.pageLines(20));
    try tr.render(&frm, .{ .x = 0, .y = 0, .w = 120, .h = 20 });

    var thumbs: usize = 0;
    var track: usize = 0;
    for (0..20) |y| {
        const cell = try frm.cell(119, y);
        if (cell.cp == 0x2503) thumbs += 1;
        if (cell.cp == 0x2502) track += 1;
    }
    // thumbHeight = max(min(2, 20), round(20*20/200)) = 2, so 2 thumb rows and 18 track rows.
    try std.testing.expectEqual(@as(usize, 2), thumbs);
    try std.testing.expectEqual(@as(usize, 18), track);

    const before = try rowText(a, &frm, 18);
    defer a.free(before);
    try std.testing.expect(std.mem.indexOf(u8, before, "Jump to latest message") == null);
    const last = try rowText(a, &frm, 19);
    defer a.free(last);
    try std.testing.expect(std.mem.indexOf(u8, last, "\u{2193} Jump to latest message \u{00b7} Ctrl+End") != null);
    // Centred (`column = clip.x + Math.floor((clip.width - labelWidth) / 2)`): the arrow cell is
    // near the middle of the 120 columns.
    var arrow_col: ?usize = null;
    for (0..120) |x| {
        const cell = try frm.cell(x, 19);
        if (cell.cp == 0x2193) {
            arrow_col = x;
            break;
        }
    }
    const at = arrow_col orelse return error.TestUnexpectedResult;
    try std.testing.expect(at > 30 and at < 60);
    // The scrollbar cell is not painted over by the label.
    const bar = try frm.cell(119, 19);
    try std.testing.expect(bar.cp == 0x2502 or bar.cp == 0x2503);

    // A repaint a second later: Pi's "auto" scrollbar hides 1000 ms after the last scroll
    // (`scroll-view.js:36,104-125`), so the column goes back to the row's own text, while the
    // pill stays (it follows `isFollowingEnd`, not the timer).
    tr.scrollbar_ms = iog.unixMilli() - 1500;
    try tr.render(&frm, .{ .x = 0, .y = 0, .w = 120, .h = 20 });
    const bar2 = try frm.cell(119, 0);
    try std.testing.expect(bar2.cp != 0x2503 and bar2.cp != 0x2502);
    const pill = try rowText(a, &frm, 19);
    defer a.free(pill);
    try std.testing.expect(std.mem.indexOf(u8, pill, "Jump to latest message") != null);
}

