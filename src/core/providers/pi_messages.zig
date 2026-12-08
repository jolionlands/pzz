//! pi-ai 1.4.0 `pi-messages` request, for a Pi profile run.
//!
//! A port of `dist/api/pi-messages.js` (`stream`, `streamSimple`,
//! `resolveCacheRetention`) and of the identity half of `dist/utils/identity.js`
//! (`formatUserAgent`, `getAttributionHeaders`, `getIdentityHeaders`), over pz's
//! provider `Request`.
//!
//! The request is one POST of `{ model, context, options }` to
//! `<baseUrl>/messages` (pi-ai's own message protocol, spoken by the Radius
//! gateway and by any models.json provider with `"api": "pi-messages"`):
//!
//!   * `model` is `model.id`.
//!   * `context` is `{ messages }`: the pi-ai transcript after
//!     `normalizeContext`, so the prompt and the tool declarations live in the
//!     message list, not in top-level fields. A `.system` message writes
//!     `content`, `sections`, `timestamp` and then `toolsAdded`/`toolsRemoved`,
//!     the field order pi's `declareToolChanges` produces. pz carries the
//!     request's executable tools outside the transcript (`Request.tools`), so
//!     they are declared on the leading system message the way pi's pending
//!     system message declares them; a request with no system message at all
//!     gets the tool-only head `declareToolChanges` inserts, with the tools
//!     after the timestamp.
//!   * `options` has exactly six fields, written in pi's insertion order and
//!     dropped when unset (`JSON.stringify` drops `undefined`): `temperature`,
//!     `maxTokens`, `reasoning`, `cacheRetention`, `sessionId`, `toolChoice`.
//!     There is no clamping: `pi-messages.streamSimple` spreads the caller's
//!     options and never runs `buildBaseOptions`, so `maxTokens` is the
//!     caller's value or nothing at all.
//!
//! Not modelled, and why (see the C.10 report):
//!   * Usage `cost` is zeros. Pi fills it from the model's prices; pz's
//!     `providers.Usage` has no price model, so the accounting half of a
//!     replayed usage is `createEmptyUsage`'s zero record. The counters are the
//!     real ones.
//!   * `responseId`, `providerThinkingLevel`, text signatures and diagnostics
//!     are response-side fields pz does not retain per turn.
//!   * A pz tool result is one text output plus images, so a pi `toolResult`
//!     with several text blocks is not representable; `details` is carried when
//!     pz has `details_json`.
//!   * `onPayload`, `onResponse`, `onProviderStreamEvent` and the SSE reader are
//!     the transport's business, not the writer's.
//!   * The url is pi's `<baseUrl>/messages` (trailing slashes stripped, `?debug=1`
//!     when the debug flag is set) built by concatenation where pi runs
//!     `new URL`, so a base URL that is not already normalised (a default port,
//!     an upper-case host) is sent as written.
//!
//! Every function allocates from `a`; pass an arena.
const std = @import("std");
const builtin = @import("builtin");
const providers = @import("api.zig");
const models_json = @import("models_json.zig");
const jstext = @import("../jstext.zig");
const pi_args = @import("../tools/pi_args.zig");

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

pub const Error = error{ OutOfMemory, InvalidValue, OutputLimit };

/// The internal writers also see the allocating writer's own failure.
const IError = Error || Writer.Error;

fn narrow(err: IError) Error {
    return switch (err) {
        error.WriteFailed => error.OutOfMemory,
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidValue => error.InvalidValue,
        error.OutputLimit => error.OutputLimit,
    };
}

/// pi-ai 1.4.0 `PI_AI_VERSION` (`utils/version.js`): the version in the user agent.
pub const pi_version = "1.4.0";

// ---- identity (utils/identity.js) ---------------------------------------------------------------

pub const Header = struct { name: []const u8, value: []const u8 };

/// pi `ClientAttribution`. `PI_ATTRIBUTION` in pi-ai 1.4.0 is
/// `{ name: "pi", url: "https://pi.dev", categories: ["cli-agent"] }`.
pub const Attribution = struct {
    name: []const u8,
    url: []const u8,
    categories: []const []const u8 = &.{},
};

/// pi `ClientIdentity.userAgent`: `"detailed"`, `"short"`, or `{ custom }`.
pub const UserAgent = union(enum) {
    detailed,
    short,
    custom: []const u8,
};

const native_platform = switch (builtin.os.tag) {
    .linux => "linux",
    .macos => "darwin",
    .windows => "win32",
    .freebsd => "freebsd",
    .openbsd => "openbsd",
    else => "unknown",
};

const native_arch = switch (builtin.cpu.arch) {
    .x86_64 => "x64",
    .aarch64 => "arm64",
    .x86 => "ia32",
    else => @tagName(builtin.cpu.arch),
};

/// pi's `runtimeDescription()` slot. Pi names the JavaScript runtime
/// (`node/v24.14.1`); a Zig build names its toolchain.
const native_runtime = std.fmt.comptimePrint("zig/{s}", .{builtin.zig_version_string});

/// pi `ClientIdentity`, plus the process values the detailed user agent names.
/// pi reads them from `process`; a caller passes what it knows.
pub const Identity = struct {
    user_agent: UserAgent = UserAgent{ .detailed = {} },
    /// pi `identity.version`; `PI_AI_VERSION` when unset.
    version: ?[]const u8 = null,
    attribution: ?Attribution = null,
    /// pi `process.platform`.
    platform: []const u8 = native_platform,
    /// pi `process.versions.*`, as `<runtime>/<version>`.
    runtime: []const u8 = native_runtime,
    /// pi `process.arch`.
    arch: []const u8 = native_arch,
};

/// pi `RequestTarget`: what the attribution headers are keyed on.
pub const Target = struct {
    provider: []const u8,
    base_url: []const u8,
};

/// pi `formatUserAgent`.
pub fn formatUserAgent(a: Allocator, identity: Identity) Allocator.Error![]u8 {
    switch (identity.user_agent) {
        .custom => |custom| return a.dupe(u8, custom),
        .short => return a.dupe(u8, "pi"),
        .detailed => {},
    }
    return std.fmt.allocPrint(a, "pi/{s} ({s}; {s}; {s})", .{
        identity.version orelse pi_version,
        identity.platform,
        identity.runtime,
        identity.arch,
    });
}

fn hostOf(base_url: []const u8) ?[]const u8 {
    const scheme_end = std.mem.indexOf(u8, base_url, "://") orelse return null;
    const rest = base_url[scheme_end + 3 ..];
    const end = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
    const host_port = rest[0..end];
    // `URL.hostname` drops the port.
    const colon = std.mem.lastIndexOfScalar(u8, host_port, ':');
    return if (colon) |c| host_port[0..c] else host_port;
}

fn matchesHost(base_url: []const u8, expected: []const u8) bool {
    const host = hostOf(base_url) orelse return false;
    return std.ascii.eqlIgnoreCase(host, expected);
}

fn isOpenRouter(target: Target) bool {
    return std.mem.eql(u8, target.provider, "openrouter") or std.mem.indexOf(u8, target.base_url, "openrouter.ai") != null;
}

fn isNvidiaNim(target: Target) bool {
    return std.mem.eql(u8, target.provider, "nvidia") or matchesHost(target.base_url, "integrate.api.nvidia.com");
}

fn isOpenCode(target: Target) bool {
    return std.mem.eql(u8, target.provider, "opencode") or
        std.mem.eql(u8, target.provider, "opencode-go") or
        matchesHost(target.base_url, "opencode.ai");
}

/// pi `getAttributionHeaders`: empty when the identity carries no attribution,
/// and empty for a target pi attributes nothing to.
pub fn getAttributionHeaders(a: Allocator, target: Target, identity: Identity) Allocator.Error![]const Header {
    const attribution = identity.attribution orelse return &.{};
    var out: std.ArrayList(Header) = .empty;
    if (isOpenRouter(target)) {
        try out.append(a, .{ .name = "HTTP-Referer", .value = attribution.url });
        try out.append(a, .{ .name = "X-OpenRouter-Title", .value = attribution.name });
        if (attribution.categories.len > 0) {
            var joined: std.ArrayList(u8) = .empty;
            for (attribution.categories, 0..) |category, i| {
                if (i > 0) try joined.append(a, ',');
                try joined.appendSlice(a, category);
            }
            try out.append(a, .{ .name = "X-OpenRouter-Categories", .value = try joined.toOwnedSlice(a) });
        }
    } else if (isNvidiaNim(target)) {
        // NVIDIA expects a capitalized origin, such as `Pi`.
        const origin = try a.alloc(u8, attribution.name.len);
        if (origin.len > 0) {
            origin[0] = std.ascii.toUpper(attribution.name[0]);
            @memcpy(origin[1..], attribution.name[1..]);
        }
        try out.append(a, .{ .name = "X-BILLING-INVOKE-ORIGIN", .value = origin });
    } else if (isOpenCode(target)) {
        try out.append(a, .{ .name = "x-opencode-client", .value = attribution.name });
    }
    return out.toOwnedSlice(a);
}

/// pi `getIdentityHeaders`: `User-Agent` and the provider attribution.
pub fn getIdentityHeaders(a: Allocator, target: Target, identity: Identity) Allocator.Error![]const Header {
    var out: std.ArrayList(Header) = .empty;
    try out.append(a, .{ .name = "User-Agent", .value = try formatUserAgent(a, identity) });
    for (try getAttributionHeaders(a, target, identity)) |header| try out.append(a, header);
    return out.toOwnedSlice(a);
}

fn headerIndex(list: []const Header, name: []const u8) ?usize {
    for (list, 0..) |header, i| {
        if (std.ascii.eqlIgnoreCase(header.name, name)) return i;
    }
    return null;
}

/// pi `providerHeadersToRecord`, one source at a time: names compare
/// case-insensitively, a later source replaces an earlier one and moves the
/// header to the end, keeping the last source's spelling.
fn putHeader(a: Allocator, list: *std.ArrayList(Header), name: []const u8, value: []const u8) Allocator.Error!void {
    if (headerIndex(list.items, name)) |i| _ = list.orderedRemove(i);
    try list.append(a, .{ .name = name, .value = value });
}

/// The headers pi-messages sends: the identity's, then the api's own, then the
/// caller's (`options.headers`), merged the way `providerHeadersToRecord` merges them.
pub fn requestHeaders(
    a: Allocator,
    target: Target,
    identity: Identity,
    api_key: []const u8,
    extra: []const Header,
) Allocator.Error![]const Header {
    var list: std.ArrayList(Header) = .empty;
    for (try getIdentityHeaders(a, target, identity)) |header| try putHeader(a, &list, header.name, header.value);
    try putHeader(a, &list, "authorization", try std.fmt.allocPrint(a, "Bearer {s}", .{api_key}));
    try putHeader(a, &list, "accept", "text/event-stream");
    try putHeader(a, &list, "content-type", "application/json");
    for (extra) |header| try putHeader(a, &list, header.name, header.value);
    return list.toOwnedSlice(a);
}

// ---- the request --------------------------------------------------------------------------------

/// pi `model` as far as this dialect reads it. The payload names `id` only; the
/// transcript's assistant messages name `api`, `provider` and `id`.
pub const Spec = struct {
    /// pi `model.id`.
    id: []const u8 = "",
    /// pi `model.provider`.
    provider: []const u8 = "",
    /// pi `model.api`: the dialect id pz selected.
    api: []const u8 = "pi-messages",
    /// pi `model.baseUrl`.
    base_url: []const u8 = "",
};

pub fn specFromTarget(provider_name: []const u8, model_id: []const u8, target: models_json.ModelTarget) Spec {
    return .{
        .id = model_id,
        .provider = provider_name,
        .api = target.api.dialectId(),
        .base_url = target.base_url,
    };
}

/// pi `CacheRetention`.
pub const CacheRetention = enum { none, short, long };

/// pi `ToolChoice`: a bare mode string, or the named tool.
pub const ToolChoice = union(enum) {
    /// `"none"`, `"auto"`, `"any"` — the caller's own word for it.
    name: []const u8,
    /// `{ type: "tool", name }`.
    tool: []const u8,
};

/// pi `options`: the six fields the pi-messages payload carries.
pub const Options = struct {
    temperature: ?f32 = null,
    /// pi `options.maxTokens`: written as given, never clamped.
    max_tokens: ?u64 = null,
    /// pi `options.reasoning`: the thinking level.
    reasoning: ?[]const u8 = null,
    cache_retention: ?CacheRetention = null,
    /// The raw `PI_CACHE_RETENTION` value pi's `getProviderEnvValue` would read.
    /// The runtime reads the variable and passes it here, so the writer stays pure.
    env_cache_retention: ?[]const u8 = null,
    session_id: ?[]const u8 = null,
    tool_choice: ?ToolChoice = null,

    /// pi `resolveCacheRetention`: an explicit value, else the legacy
    /// `PI_CACHE_RETENTION=long` opt-in, else nothing.
    pub fn resolvedCacheRetention(self: Options) ?CacheRetention {
        if (self.cache_retention) |retention| return retention;
        if (self.env_cache_retention) |value| {
            if (std.mem.eql(u8, value, "long")) return .long;
        }
        return null;
    }
};

/// The `<baseUrl>/messages` url, with `?debug=1` when pi's debug flag is set.
pub fn url(a: Allocator, base_url: []const u8, debug: bool) Allocator.Error![]u8 {
    const trimmed = std.mem.trimEnd(u8, base_url, "/");
    return std.fmt.allocPrint(a, "{s}/messages{s}", .{ trimmed, if (debug) "?debug=1" else "" });
}

pub const Request = struct {
    url: []const u8,
    headers: []const Header,
    body: []const u8,
};

/// The request pi-messages writes for `req`: the url, the merged headers and the
/// body bytes (`JSON.stringify` of `{ model, context, options }`).
pub fn request(
    a: Allocator,
    req: providers.Request,
    spec: Spec,
    opts: Options,
    api_key: []const u8,
    identity: Identity,
    extra: []const Header,
    debug: bool,
) Error!Request {
    const request_url = url(a, spec.base_url, debug) catch return error.OutOfMemory;
    const body = try writeBody(a, req, spec, opts);
    const headers = requestHeaders(a, .{ .provider = spec.provider, .base_url = spec.base_url }, identity, api_key, extra) catch return error.OutOfMemory;
    return .{ .url = request_url, .headers = headers, .body = body };
}

/// The request body pi-messages writes: `{ model, context, options }`.
pub fn writeBody(a: Allocator, req: providers.Request, spec: Spec, opts: Options) Error![]u8 {
    return writeBodyInner(a, req, spec, opts) catch |err| narrow(err);
}

fn writeBodyInner(a: Allocator, req: providers.Request, spec: Spec, opts: Options) IError![]u8 {
    var out: Writer.Allocating = .init(a);
    errdefer out.deinit();
    const w = &out.writer;
    try w.writeAll("{\"model\":");
    try pi_args.writeJsonString(w, spec.id);
    try w.writeAll(",\"context\":{\"messages\":[");
    try writeMessages(a, w, req, spec);
    try w.writeAll("]},\"options\":{");
    try writeOptions(w, opts);
    try w.writeAll("}}");
    return out.toOwnedSlice();
}

fn writeOptions(w: *Writer, opts: Options) IError!void {
    var first = true;
    if (opts.temperature) |temperature| {
        try separator(w, &first);
        try w.writeAll("\"temperature\":");
        try writeSingle(w, temperature);
    }
    if (opts.max_tokens) |max_tokens| {
        try separator(w, &first);
        try w.writeAll("\"maxTokens\":");
        try w.print("{d}", .{max_tokens});
    }
    if (opts.reasoning) |reasoning| {
        try separator(w, &first);
        try w.writeAll("\"reasoning\":");
        try pi_args.writeJsonString(w, reasoning);
    }
    if (opts.resolvedCacheRetention()) |retention| {
        try separator(w, &first);
        try w.writeAll("\"cacheRetention\":");
        try pi_args.writeJsonString(w, @tagName(retention));
    }
    if (opts.session_id) |session_id| {
        try separator(w, &first);
        try w.writeAll("\"sessionId\":");
        try pi_args.writeJsonString(w, session_id);
    }
    if (opts.tool_choice) |tool_choice| {
        try separator(w, &first);
        try w.writeAll("\"toolChoice\":");
        switch (tool_choice) {
            .name => |name| try pi_args.writeJsonString(w, name),
            .tool => |name| {
                try w.writeAll("{\"type\":\"tool\",\"name\":");
                try pi_args.writeJsonString(w, name);
                try w.writeByte('}');
            },
        }
    }
}

fn separator(w: *Writer, first: *bool) IError!void {
    if (!first.*) try w.writeByte(',');
    first.* = false;
}

fn writeSingle(w: *Writer, value: f32) IError!void {
    var buf: [64]u8 = undefined;
    const shortest = std.fmt.bufPrint(&buf, "{d}", .{value}) catch return error.InvalidValue;
    const number = std.fmt.parseFloat(f64, shortest) catch return error.InvalidValue;
    var number_buf: [64]u8 = undefined;
    try w.writeAll(jstext.numberText(&number_buf, number) catch return error.InvalidValue);
}

/// `JSON.parse` then `JSON.stringify`: pi's projection of tool arguments and details.
fn echoJson(a: Allocator, raw: []const u8) IError![]const u8 {
    return pi_args.echo(a, raw) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.OutputLimit => error.OutputLimit,
        else => error.InvalidValue,
    };
}

fn writeToolDeclaration(a: Allocator, w: *Writer, tool: providers.Tool) IError!void {
    try w.writeAll("{\"name\":");
    try pi_args.writeJsonString(w, tool.name);
    try w.writeAll(",\"description\":");
    try pi_args.writeJsonString(w, tool.desc);
    try w.writeAll(",\"parameters\":");
    // pi `toToolDeclaration` round-trips the parameters through JSON; a schema pz
    // does not hold is an empty object.
    const parameters: []const u8 = if (tool.schema.len == 0) "{}" else echoJson(a, tool.schema) catch "{}";
    try w.writeAll(parameters);
    try w.writeByte('}');
}

fn writeTools(a: Allocator, w: *Writer, tools: []const providers.Tool) IError!void {
    try w.writeByte('[');
    for (tools, 0..) |tool, i| {
        if (i > 0) try w.writeByte(',');
        try writeToolDeclaration(a, w, tool);
    }
    try w.writeByte(']');
}

fn writeToolRefs(w: *Writer, refs: []const providers.ToolRef) IError!void {
    try w.writeByte('[');
    for (refs, 0..) |ref, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"name\":");
        try pi_args.writeJsonString(w, ref.name);
        try w.writeByte('}');
    }
    try w.writeByte(']');
}

fn writeMessages(a: Allocator, w: *Writer, req: providers.Request, spec: Spec) IError!void {
    var names: std.StringHashMapUnmanaged([]const u8) = .empty;

    var first = true;
    const head_is_system = req.msgs.len > 0 and req.msgs[0].role == .system;
    if (!head_is_system and req.tools.len > 0) {
        // pi `declareToolChanges`: with no pending system message the tool delta
        // becomes a head of its own, appended after the timestamp.
        try w.writeAll("{\"role\":\"system\",\"content\":\"\",\"timestamp\":0,\"toolsAdded\":");
        try writeTools(a, w, req.tools);
        try w.writeByte('}');
        first = false;
    }

    var i: usize = 0;
    while (i < req.msgs.len) : (i += 1) {
        const msg = req.msgs[i];
        switch (msg.role) {
            .system => {
                // pi's pending system message declares the executable tools
                // (`declareToolChanges` -> `withToolChanges`).
                const declares = i == 0 and req.tools.len > 0 and msg.tools_added.len == 0 and msg.tools_removed.len == 0;
                try separator(w, &first);
                try writeSystem(a, w, msg, if (declares) req.tools else null);
            },
            .user => {
                try separator(w, &first);
                try writeUser(a, w, msg);
            },
            .assistant => {
                // One pi assistant message per turn: pz stores a turn as several
                // messages, so a run of messages sharing a turn is one message.
                var end = i + 1;
                while (end < req.msgs.len and req.msgs[end].role == .assistant and msg.turn != 0 and req.msgs[end].turn == msg.turn) end += 1;
                try separator(w, &first);
                try writeAssistant(a, w, req.msgs[i..end], spec, &names);
                i = end - 1;
            },
            .tool => for (msg.parts) |part| switch (part) {
                .tool_result => |result| {
                    try separator(w, &first);
                    try writeToolResult(a, w, result, names.get(result.id) orelse "", msg.at_ms orelse 0);
                },
                else => {},
            },
        }
    }
}

fn writeSystem(a: Allocator, w: *Writer, msg: providers.Msg, declare: ?[]const providers.Tool) IError!void {
    var joined: std.ArrayList(u8) = .empty;
    for (msg.parts) |part| switch (part) {
        .text => |text| {
            if (joined.items.len > 0) try joined.append(a, '\n');
            try joined.appendSlice(a, text);
        },
        else => {},
    };
    try w.writeAll("{\"role\":\"system\",\"content\":");
    try pi_args.writeJsonString(w, try joined.toOwnedSlice(a));
    if (msg.sections.len > 0) {
        try w.writeAll(",\"sections\":{");
        for (msg.sections, 0..) |section, i| {
            if (i > 0) try w.writeByte(',');
            try pi_args.writeJsonString(w, section.name);
            try w.writeByte(':');
            if (section.text) |text| {
                try pi_args.writeJsonString(w, text);
            } else {
                try w.writeAll("null");
            }
        }
        try w.writeByte('}');
    }
    try w.writeAll(",\"timestamp\":");
    try w.print("{d}", .{msg.timestamp_ms});
    const added = declare orelse msg.tools_added;
    if (added.len > 0) {
        try w.writeAll(",\"toolsAdded\":");
        try writeTools(a, w, added);
    }
    if (msg.tools_removed.len > 0) {
        try w.writeAll(",\"toolsRemoved\":");
        try writeToolRefs(w, msg.tools_removed);
    }
    try w.writeByte('}');
}

fn writeUser(a: Allocator, w: *Writer, msg: providers.Msg) IError!void {
    _ = a;
    try w.writeAll("{\"role\":\"user\",\"content\":[");
    var count: usize = 0;
    for (msg.parts) |part| switch (part) {
        .text => |text| {
            if (count > 0) try w.writeByte(',');
            count += 1;
            try w.writeAll("{\"type\":\"text\",\"text\":");
            try pi_args.writeJsonString(w, text);
            try w.writeByte('}');
        },
        .image => |image| {
            if (count > 0) try w.writeByte(',');
            count += 1;
            // pi's image content block, in the field order its own tools create it.
            try w.writeAll("{\"type\":\"image\",\"data\":");
            try pi_args.writeJsonString(w, image.data);
            try w.writeAll(",\"mimeType\":");
            try pi_args.writeJsonString(w, image.mime_type);
            try w.writeByte('}');
        },
        else => {},
    };
    try w.writeAll("],\"timestamp\":");
    try w.print("{d}", .{msg.at_ms orelse 0});
    try w.writeByte('}');
}

fn stopReasonName(reason: ?providers.StopReason) []const u8 {
    const value = reason orelse return "pending";
    return switch (value) {
        .done => "stop",
        .max_out => "length",
        .tool => "toolUse",
        .canceled => "aborted",
        .err => "error",
    };
}

fn writeUsage(w: *Writer, usage: ?providers.Usage) IError!void {
    const u = usage orelse providers.Usage{};
    try w.print("{{\"input\":{d},\"output\":{d},\"cacheRead\":{d},\"cacheWrite\":{d},\"totalTokens\":{d},\"cost\":{{\"input\":0,\"output\":0,\"cacheRead\":0,\"cacheWrite\":0,\"total\":0}}}}", .{
        u.in_tok,
        u.out_tok,
        u.cache_read,
        u.cache_write,
        u.tot_tok,
    });
}

fn writeAssistant(a: Allocator, w: *Writer, run: []const providers.Msg, spec: Spec, names: *std.StringHashMapUnmanaged([]const u8)) IError!void {
    // A whole-turn carrier replaces the legacy chunks of its turn.
    var snapshot: ?*const providers.PiAssistant = null;
    for (run) |msg| {
        if (msg.pi_assistant) |value| snapshot = value;
    }
    const timestamp = run[0].at_ms orelse 0;

    try w.writeAll("{\"role\":\"assistant\",\"content\":[");
    var count: usize = 0;
    if (snapshot) |value| {
        for (value.content) |block| {
            if (count > 0) try w.writeByte(',');
            count += 1;
            switch (block) {
                .text => |text| {
                    try w.writeAll("{\"type\":\"text\",\"text\":");
                    try pi_args.writeJsonString(w, text);
                    try w.writeByte('}');
                },
                .thinking => |thinking| {
                    try w.writeAll("{\"type\":\"thinking\",\"thinking\":");
                    try pi_args.writeJsonString(w, thinking.text);
                    if (thinking.signature) |signature| {
                        if (signature.len > 0) {
                            try w.writeAll(",\"thinkingSignature\":");
                            try pi_args.writeJsonString(w, signature);
                        }
                    }
                    if (thinking.redacted) |redacted| {
                        try w.writeAll(",\"redacted\":");
                        try w.writeAll(if (redacted) "true" else "false");
                    }
                    try w.writeByte('}');
                },
                .tool_call => |call| {
                    try names.put(a, call.call.id, call.call.name);
                    try w.writeAll("{\"type\":\"toolCall\",\"id\":");
                    try pi_args.writeJsonString(w, call.call.id);
                    try w.writeAll(",\"name\":");
                    try pi_args.writeJsonString(w, call.call.name);
                    try w.writeAll(",\"arguments\":");
                    try w.writeAll(echoJson(a, call.call.args) catch "{}");
                    try w.writeByte('}');
                },
            }
        }
    } else {
        for (run) |msg| {
            for (msg.thinking) |thinking| {
                if (count > 0) try w.writeByte(',');
                count += 1;
                try w.writeAll("{\"type\":\"thinking\",\"thinking\":");
                try pi_args.writeJsonString(w, thinking.text);
                if (thinking.signature.len > 0) {
                    try w.writeAll(",\"thinkingSignature\":");
                    try pi_args.writeJsonString(w, thinking.signature);
                }
                try w.writeByte('}');
            }
            for (msg.parts) |part| switch (part) {
                .text => |text| {
                    if (count > 0) try w.writeByte(',');
                    count += 1;
                    try w.writeAll("{\"type\":\"text\",\"text\":");
                    try pi_args.writeJsonString(w, text);
                    try w.writeByte('}');
                },
                .tool_call => |call| {
                    try names.put(a, call.id, call.name);
                    if (count > 0) try w.writeByte(',');
                    count += 1;
                    try w.writeAll("{\"type\":\"toolCall\",\"id\":");
                    try pi_args.writeJsonString(w, call.id);
                    try w.writeAll(",\"name\":");
                    try pi_args.writeJsonString(w, call.name);
                    try w.writeAll(",\"arguments\":");
                    try w.writeAll(echoJson(a, call.args) catch "{}");
                    try w.writeByte('}');
                },
                else => {},
            };
        }
    }
    try w.writeAll("],\"api\":");
    try pi_args.writeJsonString(w, if (snapshot) |value| value.api else spec.api);
    try w.writeAll(",\"provider\":");
    try pi_args.writeJsonString(w, if (snapshot) |value| value.provider else spec.provider);
    try w.writeAll(",\"model\":");
    try pi_args.writeJsonString(w, if (snapshot) |value| value.model else spec.id);
    try w.writeAll(",\"usage\":");
    try writeUsage(w, if (snapshot) |value| value.usage else null);
    try w.writeAll(",\"stopReason\":");
    try pi_args.writeJsonString(w, if (snapshot) |value| stopReasonName(value.stop_reason) else "stop");
    if (snapshot) |value| {
        if (value.error_message) |message| {
            try w.writeAll(",\"errorMessage\":");
            try pi_args.writeJsonString(w, message);
        }
    }
    try w.writeAll(",\"timestamp\":");
    try w.print("{d}", .{timestamp});
    try w.writeByte('}');
}

fn writeToolResult(a: Allocator, w: *Writer, result: providers.ToolResult, tool_name: []const u8, timestamp: i64) IError!void {
    try w.writeAll("{\"role\":\"toolResult\",\"toolCallId\":");
    try pi_args.writeJsonString(w, result.id);
    try w.writeAll(",\"toolName\":");
    try pi_args.writeJsonString(w, tool_name);
    try w.writeAll(",\"content\":[");
    var count: usize = 0;
    if (result.output.len > 0) {
        count += 1;
        try w.writeAll("{\"type\":\"text\",\"text\":");
        try pi_args.writeJsonString(w, result.output);
        try w.writeByte('}');
    }
    for (result.images) |image| {
        if (count > 0) try w.writeByte(',');
        count += 1;
        try w.writeAll("{\"type\":\"image\",\"data\":");
        try pi_args.writeJsonString(w, image.data);
        try w.writeAll(",\"mimeType\":");
        try pi_args.writeJsonString(w, image.mime_type);
        try w.writeByte('}');
    }
    try w.writeByte(']');
    if (result.details_json) |details| {
        try w.writeAll(",\"details\":");
        try w.writeAll(echoJson(a, details) catch "null");
    }
    try w.writeAll(",\"isError\":");
    try w.writeAll(if (result.is_err) "true" else "false");
    try w.writeAll(",\"timestamp\":");
    try w.print("{d}", .{timestamp});
    try w.writeByte('}');
}
