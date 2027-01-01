//! Pi 1.4.0 provider HTTP error text, without HTTP, retry or output policy.
//! Sources: pi-ai utils/error-body.js:16-117, the provider modules'
//! catch blocks (`api/*.js`), and the SDK error classes those blocks read:
//! openai 7.19.0's `APIError`, @anthropic-ai/sdk 0.129.0's, @google/genai
//! 2.21.0's `ApiError` (the vendored code is in pi-coding-agent's
//! `dist/bundle/chunks/`). `formatStatus` is the openai-completions case; the
//! `format`/`Kind` pair below is every dialect pz speaks.
//!
//! Call only in Pi-profile mode. Read the decompressed body with a cap of
//! max_body_bytes + 1 and pass it here; overflow is ErrorBodyTooLarge, never
//! silently truncated. This 1 MiB bound deliberately differs from Pi's full
//! response.text(). JSON nesting over 128 is refused as ErrorBodyTooDeep.
//! Shared strict parsing also bounds nodes (65536) and work (64 MiB); resource
//! failures remain fatal LimitExceeded rather than invented assistant errors.
//! The result is owned by the supplied allocator. It is RAW classification
//! text: run retry/overflow classification on it before independently redacting
//! display/persistence output. This module never redacts or chooses retries.
//!
//! UTF-8 decoding follows Response.text() (replacement + leading BOM removal).
//! A 4000 UTF-16-unit cut through an astral character retains the lone unit in
//! WTF-8, preserving JavaScript's string result. Strict JSON parsing/stringify
//! and raw coercion use the same lossless value carrier as the SSE formatter.
//! Pi's raw-metadata String coercion can itself throw a TypeError. For the
//! JSON domain, an own noncallable toString causes PiRawMetadataTypeError with
//! the source message below. This is an error, not a successful assistant error
//! text: callers must preserve that failure disposition and must not retry it
//! as transport. The Pi-profile clients (`http_client.formatPiErrBody` and the
//! provider modules) choose the dialect and redact the credential they sent;
//! this module never redacts and never chooses a retry.
const std = @import("std");
const A = std.mem.Allocator;
const pj = @import("../pi_stream_json.zig");
/// Bounded serialization projection, allowing sixfold JSON escape expansion.
/// Parsing/retained argument carriers retain the stricter default 1 MiB cap.
pub const projection_limits: pj.Limits = .{
    .max_bytes = 6 * 1024 * 1024,
    .max_depth = 128,
    .max_work_bytes = 64 * 1024 * 1024,
};
pub const max_body_bytes: usize = 1024 * 1024;
pub const Phase = enum { request, stream };
pub const raw_metadata_type_error_message = "Cannot convert object to primitive value";

pub fn cancelText(phase: Phase) []const u8 {
    return switch (phase) {
        .request => "Request aborted",
        .stream => "Request was aborted",
    };
}

/// Null preserves the caller's fatal error path; cancellation is separate.
/// In particular OutOfMemory, malformed content, and generic request ReadFailed
/// must never be turned into a retryable transport failure.
pub fn transportText(err: anyerror, phase: Phase) ?[]const u8 {
    return switch (err) {
        error.ProviderRetryDelayExceeded => "Server retry delay exceeds retry.provider.maxRetryDelayMs.",
        // Without that number the idle limit cannot tell a slow upload from a
        // silent server (`net_connect.zig`).
        error.SendProgressUnknown => "The system does not tell how much of the request was sent. Set httpIdleTimeoutMs to 0 to send without the idle limit.",
        error.Timeout, error.ConnectionTimedOut => "Request timed out.",
        error.ConnectionRefused, error.ConnectionResetByPeer,
        error.ConnectionAborted, error.HostUnreachable,
        error.NetworkUnreachable, error.NetworkDown,
        error.HostLacksNetworkAddresses, error.UnknownHostName,
        error.NameServerFailure, error.TemporaryNameServerFailure, error.NoAddressReturned,
        // The connect deadline (`core/providers/net_connect.zig`): the TCP
        // handshake ran out of time, which is undici's ConnectTimeoutError —
        // a connection that did not happen, not a request that timed out.
        error.ConnectTimedOut,
        error.TlsInitializationFailed, error.TlsFailure,
        error.TlsConnectionTruncated, error.ConnectionClosed,
        error.HttpConnectionClosing, error.HttpRequestTruncated,
        // A socket layer that failed in a way it does not name is still a
        // connection that did not happen: the Windows poll bridge folds an
        // unmapped WSA code into `Unexpected` (`win_poll.mapWsaError`), and a
        // report that says only "Unexpected" tells the user nothing.
        error.Unexpected,
        => switch (phase) {
            .request => "Connection error.",
            .stream => "terminated",
        },
        error.ReadFailed => if (phase == .stream) "terminated" else null,
        else => null,
    };
}

pub fn formatStatus(allocator: A, status: u16, raw_body: []const u8) ![]u8 {
    // Every writer in this module is allocating; WriteFailed means OOM.
    return formatStatusInner(allocator, status, raw_body) catch |err| switch (err) {
        error.WriteFailed => error.OutOfMemory,
        else => err,
    };
}

/// The strict parse every dialect shares. Response.text replacement can expand
/// each invalid wire byte threefold, so the byte cap is the decoded one.
const parse_limits: pj.Limits = .{
    .max_bytes = 3 * max_body_bytes,
    .max_depth = 128,
    .max_work_bytes = 64 * 1024 * 1024,
};

/// The body as a JSON value, or null when the body is not JSON. Resource
/// failures (OOM, the node/work/depth limits) still propagate: they are not
/// "not JSON", and Pi never invents a body for them.
///
/// The value belongs to `a` for the rest of `a`'s life. Every caller here
/// parses into the arena it composed in, so the parsed arena's own deinit is
/// deliberately not run: it would release the storage the returned value
/// points at.
fn bodyJson(a: A, text: []const u8) !?pj.Value {
    const parsed = pj.parseStrict(a, text, parse_limits) catch |err| switch (err) {
        error.Syntax, error.UnexpectedEndOfInput => return null,
        else => return err,
    };
    return parsed.value;
}

fn formatStatusInner(allocator: A, status: u16, raw_body: []const u8) ![]u8 {
    if (raw_body.len > max_body_bytes) return error.ErrorBodyTooLarge;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = try decode(a, raw_body);
    try checkDepth(text);
    const composed = try composeOpenAi(a, status, text, null);
    return allocator.dupe(u8, try appendRawMetadata(a, composed));
}

/// What Pi's openai-completions catch composes from one SDK error: the display
/// text plus the parsed `error.error` object the OpenRouter `metadata.raw`
/// append reads (`pi-ai/dist/api/openai-completions.js:505-513`).
const OpenAiComposed = struct {
    text: []const u8,
    error_value: pj.Value = .null,
};

/// `formatProviderError(normalizeProviderError(error))` over an openai 7.19.0
/// `APIError`, with Pi's optional provider prefix
/// (`pi-ai/dist/utils/error-body.js:111-117`).
///
/// The SDK (`chunk-CF5GWZHW.js`, `APIError`) sets `this.error` to the body's
/// own `error` field and its message to `makeMessage(status, error.error,
/// errJSON ? undefined : errText)`. normalizeProviderError then probes
/// `status`/`error.error`, and formatProviderError shows the body when the
/// message does not already carry it:
///   * no prefix: `<status>: <body>`, else the SDK message;
///   * prefix:    `<prefix> (<status>): <body>`, else `<prefix> (<status>): <message>`.
fn composeOpenAi(a: A, status: u16, text: []const u8, prefix: ?[]const u8) !OpenAiComposed {
    var error_value: pj.Value = .null;
    var msg: []const u8 = "";
    if (try bodyJson(a, text)) |root| {
        if (nodeTruthy(root)) {
            error_value = if (root == .object) root.object.get("error") orelse .null else .null;
            if (nodeTruthy(error_value)) {
                const message: pj.Value = if (error_value == .object) error_value.object.get("message") orelse .null else .null;
                msg = if (nodeTruthy(message))
                    (if (message == .string) message.string else try pj.stringify(a, message, projection_limits))
                else
                    try pj.stringify(a, error_value, projection_limits);
            }
        } else {
            // SDK safeJSON() returns a falsy parsed value; client uses original text.
            msg = text;
        }
    } else {
        // SDK safeJSON() returns undefined for a body that is not JSON; the
        // client then passes the raw text as the message.
        msg = text;
    }
    const sdk_message = if (msg.len == 0)
        try std.fmt.allocPrint(a, "{d} status code (no body)", .{status})
    else
        try std.fmt.allocPrint(a, "{d} {s}", .{ status, msg });
    // `error.error` counts as the body only when it is a PLAIN non-empty
    // object; `error.message.includes(body)` is the double-print guard.
    const body: ?[]const u8 = if (error_value == .object and error_value.object.keys().len > 0)
        try pj.stringify(a, error_value, projection_limits)
    else
        null;
    const carries = body == null or try jsIncludes(a, sdk_message, body.?);
    if (prefix) |p| {
        const shown = if (carries) sdk_message else try truncate(a, body.?, 4000);
        return .{ .text = try std.fmt.allocPrint(a, "{s} ({d}): {s}", .{ p, status, shown }), .error_value = error_value };
    }
    var result = sdk_message;
    if (!carries) result = try std.fmt.allocPrint(a, "{d}: {s}", .{ status, try truncate(a, body.?, 4000) });
    return .{ .text = result, .error_value = error_value };
}

/// The OpenRouter raw-metadata append of Pi's openai-completions catch, run
/// only when the text does not already contain it.
fn appendRawMetadata(a: A, composed: OpenAiComposed) ![]const u8 {
    var result = composed.text;
    if (composed.error_value == .object) {
        const metadata = composed.error_value.object.get("metadata") orelse .null;
        const raw = if (metadata == .object) metadata.object.get("raw") orelse .null else .null;
        if (nodeTruthy(raw)) {
            const extra = try rawString(a, raw);
            if (!try jsIncludes(a, result, extra)) result = try std.fmt.allocPrint(a, "{s}\n{s}", .{ result, extra });
        }
    }
    return result;
}

// ── Pi 1.4.0: one composition per API dialect ─────────────────────────────

/// The HTTP-error text Pi 1.4.0 prints for an API dialect pz speaks.
///
/// Pi's providers do not share one formula. Each variant names the line that
/// decides the text, and the SDK that built the error object the line reads:
///
///   * `openai-completions`, `openai-responses`, `azure-openai-responses` and
///     `google-generative-ai` compose through `normalizeProviderError` +
///     `formatProviderError` (`pi-ai/dist/utils/error-body.js:16-117`) over the
///     provider SDK's error object;
///   * `anthropic-messages` prints the Anthropic SDK's `error.message` as is
///     (`pi-ai/dist/api/anthropic-messages.js:717`);
///   * `openai-codex-responses` prints the message of pi-ai's own plain
///     `Error` (`:350`, `parseErrorResponse`);
///   * `mistral-conversations` has its own `formatMistralError` (`:140-152`);
///   * `pi-messages` has its own `${status} ${statusText}: ...` line (`:41-47`);
///   * `bedrock-converse-stream` has `formatBedrockError` (`:274-290`).
///
/// The classifier dialects (`openai-decisions`, `llama-cpp-classify`,
/// `typesafe-system-one`, `cloudflare-workers-ai-system-one`) are not here:
/// pz has no transport for them, so there is no error text to match.
pub const Kind = enum {
    /// `formatProviderError(normalizeProviderError(error))` over openai's
    /// `APIError` (`pi-ai/dist/api/openai-completions.js:493-520`).
    openai_completions,
    /// The same error under `<provider> API error`, `OpenAI` for openai
    /// (`pi-ai/dist/api/openai-responses.js:182`).
    openai_responses,
    /// The same error under `Azure OpenAI API error`
    /// (`pi-ai/dist/api/azure-openai-responses.js:18`).
    azure_openai_responses,
    /// `error.message` alone; the Anthropic SDK puts the whole body there
    /// (`pi-ai/dist/api/anthropic-messages.js:710-717`).
    anthropic_messages,
    /// `formatProviderError(normalizeProviderError(error))` over
    /// `@google/genai`'s `ApiError` (`pi-ai/dist/api/google-generative-ai.js:229`).
    google_generative_ai,
    /// `formatProviderError(normalizeProviderError(error))` over pi-ai's own
    /// `Error` (`pi-ai/dist/api/openai-codex-responses.js:350`).
    openai_codex_responses,
    /// `formatMistralError` (`pi-ai/dist/api/mistral-conversations.js:140-152`).
    mistral_conversations,
    /// Pi's own Pi-messages error line (`pi-ai/dist/api/pi-messages.js:41-47`).
    pi_messages,
    /// `formatBedrockError` (`pi-ai/dist/api/bedrock-converse-stream.js:274-290`).
    bedrock_converse_stream,
};

/// The facts one non-2xx response gives a dialect's composition.
pub const Options = struct {
    status: u16,
    /// `response.statusText`: the reason phrase the status line carried.
    status_text: []const u8 = "",
    /// The decompressed response body.
    body: []const u8 = "",
    /// `content-type` includes `application/json` — the @google/genai client's
    /// own test before it parses (`chunk-A45IWOC6.js` `throwErrorIfNotOK`).
    /// Only `google_generative_ai` reads it.
    json_content_type: bool = true,
    /// `model.provider`, for the `<provider> API error` prefix.
    provider: []const u8 = "openai",
    /// `Date.now()`, for codex's `resets_at` minute count.
    now_ms: i64 = 0,
    /// The AWS SDK exception name (`error.name`) of a Bedrock failure.
    bedrock_name: []const u8 = "",
    /// The message of the error pz caught (Bedrock's SDK text).
    message: []const u8 = "",
};

/// Pi's display text for one provider HTTP error. Owned by `allocator`, and RAW:
/// callers redact the credential they sent before showing it (PROV-3).
pub fn format(allocator: A, kind: Kind, opts: Options) ![]u8 {
    return formatInner(allocator, kind, opts) catch |err| switch (err) {
        error.WriteFailed => error.OutOfMemory,
        else => err,
    };
}

fn formatInner(allocator: A, kind: Kind, opts: Options) ![]u8 {
    if (opts.body.len > max_body_bytes) return error.ErrorBodyTooLarge;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = try decode(a, opts.body);
    try checkDepth(text);
    const text_out = switch (kind) {
        .openai_completions => try appendRawMetadata(a, try composeOpenAi(a, opts.status, text, null)),
        .openai_responses => blk: {
            const name = if (std.mem.eql(u8, opts.provider, "openai")) "OpenAI" else opts.provider;
            const prefix = try std.fmt.allocPrint(a, "{s} API error", .{name});
            break :blk (try composeOpenAi(a, opts.status, text, prefix)).text;
        },
        .azure_openai_responses => (try composeOpenAi(a, opts.status, text, "Azure OpenAI API error")).text,
        .anthropic_messages => try composeAnthropic(a, opts.status, text),
        .google_generative_ai => try composeGoogle(a, opts.status, opts.status_text, text, opts.json_content_type),
        .openai_codex_responses => try composeCodex(a, opts.status, opts.status_text, text, opts.now_ms),
        .mistral_conversations => try composeMistral(a, opts.status, opts.status_text, text),
        .pi_messages => try composePiMessages(a, opts.status, opts.status_text, text),
        .bedrock_converse_stream => try composeBedrock(a, opts.status, opts.message, text, opts.bedrock_name),
    };
    return allocator.dupe(u8, text_out);
}

/// `makeMessage(status, error, message)` of the Anthropic and openai SDKs:
/// `${status} ${msg}`, where `msg` is the error object's own message, else its
/// JSON, else the raw body the client passed as the `message` argument — and
/// `<status> status code (no body)` when there is no msg at all.
fn makeMessage(a: A, status: u16, error_value: ?pj.Value, message_param: []const u8) ![]const u8 {
    var msg: []const u8 = message_param;
    if (error_value) |value| {
        if (nodeTruthy(value)) {
            const message: pj.Value = if (value == .object) value.object.get("message") orelse .null else .null;
            msg = if (nodeTruthy(message))
                (if (message == .string) message.string else try pj.stringify(a, message, projection_limits))
            else
                try pj.stringify(a, value, projection_limits);
        }
    }
    if (msg.len == 0) return std.fmt.allocPrint(a, "{d} status code (no body)", .{status});
    return std.fmt.allocPrint(a, "{d} {s}", .{ status, msg });
}

/// The Anthropic SDK's `APIError.generate` keeps the WHOLE parsed body on
/// `this.error` (`chunk-7CBJINYJ.js`, `let error=errorResponse`), so its
/// message is `${status} ${JSON.stringify(body)}` for the ordinary
/// `{"type":"error","error":{...}}` response. Pi prints that message unchanged
/// (`pi-ai/dist/api/anthropic-messages.js:717`).
fn composeAnthropic(a: A, status: u16, text: []const u8) ![]const u8 {
    if (try bodyJson(a, text)) |root| return makeMessage(a, status, root, text);
    // Not JSON (or a falsy parse): the client passed the raw text as `message`.
    return makeMessage(a, status, null, text);
}

/// `@google/genai` 2.21.0's `throwErrorIfNotOK`: a JSON error is
/// `JSON.stringify(body)`; anything else is wrapped as
/// `{"error":{"message":<text>,"code":<status>,"status":<statusText>}}` and
/// stringified. Either way the ApiError message carries the body, so Pi's
/// `formatProviderError` returns it verbatim — with no status prefix.
fn composeGoogle(a: A, status: u16, status_text: []const u8, text: []const u8, json_content_type: bool) ![]const u8 {
    if (json_content_type) {
        if (try bodyJson(a, text)) |root| {
            return pj.stringify(a, root, projection_limits);
        }
        // Pi's client lets the `response.json()` SyntaxError escape, whose
        // message is V8's JSON.parse text; pz does not reproduce V8 error
        // strings. A body that will not parse is not a JSON body, so it
        // takes the wrapper below.
    }
    const message = try pj.stringify(a, .{ .string = text }, projection_limits);
    const reason = try pj.stringify(a, .{ .string = status_text }, projection_limits);
    return std.fmt.allocPrint(a, "{{\"error\":{{\"message\":{s},\"code\":{d},\"status\":{s}}}}}", .{ message, status, reason });
}

/// Pi's codex `parseErrorResponse` (`openai-codex-responses.js:1247`): the raw
/// body, else the status text, else `Request failed`; `error.error.message`
/// replaces it; a usage-limit code or a 429 replaces it with the ChatGPT
/// usage-limit line. The thrown `Error` carries only that message, so Pi's
/// normalize/format pair returns it unchanged.
fn composeCodex(a: A, status: u16, status_text: []const u8, text: []const u8, now_ms: i64) ![]const u8 {
    var message: []const u8 = if (text.len > 0) text else if (status_text.len > 0) status_text else "Request failed";
    var friendly: ?[]const u8 = null;
    if (try bodyJson(a, text)) |root| {
        const err_value: pj.Value = if (root == .object) root.object.get("error") orelse .null else .null;
        if (nodeTruthy(err_value)) {
            // `const code = err.code || err.type || ""`.
            const code = jsString(err_value, "code") orelse jsString(err_value, "type") orelse "";
            if (usageLimitCode(code) or status == 429) {
                const plan = if (jsString(err_value, "plan_type")) |p|
                    try std.fmt.allocPrint(a, " ({s} plan)", .{try asciiLower(a, p)})
                else
                    "";
                const when = if (jsNumber(err_value, "resets_at")) |resets| blk: {
                    const minutes_f = @round((resets * 1000.0 - @as(f64, @floatFromInt(now_ms))) / 60000.0);
                    const clamped = std.math.clamp(minutes_f, 0, 1_000_000_000);
                    break :blk try std.fmt.allocPrint(a, " Try again in ~{d} min.", .{@as(i64, @intFromFloat(clamped))});
                } else "";
                friendly = try std.fmt.allocPrint(a, "You have hit your ChatGPT usage limit{s}.{s}", .{ plan, when });
            }
            // `message = err.message || friendlyMessage || message`.
            if (jsString(err_value, "message")) |m| {
                if (m.len > 0) message = m else if (friendly) |f| message = f;
            } else if (friendly) |f| message = f;
        }
    }
    return friendly orelse message;
}

/// `formatMistralError` (`pi-ai/dist/api/mistral-conversations.js:140-152`):
/// the raw body, truncated to 4000 chars, under `Mistral API error (<status>)`;
/// with no body, the SDK's own message (`statusText`, else
/// `Request failed with status <status>`).
fn composeMistral(a: A, status: u16, status_text: []const u8, text: []const u8) ![]const u8 {
    const trimmed = jsTrim(text);
    if (trimmed.len > 0) return std.fmt.allocPrint(a, "Mistral API error ({d}): {s}", .{ status, try truncate(a, trimmed, 4000) });
    const message = if (status_text.len > 0) status_text else try std.fmt.allocPrint(a, "Request failed with status {d}", .{status});
    return std.fmt.allocPrint(a, "Mistral API error ({d}): {s}", .{ status, message });
}

/// Pi's Pi-messages line: `${status} ${statusText}: ${error.error.message,
/// else the raw body}${code ? " (code)" : ""}` (`pi-ai/dist/api/pi-messages.js:41-47`).
fn composePiMessages(a: A, status: u16, status_text: []const u8, text: []const u8) ![]const u8 {
    var error_value: pj.Value = .null;
    if (try bodyJson(a, text)) |root| {
        // `parsePiMessagesErrorBody`: only a body whose `error` is a non-null,
        // non-array object counts.
        if (root == .object) {
            if (root.object.get("error")) |e| if (e == .object) {
                error_value = e;
            };
        }
    }
    const message: ?[]const u8 = if (error_value != .null) jsString(error_value, "message") else null;
    const code: ?[]const u8 = if (error_value != .null) jsString(error_value, "code") else null;
    const code_suffix = if (code) |c| try std.fmt.allocPrint(a, " ({s})", .{c}) else "";
    return std.fmt.allocPrint(a, "{d} {s}: {s}{s}", .{ status, status_text, message orelse text, code_suffix });
}

/// `formatBedrockError` (`pi-ai/dist/api/bedrock-converse-stream.js:274-290`):
/// the raw `$response.body` under `<status>: ` when the SDK message does not
/// already carry it, the exception name's human prefix, and the data-retention
/// hint. pz has no Bedrock transport yet; the composition is pinned here.
fn composeBedrock(a: A, status: u16, message: []const u8, text: []const u8, name: []const u8) ![]const u8 {
    const trimmed = jsTrim(text);
    const body: ?[]const u8 = if (trimmed.len == 0) null else try truncate(a, trimmed, 4000);
    const carries = body == null or try jsIncludes(a, message, body.?);
    const core = if (!carries)
        try std.fmt.allocPrint(a, "{d}: {s}", .{ status, body.? })
    else
        message;
    const hint = if (indexOfIgnoreCase(core, "data retention mode") != null)
        " See https://docs.aws.amazon.com/bedrock/latest/userguide/data-retention.html for supported data retention modes."
    else
        "";
    const prefix = bedrockPrefix(name) orelse name;
    if (std.mem.endsWith(u8, name, "Exception")) return std.fmt.allocPrint(a, "{s}: {s}{s}", .{ prefix, core, hint });
    return std.fmt.allocPrint(a, "{s}{s}", .{ core, hint });
}

/// The exception names Pi renames (`BEDROCK_ERROR_PREFIXES`).
fn bedrockPrefix(name: []const u8) ?[]const u8 {
    const table = [_]struct { []const u8, []const u8 }{
        .{ "InternalServerException", "Internal server error" },
        .{ "ModelStreamErrorException", "Model stream error" },
        .{ "ValidationException", "Validation error" },
        .{ "ThrottlingException", "Throttling error" },
        .{ "ServiceUnavailableException", "Service unavailable" },
    };
    for (table) |row| if (std.mem.eql(u8, row[0], name)) return row[1];
    return null;
}

/// `err.code || err.type` matched against
/// `/usage_limit_reached|usage_not_included|rate_limit_exceeded/i`.
fn usageLimitCode(code: []const u8) bool {
    for ([_][]const u8{ "usage_limit_reached", "usage_not_included", "rate_limit_exceeded" }) |needle| {
        if (indexOfIgnoreCase(code, needle) != null) return true;
    }
    return false;
}

/// ASCII case-insensitive `String.includes` for the fixed needles above.
fn indexOfIgnoreCase(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0) return 0;
    if (haystack.len < needle.len) return null;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i..][0..needle.len], needle)) return i;
    }
    return null;
}

/// `err[key]` when it is a string, the way `err.code || err.type` reads it.
fn jsString(value: pj.Value, key: []const u8) ?[]const u8 {
    if (value != .object) return null;
    const field = value.object.get(key) orelse return null;
    return if (field == .string) field.string else null;
}

/// `err[key]` when it is a number.
fn jsNumber(value: pj.Value, key: []const u8) ?f64 {
    if (value != .object) return null;
    const field = value.object.get(key) orelse return null;
    return if (field == .number) field.number else null;
}

/// `String.prototype.toLowerCase` for the ASCII `plan_type` values Bedrock and
/// the ChatGPT backend send.
fn asciiLower(a: A, text: []const u8) ![]const u8 {
    const out = try a.dupe(u8, text);
    for (out) |*c| c.* = std.ascii.toLower(c.*);
    return out;
}

/// `String.prototype.trim`: ECMAScript WhiteSpace and LineTerminator only.
fn jsTrim(text: []const u8) []const u8 {
    var start: usize = 0;
    var end: usize = text.len;
    while (start < end) {
        const len = std.unicode.utf8ByteSequenceLength(text[start]) catch break;
        if (start + len > end) break;
        const cp = std.unicode.utf8Decode(text[start..][0..len]) catch break;
        if (!jsSpace(cp)) break;
        start += len;
    }
    while (end > start) {
        var back: usize = 1;
        while (back < 4 and end - back > start and (text[end - back] & 0xc0) == 0x80) back += 1;
        const len = std.unicode.utf8ByteSequenceLength(text[end - back]) catch break;
        if (end - back + len != end) break;
        const cp = std.unicode.utf8Decode(text[end - back ..][0..len]) catch break;
        if (!jsSpace(cp)) break;
        end -= len;
    }
    return text[start..end];
}

fn jsSpace(cp: u21) bool {
    return switch (cp) {
        9...13, 32, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000, 0xfeff => true,
        else => false,
    };
}

fn checkDepth(text: []const u8) !void {
    var depth: usize = 0;
    var quoted = false;
    var escaped = false;
    for (text) |c| {
        if (quoted) {
            if (escaped) escaped = false else if (c == '\\') escaped = true else if (c == '"') quoted = false;
        } else switch (c) {
            '"' => quoted = true,
            '[', '{' => {
                depth += 1;
                if (depth > 128) return error.ErrorBodyTooDeep;
            },
            ']', '}' => depth -|= 1,
            else => {},
        }
    }
}

fn decode(a: A, raw: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var i: usize = if (std.mem.startsWith(u8, raw, "\xef\xbb\xbf")) 3 else 0;
    while (i < raw.len) {
        const b = raw[i];
        if (b < 0x80) {
            try out.writer.writeByte(b);
            i += 1;
            continue;
        }
        const n: usize = if (b >= 0xc2 and b <= 0xdf) 2 else if (b >= 0xe0 and b <= 0xef) 3 else if (b >= 0xf0 and b <= 0xf4) 4 else 0;
        var used: usize = 1;
        if (n > 0) while (used < n and i + used < raw.len) {
            const c = raw[i + used];
            const lo: u8 = if (used == 1 and b == 0xe0) 0xa0 else if (used == 1 and b == 0xf0) 0x90 else 0x80;
            const hi: u8 = if (used == 1 and b == 0xed) 0x9f else if (used == 1 and b == 0xf4) 0x8f else 0xbf;
            if (c < lo or c > hi) break;
            used += 1;
        };
        if (n > 0 and used == n) try out.writer.writeAll(raw[i..][0..n]) else try out.writer.writeAll("�");
        i += used;
    }
    return out.toOwnedSlice();
}

fn truncate(a: A, text: []const u8, limit: usize) ![]const u8 {
    const units = try std.unicode.wtf8ToWtf16LeAlloc(a, text);
    if (units.len <= limit) return text;
    const prefix = try std.unicode.wtf16LeToWtf8Alloc(a, units[0..limit]);
    return std.fmt.allocPrint(a, "{s}... [truncated {d} chars]", .{ prefix, units.len - limit });
}

// String.includes compares UTF-16 code units, including either half of an
// astral scalar. A byte hit is also a unit hit for validated WTF-8. On a miss,
// decode losslessly: canonical UTF-8 and lone-surrogate WTF-8 can still match
// in the UTF-16 domain. Callers bound/validate their text before this helper;
// temporary storage is linear in those bounded byte lengths. OOM propagates.
fn jsIncludes(a: A, text: []const u8, needle: []const u8) !bool {
    if (std.mem.indexOf(u8, text, needle) != null) return true;
    const haystack = try std.unicode.wtf8ToWtf16LeAlloc(a, text);
    defer a.free(haystack);
    const target = try std.unicode.wtf8ToWtf16LeAlloc(a, needle);
    defer a.free(target);
    return std.mem.indexOf(u16, haystack, target) != null;
}

fn rawString(a: A, value: pj.Value) anyerror![]const u8 {
    return switch (value) {
        .null => "null",
        .bool => if (value.bool) "true" else "false",
        .number => try jsNumberString(a, value.number),
        .string => value.string,
        .object => |object| blk: {
            // JSON.parse creates ordinary objects. An own toString can only
            // be noncallable JSON data; inherited valueOf returns this object.
            // Exhausting both methods throws the pinned TypeError.
            if (object.get("toString") != null) return error.PiRawMetadataTypeError;
            break :blk "[object Object]";
        },
        .array => |array| blk: {
            var out: std.Io.Writer.Allocating = .init(a);
            defer out.deinit();
            for (array, 0..) |v, i| {
                if (i != 0) try out.writer.writeByte(',');
                if (v != .null) try out.writer.writeAll(try rawString(a, v));
            }
            break :blk try out.toOwnedSlice();
        },
    };
}

fn nodeTruthy(value: pj.Value) bool {
    return switch (value) {
        .null => false,
        .bool => value.bool,
        .number => value.number != 0 and !std.math.isNan(value.number),
        .string => value.string.len > 0,
        .array, .object => true,
    };
}

/// SSE error value from strict outer JSON. Result belongs to allocator; no
/// retained storage borrows value. Bound and validate even direct callers.
/// Fatal OOM/encoding/resource/TypeError disposition must propagate to caller.
pub fn formatStreamError(allocator: A, value: pj.Value) ![]u8 {
    return formatStreamErrorInner(allocator, value) catch |err| switch (err) {
        error.WriteFailed => error.OutOfMemory,
        else => err,
    };
}

fn formatStreamErrorInner(allocator: A, value: pj.Value) ![]u8 {
    var owned = try pj.clone(allocator, value, .{});
    defer owned.deinit();
    const e = owned.value;
    const a = owned.arena.allocator();
    const message = if (e == .object) e.object.get("message") else null;
    const has_message = message != null and nodeTruthy(message.?);
    const chosen = if (has_message) message.? else e;
    var text = if (has_message and chosen == .string)
        chosen.string
    else
        try pj.stringify(a, chosen, projection_limits);
    if (e == .object) {
        if (e.object.get("metadata")) |metadata| if (metadata == .object) {
            if (metadata.object.get("raw")) |raw| if (nodeTruthy(raw)) {
                const extra = try rawString(a, raw);
                if (!try jsIncludes(a, text, extra))
                    text = try std.fmt.allocPrint(a, "{s}\n{s}", .{ text, extra });
            };
        };
    }
    return allocator.dupe(u8, text);
}

/// Raw metadata uses ECMAScript String(), not JSON.stringify(). Finite
/// numbers share decimal formatting, but nonfinite values have distinct text.
fn jsNumberString(a: A, n: f64) ![]const u8 {
    if (std.math.isNan(n)) return "NaN";
    if (std.math.isInf(n)) return if (n < 0) "-Infinity" else "Infinity";
    return pj.stringify(a, .{ .number = n }, projection_limits);
}
