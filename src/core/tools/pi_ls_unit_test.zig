//! Slice C increment 1, unit level: the streaming `truncateHead` port, the `ls` collation model, and
//! allocation-failure behaviour of both. The expected values come from
//! `tools/slice_c_oracle/vectors.mjs` (installed Pi `truncateHead`) and `ls_oracle.mjs` (Pi's comparator).
const std = @import("std");
const pi_exec = @import("pi_exec.zig");
const pi_search = @import("pi_search.zig");
const pi_collate = @import("pi_collate.zig");
const pi_ls = @import("pi_ls.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

const vectors_json = @embedFile("pi_search_vectors.json");
const ls_reference_json = @embedFile("pi_ls_reference_posix.json");
const vector_count: usize = 439;
const pair_count: usize = 3000;

fn b64(alloc: Allocator, text: []const u8) ![]u8 {
    const decoder = std.base64.standard.Decoder;
    const out = try alloc.alloc(u8, try decoder.calcSizeForSlice(text));
    errdefer alloc.free(out);
    try decoder.decode(out, text);
    return out;
}

fn field(obj: Value, key: []const u8) Value {
    return obj.object.get(key).?;
}

fn expectTruncation(name: []const u8, expect: Value, got: pi_exec.Truncation) !void {
    const content = try b64(std.testing.allocator, field(expect, "content").string);
    defer std.testing.allocator.free(content);
    const by: ?[]const u8 = switch (field(expect, "truncatedBy")) {
        .string => |s| s,
        else => null,
    };
    const ok = std.mem.eql(u8, content, got.content) and
        field(expect, "truncated").bool == got.truncated and
        (if (by) |b| (got.truncated_by != null and std.mem.eql(u8, b, @tagName(got.truncated_by.?))) else got.truncated_by == null) and
        field(expect, "totalLines").integer == got.total_lines and
        field(expect, "totalBytes").integer == got.total_bytes and
        field(expect, "outputLines").integer == got.output_lines and
        field(expect, "outputBytes").integer == got.output_bytes and
        field(expect, "lastLinePartial").bool == got.last_line_partial and
        field(expect, "firstLineExceedsLimit").bool == got.first_line_exceeds_limit and
        field(expect, "maxLines").integer == got.max_lines and
        field(expect, "maxBytes").integer == got.max_bytes;
    if (!ok) {
        std.debug.print("vector {s}: truncated={} by={any} totalLines={d} totalBytes={d} outputLines={d} outputBytes={d} contentLen={d}; expected len {d} ({any})\n", .{ name, got.truncated, got.truncated_by, got.total_lines, got.total_bytes, got.output_lines, got.output_bytes, got.content.len, content.len, expect });
        return error.TestExpectedEqual;
    }
}

test "CC2a HeadAccumulator equals Pi truncateHead on every vector, row by row and chunk by chunk" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try std.json.parseFromSliceLeaky(Value, a, vectors_json, .{});
    const vectors = field(root, "vectors").array.items;
    try std.testing.expectEqual(vector_count, vectors.len);
    var truncated_seen: usize = 0;
    var by_lines_seen: usize = 0;
    var first_exceeds_seen: usize = 0;
    for (vectors) |vector| {
        const name = field(vector, "name").string;
        const max_bytes: usize = @intCast(field(vector, "maxBytes").integer);
        // Row by row.
        var acc: pi_search.HeadAccumulator = .{ .alloc = std.testing.allocator, .max_bytes = max_bytes };
        defer acc.deinit();
        var joined: std.ArrayList(u8) = .empty;
        defer joined.deinit(std.testing.allocator);
        for (field(vector, "rows").array.items, 0..) |row_b64, i| {
            const row = try b64(a, row_b64.string);
            try acc.appendRow(row);
            if (i > 0) try joined.append(std.testing.allocator, '\n');
            try joined.appendSlice(std.testing.allocator, row);
        }
        const expect = field(vector, "result");
        try expectTruncation(name, expect, acc.finish());
        if (field(expect, "truncated").bool) truncated_seen += 1;
        if (field(expect, "truncatedBy") == .string and std.mem.eql(u8, field(expect, "truncatedBy").string, "lines")) by_lines_seen += 1;
        if (field(expect, "firstLineExceedsLimit").bool) first_exceeds_seen += 1;
        // The same text in awkward chunks gives the same answer.
        for ([_]usize{ 1, 7, 4093 }) |chunk| {
            var split: pi_search.HeadAccumulator = .{ .alloc = std.testing.allocator, .max_bytes = max_bytes };
            defer split.deinit();
            var at: usize = 0;
            while (at < joined.items.len) : (at += chunk) try split.append(joined.items[at..@min(at + chunk, joined.items.len)]);
            try expectTruncation(name, expect, split.finish());
        }
    }
    // Not vacuous: the corpus reaches every branch.
    try std.testing.expect(truncated_seen > 100);
    try std.testing.expect(by_lines_seen >= 2);
    try std.testing.expect(first_exceeds_seen >= 4);
}

test "CC2a Truncation JSON of a streamed result parses back to the same numbers" {
    var acc: pi_search.HeadAccumulator = .{ .alloc = std.testing.allocator, .max_bytes = 10 };
    defer acc.deinit();
    try acc.appendRow("alpha");
    try acc.appendRow("be\"ta");
    try acc.appendRow("gamma");
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try acc.finish().writeJson(&out.writer);
    try std.testing.expectEqualStrings(
        "{\"content\":\"alpha\",\"truncated\":true,\"truncatedBy\":\"bytes\",\"totalLines\":3,\"totalBytes\":17,\"outputLines\":1,\"outputBytes\":5,\"lastLinePartial\":false,\"firstLineExceedsLimit\":false,\"maxLines\":9007199254740991,\"maxBytes\":10}",
        out.written(),
    );
}

test "CC2d the ASCII rank table and 3000 random pairs equal Pi's comparator" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try std.json.parseFromSliceLeaky(Value, a, ls_reference_json, .{});
    const ascii = field(root, "ascii");
    const rank = field(ascii, "rank").array.items;
    try std.testing.expectEqual(@as(usize, 128), rank.len);
    for (rank, 0..) |r, i| try std.testing.expectEqual(@as(i64, pi_collate.ascii_rank[i]), r.integer);
    const pairs = field(ascii, "pairs").array.items;
    try std.testing.expectEqual(pair_count, pairs.len);
    var nonzero: usize = 0;
    for (pairs) |pair| {
        const x = try b64(a, field(pair, "a").string);
        const y = try b64(a, field(pair, "b").string);
        const want = field(pair, "expect").integer;
        const got: i64 = switch (pi_collate.compare(x, y)) {
            .lt => -1,
            .eq => 0,
            .gt => 1,
        };
        if (want != got) {
            std.debug.print("collation pair {any} vs {any}: Pi {d}, pz {d}\n", .{ x, y, want, got });
            return error.TestExpectedEqual;
        }
        if (want != 0) nonzero += 1;
    }
    try std.testing.expect(nonzero > 2000);
}

test "CC2d non-ASCII names: the documented approximation orders Latin accents as ICU does" {
    const C = pi_collate;
    try std.testing.expectEqual(std.math.Order.lt, C.compare("e", "\u{e9}"));
    try std.testing.expectEqual(std.math.Order.lt, C.compare("\u{e9}", "f"));
    try std.testing.expectEqual(std.math.Order.lt, C.compare("resume", "r\u{e9}sum\u{e9}"));
    try std.testing.expectEqual(std.math.Order.lt, C.compare("resum\u{e9}", "r\u{e9}sum\u{e9}"));
    // ring above sorts before diaeresis in ICU's mark order (the oracle shows "Å" before "ä").
    try std.testing.expectEqual(std.math.Order.lt, C.compare("\u{c5}", "\u{e4}"));
    try std.testing.expectEqual(std.math.Order.lt, C.compare("z", "\u{65e5}\u{672c}"));
    // case is folded: Å and å are the same primary and the same secondary
    try std.testing.expectEqual(std.math.Order.eq, C.compare("\u{c5}", "\u{e5}"));
    // U+0130 lower-cases to "i" + U+0307
    try std.testing.expectEqual(std.math.Order.lt, C.compare("i", "\u{130}"));
    try std.testing.expectEqual(std.math.Order.lt, C.compare("\u{130}", "j"));
}

test "CC2d toLowerCase: ASCII, a mapped letter, a code point with no lower case" {
    try std.testing.expectEqual(@as(u21, 'a'), pi_collate.lowerCp('A').first);
    try std.testing.expectEqual(@as(u21, 0xe9), pi_collate.lowerCp(0xc9).first);
    try std.testing.expectEqual(@as(u21, 0x3c9), pi_collate.lowerCp(0x3a9).first);
    try std.testing.expectEqual(@as(u21, 0x65e5), pi_collate.lowerCp(0x65e5).first);
    try std.testing.expectEqual(@as(u21, 'i'), pi_collate.lowerCp(0x130).first);
    try std.testing.expectEqual(@as(u21, 0x307), pi_collate.lowerCp(0x130).second);
}

fn sweep(comptime run: fn (Allocator) anyerror!void) !void {
    // Every allocation index fails once, over a backing that also declines every resize.
    var index: usize = 0;
    while (true) : (index += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = index, .resize_fail_index = 0 });
        if (run(failing.allocator())) |_| {
            if (!failing.has_induced_failure) return; // no allocation index left to fail: done
            return error.FailureSwallowed;
        } else |err| {
            if (err != error.OutOfMemory) return err;
        }
    }
}

fn accumulatorRun(alloc: Allocator) anyerror!void {
    var acc: pi_search.HeadAccumulator = .{ .alloc = alloc, .max_bytes = 40 };
    defer acc.deinit();
    var i: usize = 0;
    while (i < 12) : (i += 1) try acc.appendRow("row-with-some-bytes");
    const t = acc.finish();
    try std.testing.expect(t.truncated);
    try std.testing.expectEqual(@as(usize, 40), acc.max_bytes);
}

test "CC2f HeadAccumulator: allocation failure sweep over a resize-declining backing, then a plain run" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, accumulatorRun, .{});
    try sweep(accumulatorRun);
    try accumulatorRun(std.testing.allocator);
}

test "CC2d sortEntries: stable under the collation; POSIX ties keep libuv's byte order" {
    const alloc = std.testing.allocator;
    const raw = [_][]const u8{ "b", "ab", "a\x02b", "aa", "a\x01b", "A.txt", "a.txt" };
    var entries: [raw.len]pi_ls.Entry = undefined;
    for (raw, 0..) |name, i| entries[i] = .{ .raw = try alloc.dupe(u8, name), .shown = try alloc.dupe(u8, name) };
    defer for (entries) |e| {
        alloc.free(e.raw);
        alloc.free(e.shown);
    };
    pi_ls.sortEntries(&entries);
    const want = if (@import("builtin").os.tag == .windows)
        [_][]const u8{ "A.txt", "a.txt", "aa", "ab", "a\x02b", "a\x01b", "b" }
    else
        [_][]const u8{ "A.txt", "a.txt", "aa", "a\x01b", "a\x02b", "ab", "b" };
    for (want, entries) |w, e| try std.testing.expectEqualStrings(w, e.raw);
}

test "CC2b ls argsFromValue: path and limit as the validated Pi arguments carry them" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const full = try pi_ls.argsFromValue(try std.json.parseFromSliceLeaky(Value, a, "{\"path\":\"src\",\"limit\":2.5}", .{}));
    try std.testing.expectEqualStrings("src", full.path.?);
    try std.testing.expectEqual(@as(f64, 2.5), full.limit.?);
    const whole = try pi_ls.argsFromValue(try std.json.parseFromSliceLeaky(Value, a, "{\"limit\":7}", .{}));
    try std.testing.expect(whole.path == null);
    try std.testing.expectEqual(@as(f64, 7), whole.limit.?);
    try std.testing.expectError(error.InvalidArgs, pi_ls.argsFromValue(try std.json.parseFromSliceLeaky(Value, a, "[]", .{})));
    try std.testing.expectError(error.InvalidArgs, pi_ls.argsFromValue(try std.json.parseFromSliceLeaky(Value, a, "{\"path\":3}", .{})));
}
