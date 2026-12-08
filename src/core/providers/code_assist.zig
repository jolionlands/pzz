//! Google Cloud Code Assist clients: `google-gemini-cli` (P08) and
//! `google-antigravity` (P07).
//!
//! The Gemini half of the request body and stream is pi-ai's Google
//! Generative AI writer, which pz ports in `google.zig`. This module adds the
//! Cloud Code Assist envelope around it:
//!
//!   * `POST {host}/v1internal:streamGenerateContent?alt=sse`, with the
//!     `GenerateContentRequest` wrapped as `{model, project, request}`;
//!   * `POST {host}/v1internal:loadCodeAssist` and
//!     `/v1internal:onboardUser` for the Cloud project;
//!   * `{response: GenerateContentResponse}` SSE frames unwrapped;
//!   * `Authorization: Bearer <access>` and the provider's own product
//!     headers, not the direct Gemini API's `x-goog-api-key`.
//!
//! The endpoint list and metadata values live in `code_assist_defs.zig` so the
//! OAuth flow, the login selector and the wire client agree.
const std = @import("std");
const iog = @import("iog");
const providers = @import("api.zig");
const auth_mod = @import("auth.zig");
const hc = @import("http_client.zig");
const google = @import("google.zig");
const defs = @import("code_assist_defs.zig");
const core_tls = @import("../tls.zig");
const envz = @import("../../env.zig");

pub const Kind = defs.Kind;
pub const Model = defs.Model;

/// The provider id pi stores the credential under.
pub fn providerId(kind: Kind) []const u8 {
    return defs.id(kind);
}

/// The auth provider tag the retry loop and the login flow use.
pub fn authProvider(kind: Kind) auth_mod.Provider {
    return switch (kind) {
        .gemini_cli => .google_gemini_cli,
        .antigravity => .google_antigravity,
    };
}

// ── Request envelope ────────────────────────────────────────────────────

/// `{model, project, request}` plus Antigravity's `requestId`.
///
/// Gemini CLI's Code Assist request is the SDK's `GenerateContentRequest`
/// under `request`, with the selected model and the Cloud project beside it.
/// The wrapper is what distinguishes the Code Assist transport from the
/// direct `generativelanguage.googleapis.com` endpoint.
pub fn buildWrappedBody(
    alloc: std.mem.Allocator,
    kind: Kind,
    model: []const u8,
    project: []const u8,
    request_id: ?[]const u8,
    inner: []const u8,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    var js: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
    try js.beginObject();
    try js.objectField("model");
    try hc.writeJsonLossy(alloc, &js, model);
    try js.objectField("project");
    try hc.writeJsonLossy(alloc, &js, project);
    if (kind == .antigravity) {
        if (request_id) |id| {
            try js.objectField("requestId");
            try hc.writeJsonLossy(alloc, &js, id);
        }
    }
    try js.objectField("request");
    try js.beginWriteRaw();
    try js.writer.writeAll(inner);
    js.endWriteRaw();
    try js.endObject();
    return out.toOwnedSlice() catch return error.OutOfMemory;
}

/// The metadata every discovery/onboarding request carries.
fn writeMetadata(js: *std.json.Stringify, kind: Kind, project: []const u8) !void {
    try js.objectField("metadata");
    try js.beginObject();
    try js.objectField("ideType");
    try js.write(defs.ide_type);
    try js.objectField("platform");
    try js.write(defs.platform);
    try js.objectField("pluginType");
    try js.write(defs.pluginType(kind));
    if (project.len > 0) {
        try js.objectField("duetProject");
        try js.write(project);
    }
    try js.endObject();
}

/// `LoadCodeAssistRequest`: the Cloud project the profile stored (empty when
/// unknown) and the metadata that identifies the client.
pub fn buildLoadCodeAssistBody(alloc: std.mem.Allocator, kind: Kind, project: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    var js: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
    try js.beginObject();
    try js.objectField("cloudaicompanionProject");
    try js.write(project);
    try writeMetadata(&js, kind, project);
    try js.endObject();
    return out.toOwnedSlice() catch return error.OutOfMemory;
}

/// `OnboardUserRequest`: the tier `loadCodeAssist` chose (or the default free
/// tier) and the same metadata.
pub fn buildOnboardUserBody(
    alloc: std.mem.Allocator,
    kind: Kind,
    project: []const u8,
    tier_id: []const u8,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    var js: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
    try js.beginObject();
    try js.objectField("tierId");
    try js.write(tier_id);
    try js.objectField("cloudaicompanionProject");
    try js.write(project);
    try writeMetadata(&js, kind, project);
    try js.endObject();
    return out.toOwnedSlice() catch return error.OutOfMemory;
}

// ── Project discovery ──────────────────────────────────────────────────

pub const Discovery = struct {
    project: []u8,
    tier_id: []u8,
};

/// The project a `cloudaicompanionProject` field names, whether the API sent
/// a string or an `{id: ...}` object.
fn projectFrom(value: std.json.Value) ?[]const u8 {
    return switch (value) {
        .string => |s| if (s.len > 0) s else null,
        .object => |o| blk: {
            const id = o.get("id") orelse break :blk null;
            break :blk switch (id) {
                .string => |s| if (s.len > 0) s else null,
                else => null,
            };
        },
        else => null,
    };
}

/// The tier the discovery response chose: `currentTier.id`, else the first
/// `allowedTiers[].id`, else the free tier.
fn tierFrom(root: std.json.Value) []const u8 {
    if (root != .object) return defs.default_tier_id;
    const obj = root.object;
    if (obj.get("currentTier")) |current| {
        if (current == .object) {
            if (current.object.get("id")) |id| {
                if (id == .string and id.string.len > 0) return id.string;
            }
        }
    }
    if (obj.get("allowedTiers")) |allowed| {
        if (allowed == .array) {
            for (allowed.array.items) |entry| {
                if (entry == .object) {
                    if (entry.object.get("id")) |id| {
                        if (id == .string and id.string.len > 0) return id.string;
                    }
                } else if (entry == .string and entry.string.len > 0) {
                    return entry.string;
                }
            }
        }
    }
    return defs.default_tier_id;
}

fn projectFromBody(ar: std.mem.Allocator, body: []const u8) ?[]const u8 {
    var parsed = std.json.parseFromSliceLeaky(std.json.Value, ar, body, .{}) catch return null;
    if (parsed != .object) return null;
    const value = parsed.object.get("cloudaicompanionProject") orelse return null;
    return projectFrom(value);
}

// ── Stream config ──────────────────────────────────────────────────────

pub const Stream = hc.SseStream(Cfg);

pub const Cfg = struct {
    pub const ExtFields = struct {
        call_seq: u32 = 0,
        saw_call: bool = false,
    };

    pub fn ext_init() ExtFields {
        return .{};
    }

    pub fn ext_deinit(_: *Stream, _: std.mem.Allocator) void {}

    pub fn ext_reset(self: *Stream) void {
        self.ext.call_seq = 0;
        self.ext.saw_call = false;
    }

    pub fn parseSseData(self: *Stream, data: []const u8) anyerror!?providers.Event {
        const ar = self.arena.allocator();
        var root = std.json.parseFromSliceLeaky(std.json.Value, ar, data, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        }) catch return null;
        // Cloud Code Assist wraps every GenerateContentResponse:
        // `{"response":{"candidates":...}}`.
        if (root == .object) {
            if (root.object.get("response")) |inner| {
                if (inner == .object) root = inner;
            }
        }
        return google.parseSseDataValue(self, root);
    }
};

// ── HTTP ────────────────────────────────────────────────────────────────

const PostResult = struct {
    status: u16,
    body: []u8,
};

/// Read a whole response body, bounded like the OAuth client's.
fn readBody(alloc: std.mem.Allocator, resp: *std.http.Client.Response) ![]u8 {
    var transfer_buf: [16384]u8 = undefined;
    var decomp: std.http.Decompress = undefined;
    var decomp_buf: [std.compress.flate.max_window_len]u8 = undefined;
    const rdr = resp.readerDecompressing(&transfer_buf, &decomp, &decomp_buf);
    return rdr.allocRemaining(alloc, .limited(256 * 1024)) catch |err| switch (err) {
        error.StreamTooLong => error.ProviderBodyTooLarge,
        else => err,
    };
}

/// Send one JSON POST to the Cloud Code host and return its status and body.
fn postJson(
    alloc: std.mem.Allocator,
    http: *std.http.Client,
    base: hc.BaseUrl,
    path: []const u8,
    body: []const u8,
    headers: []const std.http.Header,
) !PostResult {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const ar = arena.allocator();

    const uri = std.Uri{
        .scheme = base.scheme,
        .host = .{ .raw = base.host },
        .port = base.port,
        .path = .{ .raw = try base.path(ar, path) },
    };

    var send_buf: [1024]u8 = undefined;
    var req = try http.request(.POST, uri, .{
        .extra_headers = headers,
        .keep_alive = false,
        // The list carries the product's own `User-Agent` (`defs.userAgent`:
        // `GeminiCLI/…`, `Antigravity/…`), which Pi sends alone. Without the
        // `.omit` the std client writes `zig/<version> (std.http)` beside it,
        // and the provider sees two.
        .headers = .{
            .accept_encoding = .omit,
            .user_agent = if (hc.hasUserAgent(headers)) .omit else .default,
        },
    });
    defer req.deinit();
    req.transfer_encoding = .{ .content_length = body.len };
    var bw = try req.sendBodyUnflushed(&send_buf);
    try bw.writer.writeAll(body);
    try bw.end();
    try req.connection.?.flush();

    var redir_buf: [0]u8 = .{};
    var resp = try req.receiveHead(&redir_buf);
    const status: u16 = @intFromEnum(resp.head.status);
    const out = try readBody(alloc, &resp);
    return .{ .status = status, .body = out };
}

// ── Client ──────────────────────────────────────────────────────────────

pub const Config = struct {
    kind: Kind,
    /// The endpoint root. Null uses the provider's first endpoint. A profile's
    /// models.json `baseUrl` reaches here, the way it reaches a built-in model.
    base_url: ?[]const u8 = null,
    /// The OAuth access token. It is sent as `Authorization: Bearer`.
    access: []const u8,
    /// The Cloud project. Null or empty runs discovery on the first request.
    project: ?[]const u8 = null,
    /// Antigravity's `requestId`; null omits the field.
    request_id: ?[]const u8 = null,
    /// The selected model id, for the size facts the session reports.
    model_name: []const u8 = "",
    /// The endpoint cascade. Null uses one explicit `base_url`, else the
    /// provider's own list (`code_assist_defs.endpoints`). Antigravity's list
    /// falls through on 403/404.
    endpoints: ?[]const []const u8 = null,
    headers: []const google.Header = &.{},
    ca_file: ?[]const u8 = null,
};

pub const Client = struct {
    alloc: std.mem.Allocator,
    kind: Kind,
    /// The model the route selected, for the session's size facts.
    model_name: []const u8 = "",
    /// The endpoint the current request uses, and every endpoint the
    /// provider may fall through to.
    base: hc.BaseUrl,
    bases: []hc.BaseUrl,
    endpoint_owns: [][]u8,
    base_index: usize = 0,
    access: []u8,
    project: ?[]u8,
    request_id: ?[]u8,
    headers: []google.Header,
    /// The access token as a credential result: the retry loop sees an API
    /// key (there is no OAuth refresh inside the loop) and never rewrites the
    /// profile's auth.json behind the run's back.
    auth: auth_mod.Result,
    http: *std.http.Client,
    el: ?*hc.EventLoop = null,
    cancel: ?*providers.CancelPoll = null,
    provider: providers.Provider = .{ .vt = &provider_vt },

    pub const InitError = error{ OutOfMemory, InvalidEndpoint };

    pub fn init(alloc: std.mem.Allocator, cfg: Config) InitError!Client {
        const source_endpoints: []const []const u8 = if (cfg.endpoints) |list|
            list
        else if (cfg.base_url) |one|
            &.{one}
        else
            defs.endpoints(cfg.kind);
        if (source_endpoints.len == 0) return error.InvalidEndpoint;

        const endpoint_owns = try alloc.alloc([]u8, source_endpoints.len);
        var owned_count: usize = 0;
        errdefer {
            for (endpoint_owns[0..owned_count]) |owned| alloc.free(owned);
            alloc.free(endpoint_owns);
        }
        const bases = try alloc.alloc(hc.BaseUrl, source_endpoints.len);
        errdefer alloc.free(bases);
        for (source_endpoints, 0..) |endpoint, i| {
            const owned = try alloc.dupe(u8, endpoint);
            endpoint_owns[i] = owned;
            owned_count = i + 1;
            bases[i] = hc.BaseUrl.parse(owned);
            if (bases[i].host.len == 0) return error.InvalidEndpoint;
            if (!bases[i].supportedScheme()) return error.InvalidEndpoint;
        }
        const base = bases[0];

        const access = try alloc.dupe(u8, cfg.access);
        errdefer alloc.free(access);
        const project: ?[]u8 = if (cfg.project) |p| try alloc.dupe(u8, p) else null;
        errdefer if (project) |p| alloc.free(p);
        const request_id: ?[]u8 = if (cfg.request_id) |id| try alloc.dupe(u8, id) else null;
        errdefer if (request_id) |id| alloc.free(id);

        const headers = try alloc.alloc(google.Header, cfg.headers.len);
        var header_count: usize = 0;
        errdefer {
            for (headers[0..header_count]) |h| {
                alloc.free(h.name);
                alloc.free(h.value);
            }
            alloc.free(headers);
        }
        for (cfg.headers, 0..) |src, i| {
            const name = try alloc.dupe(u8, src.name);
            const value = try alloc.dupe(u8, src.value);
            headers[i] = .{ .name = name, .value = value };
            header_count = i + 1;
        }

        var auth_res: auth_mod.Result = .{
            .arena = std.heap.ArenaAllocator.init(alloc),
            .auth = .{ .api_key = "" },
        };
        errdefer auth_res.deinit();

        const http = try alloc.create(std.http.Client);
        errdefer alloc.destroy(http);
        http.* = .{ .allocator = alloc, .io = iog.get() };
        core_tls.applyCaFile(http, alloc, cfg.ca_file) catch {};

        return .{
            .alloc = alloc,
            .kind = cfg.kind,
            .model_name = cfg.model_name,
            .base = base,
            .bases = bases,
            .endpoint_owns = endpoint_owns,
            .access = access,
            .project = project,
            .request_id = request_id,
            .headers = headers,
            .auth = auth_res,
            .http = http,
        };
    }

    pub fn deinit(self: *Client) void {
        self.http.deinit();
        self.alloc.destroy(self.http);
        self.auth.deinit();
        self.alloc.free(self.access);
        if (self.project) |project| self.alloc.free(project);
        if (self.request_id) |id| self.alloc.free(id);
        for (self.headers) |h| {
            self.alloc.free(h.name);
            self.alloc.free(h.value);
        }
        self.alloc.free(self.headers);
        for (self.endpoint_owns) |owned| self.alloc.free(owned);
        self.alloc.free(self.endpoint_owns);
        self.alloc.free(self.bases);
    }

    pub fn isSub(_: *const Client) bool {
        return false;
    }

    /// The host this client posts to, for a report that names it.
    pub fn endpointName(self: *Client, buf: []u8) ?[]const u8 {
        return hc.hostPort(self.base, buf);
    }

    fn headerList(self: *Client, ar: std.mem.Allocator) !std.ArrayListUnmanaged(std.http.Header) {
        var hdrs: std.ArrayListUnmanaged(std.http.Header) = .empty;
        try hdrs.append(ar, .{ .name = "content-type", .value = "application/json" });
        const bearer = try std.fmt.allocPrint(ar, "Bearer {s}", .{self.access});
        try hdrs.append(ar, .{ .name = "authorization", .value = bearer });
        try hdrs.append(ar, .{ .name = "user-agent", .value = try defs.userAgent(ar, self.kind, envz.lookup("PI_AI_ANTIGRAVITY_VERSION")) });
        try hdrs.append(ar, .{ .name = "x-goog-api-client", .value = defs.apiClient(self.kind) });
        for (self.headers) |h| try hdrs.append(ar, .{ .name = h.name, .value = h.value });
        return hdrs;
    }

    /// The project the request carries: the stored one, else the Cloud Code
    /// `loadCodeAssist`/`onboardUser` discovery result.
    fn ensureProject(self: *Client, alloc: std.mem.Allocator) ![]const u8 {
        if (self.project) |p| if (p.len > 0) return p;

        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const ar = arena.allocator();
        const body = try buildLoadCodeAssistBody(ar, self.kind, "");
        const hdrs = try self.headerList(ar);
        var index = self.base_index;
        while (index < self.bases.len) : (index += 1) {
            self.base = self.bases[index];
            const loaded = try postJson(ar, self.http, self.base, defs.load_code_assist_path, body, hdrs.items);
            if ((loaded.status == 403 or loaded.status == 404) and index + 1 < self.bases.len) continue;
            if (loaded.status < 200 or loaded.status >= 300) {
                return error.ProjectDiscoveryFailed;
            }
            var parsed = std.json.parseFromSliceLeaky(std.json.Value, ar, loaded.body, .{}) catch
                return error.ProjectDiscoveryFailed;
            if (parsed == .object) {
                if (parsed.object.get("cloudaicompanionProject")) |value| {
                    if (projectFrom(value)) |project| {
                        try self.rememberProject(project);
                        self.base_index = index;
                        return self.project.?;
                    }
                }
            }

            const tier = tierFrom(parsed);
            const onboard_body = try buildOnboardUserBody(ar, self.kind, "", tier);
            const onboard = try postJson(ar, self.http, self.base, defs.onboard_user_path, onboard_body, hdrs.items);
            if ((onboard.status == 403 or onboard.status == 404) and index + 1 < self.bases.len) continue;
            if (onboard.status < 200 or onboard.status >= 300) return error.ProjectOnboardingFailed;
            var onboard_parsed = std.json.parseFromSliceLeaky(std.json.Value, ar, onboard.body, .{}) catch
                return error.ProjectOnboardingFailed;
            if (onboard_parsed == .object) {
                if (onboard_parsed.object.get("cloudaicompanionProject")) |value| {
                    if (projectFrom(value)) |project| {
                        try self.rememberProject(project);
                        self.base_index = index;
                        return self.project.?;
                    }
                }
            }
        }
        return error.ProjectNotFound;
    }

    fn rememberProject(self: *Client, project: []const u8) !void {
        const owned = try self.alloc.dupe(u8, project);
        if (self.project) |old| self.alloc.free(old);
        self.project = owned;
    }

    /// Run the two-step Cloud Code project discovery against a stub or the
    /// real endpoint. Public so a test can assert both requests without
    /// opening a stream.
    pub fn discoverProject(self: *Client, alloc: std.mem.Allocator) ![]const u8 {
        return self.ensureProject(alloc);
    }

    fn start(self: *Client, req: providers.Request) anyerror!*providers.Stream {
        const stream = try self.alloc.create(Stream);
        stream.* = Stream.initFields(self.alloc);
        errdefer {
            stream.arena.deinit();
            self.alloc.destroy(stream);
        }
        try hc.armObserver(stream, self.alloc, req);
        errdefer hc.dropObserver(stream, self.alloc);
        const ar = stream.arena.allocator();

        const project = try self.ensureProject(ar);
        const inner = try google.buildBodyFor(ar, req, google.pi_dialect);
        const body = try buildWrappedBody(ar, self.kind, req.model, project, self.request_id, inner);
        var hdrs = try self.headerList(ar);

        while (self.base_index < self.bases.len) : (self.base_index += 1) {
            self.base = self.bases[self.base_index];
            const path = try self.base.path(ar, defs.stream_generate_path);
            const uri = std.Uri{
                .scheme = self.base.scheme,
                .host = .{ .raw = self.base.host },
                .port = self.base.port,
                .path = .{ .raw = path },
                .query = .{ .raw = "alt=sse" },
            };

            var slp = hc.RealSleeper{ .el = self.el };
            try hc.retryLoop(
                stream,
                self.http,
                uri,
                body,
                &hdrs,
                &self.auth,
                self.alloc,
                authProvider(self.kind),
                null,
                false,
                ar,
                &slp,
                rebuildHeaders,
                self.cancel,
            );
            const status: u16 = @intFromEnum(stream.response.head.status);
            // pi-ai's Antigravity fallback: the daily/autopush sandboxes may
            // answer 403 or 404 for a model, and the provider tries the next
            // endpoint before reporting the failure.
            if ((status == 403 or status == 404) and self.base_index + 1 < self.bases.len) {
                try hc.drainResponse(stream, ar);
                stream.req.deinit();
                stream.body_rdr = null;
                stream.err_mode = false;
                continue;
            }
            break;
        }

        if (stream.response.head.status != .ok) {
            try self.formatError(stream, ar);
        } else {
            stream.body_rdr = stream.response.reader(&stream.transfer_buf);
        }
        return &stream.stream;
    }

    /// Read the provider's failure body and compose the text the run shows.
    /// A Cloud Code error is `{"error":{"code":...,"message":...}}`; the
    /// status and that message are kept, the access token is redacted.
    fn formatError(self: *Client, stream: *Stream, ar: std.mem.Allocator) !void {
        var decomp: std.http.Decompress = undefined;
        var decomp_buf: [std.compress.flate.max_window_len]u8 = undefined;
        const rdr = stream.response.readerDecompressing(&stream.transfer_buf, &decomp, &decomp_buf);
        const raw = rdr.allocRemaining(ar, .limited(16384)) catch "unknown error";
        const safe = hc.sanitizeUtf8(ar, raw) catch "unknown error";
        const detail = hc.extractJsonErrMsg(safe) orelse safe;
        const redacted = try hc.redactSecretsAlloc(ar, detail, &.{self.access});
        const status: u16 = @intFromEnum(stream.response.head.status);
        stream.err_mode = true;
        stream.err_text = try std.fmt.allocPrint(ar, "{s} request failed ({d}): {s}", .{
            defs.displayName(self.kind),
            status,
            std.mem.trim(u8, redacted, " \t\r\n"),
        });
    }
};

const provider_vt = providers.Provider.Bind(Client, Client.start).vt;

fn rebuildHeaders(_: *auth_mod.Result, _: std.mem.Allocator) anyerror!std.ArrayListUnmanaged(std.http.Header) {
    return error.NotOAuth;
}

// ── Tests ────────────────────────────────────────────────────────────────

const testing = std.testing;
const http_mock = @import("../../test/http_mock.zig");

const sse_hi =
    "data: {\"response\":{\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"hi\"}]},\"finishReason\":\"STOP\"}],\"usageMetadata\":{\"promptTokenCount\":3,\"candidatesTokenCount\":1,\"totalTokenCount\":4}}}\n\n";

fn userRequest() providers.Request {
    return .{
        .model = "gemini-3.1-pro-preview",
        .msgs = &.{.{ .role = .user, .parts = &.{.{ .text = "say hi" }} }},
        .pi_profile = true,
    };
}

test "P08 gemini-cli: path, headers and wrapped body match pi's Code Assist shape" {
    const alloc = testing.allocator;
    var server = try http_mock.Server.initOwned(alloc, &.{.{
        .expect = .{ .method = "POST", .target = "/v1internal:streamGenerateContent?alt=sse" },
        .resp = .{ .status = "200 OK", .headers = &.{"Content-Type: text/event-stream"}, .body = sse_hi },
    }});
    defer server.deinit();
    const base = try server.urlAlloc(alloc, "");
    defer alloc.free(base);
    const thr = try server.spawn();

    var client = try Client.init(alloc, .{
        .kind = .gemini_cli,
        .base_url = base,
        .access = "fake-access-token",
        .project = "cloud-project-1",
    });
    defer client.deinit();
    var stream = try client.start(userRequest());
    defer stream.deinit();

    var saw_text = false;
    while (try stream.next()) |event| {
        switch (event) {
            .text => |text| {
                try testing.expectEqualStrings("hi", text);
                saw_text = true;
            },
            .stop => break,
            else => {},
        }
    }
    try testing.expect(saw_text);
    try server.join(thr);

    try testing.expectEqual(@as(usize, 1), server.requestCount());
    const raw = server.request(0);
    try testing.expect(std.mem.indexOf(u8, raw, "authorization: Bearer fake-access-token") != null);
    try testing.expect(std.mem.indexOf(u8, raw, "x-goog-api-key") == null);
    // Pi's Code Assist request carries its own `User-Agent` and nothing else:
    // one header on the wire, not the std client's `zig/<version> (std.http)`
    // beside it. `getIdentityHeaders` is one `User-Agent` (`identity.js:98`).
    const uas = try http_mock.headerValues(alloc, raw, "user-agent");
    defer alloc.free(uas);
    try testing.expectEqual(@as(usize, 1), uas.len);
    try testing.expect(std.mem.startsWith(u8, uas[0], "GeminiCLI/1.0.0 ("));
    try testing.expect(std.mem.indexOf(u8, raw, "x-goog-api-client: gl-node/22.17.0") != null);
    const body = std.mem.indexOf(u8, raw, "\r\n\r\n") orelse return error.TestUnexpectedResult;
    const json = raw[body + 4 ..];
    try testing.expect(std.mem.indexOf(u8, json, "\"model\":\"gemini-3.1-pro-preview\"") != null);
    try testing.expect(std.mem.indexOf(u8, json, "\"project\":\"cloud-project-1\"") != null);
    try testing.expect(std.mem.indexOf(u8, json, "\"request\":{\"contents\":") != null);
    try testing.expect(std.mem.indexOf(u8, json, "\"requestId\"") == null);
}

test "P08 gemini-cli: loadCodeAssist then onboardUser discovers the project" {
    const alloc = testing.allocator;
    var server = try http_mock.Server.initOwned(alloc, &.{
        .{
            .expect = .{ .method = "POST", .target = "/v1internal:loadCodeAssist" },
            .resp = .{ .status = "200 OK", .headers = &.{"Content-Type: application/json"}, .body =
                "{\"currentTier\":{\"id\":\"free-tier\"},\"allowedTiers\":[{\"id\":\"free-tier\"}]}" },
        },
        .{
            .expect = .{ .method = "POST", .target = "/v1internal:onboardUser" },
            .resp = .{ .status = "200 OK", .headers = &.{"Content-Type: application/json"}, .body =
                "{\"cloudaicompanionProject\":{\"id\":\"onboarded-project\"}}" },
        },
    });
    defer server.deinit();
    const base = try server.urlAlloc(alloc, "");
    defer alloc.free(base);
    const thr = try server.spawn();

    var client = try Client.init(alloc, .{
        .kind = .gemini_cli,
        .base_url = base,
        .access = "fake-access-token",
    });
    defer client.deinit();
    const project = try client.discoverProject(alloc);
    try testing.expectEqualStrings("onboarded-project", project);
    try server.join(thr);

    try testing.expectEqual(@as(usize, 2), server.requestCount());
    const first = server.request(0);
    try testing.expect(std.mem.indexOf(u8, first, "\"pluginType\":\"GEMINI\"") != null);
    try testing.expect(std.mem.indexOf(u8, first, "\"ideType\":\"IDE_UNSPECIFIED\"") != null);
    try testing.expect(std.mem.indexOf(u8, first, "\"platform\":\"PLATFORM_UNSPECIFIED\"") != null);
    const second = server.request(1);
    try testing.expect(std.mem.indexOf(u8, second, "\"tierId\":\"free-tier\"") != null);
}

fn fixedNow() i64 {
    return 1_000_000;
}

test "P08 gemini-cli: an expired credential refreshes at Google's token endpoint and keeps projectId" {
    const alloc = testing.allocator;
    const now = fixedNow;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "auth.json", .data =
        \\{"google-gemini-cli":{"type":"oauth","access":"old-access","refresh":"old-refresh","expires":1,"projectId":"stored-project"}}
    });
    const auth_path = try iog.realpathAlloc(alloc, tmp.dir, "auth.json");
    defer alloc.free(auth_path);

    var server = try http_mock.Server.initOwned(alloc, &.{.{
        .expect = .{ .method = "POST", .target = "/token" },
        .resp = .{
            .status = "200 OK",
            .headers = &.{"Content-Type: application/json"},
            .body = "{\"access_token\":\"new-access\",\"expires_in\":3600}",
        },
    }});
    defer server.deinit();
    const thr = try server.spawn();
    const endpoint = try server.urlAlloc(alloc, "/token");
    defer alloc.free(endpoint);

    var file = try @import("pi_auth.zig").load(alloc, auth_path);
    defer file.deinit();
    const stored = switch (file.get("google-gemini-cli").?) {
        .oauth => |oauth| oauth,
        else => return error.TestUnexpectedResult,
    };
    const outcome = try @import("pi_oauth.zig").ensureFresh(alloc, auth_path, .google_gemini_cli, stored, .{
        .endpoints = .{ .google = endpoint },
        .now_ms = now,
    });
    const fresh = switch (outcome) {
        .credential => |credential| credential,
        .failed => |text| {
            std.debug.print("refresh failed: {s}\n", .{text});
            return error.TestUnexpectedResult;
        },
    };
    defer @import("pi_oauth.zig").freeCredential(alloc, fresh);
    try testing.expectEqualStrings("new-access", fresh.access);
    try testing.expectEqualStrings("old-refresh", fresh.refresh);
    try testing.expectEqualStrings("stored-project", fresh.project_id.?);
    try server.join(thr);

    const raw = server.request(0);
    try testing.expect(std.mem.indexOf(u8, raw, "grant_type=refresh_token") != null);
    try testing.expect(std.mem.indexOf(u8, raw, "client_id=681255809395-oo8ft2oprdrnp9e3aqf6av3hmdib135j.apps.googleusercontent.com") != null);
    try testing.expect(std.mem.indexOf(u8, raw, "client_secret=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") != null);
    try testing.expect(std.mem.indexOf(u8, raw, "refresh_token=old-refresh") != null);

    var rewritten = try @import("pi_auth.zig").load(alloc, auth_path);
    defer rewritten.deinit();
    const after = switch (rewritten.get("google-gemini-cli").?) {
        .oauth => |oauth| oauth,
        else => return error.TestUnexpectedResult,
    };
    try testing.expectEqualStrings("new-access", after.access);
    try testing.expectEqualStrings("stored-project", after.project_id.?);
}

test "P08 gemini-cli: /login offers the provider and builds Google's installed-app URL" {
    const alloc = testing.allocator;
    var saw_provider = false;
    for (auth_mod.provider_names) |name| {
        if (std.mem.eql(u8, name, "google-gemini-cli")) saw_provider = true;
    }
    try testing.expect(saw_provider);
    const info = auth_mod.oauthLoginInfo(.google_gemini_cli).?;
    try testing.expectEqualStrings("/oauth2callback", info.callback_path);
    try testing.expectEqualStrings("localhost", info.redirect_host);

    var flow = try auth_mod.beginOAuth(alloc, .google_gemini_cli);
    defer flow.deinit(alloc);
    const spec = @import("oauth_flow.zig").oauthSpec(.google_gemini_cli).?;
    try testing.expectEqualStrings("https://oauth2.googleapis.com/token", defs.oauth(.gemini_cli).token_url);
    try testing.expectEqualStrings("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", spec.client_secret.?);
    try testing.expect(std.mem.indexOf(u8, flow.url, "client_id=681255809395-oo8ft2oprdrnp9e3aqf6av3hmdib135j.apps.googleusercontent.com") != null);
    try testing.expect(std.mem.indexOf(u8, flow.url, "scope=https%3A%2F%2Fwww.googleapis.com%2Fauth%2Fcloud-platform") != null);
    try testing.expect(std.mem.indexOf(u8, flow.url, "access_type=offline") != null);
    try testing.expect(std.mem.indexOf(u8, flow.url, "prompt=consent") != null);
    try testing.expect(std.mem.indexOf(u8, flow.url, "redirect_uri=http%3A%2F%2Flocalhost%3A8085%2Foauth2callback") != null);
}

test "P07 antigravity: requestId, product headers and model facts" {
    const alloc = testing.allocator;
    var server = try http_mock.Server.initOwned(alloc, &.{.{
        .expect = .{ .method = "POST", .target = "/v1internal:streamGenerateContent?alt=sse" },
        .resp = .{ .status = "200 OK", .headers = &.{"Content-Type: text/event-stream"}, .body = sse_hi },
    }});
    defer server.deinit();
    const base = try server.urlAlloc(alloc, "");
    defer alloc.free(base);
    const thr = try server.spawn();

    var client = try Client.init(alloc, .{
        .kind = .antigravity,
        .base_url = base,
        .access = "fake-access-token",
        .project = "cloud-project-1",
        .request_id = "request-1",
    });
    defer client.deinit();
    var req = userRequest();
    req.model = "claude-sonnet-4-6";
    var stream = try client.start(req);
    defer stream.deinit();
    var saw_text = false;
    while (try stream.next()) |event| {
        switch (event) {
            .text => |text| {
                try testing.expectEqualStrings("hi", text);
                saw_text = true;
            },
            .stop => break,
            else => {},
        }
    }
    try testing.expect(saw_text);
    try server.join(thr);

    const raw = server.request(0);
    // One `User-Agent`, Antigravity's own: the std client's default must not
    // follow it onto the wire.
    const uas = try http_mock.headerValues(alloc, raw, "user-agent");
    defer alloc.free(uas);
    try testing.expectEqual(@as(usize, 1), uas.len);
    try testing.expectEqualStrings("Antigravity/1.21.9", uas[0]);
    try testing.expect(std.mem.indexOf(u8, raw, "x-goog-api-client: gl-node/22.17.0") != null);
    const body = raw[(std.mem.indexOf(u8, raw, "\r\n\r\n") orelse return error.TestUnexpectedResult) + 4 ..];
    try testing.expect(std.mem.indexOf(u8, body, "\"requestId\":\"request-1\"") != null);
    try testing.expect(std.mem.indexOf(u8, body, "\"model\":\"claude-sonnet-4-6\"") != null);
}

test "P07 antigravity: a 404 on one endpoint falls through to the next" {
    const alloc = testing.allocator;
    var server = try http_mock.Server.initOwned(alloc, &.{
        .{
            .expect = .{ .method = "POST", .target = "/v1internal:streamGenerateContent?alt=sse" },
            .resp = .{ .status = "404 Not Found", .headers = &.{"Content-Type: application/json"}, .body = "{\"error\":{\"message\":\"not here\"}}" },
        },
        .{
            .expect = .{ .method = "POST", .target = "/v1internal:streamGenerateContent?alt=sse" },
            .resp = .{ .status = "200 OK", .headers = &.{"Content-Type: text/event-stream"}, .body = sse_hi },
        },
    });
    defer server.deinit();
    const base = try server.urlAlloc(alloc, "");
    defer alloc.free(base);
    const thr = try server.spawn();

    var client = try Client.init(alloc, .{
        .kind = .antigravity,
        .base_url = base,
        .endpoints = &.{ base, base },
        .access = "fake-access-token",
        .project = "cloud-project-1",
    });
    defer client.deinit();
    var stream = try client.start(userRequest());
    defer stream.deinit();
    var saw_text = false;
    while (try stream.next()) |event| {
        switch (event) {
            .text => |text| {
                try testing.expectEqualStrings("hi", text);
                saw_text = true;
            },
            .stop => break,
            else => {},
        }
    }
    try testing.expect(saw_text);
    try server.join(thr);
    try testing.expectEqual(@as(usize, 2), server.requestCount());
}

test "P07 antigravity: project discovery also falls through the endpoint cascade" {
    const alloc = testing.allocator;
    var server = try http_mock.Server.initOwned(alloc, &.{
        .{
            .expect = .{ .method = "POST", .target = "/v1internal:loadCodeAssist" },
            .resp = .{ .status = "404 Not Found", .headers = &.{"Content-Type: application/json"}, .body = "{\"error\":{\"message\":\"not here\"}}" },
        },
        .{
            .expect = .{ .method = "POST", .target = "/v1internal:loadCodeAssist" },
            .resp = .{ .status = "200 OK", .headers = &.{"Content-Type: application/json"}, .body = "{\"cloudaicompanionProject\":\"from-second\"}" },
        },
    });
    defer server.deinit();
    const base = try server.urlAlloc(alloc, "");
    defer alloc.free(base);
    const thr = try server.spawn();

    var client = try Client.init(alloc, .{
        .kind = .antigravity,
        .endpoints = &.{ base, base },
        .access = "fake-access-token",
    });
    defer client.deinit();
    const project = try client.discoverProject(alloc);
    try testing.expectEqualStrings("from-second", project);
    try server.join(thr);
    try testing.expectEqual(@as(usize, 2), server.requestCount());
}

test "P07 antigravity: refresh uses Antigravity's installed-app client" {
    const alloc = testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "auth.json", .data =
        \\{"google-antigravity":{"type":"oauth","access":"old-access","refresh":"old-refresh","expires":1,"projectId":"stored-project"}}
    });
    const auth_path = try iog.realpathAlloc(alloc, tmp.dir, "auth.json");
    defer alloc.free(auth_path);

    var server = try http_mock.Server.initOwned(alloc, &.{.{
        .expect = .{ .method = "POST", .target = "/token" },
        .resp = .{ .status = "200 OK", .headers = &.{"Content-Type: application/json"}, .body = "{\"access_token\":\"new-access\",\"expires_in\":3600}" },
    }});
    defer server.deinit();
    const thr = try server.spawn();
    const endpoint = try server.urlAlloc(alloc, "/token");
    defer alloc.free(endpoint);

    var file = try @import("pi_auth.zig").load(alloc, auth_path);
    defer file.deinit();
    const stored = switch (file.get("google-antigravity").?) {
        .oauth => |oauth| oauth,
        else => return error.TestUnexpectedResult,
    };
    const outcome = try @import("pi_oauth.zig").ensureFresh(alloc, auth_path, .google_antigravity, stored, .{
        .endpoints = .{ .google = endpoint },
        .now_ms = fixedNow,
    });
    const fresh = switch (outcome) {
        .credential => |credential| credential,
        .failed => |text| {
            std.debug.print("refresh failed: {s}\n", .{text});
            return error.TestUnexpectedResult;
        },
    };
    defer @import("pi_oauth.zig").freeCredential(alloc, fresh);
    try testing.expectEqualStrings("new-access", fresh.access);
    try testing.expectEqualStrings("stored-project", fresh.project_id.?);
    try server.join(thr);
    const raw = server.request(0);
    try testing.expect(std.mem.indexOf(u8, raw, "client_id=1071006060591-tmhssin2h21lcre235vtolojh4g403ep.apps.googleusercontent.com") != null);
    try testing.expect(std.mem.indexOf(u8, raw, "client_secret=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") != null);
}

test "P07 antigravity: /login offers Antigravity and the model catalog is pi's" {
    const alloc = testing.allocator;
    var saw_provider = false;
    for (auth_mod.provider_names) |name| {
        if (std.mem.eql(u8, name, "google-antigravity")) saw_provider = true;
    }
    try testing.expect(saw_provider);
    try testing.expect(auth_mod.oauthLoginInfo(.google_antigravity) != null);
    try testing.expect(defs.findModel(.antigravity, "claude-sonnet-4-6") != null);
    try testing.expect(defs.findModel(.antigravity, "claude-opus-4-6-thinking") != null);
    try testing.expect(defs.findModel(.antigravity, "gpt-oss-120b-medium") != null);
    var flow = try auth_mod.beginOAuth(alloc, .google_antigravity);
    defer flow.deinit(alloc);
    try testing.expect(std.mem.indexOf(u8, flow.url, "client_id=1071006060591-tmhssin2h21lcre235vtolojh4g403ep.apps.googleusercontent.com") != null);
}

test "P08/P07 Google providers store the credential under pi's auth.json keys" {
    const alloc = testing.allocator;
    const auth_load = @import("auth_load.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    try auth_load.saveOAuthForProviderWithHooks(alloc, .google_gemini_cli, .{
        .access = "gem-access",
        .refresh = "gem-refresh",
        .expires = 4_102_444_800_000,
    }, .{ .home_override = home });
    try auth_load.saveOAuthForProviderWithHooks(alloc, .google_antigravity, .{
        .access = "anti-access",
        .refresh = "anti-refresh",
        .expires = 4_102_444_800_000,
    }, .{ .home_override = home });

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const gem = try auth_load.loadFileAuthForProvider(arena.allocator(), home, .google_gemini_cli);
    try testing.expectEqualStrings("gem-access", gem.oauth.access);
    const anti = try auth_load.loadFileAuthForProvider(arena.allocator(), home, .google_antigravity);
    try testing.expectEqualStrings("anti-access", anti.oauth.access);

    const path = try auth_load.authFilePath(alloc, home);
    defer alloc.free(path);
    const raw = try iog.cwd().readFileAlloc(iog.get(), path, alloc, .limited(64 * 1024));
    defer alloc.free(raw);
    try testing.expect(std.mem.indexOf(u8, raw, "\"google-gemini-cli\"") != null);
    try testing.expect(std.mem.indexOf(u8, raw, "\"google-antigravity\"") != null);
}

test "P08 gemini-cli: a 400 is readable and redacts the token" {
    const alloc = testing.allocator;
    var server = try http_mock.Server.initOwned(alloc, &.{.{
        .expect = .{ .method = "POST", .target = "/v1internal:streamGenerateContent?alt=sse" },
        .resp = .{
            .status = "400 Bad Request",
            .headers = &.{"Content-Type: application/json"},
            .body = "{\"error\":{\"code\":400,\"message\":\"API key not valid: fake-access-token\"}}",
        },
    }});
    defer server.deinit();
    const base = try server.urlAlloc(alloc, "");
    defer alloc.free(base);
    const thr = try server.spawn();

    var client = try Client.init(alloc, .{
        .kind = .gemini_cli,
        .base_url = base,
        .access = "fake-access-token",
        .project = "p",
    });
    defer client.deinit();
    var stream = try client.start(userRequest());
    defer stream.deinit();
    const err = (try stream.next()).?.err;
    try server.join(thr);
    try testing.expect(std.mem.indexOf(u8, err, "Google Gemini CLI request failed (400)") != null);
    try testing.expect(std.mem.indexOf(u8, err, "API key not valid") != null);
    try testing.expect(std.mem.indexOf(u8, err, "fake-access-token") == null);
}
