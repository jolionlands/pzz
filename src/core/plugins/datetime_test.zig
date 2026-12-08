const std = @import("std");
const OhSnap = @import("ohsnap");
const dt = @import("datetime.zig");
const a = std.testing.allocator;
const oh = OhSnap{};
const Fake = struct {
    ms: i64 = 1767225600000,
    samples: usize = 0,
    defaults: usize = 0,
    zone: []const u8 = "UTC",
    failure: ?[]const u8 = null,
    fail_phase: ?dt.DefaultZone.Phase = null,
    infra: bool = false,
    fn failClock(_: ?*anyopaque) !i64 {
        return error.ClockUnavailable;
    }
    fn sample(ctx: ?*anyopaque) !i64 {
        const self: *Fake = @ptrCast(@alignCast(ctx.?));
        self.samples += 1;
        return self.ms;
    }
    fn get(ctx: ?*anyopaque, phase: dt.DefaultZone.Phase) !dt.DefaultZone.Reply {
        const self: *Fake = @ptrCast(@alignCast(ctx.?));
        self.defaults += 1;
        if (self.infra) return error.ZoneProviderUnavailable;
        if (self.failure) |text| {
            if (self.fail_phase == null or self.fail_phase.? == phase) return .{ .failure = text };
        }
        return .{ .zone = self.zone };
    }
    fn providers(self: *Fake) dt.Providers {
        return .{ .clock = .{ .context = self, .sample = sample }, .default_zone = .{ .context = self, .get = get } };
    }
};
const Shown = struct {
    result: dt.Outcome,
    pub fn format(self: Shown, w: *std.Io.Writer) !void {
        try w.print("{s}\ndetails: {s}\nis_err: {}", .{ self.result.text, self.result.details_json orelse "null", self.result.is_err });
    }
};
test "P01 datetime UTC midnight exact owned outcome" {
    var fake: Fake = .{};
    const result = try dt.execute(a, fake.providers(), "UTC");
    defer result.deinit(a);
    try oh.snap(@src(),
        \\UTC: 2026-01-01T00:00:00.000Z
        \\Local: January 1, 2026 · 12:00:00 UTC
        \\Weekday: Thursday
        \\Timezone: UTC
        \\Unix: 1767225600
        \\details: {"iso":"2026-01-01T00:00:00.000Z","unix":1767225600,"timezone":"UTC","weekday":"Thursday"}
        \\is_err: false
    ).expectEqualFmt(Shown{ .result = result });
    try std.testing.expectEqual(@as(usize, 1), fake.samples);
    try std.testing.expectEqual(@as(usize, 0), fake.defaults);
}

test "P01 datetime UTC noon exact outcome" {
    var fake: Fake = .{ .ms = 1767268800999 };
    const result = try dt.execute(a, fake.providers(), "UTC");
    defer result.deinit(a);
    try oh.snap(@src(),
        \\UTC: 2026-01-01T12:00:00.999Z
        \\Local: January 1, 2026 · 12:00:00 UTC
        \\Weekday: Thursday
        \\Timezone: UTC
        \\Unix: 1767268800
        \\details: {"iso":"2026-01-01T12:00:00.999Z","unix":1767268800,"timezone":"UTC","weekday":"Thursday"}
        \\is_err: false
    ).expectEqualFmt(Shown{ .result = result });
}

test "P01 datetime LA rollover exact outcome" {
    var fake: Fake = .{ .ms = 1767225600001 };
    const result = try dt.execute(a, fake.providers(), "America/Los_Angeles");
    defer result.deinit(a);
    try oh.snap(@src(),
        \\UTC: 2026-01-01T00:00:00.001Z
        \\Local: December 31, 2025 · 04:00:00 PST
        \\Weekday: Wednesday
        \\Timezone: America/Los_Angeles
        \\Unix: 1767225600
        \\details: {"iso":"2026-01-01T00:00:00.001Z","unix":1767225600,"timezone":"America/Los_Angeles","weekday":"Wednesday"}
        \\is_err: false
    ).expectEqualFmt(Shown{ .result = result });
}

// A multi-field comparison with fixed expectations; details are deliberately
// assembled literally to check JSON key order rather than parsing it away.
fn expectFields(result: dt.Outcome, iso: []const u8, unix: i64, local: []const u8, weekday: []const u8, zone: []const u8) !void {
    const expected = try std.fmt.allocPrint(a, "UTC: {s}\nLocal: {s}\nWeekday: {s}\nTimezone: {s}\nUnix: {d}\ndetails: {{\"iso\":\"{s}\",\"unix\":{d},\"timezone\":\"{s}\",\"weekday\":\"{s}\"}}\nis_err: false", .{
        iso, local, weekday, zone, unix, iso, unix, zone, weekday,
    });
    defer a.free(expected);
    try oh.snap(@src(), expected).expectEqualFmt(Shown{ .result = result });
}

test "P01 datetime aliases fixed offsets and Unicode trim echo" {
    const Case = struct { input: []const u8, echo: []const u8, local: []const u8 };
    for ([_]Case{
        .{ .input = "\u{feff}\u{a0}utc\u{2029}\u{3000}", .echo = "utc", .local = "January 1, 2026 · 12:00:00 UTC" },
        .{ .input = "Zulu", .echo = "Zulu", .local = "January 1, 2026 · 12:00:00 UTC" },
        .{ .input = "GMT0", .echo = "GMT0", .local = "January 1, 2026 · 12:00:00 UTC" },
        .{ .input = " Asia/Calcutta ", .echo = "Asia/Calcutta", .local = "January 1, 2026 · 05:30:00 GMT+5:30" },
        .{ .input = "+05", .echo = "+05", .local = "January 1, 2026 · 05:00:00 GMT+5" },
        .{ .input = "+0530", .echo = "+0530", .local = "January 1, 2026 · 05:30:00 GMT+5:30" },
        .{ .input = " +05:30 ", .echo = "+05:30", .local = "January 1, 2026 · 05:30:00 GMT+5:30" },
    }) |c| {
        var fake: Fake = .{};
        const result = try dt.execute(a, fake.providers(), c.input);
        defer result.deinit(a);
        try expectFields(result, "2026-01-01T00:00:00.000Z", 1767225600, c.local, "Thursday", c.echo);
        try std.testing.expectEqual(@as(usize, 1), fake.samples);
        try std.testing.expectEqual(@as(usize, 0), fake.defaults);
    }
}

test "P01 datetime default provider missing blank and Unicode whitespace" {
    for ([_]?[]const u8{ null, "", " \t\r\n", "\u{a0}\u{feff}\u{2028}" }) |input| {
        var fake: Fake = .{ .zone = "America/Los_Angeles", .ms = 1767225600001 };
        const result = try dt.execute(a, fake.providers(), input);
        defer result.deinit(a);
        try expectFields(result, "2026-01-01T00:00:00.001Z", 1767225600, "December 31, 2025 · 04:00:00 PST", "Wednesday", "America/Los_Angeles");
        try std.testing.expectEqual(@as(usize, 1), fake.samples);
        try std.testing.expectEqual(@as(usize, 2), fake.defaults);
    }
}

test "P01 datetime default resolver failures preserve undefined versus blank" {
    for ([_]dt.DefaultZone.Phase{ .formatting, .resolved }) |phase| {
        for ([_]?[]const u8{ null, " \u{feff}" }) |input| {
            var fake: Fake = .{ .failure = "default resolver failed", .fail_phase = phase };
            const result = try dt.execute(a, fake.providers(), input);
            defer result.deinit(a);
            const expected = if (input == null)
                "Invalid timezone \"undefined\": default resolver failed\ndetails: null\nis_err: true"
            else "Invalid timezone \"\": default resolver failed\ndetails: null\nis_err: true";
            try oh.snap(@src(), expected).expectEqualFmt(Shown{ .result = result });
            try std.testing.expectEqual(@as(usize, 1), fake.samples);
            try std.testing.expectEqual(@as(usize, if (phase == .formatting) 1 else 2), fake.defaults);
        }
    }
}

test "P01 datetime invalid explicit timezone exact failure" {
    var fake: Fake = .{};
    const result = try dt.execute(a, fake.providers(), " \u{feff}Invalid/Missing ");
    defer result.deinit(a);
    try oh.snap(@src(),
        \\Invalid timezone "Invalid/Missing": Invalid time zone specified: Invalid/Missing
        \\details: null
        \\is_err: true
    ).expectEqualFmt(Shown{ .result = result });
    try std.testing.expectEqual(@as(usize, 1), fake.samples);
    try std.testing.expectEqual(@as(usize, 0), fake.defaults);
}

test "P01 datetime selected DST table boundary vectors" {
    const Case = struct { ms: i64, iso: []const u8, local: []const u8, weekday: []const u8 };
    // Pinned D1 table vectors, not a newly executed Node oracle.
    for ([_]Case{
        .{ .ms = 1772953199999, .iso = "2026-03-08T06:59:59.999Z", .local = "March 8, 2026 · 01:59:59 EST", .weekday = "Sunday" },
        .{ .ms = 1772953200000, .iso = "2026-03-08T07:00:00.000Z", .local = "March 8, 2026 · 03:00:00 EDT", .weekday = "Sunday" },
        .{ .ms = 1793512799999, .iso = "2026-11-01T05:59:59.999Z", .local = "November 1, 2026 · 01:59:59 EDT", .weekday = "Sunday" },
        .{ .ms = 1793512800000, .iso = "2026-11-01T06:00:00.000Z", .local = "November 1, 2026 · 01:00:00 EST", .weekday = "Sunday" },
    }) |c| {
        var fake: Fake = .{ .ms = c.ms };
        const result = try dt.execute(a, fake.providers(), "US/Eastern");
        defer result.deinit(a);
        try expectFields(result, c.iso, @divFloor(c.ms, 1000), c.local, c.weekday, "US/Eastern");
    }
}

test "P01 datetime window edges and named infrastructure errors" {
    for ([_]i64{ -1, 7258118400000, std.math.minInt(i64), std.math.maxInt(i64) }) |ms| {
        var fake: Fake = .{ .ms = ms };
        try std.testing.expectError(error.TimeOutOfRange, dt.execute(a, fake.providers(), "UTC"));
        try std.testing.expectEqual(@as(usize, 1), fake.samples);
    }
    var fake: Fake = .{ .ms = 0 };
    const first = try dt.execute(a, fake.providers(), "-2359");
    defer first.deinit(a);
    try expectFields(first, "1970-01-01T00:00:00.000Z", 0, "December 31, 1969 · 12:01:00 GMT-23:59", "Wednesday", "-2359");
    fake.ms = 7258118399999;
    const last = try dt.execute(a, fake.providers(), "UTC");
    defer last.deinit(a);
    try expectFields(last, "2199-12-31T23:59:59.999Z", 7258118399, "December 31, 2199 · 11:59:59 UTC", "Tuesday", "UTC");
    fake.infra = true;
    try std.testing.expectError(error.ZoneProviderUnavailable, dt.execute(a, fake.providers(), null));
    fake.infra = false;
    fake.zone = "not a provider zone";
    try std.testing.expectError(error.InvalidDefaultTimeZone, dt.execute(a, fake.providers(), null));
    var providers = fake.providers();
    providers.clock.sample = Fake.failClock;
    try std.testing.expectError(error.ClockUnavailable, dt.execute(a, providers, "UTC"));
}

fn allocationPaths(alloc: std.mem.Allocator) !void {
    for ([_]?[]const u8{ "UTC", "Bad/Zone", null }) |input| {
        var fake: Fake = .{};
        const result = try dt.execute(alloc, fake.providers(), input);
        result.deinit(alloc);
    }
    var fake: Fake = .{ .failure = "Intl failure", .fail_phase = .resolved };
    const result = try dt.execute(alloc, fake.providers(), null);
    result.deinit(alloc);
}
test "P01 datetime all allocation failures success invalid and default errors" {
    try std.testing.checkAllAllocationFailures(a, allocationPaths, .{});
}

test "P01 datetime output owns input and provider bytes" {
    var zone = [_]u8{ 'u', 't', 'c' };
    var fake: Fake = .{};
    const explicit = try dt.execute(a, fake.providers(), &zone);
    defer explicit.deinit(a);
    @memset(&zone, 'x');
    try expectFields(explicit, "2026-01-01T00:00:00.000Z", 1767225600, "January 1, 2026 · 12:00:00 UTC", "Thursday", "utc");
    zone = .{ 'U', 'T', 'C' };
    fake.zone = &zone;
    const implicit = try dt.execute(a, fake.providers(), null);
    defer implicit.deinit(a);
    @memset(&zone, 'x');
    try expectFields(implicit, "2026-01-01T00:00:00.000Z", 1767225600, "January 1, 2026 · 12:00:00 UTC", "Thursday", "UTC");
}

test "P01 datetime default provider borrowed buffer phases and clock order" {
    const Provider = struct {
        fake: Fake = .{},
        scratch: [32]u8 = undefined,
        fn get(ctx: ?*anyopaque, phase: dt.DefaultZone.Phase) !dt.DefaultZone.Reply {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            // The clock must already have been sampled, and never re-sampled.
            try std.testing.expectEqual(@as(usize, 1), self.fake.samples);
            const text = switch (phase) {
                .formatting => "America/Los_Angeles",
                .resolved => "US/Pacific",
            };
            @memset(&self.scratch, 'x');
            @memcpy(self.scratch[0..text.len], text);
            return .{ .zone = self.scratch[0..text.len] };
        }
    };
    var provider: Provider = .{};
    var seams = provider.fake.providers();
    seams.default_zone = .{ .context = &provider, .get = Provider.get };
    const result = try dt.execute(a, seams, null);
    defer result.deinit(a);
    @memset(&provider.scratch, 'x');
    try expectFields(result, "2026-01-01T00:00:00.000Z", 1767225600, "December 31, 2025 · 04:00:00 PST", "Wednesday", "US/Pacific");
}

test "P01 datetime one MiB unknown timezone is echoed without truncation" {
    const input = try a.alloc(u8, 1024 * 1024);
    defer a.free(input);
    @memset(input, 'x');
    var fake: Fake = .{};
    const result = try dt.execute(a, fake.providers(), input);
    defer result.deinit(a);
    const prefix = "Invalid timezone \"";
    const middle = "\": Invalid time zone specified: ";
    try std.testing.expectEqual(prefix.len + input.len * 2 + middle.len, result.text.len);
    try std.testing.expectEqualStrings(prefix, result.text[0..prefix.len]);
    try std.testing.expectEqualStrings(input, result.text[prefix.len..][0..input.len]);
    try std.testing.expectEqualStrings(middle, result.text[prefix.len + input.len..][0..middle.len]);
    try std.testing.expectEqualStrings(input, result.text[prefix.len + input.len + middle.len..]);
    try std.testing.expect(result.is_err and result.details_json == null);
}

test "P01 datetime metadata exact pinned identity and optional schema" {
    try std.testing.expectEqualStrings("datetime", dt.name);
    try std.testing.expectEqualStrings("Date/Time", dt.label);
    try std.testing.expectEqualStrings("Get the current date and time. Returns ISO UTC, formatted local, weekday, unix epoch, and timezone.", dt.description);
    try std.testing.expectEqualStrings("21de94a1e9a3d856d449759e871b6ef741c64ddf8a0d376f6702f60ff5beb170", dt.source_sha256);
    try std.testing.expect(!dt.plan and !dt.network);
    try std.testing.expectEqualStrings("{\"type\":\"object\",\"properties\":{\"tz\":{\"description\":\"IANA timezone name (e.g. 'America/Los_Angeles', 'Europe/Berlin'). Defaults to system local. Pass 'UTC' for UTC.\",\"type\":\"string\"}}}", dt.schema_json);
}
