//! Pure Pi 1.4.0 error classifiers (CORE-06 CE1/CE2/CE3).
//! Source: pi-ai/dist/utils/{retry,overflow,provider-retry}.js and
//! pi-coding-agent/dist/core/agent-session.js, pinned by the test fixture provenance.
//! No I/O, allocation, native-provider policy, retry loop, or scheduling conversion.
//! Regexes compile into bounded Thompson NFAs. Matching is linear in UTF-16 units
//! times the fixed pattern/state count; no recursive text backtracking or input cap.
//! ASCII case folding matches JS /i without /u for these ASCII-only patterns.
//! Invalid UTF-8 bytes are treated as replacement characters, one per invalid byte.
const std = @import("std");

pub const stop_stop = "stop";
pub const stop_length = "length";
pub const stop_error = "error";
pub const stop_tool_use = "toolUse";
pub const stop_aborted = "aborted";
pub const stream_ended_without_finish = "Stream ended without finish_reason";
pub const provider_jitter_lower_exclusive: f64 = 0.75;
pub const provider_jitter_upper_inclusive: f64 = 1.0;

pub fn length_failure(name: []const u8, buf: []u8) error{NoSpaceLeft}![]const u8 {
    return std.fmt.bufPrint(buf, "Tool call \"{s}\" was not executed: the response hit the output token limit, so its arguments may be truncated. Re-issue the tool call with complete arguments.", .{name});
}
pub fn finish_reason_error(reason: []const u8, buf: []u8) error{NoSpaceLeft}![]const u8 {
    return std.fmt.bufPrint(buf, "Provider finish_reason: {s}", .{reason});
}

pub fn isRetryable(text: []const u8) bool {
    return !matchesAny(&non_retryable, text) and matchesAny(&retryable, text);
}
/// Whether the server says that the request itself cannot be served: an error
/// body of the type `invalid_request_error`, whatever its status. A hub answers
/// 503 that way when no provider of a model takes tools. The same request
/// mostly gets the same answer, so it is not worth the whole retry budget. pz's
/// own rule, on top of Pi's table. A rate limit (429) and a timeout (408) stay
/// with the table.
pub fn refusesRequest(text: []const u8) bool {
    // `503: {...}`, or the same behind the word of whoever passes it on.
    const head = text[0 .. std.mem.indexOfScalar(u8, text, '{') orelse return false];
    if (std.mem.indexOf(u8, head, "429") != null or std.mem.indexOf(u8, head, "408") != null) return false;
    return std.mem.eql(u8, field(text, "\"type\"") orelse return false, "invalid_request_error");
}

/// What the server said, out of an error text that holds its JSON body: the
/// `message`, or the start of the text. A slice of `text`, for one line.
pub fn saidText(text: []const u8) []const u8 {
    const said = field(text, "\"message\"") orelse text;
    const line = said[0 .. std.mem.indexOfAny(u8, said, "\r\n") orelse said.len];
    var end = @min(line.len, 200);
    while (end > 0 and end < line.len and (line[end] & 0xC0) == 0x80) end -= 1;
    return line[0..end];
}

/// The string value behind the first `key` that has one, still escaped.
fn field(text: []const u8, key: []const u8) ?[]const u8 {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, text, from, key)) |at| {
        from = at + key.len;
        const rest = std.mem.trimStart(u8, text[from..], " \t\r\n");
        if (rest.len == 0 or rest[0] != ':') continue;
        const value = std.mem.trimStart(u8, rest[1..], " \t\r\n");
        if (value.len == 0 or value[0] != '"') continue;
        var end: usize = 1;
        while (end < value.len and value[end] != '"') : (end += 1) {
            if (value[end] == '\\') end += 1;
        }
        return value[1..@min(end, value.len)];
    }
    return null;
}

test "RETRY a request the server cannot serve is told apart from a busy server, and its reason is one line" {
    const hub = "503: {\"message\":\"No providers with tools / function calling capability available\",\"type\":\"invalid_request_error\",\"details\":{\"lanes\":[{\"lane\":\"a/b\"}]}}";
    // Pi's table sees the 503 only.
    try std.testing.expect(isRetryable(hub));
    try std.testing.expect(refusesRequest(hub));
    try std.testing.expectEqualStrings("No providers with tools / function calling capability available", saidText(hub));
    try std.testing.expect(refusesRequest("500 {\"error\": {\"type\" : \"invalid_request_error\"}}"));
    try std.testing.expect(!refusesRequest("503: {\"message\":\"invalid_request_error\",\"type\":\"api_error\"}"));
    try std.testing.expect(refusesRequest("child_failed: " ++ hub));
    try std.testing.expect(!refusesRequest("child_failed: 429: {\"type\":\"invalid_request_error\"}"));
    try std.testing.expect(!refusesRequest("429: {\"type\":\"invalid_request_error\"}"));
    try std.testing.expect(!refusesRequest("503 Service Unavailable"));
    try std.testing.expectEqualStrings("503 Service Unavailable", saidText("503 Service Unavailable\nmore"));
    try std.testing.expectEqualStrings("cut", saidText("{\"message\":\"cut"));
}

/// The error-text half of Pi 1.4.0's `isContextOverflow` (pi-ai
/// `utils/overflow.js:118-143`) without the provider: the shared overflow table
/// and the non-overflow exclusions. The bodyless 400/413 text belongs to the
/// Cerebras provider alone and is not part of this table; use
/// `isOverflowTextForProvider` for the full rule.
pub fn isOverflowText(text: []const u8) bool {
    return !matchesAny(&non_overflow, text) and matchesAny(&overflow, text);
}
/// Pi 1.4.0's error-text overflow rule with the provider of the assistant
/// message: the shared table, the non-overflow exclusions, and the bodyless
/// 400/413 pattern for Cerebras (pi-ai `utils/overflow.js:65` and `:141-143`).
pub fn isOverflowTextForProvider(text: []const u8, provider: []const u8) bool {
    if (matchesAny(&non_overflow, text)) return false;
    if (matchesAny(&overflow, text)) return true;
    return isCerebras(provider) and matchesAny(&cerebras_bodyless, text);
}
/// `message.provider === "cerebras"` (pi-ai `utils/overflow.js:141`).
fn isCerebras(provider: []const u8) bool {
    return std.mem.eql(u8, provider, "cerebras");
}

// Token values are the repo's nonnegative integer counters. Convert each operand
// to f64 before arithmetic, as JS does (including rounding beyond 2**53).
// A zero context window is the source's falsy / missing-window case.
// The provider of the response is not part of this rule: the bodyless 400/413
// text is a Cerebras overflow only, so it stays out of it. The caller that knows
// the provider calls `isContextOverflowForProvider` instead.
pub fn isContextOverflow(stop: []const u8, text: []const u8, input_tokens: u64, cache_read: u64, output_tokens: u64, context_window: u64) bool {
    return isContextOverflowForProvider(stop, text, "", input_tokens, cache_read, output_tokens, context_window);
}

/// Pi 1.4.0's `isContextOverflow(message, contextWindow)`
/// (pi-ai `utils/overflow.js:118-152`) with the provider of the assistant
/// message: the error-text rule, the silent overflow of a `stop` and the
/// length-stop overflow of a server that truncates the input.
pub fn isContextOverflowForProvider(stop: []const u8, text: []const u8, provider: []const u8, input_tokens: u64, cache_read: u64, output_tokens: u64, context_window: u64) bool {
    const Stop = enum { err, stop, length };
    const kind = std.StaticStringMap(Stop).initComptime(.{
        .{ stop_error, .err }, .{ stop_stop, .stop }, .{ stop_length, .length },
    }).get(stop) orelse return false;
    if (kind == .err) return text.len != 0 and isOverflowTextForProvider(text, provider);
    if (context_window == 0) return false;
    const input = @as(f64, @floatFromInt(input_tokens)) + @as(f64, @floatFromInt(cache_read));
    const window: f64 = @floatFromInt(context_window);
    return switch (kind) {
        .stop => input > window,
        .length => output_tokens == 0 and input >= window * 0.99,
        .err => false, // handled above; error stops never use token heuristics
    };
}
pub fn isRecoverableLength(stop: []const u8, output_tokens: u64, desired_max_output: u64) bool {
    return std.mem.eql(u8, stop, stop_length) and desired_max_output > 0 and
        @as(f64, @floatFromInt(output_tokens)) < @as(f64, @floatFromInt(desired_max_output));
}

/// `DEFAULT_MAX_AGENT_RETRY_DELAY_MS` (pi-ai `utils/retry.js:107`): the ceiling of the
/// agent-level backoff. Pi 1.4.0 caps the wait so a long outage stays responsive.
pub const default_max_agent_retry_delay_ms: f64 = 60_000;
/// `DEFAULT_MAX_RETRY_DELAY_MS` (pi-ai `utils/provider-retry.js:1`): the ceiling of a
/// provider-requested retry delay.
pub const default_max_retry_delay_ms: f64 = 60_000;
/// `Number.MAX_SAFE_INTEGER` (2**53-1): the substitute Pi uses when the computed
/// delay is not a safe integer.
pub const max_safe_integer: f64 = 9_007_199_254_740_991;

/// The agent retry policy of `getRetrySettings()` (settings-manager.js:694-701).
pub const RetryPolicy = struct {
    /// `settings.retry.baseDelayMs`.
    base_delay_ms: f64,
    /// `settings.retry.maxAgentDelayMs`; `null` is Pi's `?? DEFAULT_MAX_AGENT_RETRY_DELAY_MS`.
    max_agent_delay_ms: ?f64 = null,
};

/// `retryDelayMs(policy, attempt)` (pi-ai `utils/retry.js:108-112`):
///
/// ```js
/// export function retryDelayMs(policy, attempt) {
///     const delay = policy.baseDelayMs * 2 ** Math.max(0, attempt - 1);
///     const safeDelay = Number.isSafeInteger(delay) ? delay : Number.MAX_SAFE_INTEGER;
///     return Math.min(safeDelay, policy.maxAgentDelayMs ?? DEFAULT_MAX_AGENT_RETRY_DELAY_MS);
/// }
/// ```
///
/// The attempt is Pi's natural-number counter, already incremented past zero. A delay
/// that is not a safe integer (a fraction, an infinity, a NaN) becomes
/// `Number.MAX_SAFE_INTEGER` and is then cut to the ceiling. The result stays a
/// binary64 like the JS number; the conversion to an actual scheduler delay belongs to
/// the retry integration.
pub fn retryDelayMs(policy: RetryPolicy, attempt: u32) f64 {
    const exponent = @max(0, @as(f64, @floatFromInt(attempt)) - 1);
    const delay = policy.base_delay_ms * std.math.pow(f64, 2, exponent);
    const safe_delay = if (isSafeInteger(delay)) delay else max_safe_integer;
    const ceiling = policy.max_agent_delay_ms orelse default_max_agent_retry_delay_ms;
    return jsMin(safe_delay, ceiling);
}

/// `Number.isSafeInteger`: an integral binary64 within +/-(2**53-1).
fn isSafeInteger(value: f64) bool {
    if (std.math.isNan(value) or std.math.isInf(value)) return false;
    if (value != @trunc(value)) return false;
    return @abs(value) <= max_safe_integer;
}

/// `Math.min`: NaN wins over every number, and -0 sorts below 0.
fn jsMin(a: f64, b: f64) f64 {
    if (std.math.isNan(a) or std.math.isNan(b)) return std.math.nan(f64);
    if (a == 0 and b == 0) return if (std.math.signbit(a)) a else b;
    return if (a < b) a else b;
}

/// `validateServerRetryDelayMs(delayMs, maxRetryDelayMs, ...)`
/// (pi-ai `utils/provider-retry.js:27-33`): a provider-requested delay above the cap
/// makes the error final - Pi throws instead of waiting.
pub fn serverRetryDelayIsFinal(delay_ms: f64, max_retry_delay_ms: ?f64) bool {
    const max_delay = max_retry_delay_ms orelse default_max_retry_delay_ms;
    return max_delay > 0 and delay_ms > max_delay;
}

/// The error text Pi throws when the provider-requested delay is above the cap:
/// `Server requested {ceil(delayMs / 1000)}s retry delay (max: {ceil(maxDelayMs / 1000)}s). {message}`
/// (pi-ai `utils/provider-retry.js:29-31`).
pub fn serverRetryDelayError(
    delay_ms: f64,
    max_retry_delay_ms: ?f64,
    provider_error_message: []const u8,
    buf: []u8,
) error{NoSpaceLeft}![]const u8 {
    const max_delay = max_retry_delay_ms orelse default_max_retry_delay_ms;
    return std.fmt.bufPrint(buf, "Server requested {d}s retry delay (max: {d}s). {s}", .{
        jsCeilSeconds(delay_ms),
        jsCeilSeconds(max_delay),
        provider_error_message,
    });
}

/// `Math.ceil(ms / 1000)` as an integer count of seconds.
fn jsCeilSeconds(ms: f64) i64 {
    const seconds = @ceil(ms / 1000);
    if (std.math.isNan(seconds)) return 0;
    if (seconds >= 9.2e18) return std.math.maxInt(i64);
    if (seconds <= -9.2e18) return std.math.minInt(i64);
    return @intFromFloat(seconds);
}
/// Node clamps a timer delay above 2**31-1 (and NaN) to 1 ms (`TimeoutOverflowWarning`).
pub fn timerMs(delay: f64) u64 {
    if (std.math.isNan(delay) or delay > 2147483647.0) return 1;
    if (delay < 1) return 1;
    return @intFromFloat(@trunc(delay));
}
// Provider retry_index is a natural-number counter; cap before shifting so even
// maxInt(u32) preserves Math.min(0.5 * 2**retryIndex, 8) * 1000 without overflow.
pub fn providerDelayCeilingMs(retry_index: u32) u64 {
    return @as(u64, 500) << @as(u6, @intCast(@min(retry_index, 4)));
}

// NON_RETRYABLE_PROVIDER_LIMIT_ERROR_PATTERN (pi-ai `utils/retry.js:7-25`). The order
// is Pi's; the table is matched before the retryable one, so a limit always wins.
pub const non_retryable_pattern_sources = [_][]const u8{
    "GoUsageLimitError",
    "FreeUsageLimitError",
    "Monthly usage limit reached",
    "available balance",
    "insufficient_quota",
    "out of budget",
    "quota exceeded",
    "billing",
    "subscription_sharing_usage_limit_exceeded",
    "subscription_sharing_workplace_individual_usage_limit_exceeded",
};
const non_retryable = compilePatterns(&non_retryable_pattern_sources);

// RETRYABLE_PROVIDER_ERROR_PATTERN (pi-ai `utils/retry.js:26-105`). The order is Pi's.
pub const retryable_pattern_sources = [_][]const u8{
    "overloaded",
    "server_busy",
    "servers are currently busy",
    "currently experiencing high demand",
    "model is at capacity",
    "rate.?limit",
    "too many requests",
    "(?<![a-z0-9])(?:429|500|502|503|504|520|524)(?![a-z0-9])",
    "service.?(?:is.?)?(?:temporarily.?)?unavailable",
    "server.?error",
    "internal.?error",
    "provider.?returned.?(?:an.?)?error",
    "exceeded request buffer limit while retrying upstream",
    "unable to forward upstream",
    "upstream.?request.?failed",
    "upstream_stream_read_error",
    "stream was interrupted",
    "http/?2 stream failed",
    "network.?error",
    "connection.?error",
    "connection.?refused",
    "connection.?lost",
    "other side closed",
    "fetch failed",
    "request to \\S+ failed, reason:",
    "getaddrinfo",
    "ENOTFOUND",
    "EAI_AGAIN",
    "upstream.?connect",
    "reset before headers",
    "socket hang up",
    "socket connection was closed",
    "timed? out",
    "timeout",
    "terminated",
    "websocket.?closed",
    "websocket.?error",
    "ended without",
    "stream ended before message_stop",
    "stream ended before a terminal response event",
    "http2 request did not get a response",
    "stream disconnected before completion",
    "pending stream has been canceled",
    "retry delay",
    "you can retry your request",
    "try your request again",
    "please retry your request",
    "ResourceExhausted",
    "subscription_sharing_usage_unavailable",
    "subscription_sharing_user_unavailable",
};
const retryable = compilePatterns(&retryable_pattern_sources);

/// OVERFLOW_PATTERNS (pi-ai `utils/overflow.js:35-64`). The order is Pi's.
/// Pi 1.4.0 added `prompt (?:is )?too long`, `prompt exceeds max length` and the
/// HTTP-413 pattern; the bodyless 400/413 pattern left this table and became the
/// Cerebras-only `CEREBRAS_BODYLESS_OVERFLOW_PATTERN` below.
pub const overflow_pattern_sources = [_][]const u8{
    "prompt (?:is )?too long",
    "prompt exceeds max length",
    "request_too_large",
    "input is too long for requested model",
    "exceeds the context window",
    "exceeds (?:the )?(?:model'?s )?maximum context length(?: of [\\d,]+ tokens?|\\s*\\([\\d,]+\\))",
    "input token count.*exceeds the maximum",
    "maximum prompt length is \\d+",
    "reduce the length of the messages",
    "maximum context length is \\d+ tokens",
    "exceeds (?:the )?maximum allowed input length of [\\d,]+ tokens?",
    "input \\(\\d+ tokens\\) is longer than the model'?s context length \\(\\d+ tokens\\)",
    "exceeds the limit of \\d+",
    "exceeds the available context size",
    "greater than the context length",
    "context window exceeds limit",
    "exceeded model token limit",
    "too large for model with \\d+ maximum context length",
    "prompt has [\\d,]+ tokens?, but the configured context size is [\\d,]+ tokens?",
    "model_context_window_exceeded",
    "prompt too long; exceeded (?:max )?context length",
    "range of input length should be",
    "context[_ ]length[_ ]exceeded",
    "too many tokens",
    "token limit exceeded",
    "^(?:[\\w -]+ API error \\(413\\):|413(?:\\s|:|$))",
};
const overflow = compilePatterns(&overflow_pattern_sources);

/// NON_OVERFLOW_PATTERNS (pi-ai `utils/overflow.js:79-83`). The order is Pi's.
pub const non_overflow_pattern_sources = [_][]const u8{
    "^(Throttling error|Service unavailable):",
    "rate limit",
    "too many requests",
};
const non_overflow = compilePatterns(&non_overflow_pattern_sources);

/// CEREBRAS_BODYLESS_OVERFLOW_PATTERN (pi-ai `utils/overflow.js:65`). Pi 1.4.0
/// applies it only when the provider of the message is `cerebras`
/// (`utils/overflow.js:141-143`), so it is not part of the shared table.
pub const cerebras_bodyless_pattern_source = "^4(?:00|13)\\s*(?:status code)?\\s*\\(no body\\)";
const cerebras_bodyless = compilePatterns(&.{cerebras_bodyless_pattern_source});

const capacity = 128;
const none: u8 = 255;
const class_capacity = 16;
const Kind = enum { literal, dot, digit, not_space, class, space, split, start, end, accept, lookbehind, lookahead };
const State = struct { kind: Kind, char: u8 = 0, next: u8 = none, other: u8 = none, negated: bool = false };
/// A character class of inclusive code-unit ranges. `negated` is JS's `[^...]`.
const Class = struct {
    ranges: [12]ClassRange = undefined,
    len: u8 = 0,
    negated: bool = false,

    fn addRange(self: *Class, lo: u16, hi: u16) ParseError!void {
        if (self.len == self.ranges.len) return error.PatternTooLarge;
        self.ranges[self.len] = .{ .lo = lo, .hi = hi };
        self.len += 1;
    }
};
const ClassRange = struct { lo: u16, hi: u16 };
const Link = struct { index: u8, other: bool = false };
const Fragment = struct {
    start: u8,
    links: [capacity]Link = undefined,
    len: usize = 0,
    fn append(self: *Fragment, rhs: Fragment) ParseError!void {
        if (self.len + rhs.len > capacity) return error.PatternTooLarge;
        @memcpy(self.links[self.len..][0..rhs.len], rhs.links[0..rhs.len]);
        self.len += rhs.len;
    }
};
const ParseError = error{ UnsupportedPattern, PatternTooLarge };
const Program = struct {
    states: [capacity]State = undefined,
    len: usize = 0,
    start: u8 = none,
    end: u8 = none,
    classes: [class_capacity]Class = undefined,
    class_len: u8 = 0,

    fn addClass(self: *Program, cls: Class) ParseError!u8 {
        if (self.class_len == class_capacity) return error.PatternTooLarge;
        const index = self.class_len;
        self.classes[index] = cls;
        self.class_len += 1;
        return index;
    }

    fn add(self: *const Program, set: *[capacity]bool, index: u8, at_start: bool, ctx: Ctx) void {
        if (index == none or set[index]) return;
        set[index] = true;
        const s = self.states[index];
        switch (s.kind) {
            .split => {
                self.add(set, s.next, at_start, ctx);
                self.add(set, s.other, at_start, ctx);
            },
            .start => if (at_start) self.add(set, s.next, at_start, ctx),
            // `$` without the `m` flag: the end of the input. The unit that
            // starts at the position is absent exactly at the end of the text.
            .end => if (ctx.next == null) self.add(set, s.next, at_start, ctx),
            // A look-around is a zero-width assertion: it is decided at the position
            // the closure is computed for, and the path dies when it does not hold.
            .lookbehind => {
                const unit = ctx.prev;
                const hit = unit != null and classMatches(self.classes[s.char], unit.?);
                if (if (s.negated) !hit else hit) self.add(set, s.next, at_start, ctx);
            },
            .lookahead => {
                const unit = ctx.next;
                const hit = unit != null and classMatches(self.classes[s.char], unit.?);
                if (if (s.negated) !hit else hit) self.add(set, s.next, at_start, ctx);
            },
            else => {},
        }
    }
    fn matches(self: *const Program, text: []const u8) bool {
        var active: [capacity]bool = @splat(false);
        var units = Units{ .text = text };
        var at_start = true;
        var prev: ?u16 = null;
        while (true) {
            self.add(&active, self.start, at_start, .{ .prev = prev, .next = units.peek() });
            if (active[self.end]) return true;
            const unit = units.next() orelse return false;
            var next: [capacity]bool = @splat(false);
            const after: Ctx = .{ .prev = unit, .next = units.peek() };
            for (self.states[0..self.len], 0..) |s, i| {
                if (active[i] and consumes(s, unit, &self.classes)) self.add(&next, s.next, false, after);
            }
            active = next;
            at_start = false;
            prev = unit;
        }
    }
};
/// The text around the position a closure is computed for: the unit consumed just
/// before it and the unit that starts at it.
const Ctx = struct { prev: ?u16, next: ?u16 };
fn jsSpace(c: u16) bool {
    return switch (c) {
        0x09...0x0d, 0x20, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000, 0xfeff => true,
        else => false,
    };
}
fn consumes(s: State, c: u16, classes: []const Class) bool {
    return switch (s.kind) {
        .literal => c < 128 and std.ascii.toLower(@as(u8, @intCast(c))) == std.ascii.toLower(s.char),
        .dot => c != '\n' and c != '\r' and c != 0x2028 and c != 0x2029,
        .digit => c >= '0' and c <= '9',
        .not_space => !jsSpace(c),
        .class => classMatches(classes[s.char], c),
        .space => jsSpace(c),
        else => false,
    };
}
/// A class matches with JS /i semantics: ASCII case folding only, so a non-ASCII
/// letter never folds into an ASCII range (ES Canonicalize keeps it apart).
fn classMatches(cls: Class, c: u16) bool {
    var hit = classInRanges(cls, c);
    if (!hit and c < 128) {
        const byte: u8 = @intCast(c);
        const lower = std.ascii.toLower(byte);
        if (lower != byte) hit = classInRanges(cls, lower);
        if (!hit) {
            const upper = std.ascii.toUpper(byte);
            if (upper != byte) hit = classInRanges(cls, upper);
        }
    }
    return if (cls.negated) !hit else hit;
}
fn classInRanges(cls: Class, c: u16) bool {
    for (cls.ranges[0..cls.len]) |range| {
        if (c >= range.lo and c <= range.hi) return true;
    }
    return false;
}
// Iterator yields surrogate halves separately, exactly as non-/u JS regexes do.
const Units = struct {
    text: []const u8,
    pos: usize = 0,
    low: ?u16 = null,
    fn next(self: *Units) ?u16 {
        if (self.low) |v| {
            self.low = null;
            return v;
        }
        if (self.pos == self.text.len) return null;
        const lead = self.text[self.pos];
        const n = std.unicode.utf8ByteSequenceLength(lead) catch {
            self.pos += 1;
            return 0xfffd;
        };
        if (n > self.text.len - self.pos) {
            self.pos += 1;
            return 0xfffd;
        }
        const scalar = std.unicode.utf8Decode(self.text[self.pos..][0..n]) catch {
            self.pos += 1;
            return 0xfffd;
        };
        self.pos += n;
        if (scalar <= 0xffff) return @intCast(scalar);
        const pair = scalar - 0x10000;
        self.low = @intCast(0xdc00 + (pair & 0x3ff));
        return @intCast(0xd800 + (pair >> 10));
    }
    /// The unit `next` would return, without consuming it.
    fn peek(self: *Units) ?u16 {
        if (self.low) |v| return v;
        if (self.pos == self.text.len) return null;
        const lead = self.text[self.pos];
        const n = std.unicode.utf8ByteSequenceLength(lead) catch return 0xfffd;
        if (n > self.text.len - self.pos) return 0xfffd;
        const scalar = std.unicode.utf8Decode(self.text[self.pos..][0..n]) catch return 0xfffd;
        if (scalar <= 0xffff) return @intCast(scalar);
        const pair = scalar - 0x10000;
        return @intCast(0xd800 + (pair >> 10));
    }
};

const Parser = struct {
    text: []const u8,
    pos: usize = 0,
    program: Program = .{},

    fn emit(self: *Parser, s: State) ParseError!u8 {
        if (self.program.len == capacity) return error.PatternTooLarge;
        const index: u8 = @intCast(self.program.len);
        self.program.states[index] = s;
        self.program.len += 1;
        return index;
    }
    fn atom(self: *Parser, kind: Kind, char: u8) ParseError!Fragment {
        const i = try self.emit(.{ .kind = kind, .char = char });
        var f = Fragment{ .start = i, .len = 1 };
        f.links[0] = .{ .index = i };
        return f;
    }
    fn patch(self: *Parser, f: Fragment, to: u8) void {
        for (f.links[0..f.len]) |link| {
            if (link.other) self.program.states[link.index].other = to else self.program.states[link.index].next = to;
        }
    }
    fn alternative(self: *Parser) ParseError!Fragment {
        var lhs = try self.sequence();
        while (self.pos < self.text.len and self.text[self.pos] == '|') {
            self.pos += 1;
            const rhs = try self.sequence();
            const start = try self.emit(.{ .kind = .split, .next = lhs.start, .other = rhs.start });
            try lhs.append(rhs);
            lhs.start = start;
        }
        return lhs;
    }
    fn sequence(self: *Parser) ParseError!Fragment {
        var result: ?Fragment = null;
        while (self.pos < self.text.len and self.text[self.pos] != ')' and self.text[self.pos] != '|') {
            var f = try self.term();
            if (self.pos < self.text.len) {
                const q = self.text[self.pos];
                if (q == '?' or q == '*' or q == '+') {
                    self.pos += 1;
                    const split = try self.emit(.{ .kind = .split, .next = f.start });
                    if (q != '?') self.patch(f, split);
                    if (q == '?') {
                        if (f.len == capacity) return error.PatternTooLarge;
                        f.links[f.len] = .{ .index = split, .other = true };
                        f.len += 1;
                    } else {
                        f.len = 1;
                        f.links[0] = .{ .index = split, .other = true };
                    }
                    if (q != '+') f.start = split;
                }
            }
            if (result) |previous| {
                self.patch(previous, f.start);
                f.start = previous.start;
            }
            result = f;
        }
        return result orelse error.UnsupportedPattern;
    }
    fn term(self: *Parser) ParseError!Fragment {
        const c = self.text[self.pos];
        self.pos += 1;
        switch (c) {
            '(' => {
                if (std.mem.startsWith(u8, self.text[self.pos..], "?:")) {
                    self.pos += 2;
                } else if (std.mem.startsWith(u8, self.text[self.pos..], "?!")) {
                    // A look-around assertion: `(?=X)`, `(?!X)`, `(?<=X)`, `(?<!X)`.
                    self.pos += 2;
                    return self.lookaround(.lookahead, true);
                } else if (std.mem.startsWith(u8, self.text[self.pos..], "?<!")) {
                    self.pos += 3;
                    return self.lookaround(.lookbehind, true);
                } else if (std.mem.startsWith(u8, self.text[self.pos..], "?<=")) {
                    self.pos += 3;
                    return self.lookaround(.lookbehind, false);
                } else if (std.mem.startsWith(u8, self.text[self.pos..], "?=")) {
                    self.pos += 2;
                    return self.lookaround(.lookahead, false);
                }
                const f = try self.alternative();
                if (self.pos == self.text.len or self.text[self.pos] != ')') return error.UnsupportedPattern;
                self.pos += 1;
                return f;
            },
            '[' => {
                const index = try self.parseClass();
                return self.atom(.class, index);
            },
            '\\' => {
                if (self.pos == self.text.len) return error.UnsupportedPattern;
                const escaped = self.text[self.pos];
                self.pos += 1;
                return switch (escaped) {
                    'd' => self.atom(.digit, 0),
                    's' => self.atom(.space, 0),
                    'S' => self.atom(.not_space, 0),
                    '(', ')' => self.atom(.literal, escaped),
                    else => error.UnsupportedPattern,
                };
            },
            '.' => return self.atom(.dot, 0),
            '^' => return self.atom(.start, 0),
            '$' => return self.atom(.end, 0),
            '*', '+', '?', ')', '|', ']', '{', '}' => return error.UnsupportedPattern,
            else => {
                if (c >= 128) return error.UnsupportedPattern;
                return self.atom(.literal, c);
            },
        }
    }
    /// A look-around over a single character class, as Pi's status-code pattern uses.
    fn lookaround(self: *Parser, kind: Kind, negated: bool) ParseError!Fragment {
        if (self.pos == self.text.len or self.text[self.pos] != '[') return error.UnsupportedPattern;
        const index = try self.parseClass();
        if (self.pos == self.text.len or self.text[self.pos] != ')') return error.UnsupportedPattern;
        self.pos += 1;
        const state = try self.emit(.{ .kind = kind, .char = index, .negated = negated });
        var f = Fragment{ .start = state, .len = 1 };
        f.links[0] = .{ .index = state };
        return f;
    }
    /// `[...]`: literal characters, `a-z` ranges and the `\d` / `\s` shorthands.
    /// The '[' is already consumed by `term`.
    fn parseClass(self: *Parser) ParseError!u8 {
        var cls = Class{};
        if (self.pos < self.text.len and self.text[self.pos] == '^') {
            cls.negated = true;
            self.pos += 1;
        }
        while (true) {
            if (self.pos == self.text.len) return error.UnsupportedPattern;
            const c = self.text[self.pos];
            if (c == ']') {
                self.pos += 1;
                break;
            }
            var lo: u16 = undefined;
            var hi: u16 = undefined;
            if (c == '\\') {
                self.pos += 1;
                if (self.pos == self.text.len) return error.UnsupportedPattern;
                const escaped = self.text[self.pos];
                self.pos += 1;
                switch (escaped) {
                    'd' => {
                        lo = '0';
                        hi = '9';
                    },
                    's' => {
                        try cls.addRange(0x09, 0x0d);
                        try cls.addRange(0x20, 0x20);
                        try cls.addRange(0xa0, 0xa0);
                        try cls.addRange(0x1680, 0x1680);
                        try cls.addRange(0x2000, 0x200a);
                        try cls.addRange(0x2028, 0x2029);
                        try cls.addRange(0x202f, 0x202f);
                        try cls.addRange(0x205f, 0x205f);
                        try cls.addRange(0x3000, 0x3000);
                        try cls.addRange(0xfeff, 0xfeff);
                        continue;
                    },
                    // JS `\w` is `[A-Za-z0-9_]`.
                    'w' => {
                        try cls.addRange('0', '9');
                        try cls.addRange('A', 'Z');
                        try cls.addRange('a', 'z');
                        try cls.addRange('_', '_');
                        continue;
                    },
                    else => return error.UnsupportedPattern,
                }
            } else {
                self.pos += 1;
                lo = c;
                hi = c;
                if (self.pos + 1 < self.text.len and self.text[self.pos] == '-' and self.text[self.pos + 1] != ']') {
                    self.pos += 1;
                    hi = self.text[self.pos];
                    self.pos += 1;
                }
            }
            try cls.addRange(lo, hi);
        }
        return self.program.addClass(cls);
    }
    fn compile(self: *Parser) ParseError!Program {
        const f = try self.alternative();
        if (self.pos != self.text.len) return error.UnsupportedPattern;
        self.program.start = f.start;
        self.program.end = try self.emit(.{ .kind = .accept });
        self.patch(f, self.program.end);
        return self.program;
    }
};
fn compilePatterns(comptime patterns: []const []const u8) [patterns.len]Program {
    @setEvalBranchQuota(2_000_000);
    var out: [patterns.len]Program = undefined;
    for (patterns, 0..) |p, i| {
        var parser = Parser{ .text = p };
        out[i] = parser.compile() catch @compileError("unsupported or oversized Pi error pattern: " ++ p);
    }
    return out;
}
fn matchesAny(patterns: []const Program, text: []const u8) bool {
    for (patterns) |*p| if (p.matches(text)) return true;
    return false;
}
