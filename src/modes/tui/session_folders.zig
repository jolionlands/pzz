//! One directory at a time for the command center's new-session picker.
const std = @import("std");
const iog = @import("iog");
const frame = @import("frame.zig");
const ui = @import("subagents_ui.zig");
const editor = @import("editor.zig");
const grapheme = @import("grapheme.zig");
const wc = @import("wcwidth.zig");
const sanitizeTerminalLabel = @import("files_widget.zig").sanitizeTerminalLabel;

fn pathText(text: []const u8) bool {
    const view = std.unicode.Utf8View.init(text) catch return false;
    var iter = view.iterator();
    while (iter.nextCodepoint()) |cp| {
        if (cp < 0x20 or (cp >= 0x7f and cp <= 0x9f)) return false;
    }
    return true;
}

const Name = struct {
    raw: []const u8,
    display: []const u8,

    fn init(a: std.mem.Allocator, raw: []const u8) !Name {
        return .{ .raw = raw, .display = if (pathText(raw)) raw else try sanitizeTerminalLabel(a, raw) };
    }
};

const Listing = struct {
    arena: std.heap.ArenaAllocator,
    path: Name,
    children: []const Name,

    fn load(alloc: std.mem.Allocator, path: []const u8) !Listing {
        var dir = try iog.cwd().openDir(iog.get(), path, .{ .iterate = true });
        defer dir.close(iog.get());
        var arena = std.heap.ArenaAllocator.init(alloc);
        errdefer arena.deinit();
        const a = arena.allocator();
        const absolute = try dir.realPathFileAlloc(iog.get(), ".", a);
        var children: std.ArrayList(Name) = .empty;
        var iter = dir.iterate();
        while (try iter.next(iog.get())) |entry| {
            switch (entry.kind) {
                .directory => {},
                .sym_link, .unknown => {
                    const stat = dir.statFile(iog.get(), entry.name, .{}) catch |err| switch (err) {
                        error.FileNotFound, error.AccessDenied, error.SymLinkLoop => continue,
                        else => return err,
                    };
                    if (stat.kind != .directory) continue;
                },
                else => continue,
            }
            try children.append(a, try Name.init(a, try a.dupe(u8, entry.name)));
        }
        std.mem.sortUnstable(Name, children.items, {}, alphabetic);
        return .{ .arena = arena, .path = try Name.init(a, absolute), .children = children.items };
    }

    fn alphabetic(_: void, a: Name, b: Name) bool {
        return switch (std.ascii.orderIgnoreCase(a.raw, b.raw)) {
            .lt => true,
            .gt => false,
            .eq => std.mem.lessThan(u8, a.raw, b.raw),
        };
    }

    fn firstChild(self: Listing) usize {
        return 1 + @as(usize, @intFromBool(std.fs.path.dirname(self.path.raw) != null));
    }

    fn label(self: Listing, index: usize) []const u8 {
        if (index == 0) return "Start session here";
        if (index < self.firstChild()) return "..";
        return self.children[index - self.firstChild()].display;
    }
};

pub const Picker = struct {
    listing: ?Listing = null,
    selected: usize = 0,
    first: usize = 0,
    page: usize = 1,
    problem: ?anyerror = null,
    address: ?editor.Editor = null,

    pub fn deinit(self: *Picker) void {
        if (self.listing) |*listing| listing.arena.deinit();
        if (self.address) |*field| field.deinit();
    }

    pub fn cancelAddress(self: *Picker) bool {
        if (self.address) |*field| field.deinit() else return false;
        self.address = null;
        self.problem = null;
        return true;
    }

    pub fn paste(self: *Picker, text: []const u8) !void {
        const field = if (self.address) |*field| field else return;
        if (!pathText(text)) {
            self.problem = error.InvalidPathText;
            return;
        }
        try field.insertSlice(text);
        self.problem = null;
    }

    pub fn open(self: *Picker, alloc: std.mem.Allocator, path: []const u8) !void {
        const listing = Listing.load(alloc, path) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => {
                self.problem = err;
                return;
            },
        };
        self.deinit();
        self.* = .{ .listing = listing };
    }

    pub fn keypress(self: *Picker, alloc: std.mem.Allocator, key: editor.Key) !?[]const u8 {
        if (self.address) |*field| {
            switch (key) {
                .enter => {
                    var path = field.text();
                    // Explorer's Copy as path encloses the full path in quotes.
                    if (path.len >= 2 and path[0] == '"' and path[path.len - 1] == '"')
                        path = path[1 .. path.len - 1];
                    if (!std.fs.path.isAbsolute(path)) {
                        self.problem = error.RelativeFolderPath;
                        return null;
                    }
                    try self.open(alloc, path);
                },
                .char => |cp| {
                    if (cp >= 0x20 and (cp < 0x7f or cp > 0x9f)) {
                        _ = try field.apply(key);
                        self.problem = null;
                    }
                },
                .backspace, .delete, .left, .right, .home, .end, .ctrl_u => {
                    _ = try field.apply(key);
                    self.problem = null;
                },
                else => {},
            }
            return null;
        }
        if (key == .char and key.char == 'p') {
            self.address = editor.Editor.init(alloc);
            self.problem = null;
            return null;
        }
        const listing = self.listing orelse return null;
        const last = listing.firstChild() + listing.children.len - 1;
        switch (key) {
            .up => self.selected -|= 1,
            .down => self.selected = @min(last, self.selected + 1),
            .page_up => self.selected -|= self.page,
            .page_down => self.selected = @min(last, self.selected +| self.page),
            .home => self.selected = 0,
            .end => self.selected = last,
            .enter => {
                if (self.selected == 0) return listing.path.raw;
                if (self.selected < listing.firstChild()) {
                    try self.open(alloc, std.fs.path.dirname(listing.path.raw).?);
                } else {
                    const name = listing.children[self.selected - listing.firstChild()].raw;
                    const child = try std.fs.path.join(alloc, &.{ listing.path.raw, name });
                    defer alloc.free(child);
                    try self.open(alloc, child);
                }
            },
            else => {},
        }
        return null;
    }

    /// The caller has cleared and clipped the frame to this rectangle.
    pub fn render(self: *Picker, frm: *frame.Frame, x: usize, y: usize, right: usize, bottom: usize) !void {
        _ = try ui.put(frm, x, y, right, if (self.address != null) "Folder path" else "New session", ui.style(.bold));
        const height = bottom - y;
        if (height == 1) return;
        if (self.address) |*field| {
            try drawAddress(frm, x, y + 1, right, field);
        } else if (self.listing) |listing| {
            const show_path = height >= 4;
            if (show_path) _ = try ui.put(frm, x, y + 1, right, listing.path.display, ui.style(.accent));
            const top = y + 1 + @intFromBool(show_path);
            const end = bottom - @intFromBool(height >= 3);
            self.page = @max(1, end - top);
            self.first = @min(self.first, self.selected);
            if (self.selected - self.first >= self.page) self.first = self.selected - self.page + 1;
            const count = @min(end - top, listing.firstChild() + listing.children.len - self.first);
            for (self.first..self.first + count, top..) |idx, line| {
                const active = idx == self.selected;
                const style = if (active) frame.Style{ .inverse = true, .bold = true } else ui.style(.text);
                if (active) for (x..right) |col| try frm.set(col, line, ' ', style);
                _ = try ui.put(frm, x, line, right, if (active) "› " else "  ", style);
                _ = try ui.put(frm, x + 2, line, right, listing.label(idx), style);
            }
        }
        if (self.problem) |err| {
            var buf: [160]u8 = undefined;
            const message = switch (err) {
                error.RelativeFolderPath => "Enter an absolute folder path",
                error.InvalidPathText => "Paste a single-line folder path",
                else => try std.fmt.bufPrint(&buf, "Cannot open folder ({s})  {s}", .{ @errorName(err), if (self.address != null) "Esc back" else "p path   Esc back" }),
            };
            _ = try ui.put(frm, x, bottom - 1, right, message, ui.style(.accent));
        } else if (height >= 3) {
            const hint = if (self.address != null) "Enter browse   Esc back" else "p path   ↑↓ move   Enter select   Esc back";
            _ = try ui.put(frm, x, bottom - 1, right, hint, ui.style(.muted));
        }
    }
};

fn drawAddress(frm: *frame.Frame, x: usize, y: usize, right: usize, field: *const editor.Editor) !void {
    const text = field.text();
    var before = text[0..field.cur];
    const next = grapheme.clusterAfter(text, field.cur);
    const cursor = if (next == field.cur) " " else text[field.cur..next];
    const space = (right - x) -| @max(1, wc.strwidth(cursor));
    var cols = wc.strwidth(before);
    while (cols > space) {
        const end = grapheme.clusterEnd(before, 0);
        cols -= wc.strwidth(before[0..end]);
        before = before[end..];
    }
    var col = x + try ui.put(frm, x, y, right, before, ui.style(.text));
    col += try ui.put(frm, col, y, right, cursor, .{ .inverse = true });
    _ = try ui.put(frm, col, y, right, text[next..], ui.style(.text));
}

test "command center folder labels preserve filesystem bytes while painting controls safely" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const raw = "ab\x1b\xc2\x9b\xffc";
    const name = try Name.init(arena.allocator(), raw);
    try std.testing.expectEqualStrings(raw, name.raw);
    try std.testing.expectEqualStrings("ab\u{fffd}\u{fffd}\u{fffd}c", name.display);
}
