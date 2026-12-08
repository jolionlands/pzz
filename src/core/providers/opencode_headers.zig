//! Pi 1.4.0's OpenCode routing header (`pi-ai/dist/providers/opencode-headers.js`)
//! and the `opencode` provider that wraps its apis with it
//! (`pi-ai/dist/providers/opencode.js`).
//!
//! Pi's provider file names the provider `opencode`, the credential
//! `OPENCODE_API_KEY` and four chat dialects (`anthropic-messages`,
//! `google-generative-ai`, `openai-completions`, `openai-responses`) plus
//! the `typesafe-system-one` classifier. It names no endpoint: each of the
//! provider's models carries one.
//!
//! `opencode-headers.js` is the header the provider's apis add before a
//! request goes out: `x-opencode-session`, OpenCode's per-conversation
//! routing header, carrying the session id. A request that already has the
//! header keeps its own value, and a request with no session carries none.
//! `withSessionHeader` is that rule.
const std = @import("std");
const identity = @import("identity.zig");

const Allocator = std.mem.Allocator;

/// pi's provider id (`providers/opencode.js`).
pub const provider_id = "opencode";
/// pi's display name (`name: "OpenCode Zen"`).
pub const provider_name = "OpenCode Zen";
/// pi's endpoint: none. Pi's file names no `baseUrl`, so each of the
/// provider's models carries one.
pub const base_url = "";

/// The chat dialects pi's provider speaks.
pub const dialects = [_][]const u8{ "anthropic-messages", "google-generative-ai", "openai-completions", "openai-responses" };
/// The classifier dialects pi's provider serves
/// (`classifiers: { "typesafe-system-one": typesafeSystemOneApi() }`).
pub const classifier_dialects = [_][]const u8{"typesafe-system-one"};

/// The credential pi reads (`envApiKeyAuth("OpenCode API key", ["OPENCODE_API_KEY"])`).
pub const api_key_env = "OPENCODE_API_KEY";
/// The prompt pi asks for the key (`envApiKeyAuth`'s name).
pub const api_key_label = "OpenCode API key";

/// The routing header pi's file adds (`const OPENCODE_SESSION_HEADER = "x-opencode-session"`).
pub const session_header = "x-opencode-session";

/// The model lists pi ships for the provider: the generated chat and
/// classifier catalogs (`providers/opencode.models.js`).
///
/// Pi builds the lists from `providers/data/opencode.json`; the reference
/// tree pz vendors does not carry the generated data files, so pz names the
/// catalogs and the model pi resolves for the provider
/// (`defaultModelPerProvider`, `core/model-resolver.js`) instead of copying
/// ids it cannot check.
pub const model_catalogs = [_][]const u8{ "OPENCODE_MODELS", "OPENCODE_CLASSIFIER_MODELS" };
/// The model pi resolves by default for the provider (`kimi-k2.6`).
pub const default_model = "kimi-k2.6";

/// Whether pi's provider serves the dialect `id`.
pub fn servesDialect(id: []const u8) bool {
    for (dialects) |dialect| {
        if (std.mem.eql(u8, dialect, id)) return true;
    }
    for (classifier_dialects) |dialect| {
        if (std.mem.eql(u8, dialect, id)) return true;
    }
    return false;
}

/// The headers pi sends for a request to this provider.
///
/// An OpenCode target earns pi's attribution (`utils/identity.js`
/// `getAttributionHeaders`): `x-opencode-client`. The routing header
/// `providers/opencode-headers.js` adds comes next, when the request has a
/// session.
pub fn headers(alloc: Allocator, ident: identity.Identity, session_id: ?[]const u8) Allocator.Error![]const identity.Header {
    const attribution = try identity.getAttributionHeaders(alloc, .{ .provider = provider_id, .base_url = base_url }, ident);
    defer alloc.free(attribution);
    const routing = try sessionHeaders(alloc, session_id);
    defer alloc.free(routing);

    var out: std.ArrayListUnmanaged(identity.Header) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, attribution);
    try out.appendSlice(alloc, routing);
    return out.toOwnedSlice(alloc);
}

/// The routing header of a request with the session `session_id`, or none
/// when the request has no session.
pub fn sessionHeaders(alloc: Allocator, session_id: ?[]const u8) Allocator.Error![]const identity.Header {
    const sid = session_id orelse return alloc.dupe(identity.Header, &.{});
    return alloc.dupe(identity.Header, &.{.{ .name = session_header, .value = sid }});
}

/// The request options pi's wrapper looks at.
pub const Options = struct {
    /// pi's `options.sessionId`.
    session_id: ?[]const u8 = null,
    /// The headers the request already carries.
    headers: []const identity.Header = &.{},
};

/// pi's `hasHeader`: the header list carries a header of that name, whatever
/// its case.
pub fn hasHeader(list: []const identity.Header, name: []const u8) bool {
    for (list) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, name)) return true;
    }
    return false;
}

/// pi's `withSessionHeader`: the options with OpenCode's routing header
/// added.
///
/// The header is added only when the request has a session and does not
/// already carry the header. The returned header list is always the
/// caller's own, so the caller frees it even when the header was not added.
pub fn withSessionHeader(alloc: Allocator, options: Options) Allocator.Error!Options {
    var out: std.ArrayListUnmanaged(identity.Header) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, options.headers);
    if (options.session_id) |session_id| {
        if (!hasHeader(options.headers, session_header)) {
            try out.append(alloc, .{ .name = session_header, .value = session_id });
        }
    }
    return .{ .session_id = options.session_id, .headers = try out.toOwnedSlice(alloc) };
}
