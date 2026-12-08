//! Row P17, part D: the export ranking of the owner's `pi-blackhole` 0.5.3
//! package, replayed against the package's own TypeScript.
//!
//! `blackhole_export_oracle.json` was produced by running the package's
//! `src/project-recall/dedup.ts` and `format-export.ts` under Node (see
//! `blackhole_export_oracle.json.provenance.json`). No expected value in this
//! file is hand-written: the tokens, stems, fingerprints, coefficients,
//! factors, ages, dates, collation orders and the whole artifacts below are
//! the package's output.
const std = @import("std");
const ex = @import("blackhole_export.zig");

const oracle_json = @embedFile("blackhole_export_oracle.json");
const Value = std.json.Value;
const Allocator = std.mem.Allocator;

/// The zone the oracle ran in: `Etc/GMT+5`, a fixed UTC-5.
const zone: ex.Zone = .{ .fixed_minutes = -300 };

fn get(v: Value, key: []const u8) Value {
    return v.object.get(key) orelse std.debug.panic("oracle lacks {s}", .{key});
}

fn str(v: Value) []const u8 {
    return v.string;
}

fn num(v: Value) f64 {
    return switch (v) {
        .integer => |n| @floatFromInt(n),
        .float => |f| f,
        else => std.debug.panic("not a number", .{}),
    };
}

fn int(v: Value) i64 {
    return switch (v) {
        .integer => |n| n,
        .float => |f| @intFromFloat(f),
        else => std.debug.panic("not an integer", .{}),
    };
}

fn parse(alloc: Allocator) !std.json.Parsed(Value) {
    return std.json.parseFromSlice(Value, alloc, oracle_json, .{});
}

fn expectStrings(expected: []const Value, actual: []const []const u8) !void {
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |want, got| try std.testing.expectEqualStrings(str(want), got);
}

test "P17-D export ranking: the tokenizer, the stemmer and the SimHash fingerprints are the package's" {
    const alloc = std.testing.allocator;
    var parsed = try parse(alloc);
    defer parsed.deinit();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const units = get(parsed.value, "units");

    // `tokenizeSurfaceContent`, `tokenizeContent`, `normalizeContent`,
    // `computeSimHash64` on every text (`dedup.ts:367-453`, `:466-503`).
    for (get(units, "tokenize").array.items) |row| {
        const text = str(get(row, "text"));
        try std.testing.expectEqualStrings(str(get(row, "normalized")), try ex.normalizeContent(arena, text));
        try expectStrings(get(row, "surface").array.items, try ex.tokenizeSurfaceContent(arena, text));
        const stemmed = try ex.tokenizeContent(arena, text);
        try expectStrings(get(row, "stemmed").array.items, stemmed);
        const hash = ex.computeSimHash64(stemmed);
        const hex = try std.fmt.allocPrint(arena, "{x}", .{hash});
        try std.testing.expectEqualStrings(str(get(row, "simhash")), hex);
    }

    // `stemToken` on every surface token and on every row of `TECHNICAL_ROOTS`
    // (`dedup.ts:162-359`).
    const stems = get(units, "stems").array.items;
    try std.testing.expect(stems.len > 300);
    for (stems) |row| {
        const pair = row.array.items;
        try std.testing.expectEqualStrings(str(pair[1]), try ex.stemToken(arena, str(pair[0])));
    }

    // The word lists are the package's, entry for entry (`dedup.ts:26-156`,
    // `:162-276`, `format-export.ts:431-486`).
    const roots = get(units, "technical_roots").array.items;
    try std.testing.expectEqual(roots.len, ex.technical_roots.len);
    for (roots, ex.technical_roots) |want, got| {
        try std.testing.expectEqualStrings(str(want.array.items[0]), got[0]);
        try std.testing.expectEqualStrings(str(want.array.items[1]), got[1]);
    }
    const stop = get(units, "stop_words").array.items;
    try std.testing.expectEqual(stop.len, ex.stop_words.len);
    for (stop, ex.stop_words) |want, got| try std.testing.expectEqualStrings(str(want), got);
    const topic_stop = get(units, "topic_stop_words").array.items;
    try std.testing.expectEqual(topic_stop.len, ex.topic_stop_words.len);
    for (topic_stop, ex.topic_stop_words) |want, got| try std.testing.expectEqualStrings(str(want), got);
}

test "P17-D export ranking: Sørensen-Dice and the Hamming distance are the package's" {
    const alloc = std.testing.allocator;
    var parsed = try parse(alloc);
    defer parsed.deinit();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const units = get(parsed.value, "units");

    const dice = get(units, "dice").array.items;
    try std.testing.expect(dice.len > 50);
    var nonzero: usize = 0;
    for (dice) |row| {
        const got = try ex.sorensenDiceTokenSimilarity(arena, str(get(row, "a")), str(get(row, "b")));
        try std.testing.expectEqual(num(get(row, "value")), got);
        if (got > 0 and got < 1) nonzero += 1;
    }
    try std.testing.expect(nonzero > 0);

    for (get(units, "hamming").array.items) |row| {
        const a = try std.fmt.parseInt(u64, str(get(row, "a")), 16);
        const b = try std.fmt.parseInt(u64, str(get(row, "b")), 16);
        try std.testing.expectEqual(@as(u32, @intCast(int(get(row, "d")))), ex.simHashHammingDistance(a, b));
    }
}

test "P17-D export ranking: the technical density factor is the package's" {
    const alloc = std.testing.allocator;
    var parsed = try parse(alloc);
    defer parsed.deinit();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var density = try ex.Density.init(alloc);
    defer density.deinit();

    const rows = get(get(parsed.value, "units"), "density").array.items;
    try std.testing.expect(rows.len > 20);
    for (rows) |row| {
        const got = try density.factor(arena, str(get(row, "text")));
        try std.testing.expectApproxEqRel(num(get(row, "value")), got, 1e-12);
    }
}

test "P17-D export ranking: ages, dates and the localeCompare tie-break are the package's" {
    const alloc = std.testing.allocator;
    var parsed = try parse(alloc);
    defer parsed.deinit();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const units = get(parsed.value, "units");

    // `relativeTime` (`format-export.ts:73-90`).
    for (get(units, "relative_time").array.items) |row| {
        const ts_value = get(row, "ts");
        const ts: ?[]const u8 = if (ts_value == .null) null else str(ts_value);
        const got = try ex.relativeTime(arena, ts, int(get(row, "now")), zone);
        const want = get(row, "out");
        if (want == .null) {
            try std.testing.expect(got == null);
        } else {
            try std.testing.expectEqualStrings(str(want), got.?);
        }
    }

    // `Date.parse` of the timestamps the corpus holds, in the zone the oracle ran in.
    var parsed_dates: usize = 0;
    for (get(units, "date_parse").array.items) |row| {
        const text = str(row.array.items[0]);
        const got = ex.parseDateMs(text, zone);
        const want = row.array.items[1];
        if (want == .null) {
            try std.testing.expectEqual(@as(?i64, null), got);
        } else {
            parsed_dates += 1;
            try std.testing.expectEqual(@as(?i64, int(want)), got);
        }
    }
    try std.testing.expect(parsed_dates > 20);

    // `localeCompare` on ASCII text (`format-export.ts:915`).
    const collate = get(units, "collate").array.items;
    try std.testing.expect(collate.len > 2000);
    for (collate) |row| {
        const a = str(row.array.items[0]);
        const b = str(row.array.items[1]);
        const want: i32 = @intCast(int(row.array.items[2]));
        try std.testing.expectEqual(want, ex.compareCollation(a, b));
    }
}

fn itemsOf(arena: Allocator, list: []const Value, reflection: bool) ![]ex.Item {
    const out = try arena.alloc(ex.Item, list.len);
    for (list, 0..) |row, i| {
        const timestamp = get(row, "timestamp");
        const source = str(get(row, "source"));
        var item: ex.Item = .{
            .content = str(get(row, "content")),
            .timestamp = if (timestamp == .null) null else str(timestamp),
            .session_id = str(get(row, "sessionId")),
            .source = if (std.mem.eql(u8, source, "orphan")) .orphan else if (std.mem.eql(u8, source, "pending")) .pending else .branch,
        };
        if (reflection) {
            const ids = get(row, "supportingObservationIds").array.items;
            const supporting = try arena.alloc([]const u8, ids.len);
            for (ids, 0..) |id, k| supporting[k] = str(id);
            item.supporting_observation_ids = supporting;
        } else {
            const id = get(row, "id");
            item.id = if (id == .null) null else str(id);
            item.relevance = std.meta.stringToEnum(ex.Relevance, str(get(row, "relevance"))).?;
        }
        out[i] = item;
    }
    return out;
}

fn expectStats(want: Value, got: ex.Stats) !void {
    try std.testing.expectEqual(@as(usize, @intCast(int(get(want, "sessionsConsidered")))), got.sessions_considered);
    try std.testing.expectEqual(@as(usize, @intCast(int(get(want, "filesWithMarkers")))), got.files_with_markers);
    try std.testing.expectEqual(@as(usize, @intCast(int(get(want, "observationsTotal")))), got.observations_total);
    try std.testing.expectEqual(@as(usize, @intCast(int(get(want, "observationsClustered")))), got.observations_clustered);
    try std.testing.expectEqual(@as(usize, @intCast(int(get(want, "observationsRendered")))), got.observations_rendered);
    try std.testing.expectEqual(@as(usize, @intCast(int(get(want, "observationsFiltered")))), got.observations_filtered);
    try std.testing.expectEqual(@as(usize, @intCast(int(get(want, "suppressedByReflections")))), got.suppressed_by_reflections);
    try std.testing.expectEqual(@as(usize, @intCast(int(get(want, "duplicatesCollapsed")))), got.duplicates_collapsed);
    try std.testing.expectEqual(@as(usize, @intCast(int(get(want, "reflectionsTotal")))), got.reflections_total);
    try std.testing.expectEqual(@as(usize, @intCast(int(get(want, "droppedExcluded")))), got.dropped_excluded);
    try std.testing.expectEqual(@as(usize, @intCast(int(get(want, "orphanedObservations")))), got.orphaned_observations);
    try std.testing.expectEqual(@as(usize, @intCast(int(get(want, "orphanedReflections")))), got.orphaned_reflections);
    try std.testing.expectEqual(@as(usize, @intCast(int(get(want, "orphanedSessions")))), got.orphaned_sessions);
    try std.testing.expectEqual(@as(usize, @intCast(int(get(want, "topicGroups")))), got.topic_groups);
}

/// Replay one recorded corpus; the artifact must match the package's byte for byte.
fn replay(alloc: Allocator, name: []const u8) !void {
    var parsed = try parse(alloc);
    defer parsed.deinit();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (get(parsed.value, "corpora").array.items) |entry| {
        if (!std.mem.eql(u8, str(get(entry, "name")), name)) continue;
        const raw = get(entry, "corpus");
        const dropped_values = get(raw, "droppedIds").array.items;
        const dropped = try arena.alloc([]const u8, dropped_values.len);
        for (dropped_values, 0..) |id, i| dropped[i] = str(id);
        const corpus: ex.Corpus = .{
            .observations = try itemsOf(arena, get(raw, "observations").array.items, false),
            .reflections = try itemsOf(arena, get(raw, "reflections").array.items, true),
            .sessions_considered = @intCast(int(get(raw, "sessionsConsidered"))),
            .files_with_markers = @intCast(int(get(raw, "filesWithMarkers"))),
            .dropped_ids = dropped,
            .orphaned_sessions = @intCast(int(get(raw, "orphanedSessions"))),
        };
        const result = try ex.buildExportMarkdown(alloc, &corpus, .{
            .now_ms = int(get(entry, "now")),
            .title = str(get(entry, "title")),
            .zone = zone,
        });
        defer alloc.free(result.markdown);
        try expectStats(get(entry, "stats"), result.stats);
        try std.testing.expectEqualStrings(str(get(entry, "markdown")), result.markdown);
        return;
    }
    std.debug.panic("the oracle has no corpus {s}", .{name});
}

test "P17-D export ranking: the hand-built corpus (dedup, gate, tombstones, dates) renders the package's artifact" {
    try replay(std.testing.allocator, "handcrafted");
}

test "P17-D export ranking: the topic corpus (reflection topics, splits, c-TF-IDF labels) renders the package's artifact" {
    try replay(std.testing.allocator, "topics");
}

test "P17-D export ranking: orphaned pending memory renders the package's unattributed section" {
    try replay(std.testing.allocator, "orphans");
}

test "P17-D export ranking: equal scores are ordered by localeCompare, equal reflections by arrival" {
    try replay(std.testing.allocator, "ties");
}

test "P17-D export ranking: a component that never fragments and one that splits to the depth limit" {
    try replay(std.testing.allocator, "deep-split");
}

test "P17-D export ranking: a 500-observation corpus with heavy merging renders the package's artifact" {
    try replay(std.testing.allocator, "scale");
}

test "P17-D export ranking: eight equal-sized topics keep the order they arrive in" {
    try replay(std.testing.allocator, "topic-ties");
}

test "P17-D export ranking: reflections only, few observations, and dropper ids only" {
    try replay(std.testing.allocator, "reflections-only");
    try replay(std.testing.allocator, "few-observations");
    try replay(std.testing.allocator, "dropped-only");
}
