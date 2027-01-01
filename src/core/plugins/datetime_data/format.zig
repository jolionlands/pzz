//! Pure, unregistered consumer of P01's generated Intl data.
//! Accepts an explicit, already-trimmed zone only. No default zone, clock or host I/O.
const std = @import("std");
const data = @import("tables.zig");

pub const Error = error{ TimeOutOfRange, UnknownTimeZone, InvalidData, NoSpaceLeft, Overflow };
pub const Formatted = struct {
    local: []const u8,
    weekday: []const u8,
    offset_seconds: i32,
};
const Zone = union(enum) { named: data.Range, fixed: i32 };
const Date = struct { year: i64, month: usize, day: i64 };

// A test and not a compile-time check: the compiler took half of the test build to walk these tables.
test "the generated datetime data is valid" {
    try validate();
}

// Names are bounded before copying; the caller retains the original spelling for the echo.
fn lookup(name: []const u8) Error!Zone {
    if (name.len == 0 or name.len > 256) return error.UnknownTimeZone;
    if (name[0] == '+' or name[0] == '-') return .{ .fixed = try fixedOffset(name) };
    var key: [256]u8 = undefined;
    for (name, 0..) |c, i| key[i] = std.ascii.toLower(c);
    var lo: usize = 0;
    var hi: usize = data.names.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        switch (std.mem.order(u8, key[0..name.len], data.names[mid].key)) {
            .lt => hi = mid,
            .gt => lo = mid + 1,
            .eq => return .{ .named = data.ranges[data.names[mid].series] },
        }
    }
    return error.UnknownTimeZone;
}

fn twoDigits(text: []const u8) Error!i32 {
    if (!std.ascii.isDigit(text[0]) or !std.ascii.isDigit(text[1])) return error.UnknownTimeZone;
    return @as(i32, text[0] - '0') * 10 + (text[1] - '0');
}

fn fixedOffset(name: []const u8) Error!i32 {
    const minute: i32 = switch (name.len) {
        3 => 0,
        5 => try twoDigits(name[3..5]),
        6 => blk: {
            if (name[3] != ':') return error.UnknownTimeZone;
            break :blk try twoDigits(name[4..6]);
        },
        else => return error.UnknownTimeZone,
    };
    const hour = try twoDigits(name[1..3]);
    if (hour > 23 or minute > 59) return error.UnknownTimeZone;
    const seconds = (hour * 60 + minute) * 60; // bounded above by 86340
    return if (name[0] == '-') -seconds else seconds;
}

fn at(index: usize) i64 {
    return @intCast(std.mem.readInt(u40, data.transitions[index * 6 ..][0..5], .little));
}

fn stateAt(range: data.Range, seconds: i64) data.State {
    var lo: usize = 0;
    var hi: usize = range.len;
    // Upper bound: the new state applies AT the transition, not after it.
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (at(range.start + mid) <= seconds) lo = mid + 1 else hi = mid;
    }
    const state = data.transitions[(@as(usize, range.start) + lo - 1) * 6 + 5];
    return data.states[state];
}

// Proleptic Gregorian civil date from epoch days (400-year eras).
// UTC range admission plus the validated +/-26h offset bounds every intermediate.
fn civil(days: i64) Date {
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divTrunc(doe - @divTrunc(doe, 1460) + @divTrunc(doe, 36524) - @divTrunc(doe, 146096), 365);
    var year = yoe + era * 400;
    const doy = doe - (365 * yoe + @divTrunc(yoe, 4) - @divTrunc(yoe, 100));
    const mp = @divTrunc(5 * doy + 2, 153);
    const day = doy - @divTrunc(153 * mp + 2, 5) + 1;
    const month = mp + @as(i64, if (mp < 10) 3 else -9);
    if (month <= 2) year += 1;
    return .{ .year = year, .month = @intCast(month - 1), .day = day };
}

/// Writes only the local string into buf; weekday and zone names borrow the tables.
/// Milliseconds affect window admission but Intl's displayed seconds are truncated.
pub fn render(buf: []u8, name: []const u8, ms: i64) Error!Formatted {
    if (ms < data.start_ms or ms >= data.end_ms) return error.TimeOutOfRange;
    const seconds = @divFloor(ms, 1000);
    const state: data.State = switch (try lookup(name)) {
        .named => |range| stateAt(range, seconds),
        .fixed => |offset| .{ .offset = offset, .short = data.fixed_names[@intCast(@divExact(offset, 60) + 1439)] },
    };
    const local = try std.math.add(i64, seconds, state.offset);
    const days = @divFloor(local, 86400);
    const date = civil(days);
    const time = @mod(local, 86400);
    const hour: usize = @intCast(@divTrunc(time, 3600));
    const text = try std.fmt.bufPrint(buf, "{s} {d}, {d} · {s}:{d:0>2}:{d:0>2} {s}", .{
        data.months[date.month], date.day, date.year, data.hours[hour],
        @as(u8, @intCast(@divTrunc(@mod(time, 3600), 60))), @as(u8, @intCast(@mod(time, 60))), state.short,
    });
    return .{ .local = text, .weekday = data.weekdays[@intCast(@mod(days + 4, 7))], .offset_seconds = state.offset };
}

// Read-only iteration for data qualification. Fixed offsets have one initial state.
pub fn transitionCount(name: []const u8) Error!usize {
    return switch (try lookup(name)) { .named => |range| range.len, .fixed => 1 };
}

pub fn transitionMs(name: []const u8, index: usize) Error!i64 {
    switch (try lookup(name)) {
        .named => |range| {
            if (index >= range.len) return error.InvalidData;
            return try std.math.mul(i64, at(range.start + index), 1000);
        },
        .fixed => {
            if (index != 0) return error.InvalidData;
            return 0;
        },
    }
}

/// Used at comptime and by the test root; no unchecked table indices reach lookup.
pub fn validate() Error!void {
    if (!std.mem.startsWith(u8, data.transition_file, "PZDT1\n")) return error.InvalidData;
    if (std.mem.indexOf(u8, data.transition_file[0..256], data.input_sha256) == null) return error.InvalidData;
    if (data.transitions.len == 0 or data.transitions.len > 1024 * 1024 or data.transitions.len % 6 != 0) return error.InvalidData;
    if (data.states.len == 0 or data.states.len > 256 or data.names.len > 1024 or data.ranges.len > 1024) return error.InvalidData;
    if (data.months.len != 12 or data.weekdays.len != 7 or data.hours.len != 24 or data.fixed_names.len != 2879) return error.InvalidData;
    for (data.states) |state| {
        if (state.offset < -26 * 3600 or state.offset > 26 * 3600 or state.short.len == 0 or state.short.len > 32) return error.InvalidData;
    }
    for (data.names, 0..) |name, i| {
        if (name.key.len == 0 or name.key.len > 256 or name.series >= data.ranges.len) return error.InvalidData;
        for (name.key) |c| if (c >= 128 or std.ascii.isUpper(c)) return error.InvalidData;
        if (i > 0 and std.mem.order(u8, data.names[i - 1].key, name.key) != .lt) return error.InvalidData;
    }
    var total: usize = 0;
    for (data.ranges) |range| {
        if (range.start != total or range.len == 0 or range.len > 1024) return error.InvalidData;
        total = try std.math.add(usize, total, range.len);
        if (total > data.transitions.len / 6 or at(range.start) != 0) return error.InvalidData;
        for (0..range.len) |i| {
            const pos = @as(usize, range.start) + i;
            const t = at(pos);
            if (t < 0 or t >= @divExact(data.end_ms, 1000)) return error.InvalidData;
            if (i > 0 and t <= at(pos - 1)) return error.InvalidData;
            if (data.transitions[pos * 6 + 5] >= data.states.len) return error.InvalidData;
        }
    }
    if (total != data.transitions.len / 6) return error.InvalidData;
}
