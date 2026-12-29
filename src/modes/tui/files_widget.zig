//! P19: the owner's `pi-files-widget-overlay` 0.6.2 files browser and viewer,
//! native.
//!
//! The package registers one command, `/readfiles` (`src/index.ts:119-121`),
//! and draws a centred overlay at 95% width and height (`src/index.ts:225-232`)
//! whose outer frame is the ` Files — <root>` title, a separator, the browser
//! or viewer body and a bottom border (`src/index.ts:205-223`).
//!
//! The browser itself (`src/browser.ts`):
//!   * a header with the scan statistics, the `[partial]` marker and errors
//!     (`:1233-1259`), then a `─` rule (`:1259`);
//!   * the tree rows, directories first and collapsed (`src/file-tree.ts:36-43`,
//!     `src/browser.ts:1270-1302`), each row `indent + icon + name + status +
//!     meta` (`:1283-1297`);
//!   * the `  <n>/<m> (<pct>%)` position line (`:1310-1314`) and the help line
//!     (`:1316-1327`).
//!
//! The viewer (`src/viewer.ts:690-741`, `src/file-viewer.ts:206-214`) draws its
//! own header, rule, numbered source lines, rule and help line.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const frame_mod = @import("frame.zig");
const theme_mod = @import("theme.zig");
const wc = @import("wcwidth.zig");
const editor = @import("editor.zig");
const clipboard = @import("../../core/clipboard.zig");
const activity = @import("../../app/files_activity.zig");
const nodeRelative = @import("../../core/tools/pi_search.zig").nodeRelative;

const Frame = frame_mod.Frame;
const Style = frame_mod.Style;
const Color = frame_mod.Color;
const Key = editor.Key;
const Allocator = std.mem.Allocator;

// The package's constants (`src/constants.ts:1-27`).
pub const max_tree_depth: usize = 6;
pub const max_line_count_bytes: usize = 256 * 1024;
pub const safe_mode_entry_threshold: usize = 200;
pub const default_viewer_height: usize = 29;
pub const default_browser_height: usize = 28;
pub const min_panel_height: usize = 5;
pub const max_viewer_height: usize = 50;
pub const max_browser_height: usize = 40;
pub const initial_panel_height_ratio: f64 = 0.85;
pub const overlay_max_height_ratio: f64 = 0.95;
/// `MIN_PREVIEW_WIDTH` (`src/browser.ts:30`).
const min_preview_width: usize = 80;
/// The bytes of one source line a comment quotes. A minified file is one line
/// of megabytes, and `path:line` names the place anyway.
const max_quoted_line: usize = 1000;

/// `getIgnoredNames` (`src/file-tree.ts:295-313`).
pub const ignored_names = [_][]const u8{
    "node_modules",
    ".git",
    ".DS_Store",
    "__pycache__",
    ".pytest_cache",
    ".mypy_cache",
    ".next",
    ".nuxt",
    "dist",
    "build",
    ".venv",
    "venv",
    ".env",
    "coverage",
    ".nyc_output",
    ".turbo",
    ".cache",
};

/// `getResponsivePanelHeight` (`src/constants.ts:22-29`): the initial panel
/// height from the terminal rows, never under `MIN_PANEL_HEIGHT` nor over the
/// panel's maximum.
pub fn responsivePanelHeight(fallback: usize, maximum: usize, chrome_rows: usize, terminal_rows: usize, ratio: f64) usize {
    if (terminal_rows == 0) return fallback;
    const scaled: usize = @intFromFloat(@floor(@as(f64, @floatFromInt(terminal_rows)) * ratio));
    return @min(maximum, @max(min_panel_height, scaled -| chrome_rows));
}

const SearchKind = enum { filename, content };

const Node = struct {
    name: []const u8,
    path: []const u8,
    is_dir: bool,
    is_symlink: bool = false,
    parent: ?*Node = null,
    expanded: bool = false,
    loaded: bool = false,
    children: std.ArrayListUnmanaged(*Node) = .empty,
    line_count: ?usize = null,
    total_lines: usize = 0,
    line_count_complete: bool = true,
    has_changed: bool = false,
};

const Viewer = struct {
    node: *Node,
    /// Null for the package's metadata placeholders (binary, image, error).
    raw: ?[]const u8 = null,
    placeholder: []const []const u8 = &.{},
    number_width: usize = 4,
    scroll: usize = 0,
    cursor: usize = 0,
    wrap: bool = false,
    full_help: bool = false,
    height: usize = 0,
    search_mode: bool = false,
    search_query: []const u8 = "",
    matches: []const usize = &.{},
    match_index: usize = 0,
    select: bool = false,
    select_start: usize = 0,
    select_end: usize = 0,
    pending_count: []const u8 = "",
};

const Tone = enum { text, dim, accent, warning, err };
const RLine = struct {
    text: []const u8,
    tone: Tone = .text,
    /// Draw the row on the package's `selectedBg` (`src/browser.ts:1298`).
    selected: bool = false,
};

pub const Action = enum { none, close };

/// The comment the person is typing in the viewer: about the lines the draft
/// will quote, or about the whole file.
const Comment = struct {
    whole_file: bool,
    ed: editor.Editor,
};

const Flat = struct { node: *Node, depth: usize };

pub const Files = struct {
    alloc: Allocator,
    /// The tree, the viewer's file text and the session's search state.
    arena: std.heap.ArenaAllocator,
    /// One frame's rendered lines; dropped at the start of the next render.
    scratch: std.heap.ArenaAllocator,
    tracker: *activity.Tracker,
    home: []const u8,
    cwd: []const u8,
    initial_root: []const u8,
    root_path: []const u8,
    root: *Node,

    selected: usize = 0,
    /// 0 until the first render asks the terminal how tall it is.
    browser_height: usize = 0,
    full_help: bool = false,
    only_changed: bool = false,
    changed_expanded: bool = false,
    expanded_by_changed: std.ArrayListUnmanaged(*Node) = .empty,

    search_mode: bool = false,
    search_kind: SearchKind = .filename,
    search_query: []const u8 = "",
    content_matches: std.StringHashMapUnmanaged(void) = .{},

    partial: bool = false,
    error_message: ?[]const u8 = null,
    /// True while the package would print `… scanning`. The native scan is
    /// synchronous, so it is already finished when the first frame draws.
    scanning: bool = false,

    preview_enabled: bool = true,
    last_render_width: usize = 0,
    last_terminal_rows: usize = 0,
    copied_until: i64 = 0,

    viewer: ?Viewer = null,
    comment: ?Comment = null,
    /// The finished comments the message editor has not taken yet (`takeDraft`).
    draft: std.ArrayListUnmanaged(u8) = .empty,
    commented_until: i64 = 0,

    const OpenError = struct { message: []u8 };
    pub const OpenResult = union(enum) { files: *Files, err: []u8 };

    fn arenaAlloc(self: *Files) Allocator {
        return self.arena.allocator();
    }

    /// Open the browser at `arg` (empty: the run's cwd), the way the command
    /// handler does (`src/index.ts:122-131`). An inaccessible or non-directory
    /// argument comes back as the package's error notice text.
    pub fn open(alloc: Allocator, tracker: *activity.Tracker, cwd: []const u8, home: []const u8, arg: []const u8) Allocator.Error!OpenResult {
        const resolved = try resolveInitialPath(alloc, arg, cwd, home);
        const path: []u8 = switch (resolved) {
            .path => |p| p,
            .err => |message| return .{ .err = message },
        };
        defer alloc.free(path);

        const self = try alloc.create(Files);
        self.* = .{
            .alloc = alloc,
            .arena = std.heap.ArenaAllocator.init(alloc),
            .scratch = std.heap.ArenaAllocator.init(alloc),
            .tracker = tracker,
            .home = home,
            .cwd = cwd,
            .initial_root = "",
            .root_path = "",
            .root = undefined,
        };
        errdefer self.destroy();
        self.initial_root = try alloc.dupe(u8, path);

        const ar = self.arenaAlloc();
        self.root_path = try ar.dupe(u8, path);
        const root = try ar.create(Node);
        root.* = .{ .name = ".", .path = self.root_path, .is_dir = true, .expanded = true };
        self.root = root;
        try self.scanDir(root, 0);
        self.finishStats(root);
        return .{ .files = self };
    }

    pub fn deinit(self: *Files) void {
        self.closeComment();
        self.draft.deinit(self.alloc);
        self.arena.deinit();
        self.scratch.deinit();
        self.alloc.free(self.initial_root);
        self.alloc.destroy(self);
    }

    fn destroy(self: *Files) void {
        self.arena.deinit();
        self.scratch.deinit();
        self.alloc.free(self.initial_root);
        self.alloc.destroy(self);
    }

    fn scanDir(self: *Files, node: *Node, depth: usize) Allocator.Error!void {
        const ar = self.arenaAlloc();
        var dir = iog.cwd().openDir(iog.get(), node.path, .{ .iterate = true }) catch {
            node.children = .empty;
            node.loaded = true;
            if (depth == 0) self.error_message = try std.fmt.allocPrint(ar, "Unable to scan directory", .{});
            return;
        };
        defer dir.close(iog.get());

        var entries: std.ArrayListUnmanaged(struct { name: []const u8, is_dir: bool, is_symlink: bool }) = .empty;
        defer entries.deinit(ar);
        var it = dir.iterate();
        while (it.next(iog.get()) catch null) |entry| {
            if (isIgnored(entry.name)) continue;
            var is_dir = entry.kind == .directory;
            var is_symlink = false;
            if (entry.kind == .sym_link or entry.kind == .unknown) {
                const stat = dir.statFile(iog.get(), entry.name, .{}) catch {
                    // A broken link is still listed, as a file, the way the
                    // package's `getPathInfo` answers.
                    is_dir = false;
                    is_symlink = entry.kind == .sym_link;
                    try entries.append(ar, .{ .name = try ar.dupe(u8, entry.name), .is_dir = is_dir, .is_symlink = is_symlink });
                    continue;
                };
                is_dir = stat.kind == .directory;
                is_symlink = entry.kind == .sym_link;
            }
            try entries.append(ar, .{ .name = try ar.dupe(u8, entry.name), .is_dir = is_dir, .is_symlink = is_symlink });
        }

        // A root with 200 entries or more is scanned one level at a time:
        // `SAFE_MODE_ENTRY_THRESHOLD` (`src/browser.ts:689-694`).
        const safe_mode = depth == 0 and entries.items.len >= safe_mode_entry_threshold;
        if (safe_mode) self.partial = true;

        node.children = .empty;
        try node.children.ensureTotalCapacity(ar, entries.items.len);
        for (entries.items) |entry| {
            const child_path = try std.fs.path.join(ar, &.{ node.path, entry.name });
            const child = try ar.create(Node);
            child.* = .{
                .name = entry.name,
                .path = child_path,
                .is_dir = entry.is_dir,
                .is_symlink = entry.is_symlink,
                .parent = node,
            };
            if (!entry.is_dir) child.line_count = countLines(child_path);
            try node.children.append(ar, child);
        }
        sortChildren(node);
        node.loaded = true;

        if (safe_mode) return;
        if (depth >= max_tree_depth) return;
        for (node.children.items) |child| {
            if (!child.is_dir) continue;
            // Directory symlinks are scanned on demand: the package guards
            // them against ancestor cycles (`src/browser.ts:726-742`).
            if (child.is_symlink) continue;
            try self.scanDir(child, depth + 1);
        }
    }

    fn finishStats(self: *Files, node: *Node) void {
        if (!node.is_dir) {
            node.total_lines = node.line_count orelse 0;
            node.line_count_complete = node.line_count != null;
            node.has_changed = self.tracker.marked(node.path);
            return;
        }
        var lines: usize = 0;
        var complete = true;
        var changed = false;
        for (node.children.items) |child| {
            self.finishStats(child);
            lines += child.total_lines;
            if (!child.line_count_complete) complete = false;
            if (child.has_changed) changed = true;
        }
        node.total_lines = lines;
        node.line_count_complete = complete;
        node.has_changed = changed;
    }

    fn refreshChanged(self: *Files, node: *Node) bool {
        if (!node.is_dir) {
            node.has_changed = self.tracker.marked(node.path);
            return node.has_changed;
        }
        var changed = false;
        for (node.children.items) |child| {
            if (self.refreshChanged(child)) changed = true;
        }
        node.has_changed = changed;
        return changed;
    }

    fn sortChildren(node: *Node) void {
        std.mem.sort(*Node, node.children.items, {}, struct {
            fn lessThan(_: void, lhs: *Node, rhs: *Node) bool {
                if (lhs.is_dir != rhs.is_dir) return lhs.is_dir;
                return lessIgnoreCase(lhs.name, rhs.name);
            }
        }.lessThan);
    }

    // ── paths ──────────────────────────────────────────────────────────────

    /// `formatRootPath` (`src/browser.ts:123-129`): the home directory is `~`.
    fn rootLabel(self: *Files, buf: []u8) []const u8 {
        if (self.home.len > 0) {
            if (std.mem.eql(u8, self.root_path, self.home)) return "~";
            if (self.root_path.len > self.home.len and std.mem.startsWith(u8, self.root_path, self.home) and
                (self.root_path[self.home.len] == '/' or self.root_path[self.home.len] == '\\'))
            {
                return std.fmt.bufPrint(buf, "~{s}", .{self.root_path[self.home.len..]}) catch self.root_path;
            }
        }
        return self.root_path;
    }

    fn setRoot(self: *Files, new_root: []const u8, keep_initial: bool) Allocator.Error!void {
        self.viewer = null;
        self.search_query = "";
        self.search_mode = false;
        self.content_matches = .{};
        self.selected = 0;
        self.partial = false;
        self.error_message = null;
        self.expanded_by_changed = .empty;
        if (!keep_initial) {
            const owned = try self.alloc.dupe(u8, new_root);
            self.alloc.free(self.initial_root);
            self.initial_root = owned;
        }
        _ = self.arena.reset(.retain_capacity);
        const ar = self.arenaAlloc();
        self.root_path = try ar.dupe(u8, new_root);
        const root = try ar.create(Node);
        root.* = .{ .name = ".", .path = self.root_path, .is_dir = true, .expanded = true };
        self.root = root;
        try self.scanDir(root, 0);
        self.finishStats(root);
    }

    // ── the visible tree ────────────────────────────────────────────────────

    fn hasQuery(self: *const Files) bool {
        return self.search_query.len > 0;
    }

    fn included(self: *const Files, node: *const Node) bool {
        if (self.only_changed and !node.has_changed) return false;
        if (self.hasQuery()) {
            switch (self.search_kind) {
                .filename => if (!containsIgnoreCase(node.name, self.search_query)) return false,
                .content => if (node.is_dir or !self.content_matches.contains(node.path)) return false,
            }
        }
        return true;
    }

    fn countVisibleNode(self: *const Files, node: *const Node, depth: usize) usize {
        var count: usize = 0;
        for (node.children.items) |child| {
            if (self.included(child)) count += 1;
            if (child.is_dir and (self.hasQuery() or child.expanded)) {
                count += self.countVisibleNode(child, depth + 1);
            }
        }
        return count;
    }

    fn countVisible(self: *const Files) usize {
        return self.countVisibleNode(self.root, 0);
    }

    /// The visible node at `target`, and the depth it is drawn at.
    fn nthVisibleNode(self: *const Files, node: *const Node, target: *usize, depth: usize, found_depth: *usize) ?*Node {
        for (node.children.items) |child| {
            if (self.included(child)) {
                if (target.* == 0) {
                    found_depth.* = depth;
                    return child;
                }
                target.* -= 1;
            }
            if (child.is_dir and (self.hasQuery() or child.expanded)) {
                if (self.nthVisibleNode(child, target, depth + 1, found_depth)) |found| return found;
            }
        }
        return null;
    }

    fn nthVisible(self: *const Files, index: usize) ?Flat {
        var target = index;
        var depth: usize = 0;
        const node = self.nthVisibleNode(self.root, &target, 0, &depth) orelse return null;
        return .{ .node = node, .depth = depth };
    }

    fn selectedNode(self: *const Files) ?*Node {
        return if (self.nthVisible(self.selected)) |flat| flat.node else null;
    }

    fn clampSelection(self: *const Files) usize {
        const count = self.countVisible();
        if (count == 0) return 0;
        return @min(self.selected, count - 1);
    }

    fn isIgnored(name: []const u8) bool {
        for (ignored_names) |ignored| {
            if (std.mem.eql(u8, name, ignored)) return true;
        }
        return false;
    }

    // ── input ──────────────────────────────────────────────────────────────

    pub fn handleKey(self: *Files, key: Key) Action {
        // Any input dismisses the package's "Path copied" hint
        // (`src/browser.ts:1625`: `restoreNotice = null`; the hint has its own
        // three-second life).
        if (self.viewer != null) {
            const action = self.handleViewerKey(&self.viewer.?, key);
            // The viewer's `close` returns to the browser
            // (`src/browser.ts:1331-1346`); it never closes the overlay.
            if (action == .close) self.viewer = null;
            return .none;
        }
        return self.handleBrowserKey(key);
    }

    fn handleBrowserKey(self: *Files, key: Key) Action {
        // `handleBrowserInput` (`src/browser.ts:1348-1546`).
        if (key == .char and key.char == 'q' and !self.search_mode) return .close;
        if (key == .esc) {
            if (self.search_mode) {
                self.search_mode = false;
                self.search_query = "";
                self.content_matches = .{};
            } else if (self.hasQuery()) {
                self.search_query = "";
                self.selected = 0;
                self.content_matches = .{};
            } else {
                return .close;
            }
            return .none;
        }
        if (key == .char and (key.char == '/' or key.char == '@') and !self.search_mode) {
            self.search_mode = true;
            self.search_kind = if (key.char == '@') .content else .filename;
            self.search_query = "";
            self.content_matches = .{};
            return .none;
        }
        if (self.search_mode) {
            return self.handleSearchKey(key);
        }

        switch (key) {
            .char => |cp| switch (cp) {
                '?' => {
                    self.full_help = !self.full_help;
                    self.clampBrowserHeight();
                },
                'p' => {
                    if (self.last_render_width >= min_preview_width) self.preview_enabled = !self.preview_enabled;
                },
                'y' => self.copySelected(),
                'u' => {
                    const parent = std.fs.path.dirname(self.root_path) orelse return .none;
                    if (!std.mem.eql(u8, parent, self.root_path)) self.setRoot(parent, true) catch {};
                },
                '.' => {
                    if (!std.mem.eql(u8, self.root_path, self.initial_root)) self.setRoot(self.initial_root, true) catch {};
                },
                'j' => self.moveSelection(1),
                'k' => self.moveSelection(-1),
                'l' => self.right(),
                'h' => self.left(),
                '+' , '=' => self.growBrowser(5),
                '-', '_' => self.shrinkBrowser(5),
                'c' => self.toggleChangedOnly(),
                'C' => self.toggleExpandedChanged(),
                ']' => self.navigateToChange(1),
                '[' => self.navigateToChange(-1),
                else => {},
            },
            .down => self.moveSelection(1),
            .up => self.moveSelection(-1),
            .right => self.right(),
            .left => self.left(),
            .enter => {
                const node = self.selectedNode() orelse return .none;
                if (node.is_dir) self.toggleDir(node) else self.openViewer(node);
            },
            .page_down => self.moveSelection(@intCast(self.effectiveBrowserHeight())),
            .page_up => self.moveSelection(-@as(isize, @intCast(self.effectiveBrowserHeight()))),
            .backspace, .delete => {},
            else => {},
        }
        return .none;
    }

    fn handleSearchKey(self: *Files, key: Key) Action {
        const active: u21 = if (self.search_kind == .content) '@' else '/';
        switch (key) {
            .char => |cp| {
                if (cp == active) {
                    self.search_query = "";
                    self.selected = 0;
                    self.content_matches = .{};
                    return .none;
                }
                if (cp >= 0x20 and cp != 0x7f) {
                    self.appendSearch(cp) catch {};
                }
            },
            .enter => self.search_mode = false,
            .backspace => {
                if (self.search_query.len == 0) {
                    self.search_mode = false;
                    self.content_matches = .{};
                } else {
                    self.deleteSearchChar() catch {};
                }
            },
            .down => self.moveSelection(1),
            .up => self.moveSelection(-1),
            .esc => {
                self.search_mode = false;
                self.search_query = "";
                self.content_matches = .{};
            },
            else => {},
        }
        return .none;
    }

    fn appendSearch(self: *Files, cp: u21) Allocator.Error!void {
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &buf) catch return;
        const ar = self.arenaAlloc();
        const next = try ar.alloc(u8, self.search_query.len + n);
        @memcpy(next[0..self.search_query.len], self.search_query);
        @memcpy(next[self.search_query.len..], buf[0..n]);
        self.search_query = next;
        self.selected = 0;
        if (self.search_kind == .content) try self.runContentSearch();
    }

    fn deleteSearchChar(self: *Files) Allocator.Error!void {
        if (self.search_query.len == 0) return;
        var end = self.search_query.len;
        while (end > 0 and (self.search_query[end - 1] & 0xC0) == 0x80) end -= 1;
        if (end > 0) end -= 1;
        self.search_query = try self.arenaAlloc().dupe(u8, self.search_query[0..end]);
        self.selected = 0;
        if (self.search_kind == .content) try self.runContentSearch();
    }

    /// `runContentSearch` (`src/browser.ts:386-421`): the package's literal
    /// grep over the root. The native port reads each file once and keeps the
    /// same 200-match ceiling.
    fn runContentSearch(self: *Files) Allocator.Error!void {
        self.content_matches = .{};
        if (self.search_query.len == 0) return;
        const ar = self.arenaAlloc();
        var stack = std.ArrayListUnmanaged(*Node).empty;
        defer stack.deinit(ar);
        try stack.append(ar, self.root);
        var matches: usize = 0;
        while (stack.pop()) |dir| {
            for (dir.children.items) |child| {
                if (child.is_dir) {
                    try stack.append(ar, child);
                    continue;
                }
                if (matches >= 200) return;
                const content = readFileAlloc(ar, child.path, 1024 * 1024) catch continue;
                if (std.mem.indexOf(u8, content, self.search_query) != null) {
                    try self.content_matches.put(ar, child.path, {});
                    matches += 1;
                }
            }
        }
    }

    fn moveSelection(self: *Files, delta: isize) void {
        const count = self.countVisible();
        if (count == 0) {
            self.selected = 0;
            return;
        }
        const current: isize = @intCast(@min(self.selected, count - 1));
        var next = current + delta;
        if (next < 0) next = 0;
        if (next >= @as(isize, @intCast(count))) next = @as(isize, @intCast(count)) - 1;
        self.selected = @intCast(next);
    }

    fn right(self: *Files) void {
        const node = self.selectedNode() orelse return;
        if (node.is_dir) {
            if (!node.expanded) {
                self.toggleDir(node);
                // `focusFirstChild` (`src/browser.ts:567-574`).
                if (self.selected + 1 < self.countVisible()) self.selected += 1;
            }
        } else self.openViewer(node);
    }

    fn left(self: *Files) void {
        const node = self.selectedNode() orelse return;
        if (node.is_dir and node.expanded) {
            node.expanded = false;
            return;
        }
        const parent = node.parent orelse return;
        if (parent == self.root or !parent.expanded) return;
        parent.expanded = false;
        for (0..self.countVisible()) |i| {
            const flat = self.nthVisible(i) orelse break;
            if (flat.node == parent) {
                self.selected = i;
                return;
            }
        }
    }

    fn toggleDir(self: *Files, node: *Node) void {
        if (!node.is_dir) return;
        node.expanded = !node.expanded;
        if (node.expanded and !node.loaded) {
            var depth: usize = 0;
            var parent = node.parent;
            while (parent) |p| : (parent = p.parent) {
                if (p == self.root) break;
                depth += 1;
            }
            self.scanDir(node, depth + 1) catch {};
            self.finishStats(self.root);
        }
    }

    fn openViewer(self: *Files, node: *Node) void {
        if (node.is_dir) return;
        const viewer = self.loadViewer(node) catch return;
        self.viewer = viewer;
    }

    fn loadViewer(self: *Files, node: *Node) Allocator.Error!Viewer {
        return self.loadViewerWith(self.arenaAlloc(), node);
    }

    fn loadViewerWith(self: *Files, a: Allocator, node: *Node) Allocator.Error!Viewer {
        _ = self;
        const ar = a;
        var viewer = Viewer{ .node = node, .height = 0 };
        if (isImagePath(node.name)) {
            const size = fileSize(node.path) orelse 0;
            const lines = try ar.alloc([]const u8, 2);
            lines[0] = try std.fmt.allocPrint(ar, "Image preview is unavailable in the overlay ({s} KiB).", .{try oneDecimalKiB(ar, size)});
            lines[1] = "Open the file with an external image viewer instead.";
            viewer.placeholder = lines;
            return viewer;
        }
        const bytes = readFileAlloc(ar, node.path, 8 * 1024 * 1024) catch |err| {
            const lines = try ar.alloc([]const u8, 1);
            lines[0] = try std.fmt.allocPrint(ar, "Error loading file: {s}", .{@errorName(err)});
            viewer.placeholder = lines;
            return viewer;
        };
        if (unsafeFileKind(bytes)) |kind| {
            const lines = try ar.alloc([]const u8, 2);
            lines[0] = try std.fmt.allocPrint(ar, "Preview unavailable: {s} file.", .{kind});
            lines[1] = try std.fmt.allocPrint(ar, "Size: {s} KiB. Open the file externally to inspect it.", .{try oneDecimalKiB(ar, bytes.len)});
            viewer.placeholder = lines;
            return viewer;
        }
        // `raw = bytes.toString("utf-8").replace(/\r\n/g, "\n")`
        // (`src/file-viewer.ts:151`).
        var normalized = std.ArrayListUnmanaged(u8).empty;
        var i: usize = 0;
        while (i < bytes.len) : (i += 1) {
            if (bytes[i] == '\r' and i + 1 < bytes.len and bytes[i + 1] == '\n') continue;
            try normalized.append(ar, bytes[i]);
        }
        viewer.raw = try normalized.toOwnedSlice(ar);
        viewer.number_width = @max(4, digits(lineCount(viewer.raw.?)));
        return viewer;
    }

    fn openComment(self: *Files, whole_file: bool) void {
        self.closeComment();
        self.comment = .{ .whole_file = whole_file, .ed = editor.Editor.init(self.alloc) };
    }

    fn closeComment(self: *Files) void {
        if (self.comment) |*comment| comment.ed.deinit();
        self.comment = null;
    }

    fn handleCommentKey(self: *Files, viewer: *Viewer, comment: *Comment, key: Key) !void {
        switch (key) {
            .esc, .ctrl_c => return self.closeComment(),
            // The comment is one line, and it has no history to walk.
            .up, .down, .ctrl_j, .ctrl_r => return,
            else => {},
        }
        if (try comment.ed.apply(key) != .submit) return;
        const text = std.mem.trim(u8, comment.ed.text(), " ");
        // Pi's viewer leaves the comment without a message when it is empty.
        if (text.len != 0) {
            try self.addToDraft(viewer, comment.whole_file, text);
            self.commented_until = iog.unixMilli() + 3000;
            viewer.select = false;
        }
        self.closeComment();
    }

    /// Text pasted while a comment is typed. False leaves the paste to the
    /// caller.
    pub fn paste(self: *Files, raw: []const u8) !bool {
        const comment = if (self.comment) |*value| value else return false;
        const line = try self.alloc.dupe(u8, raw);
        defer self.alloc.free(line);
        for (line) |*byte| if (byte.* == '\n' or byte.* == '\r' or byte.* == '\t') {
            byte.* = ' ';
        };
        const clean = try sanitizeTerminalLabel(self.alloc, line);
        defer self.alloc.free(clean);
        try comment.ed.paste(clean);
        return true;
    }

    /// One comment as the message draft shows it: `path:line` (`path:3-5`, or
    /// the path alone for the whole file), the lines it is about as a quote,
    /// and the comment.
    fn addToDraft(self: *Files, viewer: *Viewer, whole_file: bool, text: []const u8) !void {
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer out.deinit();
        const w = &out.writer;
        const rel = try nodeRelative(self.alloc, self.cwd, viewer.node.path, builtin.os.tag == .windows);
        defer self.alloc.free(rel);
        const path = try sanitizeTerminalLabel(self.alloc, rel);
        defer self.alloc.free(path);
        if (self.draft.items.len != 0) try w.writeAll("\n\n");
        // A message that starts with `!` is a shell command.
        if (std.mem.startsWith(u8, path, "!")) try w.writeAll("./");
        try w.writeAll(path);
        const raw = viewer.raw orelse "";
        if (!whole_file and viewer.raw != null) {
            const bounds: Bounds = if (viewer.select) selectionBounds(viewer) else .{ .start = viewer.cursor, .end = viewer.cursor };
            try w.print(":{d}", .{bounds.start + 1});
            if (bounds.end != bounds.start) try w.print("-{d}", .{bounds.end + 1});
            var lines = std.mem.splitScalar(u8, raw, '\n');
            var at: usize = 0;
            while (lines.next()) |line| : (at += 1) {
                if (at < bounds.start) continue;
                if (at > bounds.end) break;
                var end = @min(line.len, max_quoted_line);
                while (end < line.len and end > 0 and line[end] & 0xC0 == 0x80) end -= 1;
                try w.print("\n> {s}{s}", .{ line[0..end], if (end < line.len) "…" else "" });
            }
        }
        try w.print("\n\n{s}", .{text});
        try self.draft.appendSlice(self.alloc, out.written());
    }

    /// The comments finished since the last call, for the message editor. The
    /// caller owns the text.
    pub fn takeDraft(self: *Files) !?[]u8 {
        if (self.draft.items.len == 0) return null;
        return try self.draft.toOwnedSlice(self.alloc);
    }

    fn handleViewerKey(self: *Files, viewer: *Viewer, key: Key) Action {
        const a = self.arenaAlloc();
        if (self.comment) |*comment| {
            self.handleCommentKey(viewer, comment, key) catch {
                self.error_message = "Out of memory";
            };
            return .none;
        }
        // `takePendingLineNumber` (`src/viewer.ts:282-287`): digits before `G`.
        if (key == .char and key.char >= '0' and key.char <= '9' and !viewer.search_mode and !viewer.select) {
            const next = std.fmt.allocPrint(a, "{s}{c}", .{ viewer.pending_count, @as(u8, @intCast(key.char)) }) catch return .none;
            viewer.pending_count = next;
            return .none;
        }
        const shift_g = key == .char and key.char == 'G';
        const requested_line: ?usize = if (shift_g and viewer.pending_count.len > 0)
            std.fmt.parseInt(usize, viewer.pending_count, 10) catch null
        else
            null;
        if (!shift_g) viewer.pending_count = "";

        if (viewer.search_mode) {
            switch (key) {
                .char => |cp| {
                    if (cp == '/') {
                        viewer.search_query = "";
                        viewer.matches = &.{};
                    } else if (cp >= 0x20 and cp != 0x7f) {
                        var buf: [4]u8 = undefined;
                        const n = std.unicode.utf8Encode(cp, &buf) catch return .none;
                        const next = std.fmt.allocPrint(a, "{s}{s}", .{ viewer.search_query, buf[0..n] }) catch return .none;
                        viewer.search_query = next;
                        self.updateViewerSearch(viewer) catch {};
                    }
                },
                .enter => viewer.search_mode = false,
                .esc, .left => viewer.search_mode = false,
                .backspace => {
                    if (viewer.search_query.len > 0) {
                        var end = viewer.search_query.len;
                        while (end > 0 and (viewer.search_query[end - 1] & 0xC0) == 0x80) end -= 1;
                        if (end > 0) end -= 1;
                        viewer.search_query = a.dupe(u8, viewer.search_query[0..end]) catch return .none;
                        self.updateViewerSearch(viewer) catch {};
                    } else viewer.search_mode = false;
                },
                else => {},
            }
            return .none;
        }

        if (viewer.select) {
            switch (key) {
                .char => |cp| switch (cp) {
                    'j' => self.moveSelectEnd(viewer, 1),
                    'k' => self.moveSelectEnd(viewer, -1),
                    'g' => {
                        viewer.select_end = 0;
                        viewer.cursor = 0;
                    },
                    'G' => {
                        const last = self.viewerLineCount(viewer);
                        viewer.select_end = if (last > 0) last - 1 else 0;
                        viewer.cursor = viewer.select_end;
                    },
                    'v' => viewer.select = false,
                    'c' => self.openComment(false),
                    'C' => self.openComment(true),
                    else => {},
                },
                .down => self.moveSelectEnd(viewer, 1),
                .up => self.moveSelectEnd(viewer, -1),
                .page_down, .ctrl_d => {
                    const half = @max(1, viewer.height / 2);
                    var i: usize = 0;
                    while (i < half) : (i += 1) self.moveSelectEnd(viewer, 1);
                },
                .page_up, .ctrl_u => {
                    const half = @max(1, viewer.height / 2);
                    var i: usize = 0;
                    while (i < half) : (i += 1) self.moveSelectEnd(viewer, -1);
                },
                .esc, .left => viewer.select = false,
                else => {},
            }
            return .none;
        }

        switch (key) {
            .char => |cp| switch (cp) {
                '?' => {
                    viewer.full_help = !viewer.full_help;
                    self.clampViewerHeight(viewer);
                },
                'q' => return .close,
                'j' => self.moveViewerCursor(viewer, 1),
                'k' => self.moveViewerCursor(viewer, -1),
                'g' => {
                    viewer.cursor = 0;
                    self.ensureViewerCursor(viewer);
                },
                'G' => {
                    if (requested_line) |line| {
                        const last = self.viewerLineCount(viewer);
                        viewer.cursor = if (last == 0) 0 else @min(line -| 1, last - 1);
                    } else {
                        const last = self.viewerLineCount(viewer);
                        viewer.cursor = if (last == 0) 0 else last - 1;
                    }
                    self.ensureViewerCursor(viewer);
                },
                '+' , '=' => self.growViewer(viewer, 5),
                '-', '_' => self.shrinkViewer(viewer, 5),
                'y' => self.copyPath(viewer.node.path),
                'w' => {
                    viewer.wrap = !viewer.wrap;
                    self.ensureViewerCursor(viewer);
                },
                '/' => {
                    viewer.search_mode = true;
                    viewer.search_query = "";
                    viewer.matches = &.{};
                },
                'n' => self.jumpViewerMatch(viewer, 1),
                'N' => self.jumpViewerMatch(viewer, -1),
                // A placeholder has no source lines to select or to quote.
                'v' => if (viewer.raw != null) {
                    viewer.select = true;
                    viewer.select_start = viewer.cursor;
                    viewer.select_end = viewer.cursor;
                },
                'c' => if (viewer.raw != null) self.openComment(false),
                'C' => self.openComment(true),
                else => {},
            },
            .down => self.moveViewerCursor(viewer, 1),
            .up => self.moveViewerCursor(viewer, -1),
            .page_down, .ctrl_d => {
                self.moveViewerPage(viewer, 1);
            },
            .page_up, .ctrl_u => {
                self.moveViewerPage(viewer, -1);
            },
            .esc, .left => {
                if (viewer.search_query.len > 0) {
                    viewer.search_query = "";
                    viewer.matches = &.{};
                } else return .close;
            },
            else => {},
        }
        return .none;
    }

    fn moveSelectEnd(self: *Files, viewer: *Viewer, direction: isize) void {
        const last = self.viewerLineCount(viewer);
        if (last == 0) return;
        const current: isize = @intCast(viewer.select_end);
        var next = current + direction;
        if (next < 0) next = 0;
        if (next >= @as(isize, @intCast(last))) next = @as(isize, @intCast(last)) - 1;
        viewer.select_end = @intCast(next);
        viewer.cursor = viewer.select_end;
        self.ensureViewerCursor(viewer);
    }

    fn moveViewerCursor(self: *Files, viewer: *Viewer, direction: isize) void {
        const last = self.viewerLineCount(viewer);
        if (last == 0) return;
        const current: isize = @intCast(viewer.cursor);
        var next = current + direction;
        if (next < 0) next = 0;
        if (next >= @as(isize, @intCast(last))) next = @as(isize, @intCast(last)) - 1;
        viewer.cursor = @intCast(next);
        self.ensureViewerCursor(viewer);
    }

    fn moveViewerPage(self: *Files, viewer: *Viewer, direction: isize) void {
        const width = self.last_render_width;
        const half: isize = @intCast(@max(1, viewer.height / 2));
        const max_scroll = self.viewerTotalRows(viewer, width) -| viewer.height;
        const moved: isize = @as(isize, @intCast(viewer.scroll)) + direction * half;
        var scroll: usize = if (moved < 0) 0 else @intCast(@min(moved, @as(isize, @intCast(max_scroll))));
        // `moveViewportByRows` (`src/viewer.ts:321-327`): the viewport snaps to
        // a logical line and the cursor follows it when it would be offscreen.
        scroll = self.visualRowOf(viewer, self.logicalAtVisual(viewer, scroll, width), width);
        viewer.scroll = scroll;
        const first = self.firstVisualRow(viewer, viewer.cursor, width);
        if (first < viewer.scroll or first >= viewer.scroll + viewer.height) viewer.cursor = self.logicalAtVisual(viewer, viewer.scroll, width);
    }

    fn ensureViewerCursor(self: *Files, viewer: *Viewer) void {
        const width = self.last_render_width;
        const last = self.viewerLineCount(viewer);
        if (last > 0) viewer.cursor = @min(viewer.cursor, last - 1);
        const first = self.firstVisualRow(viewer, viewer.cursor, width);
        const rows = self.visualRowsFor(viewer, viewer.cursor, width);
        if (first < viewer.scroll) viewer.scroll = first;
        if (rows > 0 and first + rows > viewer.scroll + viewer.height) viewer.scroll = first + rows - viewer.height;
        const max_scroll = self.viewerTotalRows(viewer, width) -| viewer.height;
        viewer.scroll = @min(viewer.scroll, max_scroll);
    }

    fn updateViewerSearch(self: *Files, viewer: *Viewer) Allocator.Error!void {
        const ar = self.arenaAlloc();
        viewer.matches = &.{};
        viewer.match_index = 0;
        if (viewer.search_query.len == 0) return;
        var hits = std.ArrayListUnmanaged(usize).empty;
        defer hits.deinit(ar);
        if (viewer.raw) |raw| {
            var lines = std.mem.splitScalar(u8, raw, '\n');
            var index: usize = 0;
            while (lines.next()) |line| : (index += 1) {
                if (containsIgnoreCase(line, viewer.search_query)) try hits.append(ar, index);
            }
        }
        if (hits.items.len == 0) return;
        viewer.matches = try hits.toOwnedSlice(ar);
        viewer.cursor = viewer.matches[0];
        self.ensureViewerCursor(viewer);
    }

    fn jumpViewerMatch(self: *Files, viewer: *Viewer, direction: isize) void {
        if (viewer.matches.len == 0) return;
        const count: isize = @intCast(viewer.matches.len);
        const current: isize = @intCast(viewer.match_index);
        var next = current + direction;
        if (next < 0) next = count - 1;
        if (next >= count) next = 0;
        viewer.match_index = @intCast(next);
        viewer.cursor = viewer.matches[@intCast(next)];
        self.ensureViewerCursor(viewer);
    }

    fn copySelected(self: *Files) void {
        if (self.selectedNode()) |node| self.copyPath(node.path);
    }

    fn copyPath(self: *Files, path: []const u8) void {
        clipboard.writeText(self.alloc, path) catch return;
        self.copied_until = iog.unixMilli() + 3000;
    }

    fn pathCopied(self: *const Files) bool {
        return iog.unixMilli() < self.copied_until;
    }

    fn toggleChangedOnly(self: *Files) void {
        if (self.only_changed) {
            const was_expanded = self.changed_expanded;
            self.disableExpandedChanged();
            self.only_changed = was_expanded;
        } else {
            self.only_changed = true;
        }
        self.selected = 0;
    }

    fn toggleExpandedChanged(self: *Files) void {
        if (self.changed_expanded) {
            self.disableExpandedChanged();
            self.only_changed = false;
            self.selected = 0;
            return;
        }
        _ = self.refreshChanged(self.root);
        self.expandChangedDirs(self.root);
        self.changed_expanded = true;
        self.only_changed = true;
        self.selected = 0;
    }

    fn expandChangedDirs(self: *Files, node: *Node) void {
        if (!node.is_dir or !node.has_changed) return;
        if (!node.expanded) {
            node.expanded = true;
            self.expanded_by_changed.append(self.arenaAlloc(), node) catch {};
        }
        for (node.children.items) |child| self.expandChangedDirs(child);
    }

    fn disableExpandedChanged(self: *Files) void {
        if (!self.changed_expanded) return;
        for (self.expanded_by_changed.items) |node| node.expanded = false;
        self.expanded_by_changed = .empty;
        self.changed_expanded = false;
    }

    fn navigateToChange(self: *Files, direction: isize) void {
        _ = self.refreshChanged(self.root);
        var changed = std.ArrayListUnmanaged(*Node).empty;
        self.collectChanged(self.root, &changed);
        if (changed.items.len == 0) return;

        // `changedFiles = searchQuery ? allChangedFiles.filter(visiblePaths) :
        // allChangedFiles` (`src/browser.ts:1132-1143`).
        var usable = std.ArrayListUnmanaged(*Node).empty;
        defer usable.deinit(self.arenaAlloc());
        if (self.hasQuery()) {
            const count = self.countVisible();
            for (changed.items) |candidate| {
                var i: usize = 0;
                while (i < count) : (i += 1) {
                    const flat = self.nthVisible(i) orelse break;
                    if (flat.node == candidate) {
                        usable.append(self.arenaAlloc(), candidate) catch {};
                        break;
                    }
                }
            }
        } else {
            usable = changed;
        }
        if (usable.items.len == 0) return;

        const current = self.selectedNode();
        var current_index: ?usize = null;
        if (current) |node| {
            for (usable.items, 0..) |candidate, at| {
                if (candidate == node) current_index = at;
            }
        }
        const next: usize = if (current_index) |at| blk: {
            const moved: isize = @as(isize, @intCast(at)) + direction;
            if (moved < 0) break :blk usable.items.len - 1;
            break :blk @intCast(@mod(moved, @as(isize, @intCast(usable.items.len))));
        } else if (direction > 0) 0 else usable.items.len - 1;

        const target = usable.items[next];
        // `collapseAllExcept(root, ancestorSet)` then expand the target's
        // ancestors (`src/browser.ts:1161-1172`).
        var ancestors = std.ArrayListUnmanaged(*Node).empty;
        defer ancestors.deinit(self.arenaAlloc());
        var walker = target.parent;
        while (walker) |p| : (walker = p.parent) {
            ancestors.append(self.arenaAlloc(), p) catch {};
            if (p == self.root) break;
        }
        self.collapseAllExcept(self.root, ancestors.items);
        for (ancestors.items) |p| p.expanded = true;

        self.selected = 0;
        const after = self.countVisible();
        for (0..after) |i| {
            const flat = self.nthVisible(i) orelse break;
            if (flat.node == target) {
                self.selected = i;
                return;
            }
        }
    }

    fn collectChanged(self: *Files, node: *Node, out: *std.ArrayListUnmanaged(*Node)) void {
        if (!node.is_dir) {
            if (self.tracker.marked(node.path)) out.append(self.arenaAlloc(), node) catch {};
            return;
        }
        for (node.children.items) |child| self.collectChanged(child, out);
    }

    fn collapseAllExcept(self: *Files, node: *Node, keep: []const *Node) void {
        if (node.is_dir) {
            node.expanded = containsNode(keep, node);
            for (node.children.items) |child| self.collapseAllExcept(child, keep);
        }
    }

    fn growBrowser(self: *Files, amount: usize) void {
        const maximum = responsivePanelHeight(max_browser_height, max_browser_height, if (self.full_help) 10 else 9, self.last_terminal_rows, overlay_max_height_ratio);
        self.browser_height = @min(maximum, self.effectiveBrowserHeight() + amount);
    }

    fn shrinkBrowser(self: *Files, amount: usize) void {
        self.browser_height = @max(min_panel_height, self.effectiveBrowserHeight() -| amount);
    }

    fn clampBrowserHeight(self: *Files) void {
        const maximum = responsivePanelHeight(max_browser_height, max_browser_height, if (self.full_help) 10 else 9, self.last_terminal_rows, overlay_max_height_ratio);
        self.browser_height = @min(self.effectiveBrowserHeight(), maximum);
    }

    fn growViewer(self: *Files, viewer: *Viewer, amount: usize) void {
        const maximum = responsivePanelHeight(max_viewer_height, max_viewer_height, if (viewer.full_help) 9 else 8, self.last_terminal_rows, overlay_max_height_ratio);
        viewer.height = @min(maximum, self.effectiveViewerHeight(viewer) + amount);
        self.ensureViewerCursor(viewer);
    }

    fn shrinkViewer(self: *Files, viewer: *Viewer, amount: usize) void {
        viewer.height = @max(min_panel_height, self.effectiveViewerHeight(viewer) -| amount);
        self.ensureViewerCursor(viewer);
    }

    fn clampViewerHeight(self: *Files, viewer: *Viewer) void {
        const maximum = responsivePanelHeight(max_viewer_height, max_viewer_height, if (viewer.full_help) 9 else 8, self.last_terminal_rows, overlay_max_height_ratio);
        viewer.height = @min(self.effectiveViewerHeight(viewer), maximum);
    }

    // ── rendering ──────────────────────────────────────────────────────────

    pub fn render(self: *Files, frm: *Frame) !void {
        try self.renderArea(frm, 0, 0, frm.w, frm.h);
    }

    /// Paint the overlay inside `[ax, ay]` × `aw × ah`: the whole frame in the
    /// fullscreen TUI, the editor slot in a regular-mode document (`IR-4`).
    pub fn renderArea(self: *Files, frm: *Frame, ax: usize, ay: usize, aw: usize, ah: usize) !void {
        if (aw == 0 or ah == 0) return;
        self.last_terminal_rows = ah;
        self.last_render_width = overlayWidth(aw) -| 2;
        _ = self.scratch.reset(.retain_capacity);
        const a = self.scratch.allocator();
        _ = self.refreshChanged(self.root);
        self.selected = self.clampSelection();

        const width = overlayWidth(aw);
        const inner = width -| 2;
        const max_height = overlayMaxHeight(ah);
        const max_lines = max_height -| 4;
        if (width < 3 or ah < 5) return;

        var lines: []RLine = if (self.viewer != null)
            try self.renderViewer(a, inner, max_lines)
        else
            try self.renderBrowserArea(a, inner, max_lines);
        if (lines.len > max_lines) lines = lines[0..max_lines];

        const height = lines.len + 4;
        const x0 = ax + (aw -| width) / 2;
        const y0 = ay + (ah -| height) / 2;
        try self.paintFrame(frm, x0, y0, width, lines);
    }

    fn paintFrame(self: *Files, frm: *Frame, x0: usize, y0: usize, width: usize, lines: []const RLine) !void {
        const t = theme_mod.get();
        const inner = width -| 2;
        const border_style = Style{ .fg = t.border_muted };
        const accent_style = Style{ .fg = t.accent, .bold = true };
        const dim_style = Style{ .fg = t.dim };
        const text_style = Style{ .fg = t.text };
        const default_bg: Color = .{ .default = {} };

        try drawBorder(frm, x0, y0, width, .top, border_style);
        // ` Files — <root>[ activity][ Path copied] ` (`src/index.ts:205-223`).
        try fill(frm, x0 + 1, y0 + 1, inner, Style{ .bg = default_bg });
        var x = x0 + 1;
        const limit = x0 + 1 + inner;
        x += try drawText(frm, x, y0 + 1, limit, " Files ", accent_style);
        x += try drawText(frm, x, y0 + 1, limit, "— ", dim_style);
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        const raw_root = self.rootLabel(&root_buf);
        const safe_root = try sanitizeAlloc(self.scratch.allocator(), raw_root);
        const activity_label: []const u8 = if (self.scanning) "… scanning" else "";
        const copy_hint: []const u8 = if (self.pathCopied()) " Path copied" else "";
        const suffix_width = (if (activity_label.len > 0) displayWidth(activity_label) + 1 else 0) + displayWidth(copy_hint);
        const prefix_width = x - (x0 + 1);
        const available = (inner -| prefix_width) -| (1 + suffix_width);
        const root_text = try truncateTail(self.scratch.allocator(), safe_root, available);
        x += try drawText(frm, x, y0 + 1, limit, root_text, text_style);
        if (activity_label.len > 0) {
            x += try drawText(frm, x, y0 + 1, limit, " ", dim_style);
            x += try drawText(frm, x, y0 + 1, limit, activity_label, dim_style);
        }
        if (copy_hint.len > 0) x += try drawText(frm, x, y0 + 1, limit, copy_hint, dim_style);
        try drawBorderCell(frm, x0, y0 + 1, border_style);
        try drawBorderCell(frm, x0 + width - 1, y0 + 1, border_style);

        try drawBorder(frm, x0, y0 + 2, width, .middle, border_style);
        for (lines, 0..) |line, i| {
            const y = y0 + 3 + i;
            const row_bg: Color = if (line.selected) t.sel_bg else default_bg;
            try fill(frm, x0 + 1, y, inner, Style{ .bg = row_bg });
            const base = Style{
                .fg = switch (line.tone) {
                    .text => t.text,
                    .dim => t.dim,
                    .accent => t.accent,
                    .warning => t.warn,
                    .err => t.err,
                },
                .bg = row_bg,
            };
            const drawn = try drawText(frm, x0 + 1, y, x0 + 1 + inner, line.text, base);
            if (std.mem.indexOf(u8, line.text, " 🤖")) |at| {
                // `formatNodeStatus` paints the marker in `accent`
                // (`src/browser.ts:212-213`).
                const mx = x0 + 1 + displayWidth(line.text[0..at]);
                if (mx < x0 + 1 + inner) {
                    _ = try drawText(frm, mx, y, x0 + 1 + inner, " 🤖", Style{ .fg = t.accent, .bg = row_bg });
                }
            }
            _ = drawn;
            try drawBorderCell(frm, x0, y, border_style);
            try drawBorderCell(frm, x0 + width - 1, y, border_style);
        }
        try drawBorder(frm, x0, y0 + 3 + lines.len, width, .bottom, border_style);
    }

    fn renderBrowserArea(self: *Files, a: Allocator, width: usize, max_lines: usize) ![]RLine {
        if (!self.preview_enabled or width < min_preview_width) return self.renderBrowser(a, width, max_lines);

        // `renderBrowserWithPreview` (`src/browser.ts:1550-1581`): a 3:7 split,
        // a `│` separator, then the full-width footer.
        const tree_width = ((width - 1) * 3) / 10;
        const preview_width = width - tree_width - 1;
        const footer_lines: usize = if (self.full_help) 3 else 2;
        const tree = try self.renderBrowser(a, tree_width, max_lines);
        const footer = try self.renderBrowser(a, width, max_lines);
        const tree_content = tree[0..(tree.len -| footer_lines)];
        const preview = try self.renderPreview(a, preview_width, max_lines);
        const rows = @max(tree_content.len, preview.len);
        var out = std.ArrayListUnmanaged(RLine).empty;
        for (0..rows) |i| {
            const left_text = if (i < tree_content.len) tree_content[i].text else "";
            const right_text = if (i < preview.len) preview[i].text else "";
            const left_fit = try padTo(a, try truncatePlain(a, left_text, tree_width), tree_width);
            const right_fit = try padTo(a, try truncatePlain(a, right_text, preview_width), preview_width);
            try out.append(a, .{ .text = try std.fmt.allocPrint(a, "{s}│{s}", .{ left_fit, right_fit }) });
        }
        for (footer[(footer.len -| footer_lines)..]) |line| try out.append(a, line);
        return out.toOwnedSlice(a);
    }

    fn renderBrowser(self: *Files, a: Allocator, width: usize, max_lines: usize) ![]RLine {
        _ = max_lines;
        var out = std.ArrayListUnmanaged(RLine).empty;
        const browser_height = self.effectiveBrowserHeight();
        const count = self.countVisible();

        // Header (`src/browser.ts:1233-1259`).
        if (self.search_mode or self.hasQuery()) {
            const prefix: []const u8 = if (self.search_kind == .content) "@" else "/";
            const suffix: []const u8 = if (self.search_mode) "█" else "  (Esc clears)";
            try out.append(a, .{
                .text = try std.fmt.allocPrint(a, "  {s}{s}{s}", .{ prefix, self.search_query, suffix }),
                .tone = if (self.search_mode) .accent else .dim,
            });
        } else {
            var buf = std.ArrayListUnmanaged(u8).empty;
            if (self.root.line_count_complete) try buf.appendSlice(a, try std.fmt.allocPrint(a, " {d}L", .{self.root.total_lines}));
            if (self.partial) try buf.appendSlice(a, " [partial]");
            if (self.error_message) |message| try buf.appendSlice(a, try std.fmt.allocPrint(a, " [{s}]", .{message}));
            try out.append(a, .{ .text = try buf.toOwnedSlice(a), .tone = if (self.partial) .warning else .text });
        }
        try out.append(a, .{ .text = try repeat(a, "─", width), .tone = .dim });

        if (count == 0) {
            const empty = if (self.scanning)
                "  (loading...)"
            else if (self.hasQuery())
                try std.fmt.allocPrint(a, "  (no files matching '{s}')", .{self.search_query})
            else
                "  (no files)";
            try out.append(a, .{ .text = empty, .tone = .dim });
            var i: usize = 1;
            while (i < browser_height) : (i += 1) try out.append(a, .{ .text = "", .tone = .dim });
        } else {
            // `start = clamp(selected - floor(height/2), 0, count - height)`
            // (`src/browser.ts:1270-1274`).
            const start = @min(self.selected -| (browser_height / 2), count -| browser_height);
            const end = @min(count, start + browser_height);
            var i = start;
            while (i < end) : (i += 1) {
                const flat = self.nthVisible(i) orelse continue;
                try out.append(a, try self.browserRow(a, flat, width, i == self.selected));
            }
            const rendered = end - start;
            var pad: usize = rendered;
            while (pad < browser_height) : (pad += 1) try out.append(a, .{ .text = "", .tone = .dim });

            const pct: usize = if (count > 1) (self.selected * 100 + (count - 1) / 2) / (count - 1) else 100;
            try out.append(a, .{
                .text = try std.fmt.allocPrint(a, "  {d}/{d} ({d}%)", .{ self.selected + 1, count, pct }),
                .tone = .dim,
            });
        }

        try out.append(a, .{ .text = try repeat(a, "─", width), .tone = .dim });
        // Help (`src/browser.ts:1316-1327`). `p` toggles the preview only where
        // there is room for one.
        const changed: []const u8 = if (self.only_changed) " [changed only]" else "";
        const preview: []const u8 = if (self.last_render_width >= min_preview_width) "p: preview  " else "";
        if (self.search_mode) {
            try out.append(a, .{ .text = "Type to search  ↑↓: nav  Enter: confirm  Esc: cancel", .tone = .dim });
        } else if (self.full_help) {
            try out.append(a, .{ .text = "j/k/↑/↓: move  Enter: open  h/l←→: folder  PgUp/PgDn: page  c: changed only", .tone = .dim });
            try out.append(a, .{
                .text = try std.fmt.allocPrint(a, "C: expand  []: change  /:@ search  y: copy path  q/Esc: close  ?: hide  u: parent  .: root  {s}+/-: height{s}", .{ preview, changed }),
                .tone = .dim,
            });
        } else {
            try out.append(a, .{
                .text = try std.fmt.allocPrint(a, "c/C: changes  []: prev/next change  /: name  @: content  .: root  {s}y: copy path  ?: help{s}", .{ preview, changed }),
                .tone = .dim,
            });
        }
        return out.toOwnedSlice(a);
    }

    fn browserRow(self: *Files, a: Allocator, flat: Flat, width: usize, selected: bool) !RLine {
        const node = flat.node;
        const status: []const u8 = if (!node.is_dir and self.tracker.marked(node.path)) " 🤖" else "";
        const meta = self.nodeMeta(a, node) catch "";
        var prefix = std.ArrayListUnmanaged(u8).empty;
        var d: usize = 0;
        while (d < flat.depth) : (d += 1) try prefix.appendSlice(a, "  ");
        if (node.is_dir) {
            try prefix.appendSlice(a, if (node.expanded) "▾ " else "▸ ");
        } else {
            try prefix.appendSlice(a, "  ");
        }
        const symlink: []const u8 = if (node.is_symlink) " ↗" else "";
        const prefix_w = displayWidth(prefix.items);
        const status_w = displayWidth(status);
        const safe_meta = if (width -| prefix_w -| status_w >= 3) meta else "";
        const name_width = width -| prefix_w -| status_w -| displayWidth(safe_meta) -| displayWidth(symlink);
        const name = try sanitizeAlloc(a, node.name);
        const name_text = try truncatePlain(a, name, name_width);
        var line = std.ArrayListUnmanaged(u8).empty;
        try line.appendSlice(a, prefix.items);
        try line.appendSlice(a, name_text);
        try line.appendSlice(a, symlink);
        try line.appendSlice(a, status);
        try line.appendSlice(a, safe_meta);
        return .{
            .text = try truncatePlain(a, line.items, width),
            .tone = if (node.is_dir) .accent else .text,
            .selected = selected,
        };
    }

    fn nodeMeta(self: *Files, a: Allocator, node: *Node) ![]const u8 {
        _ = self;
        var parts = std.ArrayListUnmanaged(u8).empty;
        if (node.is_dir) {
            if (!node.expanded) {
                if (!node.line_count_complete and node.total_lines == 0) return "";
                if (node.total_lines > 0) try parts.appendSlice(a, try std.fmt.allocPrint(a, " {d}L", .{node.total_lines}));
            }
            return parts.toOwnedSlice(a);
        }
        if (node.line_count) |count| try parts.appendSlice(a, try std.fmt.allocPrint(a, " {d}L", .{count}));
        return parts.toOwnedSlice(a);
    }

    fn renderPreview(self: *Files, a: Allocator, width: usize, max_lines: usize) ![]RLine {
        const node = self.selectedNode() orelse return &.{};
        if (node.is_dir) {
            const lines = try a.alloc(RLine, 1);
            lines[0] = .{ .text = "Preview unavailable", .tone = .dim };
            return lines;
        }
        var viewer = try self.loadViewerWith(a, node);
        // The preview is read-only and starts at the top. `previewViewer`
        // renders the same header/rule/content/rule/footer shape and the
        // browser drops its last two lines (`src/browser.ts:1572`).
        viewer.height = @max(min_panel_height, max_lines -| 4);
        const lines = try self.renderViewerLines(a, &viewer, width);
        if (lines.len > 2) return lines[0 .. lines.len - 2];
        return lines;
    }

    fn renderViewer(self: *Files, a: Allocator, width: usize, max_lines: usize) ![]RLine {
        _ = max_lines;
        const viewer = if (self.viewer) |*v| v else return &.{};
        viewer.height = self.effectiveViewerHeight(viewer);
        return self.renderViewerLines(a, viewer, width);
    }

    fn renderViewerLines(self: *Files, a: Allocator, viewer: *Viewer, width: usize) ![]RLine {
        var out = std.ArrayListUnmanaged(RLine).empty;

        // Header (`src/viewer.ts:506-551`).
        const copy_hint: []const u8 = if (iog.unixMilli() < self.commented_until) " Comment added to your message" else if (self.pathCopied()) " Path copied" else "";
        const name = try sanitizeAlloc(a, viewer.node.name);
        var header = std.ArrayListUnmanaged(u8).empty;
        try header.appendSlice(a, try truncatePlain(a, name, width -| displayWidth(copy_hint)));
        try header.appendSlice(a, copy_hint);
        if (isMarkdownPath(viewer.node.name)) try header.appendSlice(a, " [RAW]");
        try header.appendSlice(a, if (viewer.wrap) " [WRAP]" else " [NO WRAP]");
        if (viewer.select) {
            const bounds = selectionBounds(viewer);
            try header.appendSlice(a, try std.fmt.allocPrint(a, " [SELECT {d}-{d}]", .{ bounds.start + 1, bounds.end + 1 }));
        }
        if (viewer.node.line_count) |count| try header.appendSlice(a, try std.fmt.allocPrint(a, " {d}L", .{count}));
        if (viewer.search_mode) {
            try header.appendSlice(a, try std.fmt.allocPrint(a, "  /{s}█", .{viewer.search_query}));
        } else if (viewer.search_query.len > 0) {
            const position = if (viewer.matches.len > 0)
                try std.fmt.allocPrint(a, "{d}/{d}", .{ viewer.match_index + 1, viewer.matches.len })
            else
                try a.dupe(u8, "0/0");
            try header.appendSlice(a, try std.fmt.allocPrint(a, "  /{s}  (Esc clears) [{s}]", .{ viewer.search_query, position }));
        }
        try out.append(a, .{ .text = try truncatePlain(a, header.items, width), .tone = .text });
        try out.append(a, .{ .text = try repeat(a, "─", width), .tone = .dim });

        // The numbered lines (`src/file-viewer.ts:206-214`, drawn at
        // `src/viewer.ts:699-721`).
        const total_rows = self.viewerTotalRows(viewer, width);
        const max_scroll = total_rows -| viewer.height;
        viewer.scroll = @min(viewer.scroll, max_scroll);
        var row: usize = 0;
        while (row < viewer.height) : (row += 1) {
            const visual = viewer.scroll + row;
            if (visual >= total_rows) {
                try out.append(a, .{ .text = "~", .tone = .dim });
                continue;
            }
            const flat = (try self.visualLine(a, viewer, visual, width)) orelse {
                try out.append(a, .{ .text = "~", .tone = .dim });
                continue;
            };
            var text = flat.text;
            var selected = false;
            if (viewer.select) {
                const bounds = selectionBounds(viewer);
                if (flat.logical >= bounds.start and flat.logical <= bounds.end) {
                    selected = true;
                    const marker: []const u8 = if (flat.logical == bounds.end) "▸" else "┃";
                    text = try replaceSeparator(a, text, marker);
                }
            } else if (flat.logical == viewer.cursor) {
                selected = true;
            }
            try out.append(a, .{ .text = text, .tone = .text, .selected = selected });
        }

        try out.append(a, .{ .text = try repeat(a, "─", width), .tone = .dim });
        // Footer (`src/viewer.ts:594-625`), with the keys this viewer has: the
        // package's diff, its Markdown rendering and its jump between changes
        // are not in the native one.
        if (self.comment) |*comment| {
            try out.append(a, .{ .text = try commentLine(a, viewer, comment, width), .tone = .accent });
            try out.append(a, .{ .text = "Enter: add to your message  Esc: cancel", .tone = .dim });
        } else if (viewer.select) {
            try out.append(a, .{ .text = "j/k or ↑/↓: extend  c: line comment  C: file comment  v/Esc: cancel", .tone = .dim });
        } else if (viewer.search_mode) {
            try out.append(a, .{ .text = "Type to search  Enter: confirm  Esc: cancel", .tone = .dim });
        } else if (viewer.raw == null) {
            try out.append(a, .{ .text = "C: file comment  y: copy path  +/-: height  q/Esc/←: back", .tone = .dim });
        } else if (viewer.full_help) {
            try out.append(a, .{ .text = "j/k/↑/↓: move  PgUp/PgDn/Ctrl-U/Ctrl-D: page  g/G: line  w: wrap  y: copy path", .tone = .dim });
            try out.append(a, .{ .text = "v: select  c: line comment  C: file comment  +/-: height  ?: hide  q/Esc/←: back", .tone = .dim });
        } else if (viewer.matches.len != 0) {
            try out.append(a, .{ .text = "/: search  n/N: match  v: select  c: comment  ?: help  q: back", .tone = .dim });
        } else {
            try out.append(a, .{ .text = "/: search  v: select  c: comment  y: copy path  ?: help  q: back", .tone = .dim });
        }
        return out.toOwnedSlice(a);
    }

    /// The comment's own row: what it is about, then the text with its cursor.
    /// A comment wider than the row shows the part around the cursor.
    fn commentLine(a: Allocator, viewer: *const Viewer, comment: *const Comment, width: usize) ![]const u8 {
        const label = if (comment.whole_file)
            "Comment on the file: "
        else if (viewer.select) blk: {
            const bounds = selectionBounds(viewer);
            break :blk if (bounds.start == bounds.end)
                try std.fmt.allocPrint(a, "Comment on line {d}: ", .{bounds.start + 1})
            else
                try std.fmt.allocPrint(a, "Comment on lines {d}-{d}: ", .{ bounds.start + 1, bounds.end + 1 });
        } else try std.fmt.allocPrint(a, "Comment on line {d}: ", .{viewer.cursor + 1});
        const text = comment.ed.text();
        const at = comment.ed.cursor();
        const room = width -| displayWidth(label) -| 1;
        const before = try truncateTail(a, text[0..at], room);
        const after = text[at..][0..fitWidth(text[at..], room -| displayWidth(before))];
        return std.fmt.allocPrint(a, "{s}{s}█{s}", .{ label, before, after });
    }

    const VisualLine = struct { text: []const u8, logical: usize };

    fn visualLine(self: *Files, a: Allocator, viewer: *Viewer, visual: usize, width: usize) !?VisualLine {
        _ = self;
        var seen: usize = 0;
        if (viewer.placeholder.len > 0) {
            for (viewer.placeholder, 0..) |line, logical| {
                if (seen == visual) return .{ .text = try truncatePlain(a, line, width), .logical = logical };
                seen += 1;
            }
            return null;
        }
        const raw = viewer.raw orelse return null;
        const content_width = width -| viewer.number_width -| 3;
        var lines = std.mem.splitScalar(u8, raw, '\n');
        var logical: usize = 0;
        while (lines.next()) |line| : (logical += 1) {
            const content = try sanitizeAlloc(a, line);
            const rows: usize = if (viewer.wrap and content_width > 0) visualRowCount(content, content_width) else 1;
            if (visual >= seen and visual < seen + rows) {
                const segment_index = visual - seen;
                const segment = if (viewer.wrap and content_width > 0)
                    sliceVisualSegment(content, segment_index, content_width)
                else
                    try truncatePlain(a, content, content_width);
                return .{ .text = try formatNumberedLine(a, viewer.number_width, logical, segment, segment_index > 0), .logical = logical };
            }
            seen += rows;
        }
        return null;
    }

    fn formatNumberedLine(a: Allocator, number_width: usize, logical: usize, segment: []const u8, continuation: bool) ![]const u8 {
        var out = std.ArrayListUnmanaged(u8).empty;
        if (continuation) {
            try out.appendSlice(a, try repeat(a, " ", number_width));
        } else {
            const label = try std.fmt.allocPrint(a, "{d}", .{logical + 1});
            const used = displayWidth(label);
            var pad = number_width -| used;
            while (pad > 0) : (pad -= 1) try out.append(a, ' ');
            try out.appendSlice(a, label);
        }
        try out.appendSlice(a, " │ ");
        try out.appendSlice(a, segment);
        return out.toOwnedSlice(a);
    }

    fn sliceVisualSegment(content: []const u8, index: usize, width: usize) []const u8 {
        var start: usize = 0;
        var segment: usize = 0;
        while (segment < index and start < content.len) : (segment += 1) {
            const take = fitWidth(content[start..], width);
            if (take == 0) break;
            start += take;
        }
        if (start >= content.len) return "";
        const take = fitWidth(content[start..], width);
        return content[start .. start + take];
    }

    fn viewerLineCount(self: *Files, viewer: *Viewer) usize {
        _ = self;
        if (viewer.placeholder.len > 0) return viewer.placeholder.len;
        const raw = viewer.raw orelse return 0;
        return lineCount(raw);
    }

    fn viewerTotalRows(self: *Files, viewer: *Viewer, width: usize) usize {
        _ = self;
        if (viewer.placeholder.len > 0) return viewer.placeholder.len;
        const raw = viewer.raw orelse return 0;
        const content_width = width -| viewer.number_width -| 3;
        var lines = std.mem.splitScalar(u8, raw, '\n');
        var total: usize = 0;
        while (lines.next()) |line| {
            total += if (viewer.wrap and content_width > 0) visualRowCount(line, content_width) else 1;
        }
        return total;
    }

    fn visualRowsFor(self: *Files, viewer: *Viewer, logical: usize, width: usize) usize {
        _ = self;
        if (viewer.placeholder.len > 0) return 1;
        const raw = viewer.raw orelse return 1;
        const content_width = width -| viewer.number_width -| 3;
        var lines = std.mem.splitScalar(u8, raw, '\n');
        var index: usize = 0;
        while (lines.next()) |line| : (index += 1) {
            if (index == logical) return if (viewer.wrap and content_width > 0) visualRowCount(line, content_width) else 1;
        }
        return 1;
    }

    fn firstVisualRow(self: *Files, viewer: *Viewer, logical: usize, width: usize) usize {
        var total: usize = 0;
        var index: usize = 0;
        while (index < logical) : (index += 1) total += self.visualRowsFor(viewer, index, width);
        return total;
    }

    fn logicalAtVisual(self: *Files, viewer: *Viewer, row: usize, width: usize) usize {
        var total: usize = 0;
        const count = self.viewerLineCount(viewer);
        var index: usize = 0;
        while (index < count) : (index += 1) {
            const rows = self.visualRowsFor(viewer, index, width);
            if (row < total + rows) return index;
            total += rows;
        }
        return if (count > 0) count - 1 else 0;
    }

    fn visualRowOf(self: *Files, viewer: *Viewer, logical: usize, width: usize) usize {
        return self.firstVisualRow(viewer, logical, width);
    }

    fn effectiveBrowserHeight(self: *Files) usize {
        const base = if (self.browser_height == 0)
            responsivePanelHeight(default_browser_height, max_browser_height, 9, self.last_terminal_rows, initial_panel_height_ratio)
        else
            self.browser_height;
        // The overlay is at most 95% of the terminal (`maxHeight: "95%"`);
        // the outer frame takes four rows and the browser's own chrome five
        // (or six with the expanded help).
        const chrome: usize = if (self.full_help) 10 else 9;
        const room = overlayMaxHeight(self.last_terminal_rows) -| chrome;
        return @max(min_panel_height, @min(base, room));
    }

    fn effectiveViewerHeight(self: *Files, viewer: *Viewer) usize {
        const base = if (viewer.height == 0)
            responsivePanelHeight(default_viewer_height, max_viewer_height, 8, self.last_terminal_rows, initial_panel_height_ratio)
        else
            viewer.height;
        // Viewer lines are header + rule + height + rule + footer, and the
        // outer frame adds four more rows. A comment and the expanded help
        // take two footer rows.
        const chrome: usize = if (viewer.full_help or self.comment != null) 10 else 9;
        const room = overlayMaxHeight(self.last_terminal_rows) -| chrome;
        return @max(min_panel_height, @min(base, room));
    }
};

const Bounds = struct { start: usize, end: usize };

fn selectionBounds(viewer: *const Viewer) Bounds {
    return .{
        .start = @min(viewer.select_start, viewer.select_end),
        .end = @max(viewer.select_start, viewer.select_end),
    };
}

const ResolveResult = union(enum) { path: []u8, err: []u8 };

/// `resolveInitialPath` (`src/index.ts:42-67`): empty is the run's cwd, `~`
/// and `~/x` use the home directory, and a bad path keeps the cwd but reports
/// the package's notice text.
fn resolveInitialPath(alloc: Allocator, arg: []const u8, cwd: []const u8, home: []const u8) Allocator.Error!ResolveResult {
    const trimmed = std.mem.trim(u8, arg, " \t\r\n");
    if (trimmed.len == 0) return .{ .path = try alloc.dupe(u8, cwd) };
    var candidate: []const u8 = trimmed;
    var owned: ?[]u8 = null;
    defer if (owned) |value| alloc.free(value);
    if (std.mem.eql(u8, candidate, "~")) {
        candidate = home;
    } else if (std.mem.startsWith(u8, candidate, "~/") or std.mem.startsWith(u8, candidate, "~\\")) {
        owned = try std.fs.path.join(alloc, &.{ home, candidate[2..] });
        candidate = owned.?;
    }
    const absolute = if (std.fs.path.isAbsolute(candidate))
        try alloc.dupe(u8, candidate)
    else
        try std.fs.path.resolve(alloc, &.{ cwd, candidate });
    errdefer alloc.free(absolute);
    const stat = iog.cwd().statFile(iog.get(), absolute, .{}) catch {
        const clean = try sanitizeTerminalLabel(alloc, absolute);
        defer alloc.free(clean);
        const message = try std.fmt.allocPrint(alloc, "{s} is not accessible", .{clean});
        alloc.free(absolute);
        return .{ .err = message };
    };
    if (stat.kind != .directory) {
        const clean = try sanitizeTerminalLabel(alloc, absolute);
        defer alloc.free(clean);
        const message = try std.fmt.allocPrint(alloc, "{s} is not a directory", .{clean});
        alloc.free(absolute);
        return .{ .err = message };
    }
    return .{ .path = absolute };
}

// ── text helpers ────────────────────────────────────────────────────────────

/// `sanitizeTerminalLabel` (`src/utils.ts:6-8`): control bytes become U+FFFD.
pub fn sanitizeTerminalLabel(a: Allocator, label: []const u8) Allocator.Error![]u8 {
    var out = std.ArrayListUnmanaged(u8).empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    while (i < label.len) {
        const n = std.unicode.utf8ByteSequenceLength(label[i]) catch {
            try out.appendSlice(a, "\u{FFFD}");
            i += 1;
            continue;
        };
        if (i + n > label.len) {
            try out.appendSlice(a, "\u{FFFD}");
            break;
        }
        const cp = std.unicode.utf8Decode(label[i .. i + n]) catch {
            try out.appendSlice(a, "\u{FFFD}");
            i += 1;
            continue;
        };
        if (cp < 0x20 or (cp >= 0x7f and cp <= 0x9f)) {
            try out.appendSlice(a, "\u{FFFD}");
        } else {
            try out.appendSlice(a, label[i .. i + n]);
        }
        i += n;
    }
    return out.toOwnedSlice(a);
}

fn sanitizeAlloc(a: Allocator, label: []const u8) Allocator.Error![]const u8 {
    return sanitizeTerminalLabel(a, label);
}

fn lessIgnoreCase(lhs: []const u8, rhs: []const u8) bool {
    const n = @min(lhs.len, rhs.len);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const a = std.ascii.toLower(lhs[i]);
        const b = std.ascii.toLower(rhs[i]);
        if (a != b) return a < b;
    }
    return lhs.len < rhs.len;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        var j: usize = 0;
        while (j < needle.len and std.ascii.toLower(haystack[i + j]) == std.ascii.toLower(needle[j])) : (j += 1) {}
        if (j == needle.len) return true;
    }
    return false;
}

fn containsNode(list: []const *Node, node: *Node) bool {
    for (list) |candidate| {
        if (candidate == node) return true;
    }
    return false;
}

fn displayWidth(text: []const u8) usize {
    return wc.strwidth(text);
}

/// `truncateToWidth(..., "…")` for a plain string.
fn truncatePlain(a: Allocator, text: []const u8, width: usize) Allocator.Error![]const u8 {
    if (width == 0) return "";
    if (displayWidth(text) <= width) return text;
    if (width == 1) return "…";
    var out = std.ArrayListUnmanaged(u8).empty;
    var col: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const n = std.unicode.utf8ByteSequenceLength(text[i]) catch break;
        if (i + n > text.len) break;
        const cp = std.unicode.utf8Decode(text[i .. i + n]) catch break;
        const cw = wc.wcwidth(cp);
        if (col + cw > width - 1) break;
        try out.appendSlice(a, text[i .. i + n]);
        col += cw;
        i += n;
    }
    try out.appendSlice(a, "…");
    return out.toOwnedSlice(a);
}

/// `truncatePathTail` (`src/index.ts:100-110`): keep the tail, prefix `…`.
fn truncateTail(a: Allocator, text: []const u8, width: usize) Allocator.Error![]const u8 {
    if (width == 0) return "";
    if (displayWidth(text) <= width) return text;
    if (width == 1) return "…";
    var start = text.len;
    var col: usize = 1; // the ellipsis
    while (start > 0) {
        var begin = start - 1;
        while (begin > 0 and (text[begin] & 0xC0) == 0x80) begin -= 1;
        const cp = std.unicode.utf8Decode(text[begin..start]) catch break;
        const cw = wc.wcwidth(cp);
        if (col + cw > width) break;
        col += cw;
        start = begin;
    }
    return std.fmt.allocPrint(a, "…{s}", .{text[start..]});
}

fn repeat(a: Allocator, text: []const u8, count: usize) Allocator.Error![]const u8 {
    var out = std.ArrayListUnmanaged(u8).empty;
    try out.ensureTotalCapacity(a, text.len * count);
    for (0..count) |_| try out.appendSlice(a, text);
    return out.toOwnedSlice(a);
}

fn padTo(a: Allocator, text: []const u8, width: usize) Allocator.Error![]const u8 {
    var out = std.ArrayListUnmanaged(u8).empty;
    try out.appendSlice(a, text);
    const used = displayWidth(text);
    var i = used;
    while (i < width) : (i += 1) try out.append(a, ' ');
    return out.toOwnedSlice(a);
}

fn fitWidth(text: []const u8, width: usize) usize {
    var col: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const n = std.unicode.utf8ByteSequenceLength(text[i]) catch break;
        if (i + n > text.len) break;
        const cp = std.unicode.utf8Decode(text[i .. i + n]) catch break;
        const cw = wc.wcwidth(cp);
        if (col + cw > width) break;
        col += cw;
        i += n;
    }
    return i;
}

fn visualRowCount(line: []const u8, width: usize) usize {
    if (width == 0) return 1;
    var rows: usize = 0;
    var rest = line;
    while (true) {
        const take = fitWidth(rest, width);
        rows += 1;
        if (take >= rest.len) break;
        rest = rest[take..];
        if (take == 0) break;
    }
    return @max(1, rows);
}

fn replaceSeparator(a: Allocator, text: []const u8, marker: []const u8) Allocator.Error![]const u8 {
    const at = std.mem.indexOf(u8, text, "│") orelse return text;
    var out = std.ArrayListUnmanaged(u8).empty;
    try out.appendSlice(a, text[0..at]);
    try out.appendSlice(a, marker);
    try out.appendSlice(a, text[at + "│".len ..]);
    return out.toOwnedSlice(a);
}

fn lineCount(text: []const u8) usize {
    var count: usize = 1;
    for (text) |byte| {
        if (byte == '\n') count += 1;
    }
    return count;
}

fn digits(value: usize) usize {
    var n: usize = 1;
    var v = value;
    while (v >= 10) : (v /= 10) n += 1;
    return n;
}

fn countLines(path: []const u8) ?usize {
    const stat = iog.cwd().statFile(iog.get(), path, .{}) catch return null;
    if (stat.size > max_line_count_bytes) return null;
    const bytes = readFileAlloc(std.heap.page_allocator, path, max_line_count_bytes) catch return null;
    defer std.heap.page_allocator.free(bytes);
    return lineCount(bytes);
}

fn fileSize(path: []const u8) ?usize {
    const stat = iog.cwd().statFile(iog.get(), path, .{}) catch return null;
    return stat.size;
}

fn readFileAlloc(a: Allocator, path: []const u8, max: usize) ![]u8 {
    const file = try iog.openFileAbsolute(path, .{});
    defer iog.close(file);
    return try iog.readFileAllocHandle(a, file, max);
}

fn unsafeFileKind(content: []const u8) ?[]const u8 {
    if (std.mem.indexOfScalar(u8, content, 0) != null) return "binary";
    if (!std.unicode.utf8ValidateSlice(content)) return "binary";
    var i: usize = 0;
    while (i < content.len) {
        const n = std.unicode.utf8ByteSequenceLength(content[i]) catch return "binary";
        if (i + n > content.len) return "binary";
        const cp = std.unicode.utf8Decode(content[i .. i + n]) catch return "binary";
        if (cp == '\r' and i + n < content.len and content[i + n] == '\n') {
            i += n;
            continue;
        }
        if ((cp < 0x20 and cp != '\t' and cp != '\n') or cp == 0x7f or (cp >= 0x80 and cp <= 0x9f)) return "terminal-control";
        i += n;
    }
    return null;
}

fn isMarkdownPath(path: []const u8) bool {
    return endsWithIgnoreCase(path, ".md");
}

fn endsWithIgnoreCase(path: []const u8, suffix: []const u8) bool {
    if (path.len < suffix.len) return false;
    return std.ascii.eqlIgnoreCase(path[path.len - suffix.len ..], suffix);
}

fn isImagePath(path: []const u8) bool {
    const extensions = [_][]const u8{ ".avif", ".bmp", ".gif", ".jpeg", ".jpg", ".png", ".svg", ".webp" };
    const base = std.fs.path.basename(path);
    for (extensions) |ext| {
        if (endsWithIgnoreCase(base, ext)) return true;
    }
    return false;
}

fn oneDecimalKiB(a: Allocator, size: usize) ![]const u8 {
    // `(size / 1024).toFixed(1)`.
    const tenths = (size *% 10 + 512) / 1024;
    return std.fmt.allocPrint(a, "{d}.{d}", .{ tenths / 10, tenths % 10 });
}

// ── frame helpers ───────────────────────────────────────────────────────────

const BorderKind = enum { top, middle, bottom };

fn drawBorder(frm: *Frame, x0: usize, y: usize, width: usize, kind: BorderKind, style: Style) !void {
    if (width < 2) return;
    const left: u21 = switch (kind) {
        .top => 0x250C, // ┌
        .middle => 0x251C, // ├
        .bottom => 0x2514, // └
    };
    const right: u21 = switch (kind) {
        .top => 0x2510, // ┐
        .middle => 0x2524, // ┤
        .bottom => 0x2518, // ┘
    };
    try frm.set(x0, y, left, style);
    var x = x0 + 1;
    while (x < x0 + width - 1) : (x += 1) try frm.set(x, y, 0x2500, style);
    try frm.set(x0 + width - 1, y, right, style);
}

fn drawBorderCell(frm: *Frame, x: usize, y: usize, style: Style) !void {
    try frm.set(x, y, 0x2502, style); // │
}

fn fill(frm: *Frame, x: usize, y: usize, width: usize, style: Style) !void {
    var i: usize = 0;
    while (i < width) : (i += 1) try frm.set(x + i, y, ' ', style);
}

/// Draw `text` into `[x, max)` and return the columns it took.
fn drawText(frm: *Frame, x: usize, y: usize, max: usize, text: []const u8, style: Style) !usize {
    var col = x;
    var i: usize = 0;
    while (i < text.len and col < max) {
        const n = std.unicode.utf8ByteSequenceLength(text[i]) catch break;
        if (i + n > text.len) break;
        const raw = std.unicode.utf8Decode(text[i .. i + n]) catch break;
        const cp: u21 = if (raw < 0x20 or (raw >= 0x7f and raw <= 0x9f)) 0xFFFD else raw;
        const cw = wc.wcwidth(cp);
        if (cw == 0) {
            i += n;
            continue;
        }
        if (col + cw > max) break;
        try frm.set(col, y, cp, style);
        col += cw;
        i += n;
    }
    return col - x;
}

fn overlayWidth(columns: usize) usize {
    const pct = (columns * 95) / 100;
    return @max(3, @min(pct, columns -| 2));
}

fn overlayMaxHeight(rows: usize) usize {
    const pct = (rows * 95) / 100;
    return @max(3, @min(pct, rows -| 2));
}

// ── tests ───────────────────────────────────────────────────────────────────

fn frameRowAlloc(a: Allocator, frm: *const Frame, row: usize) ![]u8 {
    var out = std.ArrayListUnmanaged(u8).empty;
    var x: usize = 0;
    while (x < frm.w) : (x += 1) {
        const cell = try frm.cell(x, row);
        if (cell.cp == frame_mod.Frame.wide_pad) continue;
        var buf: [4]u8 = undefined;
        const n = try std.unicode.utf8Encode(cell.cp, &buf);
        try out.appendSlice(a, buf[0..n]);
    }
    return out.toOwnedSlice(a);
}

fn findRow(frm: *const Frame, needle: []const u8) !?usize {
    var y: usize = 0;
    while (y < frm.h) : (y += 1) {
        const row = try frameRowAlloc(std.testing.allocator, frm, y);
        defer std.testing.allocator.free(row);
        if (std.mem.indexOf(u8, row, needle) != null) return y;
    }
    return null;
}

fn expectRow(frm: *const Frame, needle: []const u8) !usize {
    return (try findRow(frm, needle)) orelse {
        std.debug.print("P19: no row holds \"{s}\"; frame:\n", .{needle});
        var y: usize = 0;
        while (y < frm.h) : (y += 1) {
            const row = try frameRowAlloc(std.testing.allocator, frm, y);
            defer std.testing.allocator.free(row);
            std.debug.print("{s}\n", .{row});
        }
        return error.TestUnexpectedResult;
    };
}

fn p19Open(alloc: Allocator, tracker: *activity.Tracker, cwd: []const u8, arg: []const u8) !*Files {
    return switch (try Files.open(alloc, tracker, cwd, "/p19-home", arg)) {
        .files => |files| files,
        .err => |message| {
            alloc.free(message);
            return error.TestUnexpectedResult;
        },
    };
}

fn p19CountRowsWith(frm: *const Frame, needle: []const u8) !usize {
    var count: usize = 0;
    var y: usize = 0;
    while (y < frm.h) : (y += 1) {
        const row = try frameRowAlloc(std.testing.allocator, frm, y);
        defer std.testing.allocator.free(row);
        if (std.mem.indexOf(u8, row, needle) != null) count += 1;
    }
    return count;
}

test "P19 browser: the outer frame and tree rows match the package" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "alpha.txt", .data = "one\ntwo\nthree" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "beta.txt", .data = "beta" });
    try iog.makePath(tmp.dir, "sub");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "sub/nested.zig", .data = "const x = 1;" });
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);

    var tracker = activity.Tracker.init(alloc);
    defer tracker.deinit();
    tracker.setCwd(cwd);
    const files = try p19Open(alloc, &tracker, cwd, "");
    defer files.deinit();

    var frm = try Frame.init(alloc, 80, 30);
    defer frm.deinit(alloc);
    try files.render(&frm);

    // ` Files — <root>` (`src/index.ts:205-223`), inside `┌…┐` / `└…┘`.
    const header = try expectRow(&frm, " Files — ");
    const header_row = try frameRowAlloc(alloc, &frm, header);
    defer alloc.free(header_row);
    // `getRootPath` prints the root; a long path keeps its tail
    // (`src/index.ts:100-110`, `:197-201`).
    try std.testing.expect(std.mem.indexOf(u8, header_row, std.fs.path.basename(cwd)) != null);
    try std.testing.expectEqual(@as(usize, 1), try p19CountRowsWith(&frm, "┌"));
    try std.testing.expectEqual(@as(usize, 1), try p19CountRowsWith(&frm, "└"));
    // Directories first (`src/file-tree.ts:36-43`), then files by name.
    const sub = try expectRow(&frm, "▸ sub");
    const alpha = try expectRow(&frm, "alpha.txt");
    const beta = try expectRow(&frm, "beta.txt");
    try std.testing.expect(sub < alpha and alpha < beta);
    // A file's line count is ` {d}L` (`src/browser.ts:247-249`).
    const alpha_row = try frameRowAlloc(alloc, &frm, alpha);
    defer alloc.free(alpha_row);
    try std.testing.expect(std.mem.indexOf(u8, alpha_row, " 3L") != null);
    // The selected index and the package's help line.
    try std.testing.expect((try findRow(&frm, "  1/3 (0%)")) != null);
    try std.testing.expect((try findRow(&frm, "c/C: changes  []: prev/next change")) != null);
}

test "P19 browser: j/k navigation, Enter opens the viewer and q returns" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "alpha.txt", .data = "alpha" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "beta.txt", .data = "one\nbeta two\nthree" });
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);

    var tracker = activity.Tracker.init(alloc);
    defer tracker.deinit();
    tracker.setCwd(cwd);
    const files = try p19Open(alloc, &tracker, cwd, "");
    defer files.deinit();

    var frm = try Frame.init(alloc, 80, 30);
    defer frm.deinit(alloc);
    try files.render(&frm);
    try std.testing.expect((try findRow(&frm, "  1/2 (0%)")) != null);

    // `j` moves down (`src/browser.ts:1458-1464`).
    _ = files.handleKey(.{ .char = 'j' });
    try files.render(&frm);
    try std.testing.expect((try findRow(&frm, "  2/2 (100%)")) != null);
    _ = files.handleKey(.{ .char = 'k' });
    try files.render(&frm);
    try std.testing.expect((try findRow(&frm, "  1/2 (0%)")) != null);
    _ = files.handleKey(.{ .char = 'j' });

    // Enter opens the file (`src/browser.ts:1466-1475`).
    _ = files.handleKey(.enter);
    try files.render(&frm);
    try std.testing.expect((try findRow(&frm, "beta.txt")) != null);
    try std.testing.expect((try findRow(&frm, " [NO WRAP]")) != null);
    // `src/file-viewer.ts:206-214`: a right-aligned number, ` │ `, the text.
    try std.testing.expect((try findRow(&frm, "   1 │ one")) != null);
    try std.testing.expect((try findRow(&frm, "   2 │ beta two")) != null);
    // `j` moves the viewer cursor; `q` returns to the browser
    // (`src/viewer.ts:850-861`, `:820-831`).
    _ = files.handleKey(.{ .char = 'j' });
    _ = files.handleKey(.{ .char = 'q' });
    try std.testing.expect(files.viewer == null);
    try files.render(&frm);
    try std.testing.expect((try findRow(&frm, "  2/2 (100%)")) != null);
}

test "P19 browser: write and edit results show the package's robot marker" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "written.txt", .data = "x" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "edited.txt", .data = "y" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "read.txt", .data = "z" });
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);

    var tracker = activity.Tracker.init(alloc);
    defer tracker.deinit();
    tracker.setCwd(cwd);
    _ = try tracker.note("write", "{\"path\":\"written.txt\"}");
    _ = try tracker.note("edit", "{\"file\":\"edited.txt\"}");
    _ = try tracker.note("read", "{\"path\":\"read.txt\"}");

    const files = try p19Open(alloc, &tracker, cwd, "");
    defer files.deinit();
    var frm = try Frame.init(alloc, 80, 30);
    defer frm.deinit(alloc);
    try files.render(&frm);

    // `formatNodeStatus` (`src/browser.ts:211-213`): ` 🤖` on write/edit.
    const written = try frameRowAlloc(alloc, &frm, try expectRow(&frm, "written.txt"));
    defer alloc.free(written);
    try std.testing.expect(std.mem.indexOf(u8, written, "written.txt 🤖") != null);
    const edited = try frameRowAlloc(alloc, &frm, try expectRow(&frm, "edited.txt"));
    defer alloc.free(edited);
    try std.testing.expect(std.mem.indexOf(u8, edited, "edited.txt 🤖") != null);
    // A read result is tracked but is not marked by the package's tree.
    const read = try frameRowAlloc(alloc, &frm, try expectRow(&frm, "read.txt"));
    defer alloc.free(read);
    try std.testing.expect(std.mem.indexOf(u8, read, "🤖") == null);
}

test "P19 overlay: resize keeps the 95% box inside the terminal" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "a.txt", .data = "one\ntwo\nthree" });
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);

    var tracker = activity.Tracker.init(alloc);
    defer tracker.deinit();
    tracker.setCwd(cwd);
    const files = try p19Open(alloc, &tracker, cwd, "");
    defer files.deinit();

    var wide = try Frame.init(alloc, 120, 40);
    defer wide.deinit(alloc);
    try files.render(&wide);
    try std.testing.expect((try findRow(&wide, " Files — ")) != null);

    // `overlayOptions.width: "95%"`, `maxHeight: "95%"`, `margin: 1`
    // (`src/index.ts:225-232`): a narrow terminal shrinks the same box.
    var narrow = try Frame.init(alloc, 60, 18);
    defer narrow.deinit(alloc);
    try files.render(&narrow);
    const header = try expectRow(&narrow, " Files — ");
    try std.testing.expectEqual(@as(usize, 1), try p19CountRowsWith(&narrow, "┌"));
    try std.testing.expectEqual(@as(usize, 1), try p19CountRowsWith(&narrow, "└"));
    // 95% of 60 columns is 57, one cell of margin on each side.
    const top = try frameRowAlloc(alloc, &narrow, header - 1);
    defer alloc.free(top);
    const top_start = std.mem.indexOf(u8, top, "┌").?;
    const top_end = std.mem.indexOf(u8, top, "┐").? + "┐".len;
    try std.testing.expectEqual(@as(usize, 57), displayWidth(top[top_start..top_end]));
    // The bottom border is the last row of the box and still on screen.
    const bottom = try expectRow(&narrow, "└");
    try std.testing.expect(bottom < 18);
}

test "P19 viewer: PgDn scrolls, the cursor stays visible and wrap continues lines" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var content_buf: [4096]u8 = undefined;
    var writer = std.Io.Writer.fixed(&content_buf);
    var i: usize = 1;
    while (i <= 60) : (i += 1) try writer.print("line {d}\n", .{i});
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "long.txt", .data = writer.buffered() });
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);

    var tracker = activity.Tracker.init(alloc);
    defer tracker.deinit();
    tracker.setCwd(cwd);
    const files = try p19Open(alloc, &tracker, cwd, "");
    defer files.deinit();
    var frm = try Frame.init(alloc, 80, 30);
    defer frm.deinit(alloc);
    try files.render(&frm);
    _ = files.handleKey(.enter);
    try files.render(&frm);
    const viewer = &files.viewer.?;
    // `getResponsivePanelHeight(DEFAULT_VIEWER_HEIGHT, MAX_VIEWER_HEIGHT, 8)`
    // at 30 rows: floor(30 * 0.85) - 8 = 17.
    try std.testing.expectEqual(@as(usize, 17), viewer.height);
    // `PgDn` moves by half a page (`src/viewer.ts:870-897`).
    _ = files.handleKey(.page_down);
    try files.render(&frm);
    try std.testing.expect(viewer.scroll > 0);
    try std.testing.expect(viewer.cursor >= files.logicalAtVisual(viewer, viewer.scroll, 78));
    // `w` toggles wrapping (`src/viewer.ts:941-945`).
    _ = files.handleKey(.{ .char = 'w' });
    try files.render(&frm);
    try std.testing.expect(viewer.wrap);
    try std.testing.expect((try findRow(&frm, " [WRAP]")) != null);
}

test "P19 viewer: binary content shows the package's placeholder" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "blob.bin", .data = "a\x00b" });
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);

    var tracker = activity.Tracker.init(alloc);
    defer tracker.deinit();
    tracker.setCwd(cwd);
    const files = try p19Open(alloc, &tracker, cwd, "");
    defer files.deinit();
    var frm = try Frame.init(alloc, 80, 30);
    defer frm.deinit(alloc);
    try files.render(&frm);
    _ = files.handleKey(.enter);
    try files.render(&frm);
    // `unsafeFilePlaceholder` (`src/file-viewer.ts:111-115`).
    try std.testing.expect((try findRow(&frm, "Preview unavailable: binary file.")) != null);
    try std.testing.expect((try findRow(&frm, "Size: 0.0 KiB. Open the file externally to inspect it.")) != null);
}

test "P19 browser: filename search keeps its query and Esc clears before closing" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "alpha.txt", .data = "x" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "beta.txt", .data = "y" });
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);

    var tracker = activity.Tracker.init(alloc);
    defer tracker.deinit();
    tracker.setCwd(cwd);
    const files = try p19Open(alloc, &tracker, cwd, "");
    defer files.deinit();
    var frm = try Frame.init(alloc, 80, 30);
    defer frm.deinit(alloc);
    try files.render(&frm);

    // `/` enters search; `j`/`k` are text there (`src/browser.ts:1388-1420`).
    _ = files.handleKey(.{ .char = '/' });
    _ = files.handleKey(.{ .char = 'b' });
    _ = files.handleKey(.{ .char = 'e' });
    try files.render(&frm);
    try std.testing.expect((try findRow(&frm, "  /be█")) != null);
    try std.testing.expect((try findRow(&frm, "beta.txt")) != null);
    try std.testing.expect((try findRow(&frm, "alpha.txt")) == null);
    // Enter confirms; the query stays visible with the package's hint
    // (`src/browser.ts:1249-1253`).
    _ = files.handleKey(.enter);
    try files.render(&frm);
    try std.testing.expect((try findRow(&frm, "  /be  (Esc clears)")) != null);
    // The first Esc clears the retained query; the second closes
    // (`src/browser.ts:1363-1384`).
    try std.testing.expectEqual(Action.none, files.handleKey(.esc));
    try std.testing.expect(files.search_query.len == 0);
    try files.render(&frm);
    try std.testing.expect((try findRow(&frm, "alpha.txt")) != null);
    try std.testing.expectEqual(Action.close, files.handleKey(.esc));
}

test "P19 command: a bad path reports the package's notice and ~ opens home" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "plain.txt", .data = "x" });
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);

    var tracker = activity.Tracker.init(alloc);
    defer tracker.deinit();
    tracker.setCwd(cwd);

    // `resolveInitialPath` (`src/index.ts:42-67`): a missing path and a file
    // both come back as the package's error notice.
    const missing = switch (try Files.open(alloc, &tracker, cwd, "/p19-home", "/definitely/not/here")) {
        .files => |files| blk: {
            files.deinit();
            break :blk "";
        },
        .err => |message| message,
    };
    defer if (missing.len > 0) alloc.free(missing);
    try std.testing.expectEqualStrings("/definitely/not/here is not accessible", missing);

    const not_dir = switch (try Files.open(alloc, &tracker, cwd, "/p19-home", "plain.txt")) {
        .files => |files| blk: {
            files.deinit();
            break :blk "";
        },
        .err => |message| message,
    };
    defer if (not_dir.len > 0) alloc.free(not_dir);
    try std.testing.expect(std.mem.endsWith(u8, not_dir, "plain.txt is not a directory"));

    // `~` and `~/x` use the home directory.
    const home_open = switch (try Files.open(alloc, &tracker, cwd, cwd, "~")) {
        .files => |files| files,
        .err => return error.TestUnexpectedResult,
    };
    defer home_open.deinit();
    try std.testing.expectEqualStrings(cwd, home_open.root_path);
}

test "P19 paths: sanitization and tail truncation follow the package" {
    // `sanitizeTerminalLabel` (`src/utils.ts:6-8`): controls become U+FFFD.
    const clean = try sanitizeTerminalLabel(std.testing.allocator, "a\x1b[31mb\x7fc\xc2\x9bd");
    defer std.testing.allocator.free(clean);
    try std.testing.expectEqualStrings("a\u{FFFD}[31mb\u{FFFD}c\u{FFFD}d", clean);
    // `truncatePathTail` (`src/index.ts:100-110`).
    try std.testing.expectEqualStrings("/a/b/c", try truncateTail(std.testing.allocator, "/a/b/c", 10));
    const tail = try truncateTail(std.testing.allocator, "/a/b/c", 5);
    defer std.testing.allocator.free(tail);
    try std.testing.expectEqualStrings("…/b/c", tail);
}

/// Opens `name` of `cwd` in the viewer of a fresh browser.
fn viewerOn(files: *Files, frm: *Frame, name: []const u8) !void {
    try files.render(frm);
    for (0..files.countVisible()) |at| {
        if (!std.mem.eql(u8, files.nthVisible(at).?.node.name, name)) continue;
        files.selected = at;
        _ = files.handleKey(.enter);
        return files.render(frm);
    }
    return error.TestUnexpectedResult;
}

fn typeText(files: *Files, text: []const u8) void {
    for (text) |byte| _ = files.handleKey(.{ .char = byte });
}

fn expectDraft(files: *Files, want: []const u8) !void {
    const got = (try files.takeDraft()) orelse return error.TestUnexpectedResult;
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings(want, got);
}

test "VIEWER-COMMENT c drafts path:line, the quoted lines and the comment" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "src");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "src/main.zig", .data = "const a = 1;\r\nconst b = 2;\r\n\r\nconst c = 3;\r\n" });
    const long: [max_quoted_line - 1]u8 = comptime @splat('x');
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "!run.sh", .data = long ++ "\u{00e9}tail" });
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);
    const root = try std.fs.path.join(alloc, &.{ cwd, "src" });
    defer alloc.free(root);

    var tracker = activity.Tracker.init(alloc);
    defer tracker.deinit();
    tracker.setCwd(cwd);
    // The browser starts in a subdirectory: the path is still the one from the
    // run's directory, the one the model's tools take.
    const files = try p19Open(alloc, &tracker, cwd, "src");
    defer files.deinit();
    var frm = try Frame.init(alloc, 100, 30);
    defer frm.deinit(alloc);
    const path = "src" ++ std.fs.path.sep_str ++ "main.zig";

    try viewerOn(files, &frm, "main.zig");
    _ = try expectRow(&frm, "v: select  c: comment  y: copy path");
    _ = files.handleKey(.{ .char = 'j' });
    _ = files.handleKey(.{ .char = 'c' });
    // The viewer's own keys are letters of the comment now.
    typeText(files, "why q, not v?");
    try files.render(&frm);
    _ = try expectRow(&frm, "Comment on line 2: why q, not v?█");
    _ = try expectRow(&frm, "Enter: add to your message  Esc: cancel");
    try std.testing.expect((try files.takeDraft()) == null);
    _ = files.handleKey(.enter);
    try files.render(&frm);
    _ = try expectRow(&frm, "main.zig Comment added to your message");
    try expectDraft(files, path ++ ":2\n> const b = 2;\n\nwhy q, not v?");
    try std.testing.expect((try files.takeDraft()) == null);

    // A selection quotes every line of it, whichever way it was made, and a
    // paste goes into the comment.
    try std.testing.expect(!try files.paste("not a comment"));
    typeText(files, "Gkvkkc");
    try std.testing.expect(try files.paste("one\ntwo\x1b"));
    try files.render(&frm);
    _ = try expectRow(&frm, "Comment on lines 2-4: one two\u{FFFD}█");
    _ = files.handleKey(.enter);
    try std.testing.expect(!files.viewer.?.select);
    // Two comments made before the editor takes them are one draft.
    typeText(files, "Cread it all");
    _ = files.handleKey(.enter);
    try expectDraft(files, path ++ ":2-4\n> const b = 2;\n> \n> const c = 3;\n\none two\u{FFFD}\n\n" ++ path ++ "\n\nread it all");

    // Esc and an empty comment add nothing and leave the file open.
    typeText(files, "cnever mind");
    _ = files.handleKey(.esc);
    typeText(files, "c  ");
    _ = files.handleKey(.enter);
    try std.testing.expect(files.comment == null);
    try std.testing.expect(files.viewer != null);
    try std.testing.expect((try files.takeDraft()) == null);

    // A path that reads like a shell command does not start the message, and a
    // very long line is cut between characters.
    const top = try p19Open(alloc, &tracker, cwd, "");
    defer top.deinit();
    try viewerOn(top, &frm, "!run.sh");
    typeText(top, "chm");
    _ = top.handleKey(.enter);
    try expectDraft(top, "./!run.sh:1\n> " ++ long ++ "…\n\nhm");
}

test "VIEWER-KEYS the viewer's footer offers the keys it has" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "notes.md", .data = "# one\ntwo" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "blob.bin", .data = "a\x00b" });
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);
    var tracker = activity.Tracker.init(alloc);
    defer tracker.deinit();
    tracker.setCwd(cwd);
    const files = try p19Open(alloc, &tracker, cwd, "");
    defer files.deinit();
    var frm = try Frame.init(alloc, 100, 30);
    defer frm.deinit(alloc);

    const Case = struct { keys: []const u8, footer: []const []const u8 };
    try viewerOn(files, &frm, "notes.md");
    for ([_]Case{
        .{ .keys = "", .footer = &.{"/: search  v: select  c: comment  y: copy path  ?: help  q: back"} },
        .{ .keys = "?", .footer = &.{
            "j/k/↑/↓: move  PgUp/PgDn/Ctrl-U/Ctrl-D: page  g/G: line  w: wrap  y: copy path",
            "v: select  c: line comment  C: file comment  +/-: height  ?: hide  q/Esc/←: back",
        } },
        // `v` leaves the selection it opened, as the footer says.
        .{ .keys = "?v", .footer = &.{"j/k or ↑/↓: extend  c: line comment  C: file comment  v/Esc: cancel"} },
        .{ .keys = "v/two", .footer = &.{"Type to search  Enter: confirm  Esc: cancel"} },
    }) |case| {
        typeText(files, case.keys);
        try files.render(&frm);
        for (case.footer) |row| _ = try expectRow(&frm, row);
        try std.testing.expect((try findRow(&frm, "diff")) == null);
        try std.testing.expect((try findRow(&frm, "render")) == null);
    }
    // The match keys are offered once there is a match to go to.
    _ = files.handleKey(.enter);
    try files.render(&frm);
    _ = try expectRow(&frm, "/: search  n/N: match  v: select  c: comment  ?: help  q: back");
    _ = files.handleKey(.esc);
    _ = files.handleKey(.{ .char = 'q' });

    // A placeholder has no lines: a comment is about the file.
    try viewerOn(files, &frm, "blob.bin");
    _ = try expectRow(&frm, "C: file comment  y: copy path  +/-: height  q/Esc/←: back");
    typeText(files, "vc");
    try std.testing.expect(!files.viewer.?.select);
    try std.testing.expect(files.comment == null);
    typeText(files, "Cwhat is this?");
    _ = files.handleKey(.enter);
    try expectDraft(files, "blob.bin\n\nwhat is this?");
}
