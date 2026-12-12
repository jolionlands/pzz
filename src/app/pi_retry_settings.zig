//! Pi `settings.retry.{enabled,maxRetries,baseDelayMs,maxAgentDelayMs}` for the agent-level
//! auto-retry (`pi-coding-agent/dist/core/settings-manager.js:694-701`) and
//! `settings.retry.provider.{timeoutMs,maxRetries,maxRetryDelayMs}` for the provider-level
//! retries (`:724-729`). Layers merge like Pi's settings (profile/global, then project); see
//! `pi_provider_retry.zig` for the rules and the retry policy itself.
//! `settings.compaction.{enabled,reserveTokens,keepRecentTokens,modelOverrides}` for the
//! Pi-profile compaction (`:632-667`). Layers merge like Pi's settings (profile/global, then
//! project); see `pi_provider_retry.zig` for the rules.
//! D13: a wrong-typed, negative or fractional value is a named startup error (Pi coerces).
const std = @import("std");
const loop = @import("../core/loop.zig");
const prr = @import("pi_provider_retry.zig");
const pc = @import("../core/session/pi_compaction.zig");
const Value = std.json.Value;

pub const Error = error{ InvalidPiRetrySettings, InvalidPiCompactionSettings, InvalidPiHttpIdleTimeout };

/// Pi's http-dispatcher.js accepts a number, numeric string or "disabled".
/// Higher-priority layers replace the scalar, including an explicit zero.
pub fn resolveIdle(profile: ?Value, global: ?Value, project: ?Value) Error!u64 {
    const key = "httpIdleTimeoutMs";
    return idleMs(prr.member(project, key) orelse prr.member(global, key) orelse profile orelse return @import("../core/providers/deadline.zig").default_idle_ms);
}

pub fn idleMs(value: Value) Error!u64 {
    const n: f64 = switch (value) {
        .integer => |ms| return std.math.cast(u64, ms) orelse error.InvalidPiHttpIdleTimeout,
        .float => |ms| ms,
        .number_string, .string => |s| blk: {
            const text = std.mem.trim(u8, s, " \t\n\r\x0b\x0c");
            if (std.ascii.eqlIgnoreCase(text, "disabled")) return 0;
            if (text.len == 0 or std.mem.indexOfScalar(u8, text, '_') != null) return error.InvalidPiHttpIdleTimeout;
            break :blk std.fmt.parseFloat(f64, text) catch return error.InvalidPiHttpIdleTimeout;
        },
        else => return error.InvalidPiHttpIdleTimeout,
    };
    if (!std.math.isFinite(n) or n < 0 or n >= 0x1p64) return error.InvalidPiHttpIdleTimeout;
    return @intFromFloat(n);
}

pub fn resolve(profile_retry: ?Value, global: ?Value, project: ?Value) (Error || prr.Error)!loop.PiRetry {
    var out: loop.PiRetry = .{};
    const retries: prr.Layers = .{ profile_retry, prr.member(global, "retry"), prr.member(project, "retry") };
    if (!try prr.container(retries)) return out;
    out.provider_retry = try resolveProviderRetry(profile_retry, global, project);
    out.timeout_ms = out.provider_retry.timeout_ms;
    if (prr.effective(prr.children(retries, "enabled"))) |v| switch (v) {
        .null => {},
        .bool => |b| out.enabled = b,
        else => return error.InvalidPiRetrySettings,
    };
    if (prr.effective(prr.children(retries, "maxRetries"))) |v| {
        if (v != .null) {
            const n = try natural(v);
            if (n > std.math.maxInt(u32)) return error.InvalidPiRetrySettings;
            out.max_retries = @intFromFloat(n);
        }
    }
    if (prr.effective(prr.children(retries, "baseDelayMs"))) |v| {
        if (v != .null) out.base_delay_ms = try natural(v);
    }
    // `retry.maxAgentDelayMs` (settings-manager.js:699): the ceiling of the agent-level
    // backoff. Pi's default is `DEFAULT_MAX_AGENT_RETRY_DELAY_MS` (60000).
    if (prr.effective(prr.children(retries, "maxAgentDelayMs"))) |v| {
        if (v != .null) out.max_agent_delay_ms = try natural(v);
    }
    return out;
}

/// `retry.provider` (`getProviderRetrySettings`, settings-manager.js:724-729): the
/// per-request retry budget, the ceiling of a provider-requested delay and the request
/// timeout, merged profile/global/project like the agent-level keys — one layer down,
/// where a present object merges and a replacement drops its descendants. The result is
/// what `pi_provider_retry.step` makes its retry decision with.
pub fn resolveProviderRetry(profile_retry: ?Value, global: ?Value, project: ?Value) (Error || prr.Error)!prr.ProviderRetry {
    var out: prr.ProviderRetry = .{};
    const retries: prr.Layers = .{ profile_retry, prr.member(global, "retry"), prr.member(project, "retry") };
    if (!try prr.container(retries)) return out;
    const providers = prr.children(retries, "provider");
    if (!try prr.container(providers)) return out;
    // `settings.retry?.provider?.maxRetries`: no value keeps the API's own budget.
    if (prr.effective(prr.children(providers, "maxRetries"))) |v| {
        if (v != .null) {
            // Pi treats a negative integral count as an exhausted budget.
            const n = switch (v) {
                .integer => |i| @as(f64, @floatFromInt(i)),
                .float => |x| x,
                .number_string => |text| std.fmt.parseFloat(f64, text) catch return error.InvalidPiRetrySettings,
                else => return error.InvalidPiRetrySettings,
            };
            if (std.math.isNan(n) or n > std.math.maxInt(u32) or @trunc(n) != n) return error.InvalidPiRetrySettings;
            out.max_retries = @intFromFloat(@max(n, 0));
        }
    }
    // `?? DEFAULT_MAX_RETRY_DELAY_MS`: only a present non-null value replaces the
    // default, and zero stays zero because it disables the ceiling.
    if (prr.effective(prr.children(providers, "maxRetryDelayMs"))) |v| {
        if (v != .null) out.max_retry_delay_ms = try natural(v);
    }
    out.timeout_ms = try providerTimeout(providers);
    return out;
}

fn providerTimeout(providers: prr.Layers) Error!?u64 {
    const value = prr.effective(prr.children(providers, "timeoutMs")) orelse return null;
    if (value == .null) return null;
    return try naturalU64(value);
}

test "PI140-P05-provider-settings" {
    const r = try resolveProviderRetry(null, null, null);
    try std.testing.expectEqual(@as(f64, 60000), r.max_retry_delay_ms);
    try std.testing.expect(r.max_retries == null);
    try std.testing.expect(r.timeout_ms == null);

    var prof = try parse(std.testing.allocator, "{\"provider\":{\"maxRetryDelayMs\":5000,\"maxRetries\":0,\"timeoutMs\":1000}}");
    defer prof.deinit();
    var proj = try parse(std.testing.allocator, "{\"retry\":{\"provider\":{\"timeoutMs\":2000}}}");
    defer proj.deinit();
    const merged = try resolveProviderRetry(prof.value, null, proj.value);
    try std.testing.expectEqual(@as(f64, 5000), merged.max_retry_delay_ms);
    try std.testing.expectEqual(@as(?u32, 0), merged.max_retries);
    try std.testing.expectEqual(@as(?u64, 2000), merged.timeout_ms);

    // A wrong-typed leaf is the same named refusal as the agent-level keys.
    for ([_][]const u8{ "{\"provider\":{\"maxRetryDelayMs\":-1}}", "{\"provider\":{\"maxRetryDelayMs\":2.5}}", "{\"provider\":{\"timeoutMs\":\"1\"}}", "{\"provider\":{\"maxRetries\":1.5}}" }) |text| {
        var bad = try parse(std.testing.allocator, text);
        defer bad.deinit();
        try std.testing.expectError(error.InvalidPiRetrySettings, resolveProviderRetry(bad.value, null, null));
    }
}

/// A natural number that fits the host's u64: larger values are refused, never converted.
fn naturalU64(v: Value) Error!u64 {
    const n = try natural(v);
    if (n >= 18446744073709551616.0) return error.InvalidPiRetrySettings;
    return @intFromFloat(n);
}

fn natural(v: Value) Error!f64 {
    const n: f64 = switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch return error.InvalidPiRetrySettings,
        else => return error.InvalidPiRetrySettings,
    };
    if (!std.math.isFinite(n) or n < 0 or @trunc(n) != n) return error.InvalidPiRetrySettings;
    return n;
}

fn parse(a: std.mem.Allocator, text: []const u8) !std.json.Parsed(Value) {
    return std.json.parseFromSlice(Value, a, text, .{});
}

test "retry settings default to Pi's enabled, 3 retries, 2000 ms" {
    const r = try resolve(null, null, null);
    try std.testing.expectEqual(loop.PiRetry{ .enabled = true, .max_retries = 3, .base_delay_ms = 2000 }, r);
}

// `retry.maxAgentDelayMs` (settings-manager.js:699) is Pi 1.4.0's ceiling of the
// agent-level backoff; its default is `DEFAULT_MAX_AGENT_RETRY_DELAY_MS` (60000).
test "retry settings carry Pi 1.4.0's maxAgentDelayMs ceiling" {
    const r = try resolve(null, null, null);
    try std.testing.expectEqual(@as(f64, 60000), r.max_agent_delay_ms);

    var prof = try parse(std.testing.allocator, "{\"maxAgentDelayMs\":5000}");
    defer prof.deinit();
    const capped = try resolve(prof.value, null, null);
    try std.testing.expectEqual(@as(f64, 5000), capped.max_agent_delay_ms);

    // The layering is Pi's deep merge: the project value wins over the global one.
    var glob = try parse(std.testing.allocator, "{\"retry\":{\"maxAgentDelayMs\":7000}}");
    defer glob.deinit();
    var proj = try parse(std.testing.allocator, "{\"retry\":{\"maxAgentDelayMs\":9000}}");
    defer proj.deinit();
    const merged = try resolve(null, glob.value, proj.value);
    try std.testing.expectEqual(@as(f64, 9000), merged.max_agent_delay_ms);

    var bad = try parse(std.testing.allocator, "{\"maxAgentDelayMs\":-1}");
    defer bad.deinit();
    try std.testing.expectError(error.InvalidPiRetrySettings, resolve(bad.value, null, null));
    var fractional = try parse(std.testing.allocator, "{\"maxAgentDelayMs\":1.5}");
    defer fractional.deinit();
    try std.testing.expectError(error.InvalidPiRetrySettings, resolve(fractional.value, null, null));
    var wrong = try parse(std.testing.allocator, "{\"maxAgentDelayMs\":\"60000\"}");
    defer wrong.deinit();
    try std.testing.expectError(error.InvalidPiRetrySettings, resolve(wrong.value, null, null));
}

test "retry settings merge profile, global and project like Pi's deep merge" {
    var prof = try parse(std.testing.allocator, "{\"enabled\":false,\"maxRetries\":5,\"baseDelayMs\":100}");
    defer prof.deinit();
    var glob = try parse(std.testing.allocator, "{\"retry\":{\"maxRetries\":1}}");
    defer glob.deinit();
    var proj = try parse(std.testing.allocator, "{\"retry\":{\"baseDelayMs\":7,\"enabled\":true}}");
    defer proj.deinit();
    const r = try resolve(prof.value, glob.value, proj.value);
    try std.testing.expectEqual(loop.PiRetry{ .enabled = true, .max_retries = 1, .base_delay_ms = 7 }, r);
}

test "retry settings of the wrong type or shape are a named error" {
    const bad = [_][]const u8{
        "{\"enabled\":\"yes\"}",
        "{\"maxRetries\":-1}",
        "{\"maxRetries\":1.5}",
        "{\"maxRetries\":\"3\"}",
        "{\"maxRetries\":4294967296}",
        "{\"baseDelayMs\":0.5}",
        "{\"baseDelayMs\":true}",
    };
    for (bad) |text| {
        var v = try parse(std.testing.allocator, text);
        defer v.deinit();
        try std.testing.expectError(error.InvalidPiRetrySettings, resolve(v.value, null, null));
    }
    var arr = try parse(std.testing.allocator, "[]");
    defer arr.deinit();
    try std.testing.expectError(error.InvalidPiProviderRetrySettings, resolve(arr.value, null, null));
}

test "retry settings null leaves the default and zero is honoured" {
    var v = try parse(std.testing.allocator, "{\"enabled\":null,\"maxRetries\":0,\"baseDelayMs\":null}");
    defer v.deinit();
    const r = try resolve(v.value, null, null);
    try std.testing.expectEqual(loop.PiRetry{ .enabled = true, .max_retries = 0, .base_delay_ms = 2000 }, r);
}

/// `settings.compaction.{enabled,reserveTokens,keepRecentTokens}` (`getCompactionSettings`), same
/// layering and the same D13 strictness as the retry keys.
pub fn resolveCompaction(profile_compaction: ?Value, global: ?Value, project: ?Value) (Error || prr.Error)!pc.Settings {
    return resolveCompactionFor(profile_compaction, global, project, null);
}

/// The same settings for the selected model.
///
/// pi resolves each token setting through `compaction.modelOverrides["<provider>/<model>"]`
/// and falls back to the ordinary setting and then to its default
/// (`settings-manager.js:639-659`, `getCompactionTokenSetting`). The model override wins, an
/// ordinary value is validated before the override, and an override entry that is not an object
/// is refused - each with a named startup error rather than pi's JS coercion.
pub fn resolveCompactionFor(
    profile_compaction: ?Value,
    global: ?Value,
    project: ?Value,
    model_key: ?[]const u8,
) (Error || prr.Error)!pc.Settings {
    var out: pc.Settings = .{};
    const layers: prr.Layers = .{ profile_compaction, prr.member(global, "compaction"), prr.member(project, "compaction") };
    if (!try prr.container(layers)) return out;
    if (prr.effective(prr.children(layers, "enabled"))) |v| switch (v) {
        .null => {},
        .bool => |b| out.enabled = b,
        else => return error.InvalidPiCompactionSettings,
    };
    var overrides: prr.Layers = .{ null, null, null };
    if (model_key) |key| overrides = try overrideLayers(layers, key);
    out.reserve_tokens = try tokenSetting(layers, overrides, "reserveTokens", out.reserve_tokens);
    out.keep_recent_tokens = try tokenSetting(layers, overrides, "keepRecentTokens", out.keep_recent_tokens);
    return out;
}

/// `compaction.modelOverrides[model_key]` of every layer, the last one that names it winning.
///
/// An entry that is not an object is refused like pi's `isMergeableObject` check
/// (`settings-manager.js:651-653`): an override of the wrong shape is not a token count.
fn overrideLayers(layers: prr.Layers, model_key: []const u8) (Error || prr.Error)!prr.Layers {
    const maps = prr.children(layers, "modelOverrides");
    var out: prr.Layers = .{ null, null, null };
    for (maps, 0..) |map, i| {
        const entry = prr.member(map, model_key) orelse continue;
        switch (entry) {
            .null => {},
            .object => out[i] = entry,
            else => return error.InvalidPiCompactionSettings,
        }
    }
    return out;
}

/// One token setting: the override of the selected model, then the ordinary setting, then pi's
/// default. The ordinary value is validated first, like pi.
fn tokenSetting(layers: prr.Layers, overrides: prr.Layers, name: []const u8, default: u64) (Error || prr.Error)!u64 {
    const ordinary = try tokenValue(layers, name);
    const override = try tokenValue(overrides, name);
    return override orelse ordinary orelse default;
}

fn tokenValue(layers: prr.Layers, name: []const u8) (Error || prr.Error)!?u64 {
    const v = prr.effective(prr.children(layers, name)) orelse return null;
    if (v == .null) return null;
    return naturalU64(v) catch return error.InvalidPiCompactionSettings;
}

test "compaction settings default to Pi's and honour merged keys" {
    try std.testing.expectEqual(pc.Settings{}, try resolveCompaction(null, null, null));
    var prof = try parse(std.testing.allocator, "{\"compaction\":{\"enabled\":false,\"reserveTokens\":1000}}");
    defer prof.deinit();
    var proj = try parse(std.testing.allocator, "{\"compaction\":{\"enabled\":true,\"keepRecentTokens\":32}}");
    defer proj.deinit();
    try std.testing.expectEqual(pc.Settings{ .enabled = true, .reserve_tokens = 1000, .keep_recent_tokens = 32 }, try resolveCompaction(prof.value.object.get("compaction"), null, proj.value));
    var bad = try parse(std.testing.allocator, "{\"compaction\":{\"reserveTokens\":-1}}");
    defer bad.deinit();
    try std.testing.expectError(error.InvalidPiCompactionSettings, resolveCompaction(bad.value.object.get("compaction"), null, null));
}

test "compaction token settings beyond u64 are refused, not converted" {
    for ([_][]const u8{
        "{\"compaction\":{\"reserveTokens\":1e30}}",
        "{\"compaction\":{\"keepRecentTokens\":18446744073709551616}}",
        "{\"compaction\":{\"reserveTokens\":1.8446744073709552e19}}",
    }) |text| {
        var v = try parse(std.testing.allocator, text);
        defer v.deinit();
        try std.testing.expectError(error.InvalidPiCompactionSettings, resolveCompaction(v.value.object.get("compaction"), null, null));
    }
    var ok = try parse(std.testing.allocator, "{\"compaction\":{\"reserveTokens\":9007199254740992}}");
    defer ok.deinit();
    const got = try resolveCompaction(ok.value.object.get("compaction"), null, null);
    try std.testing.expectEqual(@as(u64, 9007199254740992), got.reserve_tokens);
}

// pi v1.4.0's `compaction.modelOverrides` (`settings-manager.js:639-659`,
// `getCompactionTokenSetting`).
//
// Pi resolves each token setting through the model override, then the
// ordinary setting, then its built-in default. An ordinary or overridden
// value that is not a non-negative integer, and an override entry that is
// not an object, are named startup errors: pz refuses the value instead of
// coercing it (the D13 rule of this file), and the error names the key.
test "PI140-P12-compaction-model-overrides" {
    const model = "anthropic/claude-sonnet-4-20250514";
    const other = "openai/gpt-5";

    // No override for this model: the ordinary setting, then Pi's default.
    {
        var v = try parse(std.testing.allocator, "{\"compaction\":{\"modelOverrides\":{\"openai/gpt-5\":{\"reserveTokens\":1}}}}");
        defer v.deinit();
        const got = try resolveCompactionFor(v.value.object.get("compaction"), null, null, model);
        try std.testing.expectEqual(pc.Settings{}, got);
    }

    // The override of the selected model wins over the ordinary setting.
    {
        var v = try parse(
            std.testing.allocator,
            "{\"compaction\":{\"reserveTokens\":1000,\"keepRecentTokens\":2000,\"modelOverrides\":{\"anthropic/claude-sonnet-4-20250514\":{\"reserveTokens\":4096}}}}",
        );
        defer v.deinit();
        const got = try resolveCompactionFor(v.value.object.get("compaction"), null, null, model);
        // `keepRecentTokens` is not overridden: the ordinary setting stands.
        try std.testing.expectEqual(pc.Settings{ .reserve_tokens = 4096, .keep_recent_tokens = 2000 }, got);
    }

    // The layers deep-merge: the project file overrides only the field it
    // names, and a global override of another model still loads.
    {
        var glob = try parse(
            std.testing.allocator,
            "{\"compaction\":{\"modelOverrides\":{\"anthropic/claude-sonnet-4-20250514\":{\"reserveTokens\":3000,\"keepRecentTokens\":4000}}}}",
        );
        defer glob.deinit();
        var proj = try parse(
            std.testing.allocator,
            "{\"compaction\":{\"modelOverrides\":{\"anthropic/claude-sonnet-4-20250514\":{\"reserveTokens\":5000}}}}",
        );
        defer proj.deinit();
        const got = try resolveCompactionFor(null, glob.value, proj.value, model);
        try std.testing.expectEqual(pc.Settings{ .reserve_tokens = 5000, .keep_recent_tokens = 4000 }, got);
        // The other model is not selected: nothing of it applies.
        try std.testing.expectEqual(pc.Settings{}, try resolveCompactionFor(null, glob.value, proj.value, other));
    }

    // Without a selected model no override applies, and nothing is refused.
    {
        var v = try parse(std.testing.allocator, "{\"compaction\":{\"modelOverrides\":{\"x/y\":{\"reserveTokens\":-1}}}}");
        defer v.deinit();
        try std.testing.expectEqual(pc.Settings{}, try resolveCompactionFor(v.value.object.get("compaction"), null, null, null));
    }
}

test "PI140-P12-compaction-model-overrides refuse a value that is not a token count" {
    const model = "p/m";
    const bad = [_][]const u8{
        // The ordinary setting is validated before the override, like Pi.
        "{\"compaction\":{\"reserveTokens\":-1,\"modelOverrides\":{\"p/m\":{\"reserveTokens\":1}}}}",
        "{\"compaction\":{\"modelOverrides\":{\"p/m\":{\"reserveTokens\":-1}}}}",
        "{\"compaction\":{\"modelOverrides\":{\"p/m\":{\"keepRecentTokens\":1.5}}}}",
        "{\"compaction\":{\"modelOverrides\":{\"p/m\":{\"reserveTokens\":\"4096\"}}}}",
        // An override entry that is not an object (`:651-653`).
        "{\"compaction\":{\"modelOverrides\":{\"p/m\":42}}}",
        "{\"compaction\":{\"modelOverrides\":{\"p/m\":true}}}",
    };
    for (bad) |text| {
        var v = try parse(std.testing.allocator, text);
        defer v.deinit();
        try std.testing.expectError(
            error.InvalidPiCompactionSettings,
            resolveCompactionFor(v.value.object.get("compaction"), null, null, model),
        );
    }
}
