//! Unregistered P01 datetime surface. Production clock/default-zone wiring is separate.
const std = @import("std");
const formatter = @import("datetime_data/format.zig");
const jstext = @import("../jstext.zig");

pub const name = "datetime";
pub const label = "Date/Time";
pub const description = "Get the current date and time. Returns ISO UTC, formatted local, weekday, unix epoch, and timezone.";
pub const source_sha256 = "21de94a1e9a3d856d449759e871b6ef741c64ddf8a0d376f6702f60ff5beb170";
pub const plan = false;
pub const network = false;
pub const schema_json = "{\"type\":\"object\",\"properties\":{\"tz\":{\"description\":\"IANA timezone name (e.g. 'America/Los_Angeles', 'Europe/Berlin'). Defaults to system local. Pass 'UTC' for UTC.\",\"type\":\"string\"}}}";
pub const Outcome = @import("../tools/plugin.zig").Outcome;
/// Required execution-time wall clock. No Call.at_ms / Ctx.now_ms fallback.
pub const Clock = struct {
    context: ?*anyopaque,
    sample: *const fn (?*anyopaque) anyerror!i64,
};
/// Models both Intl constructors on the default path, in order. Reply bytes
/// may be borrowed until the next get call. `failure` is an Intl message;
/// infrastructural failures must be returned as named Zig errors instead.
/// The adapter supplies Node-compatible names; this module never guesses one.
pub const DefaultZone = struct {
    pub const Phase = enum { formatting, resolved };
    pub const Reply = union(enum) { zone: []const u8, failure: []const u8 };
    context: ?*anyopaque,
    get: *const fn (?*anyopaque, Phase) anyerror!Reply,
};
pub const Providers = struct { clock: Clock, default_zone: DefaultZone };

/// tz is schema-validated optional string. Output owns all bytes; no input borrow escapes.
pub fn execute(alloc: std.mem.Allocator, providers: Providers, tz: ?[]const u8) !Outcome {
    const ms = try providers.clock.sample(providers.clock.context);
    const trimmed = if (tz) |text| jstext.trim(text) else null;
    const echo = trimmed orelse "undefined";
    const explicit = if (trimmed) |text| text.len != 0 else false;
    const zone = if (explicit) echo else switch (try providers.default_zone.get(providers.default_zone.context, .formatting)) {
        .zone => |text| text,
        .failure => |message| return invalid(alloc, echo, message),
    };
    var local_buf: [128]u8 = undefined;
    const parts = formatter.render(&local_buf, zone, ms) catch |err| switch (err) {
        error.UnknownTimeZone => {
            if (!explicit) return error.InvalidDefaultTimeZone;
            const message = try std.fmt.allocPrint(alloc, "Invalid time zone specified: {s}", .{echo});
            defer alloc.free(message);
            return invalid(alloc, echo, message);
        },
        else => return err,
    };
    const resolved = if (explicit) echo else switch (try providers.default_zone.get(providers.default_zone.context, .resolved)) {
        .zone => |text| text,
        .failure => |message| return invalid(alloc, echo, message),
    };
    var iso_buf: [24]u8 = undefined;
    const iso = try isoText(&iso_buf, ms);
    const unix = @divFloor(ms, 1000);
    const text = try std.fmt.allocPrint(alloc, "UTC: {s}\nLocal: {s}\nWeekday: {s}\nTimezone: {s}\nUnix: {d}", .{
        iso, parts.local, parts.weekday, resolved, unix,
    });
    errdefer alloc.free(text);
    const details = try std.json.Stringify.valueAlloc(alloc, .{
        .iso = iso, .unix = unix, .timezone = resolved, .weekday = parts.weekday,
    }, .{});
    return .{ .text = text, .details_json = details };
}

fn invalid(alloc: std.mem.Allocator, tz: []const u8, message: []const u8) !Outcome {
    return .{ .text = try std.fmt.allocPrint(alloc, "Invalid timezone \"{s}\": {s}", .{ tz, message }), .is_err = true };
}

// Called only after the table window has admitted ms (1970 through 2199).
// This is UTC, independent of the local offset and of the default-zone adapter.
fn isoText(buf: *[24]u8, ms: i64) ![]const u8 {
    const seconds: u64 = @intCast(@divFloor(ms, 1000));
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = seconds };
    const year_day = epoch.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_seconds = epoch.getDaySeconds();
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{
        year_day.year, month_day.month.numeric(), @as(u16, month_day.day_index) + 1,
        day_seconds.getHoursIntoDay(), day_seconds.getMinutesIntoHour(), day_seconds.getSecondsIntoMinute(), @as(u16, @intCast(@mod(ms, 1000))),
    });
}
