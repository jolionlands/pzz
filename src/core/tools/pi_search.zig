//! Slice C shared pieces of the Pi-profile `ls`, `grep` and `find` tools: the streaming port of Pi's
//! `truncateHead` (`dist/core/tools/truncate.js:55-118`), which the three tools apply to their
//! `\n`-joined rows with `maxLines: Number.MAX_SAFE_INTEGER` (only the byte limit can fire).
const std = @import("std");
const pi_exec = @import("pi_exec.zig");

const Allocator = std.mem.Allocator;

/// `truncateHead(rows.join("\n"), { maxLines: MAX_SAFE_INTEGER })`, computed as the rows stream in.
///
/// The result depends only on the total byte count, the number of `\n`, whether the text ends with
/// `\n`, the byte length of the first line, and the first `max_bytes + 1` bytes (the greedy prefix of
/// whole lines lies inside them, and the byte after the limit says whether a line ends exactly there).
/// So memory stays O(max_bytes) whatever the number of rows. A row that contains `\n` counts as several
/// lines: Pi counts the lines of the joined text, so this scans bytes instead of counting calls.
pub const HeadAccumulator = struct {
    alloc: Allocator,
    max_bytes: usize = pi_exec.default_max_bytes,
    /// The first `max_bytes + 1` bytes of the joined text.
    head: std.ArrayList(u8) = .empty,
    total_bytes: usize = 0,
    newlines: usize = 0,
    first_line_bytes: usize = 0,
    seen_newline: bool = false,
    last_newline: bool = false,
    rows: usize = 0,

    pub fn deinit(self: *HeadAccumulator) void {
        self.head.deinit(self.alloc);
        self.* = undefined;
    }

    /// One row; a `\n` separator precedes every row but the first.
    pub fn appendRow(self: *HeadAccumulator, row: []const u8) Allocator.Error!void {
        if (self.rows > 0) try self.append("\n");
        self.rows +|= 1;
        try self.append(row);
    }

    /// Raw bytes of the joined text (a suffix of a row, such as the `/` of a directory).
    pub fn append(self: *HeadAccumulator, bytes: []const u8) Allocator.Error!void {
        if (bytes.len == 0) return;
        self.total_bytes +|= bytes.len;
        for (bytes) |c| {
            if (c == '\n') self.newlines +|= 1;
        }
        if (!self.seen_newline) {
            if (std.mem.indexOfScalar(u8, bytes, '\n')) |at| {
                self.first_line_bytes +|= at;
                self.seen_newline = true;
            } else self.first_line_bytes +|= bytes.len;
        }
        self.last_newline = bytes[bytes.len - 1] == '\n';
        const cap = self.max_bytes +| 1;
        if (self.head.items.len < cap) {
            const take = @min(bytes.len, cap - self.head.items.len);
            try self.head.appendSlice(self.alloc, bytes[0..take]);
        }
    }

    /// Pi's result for the text appended so far. `content` is borrowed from this accumulator.
    pub fn finish(self: *const HeadAccumulator) pi_exec.Truncation {
        const total_lines: usize = if (self.total_bytes == 0) 0 else self.newlines +| 1 -| @intFromBool(self.last_newline);
        const max = self.max_bytes;
        const lines_limit: usize = std.math.maxInt(u53);
        if (total_lines <= lines_limit and self.total_bytes <= max) return .{
            .content = self.head.items[0..self.total_bytes],
            .truncated = false,
            .truncated_by = null,
            .total_lines = total_lines,
            .total_bytes = self.total_bytes,
            .output_lines = total_lines,
            .output_bytes = self.total_bytes,
            .last_line_partial = false,
            .first_line_exceeds_limit = false,
            .max_lines = lines_limit,
            .max_bytes = max,
        };
        if (self.first_line_bytes > max) return .{
            .content = "",
            .truncated = true,
            .truncated_by = .bytes,
            .total_lines = total_lines,
            .total_bytes = self.total_bytes,
            .output_lines = 0,
            .output_bytes = 0,
            .last_line_partial = false,
            .first_line_exceeds_limit = true,
            .max_lines = lines_limit,
            .max_bytes = max,
        };
        // The greedy prefix of whole lines, each costing its bytes plus one separator after the first.
        const head = self.head.items;
        var out_bytes: usize = 0;
        var out_lines: usize = 0;
        var pos: usize = 0;
        var broke = false;
        while (true) {
            if (pos >= head.len) {
                // The head is all there is when the text fits in max_bytes + 1 bytes.
                broke = self.total_bytes > head.len;
                break;
            }
            const end: usize = if (std.mem.indexOfScalarPos(u8, head, pos, '\n')) |at| at else if (self.total_bytes == head.len) head.len else {
                broke = true; // the line runs past the head, so it cannot fit
                break;
            };
            const add = (end - pos) + @as(usize, if (out_lines > 0) 1 else 0);
            if (out_bytes + add > max) {
                broke = true;
                break;
            }
            out_bytes += add;
            out_lines += 1;
            pos = end + 1;
        }
        return .{
            .content = head[0..out_bytes],
            .truncated = true,
            // Pi leaves `truncatedBy` at "lines" when the loop ends without a byte break.
            .truncated_by = if (broke) .bytes else .lines,
            .total_lines = total_lines,
            .total_bytes = self.total_bytes,
            .output_lines = out_lines,
            .output_bytes = out_bytes,
            .last_line_partial = false,
            .first_line_exceeds_limit = false,
            .max_lines = lines_limit,
            .max_bytes = max,
        };
    }
};

// ---------------------------------------------------------------------------------------------
// Pieces of Pi's grep.js, find.js and truncate.js that are plain functions
// ---------------------------------------------------------------------------------------------

const path_alloc = @import("path_alloc.zig");

fn isSepFor(c: u8, windows: bool) bool {
    return c == '/' or (windows and c == '\\');
}

fn eqlPart(a: []const u8, b: []const u8, windows: bool) bool {
    return if (windows) std.ascii.eqlIgnoreCase(a, b) else std.mem.eql(u8, a, b);
}

/// `path.relative(from, to)` of `node:path` (win32 or posix flavor): both paths are resolved first; the
/// result joins `..` for every component of `from` below the common prefix and the rest of `to` with the
/// flavor's separator. Windows compares case-insensitively; paths on different drives give `to` resolved.
pub fn nodeRelative(alloc: Allocator, from_in: []const u8, to_in: []const u8, windows: bool) Allocator.Error![]u8 {
    const from = try path_alloc.resolve(alloc, &.{from_in}, windows);
    defer alloc.free(from);
    const to = try path_alloc.resolve(alloc, &.{to_in}, windows);
    defer alloc.free(to);
    if (eqlPart(from, to, windows)) return alloc.alloc(u8, 0);
    const from_disk = if (windows) std.fs.path.diskDesignatorWindows(from) else "";
    const to_disk = if (windows) std.fs.path.diskDesignatorWindows(to) else "";
    if (windows and !std.ascii.eqlIgnoreCase(from_disk, to_disk)) return alloc.dupe(u8, to);
    const seps = if (windows) "/\\" else "/";
    var from_parts: std.ArrayList([]const u8) = .empty;
    defer from_parts.deinit(alloc);
    var to_parts: std.ArrayList([]const u8) = .empty;
    defer to_parts.deinit(alloc);
    var it = std.mem.tokenizeAny(u8, from[from_disk.len..], seps);
    while (it.next()) |part| try from_parts.append(alloc, part);
    it = std.mem.tokenizeAny(u8, to[to_disk.len..], seps);
    while (it.next()) |part| try to_parts.append(alloc, part);
    var common: usize = 0;
    while (common < from_parts.items.len and common < to_parts.items.len and eqlPart(from_parts.items[common], to_parts.items[common], windows)) common += 1;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    const sep: u8 = if (windows) '\\' else '/';
    var first = true;
    for (from_parts.items[common..]) |_| {
        if (!first) try out.append(alloc, sep);
        first = false;
        try out.appendSlice(alloc, "..");
    }
    for (to_parts.items[common..]) |part| {
        if (!first) try out.append(alloc, sep);
        first = false;
        try out.appendSlice(alloc, part);
    }
    return out.toOwnedSlice(alloc);
}

/// `path.basename(p)`: the text after the last separator, trailing separators ignored.
pub fn nodeBasename(path: []const u8, windows: bool) []const u8 {
    var end = path.len;
    while (end > 0 and isSepFor(path[end - 1], windows)) end -= 1;
    var start = end;
    while (start > 0 and !isSepFor(path[start - 1], windows)) start -= 1;
    if (windows and start == 0 and end >= 2 and path[1] == ':' and std.ascii.isAlphabetic(path[0])) start = 2;
    return path[start..end];
}

/// `readline`'s line splitting of a whole stream: terminators `\r\n`, `\n`, `\r`, U+2028 and U+2029;
/// a final unterminated piece counts when it is not empty.
pub const Lines = struct {
    text: []const u8,
    at: usize = 0,

    pub fn next(self: *Lines) ?[]const u8 {
        if (self.at >= self.text.len) return null;
        const start = self.at;
        var i = start;
        while (i < self.text.len) : (i += 1) {
            const c = self.text[i];
            if (c == '\n') {
                self.at = i + 1;
                return self.text[start..i];
            }
            if (c == '\r') {
                self.at = if (i + 1 < self.text.len and self.text[i + 1] == '\n') i + 2 else i + 1;
                return self.text[start..i];
            }
            if (c == 0xe2 and i + 2 < self.text.len and self.text[i + 1] == 0x80 and (self.text[i + 2] == 0xa8 or self.text[i + 2] == 0xa9)) {
                self.at = i + 3;
                return self.text[start..i];
            }
        }
        self.at = self.text.len;
        return self.text[start..];
    }
};

pub const max_line_chars: usize = 500;
const truncated_suffix = "... [truncated]";

/// `truncateLine(line, 500)`: `line.length` counts UTF-16 units; a longer line becomes its first 500
/// units plus `... [truncated]`. A cut inside a surrogate pair leaves a lone surrogate, which Node
/// writes as U+FFFD. Returns an owned string and whether it was truncated.
pub fn truncateLine(alloc: Allocator, line: []const u8) Allocator.Error!struct { text: []u8, truncated: bool } {
    var units: usize = 0;
    var at: usize = 0;
    var cut_pair = false;
    var cut_at: usize = line.len;
    var over = false;
    while (at < line.len) {
        const n = std.unicode.utf8ByteSequenceLength(line[at]) catch 1;
        const len = @min(n, line.len - at);
        const cost: usize = if (len == 4) 2 else 1;
        if (units + cost > max_line_chars) {
            // The 501st unit (or the second half of a pair at the cut) exists: the line is too long.
            over = true;
            cut_at = at;
            cut_pair = units + 1 == max_line_chars and cost == 2;
            break;
        }
        units += cost;
        at += len;
    }
    if (!over) return .{ .text = try alloc.dupe(u8, line), .truncated = false };
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, line[0..cut_at]);
    if (cut_pair) try out.appendSlice(alloc, "\xef\xbf\xbd");
    try out.appendSlice(alloc, truncated_suffix);
    return .{ .text = try out.toOwnedSlice(alloc), .truncated = true };
}

// ---------------------------------------------------------------------------------------------
// Results shared by ls, find and grep
// ---------------------------------------------------------------------------------------------

const tools = @import("../tools.zig");
const jstext = @import("../jstext.zig");

pub const Failed = struct {
    /// Pi's message (what the model sees).
    text: []u8,
    kind: tools.Result.ErrKind,
};

pub const Ok = struct {
    text: []u8,
    /// `JSON.stringify(details)`; null when Pi returns `details: undefined`.
    details_json: ?[]u8 = null,
};

pub const Outcome = union(enum) {
    ok: Ok,
    failed: Failed,

    pub fn deinit(self: Outcome, alloc: Allocator) void {
        switch (self) {
            .ok => |ok| {
                alloc.free(ok.text);
                if (ok.details_json) |json| alloc.free(json);
            },
            .failed => |failed| alloc.free(failed.text),
        }
    }
};

pub fn fail(alloc: Allocator, kind: tools.Result.ErrKind, comptime fmt: []const u8, args: anytype) Allocator.Error!Outcome {
    return .{ .failed = .{ .text = try std.fmt.allocPrint(alloc, fmt, args), .kind = kind } };
}

pub fn okText(alloc: Allocator, text: []const u8) Allocator.Error!Outcome {
    return .{ .ok = .{ .text = try alloc.dupe(u8, text) } };
}

/// What the three tools append after `truncateHead`: the limit notice, the byte notice and (grep) the
/// long-line notice, joined with `. ` inside `[...]`, and the `details` object with keys in Pi's order.
pub const Tail = struct {
    limit_reached: bool,
    limit: f64,
    /// `entryLimitReached`, `matchLimitReached` or `resultLimitReached`.
    key: []const u8,
    /// `entries`, `matches` or `results`.
    label: []const u8,
    /// Text after `for more` (`, or refine pattern` for grep and find).
    hint: []const u8 = "",
    lines_truncated: bool = false,
};

pub fn finish(alloc: Allocator, acc: *const HeadAccumulator, tail: Tail) error{OutOfMemory}!Outcome {
    const truncation = acc.finish();
    var notices: std.ArrayList(u8) = .empty;
    defer notices.deinit(alloc);
    var details: std.Io.Writer.Allocating = .init(alloc);
    defer details.deinit();
    var number: [64]u8 = undefined;
    var doubled: [64]u8 = undefined;
    var have_details = false;
    details.writer.writeAll("{") catch return error.OutOfMemory;
    if (tail.limit_reached) {
        const first = jstext.numberText(&number, tail.limit) catch return error.OutOfMemory;
        const second = jstext.numberText(&doubled, tail.limit * 2) catch return error.OutOfMemory;
        try notices.print(alloc, "{s} {s} limit reached. Use limit={s} for more{s}", .{ first, tail.label, second, tail.hint });
        details.writer.print("\"{s}\":{s}", .{ tail.key, first }) catch return error.OutOfMemory;
        have_details = true;
    }
    if (truncation.truncated) {
        if (notices.items.len > 0) try notices.appendSlice(alloc, ". ");
        var size: [32]u8 = undefined;
        try notices.print(alloc, "{s} limit reached", .{pi_exec.formatSize(&size, pi_exec.default_max_bytes)});
        if (have_details) details.writer.writeAll(",") catch return error.OutOfMemory;
        details.writer.writeAll("\"truncation\":") catch return error.OutOfMemory;
        truncation.writeJson(&details.writer) catch return error.OutOfMemory;
        have_details = true;
    }
    if (tail.lines_truncated) {
        if (notices.items.len > 0) try notices.appendSlice(alloc, ". ");
        try notices.print(alloc, "Some lines truncated to {d} chars. Use read tool to see full lines", .{max_line_chars});
        if (have_details) details.writer.writeAll(",") catch return error.OutOfMemory;
        details.writer.writeAll("\"linesTruncated\":true") catch return error.OutOfMemory;
        have_details = true;
    }
    details.writer.writeAll("}") catch return error.OutOfMemory;
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(alloc);
    try text.appendSlice(alloc, truncation.content);
    if (notices.items.len > 0) try text.print(alloc, "\n\n[{s}]", .{notices.items});
    const owned_text = try text.toOwnedSlice(alloc);
    errdefer alloc.free(owned_text);
    const details_json: ?[]u8 = if (have_details) try alloc.dupe(u8, details.written()) else null;
    return .{ .ok = .{ .text = owned_text, .details_json = details_json } };
}
