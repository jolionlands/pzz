//! Pi-profile shell process contract, shared by shell backends.
const std = @import("std");
const builtin = @import("builtin");
const proc = @import("providers/proc_transport.zig");

/// Pi's shell environment (utils/shell.js:115-126 getShellEnv, cli/setup.js:5-6): the parent environment as it is, the
/// managed bin dir first on PATH unless an exact entry is already there, and the two markers. Nothing is scrubbed:
/// a Pi profile run passes `process.env` on (core/tools/bash.js:53), and there is no mode that does otherwise.
pub fn prepareEnv(alloc: std.mem.Allocator, env: *std.process.Environ.Map, bin_dir: ?[]const u8) !void {
    if (bin_dir) |bin| {
        var path_key: []const u8 = "PATH";
        var it = env.iterator();
        while (it.next()) |entry| {
            if (std.ascii.eqlIgnoreCase(entry.key_ptr.*, "path")) {
                path_key = entry.key_ptr.*;
                break;
            }
        }
        const current = env.get(path_key) orelse "";
        const sep: u8 = if (builtin.os.tag == .windows) ';' else ':';
        var entries = std.mem.splitScalar(u8, current, sep);
        var present = false;
        while (entries.next()) |entry| {
            if (std.mem.eql(u8, entry, bin)) { present = true; break; }
        }
        if (!present) {
            const updated = if (current.len == 0) try alloc.dupe(u8, bin) else try std.fmt.allocPrint(alloc, "{s}{c}{s}", .{ bin, sep, current });
            defer alloc.free(updated);
            try env.put(path_key, updated);
        }
    }
    try env.put("AI_AGENT", "pi");
    try env.put("PI_CODING_AGENT", "true");
}

pub fn scanProtected(pi: bool, explicit_policy: bool) bool {
    return !pi or explicit_policy;
}

pub fn resolveBash(alloc: std.mem.Allocator, probe: proc.CommandProbe) !?[]u8 {
    for ([_][]const u8{ "ProgramFiles", "ProgramFiles(x86)" }) |key| {
        const root = (try proc.envValue(alloc, probe, key)) orelse continue;
        defer alloc.free(root);
        if (root.len == 0) continue;
        const candidate = try std.fs.path.join(alloc, &.{ root, "Git", "bin", "bash.exe" });
        if (proc.pathExists(probe, candidate)) return candidate;
        alloc.free(candidate);
    }
    // `where bash.exe` includes cwd, then PATH (Pi does not exclude the WSL launcher).
    if (proc.pathExists(probe, "bash.exe")) {
        const iog = @import("iog");
        const cwd = try iog.realpathAlloc(alloc, iog.cwd(), ".");
        defer alloc.free(cwd);
        return try std.fs.path.join(alloc, &.{ cwd, "bash.exe" });
    }
    const path = (try proc.envValue(alloc, probe, "PATH")) orelse return null;
    defer alloc.free(path);
    var entries = std.mem.splitScalar(u8, path, ';');
    while (entries.next()) |raw| {
        const dir = std.mem.trim(u8, raw, "\"");
        if (dir.len == 0) continue;
        const candidate = try std.fs.path.join(alloc, &.{ dir, "bash.exe" });
        if (proc.pathExists(probe, candidate)) return candidate;
        alloc.free(candidate);
    }
    return null;
}

/// Legacy WSL launcher reads the command from stdin (Pi utils/shell.js:8-13).
pub fn commandStdin(path: []const u8) bool {
    if (path.len < 3 or !std.ascii.isAlphabetic(path[0]) or path[1] != ':') return false;
    const suffixes = [_][]const u8{ "\\windows\\system32\\bash.exe", "\\windows\\sysnative\\bash.exe" };
    for (suffixes) |suffix| {
        if (path.len != suffix.len + 2) continue;
        for (path[2..], suffix) |a, b| {
            if (std.ascii.toLower(if (a == '/') @as(u8, '\\') else a) != b) break;
        } else return true;
    }
    return false;
}

test "c05b legacy WSL shell uses stdin and ordinary Git Bash uses command argv" {
    for ([_][]const u8{ "C:\\Windows\\System32\\bash.exe", "c:/WINDOWS/Sysnative/bash.exe" }) |path| try std.testing.expect(commandStdin(path));
    for ([_][]const u8{ "C:\\Git\\bin\\bash.exe", "C:\\Windows\\System32\\other.exe", "relative/bash.exe" }) |path| try std.testing.expect(!commandStdin(path));
}

/// Windows exposes every DWORD bit; missing status is represented separately.
pub fn windowsFinal(code: ?u32) @import("tools.zig").Result.Final {
    const known = code orelse return .{ .failed = .{ .kind = .exec, .msg = "bash terminated" } };
    if (known == 0) return .{ .ok = .{ .code = 0 } };
    return .{ .failed = .{ .code = @as(i32, @bitCast(known)), .kind = .exec, .msg = "bash exited non-zero" } };
}

pub fn exitStatus(buf: []u8, code: i32, windows: bool) ![]const u8 {
    const shown: u32 = if (windows) @bitCast(code) else @intCast(@max(code, 0));
    return std.fmt.bufPrint(buf, "Command exited with code {d}", .{shown});
}

const Final = @import("tools.zig").Result.Final;

/// `createLocalShellOperations` (Pi 1.4.0 `dist/core/tools/bash.js:105-113`) as a pz wait status:
/// `exitCode ?? (signalCode ? 128 + osConstants.signals[signalCode] : 1)`. A signal-killed shell has no
/// exit code, so Pi reports `128 + signal` and a command it killed (SIGTERM 143, SIGKILL 137) is a
/// non-zero — that is, error — result rather than a successful one. A status the system could not give
/// is `1`.
pub fn localFinal(status: ?u32) Final {
    const raw = status orelse return .{ .failed = .{ .code = 1, .kind = .exec, .msg = "bash terminated" } };
    // Pi's Windows backend has no signal state: the wait status is the exit code itself.
    if (builtin.os.tag == .windows) return windowsFinal(raw);
    return posixFinal(raw);
}

/// The POSIX wait status (`std.posix.W`) as Pi's exit code. Only reachable off Windows, where
/// `std.posix.W` exists.
fn posixFinal(raw: u32) Final {
    if (std.posix.W.IFEXITED(raw)) {
        const code = std.posix.W.EXITSTATUS(raw);
        if (code == 0) return .{ .ok = .{ .code = 0 } };
        return .{ .failed = .{ .code = @as(i32, code), .kind = .exec, .msg = "bash exited non-zero" } };
    }
    if (std.posix.W.IFSIGNALED(raw)) {
        const signal: i32 = @intCast(@intFromEnum(std.posix.W.TERMSIG(raw)));
        return .{ .failed = .{ .code = 128 + signal, .kind = .exec, .msg = "bash terminated by signal" } };
    }
    // A stopped or otherwise unclassifiable status: Pi's backend has no name for it, so it ends at the
    // same `: 1` fallback an exit code and a signal leave open.
    return .{ .failed = .{ .code = 1, .kind = .exec, .msg = "bash terminated" } };
}

/// Pi's `wall_time_seconds` (1.4.0 `bash.js:287`): `Math.round((performance.now() - startedAt) / 100) / 10`
/// — the elapsed time in tenths of a second, ties rounded up.
pub fn wallTenths(elapsed_ns: u64) u64 {
    return (elapsed_ns +| 50 * std.time.ns_per_ms) / (100 * std.time.ns_per_ms);
}

/// What Pi 1.4.0's shell tool makes of one run (1.4.0 `bash.js:262-300`): a *returned* result carrying
/// the exit code (`isError` when it is non-zero), or a thrown error for the three cases that have no
/// result — the model then sees pi-agent-core's error result with the same text.
pub const Outcome = union(enum) {
    /// A returned result (`:296-300`); `isError` for anything but 0.
    exited: i32,
    /// `throw new Error(appendStatus(outputText, "Command terminated without an exit code"))` (`:288-290`).
    /// The built-in local backend always supplies a code (`:110-113`), so only an operation that reports
    /// `exitCode: null` reaches this: in pz, an injected `Runner` (Pi's custom `operations`).
    no_exit_code,
    /// `throw new Error(appendStatus(text, `Command timed out after ${timeoutSecs} seconds`))` (`:279-282`).
    timed_out,
    /// `throw new Error(appendStatus(text, "Command aborted"))` (`:275-277`).
    aborted,
};

/// `custom_operations` is true when the run came from an injected operation rather than pz's local shell:
/// only then can a final carry no exit code at all.
pub fn outcomeOf(final: Final, custom_operations: bool) Outcome {
    return switch (final) {
        .ok => |ok| .{ .exited = ok.code },
        .failed => |failed| if (failed.code) |code| .{ .exited = code } else if (custom_operations) .no_exit_code else .{ .exited = 1 },
        .timed_out => .timed_out,
        .cancelled => .aborted,
    };
}

test "c05b-r2 DWORD missing zero high-bit and full-bit statuses render without a sentinel" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    // Pi 1.4.0 bash.js:110-113: an unavailable status is `1`, not a success (`null` used to pass).
    for ([_]?u32{ null, 0, 259, 0x8000_0000, 0xffff_ffff }) |raw| {
        const final = localFinal(raw);
        if (final == .ok) try out.writer.writeAll("ok|") else {
            try std.testing.expect(final == .failed);
            const code = final.failed.code orelse return error.TestLostNumericStatus;
            if (raw) |known| try std.testing.expectEqual(known, @as(u32, @bitCast(code))) else try std.testing.expectEqual(@as(i32, 1), code);
            var buf: [128]u8 = undefined;
            try out.writer.print("{s}|", .{try exitStatus(&buf, code, true)});
        }
    }
    const report = try std.testing.allocator.dupe(u8, out.written());
    defer std.testing.allocator.free(report);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "Command exited with code 1|ok|Command exited with code 259|Command exited with code 2147483648|Command exited with code 4294967295|"
    ).expectEqual(report);
}

/// Resolve the still-live abort/deadline after observing child exit as well as
/// while draining inherited pipes (Pi core/tools/bash.js:79-109).
pub fn waitFinal(child_final: ?@import("tools.zig").Result.Final, canceled: bool, elapsed_ns: u64, timeout_ms: u32) ?@import("tools.zig").Result.Final {
    if (canceled) return .{ .cancelled = .{ .reason = .user } };
    if (child_final) |final| switch (final) {
        .cancelled, .timed_out => return final,
        else => {},
    };
    if (timeout_ms != 0 and elapsed_ns >= @as(u64, timeout_ms) * std.time.ns_per_ms)
        return .{ .timed_out = .{ .limit_ms = timeout_ms } };
    return child_final;
}

test "c05b-r2 process wait observes abort after exit and timeout during drain" {
    const ms = std.time.ns_per_ms;
    const exited: Final = .{ .ok = .{ .code = 0 } };
    try std.testing.expect(waitFinal(null, true, 0, 0).? == .cancelled);
    try std.testing.expect(waitFinal(exited, true, 50 * ms, 100).? == .cancelled);
    try std.testing.expect(waitFinal(exited, false, 100 * ms, 100).? == .timed_out);
    try std.testing.expect(waitFinal(exited, false, 99 * ms, 100).? == .ok);
    try std.testing.expect(waitFinal(exited, false, 1000 * ms, 0).? == .ok);
    const stopped: Final = .{ .cancelled = .{ .reason = .user } };
    try std.testing.expect(waitFinal(stopped, false, 1000 * ms, 100).? == .cancelled);
    try std.testing.expect(waitFinal(.{ .timed_out = .{ .limit_ms = 100 } }, true, 1000 * ms, 100).? == .cancelled);
}

/// Pi utils/shell.js:202-213: if the process group is absent, signal the owned PID.
pub fn signalTree(io: anytype, pid: anytype, sig: anytype) !void {
    io.signal(-pid, sig) catch {
        // Any group failure is not evidence that the still-owned child exited.
        // Pi attempts the PID on every group error; a PID error is propagated.
        try io.signal(pid, sig);
    };
}

test "c05b-r2 process absent group falls back to the owned PID" {
    const Script = struct {
        targets: [2]i32 = @splat(0),
        count: usize = 0,
        fn signal(s: *@This(), pid: i32, _: u8) error{ProcessNotFound}!void {
            s.targets[s.count] = pid;
            s.count += 1;
            if (pid < 0) return error.ProcessNotFound;
        }
    };
    var script: Script = .{};
    try signalTree(&script, @as(i32, 17), @as(u8, 9));
    try std.testing.expectEqual(@as(usize, 2), script.count);
    try (@import("ohsnap"){}).snap(@src(),
        \\[2]i32
        \\  [0]: i32 = -17
        \\  [1]: i32 = 17
    ).expectEqual(script.targets);
}

test "c05b-r2 process any failed group signal attempts PID and propagates PID failure" {
    const Script = struct {
        reject_pid: bool = false,
        calls: usize = 0,
        fn signal(s: *@This(), pid: i32, _: u8) error{ GroupDenied, PidDenied }!void {
            s.calls += 1;
            if (pid < 0) return error.GroupDenied;
            if (s.reject_pid) return error.PidDenied;
        }
    };
    var io: Script = .{};
    try signalTree(&io, @as(i32, 17), @as(u8, 9));
    try std.testing.expectEqual(@as(usize, 2), io.calls);
    io = .{ .reject_pid = true };
    try std.testing.expectError(error.PidDenied, signalTree(&io, @as(i32, 17), @as(u8, 9)));
    try std.testing.expectEqual(@as(usize, 2), io.calls);
}

/// What one bounded wait for the shell saw: it is gone (with its exit code, null when the system could not
/// give one), or the wait ran out.
pub const Wait = union(enum) { timeout, exited: ?u32 };

/// Reaps a shell that was just killed, with every wait bounded.
///
/// Pi starts `taskkill /F /T` (Windows) without waiting for it and without a PID fallback
/// (utils/shell.js:188-195); on other systems it signals the group and, when that throws, the PID
/// (utils/shell.js:202-213). Pi's event loop is never blocked by this. pz's tool thread is, and a kill that is
/// blocked (security software refusing taskkill), failed or is slow must not hold it for ever. So: wait up to
/// `wait_ms` for the shell to be gone; when it is not, kill the PID pz owns and wait `wait_ms` more; a shell
/// that is still there then is `error.ChildNotReaped`, a named error for the caller.
///
/// `io` supplies `waitFor(ms) !Wait` and `killOwned() !void` (a kill of an already gone shell is not an error).
pub fn reapWithin(io: anytype, wait_ms: u32) !?u32 {
    switch (try io.waitFor(wait_ms)) {
        .exited => |code| return code,
        .timeout => {},
    }
    try io.killOwned();
    switch (try io.waitFor(wait_ms)) {
        .exited => |code| return code,
        .timeout => return error.ChildNotReaped,
    }
}

test "c05b-r5 process reap is bounded: wait, kill the owned PID, wait again, then a named error" {
    // Review 2 Q4: reapChild waited INFINITE after a fire-and-forget taskkill.
    const Script = struct {
        /// The shell is gone at this wait (1-based); 0 never.
        gone_at_wait: usize,
        /// The kill is what removes it: the shell stays until killOwned ran.
        needs_kill: bool = false,
        fail_wait: bool = false,
        fail_kill: bool = false,
        waits: usize = 0,
        kills: usize = 0,
        longest_ms: u32 = 0,
        fn waitFor(s: *@This(), ms: u32) !Wait {
            s.waits += 1;
            s.longest_ms = @max(s.longest_ms, ms);
            if (s.fail_wait) return error.WaitFailed;
            const gone = s.gone_at_wait != 0 and s.waits >= s.gone_at_wait and (!s.needs_kill or s.kills != 0);
            return if (gone) .{ .exited = 1 } else .timeout;
        }
        fn killOwned(s: *@This()) !void {
            s.kills += 1;
            if (s.fail_kill) return error.TerminateFailed;
        }
    };
    const rows = [_]struct { name: []const u8, script: Script }{
        .{ .name = "gone within the first wait", .script = .{ .gone_at_wait = 1 } },
        .{ .name = "gone only once killed", .script = .{ .gone_at_wait = 2, .needs_kill = true } },
        .{ .name = "never gone", .script = .{ .gone_at_wait = 0 } },
        .{ .name = "wait fails", .script = .{ .gone_at_wait = 1, .fail_wait = true } },
        .{ .name = "kill fails", .script = .{ .gone_at_wait = 0, .fail_kill = true } },
    };
    var report: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer report.deinit();
    for (rows) |row| {
        var script = row.script;
        try report.writer.print("{s}: ", .{row.name});
        if (reapWithin(&script, 250)) |code| {
            if (code) |value| try report.writer.print("exit {d}", .{value}) else try report.writer.writeAll("no code");
        } else |err| try report.writer.writeAll(@errorName(err));
        try report.writer.print("; waits={d} kills={d} longest={d}ms\n", .{ script.waits, script.kills, script.longest_ms });
    }
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "gone within the first wait: exit 1; waits=1 kills=0 longest=250ms
        \\gone only once killed: exit 1; waits=2 kills=1 longest=250ms
        \\never gone: ChildNotReaped; waits=2 kills=1 longest=250ms
        \\wait fails: WaitFailed; waits=1 kills=0 longest=250ms
        \\kill fails: TerminateFailed; waits=1 kills=1 longest=250ms
        \\"
    ).expectEqual(report.written());
}

pub const ExitGrace = struct {
    idle_ns: ?u64 = null,
    pub fn exited(self: *ExitGrace, now: u64) void { self.idle_ns = now; }
    pub fn activity(self: *ExitGrace, now: u64, bytes: usize) void {
        if (bytes != 0 and self.idle_ns != null) self.idle_ns = now;
    }
    pub fn done(self: ExitGrace, now: u64, pipes_open: bool) bool {
        const idle = self.idle_ns orelse return false;
        return !pipes_open or now -| idle >= 100 * std.time.ns_per_ms;
    }
};

test "c05b Pi shell environment preserves secrets and prepends managed bin with markers" {
    // Pi utils/shell.js:115-126, cli/setup.js:5-6. Case-insensitive PATH key, exact entry match.
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("Path", "one;two");
    try env.put("OPENAI_API_KEY", "synthetic-secret");
    try env.put("AI_AGENT", "other");
    try prepareEnv(std.testing.allocator, &env, "profile-bin");
    try std.testing.expectEqualStrings("synthetic-secret", env.get("OPENAI_API_KEY").?);
    try std.testing.expectEqualStrings(if (builtin.os.tag == .windows) "profile-bin;one;two" else "profile-bin:one;two", env.get("Path").?);
    try std.testing.expectEqualStrings("pi", env.get("AI_AGENT") orelse "absent");
    try std.testing.expectEqualStrings("true", env.get("PI_CODING_AGENT") orelse "absent");
    // Already present anywhere means Pi leaves PATH byte-for-byte unchanged, not moved to the front.
    try prepareEnv(std.testing.allocator, &env, "profile-bin");
    try std.testing.expectEqualStrings(if (builtin.os.tag == .windows) "profile-bin;one;two" else "profile-bin:one;two", env.get("Path").?);
}

test "c05b scanner is native always and Pi explicit-policy only" {
    try std.testing.expect(scanProtected(false, false));
    try std.testing.expect(scanProtected(false, true));
    try std.testing.expect(!scanProtected(true, false));
    try std.testing.expect(scanProtected(true, true));
}

test "c05b Windows Pi Git bin precedes PATH usr bin; native order stays separate" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    // Pi utils/shell.js:66-92: ProgramFiles, ProgramFiles(x86), then PATH, no PowerShell fallback.
    const pairs = [_]proc.EnvPair{
        .{ .key = "ProgramFiles", .val = "C:\\fixture\\pf" },
        .{ .key = "ProgramFiles(x86)", .val = "C:\\fixture\\pf86" },
        .{ .key = "PATH", .val = "C:\\fixture\\pf\\Git\\usr\\bin" },
    };
    const files = [_][]const u8{
        "C:\\fixture\\pf\\Git\\bin\\bash.exe",
        "C:\\fixture\\pf86\\Git\\bin\\bash.exe",
        "C:\\fixture\\pf\\Git\\usr\\bin\\bash.exe",
    };
    for (0..files.len) |start| {
        const path = (try resolveBash(std.testing.allocator, .{ .env = &pairs, .files = files[start..] })) orelse return error.TestUnexpectedResult;
        defer std.testing.allocator.free(path);
        try std.testing.expectEqualStrings(files[start], path);
    }
    try std.testing.expect((try resolveBash(std.testing.allocator, .{ .env = &pairs, .files = &.{} })) == null);
}

test "c05b Pi exit grace rearms on chunks not readiness and ends on both EOFs" {
    // Pi utils/child-process.js:3,60-81,95-103: idle timer begins at exit, every data chunk rearms it.
    const ms = std.time.ns_per_ms;
    var grace: ExitGrace = .{};
    try std.testing.expect(!grace.done(500 * ms, false));
    grace.exited(100 * ms);
    grace.activity(150 * ms, 4);
    grace.activity(249 * ms, 0);
    try std.testing.expect(grace.done(250 * ms, true));
    grace.exited(0);
    for (1..7) |i| {
        grace.activity(i * 50 * ms, 2);
        try std.testing.expect(!grace.done((i * 50 + 99) * ms, true));
    }
    try std.testing.expect(grace.done(400 * ms, true));
    grace.exited(0);
    try std.testing.expect(grace.done(1, false));
}
