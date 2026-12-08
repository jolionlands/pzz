//! Anthropic Messages API client.
const std = @import("std");
const iog = @import("iog");
const providers = @import("api.zig");
const auth_mod = @import("auth.zig");
const hc = @import("http_client.zig");
const models = @import("models.zig");
const anthropic_pi = @import("anthropic_pi.zig");
const pi_wire = @import("pi_wire.zig");
const pj = @import("../pi_stream_json.zig");
const pi_http_error = @import("pi_http_error.zig");

const api_version = "2023-06-01";
const default_max_tokens: u32 = 16384;

pub const Cfg = struct {
    pub const provider_tag = auth_mod.Provider.anthropic;
    pub const api_host = "api.anthropic.com";
    pub const api_path = "/v1/messages";
    /// The endpoint the built-in provider ships with, and the route appended
    /// to it. pi-ai hands the Anthropic SDK `baseURL: model.baseUrl` and the
    /// SDK appends `/v1/messages`, so a models.json `baseUrl` that patches
    /// this provider is read the same way.
    pub const default_base_url = "https://" ++ api_host;
    pub const route = api_path;

    pub const ExtFields = struct {
        cache_write: u64,
        tool_id: std.ArrayListUnmanaged(u8),
    };

    pub fn ext_init() ExtFields {
        return .{ .cache_write = 0, .tool_id = .empty };
    }

    pub fn ext_deinit(self: *Stream, alloc: std.mem.Allocator) void {
        self.ext.tool_id.deinit(alloc);
    }

    pub fn ext_reset(self: *Stream) void {
        self.ext.cache_write = 0;
        self.ext.tool_id.clearRetainingCapacity();
    }

    pub fn buildAuthHeaders(auth: *auth_mod.Result, ar: std.mem.Allocator) anyerror!std.ArrayListUnmanaged(std.http.Header) {
        var hdrs: std.ArrayListUnmanaged(std.http.Header) = .empty;
        try hdrs.append(ar, .{ .name = "content-type", .value = "application/json" });
        try hdrs.append(ar, .{ .name = "anthropic-version", .value = api_version });

        switch (auth.auth) {
            .oauth => |oauth| {
                const bearer = try std.fmt.allocPrint(ar, "Bearer {s}", .{oauth.access});
                try hdrs.append(ar, .{ .name = "anthropic-beta", .value = "claude-code-20250219,oauth-2025-04-20,fine-grained-tool-streaming-2025-05-14,interleaved-thinking-2025-05-14" });
                try hdrs.append(ar, .{ .name = "anthropic-dangerous-direct-browser-access", .value = "true" });
                try hdrs.append(ar, .{ .name = "authorization", .value = bearer });
                try hdrs.append(ar, .{ .name = "user-agent", .value = "claude-cli/2.1.79 (external, cli)" });
                try hdrs.append(ar, .{ .name = "x-app", .value = "cli" });
            },
            .api_key => |key| {
                try hdrs.append(ar, .{ .name = "x-api-key", .value = key });
            },
        }
        return hdrs;
    }

    /// The headers of one request. A Pi-profile request names its beta
    /// features, which the request's tools and thinking level decide, and
    /// carries pi's client identity.
    pub fn buildAuthHeadersFor(
        auth: *auth_mod.Result,
        req: providers.Request,
        ar: std.mem.Allocator,
    ) anyerror!std.ArrayListUnmanaged(std.http.Header) {
        var hdrs = try buildAuthHeaders(auth, ar);
        if (!req.pi_profile) return hdrs;
        const beta = try anthropic_pi.betaHeaderFor(ar, req, auth.auth == .oauth);
        if (beta.len == 0) return applyIdentity(auth, ar, &hdrs);
        // The beta header replaces the native one: pi-ai computes the list.
        for (hdrs.items) |*h| {
            if (std.ascii.eqlIgnoreCase(h.name, "anthropic-beta")) {
                h.value = beta;
                return applyIdentity(auth, ar, &hdrs);
            }
        }
        try hdrs.append(ar, .{ .name = "anthropic-beta", .value = beta });
        return applyIdentity(auth, ar, &hdrs);
    }

    /// pi-ai `getIdentityHeaders` on the Anthropic client: the API-key and
    /// header-owned-auth paths put the identity below their own headers, and the
    /// OAuth path deliberately does not — it sends the Claude Code identity
    /// instead (`anthropic-messages.js` "OAuth: ... instead of the client
    /// identity").
    fn applyIdentity(
        auth: *auth_mod.Result,
        ar: std.mem.Allocator,
        hdrs: *std.ArrayListUnmanaged(std.http.Header),
    ) anyerror!std.ArrayListUnmanaged(std.http.Header) {
        if (auth.auth == .oauth) return hdrs.*;
        try pi_wire.identity.appendIdentityHeaders(ar, std.http.Header, hdrs, .{
            .provider = "anthropic",
            .base_url = "https://" ++ api_host,
        }, pi_wire.identity.runIdentity());
        return hdrs.*;
    }

    /// The request body. A Pi-profile request is pi-ai 1.4.0's Anthropic
    /// request; every other request keeps pz's own shape.
    pub fn buildBody(alloc: std.mem.Allocator, req: providers.Request, is_oauth: bool) ![]u8 {
        if (req.pi_profile) return anthropic_pi.buildBody(alloc, req, piSpec(req), is_oauth);
        return buildBodyImpl(alloc, req, is_oauth);
    }

    pub fn parseSseData(self: *Stream, data: []const u8) anyerror!?providers.Event {
        return parseSseDataImpl(self, data);
    }
};

pub const Client = hc.SseClient(Cfg);
const Stream = hc.SseStream(Cfg);

const sanitizeUtf8 = hc.sanitizeUtf8;
const writeJsonLossy = hc.writeJsonLossy;

// ── SSE typed structs ──────────────────────────────────────────────────

const json_opts: std.json.ParseOptions = .{
    .ignore_unknown_fields = true,
    .allocate = .alloc_always,
};

const Envelope = struct {
    type: []const u8,
};

const Usage = struct {
    input_tokens: ?u64 = null,
    output_tokens: ?u64 = null,
    cache_read_input_tokens: ?u64 = null,
    cache_creation_input_tokens: ?u64 = null,
};

const MsgStartMsg = struct {
    usage: ?Usage = null,
};

const MsgStartEv = struct {
    message: ?MsgStartMsg = null,
};

const ContentBlock = struct {
    type: ?[]const u8 = null,
    id: ?[]const u8 = null,
    name: ?[]const u8 = null,
};

const BlockStartEv = struct {
    content_block: ?ContentBlock = null,
};

const Delta = struct {
    type: ?[]const u8 = null,
    text: ?[]const u8 = null,
    thinking: ?[]const u8 = null,
    partial_json: ?[]const u8 = null,
    stop_reason: ?[]const u8 = null,
};

const BlockDeltaEv = struct {
    delta: ?Delta = null,
};

const MsgDeltaEv = struct {
    delta: ?Delta = null,
    usage: ?Usage = null,
};

// ── SSE parsing ────────────────────────────────────────────────────────

fn parseSseDataImpl(self: *Stream, data: []const u8) !?providers.Event {
    const ar = self.arena.allocator();

    const env = std.json.parseFromSlice(Envelope, ar, data, json_opts) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };

    const ev_type = env.value.type;

    const SseEvType = enum { message_start, content_block_start, content_block_delta, content_block_stop, message_delta };
    const ev_map = std.StaticStringMap(SseEvType).initComptime(.{
        .{ "message_start", .message_start },
        .{ "content_block_start", .content_block_start },
        .{ "content_block_delta", .content_block_delta },
        .{ "content_block_stop", .content_block_stop },
        .{ "message_delta", .message_delta },
    });

    const resolved = ev_map.get(ev_type) orelse return null;
    return switch (resolved) {
        .message_start => onMessageStart(self, ar, data),
        .content_block_start => onBlockStart(self, ar, data),
        .content_block_delta => onBlockDelta(self, ar, data),
        .content_block_stop => onBlockStop(self),
        .message_delta => onMessageDelta(self, ar, data),
    };
}

fn onMessageStart(self: *Stream, ar: std.mem.Allocator, data: []const u8) !?providers.Event {
    const ev = (std.json.parseFromSlice(MsgStartEv, ar, data, json_opts) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    }).value;
    const msg = ev.message orelse return null;
    const usage = msg.usage orelse return null;
    self.in_tok = usage.input_tokens orelse 0;
    self.cache_read = usage.cache_read_input_tokens orelse 0;
    self.ext.cache_write = usage.cache_creation_input_tokens orelse 0;
    return null;
}

fn onBlockStart(self: *Stream, ar: std.mem.Allocator, data: []const u8) !?providers.Event {
    const ev = (std.json.parseFromSlice(BlockStartEv, ar, data, json_opts) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    }).value;
    const cb = ev.content_block orelse return null;
    const cb_type = cb.type orelse return null;

    if (!std.mem.eql(u8, cb_type, "tool_use")) return null;

    self.ext.tool_id.clearRetainingCapacity();
    self.tool_name.clearRetainingCapacity();
    self.tool_args.clearRetainingCapacity();

    if (cb.id) |id| try self.ext.tool_id.appendSlice(self.alloc, id);
    if (cb.name) |name| try self.tool_name.appendSlice(self.alloc, name);
    self.in_tool = true;
    return null;
}

fn onBlockDelta(self: *Stream, ar: std.mem.Allocator, data: []const u8) !?providers.Event {
    const ev = (std.json.parseFromSlice(BlockDeltaEv, ar, data, json_opts) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    }).value;
    const delta = ev.delta orelse return null;
    const delta_type = delta.type orelse return null;

    const DeltaType = enum { text_delta, thinking_delta, input_json_delta };
    const delta_map = std.StaticStringMap(DeltaType).initComptime(.{
        .{ "text_delta", .text_delta },
        .{ "thinking_delta", .thinking_delta },
        .{ "input_json_delta", .input_json_delta },
    });

    const dt = delta_map.get(delta_type) orelse return null;
    switch (dt) {
        .text_delta => if (delta.text) |text| return .{ .text = text },
        .thinking_delta => if (delta.thinking) |text| return .{ .thinking = text },
        .input_json_delta => if (self.in_tool) {
            if (delta.partial_json) |fragment|
                try self.tool_args.appendSlice(self.alloc, fragment);
        },
    }
    return null;
}

fn onBlockStop(self: *Stream) !?providers.Event {
    if (!self.in_tool) return null;
    self.in_tool = false;
    const ar = self.arena.allocator();
    // pi-ai 1.4.0 `Object.assign(block, parseToolCallArguments(block.partialJson))`:
    // a finished call is strict JSON (after repair) or `{}` + argumentsError.
    // A tool block that streamed no arguments at all is `{}`.
    var finished = try pj.parseToolCallArguments(self.alloc, self.tool_args.items, .{ .input_encoding = .wtf8 });
    defer finished.deinit(self.alloc);
    return .{ .tool_call = .{
        .id = try ar.dupe(u8, self.ext.tool_id.items),
        .name = try ar.dupe(u8, self.tool_name.items),
        .args = try pj.stringify(ar, finished.parsed.value, pi_http_error.projection_limits),
        .arguments_error = if (finished.error_message) |m| try ar.dupe(u8, m) else null,
    } };
}

fn onMessageDelta(self: *Stream, ar: std.mem.Allocator, data: []const u8) !?providers.Event {
    const ev = (std.json.parseFromSlice(MsgDeltaEv, ar, data, json_opts) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    }).value;
    if (ev.usage) |usage| {
        self.out_tok = usage.output_tokens orelse 0;
    }
    const delta = ev.delta orelse return null;
    const reason_str = delta.stop_reason orelse return null;

    const usage_ev: providers.Event = .{ .usage = .{
        .in_tok = self.in_tok,
        .out_tok = self.out_tok,
        .tot_tok = self.in_tok + self.out_tok,
        .cache_read = self.cache_read,
        .cache_write = self.ext.cache_write,
    } };
    self.pending = .{ .stop = .{ .reason = mapStopReason(reason_str) } };
    self.done = true;
    return usage_ev;
}

fn mapStopReason(reason: []const u8) providers.StopReason {
    const map = std.StaticStringMap(providers.StopReason).initComptime(.{
        .{ "end_turn", .done },
        .{ "max_tokens", .max_out },
        .{ "tool_use", .tool },
        .{ "canceled", .canceled },
        .{ "err", .err },
    });
    return map.get(reason) orelse .done;
}

// ── Body building ──────────────────────────────────────────────────────

fn supportsThinking(model: []const u8) bool {
    return models.supportsThinking(model);
}

/// The Pi writer's knobs for one request: pi-ai's `cacheRetention`.
fn piSpec(req: providers.Request) anthropic_pi.Spec {
    return .{
        .cache_retention = if (req.cache_none)
            .none
        else if (req.cache_long)
            .long
        else
            .short,
    };
}

fn testBuildBody(alloc: std.mem.Allocator, req: providers.Request) ![]u8 {
    return buildBodyImpl(alloc, req, false);
}

fn buildBodyImpl(alloc: std.mem.Allocator, req: providers.Request, is_oauth: bool) ![]u8 {
    return buildBodyWithThinking(alloc, req, is_oauth, false);
}

/// `force_thinking` sends the thinking block even for a model pz's built-in
/// table does not know. A custom Anthropic-compatible endpoint serves the
/// user's own models, so the table cannot say whether they think.
fn buildBodyWithThinking(
    alloc: std.mem.Allocator,
    req: providers.Request,
    is_oauth: bool,
    force_thinking: bool,
) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const ar = arena.allocator();

    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();

    var js: std.json.Stringify = .{
        .writer = &out.writer,
        .options = .{},
    };

    try js.beginObject();

    try js.objectField("model");
    try js.write(req.model);

    try js.objectField("max_tokens");
    const base_max = req.opts.max_out orelse default_max_tokens;
    // max_tokens must exceed thinking budget
    const think_bud: u32 = if (req.opts.thinking == .budget and req.opts.thinking_budget > 0)
        req.opts.thinking_budget
    else
        0;
    try js.write(if (think_bud >= base_max) think_bud + default_max_tokens else base_max);

    try js.objectField("stream");
    try js.write(true);

    if (req.opts.temp) |temp| {
        try js.objectField("temperature");
        try js.write(temp);
    }

    if (req.opts.top_p) |top_p| {
        try js.objectField("top_p");
        try js.write(top_p);
    }

    if (req.opts.stop.len > 0) {
        try js.objectField("stop_sequences");
        try js.beginArray();
        for (req.opts.stop) |seq| try js.write(seq);
        try js.endArray();
    }

    // Thinking configuration
    switch (req.opts.thinking) {
        .off => {},
        .adaptive => {},
        .budget => if (force_thinking or supportsThinking(req.model)) {
            const budget = if (req.opts.thinking_budget > 0) req.opts.thinking_budget else 4096;
            try js.objectField("thinking");
            try js.beginObject();
            try js.objectField("type");
            try js.write("enabled");
            try js.objectField("budget_tokens");
            try js.write(budget);
            try js.endObject();
        },
    }

    // Extract system messages as top-level "system" field.
    // OAuth tokens MUST include Claude Code identity system prompt.
    try writeSystem(ar, &js, req.msgs, is_oauth);

    try js.objectField("messages");
    try writeMessages(ar, &js, req.msgs);

    if (req.tools.len > 0) {
        try js.objectField("tools");
        try js.beginArray();
        for (req.tools) |tool| {
            try js.beginObject();
            try js.objectField("name");
            try writeJsonLossy(ar, &js, tool.name);
            try js.objectField("description");
            try writeJsonLossy(ar, &js, tool.desc);
            try js.objectField("input_schema");
            if (tool.schema.len > 0) {
                try js.beginWriteRaw();
                try js.writer.writeAll(tool.schema);
                js.endWriteRaw();
            } else {
                try js.beginObject();
                try js.objectField("type");
                try js.write("object");
                try js.endObject();
            }
            try js.endObject();
        }
        try js.endArray();
    }

    try js.endObject();

    return out.toOwnedSlice() catch return error.OutOfMemory;
}

const claude_code_identity = "You are Claude Code, Anthropic's official CLI for Claude.";

fn writeSystem(alloc: std.mem.Allocator, js: *std.json.Stringify, msgs: []const providers.Msg, is_oauth: bool) !void {
    // Count total system text parts for cache_control on last one
    var total: usize = 0;
    for (msgs) |msg| {
        if (msg.role != .system) continue;
        for (msg.parts) |part| {
            if (part == .text) total += 1;
        }
    }
    // OAuth tokens require Claude Code identity system prompt
    if (is_oauth) total += 1;
    if (total == 0) return;

    try js.objectField("system");
    try js.beginArray();
    var idx: usize = 0;

    // OAuth: prepend Claude Code identity (required by API)
    if (is_oauth) {
        try js.beginObject();
        try js.objectField("type");
        try js.write("text");
        try js.objectField("text");
        try js.write(claude_code_identity);
        idx += 1;
        if (idx == total) {
            try js.objectField("cache_control");
            try js.beginObject();
            try js.objectField("type");
            try js.write("ephemeral");
            try js.endObject();
        }
        try js.endObject();
    }
    for (msgs) |msg| {
        if (msg.role != .system) continue;
        for (msg.parts) |part| {
            switch (part) {
                .text => |text| {
                    try js.beginObject();
                    try js.objectField("type");
                    try js.write("text");
                    try js.objectField("text");
                    try writeJsonLossy(alloc, js, text);
                    // Mark last system block for prompt caching
                    idx += 1;
                    if (idx == total) {
                        try js.objectField("cache_control");
                        try js.beginObject();
                        try js.objectField("type");
                        try js.write("ephemeral");
                        try js.endObject();
                    }
                    try js.endObject();
                },
                else => return error.UnsupportedPartType,
            }
        }
    }
    try js.endArray();
}

fn writeMessages(alloc: std.mem.Allocator, js: *std.json.Stringify, msgs: []const providers.Msg) !void {
    try js.beginArray();

    var prev_role: ?[]const u8 = null;
    var content_open = false;

    for (msgs) |msg| {
        if (msg.role == .system) continue; // handled by writeSystem

        const role: []const u8 = switch (msg.role) {
            .system => return error.UnsupportedRole,
            .user => "user",
            .assistant => "assistant",
            .tool => "user",
        };

        const same = prev_role != null and std.mem.eql(u8, prev_role.?, role);
        if (!same) {
            if (content_open) {
                try js.endArray();
                try js.endObject();
            }
            try js.beginObject();
            try js.objectField("role");
            try js.write(role);
            try js.objectField("content");
            try js.beginArray();
            content_open = true;
        }

        for (msg.parts) |part| {
            try js.beginObject();
            switch (part) {
                .text => |text| {
                    try js.objectField("type");
                    try js.write("text");
                    try js.objectField("text");
                    try writeJsonLossy(alloc, js, text);
                },
                .tool_call => |tc| {
                    try js.objectField("type");
                    try js.write("tool_use");
                    try js.objectField("id");
                    try js.write(tc.id);
                    try js.objectField("name");
                    try writeJsonLossy(alloc, js, tc.name);
                    try js.objectField("input");
                    if (tc.args.len > 0) {
                        try js.beginWriteRaw();
                        try js.writer.writeAll(tc.args);
                        js.endWriteRaw();
                    } else {
                        try js.beginObject();
                        try js.endObject();
                    }
                },
                .tool_result => |tr| {
                    try js.objectField("type");
                    try js.write("tool_result");
                    try js.objectField("tool_use_id");
                    try js.write(tr.id);
                    try js.objectField("content");
                    try writeJsonLossy(alloc, js, tr.output);
                    if (tr.is_err) {
                        try js.objectField("is_error");
                        try js.write(true);
                    }
                },
                .image => |img| {
                    try js.objectField("type");
                    try js.write("image");
                    try js.objectField("source");
                    try js.beginObject();
                    try js.objectField("type");
                    try js.write("base64");
                    try js.objectField("media_type");
                    try js.write(img.mime_type);
                    try js.objectField("data");
                    try js.write(img.data);
                    try js.endObject();
                },
            }
            try js.endObject();
        }

        prev_role = role;
    }

    if (content_open) {
        try js.endArray();
        try js.endObject();
    }

    try js.endArray();
}

// ── Custom Anthropic-compatible endpoint ───────────────────────────────

/// A header the user configured for a custom endpoint.
pub const Header = struct {
    name: []const u8,
    value: []const u8,
};

/// Settings for a custom Anthropic-compatible endpoint.
pub const CompatConfig = struct {
    /// The endpoint root, e.g. "https://proxy.example.com". The request
    /// path is this URL's path plus "/v1/messages", which is where the
    /// Anthropic Messages API lives.
    base_url: []const u8,
    /// The credential. Sent as `x-api-key`, or as `Authorization: Bearer`
    /// when `auth_header` is set (pi's `authHeader`). Null sends no
    /// authorization header at all.
    api_key: ?[]const u8 = null,
    auth_header: bool = false,
    /// Extra headers, appended after the ones pz sets.
    headers: []const Header = &.{},
    /// pi-ai 1.4.0's Anthropic writer: the request body and the beta header a
    /// Pi-profile run sends (see `anthropic_pi.zig`). A Pi-profile run sets
    /// this; pz's native writer is the default.
    pi: bool = false,
    /// pi-ai's OAuth (Claude subscription) mode: Bearer auth and Claude Code's
    /// identity headers instead of `x-api-key`. pi detects it from the token
    /// itself (`isOAuthToken`: the key contains `sk-ant-oat`), and a profile's
    /// `auth.json` may say so directly.
    oauth: bool = false,
};

/// A client for a custom endpoint that speaks the Anthropic Messages API.
///
/// The wire format is Anthropic Messages, not OpenAI chat completions, so
/// this reuses this file's body builder and SSE decoder and replaces only
/// the target and the headers. The endpoint is the one the user named: the
/// hard-wired api.anthropic.com target of the built-in client is never
/// used here, and a base URL that does not name a host is refused.
pub const CompatClient = struct {
    alloc: std.mem.Allocator,
    /// Owns the endpoint strings (base URL, key, header names and values).
    arena: std.heap.ArenaAllocator,
    base: hc.BaseUrl,
    api_key: ?[]const u8,
    auth_header: bool,
    headers: []const Header,
    /// Never OAuth: a custom endpoint carries its own key.
    auth: auth_mod.Result,
    /// The request shape: pi-ai 1.4.0's when the profile is a Pi profile.
    pi: bool = false,
    /// The credential is a Claude subscription token: Bearer auth and Claude
    /// Code's identity headers, the way pi's `isOAuthToken` decides.
    oauth: bool = false,
    provider: providers.Provider = .{ .vt = &compat_provider_vt },
    /// Heap-allocated so the client keeps pointer alignment: `Provider.Bind`
    /// reaches the client with @fieldParentPtr, which needs that.
    http: *std.http.Client,
    el: ?*hc.EventLoop = null,
    cancel: ?*providers.CancelPoll = null,

    pub const InitError = error{ OutOfMemory, InvalidEndpoint };

    /// Copies everything it keeps. A base URL without a host, or with a
    /// scheme pz cannot speak, is an error here: the session fails at
    /// startup instead of on the first turn.
    pub fn init(alloc: std.mem.Allocator, cfg: CompatConfig) InitError!CompatClient {
        var arena = std.heap.ArenaAllocator.init(alloc);
        errdefer arena.deinit();
        const ar = arena.allocator();

        const base = hc.BaseUrl.parse(cfg.base_url);
        if (base.host.len == 0) return error.InvalidEndpoint;
        if (!base.supportedScheme()) return error.InvalidEndpoint;

        const headers = try ar.alloc(Header, cfg.headers.len);
        for (cfg.headers, headers) |src, *dst| {
            dst.* = .{
                .name = try ar.dupe(u8, src.name),
                .value = try ar.dupe(u8, src.value),
            };
        }
        const key: ?[]const u8 = if (cfg.api_key) |k| try ar.dupe(u8, k) else null;

        var auth_res: auth_mod.Result = .{
            .arena = std.heap.ArenaAllocator.init(alloc),
            .auth = .{ .api_key = "" },
        };
        errdefer auth_res.deinit();

        const http = try alloc.create(std.http.Client);
        http.* = .{ .allocator = alloc, .io = iog.get() };
        return .{
            .alloc = alloc,
            .arena = arena,
            .base = base,
            .api_key = key,
            .auth_header = cfg.auth_header,
            .headers = headers,
            .auth = auth_res,
            .pi = cfg.pi,
            .oauth = cfg.oauth,
            .http = http,
        };
    }

    pub fn deinit(self: *CompatClient) void {
        self.http.deinit();
        self.alloc.destroy(self.http);
        self.auth.deinit();
        self.arena.deinit();
    }

    pub fn isSub(_: *const CompatClient) bool {
        return false;
    }

    /// The host this endpoint names, for a report that has to name it
    /// (`Provider.Vt.endpoint`).
    pub fn endpointName(self: *CompatClient, buf: []u8) ?[]const u8 {
        return hc.hostPort(self.base, buf);
    }

    fn start(self: *CompatClient, req: providers.Request) anyerror!*providers.Stream {
        const stream = try self.alloc.create(Stream);
        stream.* = Stream.initFields(self.alloc);
        errdefer {
            stream.arena.deinit();
            self.alloc.destroy(stream);
        }
        // pi-ai `onProviderStreamEvent`: the request's observer sees every raw event.
        try hc.armObserver(stream, self.alloc, req);
        errdefer hc.dropObserver(stream, self.alloc);
        const ar = stream.arena.allocator();

        // The custom endpoint's models are the user's own, so the built-in
        // model table cannot say whether they think: the level the user asked
        // for is sent as given. A Pi profile's endpoint speaks pi-ai's own
        // request, whether the request says so or the client was built for a
        // Pi profile (the run path sets both).
        const pi = req.pi_profile or self.pi;
        const body = if (pi)
            try anthropic_pi.buildBody(ar, req, piSpec(req), self.oauth)
        else
            try buildBodyWithThinking(ar, req, self.oauth, true);
        var hdrs = try self.buildHeaders(ar, req);
        const uri = try self.toUri(ar);

        var slp = hc.RealSleeper{ .el = self.el };
        try hc.retryLoop(
            stream,
            self.http,
            uri,
            body,
            &hdrs,
            &self.auth,
            self.alloc,
            .anthropic,
            null,
            // A custom endpoint never carries an OAuth token, so the offline
            // switch - which only suppresses the OAuth refresh request -
            // cannot apply here.
            false,
            ar,
            &slp,
            rebuildUnsupported,
            self.cancel,
        );

        if (stream.response.head.status != .ok) {
            const secrets: []const []const u8 = if (self.api_key) |key| try ar.dupe([]const u8, &.{key}) else &.{};
            // A Pi profile prints what pi prints: the Anthropic SDK's own
            // message (`anthropic-messages.js:717`), which is
            // `${status} ${JSON.stringify(body)}`. A native run keeps pz's
            // extraction.
            if (self.pi) {
                try hc.formatPiErrBody(stream, ar, .anthropic_messages, "anthropic", secrets);
            } else {
                try hc.formatErrBody(stream, ar, hc.extractJsonErrMsg, secrets);
            }
        } else {
            stream.body_rdr = stream.response.reader(&stream.transfer_buf);
        }
        return &stream.stream;
    }

    /// The request target: the user's host, the path prefix their base URL
    /// carried, and "/v1/messages".
    fn toUri(self: *CompatClient, ar: std.mem.Allocator) !std.Uri {
        const path = try self.base.path(ar, "/v1/messages");
        return .{
            .scheme = self.base.scheme,
            .host = .{ .raw = self.base.host },
            .port = self.base.port,
            .path = .{ .raw = path },
        };
    }

    /// The headers: pz's own, then the credential, then the user's.
    ///
    /// A Pi profile sends pi-ai's headers: an OAuth (Claude subscription)
    /// credential is a Bearer token with Claude Code's identity headers
    /// (`anthropic-messages.js:createClient`), an API key is `x-api-key`, and
    /// the `anthropic-beta` list is the one the writer computed for this
    /// request.
    fn buildHeaders(self: *CompatClient, ar: std.mem.Allocator, req: providers.Request) !std.ArrayListUnmanaged(std.http.Header) {
        var hdrs: std.ArrayListUnmanaged(std.http.Header) = .empty;
        try hdrs.append(ar, .{ .name = "content-type", .value = "application/json" });
        try hdrs.append(ar, .{ .name = "anthropic-version", .value = api_version });
        if (self.api_key) |key| {
            if (self.oauth or self.auth_header) {
                const bearer = try std.fmt.allocPrint(ar, "Bearer {s}", .{key});
                try hdrs.append(ar, .{ .name = "authorization", .value = bearer });
            } else {
                try hdrs.append(ar, .{ .name = "x-api-key", .value = key });
            }
        }
        if (self.oauth) {
            // pi-ai's OAuth client: Claude Code's own identity headers.
            try hdrs.append(ar, .{ .name = "anthropic-dangerous-direct-browser-access", .value = "true" });
            try hdrs.append(ar, .{ .name = "user-agent", .value = anthropic_pi.claude_code_user_agent });
            try hdrs.append(ar, .{ .name = "x-app", .value = "cli" });
        }
        if (req.pi_profile or self.pi) {
            // pi-ai `getBetaFeatures`: a beta list the user declared wins over
            // the one Pi computes.
            var declared = false;
            for (self.headers) |h| {
                if (std.ascii.eqlIgnoreCase(h.name, "anthropic-beta")) declared = true;
            }
            if (!declared) {
                const beta = try anthropic_pi.betaHeaderFor(ar, req, self.oauth);
                if (beta.len > 0) try hdrs.append(ar, .{ .name = "anthropic-beta", .value = beta });
            }
        }
        for (self.headers) |h| {
            try hdrs.append(ar, .{ .name = h.name, .value = h.value });
        }
        // pi-ai `getIdentityHeaders`: the client identity goes below the
        // declared headers, so a declared `User-Agent` wins. A custom endpoint
        // is never OAuth, so the identity always applies in a Pi profile run.
        if (req.pi_profile) {
            try pi_wire.identity.appendIdentityHeaders(ar, std.http.Header, &hdrs, .{
                .base_url = try baseUrlAlloc(self.base, ar),
            }, pi_wire.identity.runIdentity());
        }
        return hdrs;
    }
};

const compat_provider_vt = providers.Provider.Bind(CompatClient, CompatClient.start).vt;


/// The endpoint as a base URL, for pi's attribution rules (`identity.zig`).
fn baseUrlAlloc(base: hc.BaseUrl, ar: std.mem.Allocator) std.mem.Allocator.Error![]u8 {
    if (base.port) |port| {
        return std.fmt.allocPrint(ar, "{s}://{s}:{d}", .{ base.scheme, base.host, port });
    }
    return std.fmt.allocPrint(ar, "{s}://{s}", .{ base.scheme, base.host });
}

/// Only called after an OAuth 401, which a custom endpoint never produces.
fn rebuildUnsupported(_: *auth_mod.Result, _: std.mem.Allocator) anyerror!std.ArrayListUnmanaged(std.http.Header) {
    return error.NotOAuth;
}

// ── Tests ──────────────────────────────────────────────────────────────

const testing = std.testing;
const utf8_case = @import("../../test/utf8_case.zig");

fn testStream() Stream {
    return hc.testStream(Cfg);
}

fn testParse(stream: *Stream, data: []const u8) !?providers.Event {
    return hc.testParse(Cfg, stream, data);
}

fn resetParserState(stream: *Stream) void {
    hc.resetParserState(Cfg, stream);
}

fn expectSnap(comptime src: std.builtin.SourceLocation, got: []u8, comptime want: []const u8) !void {
    try hc.expectSnap(src, got, want);
}

const randSafeToken = hc.randSafeToken;

test "mapStopReason known values" {
    try testing.expectEqual(providers.StopReason.done, mapStopReason("end_turn"));
    try testing.expectEqual(providers.StopReason.max_out, mapStopReason("max_tokens"));
    try testing.expectEqual(providers.StopReason.tool, mapStopReason("tool_use"));
    try testing.expectEqual(providers.StopReason.canceled, mapStopReason("canceled"));
    try testing.expectEqual(providers.StopReason.err, mapStopReason("err"));
}

test "mapStopReason unknown falls back to done" {
    try testing.expectEqual(providers.StopReason.done, mapStopReason("unknown_xyz"));
}

test "sanitizeUtf8 property: output is valid utf8" {
    const pbt = @import("../prop_test.zig");
    try pbt.expectSanValid(sanitizeUtf8, 64, .{ .iterations = 200 });
}

test "sanitizeUtf8 property: valid utf8 is preserved" {
    const pbt = @import("../prop_test.zig");
    try pbt.expectSanPreserves(sanitizeUtf8, 24, .{ .iterations = 200 });
}

test "provider api message redacts secret-bearing body" {
    const audit = @import("../audit.zig");
    const safe = try sanitizeUtf8(testing.allocator,
        \\{"error":{"message":"authorization: bearer sk-live"}}
    );
    const msg = hc.extractJsonErrMsg(safe) orelse return error.TestUnexpectedResult;
    const redacted = try audit.redactTextAlloc(testing.allocator, msg, .@"pub");
    defer testing.allocator.free(redacted);
    const err = try std.fmt.allocPrint(testing.allocator, "401 {s}", .{redacted});
    defer testing.allocator.free(err);

    try testing.expect(std.mem.indexOf(u8, err, "sk-live") == null);
    try testing.expect(std.mem.indexOf(u8, err, "[secret:") != null);
}

test "parseSseData text delta" {
    var stream = testStream();
    defer stream.arena.deinit();

    const ev = try testParse(&stream,
        \\{"type":"content_block_delta","delta":{"type":"text_delta","text":"hello"}}
    );
    try testing.expect(ev != null);
    try testing.expectEqualStrings("hello", ev.?.text);
}

test "parseSseData thinking delta" {
    var stream = testStream();
    defer stream.arena.deinit();

    const ev = try testParse(&stream,
        \\{"type":"content_block_delta","delta":{"type":"thinking_delta","thinking":"hmm"}}
    );
    try testing.expect(ev != null);
    try testing.expectEqualStrings("hmm", ev.?.thinking);
}

test "parseSseData message_start extracts usage" {
    var stream = testStream();
    defer stream.arena.deinit();

    const ev = try testParse(&stream,
        \\{"type":"message_start","message":{"usage":{"input_tokens":100,"cache_read_input_tokens":50,"cache_creation_input_tokens":25}}}
    );
    try testing.expect(ev == null);
    try testing.expectEqual(@as(u64, 100), stream.in_tok);
    try testing.expectEqual(@as(u64, 50), stream.cache_read);
    try testing.expectEqual(@as(u64, 25), stream.ext.cache_write);
}

// pi-ai parses the streamed partial JSON, so a call without arguments is `{}`.
test "parseSseData tool_use without argument deltas reports an empty object" {
    var stream = testStream();
    defer stream.arena.deinit();
    defer stream.ext.tool_id.deinit(testing.allocator);
    defer stream.tool_name.deinit(testing.allocator);
    defer stream.tool_args.deinit(testing.allocator);
    _ = try testParse(&stream,
        \\{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"t1","name":"todo_read","input":{}}}
    );
    _ = try testParse(&stream,
        \\{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":""}}
    );
    const ev = (try testParse(&stream,
        \\{"type":"content_block_stop","index":0}
    )).?;
    try testing.expectEqualStrings("t1", ev.tool_call.id);
    try testing.expectEqualStrings("{}", ev.tool_call.args);
}

test "parseSseData tool_use block accumulates" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    var stream = testStream();
    defer stream.arena.deinit();
    defer stream.ext.tool_id.deinit(testing.allocator);
    defer stream.tool_name.deinit(testing.allocator);
    defer stream.tool_args.deinit(testing.allocator);

    // Start tool block
    _ = try testParse(&stream,
        \\{"type":"content_block_start","content_block":{"type":"tool_use","id":"t1","name":"bash"}}
    );

    // Accumulate args
    _ = try testParse(&stream,
        \\{"type":"content_block_delta","delta":{"type":"input_json_delta","partial_json":"{\"cmd\":"}}
    );
    _ = try testParse(&stream,
        \\{"type":"content_block_delta","delta":{"type":"input_json_delta","partial_json":"\"ls\"}"}}
    );
    const state_snap = try std.fmt.allocPrint(testing.allocator, "in_tool={any}\nid={s}\nname={s}\nargs={s}\n", .{
        stream.in_tool,
        stream.ext.tool_id.items,
        stream.tool_name.items,
        stream.tool_args.items,
    });
    defer testing.allocator.free(state_snap);
    try oh.snap(@src(),
        \\[]u8
        \\  "in_tool=true
        \\id=t1
        \\name=bash
        \\args={"cmd":"ls"}
        \\"
    ).expectEqual(state_snap);

    // Stop — should emit tool_call event
    const ev = try testParse(&stream,
        \\{"type":"content_block_stop"}
    );
    const tc = switch (ev orelse return error.TestUnexpectedResult) {
        .tool_call => |tool_call| tool_call,
        else => return error.TestUnexpectedResult,
    };
    const ev_snap = try std.fmt.allocPrint(testing.allocator, "id={s}\nname={s}\nargs={s}\nin_tool={any}\n", .{
        tc.id,
        tc.name,
        tc.args,
        stream.in_tool,
    });
    defer testing.allocator.free(ev_snap);
    try oh.snap(@src(),
        \\[]u8
        \\  "id=t1
        \\name=bash
        \\args={"cmd":"ls"}
        \\in_tool=false
        \\"
    ).expectEqual(ev_snap);
}

test "parseSseData message_delta stop reason and usage" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    var stream = testStream();
    defer stream.arena.deinit();

    stream.in_tok = 100;

    const ev = try testParse(&stream,
        \\{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":42}}
    );
    const usage = switch (ev orelse return error.TestUnexpectedResult) {
        .usage => |got| got,
        else => return error.TestUnexpectedResult,
    };
    const pending = switch (stream.pending orelse return error.TestUnexpectedResult) {
        .stop => |stop| stop,
        else => return error.TestUnexpectedResult,
    };
    const snap = try std.fmt.allocPrint(testing.allocator, "usage={d}|{d}|{d}\npending={s}\ndone={any}\n", .{
        usage.in_tok,
        usage.out_tok,
        usage.tot_tok,
        @tagName(pending.reason),
        stream.done,
    });
    defer testing.allocator.free(snap);
    try oh.snap(@src(),
        \\[]u8
        \\  "usage=100|42|142
        \\pending=done
        \\done=true
        \\"
    ).expectEqual(snap);
}

test "parseSseData property randomized tool_use lifecycle preserves args and tool stop" {
    var stream = testStream();
    defer stream.arena.deinit();
    defer stream.ext.tool_id.deinit(testing.allocator);
    defer stream.tool_name.deinit(testing.allocator);
    defer stream.tool_args.deinit(testing.allocator);

    var prng = std.Random.DefaultPrng.init(0xa17a_c0de);
    const rnd = prng.random();

    var iter: usize = 0;
    while (iter < 128) : (iter += 1) {
        resetParserState(&stream);

        var id_buf: [24]u8 = undefined;
        const call_id = try std.fmt.bufPrint(&id_buf, "tool-{d}", .{iter});

        var head_buf: [16]u8 = undefined;
        const args_head = randSafeToken(rnd, &head_buf);
        var tail_buf: [16]u8 = undefined;
        const args_tail = randSafeToken(rnd, &tail_buf);

        var full_buf: [64]u8 = undefined;
        const args_full = try std.fmt.bufPrint(&full_buf, "{s}{s}", .{ args_head, args_tail });

        var ev_start_buf: [256]u8 = undefined;
        const ev_start = try std.fmt.bufPrint(
            &ev_start_buf,
            "{{\"type\":\"content_block_start\",\"content_block\":{{\"type\":\"tool_use\",\"id\":\"{s}\",\"name\":\"bash\"}}}}",
            .{call_id},
        );
        try testing.expect((try testParse(&stream, ev_start)) == null);

        var ev_head_buf: [256]u8 = undefined;
        const ev_head = try std.fmt.bufPrint(
            &ev_head_buf,
            "{{\"type\":\"content_block_delta\",\"delta\":{{\"type\":\"input_json_delta\",\"partial_json\":\"{s}\"}}}}",
            .{args_head},
        );
        try testing.expect((try testParse(&stream, ev_head)) == null);

        var ev_tail_buf: [256]u8 = undefined;
        const ev_tail = try std.fmt.bufPrint(
            &ev_tail_buf,
            "{{\"type\":\"content_block_delta\",\"delta\":{{\"type\":\"input_json_delta\",\"partial_json\":\"{s}\"}}}}",
            .{args_tail},
        );
        try testing.expect((try testParse(&stream, ev_tail)) == null);

        const tool_ev = (try testParse(&stream, "{\"type\":\"content_block_stop\"}")) orelse return error.TestUnexpectedResult;
        switch (tool_ev) {
            .tool_call => |tc| {
                try testing.expectEqualStrings(call_id, tc.id);
                try testing.expectEqualStrings("bash", tc.name);
                // pi-ai 1.4.0 settles a finished block with
                // `parseToolCallArguments(block.partialJson)`
                // (`anthropic-messages.js:628`). The two fragments joined are a
                // random token, not a JSON object, so the call is `{}` plus an
                // `argumentsError` that carries the text: that text is what
                // proves the two deltas were joined in order.
                try testing.expectEqualStrings("{}", tc.args);
                const message = tc.arguments_error orelse return error.TestUnexpectedResult;
                try testing.expect(std.mem.endsWith(u8, message, args_full));
            },
            else => return error.TestUnexpectedResult,
        }

        const usage_ev = (try testParse(
            &stream,
            "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":7}}",
        )) orelse return error.TestUnexpectedResult;
        switch (usage_ev) {
            .usage => |usage| {
                try testing.expectEqual(@as(u64, 0), usage.in_tok);
                try testing.expectEqual(@as(u64, 7), usage.out_tok);
                try testing.expectEqual(@as(u64, 7), usage.tot_tok);
            },
            else => return error.TestUnexpectedResult,
        }
        try testing.expect(stream.pending != null);
        try testing.expectEqual(providers.StopReason.tool, stream.pending.?.stop.reason);
    }
}

test "parseSseData unknown type returns null" {
    var stream = testStream();
    defer stream.arena.deinit();

    const ev = try testParse(&stream,
        \\{"type":"ping"}
    );
    try testing.expect(ev == null);
}

test "parseSseData invalid json returns null" {
    var stream = testStream();
    defer stream.arena.deinit();

    const ev = try testParse(&stream, "not json at all");
    try testing.expect(ev == null);
}

test "parseSseData fuzz random payloads do not crash parser state" {
    var stream = testStream();
    defer stream.arena.deinit();
    defer stream.ext.tool_id.deinit(testing.allocator);
    defer stream.tool_name.deinit(testing.allocator);
    defer stream.tool_args.deinit(testing.allocator);

    var prng = std.Random.DefaultPrng.init(0xa17a_f022);
    const rnd = prng.random();

    var seed: usize = 0;
    while (seed < 4096) : (seed += 1) {
        resetParserState(&stream);

        const len = rnd.intRangeAtMost(usize, 0, 192);
        var buf: [192]u8 = undefined;
        rnd.bytes(buf[0..len]);

        var out: std.ArrayListUnmanaged(u8) = .empty;
        defer out.deinit(testing.allocator);
        try out.appendSlice(testing.allocator, "{\"type\":\"");
        try out.appendSlice(testing.allocator, buf[0..@min(len, 24)]);
        try out.appendSlice(testing.allocator, "\",\"delta\":{\"type\":\"");
        if (len > 24) try out.appendSlice(testing.allocator, buf[24..@min(len, 48)]);
        try out.appendSlice(testing.allocator, "\",\"partial_json\":\"");
        if (len > 48) try out.appendSlice(testing.allocator, buf[48..len]);
        try out.appendSlice(testing.allocator, "\"}}");

        const ar = stream.arena.allocator();
        const copy = try ar.dupe(u8, out.items);
        _ = stream.parseSseData(copy) catch |err| {
            if (err == error.OutOfMemory) return err;
            return error.TestUnexpectedResult;
        };
    }
}

test "buildBody minimal request" {
    const msgs = [_]providers.Msg{
        .{ .role = .user, .parts = &.{.{ .text = "hi" }} },
    };
    const body = try testBuildBody(testing.allocator, .{
        .model = "claude-sonnet-4-20250514",
        .msgs = &msgs,
        .opts = .{ .thinking = .off },
    });
    defer testing.allocator.free(body);
    try expectSnap(@src(), body,
        \\[]u8
        \\  "{"model":"claude-sonnet-4-20250514","max_tokens":16384,"stream":true,"messages":[{"role":"user","content":[{"type":"text","text":"hi"}]}]}"
    );
}

test "buildBody includes temp top_p and stop sequences" {
    const msgs = [_]providers.Msg{
        .{ .role = .user, .parts = &.{.{ .text = "hi" }} },
    };
    const stops = [_][]const u8{ "END", "STOP" };
    const body = try testBuildBody(testing.allocator, .{
        .model = "claude-sonnet-4-20250514",
        .msgs = &msgs,
        .opts = .{
            .thinking = .off,
            .temp = 0.25,
            .top_p = 0.9,
            .stop = stops[0..],
        },
    });
    defer testing.allocator.free(body);
    try expectSnap(@src(), body,
        \\[]u8
        \\  "{"model":"claude-sonnet-4-20250514","max_tokens":16384,"stream":true,"temperature":0.25,"top_p":0.8999999761581421,"stop_sequences":["END","STOP"],"messages":[{"role":"user","content":[{"type":"text","text":"hi"}]}]}"
    );
}

test "buildBody with system message and cache_control" {
    const msgs = [_]providers.Msg{
        .{ .role = .system, .parts = &.{.{ .text = "You are helpful." }} },
        .{ .role = .user, .parts = &.{.{ .text = "hi" }} },
    };
    const body = try testBuildBody(testing.allocator, .{
        .model = "claude-sonnet-4-20250514",
        .msgs = &msgs,
        .opts = .{ .thinking = .off },
    });
    defer testing.allocator.free(body);
    try expectSnap(@src(), body,
        \\[]u8
        \\  "{"model":"claude-sonnet-4-20250514","max_tokens":16384,"stream":true,"system":[{"type":"text","text":"You are helpful.","cache_control":{"type":"ephemeral"}}],"messages":[{"role":"user","content":[{"type":"text","text":"hi"}]}]}"
    );
}

test "buildBody with tools" {
    const msgs = [_]providers.Msg{
        .{ .role = .user, .parts = &.{.{ .text = "run ls" }} },
    };
    const tools = [_]providers.Tool{
        .{ .name = "bash", .desc = "Run commands", .schema = "{\"type\":\"object\",\"properties\":{\"cmd\":{\"type\":\"string\"}}}" },
    };
    const body = try testBuildBody(testing.allocator, .{
        .model = "claude-sonnet-4-20250514",
        .msgs = &msgs,
        .tools = &tools,
        .opts = .{ .thinking = .off },
    });
    defer testing.allocator.free(body);
    try expectSnap(@src(), body,
        \\[]u8
        \\  "{"model":"claude-sonnet-4-20250514","max_tokens":16384,"stream":true,"messages":[{"role":"user","content":[{"type":"text","text":"run ls"}]}],"tools":[{"name":"bash","description":"Run commands","input_schema":{"type":"object","properties":{"cmd":{"type":"string"}}}}]}"
    );
}

test "buildBody thinking adaptive" {
    const msgs = [_]providers.Msg{
        .{ .role = .user, .parts = &.{.{ .text = "think" }} },
    };
    const body = try testBuildBody(testing.allocator, .{
        .model = "claude-opus-4-20250514",
        .msgs = &msgs,
        .opts = .{ .thinking = .adaptive },
    });
    defer testing.allocator.free(body);
    try expectSnap(@src(), body,
        \\[]u8
        \\  "{"model":"claude-opus-4-20250514","max_tokens":16384,"stream":true,"messages":[{"role":"user","content":[{"type":"text","text":"think"}]}]}"
    );
}

test "buildBody thinking budget" {
    const msgs = [_]providers.Msg{
        .{ .role = .user, .parts = &.{.{ .text = "think" }} },
    };
    const body = try testBuildBody(testing.allocator, .{
        .model = "claude-sonnet-4-20250514",
        .msgs = &msgs,
        .opts = .{ .thinking = .budget, .thinking_budget = 8192 },
    });
    defer testing.allocator.free(body);
    try expectSnap(@src(), body,
        \\[]u8
        \\  "{"model":"claude-sonnet-4-20250514","max_tokens":16384,"stream":true,"thinking":{"type":"enabled","budget_tokens":8192},"messages":[{"role":"user","content":[{"type":"text","text":"think"}]}]}"
    );
}

test "buildBody thinking budget exceeds max_tokens" {
    const msgs = [_]providers.Msg{
        .{ .role = .user, .parts = &.{.{ .text = "think" }} },
    };
    const body = try testBuildBody(testing.allocator, .{
        .model = "claude-opus-4-20250514",
        .msgs = &msgs,
        .opts = .{ .thinking = .budget, .thinking_budget = 32768 },
    });
    defer testing.allocator.free(body);
    try expectSnap(@src(), body,
        \\[]u8
        \\  "{"model":"claude-opus-4-20250514","max_tokens":49152,"stream":true,"thinking":{"type":"enabled","budget_tokens":32768},"messages":[{"role":"user","content":[{"type":"text","text":"think"}]}]}"
    );
}

test "buildBody message merging same roles" {
    const msgs = [_]providers.Msg{
        .{ .role = .user, .parts = &.{.{ .text = "one" }} },
        .{ .role = .user, .parts = &.{.{ .text = "two" }} },
        .{ .role = .assistant, .parts = &.{.{ .text = "reply" }} },
    };
    const body = try testBuildBody(testing.allocator, .{
        .model = "claude-sonnet-4-20250514",
        .msgs = &msgs,
        .opts = .{ .thinking = .off },
    });
    defer testing.allocator.free(body);
    try expectSnap(@src(), body,
        \\[]u8
        \\  "{"model":"claude-sonnet-4-20250514","max_tokens":16384,"stream":true,"messages":[{"role":"user","content":[{"type":"text","text":"one"},{"type":"text","text":"two"}]},{"role":"assistant","content":[{"type":"text","text":"reply"}]}]}"
    );
}

test "buildBody tool_call and tool_result" {
    const msgs = [_]providers.Msg{
        .{ .role = .user, .parts = &.{.{ .text = "run ls" }} },
        .{ .role = .assistant, .parts = &.{.{ .tool_call = .{
            .id = "tc1",
            .name = "bash",
            .args = "{\"cmd\":\"ls\"}",
        } }} },
        .{ .role = .tool, .parts = &.{.{ .tool_result = .{
            .id = "tc1",
            .output = "file.txt",
        } }} },
    };
    const body = try testBuildBody(testing.allocator, .{
        .model = "claude-sonnet-4-20250514",
        .msgs = &msgs,
        .opts = .{ .thinking = .off },
    });
    defer testing.allocator.free(body);
    try expectSnap(@src(), body,
        \\[]u8
        \\  "{"model":"claude-sonnet-4-20250514","max_tokens":16384,"stream":true,"messages":[{"role":"user","content":[{"type":"text","text":"run ls"}]},{"role":"assistant","content":[{"type":"tool_use","id":"tc1","name":"bash","input":{"cmd":"ls"}}]},{"role":"user","content":[{"type":"tool_result","tool_use_id":"tc1","content":"file.txt"}]}]}"
    );
}

test "buildBody tool_result error flag" {
    const msgs = [_]providers.Msg{
        .{ .role = .user, .parts = &.{.{ .text = "run bad" }} },
        .{ .role = .assistant, .parts = &.{.{ .tool_call = .{
            .id = "tc2",
            .name = "bash",
            .args = "{}",
        } }} },
        .{ .role = .tool, .parts = &.{.{ .tool_result = .{
            .id = "tc2",
            .output = "command failed",
            .is_err = true,
        } }} },
    };
    const body = try testBuildBody(testing.allocator, .{
        .model = "claude-sonnet-4-20250514",
        .msgs = &msgs,
        .opts = .{ .thinking = .off },
    });
    defer testing.allocator.free(body);
    try expectSnap(@src(), body,
        \\[]u8
        \\  "{"model":"claude-sonnet-4-20250514","max_tokens":16384,"stream":true,"messages":[{"role":"user","content":[{"type":"text","text":"run bad"}]},{"role":"assistant","content":[{"type":"tool_use","id":"tc2","name":"bash","input":{}}]},{"role":"user","content":[{"type":"tool_result","tool_use_id":"tc2","content":"command failed","is_error":true}]}]}"
    );
}

test "buildBody replaces invalid utf8 tool output lossy" {
    const msgs = [_]providers.Msg{
        .{ .role = .user, .parts = &.{.{ .text = "run" }} },
        .{ .role = .assistant, .parts = &.{.{ .tool_call = .{
            .id = "tc2",
            .name = "bash",
            .args = "{}",
        } }} },
        .{ .role = .tool, .parts = &.{.{ .tool_result = .{
            .id = "tc2",
            .output = utf8_case.bad_tool_out[0..],
        } }} },
    };
    const body = try testBuildBody(testing.allocator, .{
        .model = "claude-sonnet-4-20250514",
        .msgs = &msgs,
        .opts = .{ .thinking = .off },
    });
    defer testing.allocator.free(body);
    try expectSnap(@src(), body,
        \\[]u8
        \\  "{"model":"claude-sonnet-4-20250514","max_tokens":16384,"stream":true,"messages":[{"role":"user","content":[{"type":"text","text":"run"}]},{"role":"assistant","content":[{"type":"tool_use","id":"tc2","name":"bash","input":{}}]},{"role":"user","content":[{"type":"tool_result","tool_use_id":"tc2","content":"o?k?"}]}]}"
    );
}

test "compat client: the request target is the user's endpoint, never Anthropic's" {
    var c = try CompatClient.init(testing.allocator, .{
        .base_url = "http://127.0.0.1:8080/gw",
        .api_key = "sk-test",
    });
    defer c.deinit();

    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const uri = try c.toUri(ar.allocator());
    try testing.expectEqualStrings("http", uri.scheme);
    try testing.expectEqualStrings("127.0.0.1", uri.host.?.raw);
    try testing.expectEqual(@as(?u16, 8080), uri.port);
    try testing.expectEqualStrings("/gw/v1/messages", uri.path.raw);
}

test "compat client: the key and the custom headers go out" {
    var c = try CompatClient.init(testing.allocator, .{
        .base_url = "http://127.0.0.1:8080",
        .api_key = "sk-test",
        .headers = &.{.{ .name = "x-portkey-api-key", .value = "pv" }},
    });
    defer c.deinit();

    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const hdrs = try c.buildHeaders(ar.allocator(), .{ .model = "m", .msgs = &.{} });

    var saw_key = false;
    var saw_custom = false;
    for (hdrs.items) |h| {
        if (std.mem.eql(u8, h.name, "x-api-key") and std.mem.eql(u8, h.value, "sk-test")) saw_key = true;
        if (std.mem.eql(u8, h.name, "x-portkey-api-key") and std.mem.eql(u8, h.value, "pv")) saw_custom = true;
    }
    try testing.expect(saw_key);
    try testing.expect(saw_custom);
}

test "compat client: authHeader sends the key as a bearer token" {
    var c = try CompatClient.init(testing.allocator, .{
        .base_url = "http://127.0.0.1:8080",
        .api_key = "sk-test",
        .auth_header = true,
    });
    defer c.deinit();

    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const hdrs = try c.buildHeaders(ar.allocator(), .{ .model = "m", .msgs = &.{} });

    var saw_bearer = false;
    for (hdrs.items) |h| {
        if (std.mem.eql(u8, h.name, "authorization") and std.mem.eql(u8, h.value, "Bearer sk-test")) saw_bearer = true;
    }
    try testing.expect(saw_bearer);
}

test "compat client: an endpoint without a host is refused" {
    try testing.expectError(error.InvalidEndpoint, CompatClient.init(testing.allocator, .{ .base_url = "" }));
    try testing.expectError(error.InvalidEndpoint, CompatClient.init(testing.allocator, .{ .base_url = "ftp://x.test" }));
}

test "compat body: the thinking level reaches a custom endpoint's request" {
    // The custom endpoint's models are the user's own, so the built-in model
    // table cannot say whether they think: the level is sent as given.
    const parts = [_]providers.Part{.{ .text = "x" }};
    const msgs = [_]providers.Msg{.{ .role = .user, .parts = &parts }};
    const body = try buildBodyWithThinking(testing.allocator, .{
        .model = "some-proxy-model",
        .msgs = &msgs,
        .opts = .{ .thinking = .budget, .thinking_budget = 4096 },
    }, false, true);
    defer testing.allocator.free(body);
    try testing.expect(std.mem.indexOf(u8, body, "\"thinking\":{\"type\":\"enabled\",\"budget_tokens\":4096}") != null);
}

test "supportsThinking" {    try testing.expect(supportsThinking("claude-opus-4-20250514"));
    try testing.expect(supportsThinking("claude-sonnet-4-20250514"));
    try testing.expect(!supportsThinking("claude-haiku-3-20240307"));
    try testing.expect(!supportsThinking("claude-3-5-sonnet-20241022"));
}

test "SseStream error mode emits err then stop" {
    var stream = testStream();
    defer stream.arena.deinit();

    stream.err_mode = true;
    stream.err_text = "401 unauthorized";

    const ev1 = try stream.next();
    try testing.expect(ev1 != null);
    try testing.expectEqualStrings("401 unauthorized", ev1.?.err);

    const ev2 = try stream.next();
    try testing.expect(ev2 != null);
    try testing.expectEqual(providers.StopReason.err, ev2.?.stop.reason);

    const ev3 = try stream.next();
    try testing.expect(ev3 == null);
}

test "SseStream pending delivery via next" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    var stream = testStream();
    defer stream.arena.deinit();

    // Simulate message_delta setting pending stop
    stream.done = true;
    stream.pending = .{ .stop = .{ .reason = .tool } };

    const ev = try stream.next();
    const snap = try std.fmt.allocPrint(testing.allocator, "reason={s}\n", .{
        @tagName(ev.?.stop.reason),
    });
    defer testing.allocator.free(snap);
    try oh.snap(@src(),
        \\[]u8
        \\  "reason=tool
        \\"
    ).expectEqual(snap);

    // After pending consumed, done=true returns null
    try testing.expect((try stream.next()) == null);
}

test "SseStream done returns null" {
    var stream = testStream();
    defer stream.arena.deinit();
    stream.done = true;
    try testing.expect((try stream.next()) == null);
}

test "fuzz parseSseData survives arbitrary bytes" {
    var stream = testStream();
    defer stream.arena.deinit();
    defer stream.ext.tool_id.deinit(testing.allocator);
    defer stream.tool_name.deinit(testing.allocator);
    defer stream.tool_args.deinit(testing.allocator);

    try std.testing.fuzz(&stream, struct {
        fn f(s: *Stream, smith: *std.testing.Smith) anyerror!void {
            const input = smith.in orelse "";
            resetParserState(s);
            const ar = s.arena.allocator();
            const copy = try ar.dupe(u8, input);
            _ = s.parseSseData(copy) catch {};
        }
    }.f, .{ .corpus = &.{
        "{\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"hi\"}}",
        "{\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":1}}}",
        "{\"type\":\"content_block_stop\"}",
        "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}",
        "",
        "not json",
        "\xff\xfe\x00\x01",
        "{\"type\":\"ping\"}",
    } });
}
