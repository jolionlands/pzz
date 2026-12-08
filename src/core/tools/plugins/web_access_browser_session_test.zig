//! Public-path oracle cases from chrome-cookies.ts / gemini-web.ts@0.33.0.
//! SQLite files contain only owned fake names/values and were created by Node22.
const std = @import("std");
const builtin = @import("builtin");
const OhSnap = @import("ohsnap");
const browser = @import("web_access_browser_session.zig");
const plugin = @import("../plugin.zig");
const proc = @import("../pi_proc.zig");
const iog = @import("iog");
const a = std.testing.allocator;
const oh = OhSnap{};

const Shown = struct {
    result: *const browser.Result,
    pub fn format(self: Shown, writer: *std.Io.Writer) !void {
        try writer.print("{s}", .{@tagName(self.result.status)});
        for (self.result.cookies) |cookie| try writer.print("\n{s}={s}", .{ cookie.name, cookie.value });
        for (self.result.warnings) |warning| try writer.print("\nwarning: {s}", .{warning});
        if (self.result.diagnostic) |diag| {
            try writer.print("\ndiagnostic: {s}", .{diag.message});
            for (diag.attempts) |attempt| try writer.print("\n{s}/{s} ({s})", .{ attempt.browser, attempt.profile, attempt.status });
        }
    }
};

pub const Fixture = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    home: []const u8,
    calls: usize = 0,
    snapshots: usize = 0,
    allow_value: ?[]const u8 = null,
    disable_native: bool = false,
    command_error: ?anyerror = null,

    pub fn init(comptime fixture_name: []const u8) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var arena = std.heap.ArenaAllocator.init(a);
        errdefer arena.deinit();
        const home = try iog.realpathAlloc(arena.allocator(), tmp.dir, ".");
        try iog.makePath(tmp.dir, ".config/chromium/Default");
        try iog.makePath(tmp.dir, "tmp");
        try iog.writeFile(tmp.dir, ".config/chromium/Default/Cookies", @embedFile("../../../test/fixtures/p23-google/" ++ fixture_name ++ ".sqlite3"));
        return .{ .tmp = tmp, .arena = arena, .home = home };
    }
    pub fn initWindows(comptime fixture_name: []const u8) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var arena = std.heap.ArenaAllocator.init(a);
        errdefer arena.deinit();
        const home = try iog.realpathAlloc(arena.allocator(), tmp.dir, ".");
        try iog.makePath(tmp.dir, "AppData/Local/Google/Chrome/User Data/Default/Network");
        try iog.makePath(tmp.dir, "tmp");
        try iog.writeFile(tmp.dir, "AppData/Local/Google/Chrome/User Data/Default/Network/Cookies", @embedFile("../../../test/fixtures/p23-google/" ++ fixture_name ++ ".sqlite3"));
        try iog.writeFile(tmp.dir, "AppData/Local/Google/Chrome/User Data/Local State", @embedFile("../../../test/fixtures/p23-google/windows-local-state.json"));
        return .{ .tmp = tmp, .arena = arena, .home = home };
    }
    pub fn deinit(self: *Fixture) void {
        self.arena.deinit();
        self.tmp.cleanup();
    }
    fn env(ctx: ?*const anyopaque, name: []const u8) ?[]const u8 {
        const self: *const Fixture = @ptrCast(@alignCast(ctx.?));
        if (std.mem.eql(u8, name, "PI_ALLOW_BROWSER_COOKIES")) return self.allow_value;
        if (self.disable_native and std.mem.eql(u8, name, "PI_WEB_ACCESS_DISABLE_NODE_SQLITE")) return "1";
        if (std.mem.eql(u8, name, "HOME") or std.mem.eql(u8, name, "USERPROFILE")) return self.home;
        if (std.mem.eql(u8, name, "TMPDIR") or std.mem.eql(u8, name, "TEMP")) return self.home;
        return null;
    }
    fn snapshot(ctx: ?*const anyopaque, alloc: std.mem.Allocator) plugin.Env.SnapshotError!std.process.Environ.Map {
        const self: *Fixture = @ptrCast(@alignCast(@constCast(ctx.?)));
        self.snapshots += 1;
        var result = std.process.Environ.Map.init(alloc);
        errdefer result.deinit();
        try result.put("HOME", self.home);
        return result;
    }
    fn request(ctx: ?*anyopaque, alloc: std.mem.Allocator, req: proc.Request) !proc.RunResult {
        const self: *Fixture = @ptrCast(@alignCast(ctx.?));
        self.calls += 1;
        if (self.command_error) |err| return err;
        if (std.mem.eql(u8, req.argv[0], "sqlite3") or std.mem.eql(u8, req.argv[0], "python3")) return error.FileNotFound;
        try std.testing.expectEqual(@as(?u64, 5000), req.timeout_ms);
        try std.testing.expectEqual(@as(usize, 1024 * 1024), req.stdout_limit);
        try std.testing.expectEqual(@as(usize, 1024 * 1024), req.stderr_limit);
        if (builtin.os.tag == .windows) {
            try std.testing.expectEqual(@as(usize, 5), req.argv.len);
            try oh.snap(@src(),
                \\powershell.exe -NoProfile -NonInteractive -EncodedCommand
            ).expectEqualFmt(Argv{ .args = req.argv[0..4] });
            try oh.snap(@src(),
                \\b3duZWQtcHJvdGVjdGVkLWtleQ==
            ).expectEqualFmt(Argv{ .args = &.{req.env_map.?.get("PIWA_PROTECTED").?} });
            try oh.snap(@src(), @embedFile("../../../test/fixtures/p23-google/windows-key-script.b64")).expectEqualFmt(Argv{ .args = req.argv[4..5] });
            const key: [32]u8 = @splat(0x13);
            var encoded: [std.base64.standard.Encoder.calcSize(32)]u8 = undefined;
            const output = std.base64.standard.Encoder.encode(&encoded, &key);
            const stdout = try alloc.dupe(u8, output);
            errdefer alloc.free(stdout);
            const stderr = try alloc.dupe(u8, "");
            return .{ .stdout = stdout, .stderr = stderr, .code = 0 };
        }
        try oh.snap(@src(),
            \\secret-tool lookup application chromium
        ).expectEqualFmt(Argv{ .args = req.argv });
        const stdout = try alloc.dupe(u8, "owned-fixture-password\n");
        errdefer alloc.free(stdout);
        const stderr = try alloc.dupe(u8, "");
        return .{ .stdout = stdout, .stderr = stderr, .code = 0 };
    }
    fn legacy(_: ?*anyopaque, _: std.mem.Allocator, _: []const []const u8) proc.RunError!proc.RunResult {
        return error.SpawnFailed;
    }
    pub fn context(self: *Fixture, alloc: std.mem.Allocator) plugin.Ctx {
        return .{
            .alloc = alloc,
            .home = self.home,
            .env = .{ .context = self, .get_fn = env, .snapshot_fn = snapshot },
            .proc = .{ .ctx = self, .run_fn = legacy, .request_fn = request },
        };
    }
};
const Argv = struct {
    args: []const []const u8,
    pub fn format(self: Argv, writer: *std.Io.Writer) !void {
        for (self.args, 0..) |arg, index| {
            if (index != 0) try writer.writeAll(" ");
            try writer.writeAll(arg);
        }
    }
};
fn settings(text: []const u8) !std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, a, text, .{});
}
const enabled = "{\"allowBrowserCookies\":true,\"browserCookies\":{\"browser\":\"chromium\",\"profile\":\"Default\"}}";

const FsTrap = struct {
    var calls: usize = 0;
    fn openDir(_: ?*anyopaque, _: std.Io.Dir, _: []const u8, _: std.Io.Dir.OpenOptions) std.Io.Dir.OpenError!std.Io.Dir {
        calls += 1;
        return error.AccessDenied;
    }
    fn statFile(_: ?*anyopaque, _: std.Io.Dir, _: []const u8, _: std.Io.Dir.StatFileOptions) std.Io.Dir.StatFileError!std.Io.File.Stat {
        calls += 1;
        return error.AccessDenied;
    }
    fn openFile(_: ?*anyopaque, _: std.Io.Dir, _: []const u8, _: std.Io.Dir.OpenFileOptions) std.Io.File.OpenError!std.Io.File {
        calls += 1;
        return error.AccessDenied;
    }
    fn realPath(_: ?*anyopaque, _: std.Io.Dir, _: []u8) std.Io.Dir.RealPathError!usize {
        calls += 1;
        return error.AccessDenied;
    }
    fn realPathFile(_: ?*anyopaque, _: std.Io.Dir, _: []const u8, _: []u8) std.Io.Dir.RealPathFileError!usize {
        calls += 1;
        return error.AccessDenied;
    }
};

test "P23-GOOGLE disabled access performs zero actual browser filesystem or process reads" {
    var fixture = try Fixture.init("plain-account");
    defer fixture.deinit();
    var parsed = try settings("{\"allowBrowserCookies\":false,\"browserCookies\":{\"profilePath\":\"unread-invalid\"}}");
    defer parsed.deinit();
    const ctx = fixture.context(a);
    const native = iog.get();
    var vtable = native.vtable.*;
    vtable.dirOpenDir = FsTrap.openDir;
    vtable.dirStatFile = FsTrap.statFile;
    vtable.dirOpenFile = FsTrap.openFile;
    vtable.dirRealPath = FsTrap.realPath;
    vtable.dirRealPathFile = FsTrap.realPathFile;
    FsTrap.calls = 0;
    iog.init(.{ .userdata = native.userdata, .vtable = &vtable });
    defer iog.init(native);
    var result = try browser.readGoogle(&ctx, &parsed.value);
    defer result.deinit();
    try oh.snap(@src(),
        \\disabled
    ).expectEqualFmt(Shown{ .result = &result });
    try std.testing.expectEqual(@as(usize, 0), FsTrap.calls);
    try std.testing.expectEqual(@as(usize, 0), fixture.calls);
    try std.testing.expectEqual(@as(usize, 0), fixture.snapshots);
}

test "P23-GOOGLE actual owned SQLite profile returns plain Google cookies" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var fixture = try Fixture.init("plain-account");
    defer fixture.deinit();
    var parsed = try settings(enabled);
    defer parsed.deinit();
    const ctx = fixture.context(a);
    var result = try browser.readGoogle(&ctx, &parsed.value);
    defer result.deinit();
    try oh.snap(@src(),
        \\available
        \\__Secure-1PSID=fixture-psid
        \\__Secure-1PSIDTS=fixture-ts
        \\NID=fixture-nid
    ).expectEqualFmt(Shown{ .result = &result });
    try std.testing.expectEqual(@as(usize, 1), fixture.calls);
}

test "P23-GOOGLE actual SQLite encrypted required cookies use returned secret and v24 hash stripping" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var fixture = try Fixture.init("encrypted-account");
    defer fixture.deinit();
    var parsed = try settings(enabled);
    defer parsed.deinit();
    const ctx = fixture.context(a);
    var result = try browser.readGoogle(&ctx, &parsed.value);
    defer result.deinit();
    try oh.snap(@src(),
        \\available
        \\__Secure-1PSID=encrypted-psid
        \\__Secure-1PSIDTS=encrypted-ts
    ).expectEqualFmt(Shown{ .result = &result });
    try std.testing.expectEqual(@as(usize, 1), fixture.calls);
}

test "P23-GOOGLE actual SQLite preflight avoids keychain when a required cookie is missing" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var fixture = try Fixture.init("missing-required");
    defer fixture.deinit();
    var parsed = try settings(enabled);
    defer parsed.deinit();
    const ctx = fixture.context(a);
    var result = try browser.readGoogle(&ctx, &parsed.value);
    defer result.deinit();
    try oh.snap(@src(),
        \\unavailable
        \\diagnostic: No detected Chromium profile contains the required Gemini cookies.
        \\Chromium/Default (missing-required-cookies)
    ).expectEqualFmt(Shown{ .result = &result });
    try std.testing.expectEqual(@as(usize, 0), fixture.calls);
}

test "P23-GOOGLE Google availability retains expired and partitioned cookies as the pin does" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var fixture = try Fixture.init("expired-partitioned");
    defer fixture.deinit();
    var parsed = try settings(enabled);
    defer parsed.deinit();
    const ctx = fixture.context(a);
    var result = try browser.readGoogle(&ctx, &parsed.value);
    defer result.deinit();
    try oh.snap(@src(),
        \\available
        \\__Secure-1PSID=expired-psid
        \\__Secure-1PSIDTS=expired-ts
    ).expectEqualFmt(Shown{ .result = &result });
}

test "P23-GOOGLE result remains owned after its fake profile and environment are destroyed" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var fixture = try Fixture.init("plain-account");
    var live = true;
    defer if (live) fixture.deinit();
    var parsed = try settings(enabled);
    defer parsed.deinit();
    const ctx = fixture.context(a);
    var result = try browser.readGoogle(&ctx, &parsed.value);
    defer result.deinit();
    fixture.deinit();
    live = false;
    try oh.snap(@src(),
        \\available
        \\__Secure-1PSID=fixture-psid
        \\__Secure-1PSIDTS=fixture-ts
        \\NID=fixture-nid
    ).expectEqualFmt(Shown{ .result = &result });
}
test "P23-GOOGLE env opt-in is exact and disabled invalid settings do no work" {
    var fixture = try Fixture.init("plain-account");
    defer fixture.deinit();
    var parsed = try settings("{\"allowBrowserCookies\":false,\"chromeProfile\":\"forbidden\"}");
    defer parsed.deinit();
    fixture.allow_value = "true";
    const ctx = fixture.context(a);
    var disabled = try browser.readGoogle(&ctx, &parsed.value);
    defer disabled.deinit();
    try std.testing.expectEqual(.disabled, disabled.status);
    try std.testing.expectEqual(@as(usize, 0), fixture.calls);
    fixture.allow_value = "1";
    var invalid = try browser.readGoogle(&ctx, &parsed.value);
    defer invalid.deinit();
    try std.testing.expectEqual(.invalid_config, invalid.status);
    try std.testing.expect(std.mem.endsWith(u8, invalid.diagnostic.?.message, "is no longer supported; use browserCookies.profile"));
    try std.testing.expectEqual(@as(usize, 0), fixture.calls);
}
test "P23-GOOGLE configured profile path is rejected before filesystem or password access" {
    var fixture = try Fixture.init("plain-account");
    defer fixture.deinit();
    var parsed = try settings("{\"allowBrowserCookies\":true,\"browserCookies\":{\"profile\":\"../outside\"}}");
    defer parsed.deinit();
    const ctx = fixture.context(a);
    const native = iog.get();
    var vtable = native.vtable.*;
    vtable.dirOpenDir = FsTrap.openDir;
    vtable.dirStatFile = FsTrap.statFile;
    vtable.dirOpenFile = FsTrap.openFile;
    vtable.dirRealPath = FsTrap.realPath;
    vtable.dirRealPathFile = FsTrap.realPathFile;
    FsTrap.calls = 0;
    iog.init(.{ .userdata = native.userdata, .vtable = &vtable });
    defer iog.init(native);
    var result = try browser.readGoogle(&ctx, &parsed.value);
    defer result.deinit();
    try std.testing.expectEqual(.invalid_config, result.status);
    try std.testing.expect(std.mem.endsWith(u8, result.diagnostic.?.message, "must be a profile directory name, not a path"));
    try std.testing.expectEqual(@as(usize, 0), FsTrap.calls);
    try std.testing.expectEqual(@as(usize, 0), fixture.calls);
}
test "P23-GOOGLE real profile symlink outside preset is refused before key lookup" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var fixture = try Fixture.init("plain-account");
    defer fixture.deinit();
    try iog.makePath(fixture.tmp.dir, "outside");
    try iog.writeFile(fixture.tmp.dir, "outside/Cookies", @embedFile("../../../test/fixtures/p23-google/plain-account.sqlite3"));
    const outside = try std.fs.path.join(a, &.{ fixture.home, "outside" });
    defer a.free(outside);
    try fixture.tmp.dir.symLink(iog.get(), outside, ".config/chromium/Escaped", .{ .is_directory = true });
    var parsed = try settings("{\"allowBrowserCookies\":true,\"browserCookies\":{\"browser\":\"chromium\",\"profile\":\"Escaped\"}}");
    defer parsed.deinit();
    const ctx = fixture.context(a);
    var result = try browser.readGoogle(&ctx, &parsed.value);
    defer result.deinit();
    try std.testing.expectEqual(.unavailable, result.status);
    try std.testing.expectEqual(@as(usize, 1), result.diagnostic.?.attempts.len);
    try oh.snap(@src(),
        \\unsafe-profile
    ).expectEqualFmt(Argv{ .args = &.{result.diagnostic.?.attempts[0].status} });
    try std.testing.expectEqual(@as(usize, 0), fixture.calls);
}
test "P23-GOOGLE real profile enumeration selects Profile 2 before Profile 10" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var fixture = try Fixture.init("missing-required");
    defer fixture.deinit();
    try iog.makePath(fixture.tmp.dir, ".config/chromium/Profile 2");
    try iog.makePath(fixture.tmp.dir, ".config/chromium/Profile 10");
    try iog.writeFile(fixture.tmp.dir, ".config/chromium/Profile 2/Cookies", @embedFile("../../../test/fixtures/p23-google/encrypted-account.sqlite3"));
    try iog.writeFile(fixture.tmp.dir, ".config/chromium/Profile 10/Cookies", @embedFile("../../../test/fixtures/p23-google/plain-account.sqlite3"));
    var parsed = try settings("{\"allowBrowserCookies\":true,\"browserCookies\":{\"browser\":\"chromium\"}}");
    defer parsed.deinit();
    const ctx = fixture.context(a);
    var result = try browser.readGoogle(&ctx, &parsed.value);
    defer result.deinit();
    try oh.snap(@src(),
        \\available
        \\__Secure-1PSID=encrypted-psid
        \\__Secure-1PSIDTS=encrypted-ts
    ).expectEqualFmt(Shown{ .result = &result });
}
test "P23-GOOGLE explicit SQLite backend cancellation propagates through public browser inspection" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var fixture = try Fixture.init("plain-account");
    defer fixture.deinit();
    fixture.disable_native = true;
    fixture.command_error = error.Aborted;
    var parsed = try settings(enabled);
    defer parsed.deinit();
    const ctx = fixture.context(a);
    try std.testing.expectError(error.Aborted, browser.readGoogle(&ctx, &parsed.value));
    try std.testing.expectEqual(@as(usize, 1), fixture.calls);
}
fn allocatedGoogle(alloc: std.mem.Allocator, fixture: *Fixture, config: *const std.json.Value) !void {
    const ctx = fixture.context(alloc);
    var result = try browser.readGoogle(&ctx, config);
    defer result.deinit();
    try std.testing.expectEqual(.available, result.status);
    try std.testing.expectEqual(@as(usize, 3), result.cookies.len);
}
test "P23-GOOGLE public owned profile acquisition propagates every allocator failure without leaks" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var fixture = try Fixture.init("plain-account"); // Base allocator owns the filesystem/environment fixture.
    defer fixture.deinit();
    var parsed = try settings(enabled);
    defer parsed.deinit();
    try std.testing.checkAllAllocationFailures(a, allocatedGoogle, .{ &fixture, &parsed.value });
}

fn profileOrderCase(first_name: []const u8, second_name: []const u8) !void {
    var fixture = try Fixture.init("missing-required");
    defer fixture.deinit();
    const first_dir = try std.fs.path.join(a, &.{ ".config/chromium", first_name });
    defer a.free(first_dir);
    const second_dir = try std.fs.path.join(a, &.{ ".config/chromium", second_name });
    defer a.free(second_dir);
    try iog.makePath(fixture.tmp.dir, first_dir);
    try iog.makePath(fixture.tmp.dir, second_dir);
    const first_db = try std.fs.path.join(a, &.{ first_dir, "Cookies" });
    defer a.free(first_db);
    const second_db = try std.fs.path.join(a, &.{ second_dir, "Cookies" });
    defer a.free(second_db);
    try iog.writeFile(fixture.tmp.dir, first_db, @embedFile("../../../test/fixtures/p23-google/encrypted-account.sqlite3"));
    try iog.writeFile(fixture.tmp.dir, second_db, @embedFile("../../../test/fixtures/p23-google/plain-account.sqlite3"));
    var parsed = try settings("{\"allowBrowserCookies\":true,\"browserCookies\":{\"browser\":\"chromium\"}}");
    defer parsed.deinit();
    const ctx = fixture.context(a);
    var result = try browser.readGoogle(&ctx, &parsed.value);
    defer result.deinit();
    try oh.snap(@src(),
        \\available
        \\__Secure-1PSID=encrypted-psid
        \\__Secure-1PSIDTS=encrypted-ts
    ).expectEqualFmt(Shown{ .result = &result });
}
test "P23-GOOGLE public accented profile wins before Zulu like the exact source oracle" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    try profileOrderCase("\xc3\x89clair", "Zulu");
}
test "P23-GOOGLE public profile ordering ignores Latin accents and case before numeric runs" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    try profileOrderCase("\xc3\x89clair 2", "eclair 10");
}
test "P23-GOOGLE public profile rank accepts JS whitespace before Profile number" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    try profileOrderCase("Profile\xc2\xa02", "Person 1");
}
test "P23-GOOGLE public ASCII base and numeric order remains source matched" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    try profileOrderCase("alpha 2", "ALPHA 10");
}

const windows_enabled = "{\"allowBrowserCookies\":true,\"browserCookies\":{\"browser\":\"chrome\",\"profile\":\"Default\"}}";
test "P23-GOOGLE Windows owned SQLite v10 GCM profile uses explicit protected fixture key" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var fixture = try Fixture.initWindows("windows-v10");
    defer fixture.deinit();
    var parsed = try settings(windows_enabled);
    defer parsed.deinit();
    const ctx = fixture.context(a);
    var result = try browser.readGoogle(&ctx, &parsed.value);
    defer result.deinit();
    try oh.snap(@src(),
        \\available
        \\__Secure-1PSID=windows-v10-psid
        \\__Secure-1PSIDTS=windows-v10-ts
    ).expectEqualFmt(Shown{ .result = &result });
    try std.testing.expectEqual(@as(usize, 1), fixture.calls);
}
test "P23-GOOGLE Windows app bound v20 stays explicitly unavailable like the source oracle" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var fixture = try Fixture.initWindows("windows-v20");
    defer fixture.deinit();
    var parsed = try settings(windows_enabled);
    defer parsed.deinit();
    const ctx = fixture.context(a);
    var result = try browser.readGoogle(&ctx, &parsed.value);
    defer result.deinit();
    try oh.snap(@src(),
        \\unavailable
        \\diagnostic: Windows Chromium v20 app-bound cookies are not supported.
        \\Chrome/Default (decryption-failed)
    ).expectEqualFmt(Shown{ .result = &result });
    try std.testing.expectEqual(@as(usize, 1), fixture.calls);
}
fn allocatedWindowsGoogle(alloc: std.mem.Allocator, fixture: *Fixture, config: *const std.json.Value) !void {
    const ctx = fixture.context(alloc);
    var result = try browser.readGoogle(&ctx, config);
    defer result.deinit();
    try std.testing.expectEqual(.available, result.status);
    try std.testing.expectEqual(@as(usize, 2), result.cookies.len);
}
test "P23-GOOGLE Windows actual profile GCM inspection unwinds every allocation failure" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var fixture = try Fixture.initWindows("windows-v10");
    defer fixture.deinit();
    var parsed = try settings(windows_enabled);
    defer parsed.deinit();
    try std.testing.checkAllAllocationFailures(a, allocatedWindowsGoogle, .{ &fixture, &parsed.value });
}

test "P23-GOOGLE schema missing meta table deliberately uses source version zero" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var fixture = try Fixture.init("missing-meta");
    defer fixture.deinit();
    var parsed = try settings(enabled);
    defer parsed.deinit();
    const ctx = fixture.context(a);
    var result = try browser.readGoogle(&ctx, &parsed.value);
    defer result.deinit();
    try oh.snap(@src(),
        \\available
        \\__Secure-1PSID=fixture-psid
        \\__Secure-1PSIDTS=fixture-ts
        \\NID=fixture-nid
    ).expectEqualFmt(Shown{ .result = &result });
}
test "P23-GOOGLE schema ignored meta query failure preserves the actual decryption diagnostic" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var fixture = try Fixture.init("missing-meta-decrypt");
    defer fixture.deinit();
    var parsed = try settings(enabled);
    defer parsed.deinit();
    const ctx = fixture.context(a);
    var result = try browser.readGoogle(&ctx, &parsed.value);
    defer result.deinit();
    try oh.snap(@src(),
        \\unavailable
        \\diagnostic: Required Gemini cookies could not be decrypted.
        \\Chromium/Default (decryption-failed)
    ).expectEqualFmt(Shown{ .result = &result });
}
test "P23-GOOGLE schema native SQLite text uses Node replacement UTF8 semantics" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var fixture = try Fixture.init("invalid-plain-text");
    defer fixture.deinit();
    var parsed = try settings(enabled);
    defer parsed.deinit();
    const ctx = fixture.context(a);
    var result = try browser.readGoogle(&ctx, &parsed.value);
    defer result.deinit();
    try std.testing.expectEqual(.available, result.status);
    const ShownHex = struct {
        result: *const browser.Result,
        pub fn format(self: @This(), writer: *std.Io.Writer) !void {
            for (self.result.cookies) |cookie| {
                if (!std.mem.eql(u8, cookie.name, "__Secure-1PSID")) continue;
                for (cookie.value) |byte| try writer.print("{x:0>2}", .{byte});
            }
        }
    };
    try oh.snap(@src(),
        \\efbfbd
    ).expectEqualFmt(ShownHex{ .result = &result });
}
test "P23-GOOGLE schema SQLite BLOB values are not browser cookie strings" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var fixture = try Fixture.init("blob-plain-value");
    defer fixture.deinit();
    var parsed = try settings(enabled);
    defer parsed.deinit();
    const ctx = fixture.context(a);
    var result = try browser.readGoogle(&ctx, &parsed.value);
    defer result.deinit();
    try oh.snap(@src(),
        \\unavailable
        \\diagnostic: Required Gemini cookies could not be decrypted.
        \\Chromium/Default (decryption-failed)
    ).expectEqualFmt(Shown{ .result = &result });
}
