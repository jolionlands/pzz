const std = @import("std");
const pi_errors = @import("../pi_errors.zig");
const provider_retry = @import("retry.zig");

/// `getProviderRetrySettings()` (`settings-manager.js:724-729`) as the merged settings
/// yield it. `null` is Pi's `undefined`, i.e. the API's own default.
pub const ProviderRetry = struct {
    /// `retry.provider.maxRetries`; `null` leaves the budget to the API.
    max_retries: ?u32 = null,
    /// `retry.provider.maxRetryDelayMs ?? DEFAULT_MAX_RETRY_DELAY_MS` (60000). Zero
    /// disables the ceiling: `validateServerRetryDelayMs` tests `maxDelayMs > 0`.
    max_retry_delay_ms: f64 = pi_errors.default_max_retry_delay_ms,
    /// `retry.provider.timeoutMs`; `null` leaves the request timeout to the transport.
    timeout_ms: ?u64 = null,
};

/// `isRetryableProviderError(error)` (pi-ai `utils/provider-retry.js:11-20`): the
/// `x-should-retry` header decides first, then a failure with no status retries, then
/// the pinned SDK set — 408, 409, 429 and every 5xx.
pub fn retryable(failure: Failure) bool {
    if (failure.should_retry) |should| return should;
    const status = failure.status orelse return true;
    return status == 408 or status == 409 or status == 429 or status >= 500;
}

/// The `NO_RETRY_STATUSES` veto of an API: statuses that fail at once although
/// `retryable` would retry them (`pi-ai/dist/api/openai-decisions.js:121`). Only the
/// classifier APIs of 1.4.0 name one; every other API has an empty list.
pub fn noRetryStatuses(api: []const u8) []const u16 {
    if (std.mem.eql(u8, api, openai_decisions_api)) return &openai_decisions_no_retry_statuses;
    return &.{};
}

const openai_decisions_api = "openai-decisions";
const openai_decisions_no_retry_statuses = [_]u16{504};

/// One failed provider attempt as `retryProviderRequest` sees it.
pub const Failure = struct {
    /// `error.status`; `null` is the transport failure Pi calls `undefined`.
    status: ?u16 = null,
    /// `error.headers.get("x-should-retry")` as Pi reads it: `true`, `false` or absent.
    should_retry: ?bool = null,
    /// `retry-after-ms`, or `retry-after` converted to ms, when the parsed value is
    /// finite — Pi skips a non-finite one and falls through to the exponential delay.
    /// `null` selects the exponential delay.
    server_delay_ms: ?f64 = null,
    /// `maxRetries - retriesRemaining`: the zero-based retry index of this attempt.
    retry_index: u32 = 0,
};

/// What `retryProviderRequest` does after one failed attempt.
pub const Step = union(enum) {
    /// Wait this long, then retry.
    retry_after_ms: f64,
    /// Rethrow: the budget is spent, the error is not retryable, or the API's
    /// `noRetryStatuses` vetoes the status.
    fail: void,
    /// `validateServerRetryDelayMs` refused the provider's own delay, so the error is
    /// final. Render the message with `pi_errors.serverRetryDelayError`.
    server_delay_exceeded: struct { delay_ms: f64, max_delay_ms: f64 },
};

/// `retryProviderRequest`'s body (pi-ai `utils/provider-retry.js:78-99`) reduced to one
/// attempt's decision. `retries_remaining` is Pi's budget after the failed attempt;
/// `random` is the `Math.random()` of the exponential branch's jitter, so the delay is
/// scaled by `1 - random * 0.25` (pass 0 for the un-jittered delay).
pub fn step(
    settings: ProviderRetry,
    retries_remaining: u32,
    failure: Failure,
    no_retry_statuses: []const u16,
    random: f64,
) Step {
    // `retriesRemaining <= 0 || !isProviderError(error) || !isRetryableProviderError(error)`.
    if (retries_remaining == 0 or !retryable(failure)) return .{ .fail = {} };
    // `error.status !== undefined && options.noRetryStatuses?.includes(error.status)`.
    if (failure.status) |status| {
        if (std.mem.indexOfScalar(u16, no_retry_statuses, status) != null) return .{ .fail = {} };
    }
    if (failure.server_delay_ms) |delay| {
        // `validateServerRetryDelayMs`: above the ceiling the error is final.
        if (pi_errors.serverRetryDelayIsFinal(delay, settings.max_retry_delay_ms)) {
            return .{ .server_delay_exceeded = .{ .delay_ms = delay, .max_delay_ms = settings.max_retry_delay_ms } };
        }
        return .{ .retry_after_ms = delay };
    }
    const exponential: f64 = @floatFromInt(provider_retry.providerDelayMs(failure.retry_index));
    return .{ .retry_after_ms = exponential * (1 - random * 0.25) };
}
