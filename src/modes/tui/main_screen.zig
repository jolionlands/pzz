//! Pi's `TuiMainScreen`: the line-diff writer for the terminal's normal screen
//! buffer (Pi 1.4.0 `pi-tui/dist/tui-main-screen.js`, `--tui-mode regular`).
//!
//! A frame is a list of already-wrapped ANSI lines. Every call diffs it
//! against the previous one and writes only the rows that changed, with
//! *relative* cursor moves. Rows that scrolled off the top of the screen are
//! the terminal's own scrollback: they are never rewritten, so mouse
//! selection, search and copy stay the terminal's.
//!
//! This is Pi's `doRender` (`tms:212-593`) ported branch for branch.
//! `src/modes/tui/testdata/inline/*.json` holds Pi's own bytes, recorded by
//! running his renderer in Node (`tools/inline-oracle/gen.mjs`); the
//! `IR2 golden <scenario>` tests replay every scenario and compare the output
//! byte for byte.
//!
//! Not ported, because pz has no counterpart or the plan defers it: Kitty image
//! rows (`tms:168-211,253-262,449-466`, deferred item D-B), Termux's
//! height-change exception (`tms:308`), overlay compositing (`tui:984-1043`),
//! and Pi's `CURSOR_MARKER`/`resolveFakeCursors` dance (`tui:1087-1094`) — pz
//! knows both the cursor and its fake-cursor cells structurally.
//!
//! Hard rules (plan section 4.6):
//!   * no absolute cursor addressing (`ESC[r;cH`) and no `ESC[2J` outside
//!     `fullRender`'s `ESC[2J ESC[H ESC[3J` sequence;
//!   * `hw_row` always names the line index the terminal cursor is on after
//!     the last write;
//!   * the first frame is written where the shell left the cursor, without
//!     clearing, so the shell's own output stays above;
//!   * only `render` and `stop` write frame bytes.
const std = @import("std");
const wcwidth = @import("wcwidth.zig");

/// A hardware-cursor target: `row` indexes the line list, `col` is the
/// 0-based visible column.
pub const Cursor = struct {
    row: usize,
    col: usize,
};

/// Pi's `applyLineResets` suffix: SGR reset plus the OSC 8 hyperlink reset.
/// `render` appends it to every line, so the diff compares finished lines.
pub const line_reset = "\x1b[0m\x1b]8;;\x07";

/// `drainInput`'s pop of the Kitty keyboard push (`term:332-338`). Pi writes it
/// before the stop block on every shutdown, the signal path included.
pub const kitty_pop = "\x1b[<u";

/// The mode resets of Pi's `restoreOnExit` (`tui:229-249`, `term:412-429`) for
/// the main screen: the cursor back on and bracketed paste off. Constants, so a
/// signal handler can write them with one `write(2)`.
pub const restore_on_exit = "\x1b[?25h\x1b[?2004l";

/// Pi's signal shutdown in his own order (`interactive-mode.js:3444-3452`):
/// `drainInput`'s Kitty pop, `beforeTerminalStop`'s block (`tms:140-151`), then
/// `restoreOnExit`'s mode resets. Writes into `buf` and returns the slice, so a
/// signal handler allocates nothing.
pub fn stopAndRestoreBytes(buf: *[64]u8, lines: usize, hw_row: usize) []const u8 {
    var n: usize = 0;
    @memcpy(buf[n..][0..kitty_pop.len], kitty_pop);
    n += kitty_pop.len;
    if (lines != 0) {
        buf[n] = ' ';
        n += 1;
        if (lines > hw_row) {
            n += putMove(buf[n..], 'B', lines - hw_row);
        } else if (lines < hw_row) {
            n += putMove(buf[n..], 'A', hw_row - lines);
        }
        buf[n] = '\r';
        buf[n + 1] = '\n';
        n += 2;
    }
    @memcpy(buf[n..][0..restore_on_exit.len], restore_on_exit);
    n += restore_on_exit.len;
    return buf[0..n];
}

/// A relative row move, for the signal-restore buffer.
fn putMove(buf: []u8, comptime final: u8, n: usize) usize {
    var tmp: [24]u8 = undefined;
    const seq = std.fmt.bufPrint(&tmp, "\x1b[{d}" ++ [_]u8{final}, .{n}) catch return 0;
    @memcpy(buf[0..seq.len], seq);
    return seq.len;
}

// The geometry the last frame left behind, published as two plain atomics so a
// signal handler can build the stop block without touching the renderer. There
// is one TUI per process; a torn read at worst moves the cursor to a
// neighbouring row, and the restore sequence after it is constant.
var exit_lines = std.atomic.Value(usize).init(0);
var exit_hw_row = std.atomic.Value(usize).init(0);

/// The line count the published frame had (Pi `previousLines.length`).
pub fn exitLines() usize {
    return exit_lines.load(.acquire);
}

/// The row the terminal cursor was left on (Pi `hardwareCursorRow`).
pub fn exitHwRow() usize {
    return exit_hw_row.load(.acquire);
}

/// Publish what `stop` would need. `render` calls it after every frame, so the
/// signal path writes exactly the block a normal exit would.
pub fn publishExitState(lines: usize, hw_row: usize) void {
    exit_lines.store(lines, .release);
    exit_hw_row.store(hw_row, .release);
}

const sync_begin = "\x1b[?2026h";
const sync_end = "\x1b[?2026l";
const hide_cursor = "\x1b[?25l";
const show_cursor = "\x1b[?25h";
const clear_screen = "\x1b[2J\x1b[H";
const clear_scrollback = "\x1b[3J";

pub const MainScreen = struct {
    alloc: std.mem.Allocator,
    /// The previous frame, owned, reset suffix included (Pi `previousLines`).
    prev: std.ArrayListUnmanaged([]u8) = .empty,
    /// Pi `previousWidth`. `null` is his `-1` (what `resetRenderState` sets),
    /// `0` is "nothing rendered yet": both are compared, never used as a width.
    prev_width: ?usize = 0,
    /// Pi `previousHeight`, same encoding.
    prev_height: ?usize = 0,
    /// Row of the end of the content (Pi `cursorRow`).
    cursor_row: usize = 0,
    /// Row the terminal cursor is actually on (Pi `hardwareCursorRow`).
    hw_row: usize = 0,
    max_rendered: usize = 0,
    prev_viewport_top: usize = 0,
    /// A `forceRedraw()` is pending: the next frame resets and replays
    /// (Pi's `renderNow(true)` calls `resetRenderState` then `doRender`).
    force_full: bool = false,
    /// Pi `fullRedrawCount`: how many frames cleared and replayed.
    full_redraws: usize = 0,
    /// Pi `stopped`: a stopped screen renders nothing. Pi's crash path for a
    /// line wider than the terminal stops the screen too.
    stopped: bool = false,
    /// Pi's `showHardwareCursor` (D2/IR-5). False is pi's default: the hardware
    /// cursor is *moved* to the editor's cursor cell on every frame
    /// (`positionHardwareCursor`) but hidden, and the editor draws that cell in
    /// reverse video instead. The runtime sets it from `PI_HARDWARE_CURSOR=1` or
    /// the profile's `showHardwareCursor` setting, which is pi's own rule
    /// (`core/settings-manager.js:1089-1091`: the setting, else the variable).
    show_hw_cursor: bool = false,
    /// Pi's `terminal.clearOnShrink`, default false: shrinking inside the
    /// viewport blanks the leftover rows instead of replaying.
    clear_on_shrink: bool = false,
    /// The `ESC[3J` inside the full-redraw sequence. A terminal that
    /// mishandles it can turn it off (plan risk R-W2).
    clear_scrollback: bool = true,
    /// A full-height dashboard temporarily owns the visible rows. The terminal's
    /// scrollback still holds the document through prev_viewport_top.
    viewport_covered: bool = false,
    /// The frame being built. Pi writes through a `BoundedTerminalWriter` and
    /// lets it reach the terminal only when he flushes at the end of a branch,
    /// so an abandoned branch's bytes (a `fullRender` fallback, the
    /// too-wide-line crash) never arrive. Buffering the frame here reproduces
    /// that byte for byte.
    body: std.ArrayListUnmanaged(u8) = .empty,
    /// IR-6: the identity tokens of `prev`, one per line (`prev_ids[i] == 0`
    /// when the caller gave none).
    prev_ids: std.ArrayListUnmanaged(u64) = .empty,
    next_ids: std.ArrayListUnmanaged(u64) = .empty,
    spare_lines: std.ArrayListUnmanaged([]u8) = .empty,
    /// IR-6 test hook: how many line pairs the change scan sent to a byte
    /// compare. A pair whose token matches was proven equal without one.
    compare_calls: usize = 0,

    pub fn init(alloc: std.mem.Allocator) MainScreen {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *MainScreen) void {
        self.dropPrev();
        self.prev.deinit(self.alloc);
        self.spare_lines.deinit(self.alloc);
        self.body.deinit(self.alloc);
        self.prev_ids.deinit(self.alloc);
        self.next_ids.deinit(self.alloc);
        self.* = undefined;
    }

    /// Pi's `resetRenderState()`: forget the frame so the next one counts as a
    /// width change and clears and replays (Pi calls it after the external
    /// editor and after suspend/resume, then renders).
    pub fn forceRedraw(self: *MainScreen) void {
        self.force_full = true;
    }

    /// Pi's `TuiBase.start()` after a `stop()`, together with the
    /// `requestRender(true)` that follows it in his own code
    /// (`tui:588-606,670-673`): the screen renders again and the next frame
    /// replays from a reset state. Whoever took the terminal over in between
    /// moved the cursor and may have drawn anything.
    pub fn start(self: *MainScreen) void {
        self.stopped = false;
        self.forceRedraw();
    }

    fn resetRenderState(self: *MainScreen) void {
        self.dropPrev();
        self.prev_width = null;
        self.prev_height = null;
        self.cursor_row = 0;
        self.hw_row = 0;
        self.max_rendered = 0;
        self.prev_viewport_top = 0;
    }

    /// Pi's `beforeTerminalStop` (`tms:140-151`): overwrite the cell under the
    /// hardware cursor with a space, step one row below the last line and
    /// break the line, so the shell prompt starts under the last frame.
    /// A no-op when nothing was ever drawn.
    pub fn stop(self: *MainScreen, out: anytype) !void {
        self.stopped = true;
        if (self.prev.items.len == 0) return;
        try out.writeAll(" ");
        const target_row = self.prev.items.len;
        if (target_row > self.hw_row) {
            try writeMove(out, 'B', target_row - self.hw_row);
        } else if (target_row < self.hw_row) {
            try writeMove(out, 'A', self.hw_row - target_row);
        }
        try out.writeAll("\r\n");
    }

    /// Draw one frame. `lines` are plain ANSI rows (no `\r`, `\n`, and never
    /// wider than `width`); the reset suffix is appended here.
    pub fn render(
        self: *MainScreen,
        out: anytype,
        lines: []const []const u8,
        cursor: ?Cursor,
        width: usize,
        height: usize,
    ) !void {
        return self.renderIds(out, lines, &.{}, cursor, width, height);
    }

    /// `render`, with a per-line identity token (IR-6).
    ///
    /// `ids[i]` is the caller's promise that the bytes behind `lines[i]` never
    /// change while the token exists: the frame that paints a line from a
    /// cache reports the same token it reported last frame, so the change scan
    /// can prove the line unchanged without comparing a single byte, and the
    /// copy of it we adopted last frame is moved into this frame instead of
    /// being allocated again (`buildLines`). An empty `ids` means "compare
    /// everything", exactly like `render`.
    ///
    /// The token has to be a *token* and not the buffer's address: a freed
    /// buffer is very likely handed back at the same address with different
    /// bytes, so pointer equality alone would serve stale rows.
    pub fn renderIds(
        self: *MainScreen,
        out: anytype,
        lines: []const []const u8,
        ids: []const u64,
        cursor: ?Cursor,
        width: usize,
        height: usize,
    ) !void {
        if (width == 0 or height == 0) return;
        self.renderFrame(out, lines, ids, cursor, width, height) catch |err| {
            // The aborted frame's bytes (the stop sequence) are already
            // written; hand them to the terminal before the error travels.
            try flushOut(out);
            return err;
        };
        try flushOut(out);
        // The signal handler writes the same stop block a normal exit does.
        publishExitState(self.prev.items.len, self.hw_row);
    }

    fn renderFrame(
        self: *MainScreen,
        out: anytype,
        lines: []const []const u8,
        ids: []const u64,
        cursor: ?Cursor,
        width: usize,
        height: usize,
    ) !void {
        if (self.stopped) return;
        if (self.force_full) {
            self.force_full = false;
            self.resetRenderState();
        }

        const width_changed = if (self.prev_width) |pw| pw != 0 and pw != width else true;
        const height_changed = if (self.prev_height) |ph| ph != 0 and ph != height else true;
        const prev_buffer_len = if (self.prev_height) |ph|
            (if (ph > 0) self.prev_viewport_top + ph else height)
        else
            height;
        var prev_vtop: usize = if (height_changed) (prev_buffer_len -| height) else self.prev_viewport_top;
        var vtop = prev_vtop;
        var hw = self.hw_row;

        const prefix_limit = @min(lines.len, ids.len, self.prev.items.len, self.prev_ids.items.len);
        var prefix: usize = 0;
        while (prefix < prefix_limit and ids[prefix] != 0 and ids[prefix] == self.prev_ids.items[prefix]) {
            prefix += 1;
        }
        var new = self.spare_lines;
        defer {
            // After adopt(), new holds the previous frame. On error it holds
            // the partial candidate. In either case the live frame still owns
            // every shared row. Keep the index allocation for the next draw.
            for (new.items[@min(prefix, new.items.len)..], prefix..) |line, i| {
                if (i < self.prev.items.len and line.ptr == self.prev.items[i].ptr) continue;
                self.alloc.free(line);
            }
            new.clearRetainingCapacity();
            self.spare_lines = new;
        }
        try self.buildLines(&new, lines, ids, prefix);

        if (self.viewport_covered) {
            try self.fullRender(out, &new, cursor, width, height, .viewport);
            self.viewport_covered = false;
            return;
        }

        // 1. First frame: no clear, whatever the shell printed stays above.
        if (self.prev.items.len == 0 and !width_changed and !height_changed) {
            return self.fullRender(out, &new, cursor, width, height, .initial);
        }
        // Width changes rewrap the document and height changes move the
        // viewport. If every session row was visible and still fits, older
        // scrollback belongs to the shell. Replace just the visible rows.
        if (width_changed or height_changed) {
            const fit_before = self.prev_height != null and self.prev_viewport_top == 0 and self.max_rendered <= self.prev_height.?;
            return self.fullRender(out, &new, cursor, width, height, if (fit_before and new.items.len <= height) .viewport else .reset);
        }
        // 4. clearOnShrink (default off) clears the blank rows below.
        if (self.clear_on_shrink and new.items.len < self.max_rendered) {
            return self.fullRender(out, &new, cursor, width, height, .reset);
        }

        // 5. First and last changed line, "" standing in for a missing line.
        var first_changed: ?usize = null;
        var last_changed: usize = 0;
        const max_lines = @max(new.items.len, self.prev.items.len);
        var i: usize = prefix;
        while (i < max_lines) : (i += 1) {
            const new_line: []const u8 = if (i < new.items.len) new.items[i] else "";
            if (!self.lineEqual(i, new_line)) {
                if (first_changed == null) first_changed = i;
                last_changed = i;
            }
        }
        // 6. Appended lines are a change even when the text repeats.
        const appended = new.items.len > self.prev.items.len;
        if (appended) {
            if (first_changed == null) first_changed = self.prev.items.len;
            last_changed = new.items.len - 1;
        }

        // 8. Nothing changed: only the hardware cursor may have moved.
        const first = first_changed orelse {
            try self.positionHardwareCursor(out, cursor, new.items.len);
            self.adopt(&new);
            self.prev_viewport_top = prev_vtop;
            self.prev_height = height;
            return;
        };
        // 7. Appending straight after the previous last line can scroll.
        const append_start = appended and first == self.prev.items.len and first > 0;

        // 9. All changes are deletions: blank the leftover rows, no replay.
        if (first >= new.items.len) {
            if (self.prev.items.len > new.items.len) {
                // Move to the end of the new content (clamped to 0 when empty).
                const target_row = new.items.len -| 1;
                // Both fallbacks are decided before anything is written.
                if (target_row < prev_vtop) return self.fullRender(out, &new, cursor, width, height, .reset);
                const extra = self.prev.items.len - new.items.len;
                if (extra > height) return self.fullRender(out, &new, cursor, width, height, .reset);

                self.body.clearRetainingCapacity();
                try self.bodyAppend(sync_begin);
                try self.bodyDelta(computeLineDiff(hw, prev_vtop, target_row, vtop));
                try self.bodyAppend("\r");
                const clear_start: usize = if (new.items.len == 0) 0 else 1;
                if (extra > 0 and clear_start > 0) try self.bodyMove('B', clear_start);
                var k: usize = 0;
                while (k < extra) : (k += 1) {
                    try self.bodyAppend("\r\x1b[2K");
                    if (k + 1 < extra) try self.bodyMove('B', 1);
                }
                const move_back = (extra -| 1) + clear_start;
                if (move_back > 0) try self.bodyMove('A', move_back);
                try self.bodyAppend(sync_end);
                try self.emitBody(out);
                self.cursor_row = target_row;
                self.hw_row = target_row;
            }
            try self.positionHardwareCursor(out, cursor, new.items.len);
            self.adopt(&new);
            self.prev_width = width;
            self.prev_height = height;
            self.prev_viewport_top = prev_vtop;
            return;
        }

        // 10. A change above the viewport already left the screen: replay.
        if (first < prev_vtop) return self.fullRender(out, &new, cursor, width, height, .reset);

        // 11. Differential write of the changed range.
        self.body.clearRetainingCapacity();
        try self.bodyAppend(sync_begin);
        const prev_bottom = prev_vtop + height - 1;
        const move_target = if (append_start) first - 1 else first;
        if (move_target > prev_bottom) {
            // The target row is below the last screen row: scroll first.
            const cur_screen_row = @min(height - 1, hw -| prev_vtop);
            const move_to_bottom = height - 1 - cur_screen_row;
            if (move_to_bottom > 0) try self.bodyMove('B', move_to_bottom);
            const scroll = move_target - prev_bottom;
            var s: usize = 0;
            while (s < scroll) : (s += 1) try self.bodyAppend("\r\n");
            prev_vtop += scroll;
            vtop += scroll;
            hw = move_target;
        }
        try self.bodyDelta(computeLineDiff(hw, prev_vtop, move_target, vtop));
        try self.bodyAppend(if (append_start) "\r\n" else "\r");
        // Only the changed range, not everything to the end.
        const render_end = @min(last_changed, new.items.len - 1);
        var row = first;
        while (row <= render_end) : (row += 1) {
            if (row > first) try self.bodyAppend("\r\n");
            try self.bodyAppend("\x1b[2K");
            const line = new.items[row];
            // Pi refuses to diff a row wider than the terminal: he writes a
            // crash log, stops the screen and throws (`tms:469-494`).
            if (visibleWidth(line) > width) {
                try self.abortTooWideLine(out);
                return error.LineTooWide;
            }
            try self.bodyAppend(line);
        }
        var final_cursor_row = render_end;
        if (self.prev.items.len > new.items.len) {
            // Move to the end of the new content first if we stopped before it.
            if (render_end < new.items.len - 1) {
                try self.bodyMove('B', new.items.len - 1 - render_end);
                final_cursor_row = new.items.len - 1;
            }
            const extra = self.prev.items.len - new.items.len;
            var k: usize = 0;
            while (k < extra) : (k += 1) try self.bodyAppend("\r\n\x1b[2K");
            try self.bodyMove('A', extra);
        }
        try self.bodyAppend(sync_end);
        try self.emitBody(out);

        self.cursor_row = new.items.len -| 1;
        self.hw_row = final_cursor_row;
        self.max_rendered = @max(self.max_rendered, new.items.len);
        self.prev_viewport_top = @max(prev_vtop, (final_cursor_row + 1) -| height);
        try self.positionHardwareCursor(out, cursor, new.items.len);
        self.adopt(&new);
        self.prev_width = width;
        self.prev_height = height;
    }

    /// Paint a complete frame. The first paint starts at the shell cursor.
    fn fullRender(
        self: *MainScreen,
        out: anytype,
        new: *std.ArrayListUnmanaged([]u8),
        cursor: ?Cursor,
        width: usize,
        height: usize,
        mode: enum { initial, viewport, reset },
    ) !void {
        self.full_redraws += 1;
        self.body.clearRetainingCapacity();
        try self.bodyAppend(sync_begin);
        switch (mode) {
            .initial => {},
            // Home + ED0 replaces the visible rows without pushing them into
            // scrollback on terminals that implement ED2 that way.
            .viewport => try self.bodyAppend("\x1b[H\x1b[J"),
            .reset => {
                try self.bodyAppend(clear_screen);
                if (self.clear_scrollback) try self.bodyAppend(clear_scrollback);
            },
        }
        // On dashboard close the old prefix is still in scrollback. Replay
        // only the covered viewport and rows produced while it was hidden.
        const first = if (self.viewport_covered)
            @min(self.prev_viewport_top, new.items.len -| height)
        else
            0;
        for (new.items[first..], 0..) |line, i| {
            if (i > 0) try self.bodyAppend("\r\n");
            try self.bodyAppend(line);
        }
        try self.bodyAppend(sync_end);
        try self.emitBody(out);
        self.cursor_row = new.items.len -| 1;
        self.hw_row = self.cursor_row;
        if (mode != .initial) {
            self.max_rendered = new.items.len;
        } else {
            self.max_rendered = @max(self.max_rendered, new.items.len);
        }
        self.prev_viewport_top = @max(height, new.items.len) - height;
        try self.positionHardwareCursor(out, cursor, new.items.len);
        self.adopt(new);
        self.prev_width = width;
        self.prev_height = height;
    }

    /// Pi's `positionHardwareCursor` (`tms:564-593`): relative row move, an
    /// absolute *column* move, then the cursor's visibility. Writes no
    /// absolute cursor address.
    fn positionHardwareCursor(self: *MainScreen, out: anytype, cursor: ?Cursor, total_lines: usize) !void {
        const c = cursor orelse {
            try out.writeAll(hide_cursor);
            return;
        };
        if (total_lines == 0) {
            try out.writeAll(hide_cursor);
            return;
        }
        const target_row = @min(c.row, total_lines - 1);
        const target_col = c.col;
        if (target_row > self.hw_row) {
            try writeMove(out, 'B', target_row - self.hw_row);
        } else if (target_row < self.hw_row) {
            try writeMove(out, 'A', self.hw_row - target_row);
        }
        try writeMove(out, 'G', target_col + 1);
        self.hw_row = target_row;
        try out.writeAll(if (self.show_hw_cursor) show_cursor else hide_cursor);
    }

    /// Is the new line `i` equal to the line this screen adopted last frame?
    ///
    /// IR-6: a matching identity token is proof of equality, so the byte
    /// compare is skipped — that is the O(document) memcmp a frame of a long
    /// transcript otherwise pays. Without a token (or with a different one) the
    /// bytes decide, as Pi does.
    fn lineEqual(self: *MainScreen, i: usize, new_line: []const u8) bool {
        if (i < self.next_ids.items.len and i < self.prev_ids.items.len) {
            const id = self.next_ids.items[i];
            if (id != 0 and self.prev_ids.items[i] == id) return true;
        }
        const old_line: []const u8 = if (i < self.prev.items.len) self.prev.items[i] else "";
        self.compare_calls += 1;
        return std.mem.eql(u8, old_line, new_line);
    }

    /// Copy every line with Pi's `applyLineResets` suffix appended.
    ///
    /// With an identity token that matches the frame before (`ids[i]`) and the
    /// same token on our own copy, the line is unchanged: this screen's copy is
    /// shared with the candidate until the frame is successfully adopted.
    fn buildLines(
        self: *MainScreen,
        dst: *std.ArrayListUnmanaged([]u8),
        lines: []const []const u8,
        ids: []const u64,
        prefix: usize,
    ) !void {
        try dst.ensureTotalCapacity(self.alloc, lines.len);
        self.next_ids.clearRetainingCapacity();
        try self.next_ids.ensureTotalCapacity(self.alloc, lines.len);
        dst.appendSliceAssumeCapacity(self.prev.items[0..prefix]);
        self.next_ids.appendSliceAssumeCapacity(ids[0..prefix]);
        for (lines[prefix..], prefix..) |line, i| {
            const id: u64 = if (i < ids.len) ids[i] else 0;
            self.next_ids.appendAssumeCapacity(id);
            if (id != 0 and i < self.prev_ids.items.len and self.prev_ids.items[i] == id and
                i < self.prev.items.len and self.prev.items[i].len != 0)
            {
                dst.appendAssumeCapacity(self.prev.items[i]);
                continue;
            }
            // A raw CR, LF or other control byte would move the terminal
            // cursor behind the diff's back. Frame cells never hold one.
            std.debug.assert(std.mem.indexOfAny(u8, line, "\r\n") == null);
            var out: std.ArrayListUnmanaged(u8) = .empty;
            errdefer out.deinit(self.alloc);
            try normalizeTerminalOutput(self.alloc, &out, line);
            try out.appendSlice(self.alloc, line_reset);
            dst.appendAssumeCapacity(try out.toOwnedSlice(self.alloc));
        }
    }

    fn bodyAppend(self: *MainScreen, bytes: []const u8) !void {
        try self.body.appendSlice(self.alloc, bytes);
    }

    fn bodyMove(self: *MainScreen, comptime final: u8, n: usize) !void {
        var buf: [24]u8 = undefined;
        const seq = std.fmt.bufPrint(&buf, "\x1b[{d}" ++ [_]u8{final}, .{n}) catch return error.Overflow;
        try self.bodyAppend(seq);
    }

    fn bodyDelta(self: *MainScreen, delta: isize) !void {
        if (delta > 0) {
            try self.bodyMove('B', @intCast(delta));
        } else if (delta < 0) {
            try self.bodyMove('A', @intCast(-delta));
        }
    }

    fn emitBody(self: *MainScreen, out: anytype) !void {
        try out.writeAll(self.body.items);
        self.body.clearRetainingCapacity();
    }

    /// Pi's `this.stop()` in the too-wide-line crash path: the half-built
    /// frame is thrown away, `beforeTerminalStop` runs, and `TuiBase.stop()`
    /// shows the cursor again before the error surfaces.
    fn abortTooWideLine(self: *MainScreen, out: anytype) !void {
        self.body.clearRetainingCapacity();
        try self.stop(out);
        try out.writeAll(show_cursor);
    }

    fn adopt(self: *MainScreen, new: *std.ArrayListUnmanaged([]u8)) void {
        std.mem.swap(std.ArrayListUnmanaged([]u8), &self.prev, new);
        // The tokens travel with the lines they belong to.
        std.mem.swap(std.ArrayListUnmanaged(u64), &self.prev_ids, &self.next_ids);
        self.next_ids.clearRetainingCapacity();
    }

    fn dropPrev(self: *MainScreen) void {
        for (self.prev.items) |l| {
            if (l.len != 0) self.alloc.free(l);
        }
        self.prev.clearRetainingCapacity();
        self.prev_ids.clearRetainingCapacity();
    }
};

/// Pi's `computeLineDiff`: how many screen rows to move from the hardware
/// cursor to `target_row`. Screen rows may go negative, so signed.
fn computeLineDiff(hw_row: usize, from_top: usize, target_row: usize, to_top: usize) isize {
    const cur_screen: isize = @as(isize, @intCast(hw_row)) - @as(isize, @intCast(from_top));
    const target_screen: isize = @as(isize, @intCast(target_row)) - @as(isize, @intCast(to_top));
    return target_screen - cur_screen;
}

/// Pi's `normalizeTerminalOutput` (`utils.js:346-365`): a tab becomes three
/// spaces, escape sequences are copied untouched. (Pi also decomposes Thai and
/// Lao AM vowels here; pz's grapheme layer never emits those two code points as
/// one character, so that branch has nothing to rewrite.)
fn normalizeTerminalOutput(alloc: std.mem.Allocator, dst: *std.ArrayListUnmanaged(u8), line: []const u8) !void {
    if (std.mem.indexOfScalar(u8, line, '\t') == null) {
        try dst.appendSlice(alloc, line);
        return;
    }
    var i: usize = 0;
    while (i < line.len) {
        if (line[i] == 0x1b) {
            const n = escapeLen(line, i);
            try dst.appendSlice(alloc, line[i..][0..n]);
            i += n;
            continue;
        }
        if (line[i] == '\t') {
            try dst.appendSlice(alloc, "   ");
        } else {
            try dst.append(alloc, line[i]);
        }
        i += 1;
    }
}

/// Length of the escape sequence that starts at `at` (which holds `ESC`).
fn escapeLen(line: []const u8, at: usize) usize {
    var i = at + 1;
    if (i >= line.len) return 1;
    switch (line[i]) {
        '[' => {
            i += 1;
            while (i < line.len) : (i += 1) {
                if (line[i] >= 0x40 and line[i] <= 0x7e) return i + 1 - at;
            }
            return line.len - at;
        },
        ']', 'P', '_', '^' => {
            i += 1;
            while (i < line.len) : (i += 1) {
                if (line[i] == 0x07) return i + 1 - at;
                if (line[i] == 0x1b and i + 1 < line.len and line[i + 1] == '\\') return i + 2 - at;
            }
            return line.len - at;
        },
        else => return @min(2, line.len - at),
    }
}

/// Pi's `visibleWidth` (`utils.js`): the display columns a line occupies, ANSI
/// escape sequences contributing nothing. Used only for the guard that makes
/// Pi throw when a differential frame would rewrite an over-wide row.
fn visibleWidth(line: []const u8) usize {
    var w: usize = 0;
    var i: usize = 0;
    while (i < line.len) {
        if (line[i] == 0x1b) {
            i += escapeLen(line, i);
            continue;
        }
        const n = std.unicode.utf8ByteSequenceLength(line[i]) catch {
            i += 1;
            w += 1;
            continue;
        };
        if (i + n > line.len) {
            w += 1;
            break;
        }
        const cp = std.unicode.utf8Decode(line[i..][0..n]) catch {
            i += 1;
            w += 1;
            continue;
        };
        w += wcwidth.wcwidth(cp);
        i += n;
    }
    return w;
}

fn writeMove(out: anytype, comptime final: u8, n: usize) !void {
    var buf: [24]u8 = undefined;
    const seq = std.fmt.bufPrint(&buf, "\x1b[{d}" ++ [_]u8{final}, .{n}) catch return error.Overflow;
    try out.writeAll(seq);
}

fn flushOut(out: anytype) !void {
    if (comptime @hasDecl(@typeInfo(@TypeOf(out)).pointer.child, "flush")) try out.flush();
}

// ── Tests ──
//
// A small driver: render one frame into a buffer, feed the terminal emulator,
// then ask it for the document (scrollback + screen). "doc" is therefore the
// text a user could select, which is what these tests are about.

const vscreen = @import("vscreen.zig");
const TestBuf = @import("test_buf.zig").TestBuf;

const Rig = struct {
    alloc: std.mem.Allocator,
    ms: MainScreen,
    vs: vscreen.VScreen,
    raw: [16384]u8 = undefined,
    w: usize,
    h: usize,
    /// The viewport top and hardware-cursor row the last frame started from:
    /// `auditFrame` needs the state before the frame, and `MainScreen` only
    /// keeps the state after it.
    audit_vtop: usize = 0,
    audit_hw: usize = 0,
    /// A frame sized so a whole document fits: the tests only look at the
    /// rows they wrote.
    fn init(alloc: std.mem.Allocator, w: usize, h: usize) !Rig {
        return .{
            .alloc = alloc,
            .ms = MainScreen.init(alloc),
            .vs = try vscreen.VScreen.init(alloc, w, h),
            .w = w,
            .h = h,
        };
    }

    fn deinit(self: *Rig) void {
        self.ms.deinit();
        self.vs.deinit();
    }

    fn resize(self: *Rig, w: usize, h: usize) !void {
        try self.vs.resize(w, h);
        self.w = w;
        self.h = h;
    }

    /// Render and feed; returns the bytes this frame wrote.
    fn frame(self: *Rig, lines: []const []const u8, cursor: ?Cursor) ![]const u8 {
        var out = TestBuf.init(self.raw[0..]);
        try self.ms.render(&out, lines, cursor, self.w, self.h);
        self.vs.feed(out.view());
        return out.view();
    }

    /// Render one frame and audit it: nothing it writes may land on a row that
    /// has already scrolled off (IR-2).
    fn auditedFrame(self: *Rig, lines: []const []const u8, cursor: ?Cursor) ![]const u8 {
        self.audit_vtop = self.ms.prev_viewport_top;
        self.audit_hw = self.ms.hw_row;
        const bytes = try self.frame(lines, cursor);
        try auditFrame(self, bytes);
        return bytes;
    }

    fn doc(self: *Rig) ![]u8 {
        return self.vs.docText(self.alloc);
    }
};

/// `line N` strings without allocations.
fn makeLines(buf: [][]u8, out: [][]const u8, n: usize) void {
    for (0..n) |i| out[i] = std.fmt.bufPrint(buf[i], "line {d}", .{i}) catch unreachable;
}

fn countOccurrences(haystack: []const u8, needle: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, haystack, i, needle)) |at| {
        n += 1;
        i = at + needle.len;
    }
    return n;
}

/// The document is exactly `lines`, row for row: no duplicate, no gap, no
/// stray blank row. `docText` trims trailing blanks, so a shorter list fails.
fn expectDocLines(doc: []const u8, lines: []const []const u8) !void {
    var it = std.mem.splitScalar(u8, doc, '\n');
    for (lines) |want| {
        const got = it.next() orelse {
            std.debug.print("IR7: the document ends before '{s}':\n{s}\n", .{ want, doc });
            return error.TestUnexpectedResult;
        };
        if (!std.mem.eql(u8, got, want)) {
            std.debug.print("IR7: wanted '{s}', got '{s}' in:\n{s}\n", .{ want, got, doc });
            return error.TestUnexpectedResult;
        }
    }
    if (it.next()) |extra| {
        std.debug.print("IR7: the document goes on with '{s}' in:\n{s}\n", .{ extra, doc });
        return error.TestUnexpectedResult;
    }
}

test "IR1 main_screen: the first frame is written without a clear" {
    const alloc = std.testing.allocator;
    var rig = try Rig.init(alloc, 20, 10);
    defer rig.deinit();
    // The shell wrote a prompt and left the cursor on the next row.
    rig.vs.feed("$ pz\r\n");

    const lines = [_][]const u8{ "a", "b", "c" };
    const bytes = try rig.frame(&lines, null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\x1b[2J") == null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\x1b[3J") == null);
    // No absolute cursor address: regular mode only moves relatively.
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\x1b[1;1H") == null);

    const doc = try rig.doc();
    defer alloc.free(doc);
    // The document starts where the shell left the cursor, below its output.
    try std.testing.expectEqualStrings("$ pz\na\nb\nc", doc);
}

test "IR1 main_screen: appending a line rewrites only that line" {
    const alloc = std.testing.allocator;
    var rig = try Rig.init(alloc, 20, 10);
    defer rig.deinit();

    var bufs: [4][16]u8 = undefined;
    var bufs_slice: [4][]u8 = undefined;
    for (&bufs, 0..) |*b, i| bufs_slice[i] = b;
    var lines: [4][]const u8 = undefined;
    makeLines(&bufs_slice, &lines, 3);
    _ = try rig.frame(lines[0..3], null);
    try std.testing.expectEqual(@as(usize, 1), rig.ms.full_redraws);

    makeLines(&bufs_slice, &lines, 4);
    const bytes = try rig.frame(lines[0..4], null);
    try std.testing.expectEqual(@as(usize, 1), countOccurrences(bytes, "\x1b[2K"));
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\x1b[2J") == null);
    // The appended line is written after a line break, not by clearing.
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\r\n") != null);
    try std.testing.expectEqual(@as(usize, 1), rig.ms.full_redraws);

    const doc = try rig.doc();
    defer alloc.free(doc);
    try std.testing.expectEqualStrings("line 0\nline 1\nline 2\nline 3", doc);
}

test "IR1 main_screen: changing the last line rewrites only that line" {
    const alloc = std.testing.allocator;
    var rig = try Rig.init(alloc, 20, 10);
    defer rig.deinit();

    var bufs: [3][16]u8 = undefined;
    var bufs_slice: [3][]u8 = undefined;
    for (&bufs, 0..) |*b, i| bufs_slice[i] = b;
    var lines: [3][]const u8 = undefined;
    makeLines(&bufs_slice, &lines, 3);
    _ = try rig.frame(&lines, null);

    lines[2] = "line 2!";
    const bytes = try rig.frame(&lines, null);
    try std.testing.expectEqual(@as(usize, 1), countOccurrences(bytes, "\x1b[2K"));
    // The rewrite stays on the cursor's own row: no line break.
    try std.testing.expectEqual(@as(usize, 0), countOccurrences(bytes, "\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\x1b[2J") == null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "line 2!") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "line 0") == null);

    const doc = try rig.doc();
    defer alloc.free(doc);
    try std.testing.expectEqualStrings("line 0\nline 1\nline 2!", doc);
}

test "IR1 main_screen: a change inside the viewport rewrites only that row" {
    const alloc = std.testing.allocator;
    var rig = try Rig.init(alloc, 20, 4);
    defer rig.deinit();

    var bufs: [7][16]u8 = undefined;
    var bufs_slice: [7][]u8 = undefined;
    for (&bufs, 0..) |*b, i| bufs_slice[i] = b;
    var lines: [7][]const u8 = undefined;
    makeLines(&bufs_slice, &lines, 7);
    _ = try rig.frame(&lines, null);
    // 7 lines in 4 rows: the top three left the screen.
    try std.testing.expectEqual(@as(usize, 3), rig.vs.scrollback.items.len);

    lines[4] = "line 4!";
    const bytes = try rig.frame(&lines, null);
    try std.testing.expectEqual(@as(usize, 1), countOccurrences(bytes, "\x1b[2K"));
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\x1b[2J") == null);
    // Row 4 sits two screen rows above the hardware cursor on row 6.
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\x1b[2A") != null);
    try std.testing.expectEqual(@as(usize, 1), rig.ms.full_redraws);

    const doc = try rig.doc();
    defer alloc.free(doc);
    try std.testing.expectEqualStrings("line 0\nline 1\nline 2\nline 3\nline 4!\nline 5\nline 6", doc);
}

test "IR1 main_screen: history longer than the screen reaches scrollback and the last frame is intact" {
    const alloc = std.testing.allocator;
    var rig = try Rig.init(alloc, 20, 10);
    defer rig.deinit();

    var bufs: [30][16]u8 = undefined;
    var bufs_slice: [30][]u8 = undefined;
    for (&bufs, 0..) |*b, i| bufs_slice[i] = b;
    var lines: [30][]const u8 = undefined;
    makeLines(&bufs_slice, &lines, 30);
    _ = try rig.frame(&lines, null);
    try std.testing.expectEqual(@as(usize, 20), rig.vs.scrollback.items.len);

    lines[28] = "line 28!";
    lines[29] = "line 29!";
    const bytes = try rig.frame(&lines, null);
    // Exactly the two changed rows, and no full redraw to place them.
    try std.testing.expectEqual(@as(usize, 2), countOccurrences(bytes, "\x1b[2K"));
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\x1b[2J") == null);
    try std.testing.expectEqual(@as(usize, 1), rig.ms.full_redraws);

    const doc = try rig.doc();
    defer alloc.free(doc);
    var want: std.ArrayListUnmanaged(u8) = .empty;
    defer want.deinit(alloc);
    for (0..30) |i| {
        if (i > 0) try want.append(alloc, '\n');
        if (i == 28) {
            try want.appendSlice(alloc, "line 28!");
        } else if (i == 29) {
            try want.appendSlice(alloc, "line 29!");
        } else {
            try want.print(alloc, "line {d}", .{i});
        }
    }
    try std.testing.expectEqualStrings(want.items, doc);
}

test "IR1 main_screen: a change above the viewport clears screen and scrollback and replays" {
    const alloc = std.testing.allocator;
    var rig = try Rig.init(alloc, 20, 10);
    defer rig.deinit();

    var bufs: [30][16]u8 = undefined;
    var bufs_slice: [30][]u8 = undefined;
    for (&bufs, 0..) |*b, i| bufs_slice[i] = b;
    var lines: [30][]const u8 = undefined;
    makeLines(&bufs_slice, &lines, 30);
    _ = try rig.frame(&lines, null);

    // Row 0 already scrolled off: it can only change by replaying everything.
    lines[0] = "line 0!";
    const bytes = try rig.frame(&lines, null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\x1b[2J\x1b[H\x1b[3J") != null);
    try std.testing.expectEqual(@as(usize, 2), rig.ms.full_redraws);
    // The scrollback was cleared before the replay, so nothing is doubled.
    try std.testing.expect(std.mem.indexOf(u8, bytes, "line 0!") != null);

    const doc = try rig.doc();
    defer alloc.free(doc);
    try std.testing.expectEqual(@as(usize, 1), countOccurrences(doc, "line 0!"));
    try std.testing.expectEqual(@as(usize, 1), countOccurrences(doc, "line 0"));
    try std.testing.expectEqual(@as(usize, 1), countOccurrences(doc, "line 29"));
    // 30 lines, no duplicates, no gaps: 30 document rows.
    try std.testing.expectEqual(@as(usize, 30), std.mem.count(u8, doc, "\n") + 1);
}

test "IR1 main_screen: shrink blanks leftover rows and the cursor ends under the new content" {
    const alloc = std.testing.allocator;
    var rig = try Rig.init(alloc, 20, 10);
    defer rig.deinit();

    var bufs: [12][16]u8 = undefined;
    var bufs_slice: [12][]u8 = undefined;
    for (&bufs, 0..) |*b, i| bufs_slice[i] = b;
    var lines: [12][]const u8 = undefined;
    makeLines(&bufs_slice, &lines, 12);
    _ = try rig.frame(&lines, null);
    try std.testing.expectEqual(@as(usize, 2), rig.vs.scrollback.items.len);

    const bytes = try rig.frame(lines[0..9], null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\x1b[2J") == null);
    try std.testing.expectEqual(@as(usize, 3), countOccurrences(bytes, "\x1b[2K"));
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\x1b[3A") != null);

    // Screen rows 7..9 held lines 9..11 and are blank now.
    for (7..10) |row| {
        const text = try rig.vs.rowText(alloc, row);
        defer alloc.free(text);
        try std.testing.expectEqualStrings("", text);
    }
    // The cursor is back on the last line of the new content (document row 8).
    try std.testing.expectEqual(@as(usize, 6), rig.vs.row);

    const doc = try rig.doc();
    defer alloc.free(doc);
    try std.testing.expectEqualStrings(
        "line 0\nline 1\nline 2\nline 3\nline 4\nline 5\nline 6\nline 7\nline 8",
        doc,
    );
}

test "IR1 main_screen: a deletion that moves the target above the viewport replays" {
    const alloc = std.testing.allocator;
    var rig = try Rig.init(alloc, 20, 10);
    defer rig.deinit();

    var bufs: [30][16]u8 = undefined;
    var bufs_slice: [30][]u8 = undefined;
    for (&bufs, 0..) |*b, i| bufs_slice[i] = b;
    var lines: [30][]const u8 = undefined;
    makeLines(&bufs_slice, &lines, 30);
    _ = try rig.frame(&lines, null);

    // Six rows left: the last line moves above the old viewport top.
    const bytes = try rig.frame(lines[0..6], null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\x1b[2J\x1b[H\x1b[3J") != null);
    try std.testing.expectEqual(@as(usize, 2), rig.ms.full_redraws);

    const doc = try rig.doc();
    defer alloc.free(doc);
    try std.testing.expectEqualStrings(
        "line 0\nline 1\nline 2\nline 3\nline 4\nline 5",
        doc,
    );
}

test "a short session resize preserves terminal scrollback and restores its editor cursor" {
    var rig = try Rig.init(std.testing.allocator, 22, 6);
    defer rig.deinit();
    rig.vs.feed("OLDER SHELL OUTPUT\r\n\r\n\r\n\r\n\r\n\r\n$ pz\r\n");
    const lines = [_][]const u8{ "session", "draft" };
    _ = try rig.frame(&lines, .{ .row = 1, .col = 2 });
    try rig.resize(32, 8);
    const bytes = try rig.frame(&lines, .{ .row = 1, .col = 2 });
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\x1b[3J") == null);
    const doc = try rig.doc();
    defer std.testing.allocator.free(doc);
    try std.testing.expect(std.mem.indexOf(u8, doc, "OLDER SHELL OUTPUT") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, doc, "draft"));
    try std.testing.expectEqual(@as(usize, 2), rig.vs.col);
}

test "IR1 main_screen: any size change is a full redraw" {
    const alloc = std.testing.allocator;
    var rig = try Rig.init(alloc, 20, 10);
    defer rig.deinit();

    var bufs: [12][16]u8 = undefined;
    var bufs_slice: [12][]u8 = undefined;
    for (&bufs, 0..) |*b, i| bufs_slice[i] = b;
    var lines: [12][]const u8 = undefined;
    makeLines(&bufs_slice, &lines, 12);
    _ = try rig.frame(&lines, null);
    try std.testing.expectEqual(@as(usize, 1), rig.ms.full_redraws);

    try rig.resize(24, 10);
    const width_bytes = try rig.frame(&lines, null);
    try std.testing.expectEqual(@as(usize, 2), rig.ms.full_redraws);
    try std.testing.expect(std.mem.indexOf(u8, width_bytes, "\x1b[2J\x1b[H\x1b[3J") != null);

    try rig.resize(24, 12);
    _ = try rig.frame(&lines, null);
    try std.testing.expectEqual(@as(usize, 3), rig.ms.full_redraws);

    const doc = try rig.doc();
    defer alloc.free(doc);
    try std.testing.expectEqual(@as(usize, 12), std.mem.count(u8, doc, "\n") + 1);
    try std.testing.expectEqual(@as(usize, 1), countOccurrences(doc, "line 0"));
    try std.testing.expectEqual(@as(usize, 1), countOccurrences(doc, "line 11"));
}

test "IR1 main_screen: forceRedraw replays the document once" {
    const alloc = std.testing.allocator;
    var rig = try Rig.init(alloc, 20, 10);
    defer rig.deinit();

    var bufs: [12][16]u8 = undefined;
    var bufs_slice: [12][]u8 = undefined;
    for (&bufs, 0..) |*b, i| bufs_slice[i] = b;
    var lines: [12][]const u8 = undefined;
    makeLines(&bufs_slice, &lines, 12);
    _ = try rig.frame(&lines, null);

    rig.ms.forceRedraw();
    const bytes = try rig.frame(&lines, null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\x1b[2J\x1b[H\x1b[3J") != null);
    try std.testing.expectEqual(@as(usize, 2), rig.ms.full_redraws);

    const doc = try rig.doc();
    defer alloc.free(doc);
    try std.testing.expectEqual(@as(usize, 12), std.mem.count(u8, doc, "\n") + 1);
}

test "IR1 main_screen: the hardware cursor gets a relative row move and a column move" {
    const alloc = std.testing.allocator;
    var rig = try Rig.init(alloc, 20, 6);
    defer rig.deinit();
    rig.ms.show_hw_cursor = true;

    const lines = [_][]const u8{ "chat1", "chat2", "chat3", "chat4", "editor", "footer" };
    const bytes = try rig.frame(&lines, .{ .row = 3, .col = 2 });
    // From the last line up to row 3, then to column 3 (1-based), then show.
    try std.testing.expect(std.mem.endsWith(u8, bytes, "\x1b[2A\x1b[3G\x1b[?25h"));
    try std.testing.expectEqual(@as(usize, 3), rig.vs.row);

    // A hidden cursor writes only the hide sequence.
    var out = TestBuf.init(rig.raw[0..]);
    try rig.ms.render(&out, &lines, null, rig.w, rig.h);
    try std.testing.expect(std.mem.endsWith(u8, out.view(), "\x1b[?25l"));
}

test "IR1 main_screen: stop steps one row below the last line" {
    const alloc = std.testing.allocator;
    var rig = try Rig.init(alloc, 20, 10);
    defer rig.deinit();
    rig.ms.show_hw_cursor = true;

    var bufs: [7][16]u8 = undefined;
    var bufs_slice: [7][]u8 = undefined;
    for (&bufs, 0..) |*b, i| bufs_slice[i] = b;
    var lines: [7][]const u8 = undefined;
    makeLines(&bufs_slice, &lines, 7);
    _ = try rig.frame(&lines, .{ .row = 4, .col = 0 });

    var raw: [64]u8 = undefined;
    var out = TestBuf.init(raw[0..]);
    try rig.ms.stop(&out);
    // A space over the cursor cell, three rows down, then a line break.
    try std.testing.expectEqualStrings(" \x1b[3B\r\n", out.view());

    // Nothing was drawn: nothing to restore.
    var fresh = MainScreen.init(alloc);
    defer fresh.deinit();
    var raw2: [16]u8 = undefined;
    var out2 = TestBuf.init(raw2[0..]);
    try fresh.stop(&out2);
    try std.testing.expectEqual(@as(usize, 0), out2.view().len);
}

// ── IR-7: lifecycle and the edges ──

test "IR7 resize: 80x24 to 100x24 to 80x30 each produce one full redraw and the document stays intact" {
    // Pi answers a resize with one clear-and-replay (`tms:300-312`): a width
    // change re-wraps every line and a height change moves the viewport, so
    // neither can be diffed against the previous frame. pz's `MainScreen` sees
    // the new size on the next `render` and takes the same branch; the run
    // only has to hand it the new width and height (plan IR-7).
    const alloc = std.testing.allocator;
    var rig = try Rig.init(alloc, 80, 24);
    defer rig.deinit();

    var bufs: [30][24]u8 = undefined;
    var bufs_slice: [30][]u8 = undefined;
    for (&bufs, 0..) |*b, i| bufs_slice[i] = b;
    var lines: [30][]const u8 = undefined;
    makeLines(&bufs_slice, &lines, 30);

    _ = try rig.frame(&lines, null);
    try std.testing.expectEqual(@as(usize, 1), rig.ms.full_redraws);

    // A width change.
    try rig.resize(100, 24);
    const wide = try rig.frame(&lines, null);
    try std.testing.expectEqual(@as(usize, 2), rig.ms.full_redraws);
    try std.testing.expect(std.mem.indexOf(u8, wide, "\x1b[2J\x1b[H\x1b[3J") != null);
    const doc_wide = try rig.doc();
    defer alloc.free(doc_wide);
    try expectDocLines(doc_wide, &lines);

    // A height change (and the width back): the viewport moves, so the whole
    // document is replayed again — once.
    try rig.resize(80, 30);
    const tall = try rig.frame(&lines, null);
    try std.testing.expectEqual(@as(usize, 3), rig.ms.full_redraws);
    try std.testing.expect(std.mem.indexOf(u8, tall, "\x1b[2J\x1b[H\x1b[3J") != null);
    try std.testing.expectEqual(@as(usize, 1), countOccurrences(tall, "\x1b[2J"));

    const doc = try rig.doc();
    defer alloc.free(doc);
    try expectDocLines(doc, &lines);

    // The frame after a resize is a normal frame again: a settled document
    // writes no rows.
    const settled = try rig.frame(&lines, null);
    try std.testing.expectEqual(@as(usize, 3), rig.ms.full_redraws);
    try std.testing.expect(std.mem.indexOf(u8, settled, "\x1b[2J") == null);
    try std.testing.expect(std.mem.indexOf(u8, settled, "\x1b[2K") == null);
}

test "IR7 exit: the SIGTERM restore is the stop block plus Pi's restoreOnExit" {
    // Pi's signal shutdown (`interactive-mode.js:3444-3452`) runs `ui.stop()`
    // — `beforeTerminalStop`'s block (`tms:140-151`) — and then the
    // `restoreOnExit` sequence (`tui:229-249`, `term:412-429`). A signal
    // handler may only call `write(2)`, so the block is built from two numbers
    // the last frame published, and the rest is a constant.
    var buf: [64]u8 = undefined;
    // 7 lines drawn, the cursor on the editor row (row 4): three rows down,
    // then a line break.
    try std.testing.expectEqualStrings(
        "\x1b[<u \x1b[3B\r\n" ++ restore_on_exit,
        stopAndRestoreBytes(&buf, 7, 4),
    );
    // The cursor already below the last line: no move.
    try std.testing.expectEqualStrings("\x1b[<u \r\n" ++ restore_on_exit, stopAndRestoreBytes(&buf, 7, 7));
    // The cursor below the frame (a taller editor): move up.
    try std.testing.expectEqualStrings("\x1b[<u \x1b[2A\r\n" ++ restore_on_exit, stopAndRestoreBytes(&buf, 7, 9));
    // Nothing was ever drawn: the Kitty pop and the mode resets, no block.
    try std.testing.expectEqualStrings("\x1b[<u" ++ restore_on_exit, stopAndRestoreBytes(&buf, 0, 0));

    // The handler reads what the last frame published.
    publishExitState(9, 5);
    try std.testing.expectEqualStrings("\x1b[<u \x1b[4B\r\n" ++ restore_on_exit, stopAndRestoreBytes(&buf, 9, 5));

    // A frame publishes its own geometry: the line count and the row the
    // terminal cursor was left on.
    const alloc = std.testing.allocator;
    var rig = try Rig.init(alloc, 20, 10);
    defer rig.deinit();
    rig.ms.show_hw_cursor = true;
    const frame_lines = [_][]const u8{ "chat", "border", "editor", "footer" };
    _ = try rig.frame(&frame_lines, .{ .row = 2, .col = 0 });
    try std.testing.expectEqual(@as(usize, 4), exitLines());
    try std.testing.expectEqual(rig.ms.hw_row, exitHwRow());
}

// ── IR-2: Pi's own bytes ──
//
// `tools/inline-oracle/gen.mjs` runs Pi 1.4.0's `TuiMainScreen` in Node against
// a fake terminal and records, byte for byte, what it writes for every frame
// of every scenario. The JSON files below are those recordings
// (`src/modes/tui/testdata/inline/`, provenance in `PROVENANCE.json`). Each
// test replays one scenario against pz's `MainScreen` and compares the bytes.

/// Bytes with escapes spelled out, for a readable failure message.
fn escaped(alloc: std.mem.Allocator, bytes: []const u8) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    const hex = "0123456789abcdef";
    for (bytes) |b| switch (b) {
        0x1b => try out.appendSlice(alloc, "\\e"),
        '\r' => try out.appendSlice(alloc, "\\r"),
        '\n' => try out.appendSlice(alloc, "\\n"),
        0x07 => try out.appendSlice(alloc, "\\a"),
        else => if (b < 0x20 or b > 0x7e) {
            try out.appendSlice(alloc, &[_]u8{ '\\', 'x', hex[b >> 4], hex[b & 0x0f] });
        } else {
            try out.append(alloc, b);
        },
    };
    return out.toOwnedSlice(alloc);
}

/// Replay one golden scenario: every step's bytes must equal Pi's.
fn runGolden(comptime json: []const u8) !void {
    const alloc = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    const name = root.get("scenario").?.string;

    var rig = try Rig.init(
        alloc,
        @intCast(root.get("cols").?.integer),
        @intCast(root.get("rows").?.integer),
    );
    defer rig.deinit();

    var lines: std.ArrayListUnmanaged([]const u8) = .empty;
    defer lines.deinit(alloc);
    var raw: [1 << 16]u8 = undefined;

    for (root.get("steps").?.array.items) |step_value| {
        const step = step_value.object;
        const op = step.get("op").?.string;
        const w: usize = @intCast(step.get("cols").?.integer);
        const h: usize = @intCast(step.get("rows").?.integer);

        lines.clearRetainingCapacity();
        for (step.get("lines").?.array.items) |line| try lines.append(alloc, line.string);
        const cursor: ?Cursor = if (step.get("cursor")) |c| switch (c) {
            .null => null,
            else => .{
                .row = @intCast(c.object.get("row").?.integer),
                .col = @intCast(c.object.get("col").?.integer),
            },
        } else null;
        rig.ms.show_hw_cursor = step.get("show_hardware_cursor").?.bool;

        // A `resize` step changes the terminal before the frame.
        if (w != rig.w or h != rig.h) try rig.resize(w, h);

        var out = TestBuf.init(raw[0..]);
        var render_error: ?anyerror = null;
        if (std.mem.eql(u8, op, "stop")) {
            try rig.ms.stop(&out);
            // `TuiBase.stop()` shows the cursor after `beforeTerminalStop`.
            try out.writeAll("\x1b[?25h");
        } else {
            if (std.mem.eql(u8, op, "force")) rig.ms.forceRedraw();
            rig.ms.render(&out, lines.items, cursor, w, h) catch |err| {
                render_error = err;
            };
        }

        var want = step.get("out").?.string;
        var actual = out.view();
        if (std.mem.eql(u8, op, "resize") and (std.mem.eql(u8, name, "width_change") or std.mem.eql(u8, name, "height_change"))) {
            // These two Pi captures are short documents. PZ keeps the shell's
            // history on their resize, then writes the identical rows and cursor.
            want = std.mem.cutPrefix(u8, want, sync_begin ++ clear_screen ++ clear_scrollback) orelse return error.GoldenBytes;
            actual = std.mem.cutPrefix(u8, actual, sync_begin ++ "\x1b[H\x1b[J") orelse return error.GoldenBytes;
        }
        if (!std.mem.eql(u8, want, actual)) {
            const want_esc = try escaped(alloc, want);
            defer alloc.free(want_esc);
            const got_esc = try escaped(alloc, actual);
            defer alloc.free(got_esc);
            std.debug.print(
                "IR2 golden {s}: step '{s}' bytes differ\n  want: {s}\n  got:  {s}\n",
                .{ name, op, want_esc, got_esc },
            );
            return error.GoldenBytes;
        }
        try std.testing.expectEqual(
            @as(usize, @intCast(step.get("full_redraws").?.integer)),
            rig.ms.full_redraws,
        );
        if (step.get("error") != null) {
            if (render_error == null) {
                std.debug.print("IR2 golden {s}: step '{s}' should have failed\n", .{ name, op });
                return error.MissingRenderError;
            }
        } else if (render_error) |err| {
            std.debug.print("IR2 golden {s}: step '{s}' failed with {s}\n", .{ name, op, @errorName(err) });
            return error.UnexpectedRenderError;
        }
        if (std.mem.eql(u8, op, "hardware_cursor")) {
            try std.testing.expect(rig.ms.show_hw_cursor);
        }
    }
}

test "IR2 golden first_frame" {
    try runGolden(@embedFile("testdata/inline/first_frame.json"));
}

test "IR2 golden change_last_line" {
    try runGolden(@embedFile("testdata/inline/change_last_line.json"));
}

test "IR2 golden append_lines" {
    try runGolden(@embedFile("testdata/inline/append_lines.json"));
}

test "IR2 golden change_in_viewport" {
    try runGolden(@embedFile("testdata/inline/change_in_viewport.json"));
}

test "IR2 golden change_above_viewport" {
    try runGolden(@embedFile("testdata/inline/change_above_viewport.json"));
}

test "IR2 golden shrink_content" {
    try runGolden(@embedFile("testdata/inline/shrink_content.json"));
}

test "IR2 golden shrink_below_viewport" {
    try runGolden(@embedFile("testdata/inline/shrink_below_viewport.json"));
}

test "IR2 golden width_change" {
    try runGolden(@embedFile("testdata/inline/width_change.json"));
}

test "IR2 golden height_change" {
    try runGolden(@embedFile("testdata/inline/height_change.json"));
}

test "IR2 golden long_lines" {
    try runGolden(@embedFile("testdata/inline/long_lines.json"));
}

test "IR2 golden cursor_placement" {
    try runGolden(@embedFile("testdata/inline/cursor_placement.json"));
}

test "IR2 golden stop_exit" {
    try runGolden(@embedFile("testdata/inline/stop_exit.json"));
}

test "IR2 golden sync_markers" {
    try runGolden(@embedFile("testdata/inline/sync_markers.json"));
}

test "IR2 golden streaming_20_frames" {
    try runGolden(@embedFile("testdata/inline/streaming_20_frames.json"));
}

test "IR2 golden force_redraw" {
    try runGolden(@embedFile("testdata/inline/force_redraw.json"));
}

test "IR2 golden empty_document" {
    try runGolden(@embedFile("testdata/inline/empty_document.json"));
}

test "IR2 golden menu_grow_close" {
    try runGolden(@embedFile("testdata/inline/menu_grow_close.json"));
}

test "IR2 golden insert_above_editor" {
    try runGolden(@embedFile("testdata/inline/insert_above_editor.json"));
}

test "IR2 golden show_hardware_cursor" {
    try runGolden(@embedFile("testdata/inline/show_hardware_cursor.json"));
}

test "IR2 main_screen: clearOnShrink replays when the content shrinks" {
    const alloc = std.testing.allocator;
    var rig = try Rig.init(alloc, 20, 10);
    defer rig.deinit();
    rig.ms.clear_on_shrink = true;

    var bufs: [12][16]u8 = undefined;
    var bufs_slice: [12][]u8 = undefined;
    for (&bufs, 0..) |*b, i| bufs_slice[i] = b;
    var lines: [12][]const u8 = undefined;
    makeLines(&bufs_slice, &lines, 12);
    _ = try rig.frame(&lines, null);

    // clearOnShrink is off by default (shrink_content blanks instead); when it
    // is on, Pi takes branch 4 and clears and replays.
    const bytes = try rig.frame(lines[0..9], null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\x1b[2J\x1b[H\x1b[3J") != null);
    try std.testing.expectEqual(@as(usize, 2), rig.ms.full_redraws);

    const doc = try rig.doc();
    defer alloc.free(doc);
    try std.testing.expectEqualStrings(
        "line 0\nline 1\nline 2\nline 3\nline 4\nline 5\nline 6\nline 7\nline 8",
        doc,
    );
}

test "IR2 main_screen: a stopped screen writes nothing more" {
    const alloc = std.testing.allocator;
    var rig = try Rig.init(alloc, 20, 10);
    defer rig.deinit();

    const lines = [_][]const u8{ "a", "b", "c" };
    _ = try rig.frame(&lines, null);

    var raw: [64]u8 = undefined;
    var stop_out = TestBuf.init(raw[0..]);
    try rig.ms.stop(&stop_out);
    try std.testing.expect(stop_out.view().len > 0);

    // Pi's `doRender` returns immediately once the screen is stopped.
    var after = TestBuf.init(raw[0..]);
    try rig.ms.render(&after, &lines, null, rig.w, rig.h);
    try std.testing.expectEqual(@as(usize, 0), after.view().len);
}

// ── IR-2: properties ──

/// Replays a frame's *relative* cursor movement against the line indices Pi's
/// algorithm reasons about, and counts any write that lands on a row that is
/// already scrollback, plus any absolute cursor address.
const ViewportAudit = struct {
    /// Screen row 0 holds this line index (Pi's `previousViewportTop`).
    vtop: usize,
    height: usize,
    /// The line index the terminal cursor is on.
    line: usize,
    /// Whether the bytes being read belong to the frame body (between the
    /// synchronized-output markers). The cursor placement that follows a frame
    /// targets the editor and is not part of the diff.
    auditing: bool = false,
    above_viewport: usize = 0,
    absolute_moves: usize = 0,

    fn touch(self: *ViewportAudit) void {
        if (self.auditing and self.line < self.vtop) self.above_viewport += 1;
    }

    fn feed(self: *ViewportAudit, bytes: []const u8) void {
        var i: usize = 0;
        while (i < bytes.len) {
            if (bytes[i] == 0x1b) {
                i = self.escape(bytes, i);
                continue;
            }
            switch (bytes[i]) {
                '\r' => {},
                '\n' => {
                    // The line index of the row under the cursor changes on
                    // scroll too: the screen (and the viewport top) moves up one.
                    if (self.height > 0 and self.line >= self.vtop + self.height - 1) {
                        self.vtop += 1;
                    }
                    self.line += 1;
                },
                else => self.touch(),
            }
            i += 1;
        }
    }

    fn escape(self: *ViewportAudit, bytes: []const u8, at: usize) usize {
        var j = at + 1;
        if (j >= bytes.len) return bytes.len;
        switch (bytes[j]) {
            '[' => {
                j += 1;
                const private = j < bytes.len and (bytes[j] == '?' or bytes[j] == '>' or bytes[j] == '=');
                if (private) j += 1;
                var n: usize = 0;
                while (j < bytes.len and bytes[j] >= '0' and bytes[j] <= '9') : (j += 1) {
                    n = n * 10 + (bytes[j] - '0');
                }
                if (j + 1 < bytes.len and bytes[j] == ';') {
                    // A two-parameter sequence: only CUP/HVP has them here.
                    j += 1;
                    while (j < bytes.len and bytes[j] >= '0' and bytes[j] <= '9') : (j += 1) {}
                }
                if (j >= bytes.len) return bytes.len;
                const final = bytes[j];
                if (private) {
                    // The synchronized-output markers bracket the frame body.
                    if (n == 2026) {
                        if (final == 'h') self.auditing = true;
                        if (final == 'l') self.auditing = false;
                    }
                    return j + 1;
                }
                switch (final) {
                    'A' => {
                        self.line -|= if (n > 0) n else 1;
                        self.touch();
                    },
                    'B' => self.line += if (n > 0) n else 1,
                    'H', 'f' => {
                        if (self.auditing) self.absolute_moves += 1;
                    },
                    'K', 'J' => self.touch(),
                    else => {},
                }
                return j + 1;
            },
            ']', 'P', '_', '^' => {
                j += 1;
                while (j < bytes.len) : (j += 1) {
                    if (bytes[j] == 0x07) return j + 1;
                    if (bytes[j] == 0x1b and j + 1 < bytes.len and bytes[j + 1] == '\\') return j + 2;
                }
                return bytes.len;
            },
            else => return j + 1,
        }
    }
};

/// Audit one frame: no byte may land above the viewport the frame started in,
/// no absolute cursor address may appear, and the frame must leave the
/// terminal cursor on the line `MainScreen` claims it is on.
fn auditFrame(rig: *Rig, bytes: []const u8) !void {
    // A full redraw clears screen and scrollback and replays: every row it
    // writes is legitimately new.
    if (std.mem.indexOf(u8, bytes, "\x1b[2J") != null) return;
    // `prev_viewport_top` and `hw_row` are already the *new* state; the audit
    // needs the state the frame started from, which the caller captured.
    var a = ViewportAudit{
        .vtop = rig.audit_vtop,
        .height = rig.h,
        .line = rig.audit_hw,
    };
    if (std.mem.cutPrefix(u8, bytes, sync_begin ++ "\x1b[H\x1b[J")) |body| {
        // Home targets the first visible row. The short-session paint then
        // writes from document row zero and its subsequent moves stay relative.
        a.line = 0;
        a.vtop = 0;
        a.auditing = true;
        a.feed(body);
    } else a.feed(bytes);
    if (a.above_viewport != 0 or a.absolute_moves != 0) {
        const shown = try escaped(std.testing.allocator, bytes);
        defer std.testing.allocator.free(shown);
        std.debug.print(
            "IR2 audit: {d} write(s) above the viewport (vtop {d}, cursor line {d}), {d} absolute move(s)\n  bytes: {s}\n",
            .{ a.above_viewport, rig.audit_vtop, rig.audit_hw, a.absolute_moves, shown },
        );
        return error.WroteAboveViewport;
    }
    try std.testing.expectEqual(rig.ms.hw_row, a.line);
}

test "IR2 main_screen: no write touches rows above the viewport" {
    const alloc = std.testing.allocator;
    var rig = try Rig.init(alloc, 20, 10);
    defer rig.deinit();

    var bufs: [40][16]u8 = undefined;
    var bufs_slice: [40][]u8 = undefined;
    for (&bufs, 0..) |*b, i| bufs_slice[i] = b;
    var lines: [40][]const u8 = undefined;

    // Every shape of differential frame, one after another, each audited:
    // the last row, a row inside the viewport, an append past the height, a
    // deletion, then an append with the cursor in the editor.
    makeLines(&bufs_slice, &lines, 30);
    _ = try rig.auditedFrame(lines[0..30], null);
    // Thirty lines in ten rows: the top twenty are scrollback now.
    try std.testing.expectEqual(@as(usize, 20), rig.ms.prev_viewport_top);

    lines[29] = "line 29!";
    _ = try rig.auditedFrame(lines[0..30], null);

    lines[25] = "line 25!";
    _ = try rig.auditedFrame(lines[0..30], null);

    // Five lines appended: the frame scrolls five rows and rewrites five.
    makeLines(&bufs_slice, &lines, 35);
    lines[25] = "line 25!";
    lines[29] = "line 29!";
    _ = try rig.auditedFrame(lines[0..35], null);

    // Two lines deleted inside the viewport.
    _ = try rig.auditedFrame(lines[0..33], null);

    // One line appended again, with the cursor on the last line.
    lines[33] = "line 33!";
    _ = try rig.auditedFrame(lines[0..34], .{ .row = 33, .col = 3 });

    // A row above the viewport can only be changed by a full replay, which
    // clears screen and scrollback: the audit skips it, but the replay must
    // fire.
    makeLines(&bufs_slice, &lines, 34);
    lines[0] = "line 0!";
    const replay = try rig.auditedFrame(lines[0..34], null);
    try std.testing.expect(std.mem.indexOf(u8, replay, "\x1b[2J\x1b[H\x1b[3J") != null);
    // The first frame and this replay; everything between was differential.
    try std.testing.expectEqual(@as(usize, 2), rig.ms.full_redraws);
}

test "IR2 main_screen property: 500 random edits keep docText equal to the lines" {
    const alloc = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x1B2);
    const rnd = prng.random();

    var rig = try Rig.init(alloc, 30, 8);
    defer rig.deinit();

    // The document, owned: the terminal must show exactly these lines.
    var doc: std.ArrayListUnmanaged([]u8) = .empty;
    defer {
        for (doc.items) |l| alloc.free(l);
        doc.deinit(alloc);
    }
    var views: std.ArrayListUnmanaged([]const u8) = .empty;
    defer views.deinit(alloc);
    var next_id: usize = 0;
    var prev_len: usize = 0;
    var prev_vtop: usize = 0;
    var prev_hw: usize = 0;

    var iter: usize = 0;
    while (iter < 500) : (iter += 1) {
        const op = rnd.uintLessThan(usize, 100);
        if (op < 28 or doc.items.len == 0) {
            try doc.append(alloc, try std.fmt.allocPrint(alloc, "row {d}", .{next_id}));
            next_id += 1;
        } else if (op < 58) {
            const idx = rnd.uintLessThan(usize, doc.items.len);
            alloc.free(doc.items[idx]);
            doc.items[idx] = try std.fmt.allocPrint(alloc, "row {d}!", .{next_id});
            next_id += 1;
        } else if (op < 72) {
            const idx = rnd.uintLessThan(usize, doc.items.len + 1);
            try doc.insert(alloc, idx, try std.fmt.allocPrint(alloc, "row {d}", .{next_id}));
            next_id += 1;
        } else if (op < 86) {
            const idx = rnd.uintLessThan(usize, doc.items.len);
            alloc.free(doc.items[idx]);
            _ = doc.orderedRemove(idx);
        } else if (op < 93) {
            // A new width: every line re-wraps, so a full replay.
            try rig.resize(20 + 4 * rnd.uintLessThan(usize, 11), rig.h);
        } else if (op < 98) {
            try rig.resize(rig.w, 6 + rnd.uintLessThan(usize, 7));
        } else {
            rig.ms.forceRedraw();
        }

        views.clearRetainingCapacity();
        for (doc.items) |l| try views.append(alloc, l);
        // The cursor sits in pz's editor: on the last document line, never in
        // the scrollback. (Only while nothing has scrolled off may it be a row
        // higher: after a scroll it must stay on the bottom row.)
        var cursor: ?Cursor = null;
        if (doc.items.len > 0 and rnd.uintLessThan(usize, 2) == 0) {
            const last = doc.items.len - 1;
            const row = if (last >= 1 and rig.ms.prev_viewport_top == 0 and rnd.uintLessThan(usize, 2) == 0)
                last - 1
            else
                last;
            cursor = .{ .row = row, .col = 0 };
        }

        prev_len = rig.ms.prev.items.len;
        prev_vtop = rig.ms.prev_viewport_top;
        prev_hw = rig.ms.hw_row;
        const bytes = try rig.auditedFrame(views.items, cursor);

        const text = try rig.doc();
        defer alloc.free(text);
        var want: std.ArrayListUnmanaged(u8) = .empty;
        defer want.deinit(alloc);
        for (doc.items, 0..) |l, i| {
            if (i > 0) try want.append(alloc, '\n');
            try want.appendSlice(alloc, l);
        }
        if (!std.mem.eql(u8, want.items, text)) {
            const shown = try escaped(alloc, bytes);
            defer alloc.free(shown);
            std.debug.print(
                "IR2 property iter {d} ({d}x{d}): document differs\n" ++
                    "  prev lines {d}, prev_vtop {d}, hw_row {d}, scrollback {d}, cursor {?}\n" ++
                    "  frame: {s}\n  want: {s}\n  got:  {s}\n",
                .{ iter, rig.w, rig.h, prev_len, prev_vtop, prev_hw, rig.vs.scrollback.items.len, cursor, shown, want.items, text },
            );
            return error.DocumentMismatch;
        }
    }
}

