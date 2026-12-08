const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const proc = @import("pi_proc.zig");
const tools = @import("../tools.zig");
const Allocator = std.mem.Allocator;
const windows = builtin.os.tag == .windows;

const Win = struct {
    const W = std.os.windows;
    extern "kernel32" fn OpenProcess(access: u32, inherit: W.BOOL, pid: u32) callconv(.winapi) ?W.HANDLE;
    extern "kernel32" fn WaitForSingleObject(handle: W.HANDLE, milliseconds: u32) callconv(.winapi) u32;
};

fn readFile(alloc: Allocator, dir: std.Io.Dir, path: []const u8, limit: usize) ![]u8 {
    const file = try iog.openFile(dir, path, .{});
    defer file.close(iog.get());
    // /proc reports a zero stat size; consume the stream rather than using
    // the regular-file size shortcut in iog.readFileAllocHandle.
    var buffer: [128]u8 = undefined;
    var reader = file.readerStreaming(iog.get(), &buffer);
    return reader.interface.allocRemaining(alloc, .limited(limit));
}

fn now() i96 {
    return std.Io.Clock.awake.now(iog.get()).nanoseconds;
}

const Later = struct {
    cancel_src: tools.CancelSrc = .{ .vt = &tools.CancelSrc.Bind(@This(), canceled).vt },
    at: i64,
    fn canceled(self: *@This()) bool {
        return @divTrunc(now(), std.time.ns_per_ms) >= self.at;
    }
};

fn live(pid: u32) !bool {
    if (windows) {
        const handle = Win.OpenProcess(0x00100000, .FALSE, pid) orelse switch (std.os.windows.GetLastError()) {
            .INVALID_PARAMETER => return false,
            else => |err| return std.os.windows.unexpectedError(err),
        };
        defer std.os.windows.CloseHandle(handle);
        return switch (Win.WaitForSingleObject(handle, 0)) {
            0 => false,
            0x102 => true,
            else => error.ProcessProbeFailed,
        };
    }
    if (builtin.os.tag == .linux) {
        var path: [64]u8 = undefined;
        const name = try std.fmt.bufPrint(&path, "/proc/{d}/stat", .{pid});
        const file = iog.openFile(iog.cwd(), name, .{}) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return err,
        };
        defer file.close(iog.get());
        var buffer: [4096]u8 = undefined;
        const n = while (true) {
            const rc = std.posix.system.read(file.handle, &buffer, buffer.len);
            switch (std.posix.errno(rc)) {
                .SUCCESS => break @as(usize, @intCast(rc)),
                .SRCH, .NOENT => return false, // It exited between open and read.
                .INTR => continue,
                else => |err| return std.posix.unexpectedErrno(err),
            }
        };
        if (n == 0) return false; // The process disappeared during this read.
        const data = buffer[0..n];
        const end = std.mem.lastIndexOfScalar(u8, data, ')') orelse return error.InvalidProcessStatus;
        // An orphaned zombie is no longer executing; only the direct child can
        // be reaped here. Its descendants are reaped by their new parent/init.
        return data[end + 2] != 'Z' and data[end + 2] != 'X';
    }
    std.posix.kill(@intCast(pid), @fromBackingInt(@intCast(0))) catch |err| switch (err) {
        error.ProcessNotFound => return false,
        else => return err,
    };
    return true;
}

fn stopFixture(pid: u32) !void {
    if (!try live(pid)) return;
    if (windows) {
        // 0x00100001 is SYNCHRONIZE|PROCESS_TERMINATE: the handle both asks the
        // process to die and tells us when the process object is signalled.
        const handle = Win.OpenProcess(0x00100001, .FALSE, pid) orelse return error.ProcessCleanupOpenFailed;
        defer std.os.windows.CloseHandle(handle);
        const status = std.os.windows.ntdll.NtTerminateProcess(handle, @fromBackingInt(@intCast(1)));
        switch (status) {
            .SUCCESS => {},
            // Job shutdown is asynchronous (pz's pi_proc.zig polls the job's
            // processes, and Pi's taskkill /T does not wait at all): the process
            // can already be exiting when the fixture is cleaned up. Asking an
            // exiting process to terminate is not an error; the bounded wait
            // below is what decides.
            .PROCESS_IS_TERMINATING => {},
            else => return std.os.windows.unexpectedStatus(status),
        }
        switch (Win.WaitForSingleObject(handle, 5000)) {
            0 => {},
            0x102 => return error.ProcessCleanupTimedOut,
            else => return error.ProcessCleanupWaitFailed,
        }
        return;
    }
    std.posix.kill(@intCast(pid), .KILL) catch |err| switch (err) {
        error.ProcessNotFound => return,
        else => return err,
    };
}

const Fixture = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    argv: []const []const u8,
    const names = [_][]const u8{ "leader.pid", "child.pid", "grand.pid" };

    fn init(mode: []const u8) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const root = try iog.realpathAlloc(a, tmp.dir, ".");
        if (windows) {
            try iog.writeFile(tmp.dir, "leader.ps1",
                \\param($Root, $Mode)
                \\$argsText = '-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}\child.ps1" "{0}"' -f $Root
                \\$child = Start-Process -FilePath "$PSHOME\powershell.exe" -ArgumentList $argsText -WindowStyle Hidden -PassThru
                \\Set-Content -LiteralPath "$Root\leader.pid" -Value $PID
                \\while (-not (Test-Path -LiteralPath "$Root\grand.pid")) { Start-Sleep -Milliseconds 10 }
                \\if ($Mode -eq 'flood') { [Console]::Out.Write('01234567890123456789') }
                \\Wait-Process -Id $child.Id
                \\
            );
            try iog.writeFile(tmp.dir, "child.ps1",
                \\param($Root)
                \\$argsText = '-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}\grand.ps1" "{0}"' -f $Root
                \\$child = Start-Process -FilePath "$PSHOME\powershell.exe" -ArgumentList $argsText -WindowStyle Hidden -PassThru
                \\Set-Content -LiteralPath "$Root\child.pid" -Value $PID
                \\Wait-Process -Id $child.Id
                \\
            );
            try iog.writeFile(tmp.dir, "grand.ps1",
                \\param($Root)
                \\Set-Content -LiteralPath "$Root\grand.pid" -Value $PID
                \\Start-Sleep -Seconds 20
                \\
            );
            const args: []const []const u8 = &.{ "powershell.exe", "-NoLogo", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", try std.fs.path.join(a, &.{ root, "leader.ps1" }), root, mode };
            return .{ .tmp = tmp, .arena = arena, .argv = try a.dupe([]const u8, args) };
        }
        try iog.writeFile(tmp.dir, "leader.sh",
            \\if [ "$2" = close ]; then exec >/dev/null 2>&1; fi
            \\/bin/sh "$1/child.sh" "$1" &
            \\printf '%s\n' "$$" > "$1/leader.pid"
            \\while [ ! -f "$1/grand.pid" ]; do /bin/sleep 0.01; done
            \\if [ "$2" = flood ]; then printf '01234567890123456789'; fi
            \\wait
            \\
        );
        try iog.writeFile(tmp.dir, "child.sh",
            \\trap '' TERM
            \\/bin/sh "$1/grand.sh" "$1" &
            \\printf '%s\n' "$$" > "$1/child.pid"
            \\wait
            \\
        );
        try iog.writeFile(tmp.dir, "grand.sh",
            \\trap '' TERM
            \\printf '%s\n' "$$" > "$1/grand.pid"
            \\exec /bin/sleep 20
            \\
        );
        const argv = try a.dupe([]const u8, &.{ "/bin/sh", try std.fs.path.join(a, &.{ root, "leader.sh" }), root, mode });
        return .{ .tmp = tmp, .arena = arena, .argv = argv };
    }

    fn pid(self: *Fixture, name: []const u8) !u32 {
        const data = try readFile(std.testing.allocator, self.tmp.dir, name, 64);
        defer std.testing.allocator.free(data);
        return std.fmt.parseInt(u32, std.mem.trim(u8, data, " \t\r\n"), 10);
    }

    fn deinit(self: *Fixture) void {
        // Only the three PIDs reported in this fixture's private directory.
        // Never signal the test runner's inherited process group.
        for (names) |name| {
            const id = self.pid(name) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => std.debug.panic("fixture PID read: {s}", .{@errorName(err)}),
            };
            stopFixture(id) catch |err| std.debug.panic("fixture cleanup: {s}", .{@errorName(err)});
        }
        self.arena.deinit();
        self.tmp.cleanup();
    }

    fn stopped(self: *Fixture) !void {
        for (names) |name| {
            const id = self.pid(name) catch |err| switch (err) {
                // A process of the tree never wrote its pid: the request was
                // stopped before the tree was up, so whether it stops
                // descendants cannot be judged. Say which ones started.
                error.FileNotFound => {
                    for (names) |each| {
                        const started = if (self.pid(each)) |_| true else |e| switch (e) {
                            error.FileNotFound => false,
                            else => return e,
                        };
                        std.debug.print("P23-TREE fixture: {s} {s}\n", .{ each, if (started) "written" else "missing" });
                    }
                    return error.FixtureTreeNotUp;
                },
                else => return err,
            };
            const until = now() + 500 * std.time.ns_per_ms;
            while (try live(id)) {
                if (now() >= until) return error.DescendantSurvived;
                try std.Io.sleep(iog.get(), .fromMilliseconds(10), .awake);
            }
        }
        if (builtin.os.tag == .linux) {
            var path: [64]u8 = undefined;
            const name = try std.fmt.bufPrint(&path, "/proc/{d}/stat", .{try self.pid("leader.pid")});
            try std.testing.expectError(error.FileNotFound, iog.statFile(iog.cwd(), name));
        }
    }
};

fn interrupted(req: proc.Request, expected: anyerror) !void {
    const began = now();
    if (proc.std_runner.request(std.testing.allocator, req)) |result| {
        result.deinit(std.testing.allocator);
        return error.ExpectedInterruption;
    } else |err| try std.testing.expectEqual(expected, err);
    try std.testing.expect(now() - began < @as(i96, (req.timeout_ms orelse deadline()) + 4500) * std.time.ns_per_ms);
}

/// The silent deadline, and when a timed caller abort fires. It must outlast
/// the start of the whole fixture tree: on Windows that is three cold
/// `powershell.exe` starts (leader, child, grandchild), which took longer than
/// 6 s on a GitHub x64 runner, so the deadline fired before `grand.pid` existed.
fn deadline() u64 {
    return if (windows) 12000 else 250;
}

test "P23-TREE silent deadline stops descendants and preserves unrelated process" {
    var fixture = try Fixture.init("silent");
    defer fixture.deinit();
    var unrelated = try std.process.spawn(iog.get(), .{ .argv = if (windows) &.{ "powershell.exe", "-NoProfile", "-NonInteractive", "-Command", "Start-Sleep -Seconds 20" } else &.{ "/bin/sleep", "20" }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore, .create_no_window = true });
    defer unrelated.kill(iog.get());
    const began = now();
    try interrupted(.{ .argv = fixture.argv, .tree = true, .timeout_ms = deadline() }, error.TimedOut);
    try std.testing.expect(now() - began < @as(i96, deadline() + 4500) * std.time.ns_per_ms);
    try fixture.stopped();
    if (windows) {
        try std.testing.expectEqual(@as(u32, 0x102), Win.WaitForSingleObject(unrelated.id.?, 0));
    } else {
        try std.posix.kill(unrelated.id.?, @fromBackingInt(@intCast(0)));
    }
}

test "P23-TREE caller abort stops silent descendants" {
    var fixture = try Fixture.init("silent");
    defer fixture.deinit();
    var later: Later = .{ .at = @as(i64, @intCast(@divTrunc(now(), std.time.ns_per_ms))) + @as(i64, @intCast(deadline())) };
    try interrupted(.{ .argv = fixture.argv, .tree = true, .cancel = &later.cancel_src }, error.Aborted);
    try fixture.stopped();
}

test "P23-TREE deadline after both streams reach EOF stops descendants" {
    if (windows) return error.SkipZigTest; // POSIX close-before-wait path; Windows has separate job coverage.
    var fixture = try Fixture.init("close");
    defer fixture.deinit();
    try interrupted(.{ .argv = fixture.argv, .tree = true, .timeout_ms = deadline() }, error.TimedOut);
    try fixture.stopped();
}

test "P23-TREE output limit stops descendants" {
    var fixture = try Fixture.init("flood");
    defer fixture.deinit();
    try interrupted(.{ .argv = fixture.argv, .tree = true, .stdout_limit = 3, .timeout_ms = deadline() + 3000 }, error.OutputTooLarge);
    try fixture.stopped();
}

test "P23-TREE default request retains direct-child ownership" {
    var fixture = try Fixture.init("silent");
    defer fixture.deinit();
    try interrupted(.{ .argv = fixture.argv, .timeout_ms = deadline() }, error.TimedOut);
    try std.testing.expect(try live(try fixture.pid("child.pid")));
    try std.testing.expect(try live(try fixture.pid("grand.pid")));
}

test "P23-TREE successful nonzero request retains output and exit status" {
    const argv: []const []const u8 = if (windows) &.{ "powershell.exe", "-NoProfile", "-NonInteractive", "-Command", "[Console]::Out.Write('out'); [Console]::Error.Write('err'); exit 7" } else &.{ "/bin/sh", "-c", "printf out; printf err >&2; exit 7" };
    const result = try proc.std_runner.request(std.testing.allocator, .{ .argv = argv, .tree = true, .timeout_ms = 5000 });
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?i32, 7), result.code);
    try std.testing.expectEqualStrings("out", result.stdout);
    try std.testing.expectEqualStrings("err", result.stderr);
}

test "P23-TREE pre-aborted request does not spawn" {
    var fixture = try Fixture.init("silent");
    defer fixture.deinit();
    var later: Later = .{ .at = 0 };
    try interrupted(.{ .argv = fixture.argv, .tree = true, .cancel = &later.cancel_src }, error.Aborted);
    try std.testing.expectError(error.FileNotFound, fixture.pid("leader.pid"));
}

const HeldDescendant = struct {
    cancel_src: tools.CancelSrc = .{ .vt = &tools.CancelSrc.Bind(@This(), canceled).vt },
    fixture: *Fixture,
    handle: ?std.os.windows.HANDLE = null,
    fault: ?anyerror = null,
    at: i64,

    fn canceled(self: *@This()) bool {
        if (self.handle == null) {
            const id = self.fixture.pid("grand.pid") catch |err| switch (err) {
                error.FileNotFound, error.InvalidCharacter => return false,
                else => {
                    self.fault = err;
                    return true;
                },
            };
            self.handle = Win.OpenProcess(0x00100000, .FALSE, id) orelse {
                self.fault = std.os.windows.unexpectedError(std.os.windows.GetLastError());
                return true;
            };
        }
        return @divTrunc(now(), std.time.ns_per_ms) >= self.at;
    }
};

test "P23-TREE Windows retained descendant handle does not prevent job shutdown" {
    if (!windows) return error.SkipZigTest;
    var fixture = try Fixture.init("silent");
    defer fixture.deinit();
    var held: HeldDescendant = .{ .fixture = &fixture, .at = @as(i64, @intCast(@divTrunc(now(), std.time.ns_per_ms))) + @as(i64, @intCast(deadline())) };
    defer if (held.handle) |handle| std.os.windows.CloseHandle(handle);
    try interrupted(.{ .argv = fixture.argv, .tree = true, .cancel = &held.cancel_src, .timeout_ms = deadline() + 5000 }, error.Aborted);
    if (held.fault) |err| return err;
    const handle = held.handle orelse return error.ExpectedDescendantHandle;
    // Job termination is asynchronous: the grandchild can still be exiting when
    // the job was shut down, so a zero-millisecond probe races the exit. Wait a
    // bounded time and still require the process object to be signalled.
    try std.testing.expectEqual(@as(u32, 0), Win.WaitForSingleObject(handle, 5000));
    try fixture.stopped();
}

fn chatty(exit_code: u8) []const []const u8 {
    return if (windows)
        (if (exit_code == 0) &.{ "powershell.exe", "-NoProfile", "-NonInteractive", "-Command", "[Console]::Out.Write('01234567890123456789'); [Console]::Error.Write('98765432109876543210'); exit 0" } else &.{ "powershell.exe", "-NoProfile", "-NonInteractive", "-Command", "[Console]::Out.Write('01234567890123456789'); [Console]::Error.Write('98765432109876543210'); exit 7" })
    else
        (if (exit_code == 0) &.{ "/bin/sh", "-c", "printf 01234567890123456789; printf 98765432109876543210 >&2; exit 0" } else &.{ "/bin/sh", "-c", "printf 01234567890123456789; printf 98765432109876543210 >&2; exit 7" });
}

fn emptyOutput(result: proc.RunResult, expected_code: i32) !void {
    const code = result.code orelse return error.ExpectedNormalExit;
    const summary: []const u8 = try std.fmt.allocPrint(std.testing.allocator, "exit={d};stdout={d};stderr={d}", .{ code, result.stdout.len, result.stderr.len });
    defer std.testing.allocator.free(summary);
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    if (expected_code == 0) {
        try oh.snap(@src(),
            \\[]const u8
            \\  "exit=0;stdout=0;stderr=0"
        ).expectEqual(summary);
    } else {
        try oh.snap(@src(),
            \\[]const u8
            \\  "exit=7;stdout=0;stderr=0"
        ).expectEqual(summary);
    }
}

test "P23-DISCARD chatty tree request bypasses both capture caps" {
    const result = try proc.std_runner.request(std.testing.allocator, .{ .argv = chatty(0), .tree = true, .discard_output = true, .stdout_limit = 1, .stderr_limit = 1, .timeout_ms = 5000 });
    defer result.deinit(std.testing.allocator);
    try emptyOutput(result, 0);
}

test "P23-DISCARD chatty direct request bypasses both capture caps" {
    const result = try proc.std_runner.request(std.testing.allocator, .{ .argv = chatty(0), .discard_output = true, .stdout_limit = 1, .stderr_limit = 1, .timeout_ms = 5000 });
    defer result.deinit(std.testing.allocator);
    try emptyOutput(result, 0);
}

test "P23-DISCARD default capture still rejects chatty output" {
    const outcome = proc.std_runner.request(std.testing.allocator, .{ .argv = chatty(0), .stdout_limit = 1, .stderr_limit = 1, .timeout_ms = 5000 });
    defer if (outcome) |result| result.deinit(std.testing.allocator) else |_| {};
    try std.testing.expectError(error.OutputTooLarge, outcome);
}

test "P23-DISCARD quiet tree deadline stops descendants without pipes" {
    var fixture = try Fixture.init("silent");
    defer fixture.deinit();
    try interrupted(.{ .argv = fixture.argv, .tree = true, .discard_output = true, .timeout_ms = deadline() }, error.TimedOut);
    try fixture.stopped();
}

test "P23-DISCARD quiet tree abort stops descendants without pipes" {
    var fixture = try Fixture.init("silent");
    defer fixture.deinit();
    var later: Later = .{ .at = @as(i64, @intCast(@divTrunc(now(), std.time.ns_per_ms))) + @as(i64, @intCast(deadline())) };
    try interrupted(.{ .argv = fixture.argv, .tree = true, .discard_output = true, .cancel = &later.cancel_src }, error.Aborted);
    try fixture.stopped();
}

test "P23-DISCARD direct deadline and abort preserve scope and reap leader" {
    for ([_]bool{ false, true }) |abort| {
        var fixture = try Fixture.init("silent");
        defer fixture.deinit();
        var later: Later = .{ .at = @as(i64, @intCast(@divTrunc(now(), std.time.ns_per_ms))) + @as(i64, @intCast(deadline())) };
        try interrupted(.{ .argv = fixture.argv, .discard_output = true, .timeout_ms = if (abort) null else deadline(), .cancel = if (abort) &later.cancel_src else null }, if (abort) error.Aborted else error.TimedOut);
        try std.testing.expect(!try live(try fixture.pid("leader.pid")));
        try std.testing.expect(try live(try fixture.pid("child.pid")));
        try std.testing.expect(try live(try fixture.pid("grand.pid")));
        if (builtin.os.tag == .linux) {
            var buffer: [64]u8 = undefined;
            const path = try std.fmt.bufPrint(&buffer, "/proc/{d}/stat", .{try fixture.pid("leader.pid")});
            try std.testing.expectError(error.FileNotFound, iog.statFile(iog.cwd(), path));
        }
    }
}

test "P23-DISCARD nonzero exit still returns code with empty output" {
    const result = try proc.std_runner.request(std.testing.allocator, .{ .argv = chatty(7), .tree = true, .discard_output = true, .stdout_limit = 1, .stderr_limit = 1, .timeout_ms = 5000 });
    defer result.deinit(std.testing.allocator);
    try emptyOutput(result, 7);
}

test "P23-DISCARD missing executable preserves OS error" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(root);
    const missing = try std.fs.path.join(std.testing.allocator, &.{ root, "missing-discard-executable" });
    defer std.testing.allocator.free(missing);
    try std.testing.expectError(error.FileNotFound, proc.std_runner.request(std.testing.allocator, .{ .argv = &.{missing}, .tree = true, .discard_output = true, .timeout_ms = 5000 }));
}
