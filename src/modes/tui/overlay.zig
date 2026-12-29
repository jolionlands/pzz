//! Modal overlay dialogs: model picker, session selector, settings.
const std = @import("std");
const frame_mod = @import("frame.zig");
const theme_mod = @import("theme.zig");
const wc = @import("wcwidth.zig");
const fuzzy = @import("fuzzy.zig");
const search_regex = @import("search_regex.zig");

const Frame = frame_mod.Frame;
const Style = frame_mod.Style;
const Color = frame_mod.Color;
const pi_sel = @import("pi_sel.zig");
/// P19: the owner's `pi-files-widget-overlay` browser and viewer, native.
const files_widget = @import("files_widget.zig");
const blackhole_overlay = @import("blackhole_overlay.zig");
pub const command_center = @import("command_center.zig");
/// P20-A: the panels of the owner's `pi-subagents` package: `/subagents`,
/// and the `/subagents-fleet` inspector.
const subagents_panel = @import("subagents_panel.zig");
/// The rows of pi's `/resume` picker, read in slices of the UI loop.
pub const session_load = @import("session_load.zig");

pub const Kind = enum { model, session, branch, settings, fork, login, logout, queue, plan, files, preset, subagents, blackhole, mcp, keys, image, voice };

/// pi's `/resume` scope, toggled with Tab (`session-selector.js`
/// `toggleScope`: `this.scope === "current" ? "all" : "current"`): the
/// sessions of this folder, or of every folder its store holds.
pub const SessionScope = enum {
    current,
    all,

    /// pi's title of the selector: `Resume Session (Current Folder)` or
    /// `Resume Session (All)`
    /// (`session-selector.js` `SessionSelectorHeader.render`).
    pub fn title(self: SessionScope) []const u8 {
        return switch (self) {
            .current => "Resume Session (Current Folder)",
            .all => "Resume Session (All)",
        };
    }
};

/// pi's `/resume` sort modes, in pi's cycle order: "Cycle: threaded -> recent
/// -> relevance -> threaded" (`session-selector.js` `toggleSortMode`).
pub const SessionSort = enum {
    threaded,
    recent,
    relevance,

    /// pi's `Sort: ` label: `this.sortMode === "threaded" ? "Threaded" :
    /// this.sortMode === "recent" ? "Recent" : "Fuzzy"`
    /// (`session-selector.js` `SessionSelectorHeader.render`).
    pub fn label(self: SessionSort) []const u8 {
        return switch (self) {
            .threaded => "Threaded",
            .recent => "Recent",
            .relevance => "Fuzzy",
        };
    }

    pub fn next(self: SessionSort) SessionSort {
        return switch (self) {
            .threaded => .recent,
            .recent => .relevance,
            .relevance => .threaded,
        };
    }
};

/// The number of lines the description of a setting takes at most.
const max_desc_lines = 8;

/// One row of pi's settings selector.
///
/// A row is one of pi's settings: the label is pi's label, the description
/// is pi's, and the values are the ones pi cycles through. A row with no
/// values is read-only: pz has no equivalent for that setting, and its value
/// says so.
pub const SettingRow = struct {
    /// pi's id of the setting.
    id: []const u8,
    /// Profile key accepted by the settings search, including dotted keys.
    config_key: ?[]const u8 = null,
    /// The label pi shows.
    label: []const u8,
    /// The description pi shows under the list.
    description: []const u8,
    /// The value the row shows. Owned by the overlay.
    value: []u8,
    /// The values the row cycles through, in pi's order. Empty: the row is
    /// read-only.
    values: []const []const u8 = &.{},
};

/// UXJ-15: one row of the `/model` picker beyond the ref it lists: the
/// model's own fields, which the picker draws as dim badges after the id —
/// `think` when the model reasons, `img` when its input takes images, and its
/// context window as `200k`/`1M`. Empty facts draw no badges, so a model the
/// catalog does not describe looks exactly as it did.
pub const ModelFact = struct {
    /// The provider half of the ref, for the provider's colour. Empty for a
    /// bare id (a built-in model).
    provider: []const u8 = "",
    /// The id half of the ref, which a narrow row truncates with `…`.
    id: []const u8,
    reasoning: bool = false,
    images: bool = false,
    context_window: u32 = 0,
};

pub const Overlay = struct {
    /// The id and the file of the session a key acts on (`session_target`).
    pub const SessionTarget = struct { sid: []u8, path: []u8 };

    pub const SessionRow = struct {
        sid: []u8,
        title: []u8,
        time: []u8,
        tokens: []u8,
        /// The number of messages of the session. Pi's session list shows it
        /// beside the age of the session.
        msgs: u32 = 0,
        /// The folder the session was recorded in. Pi's `All` scope prints it
        /// in the row's right-hand column (`shortenPath(session.cwd)`).
        cwd: []u8 = &.{},
        /// The session file. pi's `ctrl+p` prints it in the row's right-hand
        /// column (`shortenPath(session.path)`).
        path: []u8 = &.{},
        /// The session has a name: pi's `Name: Named` filter keeps only the
        /// rows that do, and a named row is drawn in the warning colour.
        named: bool = false,
        /// Depth in the session tree. 0 is a root, 1 a fork of it, and so on.
        depth: u8 = 0,
        /// False when the node has a following sibling in the tree.
        last: bool = true,
        /// pi's `allMessagesText`: the text of every user and assistant
        /// message of the session, joined with a space. Its search reads it
        /// (`getSessionSearchText`). Owned.
        messages: []u8 = &.{},
        /// The session this one was forked from, as a session id. Empty when
        /// the session is a root: pi's `buildSessionTree` puts a session under
        /// the session its `parentSessionPath` names
        /// (`session-selector.js`).
        parent: []u8 = &.{},
        /// pi's `ancestorContinues` of the node, one bit per ancestor: true
        /// when that ancestor has a following sibling, so its column is `│  `
        /// instead of `   ` (`flattenSessionTree`, `buildTreePrefix`). Bit 0
        /// is the root of the tree.
        ancestor_continues: u64 = 0,
    };

    /// pi's selectors (`tree`, `fork`, provider menus) own their rows and are
    /// drawn as a bottom-anchored panel instead of a centred box.
    /// Borrowed from the active MCP manager or its immutable disabled-server list.
    mcp_server: ?[]const u8 = null,
    mcp_confirm_remove: bool = false,
    mcp_remove_local: bool = false,
    mcp_title: ?[]u8 = null,
    pi: ?*pi_sel.List = null,

    /// P19 `/readfiles`: the browser/viewer owns its own 95% box, the way the
    /// package's `ctx.ui.custom` overlay does (`src/index.ts:225-232`). While
    /// it is set the centred boxes above are not drawn.
    files: ?*files_widget.Files = null,
    blackhole: ?*blackhole_overlay.Widget = null,
    image: ?@import("image_preview.zig").Preview = null,
    center: ?*command_center.Center = null,
    center_arena: ?std.heap.ArenaAllocator = null,

    /// P20-A: the `/subagents` dialogs (the editor's slot, like pi's
    /// selectors) and the `/subagents-fleet` box (centred, like `/readfiles`).
    subagents: ?*subagents_panel.Panel = null,

    items: []const []const u8,
    dyn_items: ?[][]u8 = null, // owned items (freed on deinit)
    session_rows: ?[]SessionRow = null, // owned session rows, or the load's (`session_load`)
    /// The load that reads the rows of pi's `/resume` picker. It owns the rows
    /// `session_rows` shows while it is set; closing the picker frees it.
    session_load: ?*session_load.Load = null,
    toggles: ?[]bool = null, // toggle state per item (settings kind)
    /// The rows of pi's settings selector, owned by the overlay.
    setting_rows: ?[]SettingRow = null,
    /// The rows the settings search keeps, as indexes into `setting_rows`.
    /// Null: every row is shown.
    setting_visible: ?[]usize = null,
    /// The values of the rows, when the overlay owns them: the themes of the
    /// run, for instance. The rows point into this list.
    setting_values: ?[][]const u8 = null,
    /// The search text of the session picker. Owned by the overlay.
    search: []u8 = &.{},
    /// The rows the search keeps, as indexes into `session_rows`. Null: the
    /// picker shows every row.
    visible: ?[]usize = null,
    sel: usize = 0,
    scroll: usize = 0,
    title: []const u8 = "Select Model",
    kind: Kind = .model,

    /// The session picker is pi's `/resume` selector
    /// (`session-selector.js`): pi's title, header line and hint lines, and
    /// pi's keys (`tab`, `ctrl+s`, `ctrl+n`, `ctrl+d`, `ctrl+p`, `ctrl+r`).
    /// False is pz's native picker, which keeps its own title and hint.
    session_selector: bool = false,
    session_scope: SessionScope = .current,
    session_sort: SessionSort = .threaded,
    /// pi's `Name: All` / `Name: Named` filter (`hasSessionName`).
    session_named_only: bool = false,
    /// pi's `ctrl+p` toggle: the row also shows the session file's path.
    session_show_path: bool = false,
    /// The home directory pi's `shortenPath` replaces with `~` in the row's
    /// right-hand column (`os.homedir()`). Borrowed: empty leaves the paths
    /// whole.
    session_home: []const u8 = "",
    /// pi's delete confirmation is open: `enter` deletes the selected
    /// session, `escape` cancels, and every other key is ignored
    /// (`session-selector.js` `handleInput`: "Ignore all other keys while
    /// confirming").
    session_confirm_delete: bool = false,
    /// pi's status line, shown instead of the hints (`SessionSelectorHeader`
    /// `statusMessage`): the delete result or a refusal. Owned.
    session_status: ?[]u8 = null,
    /// The directory the `Current Folder` scope lists and the root of every
    /// folder's sessions, so the scope can be switched without asking the run
    /// again. Owned.
    session_dir: ?[]u8 = null,
    session_root: ?[]u8 = null,
    /// The session the run is in: pi refuses to delete it
    /// (`startDeleteConfirmationForSelectedSession`: "Cannot delete the
    /// currently active session"). Owned.
    session_current: ?[]u8 = null,
    /// pi's rename panel: the name being typed, owned. Null while the list is
    /// the panel (`enterRenameMode` / `exitRenameMode`).
    session_rename: ?[]u8 = null,
    /// The session a delete confirmation or the rename panel acts on, kept
    /// when the key is pressed (pi's `confirmingDeletePath` /
    /// `renameTargetPath`): the rows a `/resume` load adds can move another
    /// session under the cursor before Enter. Owned.
    session_target: ?SessionTarget = null,
    /// A key has moved the cursor since the selector opened (pi's
    /// `selectionTouched`): the rows a load adds keep the cursor on its
    /// session instead of on the top row.
    session_touched: bool = false,
    /// The model the session is on. Pi marks its selector's row with a `✓`;
    /// the owner's juice pass asks for `●` in the accent role instead.
    current: ?[]const u8 = null,
    /// UXJ-15: the facts of the model rows, aligned with `items`. Owned by the
    /// overlay when `initModels` made it, so the caller's temporary array is
    /// enough; null keeps the plain `provider/id` rows.
    model_facts: ?[]ModelFact = null,
    hint: ?[]const u8 = null,
    input_label: ?[]const u8 = null,
    input_text: ?[]const u8 = null,
    input_cursor: bool = false,

    const max_vis: usize = 12;
    /// The number of rows of pi's settings list that are shown at once: the
    /// number pi shows (`pi-tui/dist/components/settings-list.js`).
    pub const settings_max_vis: usize = 10;

    pub fn init(items: []const []const u8, cur: usize) Overlay {
        return .{ .items = items, .sel = if (items.len > 0) @min(cur, items.len - 1) else 0 };
    }

    /// UXJ-15: the `/model` picker over the refs it lists and the facts of
    /// each one, in the same order. The facts are copied, so a temporary array
    /// the caller builds for the picker is enough; the refs stay the caller's.
    pub fn initModels(
        alloc: std.mem.Allocator,
        items: []const []const u8,
        facts: []const ModelFact,
        cur: usize,
    ) !Overlay {
        var ov = Overlay.init(items, cur);
        ov.model_facts = try alloc.dupe(ModelFact, facts);
        return ov;
    }

    pub fn initDyn(dyn: [][]u8, title: []const u8, kind: Kind) Overlay {
        return .{
            .items = &.{},
            .dyn_items = dyn,
            .title = title,
            .kind = kind,
        };
    }

    pub fn initSession(rows: []SessionRow, title: []const u8) Overlay {
        return .{
            .items = &.{},
            .session_rows = rows,
            .title = title,
            .kind = .session,
        };
    }

    pub fn deinit(self: *Overlay, alloc: std.mem.Allocator) void {
        if (self.image) |*image| image.deinit(alloc);
        if (self.mcp_title) |label| alloc.free(label);
        if (self.center) |center| center.deinit();
        if (self.center_arena) |*arena| arena.deinit();
        if (self.files) |files| {
            files.deinit();
            self.files = null;
        }
        if (self.blackhole) |widget| {
            widget.deinit();
            self.blackhole = null;
        }
        if (self.subagents) |panel| {
            panel.deinit();
            self.subagents = null;
        }
        if (self.pi) |list| {
            list.deinit();
            alloc.destroy(list);
            self.pi = null;
        }
        if (self.dyn_items) |items| {
            for (items) |item| alloc.free(item);
            alloc.free(items);
            self.dyn_items = null;
        }
        if (self.session_load) |load| {
            // The load owns the rows it read.
            load.destroy();
            self.session_load = null;
            self.session_rows = null;
        }
        if (self.session_rows) |rows| {
            for (rows) |row| {
                alloc.free(row.sid);
                alloc.free(row.title);
                alloc.free(row.time);
                alloc.free(row.tokens);
                if (row.cwd.len > 0) alloc.free(row.cwd);
                if (row.path.len > 0) alloc.free(row.path);
                if (row.parent.len > 0) alloc.free(row.parent);
                if (row.messages.len > 0) alloc.free(row.messages);
            }
            alloc.free(rows);
            self.session_rows = null;
        }
        if (self.session_status) |status| {
            if (status.len > 0) alloc.free(status);
            self.session_status = null;
        }
        if (self.session_dir) |dir| {
            if (dir.len > 0) alloc.free(dir);
            self.session_dir = null;
        }
        if (self.session_root) |root| {
            if (root.len > 0) alloc.free(root);
            self.session_root = null;
        }
        if (self.session_current) |cur| {
            if (cur.len > 0) alloc.free(cur);
            self.session_current = null;
        }
        if (self.session_rename) |name| {
            if (name.len > 0) alloc.free(name);
            self.session_rename = null;
            self.input_label = null;
            self.input_text = null;
            self.input_cursor = false;
        }
        self.clearSessionTarget(alloc);
        if (self.toggles) |t| {
            alloc.free(t);
            self.toggles = null;
        }
        if (self.model_facts) |facts| {
            alloc.free(facts);
            self.model_facts = null;
        }
        if (self.setting_rows) |rows| {
            for (rows) |row| {
                if (row.value.len > 0) alloc.free(row.value);
            }
            alloc.free(rows);
            self.setting_rows = null;
        }
        if (self.setting_visible) |v| {
            alloc.free(v);
            self.setting_visible = null;
        }
        if (self.setting_values) |v| {
            alloc.free(v);
            self.setting_values = null;
        }
        if (self.search.len > 0) alloc.free(self.search);
        self.search = &.{};
        if (self.visible) |v| {
            alloc.free(v);
            self.visible = null;
        }
    }

    /// The row the picker shows at the index of its visible list.
    fn visibleRow(self: *const Overlay, idx: usize) ?SessionRow {
        const rows = self.session_rows orelse return null;
        if (idx >= rows.len) return null;
        if (self.visible) |v| {
            if (idx >= v.len) return null;
            return rows[v[idx]];
        }
        return rows[idx];
    }

    /// The number of rows the picker shows.
    pub fn visibleCount(self: *const Overlay) usize {
        if (self.visible) |v| return v.len;
        if (self.session_rows) |rows| return rows.len;
        return 0;
    }

    /// Recompute the rows the search keeps.
    ///
    /// The search matches the name of a session or its first message: every
    /// token of the search must match, the way pi's session search works
    /// (pi: `modes/interactive/components/session-selector-search.js`). pi's
    /// `Name: Named` filter keeps only the sessions that carry a name, and its
    /// relevance mode orders the matches by their score.
    pub fn sessionFilter(self: *Overlay, alloc: std.mem.Allocator) !void {
        const rows = self.session_rows orelse return;
        if (self.visible) |v| {
            alloc.free(v);
            self.visible = null;
        }
        const query = std.mem.trim(u8, self.search, " \t");
        // `hasSessionName` filters on its own, without a query.
        const named_only = self.session_selector and self.session_named_only;
        // pi's `filterSessions`: `Sort: Threaded` without a search is the
        // session tree; a search, and every other sort, is the flat list
        // (`depth: 0`).
        if (self.session_selector and self.session_sort == .threaded and query.len == 0) {
            try self.sessionTreeFilter(alloc, named_only);
            return;
        }
        for (rows) |*row| {
            row.depth = 0;
            row.last = true;
            row.ancestor_continues = 0;
        }
        if (query.len == 0 and !named_only) return;
        const Hit = struct { index: usize, score: i32 };
        var hits: std.ArrayList(Hit) = .empty;
        defer hits.deinit(alloc);
        for (rows, 0..) |row, i| {
            if (named_only and !row.named) continue;
            var score: i32 = 0;
            if (query.len > 0) score = sessionSearchScore(query, row) orelse continue;
            try hits.append(alloc, .{ .index = i, .score = score });
        }
        // pi's relevance mode sorts the matches by their score, best first
        // (`filterAndSortSessions`: `return a.score - b.score`), and ties by
        // the modified time, which is the order the rows came in. The other
        // modes keep the order of the list.
        if (self.session_sort == .relevance and query.len > 0) {
            var i: usize = 1;
            while (i < hits.items.len) : (i += 1) {
                const hit = hits.items[i];
                var j = i;
                while (j > 0 and hits.items[j - 1].score > hit.score) : (j -= 1) {
                    hits.items[j] = hits.items[j - 1];
                }
                hits.items[j] = hit;
            }
        }
        const visible = try alloc.alloc(usize, hits.items.len);
        for (hits.items, visible) |hit, *slot| slot.* = hit.index;
        self.visible = visible;
        if (self.sel >= self.visible.?.len) {
            self.sel = if (self.visible.?.len > 0) self.visible.?.len - 1 else 0;
        }
        self.scroll = 0;
    }

    /// pi's `buildSessionTree` + `flattenSessionTree`: the rows in tree order —
    /// a fork is a row under the session it was forked from — with the depth
    /// of every node, whether it is the last child of its parent, and the
    /// `ancestorContinues` flags `buildTreePrefix` reads.
    ///
    /// pi keeps a session whose parent is not in the list as a root
    /// (`if (parentPath && byPath.has(parentPath))`), and lists the roots in
    /// the order the list gives them.
    fn sessionTreeFilter(self: *Overlay, alloc: std.mem.Allocator, named_only: bool) !void {
        const rows = self.session_rows orelse return;
        const shown = try alloc.alloc(bool, rows.len);
        defer alloc.free(shown);
        for (rows, 0..) |row, i| shown[i] = !named_only or row.named;
        // The parent of a row, when the parent is one of the rows.
        const parents = try alloc.alloc(?usize, rows.len);
        defer alloc.free(parents);
        for (rows, 0..) |row, i| {
            parents[i] = null;
            if (row.parent.len == 0) continue;
            for (rows, 0..) |other, j| {
                if (j == i or !shown[j]) continue;
                if (!std.mem.eql(u8, other.sid, row.parent)) continue;
                parents[i] = j;
                break;
            }
        }
        const walked = try alloc.alloc(bool, rows.len);
        defer alloc.free(walked);
        @memset(walked, false);
        var order = std.ArrayList(usize).empty;
        defer order.deinit(alloc);
        // Every root in the order of the list, depth first.
        for (rows, 0..) |_, i| {
            if (!shown[i] or parents[i] != null) continue;
            try self.sessionTreeWalk(alloc, rows, shown, parents, walked, &order, i, 0, 0, true);
        }
        // A cycle in the parent links leaves nodes unwalked: they are roots
        // too, so no session is hidden from the picker.
        for (rows, 0..) |_, i| {
            if (!shown[i] or walked[i]) continue;
            try self.sessionTreeWalk(alloc, rows, shown, parents, walked, &order, i, 0, 0, true);
        }
        const visible = try alloc.alloc(usize, order.items.len);
        errdefer alloc.free(visible);
        for (order.items, visible) |idx, *slot| slot.* = idx;
        self.visible = visible;
        if (self.sel >= visible.len) self.sel = if (visible.len > 0) visible.len - 1 else 0;
        self.scroll = 0;
    }

    /// Walk one node of the session tree and then its children, writing the
    /// tree metadata of every row on the way (`flattenSessionTree`).
    fn sessionTreeWalk(
        self: *Overlay,
        alloc: std.mem.Allocator,
        rows: []SessionRow,
        shown: []const bool,
        parents: []const ?usize,
        walked: []bool,
        order: *std.ArrayList(usize),
        idx: usize,
        depth: u8,
        ancestor_continues: u64,
        last: bool,
    ) !void {
        if (walked[idx] or depth > 32) return;
        walked[idx] = true;
        rows[idx].depth = depth;
        rows[idx].last = last;
        rows[idx].ancestor_continues = ancestor_continues;
        try order.append(alloc, idx);
        // `const continues = depth > 0 ? !isLast : false;` is what a child of
        // this node carries for it, at the next bit of its ancestors.
        var child_bits = ancestor_continues;
        if (depth > 0 and !last) child_bits |= @as(u64, 1) << @intCast(depth);
        var children: usize = 0;
        for (parents, 0..) |p, j| {
            if (p != null and p.? == idx and shown[j] and !walked[j]) children += 1;
        }
        var seen: usize = 0;
        for (parents, 0..) |p, j| {
            if (p == null or p.? != idx or !shown[j] or walked[j]) continue;
            seen += 1;
            try self.sessionTreeWalk(alloc, rows, shown, parents, walked, order, j, depth + 1, child_bits, seen == children);
        }
    }

    /// Add text to the search text and filter the rows again.
    pub fn sessionSearchAppend(self: *Overlay, alloc: std.mem.Allocator, text: []const u8) !void {
        try self.appendSearch(alloc, text);
        try self.sessionFilter(alloc);
    }

    /// Remove the last character of the search text and filter again.
    pub fn sessionSearchBackspace(self: *Overlay, alloc: std.mem.Allocator) !void {
        try self.backspaceSearch(alloc);
        try self.sessionFilter(alloc);
    }

    /// Open a fresh settings picker at the preference named on the slash command.
    pub fn prefilterSettings(self: *Overlay, alloc: std.mem.Allocator, text: []const u8) !void {
        const query = std.mem.trim(u8, text, " \t");
        if (query.len == 0) return;
        if (self.isSettings()) return self.settingsSearchAppend(alloc, query);

        // Native toggle indexes refer directly to the original item list.
        var best: ?i32 = null;
        for (self.items, 0..) |label, i| {
            const score = settingsScore(query, label) orelse continue;
            if (best == null or score < best.?) {
                best = score;
                self.sel = i;
            }
        }
        if (best == null) {
            self.items = &.{};
            self.hint = "No matching setting. Esc returns to the editor.";
        }
    }

    /// Add text to the search text of the settings list and filter again.
    pub fn settingsSearchAppend(self: *Overlay, alloc: std.mem.Allocator, text: []const u8) !void {
        try self.appendSearch(alloc, text);
        try self.settingsFilter(alloc);
    }

    /// Paste into the same one-line search that receives typed characters.
    pub fn pasteSettingsSearch(self: *Overlay, alloc: std.mem.Allocator, text: []const u8) !void {
        const view = std.unicode.Utf8View.init(text) catch return;
        var it = view.iterator();
        var clean: std.ArrayList(u8) = .empty;
        defer clean.deinit(alloc);
        var separator = false;
        while (it.nextCodepointSlice()) |bytes| {
            const cp = std.unicode.utf8Decode(bytes) catch unreachable;
            if (cp <= ' ' or (cp >= 0x7f and cp <= 0x9f)) {
                separator = true;
                continue;
            }
            if (separator and (clean.items.len > 0 or self.search.len > 0)) try clean.append(alloc, ' ');
            separator = false;
            try clean.appendSlice(alloc, bytes);
        }
        if (clean.items.len > 0) try self.settingsSearchAppend(alloc, clean.items);
    }

    /// Remove the last character of the search text of the settings list and
    /// filter again.
    pub fn settingsSearchBackspace(self: *Overlay, alloc: std.mem.Allocator) !void {
        try self.backspaceSearch(alloc);
        try self.settingsFilter(alloc);
    }

    /// Put text at the end of the search text.
    fn appendSearch(self: *Overlay, alloc: std.mem.Allocator, text: []const u8) !void {
        if (text.len == 0) return;
        const next = try alloc.alloc(u8, self.search.len + text.len);
        // copyForwards, not @memcpy: the text can come from a buffer that
        // sits next to the new one, and @memcpy refuses to copy when the
        // two ranges touch.
        std.mem.copyForwards(u8, next[0..self.search.len], self.search);
        std.mem.copyForwards(u8, next[self.search.len..], text);
        if (self.search.len > 0) alloc.free(self.search);
        self.search = next;
    }

    /// Take one character off the end of the search text.
    fn backspaceSearch(self: *Overlay, alloc: std.mem.Allocator) !void {
        if (self.search.len == 0) return;
        var end = self.search.len;
        while (end > 0 and (self.search[end - 1] & 0xC0) == 0x80) end -= 1;
        if (end > 0) end -= 1;
        const next = try alloc.dupe(u8, self.search[0..end]);
        if (self.search.len > 0) alloc.free(self.search);
        self.search = next;
    }

    pub fn toggle(self: *Overlay) void {
        if (self.toggles) |t| {
            if (self.sel < t.len) t[self.sel] = !t[self.sel];
        }
    }

    pub fn getToggle(self: *const Overlay, idx: usize) ?bool {
        if (self.toggles) |t| {
            if (idx < t.len) return t[idx];
        }
        return null;
    }

    /// Pi's settings selector: the settings of pi, in pi's order, with the
    /// value of each one.
    pub fn initSettings(rows: []SettingRow, title: []const u8) Overlay {
        return .{
            .items = &.{},
            .setting_rows = rows,
            .title = title,
            .kind = .settings,
        };
    }

    /// True when the overlay is pi's settings list.
    pub fn isSettings(self: *const Overlay) bool {
        return self.setting_rows != null;
    }

    /// The number of rows the settings selector shows.
    pub fn settingCount(self: *const Overlay) usize {
        const rows = self.setting_rows orelse return 0;
        if (self.setting_visible) |v| return v.len;
        return rows.len;
    }

    /// The row the settings selector shows at the index of its visible list.
    pub fn settingRow(self: *const Overlay, idx: usize) ?*const SettingRow {
        const rows = self.setting_rows orelse return null;
        if (self.setting_visible) |v| {
            if (idx >= v.len) return null;
            return &rows[v[idx]];
        }
        if (idx >= rows.len) return null;
        return &rows[idx];
    }

    /// The index of the selected row in the list of the rows.
    pub fn settingIndex(self: *const Overlay) ?usize {
        const rows = self.setting_rows orelse return null;
        if (self.setting_visible) |v| {
            if (self.sel >= v.len) return null;
            return v[self.sel];
        }
        if (self.sel >= rows.len) return null;
        return self.sel;
    }

    /// Keep the rows whose label matches the search, the way pi's settings
    /// list does: every token of the search must match, and the best match
    /// comes first.
    pub fn settingsFilter(self: *Overlay, alloc: std.mem.Allocator) !void {
        const rows = self.setting_rows orelse return;
        if (self.setting_visible) |v| {
            alloc.free(v);
            self.setting_visible = null;
        }
        const query = std.mem.trim(u8, self.search, " \t");
        if (query.len == 0) return;
        const Hit = struct { index: usize, score: i32 };
        var hits: std.ArrayList(Hit) = .empty;
        defer hits.deinit(alloc);
        for (rows, 0..) |row, i| {
            const exact_key = if (row.config_key) |key| std.ascii.eqlIgnoreCase(query, key) else false;
            const score = if (exact_key or std.ascii.eqlIgnoreCase(query, row.id))
                std.math.minInt(i32)
            else
                settingsScore(query, row.label) orelse continue;
            try hits.append(alloc, .{ .index = i, .score = score });
        }
        // Pi sorts the matches by their score, and keeps the order of the
        // list for the matches that score the same.
        var i: usize = 1;
        while (i < hits.items.len) : (i += 1) {
            const hit = hits.items[i];
            var j = i;
            while (j > 0 and hits.items[j - 1].score > hit.score) : (j -= 1) {
                hits.items[j] = hits.items[j - 1];
            }
            hits.items[j] = hit;
        }
        const visible = try alloc.alloc(usize, hits.items.len);
        for (hits.items, visible) |hit, *slot| slot.* = hit.index;
        self.setting_visible = visible;
        self.sel = 0;
        self.scroll = 0;
    }

    /// Cycle the value of the selected row, the way pi's settings list does:
    /// the next value of the row, wrapping around.
    ///
    /// Returns the index of the row that changed, or null when the row has
    /// no value to cycle.
    pub fn cycleSetting(self: *Overlay, alloc: std.mem.Allocator) !?usize {
        const index = self.settingIndex() orelse return null;
        const rows = self.setting_rows.?;
        const row = &rows[index];
        if (row.values.len == 0) return null;
        const next = nextSettingValue(row);
        const owned = try alloc.dupe(u8, next);
        if (row.value.len > 0) alloc.free(row.value);
        row.value = owned;
        return index;
    }

    /// pi's current-model marker: a row names the session's model either as
    /// the `provider/id` ref or as the bare id.
    fn isCurrent(self: *const Overlay, item: []const u8) bool {
        const current = self.current orelse return false;
        if (std.mem.eql(u8, item, current)) return true;
        return item.len > current.len and std.mem.endsWith(u8, item, current) and
            item[item.len - current.len - 1] == '/';
    }

    fn itemSlice(self: *const Overlay) []const []const u8 {
        if (self.dyn_items) |d| {
            // Cast [][]u8 to []const []const u8
            const ptr: [*]const []const u8 = @ptrCast(d.ptr);
            return ptr[0..d.len];
        }
        return self.items;
    }

    fn itemCount(self: *const Overlay) usize {
        if (self.session_rows) |rows| {
            if (self.visible) |v| return v.len;
            return rows.len;
        }
        if (self.setting_rows) |rows| {
            if (self.setting_visible) |v| return v.len;
            return rows.len;
        }
        if (self.dyn_items) |d| return d.len;
        return self.items.len;
    }

    fn visibleStart(self: *const Overlay, rows: usize, visible: usize) usize {
        // A resize can leave fewer rows than the normal scroll window.
        if ((self.kind != .voice and self.kind != .keys) or visible == 0) return self.scroll;
        const first = self.sel + 1 -| visible;
        return @min(@max(first, self.scroll), self.sel, rows -| visible);
    }

    pub fn up(self: *Overlay) void {
        if (self.pi) |list| {
            list.up();
            return;
        }
        // A cursor the user moved stays on its session while rows arrive.
        if (self.kind == .session) self.session_touched = true;
        const n = self.itemCount();
        if (n == 0) return;
        if (self.sel > 0) self.sel -= 1 else self.sel = n - 1;
        self.fixScroll();
    }

    pub fn down(self: *Overlay) void {
        if (self.pi) |list| {
            list.down();
            return;
        }
        if (self.kind == .session) self.session_touched = true;
        const n = self.itemCount();
        if (n == 0) return;
        if (self.sel + 1 < n) self.sel += 1 else self.sel = 0;
        self.fixScroll();
    }

    /// True when the overlay is one of pi's bottom-anchored selector panels.
    pub fn isPanel(self: *const Overlay) bool {
        if (self.subagents) |panel| return panel.isBottom();
        return self.pi != null;
    }

    /// The rows the selector panel needs (0 for the centred boxes).
    pub fn panelHeight(self: *const Overlay, w: usize, screen_h: usize, footer_h: usize) usize {
        if (self.subagents) |panel| return panel.panelHeight(w, screen_h, footer_h);
        const list = self.pi orelse return 0;
        return list.height(w, screen_h, footer_h);
    }

    /// Paints a panel of the editor's slot into `h` rows from row `y0`.
    pub fn renderPanel(self: *const Overlay, frm: *Frame, y0: usize, h: usize, w: usize) !void {
        if (self.subagents) |panel| return panel.renderPanel(frm, y0, h, w);
        if (self.pi) |list| return list.render(frm, y0, h, w);
    }

    pub fn fixScroll(self: *Overlay) void {
        // The settings list centres its visible rows on the selection, the
        // way pi's list does, so it has no scroll of its own.
        if (self.setting_rows != null) return;
        if (self.sel < self.scroll) self.scroll = self.sel;
        if (self.sel >= self.scroll + max_vis) self.scroll = self.sel - max_vis + 1;
    }

    pub fn selected(self: *const Overlay) ?[]const u8 {
        if (self.pi) |list| {
            const row = list.selected() orelse return null;
            return row.id;
        }
        if (self.session_rows) |rows| {
            if (rows.len == 0) return null;
            const row = self.visibleRow(self.sel) orelse return null;
            return row.sid;
        }
        if (self.setting_rows != null) {
            // The settings list names the setting that is selected.
            const row = self.settingRow(self.sel) orelse return null;
            return row.id;
        }
        const items = self.itemSlice();
        if (items.len == 0) return null;
        return items[self.sel];
    }

    /// pi shows the selector's title on the left of the header line; pz's
    /// native boxes show theirs in the top border of the box.
    pub fn titleText(self: *const Overlay) []const u8 {
        // pi's rename panel has no title of its own: the box is a plain rule
        // (`buildBaseLayout(panel, { showHeader: false })`).
        if (self.session_selector and self.session_rename != null) return "";
        if (self.session_selector) return self.session_scope.title();
        return self.title;
    }

    /// Turn the picker into pi's `/resume` selector: pi's title, header line
    /// and hint lines, and the two directories its scopes list
    /// (`session-selector.js` `SessionSelectorComponent`).
    pub fn enablePiResume(self: *Overlay, alloc: std.mem.Allocator, dir: []const u8, root: ?[]const u8) !void {
        self.session_dir = try alloc.dupe(u8, dir);
        if (root) |r| self.session_root = try alloc.dupe(u8, r);
        self.session_selector = true;
    }

    /// The row the cursor is on, when the list has one.
    pub fn selectedRow(self: *const Overlay) ?*const SessionRow {
        const rows = self.session_rows orelse return null;
        if (self.visible) |v| {
            if (self.sel < v.len) return &rows[v[self.sel]];
            return null;
        }
        if (self.sel < rows.len) return &rows[self.sel];
        return null;
    }

    /// pi's delete confirmation:
    /// `startDeleteConfirmationForSelectedSession` refuses the session the run
    /// is in, and `handleInput` ignores every other key while it waits.
    pub fn startSessionDelete(self: *Overlay, alloc: std.mem.Allocator) !bool {
        const row = self.selectedRow() orelse return false;
        if (self.session_current) |cur| {
            if (std.mem.eql(u8, cur, row.sid)) {
                try self.setSessionStatus(alloc, "Cannot delete the currently active session");
                return false;
            }
        }
        try self.setSessionTarget(alloc, row);
        self.session_confirm_delete = true;
        return true;
    }

    /// The delete confirmation ends, confirmed or cancelled.
    pub fn endSessionDelete(self: *Overlay, alloc: std.mem.Allocator) void {
        self.session_confirm_delete = false;
        self.clearSessionTarget(alloc);
    }

    fn setSessionTarget(self: *Overlay, alloc: std.mem.Allocator, row: *const SessionRow) !void {
        const sid = try alloc.dupe(u8, row.sid);
        errdefer alloc.free(sid);
        const path = try alloc.dupe(u8, row.path);
        self.clearSessionTarget(alloc);
        self.session_target = .{ .sid = sid, .path = path };
    }

    pub fn clearSessionTarget(self: *Overlay, alloc: std.mem.Allocator) void {
        const target = self.session_target orelse return;
        alloc.free(target.sid);
        if (target.path.len > 0) alloc.free(target.path);
        self.session_target = null;
    }

    pub fn setSessionStatus(self: *Overlay, alloc: std.mem.Allocator, text: []const u8) !void {
        if (self.session_status) |old| {
            if (old.len > 0) alloc.free(old);
        }
        self.session_status = try alloc.dupe(u8, text);
    }

    /// pi's `enterRenameMode`: the input starts with the session's name, and
    /// with nothing when the session has none (`this.renameInput.setValue(
    /// currentName ?? "")`).
    pub fn startSessionRename(self: *Overlay, alloc: std.mem.Allocator) !bool {
        const row = self.selectedRow() orelse return false;
        if (self.session_rename) |old| {
            if (old.len > 0) alloc.free(old);
            self.session_rename = null;
        }
        try self.setSessionTarget(alloc, row);
        self.session_rename = try alloc.dupe(u8, if (row.named) row.title else "");
        self.input_label = "Name";
        self.input_text = self.session_rename.?;
        self.input_cursor = true;
        return true;
    }

    pub fn renameType(self: *Overlay, alloc: std.mem.Allocator, cp: u21) !void {
        if (self.session_rename == null) return;
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &buf) catch return;
        const next = try alloc.alloc(u8, self.session_rename.?.len + n);
        std.mem.copyForwards(u8, next[0..self.session_rename.?.len], self.session_rename.?);
        std.mem.copyForwards(u8, next[self.session_rename.?.len ..], buf[0..n]);
        if (self.session_rename.?.len > 0) alloc.free(self.session_rename.?);
        self.session_rename = next;
        self.input_text = next;
    }

    pub fn renameBackspace(self: *Overlay, alloc: std.mem.Allocator) !void {
        const cur = self.session_rename orelse return;
        if (cur.len == 0) return;
        var end = cur.len - 1;
        while (end > 0 and (cur[end] & 0xC0) == 0x80) end -= 1;
        const next = try alloc.dupe(u8, cur[0..end]);
        if (cur.len > 0) alloc.free(cur);
        self.session_rename = next;
        self.input_text = next;
    }

    /// `exitRenameMode`: the input row goes away and the list is back.
    pub fn endSessionRename(self: *Overlay, alloc: std.mem.Allocator) void {
        if (self.session_rename) |name| {
            if (name.len > 0) alloc.free(name);
            self.session_rename = null;
        }
        self.clearSessionTarget(alloc);
        self.input_label = null;
        self.input_text = null;
        self.input_cursor = false;
    }

    /// pi's empty-list message (`session-selector.js` `SessionList.render`):
    /// the named filter or the scope decides what it suggests, and pi indents
    /// it by two columns.
    pub fn sessionEmptyMessage(self: *const Overlay) []const u8 {
        if (self.session_named_only) {
            return if (self.session_scope == .all)
                "  No named sessions found. Press ctrl+n to show all."
            else
                "  No named sessions in current folder. Press ctrl+n to show all, or Tab to view all.";
        }
        if (self.session_scope == .all) return "  No sessions found";
        return "  No sessions in current folder. Press Tab to view all.";
    }

    /// pi's two hint lines of the `/resume` selector
    /// (`SessionSelectorHeader.render`): `tab scope · re:<pattern> regex ·
    /// "phrase" exact` and `ctrl+s sort · ctrl+n named · ctrl+d delete ·
    /// ctrl+p path (off) · ctrl+r rename`. The delete confirmation and a status
    /// message take the place of both lines, as in pi.
    pub const SessionHints = struct { first: []const u8, second: []const u8 };

    pub fn sessionHints(self: *const Overlay, buf1: []u8, buf2: []u8) SessionHints {
        if (self.session_confirm_delete) {
            return .{
                .first = std.fmt.bufPrint(buf1, "Delete session? enter confirm \xc2\xb7 escape/ctrl+c cancel", .{}) catch "",
                .second = "",
            };
        }
        if (self.session_status) |status| return .{ .first = status, .second = "" };
        return .{
            .first = std.fmt.bufPrint(buf1, "tab scope \xc2\xb7 re:<pattern> regex \xc2\xb7 \"phrase\" exact", .{}) catch "",
            .second = std.fmt.bufPrint(
                buf2,
                "ctrl+s sort \xc2\xb7 ctrl+n named \xc2\xb7 ctrl+d delete \xc2\xb7 ctrl+p path {s} \xc2\xb7 ctrl+r rename",
                .{if (self.session_show_path) "(on)" else "(off)"},
            ) catch "",
        };
    }

    /// Part of pi's header line of the `Resume Session` selector: the text and
    /// whether pi draws it in the accent colour.
    pub const HeaderRun = struct {
        text: []const u8,
        accent: bool = false,
    };

    /// pi's header line, run by run (`SessionSelectorHeader.render`): the
    /// scope toggle, the name filter and the sort mode, the selected value of
    /// each in the accent colour and the literal around it muted.
    pub fn sessionHeaderRuns(self: *const Overlay, out: *[7]HeaderRun) usize {
        var n: usize = 0;
        const current_sel = self.session_scope == .current;
        if (self.sessionLoading()) |load| {
            // pi's loading header: `○ Current Folder | ` muted and `Loading
            // <loaded>/<total>` in the accent colour, whatever the scope
            // (`SessionSelectorHeader.render`).
            out[n] = .{ .text = "\u{25CB} Current Folder | " };
            n += 1;
            out[n] = .{ .text = load.progressLabel(), .accent = true };
            n += 1;
            out[n] = .{ .text = "  Name: " };
            n += 1;
            out[n] = .{ .text = if (self.session_named_only) "Named" else "All", .accent = true };
            n += 1;
            out[n] = .{ .text = "  Sort: " };
            n += 1;
            out[n] = .{ .text = self.session_sort.label(), .accent = true };
            n += 1;
            return n;
        }
        out[n] = .{ .text = if (current_sel) "\u{25C9} Current Folder" else "\u{25CB} Current Folder", .accent = current_sel };
        n += 1;
        out[n] = .{ .text = " | " };
        n += 1;
        out[n] = .{ .text = if (current_sel) "\u{25CB} All" else "\u{25C9} All", .accent = !current_sel };
        n += 1;
        out[n] = .{ .text = "  Name: " };
        n += 1;
        out[n] = .{ .text = if (self.session_named_only) "Named" else "All", .accent = true };
        n += 1;
        out[n] = .{ .text = "  Sort: " };
        n += 1;
        out[n] = .{ .text = self.session_sort.label(), .accent = true };
        n += 1;
        return n;
    }

    /// The load of the picker while it still has files to read.
    pub fn sessionLoading(self: *const Overlay) ?*session_load.Load {
        const load = self.session_load orelse return null;
        return if (load.done()) null else load;
    }

    /// A new load for the picker's rows (a scope switch, a rename, a
    /// delete): the old rows and load go, the cursor goes back to the top,
    /// and the rows the new load has read so far are shown. The overlay owns
    /// the load from the call on, also when the call fails.
    pub fn startSessionLoad(self: *Overlay, alloc: std.mem.Allocator, load: *session_load.Load) !void {
        if (self.session_load) |old| {
            old.destroy();
            self.session_load = null;
            self.session_rows = null;
        } else if (self.session_rows) |rows| {
            for (rows) |row| session_load.freeRow(alloc, row);
            alloc.free(rows);
            self.session_rows = null;
        }
        self.session_load = load;
        self.session_rows = load.loaded();
        self.sel = 0;
        self.scroll = 0;
        try self.sessionFilter(alloc);
    }

    /// The load read more rows: filter them again. pi's `setSessions`: an
    /// untouched selection goes back to the first row, a touched one keeps
    /// its session (`selectionTouched`). The session a delete confirmation
    /// or the rename panel waits on keeps the cursor too, so the row the
    /// key acts on is the row on screen.
    pub fn sessionRowsLoaded(self: *Overlay, alloc: std.mem.Allocator) !void {
        const load = self.session_load orelse return;
        // The load never moves a row it read, so the id stays valid.
        const keep: ?[]const u8 = if (self.session_target) |target|
            target.sid
        else if (self.session_touched)
            (if (self.selectedRow()) |row| row.sid else null)
        else if (!self.session_selector)
            // `/sessions` opens on the session the run is in, whenever its
            // row arrives; pi's selector opens on the first row.
            self.session_current
        else
            null;
        self.session_rows = load.loaded();
        try self.sessionFilter(alloc);
        if (keep) |sid| {
            // A session the filter hides leaves the cursor where it is.
            for (0..self.visibleCount()) |i| {
                const row = self.visibleRow(i) orelse break;
                if (std.mem.eql(u8, row.sid, sid)) {
                    self.sel = i;
                    break;
                }
            }
        } else self.sel = 0;
        self.fixScroll();
    }

    /// The width pi's header line takes.
    fn sessionHeaderWidth(self: *const Overlay) usize {
        var runs: [7]HeaderRun = undefined;
        const n = self.sessionHeaderRuns(&runs);
        var w: usize = 0;
        for (runs[0..n]) |run| w += wc.strwidth(run.text);
        return w;
    }


    /// The box a centred overlay paints, and the row plan that decides what it
    /// shows. IR-4 paints the same box in the editor slot of a regular-mode
    /// document (`boxRows` / `renderBox`).
    const BoxPlan = struct {
        /// Where the box's top-left corner goes.
        x0: usize = 0,
        y0: usize = 0,
        /// The size of the box itself.
        w: usize,
        h: usize,
        /// The rows of the list part that are shown.
        vis_n: usize,
        /// The rows the search line and the blank under it take (session
        /// picker, settings list).
        search_rows: usize,
        /// The label column of pi's settings rows.
        label_col: usize,
        /// The width of the session picker's right-aligned columns.
        sess_time_w: usize,
        sess_tok_w: usize,
        /// The width the description of a setting wraps at.
        desc_width: usize,
        /// The session picker shows pi's columns; the settings list is pi's own
        /// list of settings.
        pi_columns: bool,
        is_settings: bool,
    };

    /// Paint the box in the middle of the frame: native pz and fullscreen.
    pub fn render(self: *const Overlay, frm: *Frame) !void {
        if (self.files) |files| {
            try files.render(frm);
            return;
        }
        if (self.blackhole) |widget| {
            try widget.render(frm);
            return;
        }
        if (self.subagents) |panel| {
            if (!panel.isBottom()) try panel.renderBox(frm, 0, 0, frm.w, frm.h);
            return;
        }
        if (self.pi) |list| {
            // The caller lays the panel out at the bottom of the frame; the
            // overlay is only asked to paint the box kinds here.
            return list.render(frm, 0, 0, 0);
        }
        var plan = self.measure(frm.w, frm.h, false) orelse return;
        plan.x0 = (frm.w - plan.w) / 2;
        plan.y0 = (frm.h - plan.h) / 2;
        try self.paintBox(frm, plan);
    }

    /// The rows the box needs when it is painted full width into `avail_h`
    /// rows (0 for pi's list panels, and for a box that does not fit).
    ///
    /// Pi's `showSelector` (`im:3979-4000`) clears the editor container and
    /// puts the selector in it, so in a regular-mode document a selector is as
    /// tall as its box and sits where the editor was (IR-4).
    pub fn boxRows(self: *const Overlay, w: usize, avail_h: usize) usize {
        // P19: the files browser is a full-screen overlay; in a regular-mode
        // document it takes the whole editor slot (`IR-4`).
        if (self.files != null or self.blackhole != null) return avail_h;
        if (self.subagents != null) return avail_h;
        if (self.isPanel()) return 0;
        const plan = self.measure(w, avail_h, true) orelse return 0;
        return plan.h;
    }

    /// The first row the overlay paints on when it is a box of its own in the
    /// frame (P-5: the top border that marks an overlay as it opens). Null for
    /// the overlays the caller places itself: pi's panels in the editor's slot
    /// and the ones that fill it.
    pub fn topRow(self: *const Overlay, frm_w: usize, frm_h: usize) ?usize {
        if (self.pi != null or self.isPanel()) return null;
        // The files browser, the blackhole widget and the subagents box start
        // at the frame's first row.
        if (self.files != null or self.blackhole != null or self.subagents != null) return 0;
        const plan = self.measure(frm_w, frm_h, false) orelse return null;
        return (frm_h -| plan.h) / 2;
    }

    /// Paint the box full width, starting at row `y0`, in `avail_h` rows: the
    /// editor slot of a regular-mode document (IR-4). The footer belongs to
    /// the caller and goes under it.
    pub fn renderBox(self: *const Overlay, frm: *Frame, y0: usize, w: usize, avail_h: usize) !void {
        if (self.files) |files| {
            try files.renderArea(frm, 0, y0, w, avail_h);
            return;
        }
        if (self.blackhole) |widget| {
            try widget.renderArea(frm, 0, y0, w, avail_h);
            return;
        }
        if (self.subagents) |panel| {
            if (!panel.isBottom()) try panel.renderBox(frm, 0, y0, w, avail_h);
            return;
        }
        if (self.isPanel()) return;
        var plan = self.measure(w, avail_h, true) orelse return;
        plan.x0 = 0;
        plan.y0 = y0;
        try self.paintBox(frm, plan);
    }

    /// True when pi draws this picker as a full-width panel in the editor's
    /// slot: `/settings` and `/resume`. Pi's `showSelector`
    /// (`im:3979-4000`) clears the editor container and adds the selector to
    /// it, and both selectors are `new DynamicBorder()` + their list + `new
    /// DynamicBorder()` (`settings-selector.js:634-747`,
    /// `session-selector.js:634-643`): a full-width rule top and bottom, no
    /// side borders, no box over the chat.
    pub fn piSlot(self: *const Overlay) bool {
        if (self.files != null or self.blackhole != null or self.subagents != null) return false;
        if (self.isPanel()) return false;
        return switch (self.kind) {
            .settings, .session => true,
            else => false,
        };
    }

    /// The rows pi's panel needs in the editor's slot (0 when it does not fit).
    pub fn piSlotRows(self: *const Overlay, w: usize, avail_h: usize) usize {
        if (self.session_selector and self.session_rename != null) {
            return if (slot_rename_rows > avail_h) 0 else slot_rename_rows;
        }
        const plan = self.measure(w, avail_h, true) orelse return 0;
        const title_rows: usize = if (self.kind == .session and self.title.len > 0) 1 else 0;
        const want = plan.h + title_rows;
        return if (want > avail_h) 0 else want;
    }

    /// Paint pi's full-width panel in `avail_h` rows from row `y0`: pi's
    /// `DynamicBorder` rules, the search line at column 0 (`Input`'s `> `
    /// prompt), the rows, the count, the description and the hint. No cell
    /// outside the rows it fills is touched, and every row it owns is painted.
    pub fn renderPiSlot(self: *const Overlay, frm: *Frame, y0: usize, w: usize, avail_h: usize) !void {
        if (w == 0 or avail_h == 0) return;
        // UX-12r: pi's rename panel in the editor's slot: the rule, a blank,
        // `Rename Session`, a blank, the input, a blank, its hint line, a
        // blank and the second rule (`enterRenameMode`'s `buildBaseLayout`
        // with `showHeader: false`).
        if (self.session_selector and self.session_rename != null) {
            if (y0 + slot_rename_rows > frm.h) return;
            const t2 = theme_mod.get();
            const rule_st = Style{ .fg = t2.border_c };
            const panel_title_st = Style{ .fg = t2.accent, .bold = true };
            const muted2 = Style{ .fg = t2.dim };
            const body2 = Style{ .fg = t2.text };
            var py = y0;
            while (py < y0 + slot_rename_rows) : (py += 1) {
                var px: usize = 0;
                while (px < w) : (px += 1) try frm.set(px, py, ' ', .{});
            }
            try fillRow(frm, y0, w, 0x2500, rule_st);
            var tx: usize = 1;
            try writeClipped(frm, &tx, w, y0 + 2, "Rename Session", panel_title_st);
            var ix: usize = 1;
            try writeClipped(frm, &ix, w, y0 + 4, "> ", muted2);
            try writeClipped(frm, &ix, w, y0 + 4, self.session_rename.?, body2);
            if (ix < w) try frm.set(ix, y0 + 4, 0x2588, Style{ .fg = t2.accent });
            var hx: usize = 1;
            try writeClipped(frm, &hx, w, y0 + 6, "enter to save \u{00B7} escape to cancel", muted2);
            try fillRow(frm, y0 + slot_rename_rows - 1, w, 0x2500, rule_st);
            return;
        }
        const plan = self.measure(w, avail_h, true) orelse return;
        const t = theme_mod.get();
        const border_st = Style{ .fg = t.border_c };
        const title_st = Style{ .fg = t.accent, .bold = true };
        const muted_st = Style{ .fg = t.dim };
        const body_st = Style{ .fg = t.text };
        const sel_st = Style{ .fg = .{ .rgb = 0x81a1c1 }, .bold = true };
        const end = w;
        const h = plan.h + (if (self.kind == .session and self.title.len > 0) @as(usize, 1) else 0);
        const last = y0 + h - 1;
        if (last >= frm.h) return;

        // The panel owns its rows.
        var fy = y0;
        while (fy <= last) : (fy += 1) {
            var fx: usize = 0;
            while (fx < end) : (fx += 1) try frm.set(fx, fy, ' ', .{});
        }
        var row = y0;
        try fillRow(frm, row, end, 0x2500, border_st); // ─
        row += 1;

        if (self.kind == .session and self.title.len > 0) {
            var x: usize = 0;
            try writeClipped(frm, &x, end, row, self.title, title_st);
            row += 1;
        }

        const settings_count = self.settingCount();
        const is_settings = plan.is_settings;
        const row_count = self.itemCount();
        if (plan.search_rows > 0) {
            // pi's `Input`: the `> ` prompt at column 0, then the query.
            var x: usize = 0;
            try frm.set(x, row, '>', muted_st);
            x += 1;
            try frm.set(x, row, ' ', muted_st);
            x += 1;
            var ti: usize = 0;
            while (ti < self.search.len and x + 1 < end) {
                const n = std.unicode.utf8ByteSequenceLength(self.search[ti]) catch break;
                if (ti + n > self.search.len) break;
                const cp = std.unicode.utf8Decode(self.search[ti .. ti + n]) catch break;
                const cw = wc.wcwidth(cp);
                if (x + cw >= end) break;
                try frm.set(x, row, cp, body_st);
                x += cw;
                ti += n;
            }
            // UX-45: pi's `Input` renders the `> ` prompt and leaves the cell
            // after the query to the terminal cursor (`input.js:343`; the fake
            // cursor is dropped when the hardware cursor is shown,
            // `tui.js:resolveFakeCursors`). No glyph is drawn here;
            // `piSlotCursor` tells the frame where the cursor goes.
            row += 1;
            row += 1; // the blank line under the search
        }
        // The list's window: pi centres the settings selection.
        var window_start = self.visibleStart(row_count, plan.vis_n);
        if (is_settings) {
            const half = settings_max_vis / 2;
            window_start = if (self.sel > half) self.sel - half else 0;
            if (row_count > plan.vis_n) window_start = @min(window_start, row_count -| plan.vis_n);
        }
        var i: usize = 0;
        while (i < plan.vis_n and row < last) : (i += 1) {
            const idx = window_start + i;
            if (idx >= row_count) break;
            const is_sel = idx == self.sel;
            const row_st = if (is_sel) sel_st else body_st;
            var x: usize = 0;
            if (self.session_rows != null) {
                const row_data = self.visibleRow(idx) orelse break;
                try writeClipped(frm, &x, end, row, if (is_sel) "> " else "  ", if (is_sel) sel_st else Style{});
                // Pi's right column (UX-12): the message count and the age, with the
                // session's path (`ctrl+p`) or, in the `All` scope, its folder in front.
                var right_buf: [1056]u8 = undefined;
                const right = sessionRightText(&right_buf, row_data, self.session_show_path, self.session_scope == .all, self.session_home);
                const right_w = wc.strwidth(right);
                const right_x = if (end > right_w + 2) end - right_w else end;
                // UX-12k: pi's tree prefix of the row (`buildTreePrefix`).
                {
                    var tree_buf: [128]u8 = undefined;
                    const tree = sessionTreePrefix(&tree_buf, row_data);
                    if (tree.len > 0) try writeClipped(frm, &x, right_x -| 2, row, tree, row_st);
                }
                try writeEllipsis(frm, x, right_x -| 2, row, row_data.title, row_st);
                if (right_w + 2 <= end) try writeRight(frm, right_x, right_w, row, right, muted_st);
            } else if (is_settings) {
                const row_data = self.settingRow(idx) orelse break;
                try writeClipped(frm, &x, end, row, if (is_sel) "\xe2\x86\x92 " else "  ", if (is_sel) sel_st else Style{});
                const label_fit = clipCols(row_data.label, plan.label_col);
                _ = try frm.write(x, row, label_fit, row_st);
                x += wc.strwidth(label_fit);
                while (x < 2 + plan.label_col) : (x += 1) try frm.set(x, row, ' ', .{});
                x = 2 + plan.label_col;
                if (x + 1 < end) {
                    try frm.set(x, row, ' ', .{});
                    x += 1;
                }
                if (x < end) try frm.set(x, row, ' ', .{});
                x += 1;
                if (x < end) {
                    const value_fit = clipCols(row_data.value, end - x);
                    _ = try frm.write(x, row, value_fit, row_st);
                }
            } else {
                const item = self.itemSlice()[idx];
                const label = if (self.kind == .model) shortLabel(item) else item;
                try writeClipped(frm, &x, end, row, if (is_sel) "> " else "  ", if (is_sel) sel_st else Style{});
                try writeClipped(frm, &x, end, row, label, row_st);
            }
            row += 1;
        }
        if (is_settings and settings_count == 0 and row < last) {
            var x: usize = 2;
            try writeClipped(frm, &x, end, row, "No matching settings", muted_st);
            row += 1;
        } else if (row_count == 0 and !is_settings and row < last) {
            var x: usize = 2;
            try writeClipped(frm, &x, end, row, "No entries found", muted_st);
            row += 1;
        }

        // The count of the rows, pi's `  (i/n)` (`settings-list.js`, the tree's
        // `truncateToWidth(theme.fg("muted", ...))`).
        if (is_settings and settings_count > settings_max_vis and row < last) {
            var buf: [32]u8 = undefined;
            const text = std.fmt.bufPrint(&buf, "  ({d}/{d})", .{ self.sel + 1, settings_count }) catch "  ";
            var x: usize = 0;
            try writeClipped(frm, &x, end, row, text, muted_st);
            row += 1;
        }
        if (is_settings) {
            row += 1; // the blank line above the description
            if (self.settingRow(self.sel)) |chosen| {
                var lines: [max_desc_lines][]const u8 = undefined;
                const n = wrapText(chosen.description, if (end > 4) end - 4 else 1, &lines);
                for (lines[0..n]) |line| {
                    if (row >= last) break;
                    var x: usize = 2;
                    try writeClipped(frm, &x, end, row, line, muted_st);
                    row += 1;
                }
            }
            row += 1; // the blank line before the hint
        }
        if (self.hint) |hint| {
            if (hint.len > 0 and row < last) {
                var x: usize = 2;
                try writeClipped(frm, &x, end, row, hint, muted_st);
                row += 1;
            }
        }
        try fillRow(frm, last, end, 0x2500, border_st);
    }

    /// The cell of pi's panel the terminal cursor belongs on: the search
    /// prompt's cursor, after `> ` and the query (`Input.render`, the
    /// `CURSOR_MARKER` position). Null when the panel has no search line.
    pub const SlotCursor = struct { row: usize, col: usize };

    pub fn piSlotCursor(self: *const Overlay, y0: usize, w: usize, avail_h: usize) ?SlotCursor {
        // pi's rename panel focuses its `Input`: the cursor sits after `> `
        // and the name (`renameInput.focused = true`).
        if (self.session_selector) if (self.session_rename) |name| {
            const col = 3 + wc.strwidth(name);
            return .{ .row = y0 + 4, .col = if (col < w) col else if (w > 0) w - 1 else 0 };
        };
        const plan = self.measure(w, avail_h, true) orelse return null;
        if (plan.search_rows == 0) return null;
        const title_rows: usize = if (self.kind == .session and self.title.len > 0) 1 else 0;
        const col = 2 + wc.strwidth(self.search);
        return .{ .row = y0 + 1 + title_rows, .col = if (col < w) col else if (w > 0) w - 1 else 0 };
    }

    /// Measure the box for `avail_w` x `avail_h` of room. `full_width` is the
    /// editor-slot form: the box fills the columns it is given, the way pi's
    /// selector fills the editor container, instead of the width its content
    /// needs.
    fn measure(self: *const Overlay, avail_w: usize, avail_h: usize, full_width: bool) ?BoxPlan {
        // UX-12r: pi's rename panel is the whole selector — the title, the
        // input and the hint line, with no header line, no search line and no
        // hints (`enterRenameMode`).
        if (self.session_selector and self.session_rename != null) {
            const panel_w = if (full_width) avail_w else @min(avail_w, 60);
            if (panel_w < 8 or avail_h < 7) return null;
            return .{
                .w = panel_w,
                .h = 7,
                .vis_n = 5,
                .search_rows = 0,
                .label_col = 0,
                .sess_time_w = 0,
                .sess_tok_w = 0,
                .desc_width = 1,
                .pi_columns = true,
                .is_settings = false,
            };
        }
        const items = self.itemSlice();
        const sess_rows = self.session_rows;
        const hint_text = self.hint;
        const has_hint = hint_text != null and hint_text.?.len > 0;
        const has_input = self.input_label != null and self.input_text != null;

        // Compute box dimensions
        var max_w: usize = wc.strwidth(self.titleText());
        var vis_n = @min(items.len, max_vis);
        var sess_time_w: usize = 0;
        var sess_tok_w: usize = 0;
        // The session picker shows pi's columns and pi's search line.
        const pi_columns = self.kind == .session;
        // The settings list is pi's list of settings: a search line, the
        // label of every setting, its value, and the description of the
        // selected one.
        const is_settings = self.setting_rows != null;
        const settings_count = self.settingCount();
        var settings_label_col: usize = 0;
        var search_rows: usize = if (pi_columns or is_settings) @as(usize, 2) else @as(usize, 0);
        // pi's resume selector adds its header line above the search line:
        // the scope toggle, the name filter and the sort mode.
        if (pi_columns and self.session_selector) {
            search_rows += 1;
            const header_w = self.sessionHeaderWidth() + 4;
            if (header_w > max_w) max_w = header_w;
        }
        if (pi_columns or is_settings) {
            const search_w = wc.strwidth(self.search) + 4;
            if (search_w > max_w) max_w = search_w;
        }
        if (is_settings) {
            vis_n = @min(settings_count, settings_max_vis);
            settings_label_col = settingsLabelWidth(self.setting_rows.?);
            var value_w: usize = 0;
            for (self.setting_rows.?) |row| {
                const vw = wc.strwidth(row.value);
                if (vw > value_w) value_w = vw;
            }
            // The cursor, the label column, the separator and the value.
            const row_w = 2 + settings_label_col + 2 + value_w;
            if (row_w > max_w) max_w = row_w;
        } else if (sess_rows) |rows| {
            vis_n = @min(self.visibleCount(), max_vis);
            for (rows) |row| {
                const title_w = wc.strwidth(row.title);
                const time_w = wc.strwidth(row.time);
                const tok_w = wc.strwidth(row.tokens);
                // The tree indent and the branch marker are part of the row.
                // pi's `buildTreePrefix`: three columns per ancestor.
                const indent_w: usize = @as(usize, row.depth) * 3;
                const right_w: usize = if (pi_columns) sessionRightWidth(row, self.session_show_path, self.session_scope == .all, self.session_home) else 2 + time_w + 2 + tok_w;
                const row_w = indent_w + title_w + 2 + right_w;
                if (row_w + 4 > max_w) max_w = row_w + 4;
                if (time_w > sess_time_w) sess_time_w = time_w;
                if (tok_w > sess_tok_w) sess_tok_w = tok_w;
            }
        } else {
            for (items, 0..) |item, i| {
                const label = if (self.kind == .model) shortLabel(item) else item;
                // pi marks the current model before the id (`→ ● id`), and a
                // model row carries the model's facts after it as badges.
                const marker: usize = if (self.kind == .model) 2 else 0;
                var lw = wc.strwidth(label) + marker;
                if (self.kind == .model) {
                    if (self.model_facts) |facts| {
                        if (i < facts.len) {
                            var badge_buf: [max_badges]u8 = undefined;
                            const badges = modelBadges(facts[i], &badge_buf);
                            if (badges.len > 0) lw += 2 + wc.strwidth(badges);
                        }
                    }
                }
                if (lw + 4 > max_w) max_w = lw + 4;
            }
        }
        if (has_hint) {
            const hw = wc.strwidth(hint_text.?) + 4;
            if (hw > max_w) max_w = hw;
        }
        if (has_input) {
            const iw = wc.strwidth(self.input_label.?) + 2 + wc.strwidth(self.input_text.?) + if (self.input_cursor) @as(usize, 1) else @as(usize, 0);
            if (iw + 4 > max_w) max_w = iw + 4;
        }
        // pi's `/resume` selector has two hint lines; pz's boxes have one.
        var hint_rows: usize = if (has_hint) 1 else 0;
        var pi_hint_buf1: [96]u8 = undefined;
        var pi_hint_buf2: [192]u8 = undefined;
        var pi_hints: SessionHints = .{ .first = "", .second = "" };
        if (self.session_selector and self.kind == .session) {
            pi_hints = self.sessionHints(&pi_hint_buf1, &pi_hint_buf2);
            hint_rows = if (pi_hints.second.len > 0) 2 else 1;
            const hw = @max(wc.strwidth(pi_hints.first), wc.strwidth(pi_hints.second)) + 4;
            if (hw > max_w) max_w = hw;
        }
        const extra_rows: usize = hint_rows + (if (has_input) @as(usize, 1) else @as(usize, 0)) + search_rows;
        const box_w = if (full_width) avail_w else @min(max_w + 4, avail_w);
        // The settings list shows the count of its rows when it scrolls, a
        // blank line, the description of the selected setting, and a blank
        // line before the hint.
        var desc_lines: usize = 0;
        var settings_rows_extra: usize = 0;
        var desc_width: usize = 1;
        if (is_settings) {
            const content_w = if (box_w > 6) box_w - 4 else 1;
            desc_width = if (content_w > 2) content_w - 2 else 1;
            desc_lines = settingsDescriptionLines(self.settingRow(self.sel), desc_width);
            settings_rows_extra = desc_lines + 2;
            if (settings_count > settings_max_vis) settings_rows_extra += 1;
        }
        const total_extra = extra_rows + settings_rows_extra;
        const max_item_rows: usize = if (avail_h > 2 + total_extra) avail_h - 2 - total_extra else 0;
        vis_n = @min(vis_n, max_item_rows);
        // A search that matches nothing leaves one line that says so, the way
        // pi's list does.
        if (is_settings and settings_count == 0 and max_item_rows > 0) vis_n = 1;
        const box_h = vis_n + 2 + total_extra;

        if (box_w < 8 or box_h > avail_h) return null;

        return .{
            .w = box_w,
            .h = box_h,
            .vis_n = vis_n,
            .search_rows = search_rows,
            .label_col = settings_label_col,
            .sess_time_w = sess_time_w,
            .sess_tok_w = sess_tok_w,
            .desc_width = desc_width,
            .pi_columns = pi_columns,
            .is_settings = is_settings,
        };
    }

    /// Paint a measured box into `frm`.
    fn paintBox(self: *const Overlay, frm: *Frame, plan: BoxPlan) !void {
        const t = theme_mod.get();
        const items = self.itemSlice();
        const sess_rows = self.session_rows;
        const hint_text = self.hint;
        const has_hint = hint_text != null and hint_text.?.len > 0;
        const has_input = self.input_label != null and self.input_text != null;
        const x0 = plan.x0;
        const y0 = plan.y0;
        const box_w = plan.w;
        const box_h = plan.h;
        const vis_n = plan.vis_n;
        const search_rows = plan.search_rows;
        const is_settings = plan.is_settings;
        const pi_columns = plan.pi_columns;
        const settings_label_col = plan.label_col;
        const sess_time_w = plan.sess_time_w;
        const sess_tok_w = plan.sess_tok_w;
        const desc_width = plan.desc_width;
        const settings_count = self.settingCount();

        const border_rgb = switch (t.border_c) {
            .rgb => |v| v,
            else => 0x555555,
        };
        const heading_rgb = switch (t.md_heading) {
            .rgb => |v| v,
            else => 0xc5c8c6,
        };
        const border_st = Style{ .fg = .{ .rgb = border_rgb } };
        const title_st = Style{ .fg = .{ .rgb = heading_rgb }, .bold = true };
        const item_st = Style{ .fg = .{ .rgb = 0xc5c8c6 } };
        const sel_st = Style{ .fg = .{ .rgb = 0x81a1c1 }, .bold = true };
        const bg: Color = .{ .rgb = 0x1d1f21 };
        const sel_bg: Color = .{ .rgb = 0x2d2f31 };
        // The colours of the search line.
        const dim_rgb: u24 = switch (t.dim) {
            .rgb => |v| v,
            else => 0x666666,
        };
        const text_rgb: u24 = switch (t.text) {
            .rgb => |v| v,
            else => 0xc5c8c6,
        };
        const accent_rgb: u24 = switch (t.accent) {
            .rgb => |v| v,
            else => 0x81a1c1,
        };

        // UX-12r: pi's rename panel (`enterRenameMode`), the way it paints in
        // the box pi's selector uses in a native run: a rule, then
        // ` Rename Session`, a blank line, the input with the name, a blank
        // line and ` enter to save · escape to cancel`, then a rule.
        if (self.session_selector and self.session_rename != null) {
            var py = y0;
            while (py < y0 + box_h and py < frm.h) : (py += 1) {
                var px = x0;
                while (px < x0 + box_w and px < frm.w) : (px += 1) {
                    try frm.set(px, py, ' ', Style{ .bg = bg });
                }
            }
            try frm.set(x0, y0, 0x250C, border_st); // ┌
            var bx2 = x0 + 1;
            while (bx2 < x0 + box_w - 1) : (bx2 += 1) try frm.set(bx2, y0, 0x2500, border_st);
            try frm.set(x0 + box_w - 1, y0, 0x2510, border_st); // ┐
            const panel_title_st = Style{ .fg = .{ .rgb = accent_rgb }, .bg = bg, .bold = true };
            var tx: usize = x0 + 2;
            try writeClipped(frm, &tx, x0 + box_w - 1, y0 + 1, "Rename Session", panel_title_st);
            // pi's `Input`: the `> ` prompt, the name, and the cursor.
            var ix: usize = x0 + 2;
            try writeClipped(frm, &ix, x0 + box_w - 1, y0 + 3, "> ", Style{ .fg = .{ .rgb = dim_rgb }, .bg = bg });
            try writeClipped(frm, &ix, x0 + box_w - 1, y0 + 3, self.session_rename.?, Style{ .fg = .{ .rgb = text_rgb }, .bg = bg });
            if (ix < x0 + box_w - 1) try frm.set(ix, y0 + 3, 0x2588, Style{ .fg = .{ .rgb = accent_rgb }, .bg = bg });
            var hx: usize = x0 + 2;
            try writeClipped(frm, &hx, x0 + box_w - 1, y0 + 5, "enter to save \u{00B7} escape to cancel", Style{ .fg = .{ .rgb = dim_rgb }, .bg = bg });
            const yb2 = y0 + box_h - 1;
            try frm.set(x0, yb2, 0x2514, border_st); // └
            var bb: usize = x0 + 1;
            while (bb < x0 + box_w - 1) : (bb += 1) try frm.set(bb, yb2, 0x2500, border_st);
            try frm.set(x0 + box_w - 1, yb2, 0x2518, border_st); // ┘
            return;
        }

        // Draw border and background
        //
        // UX-44: the box owns every cell of its rect. A row without text (the
        // blank line after the count, the blank before the hint) would
        // otherwise leave the chat's cells visible through the picker, which
        // the audit caught as ` Done.` inside the box.
        {
            var fy = y0;
            while (fy < y0 + box_h and fy < frm.h) : (fy += 1) {
                var fx = x0;
                while (fx < x0 + box_w and fx < frm.w) : (fx += 1) {
                    try frm.set(fx, fy, ' ', Style{ .bg = bg });
                }
            }
        }
        // Top border: ┌─ title ─┐
        try frm.set(x0, y0, 0x250C, border_st); // ┌
        {
            var x = x0 + 1;
            const title_w = wc.strwidth(self.title);
            const pad_total = box_w -| 2 -| title_w;
            const pad_l = pad_total / 2;
            const pad_r = pad_total - pad_l;
            var pi: usize = 0;
            while (pi < pad_l) : (pi += 1) {
                try frm.set(x, y0, 0x2500, border_st); // ─
                x += 1;
            }
            var ti: usize = 0;
            const title_text = self.titleText();
            while (ti < title_text.len) {
                const n = std.unicode.utf8ByteSequenceLength(title_text[ti]) catch break;
                if (ti + n > title_text.len) break;
                const cp = std.unicode.utf8Decode(title_text[ti .. ti + n]) catch break;
                if (x >= x0 + box_w - 1) break;
                try frm.set(x, y0, cp, title_st);
                x += wc.wcwidth(cp);
                ti += n;
            }
            pi = 0;
            while (pi < pad_r) : (pi += 1) {
                if (x >= x0 + box_w - 1) break;
                try frm.set(x, y0, 0x2500, border_st);
                x += 1;
            }
        }
        try frm.set(x0 + box_w - 1, y0, 0x2510, border_st); // ┐

        // pi's resume selector: the header line above the search line — the
        // scope toggle, the name filter and the sort mode
        // (`SessionSelectorHeader.render`).
        const head_rows: usize = if (pi_columns and self.session_selector) 1 else 0;
        if (head_rows == 1) {
            const y = y0 + 1;
            const muted_st = Style{ .fg = .{ .rgb = dim_rgb }, .bg = bg };
            const accent_st = Style{ .fg = .{ .rgb = accent_rgb }, .bg = bg };
            try frm.set(x0, y, 0x2502, border_st); // │
            var sx = x0 + 1;
            while (sx < x0 + box_w - 1) : (sx += 1) {
                try frm.set(sx, y, ' ', Style{ .bg = bg });
            }
            var x = x0 + 2;
            var runs: [7]HeaderRun = undefined;
            const n = self.sessionHeaderRuns(&runs);
            for (runs[0..n]) |run| {
                const st = if (run.accent) accent_st else muted_st;
                var ri: usize = 0;
                while (ri < run.text.len) {
                    if (x >= x0 + box_w - 2) break;
                    const len = std.unicode.utf8ByteSequenceLength(run.text[ri]) catch break;
                    if (ri + len > run.text.len) break;
                    const cp = std.unicode.utf8Decode(run.text[ri .. ri + len]) catch break;
                    const cw = wc.wcwidth(cp);
                    if (x + cw > x0 + box_w - 1) break;
                    try frm.set(x, y, cp, st);
                    x += cw;
                    ri += len;
                }
            }
            try frm.set(x0 + box_w - 1, y, 0x2502, border_st); // │
        }

        // The search line of the session picker and of the settings list,
        // and the blank line under it.
        if (pi_columns or is_settings) {
            const prompt_st = Style{ .fg = .{ .rgb = dim_rgb }, .bg = bg };
            const text_st = Style{ .fg = .{ .rgb = text_rgb }, .bg = bg };
            const cursor_st = Style{ .fg = .{ .rgb = accent_rgb }, .bg = bg };
            const y = y0 + 1 + head_rows;
            try frm.set(x0, y, 0x2502, border_st); // │
            var sx = x0 + 1;
            while (sx < x0 + box_w - 1) : (sx += 1) {
                try frm.set(sx, y, ' ', Style{ .bg = bg });
            }
            sx = x0 + 2;
            try frm.set(sx, y, '>', prompt_st);
            sx += 1;
            try frm.set(sx, y, ' ', prompt_st);
            sx += 1;
            var ti: usize = 0;
            while (ti < self.search.len) {
                if (sx >= x0 + box_w - 2) break;
                const n = std.unicode.utf8ByteSequenceLength(self.search[ti]) catch break;
                if (ti + n > self.search.len) break;
                const cp = std.unicode.utf8Decode(self.search[ti .. ti + n]) catch break;
                const cw = wc.wcwidth(cp);
                if (sx + cw > x0 + box_w - 1) break;
                try frm.set(sx, y, cp, text_st);
                sx += cw;
                ti += n;
            }
            if (sx < x0 + box_w - 2) try frm.set(sx, y, 0x2588, cursor_st);
            try frm.set(x0 + box_w - 1, y, 0x2502, border_st); // │

            const yb = y0 + 2 + head_rows;
            try frm.set(x0, yb, 0x2502, border_st); // │
            var bx = x0 + 1;
            while (bx < x0 + box_w - 1) : (bx += 1) {
                try frm.set(bx, yb, ' ', Style{ .bg = bg });
            }
            try frm.set(x0 + box_w - 1, yb, 0x2502, border_st); // │
        }

        // Items (scrolled window)
        var row: usize = 0;
        const row_count = self.itemCount();
        // The settings list centres its rows on the selection, the way pi's
        // list does.
        var window_start = self.visibleStart(row_count, plan.vis_n);
        if (is_settings) {
            const half = settings_max_vis / 2;
            window_start = if (self.sel > half) self.sel - half else 0;
            if (row_count > vis_n) window_start = @min(window_start, row_count - vis_n);
        }
        // UXJ-15: one badge column for the model rows, computed over the rows
        // this frame shows so every row agrees on it. A row keeps its whole id
        // when it fits; an id that does not is cut with `…` first, and the
        // badges are dropped only when not even a readable id fits.
        var model_badge_at: ?usize = null;
        if (self.kind == .model and self.model_facts != null) {
            const content_end = x0 + box_w - 2;
            const name_start = x0 + 6; // the cursor's two columns and the marker's two
            if (content_end > name_start + min_model_name_cols) {
                var widest_name: usize = 0;
                var widest_badges: usize = 0;
                var r: usize = 0;
                while (r < vis_n) : (r += 1) {
                    const idx = window_start + r;
                    if (idx >= row_count) break;
                    widest_name = @max(widest_name, wc.strwidth(shortLabel(items[idx])));
                    if (idx < self.model_facts.?.len) {
                        var badge_buf: [max_badges]u8 = undefined;
                        const badges = modelBadges(self.model_facts.?[idx], &badge_buf);
                        widest_badges = @max(widest_badges, wc.strwidth(badges));
                    }
                }
                const avail = content_end - name_start;
                const gap_and_badges = 2 + widest_badges;
                if (widest_badges > 0) {
                    if (widest_name + gap_and_badges <= avail) {
                        model_badge_at = name_start + widest_name + 2;
                    } else if (avail > gap_and_badges and avail - gap_and_badges >= min_model_name_cols) {
                        model_badge_at = content_end - widest_badges;
                    }
                }
            }
        }
        while (row < vis_n) : (row += 1) {
            const idx = window_start + row;
            if (idx >= row_count) break;
            const y = y0 + 1 + search_rows + row;
            const is_sel = idx == self.sel;
            const row_bg = if (is_sel) sel_bg else bg;
            const row_st = if (is_sel) sel_st else item_st;
            const prefix_st = Style{ .fg = if (is_sel) .{ .rgb = 0x81a1c1 } else .{ .default = {} } };

            try frm.set(x0, y, 0x2502, border_st); // │

            // Fill background
            var x = x0 + 1;
            while (x < x0 + box_w - 1) : (x += 1) {
                try frm.set(x, y, ' ', Style{ .bg = row_bg });
            }

            // Write prefix
            x = x0 + 2;
            // The settings list has pi's own cursor: an arrow on the selected
            // row. It is written with the row.
            if (!is_settings) {
                if (is_sel) {
                    try frm.set(x, y, '>', Style{ .fg = prefix_st.fg, .bg = row_bg, .bold = true });
                    x += 1;
                    try frm.set(x, y, ' ', Style{ .bg = row_bg });
                    x += 1;
                } else {
                    try frm.set(x, y, ' ', Style{ .bg = row_bg });
                    x += 1;
                    try frm.set(x, y, ' ', Style{ .bg = row_bg });
                    x += 1;
                }
            }

            if (sess_rows != null) {
                const row_data = self.visibleRow(idx) orelse break;
                const content_end = x0 + box_w - 2;
                const available = content_end - x;
                // Keep room for the label before adding right-aligned metadata.
                // A narrow terminal hides entire columns instead of overlapping
                // the selection prefix or calculating positions outside the box.
                const tok_w = if (available >= sess_tok_w + 10) sess_tok_w else 0;
                const tok_gap: usize = if (tok_w > 0) 2 else 0;
                const time_w = if (available >= tok_w + tok_gap + sess_time_w + 10) sess_time_w else 0;
                const tok_x = content_end - tok_w;
                const time_x = tok_x - tok_gap - time_w;
                const right_cols = sessionRightWidth(row_data, self.session_show_path, self.session_scope == .all, self.session_home);
                const title_end = if (pi_columns)
                    // Pi's columns: the name or the first message on the left,
                    // the message count and the age on the right.
                    (if (available >= right_cols + 4) content_end - right_cols - 2 else content_end)
                else if (time_w > 0) time_x - 2 else if (tok_w > 0) tok_x - 2 else content_end;
                // UX-12k: pi's `buildTreePrefix(node)` in front of the row.
                {
                    const row_style = Style{ .fg = row_st.fg, .bg = row_bg, .bold = row_st.bold };
                    var tree_buf: [128]u8 = undefined;
                    const tree = sessionTreePrefix(&tree_buf, row_data);
                    var ti2: usize = 0;
                    while (ti2 < tree.len and x < title_end) {
                        const n = std.unicode.utf8ByteSequenceLength(tree[ti2]) catch break;
                        if (ti2 + n > tree.len) break;
                        const cp = std.unicode.utf8Decode(tree[ti2 .. ti2 + n]) catch break;
                        const cw = wc.wcwidth(cp);
                        if (x + cw > title_end) break;
                        try frm.set(x, y, cp, row_style);
                        x += cw;
                        ti2 += n;
                    }
                }
                try writeEllipsis(
                    frm,
                    x,
                    title_end,
                    y,
                    row_data.title,
                    Style{ .fg = row_st.fg, .bg = row_bg, .bold = row_st.bold },
                );
                if (pi_columns) {
                    // Pi's right column: the message count and the age, with
                    // the session's path or its folder in front of them.
                    var right_buf: [1056]u8 = undefined;
                    const right = sessionRightText(&right_buf, row_data, self.session_show_path, self.session_scope == .all, self.session_home);
                    const right_w = wc.strwidth(right);
                    if (right_w + 2 <= available) {
                        try writeRight(
                            frm,
                            content_end - right_w,
                            right_w,
                            y,
                            right,
                            Style{ .fg = item_st.fg, .bg = row_bg },
                        );
                    }
                } else {
                    try writeRight(
                        frm,
                        time_x,
                        time_w,
                        y,
                        row_data.time,
                        Style{ .fg = item_st.fg, .bg = row_bg },
                    );
                    try writeRight(
                        frm,
                        tok_x,
                        tok_w,
                        y,
                        row_data.tokens,
                        Style{ .fg = item_st.fg, .bg = row_bg },
                    );
                }
            } else if (is_settings) {
                // Pi's settings row: the cursor, the label in the label
                // column, and the value of the setting after it.
                const row_data = self.settingRow(idx) orelse break;
                const content_end = x0 + box_w - 2;
                if (is_sel) {
                    try frm.set(x, y, 0x2192, Style{ .fg = .{ .rgb = accent_rgb }, .bg = row_bg, .bold = true }); // →
                    x += 1;
                    try frm.set(x, y, ' ', Style{ .bg = row_bg });
                    x += 1;
                } else {
                    try frm.set(x, y, ' ', Style{ .bg = row_bg });
                    x += 1;
                    try frm.set(x, y, ' ', Style{ .bg = row_bg });
                    x += 1;
                }
                // The label, in pi's label column.
                const label_x = x;
                const label_end = @min(x + settings_label_col, content_end);
                const fit = clipCols(row_data.label, label_end - label_x);
                _ = try frm.write(label_x, y, fit, Style{
                    .fg = row_st.fg,
                    .bg = row_bg,
                    .bold = row_st.bold,
                });
                var px = label_x + wc.strwidth(fit);
                while (px < label_end) : (px += 1) {
                    try frm.set(px, y, ' ', Style{ .bg = row_bg });
                }
                x = label_end;
                // The separator between the label and the value.
                if (x < content_end) {
                    try frm.set(x, y, ' ', Style{ .bg = row_bg });
                    x += 1;
                }
                if (x < content_end) {
                    try frm.set(x, y, ' ', Style{ .bg = row_bg });
                    x += 1;
                }
                // The value of the setting.
                if (x < content_end) {
                    const value_fit = clipCols(row_data.value, content_end - x);
                    _ = try frm.write(x, y, value_fit, Style{
                        .fg = if (is_sel) sel_st.fg else item_st.fg,
                        .bg = row_bg,
                        .bold = is_sel,
                    });
                }
            } else {
                const item = items[idx];
                const is_model = self.kind == .model;
                const label = if (is_model) shortLabel(item) else item;
                if (is_model) {
                    // UXJ-15: the session's model is marked with `●` in the
                    // accent role, the provider carries its own colour, and
                    // the model's facts follow as dim badges in one column.
                    const theme = theme_mod.get();
                    const is_current = self.isCurrent(item);
                    const content_end = x0 + box_w - 2;
                    const marker: u21 = if (is_current) 0x25CF else ' ';
                    const marker_st = Style{
                        .fg = if (is_current) theme.accent else row_st.fg,
                        .bg = row_bg,
                        .bold = is_sel,
                    };
                    if (x < content_end) {
                        try frm.set(x, y, marker, marker_st);
                        x += 1;
                    }
                    if (x < content_end) {
                        try frm.set(x, y, ' ', Style{ .bg = row_bg });
                        x += 1;
                    }
                    const fact: ?*const ModelFact = if (self.model_facts) |facts|
                        (if (idx < facts.len) &facts[idx] else null)
                    else
                        null;
                    const name_cols = if (model_badge_at) |at| at -| 2 -| x else content_end -| x;
                    const provider = if (fact) |f| f.provider else providerOf(label);
                    try writeModelLabel(frm, &x, y, label, provider, name_cols, content_end, row_st, row_bg, is_sel);
                    if (model_badge_at) |at| {
                        while (x < at) : (x += 1) try frm.set(x, y, ' ', Style{ .bg = row_bg });
                        if (fact) |f| {
                            var badge_buf: [max_badges]u8 = undefined;
                            const badges = modelBadges(f.*, &badge_buf);
                            if (badges.len > 0) {
                                try writeClipped(frm, &x, content_end, y, badges, Style{ .fg = theme.dim, .bg = row_bg });
                            }
                        }
                    }
                } else if (self.kind == .voice) {
                    // A registry filename may use decomposed accents. Keep each
                    // mark with its base and away from the selection marker.
                    const fit = clipCols(label, (x0 + box_w - 2) -| x);
                    if (fit.len != 0) x += try frm.writeFrom(x, x, y, fit, .{
                        .fg = row_st.fg,
                        .bg = row_bg,
                        .bold = row_st.bold,
                    });
                } else {
                    var li: usize = 0;
                    while (li < label.len) {
                        if (x >= x0 + box_w - 2) break;
                        const n = std.unicode.utf8ByteSequenceLength(label[li]) catch break;
                        if (li + n > label.len) break;
                        const cp = std.unicode.utf8Decode(label[li .. li + n]) catch break;
                        const cw = wc.wcwidth(cp);
                        if (x + cw > x0 + box_w - 1) break;
                        try frm.set(x, y, cp, Style{
                            .fg = row_st.fg,
                            .bg = row_bg,
                            .bold = row_st.bold,
                        });
                        x += cw;
                        li += n;
                    }
                }
            }

            // Toggle indicator for the settings of native pz. The settings
            // list of pi has no toggle: it shows the value of the setting.
            if (self.kind == .settings and !is_settings) {
                if (self.getToggle(idx)) |on| {
                    // Right-align the indicator
                    const ind_x = x0 + box_w - 3;
                    if (ind_x > x) {
                        const ind_cp: u21 = if (on) 0x2713 else 0x2717; // ✓ or ✗
                        const ind_fg: Color = if (on) .{ .rgb = 0xa3be8c } else .{ .rgb = 0xbf616a };
                        try frm.set(ind_x, y, ind_cp, Style{ .fg = ind_fg, .bg = row_bg });
                    }
                }
            }

            try frm.set(x0 + box_w - 1, y, 0x2502, border_st); // │
        }

        var extra_y = y0 + 1 + search_rows + vis_n;
        if (pi_columns and self.session_selector and row_count == 0) {
            // pi's list says why it is empty; the named filter and the scope
            // each have their own sentence (`SessionList.render`).
            const empty_st = Style{ .fg = .{ .rgb = 0x969896 } };
            try writeBoxText(frm, x0, box_w, y0 + 1 + search_rows, 0, self.sessionEmptyMessage(), empty_st, border_st, bg);
        }
        if (is_settings) {
            const desc_style = Style{ .fg = .{ .rgb = 0x969896 } };
            // A search that matches nothing says so, the way pi's list does.
            if (settings_count == 0) {
                try writeBoxText(frm, x0, box_w, y0 + 1 + search_rows, 2, "No matching settings", desc_style, border_st, bg);
            }
            // The count of the rows, the way pi shows it when the list
            // scrolls.
            if (settings_count > settings_max_vis) {
                var buf: [32]u8 = undefined;
                const text = std.fmt.bufPrint(&buf, "  ({d}/{d})", .{ self.sel + 1, settings_count }) catch "  ";
                try writeBoxText(frm, x0, box_w, extra_y, 0, text, desc_style, border_st, bg);
                extra_y += 1;
            }
            // A blank line, the description of the selected setting, and a
            // blank line before the hint.
            extra_y += 1;
            if (self.settingRow(self.sel)) |chosen| {
                var lines: [max_desc_lines][]const u8 = undefined;
                const n = wrapText(chosen.description, desc_width, &lines);
                for (lines[0..n]) |line| {
                    try writeBoxText(frm, x0, box_w, extra_y, 2, line, desc_style, border_st, bg);
                    extra_y += 1;
                }
            }
            extra_y += 1;
        }
        if (has_hint or (self.session_selector and pi_columns)) {
            const hint_st = Style{ .fg = .{ .rgb = 0x969896 } };
            var pi_buf1: [96]u8 = undefined;
            var pi_buf2: [192]u8 = undefined;
            var lines: [2][]const u8 = undefined;
            var n_lines: usize = 0;
            if (self.session_selector and pi_columns) {
                const hints = self.sessionHints(&pi_buf1, &pi_buf2);
                lines[0] = hints.first;
                n_lines = 1;
                if (hints.second.len > 0) {
                    lines[1] = hints.second;
                    n_lines = 2;
                }
            } else {
                lines[0] = hint_text.?;
                n_lines = 1;
            }
            for (lines[0..n_lines]) |text| {
                try frm.set(x0, extra_y, 0x2502, border_st); // │
                var x = x0 + 1;
                while (x < x0 + box_w - 1) : (x += 1) {
                    try frm.set(x, extra_y, ' ', Style{ .bg = bg });
                }
                x = x0 + 2;
                var ti: usize = 0;
                while (ti < text.len) {
                    if (x >= x0 + box_w - 2) break;
                    const n = std.unicode.utf8ByteSequenceLength(text[ti]) catch break;
                    if (ti + n > text.len) break;
                    const cp = std.unicode.utf8Decode(text[ti .. ti + n]) catch break;
                    const cw = wc.wcwidth(cp);
                    if (x + cw > x0 + box_w - 1) break;
                    try frm.set(x, extra_y, cp, Style{
                        .fg = hint_st.fg,
                        .bg = bg,
                    });
                    x += cw;
                    ti += n;
                }
                try frm.set(x0 + box_w - 1, extra_y, 0x2502, border_st); // │
                extra_y += 1;
            }
        }

        if (has_input) {
            const inp_bg: Color = .{ .rgb = 0x222426 };
            const label_st = Style{ .fg = .{ .rgb = 0x81a1c1 }, .bold = true };
            const text_st = Style{ .fg = .{ .rgb = 0xc5c8c6 } };

            try frm.set(x0, extra_y, 0x2502, border_st); // │
            var x = x0 + 1;
            while (x < x0 + box_w - 1) : (x += 1) {
                try frm.set(x, extra_y, ' ', Style{ .bg = inp_bg });
            }
            x = x0 + 2;

            const label = self.input_label.?;
            var li: usize = 0;
            while (li < label.len) {
                if (x >= x0 + box_w - 2) break;
                const n = std.unicode.utf8ByteSequenceLength(label[li]) catch break;
                if (li + n > label.len) break;
                const cp = std.unicode.utf8Decode(label[li .. li + n]) catch break;
                const cw = wc.wcwidth(cp);
                if (x + cw > x0 + box_w - 1) break;
                try frm.set(x, extra_y, cp, Style{ .fg = label_st.fg, .bg = inp_bg, .bold = true });
                x += cw;
                li += n;
            }
            if (x < x0 + box_w - 2) {
                try frm.set(x, extra_y, ':', Style{ .fg = label_st.fg, .bg = inp_bg, .bold = true });
                x += 1;
            }
            if (x < x0 + box_w - 2) {
                try frm.set(x, extra_y, ' ', Style{ .bg = inp_bg });
                x += 1;
            }

            const text = self.input_text.?;
            var ti: usize = 0;
            while (ti < text.len) {
                if (x >= x0 + box_w - 2) break;
                const n = std.unicode.utf8ByteSequenceLength(text[ti]) catch break;
                if (ti + n > text.len) break;
                const cp = std.unicode.utf8Decode(text[ti .. ti + n]) catch break;
                const cw = wc.wcwidth(cp);
                if (x + cw > x0 + box_w - 1) break;
                try frm.set(x, extra_y, cp, Style{
                    .fg = text_st.fg,
                    .bg = inp_bg,
                });
                x += cw;
                ti += n;
            }
            if (self.input_cursor and x < x0 + box_w - 2) {
                try frm.set(x, extra_y, 0x2588, Style{ .fg = .{ .rgb = 0x81a1c1 }, .bg = inp_bg });
            }
            try frm.set(x0 + box_w - 1, extra_y, 0x2502, border_st); // │
            extra_y += 1;
        }

        // Bottom border: └──────┘
        const yb = y0 + box_h - 1;
        try frm.set(x0, yb, 0x2514, border_st); // └
        {
            var x = x0 + 1;
            while (x < x0 + box_w - 1) : (x += 1) {
                try frm.set(x, yb, 0x2500, border_st);
            }
        }
        try frm.set(x0 + box_w - 1, yb, 0x2518, border_st); // ┘
    }
};

/// pi's `shortenPath`: a path that starts with the home directory keeps only
/// the `~` and the rest (`session-selector.js`:
/// `if (path.startsWith(home)) { return `~${path.slice(home.length)}`; }`).
/// A path outside the home, and every path when there is no home, is pi's
/// `path` as it is.
fn shortenPath(buf: []u8, path: []const u8, home: []const u8) []const u8 {
    if (path.len == 0) return path;
    if (home.len == 0) return path;
    if (!std.mem.startsWith(u8, path, home)) return path;
    return std.fmt.bufPrint(buf, "~{s}", .{path[home.len..]}) catch path;
}

/// The width of pi's right column of the session list: the message count
/// and the age, with the session's path (`ctrl+p`) or, in the `All` scope,
/// its folder in front of them.
fn sessionRightWidth(row: Overlay.SessionRow, show_path: bool, show_cwd: bool, home: []const u8) usize {
    var buf: [32]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "{d} {s}", .{ row.msgs, row.time }) catch return 4;
    var w = wc.strwidth(text);
    var short_buf: [1056]u8 = undefined;
    if (show_path and row.path.len > 0) w += wc.strwidth(shortenPath(&short_buf, row.path, home)) + 1;
    if (show_cwd and row.cwd.len > 0) w += wc.strwidth(shortenPath(&short_buf, row.cwd, home)) + 1;
    return w;
}

/// pi's `buildTreePrefix(node)` of the session list: one `│  ` or `   ` per
/// ancestor (`ancestorContinues`), then `└─ ` for a last child and `├─ `
/// otherwise; nothing at depth 0 (`session-selector.js`).
fn sessionTreePrefix(buf: []u8, row: Overlay.SessionRow) []const u8 {
    if (row.depth == 0) return "";
    var w = std.Io.Writer.fixed(buf);
    var i: usize = 0;
    while (i < row.depth) : (i += 1) {
        const continues = i < 64 and (row.ancestor_continues >> @intCast(i)) & 1 == 1;
        w.writeAll(if (continues) "\u{2502}  " else "   ") catch return "";
    }
    w.writeAll(if (row.last) "\u{2514}\u{2500} " else "\u{251C}\u{2500} ") catch return "";
    return w.buffered();
}

/// pi's right column of one row: `[path ] [cwd ]N age`
/// (`session-selector.js` `SessionList.render`).
fn sessionRightText(buf: []u8, row: Overlay.SessionRow, show_path: bool, show_cwd: bool, home: []const u8) []const u8 {
    var w = std.Io.Writer.fixed(buf);
    var short_buf: [1056]u8 = undefined;
    if (show_path and row.path.len > 0) w.print("{s} ", .{shortenPath(&short_buf, row.path, home)}) catch return "";
    if (show_cwd and row.cwd.len > 0) w.print("{s} ", .{shortenPath(&short_buf, row.cwd, home)}) catch return "";
    w.print("{d} {s}", .{ row.msgs, row.time }) catch return "";
    return w.buffered();
}

/// One token of pi's session search: a plain word (fuzzy) or a `"phrase"`
/// (an exact substring of the whitespace-normalised text).
const SearchToken = struct {
    value: []const u8,
    phrase: bool = false,
};

/// pi's `parseSearchQuery` (`session-selector-search.js`): `re:<pattern>` is
/// a regex, `"phrase"` is an exact phrase, and a plain word is a fuzzy match.
/// Unbalanced quotes fall back to plain whitespace tokens.
const ParsedSearch = struct {
    tokens: [16]SearchToken = @splat(.{ .value = "" }),
    n: usize = 0,
    /// The pattern of `re:` mode, when the query is a regex.
    pattern: ?[]const u8 = null,
    /// `re:` with an empty pattern or a pattern that does not compile: pi
    /// keeps nothing (`filterAndSortSessions`: `if (parsed.error) return []`).
    bad: bool = false,
};

fn parseSearchQuery(query: []const u8) ParsedSearch {
    var out = ParsedSearch{};
    const trimmed = std.mem.trim(u8, query, " \t\r\n");
    if (trimmed.len == 0) return out;
    if (std.mem.startsWith(u8, trimmed, "re:")) {
        const pattern = std.mem.trim(u8, trimmed[3..], " \t\r\n");
        if (pattern.len == 0) {
            out.bad = true;
            return out;
        }
        out.pattern = pattern;
        return out;
    }
    var i: usize = 0;
    var start: usize = 0;
    var in_quote = false;
    while (i < trimmed.len) : (i += 1) {
        const ch = trimmed[i];
        if (ch == '"') {
            pushSearchToken(&out, std.mem.trim(u8, trimmed[start..i], " \t"), in_quote);
            in_quote = !in_quote;
            start = i + 1;
            continue;
        }
        if (!in_quote and (ch == ' ' or ch == '\t')) {
            pushSearchToken(&out, std.mem.trim(u8, trimmed[start..i], " \t"), false);
            start = i + 1;
        }
    }
    if (in_quote) {
        // pi: "If quotes were unbalanced, fall back to plain whitespace
        // tokenization", every token fuzzy.
        out.n = 0;
        var it = std.mem.tokenizeAny(u8, trimmed, " \t");
        while (it.next()) |tok| pushSearchToken(&out, tok, false);
        return out;
    }
    pushSearchToken(&out, std.mem.trim(u8, trimmed[start..], " \t"), false);
    return out;
}

fn pushSearchToken(out: *ParsedSearch, value: []const u8, phrase: bool) void {
    if (value.len == 0 or out.n >= out.tokens.len) return;
    out.tokens[out.n] = .{ .value = value, .phrase = phrase };
    out.n += 1;
}

/// pi's search text of a session: `${id} ${name ?? ""} ${allMessagesText}
/// ${cwd}` (`getSessionSearchText`). pz keeps the id, the row's title — the
/// name or the first message — and the session's folder.
/// The score of a row for pi's search, or null when the row does not match.
///
/// pi's `matchSession`: in `re:` mode the regex must match the search text; in
/// token mode every token must match — a phrase as a substring of the
/// whitespace-normalised text, a word by fuzzy match — and the score is their
/// sum (`filterAndSortSessions` sorts the matches by it).
fn sessionSearchScore(query: []const u8, row: Overlay.SessionRow) ?i32 {
    const parsed = parseSearchQuery(query);
    if (parsed.bad) return null;
    if (parsed.tokens.len == 0 and parsed.pattern == null) return 0;

    var text_buf: [max_search_text]u8 = undefined;
    const text = sessionSearchText(&text_buf, row);

    if (parsed.pattern) |pattern| {
        // pi compiles the pattern with the `i` flag (`new RegExp(pattern,
        // "i")`); the caller's matcher has no flags, so the folded copies of
        // the pattern and of the text are matched as well.
        if (search_regex.isMatch(pattern, text)) return 0;
        var lower_patt_buf: [256]u8 = undefined;
        var lower_text_buf: [max_search_text]u8 = undefined;
        const lower_patt = normalizeWhitespaceLower(&lower_patt_buf, pattern);
        const lower_text = normalizeWhitespaceLower(&lower_text_buf, text);
        if (search_regex.isMatch(lower_patt, lower_text)) return 0;
        return null;
    }

    var normal_buf: [max_search_text]u8 = undefined;
    var normalised: ?[]const u8 = null;
    var total: i32 = 0;
    for (parsed.tokens[0..parsed.n]) |token| {
        if (token.phrase) {
            if (normalised == null) normalised = normalizeWhitespaceLower(&normal_buf, text);
            var phrase_buf: [256]u8 = undefined;
            const phrase = normalizeWhitespaceLower(&phrase_buf, token.value);
            if (phrase.len == 0) continue;
            if (std.mem.indexOf(u8, normalised.?, phrase) == null) return null;
            continue;
        }
        total += fuzzy.score(token.value, text) orelse return null;
    }
    return total;
}

/// The rows pi's rename panel takes in the editor's slot: a rule, a blank,
/// the title, a blank, the input, a blank, the hint, a blank and a rule
/// (`enterRenameMode`).
pub const slot_rename_rows: usize = 9;

/// The most bytes of a session's message text its search reads: the scan of
/// a session row stays bounded, the way the row's own scan is.
pub const max_search_messages: usize = 4096;

/// The bytes of pi's search text of a session: the id, the name, the message
/// text and the folder.
const max_search_text: usize = max_search_messages + 1536;

/// pi's search text of a session: `${id} ${name ?? ""} ${allMessagesText}
/// ${cwd}` (`session-selector-search.js` `getSessionSearchText`). The name is
/// pi's `session.name`, empty for an unnamed session, and the text of every
/// message of the session follows it (`SessionManager`'s
/// `allMessagesText`).
fn sessionSearchText(buf: []u8, row: Overlay.SessionRow) []const u8 {
    // A row built without pi's message text (the document fallback of a
    // session the replay refuses) still searches its title.
    const body = if (row.messages.len > 0) row.messages else row.title;
    var w = std.Io.Writer.fixed(buf);
    w.print("{s} {s} {s} {s}", .{
        row.sid,
        if (row.named) row.title else "",
        body,
        row.cwd,
    }) catch return row.title;
    return w.buffered();
}

/// pi's `normalizeWhitespaceLower`: lower case, whitespace collapsed to one
/// space, trimmed.
fn normalizeWhitespaceLower(out: []u8, text: []const u8) []const u8 {
    var n: usize = 0;
    var pending_space = false;
    for (text) |ch| {
        const lower: u8 = if (ch >= 'A' and ch <= 'Z') ch + 32 else ch;
        if (lower == ' ' or lower == '\t' or lower == '\n' or lower == '\r') {
            if (n > 0) pending_space = true;
            continue;
        }
        if (pending_space and n < out.len) {
            out[n] = ' ';
            n += 1;
            pending_space = false;
        }
        if (n >= out.len) break;
        out[n] = lower;
        n += 1;
    }
    return out[0..n];
}

/// Extract short display name from full model ID.
/// "claude-opus-4-6-20250219" → "claude-opus-4-6"
fn shortLabel(model: []const u8) []const u8 {
    // Strip date suffix (-YYYYMMDD)
    if (model.len >= 9 and model[model.len - 9] == '-') {
        const suffix = model[model.len - 8 ..];
        // Check all digits
        for (suffix) |c| {
            if (c < '0' or c > '9') return model;
        }
        return model[0 .. model.len - 9];
    }
    return model;
}

fn clipCols(text: []const u8, cols: usize) []const u8 {
    return frame_mod.clipCols(text, cols) catch text[0..0];
}

// ── UXJ-15: the model picker's richer rows ─────────────────────────────────

/// The room a model row's id keeps before the badges are dropped altogether.
const min_model_name_cols: usize = 10;

/// The buffer one row's badges are written into.
const max_badges: usize = 48;

/// The provider of a `provider/id` ref, or empty for a bare id.
fn providerOf(ref: []const u8) []const u8 {
    const slash = std.mem.indexOfScalar(u8, ref, '/') orelse return "";
    return ref[0..slash];
}

/// A stable colour for a provider name: the name hashed onto a small set of
/// the theme's own roles, so one provider always draws in one colour, two
/// providers rarely share one, and a colour-less terminal still reads the row.
fn providerColor(name: []const u8) Color {
    const t = theme_mod.get();
    const roles = [4]Color{ t.accent, t.success, t.warn, t.md_link };
    var h: u32 = 0;
    for (name) |c| h = h *% 31 +% c;
    return roles[h % roles.len];
}

/// The badges of one model row, in the order they are drawn: `think` when the
/// model reasons, `img` when its input takes images, and its context window as
/// `200k`/`1M`. Empty when the model states none of them.
fn modelBadges(fact: ModelFact, buf: *[max_badges]u8) []const u8 {
    var n: usize = 0;
    if (fact.reasoning) n = appendBadge(buf, n, "think");
    if (fact.images) n = appendBadge(buf, n, "img");
    if (fact.context_window > 0) {
        var window_buf: [8]u8 = undefined;
        n = appendBadge(buf, n, contextBadge(&window_buf, fact.context_window));
    }
    return buf[0..n];
}

fn appendBadge(buf: *[max_badges]u8, used: usize, text: []const u8) usize {
    if (text.len == 0) return used;
    const extra = text.len + @as(usize, if (used > 0) 1 else 0);
    if (used + extra > buf.len) return used;
    var at = used;
    if (at > 0) {
        buf[at] = ' ';
        at += 1;
    }
    @memcpy(buf[at..][0..text.len], text);
    return at + text.len;
}

/// A context window as the picker shows it: `200k`, `32k`, `1M`.
fn contextBadge(buf: *[8]u8, window: u32) []const u8 {
    if (window == 0) return "";
    if (window >= 1_000_000) {
        const whole = window / 1_000_000;
        const tenths = (window % 1_000_000) / 100_000;
        if (tenths == 0) return std.fmt.bufPrint(buf, "{d}M", .{whole}) catch "";
        return std.fmt.bufPrint(buf, "{d}.{d}M", .{ whole, tenths }) catch "";
    }
    if (window >= 1_000) {
        const whole = window / 1_000;
        const tenths = (window % 1_000) / 100;
        if (tenths == 0) return std.fmt.bufPrint(buf, "{d}k", .{whole}) catch "";
        return std.fmt.bufPrint(buf, "{d}.{d}k", .{ whole, tenths }) catch "";
    }
    return std.fmt.bufPrint(buf, "{d}", .{window}) catch "";
}

/// Draw a model row's `provider/id` in `cols` columns: the provider in its
/// provider colour, the `id` in the row's own. An id too long for the room is
/// cut with `…`, so the badges that follow it keep their column.
fn writeModelLabel(
    frm: *Frame,
    x: *usize,
    y: usize,
    label: []const u8,
    provider: []const u8,
    cols: usize,
    end: usize,
    row_st: Style,
    row_bg: Color,
    is_sel: bool,
) !void {
    if (cols == 0 or x.* >= end) return;
    const budget = @min(cols, end - x.*);
    // The provider half is the label's own prefix plus its separator.
    var prov_end: usize = 0;
    if (provider.len > 0 and label.len > provider.len and
        std.mem.startsWith(u8, label, provider) and label[provider.len] == '/')
    {
        prov_end = provider.len;
    }
    const total = wc.strwidth(label);
    const cut = total > budget;
    const room = if (cut) budget -| 1 else budget;
    const prov_st = Style{ .fg = providerColor(provider), .bg = row_bg, .bold = is_sel };
    const id_st = Style{ .fg = row_st.fg, .bg = row_bg, .bold = row_st.bold };

    var i: usize = 0;
    var col: usize = 0;
    while (i < label.len) {
        const n = std.unicode.utf8ByteSequenceLength(label[i]) catch break;
        if (i + n > label.len) break;
        const cp = std.unicode.utf8Decode(label[i .. i + n]) catch break;
        const cw = wc.wcwidth(cp);
        if (cw == 0) {
            i += n;
            continue;
        }
        if (col + cw > room) break;
        try frm.set(x.* + col, y, cp, if (i < prov_end) prov_st else id_st);
        col += cw;
        i += n;
    }
    if (cut and col + 1 <= budget) {
        try frm.set(x.* + col, y, 0x2026, id_st); // …
        col += 1;
    }
    x.* += col;
}

/// Write a line of text inside the box: the border, the background, and the
/// text after the indent.
fn writeBoxText(
    frm: *Frame,
    x0: usize,
    box_w: usize,
    y: usize,
    indent: usize,
    text: []const u8,
    st: Style,
    border_st: Style,
    bg: Color,
) !void {
    try frm.set(x0, y, 0x2502, border_st); // │
    var x = x0 + 1;
    while (x < x0 + box_w - 1) : (x += 1) {
        try frm.set(x, y, ' ', Style{ .bg = bg });
    }
    x = x0 + 1 + indent;
    const end = x0 + box_w - 1;
    var ti: usize = 0;
    while (ti < text.len) {
        if (x >= end) break;
        const n = std.unicode.utf8ByteSequenceLength(text[ti]) catch break;
        if (ti + n > text.len) break;
        const cp = std.unicode.utf8Decode(text[ti .. ti + n]) catch break;
        const cw = wc.wcwidth(cp);
        if (x + cw > end) break;
        try frm.set(x, y, cp, st);
        x += cw;
        ti += n;
    }
    try frm.set(x0 + box_w - 1, y, 0x2502, border_st); // │
}

/// The width of pi's label column: the width of the longest label of the
/// list, at most 36 columns, the way pi pads the labels of its settings.
fn settingsLabelWidth(rows: []const SettingRow) usize {
    var max_label: usize = 0;
    for (rows) |row| {
        const w = wc.strwidth(row.label);
        if (w > max_label) max_label = w;
    }
    return @min(max_label, 36);
}

/// The number of lines the description of the selected setting takes, when
/// it is wrapped at the width.
fn settingsDescriptionLines(row: ?*const SettingRow, width: usize) usize {
    const r = row orelse return 0;
    if (r.description.len == 0) return 0;
    var lines: [max_desc_lines][]const u8 = undefined;
    return wrapText(r.description, width, &lines);
}

/// Wrap the text at the width, on word boundaries. The lines are slices of
/// the text.
fn wrapText(text: []const u8, width: usize, lines: *[max_desc_lines][]const u8) usize {
    if (width == 0 or text.len == 0) return 0;
    var count: usize = 0;
    var start: usize = 0;
    var end: usize = 0;
    var it = std.mem.tokenizeAny(u8, text, " ");
    while (it.next()) |word| {
        const word_start = @intFromPtr(word.ptr) - @intFromPtr(text.ptr);
        const word_end = word_start + word.len;
        if (end > start and wc.strwidth(text[start..word_end]) > width) {
            lines[count] = text[start..end];
            count += 1;
            if (count == max_desc_lines) return count;
            start = word_start;
        }
        end = word_end;
    }
    if (end > start and count < max_desc_lines) {
        lines[count] = text[start..end];
        count += 1;
    }
    return count;
}

/// The next value of a row, the way pi's settings list takes it: the value
/// after the current one, and the first one when the current value is not
/// one of the row's values.
pub fn nextSettingValue(row: *const SettingRow) []const u8 {
    var pos: ?usize = null;
    for (row.values, 0..) |value, i| {
        if (!std.mem.eql(u8, value, row.value)) continue;
        pos = i;
        break;
    }
    const i = pos orelse return row.values[0];
    return row.values[(i + 1) % row.values.len];
}

/// The score of a row for the search, or null when it does not match.
///
/// Every token of the search must match the label, the way pi's settings
/// search works (`pi-tui/dist/fuzzy.js`).
fn settingsScore(query: []const u8, label: []const u8) ?i32 {
    var total: i32 = 0;
    var any = false;
    var it = std.mem.tokenizeAny(u8, query, " \t/");
    while (it.next()) |token| {
        const score = fuzzy.score(token, label) orelse return null;
        total += score;
        any = true;
    }
    if (!any) return null;
    return total;
}

/// Paint every column of one row with `cp` in `st`.
fn fillRow(frm: *Frame, y: usize, cols: usize, cp: u21, st: Style) !void {
    var x: usize = 0;
    while (x < cols) : (x += 1) try frm.set(x, y, cp, st);
}

/// Write `text` at `x` (advanced past what was written), clipped to `cols`
/// columns: the pi-slot painter's rows start at column 0.
fn writeClipped(frm: *Frame, x: *usize, cols: usize, y: usize, text: []const u8, st: Style) !void {
    var ti: usize = 0;
    while (ti < text.len) {
        if (x.* >= cols) break;
        const n = std.unicode.utf8ByteSequenceLength(text[ti]) catch break;
        if (ti + n > text.len) break;
        const cp = std.unicode.utf8Decode(text[ti .. ti + n]) catch break;
        const cw = wc.wcwidth(cp);
        if (x.* + cw > cols) break;
        try frm.set(x.*, y, cp, st);
        x.* += cw;
        ti += n;
    }
}

/// The session row's right column: pi's message count and the age
/// (`${msgs} ${age}`).
fn writeRight(frm: *Frame, x: usize, cols: usize, y: usize, text: []const u8, st: Style) !void {
    if (cols == 0) return;
    const fit = clipCols(text, cols);
    const pad = cols - @min(cols, wc.strwidth(fit));
    _ = try frm.write(x + pad, y, fit, st);
}

fn writeEllipsis(frm: *Frame, x: usize, x_end: usize, y: usize, text: []const u8, st: Style) !void {
    if (x >= x_end) return;
    const cols = x_end - x;
    const fit = clipCols(text, cols);
    if (fit.len == text.len or cols <= 3) {
        if (cols <= 3 and fit.len < text.len) {
            var i: usize = 0;
            while (i < cols) : (i += 1) try frm.set(x + i, y, '.', st);
            return;
        }
        _ = try frm.write(x, y, fit, st);
        return;
    }

    const base = clipCols(text, cols - 3);
    var xpos = x;
    xpos += try frm.write(xpos, y, base, st);
    var i: usize = 0;
    while (i < 3 and xpos < x_end) : (i += 1) {
        try frm.set(xpos, y, '.', st);
        xpos += 1;
    }
}

const expectSnapText = @import("../../test/helpers.zig").expectSnapText;

fn rowAscii(frm: *const Frame, y: usize, out: []u8) ![]const u8 {
    var x: usize = 0;
    while (x < frm.w) : (x += 1) {
        const cp = (try frm.cell(x, y)).cp;
        out[x] = if (cp <= 0x7f) @intCast(cp) else '?';
    }
    return out[0..frm.w];
}

/// The text of the frame, row by row.
///
/// The segments of a row split it at the spaces, so a phrase that spans two
/// words is not one segment. The text of the frame keeps the words where
/// they are.
fn frameTextAlloc(alloc: std.mem.Allocator, frm: *const Frame) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var buf: [1024]u8 = undefined;
    var y: usize = 0;
    while (y < frm.h) : (y += 1) {
        if (y > 0) try out.append(alloc, '\n');
        const row = try rowAscii(frm, y, buf[0..frm.w]);
        try out.appendSlice(alloc, row);
    }
    return out.toOwnedSlice(alloc);
}

fn rowSegmentsAlloc(alloc: std.mem.Allocator, row: []const u8) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);

    var x: usize = 0;
    var first = true;
    while (x < row.len) {
        if (row[x] == ' ') {
            x += 1;
            continue;
        }
        if (!first) try out.appendSlice(alloc, " | ");
        first = false;
        try out.print(alloc, "@{d}:", .{x});
        const start = x;
        while (x < row.len and row[x] != ' ') : (x += 1) {}
        try out.appendSlice(alloc, row[start..x]);
    }
    return out.toOwnedSlice(alloc);
}

fn trimmedBoxSegmentsAlloc(alloc: std.mem.Allocator, frm: *const Frame) ![]u8 {
    var x0: ?usize = null;
    var y0: ?usize = null;
    var x1: usize = 0;
    var y1: usize = 0;

    var y: usize = 0;
    while (y < frm.h) : (y += 1) {
        var x: usize = 0;
        while (x < frm.w) : (x += 1) {
            const cp = (try frm.cell(x, y)).cp;
            if (cp == ' ' or cp == Frame.wide_pad) continue;
            x0 = if (x0) |cur| @min(cur, x) else x;
            y0 = if (y0) |cur| @min(cur, y) else y;
            x1 = @max(x1, x);
            y1 = @max(y1, y);
        }
    }

    if (x0 == null or y0 == null) return try alloc.dupe(u8, "");

    const buf = try alloc.alloc(u8, frm.w);
    defer alloc.free(buf);
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);

    y = y0.?;
    while (y <= y1) : (y += 1) {
        if (y > y0.?) try out.append(alloc, '\n');
        const row = try rowAscii(frm, y, buf);
        const segs = try rowSegmentsAlloc(alloc, row[x0.? .. x1 + 1]);
        defer alloc.free(segs);
        try out.print(alloc, "row{d} {s}", .{ y - y0.?, segs });
    }
    return out.toOwnedSlice(alloc);
}

test {
    _ = @import("ohsnap");
}

test "overlay renders centered box" {
    const items = [_][]const u8{ "model-a", "model-b", "model-c" };
    var ov = Overlay.init(&items, 1);
    // The model kind reserves pi's current-model marker column; this test
    // pins the box geometry, which the marker test covers for model rows.
    ov.kind = .settings;

    var frm = try Frame.init(std.testing.allocator, 30, 10);
    defer frm.deinit(std.testing.allocator);

    try ov.render(&frm);

    const x0 = (30 - (11 + 4)) / 2; // max_w=12("Select Model"), box_w=16
    const y0 = (10 - 5) / 2; // box_h = 3 items + 2 = 5
    var r0: [30]u8 = undefined;
    var r1: [30]u8 = undefined;
    var r2: [30]u8 = undefined;
    var r3: [30]u8 = undefined;
    var r4: [30]u8 = undefined;
    const actual = try std.fmt.allocPrint(std.testing.allocator, "{s}\n{s}\n{s}\n{s}\n{s}", .{
        (try rowAscii(&frm, y0 + 0, r0[0..]))[x0 .. x0 + 15],
        (try rowAscii(&frm, y0 + 1, r1[0..]))[x0 .. x0 + 15],
        (try rowAscii(&frm, y0 + 2, r2[0..]))[x0 .. x0 + 15],
        (try rowAscii(&frm, y0 + 3, r3[0..]))[x0 .. x0 + 15],
        (try rowAscii(&frm, y0 + 4, r4[0..]))[x0 .. x0 + 15],
    });
    defer std.testing.allocator.free(actual);
    try expectSnapText(
        @src(),
        "??Select Model?\n" ++
            "?   model-a    \n" ++
            "? > model-b    \n" ++
            "?   model-c    \n" ++
            "???????????????",
        actual,
    );
}

test "the model picker marks the current model with a bullet" {
    const items = [_][]const u8{ "stub/stub-2", "stub/stub-1" };
    var ov = Overlay.init(&items, 0);
    // The session spells the model as the bare id; the list holds provider/id.
    ov.current = "stub-1";

    var frm = try Frame.init(std.testing.allocator, 40, 10);
    defer frm.deinit(std.testing.allocator);
    try ov.render(&frm);

    var marks: usize = 0;
    var pos: ?struct { x: usize, y: usize } = null;
    var y: usize = 0;
    while (y < frm.h) : (y += 1) {
        var x: usize = 0;
        while (x < frm.w) : (x += 1) {
            if ((try frm.cell(x, y)).cp != 0x25CF) continue;
            marks += 1;
            pos = .{ .x = x, .y = y };
        }
    }
    // The picker marks exactly the current row (`●`), and names it right after.
    try std.testing.expectEqual(@as(usize, 1), marks);
    const mark = pos orelse return error.TestUnexpectedResult;
    var text: [32]u8 = undefined;
    var n: usize = 0;
    var x = mark.x + 2;
    while (x < frm.w) : (x += 1) {
        const cp = (try frm.cell(x, mark.y)).cp;
        if (cp == ' ' or cp == Frame.wide_pad) break;
        n += std.unicode.utf8Encode(cp, text[n..]) catch break;
    }
    try std.testing.expectEqualStrings("stub/stub-1", text[0..n]);
}

test "overlay navigation wraps" {    const items = [_][]const u8{ "a", "b", "c" };
    var ov = Overlay.init(&items, 0);

    ov.up();
    const after_up = try std.fmt.allocPrint(std.testing.allocator, "sel={d} scroll={d}", .{ ov.sel, ov.scroll });
    defer std.testing.allocator.free(after_up);
    try expectSnapText(@src(), "sel=2 scroll=0", after_up);

    ov.down();
    const after_down = try std.fmt.allocPrint(std.testing.allocator, "sel={d} scroll={d}", .{ ov.sel, ov.scroll });
    defer std.testing.allocator.free(after_down);
    try expectSnapText(@src(), "sel=0 scroll=0", after_down);
}

test "overlay scrolls with many items" {
    // 25 items to ensure scrolling with max_vis=12
    const items = [_][]const u8{ "a", "b", "c", "d", "e", "f", "g", "h", "i", "j", "k", "l", "m", "n", "o", "p", "q", "r", "s", "t", "u", "v", "w", "x", "y" };
    var ov = Overlay.init(&items, 0);
    var i: usize = 0;
    while (i < Overlay.max_vis + 2) : (i += 1) ov.down();
    const after_down = try std.fmt.allocPrint(std.testing.allocator, "sel={d} scroll={d}", .{ ov.sel, ov.scroll });
    defer std.testing.allocator.free(after_down);
    try expectSnapText(@src(), "sel=14 scroll=3", after_down);
    while (i > 0) : (i -= 1) ov.up();
    const after_up = try std.fmt.allocPrint(std.testing.allocator, "sel={d} scroll={d}", .{ ov.sel, ov.scroll });
    defer std.testing.allocator.free(after_up);
    try expectSnapText(@src(), "sel=0 scroll=0", after_up);
}

test "overlay session kind renders without shortLabel" {
    const rows = try std.testing.allocator.alloc(Overlay.SessionRow, 2);
    defer {
        for (rows) |row| {
            std.testing.allocator.free(row.sid);
            std.testing.allocator.free(row.title);
            std.testing.allocator.free(row.time);
            std.testing.allocator.free(row.tokens);
        }
        std.testing.allocator.free(rows);
    }
    rows[0] = .{
        .sid = try std.testing.allocator.dupe(u8, "sess-abc-123"),
        .title = try std.testing.allocator.dupe(u8, "sess-abc-123"),
        .time = try std.testing.allocator.dupe(u8, "2h"),
        .tokens = try std.testing.allocator.dupe(u8, "10 tok"),
    };
    rows[1] = .{
        .sid = try std.testing.allocator.dupe(u8, "sess-def-456"),
        .title = try std.testing.allocator.dupe(u8, "sess-def-456"),
        .time = try std.testing.allocator.dupe(u8, "5m"),
        .tokens = try std.testing.allocator.dupe(u8, "2 tok"),
    };
    var ov = Overlay.initSession(rows, "Resume Session");

    var frm = try Frame.init(std.testing.allocator, 40, 10);
    defer frm.deinit(std.testing.allocator);
    try ov.render(&frm);
    const actual = try trimmedBoxSegmentsAlloc(std.testing.allocator, &frm);
    defer std.testing.allocator.free(actual);
    // The title of a session is shown as it is: the model label shortening
    // does not touch it.
    try std.testing.expect(std.mem.indexOf(u8, actual, "sess-abc-123") != null);
    try std.testing.expect(std.mem.indexOf(u8, actual, "sess-def-456") != null);
    // Pi's columns: the name on the left, the message count and the age on
    // the right.
    try std.testing.expect(std.mem.indexOf(u8, actual, "@20:0 | @22:2h") != null);
    try std.testing.expect(std.mem.indexOf(u8, actual, "@20:0 | @22:5m") != null);
    // The search line of pi is above the rows.
    try std.testing.expect(std.mem.indexOf(u8, actual, ">") != null);
    try expectSnapText(@src(), "sess-abc-123", ov.selected().?);
}

test "settings overlay toggle and render" {
    const labels = [_][]const u8{ "Show tools", "Show thinking", "Auto-compact" };
    var toggles = [_]bool{ true, true, false };
    var ov = Overlay{
        .items = &labels,
        .title = "Settings",
        .kind = .settings,
        .toggles = &toggles,
    };

    // Toggle first item
    ov.toggle();
    const toggles_snap = try std.fmt.allocPrint(std.testing.allocator, "0={any}\n1={any}", .{
        ov.getToggle(0).?,
        ov.getToggle(1).?,
    });
    defer std.testing.allocator.free(toggles_snap);
    try expectSnapText(@src(), "0=false\n1=true", toggles_snap);

    // Render without crash
    var frm = try Frame.init(std.testing.allocator, 40, 10);
    defer frm.deinit(std.testing.allocator);
    try ov.render(&frm);
    const full = try trimmedBoxSegmentsAlloc(std.testing.allocator, &frm);
    defer std.testing.allocator.free(full);
    var it = std.mem.splitScalar(u8, full, '\n');
    _ = it.next().?;
    const row1 = it.next().?;
    const row2 = it.next().?;
    const row3 = it.next().?;
    const actual = try std.fmt.allocPrint(std.testing.allocator, "{s}\n{s}\n{s}", .{ row1, row2, row3 });
    defer std.testing.allocator.free(actual);
    try expectSnapText(
        @src(),
        "row1 @0:? | @2:> | @4:Show | @9:tools | @18:? | @20:?\nrow2 @0:? | @4:Show | @9:thinking | @18:? | @20:?\nrow3 @0:? | @4:Auto-compact | @18:? | @20:?",
        actual,
    );
}

test "shortLabel strips date suffix" {
    const got = try std.mem.join(std.testing.allocator, "\n", &.{
        shortLabel("claude-opus-4-6-20250219"),
        shortLabel("my-model"),
        shortLabel("model-with-abc"),
    });
    defer std.testing.allocator.free(got);
    try expectSnapText(@src(), "claude-opus-4-6\nmy-model\nmodel-with-abc", got);
}

test "session-undo: narrow deep branch rows retain borders and selected marker" {
    const alloc = std.testing.allocator;
    const branch_rows = try alloc.alloc(Overlay.SessionRow, 1);
    branch_rows[0] = .{
        .sid = try alloc.dupe(u8, "entry"),
        .title = try alloc.dupe(u8, "retained prompt"),
        .time = try alloc.dupe(u8, "2026-10-20T00:00:00.000Z"),
        .tokens = try alloc.dupe(u8, "active"),
        .depth = 255,
    };
    var ov = Overlay.initSession(branch_rows, "Session branches");
    defer ov.deinit(alloc);
    ov.kind = .branch;
    const widths = [_]usize{ 8, 12, 24, 30, 54 };
    for (widths) |width| {
        var frm = try Frame.init(alloc, width, 5);
        defer frm.deinit(alloc);
        try ov.render(&frm);
        try std.testing.expectEqual(@as(u21, 0x2502), (try frm.cell(0, 2)).cp);
        try std.testing.expectEqual(@as(u21, '>'), (try frm.cell(2, 2)).cp);
        try std.testing.expectEqual(@as(u21, 0x2502), (try frm.cell(width - 1, 2)).cp);
    }
}

test "UX12: the session picker searches the sessions as you type" {
    const alloc = std.testing.allocator;
    const rows = try alloc.alloc(Overlay.SessionRow, 3);
    defer {
        for (rows) |row| {
            alloc.free(row.sid);
            alloc.free(row.title);
            alloc.free(row.time);
            alloc.free(row.tokens);
        }
        alloc.free(rows);
    }
    rows[0] = .{
        .sid = try alloc.dupe(u8, "sess-1"),
        .title = try alloc.dupe(u8, "first session message"),
        .time = try alloc.dupe(u8, "now"),
        .tokens = try alloc.dupe(u8, "10 tok"),
    };
    rows[1] = .{
        .sid = try alloc.dupe(u8, "sess-2"),
        .title = try alloc.dupe(u8, "second session message"),
        .time = try alloc.dupe(u8, "now"),
        .tokens = try alloc.dupe(u8, "10 tok"),
    };
    rows[2] = .{
        .sid = try alloc.dupe(u8, "sess-3"),
        .title = try alloc.dupe(u8, "a named session"),
        .time = try alloc.dupe(u8, "now"),
        .tokens = try alloc.dupe(u8, "10 tok"),
    };
    var ov = Overlay.initSession(rows, "Sessions");
    defer {
        // The overlay owns the search text and the filtered list; the rows
        // are freed above.
        alloc.free(ov.search);
        if (ov.visible) |v| alloc.free(v);
    }

    // Without a search every session is shown.
    try ov.sessionFilter(alloc);
    try std.testing.expectEqual(@as(usize, 3), ov.visibleCount());

    // The search keeps the sessions whose first message matches.
    try ov.sessionSearchAppend(alloc, "second");
    try std.testing.expectEqual(@as(usize, 1), ov.visibleCount());
    try std.testing.expectEqualStrings("sess-2", ov.selected().?);

    // The name of a session matches too.
    while (ov.search.len > 0) try ov.sessionSearchBackspace(alloc);
    try ov.sessionSearchAppend(alloc, "named");
    try std.testing.expectEqual(@as(usize, 1), ov.visibleCount());
    try std.testing.expectEqualStrings("sess-3", ov.selected().?);

    // A search that matches nothing leaves no session.
    while (ov.search.len > 0) try ov.sessionSearchBackspace(alloc);
    try ov.sessionSearchAppend(alloc, "nothing here");
    try std.testing.expectEqual(@as(usize, 0), ov.visibleCount());
    try std.testing.expect(ov.selected() == null);

    // The search text is what pi shows on its search line.
    try ov.sessionSearchBackspace(alloc);
    try std.testing.expectEqualStrings("nothing her", ov.search);
    // Backspace takes one character away at a time.
    while (ov.search.len > 0) try ov.sessionSearchBackspace(alloc);
    try std.testing.expectEqual(@as(usize, 3), ov.visibleCount());
}

test "UXR2-12 pi's resume selector draws its title and its scope line" {
    // pi's selector header (`session-selector.js` `SessionSelectorHeader
    // .render`): the title `Resume Session (Current Folder)`, then the scope
    // toggle `◉ Current Folder | ○ All`, the name filter `Name: All` and the
    // sort mode `Sort: Threaded`, the selected value of each in the accent
    // colour.
    const alloc = std.testing.allocator;
    const rows = try alloc.alloc(Overlay.SessionRow, 1);
    rows[0] = .{
        .sid = try alloc.dupe(u8, "2026-01-01T00-00-00-000Z_aaa"),
        .title = try alloc.dupe(u8, "first session message"),
        .time = try alloc.dupe(u8, "now"),
        .tokens = try alloc.dupe(u8, "0 tok"),
        .msgs = 3,
    };
    var ov = Overlay.initSession(rows, "Resume Session");
    defer ov.deinit(alloc);
    try ov.enablePiResume(alloc, "sess", null);

    var frm = try Frame.init(alloc, 120, 40);
    defer frm.deinit(alloc);
    try ov.render(&frm);

    var buf: [1024]u8 = undefined;
    var header_y: ?usize = null;
    var title_seen = false;
    var y: usize = 0;
    while (y < frm.h) : (y += 1) {
        const text = try rowAscii(&frm, y, buf[0..frm.w]);
        if (std.mem.indexOf(u8, text, "Resume Session (Current Folder)") != null) title_seen = true;
        if (std.mem.indexOf(u8, text, "Current Folder |") != null) header_y = y;
    }
    // The title of pi's selector.
    try std.testing.expect(title_seen);

    // pi's header line, word for word (`◉` and `○` are not ASCII, so the row
    // helper shows them as `?`).
    try std.testing.expect(header_y != null);
    const header = try rowAscii(&frm, header_y.?, buf[0..frm.w]);
    try std.testing.expect(std.mem.indexOf(u8, header, "? Current Folder | ? All  Name: All  Sort: Threaded") != null);

    // The selected scope is the accent one, the other and the literals are
    // muted.
    const t = theme_mod.get();
    const scope_x = std.mem.indexOf(u8, header, "Current Folder").?;
    try std.testing.expectEqual(t.accent, (try frm.cell(scope_x, header_y.?)).style.fg);

    // The other scope and the ` | ` separator are not in the accent colour.
    const all_x = std.mem.indexOf(u8, header, "All").?;
    try std.testing.expect(!frame_mod.Color.eql(t.accent, (try frm.cell(all_x, header_y.?)).style.fg));

    // Toggling the scope moves the accent marker and the title.
    ov.session_scope = .all;
    ov.session_named_only = true;
    ov.session_sort = .recent;
    frm.clear();
    try ov.render(&frm);
    var y2: usize = 0;
    var header2: ?usize = null;
    var title_all = false;
    while (y2 < frm.h) : (y2 += 1) {
        const text = try rowAscii(&frm, y2, buf[0..frm.w]);
        if (std.mem.indexOf(u8, text, "Resume Session (All)") != null) title_all = true;
        if (std.mem.indexOf(u8, text, "Current Folder |") != null) header2 = y2;
    }
    try std.testing.expect(title_all);
    const header_all = try rowAscii(&frm, header2.?, buf[0..frm.w]);
    try std.testing.expect(std.mem.indexOf(u8, header_all, "? Current Folder | ? All  Name: Named  Sort: Recent") != null);
}

test "UXR2-12 pi's resume selector shows pi's two hint lines" {
    // `SessionSelectorHeader.render` builds the hints from pi's keybindings:
    // `keyHint("tui.input.tab", "scope")` + `re:<pattern> regex · "phrase"
    // exact`, and `keyHint("app.session.toggleSort", "sort")`,
    // `toggleNamedFilter`, `delete`, `togglePath` and `rename` joined with
    // `" · "`. The confirm line takes their place while a delete is pending.
    const alloc = std.testing.allocator;
    const rows = try alloc.alloc(Overlay.SessionRow, 1);
    rows[0] = .{
        .sid = try alloc.dupe(u8, "2026-01-01T00-00-00-000Z_aaa"),
        .title = try alloc.dupe(u8, "first session message"),
        .time = try alloc.dupe(u8, "now"),
        .tokens = try alloc.dupe(u8, "0 tok"),
        .msgs = 3,
    };
    var ov = Overlay.initSession(rows, "Resume Session");
    defer ov.deinit(alloc);
    try ov.enablePiResume(alloc, "sess", null);

    var frm = try Frame.init(alloc, 120, 40);
    defer frm.deinit(alloc);
    try ov.render(&frm);
    const text = try frameTextAlloc(alloc, &frm);
    defer alloc.free(text);

    // pi's two hint lines, word for word (the row helper shows the `·`
    // separators as `?`).
    try std.testing.expect(std.mem.indexOf(u8, text, "tab scope ? re:<pattern> regex ? \"phrase\" exact") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "ctrl+s sort ? ctrl+n named ? ctrl+d delete ? ctrl+p path (off) ? ctrl+r rename") != null);

    // `ctrl+p` has been pressed: pi's hint says `path (on)`.
    ov.session_show_path = true;
    frm.clear();
    try ov.render(&frm);
    const shown = try frameTextAlloc(alloc, &frm);
    defer alloc.free(shown);
    try std.testing.expect(std.mem.indexOf(u8, shown, "ctrl+p path (on)") != null);

    // A delete that waits for its confirmation: pi replaces both hint lines.
    ov.session_confirm_delete = true;
    frm.clear();
    try ov.render(&frm);
    const confirm = try frameTextAlloc(alloc, &frm);
    defer alloc.free(confirm);
    try std.testing.expect(std.mem.indexOf(u8, confirm, "Delete session? enter confirm ? escape/ctrl+c cancel") != null);
    try std.testing.expect(std.mem.indexOf(u8, confirm, "ctrl+s sort") == null);
}

test "UXR2-12 the session search understands re:, \"phrase\" and plain words" {
    // `session-selector-search.js` `parseSearchQuery`: a query that starts
    // with `re:` is a regex over `getSessionSearchText` (`id name
    // allMessagesText cwd`, compiled with the `i` flag); a `"phrase"` is an
    // exact substring of the whitespace-normalised text; a plain word is a
    // fuzzy match; unbalanced quotes fall back to plain words.
    const alloc = std.testing.allocator;
    const rows = try alloc.alloc(Overlay.SessionRow, 3);
    rows[0] = .{
        .sid = try alloc.dupe(u8, "2026-01-01T00-00-00-000Z_aaa"),
        .title = try alloc.dupe(u8, "a named session"),
        .time = try alloc.dupe(u8, "now"),
        .tokens = try alloc.dupe(u8, "0 tok"),
        .cwd = try alloc.dupe(u8, "/work/alpha"),
        .named = true,
    };
    rows[1] = .{
        .sid = try alloc.dupe(u8, "2026-02-01T00-00-00-000Z_bbb"),
        .title = try alloc.dupe(u8, "second session message"),
        .time = try alloc.dupe(u8, "now"),
        .tokens = try alloc.dupe(u8, "0 tok"),
        .cwd = try alloc.dupe(u8, "/work/beta"),
    };
    rows[2] = .{
        .sid = try alloc.dupe(u8, "2026-03-01T00-00-00-000Z_ccc"),
        .title = try alloc.dupe(u8, "third one"),
        .time = try alloc.dupe(u8, "now"),
        .tokens = try alloc.dupe(u8, "0 tok"),
        .cwd = try alloc.dupe(u8, "/work/alpha"),
    };
    var ov = Overlay.initSession(rows, "Resume Session");
    defer ov.deinit(alloc);
    try ov.enablePiResume(alloc, "sess", null);

    // A regex over the search text: the id starts with `2026-01`.
    try ov.sessionSearchAppend(alloc, "re:^2026-01");
    try std.testing.expectEqual(@as(usize, 1), ov.visibleCount());
    try std.testing.expectEqualStrings("2026-01-01T00-00-00-000Z_aaa", ov.selected().?);

    // A regex over the folder the session was recorded in.
    while (ov.search.len > 0) try ov.sessionSearchBackspace(alloc);
    try ov.sessionSearchAppend(alloc, "re:alpha$");
    try std.testing.expectEqual(@as(usize, 2), ov.visibleCount());

    // A regex that does not compile matches nothing, as in pi (`if
    // (parsed.error) return []`).
    while (ov.search.len > 0) try ov.sessionSearchBackspace(alloc);
    try ov.sessionSearchAppend(alloc, "re:[unclosed");
    try std.testing.expectEqual(@as(usize, 0), ov.visibleCount());

    // A phrase is an exact substring, not a fuzzy match.
    while (ov.search.len > 0) try ov.sessionSearchBackspace(alloc);
    try ov.sessionSearchAppend(alloc, "\"named session\"");
    try std.testing.expectEqual(@as(usize, 1), ov.visibleCount());
    while (ov.search.len > 0) try ov.sessionSearchBackspace(alloc);
    try ov.sessionSearchAppend(alloc, "\"session named\"");
    try std.testing.expectEqual(@as(usize, 0), ov.visibleCount());

    // Two plain words: every one of them has to match, fuzzy.
    while (ov.search.len > 0) try ov.sessionSearchBackspace(alloc);
    try ov.sessionSearchAppend(alloc, "second message");
    try std.testing.expectEqual(@as(usize, 1), ov.visibleCount());

    // An unbalanced quote is not a phrase: pi falls back to plain words, and
    // the stray quote stays in the token, so nothing matches it.
    while (ov.search.len > 0) try ov.sessionSearchBackspace(alloc);
    try ov.sessionSearchAppend(alloc, "\"third");
    try std.testing.expectEqual(@as(usize, 0), ov.visibleCount());
}

test "UXR2-12p pi shortens a path under the home directory to ~" {
    // `session-selector.js`:
    //     function shortenPath(path) {
    //         const home = os.homedir();
    //         if (!path) return path;
    //         if (path.startsWith(home)) { return `~${path.slice(home.length)}`; }
    //         return path;
    //     }
    // and `SessionList.render` prints `shortenPath(session.cwd)` in the `All`
    // scope (`ctrl+p`: `shortenPath(session.path)`) in the row's right-hand
    // column. pz printed the paths whole.
    const alloc = std.testing.allocator;
    const row = Overlay.SessionRow{
        .sid = try alloc.dupe(u8, "2026-01-01T00-00-00-000Z_aaa"),
        .title = try alloc.dupe(u8, "first session message"),
        .time = try alloc.dupe(u8, "now"),
        .tokens = try alloc.dupe(u8, "0 tok"),
        .msgs = 3,
        .cwd = try alloc.dupe(u8, "/home/alice/work"),
        .path = try alloc.dupe(u8, "/home/alice/.pz/sessions/2026-01-01T00-00-00-000Z_aaa.jsonl"),
    };
    defer {
        alloc.free(row.sid);
        alloc.free(row.title);
        alloc.free(row.time);
        alloc.free(row.tokens);
        alloc.free(row.cwd);
        alloc.free(row.path);
    }

    // The home is handed in, so the test never reads the real one. The path
    // under it loses its first columns to pi's `~`; a path under another home
    // stays whole, as pi leaves it, and so does every path without a home.
    var buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings(
        "~/.pz/sessions/2026-01-01T00-00-00-000Z_aaa.jsonl ~/work 3 now",
        sessionRightText(&buf, row, true, true, "/home/alice"),
    );
    try std.testing.expectEqualStrings(
        "/home/alice/.pz/sessions/2026-01-01T00-00-00-000Z_aaa.jsonl /home/alice/work 3 now",
        sessionRightText(&buf, row, true, true, "/home/bob"),
    );
    try std.testing.expectEqualStrings(
        "/home/alice/.pz/sessions/2026-01-01T00-00-00-000Z_aaa.jsonl /home/alice/work 3 now",
        sessionRightText(&buf, row, true, true, ""),
    );

    // The selector's own row: the overlay shortens with the home it was given.
    const owned = try alloc.alloc(Overlay.SessionRow, 1);
    owned[0] = .{
        .sid = try alloc.dupe(u8, "2026-01-01T00-00-00-000Z_aaa"),
        .title = try alloc.dupe(u8, "first session message"),
        .time = try alloc.dupe(u8, "now"),
        .tokens = try alloc.dupe(u8, "0 tok"),
        .msgs = 3,
        .cwd = try alloc.dupe(u8, "/home/alice/work"),
        .path = try alloc.dupe(u8, "/home/alice/.pz/sessions/2026-01-01T00-00-00-000Z_aaa.jsonl"),
    };
    var ov = Overlay.initSession(owned, "Resume Session");
    ov.session_home = "/home/alice";
    ov.session_show_path = true;
    // pi's `All` scope prints the folder as well (`this.showCwd`).
    ov.session_scope = .all;
    defer ov.deinit(alloc);
    var frm = try Frame.init(alloc, 120, 40);
    defer frm.deinit(alloc);
    try ov.render(&frm);
    const text = try frameTextAlloc(alloc, &frm);
    defer alloc.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "~/.pz/sessions/2026-01-01T00-00-00-000Z_aaa.jsonl ~/work 3 now") != null);
}

test "UX12: the session picker shows pi's columns at 120 columns" {
    const alloc = std.testing.allocator;
    const rows = try alloc.alloc(Overlay.SessionRow, 1);
    defer {
        for (rows) |row| {
            alloc.free(row.sid);
            alloc.free(row.title);
            alloc.free(row.time);
            alloc.free(row.tokens);
        }
        alloc.free(rows);
    }
    rows[0] = .{
        .sid = try alloc.dupe(u8, "sess-abc-123"),
        .title = try alloc.dupe(u8, "first session message"),
        .time = try alloc.dupe(u8, "2h"),
        .tokens = try alloc.dupe(u8, "188 tok"),
        .msgs = 3,
    };
    var ov = Overlay.initSession(rows, "Sessions");
    defer {
        alloc.free(ov.search);
        if (ov.visible) |v| alloc.free(v);
    }
    // The search line of pi: "> " and the text that is typed.
    try ov.sessionSearchAppend(alloc, "session");

    var frm = try Frame.init(alloc, 120, 40);
    defer frm.deinit(alloc);
    try ov.render(&frm);

    var buf: [128]u8 = undefined;
    var row_y: ?usize = null;
    var search_y: ?usize = null;
    var y: usize = 0;
    while (y < frm.h) : (y += 1) {
        const text = try rowAscii(&frm, y, &buf);
        if (row_y == null and std.mem.indexOf(u8, text, "first session message") != null) row_y = y;
        if (search_y == null and std.mem.indexOf(u8, text, "> session") != null) search_y = y;
    }
    // The search line is there.
    try std.testing.expect(search_y != null);
    // The row shows the name or the first message on the left and the
    // message count and the age on the right.
    try std.testing.expect(row_y != null);
    const row_text = try rowAscii(&frm, row_y.?, &buf);
    try std.testing.expect(std.mem.indexOf(u8, row_text, "first session message") != null);
    try std.testing.expect(std.mem.indexOf(u8, row_text, "3 2h") != null);
    // The token count is not a column of pi's list.
    try std.testing.expect(std.mem.indexOf(u8, row_text, "tok") == null);
}

test "UX11: the settings list shows pi's rows, their values and the description" {
    const alloc = std.testing.allocator;
    // The overlay owns the rows and their values.
    const rows = try alloc.alloc(SettingRow, 3);
    rows[0] = .{
        .id = "autocompact",
        .label = "Auto-compact",
        .description = "Automatically compact context when it gets too large",
        .value = try alloc.dupe(u8, "true"),
        .values = &.{ "true", "false" },
    };
    rows[1] = .{
        .id = "block-images",
        .label = "Block images",
        .description = "Prevent images from being sent to LLM providers",
        .value = try alloc.dupe(u8, "(not supported in pz)"),
    };
    rows[2] = .{
        .id = "skill-commands",
        .label = "Skill commands",
        .description = "Register skills as /skill:name commands",
        .value = try alloc.dupe(u8, "false"),
        .values = &.{ "true", "false" },
    };
    var ov = Overlay.initSettings(rows, "Settings");
    defer ov.deinit(alloc);
    ov.hint = "Type to search · Enter/Space to change · Esc to cancel";

    var frm = try Frame.init(alloc, 120, 40);
    defer frm.deinit(alloc);
    try ov.render(&frm);
    const text = try frameTextAlloc(alloc, &frm);
    defer alloc.free(text);

    // The label of every setting, and the value of the setting.
    try std.testing.expect(std.mem.indexOf(u8, text, "Auto-compact") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Block images") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Skill commands") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "true") != null);
    // A setting pz has no equivalent for says so.
    try std.testing.expect(std.mem.indexOf(u8, text, "(not supported in pz)") != null);
    // The description of the selected setting, and the hint of the list.
    try std.testing.expect(std.mem.indexOf(u8, text, "Automatically compact context") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Type to search") != null);
    // The count of the rows is not shown when the list does not scroll.
    try std.testing.expect(std.mem.indexOf(u8, text, "(1/3)") == null);
}

test "UX11: the settings list searches the labels and cycles the values" {
    const alloc = std.testing.allocator;
    // The overlay owns the rows and their values.
    const rows = try alloc.alloc(SettingRow, 3);
    rows[0] = .{
        .id = "autocompact",
        .label = "Auto-compact",
        .description = "Automatically compact context when it gets too large",
        .value = try alloc.dupe(u8, "true"),
        .values = &.{ "true", "false" },
    };
    rows[1] = .{
        .id = "block-images",
        .label = "Block images",
        .description = "Prevent images from being sent to LLM providers",
        .value = try alloc.dupe(u8, "(not supported in pz)"),
    };
    rows[2] = .{
        .id = "skill-commands",
        .label = "Skill commands",
        .description = "Register skills as /skill:name commands",
        .value = try alloc.dupe(u8, "false"),
        .values = &.{ "true", "false" },
    };
    var ov = Overlay.initSettings(rows, "Settings");
    defer ov.deinit(alloc);

    // The search keeps the rows whose label matches, the way pi's search
    // does.
    try ov.settingsSearchAppend(alloc, "skill");
    try std.testing.expectEqual(@as(usize, 1), ov.settingCount());
    try std.testing.expectEqualStrings("skill-commands", ov.selected().?);
    // A search that matches nothing leaves no row.
    try ov.settingsSearchAppend(alloc, "zzz");
    try std.testing.expectEqual(@as(usize, 0), ov.settingCount());
    // Backspace takes one character away at a time.
    try ov.settingsSearchBackspace(alloc);
    try std.testing.expectEqual(@as(usize, 0), ov.settingCount());
    while (ov.search.len > 0) try ov.settingsSearchBackspace(alloc);
    try std.testing.expectEqual(@as(usize, 3), ov.settingCount());

    // The value of the selected setting cycles, and wraps around.
    ov.sel = 0;
    try std.testing.expectEqual(@as(?usize, 0), try ov.cycleSetting(alloc));
    try std.testing.expectEqualStrings("false", ov.settingRow(0).?.value);
    try std.testing.expectEqual(@as(?usize, 0), try ov.cycleSetting(alloc));
    try std.testing.expectEqualStrings("true", ov.settingRow(0).?.value);
    // A setting pz does not act on is read-only: it does not change.
    ov.sel = 1;
    try std.testing.expectEqual(@as(?usize, null), try ov.cycleSetting(alloc));
    try std.testing.expectEqualStrings("(not supported in pz)", ov.settingRow(1).?.value);
}

test "display preferences: settings shortcut finds a profile key and accepts edits to the search" {
    const alloc = std.testing.allocator;
    const rows = try alloc.alloc(SettingRow, 1);
    rows[0] = .{
        .id = "clear-on-shrink",
        .config_key = "terminal.clearOnShrink",
        .label = "Clear on shrink",
        .description = "",
        .value = try alloc.dupe(u8, "false"),
    };
    var ov = Overlay.initSettings(rows, "Settings");
    defer ov.deinit(alloc);
    try ov.prefilterSettings(alloc, "  terminal.clearOnShrink  ");
    try std.testing.expectEqualStrings("clear-on-shrink", ov.selected().?);
    try ov.settingsSearchAppend(alloc, "x");
    try std.testing.expect(ov.selected() == null);
    try ov.settingsSearchBackspace(alloc);
    try std.testing.expectEqualStrings("clear-on-shrink", ov.selected().?);
    while (ov.search.len > 0) try ov.settingsSearchBackspace(alloc);
    try ov.pasteSettingsSearch(alloc, " Clear\r\nOn\tShrink ");
    try std.testing.expectEqualStrings("Clear On Shrink", ov.search);
    try std.testing.expectEqualStrings("clear-on-shrink", ov.selected().?);
}

test "display preferences: settings shortcut focuses the native toggle and a miss selects nothing" {
    const alloc = std.testing.allocator;
    var ov = Overlay{ .items = &.{ "Show tools", "Show thinking" }, .title = "Settings", .kind = .settings };
    defer ov.deinit(alloc);
    try ov.prefilterSettings(alloc, "thinking");
    try std.testing.expectEqualStrings("Show thinking", ov.selected().?);
    try ov.prefilterSettings(alloc, "missing");
    try std.testing.expect(ov.selected() == null);
}

test "UX11: the settings list shows the count of its rows when it scrolls" {
    const alloc = std.testing.allocator;
    // The overlay owns the rows and their values.
    const rows = try alloc.alloc(SettingRow, 12);
    for (rows) |*row| {
        row.* = .{
            .id = "setting",
            .label = "Setting",
            .description = "A setting of pi",
            .value = try alloc.dupe(u8, "true"),
            .values = &.{ "true", "false" },
        };
    }
    var ov = Overlay.initSettings(rows, "Settings");
    defer ov.deinit(alloc);

    var frm = try Frame.init(alloc, 120, 40);
    defer frm.deinit(alloc);
    try ov.render(&frm);
    const text = try frameTextAlloc(alloc, &frm);
    defer alloc.free(text);
    // The list has more rows than it shows, so it says how many it has.
    try std.testing.expect(std.mem.indexOf(u8, text, "(1/12)") != null);
}

test "UX11: the settings list says so when the search matches nothing" {
    const alloc = std.testing.allocator;
    // The overlay owns the rows and their values.
    const rows = try alloc.alloc(SettingRow, 1);
    rows[0] = .{
        .id = "autocompact",
        .label = "Auto-compact",
        .description = "Automatically compact context when it gets too large",
        .value = try alloc.dupe(u8, "true"),
        .values = &.{ "true", "false" },
    };
    var ov = Overlay.initSettings(rows, "Settings");
    defer ov.deinit(alloc);

    try ov.settingsSearchAppend(alloc, "zzz");
    var frm = try Frame.init(alloc, 120, 40);
    defer frm.deinit(alloc);
    try ov.render(&frm);
    const text = try frameTextAlloc(alloc, &frm);
    defer alloc.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "No matching settings") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Auto-compact") == null);
}

test "UX11: the settings list fits a narrow screen" {
    const alloc = std.testing.allocator;
    // The overlay owns the rows and their values.
    const rows = try alloc.alloc(SettingRow, 33);
    for (rows) |*row| {
        row.* = .{
            .id = "setting",
            .label = "A setting of pi with a long label",
            .description = "The description of the setting, which is long enough to take more than one line of a narrow screen",
            .value = try alloc.dupe(u8, "true"),
            .values = &.{ "true", "false" },
        };
    }
    var ov = Overlay.initSettings(rows, "Settings");
    defer ov.deinit(alloc);
    ov.hint = "Type to search · Enter/Space to change · Esc to cancel";

    // 80x24: the list is drawn, and it stays inside the screen.
    var frm = try Frame.init(alloc, 80, 24);
    defer frm.deinit(alloc);
    try ov.render(&frm);
    const text = try frameTextAlloc(alloc, &frm);
    defer alloc.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "A setting of pi with a long label") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "(1/33)") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Type to search") != null);
    // The box is not taller than the screen.
    var lines: usize = 0;
    for (text) |c| {
        if (c == '\n') lines += 1;
    }
    try std.testing.expect(lines <= 24);
}
