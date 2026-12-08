//! P-27: pz's `openai-codex-responses` writer against Pi 1.4.0's own output.
//!
//! `codex_140_reference.json` is what Pi 1.4.0's shipped writer produced: its
//! `stream()` was run under node with a fake `fetch`, so the recorded bodies are
//! the bytes Pi sent and the recorded assistant content is what Pi's own
//! decoder made of the SSE stream. The provenance is in the sibling
//! `codex_140_reference.json.provenance.json`.
//!
//! Every case is replayed here: the same transcript, the same model settings
//! and the same request options, through pz's writer. The request bodies are
//! compared byte for byte — the field order is part of the wire shape Pi's
//! writer produces.
const std = @import("std");
const testing = std.testing;
const providers = @import("api.zig");
const codex = @import("codex.zig");
const models_json = @import("models_json.zig");

const reference_text = @embedFile("codex_140_reference.json");
const reference_sha = "8664ad6eb547e1cdc1172ce1f3e984dbc47d0329ae23c47641cbd663e7682835";
const reference_cases: usize = 8;

const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;
const Allocator = std.mem.Allocator;

fn parseValue(a: Allocator, text: []const u8) !Value {
    return std.json.parseFromSliceLeaky(Value, a, text, .{});
}

fn strOf(o: ObjectMap, key: []const u8) ?[]const u8 {
    const v = o.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

/// The fixture's case with this name.
fn caseBody(ar: Allocator, name: []const u8) ![]const u8 {
    const root = try parseValue(ar, reference_text);
    const recorded = root.object.get("cases").?.array.items;
    for (recorded) |c| {
        if (std.mem.eql(u8, strOf(c.object, "case").?, name)) {
            return strOf(c.object, "request_body").?;
        }
    }
    return error.CaseNotFound;
}

// ---- the model settings of the fixture -----------------------------------

/// pi's `thinkingLevelMap` with `off: null`: thinking cannot be switched off.
fn mapOffNull() models_json.ThinkingLevelMap {
    var m: models_json.ThinkingLevelMap = .{};
    m.off = .unsupported;
    m.minimal = .{ .value = "minimal" };
    m.low = .{ .value = "low" };
    m.medium = .{ .value = "medium" };
    m.high = .{ .value = "high" };
    return m;
}

/// pi's `thinkingLevelMap` without an `off` entry: the writer sends "none".
fn mapOffNone() models_json.ThinkingLevelMap {
    var m: models_json.ThinkingLevelMap = .{};
    m.minimal = .{ .value = "minimal" };
    m.low = .{ .value = "low" };
    m.medium = .{ .value = "medium" };
    m.high = .{ .value = "high" };
    return m;
}

const model_id = "gpt-5.5-codex";

fn baseSpec(map: models_json.ThinkingLevelMap) codex.Spec {
    return .{
        .model = model_id,
        .provider = "openai-codex",
        .api = "openai-codex-responses",
        .reasoning = true,
        .thinking_level_map = map,
    };
}

// ---- the transcripts of the fixture --------------------------------------

const read_tool = providers.Tool{
    .name = "read",
    .desc = "Read a file.",
    .schema =
    \\{"type":"object","properties":{"path":{"type":"string","description":"The path."}},"required":["path"]}
    ,
};

/// The system message of the fixture: the prompt and one named section.
fn systemMessage(a: Allocator) !providers.Msg {
    return .{
        .role = .system,
        .parts = try a.dupe(providers.Part, &.{.{ .text = "You are pi, a coding agent." }}),
        .sections = try a.dupe(providers.Section, &.{.{ .name = "rules", .text = "Be brief." }}),
    };
}

/// The prompt alone: the tool transcript of the fixture has no sections.
fn plainSystemMessage(a: Allocator) !providers.Msg {
    return .{
        .role = .system,
        .parts = try a.dupe(providers.Part, &.{.{ .text = "You are pi, a coding agent." }}),
    };
}

/// The same prompt with the tool set pi folds into the leading system message.
fn systemMessageWithTools(a: Allocator) !providers.Msg {
    return .{
        .role = .system,
        .parts = try a.dupe(providers.Part, &.{.{ .text = "You are pi, a coding agent." }}),
        .tools_added = try a.dupe(providers.Tool, &.{read_tool}),
    };
}

fn userMessage(a: Allocator, text: []const u8) !providers.Msg {
    return .{ .role = .user, .parts = try a.dupe(providers.Part, &.{.{ .text = text }}) };
}

/// The assistant turn of the tool transcript: a text block and a tool call.
fn assistantMessage(a: Allocator) !providers.Msg {
    return .{
        .role = .assistant,
        .turn = 1,
        .parts = try a.dupe(providers.Part, &.{
            .{ .text = "Reading it." },
            .{ .tool_call = .{
                .id = "call_abc|fc_item_abc",
                .name = "read",
                .args = "{\"path\":\"a.txt\"}",
            } },
        }),
    };
}

fn toolResultMessage(a: Allocator) !providers.Msg {
    return .{
        .role = .tool,
        .parts = try a.dupe(providers.Part, &.{.{ .tool_result = .{
            .id = "call_abc|fc_item_abc",
            .output = "file body",
        } }}),
    };
}

/// `n` copies of `c` after 60 `s` characters.
fn longSession(a: Allocator, n: usize, c: []const u8) ![]u8 {
    const out = try a.alloc(u8, 60 + n * c.len);
    @memset(out[0..60], 's');
    for (0..n) |i| @memcpy(out[60 + i * c.len ..][0..c.len], c);
    return out;
}

// ---- the replay ----------------------------------------------------------

/// One recorded case: the inputs pi was given and the body it sent.
const Case = struct {
    name: []const u8,
    spec: codex.Spec,
    msgs: []const providers.Msg,
    session_id: ?[]const u8 = "sess-1",
    cache_none: bool = false,
    temp: ?f32 = null,
    thinking: providers.ThinkingMode = .off,
    thinking_budget: u32 = 0,
};

fn cases(ar: Allocator) ![]Case {
    const long_ascii = try ar.alloc(u8, 80);
    @memset(long_ascii, 's');
    const long_unicode = try longSession(ar, 10, "\u{e9}");

    var off_low = baseSpec(mapOffNull());
    off_low.text_verbosity = "high";
    off_low.tool_choice = "required";
    off_low.service_tier = "flex";
    off_low.reasoning_summary = "concise";

    return try ar.dupe(Case, &.{
        .{
            .name = "instructions-fallback",
            .spec = baseSpec(mapOffNull()),
            .msgs = try ar.dupe(providers.Msg, &.{try userMessage(ar, "hello")}),
        },
        .{
            .name = "instructions-from-system",
            .spec = baseSpec(mapOffNull()),
            .msgs = try ar.dupe(providers.Msg, &.{ try systemMessage(ar), try userMessage(ar, "hello") }),
        },
        .{
            .name = "off-none",
            .spec = baseSpec(mapOffNone()),
            .msgs = try ar.dupe(providers.Msg, &.{ try systemMessage(ar), try userMessage(ar, "hello") }),
        },
        .{
            .name = "effort-low",
            .spec = off_low,
            .msgs = try ar.dupe(providers.Msg, &.{ try systemMessage(ar), try userMessage(ar, "hello") }),
            .temp = 0.7,
            .thinking = .budget,
            .thinking_budget = 4096,
        },
        .{
            .name = "cache-none-long-session",
            .spec = baseSpec(mapOffNull()),
            .msgs = try ar.dupe(providers.Msg, &.{ try systemMessage(ar), try userMessage(ar, "hello") }),
            .session_id = long_unicode,
            .cache_none = true,
        },
        .{
            .name = "tool-transcript",
            .spec = baseSpec(mapOffNull()),
            .msgs = try ar.dupe(providers.Msg, &.{
                try plainSystemMessage(ar),
                try userMessage(ar, "read a.txt"),
                try assistantMessage(ar),
                try toolResultMessage(ar),
            }),
        },
        .{
            .name = "tools-and-long-session",
            .spec = baseSpec(mapOffNull()),
            .msgs = try ar.dupe(providers.Msg, &.{ try systemMessageWithTools(ar), try userMessage(ar, "hello") }),
            .session_id = long_ascii,
        },
        .{
            .name = "long-unicode-session",
            .spec = baseSpec(mapOffNull()),
            .msgs = try ar.dupe(providers.Msg, &.{ try systemMessage(ar), try userMessage(ar, "hello") }),
            .session_id = long_unicode,
        },
    });
}

test "PI140-P27-codex-writer: the request body is byte for byte the one pi sent" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();

    const list = try cases(ar);
    try testing.expectEqual(reference_cases, list.len);

    for (list) |c| {
        const want = try caseBody(ar, c.name);
        const req: providers.Request = .{
            .model = model_id,
            .msgs = c.msgs,
            .session_id = c.session_id,
            .cache_none = c.cache_none,
            .opts = .{
                .temp = c.temp,
                .thinking = c.thinking,
                .thinking_budget = c.thinking_budget,
            },
        };
        const got = try codex.buildBody(ar, req, c.spec);
        if (!std.mem.eql(u8, want, got)) {
            std.debug.print("\ncase {s}\n  pi: {s}\n  pz: {s}\n", .{ c.name, want, got });
            return error.BodyMismatch;
        }
    }
}

test "PI140-P27-codex-writer: the fixture is the one this package recorded" {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(reference_text, &digest, .{});
    try testing.expectEqualStrings(reference_sha, &std.fmt.bytesToHex(digest, .lower));

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const root = try parseValue(arena.allocator(), reference_text);
    try testing.expectEqual(@as(usize, reference_cases), root.object.get("cases").?.array.items.len);
}

test "PI140-P27-codex-stream: the SSE stream decodes into pi's text, tool call and usage" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();

    const root = try parseValue(ar, reference_text);
    const sse = strOf(root.object, "sse_body").?;

    var decoder = codex.Decoder.init(ar);
    defer decoder.deinit();

    var text: std.ArrayList(u8) = .empty;
    var call: ?providers.ToolCall = null;
    var usage: ?providers.Usage = null;
    var stop: ?providers.StopReason = null;

    var lines = std.mem.splitScalar(u8, sse, '\n');
    while (lines.next()) |line| {
        const decoded = try decoder.feedLine(line);
        switch (decoded) {
            .none => {},
            .text => |t| try text.appendSlice(ar, t),
            .thinking => |t| try text.appendSlice(ar, t),
            .tool_call => |c| call = c,
            .done => |d| {
                usage = d.usage;
                stop = d.stop;
            },
            .err => |e| {
                std.debug.print("unexpected error event: {s}\n", .{e});
                return error.UnexpectedError;
            },
        }
    }

    // Pi's own decoder produced the text "Hello" and one tool call.
    try testing.expectEqualStrings("Hello", text.items);
    try testing.expect(call != null);
    try testing.expectEqualStrings("call_1|fc_fixture_1", call.?.id);
    try testing.expectEqualStrings("read", call.?.name);
    try testing.expectEqualStrings("{\"path\":\"a.txt\"}", call.?.args);
    // Pi's usage: 21 input, 4 output, 25 total.
    try testing.expectEqual(@as(u64, 21), usage.?.in_tok);
    try testing.expectEqual(@as(u64, 4), usage.?.out_tok);
    try testing.expectEqual(@as(u64, 25), usage.?.tot_tok);
    // A turn that called a tool stops on the tool, the way pi's "toolUse" does.
    try testing.expectEqual(providers.StopReason.tool, stop.?);
}

test "PI140-P27-codex-pi-profile: a profile that names the dialect builds a request" {
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();

    // The models.json entry a Pi profile uses.
    const json =
        \\{"providers":{"codex":{"baseUrl":"https://chatgpt.com/backend-api","api":"openai-codex-responses","models":[{"id":"gpt-5.5-codex"}]}}}
    ;
    var cfg = try models_json.parse(a, json);
    defer cfg.deinit();
    const provider = cfg.get("codex") orelse return error.TestUnexpectedResult;
    var target = (try models_json.resolveModelTarget(a, provider, model_id)) orelse return error.TestUnexpectedResult;
    defer target.deinit(a);

    // The gate is open for this dialect.
    try target.api.requirePi();
    try testing.expectEqual(models_json.Api.openai_codex_responses, target.api);

    // The client the profile builds: the endpoint, the headers and the body.
    var client = try codex.Client.init(a, .{
        .base_url = target.base_url,
        .token = fixture_token,
        .spec = .{
            .model = model_id,
            .reasoning = true,
            .thinking_level_map = mapOffNull(),
        },
    });
    defer client.deinit();

    const prepared = try client.prepare(ar, .{
        .model = model_id,
        .msgs = try ar.dupe(providers.Msg, &.{try userMessage(ar, "hello")}),
        .session_id = "sess-1",
        // The model's map says thinking cannot be switched off; the request
        // asks for no level, which is pi's `reasoningEffort: undefined`.
        .opts = .{ .thinking = .off },
    });
    try testing.expectEqualStrings("chatgpt.com", prepared.uri.host.?.raw);
    try testing.expectEqualStrings("/backend-api/codex/responses", prepared.uri.path.raw);
    try testing.expectEqualStrings("text/event-stream", headerValue(prepared.headers, "accept").?);
    try testing.expectEqualStrings(fixture_account_id, headerValue(prepared.headers, "chatgpt-account-id").?);
    try testing.expectEqualStrings("responses=experimental", headerValue(prepared.headers, "openai-beta").?);
    try testing.expectEqualStrings("sess-1", headerValue(prepared.headers, "session-id").?);
    try testing.expectEqualStrings("sess-1", headerValue(prepared.headers, "x-client-request-id").?);
    try testing.expectEqualStrings(fixture_token, headerValue(prepared.headers, "authorization").?["Bearer ".len..]);
    // The body is pi's body, byte for byte.
    try testing.expectEqualStrings(try caseBody(ar, "instructions-fallback"), prepared.body);
}

fn headerValue(hdrs: []const std.http.Header, name: []const u8) ?[]const u8 {
    for (hdrs) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
    }
    return null;
}

/// The fixture's token: a structurally valid JWT with one account id claim.
/// Not a credential.
const fixture_token = "eyJhbGciOiJSUzI1NiIsInR5cCI6IkpXVCJ9.eyJodHRwczovL2FwaS5vcGVuYWkuY29tL2F1dGgiOnsiY2hhdGdwdF9hY2NvdW50X2lkIjoiNmYxYzBlM2EtNmExZS00YjJmLTljMWQtZml4dHVyZTBhY2N0In19.fixture-signature";
const fixture_account_id = "6f1c0e3a-6a1e-4b2f-9c1d-fixture0acct";
