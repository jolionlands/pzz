//! P17 pure record rules of pi-blackhole 0.5.3 (`om/ids.ts`,
//! `om/serialize.ts` truncateRecordContent, `agents/*/agent.ts` id
//! normalisation, `agents/dropper/agent.ts` + `coverage.ts` drop ranking).
const std = @import("std");
const plug = @import("../core/tools/plugins/blackhole.zig");
const text = @import("../core/plugins/common/text.zig");

const Allocator = std.mem.Allocator;

/// `hashId`: first 12 hex chars of sha256(content).
pub fn hashId(buf: *[12]u8, content: []const u8) []const u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(content, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    @memcpy(buf, hex[0..12]);
    return buf;
}

pub const max_record_content_chars: usize = 10_000;

/// `truncateRecordContent`: borrowed when short, else allocated with the
/// `… [truncated N chars]` suffix (`src/om/serialize.ts:107-114`). Lengths are
/// JS `String.length` (UTF-16 units) over WTF-8; `slice` may split a pair and
/// keep the lone high surrogate, which stays WTF-8 (`common/text.zig`).
pub fn truncateRecordContent(alloc: Allocator, content: []const u8) ![]const u8 {
    if (content.len <= max_record_content_chars) return content;
    const units = try text.utf16Len(content);
    if (units <= max_record_content_chars) return content;
    const head = try text.sliceUnits(alloc, content, max_record_content_chars);
    defer alloc.free(head);
    return std.fmt.allocPrint(alloc, "{s} … [truncated {d} chars]", .{ head, units - max_record_content_chars });
}

pub fn contains(list: []const []const u8, id: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, id)) return true;
    return false;
}

/// `normalizeSourceEntryIds`: unknown ids are filtered, the rest deduped and
/// sorted by `allowed` order. null = nothing valid (the record is rejected).
pub fn normalizeSourceIds(alloc: Allocator, ids: []const []const u8, allowed: []const []const u8) Allocator.Error!?[]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(alloc);
    for (allowed) |a| if (contains(ids, a)) try out.append(alloc, a);
    if (out.items.len == 0) {
        out.deinit(alloc);
        return null;
    }
    return try out.toOwnedSlice(alloc);
}

/// `normalizeSupportingObservationIds`: ANY unknown id rejects the proposal.
pub fn normalizeSupportingIds(alloc: Allocator, ids: []const []const u8, allowed: []const []const u8) Allocator.Error!?[]const []const u8 {
    if (ids.len == 0) return null;
    for (ids) |id| if (!contains(allowed, id)) return null;
    return normalizeSourceIds(alloc, ids, allowed);
}

/// Hours*minutes ordinal of `YYYY-MM-DD HH:MM`; maxInt when unparseable
/// (`timestampRank`: unparseable sorts as newest).
pub fn timestampRank(ts: []const u8) u64 {
    if (ts.len < 16 or ts[4] != '-' or ts[7] != '-' or ts[10] != ' ' or ts[13] != ':') return std.math.maxInt(u64);
    const y = std.fmt.parseInt(u64, ts[0..4], 10) catch return std.math.maxInt(u64);
    const mo = std.fmt.parseInt(u64, ts[5..7], 10) catch return std.math.maxInt(u64);
    const d = std.fmt.parseInt(u64, ts[8..10], 10) catch return std.math.maxInt(u64);
    const h = std.fmt.parseInt(u64, ts[11..13], 10) catch return std.math.maxInt(u64);
    const mi = std.fmt.parseInt(u64, ts[14..16], 10) catch return std.math.maxInt(u64);
    return (((y * 12 + mo) * 31 + d) * 24 + h) * 60 + mi;
}

/// `maxDropCountForPool` (skipFullness default 0.1).
pub fn maxDropCount(observations: []const plug.Observation, tokens: u64, budget: u64, skip: f64) usize {
    var droppable: usize = 0;
    for (observations) |o| if (o.relevance != .critical) {
        droppable += 1;
    };
    if (droppable == 0 or budget == 0 or tokens == 0) return 0;
    const fullness = @as(f64, @floatFromInt(tokens)) / @as(f64, @floatFromInt(budget));
    if (fullness < skip) return 0;
    const capped = @min(1.0, @max(skip, fullness));
    const ratio = 0.1 + ((capped - skip) / (1.0 - skip)) * (0.5 - 0.1);
    const n: usize = @intFromFloat(@floor(@as(f64, @floatFromInt(droppable)) * ratio));
    return @max(1, n);
}

pub fn urgency(fullness: f64) []const u8 {
    if (fullness < 0.3) return "low";
    if (fullness < 0.6) return "medium";
    return "high";
}

/// Coverage tier by support count: 0 none, 1 partial, >=2 strong.
pub fn supportCount(reflections: []const plug.Reflection, id: []const u8) usize {
    var n: usize = 0;
    for (reflections) |r| if (contains(r.supporting_observation_ids, id)) {
        n += 1;
    };
    return n;
}

pub fn tierName(count: usize) []const u8 {
    if (count == 0) return "none";
    if (count == 1) return "partial";
    return "strong";
}

fn dropRank(count: usize) u8 {
    if (count == 0) return 2;
    if (count == 1) return 1;
    return 0;
}

const Cand = struct { id: []const u8, index: usize, obs: plug.Observation, rank: u8 };

fn candLess(_: void, a: Cand, b: Cand) bool {
    if (a.rank != b.rank) return a.rank < b.rank;
    const ra = @backingInt(a.obs.relevance);
    const rb = @backingInt(b.obs.relevance);
    if (ra != rb) return ra < rb;
    const ta = timestampRank(a.obs.timestamp);
    const tb = timestampRank(b.obs.timestamp);
    if (ta != tb) return ta < tb;
    return a.index < b.index;
}

/// `selectDropCandidates`: strongest-covered, lowest-relevance, oldest first.
pub fn selectDrops(alloc: Allocator, ids: []const []const u8, observations: []const plug.Observation, max: usize, reflections: []const plug.Reflection) Allocator.Error![]const []const u8 {
    var cands: std.ArrayList(Cand) = .empty;
    defer cands.deinit(alloc);
    if (max == 0) return &.{};
    outer: for (ids, 0..) |id, i| {
        for (cands.items) |c| if (std.mem.eql(u8, c.id, id)) continue :outer;
        for (observations) |o| if (std.mem.eql(u8, o.id, id)) {
            try cands.append(alloc, .{ .id = id, .index = i, .obs = o, .rank = dropRank(supportCount(reflections, id)) });
            break;
        };
    }
    std.mem.sort(Cand, cands.items, {}, candLess);
    const n = @min(max, cands.items.len);
    const out = try alloc.alloc([]const u8, n);
    for (out, 0..) |*slot, i| slot.* = cands.items[i].id;
    return out;
}
