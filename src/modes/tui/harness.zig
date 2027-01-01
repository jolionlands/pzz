//! TUI harness: main event loop, input dispatch, panel management.
const std = @import("std");
const iog = @import("iog");
const hotkeys = @import("hotkeys.zig");
const core = @import("../../core.zig");
const formatSize = @import("../../core/tools/pi_exec.zig").formatSize;
/// P27: whether this run publishes the owner's `pi-worktree` commands. The
/// runtime sets that answer once per run; the picker reads it here.
pub const editor = @import("editor.zig");
const mouse = @import("mouse.zig");
const transcript = @import("transcript.zig");
const panels = @import("panels.zig");
const frame = @import("frame.zig");
const render = @import("render.zig");
const main_screen = @import("main_screen.zig");
const startup_anim = @import("startup_anim.zig");
const vscreen_mod = @import("vscreen.zig");
const theme = @import("theme.zig");
pub const color_detect = @import("color_detect.zig");
const overlay_mod = @import("overlay.zig");
const cmdpicker_mod = @import("cmdpicker.zig");
/// P18: the owner's `pi-spark` package, native.
const spark = @import("../../app/spark.zig");
const spark_editor = @import("spark_editor.zig");
const path_complete_mod = @import("path_complete.zig");
const image_mod = @import("image.zig");
const spinner = @import("spinner.zig");
pub const AgentActivity = @import("agent_activity.zig").Activity;
const Voice = @import("voice.zig").Meter;

pub const Ui = struct {
    alloc: std.mem.Allocator,
    ed: editor.Editor,
    tr: transcript.Transcript,
    panels: panels.Panels,
    frm: frame.Frame,
    renderer: render.Renderer,
    /// The colour depth the renderer writes in. A run sets it from the terminal
    /// (`color_detect.detect`, the way pi's `supports-color` decides); a frame
    /// test leaves it at truecolor, so a snapshot does not depend on the host
    /// the suite runs on. A resize keeps it.
    color_depth: color_detect.ColorDepth = .truecolor,
    /// Pi's regular-mode renderer (IR-1): paints the document as lines into
    /// the normal screen buffer. Null unless `enableMainScreen` was called, so
    /// fullscreen and native pz keep the cell renderer byte for byte.
    main: ?main_screen.MainScreen = null,
    /// The startup crest's controller while the TUI runs (the runtime sets
    /// it). Every regular-layout frame runs `guardCrest` first, so no draw,
    /// whatever pushed the transcript, leaves the intro on a row the
    /// scrollback holds.
    crest: ?*startup_anim.Controller = null,
    /// The document's lines for the frame being drawn: the chat from the
    /// transcript's line cache, then the bottom block. Reused across frames, so
    /// a steady-state `drawMain` allocates nothing for it (IR-6).
    chat_lines: transcript.LineList,
    border_fg: frame.Color = .{ .rgb = 0x81a2be },
    ov: ?overlay_mod.Overlay = null,
    /// P-5: an overlay was open at the previous paint. An overlay that is open
    /// now but was not then is the frame it opens on.
    ov_seen: bool = false,
    /// P-5: the last paint drew an overlay's top border in the accent role.
    /// The run repaints once so the border returns to its own colour.
    ov_flash: bool = false,
    picker: ?cmdpicker_mod.Picker = null,
    /// UX-39: pi's `autocompleteMaxVisible` — the most rows the editor's
    /// dropdown shows (`pi-tui/dist/components/editor.js:228`,
    /// `autocompleteMaxVisible = 5`). Pi's default is `5`
    /// (`core/settings-defaults.js:48`), which is also pz's own.
    autocomplete_max_visible: u8 = cmdpicker_mod.max_vis,
    arg_src: ?[]const []const u8 = null, // runtime-provided arg completion source
    path_items: ?[][]u8 = null, // owned file path completion items
    path_prefix: ?[]u8 = null, // cached prefix for path_items
    img_cap: image_mod.Protocol = .none,
    spin: u8 = 0,
    /// Pi's pending-messages area: "Steering: x", "Follow-up: y", then the
    /// dequeue hint, newline separated. Empty when nothing is queued.
    queue_text: []u8 = &.{},
    agents: AgentActivity = .{},
    voice: ?Voice = null,
    /// Pi-profile mode: the TUI renders what Pi 1.4.0 renders where the two
    /// differ (status line, tool blocks, no scrollbar). Native pz keeps its own.
    pi: bool = false,
    /// A fixed number of transcript rows per fullscreen Pi wheel event.
    wheel_scroll_lines: ?usize = null,
    /// The Pi-profile commands the selected profile's plugins add to pi's own
    /// slash menu (CMD-PICKER). Empty until the run says which plugins loaded.
    pi_plugins: cmdpicker_mod.PiPlugins = .{},
    /// P18: the owner's `pi-spark` package is loaded in this run.
    spark: bool = false,
    /// The package's editor: the working indicator and the model on the top
    /// border (`src/features/editor/index.ts`).
    spark_editor: bool = false,
    /// The package's footer: one line with the session facts on the left and
    /// the statuses, the cost and the context usage on the right
    /// (`src/features/footer/index.ts`).
    spark_footer: bool = false,
    /// The package's `write` presentation (`src/features/write/index.ts`).
    spark_write: bool = false,

    /// Pi's retry countdown lives in the editor's top border
    /// (`RetryStatusIndicator`), not in the chat.
    pi_retry: ?transcript.RetryStatus = null,
    pi_retry_buf: [96]u8 = undefined,
    pi_retry_len: usize = 0,
    pi_retry_secs: u64 = 0,
    request_clock: core.loop.RequestClock = .{},
    manual_compaction: enum { off, running, canceling, saving } = .off,
    peer_timeout: bool = false,
    peer_aborted: bool = false,
    provider_timeout_ms: ?u64 = null,
    tool_since_ms: i64 = 0,
    wait_buf: [160]u8 = undefined,

    /// Replace the queued-message display (Pi updatePendingMessagesDisplay).
    pub fn setQueue(self: *Ui, steering: []const []u8, follow_up: []const []u8) !void {
        return self.setQueueFor(steering, follow_up, hotkeys.host());
    }

    fn setQueueFor(self: *Ui, steering: []const []u8, follow_up: []const []u8, host: hotkeys.Host) !void {
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        errdefer buf.deinit(self.alloc);
        const count = steering.len + follow_up.len;
        if (count > 0) {
            // Reserve the final row for the restore shortcut even when crowded.
            const visible = if (count >= max_queue_rows) max_queue_rows - 2 else count;
            const first = @min(steering.len, visible);
            for (steering[0..first]) |m| try buf.print(self.alloc, "Steering: {s}\n", .{firstLine(m)});
            for (follow_up[0 .. visible - first]) |m| try buf.print(self.alloc, "Follow-up: {s}\n", .{firstLine(m)});
            if (visible < count) try buf.print(self.alloc, "+{d} more queued\n", .{count - visible});
            const keys = @import("../../core/keybindings.zig").tableFor(host);
            const chord = keys.canonical(.message_dequeue) orelse return error.MissingQueueShortcut;
            var label: [48]u8 = undefined;
            try buf.print(self.alloc, "\u{21B3} {s} to edit all queued messages", .{try hotkeys.displayChord(chord, &label)});
        }
        const next = try buf.toOwnedSlice(self.alloc);
        if (self.queue_text.len != 0) self.alloc.free(self.queue_text);
        self.queue_text = next;
    }

    fn firstLine(m: []const u8) []const u8 {
        return if (std.mem.indexOfScalar(u8, m, '\n')) |i| m[0..i] else m;
    }

    const max_queue_rows = 6;

    fn queueHeight(self: *const Ui) usize {
        if (self.queue_text.len == 0) return 0;
        const h = self.frm.h;
        if (h < 10) return 0;
        return @min(1 + std.mem.count(u8, self.queue_text, "\n"), max_queue_rows);
    }

    const BorderStatus = struct {
        label: []const u8,
        fg: frame.Color,
    };

    pub fn init(
        alloc: std.mem.Allocator,
        w: usize,
        h: usize,
        model: []const u8,
        provider: []const u8,
    ) !Ui {
        return initFull(alloc, w, h, model, provider, "", "", null);
    }

    pub fn initFull(
        alloc: std.mem.Allocator,
        w: usize,
        h: usize,
        model: []const u8,
        provider: []const u8,
        cwd: []const u8,
        branch: []const u8,
        theme_name: ?[]const u8,
    ) !Ui {
        try theme.init(theme_name);
        var next_panels = try panels.Panels.initFull(alloc, model, provider, cwd, branch);
        errdefer next_panels.deinit();
        var next_frame = try frame.Frame.init(alloc, w, h);
        errdefer next_frame.deinit(alloc);
        return .{
            .alloc = alloc,
            .ed = editor.Editor.initComposer(alloc),
            .tr = transcript.Transcript.init(alloc),
            .panels = next_panels,
            .frm = next_frame,
            .renderer = try render.Renderer.initCap(alloc, w, h, .truecolor),
            .chat_lines = transcript.LineList.init(alloc),
        };
    }

    /// Draw in the depth the terminal reported, as pi's `supports-color` decides
    /// it (`color_detect.detect`). A run calls this once, with the answer for
    /// its own terminal; frame tests never do, and keep truecolor.
    pub fn setColorDepth(self: *Ui, cap: color_detect.ColorDepth) void {
        self.color_depth = cap;
        self.renderer.cap = cap;
    }

    pub fn resize(self: *Ui, w: usize, h: usize) !void {
        if (w == self.frm.w and h == self.frm.h) return;
        var new_frm = try frame.Frame.init(self.alloc, w, h);
        errdefer new_frm.deinit(self.alloc);
        const new_rnd = try render.Renderer.initCap(self.alloc, w, h, self.color_depth);
        self.renderer.deinit();
        self.frm.deinit(self.alloc);
        self.frm = new_frm;
        self.renderer = new_rnd;
    }

    pub fn deinit(self: *Ui) void {
        if (self.ov) |*ov| ov.deinit(self.alloc);
        self.clearPathItems();
        if (self.main) |*m| m.deinit();
        self.chat_lines.deinit();
        self.renderer.deinit();
        self.frm.deinit(self.alloc);
        self.panels.deinit();
        if (self.queue_text.len != 0) self.alloc.free(self.queue_text);
        self.tr.deinit();
        self.ed.deinit();
        self.* = undefined;
    }

    /// Switch this UI to Pi's regular-mode renderer (plan section 4.3): every
    /// `draw` then paints the document as lines through `MainScreen` instead
    /// of diffing cells with absolute cursor addressing.
    ///
    /// Call it only for a Pi-profile run in `--tui-mode regular`; native pz
    /// and `--tui-mode fullscreen` must keep the cell renderer.
    pub fn enableMainScreen(self: *Ui) void {
        if (self.main == null) self.main = main_screen.MainScreen.init(self.alloc);
        // D2/IR-5: pi hides the hardware cursor and draws the cell under the
        // editor's cursor in reverse video. `MainScreen.show_hw_cursor` is pi's
        // `showHardwareCursor`, which starts out false; the runtime sets it from
        // `PI_HARDWARE_CURSOR=1` or the profile's `showHardwareCursor` setting.
        self.main.?.show_hw_cursor = false;
        // D3: a regular-mode frame cannot place an image, so image blocks
        // degrade to their one-line placeholder (plan IR-7).
        self.tr.regular = true;
    }

    /// Pi's `ui.stop()` for this UI (`tui:643-655`): the frame writer stops
    /// and leaves the frame in scrollback with the cursor below it. A no-op
    /// unless regular mode is on: fullscreen and native pz keep the cell
    /// renderer, whose screen is repainted on the next `draw`.
    pub fn stopOutput(self: *Ui, out: anytype) !void {
        const m = if (self.main) |*ms| ms else return;
        try render.Renderer.cleanupMain(out, m);
        // The peer process writes to the terminal next: its bytes must not
        // overtake the stop sequence in the buffer.
        try flushOut(out);
    }

    /// Pi's `ui.start()` plus `requestRender(true)` (`tui:588-606,670-673`):
    /// the terminal sequences come back on and the next frame replays from a
    /// reset state, because whoever owned the terminal moved the cursor
    /// wherever it liked (hard rule 3).
    pub fn restartOutput(self: *Ui, out: anytype) !void {
        const m = if (self.main) |*ms| ms else return;
        try render.Renderer.setupMain(out);
        m.start();
        try flushOut(out);
    }

    /// Hard rule 3: a write outside `MainScreen` — another process, a line pz
    /// prints itself — moves the terminal cursor, so the document's relative
    /// moves would start from the wrong row. The next frame replays instead.
    pub fn afterOutsideWrite(self: *Ui) void {
        if (self.main) |*m| m.forceRedraw();
    }

    /// The number of editor rows of this UI. Pi caps the editor at 30% of the
    /// terminal height with a floor of five rows (`edit:405-406`:
    /// `maxVisibleLines = max(5, floor(terminal.rows * 0.3))`); native pz and
    /// fullscreen keep pz's own eight. The cap is a ceiling, not a target: a
    /// one-line message still takes one row.
    fn maxEditorRows(self: *const Ui) usize {
        if (self.main != null) return @max(5, self.frm.h * 3 / 10);
        return 8;
    }

    /// Turn on the Pi-profile rendering rule set (UX-18/20/21/14).
    pub fn setPiMode(self: *Ui, on: bool) void {
        self.pi = on;
        self.tr.pi = on;
        // UX-08: pi's editor keeps a big paste out of the buffer and shows a
        // `[paste #N ...]` marker instead.
        self.ed.pi_markers = on;
    }

    /// `RetryStatusIndicator`: Pi shows the countdown in the editor's top
    /// border; native pz keeps its transcript status line.
    pub fn startRetry(self: *Ui, now_ms: i64, attempt: u32, max: u32, delay_ms: u64) !void {
        // UXJ-4: the failure this retry answers gets its header row first, in
        // both modes; the indicator below is unchanged.
        try self.tr.retryHeader(attempt, max);
        if (self.pi) {
            self.pi_retry = .{ .start_ms = now_ms, .attempt = attempt, .max = max, .delay_ms = delay_ms };
            self.pi_retry_secs = self.pi_retry.?.secondsLeft(now_ms);
            self.pi_retry_len = self.pi_retry.?.text(&self.pi_retry_buf, now_ms, self.tr.retry_stop_key).len;
            return;
        }
        try self.tr.startRetry(now_ms, attempt, max, delay_ms);
    }

    /// UXJ-4: the retries are exhausted: the last header says so.
    pub fn retryGaveUp(self: *Ui, attempt: u32) void {
        self.tr.retryGaveUp(attempt);
    }

    pub fn endRetry(self: *Ui) void {
        if (self.pi) {
            self.pi_retry = null;
            return;
        }
        self.tr.endRetry();
    }

    pub fn setRetryStopKey(self: *Ui, key: []const u8, now_ms: i64) !void {
        if (std.mem.eql(u8, key, self.tr.retry_stop_key)) return;
        self.tr.retry_stop_key = key;
        if (self.pi_retry) |r| {
            self.pi_retry_len = r.text(&self.pi_retry_buf, now_ms, key).len;
        } else if (self.tr.retry != null) _ = try self.tr.tickRetry(now_ms);
    }

    pub fn tickRetry(self: *Ui, now_ms: i64) !bool {
        const r = self.pi_retry orelse {
            if (self.pi) return false;
            return self.tr.tickRetry(now_ms);
        };
        const secs = r.secondsLeft(now_ms);
        if (secs == self.pi_retry_secs) return false;
        self.pi_retry_secs = secs;
        self.pi_retry_len = r.text(&self.pi_retry_buf, now_ms, self.tr.retry_stop_key).len;
        return true;
    }

    pub fn clearPathItems(self: *Ui) void {
        if (self.path_items) |items| {
            path_complete_mod.freeList(self.alloc, items);
            self.path_items = null;
        }
        if (self.path_prefix) |p| {
            self.alloc.free(p);
            self.path_prefix = null;
        }
    }

    fn onProviderInner(self: *Ui, seq: ?u64, ev: core.providers.Event) !void {
        // Map provider-local seq to transcript-global seq space.
        // The provider's seq starts at 1 per turn, but the transcript's
        // internal counter may be much higher. Use the transcript's own
        // seq counter to ensure new blocks append at the end.
        _ = seq;
        // UXJ-1: the border's progress belongs to the turn that is streaming.
        // It starts at the turn's first delta, counts the answer's bytes (the
        // token count a stream without usage is derived from) and takes the
        // provider's own output-token count from a usage event. A stop ends
        // it, whatever the reason.
        switch (ev) {
            .text => |t| {
                if (!self.panels.prog_active) self.panels.beginTurnProgress(iog.unixMilli());
                self.panels.noteStreamBytes(t.len);
            },
            .thinking => |t| {
                if (!self.panels.prog_active) self.panels.beginTurnProgress(iog.unixMilli());
                self.panels.noteStreamBytes(t.len);
            },
            .tool_call, .usage, .stop, .tool_result, .err => {},
        }
        if (ev == .usage) self.panels.noteTurnUsage(ev.usage);
        if (ev == .err and (std.mem.startsWith(u8, ev.err, "Request timed out.") or
            std.mem.startsWith(u8, ev.err, "HTTP idle timeout."))) self.peer_timeout = true;
        if (ev == .stop and ev.stop.reason == .canceled) self.peer_aborted = true;
        if (ev == .stop or ev == .err) self.panels.endTurnProgress();
        try self.tr.append(ev);
        try self.panels.append(ev);
        if (ev == .tool_call) self.tool_since_ms = core.loop.RequestClock.now();
        if (self.panels.run_state != .tool) self.tool_since_ms = 0;
        if (ev == .stop and ev.stop.reason == .max_out) {
            try self.tr.infoText("[max tokens reached]");
        }
    }

    pub fn onProvider(self: *Ui, ev: core.providers.Event) !void {
        try self.onProviderInner(null, ev);
    }

    pub fn onProviderSeq(self: *Ui, seq: u64, ev: core.providers.Event) !void {
        try self.onProviderInner(seq, ev);
        // The final provider event can be visible before the writer is done.
        self.panels.finishing_turn = self.panels.run_state == .done;
    }

    pub fn joinedTurn(self: *Ui) void {
        self.panels.finishing_turn = false;
    }

    pub fn onKey(self: *Ui, key: editor.Key) !editor.Action {
        return self.onKeyWithEcho(key, true);
    }

    /// A private local action submits the draft without recording its
    /// arguments in recall history or adding a transient transcript block.
    pub fn onKeyWithEcho(self: *Ui, key: editor.Key, echo: bool) !editor.Action {
        // Search takes the arrows even when the saved draft wraps or is empty.
        if (self.ed.searchingHistory()) return self.ed.apply(key);
        // Intercept up/down for wrapped-line navigation
        switch (key) {
            .left => if (self.ed.text().len == 0) return .command_center,
            .up => if (self.wrapUp()) return .none,
            .down => if (self.wrapDown()) return .none,
            // Pi's regular mode has no transcript viewport: PageUp/PageDown
            // are the editor's page keys there (`tui.editor.pageUp`,
            // editor.js:782-789,1643-1654), never a transcript scroll (IR-3).
            .page_up => if (self.main != null) {
                self.pageScroll(-1);
                return .none;
            },
            .page_down => if (self.main != null) {
                self.pageScroll(1);
                return .none;
            },
            else => {}, // other keys delegated to editor.apply below
        }
        const act = try self.ed.apply(key);
        if (self.ed.searchingHistory()) self.picker = null;
        if (act == .submit) {
            const raw = self.ed.text();
            if (!echo) {
                self.ed.clear();
            } else if (self.ed.loginDraft()) {
                // The local dispatcher already owns the expanded command.
                // Pi drops exactly one user block after handling it.
                self.ed.clear();
                try self.tr.userText("/login [redacted]");
            } else {
                if (raw.len != 0) {
                    const expanded = if (self.pi and self.ed.hasPastes()) try self.ed.expandPastes(self.alloc, raw) else null;
                    defer if (expanded) |owned| self.alloc.free(owned);
                    const shown = expanded orelse raw;
                    try self.ed.pushHistory(shown);
                    try self.tr.userText(shown);
                }
                self.ed.clear();
            }
            self.tr.scrollToBottom();
        }
        return act;
    }

    pub fn onMouse(self: *Ui, ev: mouse.Event) void {
        // Pi's regular mode never enables mouse reporting, so a wheel report
        // is not a scroll and must not move the transcript (plan IR-3). The
        // terminal keeps the wheel for its own scrollback and selection.
        if (self.main != null) return;
        const step = if (self.pi) self.wheel_scroll_lines orelse 3 else 3;
        switch (ev) {
            .scroll_up => self.tr.scrollUp(step),
            .scroll_down => self.tr.scrollDown(step),
            else => {}, // .press, .release not handled in TUI
        }
    }

    /// False when the regular layout's last frame had scrolled the
    /// document's first row off the screen: that row is in the terminal's
    /// scrollback, and a change to it makes `MainScreen` clear the screen and
    /// the scrollback and replay the document. Always true in the fullscreen
    /// layout, which draws every row as cells.
    pub fn topVisible(self: *const Ui) bool {
        const m = self.main orelse return true;
        return m.prev_viewport_top == 0;
    }

    /// B5: the crest's welcome panel names the model and its thinking
    /// level; it follows them (Ctrl+P, Shift+Tab, `/model`) while the rows
    /// the change touches are on screen (B5b: its model row may still be on
    /// screen when its art has scrolled off). A row the regular layout left
    /// in the terminal's scrollback is never changed. True when the crest
    /// changed.
    pub fn followCrest(self: *Ui) !bool {
        const anim = self.crest orelse return false;
        if (!anim.shown) return false;
        const first_row: usize = if (self.main) |m| m.prev_viewport_top else 0;
        // The rows above the screen are the crest's own only when it is the
        // document's first block.
        if (first_row > 0 and self.tr.crestIndex() != 0) return false;
        return anim.follow(self.alloc, &self.tr, self.panels.model.items, self.panels.thinking_label, self.frm.w, self.frm.h, first_row);
    }

    /// Keeps the crest's intro off rows the regular layout has left in the
    /// terminal's scrollback, where a change makes `MainScreen` clear the
    /// screen and the scrollback and replay the document. A crest whose first
    /// row has left the screen stops where it is; one the next frame would
    /// push off snaps to its settled frame now, while its rows are still on
    /// screen. True when the crest changed. `drawMain` runs it before every
    /// frame; the tick runs it before it changes the crest. The fullscreen
    /// layout never stops it.
    pub fn guardCrest(self: *Ui) !bool {
        const anim = self.crest orelse return false;
        if (!anim.active) return false;
        if (!self.topVisible()) return anim.finishNow(self.alloc, &self.tr, self.frm.w, self.frm.h, false);
        if (!try self.documentFits()) return anim.finishNow(self.alloc, &self.tr, self.frm.w, self.frm.h, true);
        return false;
    }

    /// True when the whole transcript fits above the bottom block, so the
    /// regular layout's next frame keeps the document's first row on screen.
    /// Always true in the fullscreen layout.
    pub fn documentFits(self: *Ui) !bool {
        if (self.main == null) return true;
        const w = self.frm.w;
        if (w == 0) return true;
        try self.tr.renderLines(&self.chat_lines, .{
            .width = w,
            .viewport_top = self.main.?.prev_viewport_top,
            .now_ms = iog.unixMilli(),
            .cap = self.renderer.cap,
        });
        return self.chat_lines.count() <= self.transcriptHeight();
    }

    fn editorLayout(self: *const Ui, width: usize) WrapInfo {
        // Search always paints a query and a one-line preview. Leave even a
        // very large multiline draft alone until it returns to the screen.
        if (self.ed.searchingHistory()) return .{ .rows = 2, .cur_row = 0, .cur_col = 0 };
        return wrapInfo(self.ed.text(), self.ed.cursor(), width);
    }

    /// The height of the transcript viewport. The draw pass uses the same
    /// numbers, so a scroll to a prompt lands where the render expects it.
    pub fn transcriptHeight(self: *const Ui) usize {
        const room = self.chatRoom();
        return room - self.stripHeight(room);
    }

    fn stripHeight(self: *const Ui, room: usize) usize {
        if (self.voice != null) return @min(room, 2);
        return if (self.ov == null) self.agents.height(self.frm.w, room) else 0;
    }

    fn chatRoom(self: *const Ui) usize {
        const w = self.frm.w;
        const h = self.frm.h;
        const footer_h = footerRows(h, self.pathOnBorder(w));
        const border_h: usize = if (h >= 5) 2 else 0;
        const max_ed: usize = self.maxEditorRows(); // max editor rows
        const ed_room = if (w > 1) w - 1 else 1; // editor display width (pad=1)
        const wi = self.editorLayout(ed_room);
        const want_ed = @max(wi.rows, 1);
        const plan_h = self.panels.planHeight(h) + self.queueHeight();
        const avail_ed = if (h > footer_h + border_h + plan_h + 1) h - footer_h - border_h - plan_h - 1 else 1;
        const editor_h: usize = @min(@min(want_ed, max_ed), avail_ed);
        const reserved = footer_h + border_h + editor_h + plan_h + self.pickerRows(h - @min(h, footer_h + border_h + editor_h + plan_h));
        return if (h > reserved) h - reserved else 0;
    }

    /// P-5: true when the last frame it painted drew an overlay's top border
    /// in the accent role. The run repaints once (on the next tick of the
    /// frame clock it already has) so the border returns to its own colour.
    pub fn overlayFlashAwaitingClear(self: *const Ui) bool {
        return self.ov_flash;
    }

    /// P-2: whether the footer's path line rides the editor's bottom rule on
    /// this frame, so the footer is the stats line alone.    ///
    /// The rule needs a rule to ride (the two editor borders), the path has to
    /// fit it, and the editor has to be on screen: a selector that takes the
    /// editor's slot takes the rule with it, and the footer keeps its path row.
    fn pathOnBorder(self: *const Ui, w: usize) bool {
        const h = self.frm.h;
        if (h < 5 or w == 0) return false;
        const covered = if (self.ov) |*ov|
            ov.isPanel() or self.main != null or (self.pi and ov.piSlot())
        else
            false;
        if (covered) return false;
        return self.panels.borderTitleFits(w);
    }

    /// The rows of the footer: pi's two, or the stats line alone when the path
    /// line is on the editor's bottom rule (P-2).
    fn footerRows(h: usize, titled: bool) usize {
        if (titled) return 1;
        return if (h >= 6) 2 else if (h >= 4) 1 else 0;
    }

    /// Rows the picker takes between the editor and the footer, capped to
    /// `room` so the editor and footer always stay on screen.
    fn pickerRows(self: *const Ui, room: usize) usize {
        const pk = self.picker orelse return 0;
        return @min(pk.visRows(), room);
    }

    /// Scroll the transcript to the previous or next prompt (KEY2-05).
    pub fn scrollToPrompt(self: *Ui, dir: transcript.Transcript.PromptDir) bool {
        return self.tr.scrollToPrompt(dir, self.frm.w, self.transcriptHeight());
    }

    /// Scroll the transcript to the next block that holds the needle
    /// (KEY2-04).
    pub fn scrollToMatch(self: *Ui, needle: []const u8) bool {
        return self.tr.scrollToMatch(needle, self.frm.w, self.transcriptHeight());
    }

    /// What a `paint` pass produced, for the output path to use.
    pub const PaintInfo = struct {
        /// First frame row of the bottom block (queue, plan, editor slot,
        /// picker, panel, footer). The rows above it are the chat.
        tx_rows: usize,
        /// Editor cursor in frame coordinates, or null when it is hidden.
        cursor: ?main_screen.Cursor,
        /// The paint returned through the selector-panel branch, which has its
        /// own output tail (no inline images, hidden cursor).
        selector_panel: bool,
    };

    /// Lay out and paint one frame into `self.frm` without writing a byte.
    ///
    /// With `skip_transcript` the chat is not painted: `drawMain` paints it as
    /// its own tall frame, because a regular-mode document is the whole
    /// conversation at any length. Every other layout decision — footer,
    /// border and editor heights, the plan/queue/picker/panel rows — uses the
    /// real terminal height exactly as before, so the bottom block never
    /// depends on the length of the chat.
    fn paint(self: *Ui, skip_transcript: bool) !PaintInfo {
        self.frm.clear();
        // A full-screen selector or a regular-mode frame can cover the transcript.
        // Only a scrollbar drawn again below needs its expiry timer.
        self.tr.scrollbar_hide_at = null;
        // UX-47/UX-22: a running `!command` shows Pi's Loader, and the Loader's braille frame is
        // the one the composer is animating (`bash-execution.js:56` passes `Ui` into `Loader`).
        self.tr.spin = self.spin;

        // P-5: the frame an overlay opens on marks the change by drawing the
        // overlay's top border in the accent role. The next paint is the one
        // that puts the border back.
        const ov_flash = self.ov != null and !self.ov_seen;
        self.ov_seen = self.ov != null;
        self.ov_flash = ov_flash;

        const w = self.frm.w;
        const h = self.frm.h;

        // Layout matching pi: transcript | border | editor(1..N) | border | footer(2)
        // P-2: the path line rides the editor's bottom rule when it fits, and
        // the footer is the stats line alone then.
        if (self.ov) |*ov| if (ov.image) |*preview| {
            try preview.render(&self.frm);
            return .{ .tx_rows = 0, .cursor = null, .selector_panel = true };
        };
        if (self.ov) |*ov| if (ov.center) |center| {
            try center.render(&self.frm, 0, 0, w, h);
            return .{ .tx_rows = 0, .cursor = null, .selector_panel = true };
        };
        const titled = self.pathOnBorder(w);
        const footer_h: usize = footerRows(h, titled);
        self.panels.path_on_border = titled;

        // pi's selectors replace the editor container (`showSelector`,
        // im:3979-4000: `editorContainer.clear()` then `addChild(selector)`),
        // and the footer stays under them. In the document renderer every
        // overlay — pi's list panels and the centred boxes alike — owns the
        // editor's slot, so the selector is part of the document and the chat
        // above it never changes (IR-4). Nothing is drawn over the chat.
        if (self.ov) |*ov| {
            const document = self.main != null;
            // UX-44: a Pi-profile fullscreen run draws the pickers pi draws in
            // the editor's slot there too — full width, pi's rules, the chat
            // clipped above them — instead of a box floating over the
            // transcript (`showSelector`, `im:3979-4000`).
            const pi_slot = self.pi and !document and ov.piSlot();
            if (ov.isPanel() or document or pi_slot) {
                const room = h -| footer_h;
                const want_rows = if (ov.isPanel())
                    ov.panelHeight(w, h, footer_h)
                else if (document)
                    ov.boxRows(w, room)
                else
                    ov.piSlotRows(w, room);
                const sel_h = @min(want_rows, room);
                const tx_rows = h -| (footer_h + sel_h);
                if (!skip_transcript and tx_rows > 0 and w > 0) {
                    try self.tr.render(&self.frm, .{ .x = 0, .y = 0, .w = w, .h = tx_rows });
                }
                if (ov.isPanel()) {
                    try ov.renderPanel(&self.frm, tx_rows, sel_h, w);
                } else if (document) {
                    try ov.renderBox(&self.frm, tx_rows, w, room);
                } else {
                    try ov.renderPiSlot(&self.frm, tx_rows, w, room);
                }
                // P-5: the top border of the overlay that just opened.
                if (ov_flash) flashOverlayTop(&self.frm, tx_rows);
                if (footer_h > 0) {
                    try self.panels.renderFooter(&self.frm, .{ .x = 0, .y = h - footer_h, .w = w, .h = footer_h });
                }
                return .{ .tx_rows = tx_rows, .cursor = if (pi_slot) blk: {
                    // UX-45: pi's search prompt owns the terminal cursor.
                    const c = ov.piSlotCursor(tx_rows, w, room) orelse break :blk null;
                    break :blk main_screen.Cursor{ .row = c.row, .col = c.col };
                } else null, .selector_panel = ov.isPanel() };
            }
        }
        const border_h: usize = if (h >= 5) 2 else 0;
        const max_ed: usize = self.maxEditorRows(); // max editor rows
        const ed_room = if (w > 1) w - 1 else 1; // editor display width (pad=1)
        var wi = self.editorLayout(ed_room);
        const want_ed = @max(wi.rows, 1);
        const q_h = self.queueHeight();
        const plan_only_h = self.panels.planHeight(h);
        const plan_h = plan_only_h + q_h;
        const avail_ed = if (h > footer_h + border_h + plan_h + 1) h - footer_h - border_h - plan_h - 1 else 1;
        const editor_h: usize = @min(@min(want_ed, max_ed), avail_ed);
        const room = self.chatRoom();
        // A short terminal or a multiline draft can leave no chat rows.
        // Recording must still have a visible stop/cancel affordance.
        if (self.voice) |mic| if (room < 2) {
            try mic.draw(&self.frm, 0);
            return .{ .tx_rows = 0, .cursor = null, .selector_panel = true };
        };
        const strip_h = self.stripHeight(room);
        const tx_h = room - strip_h;
        const editor_top = room + plan_h;

        if (!skip_transcript and tx_h > 0 and w > 0) {
            try self.tr.render(&self.frm, .{
                .x = 0,
                .y = 0,
                .w = w,
                .h = tx_h,
            });
            // UXJ-9: an answer taller than the area gets one dim counter on
            // the area's last row, so the reader knows how much is there.
            try self.drawLineCounter(tx_h, w);
        }

        if (border_h >= 1 and editor_h > 0) {
            try self.drawBorderWithStatus(editor_top);
        }
        if (self.voice) |mic| {
            try mic.draw(&self.frm, tx_h);
        } else try self.agents.draw(&self.frm, tx_h, strip_h);

        if (q_h > 0 and w > 0) {
            var lines = std.mem.splitScalar(u8, self.queue_text, '\n');
            var row: usize = 0;
            while (row < q_h) : (row += 1) {
                const line = lines.next() orelse break;
                const clipped = frame.clipCols(line, w -| 1) catch line;
                _ = try self.frm.write(1, room + row, clipped, theme.get().style(.dim, .{}));
            }
        }
        if (plan_only_h > 0 and w > 0) try self.panels.renderPlan(&self.frm, .{ .x = 0, .y = room + q_h, .w = w, .h = plan_only_h });

        if (editor_h > 0) {
            // Editor scroll: ensure cursor row is visible
            const ed_scroll = if (wi.cur_row >= editor_h) wi.cur_row - editor_h + 1 else 0;
            const top = editor_top + @min(border_h, 1);
            if (self.ed.history_search) |*search| {
                wi.cur_col = try search.draw(&self.frm, top, editor_h, self.ed.hist.items);
            } else {
                try self.drawEditor(top, editor_h, ed_room, ed_scroll);
            }
            // D2/IR-5: pi draws the cell under the editor's cursor in reverse
            // video (`renderFakeCursor`, `edit:437-460`) and drops the fake
            // cursor when the hardware cursor is shown instead
            // (`resolveFakeCursors`, `tui:1087-1094`). Only the regular-mode
            // renderer has a fake cursor: native pz and fullscreen keep their
            // visible hardware cursor, byte for byte.
            const fake_cursor: ?EditorCursorCell = if (self.main != null and self.ov == null and self.voice == null and
                w > 1 and !self.main.?.show_hw_cursor)
                .{
                    .row = editor_top + @min(border_h, 1) + (wi.cur_row - ed_scroll),
                    // pi clamps a cursor at the end of a full line into the
                    // padding ("cursorInPadding", `edit:459-463`), which is the
                    // last column of pz's editor row.
                    .col = @min(1 + wi.cur_col, w - 1),
                }
            else
                null;
            self.drawEditorCursor(fake_cursor);
        }

        if (border_h >= 2) {
            const bottom_y = editor_top + @min(border_h, 1) + editor_h;
            // P-2: the lower of the two rules carries the path, so the screen
            // gains the footer row the path line used to take.
            if (titled) {
                try self.panels.renderBorderTitle(&self.frm, bottom_y, w, self.border_fg);
            } else {
                try self.drawBorder(bottom_y);
            }
        }

        if (footer_h > 0) {
            try self.panels.renderFooter(&self.frm, .{
                .x = 0,
                .y = h - footer_h,
                .w = w,
                .h = footer_h,
            });
        }

        // Command preview: render below editor, overlaying lower border/footer (like pi)
        if (self.picker) |*pk| {
            const below = editor_top + @min(border_h, 1) + editor_h + (if (border_h >= 2) @as(usize, 1) else 0);
            const rows = self.pickerRows(h - @min(h, footer_h + border_h + editor_h + plan_h));
            if (rows > 0 and below + rows <= h) {
                try pk.renderDown(&self.frm, below, w, below + rows);
            }
        }

        if (self.ov) |*ov| {
            try ov.render(&self.frm);
            // P-5: a centred box's top border is the row it opens on.
            if (ov_flash) {
                if (ov.topRow(w, h)) |row| flashOverlayTop(&self.frm, row);
            }
        }

        // The hardware cursor goes on the editor's cursor cell unless a
        // selector owns the editor slot.
        const cursor: ?main_screen.Cursor = if (editor_h > 0 and self.ov == null and self.voice == null and w > 1) blk: {
            const pad: usize = 1;
            const ed_y_base = editor_top + @min(border_h, 1);
            const ed_scroll = if (wi.cur_row >= editor_h) wi.cur_row - editor_h + 1 else 0;
            const vis_row = wi.cur_row - ed_scroll;
            break :blk .{ .row = ed_y_base + vis_row, .col = @min(pad + wi.cur_col, w - 1) };
        } else null;

        return .{ .tx_rows = tx_h, .cursor = cursor, .selector_panel = false };
    }

    /// Flush a writer that has a buffer behind it. A `TestBuf` has no `flush`
    /// decl, and a frame test does not need one.
    fn flushOut(out: anytype) !void {
        if (comptime @hasDecl(@typeInfo(@TypeOf(out)).pointer.child, "flush")) try out.flush();
    }

    /// Lines written to stderr while this TUI owns the terminal (`iog`'s
    /// capture, on while stdin is raw). They become info lines of the
    /// transcript instead of landing in the frame. A control byte is shown as
    /// U+FFFD, so no captured escape sequence reaches the terminal.
    fn drawCaptured(self: *Ui) !void {
        const text = (try iog.takeStderrLines(self.alloc)) orelse return;
        defer self.alloc.free(text);
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trimEnd(u8, raw, "\r");
            if (line.len == 0) continue;
            const safe = try @import("files_widget.zig").sanitizeTerminalLabel(self.alloc, line);
            defer self.alloc.free(safe);
            try self.tr.infoText(safe);
        }
    }

    pub fn draw(self: *Ui, out: anytype) !void {
        try self.drawCaptured();
        _ = try self.followCrest();
        // Pi-profile regular mode: the document goes through the line-diff
        // writer, so finished output lands in the terminal's scrollback.
        if (self.main != null) return self.drawMain(out);

        const info = try self.paint(false);
        try self.renderer.beginFrame(&self.frm, out);
        errdefer self.renderer.reset();
        self.drawFullscreenTail(info, out) catch |err| {
            try render.Renderer.endFrame(out);
            return err;
        };
        try render.Renderer.endFrame(out);
        try flushOut(out);
    }

    fn drawFullscreenTail(self: *Ui, info: PaintInfo, out: anytype) !void {
        if (info.selector_panel) {
            try out.writeAll("\x1b[?25l"); // hide cursor
            return;
        }

        // Render inline images after frame (they overlay frame cells)
        if (self.img_cap != .none) {
            var i: u8 = 0;
            while (i < self.tr.img_ref_n) : (i += 1) {
                const ref = self.tr.img_refs[i];
                try image_mod.writeImageAt(out, self.alloc, ref.path, 1, ref.y, ref.w, self.img_cap);
            }
        }

        // Position hardware cursor on editor
        if (info.cursor) |c| {
            var cup: [16]u8 = undefined;
            const seq = std.fmt.bufPrint(&cup, "\x1b[{};{}H", .{ c.row + 1, c.col + 1 }) catch
                return error.Overflow;
            try out.writeAll(seq);
            try out.writeAll("\x1b[?25h"); // show cursor
        } else {
            try out.writeAll("\x1b[?25l"); // hide cursor
        }
    }

    /// Pi's regular-mode frame (plan section 4): paint the bottom block into
    /// the real-height frame, take the chat from the transcript's line cache
    /// and hand the two line lists to `MainScreen` as one document.
    ///
    /// No absolute cursor addressing and no clear is emitted here; only
    /// `MainScreen` writes frame bytes in this mode.
    fn drawMain(self: *Ui, out: anytype) !void {
        _ = try self.guardCrest();
        const info = try self.paint(true);
        const main = &self.main.?;
        if (self.ov) |ov| if (ov.center != null or ov.image != null) {
            // The inspector covers the viewport. Leave the document's cached
            // rows and scrollback in place until the conversation is visible.
            if (!main.viewport_covered) {
                self.renderer.reset();
                main.viewport_covered = true;
            }
            errdefer self.renderer.reset();
            if (self.renderer.cold) {
                // ED2 can push the viewport into scrollback on Windows.
                // Home + ED0 blanks exactly the rows the clean cell cache owns.
                try out.writeAll("\x1b[?2026h\x1b[?25l\x1b[0m\x1b[H\x1b[J");
                self.renderer.cold = false;
            }
            try self.renderer.render(&self.frm, out);
            return flushOut(out);
        };
        const w = self.frm.w;
        const h = self.frm.h;

        var bottom: std.ArrayListUnmanaged([]u8) = .empty;
        defer {
            for (bottom.items) |l| self.alloc.free(l);
            bottom.deinit(self.alloc);
        }

        // The chat is the whole conversation, one line per document row. The
        // transcript keeps the lines of every block until something it paints
        // changes, so a frame costs the blocks that changed and nothing else
        // (IR-6).
        const lines = &self.chat_lines;
        lines.clearRetainingCapacity();
        if (w > 0) {
            try self.tr.renderLines(lines, .{
                .width = w,
                .viewport_top = if (self.main) |m| m.prev_viewport_top else 0,
                .now_ms = iog.unixMilli(),
                .cap = self.renderer.cap,
            });
        }
        // UXJ-9: in a document the counter is a line of its own, right under
        // the answer it counts: the visible chat area is the part of the
        // document above the bottom block.
        var counter_buf: [32]u8 = undefined;
        const counter = self.lineCounterText(&counter_buf, @min(info.tx_rows, h), w);
        if (counter.len != 0) try lines.appendLine(counter, transcript.LineList.uncached_id);
        const chat_rows = lines.count();

        // The bottom block: queue, plan, editor slot, picker, panel, footer.
        // It is built fresh every frame, so its lines carry no cache token and
        // `MainScreen` compares their bytes.
        var y = @min(info.tx_rows, h);
        try bottom.ensureTotalCapacity(self.alloc, h - y);
        while (y < h) : (y += 1) {
            const line = try render.rowToLine(self.alloc, &self.frm, y, self.renderer.cap);
            bottom.appendAssumeCapacity(line);
            try lines.appendLine(line, transcript.LineList.uncached_id);
        }

        const cursor: ?main_screen.Cursor = if (info.cursor) |c| .{
            .row = chat_rows + (c.row -| info.tx_rows),
            .col = c.col,
        } else null;

        try self.main.?.renderIds(out, lines.lines.items, lines.ids.items, cursor, w, h);
    }

    pub fn editorText(self: *const Ui) []const u8 {
        return self.ed.text();
    }

    /// The dispatcher's owned copy, including expanded Pi paste markers.
    /// Login arguments are private to the local handler.
    pub fn submitText(self: *const Ui, alloc: std.mem.Allocator, raw: []const u8) ![]u8 {
        if (!self.pi) return alloc.dupe(u8, raw);
        return self.ed.expandPastes(alloc, raw);
    }

    pub fn setModel(self: *Ui, model: []const u8) !void {
        try self.panels.setModel(model);
    }

    pub fn setProvider(self: *Ui, provider: []const u8) !void {
        try self.panels.setProvider(provider);
    }

    /// Try moving cursor up in wrapped text. Returns true if handled.
    pub fn wrapUp(self: *Ui) bool {
        const width = if (self.frm.w > 1) self.frm.w - 1 else 1;
        const wi = wrapInfo(self.ed.text(), self.ed.cursor(), width);
        if (wi.rows <= 1 or wi.cur_row == 0) return false;
        self.ed.cur = wrapRowCol(self.ed.text(), wi.cur_row - 1, wi.cur_col, width);
        return true;
    }

    /// Pi's editor `pageScroll` (editor.js:1643-1654): move the cursor by
    /// `max(5, floor(rows * 0.3))` visual lines, keeping the visual column,
    /// clamped to the buffer. `direction` is -1 for PageUp and 1 for PageDown.
    ///
    /// Only regular mode pages the editor: fullscreen's PageUp scrolls the
    /// transcript instead (plan IR-3).
    pub fn pageScroll(self: *Ui, direction: i8) void {
        const width = if (self.frm.w > 1) self.frm.w - 1 else 1;
        const page: isize = @intCast(@max(5, self.frm.h * 3 / 10));
        const wi = wrapInfo(self.ed.text(), self.ed.cursor(), width);
        if (wi.rows == 0) return;
        const cur: isize = @intCast(wi.cur_row);
        const last: isize = @intCast(wi.rows - 1);
        const target = std.math.clamp(cur + @as(isize, direction) * page, 0, last);
        if (target == cur) return;
        self.ed.cur = wrapRowCol(self.ed.text(), @intCast(target), wi.cur_col, width);
    }

    /// Try moving cursor down in wrapped text. Returns true if handled.
    pub fn wrapDown(self: *Ui) bool {
        const width = if (self.frm.w > 1) self.frm.w - 1 else 1;
        const wi = wrapInfo(self.ed.text(), self.ed.cursor(), width);
        if (wi.rows <= 1 or wi.cur_row >= wi.rows - 1) return false;
        self.ed.cur = wrapRowCol(self.ed.text(), wi.cur_row + 1, wi.cur_col, width);
        return true;
    }

    pub fn updatePreview(self: *Ui) !void {
        self.picker = null;
        if (self.ed.searchingHistory()) return;

        const text = self.ed.text();
        if (text.len > 0 and text[0] == '/') {
            self.clearPathItems();
            const prefix = text[1..];
            if (std.mem.indexOfScalar(u8, prefix, ' ')) |sp| {
                if (self.arg_src) |src| {
                    const arg = std.mem.trim(u8, prefix[sp + 1 ..], " \t");
                    // UXJ-15: `/model` filters the catalog by how the text names
                    // a model (exact id, its start, a segment, a word boundary,
                    // a subsequence); the other arguments keep the prefix and
                    // fuzzy order.
                    self.picker = if (std.mem.eql(u8, prefix[0..sp], "model"))
                        cmdpicker_mod.Picker.updateProviderModelArgs(src, arg, self.panels.provider.items)
                    else
                        cmdpicker_mod.Picker.updateArgs(src, arg);
                }
            } else {
                // Pi-profile mode lists pi's own commands in pi's order, plus the commands
                // the profile's loaded plugins add (P24/P26 by package; P27's worktree
                // commands when the run's runtime found the package).
                self.picker = if (self.pi)
                    cmdpicker_mod.Picker.updatePiWith(prefix, self.pi_plugins)
                else
                    cmdpicker_mod.Picker.update(prefix);
            }
        } else if (text.len > 0) {
            // Indented login commands and Pi markers bypass the slash menu.
            // Keep their arguments out of path lookups and the prefix cache.
            const cur = self.ed.cursor();
            const ws = lastWordStart(text, cur);
            const word = text[ws..cur];
            if (word.len > 0 and word[0] == '@' and !self.ed.loginDraft()) {
                const pattern = word[1..];
                try self.updatePathCompletion(pattern);
            } else {
                self.clearPathItems();
            }
        } else {
            self.clearPathItems();
        }
        // UX-39: pi's `autocompleteMaxVisible` is the editor's own dropdown
        // limit (`pi-tui/dist/components/editor.js:228,268-269`: clamped to
        // 3..20), so it is applied to whichever list the editor built.
        if (self.picker) |*pk| pk.max_visible = self.autocomplete_max_visible;
    }

    /// Update path completion with caching: if pattern extends cached prefix,
    /// filter in-place instead of re-scanning the filesystem.
    fn updatePathCompletion(self: *Ui, pattern: []const u8) !void {
        // Check if we can filter cached results
        if (self.path_items != null and self.path_prefix != null) {
            const cached = self.path_prefix.?;
            if (pattern.len >= cached.len and std.mem.startsWith(u8, pattern, cached)) {
                // Pattern extends cached prefix — filter existing items
                var items = self.path_items.?;
                const old_len = items.len;
                var keep: usize = 0;
                for (items) |item| {
                    // Item paths have dir prefix; match against the file portion
                    if (std.mem.indexOf(u8, item, pattern) != null or
                        matchItemPrefix(item, pattern))
                    {
                        items[keep] = item;
                        keep += 1;
                    } else {
                        self.alloc.free(item);
                    }
                }
                if (keep == 0) {
                    self.alloc.free(items[0..old_len]);
                    self.path_items = null;
                    self.clearPathPrefix();
                    return;
                }
                const narrowed = try self.alloc.alloc([]u8, keep);
                @memcpy(narrowed[0..keep], items[0..keep]);
                self.alloc.free(items[0..old_len]);
                self.path_items = narrowed;
                try self.updatePathPrefix(pattern);
                self.picker = cmdpicker_mod.Picker.updateArgs(
                    path_complete_mod.asConst(self.path_items.?),
                    pattern,
                );
                return;
            }
        }

        // Cache miss — full directory scan
        self.clearPathItems();
        if (try path_complete_mod.list(self.alloc, pattern)) |items| {
            self.path_items = items;
            try self.updatePathPrefix(pattern);
            self.picker = cmdpicker_mod.Picker.updateArgs(
                path_complete_mod.asConst(items),
                pattern,
            );
        }
    }

    fn updatePathPrefix(self: *Ui, pattern: []const u8) !void {
        if (self.path_prefix) |p| self.alloc.free(p);
        self.path_prefix = try self.alloc.dupe(u8, pattern);
    }

    fn clearPathPrefix(self: *Ui) void {
        if (self.path_prefix) |p| {
            self.alloc.free(p);
            self.path_prefix = null;
        }
    }

    fn matchItemPrefix(item: []const u8, pattern: []const u8) bool {
        // pathcomp items are "dir/name" or "name"; check if basename starts with partial
        const base = if (std.mem.lastIndexOfScalar(u8, item, '/')) |sep|
            item[sep + 1 ..]
        else
            item;
        // Strip trailing '/' for directory entries
        const name = if (base.len > 0 and base[base.len - 1] == '/')
            base[0 .. base.len - 1]
        else
            base;
        // Pattern may include directory prefix
        const pat_base = if (std.mem.lastIndexOfScalar(u8, pattern, '/')) |sep|
            pattern[sep + 1 ..]
        else
            pattern;
        return std.mem.startsWith(u8, name, pat_base);
    }

    const CpStep = struct {
        cp: u21,
        n: usize,
        w: usize,
    };

    fn nextCpLossy(text: []const u8, idx: *usize) ?CpStep {
        if (idx.* >= text.len) return null;
        const wcw = @import("wcwidth.zig").wcwidth;
        const n = std.unicode.utf8ByteSequenceLength(text[idx.*]) catch return null;
        if (idx.* + n > text.len) return null;
        const cp = std.unicode.utf8Decode(text[idx.* .. idx.* + n]) catch return null;
        return .{ .cp = cp, .n = n, .w = wcw(cp) };
    }

    fn nextCpStrict(text: []const u8, idx: *usize) error{InvalidUtf8}!?CpStep {
        if (idx.* >= text.len) return null;
        const wcw = @import("wcwidth.zig").wcwidth;
        const n = std.unicode.utf8ByteSequenceLength(text[idx.*]) catch return error.InvalidUtf8;
        if (idx.* + n > text.len) return error.InvalidUtf8;
        const cp = std.unicode.utf8Decode(text[idx.* .. idx.* + n]) catch return error.InvalidUtf8;
        return .{ .cp = cp, .n = n, .w = wcw(cp) };
    }

    pub fn clearTranscript(self: *Ui) void {
        for (self.tr.blocks.items) |*b| b.deinit(self.alloc);
        self.tr.blocks.items.len = 0;
        self.tr.scroll_off = 0;
    }

    pub fn lastResponseText(self: *const Ui) ?[]const u8 {
        // Find last text block (skip tool/meta blocks)
        var i = self.tr.blocks.items.len;
        while (i > 0) {
            i -= 1;
            const blk = &self.tr.blocks.items[i];
            if (blk.kind == .text) return blk.text();
        }
        return null;
    }

    fn drawBorder(self: *Ui, y: usize) !void {
        try self.drawBorderPlain(y, null);
    }

    pub fn needsStatusTick(self: *const Ui) bool {
        return self.panels.bg_running > 0 or self.panels.finishing_turn or
            self.panels.run_state == .streaming or self.panels.run_state == .tool;
    }

    fn drawBorderWithStatus(self: *Ui, y: usize) !void {
        const t = theme.get();
        const now_ms = iog.unixMilli();
        const compact_on = self.panels.compactionActive(now_ms);
        const active = self.panels.run_state == .streaming or self.panels.run_state == .tool or self.panels.finishing_turn or compact_on;
        if (active) self.spin +%= 1;

        if (self.pi or self.manual_compaction != .off) return self.drawPiBorderStatus(y, compact_on);

        var lbl_buf: [128]u8 = undefined;
        const status: ?BorderStatus = if (self.panels.finishing_turn)
            .{ .label = " Finishing ", .fg = t.accent }
        else switch (self.panels.run_state) {
            .streaming, .tool => blk: {
                const sc = spinner.cp(self.spin);
                const label = if (self.panels.run_state == .tool)
                    std.fmt.bufPrint(&lbl_buf, " $ {s} {u} ", .{ self.panels.toolLabel(), sc }) catch " $ … "
                else
                    std.fmt.bufPrint(&lbl_buf, " streaming {u} ", .{sc}) catch " streaming ";
                break :blk .{ .label = label, .fg = t.accent };
            },
            .canceled => .{ .label = " canceled ", .fg = t.warn },
            .failed => .{ .label = " error ", .fg = t.err },
            else => blk: {
                if (!compact_on) break :blk null;
                const sc = spinner.cp(self.spin);
                const show_spin = (self.spin & 1) == 0;
                const label = if (show_spin)
                    std.fmt.bufPrint(&lbl_buf, " compaction {u} ", .{sc}) catch " compaction "
                else
                    " compaction ";
                break :blk .{ .label = label, .fg = t.accent };
            },
        };
        try self.drawBorderPlain(y, status);
        // UXJ-1: the turn's progress follows the status text, in dim. It is
        // read on this frame — the same one the spinner advances on — so no
        // timer of its own repaints it.
        if (status) |st| {
            var prog_buf: [64]u8 = undefined;
            const prog = self.borderProgress(&prog_buf, now_ms);
            const prog_w = visibleCells(prog);
            const x = 1 + visibleCells(st.label);
            if (prog.len != 0 and x + prog_w + 1 < self.frm.w) {
                _ = try self.frm.write(x, y, prog, theme.get().style(.dim, .{}));
                // One space of border before the dashes resume.
                try self.frm.set(x + prog_w, y, ' ', .{ .fg = self.border_fg });
            }
        }
    }

    /// Pi's editor top border: `── ⠋ Working ─────…` (custom-editor.js renderTopBorder).
    /// The spinner and the message replace the dashes from column 0; the
    /// spinner takes the accent colour and the message the muted colour.
    fn drawPiBorderStatus(self: *Ui, y: usize, compact_on: bool) !void {
        const t = theme.get();
        const bst = frame.Style{ .fg = self.border_fg };
        var x: usize = 0;
        while (x < self.frm.w) : (x += 1) try self.frm.set(x, y, 0x2500, bst); // ─

        var reserved: usize = 0;
        if (self.piStatusLine(compact_on)) |line| {
            const msg = line.message;
            if (msg.len != 0) {
                const spinner_fg = line.spinner_fg;
                const msg_fg: frame.Color = t.muted;

                const spinner_w: usize = 1;
                const msg_w = visibleCells(msg);
                const status_w = spinner_w + 1 + msg_w;

                if (self.frm.w >= status_w + 5) {
                    try self.frm.set(2, y, ' ', bst);
                    try self.frm.set(3, y, spinner.cp(self.spin), .{ .fg = spinner_fg });
                    try self.frm.set(4, y, ' ', .{ .fg = msg_fg });
                    _ = try self.frm.write(5, y, msg, .{ .fg = msg_fg });
                    const after = 5 + msg_w;
                    reserved = after + 1;
                    // UXJ-1: the turn's progress after Pi's message, in dim,
                    // painted on the frame the spinner advances on.
                    var prog_buf: [64]u8 = undefined;
                    const prog = self.borderProgress(&prog_buf, iog.unixMilli());
                    const prog_w = visibleCells(prog);
                    if (prog.len != 0 and after + 2 + prog_w + 4 < self.frm.w) {
                        _ = try self.frm.write(after + 1, y, prog, theme.get().style(.dim, .{}));
                        try self.frm.set(after + 1 + prog_w, y, ' ', bst);
                        reserved = after + 2 + prog_w;
                    } else if (after < self.frm.w) {
                        try self.frm.set(after, y, ' ', bst);
                    }
                } else {
                    // Narrow terminal: Pi drops the message and keeps the spinner.
                    const prefix_w: usize = @min(3, if (self.frm.w > spinner_w) self.frm.w - spinner_w else 0);
                    try self.frm.set(prefix_w, y, spinner.cp(self.spin), .{ .fg = spinner_fg });
                    reserved = prefix_w + 2;
                }
            }
        }
        // P18: the owner's `pi-spark` package draws the active preset and the
        // model on the right of the editor's top border
        // (`src/features/editor/index.ts:83-92`).
        if (self.spark_editor and self.request_clock.read() == 0 and self.tool_since_ms == 0) try self.drawSparkBorderRight(y, reserved);
    }

    /// The right side of the editor's top border: the active preset and the
    /// model, right-aligned (`getRight`, `src/features/editor/index.ts:83-92`).
    fn drawSparkBorderRight(self: *Ui, y: usize, reserved: usize) !void {
        if (self.frm.w < 8) return;
        var buf: [256]u8 = undefined;
        const provider = self.panels.providerName();
        const model = self.panels.modelName();
        const text = spark_editor.rightText(&buf, spark.published().active, provider, model, self.panels.thinking_label);
        const width = visibleCells(text);
        if (width + 2 > self.frm.w) return;
        const x = self.frm.w - width - 1;
        if (x < reserved) return;
        _ = try self.frm.write(x, y, text, theme.get().style(.dim, .{}));
    }

    fn requestStatus(self: *Ui, stamp: i64, now: i64) []const u8 {
        const tool = stamp == 0;
        const unsent = if (stamp > 0) self.request_clock.unsent.load(.acquire) else 0;
        const label: []const u8 = if (self.manual_compaction == .running) "Compacting" else if (tool) "Tool" else if (stamp < 0) "Streaming" else if (unsent != 0) "Sending" else "Waiting";
        const since = if (tool) self.tool_since_ms else @as(i64, @intCast(@abs(stamp)));
        const elapsed: u64 = @intCast(@max(0, now - since));
        var buf: [48]u8 = undefined;
        const separator = " | ";
        const left: []const u8 = if (self.request_clock.limit(stamp, self.provider_timeout_ms)) |limit|
            std.fmt.bufPrint(&buf, separator ++ "{s}{d}s left", .{ if (limit.idle) "idle " else "", limit.secondsLeft(now) }) catch unreachable
        else
            "";
        const key = if (self.manual_compaction == .running) "Esc" else self.tr.retry_stop_key;
        const seconds = elapsed / 1000;
        if (unsent != 0 and key.len != 0) {
            var size: [32]u8 = undefined;
            const full = std.fmt.bufPrint(&self.wait_buf, "{s} {d}s" ++ separator ++ "{s} to go{s} | {s} to stop", .{ label, seconds, formatSize(&size, unsent), left, key }) catch "";
            if (full.len != 0 and visibleCells(full) + 7 <= self.frm.w) return full;
        }
        if (key.len != 0) {
            const full = std.fmt.bufPrint(&self.wait_buf, "{s} {d}s{s} | {s} to stop", .{ label, seconds, left, key }) catch "";
            if (full.len != 0 and visibleCells(full) + 7 <= self.frm.w) return full;
        }
        const short = std.fmt.bufPrint(&self.wait_buf, "{s} {d}s{s}", .{ label, seconds, left }) catch unreachable;
        if (short.len + 7 <= self.frm.w) return short;
        if (left.len != 0) {
            // Preserve the actionable countdown before dropping the phase.
            const countdown = left[separator.len..];
            if (label.len + 1 + countdown.len + 7 <= self.frm.w)
                return std.fmt.bufPrint(&self.wait_buf, "{s} {s}", .{ label, countdown }) catch unreachable;
            if (countdown.len + 7 <= self.frm.w)
                return std.fmt.bufPrint(&self.wait_buf, "{s}", .{countdown}) catch unreachable;
        }
        return std.fmt.bufPrint(&self.wait_buf, "{s} {d}s", .{ label, seconds }) catch unreachable;
    }

    const PiStatusLine = struct {
        message: []const u8,
        spinner_fg: frame.Color,
    };

    /// The status Pi puts in the editor's top border, if any. The retry
    /// countdown wins over the Working loader, as in Pi.
    fn piStatusLine(self: *Ui, compact_on: bool) ?PiStatusLine {
        const t = theme.get();
        switch (self.manual_compaction) {
            .off => {},
            .canceling => return .{ .message = "Canceling compaction", .spinner_fg = t.warn },
            .saving => return .{ .message = "Saving compaction", .spinner_fg = t.accent },
            .running => {
                const stamp = self.request_clock.read();
                const message = if (stamp != 0) self.requestStatus(stamp, core.loop.RequestClock.now()) else "Compacting | Esc to stop";
                return .{ .message = message, .spinner_fg = t.accent };
            },
        }
        if (self.pi_retry != null) {
            return .{ .message = self.pi_retry_buf[0..self.pi_retry_len], .spinner_fg = t.warn };
        }
        if (self.panels.finishing_turn) {
            // A watchdog or continuation hook can start another request in
            // the same worker after the first provider has stopped.
            const stamp = self.request_clock.read();
            return .{
                .message = if (stamp == 0) "Finishing" else self.requestStatus(stamp, core.loop.RequestClock.now()),
                .spinner_fg = t.accent,
            };
        }
        switch (self.panels.run_state) {
            .streaming, .tool => {
                const stamp = self.request_clock.read();
                const msg = if (stamp != 0 or (self.panels.run_state == .tool and self.tool_since_ms != 0))
                    self.requestStatus(stamp, core.loop.RequestClock.now())
                else
                    "Working";
                return .{ .message = msg, .spinner_fg = t.accent };
            },
            else => {},
        }
        if (compact_on) {
            return .{ .message = "Auto-compacting... (escape to cancel)", .spinner_fg = t.accent };
        }
        return null;
    }

    fn visibleCells(text: []const u8) usize {
        const wcwidth = @import("wcwidth.zig").wcwidth;
        var n: usize = 0;
        var view = std.unicode.Utf8View.init(text) catch return text.len;
        var iter = view.iterator();
        while (iter.nextCodepoint()) |cp| n += wcwidth(cp);
        return n;
    }

    /// UXJ-1: `<tokens> tok · <rate> tok/s` for the turn being streamed, in
    /// the theme's dim role — empty unless a turn is streaming and has shown
    /// its first token, and never next to Pi's retry countdown, which owns the
    /// border while it runs. Only the spinner's own frames reach this.
    fn borderProgress(self: *const Ui, buf: []u8, now_ms: i64) []const u8 {
        if (self.panels.run_state != .streaming or self.pi_retry != null) return "";
        return self.panels.progressText(buf, now_ms);
    }

    /// UXJ-9: the line counter of a streaming answer — `… 200 lines` — or
    /// empty when the answer fits the area, when nothing is streaming, or when
    /// the last block is not the answer.
    fn lineCounterText(self: *const Ui, buf: []u8, area_h: usize, w: usize) []const u8 {
        if (self.panels.run_state != .streaming) return "";
        const pad: usize = if (w > 2) 1 else 0;
        const rows = self.tr.streamingAnswerRows(w - pad, pad) orelse return "";
        if (rows <= area_h) return "";
        return std.fmt.bufPrint(buf, "\u{2026} {d} lines", .{rows}) catch "";
    }

    /// UXJ-9: paint the counter on the transcript area's last row, in place of
    /// the answer's own row. The answer continues past the area, so the row it
    /// replaces is one the reader is already scrolling through; the counter
    /// itself is one cell run and its row is the only thing this repaints, on
    /// the frames the stream redraws anyway.
    fn drawLineCounter(self: *Ui, area_h: usize, w: usize) !void {
        if (area_h == 0 or w == 0) return;
        var buf: [32]u8 = undefined;
        const text = self.lineCounterText(&buf, area_h, w);
        const y = area_h - 1;
        if (text.len == 0) return;
        var x: usize = 0;
        while (x < w) : (x += 1) try self.frm.set(x, y, ' ', .{});
        const pad: usize = if (w > 2) 1 else 0;
        _ = try self.frm.write(pad, y, text, theme.get().style(.dim, .{}));
    }

    fn drawBorderPlain(self: *Ui, y: usize, status: ?BorderStatus) !void {        const bst = frame.Style{ .fg = self.border_fg };
        var x: usize = 0;
        while (x < self.frm.w) : (x += 1) {
            try self.frm.set(x, y, 0x2500, bst); // ─
        }
        if (status) |st| {
            const lst = frame.Style{ .fg = st.fg };
            _ = try self.frm.write(1, y, st.label, lst);
        }
    }

    fn drawEditor(self: *Ui, y_base: usize, rows: usize, width: usize, scroll: usize) !void {
        const pad: usize = 1;
        if (self.frm.w <= pad or rows == 0) return;
        const text = self.ed.text();

        // Walk text, tracking wrapped rows
        var row: usize = 0;
        var col: usize = 0;
        var i: usize = 0;
        var vis_row: usize = 0;
        // The column of the last base character that reached the frame: a
        // combining mark that follows it belongs to that cell (UX-52).
        var base_col: ?usize = null;
        var base_row: usize = 0;
        while (i < text.len and vis_row < rows) {
            const step = nextCpLossy(text, &i) orelse break;
            if (step.cp == '\n') {
                row += 1;
                col = 0;
                i += step.n;
                base_col = null;
                if (row >= scroll) vis_row = row - scroll;
                continue;
            }
            if (step.w == 0) {
                // A zero-width code point is part of the cluster before it:
                // pi's editor lays the text out by display width, so `e` plus
                // U+0301 is one column and the terminal composes the accent
                // over the `e` (UX-52).
                if (base_col) |bx| self.frm.addMark(bx, base_row, step.cp);
                i += step.n;
                continue;
            }
            if (col + step.w > width) {
                row += 1;
                col = 0;
                base_col = null;
            }
            if (row >= scroll and row < scroll + rows) {
                vis_row = row - scroll;
                const x = pad + col;
                const y = y_base + vis_row;
                try self.frm.set(x, y, step.cp, .{});
                if (step.w == 2 and x + 1 < self.frm.w) {
                    try self.frm.set(x + 1, y, frame.Frame.wide_pad, .{});
                }
                base_col = x;
                base_row = y;
            } else {
                base_col = null;
            }
            col += step.w;
            i += step.n;
        }
    }

    fn drawEditorCursor(self: *Ui, fake_cursor: ?EditorCursorCell) void {
        // D2/IR-5: pi draws the cell under the editor's cursor in reverse video,
        // so a terminal with the hardware cursor hidden still shows where the
        // cursor is. The cell is whatever is under it: the grapheme there, or
        // the blank of a cursor at the end of the line, which is the inverted
        // space pi adds ("Cursor is at the end - add highlighted space",
        // `edit:455-460`). A cell that carries another attribute is left alone:
        // pi's editor text has none.
        if (fake_cursor) |c| {
            if (c.row < self.frm.h and c.col < self.frm.w) {
                var x = c.col;
                // A wide character owns the cell its pad marker sits on.
                if (self.frm.cells[c.row * self.frm.w + x].cp == frame.Frame.wide_pad and x > 0) x -= 1;
                self.frm.cells[c.row * self.frm.w + x].style.inverse = true;
            }
        }
    }
};

/// The cell the editor's cursor is drawn on, in frame coordinates.
const EditorCursorCell = struct {
    row: usize,
    col: usize,
};

const lastWordStart = editor.wordStartIn;

/// Wrapped-line info for cursor positioning and rendering.
const WrapInfo = struct {
    rows: usize, // total display rows
    cur_row: usize, // cursor's row (0-based)
    cur_col: usize, // cursor's column within its row
};

/// Compute wrap info for text at given display width.
fn wrapInfo(text: []const u8, byte_pos: usize, width: usize) WrapInfo {
    if (width == 0) return .{ .rows = 1, .cur_row = 0, .cur_col = 0 };
    var row: usize = 0;
    var col: usize = 0;
    var cur_row: usize = 0;
    var cur_col: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const step = Ui.nextCpLossy(text, &i) orelse break;
        if (step.cp != '\n' and col + step.w > width) {
            row += 1;
            col = 0;
        }
        if (i == byte_pos) {
            cur_row = row;
            cur_col = col;
        }
        if (step.cp == '\n') {
            row += 1;
            col = 0;
        } else {
            col += step.w;
        }
        i += step.n;
    }
    if (byte_pos >= text.len) {
        cur_row = row;
        cur_col = col;
    }
    return .{ .rows = row + 1, .cur_row = cur_row, .cur_col = cur_col };
}

/// Find byte offset at start of a given wrapped row.
fn wrapRowStart(text: []const u8, target_row: usize, width: usize) usize {
    if (width == 0 or target_row == 0) return 0;
    var row: usize = 0;
    var col: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        if (row == target_row) return i;
        const step = Ui.nextCpLossy(text, &i) orelse break;
        if (step.cp == '\n') {
            row += 1;
            col = 0;
            i += step.n;
            continue;
        }
        if (col + step.w > width) {
            row += 1;
            col = 0;
            if (row == target_row) return i;
        }
        col += step.w;
        i += step.n;
    }
    return i;
}

/// Find byte offset for a given (row, col) in wrapped text.
fn wrapRowCol(text: []const u8, target_row: usize, target_col: usize, width: usize) usize {
    if (width == 0) return 0;
    var row: usize = 0;
    var col: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        if (row == target_row and col >= target_col) return i;
        if (row > target_row) return i;
        const step = Ui.nextCpLossy(text, &i) orelse break;
        if (step.cp == '\n') {
            if (row == target_row) return i; // at end of target row
            row += 1;
            col = 0;
            i += step.n;
            continue;
        }
        if (col + step.w > width) {
            row += 1;
            col = 0;
            if (row == target_row and col >= target_col) return i;
            if (row > target_row) return i;
        }
        col += step.w;
        i += step.n;
    }
    return i;
}

fn cursorCol(text: []const u8, byte_pos: usize) usize {
    var i: usize = 0;
    var col: usize = 0;
    while (i < byte_pos and i < text.len) {
        const step = Ui.nextCpLossy(text, &i) orelse break;
        col += step.w;
        i += step.n;
    }
    return col;
}

fn viewportSlice(text: []const u8, skip_cols: usize, cols: usize) error{InvalidUtf8}![]const u8 {
    if (cols == 0 or text.len == 0) return text[0..0];
    var i: usize = 0;
    var col: usize = 0;

    // Skip `skip_cols` columns
    while (i < text.len and col < skip_cols) {
        const step = (try Ui.nextCpStrict(text, &i)) orelse return error.InvalidUtf8;
        col += step.w;
        i += step.n;
    }
    const start = i;

    // Take `cols` columns
    var used: usize = 0;
    while (i < text.len) {
        const step = (try Ui.nextCpStrict(text, &i)) orelse break;
        if (used + step.w > cols) break;
        i += step.n;
        used += step.w;
    }
    return text[start..i];
}

const TestBuf = @import("test_buf.zig").TestBuf;

fn findAsciiSeqX(frm: *const frame.Frame, y: usize, needle: []const u8) ?usize {
    if (needle.len == 0) return 0;
    var x: usize = 0;
    while (x + needle.len <= frm.w) : (x += 1) {
        var ok = true;
        for (needle, 0..) |ch, j| {
            const c = frm.cell(x + j, y) catch return null;
            if (c.cp != @as(u21, ch)) {
                ok = false;
                break;
            }
        }
        if (ok) return x;
    }
    return null;
}

fn findAsciiSeqInFrame(frm: *const frame.Frame, needle: []const u8) ?struct { x: usize, y: usize } {
    var y: usize = 0;
    while (y < frm.h) : (y += 1) {
        if (findAsciiSeqX(frm, y, needle)) |x| return .{ .x = x, .y = y };
    }
    return null;
}

const expectSnapText = @import("../../test/helpers.zig").expectSnapText;

fn piRowAscii(frm: *const frame.Frame, y: usize, out: []u8) ![]const u8 {
    std.debug.assert(out.len >= frm.w);
    var x: usize = 0;
    while (x < frm.w) : (x += 1) {
        const c = try frm.cell(x, y);
        out[x] = if (c.cp <= 0x7f) @intCast(c.cp) else '?';
    }
    return out[0..frm.w];
}
test "picker draws between the editor and the footer" {
    const alloc = std.testing.allocator;
    var ui = try Ui.init(alloc, 60, 20, "m", "p");
    defer ui.deinit();
    try ui.ed.buf.appendSlice(ui.ed.alloc, "/");
    ui.ed.cur = 1;
    try ui.updatePreview();
    var raw: [32768]u8 = undefined;
    var out = TestBuf.init(raw[0..]);
    try ui.draw(&out);
    var ed_y: ?usize = null;
    for (0..ui.frm.h) |y| {
        const c = try ui.frm.cell(1, y);
        if (c.cp == '/') ed_y = y;
    }
    const pk = findAsciiSeqInFrame(&ui.frm, "(1/") orelse return error.TestUnexpectedResult;
    try std.testing.expect(ed_y.? < pk.y);
    // The footer's stats line, one row, stays below the last picker row
    // (UXJ-2: the path line moved onto the editor's bottom rule).
    try std.testing.expect(pk.y + 1 < ui.frm.h);
}

// A warning written to stderr while the TUI owns the terminal (a session save
// that failed, a bash teardown) used to land in the frame and leave stale rows.
// Captured, it is drawn as an info line; a line still being written waits for
// its end; a control byte in it never reaches the terminal.
test "captured stderr lines are drawn as transcript lines" {
    const alloc = std.testing.allocator;
    var ui = try Ui.init(alloc, 80, 12, "m", "p");
    defer ui.deinit();
    iog.beginStderrCapture();
    // Every line is drawn below, so nothing is left to write to stderr.
    defer iog.endStderrCapture() catch {};
    try iog.stderrWrite("warning: session store: could not publish\n");
    try iog.stderrWrite("partial \x1b[31mred");
    var raw: [32768]u8 = undefined;
    var out = TestBuf.init(raw[0..]);
    try ui.draw(&out);
    try std.testing.expect(findAsciiSeqInFrame(&ui.frm, "warning: session store: could not publish") != null);
    try std.testing.expect(findAsciiSeqInFrame(&ui.frm, "partial") == null);
    try iog.stderrWrite(" done\n");
    out = TestBuf.init(raw[0..]);
    try ui.draw(&out);
    try std.testing.expect(findAsciiSeqInFrame(&ui.frm, "partial") != null);
    try std.testing.expect(findAsciiSeqInFrame(&ui.frm, "red done") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.view(), "\x1b[31mred") == null);
    // Off again: a write goes to the terminal, nothing is kept.
    try iog.endStderrCapture();
    try std.testing.expect(try iog.takeStderrLines(alloc) == null);
}


// A partially streamed reply must be on screen after every event, not only when
// the turn ends: the owner reported "no streaming text until the answer appears".

// Same question for reasoning: pz shows a thinking block, but it must grow as
// deltas arrive instead of appearing whole when the block closes.
test "UX20 pi-profile transcript draws no scrollbar column" {
    // Pi has no scrollbar over the chat viewport: an overflowing transcript
    // must keep the full width and leave the last column blank (UX-20).
    const alloc = std.testing.allocator;
    var ui = try Ui.init(alloc, 20, 10, "m", "p");
    defer ui.deinit();
    try ui.tr.userText("line 0");
    try ui.tr.userText("line 1");
    try ui.tr.userText("line 2");
    try ui.tr.userText("line 3");
    try ui.tr.userText("line 4");
    try ui.tr.userText("line 5");
    ui.tr.scroll_off = 0;

    // Native pz keeps its scrollbar.
    var raw: [16384]u8 = undefined;
    var out = TestBuf.init(raw[0..]);
    try ui.draw(&out);
    const rows = ui.transcriptHeight();
    try std.testing.expect(rows > 0);
    var saw_bar = false;
    for (0..rows) |row| {
        const cp = ui.frm.cells[row * ui.frm.w + (ui.frm.w - 1)].cp;
        if (cp == 0x2588 or cp == 0x2591) saw_bar = true;
    }
    try std.testing.expect(saw_bar);

    // Pi-profile mode leaves the column blank.
    ui.setPiMode(true);
    var raw2: [16384]u8 = undefined;
    var out2 = TestBuf.init(raw2[0..]);
    try ui.draw(&out2);
    for (0..rows) |row| {
        const cp = ui.frm.cells[row * ui.frm.w + (ui.frm.w - 1)].cp;
        try std.testing.expect(cp == ' ');
    }
}

test "UX18 pi-profile border shows Pi's Working spinner" {
    // Pi's WorkingStatusIndicator lives in the editor's top border as
    // `── ⠦ Working ─────…`; pz used to paint `─ streaming ⠇ ─` there (UX-18).
    const alloc = std.testing.allocator;
    const t = theme.get();
    var ui = try Ui.init(alloc, 40, 10, "m", "p");
    defer ui.deinit();
    try ui.onProvider(.{ .text = "hi" });

    var raw: [16384]u8 = undefined;
    var out = TestBuf.init(raw[0..]);
    try ui.draw(&out);

    // The native border still says " streaming ".
    try std.testing.expect(findAsciiSeqInFrame(&ui.frm, " streaming ") != null);

    ui.setPiMode(true);
    var raw2: [16384]u8 = undefined;
    var out2 = TestBuf.init(raw2[0..]);
    try ui.draw(&out2);

    var border_y: ?usize = null;
    var y: usize = 0;
    while (y < ui.frm.h) : (y += 1) {
        const cp = (try ui.frm.cell(3, y)).cp;
        if (cp >= 0x2800 and cp <= 0x28ff) border_y = y;
    }
    const by = border_y orelse return error.NoPiSpinnerBorder;
    try std.testing.expectEqual(@as(u21, 0x2500), (try ui.frm.cell(0, by)).cp);
    try std.testing.expectEqual(@as(u21, 0x2500), (try ui.frm.cell(1, by)).cp);
    try std.testing.expectEqual(@as(u21, ' '), (try ui.frm.cell(2, by)).cp);
    try std.testing.expectEqual(@as(u21, ' '), (try ui.frm.cell(4, by)).cp);
    try std.testing.expect(frame.Color.eql((try ui.frm.cell(3, by)).style.fg, t.accent));
    try std.testing.expect(frame.Color.eql((try ui.frm.cell(5, by)).style.fg, t.muted));

    var row: [64]u8 = undefined;
    const text = try piRowAscii(&ui.frm, by, row[0..]);
    var expect: [64]u8 = undefined;
    const head = "?? ? Working ";
    @memcpy(expect[0..head.len], head);
    var i: usize = head.len;
    while (i < ui.frm.w) : (i += 1) expect[i] = '?';
    try std.testing.expectEqualStrings(expect[0..ui.frm.w], text);
    // Pi keeps a space after the message before the dashes resume.
    try std.testing.expectEqual(@as(u21, ' '), (try ui.frm.cell(12, by)).cp);
    try std.testing.expectEqual(@as(u21, 0x2500), (try ui.frm.cell(13, by)).cp);
    try std.testing.expect(findAsciiSeqInFrame(&ui.frm, " streaming ") == null);
}

test "UXJ-1 the border's progress takes the provider's tokens when the stream reports them" {
    // UXJ-1: the border counts the turn's output tokens. A stream that reports
    // a usage event has the provider's own number; one that reports none (pz's
    // `slow stream` stub, most compat servers) is counted from the text, four
    // bytes of answer per token.
    const alloc = std.testing.allocator;
    var ui = try Ui.init(alloc, 80, 12, "m", "p");
    defer ui.deinit();

    // 400 bytes of answer, no usage: 100 tokens counted from the text.
    var text_buf: [400]u8 = undefined;
    @memset(&text_buf, 'x');
    try ui.onProvider(.{ .text = &text_buf });
    var raw: [16384]u8 = undefined;
    var out = TestBuf.init(raw[0..]);
    try ui.draw(&out);
    const counted = findAsciiSeqInFrame(&ui.frm, "100 tok") orelse return error.NoCountedTokens;
    try std.testing.expect(findAsciiSeqInFrame(&ui.frm, " tok/s") != null);
    // Dim: the count is a comment on the turn, not part of the status text.
    try std.testing.expect(frame.Color.eql(theme.get().dim, (try ui.frm.cell(counted.x, counted.y)).style.fg));

    // The same turn, once the stream reports its usage: 850 output tokens win.
    try ui.onProvider(.{ .usage = .{ .in_tok = 10, .out_tok = 850, .tot_tok = 860 } });
    var raw2: [16384]u8 = undefined;
    var out2 = TestBuf.init(raw2[0..]);
    try ui.draw(&out2);
    try std.testing.expect(findAsciiSeqInFrame(&ui.frm, "850 tok") != null);
    try std.testing.expect(findAsciiSeqInFrame(&ui.frm, "100 tok") == null);

    // Nothing extra before the first token of a turn: a fresh turn starts at
    // zero and the border is clean again.
    try ui.onProvider(.{ .stop = .{ .reason = .done } });
    var raw3: [16384]u8 = undefined;
    var out3 = TestBuf.init(raw3[0..]);
    try ui.draw(&out3);
    try std.testing.expect(findAsciiSeqInFrame(&ui.frm, " tok/s") == null);
}

test "UXJ-12 the status row adds the tokens the turn added to the context" {
    // Before the first turn the context gauge stands alone; a completed turn
    // appends the tokens it added, dim, in the same row.
    const alloc = std.testing.allocator;
    var ui = try Ui.init(alloc, 80, 12, "m", "p");
    defer ui.deinit();
    // pi's automatic compaction is on in a default run, so the gauge ends in
    // `(auto)` and the delta follows it.
    ui.panels.auto_compact = true;
    var raw: [16384]u8 = undefined;
    var out = TestBuf.init(raw[0..]);
    try ui.draw(&out);
    try std.testing.expect(findAsciiSeqInFrame(&ui.frm, "(auto)") != null);
    try std.testing.expect(findAsciiSeqInFrame(&ui.frm, "+") == null);

    try ui.onProvider(.{ .text = "answer" });
    try ui.onProvider(.{ .stop = .{ .reason = .done } });
    try ui.onProvider(.{ .usage = .{ .in_tok = 1000, .out_tok = 200, .tot_tok = 1200 } });
    var raw2: [16384]u8 = undefined;
    var out2 = TestBuf.init(raw2[0..]);
    try ui.draw(&out2);
    const at = findAsciiSeqInFrame(&ui.frm, "(auto) +1.2k") orelse return error.NoTurnDelta;
    try std.testing.expect(frame.Color.eql(theme.get().dim, (try ui.frm.cell(at.x, at.y)).style.fg));

    // The next turn adds its own growth, not the running total.
    try ui.onProvider(.{ .text = "again" });
    try ui.onProvider(.{ .stop = .{ .reason = .done } });
    try ui.onProvider(.{ .usage = .{ .in_tok = 1500, .out_tok = 250, .tot_tok = 1750 } });
    var raw3: [16384]u8 = undefined;
    var out3 = TestBuf.init(raw3[0..]);
    try ui.draw(&out3);
    try std.testing.expect(findAsciiSeqInFrame(&ui.frm, "(auto) +550") != null);
}

// ── UXJ-16: the context meter left of pi's gauge ────────────────────────────

/// The meter's filled cell, `▰`, and its empty one, `▱`.
const uxj16_filled: u21 = 0x25B0;
const uxj16_empty: u21 = 0x25B1;

/// The footer's stats row: the first row of the frame whose text holds pi's
/// `%/window` gauge.
fn uxj16StatsRowAlloc(alloc: std.mem.Allocator, frm: *const frame.Frame) !?[]u8 {
    var y: usize = 0;
    while (y < frm.h) : (y += 1) {
        const text = try ux44RowText(alloc, frm, y);
        if (std.mem.indexOf(u8, text, "%/") != null) return text;
        alloc.free(text);
    }
    return null;
}

/// Where the meter's first cell is: the first filled or empty cell of the
/// frame. No other row of the screen draws one.
fn uxj16MeterStart(frm: *const frame.Frame) ?struct { x: usize, y: usize } {
    var y: usize = 0;
    while (y < frm.h) : (y += 1) {
        var x: usize = 0;
        while (x < frm.w) : (x += 1) {
            const cp = frm.cells[y * frm.w + x].cp;
            if (cp == uxj16_filled or cp == uxj16_empty) return .{ .x = x, .y = y };
        }
    }
    return null;
}

/// The meter's ten cells, as the frame holds them.
fn uxj16Bar(frm: *const frame.Frame) ?[10]frame.Cell {
    const start = uxj16MeterStart(frm) orelse return null;
    if (start.x + 10 > frm.w) return null;
    var bar: [10]frame.Cell = undefined;
    @memcpy(&bar, frm.cells[start.y * frm.w + start.x ..][0..10]);
    return bar;
}

test "UXJ-16 the meter's cells and role follow the context percentage" {
    // Juice 2: ten cells to the left of pi's own `%/window` text, filled by the
    // share of the window the last turn used and rounded up, so any use shows
    // one cell. Below 50 % they wear the stats line's own dim, from 50 % to
    // 80 % the warning role and above 80 % the error role. Pi's text keeps its
    // columns and its own thresholds - at 55 % the text is still dim while the
    // meter is already warning.
    const alloc = std.testing.allocator;
    const t = theme.get();
    var ui = try Ui.init(alloc, 80, 12, "m", "p");
    defer ui.deinit();
    ui.setPiMode(true);
    ui.panels.auto_compact = true;
    ui.panels.ctx_limit = 32_000;

    const Case = struct { tok: u64, row: []const u8, filled: usize, fg: frame.Color };
    const cases = [_]Case{
        .{ .tok = 0, .row = "\u{25B1}\u{25B1}\u{25B1}\u{25B1}\u{25B1}\u{25B1}\u{25B1}\u{25B1}\u{25B1}\u{25B1} 0.0%/32k (auto)", .filled = 0, .fg = t.dim },
        .{ .tok = 960, .row = "\u{25B0}\u{25B1}\u{25B1}\u{25B1}\u{25B1}\u{25B1}\u{25B1}\u{25B1}\u{25B1}\u{25B1} 3.0%/32k (auto)", .filled = 1, .fg = t.dim },
        .{ .tok = 17_600, .row = "\u{25B0}\u{25B0}\u{25B0}\u{25B0}\u{25B0}\u{25B0}\u{25B1}\u{25B1}\u{25B1}\u{25B1} 55.0%/32k (auto)", .filled = 6, .fg = t.warn },
        .{ .tok = 28_800, .row = "\u{25B0}\u{25B0}\u{25B0}\u{25B0}\u{25B0}\u{25B0}\u{25B0}\u{25B0}\u{25B0}\u{25B1} 90.0%/32k (auto)", .filled = 9, .fg = t.err },
    };
    for (cases) |c| {
        ui.panels.cum_tok = c.tok;
        var raw: [32768]u8 = undefined;
        var out = TestBuf.init(raw[0..]);
        try ui.draw(&out);

        const row = (try uxj16StatsRowAlloc(alloc, &ui.frm)) orelse return error.NoStatsRow;
        defer alloc.free(row);
        if (std.mem.indexOf(u8, row, c.row) == null) {
            std.debug.print("[UXJ-16] {d} tokens is not `{s}` on `{s}`\n", .{ c.tok, c.row, row });
            return error.NoMeter;
        }
        const bar = uxj16Bar(&ui.frm) orelse return error.NoMeterCells;
        for (bar, 0..) |cell, i| {
            try std.testing.expectEqual(if (i < c.filled) uxj16_filled else uxj16_empty, cell.cp);
            try std.testing.expect(frame.Color.eql(c.fg, cell.style.fg));
        }
    }

    // The row repaints only what moved. A reading that grows inside the cell
    // it already lights changes none of the ten cells; crossing into the next
    // cell changes that one cell and nothing before it.
    ui.panels.cum_tok = 960; // 3.0 %: one cell
    var raw: [32768]u8 = undefined;
    var out = TestBuf.init(raw[0..]);
    try ui.draw(&out);
    const one = uxj16Bar(&ui.frm) orelse return error.NoMeterCells;

    ui.panels.cum_tok = 1_100; // 3.4 %: still one cell
    var raw2: [32768]u8 = undefined;
    var out2 = TestBuf.init(raw2[0..]);
    try ui.draw(&out2);
    const still_one = uxj16Bar(&ui.frm) orelse return error.NoMeterCells;
    for (still_one, 0..) |cell, i| {
        try std.testing.expectEqual(one[i].cp, cell.cp);
        try std.testing.expect(frame.Color.eql(one[i].style.fg, cell.style.fg));
    }

    ui.panels.cum_tok = 6_720; // 21.0 %: three cells
    var raw3: [32768]u8 = undefined;
    var out3 = TestBuf.init(raw3[0..]);
    try ui.draw(&out3);
    const three = uxj16Bar(&ui.frm) orelse return error.NoMeterCells;
    try std.testing.expectEqual(uxj16_filled, three[0].cp);
    try std.testing.expectEqual(uxj16_filled, three[1].cp);
    try std.testing.expectEqual(uxj16_filled, three[2].cp);
    try std.testing.expectEqual(uxj16_empty, three[3].cp);
    // Cells 0 and 3..9 are the cells the frame already had.
    for ([_]usize{ 0, 3, 4, 5, 6, 7, 8, 9 }) |i| {
        try std.testing.expectEqual(one[i].cp, three[i].cp);
        try std.testing.expect(frame.Color.eql(one[i].style.fg, three[i].style.fg));
    }
    // Only the two new ones are new.
    try std.testing.expectEqual(uxj16_empty, one[1].cp);
    try std.testing.expectEqual(uxj16_empty, one[2].cp);
}

test "UXJ-16 a narrow stats row gives the meter up before pi's text" {
    // Ten cells and a space are eleven columns pi's own text does not need, so
    // the meter is the row's first casualty: the gauge keeps its columns and
    // is never cut in its place.
    const alloc = std.testing.allocator;
    var ui = try Ui.init(alloc, 24, 12, "m", "p");
    defer ui.deinit();
    ui.setPiMode(true);
    ui.panels.auto_compact = true;
    ui.panels.ctx_limit = 32_000;
    ui.panels.cum_tok = 17_600;

    var raw: [32768]u8 = undefined;
    var out = TestBuf.init(raw[0..]);
    try ui.draw(&out);
    {
        const row = (try uxj16StatsRowAlloc(alloc, &ui.frm)) orelse return error.NoStatsRow;
        defer alloc.free(row);
        if (std.mem.indexOf(u8, row, "55.0%/32k (auto)") == null) {
            std.debug.print("[UXJ-16] narrow row: ``{s}``\n", .{row});
            return error.NoGaugeOnNarrowRow;
        }
    }
    try std.testing.expect(uxj16MeterStart(&ui.frm) == null);

    // One wider and both fit again.
    try ui.resize(80, 12);
    var raw2: [32768]u8 = undefined;
    var out2 = TestBuf.init(raw2[0..]);
    try ui.draw(&out2);
    {
        const row = (try uxj16StatsRowAlloc(alloc, &ui.frm)) orelse return error.NoStatsRow;
        defer alloc.free(row);
        try std.testing.expect(std.mem.indexOf(u8, row, "\u{25B0}\u{25B0}\u{25B0}\u{25B0}\u{25B0}\u{25B0}\u{25B1}\u{25B1}\u{25B1}\u{25B1} 55.0%/32k (auto)") != null);
    }
}

test "UXJ-16 the meter keeps its cells when the terminal reports no colour" {
    // NO_COLOR (and the no-colour terminals of `color_detect`) drop the colour,
    // not the glyphs: the meter still says how full the window is, and the
    // renderer writes no colour escape of its own for it.
    const alloc = std.testing.allocator;
    var ui = try Ui.init(alloc, 80, 12, "m", "p");
    defer ui.deinit();
    ui.setPiMode(true);
    ui.panels.auto_compact = true;
    ui.panels.ctx_limit = 32_000;
    ui.panels.cum_tok = 17_600;
    ui.setColorDepth(.none);

    var raw: [65536]u8 = undefined;
    var out = TestBuf.init(raw[0..]);
    try ui.draw(&out);

    // The ten cells are on the row, and pi's own text right of them.
    const cells = "\u{25B0}\u{25B0}\u{25B0}\u{25B0}\u{25B0}\u{25B0}\u{25B1}\u{25B1}\u{25B1}\u{25B1}";
    const at = std.mem.indexOf(u8, out.view(), cells) orelse {
        std.debug.print("[UXJ-16] no meter without colour:\n{s}\n", .{out.view()});
        return error.NoMeterWithoutColour;
    };
    try std.testing.expect(std.mem.indexOf(u8, out.view(), "55.0%/32k (auto)") != null);
    try std.testing.expect(uxj16MeterStart(&ui.frm) != null);
    // The escape that opened the meter's run names no colour at all.
    const head = out.view()[0..at];
    const esc_at = std.mem.lastIndexOf(u8, head, "\x1b[") orelse 0;
    const tail = head[esc_at..];
    const end = if (std.mem.indexOfScalar(u8, tail, 'm')) |m| m else tail.len;
    const esc = tail[0..end];
    try std.testing.expect(std.mem.indexOf(u8, esc, "38;") == null);
    try std.testing.expect(std.mem.indexOf(u8, esc, "48;") == null);

    // The same row in colour writes the meter's role: the contrast that makes
    // the threshold readable. The renderer is cold again, so every cell is
    // written and the meter's own run can be read.
    ui.setColorDepth(.truecolor);
    ui.renderer.reset();
    var raw2: [65536]u8 = undefined;
    var out2 = TestBuf.init(raw2[0..]);
    try ui.draw(&out2);
    const at2 = std.mem.indexOf(u8, out2.view(), cells) orelse return error.NoMeterInColour;
    const head2 = out2.view()[0..at2];
    const esc_at2 = std.mem.lastIndexOf(u8, head2, "\x1b[") orelse 0;
    const tail2 = head2[esc_at2..];
    const end2 = if (std.mem.indexOfScalar(u8, tail2, 'm')) |m| m else tail2.len;
    try std.testing.expect(std.mem.indexOf(u8, tail2[0..end2], "38;") != null);
}

test "UXJ-16 the meter has an ASCII form for a console that is not UTF-8" {
    // A Windows console whose output code page refused the UTF-8 switch draws
    // the block glyphs as mojibake; the meter then reads `[######----]`, the
    // same ten cells in ASCII.
    const alloc = std.testing.allocator;
    var ui = try Ui.init(alloc, 80, 12, "m", "p");
    defer ui.deinit();
    ui.setPiMode(true);
    ui.panels.auto_compact = true;
    ui.panels.ctx_limit = 32_000;
    ui.panels.cum_tok = 17_600;
    ui.panels.meter_ascii = true;

    var raw: [32768]u8 = undefined;
    var out = TestBuf.init(raw[0..]);
    try ui.draw(&out);
    const row = (try uxj16StatsRowAlloc(alloc, &ui.frm)) orelse return error.NoStatsRow;
    defer alloc.free(row);
    if (std.mem.indexOf(u8, row, "[######----] 55.0%/32k (auto)") == null) {
        std.debug.print("[UXJ-16] ASCII meter row: ``{s}``\n", .{row});
        return error.NoAsciiMeter;
    }
    try std.testing.expect(uxj16MeterStart(&ui.frm) == null);
}

test "UX14 pi-profile provider error renders as Pi's Error line" {
    // Pi's AssistantMessageComponent renders provider failures as
    // ` Error: <msg>` in the error colour (exported by showError for the
    // retry-failed case); pz printed `[err] <msg>` on the tool error ground.
    const alloc = std.testing.allocator;
    const t = theme.get();
    var ui = try Ui.init(alloc, 60, 12, "m", "p");
    defer ui.deinit();
    ui.setPiMode(true);
    try ui.tr.userText("err please");
    try ui.onProvider(.{ .err = "429: {\"error\":\"rate limited\"}" });

    try std.testing.expectEqual(@as(usize, 2), ui.tr.blocks.items.len);
    try std.testing.expectEqualStrings("Error: 429: {\"error\":\"rate limited\"}", ui.tr.blocks.items[1].text());
    try std.testing.expect(frame.Color.eql(t.err, ui.tr.blocks.items[1].st.fg));
    try std.testing.expect(!ui.tr.blocks.items[1].st.bold);
    try std.testing.expect(frame.Color.eql(frame.Color{ .default = {} }, ui.tr.blocks.items[1].st.bg));

    // Native pz keeps its own prefix and background.
    var native = try Ui.init(alloc, 60, 12, "m", "p");
    defer native.deinit();
    try native.onProvider(.{ .err = "boom" });
    try std.testing.expectEqualStrings("[err] boom", native.tr.blocks.items[0].text());
    try std.testing.expect(frame.Color.eql(t.tool_error_bg, native.tr.blocks.items[0].st.bg));
}

test "UX14 pi-profile retry countdown is a border status, not a chat line" {
    // RetryStatusIndicator is Pi's loader in the editor's top border: warning
    // spinner, muted message, counting down once a second.
    const alloc = std.testing.allocator;
    const t = theme.get();
    var ui = try Ui.init(alloc, 60, 12, "m", "p");
    defer ui.deinit();
    ui.setPiMode(true);
    const t0 = iog.unixMilli();
    try ui.startRetry(t0, 1, 3, 2000);
    try std.testing.expectEqual(@as(usize, 0), ui.tr.blocks.items.len);

    var raw: [16384]u8 = undefined;
    var out = TestBuf.init(raw[0..]);
    try ui.draw(&out);
    const at = findAsciiSeqInFrame(&ui.frm, "Retrying (1/3) in 2s...");
    try std.testing.expect(at != null);
    const y = at.?.y;
    try std.testing.expect(frame.Color.eql(t.warn, (try ui.frm.cell(3, y)).style.fg));
    try std.testing.expect(frame.Color.eql(t.muted, (try ui.frm.cell(at.?.x, y)).style.fg));
    try std.testing.expectEqual(@as(u21, 0x2500), (try ui.frm.cell(1, y)).cp);

    // The countdown advances once a second, and the border repaints.
    try std.testing.expect(!try ui.tickRetry(t0 + 800));
    try std.testing.expect(try ui.tickRetry(t0 + 1000));
    var raw2: [16384]u8 = undefined;
    var out2 = TestBuf.init(raw2[0..]);
    try ui.draw(&out2);
    try std.testing.expect(findAsciiSeqInFrame(&ui.frm, "Retrying (1/3) in 1s...") != null);

    // auto_retry_end takes the indicator away entirely.
    ui.endRetry();
    var raw3: [16384]u8 = undefined;
    var out3 = TestBuf.init(raw3[0..]);
    try ui.draw(&out3);
    try std.testing.expect(findAsciiSeqInFrame(&ui.frm, "Retrying") == null);

    // Native pz still shows it as a transcript status line.
    var native = try Ui.init(alloc, 60, 12, "m", "p");
    defer native.deinit();
    try native.startRetry(1000, 2, 4, 5000);
    try std.testing.expectEqualStrings("Retrying (2/4) in 5s... (escape to cancel)", native.tr.blocks.items[0].text());
}

test "UX14 pi-profile aborted turn renders Pi's aborted message" {
    // assistant-message.js: `<Spacer> + theme.fg("error", "Operation aborted")`
    // after the partial content of an aborted turn.
    const alloc = std.testing.allocator;
    const t = theme.get();
    var ui = try Ui.init(alloc, 60, 12, "m", "p");
    defer ui.deinit();
    ui.setPiMode(true);
    try ui.onProvider(.{ .text = "partial answer" });
    try ui.onProvider(.{ .stop = .{ .reason = .canceled } });
    try std.testing.expectEqual(@as(usize, 2), ui.tr.blocks.items.len);
    try std.testing.expectEqualStrings("Operation aborted", ui.tr.blocks.items[1].text());
    try std.testing.expect(frame.Color.eql(t.err, ui.tr.blocks.items[1].st.fg));

    // A completed turn adds nothing.
    var ok = try Ui.init(alloc, 60, 12, "m", "p");
    defer ok.deinit();
    ok.setPiMode(true);
    try ok.onProvider(.{ .text = "done" });
    try ok.onProvider(.{ .stop = .{ .reason = .done } });
    try std.testing.expectEqual(@as(usize, 1), ok.tr.blocks.items.len);

    // Native pz shows the same single line (ux01 in transcript.zig).
    var native = try Ui.init(alloc, 60, 12, "m", "p");
    defer native.deinit();
    try native.onProvider(.{ .text = "partial" });
    try native.onProvider(.{ .stop = .{ .reason = .canceled } });
    try std.testing.expectEqual(@as(usize, 2), native.tr.blocks.items.len);
    try std.testing.expectEqualStrings("Operation aborted", native.tr.blocks.items[1].text());
}

test "UX21 pi-profile tool call renders Pi's header, tail preview and timer" {
    // Pi: `$ cmd`, a blank line, the earlier-lines hint, the last five lines
    // and `Took N.Ns`; the call and the result are one block. The hint comes
    // first because the shell renderer keeps the end
    // (`visual-truncate.js:68-70`: `keep === "start" ? [...lines, hint] : [hint, ...lines]`).
    const alloc = std.testing.allocator;
    const t = theme.get();
    var ui = try Ui.init(alloc, 60, 20, "m", "p");
    defer ui.deinit();
    ui.setPiMode(true);

    try ui.tr.appendSeqAt(1, .{ .tool_call = .{
        .id = "c1",
        .name = "bash",
        .args = "{\"command\":\"seq 1 9\"}",
    } }, 1000);
    try std.testing.expectEqual(@as(usize, 1), ui.tr.count());
    // A running bash row shows Pi's loader and its running clock
    // (`Elapsed 0.0s`, `toolTimerText` with a partial result, redrawn once a
    // second — IR-6 freezes it while the row is above the viewport).
    try std.testing.expectEqualStrings("\n$ seq 1 9\n\nRunning... (esc to cancel)\n\nElapsed 0.0s\n", ui.tr.blocks.items[0].text());

    try ui.tr.appendSeqAt(2, .{ .tool_result = .{
        .id = "c1",
        .output = "1\n2\n3\n4\n5\n6\n7\n8\n9\n",
        .is_err = false,
    } }, 1500);
    try std.testing.expectEqual(@as(usize, 1), ui.tr.count());
    try std.testing.expectEqualStrings(
        \\
        \\$ seq 1 9 · 0.5s
        \\
        \\  ... (4 earlier lines, ctrl+o to expand)
        \\  5
        \\  6
        \\  7
        \\  8
        \\  9
        \\
    , ui.tr.blocks.items[0].text());
    try std.testing.expect(frame.Color.eql(t.tool_success_bg, ui.tr.blocks.items[0].st.bg));
}

test "UX21 pi-profile read stays collapsed and ctrl+o expands with a status line" {
    const alloc = std.testing.allocator;
    var ui = try Ui.init(alloc, 60, 24, "m", "p");
    defer ui.deinit();
    ui.setPiMode(true);

    try ui.tr.appendSeqAt(1, .{ .tool_call = .{
        .id = "r1",
        .name = "read",
        .args = "{\"path\":\"notes.txt\"}",
    } }, 1000);
    try ui.tr.appendSeqAt(2, .{ .tool_result = .{
        .id = "r1",
        .output = "note 1\nnote 2\n",
        .is_err = false,
    } }, 1100);
    // Pi shows nothing for a successful read while collapsed.
    try std.testing.expectEqualStrings("\nread notes.txt\n", ui.tr.blocks.items[0].text());

    const expanded = try ui.tr.toggleToolExpansion();
    try std.testing.expectEqual(true, expanded.?);
    try ui.tr.piShowStatus("Tool output: expanded");
    try std.testing.expectEqualStrings("Tool output: expanded", ui.tr.blocks.items[ui.tr.blocks.items.len - 1].text());
    try std.testing.expect(std.mem.indexOf(u8, ui.tr.blocks.items[0].text(), "note 1\nnote 2") != null);

    const rows_after_expand = ui.tr.count();
    const collapsed = try ui.tr.toggleToolExpansion();
    try std.testing.expectEqual(false, collapsed.?);
    try ui.tr.piShowStatus("Tool output: collapsed");
    // Pi replaces its last status line in place instead of growing the chat.
    try std.testing.expectEqual(rows_after_expand, ui.tr.count());
    try std.testing.expectEqualStrings("Tool output: collapsed", ui.tr.blocks.items[ui.tr.blocks.items.len - 1].text());
    try std.testing.expectEqualStrings("\nread notes.txt\n", ui.tr.blocks.items[0].text());
}

test "UX21 pi-profile edit result renders Pi's diff colours" {
    const alloc = std.testing.allocator;
    const t = theme.get();
    var ui = try Ui.init(alloc, 60, 24, "m", "p");
    defer ui.deinit();
    ui.setPiMode(true);

    try ui.tr.appendSeqAt(1, .{ .tool_call = .{
        .id = "e1",
        .name = "edit",
        .args = "{\"path\":\"a.zig\"}",
    } }, 1000);
    try ui.tr.appendSeqAt(2, .{ .tool_result = .{
        .id = "e1",
        .output = "ok",
        .details_json = "{\"diff\":\"--- a.zig\\n+++ a.zig\\n@@ -1 +1 @@\\n-old\\n+new\"}",
    } }, 1100);

    var raw: [32768]u8 = undefined;
    var out = TestBuf.init(raw[0..]);
    try ui.draw(&out);
    const removed = findAsciiSeqInFrame(&ui.frm, "-old") orelse return error.NoRemovedLine;
    const added = findAsciiSeqInFrame(&ui.frm, "+new") orelse return error.NoAddedLine;
    try std.testing.expect(frame.Color.eql(t.tool_diff_rm, (try ui.frm.cell(removed.x, removed.y)).style.fg));
    try std.testing.expect(frame.Color.eql(t.tool_diff_add, (try ui.frm.cell(added.x, added.y)).style.fg));
}

test "UX21 pi-profile failed tool result uses Pi's error ground" {
    const alloc = std.testing.allocator;
    const t = theme.get();
    var ui = try Ui.init(alloc, 60, 20, "m", "p");
    defer ui.deinit();
    ui.setPiMode(true);

    try ui.tr.appendSeqAt(1, .{ .tool_call = .{
        .id = "b1",
        .name = "bash",
        .args = "{\"command\":\"false\"}",
    } }, 1000);
    try ui.tr.appendSeqAt(2, .{ .tool_result = .{
        .id = "b1",
        .output = "boom",
        .is_err = true,
    } }, 1200);
    try std.testing.expect(frame.Color.eql(t.tool_error_bg, ui.tr.blocks.items[0].st.bg));
    try std.testing.expectEqualStrings("\n$ false · 0.2s\n\n  boom\n", ui.tr.blocks.items[0].text());
}

test "PI140-P07-tool-duration-plumbing" {
    // The timing line measures the tool call to its result: Pi's
    // `formatToolDuration` behind `Took `.
    const alloc = std.testing.allocator;
    var ui = try Ui.init(alloc, 60, 20, "m", "p");
    defer ui.deinit();
    ui.setPiMode(true);

    try ui.tr.appendSeqAt(1, .{ .tool_call = .{
        .id = "p1",
        .name = "bash",
        .args = "{\"command\":\"true\"}",
    } }, 1000);
    try ui.tr.appendSeqAt(2, .{ .tool_result = .{
        .id = "p1",
        .output = "ok",
        .is_err = false,
    } }, 1400);
    try std.testing.expectEqualStrings("\n$ true · 0.4s\n\n  ok\n", ui.tr.blocks.items[0].text());

    // A minute and more switches to Pi's `1m 5s` shape.
    try ui.tr.appendSeqAt(3, .{ .tool_call = .{
        .id = "p2",
        .name = "bash",
        .args = "{\"command\":\"sleep 65\"}",
    } }, 2000);
    try ui.tr.appendSeqAt(4, .{ .tool_result = .{
        .id = "p2",
        .output = "ok",
        .is_err = false,
    } }, 67_000);
    try std.testing.expectEqualStrings("\n$ sleep 65 · 1m 5s\n\n  ok\n", ui.tr.blocks.items[1].text());
}

test "streaming thinking is visible after each event" {
    const alloc = std.testing.allocator;
    var ui = try Ui.init(alloc, 48, 14, "m", "p");
    defer ui.deinit();
    try ui.tr.userText("prompt");

    const chunks = [_][]const u8{ "Let", " me", " count", " to" };
    for (chunks) |chunk| {
        try ui.onProvider(.{ .thinking = chunk });
        var raw: [16384]u8 = undefined;
        var out = TestBuf.init(raw[0..]);
        try ui.draw(&out);

        var found = false;
        const w = ui.frm.w;
        const rows = ui.transcriptHeight();
        for (0..rows) |row| {
            var line = std.ArrayListUnmanaged(u8).empty;
            defer line.deinit(alloc);
            for (0..w) |col| {
                const cp = ui.frm.cells[row * w + col].cp;
                if (cp == 0) break;
                try line.append(alloc, @intCast(cp & 0xff));
            }
            if (std.mem.indexOf(u8, line.items, std.mem.trimStart(u8, chunk, " ")) != null) found = true;
        }
        if (!found) return error.StreamedThinkingNotVisible;
    }
}

test "streaming text is visible after each event" {
    const alloc = std.testing.allocator;
    var ui = try Ui.init(alloc, 48, 14, "m", "p");
    defer ui.deinit();
    try ui.tr.userText("prompt");

    const chunks = [_][]const u8{ "The", " quick", " brown", " fox" };
    for (chunks, 0..) |chunk, i| {
        try ui.onProvider(.{ .text = chunk });
        var raw: [16384]u8 = undefined;
        var out = TestBuf.init(raw[0..]);
        try ui.draw(&out);

        // Rebuild the visible transcript rows from the frame cells.
        var found = false;
        const w = ui.frm.w;
        const rows = ui.transcriptHeight();
        for (0..rows) |row| {
            var line = std.ArrayListUnmanaged(u8).empty;
            defer line.deinit(alloc);
            for (0..w) |col| {
                const cp = ui.frm.cells[row * w + col].cp;
                if (cp == 0) break;
                try line.append(alloc, @intCast(cp & 0xff));
            }
            if (std.mem.indexOf(u8, line.items, std.mem.trimStart(u8, chunk, " ")) != null) found = true;
        }
        if (!found) {
            std.debug.print("chunk {d} '{s}' not visible after draw; transcript rows={d}\n", .{ i, chunk, rows });
            return error.StreamedChunkNotVisible;
        }
    }
}

test "harness renders full-width transcript with footer" {
    var ui = try Ui.init(std.testing.allocator, 40, 8, "gpt-x", "prov-a");
    defer ui.deinit();

    try ui.onProvider(.{ .text = "hello" });

    var raw: [4096]u8 = undefined;
    var out = TestBuf.init(raw[0..]);
    try ui.draw(&out);

    try std.testing.expect(out.view().len != 0);
    try std.testing.expect(std.mem.indexOf(u8, out.view(), "\x1b[2J") != null);
}

test "Plan progress widget preserves editor and footer bounds after resize" {
    const alloc = std.testing.allocator;
    var ui = try Ui.init(alloc, 40, 24, "mock", "mock");
    defer ui.deinit();
    try ui.panels.setPlan("plan 1/2", "Plan (execute):\n✓ Inspect runtime\n○ Verify output");
    try ui.ed.setText("one\ntwo\nthree\nfour\nfive\nsix\nseven\neight");
    for (3..26) |height| {
        for ([_]usize{ 1, 8, 40 }) |width| {
            try ui.resize(width, height);
            var output: std.Io.Writer.Allocating = .init(alloc);
            defer output.deinit();
            try ui.draw(&output.writer);
            try std.testing.expect(ui.transcriptHeight() <= height);
            if (width == 40) {
                var input_row: ?usize = null;
                for (0..height) |row| {
                    var matches = true;
                    for ("eight", 1..) |cp, column| if (ui.frm.cells[row * width + column].cp != cp) { matches = false; };
                    if (matches) input_row = row;
                }
                const row = input_row orelse return error.PlanWidgetCoveredEditor;
                var screen = try vscreen_mod.VScreen.init(alloc, width, height);
                defer screen.deinit();
                screen.feed(output.written());
                try std.testing.expectEqual(row, screen.row);
                try std.testing.expectEqual(@as(usize, 6), screen.col);
                const shown = std.mem.lastIndexOf(u8, output.written(), "\x1b[?25h") orelse return error.CursorHidden;
                if (std.mem.lastIndexOf(u8, output.written(), "\x1b[?25l")) |hidden| try std.testing.expect(shown > hidden);
            }
        }
    }
}

test "harness tool footer shows redacted bash command" {
    var ui = try Ui.init(std.testing.allocator, 48, 8, "gpt-5", "openai");
    defer ui.deinit();

    try ui.onProvider(.{ .tool_call = .{
        .id = "b1",
        .name = "bash",
        .args = "{\"cmd\":\"curl 'https://svc.local/x?token=secret' /Users/anna/.ssh/id_rsa\"}",
    } });

    const label = ui.panels.toolLabel();
    // Redaction tags are keyed by a per-process random seed, so check
    // structure rather than exact hashes.
    try std.testing.expect(std.mem.startsWith(u8, label, "curl '"));
    try std.testing.expect(std.mem.indexOf(u8, label, "[secret:") != null);
    try std.testing.expect(std.mem.indexOf(u8, label, "[path:") != null);
}

test "UX09 pi-profile composer opens pi's slash list, native keeps pz's" {
    var ui = try Ui.init(std.testing.allocator, 60, 10, "m", "p");
    defer ui.deinit();

    // Native pz: the alphabetical pz list. P-08's `/bug` is part of it, and so
    // are P27's four `worktree` commands, which native pz always offers
    // as well as the local MCP status command.
    _ = try ui.onKey(.{ .char = 0x2f });
    try ui.updatePreview();
    try std.testing.expectEqual(cmdpicker_mod.Picker.update("").?.n, ui.picker.?.n);
    try std.testing.expectEqualStrings("changelog", ui.picker.?.selected().name);

    // Pi-profile mode: pi's own list, pi's order, pi's counter.
    ui.setPiMode(true);
    ui.ed.clear();
    _ = try ui.onKey(.{ .char = 0x2f });
    try ui.updatePreview();
    try std.testing.expectEqual(cmdpicker_mod.Picker.updatePi("").?.n, ui.picker.?.n);
    try std.testing.expectEqualStrings("settings", ui.picker.?.selected().name);

    // A query narrows to pi's matches, not pz's.
    ui.ed.clear();
    _ = try ui.onKey(.{ .char = '/' });
    _ = try ui.onKey(.{ .char = 'm' });
    _ = try ui.onKey(.{ .char = 'o' });
    try ui.updatePreview();
    try std.testing.expectEqual(@as(u8, 3), ui.picker.?.n);
    try std.testing.expectEqualStrings("model", ui.picker.?.selected().name);
}

test "harness editor interaction returns submit and clears line" {
    var ui = try Ui.init(std.testing.allocator, 20, 4, "gpt", "prov-a");
    defer ui.deinit();

    try std.testing.expect((try ui.onKey(.{ .char = 'h' })) == .none);
    try std.testing.expect((try ui.onKey(.{ .char = 'i' })) == .none);
    const before = try std.testing.allocator.dupe(u8, ui.editorText());
    defer std.testing.allocator.free(before);

    try std.testing.expect((try ui.onKey(.{ .enter = {} })) == .submit);
    const after = ui.editorText();
    try std.testing.expect(ui.tr.count() >= 1);
    const got = try std.fmt.allocPrint(std.testing.allocator, "before={s}\nafter={s}", .{ before, after });
    defer std.testing.allocator.free(got);
    try expectSnapText(@src(), "before=hi\nafter=", got);
}

test "command center opens only when the whole composer is empty" {
    var ui = try Ui.init(std.testing.allocator, 40, 8, "m", "p");
    defer ui.deinit();
    try std.testing.expectEqual(editor.Action.command_center, try ui.onKey(.left));
    try ui.ed.setText("a\nb");
    _ = try ui.onKey(.left);
    _ = try ui.onKey(.{ .char = 'X' });
    try std.testing.expectEqualStrings("a\nXb", ui.editorText());
    _ = try ui.onKey(.ctrl_a);
    try std.testing.expectEqual(editor.Action.none, try ui.onKey(.left));
}

test "harness editor writes wide characters with wide-pad cell" {
    var ui = try Ui.init(std.testing.allocator, 10, 6, "m", "p");
    defer ui.deinit();

    try ui.ed.setText("中A");

    var raw: [4096]u8 = undefined;
    var out = TestBuf.init(raw[0..]);
    try ui.draw(&out);

    // h=6 => editor row is 2 (tx_h=1, border omitted, editor starts at y=2)
    const c1 = try ui.frm.cell(1, 2);
    const c2 = try ui.frm.cell(2, 2);
    const c3 = try ui.frm.cell(3, 2);
    const got = try std.fmt.allocPrint(std.testing.allocator, "{x},{x},{x}", .{ c1.cp, c2.cp, c3.cp });
    defer std.testing.allocator.free(got);
    try expectSnapText(@src(), "4e2d,0,41", got);
}

test "harness renders tiny terminal without bounds errors" {
    var ui = try Ui.init(std.testing.allocator, 8, 2, "m", "prov-a");
    defer ui.deinit();

    var raw: [512]u8 = undefined;
    var out = TestBuf.init(raw[0..]);
    try ui.draw(&out);
    out.clear();
    try ui.draw(&out);
}

test "harness resize reallocates frame and renderer" {
    var ui = try Ui.init(std.testing.allocator, 40, 8, "m", "p");
    defer ui.deinit();

    var raw: [4096]u8 = undefined;
    var out = TestBuf.init(raw[0..]);
    try ui.draw(&out);

    try ui.resize(20, 4);

    out.clear();
    try ui.draw(&out);
    try std.testing.expect(out.view().len != 0);
}

test "PZZ live save alert queue displays the host restore shortcut in both layouts" {
    const alloc = std.testing.allocator;
    var ui = try Ui.init(alloc, 80, 24, "m", "p");
    defer ui.deinit();
    var draft = "draft".*;
    for ([_]bool{ false, true }) |regular| {
        ui.setPiMode(true);
        if (regular) ui.enableMainScreen();
        for ([_]hotkeys.Host{ .{ .os = .windows }, .{ .os = .wsl }, .{ .os = .posix } }) |host| {
            try ui.setQueueFor(&.{&draft}, &.{}, host);
            const expected = if (host.os == .posix) "Alt+Up to edit all queued messages" else "Alt+Q to edit all queued messages";
            try std.testing.expect(std.mem.indexOf(u8, ui.queue_text, expected) != null);
            try ui.setQueueFor(&.{ &draft, &draft, &draft }, &.{ &draft, &draft, &draft, &draft }, host);
            try std.testing.expectEqual(@as(usize, 6), ui.queueHeight());
            try std.testing.expectEqual(@as(usize, 5), std.mem.count(u8, ui.queue_text, "\n"));
            try std.testing.expect(std.mem.indexOf(u8, ui.queue_text, "Follow-up: draft\n+3 more queued\n") != null);
            try std.testing.expect(std.mem.endsWith(u8, ui.queue_text, expected));
        }
    }
}

test "PZZ live queue modes preserve the previous display on allocation failure" {
    for (0..8) |offset| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        var shrink = @import("../../core/no_grow.zig").NoGrow.init(failing.allocator());
        var ui: Ui = undefined;
        ui.alloc = shrink.allocator();
        ui.queue_text = try ui.alloc.dupe(u8, "old");
        failing.fail_index = failing.alloc_index + offset;
        var text = [_]u8{ 'n', 'e', 'w' };
        if (ui.setQueue(&.{&text}, &.{})) {
            defer ui.alloc.free(ui.queue_text);
            try std.testing.expect(std.mem.startsWith(u8, ui.queue_text, "Steering: new"));
            return;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            if (failing.freed_bytes == failing.allocated_bytes) return error.OldDisplayFreed;
            defer ui.alloc.free(ui.queue_text);
            try std.testing.expectEqualStrings("old", ui.queue_text);
        }
    }
    return error.MissingSuccess;
}

test "session-undo: resize allocation failure retains a usable frame" {
    for (0..2) |offset| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        {
            var ui = try Ui.init(failing.allocator(), 40, 8, "m", "p");
            defer ui.deinit();
            failing.fail_index = failing.alloc_index + offset;
            try std.testing.expectError(error.OutOfMemory, ui.resize(60, 12));
            try std.testing.expectEqual(@as(usize, 40), ui.frm.w);
            try std.testing.expectEqual(@as(usize, 8), ui.frm.h);
            failing.fail_index = std.math.maxInt(usize);
            var raw: [8192]u8 = undefined;
            var out = TestBuf.init(&raw);
            try ui.draw(&out);
            try std.testing.expect(out.view().len > 0);
        }
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

test "harness border shows compaction indicator" {
    var ui = try Ui.init(std.testing.allocator, 40, 8, "m", "p");
    defer ui.deinit();
    ui.panels.noteCompaction();

    var raw: [4096]u8 = undefined;
    var out = TestBuf.init(raw[0..]);
    try ui.draw(&out);

    const pos = findAsciiSeqInFrame(&ui.frm, "compaction");
    try std.testing.expect(pos != null);
    const cc = try ui.frm.cell(pos.?.x, pos.?.y);
    try std.testing.expect(frame.Color.eql(cc.style.fg, theme.get().accent));
}

test "harness onMouse scrolls transcript" {
    var ui = try Ui.init(std.testing.allocator, 20, 4, "m", "p");
    defer ui.deinit();

    try ui.onProvider(.{ .text = "line1" });
    try ui.tr.userText("line2");
    try ui.tr.userText("line3");
    try ui.tr.userText("line4");
    try ui.tr.userText("line5");
    var got: std.ArrayListUnmanaged(u8) = .empty;
    defer got.deinit(std.testing.allocator);
    try got.print(std.testing.allocator, "init={d}\n", .{ui.tr.scroll_off});

    ui.onMouse(.scroll_up);
    try got.print(std.testing.allocator, "up={d}\n", .{ui.tr.scroll_off});

    ui.onMouse(.scroll_down);
    try got.print(std.testing.allocator, "down={d}\n", .{ui.tr.scroll_off});

    // Extra scroll down doesn't underflow
    ui.onMouse(.scroll_down);
    try got.print(std.testing.allocator, "down2={d}", .{ui.tr.scroll_off});
    try expectSnapText(@src(), "init=0\nup=3\ndown=0\ndown2=0", got.items);
}

test "display preferences change fullscreen wheel distance and scrollbar geometry" {
    const a = std.testing.allocator;
    var ui = try Ui.init(a, 12, 4, "m", "p");
    defer ui.deinit();
    ui.setPiMode(true);
    const rect = transcript.Rect{ .x = 0, .y = 0, .w = 12, .h = 4 };
    ui.tr.pi_scrollbar = .always;
    try ui.tr.render(&ui.frm, rect);
    try std.testing.expectEqual(@as(u21, 0x2503), (try ui.frm.cell(11, 0)).cp);

    // A permanent bar reserves the last column even for short content.
    try ui.tr.documentText("abcdefghijkL");
    try ui.tr.render(&ui.frm, rect);
    try std.testing.expectEqual(@as(u21, 'L'), (try ui.frm.cell(0, 1)).cp);
    try std.testing.expectEqual(@as(u21, 0x2503), (try ui.frm.cell(11, 1)).cp);
    ui.tr.pi_scrollbar = .hidden;
    try ui.tr.render(&ui.frm, rect);
    try std.testing.expectEqual(@as(u21, 'L'), (try ui.frm.cell(11, 0)).cp);

    for (0..9) |_| try ui.tr.userText("entry");
    ui.wheel_scroll_lines = 5;
    ui.onMouse(.scroll_up);
    try std.testing.expectEqual(@as(usize, 5), ui.tr.scroll_off);
    try ui.tr.render(&ui.frm, rect);
    try std.testing.expect((try ui.frm.cell(11, 0)).cp != 0x2503);
    try std.testing.expect((try ui.frm.cell(11, 0)).cp != 0x2502);
    ui.wheel_scroll_lines = 1;
    ui.onMouse(.scroll_down);
    try std.testing.expectEqual(@as(usize, 4), ui.tr.scroll_off);
    ui.wheel_scroll_lines = null;
    ui.onMouse(.scroll_down);
    try std.testing.expectEqual(@as(usize, 1), ui.tr.scroll_off);
}

test "display preferences auto scrollbar schedules one expiry frame" {
    const a = std.testing.allocator;
    var ui = try Ui.init(a, 36, 12, "m", "p");
    defer ui.deinit();
    ui.setPiMode(true);
    for (0..15) |_| try ui.tr.userText("entry");
    try std.testing.expectEqual(@as(?u32, null), ui.tr.scrollbarRepaintIn(0));

    ui.onMouse(.scroll_up);
    _ = try ui.paint(false);
    const scrolled = ui.tr.scrollbar_ms;
    try std.testing.expectEqual(@as(?u32, 1), ui.tr.scrollbarRepaintIn(scrolled + 999));
    try std.testing.expectEqual(@as(?u32, 0), ui.tr.scrollbarRepaintIn(scrolled + 1000));

    // Advance the scrollbar's clock without waiting for wall time in the test.
    ui.tr.scrollbar_ms -= 1000;
    _ = try ui.paint(false);
    try std.testing.expectEqual(@as(?u32, null), ui.tr.scrollbarRepaintIn(scrolled + 1001));
    ui.onMouse(.scroll_up);
    _ = try ui.paint(false);
    try std.testing.expect(ui.tr.scrollbarRepaintIn(ui.tr.scrollbar_ms) != null);
    _ = try ui.paint(true);
    try std.testing.expectEqual(@as(?u32, null), ui.tr.scrollbarRepaintIn(scrolled));
}

test "display preferences reindent both finished and running shell output" {
    const a = std.testing.allocator;
    var tr = transcript.Transcript.init(a);
    defer tr.deinit();
    tr.pi = true;
    try tr.piBashStart("first", false, 0);
    try tr.piBashFinish("result", 0, false, null);
    try tr.piBashStart("second", false, 0);
    try std.testing.expect(std.mem.indexOf(u8, tr.blocks.items[0].text(), " $ first") != null);
    try tr.setOutputPad(0);
    try std.testing.expect(std.mem.indexOf(u8, tr.blocks.items[0].text(), " $ first") == null);
    try std.testing.expect(std.mem.indexOf(u8, tr.blocks.items[1].text(), " $ second") == null);
    try tr.setOutputPad(1);
    try std.testing.expect(std.mem.indexOf(u8, tr.blocks.items[0].text(), " $ first") != null);
    try std.testing.expect(std.mem.indexOf(u8, tr.blocks.items[1].text(), " $ second") != null);
}

test "harness submit resets scroll" {
    var ui = try Ui.init(std.testing.allocator, 20, 4, "m", "p");
    defer ui.deinit();

    ui.tr.scrollUp(10);
    _ = try ui.onKey(.{ .char = 'x' });
    _ = try ui.onKey(.{ .enter = {} });
    try std.testing.expectEqual(@as(usize, 0), ui.tr.scroll_off);
}

test "harness draw clamps streamed transcript viewport to visible rows" {
    var ui = try Ui.init(std.testing.allocator, 30, 8, "m", "p");
    defer ui.deinit();

    const table = try struct {
        fn make(alloc: std.mem.Allocator, n: usize) ![]u8 {
            var buf: std.ArrayListUnmanaged(u8) = .empty;
            errdefer buf.deinit(alloc);
            try buf.appendSlice(alloc, "| H1 | H2 |\n");
            try buf.appendSlice(alloc, "| --- | --- |\n");
            var i: usize = 0;
            while (i < n) : (i += 1) {
                try buf.print(alloc, "| r{d} | v{d} |\n", .{ i + 1, i + 1 });
            }
            return buf.toOwnedSlice(alloc);
        }
    }.make(std.testing.allocator, 70);
    defer std.testing.allocator.free(table);

    try ui.onProvider(.{ .text = table[0 .. table.len / 2] });
    try ui.onProvider(.{ .text = table[table.len / 2 ..] });

    var raw: [4096]u8 = undefined;
    var out = TestBuf.init(raw[0..]);
    try ui.draw(&out);

    try std.testing.expect(findAsciiSeqInFrame(&ui.frm, "streaming") != null);
    try std.testing.expect(findAsciiSeqInFrame(&ui.frm, "r62") != null);
    var y: usize = 0;
    while (y < 3) : (y += 1) {
        var has_ink = false;
        var x: usize = 0;
        while (x < ui.frm.w) : (x += 1) {
            const c = try ui.frm.cell(x, y);
            if (c.cp != ' ') {
                has_ink = true;
                break;
            }
        }
        try std.testing.expect(has_ink);
    }
}

test "harness resize to same size is noop" {
    var ui = try Ui.init(std.testing.allocator, 10, 5, "m", "p");
    defer ui.deinit();
    try ui.resize(10, 5);

    var raw: [1024]u8 = undefined;
    var out = TestBuf.init(raw[0..]);
    try ui.draw(&out);
    try std.testing.expect(out.view().len != 0);
}

test "wrapInfo single line" {
    const wi = wrapInfo("hello", 5, 20);
    const got = try std.fmt.allocPrint(std.testing.allocator, "rows={d}\nrow={d}\ncol={d}", .{ wi.rows, wi.cur_row, wi.cur_col });
    defer std.testing.allocator.free(got);
    try expectSnapText(@src(), "rows=1\nrow=0\ncol=5", got);
}

test "wrapInfo wraps at width" {
    // "abcde" with width 3 → wraps: "abc" + "de"
    const wi = wrapInfo("abcde", 4, 3);
    const got = try std.fmt.allocPrint(std.testing.allocator, "rows={d}\nrow={d}\ncol={d}", .{ wi.rows, wi.cur_row, wi.cur_col });
    defer std.testing.allocator.free(got);
    try expectSnapText(@src(), "rows=2\nrow=1\ncol=1", got);
}

test "wrapInfo with newline" {
    const wi = wrapInfo("ab\ncd", 4, 10);
    const got = try std.fmt.allocPrint(std.testing.allocator, "rows={d}\nrow={d}\ncol={d}", .{ wi.rows, wi.cur_row, wi.cur_col });
    defer std.testing.allocator.free(got);
    try expectSnapText(@src(), "rows=2\nrow=1\ncol=1", got);
}

test "wrapped editor cursor lands on the glyph after a soft break" {
    var ui = try Ui.init(std.testing.allocator, 8, 14, "m", "p");
    defer ui.deinit();

    // Seven text columns fit inside this editor. Test both an exact fill and a
    // wide glyph that wraps with one column still available on the first row.
    const Case = struct { text: []const u8, glyph: u21 };
    for ([_]Case{ .{ .text = "1234567Z", .glyph = 'Z' }, .{ .text = "123456\u{754c}", .glyph = 0x754c } }) |case| {
        try ui.ed.setText(case.text);
        _ = try ui.onKey(.left);
        const cursor = (try ui.paint(false)).cursor.?;
        const cell = try ui.frm.cell(cursor.col, cursor.row);
        try std.testing.expectEqual(@as(usize, 1), cursor.col);
        try std.testing.expectEqual(case.glyph, cell.cp);
        _ = try ui.onKey(.up);
        try std.testing.expectEqual(@as(usize, 0), ui.ed.cursor());
    }
    try ui.ed.setText("1234567");
    const end = (try ui.paint(false)).cursor.?;
    try std.testing.expectEqual(ui.frm.w - 1, end.col);
}

test "wrapRowCol maps target position" {
    // "abcde" width 3 → row0: "abc", row1: "de"
    const pos = wrapRowCol("abcde", 1, 0, 3);
    try std.testing.expectEqual(@as(usize, 3), pos); // byte 3 = 'd'
}

test "wrapUp and wrapDown navigate wrapped lines" {
    var ui = try Ui.init(std.testing.allocator, 6, 10, "m", "p");
    defer ui.deinit();

    // "abcdef" with width 5 (pad=1) → "abcde" + "f" → 2 rows
    try ui.ed.setText("abcdef");
    ui.ed.cur = 6; // end

    // wrapUp should move to first row
    try std.testing.expect(ui.wrapUp());
    try std.testing.expect(ui.ed.cur < 6);

    // wrapDown should move back
    try std.testing.expect(ui.wrapDown());

    // wrapDown at last row returns false (history)
    try std.testing.expect(!ui.wrapDown());
}

test "updatePreview shows file dropdown on @" {
    var ui = try Ui.init(std.testing.allocator, 40, 10, "m", "p");
    defer ui.deinit();

    // Type "@src/" — should trigger file completion
    try ui.ed.setText("@src/");
    try ui.updatePreview();
    try std.testing.expect(ui.picker != null);
    try std.testing.expect(ui.path_items != null);
    try std.testing.expect(ui.path_items.?.len > 0);
}

test "updatePreview clears on no @" {
    var ui = try Ui.init(std.testing.allocator, 40, 10, "m", "p");
    defer ui.deinit();

    try ui.ed.setText("hello");
    try ui.updatePreview();
    try std.testing.expect(ui.picker == null);
    try std.testing.expect(ui.path_items == null);
}

test "updatePreview slash overrides file mode" {
    var ui = try Ui.init(std.testing.allocator, 40, 10, "m", "p");
    defer ui.deinit();

    try ui.ed.setText("/help");
    try ui.updatePreview();
    try std.testing.expect(ui.picker != null);
    try std.testing.expect(ui.path_items == null); // not file mode
}

test "PZZ model route keeps an exact ID on its provider and still permits navigation" {
    var ui = try Ui.init(std.testing.allocator, 60, 10, "old", "acme");
    defer ui.deinit();
    const refs = [_][]const u8{ "other/m64", "acme/m64", "vendor/small", "acme/vendor/small" };
    ui.arg_src = &refs;

    try ui.ed.setText("/model m64");
    try ui.updatePreview();
    var cp = ui.picker orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("acme/m64", cp.selectedArg().?);
    cp.down();
    try std.testing.expectEqualStrings("other/m64", cp.selectedArg().?);

    try ui.ed.setText("/model other/m64");
    try ui.updatePreview();
    try std.testing.expectEqualStrings("other/m64", ui.picker.?.selectedArg().?);
    try ui.ed.setText("/model vendor/small");
    try ui.updatePreview();
    try std.testing.expectEqualStrings("acme/vendor/small", ui.picker.?.selectedArg().?);
}

test "updatePreview /model dropdown lists and narrows a models.json ref" {
    var ui = try Ui.init(std.testing.allocator, 60, 10, "m", "p");
    defer ui.deinit();
    const refs = [_][]const u8{ "claude-opus-4-6", "acme/acme-large" };
    ui.arg_src = &refs;

    try ui.ed.setText("/model acme/ac");
    try ui.updatePreview();
    const cp = ui.picker orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 1), cp.n);
    try std.testing.expectEqualStrings("acme/acme-large", cp.selectedArg().?);
}

test "updatePreview /model dropdown fuzzy-matches a models.json ref" {
    var ui = try Ui.init(std.testing.allocator, 60, 10, "m", "p");
    defer ui.deinit();
    const refs = [_][]const u8{ "claude-opus-4-6", "acme/acme-large" };
    ui.arg_src = &refs;

    // "acl" is no prefix of any ref; it is a subsequence of acme/acme-large only.
    try ui.ed.setText("/model acl");
    try ui.updatePreview();
    const cp = ui.picker orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 1), cp.n);
    try std.testing.expectEqualStrings("acme/acme-large", cp.selectedArg().?);
}

test "updatePreview narrows cached path completion prefix" {
    var ui = try Ui.init(std.testing.allocator, 40, 10, "m", "p");
    defer ui.deinit();

    try ui.ed.setText("@src/");
    try ui.updatePreview();
    try std.testing.expect(ui.path_items != null);
    const before_len = ui.path_items.?.len;
    try std.testing.expect(ui.path_prefix != null);
    const first = try std.testing.allocator.dupe(u8, ui.path_prefix.?);
    defer std.testing.allocator.free(first);

    try ui.ed.setText("@src/m");
    try ui.updatePreview();
    try std.testing.expect(ui.path_items != null);
    try std.testing.expect(ui.path_items.?.len <= before_len);
    try std.testing.expect(ui.path_prefix != null);
    const got = try std.fmt.allocPrint(std.testing.allocator, "first={s}\nsecond={s}", .{ first, ui.path_prefix.? });
    defer std.testing.allocator.free(got);
    try expectSnapText(@src(), "first=src/\nsecond=src/m", got);
}

test "lastWordStart finds word boundary" {
    try std.testing.expectEqual(@as(usize, 6), lastWordStart("hello @src/", 11));
    try std.testing.expectEqual(@as(usize, 0), lastWordStart("@src/", 5));
    try std.testing.expectEqual(@as(usize, 4), lastWordStart("foo @", 5));
}

test "PZZ prompt history privacy skips path lookup in login arguments and keeps provider completion" {
    var ui = try Ui.init(std.testing.allocator, 80, 16, "m", "p");
    defer ui.deinit();
    try ui.ed.setText("@src/");
    try ui.updatePreview();
    try std.testing.expect(ui.path_prefix != null);
    try ui.ed.setText(" \t/login fixture @src/");
    try ui.updatePreview();
    try std.testing.expect(ui.path_prefix == null);
    try std.testing.expect(ui.path_items == null);
    try std.testing.expect(ui.picker == null);

    ui.arg_src = &.{"fixture"};
    try ui.ed.setText("/login fi");
    try ui.updatePreview();
    const picker = ui.picker orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("fixture", picker.selectedArg().?);
}

test "PZZ prompt history privacy excludes login commands and keeps the previous prompt and echo" {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |pi| {
        var ui = try Ui.init(alloc, 80, 16, "m", "p");
        defer ui.deinit();
        ui.setPiMode(pi);
        try ui.ed.setText("ordinary prompt");
        _ = try ui.onKey(.enter);
        for ([_][]const u8{
            "/login",
            "/login fixture",
            "/login fixture synthetic-private-marker",
            " \t/login\tfixture\tcallback?code=synthetic-private-marker",
            "/ \tlogin fixture synthetic-private-marker",
            "\n/login fixture synthetic-private-marker\n1\n2\n3\n4\n5\n6\n7\n8\n9\n10",
        }) |line| {
            try ui.ed.paste(line);
            const dispatch = try ui.submitText(alloc, ui.editorText());
            defer alloc.free(dispatch);
            try std.testing.expect(std.mem.indexOf(u8, dispatch, "/") != null);
            if (std.mem.indexOf(u8, line, "synthetic-private-marker") != null)
                try std.testing.expect(std.mem.indexOf(u8, dispatch, "synthetic-private-marker") != null);
            if (pi and line[0] == '\n') try std.testing.expect(ui.ed.hasPastes());
            try std.testing.expectEqual(editor.Action.submit, try ui.onKey(.enter));
            try std.testing.expectEqual(@as(usize, 1), ui.ed.hist.items.len);
            try std.testing.expectEqual(@as(usize, 2), ui.tr.blocks.items.len);
            try std.testing.expectEqualStrings("/login [redacted]", ui.tr.blocks.items[1].buf.items);
            // Pi removes exactly one block after the local command returns.
            ui.tr.dropLastBlock();
            try std.testing.expectEqualStrings("ordinary prompt", ui.tr.blocks.items[0].buf.items);
            _ = try ui.onKey(.up);
            try std.testing.expectEqualStrings("ordinary prompt", ui.editorText());
            _ = try ui.onKey(.down);
            try std.testing.expectEqualStrings("", ui.editorText());
        }
        _ = try ui.onKey(.ctrl_r);
        try ui.ed.paste("SYNTHETIC-PRIVATE");
        _ = try ui.paint(false);
        try std.testing.expect(findAsciiSeqInFrame(&ui.frm, "No match") != null);
        _ = try ui.onKey(.esc);
        for ([_][]const u8{ "/login-help", "/logout fixture", "explain /login" }) |safe| {
            try ui.ed.setText(safe);
            _ = try ui.onKey(.enter);
            _ = try ui.onKey(.up);
            try std.testing.expectEqualStrings(safe, ui.editorText());
            ui.ed.clear();
        }
    }
}

test "PZZ prompt history privacy leaves no login in undo, redo, stash or yank" {
    var ui = try Ui.init(std.testing.allocator, 80, 16, "m", "p");
    defer ui.deinit();
    try ui.ed.pushHistory("safe");
    const line = "/login fixture synthetic-private-marker";
    try ui.ed.pushHistory(line);
    try std.testing.expectEqual(@as(usize, 1), ui.ed.hist.items.len);
    for ([_]editor.Key{ .enter, .ctrl_c }) |finish| {
        try ui.ed.setText(line);
        _ = try ui.onKey(.up);
        try std.testing.expectEqualStrings(line, ui.editorText());
        try std.testing.expectEqual(@as(usize, 0), ui.ed.stash.items.len);
        _ = try ui.onKey(.ctrl_w);
        try ui.ed.setText(line);
        _ = try ui.onKey(.backspace);
        _ = try ui.onKey(.ctrl_z);
        _ = try ui.onKey(finish);
        for ([_]editor.Key{ .ctrl_z, .ctrl_shift_z, .ctrl_y, .down }) |key| {
            _ = try ui.onKey(key);
            try std.testing.expectEqualStrings("", ui.editorText());
        }
        _ = try ui.onKey(.up);
        try std.testing.expectEqualStrings("safe", ui.editorText());
        _ = try ui.onKey(.down);
        try std.testing.expectEqualStrings("", ui.editorText());
    }
    ui.setPiMode(true);
    try ui.ed.setText("/lo");
    try ui.ed.paste("gin fixture synthetic-private-marker\n1\n2\n3\n4\n5\n6\n7\n8\n9\n10");
    try std.testing.expect(ui.ed.hasPastes());
    _ = try ui.onKey(.up);
    try std.testing.expectEqual(@as(usize, 0), ui.ed.stash.items.len);
    _ = try ui.onKey(.enter);
    try std.testing.expectEqual(@as(usize, 1), ui.ed.hist.items.len);
    try std.testing.expectEqualStrings("/login [redacted]", ui.tr.blocks.items[ui.tr.blocks.items.len - 1].buf.items);
    try ui.ed.setText(line);
    _ = try ui.onKey(.ctrl_u);
    _ = try ui.onKey(.ctrl_z);
    _ = try ui.onKey(.ctrl_y);
    try std.testing.expectEqualStrings("", ui.editorText());
}

test "PZZ prompt history searches in both directions and loads a match without submitting" {
    for ([_]bool{ false, true }) |regular| {
        var ui = try Ui.init(std.testing.allocator, 80, 20, "m", "p");
        defer ui.deinit();
        if (regular) ui.enableMainScreen();
        try ui.ed.pushHistory("first\nAlpha older");
        try ui.ed.pushHistory("unrelated");
        try ui.ed.pushHistory("alpha recent");
        try ui.ed.setText("draft\nsecond line");
        const blocks = ui.tr.blocks.items.len;

        var raw: [32768]u8 = undefined;
        var out = TestBuf.init(&raw);
        _ = try ui.onKey(.ctrl_r);
        for ("ALp") |ch| _ = try ui.onKey(.{ .char = ch });
        try ui.draw(&out);
        try std.testing.expect(findAsciiSeqInFrame(&ui.frm, "History") != null);
        try std.testing.expect(findAsciiSeqInFrame(&ui.frm, "ALp") != null);
        try std.testing.expect(findAsciiSeqInFrame(&ui.frm, "alpha recent") != null);
        try std.testing.expect(findAsciiSeqInFrame(&ui.frm, "second line") == null);

        _ = try ui.onKey(.ctrl_r);
        out.clear();
        try ui.draw(&out);
        try std.testing.expect(findAsciiSeqInFrame(&ui.frm, "Alpha older") != null);
        _ = try ui.onKey(.down);
        out.clear();
        try ui.draw(&out);
        try std.testing.expect(findAsciiSeqInFrame(&ui.frm, "alpha recent") != null);
        _ = try ui.onKey(.up);
        try std.testing.expectEqual(editor.Action.none, try ui.onKey(.enter));
        try std.testing.expectEqualStrings("first\nAlpha older", ui.editorText());
        try std.testing.expectEqual(ui.editorText().len, ui.ed.cursor());
        try std.testing.expectEqual(@as(usize, 3), ui.ed.hist.items.len);
        try std.testing.expectEqual(blocks, ui.tr.blocks.items.len);
        _ = try ui.onKey(.{ .char = '!' });
        try std.testing.expectEqualStrings("first\nAlpha older!", ui.editorText());
    }
}

test "PZZ prompt history cancels a miss without losing the cursor, paste or completion" {
    const alloc = std.testing.allocator;
    var ui = try Ui.init(alloc, 80, 20, "m", "p");
    defer ui.deinit();
    ui.setPiMode(true);
    const pasted = "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11";
    try ui.ed.paste(pasted);
    try ui.ed.insertSlice(" end");
    _ = try ui.onKey(.left);
    const cursor = ui.ed.cursor();
    try ui.ed.pushHistory("last message");
    _ = try ui.onKey(.ctrl_r);
    _ = try ui.onKey(.{ .char = '中' });
    var raw: [32768]u8 = undefined;
    var out = TestBuf.init(&raw);
    try ui.draw(&out);
    try std.testing.expect(findAsciiSeqInFrame(&ui.frm, "No match") != null);
    for ([_]editor.Key{ .enter, .alt_enter, .ctrl_q }) |key|
        try std.testing.expectEqual(editor.Action.none, try ui.onKey(key));
    _ = try ui.onKey(.backspace);
    out.clear();
    try ui.draw(&out);
    try std.testing.expect(findAsciiSeqInFrame(&ui.frm, "last message") != null);
    try std.testing.expectEqual(editor.Action.none, try ui.onKey(.esc));
    try std.testing.expectEqual(cursor, ui.ed.cursor());
    const expanded = try ui.submitText(alloc, ui.editorText());
    defer alloc.free(expanded);
    try std.testing.expectEqualStrings(pasted ++ " end", expanded);

    try ui.ed.setText("/hel");
    try ui.updatePreview();
    try std.testing.expect(ui.picker != null);
    _ = try ui.onKey(.ctrl_r);
    try ui.updatePreview();
    try std.testing.expect(ui.picker == null);
    _ = try ui.onKey(.esc);
    try ui.updatePreview();
    try std.testing.expect(ui.picker != null);
    try std.testing.expectEqualStrings("/hel", ui.editorText());
}

test "PZZ prompt history protects a draft from allocation failure and malformed input" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    var ed = editor.Editor.initComposer(failing.allocator());
    defer ed.deinit();
    const long: [4096]u8 = @splat('X');
    try ed.setText("keep");
    _ = try ed.apply(.left);
    try std.testing.expectError(error.InvalidUtf8, ed.pushHistory("\xff"));
    try ed.pushHistory(&long);
    failing.fail_index = failing.alloc_index;
    // Query editing and cycling allocate nothing. Accepting this entry must
    // grow the editor, and a failed growth must leave Escape usable.
    _ = try ed.apply(.ctrl_r);
    try ed.paste("xx");
    try std.testing.expectError(error.InvalidUtf8, ed.paste("\xc3"));
    _ = try ed.apply(.ctrl_r);
    try std.testing.expectError(error.OutOfMemory, ed.apply(.enter));
    try std.testing.expect(ed.searchingHistory());
    _ = try ed.apply(.esc);
    try std.testing.expectEqualStrings("keep", ed.text());
    try std.testing.expectEqual(@as(usize, 3), ed.cursor());
}

test "PZZ prompt history clips around a deep hit and refuses an oversized query" {
    var ui = try Ui.init(std.testing.allocator, 34, 12, "m", "p");
    defer ui.deinit();
    var entry: [1024]u8 = @splat('a');
    const tail = "aab needle中";
    @memcpy(entry[entry.len - tail.len ..], tail);
    try ui.ed.pushHistory(&entry);
    try ui.ed.setText("keep");
    _ = try ui.onKey(.ctrl_r);
    try ui.ed.paste("aaab NEEDLE");
    _ = try ui.paint(false);
    const hit = findAsciiSeqInFrame(&ui.frm, "aab needle") orelse return error.MissingMatch;
    try std.testing.expect((try ui.frm.cell(hit.x, hit.y)).style.bold);
    _ = try ui.onKey(.ctrl_u);
    try ui.ed.paste(entry[0..511]);
    _ = try ui.onKey(.{ .char = '中' });
    _ = try ui.paint(false);
    try std.testing.expect(findAsciiSeqInFrame(&ui.frm, "Query too long") != null);
    _ = try ui.onKey(.enter);
    try std.testing.expect(ui.ed.searchingHistory());
    try std.testing.expectEqualStrings("keep", ui.editorText());
    _ = try ui.onKey(.backspace);
    _ = try ui.onKey(.enter);
    try std.testing.expectEqualStrings(&entry, ui.editorText());
}

test "PZZ prompt history keeps the cursor on the query through resizes and removes a full grapheme" {
    var ui = try Ui.init(std.testing.allocator, 80, 16, "m", "p");
    defer ui.deinit();
    ui.enableMainScreen();
    try ui.ed.pushHistory("result 中");
    _ = try ui.onKey(.ctrl_r);
    try ui.ed.paste("中e\u{301}");
    for ([_]usize{ 80, 44, 21, 12, 9, 44 }) |width| {
        try ui.resize(width, 5);
        const info = try ui.paint(true);
        const cursor = info.cursor orelse return error.MissingSearchCursor;
        try std.testing.expect(cursor.col < width and cursor.row < ui.frm.h);
        try std.testing.expect((try ui.frm.cell(cursor.col, cursor.row)).style.inverse);
        if (width >= 44) {
            try std.testing.expect(findAsciiSeqX(&ui.frm, cursor.row, "History") != null);
            try std.testing.expect(findAsciiSeqX(&ui.frm, cursor.row, "No match") != null);
        }
    }
    _ = try ui.onKey(.backspace);
    try ui.resize(80, 16);
    const cursor = (try ui.paint(true)).cursor orelse return error.MissingSearchCursor;
    try std.testing.expectEqual(@as(usize, 1 + "History  ".len + 2), cursor.col);
    try std.testing.expect(findAsciiSeqX(&ui.frm, cursor.row + 1, "result") != null);
    _ = try ui.onKey(.enter);
    try std.testing.expectEqualStrings("result 中", ui.editorText());
}

test "PZZ prompt history leaves standalone answer fields usable after Ctrl+R" {
    // The ask dialog's custom answer is a plain Editor without a search UI.
    var answer = editor.Editor.init(std.testing.allocator);
    defer answer.deinit();
    try answer.setText("yes");
    _ = try answer.apply(.ctrl_r);
    _ = try answer.apply(.{ .char = '!' });
    try std.testing.expectEqualStrings("yes!", answer.text());
    try std.testing.expectEqual(editor.Action.submit, try answer.apply(.enter));
}

test "PZZ prompt history with no prompts leaves the draft and control keys usable" {
    var ui = try Ui.init(std.testing.allocator, 44, 10, "m", "p");
    defer ui.deinit();
    _ = try ui.onKey(.ctrl_r);
    _ = try ui.paint(false);
    try std.testing.expect(findAsciiSeqInFrame(&ui.frm, "No prompt history") != null);
    for ([_]editor.Key{ .left, .up, .down, .enter, .ctrl_r, .tab, .ctrl_q }) |key|
        try std.testing.expectEqual(editor.Action.none, try ui.onKey(key));
    _ = try ui.onKey(.ctrl_c);
    try std.testing.expect(!ui.ed.searchingHistory());
    try std.testing.expectEqual(editor.Action.command_center, try ui.onKey(.left));
    _ = try ui.onKey(.ctrl_r);
    _ = try ui.onKey(.ctrl_d);
    try std.testing.expectEqual(editor.Action.cancel, try ui.onKey(.ctrl_d));
}

test "PZZ paste transaction refuses invalid UTF-8 before creating a marker or undo entry" {
    var ui = try Ui.init(std.testing.allocator, 80, 16, "m", "p");
    defer ui.deinit();
    ui.setPiMode(true);
    try ui.ed.setText("safe");
    _ = try ui.onKey(.left);
    var invalid: [1024]u8 = @splat('a');
    invalid[invalid.len - 1] = 0xff;
    try std.testing.expectError(error.InvalidUtf8, ui.ed.paste(&invalid));
    // Stripping a control must not make malformed input valid.
    try std.testing.expectError(error.InvalidUtf8, ui.ed.paste("\xc3\x01\xa9"));
    try std.testing.expectEqualStrings("safe", ui.editorText());
    try std.testing.expectEqual(@as(usize, 3), ui.ed.cursor());
    try std.testing.expectEqual(@as(usize, 0), ui.ed.undo_stack.items.len);
    try std.testing.expect(!ui.ed.hasPastes());
    try std.testing.expectEqual(editor.Action.submit, try ui.onKey(.enter));
}

test "PZZ paste transaction owns no dangling marker when the editor cannot grow" {
    const lines = "a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk";
    for (0..64) |index| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
        var ed = editor.Editor.initComposer(failing.allocator());
        ed.pi_markers = true;
        try ed.setText("safe");
        _ = try ed.apply(.left);
        failing.fail_index = failing.alloc_index + index;
        ed.paste(lines) catch |err| {
            if (err != error.OutOfMemory) return err;
            // Inspect ownership before deinit. A stale marker refers to a
            // freed paste and must not be dereferenced by the test itself.
            try std.testing.expect(!ed.hasPastes());
            try std.testing.expectEqualStrings("safe", ed.text());
            try std.testing.expectEqual(@as(usize, 3), ed.cursor());
            try std.testing.expectEqual(@as(usize, 0), ed.undo_stack.items.len);
            ed.deinit();
            continue;
        };
        defer ed.deinit();
        try std.testing.expectEqualStrings("saf[paste #1 +11 lines]e", ed.text());
        try std.testing.expectEqual(@as(usize, 1), ed.undo_stack.items.len);
        const expanded = try ed.expandPastes(std.testing.allocator, ed.text());
        defer std.testing.allocator.free(expanded);
        try std.testing.expectEqualStrings("saf" ++ lines ++ "e", expanded);
        return;
    }
    return error.NoSuccessfulPaste;
}

test "ux08 submit: the transcript and the history carry the paste, not the marker" {
    var ui = try Ui.init(std.testing.allocator, 80, 24, "m", "p");
    defer ui.deinit();
    ui.setPiMode(true);

    var lbuf: [512]u8 = undefined;
    var w = std.Io.Writer.fixed(&lbuf);
    for (0..30) |i| {
        if (i != 0) try w.writeByte('\n');
        try w.print("line{d:0>2}", .{i + 1});
    }
    const thirty = w.buffered();

    // The editor shows pi's marker, and the paste is on screen as one unit.
    try ui.ed.paste(thirty);
    try std.testing.expectEqualStrings("[paste #1 +30 lines]", ui.editorText());
    var raw: [8192]u8 = undefined;
    var out = TestBuf.init(raw[0..]);
    try ui.draw(&out);
    try std.testing.expect(findAsciiSeqInFrame(&ui.frm, "[paste #1 +30 lines]") != null);

    // What the turn sends is the pasted text, not the marker.
    const prompt = try ui.submitText(std.testing.allocator, ui.editorText());
    defer std.testing.allocator.free(prompt);
    try std.testing.expectEqualStrings(thirty, prompt);

    // Enter submits: the transcript and the history keep the pasted text.
    try std.testing.expect((try ui.onKey(.{ .enter = {} })) == .submit);
    try std.testing.expectEqualStrings("", ui.editorText());
    try std.testing.expect(!ui.ed.hasPastes());
    var user_blocks: usize = 0;
    for (ui.tr.blocks.items) |block| {
        if (block.kind != .user) continue;
        user_blocks += 1;
        try std.testing.expectEqualStrings(thirty, block.buf.items);
    }
    try std.testing.expectEqual(@as(usize, 1), user_blocks);
    try std.testing.expectEqualStrings(thirty, ui.ed.hist.items[ui.ed.hist.items.len - 1]);
}

/// True when `bytes` contains an absolute cursor address (`ESC[r;cH`). The
/// regular-mode renderer must never emit one.
fn hasCup(bytes: []const u8) bool {
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, bytes, i, "\x1b[")) |at| {
        var j = at + 2;
        var semi = false;
        while (j < bytes.len and (std.ascii.isDigit(bytes[j]) or bytes[j] == ';')) : (j += 1) {
            if (bytes[j] == ';') semi = true;
        }
        if (semi and j < bytes.len and bytes[j] == 'H') return true;
        i = at + 2;
    }
    return false;
}

test "IR3 keys: PageUp in regular mode moves the editor cursor and never scrolls the transcript" {
    // Pi's `pageScroll` (editor.js:1643-1654): the page is
    // `max(5, floor(terminalRows * 0.3))` visual lines and the editor cursor
    // moves by one page, clamped to the buffer. It never touches a
    // transcript, because in regular mode there is no transcript viewport.
    const alloc = std.testing.allocator;
    const text = "l00\nl01\nl02\nl03\nl04\nl05\nl06\nl07\nl08\nl09\nl10\nl11";
    // 20 rows -> page = max(5, 20 * 3 / 10) = 6 visual lines. The text fits
    // one visual row per line at this width, so the cursor row is the line.
    const page: usize = 6;

    var ui = try Ui.initFull(alloc, 40, 20, "m", "p", "/tmp", "main", "dark");
    defer ui.deinit();
    ui.setPiMode(true);
    ui.enableMainScreen();
    try ui.ed.setText(text);
    try std.testing.expectEqual(@as(usize, 11), cursorRow(ui.ed.text(), ui.ed.cursor()));

    // PageUp pages the editor cursor up and does not scroll the transcript.
    try std.testing.expectEqual(editor.Action.none, try ui.onKey(.page_up));
    try std.testing.expectEqual(@as(usize, 11 - page), cursorRow(ui.ed.text(), ui.ed.cursor()));
    try std.testing.expectEqual(@as(usize, 0), ui.tr.scroll_off);

    // PageDown comes back down, clamped at the last line.
    try std.testing.expectEqual(editor.Action.none, try ui.onKey(.page_down));
    try std.testing.expectEqual(@as(usize, 11), cursorRow(ui.ed.text(), ui.ed.cursor()));
    try std.testing.expectEqual(@as(usize, 0), ui.tr.scroll_off);

    // Paging past the top stops at the first line.
    try std.testing.expectEqual(editor.Action.none, try ui.onKey(.page_up));
    try std.testing.expectEqual(editor.Action.none, try ui.onKey(.page_up));
    try std.testing.expectEqual(@as(usize, 0), cursorRow(ui.ed.text(), ui.ed.cursor()));
    try std.testing.expectEqual(@as(usize, 0), ui.tr.scroll_off);

    // Ctrl+Home / Ctrl+End still reach the editor as the transcript actions
    // pz keeps for the fullscreen viewport; the runtime drops those actions
    // in regular mode, where they scroll nothing and print nothing.
    try std.testing.expectEqual(editor.Action.scroll_top, try ui.onKey(.ctrl_home));
    try std.testing.expectEqual(editor.Action.scroll_end, try ui.onKey(.ctrl_end));

    // The wheel is not a scroll either: it leaves the transcript alone and a
    // draw after it writes no document bytes (only the cursor's own column
    // and visibility are re-stated, as Pi does on every frame).
    var raw: [65536]u8 = undefined;
    var out = TestBuf.init(raw[0..]);
    try ui.draw(&out); // the first frame
    out.clear();
    try ui.draw(&out); // settled: nothing in the document to write
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, out.view(), "\r\n"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, out.view(), "\x1b[2K"));
    const redraws_before = ui.main.?.full_redraws;
    ui.onMouse(.scroll_up);
    ui.onMouse(.scroll_down);
    try std.testing.expectEqual(@as(usize, 0), ui.tr.scroll_off);
    out.clear();
    try ui.draw(&out);
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, out.view(), "\r\n"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, out.view(), "\x1b[2K"));
    try std.testing.expectEqual(redraws_before, ui.main.?.full_redraws);

    // Fullscreen and native pz are unchanged: PageUp is the transcript's
    // scroll action, the editor cursor stays where it was, and the wheel
    // scrolls the transcript.
    var full = try Ui.initFull(alloc, 40, 20, "m", "p", "/tmp", "main", "dark");
    defer full.deinit();
    try full.ed.setText(text);
    const before = full.ed.cursor();
    try std.testing.expectEqual(editor.Action.scroll_up, try full.onKey(.page_up));
    try std.testing.expectEqual(before, full.ed.cursor());
    full.onMouse(.scroll_up);
    try std.testing.expectEqual(@as(usize, 3), full.tr.scroll_off);
}

/// The zero-based line the editor cursor sits on.
fn cursorRow(text: []const u8, cur: usize) usize {
    return std.mem.count(u8, text[0..cur], "\n");
}

test "IR1 harness: drawMain keeps 60 transcript rows in scrollback, editor border and footer are the last rows" {
    const alloc = std.testing.allocator;
    var ui = try Ui.initFull(alloc, 40, 12, "m", "p", "/tmp", "main", "dark");
    defer ui.deinit();
    ui.setPiMode(true);
    ui.enableMainScreen();
    for (0..60) |i| {
        var buf: [24]u8 = undefined;
        try ui.tr.infoText(try std.fmt.bufPrint(&buf, "line {d}", .{i}));
    }

    var raw: [65536]u8 = undefined;
    var out = TestBuf.init(raw[0..]);
    try ui.draw(&out);
    const bytes = out.view();
    // Regular mode: relative moves only, and the first frame never clears.
    try std.testing.expect(!hasCup(bytes));
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\x1b[2J") == null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\x1b[?1049") == null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\x1b[?1000") == null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\x1b[?1006") == null);

    var vs = try vscreen_mod.VScreen.init(alloc, 40, 12);
    defer vs.deinit();
    vs.feed(bytes);
    const doc = try vs.docText(alloc);
    defer alloc.free(doc);

    // The whole conversation is in the document, each line once, in order.
    var at: usize = 0;
    var last_at: usize = 0;
    for (0..60) |i| {
        var buf: [24]u8 = undefined;
        const needle = try std.fmt.bufPrint(&buf, "line {d}", .{i});
        const found = std.mem.indexOfPos(u8, doc, at, needle) orelse {
            std.debug.print("IR1: '{s}' missing from the document:\n{s}\n", .{ needle, doc });
            return error.TestUnexpectedResult;
        };
        at = found + needle.len;
        last_at = found;
    }
    // 60 lines do not fit in 12 rows: the oldest ones are in the scrollback.
    try std.testing.expect(vs.scrollback.items.len > 40);
    try std.testing.expect(std.mem.indexOf(u8, doc, "line 0") != null);
    // The chat is above the editor block: the last rows are the border, the
    // footer with its cost and model, never chat text.
    const tail_from = std.mem.lastIndexOfScalar(u8, doc, '\n') orelse 0;
    try std.testing.expect(std.mem.indexOf(u8, doc[tail_from..], "0.0%") != null);
    try std.testing.expect(last_at < doc.len - 200);
    try std.testing.expect(std.mem.indexOf(u8, doc[last_at..], "──") != null);
}

test "IR1 harness: fullscreen initial frame and editor update" {
    // Pin both wire frames, including the editor cursor inside each synchronized update.
    const alloc = std.testing.allocator;
    var ui = try Ui.initFull(alloc, 20, 8, "m", "p", "/tmp", "main", "dark");
    defer ui.deinit();
    ui.setPiMode(true);
    try ui.tr.userText("hello");

    var raw: [16384]u8 = undefined;
    var out = TestBuf.init(raw[0..]);
    try ui.draw(&out);
    try std.testing.expectEqual(@as(u64, 0xdc20474df1cb7d76), std.hash.Wyhash.hash(0, out.view()));

    // The same frame seen by a terminal, so a failure says what moved.
    var vs = try vscreen_mod.VScreen.init(alloc, 20, 8);
    defer vs.deinit();
    vs.feed(out.view());
    const doc1 = try vs.docText(alloc);
    defer alloc.free(doc1);
    try std.testing.expect(std.mem.indexOf(u8, doc1, " hello") != null);
    try std.testing.expect(std.mem.indexOf(u8, doc1, "/tmp \xe2\x80\xa2 main") != null);
    try std.testing.expect(std.mem.endsWith(u8, doc1, "m"));

    // Second frame: the differential path with an editor change.
    out.clear();
    try ui.ed.buf.appendSlice(ui.ed.alloc, "abc");
    ui.ed.cur = 3;
    try ui.draw(&out);
    try std.testing.expectEqual(@as(u64, 0xb5b0eeba98f20c89), std.hash.Wyhash.hash(0, out.view()));

    vs.feed(out.view());
    const doc = try vs.docText(alloc);
    defer alloc.free(doc);
    try std.testing.expect(std.mem.indexOf(u8, doc, " abc") != null);
    try std.testing.expect(std.mem.indexOf(u8, doc, " hello") != null);
}

// ── IR-4: selectors, the slash menu and the plan/queue widgets are part of the
// document, in the editor's slot ──────────────────────────────────────────
//
// Pi's interactive mode replaces the editor *component* with a selector
// (`showSelector`, `im:3979-4000`: `editorContainer.clear()` then
// `addChild(selector)`), appends the slash menu after the editor's bottom
// border (`edit:474-486`), and keeps the widget containers above the editor
// (`im:691-704`). Nothing is composited over the chat. These tests read the
// document back the way the terminal would.

/// P-5: draw the top border of an overlay that just opened in the accent
/// role. Only the box-drawing cells of the row change colour: a box's title
/// keeps its own, and a panel's rule becomes one accent line.
fn flashOverlayTop(frm: *frame.Frame, y: usize) void {
    if (y >= frm.h) return;
    const t = theme.get();
    var x: usize = 0;
    while (x < frm.w) : (x += 1) {
        const cell = &frm.cells[y * frm.w + x];
        if (!isOverlayBorderCp(cell.cp)) continue;
        cell.style = t.applyFg(cell.style, .accent);
    }
}

/// The `n`th line of a `docText` document.
fn docLine(doc: []const u8, n: usize) ?[]const u8 {
    var it = std.mem.splitScalar(u8, doc, '\n');
    var i: usize = 0;
    while (it.next()) |line| : (i += 1) {
        if (i == n) return line;
    }
    return null;
}

/// How many lines a `docText` document has.
fn docLines(doc: []const u8) usize {
    if (doc.len == 0) return 0;
    return std.mem.count(u8, doc, "\n") + 1;
}

/// The index of the first line that contains `needle`.
fn lineContaining(doc: []const u8, needle: []const u8) ?usize {
    var it = std.mem.splitScalar(u8, doc, '\n');
    var i: usize = 0;
    while (it.next()) |line| : (i += 1) {
        if (std.mem.indexOf(u8, line, needle) != null) return i;
    }
    return null;
}

/// True when the whole line is the editor box's rule (`─`). Pi's editor draws
/// one above and one below the editor; a selector's box has corners and a
/// title, so neither of its borders is a rule.
fn isRuleLine(line: []const u8) bool {
    if (line.len == 0) return false;
    var view = std.unicode.Utf8View.init(line) catch return false;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp != 0x2500) return false;
    }
    return true;
}

/// The index of the last rule line of the document, if any.
fn lastRuleLine(doc: []const u8) ?usize {
    var found: ?usize = null;
    var it = std.mem.splitScalar(u8, doc, '\n');
    var i: usize = 0;
    while (it.next()) |line| : (i += 1) {
        if (isRuleLine(line)) found = i;
    }
    return found;
}

/// The index of the first rule line at or after `from`.
fn ruleLineFrom(doc: []const u8, from: usize) ?usize {
    var it = std.mem.splitScalar(u8, doc, '\n');
    var i: usize = 0;
    while (it.next()) |line| : (i += 1) {
        if (i < from) continue;
        if (isRuleLine(line)) return i;
    }
    return null;
}

test "IR4 drawMain: the session picker and pi's settings list open in the editor slot" {
    const alloc = std.testing.allocator;
    var ui = try Ui.initFull(alloc, 60, 16, "m", "p", "/tmp", "main", "dark");
    defer ui.deinit();
    ui.setPiMode(true);
    ui.enableMainScreen();
    for (0..16) |i| {
        var buf: [24]u8 = undefined;
        try ui.tr.infoText(try std.fmt.bufPrint(&buf, "chat line {d}", .{i}));
    }

    var vs = try vscreen_mod.VScreen.init(alloc, 60, 16);
    defer vs.deinit();
    var raw: [65536]u8 = undefined;
    var out = TestBuf.init(raw[0..]);
    try ui.draw(&out);
    vs.feed(out.view());
    const editor_doc = try vs.docText(alloc);
    defer alloc.free(editor_doc);
    try std.testing.expect(lastRuleLine(editor_doc) != null);

    // The session picker: pi's search line and pi's columns, in the slot the
    // editor had. `initSession` is what `/resume` opens.
    const rows = try alloc.alloc(overlay_mod.Overlay.SessionRow, 2);
    rows[0] = .{ .sid = try alloc.dupe(u8, "s1"), .title = try alloc.dupe(u8, "first session"), .time = try alloc.dupe(u8, "2m"), .tokens = try alloc.dupe(u8, "1.2k"), .msgs = 3 };
    rows[1] = .{ .sid = try alloc.dupe(u8, "s2"), .title = try alloc.dupe(u8, "second session"), .time = try alloc.dupe(u8, "1h"), .tokens = try alloc.dupe(u8, "18k"), .msgs = 12 };
    ui.ov = overlay_mod.Overlay.initSession(rows, "Resume Session");
    out.clear();
    try ui.draw(&out);
    try std.testing.expect(!hasCup(out.view()));
    vs.feed(out.view());
    const picker = try vs.docText(alloc);
    defer alloc.free(picker);
    try std.testing.expect(lineContaining(picker, "Resume Session") != null);
    try std.testing.expect(lineContaining(picker, "first session") != null);
    try std.testing.expect(lastRuleLine(picker) == null);
    try std.testing.expect(std.mem.indexOf(u8, docLine(picker, docLines(picker) - 1).?, "0.0%") != null);

    // Pi's settings list: the same slot, with its search line, the labels of
    // pi's settings and the description of the selected one.
    if (ui.ov) |*ov| {
        ov.deinit(alloc);
        ui.ov = null;
    }
    const setting_rows = try alloc.alloc(overlay_mod.SettingRow, 2);
    setting_rows[0] = .{ .id = "autocompact", .label = "Auto-compact", .description = "Compact when the context fills", .value = try alloc.dupe(u8, "on") };
    setting_rows[1] = .{ .id = "tui-mode", .label = "TUI mode", .description = "inline or fullscreen", .value = try alloc.dupe(u8, "inline") };
    ui.ov = overlay_mod.Overlay.initSettings(setting_rows, "Settings");
    ui.ov.?.hint = "Type to search \u{00B7} Enter/Space to change \u{00B7} Esc to cancel";
    out.clear();
    try ui.draw(&out);
    try std.testing.expect(!hasCup(out.view()));
    vs.feed(out.view());
    const settings = try vs.docText(alloc);
    defer alloc.free(settings);
    try std.testing.expect(lineContaining(settings, "Settings") != null);
    try std.testing.expect(lineContaining(settings, "Auto-compact") != null);
    try std.testing.expect(lineContaining(settings, "Compact when the context fills") != null);
    try std.testing.expect(lastRuleLine(settings) == null);
    try std.testing.expect(std.mem.indexOf(u8, docLine(settings, docLines(settings) - 1).?, "0.0%") != null);

    // The conversation is above all of them, unchanged.
    var n: usize = 0;
    while (n < 16) : (n += 1) {
        try std.testing.expectEqualStrings(docLine(editor_doc, n).?, docLine(picker, n).?);
        try std.testing.expectEqualStrings(docLine(editor_doc, n).?, docLine(settings, n).?);
    }
}

test "IR4 drawMain: /model selector replaces the editor rows and the footer stays last" {
    const alloc = std.testing.allocator;
    var ui = try Ui.initFull(alloc, 40, 12, "m", "p", "/tmp", "main", "dark");
    defer ui.deinit();
    ui.setPiMode(true);
    ui.enableMainScreen();
    for (0..40) |i| {
        var buf: [24]u8 = undefined;
        try ui.tr.infoText(try std.fmt.bufPrint(&buf, "chat line {d}", .{i}));
    }
    // The editor's own text: it must leave the document with the editor.
    try ui.ed.setText("DRAFT");

    var vs = try vscreen_mod.VScreen.init(alloc, 40, 12);
    defer vs.deinit();
    var raw: [65536]u8 = undefined;
    var out = TestBuf.init(raw[0..]);
    try ui.draw(&out);
    // The editor frame: no absolute cursor addressing, no clear (plan §4.6),
    // and the hardware cursor moved onto the editor's cursor cell — hidden, with
    // the cell itself drawn in reverse video (IR-5, D2).
    try std.testing.expect(!hasCup(out.view()));
    try std.testing.expect(std.mem.indexOf(u8, out.view(), "\x1b[2J") == null);
    try std.testing.expect(std.mem.endsWith(u8, out.view(), "\x1b[?25l"));
    vs.feed(out.view());
    const before = try vs.docText(alloc);
    defer alloc.free(before);
    try std.testing.expect(std.mem.indexOf(u8, before, "DRAFT") != null);
    try std.testing.expect(lastRuleLine(before) != null);

    // Pi's `showSelector`: the editor container is cleared and the selector
    // takes its place.
    const models = [_][]const u8{ "alpha", "beta", "gamma" };
    ui.ov = overlay_mod.Overlay.init(&models, 0);
    out.clear();
    try ui.draw(&out);
    try std.testing.expect(!hasCup(out.view()));
    try std.testing.expect(std.mem.indexOf(u8, out.view(), "\x1b[2J") == null);
    // Nothing owns the document's cursor while the selector is open: the
    // hardware cursor is hidden (`cursor = null`).
    try std.testing.expect(std.mem.endsWith(u8, out.view(), "\x1b[?25l"));
    vs.feed(out.view());
    const open = try vs.docText(alloc);
    defer alloc.free(open);

    // The selector sits in the editor's slot, above the footer, and the
    // footer is still the last thing in the document.
    const sel_at = lineContaining(open, "Select Model") orelse return error.TestUnexpectedResult;
    const last = docLines(open) - 1;
    try std.testing.expect(sel_at + 1 < last);
    try std.testing.expect(std.mem.indexOf(u8, docLine(open, last).?, "0.0%") != null);
    // The editor's rows are gone: no rule line and no editor text is left
    // anywhere in the document.
    try std.testing.expect(lastRuleLine(open) == null);
    try std.testing.expect(std.mem.indexOf(u8, open, "DRAFT") == null);
    // The selector's list is in the box.
    try std.testing.expect(lineContaining(open, "gamma") != null);

    // The chat above the slot is byte-identical: a selector never repaints
    // the conversation.
    var n: usize = 0;
    while (n < 40) : (n += 1) {
        try std.testing.expectEqualStrings(docLine(before, n).?, docLine(open, n).?);
    }

    // Closing the selector puts the editor back: the document returns to the
    // exact shape it had.
    if (ui.ov) |*ov| {
        ov.deinit(alloc);
        ui.ov = null;
    }
    out.clear();
    try ui.draw(&out);
    vs.feed(out.view());
    const closed = try vs.docText(alloc);
    defer alloc.free(closed);
    try std.testing.expectEqualStrings(before, closed);
    // The editor owns the cursor cell again: its fake cursor is back and the
    // hardware cursor stays hidden (IR-5, D2).
    try std.testing.expect(std.mem.endsWith(u8, out.view(), "\x1b[?25l"));
}

test "IR4 drawMain: opening and closing a selector causes no full redraw" {
    const alloc = std.testing.allocator;
    var ui = try Ui.initFull(alloc, 40, 12, "m", "p", "/tmp", "main", "dark");
    defer ui.deinit();
    ui.setPiMode(true);
    ui.enableMainScreen();
    for (0..40) |i| {
        var buf: [24]u8 = undefined;
        try ui.tr.infoText(try std.fmt.bufPrint(&buf, "chat line {d}", .{i}));
    }

    var raw: [65536]u8 = undefined;
    var out = TestBuf.init(raw[0..]);
    try ui.draw(&out);
    const redraws = ui.main.?.full_redraws;

    const models = [_][]const u8{ "alpha", "beta", "gamma" };
    ui.ov = overlay_mod.Overlay.init(&models, 0);
    out.clear();
    try ui.draw(&out); // open: the box is taller than the editor block
    ui.ov.?.down();
    out.clear();
    try ui.draw(&out); // move the selection inside the box
    if (ui.ov) |*ov| {
        ov.deinit(alloc);
        ui.ov = null;
    }
    out.clear();
    try ui.draw(&out); // close: the document shrinks back
    try std.testing.expectEqual(redraws, ui.main.?.full_redraws);
}

test "IR4 drawMain: slash menu rows sit between the editor border and the footer and never rewrite chat rows" {
    const alloc = std.testing.allocator;
    var ui = try Ui.initFull(alloc, 60, 16, "m", "p", "/tmp", "main", "dark");
    defer ui.deinit();
    ui.setPiMode(true);
    ui.enableMainScreen();
    for (0..12) |i| {
        var buf: [24]u8 = undefined;
        try ui.tr.infoText(try std.fmt.bufPrint(&buf, "chat line {d}", .{i}));
    }

    var vs = try vscreen_mod.VScreen.init(alloc, 60, 16);
    defer vs.deinit();
    var raw: [65536]u8 = undefined;
    var out = TestBuf.init(raw[0..]);
    try ui.draw(&out);
    vs.feed(out.view());
    const before = try vs.docText(alloc);
    defer alloc.free(before);

    // Type `/` the way the runtime does: the completion list opens under the
    // editor box, and the document grows by the menu's rows (`edit:474-486`).
    try ui.ed.buf.appendSlice(ui.ed.alloc, "/");
    ui.ed.cur = 1;
    try ui.updatePreview();
    try std.testing.expect(ui.picker != null);

    out.clear();
    try ui.draw(&out);
    const bytes = out.view();
    // A regular-mode frame never addresses a cell absolutely (plan §4.6).
    try std.testing.expect(!hasCup(bytes));
    // The frame rewrites no chat row: not one chat line's text appears in it.
    try std.testing.expect(std.mem.indexOf(u8, bytes, "chat line 0") == null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "chat line 11") == null);
    vs.feed(bytes);
    const open = try vs.docText(alloc);
    defer alloc.free(open);

    // The menu is between the editor's bottom border and the footer.
    const rule = lastRuleLine(open) orelse return error.TestUnexpectedResult;
    const menu = lineContaining(open, "/model") orelse return error.TestUnexpectedResult;
    const footer = lineContaining(open, "0.0%") orelse return error.TestUnexpectedResult;
    try std.testing.expect(rule < menu);
    try std.testing.expect(menu < footer);
    // The chat rows above the editor are untouched.
    var n: usize = 0;
    while (n < 12) : (n += 1) {
        try std.testing.expectEqualStrings(docLine(before, n).?, docLine(open, n).?);
    }

    // Esc removes the menu (and the `/` of the editor): the document is back
    // to what it was.
    ui.picker = null;
    try ui.ed.setText("");
    out.clear();
    try ui.draw(&out);
    vs.feed(out.view());
    const closed = try vs.docText(alloc);
    defer alloc.free(closed);
    try std.testing.expectEqualStrings(before, closed);
}

test "GOAL the row above the editor names the goal, keeps the chat and leaves with it" {
    const a = std.testing.allocator;
    for ([_]bool{ false, true }) |regular| {
        for ([_]usize{ 24, 60, 110 }) |w| {
            var ui = try Ui.init(a, w, 16, "m", "p");
            defer ui.deinit();
            ui.setPiMode(true);
            if (regular) ui.enableMainScreen();
            var vs = try vscreen_mod.VScreen.init(a, w, 16);
            defer vs.deinit();
            try ui.ed.insertSlice("draft");
            try ui.panels.setGoal(.{ .head = "\u{25b8} Goal", .text = "Make every test of the parser green and say why", .tail = "turn 4 \u{b7} 12m" });
            var raw: [65536]u8 = undefined;
            var out = TestBuf.init(&raw);
            try ui.draw(&out);
            vs.feed(out.view());
            const row = try uxj11Find(vs, a, "\u{25b8} Goal  Make every");
            const draft = try uxj11Find(vs, a, "draft");
            try std.testing.expect(row.y < draft.y);
            const line = try vs.rowText(a, row.y);
            defer a.free(line);
            try std.testing.expectEqual(w < 110, std.mem.indexOf(u8, line, "\u{2026}") != null);
            if (w >= 60) try std.testing.expectEqual(row.y, (try uxj11Find(vs, a, "turn 4 \u{b7} 12m")).y);
            // With a plan the goal is the row next to the editor.
            try ui.panels.setPlan("plan 0/1", "1. inspect");
            out.clear();
            try ui.draw(&out);
            vs.feed(out.view());
            try std.testing.expect((try uxj11Find(vs, a, "1. inspect")).y < (try uxj11Find(vs, a, "\u{25b8} Goal")).y);
            try ui.panels.setPlan("", "");
            try ui.panels.setGoal(.{});
            out.clear();
            try ui.draw(&out);
            vs.feed(out.view());
            try std.testing.expectError(error.TestUnexpectedResult, uxj11Find(vs, a, "\u{25b8} Goal"));
        }
    }
    // A short terminal gives its rows to the chat and the editor.
    var small = try Ui.init(a, 40, 6, "m", "p");
    defer small.deinit();
    try small.panels.setGoal(.{ .head = "\u{25b8} Goal", .text = "x" });
    try std.testing.expectEqual(@as(usize, 0), small.panels.planHeight(6));
    try std.testing.expectEqual(@as(usize, 1), small.panels.planHeight(7));
}

test "IR4 drawMain: plan and queue widgets stay above the editor" {
    const alloc = std.testing.allocator;
    var ui = try Ui.initFull(alloc, 40, 20, "m", "p", "/tmp", "main", "dark");
    defer ui.deinit();
    ui.setPiMode(true);
    ui.enableMainScreen();
    for (0..10) |i| {
        var buf: [24]u8 = undefined;
        try ui.tr.infoText(try std.fmt.bufPrint(&buf, "chat line {d}", .{i}));
    }
    try ui.panels.setPlan("plan 1/2", "Plan (execute):\n\u{2713} Inspect runtime\n\u{25CB} Verify output");
    var q1: [24]u8 = undefined;
    var q2: [24]u8 = undefined;
    try ui.setQueue(&.{try std.fmt.bufPrint(&q1, "queued one", .{})}, &.{try std.fmt.bufPrint(&q2, "queued two", .{})});

    var vs = try vscreen_mod.VScreen.init(alloc, 40, 20);
    defer vs.deinit();
    var raw: [65536]u8 = undefined;
    var out = TestBuf.init(raw[0..]);
    try ui.draw(&out);
    vs.feed(out.view());
    const doc = try vs.docText(alloc);
    defer alloc.free(doc);

    const steer = lineContaining(doc, "Steering: queued one") orelse return error.TestUnexpectedResult;
    const follow = lineContaining(doc, "Follow-up: queued two") orelse return error.TestUnexpectedResult;
    const plan = lineContaining(doc, "Plan (execute):") orelse return error.TestUnexpectedResult;
    const last_step = lineContaining(doc, "Verify output") orelse return error.TestUnexpectedResult;
    // The queue is above the plan, and the plan's last row is directly above
    // the editor's top border (`im:691-704`: pending messages, then the
    // widget container above the editor).
    try std.testing.expect(steer < follow);
    try std.testing.expect(follow < plan);
    const top = ruleLineFrom(doc, plan) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(top - 1, last_step);
    try std.testing.expect(plan < top);
    // The editor is still the last block: its bottom border and the footer.
    // UXJ-2: that border carries the path now, so it is no bare rule; it is
    // the row above the footer's stats line, which closes the document.
    const bottom_border = docLine(doc, docLines(doc) - 2) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.startsWith(u8, bottom_border, "\xe2\x94\x80\xe2\x94\x80 "));
    try std.testing.expect(docLines(doc) - 2 > top);
    try std.testing.expect(std.mem.indexOf(u8, docLine(doc, docLines(doc) - 1).?, "0.0%") != null);
}

// ── IR-5: the boundary — native pz and fullscreen are untouched ───────────

test "IR5 editor: fullscreen and native frames keep the visible hardware cursor" {
    // Hard rule 1: IR-5 changes the cursor of the regular-mode renderer only.
    // The cell renderer keeps its own bytes — the pinned hashes are the ones
    // the IR-1 test recorded from the pre-refactor `draw` (see "IR1 harness:
    // fullscreen draw is byte-identical to before") — and it never draws a
    // reverse-video cell: there the terminal's own cursor is the cursor.
    const alloc = std.testing.allocator;
    var ui = try Ui.initFull(alloc, 20, 8, "m", "p", "/tmp", "main", "dark");
    defer ui.deinit();
    ui.setPiMode(true);
    try ui.tr.userText("hello");

    var raw: [16384]u8 = undefined;
    var out = TestBuf.init(raw[0..]);
    try ui.draw(&out);
    try std.testing.expectEqual(@as(u64, 0xdc20474df1cb7d76), std.hash.Wyhash.hash(0, out.view()));
    try std.testing.expect(std.mem.indexOf(u8, out.view(), "\x1b[7m") == null);
    // An empty editor still has a cursor cell, and the cell renderer shows the
    // hardware cursor on it (`ESC[?25h`), not a reverse-video space.
    try std.testing.expect(std.mem.endsWith(u8, out.view(), "\x1b[?25h\x1b[?2026l"));

    out.clear();
    try ui.ed.buf.appendSlice(ui.ed.alloc, "abc");
    ui.ed.cur = 3;
    try ui.draw(&out);
    try std.testing.expectEqual(@as(u64, 0xb5b0eeba98f20c89), std.hash.Wyhash.hash(0, out.view()));
    try std.testing.expect(std.mem.indexOf(u8, out.view(), "\x1b[7m") == null);
    try std.testing.expect(std.mem.endsWith(u8, out.view(), "\x1b[?25h\x1b[?2026l"));

    // The same run in `--tui-mode regular` but *native* pz: `enableMainScreen`
    // is what IR-5 touches, and a native run never calls it.
    var native = try Ui.initFull(alloc, 20, 8, "m", "p", "/tmp", "main", "dark");
    defer native.deinit();
    try native.tr.userText("hello");
    out.clear();
    try native.draw(&out);
    try std.testing.expectEqual(@as(u64, 0xdc20474df1cb7d76), std.hash.Wyhash.hash(0, out.view()));
    try std.testing.expect(std.mem.indexOf(u8, out.view(), "\x1b[7m") == null);
}

// ── IR-5: the cursor and the editor are Pi's ──────────────────────────────
//
// D2: pi hides the hardware cursor and draws the cell under the editor's
// cursor in reverse video. The editor emits `CURSOR_MARKER` at the cursor and
// wraps the grapheme there in the fake-cursor markers (`edit:437-460`), and
// `resolveFakeCursors` turns those into `ESC[7m` ... `ESC[27m`
// (`tui:1087-1094`). When the hardware cursor is shown instead, the fake
// cursor is dropped (`FOCUSED_FAKE_CURSOR`). Either way the hardware cursor is
// *moved* to the same cell on every frame, for IME candidate windows
// (`positionHardwareCursor`, `tms:564-593`).
//
// pz's frame is a cell grid, so the cursor cell is a cell with
// `Style.inverse`: `rowToLine` writes `ESC[7m` for it, exactly the sequence
// pi's `resolveFakeCursors` writes for `FAKE_CURSOR_START`, and the reset
// after it is pz's own `ESC[0m` (pi writes `ESC[27m`).
//
// The frame bytes end with the cursor placement, which is the byte-level
// proof of both halves of D2:
//   * hidden:  `ESC[<n>A ESC[<col>G ESC[?25l` — moved, and not shown;
//   * shown:   `ESC[<n>A ESC[<col>G ESC[?25h` — and no reverse-video cell.

/// The row of the editor's single text row in a `drawMain` frame with an empty
/// transcript: the top border, the editor, the bottom border, two footer rows.
/// `drawMain` puts the bottom block's rows after the chat's, and there is no
/// chat, so the editor line is the second line of the document.
const ir5_editor_line = 1;

test "IR5 editor: cursor cell is reverse video and the hardware cursor stays hidden" {
    const alloc = std.testing.allocator;
    var ui = try Ui.initFull(alloc, 40, 20, "m", "p", "/tmp", "main", "dark");
    defer ui.deinit();
    ui.setPiMode(true);
    ui.enableMainScreen();
    try ui.ed.setText("hello");
    ui.ed.cur = 2; // on the first 'l'

    var raw: [65536]u8 = undefined;
    var out = TestBuf.init(raw[0..]);
    try ui.draw(&out);
    const bytes = out.view();

    // The cell under the cursor is reverse video, and it is the *only*
    // reverse-video run of the frame: `ESC[7m` + the grapheme + the reset of
    // the cell after it. The row keeps its width (pi: "we're replacing, not
    // adding").
    try std.testing.expect(std.mem.indexOf(u8, bytes, " he\x1b[7ml\x1b[0mlo") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\x1b[7m"));

    // The terminal's cursor is *moved* to the editor's cursor cell — two
    // rows up from the last line (the footer's one row and the editor's bottom
    // rule, UXJ-2), column 4 — and then hidden. Moved, so an
    // IME window opens in the editor; hidden, so only the reverse-video cell
    // shows where the cursor is (pi: `positionHardwareCursor` + D2).
    try std.testing.expect(std.mem.endsWith(u8, bytes, "\x1b[2A\x1b[4G\x1b[?25l"));
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\x1b[?25h") == null);

    // What a terminal shows: the reverse cell is the character under the
    // cursor, not an extra column.
    var vs = try vscreen_mod.VScreen.init(alloc, 40, 20);
    defer vs.deinit();
    vs.feed(bytes);
    const row = try vs.rowText(alloc, ir5_editor_line);
    defer alloc.free(row);
    try std.testing.expectEqualStrings(" hello", row);
    try std.testing.expect(vs.cellAt(ir5_editor_line, 3).style.inverse);
    // No other cell of the screen is reverse video.
    var y: usize = 0;
    var inverses: usize = 0;
    while (y < vs.h) : (y += 1) {
        var x: usize = 0;
        while (x < vs.w) : (x += 1) {
            if (vs.cellAt(y, x).style.inverse) inverses += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), inverses);

    // With `showHardwareCursor` (or PI_HARDWARE_CURSOR=1, which the runtime
    // resolves into the same field) the fake cursor is dropped and the
    // terminal's own cursor is shown on the same cell.
    var shown = try Ui.initFull(alloc, 40, 20, "m", "p", "/tmp", "main", "dark");
    defer shown.deinit();
    shown.setPiMode(true);
    shown.enableMainScreen();
    shown.main.?.show_hw_cursor = true;
    try shown.ed.setText("hello");
    shown.ed.cur = 2;
    out.clear();
    try shown.draw(&out);
    const shown_bytes = out.view();
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, shown_bytes, "\x1b[7m"));
    try std.testing.expect(std.mem.indexOf(u8, shown_bytes, " hello") != null);
    try std.testing.expect(std.mem.indexOf(u8, shown_bytes, "\x1b[?25l") == null);
    try std.testing.expect(std.mem.endsWith(u8, shown_bytes, "\x1b[2A\x1b[4G\x1b[?25h"));
}

test "IR5 editor: a cursor at the end of the line is an inverse space" {
    // pi: "Cursor is at the end - add highlighted space" (`edit:455-460`). The
    // space is a real column, so it is *added* to the row rather than
    // replacing a grapheme; a terminal then shows it as a trailing cell.
    const alloc = std.testing.allocator;
    var ui = try Ui.initFull(alloc, 40, 20, "m", "p", "/tmp", "main", "dark");
    defer ui.deinit();
    ui.setPiMode(true);
    ui.enableMainScreen();
    try ui.ed.setText("hello");
    ui.ed.cur = 5; // after the last character

    var raw: [65536]u8 = undefined;
    var out = TestBuf.init(raw[0..]);
    try ui.draw(&out);
    const bytes = out.view();

    // The row ends with the inverted space and the line reset that MainScreen
    // appends to every row (`applyLineResets`, `tui:1044-1053`).
    try std.testing.expect(std.mem.indexOf(u8, bytes, " hello\x1b[7m \x1b[0m\x1b]8;;\x07") != null);
    // The cursor cell is one past the text, and the hardware cursor sits on
    // it: column 7.
    try std.testing.expect(std.mem.endsWith(u8, bytes, "\x1b[2A\x1b[7G\x1b[?25l"));
}

test "IR5 editor: max visible rows follow max(5, floor(rows*0.3))" {
    // pi caps the editor at 30% of the terminal height, minimum five rows
    // (`edit:405-406`): `maxVisibleLines = max(5, floor(terminal.rows * 0.3))`.
    // pz used a fixed eight rows. The editor only grows into that cap, so a
    // one-line message still takes one row.
    const alloc = std.testing.allocator;
    const text =
        "l00\nl01\nl02\nl03\nl04\nl05\nl06\nl07\nl08\nl09\nl10\nl11\nl12\nl13\nl14\nl15\n" ++
        "l16\nl17\nl18\nl19\nl20\nl21\nl22\nl23\nl24\nl25\nl26\nl27\nl28\nl29\nl30\nl31\n" ++
        "l32\nl33\nl34\nl35\nl36\nl37\nl38\nl39";

    const Case = struct { rows: usize, want: usize };
    // 24 * 0.3 = 7.2 -> 7; 40 * 0.3 = 12; 10 * 0.3 = 3 -> the floor of 5.
    for ([_]Case{ .{ .rows = 24, .want = 7 }, .{ .rows = 40, .want = 12 }, .{ .rows = 10, .want = 5 } }) |case| {
        var ui = try Ui.initFull(alloc, 40, case.rows, "m", "p", "/tmp", "main", "dark");
        defer ui.deinit();
        ui.setPiMode(true);
        ui.enableMainScreen();
        try ui.ed.setText(text);
        // Everything the frame reserves besides the editor: the footer and the
        // editor's two border rows.
        // UXJ-2: the footer is the stats line alone ("/tmp • main" fits the
        // editor's bottom rule at this width), so the chat gains its row.
        const footer: usize = if (case.rows >= 4) 1 else 0;
        const border: usize = if (case.rows >= 5) 2 else 0;
        const editor_rows = case.rows - footer - border - ui.transcriptHeight();
        if (editor_rows != case.want) {
            std.debug.print("IR5: {d} rows -> editor {d}, want {d} (transcript {d})\n", .{ case.rows, editor_rows, case.want, ui.transcriptHeight() });
            return error.TestUnexpectedResult;
        }

        // A short line does not reach the cap.
        try ui.ed.setText("hi");
        try std.testing.expectEqual(@as(usize, 1), case.rows - footer - border - ui.transcriptHeight());
    }

    // Native pz and fullscreen keep pz's own eight rows: hard rule 1.
    var native = try Ui.initFull(alloc, 40, 40, "m", "p", "/tmp", "main", "dark");
    defer native.deinit();
    try native.ed.setText(text);
    try std.testing.expectEqual(@as(usize, 8), 40 - 1 - 2 - native.transcriptHeight());
}

// ── IR-7: the edges ──

test "IR7 external editor: the frame stops and the next draw replays the document" {
    // Pi's `handleOpenExternalEditor` (`interactive-mode.js:3730-3747`): the
    // editor owns the terminal, so the UI stops first (`ui.stop()`) and starts
    // again with `requestRender(true)` afterwards. In regular mode the stop is
    // `beforeTerminalStop` plus the mode resets, and the restart is a reset
    // render state: the editor moved the cursor wherever it liked, so the next
    // frame replays instead of diffing against a stale row (hard rule 3).
    const alloc = std.testing.allocator;
    var ui = try Ui.initFull(alloc, 40, 12, "m", "p", "/tmp", "main", "dark");
    defer ui.deinit();
    ui.setPiMode(true);
    ui.enableMainScreen();
    try ui.tr.infoText("before the editor");

    var raw: [65536]u8 = undefined;
    var out = TestBuf.init(raw[0..]);
    try ui.draw(&out);
    const first = try alloc.dupe(u8, out.view());
    defer alloc.free(first);
    try std.testing.expectEqual(@as(usize, 1), ui.main.?.full_redraws);

    var stop_raw: [512]u8 = undefined;
    var stop_out = TestBuf.init(stop_raw[0..]);
    try ui.stopOutput(&stop_out);
    // Pi's stop for the main screen: Kitty popped, a space over the cursor
    // cell, one row below the last line, a line break, the cursor back on,
    // paste off.
    const stop_bytes = stop_out.view();
    try std.testing.expect(std.mem.startsWith(u8, stop_bytes, "\x1b[<u "));
    try std.testing.expect(std.mem.endsWith(u8, stop_bytes, "\r\n\x1b[?25h\x1b[?2004l"));

    // A stopped screen renders nothing: nothing may be written while the
    // editor is in charge.
    out.clear();
    try ui.draw(&out);
    try std.testing.expectEqual(@as(usize, 0), out.view().len);

    var start_raw: [512]u8 = undefined;
    var start_out = TestBuf.init(start_raw[0..]);
    try ui.restartOutput(&start_out);
    try std.testing.expect(std.mem.indexOf(u8, start_out.view(), "\x1b[?2004h") != null);
    try std.testing.expect(std.mem.indexOf(u8, start_out.view(), "\x1b[?25l") != null);

    // The next frame is a full replay, not a diff.
    out.clear();
    try ui.draw(&out);
    const replay = try alloc.dupe(u8, out.view());
    defer alloc.free(replay);
    try std.testing.expectEqual(@as(usize, 2), ui.main.?.full_redraws);
    try std.testing.expect(std.mem.indexOf(u8, replay, "\x1b[2J\x1b[H\x1b[3J") != null);

    // Everything a terminal would see: the frame, the stop, the restart, the
    // replay. The document is the frame once — the replay replaced the copy
    // the stop left in scrollback.
    var vs = try vscreen_mod.VScreen.init(alloc, 40, 12);
    defer vs.deinit();
    vs.feed(first);
    vs.feed(stop_bytes);
    vs.feed(start_out.view());
    vs.feed(replay);
    const doc = try vs.docText(alloc);
    defer alloc.free(doc);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, doc, "before the editor"));
    try std.testing.expect(std.mem.indexOf(u8, doc, "0.0%") != null);

    // Fullscreen and native are untouched: there is no main screen, so the
    // handover writes nothing at all.
    var full = try Ui.initFull(alloc, 40, 12, "m", "p", "/tmp", "main", "dark");
    defer full.deinit();
    var full_raw: [256]u8 = undefined;
    var full_out = TestBuf.init(full_raw[0..]);
    try full.stopOutput(&full_out);
    try full.restartOutput(&full_out);
    try std.testing.expectEqual(@as(usize, 0), full_out.view().len);
}

test "IR7 errors: a line written outside the frame is followed by a replay" {
    // Hard rule 3: only `render`/`stop` may write frame bytes in regular mode.
    // A line pz has to print itself (a message from a peer process, a warning
    // on a path that cannot reach the transcript) moves the cursor, so the
    // document's relative moves would start from the wrong row. Everything
    // that writes outside the frame calls `afterOutsideWrite`, and the next
    // frame replays.
    const alloc = std.testing.allocator;
    var ui = try Ui.initFull(alloc, 40, 12, "m", "p", "/tmp", "main", "dark");
    defer ui.deinit();
    ui.setPiMode(true);
    ui.enableMainScreen();
    for (0..20) |i| {
        var buf: [24]u8 = undefined;
        try ui.tr.infoText(try std.fmt.bufPrint(&buf, "line {d}", .{i}));
    }

    var raw: [65536]u8 = undefined;
    var out = TestBuf.init(raw[0..]);
    try ui.draw(&out);
    const first = try alloc.dupe(u8, out.view());
    defer alloc.free(first);
    try std.testing.expectEqual(@as(usize, 1), ui.main.?.full_redraws);

    // The outside write: two lines straight to the terminal, as a warning that
    // cannot go through the transcript would.
    var note_raw: [256]u8 = undefined;
    var note = TestBuf.init(note_raw[0..]);
    try note.writeAll("pz: warning: the terminal is out of cheese\r\n");
    ui.afterOutsideWrite();

    out.clear();
    try ui.draw(&out);
    try std.testing.expectEqual(@as(usize, 2), ui.main.?.full_redraws);
    try std.testing.expect(std.mem.indexOf(u8, out.view(), "\x1b[2J\x1b[H\x1b[3J") != null);

    var vs = try vscreen_mod.VScreen.init(alloc, 40, 12);
    defer vs.deinit();
    vs.feed(first);
    vs.feed(note.view());
    vs.feed(out.view());
    const doc = try vs.docText(alloc);
    defer alloc.free(doc);
    // The replay cleared the warning's row with the rest of the screen, so the
    // document is exactly the frame again: the conversation once, in order,
    // ending at the footer.
    const first_at = std.mem.indexOf(u8, doc, "line 0") orelse return error.TestUnexpectedResult;
    const last_at = std.mem.indexOf(u8, doc, "line 19") orelse return error.TestUnexpectedResult;
    try std.testing.expect(first_at < last_at);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, doc, "line 0"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, doc, "line 19"));
    try std.testing.expect(std.mem.endsWith(u8, doc, "m"));
}

test "IR7 images: drawMain writes no image bytes and keeps the placeholder row" {
    // D3: an image block is one line in regular mode. `draw` hands the frame to
    // `MainScreen` and never reaches `writeImageAt` — which paints at an
    // absolute cell, something regular mode does not have.
    const alloc = std.testing.allocator;
    var ui = try Ui.initFull(alloc, 40, 12, "m", "p", "/tmp", "main", "dark");
    defer ui.deinit();
    ui.img_cap = .iterm;
    try ui.tr.imageBlock("/tmp/pz-paste-1.png");
    // The wiring, not only the drawing: fullscreen and native keep the rows the
    // terminal draws the picture over; `enableMainScreen` is what collapses an
    // image to its one placeholder row in regular mode (plan D3).
    try std.testing.expectEqual(image_mod.img_rows, ui.tr.imageRows());
    ui.enableMainScreen();
    try std.testing.expectEqual(@as(usize, 1), ui.tr.imageRows());

    var raw: [65536]u8 = undefined;
    var out = TestBuf.init(raw[0..]);
    try ui.draw(&out);
    const bytes = out.view();
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\x1b]1337;File=") == null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\x1b_G") == null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "/tmp/pz-paste-1.png") != null);

    var vs = try vscreen_mod.VScreen.init(alloc, 40, 12);
    defer vs.deinit();
    vs.feed(bytes);
    const doc = try vs.docText(alloc);
    defer alloc.free(doc);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, doc, "/tmp/pz-paste-1.png"));
}

// ── UXR2-44: a picker owns every cell it paints ──

/// The text of one frame row, as the terminal would show it.
fn ux44RowText(alloc: std.mem.Allocator, frm: *const frame.Frame, row: usize) ![]u8 {
    return ux44RegionText(alloc, frm, row, 0, if (frm.w > 0) frm.w - 1 else 0);
}

/// The text of the columns `x0..=x1` of one frame row.
fn ux44RegionText(alloc: std.mem.Allocator, frm: *const frame.Frame, row: usize, x0: usize, x1: usize) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    var x = x0;
    while (x <= x1 and x < frm.w) : (x += 1) {
        const c = frm.cells[row * frm.w + x];
        if (c.cp == frame.Frame.wide_pad) continue;
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(c.cp, &buf) catch 0;
        try out.appendSlice(alloc, buf[0..n]);
    }
    return out.toOwnedSlice(alloc);
}

/// A Pi settings list with more rows than `settings_max_vis`, so the count
/// line and the description are part of the box like `/settings` shows them.
fn ux44SettingRows(alloc: std.mem.Allocator, n: usize) ![]overlay_mod.SettingRow {
    const labels = [_][]const u8{
        "Auto-compact",       "Auto-resize images", "Block images",
        "Skill commands",     "Show hardware cursor", "Editor padding",
        "Output padding",     "Autocomplete max items", "Clear on shrink",
        "Terminal progress",  "Theme",              "TUI mode",
    };
    const rows = try alloc.alloc(overlay_mod.SettingRow, n);
    for (rows, 0..) |*row, i| {
        row.* = .{
            .id = "row",
            .label = labels[i % labels.len],
            .description = "Automatically compact context when it gets too large",
            .value = try alloc.dupe(u8, if (i % 2 == 0) "true" else "false"),
        };
    }
    return rows;
}

test "UXR2-44 frame: a centred picker paints every cell of its own box" {
    // The audit found the transcript under the picker: at 60x20 the row
    // between the count and the description showed ` Done.` from the chat. A
    // box is painted whole: every cell of its rect is the box's, whether or
    // not the row carries text.
    const alloc = std.testing.allocator;
    var ui = try Ui.init(alloc, 120, 40, "m", "p");
    defer ui.deinit();
    // A chat long enough that its lines reach the rows the box covers: the
    // audit's screen had the conversation's last line inside the box.
    for (0..80) |i| {
        var buf: [48]u8 = undefined;
        try ui.tr.infoText(try std.fmt.bufPrint(&buf, "a chat line that stays under the picker {d}", .{i}));
    }
    try ui.tr.infoText(" Done.");

    // The same picker over an empty chat: the reference for the box's cells.
    var clean = try Ui.init(alloc, 120, 40, "m", "p");
    defer clean.deinit();

    const rows = try ux44SettingRows(alloc, 12);
    ui.ov = overlay_mod.Overlay.initSettings(rows, "Settings");
    defer if (ui.ov) |*ov| {
        ov.deinit(alloc);
        ui.ov = null;
    };
    const clean_rows = try ux44SettingRows(alloc, 12);
    clean.ov = overlay_mod.Overlay.initSettings(clean_rows, "Settings");
    defer if (clean.ov) |*ov| {
        ov.deinit(alloc);
        clean.ov = null;
    };

    _ = try ui.paint(false);
    _ = try clean.paint(false);

    // The box: from its top-left corner to its bottom-right one.
    var top: ?usize = null;
    var left: usize = 0;
    var bottom: usize = 0;
    var right: usize = 0;
    for (0..ui.frm.h) |y| {
        for (0..ui.frm.w) |x| {
            const c = ui.frm.cells[y * ui.frm.w + x].cp;
            if (c == 0x250C) {
                top = y;
                left = x;
            } else if (c == 0x2518) {
                bottom = y;
                right = x;
            }
        }
    }
    const y0 = top orelse return error.TestUnexpectedResult;
    try std.testing.expect(y0 < bottom);

    // Every cell of the box is the box's own: none of the chat shows through a
    // blank row.
    var y = y0;
    while (y <= bottom) : (y += 1) {
        var x = left;
        while (x <= right) : (x += 1) {
            const i = y * ui.frm.w + x;
            try std.testing.expect(frame.Cell.eql(ui.frm.cells[i], clean.frm.cells[i]));
        }
    }
    // And no word of the chat is inside the box (the columns the box owns; the
    // chat beside it is Pi's own layout and stays visible).
    y = y0;
    while (y <= bottom) : (y += 1) {
        const text = try ux44RegionText(alloc, &ui.frm, y, left, right);
        defer alloc.free(text);
        try std.testing.expect(std.mem.indexOf(u8, text, "Done.") == null);
    }
}

test "UXR2-44 frame: pi's tree panel owns the rows the chat is not using" {
    const alloc = std.testing.allocator;
    const pi_sel = @import("pi_sel.zig");
    var ui = try Ui.init(alloc, 120, 40, "m", "p");
    defer ui.deinit();
    // A chat that fills every row above the panel.
    for (0..40) |i| {
        var buf: [48]u8 = undefined;
        try ui.tr.infoText(try std.fmt.bufPrint(&buf, "MARKERZZ chat line {d}", .{i}));
    }

    const list = try alloc.create(pi_sel.List);
    list.* = try pi_sel.List.init(alloc, .tree, "Session Tree");
    ui.ov = .{ .items = &.{}, .pi = list, .title = "Session Tree", .kind = .branch };
    defer {
        // `Overlay.deinit` owns the list (`ov.deinit` frees it), so drop the
        // overlay first and free only what is left.
        if (ui.ov) |*ov| {
            const owned = ov.pi;
            ov.pi = null;
            ov.deinit(alloc);
            ui.ov = null;
            if (owned) |l| {
                l.deinit();
                alloc.destroy(l);
            }
        }
    }
    try list.add(.{ .text = try alloc.dupe(u8, "hello"), .role = try alloc.dupe(u8, "user: ") });
    list.counter = true;

    const info = try ui.paint(false);
    // The panel is the bottom block of the frame: its first row is the row the
    // layout reserved for it.
    const panel = try ux44RowText(alloc, &ui.frm, info.tx_rows);
    defer alloc.free(panel);
    try std.testing.expect(std.mem.indexOf(u8, panel, "\xe2\x94\x80") == 0);
    const title = try ux44RowText(alloc, &ui.frm, info.tx_rows + 2);
    defer alloc.free(title);
    try std.testing.expect(std.mem.indexOf(u8, title, "Session Tree") != null);
    // No cell under the panel is left over from the chat.
    var y = info.tx_rows;
    while (y < ui.frm.h) : (y += 1) {
        const text = try ux44RowText(alloc, &ui.frm, y);
        defer alloc.free(text);
        try std.testing.expect(std.mem.indexOf(u8, text, "MARKERZZ") == null);
    }
}

test "UXR2-44 frame: in pi mode /settings is pi's full-width panel, not a floating box" {
    // Pi's `showSelector` puts the selector in the editor container and the
    // settings selector is a `DynamicBorder`, the list, a `DynamicBorder`:
    // full-width rules, no side borders (`settings-selector.js:634-747`,
    // `dynamic-border.js:render`). The chat keeps the rows above the slot.
    const alloc = std.testing.allocator;
    var ui = try Ui.init(alloc, 80, 30, "m", "p");
    defer ui.deinit();
    ui.setPiMode(true);
    for (0..20) |i| {
        var buf: [40]u8 = undefined;
        try ui.tr.infoText(try std.fmt.bufPrint(&buf, "MARKERZZ line {d}", .{i}));
    }
    const rows = try ux44SettingRows(alloc, 12);
    ui.ov = overlay_mod.Overlay.initSettings(rows, "Settings");
    ui.ov.?.hint = "Type to search \u{00B7} Enter/Space to change \u{00B7} Esc to cancel";
    defer if (ui.ov) |*ov| {
        ov.deinit(alloc);
        ui.ov = null;
    };

    const info = try ui.paint(false);
    // The panel's first row is a rule across the terminal width: no corner, no
    // vertical border, nothing of the chat beside it.
    const top = try ux44RowText(alloc, &ui.frm, info.tx_rows);
    defer alloc.free(top);
    var view = std.unicode.Utf8View.init(top) catch return error.TestUnexpectedResult;
    var it = view.iterator();
    var cells: usize = 0;
    while (it.nextCodepoint()) |cp| : (cells += 1) try std.testing.expectEqual(@as(u21, 0x2500), cp);
    try std.testing.expectEqual(@as(usize, ui.frm.w), cells);
    // The search line starts at column 0, as pi's Input does (`prompt "> "`).
    const search = try ux44RowText(alloc, &ui.frm, info.tx_rows + 1);
    defer alloc.free(search);
    try std.testing.expect(std.mem.startsWith(u8, search, "> "));
    // No box character and no chat word anywhere in the panel.
    var y = info.tx_rows;
    while (y < ui.frm.h) : (y += 1) {
        const text = try ux44RowText(alloc, &ui.frm, y);
        defer alloc.free(text);
        for ([_]u21{ 0x2502, 0x250C, 0x2510, 0x2514, 0x2518 }) |cp| {
            var b: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(cp, &b) catch 0;
            try std.testing.expect(std.mem.indexOf(u8, text, b[0..n]) == null);
        }
        try std.testing.expect(std.mem.indexOf(u8, text, "MARKERZZ") == null);
    }
    // The chat above the panel is untouched: its last line is on the row above
    // the panel's rule.
    const above = try ux44RowText(alloc, &ui.frm, info.tx_rows - 1);
    defer alloc.free(above);
    try std.testing.expect(std.mem.indexOf(u8, above, "MARKERZZ") != null);
}


test "UXR2-45 frame: pi's search row is `> ` and the hardware cursor, not a block" {
    // The audit read `│ > █` in `/settings` and `/resume`. Pi's Input renders
    // the `> ` prompt and the TUI puts the terminal cursor on the input's
    // cursor cell; with the hardware cursor shown the fake cursor (a reverse
    // video cell) is dropped (`input.js:343`, `tui.js:resolveFakeCursors`).
    const alloc = std.testing.allocator;
    var ui = try Ui.init(alloc, 80, 30, "m", "p");
    defer ui.deinit();
    ui.setPiMode(true);
    const rows = try ux44SettingRows(alloc, 12);
    ui.ov = overlay_mod.Overlay.initSettings(rows, "Settings");
    defer if (ui.ov) |*ov| {
        ov.deinit(alloc);
        ui.ov = null;
    };
    try ui.ov.?.settingsSearchAppend(alloc, "th");

    const info = try ui.paint(false);
    const y = info.tx_rows + 1;
    const text = try ux44RowText(alloc, &ui.frm, y);
    defer alloc.free(text);
    try std.testing.expect(std.mem.startsWith(u8, text, "> th"));
    // No block glyph anywhere in the panel.
    var yy = info.tx_rows;
    while (yy < ui.frm.h) : (yy += 1) {
        var x: usize = 0;
        while (x < ui.frm.w) : (x += 1) {
            try std.testing.expect(ui.frm.cells[yy * ui.frm.w + x].cp != 0x2588);
        }
    }
    // The cursor sits after the query on the search row.
    const cur = info.cursor orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(y, cur.row);
    try std.testing.expectEqual(@as(usize, 4), cur.col);
}

test "UXJ-3 a finished bash row is one header in both TUI modes" {
    // Juice P-3: the tool block's duration is folded into its header row
    // (`$ echo hi · 0.4s`, the tag dim) and the output is indented under the
    // header, instead of `Took 0.4s` taking a row of its own at the bottom.
    // The block text is the same in both TUI modes; the drawn rows are what
    // differ, so both are checked here.
    const alloc = std.testing.allocator;

    // Fullscreen (the default, pz's own cell renderer).
    var ui = try Ui.init(alloc, 60, 20, "m", "p");
    defer ui.deinit();
    ui.setPiMode(true);
    try ui.tr.appendSeqAt(1, .{ .tool_call = .{
        .id = "b1",
        .name = "bash",
        .args = "{\"command\":\"echo hi\"}",
    } }, 1000);
    try ui.tr.appendSeqAt(2, .{ .tool_result = .{
        .id = "b1",
        .output = "hi\n",
        .is_err = false,
    } }, 1400);
    try std.testing.expectEqualStrings("\n$ echo hi \u{00b7} 0.4s\n\n  hi\n", ui.tr.blocks.items[0].text());

    var raw: [65536]u8 = undefined;
    var out = TestBuf.init(raw[0..]);
    try ui.draw(&out);
    const head = findAsciiSeqInFrame(&ui.frm, "$ echo hi") orelse return error.NoHeaderRow;
    // The clock is on the header's own row, after the command.
    const dur = findAsciiSeqX(&ui.frm, head.y, " 0.4s") orelse return error.NoDurationOnHeader;
    try std.testing.expect(dur > head.x);
    // The output starts two columns in from the header's `$`.
    const body = findAsciiSeqX(&ui.frm, head.y + 2, "hi") orelse return error.NoOutputRow;
    try std.testing.expectEqual(head.x + 2, body);
    // No `Took …` row on the screen at all.
    try std.testing.expect(findAsciiSeqInFrame(&ui.frm, "Took") == null);

    // `--tui-mode regular`: the document's own rows carry the same shape, one
    // column in for the chat's padding and two more for the body's indent.
    var reg = try Ui.initFull(alloc, 60, 20, "m", "p", "/tmp", "main", "dark");
    defer reg.deinit();
    reg.setPiMode(true);
    reg.enableMainScreen();
    try reg.tr.appendSeqAt(1, .{ .tool_call = .{
        .id = "b1",
        .name = "bash",
        .args = "{\"command\":\"echo hi\"}",
    } }, 1000);
    try reg.tr.appendSeqAt(2, .{ .tool_result = .{
        .id = "b1",
        .output = "hi\n",
        .is_err = false,
    } }, 1400);
    out.clear();
    try reg.draw(&out);
    // The regular-mode document carries style escapes per run, so the rows are
    // read back the way a terminal shows them.
    var vs = try vscreen_mod.VScreen.init(alloc, 60, 20);
    defer vs.deinit();
    vs.feed(out.view());
    var seen_header = false;
    var seen_body = false;
    var r: usize = 0;
    while (r < vs.h) : (r += 1) {
        const row = try vs.rowText(alloc, r);
        defer alloc.free(row);
        if (std.mem.endsWith(u8, row, "$ echo hi \u{00b7} 0.4s")) seen_header = true;
        if (std.mem.eql(u8, row, "   hi")) seen_body = true;
        try std.testing.expect(std.mem.indexOf(u8, row, "Took") == null);
    }
    try std.testing.expect(seen_header);
    try std.testing.expect(seen_body);
}

/// The Pi-profile `edit` row a UXJ-11 run shows: a diff with a context line, a
/// removed line and an added line.
fn uxj11EditRow(ui: *Ui) !void {
    try ui.tr.appendSeqAt(1, .{ .tool_call = .{
        .id = "e1",
        .name = "edit",
        .args = "{\"path\":\"a.zig\"}",
    } }, 1000);
    try ui.tr.appendSeqAt(2, .{ .tool_result = .{
        .id = "e1",
        .output = "ok",
        .details_json = "{\"diff\":\"--- a.zig\\n+++ a.zig\\n@@ -1,2 +1,2 @@\\n keep\\n-old\\n+new\"}",
    } }, 1100);
}

test "UXJ-11 a diff colours only its +/- gutter cells in both TUI modes" {
    // Juice P-11: a diff paints the `+`/`-` gutter cell in the diff role and
    // leaves the line's text in the block's normal colour (and a context line
    // plain), so a repaint touches far fewer cells.
    const alloc = std.testing.allocator;
    const t = theme.get();

    // Fullscreen: the frame's cells.
    var ui = try Ui.init(alloc, 60, 24, "m", "p");
    defer ui.deinit();
    ui.setPiMode(true);
    try uxj11EditRow(&ui);
    var raw: [65536]u8 = undefined;
    var out = TestBuf.init(raw[0..]);
    try ui.draw(&out);
    const removed = findAsciiSeqInFrame(&ui.frm, "-old") orelse return error.NoRemovedLine;
    const added = findAsciiSeqInFrame(&ui.frm, "+new") orelse return error.NoAddedLine;
    const kept = findAsciiSeqInFrame(&ui.frm, "keep") orelse return error.NoContextLine;
    // The gutter cell carries the diff colour…
    try std.testing.expect(frame.Color.eql(t.tool_diff_rm, (try ui.frm.cell(removed.x, removed.y)).style.fg));
    try std.testing.expect(frame.Color.eql(t.tool_diff_add, (try ui.frm.cell(added.x, added.y)).style.fg));
    // …and the text beside it does not.
    for (1..4) |dx| {
        try std.testing.expect(frame.Color.eql(t.tool_output, (try ui.frm.cell(removed.x + dx, removed.y)).style.fg));
        try std.testing.expect(frame.Color.eql(t.tool_output, (try ui.frm.cell(added.x + dx, added.y)).style.fg));
    }
    // A context line is plain text too.
    for (0..4) |dx| {
        try std.testing.expect(frame.Color.eql(t.tool_output, (try ui.frm.cell(kept.x + dx, kept.y)).style.fg));
    }

    // `--tui-mode regular`: the same cells, read back from the document's bytes.
    var reg = try Ui.initFull(alloc, 60, 24, "m", "p", "/tmp", "main", "dark");
    defer reg.deinit();
    reg.setPiMode(true);
    reg.enableMainScreen();
    try uxj11EditRow(&reg);
    out.clear();
    try reg.draw(&out);
    var vs = try vscreen_mod.VScreen.init(alloc, 60, 24);
    defer vs.deinit();
    vs.feed(out.view());
    const rm = try uxj11Find(vs, alloc, "-old");
    const add = try uxj11Find(vs, alloc, "+new");
    const ctx = try uxj11Find(vs, alloc, "keep");
    try std.testing.expect(frame.Color.eql(t.tool_diff_rm, vs.cellAt(rm.y, rm.x).style.fg));
    try std.testing.expect(frame.Color.eql(t.tool_diff_add, vs.cellAt(add.y, add.x).style.fg));
    for (1..4) |dx| {
        try std.testing.expect(frame.Color.eql(t.tool_output, vs.cellAt(rm.y, rm.x + dx).style.fg));
        try std.testing.expect(frame.Color.eql(t.tool_output, vs.cellAt(add.y, add.x + dx).style.fg));
    }
    for (0..4) |dx| {
        try std.testing.expect(frame.Color.eql(t.tool_output, vs.cellAt(ctx.y, ctx.x + dx).style.fg));
    }
}

/// The row and cell column of a diff line on a regular-mode screen.
fn uxj11Find(vs: vscreen_mod.VScreen, alloc: std.mem.Allocator, needle: []const u8) !struct { y: usize, x: usize } {
    var y: usize = 0;
    while (y < vs.h) : (y += 1) {
        const row = try vs.rowText(alloc, y);
        defer alloc.free(row);
        if (std.mem.indexOf(u8, row, needle)) |at| return .{ .y = y, .x = at };
    }
    return error.TestUnexpectedResult;
}

// ── UXJ-2: the footer's path line rides the editor's bottom rule ──────────
//
// P-2 of the juice pass: at startup two empty full-width rules sit above the
// cwd line (the editor's top and bottom border, then the footer's path line).
// The lower rule carries the path instead - `── ~/proj • main ─────`, like a
// titled border - and the footer keeps only its stats line, so the screen
// gains a row. A path that does not fit the rule falls back to the old layout.

test "UXJ-2 the cwd and branch ride the editor's bottom rule" {
    const alloc = std.testing.allocator;
    const Case = struct { w: usize, cwd: []const u8, titled: bool };
    // `~/aaaaaaaa…` plus ` • main` is 79 columns: it fits 120 and not 80.
    const long_cwd = "/work/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const cases = [_]Case{
        .{ .w = 120, .cwd = "/work/proj", .titled = true },
        .{ .w = 80, .cwd = "/work/proj", .titled = true },
        .{ .w = 120, .cwd = long_cwd, .titled = true },
        .{ .w = 80, .cwd = long_cwd, .titled = false },
    };
    for (cases) |case| {
        for ([_]bool{ false, true }) |pi| {
            var ui = try Ui.initFull(alloc, case.w, 24, "stub-1", "stub", case.cwd, "main", null);
            defer ui.deinit();
            ui.panels.home = "/work";
            ui.setPiMode(pi);
            const info = try ui.paint(false);
            const h = ui.frm.h;
            const rule_y = info.tx_rows + 2;
            if (case.titled) {
                // The footer is one row: the bottom block gains a row for the
                // chat. Two borders, the editor row and the stats line.
                try std.testing.expectEqual(h - 4, info.tx_rows);
                try std.testing.expectEqual(h - 2, rule_y);
                // The rule starts and ends with a dash, and the path sits
                // inside it near its left end.
                try std.testing.expectEqual(@as(u21, 0x2500), (try ui.frm.cell(0, rule_y)).cp);
                try std.testing.expectEqual(@as(u21, 0x2500), (try ui.frm.cell(case.w - 1, rule_y)).cp);
                var row_buf: [512]u8 = undefined;
                const text = try piRowAscii(&ui.frm, rule_y, row_buf[0..case.w]);
                const want = if (case.cwd.len == long_cwd.len) "~/aaaa" else "~/proj ? main";
                try std.testing.expect(std.mem.indexOf(u8, text, want) != null);
                // The stats line is the last row of the screen.
                try std.testing.expectEqual(h - 1, rule_y + 1);
            } else {
                // The old layout: an empty rule and the path on its own row.
                try std.testing.expectEqual(h - 5, info.tx_rows);
                try std.testing.expectEqual(h - 3, rule_y);
                var rule_buf: [512]u8 = undefined;
                const rule_text = try piRowAscii(&ui.frm, rule_y, rule_buf[0..case.w]);
                try std.testing.expect(std.mem.indexOf(u8, rule_text, "~") == null);
                var path_buf: [512]u8 = undefined;
                const path_text = try piRowAscii(&ui.frm, h - 2, path_buf[0..case.w]);
                try std.testing.expect(std.mem.startsWith(u8, path_text, "~/a"));
            }
        }
    }
}

// ── UXJ-5: an overlay's top border is accent for the frame it opens ───────
//
// P-5 of the juice pass: `/settings`, `/resume`, `/model` and the other
// overlays swap in with nothing marking the change. The frame the overlay
// opens on draws its top border in the accent role; the next frame of the
// existing frame clock paints it back in its own colour (one repaint, no
// loop and no timer).

/// The box-drawing code points an overlay's top border is made of.
fn isOverlayBorderCp(cp: u21) bool {
    return cp == 0x2500 or cp == 0x250C or cp == 0x2510; // ─ ┌ ┐
}

test "UXJ-5 an overlay's top border carries the accent for one frame" {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |pi| {
        var ui = try Ui.init(alloc, 80, 30, "m", "p");
        defer ui.deinit();
        ui.setPiMode(pi);
        const rows = try ux44SettingRows(alloc, 12);
        ui.ov = overlay_mod.Overlay.initSettings(rows, "Settings");
        defer if (ui.ov) |*ov| {
            ov.deinit(alloc);
            ui.ov = null;
        };
        const t = theme.get();

        // The frame the overlay opens on: its top border is the accent colour.
        // The row is found the way the screen shows it: pi's slot opens with a
        // full-width rule, a native box with its `┌` corner.
        _ = try ui.paint(false);
        const top: usize = blk: {
            var y: usize = 0;
            while (y < ui.frm.h) : (y += 1) {
                if (pi) {
                    var all = true;
                    var xx: usize = 0;
                    while (xx < ui.frm.w) : (xx += 1) {
                        if (ui.frm.cells[y * ui.frm.w + xx].cp != 0x2500) all = false;
                    }
                    if (all) break :blk y;
                } else {
                    var xx: usize = 0;
                    while (xx < ui.frm.w) : (xx += 1) {
                        if (ui.frm.cells[y * ui.frm.w + xx].cp == 0x250C) break :blk y;
                    }
                }
            }
            return error.TestUnexpectedResult;
        };
        var borders: usize = 0;
        var accents: usize = 0;
        var x: usize = 0;
        while (x < ui.frm.w) : (x += 1) {
            const cell = ui.frm.cells[top * ui.frm.w + x];
            if (!isOverlayBorderCp(cell.cp)) continue;
            borders += 1;
            if (frame.Color.eql(cell.style.fg, t.accent)) accents += 1;
        }
        try std.testing.expect(borders > 0);
        try std.testing.expectEqual(borders, accents);

        // The next frame paints the border in its own colour again.
        _ = try ui.paint(false);
        x = 0;
        while (x < ui.frm.w) : (x += 1) {
            const cell = ui.frm.cells[top * ui.frm.w + x];
            if (!isOverlayBorderCp(cell.cp)) continue;
            try std.testing.expect(!frame.Color.eql(cell.style.fg, t.accent));
        }
    }
}

// ── UXJ-17/UXJ-18: the thinking block's header, timer and collapsed line ─────

/// The transcript area of the last painted frame as text, one row per line
/// with the blank cells of a row dropped.
fn frameText(alloc: std.mem.Allocator, ui: *const Ui) ![]u8 {
    const w = ui.frm.w;
    const rows = ui.transcriptHeight();
    var out = std.ArrayListUnmanaged(u8).empty;
    errdefer out.deinit(alloc);
    for (0..rows) |row| {
        for (0..w) |col| {
            const cp = ui.frm.cells[row * w + col].cp;
            if (cp == 0) break;
            var buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(cp, &buf) catch break;
            try out.appendSlice(alloc, buf[0..n]);
        }
        try out.append(alloc, '\n');
    }
    return out.toOwnedSlice(alloc);
}

/// The first row of a grid that holds `needle`, trimmed and right-padded
/// rows removed; `index` receives the frame row it was read from.
fn gridFind(grid: []const u8, needle: []const u8, index: ?*usize) ?[]const u8 {
    var it = std.mem.splitScalar(u8, grid, '\n');
    var i: usize = 0;
    while (it.next()) |row| : (i += 1) {
        if (std.mem.indexOf(u8, row, needle) == null) continue;
        if (index) |out| out.* = i;
        // The transcript is indented one column, and a row is padded to the
        // terminal's width: neither is part of the text.
        return std.mem.trim(u8, row, " ");
    }
    return null;
}

/// The `N.Ns` reading a thinking header row ends its time with, in tenths.
fn headerTenths(row: []const u8) ?u64 {
    const space = std.mem.lastIndexOfScalar(u8, row, ' ') orelse return null;
    const at = std.mem.indexOfScalarPos(u8, row, space, 's') orelse return null;
    var start = at;
    while (start > 0 and (std.ascii.isDigit(row[start - 1]) or row[start - 1] == '.')) start -= 1;
    const text = row[start..at];
    const dot = std.mem.indexOfScalar(u8, text, '.') orelse return null;
    const whole = std.fmt.parseInt(u64, text[0..dot], 10) catch return null;
    const frac = std.fmt.parseInt(u64, text[dot + 1 ..], 10) catch return null;
    return whole * 10 + frac;
}

test "UXJ-17 the thinking header counts the time while it streams" {
    // A thinking block paints a dim header row of its own: `Thinking… 3.2s`
    // while its deltas arrive, brought up to date on the frame clock the
    // transcript already draws on (no timer of its own), and `Thought for
    // 12.4s` once the run ends.
    const alloc = std.testing.allocator;
    var ui = try Ui.init(alloc, 60, 14, "m", "p");
    defer ui.deinit();
    try ui.tr.userText("prompt");

    // The block's first delta landed 3.2 s before this frame.
    const started = iog.unixMilli() - 3_200;
    try ui.tr.appendSeqAt(2, .{ .thinking = "step one" }, started);

    var raw: [65536]u8 = undefined;
    var out = TestBuf.init(raw[0..]);
    try ui.draw(&out);
    const first_grid = try frameText(alloc, &ui);
    defer alloc.free(first_grid);
    var header_row: usize = 0;
    const first = gridFind(first_grid, "Thinking\u{2026}", &header_row) orelse {
        std.debug.print("[UXJ-17] no thinking header row:\n{s}\n", .{first_grid});
        return error.NoThinkingHeader;
    };
    try std.testing.expect(std.mem.startsWith(u8, first, "Thinking\u{2026} "));
    const first_tenths = headerTenths(first) orelse return error.NoThinkingTimer;
    try std.testing.expect(first_tenths >= 30 and first_tenths <= 35);

    // The header is dim, not the italic body colour.
    const t = theme.get();
    try std.testing.expect(frame.Color.eql(ui.frm.cells[header_row * ui.frm.w + 1].style.fg, t.color(.dim)));

    // A later frame on the same block reads a later time: the value is
    // recomputed from the clock, never from a counter of its own.
    iog.sleepNs(200 * std.time.ns_per_ms) catch {};
    try ui.tr.appendSeqAt(3, .{ .thinking = " and two" }, started);
    try ui.draw(&out);
    const second_grid = try frameText(alloc, &ui);
    defer alloc.free(second_grid);
    const second = gridFind(second_grid, "Thinking\u{2026}", null) orelse return error.NoThinkingHeader;
    const second_tenths = headerTenths(second) orelse return error.NoThinkingTimer;
    try std.testing.expect(second_tenths > first_tenths);

    // The run ends: the header reads `Thought for 12.4s` and the whole
    // thinking stays on screen (a streaming block is never collapsed).
    try ui.tr.appendSeqAt(4, .{ .text = "the answer" }, started + 12_400);
    try ui.draw(&out);
    const done_grid = try frameText(alloc, &ui);
    defer alloc.free(done_grid);
    const done = gridFind(done_grid, "Thought for", null) orelse {
        std.debug.print("[UXJ-17] no Thought for row:\n{s}\n", .{done_grid});
        return error.NoThoughtForText;
    };
    try std.testing.expectEqualStrings("Thought for 12.4s \u{00b7} step one and two\u{2026}", done);
    try std.testing.expect(std.mem.indexOf(u8, done_grid, "the answer") != null);
}

test "UXJ-17 the document painter's clock is the frame's, and a tenth repaints once" {
    // Pi's regular layout paints the conversation from the transcript's line
    // cache, so the timer is only repainted when the value it shows changes:
    // a frame inside the same tenth is served from the cache, a new tenth
    // rebuilds the block once.
    const alloc = std.testing.allocator;
    var tr = transcript.Transcript.init(alloc);
    defer tr.deinit();
    tr.regular = true;
    try tr.userText("prompt");
    try tr.appendSeqAt(2, .{ .thinking = "step one" }, 1_000);

    var lines = transcript.LineList.init(alloc);
    defer lines.deinit();

    try tr.renderLines(&lines, .{ .width = 40, .now_ms = 4_200, .cap = .truecolor });
    try std.testing.expect(holdsLine(&lines, "Thinking\u{2026} 3.2s"));
    try std.testing.expect(lines.stats.built > 0);

    // 50 ms later the reading still says `3.2s`: nothing is repainted, and
    // every block comes from the cache.
    try tr.renderLines(&lines, .{ .width = 40, .now_ms = 4_250, .cap = .truecolor });
    try std.testing.expectEqual(@as(usize, 0), lines.stats.built);
    try std.testing.expect(lines.stats.hit > 0);

    // The next tenth changes the text: exactly one block is built again.
    try tr.renderLines(&lines, .{ .width = 40, .now_ms = 4_500, .cap = .truecolor });
    try std.testing.expectEqual(@as(usize, 1), lines.stats.built);
    try std.testing.expect(holdsLine(&lines, "Thinking\u{2026} 3.5s"));
}

/// Whether any painted line of a document holds `needle`.
fn holdsLine(list: *const transcript.LineList, needle: []const u8) bool {
    for (list.lines.items) |line| {
        if (std.mem.indexOf(u8, line, needle) != null) return true;
    }
    return false;
}

test "UXJ-18 a finished thinking block is one dim line until the toggle expands it" {
    // A finished thinking block is one dim row: `Thought for 12.4s · <the
    // first sixty columns of the thinking>…`. Ctrl+T's states walk out of it:
    // the same key expands it to the whole block, then hides it.
    const alloc = std.testing.allocator;
    var ui = try Ui.init(alloc, 100, 20, "m", "p");
    defer ui.deinit();
    try ui.tr.userText("prompt");
    const thinking = "step one of the reasoning is long enough that the summary cannot reach the second line\nZEBRA\n";
    try ui.tr.appendSeqAt(2, .{ .thinking = thinking }, 1_000);
    try ui.tr.appendSeqAt(3, .{ .text = "the answer" }, 13_400);

    var raw: [65536]u8 = undefined;
    var out = TestBuf.init(raw[0..]);
    try ui.draw(&out);
    const collapsed_grid = try frameText(alloc, &ui);
    defer alloc.free(collapsed_grid);
    var row_index: usize = 0;
    const collapsed = gridFind(collapsed_grid, "Thought for", &row_index) orelse {
        std.debug.print("[UXJ-18] no Thought for row:\n{s}\n", .{collapsed_grid});
        return error.NoCollapsedThinking;
    };
    // One line: the duration, a dot and the first sixty columns of the
    // thinking, then the ellipsis that says the rest is folded away.
    try std.testing.expectEqualStrings(
        "Thought for 12.4s \u{00b7} step one of the reasoning is long enough that the summary ca\u{2026}",
        collapsed,
    );
    try std.testing.expect(std.mem.indexOf(u8, collapsed_grid, "ZEBRA") == null);
    // The row is dim, and it is the block's only row.
    const t = theme.get();
    try std.testing.expect(frame.Color.eql(ui.frm.cells[row_index * ui.frm.w + 1].style.fg, t.color(.dim)));

    // The same key pz already has for thinking blocks expands the block: the
    // header keeps its duration and the whole thinking is drawn under it.
    if (!@hasDecl(transcript.Transcript, "cycleThinking")) return error.NoThinkingToggle;
    _ = ui.tr.cycleThinking();
    try ui.draw(&out);
    const expanded_grid = try frameText(alloc, &ui);
    defer alloc.free(expanded_grid);
    const expanded_head = gridFind(expanded_grid, "Thought for", null) orelse {
        std.debug.print("[UXJ-18] no header on the expanded block:\n{s}\n", .{expanded_grid});
        return error.NoExpandedThinking;
    };
    try std.testing.expectEqualStrings("Thought for 12.4s", expanded_head);
    try std.testing.expect(std.mem.indexOf(u8, expanded_grid, "ZEBRA") != null);
    try std.testing.expect(std.mem.indexOf(u8, expanded_grid, "step one of the reasoning") != null);

    // Another press hides thinking, which is what the setting does today.
    _ = ui.tr.cycleThinking();
    try ui.draw(&out);
    const hidden_grid = try frameText(alloc, &ui);
    defer alloc.free(hidden_grid);
    try std.testing.expect(std.mem.indexOf(u8, hidden_grid, "Thought for") == null);
    try std.testing.expect(std.mem.indexOf(u8, hidden_grid, "ZEBRA") == null);

    // Hiding through the setting alone keeps hiding: the header row is not a
    // way around `show_thinking`.
    _ = ui.tr.cycleThinking();
    ui.tr.show_thinking = false;
    try ui.draw(&out);
    const off_grid = try frameText(alloc, &ui);
    defer alloc.free(off_grid);
    try std.testing.expect(std.mem.indexOf(u8, off_grid, "Thought") == null);
    try std.testing.expect(std.mem.indexOf(u8, off_grid, "ZEBRA") == null);
}

test "UXJ-18 the collapsed line takes one line of the thinking, cut at sixty columns" {
    // The summary is the thinking flattened to one line: runs of whitespace
    // become one space, and the text is cut at sixty columns with an ellipsis.
    const alloc = std.testing.allocator;
    const long = "abcdefghij" ++ "abcdefghij" ++ "abcdefghij" ++ "abcdefghij" ++
        "abcdefghij" ++ "abcdefghij" ++ "abcdefghij";
    const thinking = long ++ "\n\tsecond   line\n";
    var ui = try Ui.init(alloc, 110, 20, "m", "p");
    defer ui.deinit();
    try ui.tr.userText("prompt");
    try ui.tr.appendSeqAt(2, .{ .thinking = thinking }, 1_000);
    try ui.tr.appendSeqAt(3, .{ .text = "the answer" }, 13_400);

    var raw: [65536]u8 = undefined;
    var out = TestBuf.init(raw[0..]);
    try ui.draw(&out);
    const grid = try frameText(alloc, &ui);
    defer alloc.free(grid);
    const row = gridFind(grid, "Thought for", null) orelse {
        std.debug.print("[UXJ-18] no Thought for row:\n{s}\n", .{grid});
        return error.NoCollapsedThinking;
    };
    try std.testing.expectEqualStrings(
        "Thought for 12.4s \u{00b7} " ++ "abcdefghij" ++ "abcdefghij" ++ "abcdefghij" ++
            "abcdefghij" ++ "abcdefghij" ++ "abcdefghij" ++ "\u{2026}",
        row,
    );
}

test "regular command center keeps streaming out of the dashboard and preserves shell scrollback" {
    const a = std.testing.allocator;
    var ui = try Ui.initFull(a, 64, 12, "m", "p", "/project", "main", "dark");
    defer ui.deinit();
    ui.setPiMode(true);
    ui.enableMainScreen();
    var vs = try vscreen_mod.VScreen.init(a, 64, 12);
    defer vs.deinit();
    vs.feed("shell marker\r\n");
    for (0..12) |_| vs.feed("\r\n");
    for (0..20) |_| try ui.tr.infoText("history line");
    try ui.tr.append(.{ .text = "answer in progress" });
    var raw: [65536]u8 = undefined;
    var out = TestBuf.init(&raw);
    ui.main.?.clear_scrollback = false;
    try ui.draw(&out);
    vs.feed(out.view());
    ui.main.?.clear_scrollback = true;

    const center_ui = overlay_mod.command_center;
    var center = try center_ui.Center.init(a, &.{.{ .title = "Current work", .project = "/project", .current = true }});
    defer center.deinit();
    ui.ov = .{ .kind = .session, .items = &.{}, .center = &center };
    defer ui.ov = null;
    out.clear();
    try ui.draw(&out);
    vs.feed(out.view());
    _ = try uxj11Find(vs, a, "Agent command center");
    try std.testing.expect(std.mem.indexOf(u8, out.view(), "\x1b[2J") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.view(), "\x1b[3J") == null);

    try ui.tr.append(.{ .text = " now finished" });
    out.clear();
    try ui.draw(&out);
    try std.testing.expect(std.mem.indexOf(u8, out.view(), "now finished") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.view(), "\x1b[3J") == null);
    vs.feed(out.view());
    _ = try uxj11Find(vs, a, "Agent command center");

    ui.ov = null;
    out.clear();
    try ui.draw(&out);
    try std.testing.expect(std.mem.indexOf(u8, out.view(), "\x1b[2J") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.view(), "\x1b[3J") == null);
    vs.feed(out.view());
    _ = try uxj11Find(vs, a, "answer in progress now finished");
    const doc = try vs.docText(a);
    defer a.free(doc);
    try std.testing.expect(std.mem.indexOf(u8, doc, "shell marker") != null);
    try std.testing.expect(std.mem.indexOf(u8, doc, "Agent command center") == null);
}

test "PZZ finishing and Spark model names share the border without overlap" {
    for ([_]usize{ 24, 100 }) |columns| {
        var ui = try Ui.init(std.testing.allocator, columns, 16, "demo-model-42", "acme1");
        defer ui.deinit();
        ui.setPiMode(true);
        ui.spark_editor = true;
        ui.panels.finishing_turn = true;
        try ui.drawPiBorderStatus(0, false);
        try std.testing.expect(findAsciiSeqInFrame(&ui.frm, "Finishing") != null);
        try std.testing.expectEqual(columns > 24, findAsciiSeqInFrame(&ui.frm, "demo-model-42") != null);
    }
}

test "PZZ finishing keeps the observed stop separate from a joined turn" {
    for ([_]bool{ false, true }) |pi| {
        var ui = try Ui.init(std.testing.allocator, 104, 18, "m", "p");
        defer ui.deinit();
        ui.setPiMode(pi);
        var raw: [65536]u8 = undefined;
        var out = TestBuf.init(raw[0..]);
        try ui.onProviderSeq(1, .{ .text = "ack" });
        try ui.onProviderSeq(2, .{ .stop = .{ .reason = .done } });
        try ui.draw(&out);
        try std.testing.expect(findAsciiSeqInFrame(&ui.frm, "Finishing") != null);
        try std.testing.expect(findAsciiSeqInFrame(&ui.frm, "1 turn") == null);
        try std.testing.expect(ui.needsStatusTick());
        const before = ui.spin;
        try ui.draw(&out);
        try std.testing.expect(ui.spin != before);
        if (pi) {
            const now = core.loop.RequestClock.now();
            ui.request_clock.stamp.store(now, .release);
            try ui.draw(&out);
            try std.testing.expect(findAsciiSeqInFrame(&ui.frm, "Waiting ") != null);
            ui.request_clock.stamp.store(-now, .release);
            try ui.onProviderSeq(3, .{ .text = "next" });
            try ui.draw(&out);
            try std.testing.expect(findAsciiSeqInFrame(&ui.frm, "Streaming ") != null);
            ui.request_clock.stamp.store(0, .release);
            try ui.onProviderSeq(4, .{ .stop = .{ .reason = .done } });
        }
        ui.joinedTurn();
        try std.testing.expect(!ui.needsStatusTick());
        ui.panels.run_state = .idle;
        try ui.draw(&out);
        try std.testing.expect(findAsciiSeqInFrame(&ui.frm, "Finishing") == null);
        if (!pi) try std.testing.expect(findAsciiSeqInFrame(&ui.frm, "1 turn") != null);
    }
}

test "PZZ manual compaction announces the pending request, countdown and cancellation" {
    try verifyCompactionStatus(true);
}

test "PZZ native compaction displays time left, cancel and saving states" {
    try verifyCompactionStatus(false);
}

fn verifyCompactionStatus(pi_mode: bool) !void {
    var ui = try Ui.init(std.testing.allocator, 88, 16, "m", "p");
    defer ui.deinit();
    ui.setPiMode(pi_mode);
    ui.panels.run_state = .streaming;
    ui.manual_compaction = .running;
    var raw: [65536]u8 = undefined;
    var out = TestBuf.init(raw[0..]);
    try ui.draw(&out);
    try std.testing.expect(findAsciiSeqInFrame(&ui.frm, "Compacting | Esc to stop") != null);
    const now = core.loop.RequestClock.now();
    ui.request_clock.stamp.store(now, .release);
    ui.request_clock.idle_until.store(now + 30_000, .release);
    try ui.draw(&out);
    try std.testing.expect(findAsciiSeqInFrame(&ui.frm, "Compacting ") != null);
    try std.testing.expect(findAsciiSeqInFrame(&ui.frm, "idle ") != null);
    try std.testing.expect(findAsciiSeqInFrame(&ui.frm, "Esc to stop") != null);
    ui.manual_compaction = .canceling;
    try ui.draw(&out);
    try std.testing.expect(findAsciiSeqInFrame(&ui.frm, "Canceling compaction") != null);
    try std.testing.expect(findAsciiSeqInFrame(&ui.frm, "s left") == null);
    ui.manual_compaction = .saving;
    try ui.draw(&out);
    try std.testing.expect(findAsciiSeqInFrame(&ui.frm, "Saving compaction") != null);
    try std.testing.expect(findAsciiSeqInFrame(&ui.frm, "Esc to stop") == null);
    ui.manual_compaction = .off;
    ui.panels.run_state = .idle;
    try ui.draw(&out);
    try std.testing.expect(findAsciiSeqInFrame(&ui.frm, "compaction") == null);
}

test "PZZ HTTP idle deadline keeps a countdown on narrow screens" {
    var ui = try Ui.init(std.testing.allocator, 32, 12, "m", "p");
    defer ui.deinit();
    ui.request_clock.idle_until.store(303000, .release);
    try std.testing.expectEqualStrings("Streaming idle 300s left", ui.requestStatus(-3000, 3000));
}

test "PZZ-10 a request on its way says what is left to send until the peer has it" {
    var ui = try Ui.init(std.testing.allocator, 104, 12, "m", "p");
    defer ui.deinit();
    ui.setPiMode(true);
    ui.panels.run_state = .streaming;
    ui.request_clock.idle_until.store(303_000, .release);
    ui.request_clock.unsent.store(825_344, .release);
    const text = ui.requestStatus(1000, 3000);
    try std.testing.expect(std.mem.startsWith(u8, text, "Sending 2s | 806.0KB to go | idle 300s left | "));
    try std.testing.expect(std.mem.endsWith(u8, text, " to stop"));
    // An answer can start before the whole body is acknowledged.
    try std.testing.expect(std.mem.startsWith(u8, ui.requestStatus(-1000, 3000), "Streaming 2s | idle 300s left"));
    ui.manual_compaction = .running;
    try std.testing.expect(std.mem.startsWith(u8, ui.requestStatus(1000, 3000), "Compacting 2s | 806.0KB to go | idle "));
    ui.manual_compaction = .off;

    const now = core.loop.RequestClock.now();
    ui.request_clock.stamp.store(now, .release);
    ui.request_clock.idle_until.store(now + 30_000, .release);
    var raw: [65536]u8 = undefined;
    var out = TestBuf.init(raw[0..]);
    try ui.draw(&out);
    try std.testing.expect(findAsciiSeqInFrame(&ui.frm, "806.0KB to go") != null);
    ui.request_clock.unsent.store(0, .release);
    try ui.draw(&out);
    try std.testing.expect(findAsciiSeqInFrame(&ui.frm, "Waiting ") != null);
    try std.testing.expect(findAsciiSeqInFrame(&ui.frm, "to go") == null);

    var small = try Ui.init(std.testing.allocator, 32, 12, "m", "p");
    defer small.deinit();
    small.request_clock.unsent.store(825_344, .release);
    small.request_clock.idle_until.store(303_000, .release);
    try std.testing.expectEqualStrings("Sending idle 300s left", small.requestStatus(1000, 3000));
}

test "PZZ HTTP idle timeout reports the same peer outcome as total expiry" {
    var ui = try Ui.init(std.testing.allocator, 80, 12, "m", "p");
    defer ui.deinit();
    try ui.onProvider(.{ .err = "unrelated error" });
    try std.testing.expect(!ui.peer_timeout);
    try ui.onProvider(.{ .err = "HTTP idle timeout. Retry or increase httpIdleTimeoutMs." });
    try std.testing.expect(ui.peer_timeout);
    ui.peer_timeout = false;
    try ui.onProvider(.{ .err = "Request timed out. Retry or increase retry.provider.timeoutMs." });
    try std.testing.expect(ui.peer_timeout);
}

test "PZZ deadline frames distinguish wait, stream, tool and retry on narrow terminals" {
    var ui = try Ui.init(std.testing.allocator, 32, 12, "m", "p");
    defer ui.deinit();
    ui.setPiMode(true);
    ui.panels.run_state = .streaming;
    ui.provider_timeout_ms = 7000;
    try std.testing.expectEqualStrings("Waiting 2s | 5s left", ui.requestStatus(1000, 3000));
    try std.testing.expectEqualStrings("Streaming 0s | 7s left", ui.requestStatus(-3000, 3000));
    ui.request_clock.idle_until.store(3001, .release);
    try std.testing.expectEqualStrings("Waiting 2s | idle 1s left", ui.requestStatus(1000, 3000));
    ui.request_clock.idle_until.store(9500, .release);
    try std.testing.expectEqualStrings("Waiting 2s | 5s left", ui.requestStatus(1000, 3000));
    ui.request_clock.idle_until.store(0, .release);
    ui.request_clock.stamp.store(core.loop.RequestClock.now(), .release);
    var raw: [16384]u8 = undefined;
    var out = TestBuf.init(raw[0..]);
    try ui.draw(&out);
    try std.testing.expect(findAsciiSeqInFrame(&ui.frm, "Waiting ") != null);
    try ui.startRetry(3000, 1, 3, 2000);
    try std.testing.expect(std.mem.indexOf(u8, ui.piStatusLine(false).?.message, "Waiting") == null);
    ui.endRetry();
    ui.provider_timeout_ms = null;
    try std.testing.expect(std.mem.indexOf(u8, ui.requestStatus(5000, 5000), "left") == null);
    ui.tool_since_ms = 5000;
    try std.testing.expect(std.mem.startsWith(u8, ui.requestStatus(0, 6100), "Tool 1s"));
}

test "PZZ fleet regular mode releases bottom rows on allocation failure" {
    var ui = try Ui.init(std.testing.allocator, 64, 12, "m", "p");
    defer ui.deinit();
    ui.setPiMode(true);
    ui.enableMainScreen();
    try ui.ed.insertSlice("visible row");
    // Only the temporary bottom rows use ui.alloc here. The document and
    // renderer keep their own allocators across draws.
    var raw: [16384]u8 = undefined;
    for (0..64) |offset| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = offset });
        ui.alloc = failing.allocator();
        defer ui.alloc = std.testing.allocator;
        var out = TestBuf.init(&raw);
        if (ui.drawMain(&out)) {
            try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
            try std.testing.expect(offset > 1);
            return;
        } else |err| {
            if (!failing.has_induced_failure) return err;
            try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        }
    }
    return error.MissingSuccess;
}

test "PZZ fleet narrow activity keeps urgency, timeout and remainder intact" {
    const a = std.testing.allocator;
    for ([_]bool{ false, true }) |regular| {
        var ui = try Ui.init(a, 28, 20, "m", "p");
        defer ui.deinit();
        ui.setPiMode(true);
        if (regular) ui.enableMainScreen();
        var vs = try vscreen_mod.VScreen.init(a, 28, 20);
        defer vs.deinit();
        try ui.ed.insertSlice("draft");
        var worker: core.subagents.Job = .{
            .id = @constCast("subagent-1"),
            .agent_id = @constCast("helper"),
            .prompt = "",
            .request_id = "",
            .started_ms = 10_000,
            .timeout_ms = 30_000,
            .background = true,
        };
        ui.agents.add(&worker, 37_000);
        worker.id = @constCast("subagent-2");
        ui.agents.add(&worker, 37_000);
        worker.id = @constCast("subagent-3");
        worker.ended_ms = 36_500;
        worker.timed_out = true;
        worker.state.store(@backingInt(core.subagents.JobState.err), .release);
        ui.agents.add(&worker, 37_000);
        var raw: [65536]u8 = undefined;
        var out = TestBuf.init(&raw);
        try ui.draw(&out);
        vs.feed(out.view());
        for ([_][]const u8{ "1 timed out +2", "F6", "3s left", "\u{2717} helper #3", "Timed out", "draft" }) |needle| {
            _ = try uxj11Find(vs, a, needle);
        }
        ui.agents.stop_key = "Esc";
        out.clear();
        try ui.draw(&out);
        vs.feed(out.view());
        _ = try uxj11Find(vs, a, "1 timed out");
        _ = try uxj11Find(vs, a, "F6 Esc stop");
        _ = try uxj11Find(vs, a, "draft");
    }
}

test "WORKFLOW the strip leads with the workflow's phase and progress, and names its agents by their label" {
    const a = std.testing.allocator;
    var flow: core.workflow.Flow = .{ .name = .from("review_changes"), .phase_count = 2, .phase = 1, .queued = 1 };
    flow.phases[0] = .from("Review");
    flow.phases[1] = .from("Check");
    defer flow.deinit(a);
    var done: core.subagents.Job = .{ .id = @constCast("subagent-1"), .agent_id = @constCast("agent"), .title = .from("bugs"), .prompt = "", .request_id = "", .started_ms = 0, .ended_ms = 9_900, .timeout_ms = 1_800_000, .flow = &flow, .background = true };
    done.state.store(@backingInt(core.subagents.JobState.done), .release);
    var works = done;
    works.id = @constCast("subagent-2");
    works.title = .from("check 1");
    works.ended_ms = null;
    works.state.store(@backingInt(core.subagents.JobState.running), .release);
    try flow.members.append(a, .{ .job = &done, .phase = 0 });
    try flow.members.append(a, .{ .job = &works, .phase = 1 });
    for ([_]bool{ false, true }) |regular| {
        for ([_]usize{ 28, 44, 100 }) |w| {
            var ui = try Ui.init(a, w, 20, "m", "p");
            defer ui.deinit();
            ui.setPiMode(true);
            if (regular) ui.enableMainScreen();
            var vs = try vscreen_mod.VScreen.init(a, w, 20);
            defer vs.deinit();
            ui.agents.add(&done, 10_000);
            ui.agents.add(&works, 10_000);
            ui.agents.lead(&flow);
            ui.agents.stop_key = "Esc";
            var raw: [65536]u8 = undefined;
            var out = TestBuf.init(&raw);
            try ui.draw(&out);
            vs.feed(out.view());
            _ = try uxj11Find(vs, a, "review_c");
            _ = try uxj11Find(vs, a, "check 1 #2");
            _ = try uxj11Find(vs, a, "Esc");
            // The agent that ended is in the chat entry, not here.
            try std.testing.expectError(error.TestUnexpectedResult, uxj11Find(vs, a, "bugs #1"));
            if (w == 100) _ = try uxj11Find(vs, a, "review_changes \u{b7} Check, 2 of 2 \u{b7} 1 of 3 agents done");
        }
    }
    // Between two agents the headline stays, and it goes with the workflow.
    var between: AgentActivity = .{};
    between.lead(&flow);
    try std.testing.expectEqual(@as(usize, 1), between.height(100, 40));
    flow.state.store(@backingInt(core.workflow.FlowState.done), .release);
    var over: AgentActivity = .{};
    over.lead(&flow);
    try std.testing.expectEqual(@as(usize, 0), over.height(100, 40));
}

test "PZZ agents strip gives up second lines, then agents, before it crowds the chat" {
    const a = std.testing.allocator;
    var worker: core.subagents.Job = .{
        .id = @constCast("subagent-1"),
        .agent_id = @constCast("scout"),
        .title = .from("Survey the 2026 KV cache papers and the ways they compress what they keep"),
        .prompt = "",
        .request_id = "",
        .started_ms = 0,
        .timeout_ms = 1_800_000,
        .background = true,
        .live = .{ .tool = .from("fetch_content"), .detail = .from("https://arxiv.org/html/2612.15818"), .tools = 1 },
    };
    var strip: AgentActivity = .{};
    for (0..7) |_| strip.add(&worker, 70_000);
    // Seven work, five have a row, all seven are counted.
    try std.testing.expectEqual(@as(usize, 7), strip.running());
    try std.testing.expectEqual(@as(usize, 12), strip.height(100, 40));
    try std.testing.expectEqual(@as(usize, 6), strip.height(100, 20));
    try std.testing.expectEqual(@as(usize, 6), strip.height(40, 40));
    try std.testing.expectEqual(@as(usize, 2), strip.height(100, 6));
    try std.testing.expectEqual(@as(usize, 0), strip.height(27, 40));
    // At rest nothing moves, so an idle screen is not drawn again.
    var idle: AgentActivity = .{};
    idle.step(12_345);
    try std.testing.expect(std.meta.eql(idle, AgentActivity{}));

    for ([_]usize{ 28, 44, 60, 100, 160 }) |w| {
        var frm = try frame.Frame.init(a, w, 12);
        defer frm.deinit(a);
        try strip.draw(&frm, 0, strip.height(w, 40));
        try std.testing.expect(findAsciiSeqInFrame(&frm, "scout") != null);
        try std.testing.expect(findAsciiSeqInFrame(&frm, "1m10s") != null);
        try std.testing.expectEqual(w >= 48, findAsciiSeqInFrame(&frm, "Fetching arxiv.org/html/2612.15818") != null);
        try std.testing.expectEqual(w >= 60, findAsciiSeqInFrame(&frm, "F6 details") != null);
    }
}

test "VOICE-UI status, deadline and controls stay visible beside the unsent draft" {
    const a = std.testing.allocator;
    for ([_]usize{ 28, 34, 64, 110 }) |w| for ([_]bool{ false, true }) |regular| {
        var ui = try Ui.init(a, w, 18, "m", "p");
        defer ui.deinit();
        ui.setPiMode(regular);
        if (regular) ui.enableMainScreen();
        var vs = try vscreen_mod.VScreen.init(a, w, 18);
        defer vs.deinit();
        try ui.ed.insertSlice("draft intact");
        const room = ui.transcriptHeight();
        ui.voice = .{ .phase = .listening, .seconds_left = 4, .shortcut = "Alt+I" };
        ui.voice.?.push(95);
        try std.testing.expectEqual(room - 2, ui.transcriptHeight());
        var raw: [32768]u8 = undefined;
        var out = TestBuf.init(&raw);
        try ui.draw(&out);
        vs.feed(out.view());
        for ([_][]const u8{ "Listening", "4s left", "Alt+I", "Finish", "Esc", "Cancel", "draft intact" }) |s| {
            _ = try uxj11Find(vs, a, s);
        }
        ui.voice = .{ .phase = .decoding, .seconds_left = 17 };
        out = TestBuf.init(&raw);
        try ui.draw(&out);
        vs.feed(out.view());
        _ = try uxj11Find(vs, a, "Transcribing");
        _ = try uxj11Find(vs, a, "17s max");
        ui.voice = null;
        try std.testing.expectEqual(room, ui.transcriptHeight());
    };
}

test "VOICE-UI compact countdown, silent input and stopped mic have distinct cues" {
    const a = std.testing.allocator;
    for ([_]usize{ 18, 22, 24, 64 }) |w| {
        var ui = try Ui.init(a, w, 14, "m", "p");
        defer ui.deinit();
        var vs = try vscreen_mod.VScreen.init(a, w, 14);
        defer vs.deinit();
        var raw: [32768]u8 = undefined;
        ui.voice = .{ .phase = .listening, .seconds_left = 28 };
        var out = TestBuf.init(&raw);
        try ui.draw(&out);
        vs.feed(out.view());
        _ = try uxj11Find(vs, a, "Listening");
        _ = try uxj11Find(vs, a, "28s");
        _ = try uxj11Find(vs, a, "Esc");
        if (w >= 64) {
            _ = try uxj11Find(vs, a, "No signal");
            ui.voice.?.push(100);
            out = TestBuf.init(&raw);
            try ui.draw(&out);
            vs.feed(out.view());
            try std.testing.expectError(error.TestUnexpectedResult, uxj11Find(vs, a, "No signal"));
            _ = try uxj11Find(vs, a, "█");
        }
        ui.voice = .{ .phase = .slow, .seconds_left = 240 };
        out = TestBuf.init(&raw);
        try ui.draw(&out);
        vs.feed(out.view());
        _ = try uxj11Find(vs, a, "Transcribing");
        _ = try uxj11Find(vs, a, "240s");
        if (w >= 64) _ = try uxj11Find(vs, a, "Slower CPU · Mic off");
    }
}

test "VOICE-UI small resizes keep the mic state, not an obscured editor" {
    const a = std.testing.allocator;
    var ui = try Ui.init(a, 28, 10, "m", "p");
    defer ui.deinit();
    try ui.ed.insertSlice("draft intact");
    ui.voice = .{ .phase = .listening, .seconds_left = 11 };
    for ([_]usize{ 28, 16, 3, 1, 90 }) |w| {
        try ui.resize(w, 2);
        const info = try ui.paint(false);
        try std.testing.expect(info.cursor == null);
        try std.testing.expectEqual(@as(usize, 0), info.tx_rows);
    }
    try std.testing.expectEqualStrings("draft intact", ui.editorText());
}

test "PZZ fleet live activity respects editor and queue in both layouts and expires" {
    const a = std.testing.allocator;
    for ([_]bool{ false, true }) |regular| {
        var ui = try Ui.init(a, 96, 24, "m", "p");
        defer ui.deinit();
        ui.setPiMode(true);
        if (regular) ui.enableMainScreen();
        var vs = try vscreen_mod.VScreen.init(a, 96, 24);
        defer vs.deinit();
        var draft = "pending-message".*;
        try ui.setQueueFor(&.{&draft}, &.{}, .{ .os = .posix });
        try ui.ed.insertSlice("keep this draft");
        const room = ui.transcriptHeight();
        var worker: core.subagents.Job = .{
            .id = @constCast("subagent-21"),
            .agent_id = @constCast("worker"),
            .title = .from("Read the parser"),
            .prompt = @constCast("Read the parser\nprivate detail"),
            .request_id = "",
            .started_ms = 10_000,
            .timeout_ms = 300_000,
            .background = true,
            .live = .{ .tool = .from("read"), .detail = .from("src/parser.zig"), .tools = 12, .tokens = 45_231 },
        };
        var old = core.subagents.Job{
            .id = @constCast("subagent-19"),
            .agent_id = @constCast("scout"),
            .prompt = "",
            .request_id = "",
            .started_ms = 5_000,
            .ended_ms = 12_000,
        };
        old.state.store(@backingInt(core.subagents.JobState.err), .release);
        ui.agents.add(&old, 14_000);
        ui.agents.add(&worker, 14_000);
        // A blank row, the headline, a row an agent, and what the working one does.
        try std.testing.expectEqual(room - 5, ui.transcriptHeight());
        var raw: [65536]u8 = undefined;
        var out = TestBuf.init(&raw);
        try ui.draw(&out);
        vs.feed(out.view());
        for ([_][]const u8{
            "1 agent running \u{b7} 1 failed", "F6 details",            "worker #21  Read the parser",
            "12 tools \u{b7} 45.2k \u{b7} 4s",     "Reading src/parser.zig", "\u{2717} scout #19",
            "Failed \u{b7} 7s",                 "pending-message",       "keep this draft",
        }) |needle| {
            _ = try uxj11Find(vs, a, needle);
        }
        try std.testing.expect(std.mem.indexOf(u8, out.view(), "private detail") == null);
        worker.replying.store(true, .release);
        ui.agents = .{};
        ui.agents.add(&worker, 15_000);
        out.clear();
        try ui.draw(&out);
        vs.feed(out.view());
        _ = try uxj11Find(vs, a, "Writing the answer");
        _ = try uxj11Find(vs, a, "1 agent running");
        _ = try uxj11Find(vs, a, "keep this draft");
        old.timed_out = true;
        ui.agents = .{};
        ui.agents.add(&old, 14_500);
        out.clear();
        try ui.draw(&out);
        vs.feed(out.view());
        _ = try uxj11Find(vs, a, "1 agent timed out");
        _ = try uxj11Find(vs, a, "\u{2717} scout #19");
        worker.stop_requested.store(true, .release);
        ui.agents = .{};
        ui.agents.add(&worker, 15_000);
        out.clear();
        try ui.draw(&out);
        vs.feed(out.view());
        _ = try uxj11Find(vs, a, "Stopping");
        worker.ended_ms = 16_000;
        worker.state.store(@backingInt(core.subagents.JobState.canceled), .release);
        ui.agents = .{};
        ui.agents.add(&worker, 16_000);
        out.clear();
        try ui.draw(&out);
        vs.feed(out.view());
        _ = try uxj11Find(vs, a, "1 agent stopped");
        ui.agents = .{};
        ui.agents.add(&worker, 26_000);
        try std.testing.expectEqual(room, ui.transcriptHeight());
        out.clear();
        try ui.draw(&out);
        vs.feed(out.view());
        _ = try uxj11Find(vs, a, "keep this draft");
        for (0..24) |y| {
            const row = try vs.rowText(a, y);
            defer a.free(row);
            try std.testing.expect(std.mem.indexOf(u8, row, "F6 details") == null);
        }
    }
}
