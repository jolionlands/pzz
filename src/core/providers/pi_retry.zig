const std = @import("std");
const pi_errors = @import("../pi_errors.zig");
const pi_format = @import("../session/pi_format.zig");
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

/// Pi's getRetryDelayMs tries milliseconds first, then seconds or an HTTP date.
/// A past date means retry immediately. An invalid hint leaves jitter in charge.
pub fn serverDelayMs(milliseconds: ?[]const u8, retry_after: ?[]const u8, now_ms: i64) ?f64 {
    if (milliseconds) |raw| {
        if (numericDelay(raw, 1)) |ms| return ms;
    }
    const raw = retry_after orelse return null;
    if (numericDelay(raw, 1000)) |ms| return ms;
    const target_ms = httpDateMs(raw) orelse return null;
    return @floatFromInt(@max(0, target_ms -| now_ms));
}

fn numericDelay(raw: []const u8, factor: f64) ?f64 {
    const value = (std.fmt.parseFloat(f64, raw) catch return null) * factor;
    return if (std.math.isFinite(value)) @max(0, value) else null;
}

/// HTTP-date includes IMF-fixdate and the older RFC 850 and asctime forms.
fn httpDateMs(raw: []const u8) ?i64 {
    const weekdays = [_][]const u8{ "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday" };
    if (raw.len == 24) {
        // Sun Nov  6 08:49:37 1994
        if (raw[3] != ' ' or raw[7] != ' ' or raw[10] != ' ' or raw[19] != ' ') return null;
        for (weekdays) |name| {
            if (std.ascii.eqlIgnoreCase(raw[0..3], name[0..3])) {
                return dateMs(raw[8..10], raw[4..7], raw[20..24], raw[11..19]);
            }
        }
        return null;
    }
    if (raw.len < 29 or raw.len > 33 or !std.ascii.eqlIgnoreCase(raw[raw.len - 4 ..], " GMT")) return null;
    const comma = if (raw.len == 29) 3 else raw.len - 24;
    if (raw[comma] != ',' or raw[comma + 1] != ' ') return null;
    for (weekdays) |name| {
        if (std.ascii.eqlIgnoreCase(raw[0..comma], if (comma == 3) name[0..3] else name)) break;
    } else return null;
    const date = raw[comma + 2 .. raw.len - 4];
    if (comma == 3) {
        // Sun, 06 Nov 1994 08:49:37 GMT
        if (date[2] != ' ' or date[6] != ' ' or date[11] != ' ' or date[0] == ' ') return null;
        return dateMs(date[0..2], date[3..6], date[7..11], date[12..20]);
    }
    // Sunday, 06-Nov-94 08:49:37 GMT
    if (date[2] != '-' or date[6] != '-' or date[9] != ' ' or date[0] == ' ') return null;
    return dateMs(date[0..2], date[3..6], date[7..9], date[10..18]);
}

fn dateMs(day: []const u8, month: []const u8, year: []const u8, time: []const u8) ?i64 {
    var iso = "0000-00-00T00:00:00".*;
    if (year.len == 2) {
        // Pi uses Date.parse's two-digit year window of 1950 to 2049.
        @memcpy(iso[0..2], if (year[0] < '5') "20" else "19");
        @memcpy(iso[2..4], year);
    } else @memcpy(iso[0..4], year);
    @memcpy(iso[8..10], day);
    if (iso[8] == ' ') iso[8] = '0';
    @memcpy(iso[11..19], time);

    // isoToUnixMs converts UTC timestamps but would normalize impossible dates.
    const y = digits(iso[0..4]) orelse return null;
    const d = digits(iso[8..10]) orelse return null;
    const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
    for (months, 1..) |name, n| {
        if (!std.ascii.eqlIgnoreCase(name, month)) continue;
        if (d == 0 or d > std.time.epoch.getDaysInMonth(y, @enumFromInt(n))) return null;
        iso[5] = '0' + @as(u8, @intCast(n / 10));
        iso[6] = '0' + @as(u8, @intCast(n % 10));
        break;
    } else return null;
    if ((digits(time[0..2]) orelse return null) > 23 or
        (digits(time[3..5]) orelse return null) > 59 or
        (digits(time[6..8]) orelse return null) > 59) return null;
    return pi_format.isoToUnixMs(&iso);
}

fn digits(raw: []const u8) ?u16 {
    var value: u16 = 0;
    for (raw) |c| {
        if (!std.ascii.isDigit(c)) return null;
        value = value * 10 + (c - '0');
    }
    return value;
}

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
