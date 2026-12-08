//! Credential loading, file I/O, and persistence for auth entries.
const std = @import("std");
const iog = @import("iog");
const builtin = @import("builtin");
const fs_secure = @import("../fs_secure.zig");
const audit = @import("../audit.zig");
const policy = @import("../policy.zig");
const auth = @import("auth.zig");
const models_json = @import("models_json.zig");
const pi_auth = @import("pi_auth.zig");

const Auth = auth.Auth;
const OAuth = auth.OAuth;
const Provider = auth.Provider;
const Hooks = auth.Hooks;
const AuthEntry = auth.AuthEntry;
const AuthFile = auth.AuthFile;

pub const providerName = auth.providerName;

// ── Environment variable helpers ──────────────────────────────────────

const oauth_no_expiry: i64 = std.math.maxInt(i64);
const anthropic_oauth_env = "ANTHROPIC_OAUTH_TOKEN";
const anthropic_api_key_env = "ANTHROPIC_API_KEY";
const openai_api_key_env = "OPENAI_API_KEY";
const google_api_key_env = "GOOGLE_API_KEY";
/// pi's name for the same credential.
const gemini_api_key_env = "GEMINI_API_KEY";

const EnvAuth = struct {
    oauth: ?[]const u8 = null,
    api_key: ?[]const u8 = null,
};

fn readEnv(ar: std.mem.Allocator, key: []const u8) error{OutOfMemory}!?[]const u8 {
    return @import("../../env.zig").getOwned(ar, key);
}

fn providerEnvAuth(ar: std.mem.Allocator, provider: Provider) error{OutOfMemory}!EnvAuth {
    return switch (provider) {
        .anthropic => .{
            .oauth = try readEnv(ar, anthropic_oauth_env),
            .api_key = try readEnv(ar, anthropic_api_key_env),
        },
        .openai => .{
            .oauth = null,
            .api_key = try readEnv(ar, openai_api_key_env),
        },
        .google => .{
            .oauth = null,
            .api_key = (try readEnv(ar, google_api_key_env)) orelse
                (try readEnv(ar, gemini_api_key_env)),
        },
        // OAuth-only Cloud Code Assist providers: their credential is the
        // profile's auth.json entry, never an environment variable.
        .google_gemini_cli, .google_antigravity => .{},
    };
}

fn authFromEnv(env: EnvAuth) ?Auth {
    if (env.oauth) |token| {
        if (token.len > 0) return .{ .oauth = .{
            .access = token,
            .refresh = "",
            .expires = oauth_no_expiry,
        } };
    }
    if (env.api_key) |key| {
        if (key.len > 0) return .{ .api_key = key };
    }
    return null;
}

// ── Home resolution ────────────────────────────────────────────────────

pub fn resolveHome(alloc: std.mem.Allocator, hooks: Hooks) ![]u8 {
    if (hooks.home_override) |path| {
        if (hooks.lock.auth) return error.AuthStoreLocked;
        return alloc.dupe(u8, path);
    }
    if (try hooks.get_home(alloc, "HOME")) |h| {
        return h;
    }
    return error.HomeNotSet;
}

// ── File path helpers ──────────────────────────────────────────────────

pub fn authFilePath(ar: std.mem.Allocator, home: []const u8) ![]const u8 {
    return std.fs.path.join(ar, &.{ home, ".pz", "auth.json" });
}

/// Primary auth dir (for writes). Uses ~/.pz/ by default.
fn primaryAuthDir(ar: std.mem.Allocator, home: []const u8) ![]const u8 {
    return try std.fs.path.join(ar, &.{ home, ".pz" });
}

/// The auth file to read. Only a missing file moves on to the legacy path, and a
/// failed migration is an error: neither is read as "no stored credential".
fn findAuthFile(ar: std.mem.Allocator, home: []const u8) ![]const u8 {
    // Primary: ~/.pz/auth.json
    const path = try authFilePath(ar, home);
    if (iog.access(iog.cwd(), path)) |_| {
        return path;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }

    // Legacy: ~/.pi/agent/auth.json -- migrate once, then use primary
    const legacy = try std.fs.path.join(ar, &.{ home, ".pi", "agent", "auth.json" });
    defer ar.free(legacy);
    if (iog.access(iog.cwd(), legacy)) |_| {
        try migrateAuth(ar, home, legacy, path);
        return path;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }
    ar.free(path);
    return error.AuthNotFound;
}

/// Copy legacy ~/.pi/agent/auth.json to ~/.pz/auth.json.
fn migrateAuth(ar: std.mem.Allocator, home: []const u8, legacy: []const u8, dest: []const u8) !void {
    _ = dest;
    const dir_path = try primaryAuthDir(ar, home);
    defer ar.free(dir_path);
    try fs_secure.ensureDirPath(dir_path);
    const data = try iog.cwd().readFileAlloc(iog.get(), legacy, ar, .limited(1024 * 1024));
    defer ar.free(data);
    if (!std.fs.path.isAbsolute(dir_path)) return error.AuthNotFound;
    var dir = try std.Io.Dir.openDirAbsolute(iog.get(), dir_path, .{});
    defer dir.close(iog.get());
    try fs_secure.atomicWriteAt(dir, "auth.json", data);
    std.log.warn("migrated auth from ~/.pi/agent/auth.json to ~/.pz/auth.json", .{});
}

/// Check if a resolved auth file path is a legacy ~/.pi/ path.
fn isLegacyPath(path: []const u8) bool {
    // Separator-agnostic: the legacy path is <home>/.pi/agent/auth.json, and
    // Windows spells the same path with backslashes.
    var it = std.mem.splitScalar(u8, path, std.fs.path.sep);
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, ".pi")) return true;
    }
    return false;
}

// ── Loading ────────────────────────────────────────────────────────────

pub fn load(alloc: std.mem.Allocator) !auth.Result {
    return loadForProvider(alloc, .anthropic);
}

pub fn loadForProvider(alloc: std.mem.Allocator, provider: Provider) !auth.Result {
    return loadForProviderWithHooks(alloc, provider, .{});
}

pub fn loadForProviderWithHooks(alloc: std.mem.Allocator, provider: Provider, hooks: Hooks) !auth.Result {
    return loadForProviderHome(alloc, hooks, provider);
}

fn loadForProviderHome(
    alloc: std.mem.Allocator,
    hooks: Hooks,
    provider: Provider,
) !auth.Result {
    var arena = std.heap.ArenaAllocator.init(alloc);
    errdefer arena.deinit();
    const ar = arena.allocator();

    if (!hooks.lock.auth) if (authFromEnv(try providerEnvAuth(ar, provider))) |a| {
        return .{ .arena = arena, .auth = a };
    };

    const home = try resolveHome(ar, hooks);
    return .{
        .arena = arena,
        .auth = try loadFileAuthForProvider(ar, home, provider),
    };
}

fn loadFileAuth(alloc: std.mem.Allocator, home: []const u8) !Auth {
    return loadFileAuthForProvider(alloc, home, .anthropic);
}

/// Only a file that is not there means "no stored credential". Any other read
/// failure (access denied, a file over the 1 MiB cap) is returned as itself, so
/// the caller fails closed instead of falling through to another credential source.
fn notFoundOnly(err: anyerror) anyerror {
    return if (err == error.FileNotFound) error.AuthNotFound else err;
}

pub fn loadFileAuthForProvider(alloc: std.mem.Allocator, home: []const u8, provider: Provider) !Auth {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const ar = arena.allocator();

    const path = try findAuthFile(ar, home);
    const is_legacy = isLegacyPath(path);

    // Legacy path: use openConfined for safe read
    const raw = if (is_legacy) blk: {
        const dir_path = std.fs.path.dirname(path) orelse return error.AuthNotFound;
        var dir = try iog.cwd().openDir(iog.get(), dir_path, .{});
        defer dir.close(iog.get());
        const basename = std.fs.path.basename(path);
        const file = fs_secure.openConfined(dir, basename, .{}) catch |err| return notFoundOnly(err);
        defer file.close(iog.get());
        break :blk iog.readFileAllocHandle(ar, file, 1024 * 1024) catch |err| return notFoundOnly(err);
    } else blk: {
        break :blk iog.cwd().readFileAlloc(iog.get(), path, ar, .limited(1024 * 1024)) catch |err| return notFoundOnly(err);
    };

    // Strict parsing: an unknown field is a corrupt file, never a silently
    // ignored one. The legacy ~/.pi path is migrated by findAuthFile before
    // this point, so the file read here is always the primary one.
    const parsed = std.json.parseFromSlice(AuthFile, ar, raw, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = false,
    }) catch return error.AuthCorrupt;
    const entry = switch (provider) {
        .anthropic => parsed.value.anthropic,
        .openai => parsed.value.openai,
        .google => parsed.value.google,
        .google_gemini_cli => parsed.value.@"google-gemini-cli",
        .google_antigravity => parsed.value.@"google-antigravity",
    } orelse return error.AuthNotFound;

    const AuthType = enum { oauth, api_key };
    const auth_map = std.StaticStringMap(AuthType).initComptime(.{
        .{ "oauth", .oauth },
        .{ "api_key", .api_key },
    });
    const typ = entry.type orelse return error.AuthNotFound;
    const resolved = auth_map.get(typ) orelse return error.AuthNotFound;
    return switch (resolved) {
        .oauth => blk: {
            const access = entry.access orelse return error.AuthNotFound;
            const refresh = entry.refresh orelse return error.AuthNotFound;
            const access_duped = try alloc.dupe(u8, access);
            errdefer alloc.free(access_duped);
            const refresh_duped = try alloc.dupe(u8, refresh);
            errdefer alloc.free(refresh_duped);
            const expires = entry.expires orelse 0;
            break :blk .{ .oauth = .{
                .access = access_duped,
                .refresh = refresh_duped,
                .expires = if (expires == 0) 0 else expires, // 0 = always-expired, triggers refresh
            } };
        },
        .api_key => blk: {
            const key = entry.key orelse return error.AuthNotFound;
            // The provider's own `env` block resolves the key's `$VAR`
            // references, before the process environment.
            const scope = try envScope(ar, entry.env);
            const key_value = switch (try models_json.resolveKey(ar, key, &processEnvLookup, scope)) {
                .literal => |v| copied: {
                    // The resolved copy lives in the inner arena and is the
                    // key: the caller gets its own copy, and this one is
                    // wiped before the arena hands the bytes back.
                    defer models_json.freeResolvedKey(ar, v);
                    break :copied try alloc.dupe(u8, v);
                },
                .command => |cmd| {
                    // A stored key is a key, not a command: pz never runs a
                    // program out of auth.json.
                    defer models_json.freeResolvedKey(ar, cmd);
                    return error.AuthNotFound;
                },
            };
            break :blk .{ .api_key = key_value };
        },
    };
}

/// The provider's own `env` block, read from the stored entry.
///
/// The values are used before the process environment: a provider can carry
/// its own values without the user exporting them (pi's provider-scoped
/// environment).
fn envScope(ar: std.mem.Allocator, block: ?std.json.Value) (std.mem.Allocator.Error || models_json.Error || error{AuthCorrupt})!models_json.EnvScope {
    const value = block orelse return .{};
    const obj = switch (value) {
        .object => |o| o,
        else => return error.AuthCorrupt,
    };
    var values: std.ArrayListUnmanaged(models_json.EnvScope.EnvValue) = .empty;
    errdefer values.deinit(ar);
    for (obj.keys()) |k| {
        const v = obj.get(k) orelse continue;
        const s = switch (v) {
            .string => |x| x,
            else => return error.AuthCorrupt,
        };
        try values.append(ar, .{ .name = k, .value = s });
    }
    return .{ .values = try values.toOwnedSlice(ar) };
}

/// The process environment, as a stored key's template reads it.
fn processEnvLookup(name: []const u8) ?[]const u8 {
    return @import("../../env.zig").lookup(name);
}

// ── Saving ─────────────────────────────────────────────────────────────

/// Shared read-modify-write for auth entries (OAuth tokens and API keys).
pub fn saveAuthEntry(alloc: std.mem.Allocator, home: []const u8, provider: Provider, entry: AuthEntry) !void {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const ar = arena.allocator();

    const home_dup = try ar.dupe(u8, home);
    const dir_path = try primaryAuthDir(ar, home_dup);
    try fs_secure.ensureDirPath(dir_path);
    const path = try authFilePath(ar, home_dup);

    var auth_file: AuthFile = .{};
    if (iog.cwd().readFileAlloc(iog.get(), path, ar, .limited(1024 * 1024))) |raw| {
        auth_file = (try std.json.parseFromSlice(AuthFile, ar, raw, .{
            .allocate = .alloc_always,
            .ignore_unknown_fields = false,
        })).value;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }

    switch (provider) {
        .anthropic => auth_file.anthropic = entry,
        .openai => auth_file.openai = entry,
        .google => auth_file.google = entry,
        .google_gemini_cli => auth_file.@"google-gemini-cli" = entry,
        .google_antigravity => auth_file.@"google-antigravity" = entry,
    }

    const out = try std.json.Stringify.valueAlloc(ar, auth_file, .{ .whitespace = .indent_2 });
    try atomicAuthWrite(dir_path, "auth.json", out);
}

/// Atomic auth file write: temp + fsync + rename into dir_path.
fn atomicAuthWrite(dir_path: []const u8, name: []const u8, data: []const u8) !void {
    var dir = if (std.fs.path.isAbsolute(dir_path))
        try std.Io.Dir.openDirAbsolute(iog.get(), dir_path, .{})
    else
        try iog.cwd().openDir(iog.get(), dir_path, .{});
    defer dir.close(iog.get());
    try fs_secure.atomicWriteAt(dir, name, data);
}

pub fn saveOAuthForProviderWithHooks(alloc: std.mem.Allocator, provider: Provider, oauth: OAuth, hooks: Hooks) !void {
    // A completed `/login` in a Pi profile writes pi's OAuth credential into
    // the profile's auth.json, the file pi reads back.
    if (hooks.profile_auth_path) |path| {
        return pi_auth.write(alloc, path, providerName(provider), .{ .oauth = .{
            .access = oauth.access,
            .refresh = oauth.refresh,
            .expires = oauth.expires,
        } }, .{});
    }
    const home = try resolveHome(alloc, hooks);
    defer alloc.free(home);
    return saveOAuthForProviderHome(alloc, home, provider, oauth);
}

fn saveOAuthForProviderHome(alloc: std.mem.Allocator, home: []const u8, provider: Provider, oauth: OAuth) !void {
    return saveAuthEntry(alloc, home, provider, .{
        .type = "oauth",
        .access = oauth.access,
        .refresh = oauth.refresh,
        .expires = oauth.expires,
    });
}

fn saveApiKeyHome(alloc: std.mem.Allocator, home: []const u8, provider: Provider, key: []const u8) !void {
    return saveApiKeyHomeWithHooks(alloc, home, provider, key, .{});
}

fn saveApiKeyHomeWithHooks(alloc: std.mem.Allocator, home: []const u8, provider: Provider, key: []const u8, hooks: Hooks) !void {
    try emitAuthAudit(alloc, hooks, 1, provider, "save_api_key", "api_key", .ok, .info, .{ .text = "api key save start", .vis = .@"pub" });
    saveApiKeyHomeRaw(alloc, home, provider, key) catch |err| {
        try emitAuthAudit(alloc, hooks, 2, provider, "save_api_key", "api_key", .fail, .err, .{ .text = @errorName(err), .vis = .mask });
        return err;
    };
    try emitAuthAudit(alloc, hooks, 2, provider, "save_api_key", "api_key", .ok, .notice, .{ .text = "api key save complete", .vis = .@"pub" });
}

fn saveApiKeyHomeRaw(alloc: std.mem.Allocator, home: []const u8, provider: Provider, key: []const u8) !void {
    return saveAuthEntry(alloc, home, provider, .{ .type = "api_key", .key = key });
}

/// Save API key for a provider. Writes to primary auth dir (~/.pz/).
pub fn saveApiKey(alloc: std.mem.Allocator, provider: Provider, key: []const u8) !void {
    return saveApiKeyWithHooks(alloc, provider, key, .{});
}

pub fn saveApiKeyWithHooks(alloc: std.mem.Allocator, provider: Provider, key: []const u8, hooks: Hooks) !void {
    // A Pi profile's `/login <provider> <key>` stores pi's credential in pi's
    // file: `{"<provider>":{"type":"api_key","key":…}}` next to the profile's
    // models.json.
    if (hooks.profile_auth_path) |path| {
        try emitAuthAudit(alloc, hooks, 1, provider, "save_api_key", "api_key", .ok, .info, .{ .text = "api key save start", .vis = .@"pub" });
        pi_auth.write(alloc, path, providerName(provider), .{ .api_key = .{ .spec = key } }, .{}) catch |err| {
            try emitAuthAudit(alloc, hooks, 2, provider, "save_api_key", "api_key", .fail, .err, .{ .text = @errorName(err), .vis = .mask });
            return err;
        };
        try emitAuthAudit(alloc, hooks, 2, provider, "save_api_key", "api_key", .ok, .notice, .{ .text = "api key save complete", .vis = .@"pub" });
        return;
    }
    const home = try resolveHome(alloc, hooks);
    defer alloc.free(home);
    return saveApiKeyHomeWithHooks(alloc, home, provider, key, hooks);
}

// ── List / Logout ──────────────────────────────────────────────────────

/// List providers that have credentials stored (merges all auth files).
pub fn listLoggedIn(alloc: std.mem.Allocator, home: ?[]const u8) ![]Provider {
    return listLoggedInWithHooks(alloc, home, .{});
}

/// The providers the run's credential store holds.
///
/// A Pi-profile run's store is the profile's auth.json, so the list is pi's
/// entries; a native run reads pz's own `~/.pz/auth.json` under `home`.
pub fn listLoggedInWithHooks(alloc: std.mem.Allocator, home: ?[]const u8, hooks: Hooks) ![]Provider {
    if (hooks.profile_auth_path) |path| return listLoggedInPi(alloc, path);
    const h = home orelse return try alloc.alloc(Provider, 0);
    return listLoggedInHome(alloc, h);
}

/// pi's `AuthStorage.list` over a profile's auth.json: every stored provider,
/// in file order, mapped to the providers pz has a login for.
fn listLoggedInPi(alloc: std.mem.Allocator, path: []const u8) ![]Provider {
    var file = pi_auth.load(alloc, path) catch |err| switch (err) {
        error.FileNotFound => return try alloc.alloc(Provider, 0),
        else => return err,
    };
    defer file.deinit();
    var result = std.ArrayList(Provider).empty;
    errdefer result.deinit(alloc);
    for (file.entries) |entry| {
        const provider = parseAuthProvider(entry.provider) orelse continue;
        try result.append(alloc, provider);
    }
    return try result.toOwnedSlice(alloc);
}

/// The provider a pi auth.json id names, or null for an id pz has no login for.
fn parseAuthProvider(name: []const u8) ?Provider {
    for (auth.provider_names, 0..) |known, i| {
        if (std.mem.eql(u8, known, name)) return @enumFromInt(i);
    }
    return null;
}

fn listLoggedInHome(alloc: std.mem.Allocator, home: []const u8) ![]Provider {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const ar = arena.allocator();

    var merged: AuthFile = .{};
    const path = authFilePath(ar, home) catch return try alloc.alloc(Provider, 0);
    const raw = iog.cwd().readFileAlloc(iog.get(), path, ar, .limited(1024 * 1024)) catch return try alloc.alloc(Provider, 0);
    const parsed = std.json.parseFromSlice(AuthFile, ar, raw, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = false,
    }) catch return error.AuthCorrupt;
    merged.anthropic = parsed.value.anthropic;
    merged.openai = parsed.value.openai;
    merged.google = parsed.value.google;

    var result = std.ArrayList(Provider).empty;
    errdefer result.deinit(alloc);
    if (merged.anthropic != null) try result.append(alloc, .anthropic);
    if (merged.openai != null) try result.append(alloc, .openai);
    if (merged.google != null) try result.append(alloc, .google);
    if (merged.@"google-gemini-cli" != null) try result.append(alloc, .google_gemini_cli);
    if (merged.@"google-antigravity" != null) try result.append(alloc, .google_antigravity);
    return try result.toOwnedSlice(alloc);
}

/// Remove credentials for a provider from all auth files.
pub fn logout(alloc: std.mem.Allocator, provider: Provider) !void {
    return logoutWithHooks(alloc, provider, .{});
}

pub fn logoutWithHooks(alloc: std.mem.Allocator, provider: Provider, hooks: Hooks) !void {
    // A Pi profile's `/logout` removes pi's entry from the profile's
    // auth.json and leaves every other provider's entry there.
    if (hooks.profile_auth_path) |path| {
        try emitAuthAudit(alloc, hooks, 1, provider, "logout", "stored", .ok, .info, .{ .text = "logout start", .vis = .@"pub" });
        pi_auth.write(alloc, path, providerName(provider), null, .{}) catch |err| {
            try emitAuthAudit(alloc, hooks, 2, provider, "logout", "stored", .fail, .err, .{ .text = @errorName(err), .vis = .mask });
            return err;
        };
        try emitAuthAudit(alloc, hooks, 2, provider, "logout", "stored", .ok, .notice, .{ .text = "logout complete", .vis = .@"pub" });
        return;
    }
    const home = try resolveHome(alloc, hooks);
    defer alloc.free(home);
    return logoutHomeWithHooks(alloc, home, provider, hooks);
}

fn logoutHomeWithHooks(alloc: std.mem.Allocator, home: []const u8, provider: Provider, hooks: Hooks) !void {
    try emitAuthAudit(alloc, hooks, 1, provider, "logout", "stored", .ok, .info, .{ .text = "logout start", .vis = .@"pub" });
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const ar = arena.allocator();

    const home_dup = try ar.dupe(u8, home);
    const dir_path = try primaryAuthDir(ar, home_dup);
    const path = try authFilePath(ar, home_dup);
    const raw = iog.cwd().readFileAlloc(iog.get(), path, ar, .limited(1024 * 1024)) catch |err| {
        if (err == error.FileNotFound) {
            try emitAuthAudit(alloc, hooks, 2, provider, "logout", "stored", .ok, .notice, .{ .text = "logout noop", .vis = .@"pub" });
            return;
        }
        try emitAuthAudit(alloc, hooks, 2, provider, "logout", "stored", .fail, .err, .{ .text = @errorName(err), .vis = .mask });
        return err;
    };
    var parsed = std.json.parseFromSlice(AuthFile, ar, raw, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = false,
    }) catch {
        try emitAuthAudit(alloc, hooks, 2, provider, "logout", "stored", .fail, .err, .{ .text = "AuthCorrupt", .vis = .mask });
        return error.AuthCorrupt;
    };

    switch (provider) {
        .anthropic => parsed.value.anthropic = null,
        .openai => parsed.value.openai = null,
        .google => parsed.value.google = null,
        .google_gemini_cli => parsed.value.@"google-gemini-cli" = null,
        .google_antigravity => parsed.value.@"google-antigravity" = null,
    }

    const out = try std.json.Stringify.valueAlloc(ar, parsed.value, .{ .whitespace = .indent_2 });
    atomicAuthWrite(dir_path, "auth.json", out) catch |err| {
        try emitAuthAudit(alloc, hooks, 2, provider, "logout", "stored", .fail, .err, .{ .text = @errorName(err), .vis = .mask });
        return err;
    };
    try emitAuthAudit(alloc, hooks, 2, provider, "logout", "stored", .ok, .notice, .{ .text = "logout complete", .vis = .@"pub" });
}

// ── Audit helper ───────────────────────────────────────────────────────

pub fn emitAuthAudit(
    alloc: std.mem.Allocator,
    hooks: Hooks,
    seq: u64,
    provider: Provider,
    op: []const u8,
    mech: []const u8,
    out: audit.Outcome,
    sev: audit.Severity,
    msg: audit.Str,
) !void {
    if (hooks.audit_emitter) |e| try e.emit(alloc, .{
        .ts_ms = hooks.now_ms(),
        .sid = "auth",
        .seq = seq,
        .outcome = out,
        .severity = sev,
        .actor = .{ .kind = .sys },
        .res = .{
            .kind = .auth,
            .name = .{ .text = providerName(provider), .vis = .@"pub" },
            .op = op,
        },
        .msg = msg,
        .data = .{
            .auth = .{
                .mechanism = mech,
                .subject = .{ .text = providerName(provider), .vis = .@"pub" },
            },
        },
    });
}

// ── Tests ──────────────────────────────────────────────────────────────

const AuditRows = struct {
    emitter: audit.Emitter = .{ .vt = &audit.Emitter.Bind(@This(), emitAudit).vt },
    rows: std.ArrayListUnmanaged([]u8) = .empty,

    fn deinit(self: *@This(), alloc: std.mem.Allocator) void {
        for (self.rows.items) |row| alloc.free(row);
        self.rows.deinit(alloc);
    }

    fn emitAudit(self: *@This(), alloc: std.mem.Allocator, ent: audit.Entry) !void {
        const raw = try audit.encodeAlloc(alloc, ent);
        try self.rows.append(alloc, raw);
    }
};

test "saveApiKeyHome writes provider auth without process HOME" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const home = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(home);

    try saveApiKeyHome(std.testing.allocator, home, .openai, "sk-openai");

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = try loadFileAuthForProvider(arena.allocator(), home, .openai);
    try oh.snap(@src(),
        \\core.providers.auth.Auth
        \\  .api_key: []const u8
        \\    "sk-openai"
    ).expectEqual(a);

    if (builtin.os.tag != .windows) {
        const st = try tmp.dir.statFile(iog.get(), ".pz/auth.json", .{});
        try std.testing.expectEqual(@as(u32, @intCast(fs_secure.file_mode)), @import("../testutil/mode_bits.zig").of(st) & 0o777);
    }
}

test "auth audit covers api key save" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const home = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(home);

    var rows = AuditRows{};
    defer rows.deinit(std.testing.allocator);
    try saveApiKeyHomeWithHooks(std.testing.allocator, home, .openai, "sk-openai", .{
        .audit_emitter = &rows.emitter,
        .now_ms = struct {
            fn f() i64 {
                return 11;
            }
        }.f,
    });

    const joined = try std.mem.join(std.testing.allocator, "\n", rows.rows.items);
    defer std.testing.allocator.free(joined);
    try oh.snap(@src(),
        \\[]u8
        \\  "{"v":1,"ts_ms":11,"sid":"auth","seq":1,"kind":"auth","sev":"info","out":"ok","actor":{"kind":"sys"},"res":{"kind":"auth","name":{"text":"openai","vis":"pub"},"op":"save_api_key"},"msg":{"text":"api key save start","vis":"pub"},"data":{"mech":"api_key","sub":{"text":"openai","vis":"pub"}},"attrs":[]}
        \\{"v":1,"ts_ms":11,"sid":"auth","seq":2,"kind":"auth","sev":"notice","out":"ok","actor":{"kind":"sys"},"res":{"kind":"auth","name":{"text":"openai","vis":"pub"},"op":"save_api_key"},"msg":{"text":"api key save complete","vis":"pub"},"data":{"mech":"api_key","sub":{"text":"openai","vis":"pub"}},"attrs":[]}"
    ).expectEqual(joined);
}

test "auth audit covers logout" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const home = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(home);
    try saveApiKeyHome(std.testing.allocator, home, .anthropic, "sk-ant");

    var rows = AuditRows{};
    defer rows.deinit(std.testing.allocator);
    try logoutHomeWithHooks(std.testing.allocator, home, .anthropic, .{
        .audit_emitter = &rows.emitter,
        .now_ms = struct {
            fn f() i64 {
                return 44;
            }
        }.f,
    });

    const joined = try std.mem.join(std.testing.allocator, "\n", rows.rows.items);
    defer std.testing.allocator.free(joined);
    try oh.snap(@src(),
        \\[]u8
        \\  "{"v":1,"ts_ms":44,"sid":"auth","seq":1,"kind":"auth","sev":"info","out":"ok","actor":{"kind":"sys"},"res":{"kind":"auth","name":{"text":"anthropic","vis":"pub"},"op":"logout"},"msg":{"text":"logout start","vis":"pub"},"data":{"mech":"stored","sub":{"text":"anthropic","vis":"pub"}},"attrs":[]}
        \\{"v":1,"ts_ms":44,"sid":"auth","seq":2,"kind":"auth","sev":"notice","out":"ok","actor":{"kind":"sys"},"res":{"kind":"auth","name":{"text":"anthropic","vis":"pub"},"op":"logout"},"msg":{"text":"logout complete","vis":"pub"},"data":{"mech":"stored","sub":{"text":"anthropic","vis":"pub"}},"attrs":[]}"
    ).expectEqual(joined);
}

test "listLoggedInHome returns stored providers without leaks" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const home = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(home);

    try saveApiKeyHome(std.testing.allocator, home, .anthropic, "sk-ant");
    try saveApiKeyHome(std.testing.allocator, home, .openai, "sk-openai");

    const providers = try listLoggedInHome(std.testing.allocator, home);
    defer std.testing.allocator.free(providers);

    var out_buf = std.ArrayList(u8).empty;
    defer out_buf.deinit(std.testing.allocator);
    for (providers) |provider| {
        try out_buf.appendSlice(std.testing.allocator, providerName(provider));
        try out_buf.append(std.testing.allocator, '\n');
    }

    try oh.snap(@src(),
        \\[]u8
        \\  "anthropic
        \\openai
        \\"
    ).expectEqual(out_buf.items);
}

test "auth lock still allows canonical file auth" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const home = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(home);
    try saveApiKeyHome(std.testing.allocator, home, .openai, "sk-file");

    const Home = struct {
        var path: []const u8 = undefined;

        fn get(alloc: std.mem.Allocator, key: []const u8) !?[]u8 {
            try std.testing.expectEqualStrings("HOME", key);
            return try alloc.dupe(u8, path);
        }
    };
    Home.path = home;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();

    const resolved = try resolveHome(ar, .{
        .lock = .{ .auth = true },
        .get_home = Home.get,
    });
    const got = try loadFileAuthForProvider(ar, resolved, .openai);
    const key = switch (got) {
        .api_key => |v| try std.testing.allocator.dupe(u8, v),
        else => return error.TestUnexpectedResult,
    };
    defer std.testing.allocator.free(key);

    try oh.snap(@src(),
        \\[]u8
        \\  "sk-file"
    ).expectEqual(key);
}

test "saveApiKeyWithHooks rejects home override under auth lock" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const home = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(home);

    try std.testing.expectError(error.AuthStoreLocked, saveApiKeyWithHooks(std.testing.allocator, .openai, "sk-openai", .{
        .home_override = home,
        .lock = .{ .auth = true },
    }));
}

test "authFromEnv prefers oauth token over api key" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    const a = authFromEnv(.{
        .oauth = "sk-ant-oat-123",
        .api_key = "sk-ant-123",
    }) orelse return error.TestUnexpectedResult;
    try oh.snap(@src(),
        \\core.providers.auth.Auth
        \\  .oauth: core.providers.auth.OAuth
        \\    .access: []const u8
        \\      "sk-ant-oat-123"
        \\    .refresh: []const u8
        \\      ""
        \\    .expires: i64 = 9223372036854775807
    ).expectEqual(a);
}

test "authFromEnv uses api key when oauth token is missing" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    const a = authFromEnv(.{
        .oauth = null,
        .api_key = "sk-ant-123",
    }) orelse return error.TestUnexpectedResult;
    try oh.snap(@src(),
        \\core.providers.auth.Auth
        \\  .api_key: []const u8
        \\    "sk-ant-123"
    ).expectEqual(a);
}

test "loadFileAuth parses anthropic api_key entry" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), ".pz");
    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = ".pz/auth.json",
        .data =
        \\{
        \\  "anthropic": {
        \\    "type": "api_key",
        \\    "key": "sk-ant-file"
        \\  }
        \\}
        ,
    });

    const home = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(home);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = try loadFileAuth(arena.allocator(), home);
    try oh.snap(@src(),
        \\core.providers.auth.Auth
        \\  .api_key: []const u8
        \\    "sk-ant-file"
    ).expectEqual(a);
}

test "loadFileAuth returns AuthNotFound when file is missing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const home = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(home);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const res = loadFileAuth(arena.allocator(), home);
    try std.testing.expectError(error.AuthNotFound, res);
}

test "findAuthFile migrates legacy .pi auth to .pz" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Create legacy auth only (no .pz/auth.json)
    try tmp.dir.createDirPath(iog.get(), ".pi/agent");
    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = ".pi/agent/auth.json",
        .data =
        \\{
        \\  "anthropic": {
        \\    "type": "api_key",
        \\    "key": "sk-legacy"
        \\  }
        \\}
        ,
    });

    const home = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(home);

    // Load should migrate and return from primary path
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = try loadFileAuth(arena.allocator(), home);
    try oh.snap(@src(),
        \\core.providers.auth.Auth
        \\  .api_key: []const u8
        \\    "sk-legacy"
    ).expectEqual(a);

    // Verify migrated file exists at primary path
    try tmp.dir.access(iog.get(), ".pz/auth.json", .{});
}

test "loadFileAuthForProvider parses openai oauth entry" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), ".pz");
    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = ".pz/auth.json",
        .data =
        \\{
        \\  "openai": {
        \\    "type": "oauth",
        \\    "access": "oa-access",
        \\    "refresh": "oa-refresh",
        \\    "expires": 123
        \\  }
        \\}
        ,
    });

    const home = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(home);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = try loadFileAuthForProvider(arena.allocator(), home, .openai);
    try oh.snap(@src(),
        \\core.providers.auth.Auth
        \\  .oauth: core.providers.auth.OAuth
        \\    .access: []const u8
        \\      "oa-access"
        \\    .refresh: []const u8
        \\      "oa-refresh"
        \\    .expires: i64 = 123
    ).expectEqual(a);
}

test "loadFileAuthForProvider returns AuthNotFound when provider missing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), ".pz");
    try tmp.dir.writeFile(iog.get(), .{
        .sub_path = ".pz/auth.json",
        .data =
        \\{
        \\  "anthropic": {
        \\    "type": "api_key",
        \\    "key": "sk-ant-file"
        \\  }
        \\}
        ,
    });

    const home = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(home);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.AuthNotFound, loadFileAuthForProvider(arena.allocator(), home, .openai));
}

test "loadFileAuthForProvider fails closed on corrupt auth" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), ".pz");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = ".pz/auth.json", .data = "not json" });
    const home = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(home);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.AuthCorrupt, loadFileAuthForProvider(arena.allocator(), home, .anthropic));
}

test "loadFileAuthForProvider rejects unknown fields" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), ".pz");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = ".pz/auth.json", .data = "{\"anthropic\":{\"type\":\"api_key\",\"key\":\"k\"},\"bogus\":1}" });
    const home = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(home);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.AuthCorrupt, loadFileAuthForProvider(arena.allocator(), home, .anthropic));
}

test "listLoggedInHome fails closed on corrupt auth" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), ".pz");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = ".pz/auth.json", .data = "garbage" });
    const home = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(home);
    try std.testing.expectError(error.AuthCorrupt, listLoggedInHome(std.testing.allocator, home));
}

test "logout removes provider entry from auth file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const home = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(home);

    // Save two providers
    try saveApiKeyHome(std.testing.allocator, home, .anthropic, "sk-ant");
    try saveApiKeyHome(std.testing.allocator, home, .openai, "sk-openai");

    // Logout anthropic
    try logoutHomeWithHooks(std.testing.allocator, home, .anthropic, .{});

    // Anthropic gone, openai remains
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.AuthNotFound, loadFileAuthForProvider(arena.allocator(), home, .anthropic));
    const oa = try loadFileAuthForProvider(arena.allocator(), home, .openai);
    try std.testing.expect(oa == .api_key);
}

test "P0-3 regression: listLoggedInHome deallocs cleanly with no providers" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const home = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    const result = try listLoggedInHome(alloc, home);
    defer alloc.free(result);
    try std.testing.expectEqual(@as(usize, 0), result.len);
}

test "P0-3 regression: listLoggedInHome deallocs cleanly with all providers" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const home = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    try saveApiKeyHome(alloc, home, .anthropic, "sk-a");
    try saveApiKeyHome(alloc, home, .openai, "sk-o");
    try saveApiKeyHome(alloc, home, .google, "sk-g");

    const result = try listLoggedInHome(alloc, home);
    defer alloc.free(result);
    try std.testing.expectEqual(@as(usize, 3), result.len);
}

test "P0-3 regression: listLoggedInHome deallocs cleanly on corrupt auth" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(iog.get(), ".pz");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = ".pz/auth.json", .data = "{invalid json" });
    const home = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    try std.testing.expectError(error.AuthCorrupt, listLoggedInHome(alloc, home));
}

test "PI140-P28-login a Pi profile's store is the profile's auth.json, in pi's format" {
    const alloc = std.testing.allocator;
    const testing = std.testing;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "home");
    try tmp.dir.createDirPath(iog.get(), "profile");
    const home = try iog.realpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const profile_dir = try iog.realpathAlloc(alloc, tmp.dir, "profile");
    defer alloc.free(profile_dir);
    const profile_path = try std.fs.path.join(alloc, &.{ profile_dir, "auth.json" });
    defer alloc.free(profile_path);
    // A credential another tool left in the profile: it must survive.
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "profile/auth.json", .data =
        \\{"openai-codex":{"type":"oauth","access":"codex-access","refresh":"codex-refresh","expires":4102444800000}}
    });

    const hooks: Hooks = .{ .home_override = home, .profile_auth_path = profile_path };

    // `/login anthropic <key>`: pi's api_key entry, in the profile's file.
    try saveApiKeyWithHooks(alloc, .anthropic, "sk-ant-api03-fixture", hooks);
    var file = try pi_auth.load(alloc, profile_path);
    defer file.deinit();
    try testing.expectEqualStrings("sk-ant-api03-fixture", file.get("anthropic").?.api_key.spec);
    try testing.expectEqualStrings("codex-refresh", file.get("openai-codex").?.oauth.refresh);

    // A completed OAuth login writes pi's oauth entry there too.
    try saveOAuthForProviderWithHooks(alloc, .openai, .{
        .access = "sk-openai-oauth",
        .refresh = "refresh-openai",
        .expires = 4102444800000,
    }, hooks);
    var after_oauth = try pi_auth.load(alloc, profile_path);
    defer after_oauth.deinit();
    try testing.expectEqualStrings("refresh-openai", after_oauth.get("openai").?.oauth.refresh);

    // `/logout` lists pi's entries (the ids pz has a login for) and removes one.
    // `openai-codex` is pi's id and has no pz login flow, so it is not a row.
    const logged_in = try listLoggedInWithHooks(alloc, home, hooks);
    defer alloc.free(logged_in);
    try testing.expectEqual(@as(usize, 2), logged_in.len);
    try logoutWithHooks(alloc, .openai, hooks);
    var after_logout = try pi_auth.load(alloc, profile_path);
    defer after_logout.deinit();
    try testing.expect(after_logout.get("openai") == null);
    try testing.expectEqualStrings("sk-ant-api03-fixture", after_logout.get("anthropic").?.api_key.spec);

    // pz's own store was never created: the profile owns the credentials.
    const native = try authFilePath(alloc, home);
    defer alloc.free(native);
    try testing.expectError(error.FileNotFound, iog.accessAbsolute(native, .{}));
}
