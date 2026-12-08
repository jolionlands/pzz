//! CORE-06 retarget: the Pi 1.4.0 retry classifiers, the agent backoff and the
//! Pi 1.4.0 context-overflow patterns.
//!
//! The fixture `providers/core06_retry_140_reference.json` is the recorded output of
//! `tools/core06_oracle/vectors_140.mjs`, which runs the installed Pi 1.4.0
//! `pi-ai/dist/utils/retry.js`:
//!
//!   retry.js  1.4.0 - `RETRYABLE_PROVIDER_ERROR_PATTERN` (utils/retry.js:26-105),
//!            `NON_RETRYABLE_PROVIDER_LIMIT_ERROR_PATTERN` (utils/retry.js:7-25),
//!            `isRetryableAssistantError` (utils/retry.js:202-209) and
//!            `retryDelayMs` (utils/retry.js:107-112).
//!
//! The 0.85.1 vectors of `core06_vectors_reference.json` stay frozen: every one of
//! its 100 F-RETRY classifications and its 16 agent delays are unchanged by 1.4.0.
//!
//! The fixture `providers/core06_overflow_140_reference.json` is the recorded output of
//! `tools/core06_oracle/overflow_140.mjs`, which runs the installed Pi 1.4.0
//! `pi-ai/dist/utils/overflow.js`:
//!
//!   overflow.js 1.4.0 - `OVERFLOW_PATTERNS` (utils/overflow.js:35-64),
//!            `NON_OVERFLOW_PATTERNS` (utils/overflow.js:79-83),
//!            `CEREBRAS_BODYLESS_OVERFLOW_PATTERN` (utils/overflow.js:65),
//!            `isContextOverflow` (utils/overflow.js:118-152) and
//!            `isRecoverableLength` (utils/overflow.js:163-165).
//!
//! Its 71 F-OVERFLOW-140 vectors are the frozen Pi 0.85.1 overflow vectors replayed
//! through Pi 1.4.0: Pi 1.4.0 reclassifies two of them (F-OVERFLOW-040 and
//! F-OVERFLOW-049), and the recording pins the 1.4.0 answers for all of them.
const std = @import("std");
const pi_errors = @import("pi_errors.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Object = std.json.ObjectMap;

const reference = @embedFile("providers/core06_retry_140_reference.json");
const overflow_reference = @embedFile("providers/core06_overflow_140_reference.json");

fn get(v: Value, key: []const u8) Value {
    return v.object.get(key) orelse std.debug.panic("reference lacks {s}", .{key});
}

fn str(v: Value) []const u8 {
    return v.string;
}

fn num(v: Value) f64 {
    return switch (v) {
        .integer => |n| @floatFromInt(n),
        .float => |f| f,
        else => std.debug.panic("not a number", .{}),
    };
}

fn parseRef(alloc: Allocator) !std.json.Parsed(Value) {
    return std.json.parseFromSlice(Value, alloc, reference, .{});
}

fn parseOverflowRef(alloc: Allocator) !std.json.Parsed(Value) {
    return std.json.parseFromSlice(Value, alloc, overflow_reference, .{});
}

/// An optional field of the recorded vector: Pi's `errorMessage` is absent on the
/// silent-overflow vectors, and `contextWindow` / `desiredMaxOutput` are absent on
/// most of the others.
fn find(v: Value, key: []const u8) ?Value {
    return v.object.get(key);
}

/// A recorded token counter, as pz's unsigned counters.
fn numU(v: Value) u64 {
    return switch (v) {
        .integer => |n| if (n < 0) 0 else @intCast(n),
        .float => |f| if (f < 0) 0 else @intFromFloat(f),
        else => std.debug.panic("not a number", .{}),
    };
}

// The recorded pattern tables are Pi 1.4.0's, in Pi's order.
test "pi 1.4.0 retry: the pattern tables are ported verbatim" {
    const alloc = std.testing.allocator;
    var parsed = try parseRef(alloc);
    defer parsed.deinit();

    const want_retryable = get(parsed.value, "retryablePatterns").array.items;
    try std.testing.expectEqual(pi_errors.retryable_pattern_sources.len, want_retryable.len);
    for (want_retryable, 0..) |row, i| {
        try std.testing.expectEqualStrings(str(row), pi_errors.retryable_pattern_sources[i]);
    }

    const want_non_retryable = get(parsed.value, "nonRetryablePatterns").array.items;
    try std.testing.expectEqual(pi_errors.non_retryable_pattern_sources.len, want_non_retryable.len);
    for (want_non_retryable, 0..) |row, i| {
        try std.testing.expectEqualStrings(str(row), pi_errors.non_retryable_pattern_sources[i]);
    }
}

// Every recorded classification of Pi 1.4.0 is reproduced, with the limit table
// read before the retryable one (`isRetryableAssistantError`, utils/retry.js:202-209).
test "pi 1.4.0 retry: the classification vectors are reproduced" {
    const alloc = std.testing.allocator;
    var parsed = try parseRef(alloc);
    defer parsed.deinit();

    var checked: usize = 0;
    var positives: usize = 0;
    for (get(parsed.value, "cases").array.items) |row| {
        if (!std.mem.eql(u8, str(get(row, "group")), "F-RETRY-140")) continue;
        const message = get(get(row, "input"), "message");
        const text = str(get(message, "errorMessage"));
        const want = get(get(row, "output"), "isRetryableAssistantError").bool;
        const got = pi_errors.isRetryable(text);
        errdefer std.debug.print("vector {s}: {s}\n", .{ str(get(row, "id")), text });
        try std.testing.expectEqual(want, got);
        checked += 1;
        if (want) positives += 1;
    }
    try std.testing.expectEqual(@as(usize, 136), checked);
    try std.testing.expect(positives > 0);
}

// The agent backoff of `retryDelayMs(policy, attempt)` (utils/retry.js:107-112):
// the exponential delay, the safe-integer guard and the `maxAgentDelayMs` ceiling.
test "pi 1.4.0 retry: the agent backoff vectors are reproduced" {
    const alloc = std.testing.allocator;
    var parsed = try parseRef(alloc);
    defer parsed.deinit();

    var checked: usize = 0;
    for (get(parsed.value, "cases").array.items) |row| {
        if (!std.mem.eql(u8, str(get(row, "group")), "F-DELAY-140")) continue;
        const input = get(row, "input");
        const base = num(get(input, "baseDelayMs"));
        const attempt: u32 = @intFromFloat(num(get(input, "attempt")));
        const ceiling = get(input, "maxAgentDelayMs");
        const policy: pi_errors.RetryPolicy = .{
            .base_delay_ms = base,
            .max_agent_delay_ms = if (ceiling == .null) null else num(ceiling),
        };
        const want = num(get(get(row, "output"), "delayMs"));
        const got = pi_errors.retryDelayMs(policy, attempt);
        errdefer std.debug.print("vector {s}\n", .{str(get(row, "id"))});
        try std.testing.expectEqual(want, got);
        checked += 1;
    }
    try std.testing.expectEqual(@as(usize, 34), checked);
}

// The ceiling is Pi's default when the setting is absent
// (`DEFAULT_MAX_AGENT_RETRY_DELAY_MS`, utils/retry.js:107).
test "pi 1.4.0 retry: the default ceiling is 60000 ms" {
    try std.testing.expectEqual(@as(f64, 60000), pi_errors.default_max_agent_retry_delay_ms);
    try std.testing.expectEqual(@as(f64, 2000), pi_errors.retryDelayMs(.{ .base_delay_ms = 2000 }, 1));
    try std.testing.expectEqual(@as(f64, 32000), pi_errors.retryDelayMs(.{ .base_delay_ms = 2000 }, 5));
    try std.testing.expectEqual(@as(f64, 60000), pi_errors.retryDelayMs(.{ .base_delay_ms = 2000 }, 6));
    try std.testing.expectEqual(@as(f64, 5000), pi_errors.retryDelayMs(.{ .base_delay_ms = 2000, .max_agent_delay_ms = 5000 }, 10));
}

// A provider-requested delay above the cap makes the error final
// (`validateServerRetryDelayMs`, pi-ai `utils/provider-retry.js:27-33`).
test "pi 1.4.0 retry: a provider-requested delay above the cap is final" {
    try std.testing.expectEqual(@as(f64, 60000), pi_errors.default_max_retry_delay_ms);
    try std.testing.expect(!pi_errors.serverRetryDelayIsFinal(30000, null));
    try std.testing.expect(pi_errors.serverRetryDelayIsFinal(120000, null));
    try std.testing.expect(!pi_errors.serverRetryDelayIsFinal(120000, 0));
    try std.testing.expect(pi_errors.serverRetryDelayIsFinal(60001, 60000));
    try std.testing.expect(!pi_errors.serverRetryDelayIsFinal(60000, 60000));

    var buf: [256]u8 = undefined;
    const text = try pi_errors.serverRetryDelayError(120000, null, "429 too many requests", &buf);
    try std.testing.expectEqualStrings("Server requested 120s retry delay (max: 60s). 429 too many requests", text);
    const capped = try pi_errors.serverRetryDelayError(90000, 30000, "503 overloaded", &buf);
    try std.testing.expectEqualStrings("Server requested 90s retry delay (max: 30s). 503 overloaded", capped);
    // The ceiling of Pi's own message rounds up, like `Math.ceil(ms / 1000)`.
    const rounded = try pi_errors.serverRetryDelayError(60001, 60000, "boom", &buf);
    try std.testing.expectEqualStrings("Server requested 61s retry delay (max: 60s). boom", rounded);
    var small: [4]u8 = undefined;
    try std.testing.expectError(error.NoSpaceLeft, pi_errors.serverRetryDelayError(120000, null, "boom", &small));
}

// P-04: the overflow patterns of Pi 1.4.0.
//
// Pi 1.4.0 (pi-ai `dist/utils/overflow.js:35-64`) adds `prompt (?:is )?too long`,
// `prompt exceeds max length` and the HTTP-413 pattern
// `^(?:[\w -]+ API error \(413\):|413(?:\s|:|$))`, and moves the bodyless
// 400/413 pattern out of the shared table into the Cerebras-only branch
// (`overflow.js:65` and `overflow.js:141-143`).
test "PI140-P04-overflow-patterns" {
    const alloc = std.testing.allocator;
    var parsed = try parseOverflowRef(alloc);
    defer parsed.deinit();

    // The three tables are Pi 1.4.0's, in Pi's order.
    const want_overflow = get(parsed.value, "overflowPatterns").array.items;
    try std.testing.expectEqual(pi_errors.overflow_pattern_sources.len, want_overflow.len);
    for (want_overflow, 0..) |row, i| {
        try std.testing.expectEqualStrings(str(row), pi_errors.overflow_pattern_sources[i]);
    }
    const want_non_overflow = get(parsed.value, "nonOverflowPatterns").array.items;
    try std.testing.expectEqual(pi_errors.non_overflow_pattern_sources.len, want_non_overflow.len);
    for (want_non_overflow, 0..) |row, i| {
        try std.testing.expectEqualStrings(str(row), pi_errors.non_overflow_pattern_sources[i]);
    }
    try std.testing.expectEqualStrings(
        str(get(parsed.value, "cerebrasBodylessPattern")),
        pi_errors.cerebras_bodyless_pattern_source,
    );

    // The three patterns Pi 1.4.0 added.
    try std.testing.expect(pi_errors.isOverflowText("prompt is too long"));
    try std.testing.expect(pi_errors.isOverflowText("prompt too long"));
    try std.testing.expect(pi_errors.isOverflowText("prompt exceeds max length"));
    try std.testing.expect(pi_errors.isOverflowText("429 API error (413): x"));
    try std.testing.expect(pi_errors.isOverflowText("413: too large"));
    // The boundary the look-around exists for: "4130" is not a 413 status.
    try std.testing.expect(!pi_errors.isOverflowText("4130 tokens"));

    // The Cerebras split: the bodyless 400/413 text is an overflow for Cerebras only.
    try std.testing.expect(!pi_errors.isOverflowText("400 status code (no body)"));
    try std.testing.expect(pi_errors.isOverflowTextForProvider("400 status code (no body)", "cerebras"));
    try std.testing.expect(!pi_errors.isOverflowTextForProvider("400 status code (no body)", "openai"));
    try std.testing.expect(!pi_errors.isOverflowTextForProvider("prefix 413 (no body)", "cerebras"));
}

// Every overflow classification Pi 1.4.0 records is reproduced, with the provider
// of the assistant message (`isContextOverflow`, utils/overflow.js:118-152).
test "PI140-P04-overflow-vectors" {
    const alloc = std.testing.allocator;
    var parsed = try parseOverflowRef(alloc);
    defer parsed.deinit();

    var checked: usize = 0;
    var positives: usize = 0;
    for (get(parsed.value, "cases").array.items) |row| {
        const input = get(row, "input");
        const message = get(input, "message");
        const stop = str(get(message, "stopReason"));
        const text = if (find(message, "errorMessage")) |v| str(v) else "";
        const provider = if (find(message, "provider")) |v| str(v) else "";
        const usage = get(message, "usage");
        const window = if (find(input, "contextWindow")) |v| numU(v) else 0;
        const desired = if (find(input, "desiredMaxOutput")) |v| numU(v) else 0;
        const output = get(row, "output");
        const want = get(output, "isContextOverflow").bool;
        const want_recoverable = get(output, "isRecoverableLength").bool;

        const got = pi_errors.isContextOverflowForProvider(
            stop,
            text,
            provider,
            numU(get(usage, "input")),
            numU(get(usage, "cacheRead")),
            numU(get(usage, "output")),
            window,
        );
        errdefer std.debug.print("vector {s}: {s}\n", .{ str(get(row, "id")), text });
        try std.testing.expectEqual(want, got);
        try std.testing.expectEqual(want_recoverable, pi_errors.isRecoverableLength(stop, numU(get(usage, "output")), desired));
        checked += 1;
        if (want) positives += 1;
    }
    try std.testing.expectEqual(@as(usize, 88), checked);
    try std.testing.expectEqual(@as(usize, 42), positives);
}

// The two vectors Pi 1.4.0 reclassifies are the whole delta of this port: the
// "prompt too long" pattern now matches without "is", and the bodyless
// 400/413 pattern belongs to Cerebras alone.
test "PI140-P04-overflow-delta" {
    const alloc = std.testing.allocator;
    var parsed = try parseOverflowRef(alloc);
    defer parsed.deinit();

    const reclassified = get(parsed.value, "reclassified").array.items;
    try std.testing.expectEqual(@as(usize, 2), reclassified.len);
    try std.testing.expectEqualStrings("F-OVERFLOW-040", str(reclassified[0]));
    try std.testing.expectEqualStrings("F-OVERFLOW-049", str(reclassified[1]));

    // F-OVERFLOW-040: "prompt too long; approached max context length by 20
    // tokens" matches `prompt (?:is )?too long` in Pi 1.4.0.
    try std.testing.expect(pi_errors.isOverflowText("prompt too long; approached max context length by 20 tokens"));
    // F-OVERFLOW-049: the bodyless 400 is not an overflow outside Cerebras.
    try std.testing.expect(!pi_errors.isOverflowText("400 status code (no body)"));
    try std.testing.expect(pi_errors.isOverflowTextForProvider("400 status code (no body)", "cerebras"));
}
