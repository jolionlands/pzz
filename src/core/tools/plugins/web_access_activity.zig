//! The `pi-web-access` activity monitor (`activity.ts:1-101`), native.
//!
//! The package logs every search request at the start and completes it with
//! the HTTP status, keeps the last ten, and remembers the rate-limit window.
//! The `ctrl+shift+w` shortcut renders them into a widget (`index.ts:995-1024`,
//! `:1798-1812`).
//!
//! pz's backends are the tool's own calls (`web_access_search.zig`), so the
//! monitor is filled there: one entry per provider request, keyed by a token.
//! The table is a process-wide ring of ten, exactly the package's
//! `maxEntries` (`activity.ts:30`), and every string is copied into the entry:
//! nothing here outlives the call that logged it.
const std = @import("std");
const iog = @import("iog");

/// `activity.ts:30`.
pub const max_entries = 10;

/// `activity.ts:38-44`: ten requests inside `windowMs`.
pub const RateLimit = struct {
    used: usize = 0,
    max: usize = 10,
    /// Milliseconds until the oldest request leaves the window, `0` when the
    /// window is empty.
    resets_in_ms: i64 = 0,
};

pub const Kind = enum { api, fetch };

pub const Entry = struct {
    id: u64,
    kind: Kind,
    /// The query of an API call or the URL of a fetch, copied.
    target: [160]u8 = @splat(0),
    target_len: usize = 0,
    /// The provider id an API call asked (`brave`, `exa`, ...), copied.
    provider: [32]u8 = @splat(0),
    provider_len: usize = 0,
    start_ms: i64,
    end_ms: ?i64 = null,
    status: ?u16 = null,
    @"error": bool = false,

    pub fn targetSlice(self: *const Entry) []const u8 {
        return self.target[0..self.target_len];
    }

    pub fn providerSlice(self: *const Entry) []const u8 {
        return self.provider[0..self.provider_len];
    }
};

var g_entries: [max_entries]Entry = @splat(.{ .id = 0, .kind = .api, .start_ms = 0 });
var g_len: usize = 0;
var g_next_id: u64 = 1;
var g_rate: RateLimit = .{};
/// The curator window searches from its own threads while the run reads the
/// monitor for its widget (P23-C), so the table has a lock.
var g_mu: std.Io.Mutex = .init;

fn lock() void {
    g_mu.lockUncancelable(iog.get());
}

fn unlock() void {
    g_mu.unlock(iog.get());
}

/// `logStart` (`activity.ts:46-61`): one request, still pending.
pub fn start(kind: Kind, provider: []const u8, target: []const u8) u64 {
    lock();
    defer unlock();
    const id = g_next_id;
    g_next_id += 1;
    var entry: Entry = .{ .id = id, .kind = kind, .start_ms = iog.unixMilli() };
    const target_len = @min(target.len, entry.target.len);
    @memcpy(entry.target[0..target_len], target[0..target_len]);
    entry.target_len = target_len;
    const provider_len = @min(provider.len, entry.provider.len);
    @memcpy(entry.provider[0..provider_len], provider[0..provider_len]);
    entry.provider_len = provider_len;
    if (g_len == max_entries) {
        // `this.entries.shift()` (`activity.ts:56`).
        std.mem.copyForwards(Entry, g_entries[0 .. max_entries - 1], g_entries[1..max_entries]);
        g_len -= 1;
    }
    g_entries[g_len] = entry;
    g_len += 1;
    g_rate.used += 1;
    g_rate.resets_in_ms = @max(g_rate.resets_in_ms, 60_000);
    return id;
}

fn find(id: u64) ?*Entry {
    for (g_entries[0..g_len]) |*entry| {
        if (entry.id == id) return entry;
    }
    return null;
}

/// `logComplete` (`activity.ts:63-70`).
pub fn complete(id: u64, status: u16) void {
    lock();
    defer unlock();
    const entry = find(id) orelse return;
    entry.end_ms = iog.unixMilli();
    entry.status = status;
}

/// `logError` (`activity.ts:72-79`).
pub fn fail(id: u64) void {
    lock();
    defer unlock();
    const entry = find(id) orelse return;
    entry.end_ms = iog.unixMilli();
    entry.@"error" = true;
}

pub fn entries() []const Entry {
    return g_entries[0..g_len];
}

pub fn rateLimit() RateLimit {
    lock();
    defer unlock();
    return g_rate;
}

/// A copy of the monitor's entries, for a reader that renders them while
/// another thread may log a request.
pub fn snapshotEntries(out: *[max_entries]Entry) []const Entry {
    lock();
    defer unlock();
    @memcpy(out[0..g_len], g_entries[0..g_len]);
    return out[0..g_len];
}

/// `clear` (`activity.ts:88-92`).
pub fn clear() void {
    lock();
    defer unlock();
    g_len = 0;
    g_next_id = 1;
    g_rate = .{};
}

/// `formatEntryLine` (`index.ts:1026-1059`): the type, the target, the status,
/// the duration and an indicator.
pub fn formatEntryLine(buf: []u8, entry: Entry) []const u8 {
    var out = std.Io.Writer.fixed(buf);
    const type_str = switch (entry.kind) {
        .api => "API",
        .fetch => "GET",
    };
    var target_buf: [64]u8 = undefined;
    const target = switch (entry.kind) {
        .api => blk: {
            const clipped = truncate(entry.targetSlice(), 28);
            break :blk std.fmt.bufPrint(&target_buf, "\"{s}\"", .{clipped}) catch clipped;
        },
        .fetch => blk: {
            const url = stripScheme(entry.targetSlice());
            break :blk truncate(url, 30);
        },
    };
    const now = iog.unixMilli();
    const end = entry.end_ms orelse now;
    const duration_ms = @max(end - entry.start_ms, 0);
    const seconds: f64 = @as(f64, @floatFromInt(duration_ms)) / 1000.0;
    var status_buf: [8]u8 = undefined;
    var indicator: []const u8 = undefined;
    const status_text = if (entry.@"error")
        "err"
    else if (entry.status) |status|
        if (status == 0) "abort" else std.fmt.bufPrint(&status_buf, "{d}", .{status}) catch "?"
    else
        "...";
    indicator = if (entry.@"error")
        "✗"
    else if (entry.status) |status|
        if (status == 0) "○" else if (status >= 200 and status < 300) "✓" else "✗"
    else
        "⋯";
    out.print("{s: <4} {s: <32} {s: >5} {d: >5.1}s {s}", .{ type_str, target, status_text, seconds, indicator }) catch
        return out.buffered();
    return out.buffered();
}

fn truncate(value: []const u8, width: usize) []const u8 {
    return value[0..@min(value.len, width)];
}

fn stripScheme(url: []const u8) []const u8 {
    if (std.mem.startsWith(u8, url, "https://")) return url["https://".len..];
    if (std.mem.startsWith(u8, url, "http://")) return url["http://".len..];
    return url;
}

test "P23B activity: the widget renders the package's entry line" {
    clear();
    defer clear();
    const id = start(.api, "brave", "typescript best practices");
    complete(id, 200);
    const list = entries();
    try std.testing.expectEqual(@as(usize, 1), list.len);
    var buf: [256]u8 = undefined;
    const line = formatEntryLine(&buf, list[0]);
    try std.testing.expect(std.mem.startsWith(u8, line, "API  \"typescript best practices\""));
    try std.testing.expect(std.mem.indexOf(u8, line, "  200") != null);
    try std.testing.expect(std.mem.endsWith(u8, line, "✓"));

    const fetch_id = start(.fetch, "", "https://docs.example.com/article");
    fail(fetch_id);
    const after = entries();
    var buf2: [256]u8 = undefined;
    const fetch_line = formatEntryLine(&buf2, after[after.len - 1]);
    try std.testing.expect(std.mem.startsWith(u8, fetch_line, "GET  docs.example.com/article"));
    try std.testing.expect(std.mem.endsWith(u8, fetch_line, "✗"));
}

test "P23B activity: ten entries at most, the oldest dropped" {
    clear();
    defer clear();
    var i: usize = 1;
    while (i <= 12) : (i += 1) {
        var name: [16]u8 = undefined;
        const query = try std.fmt.bufPrint(&name, "q{d}", .{i});
        _ = start(.api, "exa", query);
    }
    const list = entries();
    try std.testing.expectEqual(max_entries, list.len);
    try std.testing.expectEqualStrings("q3", list[0].targetSlice());
    try std.testing.expectEqualStrings("q12", list[max_entries - 1].targetSlice());
}
