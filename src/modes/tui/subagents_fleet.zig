//! Row P20, part A (`P20-A`): the fleet inspector of the owner's
//! `pi-subagents` 0.73.1 package (`/subagents-fleet`), native.
//!
//! The package opens `SubagentFleetComponent` (`src/tui/fleet.js`) as an
//! overlay: a rounded box 95% as wide as the terminal (60 columns at least),
//! with a roster on the left and the selected child's detail on the right, a
//! title row and a row of key hints. This file is that component: the same
//! box, rows, glyphs, texts and keys (`DEFAULT_FLEET_KEYBINDINGS`,
//! `fleet.js:30-45`), over the children pz's run holds.
//!
//! What the children are is the caller's (`Hooks.snapshot`): pz's jobs map to
//! the package's rows (`collectFleetSnapshot`, `fleet.js:137-269`), and the
//! caller turns each into the detail lines `detailLines` writes. The actions
//! (steer, stop, inspect) are the caller's too.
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
    /// `async:<run>:<index>`, `foreground-active:…`, `foreground-recent:…`: the
    /// selection follows the key across refreshes.
    key: []const u8,
    kind: Kind,
    run_id: []const u8,
    agent: []const u8,
    /// `running`, `queued`, `pending`, `complete`, `failed`, `stopped`, ….
    state: []const u8,
    /// The lines `asyncDetail`, `foregroundActiveDetail` or
    /// `foregroundRecentDetail` write.
    detail: []const []const u8,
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
    snapshot: *const fn (context: *anyopaque, a: Allocator) anyerror![]const Item,
    steer: *const fn (context: *anyopaque, a: Allocator, run_id: []const u8, message: []const u8, mode: SteerMode) Notice,
    stop: *const fn (context: *anyopaque, a: Allocator, run_id: []const u8) Notice,
    inspect: *const fn (context: *anyopaque, a: Allocator, run_id: []const u8) Notice,
    destroy: ?*const fn (context: *anyopaque) void = null,
};

pub const Close = enum { keep, close };

/// `isActionableAsyncState` (`fleet.js:258-260`).
fn actionable(state: []const u8) bool {
    return std.mem.eql(u8, state, "running") or std.mem.eql(u8, state, "queued") or std.mem.eql(u8, state, "pending");
}

/// `statusGlyph` (`fleet.js:302-312`).
pub fn glyph(state: []const u8) Span {
    if (std.mem.eql(u8, state, "running")) return .{ .text = "\u{25CF}", .style = ui.style(.accent) };
    if (std.mem.eql(u8, state, "queued") or std.mem.eql(u8, state, "pending")) return .{ .text = "\u{25E6}", .style = ui.style(.muted) };
    if (std.mem.eql(u8, state, "complete") or std.mem.eql(u8, state, "completed")) return .{ .text = "\u{2713}", .style = ui.style(.success) };
    if (std.mem.eql(u8, state, "paused") or std.mem.eql(u8, state, "stopped") or std.mem.eql(u8, state, "detached")) return .{ .text = "\u{25A0}", .style = ui.style(.warning) };
    return .{ .text = "\u{2717}", .style = ui.style(.err) };
}

pub const Fleet = struct {
    alloc: Allocator,
    hooks: Hooks,
    snap_arena: std.heap.ArenaAllocator,
    items: []const Item = &.{},
    selected: usize = 0,
    selected_key: ?[]u8 = null,
    detail_scroll: usize = 0,
    detail_follow: bool = true,
    detail_line_count: usize = 0,
    detail_viewport: usize = 8,
    body_h: usize = 8,
    expanded_tools: bool = false,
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
        if (self.selected_key) |key| self.alloc.free(key);
        if (self.steer_draft) |*draft| draft.deinit(self.alloc);
        self.snap_arena.deinit();
        self.notice_arena.deinit();
        self.scratch.deinit();
    }

    /// `refresh` (`fleet.js:808-819`): the selection follows its key.
    pub fn refresh(self: *Fleet) Allocator.Error!void {
        const previous: ?[]u8 = blk: {
            if (self.selected < self.items.len) break :blk try self.alloc.dupe(u8, self.items[self.selected].key);
            break :blk if (self.selected_key) |key| try self.alloc.dupe(u8, key) else null;
        };
        defer if (previous) |key| self.alloc.free(key);
        var next = std.heap.ArenaAllocator.init(self.alloc);
        errdefer next.deinit();
        const items = self.hooks.snapshot(self.hooks.context, next.allocator()) catch &.{};
        self.snap_arena.deinit();
        self.snap_arena = next;
        self.items = items;
        var found: ?usize = null;
        if (previous) |key| {
            for (self.items, 0..) |item, index| {
                if (std.mem.eql(u8, item.key, key)) found = index;
            }
        }
        self.selected = found orelse @min(self.selected, if (self.items.len == 0) 0 else self.items.len - 1);
        if (self.selected_key) |old| self.alloc.free(old);
        self.selected_key = if (self.selected < self.items.len) try self.alloc.dupe(u8, self.items[self.selected].key) else null;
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
        _ = self.notice_arena.reset(.retain_capacity);
        self.notice = .{ .text = try self.notice_arena.allocator().dupe(u8, text), .is_error = notice.is_error };
        self.resetActionInput();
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
        self.selected = @intCast(to);
        if (self.selected_key) |old| self.alloc.free(old);
        self.selected_key = self.alloc.dupe(u8, self.items[self.selected].key) catch null;
        self.detail_follow = true;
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
        _ = self.scratch.reset(.retain_capacity);
        const a = self.scratch.allocator();

        if (self.steer_draft != null) {
            switch (k) {
                .esc, .ctrl_c => self.resetActionInput(),
                .enter, .ctrl_j => {
                    const draft = std.mem.trim(u8, self.steer_draft.?.items, " \t\r\n");
                    if (draft.len == 0) {
                        try self.fail("Steer message cannot be empty.");
                        return .keep;
                    }
                    switch (self.selectedAsyncAction()) {
                        .reason => |reason| try self.fail(try self.refusalText(a, .{ .reason = reason })),
                        .item => |item| {
                            const message = try a.dupe(u8, draft);
                            const run_id = try a.dupe(u8, item.run_id);
                            const mode = self.steer_mode;
                            try self.setNotice(self.hooks.steer(self.hooks.context, a, run_id, message, mode));
                        },
                    }
                },
                .tab => self.steer_mode = self.steer_mode.next(),
                .backspace => {
                    var draft = &self.steer_draft.?;
                    if (draft.items.len > 0) {
                        var len = draft.items.len - 1;
                        while (len > 0 and (draft.items[len] & 0xC0) == 0x80) len -= 1;
                        draft.shrinkRetainingCapacity(len);
                    }
                },
                .char => |cp| {
                    if (cp >= ' ' and cp != 0x7f) {
                        var buf: [4]u8 = undefined;
                        const n = std.unicode.utf8Encode(cp, &buf) catch return .keep;
                        try self.steer_draft.?.appendSlice(self.alloc, buf[0..n]);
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
            .ctrl_o => self.expanded_tools = !self.expanded_tools,
            .enter => try self.inspect(a),
            .char => |cp| switch (cp) {
                'q' => return .close,
                'K' => self.scrollDetail(-1),
                'J' => self.scrollDetail(1),
                'k' => self.moveSelection(-1),
                'j' => self.moveSelection(1),
                'r', 'R' => try self.refresh(),
                'x', 'X' => self.expanded_tools = !self.expanded_tools,
                'H' => try self.inspect(a),
                'p' => try self.fail("Prompt Audit is available only for a live child owned by this session."),
                's' => switch (self.selectedAsyncAction()) {
                    .reason => |reason| try self.fail(try self.refusalText(a, .{ .reason = reason })),
                    .item => {
                        self.notice = null;
                        self.steer_draft = .empty;
                        self.detail_follow = false;
                        self.detail_scroll = 0;
                    },
                },
                'D' => switch (self.selectedAsyncAction()) {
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

    /// `inspectSelected` (`fleet.js:916-922`).
    fn inspect(self: *Fleet, a: Allocator) Allocator.Error!void {
        switch (self.selectedAsyncAction()) {
            .reason => |reason| try self.fail(try self.refusalText(a, .{ .reason = reason })),
            .item => |item| {
                const run_id = try a.dupe(u8, item.run_id);
                try self.setNotice(self.hooks.inspect(self.hooks.context, a, run_id));
            },
        }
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

    /// `rosterLines` (`fleet.js:1197-1210`).
    fn rosterLine(self: *const Fleet, a: Allocator, index: usize) Allocator.Error![2]Line {
        const item = self.items[index];
        const sel = index == self.selected;
        var left: std.ArrayListUnmanaged(Span) = .empty;
        try left.append(a, if (sel) .{ .text = "\u{203A}", .style = ui.style(.accent) } else .{ .text = " " });
        try left.append(a, .{ .text = " " });
        try left.append(a, glyph(item.state));
        try left.append(a, .{ .text = " " });
        try left.append(a, .{ .text = item.agent, .style = if (sel) ui.style(.bold) else .{} });
        try left.append(a, .{ .text = " " });
        try left.append(a, .{ .text = try std.fmt.allocPrint(a, "\u{00B7} {s}", .{item.run_id}), .style = ui.style(.dim) });
        const right = try a.dupe(Span, &.{.{ .text = item.state, .style = ui.style(.dim) }});
        return .{ try left.toOwnedSlice(a), right };
    }

    fn detailStyle(line: []const u8) ui.Style {
        const bold_prefixes = [_][]const u8{ "Run:", "State:", "Mode:", "Source:", "Child:", "Agent:", "Model:", "Task:" };
        for (bold_prefixes) |prefix| {
            if (std.mem.startsWith(u8, line, prefix)) return ui.style(.bold);
        }
        if (std.mem.startsWith(u8, line, "Transcript") or std.mem.startsWith(u8, line, "Result transcript tail")) return ui.style(.accent);
        const muted_prefixes = [_][]const u8{ "Output:", "Session:", "Transcript file:", "Artifacts:" };
        for (muted_prefixes) |prefix| {
            if (std.mem.startsWith(u8, line, prefix)) return ui.style(.muted);
        }
        if (std.mem.startsWith(u8, line, "Transcript preview warning:")) return ui.style(.warning);
        return .{};
    }

    /// `actionLines` (`fleet.js:923-944`).
    fn actionLines(self: *const Fleet, a: Allocator, out: *std.ArrayListUnmanaged(Line), width: usize) Allocator.Error!void {
        if (self.steer_draft) |draft| {
            const head = try std.fmt.allocPrint(a, "Steer message ({s}): {s}", .{ self.steer_mode.label(), draft.items });
            for (try ui.wrap(a, head, width)) |piece| try out.append(a, try a.dupe(Span, &.{.{ .text = piece, .style = ui.style(.accent) }}));
            if (out.items.len > 0) {
                // The caret is the last glyph of the last line of the draft.
                const last = out.items.len - 1;
                out.items[last] = try a.dupe(Span, &.{ out.items[last][0], .{ .text = "\u{258C}", .style = ui.style(.dim) } });
            }
            for (try ui.wrap(a, "Enter sends \u{00B7} Tab changes mode \u{00B7} Esc cancels \u{00B7} Backspace edits", width)) |piece| {
                try out.append(a, try a.dupe(Span, &.{.{ .text = piece, .style = ui.style(.dim) }}));
            }
        } else if (self.stop_confirming) {
            const run = if (self.selected < self.items.len) self.items[self.selected].run_id else "selected run";
            for (try ui.wrap(a, try std.fmt.allocPrint(a, "Confirm stop for async run {s}?", .{run}), width)) |piece| {
                try out.append(a, try a.dupe(Span, &.{.{ .text = piece, .style = ui.style(.warning) }}));
            }
            for (try ui.wrap(a, "Stop ends the run; use interrupt for a resumable pause. Enter/Y confirms \u{00B7} N returns \u{00B7} Esc cancels", width)) |piece| {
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
        for (self.items[self.selected].detail) |line| {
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
        if (width < 36) {
            _ = try ui.put(frm, ax, ay, ax + aw, "Subagent fleet needs at least 36 columns. Esc closes.", .{});
            return;
        }
        const inner = width - 2;
        self.body_h = @min(bodyHeight(ah), ah -| 6);
        self.body_h = @max(1, self.body_h);
        const roster_w = @max(22, @min(46, (inner - 1) * 38 / 100));
        const detail_w = @max(1, inner -| roster_w -| 1);

        const body = try self.detailBody(a, detail_w);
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
            .{ .text = "Subagent fleet inspector", .style = ui.style(.bold) },
            .{ .text = " " },
            .{ .text = "\u{00B7} live controls", .style = ui.style(.dim) },
        };
        var status: std.ArrayListUnmanaged(Span) = .empty;
        if (selected) |item| {
            try status.append(a, glyph(item.state));
            try status.append(a, .{ .text = try std.fmt.allocPrint(a, " {s} \u{00B7} {s} ", .{ item.agent, item.state }) });
        } else {
            try status.append(a, .{ .text = "no children ", .style = ui.style(.dim) });
        }
        _ = try ui.put(frm, x0, y, x0 + width, "\u{2502}", border);
        try rightAligned(frm, x0 + 1, y, inner, title, status.items);
        _ = try ui.put(frm, x0 + width - 1, y, x0 + width, "\u{2502}", border);
        y += 1;

        // ├──┬──┤
        try self.divider(frm, x0, y, roster_w, detail_w, "\u{252C}");
        y += 1;

        // roster | detail
        const start = if (self.items.len > self.body_h) @min(self.selected -| (self.body_h - 1), self.items.len - self.body_h) else 0;
        for (0..self.body_h) |row| {
            _ = try ui.put(frm, x0, y, x0 + width, "\u{2502}", border);
            if (self.items.len == 0) {
                if (row == 0) try fitted(frm, x0 + 1, y, roster_w, &.{.{ .text = "No tracked children", .style = ui.style(.dim) }}) else try ui.clearRow(frm, x0 + 1, y, roster_w);
            } else if (start + row < self.items.len) {
                const parts = try self.rosterLine(a, start + row);
                try rightAligned(frm, x0 + 1, y, roster_w, parts[0], parts[1]);
            } else {
                try ui.clearRow(frm, x0 + 1, y, roster_w);
            }
            _ = try ui.put(frm, x0 + 1 + roster_w, y, x0 + width, "\u{2502}", border);
            const at = self.detail_scroll + row;
            if (at < body.len) try fitted(frm, x0 + 2 + roster_w, y, detail_w, body[at]) else try ui.clearRow(frm, x0 + 2 + roster_w, y, detail_w);
            _ = try ui.put(frm, x0 + width - 1, y, x0 + width, "\u{2502}", border);
            y += 1;
        }

        // ├──┴──┤
        try self.divider(frm, x0, y, roster_w, detail_w, "\u{2534}");
        y += 1;

        // │ footer │
        const position = if (self.items.len > 0) try std.fmt.allocPrint(a, "{d}/{d}", .{ self.selected + 1, self.items.len }) else "0/0";
        const footer = try std.fmt.allocPrint(a, " {s} \u{00B7} p Prompt Audit \u{00B7} {s} Inspect \u{00B7} {s} steer \u{00B7} {s} stop \u{00B7} {s} tools \u{00B7} {s} refresh \u{00B7} {s} close \u{00B7} {s}", .{
            footer_move, footer_inspect, footer_steer, footer_stop, footer_tools, footer_refresh, footer_close, position,
        });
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
        const width = roster_w + detail_w + 3;
        try ui.clearRow(frm, x0, y, width);
        _ = try ui.put(frm, x0, y, x0 + width, "\u{251C}", border);
        for (0..roster_w) |i| _ = try ui.put(frm, x0 + 1 + i, y, x0 + width, "\u{2500}", border);
        _ = try ui.put(frm, x0 + 1 + roster_w, y, x0 + width, joint, border);
        for (0..detail_w) |i| _ = try ui.put(frm, x0 + 2 + roster_w + i, y, x0 + width, "\u{2500}", border);
        _ = try ui.put(frm, x0 + width - 1, y, x0 + width, "\u{2524}", border);
    }
};

/// The labels of the key hints (`bindingLabel`, `fleet.js:56-60`) over
/// `DEFAULT_FLEET_KEYBINDINGS`: `up`/`down` print as arrows, `escape` as
/// `Esc` and `return` as `Enter`.
const footer_move = "\u{2191}/k/\u{2193}/j agent";
const footer_inspect = "Enter/H";
const footer_steer = "s";
const footer_stop = "D";
const footer_tools = "x/X/ctrl+o";
const footer_refresh = "r/R";
const footer_close = "Esc/ctrl+c/q";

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
    steered_mode: SteerMode = .steer,
    stopped: bool = false,
    inspected: bool = false,

    fn snapshot(context: *anyopaque, a: Allocator) anyerror![]const Item {
        _ = a;
        const self: *Probe = @ptrCast(@alignCast(context));
        self.snapshots += 1;
        return self.items;
    }

    fn steer(context: *anyopaque, a: Allocator, run_id: []const u8, message: []const u8, mode: SteerMode) Notice {
        _ = a;
        const self: *Probe = @ptrCast(@alignCast(context));
        _ = run_id;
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

    fn inspect(context: *anyopaque, a: Allocator, run_id: []const u8) Notice {
        _ = a;
        _ = run_id;
        const self: *Probe = @ptrCast(@alignCast(context));
        self.inspected = true;
        return .{ .text = "No inspector plugin is available.", .is_error = true };
    }

    fn hooks(self: *Probe) Hooks {
        return .{ .context = self, .snapshot = snapshot, .steer = steer, .stop = stop, .inspect = inspect };
    }
};

const three_items = [_]Item{
    .{ .key = "foreground-active:subagent-1:0", .kind = .foreground_active, .run_id = "subagent-1", .agent = "scout", .state = "running", .detail = &.{ "Run: subagent-1", "Source: foreground", "State: running", "", "Transcript", "Live foreground output remains in the expanded subagent tool result." } },
    .{ .key = "async:subagent-2:0", .kind = .background, .run_id = "subagent-2", .agent = "worker", .state = "running", .detail = &.{ "Run: subagent-2", "State: running", "Mode: single", "Transcript tail:", "  working on it" } },
    .{ .key = "async:subagent-3:0", .kind = .background, .run_id = "subagent-3", .agent = "reviewer", .state = "complete", .detail = &.{ "Run: subagent-3", "State: complete" } },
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
    try testing.expect(std.mem.indexOf(u8, wide_footer, "\u{2502} \u{2191}/k/\u{2193}/j agent \u{00B7} p Prompt Audit \u{00B7} Enter/H Inspect \u{00B7} s steer \u{00B7} D stop \u{00B7} x/X/ctrl+o tools \u{00B7} r/R refresh \u{00B7} Esc/ctrl+c/q close \u{00B7} 1/3") != null);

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
    try testing.expect(std.mem.indexOf(u8, footer, "\u{2502} \u{2191}/k/\u{2193}/j agent \u{00B7} p Prompt Audit \u{00B7} Enter/H Inspect \u{00B7} s steer \u{00B7} D stop") != null);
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
    try testing.expect(std.mem.indexOf(u8, try frameRow(a, &frm, 5), "Prompt Audit is available only for a live child") != null);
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
    try testing.expect(std.mem.indexOf(u8, all.items, "Stop ends the run; use interrupt for a resumable pause. Enter/Y") != null);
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
    try testing.expect(probe.inspected);
    try testing.expectEqualStrings("No inspector plugin is available.", fleet.notice.?.text);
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
    try testing.expect(std.mem.indexOf(u8, try frameRow(a, &wide, 25), "Esc/ctrl+c/q close \u{00B7} 0/0") != null);
    // Too narrow for the box: the package's one line.
    var narrow = try Frame.init(testing.allocator, 34, 10);
    defer narrow.deinit(testing.allocator);
    try fleet.render(&narrow, 0, 0, 34, 10);
    try testing.expectEqualStrings("Subagent fleet needs at least 36", (try frameRow(a, &narrow, 0))[0..32]);
}
