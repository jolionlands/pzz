//! Row P20, part A (`P20-A`): the panels the owner's `pi-subagents` 0.73.1
//! package opens, native.
//!
//! `/subagents` (`src/slash/subagents-admin.js`) is a chain of three of Pi's
//! dialogs, and this file carries all three:
//!
//!   * `Pick`: the package's own `SelectorComponent` (`src/slash/selector.js`):
//!     a title, a subtitle, a search line and a list of at most ten rows with
//!     `(n/total)`, which the package opens through `ctx.ui.custom` for the
//!     agent list, the model list and the thinking levels;
//!   * `Menu`: Pi's `ExtensionSelectorComponent` (`ctx.ui.select`), the
//!     "Administer <name>" menu;
//!   * `Edit`: Pi's `ExtensionEditorComponent` (`ctx.ui.editor`), the system
//!     prompt editor.
//!
//! All three replace Pi's editor, so they are panels in the editor's slot, the
//! way `pi_sel.zig` draws Pi's selectors. `/subagents-fleet` is the fourth
//! panel (`subagents_fleet.zig`), a centred overlay.
//!
//! The panel is only the dialogs. What a choice means is the caller's: it
//! hands the panel a `Hooks` whose `answered` opens the next dialog or ends
//! the panel, the way the package's handler awaits one dialog after another.
const std = @import("std");
const wc = @import("wcwidth.zig");
const fuzzy = @import("fuzzy.zig");
const editor = @import("editor.zig");
const ui = @import("subagents_ui.zig");
const fleet_mod = @import("subagents_fleet.zig");

const Frame = ui.Frame;
const Allocator = std.mem.Allocator;
const Lines = ui.Lines;
const Span = ui.Span;
const Line = ui.Line;

pub const Key = editor.Key;
pub const Fleet = fleet_mod.Fleet;

/// A row of the package's list (`SelectorItem`, `selector.js`).
pub const Item = struct {
    /// What the row stands for; the answer carries it.
    value: []const u8,
    label: []const u8,
    /// `[provider]` after the label.
    badge: ?[]const u8 = null,
    /// The row holds the current value: ` ✓` after it, and the list opens on it.
    current: bool = false,
};

// ---------------------------------------------------------------------------
// The package's selector
// ---------------------------------------------------------------------------

/// `MAX_VISIBLE` (`selector.js:3`).
pub const max_visible: usize = 10;

pub const Pick = struct {
    title: []const u8,
    subtitle: ?[]const u8,
    items: []const Item,
    /// The items the search keeps, as indexes into `items`.
    filtered: []usize,
    query: std.ArrayListUnmanaged(u8) = .empty,
    selected: usize = 0,

    pub const Event = union(enum) { none, choose: usize, cancel };

    fn open(a: Allocator, title: []const u8, subtitle: ?[]const u8, items: []const Item) Allocator.Error!Pick {
        const copy = try a.alloc(Item, items.len);
        for (items, 0..) |item, i| {
            copy[i] = .{
                .value = try a.dupe(u8, item.value),
                .label = try a.dupe(u8, item.label),
                .badge = if (item.badge) |b| try a.dupe(u8, b) else null,
                .current = item.current,
            };
        }
        var pick = Pick{
            .title = try a.dupe(u8, title),
            .subtitle = if (subtitle) |s| try a.dupe(u8, s) else null,
            .items = copy,
            .filtered = try a.alloc(usize, copy.len),
        };
        for (pick.filtered, 0..) |*slot, i| slot.* = i;
        // The list opens on the current row (`selector.js:49-51`).
        for (pick.filtered, 0..) |index, position| {
            if (copy[index].current) {
                pick.selected = position;
                break;
            }
        }
        return pick;
    }

    const Scored = struct { index: usize, score: i32 };

    fn lessScored(_: void, left: Scored, right: Scored) bool {
        if (left.score != right.score) return left.score < right.score;
        return left.index < right.index;
    }

    /// `applyFilter` (`selector.js:54-62`): `fuzzyFilter` over the label, the
    /// value and the badge; the row that was selected stays selected.
    fn applyFilter(self: *Pick, a: Allocator) Allocator.Error!void {
        const previous: ?[]const u8 = if (self.selected < self.filtered.len) self.items[self.filtered[self.selected]].value else null;
        const query = std.mem.trim(u8, self.query.items, " \t");
        if (query.len == 0) {
            self.filtered = try a.alloc(usize, self.items.len);
            for (self.filtered, 0..) |*slot, i| slot.* = i;
        } else {
            var scored: std.ArrayListUnmanaged(Scored) = .empty;
            for (self.items, 0..) |item, index| {
                const haystack = try std.fmt.allocPrint(a, "{s} {s} {s}", .{ item.label, item.value, item.badge orelse "" });
                var total: i32 = 0;
                var every = true;
                var tokens = std.mem.tokenizeAny(u8, query, " \t");
                while (tokens.next()) |token| {
                    if (fuzzy.score(token, haystack)) |score| {
                        total += score;
                    } else {
                        every = false;
                        break;
                    }
                }
                if (every) try scored.append(a, .{ .index = index, .score = total });
            }
            std.mem.sort(Scored, scored.items, {}, lessScored);
            self.filtered = try a.alloc(usize, scored.items.len);
            for (scored.items, 0..) |entry, i| self.filtered[i] = entry.index;
        }
        var keep: ?usize = null;
        if (previous) |value| {
            for (self.filtered, 0..) |index, position| {
                if (std.mem.eql(u8, self.items[index].value, value)) keep = position;
            }
        }
        self.selected = keep orelse @min(self.selected, if (self.filtered.len == 0) 0 else self.filtered.len - 1);
    }

    pub fn key(self: *Pick, a: Allocator, k: Key) Allocator.Error!Event {
        switch (k) {
            .up => {
                if (self.filtered.len == 0) return .none;
                self.selected = if (self.selected == 0) self.filtered.len - 1 else self.selected - 1;
            },
            .down => {
                if (self.filtered.len == 0) return .none;
                self.selected = if (self.selected == self.filtered.len - 1) 0 else self.selected + 1;
            },
            .enter => {
                // `confirmSelection` (`selector.js:85-88`): no row is no answer.
                if (self.selected >= self.filtered.len) return .cancel;
                return .{ .choose = self.filtered[self.selected] };
            },
            .esc, .ctrl_c => return .cancel,
            .char => |cp| {
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(cp, &buf) catch return .none;
                try self.query.appendSlice(a, buf[0..n]);
                try self.applyFilter(a);
            },
            .backspace => {
                if (self.query.items.len == 0) return .none;
                var len = self.query.items.len - 1;
                while (len > 0 and (self.query.items[len] & 0xC0) == 0x80) len -= 1;
                self.query.shrinkRetainingCapacity(len);
                try self.applyFilter(a);
            },
            .ctrl_u => {
                self.query.clearRetainingCapacity();
                try self.applyFilter(a);
            },
            else => {},
        }
        return .none;
    }

    /// `SelectorComponent.render` (`selector.js:30-92`).
    fn lines(self: *const Pick, a: Allocator, w: usize) Allocator.Error![]const Line {
        var out = Lines.init(a);
        try out.rule(w);
        try out.blank();
        try out.wrapped(.accent_bold, self.title, w, 0);
        if (self.subtitle) |subtitle| try out.wrapped(.muted, subtitle, w, 0);
        try out.blank();
        // The search `Input` (`pi-tui` `Input`, prompt "> ", fake cursor).
        try out.add(&.{
            .{ .text = "> " },
            .{ .text = self.query.items },
            .{ .text = " ", .style = ui.style(.inverse) },
        });
        try out.blank();
        const n = self.filtered.len;
        const start = if (n > max_visible) @min(self.selected -| (max_visible / 2), n - max_visible) else 0;
        const end = @min(start + max_visible, n);
        var i = start;
        while (i < end) : (i += 1) {
            const item = self.items[self.filtered[i]];
            var spans: std.ArrayListUnmanaged(Span) = .empty;
            if (i == self.selected) {
                try spans.append(a, .{ .text = "\u{2192} ", .style = ui.style(.accent) });
                try spans.append(a, .{ .text = item.label, .style = ui.style(.accent) });
            } else {
                try spans.append(a, .{ .text = "  " });
                try spans.append(a, .{ .text = item.label });
            }
            if (item.badge) |badge| {
                try spans.append(a, .{ .text = " " });
                try spans.append(a, .{ .text = try std.fmt.allocPrint(a, "[{s}]", .{badge}), .style = ui.style(.muted) });
            }
            if (item.current) try spans.append(a, .{ .text = " \u{2713}", .style = ui.style(.success) });
            try out.list.append(a, try spans.toOwnedSlice(a));
        }
        if (start > 0 or end < n) {
            try out.text(.muted, try std.fmt.allocPrint(a, "  ({d}/{d})", .{ self.selected + 1, n }));
        }
        if (n == 0) try out.text(.muted, "  No matching entries");
        try out.blank();
        try ui.hint(&out, &.{
            .{ ui.key_navigate, "navigate" },
            .{ ui.key_confirm, "select" },
            .{ ui.key_cancel, "cancel" },
        }, 0);
        try out.blank();
        try out.rule(w);
        return out.done();
    }
};

// ---------------------------------------------------------------------------
// Pi's selector
// ---------------------------------------------------------------------------

pub const Menu = struct {
    title: []const u8,
    options: []const []const u8,
    selected: usize = 0,

    pub const Event = union(enum) { none, choose: usize, cancel };

    fn open(a: Allocator, title: []const u8, options: []const []const u8) Allocator.Error!Menu {
        const copy = try a.alloc([]const u8, options.len);
        for (options, 0..) |option, i| copy[i] = try a.dupe(u8, option);
        return .{ .title = try a.dupe(u8, title), .options = copy };
    }

    /// `ExtensionSelectorComponent.handleInput` (`extension-selector.js:84-103`).
    pub fn key(self: *Menu, k: Key) Event {
        switch (k) {
            .up => self.selected -|= 1,
            .char => |cp| {
                if (cp == 'k') {
                    self.selected -|= 1;
                } else if (cp == 'j') {
                    if (self.options.len > 0) self.selected = @min(self.options.len - 1, self.selected + 1);
                }
            },
            .down => {
                if (self.options.len > 0) self.selected = @min(self.options.len - 1, self.selected + 1);
            },
            .enter, .ctrl_j => {
                if (self.selected < self.options.len) return .{ .choose = self.selected };
            },
            .esc, .ctrl_c => return .cancel,
            else => {},
        }
        return .none;
    }

    /// `ExtensionSelectorComponent` (`extension-selector.js:20-60`).
    fn lines(self: *const Menu, a: Allocator, w: usize) Allocator.Error![]const Line {
        var out = Lines.init(a);
        try out.rule(w);
        try out.blank();
        try out.wrapped(.accent_bold, self.title, w, 1);
        try out.blank();
        for (self.options, 0..) |option, i| {
            if (i == self.selected) {
                try out.add(&.{ .{ .text = " " }, .{ .text = "\u{2192} ", .style = ui.style(.accent) }, .{ .text = option, .style = ui.style(.accent) } });
            } else {
                try out.add(&.{ .{ .text = "   " }, .{ .text = option, .style = ui.style(.text) } });
            }
        }
        try out.blank();
        try ui.hint(&out, &.{
            .{ ui.key_navigate, "navigate" },
            .{ ui.key_confirm, "select" },
            .{ ui.key_cancel, "cancel" },
        }, 1);
        try out.blank();
        try out.rule(w);
        return out.done();
    }
};

// ---------------------------------------------------------------------------
// Pi's editor
// ---------------------------------------------------------------------------

pub const Edit = struct {
    title: []const u8,
    text: std.ArrayListUnmanaged(u8) = .empty,
    /// Byte offset of the cursor.
    cursor: usize = 0,
    scroll: usize = 0,
    /// The width the text was laid out at, for the up and down keys.
    layout_width: usize = 79,

    pub const Event = union(enum) { none, submit, cancel };

    fn open(a: Allocator, title: []const u8, prefill: []const u8) Allocator.Error!Edit {
        var edit = Edit{ .title = try a.dupe(u8, title) };
        try edit.text.appendSlice(a, prefill);
        edit.cursor = edit.text.items.len;
        return edit;
    }

    const VLine = struct { start: usize, end: usize };

    /// The lines the text takes at `width` columns: a logical line breaks
    /// after its last space that fits (`wordWrapLine`), else at the width.
    fn layout(self: *const Edit, a: Allocator, width: usize) Allocator.Error![]const VLine {
        var out: std.ArrayListUnmanaged(VLine) = .empty;
        const text = self.text.items;
        var logical_start: usize = 0;
        while (true) {
            const logical_end = std.mem.indexOfScalarPos(u8, text, logical_start, '\n') orelse text.len;
            if (logical_end == logical_start) {
                try out.append(a, .{ .start = logical_start, .end = logical_start });
            } else {
                var pos = logical_start;
                while (pos < logical_end) {
                    const rest = text[pos..logical_end];
                    if (wc.strwidth(rest) <= width) {
                        try out.append(a, .{ .start = pos, .end = logical_end });
                        break;
                    }
                    const fit = ui.prefixFitting(rest, width);
                    var cut = if (fit == 0) (std.unicode.utf8ByteSequenceLength(rest[0]) catch 1) else fit;
                    if (std.mem.lastIndexOfScalar(u8, rest[0..fit], ' ')) |space| cut = space + 1;
                    try out.append(a, .{ .start = pos, .end = pos + cut });
                    pos += cut;
                }
            }
            if (logical_end >= text.len) break;
            logical_start = logical_end + 1;
        }
        return try out.toOwnedSlice(a);
    }

    const Where = struct { row: usize, col: usize };

    fn locate(self: *const Edit, vlines: []const VLine) Where {
        for (vlines, 0..) |v, row| {
            const last = row + 1 == vlines.len;
            const ends_logical = last or vlines[row + 1].start > v.end;
            if ((self.cursor >= v.start and self.cursor < v.end) or (self.cursor == v.end and ends_logical)) {
                return .{ .row = row, .col = wc.strwidth(self.text.items[v.start..self.cursor]) };
            }
        }
        const last = vlines.len - 1;
        return .{ .row = last, .col = wc.strwidth(self.text.items[vlines[last].start..@min(self.cursor, vlines[last].end)]) };
    }

    fn prevChar(self: *const Edit, from: usize) usize {
        if (from == 0) return 0;
        var i = from - 1;
        while (i > 0 and (self.text.items[i] & 0xC0) == 0x80) i -= 1;
        return i;
    }

    fn nextChar(self: *const Edit, from: usize) usize {
        if (from >= self.text.items.len) return self.text.items.len;
        const n = std.unicode.utf8ByteSequenceLength(self.text.items[from]) catch 1;
        return @min(self.text.items.len, from + n);
    }

    fn insert(self: *Edit, a: Allocator, bytes: []const u8) Allocator.Error!void {
        try self.text.insertSlice(a, self.cursor, bytes);
        self.cursor += bytes.len;
    }

    fn erase(self: *Edit, from: usize, to: usize) void {
        if (from >= to) return;
        self.text.replaceRangeAssumeCapacity(from, to - from, &.{});
        self.cursor = from;
    }

    /// `ExtensionEditorComponent.handleInput` (`extension-editor.js:76-92`).
    pub fn key(self: *Edit, a: Allocator, k: Key) Allocator.Error!Event {
        const vlines = try self.layout(a, self.layout_width);
        const where = self.locate(vlines);
        const here = vlines[where.row];
        switch (k) {
            .esc, .ctrl_c => return .cancel,
            .enter => return .submit,
            .ctrl_j, .alt_enter => try self.insert(a, "\n"),
            .char => |cp| {
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(cp, &buf) catch return .none;
                try self.insert(a, buf[0..n]);
            },
            .backspace => self.erase(self.prevChar(self.cursor), self.cursor),
            .delete, .ctrl_d => self.erase(self.cursor, self.nextChar(self.cursor)),
            .left => self.cursor = self.prevChar(self.cursor),
            .right => self.cursor = self.nextChar(self.cursor),
            .home, .ctrl_a => self.cursor = here.start,
            .end, .ctrl_e => self.cursor = here.end,
            .ctrl_u => self.erase(here.start, self.cursor),
            .ctrl_k => self.erase(self.cursor, here.end),
            .ctrl_w => {
                var start = self.cursor;
                while (start > here.start and self.text.items[start - 1] == ' ') start -= 1;
                while (start > here.start and self.text.items[start - 1] != ' ') start -= 1;
                self.erase(start, self.cursor);
            },
            .up => {
                if (where.row > 0) {
                    const above = vlines[where.row - 1];
                    self.cursor = above.start + ui.prefixFitting(self.text.items[above.start..above.end], where.col);
                }
            },
            .down => {
                if (where.row + 1 < vlines.len) {
                    const below = vlines[where.row + 1];
                    self.cursor = below.start + ui.prefixFitting(self.text.items[below.start..below.end], where.col);
                }
            },
            else => {},
        }
        return .none;
    }

    /// `ExtensionEditorComponent` (`extension-editor.js:21-70`) around
    /// `pi-tui`'s `Editor.render` (`editor.js:393-486`).
    fn lines(self: *Edit, a: Allocator, w: usize, rows: usize) Allocator.Error![]const Line {
        var out = Lines.init(a);
        try out.rule(w);
        try out.blank();
        try out.wrapped(.accent, self.title, w, 1);
        try out.blank();
        self.layout_width = @max(1, w -| 1);
        const vlines = try self.layout(a, self.layout_width);
        const where = self.locate(vlines);
        const max_lines = @max(5, rows * 3 / 10);
        if (where.row < self.scroll) {
            self.scroll = where.row;
        } else if (where.row >= self.scroll + max_lines) {
            self.scroll = where.row - max_lines + 1;
        }
        self.scroll = @min(self.scroll, vlines.len -| max_lines);
        const shown = vlines[self.scroll..@min(vlines.len, self.scroll + max_lines)];
        try out.add(&.{.{ .text = try scrollBorder(a, "\u{2191}", self.scroll, w), .style = ui.style(.border) }});
        for (shown, 0..) |v, index| {
            const row = self.scroll + index;
            const text = self.text.items[v.start..v.end];
            if (row == where.row) {
                const at = self.cursor - v.start;
                const after = text[at..];
                const glyph_len = if (after.len == 0) 0 else (std.unicode.utf8ByteSequenceLength(after[0]) catch 1);
                try out.add(&.{
                    .{ .text = text[0..at] },
                    .{ .text = if (glyph_len == 0) " " else after[0..@min(glyph_len, after.len)], .style = ui.style(.inverse) },
                    .{ .text = if (glyph_len == 0) "" else after[@min(glyph_len, after.len)..] },
                });
            } else {
                try out.add(&.{.{ .text = text }});
            }
        }
        const below = vlines.len - (self.scroll + shown.len);
        try out.add(&.{.{ .text = try scrollBorder(a, "\u{2193}", below, w), .style = ui.style(.border) }});
        try out.blank();
        try ui.hint(&out, &.{
            .{ ui.key_confirm, "submit" },
            .{ "shift+enter/ctrl+j", "newline" },
            .{ ui.key_cancel, "cancel" },
            .{ "ctrl+g", "external editor" },
        }, 1);
        try out.blank();
        try out.rule(w);
        return out.done();
    }
};

/// `createScrollBorder` (`editor.js:185-200`); a border with nothing hidden is
/// a plain rule.
fn scrollBorder(a: Allocator, arrow: []const u8, hidden: usize, w: usize) Allocator.Error![]const u8 {
    if (hidden == 0) return ui.repeat(a, "\u{2500}", w);
    const label = try std.fmt.allocPrint(a, " {s} {d} more ", .{ arrow, hidden });
    const label_w = wc.strwidth(label);
    if (label_w + 2 <= w) {
        const left = (w - label_w) / 2;
        return std.fmt.allocPrint(a, "{s}{s}{s}", .{ try ui.repeat(a, "\u{2500}", left), label, try ui.repeat(a, "\u{2500}", w - left - label_w) });
    }
    const indicator = try std.fmt.allocPrint(a, "\u{2500}\u{2500}\u{2500} {s} {d} more ", .{ arrow, hidden });
    const ind_w = wc.strwidth(indicator);
    if (w >= ind_w) return std.fmt.allocPrint(a, "{s}{s}", .{ indicator, try ui.repeat(a, "\u{2500}", w - ind_w) });
    return a.dupe(u8, indicator[0..ui.prefixFitting(indicator, w -| 3)]);
}

// ---------------------------------------------------------------------------
// The panel
// ---------------------------------------------------------------------------

/// What a dialog answered.
pub const Answer = union(enum) {
    /// A row of the list or the menu was chosen: its value.
    chosen: []const u8,
    /// The editor was submitted: its text.
    submitted: []const u8,
    cancelled,
};

/// What the caller does with an answer: open the next dialog (`openPick`,
/// `openMenu`, `openEdit`), say something (`say`) and/or end the panel
/// (`finish`).
pub const Hooks = struct {
    context: *anyopaque,
    answered: *const fn (context: *anyopaque, panel: *Panel, answer: Answer) void,
    /// Frees the caller's context when the panel goes.
    destroy: ?*const fn (context: *anyopaque) void = null,
};

const Mode = union(enum) { none, menu: Menu, pick: Pick, edit: Edit, fleet: Fleet };

pub const Panel = struct {
    alloc: Allocator,
    /// Owns the data of the open dialog.
    arena: std.heap.ArenaAllocator,
    /// Dialogs that were replaced while an answer was being handled.
    retired: std.ArrayListUnmanaged(std.heap.ArenaAllocator) = .empty,
    /// Draws one frame's lines.
    scratch: std.heap.ArenaAllocator,
    hooks: ?Hooks,
    mode: Mode = .none,
    /// Texts for the transcript, owned by `alloc`.
    messages: std.ArrayListUnmanaged([]u8) = .empty,
    finished: bool = false,

    pub fn create(alloc: Allocator, hooks: ?Hooks) Allocator.Error!*Panel {
        const panel = try alloc.create(Panel);
        panel.* = .{
            .alloc = alloc,
            .arena = std.heap.ArenaAllocator.init(alloc),
            .scratch = std.heap.ArenaAllocator.init(alloc),
            .hooks = hooks,
        };
        return panel;
    }

    pub fn deinit(self: *Panel) void {
        const alloc = self.alloc;
        if (self.mode == .fleet) self.mode.fleet.deinit();
        if (self.hooks) |hooks| if (hooks.destroy) |destroy| destroy(hooks.context);
        for (self.messages.items) |message| alloc.free(message);
        self.messages.deinit(alloc);
        for (self.retired.items) |*arena| arena.deinit();
        self.retired.deinit(alloc);
        self.arena.deinit();
        self.scratch.deinit();
        alloc.destroy(self);
    }

    /// A fresh arena for the next dialog; the old one is freed once the
    /// answer being handled is done with.
    fn replaceArena(self: *Panel) Allocator.Error!Allocator {
        if (self.mode == .fleet) {
            self.mode.fleet.deinit();
            self.mode = .none;
        }
        try self.retired.append(self.alloc, self.arena);
        self.arena = std.heap.ArenaAllocator.init(self.alloc);
        return self.arena.allocator();
    }

    pub fn openMenu(self: *Panel, title: []const u8, options: []const []const u8) Allocator.Error!void {
        const a = try self.replaceArena();
        self.mode = .{ .menu = try Menu.open(a, title, options) };
    }

    pub fn openPick(self: *Panel, title: []const u8, subtitle: ?[]const u8, items: []const Item) Allocator.Error!void {
        const a = try self.replaceArena();
        self.mode = .{ .pick = try Pick.open(a, title, subtitle, items) };
    }

    pub fn openEdit(self: *Panel, title: []const u8, prefill: []const u8) Allocator.Error!void {
        const a = try self.replaceArena();
        self.mode = .{ .edit = try Edit.open(a, title, prefill) };
    }

    pub fn openFleet(self: *Panel, hooks: fleet_mod.Hooks) Allocator.Error!void {
        _ = try self.replaceArena();
        self.mode = .{ .fleet = try Fleet.init(self.alloc, hooks) };
    }

    /// A text for the transcript.
    pub fn say(self: *Panel, text: []const u8) Allocator.Error!void {
        const copy = try self.alloc.dupe(u8, text);
        errdefer self.alloc.free(copy);
        try self.messages.append(self.alloc, copy);
    }

    /// Ends the panel: the next key reports it closed.
    pub fn finish(self: *Panel) void {
        self.finished = true;
    }

    fn answer(self: *Panel, a: Answer) void {
        if (self.hooks) |hooks| {
            hooks.answered(hooks.context, self, a);
        } else {
            self.finished = true;
        }
    }

    fn freeRetired(self: *Panel) void {
        for (self.retired.items) |*arena| arena.deinit();
        self.retired.clearRetainingCapacity();
    }

    /// Feeds a key. True when the panel is done and the caller closes it.
    pub fn handleKey(self: *Panel, k: Key) Allocator.Error!bool {
        switch (self.mode) {
            .none => self.finished = true,
            .menu => |*menu| switch (menu.key(k)) {
                .none => {},
                .choose => |index| self.answer(.{ .chosen = menu.options[index] }),
                .cancel => self.answer(.cancelled),
            },
            .pick => |*pick| switch (try pick.key(self.arena.allocator(), k)) {
                .none => {},
                .choose => |index| self.answer(.{ .chosen = pick.items[index].value }),
                .cancel => self.answer(.cancelled),
            },
            .edit => |*edit| switch (try edit.key(self.arena.allocator(), k)) {
                .none => {},
                .submit => self.answer(.{ .submitted = edit.text.items }),
                .cancel => self.answer(.cancelled),
            },
            .fleet => |*fleet| {
                if (try fleet.handleKey(k) == .close) self.finished = true;
            },
        }
        self.freeRetired();
        return self.finished;
    }

    /// A paste belongs to the focused input. It never submits or confirms an action.
    pub fn paste(self: *Panel, text: []const u8) Allocator.Error!void {
        if (text.len == 0 or !std.unicode.utf8ValidateSlice(text)) return;
        const a = self.arena.allocator();
        switch (self.mode) {
            .edit => |*edit| try edit.insert(a, text),
            .pick => |*pick| {
                try pick.query.appendSlice(a, text);
                try pick.applyFilter(a);
            },
            .fleet => |*fleet| if (fleet.steer_draft) |*draft| {
                if (fleet.too_small) return;
                try draft.appendSlice(fleet.alloc, text);
            },
            .menu, .none => {},
        }
    }

    /// The fleet refreshes on its own clock. True when it needs a redraw.
    pub fn tick(self: *Panel, now_ms: i64) Allocator.Error!bool {
        return switch (self.mode) {
            .fleet => |*fleet| try fleet.tick(now_ms),
            else => false,
        };
    }

    /// True for the panels that replace the editor (the three dialogs).
    pub fn isBottom(self: *const Panel) bool {
        return self.mode != .fleet;
    }

    fn buildLines(self: *Panel, w: usize, rows: usize) Allocator.Error![]const Line {
        _ = self.scratch.reset(.retain_capacity);
        const a = self.scratch.allocator();
        return switch (self.mode) {
            .menu => |*menu| try menu.lines(a, w),
            .pick => |*pick| try pick.lines(a, w),
            .edit => |*edit| try edit.lines(a, w, rows),
            else => &.{},
        };
    }

    /// The rows the dialog takes under a screen of `screen_h` rows.
    pub fn panelHeight(self: *Panel, w: usize, screen_h: usize, footer_h: usize) usize {
        const lines = self.buildLines(w, screen_h) catch return 0;
        const cap = if (screen_h > footer_h + 3) screen_h - footer_h - 3 else 1;
        return @min(lines.len, cap);
    }

    /// Paints the dialog into `h` rows from row `y0`; a dialog that is too
    /// tall keeps its closing rule.
    pub fn renderPanel(self: *Panel, frm: *Frame, y0: usize, h: usize, w: usize) !void {
        if (w == 0 or h == 0) return;
        const lines = try self.buildLines(w, frm.h);
        var row: usize = 0;
        while (row < h and y0 + row < frm.h) : (row += 1) try ui.clearRow(frm, 0, y0 + row, w);
        row = 0;
        while (row < h and row < lines.len) : (row += 1) {
            const from = if (lines.len > h and row + 1 == h) lines.len - 1 else row;
            _ = try ui.paint(frm, 0, y0 + row, w, lines[from]);
        }
    }

    /// The lines of the open dialog at `w` columns, for a test.
    pub fn linesForTest(self: *Panel, w: usize, rows: usize) Allocator.Error![]const Line {
        return self.buildLines(w, rows);
    }

    /// Paints the fleet's box inside `[ax, ay] x [aw, ah]`.
    pub fn renderBox(self: *Panel, frm: *Frame, ax: usize, ay: usize, aw: usize, ah: usize) !void {
        switch (self.mode) {
            .fleet => |*fleet| try fleet.render(frm, ax, ay, aw, ah),
            else => {},
        }
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn lineTexts(a: Allocator, lines: []const Line) ![]const []const u8 {
    const out = try a.alloc([]const u8, lines.len);
    for (lines, 0..) |line, i| out[i] = try ui.lineText(a, line);
    return out;
}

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

fn expectLines(got: []const []const u8, want: []const []const u8) !void {
    if (got.len != want.len) {
        std.debug.print("{d} lines, want {d}:\n", .{ got.len, want.len });
        for (got) |line| std.debug.print("  |{s}|\n", .{line});
        return error.TestUnexpectedResult;
    }
    for (got, want) |g, w| try testing.expectEqualStrings(w, g);
}

test "P20-A the package's selector renders its title, search line, rows and hint" {
    // `SelectorComponent` (`src/slash/selector.js:13-92`).
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var panel = try Panel.create(testing.allocator, null);
    defer panel.deinit();
    try panel.openPick("Select subagent", null, &.{
        .{ .value = "0", .label = "scout [user] \u{2014} Reads the tree" },
        .{ .value = "1", .label = "worker [user] \u{00B7} acme/m2 \u{2014} Writes the change" },
    });
    const rule = try ui.repeat(a, "\u{2500}", 60);
    const lines = try lineTexts(a, try panel.linesForTest(60, 24));
    try expectLines(lines, &.{
        rule,
        "",
        "Select subagent",
        "",
        ">  ",
        "",
        "\u{2192} scout [user] \u{2014} Reads the tree",
        "  worker [user] \u{00B7} acme/m2 \u{2014} Writes the change",
        "",
        "\u{2191}\u{2193} navigate  enter select  escape/ctrl+c cancel",
        "",
        rule,
    });
    // The panel sits in the editor's slot, row for row.
    var frm = try Frame.init(testing.allocator, 60, 20);
    defer frm.deinit(testing.allocator);
    const h = panel.panelHeight(60, 20, 2);
    try testing.expectEqual(@as(usize, 12), h);
    try panel.renderPanel(&frm, 1, h, 60);
    try testing.expectEqualStrings("Select subagent", std.mem.trimEnd(u8, try frameRow(a, &frm, 3), " "));
    try testing.expectEqual(@as(u21, 0x2192), (try frm.cell(0, 7)).cp);
    try testing.expectEqual(@as(u21, 0x2500), (try frm.cell(30, 1)).cp);
    try testing.expectEqual(@as(u21, 0x2500), (try frm.cell(30, 12)).cp);
}

test "P20-A the package's selector marks the current row, shows a badge and opens on the current row" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var panel = try Panel.create(testing.allocator, null);
    defer panel.deinit();
    try panel.openPick("Select model for worker", "acme/m2", &.{
        .{ .value = "Default / inherit session model", .label = "Default / inherit session model" },
        .{ .value = "acme/m1", .label = "m1", .badge = "acme" },
        .{ .value = "acme/m2", .label = "m2", .badge = "acme", .current = true },
    });
    const lines = try lineTexts(a, try panel.linesForTest(70, 24));
    try testing.expectEqualStrings("Select model for worker", lines[2]);
    // The subtitle comes under the title.
    try testing.expectEqualStrings("acme/m2", lines[3]);
    try testing.expectEqualStrings("  Default / inherit session model", lines[7]);
    try testing.expectEqualStrings("  m1 [acme]", lines[8]);
    // The current row is selected, with the arrow, the badge and the check.
    try testing.expectEqualStrings("\u{2192} m2 [acme] \u{2713}", lines[9]);
}

test "P20-A the package's selector filters as you type, wraps, scrolls and answers" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var panel = try Panel.create(testing.allocator, null);
    defer panel.deinit();
    var items: [15]Item = undefined;
    for (&items, 0..) |*item, i| {
        item.* = .{ .value = try std.fmt.allocPrint(a, "v{d}", .{i}), .label = try std.fmt.allocPrint(a, "row {d}", .{i}) };
    }
    try panel.openPick("Pick", null, &items);
    // Fifteen rows: ten show and the position is under them.
    var lines = try lineTexts(a, try panel.linesForTest(60, 40));
    try testing.expectEqualStrings("\u{2192} row 0", lines[6]);
    try testing.expectEqualStrings("  row 9", lines[15]);
    try testing.expectEqualStrings("  (1/15)", lines[16]);
    // Up from the first row wraps to the last, and the window follows.
    _ = try panel.handleKey(.up);
    lines = try lineTexts(a, try panel.linesForTest(60, 40));
    try testing.expectEqualStrings("  row 5", lines[6]);
    try testing.expectEqualStrings("\u{2192} row 14", lines[15]);
    try testing.expectEqualStrings("  (15/15)", lines[16]);
    // Typing keeps the rows that match; the row that was selected stays when
    // it still matches.
    for ("w 1") |c| _ = try panel.handleKey(.{ .char = c });
    lines = try lineTexts(a, try panel.linesForTest(60, 40));
    try testing.expectEqualStrings("> w 1 ", lines[4]);
    var found_14 = false;
    for (lines) |line| {
        if (std.mem.eql(u8, line, "\u{2192} row 14")) found_14 = true;
    }
    try testing.expect(found_14);
    // Something that matches nothing.
    for ("zzz") |c| _ = try panel.handleKey(.{ .char = c });
    lines = try lineTexts(a, try panel.linesForTest(60, 40));
    try testing.expectEqualStrings("  No matching entries", lines[6]);
    // Backspace takes it back.
    for (0..3) |_| _ = try panel.handleKey(.backspace);
    lines = try lineTexts(a, try panel.linesForTest(60, 40));
    try testing.expectEqualStrings("> w 1 ", lines[4]);
}

test "P20-A the package's selector hands the chosen value to its hooks and escape cancels" {
    const Probe = struct {
        chosen: [64]u8 = undefined,
        len: usize = 0,
        cancelled: bool = false,
        fn answered(context: *anyopaque, panel: *Panel, answer: Answer) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            switch (answer) {
                .chosen => |value| {
                    @memcpy(self.chosen[0..value.len], value);
                    self.len = value.len;
                },
                .cancelled => self.cancelled = true,
                .submitted => {},
            }
            panel.finish();
        }
    };
    var probe = Probe{};
    var panel = try Panel.create(testing.allocator, .{ .context = &probe, .answered = Probe.answered });
    defer panel.deinit();
    try panel.openPick("Pick", null, &.{ .{ .value = "a", .label = "A" }, .{ .value = "b", .label = "B" } });
    _ = try panel.handleKey(.down);
    try testing.expect(try panel.handleKey(.enter));
    try testing.expectEqualStrings("b", probe.chosen[0..probe.len]);
    // Escape and ctrl+c cancel (`tui.select.cancel`).
    var again = Probe{};
    var second = try Panel.create(testing.allocator, .{ .context = &again, .answered = Probe.answered });
    defer second.deinit();
    try second.openPick("Pick", null, &.{.{ .value = "a", .label = "A" }});
    try testing.expect(try second.handleKey(.esc));
    try testing.expect(again.cancelled);
}

test "P20-A pi's selector renders the menu with the arrow, the multi-line title and the hint" {
    // `ExtensionSelectorComponent` (`extension-selector.js:20-60`).
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var panel = try Panel.create(testing.allocator, null);
    defer panel.deinit();
    try panel.openMenu("Administer worker\nSource: user \u{00B7} Model: acme/m2 \u{00B7} Thinking: default / inherit", &.{ "Change model", "Change thinking level", "Edit system prompt", "Show details", "Done" });
    const rule = try ui.repeat(a, "\u{2500}", 90);
    const lines = try lineTexts(a, try panel.linesForTest(90, 30));
    try expectLines(lines, &.{
        rule,
        "",
        " Administer worker",
        " Source: user \u{00B7} Model: acme/m2 \u{00B7} Thinking: default / inherit",
        "",
        " \u{2192} Change model",
        "   Change thinking level",
        "   Edit system prompt",
        "   Show details",
        "   Done",
        "",
        " \u{2191}\u{2193} navigate  enter select  escape/ctrl+c cancel",
        "",
        rule,
    });
    // j and k move, the ends hold, enter answers with the row.
    _ = try panel.handleKey(.{ .char = 'j' });
    _ = try panel.handleKey(.{ .char = 'j' });
    _ = try panel.handleKey(.up);
    var after = try lineTexts(a, try panel.linesForTest(90, 30));
    try testing.expectEqualStrings(" \u{2192} Change thinking level", after[6]);
    for (0..9) |_| _ = try panel.handleKey(.down);
    after = try lineTexts(a, try panel.linesForTest(90, 30));
    try testing.expectEqualStrings(" \u{2192} Done", after[9]);
}

test "P20-A pi's editor renders the prompt in a rule-bounded box and edits it" {
    // `ExtensionEditorComponent` (`extension-editor.js:21-70`) and
    // `Editor.render` (`editor.js:393-486`).
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Probe = struct {
        text: [128]u8 = undefined,
        len: usize = 0,
        fn answered(context: *anyopaque, panel: *Panel, answer: Answer) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (answer == .submitted) {
                @memcpy(self.text[0..answer.submitted.len], answer.submitted);
                self.len = answer.submitted.len;
            }
            panel.finish();
        }
    };
    var probe = Probe{};
    var panel = try Panel.create(testing.allocator, .{ .context = &probe, .answered = Probe.answered });
    defer panel.deinit();
    try panel.openEdit("Edit 'worker' system prompt", "You are the worker.");
    const rule = try ui.repeat(a, "\u{2500}", 70);
    var lines = try lineTexts(a, try panel.linesForTest(70, 30));
    try expectLines(lines, &.{
        rule,
        "",
        " Edit 'worker' system prompt",
        "",
        rule,
        "You are the worker. ",
        rule,
        "",
        " enter submit  shift+enter/ctrl+j newline  escape/ctrl+c cancel  ctrl+g external editor",
        "",
        rule,
    });
    // Typing, a newline, the cursor keys and the deleting keys.
    for (" Be brief.") |c| _ = try panel.handleKey(.{ .char = c });
    _ = try panel.handleKey(.ctrl_j);
    for ("Second") |c| _ = try panel.handleKey(.{ .char = c });
    _ = try panel.handleKey(.backspace);
    _ = try panel.handleKey(.up);
    _ = try panel.handleKey(.end);
    _ = try panel.handleKey(.{ .char = '!' });
    lines = try lineTexts(a, try panel.linesForTest(70, 30));
    try testing.expectEqualStrings("You are the worker. Be brief.! ", lines[5]);
    try testing.expectEqualStrings("Secon", lines[6]);
    try testing.expect(try panel.handleKey(.enter));
    try testing.expectEqualStrings("You are the worker. Be brief.!\nSecon", probe.text[0..probe.len]);
}

test "P20-A pi's editor shows the lines it hides in its rules" {
    // `createScrollBorder` (`editor.js:185-200`).
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var panel = try Panel.create(testing.allocator, null);
    defer panel.deinit();
    var text: std.ArrayListUnmanaged(u8) = .empty;
    for (0..12) |i| try text.print(a, "line {d}\n", .{i});
    try panel.openEdit("Edit", std.mem.trimEnd(u8, text.items, "\n"));
    const lines = try lineTexts(a, try panel.linesForTest(60, 20));
    // A screen of 20 rows shows max(5, 6) lines of the twelve; the cursor is
    // on the last, so the first six are hidden above.
    try testing.expect(std.mem.indexOf(u8, lines[4], " \u{2191} 6 more ") != null);
    try testing.expectEqualStrings("line 11 ", lines[10]);
    try testing.expectEqualStrings(try ui.repeat(a, "\u{2500}", 60), lines[11]);
}

test "P20-A the dialogs of one panel replace each other without losing the answer" {
    // The package awaits one dialog after another (`subagents-admin.js:380-452`).
    const Probe = struct {
        stage: usize = 0,
        seen: [3][16]u8 = undefined,
        seen_len: [3]usize = .{ 0, 0, 0 },
        fn answered(context: *anyopaque, panel: *Panel, answer: Answer) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            switch (answer) {
                .chosen => |value| {
                    @memcpy(self.seen[self.stage][0..value.len], value);
                    self.seen_len[self.stage] = value.len;
                    self.stage += 1;
                    // The answer points into the dialog that is being replaced.
                    if (self.stage == 1) {
                        panel.openMenu("Second", &.{ "x", "y" }) catch panel.finish();
                    } else {
                        panel.openPick("Third", null, &.{.{ .value = "z", .label = "Z" }}) catch panel.finish();
                    }
                },
                else => panel.finish(),
            }
        }
    };
    var probe = Probe{};
    var panel = try Panel.create(testing.allocator, .{ .context = &probe, .answered = Probe.answered });
    defer panel.deinit();
    try panel.openPick("First", null, &.{.{ .value = "one", .label = "One" }});
    try testing.expect(!(try panel.handleKey(.enter)));
    try testing.expectEqualStrings("one", probe.seen[0][0..probe.seen_len[0]]);
    _ = try panel.handleKey(.down);
    try testing.expect(!(try panel.handleKey(.enter)));
    try testing.expectEqualStrings("y", probe.seen[1][0..probe.seen_len[1]]);
    try testing.expect(try panel.handleKey(.esc));
}
