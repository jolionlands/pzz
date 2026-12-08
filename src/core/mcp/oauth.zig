//! The OAuth sign-in of a remote MCP server: Pi 1.4.0's
//! `extensions/mcp/oauth.js` over `pi-mcp/dist/oauth/{discovery,flow}.js`.
//!
//! ## What it runs
//!
//! `signIn` is one of three answers:
//!
//! * `already_signed_in` — the token file holds an access token that is not
//!   about to expire; no request is made.
//! * `refreshed` — the stored access token is expired and the file holds a
//!   refresh token; the token endpoint is asked for a new one with
//!   `grant_type=refresh_token`, and the answer replaces the stored state.
//! * `signed_in` — the browser flow: PKCE S256, a loopback callback, and an
//!   authorization code exchanged for tokens.
//!
//! The browser flow follows the MCP authorization spec the way Pi's
//! `discovery.js` and `flow.js` do:
//!
//! 1. Protected resource metadata at
//!    `<origin>/.well-known/oauth-protected-resource<path>`; a 4xx/502 for a
//!    path other than `/` retries the root, and a miss falls back to the
//!    server's own origin (Pi catches the failure and continues).
//! 2. Authorization server metadata at
//!    `<issuer origin>/.well-known/oauth-authorization-server<issuer path>`,
//!    then the OpenID Connect variants. The `issuer` must match the URL that
//!    answered, which is Pi's `OAuthIssuerMismatchError` rule. When no
//!    document answers, Pi's defaults apply: `/authorize`, `/token`,
//!    `/register`.
//! 3. A client registration: the configured `client_id`, the one stored in
//!    the token file, or a dynamic registration (RFC 7591) with
//!    `token_endpoint_auth_method` `none` (or `client_secret_post` when a
//!    client secret is configured) and `application_type` `native` for a
//!    loopback redirect (MCP SEP-837).
//! 4. The authorization URL, with `response_type=code`,
//!    `code_challenge_method=S256`, the redirect URI, the state, the scope
//!    and the resource.
//! 5. The redirect back to `127.0.0.1:<port>/callback`, whose `state` must be
//!    the one that was sent.
//! 6. The token exchange, with `code_verifier` and the redirect URI, and the
//!    result written to the profile's `mcp-auth.json` (`auth_store.zig`).
//!
//! ## What is reused
//!
//! * The loopback callback server and its whole-request deadline:
//!   `providers/oauth_callback.Listener` (the same listener the provider
//!   logins use).
//! * PKCE and state: `providers/oauth_flow.pkceVerifier` /
//!   `pkceChallenge` / `csrfToken`, the anthropic/OpenAI login's code.
//! * The TLS-configured HTTP client and its socket deadlines:
//!   `providers/oauth_flow.initHttpClient` / `setSocketDeadlines`.
//! * The token file's lock and atomic write: `providers/pi_auth.Lock`
//!   (P-28) through `mcp/auth_store.zig`.
//!
//! ## Secrets
//!
//! No function here prints or logs a token, and none puts one into the text
//! of a failure: `lastFailureText` can name a URL, a status and an OAuth
//! `error` code, never a token or the body of a token response. The tokens
//! themselves leave this module only through `signIn`'s return value and the
//! token file.
//!
//! ## What pz does not do (yet)
//!
//! * It never starts a sign-in on its own: a connection does not open a
//!   browser, which is Pi's rule too ("connections never start a browser
//!   flow on their own"). Only `pz mcp login` runs this flow, so the
//!   `needs-auth` state of a server in a session is P-44/P-45 territory.
//! * The PKCE verifier is kept in memory rather than written into
//!   `mcp-auth.json` (`codeVerifier`): pz's flow never outlives one process,
//!   and a verifier on disk is one more thing a crash could leave behind.
//!   Pi writes it because `/mcp` can resume a sign-in in another process.
//! * `oauth.clientRegistration: "cimd"` (Client ID Metadata Documents)
//!   is refused with a message instead of being implemented; pz registers
//!   dynamically (`"dcr"`, Pi's default).
//! * A `clientSecret` of the form `!command` is refused: pz does not run a
//!   command to resolve a credential. `${NAME}` reads the environment.

const std = @import("std");
const iog = @import("iog");
const envz = @import("../../env.zig");
const url_codec = @import("../url.zig");
const oauth_flow = @import("../providers/oauth_flow.zig");
const oauth_callback = @import("../providers/oauth_callback.zig");
const auth_store = @import("auth_store.zig");

const Allocator = std.mem.Allocator;

/// Pi's `APP_NAME`, the client name a registration sends when the
/// configuration names none (`config.js:471`).
pub const app_name = "pi";

/// The sign-in budget Pi's CLI gives the whole flow
/// (`DEFAULT_LOGIN_TIMEOUT_SECONDS = 300`).
pub const default_timeout_ms: i64 = 300_000;

/// The largest answer pz reads from an authorization server. A metadata
/// document or a token response is small; the cap keeps a hostile server from
/// exhausting memory.
pub const max_response_bytes: usize = 64 * 1024;

/// The path of the loopback callback, Pi's `CALLBACK_PATH`.
pub const callback_path = "/callback";

/// The failures this module names. The `iog` and HTTP errors of a request
/// pass through as they are, so the CLI reports a transport failure by its
/// Zig name.
pub const Error = error{
    /// `server_url` is not an absolute http(s) URL.
    InvalidServerUrl,
    /// `oauth.callbackUrl` is not an http URL on a loopback host.
    InvalidCallbackUrl,
    /// A request to the authorization server failed, or its answer is not
    /// the JSON document the step needs.
    DiscoveryFailed,
    /// The authorization server metadata's `issuer` is not the URL that
    /// answered (Pi's `OAuthIssuerMismatchError`).
    IssuerMismatch,
    /// The dynamic client registration was refused.
    RegistrationFailed,
    /// The token endpoint refused the code exchange, the refresh, or answered
    /// something that is not a token response.
    TokenExchangeFailed,
    /// The resource metadata's URL is not the MCP server's (Pi's
    /// `selectResource`).
    ResourceMismatch,
    /// No client registration could be found or made.
    MissingClientInformation,
    /// The callback carried a `state` another sign-in sent.
    StateMismatch,
    /// The callback carried an `error`.
    AuthorizationFailed,
    /// The sign-in was not completed within the budget.
    SignInTimedOut,
    /// `oauth.clientRegistration: "cimd"` is not implemented.
    UnsupportedClientRegistration,
    /// `oauth.clientSecret` is a `!command`, which pz does not run.
    UnsupportedClientSecret,
    /// The environment variable a `${NAME}` client secret names is not set.
    MissingClientSecret,
};

/// The OAuth settings of one server, Pi's `oauth` object as
/// `config.OAuth` carries it.
pub const Settings = struct {
    client_id: ?[]const u8 = null,
    client_secret: ?[]const u8 = null,
    scope: ?[]const u8 = null,
    client_name: ?[]const u8 = null,
    callback_port: ?u16 = null,
    callback_url: ?[]const u8 = null,
    client_registration: ?[]const u8 = null,
    auth_server_metadata_url: ?[]const u8 = null,
};

/// An authorization server's metadata, the fields the flow uses.
pub const Metadata = struct {
    issuer: []const u8,
    authorization_endpoint: []const u8,
    token_endpoint: []const u8,
    registration_endpoint: ?[]const u8 = null,
    scopes_supported: []const []const u8 = &.{},
};

/// What discovery found.
pub const Discovery = struct {
    /// The authorization server's URL: the resource metadata's first
    /// `authorization_servers` entry, or the MCP server's origin.
    authorization_server: []const u8,
    /// The authorization server's document. Null when no candidate answered,
    /// in which case Pi's default endpoints are used.
    metadata: ?Metadata = null,
    /// The protected resource's own URL from its metadata, when it named one.
    resource: ?[]const u8 = null,
    /// The scopes the protected resource metadata allows.
    scopes_supported: []const []const u8 = &.{},

    /// The endpoint the browser is sent to.
    pub fn authorizeEndpoint(self: Discovery, alloc: Allocator) Allocator.Error![]u8 {
        if (self.metadata) |meta| return alloc.dupe(u8, meta.authorization_endpoint);
        return std.fmt.allocPrint(alloc, "{s}/authorize", .{self.authorization_server});
    }

    /// The endpoint tokens are asked from.
    pub fn tokenEndpoint(self: Discovery, alloc: Allocator) Allocator.Error![]u8 {
        if (self.metadata) |meta| return alloc.dupe(u8, meta.token_endpoint);
        return std.fmt.allocPrint(alloc, "{s}/token", .{self.authorization_server});
    }

    /// The endpoint a client is registered at.
    pub fn registrationEndpoint(self: Discovery, alloc: Allocator) Allocator.Error![]u8 {
        if (self.metadata) |meta| if (meta.registration_endpoint) |endpoint| return alloc.dupe(u8, endpoint);
        return std.fmt.allocPrint(alloc, "{s}/register", .{self.authorization_server});
    }
};

/// The tokens of a token-endpoint answer, `auth_store.Tokens` plus the
/// `tokensExpireAt` Pi derives from `expires_in`.
pub const TokenAnswer = struct {
    tokens: auth_store.Tokens,
    /// `now + expires_in * 1000`, Pi's `saveTokens`.
    tokens_expire_at: ?i64 = null,
};

/// How a sign-in ended.
pub const Outcome = union(enum) {
    /// The stored access token is still good; nothing was sent.
    already_signed_in: auth_store.Tokens,
    /// A stored refresh token was exchanged for new tokens.
    refreshed: auth_store.Tokens,
    /// The browser flow ran.
    signed_in: auth_store.Tokens,
};

/// One sign-in.
pub const SignInOptions = struct {
    /// The server's name in `mcp.json`, which is half of the token file's
    /// key.
    server_name: []const u8,
    /// The MCP endpoint's URL, which is the other half and also the
    /// `resource` the tokens are asked for.
    server_url: []const u8,
    /// The token file, `auth_store.pathAlloc(<agent-dir>)`.
    store_path: []const u8,
    settings: Settings = .{},
    /// The whole flow's budget in milliseconds; the callback wait gets the
    /// rest of it.
    timeout_ms: i64 = default_timeout_ms,
    /// Passed to `show_url` untouched.
    ctx: ?*anyopaque = null,
    /// Called with the authorization URL before the callback is awaited: the
    /// CLI prints it and opens a browser. A test uses it as the browser.
    show_url: ?*const fn (ctx: ?*anyopaque, url: []const u8) anyerror!void = null,
};

/// The text of the last failure, for the CLI's error line. Empty before a
/// failure. It never holds a token: only URLs, statuses and OAuth error
/// codes are ever formatted into it.
var failure_buf: [512]u8 = undefined;
var failure_len: usize = 0;

pub fn lastFailureText() []const u8 {
    return failure_buf[0..failure_len];
}

fn setFailure(comptime fmt: []const u8, args: anytype) void {
    const text = std.fmt.bufPrint(&failure_buf, fmt, args) catch blk: {
        // A longer text is cut off: the buffer is a report, not a store.
        failure_len = failure_buf.len;
        break :blk failure_buf[0..];
    };
    failure_len = text.len;
}

// ── Sign-in ─────────────────────────────────────────────────────────────

pub fn signIn(alloc: Allocator, options: SignInOptions) !Outcome {
    failure_len = 0;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const ar = arena.allocator();

    var store = try auth_store.load(alloc, options.store_path);
    defer store.deinit();
    if (store.load_error) |err| return err;

    const now = iog.unixMilli();
    const stored = try store.stateOf(options.server_name, options.server_url);
    if (stored != null and (try store.scopedStateOf(options.server_name, options.server_url)) == null) {
        try auth_store.claim(alloc, options.store_path, options.server_name, options.server_url);
    }

    // A token that is not about to expire needs no request at all.
    if (stored) |state| {
        if (state.tokens) |tokens| {
            if (!auth_store.expired(state.tokens_expire_at, now)) return .{ .already_signed_in = tokens };
        }
    }

    const discovery = try discover(ar, options.server_url, options.settings.auth_server_metadata_url);
    const scope = try resolveScope(ar, options.settings.scope, discovery.scopes_supported);
    const resource: ?[]const u8 = discovery.resource orelse options.server_url;

    var client = try resolveClient(ar, options.settings, stored);

    // A refresh keeps the grant, so it comes before the browser.
    if (stored) |state| {
        if (state.tokens) |tokens| {
            if (tokens.refresh_token) |refresh_token| {
                if (client) |information| {
                    if (try refresh(ar, discovery, information, refresh_token, scope, resource)) |answer| {
                        try auth_store.put(alloc, options.store_path, options.server_name, options.server_url, .{
                            .client_information = .{
                                .client_id = information.client_id,
                                .client_secret = information.client_secret,
                                .token_endpoint_auth_method = information.token_endpoint_auth_method,
                            },
                            .tokens = answer.tokens,
                            .tokens_expire_at = answer.tokens_expire_at,
                        });
                        return .{ .refreshed = answer.tokens };
                    }
                }
            }
        }
    }

    // The browser flow. The listener exists before the URL is built, so the
    // redirect URI it yields is the port it really listens on.
    const callback = try CallbackSettings.resolve(ar, options.settings);
    var listener = try oauth_callback.Listener.init(alloc, .{
        .bind_ip = "127.0.0.1",
        .redirect_host = callback.redirect_host,
        .path = callback.path,
        .port = callback.port,
    });
    defer listener.deinit();
    const redirect_url = callback.fixed_redirect_url orelse try ar.dupe(u8, listener.redirect_uri);

    if (client == null) {
        client = try registerClient(ar, discovery, options.settings, redirect_url, scope);
    }
    const information = client.?;

    const verifier = try oauth_flow.pkceVerifier(ar);
    const challenge = try oauth_flow.pkceChallenge(ar, verifier);
    const state_param = try oauth_flow.csrfToken(ar);

    const authorization_url = try authorizationUrl(ar, discovery, information, redirect_url, challenge, state_param, scope, resource);
    if (options.show_url) |show| try show(options.ctx, authorization_url);

    const callback_answer = listener.waitForCodeState(alloc, callbackTimeoutMs(options.timeout_ms)) catch |err| switch (err) {
        error.OAuthCallbackTimeout => {
            setFailure("the sign-in was not completed within {d} seconds", .{@divTrunc(options.timeout_ms, 1000)});
            return error.SignInTimedOut;
        },
        else => return err,
    };
    var code_state = callback_answer;
    defer code_state.deinit(alloc);
    if (!std.mem.eql(u8, code_state.state, state_param)) {
        setFailure("the redirect carried another sign-in's state", .{});
        return error.StateMismatch;
    }

    const answer = try exchangeCode(ar, discovery, information, code_state.code, verifier, redirect_url, scope, resource);
    try auth_store.put(alloc, options.store_path, options.server_name, options.server_url, .{
        .client_information = .{
            .client_id = information.client_id,
            .client_secret = information.client_secret,
            .token_endpoint_auth_method = information.token_endpoint_auth_method,
        },
        .tokens = answer.tokens,
        .tokens_expire_at = answer.tokens_expire_at,
    });
    return .{ .signed_in = answer.tokens };
}

/// The callback's share of the budget: everything the rest of the flow has
/// not spent. Pi gives the whole flow one `AbortSignal.timeout`, so the
/// listener never waits longer than what is left.
fn callbackTimeoutMs(timeout_ms: i64) i32 {
    if (timeout_ms <= 0) return 1;
    return @intCast(@min(timeout_ms, @as(i64, std.math.maxInt(i32))));
}

/// The scope the flow asks for. Pi's order: the configured scope, then the
/// protection metadata's `scopes_supported`, then none.
fn resolveScope(ar: Allocator, configured: ?[]const u8, supported: []const []const u8) Allocator.Error!?[]const u8 {
    if (configured) |scope| if (scope.len != 0) return scope;
    if (supported.len == 0) return null;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(ar);
    for (supported, 0..) |scope, i| {
        if (i != 0) try out.append(ar, ' ');
        try out.appendSlice(ar, scope);
    }
    return try out.toOwnedSlice(ar);
}

/// The client the flow uses: the configured one, or the registration the
/// token file remembers.
fn resolveClient(ar: Allocator, settings: Settings, stored: ?auth_store.State) !?auth_store.ClientInformation {
    if (settings.client_id) |id| {
        return .{
            .client_id = id,
            .client_secret = try resolveSecret(ar, settings.client_secret),
            .token_endpoint_auth_method = if (settings.client_secret != null) "client_secret_post" else "none",
        };
    }
    if (stored) |state| if (state.client_information) |information| return information;
    return null;
}

/// Pi resolves a `clientSecret` that is `${NAME}` or `!command`
/// (`resolveConfigValue`). pz reads the environment form and refuses the
/// command form: a credential is not worth running a shell for.
///
/// The environment's value is copied into `ar`, because the registration it
/// lands in outlives the read: on Windows `envz.lookup` hands out a
/// thread-local buffer that the next lookup overwrites, and a secret longer
/// than that buffer would read as unset.
fn resolveSecret(ar: Allocator, secret: ?[]const u8) !?[]const u8 {
    const raw = secret orelse return null;
    if (std.mem.startsWith(u8, raw, "!")) return error.UnsupportedClientSecret;
    if (raw.len >= 3 and std.mem.startsWith(u8, raw, "${") and std.mem.endsWith(u8, raw, "}")) {
        const name = raw[2 .. raw.len - 1];
        const value = envz.lookup(name) orelse {
            setFailure("oauth.clientSecret names ${s}, which is not set", .{name});
            return error.MissingClientSecret;
        };
        return try ar.dupe(u8, value);
    }
    return raw;
}

// ── Discovery ───────────────────────────────────────────────────────────

/// The pieces of an absolute URL the discovery needs.
const Split = struct {
    /// `scheme://host[:port]`, without a trailing slash.
    origin: []const u8,
    /// The path, from its `/`, empty when the URL has none.
    path: []const u8,
};

fn splitUrl(url: []const u8) Error!Split {
    const sep = std.mem.indexOf(u8, url, "://") orelse return error.InvalidServerUrl;
    const scheme = url[0..sep];
    if (!std.ascii.eqlIgnoreCase(scheme, "http") and !std.ascii.eqlIgnoreCase(scheme, "https"))
        return error.InvalidServerUrl;
    var rest = url[sep + "://".len ..];
    if (std.mem.indexOfScalar(u8, rest, '#')) |hash| rest = rest[0..hash];
    if (std.mem.indexOfScalar(u8, rest, '?')) |query| rest = rest[0..query];
    const path_at = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    return .{ .origin = url[0 .. sep + "://".len + path_at], .path = url[sep + "://".len + path_at ..] };
}

/// Pi's `pathSuffix`: the path without its trailing slash, empty for `/`.
fn pathSuffix(path: []const u8) []const u8 {
    if (path.len != 0 and path[path.len - 1] == '/') return path[0 .. path.len - 1];
    return path;
}

/// The protected resource metadata's URL,
/// `<origin>/.well-known/oauth-protected-resource<path>`.
fn protectedResourceUrl(ar: Allocator, url: []const u8) ![]u8 {
    const split = try splitUrl(url);
    const suffix = if (std.mem.eql(u8, split.path, "/")) "" else pathSuffix(split.path);
    return std.fmt.allocPrint(ar, "{s}/.well-known/oauth-protected-resource{s}", .{ split.origin, suffix });
}

/// An authorization server metadata URL: Pi's
/// `buildAuthorizationServerDiscoveryUrls`, in its order.
fn authorizationServerUrls(ar: Allocator, issuer: []const u8, out: *std.ArrayList([]const u8)) !void {
    const split = try splitUrl(issuer);
    const suffix = if (std.mem.eql(u8, split.path, "/")) "" else pathSuffix(split.path);
    try out.append(ar, try std.fmt.allocPrint(ar, "{s}/.well-known/oauth-authorization-server{s}", .{ split.origin, suffix }));
    try out.append(ar, try std.fmt.allocPrint(ar, "{s}/.well-known/openid-configuration{s}", .{ split.origin, suffix }));
    if (suffix.len != 0)
        try out.append(ar, try std.fmt.allocPrint(ar, "{s}{s}/.well-known/openid-configuration", .{ split.origin, suffix }));
}

/// Whether a discovery answer means "not here", so the next candidate is
/// tried: 4xx and 502, Pi's `isDiscoveryMiss`.
fn isDiscoveryMiss(status: u16) bool {
    return (status >= 400 and status < 500) or status == 502;
}

/// Protected resource metadata, as much of it as the flow reads.
const ProtectedResource = struct {
    resource: ?[]const u8 = null,
    authorization_servers: ?[]const []const u8 = null,
    scopes_supported: ?[]const []const u8 = null,
};

/// Authorization server metadata, as much of it as the flow reads.
const AuthorizationServer = struct {
    issuer: ?[]const u8 = null,
    authorization_endpoint: ?[]const u8 = null,
    token_endpoint: ?[]const u8 = null,
    registration_endpoint: ?[]const u8 = null,
    scopes_supported: ?[]const []const u8 = null,
};

/// Discover the authorization server of `server_url`: Pi's
/// `discoverOAuthServerInfo`.
pub fn discover(ar: Allocator, server_url: []const u8, metadata_url: ?[]const u8) !Discovery {
    const split = try splitUrl(server_url);

    var resource_metadata: ?ProtectedResource = null;
    const pr_url = try protectedResourceUrl(ar, server_url);
    var pr_response = try httpRequest(ar, .GET, pr_url, &.{.{ .name = "Accept", .value = "application/json" }}, null);
    if (std.mem.eql(u8, split.path, "/") == false and isDiscoveryMiss(pr_response.status)) {
        // Pi retries the well-known path of the origin when the
        // server-specific one is not there.
        const root_url = try std.fmt.allocPrint(ar, "{s}/.well-known/oauth-protected-resource", .{split.origin});
        pr_response = try httpRequest(ar, .GET, root_url, &.{.{ .name = "Accept", .value = "application/json" }}, null);
    }
    if (pr_response.status >= 200 and pr_response.status < 300) {
        resource_metadata = std.json.parseFromSliceLeaky(ProtectedResource, ar, pr_response.body, .{
            .ignore_unknown_fields = true,
        }) catch blk: {
            setFailure("protected resource metadata is not the JSON document the spec defines", .{});
            break :blk null;
        };
    }

    if (metadata_url) |configured| {
        const response = try httpRequest(ar, .GET, configured, &.{.{ .name = "Accept", .value = "application/json" }}, null);
        if (!(response.status >= 200 and response.status < 300)) {
            setFailure("HTTP {d} loading authorization server metadata from {s}", .{ response.status, configured });
            return error.DiscoveryFailed;
        }
        const parsed = std.json.parseFromSliceLeaky(AuthorizationServer, ar, response.body, .{
            .ignore_unknown_fields = true,
        }) catch {
            setFailure("authorization server metadata is not the JSON document the spec defines", .{});
            return error.DiscoveryFailed;
        };
        const metadata = try toMetadata(ar, parsed, parsed.issuer orelse configured);
        return .{
            .authorization_server = metadata.issuer,
            .metadata = metadata,
            .resource = try selectResource(server_url, resource_metadata),
            .scopes_supported = if (resource_metadata) |meta| (meta.scopes_supported orelse &.{}) else &.{},
        };
    }

    const authorization_server = blk: {
        if (resource_metadata) |meta| if (meta.authorization_servers) |servers| {
            if (servers.len != 0) break :blk servers[0];
        };
        break :blk split.origin;
    };

    var candidates: std.ArrayList([]const u8) = .empty;
    defer candidates.deinit(ar);
    try authorizationServerUrls(ar, authorization_server, &candidates);

    var metadata: ?Metadata = null;
    for (candidates.items) |candidate| {
        const response = try httpRequest(ar, .GET, candidate, &.{.{ .name = "Accept", .value = "application/json" }}, null);
        if (!(response.status >= 200 and response.status < 300)) {
            if (isDiscoveryMiss(response.status)) continue;
            setFailure("HTTP {d} loading authorization server metadata from {s}", .{ response.status, candidate });
            return error.DiscoveryFailed;
        }
        const parsed = std.json.parseFromSliceLeaky(AuthorizationServer, ar, response.body, .{
            .ignore_unknown_fields = true,
        }) catch {
            setFailure("authorization server metadata is not the JSON document the spec defines", .{});
            return error.DiscoveryFailed;
        };
        const issuer = parsed.issuer orelse authorization_server;
        // RFC 8414 section 3.3: the document must name the URL that
        // answered, or a server could answer for another one. Pi compares
        // without a trailing slash on either side.
        if (!sameUrl(issuer, authorization_server)) {
            setFailure("the authorization server at {s} names issuer {s}", .{ authorization_server, issuer });
            return error.IssuerMismatch;
        }
        metadata = try toMetadata(ar, parsed, issuer);
        break;
    }

    return .{
        .authorization_server = authorization_server,
        .metadata = metadata,
        .resource = try selectResource(server_url, resource_metadata),
        .scopes_supported = if (resource_metadata) |meta| (meta.scopes_supported orelse &.{}) else &.{},
    };
}

/// The `resource` the tokens are asked for, after Pi's `selectResource`: the
/// resource metadata's URL must be the MCP server's origin, and its path a
/// prefix of the server's.
fn selectResource(server_url: []const u8, metadata: ?ProtectedResource) !?[]const u8 {
    const meta = metadata orelse return null;
    const resource = meta.resource orelse return null;
    const requested = try splitUrl(server_url);
    const configured = try splitUrl(resource);
    if (!std.mem.eql(u8, requested.origin, configured.origin)) return error.ResourceMismatch;
    var requested_path_buf: [512]u8 = undefined;
    var configured_path_buf: [512]u8 = undefined;
    const requested_path = withSlash(&requested_path_buf, requested.path);
    const configured_path = withSlash(&configured_path_buf, configured.path);
    if (!std.mem.startsWith(u8, requested_path, configured_path)) return error.ResourceMismatch;
    return resource;
}

fn withSlash(buf: *[512]u8, path: []const u8) []const u8 {
    const take = @min(path.len, buf.len - 2);
    @memcpy(buf[0..take], path[0..take]);
    if (take == 0 or buf[take - 1] != '/') {
        buf[take] = '/';
        return buf[0 .. take + 1];
    }
    return buf[0..take];
}

fn sameUrl(a: []const u8, b: []const u8) bool {
    const left = if (a.len != 0 and a[a.len - 1] == '/') a[0 .. a.len - 1] else a;
    const right = if (b.len != 0 and b[b.len - 1] == '/') b[0 .. b.len - 1] else b;
    return std.mem.eql(u8, left, right);
}

fn toMetadata(ar: Allocator, parsed: AuthorizationServer, issuer: []const u8) !Metadata {
    const authorization_endpoint = parsed.authorization_endpoint orelse
        try std.fmt.allocPrint(ar, "{s}/authorize", .{issuer});
    const token_endpoint = parsed.token_endpoint orelse
        try std.fmt.allocPrint(ar, "{s}/token", .{issuer});
    return .{
        .issuer = issuer,
        .authorization_endpoint = authorization_endpoint,
        .token_endpoint = token_endpoint,
        .registration_endpoint = parsed.registration_endpoint,
        .scopes_supported = parsed.scopes_supported orelse &.{},
    };
}

// ── Registration ────────────────────────────────────────────────────────

/// The client registration the flow sends (RFC 7591), Pi's `clientMetadata`
/// with `registerClient`'s `application_type`.
fn registrationBody(ar: Allocator, settings: Settings, redirect_url: []const u8, scope: ?[]const u8) ![]u8 {
    var obj: std.json.ObjectMap = .empty;
    try obj.put(ar, "client_name", .{ .string = settings.client_name orelse app_name });
    var uris: std.json.Array = .init(ar);
    try uris.append(.{ .string = redirect_url });
    try obj.put(ar, "redirect_uris", .{ .array = uris });
    var grants: std.json.Array = .init(ar);
    try grants.append(.{ .string = "authorization_code" });
    try grants.append(.{ .string = "refresh_token" });
    try obj.put(ar, "grant_types", .{ .array = grants });
    var responses: std.json.Array = .init(ar);
    try responses.append(.{ .string = "code" });
    try obj.put(ar, "response_types", .{ .array = responses });
    const method: []const u8 = if (settings.client_secret != null) "client_secret_post" else "none";
    try obj.put(ar, "token_endpoint_auth_method", .{ .string = method });
    try obj.put(ar, "application_type", .{ .string = "native" });
    if (scope) |value| try obj.put(ar, "scope", .{ .string = value });
    return std.json.Stringify.valueAlloc(ar, std.json.Value{ .object = obj }, .{});
}

/// The client registration an authorization server's answer carries.
const ClientAnswer = struct {
    client_id: []const u8,
    client_secret: ?[]const u8 = null,
    token_endpoint_auth_method: ?[]const u8 = null,
};

/// Register a client dynamically, Pi's `registerClient`.
fn registerClient(
    ar: Allocator,
    discovery: Discovery,
    settings: Settings,
    redirect_url: []const u8,
    scope: ?[]const u8,
) !auth_store.ClientInformation {
    if (settings.client_registration) |kind| {
        if (!std.mem.eql(u8, kind, "dcr")) {
            setFailure("oauth.clientRegistration \"{s}\" is not supported; use \"dcr\"", .{kind});
            return error.UnsupportedClientRegistration;
        }
    }
    const endpoint = try discovery.registrationEndpoint(ar);
    const body = try registrationBody(ar, settings, redirect_url, scope);
    const response = try httpRequest(ar, .POST, endpoint, &.{
        .{ .name = "Accept", .value = "application/json" },
        .{ .name = "Content-Type", .value = "application/json" },
    }, body);
    if (!(response.status >= 200 and response.status < 300)) {
        setFailure("HTTP {d} registering an OAuth client at {s}", .{ response.status, endpoint });
        return error.RegistrationFailed;
    }
    const parsed = std.json.parseFromSliceLeaky(ClientAnswer, ar, response.body, .{
        .ignore_unknown_fields = true,
    }) catch {
        setFailure("the client registration answer is not a client document", .{});
        return error.RegistrationFailed;
    };
    return .{
        .client_id = parsed.client_id,
        .client_secret = parsed.client_secret,
        .token_endpoint_auth_method = parsed.token_endpoint_auth_method,
    };
}

// ── The authorization request ───────────────────────────────────────────

/// Pi's `startAuthorization`: the URL the browser is sent to.
fn authorizationUrl(
    ar: Allocator,
    discovery: Discovery,
    client: auth_store.ClientInformation,
    redirect_url: []const u8,
    challenge: []const u8,
    state: []const u8,
    scope: ?[]const u8,
    resource: ?[]const u8,
) ![]u8 {
    const endpoint = try discovery.authorizeEndpoint(ar);
    var query: std.ArrayList(u8) = .empty;
    defer query.deinit(ar);
    try appendQuery(ar, &query, "response_type", "code");
    try appendQuery(ar, &query, "client_id", client.client_id);
    try appendQuery(ar, &query, "code_challenge", challenge);
    try appendQuery(ar, &query, "code_challenge_method", "S256");
    try appendQuery(ar, &query, "redirect_uri", redirect_url);
    try appendQuery(ar, &query, "state", state);
    if (scope) |value| try appendQuery(ar, &query, "scope", value);
    if (scope) |value| {
        // Pi asks for consent when offline access is requested, because
        // some servers only send a refresh token then.
        var words = std.mem.tokenizeScalar(u8, value, ' ');
        while (words.next()) |word| {
            if (std.mem.eql(u8, word, "offline_access")) {
                try appendQuery(ar, &query, "prompt", "consent");
                break;
            }
        }
    }
    if (resource) |value| try appendQuery(ar, &query, "resource", value);
    const separator: []const u8 = if (std.mem.indexOfScalar(u8, endpoint, '?')) |_| "&" else "?";
    return std.fmt.allocPrint(ar, "{s}{s}{s}", .{ endpoint, separator, query.items });
}

fn appendQuery(ar: Allocator, out: *std.ArrayList(u8), key: []const u8, value: []const u8) !void {
    if (out.items.len != 0) try out.append(ar, '&');
    try out.appendSlice(ar, key);
    try out.append(ar, '=');
    const encoded = try url_codec.encodeComponentAlloc(ar, value, true);
    try out.appendSlice(ar, encoded);
}

// ── The token endpoint ──────────────────────────────────────────────────

/// One token-endpoint answer. `expires_in` is Pi's `tokens.expires_in`.
const TokenResponse = struct {
    access_token: []const u8,
    token_type: ?[]const u8 = null,
    expires_in: ?i64 = null,
    refresh_token: ?[]const u8 = null,
    scope: ?[]const u8 = null,
};

/// An OAuth error answer. Only `error` is ever read, and only its code is
/// ever printed.
const ErrorResponse = struct {
    @"error": []const u8,
};

/// The form-encoded token request, Pi's `tokenRequest` with
/// `applyClientAuthentication` for the `none`/`client_secret_post` methods.
fn tokenBody(
    ar: Allocator,
    client: auth_store.ClientInformation,
    pairs: []const [2][]const u8,
    scope: ?[]const u8,
    resource: ?[]const u8,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(ar);
    for (pairs) |pair| try appendFormPair(ar, &out, pair[0], pair[1]);
    try appendFormPair(ar, &out, "client_id", client.client_id);
    const method = client.token_endpoint_auth_method orelse
        (if (client.client_secret != null) "client_secret_post" else "none");
    if (std.mem.eql(u8, method, "client_secret_post")) {
        if (client.client_secret) |secret| try appendFormPair(ar, &out, "client_secret", secret);
    } else if (!std.mem.eql(u8, method, "none")) {
        // `client_secret_basic` is not modelled: pz never puts a client
        // secret in a header, and a server that only accepts it is refused.
        setFailure("token endpoint auth method \"{s}\" is not supported", .{method});
        return error.MissingClientInformation;
    }
    if (scope) |value| try appendFormPair(ar, &out, "scope", value);
    if (resource) |value| try appendFormPair(ar, &out, "resource", value);
    return out.toOwnedSlice(ar);
}

fn appendFormPair(ar: Allocator, out: *std.ArrayList(u8), key: []const u8, value: []const u8) !void {
    if (out.items.len != 0) try out.append(ar, '&');
    try out.appendSlice(ar, key);
    try out.append(ar, '=');
    const encoded = try url_codec.encodeComponentAlloc(ar, value, true);
    try out.appendSlice(ar, encoded);
}

/// POST the form body and read the answer. A failure names the status and,
/// when the server sent one, the OAuth `error` code; the body is never
/// echoed, because a token response is not a document to print.
fn postToken(ar: Allocator, endpoint: []const u8, body: []const u8) !TokenAnswer {
    const response = try httpRequest(ar, .POST, endpoint, &.{
        .{ .name = "Accept", .value = "application/json" },
        .{ .name = "Content-Type", .value = "application/x-www-form-urlencoded" },
    }, body);
    if (!(response.status >= 200 and response.status < 300)) {
        if (std.json.parseFromSliceLeaky(ErrorResponse, ar, response.body, .{ .ignore_unknown_fields = true })) |parsed| {
            setFailure("the token endpoint answered HTTP {d} with error \"{s}\"", .{ response.status, parsed.@"error" });
        } else |_| {
            setFailure("the token endpoint answered HTTP {d}", .{response.status});
        }
        return error.TokenExchangeFailed;
    }
    const parsed = std.json.parseFromSliceLeaky(TokenResponse, ar, response.body, .{ .ignore_unknown_fields = true }) catch {
        setFailure("the token endpoint's answer is not a token response", .{});
        return error.TokenExchangeFailed;
    };
    const now = iog.unixMilli();
    return .{
        .tokens = .{
            .access_token = parsed.access_token,
            .token_type = parsed.token_type,
            .expires_in = parsed.expires_in,
            .refresh_token = parsed.refresh_token,
            .scope = parsed.scope,
        },
        .tokens_expire_at = if (parsed.expires_in) |seconds| now + seconds * 1000 else null,
    };
}

/// Exchange an authorization code, Pi's `exchangeAuthorizationCode`.
fn exchangeCode(
    ar: Allocator,
    discovery: Discovery,
    client: auth_store.ClientInformation,
    code: []const u8,
    verifier: []const u8,
    redirect_url: []const u8,
    scope: ?[]const u8,
    resource: ?[]const u8,
) !TokenAnswer {
    const endpoint = try discovery.tokenEndpoint(ar);
    const body = try tokenBody(ar, client, &.{
        .{ "grant_type", "authorization_code" },
        .{ "code", code },
        .{ "code_verifier", verifier },
        .{ "redirect_uri", redirect_url },
    }, scope, resource);
    return postToken(ar, endpoint, body);
}

/// Refresh the tokens, Pi's `refreshAuthorization`. Returns null when the
/// server refuses the refresh, so the caller can fall back to the browser
/// flow the way Pi does.
fn refresh(
    ar: Allocator,
    discovery: Discovery,
    client: auth_store.ClientInformation,
    refresh_token: []const u8,
    scope: ?[]const u8,
    resource: ?[]const u8,
) !?TokenAnswer {
    const endpoint = try discovery.tokenEndpoint(ar);
    const body = try tokenBody(ar, client, &.{
        .{ "grant_type", "refresh_token" },
        .{ "refresh_token", refresh_token },
    }, scope, resource);
    // Pi keeps the refresh token when the answer omits one (RFC 6749
    // section 6): the grant did not change, only the access token did.
    const answer = postToken(ar, endpoint, body) catch |err| switch (err) {
        error.TokenExchangeFailed => return null,
        else => return err,
    };
    var tokens = answer.tokens;
    if (tokens.refresh_token == null) tokens.refresh_token = refresh_token;
    if (tokens.scope == null) tokens.scope = scope;
    return .{ .tokens = tokens, .tokens_expire_at = answer.tokens_expire_at };
}

/// Ask the desktop to open `url`. A machine without a browser, or a run that
/// disabled the browser on purpose, is not an error: the URL is already in
/// the report the caller prints.
pub fn openBrowserBestEffort(url: []const u8) void {
    oauth_flow.openBrowser(std.heap.page_allocator, url) catch {};
}

// ── The callback ────────────────────────────────────────────────────────
/// Where the browser comes back to, Pi's `callbackSettings`.
pub const CallbackSettings = struct {
    /// The address the listener binds (`127.0.0.1`).
    bind_ip: []const u8 = "127.0.0.1",
    /// The host the redirect URI names.
    redirect_host: []const u8 = "127.0.0.1",
    /// The port to listen on; 0 lets the OS pick one.
    port: u16 = 0,
    /// The path the listener answers.
    path: []const u8 = callback_path,
    /// The URI to send when it is fixed by the configuration, so it is sent
    /// exactly as written.
    fixed_redirect_url: ?[]const u8 = null,

    /// Parse the configured callback, or return Pi's default.
    pub fn resolve(ar: Allocator, settings: Settings) !CallbackSettings {
        var out: CallbackSettings = .{};
        if (settings.callback_url) |configured| {
            const split = splitUrl(configured) catch return error.InvalidCallbackUrl;
            const scheme = configured[0..std.mem.indexOf(u8, configured, "://").?];
            if (!std.ascii.eqlIgnoreCase(scheme, "http")) return error.InvalidCallbackUrl;
            const authority = split.origin[scheme.len + "://".len ..];
            const host = if (std.mem.lastIndexOfScalar(u8, authority, ':')) |colon| authority[0..colon] else authority;
            if (!isLoopbackHost(host)) return error.InvalidCallbackUrl;
            if (std.mem.indexOfAny(u8, configured, "?#") != null) return error.InvalidCallbackUrl;
            out.redirect_host = try ar.dupe(u8, host);
            out.bind_ip = if (std.mem.eql(u8, host, "localhost")) "127.0.0.1" else out.redirect_host;
            const port_text = if (std.mem.lastIndexOfScalar(u8, authority, ':')) |colon| authority[colon + 1 ..] else "";
            if (port_text.len != 0) out.port = std.fmt.parseInt(u16, port_text, 10) catch return error.InvalidCallbackUrl;
            if (split.path.len != 0) out.path = try ar.dupe(u8, split.path);
            out.fixed_redirect_url = try ar.dupe(u8, configured);
        }
        if (settings.callback_port) |port| {
            if (port == 0) return error.InvalidCallbackUrl;
            out.port = port;
            // A configured URI with a port is sent exactly as written, since
            // servers compare it as a string; otherwise the port goes in.
            if (out.fixed_redirect_url == null)
                out.fixed_redirect_url = try std.fmt.allocPrint(ar, "http://{s}:{d}{s}", .{ out.redirect_host, port, out.path });
        }
        return out;
    }
};

fn isLoopbackHost(host: []const u8) bool {
    if (std.mem.eql(u8, host, "localhost")) return true;
    if (std.mem.eql(u8, host, "127.0.0.1")) return true;
    if (std.mem.eql(u8, host, "[::1]") or std.mem.eql(u8, host, "::1")) return true;
    return false;
}

// ── HTTP ────────────────────────────────────────────────────────────────

/// One answer from an authorization server.
pub const Response = struct {
    status: u16,
    body: []u8,
};

/// One HTTP request to an authorization server, through the TLS-configured
/// client and the socket deadlines the provider logins use. A redirect is
/// not followed: a 3xx to another host could hand the client secret away.
fn httpRequest(
    ar: Allocator,
    method: std.http.Method,
    url: []const u8,
    headers: []const std.http.Header,
    body: ?[]const u8,
) !Response {
    const uri = std.Uri.parse(url) catch {
        setFailure("{s} is not a URL pz can request", .{url});
        return error.DiscoveryFailed;
    };
    var http = try oauth_flow.initHttpClient(ar, null);
    defer http.deinit();

    var req = try http.request(method, uri, .{
        .extra_headers = headers,
        .keep_alive = false,
        .redirect_behavior = .not_allowed,
    });
    defer req.deinit();
    if (req.connection) |connection| oauth_flow.setSocketDeadlines(connection) catch {};

    if (body) |payload| {
        req.transfer_encoding = .{ .content_length = payload.len };
        var send_buf: [1024]u8 = undefined;
        var bw = try req.sendBodyUnflushed(&send_buf);
        try bw.writer.writeAll(payload);
        try bw.end();
        if (req.connection) |connection| try connection.flush();
    } else {
        try req.sendBodiless();
    }

    var head_buf: [4096]u8 = undefined;
    var resp = try req.receiveHead(&head_buf);
    var transfer_buf: [16384]u8 = undefined;
    var decomp: std.http.Decompress = undefined;
    var decomp_buf: [std.compress.flate.max_window_len]u8 = undefined;
    const reader = resp.readerDecompressing(&transfer_buf, &decomp, &decomp_buf);
    const response_body = reader.allocRemaining(ar, .limited(max_response_bytes)) catch |err| switch (err) {
        error.StreamTooLong => return error.DiscoveryFailed,
        else => return err,
    };
    return .{ .status = @backingInt(resp.head.status), .body = response_body };
}

// ── Tests ────────────────────────────────────────────────────────────────

const testing = std.testing;

test "PI140-P47-mcp-oauth discovery urls are pi's" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();

    const pr = try protectedResourceUrl(ar, "https://mcp.example.test/mcp");
    try testing.expectEqualStrings("https://mcp.example.test/.well-known/oauth-protected-resource/mcp", pr);
    const root = try protectedResourceUrl(ar, "https://mcp.example.test/");
    try testing.expectEqualStrings("https://mcp.example.test/.well-known/oauth-protected-resource", root);

    var urls: std.ArrayList([]const u8) = .empty;
    defer urls.deinit(ar);
    try authorizationServerUrls(ar, "https://auth.example.test/tenant", &urls);
    try testing.expectEqual(@as(usize, 3), urls.items.len);
    try testing.expectEqualStrings("https://auth.example.test/.well-known/oauth-authorization-server/tenant", urls.items[0]);
    try testing.expectEqualStrings("https://auth.example.test/.well-known/openid-configuration/tenant", urls.items[1]);
    try testing.expectEqualStrings("https://auth.example.test/tenant/.well-known/openid-configuration", urls.items[2]);
}

test "PI140-P47-mcp-oauth callback settings follow pi" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();

    const plain = try CallbackSettings.resolve(ar, .{});
    try testing.expectEqual(@as(u16, 0), plain.port);
    try testing.expectEqualStrings("/callback", plain.path);
    try testing.expect(plain.fixed_redirect_url == null);

    const ported = try CallbackSettings.resolve(ar, .{ .callback_port = 7777 });
    try testing.expectEqual(@as(u16, 7777), ported.port);
    try testing.expectEqualStrings("http://127.0.0.1:7777/callback", ported.fixed_redirect_url.?);

    const url = try CallbackSettings.resolve(ar, .{ .callback_url = "http://localhost:8123/cb" });
    try testing.expectEqualStrings("localhost", url.redirect_host);
    try testing.expectEqualStrings("127.0.0.1", url.bind_ip);
    try testing.expectEqual(@as(u16, 8123), url.port);
    try testing.expectEqualStrings("/cb", url.path);

    try testing.expectError(error.InvalidCallbackUrl, CallbackSettings.resolve(ar, .{ .callback_url = "https://127.0.0.1:1/callback" }));
    try testing.expectError(error.InvalidCallbackUrl, CallbackSettings.resolve(ar, .{ .callback_url = "http://example.test/callback" }));
}

test "PI140-P47-mcp-oauth discovery miss statuses are pi's" {
    // 4xx and 502 mean "not here", so the next candidate URL is tried
    // (Pi's `isDiscoveryMiss`); a 5xx is a failure that stops discovery.
    try testing.expect(isDiscoveryMiss(400));
    try testing.expect(isDiscoveryMiss(401));
    try testing.expect(isDiscoveryMiss(404));
    try testing.expect(isDiscoveryMiss(499));
    try testing.expect(isDiscoveryMiss(502));
    try testing.expect(!isDiscoveryMiss(500));
    try testing.expect(!isDiscoveryMiss(503));
    try testing.expect(!isDiscoveryMiss(200));
}

test "PI140-P47-mcp-oauth authorize url carries pkce state and resource" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();

    const discovery: Discovery = .{
        .authorization_server = "https://auth.example.test",
        .metadata = .{
            .issuer = "https://auth.example.test",
            .authorization_endpoint = "https://auth.example.test/authorize",
            .token_endpoint = "https://auth.example.test/token",
        },
    };
    const url = try authorizationUrl(
        ar,
        discovery,
        .{ .client_id = "client-1" },
        "http://127.0.0.1:9999/callback",
        "challenge-1",
        "state-1",
        "mcp:tools offline_access",
        "https://mcp.example.test/mcp",
    );
    try testing.expect(std.mem.startsWith(u8, url, "https://auth.example.test/authorize?"));
    try testing.expect(std.mem.indexOf(u8, url, "response_type=code") != null);
    try testing.expect(std.mem.indexOf(u8, url, "client_id=client-1") != null);
    try testing.expect(std.mem.indexOf(u8, url, "code_challenge=challenge-1") != null);
    try testing.expect(std.mem.indexOf(u8, url, "code_challenge_method=S256") != null);
    try testing.expect(std.mem.indexOf(u8, url, "state=state-1") != null);
    try testing.expect(std.mem.indexOf(u8, url, "prompt=consent") != null);
    try testing.expect(std.mem.indexOf(u8, url, "resource=https%3A%2F%2Fmcp.example.test%2Fmcp") != null);

    // Without metadata the endpoints are pi's defaults.
    const bare: Discovery = .{ .authorization_server = "https://auth.example.test" };
    const endpoint = try bare.authorizeEndpoint(ar);
    try testing.expectEqualStrings("https://auth.example.test/authorize", endpoint);
    const token = try bare.tokenEndpoint(ar);
    try testing.expectEqualStrings("https://auth.example.test/token", token);
    const register = try bare.registrationEndpoint(ar);
    try testing.expectEqualStrings("https://auth.example.test/register", register);
}

test "PI140-P47-mcp-oauth registration body is pi's client metadata" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();

    const body = try registrationBody(ar, .{ .client_name = "pz test" }, "http://127.0.0.1:1234/callback", "mcp:tools");
    const parsed = try std.json.parseFromSlice(std.json.Value, ar, body, .{});
    try testing.expectEqualStrings("pz test", parsed.value.object.get("client_name").?.string);
    try testing.expectEqualStrings("native", parsed.value.object.get("application_type").?.string);
    try testing.expectEqualStrings("none", parsed.value.object.get("token_endpoint_auth_method").?.string);
    try testing.expectEqualStrings("code", parsed.value.object.get("response_types").?.array.items[0].string);
    try testing.expectEqual(@as(usize, 2), parsed.value.object.get("grant_types").?.array.items.len);
    try testing.expectEqualStrings("http://127.0.0.1:1234/callback", parsed.value.object.get("redirect_uris").?.array.items[0].string);
}

test "PI140-P47-mcp-oauth a command client secret is refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(error.UnsupportedClientSecret, resolveSecret(arena.allocator(), "!op read token"));
}
