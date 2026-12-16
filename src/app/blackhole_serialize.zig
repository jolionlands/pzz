//! pi-blackhole 0.5.3 `src/om/serialize.ts` + `tokens.ts`, native: session
//! entries -> the `loop.Entry` records the observer reads.
const std = @import("std");
const builtin = @import("builtin");
const core = @import("../core.zig");
const loop = @import("blackhole_loop.zig");

const pi = core.session.pi_format;
const comp = core.session.pi_compaction;
const Value = std.json.Value;
const Allocator = std.mem.Allocator;

pub const unknown = "????-??-?? ??:??";

const Tm = extern struct {
    sec: c_int,
    min: c_int,
    hour: c_int,
    mday: c_int,
    mon: c_int,
    year: c_int,
    wday: c_int,
    yday: c_int,
    isdst: c_int,
    gmtoff: c_long,
    zone: ?[*:0]const u8,
};
const FileTime = extern struct { lo: u32, hi: u32 };
const SysTime = extern struct { year: u16, month: u16, wday: u16, day: u16, hour: u16, min: u16, sec: u16, ms: u16 };

fn calendar(buf: *[16]u8, year: i64, month: i64, day: i64, hour: i64, minute: i64) []const u8 {
    if (year < 0 or year > 9999 or month < 1 or month > 12 or day < 1 or day > 31 or hour < 0 or hour > 23 or minute < 0 or minute > 59) return unknown;
    // Zig 0.17 includes a sign for positive signed values. The local date
    // needs all 16 bytes for digits and separators.
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}", .{
        @as(u16, @intCast(year)),
        @as(u8, @intCast(month)),
        @as(u8, @intCast(day)),
        @as(u8, @intCast(hour)),
        @as(u8, @intCast(minute)),
    }) catch unknown;
}

fn winLocal(buf: *[16]u8, secs: i64) []const u8 {
    const k = struct {
        extern "kernel32" fn FileTimeToSystemTime(ft: *const FileTime, st: *SysTime) callconv(.winapi) c_int;
        extern "kernel32" fn SystemTimeToTzSpecificLocalTime(tz: ?*const anyopaque, utc: *const SysTime, local: *SysTime) callconv(.winapi) c_int;
    };
    const ticks = std.math.cast(u64, (@as(i128, secs) + 11_644_473_600) * 10_000_000) orelse return unknown;
    const ft: FileTime = .{ .lo = @truncate(ticks), .hi = @truncate(ticks >> 32) };
    var utc = std.mem.zeroes(SysTime);
    var local = std.mem.zeroes(SysTime);
    if (k.FileTimeToSystemTime(&ft, &utc) == 0 or k.SystemTimeToTzSpecificLocalTime(null, &utc, &local) == 0) return unknown;
    return calendar(buf, local.year, local.month, local.day, local.hour, local.min);
}

/// Package local time, including pre-epoch instants. Invalid/unrepresentable
/// dates and unavailable platform conversion use the package's explicit marker.
pub fn fmtLocalMs(buf: *[16]u8, ms: i64) []const u8 {
    // ECMAScript Date's TimeClip limit. Avoid platform overflow before conversion.
    if (ms < -8_640_000_000_000_000 or ms > 8_640_000_000_000_000) return unknown;
    const secs = @divFloor(ms, 1000);
    if (builtin.os.tag == .windows) return winLocal(buf, secs);
    if (!builtin.link_libc) return unknown;
    const c = struct {
        extern "c" fn localtime_r(time: *const i64, result: *Tm) ?*Tm;
    };
    var tm = std.mem.zeroes(Tm);
    if (c.localtime_r(&secs, &tm) == null) return unknown;
    return calendar(buf, @as(i64, tm.year) + 1900, @as(i64, tm.mon) + 1, tm.mday, tm.hour, tm.min);
}

fn digits(s: []const u8) ?i64 {
    if (s.len == 0) return null;
    for (s) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(i64, s, 10) catch null;
}

/// Pi ISO instant with Z or a numeric zone. Fractional seconds are truncated to
/// milliseconds like Date; invalid syntax returns null rather than implying UTC.
pub fn isoMs(iso: []const u8) ?i64 {
    if (iso.len < 20 or iso[4] != '-' or iso[7] != '-' or iso[10] != 'T' or iso[13] != ':' or iso[16] != ':') return null;
    const y = digits(iso[0..4]) orelse return null;
    const mo = digits(iso[5..7]) orelse return null;
    const d = digits(iso[8..10]) orelse return null;
    const h = digits(iso[11..13]) orelse return null;
    const mi = digits(iso[14..16]) orelse return null;
    const sec = digits(iso[17..19]) orelse return null;
    if (mo < 1 or mo > 12 or d < 1 or d > 31 or h > 23 or mi > 59 or sec > 59) return null;
    var at: usize = 19;
    var frac: i64 = 0;
    if (iso[at] == '.') {
        at += 1;
        const first = at;
        var scale: i64 = 100;
        while (at < iso.len and std.ascii.isDigit(iso[at])) : (at += 1) {
            if (scale != 0) {
                frac += (iso[at] - '0') * scale;
                scale = @divTrunc(scale, 10);
            }
        }
        if (at == first) return null;
    }
    if (at >= iso.len) return null;
    const zone = iso[at..];
    var offset: i64 = 0;
    if (std.mem.eql(u8, zone, "Z")) {
        // UTC.
    } else {
        if ((zone.len != 6 and zone.len != 5) or (zone[0] != '+' and zone[0] != '-')) return null;
        const zh = digits(zone[1..3]) orelse return null;
        const zm = if (zone.len == 6) blk: {
            if (zone[3] != ':') return null;
            break :blk digits(zone[4..6]) orelse return null;
        } else digits(zone[3..5]) orelse return null;
        if (zh > 23 or zm > 59) return null;
        offset = (zh * 60 + zm) * 60 * (if (zone[0] == '+') @as(i64, 1) else -1);
    }
    return (civilSecs(y, mo, d, h, mi, sec) - offset) * 1000 + frac;
}

fn civilSecs(y: i64, mo: i64, d: i64, h: i64, mi: i64, sec: i64) i64 {
    const yy = if (mo <= 2) y - 1 else y;
    const era = @divFloor(yy, 400);
    const yoe = yy - era * 400;
    const mp = @mod(mo + 9, 12);
    const doy = @divFloor(153 * mp + 2, 5) + d - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    const days = era * 146097 + doe - 719468;
    return ((days * 24 + h) * 60 + mi) * 60 + sec;
}

pub fn fmtLocalIso(buf: *[16]u8, iso: []const u8) []const u8 {
    return fmtLocalMs(buf, isoMs(iso) orelse return unknown);
}

fn stamp(a: Allocator, ms: ?i64, iso: ?[]const u8) Allocator.Error![]const u8 {
    var buf: [16]u8 = undefined;
    return a.dupe(u8, if (ms) |m| fmtLocalMs(&buf, m) else if (iso) |i| fmtLocalIso(&buf, i) else unknown);
}

fn strOf(v: ?Value) ?[]const u8 {
    const x = v orelse return null;
    return if (x == .string) x.string else null;
}

/// Text blocks joined by `\n`; a string content is used as is.
fn textOnly(a: Allocator, content: ?Value) Allocator.Error![]const u8 {
    const c = content orelse return "";
    if (c == .string) return c.string;
    if (c != .array) return "";
    var parts: std.ArrayList([]const u8) = .empty;
    for (c.array.items) |b| {
        if (b != .object) continue;
        if (!std.mem.eql(u8, strOf(b.object.get("type")) orelse "", "text")) continue;
        if (strOf(b.object.get("text"))) |t| try parts.append(a, t);
    }
    return std.mem.join(a, "\n", parts.items);
}

fn assistantBody(a: Allocator, content: ?Value) ![]const u8 {
    const c = content orelse return "[non-text content omitted]";
    if (c == .string) return c.string;
    if (c != .array) return "[non-text content omitted]";
    var lines: std.ArrayList([]const u8) = .empty;
    for (c.array.items) |b| {
        if (b != .object) {
            try lines.append(a, "[non-text content omitted]");
            continue;
        }
        const kind = strOf(b.object.get("type")) orelse "";
        if (std.mem.eql(u8, kind, "text")) {
            try lines.append(a, strOf(b.object.get("text")) orelse "[non-text content omitted]");
        } else if (std.mem.eql(u8, kind, "thinking")) {
            if (b.object.get("redacted")) |r| if (r == .bool and r.bool) continue;
            const t = strOf(b.object.get("thinking")) orelse {
                try lines.append(a, "[non-text content omitted]");
                continue;
            };
            try lines.append(a, try std.fmt.allocPrint(a, "[thinking: {s}]", .{t}));
        } else if (std.mem.eql(u8, kind, "toolCall") and strOf(b.object.get("name")) != null) {
            const args = b.object.get("arguments") orelse Value{ .object = .empty };
            const js = try comp.jsonStringify(a, args);
            try lines.append(a, try std.fmt.allocPrint(a, "[{s}({s})]", .{ strOf(b.object.get("name")) orelse "", js }));
        } else try lines.append(a, "[non-text content omitted]");
    }
    var keep: std.ArrayList([]const u8) = .empty;
    for (lines.items) |l| if (l.len != 0) try keep.append(a, l);
    return std.mem.join(a, "\n", keep.items);
}

fn tokens(text: []const u8) u64 {
    return (comp.utf16Len(text) + 3) / 4;
}

fn customTokens(content: ?Value) u64 {
    const c = content orelse return 0;
    if (c == .string) return tokens(c.string);
    if (c != .array) return 0;
    var count: u64 = 0;
    for (c.array.items) |b| {
        if (b != .object or !std.mem.eql(u8, strOf(b.object.get("type")) orelse "", "text")) continue;
        if (strOf(b.object.get("text"))) |text| count +|= tokens(text);
    }
    return count;
}

fn make(id: []const u8, kind: loop.Kind, toks: u64, text: []const u8, t: []const u8) loop.Entry {
    return .{ .id = id, .tokens = toks, .kind = kind, .content = text, .timestamp = t };
}

fn timestampMs(value: ?Value) ?i64 {
    const v = value orelse return null;
    const ms: f64 = switch (v) {
        .integer => return v.integer,
        .float => v.float,
        // The session reader preserves numeric spelling, including exponents.
        .number_string => |raw| std.fmt.parseFloat(f64, raw) catch return null,
        else => return null,
    };
    if (!std.math.isFinite(ms) or @abs(ms) > 8_640_000_000_000_000) return null;
    return @intFromFloat(ms);
}

fn messageEntry(a: Allocator, e: *const pi.Entry, id: []const u8) !?loop.Entry {
    if (e.excludedBash()) return null;
    const obj = e.messageObject() orelse return null;
    const role = strOf(obj.get("role")) orelse return null;
    const time = obj.get("timestamp");
    const t = try stamp(a, timestampMs(time), strOf(time));
    const content = obj.get("content");
    const text = if (std.mem.eql(u8, role, "assistant")) try assistantBody(a, content) else try textOnly(a, content);
    const head = if (std.mem.eql(u8, role, "user"))
        try std.fmt.allocPrint(a, "[User @ {s}]: {s}", .{ t, text })
    else if (std.mem.eql(u8, role, "assistant"))
        try std.fmt.allocPrint(a, "[Assistant @ {s}]: {s}", .{ t, text })
    else
        try std.fmt.allocPrint(a, "[Tool result for {s} @ {s}]: {s}", .{ strOf(obj.get("toolName")) orelse "undefined", t, text });
    const msg = try comp.entryMessage(e);
    const toks = if (msg) |m| try comp.estimateTokens(a, m) else 0;
    return make(id, .message, toks, head, t);
}

/// Source records and ledger markers of `entries`, in order.
pub fn render(a: Allocator, entries: []const pi.Entry) ![]loop.Entry {
    var out: std.ArrayList(loop.Entry) = .empty;
    for (entries) |*e| {
        const id = e.id() orelse continue;
        if (id.len == 0) continue;
        const t = try stamp(a, null, e.timestamp());
        switch (e.kind) {
            .message => if (try messageEntry(a, e, id)) |r| try out.append(a, r),
            .custom_message => {
                const text = try textOnly(a, e.field("content"));
                const head = if (e.stringField("customType")) |ct|
                    try std.fmt.allocPrint(a, "[Custom ({s}) @ {s}]: {s}", .{ ct, t, text })
                else
                    try std.fmt.allocPrint(a, "[Custom @ {s}]: {s}", .{ t, text });
                try out.append(a, make(id, .message, customTokens(e.field("content")), head, t));
            },
            .branch_summary => {
                const s = strOf(e.field("summary")) orelse continue;
                const head = try std.fmt.allocPrint(a, "[Branch summary @ {s}]: {s}", .{ t, s });
                try out.append(a, make(id, .summary, tokens(s), head, t));
            },
            .custom => {
                const ct = e.customType() orelse continue;
                if (std.mem.eql(u8, ct, "om.observations.recorded")) try out.append(a, .{ .id = id, .tokens = 0, .kind = .om_custom });
            },
            else => {},
        }
    }
    return out.toOwnedSlice(a);
}
