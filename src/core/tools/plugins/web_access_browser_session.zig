//! Public pi-web-access@0.33.0 Google-cookie acquisition.
//! The result owns its data; no browser/profile pointers or password cache escape a call.
const std = @import("std");
const builtin = @import("builtin");
const plugin = @import("../plugin.zig");
const sqlite = @import("web_access_cookie_sqlite.zig");
const search = @import("web_access_search.zig");
const jstext = @import("../../jstext.zig");
const collate = @import("../pi_collate.zig");
const iog = @import("iog");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const Cookie = struct { name: []const u8, value: []const u8 };
pub const Attempt = struct { browser: []const u8, profile: []const u8, status: []const u8 };
pub const Diagnostic = struct { message: []const u8, attempts: []const Attempt = &.{} };
pub const Result = struct {
    arena: std.heap.ArenaAllocator,
    status: enum { disabled, available, unavailable, invalid_config },
    cookies: []const Cookie = &.{},
    warnings: []const []const u8 = &.{},
    diagnostic: ?Diagnostic = null,
    pub fn deinit(self: *Result) void {
        self.arena.deinit();
        self.* = undefined;
    }
};
const Browser = struct {
    id: []const u8,
    name: []const u8,
    path: []const u8,
    account: []const u8 = "",
    service: []const u8 = "",
    application: []const u8 = "",
    wallet_folder: []const u8 = "",
    wallet_entry: []const u8 = "",
};
const configs = switch (builtin.os.tag) {
    .linux => &[_]Browser{
        .{ .id = "chromium", .name = "Chromium", .path = ".config/chromium", .application = "chromium", .wallet_folder = "Chromium Keys", .wallet_entry = "Chromium Safe Storage" },
        .{ .id = "chrome", .name = "Chrome", .path = ".config/google-chrome", .application = "chrome", .wallet_folder = "Chrome Keys", .wallet_entry = "Chrome Safe Storage" },
    },
    .macos => &[_]Browser{
        .{ .id = "helium", .name = "Helium", .path = "Library/Application Support/net.imput.helium", .account = "Helium", .service = "Helium Storage Key" },
        .{ .id = "chrome", .name = "Chrome", .path = "Library/Application Support/Google/Chrome", .account = "Chrome", .service = "Chrome Safe Storage" },
        .{ .id = "brave", .name = "Brave", .path = "Library/Application Support/BraveSoftware/Brave-Browser", .account = "Brave", .service = "Brave Safe Storage" },
        .{ .id = "arc", .name = "Arc", .path = "Library/Application Support/Arc/User Data", .account = "Arc", .service = "Arc Safe Storage" },
    },
    .windows => &[_]Browser{
        .{ .id = "chrome", .name = "Chrome", .path = "Google/Chrome/User Data" },
        .{ .id = "edge", .name = "Edge", .path = "Microsoft/Edge/User Data" },
    },
    else => &[_]Browser{},
};
const cookie_names = [_][]const u8{
    "__Secure-1PSID",  "__Secure-1PSIDTS", "__Secure-1PSIDCC",  "__Secure-1PAPISID", "NID",  "AEC",    "SOCS",
    "__Secure-BUCKET", "__Secure-ENID",    "SID",               "HSID",              "SSID", "APISID", "SAPISID",
    "__Secure-3PSID",  "__Secure-3PSIDTS", "__Secure-3PAPISID", "SIDCC",
};
const required = [_][]const u8{ "__Secure-1PSID", "__Secure-1PSIDTS" };
const Selection = struct { browser: ?[]const u8 = null, profile: ?[]const u8 = null };
const ParsedSelection = union(enum) { selection: Selection, invalid: []const u8 };

fn field(value: Value, name: []const u8) ?Value {
    return if (value == .object) value.object.get(name) else null;
}
fn text(value: Value) ?[]const u8 {
    return if (value == .string) value.string else null;
}
fn member(names: []const []const u8, name: []const u8) bool {
    for (names) |candidate| if (std.mem.eql(u8, candidate, name)) return true;
    return false;
}
pub fn accessAllowed(env: plugin.Env, settings: ?*const Value) bool {
    // Consume borrowed env storage before the next lookup can overwrite it.
    if (std.mem.eql(u8, env.get("PI_ALLOW_BROWSER_COOKIES") orelse "", "1")) return true;
    if (std.mem.eql(u8, env.get("FEYNMAN_ALLOW_BROWSER_COOKIES") orelse "", "1")) return true;
    const value = field((settings orelse return false).*, "allowBrowserCookies") orelse return false;
    return value == .bool and value.bool;
}
fn selection(ctx: *const plugin.Ctx, alloc: Allocator, settings: ?*const Value) !ParsedSelection {
    const raw = (settings orelse return .{ .selection = .{} }).*;
    const config_path = try search.configPath(alloc, ctx.env);
    if (field(raw, "chromeProfile") != null) return .{ .invalid = try std.fmt.allocPrint(alloc, "chromeProfile in {s} is no longer supported; use browserCookies.profile", .{config_path}) };
    const cookies = field(raw, "browserCookies") orelse return .{ .selection = .{} };
    if (cookies != .object) return .{ .invalid = try std.fmt.allocPrint(alloc, "browserCookies in {s} must be an object", .{config_path}) };
    if (cookies.object.contains("profilePath")) return .{ .invalid = try std.fmt.allocPrint(alloc, "browserCookies.profilePath is not supported; use a browser preset and profile directory name in {s}", .{config_path}) };
    var result: Selection = .{};
    if (cookies.object.get("browser")) |value| {
        const name = text(value) orelse return .{ .invalid = try std.fmt.allocPrint(alloc, "browserCookies.browser in {s} must be a supported browser name", .{config_path}) };
        const lower = try std.ascii.allocLowerString(alloc, jstext.trim(name));
        if (!member(&.{ "helium", "chrome", "brave", "arc", "chromium", "edge" }, lower)) return .{ .invalid = try std.fmt.allocPrint(alloc, "Unsupported browserCookies.browser {s} in {s}", .{ try std.json.Stringify.valueAlloc(alloc, value, .{}), config_path }) };
        result.browser = lower;
    }
    if (cookies.object.get("profile")) |value| {
        const name = text(value) orelse return .{ .invalid = try std.fmt.allocPrint(alloc, "browserCookies.profile in {s} must be a profile directory name", .{config_path}) };
        const trimmed = jstext.trim(name);
        if (trimmed.len != 0) {
            if (std.mem.eql(u8, trimmed, ".") or std.mem.eql(u8, trimmed, "..") or std.mem.indexOfAny(u8, trimmed, "/\\") != null) return .{ .invalid = try std.fmt.allocPrint(alloc, "browserCookies.profile in {s} must be a profile directory name, not a path", .{config_path}) };
            result.profile = try alloc.dupe(u8, trimmed);
        }
    }
    return .{ .selection = result };
}
fn exists(path: []const u8) !bool {
    _ = iog.cwd().statFile(iog.get(), path, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return false,
        else => return err,
    };
    return true;
}
fn databasePath(alloc: Allocator, profile: []const u8) !?[]const u8 {
    if (builtin.os.tag == .windows) {
        const network = try std.fs.path.join(alloc, &.{ profile, "Network", "Cookies" });
        if (try exists(network)) return network;
    }
    const legacy = try std.fs.path.join(alloc, &.{ profile, "Cookies" });
    return if (try exists(legacy)) legacy else null;
}
fn pathInside(root: []const u8, child: []const u8) bool {
    const equal = if (builtin.os.tag == .windows) std.ascii.eqlIgnoreCase(root, child) else std.mem.eql(u8, root, child);
    if (equal) return true;
    if (child.len <= root.len or child[root.len] != std.fs.path.sep) return false;
    return if (builtin.os.tag == .windows) std.ascii.eqlIgnoreCase(root, child[0..root.len]) else std.mem.eql(u8, root, child[0..root.len]);
}
fn profileKey(name: []const u8) struct { u8, u64 } {
    if (std.mem.eql(u8, name, "Default")) return .{ 0, 0 };
    for ([_][]const u8{ "Profile", "Person" }, 0..) |prefix, rank| {
        if (name.len <= prefix.len or !std.ascii.eqlIgnoreCase(name[0..prefix.len], prefix)) continue;
        const tail = name[prefix.len..];
        const trimmed = jstext.trim(tail);
        const gap = @intFromPtr(trimmed.ptr) - @intFromPtr(tail.ptr);
        if (gap == 0) continue;
        const digits = tail[gap..];
        if (digits.len == 0) continue;
        var valid = true;
        for (digits) |c| {
            if (!std.ascii.isDigit(c)) {
                valid = false;
                break;
            }
        }
        if (valid) return .{ @intCast(rank + 1), std.fmt.parseInt(u64, digits, 10) catch std.math.maxInt(u64) };
    }
    return .{ 3, std.math.maxInt(u64) };
}
fn profilesLess(_: void, left: []const u8, right: []const u8) bool {
    const l = profileKey(left);
    const r = profileKey(right);
    if (l[0] != r[0]) return l[0] < r[0];
    if (l[1] != r[1]) return l[1] < r[1];
    return collate.compareBaseNumeric(left, right) == .lt;
}
fn listProfiles(alloc: Allocator, base: []const u8) ![]const []const u8 {
    var dir = iog.cwd().openDir(iog.get(), base, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return &.{"Default"},
        else => return err,
    };
    defer dir.close(iog.get());
    var iterator = dir.iterate();
    var result: std.ArrayList([]const u8) = .empty;
    while (try iterator.next(iog.get())) |entry| {
        if (entry.kind != .directory) continue;
        const profile_path = try std.fs.path.join(alloc, &.{ base, entry.name });
        if (try databasePath(alloc, profile_path) != null) try result.append(alloc, try alloc.dupe(u8, entry.name));
    }
    if (result.items.len == 0) return &.{"Default"};
    std.mem.sort([]const u8, result.items, {}, profilesLess);
    return result.toOwnedSlice(alloc);
}
const Password = struct { value: ?[]const u8 = null, secret_service: bool = false };
const Reader = struct {
    ctx: *const plugin.Ctx,
    alloc: Allocator,
    attempts: std.ArrayList(Attempt) = .empty,
    warnings: std.ArrayList([]const u8) = .empty,
    backend: ?sqlite.Failure = null,
    saw_database: bool = false,
    saw_required: bool = false,
    unsafe: bool = false,
    app_bound: bool = false,
    decrypt_failed: bool = false,
    any_cookie: bool = false,
    passwords: [6]?Password = @splat(null),
    fn warn(self: *Reader, message: []const u8) !void {
        for (self.warnings.items) |old| if (std.mem.eql(u8, old, message)) return;
        try self.warnings.append(self.alloc, message);
    }
    fn attempt(self: *Reader, browser: Browser, profile: []const u8, status: []const u8) !void {
        try self.attempts.append(self.alloc, .{ .browser = browser.name, .profile = profile, .status = status });
    }
    fn query(self: *Reader, path: []const u8, sql: []const u8) !?std.json.Array {
        const result = try sqlite.query(self.ctx, self.alloc, path, sql);
        return switch (result) {
            .rows => |rows| rows,
            .failed => |failure| blk: {
                self.backend = failure;
                break :blk null;
            },
        };
    }
    fn backendAttempt(self: *Reader, browser: Browser, profile: []const u8) !void {
        try self.attempt(browser, profile, if (self.backend == .unavailable) "sqlite-unavailable" else "sqlite-query-failed");
    }
    fn command(self: *Reader, argv: []const []const u8, extra: ?struct { []const u8, []const u8 }) !struct { value: ?[]const u8, failed: bool } {
        if (self.ctx.canceled()) return error.Aborted;
        var environment = try self.ctx.env.snapshot(self.alloc);
        defer environment.deinit();
        if (extra) |entry| try environment.put(entry[0], entry[1]);
        const ran = self.ctx.proc.request(self.alloc, .{ .argv = argv, .env_map = &environment, .stdout_limit = 1024 * 1024, .stderr_limit = 1024 * 1024, .timeout_ms = 5000, .cancel = self.ctx.cancel }) catch |err| switch (err) {
            error.OutOfMemory, error.Aborted, error.Canceled, error.RequestUnsupported => return err,
            else => return .{ .value = null, .failed = true },
        };
        defer ran.deinit(self.alloc);
        if (ran.code != 0) return .{ .value = null, .failed = true };
        const value = jstext.trim(ran.stdout);
        return .{ .value = if (value.len == 0) null else try self.alloc.dupe(u8, value), .failed = false };
    }
    fn kde(self: *Reader) bool {
        if (std.ascii.eqlIgnoreCase(self.ctx.env.get("KDE_FULL_SESSION") orelse "", "true")) return true;
        var parts = std.mem.splitScalar(u8, self.ctx.env.get("XDG_CURRENT_DESKTOP") orelse "", ':');
        while (parts.next()) |part| if (std.ascii.eqlIgnoreCase(part, "kde")) return true;
        return false;
    }
    fn wallet(self: *Reader, browser: Browser) !?[]const u8 {
        if (!self.kde() or browser.wallet_folder.len == 0) return null;
        const ran = try self.command(&.{ "kwallet-query", "-f", browser.wallet_folder, "-r", browser.wallet_entry, "kdewallet" }, null);
        if (ran.failed) try self.warn(try std.fmt.allocPrint(self.alloc, "Could not read {s} KWallet cookie encryption password", .{browser.name}));
        return ran.value;
    }
    fn password(self: *Reader, browser: Browser, index: usize) !Password {
        if (self.passwords[index]) |cached| return cached;
        if (builtin.os.tag == .macos) {
            const ran = try self.command(&.{ "security", "find-generic-password", "-w", "-a", browser.account, "-s", browser.service }, null);
            const result: Password = .{ .value = ran.value };
            if (result.value != null) self.passwords[index] = result;
            return result;
        }
        const secret = try self.command(&.{ "secret-tool", "lookup", "application", browser.application }, null);
        if (secret.value) |value| {
            const result: Password = .{ .value = value, .secret_service = true };
            self.passwords[index] = result;
            return result;
        }
        if (try self.wallet(browser)) |value| {
            const result: Password = .{ .value = value };
            self.passwords[index] = result;
            return result;
        }
        return .{ .value = "peanuts" }; // Deliberate source Linux password; not cached.
    }
    fn windowsKey(self: *Reader, base: []const u8) !?[]const u8 {
        const path = try std.fs.path.join(self.alloc, &.{ base, "Local State" });
        const body = iog.cwd().readFileAlloc(iog.get(), path, self.alloc, .limited(16 * 1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return null,
            else => return err,
        };
        const parsed = std.json.parseFromSlice(Value, self.alloc, body, .{ .allocate = .alloc_always }) catch |err| switch (err) {
            error.OutOfMemory, error.ValueTooLong => return err,
            else => return null,
        };
        const crypt = field(parsed.value, "os_crypt") orelse return null;
        const encoded = text(field(crypt, "encrypted_key") orelse return null) orelse return null;
        const protected = try decodeBase64(self.alloc, encoded) orelse return null;
        if (!std.mem.startsWith(u8, protected, "DPAPI")) return null;
        const script = "Add-Type -AssemblyName System.Security;$data=[Convert]::FromBase64String($env:PIWA_PROTECTED);$clear=[System.Security.Cryptography.ProtectedData]::Unprotect($data,$null,[System.Security.Cryptography.DataProtectionScope]::CurrentUser);[Console]::Write([Convert]::ToBase64String($clear))";
        const wide = try std.unicode.utf8ToUtf16LeAlloc(self.alloc, script);
        const script64 = try encodeBase64(self.alloc, std.mem.sliceAsBytes(wide));
        const protected64 = try encodeBase64(self.alloc, protected[5..]);
        const ran = try self.command(&.{ "powershell.exe", "-NoProfile", "-NonInteractive", "-EncodedCommand", script64 }, .{ "PIWA_PROTECTED", protected64 });
        const result = try decodeBase64(self.alloc, ran.value orelse return null) orelse return null;
        return if (result.len == 32) result else null;
    }
    fn copyFiles(self: *Reader, path: []const u8, database: []const u8) !void {
        try iog.cwd().copyFile(path, iog.cwd(), database, iog.get(), .{});
        for ([_][]const u8{ "-wal", "-shm" }) |suffix| {
            const source = try std.mem.concat(self.alloc, u8, &.{ path, suffix });
            const destination = try std.mem.concat(self.alloc, u8, &.{ database, suffix });
            iog.cwd().copyFile(source, iog.cwd(), destination, iog.get(), .{}) catch |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            };
        }
    }
    fn copiedDatabase(self: *Reader, path: []const u8) !struct { dir: []const u8, database: []const u8 } {
        const temp_env = if (builtin.os.tag == .windows) "TEMP" else "TMPDIR";
        const temp = (try self.ctx.env.getOwned(self.alloc, temp_env)) orelse if (builtin.os.tag == .windows) (try self.ctx.env.getOwned(self.alloc, "TMP")) orelse return error.MissingTemporaryDirectory else "/tmp";
        var random: [12]u8 = undefined;
        iog.get().random(&random);
        const leaf = try std.fmt.allocPrint(self.alloc, "pi-chrome-cookies-{s}", .{std.fmt.bytesToHex(random, .lower)});
        const dir = try std.fs.path.join(self.alloc, &.{ temp, leaf });
        const database = try std.fs.path.join(self.alloc, &.{ dir, "Cookies" });
        try iog.cwd().createDir(iog.get(), dir, .default_dir);
        self.copyFiles(path, database) catch |err| {
            try iog.cwd().deleteTree(iog.get(), dir);
            return err;
        };
        return .{ .dir = dir, .database = database };
    }
    fn readProfile(self: *Reader, browser: Browser, browser_index: usize, base: []const u8, profile: []const u8) !?[]const Cookie {
        if (self.ctx.canceled()) return error.Aborted;
        const profile_path = try std.fs.path.join(self.alloc, &.{ base, profile });
        _ = try databasePath(self.alloc, profile_path) orelse {
            try self.attempt(browser, profile, "missing-database");
            return null;
        };
        const base_real = try iog.realpathAlloc(self.alloc, iog.cwd(), base);
        const profile_real = try iog.realpathAlloc(self.alloc, iog.cwd(), profile_path);
        if (!pathInside(base_real, profile_real)) {
            self.unsafe = true;
            try self.attempt(browser, profile, "unsafe-profile");
            return null;
        }
        self.saw_database = true;
        const safe_path = try databasePath(self.alloc, profile_real) orelse return error.FileNotFound;
        const copied = try self.copiedDatabase(safe_path);
        const result = self.readCopied(browser, browser_index, base, profile, copied.database) catch |err| {
            try iog.cwd().deleteTree(iog.get(), copied.dir);
            return err;
        };
        try iog.cwd().deleteTree(iog.get(), copied.dir);
        return result;
    }
    fn readCopied(self: *Reader, browser: Browser, browser_index: usize, base: []const u8, profile: []const u8, database: []const u8) !?[]const Cookie {
        const preflight = try self.query(database, "SELECT DISTINCT name FROM cookies WHERE host_key IN ('gemini.google.com','accounts.google.com','www.google.com','.google.com','google.com','.gemini.google.com','.accounts.google.com','.www.google.com') AND name IN ('__Secure-1PSID','__Secure-1PSIDTS')") orelse {
            try self.backendAttempt(browser, profile);
            return null;
        };
        var present: [2]bool = @splat(false);
        for (preflight.items) |row| {
            const name = text(field(row, "name") orelse continue) orelse continue;
            for (required, 0..) |need, index| {
                if (std.mem.eql(u8, name, need)) present[index] = true;
            }
        }
        if (!present[0] or !present[1]) {
            try self.attempt(browser, profile, "missing-required-cookies");
            return null;
        }
        self.saw_required = true;
        const password_value = if (builtin.os.tag == .windows) Password{} else try self.password(browser, browser_index);
        const windows_key = if (builtin.os.tag == .windows) try self.windowsKey(base) else null;
        if (if (builtin.os.tag == .windows) windows_key == null else password_value.value == null) {
            try self.warn(try std.fmt.allocPrint(self.alloc, if (builtin.os.tag == .windows) "Could not read {s} Windows cookie encryption key" else "Could not read {s} cookie encryption password", .{browser.name}));
            try self.attempt(browser, profile, "password-read-failed");
            return null;
        }
        var keys: std.ArrayList([16]u8) = .empty;
        if (password_value.value) |password_text| try keys.append(self.alloc, try deriveKey(password_text));
        // The pin ignores a meta query failure as version zero, without recording a
        // backend failure that would override a later cookie decryption diagnostic.
        const meta_result = try sqlite.query(self.ctx, self.alloc, database, "SELECT value FROM meta WHERE key = 'version'");
        const meta_rows: ?std.json.Array = switch (meta_result) {
            .rows => |rows| rows,
            .failed => |failure| blk: {
                if (failure == .unavailable) {
                    self.backend = .unavailable;
                    try self.backendAttempt(browser, profile);
                    return null;
                }
                break :blk null;
            },
        };
        var version: i64 = 0;
        if (meta_rows) |rows| {
            if (rows.items.len != 0) {
                const value = field(rows.items[0], "value") orelse .null;
                version = switch (value) {
                    .integer => value.integer,
                    .string => parseVersion(value.string),
                    .float => if (std.math.isFinite(value.float) and value.float >= 0 and value.float < @as(f64, @floatFromInt(std.math.maxInt(i64)))) @intFromFloat(@floor(value.float)) else 0,
                    else => 0,
                };
            }
        }
        const columns = try self.query(database, "PRAGMA table_info(cookies)") orelse {
            try self.backendAttempt(browser, profile);
            return null;
        };
        var has_path = false;
        var has_expiry = false;
        for (columns.items) |row| {
            const name = text(field(row, "name") orelse continue) orelse continue;
            has_path = has_path or std.mem.eql(u8, name, "path");
            has_expiry = has_expiry or std.mem.eql(u8, name, "expires_utc");
        }
        const path_expr = if (has_path) "path" else "'/'";
        const expiry_expr = if (has_expiry) "CASE WHEN expires_utc = 0 THEN 0 ELSE CAST(expires_utc / 1000 AS INTEGER) + CASE WHEN expires_utc % 1000 = 0 THEN 0 ELSE 1 END END" else "0";
        const sql = try std.fmt.allocPrint(self.alloc, "SELECT name,value,host_key,{s} AS path,{s} AS expires_utc,hex(encrypted_value) AS encrypted_value_hex FROM cookies WHERE host_key IN ('gemini.google.com','accounts.google.com','www.google.com','.google.com','google.com','.gemini.google.com','.accounts.google.com','.www.google.com') ORDER BY length({s}) DESC,{s} ASC", .{ path_expr, expiry_expr, path_expr, expiry_expr });
        const rows = try self.query(database, sql) orelse {
            try self.backendAttempt(browser, profile);
            return null;
        };
        var cookies: std.ArrayList(Cookie) = .empty;
        var wallet_attempted = !password_value.secret_service;
        var required_decryption_failed = false;
        for (rows.items) |row| {
            if (self.ctx.canceled()) return error.Aborted;
            const name = text(field(row, "name") orelse continue) orelse continue;
            if (!member(&cookie_names, name)) continue;
            var value = text(field(row, "value") orelse .null);
            if (value != null and value.?.len == 0) value = null;
            if (value == null) {
                if (text(field(row, "encrypted_value_hex") orelse .null)) |hex| {
                    const encrypted = try decodeHex(self.alloc, hex) orelse continue;
                    if (builtin.os.tag == .windows) {
                        if (std.mem.startsWith(u8, encrypted, "v20")) self.app_bound = true;
                        value = try decryptWindows(self.alloc, encrypted, windows_key.?, version >= 24);
                    } else {
                        for (keys.items) |key| {
                            value = try decryptCbc(self.alloc, encrypted, key, version >= 24);
                            if (value != null and value.?.len != 0) break;
                        }
                        if ((value == null or value.?.len == 0) and builtin.os.tag == .linux and !wallet_attempted and member(&required, name)) {
                            wallet_attempted = true;
                            if (try self.wallet(browser)) |fallback| {
                                const key = try deriveKey(fallback);
                                try keys.append(self.alloc, key);
                                value = try decryptCbc(self.alloc, encrypted, key, version >= 24);
                                if (value != null and value.?.len != 0) self.passwords[browser_index] = .{ .value = fallback };
                            }
                        }
                    }
                    if ((value == null or value.?.len == 0) and member(&required, name)) required_decryption_failed = true;
                }
            }
            const found = value orelse continue;
            if (found.len == 0) continue;
            self.any_cookie = true;
            var duplicate = false;
            for (cookies.items) |cookie| {
                if (std.mem.eql(u8, cookie.name, name)) {
                    duplicate = true;
                    break;
                }
            }
            if (!duplicate) try cookies.append(self.alloc, .{ .name = name, .value = found });
        }
        var complete: [2]bool = @splat(false);
        for (cookies.items) |cookie| {
            for (required, 0..) |name, index| {
                if (std.mem.eql(u8, cookie.name, name)) complete[index] = true;
            }
        }
        if (!complete[0] or !complete[1]) {
            self.decrypt_failed = self.decrypt_failed or required_decryption_failed;
            try self.attempt(browser, profile, if (required_decryption_failed) "decryption-failed" else "missing-required-cookies");
            return null;
        }
        return try cookies.toOwnedSlice(self.alloc);
    }
    fn diagnostic(self: *Reader, requested: ?[]const u8) !Diagnostic {
        const message = if (self.backend) |backend|
            if (backend == .unavailable) "SQLite backend unavailable: install sqlite3 or use a runtime with SQLite support." else "SQLite query failed while reading the copied Chromium cookie database."
        else if (self.unsafe) "Configured Chromium profile must resolve inside the browser profile root." else if (!self.saw_database)
            if (requested) |profile| try std.fmt.allocPrint(self.alloc, "Chromium profile '{s}' does not contain a cookie database.", .{profile}) else "No detected Chromium profile contains a cookie database."
        else if (!self.saw_required) "No detected Chromium profile contains the required Gemini cookies." else if (self.app_bound) "Windows Chromium v20 app-bound cookies are not supported." else if (self.warnings.items.len != 0) self.warnings.items[0] else if (self.decrypt_failed) "Required Gemini cookies could not be decrypted." else if (!self.any_cookie) "No detected Chromium profile contains cookies for the requested host." else "Required Gemini cookies were not available or could not be decrypted.";
        return .{ .message = message, .attempts = try self.attempts.toOwnedSlice(self.alloc) };
    }
};

/// The explicit gate precedes selection parsing and every profile/key/database read.
pub fn readGoogle(ctx: *const plugin.Ctx, settings: ?*const Value) anyerror!Result {
    var arena = std.heap.ArenaAllocator.init(ctx.alloc);
    errdefer arena.deinit();
    const alloc = arena.allocator();
    if (!accessAllowed(ctx.env, settings)) return .{ .arena = arena, .status = .disabled };
    if (ctx.canceled()) return error.Aborted;
    const parsed = try selection(ctx, alloc, settings);
    if (parsed == .invalid) return .{ .arena = arena, .status = .invalid_config, .diagnostic = .{ .message = parsed.invalid } };
    const selected = parsed.selection;
    var reader: Reader = .{ .ctx = ctx, .alloc = alloc };
    var supported = selected.browser == null;
    for (configs) |browser| {
        if (selected.browser == null or std.mem.eql(u8, selected.browser.?, browser.id)) supported = true;
    }
    if (!supported) return .{ .arena = arena, .status = .unavailable, .diagnostic = .{ .message = try std.fmt.allocPrint(alloc, "Browser preset '{s}' is not supported on this platform.", .{selected.browser.?}) } };
    if (configs.len == 0) return .{ .arena = arena, .status = .unavailable, .diagnostic = .{ .message = "Chromium cookie extraction is unsupported on this platform." } };
    const home = if (builtin.os.tag == .windows) (try ctx.env.getOwned(alloc, "USERPROFILE")) orelse ctx.home orelse return error.MissingHomeDirectory else ctx.home orelse (try ctx.env.getOwned(alloc, "HOME")) orelse return error.MissingHomeDirectory;
    for (configs, 0..) |browser, index| {
        if (selected.browser) |name| {
            if (!std.mem.eql(u8, name, browser.id)) continue;
        }
        const base_home = if (builtin.os.tag == .windows) (try ctx.env.getOwned(alloc, "LOCALAPPDATA")) orelse try std.fs.path.join(alloc, &.{ home, "AppData", "Local" }) else home;
        const base = try std.fs.path.join(alloc, &.{ base_home, browser.path });
        const profiles = if (selected.profile) |profile| try alloc.dupe([]const u8, &.{profile}) else try listProfiles(alloc, base);
        for (profiles) |profile| {
            if (try reader.readProfile(browser, index, base, profile)) |cookies| return .{ .arena = arena, .status = .available, .cookies = cookies, .warnings = try reader.warnings.toOwnedSlice(alloc) };
        }
    }
    return .{ .arena = arena, .status = .unavailable, .warnings = try reader.warnings.toOwnedSlice(alloc), .diagnostic = try reader.diagnostic(selected.profile) };
}
fn deriveKey(password: []const u8) ![16]u8 {
    var key: [16]u8 = undefined;
    try std.crypto.pwhash.pbkdf2(&key, password, "saltysalt", if (builtin.os.tag == .macos) 1003 else 1, std.crypto.auth.hmac.HmacSha1);
    return key;
}
fn decodeHex(alloc: Allocator, hex: []const u8) !?[]u8 {
    if (hex.len % 2 != 0) return null;
    const out = try alloc.alloc(u8, hex.len / 2);
    _ = std.fmt.hexToBytes(out, hex) catch return null;
    return out;
}
fn decodeBase64(alloc: Allocator, encoded: []const u8) !?[]u8 {
    const decoder = std.base64.standard.Decoder;
    const out = try alloc.alloc(u8, decoder.calcSizeForSlice(encoded) catch return null);
    decoder.decode(out, encoded) catch return null;
    return out;
}
fn encodeBase64(alloc: Allocator, bytes: []const u8) ![]u8 {
    const out = try alloc.alloc(u8, std.base64.standard.Encoder.calcSize(bytes.len));
    _ = std.base64.standard.Encoder.encode(out, bytes);
    return out;
}
fn parseVersion(raw: []const u8) i64 {
    const trimmed = std.mem.trimStart(u8, raw, " \t\r\n");
    var end: usize = 0;
    if (trimmed.len != 0 and (trimmed[0] == '-' or trimmed[0] == '+')) end = 1;
    while (end < trimmed.len and std.ascii.isDigit(trimmed[end])) : (end += 1) {}
    return std.fmt.parseInt(i64, trimmed[0..end], 10) catch |err| switch (err) {
        error.Overflow => if (trimmed.len != 0 and trimmed[0] == '-') std.math.minInt(i64) else std.math.maxInt(i64),
        error.InvalidCharacter => 0,
    };
}
fn decryptCbc(alloc: Allocator, encrypted: []const u8, key: [16]u8, strip_hash: bool) !?[]const u8 {
    if (encrypted.len < 3 or encrypted[0] != 'v' or !std.ascii.isDigit(encrypted[1]) or !std.ascii.isDigit(encrypted[2])) return null;
    const ciphertext = encrypted[3..];
    if (ciphertext.len == 0) return "";
    if (ciphertext.len % 16 != 0) return null;
    const plaintext = try alloc.alloc(u8, ciphertext.len);
    var previous: [16]u8 = @splat(0x20);
    const cipher = std.crypto.core.aes.Aes128.initDec(key);
    var offset: usize = 0;
    while (offset < ciphertext.len) : (offset += 16) {
        var clear: [16]u8 = undefined;
        cipher.decrypt(&clear, ciphertext[offset..][0..16]);
        for (0..16) |i| plaintext[offset + i] = clear[i] ^ previous[i];
        previous = ciphertext[offset..][0..16].*;
    }
    const padding = plaintext[plaintext.len - 1];
    const unpadded = if (padding > 0 and padding <= 16) plaintext[0 .. plaintext.len - padding] else plaintext;
    var bytes = if (strip_hash and unpadded.len >= 32) unpadded[32..] else unpadded;
    if (!std.unicode.utf8ValidateSlice(bytes)) return null;
    if (std.mem.startsWith(u8, bytes, "\xef\xbb\xbf")) bytes = bytes[3..];
    var start: usize = 0;
    while (start < bytes.len and bytes[start] < 0x20) : (start += 1) {}
    return bytes[start..];
}
fn decryptWindows(alloc: Allocator, encrypted: []const u8, key: []const u8, strip_hash: bool) !?[]const u8 {
    if (encrypted.len < 31 or !std.mem.startsWith(u8, encrypted, "v10") or key.len != 32) return null;
    const ciphertext = encrypted[15 .. encrypted.len - 16];
    const plaintext = try alloc.alloc(u8, ciphertext.len);
    std.crypto.aead.aes_gcm.Aes256Gcm.decrypt(plaintext, ciphertext, encrypted[encrypted.len - 16 ..][0..16].*, "", encrypted[3..15].*, key[0..32].*) catch return null;
    var bytes = if (strip_hash and plaintext.len >= 32) plaintext[32..] else plaintext;
    if (!std.unicode.utf8ValidateSlice(bytes)) return null;
    if (std.mem.startsWith(u8, bytes, "\xef\xbb\xbf")) bytes = bytes[3..];
    return bytes;
}
