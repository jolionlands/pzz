//! pi-ai 1.4.0 `utils/identity.js`, and the coding agent's `core/client-identity.js`.
//!
//! How a pi-profile request identifies itself to a provider: the `User-Agent`
//! (`pi/<version> (<platform>; <runtime>; <arch>)` by default, `pi` in short
//! mode, or a caller's own string) and the provider attribution headers the
//! target earns (`HTTP-Referer`/`X-OpenRouter-Title` on OpenRouter,
//! `X-BILLING-INVOKE-ORIGIN` on NVIDIA NIM, `x-opencode-client` on OpenCode).
//!
//! The rules are pi's, in pi's order: `mergeClientIdentity` fills an identity
//! field by field, `formatUserAgent` renders the mode, and `getIdentityHeaders`
//! puts the `User-Agent` in front of the attribution. Every API applies these
//! *below* the model's, the provider's and the request's own headers, so a
//! configured header of the same name wins and a later source is never
//! overwritten by this one.
const std = @import("std");
const builtin = @import("builtin");

const Allocator = std.mem.Allocator;

/// pi-ai 1.4.0 `PI_AI_VERSION` (`utils/version.js`).
pub const pi_version = "1.4.0";

/// pi-ai `PiAttribution`: who a request is attributed to.
pub const Attribution = struct {
    name: []const u8,
    url: []const u8,
    categories: []const []const u8 = &.{},
};

/// pi-ai `PI_ATTRIBUTION`, used by pi-agent-core, pi-durable and the coding agent.
pub const pi_attribution = Attribution{
    .name = "pi",
    .url = "https://pi.dev",
    .categories = &.{"cli-agent"},
};

/// pi-ai `ClientIdentity.userAgent`: the shape the `User-Agent` takes.
///
/// `"detailed"` is `pi/<version> (<platform>; <runtime>; <arch>)`, `"short"` is
/// bare `pi`, and the object form (`{ custom }`) is the caller's own string.
pub const UserAgentMode = union(enum) {
    detailed,
    short,
    custom: []const u8,
};

/// pi-ai `ClientIdentity`.
pub const Identity = struct {
    user_agent: UserAgentMode = .detailed,
    /// Null is pi's attribution switched off (`enableInstallTelemetry: false`).
    attribution: ?Attribution = null,
    /// The version in the detailed `User-Agent`; null uses pi-ai's own.
    version: ?[]const u8 = null,
};

/// What pi's coding agent sends: `getClientIdentity` with install telemetry on,
/// which is `SETTINGS_DEFAULTS.enableInstallTelemetry: true`.
pub const pi_client_identity = Identity{
    .user_agent = .detailed,
    .attribution = pi_attribution,
    .version = pi_version,
};

/// The identity of this run.
///
/// pi carries the identity in the per-request options; pz's built-in provider
/// clients are made once, without a client-specific config, so the run's
/// identity lives here and they read it. It is set at startup, before the first
/// request, the same way the run's proxy is (`http_client.setRunProxy`).
var run_identity: Identity = pi_client_identity;

/// Set the identity of this run.
pub fn setRunIdentity(ident: Identity) void {
    run_identity = ident;
}

/// The identity of this run.
pub fn runIdentity() Identity {
    return run_identity;
}

/// Back to what pi's coding agent sends.
pub fn clearRunIdentity() void {
    run_identity = pi_client_identity;
}

/// pi-ai `RequestTarget`: the provider id and base URL an attribution rule matches.
pub const Target = struct {
    /// pi `model.provider`.
    provider: []const u8 = "",
    /// pi `model.baseUrl`.
    base_url: []const u8 = "",
};

pub const Header = struct {
    name: []const u8,
    value: []const u8,
};

/// One source in a `mergeClientIdentity`. `null` is pi's `undefined`: the
/// field is absent, so the earlier source's value stays.
pub const IdentityPatch = struct {
    user_agent: ?UserAgentMode = null,
    /// pi's `attribution` is `PiAttribution | null`, so "absent" (`null` here)
    /// and "explicitly off" (`.off`) are different answers.
    attribution: ?AttributionPatch = null,
    version: ?[]const u8 = null,
};

pub const AttributionPatch = union(enum) {
    /// pi `attribution: null`: attribution switched off.
    off,
    on: Attribution,
};

/// pi-ai `mergeClientIdentity`: merge field by field, later sources win, and a
/// source that leaves a field undefined does not clear the earlier value.
pub fn mergeClientIdentity(sources: []const IdentityPatch) Identity {
    var merged: Identity = .{};
    for (sources) |source| {
        if (source.user_agent) |mode| merged.user_agent = mode;
        if (source.attribution) |attribution| merged.attribution = switch (attribution) {
            .off => null,
            .on => |who| who,
        };
        if (source.version) |version| merged.version = version;
    }
    return merged;
}

/// pi-ai `getClientVersion`: the detailed UA's version.
pub fn getClientVersion(ident: Identity) []const u8 {
    return ident.version orelse pi_version;
}

/// pz's runtime slot: pi names `node/<process.version>` (or `bun/<version>`);
/// pz has no JavaScript runtime, so it names the Zig toolchain it was built with.
fn runtimeDescription() []const u8 {
    return "zig/" ++ builtin.zig_version_string;
}

/// pi's `process.platform` spelling of an OS: what Pi puts in the detailed
/// `User-Agent`. Public so a caller (and the tests) can assert the host-correct
/// string instead of a build's or a CI host's, and so the Windows spelling is
/// testable from any host.
pub fn platformDescriptionFor(os: std.Target.Os.Tag) []const u8 {
    return switch (os) {
        .linux => "linux",
        .macos => "darwin",
        .windows => "win32",
        .freebsd => "freebsd",
        .openbsd => "openbsd",
        else => "unknown",
    };
}

/// pi's `process.platform` spelling on the host this build runs on.
pub fn platformDescription() []const u8 {
    return platformDescriptionFor(builtin.os.tag);
}

/// pi's `process.arch` spelling of a CPU architecture. Public for the same
/// reason as `platformDescriptionFor`.
pub fn archDescriptionFor(arch: std.Target.Cpu.Arch) []const u8 {
    return switch (arch) {
        .x86_64 => "x64",
        .aarch64 => "arm64",
        .x86 => "ia32",
        else => @tagName(arch),
    };
}

/// pi's `process.arch` spelling on the architecture this build runs on.
pub fn archDescription() []const u8 {
    return archDescriptionFor(builtin.cpu.arch);
}

/// pi-ai `formatUserAgent`: the `User-Agent` value of an identity, with this
/// build's runtime.
pub fn formatUserAgent(alloc: Allocator, ident: Identity) Allocator.Error![]u8 {
    return formatUserAgentWith(alloc, ident, runtimeDescription());
}

/// pi-ai `formatUserAgent` with the runtime slot spelled by the caller. A null
/// runtime is pi's browser build, which writes `(browser)` instead of the
/// three-part suffix.
pub fn formatUserAgentWith(alloc: Allocator, ident: Identity, runtime: ?[]const u8) Allocator.Error![]u8 {
    switch (ident.user_agent) {
        .custom => |text| return alloc.dupe(u8, text),
        .short => return alloc.dupe(u8, "pi"),
        .detailed => {},
    }
    const product = try std.fmt.allocPrint(alloc, "pi/{s}", .{getClientVersion(ident)});
    defer alloc.free(product);
    if (runtime) |rt| {
        return std.fmt.allocPrint(alloc, "{s} ({s}; {s}; {s})", .{ product, platformDescription(), rt, archDescription() });
    }
    return std.fmt.allocPrint(alloc, "{s} (browser)", .{product});
}

const nvidia_nim_host = "integrate.api.nvidia.com";
const opencode_host = "opencode.ai";

fn isOpenRouter(target: Target) bool {
    return std.mem.eql(u8, target.provider, "openrouter") or
        std.mem.indexOf(u8, target.base_url, "openrouter.ai") != null;
}

fn isNvidiaNim(target: Target) bool {
    return std.mem.eql(u8, target.provider, "nvidia") or matchesHost(target.base_url, nvidia_nim_host);
}

fn isOpenCode(target: Target) bool {
    return std.mem.eql(u8, target.provider, "opencode") or
        std.mem.eql(u8, target.provider, "opencode-go") or
        matchesHost(target.base_url, opencode_host);
}

/// pi's `new URL(baseUrl).hostname === expectedHost`: a base URL that does not
/// parse has no host, so the rule does not match.
fn matchesHost(base_url: []const u8, expected_host: []const u8) bool {
    const host = hostname(base_url) orelse return false;
    return std.ascii.eqlIgnoreCase(host, expected_host);
}

/// The hostname of an absolute URL: scheme, then `//`-authority, up to the
/// first `/`, `?` or `#`, without userinfo and without the port.
fn hostname(url: []const u8) ?[]const u8 {
    const sep = std.mem.indexOf(u8, url, "://") orelse return null;
    var rest = url[sep + 3 ..];
    if (std.mem.indexOfAny(u8, rest, "/?#")) |cut| rest = rest[0..cut];
    if (std.mem.lastIndexOfScalar(u8, rest, '@')) |at| rest = rest[at + 1 ..];
    var host = rest;
    if (std.mem.lastIndexOfScalar(u8, rest, ':')) |colon| host = rest[0..colon];
    if (host.len == 0) return null;
    return host;
}

/// pi-ai `getAttributionHeaders`: provider attribution for a request target,
/// empty when attribution is off or the target has no rule.
pub fn getAttributionHeaders(alloc: Allocator, target: Target, ident: Identity) Allocator.Error![]const Header {
    const attribution = ident.attribution orelse return &.{};
    if (isOpenRouter(target)) {
        if (attribution.categories.len == 0) {
            return alloc.dupe(Header, &.{
                .{ .name = "HTTP-Referer", .value = attribution.url },
                .{ .name = "X-OpenRouter-Title", .value = attribution.name },
            });
        }
        const categories = try std.mem.join(alloc, ",", attribution.categories);
        return alloc.dupe(Header, &.{
            .{ .name = "HTTP-Referer", .value = attribution.url },
            .{ .name = "X-OpenRouter-Title", .value = attribution.name },
            .{ .name = "X-OpenRouter-Categories", .value = categories },
        });
    }
    // NVIDIA expects a capitalized origin, such as `Pi`.
    if (isNvidiaNim(target)) {
        const origin = try originName(alloc, attribution.name);
        return alloc.dupe(Header, &.{.{ .name = "X-BILLING-INVOKE-ORIGIN", .value = origin }});
    }
    if (isOpenCode(target)) {
        return alloc.dupe(Header, &.{.{ .name = "x-opencode-client", .value = attribution.name }});
    }
    return &.{};
}

/// `name.charAt(0).toUpperCase() + name.slice(1)`.
fn originName(alloc: Allocator, name: []const u8) Allocator.Error![]u8 {
    const out = try alloc.alloc(u8, name.len);
    for (name, 0..) |c, i| out[i] = if (i == 0) std.ascii.toUpper(c) else c;
    return out;
}

/// pi-ai `getOpenCodeSessionHeaders`: OpenCode's per-conversation routing
/// header, for requests to OpenCode (including a custom provider pointing at
/// it) and no others.
pub fn getOpenCodeSessionHeaders(alloc: Allocator, target: Target, session_id: ?[]const u8) Allocator.Error![]const Header {
    const sid = session_id orelse return &.{};
    if (!isOpenCode(target)) return &.{};
    return alloc.dupe(Header, &.{.{ .name = "x-opencode-session", .value = sid }});
}

/// pi-ai `getIdentityHeaders`: the `User-Agent` and the provider attribution.
pub fn getIdentityHeaders(alloc: Allocator, target: Target, ident: Identity) Allocator.Error![]const Header {
    const user_agent = try formatUserAgent(alloc, ident);
    defer alloc.free(user_agent);
    const attribution = try getAttributionHeaders(alloc, target, ident);
    const out = try alloc.alloc(Header, 1 + attribution.len);
    out[0] = .{ .name = "User-Agent", .value = try alloc.dupe(u8, user_agent) };
    for (attribution, out[1..]) |src, *dst| dst.* = src;
    return out;
}

/// Add pi's identity headers to a request's header list.
///
/// pi merges them *below* every other source, so a name the list already has
/// keeps the value it has: a declared `User-Agent` wins, and the Claude Code
/// identity of an OAuth Anthropic request is never replaced.
pub fn appendIdentityHeaders(
    alloc: Allocator,
    comptime H: type,
    list: *std.ArrayListUnmanaged(H),
    target: Target,
    ident: Identity,
) Allocator.Error!void {
    const headers = try getIdentityHeaders(alloc, target, ident);
    for (headers) |h| {
        if (hasHeader(H, list.items, h.name)) continue;
        try list.append(alloc, .{ .name = h.name, .value = h.value });
    }
}

fn hasHeader(comptime H: type, list: []const H, name: []const u8) bool {
    for (list) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return true;
    return false;
}

const testing = std.testing;

test "identity: the three User-Agent modes and the browser fallback" {
    const alloc = testing.allocator;

    const short = try formatUserAgent(alloc, .{ .user_agent = .short });
    defer alloc.free(short);
    try testing.expectEqualStrings("pi", short);

    const custom = try formatUserAgent(alloc, .{ .user_agent = .{ .custom = "acme-cli/2.0" } });
    defer alloc.free(custom);
    try testing.expectEqualStrings("acme-cli/2.0", custom);

    const detailed = try formatUserAgentWith(alloc, .{ .version = "9.9.9" }, "node/v24.14.1");
    defer alloc.free(detailed);
    // Host-correct: pi reads `process.platform`/`process.arch`, so a Windows
    // build writes `win32`/`x64` (or `arm64`) and a Linux one `linux`/`x64`.
    const want_detailed = try std.fmt.allocPrint(alloc, "pi/9.9.9 ({s}; node/v24.14.1; {s})", .{
        platformDescription(), archDescription(),
    });
    defer alloc.free(want_detailed);
    try testing.expectEqualStrings(want_detailed, detailed);

    const browser = try formatUserAgentWith(alloc, .{}, null);
    defer alloc.free(browser);
    try testing.expectEqualStrings("pi/1.4.0 (browser)", browser);
}
