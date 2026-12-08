//! `findText`/`findMode` of `get_search_content`, ported from `content-find.ts`
//! of pi-web-access 0.33.0. Like the package's JS strings, the text and the
//! queries are handled as UTF-16 units: every offset, the 400-unit context, the
//! 20000-unit cap and the `.length` arithmetic of `measure` count units, and the
//! Unicode rules (`web_access_unicode.zig`) come from the vendored libunicode.
const std = @import("std");
const uni = @import("web_access_unicode.zig");
const Allocator = std.mem.Allocator;
const U16 = []const u16;

pub const Mode = enum {
    exact,
    case_insensitive,
    fuzzy,

    pub fn label(self: Mode) []const u8 {
        return switch (self) {
            .exact => "exact",
            .case_insensitive => "case-insensitive",
            .fuzzy => "fuzzy",
        };
    }

    pub fn parse(text: []const u8) ?Mode {
        for (std.enums.values(Mode)) |m| {
            if (std.mem.eql(u8, m.label(), text)) return m;
        }
        return null;
    }
};

pub const context_chars: usize = 400;
pub const max_output_chars: usize = 20_000;

const Match = struct { start: usize, end: usize };
const Range = struct { start: usize, end: usize };

/// `query` is the trimmed query as UTF-8; the result owns it.
pub const QueryResult = struct { query: []const u8, match_count: usize };

pub const Result = struct {
    text: []u8,
    match_count: usize,
    returned_matches: usize,
    query_results: []QueryResult,

    pub fn deinit(self: *Result, alloc: Allocator) void {
        alloc.free(self.text);
        for (self.query_results) |q| alloc.free(q.query);
        alloc.free(self.query_results);
        self.* = undefined;
    }
};

const Occ = struct {
    query: []const u8,
    matches: []Match,
    id: []u8 = &.{},
};

fn isSpace(c: u16) bool {
    return uni.isJsSpace(c);
}

/// `literalMatches`: positions are in the (lower-cased) haystack, the end uses
/// the original query's length, and the scan steps by the needle's length.
fn literalMatches(alloc: Allocator, text: U16, query: U16, fold: bool) ![]Match {
    var out: std.ArrayList(Match) = .empty;
    errdefer out.deinit(alloc);
    var hay: U16 = text;
    var needle: U16 = query;
    var hb: ?[]u16 = null;
    var nb: ?[]u16 = null;
    defer if (hb) |b| alloc.free(b);
    defer if (nb) |b| alloc.free(b);
    if (fold) {
        hb = try uni.lower(alloc, text);
        nb = try uni.lower(alloc, query);
        hay = hb.?;
        needle = nb.?;
    }
    if (needle.len == 0) return out.toOwnedSlice(alloc);
    var at: usize = 0;
    while (std.mem.indexOfPos(u16, hay, at, needle)) |s| {
        try out.append(alloc, .{ .start = s, .end = s + query.len });
        at = s + needle.len;
    }
    return out.toOwnedSlice(alloc);
}

const Count = struct { occ: *const Occ, count: usize, first_start: usize, order: usize };

const State = struct {
    alloc: Allocator,
    text: U16,
    heading: []const u8,
    missing_notice: []const u8,
    legend: []const u8,
    matching: []Occ,
    total: usize,

    fn counts(self: *State, range: Range) ![]Count {
        var out: std.ArrayList(Count) = .empty;
        errdefer out.deinit(self.alloc);
        for (self.matching, 0..) |*o, order| {
            var n: usize = 0;
            var first: usize = 0;
            for (o.matches) |m| {
                if (m.start >= range.start and m.end <= range.end) {
                    if (n == 0) first = m.start;
                    n += 1;
                }
            }
            if (n > 0) try out.append(self.alloc, .{ .occ = o, .count = n, .first_start = first, .order = order });
        }
        std.mem.sort(Count, out.items, {}, struct {
            fn lt(_: void, a: Count, b: Count) bool {
                return a.first_start < b.first_start or (a.first_start == b.first_start and a.order < b.order);
            }
        }.lt);
        return out.toOwnedSlice(self.alloc);
    }

    const Out = struct { text: []u8, returned: usize };

    fn format(self: *State, ranges: []const Range, overflow: bool, omitted: []const []const u8) !Out {
        var w: std.Io.Writer.Allocating = .init(self.alloc);
        defer w.deinit();
        try w.writer.writeAll(self.heading);
        var returned: usize = 0;
        if (overflow and self.legend.len > 0) try w.writer.print("\n\n{s}", .{self.legend});
        for (ranges, 0..) |range, index| {
            const cs = try self.counts(range);
            defer self.alloc.free(cs);
            if (cs.len == 0) continue;
            try w.writer.print("\n\n{d}. ", .{index + 1});
            for (cs, 0..) |c, k| {
                if (k != 0) try w.writer.writeAll(", ");
                if (overflow) try w.writer.print("{s} ×{d}", .{ c.occ.id, c.count }) else try w.writer.print("\"{s}\" ×{d}", .{ c.occ.query, c.count });
                returned += c.count;
            }
            try w.writer.writeByte('\n');
            if (range.start > 0) try w.writer.writeAll("…");
            try writeCollapsed(self.alloc, &w.writer, self.text[range.start..range.end]);
            if (range.end < self.text.len) try w.writer.writeAll("…");
        }
        if (self.missing_notice.len > 0) try w.writer.print("\n\n{s}", .{self.missing_notice});
        if (omitted.len > 0) {
            try w.writer.writeAll("\n\nNo representative excerpt: ");
            for (omitted, 0..) |id, k| {
                if (k != 0) try w.writer.writeAll(", ");
                try w.writer.writeAll(id);
            }
            try w.writer.writeAll(".");
        }
        if (returned < self.total) try w.writer.print("\n\nShowing {d} of {d} matches.", .{ returned, self.total });
        return .{ .text = try w.toOwnedSlice(), .returned = returned };
    }

    fn measure(self: *State, ranges: []const Range, overflow: bool, omitted: []const []const u8) !Out2 {
        const o = try self.format(ranges, overflow, omitted);
        defer self.alloc.free(o.text);
        return .{ .length = utf16Len(o.text), .returned = o.returned };
    }
    const Out2 = struct { length: usize, returned: usize };
};

/// `.replace(/\s+/g, " ").trim()` over a slice.
fn writeCollapsed(alloc: Allocator, w: *std.Io.Writer, s: U16) !void {
    var kept: std.ArrayList(u16) = .empty;
    defer kept.deinit(alloc);
    var pending = false;
    for (s) |u| {
        if (isSpace(u)) {
            pending = true;
            continue;
        }
        if (pending and kept.items.len > 0) try kept.append(alloc, ' ');
        pending = false;
        try kept.append(alloc, u);
    }
    const bytes = try std.unicode.wtf16LeToWtf8Alloc(alloc, kept.items);
    defer alloc.free(bytes);
    try w.writeAll(bytes);
}

/// The length JS reports for the string `s` encodes: UTF-16 units.
pub fn utf16Len(s: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        n += if (len == 4) 2 else 1;
        i += len;
    }
    return n;
}

fn mergeRanges(alloc: Allocator, input: []const Range) ![]Range {
    const sorted = try alloc.dupe(Range, input);
    defer alloc.free(sorted);
    std.mem.sort(Range, sorted, {}, struct {
        fn lt(_: void, a: Range, b: Range) bool {
            return a.start < b.start or (a.start == b.start and a.end < b.end);
        }
    }.lt);
    var out: std.ArrayList(Range) = .empty;
    errdefer out.deinit(alloc);
    for (sorted) |r| {
        if (out.items.len > 0 and r.start <= out.items[out.items.len - 1].end) {
            const last = &out.items[out.items.len - 1];
            last.end = @max(last.end, r.end);
        } else try out.append(alloc, r);
    }
    return out.toOwnedSlice(alloc);
}

/// Whether any query is non-empty after JS `String.prototype.trim` (NBSP, BOM
/// and the other Unicode spaces included), as `findContent` decides it.
pub fn anyNonEmpty(alloc: Allocator, queries: []const []const u8) !bool {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    for (queries) |raw| {
        const q16 = try std.unicode.wtf8ToWtf16LeAlloc(a, raw);
        for (q16) |unit| if (!uni.isJsSpace(unit)) return true;
    }
    return false;
}

pub fn findContent(alloc: Allocator, text: []const u8, queries: []const []const u8, mode: Mode) !Result {
    // Every writer in this formatter is backed by the supplied allocator.
    return findContentInner(alloc, text, queries, mode) catch |err| switch (err) {
        error.WriteFailed => error.OutOfMemory,
        else => err,
    };
}

fn findContentInner(alloc: Allocator, text: []const u8, queries: []const []const u8, mode: Mode) !Result {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var classes = try uni.Classes.init();
    defer classes.deinit();
    const text16 = try std.unicode.wtf8ToWtf16LeAlloc(a, text);
    var uniq: std.ArrayList(U16) = .empty;
    for (queries) |raw| {
        // `query.trim()`: JS whitespace, on UTF-16 units.
        const q16 = try std.unicode.wtf8ToWtf16LeAlloc(a, raw);
        var lo: usize = 0;
        var hi: usize = q16.len;
        while (lo < hi and uni.isJsSpace(q16[lo])) lo += 1;
        while (hi > lo and uni.isJsSpace(q16[hi - 1])) hi -= 1;
        const q = q16[lo..hi];
        if (q.len == 0) continue;
        var seen = false;
        for (uniq.items) |u| if (std.mem.eql(u16, u, q)) {
            seen = true;
        };
        if (!seen) try uniq.append(a, q);
    }
    var occs: std.ArrayList(Occ) = .empty;
    var all: std.ArrayList(Match) = .empty;
    const results = try alloc.alloc(QueryResult, uniq.items.len);
    var made: usize = 0;
    errdefer {
        for (results[0..made]) |r| alloc.free(r.query);
        alloc.free(results);
    }
    var missing: std.Io.Writer.Allocating = .init(a);
    var nmissing: usize = 0;
    for (uniq.items, 0..) |q16, qi| {
        const q = try std.unicode.wtf16LeToWtf8Alloc(a, q16);
        var ms: []Match = undefined;
        if (mode == .fuzzy) {
            const spans = try @import("web_access_find_fuzzy.zig").fuzzyMatches(a, &classes, text16, q16);
            ms = try a.alloc(Match, spans.len);
            for (spans, 0..) |s, k| ms[k] = .{ .start = s.start, .end = s.end };
        } else ms = try literalMatches(a, text16, q16, mode == .case_insensitive);
        results[qi] = .{ .query = try alloc.dupe(u8, q), .match_count = ms.len };
        made += 1;
        if (ms.len == 0) {
            if (nmissing > 0) try missing.writer.writeAll(", ");
            try missing.writer.print("\"{s}\"", .{q});
            nmissing += 1;
        } else {
            try all.appendSlice(a, ms);
            try occs.append(a, .{ .query = q, .matches = ms, .id = try std.fmt.allocPrint(a, "Q{d}", .{occs.items.len + 1}) });
        }
    }
    const heading = if (all.items.len > 0)
        try std.fmt.allocPrint(a, "Text matches ({s})", .{mode.label()})
    else
        try std.fmt.allocPrint(a, "Text matches ({s}): no matches", .{mode.label()});
    var legend: std.Io.Writer.Allocating = .init(a);
    if (occs.items.len > 0) {
        try legend.writer.writeAll("Queries: ");
        for (occs.items, 0..) |o, k| {
            if (k != 0) try legend.writer.writeAll(", ");
            try legend.writer.print("{s} = \"{s}\"", .{ o.id, o.query });
        }
    }
    var st = State{
        .alloc = a,
        .text = text16,
        .heading = heading,
        .missing_notice = if (nmissing > 0) try std.fmt.allocPrint(a, "No matches: {s}", .{missing.written()}) else "",
        .legend = legend.written(),
        .matching = occs.items,
        .total = all.items.len,
    };
    const out = try findBounded(alloc, a, &st, all.items);
    // Query strings live in the caller's slices, not the arena.
    return .{ .text = out.text, .match_count = all.items.len, .returned_matches = out.returned, .query_results = results };
}

fn contextRange(len: usize, m: Match) Range {
    return .{ .start = m.start -| context_chars, .end = @min(len, m.end + context_chars) };
}

fn cmpMatch(a: Match, b: Match) bool {
    return a.start < b.start or (a.start == b.start and a.end < b.end);
}

fn concat(a: Allocator, x: []const Range, r: Range) ![]Range {
    const out = try a.alloc(Range, x.len + 1);
    @memcpy(out[0..x.len], x);
    out[x.len] = r;
    return out;
}

fn findBounded(alloc: Allocator, a: Allocator, st: *State, all: []const Match) !State.Out {
    var full_in: std.ArrayList(Range) = .empty;
    for (all) |m| try full_in.append(a, contextRange(st.text.len, m));
    const full = try mergeRanges(a, full_in.items);
    const fm = try st.measure(full, false, &.{});
    if (fm.returned == all.len and fm.length <= max_output_chars) {
        const o = try st.format(full, false, &.{});
        return .{ .text = try alloc.dupe(u8, o.text), .returned = o.returned };
    }
    var ranges: []Range = &.{};
    var omitted: std.ArrayList([]const u8) = .empty;
    for (st.matching) |o| try omitted.append(a, o.id);
    if ((try st.measure(ranges, true, omitted.items)).length > max_output_chars) {
        const t = try std.fmt.allocPrint(alloc, "{s}\n\nUnable to format bounded excerpts: query metadata exceeds {d} characters.\n\nShowing 0 of {d} matches.", .{ st.heading, max_output_chars, all.len });
        return .{ .text = t, .returned = 0 };
    }
    var witnesses: std.ArrayList(Match) = .empty;
    for (st.matching) |o| {
        var proposed: std.ArrayList([]const u8) = .empty;
        for (omitted.items) |id| if (!std.mem.eql(u8, id, o.id)) try proposed.append(a, id);
        const current: isize = @intCast((try st.measure(ranges, true, omitted.items)).length);
        var best: ?struct { w: Match, r: []Range, cost: isize } = null;
        for (o.matches) |w| {
            const pr = try mergeRanges(a, try concat(a, ranges, .{ .start = w.start, .end = w.end }));
            const len = (try st.measure(pr, true, proposed.items)).length;
            if (len > max_output_chars) continue;
            const cost = @as(isize, @intCast(len)) - current;
            if (best == null or cost < best.?.cost or (cost == best.?.cost and cmpMatch(w, best.?.w))) best = .{ .w = w, .r = pr, .cost = cost };
        }
        if (best) |b| {
            ranges = b.r;
            omitted = proposed;
            try witnesses.append(a, b.w);
        }
    }
    for (witnesses.items) |w| {
        const pr = try mergeRanges(a, try concat(a, ranges, contextRange(st.text.len, w)));
        if ((try st.measure(pr, true, omitted.items)).length <= max_output_chars) ranges = pr;
    }
    var occ_in: std.ArrayList(Range) = .empty;
    try occ_in.appendSlice(a, ranges);
    for (all) |m| try occ_in.append(a, .{ .start = m.start, .end = m.end });
    const ao = try mergeRanges(a, occ_in.items);
    if ((try st.measure(ao, true, omitted.items)).length <= max_output_chars) ranges = ao;
    const o = try st.format(ranges, true, omitted.items);
    return .{ .text = try alloc.dupe(u8, o.text), .returned = o.returned };
}
