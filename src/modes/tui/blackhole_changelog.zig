//! The changelog viewer of the owner's `pi-blackhole` 0.5.3 package (row P17,
//! part D): `/blackhole changelog` (`src/commands/pi-vcc.ts:72-76`).
//!
//! The package reads `CHANGELOG.md` from its own root, parses the
//! Keep-a-Changelog entries, strips the inline markdown and shows the lines in
//! a scrollable frame (`src/changelog/changelog.ts:25-503`): ↑ ↓ scroll one
//! line, PgUp PgDn five, Esc and Ctrl+C close. In the bundled build the file is
//! inlined (`:36-40`); pz embeds the same bytes (`blackhole_changelog.md`, with
//! its provenance note).
//!
//! The parser and the line builder are replayed against the package's own
//! `parseChangelogEntries`, `entriesToPlainLines` and `stripMarkdownInline`
//! (`blackhole_changelog_oracle.json`).
const std = @import("std");
const box = @import("blackhole_box.zig");
const wrap = @import("wrap.zig");
const editor = @import("editor.zig");

const Allocator = std.mem.Allocator;
const Key = editor.Key;

/// The package's `CHANGELOG.md`, vendored byte for byte.
pub const text = @embedFile("blackhole_changelog.md");

/// `package.json`'s version, the title of the viewer (`changelog.ts:320-321`).
pub const package_version = "0.5.3";
pub const title = "pi-blackhole v" ++ package_version ++ " — Changelog";

/// `const PAGE = 5` (`changelog.ts:436`) and `PREFERRED_INNER_ROWS` (`:307`).
pub const page: usize = 5;
pub const preferred_inner_rows: usize = 45;
pub const minimum_inner_rows: usize = 14;
/// The hint line of the lazy viewer (`changelog.ts:464`).
pub const hint = "  ↑↓ scroll · PgUp/PgDn · Esc close";

pub const Section = struct {
    heading: []const u8,
    items: []const []const u8,
};

pub const Entry = struct {
    version: []const u8,
    date: ?[]const u8,
    sections: []const Section,
};

fn isWordByte(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '_';
}

/// Replace every `open <run> close`, `run` being one or more bytes that are
/// none of `excluded` (and no newline when `no_newline`), with the run:
/// `s.replace(/open([^excluded]+)close/g, "$1")`. Scanning continues after a
/// match; a failed attempt advances one byte, the way the regex engine does.
fn replaceDelimited(arena: Allocator, s: []const u8, open: []const u8, close: []const u8, excluded: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    outer: while (i < s.len) {
        if (std.mem.startsWith(u8, s[i..], open)) {
            var j = i + open.len;
            while (j < s.len and std.mem.indexOfScalar(u8, excluded, s[j]) == null) j += 1;
            if (j > i + open.len and std.mem.startsWith(u8, s[j..], close)) {
                try out.appendSlice(arena, s[i + open.len .. j]);
                i = j + close.len;
                continue :outer;
            }
        }
        try out.append(arena, s[i]);
        i += 1;
    }
    return out.items;
}

/// `s.replace(/\[([^\]]+)\]\([^)]+\)/g, "$1")`: a markdown link keeps its text.
fn replaceLinks(arena: Allocator, s: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '[') {
            var j = i + 1;
            while (j < s.len and s[j] != ']') j += 1;
            if (j > i + 1 and j < s.len and j + 1 < s.len and s[j + 1] == '(') {
                var k = j + 2;
                while (k < s.len and s[k] != ')') k += 1;
                if (k > j + 2 and k < s.len) {
                    try out.appendSlice(arena, s[i + 1 .. j]);
                    i = k + 1;
                    continue;
                }
            }
        }
        try out.append(arena, s[i]);
        i += 1;
    }
    return out.items;
}

/// `s.replace(/(?<!X)M([^M\n]+)M(?!X)/g, "$1")` for the single-character emphasis
/// markers: `*` (X is `*`) and `_` (X is a word character).
fn replaceEmphasis(arena: Allocator, s: []const u8, marker: u8, underscore: bool) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == marker) {
            const blocked_before = i > 0 and (if (underscore) isWordByte(s[i - 1]) else s[i - 1] == '*');
            if (!blocked_before) {
                var j = i + 1;
                while (j < s.len and s[j] != marker and s[j] != '\n') j += 1;
                if (j > i + 1 and j < s.len and s[j] == marker) {
                    const blocked_after = j + 1 < s.len and (if (underscore) isWordByte(s[j + 1]) else s[j + 1] == '*');
                    if (!blocked_after) {
                        try out.appendSlice(arena, s[i + 1 .. j]);
                        i = j + 1;
                        continue;
                    }
                }
            }
        }
        try out.append(arena, s[i]);
        i += 1;
    }
    return out.items;
}

/// `stripMarkdownInline` (`changelog.ts:129-148`): links, code, bold, italic,
/// strikethrough, in the package's order.
pub fn stripMarkdownInline(arena: Allocator, input: []const u8) Allocator.Error![]const u8 {
    var s = try replaceLinks(arena, input);
    s = try replaceDelimited(arena, s, "`", "`", "`");
    s = try replaceDelimited(arena, s, "***", "***", "*");
    s = try replaceDelimited(arena, s, "**", "**", "*");
    s = try replaceDelimited(arena, s, "__", "__", "_");
    s = try replaceEmphasis(arena, s, '*', false);
    s = try replaceEmphasis(arena, s, '_', true);
    s = try replaceDelimited(arena, s, "~~", "~~", "~");
    return s;
}

fn isWs(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r' or c == '\n' or c == 0x0b or c == 0x0c;
}

fn wsRun(s: []const u8, from: usize) usize {
    var n: usize = 0;
    while (from + n < s.len and isWs(s[from + n])) n += 1;
    return n;
}

/// `/^##\s+\[([^\]]+)\]\s*-?\s*(.*)\s*$/`: the version and the date.
fn matchVersion(line: []const u8) ?struct { version: []const u8, date: []const u8 } {
    if (!std.mem.startsWith(u8, line, "##")) return null;
    const ws = wsRun(line, 2);
    if (ws == 0) return null;
    var i = 2 + ws;
    if (i >= line.len or line[i] != '[') return null;
    i += 1;
    var j = i;
    while (j < line.len and line[j] != ']') j += 1;
    if (j == i or j >= line.len) return null;
    const version = line[i..j];
    var k = j + 1;
    k += wsRun(line, k);
    if (k < line.len and line[k] == '-') k += 1;
    k += wsRun(line, k);
    return .{ .version = version, .date = line[k..] };
}

/// `/^###\s+(.+)\s*$/`: a section heading.
fn matchSection(line: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, line, "###")) return null;
    const ws = wsRun(line, 3);
    if (ws == 0) return null;
    const rest = line[3 + ws ..];
    if (rest.len >= 1) return rest;
    if (ws >= 2) return line[line.len - 1 ..];
    return null;
}

/// `/^\s*-\s+(.*)\s*$/`: a bullet.
fn matchBullet(line: []const u8) ?[]const u8 {
    var i = wsRun(line, 0);
    if (i >= line.len or line[i] != '-') return null;
    i += 1;
    const ws = wsRun(line, i);
    if (ws == 0) return null;
    return line[i + ws ..];
}

fn trimWs(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n\x0b\x0c");
}

/// `/^\s{2,}\S/`.
fn isContinuation(raw: []const u8) bool {
    const ws = wsRun(raw, 0);
    return ws >= 2 and ws < raw.len;
}

/// `parseChangelogEntries` (`changelog.ts:177-238`): `## [version] - date`,
/// `### section`, `- bullet`, and indented continuation lines.
pub fn parseEntries(arena: Allocator, source: []const u8) Allocator.Error![]const Entry {
    var entries: std.ArrayList(Entry) = .empty;
    var cur_version: ?[]const u8 = null;
    var cur_date: ?[]const u8 = null;
    var sections: std.ArrayList(Section) = .empty;
    var section_heading: ?[]const u8 = null;
    var items: std.ArrayList([]const u8) = .empty;

    const Flush = struct {
        fn section(a: Allocator, secs: *std.ArrayList(Section), heading: ?[]const u8, its: *std.ArrayList([]const u8)) Allocator.Error!void {
            if (heading) |h| try secs.append(a, .{ .heading = h, .items = its.items });
            its.* = .empty;
        }
    };

    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |raw_line| {
        const raw = std.mem.trimEnd(u8, raw_line, "\r");
        if (matchVersion(raw)) |m| {
            if (cur_version) |v| {
                try Flush.section(arena, &sections, section_heading, &items);
                try entries.append(arena, .{ .version = v, .date = cur_date, .sections = sections.items });
                sections = .empty;
            }
            cur_version = trimWs(m.version);
            const date = trimWs(m.date);
            cur_date = if (date.len > 0) date else null;
            section_heading = null;
            items = .empty;
            continue;
        }
        if (cur_version == null) continue;
        if (matchSection(raw)) |heading| {
            try Flush.section(arena, &sections, section_heading, &items);
            section_heading = try stripMarkdownInline(arena, trimWs(heading));
            continue;
        }
        if (section_heading != null) {
            if (matchBullet(raw)) |bullet| {
                try items.append(arena, try stripMarkdownInline(arena, trimWs(bullet)));
                continue;
            }
            if (items.items.len > 0 and raw.len > 0 and isContinuation(raw) and !std.mem.startsWith(u8, raw, "##")) {
                const last = items.items.len - 1;
                items.items[last] = try std.fmt.allocPrint(arena, "{s} {s}", .{ items.items[last], try stripMarkdownInline(arena, trimWs(raw)) });
            }
        }
    }
    if (cur_version) |v| {
        try Flush.section(arena, &sections, section_heading, &items);
        try entries.append(arena, .{ .version = v, .date = cur_date, .sections = sections.items });
    }
    return entries.items;
}

/// `entriesToPlainLines` (`changelog.ts:244-268`): the display lines, unwrapped.
pub fn plainLines(arena: Allocator, entries: []const Entry) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (entries) |entry| {
        try out.append(arena, if (entry.date) |d|
            try std.fmt.allocPrint(arena, "## [{s}] - {s}", .{ entry.version, d })
        else
            try std.fmt.allocPrint(arena, "## [{s}]", .{entry.version}));
        try out.append(arena, "");
        if (entry.sections.len == 0) {
            try out.append(arena, "(no details)");
            try out.append(arena, "");
            continue;
        }
        for (entry.sections) |sec| {
            try out.append(arena, try std.fmt.allocPrint(arena, "### {s}", .{sec.heading}));
            if (sec.items.len == 0) {
                try out.append(arena, "(no items)");
            } else {
                for (sec.items) |item| try out.append(arena, try std.fmt.allocPrint(arena, "- {s}", .{item}));
            }
            try out.append(arena, "");
        }
    }
    return out.items;
}

/// `wrapLine(line, width)` (`frame.ts:78-91`): tabs become two spaces, the line
/// is word-wrapped to `width` columns.
fn wrapLine(arena: Allocator, line: []const u8, width: usize, out: *std.ArrayList([]const u8)) Allocator.Error!void {
    const safe = @max(1, width);
    var normalized = line;
    if (std.mem.indexOfScalar(u8, line, '\t') != null) normalized = try std.mem.replaceOwned(u8, arena, line, "\t", "  ");
    var it = wrap.wrapIter(normalized, safe);
    var any = false;
    while (it.next()) |row| {
        any = true;
        try out.append(arena, row);
    }
    if (!any) try out.append(arena, "");
}

/// `renderChangelogEntries` (`changelog.ts:274-303`): the lines wrapped to
/// `width`, a version header and a section heading in accent, a bullet's
/// continuation indented by two spaces.
pub fn renderLines(arena: Allocator, entries: []const Entry, width: usize) Allocator.Error![]const box.Row {
    const plain = try plainLines(arena, entries);
    var out: std.ArrayList(box.Row) = .empty;
    for (plain) |line| {
        var wrapped: std.ArrayList([]const u8) = .empty;
        if (std.mem.startsWith(u8, line, "## [")) {
            try wrapLine(arena, line, width, &wrapped);
            for (wrapped.items) |row| try out.append(arena, try box.single(arena, row, .accent_bold));
        } else if (std.mem.startsWith(u8, line, "### ")) {
            try wrapLine(arena, line, width, &wrapped);
            for (wrapped.items) |row| try out.append(arena, try box.single(arena, row, .accent));
        } else if (std.mem.startsWith(u8, line, "- ")) {
            try wrapLine(arena, line, width, &wrapped);
            for (wrapped.items, 0..) |row, i| {
                try out.append(arena, try box.single(arena, if (i == 0) row else try std.fmt.allocPrint(arena, "  {s}", .{row}), .text));
            }
        } else if (line.len == 0) {
            try out.append(arena, try box.single(arena, "", .text));
        } else {
            try wrapLine(arena, line, width, &wrapped);
            for (wrapped.items) |row| try out.append(arena, try box.single(arena, row, .text));
        }
    }
    return out.items;
}

pub const Outcome = enum { keep, close };

/// The viewer's state (`createLazyChangelogViewer`, `changelog.ts:427-492`).
pub const Viewer = struct {
    scroll: usize = 0,
    /// The height of the terminal, as `tui.terminal.rows`.
    terminal_rows: usize = 24,
    /// The width the last render wrapped to (`lastWidth`).
    last_width: usize = 80,
    entries: []const Entry,

    pub fn init(arena: Allocator) Allocator.Error!Viewer {
        return .{ .entries = try parseEntries(arena, text) };
    }

    fn innerRows(self: *const Viewer) usize {
        return box.responsiveInnerRows(self.terminal_rows, preferred_inner_rows, minimum_inner_rows);
    }

    /// The most the viewer can scroll: the wrapped lines less the visible window.
    fn maxScroll(self: *const Viewer, arena: Allocator) Allocator.Error!usize {
        const wrapped = try renderLines(arena, self.entries, box.frameContentWidth(self.last_width));
        const visible = @max(1, self.innerRows() -| 3);
        return wrapped.len -| visible;
    }

    /// `handleInput` (`changelog.ts:468-489`).
    pub fn handleKey(self: *Viewer, arena: Allocator, key: Key) Allocator.Error!Outcome {
        switch (key) {
            .up => self.scroll -|= 1,
            .down => self.scroll = @min(try self.maxScroll(arena), self.scroll + 1),
            .page_up => self.scroll -|= page,
            .page_down => self.scroll = @min(try self.maxScroll(arena), self.scroll + page),
            .esc, .ctrl_c => return .close,
            else => {},
        }
        return .keep;
    }

    /// `render(width)` (`changelog.ts:448-466`): the framed lines.
    pub fn render(self: *Viewer, arena: Allocator, width: usize) Allocator.Error![]box.Row {
        self.last_width = width;
        const inner = self.innerRows();
        const wrapped = try renderLines(arena, self.entries, box.frameContentWidth(width));
        const visible = @max(1, inner -| 3);
        const max_scroll = wrapped.len -| visible;
        self.scroll = @min(self.scroll, max_scroll);
        var body: std.ArrayList(box.Row) = .empty;
        if (self.scroll > 0) try body.append(arena, try box.single(arena, try std.fmt.allocPrint(arena, "  ↑ {d} earlier", .{self.scroll}), .dim));
        const end = @min(wrapped.len, self.scroll + visible);
        try body.appendSlice(arena, wrapped[self.scroll..end]);
        for (end - self.scroll..visible) |_| try body.append(arena, try box.single(arena, "", .text));
        if (self.scroll + visible < wrapped.len) {
            try body.append(arena, try box.single(arena, try std.fmt.allocPrint(arena, "  ↓ {d} more", .{wrapped.len - self.scroll - visible}), .dim));
        }
        try body.append(arena, try box.single(arena, "", .text));
        try body.append(arena, try box.single(arena, hint, .dim));
        return box.frame(arena, body.items, width, .{ .title = title, .fixed_inner_rows = inner });
    }
};

/// The changelog as plain text, for a run with no TUI: every display line.
pub fn plainText(arena: Allocator) Allocator.Error![]const u8 {
    const entries = try parseEntries(arena, text);
    return std.mem.join(arena, "\n", try plainLines(arena, entries));
}
