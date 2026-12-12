//! The settings flow of the owner's `pi-blackhole` 0.5.3 package (row P17,
//! part D): `/blackhole settings` (`src/commands/pi-vcc.ts:63-71`).
//!
//! The package opens pi-base's config flow (`src/pi-base/settings/config-flow.ts`):
//!
//!   1. a scope selector: Display all settings, Configure Global / Project local /
//!      Session settings, Display Changelog (`blackhole-settings.ts:518-538`);
//!   2. "display all": a read-only modal with a tab per layer (Global, Project
//!      Local, Env, Session, Defaults), each row noting the layer that wins;
//!   3. "edit": a scope-locked, buffered modal over the layer's values with a
//!      search line, the rows of `fields()`, the focused row's description, a
//!      key-hint footer and the actions Save, Discard, Reset and Delete, each
//!      behind a confirm.
//!
//! The rows, the labels, the notes, the keys (↑↓ PgUp PgDn move, Enter / Space /
//! ←→ edit, typing searches, Tab and ←→ walk the tabs and actions, Esc closes
//! behind a confirm when something changed) and the persistence are the
//! package's, read from `body.ts`, `render.ts`, `scope-selector.ts` and
//! `config-flow.ts`. The model underneath (`app/blackhole_settings.zig`) is
//! replayed against the package's own `ConfigManager`; this layer is covered by
//! tests of the flows below, not by an oracle.
//!
//! Session settings use the runtime’s per-leaf history store. The shortcuts `ctrl+s` (save) and
//! `ctrl+r` / `alt+r` (reset) are decoded (`body.ts:371-392`, §6 R-12) and go through the same
//! confirms as the Save and Reset actions; a terminal that does not speak the Kitty keyboard
//! protocol still reaches `ctrl+r` / `ctrl+s` through the bare C0 bytes 0x12 / 0x13, and `alt+r`
//! through the ESC-prefixed form. The submenu of an enum with more than four options is still a
//! cycle rather than a submenu (the preset list cycles).
const std = @import("std");
const box = @import("blackhole_box.zig");
const changelog = @import("blackhole_changelog.zig");
const editor = @import("editor.zig");
const fuzzy = @import("fuzzy.zig");
const wc = @import("wcwidth.zig");
const st = @import("../../app/blackhole_settings.zig");

const Allocator = std.mem.Allocator;
pub const Key = editor.Key;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;

pub const Outcome = enum { keep, close, changelog };

const label = "pi-blackhole";

pub const Screen = enum { selector, display, edit };

const Entry = struct {
    id: []const u8,
    text: []const u8,
    available: bool,
    note: ?[]const u8 = null,
};

const Tab = struct { id: []const u8, text: []const u8, layer: st.Layer };

/// The actions row of a modal (`config-flow.ts:414-427`, `:520-523`).
const Action = struct { id: []const u8, text: []const u8, danger: bool = false };
const edit_actions = [_]Action{
    .{ .id = "save", .text = "Save" },
    .{ .id = "discard", .text = "Discard" },
    .{ .id = "reset", .text = "Reset", .danger = true },
    .{ .id = "delete", .text = "Delete", .danger = true },
};
const display_actions = [_]Action{
    .{ .id = "edit", .text = "Edit" },
    .{ .id = "cancel", .text = "Cancel" },
};

/// `createConfirm` (`confirm.ts:20-122`): a normal confirm lists [Confirm,
/// Cancel] with Confirm selected, a danger one [Cancel, Confirm] with Cancel
/// selected.
const Confirm = struct {
    action: []const u8,
    message: []const u8,
    confirm_label: []const u8,
    danger: bool,
    /// The title of the mounted dialog; null keeps the modal's own.
    title: ?[]const u8 = null,
    selected: u8 = 0,

    fn confirmedAt(self: Confirm, index: u8) bool {
        return if (self.danger) index == 1 else index == 0;
    }
};

const Inline = struct {
    buffer: std.ArrayList(u8) = .empty,
    cursor: usize = 0,
};

pub const Flow = struct {
    /// Everything the flow keeps.
    a: Allocator,
    paths: st.Paths,
    env: st.Env,
    screen: Screen = .selector,

    // The selector.
    selector_index: usize = 0,

    // The display and edit modals.
    scope: st.Scope = .global,
    tab_index: usize = 0,
    selected: usize = 0,
    scroll: usize = 0,
    search: std.ArrayList(u8) = .empty,
    /// -1: the field zone; otherwise a stop of the tab-and-action ring.
    ring: i32 = -1,
    values: ObjectMap = .empty,
    initial: ObjectMap = .empty,
    touched: std.StringArrayHashMapUnmanaged(void) = .empty,
    editing: ?Inline = null,
    confirm: ?Confirm = null,
    /// A message under the list: a failed number, a failed save.
    message: ?[]const u8 = null,
    /// What the runtime shows after the flow closes.
    notice: ?[]const u8 = null,
    /// The terminal's height, as `tui.terminal.rows`.
    terminal_rows: usize = 24,

    pub fn init(a: Allocator, paths: st.Paths, env: st.Env) anyerror!Flow {
        return .{ .a = a, .paths = paths, .env = env };
    }

    pub fn takeNotice(self: *Flow) ?[]const u8 {
        const n = self.notice;
        self.notice = null;
        return n;
    }

    // ---- the selector -----------------------------------------------------

    fn selectorEntries(self: *const Flow) [5]Entry {
        return .{
            .{ .id = "display-all", .text = "Display all settings", .available = true },
            .{ .id = "global", .text = "Configure Global settings", .available = true },
            .{ .id = "project", .text = "Configure Project local settings", .available = true },
            .{ .id = "session", .text = "Configure Session settings", .available = self.hasSession(), .note = if (self.hasSession()) null else "(session not initialized)" },
            .{ .id = "changelog", .text = "Display Changelog", .available = true },
        };
    }

    fn availableEntries(self: *const Flow, out: *[5]Entry) []const Entry {
        const all = self.selectorEntries();
        var n: usize = 0;
        for (all) |e| if (e.available) {
            out[n] = e;
            n += 1;
        };
        return out[0..n];
    }

    fn handleSelector(self: *Flow, key: Key) anyerror!Outcome {
        var buf: [5]Entry = undefined;
        const avail = self.availableEntries(&buf);
        switch (key) {
            .esc => return .close,
            .up => self.selector_index = (self.selector_index + avail.len - 1) % avail.len,
            .down => self.selector_index = (self.selector_index + 1) % avail.len,
            .home => self.selector_index = 0,
            .end => self.selector_index = avail.len - 1,
            .enter => return try self.choose(avail[self.selector_index].id),
            .char => |c| {
                if (c == ' ') return try self.choose(avail[self.selector_index].id);
                if (c >= '1' and c <= '9') {
                    const idx = c - '1';
                    if (idx < avail.len) return try self.choose(avail[idx].id);
                }
            },
            else => {},
        }
        return .keep;
    }

    fn choose(self: *Flow, id: []const u8) anyerror!Outcome {
        if (std.mem.eql(u8, id, "changelog")) return .changelog;
        if (std.mem.eql(u8, id, "display-all")) {
            self.screen = .display;
            self.tab_index = 0;
            self.resetCursor();
            return .keep;
        }
        const scope: st.Scope = if (std.mem.eql(u8, id, "global")) .global else if (std.mem.eql(u8, id, "session")) .session else .project;
        try self.openEdit(scope);
        return .keep;
    }

    fn resetCursor(self: *Flow) void {
        self.selected = 0;
        self.scroll = 0;
        self.ring = -1;
        self.message = null;
    }

    // ---- the modals --------------------------------------------------------

    fn layerFor(scope: st.Scope) st.Layer {
        return switch (scope) {
            .global => .global,
            .project => .project,
            .session => .session,
        };
    }

    fn openEdit(self: *Flow, scope: st.Scope) anyerror!void {
        // Never start an editable draft from fallback defaults.
        self.values = st.editValues(self.a, self.paths, self.env, layerFor(scope)) catch |err| {
            self.message = st.problem(err) orelse return err;
            return;
        };
        self.screen = .edit;
        self.scope = scope;
        self.initial = try st.cloneObject(self.a, self.values);
        self.touched = .empty;
        self.search = .empty;
        self.editing = null;
        self.confirm = null;
        self.resetCursor();
    }

    const all_tabs = [_]Tab{
        .{ .id = "global", .text = "Global", .layer = .global },
        .{ .id = "project", .text = "Project Local", .layer = .project },
        .{ .id = "env", .text = "Env", .layer = .env },
        .{ .id = "session", .text = "Session", .layer = .session },
        .{ .id = "defaults", .text = "Defaults", .layer = .defaults },
    };

    fn hasSession(self: *const Flow) bool {
        return if (self.paths.session) |session| session.available() else false;
    }

    fn tabs(self: *const Flow) []const Tab {
        if (self.hasSession()) return &all_tabs;
        return &.{ all_tabs[0], all_tabs[1], all_tabs[2], all_tabs[4] };
    }

    /// The values the shown modal lists: the edited layer, or a tab's layer.
    fn shownValues(self: *Flow, scratch: Allocator) anyerror!ObjectMap {
        if (self.screen == .edit) return self.values;
        const layer = self.tabs()[self.tab_index].layer;
        if (layer == .defaults) return st.defaults(scratch);
        return self.displayLayer(scratch, layer);
    }

    fn displayLayer(self: *Flow, a: Allocator, layer: st.Layer) !ObjectMap {
        return st.layerValues(a, self.paths, self.env, layer) catch |err| {
            self.message = st.problem(err) orelse return err;
            return st.defaults(a);
        };
    }

    fn failed(self: *Flow, err: anyerror) anyerror!Outcome {
        self.message = st.problem(err) orelse return err;
        return .keep;
    }

    fn queryText(self: *const Flow, scratch: Allocator) anyerror![]const u8 {
        const trimmed = std.mem.trim(u8, self.search.items, " \t");
        return std.ascii.allocLowerString(scratch, trimmed);
    }

    /// The fields the search keeps, as indexes into `st.fields`.
    fn visibleFields(self: *const Flow, scratch: Allocator) anyerror![]const usize {
        const query = try self.queryText(scratch);
        var out: std.ArrayList(usize) = .empty;
        for (&st.fields, 0..) |*field, i| {
            if (query.len == 0) {
                try out.append(scratch, i);
                continue;
            }
            const index = try std.ascii.allocLowerString(scratch, try std.fmt.allocPrint(scratch, "{s}\n{s}\n{s}", .{ field.label, field.description, field.key }));
            if (fuzzy.score(query, index) != null) try out.append(scratch, i);
        }
        return out.items;
    }

    fn ringStops(self: *const Flow) usize {
        if (self.screen == .display) return self.tabs().len + display_actions.len;
        return edit_actions.len;
    }

    fn tabCount(self: *const Flow) usize {
        return if (self.screen == .display) self.tabs().len else 0;
    }

    fn actionsOf(self: *const Flow) []const Action {
        return if (self.screen == .display) &display_actions else &edit_actions;
    }

    fn isDirty(self: *const Flow) bool {
        for (&st.fields) |*field| {
            if (!st.deepEqual(self.values.get(field.key), self.initial.get(field.key))) return true;
        }
        return false;
    }

    // ---- keys ---------------------------------------------------------------

    pub fn handleKey(self: *Flow, scratch: Allocator, key: Key) anyerror!Outcome {
        switch (self.screen) {
            .selector => return self.handleSelector(key),
            .display, .edit => return self.handleModal(scratch, key),
        }
    }

    fn handleModal(self: *Flow, scratch: Allocator, key: Key) anyerror!Outcome {
        self.message = null;
        if (self.confirm != null) return self.handleConfirm(key);
        if (self.editing != null) return self.handleEditing(scratch, key);

        // §6 R-12: the package's own keys for the actions the Tab ring already
        // has (`body.ts:371-392`): `ctrl+s` saves the buffered edit and leaves
        // the flow, `ctrl+r` / `alt+r` reset the scope. Both go through the
        // same confirm as Save and Reset (`:343-358`, `config-flow.ts`'s
        // `saveEdit` / `resetEdit`), and a read-only display-all screen answers
        // neither (`body.ts:379`: `if (readOnly) return`).
        if (self.screen != .display) {
            switch (key) {
                .ctrl_s => return try self.fire("save"),
                .ctrl_r, .alt_r => return try self.fire("reset"),
                else => {},
            }
        }


        const visible = try self.visibleFields(scratch);
        const count = visible.len;
        const last = if (count == 0) 0 else count - 1;
        const read_only = self.screen == .display;
        const tab_count = self.tabCount();
        const stops = self.ringStops();
        const actions = self.actionsOf();
        const ring_len: i32 = @intCast(if (read_only) tab_count + actions.len else actions.len);
        _ = stops;

        switch (key) {
            .esc => {
                if (self.ring >= 0) {
                    self.ring = -1;
                } else if (self.search.items.len > 0 and !read_only) {
                    self.search.clearRetainingCapacity();
                    self.selected = 0;
                } else if (!read_only and self.isDirty()) {
                    self.confirm = .{ .action = "discard", .message = "Discard changes?", .confirm_label = "Discard", .danger = true };
                } else return .close;
                return .keep;
            },
            .ctrl_c => {
                if (!read_only and self.isDirty()) {
                    self.confirm = .{ .action = "discard", .message = "Discard changes?", .confirm_label = "Discard", .danger = true };
                    return .keep;
                }
                return .close;
            },
            .tab, .shift_tab => {
                if (ring_len == 0) return .keep;
                const forward = key == .tab;
                if (self.ring < 0) {
                    const start: i32 = if (read_only) @intCast(self.tab_index) else if (forward) -1 else 0;
                    self.ring = @mod(start + (if (forward) @as(i32, 1) else -1), ring_len);
                } else if (read_only and self.ring >= @as(i32, @intCast(tab_count))) {
                    // Stay in the action zone, move the active tab.
                    const t: i32 = @intCast(self.tab_index);
                    const n: i32 = @intCast(tab_count);
                    self.tab_index = @intCast(@mod(t + (if (forward) @as(i32, 1) else -1), n));
                    self.selected = 0;
                    self.scroll = 0;
                    return .keep;
                } else {
                    self.ring = @mod(self.ring + (if (forward) @as(i32, 1) else -1), ring_len);
                }
                if (read_only and self.ring >= 0 and self.ring < @as(i32, @intCast(tab_count)) and @as(usize, @intCast(self.ring)) != self.tab_index) {
                    self.tab_index = @intCast(self.ring);
                    self.selected = 0;
                    self.scroll = 0;
                }
                return .keep;
            },
            .left, .right => {
                if (ring_len > 0 and self.ring >= 0) {
                    const forward = key == .right;
                    if (read_only and tab_count > 0 and actions.len > 0) {
                        if (self.ring < @as(i32, @intCast(tab_count))) {
                            self.ring = if (forward) @intCast(tab_count) else @intCast(tab_count + actions.len - 1);
                        } else {
                            const idx: i32 = self.ring - @as(i32, @intCast(tab_count));
                            const n: i32 = @intCast(actions.len);
                            self.ring = @as(i32, @intCast(tab_count)) + @mod(idx + (if (forward) @as(i32, 1) else -1), n);
                        }
                    } else {
                        self.ring = @mod(self.ring + (if (forward) @as(i32, 1) else -1), ring_len);
                        if (read_only and self.ring < @as(i32, @intCast(tab_count))) {
                            self.tab_index = @intCast(self.ring);
                            self.selected = 0;
                            self.scroll = 0;
                        }
                    }
                    return .keep;
                }
                if (ring_len > 0 and self.ring == -1 and read_only and actions.len > 0) {
                    self.ring = if (key == .right) @intCast(tab_count) else @intCast(tab_count + actions.len - 1);
                    return .keep;
                }
            },
            .up, .down, .page_up, .page_down => {
                self.ring = -1;
                switch (key) {
                    .up => self.selected -|= 1,
                    .down => self.selected = @min(last, self.selected + 1),
                    .page_up => self.selected -|= 5,
                    else => self.selected = @min(last, self.selected + 5),
                }
                return .keep;
            },
            else => {},
        }

        // Enter on a tab goes to the field zone; on an action it fires it.
        if (key == .enter and self.ring >= 0) {
            if (self.ring < @as(i32, @intCast(tab_count))) {
                self.ring = -1;
            } else {
                const idx: usize = @intCast(self.ring - @as(i32, @intCast(tab_count)));
                return try self.fire(actions[idx].id);
            }
        }
        if (read_only) return .keep;

        // The search line.
        switch (key) {
            .backspace => {
                if (self.search.items.len > 0) {
                    _ = self.search.pop();
                    while (self.search.items.len > 0 and (self.search.items[self.search.items.len - 1] & 0xC0) == 0x80) _ = self.search.pop();
                    self.selected = 0;
                    return .keep;
                }
            },
            .ctrl_u => {
                self.search.clearRetainingCapacity();
                self.selected = 0;
                return .keep;
            },
            .ctrl_w => {
                deleteWordBackward(&self.search);
                self.selected = 0;
                return .keep;
            },
            else => {},
        }

        if (count == 0) {
            return self.typeIntoSearch(key);
        }
        const field = &st.fields[visible[@min(self.selected, last)]];
        return self.fieldKey(scratch, field, key);
    }

    fn typeIntoSearch(self: *Flow, key: Key) anyerror!Outcome {
        if (key == .char and key.char >= ' ' and key.char != 0x7f) {
            var buf: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(key.char, &buf) catch return .keep;
            try self.search.appendSlice(self.a, buf[0..len]);
            self.selected = 0;
        }
        return .keep;
    }

    /// A key on a focused field row (`dispatchKey` over the field's renderer).
    fn fieldKey(self: *Flow, scratch: Allocator, field: *const st.Field, key: Key) anyerror!Outcome {
        const current = st.fieldValue(self.values, field);
        switch (field.kind) {
            .toggle => {
                const on = if (current) |c| (c == .bool and c.bool) else false;
                switch (key) {
                    .enter => try self.commit(field.key, .{ .bool = !on }),
                    // `dispatchKey` runs the field's key, then body.ts appends any
                    // printable key to the search line, a space included.
                    .char => |c| {
                        if (c == ' ') try self.commit(field.key, .{ .bool = !on });
                        return self.typeIntoSearch(key);
                    },
                    .left => if (on) try self.commit(field.key, .{ .bool = false }),
                    .right => if (!on) try self.commit(field.key, .{ .bool = true }),
                    else => {},
                }
                return .keep;
            },
            .choice => {
                const options = try st.optionsOf(scratch, field, self.values);
                const shown = if (current) |c| (if (c == .string) c.string else "") else "";
                var idx: usize = 0;
                for (options, 0..) |o, i| if (std.mem.eql(u8, o, shown)) {
                    idx = i;
                };
                // `indexOf` is -1 for an unknown value, so the cycle starts at 0 or the end.
                const known = for (options) |o| {
                    if (std.mem.eql(u8, o, shown)) break true;
                } else false;
                switch (key) {
                    .enter => try self.commit(field.key, .{ .string = try self.a.dupe(u8, options[if (known) (idx + 1) % options.len else 0]) }),
                    .char => |c| {
                        if (c == ' ') try self.commit(field.key, .{ .string = try self.a.dupe(u8, options[if (known) (idx + 1) % options.len else 0]) });
                        return self.typeIntoSearch(key);
                    },
                    .left => {
                        const prev = if (known) (idx + options.len - 1) % options.len else options.len - 1;
                        if (!known or prev != idx) try self.commit(field.key, .{ .string = try self.a.dupe(u8, options[prev]) });
                    },
                    .right => {
                        const next = if (known) (idx + 1) % options.len else 0;
                        if (!known or next != idx) try self.commit(field.key, .{ .string = try self.a.dupe(u8, options[next]) });
                    },
                    else => {},
                }
                return .keep;
            },
            .number => {
                const n: f64 = if (current) |c| (if (st.numberOf(c)) |x| x else 0) else 0;
                switch (key) {
                    .enter => {
                        var edit: Inline = .{};
                        const text = if (isIdle(field) and current == null) "" else st.jsNum(scratch, n);
                        try edit.buffer.appendSlice(self.a, text);
                        edit.cursor = edit.buffer.items.len;
                        self.editing = edit;
                    },
                    .left, .right => if (field.step) |step| {
                        const next = if (key == .right) stepUp(n, step, field.min, field.max) else stepDown(n, step, field.min, field.max);
                        try self.commit(field.key, st.numberValue(next));
                    },
                    .char => |c| if (c == ' ' and field.step != null) {
                        // Space starts an edit on a step field only through Enter.
                    } else return self.typeIntoSearch(key),
                    else => {},
                }
                return .keep;
            },
        }
    }

    fn stepUp(value: f64, step: f64, min: ?f64, max: ?f64) f64 {
        const next = value + step;
        if (max) |m| if (next > m) return min orelse value;
        return next;
    }

    fn stepDown(value: f64, step: f64, min: ?f64, max: ?f64) f64 {
        const prev = value - step;
        if (min) |m| if (prev < m) return max orelse value;
        return prev;
    }

    /// `commitValue`: the value is stored and the key marked touched.
    fn commit(self: *Flow, key: []const u8, value: Value) anyerror!void {
        var copy = self.values;
        try copy.put(self.a, key, value);
        self.values = copy;
        try self.touched.put(self.a, key, {});
    }

    // ---- the inline number editor -------------------------------------------

    fn isIdle(field: *const st.Field) bool {
        return std.mem.eql(u8, field.key, st.idle_key);
    }

    fn handleEditing(self: *Flow, scratch: Allocator, key: Key) anyerror!Outcome {
        const visible = try self.visibleFields(scratch);
        const field = &st.fields[visible[@min(self.selected, visible.len -| 1)]];
        var edit = &self.editing.?;
        switch (key) {
            .esc => self.editing = null,
            .enter => {
                if (isIdle(field) and std.mem.trim(u8, edit.buffer.items, " \t\r\n").len == 0) {
                    try self.touched.put(self.a, field.key, {});
                    _ = self.values.orderedRemove(field.key);
                    self.editing = null;
                    return .keep;
                }
                const parsed = parseNumber(scratch, field, edit.buffer.items) catch |err| {
                    self.message = switch (err) {
                        error.Empty => "Expected a number",
                        error.NotANumber => try std.fmt.allocPrint(self.a, "Not a number: '{s}'", .{edit.buffer.items}),
                        error.NotAnInteger => "Expected an integer",
                        error.TooSmall => try std.fmt.allocPrint(self.a, "Must be ≥ {s}", .{st.jsNum(scratch, field.min.?)}),
                        error.TooLarge => try std.fmt.allocPrint(self.a, "Must be ≤ {s}", .{st.jsNum(scratch, field.max.?)}),
                        error.OutOfMemory => return error.OutOfMemory,
                    };
                    return .keep;
                };
                self.editing = null;
                try self.commit(field.key, st.numberValue(parsed));
            },
            .left => edit.cursor = prevBoundary(edit.buffer.items, edit.cursor),
            .right => edit.cursor = nextBoundary(edit.buffer.items, edit.cursor),
            .home => edit.cursor = 0,
            .end => edit.cursor = edit.buffer.items.len,
            .backspace => {
                if (edit.cursor > 0) {
                    const at = prevBoundary(edit.buffer.items, edit.cursor);
                    edit.buffer.replaceRangeAssumeCapacity(at, edit.cursor - at, &.{});
                    edit.cursor = at;
                }
            },
            .delete => {
                if (edit.cursor < edit.buffer.items.len) {
                    const to = nextBoundary(edit.buffer.items, edit.cursor);
                    edit.buffer.replaceRangeAssumeCapacity(edit.cursor, to - edit.cursor, &.{});
                }
            },
            .ctrl_u => {
                edit.buffer.clearRetainingCapacity();
                edit.cursor = 0;
            },
            .ctrl_w => {
                var tmp: std.ArrayList(u8) = .empty;
                try tmp.appendSlice(scratch, edit.buffer.items[0..edit.cursor]);
                deleteWordBackward(&tmp);
                const rest = edit.buffer.items[edit.cursor..];
                var joined: std.ArrayList(u8) = .empty;
                try joined.appendSlice(self.a, tmp.items);
                try joined.appendSlice(self.a, rest);
                edit.cursor = tmp.items.len;
                edit.buffer = joined;
            },
            .char => |c| if (c >= ' ' and c != 0x7f) {
                var buf: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(c, &buf) catch return .keep;
                try edit.buffer.insertSlice(self.a, edit.cursor, buf[0..len]);
                edit.cursor += len;
            },
            else => {},
        }
        return .keep;
    }

    const ParseError = error{ Empty, NotANumber, NotAnInteger, TooSmall, TooLarge, OutOfMemory };

    /// The number field's commit rules (`string.ts:445-466`).
    fn parseNumber(arena: Allocator, field: *const st.Field, buffer: []const u8) ParseError!f64 {
        _ = arena;
        const trimmed = std.mem.trim(u8, buffer, " \t\r\n");
        if (trimmed.len == 0) return error.Empty;
        const n = st.jsNumber(trimmed) orelse return error.NotANumber;
        if (!std.math.isFinite(n)) return error.NotANumber;
        if ((field.integer or isIdle(field)) and @floor(n) != n) return error.NotAnInteger;
        if (field.min) |min| if (n < min) return error.TooSmall;
        if (field.max) |max| if (n > max) return error.TooLarge;
        return n;
    }

    // ---- actions and confirms ----------------------------------------------

    fn fire(self: *Flow, id: []const u8) anyerror!Outcome {
        if (std.mem.eql(u8, id, "cancel")) return .close;
        if (std.mem.eql(u8, id, "edit")) {
            const layer = self.tabs()[self.tab_index].layer;
            const scope: st.Scope = switch (layer) {
                .project => .project,
                .session => .session,
                else => .global,
            };
            // An Env or Defaults tab asks for a scope; the global one stands in.
            try self.openEdit(scope);
            return .keep;
        }
        const scope_label = self.scope.label();
        if (std.mem.eql(u8, id, "save")) {
            self.confirm = .{ .action = "save", .message = try std.fmt.allocPrint(self.a, "Really save to {s}?", .{scope_label}), .confirm_label = "Save", .danger = false, .title = try std.fmt.allocPrint(self.a, "Save to {s}", .{scope_label}) };
        } else if (std.mem.eql(u8, id, "discard")) {
            self.confirm = .{ .action = "discard", .message = "Discard changes?", .confirm_label = "Discard", .danger = true };
        } else if (std.mem.eql(u8, id, "reset")) {
            self.confirm = .{ .action = "reset", .message = try std.fmt.allocPrint(self.a, "Really reset {s} to defaults?", .{scope_label}), .confirm_label = "Reset", .danger = true };
        } else if (std.mem.eql(u8, id, "delete")) {
            self.confirm = .{ .action = "delete", .message = try std.fmt.allocPrint(self.a, "Really delete the {s} config file?", .{scope_label}), .confirm_label = "Delete", .danger = true };
        }
        return .keep;
    }

    fn handleConfirm(self: *Flow, key: Key) anyerror!Outcome {
        const c = &self.confirm.?;
        switch (key) {
            .up, .left => c.selected = 1 - c.selected,
            .down, .right => c.selected = 1 - c.selected,
            .esc, .ctrl_c => self.confirm = null,
            .enter => return try self.settle(c.confirmedAt(c.selected)),
            .char => |ch| {
                if (ch == ' ') return try self.settle(c.confirmedAt(c.selected));
                if (ch == '1') return try self.settle(c.confirmedAt(0));
                if (ch == '2') return try self.settle(c.confirmedAt(1));
                if (ch == 'y' or ch == 'Y') return try self.settle(true);
                if (ch == 'n' or ch == 'N') return try self.settle(false);
            },
            else => {},
        }
        return .keep;
    }

    /// Run the confirmed action (`saveEdit`, `discardEdit`, `resetEdit`, `deleteEdit`).
    fn settle(self: *Flow, confirmed: bool) anyerror!Outcome {
        const action = self.confirm.?.action;
        self.confirm = null;
        if (!confirmed) return .keep;
        var scratch_state = std.heap.ArenaAllocator.init(self.a);
        defer scratch_state.deinit();
        const scratch = scratch_state.allocator();
        if (std.mem.eql(u8, action, "discard")) return .close;
        if (std.mem.eql(u8, action, "save")) {
            const validated = try st.validate(self.a, self.values, self.env);
            const result = st.save(self.a, self.paths, self.scope, validated) catch |err| return self.failed(err);
            if (result.created and self.scope == .project) {
                self.notice = try std.fmt.allocPrint(self.a, "Project config written to {s}", .{result.path});
            }
            self.touched = .empty;
            return .close;
        }
        if (std.mem.eql(u8, action, "reset") or std.mem.eql(u8, action, "delete")) {
            if (std.mem.eql(u8, action, "reset")) {
                st.resetScope(scratch, self.paths, self.scope) catch |err| return self.failed(err);
            } else {
                st.deleteScope(scratch, self.paths, self.scope) catch |err| return self.failed(err);
            }
            // Refresh an editable draft, never the merged display values. A
            // failed reload must leave neither a stale override nor defaults
            // available for a subsequent Save.
            self.values = st.editValues(self.a, self.paths, self.env, layerFor(self.scope)) catch |err| {
                self.screen = .selector;
                self.touched = .empty;
                self.resetCursor();
                return self.failed(err);
            };
            self.initial = try st.cloneObject(self.a, self.values);
            self.touched = .empty;
        }
        return .keep;
    }

    // ---- rendering ----------------------------------------------------------

    pub fn render(self: *Flow, scratch: Allocator, width: usize) anyerror![]box.Row {
        return switch (self.screen) {
            .selector => self.renderSelector(scratch, width),
            .display, .edit => self.renderModal(scratch, width),
        };
    }

    fn hintLine(arena: Allocator, hints: []const [2][]const u8) anyerror!box.Row {
        var out: std.ArrayList(box.Span) = .empty;
        for (hints, 0..) |h, i| {
            if (i > 0) try out.append(arena, .{ .text = " · ", .tone = .dim });
            try out.append(arena, .{ .text = h[0], .tone = .accent });
            try out.append(arena, .{ .text = " ", .tone = .text });
            try out.append(arena, .{ .text = h[1], .tone = .dim });
        }
        return .{ .spans = out.items };
    }

    fn renderSelector(self: *Flow, scratch: Allocator, width: usize) anyerror![]box.Row {
        const entries = self.selectorEntries();
        var avail_buf: [5]Entry = undefined;
        const avail = self.availableEntries(&avail_buf);
        const inner = box.frameContentWidth(width);
        var body: std.ArrayList(box.Row) = .empty;
        try body.append(scratch, try box.single(scratch, try repeatStr(scratch, "─", inner), .dim));
        if (self.message) |message| try body.append(scratch, try box.single(scratch, message, .warning));
        for (entries, 0..) |entry, i| {
            if (i > 0) try body.append(scratch, try box.single(scratch, "", .text));
            var avail_index: ?usize = null;
            for (avail, 0..) |a, k| if (std.mem.eql(u8, a.id, entry.id)) {
                avail_index = k;
            };
            const selected = entry.available and avail_index.? == self.selector_index;
            const num = if (avail_index != null and avail.len <= 9) try std.fmt.allocPrint(scratch, "{d}. ", .{avail_index.? + 1}) else "";
            const tone: box.Tone = if (!entry.available) .dim else if (selected) .text else .muted;
            var spans: std.ArrayList(box.Span) = .empty;
            try spans.append(scratch, if (selected) .{ .text = "▌ ", .tone = .accent } else .{ .text = "  " });
            try spans.append(scratch, .{ .text = try std.fmt.allocPrint(scratch, "{s}{s}", .{ num, entry.text }), .tone = tone });
            if (entry.note) |note| {
                try spans.append(scratch, .{ .text = " " });
                try spans.append(scratch, .{ .text = note, .tone = .dim });
            }
            try body.append(scratch, .{ .spans = spans.items });
        }
        try body.append(scratch, try box.single(scratch, "", .text));
        var hints: std.ArrayList([2][]const u8) = .empty;
        try hints.append(scratch, .{ "↑↓", "select" });
        if (avail.len > 1 and avail.len <= 9) try hints.append(scratch, .{ try std.fmt.allocPrint(scratch, "1-{d}", .{avail.len}), "choose" });
        if (avail.len > 2) try hints.append(scratch, .{ "home/end", "top/bottom" });
        try hints.append(scratch, .{ "enter/space", "confirm" });
        try hints.append(scratch, .{ "esc", "cancel" });
        var hint_row = try hintLine(scratch, hints.items);
        hint_row.spans = try std.mem.concat(scratch, box.Span, &.{ &.{.{ .text = "  ", .tone = .muted }}, hint_row.spans });
        try body.append(scratch, hint_row);
        return box.frame(scratch, body.items, width, .{ .title = label, .subtitle = "Configure settings for " ++ label });
    }

    fn jsValueText(arena: Allocator, v: ?Value) anyerror![]const u8 {
        const value = v orelse return "undefined";
        return switch (value) {
            .null => "null",
            .bool => |b| if (b) "true" else "false",
            .integer, .float => st.jsNum(arena, st.numberOf(value).?),
            .string => |s| s,
            else => "[object]",
        };
    }

    /// `valueNote` of edit mode (`config-flow.ts:208-214`) and `displayValueNote`
    /// (`:584-610`).
    fn valueNote(self: *Flow, scratch: Allocator, inspection: *const st.Inspection, field: *const st.Field) anyerror!?[]const u8 {
        const winner = inspection.effectiveWinner(field.key) orelse return null;
        if (self.screen == .edit) {
            const scope_layer = layerFor(self.scope);
            if (winner == scope_layer) return null;
            if (self.touched.contains(field.key)) return null;
            return try std.fmt.allocPrint(scratch, "(from {s})", .{winner.label()});
        }
        const tab = self.tabs()[self.tab_index];
        if (tab.layer == .env) {
            var var_name: ?[]const u8 = null;
            for (st.env_vars) |pair| if (std.mem.eql(u8, pair[0], field.key)) {
                var_name = pair[1];
            };
            if (var_name) |name| {
                const set = if (self.env.get(name)) |raw| std.mem.trim(u8, raw, " \t").len > 0 else false;
                if (!set) return try std.fmt.allocPrint(scratch, "({s}: unset)", .{name});
                return if (winner == .env) try std.fmt.allocPrint(scratch, "({s}) ▸ effective", .{name}) else try std.fmt.allocPrint(scratch, "({s})", .{name});
            }
        }
        if (winner == tab.layer) return "▸ effective";
        return try std.fmt.allocPrint(scratch, "(from {s})", .{winner.label()});
    }

    fn renderValue(self: *Flow, scratch: Allocator, field: *const st.Field, value: ?Value, selected: bool, editing: bool, spans: *std.ArrayList(box.Span)) anyerror!void {
        switch (field.kind) {
            .toggle => {
                const on = if (value) |v| (v == .bool and v.bool) else false;
                const tone: box.Tone = if (on) (if (selected) .accent else .success) else (if (selected) .accent else .muted);
                try spans.append(scratch, .{ .text = "[" });
                try spans.append(scratch, .{ .text = if (on) "✓" else " ", .tone = tone });
                try spans.append(scratch, .{ .text = "] " });
                try spans.append(scratch, .{ .text = if (on) "on" else "off", .tone = tone });
            },
            .choice => {
                const text = if (value) |v| (if (v == .string) v.string else "") else "";
                try spans.append(scratch, .{ .text = try st.optionLabel(scratch, field, text), .tone = if (selected) .accent else .muted });
            },
            .number => {
                if (editing) {
                    const edit = self.editing.?;
                    try spans.append(scratch, .{ .text = edit.buffer.items[0..edit.cursor], .tone = .accent });
                    const rest = edit.buffer.items[edit.cursor..];
                    const cut = if (rest.len > 0) nextBoundary(rest, 0) else 0;
                    try spans.append(scratch, .{ .text = if (cut > 0) rest[0..cut] else " ", .tone = .inverse });
                    try spans.append(scratch, .{ .text = rest[cut..], .tone = .accent });
                    return;
                }
                if (isIdle(field) and (value == null or st.numberOf(value) == 0)) {
                    try spans.append(scratch, .{ .text = if (value == null) "Inherit" else "Disabled", .tone = if (selected) .accent else .muted });
                    return;
                }
                const text = if (value) |v| (if (st.numberOf(v)) |n| st.jsNum(scratch, n) else try jsValueText(scratch, v)) else "undefined";
                try spans.append(scratch, .{ .text = text, .tone = if (selected) .text else .muted });
            },
        }
    }

    /// `renderRow` (`render.ts:247-307`).
    fn renderRow(self: *Flow, scratch: Allocator, field: *const st.Field, value: ?Value, note: ?[]const u8, width: usize, selected: bool) anyerror!box.Row {
        const label_alloc = @min(55, @max(28, width / 2));
        const label_text = try box.truncateText(scratch, field.label, label_alloc, "…");
        const pad_n = @max(1, label_alloc -| wc.strwidth(label_text));
        var spans: std.ArrayList(box.Span) = .empty;
        try spans.append(scratch, if (selected) .{ .text = "▌ ", .tone = .accent } else .{ .text = "  " });
        try spans.append(scratch, .{ .text = label_text, .tone = if (selected) .text else .muted });
        try spans.append(scratch, .{ .text = try repeatStr(scratch, " ", pad_n) });
        try self.renderValue(scratch, field, value, selected, selected and self.editing != null, &spans);
        if (field.kind == .choice) {
            // `valueDescriptions` of an enum would follow; the package gives none.
        }
        if (note) |n| {
            try spans.append(scratch, .{ .text = " " });
            try spans.append(scratch, .{ .text = n, .tone = .dim });
        }
        var row: box.Row = .{ .spans = spans.items, .selected = selected };
        if (selected) row = try box.padRow(scratch, row, width);
        row.selected = selected;
        return row;
    }

    fn descriptionRows(self: *Flow, scratch: Allocator, field: *const st.Field, value: ?Value, width: usize, out: *std.ArrayList(box.Row)) anyerror!void {
        // The imported table preserves the package catalogue. Explain what
        // this worker actually does, including the distinction from zero.
        var desc: []const u8 = if (isIdle(field))
            "Limit waits for headers and response data. Enter 0 to disable. Clear the field to inherit."
        else
            field.description;
        if (field.kind == .number) {
            var parts: std.ArrayList([]const u8) = .empty;
            if (field.min != null and field.max != null) {
                try parts.append(scratch, try std.fmt.allocPrint(scratch, "range: {s} to {s}", .{ st.jsNum(scratch, field.min.?), st.jsNum(scratch, field.max.?) }));
            } else if (field.min) |min| {
                try parts.append(scratch, try std.fmt.allocPrint(scratch, "min: {s}", .{st.jsNum(scratch, min)}));
            } else if (field.max) |max| {
                try parts.append(scratch, try std.fmt.allocPrint(scratch, "max: {s}", .{st.jsNum(scratch, max)}));
            }
            if (field.integer or isIdle(field)) try parts.append(scratch, "integer only");
            if (parts.items.len > 0) {
                const suffix = try std.fmt.allocPrint(scratch, "({s})", .{try std.mem.join(scratch, ", ", parts.items)});
                desc = if (desc.len > 0) try std.fmt.allocPrint(scratch, "{s} {s}", .{ desc, suffix }) else suffix;
            }
        }
        if (desc.len > 0) {
            try out.append(scratch, try box.single(scratch, "", .text));
            var it = @import("wrap.zig").wrapIter(desc, @max(1, width -| 4));
            while (it.next()) |line| try out.append(scratch, try box.single(scratch, try std.fmt.allocPrint(scratch, "  {s}", .{line}), .muted));
        }
        if (field.kind == .toggle and field.on_description.len > 0) {
            const on = if (value) |v| (v == .bool and v.bool) else false;
            try out.append(scratch, try box.single(scratch, "", .text));
            try out.append(scratch, try box.single(scratch, try std.fmt.allocPrint(scratch, "  {s}", .{if (on) field.on_description else field.off_description}), .accent));
        }
        if (st.validateFieldValue(scratch, field, self.values, value)) |warning| {
            try out.append(scratch, try box.single(scratch, "", .text));
            try out.append(scratch, try box.single(scratch, try std.fmt.allocPrint(scratch, "  ⚠ {s}", .{warning}), .warning));
        }
    }

    fn rowHints(field: *const st.Field, value: ?Value, editing: bool, hints: *std.ArrayList([2][]const u8), a: Allocator) anyerror!void {
        if (editing) {
            try hints.appendSlice(a, &.{ .{ "enter", "save" }, .{ "esc", "cancel" }, .{ "←/→", "move" }, .{ "ctrl+w", "delete word" }, .{ "ctrl+u", "clear" } });
            return;
        }
        switch (field.kind) {
            .toggle => {
                const on = if (value) |v| (v == .bool and v.bool) else false;
                try hints.appendSlice(a, &.{ .{ "enter/space", if (on) "turn off" else "turn on" }, .{ "←/→", "toggle" } });
            },
            .choice => try hints.appendSlice(a, &.{ .{ "enter/space", "cycle" }, .{ "←/→", "prev/next" } }),
            .number => if (field.step != null) {
                try hints.appendSlice(a, &.{ .{ "enter", "edit" }, .{ "←/→", "step" } });
            } else {
                try hints.append(a, .{ "enter", "edit" });
            },
        }
    }

    fn renderModal(self: *Flow, scratch: Allocator, width: usize) anyerror![]box.Row {
        const read_only = self.screen == .display;
        const content_width = box.frameContentWidth(width);
        const inner = box.responsiveInnerRows(self.terminal_rows, 45, 14);
        const shown = try self.shownValues(scratch);
        const inspection = st.inspect(scratch, self.paths, self.env) catch |err| blk: {
            const message = st.problem(err) orelse return err;
            if (self.message == null) self.message = message;
            break :blk st.Inspection{ .winners = .empty, .global = null, .project = null, .env_keys = &.{} };
        };
        const visible = try self.visibleFields(scratch);
        const count = visible.len;
        self.selected = if (count == 0) 0 else @min(self.selected, count - 1);

        if (self.confirm) |c| return self.renderConfirm(scratch, width, inner, c);

        const actions = self.actionsOf();
        // The footer: a divider and one or two hint rows; the actions: a divider and a row.
        var footer: std.ArrayList(box.Row) = .empty;
        var line1: std.ArrayList([2][]const u8) = .empty;
        var line2: std.ArrayList([2][]const u8) = .empty;
        const tab_count = self.tabCount();
        if (tab_count > 0 or actions.len > 0) try line1.append(scratch, .{ "tab/shift+tab", "cycle" });
        if (self.ring >= 0 and !read_only) try line1.append(scratch, .{ "←/→", "navigate" });
        try line1.append(scratch, .{ "↑↓", "move" });
        if (read_only and tab_count > 0 and actions.len > 0) try line1.append(scratch, .{ "← →", "navigate" });
        if (!read_only and self.editing == null) {
            if (self.search.items.len == 0) {
                try line1.append(scratch, .{ "type", "to search" });
            } else {
                try line1.append(scratch, .{ "ctrl+w", "delete word" });
                try line1.append(scratch, .{ "ctrl+u", "clear" });
            }
        }
        const focused: ?*const st.Field = if (count > 0) &st.fields[visible[self.selected]] else null;
        const ring_on_action = self.ring >= @as(i32, @intCast(tab_count)) and self.ring < @as(i32, @intCast(tab_count + actions.len));
        if (ring_on_action) {
            try line2.append(scratch, .{ "enter", "trigger action" });
        } else if (!read_only) {
            if (focused) |f| try rowHints(f, shown.get(f.key), self.editing != null, &line2, scratch);
        }
        if (!read_only and self.search.items.len > 0 and self.editing == null) {
            try line2.append(scratch, .{ "esc", "clear search" });
        } else if (!read_only and self.isDirty()) {
            try line2.append(scratch, .{ "esc", "confirm →" });
        } else {
            try line2.append(scratch, .{ "esc", "close" });
        }
        try footer.append(scratch, try hintLine(scratch, line1.items));
        if (line2.items.len > 1 or !std.mem.eql(u8, line2.items[0][0], "esc")) try footer.append(scratch, try hintLine(scratch, line2.items));
        const footer_height = 1 + footer.items.len;
        const bottom_height = footer_height + 2;
        const body_inner = inner -| bottom_height;

        // The body.
        var lines: std.ArrayList(box.Row) = .empty;
        if (read_only) {
            try lines.append(scratch, try self.renderTabBar(scratch, content_width));
            try lines.append(scratch, try box.single(scratch, "", .text));
            try lines.append(scratch, try box.single(scratch, try repeatStr(scratch, "─", content_width), .dim));
        } else {
            const cursor = box.Span{ .text = " ", .tone = .inverse };
            var bar: std.ArrayList(box.Span) = .empty;
            try bar.append(scratch, .{ .text = " > " });
            if (self.search.items.len == 0) {
                try bar.append(scratch, cursor);
                try bar.append(scratch, .{ .text = "Search settings...", .tone = .muted });
            } else {
                try bar.append(scratch, .{ .text = self.search.items, .tone = if (count > 0) .text else .warning });
                try bar.append(scratch, cursor);
            }
            try lines.append(scratch, try box.padRow(scratch, .{ .spans = bar.items }, content_width));
            try lines.append(scratch, try box.single(scratch, "", .text));
            try lines.append(scratch, try box.single(scratch, try repeatStr(scratch, "─", content_width), .dim));
        }
        // The path note.
        const path_note = try self.pathNote(scratch);
        if (path_note.len > 0) try lines.append(scratch, try box.single(scratch, try box.truncateText(scratch, path_note, content_width, "…"), .dim));
        // The package raises a failed number or save through `ctx.ui.notify(..., "error")`,
        // a toast outside the modal; pz shows it above the list, where the frame cannot cut it.
        if (self.message) |m| try lines.append(scratch, try box.single(scratch, try std.fmt.allocPrint(scratch, "⚠ {s}", .{m}), .warning));

        const desc_estimate: usize = if (focused != null) 2 else 0;
        const visible_list_rows = @max(3, body_inner -| lines.items.len -| 2 -| desc_estimate);
        if (self.selected < self.scroll) self.scroll = self.selected else if (self.selected >= self.scroll + visible_list_rows) self.scroll = self.selected + 1 - visible_list_rows;

        if (count == 0) {
            if (self.search.items.len > 0) {
                try lines.append(scratch, try box.spans(scratch, &.{
                    .{ .text = "  No matching settings for '", .tone = .muted },
                    .{ .text = self.search.items, .tone = .warning },
                    .{ .text = "'. (press esc or ctrl+u to clear)", .tone = .muted },
                }));
            } else {
                try lines.append(scratch, try box.single(scratch, "  No settings available in this tab.", .muted));
            }
        } else {
            if (self.scroll > 0) try lines.append(scratch, try box.single(scratch, try std.fmt.allocPrint(scratch, "  ↑ {d} earlier", .{self.scroll}), .dim));
            const end = @min(count, self.scroll + visible_list_rows);
            for (self.scroll..end) |slot| {
                const field = &st.fields[visible[slot]];
                const note = try self.valueNote(scratch, &inspection, field);
                try lines.append(scratch, try self.renderRow(scratch, field, st.fieldValue(shown, field), note, content_width, slot == self.selected));
            }
            if (count > end) try lines.append(scratch, try box.single(scratch, try std.fmt.allocPrint(scratch, "  ↓ {d} more", .{count - end}), .dim));
            if (focused) |f| try self.descriptionRows(scratch, f, st.fieldValue(shown, f), content_width, &lines);
        }
        while (lines.items.len < body_inner) try lines.append(scratch, try box.single(scratch, "", .text));

        // The title, with the unsaved marker.
        const title = if (read_only)
            label
        else if (self.isDirty())
            try std.fmt.allocPrint(scratch, "{s} — {s} ● Unsaved", .{ label, self.scope.label() })
        else
            try std.fmt.allocPrint(scratch, "{s} — {s}", .{ label, self.scope.label() });
        var framed: std.ArrayList(box.Row) = .empty;
        try framed.appendSlice(scratch, try box.frame(scratch, lines.items, width, .{ .title = title, .fixed_inner_rows = body_inner }));
        const bottom_border = framed.pop().?;
        const bottom_padding = framed.pop().?;
        try framed.append(scratch, try sideRow(scratch, try box.single(scratch, try repeatStr(scratch, "─", content_width), .dim), content_width));
        for (footer.items) |row| {
            const padded = try box.spans(scratch, &.{ .{ .text = "  " }, .{ .text = try box.rowText(scratch, row), .tone = .dim } });
            _ = padded;
            var spans: std.ArrayList(box.Span) = .empty;
            try spans.append(scratch, .{ .text = "  " });
            try spans.appendSlice(scratch, row.spans);
            try framed.append(scratch, try sideRow(scratch, .{ .spans = spans.items }, content_width));
        }
        try framed.append(scratch, try sideRow(scratch, try box.single(scratch, try repeatStr(scratch, "─", content_width), .dim), content_width));
        var cells: std.ArrayList(box.Span) = .empty;
        for (actions, 0..) |action, i| {
            if (i > 0) try cells.append(scratch, .{ .text = " " });
            const focus = self.ring - @as(i32, @intCast(tab_count)) == @as(i32, @intCast(i));
            const text = try std.fmt.allocPrint(scratch, " {s} ", .{action.text});
            try cells.append(scratch, .{ .text = text, .tone = if (focus) .inverse_accent else if (action.danger) .warning else .accent });
        }
        try framed.append(scratch, try sideRow(scratch, .{ .spans = cells.items }, content_width));
        try framed.append(scratch, bottom_padding);
        try framed.append(scratch, bottom_border);
        return framed.items;
    }

    fn sideRow(arena: Allocator, row: box.Row, content_width: usize) anyerror!box.Row {
        const padded = try box.padRow(arena, row, content_width);
        var spans: std.ArrayList(box.Span) = .empty;
        try spans.append(arena, .{ .text = "│", .tone = .border });
        try spans.append(arena, .{ .text = " " });
        try spans.appendSlice(arena, padded.spans);
        try spans.append(arena, .{ .text = " " });
        try spans.append(arena, .{ .text = "│", .tone = .border });
        return .{ .spans = spans.items };
    }

    fn pathNote(self: *Flow, scratch: Allocator) anyerror![]const u8 {
        if (self.screen == .edit) return self.noteFor(scratch, self.scope);
        return switch (self.tabs()[self.tab_index].layer) {
            .global => try self.noteFor(scratch, .global),
            .project => try self.noteFor(scratch, .project),
            .env => "environment variables (read-only)",
            .defaults => "built-in defaults",
            .session => "session history",
        };
    }

    /// `scopeSources` (`config-manager.ts:685-737`): the path of an existing
    /// file, else the note.
    fn noteFor(self: *Flow, scratch: Allocator, scope: st.Scope) anyerror![]const u8 {
        if (scope == .session) return "session history";
        const dir = self.paths.dirOf(scope) orelse return "(nonexistent — will be created on save)";
        if (st.fileExists(scratch, dir)) return std.fs.path.join(scratch, &.{ dir, st.config_file });
        return "(nonexistent — will be created on save)";
    }

    fn renderTabBar(self: *Flow, scratch: Allocator, width: usize) anyerror!box.Row {
        var cells: std.ArrayList(box.Span) = .empty;
        for (self.tabs(), 0..) |tab, i| {
            if (i > 0) try cells.append(scratch, .{ .text = " " });
            const focused = self.ring == @as(i32, @intCast(i));
            if (i == self.tab_index) {
                try cells.append(scratch, .{ .text = try std.fmt.allocPrint(scratch, " {s} {s} ", .{ if (focused) "▶" else "▸", tab.text }), .tone = .inverse_accent });
            } else if (focused) {
                try cells.append(scratch, .{ .text = try std.fmt.allocPrint(scratch, " ▶ {s} ", .{tab.text}), .tone = .inverse_accent });
            } else {
                try cells.append(scratch, .{ .text = try std.fmt.allocPrint(scratch, "   {s} ", .{tab.text}), .tone = .accent });
            }
        }
        return box.padRow(scratch, .{ .spans = cells.items }, width);
    }

    /// The confirm dialog (`confirm.ts`): the message and two buttons.
    fn renderConfirm(self: *Flow, scratch: Allocator, width: usize, inner: usize, c: Confirm) anyerror![]box.Row {
        var lines: std.ArrayList(box.Row) = .empty;
        try lines.append(scratch, try box.single(scratch, "", .text));
        var message_lines = @import("wrap.zig").wrapIter(c.message, @max(1, box.frameContentWidth(width) -| 2));
        while (message_lines.next()) |raw| {
            try lines.append(scratch, try box.single(scratch, try std.fmt.allocPrint(scratch, "  {s}", .{raw}), if (c.danger) .warning else .text));
        }
        try lines.append(scratch, try box.single(scratch, "", .text));
        const names = if (c.danger) [2][]const u8{ "Cancel", c.confirm_label } else [2][]const u8{ c.confirm_label, "Cancel" };
        for (names, 0..) |name, i| {
            const selected = c.selected == i;
            var spans: std.ArrayList(box.Span) = .empty;
            try spans.append(scratch, if (selected) .{ .text = "▌ ", .tone = .accent } else .{ .text = "  " });
            try spans.append(scratch, .{ .text = try std.fmt.allocPrint(scratch, "{d}. {s}", .{ i + 1, name }), .tone = if (selected) .text else .muted });
            var row: box.Row = .{ .spans = spans.items, .selected = selected };
            if (selected) row = try box.padRow(scratch, row, box.frameContentWidth(width));
            row.selected = selected;
            try lines.append(scratch, row);
        }
        try lines.append(scratch, try box.single(scratch, "", .text));
        var hint = try hintLine(scratch, &.{ .{ "↑↓", "select" }, .{ "1-2/y/n", "choose" }, .{ "enter/space", "confirm" }, .{ "esc", "cancel" } });
        hint.spans = try std.mem.concat(scratch, box.Span, &.{ &.{.{ .text = "  ", .tone = .muted }}, hint.spans });
        try lines.append(scratch, hint);
        const title = c.title orelse try std.fmt.allocPrint(scratch, "{s} — {s}", .{ label, self.scope.label() });
        return box.frame(scratch, lines.items, width, .{ .title = title, .fixed_inner_rows = inner });
    }
};

fn repeatStr(arena: Allocator, piece: []const u8, n: usize) anyerror![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (0..n) |_| try out.appendSlice(arena, piece);
    return out.items;
}

fn prevBoundary(s: []const u8, from: usize) usize {
    var i = from;
    if (i == 0) return 0;
    i -= 1;
    while (i > 0 and (s[i] & 0xC0) == 0x80) i -= 1;
    return i;
}

fn nextBoundary(s: []const u8, from: usize) usize {
    var i = from;
    if (i >= s.len) return s.len;
    i += 1;
    while (i < s.len and (s[i] & 0xC0) == 0x80) i += 1;
    return i;
}

/// `deleteWordBackward` (`inline-edit.ts`): trailing spaces, then the word.
fn deleteWordBackward(list: *std.ArrayList(u8)) void {
    var n = list.items.len;
    while (n > 0 and list.items[n - 1] == ' ') n -= 1;
    while (n > 0 and list.items[n - 1] != ' ') n -= 1;
    list.shrinkRetainingCapacity(n);
}
