//! Pi provider retry: the bounded startup refusal for the effective
//! `retry.provider.maxRetries`, the layered reader's rules, and the provider-level retry
//! policy of `retryProviderRequest` (pi-ai `dist/utils/provider-retry.js`).
//! D13's numeric/type boundary is a pz host contract, not JS coercion parity; every other
//! decision here mirrors the 1.4.0 source. Settings resolution lives in
//! `pi_retry_settings.zig::resolveProviderRetry`; this file owns the layer rules and the
//! decision one failed attempt makes.
const std = @import("std");
const Value = std.json.Value;
const policy = @import("../core/providers/pi_retry.zig");

pub const Error = error{ UnsupportedPiProviderRetries, InvalidPiProviderRetrySettings };
pub const Layers = [3]?Value;

/// All values are borrowed from the selected profile and already loaded config.
/// Only retry.provider.maxRetries is resolved; no allocation or second file read.
pub fn preflight(profile_retry: ?Value, global: ?Value, project: ?Value) Error!void {
    const retries: Layers = .{ profile_retry, member(global, "retry"), member(project, "retry") };
    if (!try container(retries)) return;
    const providers = children(retries, "provider");
    if (!try container(providers)) return;
    const leaf = effective(children(providers, "maxRetries")) orelse return;
    if (leaf == .null) return;
    const number: f64 = switch (leaf) {
        .integer => |v| @floatFromInt(v),
        .float => |v| v,
        .number_string => |v| std.fmt.parseFloat(f64, v) catch return error.InvalidPiProviderRetrySettings,
        else => return error.InvalidPiProviderRetrySettings,
    };
    // Classify binary64, as JSON.parse does, before testing the host's integral
    // boundary. Overflow infinities are not finite fractions; underflow is zero.
    if (std.math.isNan(number) or (std.math.isFinite(number) and @trunc(number) != number))
        return error.InvalidPiProviderRetrySettings;
    if (number > std.math.maxInt(u32)) return error.UnsupportedPiProviderRetries;
}

pub fn member(value: ?Value, key: []const u8) ?Value {
    const v = value orelse return null;
    return if (v == .object) v.object.get(key) else null;
}

pub fn effective(layers: Layers) ?Value {
    var out: ?Value = null;
    for (layers) |layer| if (layer) |v| { out = v; };
    return out;
}

pub fn container(layers: Layers) Error!bool {
    const value = effective(layers) orelse return false;
    return switch (value) {
        .null => false,
        .object => true,
        else => error.InvalidPiProviderRetrySettings,
    };
}

/// Object/object merges preserve missing children. A non-object replacement
/// discards all lower descendants, even when a later empty object replaces it.
pub fn children(parents: Layers, key: []const u8) Layers {
    var out: Layers = .{ null, null, null };
    for (parents, 0..) |parent, i| {
        if (parent) |value| {
            if (value == .object) {
                out[i] = value.object.get(key);
            } else {
                out = .{ null, null, null };
            }
        }
    }
    return out;
}

pub const ProviderRetry = policy.ProviderRetry;
pub const Failure = policy.Failure;
pub const Step = policy.Step;
pub const retryable = policy.retryable;
pub const step = policy.step;
pub const noRetryStatuses = policy.noRetryStatuses;
