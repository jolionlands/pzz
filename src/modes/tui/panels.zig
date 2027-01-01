//! Panel layout: transcript, status bar, input area composition.
const std = @import("std");
const iog = @import("iog");
const core = @import("../../core.zig");
const frame = @import("frame.zig");
const tool_display = @import("tool_display.zig");
const theme = @import("theme.zig");
const spinner = @import("spinner.zig");
/// P18: the owner's `pi-spark` package replaces the footer.
const spark_footer = @import("spark_footer.zig");

pub const Rect = frame.Rect;

pub const RunState = enum {
    idle,
    streaming,
    tool,
    done,
    canceled,
    failed,
};

pub const ToolState = enum {
    running,
    ok,
    failed,
};

const ToolRow = struct {
    id: []u8,
    name: []u8,
    state: ToolState,
};

pub const ToolView = struct {
    id: []const u8,
    name: []const u8,
    state: ToolState,
};

pub const InputMode = enum {
    steering,
    queue,
};

pub const Panels = struct {
    alloc: std.mem.Allocator,
    rows: std.ArrayListUnmanaged(ToolRow) = .empty,
    model: std.ArrayListUnmanaged(u8) = .empty,
    provider: std.ArrayListUnmanaged(u8) = .empty,
    last_err: std.ArrayListUnmanaged(u8) = .empty,
    plan_label: []u8 = &.{},
    /// The session stays on private models: the footer says so.
    private: bool = false,
    /// The permission mode the footer names. Null shows nothing: pz asks
    /// nothing, and the person has not touched the key of the modes.
    permission: ?core.permission.Mode = null,
    plan_widget: []u8 = &.{},
    /// The row of `/goal` above the editor. Without a head there is none.
    goal: Goal = .{},
    cwd: []const u8 = "",
    branch: []const u8 = "",
    /// The session name (`/name`, `--name`): pi appends " • <name>" to the
    /// footer's path line. Owned; empty while the session is unnamed.
    session_name: []u8 = &.{},
    /// P-6: the session's id, so the header's facts line can name it when the
    /// session has no name. Borrowed from the run, which owns it.
    session_id: []const u8 = "",
    /// P-2: the path line rides the editor's bottom rule (`borderTitleFits`),
    /// so the footer is the stats line alone. The harness sets it per frame;
    /// the renderer draws what this says.
    path_on_border: bool = false,
    /// The home directory, shown as `~` in the footer's cwd (pi:
    /// `formatCwdForFooter`).
    home: []const u8 = "",
    /// True on a Pi-profile run: the footer is pi's footer, so pz's own
    /// fields (the turn counter, the background-job status) stay off it.
    pi_mode: bool = false,
    /// How many providers are available: pi names the provider in the footer
    /// when there is more than one.
    provider_count: usize = 0,
    /// Whether pi's automatic compaction is on: the footer says " (auto)"
    /// after the context window then.
    auto_compact: bool = false,
    usage: core.providers.Usage = .{},
    has_usage: bool = false,
    cost_micents: u64 = 0, // cumulative cost in 1/100000 of a dollar
    /// The model's price, pi's `model.cost`: USD per million tokens and the
    /// tiers above them. Null - a model that states no `cost` - prices nothing,
    /// so the footer shows no `$` field, as pi's does. Borrowed from the
    /// model catalog, which outlives the panels.
    cost: ?core.providers.models_json.Cost = null,
    cum_tok: u64 = 0, // latest turn tokens for context gauge
    /// UXJ-12: the tokens the last completed turn added to the context, and
    /// the gauge's value when that turn began. The difference is what the
    /// status row prints after the gauge (`+1.2k`).
    turn_delta_tok: u64 = 0,
    turn_base_tok: u64 = 0,
    /// UXJ-16: draw the meter in its ASCII form (`[######----]`) instead of
    /// the block glyphs. Set by the run where the terminal cannot show them:
    /// on Windows pz switches the console's output code page to UTF-8 with the
    /// TUI's raw mode, and a console that refused the switch would decode
    /// `▰`/`▱` as mojibake.
    meter_ascii: bool = false,
    tot_in: u64 = 0,
    tot_out: u64 = 0,
    tot_cr: u64 = 0,
    tot_cw: u64 = 0,
    ctx_limit: u64 = 0,
    run_state: RunState = .idle,
    turns: u32 = 0,
    finishing_turn: bool = false,
    compaction_until_ms: i64 = 0,
    bg_launched: u32 = 0,
    bg_running: u32 = 0,
    bg_done: u32 = 0,
    bg_spin: u8 = 0,
    input_mode: InputMode = .steering,
    queued_msgs: u32 = 0,
    /// The thinking level's name (`off`, `minimal`, `low`, ...), not a label:
    /// the footer words it the way pi's does (`thinking off` for `off`).
    thinking_label: []const u8 = "",
    /// UXJ-1: the turn being streamed, for the progress the editor's top
    /// border shows. `prog_start_ms` is the wall clock of the turn's first
    /// delta, `prog_bytes` the answer bytes it has delivered, `prog_out` the
    /// provider's own output-token count when its stream reports one (zero
    /// while it does not), and `prog_active` is true from that first delta
    /// until the turn's stop.
    prog_start_ms: i64 = 0,
    prog_bytes: u64 = 0,
    prog_out: u64 = 0,
    prog_active: bool = false,
    /// Whether the current model reasons, when a model catalog says. Null is
    /// "no catalog entry", and the level stays visible then: pi hides the
    /// label only for a model it knows does not reason.
    model_reasoning: ?bool = null,
    tool_label_buf: [48]u8 = undefined,
    tool_label_len: u8 = 0,
    is_sub: bool = false, // subscription (vs pay-per-token)
    /// P18: the owner's `pi-spark` package replaces the footer with its own
    /// one-line footer (`src/features/footer/index.ts:33-43`).
    spark_footer: bool = false,
    /// The package's `footer.statusPosition` is `below`: the extension
    /// statuses go on a line below the rest (`src/features/footer/config.ts:3`).
    spark_status_below: bool = false,

    pub const InitError = std.mem.Allocator.Error || error{InvalidUtf8};
    pub const EventError = std.mem.Allocator.Error || error{InvalidUtf8};
    pub const RenderError = frame.Frame.PosError || error{
        InvalidUtf8,
        NoSpaceLeft,
    };
    pub const compaction_indicator_ms: i64 = 2500;

    pub fn init(alloc: std.mem.Allocator, model: []const u8, provider: []const u8) InitError!Panels {
        return initFull(alloc, model, provider, "", "");
    }

    pub fn initFull(
        alloc: std.mem.Allocator,
        model: []const u8,
        provider: []const u8,
        cwd: []const u8,
        branch: []const u8,
    ) InitError!Panels {
        var out = Panels{
            .alloc = alloc,
            .cwd = cwd,
            .branch = branch,
        };
        errdefer out.deinit();
        try out.setModel(model);
        try out.setProvider(provider);
        // pz's compiled-in table is its own `models.json`: a built-in model
        // starts priced from it. A run over a models.json row replaces this
        // with the row's own `cost` (`syncModelFacts`), and a model neither
        // knows stays unpriced.
        out.cost = builtinCost(model);
        return out;
    }

    pub fn deinit(self: *Panels) void {
        if (self.plan_label.len != 0) self.alloc.free(self.plan_label);
        if (self.plan_widget.len != 0) self.alloc.free(self.plan_widget);
        self.freeGoal();
        if (self.session_name.len != 0) self.alloc.free(self.session_name);
        for (self.rows.items) |row| {
            self.alloc.free(row.id);
            self.alloc.free(row.name);
        }
        self.rows.deinit(self.alloc);
        self.model.deinit(self.alloc);
        self.provider.deinit(self.alloc);
        self.last_err.deinit(self.alloc);
        self.* = undefined;
    }

    pub fn setModel(self: *Panels, model: []const u8) EventError!void {
        try ensureUtf8(model);
        try self.model.resize(self.alloc, 0);
        try self.model.appendSlice(self.alloc, model);
    }

    pub fn setProvider(self: *Panels, provider: []const u8) EventError!void {
        try ensureUtf8(provider);
        try self.provider.resize(self.alloc, 0);
        try self.provider.appendSlice(self.alloc, provider);
    }

    /// Set (or clear, with an empty name) the session name the footer shows.
    /// pi re-reads it on `session_info_changed`, so `/name` and a resumed
    /// session both end up here.
    pub fn setSessionName(self: *Panels, name: []const u8) EventError!void {
        try ensureUtf8(name);
        if (name.len == 0) {
            // Clearing keeps a zero-length slice: nothing is allocated, so
            // there is nothing to leak.
            const prev = self.session_name;
            self.session_name = &.{};
            if (prev.len != 0) self.alloc.free(prev);
            return;
        }
        const next = try self.alloc.dupe(u8, name);
        if (self.session_name.len != 0) self.alloc.free(self.session_name);
        self.session_name = next;
    }

    pub fn state(self: *const Panels) RunState {
        return self.run_state;
    }

    /// UXJ-1: a turn's first delta — the progress shown next to the spinner
    /// starts here. The clock is the caller's (`iog.unixMilli()` in the TUI,
    /// a pinned value in a test).
    pub fn beginTurnProgress(self: *Panels, now_ms: i64) void {
        self.prog_start_ms = now_ms;
        self.prog_bytes = 0;
        self.prog_out = 0;
        self.prog_active = true;
    }

    /// UXJ-1: count one streamed delta of the turn's answer.
    pub fn noteStreamBytes(self: *Panels, n: usize) void {
        if (!self.prog_active) return;
        self.prog_bytes +|= n;
    }

    /// UXJ-1: the provider's usage for the turn. Its output-token count is the
    /// number the border shows when the stream carries one; a stream that
    /// reports none leaves the count to `noteStreamBytes`.
    pub fn noteTurnUsage(self: *Panels, usage: core.providers.Usage) void {
        if (!self.prog_active) return;
        if (usage.out_tok > 0) self.prog_out = usage.out_tok;
    }

    /// UXJ-1: the turn is over (a stop, an error or a cancel): the border
    /// carries no progress until the next turn's first delta.
    pub fn endTurnProgress(self: *Panels) void {
        self.prog_active = false;
    }

    /// UXJ-1: `<tokens> tok · <rate> tok/s` for the turn being streamed, empty
    /// while it has produced nothing. The counts are formatted the way every
    /// other token count of the interface is (`850`, `1.2k`, `12.3k`).
    ///
    /// Where the token count comes from is the stream's own choice: a usage
    /// event carries the provider's `completion_tokens`, so that is used as
    /// soon as one arrives. A stream that never reports usage — pz's `slow
    /// stream` stub, and any compat server that ignores
    /// `stream_options.include_usage` — is counted from the answer text
    /// instead, four bytes per token, which is the rough ratio English text
    /// tokenizes at. The rate is that count over the time since the turn's
    /// first delta, floored at 250 ms so the first frames of a turn do not
    /// divide a token by two milliseconds. The caller paints this on the
    /// spinner's own frame, so nothing new repaints for it.
    pub fn progressText(self: *const Panels, buf: []u8, now_ms: i64) []const u8 {
        if (!self.prog_active) return "";
        const tokens = if (self.prog_out > 0) self.prog_out else self.prog_bytes / 4;
        if (tokens == 0) return "";
        const elapsed: u64 = @intCast(@max(now_ms - self.prog_start_ms, 250));
        const rate = tokens * 1000 / elapsed;
        var tok_buf: [24]u8 = undefined;
        var rate_buf: [24]u8 = undefined;
        var tok_used: usize = 0;
        var rate_used: usize = 0;
        const tok = formatTokens(&tok_buf, &tok_used, tokens);
        const per_sec = formatTokens(&rate_buf, &rate_used, rate);
        if (tok.len == 0 or per_sec.len == 0) return "";
        return std.fmt.bufPrint(buf, "{s} tok \u{00b7} {s} tok/s", .{ tok, per_sec }) catch "";
    }

    /// Set the footer's thinking level name (`off`, `minimal`, `low`, ...).
    pub fn setThinkingLevel(self: *Panels, label: []const u8) void {
        self.thinking_label = label;
    }

    /// Whether the current model reasons, when a model catalog says. The
    /// footer hides the level for a model known not to reason (pi: only
    /// `state.model.reasoning` models show one).
    pub fn setModelReasoning(self: *Panels, reasoning: ?bool) void {
        self.model_reasoning = reasoning;
    }

    /// pi's footer spells the `off` level out and leaves the other levels as
    /// their own name (`footer.js`: `thinkingLevel === "off" ? "thinking off"
    /// : thinkingLevel`).
    fn thinkingText(self: *const Panels) []const u8 {
        if (std.mem.eql(u8, self.thinking_label, "off")) return "thinking off";
        return self.thinking_label;
    }

    /// pi shows the level only for a model that reasons (`state.model.reasoning`
    /// in footer.js). A model neither catalog names keeps pz's old behaviour.
    fn thinkingShown(self: *const Panels) bool {
        if (self.model_reasoning == false) return false;
        return self.thinking_label.len > 0;
    }

    pub fn modelName(self: *const Panels) []const u8 {
        return self.model.items;
    }

    pub fn providerName(self: *const Panels) []const u8 {
        return self.provider.items;
    }

    pub fn setBgStatus(self: *Panels, launched: u32, running: u32, done: u32) void {
        self.bg_launched = launched;
        self.bg_running = running;
        self.bg_done = done;
    }

    pub fn setInputStatus(self: *Panels, mode: InputMode, queued: u32) void {
        self.input_mode = mode;
        self.queued_msgs = queued;
    }

    pub fn tickBgSpinner(self: *Panels) void {
        if (self.bg_running == 0) return;
        self.bg_spin +%= 1;
    }

    pub fn noteCompaction(self: *Panels) void {
        self.noteCompactionAt(iog.unixMilli());
    }

    pub fn compactionActive(self: *Panels, now_ms: i64) bool {
        if (self.compaction_until_ms == 0) return false;
        if (now_ms >= self.compaction_until_ms) {
            self.compaction_until_ms = 0;
            return false;
        }
        return true;
    }

    fn noteCompactionAt(self: *Panels, now_ms: i64) void {
        self.compaction_until_ms = now_ms + compaction_indicator_ms;
    }

    pub fn resetSessionView(self: *Panels) void {
        for (self.rows.items) |row| {
            self.alloc.free(row.id);
            self.alloc.free(row.name);
        }
        self.rows.items.len = 0;
        self.last_err.items.len = 0;
        self.usage = .{};
        self.has_usage = false;
        self.cost_micents = 0;
        self.cum_tok = 0;
        self.turn_delta_tok = 0;
        self.turn_base_tok = 0;
        self.tot_in = 0;
        self.tot_out = 0;
        self.tot_cr = 0;
        self.tot_cw = 0;
        self.run_state = .idle;
        self.turns = 0;
        self.finishing_turn = false;
        self.compaction_until_ms = 0;
        self.endTurnProgress();
    }
    pub fn count(self: *const Panels) usize {
        return self.rows.items.len;
    }

    pub fn runningCount(self: *const Panels) usize {
        var ct: usize = 0;
        for (self.rows.items) |row| {
            if (row.state == .running) ct += 1;
        }
        return ct;
    }

    pub fn toolLabel(self: *const Panels) []const u8 {
        if (self.tool_label_len > 0) return self.tool_label_buf[0..self.tool_label_len];
        return "tool";
    }

    pub fn tool(self: *const Panels, idx: usize) ToolView {
        const row = self.rows.items[idx];
        return .{
            .id = row.id,
            .name = row.name,
            .state = row.state,
        };
    }

    pub fn append(self: *Panels, ev: core.providers.Event) EventError!void {
        switch (ev) {
            .text, .thinking => {
                // UXJ-12: a turn begins at its first delta; the context it
                // started from is the one the previous turn left (zero before
                // the first turn of a fresh session).
                if (self.run_state == .idle or isTerminal(self.run_state)) self.turn_base_tok = self.cum_tok;
                if (!isTerminal(self.run_state)) self.run_state = .streaming;
            },
            .tool_call => |tc| {
                if (self.run_state == .idle or isTerminal(self.run_state)) self.turn_base_tok = self.cum_tok;
                try self.upsertCall(tc);
                try self.setErr("");
                self.run_state = .tool;
                self.setToolLabel(tc.name, tc.args);
            },
            .tool_result => |tr| try self.applyResult(tr),
            .usage => |usage| {
                self.cost_micents +|= calcCost(self.cost, usage);
                self.cum_tok = usage.tot_tok;
                // UXJ-12: a completed turn's growth. Both orders occur — a
                // compat decoder emits the stop before the usage while the
                // loop's own bump of the turn counter comes after it — so the
                // delta is settled at the stop and again here when the turn is
                // already over.
                if (self.run_state == .done) self.turn_delta_tok = self.cum_tok -| self.turn_base_tok;
                self.tot_in +|= usage.in_tok;
                self.tot_out +|= usage.out_tok;
                self.tot_cr +|= usage.cache_read;
                self.tot_cw +|= usage.cache_write;
                self.usage = usage;
                self.has_usage = true;
            },
            .stop => |stop| {
                self.run_state = mapStop(stop.reason);
                if (stop.reason == .done or stop.reason == .max_out) {
                    self.turns += 1;
                    // UXJ-12: the turn is complete, so its growth is settled.
                    // A stream that reported its usage before this stop has it
                    // in `cum_tok` and the delta is ready here; one that
                    // reports it after settles it in the usage branch below,
                    // and until then the previous turn's delta stays on screen
                    // rather than blinking out and back.
                    if (self.cum_tok > self.turn_base_tok) self.turn_delta_tok = self.cum_tok -| self.turn_base_tok;
                }
            },
            .err => |msg| {
                try self.setErr(msg);
                self.run_state = .failed;
            },
        }
    }

    pub fn setPlan(self: *Panels, label: []const u8, widget: []const u8) !void {
        const next_label = try self.alloc.dupe(u8, label);
        errdefer self.alloc.free(next_label);
        const next_widget = try self.alloc.dupe(u8, widget);
        if (self.plan_label.len != 0) self.alloc.free(self.plan_label);
        if (self.plan_widget.len != 0) self.alloc.free(self.plan_widget);
        self.plan_label = next_label;
        self.plan_widget = next_widget;
    }

    pub const Goal = struct { head: []const u8 = "", text: []const u8 = "", tail: []const u8 = "" };

    pub fn setGoal(self: *Panels, goal: Goal) !void {
        const text = try std.mem.concat(self.alloc, u8, &.{ goal.head, goal.text, goal.tail });
        self.freeGoal();
        const at = goal.head.len + goal.text.len;
        self.goal = .{ .head = text[0..goal.head.len], .text = text[goal.head.len..at], .tail = text[at..] };
    }

    /// The three texts are one allocation that starts at `head`.
    fn freeGoal(self: *Panels) void {
        const len = self.goal.head.len + self.goal.text.len + self.goal.tail.len;
        self.alloc.free(self.goal.head.ptr[0..len]);
        self.goal = .{};
    }

    /// The steps of a plan and the row of the goal.
    pub fn planHeight(self: *const Panels, height: usize) usize {
        const steps = self.stepsHeight(height);
        if (self.goal.head.len == 0) return steps;
        // The chat keeps a row, whatever stands below it.
        const taken: usize = if (height >= 6) 4 else if (height >= 5) 3 else return steps;
        return steps + @intFromBool(height > taken + 1 + steps + 1);
    }

    fn stepsHeight(self: *const Panels, height: usize) usize {
        if (self.plan_widget.len == 0) return 0;
        const footer: usize = if (height >= 6) 2 else if (height >= 4) 1 else 0;
        const borders: usize = if (height >= 5) 2 else 0;
        const room = height -| (footer + borders + 1);
        return @min(@min(@min(1 + std.mem.count(u8, self.plan_widget, "\n"), 6), height / 3), room);
    }

    pub fn renderPlan(self: *const Panels, frm: *frame.Frame, rect: Rect) RenderError!void {
        const x_end = try rect.endX(frm);
        _ = try rect.endY(frm);
        const steps = if (self.goal.head.len != 0) rect.h -| 1 else rect.h;
        if (steps < rect.h) try self.renderGoal(frm, rect.x, x_end, rect.y + steps);
        var lines = std.mem.splitScalar(u8, self.plan_widget, '\n');
        for (0..steps) |row| {
            const line = lines.next() orelse break;
            var x = rect.x;
            try writePart(frm, rect.x, &x, x_end, rect.y + row, line, theme.get().style(.dim, .{}));
        }
    }

    ///  ▸ Goal  Make the tests green                             turn 4 · 12m
    fn renderGoal(self: *const Panels, frm: *frame.Frame, left: usize, x_end: usize, y: usize) RenderError!void {
        const quiet = theme.get().style(.dim, .{});
        const tail = std.unicode.utf8CountCodepoints(self.goal.tail) catch self.goal.tail.len;
        // A narrow terminal keeps what the goal is.
        const right = if (x_end - left >= self.goal.head.len + tail + 16) x_end - tail - 1 else x_end;
        var x = left + 1;
        try writePart(frm, left, &x, right, y, self.goal.head, .{ .fg = theme.get().accent, .bold = true });
        x += 2;
        const room = (right -| 2) -| x;
        const shown = try clipCols(self.goal.text, room);
        if (shown.len == self.goal.text.len) {
            try writePart(frm, left, &x, right, y, shown, .{});
        } else if (room > 1) {
            const cut = std.mem.trimEnd(u8, try clipCols(self.goal.text, room - 1), " ");
            try writePart(frm, left, &x, right, y, cut, .{});
            try writePart(frm, left, &x, right, y, "\u{2026}", .{});
        }
        if (right == x_end) return;
        x = right;
        try writePart(frm, left, &x, x_end, y, self.goal.tail, quiet);
    }

    /// Render the footer the way pi's `FooterComponent` does:
    ///   Line 1: dim(cwd, with the home dir as ~) (branch)
    ///   Line 2: dim(stats) … dim(model • thinking), the model right-aligned
    ///
    /// pz has no text selection model, so the footer does not advertise one: a
    /// hint the program cannot honour is a lie in the interface (KEY-09).
    pub fn renderFooter(self: *const Panels, frm: *frame.Frame, rect: Rect) RenderError!void {
        if (rect.w == 0 or rect.h == 0) return;

        _ = try rect.endY(frm);
        try rect.clear(frm);

        const dim_st = theme.get().style(.dim, .{});
        // P18: the owner's `pi-spark` package replaces the footer with one
        // line (`src/features/footer/index.ts:33-43`).
        if (self.spark_footer) {
            var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
            try self.renderSparkFooter(frm, rect, dim_st, self.sparkFacts(&cwd_buf));
            return;
        }
        // P-2: the path line has moved onto the editor's bottom rule, so the
        // footer carries the stats line alone.
        if (!self.path_on_border) {
            try self.renderPathLine(frm, rect, dim_st);
            if (rect.h < 2) return;
        }
        try self.renderStatsLine(frm, rect, dim_st);
    }

    /// P-2: the text the editor's bottom rule carries near its left end: the
    /// footer's path line, `cwd • branch • name`, in dim. It is the same text
    /// the path line shows, with `•` between the parts so it reads as one
    /// title on the rule.
    ///
    /// The rule carries it only when it fits (`borderTitleFits`); otherwise the
    /// footer keeps the path line as its own row, the layout pz had before.
    pub fn renderBorderTitle(self: *const Panels, frm: *frame.Frame, y: usize, w: usize, rule_fg: frame.Color) RenderError!void {
        const rule_st = frame.Style{ .fg = rule_fg };
        var x: usize = 0;
        while (x < w) : (x += 1) try frm.set(x, y, 0x2500, rule_st); // ─
        if (!self.borderTitleFits(w)) return;

        const dim_st = theme.get().style(.dim, .{});
        // `── ` then the title, then the rule again: the left end stays two
        // dashes long, like pi's titled borders.
        if (w < 4) return;
        try frm.set(2, y, ' ', rule_st);
        var tx: usize = 3;
        if (homeRelative(self.cwd, self.home)) |under_home| {
            tx += try frm.write(tx, y, "~", dim_st);
            tx += try frm.write(tx, y, under_home, dim_st);
        } else {
            tx += try frm.write(tx, y, self.cwd, dim_st);
        }
        if (self.branch.len > 0) {
            tx += try frm.write(tx, y, " \xe2\x80\xa2 ", dim_st); // " • "
            tx += try frm.write(tx, y, self.branch, dim_st);
        }
        if (self.session_name.len > 0) {
            tx += try frm.write(tx, y, " \xe2\x80\xa2 ", dim_st); // " • "
            tx += try frm.write(tx, y, self.session_name, dim_st);
        }
        if (tx < w) try frm.set(tx, y, ' ', rule_st);
    }

    /// The columns the path title of the editor's bottom rule takes:
    /// `cwd • branch • name`.
    pub fn borderTitleCols(self: *const Panels) usize {
        var cols = cpCountSlice(self.cwd);
        if (self.branch.len > 0) cols += 3 + cpCountSlice(self.branch);
        if (self.session_name.len > 0) cols += 3 + cpCountSlice(self.session_name);
        return cols;
    }

    /// True when the path title fits the editor's bottom rule at `w` columns:
    /// `── ` in front, a dash and the rule after, so the text needs four
    /// columns of room. The spark footer keeps its own layout, and a rule
    /// narrower than the text keeps the footer's path row (P-2).
    pub fn borderTitleFits(self: *const Panels, w: usize) bool {
        if (self.spark_footer) return false;
        // A run that knows no path has no title to draw; the footer keeps its
        // own path row then.
        if (self.borderTitleCols() == 0) return false;
        // `── ` in front and a space and a dash after, so the text needs five
        // columns of rule around it.
        return self.borderTitleCols() + 5 <= w;
    }

    /// P-6: the run named in full: the model, the cwd shortened the way the
    /// footer shortens it (`~/proj`), and the session - its name, or its short
    /// id when it has no name. Parts the run does not know are left out, so
    /// the line is never a row of dots. `/startup` prints it; the startup
    /// itself prints `runLineAlloc`, the same line without the model.
    pub fn headerInfoAlloc(self: *const Panels, alloc: std.mem.Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(alloc);
        var parts: u8 = 0;
        if (self.model.items.len > 0) try appendInfoPart(alloc, &out, &parts, self.model.items);
        try self.appendCwdPart(alloc, &out, &parts);
        try self.appendSessionPart(alloc, &out, &parts);
        return out.toOwnedSlice(alloc);
    }

    /// The startup's run line, under the crest or in the header when there
    /// is no crest: `headerInfoAlloc` without the model. The model changes
    /// with a keystroke (Ctrl+P) while the line is still on screen, and the
    /// status line already names it; a line that named it would be stale.
    pub fn runLineAlloc(self: *const Panels, alloc: std.mem.Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(alloc);
        var parts: u8 = 0;
        try self.appendCwdPart(alloc, &out, &parts);
        try self.appendSessionPart(alloc, &out, &parts);
        return out.toOwnedSlice(alloc);
    }

    fn appendSessionPart(self: *const Panels, alloc: std.mem.Allocator, out: *std.ArrayList(u8), parts: *u8) !void {
        if (self.session_name.len > 0) {
            try appendInfoPart(alloc, out, parts, self.session_name);
        } else if (self.session_id.len > 0) {
            try appendInfoPart(alloc, out, parts, shortSessionId(self.session_id));
        }
    }

    fn appendCwdPart(self: *const Panels, alloc: std.mem.Allocator, out: *std.ArrayList(u8), parts: *u8) !void {
        if (self.cwd.len == 0) return;
        if (homeRelative(self.cwd, self.home)) |under_home| {
            const short = try std.fmt.allocPrint(alloc, "~{s}", .{under_home});
            defer alloc.free(short);
            try appendInfoPart(alloc, out, parts, short);
        } else {
            try appendInfoPart(alloc, out, parts, self.cwd);
        }
    }

    /// The header uses a UUIDv7's random suffix or the user's short name.
    fn shortSessionId(id: []const u8) []const u8 {
        const sid = core.session.path.sessionIdOf(id);
        if (core.session.path.uuidShortId(sid)) |short| return short;
        const cut = std.mem.indexOfScalar(u8, sid, '-') orelse sid.len;
        return sid[0..@min(cut, 8)];
    }

    /// The footer's facts, the way the package's footer reads them.
    fn sparkFacts(self: *const Panels, cwd_buf: []u8) spark_footer.Facts {
        var cwd: []const u8 = self.cwd;
        if (homeRelative(self.cwd, self.home)) |under_home| {
            cwd = std.fmt.bufPrint(cwd_buf, "~{s}", .{under_home}) catch self.cwd;
        }
        return .{
            .cwd = cwd,
            .branch = self.branch,
            .session_name = self.session_name,
            .cost_micents = self.cost_micents,
            .context = self.sparkContext(),
        };
    }

    /// The context usage the footer shows (`formatContextUsage`,
    /// `src/utils/format.ts:19-25`).
    fn sparkContext(self: *const Panels) ?spark_footer.Context {
        if (self.ctx_limit == 0) return null;
        const ratio = @as(f64, @floatFromInt(self.cum_tok)) / @as(f64, @floatFromInt(self.ctx_limit));
        return .{
            .tokens = self.cum_tok,
            .window = self.ctx_limit,
            .percent = ratio * 100.0,
        };
    }

    /// The footer of the owner's `pi-spark` package: the session facts on the
    /// left, the cost and the context usage on the right, and the extension
    /// statuses below the line when the settings say so
    /// (`src/features/footer/index.ts:33-43`).
    fn renderSparkFooter(self: *const Panels, frm: *frame.Frame, rect: Rect, dim_st: frame.Style, facts: spark_footer.Facts) RenderError!void {
        var right_buf: [512]u8 = undefined;
        const right = spark_footer.rightText(&right_buf, facts);
        const x_end = try rect.endX(frm);
        const right_w = cpCountSlice(right);
        const name_w = cpCountSlice(facts.session_name);
        // The word that a session is private and the permission mode do not
        // give way to the stats.
        var words: [2][]const u8 = undefined;
        const marks = self.footerMarks(&words);
        var marks_w: usize = 0;
        for (marks) |word| marks_w += cpCountSlice(word) + comptime cpCountSlice(spark_footer.separator);
        marks_w -|= comptime cpCountSlice(spark_footer.separator);
        const min_left = @max(name_w, @intFromBool(facts.cwd.len != 0 or facts.branch.len != 0), marks_w);
        const left_w = if (right_w != 0 and min_left + 2 + right_w <= rect.w) rect.w - right_w - 2 else rect.w;
        const left_end = rect.x + left_w;
        // Keep the name together when possible. Spend the remaining space on
        // cwd and branch directly so a long path cannot exhaust a staging buffer.
        const sep = spark_footer.separator;
        const sep_w = comptime cpCountSlice(sep);
        const location_end = rect.x + if (name_w > 0) left_w -| (name_w + sep_w) else left_w;
        var x = rect.x;
        for (marks, 0..) |word, at| {
            if (at != 0) try writePart(frm, rect.x, &x, left_end, rect.y, sep, dim_st);
            try writePart(frm, rect.x, &x, left_end, rect.y, word, .{ .fg = theme.get().accent });
        }
        if (marks.len != 0) {
            if (facts.cwd.len != 0) try writePart(frm, rect.x, &x, @max(x, location_end), rect.y, sep, dim_st);
        }
        try writePart(frm, rect.x, &x, @max(x, location_end), rect.y, facts.cwd, dim_st);
        if (facts.branch.len > 0 and (x == rect.x or location_end -| x > sep_w)) {
            if (x > rect.x) try writePart(frm, rect.x, &x, location_end, rect.y, sep, dim_st);
            try writePart(frm, rect.x, &x, location_end, rect.y, facts.branch, dim_st);
        }
        if (name_w > 0) {
            if (x > rect.x) try writePart(frm, rect.x, &x, left_end, rect.y, sep, dim_st);
            try writePart(frm, rect.x, &x, left_end, rect.y, facts.session_name, dim_st);
        }
        const gap: usize = if (x == rect.x) 0 else 2;
        var rx = x_end - @min(right_w, (x_end - x) -| gap);
        try writePart(frm, rect.x, &rx, x_end, rect.y, right, dim_st);
        // The statuses below the line, when the settings say so.
        if (self.spark_status_below and rect.h >= 2) {
            var status_buf: [256]u8 = undefined;
            const statuses = spark_footer.statusesText(&status_buf, facts.statuses);
            if (statuses.len > 0) {
                var sx = rect.x;
                try writePart(frm, rect.x, &sx, x_end, rect.y + 1, statuses, dim_st);
            }
        }
    }

    /// Line 1: pi's `pwdLine`. The cwd with the home directory replaced by
    /// `~`, the git branch in parentheses, and the whole line cut to the
    /// terminal width with a trailing `...` (pi:
    /// `truncateToWidth(theme.fg("dim", pwd), width, ...)`).
    ///
    /// pi appends the session name to the same line — `<cwd> (<branch>) • <name>`
    /// — and the name keeps its columns: when the line does not fit, the cwd and
    /// the branch give up their room first, so a named session always shows it.
    fn renderPathLine(self: *const Panels, frm: *frame.Frame, rect: Rect, dim_st: frame.Style) RenderError!void {
        var head: []const u8 = self.cwd;
        var tail: []const u8 = "";
        if (homeRelative(self.cwd, self.home)) |under_home| {
            head = "~";
            tail = under_home;
        }
        const name = self.session_name;
        const cwd_cols = cpCountSlice(head) + cpCountSlice(tail);
        const branch_cols: usize = if (self.branch.len > 0) 3 + cpCountSlice(self.branch) else 0;
        // pi's separator and the name: " • <name>".
        const name_cols: usize = if (name.len > 0) 3 + cpCountSlice(name) else 0;
        const pwd_w = rect.w -| name_cols;
        const truncated = cwd_cols + branch_cols > pwd_w;
        const budget: usize = if (truncated) pwd_w -| 3 else pwd_w;

        const x_end = try rect.endX(frm);
        var left = budget;
        var x = rect.x;
        try writeCapped(frm, &x, x_end, rect.y, head, dim_st, &left);
        try writeCapped(frm, &x, x_end, rect.y, tail, dim_st, &left);
        if (self.branch.len > 0) {
            try writeCapped(frm, &x, x_end, rect.y, " (", dim_st, &left);
            try writeCapped(frm, &x, x_end, rect.y, self.branch, dim_st, &left);
            try writeCapped(frm, &x, x_end, rect.y, ")", dim_st, &left);
        }
        if (truncated) {
            // pi keeps the first `width - 3` columns of the line and puts the
            // ellipsis in the columns it reserved.
            try writePart(frm, rect.x, &x, x_end, rect.y, "...", dim_st);
        }
        if (name.len > 0) {
            try writePart(frm, rect.x, &x, x_end, rect.y, " \xe2\x80\xa2 ", dim_st); // " • "
            try writePart(frm, rect.x, &x, x_end, rect.y, name, dim_st);
        }
    }

    /// Line 2: pi's stats line. The stats sit on the left; the model name and
    /// thinking level are right-aligned, with at least two columns between
    /// them. When both cannot fit, pi truncates the stats to the width first
    /// and drops the model, and otherwise cuts the model to what is left.
    fn renderStatsLine(self: *const Panels, frm: *frame.Frame, rect: Rect, dim_st: frame.Style) RenderError!void {
        // P-2: the path line is on the editor's bottom rule, so the stats are
        // the footer's first row.
        const y = rect.y + @intFromBool(!self.path_on_border);
        const x_end = try rect.endX(frm);
        var buf: [256]u8 = undefined;
        var used: usize = 0;
        var words: [2][]const u8 = undefined;
        const marks = self.footerMarks(&words);
        var parts = FooterParts{};

        // pz's plan-mode label leads the line; pi has no such field.
        parts.pushMarks(marks, dim_st);
        if (self.plan_label.len != 0) {
            parts.push(self.plan_label, .{ .fg = theme.get().accent });
            parts.push("  ", dim_st);
        }
        self.statsParts(&parts, &buf, &used, dim_st, true);
        if (!self.pi_mode) {
            self.bgParts(&parts, &buf, &used, dim_st);
            self.turnParts(&parts, &buf, &used, dim_st);
        }

        // UXJ-16: Pi's own text keeps its columns, so when the row does not
        // hold both the meter and pi's stats-and-model layout, the meter is
        // what it gives up first ("the bar goes first"): the same line is
        // built again without it.
        const model_cols = self.modelCols();
        const keep_meter = parts.cols() <= rect.w and
            (model_cols == 0 or parts.cols() + 2 + model_cols <= rect.w);
        var bare_buf: [256]u8 = undefined;
        var bare_used: usize = 0;
        var bare = FooterParts{};
        if (!keep_meter) {
            bare.pushMarks(marks, dim_st);
            if (self.plan_label.len != 0) {
                bare.push(self.plan_label, .{ .fg = theme.get().accent });
                bare.push("  ", dim_st);
            }
            self.statsParts(&bare, &bare_buf, &bare_used, dim_st, false);
            if (!self.pi_mode) {
                self.bgParts(&bare, &bare_buf, &bare_used, dim_st);
                self.turnParts(&bare, &bare_buf, &bare_used, dim_st);
            }
        }
        const shown: *const FooterParts = if (keep_meter) &parts else &bare;

        var x = rect.x;
        if (shown.cols() > rect.w) {
            // pi truncates the stats line itself with a dim "...".
            var left = rect.w -| 3;
            for (shown.slice()) |part| {
                if (left == 0) break;
                try writeCapped(frm, &x, x_end, y, part.text, part.st, &left);
            }
            try writeCapped(frm, &x, x_end, y, "...", dim_st, &left);
            return;
        }
        for (shown.slice()) |part| {
            try writePart(frm, rect.x, &x, x_end, y, part.text, part.st);
        }

        // pi keeps two columns between the stats and the model.
        if (x_end <= x + 2) return;
        const avail = x_end - x - 2;
        var segs: [4]FooterSeg = undefined;
        var seg_buf: [256]u8 = undefined;
        var seg_used: usize = 0;
        var n = self.modelSegments(&segs, &seg_buf, &seg_used, dim_st, self.provider_count > 1);
        var total = segCols(segs[0..n]);
        if (total > avail and self.provider_count > 1) {
            // Too wide with the provider: pi falls back to the bare name.
            seg_used = 0;
            n = self.modelSegments(&segs, &seg_buf, &seg_used, dim_st, false);
            total = segCols(segs[0..n]);
        }
        if (total == 0) return;
        var rx = if (total <= avail) x_end - total else x_end - avail;
        for (segs[0..n]) |seg| {
            if (rx >= x_end) break;
            rx += try frm.write(rx, y, try clipCols(seg.text, x_end - rx), seg.st);
        }
    }

    /// The words that lead both footers: what the person has to be able to rely
    /// on, so they keep their place when the line is too long.
    fn footerMarks(self: *const Panels, buf: *[2][]const u8) []const []const u8 {
        var n: usize = 0;
        if (self.private) {
            buf[n] = "private";
            n += 1;
        }
        if (self.permission) |mode| {
            buf[n] = switch (mode) {
                inline else => |m| "mode: " ++ comptime core.permission.label(m),
            };
            n += 1;
        }
        return buf[0..n];
    }

    /// The stats pi prints, in its order: `↑in ↓out R<read> W<write>
    /// CH<hit>% $<cost>`, each only when it is not zero, then the context
    /// gauge.
    fn statsParts(
        self: *const Panels,
        parts: *FooterParts,
        buf: []u8,
        used: *usize,
        dim_st: frame.Style,
        with_meter: bool,
    ) void {
        if (self.has_usage) {
            if (self.tot_in > 0) parts.pushStat(fmtTokenPart(buf, used, "\xe2\x86\x91", self.tot_in), dim_st);
            if (self.tot_out > 0) parts.pushStat(fmtTokenPart(buf, used, "\xe2\x86\x93", self.tot_out), dim_st);
            if (self.tot_cr > 0) parts.pushStat(fmtTokenPart(buf, used, "R", self.tot_cr), dim_st);
            if (self.tot_cw > 0) parts.pushStat(fmtTokenPart(buf, used, "W", self.tot_cw), dim_st);
            if (cacheHitTenths(self.usage)) |tenths| {
                parts.pushStat(bufFmt(buf, used, "CH{d}.{d}%", .{ tenths / 10, tenths % 10 }), dim_st);
            }
            // pi prints the cost when there is one, and for a subscription
            // even at zero ("$0.000 (sub)").
            if (self.cost_micents > 0 or self.is_sub) {
                var cb: [24]u8 = undefined;
                const cost = fmtCost(&cb, self.cost_micents) catch "";
                if (self.is_sub) {
                    parts.pushStat(bufFmt(buf, used, "${s} (sub)", .{cost}), dim_st);
                } else {
                    parts.pushStat(bufFmt(buf, used, "${s}", .{cost}), dim_st);
                }
            }
        }
        self.contextPart(parts, buf, used, dim_st, with_meter);
    }

    /// pi's context gauge: the share of the window the last turn used, then
    /// the window itself.
    fn contextPart(
        self: *const Panels,
        parts: *FooterParts,
        buf: []u8,
        used: *usize,
        dim_st: frame.Style,
        with_meter: bool,
    ) void {
        const tenths = ratioTenths(self.cum_tok, self.ctx_limit);
        // pi colors the gauge past its thresholds only (footer.js: `> 90`
        // error, `> 70` warning); below them it is dim like the whole stats
        // line. UXJ-16 leaves those thresholds and pi's text alone: the meter
        // beside it carries the polish pass's three bands.
        const pct_st: frame.Style = if (tenths > 900)
            .{ .fg = theme.get().err }
        else if (tenths > 700)
            .{ .fg = theme.get().warn }
        else
            dim_st;
        // UXJ-16: the meter, immediately left of pi's own text.
        if (with_meter) {
            const meter = panelsMeterText(buf, used, tenths, self.meter_ascii);
            parts.pushStat(meter, panelsMeterStyle(tenths, dim_st));
        }
        const pct = bufFmt(buf, used, "{d}.{d}%", .{ tenths / 10, tenths % 10 });
        const window = formatTokens(buf, used, self.ctx_limit);
        const auto: []const u8 = if (self.auto_compact) " (auto)" else "";
        parts.pushStat(bufFmt(buf, used, "{s}/{s}{s}", .{ pct, window, auto }), pct_st);
        // UXJ-12: the tokens the last completed turn added to the context,
        // right of the gauge and in the same row. Nothing before a turn.
        if (self.turn_delta_tok > 0) {
            var dbuf: [24]u8 = undefined;
            var dused: usize = 0;
            const delta = formatTokens(&dbuf, &dused, self.turn_delta_tok);
            if (delta.len != 0) parts.pushStat(bufFmt(buf, used, "+{s}", .{delta}), dim_st);
        }
    }

    /// pz's background-job counter; pi has no such footer field.
    fn bgParts(self: *const Panels, parts: *FooterParts, buf: []u8, used: *usize, dim_st: frame.Style) void {
        if (self.bg_launched == 0) return;
        parts.pushStat(bufFmt(buf, used, "bg L{d} R{d} D{d}", .{
            self.bg_launched,
            self.bg_running,
            self.bg_done,
        }), dim_st);
        if (self.bg_running > 0) {
            // The glyph must live in the caller's buffer: a slice of a local
            // would dangle once this function returns.
            var sbuf: [4]u8 = undefined;
            const glyph = spinner.utf8(self.bg_spin, &sbuf);
            parts.push(" ", dim_st);
            parts.push(bufFmt(buf, used, "{s}", .{glyph}), dim_st);
        }
    }

    /// pz's turn counter; pi has no such footer field.
    fn turnParts(self: *const Panels, parts: *FooterParts, buf: []u8, used: *usize, dim_st: frame.Style) void {
        if (self.turns == 0 or self.finishing_turn) return;
        const word: []const u8 = if (self.turns == 1) "turn" else "turns";
        parts.pushStat(bufFmt(buf, used, "{d} {s}", .{ self.turns, word }), dim_st);
    }

    /// The columns the footer's right-hand side takes: what a frame needs to
    /// know before it decides whether the meter fits beside it (UXJ-16).
    fn modelCols(self: *const Panels) usize {
        var segs: [4]FooterSeg = undefined;
        var seg_buf: [256]u8 = undefined;
        var seg_used: usize = 0;
        const n = self.modelSegments(&segs, &seg_buf, &seg_used, .{}, self.provider_count > 1);
        return segCols(segs[0..n]);
    }

    /// pi's right-hand side: an optional `(provider) ` prefix (only when more
    /// than one provider is available), the model id, and the thinking level.
    fn modelSegments(        self: *const Panels,
        segs: *[4]FooterSeg,
        buf: []u8,
        used: *usize,
        dim_st: frame.Style,
        with_provider: bool,
    ) usize {
        const name = self.modelDisplayName();
        if (name.len == 0) return 0;
        var n: usize = 0;
        if (with_provider and self.provider.items.len > 0) {
            const prefix = bufFmt(buf, used, "({s}) ", .{self.provider.items});
            if (prefix.len > 0) {
                segs[n] = .{ .text = prefix, .st = dim_st };
                n += 1;
            }
        }
        segs[n] = .{ .text = name, .st = dim_st };
        n += 1;
        if (self.thinkingShown()) {
            const thinking = self.thinkingText();
            segs[n] = .{ .text = " \xe2\x80\xa2 ", .st = dim_st };
            segs[n + 1] = .{ .text = thinking, .st = dim_st };
            n += 2;
        }
        return n;
    }

    /// pi shows `state.model.id`: the id without pz's `provider/` prefix.
    fn modelDisplayName(self: *const Panels) []const u8 {
        const model = self.model.items;
        const provider = self.provider.items;
        if (provider.len > 0 and model.len > provider.len + 1 and
            std.mem.startsWith(u8, model, provider) and model[provider.len] == '/')
        {
            return model[provider.len + 1 ..];
        }
        return model;
    }

    fn setErr(self: *Panels, msg: []const u8) EventError!void {
        try ensureUtf8(msg);
        try self.last_err.resize(self.alloc, 0);
        try self.last_err.appendSlice(self.alloc, msg);
    }

    fn applyResult(self: *Panels, tr: core.providers.ToolResult) EventError!void {
        try ensureUtf8(tr.id);

        const st: ToolState = if (tr.is_err) .failed else .ok;
        if (self.findRow(tr.id)) |idx| {
            self.rows.items[idx].state = st;
            self.moveTail(idx);
        } else {
            _ = try self.pushRow(tr.id, "<unknown>", st);
        }

        if (tr.is_err) {
            try self.setErr(tr.output);
            self.run_state = .failed;
            return;
        }

        if (!isTerminal(self.run_state)) {
            self.run_state = if (self.runningCount() > 0) .tool else .streaming;
        }
    }

    fn setToolLabel(self: *Panels, name: []const u8, args: []const u8) void {
        const disp = tool_display.makeAlloc(self.alloc, name, args, self.tool_label_buf.len) catch {
            self.writeLabel(name);
            return;
        };
        defer self.alloc.free(disp);
        self.writeLabel(disp);
    }

    fn writeLabel(self: *Panels, s: []const u8) void {
        const max = self.tool_label_buf.len;
        const len = @min(s.len, max);
        @memcpy(self.tool_label_buf[0..len], s[0..len]);
        self.tool_label_len = @intCast(len);
    }

    fn upsertCall(self: *Panels, tc: core.providers.ToolCall) EventError!void {
        try ensureUtf8(tc.id);
        try ensureUtf8(tc.name);

        if (self.findRow(tc.id)) |idx| {
            const name = try self.alloc.dupe(u8, tc.name);
            self.alloc.free(self.rows.items[idx].name);
            self.rows.items[idx].name = name;
            self.rows.items[idx].state = .running;
            self.moveTail(idx);
            return;
        }

        _ = try self.pushRow(tc.id, tc.name, .running);
    }

    fn pushRow(self: *Panels, id: []const u8, name: []const u8, st: ToolState) EventError!usize {
        try ensureUtf8(id);
        try ensureUtf8(name);

        const id_copy = try self.alloc.dupe(u8, id);
        errdefer self.alloc.free(id_copy);

        const name_copy = try self.alloc.dupe(u8, name);
        errdefer self.alloc.free(name_copy);

        try self.rows.append(self.alloc, .{
            .id = id_copy,
            .name = name_copy,
            .state = st,
        });
        return self.rows.items.len - 1;
    }

    fn findRow(self: *const Panels, id: []const u8) ?usize {
        for (self.rows.items, 0..) |row, idx| {
            if (std.mem.eql(u8, row.id, id)) return idx;
        }
        return null;
    }

    fn moveTail(self: *Panels, idx: usize) void {
        const n = self.rows.items.len;
        if (idx + 1 >= n) return;

        const last = self.rows.items[idx];
        std.mem.copyForwards(ToolRow, self.rows.items[idx .. n - 1], self.rows.items[idx + 1 .. n]);
        self.rows.items[n - 1] = last;
    }
};

/// One styled run of footer text, with its display width.
const FooterPart = struct {
    text: []const u8 = "",
    st: frame.Style = .{},
    cols: usize = 0,
};

/// The stats line's left side, built before it is measured: pi decides where
/// the model goes from the width of the whole stats string.
const FooterParts = struct {
    items: [18]FooterPart = undefined,
    n: usize = 0,
    /// The parts that fit. The permission mode brings room of its own, so it
    /// pushes out nothing the line had before.
    room: usize = 16,

    /// Each word in the accent colour, with two columns after it.
    fn pushMarks(self: *FooterParts, words: []const []const u8, gap: frame.Style) void {
        for (words) |word| {
            if (!std.mem.eql(u8, word, "private")) self.room = self.items.len;
            self.push(word, .{ .fg = theme.get().accent });
            self.push("  ", gap);
        }
    }

    fn push(self: *FooterParts, text: []const u8, st: frame.Style) void {
        if (text.len == 0 or self.n >= self.room) return;
        self.items[self.n] = .{ .text = text, .st = st, .cols = cpCountSlice(text) };
        self.n += 1;
    }

    /// pi joins the stats with one space (`statsParts.join(" ")`).
    fn pushStat(self: *FooterParts, text: []const u8, st: frame.Style) void {
        if (text.len == 0) return;
        if (self.n != 0) self.push(" ", st);
        self.push(text, st);
    }

    fn slice(self: *const FooterParts) []const FooterPart {
        return self.items[0..self.n];
    }

    fn cols(self: *const FooterParts) usize {
        var total: usize = 0;
        for (self.slice()) |part| total += part.cols;
        return total;
    }
};

/// One styled run of the footer's right-hand side: the provider prefix, the
/// model id, and the thinking level.
const FooterSeg = struct {
    text: []const u8,
    st: frame.Style,
};

fn segCols(segs: []const FooterSeg) usize {
    var total: usize = 0;
    for (segs) |seg| total += cpCountSlice(seg.text);
    return total;
}

/// Format `fmt` into the footer's shared text buffer and return the slice.
/// An exhausted buffer yields "" so the caller drops that run.
fn bufFmt(buf: []u8, used: *usize, comptime fmt: []const u8, args: anytype) []const u8 {
    if (used.* >= buf.len) return "";
    const out = std.fmt.bufPrint(buf[used.*..], fmt, args) catch return "";
    used.* += out.len;
    return out;
}

/// pi's `formatTokens`: `500`, `1.2k`, `45k`, `1.5M`, `2M`. One function for
/// every token count the footer prints, the context window included.
fn formatTokens(buf: []u8, used: *usize, n: u64) []const u8 {
    if (n < 1000) return bufFmt(buf, used, "{d}", .{n});
    if (n < 10_000) {
        const tenths = (n + 50) / 100;
        return bufFmt(buf, used, "{d}.{d}k", .{ tenths / 10, tenths % 10 });
    }
    if (n < 1_000_000) return bufFmt(buf, used, "{d}k", .{(n + 500) / 1000});
    if (n < 10_000_000) {
        const tenths = (n + 50_000) / 100_000;
        return bufFmt(buf, used, "{d}.{d}M", .{ tenths / 10, tenths % 10 });
    }
    return bufFmt(buf, used, "{d}M", .{(n + 500_000) / 1_000_000});
}

/// A `<sigil><count>` stats run: `↑1.2k`, `R5`, `↓345`.
fn fmtTokenPart(buf: []u8, used: *usize, sigil: []const u8, n: u64) []const u8 {
    const start = used.*;
    if (bufFmt(buf, used, "{s}", .{sigil}).len == 0) return "";
    if (formatTokens(buf, used, n).len == 0) {
        used.* = start;
        return "";
    }
    return buf[start..used.*];
}

/// UXJ-16: the status row's context meter - ten cells the share of the window
/// fills, left of pi's own `%/window` text. The cells are rounded up, so any
/// use at all shows one; a window that is full (or over its window after a
/// compaction) shows ten.
///
/// The text is written into the caller's buffer, so a frame allocates
/// nothing for it, and it depends on the reading alone: a frame whose reading
/// did not cross a cell or a band rebuilds the same ten cells, which the
/// renderer's diff then leaves alone.
fn panelsMeterText(buf: []u8, used: *usize, tenths: u64, ascii: bool) []const u8 {
    const start = used.*;
    const cells: u64 = @min((tenths +| 99) / 100, meter_cells);
    var i: u64 = 0;
    if (ascii) {
        if (bufFmt(buf, used, "[", .{}).len == 0) return "";
    }
    while (i < meter_cells) : (i += 1) {
        const c: []const u8 = if (i < cells)
            (if (ascii) "#" else "\xe2\x96\xb0") // ▰
        else
            (if (ascii) "-" else "\xe2\x96\xb1"); // ▱
        if (bufFmt(buf, used, "{s}", .{c}).len == 0) {
            used.* = start;
            return "";
        }
    }
    if (ascii) {
        if (bufFmt(buf, used, "]", .{}).len == 0) {
            used.* = start;
            return "";
        }
    }
    return buf[start..used.*];
}

/// How many cells the meter has.
const meter_cells: u64 = 10;

/// UXJ-16: the meter's colour, by threshold - the stats line's own dim below
/// 50 %, the warning role from 50 % to 80 %, the error role above 80 %. Pi's
/// own text keeps its own thresholds (`> 90`, `> 70`) beside it.
fn panelsMeterStyle(tenths: u64, dim_st: frame.Style) frame.Style {
    if (tenths > 800) return .{ .fg = theme.get().err };
    if (tenths >= 500) return .{ .fg = theme.get().warn };
    return dim_st;
}

/// `numerator/denominator` as tenths of a percent, rounded the way pi's
/// `toFixed(1)` prints it.
fn ratioTenths(numerator: u64, denominator: u64) u64 {
    if (denominator == 0) return 0;
    const n: u128 = numerator;
    const d: u128 = denominator;
    return @intCast((n * 1000 + d / 2) / d);
}

/// pi's `CH<n>.<n>%`: the cache hit rate of the latest response, which is the
/// cache reads over the prompt that produced it. Null when there were no
/// cache reads or writes to report a rate for.
fn cacheHitTenths(usage: core.providers.Usage) ?u64 {
    if (usage.cache_read == 0 and usage.cache_write == 0) return null;
    const prompt = usage.in_tok +| usage.cache_read +| usage.cache_write;
    if (prompt == 0) return null;
    return ratioTenths(usage.cache_read, prompt);
}

/// P-6: append one part of the header's facts line, with the dim `·` between
/// the parts.
fn appendInfoPart(alloc: std.mem.Allocator, out: *std.ArrayList(u8), parts: *u8, text: []const u8) !void {
    if (parts.* > 0) try out.appendSlice(alloc, " \xc2\xb7 ");
    try out.appendSlice(alloc, text);
    parts.* += 1;
}

/// pi's `formatCwdForFooter`: a cwd inside the home directory comes back with
/// the home prefix replaced by `~` and the separator kept (`~/proj`). Null
/// when the cwd is not under home, which pi leaves alone.
///
/// The comparison is byte-for-byte: pi resolves both paths first, and pz's
/// cwd and home are already absolute and normalised.
fn homeRelative(cwd: []const u8, home: []const u8) ?[]const u8 {
    if (cwd.len == 0 or home.len == 0) return null;
    const root = std.mem.trimEnd(u8, home, "/\\");
    if (root.len == 0 or !std.mem.startsWith(u8, cwd, root)) return null;
    if (cwd.len == root.len) return "";
    const sep = cwd[root.len];
    if (sep != '/' and sep != '\\') return null;
    return cwd[root.len..];
}

/// Write `text` while the column budget lasts, shrinking the budget by what
/// was written. Used where a line has to be cut with an ellipsis.
fn writeCapped(
    frm: *frame.Frame,
    x: *usize,
    x_end: usize,
    y: usize,
    text: []const u8,
    st: frame.Style,
    left: *usize,
) Panels.RenderError!void {
    if (left.* == 0 or x.* >= x_end or text.len == 0) return;
    const fit = try clipCols(text, @min(left.*, x_end - x.*));
    const wrote = try frm.write(x.*, y, fit, st);
    x.* += wrote;
    left.* -= wrote;
}

/// Cost in micents (1/100000 $) from one usage event, priced by the model's own
/// `cost`.
///
/// pi's `calculateCost` prices a response from pi-ai's `model.cost`, which is
/// the `cost` block a models.json entry states (USD per million tokens, plus
/// the tiers above a prompt size), and a model whose `cost` is missing is not
/// priced at all: its usage carries no `cost` and pi's footer prints no `$`
/// field. There is no fallback price - the caller hands over pi's `cost` or
/// nothing.
fn calcCost(cost: ?core.providers.models_json.Cost, u: core.providers.Usage) u64 {
    const c = cost orelse return 0;
    // pi's cost tiers: the last tier whose threshold the prompt passes.
    const rates = c.ratesFor(u.in_tok);
    // pi: `tokens / 1e6 * usd_per_million`, summed over the four counters.
    // A micent is 1e-5 dollars, so the sum of `tokens * usd_per_million` is ten
    // times the micents.
    const dollars =
        @as(f64, @floatFromInt(u.in_tok)) * rates.input +
        @as(f64, @floatFromInt(u.out_tok)) * rates.output +
        @as(f64, @floatFromInt(u.cache_read)) * rates.cache_read +
        @as(f64, @floatFromInt(u.cache_write)) * rates.cache_write;
    const micents = dollars / 10.0;
    if (!(micents > 0)) return 0;
    const max_micents: f64 = @floatFromInt(std.math.maxInt(u64));
    if (micents >= max_micents) return std.math.maxInt(u64);
    return @intFromFloat(@round(micents));
}

/// A built-in model's price in pi's `cost` shape, for the footer.
///
/// The compiled-in table keeps cents per million tokens (opus: `in_cost =
/// 1500`); pi's `cost` is USD per million tokens (`input: 15`).
pub fn builtinCost(name: []const u8) ?core.providers.models_json.Cost {
    const m = core.providers.models.findModel(name) orelse return null;
    return .{ .rates = .{
        .input = @as(f64, @floatFromInt(m.in_cost)) / 100.0,
        .output = @as(f64, @floatFromInt(m.out_cost)) / 100.0,
        .cache_read = @as(f64, @floatFromInt(m.cache_read)) / 100.0,
        .cache_write = @as(f64, @floatFromInt(m.cache_write)) / 100.0,
    } };
}

/// Format micents as "N.NNN" (dollars with 3 decimal places).
pub fn fmtCost(buf: []u8, micents: u64) error{NoSpaceLeft}![]const u8 {
    const dollars = micents / 100_000;
    const frac = (micents % 100_000) / 100; // 3 decimal places
    return fmtBuf(buf, "{d}.{d:0>3}", .{ dollars, frac });
}

/// Format token count compactly: 500, 1.2k, 45k, 1.5M
fn fmtBuf(buf: []u8, comptime fmt: []const u8, args: anytype) error{NoSpaceLeft}![]const u8 {
    return std.fmt.bufPrint(buf, fmt, args) catch return error.NoSpaceLeft;
}

fn cpCountSlice(text: []const u8) usize {
    const wc = @import("wcwidth.zig");
    return wc.strwidth(text);
}

fn runStateText(st: RunState) []const u8 {
    return switch (st) {
        .idle => "idle",
        .streaming => "stream",
        .tool => "tool",
        .done => "done",
        .canceled => "canceled",
        .failed => "failed",
    };
}

fn runStateStyle(st: RunState) frame.Style {
    return switch (st) {
        .idle => theme.get().style(.dim, .{}),
        .streaming => .{
            .fg = theme.get().border_accent,
        },
        .tool => .{
            .fg = theme.get().warn,
            .bold = true,
        },
        .done => .{
            .fg = theme.get().success,
            .bold = true,
        },
        .canceled => theme.get().style(.muted, .{}),
        .failed => .{
            .fg = theme.get().err,
            .bold = true,
        },
    };
}

fn mapStop(reason: core.providers.StopReason) RunState {
    return switch (reason) {
        .done, .max_out => .done,
        .tool => .tool,
        .canceled => .canceled,
        .err => .failed,
    };
}

fn isTerminal(st: RunState) bool {
    return st == .done or st == .canceled or st == .failed;
}

const ensureUtf8 = frame.ensureUtf8;
const clipCols = frame.clipCols;

fn writePart(
    frm: *frame.Frame,
    left_edge: usize,
    x: *usize,
    x_end: usize,
    y: usize,
    text: []const u8,
    st: frame.Style,
) Panels.RenderError!void {
    if (x.* >= x_end or text.len == 0) return;
    const fit = try clipCols(text, x_end - x.*);
    x.* += try frm.writeFrom(left_edge, x.*, y, fit, st);
}


fn rowAscii(frm: *const frame.Frame, y: usize, out: []u8) ![]const u8 {
    std.debug.assert(out.len >= frm.w);
    var x: usize = 0;
    while (x < frm.w) : (x += 1) {
        const c = try frm.cell(x, y);
        try std.testing.expect(c.cp <= 0x7f);
        out[x] = @intCast(c.cp);
    }
    return out[0..frm.w];
}

fn trimRightSpaces(text: []const u8) []const u8 {
    var end = text.len;
    while (end > 0 and text[end - 1] == ' ') : (end -= 1) {}
    return text[0..end];
}

fn appendCp(out: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator, cp: u21) !void {
    if (cp == frame.Frame.wide_pad) return;
    var buf: [4]u8 = undefined;
    const n = try std.unicode.utf8Encode(cp, &buf);
    try out.appendSlice(alloc, buf[0..n]);
}

fn rowSegmentsAlloc(alloc: std.mem.Allocator, frm: *const frame.Frame, y: usize) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);

    var x: usize = 0;
    var first = true;
    while (x < frm.w) {
        const c = try frm.cell(x, y);
        if (c.cp == ' ' or c.cp == frame.Frame.wide_pad) {
            x += 1;
            continue;
        }

        if (!first) try out.appendSlice(alloc, " | ");
        first = false;
        try out.print(alloc, "@{d}:", .{x});

        while (x < frm.w) : (x += 1) {
            const cur = try frm.cell(x, y);
            if (cur.cp == ' ' or cur.cp == frame.Frame.wide_pad) break;
            try appendCp(&out, alloc, cur.cp);
        }
    }
    return out.toOwnedSlice(alloc);
}

fn footerSegmentsAlloc(alloc: std.mem.Allocator, frm: *const frame.Frame, rect: Rect) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);

    var y: usize = 0;
    while (y < rect.h) : (y += 1) {
        if (y > 0) try out.append(alloc, '\n');
        const segs = try rowSegmentsAlloc(alloc, frm, rect.y + y);
        defer alloc.free(segs);
        try out.print(alloc, "row{d} {s}", .{ y, trimRightSpaces(segs) });
    }
    return out.toOwnedSlice(alloc);
}

const expectSnapText = @import("../../test/helpers.zig").expectSnapText;

test "panels track tool lifecycle and state transitions" {
    var ps = try Panels.init(std.testing.allocator, "gpt-4.1", "prov-a");
    defer ps.deinit();

    try std.testing.expect(ps.state() == .idle);
    try std.testing.expectEqual(@as(usize, 0), ps.count());

    var snap: std.ArrayListUnmanaged(u8) = .empty;
    defer snap.deinit(std.testing.allocator);

    try ps.append(.{ .text = "hello" });
    try std.testing.expect(ps.state() == .streaming);
    try snap.print(std.testing.allocator, "after_text state={s}", .{@tagName(ps.state())});

    try ps.append(.{ .tool_call = .{
        .id = "call-1",
        .name = "read",
        .args = "{\"path\":\"a\"}",
    } });
    try std.testing.expect(ps.state() == .tool);
    try std.testing.expectEqual(@as(usize, 1), ps.count());
    try std.testing.expectEqual(@as(usize, 1), ps.runningCount());
    try std.testing.expect(ps.tool(0).state == .running);
    try snap.print(std.testing.allocator, "\nafter_call state={s} id={s} name={s} tool={s}", .{
        @tagName(ps.state()),
        ps.tool(0).id,
        ps.tool(0).name,
        @tagName(ps.tool(0).state),
    });

    try ps.append(.{ .tool_result = .{
        .id = "call-1",
        .output = "ok",
        .is_err = false,
    } });
    try std.testing.expect(ps.state() == .streaming);
    try std.testing.expectEqual(@as(usize, 0), ps.runningCount());
    try std.testing.expect(ps.tool(0).state == .ok);
    try snap.print(std.testing.allocator, "\nafter_result state={s} tool={s}", .{
        @tagName(ps.state()),
        @tagName(ps.tool(0).state),
    });

    try ps.append(.{ .stop = .{
        .reason = .done,
    } });
    try std.testing.expect(ps.state() == .done);
    try std.testing.expectEqual(@as(u32, 1), ps.turns);
    try snap.print(std.testing.allocator, "\nafter_stop state={s}", .{@tagName(ps.state())});
    try expectSnapText(
        @src(),
        "after_text state=streaming\nafter_call state=tool id=call-1 name=read tool=running\nafter_result state=streaming tool=ok\nafter_stop state=done",
        snap.items,
    );
}

test "panels render 2-line footer with cwd and model" {
    var ps = try Panels.initFull(std.testing.allocator, "gpt-4", "prov", "myproj", "main");
    defer ps.deinit();
    ps.ctx_limit = 200000;

    try ps.append(.{ .usage = .{
        .in_tok = 10,
        .out_tok = 20,
        .tot_tok = 182000,
    } });

    var frm = try frame.Frame.init(std.testing.allocator, 60, 2);
    defer frm.deinit(std.testing.allocator);

    try ps.renderFooter(&frm, .{ .x = 0, .y = 0, .w = 60, .h = 2 });
    const actual = try footerSegmentsAlloc(std.testing.allocator, &frm, .{ .x = 0, .y = 0, .w = 60, .h = 2 });
    defer std.testing.allocator.free(actual);
    try expectSnapText(
        @src(),
        "row0 @0:myproj | @7:(main)\nrow1 @0:↑10 | @4:↓20 | @8:▰▰▰▰▰▰▰▰▰▰ | @19:91.0%/200k | @55:gpt-4",
        actual,
    );

    // 91% context is past pi's error threshold (pi: `> 90` colors it error).
    var pct_col: usize = 59;
    while (pct_col > 0) : (pct_col -= 1) {
        const c = try frm.cell(pct_col, 1);
        if (c.cp == '%') break;
    }
    if (pct_col > 0) {
        const digit = try frm.cell(pct_col - 1, 1);
        try std.testing.expect(frame.Color.eql(digit.style.fg, theme.get().err));
    }
}

test "the footer does not advertise a text selection pz cannot honour" {
    var ps = try Panels.initFull(std.testing.allocator, "m", "p", "proj", "main");
    defer ps.deinit();

    var frm = try frame.Frame.init(std.testing.allocator, 60, 2);
    defer frm.deinit(std.testing.allocator);

    try ps.renderFooter(&frm, .{ .x = 0, .y = 0, .w = 60, .h = 2 });
    const actual = try footerSegmentsAlloc(std.testing.allocator, &frm, .{ .x = 0, .y = 0, .w = 60, .h = 2 });
    defer std.testing.allocator.free(actual);

    // pz has no text selection model, so the footer must not name one: a
    // hint the program cannot honour is a lie in the interface (KEY-09).
    try std.testing.expect(std.mem.indexOf(u8, actual, "shift+drag") == null);
    try std.testing.expect(std.mem.indexOf(u8, actual, "select") == null);
}

test "panels render footer cwd only no branch" {
    var ps = try Panels.initFull(std.testing.allocator, "m", "p", "proj", "");
    defer ps.deinit();

    var frm = try frame.Frame.init(std.testing.allocator, 40, 2);
    defer frm.deinit(std.testing.allocator);

    try ps.renderFooter(&frm, .{ .x = 0, .y = 0, .w = 40, .h = 2 });
    const actual = try footerSegmentsAlloc(std.testing.allocator, &frm, .{ .x = 0, .y = 0, .w = 40, .h = 2 });
    defer std.testing.allocator.free(actual);
    try expectSnapText(
        @src(),
        "row0 @0:proj\nrow1 @0:▱▱▱▱▱▱▱▱▱▱ | @11:0.0%/0 | @39:m",
        actual,
    );
}

test "panels footer truncates a long cwd with an ellipsis" {
    var ps = try Panels.initFull(std.testing.allocator, "m", "p", "/Users/anna/Work/really/long/project/path", "main");
    defer ps.deinit();

    var frm = try frame.Frame.init(std.testing.allocator, 24, 2);
    defer frm.deinit(std.testing.allocator);

    try ps.renderFooter(&frm, .{ .x = 0, .y = 0, .w = 24, .h = 2 });
    const actual = try footerSegmentsAlloc(std.testing.allocator, &frm, .{ .x = 0, .y = 0, .w = 24, .h = 2 });
    defer std.testing.allocator.free(actual);
    // pi keeps the head of the pwd line and marks the cut with "..."
    // (`truncateToWidth(..., width, "...")`); the branch goes with the tail.
    try expectSnapText(
        @src(),
        "row0 @0:/Users/anna/Work/real...\nrow1 @0:▱▱▱▱▱▱▱▱▱▱ | @11:0.0%/0 | @23:m",
        actual,
    );
}

test "same-folder UUID labels distinguish sessions started in the same millisecond" {
    try std.testing.expectEqualStrings("ff01cafe", Panels.shortSessionId("019ab398-1234-789a-8000-0000ff01cafe"));
    try std.testing.expectEqualStrings("22ef1234", Panels.shortSessionId("2026-11-24T09-30-12-123Z_019ab398-1234-789a-8000-000022ef1234"));
    try std.testing.expectEqualStrings("project", Panels.shortSessionId("project-alpha"));
    try std.testing.expectEqualStrings("17940532", Panels.shortSessionId("1794053212000000"));
}

test "panels footer appends the session name to the path line" {
    // UX-25: pi's path line is "<pwd> (<branch>) • <name>".
    var ps = try Panels.initFull(std.testing.allocator, "m", "p", "/work/demo", "main");
    defer ps.deinit();
    try ps.setSessionName("demo-name");

    var frm = try frame.Frame.init(std.testing.allocator, 40, 2);
    defer frm.deinit(std.testing.allocator);
    const rect: Rect = .{ .x = 0, .y = 0, .w = 40, .h = 2 };
    try ps.renderFooter(&frm, rect);

    try std.testing.expectEqual(@as(u21, '/'), (try frm.cell(0, 0)).cp);
    try std.testing.expectEqual(@as(u21, '('), (try frm.cell(11, 0)).cp); // " (main)"
    try std.testing.expectEqual(@as(u21, 0x2022), (try frm.cell(18, 0)).cp); // " • "
    try std.testing.expectEqual(@as(u21, 'd'), (try frm.cell(20, 0)).cp);
    try std.testing.expectEqual(@as(u21, 'e'), (try frm.cell(28, 0)).cp); // last byte of the name
    try std.testing.expectEqual(@as(u21, ' '), (try frm.cell(29, 0)).cp); // nothing follows

    // The name is the line's own state: clearing it takes it off again.
    try ps.setSessionName("");
    try ps.renderFooter(&frm, rect);
    try std.testing.expectEqual(@as(u21, ')'), (try frm.cell(16, 0)).cp);
    try std.testing.expectEqual(@as(u21, ' '), (try frm.cell(17, 0)).cp);
}

test "the footer keeps the session name when the cwd has to be cut" {
    // The cwd gives up its columns first: pi's "..." marks the cut and the
    // name still shows on a narrow terminal.
    var ps = try Panels.initFull(std.testing.allocator, "m", "p", "/Users/anna/Work/really/long/project/path", "main");
    defer ps.deinit();
    try ps.setSessionName("my-session");

    var frm = try frame.Frame.init(std.testing.allocator, 24, 2);
    defer frm.deinit(std.testing.allocator);
    const rect: Rect = .{ .x = 0, .y = 0, .w = 24, .h = 2 };
    try ps.renderFooter(&frm, rect);

    // 24 columns: 8 of the path, "...", " • ", then the 10-column name.
    try std.testing.expectEqual(@as(u21, 'a'), (try frm.cell(7, 0)).cp);
    try std.testing.expectEqual(@as(u21, '.'), (try frm.cell(8, 0)).cp);
    try std.testing.expectEqual(@as(u21, '.'), (try frm.cell(10, 0)).cp);
    try std.testing.expectEqual(@as(u21, 0x2022), (try frm.cell(12, 0)).cp);
    try std.testing.expectEqual(@as(u21, 'm'), (try frm.cell(14, 0)).cp);
    try std.testing.expectEqual(@as(u21, 'n'), (try frm.cell(23, 0)).cp);
}

test "panels footer shows initial 0.0%" {
    var ps = try Panels.initFull(std.testing.allocator, "claude", "anthropic", "~/proj", "");
    defer ps.deinit();
    ps.ctx_limit = 200000;

    var frm = try frame.Frame.init(std.testing.allocator, 60, 2);
    defer frm.deinit(std.testing.allocator);

    try ps.renderFooter(&frm, .{ .x = 0, .y = 0, .w = 60, .h = 2 });
    const actual = try footerSegmentsAlloc(std.testing.allocator, &frm, .{ .x = 0, .y = 0, .w = 60, .h = 2 });
    defer std.testing.allocator.free(actual);
    try expectSnapText(
        @src(),
        "row0 @0:~/proj\nrow1 @0:▱▱▱▱▱▱▱▱▱▱ | @11:0.0%/200k | @54:claude",
        actual,
    );
}

test "the footer words the thinking level the way pi does" {
    var ps = try Panels.initFull(std.testing.allocator, "stub-1", "stub", "", "");
    defer ps.deinit();
    ps.ctx_limit = 128000;

    var frm = try frame.Frame.init(std.testing.allocator, 60, 2);
    defer frm.deinit(std.testing.allocator);
    const rect: Rect = .{ .x = 0, .y = 0, .w = 60, .h = 2 };

    // pi: `off` reads "thinking off", every other level its own name.
    ps.setThinkingLevel("off");
    ps.setModelReasoning(true);
    try ps.renderFooter(&frm, rect);
    const off = try footerSegmentsAlloc(std.testing.allocator, &frm, rect);
    defer std.testing.allocator.free(off);
    try expectSnapText(@src(), "row0 \nrow1 @0:▱▱▱▱▱▱▱▱▱▱ | @11:0.0%/128k | @39:stub-1 | @46:• | @48:thinking | @57:off", off);

    ps.setThinkingLevel("low");
    ps.setModelReasoning(true);
    try ps.renderFooter(&frm, rect);
    const low = try footerSegmentsAlloc(std.testing.allocator, &frm, rect);
    defer std.testing.allocator.free(low);
    try expectSnapText(@src(), "row0 \nrow1 @0:▱▱▱▱▱▱▱▱▱▱ | @11:0.0%/128k | @48:stub-1 | @55:• | @57:low", low);

    // pi shows no level for a model that does not reason.
    ps.setThinkingLevel("off");
    ps.setModelReasoning(false);
    try ps.renderFooter(&frm, rect);
    const plain = try footerSegmentsAlloc(std.testing.allocator, &frm, rect);
    defer std.testing.allocator.free(plain);
    try expectSnapText(@src(), "row0 \nrow1 @0:▱▱▱▱▱▱▱▱▱▱ | @11:0.0%/128k | @54:stub-1", plain);
}

test "the footer at 120 and 80 columns is pi's, without pz-only fields" {
    var ps = try Panels.initFull(std.testing.allocator, "stub-1", "stub", "/home/u/work", "main");
    defer ps.deinit();
    ps.home = "/home/u";
    ps.ctx_limit = 200000;
    ps.pi_mode = true;
    ps.turns = 3; // a Pi-profile footer does not show pz's turn counter
    ps.setThinkingLevel("off");
    ps.setModelReasoning(true);
    // pi prices a model that states a cost; this stub stands in for one, so
    // the footer's `$` field is part of the layout under test.
    ps.cost = builtinCost("claude-sonnet-4-6");
    try ps.append(.{ .usage = .{
        .in_tok = 1200,
        .out_tok = 345,
        .tot_tok = 1545,
        .cache_read = 5500,
        .cache_write = 1200,
    } });

    var wide = try frame.Frame.init(std.testing.allocator, 120, 2);
    defer wide.deinit(std.testing.allocator);
    try ps.renderFooter(&wide, .{ .x = 0, .y = 0, .w = 120, .h = 2 });
    const wide_text = try footerSegmentsAlloc(std.testing.allocator, &wide, .{ .x = 0, .y = 0, .w = 120, .h = 2 });
    defer std.testing.allocator.free(wide_text);
    try expectSnapText(
        @src(),
        "row0 @0:~/work | @7:(main)\nrow1 @0:↑1.2k | @6:↓345 | @11:R5.5k | @17:W1.2k | @23:CH69.6% | @31:$0.014 | @38:▰▱▱▱▱▱▱▱▱▱ | @49:0.8%/200k | @99:stub-1 | @106:• | @108:thinking | @117:off",
        wide_text,
    );

    var narrow = try frame.Frame.init(std.testing.allocator, 80, 2);
    defer narrow.deinit(std.testing.allocator);
    try ps.renderFooter(&narrow, .{ .x = 0, .y = 0, .w = 80, .h = 2 });
    const narrow_text = try footerSegmentsAlloc(std.testing.allocator, &narrow, .{ .x = 0, .y = 0, .w = 80, .h = 2 });
    defer std.testing.allocator.free(narrow_text);
    try expectSnapText(
        @src(),
        "row0 @0:~/work | @7:(main)\nrow1 @0:↑1.2k | @6:↓345 | @11:R5.5k | @17:W1.2k | @23:CH69.6% | @31:$0.014 | @38:0.8%/200k | @59:stub-1 | @66:• | @68:thinking | @77:off",
        narrow_text,
    );
}

test "the footer takes the context window from the catalog, formatted like pi" {
    // pi's `formatTokens` is the one formatter for the window and the
    // counters (footer.js): 128000 is "128k", 1000000 is "1.0M".
    const cases = [_]struct { n: u64, want: []const u8 }{
        .{ .n = 0, .want = "0" },
        .{ .n = 999, .want = "999" },
        .{ .n = 1000, .want = "1.0k" },
        .{ .n = 1545, .want = "1.5k" },
        .{ .n = 45_000, .want = "45k" },
        .{ .n = 128_000, .want = "128k" },
        .{ .n = 1_000_000, .want = "1.0M" },
        .{ .n = 1_500_000, .want = "1.5M" },
    };
    for (cases) |c| {
        var cbuf: [24]u8 = undefined;
        var cused: usize = 0;
        try std.testing.expectEqualStrings(c.want, formatTokens(&cbuf, &cused, c.n));
    }

    var ps = try Panels.initFull(std.testing.allocator, "stub-1", "stub", "/home/u/work", "main");
    defer ps.deinit();
    ps.home = "/home/u";
    ps.pi_mode = true;
    ps.auto_compact = true;
    ps.setThinkingLevel("off");
    ps.setModelReasoning(true);
    // The profile's models.json `contextWindow`.
    ps.ctx_limit = 128_000;

    var frm = try frame.Frame.init(std.testing.allocator, 120, 2);
    defer frm.deinit(std.testing.allocator);
    try ps.renderFooter(&frm, .{ .x = 0, .y = 0, .w = 120, .h = 2 });
    const actual = try footerSegmentsAlloc(std.testing.allocator, &frm, .{ .x = 0, .y = 0, .w = 120, .h = 2 });
    defer std.testing.allocator.free(actual);
    try expectSnapText(
        @src(),
        "row0 @0:~/work | @7:(main)\nrow1 @0:▱▱▱▱▱▱▱▱▱▱ | @11:0.0%/128k | @21:(auto) | @99:stub-1 | @106:• | @108:thinking | @117:off",
        actual,
    );

    // pi renders a model its catalog does not name as `0.0%/0`; it invents no
    // window.
    ps.ctx_limit = 0;
    try ps.renderFooter(&frm, .{ .x = 0, .y = 0, .w = 120, .h = 2 });
    const unknown = try footerSegmentsAlloc(std.testing.allocator, &frm, .{ .x = 0, .y = 0, .w = 120, .h = 2 });
    defer std.testing.allocator.free(unknown);
    try expectSnapText(
        @src(),
        "row0 @0:~/work | @7:(main)\nrow1 @0:▱▱▱▱▱▱▱▱▱▱ | @11:0.0%/0 | @18:(auto) | @99:stub-1 | @106:• | @108:thinking | @117:off",
        unknown,
    );
}

test "panels footer uses pi style R/W cache labels" {    var ps = try Panels.initFull(std.testing.allocator, "claude-sonnet-4-6", "anthropic", "", "");
    defer ps.deinit();
    ps.ctx_limit = 200000;

    try ps.append(.{ .usage = .{
        .in_tok = 1200,
        .out_tok = 345,
        .tot_tok = 1545,
        .cache_read = 5500,
        .cache_write = 1200,
    } });

    var frm = try frame.Frame.init(std.testing.allocator, 90, 2);
    defer frm.deinit(std.testing.allocator);
    try ps.renderFooter(&frm, .{ .x = 0, .y = 0, .w = 90, .h = 2 });
    const actual = try footerSegmentsAlloc(std.testing.allocator, &frm, .{ .x = 0, .y = 0, .w = 90, .h = 2 });
    defer std.testing.allocator.free(actual);
    try expectSnapText(
        @src(),
        "row0 \nrow1 @0:↑1.2k | @6:↓345 | @11:R5.5k | @17:W1.2k | @23:CH69.6% | @31:$0.014 | @38:▰▱▱▱▱▱▱▱▱▱ | @49:0.8%/200k | @73:claude-sonnet-4-6",
        actual,
    );
}

test "panels footer accumulates token totals across usage events" {
    var ps = try Panels.initFull(std.testing.allocator, "claude-sonnet-4-6", "anthropic", "", "");
    defer ps.deinit();
    ps.ctx_limit = 200000;

    try ps.append(.{ .usage = .{
        .in_tok = 1500,
        .out_tok = 800,
        .tot_tok = 2300,
        .cache_read = 300,
        .cache_write = 100,
    } });
    try ps.append(.{ .usage = .{
        .in_tok = 500,
        .out_tok = 200,
        .tot_tok = 700,
        .cache_read = 700,
        .cache_write = 900,
    } });

    var frm = try frame.Frame.init(std.testing.allocator, 100, 2);
    defer frm.deinit(std.testing.allocator);
    try ps.renderFooter(&frm, .{ .x = 0, .y = 0, .w = 100, .h = 2 });
    const actual = try footerSegmentsAlloc(std.testing.allocator, &frm, .{ .x = 0, .y = 0, .w = 100, .h = 2 });
    defer std.testing.allocator.free(actual);
    try expectSnapText(
        @src(),
        "row0 \nrow1 @0:↑2.0k | @6:↓1.0k | @12:R1.0k | @18:W1.0k | @24:CH33.3% | @32:$0.025 | @39:▰▱▱▱▱▱▱▱▱▱ | @50:0.4%/200k | @83:claude-sonnet-4-6",
        actual,
    );
}

test "panels compaction indicator expires" {
    var ps = try Panels.initFull(std.testing.allocator, "m", "p", "", "");
    defer ps.deinit();

    const t0 = iog.unixMilli();
    try std.testing.expect(!ps.compactionActive(t0));

    ps.noteCompactionAt(t0);
    try std.testing.expect(ps.compactionActive(t0));
    try std.testing.expect(ps.compactionActive(t0 + Panels.compaction_indicator_ms - 1));
    try std.testing.expect(!ps.compactionActive(t0 + Panels.compaction_indicator_ms));
    try std.testing.expect(!ps.compactionActive(t0 + Panels.compaction_indicator_ms + 1));
}

fn firstSpinnerCp(frm: *const frame.Frame, y: usize) ?u21 {
    var x: usize = 0;
    while (x < frm.w) : (x += 1) {
        const c = frm.cell(x, y) catch return null;
        for (spinner.chars) |sp| {
            if (c.cp == sp) return c.cp;
        }
    }
    return null;
}

test "panels validate utf8 model and event fields" {
    const bad = [_]u8{0xff};
    try std.testing.expectError(error.InvalidUtf8, Panels.init(std.testing.allocator, bad[0..], "ok"));

    var ps = try Panels.init(std.testing.allocator, "ok", "prov");
    defer ps.deinit();

    try std.testing.expectError(error.InvalidUtf8, ps.append(.{ .tool_call = .{
        .id = bad[0..],
        .name = "read",
        .args = "{}",
    } }));
    try std.testing.expectError(error.InvalidUtf8, ps.setModel(bad[0..]));
    try std.testing.expectError(error.InvalidUtf8, ps.setProvider(bad[0..]));
}

test "panels footer does not fail the draw on a non-utf8 cwd" {
    const bad_cwd = "/tmp/\xff/proj";
    var ps = try Panels.initFull(std.testing.allocator, "m", "p", bad_cwd, "main");
    defer ps.deinit();

    var frm = try frame.Frame.init(std.testing.allocator, 60, 2);
    defer frm.deinit(std.testing.allocator);

    // The frame is the last resort: it clips at the last valid code point
    // rather than refusing to draw. The runtime sanitizes at ingest, so a
    // stray byte should not reach here at all, and when it does the draw
    // must still succeed and must not write the raw byte into a cell.
    try ps.renderFooter(&frm, .{ .x = 0, .y = 0, .w = 60, .h = 2 });
    for (frm.cells) |c| {
        try std.testing.expect(c.cp != 0xff);
    }
    const first = try frm.cell(0, 0);
    try std.testing.expectEqual(@as(u21, '/'), first.cp);
}

test "panels footer does not fail the draw on a non-utf8 branch" {
    const bad_branch = "feat/\xff";
    var ps = try Panels.initFull(std.testing.allocator, "m", "p", "proj", bad_branch);
    defer ps.deinit();

    var frm = try frame.Frame.init(std.testing.allocator, 60, 2);
    defer frm.deinit(std.testing.allocator);

    // As with the cwd: the draw succeeds and the valid prefix is what shows.
    try ps.renderFooter(&frm, .{ .x = 0, .y = 0, .w = 60, .h = 2 });
    for (frm.cells) |c| {
        try std.testing.expect(c.cp != 0xff);
    }
    const first = try frm.cell(0, 0);
    try std.testing.expectEqual(@as(u21, 'p'), first.cp);
}

test "panels render rejects out of bounds rect" {
    var ps = try Panels.init(std.testing.allocator, "gpt", "prov");
    defer ps.deinit();

    var frm = try frame.Frame.init(std.testing.allocator, 2, 2);
    defer frm.deinit(std.testing.allocator);

    try std.testing.expectError(error.OutOfBounds, ps.renderFooter(&frm, .{
        .x = 0,
        .y = 1,
        .w = 1,
        .h = 2,
    }));
}

test "calcCost opus pricing" {
    const u = core.providers.Usage{ .in_tok = 1_000_000, .out_tok = 1_000_000 };
    // opus: $15/MTok in + $75/MTok out = $90 = 9_000_000 micents
    const cost = calcCost(builtinCost("claude-opus-4-6"), u);
    try std.testing.expectEqual(@as(u64, 9_000_000), cost);
}

test "calcCost sonnet pricing" {
    const u = core.providers.Usage{ .in_tok = 1_000_000, .out_tok = 1_000_000 };
    // sonnet: $3/MTok in + $15/MTok out = $18 = 1_800_000 micents
    const cost = calcCost(builtinCost("claude-sonnet-4-6"), u);
    try std.testing.expectEqual(@as(u64, 1_800_000), cost);
}

test "calcCost includes cache_write" {
    const u = core.providers.Usage{ .in_tok = 0, .out_tok = 0, .cache_write = 1_000_000 };
    // sonnet cache_write: $3.75/MTok = 375_000 micents
    const cost = calcCost(builtinCost("claude-sonnet-4-6"), u);
    try std.testing.expectEqual(@as(u64, 375_000), cost);
}

test "fmtCost formats dollars" {
    var buf1: [16]u8 = undefined;
    // 4_600 micents = $0.046
    const r1 = try fmtCost(&buf1, 4_600);
    // 3_000_000 micents = $30.000
    var buf2: [16]u8 = undefined;
    const r2 = try fmtCost(&buf2, 3_000_000);
    const got = try std.mem.join(std.testing.allocator, "\n", &.{ r1, r2 });
    defer std.testing.allocator.free(got);
    try expectSnapText(@src(), "0.046\n30.000", got);
}

test "panels footer shows cost and sub" {
    var ps = try Panels.initFull(std.testing.allocator, "claude-opus-4-6", "anthropic", "~/proj", "main");
    defer ps.deinit();
    ps.ctx_limit = 200000;
    ps.is_sub = true;
    ps.cost = builtinCost("claude-opus-4-6");

    try ps.append(.{ .usage = .{ .in_tok = 1000, .out_tok = 200, .tot_tok = 1200 } });

    var frm = try frame.Frame.init(std.testing.allocator, 80, 2);
    defer frm.deinit(std.testing.allocator);
    try ps.renderFooter(&frm, .{ .x = 0, .y = 0, .w = 80, .h = 2 });
    const actual = try footerSegmentsAlloc(std.testing.allocator, &frm, .{ .x = 0, .y = 0, .w = 80, .h = 2 });
    defer std.testing.allocator.free(actual);
    try expectSnapText(
        @src(),
        "row0 @0:~/proj | @7:(main)\nrow1 @0:↑1.0k | @6:↓200 | @11:$0.030 | @18:(sub) | @24:▰▱▱▱▱▱▱▱▱▱ | @35:0.6%/200k | @65:claude-opus-4-6",
        actual,
    );
}

test "panels footer shows turn count" {
    var ps = try Panels.initFull(std.testing.allocator, "m", "p", "", "");
    defer ps.deinit();
    ps.turns = 5;
    ps.ctx_limit = 200000;

    var frm = try frame.Frame.init(std.testing.allocator, 40, 2);
    defer frm.deinit(std.testing.allocator);
    try ps.renderFooter(&frm, .{ .x = 0, .y = 0, .w = 40, .h = 2 });
    const actual = try footerSegmentsAlloc(std.testing.allocator, &frm, .{ .x = 0, .y = 0, .w = 40, .h = 2 });
    defer std.testing.allocator.free(actual);
    try expectSnapText(
        @src(),
        "row0 \nrow1 @0:▱▱▱▱▱▱▱▱▱▱ | @11:0.0%/200k | @21:5 | @23:turns | @39:m",
        actual,
    );
}

test "panels footer hides input mode and queue count and starts with arrows+counts" {
    var ps = try Panels.initFull(std.testing.allocator, "m", "p", "", "");
    defer ps.deinit();
    ps.setInputStatus(.queue, 3);
    try ps.append(.{ .usage = .{ .in_tok = 12, .out_tok = 3, .tot_tok = 15 } });

    var frm = try frame.Frame.init(std.testing.allocator, 60, 2);
    defer frm.deinit(std.testing.allocator);
    try ps.renderFooter(&frm, .{ .x = 0, .y = 0, .w = 60, .h = 2 });
    const first = try footerSegmentsAlloc(std.testing.allocator, &frm, .{ .x = 0, .y = 0, .w = 60, .h = 2 });
    defer std.testing.allocator.free(first);
    try expectSnapText(
        @src(),
        "row0 \nrow1 @0:↑12 | @4:↓3 | @7:▱▱▱▱▱▱▱▱▱▱ | @18:0.0%/0 | @59:m",
        first,
    );

    ps.setInputStatus(.steering, 0);
    try ps.renderFooter(&frm, .{ .x = 0, .y = 0, .w = 60, .h = 2 });
    const second = try footerSegmentsAlloc(std.testing.allocator, &frm, .{ .x = 0, .y = 0, .w = 60, .h = 2 });
    defer std.testing.allocator.free(second);
    try expectSnapText(
        @src(),
        "row0 \nrow1 @0:↑12 | @4:↓3 | @7:▱▱▱▱▱▱▱▱▱▱ | @18:0.0%/0 | @59:m",
        second,
    );
}

test "panels footer shows background job counts" {
    var ps = try Panels.initFull(std.testing.allocator, "m", "p", "", "");
    defer ps.deinit();
    ps.setBgStatus(3, 1, 2);
    ps.ctx_limit = 200000;

    var frm = try frame.Frame.init(std.testing.allocator, 50, 2);
    defer frm.deinit(std.testing.allocator);
    try ps.renderFooter(&frm, .{ .x = 0, .y = 0, .w = 50, .h = 2 });
    const actual = try footerSegmentsAlloc(std.testing.allocator, &frm, .{ .x = 0, .y = 0, .w = 50, .h = 2 });
    defer std.testing.allocator.free(actual);
    try expectSnapText(
        @src(),
        "row0 \nrow1 @0:▱▱▱▱▱▱▱▱▱▱ | @11:0.0%/200k | @21:bg | @24:L3 | @27:R1 | @30:D2 | @33:⠋ | @49:m",
        actual,
    );
}

test "panels footer animates background spinner while running" {
    var ps = try Panels.initFull(std.testing.allocator, "m", "p", "", "");
    defer ps.deinit();
    ps.setBgStatus(2, 1, 1);
    ps.ctx_limit = 200000;

    var frm = try frame.Frame.init(std.testing.allocator, 50, 2);
    defer frm.deinit(std.testing.allocator);
    try ps.renderFooter(&frm, .{ .x = 0, .y = 0, .w = 50, .h = 2 });
    const first = firstSpinnerCp(&frm, 1) orelse return error.TestUnexpectedResult;
    const before = try footerSegmentsAlloc(std.testing.allocator, &frm, .{ .x = 0, .y = 0, .w = 50, .h = 2 });
    defer std.testing.allocator.free(before);

    ps.tickBgSpinner();
    try ps.renderFooter(&frm, .{ .x = 0, .y = 0, .w = 50, .h = 2 });
    const second = firstSpinnerCp(&frm, 1) orelse return error.TestUnexpectedResult;
    const after = try footerSegmentsAlloc(std.testing.allocator, &frm, .{ .x = 0, .y = 0, .w = 50, .h = 2 });
    defer std.testing.allocator.free(after);
    const actual = try std.fmt.allocPrint(std.testing.allocator, "before {s}\nafter {s}", .{ before, after });
    defer std.testing.allocator.free(actual);
    try expectSnapText(
        @src(),
        "before row0 \nrow1 @0:▱▱▱▱▱▱▱▱▱▱ | @11:0.0%/200k | @21:bg | @24:L2 | @27:R1 | @30:D1 | @33:⠋ | @49:m\nafter row0 \nrow1 @0:▱▱▱▱▱▱▱▱▱▱ | @11:0.0%/200k | @21:bg | @24:L2 | @27:R1 | @30:D1 | @33:⠙ | @49:m",
        actual,
    );
    try std.testing.expect(first != second);
}

test "CACHE-8a the footer prices a turn from the model's own cost" {
    // CACHE-8: pi's `calculateCost` prices a response from pi-ai's
    // `model.cost` - the `cost` block of the model's models.json row, USD per
    // million tokens. The owner's row states
    // `{input: 0.6, output: 2.2, cacheRead: 0.11}`.
    var ps = try Panels.initFull(std.testing.allocator, "glm-5.3-flash", "hub", "", "");
    defer ps.deinit();
    ps.ctx_limit = 200_000;
    ps.cost = .{ .rates = .{ .input = 0.6, .output = 2.2, .cache_read = 0.11 } };

    try ps.append(.{ .usage = .{
        .in_tok = 1_000_000,
        .out_tok = 1_000_000,
        .tot_tok = 2_000_000,
        .cache_read = 1_000_000,
    } });
    // $0.6 + $2.2 + $0.11 = $2.91 = 291_000 micents.
    try std.testing.expectEqual(@as(u64, 291_000), ps.cost_micents);
}

test "CACHE-8a2 the model's cost tiers price a long prompt at the tier's rates" {
    // pi applies the last `cost.tiers` entry whose `inputTokensAbove` the
    // prompt passes.
    var ps = try Panels.initFull(std.testing.allocator, "glm-5.3-flash", "hub", "", "");
    defer ps.deinit();
    ps.ctx_limit = 200_000;
    const tiers = [_]core.providers.models_json.CostTier{
        .{ .input_tokens_above = 100_000, .rates = .{ .input = 1.2, .output = 2.2, .cache_read = 0.11 } },
    };
    ps.cost = .{ .rates = .{ .input = 0.6, .output = 2.2, .cache_read = 0.11 }, .tiers = &tiers };

    // Below the threshold: the base rates. 100k × $0.6/MTok = $0.06.
    try ps.append(.{ .usage = .{ .in_tok = 100_000, .out_tok = 0, .tot_tok = 100_000 } });
    try std.testing.expectEqual(@as(u64, 6_000), ps.cost_micents);
    // Above it: the tier's $1.2/MTok. 200k × $1.2/MTok = $0.24.
    try ps.append(.{ .usage = .{ .in_tok = 200_000, .out_tok = 0, .tot_tok = 200_000 } });
    try std.testing.expectEqual(@as(u64, 6_000 + 24_000), ps.cost_micents);
}

test "CACHE-8a3 a model with no known cost shows no $ field, as pi does" {
    var ps = try Panels.initFull(std.testing.allocator, "glm-5.3-flash", "hub", "", "");
    defer ps.deinit();
    ps.ctx_limit = 200_000;
    // No `cost` on the model: pi prices nothing, and its footer has no `$`
    // field. pz used to charge a hidden Sonnet price here.
    try ps.append(.{ .usage = .{ .in_tok = 1_000_000, .out_tok = 1_000_000, .tot_tok = 2_000_000 } });
    try std.testing.expectEqual(@as(u64, 0), ps.cost_micents);

    var frm = try frame.Frame.init(std.testing.allocator, 80, 2);
    defer frm.deinit(std.testing.allocator);
    const rect: Rect = .{ .x = 0, .y = 0, .w = 80, .h = 2 };
    try ps.renderFooter(&frm, rect);
    const actual = try footerSegmentsAlloc(std.testing.allocator, &frm, rect);
    defer std.testing.allocator.free(actual);
    try std.testing.expect(std.mem.indexOfScalar(u8, actual, '$') == null);
}

test "CACHE-8b the model name shows with one provider, the provider too when several" {
    var ps = try Panels.initFull(std.testing.allocator, "glm-5.3-flash", "hub", "", "");
    defer ps.deinit();
    ps.ctx_limit = 200_000;
    ps.setThinkingLevel("off");
    ps.setModelReasoning(false);

    var frm = try frame.Frame.init(std.testing.allocator, 80, 2);
    defer frm.deinit(std.testing.allocator);
    const rect: Rect = .{ .x = 0, .y = 0, .w = 80, .h = 2 };

    // One provider: pi shows the model id alone. (pz never set the count, so
    // this case only ever looked right by accident.)
    ps.provider_count = 1;
    try ps.renderFooter(&frm, rect);
    const alone = try footerSegmentsAlloc(std.testing.allocator, &frm, rect);
    defer std.testing.allocator.free(alone);
    try std.testing.expect(std.mem.indexOf(u8, alone, "glm-5.3-flash") != null);
    try std.testing.expect(std.mem.indexOf(u8, alone, "(hub)") == null);

    // Several: pi names the provider in parentheses.
    ps.provider_count = 3;
    try ps.renderFooter(&frm, rect);
    const several = try footerSegmentsAlloc(std.testing.allocator, &frm, rect);
    defer std.testing.allocator.free(several);
    // The snapshot splits styled runs, so the two pieces are matched apart and
    // the provider must come first.
    const prefix_at = std.mem.indexOf(u8, several, "(hub)") orelse return error.TestUnexpectedResult;
    const name_at = std.mem.indexOf(u8, several, "glm-5.3-flash") orelse return error.TestUnexpectedResult;
    try std.testing.expect(prefix_at < name_at);
}

test "CACHE-8c the hit rate and the arrow counters are the uncached input" {
    var ps = try Panels.initFull(std.testing.allocator, "glm-5.3-flash", "hub", "", "");
    defer ps.deinit();
    ps.ctx_limit = 200_000;
    ps.pi_mode = true; // pi's footer, without pz's own fields
    ps.setThinkingLevel("off");
    ps.setModelReasoning(false);

    // What CACHE-2 proves the native decoder produces for a vLLM usage chunk:
    // `prompt_tokens` 1000 with 900 cached is 100 uncached input + 900 read.
    try ps.append(.{ .usage = .{
        .in_tok = 100,
        .out_tok = 10,
        .tot_tok = 1010,
        .cache_read = 900,
    } });

    var frm = try frame.Frame.init(std.testing.allocator, 120, 2);
    defer frm.deinit(std.testing.allocator);
    const rect: Rect = .{ .x = 0, .y = 0, .w = 120, .h = 2 };
    try ps.renderFooter(&frm, rect);
    const actual = try footerSegmentsAlloc(std.testing.allocator, &frm, rect);
    defer std.testing.allocator.free(actual);
    // ↑in is the uncached prompt, not the whole one; R is the read; the hit
    // rate is read/(read+in) = 900/1000.
    try std.testing.expect(std.mem.indexOf(u8, actual, "\xe2\x86\x91100") != null);
    try std.testing.expect(std.mem.indexOf(u8, actual, "\xe2\x86\x9310") != null);
    try std.testing.expect(std.mem.indexOf(u8, actual, "R900") != null);
    try std.testing.expect(std.mem.indexOf(u8, actual, "CH90.0%") != null);
}

test "spark footer keeps the home-relative path in caller storage" {
    const a = std.testing.allocator;
    var panels = try Panels.initFull(a, "model", "provider", "/home/user/project", "main");
    defer panels.deinit();
    panels.home = "/home/user";
    try panels.setSessionName("session desk");
    var cwd: [64]u8 = undefined;
    const facts = panels.sparkFacts(&cwd);
    try std.testing.expect(facts.cwd.ptr == cwd[0..].ptr);
    try std.testing.expectEqualStrings("~/project", facts.cwd);
    try std.testing.expectEqualStrings("session desk", facts.session_name);
}

test "spark footer fit clips oversized stats inside an offset rectangle" {
    const a = std.testing.allocator;
    var panels = try Panels.init(a, "model", "provider");
    defer panels.deinit();
    panels.spark_footer = true;
    panels.cost_micents = 100_000;
    var frm = try frame.Frame.init(a, 12, 1);
    defer frm.deinit(a);
    _ = try frm.write(0, 0, "############", .{});
    try panels.renderFooter(&frm, .{ .x = 3, .y = 0, .w = 4, .h = 1 });
    var buf: [12]u8 = undefined;
    try std.testing.expectEqualStrings("###$1.0#####", try rowAscii(&frm, 0, &buf));
    try panels.renderFooter(&frm, .{ .x = 0, .y = 0, .w = 1, .h = 1 });
    try std.testing.expectEqual(@as(u21, '$'), (try frm.cell(0, 0)).cp);
    try panels.setSessionName("A\t界");
    try panels.renderFooter(&frm, .{ .x = 3, .y = 0, .w = 4, .h = 1 });
    try std.testing.expectEqualStrings("$##A   #####", try rowAscii(&frm, 0, &buf));
}

test "spark footer fit keeps named sessions visible for long paths and narrow frames" {
    const a = std.testing.allocator;
    const deep_path: [700]u8 = @splat('d');
    var panels = try Panels.initFull(a, "model", "provider", &deep_path, "main");
    defer panels.deinit();
    panels.spark_footer = true;
    panels.cost_micents = 100_000;
    try panels.setSessionName("desk");
    var frm = try frame.Frame.init(a, 30, 1);
    defer frm.deinit(a);
    try panels.renderFooter(&frm, .{ .x = 0, .y = 0, .w = 23, .h = 1 });
    const compact = try rowSegmentsAlloc(a, &frm, 0);
    defer a.free(compact);
    try std.testing.expectEqualStrings("@0:dddddddd | @9:· | @11:desk | @17:$1.000", compact);
    try panels.setSessionName("abcdefghijk");
    try panels.renderFooter(&frm, .{ .x = 0, .y = 0, .w = 3, .h = 1 });
    try std.testing.expectEqual(@as(u21, 'a'), (try frm.cell(0, 0)).cp);
    try std.testing.expectEqual(@as(u21, 'c'), (try frm.cell(2, 0)).cp);

    panels.cwd = "~/work";
    try panels.setSessionName("desk");
    try panels.renderFooter(&frm, .{ .x = 0, .y = 0, .w = 30, .h = 1 });
    const wide = try rowSegmentsAlloc(a, &frm, 0);
    defer a.free(wide);
    try std.testing.expectEqualStrings("@0:~/work | @7:· | @9:main | @14:· | @16:desk | @24:$1.000", wide);
}

test "TAGS both footers say that a session is private, also in a narrow frame" {
    const a = std.testing.allocator;
    const deep_path: [300]u8 = @splat('d');
    var panels = try Panels.initFull(a, "model", "provider", "~/work", "main");
    defer panels.deinit();
    panels.private = true;
    panels.spark_footer = true;
    panels.cost_micents = 100_000;
    try panels.setSessionName("desk");
    var frm = try frame.Frame.init(a, 40, 2);
    defer frm.deinit(a);
    try panels.renderFooter(&frm, .{ .x = 0, .y = 0, .w = 40, .h = 1 });
    const wide = try rowSegmentsAlloc(a, &frm, 0);
    defer a.free(wide);
    try std.testing.expectEqualStrings("@0:private | @8:\u{b7} | @10:~/work | @17:\u{b7} | @19:main | @24:\u{b7} | @26:desk | @34:$1.000", wide);
    panels.cwd = &deep_path;
    for ([_]bool{ true, false }) |spark| {
        panels.spark_footer = spark;
        for ([_]usize{ 40, 23, 12 }) |w| {
            try panels.renderFooter(&frm, .{ .x = 0, .y = 0, .w = w, .h = 2 });
            const top = try rowSegmentsAlloc(a, &frm, 0);
            defer a.free(top);
            const below = try rowSegmentsAlloc(a, &frm, 1);
            defer a.free(below);
            errdefer std.debug.print("{d}: {s} // {s}\n", .{ w, top, below });
            try std.testing.expect(std.mem.startsWith(u8, if (spark) top else below, "@0:private"));
        }
    }
}

test "PZZ-23 both footers name the permission mode, also in a narrow frame, and nothing without one" {
    const a = std.testing.allocator;
    const deep_path: [300]u8 = @splat('d');
    var panels = try Panels.initFull(a, "model", "provider", "~/work", "main");
    defer panels.deinit();
    panels.cost_micents = 100_000;
    panels.has_usage = true;
    panels.ctx_limit = 200_000;
    var frm = try frame.Frame.init(a, 60, 2);
    defer frm.deinit(a);
    const Case = struct { mode: ?core.permission.Mode, word: []const u8 };
    const cases = [_]Case{
        .{ .mode = null, .word = "" },
        .{ .mode = .ask, .word = "mode: ask" },
        .{ .mode = .accept_edits, .word = "mode: accept edits" },
        .{ .mode = .full, .word = "mode: full" },
    };
    for (cases) |case| {
        panels.permission = case.mode;
        for ([_]bool{ true, false }) |spark| for ([_]bool{ false, true }) |deep| for ([_]usize{ 60, 40, 24, 21 }) |w| {
            panels.spark_footer = spark;
            panels.cwd = if (deep) &deep_path else "~/work";
            try panels.renderFooter(&frm, .{ .x = 0, .y = 0, .w = w, .h = 2 });
            var text: [60]u8 = undefined;
            const row: usize = if (spark) 0 else 1;
            for (text[0..w], 0..) |*c, x| c.* = std.math.cast(u7, (try frm.cell(x, row)).cp) orelse '?';
            errdefer std.debug.print("{s} {d}: {s}\n", .{ case.word, w, text[0..w] });
            if (case.mode != null) {
                try std.testing.expect(std.mem.startsWith(u8, text[0..w], case.word));
                try std.testing.expectEqual(theme.get().accent, (try frm.cell(0, row)).style.fg);
            } else try std.testing.expect(std.mem.indexOf(u8, text[0..w], "mode:") == null);
        };
    }
    // A private session says both, the lock first.
    panels.private = true;
    panels.permission = .ask;
    panels.cwd = "~/work";
    panels.spark_footer = true;
    try panels.renderFooter(&frm, .{ .x = 0, .y = 0, .w = 60, .h = 1 });
    const both = try rowSegmentsAlloc(a, &frm, 0);
    defer a.free(both);
    try std.testing.expectEqualStrings("@0:private | @8:\u{b7} | @10:mode: | @16:ask | @20:\u{b7} | @22:~/work | @29:\u{b7} | @31:main | @38:$1.000 | @45:\u{b7} | @47:0/200K | @54:(0.0%)", both);
}

test "PZZ-23 the permission mode pushes nothing off a full stats line" {
    const a = std.testing.allocator;
    var panels = try Panels.initFull(a, "m", "p", "~", "");
    defer panels.deinit();
    panels.has_usage = true;
    panels.tot_in = 1000;
    panels.tot_out = 1000;
    panels.tot_cr = 1000;
    panels.tot_cw = 1000;
    panels.cost_micents = 100_000;
    panels.usage = .{ .in_tok = 10, .cache_read = 10 };
    panels.ctx_limit = 200_000;
    panels.cum_tok = 2000;
    panels.pi_mode = true;
    var frm = try frame.Frame.init(a, 160, 2);
    defer frm.deinit(a);
    var lines: [2][]u8 = undefined;
    var n: usize = 0;
    defer for (lines[0..n]) |line| a.free(line);
    for ([_]?core.permission.Mode{ null, .ask }) |mode| {
        panels.permission = mode;
        try panels.renderFooter(&frm, .{ .x = 0, .y = 0, .w = 160, .h = 2 });
        const text = try a.alloc(u8, 160 * 4);
        defer a.free(text);
        var len: usize = 0;
        for (0..160) |x| len += std.unicode.utf8Encode((try frm.cell(x, 1)).cp, text[len..]) catch 0;
        lines[n] = try a.dupe(u8, text[0..len]);
        n += 1;
    }
    const rest = lines[0][0..std.mem.indexOf(u8, lines[0], "      ").?];
    try std.testing.expect(rest.len > 40);
    const want = try std.mem.concat(a, u8, &.{ "mode: ask   ", rest });
    defer a.free(want);
    try std.testing.expectEqualStrings(want, lines[1][0..@min(want.len, lines[1].len)]);
}

test "spark footer fit owns combining marks on both footer rows" {
    const a = std.testing.allocator;
    var panels = try Panels.init(a, "model", "provider");
    defer panels.deinit();
    panels.spark_status_below = true;
    var frm = try frame.Frame.init(a, 8, 2);
    defer frm.deinit(a);
    for (0..2) |y| {
        _ = try frm.write(0, y, "界\u{301}", .{});
    }
    try panels.renderSparkFooter(&frm, .{ .x = 2, .y = 0, .w = 4, .h = 2 }, .{}, .{
        .session_name = "\u{308}e\u{302}", .statuses = &.{"\u{308}e\u{302}"},
    });
    for (0..2) |y| {
        const sentinel = try frm.cell(0, y);
        const label = try frm.cell(2, y);
        try std.testing.expectEqual(@as(u8, 1), sentinel.n_marks);
        try std.testing.expectEqual(@as(u21, 0x301), sentinel.marks[0]);
        try std.testing.expectEqual(@as(u21, 'e'), label.cp);
        try std.testing.expectEqual(@as(u8, 1), label.n_marks);
        try std.testing.expectEqual(@as(u21, 0x302), label.marks[0]);
        _ = try frm.writeFrom(2, 3, y, "\u{308}", .{});
        const continued = try frm.cell(2, y);
        try std.testing.expectEqual(@as(u8, 2), continued.n_marks);
        try std.testing.expectEqual(@as(u21, 0x308), continued.marks[1]);
    }
}
