//! D-12 (owner, 11-02): Pi's own agent directory.
//!
//! Pi 1.4.0 `config.js:getAgentDir()` reads `PI_CODING_AGENT_DIR` through
//! `utils/paths.js:normalizePath` — so a leading `~` is the home directory and,
//! on Windows, a git-bash style path is converted to one native Windows opens —
//! and falls back to `path.join(os.homedir(), ".pi", "agent")`. Node's
//! `os.homedir()` is `USERPROFILE` on Windows and `HOME` elsewhere.
//!
//! pz resolves the same directory so that plain `pz` is a drop-in for `pi`: it
//! starts in Pi-profile mode with that directory when the directory exists, and
//! `--native` / `PZ_NATIVE=1` opts out (`app/cli.zig`, `app/args.zig`).

const std = @import("std");
const config = @import("config.zig");
const iog = @import("iog");

pub const Error = error{OutOfMemory};

/// `os.homedir()` of the run, which is the home Pi resolves `~` and
/// `~/.pi/agent` against. On Windows `USERPROFILE` wins over `HOME`: a
/// git-bash `HOME` such as `/c/Users/x` is not a path the Windows APIs open.
pub fn homeDir(env: config.Env, windows: bool) ?[]const u8 {
    return config.selectedHome(env.home, env.userprofile, windows, true);
}

/// `config.js:getAgentDir()`: `PI_CODING_AGENT_DIR` when it is set and not
/// empty, `<home>/.pi/agent` otherwise. Null when there is no home directory to
/// resolve either against; the caller then has no Pi profile to start in.
///
/// The returned path is owned by the caller. A relative value stays relative,
/// as it does in Pi, and resolves against the working directory of the run.
pub fn resolve(alloc: std.mem.Allocator, env: config.Env, windows: bool) Error!?[]u8 {
    const home = homeDir(env, windows);
    if (env.pi_coding_agent_dir) |raw| {
        // Pi tests the variable for truth: an empty value is unset.
        if (raw.len != 0) return try fromEnv(alloc, raw, home, windows);
    }
    const root = home orelse return null;
    return try joinFrom(alloc, root, &.{ ".pi", "agent" }, separator(windows));
}

/// True when `path` names an existing directory. A file at the path is not an
/// agent directory, and a path this process may not open is not one either: pz
/// then runs its native mode, which is the no-profile case of D-12.
pub fn isDirectory(path: []const u8) bool {
    var dir = std.Io.Dir.openDirAbsolute(iog.get(), path, .{}) catch return false;
    dir.close(iog.get());
    return true;
}

/// `PZ_NATIVE`: `1` and `true` keep pz native whichever agent directory
/// exists; `0`, `false` and an empty value leave D-12 in force. Any other value
/// is refused rather than guessed at, the way `PZ_OFFLINE` is (`cli.zig`):
/// a typo must not quietly change which mode the run starts in.
pub fn nativeFromEnv(env: config.Env) error{InvalidNativeEnv}!bool {
    const raw = env.pz_native orelse return false;
    if (raw.len == 0) return false;
    if (std.mem.eql(u8, raw, "1") or std.ascii.eqlIgnoreCase(raw, "true")) return true;
    if (std.mem.eql(u8, raw, "0") or std.ascii.eqlIgnoreCase(raw, "false")) return false;
    return error.InvalidNativeEnv;
}

fn separator(windows: bool) u8 {
    return if (windows) '\\' else '/';
}

fn isSeparator(byte: u8) bool {
    return byte == '/' or byte == '\\';
}

/// `normalizePath` of `utils/paths.js:63-82` with `expandTilde` set: a Windows
/// shell path is converted first, then `~` and `~/…` (and, on Windows, `~\…`)
/// are resolved against the home directory. Everything else is the value as
/// given.
fn fromEnv(alloc: std.mem.Allocator, raw: []const u8, home: ?[]const u8, windows: bool) Error![]u8 {
    var converted: ?[]u8 = null;
    defer if (converted) |owned| alloc.free(owned);
    var value = raw;
    if (windows) {
        converted = try windowsShellPath(alloc, raw);
        value = converted.?;
    }
    if (home) |root| {
        if (std.mem.eql(u8, value, "~")) return alloc.dupe(u8, root);
        const tilde_prefixed = std.mem.startsWith(u8, value, "~/") or
            (windows and std.mem.startsWith(u8, value, "~\\"));
        if (tilde_prefixed) {
            if (value.len == 2) return alloc.dupe(u8, root);
            return try joinFrom(alloc, root, &.{value[2..]}, separator(windows));
        }
    }
    return alloc.dupe(u8, value);
}

/// `normalizeWindowsShellPath` of `utils/paths.js:50-60`: Git Bash, MSYS,
/// Cygwin and WSL spell a drive as `/c/Users/x`, `/mnt/c/Users/x` or
/// `/cygdrive/c/x`, and native Windows APIs do not open that. Any other value,
/// including `//server/share`, is returned unchanged.
fn windowsShellPath(alloc: std.mem.Allocator, value: []const u8) Error![]u8 {
    if (!std.mem.startsWith(u8, value, "/")) return alloc.dupe(u8, value);
    if (std.mem.startsWith(u8, value, "//")) return alloc.dupe(u8, value);
    if (std.mem.indexOfScalar(u8, value, '\\') != null) return alloc.dupe(u8, value);
    var rest = value[1..];
    if (std.mem.startsWith(u8, rest, "mnt/")) {
        rest = rest["mnt/".len..];
    } else if (std.mem.startsWith(u8, rest, "cygdrive/")) {
        rest = rest["cygdrive/".len..];
    }
    if (rest.len == 0 or !std.ascii.isAlphabetic(rest[0])) return alloc.dupe(u8, value);
    if (rest.len > 1 and rest[1] != '/') return alloc.dupe(u8, value);
    const suffix = if (rest.len > 2) rest[2..] else "";
    const out = try alloc.alloc(u8, 3 + suffix.len);
    out[0] = std.ascii.toUpper(rest[0]);
    out[1] = ':';
    out[2] = '\\';
    for (suffix, out[3..]) |byte, *dest| dest.* = if (byte == '/') '\\' else byte;
    return out;
}

/// `path.join(root, parts)` with the separator of `windows`.
///
/// The separator is a parameter, not `std.fs.path.sep`, so that the Windows
/// rule is the same function on every host and its test does not have to be a
/// Windows test. A trailing separator on `root` is dropped, so a home of
/// `/home/user/` joins to `/home/user/.pi/agent` as Node's `join` does.
fn joinFrom(alloc: std.mem.Allocator, root: []const u8, parts: []const []const u8, separator_byte: u8) Error![]u8 {
    var end = root.len;
    while (end > 1 and isSeparator(root[end - 1])) {
        // Keep a drive root (`C:\`) and a POSIX root (`/`) intact.
        if (end == 3 and root[1] == ':') break;
        end -= 1;
    }
    const head = root[0..end];
    var length = head.len;
    for (parts) |part| length += 1 + part.len;
    const out = try alloc.alloc(u8, length);
    @memcpy(out[0..head.len], head);
    var at = head.len;
    for (parts) |part| {
        out[at] = separator_byte;
        at += 1;
        @memcpy(out[at..][0..part.len], part);
        at += part.len;
    }
    return out;
}

test "D12 default pi profile: Pi's home is USERPROFILE on Windows and HOME elsewhere" {
    const both: config.Env = .{ .home = "/home/fixture", .userprofile = "C:\\Users\\fixture" };
    try std.testing.expectEqualStrings("C:\\Users\\fixture", homeDir(both, true).?);
    try std.testing.expectEqualStrings("/home/fixture", homeDir(both, false).?);
    // Without USERPROFILE Windows keeps the home it was given, and a run with
    // no home at all has no Pi agent directory to resolve.
    const home_only: config.Env = .{ .home = "/home/fixture" };
    try std.testing.expectEqualStrings("/home/fixture", homeDir(home_only, true).?);
    try std.testing.expect(homeDir(.{}, false) == null);
    try std.testing.expect(homeDir(.{}, true) == null);
}

test "D12 default pi profile: the agent directory is PI_CODING_AGENT_DIR or <home>/.pi/agent" {
    const alloc = std.testing.allocator;
    const fallback = (try resolve(alloc, .{ .home = "/home/fixture" }, false)).?;
    defer alloc.free(fallback);
    try std.testing.expectEqualStrings("/home/fixture/.pi/agent", fallback);

    const named = (try resolve(alloc, .{ .home = "/home/fixture", .pi_coding_agent_dir = "/profiles/pi" }, false)).?;
    defer alloc.free(named);
    try std.testing.expectEqualStrings("/profiles/pi", named);

    // An empty value is unset, as it is for Pi (`if (envDir)`).
    const empty = (try resolve(alloc, .{ .home = "/home/fixture", .pi_coding_agent_dir = "" }, false)).?;
    defer alloc.free(empty);
    try std.testing.expectEqualStrings("/home/fixture/.pi/agent", empty);

    // A leading `~` is Node's home, and a home with a trailing separator does
    // not double it.
    const tilde = (try resolve(alloc, .{ .home = "/home/fixture/", .pi_coding_agent_dir = "~/.pi/other" }, false)).?;
    defer alloc.free(tilde);
    try std.testing.expectEqualStrings("/home/fixture/.pi/other", tilde);
    const bare_tilde = (try resolve(alloc, .{ .home = "/home/fixture", .pi_coding_agent_dir = "~" }, false)).?;
    defer alloc.free(bare_tilde);
    try std.testing.expectEqualStrings("/home/fixture", bare_tilde);

    // No home and no variable: nothing to resolve.
    try std.testing.expect((try resolve(alloc, .{}, false)) == null);
}

test "D12 default pi profile: the Windows directory uses Node's home and Pi's shell-path rule" {
    const alloc = std.testing.allocator;
    const dir = (try resolve(alloc, .{ .home = "/c/Users/fixture", .userprofile = "C:\\Users\\fixture" }, true)).?;
    defer alloc.free(dir);
    try std.testing.expectEqualStrings("C:\\Users\\fixture\\.pi\\agent", dir);

    // A git-bash, MSYS or WSL spelling of `PI_CODING_AGENT_DIR` becomes what
    // native Windows opens (`utils/paths.js:normalizeWindowsShellPath`).
    for ([_][]const u8{ "/c/Users/fixture/.pi/agent", "/mnt/c/Users/fixture/.pi/agent", "/cygdrive/c/Users/fixture/.pi/agent" }) |raw| {
        const shell = (try resolve(alloc, .{ .userprofile = "C:\\Users\\fixture", .pi_coding_agent_dir = raw }, true)).?;
        defer alloc.free(shell);
        try std.testing.expectEqualStrings("C:\\Users\\fixture\\.pi\\agent", shell);
    }
    // A UNC path and a value that already is native are left alone.
    const unc = (try resolve(alloc, .{ .pi_coding_agent_dir = "//server/share/agent" }, true)).?;
    defer alloc.free(unc);
    try std.testing.expectEqualStrings("//server/share/agent", unc);
    const native = (try resolve(alloc, .{ .pi_coding_agent_dir = "D:\\profiles\\pi", .userprofile = "C:\\Users\\fixture" }, true)).?;
    defer alloc.free(native);
    try std.testing.expectEqualStrings("D:\\profiles\\pi", native);
}

test "D12 default pi profile: only an existing directory is an agent directory" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "agent");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "agent-file", .data = "{}" });
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);

    const present = try std.fs.path.join(alloc, &.{ root, "agent" });
    defer alloc.free(present);
    try std.testing.expect(isDirectory(present));

    const file = try std.fs.path.join(alloc, &.{ root, "agent-file" });
    defer alloc.free(file);
    try std.testing.expect(!isDirectory(file));

    const absent = try std.fs.path.join(alloc, &.{ root, "absent" });
    defer alloc.free(absent);
    try std.testing.expect(!isDirectory(absent));
}

test "D12 default pi profile: PZ_NATIVE=1 opts out and a typo is refused" {
    try std.testing.expect(try nativeFromEnv(.{ .pz_native = "1" }));
    try std.testing.expect(try nativeFromEnv(.{ .pz_native = "TRUE" }));
    try std.testing.expect(!(try nativeFromEnv(.{ .pz_native = "0" })));
    try std.testing.expect(!(try nativeFromEnv(.{ .pz_native = "" })));
    try std.testing.expect(!(try nativeFromEnv(.{})));
    try std.testing.expectError(error.InvalidNativeEnv, nativeFromEnv(.{ .pz_native = "maybe" }));
}
