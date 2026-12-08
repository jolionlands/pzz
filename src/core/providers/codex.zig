//! Pi 1.4.0 `pi-ai/dist/api/openai-codex-responses.js`: the ChatGPT/Codex
//! subscription dialect (`openai-codex-responses`).
//!
//! This module owns the request the Codex backend receives and the decoding of
//! the SSE stream it answers with:
//!
//!   * `buildBody` — pi's `buildRequestBody`, byte for byte: `model`, `store`,
//!     `stream`, `instructions` (the leading system message), `input`, `text`,
//!     `include`, `prompt_cache_key`, `tool_choice`, `parallel_tool_calls`, then
//!     the optional `temperature`, `service_tier`, `tools` and `reasoning`.
//!   * `resolveUrl` / `resolveWebSocketUrl` — pi's `resolveCodexUrl` and
//!     `resolveCodexWebSocketUrl`; the SSE endpoint is
//!     `<base>/codex/responses`.
//!   * `sseHeaders` / `webSocketHeaders` — pi's `buildSSEHeaders` and
//!     `buildWebSocketHeaders`: `Authorization: Bearer <token>`,
//!     `chatgpt-account-id` from the token's JWT claim, `OpenAI-Beta`,
//!     `session-id` and `x-client-request-id`.
//!   * `accountId` — pi's `extractAccountId`: the `chatgpt_account_id` of the
//!     `https://api.openai.com/auth` claim of the OAuth token.
//!   * `Stream` — the SSE decoder (`mapCodexEvents` + `processResponsesStream`):
//!     text and reasoning deltas stream out as they arrive, tool calls
//!     accumulate, and `response.done`/`response.completed`/`response.incomplete`
//!     terminate the turn.
//!   * `Client` — the transport: `POST <codex url>` over SSE, decoded by
//!     `Stream`.
//!
//! ## Transport
//!
//! Pi prefers a WebSocket transport for this dialect (`responses_websockets=2026-02-06`)
//! and falls back to SSE when the socket fails before the message stream starts,
//! when the session already fell back, or when `transport: "sse"` is set. pz
//! implements the SSE path only: there is no WebSocket client in `src/`, so this
//! module always sends the SSE request. See `transport_note` below for the exact
//! list of what the WebSocket path would still need.
//!
//! ## Deliberately absent
//!
//!   * The WebSocket transport, its session cache and its fallback bookkeeping.
//!   * zstd request compression (`Content-Encoding: zstd`). The backend accepts
//!     the uncompressed JSON too — pi itself falls back to it whenever the
//!     runtime has no `zstdCompressSync` (browser/Vite builds).
//!   * `supportsAdditionalTools` / `supportsToolSearch` mid-conversation tool
//!     changes, `configuration_update` items and `defer_loading` (P-20's compat
//!     work; codex states carry none of those flags).
//!   * Grammar (constrained-sampling) tools and Custom tool calls.
//!   * Service-tier cost multipliers and `end_turn` propagation.
//!
//! Everything returned by `buildBody`, `resolveUrl`, `accountId`, `sseHeaders`
//! and `webSocketHeaders` is allocated with the passed allocator; the slices
//! inside `Spec` are borrowed and must outlive the call. A `Decoder`'s event
//! slices stay valid until its next payload, which is the contract the shared
//! SSE stream's events already have.

const std = @import("std");
const providers = @import("api.zig");
const models_json = @import("models_json.zig");
const pi_wire = @import("pi_wire.zig");
const cs = @import("constrained_sampling.zig");
/// pi-ai 1.4.0 `utils/identity.js`: the `User-Agent` and attribution headers.
const identity = @import("identity.zig");
const pi_args = @import("../tools/pi_args.zig");
const text = @import("text.zig");
const transcript = @import("transcript.zig");
const hc = @import("http_client.zig");
const auth_mod = @import("auth.zig");
const pi_http_error = @import("pi_http_error.zig");
const pj = @import("../pi_stream_json.zig");
const iog = @import("iog");

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

// ── Configuration (pi's constants) ─────────────────────────────────────

/// `DEFAULT_CODEX_BASE_URL`.
pub const default_base_url = "https://chatgpt.com/backend-api";
/// The instructions a Codex request carries when the transcript has no system
/// message (`instructions || "You are a helpful assistant."`).
pub const instructions_fallback = "You are a helpful assistant.";
/// `JWT_CLAIM_PATH`: where the account id lives inside the OAuth token.
pub const account_claim_path = "https://api.openai.com/auth";
/// `OPENAI_PROMPT_CACHE_KEY_MAX_LENGTH`.
pub const prompt_cache_key_max = 64;
/// `OpenAI-Beta` on the SSE request.
pub const openai_beta_sse = "responses=experimental";
/// `OPENAI_BETA_RESPONSES_WEBSOCKETS` on the WebSocket request.
pub const openai_beta_websocket = "responses_websockets=2026-02-06";
/// `originator`: Codex expects one on every request; it is not attribution.
pub const originator = "pi";
/// The one include the dialect asks for.
pub const include_encrypted_reasoning = "reasoning.encrypted_content";
/// pi `text.verbosity` default.
pub const default_verbosity = "low";
/// pi `reasoning.summary` default when an effort is given.
pub const default_reasoning_summary = "auto";
/// The tool-call providers whose ids carry `call_id|item_id`.
pub const tool_call_providers = [_][]const u8{ "openai", "openai-codex", "opencode" };

/// The exact delta between pz and pi on this dialect, for a report or a log.
pub const transport_note =
    "pz speaks the SSE transport of openai-codex-responses. The WebSocket transport " ++
    "pi prefers (responses_websockets=2026-02-06, a reused per-session socket, " ++
    "delta continuation with previous_response_id, and the connection-limit and " ++
    "previous-response-not-found retries) is not implemented: pz has no WebSocket " ++
    "client. SSE is the transport pi itself falls back to.";

// ── URLs ───────────────────────────────────────────────────────────────

/// pi `resolveCodexUrl`: the SSE endpoint of a base URL.
///
/// A base that already ends in `/codex/responses` is used as it is, one that
/// ends in `/codex` gains `/responses`, and anything else gains
/// `/codex/responses`. Trailing slashes are dropped first, and an empty base
/// means `default_base_url`.
pub fn resolveUrl(a: Allocator, base_url: []const u8) Allocator.Error![]u8 {
    var raw = base_url;
    if (std.mem.trim(u8, raw, " \t\r\n").len == 0) raw = default_base_url;
    var end = raw.len;
    while (end > 0 and raw[end - 1] == '/') end -= 1;
    const normalized = raw[0..end];
    if (std.mem.endsWith(u8, normalized, "/codex/responses")) return a.dupe(u8, normalized);
    if (std.mem.endsWith(u8, normalized, "/codex")) return std.mem.concat(a, u8, &.{ normalized, "/responses" });
    return std.mem.concat(a, u8, &.{ normalized, "/codex/responses" });
}

/// pi `resolveCodexWebSocketUrl`: the same URL with `https` → `wss`, `http` → `ws`.
pub fn resolveWebSocketUrl(a: Allocator, base_url: []const u8) Allocator.Error![]u8 {
    const url = try resolveUrl(a, base_url);
    defer a.free(url);
    if (std.mem.startsWith(u8, url, "https://")) {
        return std.mem.concat(a, u8, &.{ "wss://", url["https://".len..] });
    }
    if (std.mem.startsWith(u8, url, "http://")) {
        return std.mem.concat(a, u8, &.{ "ws://", url["http://".len..] });
    }
    return a.dupe(u8, url);
}

/// A resolved endpoint split into the pieces a request target needs.
pub const Target = struct {
    scheme: []const u8,
    host: []const u8,
    port: ?u16,
    path: []const u8,

    /// `scheme://host[:port]path`, allocated with `a`.
    pub fn urlAlloc(self: Target, a: Allocator) Allocator.Error![]u8 {
        if (self.port) |port| {
            return std.fmt.allocPrint(a, "{s}://{s}:{d}{s}", .{ self.scheme, self.host, port, self.path });
        }
        return std.fmt.allocPrint(a, "{s}://{s}{s}", .{ self.scheme, self.host, self.path });
    }
};

/// Split a resolved Codex URL. `scheme`, `host` and `path` borrow `url`.
pub fn splitUrl(url: []const u8) error{InvalidUrl}!Target {
    var out: Target = .{ .scheme = "https", .host = "", .port = null, .path = "" };
    var rest = url;
    if (std.mem.indexOf(u8, rest, "://")) |at| {
        out.scheme = rest[0..at];
        rest = rest[at + 3 ..];
    }
    var authority = rest;
    if (std.mem.indexOfScalar(u8, rest, '/')) |at| {
        authority = rest[0..at];
        out.path = rest[at..];
    }
    if (std.mem.lastIndexOfScalar(u8, authority, '@')) |at| authority = authority[at + 1 ..];
    out.host = authority;
    if (std.mem.lastIndexOfScalar(u8, authority, ':')) |colon| {
        if (std.mem.indexOfScalar(u8, authority, ']') == null or colon > std.mem.indexOfScalar(u8, authority, ']').?) {
            const digits = authority[colon + 1 ..];
            if (digits.len > 0 and digits.len <= 5) {
                var port: u16 = 0;
                var ok = true;
                for (digits) |c| {
                    if (!std.ascii.isDigit(c)) {
                        ok = false;
                        break;
                    }
                    port = port * 10 + (c - '0');
                }
                if (ok and port != 0) {
                    out.port = port;
                    out.host = authority[0..colon];
                }
            }
        }
    }
    if (out.host.len == 0) return error.InvalidUrl;
    if (!std.ascii.eqlIgnoreCase(out.scheme, "http") and !std.ascii.eqlIgnoreCase(out.scheme, "https")) {
        return error.InvalidUrl;
    }
    return out;
}

// ── The prompt cache key ───────────────────────────────────────────────

/// pi `clampOpenAIPromptCacheKey`: the first 64 **code points** of the session
/// id. A byte-based cut would land inside a multi-byte character.
pub fn promptCacheKey(key: []const u8) []const u8 {
    var count: usize = 0;
    var i: usize = 0;
    while (i < key.len) {
        if (count == prompt_cache_key_max) return key[0..i];
        const len = std.unicode.utf8ByteSequenceLength(key[i]) catch 1;
        i += @min(len, key.len - i);
        count += 1;
    }
    return key;
}

// ── The account id ─────────────────────────────────────────────────────

/// pi `extractAccountId`: the `chatgpt_account_id` of the token's
/// `https://api.openai.com/auth` claim.
///
/// A token that is not a three-part JWT carries no account id, which is an
/// error: pi refuses the request rather than calling without the header.
pub fn accountId(a: Allocator, token: []const u8) ![]u8 {
    var parts = std.mem.splitScalar(u8, token, '.');
    _ = parts.next() orelse return error.FailedAccountId;
    const payload = parts.next() orelse return error.FailedAccountId;
    _ = parts.next() orelse return error.FailedAccountId;
    if (parts.next() != null) return error.FailedAccountId;

    // JWT segments are base64url; a padded tail is not part of the encoding.
    var padded = payload;
    while (padded.len > 0 and padded[padded.len - 1] == '=') padded = padded[0 .. padded.len - 1];
    const decoded_len = std.base64.url_safe_no_pad.Decoder.calcSizeForSlice(padded) catch return error.FailedAccountId;
    const decoded = a.alloc(u8, decoded_len) catch return error.OutOfMemory;
    defer a.free(decoded);
    std.base64.url_safe_no_pad.Decoder.decode(decoded, padded) catch return error.FailedAccountId;

    const parsed = std.json.parseFromSlice(std.json.Value, a, decoded, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.FailedAccountId,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return error.FailedAccountId;
    const claim = parsed.value.object.get(account_claim_path) orelse return error.FailedAccountId;
    if (claim != .object) return error.FailedAccountId;
    const id = claim.object.get("chatgpt_account_id") orelse return error.FailedAccountId;
    if (id != .string or id.string.len == 0) return error.FailedAccountId;
    return a.dupe(u8, id.string);
}

// ── Headers ────────────────────────────────────────────────────────────

pub const Header = struct {
    name: []const u8,
    value: []const u8,
};

pub const HeaderOptions = struct {
    /// The token that goes into `Authorization: Bearer <token>`.
    token: []const u8,
    /// The `chatgpt-account-id` value; `accountId` derives it from `token`.
    account: []const u8,
    /// `session-id` and `x-client-request-id`; absent when null.
    session_id: ?[]const u8 = null,
    /// The model's declared headers, applied before the caller's.
    model_headers: []const Header = &.{},
    /// The caller's headers, applied last. A null value deletes the header.
    headers: []const Header = &.{},
    /// pi-ai `identity` (`utils/identity.js`). pi builds
    /// `{ originator: "pi", ...getIdentityHeaders(model, identity) }`, so these
    /// come second and every other source still wins. Null sends none.
    identity: ?identity.Identity = null,
    /// The request target the attribution rules match.
    target: identity.Target = .{},
};

/// pi `buildSSEHeaders`.
///
/// The order is pz's own (pi builds a `Headers` object, which has no order):
/// the defaults, the model's headers, the caller's, then the credentials and the
/// framing headers `buildBaseCodexHeaders` sets. A name deleted by the caller
/// (`value == null` in pi) arrives here with an empty value and is dropped.
pub fn sseHeaders(a: Allocator, o: HeaderOptions) Allocator.Error![]Header {
    var list: std.ArrayList(Header) = .empty;
    try list.append(a, .{ .name = "originator", .value = originator });
    try applyIdentity(a, &list, o.identity, o.target);
    try applyHeaders(a, &list, o.model_headers, false);
    try applyHeaders(a, &list, o.headers, true);
    try put(a, &list, .{ .name = "Authorization", .value = try std.fmt.allocPrint(a, "Bearer {s}", .{o.token}) });
    try put(a, &list, .{ .name = "chatgpt-account-id", .value = o.account });
    try put(a, &list, .{ .name = "OpenAI-Beta", .value = openai_beta_sse });
    try put(a, &list, .{ .name = "accept", .value = "text/event-stream" });
    try put(a, &list, .{ .name = "content-type", .value = "application/json" });
    if (o.session_id) |sid| {
        try put(a, &list, .{ .name = "session-id", .value = sid });
        try put(a, &list, .{ .name = "x-client-request-id", .value = sid });
    }
    return list.toOwnedSlice(a);
}

/// pi `buildWebSocketHeaders`: the SSE framing headers are dropped, the beta
/// names the WebSocket transport, and the request id takes the place of the
/// session id. Unused by `Client` (pz has no WebSocket transport) but kept so a
/// models.json `headers` block meant for it resolves the same way.
pub fn webSocketHeaders(a: Allocator, o: HeaderOptions) Allocator.Error![]Header {
    var list: std.ArrayList(Header) = .empty;
    try list.append(a, .{ .name = "originator", .value = originator });
    try applyIdentity(a, &list, o.identity, o.target);
    try applyHeaders(a, &list, o.model_headers, false);
    try applyHeaders(a, &list, o.headers, true);
    try put(a, &list, .{ .name = "Authorization", .value = try std.fmt.allocPrint(a, "Bearer {s}", .{o.token}) });
    try put(a, &list, .{ .name = "chatgpt-account-id", .value = o.account });
    try put(a, &list, .{ .name = "OpenAI-Beta", .value = openai_beta_websocket });
    const id = o.session_id orelse o.account;
    try put(a, &list, .{ .name = "x-client-request-id", .value = id });
    try put(a, &list, .{ .name = "session-id", .value = id });
    return list.toOwnedSlice(a);
}

/// pi `Headers.set` / `Headers.delete`: a matching name replaces in place, a
/// match with an empty value removes the header.
fn applyHeaders(a: Allocator, list: *std.ArrayList(Header), headers: []const Header, allow_delete: bool) Allocator.Error!void {
    for (headers) |h| {
        if (allow_delete and h.value.len == 0) {
            remove(list, h.name);
            continue;
        }
        try put(a, list, h);
    }
}

fn put(a: Allocator, list: *std.ArrayList(Header), h: Header) Allocator.Error!void {
    for (list.items) |*e| {
        if (std.ascii.eqlIgnoreCase(e.name, h.name)) {
            e.value = h.value;
            return;
        }
    }
    try list.append(a, h);
}

/// pi-ai `getIdentityHeaders` after pi's own `originator`, at the lowest
/// precedence: a name the list already has keeps its value.
fn applyIdentity(a: Allocator, list: *std.ArrayList(Header), ident: ?identity.Identity, target: identity.Target) Allocator.Error!void {
    const who = ident orelse return;
    const headers = try identity.getIdentityHeaders(a, target, who);
    for (headers) |h| try put(a, list, .{ .name = h.name, .value = h.value });
}

fn remove(list: *std.ArrayList(Header), name: []const u8) void {
    var i: usize = 0;
    while (i < list.items.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(list.items[i].name, name)) {
            _ = list.orderedRemove(i);
            return;
        }
    }
}

// ── The request ────────────────────────────────────────────────────────

/// The model settings the writer reads (pi's `model` fields plus the request
/// options that come from the model).
pub const Spec = struct {
    /// `model.id`.
    model: []const u8,
    /// `model.provider`, for the tool-call id rules.
    provider: []const u8 = "openai-codex",
    /// `model.api`.
    api: []const u8 = "openai-codex-responses",
    /// `model.reasoning`.
    reasoning: bool = false,
    /// `model.thinkingLevelMap`.
    thinking_level_map: ?models_json.ThinkingLevelMap = null,
    /// `compat.supportsMidConvoSystemMessages` (codex models: absent, so false).
    supports_mid_convo_system_messages: bool = false,
    /// `compat.supportsStrictMode` (pi: `?? true`).
    supports_strict_mode: bool = true,
    /// `model.contextWindow`, for pz's reply-length clamp.
    context_window: u64 = 0,
    /// `model.maxTokens`, for pz's reply-length clamp.
    max_tokens: u64 = 0,
    /// `options.textVerbosity`.
    text_verbosity: ?[]const u8 = null,
    /// `options.toolChoice`.
    tool_choice: ?[]const u8 = null,
    /// `options.serviceTier`.
    service_tier: ?[]const u8 = null,
    /// `options.reasoningSummary`.
    reasoning_summary: ?[]const u8 = null,
};

const level_names = [_][]const u8{ "off", "minimal", "low", "medium", "high", "xhigh", "max" };

/// pi `getSupportedThinkingLevels(model)`, over pz's `ThinkingLevelMap`.
fn levelSupported(spec: Spec, idx: usize) bool {
    if (!spec.reasoning) return idx == 0;
    const map = spec.thinking_level_map orelse return true;
    if (map.unsupported(level_names[idx])) return false;
    if (idx == 5 or idx == 6) return map.wire(level_names[idx]) != null;
    return true;
}

/// pi `clampThinkingLevel(model, level)`: the requested level, or the nearest
/// supported one above it, then below it, then the first supported one.
pub fn clampThinkingLevel(spec: Spec, level: []const u8) []const u8 {
    var want: usize = 0;
    for (level_names, 0..) |name, i| {
        if (std.mem.eql(u8, name, level)) want = i;
    }
    if (levelSupported(spec, want)) return level_names[want];
    var i = want;
    while (i < level_names.len) : (i += 1) {
        if (levelSupported(spec, i)) return level_names[i];
    }
    i = want;
    while (i > 0) {
        i -= 1;
        if (levelSupported(spec, i)) return level_names[i];
    }
    var k: usize = 0;
    while (k < level_names.len) : (k += 1) {
        if (levelSupported(spec, k)) return level_names[k];
    }
    return "off";
}

/// pi `map?.[level]`, as three states: unset, not supported (null), a string.
fn mappedLevel(map: ?models_json.ThinkingLevelMap, level: []const u8) union(enum) { unset, null_, str: []const u8 } {
    const m = map orelse return .unset;
    if (m.unsupported(level)) return .null_;
    if (m.wire(level)) |s| return .{ .str = s };
    return .unset;
}

/// The `reasoning` block pi's Codex writer emits, or null for none.
///
/// `options.reasoningEffort` is the clamped thinking level with `off` already
/// mapped away (`streamSimple`: `clamped === "off" ? undefined : clamped`), so a
/// request that asks for no thinking takes pi's `else` branch.
pub fn reasoningOf(spec: Spec, opts: providers.Opts) ?Reasoning {
    if (pi_wire.requestedLevel(opts)) |level| {
        const clamped = clampThinkingLevel(spec, level);
        const effort: ?[]const u8 = if (std.mem.eql(u8, clamped, "off"))
            switch (mappedLevel(spec.thinking_level_map, "off")) {
                .unset => "none",
                .null_ => null,
                .str => |s| s,
            }
        else switch (mappedLevel(spec.thinking_level_map, clamped)) {
            .str => |s| s,
            .unset, .null_ => clamped,
        };
        if (effort) |e| return .{ .effort = e, .summary = spec.reasoning_summary orelse default_reasoning_summary };
        return null;
    }
    // `else if (model.reasoning && model.thinkingLevelMap?.off !== null)`
    if (!spec.reasoning) return null;
    return switch (mappedLevel(spec.thinking_level_map, "off")) {
        .null_ => null,
        .unset => .{ .effort = "none", .summary = null },
        .str => |s| .{ .effort = s, .summary = null },
    };
}

pub const Reasoning = struct {
    effort: []const u8,
    /// Null when the block carries no `summary`: the `reasoningEffort === undefined`
    /// branch of pi's writer writes only the effort.
    summary: ?[]const u8 = null,
};

/// The Codex request body (pi `buildRequestBody`), byte for byte.
pub fn buildBody(a: Allocator, req: providers.Request, spec: Spec) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();

    const ctx = try transcript.resolveTranscript(ar, .{ .msgs = req.msgs }, spec.supports_mid_convo_system_messages);
    const initial = transcript.getInitialSystemMessage(ctx.msgs);
    const instructions: []const u8 = if (initial) |m| blk: {
        const t = try text.getSystemMessageText(ar, m);
        break :blk if (t.len > 0) t else instructions_fallback;
    } else instructions_fallback;
    const tools = try transcript.getCurrentTools(ar, ctx.msgs);

    var out: Writer.Allocating = .init(a);
    errdefer out.deinit();
    var w = &out.writer;

    try w.writeAll("{\"model\":");
    try writeJsonString(w, req.model);
    try w.writeAll(",\"store\":false,\"stream\":true,\"instructions\":");
    try writeJsonString(w, instructions);
    try w.writeAll(",\"input\":");
    try writeInput(ar, w, req, spec);
    try w.writeAll(",\"text\":{\"verbosity\":");
    try writeJsonString(w, spec.text_verbosity orelse default_verbosity);
    try w.writeAll("},\"include\":[\"");
    try w.writeAll(include_encrypted_reasoning);
    try w.writeAll("\"]");
    // `cacheSessionId`: null when the retention is "none", so the field is dropped.
    const cache_key: ?[]const u8 = if (req.cache_none) null else if (req.session_id) |sid| promptCacheKey(sid) else null;
    if (cache_key) |key| {
        try w.writeAll(",\"prompt_cache_key\":");
        try writeJsonString(w, key);
    }
    try w.writeAll(",\"tool_choice\":");
    try writeJsonString(w, spec.tool_choice orelse "auto");
    try w.writeAll(",\"parallel_tool_calls\":true");
    if (req.opts.temp) |t| {
        try w.writeAll(",\"temperature\":");
        try writeFloat(w, t);
    }
    if (spec.service_tier) |tier| {
        try w.writeAll(",\"service_tier\":");
        try writeJsonString(w, tier);
    }
    if (tools.len > 0) {
        try w.writeAll(",\"tools\":");
        try writeTools(ar, w, tools, spec);
    }
    if (reasoningOf(spec, req.opts)) |r| {
        try w.writeAll(",\"reasoning\":{\"effort\":");
        try writeJsonString(w, r.effort);
        if (r.summary) |s| {
            try w.writeAll(",\"summary\":");
            try writeJsonString(w, s);
        }
        try w.writeByte('}');
    }
    try w.writeByte('}');
    return out.toOwnedSlice() catch return error.OutOfMemory;
}

/// `JSON.stringify(text)` for a JSON string value.
fn writeJsonString(w: *Writer, s: []const u8) !void {
    try pi_args.writeJsonString(w, s);
}

/// `JSON.stringify(number)`: the shortest decimal that round-trips.
fn writeFloat(w: *Writer, v: f32) !void {
    var buf: [64]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "{d}", .{v}) catch return error.WriteFailed;
    try w.writeAll(s);
}

fn writeTools(ar: Allocator, w: *Writer, tools: []const providers.Tool, spec: Spec) !void {
    try w.writeByte('[');
    for (tools, 0..) |tool, i| {
        if (i != 0) try w.writeByte(',');
        try w.writeAll("{\"type\":\"function\",\"name\":");
        try writeJsonString(w, try hc.sanitizeUtf8(ar, tool.name));
        try w.writeAll(",\"description\":");
        try writeJsonString(w, try hc.sanitizeUtf8(ar, tool.desc));
        try w.writeAll(",\"parameters\":");
        // `toolOptions: { strict: null }` (`openai-codex-responses.js:392`): the default is
        // `null`, so a tool that declares constrained sampling sends `strict: true` and the
        // strict schema, and every other tool keeps its schema and sends `strict: null`.
        const resolved = try cs.parameters(ar, tool.constrained_sampling, tool.schema, spec.supports_strict_mode, null);
        if (resolved.strict) {
            try w.writeAll(resolved.parameters);
        } else {
            const schema: []const u8 = if (tool.schema.len == 0)
                "{\"type\":\"object\",\"properties\":{}}"
            else
                (pi_args.echo(ar, tool.schema) catch tool.schema);
            try w.writeAll(schema);
        }
        if (spec.supports_strict_mode) {
            try w.writeAll(if (resolved.strict) ",\"strict\":true" else ",\"strict\":null");
        }
        try w.writeByte('}');
    }
    try w.writeByte(']');
}

/// The `input` array: the transcript without its leading system message.
fn writeInput(ar: Allocator, w: *Writer, req: providers.Request, spec: Spec) !void {
    const grouped = try pi_wire.transcript(ar, req);
    try w.writeByte('[');
    var first = true;
    // pi's `msgIndex`: every message but the leading system message counts.
    var msg_index: usize = 0;
    for (grouped.items) |item| {
        switch (item) {
            .user => |parts| {
                if (!try writeUserInput(ar, w, parts, &first)) {
                    msg_index += 1;
                    continue;
                }
            },
            .assistant => |as| {
                try writeAssistantInput(ar, w, as, spec, msg_index, &first);
            },
            .system => |update| {
                // A mid-conversation system message (only a model that keeps them in
                // place gets one, see pi_wire.transcript): pi writes it as an
                // instruction message, `developer` for a reasoning model.
                try separate(w, &first);
                try w.writeAll("{\"role\":\"developer\",\"content\":");
                try writeJsonString(w, try hc.sanitizeUtf8(ar, update));
                try w.writeByte('}');
            },
            .tool => |t| {
                try separate(w, &first);
                try w.writeAll("{\"type\":\"function_call_output\",\"call_id\":");
                try writeJsonString(w, callIdOf(t.id));
                try w.writeAll(",\"output\":");
                try writeJsonString(w, try hc.sanitizeUtf8(ar, t.text));
                try w.writeByte('}');
            },
        }
        msg_index += 1;
    }
    try w.writeByte(']');
}

fn separate(w: *Writer, first: *bool) !void {
    if (!first.*) try w.writeByte(',');
    first.* = false;
}

/// `callId` of a `call_id|item_id` tool call id.
fn callIdOf(id: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, id, '|')) |at| return id[0..at];
    return id;
}

/// `itemId` of a `call_id|item_id` tool call id.
fn itemIdOf(id: []const u8) ?[]const u8 {
    if (std.mem.indexOfScalar(u8, id, '|')) |at| return id[at + 1 ..];
    return null;
}

/// One user turn. False when it carries no content at all (pi `continue`s).
fn writeUserInput(ar: Allocator, w: *Writer, parts: []const pi_wire.UPart, first: *bool) !bool {
    if (parts.len == 0) return false;
    var body: Writer.Allocating = .init(ar);
    var bw = &body.writer;
    var n: usize = 0;
    for (parts) |part| switch (part) {
        .text => |t| {
            if (n != 0) try bw.writeByte(',');
            n += 1;
            try bw.writeAll("{\"type\":\"input_text\",\"text\":");
            try writeJsonString(bw, try hc.sanitizeUtf8(ar, t));
            try bw.writeByte('}');
        },
        .image => |img| {
            if (n != 0) try bw.writeByte(',');
            n += 1;
            try bw.writeAll("{\"type\":\"input_image\",\"detail\":\"auto\",\"image_url\":");
            const url = try std.fmt.allocPrint(ar, "data:{s};base64,{s}", .{ img.mime_type, img.data });
            try writeJsonString(bw, url);
            try bw.writeByte('}');
        },
    };
    if (n == 0) return false;
    try separate(w, first);
    try w.writeAll("{\"role\":\"user\",\"content\":[");
    try w.writeAll(body.written());
    try w.writeAll("]}");
    return true;
}

/// One assistant turn: its thinking (as pi's replayed reasoning items), its text
/// blocks and its tool calls, in block order.
fn writeAssistantInput(
    ar: Allocator,
    w: *Writer,
    as: pi_wire.Assistant,
    spec: Spec,
    msg_index: usize,
    first: *bool,
) !void {
    var text_block_index: usize = 0;
    for (as.blocks.items) |block| switch (block) {
        .thinking => |t| {
            // pi replays a thinking block only through its signature, which is
            // the provider's own reasoning item.
            const sig = t.signature orelse continue;
            if (sig.len == 0 or sig[0] != '{') continue;
            const echoed = pi_args.echo(ar, sig) catch continue;
            try separate(w, first);
            try w.writeAll(echoed);
        },
        .text => |t| {
            const id = if (text_block_index == 0)
                try std.fmt.allocPrint(ar, "msg_pi_{d}", .{msg_index})
            else
                try std.fmt.allocPrint(ar, "msg_pi_{d}_{d}", .{ msg_index, text_block_index });
            text_block_index += 1;
            try separate(w, first);
            try w.writeAll("{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":");
            try writeJsonString(w, try hc.sanitizeUtf8(ar, t));
            try w.writeAll(",\"annotations\":[]}],\"status\":\"completed\",\"id\":");
            try writeJsonString(w, id);
            try w.writeByte('}');
        },
        .call => |call| {
            try separate(w, first);
            try w.writeAll("{\"type\":\"function_call\",");
            // pi keeps the item id only for the providers whose tool-call ids
            // carry one (`CODEX_TOOL_CALL_PROVIDERS`), and only when it names
            // an `fc_` item of this model.
            if (keepsItemId(spec)) {
                if (itemIdOf(call.id)) |item| {
                    if (std.mem.startsWith(u8, item, "fc_")) {
                        try w.writeAll("\"id\":");
                        try writeJsonString(w, item);
                        try w.writeByte(',');
                    }
                }
            }
            try w.writeAll("\"call_id\":");
            try writeJsonString(w, callIdOf(call.id));
            try w.writeAll(",\"name\":");
            try writeJsonString(w, call.name);
            try w.writeAll(",\"arguments\":");
            try writeJsonString(w, try callArgs(ar, call));
            try w.writeByte('}');
        },
    };
}

/// pi `CODEX_TOOL_CALL_PROVIDERS`: the providers whose tool-call ids carry an
/// item id the Responses API can pair with.
fn keepsItemId(spec: Spec) bool {
    for (tool_call_providers) |p| {
        if (std.mem.eql(u8, p, spec.provider)) return true;
    }
    return false;
}

/// pi `JSON.stringify(toolCall.arguments)`: the live graph when there is one.
fn callArgs(ar: Allocator, call: pi_wire.Call) ![]const u8 {
    if (call.live_args) |value| {
        return pj.stringify(ar, value, .{ .max_depth = 128 }) catch call.args;
    }
    if (call.args.len == 0) return "{}";
    return pi_args.echo(ar, call.args) catch call.args;
}

// ── Response decoding ──────────────────────────────────────────────────

const json_opts: std.json.ParseOptions = .{
    .ignore_unknown_fields = true,
    .allocate = .alloc_always,
};

/// One slot of the response being assembled, keyed by `output_index`.
const Slot = struct {
    kind: enum { text, thinking, call },
    content_index: usize,
};

/// The event names Codex sends, plus the terminal ones `mapCodexEvents`
/// normalizes: a `response.done` is a `response.completed`.
const Kind = enum {
    created,
    output_item_added,
    output_item_done,
    text_delta,
    refusal_delta,
    reasoning_summary_delta,
    reasoning_text_delta,
    reasoning_part_done,
    tool_args_delta,
    tool_args_done,
    completed,
    incomplete,
    failed,
    error_ev,
};

const kind_map = std.StaticStringMap(Kind).initComptime(.{
    .{ "response.created", .created },
    .{ "response.output_item.added", .output_item_added },
    .{ "response.output_item.done", .output_item_done },
    .{ "response.output_text.delta", .text_delta },
    .{ "response.refusal.delta", .refusal_delta },
    .{ "response.reasoning_summary_text.delta", .reasoning_summary_delta },
    .{ "response.reasoning_text.delta", .reasoning_text_delta },
    .{ "response.reasoning_summary_part.done", .reasoning_part_done },
    .{ "response.function_call_arguments.delta", .tool_args_delta },
    .{ "response.function_call_arguments.done", .tool_args_done },
    .{ "response.done", .completed },
    .{ "response.completed", .completed },
    .{ "response.incomplete", .incomplete },
    .{ "response.failed", .failed },
    .{ "error", .error_ev },
});

const WireError = struct {
    code: ?[]const u8 = null,
    message: ?[]const u8 = null,
};

const WireItem = struct {
    type: ?[]const u8 = null,
    id: ?[]const u8 = null,
    call_id: ?[]const u8 = null,
    name: ?[]const u8 = null,
    arguments: ?[]const u8 = null,
};

const WireTokens = struct {
    cached_tokens: ?u64 = null,
};

const WireUsage = struct {
    input_tokens: ?u64 = null,
    output_tokens: ?u64 = null,
    total_tokens: ?u64 = null,
    input_tokens_details: ?WireTokens = null,
};

const WireResponse = struct {
    status: ?[]const u8 = null,
    usage: ?WireUsage = null,
    @"error": ?WireError = null,
};

const Envelope = struct {
    type: ?[]const u8 = null,
    output_index: ?u32 = null,
    delta: ?[]const u8 = null,
    arguments: ?[]const u8 = null,
    item: ?WireItem = null,
    response: ?WireResponse = null,
    message: ?[]const u8 = null,
    code: ?[]const u8 = null,
    @"error": ?WireError = null,
};

/// What one SSE payload decodes to. The transport turns this into the events
/// pz's stream carries, and into the per-frame state the shared SSE stream keeps
/// (usage counters, the pending stop reason, the error mode).
pub const Decoded = union(enum) {
    none,
    text: []const u8,
    thinking: []const u8,
    tool_call: providers.ToolCall,
    /// The terminal event's accounting; a stop follows it on the stream.
    done: struct { usage: providers.Usage, stop: providers.StopReason },
    /// A protocol or provider error: the turn ends with a stop reason of `err`.
    err: []const u8,
};

/// The SSE decoder: `mapCodexEvents` + `processResponsesStream`, emitting the
/// pieces pz's event stream carries.
///
/// Text and reasoning deltas are emitted as they arrive; a tool call is emitted
/// when its item is done, with the arguments the item carries (or the ones the
/// deltas accumulated).
pub const Decoder = struct {
    a: Allocator,
    slots: std.AutoHashMapUnmanaged(u32, Slot) = .empty,
    tool_name: std.ArrayListUnmanaged(u8) = .empty,
    tool_args: std.ArrayListUnmanaged(u8) = .empty,
    /// The `call_id|item_id` of the tool call being read.
    tool_id: std.ArrayListUnmanaged(u8) = .empty,
    /// The last delta handed out: a caller's slice stays valid until the next
    /// payload, which is the contract the shared SSE stream's events have.
    delta: std.ArrayListUnmanaged(u8) = .empty,
    in_tool: bool = false,
    saw_call: bool = false,
    done: bool = false,
    err_text: ?[]const u8 = null,
    /// pi-ai `argumentsError` of the call just settled, empty when it had none.
    args_error: std.ArrayListUnmanaged(u8) = .empty,

    pub fn init(a: Allocator) Decoder {
        return .{ .a = a };
    }

    pub fn deinit(self: *Decoder) void {
        self.slots.deinit(self.a);
        self.tool_name.deinit(self.a);
        self.tool_args.deinit(self.a);
        self.tool_id.deinit(self.a);
        self.delta.deinit(self.a);
        self.args_error.deinit(self.a);
        if (self.err_text) |e| self.a.free(e);
    }

    /// Keep `s` until the next payload and return it.
    fn keep(self: *Decoder, s: []const u8) ![]const u8 {
        self.delta.clearRetainingCapacity();
        try self.delta.appendSlice(self.a, s);
        return self.delta.items;
    }

    /// One SSE `data:` payload. Every returned slice is owned by this decoder
    /// until the next call; a transport that hands it out copies it.
    pub fn feed(self: *Decoder, data: []const u8) !Decoded {
        if (self.done) return .none;
        var scratch = std.heap.ArenaAllocator.init(self.a);
        defer scratch.deinit();
        const ar = scratch.allocator();
        const env = std.json.parseFromSlice(Envelope, ar, data, json_opts) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // pi refuses the whole stream on a payload it cannot parse
            // (`CodexProtocolError`) instead of skipping it.
            else => return self.fail(try std.fmt.allocPrint(self.a, "Invalid Codex SSE JSON: {s}", .{@errorName(err)})),
        };
        const ev = env.value;
        const ev_type = ev.type orelse return .none;
        const kind = kind_map.get(ev_type) orelse return .none;
        return switch (kind) {
            .created => .none,
            .output_item_added => self.onItemAdded(ev),
            .output_item_done => self.onItemDone(ev),
            .text_delta, .refusal_delta => self.onTextDelta(ev),
            .reasoning_summary_delta, .reasoning_text_delta => self.onReasoningDelta(ev),
            .reasoning_part_done => self.onReasoningPartDone(ev),
            .tool_args_delta => self.onToolArgsDelta(ev),
            .tool_args_done => self.onToolArgsDone(ev),
            .completed, .incomplete => self.onTerminal(ev, kind == .incomplete),
            .failed => self.onFailed(ev),
            .error_ev => self.onError(ev),
        };
    }

    /// One SSE line: a `data:` payload is fed, every other line is framing.
    pub fn feedLine(self: *Decoder, line: []const u8) !Decoded {
        const data = sseDataLine(line) orelse return .none;
        if (data.len == 0 or std.mem.eql(u8, data, "[DONE]")) return .none;
        return self.feed(data);
    }

    fn fail(self: *Decoder, text_owned: []const u8) Decoded {
        self.done = true;
        if (self.err_text) |old| self.a.free(old);
        self.err_text = text_owned;
        return .{ .err = text_owned };
    }

    fn slotOf(self: *Decoder, output_index: ?u32, kind: @FieldType(Slot, "kind")) ?Slot {
        const idx = output_index orelse return null;
        const slot = self.slots.get(idx) orelse return null;
        return if (slot.kind == kind) slot else null;
    }

    fn createSlot(self: *Decoder, output_index: ?u32, kind: @FieldType(Slot, "kind")) !void {
        const idx = output_index orelse return;
        if (self.slots.contains(idx)) return;
        try self.slots.put(self.a, idx, .{ .kind = kind, .content_index = self.slots.count() });
    }

    fn onItemAdded(self: *Decoder, ev: Envelope) !Decoded {
        const item = ev.item orelse return .none;
        const item_type = item.type orelse return .none;
        if (std.mem.eql(u8, item_type, "message")) {
            try self.createSlot(ev.output_index, .text);
            return .none;
        }
        if (std.mem.eql(u8, item_type, "reasoning")) {
            try self.createSlot(ev.output_index, .thinking);
            return .none;
        }
        if (!std.mem.eql(u8, item_type, "function_call")) return .none;
        try self.createSlot(ev.output_index, .call);
        self.tool_name.clearRetainingCapacity();
        self.tool_args.clearRetainingCapacity();
        self.tool_id.clearRetainingCapacity();
        if (item.name) |name| try self.tool_name.appendSlice(self.a, name);
        if (item.arguments) |args| try self.tool_args.appendSlice(self.a, args);
        self.in_tool = true;
        return .none;
    }

    fn onTextDelta(self: *Decoder, ev: Envelope) !Decoded {
        if (self.slotOf(ev.output_index, .text) == null) return .none;
        return .{ .text = try self.keep(ev.delta orelse return .none) };
    }

    fn onReasoningDelta(self: *Decoder, ev: Envelope) !Decoded {
        if (self.slotOf(ev.output_index, .thinking) == null) return .none;
        return .{ .thinking = try self.keep(ev.delta orelse return .none) };
    }

    fn onReasoningPartDone(self: *Decoder, ev: Envelope) Decoded {
        if (self.slotOf(ev.output_index, .thinking) == null) return .none;
        // pi appends the blank line between reasoning summary parts.
        return .{ .thinking = "\n\n" };
    }

    fn onToolArgsDelta(self: *Decoder, ev: Envelope) !Decoded {
        if (!self.in_tool) return .none;
        if (self.slotOf(ev.output_index, .call) == null) return .none;
        try self.tool_args.appendSlice(self.a, ev.delta orelse return .none);
        return .none;
    }

    fn onToolArgsDone(self: *Decoder, ev: Envelope) !Decoded {
        if (!self.in_tool) return .none;
        if (self.slotOf(ev.output_index, .call) == null) return .none;
        const args = ev.arguments orelse return .none;
        self.tool_args.clearRetainingCapacity();
        try self.tool_args.appendSlice(self.a, args);
        return .none;
    }

    /// The item's final shape. pi-ai 1.4.0 `openai-responses-shared` settles it
    /// with `Object.assign(slot.block, parseToolCallArguments(item.arguments ||
    /// slot.block.partialJson))`: a finished call is strict JSON (after repair)
    /// or `{}` plus an `argumentsError`, and a call whose deltas never finished
    /// uses the item's own text.
    fn onItemDone(self: *Decoder, ev: Envelope) !Decoded {
        const item = ev.item orelse return .none;
        const item_type = item.type orelse return .none;
        if (!std.mem.eql(u8, item_type, "function_call")) return .none;
        if (self.slotOf(ev.output_index, .call) == null) return .none;
        self.in_tool = false;
        self.saw_call = true;
        if (item.name) |name| {
            self.tool_name.clearRetainingCapacity();
            try self.tool_name.appendSlice(self.a, name);
        }
        const call_id = item.call_id orelse "";
        const item_id = item.id orelse "";
        self.tool_id.clearRetainingCapacity();
        try self.tool_id.appendSlice(self.a, call_id);
        if (item_id.len > 0) {
            try self.tool_id.append(self.a, '|');
            try self.tool_id.appendSlice(self.a, item_id);
        }
        const args: []const u8 = if (item.arguments) |raw|
            (if (raw.len > 0) raw else self.tool_args.items)
        else
            self.tool_args.items;
        var finished = try pj.parseToolCallArguments(self.a, args, .{});
        defer finished.deinit(self.a);
        // The projection and the error are the decoder's own, so the caller's
        // slices stay valid until the next payload like every other one.
        const projection = try pj.stringify(self.a, finished.parsed.value, pi_http_error.projection_limits);
        defer self.a.free(projection);
        self.tool_args.clearRetainingCapacity();
        try self.tool_args.appendSlice(self.a, projection);
        self.args_error.clearRetainingCapacity();
        if (finished.error_message) |message| try self.args_error.appendSlice(self.a, message);
        return .{ .tool_call = .{
            .id = self.tool_id.items,
            .name = self.tool_name.items,
            .args = self.tool_args.items,
            .arguments_error = if (self.args_error.items.len > 0) self.args_error.items else null,
        } };
    }

    fn onTerminal(self: *Decoder, ev: Envelope, incomplete: bool) !Decoded {
        self.done = true;
        const response = ev.response;
        var usage: providers.Usage = .{};
        if (response) |r| {
            if (r.usage) |u| {
                const in_tok = u.input_tokens orelse 0;
                const out_tok = u.output_tokens orelse 0;
                const cache_read = if (u.input_tokens_details) |d| d.cached_tokens orelse 0 else 0;
                usage = .{
                    .in_tok = in_tok,
                    .out_tok = out_tok,
                    .tot_tok = if ((u.total_tokens orelse 0) > 0) u.total_tokens.? else in_tok + out_tok + cache_read,
                    .cache_read = cache_read,
                };
            }
        }
        // `mapStopReason`: the status names the reason; a turn that called a
        // tool and stopped cleanly is a tool stop.
        const status: []const u8 = if (response) |r| (r.status orelse "completed") else "completed";
        var stop: providers.StopReason = if (incomplete)
            .max_out
        else if (std.mem.eql(u8, status, "incomplete"))
            .max_out
        else if (std.mem.eql(u8, status, "cancelled"))
            .canceled
        else
            .done;
        if (stop == .done and self.saw_call) stop = .tool;
        return .{ .done = .{ .usage = usage, .stop = stop } };
    }

    fn onFailed(self: *Decoder, ev: Envelope) !Decoded {
        var detail: ?[]const u8 = null;
        if (ev.response) |r| {
            if (r.@"error") |e| detail = e.message orelse e.code;
        }
        return self.fail(try self.a.dupe(u8, detail orelse "Codex response failed"));
    }

    fn onError(self: *Decoder, ev: Envelope) !Decoded {
        // pi: `Codex error: ${message || code || JSON.stringify(event)}`.
        const nested = ev.@"error";
        const code = ev.code orelse if (nested) |e| e.code else null;
        const message = ev.message orelse if (nested) |e| e.message else null;
        const detail = message orelse code orelse "unknown Codex error";
        return self.fail(try std.fmt.allocPrint(self.a, "Codex error: {s}", .{detail}));
    }
};

/// One SSE line's `data:` payload, or null when the line carries none.
pub fn sseDataLine(line: []const u8) ?[]const u8 {
    var l = line;
    if (l.len > 0 and l[l.len - 1] == '\r') l = l[0 .. l.len - 1];
    if (!std.mem.startsWith(u8, l, "data:")) return null;
    l = l["data:".len..];
    if (l.len > 0 and l[0] == ' ') l = l[1..];
    return l;
}

// ── The client ─────────────────────────────────────────────────────────

/// What the shared SSE stream needs from this dialect: the codex decoder plus
/// the generic's own hooks. The three request hooks are unused — the client
/// builds its own URL, headers and body — but the generic requires them.
pub const Cfg = struct {
    pub const provider_tag = auth_mod.Provider.openai;
    pub const api_host = "chatgpt.com";
    pub const api_path = "/backend-api/codex/responses";

    pub const ExtFields = struct { decoder: ?Decoder = null };
    pub fn ext_init() ExtFields {
        return .{};
    }
    pub fn ext_deinit(self: *Stream, _: Allocator) void {
        if (self.ext.decoder) |*d| d.deinit();
        self.ext.decoder = null;
    }
    pub fn ext_reset(_: *Stream) void {}

    pub fn buildAuthHeaders(_: *auth_mod.Result, _: Allocator) anyerror!std.ArrayListUnmanaged(std.http.Header) {
        return error.CodexUsesItsOwnHeaders;
    }

    pub fn buildBody(_: Allocator, _: providers.Request, _: bool) ![]u8 {
        return error.CodexUsesItsOwnBody;
    }

    /// The decoder's outcome as the events the shared stream carries. Usage is
    /// one event and the stop reason the next, and a protocol error takes the
    /// stream's error path, the way pi ends the turn with a provider error.
    pub fn parseSseData(self: *Stream, data: []const u8) anyerror!?providers.Event {
        if (self.ext.decoder == null) self.ext.decoder = Decoder.init(self.alloc);
        const decoder = &self.ext.decoder.?;
        return switch (try decoder.feed(data)) {
            .none => null,
            .text => |t| .{ .text = t },
            .thinking => |t| .{ .thinking = t },
            .tool_call => |call| blk: {
                const ar = self.arena.allocator();
                break :blk .{ .tool_call = .{
                    .id = try ar.dupe(u8, call.id),
                    .name = try ar.dupe(u8, call.name),
                    .args = try ar.dupe(u8, call.args),
                    .arguments_error = if (call.arguments_error) |m| try ar.dupe(u8, m) else null,
                } };
            },
            .done => |d| blk: {
                self.in_tok = d.usage.in_tok;
                self.out_tok = d.usage.out_tok;
                self.cache_read = d.usage.cache_read;
                self.done = true;
                self.pending = .{ .stop = .{ .reason = d.stop } };
                break :blk .{ .usage = d.usage };
            },
            .err => |e| blk: {
                self.done = true;
                self.err_mode = true;
                self.err_text = try self.arena.allocator().dupe(u8, e);
                break :blk null;
            },
        };
    }
};

pub const Stream = hc.SseStream(Cfg);

/// The Codex client: one SSE request per turn over the resolved endpoint.
///
/// The credential is the ChatGPT OAuth token; the account id is read from it, so
/// a token that is not a JWT is refused at init, the way pi refuses the turn.
pub const Client = struct {
    a: Allocator,
    arena: std.heap.ArenaAllocator,
    spec: Spec,
    /// The resolved `<base>/codex/responses` target, owned by `arena`.
    target: Target,
    /// The account id of the token (`chatgpt-account-id`), owned by `arena`.
    account: []const u8,
    /// The model's and the caller's headers, owned by `arena`. The SSE headers
    /// are built per request, because the session id is the request's.
    model_headers: []const Header,
    caller_headers: []const Header,
    /// The bearer token, owned by `arena`.
    token: []const u8,
    /// pi-ai `identity`: the `User-Agent` and attribution headers of every request.
    identity: identity.Identity,
    /// The request target the attribution rules match, owned by `arena`.
    identity_target: identity.Target,
    auth: auth_mod.Result,
    provider: providers.Provider = .{ .vt = &provider_vt },
    http: *std.http.Client,
    el: ?*hc.EventLoop = null,
    cancel: ?*providers.CancelPoll = null,

    pub const Config = struct {
        /// The provider's base URL; empty means `default_base_url`.
        base_url: []const u8 = "",
        /// The ChatGPT OAuth token (or an explicit key with the same shape).
        token: []const u8,
        /// The model's declared headers.
        model_headers: []const Header = &.{},
        /// The caller's headers; an empty value deletes one.
        headers: []const Header = &.{},
        spec: Spec,
        /// pi-ai `identity` (`utils/identity.js`): the `User-Agent` and the
        /// attribution headers, below every other source.
        identity: identity.Identity = identity.pi_client_identity,
    };

    pub fn init(a: Allocator, cfg: Config) !Client {
        var arena = std.heap.ArenaAllocator.init(a);
        errdefer arena.deinit();
        const ar = arena.allocator();

        const url = try resolveUrl(ar, cfg.base_url);
        const target = try splitUrl(url);
        const token = try ar.dupe(u8, cfg.token);
        const account = try accountId(ar, token);
        const model_headers = try ar.alloc(Header, cfg.model_headers.len);
        for (cfg.model_headers, model_headers) |src, *dst| {
            dst.* = .{ .name = try ar.dupe(u8, src.name), .value = try ar.dupe(u8, src.value) };
        }
        const caller_headers = try ar.alloc(Header, cfg.headers.len);
        for (cfg.headers, caller_headers) |src, *dst| {
            dst.* = .{ .name = try ar.dupe(u8, src.name), .value = try ar.dupe(u8, src.value) };
        }

        var auth_arena = std.heap.ArenaAllocator.init(a);
        errdefer auth_arena.deinit();
        const key = try auth_arena.allocator().dupe(u8, token);

        const http = try a.create(std.http.Client);
        http.* = .{ .allocator = a, .io = iog.get() };
        errdefer {
            http.deinit();
            a.destroy(http);
        }

        return .{
            .a = a,
            .arena = arena,
            .spec = cfg.spec,
            .target = target,
            .account = account,
            .model_headers = model_headers,
            .caller_headers = caller_headers,
            .token = token,
            .identity = cfg.identity,
            .identity_target = .{ .provider = "openai-codex", .base_url = url },
            .auth = .{ .arena = auth_arena, .auth = .{ .api_key = key } },
            .http = http,
        };
    }

    pub fn deinit(self: *Client) void {
        self.http.deinit();
        self.a.destroy(self.http);
        self.auth.deinit();
        self.arena.deinit();
    }

    fn start(self: *Client, req: providers.Request) anyerror!*providers.Stream {
        var sleeper = hc.RealSleeper{ .el = self.el };
        return self.startWithSleeper(req, &sleeper);
    }

    pub const Prepared = struct {
        uri: std.Uri,
        body: []const u8,
        headers: []std.http.Header,
    };

    /// The request one turn sends, without a socket: the body pi's writer
    /// produces, the resolved target and the SSE headers of this session. A
    /// test compares the body against pi's own output.
    pub fn prepare(self: *Client, ar: Allocator, req: providers.Request) !Prepared {
        const body = try buildBody(ar, req, self.spec);
        const uri = std.Uri{
            .scheme = self.target.scheme,
            .host = .{ .raw = self.target.host },
            .port = self.target.port,
            .path = .{ .raw = self.target.path },
        };
        // pi builds the headers per request: the session id is the request's,
        // and it is what `session-id` and `x-client-request-id` carry.
        const headers = try sseHeaders(ar, .{
            .token = self.token,
            .account = self.account,
            .session_id = req.session_id,
            .model_headers = self.model_headers,
            .headers = self.caller_headers,
            .identity = self.identity,
            .target = self.identity_target,
        });
        const hdrs = try ar.alloc(std.http.Header, headers.len);
        for (headers, hdrs) |h, *dst| dst.* = .{ .name = h.name, .value = h.value };
        return .{ .uri = uri, .body = body, .headers = hdrs };
    }

    pub fn startWithSleeper(self: *Client, req: providers.Request, sleeper: anytype) anyerror!*providers.Stream {
        const stream = try self.a.create(Stream);
        stream.* = Stream.initFields(self.a);
        errdefer {
            stream.arena.deinit();
            self.a.destroy(stream);
        }
        // pi-ai `onProviderStreamEvent`: the request's observer sees every raw event.
        try hc.armObserver(stream, self.a, req);
        errdefer hc.dropObserver(stream, self.a);
        const ar = stream.arena.allocator();
        const prepared = try self.prepare(ar, req);
        var hdrs: std.ArrayListUnmanaged(std.http.Header) = .empty;
        try hdrs.appendSlice(ar, prepared.headers);

        try hc.retryLoopWithPolicy(
            stream,
            self.http,
            prepared.uri,
            prepared.body,
            &hdrs,
            &self.auth,
            self.a,
            .openai,
            null,
            // The token is the caller's; an OAuth refresh would be a request
            // to an auth server this client does not know, so there is nothing
            // to refresh and nothing to suppress on disk.
            true,
            ar,
            sleeper,
            rebuildUnsupported,
            self.cancel,
            .{ .max_retries = 0 },
        );
        errdefer stream.req.deinit();

        const code: u16 = @intFromEnum(stream.response.head.status);
        if (code < 200 or code >= 300) {
            try formatStatus(stream, ar, code);
        } else {
            stream.body_rdr = stream.response.reader(&stream.transfer_buf);
        }
        return &stream.stream;
    }

    fn formatStatus(stream: *Stream, ar: Allocator, status: u16) !void {
        const transfer = stream.response.reader(&stream.transfer_buf);
        var body: std.ArrayListUnmanaged(u8) = .empty;
        defer body.deinit(ar);
        try transfer.appendRemaining(ar, &body, .limited(pi_http_error.max_body_bytes + 1));
        // pi's codex path throws a plain `Error` carrying `parseErrorResponse`'s
        // message, so the text is that message — not the openai SDK's
        // `<status> <body>` line (`openai-codex-responses.js:350,52557`).
        const status_enum: std.http.Status = @enumFromInt(status);
        stream.err_text = try pi_http_error.format(ar, .openai_codex_responses, .{
            .status = status,
            .status_text = status_enum.phrase() orelse "",
            .body = body.items,
            .now_ms = @intCast(@divTrunc(iog.nowTs().nanoseconds, std.time.ns_per_ms)),
        });
        stream.err_mode = true;
    }
};

fn rebuildUnsupported(_: *auth_mod.Result, _: Allocator) anyerror!std.ArrayListUnmanaged(std.http.Header) {
    return error.NotOAuth;
}

const provider_vt = providers.Provider.Bind(Client, Client.start).vt;

// ── Tests ──────────────────────────────────────────────────────────────

const testing = std.testing;

test "PI140-P27-codex-url" {
    const a = testing.allocator;
    const cases = [_][2][]const u8{
        .{ "https://chatgpt.com/backend-api", "https://chatgpt.com/backend-api/codex/responses" },
        .{ "https://chatgpt.com/backend-api/", "https://chatgpt.com/backend-api/codex/responses" },
        .{ "https://chatgpt.com/backend-api/codex", "https://chatgpt.com/backend-api/codex/responses" },
        .{ "https://chatgpt.com/backend-api/codex/responses", "https://chatgpt.com/backend-api/codex/responses" },
        .{ "http://127.0.0.1:8080/v1", "http://127.0.0.1:8080/v1/codex/responses" },
        .{ "", "https://chatgpt.com/backend-api/codex/responses" },
        .{ "   ", "https://chatgpt.com/backend-api/codex/responses" },
    };
    for (cases) |c| {
        const got = try resolveUrl(a, c[0]);
        defer a.free(got);
        try testing.expectEqualStrings(c[1], got);
    }
    const ws = try resolveWebSocketUrl(a, "https://chatgpt.com/backend-api");
    defer a.free(ws);
    try testing.expectEqualStrings("wss://chatgpt.com/backend-api/codex/responses", ws);

    // Pieces of a resolved target.
    const url = try resolveUrl(a, "http://127.0.0.1:8080/v1");
    defer a.free(url);
    const t = try splitUrl(url);
    try testing.expectEqualStrings("http", t.scheme);
    try testing.expectEqualStrings("127.0.0.1", t.host);
    try testing.expectEqual(@as(?u16, 8080), t.port);
    try testing.expectEqualStrings("/v1/codex/responses", t.path);
    const again = try t.urlAlloc(a);
    defer a.free(again);
    try testing.expectEqualStrings(url, again);
    try testing.expectError(error.InvalidUrl, splitUrl("ftp://example.test/x"));
}

/// `n` copies of `c` after 60 `s` characters: 70 code points, 80 UTF-8 bytes.
fn longSession(a: Allocator, n: usize, c: []const u8) ![]u8 {
    const out = try a.alloc(u8, 60 + n * c.len);
    @memset(out[0..60], 's');
    for (0..n) |i| @memcpy(out[60 + i * c.len ..][0..c.len], c);
    return out;
}

test "PI140-P27-codex-cache-key-clamp" {
    const a = std.testing.allocator;
    const long = try longSession(a, 10, "\u{e9}");
    defer a.free(long);
    try testing.expectEqual(@as(usize, 80), long.len);
    const clamped = promptCacheKey(long);
    // 64 code points: 60 `s` and four `é`, which is 68 bytes.
    try testing.expectEqual(@as(usize, 68), clamped.len);
    const want = try longSession(a, 4, "\u{e9}");
    defer a.free(want);
    try testing.expectEqualStrings(want, clamped);
    // Short and exactly-64 keys are returned untouched.
    try testing.expectEqualStrings("sess-1", promptCacheKey("sess-1"));
    const exact = try a.alloc(u8, 64);
    defer a.free(exact);
    @memset(exact, 'x');
    try testing.expectEqualStrings(exact, promptCacheKey(exact));
}

test "PI140-P27-codex-account-id" {
    const a = testing.allocator;
    const token = fixture_token;
    const id = try accountId(a, token);
    defer a.free(id);
    try testing.expectEqualStrings(fixture_account_id, id);
    // A token that is not a JWT, one with no claim, and one with no account id
    // are all the same refusal pi makes.
    try testing.expectError(error.FailedAccountId, accountId(a, "not-a-jwt"));
    try testing.expectError(error.FailedAccountId, accountId(a, "a.b.c.d"));
    try testing.expectError(error.FailedAccountId, accountId(a, "aaa.bbb.ccc"));
}

/// The fixture token: a structurally-valid JWT carrying one account id. Not a
/// credential. Mirrors `codex_140_reference.json`'s `token`.
const fixture_token = "eyJhbGciOiJSUzI1NiIsInR5cCI6IkpXVCJ9.eyJodHRwczovL2FwaS5vcGVuYWkuY29tL2F1dGgiOnsiY2hhdGdwdF9hY2NvdW50X2lkIjoiNmYxYzBlM2EtNmExZS00YjJmLTljMWQtZml4dHVyZTBhY2N0In19.fixture-signature";
const fixture_account_id = "6f1c0e3a-6a1e-4b2f-9c1d-fixture0acct";

test "PI140-P27-codex-headers" {
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();

    const hdrs = try sseHeaders(ar, .{
        .token = fixture_token,
        .account = fixture_account_id,
        .session_id = "sess-1",
        .model_headers = &.{.{ .name = "X-Model", .value = "m" }},
        .headers = &.{ .{ .name = "X-Caller", .value = "c" }, .{ .name = "x-model", .value = "" } },
    });
    const want = [_][2][]const u8{
        .{ "originator", "pi" },
        // The caller's empty value deleted the model's header.
        .{ "X-Caller", "c" },
        .{ "Authorization", "Bearer " ++ fixture_token },
        .{ "chatgpt-account-id", fixture_account_id },
        .{ "OpenAI-Beta", "responses=experimental" },
        .{ "accept", "text/event-stream" },
        .{ "content-type", "application/json" },
        .{ "session-id", "sess-1" },
        .{ "x-client-request-id", "sess-1" },
    };
    try testing.expectEqual(want.len, hdrs.len);
    for (want, hdrs) |w, h| {
        try testing.expectEqualStrings(w[0], h.name);
        try testing.expectEqualStrings(w[1], h.value);
    }

    // The WebSocket flavour drops the SSE framing headers and renames the beta.
    const ws = try webSocketHeaders(ar, .{ .token = fixture_token, .account = fixture_account_id, .session_id = "req-1" });
    for (ws) |h| {
        try testing.expect(!std.ascii.eqlIgnoreCase(h.name, "accept"));
        try testing.expect(!std.ascii.eqlIgnoreCase(h.name, "content-type"));
    }
    try testing.expectEqualStrings(openai_beta_websocket, findHeader(ws, "openai-beta").?);
}

fn findHeader(hdrs: []const Header, name: []const u8) ?[]const u8 {
    for (hdrs) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
    return null;
}
