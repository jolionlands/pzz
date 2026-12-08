//! PI140-P31: the client identity — the `User-Agent` modes and the identity
//! headers every provider client sends.
//!
//! The oracle is pi-ai 1.4.0 `utils/identity.js` (`formatUserAgent`,
//! `mergeClientIdentity`, `getAttributionHeaders`, `getOpenCodeSessionHeaders`,
//! `getIdentityHeaders`) and the coding agent's `core/client-identity.js`
//! (`getClientIdentity`). Read with
//! `git show integ-1.4:.pi-ref/1.4.0/pi-ai/dist/utils/identity.js`.
const std = @import("std");
const testing = std.testing;

const identity = @import("identity.zig");
const pi_wire = @import("pi_wire.zig");
const providers = @import("api.zig");
const auth_mod = @import("auth.zig");
const anthropic = @import("anthropic.zig");
const google = @import("google.zig");
const openai = @import("openai.zig");
const openai_compat = @import("openai_compat.zig");
const codex = @import("codex.zig");

fn valueOf(headers: anytype, name: []const u8) ?[]const u8 {
    for (headers) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
    }
    return null;
}

fn framedAuth(alloc: std.mem.Allocator, auth: auth_mod.Auth) !auth_mod.Result {
    var arena = std.heap.ArenaAllocator.init(alloc);
    errdefer arena.deinit();
    const copy: auth_mod.Auth = switch (auth) {
        .api_key => |k| .{ .api_key = try arena.allocator().dupe(u8, k) },
        .oauth => |o| .{ .oauth = o },
    };
    return .{ .arena = arena, .auth = copy };
}

test "PI140-P31-identity" {
    const a = testing.allocator;

    // ── the `User-Agent` modes (pi-ai `formatUserAgent`) ──────────────────
    {
        const short = try identity.formatUserAgent(a, .{ .user_agent = .short });
        defer a.free(short);
        try testing.expectEqualStrings("pi", short);

        const custom = try identity.formatUserAgent(a, .{ .user_agent = .{ .custom = "acme/1" } });
        defer a.free(custom);
        try testing.expectEqualStrings("acme/1", custom);

        // `pi/<version> (<platform>; <runtime>; <arch>)`, byte for byte with a
        // caller-supplied runtime. The platform and arch slots are pi's
        // `process.platform`/`process.arch` spelling of the host this build
        // runs on, so the expectation is the host's, not a CI host's: `win32`
        // and `x64` on a Windows x64 build, `linux` and `x64` on Linux.
        const detailed = try identity.formatUserAgentWith(a, .{ .version = "1.4.0" }, "node/v24.14.1");
        defer a.free(detailed);
        const want_detailed = try std.fmt.allocPrint(a, "pi/1.4.0 ({s}; node/v24.14.1; {s})", .{
            identity.platformDescription(), identity.archDescription(),
        });
        defer a.free(want_detailed);
        try testing.expectEqualStrings(want_detailed, detailed);

        // Pi reads `process.platform` and `process.arch`. On Windows those are
        // `win32` and `x64` (`arm64` on ARM64), and pz names the same values
        // there rather than the values of the machine that built it. Asserted
        // from every host so the Windows spelling cannot regress on a Linux CI.
        try testing.expectEqualStrings("win32", identity.platformDescriptionFor(.windows));
        try testing.expectEqualStrings("x64", identity.archDescriptionFor(.x86_64));
        try testing.expectEqualStrings("arm64", identity.archDescriptionFor(.aarch64));
        // The host slots name this host: the detailed `User-Agent` above is
        // built from them, and a Windows run never writes `linux`.
        try testing.expectEqualStrings(identity.platformDescriptionFor(@import("builtin").os.tag), identity.platformDescription());
        try testing.expectEqualStrings(identity.archDescriptionFor(@import("builtin").cpu.arch), identity.archDescription());

        // The default is the detailed mode, and the runtime slot names pz's
        // toolchain where pi names node.
        const dflt = try identity.formatUserAgent(a, .{});
        defer a.free(dflt);
        try testing.expect(std.mem.startsWith(u8, dflt, "pi/1.4.0 ("));
        try testing.expect(std.mem.indexOf(u8, dflt, "; zig/") != null);
        try testing.expect(std.mem.endsWith(u8, dflt, ")"));
        if (@import("builtin").os.tag == .windows) {
            // The default `User-Agent` a Windows run sends is Pi's Windows one.
            try testing.expect(std.mem.indexOf(u8, dflt, "(win32;") != null);
            try testing.expect(std.mem.indexOf(u8, dflt, "linux") == null);
        }

        // No runtime is pi's browser build.
        const browser = try identity.formatUserAgentWith(a, .{}, null);
        defer a.free(browser);
        try testing.expectEqualStrings("pi/1.4.0 (browser)", browser);

        // `getClientVersion`: an identity's own version wins.
        try testing.expectEqualStrings("1.4.0", identity.getClientVersion(.{}));
        try testing.expectEqualStrings("2.0.0", identity.getClientVersion(.{ .version = "2.0.0" }));
    }

    // ── `mergeClientIdentity` ────────────────────────────────────────────
    {
        const merged = identity.mergeClientIdentity(&.{
            .{ .user_agent = .short, .attribution = .{ .on = identity.pi_attribution }, .version = "1.0.0" },
            .{ .user_agent = .{ .custom = "later/1" } },
        });
        try testing.expectEqualStrings("later/1", merged.user_agent.custom);
        // The second source did not mention these fields, so the first one's stay.
        try testing.expectEqualStrings("1.0.0", merged.version.?);
        try testing.expect(merged.attribution != null);

        // A later `attribution: null` is an explicit "off", not an absent field.
        const off = identity.mergeClientIdentity(&.{
            .{ .attribution = .{ .on = identity.pi_attribution } },
            .{ .attribution = .off },
        });
        try testing.expect(off.attribution == null);

        // No source at all is pi's default identity.
        const none = identity.mergeClientIdentity(&.{});
        try testing.expect(none.user_agent == .detailed);
        try testing.expect(none.attribution == null);
        try testing.expect(none.version == null);
    }

    // ── the attribution rules (pi-ai `getAttributionHeaders`) ────────────
    {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const ar = arena.allocator();
        const ident = identity.pi_client_identity;

        const openrouter = try identity.getAttributionHeaders(ar, .{ .base_url = "https://openrouter.ai/api/v1" }, ident);
        try testing.expectEqualStrings("https://pi.dev", valueOf(openrouter, "HTTP-Referer").?);
        try testing.expectEqualStrings("pi", valueOf(openrouter, "X-OpenRouter-Title").?);
        try testing.expectEqualStrings("cli-agent", valueOf(openrouter, "X-OpenRouter-Categories").?);
        // The provider id alone is enough.
        const by_provider = try identity.getAttributionHeaders(ar, .{ .provider = "openrouter" }, ident);
        try testing.expectEqualStrings("https://pi.dev", valueOf(by_provider, "HTTP-Referer").?);
        // No categories means no categories header.
        const bare = try identity.getAttributionHeaders(ar, .{ .provider = "openrouter" }, .{
            .attribution = .{ .name = "pi", .url = "https://pi.dev" },
        });
        try testing.expect(valueOf(bare, "X-OpenRouter-Categories") == null);

        // NVIDIA expects a capitalized origin, and matches on the host alone.
        const nvidia = try identity.getAttributionHeaders(ar, .{ .base_url = "https://integrate.api.nvidia.com/v1" }, ident);
        try testing.expectEqualStrings("Pi", valueOf(nvidia, "X-BILLING-INVOKE-ORIGIN").?);

        // OpenCode, including `opencode-go` and a custom provider pointing at it.
        for ([_]identity.Target{
            .{ .provider = "opencode" },
            .{ .provider = "opencode-go" },
            .{ .base_url = "https://opencode.ai/zen" },
        }) |target| {
            const headers = try identity.getAttributionHeaders(ar, target, ident);
            try testing.expectEqualStrings("pi", valueOf(headers, "x-opencode-client").?);
            const session = try identity.getOpenCodeSessionHeaders(ar, target, "sess-9");
            try testing.expectEqualStrings("sess-9", valueOf(session, "x-opencode-session").?);
            // Without a session there is no routing header.
            try testing.expectEqual(@as(usize, 0), (try identity.getOpenCodeSessionHeaders(ar, target, null)).len);
        }

        // A target with no rule gets nothing, and neither does an identity with
        // attribution switched off.
        try testing.expectEqual(@as(usize, 0), (try identity.getAttributionHeaders(ar, .{ .base_url = "https://api.example.test" }, ident)).len);
        try testing.expectEqual(@as(usize, 0), (try identity.getAttributionHeaders(ar, .{ .provider = "openrouter" }, .{})).len);
        try testing.expectEqual(@as(usize, 0), (try identity.getOpenCodeSessionHeaders(ar, .{ .provider = "openrouter" }, "s")).len);

        // `getIdentityHeaders`: the `User-Agent` first, then the attribution.
        const all = try identity.getIdentityHeaders(ar, .{ .provider = "openrouter" }, ident);
        try testing.expectEqualStrings("User-Agent", all[0].name);
        try testing.expectEqual(@as(usize, 4), all.len);
    }

    // ── pi's wire name is the one pi_wire exports ────────────────────────
    {
        try testing.expectEqualStrings(identity.pi_version, pi_wire.pi_version);
        const ua = try pi_wire.userAgent(a);
        defer a.free(ua);
        const want_ua = try identity.formatUserAgent(a, .{});
        defer a.free(want_ua);
        try testing.expectEqualStrings(want_ua, ua);
    }

    // ── every provider client sends the identity headers ─────────────────
    //
    // A Pi-profile request carries them; a native request is unchanged.
    {
        // openai-completions: the identity headers lead `endpoint.headers`, so a
        // declared header of the same name replaces them.
        var chat = try openai_compat.Client.init(a, .{
            .dialect = .chat_completions,
            .base_url = "https://openrouter.ai/api/v1",
            .pi = .{ .id = "m", .provider = "openrouter", .base_url = "https://openrouter.ai/api/v1" },
        });
        defer chat.deinit();
        try testing.expect(std.mem.startsWith(u8, valueOf(chat.endpoint.headers, "User-Agent").?, "pi/1.4.0 ("));
        try testing.expectEqualStrings("https://pi.dev", valueOf(chat.endpoint.headers, "HTTP-Referer").?);
        try testing.expectEqualStrings("pi", valueOf(chat.endpoint.headers, "X-OpenRouter-Title").?);
        try testing.expectEqualStrings("cli-agent", valueOf(chat.endpoint.headers, "X-OpenRouter-Categories").?);

        var chat_declared = try openai_compat.Client.init(a, .{
            .dialect = .chat_completions,
            .base_url = "https://openrouter.ai/api/v1",
            .headers = &.{.{ .name = "user-agent", .value = "declared/1" }},
            .pi = .{ .id = "m", .provider = "openrouter", .base_url = "https://openrouter.ai/api/v1" },
        });
        defer chat_declared.deinit();
        try testing.expectEqualStrings("declared/1", valueOf(chat_declared.endpoint.headers, "User-Agent").?);

        // The caller's own mode reaches the same client.
        var chat_short = try openai_compat.Client.init(a, .{
            .dialect = .chat_completions,
            .base_url = "https://api.example.test/v1",
            .pi = .{ .id = "m", .provider = "acme", .base_url = "https://api.example.test/v1" },
            .identity = .{ .user_agent = .short, .attribution = identity.pi_attribution },
        });
        defer chat_short.deinit();
        try testing.expectEqualStrings("pi", valueOf(chat_short.endpoint.headers, "User-Agent").?);
        // No attribution rule matches this target.
        try testing.expect(valueOf(chat_short.endpoint.headers, "HTTP-Referer") == null);

        // anthropic-messages: the API-key client adds them; the OAuth client
        // keeps the Claude Code identity, as pi's OAuth branch does.
        {
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            const ar = arena.allocator();
            var key_auth = try framedAuth(a, .{ .api_key = "sk-ant-api-1" });
            defer key_auth.deinit();
            const hdrs = try anthropic.Cfg.buildAuthHeadersFor(&key_auth, .{ .model = "m", .msgs = &.{}, .pi_profile = true }, ar);
            try testing.expect(std.mem.startsWith(u8, valueOf(hdrs.items, "User-Agent").?, "pi/1.4.0 ("));
            const native_hdrs = try anthropic.Cfg.buildAuthHeadersFor(&key_auth, .{ .model = "m", .msgs = &.{} }, ar);
            try testing.expect(valueOf(native_hdrs.items, "User-Agent") == null);

            var oauth_auth = try framedAuth(a, .{ .oauth = .{ .access = "sk-ant-oat-1", .refresh = "", .expires = 0 } });
            defer oauth_auth.deinit();
            const oauth_hdrs = try anthropic.Cfg.buildAuthHeadersFor(&oauth_auth, .{ .model = "m", .msgs = &.{}, .pi_profile = true }, ar);
            try testing.expect(std.mem.startsWith(u8, valueOf(oauth_hdrs.items, "User-Agent").?, "claude-cli/"));
        }

        // The run's identity reaches the clients that carry no per-endpoint
        // config: `setRunIdentity` is how a profile picks short mode or a
        // custom string for them.
        {
            identity.setRunIdentity(.{ .user_agent = .{ .custom = "run/1" } });
            defer identity.clearRunIdentity();

            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            const ar = arena.allocator();

            var auth = try framedAuth(a, .{ .api_key = "sk-ant-api-1" });
            defer auth.deinit();
            const hdrs = try anthropic.Cfg.buildAuthHeadersFor(&auth, .{ .model = "m", .msgs = &.{}, .pi_profile = true }, ar);
            try testing.expectEqualStrings("run/1", valueOf(hdrs.items, "User-Agent").?);

            var oai_auth = try framedAuth(a, .{ .api_key = "sk-1" });
            defer oai_auth.deinit();
            const oai = try openai.Cfg.buildAuthHeadersFor(&oai_auth, .{ .model = "gpt-5.5", .msgs = &.{}, .pi_profile = true }, ar);
            try testing.expectEqualStrings("run/1", valueOf(oai.items, "User-Agent").?);

            var client = try google.Client.init(a, .{ .base_url = "https://generativelanguage.googleapis.com", .api_key = "k" });
            defer client.deinit();
            const g = try client.buildHeaders(ar, .{ .model = "gemini-3-pro", .msgs = &.{}, .pi_profile = true });
            try testing.expectEqualStrings("run/1", valueOf(g.items, "User-Agent").?);
        }

        // google-generative-ai
        {
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            const ar = arena.allocator();
            var client = try google.Client.init(a, .{ .base_url = "https://generativelanguage.googleapis.com", .api_key = "k" });
            defer client.deinit();
            const hdrs = try client.buildHeaders(ar, .{ .model = "gemini-3-pro", .msgs = &.{}, .pi_profile = true });
            try testing.expect(std.mem.startsWith(u8, valueOf(hdrs.items, "User-Agent").?, "pi/1.4.0 ("));
            const native_hdrs = try client.buildHeaders(ar, .{ .model = "gemini-3-pro", .msgs = &.{} });
            try testing.expect(valueOf(native_hdrs.items, "User-Agent") == null);
        }

        // openai-responses
        {
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            const ar = arena.allocator();
            var auth = try framedAuth(a, .{ .api_key = "sk-1" });
            defer auth.deinit();
            const hdrs = try openai.Cfg.buildAuthHeadersFor(&auth, .{ .model = "gpt-5.5", .msgs = &.{}, .pi_profile = true }, ar);
            try testing.expect(std.mem.startsWith(u8, valueOf(hdrs.items, "User-Agent").?, "pi/1.4.0 ("));
            const native_hdrs = try openai.Cfg.buildAuthHeadersFor(&auth, .{ .model = "gpt-5.5", .msgs = &.{} }, ar);
            try testing.expect(valueOf(native_hdrs.items, "User-Agent") == null);
        }

        // openai-codex-responses: pi puts `originator` first and the identity
        // headers right after it.
        {
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            const ar = arena.allocator();
            var client = try codex.Client.init(a, .{
                .base_url = "https://chatgpt.com/backend-api",
                .token = codex_fixture_token,
                .spec = .{ .model = "gpt-5.5-codex" },
            });
            defer client.deinit();
            const parts = try ar.dupe(providers.Part, &.{providers.Part{ .text = "hi" }});
            const msgs = try ar.dupe(providers.Msg, &.{providers.Msg{ .role = .user, .parts = parts }});
            const prepared = try client.prepare(ar, .{
                .model = "gpt-5.5-codex",
                .msgs = msgs,
                .pi_profile = true,
            });
            try testing.expect(std.mem.startsWith(u8, valueOf(prepared.headers, "User-Agent").?, "pi/1.4.0 ("));
            try testing.expectEqualStrings("pi", valueOf(prepared.headers, "originator").?);
        }
    }
}

/// The codex fixture token: a structurally valid JWT with one account id claim.
/// Not a credential (the same one `codex_test.zig` uses).
const codex_fixture_token = "eyJhbGciOiJSUzI1NiIsInR5cCI6IkpXVCJ9.eyJodHRwczovL2FwaS5vcGVuYWkuY29tL2F1dGgiOnsiY2hhdGdwdF9hY2NvdW50X2lkIjoiNmYxYzBlM2EtNmExZS00YjJmLTljMWQtZml4dHVyZTBhY2N0In19.fixture-signature";
