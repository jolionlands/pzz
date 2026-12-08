//! Replay of Pi 1.4.0's `pi-messages` writer (`pi-ai/dist/api/pi-messages.js`).
//!
//! `p29_pi_messages_reference.json` holds, for six transcripts, the request Pi's
//! own `stream()` handed to `fetch`: the url, the header record and the body
//! bytes exactly as pi-messages produced them. The fixture was captured by
//! running the shipped module under node with a fetch stub (the case's own
//! model/context/options); the provenance sibling records the sources and their
//! hashes. Nothing here re-derives Pi's bytes.
//!
//! The user agent is the one field pz cannot reproduce byte for byte: Pi names
//! its runtime (`node/v24.14.1`) where pz names the Zig toolchain, so the
//! detailed `User-Agent` is compared by product, platform and arch and the
//! runtime slot is required to be pz's own. The platform and arch slots name the
//! host this build runs on, not the host the fixture was captured on: Pi fills
//! them from `process.platform`/`process.arch`, which are `win32`/`x64` on
//! Windows and `linux`/`x64` here. Every other header, the url and the whole
//! body are compared byte for byte.
const std = @import("std");
const testing = std.testing;
const api = @import("api.zig");
const models_json = @import("models_json.zig");
const pi_messages = @import("pi_messages.zig");
const pi_identity = @import("identity.zig");
const providers = @import("../providers.zig");

const fixture_text = @embedFile("p29_pi_messages_reference.json");
const case_count: usize = 6;

const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;
const Allocator = std.mem.Allocator;

// ---- small JSON helpers -----------------------------------------------------------------------

fn strOf(o: ObjectMap, key: []const u8) ?[]const u8 {
    const v = o.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn intOf(o: ObjectMap, key: []const u8) ?i64 {
    const v = o.get(key) orelse return null;
    return switch (v) {
        .integer => |i| i,
        else => null,
    };
}

fn boolOf(o: ObjectMap, key: []const u8) ?bool {
    const v = o.get(key) orelse return null;
    return if (v == .bool) v.bool else null;
}

/// `JSON.stringify(value)`: the projection Pi keeps for arguments and details.
fn compact(a: Allocator, value: Value) ![]u8 {
    return std.json.Stringify.valueAlloc(a, value, .{});
}

// ---- fixture -> pz request --------------------------------------------------------------------

fn decodeMessage(a: Allocator, o: ObjectMap) !api.Msg {
    const role = strOf(o, "role") orelse return error.TestUnexpectedResult;
    const timestamp = intOf(o, "timestamp") orelse 0;
    if (std.mem.eql(u8, role, "system")) {
        const content = strOf(o, "content") orelse "";
        const parts = try a.alloc(api.Part, if (content.len > 0) 1 else 0);
        if (content.len > 0) parts[0] = .{ .text = content };
        var sections: []const api.Section = &.{};
        if (o.get("sections")) |sv| {
            const map = sv.object;
            const filled = try a.alloc(api.Section, map.count());
            var i: usize = 0;
            var it = map.iterator();
            while (it.next()) |entry| : (i += 1) {
                filled[i] = .{
                    .name = entry.key_ptr.*,
                    .text = if (entry.value_ptr.* == .string) entry.value_ptr.string else null,
                };
            }
            sections = filled;
        }
        var added: []const api.Tool = &.{};
        if (o.get("toolsAdded")) |tv| {
            const items = tv.array.items;
            const tools = try a.alloc(api.Tool, items.len);
            for (items, tools) |item, *dst| {
                const t = item.object;
                dst.* = .{
                    .name = strOf(t, "name").?,
                    .desc = strOf(t, "description") orelse "",
                    .schema = try compact(a, t.get("parameters").?),
                };
            }
            added = tools;
        }
        var removed: []const api.ToolRef = &.{};
        if (o.get("toolsRemoved")) |tv| {
            const items = tv.array.items;
            const refs = try a.alloc(api.ToolRef, items.len);
            for (items, refs) |item, *dst| dst.* = .{ .name = strOf(item.object, "name").? };
            removed = refs;
        }
        return .{
            .role = .system,
            .parts = parts,
            .sections = sections,
            .tools_added = added,
            .tools_removed = removed,
            .timestamp_ms = timestamp,
        };
    }
    if (std.mem.eql(u8, role, "user")) {
        const blocks = o.get("content").?.array.items;
        var parts: std.ArrayList(api.Part) = .empty;
        for (blocks) |block| {
            const b = block.object;
            const kind = strOf(b, "type").?;
            if (std.mem.eql(u8, kind, "text")) {
                try parts.append(a, .{ .text = strOf(b, "text").? });
            } else if (std.mem.eql(u8, kind, "image")) {
                try parts.append(a, .{ .image = .{ .mime_type = strOf(b, "mimeType").?, .data = strOf(b, "data").? } });
            }
        }
        return .{ .role = .user, .parts = try parts.toOwnedSlice(a), .at_ms = timestamp };
    }
    if (std.mem.eql(u8, role, "assistant")) {
        const blocks = o.get("content").?.array.items;
        const content = try a.alloc(api.PiContent, blocks.len);
        for (blocks, content) |block, *dst| {
            const b = block.object;
            const kind = strOf(b, "type").?;
            if (std.mem.eql(u8, kind, "text")) {
                dst.* = .{ .text = strOf(b, "text").? };
            } else if (std.mem.eql(u8, kind, "thinking")) {
                dst.* = .{ .thinking = .{ .text = strOf(b, "thinking").?, .signature = strOf(b, "thinkingSignature") } };
            } else if (std.mem.eql(u8, kind, "toolCall")) {
                dst.* = .{ .tool_call = .{ .call = .{
                    .id = strOf(b, "id").?,
                    .name = strOf(b, "name").?,
                    .args = try compact(a, b.get("arguments").?),
                } } };
            } else return error.TestUnexpectedResult;
        }
        var snapshot = api.PiAssistant{
            .api = strOf(o, "api").?,
            .provider = strOf(o, "provider").?,
            .model = strOf(o, "model").?,
            .content = content,
            .stop_reason = stopReasonOf(strOf(o, "stopReason") orelse "stop"),
            .usage = null,
            .error_message = strOf(o, "errorMessage"),
        };
        if (o.get("usage")) |uv| {
            const u = uv.object;
            snapshot.usage = .{
                .in_tok = @intCast(intOf(u, "input") orelse 0),
                .out_tok = @intCast(intOf(u, "output") orelse 0),
                .cache_read = @intCast(intOf(u, "cacheRead") orelse 0),
                .cache_write = @intCast(intOf(u, "cacheWrite") orelse 0),
                .tot_tok = @intCast(intOf(u, "totalTokens") orelse 0),
            };
        }
        const owner = try a.create(api.PiAssistant);
        owner.* = snapshot;
        return .{ .role = .assistant, .parts = &.{}, .pi_assistant = owner, .at_ms = timestamp };
    }
    if (std.mem.eql(u8, role, "toolResult")) {
        const blocks = o.get("content").?.array.items;
        var output: std.ArrayList(u8) = .empty;
        for (blocks) |block| {
            const b = block.object;
            if (std.mem.eql(u8, strOf(b, "type") orelse "", "text")) try output.appendSlice(a, strOf(b, "text") orelse "");
        }
        const parts = try a.alloc(api.Part, 1);
        parts[0] = .{ .tool_result = .{
            .id = strOf(o, "toolCallId").?,
            .output = try output.toOwnedSlice(a),
            .is_err = boolOf(o, "isError") orelse false,
            .details_json = if (o.get("details")) |d| try compact(a, d) else null,
        } };
        return .{ .role = .tool, .parts = parts, .at_ms = timestamp };
    }
    return error.TestUnexpectedResult;
}

fn stopReasonOf(name: []const u8) api.StopReason {
    if (std.mem.eql(u8, name, "stop")) return .done;
    if (std.mem.eql(u8, name, "length")) return .max_out;
    if (std.mem.eql(u8, name, "toolUse")) return .tool;
    if (std.mem.eql(u8, name, "aborted")) return .canceled;
    return .err;
}

const Decoded = struct {
    spec: pi_messages.Spec,
    request: api.Request,
    opts: pi_messages.Options,
    identity: pi_messages.Identity,
    extra: []const pi_messages.Header,
    debug: bool,
};

fn decodeCase(a: Allocator, case: ObjectMap) !Decoded {
    const model = case.get("model").?.object;
    const spec: pi_messages.Spec = .{
        .id = strOf(model, "id").?,
        .provider = strOf(model, "provider").?,
        .api = strOf(model, "api").?,
        .base_url = strOf(model, "baseUrl").?,
    };
    const items = case.get("context").?.object.get("messages").?.array.items;
    const msgs = try a.alloc(api.Msg, items.len);
    for (items, msgs) |item, *dst| dst.* = try decodeMessage(a, item.object);

    var opts: pi_messages.Options = .{};
    if (case.get("options")) |ov| {
        const o = ov.object;
        if (o.get("temperature")) |t| {
            const value: f32 = switch (t) {
                .float => |f| @floatCast(f),
                .integer => |i| @floatFromInt(i),
                else => 0,
            };
            opts.temperature = value;
        }
        if (o.get("maxTokens")) |v| {
            const max_tokens: u64 = @intCast(v.integer);
            opts.max_tokens = max_tokens;
        }
        opts.reasoning = strOf(o, "reasoning");
        if (strOf(o, "cacheRetention")) |r| {
            opts.cache_retention = if (std.mem.eql(u8, r, "long")) .long else if (std.mem.eql(u8, r, "short")) .short else .none;
        }
        opts.session_id = strOf(o, "sessionId");
        if (o.get("toolChoice")) |tcv| {
            opts.tool_choice = switch (tcv) {
                .string => |s| pi_messages.ToolChoice{ .name = s },
                .object => |m| pi_messages.ToolChoice{ .tool = strOf(m, "name").? },
                else => null,
            };
        }
    }
    if (case.get("env")) |ev| opts.env_cache_retention = strOf(ev.object, "PI_CACHE_RETENTION");

    var identity: pi_messages.Identity = .{};
    // The oracle records an absent identity as null, not as a missing key.
    if (case.get("identity")) |iv| {
        switch (iv) {
            .object => |o| {
                if (o.get("userAgent")) |ua| identity.user_agent = switch (ua) {
                    .string => |s| if (std.mem.eql(u8, s, "short")) pi_messages.UserAgent{ .short = {} } else pi_messages.UserAgent{ .detailed = {} },
                    .object => |m| pi_messages.UserAgent{ .custom = strOf(m, "custom").? },
                    else => pi_messages.UserAgent{ .detailed = {} },
                };
                if (o.get("attribution")) |av| {
                    const at = av.object;
                    var categories: []const []const u8 = &.{};
                    if (at.get("categories")) |cv| {
                        const list = cv.array.items;
                        const cats = try a.alloc([]const u8, list.len);
                        for (list, cats) |item, *dst| dst.* = item.string;
                        categories = cats;
                    }
                    identity.attribution = .{
                        .name = strOf(at, "name").?,
                        .url = strOf(at, "url").?,
                        .categories = categories,
                    };
                }
            },
            else => {},
        }
    }

    var extra: []const pi_messages.Header = &.{};
    // The oracle records an absent header set as null, too.
    if (case.get("headers")) |hv| {
        switch (hv) {
            .object => |map| {
                const headers = try a.alloc(pi_messages.Header, map.count());
                var i: usize = 0;
                var it = map.iterator();
                while (it.next()) |entry| : (i += 1) {
                    headers[i] = .{ .name = entry.key_ptr.*, .value = entry.value_ptr.string };
                }
                extra = headers;
            },
            else => {},
        }
    }

    return .{
        .spec = spec,
        .request = .{
            .model = spec.id,
            .provider = spec.provider,
            .msgs = msgs,
            .tools = &.{},
            .session_id = opts.session_id,
        },
        .opts = opts,
        .identity = identity,
        .extra = extra,
        .debug = case.get("options") != null and case.get("options").?.object.get("debug") != null,
    };
}

// ---- header comparison ------------------------------------------------------------------------

/// Every header Pi wrote is on the request, in Pi's order, with Pi's spelling.
/// `User-Agent` keeps Pi's product, platform and arch, and names pz's runtime.
///
/// Pi builds the detailed `User-Agent` as
/// `pi/<version> (<platform>; <runtime>; <arch>)` from `process.platform` and
/// `process.arch` (pi-ai 1.4.0 `utils/identity.js` `formatUserAgent`), so the
/// fixture captured on a Linux node names `linux` while a Windows build of pz
/// names `win32`. Those two slots are expected to be the host's pi spellings;
/// the product, the punctuation, the field order and every other header are
/// still compared byte for byte. The runtime slot is the one field pz cannot
/// reproduce — Pi names `node/v24.14.1`, pz its Zig toolchain — so it is only
/// required to name a `zig/` build.
fn expectHeaders(expected: ObjectMap, got: []const pi_messages.Header) !void {
    try testing.expectEqual(expected.count(), got.len);
    var i: usize = 0;
    var it = expected.iterator();
    while (it.next()) |entry| : (i += 1) {
        try testing.expectEqualStrings(entry.key_ptr.*, got[i].name);
        const want = entry.value_ptr.string;
        if (std.mem.eql(u8, entry.key_ptr.*, "User-Agent") and std.mem.startsWith(u8, want, "pi/1.4.0 (")) {
            // `pi/<version> (<platform>; <runtime>; <arch>)`: Pi's runtime is node, pz's the toolchain.
            const open = std.mem.indexOfScalar(u8, want, '(') orelse return error.TestUnexpectedResult;
            const close = std.mem.lastIndexOfScalar(u8, want, ')') orelse return error.TestUnexpectedResult;
            var fields = std.mem.splitSequence(u8, want[open + 1 .. close], "; ");
            _ = fields.next() orelse return error.TestUnexpectedResult;
            _ = fields.next() orelse return error.TestUnexpectedResult;
            _ = fields.next() orelse return error.TestUnexpectedResult;
            // Pi writes exactly three fields; the fixture must be the shape this
            // comparison understands, and the host values replace two of them.
            try testing.expect(fields.next() == null);

            const got_open = std.mem.indexOfScalar(u8, got[i].value, '(') orelse return error.TestUnexpectedResult;
            const got_close = std.mem.lastIndexOfScalar(u8, got[i].value, ')') orelse return error.TestUnexpectedResult;
            // The value ends at the closing parenthesis, so nothing trails it.
            try testing.expectEqual(got[i].value.len, got_close + 1);
            // The product is byte for byte Pi's.
            try testing.expectEqualStrings(want[0..open], got[i].value[0..got_open]);
            var got_fields = std.mem.splitSequence(u8, got[i].value[got_open + 1 .. got_close], "; ");
            // The platform is Pi's `process.platform` spelling of this host, not
            // of the machine the fixture was captured on: `linux` here, `win32`
            // on a Windows run.
            try testing.expectEqualStrings(pi_identity.platformDescription(), got_fields.next() orelse return error.TestUnexpectedResult);
            const runtime = got_fields.next() orelse return error.TestUnexpectedResult;
            try testing.expect(std.mem.startsWith(u8, runtime, "zig/"));
            // And the arch is this host's `process.arch` spelling.
            try testing.expectEqualStrings(pi_identity.archDescription(), got_fields.next() orelse return error.TestUnexpectedResult);
            try testing.expect(got_fields.next() == null);
        } else {
            try testing.expectEqualStrings(want, got[i].value);
        }
    }
}

fn expectCase(a: Allocator, case: ObjectMap) !void {
    const decoded = try decodeCase(a, case);
    const built = try pi_messages.request(a, decoded.request, decoded.spec, decoded.opts, "test-key", decoded.identity, decoded.extra, decoded.debug);
    const expected = case.get("expected").?.object;
    try testing.expectEqualStrings(strOf(expected, "url").?, built.url);
    try expectHeaders(expected.get("headers").?.object, built.headers);
    try testing.expectEqualStrings(strOf(expected, "body").?, built.body);
}

// ---- the tests --------------------------------------------------------------------------------

test "PI140-P29-pi-messages-writer: every captured request replays byte for byte" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const doc = try std.json.parseFromSliceLeaky(Value, a, fixture_text, .{});
    const cases = doc.object.get("cases").?.array.items;
    try testing.expectEqual(case_count, cases.len);
    var seen: usize = 0;
    for (cases) |case| {
        try expectCase(a, case.object);
        seen += 1;
    }
    try testing.expectEqual(case_count, seen);
}

test "PI140-P29-pi-messages-body-shape: the body is {model, context, options} with pi's option order" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const doc = try std.json.parseFromSliceLeaky(Value, a, fixture_text, .{});
    const cases = doc.object.get("cases").?.array.items;

    // Every case: exactly three top-level keys, in Pi's order, and the context
    // holds only `messages` (the transcript after normalizeContext).
    for (cases) |case| {
        const decoded = try decodeCase(a, case.object);
        const built = try pi_messages.request(a, decoded.request, decoded.spec, decoded.opts, "k", decoded.identity, decoded.extra, decoded.debug);
        const body = try std.json.parseFromSliceLeaky(Value, a, built.body, .{});
        try testing.expectEqual(@as(usize, 3), body.object.count());
        var it = body.object.iterator();
        try testing.expectEqualStrings("model", it.next().?.key_ptr.*);
        try testing.expectEqualStrings("context", it.next().?.key_ptr.*);
        try testing.expectEqualStrings("options", it.next().?.key_ptr.*);
        const context = body.object.get("context").?.object;
        try testing.expectEqual(@as(usize, 1), context.count());
        try testing.expect(context.get("messages") != null);
        try testing.expectEqualStrings(decoded.spec.id, body.object.get("model").?.string);
    }

    // The full case carries the six options in Pi's insertion order...
    {
        const decoded = try decodeCase(a, cases[0].object);
        const built = try pi_messages.request(a, decoded.request, decoded.spec, decoded.opts, "k", decoded.identity, decoded.extra, decoded.debug);
        const body = try std.json.parseFromSliceLeaky(Value, a, built.body, .{});
        const opts = body.object.get("options").?.object;
        var it = opts.iterator();
        try testing.expectEqualStrings("temperature", it.next().?.key_ptr.*);
        try testing.expectEqualStrings("maxTokens", it.next().?.key_ptr.*);
        try testing.expectEqualStrings("reasoning", it.next().?.key_ptr.*);
        try testing.expectEqualStrings("cacheRetention", it.next().?.key_ptr.*);
        try testing.expectEqualStrings("sessionId", it.next().?.key_ptr.*);
        try testing.expectEqualStrings("toolChoice", it.next().?.key_ptr.*);
        try testing.expectEqualStrings("tool", opts.get("toolChoice").?.object.get("type").?.string);
        try testing.expectEqualStrings("read", opts.get("toolChoice").?.object.get("name").?.string);
    }

    // ...and an unset option is absent, not null (`JSON.stringify` drops undefined).
    {
        const body = cases[1].object.get("expected").?.object.get("body").?.string;
        try testing.expect(std.mem.indexOf(u8, body, "\"options\":{}") != null);
    }

    // The cache retention is the caller's value or the legacy PI_CACHE_RETENTION=long opt-in.
    {
        const body = cases[2].object.get("expected").?.object.get("body").?.string;
        try testing.expect(std.mem.indexOf(u8, body, "\"cacheRetention\":\"long\"") != null);
    }
    try testing.expectEqual(pi_messages.CacheRetention.long, (pi_messages.Options{ .env_cache_retention = "long" }).resolvedCacheRetention().?);
    try testing.expect((pi_messages.Options{ .env_cache_retention = "short" }).resolvedCacheRetention() == null);
    try testing.expectEqual(pi_messages.CacheRetention.none, (pi_messages.Options{ .cache_retention = .none, .env_cache_retention = "long" }).resolvedCacheRetention().?);
}

// Pi's agent loop declares the request's executable tools on the transcript's
// pending system message (`declareToolChanges` -> `withToolChanges`), so the
// head pz sends for a request whose tool list lives outside the messages is the
// head plus `toolsAdded`, appended after `timestamp`.
test "PI140-P29-pi-messages-tools: the request's tool list declares in the leading system message" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const read_tool: api.Tool = .{
        .name = "read",
        .desc = "Read a file",
        .schema = "{\"type\": \"object\", \"properties\": {\"path\": {\"type\": \"string\"}}, \"required\": [\"path\"]}",
    };
    const head: api.Msg = .{
        .role = .system,
        .parts = &.{},
        .sections = &.{.{ .name = "env", .text = "<env/>" }},
        .timestamp_ms = 0,
    };
    const user: api.Msg = .{ .role = .user, .parts = &.{.{ .text = "hi" }}, .at_ms = 5 };
    const spec: pi_messages.Spec = .{ .id = "m", .provider = "acme", .base_url = "https://gw.example.com/v1" };

    // With a head: one system message, and it declares the tools.
    {
        const req: api.Request = .{ .model = "m", .provider = "acme", .msgs = &.{ head, user }, .tools = &.{read_tool} };
        const built = try pi_messages.request(a, req, spec, .{}, "k", .{}, &.{}, false);
        try testing.expectEqualStrings("https://gw.example.com/v1/messages", built.url);
        const body = try std.json.parseFromSliceLeaky(Value, a, built.body, .{});
        const messages = body.object.get("context").?.object.get("messages").?.array.items;
        try testing.expectEqual(@as(usize, 2), messages.len);
        try testing.expectEqualStrings("system", messages[0].object.get("role").?.string);
        try testing.expectEqualStrings("", messages[0].object.get("content").?.string);
        try testing.expectEqualStrings("<env/>", messages[0].object.get("sections").?.object.get("env").?.string);
        try testing.expectEqual(@as(i64, 0), messages[0].object.get("timestamp").?.integer);
        const added = messages[0].object.get("toolsAdded").?.array.items;
        try testing.expectEqual(@as(usize, 1), added.len);
        try testing.expectEqualStrings("read", added[0].object.get("name").?.string);
        try testing.expectEqualStrings("Read a file", added[0].object.get("description").?.string);
        // The schema is `JSON.parse`d and `JSON.stringify`d, as pi's `toToolDeclaration` does.
        try testing.expect(std.mem.indexOf(u8, built.body, "\"parameters\":{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}},\"required\":[\"path\"]}") != null);
    }

    // Without a head: the tool-only head pi's `declareToolChanges` inserts, with
    // the tools after the timestamp.
    {
        const req: api.Request = .{ .model = "m", .provider = "acme", .msgs = &.{user}, .tools = &.{read_tool} };
        const built = try pi_messages.request(a, req, spec, .{}, "k", .{}, &.{}, false);
        const body = try std.json.parseFromSliceLeaky(Value, a, built.body, .{});
        const messages = body.object.get("context").?.object.get("messages").?.array.items;
        try testing.expectEqual(@as(usize, 2), messages.len);
        try testing.expectEqualStrings("system", messages[0].object.get("role").?.string);
        try testing.expectEqualStrings("", messages[0].object.get("content").?.string);
        try testing.expect(messages[0].object.get("toolsAdded") != null);
        try testing.expect(std.mem.indexOf(u8, built.body, "\"content\":\"\",\"timestamp\":0,\"toolsAdded\":[") != null);
    }

    // A legacy assistant turn (no retained snapshot) still writes one message with
    // its thinking, text and tool call in one block list.
    {
        const assistant: api.Msg = .{
            .role = .assistant,
            .parts = &.{
                .{ .tool_call = .{ .id = "c1", .name = "read", .args = "{ \"path\": \"a.txt\" }" } },
            },
            .thinking = &.{.{ .text = "hm" }},
            .at_ms = 6,
        };
        const req: api.Request = .{ .model = "m", .provider = "acme", .msgs = &.{ user, assistant } };
        const built = try pi_messages.request(a, req, spec, .{}, "k", .{}, &.{}, false);
        try testing.expect(std.mem.indexOf(u8, built.body,
            "{\"role\":\"assistant\",\"content\":[{\"type\":\"thinking\",\"thinking\":\"hm\"},{\"type\":\"toolCall\",\"id\":\"c1\",\"name\":\"read\",\"arguments\":{\"path\":\"a.txt\"}}],\"api\":\"pi-messages\",\"provider\":\"acme\",\"model\":\"m\",\"usage\":") != null);
        try testing.expect(std.mem.indexOf(u8, built.body, "\"arguments\":{\"path\":\"a.txt\"}") != null);
    }
}

test "PI140-P29-pi-messages-request: a Pi profile naming api pi-messages builds a request" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const config_text =
        \\{"providers":{"gateway":{"baseUrl":"https://gateway.example.com/v1","api":"pi-messages","models":[{"id":"gateway-one"}]}}}
    ;
    var cfg = try models_json.parse(a, config_text);
    defer cfg.deinit();
    const provider = cfg.get("gateway") orelse return error.TestUnexpectedResult;
    var target = (try models_json.resolveModelTarget(a, provider, "gateway-one")) orelse return error.TestUnexpectedResult;
    defer target.deinit(a);

    try testing.expectEqual(models_json.Api.pi_messages, target.api);
    try testing.expectEqualStrings("pi-messages", target.api.dialectId());

    // The registry row is open and it is a chat dialect, so the Pi chat gate
    // admits it for a different reason than a classifier row would: `kind`,
    // not just `writer`...
    try testing.expect(target.api.hasPiWriter());
    try testing.expect(target.api.streamsPiChat());
    // The refusal name is a global the gate writes when it refuses: clear it
    // first, so the check below is about this admission and not about a
    // refusal another test made earlier in the same process.
    models_json.refused_dialect = null;
    defer models_json.refused_dialect = null;
    try target.api.requirePi();
    try testing.expect(models_json.lastRefusedDialect() == null);

    // ...because the row names the module the provider registry exports.
    var rowed = false;
    for (models_json.dialects) |dialect| {
        if (dialect.api != .pi_messages) continue;
        rowed = true;
        try testing.expectEqualStrings("pi_messages", dialect.writer.?);
    }
    try testing.expect(rowed);
    try testing.expect(@hasDecl(providers, "pi_messages"));

    // And a Pi profile request for that target builds pi's request.
    const spec = pi_messages.specFromTarget(provider.name, "gateway-one", target);
    try testing.expectEqualStrings("pi-messages", spec.api);
    const req: api.Request = .{
        .model = spec.id,
        .provider = spec.provider,
        .msgs = &.{.{ .role = .user, .parts = &.{.{ .text = "hi" }}, .at_ms = 1 }},
    };
    const built = try pi_messages.request(a, req, spec, .{}, "sk-test", .{}, &.{}, false);
    try testing.expectEqualStrings("https://gateway.example.com/v1/messages", built.url);
    try testing.expectEqualStrings(
        \\{"model":"gateway-one","context":{"messages":[{"role":"user","content":[{"type":"text","text":"hi"}],"timestamp":1}]},"options":{}}
    , built.body);
    try testing.expectEqual(@as(usize, 4), built.headers.len);
    try testing.expectEqualStrings("User-Agent", built.headers[0].name);
    try testing.expect(std.mem.startsWith(u8, built.headers[0].value, "pi/1.4.0 ("));
    try testing.expectEqualStrings("authorization", built.headers[1].name);
    try testing.expectEqualStrings("Bearer sk-test", built.headers[1].value);
    try testing.expectEqualStrings("accept", built.headers[2].name);
    try testing.expectEqualStrings("text/event-stream", built.headers[2].value);
    try testing.expectEqualStrings("content-type", built.headers[3].name);
    try testing.expectEqualStrings("application/json", built.headers[3].value);
}
