//! OpenAI-compatible endpoints from models.json (pi `openai-completions` and
//! `openai-responses`).
//!
//! A custom provider talks to its own `baseUrl` instead of api.openai.com.
//! The request target and headers come from `openai.Endpoint`:
//! `<baseUrl>/chat/completions` or `<baseUrl>/responses`, the bearer (or raw)
//! key, and the declared headers. The built-in client in openai.zig keeps its
//! hard-wired api.openai.com target and is not changed.
//!
//! Dialects:
//!   - chat_completions: request builder and SSE decoder live here.
//!   - responses: the wire format openai.zig already decodes, reused as-is.
//!     openai_responses.zig is a text-only builder (no tools, no tool
//!     results), so the agent path cannot use it without dropping tool calls.
//!
//! Transport is the shared `http_client` retry loop and SSE stream. Nothing
//! here reads the environment or the disk; the app passes a resolved `Config`.
const std = @import("std");
const iog = @import("iog");
const providers = @import("api.zig");
const pj = @import("../pi_stream_json.zig");
const jstext = @import("../jstext.zig");
const pi_http_error = @import("pi_http_error.zig");
const auth_mod = @import("auth.zig");
const hc = @import("http_client.zig");
const openai = @import("openai.zig");
const oauth_cb = @import("oauth_callback.zig");
const models_json = @import("models_json.zig");
const pi_wire = @import("pi_wire.zig");
const azure = @import("azure.zig");

/// Wire dialect a custom provider speaks.
pub const Dialect = enum { chat_completions, responses };

/// How a thinking level is spelled in a chat-completions request.
///
/// pi's `compat.thinkingFormat` picks one of these. The default is the
/// OpenAI convention, which is also what most servers expect.
pub const ThinkingFormat = enum {
    /// `reasoning_effort: "high"` - pi's "openai" and "reasoning_effort".
    openai,
    /// `reasoning: { "effort": "high" }` - the OpenRouter convention.
    openrouter,
    /// `reasoning: { "enabled": true }` - the Together convention.
    together,
    /// `enable_thinking: true` at the top level - the Qwen convention.
    qwen,
    /// `chat_template_kwargs: { "enable_thinking": true }` - vLLM and
    /// Hugging Face chat templates.
    chat_template,
    /// `chat_template_kwargs: { "enable_thinking": true, "preserve_thinking":
    /// true }` - local Qwen-compatible servers.
    qwen_chat_template,

    /// The spelling pi uses in a models.json `compat` object. Null when the
    /// name is one pz does not know: the caller refuses the provider rather
    /// than sending a shape the endpoint did not ask for.
    pub fn fromName(name: []const u8) ?ThinkingFormat {
        if (std.mem.eql(u8, name, "openai")) return .openai;
        if (std.mem.eql(u8, name, "reasoning_effort")) return .openai;
        if (std.mem.eql(u8, name, "openrouter")) return .openrouter;
        if (std.mem.eql(u8, name, "together")) return .together;
        if (std.mem.eql(u8, name, "qwen")) return .qwen;
        if (std.mem.eql(u8, name, "chat-template")) return .chat_template;
        if (std.mem.eql(u8, name, "qwen-chat-template")) return .qwen_chat_template;
        return null;
    }
};

/// The thinking settings of one endpoint: how the level is spelled, and the
/// chat-template switches pi's `compat.chatTemplateKwargs` carries.
pub const Thinking = struct {
    format: ThinkingFormat = .openai,
    /// Whether the endpoint accepts a reasoning-effort field at all (pi's
    /// `compat.supportsReasoningEffort`). False leaves the level out of the
    /// request rather than sending a field the server rejects. The
    /// chat-template formats are unaffected: there the thinking travels in
    /// the chat template, not in a reasoning parameter.
    send_reasoning: bool = true,
    /// pi's `compat.chatTemplateKwargs.enable_thinking`.
    chat_template_enable_thinking: ?bool = null,
    /// pi's `compat.chatTemplateKwargs.preserve_thinking`.
    chat_template_preserve_thinking: ?bool = null,
    /// A model's own vocabulary for the thinking levels (pi's
    /// `thinkingLevelMap`). A level the model does not support is left out
    /// of the request; a level it spells differently is spelled its way.
    thinking_level_map: ?models_json.ThinkingLevelMap = null,
};

/// A Pi profile run over the azure dialect: the model spec and the pi request options.
/// The client resolves them into its arena, so a resolved `Wire` never outlives it.
pub const PiAzure = struct {
    spec: azure.Spec,
    options: azure.Options = .{},
};

/// Resolved settings for one custom provider.
pub const Config = struct {
    dialect: Dialect,
    base_url: []const u8,
    /// `--api-key` when given, else the models.json apiKey. Null means the
    /// endpoint is called with no authorization header at all.
    api_key: ?[]const u8 = null,
    headers: []const openai.Header = &.{},
    /// Refuse redirects before forwarding credentials or declared headers.
    reject_redirects: bool = false,
    /// Reply-length field name; null picks the dialect's default.
    max_tokens_field: ?openai.MaxTokensField = null,
    /// How the thinking level is spelled in the request. Null picks the
    /// dialect's default.
    thinking_format: ?ThinkingFormat = null,
    /// Whether the endpoint accepts a reasoning-effort field at all (pi's
    /// `compat.supportsReasoningEffort`).
    send_reasoning: bool = true,
    /// pi's `compat.supportsStore`: the chat-completions body carries
    /// `"store": false` when the endpoint accepts the field.
    supports_store: bool = false,
    /// pi's `compat.supportsDeveloperRole`: the system turn travels as a
    /// `developer` message when the endpoint supports that role.
    supports_developer_role: bool = false,
    /// pi's `compat.supportsStrictMode`: the tool definitions carry the
    /// `strict` flag when the endpoint supports it.
    supports_strict_mode: bool = false,
    /// pi's cache and routing-affinity facts for this model
    /// (`pi_wire.cacheFacts`: `detectCompat` over the declared `compat`):
    /// `store`, `stream_options.include_usage`, `prompt_cache_key` and the
    /// session-affinity headers. Null keeps pz's historic request (no
    /// `prompt_cache_key`, no affinity headers, `store` from
    /// `supports_store`, `stream_options` always).
    cache_facts: ?pi_wire.CacheFacts = null,
    /// pi's `compat.chatTemplateKwargs.enable_thinking`.
    chat_template_enable_thinking: ?bool = null,
    /// pi's `compat.chatTemplateKwargs.preserve_thinking`.
    chat_template_preserve_thinking: ?bool = null,
    /// A model's own vocabulary for the thinking levels (pi's
    /// `thinkingLevelMap`).
    thinking_level_map: ?models_json.ThinkingLevelMap = null,
    /// The sampling default the model asks for (pi's `samplingParams`). It
    /// fills in what the request does not set.
    temperature: ?f32 = null,
    top_p: ?f32 = null,
    /// A Pi profile run: the chat-completions request is pi-ai's `openai-completions`
    /// request for this model (`pi_wire.zig`), and the compat knobs above are not read.
    /// On the Responses dialect the spec becomes pi-ai's `openai-responses` dial
    /// (P-20's writer in `openai.zig`), resolved into the client's arena at init.
    pi: ?pi_wire.Spec = null,
    /// pi-ai `identity` (`utils/identity.js`): the `User-Agent` and the provider
    /// attribution headers of a Pi profile run. They lead `endpoint.headers`, so
    /// a declared header of the same name replaces them. Ignored when `pi` is null.
    identity: pi_wire.Identity = pi_wire.identity.pi_client_identity,
    /// A Pi profile run over the `azure-openai-responses` dialect: the body is pi-ai's
    /// azure writer's (`azure.zig`), resolved into the client's arena at init.
    pi_azure: ?PiAzure = null,

    /// The thinking settings this config describes.
    pub fn thinking(self: Config) Thinking {
        return .{
            .format = self.thinking_format orelse .openai,
            .send_reasoning = self.send_reasoning,
            .chat_template_enable_thinking = self.chat_template_enable_thinking,
            .chat_template_preserve_thinking = self.chat_template_preserve_thinking,
            .thinking_level_map = self.thinking_level_map,
        };
    }
};

const default_max_tokens: u32 = 16384;

pub const Client = struct {
    alloc: std.mem.Allocator,
    /// Owns the endpoint strings (base URL, key, header names and values).
    arena: std.heap.ArenaAllocator,
    endpoint: openai.Endpoint,
    dialect: Dialect,
    reject_redirects: bool = false,
    /// How the thinking level is spelled in the request body.
    thinking: Thinking,
    /// Set for a Pi profile run on the chat-completions dialect; owned by `arena`.
    pi: ?pi_wire.Wire = null,
    /// Set for a Pi profile run on the `openai-responses` dialect: pi-ai's Responses
    /// dial (P-20's writer) with the model's fixed facts; owned by `arena`. The
    /// request's own thinking level is filled in per turn, the way pi's
    /// `options.reasoningEffort` is.
    pi_responses: ?openai.Pi = null,
    /// Set for a Pi profile run on the azure-openai-responses dialect; owned by `arena`.
    pi_azure: ?azure.Wire = null,
    /// Response-only compat resolved here while pi_wire remains request-only.
    pi_supports_finish_reason: bool = true,
    pi_provider: []const u8 = "",
    /// Never OAuth: the Endpoint always carries the key itself.
    auth: auth_mod.Result,
    provider: providers.Provider = .{ .vt = &provider_vt },
    /// Heap-allocated so Client keeps pointer alignment: `Provider.Bind` reaches
    /// the Client with @fieldParentPtr, which needs that.
    http: *std.http.Client,
    el: ?*hc.EventLoop = null,
    cancel: ?*providers.CancelPoll = null,

    /// Copies everything it keeps. A malformed baseUrl or header is an error
    /// here, so the session fails at startup instead of on the first turn.
    pub fn init(alloc: std.mem.Allocator, cfg: Config) !Client {
        var arena = std.heap.ArenaAllocator.init(alloc);
        errdefer arena.deinit();
        const ar = arena.allocator();

        // pi-ai `getIdentityHeaders`: the default `User-Agent` and the provider
        // attribution go first, so a declared header of the same name replaces
        // them (`{ ...getIdentityHeaders(model, identity), ...model.headers }`).
        // A declared header wins here rather than at send time, so the list
        // already holds the one value the request sends.
        var ident_list: std.ArrayListUnmanaged(openai.Header) = .empty;
        // The chat-completions run and the azure-openai-responses run both lead
        // with the identity headers.
        const ident_target: ?pi_wire.identity.Target = if (cfg.pi) |spec|
            .{ .provider = spec.provider, .base_url = spec.base_url }
        else if (cfg.pi_azure) |az|
            .{ .provider = az.spec.provider, .base_url = az.spec.base_url }
        else
            null;
        if (ident_target) |target| {
            var declared: std.ArrayListUnmanaged(openai.Header) = .empty;
            try pi_wire.identity.appendIdentityHeaders(ar, openai.Header, &declared, target, cfg.identity);
            for (declared.items) |h| {
                var shadowed = false;
                for (cfg.headers) |own| {
                    if (std.ascii.eqlIgnoreCase(own.name, h.name)) shadowed = true;
                }
                if (!shadowed) try ident_list.append(ar, h);
            }
        }
        const ua_slots = ident_list.items.len;
        const headers = try ar.alloc(openai.Header, cfg.headers.len + ua_slots);
        @memcpy(headers[0..ua_slots], ident_list.items);
        for (cfg.headers, headers[ua_slots..]) |src, *dst| {
            dst.* = .{
                .name = try ar.dupe(u8, src.name),
                .value = try ar.dupe(u8, src.value),
            };
        }
        const key: ?[]const u8 = if (cfg.api_key) |k| try ar.dupe(u8, k) else null;
        var endpoint: openai.Endpoint = .{
            .base_url = try ar.dupe(u8, cfg.base_url),
            .api_key = key,
            .auth_style = if (key == null) .none else .bearer,
            .headers = headers,
            .compat = .{
                .api = switch (cfg.dialect) {
                    .chat_completions => .chat_completions,
                    .responses => .responses,
                },
                .max_tokens_field = cfg.max_tokens_field orelse switch (cfg.dialect) {
                    .chat_completions => .max_tokens,
                    .responses => .max_output_tokens,
                },
                .send_reasoning = cfg.send_reasoning,
                .chat_store = cfg.supports_store,
                .developer_role = cfg.supports_developer_role,
                .strict_mode = cfg.supports_strict_mode,
            },
        };
        _ = try endpoint.toUri(ar);

        // pi's cache and routing-affinity facts: what the model's compat says
        // about `store`, `stream_options`, `prompt_cache_key` and the
        // session-affinity headers. A Pi profile run resolves the same facts
        // through `pi_wire.resolve`; the native writer takes them here.
        if (cfg.cache_facts) |facts| {
            endpoint.compat.chat_store = facts.store;
            endpoint.compat.stream_usage = facts.usage_in_streaming;
            endpoint.compat.prompt_cache_key = facts.prompt_cache_key;
            endpoint.compat.session_affinity = facts.send_affinity;
            endpoint.compat.affinity_format = facts.affinity;
        }

        var auth_res: auth_mod.Result = .{
            .arena = std.heap.ArenaAllocator.init(alloc),
            .auth = .{ .api_key = "" },
        };
        errdefer auth_res.deinit();
        _ = try endpoint.buildHeaders(&auth_res, ar);

        const http = try alloc.create(std.http.Client);
        http.* = .{ .allocator = alloc, .io = iog.get() };
        errdefer {
            http.deinit();
            alloc.destroy(http);
        }

        // The level map is copied into the client's own arena: the file that
        // named it may be unloaded before the first turn.
        var thinking = cfg.thinking();
        if (cfg.thinking_level_map) |m| {
            thinking.thinking_level_map = try models_json.dupeThinkingLevelMap(ar, m);
        }

        // The model's own sampling defaults ride along with the endpoint:
        // they fill in what the request does not set.
        endpoint.compat.temperature = cfg.temperature;
        endpoint.compat.top_p = cfg.top_p;

        // A Pi profile run resolves pi-ai's compat once, here, so a setting pz cannot
        // honour refuses the provider at startup instead of on the first turn.
        const pi: ?pi_wire.Wire = if (cfg.pi) |spec|
            (if (cfg.dialect == .chat_completions) try pi_wire.resolve(ar, spec) else null)
        else
            null;
        // The Responses dialect's Pi-profile writer is pi-ai's `openai-responses`
        // request (P-20): the model's fixed facts resolve into the arena here, and
        // the request's own thinking level is filled in per turn.
        const pi_responses: ?openai.Pi = if (cfg.pi) |spec|
            (if (cfg.dialect == .responses) try resolvePiResponses(ar, spec, key) else null)
        else
            null;
        // The azure dialect's writer resolves into the arena too: config, compat, levels and
        // sampling params are pi's before the first turn.
        const pi_azure: ?azure.Wire = if (cfg.pi_azure) |az|
            try azure.resolve(ar, az.spec, az.options)
        else
            null;

        const supports_finish_reason = if (cfg.pi) |spec| try piSupportsFinishReason(spec.compat) else true;
        // Finish allocating before moving the arena: a later growth would leave
        // the returned owner pointing at the arena's previous head block.
        const pi_provider = if (cfg.pi) |spec| try ar.dupe(u8, spec.provider) else "";
        return .{
            .alloc = alloc,
            .arena = arena,
            .endpoint = endpoint,
            .pi_supports_finish_reason = supports_finish_reason,
            .pi_provider = pi_provider,
            .dialect = cfg.dialect,
            .reject_redirects = cfg.reject_redirects,
            .thinking = thinking,
            .pi = pi,
            .pi_responses = pi_responses,
            .pi_azure = pi_azure,
            .auth = auth_res,
            .http = http,
        };
    }

    pub fn deinit(self: *Client) void {
        self.http.deinit();
        self.alloc.destroy(self.http);
        self.auth.deinit();
        self.arena.deinit();
    }

    pub fn isSub(_: *const Client) bool {
        return false;
    }

    /// The host this client posts to, for a report that has to name it
    /// (`Provider.Vt.endpoint`): the models.json `baseUrl`, or OpenAI's own
    /// when the endpoint names none.
    pub fn endpointName(self: *Client, buf: []u8) ?[]const u8 {
        return endpointNameOf(self.endpoint, buf);
    }

    /// The headers of one request: the endpoint's (content-type, authorization, declared
    /// headers), plus pi-ai's session-affinity block in a Pi profile run.
    pub fn requestHeaders(self: *Client, a: std.mem.Allocator, req: providers.Request) !std.ArrayListUnmanaged(std.http.Header) {
        var hdrs = try self.endpoint.buildHeaders(&self.auth, a);
        errdefer hdrs.deinit(a);
        // pi `createClient`'s session-affinity block: the session id in the
        // headers of the model's dial. A Pi profile run takes it from
        // `pi_wire.resolve`'s compat; the native writer from the facts of
        // `pi_wire.cacheFacts` (both are `detectCompat` over the same model).
        if (self.pi) |*wire| {
            try pi_wire.applySessionAffinity(wire.compat, req.session_id, &hdrs, a);
        } else {
            try pi_wire.applyAffinity(
                self.endpoint.compat.session_affinity,
                self.endpoint.compat.affinity_format,
                req.session_id,
                &hdrs,
                a,
            );
        }
        return hdrs;
    }

    fn start(self: *Client, req: providers.Request) anyerror!*providers.Stream {
        var sleeper = hc.RealSleeper{ .el = self.el };
        return self.startWithSleeper(req, &sleeper);
    }

    /// Uses the production HTTP retry path with an explicit sleeper. A sleeper
    /// is borrowed only during start; tests can record backoff without waiting.
    pub fn startWithSleeper(self: *Client, req: providers.Request, sleeper: anytype) anyerror!*providers.Stream {
        return switch (self.dialect) {
            .chat_completions => self.startWith(ChatStream, chatBodyOf, req, sleeper),
            .responses => self.startWith(openai.Client.Stream, responsesBodyOf, req, sleeper),
        };
    }

    /// The chat-completions request body: pi-ai's for a Pi profile run, pz's otherwise.
    pub fn chatBody(self: *const Client, alloc: std.mem.Allocator, req: providers.Request) anyerror![]u8 {
        if (self.pi) |*wire| return pi_wire.writeBody(alloc, req, wire);
        return writeChatBodyWithThinking(alloc, req, self.endpoint.compat, self.thinking);
    }

    /// The Responses request body: pi-ai's azure writer's for a Pi profile run over the azure
    /// dialect, pz's native Responses body otherwise.
    pub fn responsesBody(self: *const Client, alloc: std.mem.Allocator, req: providers.Request) anyerror![]u8 {
        return responsesBodyOf(self, alloc, req);
    }

    fn startWith(
        self: *Client,
        comptime Stream: type,
        build_body: *const fn (*const Client, std.mem.Allocator, providers.Request) anyerror![]u8,
        req: providers.Request,
        sleeper: anytype,
    ) anyerror!*providers.Stream {
        const stream = try self.alloc.create(Stream);
        stream.* = Stream.initFields(self.alloc);
        if (Stream == ChatStream) {
            if (self.pi != null) {
                enablePiDecoding(stream, self.pi_supports_finish_reason);
                stream.ext.pi.?.setOrigin(self.pi_provider, req.model) catch |err| {
                    ChatCfg.ext_deinit(stream, self.alloc);
                    stream.arena.deinit();
                    self.alloc.destroy(stream);
                    return err;
                };
            }
        }
        errdefer {
            if (Stream == ChatStream) ChatCfg.ext_deinit(stream, self.alloc);
            stream.arena.deinit();
            self.alloc.destroy(stream);
        }
        // pi-ai `onProviderStreamEvent`: the request's observer sees every raw event.
        try hc.armObserver(stream, self.alloc, req);
        errdefer hc.dropObserver(stream, self.alloc);
        const ar = stream.arena.allocator();

        const body = try build_body(self, ar, req);
        var hdrs = try self.requestHeaders(ar, req);
        const uri = try self.endpoint.toUri(ar);

        try hc.retryLoopWithPolicy(
            stream,
            self.http,
            uri,
            body,
            &hdrs,
            &self.auth,
            self.alloc,
            .openai,
            null,
            // A custom endpoint never carries an OAuth token (the endpoint holds
            // the key itself), so the offline switch - which only suppresses the
            // OAuth refresh request - cannot apply here.
            false,
            ar,
            sleeper,
            rebuildUnsupported,
            self.cancel,
            .{
                .reject_redirects = self.reject_redirects,
                .max_retries = if ((Stream == ChatStream and self.pi != null) or
                    (Stream == openai.Client.Stream and (self.pi_azure != null or self.pi_responses != null))) 0 else 3,
            },
        );
        // The shared retry loop cleans up its own errors. Once it succeeds,
        // this function owns the acquired request until the stream is returned.
        errdefer stream.req.deinit();

        const code: u16 = @backingInt(stream.response.head.status);
        const secrets: []const []const u8 = if (self.endpoint.api_key) |key| try ar.dupe([]const u8, &.{key}) else &.{};
        if (Stream == ChatStream and self.pi != null) {
            if (code < 200 or code >= 300) {
                try formatPiStatus(stream, ar, code, secrets);
            } else {
                stream.body_rdr = stream.response.reader(&stream.transfer_buf);
            }
        } else if (stream.response.head.status != .ok) {
            // A Pi-profile run over a Responses dialect prints what pi prints:
            // the openai SDK's error under the provider's prefix
            // (`openai-responses.js:182`), or Azure's (`azure-openai-responses.js:18`).
            if (Stream == openai.Client.Stream and self.pi_responses != null) {
                try hc.formatPiErrBody(stream, ar, .openai_responses, self.pi_provider, secrets);
            } else if (Stream == openai.Client.Stream and self.pi_azure != null) {
                try hc.formatPiErrBody(stream, ar, .azure_openai_responses, "azure", secrets);
            } else {
                try hc.formatErrBody(stream, ar, hc.extractJsonErrMsg, secrets);
            }
        } else {
            stream.body_rdr = stream.response.reader(&stream.transfer_buf);
        }
        return &stream.stream;
    }
};

fn formatPiStatus(stream: *ChatStream, ar: std.mem.Allocator, status: u16, secrets: []const []const u8) !void {
    const framed = stream.response.head.content_length != null or stream.response.head.transfer_encoding == .chunked;
    const encoding = stream.response.head.content_encoding;
    const transfer = stream.response.reader(&stream.transfer_buf);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var body: std.ArrayListUnmanaged(u8) = .empty;
    defer body.deinit(ar);
    switch (encoding) {
        .identity => try appendPiBody(transfer, ar, &body),
        .gzip, .deflate => {
            const container: std.compress.flate.Container = switch (encoding) {
                .gzip => .gzip,
                // Pinned Node/undici sniffs the first deflate byte: zlib's
                // compression-method nibble is 8; otherwise it accepts raw.
                .deflate => if ((transfer.peekByte() catch return error.ReadFailed) & 15 == 8) .zlib else .raw,
                else => return error.UnsupportedContentEncoding,
            };
            while (true) {
                var decompressor: std.compress.flate.Decompress = .init(transfer, container, &window);
                const start = body.items.len;
                try appendPiBody(&decompressor.reader, ar, &body);
                const member = body.items[start..];
                // Zig0.17 records these footer fields but does not validate them.
                switch (decompressor.container_metadata) {
                    .gzip => |footer| if (footer.crc != std.hash.Crc32.hash(member) or footer.count != member.len) return error.ReadFailed,
                    .zlib => |footer| if (footer.adler != std.hash.Adler32.hash(member)) return error.ReadFailed,
                    .raw => {},
                }
                if (container != .gzip) break;
                const next = transfer.peekByte() catch |err| switch (err) {
                    error.EndOfStream => break,
                    else => return err,
                };
                // Gunzip accepts zero padding and ignores the remaining tail.
                // Nonzero data starts another member; invalid headers fail.
                if (next == 0) break;
            }
        },
        .zstd => {
            var decompressor: std.compress.zstd.Decompress = .init(transfer, &window, .{ .verify_checksum = true });
            try appendPiBody(&decompressor.reader, ar, &body);
        },
        .compress => return error.UnsupportedContentEncoding,
    }
    // Compressed members can finish before HTTP framing, including valid gzip
    // padding. Finish the transfer without changing the decompressed-byte cap.
    if (encoding != .identity) _ = try transfer.discardRemaining();
    if (framed) {
        // The content-length reader can return EOF while bytes are still owed.
        if (stream.req.reader.state != .ready) return error.ReadFailed;
    }
    stream.err_text = try pi_http_error.formatStatus(ar, status, body.items);
    // pi shows the endpoint's own message; the credential the request carried
    // is the one secret an endpoint may echo back, and only it is removed.
    const redacted = try hc.redactSecretsAlloc(ar, stream.err_text.?, secrets);
    stream.err_text = redacted;
    stream.err_mode = true;
}

fn appendPiBody(reader: *std.Io.Reader, ar: std.mem.Allocator, body: *std.ArrayListUnmanaged(u8)) !void {
    // appendRemaining treats reaching its limit as overflow. Allow the sentinel
    // byte so exactly 1 MiB succeeds, and enforce one cap across every member.
    reader.appendRemaining(ar, body, .limited(pi_http_error.max_body_bytes - body.items.len + 1)) catch |err| switch (err) {
        error.StreamTooLong => return error.ErrorBodyTooLarge,
        else => return err,
    };
    if (body.items.len > pi_http_error.max_body_bytes) return error.ErrorBodyTooLarge;
}

const provider_vt = providers.Provider.Bind(Client, Client.start).vt;

/// The host an OpenAI-compatible client posts to, for a report that has to
/// name it (`Provider.Vt.endpoint`): the models.json `baseUrl`, or OpenAI's
/// own when the endpoint names none.
pub fn endpointNameOf(endpoint: openai.Endpoint, buf: []u8) ?[]const u8 {
    const base = hc.BaseUrl.parse(endpoint.base_url);
    if (base.host.len > 0) return hc.hostPort(base, buf);
    return openai.Endpoint.default_host;
}

/// Only called after an OAuth 401, which a custom endpoint never produces.
fn rebuildUnsupported(_: *auth_mod.Result, _: std.mem.Allocator) anyerror!std.ArrayListUnmanaged(std.http.Header) {
    return error.NotOAuth;
}

fn responsesBodyOf(self: *const Client, alloc: std.mem.Allocator, req: providers.Request) anyerror![]u8 {
    // A Pi profile run over the azure dialect: pi-ai's `azure-openai-responses` body.
    if (self.pi_azure) |*wire| return azure.writeBody(alloc, req, wire);
    // A Pi profile run over the openai-responses dialect: pi-ai's request for the model
    // (P-20), with the thinking level and the cache retention this request asks for.
    if (self.pi_responses) |dial| {
        var pi = dial;
        pi.reasoning_effort = pi_wire.clampLevel(dial.reasoning, dial.thinking_levels, req.opts);
        pi.cache_retention = if (req.cache_none)
            .none
        else if (req.cache_long)
            .long
        else
            dial.cache_retention;
        return openai.buildPiBody(alloc, req, pi);
    }
    return openai.buildBodyFor(alloc, req, self.endpoint.compat);
}

/// pi-ai's `openai-responses` dial (`openai.Pi`) for a Pi-profile run over a
/// models.json provider: the model's fixed facts, resolved into the client's arena.
///
/// The per-request half of the dial — the thinking level and the cache retention —
/// is filled in when the request is written (`responsesBodyOf`), the way pi reads
/// `options.reasoningEffort` and `options.cacheRetention` per call.
fn resolvePiResponses(
    ar: std.mem.Allocator,
    spec: pi_wire.Spec,
    api_key: ?[]const u8,
) !openai.Pi {
    var dial: openai.Pi = .{
        // pi `isChatGPTSignIn` reads the provider, the base URL and the key.
        .provider = try ar.dupe(u8, spec.provider),
        .base_url = try ar.dupe(u8, spec.base_url),
        .api_key = api_key,
        .reasoning = spec.reasoning,
        .image_input = spec.image_input,
    };
    if (spec.thinking_level_map) |m| dial.thinking_levels = try models_json.dupeThinkingLevelMap(ar, m);
    // pi's `getCompat` for this dialect (`openai-responses.js`): a key the file
    // names wins, and pi's default stands where it names none. A key that is not
    // a bool is refused, the way the chat-completions writer refuses it.
    const c = spec.compat;
    if (try respCompatBool(c, "supportsDeveloperRole")) |v| dial.supports_developer_role = v;
    if (try respCompatBool(c, "supportsMidConvoSystemMessages")) |v| dial.supports_mid_convo_system_messages = v;
    if (try respCompatBool(c, "supportsMidConvoEffort")) |v| dial.mid_convo_effort = v;
    if (try respCompatBool(c, "supportsLongCacheRetention")) |v| dial.supports_long_cache_retention = v;
    if (try respCompatBool(c, "supportsStrictMode")) |v| dial.supports_strict_mode = v;
    if (try respCompatBool(c, "supportsExplicitPromptCacheMode")) |v| dial.supports_explicit_prompt_cache_mode = v;
    if (try respCompatBool(c, "supportsMaxOutputTokens")) |v| dial.supports_max_output_tokens = v;
    if (try respCompatBool(c, "supportsAdditionalTools")) |v| dial.supports_additional_tools = v;
    if (try respCompatBool(c, "supportsToolSearch")) |v| dial.supports_tool_search = v;
    // pi `buildParams`: `resolveSamplingParams(model, ...)` is assigned to the body last. A
    // value whose shape pz cannot write is refused, never dropped.
    const sampling = try pi_wire.resolveSampling(ar, spec);
    dial.sampling = sampling.params;
    dial.sampling_levels = sampling.levels;
    return dial;
}

/// pi `model.compat?.<key>`: null when the file names none, and `UnknownCompat`
/// when it names something that is not a bool.
fn respCompatBool(c: models_json.Compat, key: []const u8) error{UnknownCompat}!?bool {
    const v = c.get(key) orelse return null;
    return switch (v) {
        .null => null,
        .bool => |b| b,
        else => error.UnknownCompat,
    };
}

fn chatBodyOf(self: *const Client, alloc: std.mem.Allocator, req: providers.Request) anyerror![]u8 {
    return self.chatBody(alloc, req);
}

// ── Chat Completions: request ─────────────────────────────────────────

/// The thinking level a request carries, in the vocabulary pz's built-in
/// clients use: the same budget-to-effort mapping openai.zig applies to the
/// Responses API.
///
/// Null means the request carries no level: thinking is off, or it is
/// `adaptive` - "the provider picks" - which is this dialect's default and
/// must not override the endpoint's own behaviour with a field the endpoint
/// may reject.
pub fn reasoningEffort(opts: providers.Opts) ?[]const u8 {
    return switch (opts.thinking) {
        .off, .adaptive => null,
        .budget => blk: {
            const b = opts.thinking_budget;
            if (b <= 1024) break :blk "minimal";
            if (b <= 4096) break :blk "low";
            if (b <= 16384) break :blk "medium";
            break :blk "high";
        },
    };
}

/// The name of the thinking level a request carries.
///
/// pz's own clients spell a thinking budget as an effort, and that effort is
/// not always the level the user asked for: a `max` budget is spelled
/// `high`. A model that names its own vocabulary (pi's `thinkingLevelMap`)
/// is keyed by the level, so the level is recovered from the budget here.
/// The budgets mirror `args.ThinkingLevel`'s own.
pub fn reasoningLevel(opts: providers.Opts) ?[]const u8 {
    return switch (opts.thinking) {
        .off, .adaptive => null,
        .budget => switch (opts.thinking_budget) {
            1024 => "minimal",
            4096 => "low",
            10240 => "medium",
            32768 => "high",
            65536 => "xhigh",
            131072 => "max",
            else => reasoningEffort(opts),
        },
    };
}

/// The chat-completions request body: `model`, `stream`, `stream_options`,
/// the reply-length field, the sampling knobs, the thinking level, `messages`
/// and `tools`. Field order is fixed so tests can compare the bytes.
pub fn writeChatBody(alloc: std.mem.Allocator, req: providers.Request, compat: openai.Compat) anyerror![]u8 {
    return writeChatBodyWithThinking(alloc, req, compat, .{});
}

/// The chat-completions request body with the endpoint's thinking settings.
pub fn writeChatBodyWithThinking(
    alloc: std.mem.Allocator,
    req: providers.Request,
    compat: openai.Compat,
    thinking: Thinking,
) anyerror![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    var js: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };

    try js.beginObject();
    try js.objectField("model");
    try js.write(req.model);
    try js.objectField("stream");
    try js.write(true);
    // pi's `buildParams`: an api.openai.com model carries the session id as
    // `prompt_cache_key` (clamped to 64 code points), so every turn of one
    // session is routed to the prefix it already cached. A request that turned
    // caching off carries none, as in pi.
    if (compat.prompt_cache_key and !req.cache_none) {
        if (req.session_id) |sid| {
            try js.objectField("prompt_cache_key");
            try js.write(pi_wire.clampCacheKey(sid));
        }
    }
    // pi's `compat.supportsStore`: the field is sent only when the endpoint
    // accepts it, because some servers 400 on it.
    if (compat.chat_store) {
        try js.objectField("store");
        try js.write(false);
    }
    // pi's `compat.supportsUsageInStreaming`: without `include_usage` a
    // streaming server sends no usage chunk, so pz would never learn about a
    // cache hit at all.
    if (compat.stream_usage) {
        try js.objectField("stream_options");
        try js.beginObject();
        try js.objectField("include_usage");
        try js.write(true);
        try js.endObject();
    }
    if (compat.max_tokens_field.fieldName()) |field| {
        try js.objectField(field);
        try js.write(req.opts.max_out orelse default_max_tokens);
    }
    // The model's own sampling default fills in what the request does not
    // set; the request's own value wins.
    if (req.opts.temp orelse compat.temperature) |t| {
        try js.objectField("temperature");
        try js.write(t);
    }
    if (req.opts.top_p orelse compat.top_p) |p| {
        try js.objectField("top_p");
        try js.write(p);
    }
    try writeThinking(&js, req.opts, thinking);
    try js.objectField("messages");
    try writeMessages(alloc, &js, req.msgs, compat.developer_role);
    if (req.tools.len > 0) {
        try js.objectField("tools");
        try writeTools(alloc, &js, req.tools, compat.strict_mode);
    }
    try js.endObject();
    return out.toOwnedSlice();
}

test "the chat body honours the store, developer role and strict flags" {
    const alloc = std.testing.allocator;
    const msgs = [_]providers.Msg{
        .{ .role = .system, .parts = &.{.{ .text = "sys" }} },
        .{ .role = .user, .parts = &.{.{ .text = "run" }} },
    };
    const tools = [_]providers.Tool{
        .{ .name = "bash", .desc = "Run shell", .schema = "{\"type\":\"object\"}" },
    };

    // Without the flags the body is the one pz always sent.
    const plain = try writeChatBody(alloc, .{
        .model = "m",
        .msgs = &msgs,
        .tools = &tools,
    }, .{});
    defer alloc.free(plain);
    try std.testing.expect(std.mem.indexOf(u8, plain, "\"store\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "\"role\":\"system\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "\"strict\"") == null);

    // With them the body changes in exactly the three places.
    const flagged = try writeChatBody(alloc, .{
        .model = "m",
        .msgs = &msgs,
        .tools = &tools,
    }, .{ .chat_store = true, .developer_role = true, .strict_mode = true });
    defer alloc.free(flagged);
    try std.testing.expect(std.mem.indexOf(u8, flagged, "\"store\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, flagged, "\"role\":\"developer\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, flagged, "\"strict\":false") != null);
}

/// Write the thinking level, in the shape the endpoint expects.
///
/// The level is dropped when thinking is off, and when the endpoint does not
/// accept a reasoning field at all (pi's `compat.supportsReasoningEffort`).
/// The chat-template formats are exempt: there the thinking travels in the
/// chat template, not in a reasoning parameter.
fn writeThinking(
    js: *std.json.Stringify,
    opts: providers.Opts,
    thinking: Thinking,
) !void {
    const effort = reasoningEffort(opts) orelse return;

    // A model may name its own vocabulary for the thinking levels: pi's
    // `thinkingLevelMap`. A level the model does not support is left out of
    // the request, and a level it spells differently is spelled its way.
    var value = effort;
    if (thinking.thinking_level_map) |map| {
        const level = reasoningLevel(opts) orelse return;
        if (map.unsupported(level)) return;
        value = map.wire(level) orelse effort;
    }

    switch (thinking.format) {
        .openai => {
            if (!thinking.send_reasoning) return;
            try js.objectField("reasoning_effort");
            try js.write(value);
        },
        .openrouter => {
            if (!thinking.send_reasoning) return;
            try js.objectField("reasoning");
            try js.beginObject();
            try js.objectField("effort");
            try js.write(value);
            try js.endObject();
        },
        .together => {
            if (!thinking.send_reasoning) return;
            try js.objectField("reasoning");
            try js.beginObject();
            try js.objectField("enabled");
            try js.write(true);
            try js.endObject();
        },
        .qwen => {
            if (!thinking.send_reasoning) return;
            try js.objectField("enable_thinking");
            try js.write(true);
        },
        .chat_template, .qwen_chat_template => {
            try js.objectField("chat_template_kwargs");
            try js.beginObject();
            try js.objectField("enable_thinking");
            try js.write(thinking.chat_template_enable_thinking orelse true);
            if (thinking.format == .qwen_chat_template) {
                try js.objectField("preserve_thinking");
                try js.write(thinking.chat_template_preserve_thinking orelse true);
            }
            try js.endObject();
        },
    }
}

/// Whether an assistant item says nothing at all: no text, no tool call.
///
/// pi-ai's `convertMessages` drops such a message instead of sending it:
/// `convertAssistant` returns nothing for "no text and no tool calls", and its
/// caller (`convert`) `continue`s past it. pz keeps "no text" in Pi's sense -
/// blank text is no text, `jstext.trim` being Pi's JS `String.trim`. This
/// port lives at `pi_wire.zig`'s `convertAssistant`
/// (`if (!has_content and msg.calls.len == 0) return null`).
fn assistantSaysNothing(msg: providers.Msg) bool {
    for (msg.parts) |part| switch (part) {
        .text => |text| if (jstext.trim(text).len > 0) return false,
        .tool_call => return false,
        // An image is content, and is refused later rather than dropped here.
        .image => return false,
        .tool_result => {},
    };
    return true;
}

fn writeMessages(alloc: std.mem.Allocator, js: *std.json.Stringify, msgs: []const providers.Msg, developer_role: bool) !void {
    try js.beginArray();
    var i: usize = 0;
    while (i < msgs.len) {
        const msg = msgs[i];
        if (msg.role == .assistant) {
            // The native history keeps one entry per streamed part, so a turn
            // that spoke and then called a tool arrives as two messages. The
            // model produced one, and the wire carries one (pi-ai's
            // `convertMessages`): a server-side prompt cache replays the shape
            // it was given, and a second assistant message is a second turn
            // boundary the chat template had never seen. Adjacent assistant
            // messages are always one turn - any result of the turn is a
            // `tool` message between them.
            var end = i + 1;
            while (end < msgs.len and msgs[end].role == .assistant) end += 1;
            if (end == i + 1) {
                // A lone assistant message keeps the shape it had - unless it
                // says nothing, which Pi drops (`assistantSaysNothing`).
                if (!assistantSaysNothing(msg)) try writeChatMessage(alloc, js, msg, developer_role);
            } else {
                // The items that say something, as the one message Pi writes.
                var parts_len: usize = 0;
                for (msgs[i..end]) |one| {
                    if (!assistantSaysNothing(one)) parts_len += one.parts.len;
                }
                if (parts_len > 0) {
                    const parts = try alloc.alloc(providers.Part, parts_len);
                    defer alloc.free(parts);
                    var at: usize = 0;
                    for (msgs[i..end]) |one| {
                        if (assistantSaysNothing(one)) continue;
                        for (one.parts) |part| {
                            parts[at] = part;
                            at += 1;
                        }
                    }
                    try writeChatMessage(alloc, js, .{ .role = .assistant, .parts = parts }, developer_role);
                }
            }
            i = end;
            continue;
        }
        if (msg.role == .tool) {
            for (msg.parts) |part| switch (part) {
                .tool_result => |r| try writeToolMessage(alloc, js, r),
                else => {},
            };
        } else {
            try writeChatMessage(alloc, js, msg, developer_role);
        }
        i += 1;
    }
    try js.endArray();
}

/// system, user and assistant turns. Assistant tool calls ride on the same
/// message as their text; tool results become separate `tool` messages.
/// A picture rides as an `image_url` part whose url is a data URI.
fn writeImageUrl(alloc: std.mem.Allocator, js: *std.json.Stringify, img: providers.ImagePart) !void {
    if (img.data.len == 0) return error.InvalidImagePart;
    const url = try std.fmt.allocPrint(alloc, "data:{s};base64,{s}", .{ img.mime_type, img.data });
    defer alloc.free(url);
    try js.beginObject();
    try js.objectField("type");
    try js.write("image_url");
    try js.objectField("image_url");
    try js.beginObject();
    try js.objectField("url");
    try js.write(url);
    try js.endObject();
    try js.endObject();
}
fn writeChatMessage(alloc: std.mem.Allocator, js: *std.json.Stringify, msg: providers.Msg, developer_role: bool) !void {
    const role: []const u8 = switch (msg.role) {
        // pi's `compat.supportsDeveloperRole`: the system turn travels as a
        // `developer` message when the endpoint supports that role.
        .system => if (developer_role) "developer" else "system",
        .user => "user",
        .assistant => "assistant",
        .tool => unreachable,
    };
    var text: std.ArrayListUnmanaged(u8) = .empty;
    defer text.deinit(alloc);
    var images: std.ArrayListUnmanaged(providers.ImagePart) = .empty;
    defer images.deinit(alloc);
    var has_calls = false;
    for (msg.parts) |part| switch (part) {
        .text => |t| {
            if (text.items.len > 0) try text.append(alloc, '\n');
            try text.appendSlice(alloc, t);
        },
        .tool_call => {
            has_calls = true;
        },
        .tool_result => {},
        // The chat completions API takes an image as a content array, and
        // this writer sends the text of a message as one string. An image is
        // refused rather than dropped: a model that cannot see the picture
        // must not answer as if it had.
        .image => |img| {
            // Fail closed: a picture with no bytes is refused rather than
            // sent as an empty part.
            if (img.data.len == 0) return error.InvalidImagePart;
            try images.append(alloc, img);
        },
    };

    try js.beginObject();
    try js.objectField("role");
    try js.write(role);
    try js.objectField("content");
    if (images.items.len > 0) {
        // The chat completions API takes a picture as a content array, so the
        // content of the turn stops being a string.
        try js.beginArray();
        if (text.items.len > 0) {
            try js.beginObject();
            try js.objectField("type");
            try js.write("text");
            try js.objectField("text");
            try hc.writeJsonLossy(alloc, js, text.items);
            try js.endObject();
        }
        for (images.items) |img| try writeImageUrl(alloc, js, img);
        try js.endArray();
    } else if (text.items.len == 0 and has_calls) {
        try js.write(@as(?[]const u8, null));
    } else {
        try hc.writeJsonLossy(alloc, js, text.items);
    }
    if (has_calls) {
        try js.objectField("tool_calls");
        try js.beginArray();
        for (msg.parts) |part| switch (part) {
            .tool_call => |c| {
                try js.beginObject();
                try js.objectField("id");
                try hc.writeJsonLossy(alloc, js, c.id);
                try js.objectField("type");
                try js.write("function");
                try js.objectField("function");
                try js.beginObject();
                try js.objectField("name");
                try hc.writeJsonLossy(alloc, js, c.name);
                try js.objectField("arguments");
                try hc.writeJsonLossy(alloc, js, c.args);
                try js.endObject();
                try js.endObject();
            },
            else => {},
        };
        try js.endArray();
    }
    try js.endObject();
}

fn writeToolMessage(alloc: std.mem.Allocator, js: *std.json.Stringify, r: providers.ToolResult) !void {
    try js.beginObject();
    try js.objectField("role");
    try js.write("tool");
    try js.objectField("tool_call_id");
    try hc.writeJsonLossy(alloc, js, r.id);
    try js.objectField("content");
    try hc.writeJsonLossy(alloc, js, r.output);
    try js.endObject();
}

fn writeTools(alloc: std.mem.Allocator, js: *std.json.Stringify, tools: []const providers.Tool, strict_mode: bool) !void {
    try js.beginArray();
    for (tools) |tool| {
        try js.beginObject();
        try js.objectField("type");
        try js.write("function");
        try js.objectField("function");
        try js.beginObject();
        try js.objectField("name");
        try hc.writeJsonLossy(alloc, js, tool.name);
        try js.objectField("description");
        try hc.writeJsonLossy(alloc, js, tool.desc);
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
        // pi's `compat.supportsStrictMode`: the flag travels only when the
        // endpoint supports it, because some reject the unknown field. pz's
        // tool schemas carry no strict flag of their own, so the value is the
        // same one the Responses path writes.
        if (strict_mode) {
            try js.objectField("strict");
            try js.write(false);
        }
        try js.endObject();
        try js.endObject();
    }
    try js.endArray();
}

// ── Chat Completions: stream ──────────────────────────────────────────

pub const ChatStream = hc.SseStream(ChatCfg);

/// A native chat-completions stream a test outside this file can drive: the
/// decoder's own tests build one, and the parity test for
/// `parseToolCallArguments` feeds it a payload and reads the event back.
pub fn testChatStream() ChatStream {
    return hc.testStream(ChatCfg);
}

pub fn testChatParse(stream: *ChatStream, data: []const u8) !?providers.Event {
    return hc.testParse(ChatCfg, stream, data);
}

/// Pi-only response decoder. Events borrow this decoder until deinit.
/// A transport feeds SSE lines, drains next(), then calls finish() at EOF.
/// Input is copied; retained events/scratch live until deinit. On any returned
/// error, tear down this decoder instead of resuming its partially queued tail.
/// Native ChatStream decoding is intentionally independent.
pub const PiDecoder = struct {
    alloc: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    supports_finish_reason: bool,
    terminal: bool = false,
    events: std.ArrayListUnmanaged(providers.Event) = .empty,
    cursor: usize = 0,
    finish_reason: ?[]const u8 = null,
    usage: ?providers.Usage = null,
    tools: std.ArrayListUnmanaged(PiTool) = .empty,
    ids: std.ArrayListUnmanaged(struct { id: []const u8, slot: usize }) = .empty,
    // Logical model-visible blocks are independent of the display event queue.
    blocks: std.ArrayListUnmanaged(Block) = .empty,
    text: std.ArrayListUnmanaged(u8) = .empty,
    thinking: std.ArrayListUnmanaged(u8) = .empty,
    has_text: bool = false,
    has_thinking: bool = false,
    thinking_signature: ?[]const u8 = null,
    details: std.ArrayListUnmanaged(Detail) = .empty,
    detail_owners: std.ArrayListUnmanaged(pj.Parsed) = .empty,
    origin_provider: []const u8 = "",
    origin_model: []const u8 = "",
    terminal_reason: ?providers.StopReason = null,
    terminal_error: ?[]const u8 = null,

    const Block = union(enum) { text, thinking, tool: usize };
    const Detail = struct {
        value: pj.Value,
        // JS ||= / ??= can create own undefined properties. Keep their map
        // positions for later fills, but omit them at JSON.stringify projection.
        undefined_fields: u4 = 0,
    };
    const snapshot_limits: pj.Limits = .{
        // Existing persisted-session byte budget; clone's four wrappers must
        // not reduce the argument parser's independently admitted depth.
        .max_bytes = 256 * 1024 * 1024,
        .max_nodes = 256 * 1024 * 1024,
        .max_depth = 128,
        .max_work_bytes = 1024 * 1024 * 1024,
    };

    const PiTool = struct {
        // Pi uses typeof index === "number" and Map number keys, not u64.
        index: ?f64,
        id: []const u8,
        name: []const u8,
        args: std.ArrayListUnmanaged(u8) = .empty,
        // Sole owner; emitted Values borrow this Parsed until decoder teardown.
        parsed: ?pj.Parsed = null,
        /// pi-ai `argumentsError`, arena-owned; set by `finish`.
        arguments_error: ?[]const u8 = null,
    };

    pub fn init(alloc: std.mem.Allocator, supports_finish_reason: bool) PiDecoder {
        return .{ .alloc = alloc, .arena = std.heap.ArenaAllocator.init(alloc), .supports_finish_reason = supports_finish_reason };
    }

    pub fn deinit(self: *PiDecoder) void {
        for (self.tools.items) |*tool| if (tool.parsed) |*parsed| parsed.deinit();
        for (self.detail_owners.items) |*owner| owner.deinit();
        self.arena.deinit();
    }

    /// Copies origin strings before the transport can release configuration or
    /// request storage. Origin is the actual requested API/provider/model.
    pub fn setOrigin(self: *PiDecoder, provider: []const u8, model: []const u8) !void {
        const ar = self.arena.allocator();
        const copied_provider = try ar.dupe(u8, provider);
        const copied_model = try ar.dupe(u8, model);
        self.origin_provider = copied_provider;
        self.origin_model = copied_model;
    }

    /// Deep-owned coherent snapshot. Call on the reader thread while alive.
    /// effective_stop is used when transport cancellation follows partial data;
    /// it also finalizes replay metadata exactly as Pi's error/abort catch does.
    /// Every nested ToolCall borrows the one returned owner. No source input or
    /// decoder storage is retained, and live Numbers are never stringified away.
    pub fn copyAssistant(self: *PiDecoder, alloc: std.mem.Allocator, effective_stop: ?providers.StopReason) !providers.OwnedPiAssistant {
        var temporary = std.heap.ArenaAllocator.init(alloc);
        defer temporary.deinit();
        const ar = temporary.allocator();
        var parsed_args: std.ArrayListUnmanaged(pj.Parsed) = .empty;
        defer for (parsed_args.items) |*parsed| parsed.deinit();
        const content = try ar.alloc(providers.PiContent, self.blocks.items.len);
        const finalized = self.terminal or effective_stop != null;
        const signature = if (finalized and self.details.items.len != 0)
            try self.detailSignature(ar)
        else
            self.thinking_signature;
        for (self.blocks.items, content) |block, *out| {
            out.* = switch (block) {
                .text => .{ .text = self.text.items },
                .thinking => .{ .thinking = .{ .text = self.thinking.items, .signature = signature } },
                .tool => |slot| tool: {
                    const t = &self.tools.items[slot];
                    var value: pj.Value = undefined;
                    if (t.parsed) |parsed| {
                        value = parsed.value;
                    } else {
                        var parsed = try pj.parseStreamingJson(alloc, t.args.items, .{ .input_encoding = .wtf8 });
                        errdefer parsed.deinit();
                        try parsed_args.append(ar, parsed);
                        value = parsed.value;
                    }
                    break :tool .{ .tool_call = .{ .call = .{
                        .id = t.id,
                        .name = t.name,
                        .args = try pj.stringify(ar, value, snapshot_limits),
                        .pi_args = value,
                        .arguments_error = t.arguments_error,
                    } } };
                },
            };
        }
        const assistant: providers.PiAssistant = .{
            .api = "openai-completions",
            .provider = self.origin_provider,
            .model = self.origin_model,
            .content = content,
            .stop_reason = effective_stop orelse self.terminal_reason orelse if (self.finish_reason) |r| piFinishReason(r) else null,
            .usage = self.usage,
            .error_message = self.terminal_error,
        };
        return assistant.clone(alloc, snapshot_limits);
    }

    fn ensureThinking(self: *PiDecoder, signature: []const u8) !void {
        if (self.has_thinking) return;
        const ar = self.arena.allocator();
        try self.blocks.append(ar, .thinking);
        self.thinking_signature = try ar.dupe(u8, signature);
        self.has_thinking = true;
    }

    pub fn feedLine(self: *PiDecoder, line: []const u8) !void {
        if (self.terminal) return;
        const raw = std.mem.trimEnd(u8, line, "\r");
        if (!std.mem.startsWith(u8, raw, "data:")) return;
        const data = std.mem.trimStart(u8, raw[5..], " ");
        if (std.mem.eql(u8, data, "[DONE]")) return self.finish();
        return self.feedData(data);
    }

    /// Copies all retained data; the input buffer can be reused on return.
    pub fn feedData(self: *PiDecoder, data: []const u8) !void {
        if (self.terminal) return;
        const ar = self.arena.allocator();
        var parsed = pj.parseStrict(self.alloc, data, .{}) catch |err| switch (err) {
            error.UnexpectedEndOfInput => return self.fail("Unexpected end of JSON input"),
            error.Syntax => return self.fail("Invalid JSON in SSE data"),
            // Encoding, resource limits and OOM are fatal, not assistant errors.
            else => return err,
        };
        defer parsed.deinit();
        const root = parsed.value;
        if (root != .object) return;
        const obj = root.object;
        if (obj.get("error")) |e| {
            if (jsonTruthy(e)) return self.fail(try pi_http_error.formatStreamError(ar, e));
        }
        const chunk_usage = obj.get("usage");
        if (chunk_usage) |u| if (u == .object) {
            self.usage = try piUsage(u.object);
        };
        const choices = obj.get("choices") orelse return;
        if (choices != .array or choices.array.len == 0 or choices.array[0] != .object) return;
        const choice = choices.array[0].object;
        if (chunk_usage == null or !jsonTruthy(chunk_usage.?)) {
            if (choice.get("usage")) |u| if (u == .object) {
                self.usage = try piUsage(u.object);
            };
        }
        if (piStrOf(choice, "finish_reason")) |r| {
            if (r.len > 0) self.finish_reason = try ar.dupe(u8, r);
        }
        const delta = choice.get("delta") orelse return;
        if (delta != .object) return;
        // The reasoning of a delta comes before its text. A server that
        // splits `<think>` itself sends the end of the reasoning and the start
        // of the answer in one delta when the closing tag falls inside a chunk;
        // the model wrote the reasoning first. Decoding the text first put the
        // thinking block inside the answer ("Hal" … thinking … "agarad") and
        // stored the text block before the thinking block. Pi decodes text
        // first; pz does not follow it here.
        for ([_][]const u8{ "reasoning_content", "reasoning", "reasoning_text" }) |key| {
            if (piStrOf(delta.object, key)) |t| {
                if (t.len == 0) continue;
                const signature = if (std.mem.eql(u8, self.origin_provider, "opencode-go") and std.mem.eql(u8, key, "reasoning")) "reasoning_content" else key;
                try self.ensureThinking(signature);
                try self.thinking.appendSlice(ar, t);
                try self.events.append(ar, .{ .thinking = try ar.dupe(u8, t) });
                break;
            }
        }
        if (delta.object.get("reasoning_details")) |details| {
            if (details == .array) for (details.array) |detail| {
                if (!validDetail(detail)) continue;
                try self.ensureThinking("");
                try self.appendDetail(detail);
            };
        }
        if (piStrOf(delta.object, "content")) |t| {
            if (t.len > 0) {
                if (!self.has_text) {
                    try self.blocks.append(ar, .text);
                    self.has_text = true;
                }
                try self.text.appendSlice(ar, t);
                try self.events.append(ar, .{ .text = try ar.dupe(u8, t) });
            }
        }
        if (delta.object.get("tool_calls")) |calls| {
            if (calls == .array) for (calls.array) |c| {
                if (c == .object) try self.accumulate(c.object);
            };
        }
    }

    // Pi0.85.1 isOpenAIReasoningDetail/fillMissingCommonReasoningDetailFields.
    // Unknown own fields and insertion order remain intact for replay.
    fn validDetail(value: pj.Value) bool {
        if (value != .object) return false;
        const o = value.object;
        if (o.get("id")) |v| if (v != .null and v != .string) return false;
        if (o.get("format")) |v| if (v != .string) return false;
        if (o.get("index")) |v| if (v != .number) return false;
        const kind = piStrOf(o, "type") orelse return false;
        if (std.mem.eql(u8, kind, "reasoning.summary")) return piStrOf(o, "summary") != null;
        if (std.mem.eql(u8, kind, "reasoning.encrypted")) return piStrOf(o, "data") != null;
        if (!std.mem.eql(u8, kind, "reasoning.text") or piStrOf(o, "text") == null) return false;
        if (o.get("signature")) |v| if (v != .null and v != .string) return false;
        return true;
    }

    fn appendDetail(self: *PiDecoder, value: pj.Value) !void {
        const ar = self.arena.allocator();
        const source = value.object;
        const kind = piStrOf(source, "type").?;
        if (self.details.items.len != 0 and (std.mem.eql(u8, kind, "reasoning.text") or std.mem.eql(u8, kind, "reasoning.summary"))) {
            const last_detail = &self.details.items[self.details.items.len - 1];
            const last = &last_detail.value.object;
            if (std.mem.eql(u8, piStrOf(last.*, "type").?, kind)) {
                const field: []const u8 = if (std.mem.eql(u8, kind, "reasoning.text")) "text" else "summary";
                try last.properties.put(ar, field, .{ .string = try std.mem.concat(ar, u8, &.{ piStrOf(last.*, field).?, piStrOf(source, field).? }) });
                if (std.mem.eql(u8, kind, "reasoning.text")) {
                    if (last.get("signature") == null or !jsonTruthy(last.get("signature").?)) {
                        try self.copyDetailField(last_detail, "signature", source.get("signature"));
                    }
                }
                for ([_][]const u8{ "id", "format", "index" }) |key| {
                    const current = last.get(key);
                    const missing = if (std.mem.eql(u8, key, "format")) current == null or !jsonTruthy(current.?) else current == null or current.? == .null;
                    if (missing) try self.copyDetailField(last_detail, key, source.get(key));
                }
                return;
            }
        }
        var owned = try pj.clone(self.alloc, value, snapshot_limits);
        var transferred = false;
        errdefer if (!transferred) owned.deinit();
        try self.detail_owners.append(ar, owned);
        transferred = true;
        // Ownership transferred to detail_owners even if the following append
        // fails; decoder teardown remains the only cleanup path.
        try self.details.append(ar, .{ .value = owned.value });
    }

    fn detailFieldBit(key: []const u8) u4 {
        if (std.mem.eql(u8, key, "id")) return 1;
        if (std.mem.eql(u8, key, "format")) return 2;
        if (std.mem.eql(u8, key, "index")) return 4;
        if (std.mem.eql(u8, key, "signature")) return 8;
        return 0;
    }

    fn copyDetailField(self: *PiDecoder, target: *Detail, key: []const u8, value: ?pj.Value) !void {
        const ar = self.arena.allocator();
        const bit = detailFieldBit(key);
        std.debug.assert(bit != 0);
        const copied: pj.Value = if (value) |v|
            (if (v == .string) .{ .string = try ar.dupe(u8, v.string) } else v)
        else
            .null; // internal placeholder only; projected out while undefined
        try target.value.object.properties.put(ar, key, copied);
        if (value != null) target.undefined_fields &= ~bit else target.undefined_fields |= bit;
    }

    fn detailSignature(self: *PiDecoder, alloc: std.mem.Allocator) ![]const u8 {
        const details = try alloc.alloc(pj.Value, self.details.items.len);
        for (self.details.items, details) |detail, *out| {
            if (detail.undefined_fields == 0) {
                out.* = detail.value;
                continue;
            }
            var projected: pj.Object = .{ .inherits_proto_setter = detail.value.object.inherits_proto_setter };
            for (detail.value.object.keys(), detail.value.object.values()) |key, child| {
                if (detail.undefined_fields & detailFieldBit(key) != 0) continue;
                try projected.properties.put(alloc, key, child);
            }
            out.* = .{ .object = projected };
        }
        return pj.stringify(alloc, .{ .array = details }, snapshot_limits);
    }

    fn accumulate(self: *PiDecoder, item: pj.Object) !void {
        const ar = self.arena.allocator();
        const index_value = item.get("index");
        const index: ?f64 = if (index_value != null and index_value.? == .number)
            index_value.?.number
        else
            null;
        const id = piStrOf(item, "id") orelse "";
        var slot: ?usize = null;
        if (index) |ix| for (self.tools.items, 0..) |t, n| {
            if (t.index != null and (t.index.? == ix or (std.math.isNan(t.index.?) and std.math.isNan(ix)))) {
                slot = n;
                break;
            }
        };
        if (slot == null and id.len > 0) for (self.ids.items) |entry| {
            if (std.mem.eql(u8, entry.id, id)) {
                slot = entry.slot;
                break;
            }
        };
        if (slot == null) {
            slot = self.tools.items.len;
            try self.tools.append(ar, .{ .index = index, .id = try ar.dupe(u8, id), .name = "" });
            try self.blocks.append(ar, .{ .tool = slot.? });
        }
        const t = &self.tools.items[slot.?];
        if (t.index == null) t.index = index;
        if (id.len > 0) {
            if (t.id.len == 0) t.id = try ar.dupe(u8, id);
            var mapped = false;
            for (self.ids.items) |*entry| {
                if (std.mem.eql(u8, entry.id, id)) {
                    entry.slot = slot.?;
                    mapped = true;
                    break;
                }
            }
            if (!mapped) try self.ids.append(ar, .{ .id = try ar.dupe(u8, id), .slot = slot.? });
        }
        if (item.get("function")) |f| if (f == .object) {
            if (t.name.len == 0) t.name = try ar.dupe(u8, piStrOf(f.object, "name") orelse "");
            if (piStrOf(f.object, "arguments")) |args| {
                // Apply the partial parser's byte cap before retaining fragments.
                if (args.len > 1024 * 1024 -| t.args.items.len) return error.LimitExceeded;
                try t.args.appendSlice(ar, args);
            }
        };
    }

    /// Normal EOF or [DONE]. Later finish reasons overwrite earlier ones, not merge.
    /// Calls follow first-seen content-block order (pi-ai's blocks traversal), not
    /// numeric index sort. For length the loop must hold dispatch and fail them.
    pub fn finish(self: *PiDecoder) !void {
        if (self.terminal) return;
        const ar = self.arena.allocator();
        const reason: providers.StopReason = if (self.finish_reason) |r|
            piFinishReason(r)
        else if (self.supports_finish_reason)
            return self.fail("Stream ended without finish_reason")
        else if (self.tools.items.len != 0)
            .tool
        else
            .done;
        if (reason == .err) return self.fail(try std.fmt.allocPrint(ar, "Provider finish_reason: {s}", .{self.finish_reason.?}));
        for (self.tools.items) |*t| {
            // Outer JSON strings are lossless UTF-16 carriers. Fragments can
            // split a surrogate pair; the partial parser joins them canonically.
            // pi-ai 1.4.0 `Object.assign(block, parseToolCallArguments(block.partialArgs))`:
            // a finished call is strict JSON (after repair) or `{}` + argumentsError.
            const finished = try pj.parseToolCallArguments(self.alloc, t.args.items, .{ .input_encoding = .wtf8 });
            defer if (finished.error_message) |m| self.alloc.free(m);
            t.parsed = finished.parsed;
            if (finished.error_message) |m| t.arguments_error = try ar.dupe(u8, m);
            const value = t.parsed.?.value;
            try self.events.append(ar, .{
                .tool_call = .{
                    .id = t.id,
                    .name = t.name,
                    // Byte consumers get a projection; live consumers retain value.
                    // Escaping can expand a 1 MiB carrier by up to sixfold.
                    .args = try pj.stringify(ar, value, pi_http_error.projection_limits),
                    .pi_args = value,
                    .arguments_error = t.arguments_error,
                },
            });
        }
        try self.events.append(ar, .{ .stop = .{ .reason = reason } });
        if (self.usage) |u| try self.events.append(ar, .{ .usage = u });
        self.terminal_reason = reason;
        self.terminal = true;
    }

    /// Transport failures may use this seam; allocation errors must propagate instead.
    pub fn fail(self: *PiDecoder, text: []const u8) !void {
        if (self.terminal) return;
        const ar = self.arena.allocator();
        const owned_error = try ar.dupe(u8, text);
        self.terminal_error = owned_error;
        self.terminal_reason = .err;
        try self.events.append(ar, .{ .err = owned_error });
        try self.events.append(ar, .{ .stop = .{ .reason = .err } });
        if (self.usage) |u| try self.events.append(ar, .{ .usage = u });
        self.terminal = true;
    }

    pub fn next(self: *PiDecoder) ?providers.Event {
        if (self.cursor == self.events.items.len) return null;
        defer self.cursor += 1;
        return self.events.items[self.cursor];
    }
};

/// pi-ai defaults this capability to true for every provider. Read the merged
/// models.json compat without changing the request writer's public interfaces.
pub fn piSupportsFinishReason(c: models_json.Compat) error{UnknownCompat}!bool {
    const v = c.get("supportsFinishReason") orelse return true;
    return switch (v) {
        .null => true,
        .bool => |b| b,
        else => error.UnknownCompat,
    };
}

const pi_finish_reasons = std.StaticStringMap(providers.StopReason).initComptime(.{
    .{ "stop", .done },
    .{ "end", .done },
    .{ "length", .max_out },
    .{ "function_call", .tool },
    .{ "tool_calls", .tool },
    .{ "content_filter", .err },
    .{ "network_error", .err },
});

/// Pi-only table; the legacy stopReason function and enum ordinals stay unchanged.
pub fn piFinishReason(reason: []const u8) providers.StopReason {
    return pi_finish_reasons.get(reason) orelse .err;
}

fn piStrOf(obj: pj.Object, key: []const u8) ?[]const u8 {
    const value = obj.get(key) orelse return null;
    return if (value == .string) value.string else null;
}

fn jsonTruthy(v: pj.Value) bool {
    return switch (v) {
        .null => false,
        .bool => |b| b,
        .number => |f| f != 0 and !std.math.isNan(f),
        .string => |text| text.len != 0,
        else => true,
    };
}

fn nonNull(value: ?pj.Value) ?pj.Value {
    const v = value orelse return null;
    return if (v == .null) null else v;
}

// Usage events cannot represent arbitrary JS Numbers. Fail closed outside u64;
// keep the shared native helper and its behavior untouched.
fn piUsageToken(value: ?pj.Value) error{InvalidProviderUsage}!u64 {
    const v = value orelse return 0;
    return switch (v) {
        .number => |f| blk: {
            if (!std.math.isFinite(f) or f >= 18446744073709551616.0) return error.InvalidProviderUsage;
            break :blk if (f >= 0) @intFromFloat(f) else 0;
        },
        else => 0,
    };
}

fn piUsage(obj: pj.Object) error{InvalidProviderUsage}!providers.Usage {
    const details = obj.get("prompt_tokens_details");
    const d: ?pj.Object = if (details != null and details.? == .object) details.?.object else null;
    const read = try piUsageToken(nonNull(if (d) |o| o.get("cached_tokens") else null) orelse nonNull(obj.get("prompt_cache_hit_tokens")) orelse obj.get("cached_tokens"));
    const write = try piUsageToken(if (d) |o| o.get("cache_write_tokens") else null);
    const input = (try piUsageToken(obj.get("prompt_tokens"))) -| read -| write;
    const output = try piUsageToken(obj.get("completion_tokens"));
    // Checked sum: an overflowing total (or any counter the session exporter
    // would refuse) is rejected here, before anything can be persisted.
    const total = std.math.add(u64, std.math.add(u64, std.math.add(u64, input, output) catch return error.InvalidProviderUsage, read) catch return error.InvalidProviderUsage, write) catch return error.InvalidProviderUsage;
    const usage: providers.Usage = .{ .in_tok = input, .out_tok = output, .cache_read = read, .cache_write = write, .tot_tok = total };
    if (!providers.Usage.representable(usage)) return error.InvalidProviderUsage;
    return usage;
}

/// Install exactly once, before reading the response. Transport still owns and
/// deinitializes ChatStream. Native streams retain the generic SSE vtable.
pub fn enablePiDecoding(stream: *ChatStream, supports_finish_reason: bool) void {
    std.debug.assert(stream.ext.pi == null);
    stream.ext.pi = PiDecoder.init(stream.alloc, supports_finish_reason);
    stream.ext.native_vt = stream.stream.vt;
    stream.ext.native_aborter_vt = stream.aborter.vt;
    stream.aborter.vt = &providers.Aborter.Bind(ChatStream, piChatAbort).vt;
    stream.stream.vt = &pi_chat_vt;
}

const pi_chat_vt: providers.Stream.Vt = .{
    .next = piChatNext,
    .deinit = piChatDeinit,
    .aborter = piChatAborter,
    .copy_pi_assistant = piChatCopyAssistant,
};

fn piChatCopyAssistant(s: *providers.Stream, alloc: std.mem.Allocator) !?providers.OwnedPiAssistant {
    const stream: *ChatStream = @fieldParentPtr("stream", s);
    const aborted = @atomicLoad(bool, &stream.ext.pi_aborted, .acquire);
    return try stream.ext.pi.?.copyAssistant(alloc, if (aborted) .canceled else null);
}

fn piChatDeinit(s: *providers.Stream) void {
    const stream: *ChatStream = @fieldParentPtr("stream", s);
    stream.ext.native_vt.?.deinit(s);
}

fn piChatAborter(s: *providers.Stream) *providers.Aborter {
    const stream: *ChatStream = @fieldParentPtr("stream", s);
    return &stream.aborter;
}

fn piChatAbort(stream: *ChatStream) void {
    // AbortSlot may call this from another thread while next() is in the reader.
    @atomicStore(bool, &stream.ext.pi_aborted, true, .release);
    stream.ext.native_aborter_vt.?.abort(&stream.aborter);
}

fn piChatNext(s: *providers.Stream) anyerror!?providers.Event {
    const stream: *ChatStream = @fieldParentPtr("stream", s);
    if (@atomicLoad(bool, &stream.ext.pi_aborted, .acquire)) return null;
    // Preserve the existing public HTTP err/stop pair, but finalize its private
    // snapshot too. The HTTP diagnostic already has its exact formatted text.
    if (stream.err_mode) {
        const decoder = &stream.ext.pi.?;
        decoder.terminal = true;
        decoder.terminal_reason = .err;
        decoder.terminal_error = stream.err_text orelse return error.MissingHttpErrorText;
    }
    if (stream.err_mode or stream.pending != null or stream.done) return hc.sseNext(stream);
    // Fatal reader/encoding/resource errors still leave a coherent private
    // terminal snapshot for the loop's error boundary. Do not enqueue display
    // events here: next() propagates the original error and the loop reports it.
    return piChatNextDecoded(stream) catch |err| {
        const decoder = &stream.ext.pi.?;
        decoder.terminal = true;
        decoder.terminal_reason = .err;
        decoder.terminal_error = @errorName(err);
        return err;
    };
}

fn piChatNextDecoded(stream: *ChatStream) anyerror!?providers.Event {
    const decoder = &stream.ext.pi.?;
    while (true) {
        if (@atomicLoad(bool, &stream.ext.pi_aborted, .acquire)) return null;
        if (decoder.next()) |ev| return ev;
        if (decoder.terminal) return null;
        const reader = stream.body_rdr orelse {
            try decoder.finish();
            continue;
        };
        const maybe_line = hc.readSseLine(stream.alloc, reader, stream.max_line_bytes) catch |err| switch (err) {
            error.ReadFailed => {
                if (@atomicLoad(bool, &stream.ext.pi_aborted, .acquire)) return null;
                try decoder.fail("terminated");
                continue;
            },
            error.StreamTooLong, error.OutOfMemory => return err,
        };
        if (maybe_line) |line| {
            defer line.deinit(stream.alloc);
            try decoder.feedLine(line.slice);
        } else {
            try decoder.finish();
        }
    }
}

/// Decodes `data:` chunks of a chat-completions stream. Text and reasoning
/// are emitted as they arrive. Tool-call fragments are collected by index and
/// emitted when the choice reports a finish reason, followed by the stop.
/// Events beyond the first from one chunk go to the stream queue.
const ChatCfg = struct {
    pub const ExtFields = struct {
        tool_calls: std.ArrayListUnmanaged(ToolAcc) = .empty,
        pi: ?PiDecoder = null,
        native_vt: ?*const providers.Stream.Vt = null,
        native_aborter_vt: ?*const providers.Aborter.Vt = null,
        pi_aborted: bool = false,
    };

    pub fn ext_init() ExtFields {
        return .{};
    }

    pub fn ext_deinit(self: *ChatStream, alloc: std.mem.Allocator) void {
        if (self.ext.pi) |*pi| pi.deinit();
        for (self.ext.tool_calls.items) |*t| t.deinit(alloc);
        self.ext.tool_calls.deinit(alloc);
    }

    pub fn ext_reset(self: *ChatStream) void {
        for (self.ext.tool_calls.items) |*t| t.deinit(self.alloc);
        self.ext.tool_calls.clearRetainingCapacity();
    }

    pub fn parseSseData(self: *ChatStream, data: []const u8) anyerror!?providers.Event {
        const ar = self.arena.allocator();
        const root = try std.json.parseFromSliceLeaky(std.json.Value, ar, data, .{});
        const obj = switch (root) {
            .object => |o| o,
            else => return null,
        };

        var out: std.ArrayListUnmanaged(providers.Event) = .empty;

        if (obj.get("error")) |e| {
            if (e == .object) {
                if (strOf(e.object, "message")) |msg| try out.append(ar, .{ .err = msg });
            }
        }
        if (obj.get("usage")) |u| {
            if (u == .object) try out.append(ar, .{ .usage = chatUsage(u.object) });
        }
        if (obj.get("choices")) |ch| {
            if (ch == .array and ch.array.items.len > 0 and ch.array.items[0] == .object) {
                const choice = ch.array.items[0].object;
                if (choice.get("delta")) |d| {
                    if (d == .object) try ChatCfg.chatDelta(self, ar, d.object, &out);
                }
                if (strOf(choice, "finish_reason")) |reason| {
                    for (self.ext.tool_calls.items) |*t| {
                        // pi-ai 1.4.0 `Object.assign(block, parseToolCallArguments(block.partialArgs))`:
                        // a finished call is strict JSON (after repair) or `{}` + argumentsError.
                        var finished = try pj.parseToolCallArguments(self.alloc, t.args.items, .{ .input_encoding = .wtf8 });
                        defer finished.deinit(self.alloc);
                        try out.append(ar, .{ .tool_call = .{
                            .id = try ar.dupe(u8, t.id.items),
                            .name = try ar.dupe(u8, t.name.items),
                            .args = try pj.stringify(ar, finished.parsed.value, pi_http_error.projection_limits),
                            .arguments_error = if (finished.error_message) |m| try ar.dupe(u8, m) else null,
                        } });
                        t.deinit(self.alloc);
                    }
                    self.ext.tool_calls.clearRetainingCapacity();
                    try out.append(ar, .{ .stop = .{ .reason = stopReason(reason) } });
                }
            }
        }

        if (out.items.len == 0) return null;
        for (out.items[1..]) |ev| try self.queue.append(self.alloc, ev);
        return out.items[0];
    }

    fn chatDelta(self: *ChatStream, ar: std.mem.Allocator, delta: std.json.ObjectMap, out: *std.ArrayListUnmanaged(providers.Event)) !void {
        // The reasoning of a delta before its text, as the model wrote them
        // (see `PiDecoder`'s delta handling).
        const thinking = strOf(delta, "reasoning_content") orelse strOf(delta, "reasoning");
        if (thinking) |t| {
            if (t.len > 0) try out.append(ar, .{ .thinking = t });
        }
        if (strOf(delta, "content")) |t| {
            if (t.len > 0) try out.append(ar, .{ .text = t });
        }
        if (delta.get("tool_calls")) |tc| {
            if (tc == .array) {
                for (tc.array.items) |item| {
                    if (item == .object) try ChatCfg.accumulateTool(self, item.object);
                }
            }
        }
    }

    fn accumulateTool(self: *ChatStream, item: std.json.ObjectMap) !void {
        const index = hc.jsonU64(item.get("index"));
        var slot: ?*ToolAcc = null;
        for (self.ext.tool_calls.items) |*t| {
            if (t.index == index) slot = t;
        }
        if (slot == null) {
            try self.ext.tool_calls.append(self.alloc, .{ .index = index });
            slot = &self.ext.tool_calls.items[self.ext.tool_calls.items.len - 1];
        }
        const acc = slot.?;
        if (strOf(item, "id")) |id| {
            if (acc.id.items.len == 0) try acc.id.appendSlice(self.alloc, id);
        }
        if (item.get("function")) |f| {
            if (f == .object) {
                if (strOf(f.object, "name")) |n| {
                    if (acc.name.items.len == 0) try acc.name.appendSlice(self.alloc, n);
                }
                if (strOf(f.object, "arguments")) |a| try acc.args.appendSlice(self.alloc, a);
            }
        }
    }
};

const ToolAcc = struct {
    index: u64,
    id: std.ArrayListUnmanaged(u8) = .empty,
    name: std.ArrayListUnmanaged(u8) = .empty,
    args: std.ArrayListUnmanaged(u8) = .empty,

    fn deinit(self: *ToolAcc, alloc: std.mem.Allocator) void {
        self.id.deinit(alloc);
        self.name.deinit(alloc);
        self.args.deinit(alloc);
    }
};

fn strOf(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

/// A JSON value that is not `.null`, for the `a orelse b orelse c` chain of
/// the usage aliases.
fn jsonNonNull(value: ?std.json.Value) ?std.json.Value {
    const got = value orelse return null;
    return if (got == .null) null else got;
}

/// The usage of a chat-completions chunk, in the counter domain every pz
/// consumer reads (`piUsage`, `loop.contextTokens`, the session exporter, the
/// footer): `in_tok` is the prompt the cache did NOT serve.
///
/// An OpenAI-compatible server reports `prompt_tokens` as the whole prompt,
/// cache hits included, and the hit in `prompt_tokens_details.cached_tokens`;
/// a server that bills cache writes reports `cache_write_tokens` next to it.
/// pi-ai's `parseChunkUsage` subtracts both (`openai-completions.js:1173-1196`:
/// `input = max(0, promptTokens - cacheReadTokens - cacheWriteTokens)`), and so
/// does this. Without it the cached prompt is counted twice - once as input and
/// once as a cache read - so the footer's `↑in` shows the whole prompt, its
/// `CH` hit rate comes out halved, the context gauge (and the compaction
/// trigger that reads it) inflates, and the cost charges cached tokens at the
/// plain input rate on top of the cache-read rate.
///
/// `total_tokens` is the server's own when it sends one; a server that omits it
/// gets pi's sum of the counters instead of a zero total.
fn chatUsage(obj: std.json.ObjectMap) providers.Usage {
    const details: ?std.json.ObjectMap = blk: {
        const d = obj.get("prompt_tokens_details") orelse break :blk null;
        break :blk if (d == .object) d.object else null;
    };
    // pi's aliases: OpenAI's `prompt_tokens_details.cached_tokens`, DeepSeek's
    // `prompt_cache_hit_tokens`, Kimi's top-level `cached_tokens`.
    const read = hc.jsonU64(jsonNonNull(if (details) |d| d.get("cached_tokens") else null) orelse
        jsonNonNull(obj.get("prompt_cache_hit_tokens")) orelse
        obj.get("cached_tokens"));
    const write = hc.jsonU64(if (details) |d| d.get("cache_write_tokens") else null);
    const prompt = hc.jsonU64(obj.get("prompt_tokens"));
    const input = prompt -| read -| write;
    const output = hc.jsonU64(obj.get("completion_tokens"));
    const reported = hc.jsonU64(obj.get("total_tokens"));
    const total = if (reported != 0) reported else input +| output +| read +| write;
    return .{
        .in_tok = input,
        .out_tok = output,
        .tot_tok = total,
        .cache_read = read,
        .cache_write = write,
    };
}

/// finish_reason to the stop reason pi and pz share. Unknown reasons are a
/// normal end of turn rather than an error.
pub fn stopReason(finish: []const u8) providers.StopReason {
    if (std.mem.eql(u8, finish, "tool_calls") or std.mem.eql(u8, finish, "function_call")) return .tool;
    if (std.mem.eql(u8, finish, "length")) return .max_out;
    return .done;
}

// ── Tests ─────────────────────────────────────────────────────────────

const testing = std.testing;
const http_mock = @import("../../test/http_mock.zig");

test "chat body: system, user, assistant tool call, tool result and tools" {
    const user_parts = [_]providers.Part{.{ .text = "hi" }};
    const sys_parts = [_]providers.Part{.{ .text = "sys" }};
    const call_parts = [_]providers.Part{.{ .tool_call = .{ .id = "call_1", .name = "read", .args = "{\"p\":1}" } }};
    const result_parts = [_]providers.Part{.{ .tool_result = .{ .id = "call_1", .output = "ok" } }};
    const msgs = [_]providers.Msg{
        .{ .role = .system, .parts = &sys_parts },
        .{ .role = .user, .parts = &user_parts },
        .{ .role = .assistant, .parts = &call_parts },
        .{ .role = .tool, .parts = &result_parts },
    };
    const tools = [_]providers.Tool{.{ .name = "read", .desc = "Read a file", .schema = "{\"type\":\"object\"}" }};
    const body = try writeChatBody(testing.allocator, .{
        .model = "qwen-test",
        .msgs = &msgs,
        .tools = &tools,
        .opts = .{ .max_out = 64 },
    }, .{ .max_tokens_field = .max_tokens });
    defer testing.allocator.free(body);

    try testing.expectEqualStrings(
        "{\"model\":\"qwen-test\",\"stream\":true,\"stream_options\":{\"include_usage\":true}," ++
            "\"max_tokens\":64,\"messages\":[{\"role\":\"system\",\"content\":\"sys\"}," ++
            "{\"role\":\"user\",\"content\":\"hi\"}," ++
            "{\"role\":\"assistant\",\"content\":null,\"tool_calls\":[{\"id\":\"call_1\",\"type\":\"function\"," ++
            "\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"p\\\":1}\"}}]}," ++
            "{\"role\":\"tool\",\"tool_call_id\":\"call_1\",\"content\":\"ok\"}]," ++
            "\"tools\":[{\"type\":\"function\",\"function\":{\"name\":\"read\",\"description\":\"Read a file\"," ++
            "\"parameters\":{\"type\":\"object\"}}}]}",
        body,
    );
}

test "chat body: the reply-length field follows the endpoint compat" {
    const parts = [_]providers.Part{.{ .text = "x" }};
    const msgs = [_]providers.Msg{.{ .role = .user, .parts = &parts }};
    const body = try writeChatBody(testing.allocator, .{ .model = "m", .msgs = &msgs }, .{
        .max_tokens_field = .max_completion_tokens,
    });
    defer testing.allocator.free(body);
    try testing.expect(std.mem.indexOf(u8, body, "\"max_completion_tokens\":16384") != null);
    try testing.expect(std.mem.indexOf(u8, body, "\"max_tokens\"") == null);
}

test "chat body: the model's sampling default fills in what the request does not set" {
    const parts = [_]providers.Part{.{ .text = "x" }};
    const msgs = [_]providers.Msg{.{ .role = .user, .parts = &parts }};

    const body = try writeChatBody(testing.allocator, .{ .model = "m", .msgs = &msgs }, .{
        .temperature = 0.5,
        .top_p = 0.25,
    });
    defer testing.allocator.free(body);
    try testing.expect(std.mem.indexOf(u8, body, "\"temperature\":0.5") != null);
    try testing.expect(std.mem.indexOf(u8, body, "\"top_p\":0.25") != null);

    // The request's own value wins over the model's default.
    const own = try writeChatBody(testing.allocator, .{
        .model = "m",
        .msgs = &msgs,
        .opts = .{ .temp = 0.25 },
    }, .{ .temperature = 0.5 });
    defer testing.allocator.free(own);
    try testing.expect(std.mem.indexOf(u8, own, "\"temperature\":0.25") != null);
    try testing.expect(std.mem.indexOf(u8, own, "0.5") == null);
}

test "chat body: a model's thinking level map spells the level its way" {
    const parts = [_]providers.Part{.{ .text = "x" }};
    const msgs = [_]providers.Msg{.{ .role = .user, .parts = &parts }};

    // The model names its own vocabulary: "high" is spelled "h" there.
    const spelled = try writeChatBodyWithThinking(testing.allocator, .{
        .model = "m",
        .msgs = &msgs,
        .opts = .{ .thinking = .budget, .thinking_budget = 32768 },
    }, .{}, .{ .thinking_level_map = .{ .high = .{ .value = "h" } } });
    defer testing.allocator.free(spelled);
    try testing.expect(std.mem.indexOf(u8, spelled, "\"reasoning_effort\":\"h\"") != null);

    // A level the model does not support is left out of the request.
    const unsupported = try writeChatBodyWithThinking(testing.allocator, .{
        .model = "m",
        .msgs = &msgs,
        .opts = .{ .thinking = .budget, .thinking_budget = 32768 },
    }, .{}, .{ .thinking_level_map = .{ .high = .unsupported } });
    defer testing.allocator.free(unsupported);
    try testing.expect(std.mem.indexOf(u8, unsupported, "reasoning_effort") == null);

    // A level the map does not name keeps pz's own spelling.
    const other = try writeChatBodyWithThinking(testing.allocator, .{
        .model = "m",
        .msgs = &msgs,
        .opts = .{ .thinking = .budget, .thinking_budget = 32768 },
    }, .{}, .{ .thinking_level_map = .{ .low = .{ .value = "l" } } });
    defer testing.allocator.free(other);
    try testing.expect(std.mem.indexOf(u8, other, "\"reasoning_effort\":\"high\"") != null);
}

test "chat body: the thinking level reaches the request body" {
    // `--model provider/id:high` carries the level in the request options;
    // the custom (chat-completions) path used to drop it, so a reasoning
    // model was called with thinking off.
    const parts = [_]providers.Part{.{ .text = "x" }};
    const msgs = [_]providers.Msg{.{ .role = .user, .parts = &parts }};

    const body = try writeChatBody(testing.allocator, .{
        .model = "m",
        .msgs = &msgs,
        .opts = .{ .thinking = .budget, .thinking_budget = 32768 },
    }, .{});
    defer testing.allocator.free(body);
    try testing.expect(std.mem.indexOf(u8, body, "\"reasoning_effort\":\"high\"") != null);

    // The other levels map to the same vocabulary pz's built-in clients use.
    const low = try writeChatBody(testing.allocator, .{
        .model = "m",
        .msgs = &msgs,
        .opts = .{ .thinking = .budget, .thinking_budget = 2048 },
    }, .{});
    defer testing.allocator.free(low);
    try testing.expect(std.mem.indexOf(u8, low, "\"reasoning_effort\":\"low\"") != null);

    const off = try writeChatBody(testing.allocator, .{
        .model = "m",
        .msgs = &msgs,
        .opts = .{ .thinking = .off },
    }, .{});
    defer testing.allocator.free(off);
    try testing.expect(std.mem.indexOf(u8, off, "reasoning") == null);

    // "adaptive" - the default - means the endpoint picks, so the request
    // shape does not change.
    const adaptive = try writeChatBody(testing.allocator, .{
        .model = "m",
        .msgs = &msgs,
        .opts = .{ .thinking = .adaptive },
    }, .{});
    defer testing.allocator.free(adaptive);
    try testing.expect(std.mem.indexOf(u8, adaptive, "reasoning") == null);
}

test "chat body: the thinking level follows the endpoint's thinking format" {
    const parts = [_]providers.Part{.{ .text = "x" }};
    const msgs = [_]providers.Msg{.{ .role = .user, .parts = &parts }};
    const req: providers.Request = .{
        .model = "m",
        .msgs = &msgs,
        .opts = .{ .thinking = .budget, .thinking_budget = 32768 },
    };

    const openrouter = try writeChatBodyWithThinking(testing.allocator, req, .{}, .{ .format = .openrouter });
    defer testing.allocator.free(openrouter);
    try testing.expect(std.mem.indexOf(u8, openrouter, "\"reasoning\":{\"effort\":\"high\"}") != null);

    const together = try writeChatBodyWithThinking(testing.allocator, req, .{}, .{ .format = .together });
    defer testing.allocator.free(together);
    try testing.expect(std.mem.indexOf(u8, together, "\"reasoning\":{\"enabled\":true}") != null);

    const qwen = try writeChatBodyWithThinking(testing.allocator, req, .{}, .{ .format = .qwen });
    defer testing.allocator.free(qwen);
    try testing.expect(std.mem.indexOf(u8, qwen, "\"enable_thinking\":true") != null);

    const template = try writeChatBodyWithThinking(testing.allocator, req, .{}, .{ .format = .chat_template });
    defer testing.allocator.free(template);
    try testing.expect(std.mem.indexOf(u8, template, "\"chat_template_kwargs\":{\"enable_thinking\":true}") != null);

    const qwen_template = try writeChatBodyWithThinking(testing.allocator, req, .{}, .{ .format = .qwen_chat_template });
    defer testing.allocator.free(qwen_template);
    try testing.expect(std.mem.indexOf(u8, qwen_template, "\"chat_template_kwargs\":{\"enable_thinking\":true,\"preserve_thinking\":true}") != null);
}

test "chat body: an endpoint that takes no reasoning field gets none" {
    // pi's compat.supportsReasoningEffort: false. The level is dropped
    // rather than sent as a field the server would reject.
    const parts = [_]providers.Part{.{ .text = "x" }};
    const msgs = [_]providers.Msg{.{ .role = .user, .parts = &parts }};
    const body = try writeChatBodyWithThinking(testing.allocator, .{
        .model = "m",
        .msgs = &msgs,
        .opts = .{ .thinking = .budget, .thinking_budget = 32768 },
    }, .{}, .{ .send_reasoning = false });
    defer testing.allocator.free(body);
    try testing.expect(std.mem.indexOf(u8, body, "reasoning") == null);
}

test "chat body: a chat template still carries the thinking without a reasoning field" {
    // The chat template is the endpoint's own switch, not a reasoning
    // parameter, so supportsReasoningEffort does not silence it.
    const parts = [_]providers.Part{.{ .text = "x" }};
    const msgs = [_]providers.Msg{.{ .role = .user, .parts = &parts }};
    const body = try writeChatBodyWithThinking(testing.allocator, .{
        .model = "m",
        .msgs = &msgs,
        .opts = .{ .thinking = .budget, .thinking_budget = 32768 },
    }, .{}, .{ .format = .chat_template, .send_reasoning = false });
    defer testing.allocator.free(body);
    try testing.expect(std.mem.indexOf(u8, body, "\"chat_template_kwargs\":{\"enable_thinking\":true}") != null);
}

test "thinking format: pi's names map to the shapes pz sends" {
    try testing.expectEqual(ThinkingFormat.openai, ThinkingFormat.fromName("openai").?);
    try testing.expectEqual(ThinkingFormat.openai, ThinkingFormat.fromName("reasoning_effort").?);
    try testing.expectEqual(ThinkingFormat.openrouter, ThinkingFormat.fromName("openrouter").?);
    try testing.expectEqual(ThinkingFormat.together, ThinkingFormat.fromName("together").?);
    try testing.expectEqual(ThinkingFormat.qwen, ThinkingFormat.fromName("qwen").?);
    try testing.expectEqual(ThinkingFormat.chat_template, ThinkingFormat.fromName("chat-template").?);
    try testing.expectEqual(ThinkingFormat.qwen_chat_template, ThinkingFormat.fromName("qwen-chat-template").?);
    // An unknown name is refused rather than guessed.
    try testing.expect(ThinkingFormat.fromName("nonesuch") == null);
}

test "chat stream: text, then the collected tool call, then the stop, in order" {
    var s = hc.testStream(ChatCfg);
    defer {
        ChatCfg.ext_deinit(&s, testing.allocator);
        s.queue.deinit(testing.allocator);
        s.arena.deinit();
    }

    const e1 = (try hc.testParse(ChatCfg, &s, "{\"choices\":[{\"index\":0,\"delta\":{\"content\":\"Hel\"}}]}")).?;
    try testing.expectEqualStrings("Hel", e1.text);

    try testing.expect((try hc.testParse(ChatCfg, &s, "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_9\",\"type\":\"function\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"pa\"}}]}}]}")) == null);
    try testing.expect((try hc.testParse(ChatCfg, &s, "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"th\\\":\\\"a\\\"}\"}}]}}]}")) == null);

    const e2 = (try hc.testParse(ChatCfg, &s, "{\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"tool_calls\"}]}")).?;
    try testing.expectEqualStrings("call_9", e2.tool_call.id);
    try testing.expectEqualStrings("read", e2.tool_call.name);
    try testing.expectEqualStrings("{\"path\":\"a\"}", e2.tool_call.args);
    try testing.expectEqual(@as(usize, 1), s.queue.items.len);
    try testing.expectEqual(providers.StopReason.tool, s.queue.items[0].stop.reason);

    const e3 = (try hc.testParse(ChatCfg, &s, "{\"choices\":[],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":4,\"total_tokens\":14}}")).?;
    try testing.expectEqual(@as(u64, 10), e3.usage.in_tok);
    try testing.expectEqual(@as(u64, 4), e3.usage.out_tok);
}

// pi-ai parses the streamed partial JSON, so a call without arguments is `{}`.
test "chat stream: a tool call without arguments reports an empty object" {
    var s = hc.testStream(ChatCfg);
    defer {
        ChatCfg.ext_deinit(&s, testing.allocator);
        s.queue.deinit(testing.allocator);
        s.arena.deinit();
    }
    try testing.expect((try hc.testParse(ChatCfg, &s, "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"type\":\"function\",\"function\":{\"name\":\"todo_read\",\"arguments\":\"\"}}]}}]}")) == null);
    const ev = (try hc.testParse(ChatCfg, &s, "{\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"tool_calls\"}]}")).?;
    try testing.expectEqualStrings("call_1", ev.tool_call.id);
    try testing.expectEqualStrings("{}", ev.tool_call.args);
}

test "chat stream: a provider error chunk is an err event" {
    var s = hc.testStream(ChatCfg);
    defer {
        ChatCfg.ext_deinit(&s, testing.allocator);
        s.queue.deinit(testing.allocator);
        s.arena.deinit();
    }
    const ev = (try hc.testParse(ChatCfg, &s, "{\"error\":{\"message\":\"model not found\"}}")).?;
    try testing.expectEqualStrings("model not found", ev.err);
}

test "stopReason maps finish reasons" {
    try testing.expectEqual(providers.StopReason.tool, stopReason("tool_calls"));
    try testing.expectEqual(providers.StopReason.max_out, stopReason("length"));
    try testing.expectEqual(providers.StopReason.done, stopReason("stop"));
}

// Loopback mock server: accepts one connection, records the request bytes
// and answers with a canned reply. The thread is joined by the test.
const MockServer = struct {
    server: std.Io.net.Server,
    reply: []const u8,
    req: [16 * 1024]u8 = undefined,
    req_len: usize = 0,

    fn init(reply: []const u8) !MockServer {
        const addr = try iog.net.parseIp("127.0.0.1", 0);
        const server = try addr.listen(iog.get(), .{ .reuse_address = true });
        return .{ .server = server, .reply = reply };
    }

    fn deinit(self: *MockServer) void {
        self.server.deinit(iog.get());
    }

    fn port(self: *const MockServer) u16 {
        return self.server.socket.address.getPort();
    }

    fn request(self: *const MockServer) []const u8 {
        return self.req[0..self.req_len];
    }

    fn serve(self: *MockServer) void {
        var conn = self.server.accept(iog.get()) catch return;
        defer conn.socket.close(iog.get());
        const fd = conn.socket.handle;

        var body_end: usize = std.math.maxInt(usize);
        while (self.req_len < self.req.len) {
            // Bounded read: the mock server must not block forever on a
            // half-sent request, so the wait is capped like the real one.
            const n = oauth_cb.sockRead(fd, self.req[self.req_len..], 30_000) catch return;
            if (n == 0) break;
            self.req_len += n;
            if (body_end == std.math.maxInt(usize)) {
                if (std.mem.indexOf(u8, self.req[0..self.req_len], "\r\n\r\n")) |head_end| {
                    body_end = head_end + 4 + contentLength(self.req[0..head_end]);
                }
            }
            if (self.req_len >= body_end) break;
        }

        var off: usize = 0;
        while (off < self.reply.len) {
            off += oauth_cb.sockWrite(fd, self.reply[off..]) catch return;
        }

        // Half-close the send side. The reply has no content-length, so the
        // client reads the body until the end of the stream and needs the
        // FIN that the shutdown sends. Closing the socket straight after a
        // shutdown is an abortive close on windows: the client then sees a
        // reset (LOCAL_DISCONNECT) instead of the reply.
        conn.shutdown(iog.get(), .send) catch {};

        // Wait for the client to close its side before the socket goes. The
        // reply says `Connection: close`, so the client closes as soon as it
        // has read the body, and the socket can then be closed with nothing
        // pending. The wait is bounded so a client that never closes cannot
        // hang the test.
        var drain_buf: [256]u8 = undefined;
        _ = oauth_cb.sockRead(fd, &drain_buf, 5_000) catch return;
    }
};

/// Case-insensitive substring search. This Zig's std.ascii has no such helper.
fn indexOfNoCase(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0) return 0;
    if (needle.len > haystack.len) return null;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        var same = true;
        for (haystack[i .. i + needle.len], needle) |x, y| {
            if (std.ascii.toLower(x) != std.ascii.toLower(y)) {
                same = false;
                break;
            }
        }
        if (same) return i;
    }
    return null;
}

fn contentLength(headers: []const u8) usize {
    const key = "content-length:";
    const at = indexOfNoCase(headers, key) orelse return 0;
    const rest = headers[at + key.len ..];
    const line = rest[0 .. std.mem.indexOfScalar(u8, rest, '\r') orelse rest.len];
    return std.fmt.parseInt(usize, std.mem.trim(u8, line, " \t"), 10) catch 0;
}

/// Drain a provider stream: text deltas are concatenated, the stop reason is
/// returned. Every event is consumed before the next call, as the stream
/// contract requires.
fn drain(alloc: std.mem.Allocator, p: *providers.Provider, req: providers.Request) !struct { text: []u8, stop: ?providers.StopReason } {
    const stream = try p.start(req);
    defer stream.deinit();
    var text: std.ArrayListUnmanaged(u8) = .empty;
    errdefer text.deinit(alloc);
    var stop: ?providers.StopReason = null;
    while (try stream.next()) |ev| switch (ev) {
        .text => |t| try text.appendSlice(alloc, t),
        .stop => |s| {
            stop = s.reason;
        },
        .err => |msg| {
            std.debug.print("provider error: {s}\n", .{msg});
            return error.ProviderError;
        },
        else => {},
    };
    return .{ .text = try text.toOwnedSlice(alloc), .stop = stop };
}

const chat_reply =
    "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n" ++
    "data: {\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"hi\"}}]}\n\n" ++
    "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
    "data: [DONE]\n\n";

const responses_reply =
    "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n" ++
    "data: {\"type\":\"response.output_text.delta\",\"delta\":\"hey\"}\n\n" ++
    "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"usage\":{\"input_tokens\":3,\"output_tokens\":1,\"total_tokens\":4}}}\n\n";

test "chat-completions over loopback: POST baseUrl + /chat/completions with bearer and declared headers" {
    var mock = try MockServer.init(chat_reply);
    defer mock.deinit();
    var base_buf: [64]u8 = undefined;
    const base = try std.fmt.bufPrint(&base_buf, "http://127.0.0.1:{d}/v1", .{mock.port()});

    var client = try Client.init(testing.allocator, .{
        .dialect = .chat_completions,
        .base_url = base,
        .api_key = "sk-test-123",
        .headers = &.{.{ .name = "x-tenant", .value = "acme" }},
    });
    defer client.deinit();

    const thread = try std.Thread.spawn(.{}, MockServer.serve, .{&mock});
    const msgs = [_]providers.Msg{.{ .role = .user, .parts = &.{.{ .text = "ping" }} }};
    const got = try drain(testing.allocator, &client.provider, .{ .model = "qwen-test", .msgs = &msgs });
    thread.join();
    defer testing.allocator.free(got.text);

    const raw = mock.request();
    try testing.expect(std.mem.indexOf(u8, raw, "POST /v1/chat/completions HTTP/1.1\r\n") != null);
    try testing.expect(indexOfNoCase(raw, "authorization: Bearer sk-test-123\r\n") != null);
    try testing.expect(indexOfNoCase(raw, "x-tenant: acme\r\n") != null);
    // No Pi identity on this client, so pz sets no `User-Agent` of its own and
    // the request keeps the one the std client adds. That is the shape Pi's
    // bare `fetch` has: it sets none, and Node's undici fills in its own
    // (`node`, measured on v20.19.2). One header either way — never two, never
    // none.
    const uas = try http_mock.headerValues(testing.allocator, raw, "user-agent");
    defer testing.allocator.free(uas);
    try testing.expectEqual(@as(usize, 1), uas.len);
    try testing.expect(std.mem.startsWith(u8, uas[0], "zig/"));
    try testing.expect(std.mem.indexOf(u8, raw, "\"model\":\"qwen-test\"") != null);
    try testing.expectEqualStrings("hi", got.text);
    try testing.expectEqual(providers.StopReason.done, got.stop.?);
}

test "responses over loopback: POST baseUrl + /responses with bearer" {
    var mock = try MockServer.init(responses_reply);
    defer mock.deinit();
    var base_buf: [64]u8 = undefined;
    const base = try std.fmt.bufPrint(&base_buf, "http://127.0.0.1:{d}/v1", .{mock.port()});

    var client = try Client.init(testing.allocator, .{
        .dialect = .responses,
        .base_url = base,
        .api_key = "sk-resp-7",
    });
    defer client.deinit();

    const thread = try std.Thread.spawn(.{}, MockServer.serve, .{&mock});
    const msgs = [_]providers.Msg{.{ .role = .user, .parts = &.{.{ .text = "ping" }} }};
    const got = try drain(testing.allocator, &client.provider, .{ .model = "gpt-test", .msgs = &msgs });
    thread.join();
    defer testing.allocator.free(got.text);

    const raw = mock.request();
    try testing.expect(std.mem.indexOf(u8, raw, "POST /v1/responses HTTP/1.1\r\n") != null);
    try testing.expect(indexOfNoCase(raw, "authorization: Bearer sk-resp-7\r\n") != null);
    try testing.expectEqualStrings("hey", got.text);
}

test "PI140-P58-stream-observer: the observer sees every raw provider event with the model, and a failing one cannot break the stream" {
    // What the observer saw: every raw event, in wire order, and the model.
    const Rec = struct {
        calls: usize = 0,
        raws: [8][160]u8 = undefined,
        raw_lens: [8]usize = @splat(0),
        model: [32]u8 = undefined,
        model_len: usize = 0,
        // Fail from this call on (`0`: every call), the way a telemetry
        // exporter with a broken socket does.
        fail_from: ?usize = null,

        fn observe(ctx: ?*anyopaque, ev: providers.ProviderStreamEvent) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
            const i = self.calls - 1;
            if (i < self.raws.len) {
                self.raw_lens[i] = @min(ev.raw.len, self.raws[i].len);
                @memcpy(self.raws[i][0..self.raw_lens[i]], ev.raw[0..self.raw_lens[i]]);
            }
            self.model_len = @min(ev.model.len, self.model.len);
            @memcpy(self.model[0..self.model_len], ev.model[0..self.model_len]);
            // Record first, then fail: a failing observer still saw the event.
            if (self.fail_from) |n| if (self.calls > n) return error.ObserverFailed;
        }

        fn raw(self: *const @This(), i: usize) []const u8 {
            return self.raws[i][0..self.raw_lens[i]];
        }
    };

    // The same reply twice: once with an observer that keeps what it sees, once
    // with one that fails on every event. Both turns must deliver the reply.
    for ([_]?usize{ null, 0 }) |fail_from| {
        var rec: Rec = .{ .fail_from = fail_from };
        var mock = try MockServer.init(chat_reply);
        defer mock.deinit();
        var base_buf: [64]u8 = undefined;
        const base = try std.fmt.bufPrint(&base_buf, "http://127.0.0.1:{d}/v1", .{mock.port()});
        var client = try Client.init(testing.allocator, .{
            .dialect = .chat_completions,
            .base_url = base,
            .api_key = "sk-test-123",
        });
        defer client.deinit();

        const thread = try std.Thread.spawn(.{}, MockServer.serve, .{&mock});
        const msgs = [_]providers.Msg{.{ .role = .user, .parts = &.{.{ .text = "ping" }} }};
        const got = try drain(testing.allocator, &client.provider, .{
            .model = "gpt-observer",
            .msgs = &msgs,
            .opts = .{ .on_provider_stream_event = .{ .ctx = &rec, .call = Rec.observe } },
        });
        thread.join();
        defer testing.allocator.free(got.text);

        // The turn is the stream's, not the observer's: a failing observer
        // cannot end it, drop a delta or lose the stop.
        try testing.expectEqualStrings("hi", got.text);
        try testing.expectEqual(providers.StopReason.done, got.stop.?);

        // One call per raw provider event the wire sent, in order, each with
        // the model the request named. `[DONE]` is SSE's own sentinel, not a
        // provider event, so it is not one of them.
        try testing.expectEqual(@as(usize, 2), rec.calls);
        try testing.expectEqualStrings("gpt-observer", rec.model[0..rec.model_len]);
        try testing.expectEqualStrings(
            "{\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"hi\"}}]}",
            rec.raw(0),
        );
        try testing.expectEqualStrings(
            "{\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}",
            rec.raw(1),
        );
    }
}

test "no key configured: no authorization header is sent" {
    var mock = try MockServer.init(chat_reply);
    defer mock.deinit();
    var base_buf: [64]u8 = undefined;
    const base = try std.fmt.bufPrint(&base_buf, "http://127.0.0.1:{d}", .{mock.port()});

    var client = try Client.init(testing.allocator, .{ .dialect = .chat_completions, .base_url = base });
    defer client.deinit();

    const thread = try std.Thread.spawn(.{}, MockServer.serve, .{&mock});
    const msgs = [_]providers.Msg{.{ .role = .user, .parts = &.{.{ .text = "ping" }} }};
    const got = try drain(testing.allocator, &client.provider, .{ .model = "local", .msgs = &msgs });
    thread.join();
    defer testing.allocator.free(got.text);

    const raw = mock.request();
    try testing.expect(std.mem.indexOf(u8, raw, "POST /chat/completions HTTP/1.1\r\n") != null);
    try testing.expect(indexOfNoCase(raw, "authorization:") == null);
}

test "CA2 chat-completions over loopback in a Pi profile run: the HTTP body is the one pi-ai writes" {
    var mock = try MockServer.init(chat_reply);
    defer mock.deinit();
    var base_buf: [64]u8 = undefined;
    const base = try std.fmt.bufPrint(&base_buf, "http://127.0.0.1:{d}/v1", .{mock.port()});

    var client = try Client.init(testing.allocator, .{
        .dialect = .chat_completions,
        .base_url = base,
        .api_key = "sk-pi-1",
        // pz's own reading of the endpoint would send `max_tokens`; a Pi profile run must not.
        .max_tokens_field = .max_tokens,
        .pi = .{ .id = "qwen-test", .provider = "acme", .base_url = base, .context_window = 32000, .max_tokens = 4096 },
    });
    defer client.deinit();

    const thread = try std.Thread.spawn(.{}, MockServer.serve, .{&mock});
    const msgs = [_]providers.Msg{
        .{ .role = .system, .parts = &.{.{ .text = "SYS" }} },
        .{ .role = .user, .parts = &.{.{ .text = "ping" }} },
    };
    const got = try drain(testing.allocator, &client.provider, .{ .model = "qwen-test", .msgs = &msgs });
    thread.join();
    defer testing.allocator.free(got.text);

    const raw = mock.request();
    const head_end = std.mem.indexOf(u8, raw, "\r\n\r\n") orelse return error.TestUnexpectedResult;
    try (@import("ohsnap"){}).snap(@src(),
        \\[]const u8
        \\  "{"model":"qwen-test","messages":[{"role":"system","content":"SYS"},{"role":"user","content":[{"type":"text","text":"ping"}]}],"stream":true,"stream_options":{"include_usage":true},"store":false,"max_completion_tokens":4096}"
    ).expectEqual(raw[head_end + 4 ..]);
    // pi-ai 1.4.0 `formatUserAgent` "detailed": `pi/1.4.0 (<platform>; <runtime>; <arch>)`.
    // `getIdentityHeaders` (`identity.js:98`) builds one `User-Agent`, and Pi's
    // `fetch` adds no second one, so exactly one is on the wire: the std
    // client's own `zig/<version> (std.http)` must not ride along beside it.
    const uas = try http_mock.headerValues(testing.allocator, raw[0..head_end], "user-agent");
    defer testing.allocator.free(uas);
    try testing.expectEqual(@as(usize, 1), uas.len);
    try testing.expect(std.mem.startsWith(u8, uas[0], "pi/1.4.0 ("));
    try testing.expect(std.mem.endsWith(u8, uas[0], ")"));
    try testing.expectEqualStrings("hi", got.text);
}

test "a malformed baseUrl fails at init, before any request" {
    try testing.expectError(error.InvalidEndpoint, Client.init(testing.allocator, .{
        .dialect = .chat_completions,
        .base_url = "ftp://example.test/v1",
    }));
}

fn initWithThinkingMap(alloc: std.mem.Allocator) !void {
    // Force an arena growth after the separately allocated HTTP client.
    const level: [16384]u8 = @splat('x');
    var client = try Client.init(alloc, .{
        .dialect = .chat_completions,
        .base_url = "http://127.0.0.1:1/v1",
        .api_key = "fixture-token",
        .headers = &.{.{ .name = "x-fixture", .value = "fixture-identity" }},
        .thinking_level_map = .{ .high = .{ .value = &level } },
        .temperature = 0.25,
        .top_p = 0.75,
    });
    defer client.deinit();
    try testing.expectEqualStrings(&level, client.thinking.thinking_level_map.?.wire("high").?);
    try testing.expectEqualStrings("fixture-token", client.endpoint.api_key.?);
    try testing.expectEqualStrings("fixture-identity", client.endpoint.headers[0].value);
    try testing.expectEqual(@as(?f32, 0.25), client.endpoint.compat.temperature);
    try testing.expectEqual(@as(?f32, 0.75), client.endpoint.compat.top_p);
}

test "MT01 init with a thinking map releases partial ownership on allocation failure" {
    try testing.checkAllAllocationFailures(testing.allocator, initWithThinkingMap, .{});
}

// The second accepted request must be the explicit probe. If the real client
// follows Location, its redirected request occupies this slot instead.
const RedirectMock = struct {
    first: MockServer,
    second: MockServer,

    fn serve(self: *RedirectMock) void {
        self.first.serve();
        self.second.serve();
    }
};

test "MT01 redirect rejection never forwards bearer or identity headers" {
    var first = try MockServer.init("");
    defer first.deinit();
    var reply_buf: [256]u8 = undefined;
    first.reply = try std.fmt.bufPrint(
        &reply_buf,
        "HTTP/1.1 307 Temporary Redirect\r\nLocation: http://127.0.0.1:{d}/redirected\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
        .{first.port()},
    );
    var mock: RedirectMock = .{
        .first = first,
        .second = .{ .server = first.server, .reply = chat_reply },
    };
    var base_buf: [64]u8 = undefined;
    const base = try std.fmt.bufPrint(&base_buf, "http://127.0.0.1:{d}/v1", .{first.port()});
    const cfg: Config = .{
        .dialect = .chat_completions,
        .base_url = base,
        .api_key = "redirect-fixture-token",
        .reject_redirects = true,
        .headers = &.{.{ .name = "x-hub-identity", .value = "fixture-identity" }},
    };
    var client = try Client.init(testing.allocator, cfg);
    defer client.deinit();
    const thread = try std.Thread.spawn(.{}, RedirectMock.serve, .{&mock});
    const msgs = [_]providers.Msg{.{ .role = .user, .parts = &.{.{ .text = "ping" }} }};
    const result = client.provider.start(.{ .model = "fixture", .msgs = &msgs });
    if (result) |stream| stream.deinit() else |_| {}

    const addr = try iog.net.parseIp("127.0.0.1", first.port());
    const probe = try addr.connect(iog.get(), .{ .mode = .stream });
    defer probe.close(iog.get());
    const probe_request = "GET /explicit-probe HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n";
    _ = try oauth_cb.sockWrite(probe.socket.handle, probe_request);
    try probe.shutdown(iog.get(), .send);
    var probe_buf: [1024]u8 = undefined;
    while (try oauth_cb.sockRead(probe.socket.handle, &probe_buf, 5_000) != 0) {}
    thread.join();

    try testing.expect(indexOfNoCase(mock.first.request(), "authorization: Bearer redirect-fixture-token\r\n") != null);
    try testing.expect(indexOfNoCase(mock.first.request(), "x-hub-identity: fixture-identity\r\n") != null);
    try testing.expectEqualStrings(probe_request, mock.second.request());
    try testing.expect(indexOfNoCase(mock.second.request(), "authorization:") == null);
    try testing.expect(indexOfNoCase(mock.second.request(), "x-hub-identity:") == null);
    try testing.expectError(error.TooManyHttpRedirects, result);
}

test "chat body: a picture rides as an image_url part with a data uri" {
    // pi sends a picture to a chat-completions endpoint as an `image_url`
    // part whose url is a data URI, and the content of the turn becomes an
    // array of parts.
    const parts = [_]providers.Part{
        .{ .text = "what is this?" },
        .{ .image = .{ .mime_type = "image/png", .data = "AAEC" } },
    };
    const msgs = [_]providers.Msg{.{ .role = .user, .parts = &parts }};

    const body = try writeChatBody(testing.allocator, .{ .model = "m", .msgs = &msgs }, .{});
    defer testing.allocator.free(body);

    try testing.expect(std.mem.indexOf(u8, body, "\"content\":[{\"type\":\"text\",\"text\":\"what is this?\"}," ++
        "{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:image/png;base64,AAEC\"}}]") != null);
    // The data URI is one string, so the body is still one JSON document.
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, body, .{});
    defer parsed.deinit();
}

test "chat body: a picture with no bytes is refused" {
    // Fail closed: a model must never be told it saw a picture that was
    // never encoded.
    const parts = [_]providers.Part{
        .{ .image = .{ .mime_type = "image/png", .data = "" } },
    };
    const msgs = [_]providers.Msg{.{ .role = .user, .parts = &parts }};

    try testing.expectError(error.InvalidImagePart, writeChatBody(testing.allocator, .{
        .model = "m",
        .msgs = &msgs,
    }, .{}));
}
