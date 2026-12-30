//! Conversation transcript: scrollable message history panel.
const std = @import("std");
const iog = @import("iog");
const core = @import("../../core.zig");
const envz = @import("../../env.zig");
const frame = @import("frame.zig");
/// The cell renderer's `rowToLine`: the one piece of `render.zig` a regular-mode
/// document needs (the alias avoids clashing with `Transcript.render`).
const row_conv = @import("render.zig");
const tool_display = @import("tool_display.zig");
const tool_view = @import("tool_view.zig");
const agent_view = @import("agent_view.zig");
/// Pi's `formatToolDuration`, the duration shape the thinking block's header
/// row reads with (UXJ-17).
const shared = @import("../../core/tools/shared.zig");
/// The word-wrap rule the transcript draws with and the tool row's visual previews count with.
const wrap = @import("wrap.zig");
const markdown = @import("markdown.zig");
const theme = @import("theme.zig");
const color_detect = @import("color_detect.zig");
const wc = @import("wcwidth.zig");

pub const Rect = frame.Rect;

/// `PAGE_SCROLL_OVERLAP` (`pi-tui/dist/tui-alt-screen.js:25`): a PageUp keeps this many rows of
/// the previous screen.
const PAGE_SCROLL_OVERLAP: usize = 4;
/// `scrollbarHideDelayMs` (`pi-tui/dist/components/scroll-view.js:36`): the "auto" scrollbar
/// disappears this long after the last scroll.
const SCROLLBAR_HIDE_DELAY_MS: i64 = 1000;
/// The jump-to-latest overlay's label (`tui-renderer.js` `scrollToEndIndicator`).
const jump_to_latest = "\u{2193} Jump to latest message \u{00b7} Ctrl+End";

const tbl = @import("table_layout.zig");
const image = @import("image.zig");

const Kind = enum { text, user, thinking, tool, err, meta, image, agent };

const ToolPhase = enum { none, call, result };

pub const AgentPhase = enum { none, running, done, err, canceled };

const LineMode = enum { wrap, ellipsis };

const Span = struct {
    start: usize, // byte offset in buf
    end: usize, // byte offset in buf
    st: frame.Style,
};

/// The lines of one block, kept across frames (IR-6).
///
/// A frame of the Pi-profile regular renderer is the whole document, so the
/// block's lines are converted once and then handed to `MainScreen` frame
/// after frame: an unchanged block costs no wrap, no cell conversion and no
/// allocation. `ids[i]` is a token that is unique for the life of `lines[i]`,
/// which is what lets `MainScreen` skip the byte compare (see
/// `MainScreen.renderIds`).
const BlockLines = struct {
    lines: [][]u8,
    ids: []u64,
    /// Compare the two inputs directly. Only the frame-wide value needs to be
    /// hashed, once per frame regardless of how many blocks are in the history.
    revision: u64 = 0,
    frame_key: u64 = 0,

    fn deinit(self: *BlockLines, alloc: std.mem.Allocator) void {
        for (self.lines) |line| alloc.free(line);
        if (self.lines.len != 0) alloc.free(self.lines);
        if (self.ids.len != 0) alloc.free(self.ids);
        self.* = undefined;
    }
};

/// A Pi-profile tool block: Pi renders the call and its result as one
/// component (`ToolExecutionComponent`), so the block keeps the call's inputs
/// and re-renders itself when the result arrives or the expansion changes.
const PiTool = struct {
    name: []u8,
    args: []u8,
    out: []u8 = &.{},
    diff: ?[]u8 = null,
    /// Pi's `result.details`, copied: CM-9's codemode row reads `calls`/`fullOutputPath`
    /// from it.
    details: ?[]u8 = null,
    has_result: bool = false,
    is_err: bool = false,
    cancelled: bool = false,
    /// UX-47/UX-22: the row is the user's own `!command` (Pi's `BashExecutionComponent`), not a
    /// tool the model called.
    user_bash: bool = false,
    /// `!!`: Pi's `colorKey = "dim"`; the output stays out of the model's context.
    exclude_from_context: bool = false,
    /// Pi's `bashExecution.exitCode`: a non-zero value prints `(exit N)`.
    exit_code: ?i64 = null,
    /// Pi's `fullOutputPath` (`bash-execution.js:88-103,180-186`): where the whole output went when
    /// it was cut to `DEFAULT_MAX_LINES`/`DEFAULT_MAX_BYTES`, so the row can say
    /// `Output truncated. Full output: <path>`.
    truncated_path: ?[]u8 = null,
    /// The Loader frame the running row was painted with (`Transcript.spin`), so a new frame
    /// repaints the spinner.
    spin: u8 = 0,
    /// CM-9: the row is showing a running tool's `onUpdate` snapshot (Pi's `options.isPartial`):
    /// the output is hidden and the timer reads `Elapsed`.
    partial: bool = false,
    /// The row follows a job of this session (`followAgent`).
    agent: AgentRow = .none,
    agent_step: u32 = 0,
    /// The job the row belongs to, once its call returned or was followed.
    job: JobId = .{},
    started_ms: ?i64 = null,
    now_ms: i64 = 0,
    expanded: bool = false,

    fn deinit(self: *PiTool, alloc: std.mem.Allocator) void {
        alloc.free(self.name);
        alloc.free(self.args);
        if (self.out.len != 0) alloc.free(self.out);
        if (self.diff) |d| alloc.free(d);
        if (self.details) |d| alloc.free(d);
        if (self.truncated_path) |p| alloc.free(p);
        alloc.destroy(self);
    }
};

const JobId = @import("../../core/short_text.zig").Short(32);

/// How a `subagent` row stands to the job its call started.
pub const AgentRow = enum { none, working, done, failed };

const Block = struct {
    seq: u64 = 0,
    kind: Kind,
    buf: std.ArrayListUnmanaged(u8),
    st: frame.Style,
    spans: std.ArrayListUnmanaged(Span) = .empty,
    tool_gid: u64 = 0,
    tool_phase: ToolPhase = .none,
    agent_phase: AgentPhase = .none,
    agent_run_id: u64 = 0,
    line_mode: LineMode = .wrap,
    /// A transient status line (Pi's `StatusIndicator`), replaced in place and removed when done.
    status: bool = false,
    /// Cached wrapped row count for (width, content).
    /// Two slots: the full width and the scrollbar-reduced width.
    rows_valid: [2]bool = .{ false, false },
    rows_w: [2]usize = .{ 0, 0 },
    rows_key: [2]u64 = .{ 0, 0 },
    rows: [2]usize = .{ 0, 0 },
    rows_next: u1 = 0,
    /// Pi's `showStatus` line: replaced in place by the next status message.
    pi_status: bool = false,
    /// UX-46b: this block is one of pi's chat-container *documents* — the
    /// `DynamicBorder` + `Markdown` pairs (`handleHotkeysCommand`) whose rules
    /// span the whole terminal. pi's chat container has no padding of its own:
    /// every column of padding such a component has is the component's own
    /// (`Markdown`'s `leftMargin`, `ThemedText`'s `paddingX`), so the block is
    /// drawn at the transcript's full width with no left padding.
    document: bool = false,
    /// The startup crest (`startup_anim.zig`): the controller finds the block
    /// by this mark to draw the intro's frames and to re-centre it on a
    /// resize. No other block has it, and a replayed transcript has none.
    crest: bool = false,
    /// The Pi-profile tool state of this block, when it is a tool block.
    pi_tool: ?*PiTool = null,
    /// IR-6: the revision of everything the painters read (`buf`, `spans`,
    /// `st`, `pi_tool`). Every write to one of them must bump it with
    /// `touch()`; the line cache trusts it instead of hashing the text every
    /// frame.
    rev: u64 = 1,
    /// IR-6: this block's lines at the width and theme in `cache.frame_key`.
    cache: ?BlockLines = null,
    /// UXJ-4: this error block starts with the retry header row, and
    /// `retry_head_len` is the length of that row's text in `buf`.
    retry_header: bool = false,
    retry_head_len: usize = 0,
    /// UXJ-17: a thinking block's clock. `thinking_started_ms` is when its
    /// first delta arrived (null for a block replayed from a session, which
    /// has no clock), `thinking_ended_ms` when the run ended (null while it
    /// streams), and `thinking_ms` the reading its header row shows.
    thinking_started_ms: ?i64 = null,
    thinking_ended_ms: ?i64 = null,
    thinking_ms: i64 = 0,

    /// Count one change of the block's painted state.
    fn touch(self: *Block) void {
        self.rev +%= 1;
    }

    /// Drop the cached lines (the next frame repaints the block).
    fn dropLines(self: *Block, alloc: std.mem.Allocator) void {
        if (self.cache) |*c| c.deinit(alloc);
        self.cache = null;
    }

    pub fn deinit(self: *Block, alloc: std.mem.Allocator) void {
        self.dropLines(alloc);
        if (self.pi_tool) |t| t.deinit(alloc);
        self.spans.deinit(alloc);
        self.buf.deinit(alloc);
    }

    pub fn text(self: *const Block) []const u8 {
        return self.buf.items;
    }

    fn styleAt(self: *const Block, pos: usize) frame.Style {
        for (self.spans.items) |s| {
            if (s.start > pos) break; // spans sorted by start
            if (pos >= s.start and pos < s.end) return s.st;
        }
        return self.st;
    }

    fn hasSpans(self: *const Block) bool {
        return self.spans.items.len > 0;
    }
};

pub const ImageRef = struct {
    path: []const u8, // borrowed from block
    y: usize, // screen row
    w: usize, // available width
};

pub const RetryStatus = struct {
    start_ms: i64,
    attempt: u32,
    max: u32,
    delay_ms: u64,

    /// `Math.ceil(delayMs / 1000)` at the start, one less per elapsed second (countdown-timer.js).
    pub fn secondsLeft(self: RetryStatus, now_ms: i64) u64 {
        const total: u64 = (self.delay_ms + 999) / 1000;
        const elapsed: u64 = if (now_ms > self.start_ms) @intCast(@divFloor(now_ms - self.start_ms, 1000)) else 0;
        return if (elapsed >= total) 0 else total - elapsed;
    }

    pub fn text(self: RetryStatus, buf: []u8, now_ms: i64, stop_key: []const u8) []const u8 {
        return std.fmt.bufPrint(buf, "Retrying ({d}/{d}) in {d}s... ({s} to cancel)", .{ self.attempt, self.max, self.secondsLeft(now_ms), stop_key }) catch buf[0..0];
    }
};

/// One part of a block: the text and the style it is drawn with.
pub const Part = struct {
    text: []const u8,
    st: frame.Style = .{},
};

/// One frame of the whole conversation, as terminal lines (IR-6).
///
/// `lines` are borrowed from the per-block cache, so an unchanged block is
/// reused as is: no wrap, no cell conversion, no allocation, and identical
/// pointers from frame to frame. `ids[i]` is the identity of `lines[i]` for the
/// life of that buffer — `MainScreen.renderIds` uses it to skip the byte
/// compare, and a non-zero token promises that the bytes of that buffer never
/// change while the token exists.
pub const LineList = struct {
    alloc: std.mem.Allocator,
    lines: std.ArrayListUnmanaged([]const u8) = .empty,
    ids: std.ArrayListUnmanaged(u64) = .empty,
    /// What the last `renderLines` call did (IR-6 test hook): `built` is the
    /// number of blocks painted from scratch, `hit` the number served from the
    /// cache. The sum is the number of visible blocks.
    stats: Stats = .{},
    /// Blocks painted while the cache was bypassed: their lines are owned here
    /// until the next frame (with the cache on, the block owns them).
    deferred: std.ArrayListUnmanaged(BlockLines) = .empty,

    pub const Stats = struct {
        built: usize = 0,
        hit: usize = 0,
    };

    /// The token of a line the cache does not own (the bottom block of the
    /// document, which is built fresh every frame). `MainScreen` compares those
    /// lines' bytes.
    pub const uncached_id: u64 = 0;

    /// The token of a gap row between two blocks: always the empty line, so
    /// the token can be a constant (and `MainScreen` can reuse the buffer it
    /// adopted last frame for it).
    pub const gap_id: u64 = 1;

    pub fn init(alloc: std.mem.Allocator) LineList {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *LineList) void {
        self.dropDeferred();
        self.deferred.deinit(self.alloc);
        self.lines.deinit(self.alloc);
        self.ids.deinit(self.alloc);
        self.* = undefined;
    }

    /// Empty the list but keep its buffers: a steady-state frame allocates
    /// nothing for the document's line index (IR-6 "bounded allocation").
    pub fn clearRetainingCapacity(self: *LineList) void {
        self.dropDeferred();
        self.lines.clearRetainingCapacity();
        self.ids.clearRetainingCapacity();
    }

    pub fn count(self: *const LineList) usize {
        return self.lines.items.len;
    }

    pub fn appendLine(self: *LineList, text: []const u8, id: u64) std.mem.Allocator.Error!void {
        try self.lines.append(self.alloc, text);
        try self.ids.append(self.alloc, id);
    }

    /// Take ownership of a block's painted lines for the life of this list
    /// (used when the block's cache is bypassed).
    pub fn retain(self: *LineList, lines: [][]u8, ids: []u64) std.mem.Allocator.Error!void {
        try self.deferred.append(self.alloc, .{ .lines = lines, .ids = ids });
    }

    fn dropDeferred(self: *LineList) void {
        for (self.deferred.items) |*d| d.deinit(self.alloc);
        self.deferred.clearRetainingCapacity();
    }
};

/// What a `renderLines` pass paints with.
pub const LineOpts = struct {
    /// The document width: the terminal's columns.
    width: usize,
    /// `MainScreen.prev_viewport_top`: the first line index still on the
    /// terminal screen. A block that starts above it is scrollback, so its
    /// running-tool clock is frozen (risk R-2).
    viewport_top: usize = 0,
    /// The frame's clock (Pi's `Date.now()`), used for the `Elapsed N.Ns` line
    /// of a running tool.
    now_ms: i64 = 0,
    /// The colour depth the lines are encoded in (`Ui.color_depth`); a depth
    /// change invalidates every cached line.
    cap: color_detect.ColorDepth = .truecolor,
    /// Paint every block and keep nothing (the `PZ_NO_LINE_CACHE=1` bypass;
    /// tests use it to prove the cache is invisible).
    no_cache: bool = false,
};

pub const Scrollbar = enum { auto, always, hidden };

pub const Transcript = struct {
    alloc: std.mem.Allocator,
    retry_buf: [96]u8 = undefined,
    blocks: std.ArrayListUnmanaged(Block) = .empty,
    next_seq: u64 = 1,
    md: markdown.Renderer = .{},
    scroll_off: usize = 0,
    show_tools: bool = true,
    show_thinking: bool = true,
    /// UXJ-18: a finished thinking block is one dim `Thought for 12.4s · …`
    /// row unless this is set — the second state of the thinking toggle. A
    /// block that is still streaming is always drawn in full.
    thinking_expanded: bool = false,
    /// A session being replayed has no wall clock for the blocks it shows, so
    /// its thinking rows say `Thought` without a time.
    replay: bool = false,
    /// Pi-profile mode: Pi draws no scrollbar over the chat viewport (UX-20).
    pi: bool = false,
    pi_scrollbar: Scrollbar = .auto,
    /// Pi's regular mode (`--tui-mode regular` with a Pi profile): there is no
    /// absolute cursor addressing, so an image block cannot be painted and
    /// degrades to its one-line placeholder (plan D3, IR-7).
    regular: bool = false,
    img_refs: [8]ImageRef = undefined,
    img_ref_n: u8 = 0,
    retry: ?RetryStatus = null,
    retry_stop_key: []const u8 = "escape",
    /// IR-6: one row of cells shared by every regular-mode cache miss.
    line_frame: ?frame.Frame = null,
    /// IR-6: the next line identity token; never reused within a session, so a
    /// stale token can only come from a line that is still alive.
    next_line_id: u64 = 2,
    /// `PZ_NO_LINE_CACHE=1` at `init`: paint every block every frame and keep
    /// nothing (the cache's safety valve).
    no_line_cache: bool = false,
    /// P18: the owner's `pi-spark` package replaces the `write` presentation
    /// (`src/features/write/index.ts:130-166`).
    spark_write: bool = false,
    /// CM-9: the width the last frame drew the tool rows at (Pi's `render(width)`), so a row whose
    /// preview is cut by *visual* lines (`codemode`) can be re-cut when the terminal is resized.
    /// 0 means no frame has been drawn yet: the row then counts logical lines.
    tool_width: usize = 0,
    /// The composer's spinner frame (`Ui.spin`), so a running `!command` shows Pi's Loader
    /// animation (`bash-execution.js:56`).
    spin: u8 = 0,
    /// Pi's `outputPad` (`Text`'s `paddingX`), the column a `!command` row's header, output and
    /// status start in (`bash-execution.js:151,157-186`): pi's setting, default 1
    /// (`core/settings-defaults.js:52`), read at startup (`readPiRunSettings`). Every other row
    /// ignores it; a native run's `!cmd` is a tool row and never reads it.
    output_pad: u8 = 1,
    /// The wall clock of the last scroll, for Pi's transient scrollbar
    /// (`scroll-view.js:104-125`: it hides 1000 ms after the last scroll).
    scrollbar_ms: i64 = 0,
    /// The auto scrollbar is on the displayed frame until this deadline.
    scrollbar_hide_at: ?i64 = null,

    pub fn scrollbarRepaintIn(self: *const Transcript, now_ms: i64) ?u32 {
        const deadline = self.scrollbar_hide_at orelse return null;
        return @intCast(std.math.clamp(deadline -| now_ms, 0, SCROLLBAR_HIDE_DELAY_MS));
    }

    pub fn scrollUp(self: *Transcript, n: usize) void {
        self.scroll_off +|= n;
        self.scrollbar_ms = iog.unixMilli();
    }

    pub fn scrollDown(self: *Transcript, n: usize) void {
        if (n >= self.scroll_off) {
            self.scroll_off = 0;
        } else {
            self.scroll_off -= n;
        }
        self.scrollbar_ms = iog.unixMilli();
    }

    /// Scroll to the very top; render clamps the offset to the real maximum.
    pub fn scrollToTop(self: *Transcript) void {
        self.scroll_off = std.math.maxInt(usize) / 2;
        self.scrollbar_ms = iog.unixMilli();
    }

    pub fn scrollToBottom(self: *Transcript) void {
        self.scroll_off = 0;
    }

    /// UX-50: the rows one PageUp/PageDown moves in Pi's full-screen layout.
    ///
    /// `tui-alt-screen.js:561-571`: `this.scrollBy(±Math.max(1, viewportHeight - PAGE_SCROLL_OVERLAP))`
    /// with `PAGE_SCROLL_OVERLAP = 4` (`tui-alt-screen.js:25`), so a 40-row terminal whose chat
    /// viewport is 19 rows moves 15 rows and keeps four rows of overlap.
    pub fn pageLines(viewport_h: usize) usize {
        return @max(1, viewport_h -| PAGE_SCROLL_OVERLAP);
    }

    fn piScrollbarVisible(self: *const Transcript, total: usize, view_h: usize, now_ms: i64) bool {
        return switch (self.pi_scrollbar) {
            .always => true,
            .hidden => false,
            .auto => total > view_h and self.scroll_off > 0 and now_ms - self.scrollbar_ms < SCROLLBAR_HIDE_DELAY_MS,
        };
    }

    /// A permanent scrollbar owns its column even when everything fits.
    fn viewportTextWidth(self: *const Transcript, width: usize) usize {
        return if (self.pi and self.pi_scrollbar == .always and width > 1) width - 1 else width;
    }

    /// Which way the prompt navigation goes.
    pub const PromptDir = enum { previous, next };

    /// The geometry of the transcript viewport: the same numbers the render
    /// pass uses, so a scroll lands where the render expects it.
    const Geometry = struct {
        total: usize,
        text_w: usize,
        /// The column the transcript reserves as left padding (UX-46b).
        pad: usize,
        max_skip: usize,
        /// The number of rendered lines that are skipped at the top of the
        /// view, counted from the top of the transcript.
        cur_skip: usize,
    };

    fn geometry(self: *const Transcript, rect_w: usize, rect_h: usize) Geometry {
        const pad: usize = if (rect_w > 2) 1 else 0;
        const avail_w = self.viewportTextWidth(rect_w - pad);
        const bar_w: usize = if (!self.pi and avail_w >= 2) 1 else 0;
        const count_w = avail_w - bar_w;
        var total: usize = 0;
        var prev_vis: ?*const Block = null;
        for (self.blocks.items) |*b| {
            if (!self.blockVisible(b)) continue;
            const rows = self.blockLineCount(b, blockWidth(b, count_w, pad));
            if (rows == 0) continue;
            if (prev_vis) |prev| {
                if (needsGap(prev, b)) total += 1;
            }
            total += rows;
            prev_vis = b;
        }
        const has_bar = total > rect_h and bar_w > 0;
        const text_w = if (has_bar) count_w else avail_w;
        const max_skip = if (total > rect_h) total - rect_h else 0;
        const clamped_off = @min(self.scroll_off, max_skip);
        const cur_skip = if (self.scroll_off == 0)
            max_skip
        else if (max_skip > clamped_off)
            max_skip - clamped_off
        else
            0;
        return .{
            .total = total,
            .text_w = text_w,
            .pad = pad,
            .max_skip = max_skip,
            .cur_skip = cur_skip,
        };
    }

    /// Scroll so that the previous or next user prompt sits at the top of the
    /// view. Returns false when there is no such prompt (KEY2-05).
    pub fn scrollToPrompt(self: *Transcript, dir: PromptDir, rect_w: usize, rect_h: usize) bool {
        if (rect_w == 0 or rect_h == 0) return false;
        const g = self.geometry(rect_w, rect_h);
        if (g.total == 0) return false;
        var target: ?usize = null;
        var off: usize = 0;
        var prev_rendered: ?*const Block = null;
        for (self.blocks.items) |*b| {
            if (!self.blockVisible(b)) continue;
            const rows = self.blockLineCount(b, blockWidth(b, g.text_w, g.pad));
            if (rows == 0) continue;
            if (prev_rendered != null and needsGap(prev_rendered.?, b)) off += 1;
            if (b.kind == .user) {
                switch (dir) {
                    // The last prompt above the top of the view.
                    .previous => {
                        if (off < g.cur_skip) target = off;
                    },
                    // The first prompt below the top of the view.
                    .next => {
                        if (off > g.cur_skip and target == null) target = off;
                    },
                }
            }
            off += rows;
            prev_rendered = b;
        }
        const t = target orelse return false;
        self.scroll_off = if (g.max_skip > t) g.max_skip - t else 0;
        return true;
    }

    /// Scroll to the next block that holds the needle. The search starts
    /// below the top of the view and wraps around (KEY2-04).
    pub fn scrollToMatch(self: *Transcript, needle: []const u8, rect_w: usize, rect_h: usize) bool {
        if (needle.len == 0 or rect_w == 0 or rect_h == 0) return false;
        const g = self.geometry(rect_w, rect_h);
        if (g.total == 0) return false;
        var first: ?usize = null;
        var next: ?usize = null;
        var off: usize = 0;
        var prev_rendered: ?*const Block = null;
        for (self.blocks.items) |*b| {
            if (!self.blockVisible(b)) continue;
            const rows = self.blockLineCount(b, blockWidth(b, g.text_w, g.pad));
            if (rows == 0) continue;
            if (prev_rendered != null and needsGap(prev_rendered.?, b)) off += 1;
            if (std.mem.indexOf(u8, b.text(), needle) != null) {
                if (first == null) first = off;
                if (off > g.cur_skip and next == null) next = off;
            }
            off += rows;
            prev_rendered = b;
        }
        const t = next orelse first orelse return false;
        self.scroll_off = if (g.max_skip > t) g.max_skip - t else 0;
        return true;
    }

    pub const AppendError = std.mem.Allocator.Error || error{InvalidUtf8};
    pub const RenderError = frame.Frame.PosError || error{InvalidUtf8};

    /// Start a new document with the live presentation options. The screen and
    /// status owners still hold identities from the previous document.
    pub fn emptyForReplay(self: *const Transcript, alloc: std.mem.Allocator) Transcript {
        return .{
            .alloc = alloc,
            .next_seq = self.next_seq,
            .next_line_id = self.next_line_id,
            .show_tools = self.show_tools,
            .show_thinking = self.show_thinking,
            .thinking_expanded = self.thinking_expanded,
            .pi = self.pi,
            .pi_scrollbar = self.pi_scrollbar,
            .regular = self.regular,
            .retry_stop_key = self.retry_stop_key,
            .no_line_cache = self.no_line_cache,
            .spark_write = self.spark_write,
            .output_pad = self.output_pad,
            .tool_width = self.tool_width,
        };
    }

    pub fn init(alloc: std.mem.Allocator) Transcript {
        return .{
            .alloc = alloc,
            // Risk-mitigation switch (plan IR-6 "safety rule"): a run that
            // suspects the cache can turn it off without a rebuild.
            // `PZ_NO_LINE_CACHE=1` (any value but "0" or empty) bypasses it.
            .no_line_cache = if (envz.getenv("PZ_NO_LINE_CACHE")) |v|
                v.len != 0 and !std.mem.eql(u8, v, "0")
            else
                false,
        };
    }

    pub fn deinit(self: *Transcript) void {
        for (self.blocks.items) |*b| b.deinit(self.alloc);
        self.blocks.deinit(self.alloc);
        if (self.line_frame) |*f| f.deinit(self.alloc);
        self.* = undefined;
    }

    pub fn count(self: *const Transcript) usize {
        return self.blocks.items.len;
    }

    pub fn append(self: *Transcript, ev: core.providers.Event) AppendError!void {
        return self.appendSeqAt(self.takeSeq(), ev, iog.unixMilli());
    }

    pub fn appendSeq(self: *Transcript, seq: u64, ev: core.providers.Event) AppendError!void {
        return self.appendSeqAt(seq, ev, iog.unixMilli());
    }

    /// Append with an explicit clock: the Pi-profile tool blocks need the wall
    /// clock of the call and of its result for Pi's `Took N.Ns` line.
    pub fn appendSeqAt(self: *Transcript, seq: u64, ev: core.providers.Event, now_ms: i64) AppendError!void {
        // UXJ-17: a thinking run ends with the first event that is not a
        // thinking delta (a text delta, a tool call, the turn's stop): its
        // clock is latched there and the header keeps the duration it reached.
        if (ev != .thinking) self.closeThinking(now_ms);
        switch (ev) {
            .text => |t| {
                // Coalesce consecutive text events
                if (self.blocks.items.len > 0) {
                const last = &self.blocks.items[self.blocks.items.len - 1];
                if (last.kind == .text and last.seq <= seq) {
                    const safe = try frame.sanitizeUtf8(self.alloc, t);
                    defer self.alloc.free(safe);
                    try appendNormalized(self.alloc, &last.buf, safe);
                    last.touch();
                    return;
                }
                }
                _ = try self.pushBlock(seq, .text, t, .{});
            },
            .thinking => |t| {
                // Coalesce consecutive thinking events
                if (self.blocks.items.len > 0) {
                const last = &self.blocks.items[self.blocks.items.len - 1];
                if (last.kind == .thinking and last.seq <= seq) {
                    const safe = try frame.sanitizeUtf8(self.alloc, t);
                    defer self.alloc.free(safe);
                    try appendNormalized(self.alloc, &last.buf, safe);
                    last.touch();
                    return;
                }
                }
                const idx = try self.pushBlock(seq, .thinking, t, theme.get().applyFg(.{ .italic = true }, .thinking_text));
                // UXJ-17: the block's clock starts with its first delta, and
                // it is latched when the run ends. A replayed session has no
                // clock: its block is finished from the start and its row
                // shows no time.
                const b = &self.blocks.items[idx];
                if (self.replay) {
                    b.thinking_ended_ms = now_ms;
                } else {
                    b.thinking_started_ms = now_ms;
                }
            },
            .tool_call => |tc| {
                if (self.pi) {
                    try self.appendPiToolCall(seq, tc, now_ms);
                    return;
                }
                // Format like pi: " $ command args" for bash,
                // " $ tool_name path" for file tools, etc.
                const display = fmtToolCall(self.alloc, tc.name, tc.args) catch
                    try std.fmt.allocPrint(self.alloc, " $ {s}", .{tc.name});
                defer self.alloc.free(display);
                const idx = try self.pushBlock(seq, .tool, display, theme.get().style(.dim, .{ .bg = .tool_pending_bg }));
                if (std.mem.eql(u8, tc.name, "bash")) {
                    self.blocks.items[idx].line_mode = .ellipsis;
                }
                self.tagToolAt(idx, toolGroup(tc.id), .call);
            },
            .tool_result => |tr| {
                if (self.pi) {
                    try self.appendPiToolResult(seq, tr, now_ms);
                    return;
                }
                const gid = toolGroup(tr.id);
                self.setToolCallStatus(gid, tr.is_err);
                if (tr.is_err) {
                    const idx = try self.pushAnsi(seq, .err, "", .{}, tr.output, .{
                        .fg = theme.get().err,
                        .bg = theme.get().tool_error_bg,
                    });
                    self.tagToolAt(idx, gid, .result);
                } else {
                    // Show result with collapsing like pi
                    const idx = try self.pushToolResult(seq, tr.output);
                    self.tagToolAt(idx, gid, .result);
                }
            },
            .err => |t| {
                // Pi's assistant message error line: ` Error: <msg>` with the
                // error colour and no background (assistant-message.js
                // updateContent). Native pz keeps its `[err]` prefix.
                //
                // UXJ-4: the text behind the prefix is the provider's own body
                // (usually a JSON document), so it is drawn dim: the line keeps
                // the prefix's colour and stops shouting the whole payload.
                const th = theme.get();
                if (self.pi) {
                    _ = try self.pushProviderError(seq, "Error: ", t, .{ .fg = th.err }, .{ .fg = th.dim });
                } else {
                    _ = try self.pushProviderError(seq, "[err] ", t, .{
                        .fg = th.err,
                        .bold = true,
                        .bg = th.tool_error_bg,
                    }, .{ .fg = th.dim, .bg = th.tool_error_bg });
                }
            },
            // Usage and stop are tracked in panels, not shown in transcript
            .usage => {},
            .stop => |st| {
                // Pi's AssistantMessageComponent appends `Operation aborted` in
                // the error colour after the partial content when a turn is
                // aborted (assistant-message.js updateContent).
                if (st.reason == .canceled) {
                    _ = try self.pushBlock(seq, .err, "Operation aborted", .{ .fg = theme.get().err });
                }
            },
        }
    }

    pub fn userText(self: *Transcript, t: []const u8) AppendError!void {
        _ = try self.pushBlock(self.takeSeq(), .user, t, .{ .bg = theme.get().user_msg_bg });
    }

    pub fn infoText(self: *Transcript, t: []const u8) AppendError!void {
        _ = try self.pushBlock(self.takeSeq(), .meta, t, theme.get().style(.dim, .{}));
    }

    /// A pi chat-container document (`DynamicBorder` + `Markdown`, e.g. the
    /// `/hotkeys` screen): drawn at the transcript's full width, without the
    /// one-column left padding a chat message takes (UX-46b).
    ///
    /// pi adds those components to `this.chatContainer` directly
    /// (`handleHotkeysCommand`, `interactive-mode.js:5765-5771`) and the
    /// container adds no padding: `DynamicBorder` draws
    /// `"─".repeat(Math.max(1, width))` (`dynamic-border.js`) from the first
    /// column, and the `Markdown` row's only left column is its own
    /// `leftMargin = " ".repeat(this.paddingX)` (`markdown.js:253-262`).
    pub fn documentText(self: *Transcript, t: []const u8) AppendError!void {
        const idx = try self.pushBlock(self.takeSeq(), .meta, t, theme.get().style(.dim, .{}));
        self.blocks.items[idx].document = true;
    }

    /// A pi chat-container document whose text carries its own SGR spans: pi's
    /// `/changelog` title is `theme.bold(theme.fg("accent", "What's New"))`
    /// (`modes/interactive/interactive-mode.js:5645`), and its markdown body is
    /// drawn in the terminal's own colours (`Markdown(changelogMarkdown, 1, 1,
    /// …)`). The block is a full-width document like `documentText`; the
    /// escaped text becomes spans the way `infoAnsi` parses a styled info block.
    pub fn documentAnsi(self: *Transcript, t: []const u8) AppendError!void {
        const idx = try self.pushAnsi(self.takeSeq(), .meta, "", .{}, t, .{});
        self.blocks.items[idx].document = true;
    }

    /// Drop the most recent block. The editor echoes every submitted line, and
    /// pi's selectors are opened instead of echoed: `/tree`, `/fork` and the
    /// provider menus take the line off the transcript again.
    pub fn dropLastBlock(self: *Transcript) void {
        if (self.blocks.items.len == 0) return;
        var b = self.blocks.pop().?;
        b.deinit(self.alloc);
    }

    /// Drop the editor's echo of the line it just submitted, when that echo is the last block.
    ///
    /// Pi's `handleBashCommand` (`interactive-mode.js:5827-5897`) adds a `BashExecutionComponent`
    /// and records a `bashExecution` message; the typed `!command` line itself never becomes a
    /// user message. Returns whether a block was dropped.
    pub fn dropLastUserEcho(self: *Transcript) bool {
        if (self.blocks.items.len == 0) return false;
        if (self.blocks.items[self.blocks.items.len - 1].kind != .user) return false;
        self.dropLastBlock();
        return true;
    }

    /// A meta block whose text carries its own SGR spans (pi's ThemedText
    /// blocks, e.g. Session Info): the block's own style is the terminal
    /// default, so a `\x1b[0m` in the text ends the span instead of returning
    /// to the dim body colour.
    pub fn infoAnsi(self: *Transcript, t: []const u8) AppendError!void {
        _ = try self.pushAnsi(self.takeSeq(), .meta, "", .{}, t, .{});
    }

    pub fn styledText(self: *Transcript, t: []const u8, st: frame.Style) AppendError!void {
        _ = try self.pushBlock(self.takeSeq(), .meta, t, st);
    }

    /// Push one meta block whose parts carry their own styles.
    ///
    /// The parts are joined into one block, so the block is one paragraph:
    /// the lines of a header stay next to each other, the way pi prints
    /// them. A part may hold a newline: the block then has that many lines.
    pub fn pushParts(self: *Transcript, parts: []const Part) AppendError!void {
        _ = try self.pushPartsIndex(parts);
    }

    pub fn pushPartsIndex(self: *Transcript, parts: []const Part) AppendError!usize {
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        errdefer buf.deinit(self.alloc);
        var spans: std.ArrayListUnmanaged(Span) = .empty;
        errdefer spans.deinit(self.alloc);
        for (parts) |part| {
            const safe = try frame.sanitizeUtf8(self.alloc, part.text);
            defer self.alloc.free(safe);
            const start = buf.items.len;
            try appendNormalized(self.alloc, &buf, safe);
            if (!part.st.isDefault()) {
                try spans.append(self.alloc, .{ .start = start, .end = buf.items.len, .st = part.st });
            }
        }
        return self.insertBlock(.{
            .seq = self.takeSeq(),
            .kind = .meta,
            .buf = buf,
            .st = .{},
            .spans = spans,
        });
    }

    /// Push the startup crest: one block of styled parts, drawn at the
    /// transcript's full width without the padding column (the crest centres
    /// itself in that width) and marked so `crestIndex` finds it.
    pub fn pushCrest(self: *Transcript, parts: []const Part) AppendError!void {
        const idx = try self.pushPartsIndex(parts);
        self.blocks.items[idx].document = true;
        self.blocks.items[idx].crest = true;
    }

    /// The index of the crest block, if the transcript has one.
    pub fn crestIndex(self: *const Transcript) ?usize {
        for (self.blocks.items, 0..) |*b, i| {
            if (b.crest) return i;
        }
        return null;
    }

    pub fn replaceBlockParts(self: *Transcript, idx: usize, parts: []const Part) AppendError!void {
        if (idx >= self.blocks.items.len) return;
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        errdefer buf.deinit(self.alloc);
        var spans: std.ArrayListUnmanaged(Span) = .empty;
        errdefer spans.deinit(self.alloc);
        for (parts) |part| {
            const safe = try frame.sanitizeUtf8(self.alloc, part.text);
            defer self.alloc.free(safe);
            const start = buf.items.len;
            try appendNormalized(self.alloc, &buf, safe);
            if (!part.st.isDefault()) {
                try spans.append(self.alloc, .{ .start = start, .end = buf.items.len, .st = part.st });
            }
        }
        const b = &self.blocks.items[idx];
        b.buf.deinit(self.alloc);
        b.spans.deinit(self.alloc);
        b.buf = buf;
        b.spans = spans;
        b.rows_valid = .{ false, false };
        b.dropLines(self.alloc);
        b.touch();
    }

    /// Pi's `showError`: an error line in the chat.
    pub fn showError(self: *Transcript, t: []const u8) AppendError!void {
        try self.styledText(t, .{ .fg = theme.get().err });
    }

    /// `RetryStatusIndicator`: `Retrying (a/m) in Ns... (escape to cancel)`, counting down once a second.
    pub fn startRetry(self: *Transcript, now_ms: i64, attempt: u32, max: u32, delay_ms: u64) AppendError!void {
        self.retry = .{ .start_ms = now_ms, .attempt = attempt, .max = max, .delay_ms = delay_ms };
        try self.setStatus(self.retry.?.text(&self.retry_buf, now_ms, self.retry_stop_key));
    }

    /// Re-render the countdown when a second has passed; true when the text changed.
    pub fn tickRetry(self: *Transcript, now_ms: i64) AppendError!bool {
        const r = self.retry orelse return false;
        const t = r.text(&self.retry_buf, now_ms, self.retry_stop_key);
        for (self.blocks.items) |*b| if (b.status) {
            if (std.mem.eql(u8, b.text(), t)) return false;
        };
        try self.setStatus(t);
        return true;
    }

    /// `auto_retry_end`: the indicator goes away.
    pub fn endRetry(self: *Transcript) void {
        self.retry = null;
        var i = self.blocks.items.len;
        while (i > 0) {
            i -= 1;
            if (self.blocks.items[i].status) {
                var b = self.blocks.orderedRemove(i);
                b.deinit(self.alloc);
            }
        }
    }

    /// UXJ-4: put the retry header of a provider failure in front of the last
    /// error block: `provider error · retrying <attempt>/<max>`, dim.
    ///
    /// The loop reports the retry after the failure it retries, so the header
    /// is written into that failure's block, above Pi's own `Error: <msg>`
    /// line. It lives in the block's buffer (with a span for its style), so
    /// the line cache sees one change and the frame repaints it once.
    pub fn retryHeader(self: *Transcript, attempt: u32, max: u32) AppendError!void {
        const idx = self.lastErrorBlock() orelse return;
        if (self.blocks.items[idx].retry_header) return;
        var buf: [64]u8 = undefined;
        const head = std.fmt.bufPrint(&buf, "provider error · retrying {d}/{d}", .{ attempt, max }) catch return;
        try self.writeRetryHeader(idx, head);
    }

    /// UXJ-4: the loop stopped retrying, so the last header says so instead of
    /// promising one more attempt.
    pub fn retryGaveUp(self: *Transcript, attempt: u32) void {
        var i = self.blocks.items.len;
        while (i > 0) {
            i -= 1;
            if (!self.blocks.items[i].retry_header) continue;
            var buf: [64]u8 = undefined;
            const head = if (attempt == 1)
                std.fmt.bufPrint(&buf, "provider error · gave up after 1 try", .{}) catch return
            else
                std.fmt.bufPrint(&buf, "provider error · gave up after {d} tries", .{attempt}) catch return;
            self.writeRetryHeader(i, head) catch {};
            return;
        }
    }

    /// The last error block of the transcript: the failure a retry heads.
    fn lastErrorBlock(self: *Transcript) ?usize {
        var i = self.blocks.items.len;
        while (i > 0) {
            i -= 1;
            if (self.blocks.items[i].kind == .err) return i;
        }
        return null;
    }

    /// Write (or rewrite) the header row in front of the error block `idx`.
    /// The body keeps its own spans: they move by the difference between the
    /// old and the new header row.
    fn writeRetryHeader(self: *Transcript, idx: usize, head: []const u8) AppendError!void {
        const b = &self.blocks.items[idx];
        const old_len = b.retry_head_len;
        const body_off: usize = if (b.retry_header) old_len + 1 else 0;
        const new_off = head.len + 1;
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        errdefer buf.deinit(self.alloc);
        try buf.appendSlice(self.alloc, head);
        try buf.append(self.alloc, '\n');
        try buf.appendSlice(self.alloc, b.buf.items[body_off..]);
        var spans: std.ArrayListUnmanaged(Span) = .empty;
        errdefer spans.deinit(self.alloc);
        try spans.append(self.alloc, .{ .start = 0, .end = head.len, .st = theme.get().style(.dim, .{}) });
        for (b.spans.items) |s| {
            if (b.retry_header and s.start == 0 and s.end == old_len) continue; // the old header row
            try spans.append(self.alloc, .{
                .start = s.start - body_off + new_off,
                .end = s.end - body_off + new_off,
                .st = s.st,
            });
        }
        b.buf.deinit(self.alloc);
        b.buf = buf;
        b.spans.deinit(self.alloc);
        b.spans = spans;
        b.retry_header = true;
        b.retry_head_len = head.len;
        b.touch();
    }

    fn setStatus(self: *Transcript, t: []const u8) AppendError!void {
        for (self.blocks.items) |*b| if (b.status) {
            const safe = try frame.sanitizeUtf8(self.alloc, t);
            defer self.alloc.free(safe);
            b.buf.clearRetainingCapacity();
            try b.buf.appendSlice(self.alloc, safe);
            b.touch();
            return;
        };
        const idx = try self.pushBlock(self.takeSeq(), .meta, t, .{ .fg = theme.get().warn });
        self.blocks.items[idx].status = true;
    }

    pub fn imageBlock(self: *Transcript, path: []const u8) AppendError!void {
        _ = try self.pushBlock(self.takeSeq(), .image, path, theme.get().style(.dim, .{}));
    }

    pub fn pushAnsiText(self: *Transcript, ansi_text: []const u8) AppendError!void {
        _ = try self.pushAnsi(self.takeSeq(), .meta, "", .{}, ansi_text, .{});
    }

    fn agentPrefix(phase: AgentPhase) []const u8 {
        return switch (phase) {
            .running => "Running · agent:",
            .done => "Done · agent:",
            .err => "Failed · agent:",
            .canceled => "Canceled · agent:",
            .none => "agent:",
        };
    }

    fn agentStyle(phase: AgentPhase) frame.Style {
        return switch (phase) {
            .running => theme.get().style(.thinking_text, .{ .bg = .tool_pending_bg }),
            .done => theme.get().style(.tool_output, .{ .bg = .tool_success_bg }),
            .err => theme.get().style(.err, .{ .bg = .tool_error_bg }),
            .canceled => theme.get().style(.dim, .{}),
            .none => theme.get().style(.dim, .{}),
        };
    }

    fn pushAgent(self: *Transcript, run_id: u64, agent_id: []const u8, phase: AgentPhase) AppendError!void {
        const role = try frame.sanitizeUtf8(self.alloc, agent_id);
        defer self.alloc.free(role);
        for (role) |*c| {
            if (c.* < 0x20 or c.* == 0x7f) c.* = ' ';
        }
        // Reserve the longest label up front. Settlement only replaces the
        // prefix, even when the last status is longer than the first.
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        errdefer buf.deinit(self.alloc);
        try buf.ensureTotalCapacity(self.alloc, agentPrefix(.canceled).len + role.len);
        buf.appendSliceAssumeCapacity(agentPrefix(phase));
        buf.appendSliceAssumeCapacity(role);
        _ = try self.insertBlock(.{
            .seq = self.takeSeq(),
            .kind = .agent,
            .buf = buf,
            .st = agentStyle(phase),
            .agent_phase = phase,
            .agent_run_id = run_id,
            .line_mode = .ellipsis,
        });
    }

    pub fn agentBlock(self: *Transcript, agent_id: []const u8, phase: AgentPhase) AppendError!void {
        try self.pushAgent(0, agent_id, phase);
    }

    pub fn updateAgent(self: *Transcript, agent_id: []const u8, phase: AgentPhase) AppendError!void {
        try self.noteAgent(0, agent_id, phase);
    }

    /// Every dispatch creates its own row. A terminal event can only settle
    /// a live row, so a new sink can safely start numbering runs at one again.
    pub fn noteAgent(self: *Transcript, run_id: u64, agent_id: []const u8, phase: AgentPhase) AppendError!void {
        if (phase == .running) return self.pushAgent(run_id, agent_id, phase);
        const prefix_len = agentPrefix(.running).len;
        var i = self.blocks.items.len;
        while (i > 0) {
            i -= 1;
            const b = &self.blocks.items[i];
            if (b.kind != .agent or b.agent_phase != .running or b.agent_run_id != run_id) continue;
            // Direct transcript records have no dispatch number. Match the
            // entire role, so "scout" cannot settle "scout2".
            if (run_id == 0 and !std.mem.eql(u8, b.text()[prefix_len..], agent_id)) continue;
            b.buf.replaceRangeAssumeCapacity(0, prefix_len, agentPrefix(phase));
            b.agent_phase = phase;
            b.st = agentStyle(phase);
            b.touch();
            return;
        }
    }

    /// Both targets paint rows in order. A screen keeps the entire rectangle,
    /// while a line list encodes each finished row before reusing its cells.
    /// Only the line target can allocate or fail during row conversion.
    fn RenderCtx(comptime target: enum { screen, lines }) type {
        return struct {
            frm: *frame.Frame,
            rect: Rect,
            content_x: usize,
            text_w: usize,
            skip: usize,
            skipped: usize,
            row: usize,
            encoder: if (target == .lines) struct {
                alloc: std.mem.Allocator,
                lines: [][]u8,
                cap: color_detect.ColorDepth,
            } else void,

            fn screenY(ctx: *const @This()) usize {
                return if (target == .lines) 0 else ctx.rect.y + ctx.row;
            }

            fn finishRow(ctx: *@This()) !void {
                if (target == .lines) {
                    const enc = ctx.encoder;
                    enc.lines[ctx.row] = try row_conv.rowToLine(enc.alloc, ctx.frm, 0, enc.cap);
                    if (ctx.row + 1 < ctx.rect.h) ctx.frm.clear();
                }
                ctx.row += 1;
            }
        };
    }

    pub fn render(self: *Transcript, frm: *frame.Frame, rect: Rect) RenderError!void {
        self.scrollbar_hide_at = null;
        self.img_ref_n = 0;
        if (rect.w == 0 or rect.h == 0) return;

        _ = try rect.endX(frm);
        _ = try rect.endY(frm);
        // 1-col left padding matching pi
        const pad: usize = if (rect.w > 2) 1 else 0;
        const content_x = rect.x + pad;
        const avail_w = self.viewportTextWidth(rect.w - pad);

        // Count total display lines at scrollbar-reserved width (single pass).
        // Native pz reserves another column only when the content overflows.
        const bar_w: usize = if (self.pi or avail_w < 2) 0 else 1;
        const count_w = avail_w - bar_w;
        // CM-9: cut the width-dependent tool previews (Pi's `VisualLinePreview`) at the width the
        // rows will be drawn at *before* counting rows. A Pi-profile document reserves no scroll
        // column, so `avail_w` is that width. A re-cut that cannot allocate keeps the previous
        // preview: `render`'s error set has no `OutOfMemory`, and a stale cut is a cosmetic loss.
        self.retuneToolWidth(avail_w) catch {};
        // UXJ-17: a streaming thinking block's header reads the frame's clock.
        // The reading changes once per tenth of a second, so this repaint is
        // the frame the run already draws — no timer of its own.
        const frame_now_ms = iog.unixMilli();
        for (self.blocks.items) |*b| refreshThinkingTimer(b, frame_now_ms);
        // Count at the width the rows will actually be drawn at: the full
        // width first, and only if that overflows (so the scrollbar takes a
        // column) at the reduced width.
        var total = self.totalRows(avail_w, pad);
        if (total == 0) {
            if (self.pi and self.pi_scrollbar == .always) try renderPiScrollbar(frm, rect, 0, 0);
            return;
        }
        if (total > rect.h and bar_w > 0) {
            self.retuneToolWidth(count_w) catch {};
            total = self.totalRows(count_w, pad);
        }
        if (total == 0) return;

        const has_bar = total > rect.h and bar_w > 0;
        const text_w = if (has_bar) count_w else avail_w;

        // Auto-scroll when scroll_off == 0, otherwise respect manual offset
        const max_skip = if (total > rect.h) total - rect.h else 0;
        const clamped_off = @min(self.scroll_off, max_skip);
        // Keep the stored offset real so PageDown from the top moves at once.
        self.scroll_off = clamped_off;
        var skip = if (self.scroll_off == 0)
            max_skip
        else if (max_skip > clamped_off)
            max_skip - clamped_off
        else
            0;
        var total_rows = total;
        render_again: while (true) {
            self.img_ref_n = 0;
            try rect.clear(frm);

            var ctx = RenderCtx(.screen){
                .encoder = {},
                .frm = frm,
                .rect = rect,
                .content_x = content_x,
                .text_w = text_w,
                .skip = skip,
                .skipped = 0,
                .row = 0,
            };

            var md = markdown.Renderer{};
            var first_vis = true;
            var prev_rendered: ?*Block = null;
            for (self.blocks.items) |*b| {
                if (!self.blockVisible(b)) continue;
                // UX-46b: a chat-container document is drawn from column 0 at
                // the full width; every other block one column in.
                const b_w = blockWidth(b, text_w, pad);
                const b_rows = self.blockLineCount(b, b_w);
                if (b_rows == 0) continue;
                if (ctx.row >= rect.h) break;

                // 1-line gap between blocks
                if (!first_vis and (prev_rendered == null or needsGap(prev_rendered.?, b))) {
                    if (ctx.skipped < ctx.skip) {
                        ctx.skipped += 1;
                    } else if (ctx.row < rect.h) {
                        ctx.row += 1;
                    }
                }
                first_vis = false;
                prev_rendered = b;

                // A block that lies wholly above the viewport is not wrapped.
                if (ctx.skipped + b_rows <= ctx.skip) {
                    ctx.skipped += b_rows;
                    continue;
                }

                ctx.content_x = blockX(b, content_x, rect.x);
                ctx.text_w = b_w;

                if (b.kind == .image) {
                    try self.renderImageBlock(&ctx, b);
                } else if (b.kind == .text or b.kind == .user) {
                    try self.renderMdBlock(&ctx, &md, b);
                } else if (b.kind == .thinking) {
                    try self.renderThinkingBlock(&ctx, b);
                } else if (b.line_mode == .ellipsis) {
                    try renderEllipsisBlock(&ctx, b);
                } else {
                    try renderWrapBlock(&ctx, b);
                }
            }

            if (ctx.row < rect.h) {
                total_rows = ctx.skipped + ctx.row;
                const exact_max_skip = total_rows -| rect.h;
                if (exact_max_skip < skip) {
                    skip = exact_max_skip;
                    continue :render_again;
                }
            }
            break :render_again;
        }

        // Scroll indicator
        if (has_bar and total_rows > rect.h) {
            try renderScrollbar(frm, rect, total_rows, skip);
        }
        // UX-50/UX-20: Pi overlays a transient scrollbar in the viewport's last column and, while
        // the view is scrolled up, its `↓ Jump to latest message · Ctrl+End` pill over the bottom
        // row. Neither takes a column from the text (`getContentWidth` only narrows for
        // `scrollbar: "always"`, `scroll-view.js:74-76`).
        if (self.pi) {
            const now_ms = iog.unixMilli();
            const bar_shown = self.piScrollbarVisible(total_rows, rect.h, now_ms);
            if (bar_shown) {
                try renderPiScrollbar(frm, rect, total_rows, skip);
                if (self.pi_scrollbar == .auto) self.scrollbar_hide_at = self.scrollbar_ms +| SCROLLBAR_HIDE_DELAY_MS;
            }
            if (self.scroll_off > 0 and skip < total_rows -| rect.h) {
                try renderJumpToLatest(frm, rect, if (bar_shown) rect.x + rect.w - 1 else null);
            }
        }
    }

    /// UXJ-9: the rows the answer being streamed occupies at `w`, or null when
    /// the last block is not a live chat answer (a tool row, a status line, a
    /// chat-container document). The transcript's own width convention is the
    /// caller's: `w` is the width the text is wrapped at and `pad` the column
    /// the blocks are indented by.
    pub fn streamingAnswerRows(self: *const Transcript, w: usize, pad: usize) ?usize {
        const n = self.blocks.items.len;
        if (n == 0) return null;
        const b = &self.blocks.items[n - 1];
        if (b.kind != .text or b.line_mode != .wrap) return null;
        if (b.document or b.status) return null;
        if (b.buf.items.len == 0) return null;
        return self.blockLineCount(b, blockWidth(b, w, pad));
    }

    /// The number of display rows this whole block list needs at width `w`:
    /// exactly what `render` uses for its line count at that width, with no
    /// scroll window and no scrollbar (IR-1). A regular-mode frame hands
    /// `render` this many rows and every block is drawn, so the chat part of
    /// the document is the complete conversation.
    pub fn rowCount(self: *Transcript, w: usize) usize {        const pad: usize = if (w > 2) 1 else 0;
        const avail_w = w - pad;
        return self.totalRows(avail_w, pad);
    }

    /// Append the whole conversation to `out`, one terminal line per document
    /// row, for Pi's regular mode (IR-6).
    ///
    /// This is `render`, but per block and cached: the rows a block occupies,
    /// its wrapping and its converted cells are kept until something the
    /// painters read changes (`Block.rev`, the width, the theme or the colour
    /// depth). A frame of an unchanged document therefore touches no text and
    /// allocates nothing, and a streamed delta repaints one block.
    ///
    /// The result is byte for byte the chat part of the frame `render` paints at
    /// the same width: same padding column, same painters, same gap rules.
    pub fn renderLines(self: *Transcript, out: *LineList, opts: LineOpts) !void {
        out.clearRetainingCapacity();
        out.stats = .{};
        if (opts.width == 0) return;

        // 1-col left padding matching pi. There is no scrollbar column in a
        // regular-mode document: Pi draws none, and the document is never
        // scroll-windowed (`drawMain` hands the renderer every row, so the
        // scrollbar's `total > height` test cannot fire).
        const pad: usize = if (opts.width > 2) 1 else 0;
        const text_w = opts.width - pad;
        // CM-9: the width the tool rows are cut at; a resize re-cuts the previews before the line
        // caches are consulted (their key includes the block's revision, which the re-render bumps).
        try self.retuneToolWidth(text_w);
        const use_cache = !opts.no_cache and !self.no_line_cache;
        const frame_key = frameKey(opts.width, opts.cap, self.thinkingView());

        var md = markdown.Renderer{};
        var first_vis = true;
        var prev_rendered: ?*Block = null;
        for (self.blocks.items) |*b| {
            if (!self.blockVisible(b)) continue;

            // Where this block starts in the document. A block whose first row
            // is above the viewport is scrollback and must not change (risk
            // R-2), so its running-tool clock is frozen: the clock would
            // otherwise rewrite a row the terminal has already forgotten,
            // forcing a clear-and-replay of the whole transcript every second.
            const frozen = out.count() < opts.viewport_top;
            if (!frozen) try self.refreshToolTimer(b, opts.now_ms);
            if (!frozen) refreshThinkingTimer(b, opts.now_ms);

            var cached: ?*BlockLines = null;
            var rows: usize = 0;
            if (use_cache) {
                if (b.cache) |*c| {
                    if (c.revision == b.rev and c.frame_key == frame_key) cached = c;
                }
            }
            if (cached) |c| {
                // The cache knows the block's row count: no wrap, no hash of
                // the block's text (IR-6).
                rows = c.lines.len;
            } else {
                // The row count comes from the wrap pass; `render` sizes its
                // window the same way. UX-46b: a chat-container document is
                // drawn at the full width, without the padding column.
                rows = self.blockLineCount(b, blockWidth(b, text_w, pad));
            }
            if (rows == 0) {
                // A block with no rows is not rendered at all: `render`
                // neither draws it nor counts it as the previous block for the
                // gap rule.
                if (cached == null and use_cache) {
                    b.dropLines(self.alloc);
                    b.cache = .{ .lines = &.{}, .ids = &.{}, .revision = b.rev, .frame_key = frame_key };
                }
                continue;
            }

            // The 1-line gap between blocks (the rule `render` uses).
            if (!first_vis and (prev_rendered == null or needsGap(prev_rendered.?, b))) {
                try out.appendLine("", LineList.gap_id);
            }
            first_vis = false;
            prev_rendered = b;

            if (cached) |c| {
                for (c.lines, c.ids) |line, id| try out.appendLine(line, id);
                out.stats.hit += 1;
                continue;
            }

            const painted = try self.paintLines(
                b,
                opts.width,
                blockX(b, pad, 0),
                blockWidth(b, text_w, pad),
                rows,
                &md,
                opts.cap,
                frame_key,
            );
            if (use_cache) {
                // The block owns its lines from here on; `out` borrows them.
                b.dropLines(self.alloc);
                b.cache = painted;
                for (painted.lines, painted.ids) |line, id| try out.appendLine(line, id);
            } else {
                // No cache (the bypass): `out` owns them until the next frame.
                out.retain(painted.lines, painted.ids) catch |err| {
                    var unowned = painted;
                    unowned.deinit(self.alloc);
                    return err;
                };
                for (painted.lines, painted.ids) |line, id| try out.appendLine(line, id);
            }
            out.stats.built += 1;
        }
    }

    /// Convert a block as it is painted. The logical height is the row count,
    /// but the scratch frame only needs the row currently being painted.
    fn paintLines(
        self: *Transcript,
        b: *Block,
        w: usize,
        pad: usize,
        text_w: usize,
        rows: usize,
        md: *markdown.Renderer,
        cap: color_detect.ColorDepth,
        frame_key: u64,
    ) !BlockLines {
        const frm = try self.lineFrame(w);
        const lines = try self.alloc.alloc([]u8, rows);
        errdefer self.alloc.free(lines);
        const ids = try self.alloc.alloc(u64, rows);
        errdefer self.alloc.free(ids);
        var ctx = RenderCtx(.lines){
            .encoder = .{ .alloc = self.alloc, .lines = lines, .cap = cap },
            .frm = frm,
            .rect = .{ .x = 0, .y = 0, .w = w, .h = rows },
            .content_x = pad,
            .text_w = text_w,
            .skip = 0,
            .skipped = 0,
            .row = 0,
        };
        errdefer {
            for (lines[0..ctx.row]) |line| self.alloc.free(line);
        }
        if (b.kind == .image) {
            // Regular mode draws the placeholder row, not the image itself
            // (image rows are IR-7's; the text row is what `render` writes).
            _ = try frm.write(ctx.content_x, 0, b.text(), b.st);
            try ctx.finishRow();
        } else if (b.kind == .text or b.kind == .user) {
            try self.renderMdBlock(&ctx, md, b);
        } else if (b.kind == .thinking) {
            try self.renderThinkingBlock(&ctx, b);
        } else if (b.line_mode == .ellipsis) {
            try renderEllipsisBlock(&ctx, b);
        } else {
            try renderWrapBlock(&ctx, b);
        }

        // Preserve any unpainted rows the count pass reserved as blank lines.
        while (ctx.row < rows) try ctx.finishRow();
        for (ids) |*id| id.* = self.takeLineId();
        return .{ .lines = lines, .ids = ids, .revision = b.rev, .frame_key = frame_key };
    }

    fn lineFrame(self: *Transcript, w: usize) !*frame.Frame {
        if (self.line_frame) |*f| {
            if (f.w == w) {
                f.clear();
                return f;
            }
            f.deinit(self.alloc);
            self.line_frame = null;
        }
        self.line_frame = try frame.Frame.init(self.alloc, w, 1);
        return &self.line_frame.?;
    }

    fn takeLineId(self: *Transcript) u64 {
        const id = self.next_line_id;
        self.next_line_id +%= 1;
        // A token stays valid only if it is never handed out twice, so skip the
        // reserved gap token on wrap (unreachable in practice).
        if (self.next_line_id == LineList.gap_id) self.next_line_id += 1;
        return id;
    }

    /// Pi's running-tool clock (`toolTimerText` + its one-second
    /// `setInterval`): bring the block's `Elapsed N.Ns` line up to the frame's
    /// clock. A tick that lands inside the same second changes nothing, so a
    /// 60 fps redraw costs one comparison.
    fn refreshToolTimer(self: *Transcript, b: *Block, now_ms: i64) AppendError!void {
        const tool = b.pi_tool orelse return;
        if (tool.has_result or tool.cancelled) return;
        // UX-47/UX-22: Pi's `Loader` advances its braille frame every 80 ms
        // (`loader.js` `restartAnimation`); pz paints the composer's frame, so a new frame
        // repaints a running `!command`.
        if (tool.user_bash and tool.spin != self.spin) {
            tool.spin = self.spin;
            tool.now_ms = now_ms;
            try self.renderPiTool(b);
            return;
        }
        if (tool.started_ms == null or now_ms <= tool.now_ms) return;
        if (@divFloor(now_ms, 1000) == @divFloor(tool.now_ms, 1000)) return;
        tool.now_ms = now_ms;
        try self.renderPiTool(b);
    }

    /// UX-47d: Pi's `Loader` steps the running `!command` row's braille frame every 80 ms
    /// (`pi-tui/dist/components/loader.js` `DEFAULT_INTERVAL_MS = 80`, and `updateDisplay` ends with
    /// `this.ui.requestRender()`). The bash-mode wait loop calls this on the Loader's clock; the
    /// next `draw` paints the new frame.
    pub fn stepBashLoader(self: *Transcript, spin: u8, now_ms: i64) AppendError!void {
        self.spin = spin;
        for (self.blocks.items) |*b| {
            const tool = b.pi_tool orelse continue;
            if (!tool.user_bash or tool.has_result or tool.cancelled) continue;
            if (tool.spin == spin) continue;
            tool.spin = spin;
            tool.now_ms = now_ms;
            try self.renderPiTool(b);
        }
    }

    /// CM-9: Pi's `tool_execution_update` (`interactive-mode.js:2895-2901`): a running tool
    /// published a partial result, and the row is redrawn from it. `component.updateResult({...
    /// partialResult}, true)` is the same call with `isPartial = true`, so the output stays hidden
    /// and the timer reads `Elapsed`.
    ///
    /// The call id is the one the provider's `tool_call` carried; the row was created from that
    /// event, so a row is usually there already. A row that is not there yet keeps nothing: the
    /// last snapshot arrives with the result (`ModeEv.provider.tool_result`), which is what the row
    /// renders then.
    pub fn updateToolDetails(self: *Transcript, call_id: []const u8, details_json: []const u8) AppendError!void {
        const gid = toolGroup(call_id);
        if (gid == 0) return;
        const idx = self.findPiTool(gid) orelse return;
        const b = &self.blocks.items[idx];
        const tool = b.pi_tool.?;
        if (tool.has_result) return;
        var next = tool.*;
        next.details = try self.alloc.dupe(u8, details_json);
        errdefer self.alloc.free(next.details.?);
        next.partial = true;
        try self.renderPiToolAs(b, &next);
        if (tool.details) |old| self.alloc.free(old);
        tool.* = next;
    }

    /// The row of a `subagent` or `workflow` call: the one that names this job, or the one
    /// whose call has not returned yet. That one belongs to the newest job of
    /// its call id, and to none that had started before the call was made: the
    /// call's own job may not exist yet.
    pub fn agentRow(self: *const Transcript, kind: enum { agent, flow }, call_id: []const u8, job_id: []const u8, started_ms: i64, newest: bool) ?usize {
        const gid = toolGroup(call_id);
        if (gid == 0) return null;
        var i = self.blocks.items.len;
        while (i > 0) {
            i -= 1;
            const b = &self.blocks.items[i];
            if (b.tool_gid != gid) continue;
            const tool = b.pi_tool orelse continue;
            if (!(if (kind == .agent) agent_view.isAgent(tool.name) else agent_view.isFlow(tool.name))) continue;
            if (tool.job.len == 0) {
                // The screen can draw the call a moment after its job started.
                const slack_ms = 2_000;
                if (newest and !tool.has_result and started_ms +| slack_ms >= (tool.started_ms orelse 0)) return i;
            } else if (std.mem.eql(u8, tool.job.text(), job_id)) return i;
        }
        return null;
    }

    /// Whether the row shows this already. `step` is what else can change: a
    /// workflow has phases and agents that end.
    pub fn agentShown(self: *const Transcript, at: usize, now: AgentRow, step: u32) bool {
        const tool = self.blocks.items[at].pi_tool.?;
        return tool.agent == now and tool.agent_step == step;
    }

    /// Redraws the row of a `subagent` call from its job: once when the job
    /// starts and once when it ends, which for a background call is long after
    /// the call returned. Rows above the screen are history in the regular
    /// layout, so the clock and the counters run in the live strip instead.
    pub fn followAgent(self: *Transcript, at: usize, job_id: []const u8, now: AgentRow, step: u32, details_json: []const u8) AppendError!void {
        const b = &self.blocks.items[at];
        const tool = b.pi_tool.?;
        var next = tool.*;
        next.agent = now;
        next.agent_step = step;
        next.job = .from(job_id);
        next.details = try self.alloc.dupe(u8, details_json);
        errdefer self.alloc.free(next.details.?);
        try self.renderPiToolAs(b, &next);
        if (tool.details) |old| self.alloc.free(old);
        tool.* = next;
    }

    /// The previews of a row whose cutting depends on the width (`codemode`'s script and output,
    /// Pi's `VisualLinePreview`) are rendered when the row is created and re-rendered when the
    /// frame's width changes, so a resize re-cuts them exactly as Pi does (`render(width)` runs
    /// every frame there).
    ///
    /// UX-47b: the user's `!command` row is drawn between two `DynamicBorder`s, whose length is the
    /// component's `render(width)` (`dynamic-border.js:20-22`), so a resize redraws its rules too.
    fn retuneToolWidth(self: *Transcript, width: usize) AppendError!void {
        if (width == 0 or self.tool_width == width) return;
        self.tool_width = width;
        // A partial pass can leave rows at either width. Retry all of them
        // on the next draw, even if it requests this same width.
        errdefer self.tool_width = 0;
        for (self.blocks.items) |*b| {
            if (b.pi_tool == null) continue;
            const tool = b.pi_tool.?;
            if (!tool.user_bash and tool_view.kindOf(tool.name) != .codemode and !agent_view.draws(tool.name)) continue;
            try self.renderPiTool(b);
        }
    }

    fn totalRows(self: *Transcript, w: usize, pad: usize) usize {
        var total: usize = 0;
        var prev_vis: ?*Block = null;
        for (self.blocks.items) |*b| {
            if (!self.blockVisible(b)) continue;
            const blk_rows = self.blockLineCount(b, blockWidth(b, w, pad));
            if (blk_rows == 0) continue;
            if (prev_vis) |prev| {
                if (needsGap(prev, b)) total += 1;
            }
            total += blk_rows;
            prev_vis = b;
        }
        return total;
    }

    fn renderImageBlock(self: *Transcript, ctx: *RenderCtx(.screen), b: *const Block) RenderError!void {
        const blk_h = self.imageRows();
        var img_skipped: usize = 0;
        var ir: usize = 0;
        while (ir < blk_h) : (ir += 1) {
            if (ctx.skipped < ctx.skip) {
                ctx.skipped += 1;
                img_skipped += 1;
                continue;
            }
            if (ctx.row >= ctx.rect.h) break;
            const y = ctx.rect.y + ctx.row;
            if (ir == 0) {
                _ = try ctx.frm.write(ctx.content_x, y, b.text(), b.st);
            }
            // Regular mode has no absolute addressing to place an image with:
            // the block is its placeholder line and nothing is overlaid
            // (plan D3). The one-row height makes this the only row anyway.
            if (!self.regular and ir == img_skipped and self.img_ref_n < self.img_refs.len) {
                self.img_refs[self.img_ref_n] = .{
                    .path = b.text(),
                    .y = y,
                    .w = ctx.text_w,
                };
                self.img_ref_n += 1;
            }
            ctx.row += 1;
        }
    }

    fn renderMdBlock(self: *Transcript, ctx: anytype, md: *markdown.Renderer, b: *const Block) !void {
        _ = self;
        const txt = b.text();
        md.* = .{};
        var md_wit = mdWrapIter(txt, ctx.text_w);
        var pending_md: ?[]const u8 = null;
        while (true) {
            const line = if (pending_md) |p| blk: {
                pending_md = null;
                break :blk p;
            } else md_wit.next() orelse break;

            if (tbl.isTableLine(line)) {
                if (md_wit.next()) |sep_line| {
                    if (tbl.isSepLine(sep_line)) {
                        try renderTableBlock(ctx, md, b, line, sep_line, &md_wit, &pending_md);
                        continue;
                    }
                    pending_md = sep_line;
                }
            }

            if (ctx.skipped < ctx.skip) {
                ctx.skipped += 1;
                md.advanceSkipped(line);
                continue;
            }
            if (ctx.row >= ctx.rect.h) break;

            const y = ctx.screenY();
            if (!b.st.bg.isDefault()) try fillBgRow(ctx.frm, ctx.rect.x, y, ctx.rect.w, b.st.bg);
            _ = try md.renderLine(ctx.frm, ctx.content_x, y, line, ctx.text_w, b.st);
            try ctx.finishRow();
        }
    }

    fn renderTableBlock(
        ctx: anytype,
        md: *markdown.Renderer,
        b: *const Block,
        header: []const u8,
        sep: []const u8,
        md_wit: *MdWrapIter,
        pending_md: *?[]const u8,
    ) !void {
        var table_lines_buf: [64][]const u8 = undefined;
        var table_n: usize = 0;
        table_lines_buf[table_n] = header;
        table_n += 1;
        table_lines_buf[table_n] = sep;
        table_n += 1;

        while (md_wit.next()) |tbl_line| {
            if (!tbl.isTableLine(tbl_line)) {
                pending_md.* = tbl_line;
                break;
            }
            if (table_n < table_lines_buf.len) {
                table_lines_buf[table_n] = tbl_line;
                table_n += 1;
            }
        }

        const table_lines = table_lines_buf[0..table_n];
        const layout = tbl.computeLayout(table_lines, ctx.text_w);
        const data_n: usize = if (table_lines.len > 2) table_lines.len - 2 else 0;

        // top border
        try emitRule(ctx, b, layout, .top);

        // header row
        if (ctx.skipped < ctx.skip) {
            ctx.skipped += 1;
            md.advanceSkipped(table_lines[0]);
        } else if (ctx.row < ctx.rect.h) {
            const y = ctx.screenY();
            if (!b.st.bg.isDefault()) try fillBgRow(ctx.frm, ctx.rect.x, y, ctx.rect.w, b.st.bg);
            try tbl.renderRowAligned(ctx.frm, ctx.content_x, y, ctx.text_w, table_lines[0], layout, b.st, true);
            try ctx.finishRow();
        }

        // header/data separator
        try emitRule(ctx, b, layout, .mid);

        // data rows with mid-rules between them
        var di: usize = 0;
        while (di < data_n) : (di += 1) {
            const data_line = table_lines[2 + di];
            if (ctx.skipped < ctx.skip) {
                ctx.skipped += 1;
                md.advanceSkipped(data_line);
            } else if (ctx.row < ctx.rect.h) {
                const y = ctx.screenY();
                if (!b.st.bg.isDefault()) try fillBgRow(ctx.frm, ctx.rect.x, y, ctx.rect.w, b.st.bg);
                try tbl.renderRowAligned(ctx.frm, ctx.content_x, y, ctx.text_w, data_line, layout, b.st, false);
                try ctx.finishRow();
            }
            if (di + 1 < data_n) {
                try emitRule(ctx, b, layout, .mid);
            }
        }

        // bottom border
        try emitRule(ctx, b, layout, .bottom);
    }

    fn emitRule(ctx: anytype, b: *const Block, layout: tbl.Layout, pos: tbl.Rule) !void {
        if (ctx.skipped < ctx.skip) {
            ctx.skipped += 1;
        } else if (ctx.row < ctx.rect.h) {
            const y = ctx.screenY();
            if (!b.st.bg.isDefault()) try fillBgRow(ctx.frm, ctx.rect.x, y, ctx.rect.w, b.st.bg);
            try tbl.renderRule(ctx.frm, ctx.content_x, y, ctx.text_w, layout, b.st, pos);
            try ctx.finishRow();
        }
    }

    fn renderEllipsisBlock(ctx: anytype, b: *const Block) !void {
        if (ctx.skipped < ctx.skip) {
            ctx.skipped += 1;
            return;
        }
        if (ctx.row >= ctx.rect.h) return;
        const y = ctx.screenY();
        if (!b.st.bg.isDefault()) try fillBgRow(ctx.frm, ctx.rect.x, y, ctx.rect.w, b.st.bg);
        _ = try writeEllipsisUtf8(ctx.frm, ctx.content_x, y, ctx.text_w, b.text(), b.st);
        try ctx.finishRow();
    }

    /// UXJ-17/18: a thinking block's header row, in the theme's `dim` role,
    /// and — while the block is expanded — the thinking under it.
    fn renderThinkingBlock(self: *const Transcript, ctx: anytype, b: *const Block) !void {
        var buf: [192]u8 = undefined;
        var sum_buf: [96]u8 = undefined;
        const head = thinkingHeader(&buf, &sum_buf, b, self.thinking_expanded);
        if (ctx.skipped < ctx.skip) {
            ctx.skipped += 1;
        } else if (ctx.row < ctx.rect.h) {
            const y = ctx.screenY();
            if (!b.st.bg.isDefault()) try fillBgRow(ctx.frm, ctx.rect.x, y, ctx.rect.w, b.st.bg);
            _ = try writeEllipsisUtf8(ctx.frm, ctx.content_x, y, ctx.text_w, head, theme.get().style(.dim, .{}));
            try ctx.finishRow();
        }
        if (!self.thinkingBody(b)) return;
        try renderWrapBlock(ctx, b);
    }

    fn renderWrapBlock(ctx: anytype, b: *const Block) !void {
        const txt = b.text();
        var wit = wrapIter(txt, ctx.text_w);
        while (wit.next()) |line| {
            if (ctx.skipped < ctx.skip) {
                ctx.skipped += 1;
                continue;
            }
            if (ctx.row >= ctx.rect.h) break;
            const y = ctx.screenY();
            if (!b.st.bg.isDefault()) try fillBgRow(ctx.frm, ctx.rect.x, y, ctx.rect.w, b.st.bg);
            if (b.hasSpans()) {
                const base_off = @intFromPtr(line.ptr) - @intFromPtr(txt.ptr);
                _ = try writeStyled(ctx.frm, ctx.content_x, y, line, base_off, b);
            } else {
                _ = try ctx.frm.write(ctx.content_x, y, line, b.st);
            }
            try ctx.finishRow();
        }
    }

    fn renderScrollbar(frm: *frame.Frame, rect: Rect, total_rows: usize, skip: usize) RenderError!void {
        const bar_x = rect.x + rect.w - 1;
        const bar_st = theme.get().style(.border_muted, .{});
        const track_st = theme.get().style(.dim, .{});

        const thumb_h = @max(@as(usize, 1), rect.h * rect.h / total_rows);
        const scroll_range = total_rows - rect.h;
        const track_range = if (rect.h > thumb_h) rect.h - thumb_h else 0;
        const thumb_y = if (scroll_range > 0) skip * track_range / scroll_range else 0;

        var sy: usize = 0;
        while (sy < rect.h) : (sy += 1) {
            const is_thumb = sy >= thumb_y and sy < thumb_y + thumb_h;
            const cp: u21 = if (is_thumb) 0x2588 else 0x2591;
            const st = if (is_thumb) bar_st else track_st;
            try frm.set(bar_x, rect.y + sy, cp, st);
        }
    }

    /// Pi's scrollbar (`layout.js:183-233`, `paintScrollbar`): the thumb `┃` (`█` while the bar is
    /// being dragged) and the track `│`, in the viewport's last column, over the text.
    fn renderPiScrollbar(frm: *frame.Frame, rect: Rect, total_rows: usize, skip: usize) RenderError!void {
        const bar_x = rect.x + rect.w - 1;
        const thumb_st = theme.get().style(.text, .{});
        const track_st = theme.get().style(.dim, .{});
        // `thumbHeight = max(min(2, trackHeight), min(trackHeight, round(trackHeight²/content)))`.
        const min_thumb = @min(@as(usize, 2), rect.h);
        const thumb_h = if (total_rows <= rect.h) rect.h else @max(min_thumb, (rect.h * rect.h + total_rows / 2) / total_rows);
        const max_scroll = total_rows -| rect.h;
        const max_thumb_top = rect.h - thumb_h;
        const thumb_top = if (max_scroll == 0) 0 else (skip * max_thumb_top + max_scroll / 2) / max_scroll;
        var sy: usize = 0;
        while (sy < rect.h) : (sy += 1) {
            const is_thumb = sy >= thumb_top and sy < thumb_top + thumb_h;
            if (is_thumb) {
                try frm.set(bar_x, rect.y + sy, 0x2503, thumb_st); // ┃
            } else {
                try frm.set(bar_x, rect.y + sy, 0x2502, track_st); // │
            }
        }
    }

    /// Pi's `compositeScrollToEndIndicator` (`tui-alt-screen.js:1406-1432`): the label centred on
    /// the viewport's bottom row, cut before the scrollbar column, in `selectedBg`.
    fn renderJumpToLatest(frm: *frame.Frame, rect: Rect, bar_x: ?usize) RenderError!void {
        if (rect.h == 0) return;
        const t = theme.get();
        const st = t.style(.text, .{ .bg = .selected_bg });
        const label = jump_to_latest;
        const label_w = wc.strwidth(label);
        const width = rect.w;
        const column = rect.x + if (width > label_w) (width - label_w) / 2 else 0;
        const right_edge = bar_x orelse (rect.x + rect.w);
        const room = if (right_edge > column) right_edge - column else 0;
        const row = rect.y + rect.h - 1;
        var col = column;
        // `truncateToWidth(label, availableWidth, "")`: no ellipsis, just the prefix that fits.
        var it = (std.unicode.Utf8View.init(label) catch return).iterator();
        while (it.nextCodepoint()) |cp| {
            const w: usize = if (cp == ' ') 1 else wc.wcwidth(cp);
            if (col - column + w > room or col >= rect.x + rect.w) break;
            try frm.set(col, row, cp, st);
            if (w == 2) try frm.set(col + 1, row, frame.Frame.wide_pad, st);
            col += w;
        }
    }

    pub fn blockVisible(self: *const Transcript, b: *const Block) bool {
        if (!self.show_tools and b.kind == .tool) return false;
        if (!self.show_thinking and b.kind == .thinking) return false;
        return true;
    }

    /// UXJ-18: what the thinking blocks show. `hidden` is the state Pi's
    /// `hideThinkingBlock` leaves them in (pz's `show_thinking` false, which
    /// keeps hiding them), `collapsed` a finished run folded to its one-line
    /// summary, `expanded` the whole block.
    pub const ThinkingView = enum { hidden, collapsed, expanded };

    pub fn thinkingView(self: *const Transcript) ThinkingView {
        if (!self.show_thinking) return .hidden;
        return if (self.thinking_expanded) .expanded else .collapsed;
    }

    /// The thinking toggle (Ctrl+T, Pi's `toggleThinkingBlockVisibility`),
    /// walking the three states it has: a folded finished block, that block
    /// expanded, and thinking hidden. Returns the state it moved to, which is
    /// what the status line names.
    pub fn cycleThinking(self: *Transcript) ThinkingView {
        switch (self.thinkingView()) {
            .collapsed => {
                self.thinking_expanded = true;
                return .expanded;
            },
            .expanded => {
                self.thinking_expanded = false;
                self.show_thinking = false;
                return .hidden;
            },
            .hidden => {
                self.show_thinking = true;
                self.thinking_expanded = false;
                return .collapsed;
            },
        }
    }

    /// UXJ-17: latch the clock of the thinking run that is still streaming.
    /// Only the last block can be streaming (a new block starts only after
    /// another event arrived, and that event closed this run).
    fn closeThinking(self: *Transcript, now_ms: i64) void {
        if (self.blocks.items.len == 0) return;
        const b = &self.blocks.items[self.blocks.items.len - 1];
        if (b.kind != .thinking or b.thinking_ended_ms != null) return;
        b.thinking_ended_ms = now_ms;
        if (b.thinking_started_ms) |started| b.thinking_ms = now_ms -| started;
        b.touch();
    }

    /// UXJ-17: bring a streaming thinking block's clock up to the frame's
    /// clock. The reading has one decimal below a minute and whole seconds
    /// above it, the same shape `formatToolDuration` prints, so a frame that
    /// lands inside the same tenth changes nothing and repaints nothing.
    fn refreshThinkingTimer(b: *Block, now_ms: i64) void {
        if (b.kind != .thinking) return;
        if (b.thinking_ended_ms != null) return;
        const started = b.thinking_started_ms orelse return;
        const elapsed = now_ms -| started;
        if (thinkingTick(elapsed) == thinkingTick(b.thinking_ms)) return;
        b.thinking_ms = elapsed;
        b.touch();
    }

    /// The clock reading whose change repaints a thinking row.
    fn thinkingTick(ms: i64) i64 {
        return if (ms < 60_000) @divFloor(ms, 100) else @divFloor(ms, 1000);
    }

    /// UXJ-18: whether the block's thinking text is drawn under its header
    /// row: a streaming block always shows it, a finished one only while the
    /// toggle has it expanded.
    fn thinkingBody(self: *const Transcript, b: *const Block) bool {
        return b.thinking_ended_ms == null or self.thinking_expanded;
    }

    /// UXJ-17/18: the header row of a thinking block, in the theme's `dim`
    /// role: `Thinking… 3.2s` while it streams, `Thought for 12.4s` once it
    /// ends and — while it is folded — ` · <sixty columns of it>…` after that.
    /// A block replayed from a session has no clock and says `Thought`.
    fn thinkingHeader(buf: []u8, sum_buf: []u8, b: *const Block, expanded: bool) []const u8 {
        var dur_buf: [shared.timer_buf_len]u8 = undefined;
        if (b.thinking_ended_ms == null) {
            const dur = shared.formatToolDuration(&dur_buf, b.thinking_ms);
            return std.fmt.bufPrint(buf, "Thinking\u{2026} {s}", .{dur}) catch "";
        }
        const dur = shared.formatToolDuration(&dur_buf, b.thinking_ms);
        if (expanded) {
            if (b.thinking_ms <= 0) return "Thought";
            return std.fmt.bufPrint(buf, "Thought for {s}", .{dur}) catch "";
        }
        const summary = thinkingSummary(sum_buf, b.text());
        if (b.thinking_ms <= 0) {
            return std.fmt.bufPrint(buf, "Thought \u{00b7} {s}\u{2026}", .{summary}) catch "";
        }
        return std.fmt.bufPrint(buf, "Thought for {s} \u{00b7} {s}\u{2026}", .{ dur, summary }) catch "";
    }

    /// UXJ-18: the first sixty columns of the thinking on one line, with runs
    /// of whitespace folded to one space. The caller appends the ellipsis.
    fn thinkingSummary(buf: []u8, text: []const u8) []const u8 {
        const limit: usize = 60;
        var n: usize = 0;
        var cols: usize = 0;
        var pending_space = false;
        var started = false;
        var i: usize = 0;
        while (i < text.len) {
            const len = std.unicode.utf8ByteSequenceLength(text[i]) catch break;
            if (i + len > text.len) break;
            const cp = std.unicode.utf8Decode(text[i .. i + len]) catch break;
            i += len;
            if (cp == ' ' or cp == '\n' or cp == '\r' or cp == '\t') {
                if (started) pending_space = true;
                continue;
            }
            const w = wc.wcwidth(cp);
            const space_w: usize = @intFromBool(pending_space);
            if (cols + space_w + w > limit) break;
            if (pending_space) {
                if (n >= buf.len) break;
                buf[n] = ' ';
                n += 1;
                cols += 1;
                pending_space = false;
            }
            if (n + len > buf.len) break;
            @memcpy(buf[n .. n + len], text[i - len .. i]);
            n += len;
            cols += w;
            started = true;
        }
        return buf[0..n];
    }

    /// Number of wrap computations performed (test hook for bounding work).
    pub var wrap_computations: usize = 0;

    /// The number of rows an image block occupies: one placeholder line in
    /// regular mode (plan D3, IR-7), the height of the picture the terminal
    /// draws over the row range otherwise.
    pub fn imageRows(self: *const Transcript) usize {
        return if (self.regular) 1 else image.img_rows;
    }

    fn blockLineCount(self: *const Transcript, b: *const Block, w: usize) usize {
        if (b.kind == .image) return self.imageRows();
        if (b.line_mode == .ellipsis) return if (w == 0) 0 else 1;
        const key = blockRowsKey(b, self);
        const m: *Block = @constCast(b);
        for (0..2) |i| {
            if (m.rows_valid[i] and m.rows_w[i] == w and m.rows_key[i] == key) return m.rows[i];
        }
        wrap_computations += 1;
        const n = if (b.kind == .thinking)
            // UXJ-17/18: a thinking block is its header row plus, while the
            // block is expanded, the wrapped thinking under it.
            thinkingRows(self, b, w)
        else if (b.kind == .text or b.kind == .user)
            countMdLines(b.text(), w)
        else
            countLines(b.text(), w);
        const s = m.rows_next;
        m.rows_valid[s] = true;
        m.rows_w[s] = w;
        m.rows_key[s] = key;
        m.rows[s] = n;
        m.rows_next = ~s;
        return n;
    }

    fn takeSeq(self: *Transcript) u64 {
        const seq = self.next_seq;
        self.next_seq += 1;
        return seq;
    }

    fn insertBlock(self: *Transcript, blk: Block) AppendError!usize {
        if (self.blocks.items.len == 0 or self.blocks.items[self.blocks.items.len - 1].seq <= blk.seq) {
            try self.blocks.append(self.alloc, blk);
            return self.blocks.items.len - 1;
        }
        var idx: usize = 0;
        while (idx < self.blocks.items.len and self.blocks.items[idx].seq <= blk.seq) : (idx += 1) {}
        try self.blocks.insert(self.alloc, idx, blk);
        return idx;
    }

    /// Append text to a block buffer, folding CRLF and lone CR into LF
    /// (Pi's markdown renderer treats all three as line breaks). A CR that
    /// ends the delta is kept until the next byte shows whether it is half
    /// of a CRLF split across deltas.
    fn appendNormalized(alloc: std.mem.Allocator, buf: *std.ArrayListUnmanaged(u8), text: []const u8) !void {
        for (text) |c| {
            if (buf.items.len > 0 and buf.items[buf.items.len - 1] == '\r') {
                buf.items[buf.items.len - 1] = '\n';
                if (c == '\n') continue;
            }
            try buf.append(alloc, c);
        }
    }

    fn pushBlock(self: *Transcript, seq: u64, kind: Kind, t: []const u8, st: frame.Style) AppendError!usize {
        const safe = try frame.sanitizeUtf8(self.alloc, t);
        defer self.alloc.free(safe);
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        errdefer buf.deinit(self.alloc);
        try appendNormalized(self.alloc, &buf, safe);
        return self.insertBlock(.{
            .seq = seq,
            .kind = kind,
            .buf = buf,
            .st = st,
        });
    }

    /// A provider failure line: the prefix in `pre_st` and the provider's own
    /// message in `body_st` (UXJ-4 draws the body dim). One block with two
    /// spans, so the text, the line cache and the scroll math see one block.
    fn pushProviderError(
        self: *Transcript,
        seq: u64,
        prefix: []const u8,
        msg: []const u8,
        pre_st: frame.Style,
        body_st: frame.Style,
    ) AppendError!usize {
        const safe = try frame.sanitizeUtf8(self.alloc, msg);
        defer self.alloc.free(safe);
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        errdefer buf.deinit(self.alloc);
        try appendNormalized(self.alloc, &buf, prefix);
        try appendNormalized(self.alloc, &buf, safe);
        var spans: std.ArrayListUnmanaged(Span) = .empty;
        errdefer spans.deinit(self.alloc);
        try spans.append(self.alloc, .{ .start = 0, .end = prefix.len, .st = pre_st });
        if (buf.items.len > prefix.len) {
            try spans.append(self.alloc, .{ .start = prefix.len, .end = buf.items.len, .st = body_st });
        }
        return self.insertBlock(.{
            .seq = seq,
            .kind = .err,
            .buf = buf,
            .st = pre_st,
            .spans = spans,
        });
    }

    fn pushFmt(
        self: *Transcript,
        seq: u64,
        kind: Kind,
        comptime fmt: []const u8,
        args: anytype,
        st: frame.Style,
    ) AppendError!usize {
        const printed = try std.fmt.allocPrint(self.alloc, fmt, args);
        const safe_txt = try frame.sanitizeUtf8(self.alloc, printed);
        self.alloc.free(printed);
        var buf: std.ArrayListUnmanaged(u8) = .{
            .items = try self.alloc.dupe(u8, safe_txt),
            .pointer_stability = .{},
            .capacity = safe_txt.len,
        };
        errdefer buf.deinit(self.alloc);
        self.alloc.free(safe_txt);
        return self.insertBlock(.{
            .seq = seq,
            .kind = kind,
            .buf = buf,
            .st = st,
        });
    }

    fn pushAnsi(
        self: *Transcript,
        seq: u64,
        kind: Kind,
        comptime prefix_fmt: []const u8,
        prefix_args: anytype,
        ansi_text: []const u8,
        base_st: frame.Style,
    ) AppendError!usize {
        const prefix = try std.fmt.allocPrint(self.alloc, prefix_fmt, prefix_args);
        defer self.alloc.free(prefix);

        var parsed = try parseAnsi(self.alloc, ansi_text, base_st);
        errdefer {
            parsed.spans.deinit(self.alloc);
            parsed.buf.deinit(self.alloc);
        }

        // Shift span offsets by prefix length
        const off = prefix.len;
        for (parsed.spans.items) |*s| {
            s.start += off;
            s.end += off;
        }

        // Build final buf: prefix + parsed text
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        try buf.ensureTotalCapacity(self.alloc, off + parsed.buf.items.len);
        errdefer buf.deinit(self.alloc);
        buf.appendSliceAssumeCapacity(prefix);
        buf.appendSliceAssumeCapacity(parsed.buf.items);
        parsed.buf.deinit(self.alloc);
        parsed.buf = .empty; // prevent double-free via errdefer

        // buf.items may contain partial multi-byte sequences split across
        // provider chunk boundaries - sanitize instead of failing the append.
        const safe_buf = try frame.sanitizeUtf8(self.alloc, buf.items);
        errdefer self.alloc.free(safe_buf);
        buf.clearRetainingCapacity();
        try buf.appendSlice(self.alloc, safe_buf);
        self.alloc.free(safe_buf);

        return self.insertBlock(.{
            .seq = seq,
            .kind = kind,
            .buf = buf,
            .st = base_st,
            .spans = parsed.spans,
        });
    }

    /// Show tool result, collapsing long output like pi does:
    /// "... (N earlier lines, ctrl+o to expand)"
    fn pushToolResult(self: *Transcript, seq: u64, out: []const u8) AppendError!usize {
        var shown = out;
        var shown_owned: ?[]u8 = null;
        defer if (shown_owned) |buf| self.alloc.free(buf);

        if (try formatAskResultAlloc(self.alloc, out)) |pretty| {
            shown_owned = pretty;
            shown = pretty;
        }

        const max_tail = 6; // show last N lines
        var lines: usize = 0;
        for (shown) |c| {
            if (c == '\n') lines += 1;
        }
        if (shown.len > 0 and shown[shown.len - 1] != '\n') lines += 1;

        if (lines <= max_tail + 1) {
            // Short enough: show all
            return self.pushAnsi(seq, .tool, "", .{}, shown, theme.get().style(.tool_output, .{ .bg = .tool_success_bg }));
        }

        // Find where the tail starts
        const hidden = lines - max_tail;
        var skip: usize = 0;
        var nl_count: usize = 0;
        for (shown, 0..) |c, idx| {
            if (c == '\n') {
                nl_count += 1;
                if (nl_count == hidden) {
                    skip = idx + 1;
                    break;
                }
            }
        }

        return self.pushAnsi(seq, .tool, " ... ({d} earlier lines, ctrl+o to expand)\n", .{hidden}, shown[skip..], theme.get().style(.tool_output, .{ .bg = .tool_success_bg }));
    }

    /// Pi-profile tool call: one block per call, re-rendered in place when the
    /// result arrives (Pi's ToolExecutionComponent).
    fn appendPiToolCall(self: *Transcript, seq: u64, tc: core.providers.ToolCall, now_ms: i64) AppendError!void {
        const idx = owned: {
            const tool = try self.alloc.create(PiTool);
            errdefer self.alloc.destroy(tool);
            const name = try self.alloc.dupe(u8, tc.name);
            errdefer self.alloc.free(name);
            const args = try self.alloc.dupe(u8, tc.args);
            errdefer self.alloc.free(args);
            tool.* = .{ .name = name, .args = args, .started_ms = now_ms, .now_ms = now_ms };
            const slot = try self.pushBlock(seq, .tool, "", theme.get().style(.tool_output, .{ .bg = .tool_pending_bg }));
            self.blocks.items[slot].pi_tool = tool;
            break :owned slot;
        };
        self.tagToolAt(idx, toolGroup(tc.id), .call);
        try self.renderPiTool(&self.blocks.items[idx]);
    }

    fn appendPiToolResult(self: *Transcript, seq: u64, tr: core.providers.ToolResult, now_ms: i64) AppendError!void {
        const gid = toolGroup(tr.id);
        const idx = self.findPiTool(gid) orelse blk: {
            // A result without its call (replay, foreign id): render a
            // standalone block so nothing is lost. The row's clock never
            // started, so Pi shows no timing line for it.
            const tool = try self.alloc.create(PiTool);
            errdefer self.alloc.destroy(tool);
            const name = try self.alloc.dupe(u8, "tool");
            errdefer self.alloc.free(name);
            const args = try self.alloc.alloc(u8, 0);
            tool.* = .{ .name = name, .args = args };
            const new_idx = try self.pushBlock(seq, .tool, "", theme.get().style(.tool_output, .{ .bg = .tool_pending_bg }));
            self.blocks.items[new_idx].pi_tool = tool;
            self.tagToolAt(new_idx, gid, .call);
            break :blk new_idx;
        };
        const b = &self.blocks.items[idx];
        const tool = b.pi_tool.?;
        // Render against borrowed inputs and newly owned result fields. Keep
        // the live row and its previous snapshot intact until that succeeds.
        var next = tool.*;
        next.has_result = true;
        next.is_err = tr.is_err;
        // CM-9: the final result replaces any `onUpdate` snapshot the row was showing, so the row
        // is no longer partial: the output is drawn and the timer is final (`renderer.js:116-118`).
        next.partial = false;
        // Pi's timing line measures from the call to the result. The result's
        // own recorded duration (Pi's `durationMs`) wins when the executor
        // provides one; pz's tool results carry none yet, so the row's clock
        // is the source.
        next.now_ms = now_ms;
        next.out = try self.toolOutputText(tr.output);
        errdefer self.alloc.free(next.out);
        next.details = if (tr.details_json) |json| try self.alloc.dupe(u8, json) else null;
        errdefer if (next.details) |d| self.alloc.free(d);
        const about = if (agent_view.isAgent(tool.name))
            try agent_view.jobId(self.alloc, tr.details_json)
        else if (agent_view.isFlow(tool.name)) try agent_view.flowId(self.alloc, tr.details_json) else null;
        if (about) |id| next.job = id;
        next.diff = try diffFromDetails(self.alloc, tr.details_json);
        errdefer if (next.diff) |d| self.alloc.free(d);
        try self.renderPiToolAs(b, &next);
        if (tool.out.len != 0) self.alloc.free(tool.out);
        if (tool.diff) |d| self.alloc.free(d);
        if (tool.details) |d| self.alloc.free(d);
        tool.* = next;
        self.tagToolAt(idx, gid, .result);
    }

    fn findPiTool(self: *const Transcript, gid: u64) ?usize {
        var i = self.blocks.items.len;
        while (i > 0) {
            i -= 1;
            const b = &self.blocks.items[i];
            if (b.pi_tool != null and b.tool_gid == gid) return i;
        }
        return null;
    }

    fn renderPiTool(self: *Transcript, b: *Block) AppendError!void {
        try self.renderPiToolAs(b, b.pi_tool.?);
    }

    fn renderPiToolAs(self: *Transcript, b: *Block, tool: *const PiTool) AppendError!void {
        const t = theme.get();
        var r = try tool_view.render(self.alloc, .{
            .name = tool.name,
            .args_json = tool.args,
            .result = if (tool.has_result) .{
                .output = tool.out,
                .is_err = tool.is_err,
                .cancelled = tool.cancelled,
                .diff = if (tool.diff) |d| d else null,
            } else null,
            .details_json = tool.details,
            .expanded = tool.expanded,
            .duration_ms = null,
            .started_ms = tool.started_ms,
            .now_ms = tool.now_ms,
            .spark_write = self.spark_write,
            // CM-9: Pi's `renderResult` reads `options.isPartial` and cuts the previews by visual
            // lines at the width it is drawn at (`renderer.js:104-136`).
            .width = if (self.tool_width == 0) null else self.tool_width,
            .partial = tool.partial,
            .live = tool.agent != .none,
            // UX-47/UX-22: the user's `!command` is Pi's `BashExecutionComponent`.
            .bash_execution = tool.user_bash,
            .exclude_from_context = tool.exclude_from_context,
            .exit_code = tool.exit_code,
            .full_output_path = tool.truncated_path,
            .spin = tool.spin,
            // UX-47f: Pi's `outputPad`, the `paddingX` of every `Text` of the component
            // (`bash-execution.js:151,157-186`).
            .output_pad = self.output_pad,
        });
        defer r.deinit(self.alloc);

        // The tool owns the complete result for future expansion. Keep just the
        // current preview here, and finish allocating before replacing either
        // part of the previous display.
        const safe = try frame.sanitizeUtf8(self.alloc, r.text);
        errdefer self.alloc.free(safe);
        if (!tool.expanded and tool.has_result and b.spans.capacity > r.spans.len) {
            const compact = try self.alloc.alloc(Span, r.spans.len);
            b.spans.deinit(self.alloc);
            b.spans = .fromOwnedSlice(compact);
        } else {
            try b.spans.ensureTotalCapacityPrecise(self.alloc, r.spans.len);
        }
        b.buf.deinit(self.alloc);
        b.buf = .fromOwnedSlice(safe);
        b.spans.clearRetainingCapacity();

        const bg: frame.Color = if (agent_view.draws(tool.name))
            .default
        else if (!tool.has_result)
            t.tool_pending_bg
        else if (tool.is_err)
            t.tool_error_bg
        else
            t.tool_success_bg;
        // Pi's BashExecutionComponent has no tool background and bolds just
        // the command header (bash-execution.js:35-56,151).
        b.st = if (tool.user_bash) .{ .fg = t.muted } else .{ .fg = t.tool_output, .bg = bg };
        for (r.spans) |s| {
            b.spans.appendAssumeCapacity(.{
                .start = s.start,
                .end = s.end,
                .st = if (tool.user_bash)
                    .{ .fg = roleColor(s.role), .bold = s.role == .bash_mode or s.role == .dim_header }
                else
                    .{ .fg = roleColor(s.role), .bg = bg, .bold = s.role == .title },
            });
        }
        b.touch();
    }

    /// Reformat existing shell rows so the new indent appears on the next draw.
    pub fn setOutputPad(self: *Transcript, pad: u8) AppendError!void {
        if (self.output_pad == pad) return;
        self.output_pad = pad;
        for (self.blocks.items) |*block| {
            if (block.pi_tool) |tool| {
                if (tool.user_bash) try self.renderPiTool(block);
            }
        }
    }

    /// ctrl+o in Pi mode: expand or collapse every tool block (Pi's
    /// `toggleToolOutputExpansion`). Null when there is nothing to toggle.
    pub fn toggleToolExpansion(self: *Transcript) AppendError!?bool {
        // Stage only changed displays. The source output, details and line
        // caches stay on the live blocks, and an unchanged preview can be
        // discarded immediately even when it is a very long single line.
        const Change = struct {
            block: *Block,
            buf: std.ArrayListUnmanaged(u8),
            spans: std.ArrayListUnmanaged(Span),
            st: frame.Style,
        };
        var pending: std.ArrayListUnmanaged(Change) = .empty;
        defer pending.deinit(self.alloc);
        errdefer {
            for (pending.items) |*p| {
                p.buf.deinit(self.alloc);
                p.spans.deinit(self.alloc);
            }
        }

        var target: ?bool = null;
        for (self.blocks.items) |*b| {
            const tool = b.pi_tool orelse continue;
            if (target == null) target = !tool.expanded;
            if (tool.expanded == target.?) continue;
            var candidate = tool.*;
            candidate.expanded = target.?;
            var next = Block{ .kind = .tool, .buf = .empty, .st = .{} };
            errdefer next.deinit(self.alloc);
            try self.renderPiToolAs(&next, &candidate);
            if (sameToolPreview(b, &next)) {
                next.deinit(self.alloc);
                continue;
            }
            try pending.append(self.alloc, .{ .block = b, .buf = next.buf, .spans = next.spans, .st = next.st });
        }

        // No fallible work follows. A failed toggle leaves every row in its
        // original state so a second press retries in the same direction.
        const expanded = target orelse return null;
        for (pending.items) |p| {
            p.block.buf.deinit(self.alloc);
            p.block.spans.deinit(self.alloc);
            p.block.buf = p.buf;
            p.block.spans = p.spans;
            p.block.st = p.st;
            p.block.touch();
        }
        for (self.blocks.items) |b| {
            if (b.pi_tool) |tool| tool.expanded = expanded;
        }
        return expanded;
    }

    fn sameToolPreview(a: *const Block, b: *const Block) bool {
        if (a.spans.items.len != b.spans.items.len or !frame.Style.eql(a.st, b.st)) return false;
        if (!std.mem.eql(u8, a.text(), b.text())) return false;
        for (a.spans.items, b.spans.items) |left, right| {
            if (!std.meta.eql(left, right)) return false;
        }
        return true;
    }

    /// Pi's bashExecution status: the user interrupted the command, so the
    /// block's status line reads `(cancelled)`.
    pub fn markToolCancelled(self: *Transcript, id: []const u8) AppendError!void {
        const idx = self.findPiTool(toolGroup(id)) orelse return;
        const b = &self.blocks.items[idx];
        b.pi_tool.?.cancelled = true;
        try self.renderPiTool(b);
    }

    /// UX-47/UX-22: the user's own `!command` starts. Pi's interactive mode adds a
    /// `BashExecutionComponent` to the chat (`interactive-mode.js:5848-5876`), *not* a user
    /// message and *not* a tool row: `$ command` with the Loader under it while the shell works.
    pub fn piBashStart(self: *Transcript, command: []const u8, exclude_from_context: bool, now_ms: i64) AppendError!void {
        const idx = owned: {
            const tool = try self.alloc.create(PiTool);
            errdefer self.alloc.destroy(tool);
            const name = try self.alloc.dupe(u8, "bash");
            errdefer self.alloc.free(name);
            const args = try self.alloc.dupe(u8, command);
            errdefer self.alloc.free(args);
            tool.* = .{
                .name = name,
                .args = args,
                .started_ms = now_ms,
                .now_ms = now_ms,
                .user_bash = true,
                .exclude_from_context = exclude_from_context,
            };
            const slot = try self.pushBlock(self.takeSeq(), .tool, "", .{});
            self.blocks.items[slot].pi_tool = tool;
            break :owned slot;
        };
        try self.renderPiTool(&self.blocks.items[idx]);
    }

    /// The command finished: `setComplete(exitCode, cancelled, …)` (`bash-execution.js:88-103`).
    /// The output replaces the loader; `(cancelled)` and `(exit N)` are the row's status.
    /// `full_output_path` is Pi's `fullOutputPath`, the file the whole output went to when the
    /// output was cut to `DEFAULT_MAX_LINES`/`DEFAULT_MAX_BYTES` (`core/bash-executor.js:92-110`);
    /// the row then ends its status parts with
    /// `Output truncated. Full output: <path>` in the warning colour (`bash-execution.js:180-186`).
    pub fn piBashFinish(
        self: *Transcript,
        output: []const u8,
        exit_code: ?i64,
        cancelled: bool,
        full_output_path: ?[]const u8,
    ) AppendError!void {
        const idx = self.findPiUserBash() orelse return;
        const b = &self.blocks.items[idx];
        const tool = b.pi_tool.?;
        tool.has_result = true;
        tool.cancelled = cancelled;
        tool.exit_code = exit_code;
        tool.is_err = !cancelled and (exit_code orelse 0) != 0;
        const clean = try self.bashDisplayText(output);
        if (tool.out.len != 0) self.alloc.free(tool.out);
        tool.out = clean;
        if (tool.truncated_path) |old| self.alloc.free(old);
        tool.truncated_path = null;
        if (full_output_path) |path| tool.truncated_path = try self.alloc.dupe(u8, path);
        try self.renderPiTool(b);
    }

    /// The newest user `!command` row, if any (the one `piBashFinish` completes).
    fn findPiUserBash(self: *Transcript) ?usize {
        var i = self.blocks.items.len;
        while (i > 0) {
            i -= 1;
            const b = &self.blocks.items[i];
            if (b.pi_tool) |t| if (t.user_bash) return i;
        }
        return null;
    }

    /// Pi's `appendOutput` (`bash-execution.js:69-86`): `stripAnsi(chunk)` and CRLF/CR folded to
    /// LF. The output of a `!command` is the shell's own bytes, not a provider's text.
    pub fn bashDisplayText(self: *Transcript, output: []const u8) ![]u8 {
        const clean = try stripAnsi(self.alloc, output);
        // `stripAnsi` hands back `output` itself when there is no escape to remove.
        defer if (clean.ptr != output.ptr) self.alloc.free(clean);
        const safe = try frame.sanitizeUtf8(self.alloc, clean);
        defer self.alloc.free(safe);
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        errdefer buf.deinit(self.alloc);
        try appendNormalized(self.alloc, &buf, safe);
        return buf.toOwnedSlice(self.alloc);
    }

    /// Pi's `getTextOutput` (`core/tools/render-utils.js:60-78`) as the tool renderers use it:
    /// `sanitizeBinaryOutput(stripAnsi(text)).replace(/\r/g, "")`.
    ///
    /// `sanitizeBinaryOutput` (`utils/shell.js`) removes the control characters a cell cannot
    /// draw (`\x00-\x08`, `\x0B`, `\x0C`, `\x0E-\x1F`, `U+FFF9..U+FFFB`) and keeps tab, newline
    /// and carriage return; the carriage returns then go. Column runs of spaces and tabs are not
    /// touched here: Pi's `Text` renders a tab as three spaces (`pi-tui/dist/components/text.js:52`)
    /// and keeps every other space, which is why `ls -la` stays aligned (UX-48).
    fn toolOutputText(self: *Transcript, raw: []const u8) ![]u8 {
        const plain = try stripAnsi(self.alloc, raw);
        // `stripAnsi` hands back `raw` itself when there is no escape to remove.
        defer if (plain.ptr != raw.ptr) self.alloc.free(plain);
        var out: std.ArrayListUnmanaged(u8) = .empty;
        errdefer out.deinit(self.alloc);
        var i: usize = 0;
        while (i < plain.len) {
            const n = std.unicode.utf8ByteSequenceLength(plain[i]) catch 1;
            const end = @min(plain.len, i + n);
            if (n == 1) {
                const c = plain[i];
                if (c == '\r') {
                    i += 1;
                    continue;
                }
                const drop = (c <= 0x08) or c == 0x0b or c == 0x0c or (c >= 0x0e and c <= 0x1f);
                if (drop) {
                    i += 1;
                    continue;
                }
            } else if (n == 3) {
                const cp = std.unicode.utf8Decode(plain[i..end]) catch 0;
                if (cp >= 0xfff9 and cp <= 0xfffb) {
                    i = end;
                    continue;
                }
            }
            try out.appendSlice(self.alloc, plain[i..end]);
            i = end;
        }
        return out.toOwnedSlice(self.alloc);
    }

    /// Pi's `showStatus`: a dim line at the end of the chat, replaced in place
    /// when the previous message was also a status line.
    pub fn piShowStatus(self: *Transcript, text: []const u8) AppendError!void {        const safe = try frame.sanitizeUtf8(self.alloc, text);
        defer self.alloc.free(safe);
        if (self.blocks.items.len > 0) {
            const last = &self.blocks.items[self.blocks.items.len - 1];
            if (last.pi_status) {
                last.buf.clearRetainingCapacity();
                try last.buf.appendSlice(self.alloc, safe);
                last.touch();
                return;
            }
        }
        const idx = try self.pushBlock(self.takeSeq(), .meta, text, theme.get().style(.dim, .{}));
        self.blocks.items[idx].pi_status = true;
    }

    /// The text of the trailing status line, when the last block is one.
    /// UXJ-14: the MCP status row reads it back so it clears its own line and
    /// never a `/model` status that replaced it.
    pub fn piStatusText(self: *Transcript) ?[]const u8 {
        if (self.blocks.items.len == 0) return null;
        const last = &self.blocks.items[self.blocks.items.len - 1];
        if (!last.pi_status) return null;
        return last.buf.items;
    }

    /// Removes the trailing status line, when the last block is one: Pi's
    /// `showStatus` with no text clears the line it wrote.
    pub fn piClearStatus(self: *Transcript) void {
        if (self.blocks.items.len == 0) return;
        if (!self.blocks.items[self.blocks.items.len - 1].pi_status) return;
        self.dropLastBlock();
    }

    /// Remove a transient status belonging to its original publisher. A prompt,
    /// tool event or error may have appended another block since it was drawn.
    pub fn piClearOwnedStatus(self: *Transcript, seq: u64, expected: []const u8) bool {
        var i = self.blocks.items.len;
        while (i > 0) {
            i -= 1;
            const block = &self.blocks.items[i];
            if (block.seq != seq or !block.pi_status or !std.mem.eql(u8, block.buf.items, expected)) continue;
            var old = self.blocks.orderedRemove(i);
            old.deinit(self.alloc);
            return true;
        }
        return false;
    }

    fn setToolCallStatus(self: *Transcript, gid: u64, is_err: bool) void {
        if (gid == 0) return;
        var i = self.blocks.items.len;
        while (i > 0) {
            i -= 1;
            var b = &self.blocks.items[i];
            if (b.tool_gid != gid or b.tool_phase != .call) continue;
            b.st.bg = if (is_err) theme.get().tool_error_bg else theme.get().tool_success_bg;
            b.touch();
            return;
        }
    }

    fn tagToolAt(self: *Transcript, idx: usize, gid: u64, phase: ToolPhase) void {
        if (idx >= self.blocks.items.len) return;
        var b = &self.blocks.items[idx];
        b.tool_gid = gid;
        b.tool_phase = phase;
    }
};

fn toolGroup(id: []const u8) u64 {
    if (id.len == 0) return 0;
    return std.hash.Wyhash.hash(0, id);
}

fn needsGap(prev: *const Block, cur: *const Block) bool {
    // UX-46c: a pi chat-container document brings its own leading `Spacer(1)`
    // row (`modes/interactive/interactive-mode.js:5766`, `:5643`), so the
    // transcript's one-row inter-block gap would be a second blank row above
    // the document's first `DynamicBorder`. pi shows exactly one.
    if (cur.document) return false;
    if (prev.tool_gid != 0 and prev.tool_gid == cur.tool_gid) return false;
    // Agents that were started together read as one list.
    if (prev.pi_tool) |above| if (cur.pi_tool) |below| if (agent_view.isAgent(above.name) and agent_view.isAgent(below.name)) return false;
    return true;
}

/// The identity of a block's wrapped row count (`blockLineCount`). A thinking
/// block's count also depends on whether its text is drawn (UXJ-18), so the
/// fold state is part of the key.
fn blockRowsKey(b: *const Block, tr: *const Transcript) u64 {
    var h = std.hash.Wyhash.init(@intFromEnum(b.kind));
    if (b.kind == .thinking) h.update(&.{@intFromBool(tr.thinkingBody(b))});
    h.update(b.text());
    return h.final();
}

/// UXJ-17/18: the rows a thinking block takes at `w`: the header row, plus the
/// wrapped thinking while the block is expanded.
fn thinkingRows(tr: *const Transcript, b: *const Block, w: usize) usize {
    if (b.buf.items.len == 0 or w == 0) return 0;
    return 1 + if (tr.thinkingBody(b)) countLines(b.text(), w) else 0;
}

/// UX-46b: the width a block is wrapped at, given the width the transcript's
/// text takes at that size and the column it reserves as left padding.///
/// Every chat block is drawn one column in (pi's messages carry their own
/// `Markdown(text, 1, 1)` padding); a chat-container document is not, because
/// pi's `DynamicBorder` spans the terminal and its `Markdown` brings its own
/// margin — so it takes the padding column as well.
fn blockWidth(b: *const Block, text_w: usize, pad: usize) usize {
    return if (b.document) text_w + pad else text_w;
}

/// UX-46b: the column a block's text starts at.
fn blockX(b: *const Block, content_x: usize, rect_x: usize) usize {
    return if (b.document) rect_x else content_x;
}

/// Everything the lines of a whole frame depend on besides the blocks
/// themselves: the document width, the palette and the colour depth the
/// escapes are encoded in (IR-6). A theme reload changes the theme *value*, not
/// just the pointer, so the tokens' colours are hashed (no padding byte is
/// read: `Color` is a tagged union).
fn frameKey(width: usize, cap: color_detect.ColorDepth, thinking: Transcript.ThinkingView) u64 {
    const t = theme.get();
    var h = std.hash.Wyhash.init(0x1_6);
    h.update(std.mem.asBytes(&width));
    const depth: u8 = @intFromEnum(cap);
    h.update(&.{depth});
    // UXJ-18: which of the three thinking states the blocks are painted in is
    // part of every block's identity, so one press of the toggle repaints the
    // document once.
    h.update(&.{@intFromEnum(thinking)});
    const faint: u8 = @intFromBool(t.faint_neutrals);
    h.update(&.{faint});
    inline for (std.enums.values(theme.Token)) |tok| {
        const code = colorCode(t.color(tok));
        h.update(std.mem.asBytes(&code));
    }
    return h.final();
}

fn colorCode(c: frame.Color) u32 {
    return switch (c) {
        .default => 0,
        .idx => |v| 0x0100_0000 | @as(u32, v),
        .rgb => |v| 0x0200_0000 | @as(u32, v),
    };
}

/// The theme colour of a Pi-profile tool text role.
fn roleColor(role: tool_view.Role) frame.Color {
    const t = theme.get();
    return switch (role) {
        .title => t.tool_title,
        .path => t.accent,
        .bash_mode => t.bash_mode,
        .bash_rule => t.bash_mode,
        .output => t.tool_output,
        .muted => t.muted,
        .dim => t.dim,
        .dim_header => t.dim,
        .ok => t.success,
        .err => t.err,
        .warn => t.warn,
        .diff_add => t.tool_diff_add,
        .diff_rm => t.tool_diff_rm,
        .diff_ctx => t.tool_diff_ctx,
    };
}

/// The edit tool's unified diff travels in the result's details JSON.
fn diffFromDetails(alloc: std.mem.Allocator, details_json: ?[]const u8) std.mem.Allocator.Error!?[]u8 {
    const raw = details_json orelse return null;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer parsed.deinit();
    switch (parsed.value) {
        .object => |o| {
            const field = o.get("diff") orelse return null;
            return switch (field) {
                .string => |s| try alloc.dupe(u8, s),
                else => null,
            };
        },
        else => return null,
    }
}

// -- Tool call formatting --

fn fmtToolCall(alloc: std.mem.Allocator, name: []const u8, args: []const u8) ![]u8 {
    const disp = try tool_display.makeAlloc(alloc, name, args, 160);
    defer alloc.free(disp);
    return std.fmt.allocPrint(alloc, " $ {s}", .{disp});
}

const AskResult = struct {
    cancelled: bool,
    answers: []const AskAnswer,
};

const AskAnswer = struct {
    id: []const u8,
    answer: []const u8,
    index: usize,
};

fn formatAskResultAlloc(alloc: std.mem.Allocator, out: []const u8) std.mem.Allocator.Error!?[]u8 {
    const trimmed = std.mem.trim(u8, out, " \t\r\n");
    if (trimmed.len < 2 or trimmed[0] != '{') return null;

    const parsed = std.json.parseFromSlice(AskResult, alloc, trimmed, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer parsed.deinit();

    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(alloc);

    if (parsed.value.cancelled) {
        try buf.appendSlice(alloc, "ask: cancelled");
        return try buf.toOwnedSlice(alloc);
    }
    if (parsed.value.answers.len == 0) {
        try buf.appendSlice(alloc, "ask: no answers");
        return try buf.toOwnedSlice(alloc);
    }

    const noun = if (parsed.value.answers.len == 1) "answer" else "answers";
    try buf.print(alloc, "ask: {d} {s}\n", .{ parsed.value.answers.len, noun });
    for (parsed.value.answers, 0..) |ans, i| {
        try buf.print(alloc, "  [{d}] {s}: {s}", .{ ans.index, ans.id, ans.answer });
        if (i + 1 < parsed.value.answers.len) try buf.append(alloc, '\n');
    }
    return try buf.toOwnedSlice(alloc);
}

// -- Word wrap --

/// The word-wrap rule lives in `wrap.zig` so the tool row's visual-line previews count exactly
/// the rows this transcript draws (`src/modes/tui/wrap.zig`).
pub const WrapIter = wrap.WrapIter;
pub const wrapIter = wrap.wrapIter;

pub const MdWrapIter = struct {
    text: []const u8,
    pos: usize,
    w: usize,
    line_wit: ?WrapIter = null,

    pub fn next(self: *MdWrapIter) ?[]const u8 {
        if (self.w == 0) return null;
        while (true) {
            if (self.line_wit) |*wit| {
                if (wit.next()) |seg| return seg;
                self.line_wit = null;
            }
            if (self.pos >= self.text.len) return null;

            const start = self.pos;
            var i = start;
            while (i < self.text.len and self.text[i] != '\n') : (i += 1) {}
            const line = self.text[start..i];
            self.pos = if (i < self.text.len) i + 1 else i;

            if (line.len == 0) return line;
            if (tbl.isTableLine(line)) return line;

            self.line_wit = wrapIter(line, self.w);
        }
    }
};

pub fn mdWrapIter(text: []const u8, w: usize) MdWrapIter {
    return .{ .text = text, .pos = 0, .w = w };
}


pub fn countLines(text: []const u8, w: usize) usize {
    if (w == 0) return 0;
    if (text.len == 0) return 0;
    var n: usize = 0;
    var it = wrapIter(text, w);
    while (it.next() != null) n += 1;
    return n;
}

fn countMdLines(text: []const u8, w: usize) usize {
    if (w == 0) return 0;
    if (text.len == 0) return 0;
    var n: usize = 0;
    var it = mdWrapIter(text, w);
    var pending: ?[]const u8 = null;
    while (true) {
        const line = if (pending) |p| blk: {
            pending = null;
            break :blk p;
        } else it.next() orelse break;

        if (tbl.isTableLine(line)) {
            if (it.next()) |sep_line| {
                if (tbl.isSepLine(sep_line)) {
                    var data_n: usize = 0;
                    while (it.next()) |tbl_line| {
                        if (!tbl.isTableLine(tbl_line)) {
                            pending = tbl_line;
                            break;
                        }
                        data_n += 1;
                    }
                    n += tbl.visualRows(data_n);
                    continue;
                }
                pending = sep_line;
            }
        }

        n += 1;
    }
    return n;
}

// -- Per-span styled write --

fn writeStyled(
    frm: *frame.Frame,
    x: usize,
    y: usize,
    line: []const u8,
    base_off: usize,
    blk: *const Block,
) (frame.Frame.PosError || error{InvalidUtf8})!usize {
    if (x >= frm.w or y >= frm.h) return error.OutOfBounds;
    const wcwidth = @import("wcwidth.zig").wcwidth;

    var col = x;
    var ct: usize = 0;
    var it = (std.unicode.Utf8View.init(line) catch return error.InvalidUtf8).iterator();
    var byte_pos: usize = 0;
    while (col < frm.w) {
        const cp = it.nextCodepoint() orelse break;
        const cp_len = std.unicode.utf8CodepointSequenceLength(cp) catch 1;
        const st = blk.styleAt(base_off + byte_pos);
        byte_pos += cp_len;
        // Skip control chars to prevent terminal escape leaking
        if (cp < 0x20 and cp != '\t') continue;
        if (cp == 0x7f) continue;
        // UX-48: Pi's `Text` renders a tab as three spaces
        // (`pi-tui/dist/components/text.js:52`: `text.replace(/\t/g, "   ")`), never one.
        if (cp == '\t') {
            var k: usize = 0;
            while (k < 3 and col < frm.w) : (k += 1) {
                frm.cells[y * frm.w + col] = .{ .cp = ' ', .style = st };
                col += 1;
            }
            ct += 1;
            continue;
        }
        const w: usize = wcwidth(cp);
        if (w == 0) continue;
        if (col + w > frm.w) break;
        frm.cells[y * frm.w + col] = .{ .cp = cp, .style = st };
        if (w == 2) {
            frm.cells[y * frm.w + col + 1] = .{ .cp = frame.Frame.wide_pad, .style = st };
        }
        col += w;
        ct += 1;
    }
    return ct;
}

// -- ANSI parsing --

const ParseResult = struct {
    buf: std.ArrayListUnmanaged(u8),
    spans: std.ArrayListUnmanaged(Span),
};

pub fn parseAnsi(alloc: std.mem.Allocator, text: []const u8, base_st: frame.Style) !ParseResult {
    // Fast path: no ESC
    if (std.mem.indexOfScalar(u8, text, 0x1b) == null) {
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        try buf.appendSlice(alloc, text);
        return .{ .buf = buf, .spans = .empty };
    }

    const State = enum { text, esc, csi, osc };

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    try buf.ensureTotalCapacity(alloc, text.len);
    errdefer buf.deinit(alloc);

    var spans: std.ArrayListUnmanaged(Span) = .empty;
    errdefer spans.deinit(alloc);

    var cur_st = base_st;
    var span_start: ?usize = null;
    var seq_start: usize = 0;

    var i: usize = 0;
    var state: State = .text;
    while (i < text.len) {
        state = sw: switch (state) {
            .text => {
                if (text[i] == 0x1b) {
                    i += 1;
                    continue :sw .esc;
                }
                buf.appendAssumeCapacity(text[i]);
                i += 1;
                break :sw .text; // re-enter while loop for bounds check
            },
            .esc => {
                if (i >= text.len) break :sw .text;
                switch (text[i]) {
                    '[' => {
                        i += 1;
                        seq_start = i;
                        continue :sw .csi;
                    },
                    ']' => {
                        i += 1;
                        continue :sw .osc;
                    },
                    else => {
                        // Simple ESC+char — skip
                        i += 1;
                        break :sw .text; // re-enter while loop for bounds check
                    },
                }
            },
            .csi => {
                while (i < text.len) {
                    if (text[i] >= 0x40 and text[i] <= 0x7e) {
                        const cmd = text[i];
                        i += 1;
                        if (cmd == 'm') {
                            // Close open span before style change
                            if (span_start) |ss| {
                                if (buf.items.len > ss) {
                                    try spans.append(alloc, .{
                                        .start = ss,
                                        .end = buf.items.len,
                                        .st = cur_st,
                                    });
                                }
                                span_start = null;
                            }
                            cur_st = applySgr(text[seq_start .. i - 1], base_st, cur_st);
                            if (!frame.Style.eql(cur_st, base_st)) {
                                span_start = buf.items.len;
                            }
                        }
                        break;
                    }
                    i += 1;
                }
                break :sw .text; // re-enter while loop for bounds check
            },
            .osc => {
                while (i < text.len) {
                    if (text[i] == 0x07) {
                        i += 1;
                        break;
                    }
                    if (text[i] == 0x1b and i + 1 < text.len and text[i + 1] == '\\') {
                        i += 2;
                        break;
                    }
                    i += 1;
                }
                break :sw .text; // re-enter while loop for bounds check
            },
        };
    }

    // Close trailing span
    if (span_start) |ss| {
        if (buf.items.len > ss) {
            try spans.append(alloc, .{
                .start = ss,
                .end = buf.items.len,
                .st = cur_st,
            });
        }
    }

    return .{ .buf = buf, .spans = spans };
}

fn applySgr(params: []const u8, base: frame.Style, cur: frame.Style) frame.Style {
    var st = cur;
    var it = SgrIter{ .data = params };
    while (it.next()) |code| {
        switch (code) {
            0 => st = base,
            1 => st.bold = true,
            2 => st.dim = true,
            3 => st.italic = true,
            4 => st.underline = true,
            7 => st.inverse = true,
            22 => {
                st.bold = false;
                st.dim = false;
            },
            23 => st.italic = false,
            24 => st.underline = false,
            27 => st.inverse = false,
            30...37 => st.fg = .{ .idx = @intCast(code - 30) },
            38 => {
                if (parseExtColor(&it)) |c| st.fg = c;
            },
            39 => st.fg = base.fg,
            40...47 => st.bg = .{ .idx = @intCast(code - 40) },
            48 => {
                if (parseExtColor(&it)) |c| st.bg = c;
            },
            49 => st.bg = base.bg,
            90...97 => st.fg = .{ .idx = @intCast(code - 90 + 8) },
            100...107 => st.bg = .{ .idx = @intCast(code - 100 + 8) },
            else => {}, // unhandled SGR codes (strikethrough, overline, fonts, etc.)
        }
    }
    return st;
}

fn parseExtColor(it: *SgrIter) ?frame.Color {
    const mode = it.next() orelse return null;
    switch (mode) {
        5 => {
            const n = it.next() orelse return null;
            return .{ .idx = @intCast(n & 0xff) };
        },
        2 => {
            const r = it.next() orelse return null;
            const g = it.next() orelse return null;
            const b = it.next() orelse return null;
            const rgb: u24 = (@as(u24, @intCast(r & 0xff)) << 16) |
                (@as(u24, @intCast(g & 0xff)) << 8) |
                @as(u24, @intCast(b & 0xff));
            return .{ .rgb = rgb };
        },
        else => return null,
    }
}

const SgrIter = struct {
    data: []const u8,
    pos: usize = 0,
    done: bool = false,

    fn next(self: *SgrIter) ?u16 {
        if (self.done) return null;
        if (self.pos >= self.data.len) {
            self.done = true;
            // Bare \x1b[m (empty params) => implicit reset (0)
            // Also handles trailing semicolon like "1;"
            return 0;
        }
        var val: u16 = 0;
        var found_digit = false;
        while (self.pos < self.data.len) {
            const c = self.data[self.pos];
            self.pos += 1;
            if (c == ';') return if (found_digit) val else 0;
            if (c >= '0' and c <= '9') {
                val = val *% 10 +% @as(u16, c - '0');
                found_digit = true;
            }
        }
        self.done = true;
        return if (found_digit) val else 0;
    }
};

// -- ANSI stripping (kept for non-tool blocks) --

pub fn stripAnsi(alloc: std.mem.Allocator, text: []const u8) ![]const u8 {
    // Quick check: no ESC → return original
    if (std.mem.indexOfScalar(u8, text, 0x1b) == null)
        return text;

    var out: std.ArrayListUnmanaged(u8) = .empty;
    try out.ensureTotalCapacity(alloc, text.len);
    errdefer out.deinit(alloc);

    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == 0x1b) {
            i += 1;
            if (i >= text.len) break;
            if (text[i] == '[') {
                // CSI sequence: skip until command byte (0x40-0x7e)
                i += 1;
                while (i < text.len) {
                    if (text[i] >= 0x40 and text[i] <= 0x7e) {
                        i += 1;
                        break;
                    }
                    i += 1;
                }
            } else {
                // Simple ESC+char
                i += 1;
            }
        } else {
            try out.append(alloc, text[i]);
            i += 1;
        }
    }

    return try out.toOwnedSlice(alloc);
}

// -- Utilities --

fn fillBgRow(frm: *frame.Frame, rx: usize, y: usize, rw: usize, bg: frame.Color) frame.Frame.PosError!void {
    var x = rx;
    while (x < rx + rw) : (x += 1) {
        try frm.set(x, y, ' ', .{ .bg = bg });
    }
}

fn cpCount(text: []const u8) usize {
    return wc.strwidth(text);
}

const ensureUtf8 = frame.ensureUtf8;
const clipCols = frame.clipCols;

fn writeEllipsisUtf8(
    frm: *frame.Frame,
    x: usize,
    y: usize,
    max_w: usize,
    text: []const u8,
    st: frame.Style,
) (frame.Frame.PosError || error{InvalidUtf8})!usize {
    if (max_w == 0 or text.len == 0) return 0;

    const fit = try clipCols(text, max_w);
    if (fit.len == text.len or max_w <= 3) {
        if (max_w <= 3 and fit.len < text.len) {
            var i: usize = 0;
            while (i < max_w) : (i += 1) {
                try frm.set(x + i, y, '.', st);
            }
            return max_w;
        }
        return try frm.write(x, y, fit, st);
    }

    const base = try clipCols(text, max_w - 3);
    var col = try frm.write(x, y, base, st);
    var i: usize = 0;
    while (i < 3 and col < max_w) : (i += 1) {
        try frm.set(x + col, y, '.', st);
        col += 1;
    }
    return col;
}


fn rowAscii(frm: *const frame.Frame, y: usize, out: []u8) ![]const u8 {
    std.debug.assert(out.len >= frm.w);
    var x: usize = 0;
    while (x < frm.w) : (x += 1) {
        const c = try frm.cell(x, y);
        out[x] = if (c.cp <= 0x7f) @intCast(c.cp) else '?';
    }
    return out[0..frm.w];
}

fn frameRowsSnap(
    alloc: std.mem.Allocator,
    frm: *const frame.Frame,
    y0: usize,
    y1: usize,
) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);

    const raw = try alloc.alloc(u8, frm.w);
    defer alloc.free(raw);

    var y = y0;
    while (y <= y1) : (y += 1) {
        if (y != y0) try out.append(alloc, '\n');
        const row = try rowAscii(frm, y, raw);
        const trimmed = std.mem.trimEnd(u8, row, " ");
        try out.print(alloc, "{d}:{s}", .{ y, trimmed });
    }
    return out.toOwnedSlice(alloc);
}

fn allocBigMdTable(alloc: std.mem.Allocator, n: usize) ![]u8 {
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

fn tableBorderCols(frm: *const frame.Frame, y: usize, out: []usize) !usize {
    var n: usize = 0;
    var x: usize = 0;
    while (x < frm.w) : (x += 1) {
        const c = try frm.cell(x, y);
        const is_border = c.cp == 0x2502 or // │
            c.cp == 0x251C or // ├
            c.cp == 0x253C or // ┼
            c.cp == 0x2524 or // ┤
            c.cp == 0x250C or // ┌
            c.cp == 0x252C or // ┬
            c.cp == 0x2510 or // ┐
            c.cp == 0x2514 or // └
            c.cp == 0x2534 or // ┴
            c.cp == 0x2518; // ┘
        if (!is_border) continue;
        if (n < out.len) out[n] = x;
        n += 1;
    }
    return n;
}

// ============================================================
// Tests
// ============================================================

const expectSnapText = @import("../../test/helpers.zig").expectSnapText;

fn collectLines(alloc: std.mem.Allocator, it_ptr: anytype) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);

    var first = true;
    while (it_ptr.next()) |line| {
        if (!first) try out.append(alloc, '\n');
        first = false;
        try out.appendSlice(alloc, line);
    }
    return out.toOwnedSlice(alloc);
}

fn appendColor(out: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator, c: frame.Color) !void {
    switch (c) {
        .default => try out.appendSlice(alloc, "default"),
        .idx => |idx| try out.print(alloc, "idx:{d}", .{idx}),
        .rgb => |rgb| try out.print(alloc, "rgb:{x:0>6}", .{rgb}),
    }
}

fn styledTextSnap(alloc: std.mem.Allocator, text: []const u8, spans: []const Span) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);

    try out.print(alloc, "buf={s}", .{text});
    if (spans.len == 0) {
        try out.appendSlice(alloc, "\nspans=0");
        return out.toOwnedSlice(alloc);
    }

    for (spans) |span| {
        try out.print(alloc, "\nspan {d}..{d} fg=", .{ span.start, span.end });
        try appendColor(&out, alloc, span.st.fg);
        try out.appendSlice(alloc, " bg=");
        try appendColor(&out, alloc, span.st.bg);
        try out.print(alloc, " bold={d} dim={d} italic={d} underline={d} inverse={d}", .{
            @intFromBool(span.st.bold),
            @intFromBool(span.st.dim),
            @intFromBool(span.st.italic),
            @intFromBool(span.st.underline),
            @intFromBool(span.st.inverse),
        });
    }
    return out.toOwnedSlice(alloc);
}

test "PZZ agent rows form one list and follow their jobs after the call returned" {
    const a = std.testing.allocator;
    var tr = Transcript.init(a);
    defer tr.deinit();
    tr.pi = true;
    const started = "Async: scout [subagent-1]";
    const working = "{\"agents\":[{\"agent\":\"scout\",\"id\":\"subagent-1\",\"title\":\"Survey\",\"state\":\"running\",\"background\":true}]}";
    const done = "{\"agents\":[{\"agent\":\"scout\",\"id\":\"subagent-1\",\"title\":\"Survey\",\"state\":\"done\",\"background\":true,\"tools\":2,\"ms\":4000}]}";
    for ([_][]const u8{ "c1", "c2" }) |id| {
        try tr.append(.{ .tool_call = .{ .id = id, .name = "subagent", .args = "{\"agent\":\"scout\",\"task\":\"Survey\",\"async\":true}" } });
    }
    for ([_][]const u8{ "c1", "c2" }) |id| {
        try tr.append(.{ .tool_result = .{ .id = id, .output = started, .details_json = working } });
    }
    try std.testing.expect(!needsGap(&tr.blocks.items[0], &tr.blocks.items[1]));
    const at = tr.agentRow(.agent, "c1", "subagent-1", 0, true).?;
    try std.testing.expect(tr.agentShown(at, .none, 0));
    try std.testing.expect(std.mem.endsWith(u8, tr.blocks.items[0].text(), "Started in the background"));
    try tr.followAgent(at, "subagent-1", .working, 0, working);
    try std.testing.expect(std.mem.endsWith(u8, tr.blocks.items[0].text(), "Working in the background"));
    try tr.followAgent(at, "subagent-1", .done, 0, done);
    try std.testing.expect(tr.agentShown(at, .done, 0));
    try std.testing.expect(std.mem.endsWith(u8, tr.blocks.items[0].text(), "Done \u{b7} 2 tools \u{b7} 4s"));
    try std.testing.expect(std.mem.endsWith(u8, tr.blocks.items[1].text(), "Started in the background"));
    // Another job, a call that is gone and no call at all have no row.
    try std.testing.expect(tr.agentRow(.agent, "c1", "subagent-9", 0, true) == null);
    try std.testing.expect(tr.agentRow(.agent, "c3", "subagent-1", 0, true) == null and tr.agentRow(.agent, "", "subagent-1", 0, true) == null);
}

test "transcript appends provider events and renders fixed-height tail" {
    var tr = Transcript.init(std.testing.allocator);
    defer tr.deinit();

    // A timed thinking header is wider. Keep its duration deterministic in
    // this fixture so the width-24 assertions exercise the viewport.
    const now_ms = 1000;
    try tr.appendSeqAt(1, .{ .text = "one" }, now_ms);
    try tr.appendSeqAt(2, .{ .thinking = "two" }, now_ms);
    try tr.appendSeqAt(3, .{ .tool_call = .{
        .id = "c1",
        .name = "read",
        .args = "{}",
    } }, now_ms);
    try tr.appendSeqAt(4, .{ .text = "three" }, now_ms);

    // 4 blocks: text("one"), thinking, tool, text("three")
    try std.testing.expectEqual(@as(usize, 4), tr.count());

    // 4 blocks + 3 gaps = 7 lines; show last 5 to see two, $ read, three
    var frm = try frame.Frame.init(std.testing.allocator, 24, 5);
    defer frm.deinit(std.testing.allocator);
    try tr.render(&frm, .{
        .x = 0,
        .y = 0,
        .w = 24,
        .h = 5,
    });

    // Lines: two(0), gap(1), $ read(2), gap(3), three(4)
    var raw: [24]u8 = undefined;
    const r0 = try rowAscii(&frm, 0, raw[0..]);
    try std.testing.expect(std.mem.indexOf(u8, r0, "two") != null);
    const r2 = try rowAscii(&frm, 2, raw[0..]);
    try std.testing.expect(std.mem.indexOf(u8, r2, "$ read") != null);
    const r4 = try rowAscii(&frm, 4, raw[0..]);
    try std.testing.expect(std.mem.indexOf(u8, r4, "three") != null);
}

test "IR7 images: an image block is one placeholder row in regular mode" {
    // D3: Pi's regular mode cannot place an image (there is no absolute cursor
    // addressing), so an image block degrades to the one line that names it.
    // Pi reserves Kitty image rows (`tms:168-211,449-466`); pz's deferred item
    // D-B is the rest of that parity. Fullscreen and native keep the eight
    // rows the terminal draws the picture over.
    const alloc = std.testing.allocator;
    var tr = Transcript.init(alloc);
    defer tr.deinit();
    try tr.imageBlock("/tmp/pz-paste-1.png");

    try std.testing.expectEqual(image.img_rows, tr.rowCount(40));
    tr.regular = true;
    try std.testing.expectEqual(@as(usize, 1), tr.rowCount(40));

    // One row, the placeholder text on it, and no image to overlay: the
    // regular-mode frame has no absolute addressing to place one with.
    var frm = try frame.Frame.init(alloc, 40, 4);
    defer frm.deinit(alloc);
    try tr.render(&frm, .{ .x = 0, .y = 0, .w = 40, .h = 4 });
    try std.testing.expectEqual(@as(u8, 0), tr.img_ref_n);
    var raw: [40]u8 = undefined;
    const r0 = try rowAscii(&frm, 0, raw[0..]);
    try std.testing.expect(std.mem.indexOf(u8, r0, "/tmp/pz-paste-1.png") != null);
    const r1 = try rowAscii(&frm, 1, raw[0..]);
    try std.testing.expectEqual(@as(usize, 0), std.mem.trimEnd(u8, r1, " ").len);
}

test "transcript tool call rows have dim fg" {
    var tr = Transcript.init(std.testing.allocator);
    defer tr.deinit();

    try tr.append(.{ .tool_call = .{
        .id = "x",
        .name = "ls",
        .args = "{\"path\":\".\"}",
    } });

    var frm = try frame.Frame.init(std.testing.allocator, 30, 1);
    defer frm.deinit(std.testing.allocator);
    try tr.render(&frm, .{ .x = 0, .y = 0, .w = 30, .h = 1 });

    // Tool calls now render as "$ ls ." in dim
    const c1 = try frm.cell(1, 0);
    try std.testing.expect(frame.Color.eql(c1.style.fg, theme.get().dim));
}

test "transcript text lines have no background fill" {
    var tr = Transcript.init(std.testing.allocator);
    defer tr.deinit();

    try tr.append(.{ .text = "hi" });

    var frm = try frame.Frame.init(std.testing.allocator, 10, 1);
    defer frm.deinit(std.testing.allocator);
    try tr.render(&frm, .{ .x = 0, .y = 0, .w = 10, .h = 1 });

    // Past text, bg should be default
    const c5 = try frm.cell(5, 0);
    try std.testing.expect(c5.style.bg.isDefault());
}

test "transcript sanitizes invalid utf8 and rejects an out-of-bounds render" {
    var tr = Transcript.init(std.testing.allocator);
    defer tr.deinit();

    // A stray byte from the model is replaced, not refused: it must not be
    // able to take the transcript down. The replacement character is U+FFFD.
    const bad = [_]u8{0xff};
    try tr.append(.{ .text = bad[0..] });
    try std.testing.expectEqual(@as(usize, 1), tr.blocks.items.len);
    try std.testing.expectEqualStrings("\xEF\xBF\xBD", tr.blocks.items[0].buf.items);

    var frm = try frame.Frame.init(std.testing.allocator, 2, 1);
    defer frm.deinit(std.testing.allocator);
    try std.testing.expectError(error.OutOfBounds, tr.render(&frm, .{
        .x = 1,
        .y = 0,
        .w = 2,
        .h = 1,
    }));
}

test "word wrap breaks at word boundary" {
    var it = wrapIter("hello world foo", 8);
    const got = try collectLines(std.testing.allocator, &it);
    defer std.testing.allocator.free(got);
    try expectSnapText(@src(), "hello\nworld\nfoo", got);
}

test "word wrap hard breaks long words" {
    var it = wrapIter("abcdefghij", 5);
    const got = try collectLines(std.testing.allocator, &it);
    defer std.testing.allocator.free(got);
    try expectSnapText(@src(), "abcde\nfghij", got);
}

test "word wrap wide char in narrow terminal does not hang" {
    // Wide CJK char (width=2) in width=1 terminal — must not infinite loop
    var it = wrapIter("中", 1);
    const got = try collectLines(std.testing.allocator, &it);
    defer std.testing.allocator.free(got);
    try expectSnapText(@src(), "中", got);
}

test "word wrap tabs count as width 3" {
    // A tab is a break point and three columns wide: Pi's `Text` renders it as three spaces
    // (`pi-tui/dist/components/text.js:52`: `text.replace(/\t/g, "   ")`), UX-48.
    var it = wrapIter("a\tb\tc", 3);
    const got = try collectLines(std.testing.allocator, &it);
    defer std.testing.allocator.free(got);
    try expectSnapText(@src(), "a\nb\nc", got);
}

test "markdown wrap keeps table rows intact" {
    var it = mdWrapIter(
        "| Name | Description |\n| --- | --- |\n| A | a very long description that should not wrap |",
        12,
    );
    const got = try collectLines(std.testing.allocator, &it);
    defer std.testing.allocator.free(got);
    try expectSnapText(
        @src(),
        "| Name | Description |\n| --- | --- |\n| A | a very long description that should not wrap |",
        got,
    );
}

test "markdown table keeps aligned padded columns and full enclosure" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    var tr = Transcript.init(std.testing.allocator);
    defer tr.deinit();

    try tr.append(.{ .text = "| Name | Value |\n" ++
        "| --- | --- |\n" ++
        "| a | 1 |\n" ++
        "| longer-name | 12345 |" });

    var frm = try frame.Frame.init(std.testing.allocator, 80, 10);
    defer frm.deinit(std.testing.allocator);
    try tr.render(&frm, .{ .x = 0, .y = 0, .w = 80, .h = 10 });

    const rows = try frameRowsSnap(std.testing.allocator, &frm, 0, 6);
    defer std.testing.allocator.free(rows);
    try oh.snap(@src(),
        \\[]u8
        \\  "0: ???????????????????????
        \\1: ? Name        ? Value ?
        \\2: ???????????????????????
        \\3: ? a           ? 1     ?
        \\4: ???????????????????????
        \\5: ? longer-name ? 12345 ?
        \\6: ???????????????????????"
    ).expectEqual(rows);
}

test "markdown wrap still wraps non-table lines" {
    var it = mdWrapIter("alpha beta gamma", 8);
    const got = try collectLines(std.testing.allocator, &it);
    defer std.testing.allocator.free(got);
    try expectSnapText(@src(), "alpha\nbeta\ngamma", got);
}

test "transcript keeps markdown table state when top rows are skipped" {
    var tr = Transcript.init(std.testing.allocator);
    defer tr.deinit();

    try tr.append(.{ .text = "| H1 | H2 |\n" ++
        "| --- | --- |\n" ++
        "| a1 | b1 |\n" ++
        "| a2 | b2 |" });

    var frm = try frame.Frame.init(std.testing.allocator, 30, 2);
    defer frm.deinit(std.testing.allocator);
    try tr.render(&frm, .{ .x = 0, .y = 0, .w = 30, .h = 2 });

    var a2_col: ?usize = null;
    var x: usize = 0;
    while (x < frm.w) : (x += 1) {
        const c = try frm.cell(x, 0);
        if (c.cp == 'a') {
            const n = if (x + 1 < frm.w) try frm.cell(x + 1, 0) else continue;
            if (n.cp == '2') {
                a2_col = x;
                break;
            }
        }
    }
    try std.testing.expect(a2_col != null);
    const c = try frm.cell(a2_col.?, 0);
    try std.testing.expect(!c.style.bold);
}

test "transcript clamps viewport within rendered table rows" {
    var tr = Transcript.init(std.testing.allocator);
    defer tr.deinit();

    const table = try allocBigMdTable(std.testing.allocator, 70);
    defer std.testing.allocator.free(table);
    try tr.append(.{ .text = table[0 .. table.len / 2] });
    try tr.append(.{ .text = table[table.len / 2 ..] });

    var frm = try frame.Frame.init(std.testing.allocator, 30, 3);
    defer frm.deinit(std.testing.allocator);
    try tr.render(&frm, .{ .x = 0, .y = 0, .w = 30, .h = 3 });

    var raw: [30]u8 = undefined;
    const r0 = try rowAscii(&frm, 0, raw[0..]);
    try std.testing.expect(std.mem.trim(u8, r0, " ").len != 0);
    const r1 = try rowAscii(&frm, 1, raw[0..]);
    try std.testing.expect(std.mem.indexOf(u8, r1, "r62") != null);
    const r2 = try rowAscii(&frm, 2, raw[0..]);
    try std.testing.expect(std.mem.trim(u8, r2, " ").len != 0);
}

test "transcript ignores empty blocks when auto-scrolling" {
    var tr = Transcript.init(std.testing.allocator);
    defer tr.deinit();

    try tr.append(.{ .text = "" });
    try tr.append(.{ .tool_call = .{ .id = "empty", .name = "bash", .args = "{\"cmd\":\"printf ok\"}" } });
    try tr.append(.{ .tool_result = .{ .id = "empty", .output = "", .is_err = false } });
    try tr.append(.{ .text = "tail line" });

    var frm = try frame.Frame.init(std.testing.allocator, 24, 1);
    defer frm.deinit(std.testing.allocator);
    try tr.render(&frm, .{ .x = 0, .y = 0, .w = 24, .h = 1 });

    var raw: [24]u8 = undefined;
    const r0 = try rowAscii(&frm, 0, raw[0..]);
    try std.testing.expect(std.mem.indexOf(u8, r0, "tail line") != null);
}

test "text coalescing merges consecutive text events" {
    var tr = Transcript.init(std.testing.allocator);
    defer tr.deinit();

    try tr.append(.{ .text = "a" });
    try tr.append(.{ .text = "b" });
    try std.testing.expectEqual(@as(usize, 1), tr.count());
    try expectSnapText(@src(), "ab", tr.blocks.items[0].text());
}

test "userText prevents coalescing" {
    var tr = Transcript.init(std.testing.allocator);
    defer tr.deinit();

    try tr.append(.{ .text = "a" });
    try tr.userText("b");
    try std.testing.expectEqual(@as(usize, 2), tr.count());
}

test "stripAnsi removes CSI sequences" {
    const input = "\x1b[31mhello\x1b[0m";
    const result = try stripAnsi(std.testing.allocator, input);
    defer std.testing.allocator.free(result);
    try expectSnapText(@src(), "hello", result);
}

test "UXR2-48 plain tool and !command output are copies, never the caller's buffer" {
    // `stripAnsi` returns its input itself when there is no escape to remove; the Pi-profile
    // output paths (`toolOutputText`, `bashDisplayText`) must not free that input as their own.
    // A double free is not always caught by the test allocator, so the transcript allocates from
    // a counting allocator over an arena (whose `free` ignores memory it does not own) and the
    // input lives on the stack: a stray free is one deallocation more than the allocations.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var counting = std.testing.FailingAllocator.init(arena.allocator(), .{});
    const a = counting.allocator();
    var tr = Transcript.init(a);
    defer tr.deinit();
    tr.pi = true;
    var raw_buf = "plain output\n".*;
    const raw: []const u8 = &raw_buf;
    const live = counting.allocations - counting.deallocations;

    const shown = try tr.toolOutputText(raw);
    try std.testing.expect(std.mem.indexOf(u8, shown, "plain output") != null);
    a.free(shown);
    try std.testing.expectEqual(live, counting.allocations - counting.deallocations);

    const bash_shown = try tr.bashDisplayText(raw);
    try std.testing.expect(std.mem.indexOf(u8, bash_shown, "plain output") != null);
    a.free(bash_shown);
    try std.testing.expectEqual(live, counting.allocations - counting.deallocations);
}

test "scroll indicator appears when content overflows" {
    var tr = Transcript.init(std.testing.allocator);
    defer tr.deinit();

    try tr.append(.{ .text = "line1" });
    try tr.userText("line2");
    try tr.userText("line3");
    try tr.userText("line4");

    // 4 blocks, 2-row viewport → overflow → scrollbar at col 19
    var frm = try frame.Frame.init(std.testing.allocator, 20, 2);
    defer frm.deinit(std.testing.allocator);
    try tr.render(&frm, .{ .x = 0, .y = 0, .w = 20, .h = 2 });

    // Last column should have scroll indicator chars (non-space, non-default fg)
    const c0 = try frm.cell(19, 0);
    const c1 = try frm.cell(19, 1);
    try std.testing.expect(c0.cp == 0x2588 or c0.cp == 0x2591);
    try std.testing.expect(c1.cp == 0x2588 or c1.cp == 0x2591);

    // Text should not bleed into scrollbar column
    const c_text = try frm.cell(18, 1);
    try std.testing.expect(c_text.cp <= 0x7f); // ASCII text region
}

test "no scroll indicator when content fits" {
    var tr = Transcript.init(std.testing.allocator);
    defer tr.deinit();

    try tr.append(.{ .text = "hi" });

    var frm = try frame.Frame.init(std.testing.allocator, 20, 2);
    defer frm.deinit(std.testing.allocator);
    try tr.render(&frm, .{ .x = 0, .y = 0, .w = 20, .h = 2 });

    // Last column should be space (no scrollbar)
    const c = try frm.cell(19, 0);
    try std.testing.expectEqual(@as(u21, ' '), c.cp);
}

test "parseAnsi red foreground" {
    const base: frame.Style = .{ .fg = .{ .rgb = 0xaabbcc } };
    var res = try parseAnsi(std.testing.allocator, "\x1b[31mhello\x1b[0m world", base);
    defer {
        res.buf.deinit(std.testing.allocator);
        res.spans.deinit(std.testing.allocator);
    }
    const got = try styledTextSnap(std.testing.allocator, res.buf.items, res.spans.items);
    defer std.testing.allocator.free(got);
    try expectSnapText(@src(), "buf=hello world\nspan 0..5 fg=idx:1 bg=default bold=0 dim=0 italic=0 underline=0 inverse=0", got);
}

test "parseAnsi bold" {
    const base: frame.Style = .{};
    var res = try parseAnsi(std.testing.allocator, "\x1b[1mbold\x1b[22mnot", base);
    defer {
        res.buf.deinit(std.testing.allocator);
        res.spans.deinit(std.testing.allocator);
    }
    const got = try styledTextSnap(std.testing.allocator, res.buf.items, res.spans.items);
    defer std.testing.allocator.free(got);
    try expectSnapText(@src(), "buf=boldnot\nspan 0..4 fg=default bg=default bold=1 dim=0 italic=0 underline=0 inverse=0", got);
}

test "parseAnsi 256-color" {
    const base: frame.Style = .{};
    var res = try parseAnsi(std.testing.allocator, "\x1b[38;5;196mred\x1b[0m", base);
    defer {
        res.buf.deinit(std.testing.allocator);
        res.spans.deinit(std.testing.allocator);
    }
    const got = try styledTextSnap(std.testing.allocator, res.buf.items, res.spans.items);
    defer std.testing.allocator.free(got);
    try expectSnapText(@src(), "buf=red\nspan 0..3 fg=idx:196 bg=default bold=0 dim=0 italic=0 underline=0 inverse=0", got);
}

test "parseAnsi truecolor" {
    const base: frame.Style = .{};
    var res = try parseAnsi(std.testing.allocator, "\x1b[38;2;255;128;0mtext\x1b[0m", base);
    defer {
        res.buf.deinit(std.testing.allocator);
        res.spans.deinit(std.testing.allocator);
    }
    const got = try styledTextSnap(std.testing.allocator, res.buf.items, res.spans.items);
    defer std.testing.allocator.free(got);
    try expectSnapText(@src(), "buf=text\nspan 0..4 fg=rgb:ff8000 bg=default bold=0 dim=0 italic=0 underline=0 inverse=0", got);
}

test "parseAnsi reset mid-stream" {
    const base: frame.Style = .{ .fg = .{ .rgb = 0x808080 } };
    var res = try parseAnsi(std.testing.allocator, "\x1b[31mA\x1b[0mB\x1b[32mC\x1b[0m", base);
    defer {
        res.buf.deinit(std.testing.allocator);
        res.spans.deinit(std.testing.allocator);
    }
    const got = try styledTextSnap(std.testing.allocator, res.buf.items, res.spans.items);
    defer std.testing.allocator.free(got);
    try expectSnapText(
        @src(),
        "buf=ABC\nspan 0..1 fg=idx:1 bg=default bold=0 dim=0 italic=0 underline=0 inverse=0\nspan 2..3 fg=idx:2 bg=default bold=0 dim=0 italic=0 underline=0 inverse=0",
        got,
    );
}

test "parseAnsi no escapes returns original text" {
    const base: frame.Style = .{};
    var res = try parseAnsi(std.testing.allocator, "plain text", base);
    defer {
        res.buf.deinit(std.testing.allocator);
        res.spans.deinit(std.testing.allocator);
    }
    const got = try styledTextSnap(std.testing.allocator, res.buf.items, res.spans.items);
    defer std.testing.allocator.free(got);
    try expectSnapText(@src(), "buf=plain text\nspans=0", got);
}

test "parseAnsi nested attributes" {
    const base: frame.Style = .{};
    var res = try parseAnsi(std.testing.allocator, "\x1b[1;31mboldred\x1b[0m", base);
    defer {
        res.buf.deinit(std.testing.allocator);
        res.spans.deinit(std.testing.allocator);
    }
    const got = try styledTextSnap(std.testing.allocator, res.buf.items, res.spans.items);
    defer std.testing.allocator.free(got);
    try expectSnapText(@src(), "buf=boldred\nspan 0..7 fg=idx:1 bg=default bold=1 dim=0 italic=0 underline=0 inverse=0", got);
}

test "tool result preserves ANSI colors" {
    var tr = Transcript.init(std.testing.allocator);
    defer tr.deinit();

    try tr.append(.{ .tool_result = .{
        .id = "t1",
        .output = "\x1b[31mfail\x1b[0m ok",
        .is_err = false,
    } });

    const blk = &tr.blocks.items[0];
    // Text should have ANSI stripped from buf but spans preserved
    try std.testing.expect(std.mem.indexOf(u8, blk.text(), "fail ok") != null);
    try std.testing.expect(blk.hasSpans());
    // The span should cover "fail" within the output portion
    try std.testing.expect(blk.spans.items.len >= 1);
}

test "tool result renders colored text to frame" {
    var tr = Transcript.init(std.testing.allocator);
    defer tr.deinit();

    try tr.append(.{ .tool_result = .{
        .id = "t1",
        .output = "\x1b[31mERR\x1b[0m",
        .is_err = false,
    } });

    const blk = &tr.blocks.items[0];
    const txt = blk.text();

    // Find where "ERR" starts in the buf
    const err_pos = std.mem.indexOf(u8, txt, "ERR").?;

    var frm = try frame.Frame.init(std.testing.allocator, 80, 1);
    defer frm.deinit(std.testing.allocator);
    try tr.render(&frm, .{ .x = 0, .y = 0, .w = 80, .h = 1 });

    // +1 for left padding
    const c = try frm.cell(err_pos + 1, 0);
    try std.testing.expectEqual(@as(u21, 'E'), c.cp);
    try std.testing.expect(frame.Color.eql(c.style.fg, .{ .idx = 1 }));
}

test "SgrIter parses semicolon-separated params" {
    var it = SgrIter{ .data = "1;31" };
    try std.testing.expectEqual(@as(u16, 1), it.next().?);
    try std.testing.expectEqual(@as(u16, 31), it.next().?);
    try std.testing.expect(it.next() == null);
}

test "SgrIter empty params yields zero" {
    var it = SgrIter{ .data = "" };
    try std.testing.expectEqual(@as(u16, 0), it.next().?);
    try std.testing.expect(it.next() == null);
}

test "parseAnsi bright colors" {
    const base: frame.Style = .{};
    var res = try parseAnsi(std.testing.allocator, "\x1b[91mhi\x1b[0m", base);
    defer {
        res.buf.deinit(std.testing.allocator);
        res.spans.deinit(std.testing.allocator);
    }
    const got = try styledTextSnap(std.testing.allocator, res.buf.items, res.spans.items);
    defer std.testing.allocator.free(got);
    try expectSnapText(@src(), "buf=hi\nspan 0..2 fg=idx:9 bg=default bold=0 dim=0 italic=0 underline=0 inverse=0", got);
}

test "parseAnsi bg color" {
    const base: frame.Style = .{};
    var res = try parseAnsi(std.testing.allocator, "\x1b[42mgreen\x1b[0m", base);
    defer {
        res.buf.deinit(std.testing.allocator);
        res.spans.deinit(std.testing.allocator);
    }
    const got = try styledTextSnap(std.testing.allocator, res.buf.items, res.spans.items);
    defer std.testing.allocator.free(got);
    try expectSnapText(@src(), "buf=green\nspan 0..5 fg=default bg=idx:2 bold=0 dim=0 italic=0 underline=0 inverse=0", got);
}

test "parseAnsi strips OSC terminated by BEL" {
    const base: frame.Style = .{};
    var res = try parseAnsi(std.testing.allocator, "\x1b]0;my title\x07hello", base);
    defer {
        res.buf.deinit(std.testing.allocator);
        res.spans.deinit(std.testing.allocator);
    }
    const got = try styledTextSnap(std.testing.allocator, res.buf.items, res.spans.items);
    defer std.testing.allocator.free(got);
    try expectSnapText(@src(), "buf=hello\nspans=0", got);
}

test "parseAnsi strips OSC terminated by ST" {
    const base: frame.Style = .{};
    var res = try parseAnsi(std.testing.allocator, "\x1b]0;my title\x1b\\world", base);
    defer {
        res.buf.deinit(std.testing.allocator);
        res.spans.deinit(std.testing.allocator);
    }
    const got = try styledTextSnap(std.testing.allocator, res.buf.items, res.spans.items);
    defer std.testing.allocator.free(got);
    try expectSnapText(@src(), "buf=world\nspans=0", got);
}

test "parseAnsi multi-sgr: bold red then reset then green" {
    const base: frame.Style = .{};
    // "\x1b[1;31mhello\x1b[0m \x1b[32mworld\x1b[0m"
    const input = "\x1b[1;31mhello\x1b[0m \x1b[32mworld\x1b[0m";
    var res = try parseAnsi(std.testing.allocator, input, base);
    defer {
        res.buf.deinit(std.testing.allocator);
        res.spans.deinit(std.testing.allocator);
    }
    const got = try styledTextSnap(std.testing.allocator, res.buf.items, res.spans.items);
    defer std.testing.allocator.free(got);
    try expectSnapText(
        @src(),
        "buf=hello world\nspan 0..5 fg=idx:1 bg=default bold=1 dim=0 italic=0 underline=0 inverse=0\nspan 6..11 fg=idx:2 bg=default bold=0 dim=0 italic=0 underline=0 inverse=0",
        got,
    );
}

test "parseAnsi trailing ESC at end of input" {
    const base: frame.Style = .{};
    // Text ending with a lone ESC byte — should not crash
    var res = try parseAnsi(std.testing.allocator, "abc\x1b", base);
    defer {
        res.buf.deinit(std.testing.allocator);
        res.spans.deinit(std.testing.allocator);
    }
    const got = try styledTextSnap(std.testing.allocator, res.buf.items, res.spans.items);
    defer std.testing.allocator.free(got);
    try expectSnapText(@src(), "buf=abc\nspans=0", got);
}

test "parseAnsi CSI non-SGR sequence stripped" {
    const base: frame.Style = .{};
    // CSI cursor movement (ESC[2J = clear screen) should be stripped, not crash
    var res = try parseAnsi(std.testing.allocator, "before\x1b[2Jafter", base);
    defer {
        res.buf.deinit(std.testing.allocator);
        res.spans.deinit(std.testing.allocator);
    }
    const got = try styledTextSnap(std.testing.allocator, res.buf.items, res.spans.items);
    defer std.testing.allocator.free(got);
    try expectSnapText(@src(), "buf=beforeafter\nspans=0", got);
}

test "scrollUp and scrollDown adjust offset" {
    var tr = Transcript.init(std.testing.allocator);
    defer tr.deinit();

    try std.testing.expectEqual(@as(usize, 0), tr.scroll_off);
    tr.scrollUp(5);
    try std.testing.expectEqual(@as(usize, 5), tr.scroll_off);
    tr.scrollDown(3);
    try std.testing.expectEqual(@as(usize, 2), tr.scroll_off);
    tr.scrollDown(10);
    try std.testing.expectEqual(@as(usize, 0), tr.scroll_off);
}

test "scrollUp saturates" {
    var tr = Transcript.init(std.testing.allocator);
    defer tr.deinit();

    tr.scroll_off = std.math.maxInt(usize) - 1;
    tr.scrollUp(5);
    try std.testing.expectEqual(std.math.maxInt(usize), tr.scroll_off);
}

test "scrollToBottom resets offset" {
    var tr = Transcript.init(std.testing.allocator);
    defer tr.deinit();

    tr.scrollUp(100);
    tr.scrollToBottom();
    try std.testing.expectEqual(@as(usize, 0), tr.scroll_off);
}

test "scrollToUserMessage jumps to the previous and the next user message" {
    var tr = Transcript.init(std.testing.allocator);
    defer tr.deinit();

    try tr.userText("first prompt");
    try tr.append(.{ .text = "first answer" });
    try tr.userText("second prompt");
    try tr.append(.{ .text = "second answer" });

    const w: usize = 40;
    const h: usize = 4;
    // The view sits at the bottom, so the first prompt is above it.
    try std.testing.expect(tr.scrollToPrompt(.previous, w, h));
    try std.testing.expect(tr.scroll_off > 0);
    // From there the next prompt is below the top of the view.
    try std.testing.expect(tr.scrollToPrompt(.next, w, h));
    try std.testing.expectEqual(@as(usize, 0), tr.scroll_off);
}

test "scrollToUserMessage reports when there is no user message to go to" {
    var tr = Transcript.init(std.testing.allocator);
    defer tr.deinit();

    try std.testing.expect(!tr.scrollToPrompt(.previous, 40, 4));
    try std.testing.expect(!tr.scrollToPrompt(.next, 40, 4));
}

test "scrollToMatch finds the next block that holds the needle" {
    var tr = Transcript.init(std.testing.allocator);
    defer tr.deinit();

    try tr.userText("alpha");
    try tr.append(.{ .text = "beta" });
    try tr.userText("gamma");

    try std.testing.expect(tr.scrollToMatch("beta", 40, 4));
    // A needle that is nowhere in the transcript matches nothing.
    try std.testing.expect(!tr.scrollToMatch("delta", 40, 4));
    // An empty needle matches nothing either.
    try std.testing.expect(!tr.scrollToMatch("", 40, 4));
}

test "render with scroll offset shows earlier content" {
    var tr = Transcript.init(std.testing.allocator);
    defer tr.deinit();

    // 4 single-line blocks + 3 gaps = 7 lines total
    try tr.append(.{ .text = "AAA" });
    try tr.userText("BBB");
    try tr.userText("CCC");
    try tr.userText("DDD");

    // At bottom (scroll_off=0) with 3-row viewport: gap, DDD (last 2 of 7)
    // Use 3 rows to see: CCC, gap, DDD
    var frm = try frame.Frame.init(std.testing.allocator, 20, 3);
    defer frm.deinit(std.testing.allocator);
    try tr.render(&frm, .{ .x = 0, .y = 0, .w = 20, .h = 3 });

    var raw: [20]u8 = undefined;
    {
        const r0 = try rowAscii(&frm, 0, raw[0..]);
        try std.testing.expect(std.mem.indexOf(u8, r0, "CCC") != null);
    }
    {
        const r2 = try rowAscii(&frm, 2, raw[0..]);
        try std.testing.expect(std.mem.indexOf(u8, r2, "DDD") != null);
    }

    // Scroll up 4 lines: show AAA, gap, BBB from top
    tr.scrollUp(4);
    try tr.render(&frm, .{ .x = 0, .y = 0, .w = 20, .h = 3 });

    {
        const r0 = try rowAscii(&frm, 0, raw[0..]);
        try std.testing.expect(std.mem.indexOf(u8, r0, "AAA") != null);
    }
    {
        const r2 = try rowAscii(&frm, 2, raw[0..]);
        try std.testing.expect(std.mem.indexOf(u8, r2, "BBB") != null);
    }
}

test "show_tools hides tool blocks" {
    var tr = Transcript.init(std.testing.allocator);
    defer tr.deinit();

    try tr.append(.{ .text = "hello" });
    try tr.append(.{ .tool_call = .{ .id = "c1", .name = "read", .args = "{}" } });
    try tr.append(.{ .tool_result = .{ .id = "c1", .output = "ok", .is_err = false } });
    try tr.append(.{ .text = "bye" });

    // 4 blocks + 3 gaps = 7 lines visible by default
    var frm = try frame.Frame.init(std.testing.allocator, 30, 7);
    defer frm.deinit(std.testing.allocator);
    try tr.render(&frm, .{ .x = 0, .y = 0, .w = 30, .h = 7 });
    var raw: [30]u8 = undefined;
    // hello, gap, $ read, gap, ok, gap, bye
    const r2 = try rowAscii(&frm, 2, raw[0..]);
    try std.testing.expect(std.mem.indexOf(u8, r2, "$ read") != null);

    // Hide tools: 2 blocks (hello, bye) + 1 gap = 3 lines
    tr.show_tools = false;
    try tr.render(&frm, .{ .x = 0, .y = 0, .w = 30, .h = 7 });
    const r0h = try rowAscii(&frm, 0, raw[0..]);
    try std.testing.expect(std.mem.indexOf(u8, r0h, "hello") != null);
    const r2h = try rowAscii(&frm, 2, raw[0..]);
    try std.testing.expect(std.mem.indexOf(u8, r2h, "bye") != null);
}

test "ux01 canceled stop shows Operation aborted" {
    var tr = Transcript.init(std.testing.allocator);
    defer tr.deinit();
    try tr.append(.{ .stop = .{ .reason = .canceled } });
    try std.testing.expectEqual(@as(usize, 1), tr.blocks.items.len);
    try std.testing.expectEqualStrings("Operation aborted", tr.blocks.items[0].text());
}

test "transcript appendSeq keeps deny blocks in causal order" {
    var tr = Transcript.init(std.testing.allocator);
    defer tr.deinit();

    try tr.appendSeq(1, .{ .tool_call = .{ .id = "deny-1", .name = "bash", .args = "{\"cmd\":\"cat ~/.ssh/id_rsa\"}" } });
    try tr.appendSeq(3, .{ .text = "later provider text" });
    try tr.appendSeq(2, .{ .tool_result = .{ .id = "deny-1", .output = "permission denied", .is_err = true } });

    var frm = try frame.Frame.init(std.testing.allocator, 48, 10);
    defer frm.deinit(std.testing.allocator);
    try tr.render(&frm, .{ .x = 0, .y = 0, .w = 48, .h = 10 });

    var raw: [48]u8 = undefined;
    var call_y: ?usize = null;
    var deny_y: ?usize = null;
    var later_y: ?usize = null;
    var y: usize = 0;
    while (y < frm.h) : (y += 1) {
        const row = try rowAscii(&frm, y, raw[0..]);
        if (call_y == null and std.mem.indexOf(u8, row, "$ cat ") != null) call_y = y;
        if (deny_y == null and std.mem.indexOf(u8, row, "permission denied") != null) deny_y = y;
        if (later_y == null and std.mem.indexOf(u8, row, "later provider text") != null) later_y = y;
    }
    try std.testing.expect(call_y != null);
    try std.testing.expect(deny_y != null);
    try std.testing.expect(later_y != null);
    try std.testing.expect(call_y.? < deny_y.?);
    try std.testing.expect(deny_y.? < later_y.?);
}

test "thinking visible by default, hidden when toggled" {
    var tr = Transcript.init(std.testing.allocator);
    defer tr.deinit();

    try tr.append(.{ .text = "before" });
    try tr.append(.{ .thinking = "deep reasoning here" });
    try tr.append(.{ .text = "after" });

    // Default: show_thinking=true → 3 blocks + 2 gaps = 5 lines
    // h=5 shows all: before, gap, the folded thinking row, gap, after
    var frm = try frame.Frame.init(std.testing.allocator, 40, 5);
    defer frm.deinit(std.testing.allocator);
    try tr.render(&frm, .{ .x = 0, .y = 0, .w = 40, .h = 5 });
    var raw: [40]u8 = undefined;
    const r2v = try rowAscii(&frm, 2, raw[0..]);
    try std.testing.expect(std.mem.indexOf(u8, r2v, "deep reasoning") != null);
    const t = theme.get();
    const c_exp = try frm.cell(1, 2);
    // UXJ-18: a finished thinking block is its folded header row, which is dim
    // and not the italic thinking text; the block beneath it is gone.
    try std.testing.expect(!c_exp.style.italic);
    try std.testing.expect(frame.Color.eql(c_exp.style.fg, t.color(.dim)));

    // Toggle off → 2 blocks + 1 gap = 3 lines: before, gap, after
    tr.show_thinking = false;
    var frm2 = try frame.Frame.init(std.testing.allocator, 20, 3);
    defer frm2.deinit(std.testing.allocator);
    try tr.render(&frm2, .{ .x = 0, .y = 0, .w = 20, .h = 3 });
    var raw2: [20]u8 = undefined;
    const r0 = try rowAscii(&frm2, 0, raw2[0..]);
    try std.testing.expect(std.mem.indexOf(u8, r0, "before") != null);
    const r2 = try rowAscii(&frm2, 2, raw2[0..]);
    try std.testing.expect(std.mem.indexOf(u8, r2, "after") != null);
}

test "error block renders with err fg, bold, and error bg" {
    var tr = Transcript.init(std.testing.allocator);
    defer tr.deinit();

    try tr.append(.{ .err = "rate limit exceeded" });

    var frm = try frame.Frame.init(std.testing.allocator, 40, 1);
    defer frm.deinit(std.testing.allocator);
    try tr.render(&frm, .{ .x = 0, .y = 0, .w = 40, .h = 1 });

    const t = theme.get();
    // Col 0 = padding with bg fill
    const c0 = try frm.cell(0, 0);
    try std.testing.expect(frame.Color.eql(c0.style.bg, t.tool_error_bg));
    // Col 1 = first text char with err fg + bold + error bg
    const c1 = try frm.cell(1, 0);
    try std.testing.expect(frame.Color.eql(c1.style.fg, t.err));
    try std.testing.expect(c1.style.bold);
    try std.testing.expect(frame.Color.eql(c1.style.bg, t.tool_error_bg));
    // Trailing cols also have error bg
    const c_last = try frm.cell(39, 0);
    try std.testing.expect(frame.Color.eql(c_last.style.bg, t.tool_error_bg));
}

test "user message has user_msg_bg" {
    var tr = Transcript.init(std.testing.allocator);
    defer tr.deinit();

    try tr.userText("hello from user");

    var frm = try frame.Frame.init(std.testing.allocator, 30, 1);
    defer frm.deinit(std.testing.allocator);
    try tr.render(&frm, .{ .x = 0, .y = 0, .w = 30, .h = 1 });

    const t = theme.get();
    // Padding col and text col both have user_msg_bg
    const c0 = try frm.cell(0, 0);
    try std.testing.expect(frame.Color.eql(c0.style.bg, t.user_msg_bg));
    const c1 = try frm.cell(1, 0);
    try std.testing.expect(frame.Color.eql(c1.style.bg, t.user_msg_bg));
    // Trailing fill
    const c_last = try frm.cell(29, 0);
    try std.testing.expect(frame.Color.eql(c_last.style.bg, t.user_msg_bg));
}

test "info text has dim fg and no bg" {
    var tr = Transcript.init(std.testing.allocator);
    defer tr.deinit();

    try tr.infoText("loaded CLAUDE.md");

    var frm = try frame.Frame.init(std.testing.allocator, 30, 1);
    defer frm.deinit(std.testing.allocator);
    try tr.render(&frm, .{ .x = 0, .y = 0, .w = 30, .h = 1 });

    const t = theme.get();
    const c1 = try frm.cell(1, 0);
    try std.testing.expect(frame.Color.eql(c1.style.fg, t.dim));
    // No bg fill for info text (default bg)
    try std.testing.expect(c1.style.bg.isDefault());
}

test "tool result success uses tool output fg" {
    var tr = Transcript.init(std.testing.allocator);
    defer tr.deinit();

    try tr.append(.{ .tool_result = .{
        .id = "r1",
        .output = "all good",
        .is_err = false,
    } });

    var frm = try frame.Frame.init(std.testing.allocator, 50, 1);
    defer frm.deinit(std.testing.allocator);
    try tr.render(&frm, .{ .x = 0, .y = 0, .w = 50, .h = 1 });

    const t = theme.get();
    const c1 = try frm.cell(1, 0);
    try std.testing.expect(frame.Color.eql(c1.style.fg, t.tool_output));
    try std.testing.expect(frame.Color.eql(c1.style.bg, t.tool_success_bg));
}

test "tool result ask payload renders as readable lines" {
    var tr = Transcript.init(std.testing.allocator);
    defer tr.deinit();

    try tr.append(.{ .tool_result = .{
        .id = "ask-1",
        .output = "{\"cancelled\":false,\"answers\":[{\"id\":\"scope\",\"answer\":\"Ship it\",\"index\":0},{\"id\":\"risk\",\"answer\":\"Low\",\"index\":1}]}",
        .is_err = false,
    } });

    try std.testing.expectEqual(@as(usize, 1), tr.count());
    const txt = tr.blocks.items[0].text();
    try std.testing.expect(std.mem.indexOf(u8, txt, "ask: 2 answers") != null);
    try std.testing.expect(std.mem.indexOf(u8, txt, "scope: Ship it") != null);
    try std.testing.expect(std.mem.indexOf(u8, txt, "risk: Low") != null);
    try std.testing.expect(std.mem.indexOfScalar(u8, txt, '{') == null);
}

test "tool result error has err fg and error bg" {
    var tr = Transcript.init(std.testing.allocator);
    defer tr.deinit();

    try tr.append(.{ .tool_result = .{
        .id = "r2",
        .output = "not found",
        .is_err = true,
    } });

    var frm = try frame.Frame.init(std.testing.allocator, 50, 1);
    defer frm.deinit(std.testing.allocator);
    try tr.render(&frm, .{ .x = 0, .y = 0, .w = 50, .h = 1 });

    const t = theme.get();
    const c1 = try frm.cell(1, 0);
    try std.testing.expect(frame.Color.eql(c1.style.fg, t.err));
    try std.testing.expect(frame.Color.eql(c1.style.bg, t.tool_error_bg));
}

test "tool call pending recolors to success and joins result block" {
    var tr = Transcript.init(std.testing.allocator);
    defer tr.deinit();

    try tr.append(.{ .tool_call = .{ .id = "c9", .name = "read", .args = "{\"path\":\"a\"}" } });

    var frm = try frame.Frame.init(std.testing.allocator, 30, 2);
    defer frm.deinit(std.testing.allocator);
    try tr.render(&frm, .{ .x = 0, .y = 0, .w = 30, .h = 2 });

    const t = theme.get();
    const call_pending = try frm.cell(1, 0);
    try std.testing.expect(frame.Color.eql(call_pending.style.bg, t.tool_pending_bg));

    try tr.append(.{ .tool_result = .{ .id = "c9", .output = "ok", .is_err = false } });
    try tr.render(&frm, .{ .x = 0, .y = 0, .w = 30, .h = 2 });

    const call_done = try frm.cell(1, 0);
    try std.testing.expect(frame.Color.eql(call_done.style.bg, t.tool_success_bg));
    const result_row = try frm.cell(1, 1);
    try std.testing.expect(frame.Color.eql(result_row.style.bg, t.tool_success_bg));
}

test "bash tool call row truncates with ellipsis and stays single-line" {
    var tr = Transcript.init(std.testing.allocator);
    defer tr.deinit();

    try tr.append(.{ .tool_call = .{
        .id = "bash-1",
        .name = "bash",
        .args = "{\"cmd\":\"echo abcdefghijklmnopqrstuvwxyz\"}",
    } });

    var frm = try frame.Frame.init(std.testing.allocator, 18, 2);
    defer frm.deinit(std.testing.allocator);
    try tr.render(&frm, .{ .x = 0, .y = 0, .w = 18, .h = 2 });

    var raw: [18]u8 = undefined;
    const r0 = try rowAscii(&frm, 0, raw[0..]);
    try std.testing.expect(std.mem.indexOf(u8, r0, "$ echo") != null);
    try std.testing.expect(std.mem.indexOf(u8, r0, "...") != null);
    try std.testing.expect(std.mem.indexOf(u8, r0, "$ bash") == null);

    const r1 = try rowAscii(&frm, 1, raw[0..]);
    try std.testing.expect(std.mem.trim(u8, r1, " ").len == 0);
}

/// Replace 16-char hex redaction hashes with "HEX" for stable snapshots.
fn scrubHex(alloc: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < text.len) {
        if (i + 16 <= text.len and isHex16(text[i .. i + 16])) {
            // Check context: preceded by ':' (part of [tag:hex])
            if (i > 0 and text[i - 1] == ':') {
                try out.appendSlice(alloc, "HEX");
                i += 16;
                continue;
            }
        }
        try out.append(alloc, text[i]);
        i += 1;
    }
    return try out.toOwnedSlice(alloc);
}

fn isHex16(s: []const u8) bool {
    if (s.len != 16) return false;
    for (s) |c| {
        if (!std.ascii.isHex(c)) return false;
    }
    return true;
}

test "bash tool call row redacts sensitive command fragments" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    var tr = Transcript.init(std.testing.allocator);
    defer tr.deinit();

    try tr.append(.{ .tool_call = .{
        .id = "bash-redact",
        .name = "bash",
        .args = "{\"cmd\":\"curl 'https://svc.local/x?token=secret' /Users/anna/.ssh/id_rsa\"}",
    } });

    var frm = try frame.Frame.init(std.testing.allocator, 64, 2);
    defer frm.deinit(std.testing.allocator);
    try tr.render(&frm, .{ .x = 0, .y = 0, .w = 64, .h = 2 });

    var raw: [64]u8 = undefined;
    const r0 = try rowAscii(&frm, 0, raw[0..]);
    const scrubbed = try scrubHex(std.testing.allocator, r0);
    defer std.testing.allocator.free(scrubbed);
    try oh.snap(@src(),
        \\[]u8
        \\  "  $ curl '[secret:HEX]' [path:HEX]    "
    ).expectEqual(scrubbed);
}

test "tool call recolors to error with failed result" {
    var tr = Transcript.init(std.testing.allocator);
    defer tr.deinit();

    try tr.append(.{ .tool_call = .{ .id = "ce", .name = "bash", .args = "{\"cmd\":\"false\"}" } });
    try tr.append(.{ .tool_result = .{ .id = "ce", .output = "failed", .is_err = true } });

    var frm = try frame.Frame.init(std.testing.allocator, 30, 2);
    defer frm.deinit(std.testing.allocator);
    try tr.render(&frm, .{ .x = 0, .y = 0, .w = 30, .h = 2 });

    const t = theme.get();
    const call_row = try frm.cell(1, 0);
    const result_row = try frm.cell(1, 1);
    var raw: [30]u8 = undefined;
    const row = try rowAscii(&frm, 0, raw[0..]);
    try std.testing.expect(frame.Color.eql(call_row.style.bg, t.tool_error_bg));
    try std.testing.expect(frame.Color.eql(result_row.style.bg, t.tool_error_bg));
    try std.testing.expect(frame.Color.eql(result_row.style.fg, t.err));
    try std.testing.expect(std.mem.indexOf(u8, row, "$ false") != null);
}

test "usage and stop produce no transcript blocks" {
    var tr = Transcript.init(std.testing.allocator);
    defer tr.deinit();

    try tr.append(.{ .usage = .{ .in_tok = 10, .out_tok = 20, .tot_tok = 30 } });
    try tr.append(.{ .stop = .{ .reason = .done } });

    // No blocks should be added for usage/stop events
    try std.testing.expectEqual(@as(usize, 0), tr.count());
}

test "scroll offset clamped to max" {
    var tr = Transcript.init(std.testing.allocator);
    defer tr.deinit();

    try tr.append(.{ .text = "A" });
    try tr.userText("B");
    try tr.userText("C");

    // 3 blocks + 2 gaps = 5 lines, viewport 3 => max_skip=2
    // Scrolling up 999 clamps to max, showing first 3: A, gap, B
    tr.scrollUp(999);

    var frm = try frame.Frame.init(std.testing.allocator, 10, 3);
    defer frm.deinit(std.testing.allocator);
    try tr.render(&frm, .{ .x = 0, .y = 0, .w = 10, .h = 3 });

    var raw: [10]u8 = undefined;
    const r0 = try rowAscii(&frm, 0, raw[0..]);
    try std.testing.expect(std.mem.indexOf(u8, r0, "A") != null);
    const r2 = try rowAscii(&frm, 2, raw[0..]);
    try std.testing.expect(std.mem.indexOf(u8, r2, "B") != null);
}

test "UX33 scroll steps wrap no blocks once cached and scrollToTop reaches the first row" {
    var tr = Transcript.init(std.testing.allocator);
    defer tr.deinit();
    var i: usize = 0;
    while (i < 400) : (i += 1) {
        try tr.userText("prompt number");
        try tr.append(.{ .text = "answer line that is moderately long to wrap at narrow widths ok" });
    }
    var frm = try frame.Frame.init(std.testing.allocator, 30, 10);
    defer frm.deinit(std.testing.allocator);
    const rect: Rect = .{ .x = 0, .y = 0, .w = 30, .h = 10 };
    try tr.render(&frm, rect);
    // Warm: scroll steps must not wrap more than the visible blocks.
    Transcript.wrap_computations = 0;
    var step: usize = 0;
    while (step < 20) : (step += 1) {
        tr.scrollUp(5);
        try tr.render(&frm, rect);
    }
    try std.testing.expect(Transcript.wrap_computations <= 20);
    tr.scrollToTop();
    try tr.render(&frm, rect);
    var raw: [30]u8 = undefined;
    const r0 = try rowAscii(&frm, 0, raw[0..]);
    try std.testing.expect(std.mem.indexOf(u8, r0, "prompt number") != null);
    tr.scrollDown(3);
    try std.testing.expect(tr.scroll_off < std.math.maxInt(usize) / 4);
}

test "PZZ native agent status opens on start and settles only the exact active role" {
    const alloc = std.testing.allocator;
    var tr = Transcript.init(alloc);
    defer tr.deinit();
    try tr.updateAgent("scout", .running);
    try tr.updateAgent("scout2", .running);
    try std.testing.expectEqual(@as(usize, 2), tr.count());
    try tr.updateAgent("scout", .done);
    try tr.updateAgent("scout", .running);
    try tr.updateAgent("scout2", .err);
    try std.testing.expectEqual(@as(usize, 3), tr.count());

    var frm = try frame.Frame.init(alloc, 32, 6);
    defer frm.deinit(alloc);
    try tr.render(&frm, .{ .x = 0, .y = 0, .w = 32, .h = 6 });
    const rows = try frameRowsSnap(alloc, &frm, 0, 4);
    defer alloc.free(rows);
    try expectSnapText(@src(), "0: Done ? agent:scout\n1:\n2: Failed ? agent:scout2\n3:\n4: Running ? agent:scout", rows);
    try tr.updateAgent("scout", .canceled);
    try std.testing.expectEqual(AgentPhase.done, tr.blocks.items[0].agent_phase);
    try std.testing.expectEqual(AgentPhase.canceled, tr.blocks.items[2].agent_phase);
}

test "PZZ native agent status repaints one cached row for overlapping calls with the same role" {
    const a = std.testing.allocator;
    var tr = Transcript.init(a);
    defer tr.deinit();
    tr.no_line_cache = false;
    var lines = LineList.init(a);
    defer lines.deinit();
    var role = "reader".*;
    try tr.noteAgent(1, &role, .running);
    try tr.noteAgent(2, &role, .running);
    @memset(&role, 'x');
    try tr.renderLines(&lines, .{ .width = 32 });
    try std.testing.expectEqual(@as(usize, 3), lines.count());
    try tr.noteAgent(1, "reader", .done);
    try tr.noteAgent(1, "reader", .err);
    try tr.renderLines(&lines, .{ .width = 32 });
    try std.testing.expectEqual(@as(usize, 1), lines.stats.built);
    try std.testing.expectEqual(@as(usize, 1), lines.stats.hit);
    try std.testing.expect(std.mem.indexOf(u8, lines.lines.items[0], "Done · agent:reader") != null);
    try std.testing.expect(std.mem.indexOf(u8, lines.lines.items[2], "Running · agent:reader") != null);
    try tr.noteAgent(2, "reader", .err);
    // A later turn can have a new mode sink with a fresh sequence.
    try tr.noteAgent(1, "reader", .running);
    try tr.noteAgent(1, "reader", .canceled);
    try std.testing.expectEqual(@as(usize, 3), tr.count());
    try expectSnapText(@src(), "Done · agent:reader", tr.blocks.items[0].text());
    try expectSnapText(@src(), "Failed · agent:reader", tr.blocks.items[1].text());
    try expectSnapText(@src(), "Canceled · agent:reader", tr.blocks.items[2].text());
}

test "PZZ native agent status releases partial starts and needs no allocation to finish" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn check(a: std.mem.Allocator) !void {
            var tr = Transcript.init(a);
            defer tr.deinit();
            try tr.noteAgent(1, "scout", .running);
        }
    }.check, .{});

    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var tr = Transcript.init(failing.allocator());
    defer tr.deinit();
    try tr.noteAgent(1, "name\nwith\x1bcontrol", .running);
    failing.fail_index = failing.alloc_index;
    try tr.noteAgent(1, "name\nwith\x1bcontrol", .canceled);
    try expectSnapText(@src(), "Canceled · agent:name with control", tr.blocks.items[0].text());
}

test "agent block renders collapsed with status prefix" {
    var tr = Transcript.init(std.testing.allocator);
    defer tr.deinit();

    try tr.agentBlock("scout", .running);
    try tr.agentBlock("critic", .done);

    try std.testing.expectEqual(@as(usize, 2), tr.count());

    var frm = try frame.Frame.init(std.testing.allocator, 30, 4);
    defer frm.deinit(std.testing.allocator);
    try tr.render(&frm, .{ .x = 0, .y = 0, .w = 30, .h = 4 });

    var raw: [30]u8 = undefined;
    const r0 = try rowAscii(&frm, 0, raw[0..]);
    try std.testing.expect(std.mem.indexOf(u8, r0, "Running ? agent:scout") != null);
    const r2 = try rowAscii(&frm, 2, raw[0..]);
    try std.testing.expect(std.mem.indexOf(u8, r2, "Done ? agent:critic") != null);
}

test "updateAgent changes phase and style" {
    var tr = Transcript.init(std.testing.allocator);
    defer tr.deinit();

    try tr.agentBlock("scout", .running);
    try std.testing.expectEqual(AgentPhase.running, tr.blocks.items[0].agent_phase);

    // Transition to done.
    try tr.updateAgent("scout", .done);
    try std.testing.expectEqual(AgentPhase.done, tr.blocks.items[0].agent_phase);

    const txt = tr.blocks.items[0].text();
    try expectSnapText(@src(), "Done · agent:scout", txt);

    // Style should reflect success.
    const t = theme.get();
    try std.testing.expect(frame.Color.eql(tr.blocks.items[0].st.bg, t.tool_success_bg));
}

test "updateAgent error phase gets error style" {
    var tr = Transcript.init(std.testing.allocator);
    defer tr.deinit();

    try tr.agentBlock("critic", .running);
    try tr.updateAgent("critic", .err);

    try std.testing.expectEqual(AgentPhase.err, tr.blocks.items[0].agent_phase);
    const t = theme.get();
    try std.testing.expect(frame.Color.eql(tr.blocks.items[0].st.bg, t.tool_error_bg));
    try std.testing.expect(frame.Color.eql(tr.blocks.items[0].st.fg, t.err));
}

test "C06 the retry status counts down like Pi's CountdownTimer and goes away at the end" {
    const a = std.testing.allocator;
    var tr = Transcript.init(a);
    defer tr.deinit();
    try tr.startRetry(1000, 2, 3, 4000);
    try std.testing.expectEqualStrings("Retrying (2/3) in 4s... (escape to cancel)", tr.blocks.items[0].text());
    try std.testing.expect(!try tr.tickRetry(1999));
    try std.testing.expect(try tr.tickRetry(2000));
    try std.testing.expectEqualStrings("Retrying (2/3) in 3s... (escape to cancel)", tr.blocks.items[0].text());
    try std.testing.expect(try tr.tickRetry(9000));
    try std.testing.expectEqualStrings("Retrying (2/3) in 0s... (escape to cancel)", tr.blocks.items[0].text());
    try std.testing.expectEqual(@as(usize, 1), tr.count());
    tr.endRetry();
    try std.testing.expectEqual(@as(usize, 0), tr.count());
    // A delay that is not a whole second rounds up, as Math.ceil does.
    try tr.startRetry(0, 1, 3, 5);
    try std.testing.expectEqualStrings("Retrying (1/3) in 1s... (escape to cancel)", tr.blocks.items[0].text());
}

test "CM9-live: an update snapshot redraws the codemode row while the script runs" {
    // Pi 1.4.0: the `codemode` executor publishes `onUpdate({ content: [], details: snapshot() })`
    // before the VM starts and after every nested call starts and ends (`execute.js:445-447,
    // 463-474`); `agent-session.js:963-972` puts it on the event stream as `tool_execution_update`,
    // and the interactive mode redraws the row from it with `isPartial = true`
    // (`interactive-mode.js:2895-2901`). pz delivers the same snapshot through
    // `tools.Event.update` into `updateToolDetails`.
    const a = std.testing.allocator;
    var tr = Transcript.init(a);
    defer tr.deinit();
    tr.pi = true;

    try tr.append(.{ .tool_call = .{
        .id = "call-1",
        .name = "codemode",
        .args = "{\"code\":\"return await tools.read({path: \\\"a.txt\\\"})\"}",
    } });
    try std.testing.expectEqual(@as(usize, 1), tr.blocks.items.len);
    // The call's own row: the title and the script, no call lines yet.
    const call_row = tr.blocks.items[0].text();
    try std.testing.expect(std.mem.indexOf(u8, call_row, "codemode") != null);
    try std.testing.expect(std.mem.indexOf(u8, call_row, "tools.read") != null);
    try std.testing.expect(std.mem.indexOf(u8, call_row, "\u{2713}") == null);

    // The engine's first snapshot, before the VM starts: an empty call list.
    try tr.updateToolDetails("call-1", "{\"calls\":[]}");
    try std.testing.expect(std.mem.indexOf(u8, tr.blocks.items[0].text(), "\u{2713}") == null);

    // One nested call is running: the row shows it with Pi's `\u{2026}` icon, and - because the
    // snapshot is partial - no output, with the `Elapsed` timer instead of `Took`.
    try tr.updateToolDetails(
        "call-1",
        "{\"calls\":[{\"id\":\"call-1/?\",\"name\":\"read\",\"args\":\"{\\\"path\\\":\\\"a.txt\\\"}\",\"status\":\"running\"}]}",
    );
    const running = tr.blocks.items[0].text();
    try std.testing.expect(std.mem.indexOf(u8, running, "\u{2026} read") != null);
    try std.testing.expect(std.mem.indexOf(u8, running, "path") != null);
    try std.testing.expect(std.mem.indexOf(u8, running, "\u{2713}") == null);
    try std.testing.expect(std.mem.indexOf(u8, running, "Elapsed ") != null);
    try std.testing.expect(std.mem.indexOf(u8, running, "Took ") == null);
    try std.testing.expect(tr.blocks.items[0].pi_tool.?.partial);

    // The call finished: the same row shows `\u{2713}` and its duration, still without the output.
    try tr.updateToolDetails(
        "call-1",
        "{\"calls\":[{\"id\":\"call-1/?\",\"name\":\"read\",\"args\":\"{\\\"path\\\":\\\"a.txt\\\"}\",\"status\":\"ok\",\"durationMs\":7}]}",
    );
    const ok_row = tr.blocks.items[0].text();
    try std.testing.expect(std.mem.indexOf(u8, ok_row, "\u{2713} read") != null);
    try std.testing.expect(std.mem.indexOf(u8, ok_row, "7ms") != null);

    // The final result replaces the partial snapshot: the output appears and the timer is final.
    try tr.append(.{ .tool_result = .{
        .id = "call-1",
        .output = "Script completed\nWall time 0.1 seconds\nOutput:\nfrom the file",
        .details_json = "{\"calls\":[{\"id\":\"call-1/?\",\"name\":\"read\",\"args\":\"{\\\"path\\\":\\\"a.txt\\\"}\",\"status\":\"ok\",\"durationMs\":7}]}",
    } });
    const done = tr.blocks.items[0].text();
    try std.testing.expect(!tr.blocks.items[0].pi_tool.?.partial);
    try std.testing.expect(std.mem.indexOf(u8, done, "\u{2713} read") != null);
    try std.testing.expect(std.mem.indexOf(u8, done, "from the file") != null);
    try std.testing.expect(std.mem.indexOf(u8, done, "Script completed") == null);
    try std.testing.expect(std.mem.indexOf(u8, done, "Took ") != null);
    try std.testing.expect(std.mem.indexOf(u8, done, "Elapsed ") == null);
    // A snapshot for a row that has already finished changes nothing.
    try tr.updateToolDetails("call-1", "{\"calls\":[]}");
    try std.testing.expect(std.mem.indexOf(u8, tr.blocks.items[0].text(), "from the file") != null);
}

fn expectRegularRows(tr: *Transcript, lines: *LineList, width: usize) !void {
    const a = std.testing.allocator;
    try tr.renderLines(lines, .{ .width = width });
    try std.testing.expectEqual(tr.rowCount(width), lines.count());
    var frm = try frame.Frame.init(a, width, lines.count());
    defer frm.deinit(a);
    try tr.render(&frm, .{ .x = 0, .y = 0, .w = width, .h = frm.h });
    for (lines.lines.items, 0..) |line, y| {
        const expected = try row_conv.rowToLine(a, &frm, y, .truecolor);
        defer a.free(expected);
        try std.testing.expectEqualStrings(expected, line);
    }
}

test "PZZ regular scratch keeps one row for a tall document and allocates nothing on cache hits" {
    var meter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const a = meter.allocator();
    var tr = Transcript.init(a);
    defer tr.deinit();
    tr.regular = true;
    tr.no_line_cache = false;
    const body: [2048][2]u8 = @splat("x\n".*);
    try tr.append(.{ .text = std.mem.asBytes(&body) });
    try tr.append(.{ .text = "final marker" });
    var lines = LineList.init(a);
    defer lines.deinit();
    try tr.renderLines(&lines, .{ .width = 120 });
    try std.testing.expectEqual(@as(usize, 2049), lines.count());
    try std.testing.expect(std.mem.indexOf(u8, lines.lines.items[2048], "final marker") != null);
    try std.testing.expectEqual(@as(usize, 120), tr.line_frame.?.cells.len);
    const id = lines.ids.items[2048];
    meter.fail_index = meter.alloc_index;
    try tr.renderLines(&lines, .{ .width = 120 });
    try std.testing.expectEqual(@as(usize, 1), lines.stats.hit);
    try std.testing.expectEqual(@as(usize, 0), lines.stats.built);
    try std.testing.expectEqual(id, lines.ids.items[2048]);
}

test "PZZ regular scratch matches full frames across painters and widths" {
    const a = std.testing.allocator;
    var tr = Transcript.init(a);
    defer tr.deinit();
    tr.regular = true;
    tr.pi = true;
    tr.replay = true;
    try tr.userText("A user row with a colored background\nshort");
    try tr.append(.{ .thinking = "First thought\n\nNext thought" });
    try tr.append(.{ .text = "# Heading\n\n| a | b |\n|---|---|\n| x | y |\n| 1 | 2 |\nafter\n" ++
        "\x60\x60\x60zig\nconst hello = 42;\n\x60\x60\x60\n**bold** e\u{301} \u{754c} and words wrapping on a narrower screen." });
    try tr.agentBlock("a-long-agent-name-that-will-be-ellipsized", .done);
    try tr.infoText("wide \u{754c}\n\na");
    try tr.imageBlock("placeholder.png");
    var lines = LineList.init(a);
    defer lines.deinit();
    for ([_]bool{ false, true }) |expanded| {
        tr.thinking_expanded = expanded;
        for ([_]usize{ 120, 34 }) |width| {
            try expectRegularRows(&tr, &lines, width);
            try std.testing.expectEqual(width, tr.line_frame.?.cells.len);
        }
    }
}

test "PZZ regular scratch releases expanded tool bytes and spans on collapse and replays after resize" {
    const a = std.testing.allocator;
    var output: std.ArrayListUnmanaged(u8) = .empty;
    defer output.deinit(a);
    try output.appendSlice(a, "first marker\n");
    for (0..160) |_| try output.appendSlice(a, "one line of shell output\n");
    try output.appendSlice(a, "last marker");
    for ([_]bool{ false, true }) |user_bash| {
        var tr = Transcript.init(a);
        defer tr.deinit();
        tr.regular = true;
        tr.pi = true;
        tr.no_line_cache = false;
        if (user_bash) {
            try tr.piBashStart("echo hello", false, 1);
            try tr.piBashFinish(output.items, 0, false, null);
        } else {
            try tr.appendSeqAt(1, .{ .tool_call = .{ .id = "b", .name = "bash", .args = "{\"command\":\"echo hello\"}" } }, 1);
            try tr.appendSeqAt(2, .{ .tool_result = .{ .id = "b", .output = output.items } }, 51);
        }
        var lines = LineList.init(a);
        defer lines.deinit();
        const b = &tr.blocks.items[0];
        try std.testing.expect((try tr.toggleToolExpansion()).?);
        try expectRegularRows(&tr, &lines, 120);
        const expanded_bytes = b.buf.capacity;
        const expanded_spans = b.spans.capacity;
        const expanded_rows = lines.count();
        try std.testing.expect(expanded_rows >= 162);
        try std.testing.expect(std.mem.indexOf(u8, b.text(), "first marker") != null);
        try std.testing.expect(!(try tr.toggleToolExpansion()).?);
        try expectRegularRows(&tr, &lines, 36);
        try std.testing.expect(lines.count() < expanded_rows / 2);
        try std.testing.expect(b.buf.capacity < expanded_bytes / 2);
        try std.testing.expect(b.spans.capacity < expanded_spans / 2);
        try std.testing.expectEqual(@as(usize, 36), tr.line_frame.?.cells.len);
        try std.testing.expect(std.mem.indexOf(u8, b.text(), "first marker") == null);
        try std.testing.expect(std.mem.indexOf(u8, b.text(), "last marker") != null);
        try std.testing.expectEqualStrings(output.items, b.pi_tool.?.out);
        try std.testing.expect((try tr.toggleToolExpansion()).?);
        try expectRegularRows(&tr, &lines, 120);
        try std.testing.expectEqual(expanded_rows, lines.count());
        try std.testing.expect(std.mem.indexOf(u8, b.text(), "first marker") != null);
    }
}

// Keep failure indices deterministic when the allocator could otherwise
// grow or shrink a tool buffer in place depending on the surrounding heap.
const ScratchTestAllocator = @import("../../core/no_grow.zig").NoGrow;

test "PZZ regular scratch releases partial rows on encoding and cache bypass failures" {
    const Check = struct {
        fn run(a: std.mem.Allocator, no_cache: bool) !void {
            var tr = Transcript.init(a);
            defer tr.deinit();
            tr.regular = true;
            tr.no_line_cache = false;
            try tr.append(.{ .text = "first\nsecond\nthird" });
            var lines = LineList.init(a);
            defer lines.deinit();
            tr.renderLines(&lines, .{ .width = 120, .no_cache = no_cache }) catch |err| switch (err) {
                error.WriteFailed => return error.OutOfMemory,
                else => return err,
            };
        }
    };
    var stable = ScratchTestAllocator.init(std.testing.allocator);
    for ([_]bool{ false, true }) |no_cache| {
        try std.testing.checkAllAllocationFailures(stable.allocator(), Check.run, .{no_cache});
    }
}

test "PZZ regular scratch retains the previous tool preview when collapse fails" {
    var stable = ScratchTestAllocator.init(std.testing.allocator);
    try std.testing.checkAllAllocationFailures(stable.allocator(), struct {
        fn check(a: std.mem.Allocator) !void {
            var tr = Transcript.init(a);
            defer tr.deinit();
            tr.pi = true;
            try tr.appendSeqAt(1, .{ .tool_call = .{ .id = "b", .name = "bash", .args = "echo hello" } }, 1);
            try tr.appendSeqAt(2, .{ .tool_result = .{ .id = "b", .output = "first\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\nlast" } }, 51);
            _ = try tr.toggleToolExpansion();
            const b = &tr.blocks.items[0];
            const rev = b.rev;
            const spans = b.spans.items.len;
            _ = tr.toggleToolExpansion() catch |err| {
                try std.testing.expect(b.pi_tool.?.expanded);
                try std.testing.expectEqual(rev, b.rev);
                try std.testing.expectEqual(spans, b.spans.items.len);
                try std.testing.expect(std.mem.indexOf(u8, b.text(), "first") != null);
                return err;
            };
        }
    }.check, .{});
}

test "PZZ regular scratch retries a failed multi-tool toggle in the same direction" {
    var stable = ScratchTestAllocator.init(std.testing.allocator);
    var failing = std.testing.FailingAllocator.init(stable.allocator(), .{});
    var tr = Transcript.init(failing.allocator());
    defer tr.deinit();
    tr.pi = true;
    for ([_][]const u8{ "a", "b" }) |id| {
        try tr.append(.{ .tool_call = .{ .id = id, .name = "bash", .args = "echo hello" } });
        try tr.append(.{ .tool_result = .{ .id = id, .output = "first\n2\n3\n4\n5\n6\n7\n8\n9\nlast" } });
    }
    for ([_]bool{ true, false }) |target| {
        const revs = [_]u64{ tr.blocks.items[0].rev, tr.blocks.items[1].rev };
        var offset: usize = 0;
        while (true) : (offset += 1) {
            // Walk past the entire first row and inject failures throughout the second.
            failing.fail_index = failing.alloc_index + offset;
            const state = tr.toggleToolExpansion() catch |err| {
                if (err != error.OutOfMemory) return err;
                for (tr.blocks.items, revs) |b, rev| {
                    try std.testing.expectEqual(!target, b.pi_tool.?.expanded);
                    try std.testing.expectEqual(rev, b.rev);
                    try std.testing.expectEqual(!target, std.mem.indexOf(u8, b.text(), "first") != null);
                }
                continue;
            };
            try std.testing.expect(offset > 0);
            try std.testing.expectEqual(target, state.?);
            for (tr.blocks.items) |b| {
                try std.testing.expectEqual(target, b.pi_tool.?.expanded);
                try std.testing.expectEqual(target, std.mem.indexOf(u8, b.text(), "first") != null);
            }
            break;
        }
    }
}

test "PZZ regular scratch reuses unchanged tool text and spans on toggle" {
    var tr = Transcript.init(std.testing.allocator);
    defer tr.deinit();
    tr.pi = true;
    const single_line: [8192]u8 = @splat('x');
    try tr.append(.{ .tool_call = .{ .id = "a", .name = "bash", .args = "echo hello" } });
    try tr.append(.{ .tool_result = .{ .id = "a", .output = &single_line } });
    const b = &tr.blocks.items[0];
    const buf = b.buf.items.ptr;
    const spans = b.spans.items.ptr;
    try std.testing.expect((try tr.toggleToolExpansion()).?);
    try std.testing.expect(b.buf.items.ptr == buf and b.spans.items.ptr == spans);
    try std.testing.expect(std.mem.indexOf(u8, b.text(), &single_line) != null);
}

test "PZZ regular scratch retries shell borders at the same width after resize runs out of memory" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const a = failing.allocator();
    var tr = Transcript.init(a);
    defer tr.deinit();
    tr.regular = true;
    tr.pi = true;
    try tr.piBashStart("echo hi", false, 1);
    try tr.piBashFinish("hi", 0, false, null);
    var lines = LineList.init(a);
    defer lines.deinit();
    try tr.renderLines(&lines, .{ .width = 80 });
    failing.fail_index = failing.alloc_index;
    try std.testing.expectError(error.OutOfMemory, tr.renderLines(&lines, .{ .width = 36 }));
    failing.fail_index = std.math.maxInt(usize);
    try tr.renderLines(&lines, .{ .width = 36 });
    var rows = std.mem.splitScalar(u8, tr.blocks.items[0].text(), '\n');
    _ = rows.next();
    try std.testing.expectEqual(@as(usize, 35), cpCount(rows.next().?));
}

test "PZZ regular scratch failed tool replacements preserve partial details and final output" {
    var stable = ScratchTestAllocator.init(std.testing.allocator);
    try std.testing.checkAllAllocationFailures(stable.allocator(), struct {
        fn check(a: std.mem.Allocator) !void {
            var tr = Transcript.init(a);
            defer tr.deinit();
            tr.pi = true;
            try tr.append(.{ .tool_call = .{ .id = "a", .name = "bash", .args = "echo hello" } });
            const tool = tr.blocks.items[0].pi_tool.?;
            try tr.updateToolDetails("a", "{\"calls\":[]}");
            tr.updateToolDetails("a", "{\"calls\":[1]}") catch |err| {
                try std.testing.expectEqualStrings("{\"calls\":[]}", tool.details.?);
                return err;
            };
            tr.append(.{ .tool_result = .{ .id = "a", .output = "first", .details_json = "{\"diff\":\"old\"}" } }) catch |err| {
                try std.testing.expect(tool.partial and !tool.has_result);
                try std.testing.expectEqualStrings("{\"calls\":[1]}", tool.details.?);
                return err;
            };
            tr.append(.{ .tool_result = .{ .id = "a", .output = "second", .details_json = "{\"diff\":\"new\"}" } }) catch |err| {
                try std.testing.expectEqualStrings("first", tool.out);
                try std.testing.expectEqualStrings("old", tool.diff.?);
                try std.testing.expectEqualStrings("{\"diff\":\"old\"}", tool.details.?);
                return err;
            };
            try std.testing.expectEqualStrings("second", tool.out);
            try std.testing.expectEqualStrings("new", tool.diff.?);
        }
    }.check, .{});
}

test "PZZ Pi shell replay owns the partial row after allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn check(a: std.mem.Allocator) !void {
            var tr = Transcript.init(a);
            defer tr.deinit();
            tr.pi = true;
            try tr.piBashStart("echo test", true, 4);
            try tr.piBashFinish("out", 7, false, "one.log");
            try tr.piBashFinish("replacement", null, true, "two.log");
        }
    }.check, .{});
}
