//! The providers the owner's Pi gets from TypeScript extensions (rows P10, P11).
//!
//! pz cannot run a TypeScript extension, so a Pi-profile run loses the two
//! providers the owner's profile registers that way: `provider-nvidia-nim.ts`
//! (P10) and `provider-ollama-cloud.ts` (P11). pz ships them natively: the
//! provider id, the endpoint, the dialect and the credential come from here,
//! and the models come from the profile's own `models.json`, which is pi's
//! catalogue for a Pi-profile run.
//!
//! Pi's own rules for a provider an extension registers are the ones pz
//! follows (`pi-coding-agent/docs/models.md`, "Configure a compatible
//! endpoint"):
//!
//!   * "A `models` entry adds or replaces a model with the same ID on that
//!     provider", so the profile's file names the models of the provider and
//!     their per-model options (the context window, the reply cap, the
//!     thinking flag and the sampling defaults).
//!   * `modelOverrides` "change metadata for an existing built-in or
//!     extension-provided model", so an override id names a model the
//!     provider already has. pz cannot read the extension's own model list,
//!     so an override id is the one name of such a model pz has.
//!
//! The captured inventory (the Pi profile inventory) names the two
//! extensions and nothing else about them: it carries no provider id, no
//! model id, no endpoint, no dialect, no per-model option and no credential
//! name. The facts below are therefore pi 1.4.0's own provider definition for
//! `nvidia` (`pi-ai/dist/providers/nvidia.js` and
//! `pi-ai/dist/env-api-keys.js`, which pi 1.4.0 ships) and pz's own for
//! `ollama-cloud`, which pi 1.4.0 does not ship. A profile's `models.json`
//! may name another endpoint for either provider, and pi's rule for a
//! provider's `baseUrl` ("Also applies to the provider's built-in models")
//! lets it win over the endpoint here.
const std = @import("std");
const models_json = @import("models_json.zig");
const code_assist_defs = @import("code_assist_defs.zig");

/// One model of an extension-provided provider.
///
/// pz has no copy of the extension's model list (the captured inventory
/// carries none), so a model of these providers is the one the profile's own
/// catalogue names. The options below are the ones pi's model schema carries.
pub const Model = struct {
    id: []const u8,
    name: []const u8 = "",
    context_window: u32 = 0,
    max_tokens: u32 = 0,
    reasoning: bool = false,
    images: bool = false,
};

/// A provider the owner's Pi gets from an extension.
pub const Provider = struct {
    /// pi's provider id: the name the models are listed under, and the key
    /// the profile's `auth.json` stores the credential under.
    id: []const u8,
    /// The extension file that registers the provider in the owner's profile.
    /// pz looks for this name in the profile's extensions, the way it looks
    /// for the pinned `todo.ts` and `web.ts`.
    extension: []const u8,
    /// The endpoint the provider answers on.
    base_url: []const u8,
    /// The dialect the provider speaks.
    api: models_json.Api,
    /// The environment variable that holds the provider's key. It becomes the
    /// provider's `apiKey` as a `$VAR` spec, the way a models.json names one.
    api_key_env: []const u8,
    /// pz's own copy of the provider's models. The captured inventory carries
    /// no model list for the two extensions, so this is empty and the models
    /// come from the profile's catalogue. The Cloud Code Assist providers ship
    /// pi-ai's built-in catalogs here.
    models: []const models_json.NativeModel = &.{},
    /// True for a provider whose credential is an OAuth token in the profile's
    /// `auth.json`: storing that credential (or loading the extension) is what
    /// makes its models available, not an environment key.
    auth_enables: bool = false,
};

/// The provider's model catalog as the registry's native-model rows. A
/// comptime function so the table stays a static slice: `nativesFor` hands
/// the rows to a caller that only frees the outer slice.
fn nativeModels(comptime kind: code_assist_defs.Kind) [code_assist_defs.models(kind).len]models_json.NativeModel {
    const source = code_assist_defs.models(kind);
    var out: [source.len]models_json.NativeModel = undefined;
    for (source, 0..) |model, i| out[i] = .{
        .id = model.id,
        .name = model.name,
        .reasoning = model.reasoning,
        .images = model.images,
        .context_window = model.context_window,
        .max_tokens = model.max_tokens,
    };
    return out;
}

const gemini_cli_models = nativeModels(.gemini_cli);
const antigravity_models = nativeModels(.antigravity);

/// The providers the extensions register.
///
/// `nvidia` is pi 1.4.0's own NVIDIA provider: the id, the endpoint and the
/// dialect are the ones `pi-ai/dist/providers/nvidia.js` names, and the
/// credential is the `NVIDIA_API_KEY` of `pi-ai/dist/env-api-keys.js`.
/// `ollama-cloud` is the provider the owner's `provider-ollama-cloud.ts`
/// registers; pi 1.4.0 ships no such provider and the captured inventory
/// names no endpoint for it, so the endpoint and the key variable below are
/// pz's own.
pub const providers = [_]Provider{
    .{
        .id = "nvidia",
        .extension = "provider-nvidia-nim.ts",
        .base_url = "https://integrate.api.nvidia.com/v1",
        .api = .openai_completions,
        .api_key_env = "NVIDIA_API_KEY",
    },
    .{
        .id = "ollama-cloud",
        .extension = "provider-ollama-cloud.ts",
        .base_url = "https://ollama.com/v1",
        .api = .openai_completions,
        .api_key_env = "OLLAMA_API_KEY",
    },
    .{
        .id = "llama-swap",
        .extension = "provider-llama-swap.ts",
        .base_url = "http://127.0.0.1:8080/v1",
        .api = .openai_completions,
        .api_key_env = "LLAMA_SWAP_API_KEY",
    },
    // Rows P08 and P07. pi-ai shipped these built-ins until 0.71.0; the
    // owner's profile still registers them through local extensions, and a
    // Pi profile with an `auth.json` entry for either id enables the provider
    // the way pi's built-in would.
    .{
        .id = "google-gemini-cli",
        .extension = "provider-gemini-cli.ts",
        .base_url = code_assist_defs.defaultEndpoint(.gemini_cli),
        .api = .google_generative_ai,
        .api_key_env = "",
        .models = &gemini_cli_models,
        .auth_enables = true,
    },
    .{
        .id = "google-antigravity",
        .extension = "provider-antigravity.ts",
        .base_url = code_assist_defs.defaultEndpoint(.antigravity),
        .api = .google_generative_ai,
        .api_key_env = "",
        .models = &antigravity_models,
        .auth_enables = true,
    },
};

/// The provider with this id, or null when pz ships none.
pub fn byId(id: []const u8) ?Provider {
    for (providers) |provider| {
        if (std.mem.eql(u8, provider.id, id)) return provider;
    }
    return null;
}

/// The provider the extension file `file_name` registers, or null when the
/// file registers none of pz's.
pub fn byExtension(file_name: []const u8) ?Provider {
    for (providers) |provider| {
        if (std.mem.eql(u8, provider.extension, file_name)) return provider;
    }
    return null;
}

/// True when storing the provider's credential in the profile's `auth.json`
/// is enough to enable it, the way pi's built-in OAuth providers are enabled.
pub fn authEnables(id: []const u8) bool {
    const provider = byId(id) orelse return false;
    return provider.auth_enables;
}

/// The native entries a parsed profile file needs for the providers the
/// profile's extensions register.
///
/// The slice is owned by the caller, who frees it. The ids come from
/// `plugin_enable.Resolved.ext_providers`: the profile's extensions decide
/// which of the providers exist, exactly as they decide which of pi's
/// extension tools pz publishes.
pub fn nativesFor(alloc: std.mem.Allocator, ids: []const []const u8) std.mem.Allocator.Error![]models_json.NativeProvider {
    var out: std.ArrayList(models_json.NativeProvider) = .empty;
    errdefer out.deinit(alloc);
    for (ids) |id| {
        const provider = byId(id) orelse continue;
        try out.append(alloc, .{
            .name = provider.id,
            .base_url = provider.base_url,
            .api = provider.api,
            .api_key_env = provider.api_key_env,
            .models = provider.models,
            .auth_enables = provider.auth_enables,
        });
    }
    return out.toOwnedSlice(alloc);
}

// ── Tests ──────────────────────────────────────────────────────────────

const testing = std.testing;

test "PROVCFG the two extension providers carry a provider id, an endpoint, a dialect and a key" {
    const nvidia = byId("nvidia").?;
    try testing.expectEqualStrings("provider-nvidia-nim.ts", nvidia.extension);
    try testing.expectEqualStrings("https://integrate.api.nvidia.com/v1", nvidia.base_url);
    try testing.expectEqual(models_json.Api.openai_completions, nvidia.api);
    try testing.expectEqualStrings("NVIDIA_API_KEY", nvidia.api_key_env);

    const ollama = byId("ollama-cloud").?;
    try testing.expectEqualStrings("provider-ollama-cloud.ts", ollama.extension);
    try testing.expectEqualStrings("https://ollama.com/v1", ollama.base_url);
    try testing.expectEqual(models_json.Api.openai_completions, ollama.api);
    try testing.expectEqualStrings("OLLAMA_API_KEY", ollama.api_key_env);

    const llama_swap = byId("llama-swap").?;
    try testing.expectEqualStrings("provider-llama-swap.ts", llama_swap.extension);
    try testing.expectEqualStrings("http://127.0.0.1:8080/v1", llama_swap.base_url);
    try testing.expectEqual(models_json.Api.openai_completions, llama_swap.api);
    try testing.expectEqualStrings("LLAMA_SWAP_API_KEY", llama_swap.api_key_env);
    try testing.expectEqualStrings("llama-swap", byExtension("provider-llama-swap.ts").?.id);

    try testing.expect(byId("anthropic") == null);
    try testing.expect(byExtension("todo.ts") == null);
    try testing.expectEqualStrings("nvidia", byExtension("provider-nvidia-nim.ts").?.id);
}

test "PROVCFG nativesFor names only the providers the profile's extensions register" {
    const alloc = testing.allocator;
    const natives = try nativesFor(alloc, &.{ "ollama-cloud" });
    defer alloc.free(natives);
    try testing.expectEqual(@as(usize, 1), natives.len);
    try testing.expectEqualStrings("ollama-cloud", natives[0].name);
    try testing.expectEqualStrings("OLLAMA_API_KEY", natives[0].api_key_env);

    const none = try nativesFor(alloc, &.{});
    defer alloc.free(none);
    try testing.expectEqual(@as(usize, 0), none.len);
}
