//! The definitions of the two Google Cloud Code Assist providers pi-ai 1.4.0
//! used to ship: `google-gemini-cli` (row P08) and `google-antigravity`
//! (row P07).
//!
//! pi-ai 0.71.0 removed both built-ins (`pi-coding-agent/CHANGELOG.md:2311`,
//! `:2361`), so the 1.4.0 source tree available to this port no longer carries
//! their provider files. This module keeps the facts the port needs in one
//! place so the OAuth flow, the provider extension and the wire client agree:
//! the provider ids, the endpoints, the model catalog and the Cloud Code
//! Assist metadata.
//!
//! The shared Google half of the request is pi-ai's own
//! `api/google-shared.js` (`convertMessages`, `convertTools`,
//! `mapStopReason`) and `api/google-generative-ai.js` (`buildParams`), which
//! pz already ports in `google.zig`. Cloud Code Assist differs in the
//! transport: it wraps that `GenerateContentRequest` in
//! `{model, project, request}` and streams `{response: GenerateContentResponse}`
//! frames.
const std = @import("std");
const identity = @import("identity.zig");

pub const Kind = enum { gemini_cli, antigravity };

/// One model of a Cloud Code Assist provider.
pub const Model = struct {
    id: []const u8,
    name: []const u8,
    context_window: u32,
    max_tokens: u32,
    reasoning: bool = false,
    images: bool = true,
};

/// pi's provider id: the name the models are listed under and the key the
/// profile's `auth.json` stores the credential under.
pub fn id(kind: Kind) []const u8 {
    return switch (kind) {
        .gemini_cli => "google-gemini-cli",
        .antigravity => "google-antigravity",
    };
}

/// The name pi's `/login` provider selector shows.
pub fn displayName(kind: Kind) []const u8 {
    return switch (kind) {
        .gemini_cli => "Google Gemini CLI",
        .antigravity => "Antigravity",
    };
}

/// The extension file that registers the provider in the owner's Pi profile.
pub fn extension(kind: Kind) []const u8 {
    return switch (kind) {
        .gemini_cli => "provider-gemini-cli.ts",
        .antigravity => "provider-antigravity.ts",
    };
}

pub const OAuth = struct {
    client_id: []const u8,
    client_secret: []const u8,
    authorize_url: []const u8,
    token_url: []const u8,
    token_host: []const u8,
    token_path: []const u8,
    redirect_uri: []const u8,
    callback_path: []const u8,
    callback_host: []const u8,
    scopes: []const u8,
};

/// The installed-app OAuth client each provider logs in with, as the Gemini
/// CLI and Antigravity clients carry it. These are public client ids for a
/// desktop application, not a user credential.
pub fn oauth(kind: Kind) OAuth {
    return switch (kind) {
        .gemini_cli => .{
            .client_id = "681255809395-oo8ft2oprdrnp9e3aqf6av3hmdib135j.apps.googleusercontent.com",
            .client_secret = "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",
            .authorize_url = "https://accounts.google.com/o/oauth2/v2/auth",
            .token_url = "https://oauth2.googleapis.com/token",
            .token_host = "oauth2.googleapis.com",
            .token_path = "/token",
            .redirect_uri = "http://localhost:8085/oauth2callback",
            .callback_path = "/oauth2callback",
            .callback_host = "localhost",
            .scopes = "https://www.googleapis.com/auth/cloud-platform " ++
                "https://www.googleapis.com/auth/userinfo.email " ++
                "https://www.googleapis.com/auth/userinfo.profile",
        },
        .antigravity => .{
            .client_id = "1071006060591-tmhssin2h21lcre235vtolojh4g403ep.apps.googleusercontent.com",
            .client_secret = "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",
            .authorize_url = "https://accounts.google.com/o/oauth2/v2/auth",
            .token_url = "https://oauth2.googleapis.com/token",
            .token_host = "oauth2.googleapis.com",
            .token_path = "/token",
            .redirect_uri = "http://localhost:8085/oauth2callback",
            .callback_path = "/oauth2callback",
            .callback_host = "localhost",
            .scopes = "https://www.googleapis.com/auth/cloud-platform " ++
                "https://www.googleapis.com/auth/userinfo.email " ++
                "https://www.googleapis.com/auth/userinfo.profile",
        },
    };
}

/// The Cloud Code Assist hosts, in the order the provider tries them.
///
/// Gemini CLI answers on the production host. Antigravity cascades through
/// the daily and autopush sandboxes before production, the way pi-ai's
/// `google-antigravity` provider did after its 403/404 fallback fix
/// (`pi-coding-agent/CHANGELOG.md:3426`).
pub fn endpoints(kind: Kind) []const []const u8 {
    return switch (kind) {
        .gemini_cli => &.{"https://cloudcode-pa.googleapis.com"},
        .antigravity => &.{
            "https://daily-cloudcode-pa.sandbox.googleapis.com",
            "https://autopush-cloudcode-pa.sandbox.googleapis.com",
            "https://cloudcode-pa.googleapis.com",
        },
    };
}

pub fn defaultEndpoint(kind: Kind) []const u8 {
    return endpoints(kind)[0];
}

/// The Cloud Code Assist route tails. The base host carries them verbatim.
pub const load_code_assist_path = "/v1internal:loadCodeAssist";
pub const onboard_user_path = "/v1internal:onboardUser";
pub const stream_generate_path = "/v1internal:streamGenerateContent";

/// The metadata both providers send with project discovery and onboarding.
pub fn pluginType(kind: Kind) []const u8 {
    return switch (kind) {
        .gemini_cli => "GEMINI",
        .antigravity => "ANTIGRAVITY",
    };
}

pub const ide_type = "IDE_UNSPECIFIED";
pub const platform = "PLATFORM_UNSPECIFIED";

/// The tier Cloud Code Assist onboards a user into when the discovery
/// response names none.
pub const default_tier_id = "free-tier";

// ── Model catalog ───────────────────────────────────────────────────────

/// Gemini CLI's Cloud Code Assist models. `gemini-3.1-flash-lite-preview`
/// is present because pi 1.4.0's changelog records adding it to the built-in
/// `google-gemini-cli` lists (`pi-coding-agent/CHANGELOG.md:2543`); the
/// 3.1 Pro entry is the one `pi-coding-agent/CHANGELOG.md:3536` records.
const gemini_cli_models = [_]Model{
    .{ .id = "gemini-3.1-pro-preview", .name = "Gemini 3.1 Pro Preview", .context_window = 1_048_576, .max_tokens = 65_536, .reasoning = true },
    .{ .id = "gemini-3.1-flash-lite-preview", .name = "Gemini 3.1 Flash Lite Preview", .context_window = 1_048_576, .max_tokens = 65_536, .reasoning = true },
    .{ .id = "gemini-3-pro-preview", .name = "Gemini 3 Pro Preview", .context_window = 1_048_576, .max_tokens = 65_536, .reasoning = true },
    .{ .id = "gemini-3-flash-preview", .name = "Gemini 3 Flash Preview", .context_window = 1_048_576, .max_tokens = 65_536, .reasoning = true },
    .{ .id = "gemini-2.5-pro", .name = "Gemini 2.5 Pro", .context_window = 1_048_576, .max_tokens = 65_536, .reasoning = true },
    .{ .id = "gemini-2.5-flash", .name = "Gemini 2.5 Flash", .context_window = 1_048_576, .max_tokens = 65_536, .reasoning = true },
    .{ .id = "gemini-2.5-flash-lite", .name = "Gemini 2.5 Flash Lite", .context_window = 1_048_576, .max_tokens = 65_536, .reasoning = true },
};

/// Antigravity's catalog: Gemini 3.x, the Claude models behind the sandbox,
/// and GPT-OSS. The Claude entries follow the changelog's `claude-sonnet-4-6`
/// addition (`:3381`) and the `claude-opus-4-6-thinking` catalog entry
/// (`:3580`); the GPT-OSS entry is the model the provider announcement names
/// (`:5645`).
const antigravity_models = [_]Model{
    .{ .id = "gemini-3.1-pro-preview", .name = "Gemini 3.1 Pro Preview", .context_window = 1_048_576, .max_tokens = 65_536, .reasoning = true },
    .{ .id = "gemini-3-pro-preview", .name = "Gemini 3 Pro Preview", .context_window = 1_048_576, .max_tokens = 65_536, .reasoning = true },
    .{ .id = "gemini-3-flash-preview", .name = "Gemini 3 Flash Preview", .context_window = 1_048_576, .max_tokens = 65_536, .reasoning = true },
    .{ .id = "claude-sonnet-4-6", .name = "Claude Sonnet 4.6", .context_window = 200_000, .max_tokens = 64_000, .reasoning = true },
    .{ .id = "claude-opus-4-6-thinking", .name = "Claude Opus 4.6 Thinking", .context_window = 200_000, .max_tokens = 64_000, .reasoning = true },
    .{ .id = "claude-opus-4-5-thinking", .name = "Claude Opus 4.5 Thinking", .context_window = 200_000, .max_tokens = 64_000, .reasoning = true },
    .{ .id = "gpt-oss-120b-medium", .name = "GPT-OSS 120B (Medium)", .context_window = 131_072, .max_tokens = 32_768, .reasoning = true, .images = false },
};

pub fn models(kind: Kind) []const Model {
    return switch (kind) {
        .gemini_cli => &gemini_cli_models,
        .antigravity => &antigravity_models,
    };
}

pub fn findModel(kind: Kind, model_id: []const u8) ?Model {
    for (models(kind)) |model| {
        if (std.mem.eql(u8, model.id, model_id)) return model;
    }
    return null;
}

pub fn defaultModel(kind: Kind) Model {
    return models(kind)[0];
}

// ── Headers ─────────────────────────────────────────────────────────────

/// pi-ai's default Antigravity user-agent version
/// (`pi-coding-agent/CHANGELOG.md:3981` documents
/// `PI_AI_ANTIGRAVITY_VERSION`); `1.21.9` is the default
/// `pi-coding-agent/CHANGELOG.md:2812` records.
pub const antigravity_user_agent_version = "1.21.9";

/// The version the Gemini CLI client identifies itself with.
pub const gemini_cli_user_agent_version = "1.0.0";

/// `User-Agent` for a provider request. Gemini CLI names its own product and
/// host; Antigravity's version is the one `PI_AI_ANTIGRAVITY_VERSION`
/// overrides.
pub fn userAgent(alloc: std.mem.Allocator, kind: Kind, env: ?[]const u8) ![]u8 {
    return switch (kind) {
        .gemini_cli => std.fmt.allocPrint(alloc, "GeminiCLI/{s} ({s}; {s})", .{
            gemini_cli_user_agent_version,
            identity.platformDescription(),
            identity.archDescription(),
        }),
        .antigravity => {
            const version = env orelse antigravity_user_agent_version;
            return std.fmt.allocPrint(alloc, "Antigravity/{s}", .{version});
        },
    };
}

/// `X-Goog-Api-Client`: the Google API client library name the Cloud Code
/// Assist clients announce.
pub fn apiClient(_: Kind) []const u8 {
    return "gl-node/22.17.0";
}

const testing = std.testing;

test "P08 defs: gemini-cli id, extension, endpoint, OAuth and models" {
    const kind: Kind = .gemini_cli;
    try testing.expectEqualStrings("google-gemini-cli", id(kind));
    try testing.expectEqualStrings("provider-gemini-cli.ts", extension(kind));
    try testing.expectEqualStrings("https://cloudcode-pa.googleapis.com", defaultEndpoint(kind));
    const oauth_def = oauth(kind);
    try testing.expectEqualStrings("oauth2.googleapis.com", oauth_def.token_host);
    try testing.expectEqualStrings("/token", oauth_def.token_path);
    try testing.expect(std.mem.indexOf(u8, oauth_def.scopes, "auth/cloud-platform") != null);
    try testing.expect(findModel(kind, "gemini-3.1-flash-lite-preview") != null);
    try testing.expectEqualStrings("gemini-3.1-pro-preview", defaultModel(kind).id);
}

test "P07 defs: antigravity cascades and names its models" {
    const kind: Kind = .antigravity;
    try testing.expectEqualStrings("google-antigravity", id(kind));
    try testing.expectEqualStrings("provider-antigravity.ts", extension(kind));
    const hosts = endpoints(kind);
    try testing.expectEqual(@as(usize, 3), hosts.len);
    try testing.expectEqualStrings("https://daily-cloudcode-pa.sandbox.googleapis.com", hosts[0]);
    try testing.expectEqualStrings("https://autopush-cloudcode-pa.sandbox.googleapis.com", hosts[1]);
    try testing.expectEqualStrings("https://cloudcode-pa.googleapis.com", hosts[2]);
    try testing.expect(findModel(kind, "claude-sonnet-4-6") != null);
    try testing.expect(findModel(kind, "claude-opus-4-6-thinking") != null);
    try testing.expect(findModel(kind, "gpt-oss-120b-medium") != null);
    try testing.expectEqualStrings("ANTIGRAVITY", pluginType(kind));
}
