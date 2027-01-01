//! Native fleet inspector for pi-subagents. Each row follows one run as
//! it detaches or finishes. The roster stores metadata and the inspector
//! asks for the selected task or output only when drawing detail.
const std = @import("std");
const wc = @import("wcwidth.zig");
const editor = @import("editor.zig");
const ui = @import("subagents_ui.zig");

const Frame = ui.Frame;
const Allocator = std.mem.Allocator;
const Span = ui.Span;
const Line = ui.Line;
const Key = editor.Key;

/// `REFRESH_MS` (`fleet.js:23`).
pub const refresh_ms: i64 = 750;

/// The package's three kinds of row that pz has (`fleet.js:109-269`).
pub const Kind = enum { background, foreground_active, foreground_recent };

pub const Item = struct {
    kind: Kind,
    run_id: []const u8,
    agent: []const u8,
    /// The line that names the task.
    title: []const u8 = "",
    /// How long it works, or worked.
    seconds: ?u64 = null,
    /// `running`, `queued`, `pending`, `complete`, `failed`, `stopped`, ….
    state: []const u8,

    fn shortId(self: Item) []const u8 {
        const prefix = "subagent-";
        return if (std.mem.startsWith(u8, self.run_id, prefix)) self.run_id[prefix.len..] else self.run_id;
    }
};

/// What an action answers (`{ text, isError }`, `fleet.js:261-266`).
pub const Notice = struct {
    text: []const u8,
    is_error: bool = false,
};

/// `steerMode` (`fleet.js:758`).
pub const SteerMode = enum {
    steer,
    follow_up,
    auto,

    pub fn label(self: SteerMode) []const u8 {
        return switch (self) {
            .steer => "steer",
            .follow_up => "follow_up",
            .auto => "auto",
        };
    }

    fn next(self: SteerMode) SteerMode {
        return switch (self) {
            .steer => .follow_up,
            .follow_up => .auto,
            .auto => .steer,
        };
    }
};

pub const Hooks = struct {
    context: *anyopaque,
    /// The fleet's rows, allocated from `a` (the fleet frees them at the next
    /// refresh).
    snapshot: *const fn (context: *anyopaque, a: Allocator) Allocator.Error![]const Item,
    detail: *const fn (context: *anyopaque, a: Allocator, item: Item, task: bool) Allocator.Error![]const []const u8,
    can_change_mode: bool = true,
    allow_stop: bool = true,
    allow_steer: bool = true,
    steer: *const fn (context: *anyopaque, a: Allocator, run_id: []const u8, message: []const u8, mode: SteerMode) Notice,
    stop: *const fn (context: *anyopaque, a: Allocator, run_id: []const u8) Notice,
    destroy: ?*const fn (context: *anyopaque) void = null,
};

pub const Close = enum { keep, close };

/// `isActionableAsyncState` (`fleet.js:258-260`).
fn actionable(state: []const u8) bool {
    return std.mem.eql(u8, state, "running") or std.mem.eql(u8, state, "replying") or std.mem.eql(u8, state, "finishing") or std.mem.eql(u8, state, "queued") or std.mem.eql(u8, state, "pending");
}

/// `statusGlyph` (`fleet.js:302-312`).
pub fn glyph(state: []const u8) Span {
    if (std.mem.eql(u8, state, "running") or std.mem.eql(u8, state, "replying") or std.mem.eql(u8, state, "finishing")) return .{ .text = "\u{25CF}", .style = ui.style(.accent) };
    if (std.mem.eql(u8, state, "queued") or std.mem.eql(u8, state, "pending")) return .{ .text = "\u{25E6}", .style = ui.style(.muted) };
    if (std.mem.eql(u8, state, "complete") or std.mem.eql(u8, state, "completed")) return .{ .text = "\u{2713}", .style = ui.style(.success) };
    if (std.mem.eql(u8, state, "stopping") or std.mem.eql(u8, state, "paused") or std.mem.eql(u8, state, "stopped") or std.mem.eql(u8, state, "detached")) return .{ .text = "\u{25A0}", .style = ui.style(.warning) };
    return .{ .text = "\u{2717}", .style = ui.style(.err) };
}

pub const Fleet = struct {
    alloc: Allocator,
    hooks: Hooks,
    snap_arena: std.heap.ArenaAllocator,
    items: []const Item = &.{},
    selected: usize = 0,
    detail_scroll: usize = 0,
    detail_follow: bool = true,
    detail_line_count: usize = 0,
    detail_viewport: usize = 8,
    body_h: usize = 8,
    too_small: bool = false,
    view: enum { split, detail, task } = .split,
    notice_arena: std.heap.ArenaAllocator,
    notice: ?Notice = null,
    /// `steerDraft`: non-null while the fleet takes a steer message.
    steer_draft: ?std.ArrayListUnmanaged(u8) = null,
    steer_mode: SteerMode = .steer,
    stop_confirming: bool = false,
    last_refresh_ms: i64 = 0,
    scratch: std.heap.ArenaAllocator,

    pub fn init(alloc: Allocator, hooks: Hooks) Allocator.Error!Fleet {
        var fleet = Fleet{
            .alloc = alloc,
            .hooks = hooks,
            .snap_arena = std.heap.ArenaAllocator.init(alloc),
            .notice_arena = std.heap.ArenaAllocator.init(alloc),
            .scratch = std.heap.ArenaAllocator.init(alloc),
        };
        try fleet.refresh();
        return fleet;
    }

    pub fn deinit(self: *Fleet) void {
        if (self.hooks.destroy) |destroy| destroy(self.hooks.context);
        if (self.steer_draft) |*draft| draft.deinit(self.alloc);
        self.snap_arena.deinit();
        self.notice_arena.deinit();
        self.scratch.deinit();
    }

    /// Compare IDs while both arenas are alive. If the new snapshot fails,
    /// the old selection and any pending action still belong together.
    pub fn refresh(self: *Fleet) Allocator.Error!void {
        var next = std.heap.ArenaAllocator.init(self.alloc);
        errdefer next.deinit();
        const items = try self.hooks.snapshot(self.hooks.context, next.allocator());
        const previous = if (self.selected < self.items.len) self.items[self.selected].run_id else null;
        var found: ?usize = null;
        if (previous) |id| {
            for (items, 0..) |item, index| {
                if (std.mem.eql(u8, item.run_id, id)) {
                    found = index;
                    break;
                }
            }
        }
        self.snap_arena.deinit();
        self.snap_arena = next;
        self.items = items;
        self.selected = found orelse @min(self.selected, items.len -| 1);
        if (found == null and previous != null) {
            self.resetSelection();
            self.view = .split;
        } else if (self.steer_draft != null and self.selectedAsyncAction() == .item and self.selectedSteer() == .reason) {
            self.notice = .{ .text = "Worker finishing. Esc cancels the unsent draft.", .is_error = true };
        } else if (self.selectedAsyncAction() == .reason and (self.steer_draft != null or self.stop_confirming)) {
            self.resetActionInput();
            self.notice = .{ .text = "Run ended. Pending action canceled.", .is_error = true };
        }
        self.last_refresh_ms = @import("iog").unixMilli();
    }

    /// The package's timer (`scheduleRefresh`, `fleet.js:785-801`). True when
    /// the box needs a redraw.
    pub fn tick(self: *Fleet, now_ms: i64) Allocator.Error!bool {
        if (now_ms - self.last_refresh_ms < refresh_ms) return false;
        try self.refresh();
        return true;
    }

    fn setNotice(self: *Fleet, notice: Notice) Allocator.Error!void {
        // The notice may point into the arena it replaces (an action's text).
        const text = try self.alloc.dupe(u8, notice.text);
        defer self.alloc.free(text);
        self.notice = null;
        _ = self.notice_arena.reset(.retain_capacity);
        self.notice = .{ .text = try self.notice_arena.allocator().dupe(u8, text), .is_error = notice.is_error };
        if (!notice.is_error or self.steer_draft == null) self.resetActionInput();
        self.detail_follow = false;
        self.detail_scroll = 0;
        try self.refresh();
    }

    fn resetActionInput(self: *Fleet) void {
        if (self.steer_draft) |*draft| draft.deinit(self.alloc);
        self.steer_draft = null;
        self.steer_mode = .steer;
        self.stop_confirming = false;
    }

    fn moveSelection(self: *Fleet, delta: isize) void {
        if (self.items.len == 0) return;
        const last: isize = @intCast(self.items.len - 1);
        const to = std.math.clamp(@as(isize, @intCast(self.selected)) + delta, 0, last);
        if (self.selected == to) return;
        self.selected = @intCast(to);
        self.resetSelection();
    }

    fn resetSelection(self: *Fleet) void {
        self.detail_follow = self.view != .task;
        self.detail_scroll = 0;
        self.notice = null;
        self.resetActionInput();
    }

    fn scrollDetail(self: *Fleet, delta: isize) void {
        const max_scroll: isize = @intCast(self.detail_line_count -| self.detail_viewport);
        const to = std.math.clamp(@as(isize, @intCast(self.detail_scroll)) + delta, 0, max_scroll);
        self.detail_scroll = @intCast(to);
        self.detail_follow = to >= max_scroll;
    }

    const Refusal = union(enum) { item: *const Item, reason: []const u8 };

    /// `selectedAsyncAction` (`fleet.js:873-884`).
    fn selectedAsyncAction(self: *const Fleet) Refusal {
        if (self.selected >= self.items.len) return .{ .reason = "No child is selected." };
        const item = &self.items[self.selected];
        if (item.kind != .background) return .{ .reason = "Fleet controls are available for current-session top-level async runs only." };
        if (!actionable(item.state)) return .{ .reason = "reason" };
        return .{ .item = item };
    }

    fn selectedSteer(self: *const Fleet) Refusal {
        const target = self.selectedAsyncAction();
        if (target == .item and std.mem.eql(u8, target.item.state, "finishing")) {
            return .{ .reason = "This worker is finishing and can no longer accept messages." };
        }
        return target;
    }

    fn notActionable(self: *Fleet, a: Allocator) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(a, "Selected child is {s}; controls require a running or queued async child.", .{self.items[self.selected].state});
    }

    fn refusalText(self: *Fleet, a: Allocator, refusal: Refusal) Allocator.Error![]const u8 {
        return switch (refusal) {
            .reason => |text| if (std.mem.eql(u8, text, "reason")) try self.notActionable(a) else text,
            .item => unreachable,
        };
    }

    fn fail(self: *Fleet, text: []const u8) Allocator.Error!void {
        try self.setNotice(.{ .text = text, .is_error = true });
    }

    /// `handleInput` (`fleet.js:978-1196`).
    pub fn handleKey(self: *Fleet, k: Key) Allocator.Error!Close {
        if (self.too_small) switch (k) {
            // A hidden draft still owns focus. Only cancellation may reach it.
            .esc, .ctrl_c => if (self.steer_draft == null) return .close,
            .char => |cp| return if (cp == 'q' and self.steer_draft == null) .close else .keep,
            else => return .keep,
        };
        _ = self.scratch.reset(.retain_capacity);
        const a = self.scratch.allocator();

        if (self.steer_draft != null) {
            switch (k) {
                .esc, .ctrl_c => {
                    self.notice = null;
                    self.resetActionInput();
                },
                .enter, .ctrl_j => {
                    const draft = std.mem.trim(u8, self.steer_draft.?.items, " \t\r\n");
                    if (draft.len == 0) {
                        try self.fail("Steer message cannot be empty.");
                        return .keep;
                    }
                    switch (self.selectedSteer()) {
                        .reason => |reason| try self.fail(try self.refusalText(a, .{ .reason = reason })),
                        .item => |item| {
                            // The synchronous hook borrows the message. Keep the only
                            // draft until it accepts the steer or the user cancels.
                            const result = self.hooks.steer(self.hooks.context, a, item.run_id, draft, self.steer_mode);
                            try self.setNotice(result);
                        },
                    }
                },
                .tab => {
                    if (self.hooks.can_change_mode) self.steer_mode = self.steer_mode.next();
                },
                .backspace => {
                    var draft = &self.steer_draft.?;
                    if (draft.items.len > 0) {
                        var len = draft.items.len - 1;
                        while (len > 0 and (draft.items[len] & 0xC0) == 0x80) len -= 1;
                        self.notice = null;
                        draft.shrinkRetainingCapacity(len);
                    }
                },
                .char => |cp| {
                    if (cp >= ' ' and cp != 0x7f) {
                        var buf: [4]u8 = undefined;
                        const n = std.unicode.utf8Encode(cp, &buf) catch return .keep;
                        try self.steer_draft.?.appendSlice(self.alloc, buf[0..n]);
                        self.notice = null;
                    }
                },
                else => {},
            }
            return .keep;
        }

        if (self.stop_confirming) {
            const yes = k == .enter or (k == .char and (k.char == 'y' or k.char == 'Y'));
            if (yes) {
                switch (self.selectedAsyncAction()) {
                    .reason => |reason| try self.fail(try self.refusalText(a, .{ .reason = reason })),
                    .item => |item| {
                        const run_id = try a.dupe(u8, item.run_id);
                        try self.setNotice(self.hooks.stop(self.hooks.context, a, run_id));
                    },
                }
                return .keep;
            }
            const no = k == .esc or k == .ctrl_c or k == .backspace or (k == .char and (k.char == 'n' or k.char == 'N'));
            if (no) self.resetActionInput();
            return .keep;
        }

        switch (k) {
            .esc, .ctrl_c => return .close,
            .up => self.moveSelection(-1),
            .down => self.moveSelection(1),
            .home => self.moveSelection(-@as(isize, @intCast(self.items.len))),
            .end => self.moveSelection(@intCast(self.items.len)),
            .page_up => self.scrollDetail(-@as(isize, @intCast(self.detail_viewport))),
            .page_down => self.scrollDetail(@intCast(self.detail_viewport)),
            .enter, .ctrl_o => self.toggleDetail(),
            .char => |cp| switch (cp) {
                'q' => return .close,
                'K' => self.scrollDetail(-1),
                'J' => self.scrollDetail(1),
                'k' => self.moveSelection(-1),
                'j' => self.moveSelection(1),
                'r', 'R' => try self.refresh(),
                'x', 'X', 'H' => self.toggleDetail(),
                'p' => if (self.selected < self.items.len) {
                    self.view = if (self.view == .task) .split else .task;
                    self.resetSelection();
                },
                's' => if (!self.hooks.allow_steer) try self.fail("Steering is blocked by policy.") else switch (self.selectedSteer()) {
                    .reason => |reason| try self.fail(try self.refusalText(a, .{ .reason = reason })),
                    .item => {
                        self.notice = null;
                        self.steer_draft = .empty;
                        self.detail_follow = false;
                        self.detail_scroll = 0;
                    },
                },
                'D' => if (!self.hooks.allow_stop) try self.fail("Stopping is blocked by policy.") else switch (self.selectedAsyncAction()) {
                    .reason => |reason| try self.fail(try self.refusalText(a, .{ .reason = reason })),
                    .item => {
                        self.notice = null;
                        self.stop_confirming = true;
                        self.detail_follow = false;
                        self.detail_scroll = 0;
                    },
                },
                else => {},
            },
            else => {},
        }
        return .keep;
    }

    fn toggleDetail(self: *Fleet) void {
        if (self.selected >= self.items.len) return;
        self.view = if (self.view == .detail) .split else .detail;
        self.resetSelection();
    }

    // -----------------------------------------------------------------------
    // Rendering
    // -----------------------------------------------------------------------

    fn fitted(frm: *Frame, x: usize, y: usize, width: usize, line: Line) !void {
        try ui.clearRow(frm, x, y, width);
        _ = try ui.paint(frm, x, y, x + width, line);
    }

    /// `rightAligned` (`fleet.js:729-733`).
    fn rightAligned(frm: *Frame, x: usize, y: usize, width: usize, left: Line, right: Line) !void {
        const right_w = ui.lineWidth(right);
        const left_w = width -| right_w -| 1;
        try ui.clearRow(frm, x, y, width);
        _ = try ui.paint(frm, x, y, x + left_w, left);
        const gap = @max(1, width -| left_w -| right_w);
        _ = try ui.paint(frm, x + left_w + gap, y, x + width, right);
    }

    /// `› ● scout #1  Survey the papers   1m10s`. The glyph shows the state, so
    /// the clock stands at the right; without one the state does.
    fn rosterLine(self: *const Fleet, a: Allocator, index: usize, width: usize) Allocator.Error![2]Line {
        const item = self.items[index];
        const sel = index == self.selected;
        const told = if (item.seconds) |s| try std.fmt.allocPrint(a, "{f}", .{ui.Duration{ .seconds = s }}) else item.state;
        var left: std.ArrayListUnmanaged(Span) = .empty;
        try left.append(a, if (sel) .{ .text = "\u{203A}", .style = ui.style(.accent) } else .{ .text = " " });
        try left.append(a, .{ .text = " " });
        try left.append(a, glyph(item.state));
        try left.append(a, .{ .text = " " });
        const room = width -| (5 + wc.strwidth(told));
        const full = item.title.len == 0 and width >= 34 and wc.strwidth(item.agent) + 3 + wc.strwidth(item.run_id) <= room;
        const suffix = if (full)
            try std.fmt.allocPrint(a, " \u{00B7} {s}", .{item.run_id})
        else
            try std.fmt.allocPrint(a, " #{s}", .{item.shortId()});
        const name = item.agent[0..ui.prefixFitting(item.agent, room -| wc.strwidth(suffix))];
        try left.append(a, .{ .text = name, .style = if (sel) ui.style(.bold) else .{} });
        try left.append(a, .{ .text = suffix, .style = ui.style(.dim) });
        const used = wc.strwidth(name) + wc.strwidth(suffix);
        if (item.title.len != 0 and used + 8 <= room) {
            const free = room - used - 2;
            const fits = wc.strwidth(item.title) <= free;
            const text = if (fits) item.title else std.mem.trimEnd(u8, item.title[0..ui.prefixFitting(item.title, free - 1)], " ");
            try left.append(a, .{ .text = "  " });
            try left.append(a, .{ .text = text, .style = ui.style(.text) });
            if (!fits) try left.append(a, .{ .text = "\u{2026}", .style = ui.style(.text) });
        }
        const right = try a.dupe(Span, &.{.{ .text = told, .style = ui.style(.dim) }});
        return .{ try left.toOwnedSlice(a), right };
    }

    fn detailStyle(line: []const u8) ui.Style {
        const bold_prefixes = [_][]const u8{ "Agent:", "Task:" };
        for (bold_prefixes) |prefix| {
            if (std.mem.startsWith(u8, line, prefix)) return ui.style(.bold);
        }
        const accent_prefixes = [_][]const u8{ "State:", "Live answer", "Answer" };
        for (accent_prefixes) |prefix| {
            if (std.mem.startsWith(u8, line, prefix)) return ui.style(.accent);
        }
        if (std.mem.startsWith(u8, line, "Error:")) return ui.style(.err);
        const muted_prefixes = [_][]const u8{ "Source:", "Elapsed:", "Took:", "Billed:", "Output:" };
        for (muted_prefixes) |prefix| {
            if (std.mem.startsWith(u8, line, prefix)) return ui.style(.muted);
        }
        if (std.mem.startsWith(u8, line, "Output warning:")) return ui.style(.warning);
        return .{};
    }

    /// `actionLines` (`fleet.js:923-944`).
    /// Keep the caret visible and the redraw proportional to the viewport,
    /// even after a large multiline paste. Only the preview is shortened.
    fn steerLine(a: Allocator, width: usize, mode: SteerMode, draft: []const u8) Allocator.Error![]const u8 {
        const label = try std.fmt.allocPrint(a, "Steer message ({s}): ", .{mode.label()});
        const room = width -| 1;
        if (draft.len <= 4 * room and label.len + wc.strwidth(draft) <= room and
            std.mem.indexOfAny(u8, draft, "\r\n\t") == null)
        {
            return std.mem.concat(a, u8, &.{ label, draft });
        }
        const prefix = if (room >= 16) "Steer: " else "";
        const clip = draft.len > 4 * room;
        var start = draft.len -| 4 * room;
        while (start < draft.len and draft[start] & 0xC0 == 0x80) start += 1;
        const text = try a.dupe(u8, draft[start..]);
        for (text) |*c| {
            if (c.* < ' ') c.* = ' ';
        }
        if (!clip and prefix.len + wc.strwidth(text) <= room) return std.mem.concat(a, u8, &.{ prefix, text });
        const limit = room -| prefix.len -| 1;
        var n: usize = 0;
        var pos = text.len;
        while (pos > 0) {
            var prev = pos - 1;
            while (prev > 0 and text[prev] & 0xC0 == 0x80) prev -= 1;
            const cp = std.unicode.utf8Decode(text[prev..pos]) catch 0xFFFD;
            n += wc.wcwidth(cp);
            if (n > limit) break;
            pos = prev;
        }
        return std.mem.concat(a, u8, &.{ prefix, "\u{2026}", text[pos..] });
    }

    const stop_prefix = "Confirm stop for async run ";
    const short_stop_prefix = "Stop #";

    fn actionLines(self: *const Fleet, a: Allocator, out: *std.ArrayListUnmanaged(Line), width: usize) Allocator.Error!void {
        if (self.steer_draft) |draft| {
            const head = try steerLine(a, width, self.steer_mode, draft.items);
            for (try ui.wrap(a, head, width)) |piece| try out.append(a, try a.dupe(Span, &.{.{ .text = piece, .style = ui.style(.accent) }}));
            if (out.items.len > 0) {
                // The caret is the last glyph of the last line of the draft.
                const last = out.items.len - 1;
                out.items[last] = try a.dupe(Span, &.{ out.items[last][0], .{ .text = "\u{258C}", .style = ui.style(.dim) } });
            }
            if (self.notice) |notice| {
                for (try ui.wrap(a, notice.text, width)) |piece| {
                    try out.append(a, try a.dupe(Span, &.{.{ .text = piece, .style = ui.style(.err) }}));
                }
                return;
            }
            const hint = if (self.hooks.can_change_mode)
                "Enter sends \u{00B7} Tab changes mode \u{00B7} Esc cancels \u{00B7} Backspace edits"
            else
                "Enter sends \u{00B7} Esc cancels \u{00B7} Backspace edits";
            for (try ui.wrap(a, hint, width)) |piece| {
                try out.append(a, try a.dupe(Span, &.{.{ .text = piece, .style = ui.style(.dim) }}));
            }
        } else if (self.stop_confirming) {
            const item = self.items[self.selected];
            const prompt = if (stop_prefix.len + wc.strwidth(item.run_id) + 1 <= width)
                try std.fmt.allocPrint(a, stop_prefix ++ "{s}?", .{item.run_id})
            else
                try std.fmt.allocPrint(a, short_stop_prefix ++ "{s}?", .{item.shortId()});
            try out.append(a, try a.dupe(Span, &.{.{ .text = prompt, .style = ui.style(.warning) }}));
            for (try ui.wrap(a, "Stop ends this run. Enter/Y confirms \u{00B7} N returns \u{00B7} Esc cancels", width)) |piece| {
                try out.append(a, try a.dupe(Span, &.{.{ .text = piece, .style = ui.style(.dim) }}));
            }
        } else if (self.notice) |notice| {
            for (try ui.wrap(a, notice.text, width)) |piece| {
                try out.append(a, try a.dupe(Span, &.{.{ .text = piece, .style = ui.style(if (notice.is_error) .err else .success) }}));
            }
        }
    }

    /// `detailLines` and `wrappedDetail` (`fleet.js:244-257`, `:1257-1301`).
    fn detailBody(self: *const Fleet, a: Allocator, width: usize) Allocator.Error![]const Line {
        var body: std.ArrayListUnmanaged(Line) = .empty;
        var actions: std.ArrayListUnmanaged(Line) = .empty;
        try self.actionLines(a, &actions, width);
        if (actions.items.len > 0) {
            try body.appendSlice(a, actions.items);
            try body.append(a, &.{});
        }
        if (self.selected >= self.items.len) {
            const lines = [_][]const u8{ "No current-session Fleet jobs.", "", "New jobs appear here automatically while this inspector remains open." };
            for (lines) |line| {
                for (try ui.wrap(a, line, width)) |piece| try body.append(a, try a.dupe(Span, &.{.{ .text = piece }}));
            }
            return try body.toOwnedSlice(a);
        }
        const lines = try self.hooks.detail(self.hooks.context, a, self.items[self.selected], self.view == .task);
        for (lines) |line| {
            const st = detailStyle(line);
            const pieces = try ui.wrap(a, line, width);
            if (pieces.len == 0) try body.append(a, &.{});
            for (pieces) |piece| try body.append(a, try a.dupe(Span, &.{.{ .text = piece, .style = st }}));
        }
        return try body.toOwnedSlice(a);
    }

    /// The box's size inside an `aw` x `ah` area: `width: "95%", minWidth: 60,
    /// maxHeight: "85%", margin: 1` (`fleet.js:1420`).
    pub fn boxWidth(aw: usize) usize {
        return @min(aw -| 2, @max(60, aw * 95 / 100));
    }

    pub fn bodyHeight(ah: usize) usize {
        return @max(2, (ah * 85 / 100) -| 6);
    }

    /// `render` (`fleet.js:1302-1351`), painted at the middle of `[ax, ay] x
    /// [aw, ah]`.
    pub fn render(self: *Fleet, frm: *Frame, ax: usize, ay: usize, aw: usize, ah: usize) !void {
        _ = self.scratch.reset(.retain_capacity);
        const a = self.scratch.allocator();
        const width = @min(boxWidth(aw), aw);
        self.too_small = width < 20 or ah < 10;
        if (self.too_small) {
            // A confirmation that disappeared on resize must be requested anew.
            self.stop_confirming = false;
            const hint = if (self.steer_draft != null) "Esc cancels draft" else "Esc closes fleet";
            if (ah != 0) _ = try ui.put(frm, ax, ay, ax + aw, hint, .{});
            return;
        }
        const inner = width - 2;
        self.body_h = @min(bodyHeight(ah), ah - 6);
        const narrow = width < 62;
        const roster_only = narrow and self.view == .split and self.items.len != 0 and self.steer_draft == null and !self.stop_confirming and self.notice == null;
        const split = !narrow and self.view == .split;
        const roster_w = if (split) @max(22, @min(46, (inner - 1) * 38 / 100)) else if (roster_only) inner else 0;
        const detail_w = inner - roster_w - @as(usize, @intFromBool(split));

        // A stop target must fit in full on the first visible detail row.
        if (self.stop_confirming and short_stop_prefix.len + wc.strwidth(self.items[self.selected].shortId()) + 1 > detail_w) {
            self.stop_confirming = false;
            self.notice = .{ .text = "Widen to stop.", .is_error = true };
        }
        const body: []const Line = if (roster_only) &.{} else try self.detailBody(a, detail_w);
        self.detail_viewport = @max(1, self.body_h);
        self.detail_line_count = body.len;
        const max_scroll = body.len -| self.detail_viewport;
        if (self.detail_follow) {
            self.detail_scroll = max_scroll;
        } else if (self.detail_scroll > max_scroll) {
            self.detail_scroll = max_scroll;
        }

        const total = self.body_h + 6;
        const x0 = ax + (aw -| width) / 2;
        const y0 = ay + (ah -| total) / 2;
        const border = ui.style(.border);
        const b_h = "\u{2500}";
        var y = y0;

        // ╭─…─╮
        try ui.clearRow(frm, x0, y, width);
        _ = try ui.put(frm, x0, y, x0 + width, "\u{256D}", border);
        _ = try ui.put(frm, x0 + width - 1, y, x0 + width, "\u{256E}", border);
        for (0..inner) |i| _ = try ui.put(frm, x0 + 1 + i, y, x0 + width, b_h, border);
        y += 1;

        // │ title … status │
        const selected: ?Item = if (self.selected < self.items.len) self.items[self.selected] else null;
        const title: Line = &.{
            .{ .text = " " },
            .{ .text = if (narrow) "Fleet" else "Subagent fleet inspector", .style = ui.style(.bold) },
            .{ .text = switch (self.view) {
                .task => " \u{00B7} Task",
                .detail => " \u{00B7} Detail",
                .split => if (narrow) "" else " \u{00B7} live controls",
            }, .style = ui.style(.dim) },
        };
        var status: std.ArrayListUnmanaged(Span) = .empty;
        if (selected) |item| {
            try status.append(a, glyph(item.state));
            try status.append(a, .{ .text = try std.fmt.allocPrint(a, " {s} \u{00B7} {s} ", .{ item.agent, item.state }) });
        } else {
            try status.append(a, .{ .text = "no children ", .style = ui.style(.dim) });
        }
        _ = try ui.put(frm, x0, y, x0 + width, "\u{2502}", border);
        if (ui.lineWidth(title) + ui.lineWidth(status.items) + 1 > inner) {
            status.clearRetainingCapacity();
            if (selected) |item| {
                try status.append(a, glyph(item.state));
                try status.append(a, .{ .text = try std.fmt.allocPrint(a, " {s} ", .{item.state}) });
            }
        }
        if (ui.lineWidth(title) + ui.lineWidth(status.items) + 1 <= inner) {
            try rightAligned(frm, x0 + 1, y, inner, title, status.items);
        } else try fitted(frm, x0 + 1, y, inner, title);
        _ = try ui.put(frm, x0 + width - 1, y, x0 + width, "\u{2502}", border);
        y += 1;

        // ├──┬──┤
        try self.divider(frm, x0, y, roster_w, detail_w, "\u{252C}");
        y += 1;

        // roster | detail
        const start = if (self.items.len > self.body_h) @min(self.selected -| (self.body_h - 1), self.items.len - self.body_h) else 0;
        for (0..self.body_h) |row| {
            _ = try ui.put(frm, x0, y, x0 + width, "\u{2502}", border);
            if (roster_w != 0) {
                if (self.items.len == 0) {
                    if (row == 0) try fitted(frm, x0 + 1, y, roster_w, &.{.{ .text = "No tracked children", .style = ui.style(.dim) }}) else try ui.clearRow(frm, x0 + 1, y, roster_w);
                } else if (start + row < self.items.len) {
                    const parts = try self.rosterLine(a, start + row, roster_w);
                    try rightAligned(frm, x0 + 1, y, roster_w, parts[0], parts[1]);
                } else {
                    try ui.clearRow(frm, x0 + 1, y, roster_w);
                }
            }
            if (split) _ = try ui.put(frm, x0 + 1 + roster_w, y, x0 + width, "\u{2502}", border);
            if (detail_w != 0) {
                const at = self.detail_scroll + row;
                const dx = x0 + width - detail_w - 1;
                if (at < body.len) try fitted(frm, dx, y, detail_w, body[at]) else try ui.clearRow(frm, dx, y, detail_w);
            }
            _ = try ui.put(frm, x0 + width - 1, y, x0 + width, "\u{2502}", border);
            y += 1;
        }

        // ├──┴──┤
        try self.divider(frm, x0, y, roster_w, detail_w, "\u{2534}");
        y += 1;

        // │ footer │
        const position = if (self.items.len > 0) try std.fmt.allocPrint(a, "{d}/{d}", .{ self.selected + 1, self.items.len }) else "0/0";
        const can_act = self.selectedAsyncAction() == .item;
        const can_steer = self.selectedSteer() == .item and self.hooks.allow_steer;
        const controls = if (can_steer and self.hooks.allow_stop)
            "  s steer  D stop"
        else if (can_act and self.hooks.allow_stop)
            "  D stop"
        else if (can_steer)
            "  s steer"
        else
            "";
        const verb = if (self.view == .detail) "back" else if (narrow and self.view == .split) "open" else "detail";
        const task = if (self.view == .task) "p back" else "p task";
        const footer = if (self.stop_confirming)
            " Esc cancel  Y stop"
        else if (self.steer_draft != null)
            if (inner >= 39) " Esc cancel  Enter send  Backspace edit" else " Esc   Enter send"
        else if (selected == null)
            if (inner >= 22) " Esc close   r refresh" else " Esc   r refresh"
        else blk: {
            const choices = [_][]const u8{
                try std.fmt.allocPrint(a, " {s}  Esc close  Enter {s}  {s}{s}  j/k agent  J/K scroll  r refresh", .{ position, verb, task, controls }),
                try std.fmt.allocPrint(a, " {s}  Esc close  Enter {s}  {s}{s}  j/k agent  J/K scroll", .{ position, verb, task, controls }),
                try std.fmt.allocPrint(a, " Esc  Enter {s}  {s}  j/k  {s}{s}", .{ verb, position, task, controls }),
                try std.fmt.allocPrint(a, " Esc  Enter {s}  {s}  j/k  {s}", .{ verb, position, task }),
                try std.fmt.allocPrint(a, " Esc  Enter {s}  {s}  j/k", .{ verb, position }),
                try std.fmt.allocPrint(a, " Esc  Enter {s}  {s}", .{ verb, position }),
                " Esc  Enter  j/k",
            };
            for (choices) |choice| if (choice.len <= inner) break :blk choice;
            break :blk " Esc";
        };
        _ = try ui.put(frm, x0, y, x0 + width, "\u{2502}", border);
        try fitted(frm, x0 + 1, y, inner, &.{.{ .text = footer, .style = ui.style(.dim) }});
        _ = try ui.put(frm, x0 + width - 1, y, x0 + width, "\u{2502}", border);
        y += 1;

        // ╰─…─╯
        try ui.clearRow(frm, x0, y, width);
        _ = try ui.put(frm, x0, y, x0 + width, "\u{2570}", border);
        _ = try ui.put(frm, x0 + width - 1, y, x0 + width, "\u{256F}", border);
        for (0..inner) |i| _ = try ui.put(frm, x0 + 1 + i, y, x0 + width, b_h, border);
    }

    fn divider(self: *const Fleet, frm: *Frame, x0: usize, y: usize, roster_w: usize, detail_w: usize, joint: []const u8) !void {
        _ = self;
        const border = ui.style(.border);
        const split = roster_w > 0 and detail_w > 0;
        const width = roster_w + detail_w + 2 + @as(usize, @intFromBool(split));
        try ui.clearRow(frm, x0, y, width);
        _ = try ui.put(frm, x0, y, x0 + width, "\u{251C}", border);
        for (0..width - 2) |i| {
            _ = try ui.put(frm, x0 + 1 + i, y, x0 + width, if (split and i == roster_w) joint else "\u{2500}", border);
        }
        _ = try ui.put(frm, x0 + width - 1, y, x0 + width, "\u{2524}", border);
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn frameRow(a: Allocator, frm: *const Frame, row: usize) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    var x: usize = 0;
    while (x < frm.w) : (x += 1) {
        const cell = try frm.cell(x, row);
        if (cell.cp == Frame.wide_pad) continue;
        var buf: [4]u8 = undefined;
        const n = try std.unicode.utf8Encode(cell.cp, &buf);
        try out.appendSlice(a, buf[0..n]);
    }
    return out.toOwnedSlice(a);
}

/// A fleet over fixed children, which records what the actions were asked.
const Probe = struct {
    items: []const Item,
    snapshots: usize = 0,
    steered: [64]u8 = undefined,
    steered_len: usize = 0,
    reject_steer: bool = false,
    steered_mode: SteerMode = .steer,
    stopped: bool = false,

    fn snapshot(context: *anyopaque, a: Allocator) Allocator.Error![]const Item {
        _ = a;
        const self: *Probe = @ptrCast(@alignCast(context));
        self.snapshots += 1;
        return self.items;
    }

    fn steer(context: *anyopaque, a: Allocator, run_id: []const u8, message: []const u8, mode: SteerMode) Notice {
        _ = a;
        const self: *Probe = @ptrCast(@alignCast(context));
        _ = run_id;
        if (self.reject_steer) return .{ .text = "Queue full", .is_error = true };
        @memcpy(self.steered[0..message.len], message);
        self.steered_len = message.len;
        self.steered_mode = mode;
        return .{ .text = "Steered subagent run 'subagent-2'." };
    }

    fn stop(context: *anyopaque, a: Allocator, run_id: []const u8) Notice {
        _ = a;
        _ = run_id;
        const self: *Probe = @ptrCast(@alignCast(context));
        self.stopped = true;
        return .{ .text = "Stopped subagent run 'subagent-2'." };
    }

    fn detail(_: *anyopaque, _: Allocator, item: Item, task: bool) Allocator.Error![]const []const u8 {
        if (task) return &.{"Task: inspect the source"};
        if (std.mem.eql(u8, item.run_id, "subagent-1")) return &.{ "Run: subagent-1", "Source: foreground", "State: running", "", "Transcript" };
        if (std.mem.eql(u8, item.run_id, "subagent-2")) return &.{ "Run: subagent-2", "State: running", "Mode: single", "Transcript tail:", "  working on it" };
        return &.{ "Run: subagent-3", "State: complete" };
    }

    fn hooks(self: *Probe) Hooks {
        return .{ .context = self, .snapshot = snapshot, .steer = steer, .stop = stop, .detail = detail };
    }
};

const three_items = [_]Item{
    .{ .kind = .foreground_active, .run_id = "subagent-1", .agent = "scout", .state = "running" },
    .{ .kind = .background, .run_id = "subagent-2", .agent = "worker", .state = "running" },
    .{ .kind = .background, .run_id = "subagent-3", .agent = "reviewer", .state = "complete" },
};

test "P20-A the fleet draws the package's box, roster, detail and key hints" {
    // `SubagentFleetComponent.render` (`fleet.js:1302-1351`).
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var probe = Probe{ .items = &three_items };
    var fleet = try Fleet.init(testing.allocator, probe.hooks());
    defer fleet.deinit();
    var frm = try Frame.init(testing.allocator, 100, 30);
    defer frm.deinit(testing.allocator);
    try fleet.render(&frm, 0, 0, 100, 30);
    // A wide terminal shows the whole row of hints, with the position.
    var wide = try Frame.init(testing.allocator, 160, 30);
    defer wide.deinit(testing.allocator);
    try fleet.render(&wide, 0, 0, 160, 30);
    const wide_footer = try frameRow(a, &wide, 25);
    try testing.expect(std.mem.indexOf(u8, wide_footer, "1/3  Esc close  Enter detail  p task  j/k agent  J/K scroll  r refresh") != null);
    try testing.expect(std.mem.indexOf(u8, wide_footer, "D stop") == null);

    // 95% of 100 columns; the body is 85% of the rows less six; the box sits
    // in the middle.
    const x0: usize = 2;
    const y0: usize = 2;
    try testing.expectEqual(@as(u21, 0x256D), (try frm.cell(x0, y0)).cp);
    try testing.expectEqual(@as(u21, 0x256E), (try frm.cell(x0 + 94, y0)).cp);
    try testing.expectEqual(@as(u21, 0x2570), (try frm.cell(x0, y0 + 24)).cp);
    try testing.expectEqual(@as(u21, 0x256F), (try frm.cell(x0 + 94, y0 + 24)).cp);
    // The roster is 38% of the inner width: 34 columns, then the detail's 58.
    try testing.expectEqual(@as(u21, 0x252C), (try frm.cell(x0 + 1 + 34, y0 + 2)).cp);
    try testing.expectEqual(@as(u21, 0x2534), (try frm.cell(x0 + 1 + 34, y0 + 22)).cp);
    const title = try frameRow(a, &frm, y0 + 1);
    try testing.expect(std.mem.indexOf(u8, title, "\u{2502} Subagent fleet inspector \u{00B7} live controls") != null);
    // The selected child's glyph, agent and state close the title row.
    try testing.expect(std.mem.indexOf(u8, title, "\u{25CF} scout \u{00B7} running \u{2502}") != null);
    // The roster: the cursor, the glyph, the agent, the id and the state.
    const first = try frameRow(a, &frm, y0 + 3);
    try testing.expect(std.mem.indexOf(u8, first, "\u{2502}\u{203A} \u{25CF} scout \u{00B7} subagent-1") != null);
    try testing.expect(std.mem.indexOf(u8, first, "running\u{2502}Run: subagent-1") != null);
    const third = try frameRow(a, &frm, y0 + 5);
    try testing.expect(std.mem.indexOf(u8, third, "\u{2502}  \u{2713} reviewer \u{00B7} subagent-3") != null);
    // The detail of the selected child.
    const detail_first = try frameRow(a, &frm, y0 + 3);
    try testing.expect(std.mem.indexOf(u8, detail_first, "\u{2502}Run: subagent-1") != null);
    // The footer is cut at the box, as the package cuts it.
    const footer = try frameRow(a, &frm, y0 + 23);
    try testing.expect(std.mem.indexOf(u8, footer, "Esc close  Enter detail  p task") != null);
}

test "P20-A the fleet moves its selection, scrolls and closes with the package's keys" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var probe = Probe{ .items = &three_items };
    var fleet = try Fleet.init(testing.allocator, probe.hooks());
    defer fleet.deinit();
    var frm = try Frame.init(testing.allocator, 100, 30);
    defer frm.deinit(testing.allocator);
    // j and the down arrow move; the ends hold; Home and End jump.
    try testing.expectEqual(Close.keep, try fleet.handleKey(.{ .char = 'j' }));
    try testing.expectEqual(@as(usize, 1), fleet.selected);
    _ = try fleet.handleKey(.down);
    _ = try fleet.handleKey(.down);
    try testing.expectEqual(@as(usize, 2), fleet.selected);
    _ = try fleet.handleKey(.home);
    try testing.expectEqual(@as(usize, 0), fleet.selected);
    _ = try fleet.handleKey(.end);
    try testing.expectEqual(@as(usize, 2), fleet.selected);
    _ = try fleet.handleKey(.{ .char = 'k' });
    try fleet.render(&frm, 0, 0, 100, 30);
    // The detail follows the selection.
    try testing.expect(std.mem.indexOf(u8, try frameRow(a, &frm, 5), "Run: subagent-2") != null);
    try testing.expect(std.mem.indexOf(u8, try frameRow(a, &frm, 3), "\u{25CF} worker \u{00B7} running") != null);
    // The package's close keys.
    try testing.expectEqual(Close.close, try fleet.handleKey(.esc));
    try testing.expectEqual(Close.close, try fleet.handleKey(.ctrl_c));
    try testing.expectEqual(Close.close, try fleet.handleKey(.{ .char = 'q' }));
    // `p` has no prompt audit to open.
    _ = try fleet.handleKey(.{ .char = 'p' });
    try fleet.render(&frm, 0, 0, 100, 30);
    try testing.expect(std.mem.indexOf(u8, try frameRow(a, &frm, 5), "Task: inspect the source") != null);
}

test "PZZ fleet scrolls detail with J K and page keys independently of j k selection" {
    var probe = Probe{ .items = three_items[1..] };
    var hooks = probe.hooks();
    hooks.detail = struct {
        fn detail(_: *anyopaque, a: Allocator, item: Item, _: bool) Allocator.Error![]const []const u8 {
            if (std.mem.eql(u8, item.run_id, "subagent-3")) return &.{"other job"};
            const lines = try a.alloc([]const u8, 22);
            @memset(lines, "working through the list");
            lines[0] = "first line";
            lines[1] = "second line";
            lines[20] = "penultimate line";
            lines[21] = "last line";
            return lines;
        }
    }.detail;
    var fleet = try Fleet.init(testing.allocator, hooks);
    defer fleet.deinit();
    var frm = try Frame.init(testing.allocator, 100, 24);
    defer frm.deinit(testing.allocator);
    // Fourteen detail rows fit. Selection follows the tail until a scroll
    // key moves up, and resumes following on a return to the bottom.
    const Step = struct { key: ?Key, job: usize, row: usize, text: []const u8 };
    const steps = [_]Step{
        .{ .key = null, .job = 0, .row = 18, .text = "last line" },
        .{ .key = .{ .char = 'K' }, .job = 0, .row = 18, .text = "penultimate line" },
        .{ .key = .page_up, .job = 0, .row = 5, .text = "first line" },
        .{ .key = .{ .char = 'J' }, .job = 0, .row = 5, .text = "second line" },
        .{ .key = .page_down, .job = 0, .row = 18, .text = "last line" },
        .{ .key = .{ .char = 'j' }, .job = 1, .row = 5, .text = "other job" },
        .{ .key = .{ .char = 'k' }, .job = 0, .row = 18, .text = "last line" },
    };
    for (steps) |step| {
        if (step.key) |key| _ = try fleet.handleKey(key);
        try fleet.render(&frm, 0, 0, 100, 24);
        try testing.expectEqual(step.job, fleet.selected);
        const row = try frameRow(testing.allocator, &frm, step.row);
        defer testing.allocator.free(row);
        try testing.expect(std.mem.indexOf(u8, row, step.text) != null);
    }
}

test "P20-A the fleet stops a background run only after the package's confirmation" {
    // `stopConfirming` (`fleet.js:935-939`, `:1104-1119`).
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var probe = Probe{ .items = &three_items };
    var fleet = try Fleet.init(testing.allocator, probe.hooks());
    defer fleet.deinit();
    var frm = try Frame.init(testing.allocator, 110, 30);
    defer frm.deinit(testing.allocator);

    // A foreground run has no fleet controls.
    _ = try fleet.handleKey(.{ .char = 'D' });
    try testing.expect(!fleet.stop_confirming);
    try fleet.render(&frm, 0, 0, 110, 30);
    try testing.expect(std.mem.indexOf(u8, try frameRow(a, &frm, 5), "Fleet controls are available for current-session") != null);

    _ = try fleet.handleKey(.down);
    _ = try fleet.handleKey(.{ .char = 'D' });
    try testing.expect(fleet.stop_confirming);
    try fleet.render(&frm, 0, 0, 110, 30);
    var all: std.ArrayListUnmanaged(u8) = .empty;
    for (0..30) |row| try all.appendSlice(a, try frameRow(a, &frm, row));
    try testing.expect(std.mem.indexOf(u8, all.items, "Confirm stop for async run subagent-2?") != null);
    try testing.expect(std.mem.indexOf(u8, all.items, "Stop ends this run. Enter/Y") != null);
    // N returns without stopping.
    _ = try fleet.handleKey(.{ .char = 'n' });
    try testing.expect(!fleet.stop_confirming);
    try testing.expect(!probe.stopped);
    // Y confirms; the notice is the action's.
    _ = try fleet.handleKey(.{ .char = 'D' });
    _ = try fleet.handleKey(.{ .char = 'y' });
    try testing.expect(probe.stopped);
    try fleet.render(&frm, 0, 0, 110, 30);
    all.clearRetainingCapacity();
    for (0..30) |row| try all.appendSlice(a, try frameRow(a, &frm, row));
    try testing.expect(std.mem.indexOf(u8, all.items, "Stopped subagent run 'subagent-2'.") != null);

    // A finished run has no controls either.
    _ = try fleet.handleKey(.down);
    _ = try fleet.handleKey(.{ .char = 'D' });
    try fleet.render(&frm, 0, 0, 110, 30);
    all.clearRetainingCapacity();
    for (0..30) |row| try all.appendSlice(a, try frameRow(a, &frm, row));
    try testing.expect(std.mem.indexOf(u8, all.items, "Selected child is complete; controls require a running or") != null);
}

test "P20-A the fleet takes a steer message, changes its mode with tab and sends it" {
    // `steerDraft` (`fleet.js:926-934`, `:1067-1103`).
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var probe = Probe{ .items = &three_items };
    var fleet = try Fleet.init(testing.allocator, probe.hooks());
    defer fleet.deinit();
    var frm = try Frame.init(testing.allocator, 110, 30);
    defer frm.deinit(testing.allocator);
    _ = try fleet.handleKey(.down);
    _ = try fleet.handleKey(.{ .char = 's' });
    for ("hello") |c| _ = try fleet.handleKey(.{ .char = c });
    _ = try fleet.handleKey(.backspace);
    _ = try fleet.handleKey(.tab);
    try fleet.render(&frm, 0, 0, 110, 30);
    var all: std.ArrayListUnmanaged(u8) = .empty;
    for (0..30) |row| try all.appendSlice(a, try frameRow(a, &frm, row));
    try testing.expect(std.mem.indexOf(u8, all.items, "Steer message (follow_up): hell\u{258C}") != null);
    try testing.expect(std.mem.indexOf(u8, all.items, "Enter sends \u{00B7} Tab changes mode \u{00B7} Esc cancels \u{00B7} Backspace edits") != null);
    _ = try fleet.handleKey(.enter);
    try testing.expectEqualStrings("hell", probe.steered[0..probe.steered_len]);
    try testing.expectEqual(SteerMode.follow_up, probe.steered_mode);
    try testing.expect(fleet.steer_draft == null);
    // An empty message is refused with the package's text, and Esc cancels.
    _ = try fleet.handleKey(.{ .char = 's' });
    _ = try fleet.handleKey(.enter);
    try testing.expectEqualStrings("Steer message cannot be empty.", fleet.notice.?.text);
    try testing.expect(fleet.notice.?.is_error);
    _ = try fleet.handleKey(.{ .char = 's' });
    _ = try fleet.handleKey(.esc);
    try testing.expect(fleet.steer_draft == null);
    // Enter on a running background run asks the inspector, which pz lacks.
    _ = try fleet.handleKey(.enter);
    try testing.expect(fleet.view == .detail);
    try testing.expect(fleet.notice == null);
}

test "P20-A the fleet refreshes on the package's clock and says so when it holds nothing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var probe = Probe{ .items = &.{} };
    var fleet = try Fleet.init(testing.allocator, probe.hooks());
    defer fleet.deinit();
    try testing.expectEqual(@as(usize, 1), probe.snapshots);
    try testing.expect(!(try fleet.tick(fleet.last_refresh_ms + 700)));
    try testing.expect(try fleet.tick(fleet.last_refresh_ms + 750));
    try testing.expectEqual(@as(usize, 2), probe.snapshots);
    var frm = try Frame.init(testing.allocator, 100, 30);
    defer frm.deinit(testing.allocator);
    try fleet.render(&frm, 0, 0, 100, 30);
    var all: std.ArrayListUnmanaged(u8) = .empty;
    for (0..30) |row| try all.appendSlice(a, try frameRow(a, &frm, row));
    try testing.expect(std.mem.indexOf(u8, all.items, "no children ") != null);
    try testing.expect(std.mem.indexOf(u8, all.items, "No tracked children") != null);
    try testing.expect(std.mem.indexOf(u8, all.items, "No current-session Fleet jobs.") != null);
    try testing.expect(std.mem.indexOf(u8, all.items, "New jobs appear here automatically while this inspector") != null);
    var wide = try Frame.init(testing.allocator, 160, 30);
    defer wide.deinit(testing.allocator);
    try fleet.render(&wide, 0, 0, 160, 30);
    try testing.expect(std.mem.indexOf(u8, try frameRow(a, &wide, 25), "Esc close   r refresh") != null);
    // Too narrow for the box: the package's one line.
    var narrow = try Frame.init(testing.allocator, 34, 10);
    defer narrow.deinit(testing.allocator);
    try fleet.render(&narrow, 0, 0, 34, 10);
    try testing.expect(std.mem.indexOf(u8, try frameRow(a, &narrow, 2), "Fleet") != null);
}

test "PZZ fleet keeps the same run after detach or settlement and never redirects a stop" {
    var probe = Probe{ .items = &three_items };
    var fleet = try Fleet.init(testing.allocator, probe.hooks());
    defer fleet.deinit();
    var moved = [_]Item{ three_items[1], three_items[0] };
    moved[1].kind = .foreground_recent;
    moved[1].state = "complete";
    probe.items = &moved;
    try fleet.refresh();
    try testing.expectEqualStrings("subagent-1", fleet.items[fleet.selected].run_id);
    _ = try fleet.handleKey(.home);
    _ = try fleet.handleKey(.{ .char = 'D' });
    try testing.expect(fleet.stop_confirming);
    moved[1] = three_items[1];
    moved[1].run_id = "subagent-9";
    probe.items = moved[1..];
    try fleet.refresh();
    try testing.expect(!fleet.stop_confirming);
    _ = try fleet.handleKey(.enter);
    try testing.expect(!probe.stopped);
}

test "PZZ fleet drops a stale steer draft when the worker disappears" {
    var probe = Probe{ .items = three_items[1..] };
    var fleet = try Fleet.init(testing.allocator, probe.hooks());
    defer fleet.deinit();
    _ = try fleet.handleKey(.{ .char = 's' });
    _ = try fleet.handleKey(.{ .char = 'A' });
    probe.items = &.{};
    try fleet.refresh();
    try testing.expect(fleet.steer_draft == null);
    probe.items = &three_items;
    try fleet.refresh();
    _ = try fleet.handleKey(.enter);
    try testing.expectEqual(@as(usize, 0), probe.steered_len);
}

test "PZZ fleet expands selected detail and keeps it legible at 32 columns" {
    var probe = Probe{ .items = three_items[1..] };
    var fleet = try Fleet.init(testing.allocator, probe.hooks());
    defer fleet.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try fleet.handleKey(.{ .char = 'x' });
    for ([_]usize{ 100, 32 }) |cols| {
        var frm = try Frame.init(testing.allocator, cols, 24);
        defer frm.deinit(testing.allocator);
        try fleet.render(&frm, 0, 0, cols, 24);
        var rows: std.ArrayListUnmanaged(u8) = .empty;
        for (0..24) |row| try rows.appendSlice(a, try frameRow(a, &frm, row));
        try testing.expect(std.mem.indexOf(u8, rows.items, "working on it") != null);
        try testing.expect(std.mem.indexOf(u8, rows.items, "reviewer") == null);
        try testing.expect(std.mem.indexOf(u8, rows.items, "Esc") != null);
    }
}

test "PZZ fleet compact roster keeps IDs, controls and title recognizable after resize" {
    var probe = Probe{ .items = three_items[1..] };
    var fleet = try Fleet.init(testing.allocator, probe.hooks());
    defer fleet.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]usize{ 28, 34, 60, 92, 160 }) |cols| {
        var frm = try Frame.init(testing.allocator, cols, 24);
        defer frm.deinit(testing.allocator);
        try fleet.render(&frm, 0, 0, cols, 24);
        var rows: std.ArrayListUnmanaged(u8) = .empty;
        for (0..24) |row| try rows.appendSlice(a, try frameRow(a, &frm, row));
        try testing.expect(std.mem.indexOf(u8, rows.items, if (cols < 62) "Fleet" else "Subagent fleet inspector") != null);
        try testing.expect(std.mem.indexOf(u8, rows.items, "worker #2") != null or std.mem.indexOf(u8, rows.items, "worker \u{00B7} subagent-2") != null);
        try testing.expect(std.mem.indexOf(u8, rows.items, "subagent- running") == null);
        try testing.expect(std.mem.indexOf(u8, rows.items, "Esc") != null);
        try testing.expect(std.mem.indexOf(u8, rows.items, "refr\u{2502}") == null);
    }
    _ = try fleet.handleKey(.{ .char = 'D' });
    try testing.expect(fleet.stop_confirming);
    var tiny = try Frame.init(testing.allocator, 16, 8);
    defer tiny.deinit(testing.allocator);
    try fleet.render(&tiny, 0, 0, 16, 8);
    _ = try fleet.handleKey(.enter);
    _ = try fleet.handleKey(.{ .char = 'D' });
    _ = try fleet.handleKey(.{ .char = 'y' });
    try testing.expect(!probe.stopped);
    try testing.expectEqual(Close.close, try fleet.handleKey(.esc));
}

test "PZZ fleet resize protects a hidden steer draft from typing and paste" {
    var probe = Probe{ .items = three_items[1..] };
    const panel = try @import("subagents_panel.zig").Panel.create(testing.allocator, null);
    defer panel.deinit();
    try panel.openFleet(probe.hooks());
    var frm = try Frame.init(testing.allocator, 80, 24);
    defer frm.deinit(testing.allocator);
    try panel.renderBox(&frm, 0, 0, 80, 24);
    _ = try panel.handleKey(.{ .char = 's' });
    try panel.paste("keep me");
    for ([_][2]usize{ .{ 21, 24 }, .{ 80, 9 } }) |size| {
        try panel.renderBox(&frm, 0, 0, size[0], size[1]);
        try panel.paste("hidden");
        try testing.expectEqualStrings("keep me", panel.mode.fleet.steer_draft.?.items);
        for ([_]Key{ .{ .char = 'q' }, .{ .char = 'x' }, .backspace, .enter }) |key| {
            try testing.expect(!try panel.handleKey(key));
        }
        try testing.expectEqual(@as(usize, 0), probe.steered_len);
    }
    try panel.renderBox(&frm, 0, 0, 80, 24);
    try testing.expectEqualStrings("keep me", panel.mode.fleet.steer_draft.?.items);
    try panel.renderBox(&frm, 0, 0, 21, 9);
    try testing.expect(!try panel.handleKey(.esc));
    try testing.expect(panel.mode.fleet.steer_draft == null);
    try testing.expect(try panel.handleKey(.esc));
}

test "PZZ fleet resize shows the stop target on the first row at 22x10" {
    var probe = Probe{ .items = three_items[1..] };
    var fleet = try Fleet.init(testing.allocator, probe.hooks());
    defer fleet.deinit();
    var frm = try Frame.init(testing.allocator, 22, 10);
    defer frm.deinit(testing.allocator);
    _ = try fleet.handleKey(.{ .char = 'D' });
    try fleet.render(&frm, 0, 0, 22, 10);
    const row = try frameRow(testing.allocator, &frm, 4);
    defer testing.allocator.free(row);
    try testing.expect(std.mem.indexOf(u8, row, "Stop #2?") != null);
    try testing.expect(!probe.stopped);
    _ = try fleet.handleKey(.{ .char = 'Y' });
    try testing.expect(probe.stopped);
}

test "PZZ fleet resize cancels a stop if even the short ID no longer fits" {
    var items = [_]Item{three_items[1]};
    items[0].run_id = "subagent-18446744073709551615";
    var probe = Probe{ .items = &items };
    var fleet = try Fleet.init(testing.allocator, probe.hooks());
    defer fleet.deinit();
    var frm = try Frame.init(testing.allocator, 120, 24);
    defer frm.deinit(testing.allocator);
    _ = try fleet.handleKey(.{ .char = 'D' });
    try fleet.render(&frm, 0, 0, 120, 24);
    try testing.expect(fleet.stop_confirming);
    try fleet.render(&frm, 0, 0, 22, 10);
    _ = try fleet.handleKey(.{ .char = 'Y' });
    try testing.expect(!probe.stopped);
    try testing.expect(!fleet.stop_confirming);
}

test "PZZ fleet a finishing worker allows stop and refuses new input" {
    const a = testing.allocator;
    var items = [_]Item{three_items[1]};
    var probe = Probe{ .items = &items };
    var fleet = try Fleet.init(a, probe.hooks());
    defer fleet.deinit();
    _ = try fleet.handleKey(.{ .char = 's' });
    _ = try fleet.handleKey(.{ .char = 'x' });
    items[0].state = "finishing";
    try fleet.refresh();
    _ = try fleet.handleKey(.enter);
    try testing.expect(fleet.steer_draft != null);
    try testing.expect(std.mem.indexOf(u8, fleet.notice.?.text, "finishing") != null);
    try testing.expectEqual(@as(usize, 0), probe.steered_len);
    _ = try fleet.handleKey(.esc);
    _ = try fleet.handleKey(.{ .char = 's' });
    try testing.expect(fleet.steer_draft == null);
    _ = try fleet.handleKey(.{ .char = 'D' });
    _ = try fleet.handleKey(.enter);
    try testing.expect(probe.stopped);
}

test "PZZ fleet rejected steering keeps an editable draft and retries once" {
    const a = testing.allocator;
    var probe = Probe{ .items = three_items[1..], .reject_steer = true };
    var fleet = try Fleet.init(a, probe.hooks());
    defer fleet.deinit();
    _ = try fleet.handleKey(.{ .char = 's' });
    for ("try!") |c| _ = try fleet.handleKey(.{ .char = c });
    _ = try fleet.handleKey(.enter);
    try testing.expect(fleet.steer_draft != null);
    try testing.expectEqualStrings("try!", fleet.steer_draft.?.items);
    var frm = try Frame.init(a, 34, 24);
    defer frm.deinit(a);
    try fleet.render(&frm, 0, 0, 34, 24);
    var seen = false;
    for (0..24) |row| {
        const s = try frameRow(a, &frm, row);
        defer a.free(s);
        if (std.mem.indexOf(u8, s, "Queue full") != null) seen = true;
    }
    try testing.expect(seen);
    try testing.expectEqual(@as(usize, 0), probe.steered_len);
    probe.reject_steer = false;
    _ = try fleet.handleKey(.backspace);
    _ = try fleet.handleKey(.enter);
    try testing.expectEqualStrings("try", probe.steered[0..probe.steered_len]);
    try testing.expect(fleet.steer_draft == null);
}

test "PZZ fleet shows the caret and UTF-8 tail of a large steer without wrapping the entire paste" {
    const a = testing.allocator;
    var probe = Probe{ .items = three_items[1..] };
    var fleet = try Fleet.init(a, probe.hooks());
    defer fleet.deinit();
    _ = try fleet.handleKey(.{ .char = 's' });
    const draft = &fleet.steer_draft.?;
    try draft.appendSlice(a, "original\n");
    for (0..20_000) |_| try draft.appendSlice(a, "\u{65e5}\n");
    try draft.appendSlice(a, "last \u{65e5}");
    var frm = try Frame.init(a, 34, 24);
    defer frm.deinit(a);
    try fleet.render(&frm, 0, 0, 34, 24);
    try testing.expect(std.mem.startsWith(u8, draft.items, "original\n"));
    try testing.expect(draft.items.len > 80_000);
    try testing.expect(fleet.detail_line_count < 30);
    var seen = false;
    for (0..24) |row| {
        const text = try frameRow(a, &frm, row);
        defer a.free(text);
        if (std.mem.indexOf(u8, text, "last \u{65e5}\u{258C}") != null) seen = true;
    }
    try testing.expect(seen);
}

test "PZZ fleet combining marks stay with the preceding visible cell" {
    const a = std.testing.allocator;
    var fr = try Frame.init(a, 8, 1);
    defer fr.deinit(a);
    _ = try ui.put(&fr, 1, 0, 5, "\u{301}e\u{301}\u{6d77}\u{301}\x1b", .{});
    try testing.expectEqual(@as(usize, 0), fr.cells[0].n_marks);
    try testing.expectEqual(@as(usize, 1), fr.cells[1].n_marks);
    try testing.expectEqual(@as(u21, 0x301), fr.cells[1].marks[0]);
    try testing.expectEqual(@as(usize, 1), fr.cells[2].n_marks);
    try testing.expectEqual(@as(usize, 0), fr.cells[3].n_marks);
}
