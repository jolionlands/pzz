//! Pi 1.4.0's `openrouter` provider (`pi-ai/dist/providers/openrouter.js`)
//! and its price conversion (`pi-ai/dist/providers/openrouter-api.js`).
//!
//! Pi's provider file names the provider `openrouter`, the endpoint
//! `https://openrouter.ai/api/v1`, the credential `OPENROUTER_API_KEY` and
//! two chat dialects (`anthropic-messages`, `openai-completions`) plus the
//! `typesafe-system-one` classifier. Its model list is pi's three generated
//! catalogs.
//!
//! `openrouter-api.js` is the price conversion: OpenRouter reports dollars
//! per token, pi counts dollars per million tokens, and a router model such
//! as `openrouter/auto` reports -1 for a price that depends on the model it
//! picks. `cost` is that conversion, over pz's own `models_json.Cost`.
//!
//! Not modelled: the OAuth flow pi's file offers (`lazyOAuth`,
//! "OpenRouter OAuth"), the images api (`images: { "openrouter-images": ... }`)
//! and `personalizeOpenRouterCatalog`, which asks OpenRouter for the key's
//! own model list.
const std = @import("std");
const identity = @import("identity.zig");
const models_json = @import("models_json.zig");

const Allocator = std.mem.Allocator;

/// pi's provider id (`providers/openrouter.js`).
pub const provider_id = "openrouter";
/// pi's display name (`name: "OpenRouter"`).
pub const provider_name = "OpenRouter";
/// pi's endpoint (`const OPENROUTER_BASE_URL = "https://openrouter.ai/api/v1"`).
pub const base_url = "https://openrouter.ai/api/v1";

/// The chat dialects pi's provider speaks.
pub const dialects = [_][]const u8{ "anthropic-messages", "openai-completions" };
/// The classifier dialects pi's provider serves
/// (`classifiers: { "typesafe-system-one": typesafeSystemOneApi() }`).
pub const classifier_dialects = [_][]const u8{"typesafe-system-one"};

/// The credential pi reads (`envApiKeyAuth("OpenRouter API key", ["OPENROUTER_API_KEY"])`).
pub const api_key_env = "OPENROUTER_API_KEY";
/// The prompt pi asks for the key (`envApiKeyAuth`'s name).
pub const api_key_label = "OpenRouter API key";

/// The model lists pi ships for the provider: the three generated catalogs
/// (`providers/openrouter.models.js`).
///
/// Pi builds the lists from `providers/data/openrouter.json`; the reference
/// tree pz vendors does not carry the generated data files, so pz names the
/// catalogs and the model pi resolves for the provider
/// (`defaultModelPerProvider`, `core/model-resolver.js`) instead of copying
/// ids it cannot check.
pub const model_catalogs = [_][]const u8{ "OPENROUTER_MODELS", "OPENROUTER_IMAGE_MODELS", "OPENROUTER_CLASSIFIER_MODELS" };
/// The model pi resolves by default for the provider (`moonshotai/kimi-k2.6`).
pub const default_model = "moonshotai/kimi-k2.6";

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
/// An OpenRouter target earns pi's attribution (`utils/identity.js`
/// `getAttributionHeaders`): `HTTP-Referer`, `X-OpenRouter-Title` and, when
/// the attribution names categories, `X-OpenRouter-Categories`.
pub fn headers(alloc: Allocator, ident: identity.Identity, session_id: ?[]const u8) Allocator.Error![]const identity.Header {
    _ = session_id;
    return identity.getAttributionHeaders(alloc, .{ .provider = provider_id, .base_url = base_url }, ident);
}

// ── The price conversion (`providers/openrouter-api.js`) ───────────────

/// OpenRouter's prices for one model, in dollars per token.
///
/// The names are OpenRouter's own (`GET /models/user`: `pricing.prompt`,
/// `pricing.completion`, `pricing.input_cache_read`,
/// `pricing.input_cache_write`). A price that is not a number takes the
/// fallback, the way pi's `Number.parseFloat` reads a missing or unparsable
/// price as NaN.
pub const Pricing = struct {
    prompt: ?f64 = null,
    completion: ?f64 = null,
    input_cache_read: ?f64 = null,
    input_cache_write: ?f64 = null,
    /// The prompt-length tiers (`pricing.overrides`).
    overrides: []const Override = &.{},
};

/// One prompt-length tier of OpenRouter's prices.
pub const Override = struct {
    /// `min_prompt_tokens`: the tier starts above this many input tokens.
    /// An override without one is not a tier.
    min_prompt_tokens: ?u64 = null,
    /// `utc_start`, `utc_end` and `utc_days`: a time-of-day override. Pi
    /// skips these, because its cost model cannot express them.
    utc_start: ?[]const u8 = null,
    utc_end: ?[]const u8 = null,
    utc_days: ?[]const u8 = null,
    prompt: ?f64 = null,
    completion: ?f64 = null,
    input_cache_read: ?f64 = null,
    input_cache_write: ?f64 = null,
};

/// pi-ai 1.4.0 `openRouterCost` (`providers/openrouter-api.js`): OpenRouter's
/// dollars per token become pi's dollars per million tokens.
///
/// A missing, invalid or negative price takes the fallback: 0 for a base
/// price, and the base price for a rate a tier does not list. A tier is an
/// override with a prompt length and no time-of-day window.
pub fn cost(alloc: Allocator, pricing: Pricing) Allocator.Error!models_json.Cost {
    const base = models_json.CostRates{
        .input = perMillion(pricing.prompt, 0),
        .output = perMillion(pricing.completion, 0),
        .cache_read = perMillion(pricing.input_cache_read, 0),
        .cache_write = perMillion(pricing.input_cache_write, 0),
    };

    var tiers: std.ArrayListUnmanaged(models_json.CostTier) = .empty;
    errdefer tiers.deinit(alloc);
    for (pricing.overrides) |override| {
        const above = override.min_prompt_tokens orelse continue;
        if (override.utc_start != null or override.utc_end != null or override.utc_days != null) continue;
        try tiers.append(alloc, .{
            .input_tokens_above = above,
            .rates = .{
                .input = perMillion(override.prompt, base.input),
                .output = perMillion(override.completion, base.output),
                .cache_read = perMillion(override.input_cache_read, base.cache_read),
                .cache_write = perMillion(override.input_cache_write, base.cache_write),
            },
        });
    }
    return .{ .rates = base, .tiers = try tiers.toOwnedSlice(alloc) };
}

/// pi's `perMillion`: one dollars-per-token price as dollars per million
/// tokens.
///
/// A missing price (pi reads `value ?? ""`, which parses as NaN) and a
/// negative price take the fallback; OpenRouter reports -1 for a router
/// model whose price depends on the model it picks.
fn perMillion(value: ?f64, fallback: f64) f64 {
    const per_token = value orelse return fallback;
    if (!(per_token >= 0)) return fallback;
    return roundToSix(per_token * 1_000_000);
}

/// pi's `Number((value).toFixed(6))`: the number rounded to six decimal
/// places.
fn roundToSix(value: f64) f64 {
    if (!std.math.isFinite(value)) return value;
    const scaled = value * 1_000_000;
    if (!std.math.isFinite(scaled)) return value;
    return @round(scaled) / 1_000_000;
}
