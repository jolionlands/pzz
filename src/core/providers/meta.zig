//! Pi 1.4.0's `meta` provider (`pi-ai/dist/providers/meta.js`).
//!
//! Pi's file names the provider `meta`, the endpoint
//! `https://api.meta.ai/v1`, the credential `META_API_KEY` and one dialect:
//! the Responses API (`openAIResponsesApi()`). Its model list is pi's
//! generated catalog `META_MODELS`.
//!
//! What pz models here is the provider's identity: the endpoint, the
//! dialect, the credential, the headers the provider sends and the model
//! list. The request itself is pi's Responses request, which pz writes with
//! its own Responses writer (`openai_responses.zig`, P-20).
//!
//! Not modelled: the OAuth flow pi's file offers (`lazyOAuth`, "Meta (Muse
//! subscription)") and the Muse subscription credential behind it. The API
//! key is the credential pz reads.
const std = @import("std");
const identity = @import("identity.zig");

const Allocator = std.mem.Allocator;

/// pi's provider id (`providers/meta.js`).
pub const provider_id = "meta";
/// pi's display name (`name: "Meta"`).
pub const provider_name = "Meta";
/// pi's endpoint (`baseUrl: "https://api.meta.ai/v1"`).
pub const base_url = "https://api.meta.ai/v1";

/// The dialect pi's provider speaks (`api: openAIResponsesApi()`).
pub const dialects = [_][]const u8{"openai-responses"};
/// The classifier dialects pi's provider serves: none.
pub const classifier_dialects = [_][]const u8{};

/// The credential pi reads (`envApiKeyAuth("Meta Model API key", ["META_API_KEY"])`).
pub const api_key_env = "META_API_KEY";
/// The prompt pi asks for the key (`envApiKeyAuth`'s name).
pub const api_key_label = "Meta Model API key";

/// The model lists pi ships for the provider: the generated catalog
/// `META_MODELS` (`providers/meta.models.js`).
///
/// Pi builds the list from `providers/data/meta.json`; the reference tree pz
/// vendors does not carry the generated data files, so pz names the catalog
/// and the model pi resolves for the provider
/// (`defaultModelPerProvider`, `core/model-resolver.js`) instead of copying
/// ids it cannot check.
pub const model_catalogs = [_][]const u8{"META_MODELS"};
/// The model pi resolves by default for the provider (`muse-spark-1.3`).
pub const default_model = "muse-spark-1.3";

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
/// Pi's `meta` provider sends none of its own: the request carries the
/// dialect's headers and pi's client identity (`utils/identity.js`), and
/// the identity has no attribution rule for this provider.
pub fn headers(alloc: Allocator, ident: identity.Identity, session_id: ?[]const u8) Allocator.Error![]const identity.Header {
    _ = ident;
    _ = session_id;
    return alloc.dupe(identity.Header, &.{});
}
