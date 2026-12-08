//! The built-in providers' models, as a Pi profile sees them (decision D-8).
//!
//! pi's model catalog is `pi-ai/providers/*.models.js` merged with the agent
//! directory's `models.json`, and a provider is *available* when its auth
//! check passes (`ModelRuntime.getAvailableSnapshot`: a credential in
//! `auth.json`, pz's own store, or the environment). A Pi profile therefore
//! lists the built-in models of every provider it has a credential for, and a
//! run that names no model takes pi's first available one
//! (`core/model-resolver.js` `findInitialModel`): the first available provider
//! with credentials, then that provider's default model.
//!
//! pz has no copy of pi-ai's catalog, so this table is pz's own built-in
//! catalog: the model ids the built-in clients call, in the order the model
//! cycle uses, with the facts `--list-models` prints. `default` marks the
//! model pi's `defaultModelPerProvider` names for that provider — pi names one
//! default per provider, and a provider's first model is its default when the
//! table has no entry for it.

const std = @import("std");
const google = @import("../core/providers/google.zig");

pub const Model = struct {
    provider: []const u8,
    id: []const u8,
    name: []const u8 = "",
    context_window: u32 = 0,
    max_tokens: u32 = 0,
    reasoning: bool = false,
    images: bool = false,
    /// pi's `defaultModelPerProvider` entry for this provider.
    default: bool = false,
};

/// pz's built-in catalog, provider by provider, in the order a run takes them
/// (`defaultModelPerProvider`'s key order for pz's built-in providers).
pub const models = [_]Model{
    // ── Anthropic ────────────────────────────────────────────────────────
    // `runtime.default_model` and the model cycle a Pi-profile run uses.
    .{ .provider = "anthropic", .id = "claude-opus-4-6", .context_window = 200_000, .max_tokens = 16_384, .reasoning = true, .images = true, .default = true },
    .{ .provider = "anthropic", .id = "claude-sonnet-4-5", .context_window = 200_000, .max_tokens = 16_384, .reasoning = true, .images = true },
    .{ .provider = "anthropic", .id = "claude-haiku-4-5-20251001", .context_window = 200_000, .max_tokens = 16_384, .images = true },
    // ── OpenAI ───────────────────────────────────────────────────────────
    // pi's `defaultModelPerProvider.openai`.
    .{ .provider = "openai", .id = "gpt-5", .context_window = 400_000, .max_tokens = 128_000, .reasoning = true, .images = true, .default = true },
    .{ .provider = "openai", .id = "gpt-4o", .context_window = 128_000, .max_tokens = 16_384, .images = true },
    .{ .provider = "openai", .id = "o3", .context_window = 200_000, .max_tokens = 100_000, .reasoning = true, .images = true },
    // ── Google ───────────────────────────────────────────────────────────
    // The models `core/providers/google.zig` ships facts for.
    .{ .provider = "google", .id = google.builtin_models[0].id, .name = google.builtin_models[0].name, .context_window = google.builtin_models[0].ctx_win, .max_tokens = google.builtin_models[0].max_tokens, .reasoning = google.builtin_models[0].thinking, .images = true, .default = true },
    .{ .provider = "google", .id = google.builtin_models[1].id, .name = google.builtin_models[1].name, .context_window = google.builtin_models[1].ctx_win, .max_tokens = google.builtin_models[1].max_tokens, .reasoning = google.builtin_models[1].thinking, .images = true },
    .{ .provider = "google", .id = google.builtin_models[2].id, .name = google.builtin_models[2].name, .context_window = google.builtin_models[2].ctx_win, .max_tokens = google.builtin_models[2].max_tokens, .reasoning = google.builtin_models[2].thinking, .images = true },
};

/// True when `provider` appears in the catalog.
pub fn hasProvider(provider: []const u8) bool {
    for (models) |m| {
        if (std.ascii.eqlIgnoreCase(m.provider, provider)) return true;
    }
    return false;
}

/// pi's first available model (`model-resolver.js` `findInitialModel` step 3)
/// over the built-in catalog: the first provider the caller has a credential
/// for, then that provider's default model, then its first model.
///
/// `credentialed` names the providers with a credential; `only` restricts the
/// search to one provider when `--provider` named it. Null when no provider of
/// the catalog is credentialed.
pub fn defaultModel(credentialed: []const []const u8, only: ?[]const u8) ?Model {
    // The provider order is `defaultModelPerProvider`'s: the catalog's own
    // order, by first appearance of each provider.
    for (models, 0..) |m, i| {
        var seen_earlier = false;
        for (models[0..i]) |prev| {
            if (std.mem.eql(u8, prev.provider, m.provider)) {
                seen_earlier = true;
                break;
            }
        }
        if (seen_earlier) continue;
        if (only) |want| if (!std.ascii.eqlIgnoreCase(want, m.provider)) continue;
        if (!credentialedFor(credentialed, m.provider)) continue;
        for (models) |candidate| {
            if (!std.mem.eql(u8, candidate.provider, m.provider)) continue;
            if (candidate.default) return candidate;
        }
        for (models) |candidate| {
            if (std.mem.eql(u8, candidate.provider, m.provider)) return candidate;
        }
    }
    return null;
}

fn credentialedFor(credentialed: []const []const u8, provider: []const u8) bool {
    for (credentialed) |name| {
        if (std.ascii.eqlIgnoreCase(name, provider)) return true;
    }
    return false;
}

// ── Tests ──────────────────────────────────────────────────────────────

const testing = std.testing;

test "the built-in catalog names one default per provider" {
    const providers = [_][]const u8{ "anthropic", "openai", "google" };
    for (providers) |provider| {
        var defaults: usize = 0;
        for (models) |m| {
            if (!std.mem.eql(u8, m.provider, provider)) continue;
            if (m.default) defaults += 1;
        }
        try testing.expectEqual(@as(usize, 1), defaults);
    }
    try testing.expect(hasProvider("anthropic"));
    try testing.expect(hasProvider("openai"));
    try testing.expect(hasProvider("google"));
    try testing.expect(!hasProvider("hub"));
}

test "a provider's default model follows pi's findInitialModel order" {
    // No credential: no model.
    try testing.expect(defaultModel(&.{}, null) == null);
    // One credentialed provider: its default, whichever it is.
    const anthropic = defaultModel(&.{"anthropic"}, null) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("claude-opus-4-6", anthropic.id);
    const google_only = defaultModel(&.{"google"}, null) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("gemini-2.5-pro", google_only.id);
    // Several: the first provider in pi's `defaultModelPerProvider` order,
    // which for pz's built-ins is anthropic, then openai, then google.
    const first = defaultModel(&.{ "google", "openai", "anthropic" }, null) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("anthropic", first.provider);
    // `--provider` restricts the choice to one provider.
    const named = defaultModel(&.{ "anthropic", "google" }, "google") orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("google", named.provider);
    try testing.expect(defaultModel(&.{"anthropic"}, "google") == null);
    // A credential for a provider pz has no built-in model for names nothing.
    try testing.expect(defaultModel(&.{"hub"}, null) == null);
}
