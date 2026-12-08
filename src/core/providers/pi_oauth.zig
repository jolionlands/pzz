//! Pi 1.4.0's OAuth token refresh for a Pi profile's `auth.json`.
//!
//! Port of pi-ai 1.4.0:
//!
//!   * `dist/auth/resolve.js` — `resolveStoredOAuth` and
//!     `refreshStoredOAuthCredential`: a stored credential with less than
//!     `DEFAULT_OAUTH_MINIMUM_VALIDITY_MS` left is refreshed under the
//!     credential store's lock, the check is repeated under that lock (so
//!     concurrent callers refresh once), and the new credential is written back
//!     before the lock is released. A refresh failure is pi's
//!     `OAuth refresh failed for <providerId>` with the provider's own detail.
//!   * `dist/auth/oauth/anthropic.js` — `refreshAnthropicToken`: a JSON POST of
//!     `{grant_type, client_id, refresh_token}` to
//!     `https://platform.claude.com/v1/oauth/token` with
//!     `Accept: application/json`, and an `expires` that is
//!     `now + expires_in*1000 - 5 minutes`.
//!   * `dist/auth/oauth/openai-codex.js` — `refreshOpenAICodexToken`: a
//!     form-encoded POST of `{grant_type, refresh_token, client_id}` to
//!     `https://auth.openai.com/oauth/token`, an `expires` of
//!     `now + expires_in*1000` (no margin), and the account id of the new
//!     token beside the credential (`accountId`).
//!
//! ## What is configurable, and why
//!
//! The token endpoint is a knob (`Opts.endpoints`) and not a constant: the
//! tests drive a whole refresh against a loopback stub, and nothing else does.
//! A run uses pi's own endpoints.
//!
//! ## Failure text
//!
//! pi's message is a JS exception chain (`formatErrorDetails` prints the error
//! name, code, errno, cause and stack). A Zig error carries no such text, so the
//! text of a failure is built where the failure is known — the HTTP status and
//! body, or the field pi names — and recorded in a module-owned buffer
//! (`lastFailure`) for the report that prints it. Where pi's detail is a JS
//! exception object (a transport error), pz prints the Zig error name: that is
//! the one place the two texts differ, and it is never the empty string.
const std = @import("std");
const iog = @import("iog");
const pi_auth = @import("pi_auth.zig");
const oauth_flow = @import("oauth_flow.zig");
const code_assist_defs = @import("code_assist_defs.zig");

const Allocator = std.mem.Allocator;

// ── Provider ───────────────────────────────────────────────────────────

/// The subscription providers pi 1.4.0 refreshes a profile credential for.
///
/// The two Google entries are the Cloud Code Assist providers pi-ai shipped
/// until 0.71.0 (rows P08 and P07). They share Google's token endpoint and
/// differ in the installed-app client they refresh with.
pub const Provider = enum {
    anthropic,
    openai_codex,
    google_gemini_cli,
    google_antigravity,

    /// The provider id pi stores the credential under. It is also the id pi's
    /// `OAuth refresh failed for <id>` names.
    pub fn id(self: Provider) []const u8 {
        return switch (self) {
            .anthropic => "anthropic",
            .openai_codex => "openai-codex",
            .google_gemini_cli => code_assist_defs.id(.gemini_cli),
            .google_antigravity => code_assist_defs.id(.antigravity),
        };
    }
};

/// pi's `DEFAULT_OAUTH_MINIMUM_VALIDITY_MS`: a credential with less than five
/// minutes left is refreshed before it is used.
pub const margin_ms: i64 = 5 * 60 * 1000;

/// pi's `expiresSoon`: `Date.now() + minimumValidityMs >= credential.expires`.
pub fn expiresSoon(now_ms: i64, expires: i64) bool {
    return now_ms + margin_ms >= expires;
}

/// pi's `refreshAnthropicToken` endpoint (`TOKEN_URL`).
pub const anthropic_token_url = "https://platform.claude.com/v1/oauth/token";
/// pi's `refreshOpenAICodexToken` endpoint (`TOKEN_URL`).
pub const openai_codex_token_url = "https://auth.openai.com/oauth/token";
/// Google's OAuth token endpoint, shared by both Cloud Code Assist clients.
pub const google_token_url = "https://oauth2.googleapis.com/token";

/// pi's `CLIENT_ID` of each flow.
const anthropic_client_id = "9d1c250a-e61b-44d9-88ed-5944d1962f5e";
const openai_codex_client_id = "app_EMoamEEZ73f0CkXaXp7hrann";

/// Where a refresh sends its request. `null` is pi's own endpoint: only a test
/// points a provider at a stub.
pub const Endpoints = struct {
    anthropic: ?[]const u8 = null,
    openai_codex: ?[]const u8 = null,
    /// The Google token endpoint; one stub can serve both Cloud Code Assist
    /// providers, the way the real endpoint does.
    google: ?[]const u8 = null,

    pub fn url(self: Endpoints, provider: Provider) []const u8 {
        return switch (provider) {
            .anthropic => self.anthropic orelse anthropic_token_url,
            .openai_codex => self.openai_codex orelse openai_codex_token_url,
            .google_gemini_cli, .google_antigravity => self.google orelse google_token_url,
        };
    }
};

/// What a refresh may consult: the endpoint, the CA bundle, the clock and how
/// long a lock may be waited for.
pub const Opts = struct {
    endpoints: Endpoints = .{},
    ca_file: ?[]const u8 = null,
    now_ms: *const fn () i64 = iog.unixMilli,
    lock: pi_auth.LockOpts = .{},
};

/// The result of a refresh attempt: the credential to use, or pi's error text.
pub const Outcome = union(enum) {
    /// The credential to use. It is the caller's: `freeCredential` releases
    /// it, and it stays valid until then — the refresh's own buffers are gone
    /// before this returns.
    credential: pi_auth.OAuth,
    /// pi's message (`OAuth refresh failed for <id>: <detail>`), module-owned
    /// and valid until the next refresh on this thread (`lastFailure`).
    failed: []const u8,
};

/// A credential with its slices copied into `alloc`.
fn own(alloc: Allocator, credential: pi_auth.OAuth) Allocator.Error!pi_auth.OAuth {
    const access = try alloc.dupe(u8, credential.access);
    errdefer alloc.free(access);
    const refresh_token = try alloc.dupe(u8, credential.refresh);
    errdefer alloc.free(refresh_token);
    return .{
        .access = access,
        .refresh = refresh_token,
        .expires = credential.expires,
        .account_id = if (credential.account_id) |id| try alloc.dupe(u8, id) else null,
        .project_id = if (credential.project_id) |id| try alloc.dupe(u8, id) else null,
    };
}

/// Free a credential an `Outcome` handed back.
pub fn freeCredential(alloc: Allocator, credential: pi_auth.OAuth) void {
    alloc.free(credential.access);
    alloc.free(credential.refresh);
    if (credential.account_id) |id| alloc.free(id);
    if (credential.project_id) |id| alloc.free(id);
}

// ── The failure text ───────────────────────────────────────────────────

/// pi's text for the refresh that failed last on this thread.
///
/// A Zig error cannot carry it, and the run path reports a refresh failure as
/// the turn's error text. The buffer is module-owned (the report has nothing to
/// free) and bounded (pi's text is a message, not a payload); a longer detail is
/// cut at the buffer, never dropped.
threadlocal var failure_buf: [1024]u8 = undefined;
threadlocal var failure_len: usize = 0;

pub fn lastFailure() ?[]const u8 {
    return if (failure_len == 0) null else failure_buf[0..failure_len];
}

fn setFailure(comptime fmt: []const u8, args: anytype) []const u8 {
    const text = std.fmt.bufPrint(&failure_buf, fmt, args) catch failure_buf[0..];
    failure_len = text.len;
    return text;
}

/// The whole message: pi's `OAuth refresh failed for <id>` and the provider's
/// own detail.
///
/// The detail is composed in a scratch buffer first: the message is written in
/// one pass, so the prefix and the detail never overlap.
fn fail(provider: Provider, comptime fmt: []const u8, args: anytype) []const u8 {
    var detail_buf: [768]u8 = undefined;
    const detail = std.fmt.bufPrint(&detail_buf, fmt, args) catch detail_buf[0..];
    return setFailure("{s}: {s}", .{ prefix(provider), detail });
}

// ── The token request ──────────────────────────────────────────────────

/// pi's `Content-Type` of a refresh request: `postJson` sends
/// `application/json`, the codex form `application/x-www-form-urlencoded`.
pub fn contentType(provider: Provider) []const u8 {
    return switch (provider) {
        .anthropic => "application/json",
        .openai_codex, .google_gemini_cli, .google_antigravity => "application/x-www-form-urlencoded",
    };
}

/// pi's `Accept` of a refresh request: only the Anthropic `postJson` sends one.
pub fn accept(provider: Provider) ?[]const u8 {
    return switch (provider) {
        .anthropic => "application/json",
        .openai_codex, .google_gemini_cli, .google_antigravity => null,
    };
}

fn googleOAuth(provider: Provider) code_assist_defs.OAuth {
    return switch (provider) {
        .google_gemini_cli => code_assist_defs.oauth(.gemini_cli),
        .google_antigravity => code_assist_defs.oauth(.antigravity),
        else => unreachable,
    };
}

/// The body pi sends to refresh a credential, field for field and in pi's
/// order: an Anthropic JSON object
/// (`{"grant_type":"refresh_token","client_id":…,"refresh_token":…}`) or the
/// codex form (`grant_type=refresh_token&refresh_token=…&client_id=…`).
pub fn refreshBody(ar: Allocator, provider: Provider, refresh_token: []const u8) ![]u8 {
    return switch (provider) {
        .anthropic => std.json.Stringify.valueAlloc(ar, struct {
            grant_type: []const u8,
            client_id: []const u8,
            refresh_token: []const u8,
        }{
            .grant_type = "refresh_token",
            .client_id = anthropic_client_id,
            .refresh_token = refresh_token,
        }, .{}),
        .openai_codex => blk: {
            var out: std.Io.Writer.Allocating = .init(ar);
            errdefer out.deinit();
            const w = &out.writer;
            try w.writeAll("grant_type=refresh_token&refresh_token=");
            try urlEncode(w, refresh_token);
            try w.writeAll("&client_id=");
            try urlEncode(w, openai_codex_client_id);
            break :blk out.toOwnedSlice() catch return error.OutOfMemory;
        },
        .google_gemini_cli, .google_antigravity => blk: {
            const oauth_def = googleOAuth(provider);
            var out: std.Io.Writer.Allocating = .init(ar);
            errdefer out.deinit();
            const w = &out.writer;
            try w.writeAll("grant_type=refresh_token&client_id=");
            try urlEncode(w, oauth_def.client_id);
            try w.writeAll("&client_secret=");
            try urlEncode(w, oauth_def.client_secret);
            try w.writeAll("&refresh_token=");
            try urlEncode(w, refresh_token);
            break :blk out.toOwnedSlice() catch return error.OutOfMemory;
        },
    };
}

/// `URLSearchParams` percent-encoding: everything but the unreserved set.
fn urlEncode(w: *std.Io.Writer, text: []const u8) !void {
    for (text) |byte| switch (byte) {
        'A'...'Z', 'a'...'z', '0'...'9', '-', '_', '.', '~' => try w.writeByte(byte),
        ' ' => try w.writeByte('+'),
        else => try w.print("%{X:0>2}", .{byte}),
    };
}

// ── Refresh ────────────────────────────────────────────────────────────

/// pi's `oauth.refresh(credential)`: one request to the provider's token
/// endpoint, and the credential it answers with.
///
/// A failure is pi's text in `.failed`; the stored credential is not touched.
pub fn refresh(alloc: Allocator, provider: Provider, current: pi_auth.OAuth, opts: Opts) !Outcome {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const ar = arena.allocator();

    const url = opts.endpoints.url(provider);
    const body = try refreshBody(ar, provider, current.refresh);
    const response = post(ar, url, provider, body, opts.ca_file) catch |err| {
        return .{ .failed = transport(provider, url, err) };
    };

    if (response.status < 200 or response.status >= 300) {
        return .{ .failed = statusText(provider, url, response) };
    }

    const fields = tokenFields(ar, response.body) catch {
        return .{ .failed = malformed(provider, url, response.body) };
    };
    // pi's `expires`: `Date.now() + expires_in*1000`, less the five-minute
    // margin the Anthropic flow subtracts (the codex flow does not).
    const lifetime: i64 = @intFromFloat(fields.expires_in * 1000);
    const expires = opts.now_ms() + lifetime - switch (provider) {
        .anthropic => margin_ms,
        .openai_codex, .google_gemini_cli, .google_antigravity => 0,
    };

    // pi's `credentialsFromToken`: a codex credential without an account id is
    // a failure (`Failed to extract accountId from token`), not a credential.
    const access = try alloc.dupe(u8, fields.access);
    errdefer alloc.free(access);
    // Google rotates tokens without returning a new refresh token; pi keeps
    // the stored one in that case.
    const refresh_token = try alloc.dupe(u8, fields.refresh orelse current.refresh);
    errdefer alloc.free(refresh_token);
    var account_id: ?[]const u8 = null;
    if (provider == .openai_codex) {
        account_id = try alloc.dupe(u8, codexAccountId(ar, fields.access) catch {
            return .{ .failed = fail(provider, "Failed to extract accountId from token", .{}) };
        });
    }
    const project_id: ?[]const u8 = if (current.project_id) |id| try alloc.dupe(u8, id) else null;
    return .{ .credential = .{
        .access = access,
        .refresh = refresh_token,
        .expires = expires,
        .account_id = account_id,
        .project_id = project_id,
    } };
}

/// pi's `resolveStoredOAuth`: use the stored credential, refreshing it first
/// when it is about to expire.
///
/// The optimistic check is repeated under the credential store's lock — pi's
/// double-checked locking — so a credential another process (or another
/// request) already refreshed is used as it is, and only one caller talks to
/// the token endpoint. A refreshed credential is written back into the file
/// before the lock is released, keeping every other entry.
pub fn ensureFresh(
    alloc: Allocator,
    path: []const u8,
    provider: Provider,
    stored: pi_auth.OAuth,
    opts: Opts,
) !Outcome {
    if (!expiresSoon(opts.now_ms(), stored.expires)) return .{ .credential = try own(alloc, stored) };

    const lock_path = try pi_auth.lockPath(alloc, path);
    defer alloc.free(lock_path);
    var held = try pi_auth.Lock.acquire(alloc, lock_path, opts.lock);
    defer held.release();

    // The authoritative check reads the file: the snapshot the caller holds
    // may be older than the credential another holder just wrote.
    var file = try pi_auth.load(alloc, path);
    defer file.deinit();
    const current = switch (file.get(provider.id()) orelse return error.CredentialGone) {
        .oauth => |oauth| oauth,
        // Logged out and replaced by a key meanwhile: there is no token to
        // refresh and none to send.
        .api_key => return error.CredentialGone,
    };
    if (!expiresSoon(opts.now_ms(), current.expires)) return .{ .credential = try own(alloc, current) };

    const out = try refresh(alloc, provider, current, opts);
    switch (out) {
        // pi's `modify` writes only a successful refresh: the file keeps the
        // credential that failed, so the next run can try it again.
        .failed => return out,
        .credential => |fresh| {
            try pi_auth.writeLocked(alloc, path, provider.id(), .{ .oauth = fresh });
            return .{ .credential = fresh };
        },
    }
}

// ── The response ───────────────────────────────────────────────────────

const Fields = struct {
    access: []const u8,
    /// Google omits it on a refresh; the stored token stays the credential's.
    refresh: ?[]const u8,
    expires_in: f64,
};

/// pi's `data.access_token` / `data.refresh_token` / `data.expires_in`.
///
/// The codex flow requires all three (`readTokenResponse` answers
/// `response missing fields` without them); the Anthropic flow reads them
/// without checking, and pi then stores `undefined` fields. pz refuses the
/// response instead of writing a credential pi could not use, and says so with
/// the same text.
fn tokenFields(ar: Allocator, body: []const u8) !Fields {
    var parsed = std.json.parseFromSliceLeaky(std.json.Value, ar, body, .{}) catch
        return error.BadTokenResponse;
    if (parsed != .object) return error.BadTokenResponse;
    const access = parsed.object.get("access_token") orelse return error.BadTokenResponse;
    const refresh_field = parsed.object.get("refresh_token");
    const expires = parsed.object.get("expires_in") orelse return error.BadTokenResponse;
    const lifetime = switch (expires) {
        .integer => |v| @as(f64, @floatFromInt(v)),
        .float => |v| v,
        else => return error.BadTokenResponse,
    };
    if (lifetime < 0 or !std.math.isFinite(lifetime)) return error.BadTokenResponse;
    return .{
        .access = switch (access) {
            .string => |s| s,
            else => return error.BadTokenResponse,
        },
        .refresh = if (refresh_field) |value| switch (value) {
            .string => |s| s,
            else => return error.BadTokenResponse,
        } else null,
        .expires_in = lifetime,
    };
}

// ── The account id (pi's `extractAccountId`) ───────────────────────────

/// The `https://api.openai.com/auth` claim of the token, pi's `JWT_CLAIM_PATH`.
pub const account_claim_path = "https://api.openai.com/auth";

/// pi's `getAccountId`: the `chatgpt_account_id` of the token's claim.
///
/// A token that is not a three-part JWT, or one without the claim, carries no
/// account id (`error.FailedAccountId`). The account id pz sends is always this
/// one: read from the token that is sent, never from a stored field.
pub fn codexAccountId(ar: Allocator, token: []const u8) ![]u8 {
    var parts = std.mem.splitScalar(u8, token, '.');
    _ = parts.next() orelse return error.FailedAccountId;
    const payload = parts.next() orelse return error.FailedAccountId;
    _ = parts.next() orelse return error.FailedAccountId;
    if (parts.next() != null) return error.FailedAccountId;

    const decoder = std.base64.url_safe_no_pad.Decoder;
    const len = decoder.calcSizeForSlice(payload) catch return error.FailedAccountId;
    const decoded = try ar.alloc(u8, len);
    decoder.decode(decoded, payload) catch return error.FailedAccountId;

    var parsed = std.json.parseFromSliceLeaky(std.json.Value, ar, decoded, .{}) catch
        return error.FailedAccountId;
    if (parsed != .object) return error.FailedAccountId;
    const claim = parsed.object.get(account_claim_path) orelse return error.FailedAccountId;
    if (claim != .object) return error.FailedAccountId;
    const id = claim.object.get("chatgpt_account_id") orelse return error.FailedAccountId;
    return switch (id) {
        .string => |s| if (s.len == 0) error.FailedAccountId else try ar.dupe(u8, s),
        else => error.FailedAccountId,
    };
}

// ── Failure text, pi's shapes ──────────────────────────────────────────

/// pi's `MODEL_ERROR` prefix: `OAuth refresh failed for <providerId>`.
fn prefix(provider: Provider) []const u8 {
    return switch (provider) {
        .anthropic => "OAuth refresh failed for anthropic",
        .openai_codex => "OAuth refresh failed for openai-codex",
        .google_gemini_cli => "OAuth refresh failed for google-gemini-cli",
        .google_antigravity => "OAuth refresh failed for google-antigravity",
    };
}

const Response = struct {
    status: u16,
    body: []const u8,
};

/// pi's transport failure, which pz can only name: see the module comment.
fn transport(provider: Provider, url: []const u8, err: anyerror) []const u8 {
    return switch (provider) {
        .anthropic => fail(provider, "Anthropic token refresh request failed. url={s}; details={s}", .{ url, @errorName(err) }),
        .openai_codex => fail(provider, "OpenAI Codex token refresh error: {s}", .{@errorName(err)}),
        .google_gemini_cli, .google_antigravity => fail(provider, "Google token refresh request failed. url={s}; details={s}", .{ url, @errorName(err) }),
    };
}

/// pi's non-2xx text: `postJson`'s `HTTP request failed. status=…; url=…;
/// body=…` inside `Anthropic token refresh request failed. url=…; details=…`,
/// or the codex `readTokenResponse`'s
/// `OpenAI Codex token refresh failed (<status>): <body>`.
fn statusText(provider: Provider, url: []const u8, response: Response) []const u8 {
    return switch (provider) {
        .anthropic => fail(
            provider,
            "Anthropic token refresh request failed. url={s}; details=HTTP request failed. status={d}; url={s}; body={s}",
            .{ url, response.status, url, response.body },
        ),
        .openai_codex => fail(
            provider,
            "OpenAI Codex token refresh failed ({d}): {s}",
            .{ response.status, response.body },
        ),
        .google_gemini_cli, .google_antigravity => fail(
            provider,
            "Google token refresh failed ({d}): {s}",
            .{ response.status, response.body },
        ),
    };
}

/// pi's response-shape text: the Anthropic `returned invalid JSON` message, or
/// the codex `response missing fields: <json>` one.
fn malformed(provider: Provider, url: []const u8, body: []const u8) []const u8 {
    return switch (provider) {
        .anthropic => fail(
            provider,
            "Anthropic token refresh returned invalid JSON. url={s}; body={s}; details=token response does not carry access_token, refresh_token and expires_in",
            .{ url, body },
        ),
        .openai_codex => fail(
            provider,
            "OpenAI Codex token refresh response missing fields: {s}",
            .{body},
        ),
        .google_gemini_cli, .google_antigravity => fail(
            provider,
            "Google token refresh response missing fields: {s}",
            .{body},
        ),
    };
}

// ── The request ────────────────────────────────────────────────────────

/// One POST to the token endpoint: pi's `postJson` and the codex form post,
/// bounded by the 30 s deadline `oauth_flow` puts on auth requests.
fn post(ar: Allocator, url: []const u8, provider: Provider, body: []const u8, ca_file: ?[]const u8) !Response {
    const uri = std.Uri.parse(url) catch return error.BadTokenEndpoint;
    var http = try oauth_flow.initHttpClient(ar, ca_file);
    defer http.deinit();

    var headers: [2]std.http.Header = undefined;
    var header_len: usize = 0;
    headers[header_len] = .{ .name = "Content-Type", .value = contentType(provider) };
    header_len += 1;
    if (accept(provider)) |value| {
        headers[header_len] = .{ .name = "Accept", .value = value };
        header_len += 1;
    }

    var send_buf: [1024]u8 = undefined;
    var req = try http.request(.POST, uri, .{
        .extra_headers = headers[0..header_len],
        .keep_alive = false,
    });
    defer req.deinit();

    if (req.connection) |connection| oauth_flow.setSocketDeadlines(connection) catch {};

    req.transfer_encoding = .{ .content_length = body.len };
    var bw = try req.sendBodyUnflushed(&send_buf);
    try bw.writer.writeAll(body);
    try bw.end();
    try req.connection.?.flush();

    var redir_buf: [0]u8 = .{};
    var resp = try req.receiveHead(&redir_buf);

    var transfer_buf: [16384]u8 = undefined;
    var decomp: std.http.Decompress = undefined;
    var decomp_buf: [std.compress.flate.max_window_len]u8 = undefined;
    const reader = resp.readerDecompressing(&transfer_buf, &decomp, &decomp_buf);
    const response_body = reader.allocRemaining(ar, .limited(max_response_bytes)) catch |err| switch (err) {
        error.StreamTooLong => return error.TokenResponseTooLarge,
        else => return err,
    };
    return .{ .status = @intFromEnum(resp.head.status), .body = response_body };
}

/// A token endpoint's answer is a token, not a document.
pub const max_response_bytes = 64 * 1024;
