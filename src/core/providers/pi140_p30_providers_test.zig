//! P-30b: pi 1.4.0's new built-in providers.
//!
//! The provider files pi 1.4.0 added - `providers/meta.js`,
//! `providers/typesafe.js`, `providers/openrouter-api.js` (with the
//! `openrouter` provider that uses it) and `providers/opencode-headers.js`
//! (with the `opencode` provider that wraps its apis with it) - and the
//! `kimi-coding` provider, whose dialect and endpoint pi 1.4.0 moved.
//!
//! Every test checks pz's provider against Pi's own file: the endpoint, the
//! dialect, the headers the provider sends, the credential it reads and the
//! model list it ships.
const std = @import("std");
const testing = std.testing;
const models_json = @import("models_json.zig");
const identity = @import("identity.zig");
const provider_registry = @import("../providers.zig");

const meta = @import("meta.zig");
const typesafe = @import("typesafe.zig");
const openrouter = @import("openrouter_api.zig");
const opencode = @import("opencode_headers.zig");

test "PI140-P30-providers-meta: the meta provider is pi's, at pi's endpoint, over pi's dialect" {
    // `providers/meta.js`: `id`, `name`, `baseUrl`.
    try testing.expectEqualStrings("meta", meta.provider_id);
    try testing.expectEqualStrings("Meta", meta.provider_name);
    try testing.expectEqualStrings("https://api.meta.ai/v1", meta.base_url);

    // `api: openAIResponsesApi()`: one dialect, the Responses API.
    try testing.expectEqual(@as(usize, 1), meta.dialects.len);
    try testing.expectEqualStrings("openai-responses", meta.dialects[0]);
    try testing.expect(meta.servesDialect("openai-responses"));
    try testing.expect(!meta.servesDialect("openai-completions"));
    try testing.expect(!meta.servesDialect("anthropic-messages"));
    // The dialect is one pz's registry knows by pi's own id.
    try testing.expectEqual(models_json.Api.openai_responses, models_json.dialectForId("openai-responses").?);

    // `envApiKeyAuth("Meta Model API key", ["META_API_KEY"])`.
    try testing.expectEqualStrings("META_API_KEY", meta.api_key_env);
    try testing.expectEqualStrings("Meta Model API key", meta.api_key_label);

    // The model list: pi's generated catalog `META_MODELS`, and the model pi
    // resolves by default for the provider (`defaultModelPerProvider`).
    try testing.expectEqual(@as(usize, 1), meta.model_catalogs.len);
    try testing.expectEqualStrings("META_MODELS", meta.model_catalogs[0]);
    try testing.expectEqualStrings("muse-spark-1.3", meta.default_model);

    // The headers: pi's meta provider sends none of its own.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const headers = try meta.headers(arena.allocator(), identity.pi_client_identity, "sess-1");
    try testing.expectEqual(@as(usize, 0), headers.len);

    // The provider registry exports the module.
    try testing.expect(@hasDecl(provider_registry, "meta"));
    try testing.expectEqualStrings(meta.provider_id, provider_registry.meta.provider_id);
}

test "PI140-P30-providers-typesafe: the typesafe provider is pi's classifier provider" {
    // `providers/typesafe.js`: `id`, `name`.
    try testing.expectEqualStrings("typesafe", typesafe.provider_id);
    try testing.expectEqualStrings("TypeSafe", typesafe.provider_name);
    // pi names no `baseUrl`: the classifier api brings its own endpoint.
    try testing.expectEqualStrings("", typesafe.base_url);

    // `classifiers: { "typesafe-system-one": typesafeSystemOneApi() }`: the
    // provider serves no chat dialect at all.
    try testing.expectEqual(@as(usize, 0), typesafe.dialects.len);
    try testing.expectEqual(@as(usize, 1), typesafe.classifier_dialects.len);
    try testing.expectEqualStrings("typesafe-system-one", typesafe.classifier_dialects[0]);
    try testing.expect(typesafe.servesDialect("typesafe-system-one"));
    try testing.expect(!typesafe.servesDialect("openai-completions"));
    try testing.expectEqual(models_json.Api.system_one, models_json.dialectForId("typesafe-system-one").?);

    // `envApiKeyAuth("TypeSafe API key", ["TYPESAFE_API_KEY"])`.
    try testing.expectEqualStrings("TYPESAFE_API_KEY", typesafe.api_key_env);
    try testing.expectEqualStrings("TypeSafe API key", typesafe.api_key_label);

    // The model list: pi's classifier catalog. The provider has no chat
    // model, so pi resolves no default one for it.
    try testing.expectEqual(@as(usize, 1), typesafe.model_catalogs.len);
    try testing.expectEqualStrings("TYPESAFE_CLASSIFIER_MODELS", typesafe.model_catalogs[0]);
    try testing.expectEqualStrings("", typesafe.default_model);

    // The headers: none of its own.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const headers = try typesafe.headers(arena.allocator(), identity.pi_client_identity, "sess-1");
    try testing.expectEqual(@as(usize, 0), headers.len);

    try testing.expect(@hasDecl(provider_registry, "typesafe"));
    try testing.expectEqualStrings(typesafe.provider_id, provider_registry.typesafe.provider_id);
}

test "PI140-P30-providers-openrouter: the openrouter provider is pi's, at pi's endpoint, over pi's dialects" {
    // `providers/openrouter.js`: `id`, `name`, and
    // `const OPENROUTER_BASE_URL = "https://openrouter.ai/api/v1"`.
    try testing.expectEqualStrings("openrouter", openrouter.provider_id);
    try testing.expectEqualStrings("OpenRouter", openrouter.provider_name);
    try testing.expectEqualStrings("https://openrouter.ai/api/v1", openrouter.base_url);

    // `api: { "anthropic-messages": ..., "openai-completions": ... }`.
    try testing.expectEqual(@as(usize, 2), openrouter.dialects.len);
    try testing.expectEqualStrings("anthropic-messages", openrouter.dialects[0]);
    try testing.expectEqualStrings("openai-completions", openrouter.dialects[1]);
    try testing.expect(openrouter.servesDialect("anthropic-messages"));
    try testing.expect(openrouter.servesDialect("openai-completions"));
    try testing.expect(!openrouter.servesDialect("openai-responses"));
    // `classifiers: { "typesafe-system-one": ... }`.
    try testing.expectEqual(@as(usize, 1), openrouter.classifier_dialects.len);
    try testing.expectEqualStrings("typesafe-system-one", openrouter.classifier_dialects[0]);

    // `envApiKeyAuth("OpenRouter API key", ["OPENROUTER_API_KEY"])`.
    try testing.expectEqualStrings("OPENROUTER_API_KEY", openrouter.api_key_env);
    try testing.expectEqualStrings("OpenRouter API key", openrouter.api_key_label);

    // The headers pi sends for an OpenRouter target (`utils/identity.js`):
    // the attribution, with the categories pi's own attribution names.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const headers = try openrouter.headers(arena.allocator(), identity.pi_client_identity, null);
    try testing.expectEqual(@as(usize, 3), headers.len);
    try testing.expectEqualStrings("HTTP-Referer", headers[0].name);
    try testing.expectEqualStrings("https://pi.dev", headers[0].value);
    try testing.expectEqualStrings("X-OpenRouter-Title", headers[1].name);
    try testing.expectEqualStrings("pi", headers[1].value);
    try testing.expectEqualStrings("X-OpenRouter-Categories", headers[2].name);
    try testing.expectEqualStrings("cli-agent", headers[2].value);

    // The model list: pi's three catalogs, and the model pi resolves by
    // default for the provider.
    try testing.expectEqual(@as(usize, 3), openrouter.model_catalogs.len);
    try testing.expectEqualStrings("OPENROUTER_MODELS", openrouter.model_catalogs[0]);
    try testing.expectEqualStrings("OPENROUTER_IMAGE_MODELS", openrouter.model_catalogs[1]);
    try testing.expectEqualStrings("OPENROUTER_CLASSIFIER_MODELS", openrouter.model_catalogs[2]);
    try testing.expectEqualStrings("moonshotai/kimi-k2.6", openrouter.default_model);

    try testing.expect(@hasDecl(provider_registry, "openrouter_api"));
    try testing.expectEqualStrings(openrouter.provider_id, provider_registry.openrouter_api.provider_id);
}

test "PI140-P30-providers-openrouter-cost: OpenRouter's prices are pi's dollars per million tokens" {
    // `providers/openrouter-api.js` `openRouterCost`: OpenRouter's $/token
    // prices become pi's $/1M-token prices.
    const alloc = testing.allocator;

    // A price of $2 per million tokens is $0.000002 per token.
    const simple = try openrouter.cost(alloc, .{ .prompt = 0.000002, .completion = 0.00001 });
    defer alloc.free(simple.tiers);
    try testing.expectEqual(@as(f64, 2.0), simple.rates.input);
    try testing.expectEqual(@as(f64, 10.0), simple.rates.output);
    // A missing price is 0, not a guess.
    try testing.expectEqual(@as(f64, 0.0), simple.rates.cache_read);
    try testing.expectEqual(@as(f64, 0.0), simple.rates.cache_write);
    try testing.expectEqual(@as(usize, 0), simple.tiers.len);

    // OpenRouter reports -1 for a router model whose price depends on the
    // model it picks: such a price takes the fallback, and the base price of
    // a tier is the fallback of a rate the tier does not list.
    const tiered = try openrouter.cost(alloc, .{
        .prompt = 0.000001,
        .overrides = &.{
            .{ .min_prompt_tokens = 200000, .prompt = 0.000003 },
            // A time-of-day override is not a tier: pi skips it.
            .{ .min_prompt_tokens = 400000, .prompt = 0.000004, .utc_start = "2026-01-01T00:00:00Z" },
            // An override without a prompt length is not a tier either.
            .{ .prompt = 0.000005 },
        },
    });
    defer alloc.free(tiered.tiers);
    try testing.expectEqual(@as(usize, 1), tiered.tiers.len);
    try testing.expectEqual(@as(u64, 200000), tiered.tiers[0].input_tokens_above);
    try testing.expectEqual(@as(f64, 3.0), tiered.tiers[0].rates.input);
    // A rate the tier does not list keeps the base price.
    try testing.expectEqual(@as(f64, 0.0), tiered.tiers[0].rates.output);
    try testing.expectEqual(@as(f64, 0.0), tiered.tiers[0].rates.cache_read);
    try testing.expectEqual(@as(f64, 0.0), tiered.tiers[0].rates.cache_write);

    // A negative price takes the fallback too.
    const negative = try openrouter.cost(alloc, .{ .prompt = -1 });
    defer alloc.free(negative.tiers);
    try testing.expectEqual(@as(f64, 0.0), negative.rates.input);
}

test "PI140-P30-providers-opencode: the opencode provider is pi's, and it sends pi's headers" {
    // `providers/opencode.js`: `id`, `name`.
    try testing.expectEqualStrings("opencode", opencode.provider_id);
    try testing.expectEqualStrings("OpenCode Zen", opencode.provider_name);
    // pi names no `baseUrl`: each of the provider's models carries one.
    try testing.expectEqualStrings("", opencode.base_url);

    // `api: { "anthropic-messages": ..., "google-generative-ai": ...,
    // "openai-completions": ..., "openai-responses": ... }`.
    try testing.expectEqual(@as(usize, 4), opencode.dialects.len);
    try testing.expectEqualStrings("anthropic-messages", opencode.dialects[0]);
    try testing.expectEqualStrings("google-generative-ai", opencode.dialects[1]);
    try testing.expectEqualStrings("openai-completions", opencode.dialects[2]);
    try testing.expectEqualStrings("openai-responses", opencode.dialects[3]);
    try testing.expect(opencode.servesDialect("anthropic-messages"));
    try testing.expect(opencode.servesDialect("google-generative-ai"));
    try testing.expect(opencode.servesDialect("openai-completions"));
    try testing.expect(opencode.servesDialect("openai-responses"));
    // `classifiers: { "typesafe-system-one": typesafeSystemOneApi() }`.
    try testing.expectEqual(@as(usize, 1), opencode.classifier_dialects.len);
    try testing.expectEqualStrings("typesafe-system-one", opencode.classifier_dialects[0]);
    try testing.expect(opencode.servesDialect("typesafe-system-one"));

    // `envApiKeyAuth("OpenCode API key", ["OPENCODE_API_KEY"])`.
    try testing.expectEqualStrings("OPENCODE_API_KEY", opencode.api_key_env);
    try testing.expectEqualStrings("OpenCode API key", opencode.api_key_label);

    // The headers: pi's attribution (`x-opencode-client`) and the routing
    // header `providers/opencode-headers.js` adds (`x-opencode-session`).
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const headers = try opencode.headers(arena.allocator(), identity.pi_client_identity, "sess-1");
    try testing.expectEqual(@as(usize, 2), headers.len);
    try testing.expectEqualStrings("x-opencode-client", headers[0].name);
    try testing.expectEqualStrings("pi", headers[0].value);
    try testing.expectEqualStrings("x-opencode-session", headers[1].name);
    try testing.expectEqualStrings("sess-1", headers[1].value);

    // A request with no session carries no routing header.
    const no_session = try opencode.headers(arena.allocator(), identity.pi_client_identity, null);
    try testing.expectEqual(@as(usize, 1), no_session.len);
    try testing.expectEqualStrings("x-opencode-client", no_session[0].name);

    // The model list: pi's chat and classifier catalogs, and the model pi
    // resolves by default for the provider.
    try testing.expectEqual(@as(usize, 2), opencode.model_catalogs.len);
    try testing.expectEqualStrings("OPENCODE_MODELS", opencode.model_catalogs[0]);
    try testing.expectEqualStrings("OPENCODE_CLASSIFIER_MODELS", opencode.model_catalogs[1]);
    try testing.expectEqualStrings("kimi-k2.6", opencode.default_model);

    try testing.expect(@hasDecl(provider_registry, "opencode_headers"));
    try testing.expectEqualStrings(opencode.provider_id, provider_registry.opencode_headers.provider_id);
}

test "PI140-P30-providers-opencode-headers: the routing header is added once, and never over one the request has" {
    const alloc = testing.allocator;

    // pi's `withSessionHeader`: a request with a session carries the header.
    const with = try opencode.withSessionHeader(alloc, .{ .session_id = "sess-1" });
    defer alloc.free(with.headers);
    try testing.expectEqual(@as(usize, 1), with.headers.len);
    try testing.expectEqualStrings("x-opencode-session", with.headers[0].name);
    try testing.expectEqualStrings("sess-1", with.headers[0].value);

    // A request that already carries the header keeps its own value, and the
    // header name is matched whatever its case.
    const kept = try opencode.withSessionHeader(alloc, .{
        .session_id = "sess-1",
        .headers = &.{.{ .name = "X-OpenCode-Session", .value = "mine" }},
    });
    defer alloc.free(kept.headers);
    try testing.expectEqual(@as(usize, 1), kept.headers.len);
    try testing.expectEqualStrings("X-OpenCode-Session", kept.headers[0].name);
    try testing.expectEqualStrings("mine", kept.headers[0].value);

    // A request with no session carries no header.
    const none = try opencode.withSessionHeader(alloc, .{});
    defer alloc.free(none.headers);
    try testing.expectEqual(@as(usize, 0), none.headers.len);

    // The other headers of the request stay.
    const kept_headers = try opencode.withSessionHeader(alloc, .{
        .session_id = "sess-1",
        .headers = &.{.{ .name = "x-other", .value = "v" }},
    });
    defer alloc.free(kept_headers.headers);
    try testing.expectEqual(@as(usize, 2), kept_headers.headers.len);
    try testing.expectEqualStrings("x-other", kept_headers.headers[0].name);
    try testing.expectEqualStrings("x-opencode-session", kept_headers.headers[1].name);
}

test "PI140-P30-providers-builtins: the built-in table names pi's endpoints, and leaves a many-dialect provider to its models" {
    // pi's endpoints, one row each.
    try testing.expectEqualStrings("https://api.meta.ai/v1", models_json.builtinProvider("meta").?.base_url);
    try testing.expectEqualStrings("https://openrouter.ai/api/v1", models_json.builtinProvider("openrouter").?.base_url);
    try testing.expectEqualStrings("https://api.kimi.com/coding/v1", models_json.builtinProvider("kimi-coding").?.base_url);
    // The table and the provider modules name the same endpoints.
    try testing.expectEqualStrings(meta.base_url, models_json.builtinProvider("meta").?.base_url);
    try testing.expectEqualStrings(openrouter.base_url, models_json.builtinProvider("openrouter").?.base_url);
    // A provider that speaks one dialect inherits it.
    try testing.expectEqual(models_json.Api.openai_responses, models_json.builtinDialect("meta").?);
    try testing.expectEqual(models_json.Api.openai_completions, models_json.builtinDialect("kimi-coding").?);
    // A provider that speaks several has no default: the model names the
    // dialect.
    try testing.expect(models_json.builtinDialect("openrouter") == null);
    try testing.expect(models_json.builtinDialect("opencode") == null);

    var cfg = try models_json.parse(testing.allocator,
        \\{"providers":{"openrouter":{"models":[{"id":"moonshotai/kimi-k2.6","api":"openai-completions"}]}}}
    );
    defer cfg.deinit();
    const provider = cfg.get("openrouter").?;
    // The provider keeps pi's endpoint, and no dialect of its own.
    try testing.expectEqualStrings("https://openrouter.ai/api/v1", provider.base_url.?);
    try testing.expect(provider.api == null);

    var target = (try models_json.resolveModelTarget(testing.allocator, provider, "moonshotai/kimi-k2.6")).?;
    defer target.deinit(testing.allocator);
    try testing.expectEqual(models_json.Api.openai_completions, target.api);
    try testing.expectEqualStrings("https://openrouter.ai/api/v1", target.base_url);
}

test "PI140-P30-providers-kimi-coding: the kimi-coding provider resolves to openai-completions at pi's endpoint" {
    // pi 1.4.0 moved `kimi-coding` from `anthropic-messages`
    // (`https://api.kimi.com/coding`) to `openai-completions`
    // (`https://api.kimi.com/coding/v1`).
    const row = models_json.builtinProvider("kimi-coding").?;
    try testing.expectEqual(@as(usize, 1), row.apis.len);
    try testing.expectEqual(models_json.Api.openai_completions, row.apis[0]);
    try testing.expectEqualStrings("https://api.kimi.com/coding/v1", row.base_url);

    // A models.json entry that names the provider keeps pi's endpoint and
    // dialect when the file names none.
    var cfg = try models_json.parse(testing.allocator,
        \\{"providers":{"kimi-coding":{"models":[{"id":"kimi-for-coding"}]}}}
    );
    defer cfg.deinit();
    const provider = cfg.get("kimi-coding").?;
    try testing.expectEqual(models_json.Api.openai_completions, provider.api.?);
    try testing.expectEqualStrings("https://api.kimi.com/coding/v1", provider.base_url.?);

    var target = (try models_json.resolveModelTarget(testing.allocator, provider, "kimi-for-coding")).?;
    defer target.deinit(testing.allocator);
    try testing.expectEqual(models_json.Api.openai_completions, target.api);
    try testing.expectEqualStrings("https://api.kimi.com/coding/v1", target.base_url);

    // The dialect is the one pz writes, and the gate admits it.
    try testing.expectEqualStrings("openai-completions", models_json.Api.openai_completions.dialectId());
    try target.api.requirePi();
}
