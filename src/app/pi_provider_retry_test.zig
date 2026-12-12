const std = @import("std");
const iog = @import("iog");
const cli = @import("cli.zig");
const resolver = @import("pi_provider_retry.zig");
const retry_settings = @import("pi_retry_settings.zig");

const positive = "{\"retry\":{\"provider\":{\"maxRetries\":2}}}";
const zero = "{\"retry\":{\"provider\":{\"maxRetries\":0}}}";
const over = "{\"retry\":{\"provider\":{\"maxRetries\":4294967296}}}";
const unsupported = "UnsupportedPiProviderRetries";
const invalid = "InvalidPiProviderRetrySettings";

const Case = struct {
    profile: ?[]const u8 = null,
    global: ?[]const u8 = null,
    project: ?[]const u8 = null,
    explicit: ?[]const u8 = null,
    extra: []const []const u8 = &.{},
    native: bool = false,
    expected: ?[]const u8 = null,
    budget: ?u32 = null,
    idle: ?u64 = null,
};

fn case(c: Case) !void {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "profile");
    try iog.makePath(tmp.dir, "home/.pz");
    try iog.makePath(tmp.dir, "project/.pz");
    if (c.profile) |data| try iog.writeFile(tmp.dir, "profile/settings.json", data);
    if (c.global) |data| try iog.writeFile(tmp.dir, "home/.pz/settings.json", data);
    if (c.project) |data| try iog.writeFile(tmp.dir, "project/.pz/settings.json", data);
    if (c.explicit) |data| try iog.writeFile(tmp.dir, "project/selected.json", data);
    const home = try iog.realpathAlloc(a, tmp.dir, "home");
    defer a.free(home);
    const profile = try iog.realpathAlloc(a, tmp.dir, "profile");
    defer a.free(profile);
    const project = try iog.realpathAlloc(a, tmp.dir, "project");
    defer a.free(project);
    var dir = try std.Io.Dir.openDirAbsolute(iog.get(), project, .{});
    defer dir.close(iog.get());
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(a);
    if (!c.native) try argv.appendSlice(a, &.{ "--pi-profile", profile });
    try argv.appendSlice(a, &.{ "--no-tools", "--no-skills", "--no-extensions", "--no-themes", "--print" });
    if (c.explicit != null) try argv.appendSlice(a, &.{ "--config", "selected.json" });
    try argv.appendSlice(a, c.extra);
    try argv.append(a, "hi");
    var command = cli.parse(a, dir, argv.items, .{ .home = home }) catch |err| {
        try std.testing.expectEqualStrings(c.expected orelse return err, @errorName(err));
        return;
    };
    defer command.deinit(a);
    try std.testing.expect(command == .run);
    if (c.budget) |n| try std.testing.expectEqual(@as(?u32, n), command.run.pi_retry.provider_retry.max_retries);
    if (c.idle) |ms| try std.testing.expectEqual(ms, command.run.pi_retry.http_idle_timeout_ms);
    if (c.expected != null) return error.ExpectedProviderRetryStartupRefusal;
}

fn startup(settings: []const u8, expected: []const u8) !void {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.writeFile(tmp.dir, "settings.json", settings);
    const home = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(home);
    var command = cli.parse(a, tmp.dir, &.{ "--pi-profile", home, "--no-config", "--no-tools", "--no-skills", "--no-extensions", "--no-themes", "--print", "hi" }, .{ .home = home }) catch |err| {
        try std.testing.expectEqualStrings(expected, @errorName(err));
        return;
    };
    defer command.deinit(a);
    // A run command proves the existing parser accepted the configured value.
    try std.testing.expect(command == .run);
    return error.ExpectedProviderRetryStartupRefusal;
}

test "D8 startup httpIdleTimeoutMs respects layering, disabled, zero, native and no-config" {
    const valid = "{\"httpIdleTimeoutMs\":\" 123.75 \"}";
    const off = "{\"httpIdleTimeoutMs\":\" DISABLED \"}";
    const bad = "{\"httpIdleTimeoutMs\":false}";
    try case(.{ .idle = 300_000 });
    try case(.{ .profile = valid, .idle = 123 });
    try case(.{ .profile = bad, .global = valid, .idle = 123 });
    try case(.{ .profile = valid, .global = bad, .project = off, .idle = 0 });
    try case(.{ .profile = valid, .project = bad, .expected = "InvalidPiHttpIdleTimeout" });
    try case(.{ .profile = valid, .project = bad, .extra = &.{"--no-config"}, .idle = 123 });
    try case(.{ .profile = valid, .explicit = "{\"httpIdleTimeoutMs\":0}", .idle = 0 });
    try case(.{ .global = bad, .native = true, .idle = 0 });
}

test "D8 startup invalid httpIdleTimeoutMs is a named refusal" {
    for ([_][]const u8{ "null", "-1", "false", "[]", "{}", "\"\"", "\"NaN\"", "\"-1\"", "\"1_000\"", "\"soon\"" }) |v| {
        var buf: [100]u8 = undefined;
        try startup(try std.fmt.bufPrint(&buf, "{{\"httpIdleTimeoutMs\":{s}}}", .{v}), "InvalidPiHttpIdleTimeout");
    }
}

test "D8 startup CLI accepts an explicit provider budget" {
    try case(.{ .profile = positive, .budget = 2 });
}

test "D8 startup CLI refuses fractional effective provider budget by D13 name" {
    try startup("{\"retry\":{\"provider\":{\"maxRetries\":0.5}}}", "InvalidPiProviderRetrySettings");
}

test "D8 startup numeric domain uses effective binary64 and explicit D13 fraction boundary" {
    const values = [_]struct { token: []const u8, expected: ?[]const u8 }{
        .{ .token = "null", .expected = null },
        .{ .token = "0", .expected = null },
        .{ .token = "-0", .expected = null },
        .{ .token = "-1", .expected = null },
        .{ .token = "-1.0", .expected = null },
        .{ .token = "-0.5", .expected = invalid },
        .{ .token = "1.5", .expected = invalid },
        .{ .token = "1.0", .expected = null },
        .{ .token = "4294967296", .expected = unsupported },
        .{ .token = "184467440737095516160", .expected = unsupported },
        .{ .token = "9007199254740992.5", .expected = unsupported },
        .{ .token = "1e309", .expected = unsupported },
        .{ .token = "-1e309", .expected = null },
        .{ .token = "1e-999", .expected = null },
        .{ .token = "-1e-999", .expected = null },
        .{ .token = "1e-308", .expected = invalid },
    };
    for (values) |v| {
        const data = try std.fmt.allocPrint(std.testing.allocator, "{{\"retry\":{{\"provider\":{{\"maxRetries\":{s}}}}}}}", .{v.token});
        defer std.testing.allocator.free(data);
        try case(.{ .profile = data, .expected = v.expected });
    }
}

test "D8 startup missing and nullable containers preserve default zero" {
    for ([_]?[]const u8{ null, "{}", "{\"retry\":null}", "{\"retry\":{}}", "{\"retry\":{\"provider\":null}}", "{\"retry\":{\"provider\":{}}}" }) |data|
        try case(.{ .profile = data });
}

test "D8 startup effective wrong leaf and container types are named D13 refusals" {
    for ([_][]const u8{ "true", "false", "\"secret-value-do-not-publish\"", "[]", "{}" }) |token| {
        const data = try std.fmt.allocPrint(std.testing.allocator, "{{\"retry\":{{\"provider\":{{\"maxRetries\":{s}}}}}}}", .{token});
        defer std.testing.allocator.free(data);
        try case(.{ .profile = data, .expected = invalid });
    }
    for ([_][]const u8{ "true", "1", "0.5", "\"x\"", "[]" }) |token| {
        const retry = try std.fmt.allocPrint(std.testing.allocator, "{{\"retry\":{s}}}", .{token});
        defer std.testing.allocator.free(retry);
        try case(.{ .profile = retry, .expected = invalid });
        const provider = try std.fmt.allocPrint(std.testing.allocator, "{{\"retry\":{{\"provider\":{s}}}}}", .{token});
        defer std.testing.allocator.free(provider);
        try case(.{ .profile = provider, .expected = invalid });
    }
}

test "D8 startup recursively merges present fields and resets replaced subtrees" {
    const clear = [_][]const u8{ zero, "{\"retry\":null}", "{\"retry\":{\"provider\":null}}", "{\"retry\":{\"provider\":{\"maxRetries\":null}}}" };
    for (clear) |higher| {
        try case(.{ .profile = positive, .global = higher });
        try case(.{ .global = positive, .project = higher });
        try case(.{ .profile = positive, .global = positive, .project = higher });
    }
    const preserve = [_][]const u8{ "{}", "{\"retry\":{}}", "{\"retry\":{\"provider\":{}}}", "{\"retry\":{\"provider\":{\"timeoutMs\":7}}}" };
    for (preserve) |higher| {
        try case(.{ .profile = positive, .global = higher, .budget = 2 });
        try case(.{ .global = positive, .project = higher, .budget = 2 });
    }
    // Replacement, then a new object, must not resurrect the lower leaf.
    for ([_][]const u8{ "{\"retry\":null}", "{\"retry\":[]}", "{\"retry\":5}" }) |middle|
        try case(.{ .profile = positive, .global = middle, .project = "{\"retry\":{}}" });
    for ([_][]const u8{ "{\"retry\":{\"provider\":null}}", "{\"retry\":{\"provider\":[]}}", "{\"retry\":{\"provider\":5}}" }) |middle|
        try case(.{ .profile = positive, .global = middle, .project = "{\"retry\":{\"provider\":{}}}" });
    try case(.{ .profile = "{\"retry\":{\"provider\":{\"maxRetries\":\"bad\"}}}", .global = zero });
    try case(.{ .profile = "{\"retry\":false}", .global = "{\"retry\":{}}" });
    try case(.{ .profile = "{\"retry\":{\"provider\":[]}}", .project = "{\"retry\":{\"provider\":{}}}" });
    try case(.{ .profile = "{\"retry\":{\"provider\":{\"maxRetries\":0.5}}}", .project = zero });
    try case(.{ .profile = zero, .global = positive, .budget = 2 });
    try case(.{ .global = zero, .project = positive, .budget = 2 });
}

test "D8 startup retains selected config and config-off scope semantics" {
    try case(.{ .profile = positive, .global = zero, .project = zero, .extra = &.{"--no-config"}, .budget = 2 });
    try case(.{ .global = positive, .project = positive, .extra = &.{"--no-config"} });
    try case(.{ .profile = positive, .global = positive, .project = positive, .explicit = zero });
    try case(.{ .profile = zero, .project = zero, .explicit = positive, .budget = 2 });
}

test "D8 startup unrelated outer retry and CLI overrides preserve provider budgets" {
    for ([_][]const u8{ "{\"retry\":{\"enabled\":false,\"provider\":{\"maxRetries\":1}}}", "{\"retry\":{\"maxRetries\":0,\"provider\":{\"maxRetries\":1}}}" }) |data|
        try case(.{ .profile = data, .budget = 1 });
    try case(.{ .profile = positive, .extra = &.{ "--offline", "--provider", "openai", "--model", "other" }, .budget = 2 });
    try case(.{ .profile = "{\"retry\":{\"enabled\":true,\"maxRetries\":3,\"provider\":{\"timeoutMs\":100}}}" });
}

test "D8 startup native mode bypasses the Pi retry boundary" {
    for ([_][]const u8{ positive, "{\"retry\":{\"provider\":{\"maxRetries\":0.5}}}", "{\"retry\":{\"provider\":{\"maxRetries\":\"bad\"}}}" }) |data|
        try case(.{ .native = true, .global = data, .project = data });
}

test "D8 startup refusal precedes model-context and resource preparation" {
    try case(.{ .profile = over, .extra = &.{ "--hub-context", "missing-context.json", "--append-system-prompt", "@missing-prompt.txt" }, .expected = unsupported });
    // Profile model listing crosses the shared gate; inspection remains separate.
    try case(.{ .profile = over, .extra = &.{"--list-models"}, .expected = unsupported });
}

test "D8 startup preserves profile JSON and duplicate-key error identities" {
    try case(.{ .profile = "{", .project = zero, .expected = "InvalidJson" });
    try case(.{ .profile = "{\"retry\":{},\"retry\":null}", .project = zero, .expected = "DuplicateKey" });
    try case(.{ .profile = "{\"retry\":{\"provider\":{\"maxRetries\":NaN}}}", .expected = "InvalidJson" });
    try case(.{ .profile = "{\"retry\":{\"provider\":{\"maxRetries\":Infinity}}}", .expected = "InvalidJson" });
}

test "D8 resolver preserves number-token variants without integer truncation" {
    const a = std.testing.allocator;
    for ([_][]const u8{ "1", "1e309", "0.5", "-0.5", "-1e309", "1e-999" }, [_]?[]const u8{ null, unsupported, invalid, invalid, null, null }) |token, expected| {
        const data = try std.fmt.allocPrint(a, "{{\"provider\":{{\"maxRetries\":{s}}}}}", .{token});
        defer a.free(data);
        var parsed = try std.json.parseFromSlice(std.json.Value, a, data, .{ .parse_numbers = false });
        defer parsed.deinit();
        resolver.preflight(parsed.value, null, null) catch |err| {
            try std.testing.expectEqualStrings(expected orelse return err, @errorName(err));
            continue;
        };
        if (expected != null) return error.ExpectedProviderRetryStartupRefusal;
    }
}

fn allocationCase(a: std.mem.Allocator, dir: std.Io.Dir, home: []const u8, fail: bool) !void {
    var command = cli.parse(a, dir, &.{ "--pi-profile", home, "--no-config", "--no-tools", "--no-skills", "--no-extensions", "--no-themes", "--print", "hi" }, .{ .home = home }) catch |err| switch (err) {
        error.UnsupportedPiProviderRetries => if (fail) return else return err,
        else => return err,
    };
    defer command.deinit(a);
    if (fail) return error.ExpectedProviderRetryStartupRefusal;
}

fn allocationFixture(fail: bool) !void {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(home);
    try iog.writeFile(tmp.dir, "settings.json", if (fail) "{\"retry\":{\"provider\":{\"maxRetries\":4294967296},\"ignored\":[{\"text\":\"retained\"}]}}" else zero);
    // Arena growth can resize in place depending on the backing heap and earlier
    // failpoints. Force resize failure so every growth uses an allocation and
    // the exhaustive sweep covers a stable, larger set of allocation failures.
    var stable = std.testing.FailingAllocator.init(a, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(stable.allocator(), allocationCase, .{ tmp.dir, home, fail });
}

test "D8 startup allocation failures release retained retry profile and config on refusal" {
    try allocationFixture(true);
}

test "D8 startup allocation failures release retained retry profile and config on success" {
    try allocationFixture(false);
}

test "D8 startup diagnostics name the key and never echo setting values" {
    const report = @import("report.zig");
    for ([_]anyerror{ error.UnsupportedPiProviderRetries, error.InvalidPiProviderRetrySettings }) |err| {
        const text = try report.cli(std.testing.allocator, "run command", err);
        defer std.testing.allocator.free(text);
        try std.testing.expect(std.mem.indexOf(u8, text, "retry.provider.maxRetries") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, @errorName(err)) != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "secret-value-do-not-publish") == null);
        try std.testing.expectEqual(@as(u8, 1), cli.exitCodeFor(err));
    }
}

test "D8 startup overbound and unreadable selected settings retain loader failures" {
    const a = std.testing.allocator;
    const too_big = try a.alloc(u8, 4 * 1024 * 1024 + 1);
    defer a.free(too_big);
    @memset(too_big, ' ');
    try case(.{ .profile = too_big, .project = zero, .expected = "TooLarge" });
    try case(.{ .global = too_big[0 .. 1024 * 1024 + 1], .project = zero, .expected = "StreamTooLong" });
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "settings.json");
    const home = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(home);
    var command = cli.parse(a, tmp.dir, &.{ "--pi-profile", home, "--no-config", "--print", "hi" }, .{ .home = home }) catch |err| {
        try std.testing.expectEqualStrings("ReadFailed", @errorName(err));
        return;
    };
    defer command.deinit(a);
    return error.ExpectedSettingsReadFailure;
}

test "D8 startup retaining ignored deep retry fields does not add recursive stack limits" {
    const a = std.testing.allocator;
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(a);
    try bytes.appendSlice(a, "{\"retry\":{\"provider\":{\"maxRetries\":0},\"ignored\":");
    try bytes.appendNTimes(a, '[', 2048);
    try bytes.appendSlice(a, "\"owned\"");
    try bytes.appendNTimes(a, ']', 2048);
    try bytes.appendSlice(a, "}}");
    try case(.{ .profile = bytes.items });
}

test "D8 startup help version and profile inspection remain usable before provider refusal" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.writeFile(tmp.dir, "settings.json", "{\"retry\":{\"provider\":{\"maxRetries\":\"secret-value-do-not-publish\"}}}");
    const home = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(home);
    for ([_][]const u8{ "--help", "--version", "--inspect-pi-profile" }) |flag| {
        var command = try cli.parse(a, tmp.dir, &.{ "--pi-profile", home, flag }, .{ .home = home });
        defer command.deinit(a);
        switch (command) {
            .help, .version => {},
            .inspect_profile => |text| try std.testing.expect(std.mem.indexOf(u8, text, "secret-value-do-not-publish") == null),
            else => return error.ExpectedNonProviderCommand,
        }
    }
}

// ── P-05: `retry.provider.maxRetryDelayMs` and the provider `noRetryStatuses` ──

fn json(a: std.mem.Allocator, text: []const u8) !std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, a, text, .{});
}

fn retryDelay(step: resolver.Step) error{ExpectedRetryDelay}!f64 {
    return switch (step) {
        .retry_after_ms => |ms| ms,
        else => error.ExpectedRetryDelay,
    };
}

fn isFinal(step: resolver.Step) bool {
    return switch (step) {
        .fail => true,
        else => false,
    };
}

test "PI140-P05-provider-retry-cap" {
    const a = std.testing.allocator;

    // `getProviderRetrySettings()` defaults `maxRetryDelayMs` to
    // `DEFAULT_MAX_RETRY_DELAY_MS` (60000) and leaves the other two keys unset.
    const defaults = try retry_settings.resolveProviderRetry(null, null, null);
    try std.testing.expectEqual(@as(f64, 60000), defaults.max_retry_delay_ms);
    try std.testing.expect(defaults.max_retries == null);
    try std.testing.expect(defaults.timeout_ms == null);

    // The merged key replaces the default, with Pi's deep merge: project wins over
    // global, global over the profile.
    var prof = try json(a, "{\"provider\":{\"maxRetryDelayMs\":5000,\"maxRetries\":0,\"timeoutMs\":1000}}");
    defer prof.deinit();
    var glob = try json(a, "{\"retry\":{\"provider\":{\"maxRetryDelayMs\":7000}}}");
    defer glob.deinit();
    var proj = try json(a, "{\"retry\":{\"provider\":{\"maxRetryDelayMs\":9000}}}");
    defer proj.deinit();
    const from_profile = try retry_settings.resolveProviderRetry(prof.value, null, null);
    try std.testing.expectEqual(@as(f64, 5000), from_profile.max_retry_delay_ms);
    try std.testing.expectEqual(@as(?u32, 0), from_profile.max_retries);
    try std.testing.expectEqual(@as(?u64, 1000), from_profile.timeout_ms);
    try std.testing.expectEqual(@as(f64, 9000), (try retry_settings.resolveProviderRetry(null, glob.value, proj.value)).max_retry_delay_ms);

    // A null leaf masks the lower layers and falls back to Pi's default, as the
    // agent-level keys do (`effective` stops at the topmost present layer); zero is
    // "no ceiling", not a missing value.
    var nulled = try json(a, "{\"retry\":{\"provider\":{\"maxRetryDelayMs\":null}}}");
    defer nulled.deinit();
    try std.testing.expectEqual(@as(f64, 60000), (try retry_settings.resolveProviderRetry(prof.value, glob.value, nulled.value)).max_retry_delay_ms);
    var off = try json(a, "{\"provider\":{\"maxRetryDelayMs\":0}}");
    defer off.deinit();
    const uncapped = try retry_settings.resolveProviderRetry(off.value, null, null);
    try std.testing.expectEqual(@as(f64, 0), uncapped.max_retry_delay_ms);

    // D13: a negative, fractional or non-numeric ceiling is a named startup error.
    for ([_][]const u8{ "-1", "1.5", "\"60000\"", "true", "[]", "{}" }) |token| {
        const text = try std.fmt.allocPrint(a, "{{\"provider\":{{\"maxRetryDelayMs\":{s}}}}}", .{token});
        defer a.free(text);
        var bad = try json(a, text);
        defer bad.deinit();
        try std.testing.expectError(error.InvalidPiRetrySettings, retry_settings.resolveProviderRetry(bad.value, null, null));
    }

    // A provider-requested delay above the merged ceiling is final: Pi throws
    // `Server requested 120s retry delay (max: 5s). …` instead of waiting.
    const capped = try retry_settings.resolveProviderRetry(prof.value, null, null);
    const asked_120s = resolver.Failure{ .status = 429, .server_delay_ms = 120000 };
    switch (resolver.step(capped, 3, asked_120s, &.{}, 0)) {
        .server_delay_exceeded => |e| {
            try std.testing.expectEqual(@as(f64, 120000), e.delay_ms);
            try std.testing.expectEqual(@as(f64, 5000), e.max_delay_ms);
        },
        else => return error.ExpectedFinalServerDelay,
    }
    // At the ceiling the delay is honoured exactly as the provider asked.
    try std.testing.expectEqual(@as(f64, 5000), try retryDelay(resolver.step(capped, 3, .{ .status = 429, .server_delay_ms = 5000 }, &.{}, 0)));

    // The 60000 default refuses the same delay; raising the merged key past it retries
    // it, so the setting, not the constant, decides.
    switch (resolver.step(defaults, 3, asked_120s, &.{}, 0)) {
        .server_delay_exceeded => |e| try std.testing.expectEqual(@as(f64, 60000), e.max_delay_ms),
        else => return error.ExpectedFinalServerDelay,
    }
    var raised = try json(a, "{\"provider\":{\"maxRetryDelayMs\":180000}}");
    defer raised.deinit();
    try std.testing.expectEqual(@as(f64, 120000), try retryDelay(resolver.step(try retry_settings.resolveProviderRetry(raised.value, null, null), 3, asked_120s, &.{}, 0)));
    // Zero disables the ceiling, as `validateServerRetryDelayMs` tests `maxDelayMs > 0`.
    try std.testing.expectEqual(@as(f64, 120000), try retryDelay(resolver.step(uncapped, 3, asked_120s, &.{}, 0)));

    // A status in the API's `noRetryStatuses` is never retried, even mid-budget:
    // `openai-decisions` vetoes 504 although 5xx normally retries.
    const veto = resolver.noRetryStatuses("openai-decisions");
    try std.testing.expectEqualSlices(u16, &.{504}, veto);
    try std.testing.expect(resolver.retryable(.{ .status = 504 }));
    try std.testing.expect(isFinal(resolver.step(defaults, 3, .{ .status = 504 }, veto, 0)));
    // The same status retries for an API without the veto.
    try std.testing.expectEqualSlices(u16, &.{}, resolver.noRetryStatuses("openai-completions"));
    try std.testing.expectEqual(@as(f64, 500), try retryDelay(resolver.step(defaults, 3, .{ .status = 504 }, resolver.noRetryStatuses("openai-completions"), 0)));

    // A cap and a retry budget are independently configurable.
    var cap_only = try json(a, "{\"retry\":{\"provider\":{\"maxRetryDelayMs\":5000}}}");
    defer cap_only.deinit();
    try resolver.preflight(cap_only.value.object.get("retry"), null, null);
    var budget = try json(a, positive);
    defer budget.deinit();
    try resolver.preflight(budget.value.object.get("retry"), null, null);
}

test "PI140-P05-provider-retry-policy" {
    const s = resolver.ProviderRetry{};

    // `getRetryDelayMs`'s exponential branch: min(0.5 * 2 ** retryIndex, 8) * 1000,
    // scaled by (1 - Math.random() * 0.25).
    for ([_]f64{ 500, 1000, 2000, 4000, 8000, 8000 }, 0..) |want, i| {
        try std.testing.expectEqual(want, try retryDelay(resolver.step(s, 3, .{ .retry_index = @intCast(i) }, &.{}, 0)));
    }
    try std.testing.expectEqual(@as(f64, 375), try retryDelay(resolver.step(s, 3, .{ .status = 500 }, &.{}, 1)));

    // The retry budget, the pinned SDK status set and a transport failure without a status.
    try std.testing.expect(isFinal(resolver.step(s, 0, .{ .status = 503 }, &.{}, 0)));
    try std.testing.expect(isFinal(resolver.step(s, 3, .{ .status = 400 }, &.{}, 0)));
    try std.testing.expectEqual(@as(f64, 500), try retryDelay(resolver.step(s, 3, .{ .status = 503 }, &.{}, 0)));
    try std.testing.expectEqual(@as(f64, 500), try retryDelay(resolver.step(s, 3, .{}, &.{}, 0)));
    for ([_]u16{ 408, 409, 429, 500, 502, 599 }) |status| try std.testing.expect(resolver.retryable(.{ .status = status }));
    for ([_]u16{ 400, 401, 403, 404, 413, 422 }) |status| try std.testing.expect(!resolver.retryable(.{ .status = status }));

    // `x-should-retry` decides before the status, both ways.
    try std.testing.expect(resolver.retryable(.{ .status = 400, .should_retry = true }));
    try std.testing.expect(!resolver.retryable(.{ .status = 503, .should_retry = false }));
    try std.testing.expect(isFinal(resolver.step(s, 3, .{ .status = 503, .should_retry = false }, &.{}, 0)));

    // The veto only removes a status that would otherwise retry.
    try std.testing.expect(isFinal(resolver.step(s, 3, .{ .status = 400 }, &.{504}, 0)));
}
