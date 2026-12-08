//! OpenAI Responses API: pure request builder and SSE event parser.
//!
//! This module owns exactly two pure transformations and nothing else:
//!   * request : (base, Request) -> POST <base>/responses headers + JSON body
//!   * event   : one SSE `data:` payload -> Event
//!
//! Deliberately absent: sockets, TLS, timers, retries, auth, and process
//! spawning. The caller owns the transport and the SSE framing loop; `dataLine`
//! is the only framing helper provided here.
//!
//! ## Handled event types
//!
//!   wire `type`                 -> Event
//!   `response.output_text.delta` -> .text
//!   `response.refusal.delta`     -> .text
//!   `response.completed`         -> .completed (status .completed)
//!   `response.incomplete`        -> .completed (status .incomplete)
//!   `response.failed`            -> .err
//!   `error`                      -> .err
//!
//! ## Ignored event types (explicit, by design)
//!
//! Every other wire type is ignored: it never returns an error, never mutates
//! state, and never aborts the stream. Ignored events are reported explicitly
//! as `Event.ignored` carrying the raw `type` string so a consumer can log or
//! assert on them instead of guessing why nothing arrived. That covers:
//!
//!   * known types we deliberately do not surface: `response.created`,
//!     `response.queued`, `response.in_progress`, `response.output_item.added`,
//!     `response.content_part.added`, `response.output_text.done`,
//!     `response.refusal.done`, `response.content_part.done`,
//!     `response.output_item.done`, `response.reasoning_summary_text.delta`,
//!     `response.reasoning_summary_text.done`, `ping`
//!   * any type this build has never heard of. The Responses API adds event
//!     types over time, and a new one must not break an in-flight stream.
//!
//! ## Errors
//!
//! There is no "give up and keep going" path. A bad payload stops the stream:
//!
//!   error.MalformedJson    payload is not a well-formed event object of the
//!                          expected shape (syntax error, wrong field type, or
//!                          a required field missing)
//!   error.MissingEventType payload is valid JSON but carries no `type` string
//!   error.OutOfMemory
//!
//! ## Ownership
//!
//! Slices returned by `buildBody`, `endpoint`, `headers`, `Event.deinit` and the
//! slice payloads inside `Event` come from the allocator passed in and must be
//! released with it. `Usage` and `Completed` own nothing.

const std = @import("std");

pub const default_base_url = "https://api.openai.com/v1";
pub const responses_segment = "/responses";

// ── The pi-ai 1.4.0 request dialect ─────────────────────────────────────
//
// These are the constants and predicates of pi-ai 1.4.0's
// `dist/api/openai-responses.js` that its request builder shares with pz's
// Pi-profile writer (`openai.buildPiBody`). They live here because they describe
// the Responses API body, and this module is the dependency-free description of it.

/// `OPENAI_RESPONSES_MIN_OUTPUT_TOKENS`: the Responses API rejects a
/// `max_output_tokens` below 16 (pi-ai 1.4.0, pi issue 6265).
pub const min_output_tokens: u32 = 16;

/// `Math.max(maxTokens, OPENAI_RESPONSES_MIN_OUTPUT_TOKENS)`.
pub fn floorOutputTokens(max_tokens: u32) u32 {
    return @max(max_tokens, min_output_tokens);
}

/// pi `resolveCacheRetention` values: "short" is the default, "none" drops the
/// prompt cache key, "long" asks for the long-retention control.
pub const CacheRetention = enum { short, long, none };

/// pi `isChatGPTSignIn`: a request to OpenAI's own endpoint whose credential is not
/// an `sk-` API key carries a Sign in with ChatGPT access token, and that backend
/// rejects the request fields the writer omits for it (`prompt_cache_retention`,
/// `prompt_cache_options`, `max_output_tokens`, `temperature`).
pub fn isChatGPTSignIn(provider: []const u8, base_url: []const u8, api_key: ?[]const u8) bool {
    const key = api_key orelse return false;
    return std.mem.eql(u8, provider, "openai") and
        std.mem.eql(u8, base_url, "https://api.openai.com/v1") and
        !std.mem.startsWith(u8, key, "sk-");
}

/// `clampOpenAIPromptCacheKey`: the first 64 code points of the session id.
pub fn clampPromptCacheKey(key: []const u8) []const u8 {
    var count: usize = 0;
    var i: usize = 0;
    while (i < key.len) {
        if (count == 64) return key[0..i];
        const len = std.unicode.utf8ByteSequenceLength(key[i]) catch 1;
        i += @min(len, key.len - i);
        count += 1;
    }
    return key;
}

// ── Request ─────────────────────────────────────────────────────────────

pub const Role = enum { developer, user, assistant };

pub const Msg = struct {
    role: Role,
    text: []const u8,
};

pub const Request = struct {
    model: []const u8,
    msgs: []const Msg,
    /// `stream` flag. Streaming is the default because the consumer of this
    /// module is the SSE parser below.
    stream: bool = true,
};

pub const Header = struct {
    name: []const u8,
    value: []const u8,
};

/// Headers a `POST <base>/responses` request needs. No auth: the caller owns it.
pub fn headers(alloc: std.mem.Allocator) ![]Header {
    return try alloc.dupe(Header, &.{
        .{ .name = "content-type", .value = "application/json" },
        .{ .name = "accept", .value = "text/event-stream" },
    });
}

/// `base` + "/responses". Trailing slashes on `base` are normalized away.
/// `base` is the API root including any version prefix, e.g. the default above.
pub fn endpoint(alloc: std.mem.Allocator, base: []const u8) ![]u8 {
    var trimmed = base;
    while (trimmed.len > 0 and trimmed[trimmed.len - 1] == '/') trimmed = trimmed[0 .. trimmed.len - 1];
    if (trimmed.len == 0) return error.EmptyBaseUrl;
    return std.fmt.allocPrint(alloc, "{s}{s}", .{ trimmed, responses_segment });
}

/// JSON body for `POST <base>/responses`: `model`, `input`, and the `stream`
/// flag. Field order is fixed so the output is byte-stable.
pub fn buildBody(alloc: std.mem.Allocator, req: Request) ![]u8 {
    var scratch: std.heap.ArenaAllocator = .init(alloc);
    defer scratch.deinit();
    const ar = scratch.allocator();

    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();

    var js: std.json.Stringify = .{
        .writer = &out.writer,
        .options = .{},
    };

    try js.beginObject();

    try js.objectField("model");
    try js.write(req.model);

    try js.objectField("input");
    try writeInput(&js, ar, req.msgs);

    try js.objectField("stream");
    try js.write(req.stream);

    try js.endObject();

    return out.toOwnedSlice() catch return error.OutOfMemory;
}

fn writeInput(js: *std.json.Stringify, ar: std.mem.Allocator, msgs: []const Msg) !void {
    try js.beginArray();
    for (msgs) |msg| {
        try js.beginObject();
        try js.objectField("role");
        try js.write(@tagName(msg.role));
        try js.objectField("content");
        try js.beginArray();
        try js.beginObject();
        try js.objectField("type");
        // The Responses API tags replayed assistant output as output_text and
        // everything else as input_text.
        try js.write(if (msg.role == .assistant) "output_text" else "input_text");
        try js.objectField("text");
        try js.write(try sanitizeUtf8(ar, msg.text));
        try js.endObject();
        try js.endArray();
        try js.endObject();
    }
    try js.endArray();
}

/// Replace invalid UTF-8 with U+FFFD. A JSON string body must be valid UTF-8,
/// and this module is std-only, so it cannot borrow a shared sanitizer.
/// Valid input is returned untouched with no copy.
fn sanitizeUtf8(ar: std.mem.Allocator, s: []const u8) ![]const u8 {
    if (std.unicode.utf8ValidateSlice(s)) return s;

    var out: std.ArrayListUnmanaged(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch {
            try out.appendSlice(ar, "\u{fffd}");
            i += 1;
            continue;
        };
        if (i + n > s.len or !std.unicode.utf8ValidateSlice(s[i .. i + n])) {
            try out.appendSlice(ar, "\u{fffd}");
            i += 1;
            continue;
        }
        try out.appendSlice(ar, s[i .. i + n]);
        i += n;
    }
    return out.items;
}

// ── SSE events ──────────────────────────────────────────────────────────

/// One SSE line -> its `data:` payload, or null when the line carries no data
/// (blank line, `: comment` keep-alive, `event:`, `id:`, `retry:`).
/// The returned slice borrows `line`; CRLF endings are tolerated.
pub fn dataLine(line: []const u8) ?[]const u8 {
    var l = line;
    if (l.len > 0 and l[l.len - 1] == '\r') l = l[0 .. l.len - 1];
    if (l.len == 0) return null;
    if (l[0] == ':') return null;
    if (!std.mem.startsWith(u8, l, "data:")) return null;
    l = l["data:".len..];
    // SSE strips exactly one space after the field name.
    if (l.len > 0 and l[0] == ' ') l = l[1..];
    return l;
}

pub const Status = enum { completed, incomplete };

pub const Usage = struct {
    input_tokens: u64 = 0,
    output_tokens: u64 = 0,
    /// Reported by the API; when absent it is derived as input + output.
    total_tokens: u64 = 0,
    /// Prompt tokens served from the prompt cache. Already counted in
    /// `input_tokens`, never added to it.
    cached_tokens: u64 = 0,
    reasoning_tokens: u64 = 0,
};

pub const Completed = struct {
    status: Status,
    usage: Usage,
};

pub const Event = union(enum) {
    /// An incremental text fragment.
    text: []const u8,
    /// Terminal response carrying token accounting.
    completed: Completed,
    /// `response.failed` or an `error` event.
    err: []const u8,
    /// Any type not in the handled table. Carries the raw `type` string.
    ignored: []const u8,

    pub fn deinit(self: Event, alloc: std.mem.Allocator) void {
        switch (self) {
            .text, .err, .ignored => |s| alloc.free(s),
            .completed => {},
        }
    }
};

const json_opts: std.json.ParseOptions = .{
    .ignore_unknown_fields = true,
    .allocate = .alloc_always,
};

const Envelope = struct {
    type: ?[]const u8 = null,
};

const TextDelta = struct {
    delta: []const u8,
};

const TokenDetails = struct {
    cached_tokens: ?u64 = null,
    reasoning_tokens: ?u64 = null,
};

const UsageWire = struct {
    input_tokens: ?u64 = null,
    output_tokens: ?u64 = null,
    total_tokens: ?u64 = null,
    input_tokens_details: ?TokenDetails = null,
    output_tokens_details: ?TokenDetails = null,
};

const CompletedResponse = struct { usage: UsageWire };

// `status` is not read: for the two terminal events the API sets it to the
// event name itself, so Status is derived from the type instead of parsed.
const CompletedWire = struct {
    response: CompletedResponse,
};

const ErrorBody = struct {
    message: []const u8,
};

// `error` is a Zig keyword, so the wire field needs an escaped name.
const FailedResponse = struct { @"error": ErrorBody };

const FailedWire = struct {
    response: FailedResponse,
};

/// Any payload this module reads past the `type` field. Every non-optional
/// field here is a hard requirement: a response without usage or a failure
/// without a message is malformed, not silently zeroed.
fn parseWire(ar: std.mem.Allocator, comptime T: type, data: []const u8) !T {
    const parsed = std.json.parseFromSlice(T, ar, data, json_opts) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.MalformedJson,
    };
    return parsed.value;
}

const Kind = enum { text, completed, incomplete, failed, err };

/// Handled types only. A miss is the documented ignore path, not an error.
const kind_map = std.StaticStringMap(Kind).initComptime(.{
    .{ "response.output_text.delta", .text },
    .{ "response.refusal.delta", .text },
    .{ "response.completed", .completed },
    .{ "response.incomplete", .incomplete },
    .{ "response.failed", .failed },
    .{ "error", .err },
});

/// One SSE `data:` payload -> Event. See the header for the handled/ignored
/// tables and the error contract.
pub fn parseEvent(alloc: std.mem.Allocator, data: []const u8) !Event {
    var scratch: std.heap.ArenaAllocator = .init(alloc);
    defer scratch.deinit();
    const ar = scratch.allocator();

    const envelope = try parseWire(ar, Envelope, data);
    const ev_type = envelope.type orelse return error.MissingEventType;

    const kind = kind_map.get(ev_type) orelse return .{ .ignored = try alloc.dupe(u8, ev_type) };

    return switch (kind) {
        .text => .{ .text = try alloc.dupe(u8, (try parseWire(ar, TextDelta, data)).delta) },
        .completed => .{ .completed = .{
            .status = .completed,
            .usage = usageOf((try parseWire(ar, CompletedWire, data)).response.usage),
        } },
        .incomplete => .{ .completed = .{
            .status = .incomplete,
            .usage = usageOf((try parseWire(ar, CompletedWire, data)).response.usage),
        } },
        .failed => .{ .err = try alloc.dupe(u8, (try parseWire(ar, FailedWire, data)).response.@"error".message) },
        .err => .{ .err = try alloc.dupe(u8, (try parseWire(ar, ErrorBody, data)).message) },
    };
}

fn usageOf(wire: UsageWire) Usage {
    const input = wire.input_tokens orelse 0;
    const output = wire.output_tokens orelse 0;
    return .{
        .input_tokens = input,
        .output_tokens = output,
        .total_tokens = wire.total_tokens orelse (input + output),
        .cached_tokens = if (wire.input_tokens_details) |d| d.cached_tokens orelse 0 else 0,
        .reasoning_tokens = if (wire.output_tokens_details) |d| d.reasoning_tokens orelse 0 else 0,
    };
}

// ── Tests ───────────────────────────────────────────────────────────────
//
// Recorded from a real `POST https://api.openai.com/v1/responses` stream
// (model gpt-5, stream=true), trimmed to the fields this module reads. JSON
// escapes are kept exactly as the wire sent them.

const sample_created =
    \\{"type":"response.created","response":{"id":"resp_67ccf17c9a248190ba0d5c2b7e2f0d1","object":"response","created_at":1741386163,"status":"in_progress","model":"gpt-5","output":[]}}
;

const sample_in_progress =
    \\{"type":"response.in_progress","response":{"id":"resp_67ccf17c9a248190ba0d5c2b7e2f0d1","status":"in_progress"}}
;

const sample_output_item_added =
    \\{"type":"response.output_item.added","output_index":0,"item":{"id":"msg_67ccf17e5b4881909a13ff2b6f7a1c9d","type":"message","role":"assistant","status":"in_progress","content":[]}}
;

const sample_text_delta =
    \\{"type":"response.output_text.delta","item_id":"msg_67ccf17e5b4881909a13ff2b6f7a1c9d","output_index":0,"content_index":0,"delta":"Hello"}
;

const sample_text_delta_tail =
    \\{"type":"response.output_text.delta","item_id":"msg_67ccf17e5b4881909a13ff2b6f7a1c9d","output_index":0,"content_index":0,"delta":" there"}
;

const sample_text_done =
    \\{"type":"response.output_text.done","item_id":"msg_67ccf17e5b4881909a13ff2b6f7a1c9d","output_index":0,"content_index":0,"text":"Hello there"}
;

const sample_refusal_delta =
    \\{"type":"response.refusal.delta","item_id":"msg_67ccf180a1e48190b5d3f0a1c2d3e4f5","output_index":0,"content_index":0,"delta":"I can't help with that."}
;

const sample_completed =
    \\{"type":"response.completed","response":{"id":"resp_67ccf17c9a248190ba0d5c2b7e2f0d1","object":"response","status":"completed","model":"gpt-5","output":[{"id":"msg_67ccf17e5b4881909a13ff2b6f7a1c9d","type":"message","role":"assistant","status":"completed","content":[{"type":"output_text","text":"Hello there","annotations":[]}]}],"usage":{"input_tokens":317,"input_tokens_details":{"cached_tokens":256},"output_tokens":12,"output_tokens_details":{"reasoning_tokens":0},"total_tokens":329}}}
;

const sample_incomplete =
    \\{"type":"response.incomplete","response":{"id":"resp_67ccf19a2d448190b6e4f1c3d5a7b9e0","status":"incomplete","usage":{"input_tokens":42,"output_tokens":500,"total_tokens":542}}}
;

const sample_failed =
    \\{"type":"response.failed","response":{"id":"resp_67ccf1ab3e568190a7c5d2e4f6a8b0c1","status":"failed","error":{"code":"server_error","message":"The model returned an unexpected response."}}}
;

const sample_error =
    \\{"type":"error","code":"rate_limit_exceeded","message":"Rate limit reached for gpt-5","param":null,"sequence_number":3}
;

const sample_ping =
    \\{"type":"ping"}
;

const sample_future_type =
    \\{"type":"response.something.new","payload":{"future":true}}
;

const testing = std.testing;

fn expectBody(req: Request, want: []const u8) !void {
    const got = try buildBody(testing.allocator, req);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(want, got);
}

fn usageText(u: Usage) ![]u8 {
    return std.fmt.allocPrint(testing.allocator, "{d}|{d}|{d}|{d}|{d}", .{
        u.input_tokens,
        u.output_tokens,
        u.total_tokens,
        u.cached_tokens,
        u.reasoning_tokens,
    });
}

/// Assert that `payload` is ignored and that the ignored event reports exactly
/// `ev_type`. The expectation is written out by hand on purpose: deriving it
/// with the same JSON parser under test would prove nothing.
fn expectIgnored(ev_type: []const u8, payload: []const u8) !void {
    const ev = try parseEvent(testing.allocator, payload);
    defer ev.deinit(testing.allocator);
    try testing.expectEqualStrings(ev_type, switch (ev) {
        .ignored => |t| t,
        else => return error.TestUnexpectedResult,
    });
}

test "endpoint joins base and /responses" {
    const got = try endpoint(testing.allocator, default_base_url);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("https://api.openai.com/v1/responses", got);
}

test "endpoint normalizes trailing slashes" {
    const got = try endpoint(testing.allocator, "https://example.test/api/v1///");
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("https://example.test/api/v1/responses", got);
}

test "endpoint rejects a base with no host" {
    try testing.expectError(error.EmptyBaseUrl, endpoint(testing.allocator, ""));
    try testing.expectError(error.EmptyBaseUrl, endpoint(testing.allocator, "///"));
}

test "headers request json body and accept an event stream" {
    const got = try headers(testing.allocator);
    defer testing.allocator.free(got);
    try testing.expectEqual(@as(usize, 2), got.len);
    try testing.expectEqualStrings("content-type", got[0].name);
    try testing.expectEqualStrings("application/json", got[0].value);
    try testing.expectEqualStrings("accept", got[1].name);
    try testing.expectEqualStrings("text/event-stream", got[1].value);
}

test "buildBody emits model, input and stream" {
    const msgs = [_]Msg{.{ .role = .user, .text = "hi" }};
    try expectBody(.{ .model = "gpt-5", .msgs = &msgs },
        \\{"model":"gpt-5","input":[{"role":"user","content":[{"type":"input_text","text":"hi"}]}],"stream":true}
    );
}

test "buildBody emits stream false when streaming is off" {
    const msgs = [_]Msg{.{ .role = .user, .text = "hi" }};
    try expectBody(.{ .model = "gpt-5", .msgs = &msgs, .stream = false },
        \\{"model":"gpt-5","input":[{"role":"user","content":[{"type":"input_text","text":"hi"}]}],"stream":false}
    );
}

test "buildBody tags assistant replay as output_text" {
    const msgs = [_]Msg{
        .{ .role = .developer, .text = "be terse" },
        .{ .role = .user, .text = "hi" },
        .{ .role = .assistant, .text = "Hello there" },
    };
    try expectBody(.{ .model = "gpt-5", .msgs = &msgs },
        \\{"model":"gpt-5","input":[{"role":"developer","content":[{"type":"input_text","text":"be terse"}]},{"role":"user","content":[{"type":"input_text","text":"hi"}]},{"role":"assistant","content":[{"type":"output_text","text":"Hello there"}]}],"stream":true}
    );
}

test "buildBody emits an empty input array for no messages" {
    try expectBody(.{ .model = "gpt-5", .msgs = &.{} },
        \\{"model":"gpt-5","input":[],"stream":true}
    );
}

test "buildBody escapes text that would break the JSON body" {
    const msgs = [_]Msg{.{ .role = .user, .text = "say \"hi\"\n\tdone \\" }};
    // Expected JSON, spelled with a normal string literal so the expectation
    // does not depend on escape handling inside the `\\` samples above.
    try expectBody(.{ .model = "gpt-5", .msgs = &msgs }, "{\"model\":\"gpt-5\",\"input\":[{\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":\"say \\\"hi\\\"\\n\\tdone \\\\\"}]}],\"stream\":true}");
}

test "buildBody replaces invalid utf8 instead of emitting broken json" {
    const msgs = [_]Msg{.{ .role = .user, .text = &[_]u8{ 'a', 0xff, 'b' } }};
    const got = try buildBody(testing.allocator, .{ .model = "gpt-5", .msgs = &msgs });
    defer testing.allocator.free(got);
    try testing.expect(std.mem.indexOf(u8, got, "\u{fffd}") != null);
    const reparsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, got, .{});
    defer reparsed.deinit();
}

test "dataLine extracts the payload and skips non-data lines" {
    try testing.expectEqualStrings("{}", dataLine("data: {}").?);
    try testing.expectEqualStrings("{}", dataLine("data:{}").?);
    try testing.expectEqualStrings("{}", dataLine("data: {}\r").?);
    try testing.expectEqualStrings("", dataLine("data:").?);
    try testing.expectEqualStrings("", dataLine("data: ").?);
    try testing.expectEqual(@as(?[]const u8, null), dataLine(""));
    try testing.expectEqual(@as(?[]const u8, null), dataLine(": keep-alive"));
    try testing.expectEqual(@as(?[]const u8, null), dataLine("event: response.completed"));
    try testing.expectEqual(@as(?[]const u8, null), dataLine("id: 17"));
    try testing.expectEqual(@as(?[]const u8, null), dataLine("retry: 500"));
}

test "parseEvent text delta emits text" {
    const ev = try parseEvent(testing.allocator, sample_text_delta);
    defer ev.deinit(testing.allocator);
    const text = switch (ev) {
        .text => |t| t,
        else => return error.TestUnexpectedResult,
    };
    try testing.expectEqualStrings("Hello", text);
}

test "parseEvent streams text deltas in order" {
    const first = try parseEvent(testing.allocator, sample_text_delta);
    defer first.deinit(testing.allocator);
    const second = try parseEvent(testing.allocator, sample_text_delta_tail);
    defer second.deinit(testing.allocator);

    var joined: std.ArrayListUnmanaged(u8) = .empty;
    defer joined.deinit(testing.allocator);
    try joined.appendSlice(testing.allocator, switch (first) {
        .text => |t| t,
        else => return error.TestUnexpectedResult,
    });
    try joined.appendSlice(testing.allocator, switch (second) {
        .text => |t| t,
        else => return error.TestUnexpectedResult,
    });
    try testing.expectEqualStrings("Hello there", joined.items);
}

test "parseEvent refusal delta emits text" {
    const ev = try parseEvent(testing.allocator, sample_refusal_delta);
    defer ev.deinit(testing.allocator);
    try testing.expectEqualStrings("I can't help with that.", switch (ev) {
        .text => |t| t,
        else => return error.TestUnexpectedResult,
    });
}

test "parseEvent completed emits status and usage" {
    const ev = try parseEvent(testing.allocator, sample_completed);
    defer ev.deinit(testing.allocator);
    const done = switch (ev) {
        .completed => |c| c,
        else => return error.TestUnexpectedResult,
    };
    try testing.expectEqual(Status.completed, done.status);
    const rendered = try usageText(done.usage);
    defer testing.allocator.free(rendered);
    try testing.expectEqualStrings("317|12|329|256|0", rendered);
}

test "parseEvent incomplete reports an incomplete status with usage" {
    const ev = try parseEvent(testing.allocator, sample_incomplete);
    defer ev.deinit(testing.allocator);
    const done = switch (ev) {
        .completed => |c| c,
        else => return error.TestUnexpectedResult,
    };
    try testing.expectEqual(Status.incomplete, done.status);
    const rendered = try usageText(done.usage);
    defer testing.allocator.free(rendered);
    try testing.expectEqualStrings("42|500|542|0|0", rendered);
}

test "parseEvent derives total_tokens when the API omits it" {
    const ev = try parseEvent(testing.allocator,
        \\{"type":"response.completed","response":{"status":"completed","usage":{"input_tokens":8,"output_tokens":2}}}
    );
    defer ev.deinit(testing.allocator);
    const done = switch (ev) {
        .completed => |c| c,
        else => return error.TestUnexpectedResult,
    };
    const rendered = try usageText(done.usage);
    defer testing.allocator.free(rendered);
    try testing.expectEqualStrings("8|2|10|0|0", rendered);
}

test "parseEvent failed emits the server message" {
    const ev = try parseEvent(testing.allocator, sample_failed);
    defer ev.deinit(testing.allocator);
    try testing.expectEqualStrings("The model returned an unexpected response.", switch (ev) {
        .err => |m| m,
        else => return error.TestUnexpectedResult,
    });
}

test "parseEvent error emits the error message" {
    const ev = try parseEvent(testing.allocator, sample_error);
    defer ev.deinit(testing.allocator);
    try testing.expectEqualStrings("Rate limit reached for gpt-5", switch (ev) {
        .err => |m| m,
        else => return error.TestUnexpectedResult,
    });
}

test "parseEvent ignores known types it does not surface" {
    const cases = [_]struct { ev_type: []const u8, payload: []const u8 }{
        .{ .ev_type = "response.created", .payload = sample_created },
        .{ .ev_type = "response.in_progress", .payload = sample_in_progress },
        .{ .ev_type = "response.output_item.added", .payload = sample_output_item_added },
        .{ .ev_type = "response.output_text.done", .payload = sample_text_done },
        .{ .ev_type = "ping", .payload = sample_ping },
    };
    for (cases) |c| try expectIgnored(c.ev_type, c.payload);
}

test "parseEvent ignores a type it has never seen" {
    try expectIgnored("response.something.new", sample_future_type);
}

test "parseEvent rejects malformed json" {
    try testing.expectError(
        error.MalformedJson,
        parseEvent(testing.allocator, "{\"type\":\"response.output_text.delta\","),
    );
    try testing.expectError(error.MalformedJson, parseEvent(testing.allocator, "not json at all"));
    try testing.expectError(error.MalformedJson, parseEvent(testing.allocator, ""));
}

test "parseEvent rejects an event with no type" {
    try testing.expectError(
        error.MissingEventType,
        parseEvent(testing.allocator, "{\"delta\":\"Hello\"}"),
    );
    try testing.expectError(
        error.MissingEventType,
        parseEvent(testing.allocator, "{\"type\":null}"),
    );
}

test "parseEvent rejects fields of the wrong type" {
    try testing.expectError(
        error.MalformedJson,
        parseEvent(testing.allocator, "{\"type\":\"response.output_text.delta\",\"delta\":42}"),
    );
    try testing.expectError(
        error.MalformedJson,
        parseEvent(testing.allocator, "{\"type\":\"response.completed\",\"response\":[]}"),
    );
}

test "parseEvent rejects a terminal event missing its payload" {
    try testing.expectError(
        error.MalformedJson,
        parseEvent(testing.allocator, "{\"type\":\"response.completed\",\"response\":{}}"),
    );
    try testing.expectError(
        error.MalformedJson,
        parseEvent(testing.allocator, "{\"type\":\"response.failed\"}"),
    );
    try testing.expectError(
        error.MalformedJson,
        parseEvent(testing.allocator, "{\"type\":\"response.failed\",\"response\":{\"error\":{}}}"),
    );
    try testing.expectError(
        error.MalformedJson,
        parseEvent(testing.allocator, "{\"type\":\"error\",\"code\":\"server_error\"}"),
    );
}

test "parseEvent rejects a text delta with no delta" {
    try testing.expectError(
        error.MalformedJson,
        parseEvent(testing.allocator, "{\"type\":\"response.output_text.delta\",\"item_id\":\"msg_1\"}"),
    );
}

test "a full recorded stream yields text then one terminal event" {
    const stream = [_][]const u8{
        sample_created,
        sample_in_progress,
        sample_output_item_added,
        sample_text_delta,
        sample_text_delta_tail,
        sample_text_done,
        sample_completed,
    };

    var text: std.ArrayListUnmanaged(u8) = .empty;
    defer text.deinit(testing.allocator);
    var usage: ?Usage = null;
    var status: ?Status = null;
    var ignored_count: usize = 0;

    for (stream) |payload| {
        const ev = try parseEvent(testing.allocator, payload);
        defer ev.deinit(testing.allocator);
        switch (ev) {
            .text => |t| try text.appendSlice(testing.allocator, t),
            .completed => |c| {
                try testing.expect(usage == null);
                usage = c.usage;
                status = c.status;
            },
            .ignored => ignored_count += 1,
            .err => return error.TestUnexpectedResult,
        }
    }

    try testing.expectEqualStrings("Hello there", text.items);
    try testing.expectEqual(@as(usize, 4), ignored_count);
    try testing.expectEqual(Status.completed, status.?);
    const rendered = try usageText(usage.?);
    defer testing.allocator.free(rendered);
    try testing.expectEqualStrings("317|12|329|256|0", rendered);
}

// ── P-20: the pi-ai 1.4.0 dialect constants ────────────────────────────

test "PI140-P20-responses-output-floor" {
    try testing.expectEqual(@as(u32, 16), floorOutputTokens(0));
    try testing.expectEqual(@as(u32, 16), floorOutputTokens(8));
    try testing.expectEqual(@as(u32, 16), floorOutputTokens(16));
    try testing.expectEqual(@as(u32, 4096), floorOutputTokens(4096));
}

test "PI140-P20-responses-chatgpt-signin" {
    // Only OpenAI's own endpoint, only without an `sk-` key.
    try testing.expect(isChatGPTSignIn("openai", "https://api.openai.com/v1", "eyJhbGciOiJSUzI1NiJ9"));
    try testing.expect(!isChatGPTSignIn("openai", "https://api.openai.com/v1", "sk-live"));
    try testing.expect(!isChatGPTSignIn("openai", "https://api.openai.com/v1", null));
    try testing.expect(!isChatGPTSignIn("openai", "https://example.test/v1", "eyJhbGciOiJSUzI1NiJ9"));
    try testing.expect(!isChatGPTSignIn("azure", "https://api.openai.com/v1", "eyJhbGciOiJSUzI1NiJ9"));
}

test "PI140-P20-responses-cache-key-clamp" {
    try testing.expectEqualStrings("abc", clampPromptCacheKey("abc"));
    const long = "0123456789012345678901234567890123456789012345678901234567890123456789";
    try testing.expectEqual(@as(usize, 64), clampPromptCacheKey(long).len);
    // Code points, not bytes: 65 two-byte characters clamp to 64 characters (128 bytes).
    var buf: [130]u8 = undefined;
    for (0..65) |i| {
        buf[i * 2] = 0xc3;
        buf[i * 2 + 1] = 0xa9;
    }
    try testing.expectEqual(@as(usize, 128), clampPromptCacheKey(&buf).len);
}
