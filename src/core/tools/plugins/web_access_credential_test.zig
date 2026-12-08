//! P23 credential-source.ts 0.33.0 regressions. Public fake values only.
const std = @import("std");
const credential = @import("web_access_credential.zig");
const plugin = @import("../plugin.zig");
const oh = @import("ohsnap"){};
const builtin = @import("builtin");
const tools = @import("../../tools.zig");
const iog = @import("iog");

const ContractProc = struct {
    const proc = @import("../pi_proc.zig");
    stdout: []const u8,
    stderr: []const u8 = "",
    stdout_limit: usize = 0,
    stderr_limit: usize = 0,

    fn runner(self: *ContractProc) proc.Runner {
        return .{ .ctx = self, .run_fn = unusedRun, .request_fn = request };
    }
    fn unusedRun(_: ?*anyopaque, _: std.mem.Allocator, _: []const []const u8) proc.RunError!proc.RunResult {
        return error.SpawnFailed;
    }
    fn request(context: ?*anyopaque, alloc: std.mem.Allocator, req: proc.Request) proc.RequestError!proc.RunResult {
        const self: *ContractProc = @ptrCast(@alignCast(context.?));
        self.stdout_limit = req.stdout_limit;
        self.stderr_limit = req.stderr_limit;
        if (self.stdout.len > req.stdout_limit or self.stderr.len > req.stderr_limit) return error.OutputTooLarge;
        const stdout = try alloc.dupe(u8, self.stdout);
        errdefer alloc.free(stdout);
        return .{ .stdout = stdout, .stderr = try alloc.dupe(u8, self.stderr), .code = 0 };
    }
};

test "P23-CONTRACT credential command output uses Node UTF8 replacement" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var env: plugin.WindowsEnv = .{ .entries = &.{} };
    var process: ContractProc = .{ .stdout = " \xff\xe2\x82 " };
    const ctx: plugin.Ctx = .{ .alloc = arena.allocator(), .env = env.env(), .proc = process.runner() };
    const result = try credential.resolve(&ctx, arena.allocator(), "Fixture", "!public-fixture", null);
    try std.testing.expect(result == .value);
    try std.testing.expectEqualStrings("\xef\xbf\xbd\xef\xbf\xbd", result.value.?);
}

test "P23-CONTRACT credential decoded UTF8 byte length enforces the output cap" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const bytes = try arena.allocator().alloc(u8, 6000);
    @memset(bytes, 0xff);
    var env: plugin.WindowsEnv = .{ .entries = &.{} };
    var process: ContractProc = .{ .stdout = bytes };
    const ctx: plugin.Ctx = .{ .alloc = arena.allocator(), .env = env.env(), .proc = process.runner() };
    const result = try credential.resolve(&ctx, arena.allocator(), "Fixture", "!public-fixture", null);
    try std.testing.expect(result == .failed);
    try std.testing.expectEqualStrings("Fixture credential resolution failed: command-output-too-large", result.failed);
}

test "P23-CONTRACT credential preserves the source stdout and stderr cap boundaries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const bytes = try alloc.alloc(u8, 16386);
    @memset(bytes, 'p');
    var env: plugin.WindowsEnv = .{ .entries = &.{} };
    var process: ContractProc = .{ .stdout = bytes[0..16384], .stderr = bytes[0..16385] };
    const ctx: plugin.Ctx = .{ .alloc = alloc, .env = env.env(), .proc = process.runner() };
    const accepted = try credential.resolve(&ctx, alloc, "Fixture", "!public-fixture", null);
    try std.testing.expect(accepted == .value);
    try std.testing.expectEqual(@as(usize, 16384), accepted.value.?.len);
    try std.testing.expectEqual(@as(usize, 16385), process.stdout_limit);
    try std.testing.expectEqual(@as(usize, 16385), process.stderr_limit);
    process.stdout = bytes[0..16385];
    const stdout_rejected = try credential.resolve(&ctx, alloc, "Fixture", "!public-fixture", null);
    try std.testing.expectEqualStrings("Fixture credential resolution failed: command-output-too-large", stdout_rejected.failed);
    process.stdout = "public";
    process.stderr = bytes;
    const stderr_rejected = try credential.resolve(&ctx, alloc, "Fixture", "!public-fixture", null);
    try std.testing.expectEqualStrings("Fixture credential resolution failed: command-output-too-large", stderr_rejected.failed);
}

test "P23-CONTRACT native credential command decodes invalid UTF8" {
    // Windows has no `printf`, so the command source needs a POSIX shell.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var env: plugin.WindowsEnv = .{ .entries = &.{} };
    const ctx: plugin.Ctx = .{ .alloc = arena.allocator(), .env = env.env() };
    const result = try credential.resolve(&ctx, arena.allocator(), "Fixture", "!printf '\\377'", null);
    try std.testing.expect(result == .value);
    try std.testing.expectEqualStrings("\xef\xbf\xbd", result.value.?);
}

test "P23-CRED explicit source precedence and malformed names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const Env = struct {
        fn get(_: ?*const anyopaque, name: []const u8) ?[]const u8 {
            return if (std.mem.eql(u8, name, "PUBLIC_TOKEN")) " public-fixture-value " else null;
        }
    };
    const ctx: plugin.Ctx = .{ .alloc = arena.allocator(), .env = .{ .get_fn = Env.get } };
    var got: [6]?[]const u8 = undefined;
    for ([_][]const u8{ "$$literal", "$!literal", "$PUBLIC_TOKEN", "${PUBLIC_TOKEN}", "configured", "  " }, 0..) |source, i| {
        got[i] = (try credential.resolve(&ctx, arena.allocator(), "Fixture", source, "environment")).value;
    }
    try oh.snap(@src(),
        \\[6]?[]const u8
        \\  [0]: ?[]const u8
        \\    "$literal"
        \\  [1]: ?[]const u8
        \\    "!literal"
        \\  [2]: ?[]const u8
        \\    "public-fixture-value"
        \\  [3]: ?[]const u8
        \\    "public-fixture-value"
        \\  [4]: ?[]const u8
        \\    "environment"
        \\  [5]: ?[]const u8
        \\    "environment"
    ).expectEqual(got);
    const invalid = try credential.resolve(&ctx, arena.allocator(), "Fixture", "${PUBLIC_TOKEN:-default}", "environment");
    try std.testing.expectEqualStrings("Fixture credential resolution failed: invalid-source", invalid.failed);
}

test "P23-CRED real commands classify nonzero empty and multiline output" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var env: plugin.WindowsEnv = .{ .entries = &.{.{ .key = "PATH", .value = if (builtin.os.tag == .windows) "C:\\Windows\\System32" else "/usr/bin:/bin" }} };
    const ctx: plugin.Ctx = .{ .alloc = arena.allocator(), .env = env.env() };
    const cases = [_]struct { command: []const u8, suffix: []const u8 }{
        .{ .command = "!exit 7", .suffix = "command-failed" },
        .{ .command = if (builtin.os.tag == .windows) "!rem public empty output" else "!printf '  '", .suffix = "command-empty" },
        .{ .command = if (builtin.os.tag == .windows) "!echo a&echo b" else "!printf 'a\\nb'", .suffix = "command-invalid-output" },
    };
    for (cases) |case| {
        const result = try credential.resolve(&ctx, arena.allocator(), "Fixture", case.command, null);
        try std.testing.expectEqualStrings(try std.fmt.allocPrint(arena.allocator(), "Fixture credential resolution failed: {s}", .{case.suffix}), result.failed);
    }
}

test "P23-CRED a blocked silent command reaches the five second deadline" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var env: plugin.WindowsEnv = .{ .entries = &.{.{ .key = "PATH", .value = if (builtin.os.tag == .windows) "C:\\Windows\\System32" else "/usr/bin:/bin" }} };
    const ctx: plugin.Ctx = .{ .alloc = arena.allocator(), .env = env.env() };
    const start = iog.unixMilli();
    const result = try credential.resolve(&ctx, arena.allocator(), "Fixture", if (builtin.os.tag == .windows) "!for /L %i in (1,1,2147483647) do @rem silent" else "!while :; do :; done", null);
    try std.testing.expectEqualStrings("Fixture credential resolution failed: command-timeout", result.failed);
    const elapsed = iog.unixMilli() - start;
    try std.testing.expect(elapsed >= 4900 and elapsed < 7500);
}

const TimedCancel = struct {
    const Bind = tools.CancelSrc.Bind(TimedCancel, canceled);
    cancel_src: tools.CancelSrc = .{ .vt = &Bind.vt },
    since: i64,
    fn canceled(self: *TimedCancel) bool {
        return iog.unixMilli() - self.since >= 100;
    }
};

test "P23-CRED caller cancellation interrupts a command that emits no output" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var env: plugin.WindowsEnv = .{ .entries = &.{.{ .key = "PATH", .value = if (builtin.os.tag == .windows) "C:\\Windows\\System32" else "/usr/bin:/bin" }} };
    var cancel: TimedCancel = .{ .since = iog.unixMilli() };
    const ctx: plugin.Ctx = .{ .alloc = arena.allocator(), .env = env.env(), .cancel = &cancel.cancel_src };
    const result = try credential.resolve(&ctx, arena.allocator(), "Fixture", if (builtin.os.tag == .windows) "!for /L %i in (1,1,2147483647) do @rem silent" else "!while :; do :; done", null);
    try std.testing.expectEqualStrings("Fixture credential resolution failed: aborted", result.failed);
    try std.testing.expect(iog.unixMilli() - cancel.since < 2000);
}

test "P23-CRED stdout and stderr floods fail before a credential can escape" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var env: plugin.WindowsEnv = .{ .entries = &.{.{ .key = "PATH", .value = if (builtin.os.tag == .windows) "C:\\Windows\\System32" else "/usr/bin:/bin" }} };
    const ctx: plugin.Ctx = .{ .alloc = arena.allocator(), .env = env.env() };
    const commands = if (builtin.os.tag == .windows) [_][]const u8{
        "!for /L %i in (1,1,10000) do @echo public-fixture-output",
        "!for /L %i in (1,1,10000) do @echo public-fixture-output 1>&2",
    } else [_][]const u8{
        "!while :; do printf 'public-fixture-output'; done",
        "!while :; do printf 'public-fixture-output' >&2; done",
    };
    for (commands) |command| {
        const result = try credential.resolve(&ctx, arena.allocator(), "Fixture", command, null);
        try std.testing.expectEqualStrings("Fixture credential resolution failed: command-output-too-large", result.failed);
    }
}

// Break caught: forwarding only fixed names loses 1Password's OP_SESSION_*
// variables; forwarding everything exposes unrelated credentials to commands.
test "P23-CRED commands receive matching OP sessions through the explicit environment" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var env: plugin.WindowsEnv = .{ .entries = &.{
        .{ .key = "OP_SESSION_fixture_1", .value = "public-session-fixture" },
        .{ .key = "OP_SESSION_bad-name", .value = "must-not-forward" },
        .{ .key = "UNRELATED_PROVIDER_KEY", .value = "must-not-forward" },
        .{ .key = "PATH", .value = if (builtin.os.tag == .windows) "C:\\Windows\\System32" else "/usr/bin:/bin" },
    } };
    const ctx: plugin.Ctx = .{ .alloc = arena.allocator(), .env = env.env() };
    const command = if (builtin.os.tag == .windows)
        "!echo %OP_SESSION_fixture_1%"
    else
        "!printf '%s:%s:%s' \"$OP_SESSION_fixture_1\" \"${UNRELATED_PROVIDER_KEY-unset}\" \"${OP_SESSION_bad-unset}\"";
    const result = try credential.resolve(&ctx, arena.allocator(), "Fixture", command, "ignored");
    try std.testing.expect(result == .value);
    try std.testing.expectEqualStrings(if (builtin.os.tag == .windows) "public-session-fixture" else "public-session-fixture:unset:unset", result.value.?);
}
