//! P01 D1 data-only replay. No clock, plugin host, OS zone or Node at runtime.
const std = @import("std");
const OhSnap = @import("ohsnap");
const dt = @import("datetime_data/format.zig");
const data = @import("datetime_data/tables.zig");
const a = std.testing.allocator;
const oh = OhSnap{};
const reference = @embedFile("datetime_data/vectors.json");
const Vector = struct { zone: []const u8, ms: i64, expected: []const u8 };
const Digest = struct { zone: []const u8, seed: u32, count: u32, sha256: []const u8 };
const Boundary = struct { zone: []const u8, count: u32, sha256: []const u8 };
const Provenance = struct {
    node: []const u8,
    icu: []const u8,
    tz: []const u8,
    cldr: []const u8,
    locale: []const u8,
    start: []const u8,
    end: []const u8,
    input_sha256: []const u8,
    pub fn format(self: Provenance, w: *std.Io.Writer) !void {
        try w.print("Node {s}; ICU {s}; tz {s}; CLDR {s}\n{s}\n[{s}, {s})", .{
            self.node, self.icu, self.tz, self.cldr, self.locale, self.start, self.end,
        });
    }
};
const Fixture = struct {
    provenance: Provenance,
    vectors: []const Vector,
    digests: []const Digest,
    boundaries: []const Boundary,
    fixed_offsets: struct { count: u32, sha256: []const u8 },
    invalid: []const []const u8,
};
const Shown = struct {
    value: dt.Formatted,
    pub fn format(self: Shown, w: *std.Io.Writer) !void {
        try w.print("{s}\n{s}\n{d}", .{ self.value.local, self.value.weekday, self.value.offset_seconds });
    }
};
fn fixture() !std.json.Parsed(Fixture) {
    return std.json.parseFromSlice(Fixture, a, reference, .{ .ignore_unknown_fields = true });
}

test "P01 D1 fixed midnight and rollover snapshot" {
    var buf: [128]u8 = undefined;
    try oh.snap(@src(),
        \\January 1, 2026 · 12:00:00 UTC
        \\Thursday
        \\0
    ).expectEqualFmt(Shown{ .value = try dt.render(&buf, "UTC", 1767225600000) });
    try oh.snap(@src(),
        \\December 31, 2025 · 04:00:00 PST
        \\Wednesday
        \\-28800
    ).expectEqualFmt(Shown{ .value = try dt.render(&buf, "America/Los_Angeles", 1767225600001) });
}

test "P01 D1 oracle vectors" {
    const parsed = try fixture();
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 1140), parsed.value.vectors.len);
    var buf: [128]u8 = undefined;
    for (parsed.value.vectors) |v| {
        errdefer std.debug.print("zone={s} ms={d}\n", .{ v.zone, v.ms });
        try oh.snap(@src(), v.expected).expectEqualFmt(Shown{ .value = try dt.render(&buf, v.zone, v.ms) });
    }
}

test "P01 D1 per-zone independent oracle digests" {
    const parsed = try fixture();
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 637), parsed.value.digests.len);
    var buf: [128]u8 = undefined;
    var row: [256]u8 = undefined;
    for (parsed.value.digests) |v| {
        var seed = v.seed;
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        for (0..v.count) |_| {
            seed = seed *% 1664525 +% 1013904223;
            // Independent, reproducible milliseconds across the entire admitted window.
            const ms: i64 = @mod(@as(i64, seed) * 1690, 7258118400000);
            const result = try dt.render(&buf, v.zone, ms);
            const text = try std.fmt.bufPrint(&row, "{d}\n{f}\n", .{ ms, Shown{ .value = result } });
            hash.update(text);
        }
        const actual = std.fmt.bytesToHex(hash.finalResult(), .lower);
        errdefer std.debug.print("digest zone={s}\n", .{v.zone});
        try std.testing.expectEqualStrings(v.sha256, &actual);
    }
}

test "P01 D1 rejects unknown names and out of window without fallback" {
    var buf: [128]u8 = undefined;
    try std.testing.expectError(error.TimeOutOfRange, dt.render(&buf, "UTC", -1));
    try std.testing.expectError(error.TimeOutOfRange, dt.render(&buf, "UTC", 7258118400000));
    try std.testing.expectError(error.TimeOutOfRange, dt.render(&buf, "UTC", std.math.maxInt(i64)));
    try std.testing.expectError(error.TimeOutOfRange, dt.render(&buf, "UTC", std.math.minInt(i64)));
    try std.testing.expectError(error.UnknownTimeZone, dt.render(&buf, "Etc/Unknown", 0));
    const long: [1024]u8 = @splat('x');
    try std.testing.expectError(error.UnknownTimeZone, dt.render(&buf, &long, 0));
    const parsed = try fixture();
    defer parsed.deinit();
    try std.testing.expect(parsed.value.invalid.len > 0);
    for (parsed.value.invalid) |name| {
        try std.testing.expectError(error.UnknownTimeZone, dt.render(&buf, name, 0));
    }
}

test "P01 D1 fixed offset grammar and local date outside UTC window" {
    var buf: [128]u8 = undefined;
    try oh.snap(@src(),
        \\December 31, 1969 · 12:01:00 GMT-23:59
        \\Wednesday
        \\-86340
    ).expectEqualFmt(Shown{ .value = try dt.render(&buf, "-2359", 0) });
    try std.testing.expectError(error.UnknownTimeZone, dt.render(&buf, "+24:00", 0));
    try std.testing.expectError(error.UnknownTimeZone, dt.render(&buf, "+05:30:00", 0));
    try std.testing.expectError(error.NoSpaceLeft, dt.render(buf[0..1], "UTC", 0));
}

test "P01 D1 generated table invariants" {
    try dt.validate();
}

fn digest(bytes: []const u8) [64]u8 {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
    return std.fmt.bytesToHex(hash, .lower);
}

test "P01 D1 provenance and fixture integrity" {
    try std.testing.expectEqualStrings("5bdc93cb1aede620607bc4ada73d650a54024feca32c8f0dfc93070c0723336d", &digest(reference));
    try std.testing.expectEqualStrings(data.transitions_sha256, &digest(data.transition_file));
    const parsed = try fixture();
    defer parsed.deinit();
    try std.testing.expectEqualStrings(data.input_sha256, parsed.value.provenance.input_sha256);
    try oh.snap(@src(),
        \\Node 25.9.0; ICU 78.2; tz 2026a; CLDR 48.0
        \\en-US
        \\[1970-01-01T00:00:00.000Z, 2200-01-01T00:00:00.000Z)
    ).expectEqualFmt(parsed.value.provenance);
}

fn hashFixed(hash: *std.crypto.hash.sha2.Sha256, name: []const u8) !void {
    var buf: [128]u8 = undefined;
    var row: [256]u8 = undefined;
    const value = try dt.render(&buf, name, 0);
    hash.update(try std.fmt.bufPrint(&row, "{s}\n{f}\n", .{ name, Shown{ .value = value } }));
}

test "P01 D1 all fixed offset spellings oracle digest" {
    const parsed = try fixture();
    defer parsed.deinit();
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    var name: [6]u8 = undefined;
    var count: u32 = 0;
    for ("+-") |sign| {
        for (0..24) |hour| {
            try hashFixed(&hash, try std.fmt.bufPrint(&name, "{c}{d:0>2}", .{ sign, hour }));
            count += 1;
            for (0..60) |minute| {
                try hashFixed(&hash, try std.fmt.bufPrint(&name, "{c}{d:0>2}{d:0>2}", .{ sign, hour, minute }));
                try hashFixed(&hash, try std.fmt.bufPrint(&name, "{c}{d:0>2}:{d:0>2}", .{ sign, hour, minute }));
                count += 2;
            }
        }
    }
    try std.testing.expectEqual(@as(u32, 5808), count);
    try std.testing.expectEqual(parsed.value.fixed_offsets.count, count);
    try std.testing.expectEqualStrings(parsed.value.fixed_offsets.sha256, &std.fmt.bytesToHex(hash.finalResult(), .lower));
}

test "P01 D1 every transition boundary and interval oracle digest" {
    const parsed = try fixture();
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 637), parsed.value.boundaries.len);
    var buf: [128]u8 = undefined;
    var row: [256]u8 = undefined;
    for (parsed.value.boundaries) |v| {
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        const len = try dt.transitionCount(v.zone);
        var count: u32 = 0;
        for (0..len) |i| {
            const t = try dt.transitionMs(v.zone, i);
            const next = if (i + 1 < len) try dt.transitionMs(v.zone, i + 1) else 7258118400000;
            for ([_]i64{ t - 1, t, t + 1, @divFloor(t + next - 1, 2) }) |ms| {
                if (ms < 0) continue;
                const result = try dt.render(&buf, v.zone, ms);
                const text = try std.fmt.bufPrint(&row, "{d}\n{f}\n", .{ ms, Shown{ .value = result } });
                hash.update(text);
                count += 1;
            }
        }
        const actual = std.fmt.bytesToHex(hash.finalResult(), .lower);
        errdefer std.debug.print("boundary zone={s}\n", .{v.zone});
        try std.testing.expectEqual(v.count, count);
        try std.testing.expectEqualStrings(v.sha256, &actual);
        try std.testing.expectError(error.InvalidData, dt.transitionMs(v.zone, len));
    }
}
