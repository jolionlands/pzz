//! Project-grouped session browser. Row strings and their order belong to the caller.
const std = @import("std");
const iog = @import("iog");
const files_widget = @import("files_widget.zig");
const editor = @import("editor.zig");
const FolderPicker = @import("session_folders.zig").Picker;
const grapheme = @import("grapheme.zig");
const wc = @import("wcwidth.zig");
const wrapIter = @import("wrap.zig").wrapIter;
const frame = @import("frame.zig");
const ui = @import("subagents_ui.zig");
const presence = @import("../../app/center_presence.zig");
const pathsEqual = @import("../../core/worktree.zig").pathsEqual;

pub const Row = struct {
    peer_label: ?[]const u8 = null,
    phase: ?presence.Phase = null,
    limit: ?presence.RequestClock.Limit = null,
    activity_ms: ?i64 = null,
    last_outcome: ?presence.Outcome = null,
    sid: []const u8 = "",
    session_dir: []const u8 = "",
    title: []const u8,
    project: []const u8,
    updated: []const u8 = "",
    current: bool = false,
    from_store: bool = false,
    working: bool = false,
    live_state: ?presence.State = null,
    owner_pid: ?u32 = null,
    question_id: ?presence.QuestionId = null,
    model: []const u8 = "",
    last_message: []const u8 = "",
    tokens: []const u8 = "",
};

pub const Outcome = union(enum) { keep, close, scope, open: usize, new_session: []const u8 };
pub fn sameSession(row: Row, dir: []const u8, sid: []const u8) bool {
    return presence.samePathText(row.sid, sid) and sameDir(row.session_dir, dir);
}

fn sameDir(left: []const u8, right: []const u8) bool {
    return pathsEqual(left, right) or presence.samePathText(left, right);
}
const Filter = enum {
    all,
    needs_you,
    working,
    ready,
    saved,

    fn forRow(row: Row) Filter {
        if (row.live_state) |s| return switch (s) {
            .ready => .ready,
            .working => .working,
            .needs_you => .needs_you,
        };
        if (row.current) return if (row.working) .working else .ready;
        return .saved;
    }

    fn label(self: Filter) []const u8 {
        return switch (self) {
            .all => "All",
            .needs_you => "Needs you",
            .working => "Working",
            .ready => "Ready",
            .saved => "Saved",
        };
    }
};
const filters = std.enums.values(Filter);
const Entry = union(enum) { project: usize, session: usize };

pub const Center = struct {
    alloc: std.mem.Allocator,
    base: []const Row,
    rows: []Row,
    snapshot: ?std.heap.ArenaAllocator = null,
    records: []presence.Record = &.{},
    record_rows: []const ?usize = &.{},
    snapshot_project: []const u8 = "",
    snapshot_all: ?bool = null,
    reindex_needed: bool = false,
    restore_selection: ?Row = null,
    order: []usize,
    entries: []Entry,
    count: usize = 0,
    counts: [filters.len]usize = @splat(0),
    all_projects: bool = false,
    loading: bool = false,
    current_state: ?presence.State = null,
    filter: Filter = .all,
    query: std.ArrayList(u8) = .empty,
    searching: bool = false,
    sel: usize = 0,
    first: usize = 0,
    page: usize = 1,
    detail_only: bool = false,
    help_open: bool = false,
    folders: ?FolderPicker = null,
    help_offset: usize = 0,
    detail_offset: usize = 0,
    scroll_max: usize = 0,
    narrow: bool = false,

    pub fn init(alloc: std.mem.Allocator, rows: []const Row) !Center {
        var self = try initRows(alloc, rows, try alloc.dupe(Row, rows));
        self.rebuild(null);
        return self;
    }

    // Takes ownership of rows. The caller chooses the initial view or inherits
    // the previous one after a presence change, filtering the list only once.
    fn initRows(alloc: std.mem.Allocator, base: []const Row, rows: []Row) !Center {
        errdefer alloc.free(rows);
        const order = try alloc.alloc(usize, rows.len);
        errdefer alloc.free(order);
        const entries = try alloc.alloc(Entry, try std.math.mul(usize, rows.len, 2));
        for (order, 0..) |*index, i| index.* = i;
        std.mem.sortUnstable(usize, order, @as([]const Row, rows), groupOrder);
        return .{ .alloc = alloc, .base = base, .rows = rows, .order = order, .entries = entries };
    }

    fn groupOrder(rows: []const Row, a: usize, b: usize) bool {
        return switch (std.mem.order(u8, rows[a].project, rows[b].project)) {
            .lt => true,
            .gt => false,
            .eq => a < b,
        };
    }

    pub fn deinit(self: *Center) void {
        if (self.folders) |*picker| picker.deinit();
        self.query.deinit(self.alloc);
        self.alloc.free(self.entries);
        self.alloc.free(self.order);
        self.alloc.free(self.rows);
        if (self.snapshot) |*arena| arena.deinit();
    }

    fn selected(self: *const Center) ?usize {
        if (self.sel >= self.count) return null;
        return self.entries[self.sel].session;
    }

    fn rebuild(self: *Center, previous: ?usize) void {
        self.count = 0;
        self.first = 0;
        self.sel = 0;
        self.counts = @splat(0);
        var project: ?[]const u8 = null;
        for (self.order) |idx| {
            const row = self.visibleRow(idx);
            if (!matchesQuery(self.rows[idx], self.query.items)) continue;
            self.counts[@backingInt(Filter.all)] += 1;
            const bucket = Filter.forRow(row);
            self.counts[@backingInt(bucket)] += 1;
            if (self.filter != .all and self.filter != bucket) continue;
            if (project == null or !std.mem.eql(u8, project.?, row.project)) {
                self.entries[self.count] = .{ .project = idx };
                self.count += 1;
                project = row.project;
            }
            if (self.sel == 0 or previous == idx or (previous == null and row.current)) self.sel = self.count;
            self.entries[self.count] = .{ .session = idx };
            self.count += 1;
        }
    }

    pub fn inheritView(self: *Center, previous: *Center) !void {
        try self.query.ensureTotalCapacity(self.alloc, previous.query.items.len);
        self.query.clearRetainingCapacity();
        self.query.appendSliceAssumeCapacity(previous.query.items);
        self.searching = previous.searching;
        self.filter = previous.filter;
        self.help_open = previous.help_open;
        self.help_offset = previous.help_offset;
        self.current_state = previous.current_state;
        var found: ?usize = null;
        const pending = if (self.all_projects == previous.all_projects) previous.restore_selection else null;
        const desired = pending orelse if (previous.selected()) |idx| previous.rows[idx] else null;
        if (desired) |selected_row| {
            for (self.rows, 0..) |row, i| {
                if (sameSession(row, selected_row.session_dir, selected_row.sid) or (selected_row.current and row.current)) {
                    found = i;
                    break;
                }
            }
        }
        self.rebuild(found);
        if (found != null and self.selected() == found) {
            self.detail_only = previous.detail_only;
            self.detail_offset = previous.detail_offset;
        } else {
            self.detail_only = false;
            self.detail_offset = 0;
        }
        self.first = @min(previous.first, self.sel);
        // Both index and presence refresh replace the center. Transfer the already
        // loaded directory only after all fallible work on the replacement.
        if (self.folders) |*picker| picker.deinit();
        self.folders = previous.folders;
        previous.folders = null;
    }

    fn visibleRow(self: *const Center, idx: usize) Row {
        var row = self.rows[idx];
        if (row.current) row.live_state = self.current_state;
        if (row.peer_label) |label| {
            row.title = label;
            row.last_message = "";
        }
        return row;
    }

    pub fn setCurrentStatus(self: *Center, state: presence.State) void {
        if (self.current_state == state) return;
        const selected_idx = self.selected();
        self.current_state = state;
        const first = self.first;
        self.rebuild(selected_idx);
        if (selected_idx != self.selected()) {
            self.detail_only = false;
            self.detail_offset = 0;
        }
        self.first = @min(first, self.sel);
    }

    pub fn owner(self: *const Center, idx: usize) ?presence.Record {
        const row = self.rows[idx];
        const pid = row.owner_pid orelse return null;
        for (self.records) |rec| {
            if (rec.pid == pid and sameSession(row, rec.session_dir, rec.sid)) return rec;
        }
        return null;
    }

    // Activity does not affect grouping, filtering, search or selection. Replay
    // the accepted overlays in scan order so a higher priority owner still wins.
    pub fn hasCountdown(self: *const Center) bool {
        const start = @min(self.first, self.count);
        for (self.entries[start..@min(start +| self.page, self.count)]) |entry| {
            switch (entry) {
                .session => |idx| if (activeLimit(self.rows[idx]) != null) return true,
                .project => {},
            }
        }
        return false;
    }

    fn updateProgress(self: *Center, records: []const presence.Record) void {
        for (self.records, records, self.record_rows) |*old, new, idx| {
            old.phase = new.phase;
            old.limit = new.limit;
            old.activity_ms = new.activity_ms;
            old.last_outcome = new.last_outcome;
            const row = &self.rows[idx orelse continue];
            row.phase = new.phase;
            row.limit = new.limit;
            row.activity_ms = new.activity_ms;
            row.last_outcome = new.last_outcome;
        }
    }

    /// Copy the scan's strings when rebuilding the snapshot. Progress alone
    /// costs one pass over live records to compare and one to apply.
    pub fn applyPresence(self: *Center, records: []const presence.Record, project: []const u8, all_projects: bool) !bool {
        if (self.snapshot_all == all_projects and sameDir(self.snapshot_project, project) and self.records.len == records.len) {
            var changed = false;
            for (self.records, records) |old, new| {
                if (old.pid != new.pid or old.window != new.window or old.window_pid != new.window_pid or
                    !std.meta.eql(old.wezterm, new.wezterm) or !std.mem.eql(u8, old.terminal_title, new.terminal_title) or
                    !std.meta.eql(old.question_id, new.question_id) or old.state != new.state or !presence.samePathText(old.sid, new.sid) or !sameDir(old.session_dir, new.session_dir) or
                    !sameDir(old.project, new.project) or
                    !std.mem.eql(u8, old.title, new.title)) break;
                if (old.phase != new.phase or !std.meta.eql(old.limit, new.limit) or old.activity_ms != new.activity_ms or old.last_outcome != new.last_outcome) changed = true;
            } else {
                // Validate the whole scan before mutating the current snapshot.
                if (changed) self.updateProgress(records);
                return changed;
            }
        }
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        errdefer arena.deinit();
        const a = arena.allocator();
        const snapshot_project = try a.dupe(u8, project);
        const snapshot = try a.dupe(presence.Record, records);
        const record_rows = try a.alloc(?usize, records.len);
        @memset(record_rows, null);
        var rows = try std.ArrayList(Row).initCapacity(self.alloc, self.base.len + records.len);
        defer rows.deinit(self.alloc);
        rows.appendSliceAssumeCapacity(self.base);
        for (snapshot, record_rows) |*rec, *idx| {
            rec.sid = try a.dupe(u8, rec.sid);
            rec.session_dir = try a.dupe(u8, rec.session_dir);
            rec.project = try a.dupe(u8, rec.project);
            rec.title = try a.dupe(u8, rec.title);
            rec.terminal_title = try a.dupe(u8, rec.terminal_title);
            if (rec.pid == presence.currentPid() or (!all_projects and !sameDir(rec.project, project))) continue;
            const label = if (rec.title.len != 0)
                try files_widget.sanitizeTerminalLabel(a, rec.title)
            else
                try std.fmt.allocPrint(a, "Session {s}", .{rec.sid[rec.sid.len -| 8 ..]});
            for (rows.items, 0..) |*row, i| {
                if (!sameSession(row.*, rec.session_dir, rec.sid)) continue;
                if (!row.current and (row.live_state == null or priority(rec.state) > priority(row.live_state.?))) {
                    idx.* = i;
                    row.live_state = rec.state;
                    row.owner_pid = rec.pid;
                    row.peer_label = label;
                    row.phase = rec.phase;
                    row.limit = rec.limit;
                    row.activity_ms = rec.activity_ms;
                    row.last_outcome = rec.last_outcome;
                    row.question_id = rec.question_id;
                }
                break;
            } else {
                idx.* = rows.items.len;
                rows.appendAssumeCapacity(.{
                    .sid = rec.sid,
                    .session_dir = rec.session_dir,
                    .project = rec.project,
                    .title = label,
                    .phase = rec.phase,
                    .limit = rec.limit,
                    .activity_ms = rec.activity_ms,
                    .last_outcome = rec.last_outcome,
                    .live_state = rec.state,
                    .owner_pid = rec.pid,
                    .question_id = rec.question_id,
                });
            }
        }
        var restore: ?Row = null;
        if (self.filter == .all and self.snapshot_all == all_projects and sameDir(self.snapshot_project, project)) {
            const preferred = self.restore_selection orelse if (self.selected()) |idx|
                (if (idx >= self.base.len) self.rows[idx] else null)
            else
                null;
            if (preferred) |peer| {
                for (rows.items[self.base.len..]) |row| {
                    if (sameSession(row, peer.session_dir, peer.sid)) break;
                } else restore = .{
                    .sid = try a.dupe(u8, peer.sid),
                    .session_dir = try a.dupe(u8, peer.session_dir),
                    .project = "",
                    .title = "",
                };
            }
        }
        var next = try initRows(self.alloc, self.base, try rows.toOwnedSlice(self.alloc));
        errdefer next.deinit();
        next.records = snapshot;
        next.record_rows = record_rows;
        next.snapshot_project = snapshot_project;
        next.snapshot_all = all_projects;
        next.reindex_needed = self.reindex_needed;
        if (!next.reindex_needed and self.snapshot_all == all_projects and sameDir(self.snapshot_project, project)) {
            // A peer that started after this index may now have a transcript.
            // Only its disappearance warrants an asynchronous transcript scan.
            for (self.rows[self.base.len..]) |old| {
                for (next.rows[self.base.len..]) |new| {
                    if (sameSession(old, new.session_dir, new.sid)) break;
                } else {
                    next.reindex_needed = true;
                    break;
                }
            }
        }
        next.all_projects = all_projects;
        try next.inheritView(self);
        next.snapshot = arena;
        next.restore_selection = restore;
        next.loading = self.loading;
        next.narrow = self.narrow;
        next.page = self.page;
        self.deinit();
        self.* = next;
        return true;
    }

    fn priority(state: presence.State) u2 {
        return switch (state) {
            .ready => 0,
            .working => 1,
            .needs_you => 2,
        };
    }

    fn changeFilter(self: *Center, back: bool) void {
        self.restore_selection = null;
        const selected_idx = self.selected();
        const i: usize = @backingInt(self.filter);
        self.filter = filters[(i + if (back) filters.len - 1 else @as(usize, 1)) % filters.len];
        self.rebuild(selected_idx);
        self.detail_offset = 0;
        if (self.selected() == null) self.detail_only = false;
    }

    fn move(self: *Center, down: bool, distance: usize) void {
        self.restore_selection = null;
        if (self.count == 0) return;
        const before = self.sel;
        const dest = if (down) @min(self.count - 1, self.sel +| distance) else self.sel -| distance;
        // A project label always precedes a session, and entry zero is a label.
        self.sel = if (self.entries[dest] == .session) dest else if (!down and dest > 0) dest - 1 else dest + 1;
        if (before != self.sel) self.detail_offset = 0;
    }

    fn refilter(self: *Center) void {
        self.restore_selection = null;
        self.detail_only = false;
        self.rebuild(self.selected());
    }

    pub fn paste(self: *Center, text: []const u8) !void {
        if (self.help_open) return;
        if (self.folders) |*picker| return picker.paste(text);
        const view = std.unicode.Utf8View.init(text) catch return;
        if (text.len == 0) return;
        try self.query.ensureUnusedCapacity(self.alloc, text.len);
        var it = view.iterator();
        var separator = false;
        while (it.nextCodepointSlice()) |bytes| {
            const cp = std.unicode.utf8Decode(bytes) catch unreachable;
            if (cp <= ' ' or (cp >= 0x7f and cp <= 0x9f)) {
                separator = true;
                continue;
            }
            if (separator and self.query.items.len != 0 and self.query.items[self.query.items.len - 1] != ' ') self.query.appendAssumeCapacity(' ');
            self.query.appendSliceAssumeCapacity(bytes);
            separator = false;
        }
        self.searching = true;
        self.refilter();
    }

    pub fn handleKey(self: *Center, key: editor.Key) !Outcome {
        if (self.folders) |*picker| {
            switch (key) {
                .esc => {
                    if (picker.cancelAddress()) return .keep;
                    picker.deinit();
                    self.folders = null;
                },
                .ctrl_c => return .close,
                else => if (try picker.keypress(self.alloc, key)) |path| return .{ .new_session = path },
            }
            return .keep;
        }
        if (self.help_open) {
            switch (key) {
                .esc, .left => self.help_open = false,
                .ctrl_c => return .close,
                .char => |cp| if (cp == '?') {
                    self.help_open = false;
                },
                .up => self.help_offset -|= 1,
                .down => self.help_offset = @min(self.scroll_max, self.help_offset +| 1),
                else => _ = self.pageDocument(&self.help_offset, key),
            }
            return .keep;
        }
        if (self.detail_only and self.pageDocument(&self.detail_offset, key)) return .keep;
        switch (key) {
            .esc => if (self.detail_only) {
                self.detail_only = false;
            } else if (self.searching) {
                self.searching = false;
                self.query.clearRetainingCapacity();
                self.refilter();
            } else return .close,
            .left => if (self.detail_only) {
                self.detail_only = false;
            } else return .close,
            .ctrl_c => return .close,
            .ctrl_g => {
                self.restore_selection = null;
                return .scope;
            },
            .ctrl_f => {
                self.searching = true;
                self.detail_only = false;
            },
            .char => |cp| {
                if (!self.searching and !self.detail_only and cp == 'n') {
                    self.folders = .{};
                    try self.folders.?.open(self.alloc, ".");
                    return .keep;
                }
                if (!self.searching and cp == '?') {
                    self.help_open = true;
                    self.help_offset = 0;
                    return .keep;
                }
                if (!self.searching and cp == 'g') {
                    self.restore_selection = null;
                    return .scope;
                }
                if (!self.searching and cp == '/') {
                    self.searching = true;
                    self.detail_only = false;
                } else if (cp >= ' ' and (cp < 0x7f or cp > 0x9f)) {
                    var bytes: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(cp, &bytes) catch return .keep;
                    try self.query.appendSlice(self.alloc, bytes[0..n]);
                    self.searching = true;
                    self.refilter();
                }
            },
            .backspace => if (self.searching) {
                self.query.shrinkRetainingCapacity(grapheme.lastClusterStart(self.query.items));
                self.refilter();
            },
            .ctrl_u => if (self.searching) {
                self.query.clearRetainingCapacity();
                self.refilter();
            },
            .right => if (!self.detail_only and self.selected() != null) {
                self.detail_only = true;
                self.detail_offset = 0;
            },
            .tab => self.changeFilter(false),
            .shift_tab => self.changeFilter(true),
            .up => self.move(false, 1),
            .down => self.move(true, 1),
            .home => self.move(false, self.count),
            .end => self.move(true, self.count),
            .page_up => self.move(false, self.page),
            .page_down => self.move(true, self.page),
            .enter => if (self.selected()) |idx| return .{ .open = idx },
            else => {},
        }
        return .keep;
    }

    fn pageDocument(self: *const Center, offset: *usize, key: editor.Key) bool {
        switch (key) {
            .page_up => offset.* -|= self.page,
            .page_down => offset.* = @min(self.scroll_max, offset.* +| self.page),
            .home => offset.* = 0,
            .end => offset.* = self.scroll_max,
            else => return false,
        }
        return true;
    }

    pub fn render(self: *Center, frm: *frame.Frame, x: usize, y: usize, width: usize, height: usize) !void {
        const w = @min(width, frm.w -| x);
        const h = @min(height, frm.h -| y);
        if (w == 0 or h == 0) return;
        const right = x + w;
        const bottom = y + h;
        for (y..bottom) |line| try ui.clearRow(frm, x, line, w);
        const start = x + @intFromBool(w >= 40);
        self.narrow = w < 84;
        if (self.folders) |*picker| return picker.render(frm, start, y, right, bottom);
        if (self.help_open) {
            _ = try ui.put(frm, start, y, right, "Dashboard shortcuts", ui.style(.bold));
            if (h < 2) return;
            self.page = @max(1, h -| 2);
            self.scroll_max = try drawDocument(frm, start, y + 1, right, bottom - 1, null, &self.help_offset);
            _ = try ui.put(frm, start, bottom - 1, right, "Esc back   PgUp/PgDn scroll", ui.style(.muted));
            return;
        }
        if (self.detail_only) {
            if (self.selected()) |idx| {
                const end = if (h > 1) bottom - 1 else bottom;
                self.page = @max(1, end - y);
                self.scroll_max = try drawDocument(frm, start, y, right, end, self.visibleRow(idx), &self.detail_offset);
                if (h > 1) _ = try ui.put(frm, start, bottom - 1, right, "Esc list  PgUp/PgDn scroll  Enter open", ui.style(.muted));
                return;
            }
            self.detail_only = false;
        }
        _ = try ui.put(frm, start, y, right, "Agent command center", ui.style(.bold));
        const scope_hint = if (self.searching)
            (if (self.all_projects) "Ctrl+G this project" else "Ctrl+G all projects")
        else if (self.all_projects) "g this project" else "g all projects";
        if (w >= 58) {
            _ = try ui.put(frm, start + 22, y, right, "Group: Project", ui.style(.muted));
            _ = try ui.put(frm, start + 39, y, right, scope_hint, ui.style(.accent));
        } else if (w >= 38) {
            _ = try ui.put(frm, start + 22, y, right, scope_hint, ui.style(.accent));
        }
        if (h < 2) return;
        var col = start;
        var buf: [48]u8 = undefined;
        for (filters) |f| {
            if (w < 54 and f != self.filter) continue;
            const text = try std.fmt.bufPrint(&buf, "{s} {d}", .{ f.label(), self.counts[@backingInt(f)] });
            var style = ui.style(if (self.filter == f) .bold else .muted);
            style.underline = self.filter == f;
            col += try ui.put(frm, col, y + 1, right, text, style);
            col += 2;
        }
        if (self.loading) _ = try ui.put(frm, col, y + 1, right, "Loading sessions...", ui.style(.muted));
        if (h < 3) return;
        const rule = ui.style(.border);
        if (self.searching) {
            const label_width = try ui.put(frm, start, y + 2, right, "Search: ", ui.style(.accent));
            const field = start + label_width;
            const available = right -| field;
            var query = self.query.items;
            if (query.len > available) {
                var cols = wc.strwidth(query);
                while (cols > available and query.len != 0) {
                    const next = grapheme.clusterEnd(query, 0);
                    cols -= wc.strwidth(query[0..next]);
                    query = query[next..];
                }
            }
            _ = try ui.put(frm, field, y + 2, right, query, ui.style(.bold));
        } else for (x..right) |i| try frm.set(i, y + 2, 0x2500, rule);
        if (h < 4) return;
        const footer = if (self.searching)
            "Esc clear   ↑↓ move   Tab filter   Enter open"
        else if (w < 54)
            "n new  ? help  / search  → details"
        else
            "n new   ? help   / search   → details   Tab filter   Enter open   Esc back";
        _ = try ui.put(frm, start, bottom - 1, right, footer, ui.style(.muted));
        if (h < 6) return;
        const top = y + 3;
        const end = bottom - 1;
        const split = if (self.narrow) right else x + w * 2 / 3;
        self.page = @max(1, end - top - 1);
        const list_end = split - @intFromBool(!self.narrow);
        const wide_list = list_end - start >= 45;
        self.first = @min(self.first, self.sel);
        self.first = @max(self.first, (self.sel + 1) -| self.page);
        const timed = self.hasCountdown();
        const separate_limit = timed and list_end - start >= 56;
        const title_end = if (separate_limit) list_end - 33 else if (wide_list) list_end - 22 else list_end;
        const now = if (timed) presence.RequestClock.now() else 0;
        _ = try ui.put(frm, start + 2, top, title_end, "Sessions", ui.style(.muted));
        if (wide_list) {
            _ = try ui.put(frm, title_end + 1, top, list_end, "Status", ui.style(.muted));
            if (separate_limit) _ = try ui.put(frm, list_end - 21, top, list_end - 11, "Timeout", ui.style(.muted));
            _ = try ui.put(frm, list_end - 10, top, list_end, if (timed and !separate_limit) "Time" else "Updated", ui.style(.muted));
        }
        if (self.count == 0) {
            _ = try ui.put(frm, start, top + 1, list_end, if (self.query.items.len > 0) "No matching sessions" else "No sessions in this view", ui.style(.dim));
        } else {
            for (self.entries[self.first..@min(self.first + self.page, self.count)], 0..) |entry, offset| {
                const line = top + 1 + offset;
                switch (entry) {
                    .project => |idx| _ = try ui.put(frm, start, line, list_end, projectName(self.rows[idx]), ui.style(.muted)),
                    .session => |idx| {
                        const row = self.visibleRow(idx);
                        const focus = self.sel == self.first + offset;
                        const style = if (focus) frame.Style{ .inverse = true, .bold = true } else ui.style(.text);
                        if (focus) for (x..list_end) |i| try frm.set(i, line, ' ', style);
                        _ = try ui.put(frm, start, line, title_end, if (focus) "›" else " ", style);
                        const seconds = if (activeLimit(row)) |limit| limit.secondsLeft(now) else null;
                        var timer_buf: [16]u8 = undefined;
                        const timer = if (seconds) |left| countdown(&timer_buf, left) else null;
                        const timer_style = if (focus) style else if ((seconds orelse 11) <= 10) ui.style(.warning) else ui.style(.accent);
                        const status_style = if (focus) style else statusStyle(row);
                        if (!wide_list and !row.current and row.live_state != null and title_end -| start >= 24) {
                            const both = timer != null and title_end - start >= 34;
                            const end_title = if (both) title_end - 20 else title_end - 10;
                            _ = try ui.put(frm, start + 2, line, end_title, row.title, style);
                            if (both or timer == null) _ = try ui.put(frm, end_title + 1, line, end_title + 10, status(row), status_style);
                            if (timer) |text| _ = try ui.put(frm, title_end - 9, line, title_end, text, timer_style);
                        } else _ = try ui.put(frm, start + 2, line, title_end, row.title, style);
                        if (wide_list) {
                            _ = try ui.put(frm, title_end + 1, line, title_end + 11, status(row), status_style);
                            if (timer) |text| {
                                const timer_x = if (separate_limit) list_end - 21 else list_end - 10;
                                _ = try ui.put(frm, timer_x, line, timer_x + 10, text, timer_style);
                            }
                            if (separate_limit or timer == null) {
                                var age: [32]u8 = undefined;
                                _ = try ui.put(frm, list_end - 10, line, list_end, activity(row, &age, iog.unixMilli()), if (focus) style else ui.style(.muted));
                            }
                        }
                    },
                }
            }
        }
        if (!self.narrow) {
            for (top..end) |line| try frm.set(split, line, 0x2502, rule);
            if (self.selected()) |idx| _ = try drawDocument(frm, split + 2, top, right, end, self.visibleRow(idx), null);
        }
    }
};

fn matchesQuery(row: Row, query: []const u8) bool {
    var words = std.mem.tokenizeAny(u8, query, " \t\r\n");
    while (words.next()) |word| {
        if (std.ascii.findIgnoreCase(row.peer_label orelse "", word) == null and
            std.ascii.findIgnoreCase(row.title, word) == null and
            std.ascii.findIgnoreCase(row.project, word) == null and
            std.ascii.findIgnoreCase(row.last_message, word) == null) return false;
    }
    return true;
}

fn projectName(row: Row) []const u8 {
    return if (row.project.len > 0) row.project else "Unknown project";
}

fn activeLimit(row: Row) ?presence.RequestClock.Limit {
    if (row.current or row.live_state != .working) return null;
    return if (row.phase == .waiting or row.phase == .streaming) row.limit else null;
}

fn countdown(buf: *[16]u8, seconds: u64) []const u8 {
    if (seconds == 0) return "Due now";
    for ([_]u64{ 1, 60, 3600, 86400 }, "smhd") |unit, suffix| {
        const value = (seconds - 1) / unit + 1;
        if (value <= 999) return std.fmt.bufPrint(buf, "{d}{c} left", .{ value, suffix }) catch unreachable;
    }
    return ">999 days";
}

fn activity(row: Row, buf: []u8, now: i64) []const u8 {
    if (row.current or row.live_state == null) return row.updated;
    const at = row.activity_ms orelse return "unknown";
    if (now < at) return "unknown";
    const seconds = @divTrunc(now -| at, 1000);
    const value = if (seconds < 60) seconds else if (seconds < 3600) @divTrunc(seconds, 60) else @divTrunc(seconds, 3600);
    const unit: []const u8 = if (seconds < 60) "s" else if (seconds < 3600) "m" else "h";
    return std.fmt.bufPrint(buf, "{d}{s} ago", .{ value, unit }) catch "unknown";
}

fn status(row: Row) []const u8 {
    if (row.live_state == .working) if (row.phase) |phase| return switch (phase) {
        .waiting => "Waiting",
        .streaming => "Streaming",
        .tool => "Tool",
        .retry => "Retry",
        .memory => "Memory",
    };
    return Filter.forRow(row).label();
}

fn statusStyle(row: Row) frame.Style {
    return ui.style(switch (Filter.forRow(row)) {
        .needs_you => .warning,
        .working => .success,
        .ready => .accent,
        else => .muted,
    });
}

const Document = struct {
    frm: ?*frame.Frame,
    x: usize,
    top: usize,
    right: usize,
    height: usize,
    skip: usize,
    count_all: bool,
    line: usize = 0,

    fn put(self: *Document, text: []const u8, style: frame.Style) !void {
        if (self.frm) |frm| {
            if (self.line >= self.skip and self.line - self.skip < self.height) {
                _ = try ui.put(frm, self.x, self.top + self.line - self.skip, self.right, text, style);
            }
        }
        self.line += 1;
    }

    fn wrapped(self: *Document, text: []const u8, style: frame.Style) !void {
        var it = wrapIter(text, self.right - self.x);
        while (self.count_all or self.line < self.height) {
            try self.put(it.next() orelse break, style);
        }
    }

    fn draw(self: *Document, selected: ?Row) !void {
        const row = selected orelse {
            for ([_][]const u8{
                "/ or Ctrl+F   Search sessions",
                "n   Start a new session in a folder",
                "Tab / Shift+Tab   Change status filter",
                "G or Ctrl+G   Switch project scope",
                "Up / Down   Select session",
                "Right   Expand session details",
                "PgUp / PgDn   Page list or details",
                "Home / End   Jump to top or bottom",
                "Enter   Open session or answer question",
                "Esc   Back or clear search",
                "Ctrl+C   Close dashboard",
            }) |line| try self.wrapped(line, ui.style(.text));
            return;
        };
        try self.put("Session details", ui.style(.bold));
        self.line += 1;
        try self.wrapped(row.title, ui.style(.accent_bold));
        if (row.current) {
            var buf: [48]u8 = undefined;
            try self.put(try std.fmt.bufPrint(&buf, "{s}  This session", .{status(row)}), statusStyle(row));
        } else try self.put(status(row), statusStyle(row));
        if (!row.current and row.live_state != null) {
            var buf: [32]u8 = undefined;
            if (activeLimit(row)) |limit| {
                var time: [16]u8 = undefined;
                const seconds = limit.secondsLeft(presence.RequestClock.now());
                try self.put(if (limit.idle) "Idle timeout" else "Request timeout", ui.style(.muted));
                try self.put(countdown(&time, seconds), if (seconds <= 10) ui.style(.warning) else ui.style(.accent));
            }
            try self.put("Last activity", ui.style(.muted));
            try self.put(activity(row, &buf, iog.unixMilli()), ui.style(.text));
            if (row.last_outcome) |last| try self.wrapped(if (last == .timeout) "Last issue: timed out" else "Last issue: aborted", ui.style(.warning));
        }
        if (!row.current and row.live_state == .needs_you) {
            try self.wrapped(if (row.question_id != null) "Enter to answer" else "Review in the owning terminal", ui.style(.muted));
        }
        for ([_][]const u8{ "Project", if (row.live_state != null) "Saved" else "Updated", "Model", "Tokens", "Message preview" }, [_][]const u8{ projectName(row), row.updated, row.model, row.tokens, row.last_message }) |label, value| {
            if (value.len == 0) continue;
            self.line += 1;
            try self.put(label, ui.style(.muted));
            try self.wrapped(value, ui.style(.text));
        }
    }
};

/// A nonzero offset may need clamping after a resize or a live session refresh.
fn drawDocument(frm: *frame.Frame, x: usize, top: usize, right: usize, end: usize, row: ?Row, scroll: ?*usize) !usize {
    if (right <= x or end <= top) return 0;
    var doc: Document = .{ .frm = frm, .x = x, .top = top, .right = right, .height = end - top, .skip = 0, .count_all = scroll != null };
    if (scroll) |offset| if (offset.* != 0) {
        doc.frm = null;
        try doc.draw(row);
        offset.* = @min(offset.*, doc.line -| doc.height);
        doc.skip = offset.*;
        doc.line = 0;
        doc.frm = frm;
    };
    try doc.draw(row);
    return doc.line -| doc.height;
}

const test_rows = [_]Row{
    .{ .title = "Past work", .project = "Zeta", .updated = "4h ago" },
    .{ .title = "Live work", .project = "Alpha", .current = true, .model = "model-name", .last_message = "A note about the selected task." },
    .{ .title = "Older work", .project = "Alpha" },
};

test "command center searches titles, projects and previews across status and index changes" {
    const a = std.testing.allocator;
    const rows = [_]Row{
        .{ .sid = "other", .title = "Later", .project = "East", .last_message = "Other" },
        .{ .sid = "issue", .title = "Fix renderer", .project = "West", .last_message = "Resolve flicker" },
    };
    var center = try Center.init(a, &rows);
    defer center.deinit();
    _ = try center.handleKey(.{ .char = '/' });
    try center.paste("WEST\nREND\tFlick");
    try std.testing.expectEqualStrings("WEST REND Flick", center.query.items);
    try std.testing.expectEqual(@as(usize, 1), center.counts[@backingInt(Filter.saved)]);
    try std.testing.expectEqualStrings("issue", center.rows[(try center.handleKey(.enter)).open].sid);
    _ = try center.handleKey(.shift_tab);
    var indexed = try Center.init(a, &rows);
    defer indexed.deinit();
    try indexed.inheritView(&center);
    const live = presence.Record{ .pid = 1, .session_dir = "", .sid = "issue", .project = "West", .state = .working };
    _ = try indexed.applyPresence(&.{live}, "West", false);
    try std.testing.expect((try indexed.handleKey(.enter)) == .keep);
    try std.testing.expectEqual(@as(usize, 1), indexed.counts[@backingInt(Filter.working)]);
    try std.testing.expectEqualStrings("WEST REND Flick", indexed.query.items);
    var frm = try frame.Frame.init(a, 100, 12);
    defer frm.deinit(a);
    try indexed.render(&frm, 0, 0, frm.w, frm.h);
    try std.testing.expect(hasText(&frm, "No matching sessions"));
    try std.testing.expect(hasText(&frm, "Search: WEST REND Flick"));
    _ = try indexed.handleKey(.tab);
    try std.testing.expectEqualStrings("issue", indexed.rows[(try indexed.handleKey(.enter)).open].sid);
    try std.testing.expect((try indexed.handleKey(.ctrl_g)) == .scope);
    _ = try indexed.handleKey(.{ .char = 'g' });
    try std.testing.expect(std.mem.endsWith(u8, indexed.query.items, "g"));
    _ = try indexed.handleKey(.esc);
    try std.testing.expect(!indexed.searching);
    try std.testing.expectEqual(rows.len, indexed.counts[@backingInt(Filter.all)]);
    try std.testing.expect((try indexed.handleKey(.esc)) == .close);
}

test "command center edits pasted graphemes and preserves the selected matching session" {
    const a = std.testing.allocator;
    const rows = [_]Row{
        .{ .sid = "one", .title = "First task", .project = "East" },
        .{ .sid = "two", .title = "Second task", .project = "West" },
    };
    var center = try Center.init(a, &rows);
    defer center.deinit();
    _ = try center.handleKey(.end);
    _ = try center.handleKey(.{ .char = 't' });
    try center.paste("ask");
    try std.testing.expectEqualStrings("two", center.rows[(try center.handleKey(.enter)).open].sid);
    try center.paste(" e\u{301}");
    _ = try center.handleKey(.backspace);
    try std.testing.expectEqualStrings("task ", center.query.items);
    try center.paste("\xff");
    try std.testing.expectEqualStrings("task ", center.query.items);
    _ = try center.handleKey(.ctrl_u);
    try std.testing.expectEqual(@as(usize, 0), center.query.items.len);
}

fn hasText(frm: *const frame.Frame, text: []const u8) bool {
    for (0..frm.h) |y| {
        for (0..frm.w -| (text.len - 1)) |x| {
            for (text, 0..) |byte, i| {
                if ((frm.cell(x + i, y) catch return false).cp != byte) break;
            } else return true;
        }
    }
    return false;
}

test "command center opens the original row after grouping, moving and filtering" {
    const alloc = std.testing.allocator;
    var center = try Center.init(alloc, &test_rows);
    defer center.deinit();
    try std.testing.expectEqual(@as(usize, 1), (try center.handleKey(.enter)).open);
    _ = try center.handleKey(.down);
    try std.testing.expectEqual(@as(usize, 2), (try center.handleKey(.enter)).open);
    _ = try center.handleKey(.down);
    try std.testing.expectEqual(@as(usize, 0), (try center.handleKey(.enter)).open);
    _ = try center.handleKey(.tab);
    try std.testing.expect((try center.handleKey(.enter)) == .keep);
    _ = try center.handleKey(.tab);
    try std.testing.expect((try center.handleKey(.enter)) == .keep);
    _ = try center.handleKey(.tab);
    try std.testing.expectEqual(@as(usize, 1), (try center.handleKey(.enter)).open);
    _ = try center.handleKey(.tab);
    try std.testing.expectEqual(@as(usize, 2), (try center.handleKey(.enter)).open);
    _ = try center.handleKey(.end);
    try std.testing.expectEqual(@as(usize, 0), (try center.handleKey(.enter)).open);
    _ = try center.handleKey(.shift_tab);
    try std.testing.expectEqual(@as(usize, 1), (try center.handleKey(.enter)).open);
}

test "command center folder picker navigates, survives replacement and keeps keyboard focus" {
    const a = std.testing.allocator;
    const io = @import("iog").get();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "Beta", .default_dir);
    try tmp.dir.createDir(io, "alpha", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "0-file", .data = "" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const child = try tmp.dir.realPathFileAlloc(io, "alpha", a);
    defer a.free(child);

    var center = try Center.init(a, &test_rows);
    defer center.deinit();
    _ = try center.handleKey(.{ .char = '/' });
    _ = try center.handleKey(.{ .char = 'n' });
    try std.testing.expectEqualStrings("n", center.query.items);
    _ = try center.handleKey(.esc);
    _ = try center.handleKey(.{ .char = 'n' });
    const cwd = try @import("iog").cwd().realPathFileAlloc(io, ".", a);
    defer a.free(cwd);
    try std.testing.expectEqualStrings(cwd, (try center.handleKey(.enter)).new_session);
    try center.folders.?.open(a, root);
    _ = try center.handleKey(.down);
    _ = try center.handleKey(.down);
    var next = try Center.init(a, &test_rows);
    defer next.deinit();
    try next.inheritView(&center);
    _ = try next.applyPresence(&.{}, root, false);
    _ = try next.handleKey(.enter);
    try std.testing.expectEqualStrings(child, (try next.handleKey(.enter)).new_session);
    var frm = try frame.Frame.init(a, 70, 14);
    defer frm.deinit(a);
    try next.render(&frm, 2, 1, 62, 8);
    try std.testing.expect(hasText(&frm, "New session"));
    try std.testing.expect(hasText(&frm, "Start session here"));
    try next.render(&frm, 4, 1, 4, 2);
    try next.paste("ignored");
    _ = try next.handleKey(.down);
    _ = try next.handleKey(.enter);
    try std.testing.expectEqualStrings(root, (try next.handleKey(.enter)).new_session);
    _ = try next.handleKey(.end);
    try tmp.dir.deleteDir(io, "Beta");
    try std.testing.expect((try next.handleKey(.enter)) == .keep);
    try next.render(&frm, 2, 1, 62, 8);
    try std.testing.expect(hasText(&frm, "Cannot open folder"));
    try std.testing.expect((try next.handleKey(.esc)) == .keep);
    try std.testing.expectEqualStrings("", next.query.items);
    try std.testing.expect((try next.handleKey(.enter)) == .open);
    _ = try next.handleKey(.{ .char = 'n' });
    try std.testing.expect((try next.handleKey(.ctrl_c)) == .close);
}

test "command center folder path field rejects control text and browses an edited absolute path" {
    const a = std.testing.allocator;
    const io = @import("iog").get();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "Project with spaces", .default_dir);
    const target = try tmp.dir.realPathFileAlloc(io, "Project with spaces", a);
    defer a.free(target);
    var center = try Center.init(a, &.{});
    defer center.deinit();
    _ = try center.handleKey(.{ .char = 'n' });
    _ = try center.handleKey(.{ .char = 'p' });
    try center.paste("relative");
    _ = try center.handleKey(.enter);
    var frm = try frame.Frame.init(a, 58, 8);
    defer frm.deinit(a);
    try center.render(&frm, 0, 0, frm.w, frm.h);
    try std.testing.expect(hasText(&frm, "Enter an absolute folder path"));
    try center.paste("\xc2\x9b[31m\r\n");
    try std.testing.expectEqualStrings("relative", center.folders.?.address.?.text());
    try center.render(&frm, 0, 0, frm.w, frm.h);
    try std.testing.expect(hasText(&frm, "Paste a single-line"));
    _ = try center.handleKey(.esc);
    try std.testing.expect(center.folders != null and center.folders.?.address == null);
    _ = try center.handleKey(.{ .char = 'p' });
    _ = try center.handleKey(.{ .char = '"' });
    try center.paste(target);
    _ = try center.handleKey(.{ .char = 'x' });
    _ = try center.handleKey(.{ .char = '"' });
    try center.render(&frm, 0, 0, 22, 4);
    try std.testing.expect(hasText(&frm, "Folder path"));
    try std.testing.expect(hasText(&frm, "with spacesx"));
    _ = try center.handleKey(.enter);
    try std.testing.expect(center.folders.?.address != null);
    _ = try center.handleKey(.left);
    _ = try center.handleKey(.backspace);
    _ = try center.handleKey(.enter);
    try std.testing.expect(center.folders.?.address == null);
    try std.testing.expectEqualStrings(target, (try center.handleKey(.enter)).new_session);
}

test "command center renders columns and opens details on narrow screens" {
    const alloc = std.testing.allocator;
    var center = try Center.init(alloc, &test_rows);
    defer center.deinit();
    var frm = try frame.Frame.init(alloc, 108, 30);
    defer frm.deinit(alloc);
    try center.render(&frm, 0, 0, frm.w, frm.h);
    try std.testing.expect(hasText(&frm, "Group: Project"));
    try std.testing.expect(hasText(&frm, "Session details"));
    try std.testing.expect(hasText(&frm, "model-name"));
    try std.testing.expect(hasText(&frm, "Message preview"));
    try std.testing.expect(hasText(&frm, "Past work"));
    frm.clear();
    try center.render(&frm, 3, 2, 50, 24);
    try std.testing.expect(!hasText(&frm, "Session details"));
    _ = try center.handleKey(.right);
    try center.render(&frm, 3, 2, 50, 24);
    try std.testing.expect(hasText(&frm, "Session details"));
    try std.testing.expect(hasText(&frm, "selected task."));
    try std.testing.expect(!hasText(&frm, "Past work"));
    try std.testing.expect((try center.handleKey(.esc)) == .keep);
    try std.testing.expect((try center.handleKey(.esc)) == .close);
}

test "command center requests scope changes and shows only live current work" {
    const alloc = std.testing.allocator;
    const rows = [_]Row{
        .{ .sid = "a", .session_dir = "/project-a", .title = "Live", .project = "Alpha", .current = true, .working = true },
        .{ .sid = "a", .session_dir = "/project-b", .title = "Archive", .project = "Beta", .working = true },
    };
    var center = try Center.init(alloc, &rows);
    defer center.deinit();
    var frm = try frame.Frame.init(alloc, 100, 20);
    defer frm.deinit(alloc);
    try center.render(&frm, 0, 0, frm.w, frm.h);
    try std.testing.expect(hasText(&frm, "g all projects"));
    try std.testing.expect(hasText(&frm, "Working"));
    try std.testing.expectEqualStrings("Saved", status(rows[1]));
    try std.testing.expect((try center.handleKey(.{ .char = 'g' })) == .scope);
    // The runtime switches the scope only after it has loaded the new index.
    center.all_projects = true;
    try center.render(&frm, 0, 0, frm.w, frm.h);
    try std.testing.expect(hasText(&frm, "g this project"));
    _ = try center.handleKey(.down);
    const selected_row = rows[(try center.handleKey(.enter)).open];
    try std.testing.expectEqualStrings("/project-b", selected_row.session_dir);
    try std.testing.expectEqualStrings("a", selected_row.sid);
    try std.testing.expect((try center.handleKey(.{ .char = 'g' })) == .scope);
}

test "command center help and paged details survive resizing and preserve the selection" {
    const a = std.testing.allocator;
    const rows = [_]Row{.{ .title = "Selected session", .sid = "chosen", .project = "project", .last_message = "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine\nten\nlast visible line" }};
    var center = try Center.init(a, &rows);
    defer center.deinit();
    var frm = try frame.Frame.init(a, 110, 40);
    defer frm.deinit(a);
    try center.render(&frm, 0, 0, 110, 12);
    _ = try center.handleKey(.right);
    try center.render(&frm, 0, 0, 110, 12);
    _ = try center.handleKey(.end);
    try center.render(&frm, 0, 0, 34, 10);
    _ = try center.handleKey(.end);
    try center.render(&frm, 0, 0, 34, 10);
    try std.testing.expect(hasText(&frm, "last visible line"));
    try center.render(&frm, 0, 0, 110, 40);
    try std.testing.expect(hasText(&frm, "Selected session"));
    _ = try center.handleKey(.left);
    _ = try center.handleKey(.{ .char = '?' });
    try center.render(&frm, 0, 0, 28, 5);
    try std.testing.expect(hasText(&frm, "Dashboard shortcuts"));
    _ = try center.handleKey(.end);
    try center.render(&frm, 0, 0, 28, 5);
    try std.testing.expect(hasText(&frm, "Close dashboard"));
    try center.paste("ignored");
    _ = try center.handleKey(.esc);
    try std.testing.expectEqualStrings("", center.query.items);
    try std.testing.expectEqual(@as(usize, 0), (try center.handleKey(.enter)).open);
    _ = try center.handleKey(.{ .char = '/' });
    _ = try center.handleKey(.{ .char = '?' });
    try std.testing.expectEqualStrings("?", center.query.items);
}

test "command center leaves details when current session finishes in the working filter" {
    const rows = [_]Row{ test_rows[1], .{ .title = "Other working session", .project = "Alpha", .live_state = .working } };
    var center = try Center.init(std.testing.allocator, &rows);
    defer center.deinit();
    center.setCurrentStatus(.working);
    _ = try center.handleKey(.tab);
    _ = try center.handleKey(.tab);
    _ = try center.handleKey(.right);
    try std.testing.expect(center.detail_only);
    center.detail_offset = 4;
    try std.testing.expect(center.rows[center.selected().?].current);
    center.setCurrentStatus(.ready);
    try std.testing.expect(!center.detail_only);
    try std.testing.expectEqual(@as(usize, 0), center.detail_offset);
    try std.testing.expectEqualStrings("Other working session", center.rows[center.selected().?].title);
}

test "command center handles empty filters and short viewports" {
    const alloc = std.testing.allocator;
    var center = try Center.init(alloc, test_rows[0..1]);
    defer center.deinit();
    _ = try center.handleKey(.tab);
    var frm = try frame.Frame.init(alloc, 80, 20);
    defer frm.deinit(alloc);
    try center.render(&frm, 0, 0, frm.w, frm.h);
    try std.testing.expect(hasText(&frm, "No sessions in this view"));
    try std.testing.expect((try center.handleKey(.enter)) == .keep);
    for (0..8) |h| {
        try center.render(&frm, 4, 1, 1, h);
        try center.render(&frm, 79, 19, 20, h);
    }
    _ = try center.handleKey(.shift_tab);
    _ = try center.handleKey(.shift_tab);
    try std.testing.expectEqual(@as(usize, 0), (try center.handleKey(.enter)).open);
}

test "command center overlays changing owners, filters by project, and preserves selected identities" {
    const alloc = std.testing.allocator;
    const rows = [_]Row{
        .{ .sid = "mine", .session_dir = "/one", .project = "Alpha", .title = "Local", .current = true },
        .{ .sid = "same", .session_dir = "/one", .project = "Alpha", .title = "Mine yesterday" },
        .{ .sid = "same", .session_dir = "/two", .project = "Alpha", .title = "Peer transcript" },
    };
    const records = [_]presence.Record{
        .{ .pid = 0, .sid = "same", .session_dir = "/two", .project = "Alpha", .state = .working },
        .{ .pid = 0, .sid = "cold", .session_dir = "/three", .project = "Alpha", .state = .needs_you },
        .{ .pid = 0, .sid = "other", .session_dir = "/four", .project = "Beta", .state = .ready },
    };
    var center = try Center.init(alloc, &rows);
    defer center.deinit();
    try std.testing.expect(try center.applyPresence(&records, "Alpha", false));
    try std.testing.expect(!(try center.applyPresence(&records, "Alpha", false)));
    try std.testing.expectEqualSlices(usize, &.{ 4, 1, 1, 1, 1 }, &center.counts);
    try std.testing.expectEqualStrings("Saved", status(center.rows[1]));
    try std.testing.expectEqualStrings("Working", status(center.rows[2]));
    _ = try center.handleKey(.tab);
    try std.testing.expectEqualStrings("cold", center.rows[(try center.handleKey(.enter)).open].sid);
    // Reordering a scan and switching scope retain the selected remote session.
    const reordered = [_]presence.Record{ records[2], records[1], records[0] };
    try std.testing.expect(try center.applyPresence(&reordered, "Alpha", true));
    try std.testing.expectEqualStrings("cold", center.rows[(try center.handleKey(.enter)).open].sid);
    try std.testing.expectEqualSlices(usize, &.{ 5, 1, 1, 2, 1 }, &center.counts);
    center.setCurrentStatus(.working);
    try std.testing.expectEqualSlices(usize, &.{ 5, 1, 2, 1, 1 }, &center.counts);
    try std.testing.expect(!center.reindex_needed);
    try std.testing.expect(try center.applyPresence(&.{}, "Alpha", true));
    try std.testing.expectEqualSlices(usize, &.{ 3, 0, 1, 0, 2 }, &center.counts);
    try std.testing.expect((try center.handleKey(.enter)) == .keep);
    try std.testing.expect(center.reindex_needed);
    center.reindex_needed = false;
    try std.testing.expect(!(try center.applyPresence(&.{}, "Alpha", true)));
    try std.testing.expect(!center.reindex_needed);
}

test "command center restores the selected peer as saved unless the user navigated" {
    const alloc = std.testing.allocator;
    const indexed = [_]Row{
        .{ .sid = "local", .session_dir = "/store", .title = "Current", .project = "alpha", .current = true },
        .{ .sid = "peer", .session_dir = "/store", .title = "Saved peer", .project = "alpha" },
    };
    const peer: presence.Record = .{ .pid = 0, .state = .ready, .sid = "peer", .session_dir = "/store", .project = "alpha" };
    var center = try Center.init(alloc, indexed[0..1]);
    defer center.deinit();
    _ = try center.applyPresence(&.{peer}, "alpha", false);
    _ = try center.handleKey(.end);
    _ = try center.applyPresence(&.{}, "alpha", false);
    try std.testing.expect(center.reindex_needed);
    try std.testing.expectEqualStrings("peer", center.restore_selection.?.sid);

    var saved = try Center.init(alloc, &indexed);
    defer saved.deinit();
    try saved.inheritView(&center);
    try std.testing.expectEqualStrings("Saved peer", saved.rows[(try saved.handleKey(.enter)).open].title);
    _ = try center.handleKey(.home);
    try saved.inheritView(&center);
    try std.testing.expect(saved.rows[(try saved.handleKey(.enter)).open].current);
}

test "PZZ peer timeout chooses the earlier limit and follows live progress at every width" {
    const a = std.testing.allocator;
    var clock: presence.RequestClock = .{};
    try std.testing.expect(clock.limit(0, 2) == null);
    try std.testing.expect(clock.limit(100, null) == null);
    clock.idle_until.store(1600, .release);
    const idle = clock.limit(100, 4000).?;
    try std.testing.expect(idle.idle);
    try std.testing.expectEqual(@as(u64, 2), idle.secondsLeft(599));
    try std.testing.expectEqual(@as(u64, 0), idle.secondsLeft(1610));
    clock.idle_until.store(7100, .release);
    const total = clock.limit(-100, 4000).?;
    try std.testing.expect(!total.idle);
    try std.testing.expectEqual(@as(i64, 4100), total.until_ms);
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("Due now", countdown(&buf, 0));
    try std.testing.expectEqualStrings("17m left", countdown(&buf, 1000));
    try std.testing.expect(countdown(&buf, std.math.maxInt(u64)).len <= 9);

    const rows = [_]Row{.{ .sid = "timed", .title = "Saved", .project = "Example", .from_store = true }};
    var center = try Center.init(a, &rows);
    defer center.deinit();
    const now = presence.RequestClock.now();
    var peers = [_]presence.Record{.{
        .sid = "timed",
        .pid = 0,
        .session_dir = "",
        .project = "Example",
        .title = "Work",
        .state = .working,
        .phase = .waiting,
        .limit = .{ .until_ms = now + 76_000, .idle = true },
        .activity_ms = iog.unixMilli() - 5000,
    }};
    try std.testing.expect(try center.applyPresence(&peers, "Example", false));
    var frm = try frame.Frame.init(a, 120, 26);
    defer frm.deinit(a);
    for ([_]usize{ 24, 34, 45, 51, 80, 89, 120 }) |width| {
        frm.clear();
        try center.render(&frm, 0, 0, width, frm.h);
        try std.testing.expect(hasText(&frm, "Work"));
        try std.testing.expect(hasText(&frm, "s left"));
        if (width >= 34) try std.testing.expect(hasText(&frm, "Waiting"));
        if (width >= 80) try std.testing.expect(hasText(&frm, "s ago"));
        if (width >= 89) try std.testing.expect(hasText(&frm, "Idle timeout"));
    }

    try std.testing.expect(center.hasCountdown());
    center.filter = .ready;
    center.rebuild(null);
    try center.render(&frm, 0, 0, frm.w, frm.h);
    try std.testing.expect(!center.hasCountdown());
    try std.testing.expect(!hasText(&frm, "Timeout"));
    center.filter = .all;
    center.rebuild(null);
    peers[0].limit = .{ .until_ms = now, .idle = false };
    try std.testing.expect(try center.applyPresence(&peers, "Example", false));
    try std.testing.expect(!center.owner(0).?.limit.?.idle);
    try center.render(&frm, 0, 0, frm.w, frm.h);
    try std.testing.expect(hasText(&frm, "Request timeout"));
    try std.testing.expect(hasText(&frm, "Due now"));
    try std.testing.expect(!hasText(&frm, "timed out"));
    peers[0].phase = .retry;
    peers[0].last_outcome = .timeout;
    try std.testing.expect(try center.applyPresence(&peers, "Example", false));
    try std.testing.expect(!center.hasCountdown());
    try center.render(&frm, 0, 0, frm.w, frm.h);
    try std.testing.expect(!hasText(&frm, "Due now"));
    try std.testing.expect(hasText(&frm, "Last issue: timed out"));
}

test "PZZ peer labels and progress are independent of saved messages and owner lifetime" {
    const rows = [_]Row{.{ .sid = "first-12345678", .title = "private question", .last_message = "private answer", .project = "project", .updated = "2h ago", .from_store = true }};
    var center = try Center.init(std.testing.allocator, &rows);
    defer center.deinit();
    var peers = [_]presence.Record{
        .{ .sid = rows[0].sid, .pid = 0, .session_dir = "", .project = "project", .state = .working, .phase = .waiting, .activity_ms = 1000 },
        .{ .sid = "second-87654321", .pid = 0, .session_dir = "", .project = "project", .state = .working, .phase = .streaming },
    };
    try std.testing.expect(try center.applyPresence(&peers, "project", false));
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("Session 12345678", center.visibleRow(0).title);
    try std.testing.expectEqualStrings("", center.visibleRow(0).last_message);
    try std.testing.expectEqualStrings("Waiting", status(center.rows[0]));
    try std.testing.expectEqualStrings("Streaming", status(center.rows[1]));
    try std.testing.expectEqualStrings("5s ago", activity(center.rows[0], &buf, 6000));
    try std.testing.expectEqualStrings("unknown", activity(center.rows[1], &buf, 6000));
    peers[0].phase = .retry;
    peers[0].last_outcome = .timeout;
    peers[0].title = "Build";
    try std.testing.expect(try center.applyPresence(&peers, "project", false));
    try std.testing.expectEqualStrings("Retry", status(center.rows[0]));
    try std.testing.expectEqualStrings("Build", center.visibleRow(0).title);
    try std.testing.expect(try center.applyPresence(&.{}, "project", false));
    try std.testing.expectEqualStrings("2h ago", activity(center.rows[0], &buf, 6000));
}

test "command center applies streaming progress without allocating for session history" {
    const a = std.testing.allocator;
    const rows = try a.alloc(Row, 2400);
    defer a.free(rows);
    @memset(rows, .{ .title = "History", .project = "Alpha" });
    rows[rows.len - 1] = .{ .sid = "saved", .session_dir = "/one", .title = "Saved work", .project = "Alpha" };
    var peers = [_]presence.Record{
        .{ .pid = 0, .sid = "saved", .session_dir = "/one", .project = "Alpha", .state = .working, .phase = .streaming },
        .{ .pid = 0, .sid = "live", .session_dir = "/two", .project = "Alpha", .state = .working, .phase = .waiting },
    };
    var meter = std.testing.FailingAllocator.init(a, .{});
    var center = try Center.init(meter.allocator(), rows);
    defer center.deinit();
    const index_bytes = meter.allocated_bytes - meter.freed_bytes;
    _ = try center.applyPresence(&peers, "Alpha", false);
    const snapshot_bytes = meter.allocated_bytes - meter.freed_bytes - index_bytes;
    _ = try center.handleKey(.tab);
    _ = try center.handleKey(.tab);
    _ = try center.handleKey(.end);
    const before = meter.allocated_bytes;
    for (1..9) |tick| {
        peers[0].activity_ms = @intCast(tick * 1000);
        peers[0].limit = .{ .until_ms = @intCast(9000 + tick * 1000), .idle = true };
        if (tick == 2) peers[1].phase = .streaming;
        if (tick == 8) {
            peers[1].phase = .retry;
            peers[1].last_outcome = .timeout;
        }
        try std.testing.expect(try center.applyPresence(&peers, "Alpha", false));
        try std.testing.expect(!try center.applyPresence(&peers, "Alpha", false));
        try std.testing.expectEqual(peers[0].activity_ms.?, center.rows[rows.len - 1].activity_ms.?);
        try std.testing.expectEqual(peers[0].activity_ms.?, center.owner(rows.len - 1).?.activity_ms.?);
        try std.testing.expectEqual(peers[0].limit.?.until_ms, center.owner(rows.len - 1).?.limit.?.until_ms);
    }
    const selected = center.rows[center.selected().?];
    try std.testing.expectEqualStrings("live", selected.sid);
    try std.testing.expectEqualStrings("Retry", status(selected));
    try std.testing.expect(selected.last_outcome == .timeout);
    try std.testing.expectEqual(@as(usize, 2), center.counts[@backingInt(Filter.working)]);
    try std.testing.expectEqual(@as(usize, 0), meter.allocated_bytes - before);
    // One new row and two records must not retain another copy of the index.
    try std.testing.expect(snapshot_bytes < rows.len * @sizeOf(Row));
}

test "command center keeps the winning owner and applies mixed scans atomically" {
    var meter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const rows = [_]Row{
        .{ .sid = "p", .session_dir = "/one", .title = "Saved", .project = "Alpha" },
        .{ .sid = "q", .session_dir = "/two", .title = "Local", .project = "Alpha", .current = true },
    };
    var title = "term-A".*;
    var peers = [_]presence.Record{
        .{ .pid = std.math.maxInt(u32), .sid = "p", .session_dir = "/one", .project = "Alpha", .state = .ready },
        .{ .pid = 0, .sid = "p", .session_dir = "/one", .project = "Alpha", .state = .working, .phase = .tool, .terminal_title = &title },
        .{ .pid = 0, .sid = "q", .session_dir = "/two", .project = "Alpha", .state = .working },
        .{ .pid = 0, .sid = "p", .session_dir = "/one", .project = "Beta", .state = .needs_you },
        .{ .pid = 0, .sid = "r", .session_dir = "/three", .project = "Alpha", .state = .ready },
    };
    var center = try Center.init(meter.allocator(), &rows);
    defer center.deinit();
    _ = try center.applyPresence(&peers, "Alpha", false);
    title[5] = 'B';
    try std.testing.expectEqualStrings("term-A", center.owner(0).?.terminal_title);
    peers[1].terminal_title = "term-A";
    peers[0].phase = .waiting;
    peers[2].phase = .retry;
    peers[3].phase = .streaming;
    try std.testing.expect(try center.applyPresence(&peers, "Alpha", false));
    try std.testing.expectEqualStrings("Tool", status(center.rows[0]));
    try std.testing.expect(center.rows[1].phase == null);

    // A later changed title needs a fresh snapshot. If that fails, no earlier
    // progress from this scan may leak into the rows or their owner records.
    peers[1].phase = .retry;
    peers[4].title = "Changed";
    meter.fail_index = meter.alloc_index;
    try std.testing.expectError(error.OutOfMemory, center.applyPresence(&peers, "Alpha", false));
    try std.testing.expectEqualStrings("Tool", status(center.rows[0]));
    try std.testing.expect(center.owner(0).?.phase == .tool);
}
