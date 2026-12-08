//! `credential-source.ts` of pi-web-access 0.33.0: how a configured credential
//! (`!command`, `$NAME`, `$$literal`, or the key itself) and its environment
//! variable become one value. Strings belong to the caller's arena.
//!
//! Commands run in the host platform's shell with the package's explicit
//! environment allowlist, a 5 s deadline, and bounded stdout and stderr.
const std = @import("std");
const builtin = @import("builtin");
const plugin = @import("../plugin.zig");
const unicode = @import("web_access_unicode.zig");

const Allocator = std.mem.Allocator;

const max_credential_bytes: usize = 16_384;

pub const Category = enum {
    @"invalid-source",
    @"command-failed",
    @"command-aborted",
    @"command-empty",
    @"command-invalid-output",
    @"command-output-too-large",
    @"command-timeout",
    @"environment-empty",
    @"oauth-credential-rejected",
};

pub const Resolved = union(enum) {
    /// The credential; null when neither source gave one.
    value: ?[]const u8,
    /// `CredentialResolutionError`'s message.
    failed: []const u8,
};

pub fn trim(value: []const u8) []const u8 {
    var start: usize = 0;
    var end = value.len;
    while (start < end) {
        const size = std.unicode.utf8ByteSequenceLength(value[start]) catch break;
        if (start + size > end) break;
        const cp = std.unicode.utf8Decode(value[start..][0..size]) catch break;
        if (!jsWhitespace(cp)) break;
        start += size;
    }
    while (end > start) {
        var begin = end - 1;
        while (begin > start and value[begin] & 0xc0 == 0x80) begin -= 1;
        const cp = std.unicode.utf8Decode(value[begin..end]) catch break;
        if (!jsWhitespace(cp)) break;
        end = begin;
    }
    return value[start..end];
}

pub fn jsWhitespace(cp: u21) bool {
    return switch (cp) {
        9...13, 32, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000, 0xfeff => true,
        else => false,
    };
}

fn normalize(value: ?[]const u8) ?[]const u8 {
    const trimmed = trim(value orelse return null);
    return if (trimmed.len == 0) null else trimmed;
}

/// `hasCredentialSource`.
pub fn has(configured: ?[]const u8, environment: ?[]const u8) bool {
    const source = normalize(configured);
    if (source) |s| if (s[0] == '!' or s[0] == '$') return true;
    return normalize(environment) != null or source != null;
}

/// The `CredentialResolutionError` message for `category`.
pub fn message(arena: Allocator, provider: []const u8, category: Category) Allocator.Error![]const u8 {
    const suffix = switch (category) {
        .@"command-aborted" => "aborted",
        .@"oauth-credential-rejected" => "OAuth token exchange rejected the credentials",
        else => @tagName(category),
    };
    return std.fmt.allocPrint(arena, "{s} credential resolution failed: {s}", .{ provider, suffix });
}

/// Whether `text` is a `CredentialResolutionError` message of `provider`.
pub fn isFailure(text: []const u8, provider: []const u8) bool {
    if (!std.mem.startsWith(u8, text, provider)) return false;
    const rest = text[provider.len..];
    const head = " credential resolution failed: ";
    if (!std.mem.startsWith(u8, rest, head)) return false;
    const suffix = rest[head.len..];
    if (std.mem.eql(u8, suffix, "aborted") or std.mem.eql(u8, suffix, "OAuth token exchange rejected the credentials")) return true;
    return std.meta.stringToEnum(Category, suffix) != null;
}

fn envName(source: []const u8) ?[]const u8 {
    if (source.len < 2 or source[0] != '$') return null;
    var name = source[1..];
    if (name[0] == '{') {
        if (name[name.len - 1] != '}') return null;
        name = name[1 .. name.len - 1];
    }
    if (name.len == 0 or !(std.ascii.isAlphabetic(name[0]) or name[0] == '_')) return null;
    for (name) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_')) return null;
    return name;
}

/// `resolveCredential`.
pub fn resolve(ctx: *const plugin.Ctx, arena: Allocator, provider: []const u8, configured: ?[]const u8, environment: ?[]const u8) Allocator.Error!Resolved {
    const source = normalize(configured);
    if (source) |s| {
        if (std.mem.startsWith(u8, s, "$$") or std.mem.startsWith(u8, s, "$!")) return .{ .value = s[1..] };
        if (s[0] == '!') return command(ctx, arena, provider, trim(s[1..]));
        if (s[0] == '$') {
            const name = envName(s) orelse return .{ .failed = try message(arena, provider, .@"invalid-source") };
            const value = normalize(try ctx.env.getOwned(arena, name)) orelse return .{ .failed = try message(arena, provider, .@"environment-empty") };
            return .{ .value = value };
        }
    }
    const value = normalize(environment) orelse source;
    return .{ .value = if (value) |v| try arena.dupe(u8, v) else null };
}

/// `COMMAND_ENVIRONMENT_NAMES` plus exact OP_SESSION_[A-Za-z0-9_]+ names.
const inherited = [_][]const u8{ "HOME", "USER", "LOGNAME", "OP_SERVICE_ACCOUNT_TOKEN", "PATH", "LANG", "LC_ALL", "LC_CTYPE", "TERM", "TMPDIR", "XDG_CONFIG_HOME", "XDG_RUNTIME_DIR", "DBUS_SESSION_BUS_ADDRESS", "SSH_AUTH_SOCK", "WSL_DISTRO_NAME", "WSL_INTEROP" };
pub const command_timeout_ms: u64 = 5000;

fn allowed(name: []const u8) bool {
    for (inherited) |fixed| if (std.mem.eql(u8, name, fixed)) return true;
    const prefix = "OP_SESSION_";
    if (!std.mem.startsWith(u8, name, prefix) or name.len == prefix.len) return false;
    for (name[prefix.len..]) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    return true;
}

fn command(ctx: *const plugin.Ctx, arena: Allocator, provider: []const u8, text: []const u8) Allocator.Error!Resolved {
    if (text.len == 0) return .{ .failed = try message(arena, provider, .@"invalid-source") };
    if (ctx.canceled()) return .{ .failed = try message(arena, provider, .@"command-aborted") };
    var snapshot = ctx.env.snapshot(arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SnapshotUnavailable => return .{ .failed = try message(arena, provider, .@"command-failed") },
    };
    defer snapshot.deinit();
    var environment: std.process.Environ.Map = .init(arena);
    defer environment.deinit();
    var entries = snapshot.iterator();
    while (entries.next()) |entry| if (allowed(entry.key_ptr.*)) {
        try environment.put(entry.key_ptr.*, entry.value_ptr.*);
    };
    const windows = builtin.os.tag == .windows;
    const shell = if (windows) (try ctx.env.getOwned(arena, "ComSpec")) orelse "cmd.exe" else "/bin/sh";
    const argv: []const []const u8 = if (windows) &.{ shell, "/d", "/s", "/c", text } else &.{ shell, "-c", text };
    const ran = ctx.proc.request(arena, .{
        .argv = argv,
        .env_map = &environment,
        .stdout_limit = max_credential_bytes + 1,
        .stderr_limit = max_credential_bytes + 1,
        .timeout_ms = command_timeout_ms,
        .cancel = ctx.cancel,
    }) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        const category: Category = if (ctx.canceled() or err == error.Aborted) .@"command-aborted" else switch (err) {
            error.TimedOut => .@"command-timeout",
            error.OutputTooLarge => .@"command-output-too-large",
            else => .@"command-failed",
        };
        return .{ .failed = try message(arena, provider, category) };
    };
    if (ran.stdout.len > max_credential_bytes or ran.stderr.len > max_credential_bytes + 1) {
        return .{ .failed = try message(arena, provider, .@"command-output-too-large") };
    }
    if (ctx.canceled()) return .{ .failed = try message(arena, provider, .@"command-aborted") };
    if (ran.code == null or ran.code.? != 0) return .{ .failed = try message(arena, provider, .@"command-failed") };
    // execAsync({encoding:"utf8"}) and Buffer.toString("utf8") replace invalid
    // sequences before Buffer.byteLength and trim, including incomplete tails.
    const stdout = try unicode.jsDecodeUtf8(arena, ran.stdout);
    if (stdout.len > max_credential_bytes) return .{ .failed = try message(arena, provider, .@"command-output-too-large") };
    const value = trim(stdout);
    if (value.len == 0) return .{ .failed = try message(arena, provider, .@"command-empty") };
    for (value) |c| if (c < 0x20 or c == 0x7f) return .{ .failed = try message(arena, provider, .@"command-invalid-output") };
    return .{ .value = value };
}

test "normalize, has, envName and failure messages follow credential-source.ts" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    try std.testing.expect(has("  !cmd ", null));
    try std.testing.expect(has("$X", null));
    try std.testing.expect(has(null, " k "));
    try std.testing.expect(!has("  ", "\t"));
    try std.testing.expectEqualStrings("A_1", envName("$A_1").?);
    try std.testing.expectEqualStrings("A_1", envName("${A_1}").?);
    try std.testing.expect(envName("$1A") == null);
    try std.testing.expect(envName("${A") == null);
    try std.testing.expect(envName("$A-B") == null);
    try std.testing.expect(envName("$") == null);
    const m = try message(a.allocator(), "Gemini", .@"oauth-credential-rejected");
    try std.testing.expectEqualStrings("Gemini credential resolution failed: OAuth token exchange rejected the credentials", m);
    try std.testing.expect(isFailure(m, "Gemini"));
    try std.testing.expect(isFailure(try message(a.allocator(), "X", .@"command-aborted"), "X"));
    try std.testing.expect(!isFailure("Gemini credential resolution failed: nope", "Gemini"));
}
