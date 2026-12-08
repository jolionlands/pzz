//! Provider authentication: API key and OAuth token resolution.
//!
//! This module defines auth types and re-exports the public API from:
//!   - auth_load.zig: credential loading, file I/O, persistence
//!   - oauth_flow.zig: OAuth protocol, PKCE, token exchange, refresh
const std = @import("std");
const iog = @import("iog");
const audit = @import("../audit.zig");
const policy = @import("../policy.zig");

// ── Submodules (pull in their tests) ───────────────────────────────────

const auth_load = @import("auth_load.zig");
const oauth_flow = @import("oauth_flow.zig");

comptime {
    _ = auth_load;
    _ = oauth_flow;
}

// ── Types ──────────────────────────────────────────────────────────────

pub const Auth = union(enum) {
    oauth: OAuth,
    api_key: []const u8, // x-api-key
};

pub const OAuth = struct {
    access: []const u8,
    refresh: []const u8,
    expires: i64, // ms since epoch
};

pub const Result = struct {
    arena: std.heap.ArenaAllocator,
    auth: Auth,

    pub fn deinit(self: *Result) void {
        self.arena.deinit();
    }
};

pub const AuthEntry = struct {
    type: ?[]const u8 = null,
    access: ?[]const u8 = null,
    refresh: ?[]const u8 = null,
    expires: ?i64 = null,
    key: ?[]const u8 = null,
    /// pi's provider-scoped `env` block: the values for the `$VAR`
    /// references in the key. They are used before the process environment.
    env: ?std.json.Value = null,
};

/// The providers pz can log in to. The two Cloud Code Assist ids are the
/// ids pi-ai shipped until 0.71.0 and the owner's profile still registers
/// through local extensions (rows P07 and P08); their enum tags use
/// underscores because Zig names cannot carry the hyphen, and
/// `provider_names` maps them back to pi's ids.
pub const Provider = enum { anthropic, openai, google, google_gemini_cli, google_antigravity };
pub const provider_names = [_][]const u8{ "anthropic", "openai", "google", "google-gemini-cli", "google-antigravity" };

/// The providers pi's own login list carries: its three built-ins.
///
/// The two Cloud Code Assist providers come from an extension of the
/// profile, so a run lists them only when it has them.
pub const builtin_provider_names = [_][]const u8{ "anthropic", "openai", "google" };

/// The providers an extension of the run registers (rows P07 and P08).
pub const extension_provider_names = [_][]const u8{ "google-gemini-cli", "google-antigravity" };

/// The extension-provided providers the run has.
///
/// Pi's login list is every provider the model runtime knows
/// (`pi-coding-agent/dist/modes/interactive/interactive-mode.js`,
/// `getLoginProviderOptions`), and a provider an extension registers exists
/// only when the profile's extension is loaded. The startup sets the ones
/// the run has; a run without them lists pi's three built-ins.
var extension_providers: [extension_provider_names.len]bool = .{ false, false };

/// What a run found in the extension-provider state, so it can put it back
/// when it ends.
pub const ExtensionProviders = [extension_provider_names.len]bool;

pub fn extensionProvidersSnapshot() ExtensionProviders {
    return extension_providers;
}

pub fn restoreExtensionProviders(state: ExtensionProviders) void {
    extension_providers = state;
}

/// The run has the extension-provided provider named `id`.
pub fn setExtensionProviderEnabled(id: []const u8, enabled: bool) void {
    for (extension_provider_names, 0..) |name, index| {
        if (std.mem.eql(u8, name, id)) extension_providers[index] = enabled;
    }
}

/// Whether the run's login list carries the provider.
///
/// The built-ins are always there; an extension-provided one is there only
/// when the run has it.
pub fn providerEnabled(p: Provider) bool {
    const name = providerName(p);
    for (extension_provider_names, 0..) |extension, index| {
        if (std.mem.eql(u8, extension, name)) return extension_providers[index];
    }
    return true;
}

pub fn providerName(p: Provider) []const u8 {
    return provider_names[@intFromEnum(p)];
}

pub const Hooks = struct {
    const Self = @This();

    home_override: ?[]const u8 = null,
    ca_file: ?[]const u8 = null,
    /// A Pi-profile run's own credential store: `<profile>/auth.json`. pi's
    /// store is that file, so `/login`, `/logout` and a token refresh write
    /// there, in pi's format, and pz's `~/.pz/auth.json` is not touched. Null
    /// outside a Pi profile run, which keeps pz's own store.
    profile_auth_path: ?[]const u8 = null,
    /// `--offline`: an OAuth token refresh is a request to the auth server, so it
    /// is refused. The caller keeps the stored token and reports the auth error.
    offline: bool = false,
    lock: policy.Lock = .{},
    get_home: *const fn (std.mem.Allocator, []const u8) anyerror!?[]u8 = @import("../../env.zig").getOwned,
    exchange_code: *const fn (std.mem.Allocator, *const OAuthSpec, []const u8, []const u8, []const u8, []const u8, Self) anyerror!OAuth = oauth_flow.exchangeAuthorizationCode,
    refresh_fetch: *const fn (std.mem.Allocator, Provider, OAuth, Self) anyerror!OAuth = oauth_flow.fetchRefreshedOAuthForProvider,
    audit_emitter: ?*audit.Emitter = null,
    now_ms: *const fn () i64 = iog.unixMilli,
};

pub const OAuthTokenBody = enum {
    json_with_state,
    form_no_state,
    form_with_state,
};

pub const OAuthParam = struct {
    key: []const u8,
    value: []const u8,
};

pub const OAuthSpec = struct {
    provider: Provider,
    client_id: []const u8,
    /// Google's installed-app client secret. Null for the flows that do not
    /// send one (Anthropic, OpenAI Codex).
    client_secret: ?[]const u8 = null,
    authorize_url: []const u8,
    token_host: []const u8,
    token_path: []const u8,
    default_redirect_uri: []const u8,
    success_redirect_url: ?[]const u8 = null,
    scopes: []const u8,
    refresh_scope: ?[]const u8 = null,
    local_callback_path: []const u8,
    local_redirect_host: []const u8,
    start_action: []const u8,
    complete_action: []const u8,
    api_key_prefix: ?[]const u8 = null,
    token_body: OAuthTokenBody,
    token_accept: ?[]const u8 = null,
    extra_authorize: []const OAuthParam = &.{},
};

pub const OAuthStart = struct {
    url: []u8,
    state: []u8,
    verifier: []u8,

    pub fn deinit(self: *OAuthStart, alloc: std.mem.Allocator) void {
        alloc.free(self.url);
        alloc.free(self.state);
        alloc.free(self.verifier);
        self.* = undefined;
    }
};

pub const OAuthCodeInput = struct {
    code: []u8,
    state: ?[]u8 = null,
    redirect_uri: ?[]u8 = null,

    pub fn deinit(self: *OAuthCodeInput, alloc: std.mem.Allocator) void {
        alloc.free(self.code);
        if (self.state) |s| alloc.free(s);
        if (self.redirect_uri) |u| alloc.free(u);
        self.* = undefined;
    }
};

pub const AuthFile = struct {
    anthropic: ?AuthEntry = null,
    openai: ?AuthEntry = null,
    google: ?AuthEntry = null,
    /// The Cloud Code Assist provider ids carry hyphens in pi's auth.json;
    /// Zig names them with the string-literal field syntax.
    @"google-gemini-cli": ?AuthEntry = null,
    @"google-antigravity": ?AuthEntry = null,
};

pub const OAuthLoginInfo = struct {
    callback_path: []const u8,
    redirect_host: []const u8,
    success_redirect_url: ?[]const u8,
    start_action: []const u8,
    complete_action: []const u8,
};

// ── Re-exports: auth_load ──────────────────────────────────────────────

pub const load = auth_load.load;
pub const loadForProvider = auth_load.loadForProvider;
pub const loadForProviderWithHooks = auth_load.loadForProviderWithHooks;
pub const saveApiKey = auth_load.saveApiKey;
pub const saveApiKeyWithHooks = auth_load.saveApiKeyWithHooks;
pub const listLoggedIn = auth_load.listLoggedIn;
pub const listLoggedInWithHooks = auth_load.listLoggedInWithHooks;
pub const logout = auth_load.logout;
pub const logoutWithHooks = auth_load.logoutWithHooks;

// ── Re-exports: oauth_flow ─────────────────────────────────────────────

pub const oauthLoginInfo = oauth_flow.oauthLoginInfo;
pub const oauthCapable = oauth_flow.oauthCapable;
pub const looksLikeApiKey = oauth_flow.looksLikeApiKey;
pub const beginOAuth = oauth_flow.beginOAuth;
pub const beginOAuthWithRedirect = oauth_flow.beginOAuthWithRedirect;
pub const completeOAuth = oauth_flow.completeOAuth;
pub const completeOAuthWithHooks = oauth_flow.completeOAuthWithHooks;
pub const completeOAuthFromLocalCallback = oauth_flow.completeOAuthFromLocalCallback;
pub const completeOAuthFromLocalCallbackWithHooks = oauth_flow.completeOAuthFromLocalCallbackWithHooks;
pub const parseOAuthInput = oauth_flow.parseOAuthInput;
pub const openBrowser = oauth_flow.openBrowser;
pub const refreshOAuth = oauth_flow.refreshOAuth;
pub const refreshOAuthForProvider = oauth_flow.refreshOAuthForProvider;
pub const refreshOAuthForProviderWithHooks = oauth_flow.refreshOAuthForProviderWithHooks;

test "INT18 the extension-provider state a run sets is put back by its snapshot" {
    const before = extensionProvidersSnapshot();
    defer restoreExtensionProviders(before);
    restoreExtensionProviders(.{ false, false });
    const saved = extensionProvidersSnapshot();
    setExtensionProviderEnabled("google-gemini-cli", true);
    try std.testing.expect(providerEnabled(.google_gemini_cli));
    restoreExtensionProviders(saved);
    try std.testing.expect(!providerEnabled(.google_gemini_cli));
    try std.testing.expect(!providerEnabled(.google_antigravity));
}
