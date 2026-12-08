//! pi 1.4.0's selectors: the session tree, the fork-from-message list and the
//! provider selectors.
//!
//! pi shows these in place of the editor (`showSelector` swaps the editor
//! container), so the chat stays visible above and the panel sits at the
//! bottom of the screen. Layout, texts and navigation follow pi's
//! `tree-selector.js`, `user-message-selector.js` and `oauth-selector.js`:
//!
//!   ──────────────────────────────────────  full-width rule
//!     Session Tree                          (bold title, 2-space body indent)
//     ↑/↓ move · ←/→ page · …                (muted help, wrapped)
//     Type to search: <query>               (tree only)
//   ──────────────────────────────────────  full-width rule
//     • user: hello                         (rows: tree gutter + "• " marker)
//   › • assistant: Stub reply: ok.          ("› " cursor on the selection)
//     (2/2) [all]                           (counter + filter status)
//   ──────────────────────────────────────  full-width rule
const std = @import("std");
const frame_mod = @import("frame.zig");
const theme_mod = @import("theme.zig");
const wc = @import("wcwidth.zig");

const Frame = frame_mod.Frame;
const Style = frame_mod.Style;
const Color = frame_mod.Color;

/// The body indent pi's Text components use inside the selector panel.
pub const pad: usize = 1;
/// The extra indent pi gives the tree's title (`new Text("  Session Tree", 1, 0)`).
pub const title_extra: usize = 2;

pub const RoleColor = enum { none, accent, success, warning, muted };

/// One row of the panel: a tree prefix/marker, an optional `[label]`, a role
/// label (`user: `) and the entry's text.
pub const Row = struct {
    /// The value Enter returns: an entry id, a provider id, a menu index.
    id: []u8 = &.{},
    /// Tree indent, connectors, `• ` active-path marker (dim).
    prefix: []u8 = &.{},
    /// `[label] ` in pi's warning colour.
    label: []u8 = &.{},
    /// `user: ` / `assistant: ` / `[bash]: ` … styled by `role_color`.
    role: []u8 = &.{},
    /// The rest of the row.
    text: []u8 = &.{},
    role_color: RoleColor = .none,

    pub fn deinit(self: *Row, alloc: std.mem.Allocator) void {        if (self.id.len > 0) alloc.free(self.id);
        if (self.prefix.len > 0) alloc.free(self.prefix);
        if (self.label.len > 0) alloc.free(self.label);
        if (self.role.len > 0) alloc.free(self.role);
        if (self.text.len > 0) alloc.free(self.text);
        self.* = undefined;
    }

    fn deeper(alloc: std.mem.Allocator, parent: Row) !Row {
        return try Row.dupe(alloc, parent);
    }

    pub fn dupe(alloc: std.mem.Allocator, src: Row) !Row {
        var out = Row{ .role_color = src.role_color };
        errdefer out.deinit(alloc);
        out.id = try alloc.dupe(u8, src.id);
        out.prefix = try alloc.dupe(u8, src.prefix);
        out.label = try alloc.dupe(u8, src.label);
        out.role = try alloc.dupe(u8, src.role);
        out.text = try alloc.dupe(u8, src.text);
        return out;
    }
};

pub const Kind = enum {
    /// `/tree`: the session tree with filters and search.
    tree,
    /// `/fork`: pi's "Fork from Message" list.
    fork,
    /// `/login`: pi's "Select authentication method:" menu.
    auth_method,
    /// `/login`/`/logout`: pi's provider selector.
    provider,
    /// An extension's `ctx.ui.select(title, options)`: pi's
    /// `ExtensionSelectorComponent` (`extension-selector.js`). The rows are the
    /// options; `tag` says which extension question it is.
    ext_select,
};

pub const Filter = enum {
    default,
    no_tools,
    user_only,
    labeled_only,
    all,

    /// pi's `getStatusLabels`: the mode's suffix on the counter line.
    pub fn label(self: Filter) []const u8 {
        return switch (self) {
            .default => "",
            .no_tools => " [no-tools]",
            .user_only => " [user]",
            .labeled_only => " [labeled]",
            .all => " [all]",
        };
    }

    pub fn next(self: Filter, forward: bool) Filter {
        const modes = [_]Filter{ .default, .no_tools, .user_only, .labeled_only, .all };
        var i: usize = 0;
        while (i < modes.len) : (i += 1) {
            if (modes[i] == self) {
                const n = modes.len;
                const j = if (forward) (i + 1) % n else (i + n - 1) % n;
                return modes[j];
            }
        }
        return .default;
    }
};

/// pi's `TREE_HELP_ITEMS`, in the order the help line prints them.
pub const tree_help =
    "\xe2\x86\x91/\xe2\x86\x93 move \xc2\xb7 \xe2\x86\x90/\xe2\x86\x92 page \xc2\xb7 " ++
    "ctrl+\xe2\x86\x90/\xe2\x86\x92 branch \xc2\xb7 ctrl+x copy \xc2\xb7 shift+l label \xc2\xb7 " ++
    "shift+t label time \xc2\xb7 filters ctrl+d/t/u/l/a \xc2\xb7 cycle ctrl+o/shift+ctrl+o";

pub const List = struct {
    alloc: std.mem.Allocator,
    kind: Kind,
    title: []u8 = &.{},
    desc: []u8 = &.{},
    help: []u8 = &.{},
    hint: []u8 = &.{},
    /// pi's `SearchLine` is part of the tree selector.
    search: bool = false,
    /// pi shows `(i/n)` on the tree and when the list scrolls.
    counter: bool = true,
    query: std.ArrayListUnmanaged(u8) = .empty,
    rows: std.ArrayListUnmanaged(Row) = .empty,
    /// The unfiltered rows (the tree rebuilds `rows` from these).
    all: std.ArrayListUnmanaged(Row) = .empty,
    have_all: bool = false,
    filter: Filter = .default,
    /// The entry the cursor starts on (the session leaf for `/tree`).
    initial: []u8 = &.{},
    /// `/tree`: the row that corresponds to `@root` (start of session).
    root_id: []u8 = &.{},
    /// `/login`: the auth type the provider list was opened for (0 oauth, 1 api key).
    auth_type: u8 = 0,
    /// The provider list is `/logout`'s (removal) rather than `/login`'s.
    logout: bool = false,
    /// pi's cursor glyph: "› " in the tree, "→ " in the provider menus.
    cursor: []const u8 = "\xe2\x80\xba ",
    /// An `ext_select` list: which question of which extension it asks (the
    /// runtime routes the pick by it).
    tag: []u8 = &.{},
    sel: usize = 0,
    scroll: usize = 0,
    max_vis: usize = 5,

    pub fn init(alloc: std.mem.Allocator, kind: Kind, title: []const u8) !List {
        var out = List{ .alloc = alloc, .kind = kind };
        errdefer out.deinit();
        out.title = try alloc.dupe(u8, title);
        return out;
    }

    pub fn deinit(self: *List) void {
        if (self.title.len > 0) self.alloc.free(self.title);
        if (self.desc.len > 0) self.alloc.free(self.desc);
        if (self.help.len > 0) self.alloc.free(self.help);
        if (self.hint.len > 0) self.alloc.free(self.hint);
        if (self.query.items.len > 0) self.alloc.free(self.query.items);
        if (self.initial.len > 0) self.alloc.free(self.initial);
        if (self.root_id.len > 0) self.alloc.free(self.root_id);
        if (self.tag.len > 0) self.alloc.free(self.tag);
        for (self.rows.items) |*row| row.deinit(self.alloc);
        self.rows.deinit(self.alloc);
        if (self.have_all) {
            for (self.all.items) |*row| row.deinit(self.alloc);
            self.all.deinit(self.alloc);
        }
        self.* = undefined;
    }

    pub fn setDesc(self: *List, text: []const u8) !void {
        if (self.desc.len > 0) self.alloc.free(self.desc);
        self.desc = try self.alloc.dupe(u8, text);
    }

    pub fn setHelp(self: *List, text: []const u8) !void {
        if (self.help.len > 0) self.alloc.free(self.help);
        self.help = try self.alloc.dupe(u8, text);
    }

    pub fn setHint(self: *List, text: []const u8) !void {
        if (self.hint.len > 0) self.alloc.free(self.hint);
        self.hint = try self.alloc.dupe(u8, text);
    }

    pub fn setTag(self: *List, text: []const u8) !void {
        if (self.tag.len > 0) self.alloc.free(self.tag);
        self.tag = try self.alloc.dupe(u8, text);
    }

    pub fn add(self: *List, row: Row) !void {
        try self.rows.append(self.alloc, row);
    }

    /// Keep the assembled rows as the unfiltered set, then filter them.
    pub fn freezeAll(self: *List) !void {
        if (self.have_all) return;
        try self.all.appendSlice(self.alloc, self.rows.items);
        self.rows.clearRetainingCapacity();
        self.have_all = true;
    }

    pub fn items(self: *const List) []const Row {
        return self.rows.items;
    }

    pub fn count(self: *const List) usize {
        return self.rows.items.len;
    }

    pub fn up(self: *List) void {
        const n = self.count();
        if (n == 0) return;
        // pi's menus stop at the ends (`Math.max(0, i - 1)`); only the tree
        // and fork lists wrap.
        if (self.kind == .ext_select or self.kind == .auth_method or self.kind == .provider) {
            self.sel = self.sel -| 1;
            return;
        }
        self.sel = if (self.sel == 0) n - 1 else self.sel - 1;
        self.fixScroll();
    }

    pub fn down(self: *List) void {
        const n = self.count();
        if (n == 0) return;
        if (self.kind == .ext_select or self.kind == .auth_method or self.kind == .provider) {
            self.sel = @min(n - 1, self.sel + 1);
            return;
        }
        self.sel = if (self.sel + 1 >= n) 0 else self.sel + 1;
        self.fixScroll();
    }

    pub fn pageUp(self: *List) void {
        const n = self.count();
        if (n == 0) return;
        if (self.kind == .ext_select) return;
        self.sel = if (self.sel > self.max_vis) self.sel - self.max_vis else 0;
        self.fixScroll();
    }

    pub fn pageDown(self: *List) void {
        const n = self.count();
        if (n == 0) return;
        if (self.kind == .ext_select) return;
        self.sel = @min(n - 1, self.sel + self.max_vis);
        self.fixScroll();
    }

    pub fn fixScroll(self: *List) void {
        const n = self.count();
        const vis = @min(self.max_vis, n);
        if (vis == 0) {
            self.scroll = 0;
            return;
        }
        // pi centres the window on the selection.
        const half = self.max_vis / 2;
        const start = if (self.sel > half) self.sel - half else 0;
        self.scroll = @min(start, n - vis);
    }

    pub fn selected(self: *const List) ?*const Row {
        if (self.sel >= self.rows.items.len) return null;
        return &self.rows.items[self.sel];
    }

    /// Select the row whose id is `id`, when it is visible.
    pub fn selectId(self: *List, id: []const u8) void {
        for (self.rows.items, 0..) |row, i| {
            if (std.mem.eql(u8, row.id, id)) {
                self.sel = i;
                self.fixScroll();
                return;
            }
        }
    }

    pub fn typeChar(self: *List, cp: u21) !void {
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &buf) catch return;
        try self.query.appendSlice(self.alloc, buf[0..n]);
    }

    pub fn backspace(self: *List) void {
        if (self.query.items.len == 0) return;
        var len = self.query.items.len - 1;
        while (len > 0 and (self.query.items[len] & 0xC0) == 0x80) len -= 1;
        self.query.shrinkRetainingCapacity(len);
    }

    /// pi's line count for the panel, so the frame can reserve the rows.
    ///
    /// `w` is the panel's width: the help is one `Text` whose paragraphs pi
    /// wraps at the panel width, so its row count depends on it.
    pub fn height(self: *const List, w: usize, screen_h: usize, footer_h: usize) usize {
        if (self.kind == .ext_select) {
            // The two rules, the title, the options, the hint and a `Spacer(1)`
            // between each of them (`extension-selector.js`).
            const cap = if (screen_h > footer_h + 3) screen_h - footer_h - 3 else 1;
            return @min(ext_select_chrome + self.count(), cap);
        }
        const per_row: usize = if (self.kind == .fork) 3 else 1;
        const rows_wanted = @min(self.max_vis, @max(self.count(), 1)) * per_row;
        var h: usize = 2; // the opening rule and the closing one
        h += 2; // blank + title
        if (self.desc.len > 0) h += 2; // blank + description
        if (self.help.len > 0) {
            // The blank line and the help's own rows: pi keeps the help in one
            // `Text` and wraps each paragraph at the panel width, so the
            // counter under the list needs the room for every row of it.
            const wrap_w = if (w > pad + 2 + 4) (w -| pad) - 2 else 4;
            var lines: usize = 0;
            var it = std.mem.splitScalar(u8, self.help, '\n');
            while (it.next()) |para| {
                lines += if (para.len == 0) 1 else (para.len + wrap_w - 1) / wrap_w;
            }
            h += 1 + lines;
        }
        if (self.search) h += 1;
        h += 1; // the rule after the header block
        h += 1; // pi's Spacer(1) before the rows
        h += rows_wanted;
        if (self.counter and (self.count() > 0 or self.search)) h += 1;
        if (self.hint.len > 0) h += 2; // blank + hint
        if (self.kind == .tree or self.kind == .fork) h += 1; // blank above the counter
        // Never take more than half the screen (pi caps the tree at h/2) and
        // always leave the footer and one transcript line.
        const cap = if (screen_h > footer_h + 3) screen_h - footer_h - 3 else 1;
        return @min(h, cap);
    }

    pub fn render(self: *const List, frm: *Frame, y0: usize, h: usize, w: usize) !void {
        if (w == 0 or h == 0) return;
        if (self.kind == .ext_select) return self.renderExtSelect(frm, y0, h, w);
        const t = theme_mod.get();
        const border_st = Style{ .fg = t.border_c };
        const title_st = Style{ .fg = t.accent, .bold = true };
        const muted_st = Style{ .fg = t.dim };
        const body_st = Style{ .fg = t.text };

        // The panel owns its rows: clear them first so no transcript text
        // shows through (`stale` content must never sit behind the selector).
        var yy = y0;
        while (yy < y0 + h and yy < frm.h) : (yy += 1) {
            var x: usize = 0;
            while (x < w) : (x += 1) try frm.set(x, yy, ' ', .{});
        }

        // `row` counts the panel's own rows; every write lands on `y0 + row`,
        // so the panel sits in the rows the frame reserved for it.
        var row: usize = 0;
        const last_row = y0 + h - 1;
        // Full-width rule.
        {
            var x: usize = 0;
            while (x < w) : (x += 1) try frm.set(x, y0, 0x2500, border_st); // ─
            row += 1;
        }

        // Title block: one blank line, then the title; pi's Text pads by one on
        // each side and the title itself carries two more spaces.
        row += 1;
        if (row < h) {
            var x: usize = pad;
            try writeClipped(frm, &x, w -| pad, y0 + row, "  ", title_st);
            try writeClipped(frm, &x, w -| pad, y0 + row, self.title, title_st);
            row += 1;
        }
        if (self.desc.len > 0) {
            row += 1;
            if (row < h) {
                var x: usize = pad;
                try writeClipped(frm, &x, w -| pad, y0 + row, self.desc, muted_st);
                row += 1;
            }
        }
        if (self.help.len > 0) {
            row += 1;
            // pi wraps the help at the panel width with a two-space indent.
            const wrap_w = if (w > pad + 2 + 4) (w -| pad) - 2 else 4;
            var it = std.mem.splitScalar(u8, self.help, '\n');
            while (it.next()) |para| {
                var line_start: usize = 0;
                while (line_start < para.len and row < h) {
                    var x: usize = pad;
                    try writeClipped(frm, &x, (w -| pad), y0 + row, "  ", muted_st);
                    const piece = para[line_start..@min(para.len, line_start + wrap_w)];
                    try writeClipped(frm, &x, w -| pad, y0 + row, piece, muted_st);
                    line_start += piece.len;
                    row += 1;
                }
            }
        }
        if (self.search) {
            if (row < h) {
                var x: usize = pad;
                try writeClipped(frm, &x, w -| pad, y0 + row, "  ", muted_st);
                try writeClipped(frm, &x, w -| pad, y0 + row, "Type to search:", muted_st);
                if (self.query.items.len > 0) {
                    try writeClipped(frm, &x, w -| pad, y0 + row, " ", muted_st);
                    try writeClipped(frm, &x, w -| pad, y0 + row, self.query.items, Style{ .fg = t.accent });
                }
                row += 1;
            }
        }
        // Rule between the header and the list.
        if (row < h and y0 + row < last_row) {
            var x: usize = 0;
            while (x < w) : (x += 1) try frm.set(x, y0 + row, 0x2500, border_st);
            row += 1;
        }
        row += 1; // pi's Spacer(1) before the list

        const n = self.count();
        const visible = self.scroll + @min(self.max_vis, n);
        var i = self.scroll;
        while (i < visible and row < h) : (i += 1) {
            const item = self.rows.items[i];
            const is_sel = i == self.sel;
            const y = y0 + row;
            var x: usize = 0;
            // UXJ-7: in the session tree every row but the selected one is
            // dim, so the cursor is what the eye lands on. The other lists
            // (fork, providers, settings) keep pi's colours.
            const dim_row = self.kind == .tree and !is_sel;
            const dim_st = Style{ .fg = t.dim };
            // The cursor is outside the body indent, like pi's gutter.
            if (is_sel) try writeClipped(frm, &x, w, y, self.cursor, Style{ .fg = t.accent, .bold = true }) else try writeClipped(frm, &x, w, y, "  ", Style{});
            if (item.prefix.len > 0) try writeClipped(frm, &x, w, y, item.prefix, muted_st);
            if (item.label.len > 0) try writeClipped(frm, &x, w, y, item.label, if (dim_row) dim_st else Style{ .fg = t.warn });
            if (item.role.len > 0) {
                const st: Style = if (dim_row) dim_st else switch (item.role_color) {
                    .accent => .{ .fg = t.accent },
                    .success => .{ .fg = t.success },
                    .warning => .{ .fg = t.warn },
                    .muted, .none => muted_st,
                };
                try writeClipped(frm, &x, w, y, item.role, st);
            }
            if (item.text.len > 0) try writeClipped(frm, &x, w, y, item.text, if (dim_row) dim_st else body_st);
            if (is_sel) {
                // pi bolds the whole selected row.
                var cx: usize = 0;
                while (cx < w and cx < frm.w) : (cx += 1) {
                    var cell = try frm.cell(cx, y);
                    cell.style.bold = true;
                    try frm.setCell(cx, y, cell);
                }
            }
            row += 1;
            // pi's fork list prints each message's position under it and a
            // blank line between messages.
            if (self.kind == .fork) {
                if (row < h) {
                    var mb: [64]u8 = undefined;
                    const meta = std.fmt.bufPrint(&mb, "  Message {d} of {d}", .{ i + 1, n }) catch "";
                    x = 0;
                    try writeClipped(frm, &x, w, y0 + row, meta, muted_st);
                    row += 1;
                }
                row += 1;
            }
        }
        if (n == 0) {
            if (row < h) {
                var x: usize = pad;
                try writeClipped(frm, &x, w -| pad, y0 + row, "  No entries found", muted_st);
                row += 1;
            }
        }

        // Counter: pi prints `  (i/n)` plus the filter status.
        if (self.counter and (n > 0 or self.search) and row < h) {
            var buf: [64]u8 = undefined;
            const counter = std.fmt.bufPrint(&buf, "  ({d}/{d}){s}", .{
                if (n == 0) 0 else self.sel + 1,
                n,
                if (self.kind == .tree) self.filter.label() else "",
            }) catch "";
            var x: usize = pad;
            try writeClipped(frm, &x, w -| pad, y0 + row, counter, muted_st);
            row += 1;
        }

        if (self.hint.len > 0) {
            row += 1;
            if (row < h) {
                var x: usize = pad;
                try writeClipped(frm, &x, w -| pad, y0 + row, self.hint, muted_st);
                row += 1;
            }
        }

        // The closing rule sits on the panel's last row, like pi's bottom
        // DynamicBorder; with a short list the row just above it stays blank.
        {
            var x: usize = 0;
            while (x < w) : (x += 1) try frm.set(x, last_row, 0x2500, border_st);
        }
    }

    /// pi's `ExtensionSelectorComponent`: `DynamicBorder`, `Spacer(1)`, the title
    /// (accent, bold, one column in), `Spacer(1)`, one row per option (`→ ` and
    /// the option in the accent colour when selected, two spaces and the option
    /// in the text colour otherwise, one column in), `Spacer(1)`, the hint,
    /// `Spacer(1)`, `DynamicBorder`.
    ///
    /// pi lists every option and lets the terminal scroll; the panel has a fixed
    /// height here, so a list taller than it shows the window that holds the
    /// selection.
    fn renderExtSelect(self: *const List, frm: *Frame, y0: usize, h: usize, w: usize) !void {
        const t = theme_mod.get();
        const border_st = Style{ .fg = t.border_c };
        const title_st = Style{ .fg = t.accent, .bold = true };
        const accent_st = Style{ .fg = t.accent };
        const muted_st = Style{ .fg = t.dim };
        const body_st = Style{ .fg = t.text };
        // The panel owns its rows (see `render`).
        var yy = y0;
        while (yy < y0 + h and yy < frm.h) : (yy += 1) {
            var x: usize = 0;
            while (x < w) : (x += 1) try frm.set(x, yy, ' ', .{});
        }
        var row: usize = 0;
        {
            var x: usize = 0;
            while (x < w) : (x += 1) try frm.set(x, y0 + row, 0x2500, border_st);
            row += 1;
        }
        row += 1; // Spacer(1)
        if (row < h) {
            var x: usize = pad;
            try writeClipped(frm, &x, w -| pad, y0 + row, self.title, title_st);
            row += 1;
        }
        row += 1; // Spacer(1)
        const room = if (h > ext_select_chrome) h - ext_select_chrome else 0;
        const shown = @min(self.count(), room);
        // The window starts at the top and slides down only as far as the
        // selection needs.
        const first = if (shown == 0 or self.sel < shown) 0 else self.sel + 1 - shown;
        var i = first;
        while (i < first + shown and row < h) : (i += 1) {
            const item = self.rows.items[i];
            var x: usize = pad;
            if (i == self.sel) {
                try writeClipped(frm, &x, w -| pad, y0 + row, "\xe2\x86\x92 ", accent_st);
                try writeClipped(frm, &x, w -| pad, y0 + row, item.text, accent_st);
            } else {
                try writeClipped(frm, &x, w -| pad, y0 + row, "  ", Style{});
                try writeClipped(frm, &x, w -| pad, y0 + row, item.text, body_st);
            }
            row += 1;
        }
        row += 1; // Spacer(1)
        if (row < h) {
            var x: usize = pad;
            try writeClipped(frm, &x, w -| pad, y0 + row, ext_select_hint, muted_st);
            row += 1;
        }
        // `Spacer(1)` and the closing `DynamicBorder`, on the panel's last row.
        var x: usize = 0;
        while (x < w) : (x += 1) try frm.set(x, y0 + h - 1, 0x2500, border_st);
    }
};

/// The rows around the options of an extension selector: rule, spacer, title,
/// spacer, [options], spacer, hint, spacer, rule.
pub const ext_select_chrome: usize = 8;

/// pi's hint under an extension selector: `rawKeyHint("↑↓", "navigate")`,
/// `keyHint("tui.select.confirm", "select")` and `keyHint("tui.select.cancel",
/// "cancel")`, two spaces apart.
pub const ext_select_hint = "\xe2\x86\x91\xe2\x86\x93 navigate  enter select  escape/ctrl+c cancel";

fn writeClipped(frm: *Frame, x: *usize, limit: usize, y: usize, text: []const u8, st: Style) !void {
    var i: usize = 0;
    while (i < text.len) {
        const n = std.unicode.utf8ByteSequenceLength(text[i]) catch break;
        if (i + n > text.len) break;
        const cp = std.unicode.utf8Decode(text[i .. i + n]) catch break;
        const cw = wc.wcwidth(cp);
        if (x.* + cw > limit or x.* >= frm.w) break;
        try frm.set(x.*, y, cp, st);
        x.* += cw;
        i += n;
    }
}

test "pi_sel: a list renders pi's rules, title, rows and counter" {
    const alloc = std.testing.allocator;
    var list = try List.init(alloc, .tree, "Session Tree");
    defer list.deinit();
    try list.add(.{ .id = try alloc.dupe(u8, "u1"), .prefix = try alloc.dupe(u8, "\xe2\x80\xa2 "), .role = try alloc.dupe(u8, "user: "), .text = try alloc.dupe(u8, "hello"), .role_color = .accent });
    try list.add(.{ .id = try alloc.dupe(u8, "a1"), .prefix = try alloc.dupe(u8, "\xe2\x94\x94\xe2\x94\x80 \xe2\x80\xa2 "), .role = try alloc.dupe(u8, "assistant: "), .text = try alloc.dupe(u8, "Stub reply: ok."), .role_color = .success });
    list.sel = 1;
    var frm = try Frame.init(alloc, 120, 12);
    defer frm.deinit(alloc);
    const h = list.height(120, 40, 2);
    try list.render(&frm, 0, h, 120);

    // pi's panel, top to bottom: the opening rule, a blank, the title, the rule
    // after the header block, pi's `Spacer(1)`, the rows, the counter and the
    // closing rule. This list has a title only (no description, help or search
    // line), so with two rows the panel is ten rows tall and the rows sit on
    // 5 and 6.
    try std.testing.expectEqual(@as(usize, 10), h);
    try std.testing.expectEqual(@as(u21, 0x2500), (try frm.cell(0, 0)).cp);
    try std.testing.expectEqual(@as(u21, 'S'), (try frm.cell(3, 2)).cp);
    try std.testing.expectEqual(@as(u21, 0x2500), (try frm.cell(0, 3)).cp);

    var sel_row = std.ArrayList(u8).empty;
    defer sel_row.deinit(alloc);
    var x: usize = 0;
    while (x < 120) : (x += 1) {
        const cp = (try frm.cell(x, 6)).cp;
        var enc: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &enc) catch 1;
        try sel_row.appendSlice(alloc, enc[0..n]);
    }
    // pi's cursor sits outside the body indent, and the selected row is bold.
    try std.testing.expectEqual(@as(u21, 0x203a), (try frm.cell(0, 6)).cp);
    try std.testing.expect((try frm.cell(10, 6)).style.bold);
    try std.testing.expect(std.mem.indexOf(u8, sel_row.items, "assistant: Stub reply: ok.") != null);

    // pi's counter under the rows, one indent in: "  (i/n)".
    try std.testing.expectEqual(@as(u21, ' '), (try frm.cell(0, 7)).cp);
    try std.testing.expectEqual(@as(u21, '('), (try frm.cell(3, 7)).cp);
    try std.testing.expectEqual(@as(u21, '2'), (try frm.cell(4, 7)).cp);
    try std.testing.expectEqual(@as(u21, ')'), (try frm.cell(7, 7)).cp);

    // The closing rule sits on the panel's last row.
    var last = std.ArrayList(u8).empty;
    defer last.deinit(alloc);
    x = 0;
    while (x < 120) : (x += 1) {
        const cp = (try frm.cell(x, h - 1)).cp;
        var enc: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &enc) catch 1;
        try last.appendSlice(alloc, enc[0..n]);
    }
    try std.testing.expectEqual(@as(u8, 0xe2), last.items[0]);
    try std.testing.expectEqual(@as(u8, 0x94), last.items[1]);
    try std.testing.expectEqual(@as(u8, 0x80), last.items[2]);
}

fn rowText(alloc: std.mem.Allocator, frm: *const Frame, y: usize) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    var x: usize = 0;
    while (x < frm.w) : (x += 1) {
        const cell = try frm.cell(x, y);
        var enc: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cell.cp, &enc) catch 1;
        try out.appendSlice(alloc, enc[0..n]);
    }
    const trimmed = std.mem.trimEnd(u8, out.items, " ");
    const owned = try alloc.dupe(u8, trimmed);
    out.deinit(alloc);
    return owned;
}

fn extList(alloc: std.mem.Allocator, title: []const u8, options: []const []const u8) !List {
    var list = try List.init(alloc, .ext_select, title);
    errdefer list.deinit();
    for (options) |text| {
        try list.add(.{ .id = try alloc.dupe(u8, text), .text = try alloc.dupe(u8, text) });
    }
    return list;
}

test "P23-C pi_sel: an extension select is pi's ExtensionSelectorComponent" {
    const alloc = std.testing.allocator;
    var list = try extList(alloc, "Stored Search Results", &.{ "[abc123] \"react hooks\" (1 queries) - 3m ago", "[def456] 2 URLs fetched - 2h ago", "[ghi789] research - 0m ago" });
    defer list.deinit();
    list.sel = 1;
    var frm = try Frame.init(alloc, 80, 14);
    defer frm.deinit(alloc);
    // rule, spacer, title, spacer, three options, spacer, hint, spacer, rule.
    const h = list.height(80, 40, 2);
    try std.testing.expectEqual(@as(usize, 3 + ext_select_chrome), h);
    try list.render(&frm, 0, h, 80);

    const rule = try rowText(alloc, &frm, 0);
    defer alloc.free(rule);
    try std.testing.expectEqual(@as(usize, 80 * 3), rule.len);
    try std.testing.expect(std.mem.startsWith(u8, rule, "\xe2\x94\x80\xe2\x94\x80"));
    const blank1 = try rowText(alloc, &frm, 1);
    defer alloc.free(blank1);
    try std.testing.expectEqualStrings("", blank1);
    const title = try rowText(alloc, &frm, 2);
    defer alloc.free(title);
    // `new Text(theme.fg("accent", theme.bold(title)), 1, 0)`: one column in.
    try std.testing.expectEqualStrings(" Stored Search Results", title);
    try std.testing.expect((try frm.cell(1, 2)).style.bold);
    try std.testing.expectEqual(theme_mod.get().accent, (try frm.cell(1, 2)).style.fg);
    const blank2 = try rowText(alloc, &frm, 3);
    defer alloc.free(blank2);
    try std.testing.expectEqualStrings("", blank2);

    // The unselected option is `  ` + the text (text colour); the selected one is
    // `→ ` + the text, both in the accent colour.
    const first = try rowText(alloc, &frm, 4);
    defer alloc.free(first);
    try std.testing.expectEqualStrings("   [abc123] \"react hooks\" (1 queries) - 3m ago", first);
    try std.testing.expectEqual(theme_mod.get().text, (try frm.cell(3, 4)).style.fg);
    const second = try rowText(alloc, &frm, 5);
    defer alloc.free(second);
    try std.testing.expectEqualStrings(" \xe2\x86\x92 [def456] 2 URLs fetched - 2h ago", second);
    try std.testing.expectEqual(theme_mod.get().accent, (try frm.cell(1, 5)).style.fg);
    try std.testing.expectEqual(theme_mod.get().accent, (try frm.cell(5, 5)).style.fg);
    try std.testing.expect(!(try frm.cell(5, 5)).style.bold);

    const gap = try rowText(alloc, &frm, 7);
    defer alloc.free(gap);
    try std.testing.expectEqualStrings("", gap);
    const hint = try rowText(alloc, &frm, 8);
    defer alloc.free(hint);
    try std.testing.expectEqualStrings(" \xe2\x86\x91\xe2\x86\x93 navigate  enter select  escape/ctrl+c cancel", hint);
    const gap2 = try rowText(alloc, &frm, 9);
    defer alloc.free(gap2);
    try std.testing.expectEqualStrings("", gap2);
    const closing = try rowText(alloc, &frm, 10);
    defer alloc.free(closing);
    try std.testing.expectEqual(@as(usize, 80 * 3), closing.len);
}

test "P23-C pi_sel: an extension select stops at its ends and ignores paging" {
    const alloc = std.testing.allocator;
    var list = try extList(alloc, "Result abc123", &.{ "View details", "Delete" });
    defer list.deinit();
    // `Math.max(0, i - 1)` and `Math.min(n - 1, i + 1)` (`extension-selector.js`):
    // no wrap-around, unlike the tree and the provider menus.
    list.up();
    try std.testing.expectEqual(@as(usize, 0), list.sel);
    list.down();
    list.down();
    list.down();
    try std.testing.expectEqual(@as(usize, 1), list.sel);
    list.pageUp();
    try std.testing.expectEqual(@as(usize, 1), list.sel);
    list.pageDown();
    try std.testing.expectEqual(@as(usize, 1), list.sel);
    try std.testing.expectEqualStrings("Delete", list.selected().?.id);
}

test "P23-C pi_sel: a tall extension select shows the window that holds the selection" {
    const alloc = std.testing.allocator;
    var names: [20][]const u8 = undefined;
    var storage: [20][12]u8 = undefined;
    for (&names, 0..) |*name, i| name.* = try std.fmt.bufPrint(&storage[i], "option {d:0>2}", .{i});
    var list = try extList(alloc, "Many", &names);
    defer list.deinit();
    // 17 rows on screen, 2 for the footer and 3 left to the chat: 12 rows, so
    // four options fit between the title and the hint.
    const h = list.height(40, 17, 2);
    try std.testing.expectEqual(@as(usize, 12), h);
    var frm = try Frame.init(alloc, 40, 17);
    defer frm.deinit(alloc);
    list.sel = 15;
    try list.render(&frm, 0, h, 40);
    const top = try rowText(alloc, &frm, 4);
    defer alloc.free(top);
    const bottom = try rowText(alloc, &frm, 7);
    defer alloc.free(bottom);
    try std.testing.expectEqualStrings("   option 12", top);
    try std.testing.expectEqualStrings(" \xe2\x86\x92 option 15", bottom);
    // The selection at the top shows the first four.
    list.sel = 1;
    try list.render(&frm, 0, h, 40);
    const first = try rowText(alloc, &frm, 4);
    defer alloc.free(first);
    try std.testing.expectEqualStrings("   option 00", first);
}
