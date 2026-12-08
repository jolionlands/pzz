//! OpenAI Responses API client.
const std = @import("std");
const providers = @import("api.zig");
const auth_mod = @import("auth.zig");
const hc = @import("http_client.zig");
const responses_mod = @import("openai_responses.zig");
const transcript_mod = @import("transcript.zig");
const text_mod = @import("text.zig");
const models_json = @import("models_json.zig");
/// pz's built-in model catalog: the only model facts the built-in OpenAI
/// provider has when it writes pi-ai's request (a Pi profile's models.json
/// entry supplies its own dial instead).
const builtin_models = @import("models.zig");
const jstext = @import("../jstext.zig");
/// pi-ai 1.4.0 `utils/identity.js`: the `User-Agent` and attribution headers.
const identity = @import("identity.zig");
/// pi's `detectCompat`: the cache and routing-affinity facts a native
/// chat-completions request takes from the model (`pi_wire.cacheFacts`).
const pi_wire = @import("pi_wire.zig");
const cs = @import("constrained_sampling.zig");
const pj = @import("../pi_stream_json.zig");
const pi_http_error = @import("pi_http_error.zig");

const default_max_output_tokens: u32 = 16384;

/// The built-in OpenAI endpoint, as a base URL.
///
/// A models.json entry that patches the built-in provider without naming an
/// endpoint of its own keeps it, the way pi keeps a base model's own
/// `baseUrl` when the file names none (pi's `applyModelsJson`).
pub const builtin_base_url = "https://" ++ Endpoint.default_host ++ Endpoint.default_prefix;

pub const Cfg = struct {
    pub const provider_tag = auth_mod.Provider.openai;
    pub const api_host = Endpoint.default_host;
    pub const api_path = Endpoint.default_prefix ++ Endpoint.responses_route;
    /// The endpoint the built-in provider ships with, and the route appended
    /// to it. pi-ai hands the OpenAI SDK `baseURL: model.baseUrl` and the SDK
    /// appends `/responses`, so a models.json `baseUrl` that patches this
    /// provider is read the same way.
    pub const default_base_url = builtin_base_url;
    pub const route = Endpoint.responses_route;

    pub const ExtFields = struct {
        saw_tool_call: bool,
        tool_call_id: std.ArrayListUnmanaged(u8),
    };

    pub fn ext_init() ExtFields {
        return .{ .saw_tool_call = false, .tool_call_id = .empty };
    }

    pub fn ext_deinit(self: *Stream, alloc: std.mem.Allocator) void {
        self.ext.tool_call_id.deinit(alloc);
    }

    pub fn ext_reset(self: *Stream) void {
        self.ext.saw_tool_call = false;
        self.ext.tool_call_id.clearRetainingCapacity();
    }

    pub fn buildAuthHeaders(auth: *auth_mod.Result, ar: std.mem.Allocator) anyerror!std.ArrayListUnmanaged(std.http.Header) {
        // Zero Endpoint reproduces the historical header set exactly.
        return (Endpoint{}).buildHeaders(auth, ar);
    }

    /// The headers of one request. A Pi-profile request carries pi's client
    /// identity (`utils/identity.js`) below the endpoint's own headers, so a
    /// declared `User-Agent` wins.
    pub fn buildAuthHeadersFor(
        auth: *auth_mod.Result,
        req: providers.Request,
        ar: std.mem.Allocator,
    ) anyerror!std.ArrayListUnmanaged(std.http.Header) {
        var hdrs = try (Endpoint{}).buildHeaders(auth, ar);
        if (!req.pi_profile) return hdrs;
        try identity.appendIdentityHeaders(ar, std.http.Header, &hdrs, .{
            .provider = "openai",
            .base_url = builtin_base_url,
        }, identity.runIdentity());
        return hdrs;
    }

    pub fn buildBody(alloc: std.mem.Allocator, req: providers.Request, is_oauth: bool) ![]u8 {
        // A Pi-profile run sends pi-ai 1.4.0's `openai-responses` request (P-20).
        // The built-in provider has no models.json entry to carry the model
        // facts, so the dial comes from the built-in catalog and the credential
        // kind (`Cfg.buildBody` does not see the key's bytes).
        if (req.pi_profile) return buildPiBody(alloc, req, builtinPiDial(req, is_oauth));
        // Zero Compat keeps the Responses-API body byte-for-byte as before.
        return buildBodyFor(alloc, req, .{});
    }

    pub fn parseSseData(self: *Stream, data: []const u8) anyerror!?providers.Event {
        return parseSseDataImpl(self, data);
    }
};

pub const Client = hc.SseClient(Cfg);
const Stream = hc.SseStream(Cfg);

const sanitizeUtf8 = hc.sanitizeUtf8;
const writeJsonLossy = hc.writeJsonLossy;
// ── OpenAI-compatible endpoint ───────────────────────────────────────────
//
// A caller (models.json / CLI) hands this provider an `Endpoint` to aim it at
// any OpenAI-compatible server instead of api.openai.com. The zero value
// (`Endpoint{}`) leaves host, path, headers and body bytes exactly as they
// were: same target, same header order, same JSON.
//
// Wiring note: `hc.SseClient` builds the request URI from the comptime
// `Cfg.api_host` / `Cfg.api_path` pair (see http_client.zig providerStart), so
// a runtime endpoint only reaches the socket once that generic consumes an
// Endpoint. Everything on this side of that hop lives here and is tested
// below: `Endpoint.parts`, `Endpoint.toUri`, `Endpoint.urlAlloc`,
// `Endpoint.buildHeaders` and `openai.buildBodyFor`.

/// Request dialects an OpenAI-compatible server can speak.
pub const Api = enum {
    /// OpenAI Responses API — pz's built-in dialect, unchanged.
    responses,
    /// OpenAI Chat Completions API — what most third-party servers expose.
    chat_completions,
};

/// Name of the reply-length cap. Servers disagree; the wrong name is a 400.
pub const MaxTokensField = enum {
    /// Responses API (pz default, unchanged).
    max_output_tokens,
    /// Chat Completions on most third-party servers.
    max_tokens,
    /// Chat Completions on newer OpenAI models.
    max_completion_tokens,
    /// Send no cap at all.
    omit,

    pub fn fieldName(self: MaxTokensField) ?[]const u8 {
        return switch (self) {
            .omit => null,
            else => @tagName(self),
        };
    }
};

/// Knobs for servers that reject part of the OpenAI request shape.
pub const Compat = struct {
    api: Api = .responses,
    max_tokens_field: MaxTokensField = .max_output_tokens,
    /// Responses-only field; some servers 400 on it.
    send_store: bool = true,
    /// The chat-completions body carries `"store": false` when the endpoint
    /// accepts the field (pi's `compat.supportsStore`). The Responses API has
    /// a `store` field of its own, which `send_store` governs.
    chat_store: bool = false,
    /// The chat-completions body carries `"stream_options":
    /// {"include_usage": true}` (pi's `compat.supportsUsageInStreaming`). It is
    /// what makes a streaming server report the usage chunk a cache hit is
    /// read from.
    stream_usage: bool = true,
    /// The chat-completions body carries `prompt_cache_key`, the session id
    /// clamped to pi's 64 code points (pi:
    /// `model.baseUrl.includes("api.openai.com")`).
    prompt_cache_key: bool = false,
    /// The request carries pi's session-affinity headers (pi's
    /// `compat.sendSessionAffinityHeaders`), in `affinity_format`.
    session_affinity: bool = false,
    /// pi's `compat.sessionAffinityFormat`.
    affinity_format: pi_wire.AffinityFormat = .openai,
    /// The chat-completions body carries the system turn as a `developer`
    /// message when the endpoint supports that role (pi's
    /// `compat.supportsDeveloperRole`).
    developer_role: bool = false,
    /// The chat-completions body carries the tool's `strict` flag when the
    /// endpoint supports it (pi's `compat.supportsStrictMode`).
    strict_mode: bool = false,
    /// Responses-only object; some servers 400 on it.
    send_reasoning: bool = true,
    /// The sampling default the model asks for. It fills in what the request
    /// does not set; the request's own value wins.
    temperature: ?f32 = null,
    top_p: ?f32 = null,
    /// A Pi-profile run's pi-ai 1.4.0 dial (`buildPiBody`). Null — the default — keeps
    /// the native body byte for byte; the native path never sets it.
    pi: ?Pi = null,
};

/// How the key is presented. `bearer` matches OpenAI; `raw` matches gateways
/// that want the bare key; `none` sends no authorization header at all.
pub const AuthStyle = enum { bearer, raw, none };

pub const Header = struct {
    name: []const u8,
    value: []const u8,
};

pub const Endpoint = struct {
    /// e.g. "https://api.example.com/v1". Empty means OpenAI itself.
    base_url: []const u8 = "",
    /// Overrides the stored credential when set.
    api_key: ?[]const u8 = null,
    auth_style: AuthStyle = .bearer,
    /// Appended last; a name that matches one already present replaces it
    /// in place (case-insensitively) instead of duplicating it.
    headers: []const Header = &.{},
    compat: Compat = .{},

    pub const HdrList = std.ArrayListUnmanaged(std.http.Header);
    pub const BuildError = error{ OutOfMemory, InvalidEndpoint, InvalidHeader };

    /// The unconfigured target — what an empty Endpoint resolves to.
    pub const default_host = "api.openai.com";
    pub const default_prefix = "/v1";
    pub const chat_completions_route = "/chat/completions";
    pub const responses_route = "/responses";

    /// Composed request target. `scheme`/`host` borrow from `base_url`;
    /// `path` is owned by the allocator passed in.
    pub const Parts = struct {
        scheme: []const u8,
        host: []const u8,
        port: ?u16,
        path: []const u8,
    };

    pub fn isConfigured(self: Endpoint) bool {
        return self.base_url.len > 0;
    }

    /// Segment appended to the base: `/chat/completions` for the
    /// chat-completions dialect, `/responses` for the Responses API.
    pub fn route(self: Endpoint) []const u8 {
        return switch (self.compat.api) {
            .responses => responses_route,
            .chat_completions => chat_completions_route,
        };
    }

    pub fn parts(self: Endpoint, alloc: std.mem.Allocator) BuildError!Parts {
        const base = BaseUrl.parse(self.base_url);
        if (!self.isConfigured()) {
            return .{
                .scheme = "https",
                .host = default_host,
                .port = null,
                .path = try joinPath(alloc, default_prefix, self.route()),
            };
        }
        if (base.host.len == 0) return error.InvalidEndpoint;
        if (!base.supportedScheme()) return error.InvalidEndpoint;
        return .{
            .scheme = base.scheme,
            .host = base.host,
            .port = base.port,
            .path = try joinPath(alloc, base.prefix, self.route()),
        };
    }

    /// Request URI. `scheme`/`host` borrow `self.base_url`; `path` is a fresh
    /// allocation the returned Uri cannot hand back, so `ar` must be an arena
    /// that outlives the Uri. For a standalone string use `urlAlloc`, which
    /// frees its own path.
    pub fn toUri(self: Endpoint, ar: std.mem.Allocator) BuildError!std.Uri {
        const p = try self.parts(ar);
        return .{
            .scheme = p.scheme,
            .host = .{ .raw = p.host },
            .port = p.port,
            .path = .{ .raw = p.path },
        };
    }

    /// Full URL, for logs and diagnostics.
    pub fn urlAlloc(self: Endpoint, alloc: std.mem.Allocator) BuildError![]u8 {
        const p = try self.parts(alloc);
        defer alloc.free(p.path);
        if (p.port) |port| {
            return std.fmt.allocPrint(alloc, "{s}://{s}:{d}{s}", .{ p.scheme, p.host, port, p.path });
        }
        return std.fmt.allocPrint(alloc, "{s}://{s}{s}", .{ p.scheme, p.host, p.path });
    }

    /// content-type, authorization, then `headers`. The zero Endpoint yields
    /// exactly the two headers this provider has always sent, in that order.
    pub fn buildHeaders(self: Endpoint, auth: *auth_mod.Result, ar: std.mem.Allocator) BuildError!HdrList {
        var hdrs: HdrList = .empty;
        try hdrs.append(ar, .{ .name = "content-type", .value = "application/json" });
        try self.appendAuth(&hdrs, auth, ar);
        for (self.headers) |h| try putHeader(&hdrs, h, ar);
        return hdrs;
    }

    fn appendAuth(self: Endpoint, hdrs: *HdrList, auth: *auth_mod.Result, ar: std.mem.Allocator) BuildError!void {
        if (self.auth_style == .none) return;
        const stored: []const u8 = self.api_key orelse switch (auth.auth) {
            .oauth => |oauth| oauth.access,
            .api_key => |key| key,
        };
        // A stored OAuth token is already a bearer credential; only an
        // explicit key goes through the caller's chosen style.
        if (self.api_key == null and auth.auth == .oauth) {
            const bearer = try std.fmt.allocPrint(ar, "Bearer {s}", .{stored});
            try hdrs.append(ar, .{ .name = "authorization", .value = bearer });
            return;
        }
        const value = switch (self.auth_style) {
            .bearer => try std.fmt.allocPrint(ar, "Bearer {s}", .{stored}),
            .raw => stored,
            .none => unreachable,
        };
        try hdrs.append(ar, .{ .name = "authorization", .value = value });
    }
};

/// base_url split into the pieces a request target needs. Duplicate and
/// trailing slashes in the path prefix are collapsed so the composed path
/// never grows a `//`.
const BaseUrl = struct {
    scheme: []const u8 = "https",
    host: []const u8 = "",
    port: ?u16 = null,
    prefix: []const u8 = "",

    fn parse(url: []const u8) BaseUrl {
        var self = BaseUrl{};
        if (url.len == 0) return self;

        // A base_url carries neither query nor fragment; cut them off so they
        // can never end up inside the path.
        var rest = url;
        if (std.mem.indexOfAny(u8, rest, "?#")) |cut| rest = rest[0..cut];

        if (std.mem.indexOf(u8, rest, "://")) |at| {
            self.scheme = rest[0..at];
            rest = rest[at + 3 ..];
        }

        var authority = rest;
        if (std.mem.indexOfScalar(u8, rest, '/')) |at| {
            authority = rest[0..at];
            self.prefix = rest[at + 1 ..];
        }

        // Credentials in the URL are never sent; drop any userinfo.
        if (std.mem.lastIndexOfScalar(u8, authority, '@')) |at| authority = authority[at + 1 ..];

        self.host = authority;
        if (splitPort(authority)) |split| {
            self.host = split.host;
            self.port = split.port;
        }
        return self;
    }

    fn supportedScheme(self: BaseUrl) bool {
        return std.ascii.eqlIgnoreCase(self.scheme, "http") or
            std.ascii.eqlIgnoreCase(self.scheme, "https");
    }
};

const PortSplit = struct {
    host: []const u8,
    port: u16,
};

/// Splits `host:port`, ignoring the colons of a bracketed IPv6 literal.
fn splitPort(authority: []const u8) ?PortSplit {
    const colon = std.mem.lastIndexOfScalar(u8, authority, ':') orelse return null;
    if (std.mem.indexOfScalar(u8, authority, ']')) |bracket| {
        if (colon < bracket) return null;
    }
    const digits = authority[colon + 1 ..];
    if (digits.len == 0 or digits.len > 5) return null;
    var port: u16 = 0;
    for (digits) |c| {
        if (!std.ascii.isDigit(c)) return null;
        port = port * 10 + (c - '0');
    }
    if (port == 0) return null;
    return .{ .host = authority[0..colon], .port = port };
}

/// `prefix + route` as one path: exactly one separator at the start and exactly
/// one at the join, so a base_url written with a trailing slash (or a doubled
/// one) can neither grow a `//` nor lose the leading separator.
fn joinPath(alloc: std.mem.Allocator, prefix: []const u8, route: []const u8) error{OutOfMemory}![]u8 {
    // Worst case: a leading separator, every prefix byte, one joiner, the route.
    var buf = try alloc.alloc(u8, prefix.len + route.len + 2);
    errdefer alloc.free(buf);
    var n: usize = 0;

    // A prefix parsed out of a base_url carries no leading separator; the
    // default one does. Either way the composed path starts with exactly one.
    buf[0] = '/';
    n = 1;
    var prev_slash = true;
    for (prefix) |c| {
        const is_slash = c == '/';
        if (is_slash and prev_slash) continue;
        buf[n] = c;
        n += 1;
        prev_slash = is_slash;
    }

    // The route brings its own leading separator; collapsing across the join is
    // what keeps "/v1" + "/responses" at "/v1/responses".
    if (!prev_slash) {
        buf[n] = '/';
        n += 1;
        prev_slash = true;
    }
    for (route) |c| {
        const is_slash = c == '/';
        if (is_slash and prev_slash) continue;
        buf[n] = c;
        n += 1;
        prev_slash = is_slash;
    }

    return alloc.realloc(buf, n) catch buf[0..n];
}

fn putHeader(hdrs: *Endpoint.HdrList, h: Header, ar: std.mem.Allocator) Endpoint.BuildError!void {
    try validateHeader(h);
    for (hdrs.items) |*existing| {
        if (std.ascii.eqlIgnoreCase(existing.name, h.name)) {
            // The caller's header replaces ours outright, name included: some
            // servers insist on their own spelling of the field.
            existing.name = h.name;
            existing.value = h.value;
            return;
        }
    }
    try hdrs.append(ar, .{ .name = h.name, .value = h.value });
}

/// Rejects header text that would let a caller-supplied value inject a request
/// line or smuggle a malformed header name.
fn validateHeader(h: Header) Endpoint.BuildError!void {
    if (h.name.len == 0) return error.InvalidHeader;
    for (h.name) |c| if (!isTokenChar(c)) return error.InvalidHeader;
    for (h.value) |c| {
        if (c == '\r' or c == '\n' or c == 0) return error.InvalidHeader;
    }
}

fn isTokenChar(c: u8) bool {
    if (std.ascii.isAlphanumeric(c)) return true;
    return switch (c) {
        '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~' => true,
        else => false,
    };
}

// ── SSE typed structs ──────────────────────────────────────────────────

const json_opts: std.json.ParseOptions = .{
    .ignore_unknown_fields = true,
    .allocate = .alloc_always,
};

const Envelope = struct {
    type: []const u8,
};

const Item = struct {
    type: ?[]const u8 = null,
    call_id: ?[]const u8 = null,
    name: ?[]const u8 = null,
    arguments: ?[]const u8 = null,
};

const ItemEv = struct {
    item: ?Item = null,
};

const DeltaEv = struct {
    delta: ?[]const u8 = null,
    arguments: ?[]const u8 = null,
};

const InputTokensDetails = struct {
    cached_tokens: ?u64 = null,
};

const OaiUsage = struct {
    input_tokens: ?u64 = null,
    output_tokens: ?u64 = null,
    total_tokens: ?u64 = null,
    input_tokens_details: ?InputTokensDetails = null,
};

const Response = struct {
    status: ?[]const u8 = null,
    usage: ?OaiUsage = null,
};

const CompletedEv = struct {
    response: ?Response = null,
};

const ErrorObj = struct {
    message: ?[]const u8 = null,
};

const ErrorEv = struct {
    message: ?[]const u8 = null,
    @"error": ?ErrorObj = null,
};

// ── SSE parsing ────────────────────────────────────────────────────────

fn parseSseDataImpl(self: *Stream, data: []const u8) !?providers.Event {
    const ar = self.arena.allocator();

    const env = std.json.parseFromSlice(Envelope, ar, data, json_opts) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };

    const ev_type = env.value.type;

    const EventType = enum {
        output_item_added,
        output_item_done,
        tool_args_delta,
        tool_args_done,
        output_text_delta,
        refusal_delta,
        reasoning_delta,
        completed,
        failed,
        error_ev,
    };
    const event_map = std.StaticStringMap(EventType).initComptime(.{
        .{ "response.output_item.added", .output_item_added },
        .{ "response.output_item.done", .output_item_done },
        .{ "response.function_call_arguments.delta", .tool_args_delta },
        .{ "response.function_call_arguments.done", .tool_args_done },
        .{ "response.output_text.delta", .output_text_delta },
        .{ "response.refusal.delta", .refusal_delta },
        .{ "response.reasoning_summary_text.delta", .reasoning_delta },
        .{ "response.completed", .completed },
        .{ "response.failed", .failed },
        .{ "error", .error_ev },
    });

    const resolved = event_map.get(ev_type) orelse return null;
    return switch (resolved) {
        .output_item_added => onOutputItemAdded(self, ar, data),
        .output_item_done => onOutputItemDone(self, ar, data),
        .tool_args_delta => onToolArgsDelta(self, ar, data),
        .tool_args_done => onToolArgsDone(self, ar, data),
        .output_text_delta => onTextDelta(ar, data),
        .refusal_delta => onTextDelta(ar, data),
        .reasoning_delta => onReasoningDelta(ar, data),
        .completed => onCompleted(self, ar, data),
        .failed => onFailed(self),
        .error_ev => onError(self, ar, data),
    };
}

fn onOutputItemAdded(self: *Stream, ar: std.mem.Allocator, data: []const u8) !?providers.Event {
    const ev = (std.json.parseFromSlice(ItemEv, ar, data, json_opts) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    }).value;
    const item = ev.item orelse return null;
    const item_type = item.type orelse return null;
    if (!std.mem.eql(u8, item_type, "function_call")) return null;

    self.ext.tool_call_id.clearRetainingCapacity();
    self.tool_name.clearRetainingCapacity();
    self.tool_args.clearRetainingCapacity();

    if (item.call_id) |call_id| try self.ext.tool_call_id.appendSlice(self.alloc, call_id);
    if (item.name) |name| try self.tool_name.appendSlice(self.alloc, name);
    if (item.arguments) |args| try self.tool_args.appendSlice(self.alloc, args);
    self.in_tool = true;
    return null;
}

fn onToolArgsDelta(self: *Stream, ar: std.mem.Allocator, data: []const u8) !?providers.Event {
    if (!self.in_tool) return null;
    const ev = (std.json.parseFromSlice(DeltaEv, ar, data, json_opts) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    }).value;
    const delta = ev.delta orelse return null;
    try self.tool_args.appendSlice(self.alloc, delta);
    return null;
}

fn onToolArgsDone(self: *Stream, ar: std.mem.Allocator, data: []const u8) !?providers.Event {
    if (!self.in_tool) return null;
    const ev = (std.json.parseFromSlice(DeltaEv, ar, data, json_opts) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    }).value;
    const args = ev.arguments orelse return null;
    self.tool_args.clearRetainingCapacity();
    try self.tool_args.appendSlice(self.alloc, args);
    return null;
}

fn onOutputItemDone(self: *Stream, ar: std.mem.Allocator, data: []const u8) !?providers.Event {
    const ev = (std.json.parseFromSlice(ItemEv, ar, data, json_opts) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    }).value;
    const item = ev.item orelse return null;
    const item_type = item.type orelse return null;
    if (!std.mem.eql(u8, item_type, "function_call")) return null;

    if (item.call_id) |call_id| {
        self.ext.tool_call_id.clearRetainingCapacity();
        try self.ext.tool_call_id.appendSlice(self.alloc, call_id);
    }
    if (item.name) |name| {
        self.tool_name.clearRetainingCapacity();
        try self.tool_name.appendSlice(self.alloc, name);
    }
    if (item.arguments) |args| {
        self.tool_args.clearRetainingCapacity();
        try self.tool_args.appendSlice(self.alloc, args);
    }

    const id = self.ext.tool_call_id.items;
    if (id.len == 0) return null;

    const name = self.tool_name.items;

    self.in_tool = false;
    self.ext.saw_tool_call = true;

    const stream_ar = self.arena.allocator();
    // pi-ai 1.4.0 `openai-responses-shared`: every settled slot is
    // `Object.assign(slot.block, parseToolCallArguments(item.arguments || slot.block.partialJson))`.
    // A finished call is strict JSON (after repair) or `{}` + argumentsError;
    // a call that streamed no arguments at all is `{}`.
    var finished = try pj.parseToolCallArguments(self.alloc, self.tool_args.items, .{ .input_encoding = .wtf8 });
    defer finished.deinit(self.alloc);
    return .{ .tool_call = .{
        .id = try stream_ar.dupe(u8, id),
        .name = try stream_ar.dupe(u8, name),
        .args = try pj.stringify(stream_ar, finished.parsed.value, pi_http_error.projection_limits),
        .arguments_error = if (finished.error_message) |m| try stream_ar.dupe(u8, m) else null,
    } };
}

fn onTextDelta(ar: std.mem.Allocator, data: []const u8) !?providers.Event {
    const ev = (std.json.parseFromSlice(DeltaEv, ar, data, json_opts) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    }).value;
    const delta = ev.delta orelse return null;
    return .{ .text = delta };
}

fn onReasoningDelta(ar: std.mem.Allocator, data: []const u8) !?providers.Event {
    const ev = (std.json.parseFromSlice(DeltaEv, ar, data, json_opts) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    }).value;
    const delta = ev.delta orelse return null;
    return .{ .thinking = delta };
}

fn onCompleted(self: *Stream, ar: std.mem.Allocator, data: []const u8) !?providers.Event {
    const ev = (std.json.parseFromSlice(CompletedEv, ar, data, json_opts) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    }).value;
    const response = ev.response orelse return null;
    const usage = response.usage;

    const in_tok = if (usage) |u| u.input_tokens orelse 0 else 0;
    const out_tok = if (usage) |u| u.output_tokens orelse 0 else 0;
    const total_tok = if (usage) |u| u.total_tokens orelse 0 else 0;
    const cache_read = if (usage) |u| blk: {
        const details = u.input_tokens_details orelse break :blk @as(u64, 0);
        break :blk details.cached_tokens orelse 0;
    } else 0;

    self.in_tok = in_tok;
    self.out_tok = out_tok;
    self.cache_read = cache_read;

    var stop_reason = mapStopStatus(response.status);
    if (self.ext.saw_tool_call and stop_reason == .done) stop_reason = .tool;

    self.pending = .{ .stop = .{ .reason = stop_reason } };
    self.done = true;

    const usage_ev: providers.Event = .{ .usage = .{
        .in_tok = in_tok,
        .out_tok = out_tok,
        .tot_tok = if (total_tok > 0) total_tok else in_tok + out_tok + cache_read,
        .cache_read = cache_read,
        .cache_write = 0,
    } };
    return usage_ev;
}

fn onFailed(self: *Stream) !?providers.Event {
    self.done = true;
    self.pending = .{ .stop = .{ .reason = .err } };
    return .{ .err = "response failed" };
}

fn onError(self: *Stream, ar: std.mem.Allocator, data: []const u8) !?providers.Event {
    const ev = (std.json.parseFromSlice(ErrorEv, ar, data, json_opts) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    }).value;
    const msg = ev.message orelse if (ev.@"error") |eo| eo.message orelse "unknown error" else "unknown error";
    self.done = true;
    self.pending = .{ .stop = .{ .reason = .err } };
    return .{ .err = msg };
}

fn mapStopStatus(status: ?[]const u8) providers.StopReason {
    const st = status orelse return .done;
    const map = std.StaticStringMap(providers.StopReason).initComptime(.{
        .{ "completed", .done },
        .{ "incomplete", .max_out },
        .{ "cancelled", .canceled },
        .{ "failed", .err },
        .{ "in_progress", .done },
        .{ "queued", .done },
    });
    return map.get(st) orelse .done;
}

// ── Body building ──────────────────────────────────────────────────────

fn callIdFromToolId(id: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, id, '|')) |idx| return id[0..idx];
    return id;
}

fn reasoningEffort(opts: providers.Opts) ?[]const u8 {
    return switch (opts.thinking) {
        .off => null,
        .adaptive => "medium",
        .budget => blk: {
            const b = opts.thinking_budget;
            if (b <= 1024) break :blk "minimal";
            if (b <= 4096) break :blk "low";
            if (b <= 16384) break :blk "medium";
            break :blk "high";
        },
    };
}

fn buildBodyImpl(alloc: std.mem.Allocator, req: providers.Request) ![]u8 {
    return buildBodyFor(alloc, req, .{});
}

/// Request body for any OpenAI-compatible server. `compat` picks the limit
/// field name and the optional blocks; the zero value is the OpenAI Responses
/// request pz has always sent, unchanged and in the same field order.
pub fn buildBodyFor(alloc: std.mem.Allocator, req: providers.Request, compat: Compat) ![]u8 {
    // A Pi-profile run writes the pi-ai 1.4.0 body instead (P-20).
    if (compat.pi) |pi| return buildPiBody(alloc, req, pi);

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

    try js.objectField("stream");
    try js.write(true);

    if (compat.send_store) {
        try js.objectField("store");
        try js.write(false);
    }

    if (compat.max_tokens_field.fieldName()) |limit_field| {
        try js.objectField(limit_field);
        try js.write(req.opts.max_out orelse default_max_output_tokens);
    }

    if (req.opts.temp) |temp| {
        try js.objectField("temperature");
        try js.write(temp);
    }
    if (req.opts.top_p) |top_p| {
        try js.objectField("top_p");
        try js.write(top_p);
    }

    if (compat.send_reasoning) {
        if (reasoningEffort(req.opts)) |effort| {
            try js.objectField("reasoning");
            try js.beginObject();
            try js.objectField("effort");
            try js.write(effort);
            try js.objectField("summary");
            try js.write("auto");
            try js.endObject();
        }
    }

    try js.objectField("input");
    try writeInput(ar, &js, req.msgs);

    if (req.tools.len > 0) {
        try js.objectField("tools");
        try writeTools(ar, &js, req.tools);
    }

    try js.endObject();

    return out.toOwnedSlice() catch return error.OutOfMemory;
}

fn writeInput(alloc: std.mem.Allocator, js: *std.json.Stringify, msgs: []const providers.Msg) !void {
    try js.beginArray();
    for (msgs) |msg| {
        switch (msg.role) {
            .system => try writeTextInput(alloc, js, "developer", msg.parts),
            .user => try writeTextInput(alloc, js, "user", msg.parts),
            .assistant => try writeAssistantInput(alloc, js, msg.parts),
            .tool => try writeToolInput(alloc, js, msg.parts),
        }
    }
    try js.endArray();
}

fn writeTextInput(alloc: std.mem.Allocator, js: *std.json.Stringify, role: []const u8, parts: []const providers.Part) !void {
    var text_count: usize = 0;
    for (parts) |part| {
        if (part == .text or part == .image) text_count += 1;
    }
    if (text_count == 0) return;

    try js.beginObject();
    try js.objectField("role");
    try js.write(role);
    try js.objectField("content");
    try js.beginArray();
    for (parts) |part| switch (part) {
        .text => |text| {
            try js.beginObject();
            try js.objectField("type");
            try js.write("input_text");
            try js.objectField("text");
            try writeJsonLossy(alloc, js, text);
            try js.endObject();
        },
        .image => |img| {
            try js.beginObject();
            try js.objectField("type");
            try js.write("input_image");
            try js.objectField("image_url");
            try js.write("data:");
            try js.write(img.mime_type);
            try js.write(";base64,");
            try js.write(img.data);
            try js.endObject();
        },
        else => return error.UnsupportedPartType,
    };
    try js.endArray();
    try js.endObject();
}

fn writeAssistantInput(alloc: std.mem.Allocator, js: *std.json.Stringify, parts: []const providers.Part) !void {
    for (parts) |part| switch (part) {
        .text => |text| {
            try js.beginObject();
            try js.objectField("type");
            try js.write("message");
            try js.objectField("role");
            try js.write("assistant");
            try js.objectField("status");
            try js.write("completed");
            try js.objectField("content");
            try js.beginArray();
            try js.beginObject();
            try js.objectField("type");
            try js.write("output_text");
            try js.objectField("text");
            try writeJsonLossy(alloc, js, text);
            try js.objectField("annotations");
            try js.beginArray();
            try js.endArray();
            try js.endObject();
            try js.endArray();
            try js.endObject();
        },
        .tool_call => |tc| {
            try js.beginObject();
            try js.objectField("type");
            try js.write("function_call");
            try js.objectField("call_id");
            try js.write(callIdFromToolId(tc.id));
            try js.objectField("name");
            try writeJsonLossy(alloc, js, tc.name);
            try js.objectField("arguments");
            try writeJsonLossy(alloc, js, tc.args);
            try js.endObject();
        },
        else => return error.UnsupportedPartType,
    };
}

fn writeToolInput(alloc: std.mem.Allocator, js: *std.json.Stringify, parts: []const providers.Part) !void {
    for (parts) |part| switch (part) {
        .tool_result => |tr| {
            try js.beginObject();
            try js.objectField("type");
            try js.write("function_call_output");
            try js.objectField("call_id");
            try js.write(callIdFromToolId(tr.id));
            try js.objectField("output");
            try writeJsonLossy(alloc, js, tr.output);
            try js.endObject();
        },
        else => return error.UnsupportedPartType,
    };
}

fn writeTools(alloc: std.mem.Allocator, js: *std.json.Stringify, tools: []const providers.Tool) !void {
    try js.beginArray();
    for (tools) |tool| {
        try js.beginObject();
        try js.objectField("type");
        try js.write("function");
        try js.objectField("name");
        try writeJsonLossy(alloc, js, tool.name);
        try js.objectField("description");
        try writeJsonLossy(alloc, js, tool.desc);
        try js.objectField("parameters");
        if (tool.schema.len > 0) {
            try js.beginWriteRaw();
            try js.writer.writeAll(tool.schema);
            js.endWriteRaw();
        } else {
            try js.beginObject();
            try js.objectField("type");
            try js.write("object");
            try js.objectField("properties");
            try js.beginObject();
            try js.endObject();
            try js.endObject();
        }
        try js.objectField("strict");
        try js.write(false);
        try js.endObject();
    }
    try js.endArray();
}

// ── pi-ai 1.4.0 openai-responses request (P-20) ────────────────────────
//
// `buildBodyFor` writes pz's native body. `buildPiBody` writes the body pi-ai 1.4.0's
// `buildParams` in `dist/api/openai-responses.js` builds for the same request: the same
// field order and the 1.4.0 rules. The thinking level travels in a `configuration_update`
// input item while the request's `reasoning.effort` is pinned to `medium`; a
// `reasoningSummary` alone implies `medium`; the prompt-cache controls are omitted for a
// Sign in with ChatGPT credential; and `max_output_tokens` never falls below 16.
//
// A Pi-profile run supplies the `Pi` dial. `Compat.pi` is null by default, so the native
// body is unchanged and the Pi-profile writer is reachable only through an explicit dial.
//
// Not modelled here (each is another package's subject): the `additional_tools` /
// `tool_search` items of P-48 (a compat setting that asks for them is a named error, not
// a silent downgrade), grammar tools and thinking-signature replay.
//
// `model.samplingParams` and `model.samplingParamsByThinkingLevel` are assigned to the
// body last, as pi's `buildParams` does with `resolveSamplingParams`: a sampling param
// overrides the request field of the same name.

/// pi `resolveCacheRetention` values.
pub const CacheRetention = responses_mod.CacheRetention;

/// `CONFIGURATION_UPDATE_REQUEST_EFFORT`: pi fixes the request's `reasoning.effort` at
/// this value while a `configuration_update` item carries the requested thinking level.
pub const configuration_update_request_effort = "medium";

/// What a Pi-profile run knows about the model and the request that pi-ai's
/// `openai-responses` writer reads. Every slice is borrowed; the caller keeps it alive
/// for the request.
pub const Pi = struct {
    /// pi `model.provider`: the ChatGPT sign-in, xai and github-copilot branches read it.
    provider: []const u8 = "openai",
    /// pi `model.baseUrl`: the ChatGPT sign-in branch reads it.
    base_url: []const u8 = builtin_base_url,
    /// The credential the request carries. Only its `sk-` prefix is read: it separates
    /// an API key from a Sign in with ChatGPT access token.
    api_key: ?[]const u8 = null,
    /// pi `model.reasoning`.
    reasoning: bool = false,
    /// pi `model.thinkingLevelMap`: the request's level and the `configuration_update`
    /// effort are mapped through it. Null means no map, so the level name stands.
    thinking_levels: ?models_json.ThinkingLevelMap = null,
    /// pi `options.reasoningEffort`, the requested level name (`high`, `medium`, ...).
    /// Null is a request that asked for no effort.
    reasoning_effort: ?[]const u8 = null,
    /// pi `options.reasoningSummary`. Alone, it implies `medium`.
    reasoning_summary: ?[]const u8 = null,
    /// pi `compat.supportsMidConvoEffort`: the level travels in a `configuration_update`
    /// item and the request effort is pinned.
    mid_convo_effort: bool = false,
    /// pi `compat.supportsMidConvoSystemMessages`: later system messages keep their place
    /// and render as updates instead of collapsing into the leading prompt.
    supports_mid_convo_system_messages: bool = false,
    /// pi `compat.supportsAdditionalTools` / `compat.supportsToolSearch`. The request
    /// shapes they select are P-48's, so this writer refuses them by name.
    supports_additional_tools: bool = false,
    supports_tool_search: bool = false,
    /// pi `compat.supportsDeveloperRole`: default true here, unlike chat-completions.
    supports_developer_role: bool = true,
    /// pi `compat.supportsStrictMode`: when set, the tool carries `strict`.
    supports_strict_mode: bool = false,
    /// pi `compat.supportsLongCacheRetention`.
    supports_long_cache_retention: bool = true,
    /// pi `compat.supportsExplicitPromptCacheMode`: `prompt_cache_options` instead of
    /// `prompt_cache_retention`.
    supports_explicit_prompt_cache_mode: bool = false,
    /// pi `compat.supportsMaxOutputTokens`.
    supports_max_output_tokens: bool = true,
    /// pi `model.input` includes `image`.
    image_input: bool = false,
    /// pi `resolveCacheRetention(options.cacheRetention, env)`. `Request.cache_none`
    /// overrides it with `.none`, the way pi's summarization requests do.
    cache_retention: CacheRetention = .short,
    /// pi `model.samplingParams`, resolved to JSON text (`pi_wire.resolveSampling`).
    sampling: []const pi_wire.Sampling = &.{},
    /// pi `model.samplingParamsByThinkingLevel`, resolved: the level index into
    /// `pi_wire.level_names` and the key/value.
    sampling_levels: []const pi_wire.LevelSampling = &.{},
};

/// pi `isChatGPTSignIn` for this dial.
pub fn piChatGPTSignIn(pi: Pi) bool {
    return responses_mod.isChatGPTSignIn(pi.provider, pi.base_url, pi.api_key);
}

/// pi `getConfigurationUpdateEffort`: the effort a `configuration_update` item carries,
/// or null when the level stays in `reasoning.effort`.
pub fn configurationUpdateEffort(pi: Pi) ?[]const u8 {
    if (!pi.mid_convo_effort or pi.reasoning_effort == null or piChatGPTSignIn(pi)) return null;
    return piMappedEffort(pi, pi.reasoning_effort.?);
}

/// pi's `model.thinkingLevelMap?.[level] ?? level`.
fn piMappedEffort(pi: Pi, level: []const u8) []const u8 {
    const levels = pi.thinking_levels orelse return level;
    return levels.wire(level) orelse level;
}

/// The `reasoning.effort` of a request that turned thinking off, or null when the model
/// does not offer an off level (pi: `thinkingLevelMap?.off !== null`).
fn piOffEffort(pi: Pi) ?[]const u8 {
    const levels = pi.thinking_levels orelse return "none";
    if (levels.unsupported("off")) return null;
    return levels.wire("off") orelse "none";
}

/// pi's `getResponsesToolSupport`: the 1.4.0 request shapes that change the tool set
/// mid-conversation are not ported, so asking for one is an error, not a silent
/// downgrade to the top-level list.
fn piCheckToolSupport(pi: Pi) !void {
    if (pi.supports_mid_convo_system_messages and pi.supports_additional_tools) return error.PiToolChangesNotPorted;
    if (pi.supports_tool_search) return error.PiToolSearchNotPorted;
}

/// The tool set the request declares at the top level.
///
/// pi's `normalizeContext` puts the tool set on the leading system message, and
/// `resolveTranscriptTools` replays every `toolsAdded` / `toolsRemoved` delta. pz passes
/// the set beside the transcript, so a transcript that carries no tool state declares
/// `Request.tools`, and one that does is authoritative.
fn piRequestTools(ar: std.mem.Allocator, msgs: []const providers.Msg, fallback: []const providers.Tool) ![]const providers.Tool {
    for (msgs) |msg| {
        if (msg.role != .system) continue;
        if (msg.tools_added.len > 0 or msg.tools_removed.len > 0) {
            return (try transcript_mod.resolveTranscriptTools(ar, msgs, .none)).request_tools;
        }
    }
    return fallback;
}

/// The `sk-` prefix pi's `isChatGPTSignIn` reads. The built-in client knows the
/// credential's kind, not its bytes, when it writes the body, and the request
/// shape turns on that prefix alone.
const builtin_api_key = "sk-pz-builtin";
const builtin_signin_key = "pz-builtin-signin";

/// pi's model facts for a built-in OpenAI model.
///
/// pi reads them from its own model table (`providers/data/openai.json`); pz's
/// built-in catalog carries the one fact the Responses writer needs to decide
/// the request's shape — whether the model reasons. The rest of pi's per-model
/// compat (a level map, mid-conversation effort) has no entry there, so the
/// writer's defaults stand.
fn builtinPiDial(req: providers.Request, is_oauth: bool) Pi {
    return .{
        .provider = "openai",
        .base_url = builtin_base_url,
        .api_key = if (is_oauth) builtin_signin_key else builtin_api_key,
        .reasoning = if (builtin_models.findModel(req.model)) |m| m.thinking else false,
    };
}

/// The pi-ai 1.4.0 `openai-responses` request body. See the section comment.
pub fn buildPiBody(alloc: std.mem.Allocator, req: providers.Request, pi: Pi) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const ar = arena.allocator();

    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();

    var js: std.json.Stringify = .{
        .writer = &out.writer,
        .options = .{},
    };

    try piCheckToolSupport(pi);

    // pi `resolveSamplingParams(model, reasoningEffort ?? "off", ...)`: the model's params,
    // then the clamped level's params over them, key by key.
    const sampling = try piSamplingParams(ar, pi);

    const omit_unsupported = piChatGPTSignIn(pi);
    const config_effort = configurationUpdateEffort(pi);
    const retention: CacheRetention = if (req.cache_none) .none else pi.cache_retention;

    try js.beginObject();

    try js.objectField("model");
    try js.write(req.model);

    try js.objectField("input");
    try writePiInput(ar, &js, req.msgs, pi, config_effort);

    try js.objectField("stream");
    try js.write(true);

    // pi `clampOpenAIPromptCacheKey(options.sessionId)`, kept for a sign-in request.
    if (!piOverrides(sampling, "prompt_cache_key") and retention != .none) {
        if (req.session_id) |session| {
            try js.objectField("prompt_cache_key");
            try writeJsonLossy(ar, &js, responses_mod.clampPromptCacheKey(session));
        }
    }

    if (!omit_unsupported) {
        if (!piOverrides(sampling, "prompt_cache_retention") and retention == .long and pi.supports_long_cache_retention and !pi.supports_explicit_prompt_cache_mode) {
            try js.objectField("prompt_cache_retention");
            try js.write("24h");
        }
        if (!piOverrides(sampling, "prompt_cache_options") and pi.supports_explicit_prompt_cache_mode) {
            if (retention == .none) {
                try js.objectField("prompt_cache_options");
                try js.beginObject();
                try js.objectField("mode");
                try js.write("explicit");
                try js.endObject();
            } else if (retention == .long and pi.supports_long_cache_retention) {
                try js.objectField("prompt_cache_options");
                try js.beginObject();
                try js.objectField("ttl");
                try js.write("30m");
                try js.endObject();
            }
        }
    }

    if (!piOverrides(sampling, "store")) {
        try js.objectField("store");
        try js.write(false);
    }

    // `Math.max(maxTokens, 16)`, and `options.maxTokens &&` — 0 is pi's "no cap".
    if (!piOverrides(sampling, "max_output_tokens") and !omit_unsupported and pi.supports_max_output_tokens) {
        if (req.opts.max_out) |max| {
            if (max > 0) {
                try js.objectField("max_output_tokens");
                try js.write(responses_mod.floorOutputTokens(max));
            }
        }
    }

    if (!piOverrides(sampling, "temperature") and !omit_unsupported) {
        if (req.opts.temp) |temp| {
            try js.objectField("temperature");
            try writePiSample(&js, temp);
        }
    }

    const tools = try piRequestTools(ar, req.msgs, req.tools);
    if (tools.len > 0 and !piOverrides(sampling, "tools")) {
        try js.objectField("tools");
        try writePiTools(ar, &js, tools, pi.supports_strict_mode);
    }

    if (pi.reasoning) {
        // `options.reasoningEffort ?? (options.reasoningSummary ? "medium" : undefined)`
        var requested: ?[]const u8 = pi.reasoning_effort;
        if (requested == null and pi.reasoning_summary != null) requested = "medium";
        var include_encrypted = false;
        if (requested) |_| {
            const mapped = if (pi.reasoning_effort) |level| piMappedEffort(pi, level) else requested.?;
            const effort = if (config_effort != null) configuration_update_request_effort else mapped;
            if (!piOverrides(sampling, "reasoning")) {
                try js.objectField("reasoning");
                try js.beginObject();
                try js.objectField("effort");
                try js.write(effort);
                try js.objectField("summary");
                try js.write(pi.reasoning_summary orelse "auto");
                try js.endObject();
            }
            include_encrypted = true;
        } else if (!std.mem.eql(u8, pi.provider, "github-copilot")) {
            if (piOffEffort(pi)) |off| {
                if (!piOverrides(sampling, "reasoning")) {
                    try js.objectField("reasoning");
                    try js.beginObject();
                    try js.objectField("effort");
                    try js.write(off);
                    try js.endObject();
                }
            }
        }
        if (std.mem.eql(u8, pi.provider, "xai")) include_encrypted = true;
        if (include_encrypted and !piOverrides(sampling, "include")) {
            try js.objectField("include");
            try js.beginArray();
            try js.write("reasoning.encrypted_content");
            try js.endArray();
        }
    }

    // pi `buildParams`: `Object.assign(params, resolveSamplingParams(...))` last, so a
    // sampling param overrides the request field of the same name. A field it overrides is
    // written here instead, where pi's assignment would put a new key; JSON key order is
    // not model-visible.
    for (sampling) |sample| {
        try js.objectField(sample.key);
        try writePiRaw(&js, sample.raw);
    }

    try js.endObject();

    return out.toOwnedSlice() catch return error.OutOfMemory;
}

/// pi `resolveSamplingParams` over a spec's two lists: `{...model.samplingParams,
/// ...levelParams, ...requestParams}`. pz has no request-level params yet, so this is the
/// model's list with the clamped level's entries replacing their keys, the way pi's
/// `Object.assign` merges them onto the body.
///
/// The level is pi's `reasoningEffort ?? "off"`, clamped with `clampThinkingLevel`: a
/// `reasoningSummary` alone implies `medium`, and `off` falls to the nearest level the
/// model does offer.
fn piSamplingParams(ar: std.mem.Allocator, pi: Pi) std.mem.Allocator.Error![]const pi_wire.Sampling {
    const effort = pi.reasoning_effort orelse (if (pi.reasoning_summary != null) "medium" else "off");
    const level = pi_wire.levelIndex(pi_wire.clampLevelName(pi.reasoning, pi.thinking_levels, effort));
    var out: std.ArrayListUnmanaged(pi_wire.Sampling) = .empty;
    try out.appendSlice(ar, pi.sampling);
    for (pi.sampling_levels) |sample| {
        if (sample.level != level) continue;
        var replaced = false;
        for (out.items) |*slot| {
            if (!std.mem.eql(u8, slot.key, sample.s.key)) continue;
            slot.raw = sample.s.raw;
            replaced = true;
            break;
        }
        if (!replaced) try out.append(ar, sample.s);
    }
    return out.items;
}

/// pi's `Object.assign(params, samplingParams)`: does an entry name this request field, so
/// that its value replaces the one this writer would send?
fn piOverrides(sampling: []const pi_wire.Sampling, name: []const u8) bool {
    for (sampling) |sample| {
        if (std.mem.eql(u8, sample.key, name)) return true;
    }
    return false;
}

/// A raw JSON value, as pi's `Object.assign` puts it on the body.
fn writePiRaw(js: *std.json.Stringify, raw: []const u8) !void {
    try js.beginWriteRaw();
    try js.writer.writeAll(raw);
    js.endWriteRaw();
}

fn writePiInput(
    ar: std.mem.Allocator,
    js: *std.json.Stringify,
    msgs: []const providers.Msg,
    pi: Pi,
    config_effort: ?[]const u8,
) !void {
    const resolved = try transcript_mod.resolveTranscript(ar, .{ .msgs = msgs }, pi.supports_mid_convo_system_messages);
    // pi's `instructionRole`: a reasoning model gets `developer` unless the compat says no.
    const instruction_role: []const u8 = if (pi.reasoning and pi.supports_developer_role) "developer" else "system";

    try js.beginArray();
    var msg_index: usize = 0;
    var source_index: usize = 0;
    for (resolved.msgs) |msg| {
        const is_leading_system = source_index == 0 and msg.role == .system;
        source_index += 1;
        switch (msg.role) {
            .system => {
                const body = if (is_leading_system)
                    try text_mod.getSystemMessageText(ar, msg)
                else
                    try text_mod.renderSystemMessageUpdate(ar, msg);
                if (body.len > 0) {
                    try js.beginObject();
                    try js.objectField("role");
                    try js.write(instruction_role);
                    try js.objectField("content");
                    try writeJsonLossy(ar, js, body);
                    try js.endObject();
                }
            },
            .user => {
                var content_parts: usize = 0;
                for (msg.parts) |part| switch (part) {
                    .text, .image => content_parts += 1,
                    else => return error.UnsupportedPartType,
                };
                // pi drops a user message with nothing in it (`content.length === 0`).
                if (content_parts > 0) {
                    try js.beginObject();
                    try js.objectField("role");
                    try js.write("user");
                    try js.objectField("content");
                    try js.beginArray();
                    for (msg.parts) |part| switch (part) {
                        .text => |t| {
                            try js.beginObject();
                            try js.objectField("type");
                            try js.write("input_text");
                            try js.objectField("text");
                            try writeJsonLossy(ar, js, t);
                            try js.endObject();
                        },
                        .image => |img| try writePiImage(ar, js, img),
                        else => return error.UnsupportedPartType,
                    };
                    try js.endArray();
                    try js.endObject();
                }
            },
            .assistant => {
                var text_block_index: usize = 0;
                for (msg.parts) |part| switch (part) {
                    .text => |t| {
                        // pi `msg_pi_${msgIndex}` / `msg_pi_${msgIndex}_${textBlockIndex}`.
                        const id = if (text_block_index == 0)
                            try std.fmt.allocPrint(ar, "msg_pi_{d}", .{msg_index})
                        else
                            try std.fmt.allocPrint(ar, "msg_pi_{d}_{d}", .{ msg_index, text_block_index });
                        text_block_index += 1;
                        try js.beginObject();
                        try js.objectField("type");
                        try js.write("message");
                        try js.objectField("role");
                        try js.write("assistant");
                        try js.objectField("content");
                        try js.beginArray();
                        try js.beginObject();
                        try js.objectField("type");
                        try js.write("output_text");
                        try js.objectField("text");
                        try writeJsonLossy(ar, js, t);
                        try js.objectField("annotations");
                        try js.beginArray();
                        try js.endArray();
                        try js.endObject();
                        try js.endArray();
                        try js.objectField("status");
                        try js.write("completed");
                        try js.objectField("id");
                        try js.write(id);
                        try js.endObject();
                    },
                    .tool_call => |tc| {
                        try js.beginObject();
                        try js.objectField("type");
                        try js.write("function_call");
                        // pi replays `id` only when the item id looks like a Responses
                        // function call; anything else is `undefined` and dropped.
                        if (piFunctionItemId(tc.id)) |item_id| {
                            try js.objectField("id");
                            try js.write(item_id);
                        }
                        try js.objectField("call_id");
                        try js.write(callIdFromToolId(tc.id));
                        try js.objectField("name");
                        try writeJsonLossy(ar, js, tc.name);
                        try js.objectField("arguments");
                        try writeJsonLossy(ar, js, tc.args);
                        try js.endObject();
                    },
                    else => return error.UnsupportedPartType,
                };
            },
            .tool => {
                for (msg.parts) |part| switch (part) {
                    .tool_result => |tr| {
                        try js.beginObject();
                        try js.objectField("type");
                        try js.write("function_call_output");
                        try js.objectField("call_id");
                        try js.write(callIdFromToolId(tr.id));
                        try js.objectField("output");
                        try writePiToolOutput(ar, js, tr, pi.image_input);
                        try js.endObject();
                    },
                    else => return error.UnsupportedPartType,
                };
            },
        }
        if (!is_leading_system) msg_index += 1;
    }

    if (config_effort) |effort| {
        try js.beginObject();
        try js.objectField("type");
        try js.write("configuration_update");
        try js.objectField("reasoning");
        try js.beginObject();
        try js.objectField("effort");
        try js.write(effort);
        try js.endObject();
        try js.endObject();
    }
    try js.endArray();
}

/// A sampling dial pi carries as a JS number (`options.temperature`).
///
/// pz holds it as f32 (`--temperature 0.7`), so the JS number is the shortest decimal
/// that reads back as that f32 — not the f32's exact binary value (which is what a plain
/// f32 write widening to f64 would spell: `0.699999988079071`). `Number::toString` then
/// picks the placement, as `JSON.stringify` does for pi's body.
fn writePiSample(js: *std.json.Stringify, value: f32) !void {
    var short_buf: [64]u8 = undefined;
    const short = std.fmt.bufPrint(&short_buf, "{d}", .{value}) catch return error.OutOfMemory;
    const wide = std.fmt.parseFloat(f64, short) catch return error.OutOfMemory;
    var text_buf: [64]u8 = undefined;
    const text = try jstext.numberText(&text_buf, wide);
    try js.beginWriteRaw();
    try js.writer.writeAll(text);
    js.endWriteRaw();
}

/// `convertResponsesTools` for the top-level request list.
/// `convertResponsesTools` (`openai-responses-shared.js:337-372`) for the top-level request
/// list. A tool that declares constrained sampling sends `strict: true` and the strict
/// schema; every other tool keeps its schema and sends `strict: false` — and neither gets a
/// `strict` key at all when the model's compat says the endpoint rejects it.
fn writePiTools(ar: std.mem.Allocator, js: *std.json.Stringify, tools: []const providers.Tool, strict_mode: bool) !void {
    try js.beginArray();
    for (tools) |tool| {
        try js.beginObject();
        try js.objectField("type");
        try js.write("function");
        try js.objectField("name");
        try writeJsonLossy(ar, js, tool.name);
        try js.objectField("description");
        try writeJsonLossy(ar, js, tool.desc);
        // `getJsonSchemaToolParameters`: an undefined schema is dropped from the object
        // instead of written as null; a converted one replaces it.
        const resolved = try cs.parameters(ar, tool.constrained_sampling, tool.schema, strict_mode, null);
        const parameters: []const u8 = if (resolved.strict) resolved.parameters else tool.schema;
        if (parameters.len > 0) {
            try js.objectField("parameters");
            try js.beginWriteRaw();
            try js.writer.writeAll(parameters);
            js.endWriteRaw();
        }
        if (strict_mode) {
            try js.objectField("strict");
            try js.write(resolved.strict);
        }
        try js.endObject();
    }
    try js.endArray();
}

/// pi's `input_image` block.
fn writePiImage(ar: std.mem.Allocator, js: *std.json.Stringify, img: providers.ImagePart) !void {
    try js.beginObject();
    try js.objectField("type");
    try js.write("input_image");
    try js.objectField("detail");
    try js.write("auto");
    try js.objectField("image_url");
    try js.write(try std.fmt.allocPrint(ar, "data:{s};base64,{s}", .{ img.mime_type, img.data }));
    try js.endObject();
}

/// `convertToolResultOutput`: the text, or text plus images for a vision model. An empty
/// result is spelled out for the model instead of sent as an empty string.
fn writePiToolOutput(ar: std.mem.Allocator, js: *std.json.Stringify, tr: providers.ToolResult, image_input: bool) !void {
    const has_text = std.mem.trim(u8, tr.output, " \t\n\r\x0b\x0c").len > 0;
    if (tr.images.len == 0 or !image_input) {
        const body = if (has_text)
            tr.output
        else if (tr.images.len > 0)
            "(see attached image)"
        else
            "(no tool output)";
        try writeJsonLossy(ar, js, body);
        return;
    }
    try js.beginArray();
    if (has_text) {
        try js.beginObject();
        try js.objectField("type");
        try js.write("input_text");
        try js.objectField("text");
        try writeJsonLossy(ar, js, tr.output);
        try js.endObject();
    }
    for (tr.images) |img| try writePiImage(ar, js, img);
    try js.endArray();
}

/// The Responses `function_call` item id of a pz tool-call id (`call_id|item_id`), or
/// null when the second half is not one (`fc_...`), which pi omits from the item.
fn piFunctionItemId(id: []const u8) ?[]const u8 {
    const bar = std.mem.indexOfScalar(u8, id, '|') orelse return null;
    const item = id[bar + 1 ..];
    return if (std.mem.startsWith(u8, item, "fc_")) item else null;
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

test "mapStopStatus maps known statuses" {
    try testing.expectEqual(providers.StopReason.done, mapStopStatus("completed"));
    try testing.expectEqual(providers.StopReason.max_out, mapStopStatus("incomplete"));
    try testing.expectEqual(providers.StopReason.canceled, mapStopStatus("cancelled"));
    try testing.expectEqual(providers.StopReason.err, mapStopStatus("failed"));
}

test "mapStopStatus unknown defaults to done" {
    try testing.expectEqual(providers.StopReason.done, mapStopStatus("mystery"));
    try testing.expectEqual(providers.StopReason.done, mapStopStatus(null));
}

test "sanitizeUtf8 property: output is valid utf8" {
    const pbt = @import("../prop_test.zig");
    try pbt.expectSanValid(sanitizeUtf8, 64, .{ .iterations = 200 });
}

test "sanitizeUtf8 property: valid utf8 is preserved" {
    const pbt = @import("../prop_test.zig");
    try pbt.expectSanPreserves(sanitizeUtf8, 24, .{ .iterations = 200 });
}

test "provider error text redacts secret-bearing body" {
    const audit = @import("../audit.zig");
    const safe = try sanitizeUtf8(testing.allocator, "authorization: bearer sk-live");
    const redacted = try audit.redactTextAlloc(testing.allocator, safe, .@"pub");
    defer testing.allocator.free(redacted);
    const err = try std.fmt.allocPrint(testing.allocator, "401 {s}", .{redacted});
    defer testing.allocator.free(err);

    try testing.expect(std.mem.indexOf(u8, err, "sk-live") == null);
    try testing.expect(std.mem.indexOf(u8, err, "[secret:") != null);
}

test "parseSseData output_text.delta emits text event" {
    var stream = testStream();
    defer stream.arena.deinit();
    const ev = try testParse(&stream,
        \\{"type":"response.output_text.delta","delta":"hello"}
    );
    try testing.expect(ev != null);
    try testing.expectEqualStrings("hello", ev.?.text);
}

test "parseSseData refusal delta emits text event" {
    var stream = testStream();
    defer stream.arena.deinit();
    const ev = try testParse(&stream,
        \\{"type":"response.refusal.delta","delta":"nope"}
    );
    try testing.expect(ev != null);
    try testing.expectEqualStrings("nope", ev.?.text);
}

test "parseSseData reasoning delta emits thinking event" {
    var stream = testStream();
    defer stream.arena.deinit();
    const ev = try testParse(&stream,
        \\{"type":"response.reasoning_summary_text.delta","delta":"hmm"}
    );
    try testing.expect(ev != null);
    try testing.expectEqualStrings("hmm", ev.?.thinking);
}

test "parseSseData function call lifecycle emits tool_call" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    var stream = testStream();
    defer stream.arena.deinit();
    defer stream.ext.tool_call_id.deinit(testing.allocator);
    defer stream.tool_name.deinit(testing.allocator);
    defer stream.tool_args.deinit(testing.allocator);

    _ = try testParse(&stream,
        \\{"type":"response.output_item.added","item":{"type":"function_call","call_id":"c1","name":"bash","arguments":"{\"cmd\":\"ls"}}
    );
    _ = try testParse(&stream,
        \\{"type":"response.function_call_arguments.delta","delta":"\" -la\""}}
    );
    _ = try testParse(&stream,
        \\{"type":"response.function_call_arguments.done","arguments":"{\"cmd\":\"ls -la\"}"}
    );
    const ev = try testParse(&stream,
        \\{"type":"response.output_item.done","item":{"type":"function_call","call_id":"c1","name":"bash","arguments":"{\"cmd\":\"ls -la\"}"}}
    );
    const tc = switch (ev orelse return error.TestUnexpectedResult) {
        .tool_call => |tool_call| tool_call,
        else => return error.TestUnexpectedResult,
    };
    const snap = try std.fmt.allocPrint(testing.allocator, "id={s}\nname={s}\nargs={s}\n", .{
        tc.id,
        tc.name,
        tc.args,
    });
    defer testing.allocator.free(snap);
    try oh.snap(@src(),
        \\[]u8
        \\  "id=c1
        \\name=bash
        \\args={"cmd":"ls -la"}
        \\"
    ).expectEqual(snap);
}

test "parseSseData completed emits usage and pending stop done" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    var stream = testStream();
    defer stream.arena.deinit();
    const ev = try testParse(&stream,
        \\{"type":"response.completed","response":{"status":"completed","usage":{"input_tokens":10,"output_tokens":4,"total_tokens":14,"input_tokens_details":{"cached_tokens":3}}}}
    );
    const usage = switch (ev orelse return error.TestUnexpectedResult) {
        .usage => |got| got,
        else => return error.TestUnexpectedResult,
    };
    const pending = switch (stream.pending orelse return error.TestUnexpectedResult) {
        .stop => |stop| stop,
        else => return error.TestUnexpectedResult,
    };
    const snap = try std.fmt.allocPrint(testing.allocator, "usage={d}|{d}|{d}|{d}\npending={s}\ndone={any}\n", .{
        usage.in_tok,
        usage.out_tok,
        usage.tot_tok,
        usage.cache_read,
        @tagName(pending.reason),
        stream.done,
    });
    defer testing.allocator.free(snap);
    try oh.snap(@src(),
        \\[]u8
        \\  "usage=10|4|14|3
        \\pending=done
        \\done=true
        \\"
    ).expectEqual(snap);
}

test "parseSseData completed maps tool stop when tool call seen" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    var stream = testStream();
    defer stream.arena.deinit();
    stream.ext.saw_tool_call = true;
    const ev = try testParse(&stream,
        \\{"type":"response.completed","response":{"status":"completed","usage":{"input_tokens":1,"output_tokens":1}}}
    );
    const usage = switch (ev orelse return error.TestUnexpectedResult) {
        .usage => |got| got,
        else => return error.TestUnexpectedResult,
    };
    const pending = switch (stream.pending orelse return error.TestUnexpectedResult) {
        .stop => |stop| stop,
        else => return error.TestUnexpectedResult,
    };
    const snap = try std.fmt.allocPrint(testing.allocator, "usage={d}|{d}|{d}|{d}\npending={s}\ndone={any}\n", .{
        usage.in_tok,
        usage.out_tok,
        usage.tot_tok,
        usage.cache_read,
        @tagName(pending.reason),
        stream.done,
    });
    defer testing.allocator.free(snap);
    try oh.snap(@src(),
        \\[]u8
        \\  "usage=1|1|2|0
        \\pending=tool
        \\done=true
        \\"
    ).expectEqual(snap);
}

test "parseSseData error emits err and stop" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    var stream = testStream();
    defer stream.arena.deinit();
    const ev = try testParse(&stream,
        \\{"type":"error","message":"boom"}
    );
    const err_txt = switch (ev orelse return error.TestUnexpectedResult) {
        .err => |txt| txt,
        else => return error.TestUnexpectedResult,
    };
    const pending = switch (stream.pending orelse return error.TestUnexpectedResult) {
        .stop => |stop| stop,
        else => return error.TestUnexpectedResult,
    };
    const snap = try std.fmt.allocPrint(testing.allocator, "err={s}\npending={s}\ndone={any}\n", .{
        err_txt,
        @tagName(pending.reason),
        stream.done,
    });
    defer testing.allocator.free(snap);
    try oh.snap(@src(),
        \\[]u8
        \\  "err=boom
        \\pending=err
        \\done=true
        \\"
    ).expectEqual(snap);
}

test "parseSseData unknown and invalid return null" {
    var stream = testStream();
    defer stream.arena.deinit();
    try testing.expect((try testParse(&stream, "{\"type\":\"noop\"}")) == null);
    try testing.expect((try testParse(&stream, "not json")) == null);
}

test "callIdFromToolId strips item suffix" {
    try testing.expectEqualStrings("call-1", callIdFromToolId("call-1|fc_123"));
    try testing.expectEqualStrings("call-2", callIdFromToolId("call-2"));
}

test "buildBody minimal request has model stream and input" {
    const msgs = [_]providers.Msg{
        .{ .role = .user, .parts = &.{.{ .text = "hi" }} },
    };
    const body = try buildBodyImpl(testing.allocator, .{
        .model = "gpt-5",
        .msgs = &msgs,
        .opts = .{ .thinking = .off },
    });
    defer testing.allocator.free(body);
    try expectSnap(@src(), body,
        \\[]u8
        \\  "{"model":"gpt-5","stream":true,"store":false,"max_output_tokens":16384,"input":[{"role":"user","content":[{"type":"input_text","text":"hi"}]}]}"
    );
}

test "buildBody includes reasoning for adaptive and budget" {
    const msgs = [_]providers.Msg{
        .{ .role = .user, .parts = &.{.{ .text = "hi" }} },
    };
    const adaptive = try buildBodyImpl(testing.allocator, .{
        .model = "gpt-5",
        .msgs = &msgs,
        .opts = .{ .thinking = .adaptive },
    });
    defer testing.allocator.free(adaptive);
    try expectSnap(@src(), adaptive,
        \\[]u8
        \\  "{"model":"gpt-5","stream":true,"store":false,"max_output_tokens":16384,"reasoning":{"effort":"medium","summary":"auto"},"input":[{"role":"user","content":[{"type":"input_text","text":"hi"}]}]}"
    );

    const budget = try buildBodyImpl(testing.allocator, .{
        .model = "gpt-5",
        .msgs = &msgs,
        .opts = .{ .thinking = .budget, .thinking_budget = 500 },
    });
    defer testing.allocator.free(budget);
    try expectSnap(@src(), budget,
        \\[]u8
        \\  "{"model":"gpt-5","stream":true,"store":false,"max_output_tokens":16384,"reasoning":{"effort":"minimal","summary":"auto"},"input":[{"role":"user","content":[{"type":"input_text","text":"hi"}]}]}"
    );
}

test "buildBody includes system assistant tool history and tool definitions" {
    const msgs = [_]providers.Msg{
        .{ .role = .system, .parts = &.{.{ .text = "sys" }} },
        .{ .role = .user, .parts = &.{.{ .text = "run" }} },
        .{ .role = .assistant, .parts = &.{.{ .tool_call = .{
            .id = "call-1|fc_1",
            .name = "bash",
            .args = "{\"cmd\":\"ls\"}",
        } }} },
        .{ .role = .tool, .parts = &.{.{ .tool_result = .{
            .id = "call-1|fc_1",
            .output = "ok",
        } }} },
    };
    const tools = [_]providers.Tool{
        .{ .name = "bash", .desc = "Run shell", .schema = "{\"type\":\"object\"}" },
    };
    const body = try buildBodyImpl(testing.allocator, .{
        .model = "gpt-5",
        .msgs = &msgs,
        .tools = &tools,
        .opts = .{ .thinking = .off },
    });
    defer testing.allocator.free(body);
    try expectSnap(@src(), body,
        \\[]u8
        \\  "{"model":"gpt-5","stream":true,"store":false,"max_output_tokens":16384,"input":[{"role":"developer","content":[{"type":"input_text","text":"sys"}]},{"role":"user","content":[{"type":"input_text","text":"run"}]},{"type":"function_call","call_id":"call-1","name":"bash","arguments":"{\"cmd\":\"ls\"}"},{"type":"function_call_output","call_id":"call-1","output":"ok"}],"tools":[{"type":"function","name":"bash","description":"Run shell","parameters":{"type":"object"},"strict":false}]}"
    );
}

test "buildBody replaces invalid utf8 tool output lossy" {
    const msgs = [_]providers.Msg{
        .{ .role = .user, .parts = &.{.{ .text = "run" }} },
        .{ .role = .assistant, .parts = &.{.{ .tool_call = .{
            .id = "call-1|fc_1",
            .name = "bash",
            .args = "{\"cmd\":\"ls\"}",
        } }} },
        .{ .role = .tool, .parts = &.{.{ .tool_result = .{
            .id = "call-1|fc_1",
            .output = utf8_case.bad_tool_out[0..],
        } }} },
    };
    const body = try buildBodyImpl(testing.allocator, .{
        .model = "gpt-5",
        .msgs = &msgs,
        .opts = .{ .thinking = .off },
    });
    defer testing.allocator.free(body);
    try expectSnap(@src(), body,
        \\[]u8
        \\  "{"model":"gpt-5","stream":true,"store":false,"max_output_tokens":16384,"input":[{"role":"user","content":[{"type":"input_text","text":"run"}]},{"type":"function_call","call_id":"call-1","name":"bash","arguments":"{\"cmd\":\"ls\"}"},{"type":"function_call_output","call_id":"call-1","output":"o?k?"}]}"
    );
}

test "parseSseData property randomized tool lifecycle preserves args and tool stop" {
    var stream = testStream();
    defer stream.arena.deinit();
    defer stream.ext.tool_call_id.deinit(testing.allocator);
    defer stream.tool_name.deinit(testing.allocator);
    defer stream.tool_args.deinit(testing.allocator);

    var prng = std.Random.DefaultPrng.init(0x0A11_C0DE);
    const rnd = prng.random();

    var iter: usize = 0;
    while (iter < 128) : (iter += 1) {
        resetParserState(&stream);

        var id_buf: [24]u8 = undefined;
        const call_id = try std.fmt.bufPrint(&id_buf, "call-{d}", .{iter});

        var head_buf: [16]u8 = undefined;
        const args_head = randSafeToken(rnd, &head_buf);
        var tail_buf: [16]u8 = undefined;
        const args_tail = randSafeToken(rnd, &tail_buf);

        var full_buf: [64]u8 = undefined;
        const args_full = try std.fmt.bufPrint(&full_buf, "{s}{s}", .{ args_head, args_tail });

        var ev_added_buf: [256]u8 = undefined;
        const ev_added = try std.fmt.bufPrint(
            &ev_added_buf,
            "{{\"type\":\"response.output_item.added\",\"item\":{{\"type\":\"function_call\",\"call_id\":\"{s}\",\"name\":\"bash\",\"arguments\":\"{s}\"}}}}",
            .{ call_id, args_head },
        );
        try testing.expect((try testParse(&stream, ev_added)) == null);

        var ev_delta_buf: [192]u8 = undefined;
        const ev_delta = try std.fmt.bufPrint(
            &ev_delta_buf,
            "{{\"type\":\"response.function_call_arguments.delta\",\"delta\":\"{s}\"}}",
            .{args_tail},
        );
        try testing.expect((try testParse(&stream, ev_delta)) == null);

        var ev_done_args_buf: [256]u8 = undefined;
        const ev_done_args = try std.fmt.bufPrint(
            &ev_done_args_buf,
            "{{\"type\":\"response.function_call_arguments.done\",\"arguments\":\"{s}\"}}",
            .{args_full},
        );
        try testing.expect((try testParse(&stream, ev_done_args)) == null);

        var ev_item_done_buf: [256]u8 = undefined;
        const ev_item_done = try std.fmt.bufPrint(
            &ev_item_done_buf,
            "{{\"type\":\"response.output_item.done\",\"item\":{{\"type\":\"function_call\",\"call_id\":\"{s}\",\"name\":\"bash\"}}}}",
            .{call_id},
        );
        const tool_ev = (try testParse(&stream, ev_item_done)) orelse return error.TestUnexpectedResult;
        switch (tool_ev) {
            .tool_call => |tc| {
                try testing.expectEqualStrings(call_id, tc.id);
                try testing.expectEqualStrings("bash", tc.name);
                // pi-ai 1.4.0 settles a finished slot with
                // `parseToolCallArguments(item.arguments || partialJson)`
                // (`openai-responses-shared.js:676`). The two fragments joined
                // are a random token, not a JSON object, so the call is `{}`
                // plus an `argumentsError` that carries the text: that text is
                // what proves the item's arguments and the delta were joined.
                try testing.expectEqualStrings("{}", tc.args);
                const message = tc.arguments_error orelse return error.TestUnexpectedResult;
                try testing.expect(std.mem.endsWith(u8, message, args_full));
            },
            else => return error.TestUnexpectedResult,
        }

        const usage_ev = (try testParse(
            &stream,
            "{\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"usage\":{\"input_tokens\":2,\"output_tokens\":3,\"total_tokens\":5}}}",
        )) orelse return error.TestUnexpectedResult;
        switch (usage_ev) {
            .usage => |usage| {
                try testing.expectEqual(@as(u64, 2), usage.in_tok);
                try testing.expectEqual(@as(u64, 3), usage.out_tok);
                try testing.expectEqual(@as(u64, 5), usage.tot_tok);
            },
            else => return error.TestUnexpectedResult,
        }
        try testing.expect(stream.pending != null);
        try testing.expectEqual(providers.StopReason.tool, stream.pending.?.stop.reason);
    }
}

test "SseStream error mode emits err then stop" {
    var stream = testStream();
    defer stream.arena.deinit();

    stream.err_mode = true;
    stream.err_text = "429 rate limited";

    const ev1 = try stream.next();
    try testing.expect(ev1 != null);
    try testing.expectEqualStrings("429 rate limited", ev1.?.err);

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

    // Simulate completed event setting pending stop
    stream.done = true;
    stream.pending = .{ .stop = .{ .reason = .done } };

    const ev = try stream.next();
    const snap = try std.fmt.allocPrint(testing.allocator, "reason={s}\n", .{
        @tagName(ev.?.stop.reason),
    });
    defer testing.allocator.free(snap);
    try oh.snap(@src(),
        \\[]u8
        \\  "reason=done
        \\"
    ).expectEqual(snap);

    // After pending consumed, done=true returns null
    try testing.expect((try stream.next()) == null);
}

test "parseSseData failed emits err and stop" {
    var stream = testStream();
    defer stream.arena.deinit();
    const ev = try testParse(&stream,
        \\{"type":"response.failed"}
    );
    try testing.expect(ev != null);
    try testing.expectEqualStrings("response failed", ev.?.err);
    try testing.expect(stream.pending != null);
    try testing.expectEqual(providers.StopReason.err, stream.pending.?.stop.reason);
}

test "parseSseData fuzz random payloads do not crash parser state" {
    var stream = testStream();
    defer stream.arena.deinit();
    defer stream.ext.tool_call_id.deinit(testing.allocator);
    defer stream.tool_name.deinit(testing.allocator);
    defer stream.tool_args.deinit(testing.allocator);

    var prng = std.Random.DefaultPrng.init(0x5eed_0a11);
    const rnd = prng.random();

    var seed: usize = 0;
    while (seed < 4096) : (seed += 1) {
        const len = rnd.intRangeAtMost(usize, 0, 192);
        var buf: [192]u8 = undefined;
        rnd.bytes(buf[0..len]);

        // Best effort random JSON-ish envelope to exercise fast/slow parser paths.
        var out: std.ArrayListUnmanaged(u8) = .empty;
        defer out.deinit(testing.allocator);
        try out.appendSlice(testing.allocator, "{\"type\":\"");
        try out.appendSlice(testing.allocator, buf[0..@min(len, 24)]);
        try out.appendSlice(testing.allocator, "\",\"delta\":\"");
        if (len > 24) try out.appendSlice(testing.allocator, buf[24..len]);
        try out.appendSlice(testing.allocator, "\"}");

        const ar = stream.arena.allocator();
        const copy = try ar.dupe(u8, out.items);
        _ = stream.parseSseData(copy) catch |err| {
            if (err == error.OutOfMemory) return err;
            return error.TestUnexpectedResult;
        };
    }
}

test "fuzz parseSseData survives arbitrary bytes" {
    var stream = testStream();
    defer stream.arena.deinit();
    defer stream.ext.tool_call_id.deinit(testing.allocator);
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
        "{\"type\":\"response.output_text.delta\",\"delta\":\"hi\"}",
        "{\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}",
        "{\"type\":\"response.output_item.added\",\"item\":{\"type\":\"function_call\",\"call_id\":\"c1\",\"name\":\"bash\"}}",
        "{\"type\":\"response.failed\"}",
        "{\"type\":\"error\",\"message\":\"boom\"}",
        "",
        "not json",
        "\xff\xfe\x00\x01",
    } });
}

// ── Endpoint tests ─────────────────────────────────────────────────────

fn testAuth(value: auth_mod.Auth) auth_mod.Result {
    return .{
        .arena = std.heap.ArenaAllocator.init(testing.allocator),
        .auth = value,
    };
}

fn headersText(alloc: std.mem.Allocator, hdrs: []const std.http.Header) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    for (hdrs) |h| try out.writer.print("{s}={s}\n", .{ h.name, h.value });
    return out.toOwnedSlice();
}

test "default endpoint resolves to the unchanged OpenAI target" {
    const ep = Endpoint{};
    const url = try ep.urlAlloc(testing.allocator);
    defer testing.allocator.free(url);
    try expectSnap(@src(), url,
        \\[]u8
        \\  "https://api.openai.com/v1/responses"
    );

    // Pinned against the comptime pair that drives today's request.
    const p = try ep.parts(testing.allocator);
    defer testing.allocator.free(p.path);
    try testing.expectEqualStrings("https", p.scheme);
    try testing.expectEqualStrings(Cfg.api_host, p.host);
    try testing.expect(p.port == null);
    try testing.expectEqualStrings(Cfg.api_path, p.path);
}

test "endpoint composes url from base_url with slash port and scheme variants" {
    const cases = [_]struct { base: []const u8, api: Api }{
        .{ .base = "https://api.example.com/v1", .api = .chat_completions },
        .{ .base = "https://api.example.com/v1/", .api = .chat_completions },
        .{ .base = "https://api.example.com/v1///", .api = .chat_completions },
        .{ .base = "https://api.example.com", .api = .chat_completions },
        .{ .base = "http://localhost:11434", .api = .chat_completions },
        .{ .base = "localhost:11434/v1", .api = .chat_completions },
        .{ .base = "https://api.example.com/v1?x=1", .api = .chat_completions },
        .{ .base = "https://api.example.com/v1", .api = .responses },
        .{ .base = "", .api = .responses },
    };
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    for (cases) |c| {
        const url = try (Endpoint{ .base_url = c.base, .compat = .{ .api = c.api } }).urlAlloc(testing.allocator);
        defer testing.allocator.free(url);
        try out.writer.print("{s} => {s}\n", .{ c.base, url });
    }
    const snap = try out.toOwnedSlice();
    defer testing.allocator.free(snap);
    try expectSnap(@src(), snap,
        \\[]u8
        \\  "https://api.example.com/v1 => https://api.example.com/v1/chat/completions
        \\https://api.example.com/v1/ => https://api.example.com/v1/chat/completions
        \\https://api.example.com/v1/// => https://api.example.com/v1/chat/completions
        \\https://api.example.com => https://api.example.com/chat/completions
        \\http://localhost:11434 => http://localhost:11434/chat/completions
        \\localhost:11434/v1 => https://localhost:11434/v1/chat/completions
        \\https://api.example.com/v1?x=1 => https://api.example.com/v1/chat/completions
        \\https://api.example.com/v1 => https://api.example.com/v1/responses
        \\ => https://api.openai.com/v1/responses
        \\"
    );
}

test "endpoint rejects unusable base_url" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    var auth = testAuth(.{ .api_key = "sk-test" });
    defer auth.deinit();
    _ = &auth;

    try testing.expectError(error.InvalidEndpoint, (Endpoint{ .base_url = "https://" }).parts(ar));
    try testing.expectError(error.InvalidEndpoint, (Endpoint{ .base_url = "http://:8080" }).parts(ar));
    try testing.expectError(error.InvalidEndpoint, (Endpoint{ .base_url = "ftp://host/v1" }).parts(ar));
}

test "default endpoint headers are what Cfg sends today" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    var auth = testAuth(.{ .api_key = "sk-test" });
    defer auth.deinit();

    const endpoint_hdrs = try (Endpoint{}).buildHeaders(&auth, ar);
    const cfg_hdrs = try Cfg.buildAuthHeaders(&auth, ar);
    try testing.expectEqualStrings(
        try headersText(ar, cfg_hdrs.items),
        try headersText(ar, endpoint_hdrs.items),
    );

    const text = try headersText(ar, endpoint_hdrs.items);
    try expectSnap(@src(), text,
        \\[]u8
        \\  "content-type=application/json
        \\authorization=Bearer sk-test
        \\"
    );
}

test "endpoint key follows the requested auth style" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    var auth = testAuth(.{ .api_key = "sk-stored" });
    defer auth.deinit();

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    for ([_]AuthStyle{ .bearer, .raw, .none }) |style| {
        const ep = Endpoint{ .api_key = "sk-endpoint", .auth_style = style };
        const text = try headersText(ar, (try ep.buildHeaders(&auth, ar)).items);
        try out.writer.print("[{s}]{s}", .{ @tagName(style), text });
    }
    const snap = try out.toOwnedSlice();
    defer testing.allocator.free(snap);
    try expectSnap(@src(), snap,
        \\[]u8
        \\  "[bearer]content-type=application/json
        \\authorization=Bearer sk-endpoint
        \\[raw]content-type=application/json
        \\authorization=sk-endpoint
        \\[none]content-type=application/json
        \\"
    );
}

test "endpoint keeps oauth bearer and appends extra headers" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    var auth = testAuth(.{ .oauth = .{
        .access = "tok-123",
        .refresh = "ref-123",
        .expires = 0,
    } });
    defer auth.deinit();

    const ep = Endpoint{
        .base_url = "https://api.example.com/v1",
        .headers = &.{.{ .name = "HTTP-Referer", .value = "https://pz.local" }},
    };
    const text = try headersText(ar, (try ep.buildHeaders(&auth, ar)).items);
    try expectSnap(@src(), text,
        \\[]u8
        \\  "content-type=application/json
        \\authorization=Bearer tok-123
        \\HTTP-Referer=https://pz.local
        \\"
    );
}

test "endpoint extra header replaces a built header in place" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    var auth = testAuth(.{ .api_key = "sk-stored" });
    defer auth.deinit();

    const ep = Endpoint{
        .base_url = "https://api.example.com/v1",
        .headers = &.{
            .{ .name = "Authorization", .value = "Bearer sk-override" },
            .{ .name = "HTTP-Referer", .value = "https://pz.local" },
        },
    };
    const hdrs = try ep.buildHeaders(&auth, ar);
    // Three headers, not four: the built authorization was replaced, not duplicated.
    try testing.expectEqual(@as(usize, 3), hdrs.items.len);

    const text = try headersText(ar, hdrs.items);
    try expectSnap(@src(), text,
        \\[]u8
        \\  "content-type=application/json
        \\Authorization=Bearer sk-override
        \\HTTP-Referer=https://pz.local
        \\"
    );
}

test "endpoint rejects header injection attempts" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    var auth = testAuth(.{ .api_key = "sk-test" });
    defer auth.deinit();

    try testing.expectError(error.InvalidHeader, (Endpoint{
        .headers = &.{.{ .name = "x-evil", .value = "a\r\nx-injected: 1" }},
    }).buildHeaders(&auth, ar));
    try testing.expectError(error.InvalidHeader, (Endpoint{
        .headers = &.{.{ .name = "x bad", .value = "v" }},
    }).buildHeaders(&auth, ar));
    try testing.expectError(error.InvalidHeader, (Endpoint{
        .headers = &.{.{ .name = "", .value = "v" }},
    }).buildHeaders(&auth, ar));
}

test "buildBody limit field follows the compat knob" {
    const msgs = [_]providers.Msg{
        .{ .role = .user, .parts = &.{.{ .text = "hi" }} },
    };
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    for ([_]MaxTokensField{ .max_output_tokens, .max_tokens, .max_completion_tokens, .omit }) |field| {
        const body = try buildBodyFor(testing.allocator, .{
            .model = "m",
            .msgs = &msgs,
            .opts = .{ .thinking = .off, .max_out = 64 },
        }, .{ .max_tokens_field = field });
        defer testing.allocator.free(body);
        try out.writer.print("[{s}]{s}\n", .{ @tagName(field), body });
    }
    const snap = try out.toOwnedSlice();
    defer testing.allocator.free(snap);
    try expectSnap(@src(), snap,
        \\[]u8
        \\  "[max_output_tokens]{"model":"m","stream":true,"store":false,"max_output_tokens":64,"input":[{"role":"user","content":[{"type":"input_text","text":"hi"}]}]}
        \\[max_tokens]{"model":"m","stream":true,"store":false,"max_tokens":64,"input":[{"role":"user","content":[{"type":"input_text","text":"hi"}]}]}
        \\[max_completion_tokens]{"model":"m","stream":true,"store":false,"max_completion_tokens":64,"input":[{"role":"user","content":[{"type":"input_text","text":"hi"}]}]}
        \\[omit]{"model":"m","stream":true,"store":false,"input":[{"role":"user","content":[{"type":"input_text","text":"hi"}]}]}
        \\"
    );
}

test "buildBody drops store and reasoning when the endpoint rejects them" {
    const msgs = [_]providers.Msg{
        .{ .role = .user, .parts = &.{.{ .text = "hi" }} },
    };
    const body = try buildBodyFor(testing.allocator, .{
        .model = "m",
        .msgs = &msgs,
        .opts = .{ .thinking = .adaptive },
    }, .{ .send_store = false, .send_reasoning = false });
    defer testing.allocator.free(body);
    try expectSnap(@src(), body,
        \\[]u8
        \\  "{"model":"m","stream":true,"max_output_tokens":16384,"input":[{"role":"user","content":[{"type":"input_text","text":"hi"}]}]}"
    );
}

test "endpoint url composition property: path keeps one separator per join" {
    const zc = @import("zcheck");
    // Arbitrary base_url: parts() may reject it, but only as InvalidEndpoint.
    // Any other error (OutOfMemory included) fails the property. The path
    // checks run on accepted bases only; the second property below makes
    // sure they run on every case.
    try zc.check(struct {
        fn prop(args: struct { input: zc.String }) bool {
            const ep = Endpoint{
                .base_url = args.input.slice(),
                .compat = .{ .api = .chat_completions },
            };
            const p = ep.parts(std.testing.allocator) catch |err| return err == error.InvalidEndpoint;
            defer std.testing.allocator.free(p.path);
            if (p.path.len == 0 or p.path[0] != '/') return false;
            if (std.mem.indexOf(u8, p.path, "//") != null) return false;
            return std.mem.endsWith(u8, p.path, Endpoint.chat_completions_route);
        }
    }.prop, .{ .iterations = 200 });
    // Fixed host, slash-dense path: parts() must accept every generated base, so
    // the path checks run on every case and cannot pass by rejection.
    // About one byte in four becomes '/', so the separator runs that joinPath
    // collapses show up in most cases.
    try zc.check(struct {
        fn prop(args: struct { path: zc.String }) bool {
            const src = args.path.slice();
            var path_buf: [zc.String.MAX_LEN]u8 = undefined;
            for (src, path_buf[0..src.len]) |c, *out| out.* = if (c % 4 == 0) '/' else c;
            var buf: [128]u8 = undefined;
            const base = std.fmt.bufPrint(&buf, "https://api.example.test/{s}", .{path_buf[0..src.len]}) catch return false;
            const ep = Endpoint{
                .base_url = base,
                .compat = .{ .api = .chat_completions },
            };
            const p = ep.parts(std.testing.allocator) catch return false;
            defer std.testing.allocator.free(p.path);
            if (!std.mem.eql(u8, p.host, "api.example.test")) return false;
            if (p.path.len == 0 or p.path[0] != '/') return false;
            if (std.mem.indexOf(u8, p.path, "//") != null) return false;
            return std.mem.endsWith(u8, p.path, Endpoint.chat_completions_route);
        }
    }.prop, .{ .iterations = 200 });
}

// ── P-20: the pi-ai 1.4.0 openai-responses request ─────────────────────
//
// The Pi-profile writer is `buildPiBody`. Its oracle fixture
// (`openai_responses_reference.json`) is 33 bodies captured from pi-ai 1.4.0's own
// `openai-responses.js` `stream()`: see the sibling `*.provenance.json`.

const p20_reference = @embedFile("openai_responses_reference.json");

fn p20Body(label: []const u8, got: []const u8, want: []const u8) !void {
    if (std.mem.eql(u8, got, want)) return;
    var at: usize = 0;
    while (at < got.len and at < want.len and got[at] == want[at]) : (at += 1) {}
    const from = at -| 48;
    std.debug.print("\n{s}: bodies differ at byte {d}\n  got  [{s}]\n  want [{s}]\n", .{
        label, at, got[from..@min(got.len, at + 72)], want[from..@min(want.len, at + 72)],
    });
    return error.P20BodyMismatch;
}

fn p20Has(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

test "PI140-P20-responses-configuration-update" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const msgs = [_]providers.Msg{
        .{ .role = .system, .parts = &.{.{ .text = "SYS" }} },
        .{ .role = .user, .parts = &.{.{ .text = "hello" }} },
    };
    const tools = [_]providers.Tool{.{ .name = "read", .desc = "Read file contents", .schema = "{\"type\":\"object\"}" }};
    const req: providers.Request = .{
        .model = "gpt-5.4",
        .msgs = &msgs,
        .tools = &tools,
        .opts = .{ .max_out = 4096 },
        .session_id = "sess-abc",
    };

    // (1) A `configuration_update` effort puts the thinking level in an input item and
    //     pins the request's own `reasoning.effort` to `medium`
    //     (`CONFIGURATION_UPDATE_REQUEST_EFFORT`).
    const pinned = try buildPiBody(a, req, .{
        .reasoning = true,
        .reasoning_effort = "high",
        .mid_convo_effort = true,
        .api_key = "sk-live-key",
    });
    try testing.expect(p20Has(pinned, "{\"type\":\"configuration_update\",\"reasoning\":{\"effort\":\"high\"}}]"));
    try testing.expect(p20Has(pinned, "\"reasoning\":{\"effort\":\"medium\",\"summary\":\"auto\"}"));
    // The item carries the level the model's `thinkingLevelMap` maps it to; the pin is
    // independent of it.
    const mapped = try buildPiBody(a, req, .{
        .reasoning = true,
        .reasoning_effort = "high",
        .mid_convo_effort = true,
        .thinking_levels = .{ .high = .{ .value = "xhigh" } },
        .api_key = "sk-live-key",
    });
    try testing.expect(p20Has(mapped, "{\"type\":\"configuration_update\",\"reasoning\":{\"effort\":\"xhigh\"}}]"));
    try testing.expect(p20Has(mapped, "\"reasoning\":{\"effort\":\"medium\",\"summary\":\"auto\"}"));
    // Without the compat flag the level stays in `reasoning.effort` and no item is written.
    const plain = try buildPiBody(a, req, .{ .reasoning = true, .reasoning_effort = "high", .api_key = "sk-live-key" });
    try testing.expect(p20Has(plain, "\"reasoning\":{\"effort\":\"high\",\"summary\":\"auto\"}"));
    try testing.expect(!p20Has(plain, "configuration_update"));
    // A Sign in with ChatGPT credential rejects configuration_update items.
    const signin_effort = try buildPiBody(a, req, .{
        .reasoning = true,
        .reasoning_effort = "high",
        .mid_convo_effort = true,
        .api_key = "eyJhbGciOiJSUzI1NiJ9.accesstoken",
    });
    try testing.expect(!p20Has(signin_effort, "configuration_update"));
    try testing.expect(p20Has(signin_effort, "\"reasoning\":{\"effort\":\"high\",\"summary\":\"auto\"}"));

    // (2) `reasoningSummary` alone implies `medium`.
    const summary = try buildPiBody(a, req, .{ .reasoning = true, .reasoning_summary = "detailed" });
    try testing.expect(p20Has(summary, "\"reasoning\":{\"effort\":\"medium\",\"summary\":\"detailed\"}"));
    try testing.expect(!p20Has(summary, "configuration_update"));

    // (3) A non-`sk-` credential on api.openai.com is a Sign in with ChatGPT token:
    //     `prompt_cache_retention` and `prompt_cache_options` are omitted.
    const signin = try buildPiBody(a, req, .{
        .api_key = "eyJhbGciOiJSUzI1NiJ9.accesstoken",
        .cache_retention = .long,
        .supports_explicit_prompt_cache_mode = true,
    });
    try testing.expect(!p20Has(signin, "prompt_cache_retention"));
    try testing.expect(!p20Has(signin, "prompt_cache_options"));
    try testing.expect(p20Has(signin, "\"prompt_cache_key\":\"sess-abc\""));
    // An `sk-` key keeps the long-retention control.
    const long_retention = try buildPiBody(a, req, .{ .api_key = "sk-live-key", .cache_retention = .long });
    try testing.expect(p20Has(long_retention, "\"prompt_cache_retention\":\"24h\""));
    try testing.expect(!p20Has(long_retention, "prompt_cache_options"));
    // An explicit prompt-cache model sends `prompt_cache_options` instead.
    const explicit = try buildPiBody(a, req, .{
        .api_key = "sk-live-key",
        .cache_retention = .long,
        .supports_explicit_prompt_cache_mode = true,
    });
    try testing.expect(p20Has(explicit, "\"prompt_cache_options\":{\"ttl\":\"30m\"}"));
    try testing.expect(!p20Has(explicit, "prompt_cache_retention"));
    const explicit_none = try buildPiBody(a, req, .{
        .api_key = "sk-live-key",
        .cache_retention = .none,
        .supports_explicit_prompt_cache_mode = true,
    });
    try testing.expect(p20Has(explicit_none, "\"prompt_cache_options\":{\"mode\":\"explicit\"}"));
    try testing.expect(!p20Has(explicit_none, "prompt_cache_key"));

    // (4) The output floor: OpenAI Responses rejects `max_output_tokens` below 16.
    const tiny: providers.Request = .{ .model = "gpt-5.4", .msgs = &msgs, .opts = .{ .max_out = 8 } };
    const floored = try buildPiBody(a, tiny, .{ .api_key = "sk-live-key" });
    try testing.expect(p20Has(floored, "\"max_output_tokens\":16"));
    try testing.expect(!p20Has(floored, "\"max_output_tokens\":8"));
    try testing.expect(p20Has(try buildPiBody(a, req, .{ .api_key = "sk-live-key" }), "\"max_output_tokens\":4096"));
}

// ---- fixture replay --------------------------------------------------------------------------

fn p20ObjField(o: std.json.ObjectMap, key: []const u8) ?std.json.Value {
    return o.get(key);
}

fn p20Str(o: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = o.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn p20Bool(o: std.json.ObjectMap, key: []const u8, default: bool) bool {
    const v = o.get(key) orelse return default;
    return if (v == .bool) v.bool else default;
}

fn p20SetLevel(map: *models_json.ThinkingLevelMap, o: std.json.ObjectMap, name: []const u8) !void {
    const v = o.get(name) orelse return;
    const value: models_json.LevelValue = switch (v) {
        .string => |s| .{ .value = s },
        .null => .unsupported,
        else => return error.BadFixtureLevel,
    };
    map.setLevel(name, value);
}

fn p20Levels(o: std.json.ObjectMap) !models_json.ThinkingLevelMap {
    var map: models_json.ThinkingLevelMap = .{};
    for ([_][]const u8{ "off", "minimal", "low", "medium", "high", "xhigh", "max" }) |name| {
        try p20SetLevel(&map, o, name);
    }
    return map;
}

fn p20UserParts(a: std.mem.Allocator, content: std.json.Value) ![]providers.Part {
    var parts: std.ArrayListUnmanaged(providers.Part) = .empty;
    switch (content) {
        .string => |s| try parts.append(a, .{ .text = s }),
        .array => |arr| {
            for (arr.items) |block| {
                const o = block.object;
                const kind = p20Str(o, "type") orelse return error.BadFixtureBlock;
                if (std.mem.eql(u8, kind, "text")) {
                    try parts.append(a, .{ .text = p20Str(o, "text") orelse "" });
                } else if (std.mem.eql(u8, kind, "image")) {
                    try parts.append(a, .{ .image = .{
                        .mime_type = p20Str(o, "mimeType") orelse return error.BadFixtureBlock,
                        .data = p20Str(o, "data") orelse return error.BadFixtureBlock,
                    } });
                } else return error.BadFixtureBlock;
            }
        },
        else => return error.BadFixtureBlock,
    }
    return parts.toOwnedSlice(a);
}

/// pz stores one message per streamed block; the fixture's pi messages are converted
/// one block at a time, which is the same shape for every case here.
fn p20Msgs(a: std.mem.Allocator, ctx: std.json.ObjectMap) ![]providers.Msg {
    var out: std.ArrayListUnmanaged(providers.Msg) = .empty;
    if (p20Str(ctx, "systemPrompt")) |sys| {
        if (sys.len > 0) {
            const parts = try a.alloc(providers.Part, 1);
            parts[0] = .{ .text = sys };
            try out.append(a, .{ .role = .system, .parts = parts });
        }
    }
    const messages = (p20ObjField(ctx, "messages") orelse return error.BadFixtureContext).array.items;
    for (messages) |message| {
        const o = message.object;
        const role = p20Str(o, "role") orelse return error.BadFixtureRole;
        const content = p20ObjField(o, "content") orelse return error.BadFixtureRole;
        if (std.mem.eql(u8, role, "user")) {
            try out.append(a, .{ .role = .user, .parts = try p20UserParts(a, content) });
        } else if (std.mem.eql(u8, role, "system")) {
            const parts = try a.alloc(providers.Part, 1);
            parts[0] = .{ .text = content.string };
            try out.append(a, .{ .role = .system, .parts = parts });
        } else if (std.mem.eql(u8, role, "assistant")) {
            for (content.array.items) |block| {
                const b = block.object;
                const kind = p20Str(b, "type") orelse return error.BadFixtureBlock;
                const parts = try a.alloc(providers.Part, 1);
                if (std.mem.eql(u8, kind, "text")) {
                    parts[0] = .{ .text = p20Str(b, "text") orelse "" };
                } else if (std.mem.eql(u8, kind, "toolCall")) {
                    parts[0] = .{ .tool_call = .{
                        .id = p20Str(b, "id") orelse return error.BadFixtureBlock,
                        .name = p20Str(b, "name") orelse return error.BadFixtureBlock,
                        .args = try std.json.Stringify.valueAlloc(a, p20ObjField(b, "arguments") orelse return error.BadFixtureBlock, .{}),
                    } };
                } else return error.BadFixtureBlock;
                try out.append(a, .{ .role = .assistant, .parts = parts });
            }
        } else if (std.mem.eql(u8, role, "toolResult")) {
            var text: std.ArrayListUnmanaged(u8) = .empty;
            var images: std.ArrayListUnmanaged(providers.ImagePart) = .empty;
            if (content == .array) {
                for (content.array.items) |block| {
                    const b = block.object;
                    const kind = p20Str(b, "type") orelse return error.BadFixtureBlock;
                    if (std.mem.eql(u8, kind, "text")) {
                        if (text.items.len > 0) try text.append(a, '\n');
                        try text.appendSlice(a, p20Str(b, "text") orelse "");
                    } else if (std.mem.eql(u8, kind, "image")) {
                        try images.append(a, .{
                            .mime_type = p20Str(b, "mimeType") orelse return error.BadFixtureBlock,
                            .data = p20Str(b, "data") orelse return error.BadFixtureBlock,
                        });
                    } else return error.BadFixtureBlock;
                }
            }
            const parts = try a.alloc(providers.Part, 1);
            parts[0] = .{ .tool_result = .{
                .id = p20Str(o, "toolCallId") orelse return error.BadFixtureBlock,
                .output = try text.toOwnedSlice(a),
                .images = try images.toOwnedSlice(a),
            } };
            try out.append(a, .{ .role = .tool, .parts = parts });
        } else return error.BadFixtureRole;
    }
    return out.toOwnedSlice(a);
}

fn p20Tools(a: std.mem.Allocator, ctx: std.json.ObjectMap) ![]const providers.Tool {
    const list = p20ObjField(ctx, "tools") orelse return &.{};
    if (list != .array) return &.{};
    var out: std.ArrayListUnmanaged(providers.Tool) = .empty;
    for (list.array.items) |tool| {
        const o = tool.object;
        try out.append(a, .{
            .name = p20Str(o, "name") orelse return error.BadFixtureTool,
            .desc = p20Str(o, "description") orelse "",
            .schema = try std.json.Stringify.valueAlloc(a, p20ObjField(o, "parameters") orelse return error.BadFixtureTool, .{}),
        });
    }
    return out.toOwnedSlice(a);
}

fn p20Dial(model: std.json.ObjectMap, options: std.json.ObjectMap) !Pi {
    var pi: Pi = .{
        .provider = p20Str(model, "provider") orelse "openai",
        .base_url = p20Str(model, "baseUrl") orelse builtin_base_url,
        .reasoning = p20Bool(model, "reasoning", false),
        .api_key = p20Str(options, "apiKey"),
        .reasoning_effort = p20Str(options, "reasoningEffort"),
        .reasoning_summary = p20Str(options, "reasoningSummary"),
    };
    if (p20Str(options, "cacheRetention")) |retention| {
        pi.cache_retention = if (std.mem.eql(u8, retention, "long"))
            .long
        else if (std.mem.eql(u8, retention, "none"))
            .none
        else
            .short;
    }
    if (p20ObjField(model, "thinkingLevelMap")) |levels| pi.thinking_levels = try p20Levels(levels.object);
    if (p20ObjField(model, "compat")) |compat| {
        const c = compat.object;
        pi.mid_convo_effort = p20Bool(c, "supportsMidConvoEffort", false);
        pi.supports_mid_convo_system_messages = p20Bool(c, "supportsMidConvoSystemMessages", false);
        pi.supports_developer_role = p20Bool(c, "supportsDeveloperRole", true);
        pi.supports_strict_mode = p20Bool(c, "supportsStrictMode", false);
        pi.supports_long_cache_retention = p20Bool(c, "supportsLongCacheRetention", true);
        pi.supports_explicit_prompt_cache_mode = p20Bool(c, "supportsExplicitPromptCacheMode", false);
        pi.supports_max_output_tokens = p20Bool(c, "supportsMaxOutputTokens", true);
    }
    if (p20ObjField(model, "input")) |input| {
        if (input == .array) {
            for (input.array.items) |item| {
                if (item == .string and std.mem.eql(u8, item.string, "image")) pi.image_input = true;
            }
        }
    }
    return pi;
}

test "PI140-P20-responses-oracle" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const doc = try std.json.parseFromSlice(std.json.Value, a, p20_reference, .{});
    defer doc.deinit();
    const root = doc.value.object;
    const cases = (root.get("cases") orelse return error.BadFixture).array.items;
    try testing.expectEqual(@as(usize, 33), cases.len);

    for (cases) |case| {
        const o = case.object;
        const name = p20Str(o, "name") orelse return error.BadFixture;
        const model = (o.get("model") orelse return error.BadFixture).object;
        const options = (o.get("options") orelse return error.BadFixture).object;
        const ctx = (o.get("context") orelse return error.BadFixture).object;
        const want = p20Str(o, "bodyText") orelse return error.BadFixture;

        var req: providers.Request = .{
            .model = p20Str(model, "id") orelse return error.BadFixture,
            .msgs = try p20Msgs(a, ctx),
            .tools = try p20Tools(a, ctx),
        };
        if (p20ObjField(options, "maxTokens")) |max| {
            if (max == .integer) {
                const max_tokens: u32 = @intCast(max.integer);
                req.opts.max_out = max_tokens;
            }
        }
        if (p20ObjField(options, "temperature")) |temp| {
            const temp_value: f32 = switch (temp) {
                .float => |f| @floatCast(f),
                .integer => |i| @floatFromInt(i),
                else => return error.BadFixture,
            };
            req.opts.temp = temp_value;
        }
        req.session_id = p20Str(options, "sessionId");

        const got = try buildPiBody(a, req, try p20Dial(model, options));
        try p20Body(name, got, want);
    }
}

test "PI140-P20-builtin-responses: a Pi-profile run of the built-in provider writes pi-ai's request" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    const parts_sys = [_]providers.Part{.{ .text = "SYS" }};
    const parts_user = [_]providers.Part{.{ .text = "hi" }};
    const msgs = [_]providers.Msg{
        .{ .role = .system, .parts = &parts_sys },
        .{ .role = .user, .parts = &parts_user },
    };
    const req: providers.Request = .{
        .model = "o3",
        .msgs = &msgs,
        .opts = .{ .thinking = .off, .max_out = 256 },
        .session_id = "sess-1",
        .pi_profile = true,
    };

    // The built-in provider carries no models.json dial: pz's catalog says the
    // model reasons, so pi's request carries the off effort, and the system
    // turn travels as pi sends it to a reasoning model.
    const body = try Cfg.buildBody(ar, req, false);
    try std.testing.expectEqualStrings(
        "{\"model\":\"o3\",\"input\":[{\"role\":\"developer\",\"content\":\"SYS\"}" ++
            ",{\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":\"hi\"}]}]," ++
            "\"stream\":true,\"prompt_cache_key\":\"sess-1\",\"store\":false,\"max_output_tokens\":256," ++
            "\"reasoning\":{\"effort\":\"none\"}}",
        body,
    );

    // A Sign in with ChatGPT credential (the built-in endpoint with a key that
    // is not an `sk-` one) drops the fields that backend rejects, while pi
    // keeps the prompt cache key it computes from the session.
    const signin = try Cfg.buildBody(ar, req, true);
    try std.testing.expect(std.mem.indexOf(u8, signin, "max_output_tokens") == null);
    try std.testing.expect(std.mem.indexOf(u8, signin, "prompt_cache_retention") == null);
    try std.testing.expect(std.mem.indexOf(u8, signin, "\"prompt_cache_key\":\"sess-1\"") != null);

    // A native run keeps pz's own body, byte for byte.
    var native_req = req;
    native_req.pi_profile = false;
    const native = try Cfg.buildBody(ar, native_req, false);
    try std.testing.expect(std.mem.startsWith(u8, native, "{\"model\":\"o3\",\"stream\":true"));
}
