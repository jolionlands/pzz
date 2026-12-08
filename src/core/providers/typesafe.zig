//! Pi 1.4.0's `typesafe` provider (`pi-ai/dist/providers/typesafe.js`).
//!
//! Pi's file names the provider `typesafe`, the credential
//! `TYPESAFE_API_KEY` and one classifier dialect, `typesafe-system-one`
//! (`classifiers: { "typesafe-system-one": typesafeSystemOneApi() }`). It
//! names no endpoint: the classifier api brings its own. Its model list is
//! pi's generated catalog `TYPESAFE_CLASSIFIER_MODELS`.
//!
//! What pz models here is the provider's identity: the dialect, the
//! credential, the headers the provider sends and the model list. The
//! classifier request itself is P-30a's (`system_one.zig`).
const std = @import("std");
const identity = @import("identity.zig");

const Allocator = std.mem.Allocator;

/// pi's provider id (`providers/typesafe.js`).
pub const provider_id = "typesafe";
/// pi's display name (`name: "TypeSafe"`).
pub const provider_name = "TypeSafe";
/// pi's endpoint: none. Pi's file names no `baseUrl`, so the classifier api
/// brings its own.
pub const base_url = "";

/// The chat dialects pi's provider speaks: none. The provider serves
/// TypeSafe's System One protocol as a classifier.
pub const dialects = [_][]const u8{};
/// The classifier dialects pi's provider serves.
pub const classifier_dialects = [_][]const u8{"typesafe-system-one"};

/// The credential pi reads (`envApiKeyAuth("TypeSafe API key", ["TYPESAFE_API_KEY"])`).
pub const api_key_env = "TYPESAFE_API_KEY";
/// The prompt pi asks for the key (`envApiKeyAuth`'s name).
pub const api_key_label = "TypeSafe API key";

/// The model lists pi ships for the provider: the generated classifier
/// catalog `TYPESAFE_CLASSIFIER_MODELS` (`providers/typesafe.models.js`).
///
/// The provider has no chat model, so pi resolves no default chat model for
/// it (`defaultModelPerProvider` names no `typesafe` row).
pub const model_catalogs = [_][]const u8{"TYPESAFE_CLASSIFIER_MODELS"};
/// The model pi resolves by default for the provider: none.
pub const default_model = "";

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
/// Pi's `typesafe` provider sends none of its own: the request carries the
/// classifier api's headers and pi's client identity (`utils/identity.js`),
/// and the identity has no attribution rule for this provider.
pub fn headers(alloc: Allocator, ident: identity.Identity, session_id: ?[]const u8) Allocator.Error![]const identity.Header {
    _ = ident;
    _ = session_id;
    return alloc.dupe(identity.Header, &.{});
}
