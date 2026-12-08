//! Embedded changelog.
//!
//! Release builds embed CHANGELOG.md (markdown); dev builds embed raw VCS log
//! lines (`hash description`). Both formats are handled transparently.
const std = @import("std");
const build_options = @import("build_options");
const render = @import("../modes/tui/render.zig");
const theme = @import("../modes/tui/theme.zig");
const color_detect = @import("../modes/tui/color_detect.zig");
const wrap = @import("../modes/tui/wrap.zig");

pub const log = build_options.changelog;

/// True when the embedded log is markdown (starts with `# `).
const is_md = log.len >= 2 and log[0] == '#' and log[1] == ' ';

/// Return the portion of the embedded log newer than `last_id`.
///
/// For VCS logs, `last_id` is a short commit hash matched at line start.
/// For markdown logs, `last_id` is a version string matched inside `## [ver]`.
/// Returns empty on null/empty or when already at the newest entry.
/// Returns the full log when `last_id` is not found (treat as very old build).
pub fn entriesSince(last_id: ?[]const u8) []const u8 {
    const id = last_id orelse return "";
    if (id.len == 0) return "";

    if (is_md) return mdEntriesSince(id);
    return vcsEntriesSince(id);
}

/// The part of the embedded log this start has not shown before.
///
/// `last_id` is the build id the state file recorded at the last start and
/// `current_id` is this build's. The same build has nothing new to show: a
/// Debug build made with `-Dgit-hash` embeds CHANGELOG.md but records its
/// hash, which no `## [ver]` heading names, so `entriesSince` alone returned
/// the whole log on every start after the first.
pub fn entriesNewerThan(last_id: ?[]const u8, current_id: []const u8) []const u8 {
    if (last_id) |id| {
        if (std.mem.eql(u8, id, current_id)) return "";
    }
    return entriesSince(last_id);
}

fn vcsEntriesSince(hash: []const u8) []const u8 {
    var off: usize = 0;
    while (off < log.len) {
        const eol = std.mem.indexOfScalarPos(u8, log, off, '\n') orelse log.len;
        const line = log[off..eol];
        if (line.len >= hash.len and std.mem.startsWith(u8, line, hash)) {
            return if (off == 0) "" else log[0 .. off - 1];
        }
        off = eol + 1;
    }
    return log;
}

fn mdEntriesSince(ver: []const u8) []const u8 {
    // Find `## [ver]` — everything before that heading is newer.
    var off: usize = 0;
    while (off < log.len) {
        const eol = std.mem.indexOfScalarPos(u8, log, off, '\n') orelse log.len;
        const line = log[off..eol];
        if (isMdVersion(line, ver)) {
            return if (off == 0) "" else log[0..off];
        }
        off = eol + 1;
    }
    return log;
}

/// Check if a line is `## [ver]...`
fn isMdVersion(line: []const u8, ver: []const u8) bool {
    // "## [0.1.8] - ..."
    if (!std.mem.startsWith(u8, line, "## [")) return false;
    const rest = line[4..];
    if (!std.mem.startsWith(u8, rest, ver)) return false;
    if (rest.len <= ver.len) return false;
    return rest[ver.len] == ']';
}

/// Format the embedded log for display, up to `max_entries` meaningful lines.
/// Strips markdown headings and blank lines, prefixes each line with two spaces.
/// Returns owned slice. Caller frees.
pub fn formatForDisplay(alloc: std.mem.Allocator, max_entries: usize) ![]u8 {
    return formatSlice(alloc, log, max_entries);
}

/// Format a subset of the log (raw text).
pub fn formatRaw(alloc: std.mem.Allocator, raw: []const u8, max_entries: usize) ![]u8 {
    return formatSlice(alloc, raw, max_entries);
}

fn formatSlice(alloc: std.mem.Allocator, src: []const u8, max_entries: usize) ![]u8 {
    if (src.len == 0) return try alloc.dupe(u8, "No changes.");

    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);

    var count: usize = 0;
    var off: usize = 0;
    while (off < src.len and count < max_entries) {
        const eol = std.mem.indexOfScalarPos(u8, src, off, '\n') orelse src.len;
        const line = src[off..eol];
        off = eol + 1;

        // Skip blanks and top-level markdown headings
        if (line.len == 0) continue;
        if (is_md and std.mem.startsWith(u8, line, "# ")) continue;

        if (count > 0) try out.append(alloc, '\n');
        try out.appendSlice(alloc, "  ");
        try out.appendSlice(alloc, line);
        count += 1;
    }

    if (out.items.len == 0) return try alloc.dupe(u8, "No changes.");
    return try out.toOwnedSlice(alloc);
}

// ── Pi's `/changelog` document (UX-55) ────────────────────────────────

/// One `## x.y.z` entry of a changelog: the byte range of its heading line and
/// of the lines under it.
const EntryRange = struct { start: usize, end: usize };

/// The entries pi's `parseChangelog` keeps
/// (`pi-coding-agent/dist/utils/changelog.js`): a `## x.y.z` heading starts an
/// entry and every line up to the next `## ` belongs to it, the heading
/// included. A `## ` section that names no version (`## [Unreleased]`) closes
/// the open entry and is dropped, the way pi's `currentVersion = null` reset
/// does.
fn versionEntriesAlloc(alloc: std.mem.Allocator, src: []const u8) ![]EntryRange {
    var list: std.ArrayListUnmanaged(EntryRange) = .empty;
    errdefer list.deinit(alloc);
    var open: ?usize = null;
    var off: usize = 0;
    while (off < src.len) {
        const eol = std.mem.indexOfScalarPos(u8, src, off, '\n') orelse src.len;
        const line = std.mem.trimEnd(u8, src[off..eol], "\r");
        if (std.mem.startsWith(u8, line, "## ")) {
            if (open) |s| try list.append(alloc, .{ .start = s, .end = off });
            open = if (isVersionHeading(line)) off else null;
        }
        off = eol + 1;
    }
    if (open) |s| try list.append(alloc, .{ .start = s, .end = src.len });
    return list.toOwnedSlice(alloc);
}

/// pi's `line.match(/##\s+\[?(\d+)\.(\d+)\.(\d+)\]?/)` (`utils/changelog.js`).
fn isVersionHeading(line: []const u8) bool {
    if (!std.mem.startsWith(u8, line, "## ")) return false;
    var rest = std.mem.trimStart(u8, line[2..], " \t");
    if (rest.len > 0 and rest[0] == '[') rest = rest[1..];
    for (0..3) |i| {
        var d: usize = 0;
        while (d < rest.len and std.ascii.isDigit(rest[d])) d += 1;
        if (d == 0) return false;
        rest = rest[d..];
        if (i < 2) {
            if (rest.len == 0 or rest[0] != '.') return false;
            rest = rest[1..];
        }
    }
    return true;
}

/// pi's `/changelog` screen for a terminal `width` (UX-55).
///
/// `handleChangelogCommand` (`modes/interactive/interactive-mode.js:5643-5648`)
/// adds to the chat container
///
///     new Spacer(1)
///     new DynamicBorder()
///     new ThemedText(() => theme.bold(theme.fg("accent", "What's New")), 1, 0)
///     new Spacer(1)
///     new Markdown(changelogMarkdown, 1, 1, this.getMarkdownThemeWithSettings())
///     new DynamicBorder()
///
/// where `changelogMarkdown` is every entry of CHANGELOG.md in reverse file
/// order, oldest first, joined with a blank line — or
/// `No changelog entries found.` when the file has none (`:5634-5642`).
pub fn writePiDocument(alloc: std.mem.Allocator, out: *std.Io.Writer, width: usize) !void {
    return writePiDocumentFrom(alloc, out, width, log);
}

fn writePiDocumentFrom(alloc: std.mem.Allocator, out: *std.Io.Writer, width: usize, src: []const u8) !void {
    const w = if (width > 8) width else 8;
    // `Markdown(changelogMarkdown, 1, 1, …)`: `contentWidth = width - paddingX * 2`
    // and one column of margin on each side (`markdown.js:209`, `:253-262`).
    const content_w = if (w > 3) w - 2 else 1;

    var body: std.ArrayListUnmanaged(u8) = .empty;
    defer body.deinit(alloc);
    const entries = try versionEntriesAlloc(alloc, src);
    defer alloc.free(entries);
    if (entries.len == 0) {
        try appendDocLine(alloc, &body, "No changelog entries found.");
    } else {
        var i = entries.len;
        while (i > 0) {
            i -= 1; // `allEntries.reverse()`: the oldest entry comes first
            const e = entries[i];
            try renderMarkdown(alloc, &body, src[e.start..e.end], content_w);
            if (i > 0) try body.append(alloc, '\n'); // `.join("\n\n")`
        }
    }
    trimTrailingBlankRows(&body);

    const cap = color_detect.detect();
    try out.writeAll("\n"); // Spacer(1)
    try writeRule(out, w); // DynamicBorder
    try out.writeAll("\n");
    // `theme.bold(theme.fg("accent", "What's New"))` in pi's `ThemedText(…, 1, 0)`.
    var title_st = theme.get().style(.accent, .{});
    title_st.bold = true;
    try render.writeStyle(out, title_st, cap);
    try out.writeAll(" What's New");
    try render.writeStyle(out, .{}, cap);
    // `Spacer(1)` and the markdown's `paddingY = 1` above it.
    try out.writeAll("\n\n\n");
    try out.writeAll(body.items);
    if (body.items.len > 0) try out.writeAll("\n"); // markdown's bottom padding
    try writeRule(out, w); // DynamicBorder
    try out.writeAll("\n");
}

/// `DynamicBorder.render`: `"─".repeat(Math.max(1, width))`.
fn writeRule(out: *std.Io.Writer, width: usize) !void {
    var i: usize = 0;
    while (i < width) : (i += 1) try out.writeAll("\xe2\x94\x80");
}

/// One rendered row: the markdown's `leftMargin` column and the text.
fn appendDocLine(alloc: std.mem.Allocator, body: *std.ArrayListUnmanaged(u8), text: []const u8) !void {
    try body.append(alloc, ' ');
    try body.appendSlice(alloc, text);
    try body.append(alloc, '\n');
}

/// Drop the blank rows after the last markdown row: pi's `Markdown` adds its
/// own `paddingY` row, not the source's trailing blank lines.
fn trimTrailingBlankRows(body: *std.ArrayListUnmanaged(u8)) void {
    while (body.items.len > 0 and body.items[body.items.len - 1] == '\n') {
        const eol = body.items.len - 1;
        const prev = std.mem.lastIndexOfScalar(u8, body.items[0..eol], '\n');
        const start = if (prev) |p| p + 1 else 0;
        if (std.mem.trim(u8, body.items[start..eol], " ").len != 0) break;
        body.shrinkRetainingCapacity(start);
    }
}

fn headingLevel(line: []const u8) ?usize {
    var n: usize = 0;
    while (n < line.len and line[n] == '#') n += 1;
    if (n == 0 or n > 6) return null;
    if (n >= line.len or line[n] != ' ') return null;
    return n;
}

/// A wrapped continuation of the block above it.
fn isContinuation(line: []const u8) bool {
    if (!std.mem.startsWith(u8, line, "  ")) return false;
    return std.mem.trim(u8, line, " ").len != 0;
}

fn isBlockStart(line: []const u8) bool {
    return std.mem.startsWith(u8, line, "- ") or
        std.mem.startsWith(u8, line, "* ") or
        std.mem.startsWith(u8, line, "```") or
        std.mem.startsWith(u8, line, ">") or
        headingLevel(line) != null;
}

/// Render pi's constructed markdown (`changelogMarkdown`) to plain rows, the
/// way pi's markdown renderer draws it: a level-2 heading without its `#`s and
/// a level-3-or-deeper one with them (`markdown.js:362-385`), a bullet item at
/// `- ` with its continuation lines (`renderList`, `:619-663`), a paragraph
/// joined across its source lines, and inline code, bold and links as their
/// text (`:531-580`).
fn renderMarkdown(alloc: std.mem.Allocator, body: *std.ArrayListUnmanaged(u8), src: []const u8, width: usize) !void {
    if (width == 0) return;
    var lines: std.ArrayListUnmanaged([]const u8) = .empty;
    defer lines.deinit(alloc);
    var off: usize = 0;
    while (true) {
        const eol = std.mem.indexOfScalarPos(u8, src, off, '\n') orelse src.len;
        try lines.append(alloc, std.mem.trimEnd(u8, src[off..eol], " \t\r"));
        if (eol == src.len) break;
        off = eol + 1;
    }

    var i: usize = 0;
    var in_fence = false;
    while (i < lines.items.len) : (i += 1) {
        const raw = lines.items[i];
        if (std.mem.startsWith(u8, raw, "```")) {
            in_fence = !in_fence;
            continue;
        }
        if (in_fence) {
            try appendWrapped(alloc, body, raw, width, "", "");
            continue;
        }
        const stripped = std.mem.trimEnd(u8, raw, " ");
        if (stripped.len == 0) {
            try appendDocLine(alloc, body, "");
            continue;
        }
        if (headingLevel(stripped)) |level| {
            const text = std.mem.trimStart(u8, stripped[level..], " ");
            if (level >= 3) {
                // pi keeps the `#`s above level 2: `headingPrefix` and
                // `styledHeading = headingLevel >= 3 ? … : headingText`.
                const prefixed = try std.fmt.allocPrint(alloc, "{s} {s}", .{ stripped[0..level], text });
                defer alloc.free(prefixed);
                try appendInlineWrapped(alloc, body, prefixed, width, "", "");
            } else {
                try appendInlineWrapped(alloc, body, text, width, "", "");
            }
            // `if (nextTokenType && nextTokenType !== "space") lines.push("")`.
            if (i + 1 < lines.items.len and lines.items[i + 1].len != 0) {
                try appendDocLine(alloc, body, "");
            }
            continue;
        }
        if (std.mem.startsWith(u8, stripped, "- ") or std.mem.startsWith(u8, stripped, "* ")) {
            var text: std.ArrayListUnmanaged(u8) = .empty;
            defer text.deinit(alloc);
            try text.appendSlice(alloc, stripped[2..]);
            while (i + 1 < lines.items.len and isContinuation(lines.items[i + 1])) {
                i += 1;
                try text.append(alloc, ' ');
                try text.appendSlice(alloc, std.mem.trimStart(u8, lines.items[i], " "));
            }
            try appendInlineWrapped(alloc, body, text.items, width, "- ", "  ");
            continue;
        }
        var text: std.ArrayListUnmanaged(u8) = .empty;
        defer text.deinit(alloc);
        try text.appendSlice(alloc, stripped);
        while (i + 1 < lines.items.len and lines.items[i + 1].len != 0 and !isBlockStart(lines.items[i + 1])) {
            i += 1;
            try text.append(alloc, ' ');
            try text.appendSlice(alloc, std.mem.trimStart(u8, lines.items[i], " "));
        }
        try appendInlineWrapped(alloc, body, text.items, width, "", "");
    }
}

/// Inline markdown as its text: pi draws a code span as its content, a bold
/// run as its content and a link as its text followed by the URL when the two
/// differ (`markdown.js:531-580`).
fn inlineAlloc(alloc: std.mem.Allocator, src: []const u8) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < src.len) {
        if (src[i] == '`') {
            if (std.mem.indexOfScalarPos(u8, src, i + 1, '`')) |e| {
                try out.appendSlice(alloc, src[i + 1 .. e]);
                i = e + 1;
                continue;
            }
        }
        if (src[i] == '*' and i + 1 < src.len and src[i + 1] == '*') {
            if (std.mem.indexOfPos(u8, src, i + 2, "**")) |e| {
                try out.appendSlice(alloc, src[i + 2 .. e]);
                i = e + 2;
                continue;
            }
        }
        if (src[i] == '[') {
            if (std.mem.indexOfScalarPos(u8, src, i + 1, ']')) |rb| {
                if (rb + 1 < src.len and src[rb + 1] == '(') {
                    if (std.mem.indexOfScalarPos(u8, src, rb + 2, ')')) |rp| {
                        const text = src[i + 1 .. rb];
                        const href = src[rb + 2 .. rp];
                        try out.appendSlice(alloc, text);
                        if (!std.mem.eql(u8, text, href)) {
                            try out.appendSlice(alloc, " (");
                            try out.appendSlice(alloc, href);
                            try out.append(alloc, ')');
                        }
                        i = rp + 1;
                        continue;
                    }
                }
            }
        }
        try out.append(alloc, src[i]);
        i += 1;
    }
    return out.toOwnedSlice(alloc);
}

fn appendInlineWrapped(
    alloc: std.mem.Allocator,
    body: *std.ArrayListUnmanaged(u8),
    text: []const u8,
    width: usize,
    first_prefix: []const u8,
    cont_prefix: []const u8,
) !void {
    const plain = try inlineAlloc(alloc, text);
    defer alloc.free(plain);
    try appendWrapped(alloc, body, plain, width, first_prefix, cont_prefix);
}

fn appendWrapped(
    alloc: std.mem.Allocator,
    body: *std.ArrayListUnmanaged(u8),
    text: []const u8,
    width: usize,
    first_prefix: []const u8,
    cont_prefix: []const u8,
) !void {
    // pi wraps an item at `itemWidth = width - visibleWidth(firstPrefix)`
    // (`markdown.js:638`).
    const column = if (width > first_prefix.len) width - first_prefix.len else 1;
    var first = true;
    var any = false;
    var it = wrap.wrapIter(text, column);
    while (it.next()) |line| {
        any = true;
        try body.append(alloc, ' ');
        try body.appendSlice(alloc, if (first) first_prefix else cont_prefix);
        try body.appendSlice(alloc, line);
        try body.append(alloc, '\n');
        first = false;
    }
    if (!any) try appendDocLine(alloc, body, first_prefix);
}

// ── Tests ──────────────────────────────────────────────────────────────

const testing = std.testing;

test "entriesSince null returns empty" {
    try testing.expectEqualStrings("", entriesSince(null));
}

test "entriesSince empty id returns empty" {
    try testing.expectEqualStrings("", entriesSince(""));
}

test "entriesSince nonexistent id returns all" {
    const result = entriesSince("zzzzzzzz_no_match");
    try testing.expectEqualStrings(log, result);
}

test "entriesNewerThan: the build that already ran has nothing new" {
    // The int28 Windows gate: test 434 starts pz twice in one home, and the
    // second start printed the whole changelog over its startup header.
    try testing.expectEqualStrings("", entriesNewerThan("dev", "dev"));
    try testing.expectEqualStrings("", entriesNewerThan(null, "dev"));
    try testing.expectEqualStrings(entriesSince("zzzzzzzz_no_match"), entriesNewerThan("zzzzzzzz_no_match", "dev"));
}

test "formatForDisplay respects max_entries" {
    const result = try formatForDisplay(testing.allocator, 2);
    defer testing.allocator.free(result);
    var lines: usize = 1;
    for (result) |c| {
        if (c == '\n') lines += 1;
    }
    try testing.expect(lines <= 2);
}

test "formatRaw formats correctly" {
    const raw = "abc Fix thing\ndef Another fix";
    const result = try formatRaw(testing.allocator, raw, 10);
    defer testing.allocator.free(result);
    try testing.expect(std.mem.startsWith(u8, result, "  abc Fix thing"));
}

test "formatRaw empty returns no changes" {
    const result = try formatRaw(testing.allocator, "", 10);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("No changes.", result);
}

test "mdEntriesSince returns content before version" {
    const md = "## [Unreleased]\n### Added\n- Feature X\n\n## [0.2.0] - 2026-03-01\n### Fixed\n- Bug Y\n";
    // Simulate: find everything before [0.2.0]
    var off: usize = 0;
    var found: ?usize = null;
    while (off < md.len) {
        const eol = std.mem.indexOfScalarPos(u8, md, off, '\n') orelse md.len;
        const line = md[off..eol];
        if (isMdVersion(line, "0.2.0")) {
            found = off;
            break;
        }
        off = eol + 1;
    }
    try testing.expect(found != null);
    const before = md[0..found.?];
    try testing.expect(std.mem.indexOf(u8, before, "Feature X") != null);
    try testing.expect(std.mem.indexOf(u8, before, "Bug Y") == null);
}

test "isMdVersion matches exact version" {
    try testing.expect(isMdVersion("## [0.1.8] - 2026-02-23", "0.1.8"));
    try testing.expect(!isMdVersion("## [0.1.8] - 2026-02-23", "0.1.9"));
    try testing.expect(!isMdVersion("### Added", "0.1.8"));
    try testing.expect(!isMdVersion("## [0.1.80] - date", "0.1.8"));
}

/// UXR2-55: a rule of `n` cells.
fn testRule(buf: []u8, n: usize) ![]const u8 {
    var w = std.Io.Writer.fixed(buf);
    var k: usize = 0;
    while (k < n) : (k += 1) try w.writeAll("\xe2\x94\x80");
    return w.buffered();
}

test "UXR2-55 pi's /changelog document: rules, title, reversed entries" {
    // pi 1.4.0 (`modes/interactive/interactive-mode.js:5634-5650`):
    //   const changelogMarkdown = allEntries.length > 0
    //       ? allEntries.reverse().map((e) => normalizeChangelogLinks(e.content, e)).join("\n\n")
    //       : "No changelog entries found.";
    //   this.chatContainer.addChild(new Spacer(1));
    //   this.chatContainer.addChild(new DynamicBorder());
    //   this.chatContainer.addChild(new ThemedText(() => theme.bold(theme.fg("accent", "What's New")), 1, 0));
    //   this.chatContainer.addChild(new Spacer(1));
    //   this.chatContainer.addChild(new Markdown(changelogMarkdown, 1, 1, this.getMarkdownThemeWithSettings()));
    //   this.chatContainer.addChild(new DynamicBorder());
    const md = "# Changelog\n" ++
        "\n" ++
        "## [Unreleased]\n" ++
        "\n" ++
        "### Never shown\n" ++
        "- an unreleased entry\n" ++
        "\n" ++
        "## [0.2.0] - 2026-03-01\n" ++
        "### Fixed\n" ++
        "- Bug `Y` and [a doc](docs/x.md)\n" ++
        "\n" ++
        "## [0.1.0] - 2026-02-01\n" ++
        "### Added\n" ++
        "- Feature **X**\n";
    const alloc = testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writePiDocumentFrom(alloc, &out.writer, 40, md);
    const text = out.written();

    var rule_buf: [128]u8 = undefined;
    const rule = try testRule(&rule_buf, 40);
    // Spacer(1), then the first DynamicBorder across the terminal width.
    const first_rule = try std.fmt.allocPrint(alloc, "\n{s}\n", .{rule});
    defer alloc.free(first_rule);
    try testing.expect(std.mem.startsWith(u8, text, first_rule));
    // ThemedText(…, 1, 0): the title one column in, bold in the accent colour.
    try testing.expect(std.mem.indexOf(u8, text, "\x1b[0;1") != null);
    try testing.expect(std.mem.indexOf(u8, text, " What's New\x1b[0m\n") != null);
    // Spacer(1) and the markdown's `paddingY = 1`: two blank rows.
    try testing.expect(std.mem.indexOf(u8, text, " What's New\x1b[0m\n\n\n ") != null);
    // `.reverse()`: the oldest entry first. The `## ` section that names no
    // version is dropped (`parseChangelog`).
    const first_entry = std.mem.indexOf(u8, text, " [0.1.0] - 2026-02-01") orelse return error.TestUnexpectedResult;
    const last_entry = std.mem.indexOf(u8, text, " [0.2.0] - 2026-03-01") orelse return error.TestUnexpectedResult;
    try testing.expect(first_entry < last_entry);
    try testing.expect(std.mem.indexOf(u8, text, "Unreleased") == null);
    try testing.expect(std.mem.indexOf(u8, text, "Never shown") == null);
    // Markdown as pi draws it: the level-3 heading keeps its `#`s
    // (`markdown.js:380`), the bullet keeps `- `, and code, bold and a link
    // that differs from its text are their plain text (`:531-580`).
    try testing.expect(std.mem.indexOf(u8, text, "\n ### Fixed\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\n - Bug Y and a doc (docs/x.md)\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\n - Feature X\n") != null);
    // The closing DynamicBorder, one blank row under the last markdown row.
    const close = try std.fmt.allocPrint(alloc, "\n\n{s}\n", .{rule});
    defer alloc.free(close);
    try testing.expect(std.mem.endsWith(u8, text, close));
    // Nothing of pz's own `[What's New]` line.
    try testing.expect(std.mem.indexOf(u8, text, "[What's New]") == null);
}

test "UXR2-55 a changelog without versioned entries prints pi's line" {
    // `: "No changelog entries found.";` (`interactive-mode.js:5642`).
    const alloc = testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writePiDocumentFrom(alloc, &out.writer, 40, "# Changelog\n\n## [Unreleased]\n- wip\n");
    const text = out.written();
    try testing.expect(std.mem.indexOf(u8, text, "\n No changelog entries found.\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "wip") == null);
}

test "UXR2-55 the embedded changelog's document is pi's framed document" {
    // Content-agnostic: whichever log the build embedded, pi's six components
    // are there and pz's `[What's New]` line is not.
    const alloc = testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writePiDocument(alloc, &out.writer, 80);
    const text = out.written();
    var rule_buf: [256]u8 = undefined;
    const rule = try testRule(&rule_buf, 80);
    const first_rule = try std.fmt.allocPrint(alloc, "\n{s}\n", .{rule});
    defer alloc.free(first_rule);
    try testing.expect(std.mem.startsWith(u8, text, first_rule));
    const close = try std.fmt.allocPrint(alloc, "\n\n{s}\n", .{rule});
    defer alloc.free(close);
    try testing.expect(std.mem.endsWith(u8, text, close));
    try testing.expect(std.mem.indexOf(u8, text, " What's New\x1b[0m\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "[What's New]") == null);
}

test "UXR2-55 a version heading is pi's ##\\s+\\[?d+(\\.d+){2}" {
    try testing.expect(isVersionHeading("## [0.1.8] - 2026-02-23"));
    try testing.expect(isVersionHeading("## 0.2.0"));
    try testing.expect(isVersionHeading("## [Unreleased]") == false);
    try testing.expect(isVersionHeading("## [0.1] - date") == false);
    try testing.expect(isVersionHeading("### Added") == false);
}
