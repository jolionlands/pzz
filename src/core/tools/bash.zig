//! Bash tool: shell command execution with sandbox and policy.
const builtin = @import("builtin");
const std = @import("std");
const win_env = @import("win_env.zig");
const build_options = @import("build_options");
const iog = @import("iog");
const policy = @import("../policy.zig");
const proc_transport = @import("../providers/proc_transport.zig");
const plan_launch = @import("plan_launch.zig");
const sandbox = @import("../sandbox.zig");
const shell = @import("../shell.zig");
const tools = @import("../tools.zig");

const shared = @import("shared.zig");
const pi_exec = @import("pi_exec.zig");
const pi_args = @import("pi_args.zig");
const pi_shell = @import("../pi_shell.zig");
const pi_powershell = @import("pi_powershell.zig");
const pi_proc = @import("pi_proc.zig");
const jstext = @import("../jstext.zig");
const tool_snap = @import("../testutil/tool_snap.zig");
const noop = @import("../testutil/noop_sink.zig");
const event_loop = @import("../event_loop.zig");
const win_poll = @import("../win_poll.zig");
const EventLoop = event_loop.EventLoop;
const win = std.os.windows;
// 0.17 std.os.windows dropped these kernel32 externs; declared locally.
extern "kernel32" fn WaitForSingleObject(hHandle: win.HANDLE, dwMilliseconds: win.DWORD) callconv(.winapi) win.DWORD;
extern "kernel32" fn GetExitCodeProcess(hProcess: win.HANDLE, lpExitCode: *win.DWORD) callconv(.winapi) c_int;
extern "kernel32" fn TerminateProcess(hProcess: win.HANDLE, uExitCode: win.UINT) callconv(.winapi) c_int;
// Windows process plumbing for the bash tool (see spawnWindowsGroup). Declared
// locally: std.os.windows does not expose these in 0.17.
const CREATE_NEW_PROCESS_GROUP: win.DWORD = 0x0000_0200;
const CREATE_UNICODE_ENVIRONMENT: win.DWORD = 0x0000_0400;
const CREATE_NO_WINDOW: win.DWORD = 0x0800_0000;
const STARTF_USESTDHANDLES: win.DWORD = 0x0000_0100;
const HANDLE_FLAG_INHERIT: win.DWORD = 0x0000_0001;
const CTRL_BREAK_EVENT: win.DWORD = 1;
const GENERIC_READ: win.DWORD = 0x8000_0000;
const FILE_SHARE_RW: win.DWORD = 0x0000_0003;
const OPEN_EXISTING: win.DWORD = 3;
const FILE_ATTRIBUTE_NORMAL: win.DWORD = 0x0000_0080;
const INVALID_HANDLE_BITS: usize = std.math.maxInt(usize);
const WinSecurityAttributes = extern struct {
    nLength: win.DWORD,
    lpSecurityDescriptor: ?*anyopaque,
    bInheritHandle: c_int,
};
const WinProcessInfo = extern struct {
    hProcess: win.HANDLE,
    hThread: win.HANDLE,
    dwProcessId: win.DWORD,
    dwThreadId: win.DWORD,
};
extern "kernel32" fn CreatePipe(hReadPipe: *win.HANDLE, hWritePipe: *win.HANDLE, lpPipeAttributes: *WinSecurityAttributes, nSize: win.DWORD) callconv(.winapi) c_int;
extern "kernel32" fn WriteFile(handle: win.HANDLE, data: [*]const u8, len: u32, written: *u32, overlapped: ?*anyopaque) callconv(.winapi) c_int;
extern "kernel32" fn SetHandleInformation(hObject: win.HANDLE, dwMask: win.DWORD, dwFlags: win.DWORD) callconv(.winapi) c_int;
extern "kernel32" fn CreateFileW(lpFileName: [*:0]const u16, dwDesiredAccess: win.DWORD, dwShareMode: win.DWORD, lpSecurityAttributes: ?*WinSecurityAttributes, dwCreationDisposition: win.DWORD, dwFlagsAndAttributes: win.DWORD, hTemplateFile: ?win.HANDLE) callconv(.winapi) ?win.HANDLE;
extern "kernel32" fn CreateProcessW(lpApplicationName: ?[*:0]const u16, lpCommandLine: [*:0]u16, lpProcessAttributes: ?*anyopaque, lpThreadAttributes: ?*anyopaque, bInheritHandles: c_int, dwCreationFlags: win.DWORD, lpEnvironment: ?*anyopaque, lpCurrentDirectory: ?[*:0]const u16, lpStartupInfo: *win.STARTUPINFOW, lpProcessInformation: *WinProcessInfo) callconv(.winapi) c_int;
extern "kernel32" fn GetProcessId(hProcess: win.HANDLE) callconv(.winapi) win.DWORD;
extern "kernel32" fn GenerateConsoleCtrlEvent(dwCtrlEvent: win.DWORD, dwProcessGroupId: win.DWORD) callconv(.winapi) c_int;
extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
const WAIT_TIMEOUT: win.DWORD = 0x00000102;
const WAIT_OBJECT_0: win.DWORD = 0;

pub const Err = error{
    KindMismatch,
    InvalidArgs,
    NotFound,
    Denied,
    TooLarge,
    Io,
    OutOfMemory,
    BridgeFailed,
    BridgeStopTimedOut,
    BridgeWaitFailed,
    BridgeReadWaitFailed,
    BridgeCompletionFailed,
    BridgeCancelIoFailed,
    BridgeCancelSyncFailed,
    BridgeReadUnsettled,
    BridgeCapacityExhausted,
    WakeNonblockingFailed,
};

fn mapRunErr(err: anyerror) Err {
    return switch (err) {
        error.BridgeFailed,
        error.BridgeStopTimedOut,
        error.BridgeWaitFailed,
        error.BridgeReadWaitFailed,
        error.BridgeCompletionFailed,
        error.BridgeCancelIoFailed,
        error.BridgeCancelSyncFailed,
        error.BridgeReadUnsettled,
        error.BridgeCapacityExhausted,
        error.WakeNonblockingFailed,
        => |cause| cause,
        else => shared.mapFsErr(err),
    };
}

// Build the bytes consumed by the final Windows UTF-16 conversion. Native
// retains the preceding serializer exactly. Pi retains the prepared Map and
// its precedence, orders original keys by JS UTF-16 units, then encodes each
// entry independently. Encoding-created duplicate names remain separate.
pub fn environmentBlock(alloc: std.mem.Allocator, env: *const std.process.Environ.Map, pi: bool) Err![]u8 {
    var block: std.ArrayList(u8) = .empty;
    errdefer block.deinit(alloc);
    if (!pi) {
        var it = env.iterator();
        while (it.next()) |entry| {
            try block.appendSlice(alloc, entry.key_ptr.*);
            try block.append(alloc, '=');
            try block.appendSlice(alloc, entry.value_ptr.*);
            try block.append(alloc, 0);
        }
    } else {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const a = arena.allocator();
        const entries = try a.alloc(EnvEntry, env.count());
        var it = env.iterator();
        var used: usize = 0;
        while (it.next()) |entry| {
            const raw = entry.key_ptr.*;
            if (!std.unicode.wtf8ValidateSlice(raw) or std.mem.indexOfScalar(u8, raw, 0) != null or std.mem.indexOfScalar(u8, entry.value_ptr.*, 0) != null) return error.InvalidArgs;
            entries[used] = .{ .raw = raw, .value = entry.value_ptr.* };
            used += 1;
        }
        // The existing Windows Map has already selected case-equivalent keys;
        // do not rebuild it or alter those selected values here.
        std.mem.sort(EnvEntry, entries, {}, EnvEntry.rawLess);
        for (entries) |*entry| {
            entry.key = try pi_exec.hostText(a, entry.raw);
            entry.value = try pi_exec.hostText(a, entry.value);
            const name = entry.key[0 .. std.mem.indexOfScalar(u8, entry.key, '=') orelse entry.key.len];
            entry.wide = std.unicode.utf8ToUtf16LeAlloc(a, name) catch |err| switch (err) {
                error.InvalidUtf8 => return error.InvalidArgs,
                error.OutOfMemory => return error.OutOfMemory,
            };
            if (entry.wide.len > std.math.maxInt(c_int)) return error.TooLarge;
        }
        if (builtin.os.tag == .windows) {
            // libuv sorts converted names with CompareStringOrdinal. Stable
            // ties retain the original-key order and every duplicate entry.
            for (0..entries.len) |i| {
                var j = i;
                while (j > 0) : (j -= 1) {
                    const l = entries[j - 1].wide;
                    const r = entries[j].wide;
                    const cmp = CompareStringOrdinal(l.ptr, @intCast(l.len), r.ptr, @intCast(r.len), 1);
                    if (cmp == 0) return error.Io;
                    if (cmp != 3) break;
                    std.mem.swap(EnvEntry, &entries[j - 1], &entries[j]);
                }
            }
        }
        for (entries) |entry| {
            try block.appendSlice(alloc, entry.key);
            try block.append(alloc, '=');
            try block.appendSlice(alloc, entry.value);
            try block.append(alloc, 0);
        }
    }
    try block.append(alloc, 0);
    if (pi and env.count() == 0) try block.append(alloc, 0);
    return block.toOwnedSlice(alloc);
}

extern "kernel32" fn CompareStringOrdinal(a: [*]const u16, an: c_int, b: [*]const u16, bn: c_int, ignore_case: c_int) callconv(.winapi) c_int;

const UnitIterator = struct {
    iter: std.unicode.Wtf8Iterator,
    low: ?u16 = null,
    fn init(text: []const u8) UnitIterator {
        return .{ .iter = std.unicode.Wtf8View.initUnchecked(text).iterator() };
    }
    fn next(self: *UnitIterator) ?u16 {
        if (self.low) |unit| {
            self.low = null;
            return unit;
        }
        const cp = self.iter.nextCodepoint() orelse return null;
        if (cp <= 0xffff) return @intCast(cp);
        const scalar = cp - 0x10000;
        self.low = @intCast(0xdc00 + (scalar & 0x3ff));
        return @intCast(0xd800 + (scalar >> 10));
    }
};
const EnvEntry = struct {
    raw: []const u8,
    key: []const u8 = "",
    value: []const u8,
    wide: []const u16 = &.{},
    fn rawLess(_: void, l: EnvEntry, r: EnvEntry) bool {
        var a = UnitIterator.init(l.raw);
        var b = UnitIterator.init(r.raw);
        while (true) {
            const x = a.next();
            const y = b.next();
            if (x == null or y == null) return x == null and y != null;
            if (x.? != y.?) return x.? < y.?;
        }
    }
};

pub const Opts = struct {
    alloc: std.mem.Allocator,
    max_bytes: usize,
    now_ms: i64 = 0,
    runner: ?*Runner = null,
    /// Synchronous shell-selection probe; defaults to the existing real lookup.
    command_probe: proc_transport.CommandProbe = .{},
    read_only: bool = false,
    explicit_policy: bool = false,
    /// Monotonic time for Pi's `wall_time_seconds`; a test freezes it. Null reads the real clock.
    clock_ns: ?*const fn () u64 = null,
};

pub const read_only_description = "Plan bash reads files through trusted Windows PowerShell literal cmdlets. Examples: Get-Content -LiteralPath 'file.txt'; Get-ChildItem -LiteralPath '.'. Environment overrides, pipelines, scripts and native commands are denied.";

/// Output limit of Pi's `structuredContent.output`, which programmatic callers receive (1.4.0
/// `bash.js:24`): `STRUCTURED_OUTPUT_MAX_BYTES = 1024 * 1024`.
pub const structured_output_max_bytes: usize = 1024 * 1024;

pub fn validateReadOnly(alloc: std.mem.Allocator, args: tools.Call.BashArgs) Err!void {
    _ = alloc;
    try plan_launch.validate(args);
}

/// The argv, working directory and environment one shell run is launched with (`pub`: part of the
/// `Runner` contract, pz's analogue of Pi's `operations.exec` arguments).
pub const Launch = struct {
    argv: []const []const u8,
    cwd: ?[]const u8,
    env: *const std.process.Environ.Map,
    /// Borrowed exact shipping Windows environment block, valid only during Runner.exec.
    env_block: ?[]const u8 = null,
    cancel: ?*tools.CancelSrc,
    /// Pi's `timeout` in milliseconds; 0 arms no timer.
    timeout_ms: u32 = 0,
    /// Borrowed Pi command for legacy stdin transport, valid during Runner.exec.
    stdin: ?[]const u8 = null,
};

/// Pi's bash `timeout` is seconds and only a positive number arms a timer
/// (`if (timeout !== undefined && timeout > 0)`). A delay below one millisecond waits one,
/// as `setTimeout` does; a delay past `u32` is the longest this tool waits.
fn piTimeoutMs(seconds: ?f64) u32 {
    const value = seconds orelse return 0;
    if (!(value > 0)) return 0;
    const ms = value * 1000.0;
    if (ms >= @as(f64, @floatFromInt(std.math.maxInt(u32)))) return std.math.maxInt(u32);
    return @max(1, @as(u32, @intFromFloat(ms)));
}

fn monotonicNs() u64 {
    return @intCast(std.Io.Clock.now(.awake, iog.get()).nanoseconds);
}

/// The argv and the working directory the bash child is launched with. Both
/// are owned by the plan.
const LaunchPlan = struct {
    argv: [][]const u8,
    cwd: ?[]const u8,
    /// Borrowed native command, or owned Pi command in stdin_buf.
    stdin: ?[]const u8 = null,
    stdin_buf: ?[]const u8 = null,
    failure: ?[]const u8 = null,

    fn deinit(self: *LaunchPlan, alloc: std.mem.Allocator) void {
        for (self.argv) |arg| alloc.free(arg);
        alloc.free(self.argv);
        if (self.cwd) |path| alloc.free(path);
        if (self.stdin_buf) |text| alloc.free(text);
        if (self.failure) |text| alloc.free(text);
    }
};

/// Build the launch plan for the bash child.
///
/// macOS runs the command under sandbox-exec, so the plan comes from the
/// sandbox. Windows has no sandbox-exec: the command runs in the resolved
/// Windows shell (Git for Windows bash, or Windows PowerShell) and the
/// working directory is still confined to the workspace root. Every other
/// target keeps the sandbox's own answer.
fn prepareLaunch(
    alloc: std.mem.Allocator,
    env: *const std.process.Environ.Map,
    raw_cwd: ?[]const u8,
    cmd: []const u8,
) Err!LaunchPlan {
    if (builtin.os.tag == .windows) return prepareWindowsLaunch(alloc, raw_cwd, cmd);
    // Pi has no seatbelt on Linux; the macOS profile is pz's extra, not a parity requirement.
    // Other POSIX hosts therefore run the command unconfined, still confined to the workspace root.
    if (builtin.os.tag != .macos) return preparePosixLaunch(alloc, raw_cwd, cmd);
    return prepareSandboxLaunch(alloc, env, raw_cwd, cmd);
}

/// macOS: the sandbox-exec plan, copied so that the plan owns its strings.
fn prepareSandboxLaunch(
    alloc: std.mem.Allocator,
    env: *const std.process.Environ.Map,
    raw_cwd: ?[]const u8,
    cmd: []const u8,
) Err!LaunchPlan {
    var plan = try sandbox.prepareBash(alloc, env, raw_cwd, cmd);
    defer plan.deinit(alloc);

    const argv = try alloc.alloc([]const u8, plan.argv.len);
    var filled: usize = 0;
    errdefer {
        for (argv[0..filled]) |arg| alloc.free(arg);
        alloc.free(argv);
    }
    while (filled < argv.len) : (filled += 1) {
        argv[filled] = try alloc.dupe(u8, plan.argv[filled]);
    }
    var cwd: ?[]const u8 = null;
    errdefer if (cwd) |path| alloc.free(path);
    if (plan.cwd) |path| {
        cwd = try alloc.dupe(u8, path);
    }
    return .{ .argv = argv, .cwd = cwd };
}

/// Windows: there is no sandbox-exec, so the command runs in the resolved
/// POSIX (non-macOS): no sandbox-exec exists, so the command runs in bash while the working
/// directory is still resolved against the workspace root and may not leave it.
fn preparePosixLaunch(
    alloc: std.mem.Allocator,
    raw_cwd: ?[]const u8,
    cmd: []const u8,
) Err!LaunchPlan {
    const root = iog.realpathAlloc(alloc, iog.cwd(), ".") catch |err| return shared.mapFsErr(err);
    defer alloc.free(root);

    var cwd: ?[]const u8 = try alloc.dupe(u8, root);
    errdefer if (cwd) |path| alloc.free(path);
    if (raw_cwd) |path| {
        alloc.free(cwd.?);
        cwd = null;
        cwd = try resolveCwdUnder(alloc, root, path);
    }

    const argv = try alloc.alloc([]const u8, 5);
    var filled: usize = 0;
    errdefer {
        for (argv[0..filled]) |arg| alloc.free(arg);
        alloc.free(argv);
    }
    argv[filled] = try alloc.dupe(u8, "/bin/bash");
    filled += 1;
    argv[filled] = try alloc.dupe(u8, "--noprofile");
    filled += 1;
    argv[filled] = try alloc.dupe(u8, "--norc");
    filled += 1;
    argv[filled] = try alloc.dupe(u8, "-c");
    filled += 1;
    argv[filled] = try alloc.dupe(u8, cmd);
    filled += 1;
    return .{ .argv = argv, .cwd = cwd };
}

/// Windows shell. The shell is the one the provider transport already uses:
/// Git for Windows bash when there is one, Windows PowerShell otherwise. The
/// working directory is resolved against the workspace root and may not
/// leave it.
fn prepareWindowsLaunch(
    alloc: std.mem.Allocator,
    raw_cwd: ?[]const u8,
    cmd: []const u8,
) Err!LaunchPlan {
    const sh = (proc_transport.resolveShellWindows(alloc) catch |err| return mapShellErr(err)) orelse return error.Denied;
    defer alloc.free(sh.path);

    const root = iog.realpathAlloc(alloc, iog.cwd(), ".") catch |err| return shared.mapFsErr(err);
    defer alloc.free(root);

    var cwd: ?[]const u8 = try alloc.dupe(u8, root);
    errdefer if (cwd) |path| alloc.free(path);
    if (raw_cwd) |path| {
        alloc.free(cwd.?);
        cwd = null;
        cwd = try resolveCwdUnder(alloc, root, path);
    }

    const argv = try alloc.alloc([]const u8, 5);
    var filled: usize = 0;
    errdefer {
        for (argv[0..filled]) |arg| alloc.free(arg);
        alloc.free(argv);
    }
    argv[filled] = try alloc.dupe(u8, sh.path);
    filled += 1;
    if (sh.kind == .powershell) {
        argv[filled] = try alloc.dupe(u8, "-NoProfile");
        filled += 1;
        argv[filled] = try alloc.dupe(u8, "-NonInteractive");
        filled += 1;
        argv[filled] = try alloc.dupe(u8, "-Command");
        filled += 1;
    } else {
        argv[filled] = try alloc.dupe(u8, "--noprofile");
        filled += 1;
        argv[filled] = try alloc.dupe(u8, "--norc");
        filled += 1;
        argv[filled] = try alloc.dupe(u8, "-c");
        filled += 1;
    }
    argv[filled] = try alloc.dupe(u8, cmd);
    filled += 1;
    return .{ .argv = argv, .cwd = cwd };
}

/// Pi utils/shell.js:66-92, bash.js:51: Git bin before PATH, cwd passed verbatim.
fn preparePiLaunch(alloc: std.mem.Allocator, cwd: []const u8, cmd: ?[]const u8, probe: proc_transport.CommandProbe) Err!LaunchPlan {
    const selected = if (builtin.os.tag == .windows)
        (pi_shell.resolveBash(alloc, probe) catch |err| return mapShellErr(err)) orelse return error.NotFound
    else
        try alloc.dupe(u8, "/bin/bash");
    defer alloc.free(selected);
    const stdin = builtin.os.tag == .windows and pi_shell.commandStdin(selected);
    // Node encodes the chosen file only at process creation; selection and
    // legacy-stdin detection still consume the original JS path.
    const executable = try pi_exec.hostPath(alloc, selected);
    errdefer alloc.free(executable);
    const argv = try alloc.alloc([]const u8, if (stdin) 2 else 3);
    errdefer alloc.free(argv);
    argv[0] = executable;
    argv[1] = try alloc.dupe(u8, if (stdin) "-s" else "-c");
    errdefer alloc.free(argv[1]);
    // Node spawn coerces an undefined argv element to "undefined". In contrast,
    // child.stdin.end(undefined) closes without writing. Choose only here, after
    // the shared resolver has selected the command transport.
    if (!stdin) argv[2] = try pi_exec.hostText(alloc, cmd orelse "undefined");
    errdefer if (!stdin) alloc.free(argv[2]);
    const input = if (stdin) try pi_exec.hostText(alloc, cmd orelse "") else null;
    errdefer if (input) |text| alloc.free(text);
    const failure = if (!stdin and std.mem.indexOfScalar(u8, cmd orelse "", 0) != null) try pi_exec.nulError(alloc, "args[1]", cmd.?) else null;
    errdefer if (failure) |text| alloc.free(text);
    return .{ .argv = argv, .cwd = if (cwd.len == 0) null else try pi_exec.hostPath(alloc, cwd), .stdin = input, .stdin_buf = input, .failure = failure };
}

/// Pi's `powershell` (`powershell.js`, `shell.js:103-114`, `bash.js:38-56`): the shell, its fixed arguments and the
/// command text with the UTF-8 prefix come from `pi_powershell.plan`; a refusal becomes the launch failure.
/// The refusal of `powershell` under an explicit pz policy (CORE-05 #5; the scanner cannot read PowerShell).
pub const powershell_policy_text = "powershell is not available under an explicit pz policy: the protected-command scanner reads POSIX shell syntax only and cannot check PowerShell text. Use bash, or run without a policy file.";

fn preparePowerShellLaunch(alloc: std.mem.Allocator, cwd: []const u8, cmd: []const u8, path_env: ?[]const u8) Err!LaunchPlan {
    const planned = try pi_powershell.plan(alloc, .{ .command = cmd, .cwd = cwd, .path_env = path_env, .windows = builtin.os.tag == .windows });
    switch (planned) {
        .refused => |refusal| {
            // The refusal text is owned by the plan; hand it over as the failure.
            const argv = alloc.alloc([]const u8, 0) catch {
                alloc.free(refusal.text);
                return error.OutOfMemory;
            };
            return .{ .argv = argv, .cwd = null, .failure = refusal.text };
        },
        .run => |run| {
            const argv: [][]const u8 = @ptrCast(run.argv);
            errdefer {
                for (argv) |item| alloc.free(item);
                alloc.free(argv);
            }
            const failure = if (std.mem.indexOfScalar(u8, cmd, 0) != null) try pi_exec.nulError(alloc, "args[5]", argv[argv.len - 1]) else null;
            errdefer if (failure) |text| alloc.free(text);
            return .{ .argv = argv, .cwd = if (cwd.len == 0) null else try pi_exec.hostPath(alloc, cwd), .failure = failure };
        },
    }
}

fn prepareReadOnlyLaunch(alloc: std.mem.Allocator, env: *std.process.Environ.Map, raw_cwd: ?[]const u8, cmd: []const u8) Err!LaunchPlan {
    const root = iog.realpathAlloc(alloc, iog.cwd(), ".") catch |err| return shared.mapFsErr(err);
    defer alloc.free(root);
    const workspace = if (raw_cwd) |cwd| try resolveCwdUnder(alloc, root, cwd) else try alloc.dupe(u8, root);
    defer alloc.free(workspace);
    const prepared = plan_launch.prepare(alloc, env, workspace, cmd) catch |err| return mapShellErr(err);
    return .{ .argv = prepared.argv, .cwd = prepared.cwd };
}

/// A shell that cannot be resolved or planned, by cause. An explicit refusal (and a permission failure) is a
/// denial, running out of memory stays that, a missing file or directory is NotFound, and anything else is an I/O
/// failure. A shell that is simply not installed is not an error here (the resolvers answer null) and stays the
/// denial its callers return.
fn mapShellErr(err: anyerror) Err {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Denied, error.AccessDenied, error.PermissionDenied => error.Denied,
        error.FileNotFound, error.NotDir => error.NotFound,
        else => error.Io,
    };
}

test "c05b-r5 shell resolution failures are classified by cause, not all denied" {
    // Review 2 Q5: mapShellErr turned every failure but OutOfMemory into Denied, so a missing working directory
    // or an unreadable environment read as a refusal.
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const rows = [_]struct { name: []const u8, err: anyerror }{
        .{ .name = "out of memory", .err = error.OutOfMemory },
        .{ .name = "explicit refusal", .err = error.Denied },
        .{ .name = "access denied", .err = error.AccessDenied },
        .{ .name = "permission denied", .err = error.PermissionDenied },
        .{ .name = "file not found", .err = error.FileNotFound },
        .{ .name = "not a directory", .err = error.NotDir },
        .{ .name = "invalid environment text", .err = error.InvalidWtf8 },
        .{ .name = "unexpected", .err = error.Unexpected },
    };
    for (rows) |row| try out.writer.print("{s}: {s}\n", .{ row.name, @errorName(mapShellErr(row.err)) });
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "out of memory: OutOfMemory
        \\explicit refusal: Denied
        \\access denied: Denied
        \\permission denied: Denied
        \\file not found: NotFound
        \\not a directory: NotFound
        \\invalid environment text: Io
        \\unexpected: Io
        \\"
    ).expectEqual(out.written());
}

/// Resolve `path` against the workspace root. A path that does not exist is
/// NotFound; a path that leaves the root is Denied.
fn resolveCwdUnder(alloc: std.mem.Allocator, root: []const u8, path: []const u8) Err![]const u8 {
    const resolved = iog.realpathAlloc(alloc, iog.cwd(), path) catch |err| return shared.mapFsErr(err);
    if (!pathWithin(root, resolved)) {
        alloc.free(resolved);
        return error.Denied;
    }
    return resolved;
}

/// True when `path` is `root` or lies below it. Windows compares paths
/// case-insensitively.
fn pathWithin(root: []const u8, path: []const u8) bool {
    if (path.len < root.len) return false;
    const same = if (builtin.os.tag == .windows)
        std.ascii.eqlIgnoreCase(root, path[0..root.len])
    else
        std.mem.eql(u8, root, path[0..root.len]);
    if (!same) return false;
    if (path.len == root.len) return true;
    return std.fs.path.isSep(path[root.len]);
}

pub const Runner = struct {
    vt: *const Vt,

    pub const Vt = struct {
        run: *const fn (self: *Runner, handler: Handler, launch: Launch) Err!RunOut,
    };

    fn exec(self: *Runner, handler: Handler, launch: Launch) Err!RunOut {
        return self.vt.run(self, handler, launch);
    }

    pub fn Bind(comptime T: type, comptime run_fn: fn (*T, Handler, Launch) Err!RunOut) type {
        return struct {
            pub const vt = Vt{
                .run = runFn,
            };
            fn runFn(r: *Runner, handler: Handler, launch: Launch) Err!RunOut {
                const self_ptr: *T = @fieldParentPtr("runner", r);
                return run_fn(self_ptr, handler, launch);
            }
        };
    }
};

pub const Handler = struct {
    alloc: std.mem.Allocator,
    max_bytes: usize,
    now_ms: i64,
    runner: ?*Runner,
    command_probe: proc_transport.CommandProbe = .{},
    read_only: bool,
    explicit_policy: bool,
    clock_ns: ?*const fn () u64 = null,

    pub fn init(opts: Opts) Handler {
        return .{
            .alloc = opts.alloc,
            .max_bytes = opts.max_bytes,
            .now_ms = opts.now_ms,
            .runner = opts.runner,
            .command_probe = opts.command_probe,
            .read_only = opts.read_only,
            .explicit_policy = opts.explicit_policy,
            .clock_ns = opts.clock_ns,
        };
    }

    fn nowNs(self: Handler) u64 {
        return if (self.clock_ns) |clock| clock() else monotonicNs();
    }

    pub fn run(self: Handler, call: tools.Call, sink: *tools.Sink) Err!tools.Result {
        if (call.kind != .bash) return error.KindMismatch;
        if (std.meta.activeTag(call.args) != .bash) return error.KindMismatch;

        // A Pi profile run: Pi's environment, output handling and result texts.
        if (call.context) |context| if (context.pi) |pi| return self.runPi(call, sink, context.session_id, pi);

        const args = call.args.bash;
        if (args.cmd.len == 0) return error.InvalidArgs;
        if (self.read_only) try validateReadOnly(self.alloc, args);

        if (args.cwd) |cwd| {
            if (cwd.len == 0) return error.InvalidArgs;
        }

        for (args.env) |kv| {
            if (!isValidEnv(kv.key, kv.val)) return error.InvalidArgs;
        }
        if (try deniesProtectedCmd(self.alloc, args.cmd)) return error.Denied;

        var env = if (self.read_only) std.process.Environ.Map.init(self.alloc) else iog.environMap(self.alloc) catch |env_err| {
            return shared.mapFsErr(env_err);
        };
        defer env.deinit();

        if (!self.read_only) {
            sandbox.scrubEnv(&env);
            for (args.env) |kv| {
                env.put(kv.key, kv.val) catch |put_err| {
                    return shared.mapFsErr(put_err);
                };
            }
        }
        if (args.cwd) |cwd| {
            if (policy.isProtectedPath(cwd)) return error.Denied;
        }

        var launch_plan = if (self.read_only)
            try prepareReadOnlyLaunch(self.alloc, &env, args.cwd, args.cmd)
        else
            try prepareLaunch(self.alloc, &env, args.cwd, args.cmd);
        defer launch_plan.deinit(self.alloc);

        const launch: Launch = .{
            .argv = launch_plan.argv,
            .cwd = launch_plan.cwd,
            .env = &env,
            .cancel = call.cancel,
            .timeout_ms = piTimeoutMs(args.pi_timeout_s),
        };
        const run_res = if (self.runner) |runner|
            try runner.exec(self, launch)
        else
            try runChild(self, launch.argv, launch.cwd, launch.env, launch.cancel, launch.timeout_ms, call.id, self.now_ms, sink);

        var stdout_chunk = run_res.stdout.chunk;
        errdefer self.alloc.free(stdout_chunk);

        var stderr_chunk = run_res.stderr.chunk;
        errdefer self.alloc.free(stderr_chunk);

        const stdout_meta = tools.truncate.metaFor(self.max_bytes, run_res.stdout.full_bytes);
        const stderr_meta = tools.truncate.metaFor(self.max_bytes, run_res.stderr.full_bytes);

        var stdout_meta_chunk: ?[]u8 = null;
        if (stdout_meta) |meta| {
            stdout_meta_chunk = tools.truncate.metaJsonAlloc(self.alloc, .stdout, meta) catch {
                return error.OutOfMemory;
            };
        }
        errdefer if (stdout_meta_chunk) |chunk| self.alloc.free(chunk);

        var stderr_meta_chunk: ?[]u8 = null;
        if (stderr_meta) |meta| {
            stderr_meta_chunk = tools.truncate.metaJsonAlloc(self.alloc, .stderr, meta) catch {
                return error.OutOfMemory;
            };
        }
        errdefer if (stderr_meta_chunk) |chunk| self.alloc.free(chunk);

        const out_len =
            @as(usize, @intFromBool(run_res.stdout.full_bytes != 0)) +
            @as(usize, @intFromBool(run_res.stderr.full_bytes != 0)) +
            @as(usize, @intFromBool(stdout_meta_chunk != null)) +
            @as(usize, @intFromBool(stderr_meta_chunk != null));

        const out = self.alloc.alloc(tools.Output, out_len) catch {
            return error.OutOfMemory;
        };
        errdefer self.alloc.free(out);

        var idx: usize = 0;
        if (run_res.stdout.full_bytes != 0) {
            out[idx] = .{
                .call_id = call.id,
                .seq = @intCast(idx),
                .at_ms = self.now_ms,
                .stream = .stdout,
                .chunk = stdout_chunk,
                .owned = true,
                .truncated = stdout_meta != null,
            };
            idx += 1;
            stdout_chunk = &.{};

            if (stdout_meta_chunk) |chunk| {
                out[idx] = .{
                    .call_id = call.id,
                    .seq = @intCast(idx),
                    .at_ms = self.now_ms,
                    .stream = .meta,
                    .chunk = chunk,
                    .owned = true,
                    .truncated = false,
                };
                idx += 1;
                stdout_meta_chunk = null;
            }
        } else {
            self.alloc.free(stdout_chunk);
            stdout_chunk = &.{};
        }

        if (run_res.stderr.full_bytes != 0) {
            out[idx] = .{
                .call_id = call.id,
                .seq = @intCast(idx),
                .at_ms = self.now_ms,
                .stream = .stderr,
                .chunk = stderr_chunk,
                .owned = true,
                .truncated = stderr_meta != null,
            };
            idx += 1;
            stderr_chunk = &.{};

            if (stderr_meta_chunk) |chunk| {
                out[idx] = .{
                    .call_id = call.id,
                    .seq = @intCast(idx),
                    .at_ms = self.now_ms,
                    .stream = .meta,
                    .chunk = chunk,
                    .owned = true,
                    .truncated = false,
                };
                idx += 1;
                stderr_meta_chunk = null;
            }
        } else {
            self.alloc.free(stderr_chunk);
            stderr_chunk = &.{};
        }

        return .{
            .call_id = call.id,
            .started_at_ms = self.now_ms,
            .ended_at_ms = self.now_ms,
            .out = out,
            .out_owned = true,
            .out_streamed = self.runner == null,
            .final = run_res.final,
        };
    }

    pub fn deinitResult(self: Handler, res: tools.Result) void {
        shared.deinitResult(self.alloc, res);
    }

    /// `bash` as Pi 0.85.1 runs it (`dist/core/tools/bash.js`): both streams in one accumulator, the
    /// session in the environment, a tail of at most 2000 lines or 50 KB with the whole output in a temp
    /// file, and Pi's texts for a failing, timed out or silent command.
    fn runPi(self: Handler, call: tools.Call, sink: *tools.Sink, session_id: []const u8, pi: tools.Call.Context.Pi) Err!tools.Result {
        return self.runPiInner(call, sink, session_id, pi) catch |err| switch (err) {
            error.WriteFailed => error.OutOfMemory,
            else => |other| other,
        };
    }

    fn runPiInner(self: Handler, call: tools.Call, sink: *tools.Sink, session_id: []const u8, pi: tools.Call.Context.Pi) (Err || error{WriteFailed})!tools.Result {
        const args = call.args.bash;
        // `resolveTimeoutMs` runs before the shell starts.
        if (args.pi_timeout_s) |seconds| {
            if (!std.math.isFinite(seconds) or seconds <= 0) {
                return self.piResult(call, "Invalid timeout: must be a finite number of seconds", "{}", null, .{ .failed = .{ .kind = .invalid_args, .msg = "" } }, false);
            }
            if (seconds * 1000.0 > 2147483647.0) {
                return self.piResult(call, "Invalid timeout: maximum is 2147483.647 seconds", "{}", null, .{ .failed = .{ .kind = .invalid_args, .msg = "" } }, false);
            }
        }
        // Pi core/tools/bash.js:40-44 checks after timeout validation, before
        // resolving a shell or touching cwd. Preserve that ordering here too.
        if (call.cancel) |src| if (src.isCanceled()) return self.piResult(call, "Command aborted", "{}", null, .{ .failed = .{ .kind = .exec, .msg = "Command aborted" } }, false);
        if (self.read_only) try validateReadOnly(self.alloc, args);
        // An empty command has nothing to scan (the scanner refuses text it cannot parse).
        if (args.pi_powershell) {
            // Plan mode never runs PowerShell (the Plan guard refuses it first); defense in depth.
            if (self.read_only) return error.Denied;
            // CORE-05 #5: the protected-command scanner runs under an explicit pz policy, and it reads POSIX shell
            // syntax only. PowerShell text cannot be scanned, so the tool is refused loudly under a policy rather
            // than bypassing the wall (use bash, or run without a policy file).
            if (pi_shell.scanProtected(true, self.explicit_policy)) return self.piResult(call, powershell_policy_text, "{}", null, .{ .failed = .{ .kind = .denied, .msg = "" } }, false);
        } else if (pi_shell.scanProtected(true, self.explicit_policy) and args.cmd.len != 0 and try deniesProtectedCmd(self.alloc, args.cmd)) return error.Denied;

        var env = if (self.read_only) std.process.Environ.Map.init(self.alloc) else iog.environMap(self.alloc) catch |env_err| {
            return shared.mapFsErr(env_err);
        };
        defer env.deinit();
        if (!self.read_only) {
            // Pi passes process.env on (core/tools/bash.js:53): no scrub in a Pi profile run. Native keeps sandbox.scrubEnv.
            pi_shell.prepareEnv(self.alloc, &env, pi.bin_dir) catch return error.OutOfMemory;
            try putPiEnv(&env, session_id, pi);
        }

        var launch_plan = if (args.pi_powershell)
            try preparePowerShellLaunch(self.alloc, call.context.?.cwd, args.cmd, pi_proc.pathValue(&env))
        else if (self.read_only)
            try prepareReadOnlyLaunch(self.alloc, &env, null, args.cmd)
        else
            try preparePiLaunch(self.alloc, call.context.?.cwd, if (call.hasPiRootNaN()) null else args.cmd, self.command_probe);
        defer launch_plan.deinit(self.alloc);

        if (launch_plan.failure) |text| return self.piResult(call, text, "{}", null, .{ .failed = .{ .kind = .invalid_args, .msg = "" } }, false);

        const temp_dir = try pi_exec.tempDir(self.alloc);
        defer self.alloc.free(temp_dir);
        var acc: pi_exec.Accumulator = .{ .alloc = self.alloc, .temp_dir = temp_dir, .prefix = if (args.pi_powershell) pi_powershell.temp_prefix else "pi-bash" };
        defer acc.deinit();
        var pi_run: PiRun = .{ .acc = &acc, .merged = builtin.os.tag == .windows, .stdin = launch_plan.stdin };
        const timeout_ms = piTimeoutMs(args.pi_timeout_s);
        const runner_env = if (self.runner != null and builtin.os.tag == .windows) try environmentBlock(self.alloc, &env, true) else null;
        defer if (runner_env) |block| self.alloc.free(block);
        // Pi's `startedAt = performance.now()` sits just before the shell runs (bash.js:262).
        const started_ns = self.nowNs();
        const ran = if (self.runner) |runner|
            try runner.exec(self, .{ .argv = launch_plan.argv, .cwd = launch_plan.cwd, .env = &env, .cancel = call.cancel, .timeout_ms = timeout_ms, .stdin = launch_plan.stdin, .env_block = runner_env })
        else
            try runChildPi(self, launch_plan.argv, launch_plan.cwd, &env, call.cancel, timeout_ms, call.id, self.now_ms, sink, &pi_run);
        defer self.alloc.free(ran.stdout.chunk);
        defer self.alloc.free(ran.stderr.chunk);
        if (self.runner != null) {
            acc.append(ran.stdout.chunk) catch |err| return shared.mapFsErr(err);
            acc.append(ran.stderr.chunk) catch |err| return shared.mapFsErr(err);
        }

        acc.finish() catch |err| return shared.mapFsErr(err);
        const snap = acc.snapshot(true) catch |err| return shared.mapFsErr(err);
        acc.closeTemp() catch |err| return shared.mapFsErr(err);
        const wall_tenths = pi_shell.wallTenths(self.nowNs() -| started_ns);

        // Pi 1.4.0 (bash.js:262-300): any exit code is a *returned* result, with `isError: true` when it is
        // non-zero; an abort, a timeout and an exit code the operation did not supply are thrown errors.
        const outcome = pi_shell.outcomeOf(ran.final, self.runner != null);
        var status_buf: [128]u8 = undefined;
        var status: ?[]const u8 = null;
        // The text Pi shows when nothing was printed: `(no output)`, except for the thrown paths, which
        // pass an empty `emptyText` (bash.js:275-290).
        var empty_text: []const u8 = "(no output)";
        var final: tools.Result.Final = .{ .failed = .{ .kind = .exec, .msg = "" } };
        // bash.js:296-300 marks the *returned* non-zero exit `isError: true`; every other path in this
        // tool is a thrown error in Pi, which pi-agent-core turns into an error result itself.
        var is_error = false;
        switch (outcome) {
            .exited => |code| if (code == 0) {
                final = .{ .ok = .{ .code = 0 } };
            } else {
                final = .{ .failed = .{ .code = code, .kind = .exec, .msg = "" } };
                is_error = true;
                status = pi_shell.exitStatus(&status_buf, code, builtin.os.tag == .windows) catch return error.Io;
            },
            .no_exit_code => {
                // bash.js:288-290 uses `formatOutput(snapshot)` with its default empty text, so a silent
                // command still reads `(no output)` before the thrown status.
                status = "Command terminated without an exit code";
            },
            .timed_out => {
                empty_text = "";
                var number: [64]u8 = undefined;
                const text = jstext.numberText(&number, args.pi_timeout_s.?) catch return error.Io;
                status = std.fmt.bufPrint(&status_buf, "Command timed out after {s} seconds", .{text}) catch return error.Io;
            },
            .aborted => {
                empty_text = "";
                status = "Command aborted";
            },
        }

        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer out.deinit();
        var details: std.Io.Writer.Allocating = .init(self.alloc);
        defer details.deinit();
        const writer = &out.writer;
        const truncation = snap.truncation;
        const shown_text = if (snap.content.len != 0) snap.content else empty_text;
        var body: std.Io.Writer.Allocating = .init(self.alloc);
        defer body.deinit();
        try body.writer.writeAll(shown_text);
        if (truncation.truncated) {
            var size_a: [32]u8 = undefined;
            var size_b: [32]u8 = undefined;
            const path = snap.full_output_path orelse "";
            const end_line = truncation.total_lines;
            const start_line = truncation.total_lines -| truncation.output_lines + 1;
            if (truncation.last_line_partial) {
                try body.writer.print("\n\n[Showing last {s} of line {d} (line is {s}). Full output: {s}]", .{
                    pi_exec.formatSize(&size_a, truncation.output_bytes), end_line, pi_exec.formatSize(&size_b, acc.lastLineBytes()), path,
                });
            } else if (truncation.truncated_by == .lines) {
                try body.writer.print("\n\n[Showing lines {d}-{d} of {d}. Full output: {s}]", .{ start_line, end_line, truncation.total_lines, path });
            } else {
                try body.writer.print("\n\n[Showing lines {d}-{d} of {d} ({s} limit). Full output: {s}]", .{
                    start_line, end_line, truncation.total_lines, pi_exec.formatSize(&size_a, pi_exec.default_max_bytes), path,
                });
            }
        }
        if (status) |text| {
            if (body.written().len != 0) try writer.print("{s}\n\n{s}", .{ body.written(), text }) else try writer.writeAll(text);
        } else try writer.writeAll(body.written());

        // Pi 1.4.0 `details` follow the transport (bash.js:294-300): a returned result carries its output
        // truncation, a thrown error becomes pi-agent-core's `createErrorToolResult` with `details: {}`.
        var details_text: ?[]const u8 = null;
        switch (outcome) {
            .exited => if (truncation.truncated) {
                try details.writer.writeAll("{\"truncation\":");
                try truncation.writeJson(&details.writer);
                if (snap.full_output_path) |path| {
                    try details.writer.writeAll(",\"fullOutputPath\":");
                    try pi_args.writeJsonString(&details.writer, path);
                }
                try details.writer.writeByte('}');
                details_text = details.written();
            },
            else => details_text = "{}",
        }
        // `structuredContent` (bash.js:40-48,291-300) exists only on a returned result: a thrown error has
        // none. pz has no codemode consumer, so it rides on Result.structured_json for the plumbing lane.
        var structured_buf: std.Io.Writer.Allocating = .init(self.alloc);
        defer structured_buf.deinit();
        var structured_text: ?[]const u8 = null;
        if (outcome == .exited) {
            const full = acc.readFullOutput(structured_output_max_bytes) catch |err| return shared.mapFsErr(err);
            defer self.alloc.free(full.content);
            const structured = &structured_buf.writer;
            try structured.writeAll("{\"output\":");
            try pi_args.writeJsonString(structured, full.content);
            try structured.print(",\"truncated\":{},", .{full.truncated});
            if (full.truncated) if (snap.full_output_path) |path| {
                try structured.writeAll("\"full_output_path\":");
                try pi_args.writeJsonString(structured, path);
                try structured.writeByte(',');
            };
            var wall_buf: [64]u8 = undefined;
            const wall_text = jstext.numberText(&wall_buf, @as(f64, @floatFromInt(wall_tenths)) / 10.0) catch return error.Io;
            try structured.print("\"exit_code\":{d},\"wall_time_seconds\":{s}}}", .{ outcome.exited, wall_text });
            structured_text = structured_buf.written();
        }
        return self.piResult(call, out.written(), details_text, structured_text, final, is_error);
    }

    /// A result whose text is `text`; a failure's message is that same text. `is_error` is Pi's
    /// `AgentToolResult.isError`, which only a *returned* error result sets (bash.js:294-300).
    fn piResult(self: Handler, call: tools.Call, text: []const u8, details: ?[]const u8, structured: ?[]const u8, final: tools.Result.Final, is_error: bool) Err!tools.Result {
        const chunk = try self.alloc.dupe(u8, text);
        var res = shared.buildResult(self.alloc, call.id, self.now_ms, chunk, std.math.maxInt(usize), chunk.len) catch |err| {
            self.alloc.free(chunk);
            return err;
        };
        errdefer shared.deinitResult(self.alloc, res);
        res.out_streamed = self.runner == null;
        res.final = switch (final) {
            .failed => |failed| .{ .failed = .{ .code = failed.code, .kind = failed.kind, .msg = res.out[0].chunk } },
            else => final,
        };
        if (details) |json| {
            res.details_json = try self.alloc.dupe(u8, json);
            res.details_owned = true;
        }
        if (structured) |json| {
            res.structured_json = try self.alloc.dupe(u8, json);
            res.structured_owned = true;
        }
        res.is_error = is_error;
        return res;
    }
};

/// Pi puts the session in the shell's environment (`resolveSpawnContext`): first the five names are
/// cleared, then set from the tool context.
fn putPiEnv(env: *std.process.Environ.Map, session_id: []const u8, pi: tools.Call.Context.Pi) Err!void {
    for ([_][]const u8{ "PI_SESSION_ID", "PI_SESSION_FILE", "PI_PROVIDER", "PI_MODEL", "PI_REASONING_LEVEL" }) |key| _ = env.swapRemove(key);
    env.put("PI_SESSION_ID", session_id) catch return error.OutOfMemory;
    if (pi.session_file) |file| env.put("PI_SESSION_FILE", file) catch return error.OutOfMemory;
    if (pi.model.len != 0) {
        env.put("PI_PROVIDER", pi.provider) catch return error.OutOfMemory;
        env.put("PI_MODEL", pi.model) catch return error.OutOfMemory;
    }
    if (pi.reasoning_level.len != 0) env.put("PI_REASONING_LEVEL", pi.reasoning_level) catch return error.OutOfMemory;
}

const TreePid = if (builtin.os.tag == .windows) win.DWORD else std.posix.pid_t;

fn cleanupChild(child: *std.process.Child, pi: bool, pid: TreePid, reaped: bool) !void {
    if (pi) {
        if (reaped) try killTree(pid) else _ = try killTreeAndReap(child, pid);
    } else if (!reaped) {
        try forceTerminateAndReap(child);
    }
}

/// Pi ends an aborted/timed-out command with `taskkill /F /T` (the whole tree) on Windows, or a SIGKILL to the
/// process group elsewhere, then waits for the shell.
const PosixTreeIo = struct {
    /// `pub`: pi_shell.signalTree calls it from another file (without it every POSIX build fails to compile).
    pub fn signal(_: @This(), pid: std.posix.pid_t, sig: @TypeOf(std.posix.SIG.KILL)) !void {
        try std.posix.kill(pid, sig);
    }
};

fn killTree(pid: TreePid) !void {
    if (builtin.os.tag == .windows) return winTaskkillTree(pid);
    pi_shell.signalTree(PosixTreeIo{}, pid, std.posix.SIG.KILL) catch |err| {
        // A concurrent natural exit may remove both group and child.
        if (err != error.ProcessNotFound) return err;
    };
}

/// A shell may close both pipes before it exits. Keep the UI responsive
/// while waiting. On POSIX pollChild also reaps the process.
pub fn pollInteractiveShell(child: *std.process.Child) !?std.process.Child.Term {
    switch (try pollChild(child)) {
        .pending => return null,
        .status => |status| {
            if (builtin.os.tag == .windows) return try child.wait(iog.get());
            return std.Io.Threaded.statusToTerm(status orelse return error.WaitFailed);
        },
    }
}

/// The caller owns the shell and gives it its own process group on POSIX.
/// The normal tool and the interactive prompt share the bounded tree cleanup.
pub fn cancelInteractiveShell(child: *std.process.Child) !void {
    const id = child.id orelse return;
    const pid: TreePid = if (builtin.os.tag == .windows) GetProcessId(id) else id;
    defer if (builtin.os.tag == .windows) {
        // A bounded wait must not be followed by another, unbounded wait
        // in Child.kill. The caller has taken ownership of the pipes.
        win.CloseHandle(id);
        win.CloseHandle(child.thread_handle);
        child.id = null;
    };
    _ = killTreeAndReap(child, pid) catch |err| {
        // A failure to launch the tree helper still leaves our shell alive.
        if (err != error.ChildNotReaped) try forceTerminateAndReap(child);
        return err;
    };
}

fn killTreeAndReap(child: *std.process.Child, pid: TreePid) !?u32 {
    return killTreeAndReapWith(child, pid, TreeKill{}, reap_wait_ms);
}

const TreeKill = struct {
    fn tree(_: TreeKill, pid: TreePid) !void {
        return killTree(pid);
    }
};

/// `kill.tree(pid)` starts the tree kill (taskkill is not waited for, as in Pi); the shell is then reaped with
/// every wait bounded by `wait_ms`, falling back to the owned handle/PID (pi_shell.reapWithin).
fn killTreeAndReapWith(child: *std.process.Child, pid: TreePid, kill: anytype, wait_ms: u32) !?u32 {
    // The immutable PID was captured before pollChild could clear child.id.
    // Kill even after shell exit: inherited pipe writers may still be alive.
    try kill.tree(pid);
    switch (try pollChild(child)) {
        .status => |status| return status,
        .pending => return reapChildWithin(child, wait_ms),
    }
}

/// Start trusted `System32/taskkill.exe /F /T /PID <pid>` without waiting.
/// Only creation errors are synchronous; the owned shell is observed separately.
fn winTaskkillTree(pid: win.DWORD) !void {
    if (pid == 0) return error.InvalidProcessId;
    const alloc = std.heap.smp_allocator;
    const system = try winSystemDir(alloc);
    defer alloc.free(system);
    const exe = try std.fs.path.join(alloc, &.{ system, "taskkill.exe" });
    defer alloc.free(exe);
    const exe_w = try std.unicode.utf8ToUtf16LeAllocZ(alloc, exe);
    defer alloc.free(exe_w);
    var cmd: std.ArrayList(u8) = .empty;
    defer cmd.deinit(alloc);
    try appendWinArg(alloc, &cmd, exe);
    var pid_text: [16]u8 = undefined;
    const pid_arg = try std.fmt.bufPrint(&pid_text, "{d}", .{pid});
    for ([_][]const u8{ "/F", "/T", "/PID", pid_arg }) |arg| {
        try cmd.append(alloc, ' ');
        try appendWinArg(alloc, &cmd, arg);
    }
    const cmd_w = try std.unicode.utf8ToUtf16LeAllocZ(alloc, cmd.items);
    defer alloc.free(cmd_w);
    var startup = std.mem.zeroes(win.STARTUPINFOW);
    startup.cb = @sizeOf(win.STARTUPINFOW);
    var info: WinProcessInfo = undefined;
    // Detached and hidden. Never wait on taskkill: the command's own exit and
    // 100ms idle-drain grace govern completion (Pi utils/shell.js:188-195).
    if (CreateProcessW(exe_w, cmd_w, null, null, 0, CREATE_NO_WINDOW | 0x0000_0008, null, null, &startup, &info) == 0)
        return error.TaskkillSpawnFailed;
    win.CloseHandle(info.hThread);
    win.CloseHandle(info.hProcess);
}

pub fn deniesProtectedCmd(alloc: std.mem.Allocator, cmd: []const u8) Err!bool {
    return shell.touchesProtectedPath(alloc, cmd) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => true, // fail closed: unparseable commands are denied
    };
}

pub const Capture = struct {
    chunk: []u8,
    full_bytes: usize,
};

/// What one run produced: both streams' captured bytes and the process final. `pub` because it is the
/// return type of `Runner.Vt.run` — Pi's custom `operations.exec` analogue, which tests inject.
pub const RunOut = struct {
    stdout: Capture,
    stderr: Capture,
    final: tools.Result.Final,
};

const WaitPoll = union(enum) {
    pending,
    /// Reaped; null means the exit code could not be retrieved.
    status: ?u32,
};

const wait_poll_ms: u64 = 10;
/// The POSIX reap polls waitpid(WNOHANG) this often: a SIGKILLed shell is gone within microseconds, so the slice is short.
const reap_poll_ms: u64 = 1;
const term_grace_ms: u64 = 150;

fn runChild(
    self: Handler,
    argv: []const []const u8,
    cwd: ?[]const u8,
    env: *const std.process.Environ.Map,
    cancel: ?*tools.CancelSrc,
    timeout_ms: u32,
    call_id: []const u8,
    at_ms: i64,
    sink: *tools.Sink,
) Err!RunOut {
    return runChildPi(self, argv, cwd, env, cancel, timeout_ms, call_id, at_ms, sink, null);
}

/// A user-initiated shell shares the Pi process group, cancellation and
/// pipe budget. Its sink cleans output before streaming or saving it.
pub fn runUserBash(alloc: std.mem.Allocator, command: []const u8, cancel: *tools.CancelSrc, sink: *tools.Sink) Err!tools.Result.Final {
    if (std.mem.trim(u8, command, " \t\n\r").len == 0 or std.mem.indexOfScalar(u8, command, 0) != null) return error.InvalidArgs;
    if (try deniesProtectedCmd(alloc, command)) return error.Denied;
    var env = iog.environMap(alloc) catch |err| return shared.mapFsErr(err);
    defer env.deinit();
    sandbox.scrubEnv(&env);
    pi_shell.prepareEnv(alloc, &env, null) catch return error.OutOfMemory;
    const handler = Handler.init(.{ .alloc = alloc, .max_bytes = 0 });
    var plan = try preparePiLaunch(alloc, "", command, handler.command_probe);
    defer plan.deinit(alloc);
    if (plan.failure != null) return error.InvalidArgs;
    var run: PiRun = .{ .acc = null, .merged = builtin.os.tag == .windows, .stdin = plan.stdin };
    const result = try runChildPi(handler, plan.argv, plan.cwd, &env, cancel, 0, "bash", iog.unixMilli(), sink, &run);
    defer alloc.free(result.stdout.chunk);
    defer alloc.free(result.stderr.chunk);
    return result.final;
}

/// Where a Pi profile run's output goes: one accumulator for both streams (`output-accumulator.js`).
const PiRun = struct {
    acc: ?*pi_exec.Accumulator,
    /// stdout and stderr are one pipe, so the bytes keep the order they were written in (Windows).
    merged: bool,
    stdin: ?[]const u8 = null,
};

fn runChildPi(
    self: Handler,
    argv: []const []const u8,
    cwd: ?[]const u8,
    env: *const std.process.Environ.Map,
    cancel: ?*tools.CancelSrc,
    timeout_ms: u32,
    call_id: []const u8,
    at_ms: i64,
    sink: *tools.Sink,
    pi: ?*PiRun,
) Err!RunOut {
    // Pi core/tools/bash.js:40-44 rejects a pre-aborted call before spawning.
    if (pi != null) if (cancel) |src| if (src.isCanceled()) return .{
        .stdout = .{ .chunk = try self.alloc.alloc(u8, 0), .full_bytes = 0 },
        .stderr = .{ .chunk = try self.alloc.alloc(u8, 0), .full_bytes = 0 },
        .final = .{ .cancelled = .{ .reason = .user } },
    };
    const command_input = if (pi) |run| run.stdin else null;
    var spawn_opts: std.process.SpawnOptions = .{
        .argv = argv,
        .stdin = if (command_input != null) .pipe else .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .environ_map = env,
    };
    if (cwd) |c| spawn_opts.cwd = .{ .path = c };
    if (builtin.os.tag != .windows and builtin.os.tag != .wasi) spawn_opts.pgid = 0;

    var child = if (builtin.os.tag == .windows)
        spawnWindowsGroup(self.alloc, argv, cwd, env, self.read_only, if (pi) |run| run.merged else false, command_input != null, pi != null) catch |spawn_err| return shared.mapFsErr(spawn_err)
    else
        std.process.spawn(iog.get(), spawn_opts) catch |spawn_err| return shared.mapFsErr(spawn_err);

    // Preserve the process identity before any wait can clear child.id.
    const child_pid: TreePid = if (builtin.os.tag == .windows) GetProcessId(child.id.?) else child.id.?;
    var child_reaped = false;
    var loop: ?EventLoop = null;
    // Install ownership before any fallible pipe or event-loop setup. The error
    // guard runs before this defer, so the child exits before readers/handles
    // are released, including on sink, read-buffer and result-allocation errors.
    defer {
        if (loop) |*el| el.deinit();
        if (child.stdin) |file| file.close(iog.get());
        if (child.stdout) |file| file.close(iog.get());
        if (child.stderr) |file| file.close(iog.get());
        if (builtin.os.tag == .windows) {
            win.CloseHandle(child.id.?);
            win.CloseHandle(child.thread_handle);
        }
    }
    errdefer {
        cleanupChild(&child, pi != null, child_pid, child_reaped) catch |cleanup_err| {
            // Preserve the originating error and make an unexpected OS cleanup
            // failure visible rather than silently discarding it.
            std.log.err("bash post-spawn error cleanup failed: {s}", .{@errorName(cleanup_err)});
        };
    }

    const stdout_file = child.stdout orelse return error.Io;
    // A merged run has no stderr pipe of its own.
    const merged = if (pi) |run| run.merged else false;
    const stderr_file = child.stderr orelse (if (merged) null else return error.Io);

    setNonblock(stdout_file.handle) catch |set_err| return shared.mapFsErr(set_err);
    if (stderr_file) |file| setNonblock(file.handle) catch |set_err| return shared.mapFsErr(set_err);

    loop = EventLoop.init() catch |err| return mapRunErr(err);
    const el = &loop.?;

    el.register(stdout_file.handle, .read) catch |err| return mapRunErr(err);
    if (stderr_file) |file| el.register(file.handle, .read) catch |err| return mapRunErr(err);

    var stdout_buf = std.ArrayList(u8).empty;
    errdefer stdout_buf.deinit(self.alloc);
    var stderr_buf = std.ArrayList(u8).empty;
    errdefer stderr_buf.deinit(self.alloc);

    var stdout_full: usize = 0;
    var stderr_full: usize = 0;
    var stdout_open = true;
    var stderr_open = stderr_file != null;
    var seq: u32 = 0;
    var final: ?tools.Result.Final = null;
    const started_ns = monotonicNs();
    // Pi: the last moment output arrived or the shell exited.
    var grace: pi_shell.ExitGrace = .{};
    // In a Pi run the accumulator keeps the text, not these buffers.
    const keep_bytes: usize = if (pi != null) 0 else self.max_bytes;
    var input_offset: usize = 0;
    var tree_stopped = false;

    while (true) {
        const pi_canceled = pi != null and (if (cancel) |src| src.isCanceled() else false);
        const now_ns = monotonicNs();
        if (pi != null) {
            const candidate = pi_shell.waitFinal(final, pi_canceled, now_ns -| started_ns, timeout_ms);
            if (candidate) |stopped| switch (stopped) {
                .cancelled, .timed_out => {
                    if (!tree_stopped) {
                        if (child_reaped) killTree(child_pid) catch |err| return shared.mapFsErr(err) else {
                            _ = killTreeAndReap(&child, child_pid) catch |err| return shared.mapFsErr(err);
                            child_reaped = true;
                        }
                        tree_stopped = true;
                        if (final == null) grace.exited(monotonicNs());
                    }
                    final = stopped;
                },
                else => {},
            };
        } else {
            // Native retains its existing pre-exit-only cancellation policy.
            if (cancel) |src| if (final == null and src.isCanceled()) {
                _ = terminateAndReap(&child, el) catch |err| return shared.mapFsErr(err);
                child_reaped = true;
                final = .{ .cancelled = .{ .reason = .user } };
            };
            if (final == null and timeout_ms != 0 and monotonicNs() -| started_ns >= @as(u64, timeout_ms) * std.time.ns_per_ms) {
                _ = terminateAndReap(&child, el) catch |err| return shared.mapFsErr(err);
                child_reaped = true;
                final = .{ .timed_out = .{ .limit_ms = timeout_ms } };
            }
        }

        // Revisit the live Pi abort/deadline above even after the final read
        // callback closes both pipes. A callback may cancel (or consume the
        // remaining deadline) after a successful child exit was recorded.
        if (!stdout_open and !stderr_open and final != null) break;
        // Completion is decided only here, after the same-sample live check;
        // never after poll/input/drain callbacks without revisiting that check.
        if (pi != null and grace.done(now_ns, stdout_open or stderr_open)) break;

        if (final == null) {
            switch (pollChild(&child) catch |wait_err| return shared.mapFsErr(wait_err)) {
                .status => |status| {
                    child_reaped = true;
                    // A Pi run reports Pi 1.4.0's shell exit code, where a signal is 128+signal (bash.js:110-113).
                    final = if (pi != null) pi_shell.localFinal(status) else statusToFinal(status);
                    grace.exited(monotonicNs());
                    if (pi != null) continue; // recheck live state before any completion decision
                },
                .pending => {},
            }
        }

        if (builtin.os.tag == .windows) if (child.stdin) |file| {
            const input = command_input orelse return error.Io;
            // Only write available pipe quota, so output, timeout and cancellation
            // remain live even when the shell executes before reading all stdin.
            const open = final == null and try pumpCommandInput(file, input, &input_offset);
            if (!open) {
                file.close(iog.get());
                child.stdin = null;
            }
        };

        if (!stdout_open and !stderr_open) {
            // Pipes drained; sleep briefly while waiting for child exit.
            var ev_buf: [event_loop.max_events]event_loop.Event = undefined;
            _ = el.wait(@intCast(wait_poll_ms), &ev_buf) catch return error.Io;
            continue;
        }

        var ev_buf: [event_loop.max_events]event_loop.Event = undefined;
        const events = el.wait(@intCast(wait_poll_ms), &ev_buf) catch return error.Io;
        for (events) |ev| {
            if (ev.fd == stdout_file.handle and stdout_open and ev.readable) {
                const before = stdout_full;
                stdout_open = readFd(
                    self.alloc,
                    el,
                    stdout_file.handle,
                    call_id,
                    at_ms,
                    .stdout,
                    keep_bytes,
                    &stdout_buf,
                    &stdout_full,
                    sink,
                    &seq,
                    pi,
                ) catch |read_err| return mapRunErr(read_err);
                grace.activity(monotonicNs(), stdout_full -| before);
                if (!stdout_open) el.unregister(stdout_file.handle) catch |err| return mapRunErr(err);
            }
            if (stderr_file) |err_file| if (ev.fd == err_file.handle and stderr_open and ev.readable) {
                const before = stderr_full;
                stderr_open = readFd(
                    self.alloc,
                    el,
                    err_file.handle,
                    call_id,
                    at_ms,
                    .stderr,
                    keep_bytes,
                    &stderr_buf,
                    &stderr_full,
                    sink,
                    &seq,
                    pi,
                ) catch |read_err| return mapRunErr(read_err);
                grace.activity(monotonicNs(), stderr_full -| before);
                if (!stderr_open) el.unregister(err_file.handle) catch |err| return mapRunErr(err);
            };
        }
    }

    // Pipes that descendants still hold open (Pi's idle grace ended the wait): stop their bridges here, where a
    // bridge that will not stop is this call's error. Left to the deferred deinit it could only be logged.
    if (builtin.os.tag == .windows) {
        if (stdout_open) el.unregister(stdout_file.handle) catch |err| return mapRunErr(err);
        if (stderr_open) if (stderr_file) |file| el.unregister(file.handle) catch |err| return mapRunErr(err);
    }

    const stdout_chunk = stdout_buf.toOwnedSlice(self.alloc) catch return error.OutOfMemory;
    errdefer self.alloc.free(stdout_chunk);

    const stderr_chunk = stderr_buf.toOwnedSlice(self.alloc) catch return error.OutOfMemory;

    return .{
        .stdout = .{
            .chunk = stdout_chunk,
            .full_bytes = stdout_full,
        },
        .stderr = .{
            .chunk = stderr_chunk,
            .full_bytes = stderr_full,
        },
        .final = final orelse (if (pi != null) pi_shell.localFinal(null) else .{
            .failed = .{
                .kind = .internal,
                .msg = "bash terminated without status",
            },
        }),
    };
}

fn setNonblock(fd: std.posix.fd_t) !void {
    if (builtin.os.tag == .windows) {
        // No fcntl/O_NONBLOCK on HANDLEs; the event-loop bridge thread owns
        // asynchrony for child pipes (phase-2 contract), so nothing to set.
        return;
    }
    // 0.17: posix.fcntl removed; variadic libc fcntl with fixed-size variadic args.
    const cur = std.c.fcntl(fd, @intCast(std.posix.F.GETFL), @as(c_uint, 0));
    if (std.posix.errno(cur) != .SUCCESS) return error.FcntlFailed;
    const want = @as(c_uint, @bitCast(cur)) | @as(u32, @bitCast(std.posix.O{ .NONBLOCK = true }));
    const set_rc = std.c.fcntl(fd, @intCast(std.posix.F.SETFL), want);
    if (std.posix.errno(set_rc) != .SUCCESS) return error.FcntlFailed;
}

/// Read all available data from a ready fd. Returns false when EOF.
fn readFd(
    alloc: std.mem.Allocator,
    el: anytype,
    fd: std.posix.fd_t,
    call_id: []const u8,
    at_ms: i64,
    stream: tools.Output.Stream,
    max_bytes: usize,
    buf: *std.ArrayList(u8),
    full_bytes: *usize,
    sink: *tools.Sink,
    seq: *u32,
    pi: ?*const PiRun,
) !bool {
    var scratch: [4096]u8 = undefined;
    var budget: usize = 64 * 1024;
    while (pi == null or budget != 0) {
        // Pi yields after at most 64KiB so a continuously ready writer cannot
        // starve cancellation/deadline checks. Native keeps its drain behavior.
        // bridgeRead is a posix.read passthrough on POSIX and drains the
        // windows reader-thread bridge on Windows (0 = EOF, WouldBlock =
        // drained); both match the loop contract below.
        const n = el.bridgeRead(fd, scratch[0..if (pi != null) @min(scratch.len, budget) else scratch.len]) catch |read_err| switch (read_err) {
            error.WouldBlock => return true,
            // A bridge that could not prove its last read finished names why (Windows); otherwise a plain failure.
            error.BridgeFailed => return el.bridgeFailure(fd) orelse error.BridgeFailed,
            else => return read_err,
        };
        if (n == 0) return false;

        full_bytes.* = shared.satAdd(usize, full_bytes.*, n);
        if (pi) |run| if (run.acc) |own| try own.append(scratch[0..n]);
        if (buf.items.len < max_bytes) {
            const keep_len = @min(n, max_bytes - buf.items.len);
            if (keep_len != 0) try buf.appendSlice(alloc, scratch[0..keep_len]);
        }

        try sink.push(.{
            .output = .{
                .call_id = call_id,
                .seq = seq.*,
                .at_ms = at_ms,
                .stream = stream,
                .chunk = scratch[0..n],
            },
        });
        seq.* = std.math.add(u32, seq.*, 1) catch return error.OutputTooLarge;
        if (pi != null) budget -= n; // read was bounded by budget above
    }
    return true;
}

/// Terminate child: SIGTERM, poll grace period, escalate to SIGKILL.
/// Windows: CTRL_BREAK_EVENT to the child's process group, then TerminateProcess.
/// When `el` is non-null, uses event-loop wait instead of Thread.sleep.
fn terminateAndReap(child: *std.process.Child, el: ?*EventLoop) !?u32 {
    switch (try pollChild(child)) {
        .status => |status| return status,
        .pending => {},
    }

    if (builtin.os.tag == .windows) {
        // TERM-grace equivalent. If the break cannot be delivered (no shared
        // console), waiting cannot help, so kill now as before.
        if (!winCtrlBreak(child.id.?)) {
            winTerminate(child.id.?) catch |kill_err| {
                if (kill_err != error.ProcessNotFound) return kill_err;
            };
            return reapChild(child);
        }
    } else {
        signalChild(child.id.?, std.posix.SIG.TERM) catch |kill_err| {
            if (kill_err == error.ProcessNotFound) return reapChild(child);
            return kill_err;
        };
    }

    var polls: u64 = 0;
    var ev_buf: [event_loop.max_events]event_loop.Event = undefined;
    while (polls < (term_grace_ms / wait_poll_ms)) : (polls += 1) {
        // Windows: el.wait returns at once while the console bridge holds
        // unread output (the child's BREAK line), which would collapse the
        // grace period, so the slice is a plain sleep there.
        if (el != null and builtin.os.tag != .windows) {
            _ = el.?.wait(@intCast(wait_poll_ms), &ev_buf) catch |err| {
                // Teardown must still reach the SIGKILL below, so log and keep polling (bounded loop).
                std.log.warn("bash teardown: event-loop wait failed: {s}", .{@errorName(err)});
            };
        } else {
            iog.get().sleep(.{ .nanoseconds = wait_poll_ms * std.time.ns_per_ms }, .awake) catch |err| {
                std.log.warn("bash teardown: sleep failed: {s}", .{@errorName(err)});
            };
        }
        switch (try pollChild(child)) {
            .status => |status| return status,
            .pending => {},
        }
    }

    if (builtin.os.tag == .windows) {
        // Grace expired with the child still running. ProcessNotFound means it
        // exited between the last poll and now.
        winTerminate(child.id.?) catch |kill_err| {
            if (kill_err != error.ProcessNotFound) return kill_err;
        };
    } else {
        signalChild(child.id.?, std.posix.SIG.KILL) catch |kill_err| {
            if (kill_err == error.ProcessNotFound) {}
            return kill_err;
        };
    }

    return reapChild(child);
}

/// Error-only cleanup: no event loop, allocation, sink or cancellation can
/// interrupt forced termination and reaping. Normal cancellation keeps its
/// separate TERM/CTRL_BREAK grace period above.
fn forceTerminateAndReap(child: *std.process.Child) !void {
    const id = child.id orelse return;
    if (builtin.os.tag == .windows) {
        const state = WaitForSingleObject(id, 0);
        if (state == WAIT_OBJECT_0) return;
        if (state != WAIT_TIMEOUT) return error.WaitFailed;
        if (TerminateProcess(id, 1) == 0) {
            // A concurrent natural exit can make TerminateProcess fail.
            if (WaitForSingleObject(id, 0) != WAIT_OBJECT_0) return error.TerminateFailed;
            return;
        }
        _ = try reapChild(child);
        return;
    }

    // Probe before signaling: an already-reaped PID must never be reused as a
    // kill target. ECHILD also clears id in pollChild before propagating.
    switch (pollChild(child) catch |wait_err| switch (wait_err) {
        error.ChildAlreadyReaped => return,
        else => return wait_err,
    }) {
        .status => return,
        .pending => {},
    }
    if (builtin.os.tag != .wasi) {
        std.posix.kill(-id, std.posix.SIG.KILL) catch |kill_err| switch (kill_err) {
            error.ProcessNotFound => {}, // child may have left its original group
            else => std.log.warn("bash cleanup: group kill failed: {s}", .{@errorName(kill_err)}),
        };
    }
    // Also target the owned, unreaped process itself if it changed groups.
    std.posix.kill(id, std.posix.SIG.KILL) catch |kill_err| switch (kill_err) {
        error.ProcessNotFound => {}, // exited between the probe and kill
        else => return kill_err,
    };
    _ = reapChild(child) catch |wait_err| switch (wait_err) {
        error.ChildAlreadyReaped => return,
        else => return wait_err,
    };
}

fn signalChild(pid: std.posix.pid_t, sig: @TypeOf(std.posix.SIG.TERM)) !void {
    if (builtin.os.tag != .wasi) {
        try std.posix.kill(-pid, sig);
        return;
    }
    try std.posix.kill(pid, sig);
}

/// Windows: CTRL_BREAK_EVENT to the child's process group. spawnWindowsGroup
/// makes the group id the child's pid. False when the break was not sent.
fn winCtrlBreak(h: win.HANDLE) bool {
    const pid = GetProcessId(h);
    if (pid == 0) return false;
    return GenerateConsoleCtrlEvent(CTRL_BREAK_EVENT, pid) != 0;
}

/// Windows: TerminateProcess. AccessDenied usually means the process already
/// exited, which mirrors the POSIX ProcessNotFound contract.
fn winTerminate(h: win.HANDLE) error{ProcessNotFound}!void {
    if (TerminateProcess(h, 1) == 0) return error.ProcessNotFound;
}

/// Anonymous pipes have one writer here. Querying the available write quota
/// lets the synchronous WriteFile stay nonblocking while stdout is drained.
fn pumpCommandInput(file: std.Io.File, input: []const u8, offset: *usize) Err!bool {
    if (offset.* == input.len) return false;
    const PipeLocal = extern struct {
        pipe_type: u32,
        configuration: u32,
        max_instances: u32,
        instances: u32,
        inbound_quota: u32,
        readable: u32,
        outbound_quota: u32,
        writable: u32,
        state: u32,
        end: u32,
    };
    var info: PipeLocal = undefined;
    var iosb: win.IO_STATUS_BLOCK = undefined;
    const status = win.ntdll.NtQueryInformationFile(file.handle, &iosb, &info, @sizeOf(PipeLocal), @fromBackingInt(@intCast(24))); // FilePipeLocalInformation
    switch (@backingInt(status)) {
        0 => {},
        0xC000_014B, 0xC000_00B0, 0xC000_00B1 => return false, // broken/disconnected/closing: Pi ignores stdin EPIPE
        else => return error.Io,
    }
    const count: u32 = @intCast(@min(input.len - offset.*, info.writable, 4096));
    if (count == 0) return true;
    var written: u32 = 0;
    if (WriteFile(file.handle, input.ptr + offset.*, count, &written, null) == 0) return switch (win.GetLastError()) {
        .BROKEN_PIPE, .NO_DATA => false,
        else => error.Io,
    };
    if (written == 0 or written > count) return error.Io;
    offset.* += written; // bounded by input.len above
    return offset.* != input.len;
}

/// Windows spawn for the bash tool. std.process.spawn exposes no creation
/// flags, so the child is created here with CREATE_NEW_PROCESS_GROUP; its
/// group id is its pid, which lets cancel aim CTRL_BREAK_EVENT at it alone.
fn spawnWindowsGroup(
    alloc: std.mem.Allocator,
    argv: []const []const u8,
    cwd: ?[]const u8,
    env: *const std.process.Environ.Map,
    no_window: bool,
    merge: bool,
    pipe_stdin: bool,
    pi_env: bool,
) !std.process.Child {
    var cmd = std.ArrayList(u8).empty;
    defer cmd.deinit(alloc);
    for (argv, 0..) |arg, i| {
        if (i != 0) try cmd.append(alloc, ' ');
        try appendWinArg(alloc, &cmd, arg);
    }
    const cmd_w = try std.unicode.utf8ToUtf16LeAllocZ(alloc, cmd.items);
    defer alloc.free(cmd_w);

    const block = try environmentBlock(alloc, env, pi_env);
    defer alloc.free(block);
    // Pi's builder already supplies the complete double-NUL block. Preserve
    // the old native conversion, including its existing sentinel allocation.
    // The sentinel allocation is one unit longer than the slice it exposes: win_env frees each with its own length.
    const env_w = try win_env.wide(alloc, block, pi_env);
    defer env_w.deinit(alloc);

    const cwd_w: ?[:0]u16 = if (cwd) |c| try std.unicode.utf8ToUtf16LeAllocZ(alloc, c) else null;
    defer if (cwd_w) |w| alloc.free(w);

    var sa = WinSecurityAttributes{ .nLength = @sizeOf(WinSecurityAttributes), .lpSecurityDescriptor = null, .bInheritHandle = 1 };
    var out_r: win.HANDLE = undefined;
    var out_w: win.HANDLE = undefined;
    if (CreatePipe(&out_r, &out_w, &sa, 0) == 0) return error.SpawnFailed;
    errdefer win.CloseHandle(out_r);
    defer win.CloseHandle(out_w);
    if (SetHandleInformation(out_r, HANDLE_FLAG_INHERIT, 0) == 0) return error.SpawnFailed;
    var err_r: win.HANDLE = undefined;
    var err_w: win.HANDLE = undefined;
    // A merged run gives the child one pipe for both streams, so their bytes arrive in write order.
    if (!merge) {
        if (CreatePipe(&err_r, &err_w, &sa, 0) == 0) return error.SpawnFailed;
        if (SetHandleInformation(err_r, HANDLE_FLAG_INHERIT, 0) == 0) {
            win.CloseHandle(err_r);
            win.CloseHandle(err_w);
            return error.SpawnFailed;
        }
    }
    errdefer if (!merge) win.CloseHandle(err_r);
    defer if (!merge) win.CloseHandle(err_w);

    const nul_name = [_:0]u16{ 'N', 'U', 'L' };
    const nul = CreateFileW(&nul_name, GENERIC_READ, FILE_SHARE_RW, &sa, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, null);
    if (nul == null or @intFromPtr(nul.?) == INVALID_HANDLE_BITS) return error.SpawnFailed;
    defer win.CloseHandle(nul.?);
    var in_r: win.HANDLE = undefined;
    var in_w: win.HANDLE = undefined;
    if (pipe_stdin) {
        if (CreatePipe(&in_r, &in_w, &sa, 4096) == 0) return error.SpawnFailed;
        if (SetHandleInformation(in_w, HANDLE_FLAG_INHERIT, 0) == 0) {
            win.CloseHandle(in_r);
            win.CloseHandle(in_w);
            return error.SpawnFailed;
        }
    }
    defer if (pipe_stdin) win.CloseHandle(in_r);
    errdefer if (pipe_stdin) win.CloseHandle(in_w);

    var si = std.mem.zeroes(win.STARTUPINFOW);
    si.cb = @sizeOf(win.STARTUPINFOW);
    si.dwFlags = STARTF_USESTDHANDLES;
    si.hStdInput = if (pipe_stdin) in_r else nul;
    si.hStdOutput = out_w;
    si.hStdError = if (merge) out_w else err_w;
    var pi: WinProcessInfo = undefined;
    const cwd_ptr: ?[*:0]const u16 = if (cwd_w) |w| w.ptr else null;
    const creation_flags = CREATE_NEW_PROCESS_GROUP | CREATE_UNICODE_ENVIRONMENT | (if (no_window) CREATE_NO_WINDOW else @as(win.DWORD, 0));
    if (CreateProcessW(null, cmd_w.ptr, null, null, 1, creation_flags, @ptrCast(env_w.ptr()), cwd_ptr, &si, &pi) == 0) {
        return error.SpawnFailed;
    }

    return .{
        .id = pi.hProcess,
        .thread_handle = pi.hThread,
        .stdin = if (pipe_stdin) .{ .handle = in_w, .flags = .{ .nonblocking = false } } else null,
        .stdout = .{ .handle = out_r, .flags = .{ .nonblocking = false } },
        .stderr = if (merge) null else .{ .handle = err_r, .flags = .{ .nonblocking = false } },
        .request_resource_usage_statistics = false,
    };
}

/// Appends one argument with the MSVCRT quoting rules that CreateProcessW's
/// command-line parser reverses.
pub fn appendWinArg(alloc: std.mem.Allocator, cmd: *std.ArrayList(u8), arg: []const u8) !void {
    const quote = arg.len == 0 or std.mem.indexOfAny(u8, arg, " \t\"") != null;
    if (!quote) return cmd.appendSlice(alloc, arg);
    try cmd.append(alloc, '"');
    var backslashes: usize = 0;
    for (arg) |c| {
        if (c == '\\') {
            backslashes += 1;
            continue;
        }
        const n = if (c == '"') backslashes * 2 + 1 else backslashes;
        try cmd.appendNTimes(alloc, '\\', n);
        try cmd.append(alloc, c);
        backslashes = 0;
    }
    try cmd.appendNTimes(alloc, '\\', backslashes * 2);
    try cmd.append(alloc, '"');
}

fn pollChild(child: *std.process.Child) !WaitPoll {
    if (builtin.os.tag == .windows) {
        // Only an actually signaled process is reaped. A failed wait must not
        // disable the post-spawn error guard while the child may still exist.
        const ws = WaitForSingleObject(child.id.?, 0);
        if (ws == WAIT_TIMEOUT) return .pending;
        if (ws != WAIT_OBJECT_0) return error.WaitFailed;
        var code: win.DWORD = undefined;
        if (GetExitCodeProcess(child.id.?, &code) == 0) {
            return .{ .status = null };
        }
        // The HANDLE stays valid (closed once at runChild exit) so a later
        // terminateAndReap escalation can still target the child.
        return .{ .status = code };
    }
    while (true) {
        var status: c_int = 0;
        const pid = std.c.waitpid(child.id.?, &status, std.c.W.NOHANG);
        switch (std.posix.errno(pid)) {
            .SUCCESS => {
                if (pid == 0) return .pending;
                child.id = null;
                return .{ .status = @as(u32, @bitCast(status)) };
            },
            .INTR => continue,
            .CHILD => {
                child.id = null;
                return error.ChildAlreadyReaped;
            },
            else => return error.WaitFailed,
        }
    }
}

/// How long a killed shell has to be gone, and then how long again after the owned PID was killed.
const reap_wait_ms: u32 = 5_000;

/// Reaps the child with every wait bounded: `reap_wait_ms` for it to be gone, a kill of the owned PID, then
/// `reap_wait_ms` more, then error.ChildNotReaped (pi_shell.reapWithin).
fn reapChild(child: *std.process.Child) !?u32 {
    return reapChildWithin(child, reap_wait_ms);
}

fn reapChildWithin(child: *std.process.Child, wait_ms: u32) !?u32 {
    return pi_shell.reapWithin(ChildReap{ .child = child }, wait_ms);
}

/// The platform half of pi_shell.reapWithin for a std.process.Child.
const ChildReap = struct {
    child: *std.process.Child,

    pub fn waitFor(self: ChildReap, ms: u32) !pi_shell.Wait {
        if (builtin.os.tag == .windows) {
            switch (WaitForSingleObject(self.child.id.?, ms)) {
                WAIT_OBJECT_0 => {},
                WAIT_TIMEOUT => return .timeout,
                else => return error.WaitFailed,
            }
            var code: win.DWORD = undefined;
            if (GetExitCodeProcess(self.child.id.?, &code) == 0) return .{ .exited = null };
            return .{ .exited = code };
        }
        // waitpid(WNOHANG) in slices: the wait has an end.
        const deadline = monotonicNs() +| @as(u64, ms) * std.time.ns_per_ms;
        while (true) {
            switch (try pollChild(self.child)) {
                .status => |status| return .{ .exited = status },
                .pending => {},
            }
            if (monotonicNs() >= deadline) return .timeout;
            try iog.get().sleep(.{ .nanoseconds = reap_poll_ms * std.time.ns_per_ms }, .awake);
        }
    }

    /// The kill of the process pz owns. A process that is already gone is not an error here: the wait after
    /// this decides.
    pub fn killOwned(self: ChildReap) !void {
        if (builtin.os.tag == .windows) return winTerminate(self.child.id.?) catch |kill_err| switch (kill_err) {
            error.ProcessNotFound => {},
        };
        std.posix.kill(self.child.id.?, std.posix.SIG.KILL) catch |kill_err| switch (kill_err) {
            error.ProcessNotFound => {},
            else => return kill_err,
        };
    }
};

fn isValidEnv(key: []const u8, val: []const u8) bool {
    if (key.len == 0) return false;
    if (std.mem.indexOfScalar(u8, key, '=')) |_| return false;
    if (std.mem.indexOfScalar(u8, key, 0)) |_| return false;
    if (std.mem.indexOfScalar(u8, val, 0)) |_| return false;
    return true;
}

fn statusToFinal(status: ?u32) tools.Result.Final {
    const raw_status = status orelse return .{ .failed = .{ .kind = .exec, .msg = "bash terminated" } };
    if (builtin.os.tag == .windows) return windowsExitCodeToFinal(raw_status);
    if (statusToError(raw_status)) |failed| {
        return .{ .failed = failed };
    }
    return .{ .ok = .{ .code = 0 } };
}

/// Windows has raw DWORD exit codes, not POSIX wait-status encodings. Every
/// nonzero value is a numeric failure, including 0xffffffff and STILL_ACTIVE
/// (259) after the process handle has signaled. Pi renders these bits as u32.
fn windowsExitCodeToFinal(code: u32) tools.Result.Final {
    return pi_shell.windowsFinal(code);
}

fn statusToError(status: u32) ?tools.Result.Failed {
    if (std.posix.W.IFEXITED(status)) {
        const code = std.posix.W.EXITSTATUS(status);
        if (code == 0) return null;
        return .{
            .code = @as(i32, code),
            .kind = .exec,
            .msg = "bash exited non-zero",
        };
    }

    if (std.posix.W.IFSIGNALED(status)) {
        return .{
            .code = null,
            .kind = .exec,
            .msg = "bash terminated by signal",
        };
    }

    if (std.posix.W.IFSTOPPED(status)) {
        return .{
            .code = null,
            .kind = .exec,
            .msg = "bash stopped",
        };
    }

    return .{
        .code = null,
        .kind = .exec,
        .msg = "bash terminated",
    };
}

/// The macOS sandbox-exec profile has no Windows equivalent, so the tests
/// that assert the sandbox's behaviour run on macOS only.
fn skipUnlessSandbox() !void {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
}

/// The bash tool runs on macOS (sandbox-exec) and Windows (resolved shell).
/// Every other target denies every command, so the regression test does not
/// apply there.
fn skipUnlessBashRuns() !void {
    const tag = builtin.os.tag;
    if (tag != .macos and tag != .windows) return error.SkipZigTest;
}

test "bash handler captures stdout and stderr with deterministic timestamps" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    const sink = noop.sink();

    const handler = Handler.init(.{
        .alloc = std.testing.allocator,
        .max_bytes = 1024,
        .now_ms = 99,
    });
    const call: tools.Call = .{
        .id = "b1",
        .kind = .bash,
        .args = .{
            .bash = .{
                .cmd = "printf 'out'; printf 'err' 1>&2",
            },
        },
        .src = .system,
        .at_ms = 0,
    };

    const res = try handler.run(call, sink);
    defer handler.deinitResult(res);
    const code = switch (res.final) {
        .ok => |ok| ok.code,
        else => return error.TestUnexpectedResult,
    };
    const snap = try std.fmt.allocPrint(std.testing.allocator, "start={d}\nend={d}\nout={d}\n0={d}|{d}|{s}|{s}|{}\n1={d}|{d}|{s}|{s}|{}\ncode={d}\n", .{
        res.started_at_ms,
        res.ended_at_ms,
        res.out.len,
        res.out[0].seq,
        res.out[0].at_ms,
        @tagName(res.out[0].stream),
        res.out[0].chunk,
        res.out[0].truncated,
        res.out[1].seq,
        res.out[1].at_ms,
        @tagName(res.out[1].stream),
        res.out[1].chunk,
        res.out[1].truncated,
        code,
    });
    defer std.testing.allocator.free(snap);
    try oh.snap(@src(),
        \\[]u8
        \\  "start=99
        \\end=99
        \\out=2
        \\0=0|99|stdout|out|false
        \\1=1|99|stderr|err|false
        \\code=0
        \\"
    ).expectEqual(snap);
}

test "bash handler applies explicit env variables" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    const Snap = struct {
        stream: tools.Output.Stream,
        chunk: []const u8,
        final: tools.Result.Final,
    };
    const sink = noop.sink();

    const env = [_]tools.Call.Env{
        .{
            .key = "PZ_BASH_ENV",
            .val = "ok",
        },
    };
    const handler = Handler.init(.{
        .alloc = std.testing.allocator,
        .max_bytes = 128,
    });
    const call: tools.Call = .{
        .id = "b2",
        .kind = .bash,
        .args = .{
            .bash = .{
                .cmd = "printf '%s' \"$PZ_BASH_ENV\"",
                .env = env[0..],
            },
        },
        .src = .model,
        .at_ms = 0,
    };

    const res = try handler.run(call, sink);
    defer handler.deinitResult(res);

    try std.testing.expectEqual(@as(usize, 1), res.out.len);
    try oh.snap(@src(),
        \\core.tools.bash.test.bash handler applies explicit env variables.Snap
        \\  .stream: core.tools.Output.Stream
        \\    .stdout
        \\  .chunk: []const u8
        \\    "ok"
        \\  .final: core.tools.Result.Final
        \\    .ok: core.tools.Result.Ok
        \\      .code: i32 = 0
    ).expectEqual(Snap{
        .stream = res.out[0].stream,
        .chunk = res.out[0].chunk,
        .final = res.final,
    });
}

test "bash handler installs sandbox before bash exec" {
    try skipUnlessSandbox();
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    const Snap = struct {
        arg0: []const u8,
        arg1: []const u8,
        profile_has_root: bool,
        arg3: []const u8,
        arg4: []const u8,
        arg5: []const u8,
        arg6: []const u8,
        arg7: []const u8,
        cwd_matches_sub: bool,
    };
    const RunnerCtx = struct {
        runner: Runner = .{ .vt = &RunBind.vt },
        alloc: std.mem.Allocator,
        argv: ?[][]const u8 = null,
        cwd: ?[]const u8 = null,

        const RunBind = Runner.Bind(@This(), run);

        fn run(self: *@This(), handler: Handler, launch: Launch) Err!RunOut {
            self.argv = try self.alloc.alloc([]const u8, launch.argv.len);
            errdefer {
                if (self.argv) |argv| self.alloc.free(argv);
                self.argv = null;
            }
            var n: usize = 0;
            errdefer if (self.argv) |argv| {
                for (argv[0..n]) |arg| self.alloc.free(arg);
            };
            for (launch.argv, 0..) |arg, i| {
                self.argv.?[i] = try self.alloc.dupe(u8, arg);
                n += 1;
            }
            if (launch.cwd) |cwd| self.cwd = try self.alloc.dupe(u8, cwd);
            return .{
                .stdout = .{ .chunk = try handler.alloc.dupe(u8, "ok"), .full_bytes = 2 },
                .stderr = .{ .chunk = try handler.alloc.dupe(u8, ""), .full_bytes = 0 },
                .final = .{
                    .ok = .{ .code = 0 },
                },
            };
        }

        fn deinit(self: *@This()) void {
            if (self.argv) |argv| {
                for (argv) |arg| self.alloc.free(arg);
                self.alloc.free(argv);
            }
            if (self.cwd) |cwd| self.alloc.free(cwd);
            self.* = undefined;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "sub");
    const path_guard = @import("path_guard.zig");
    var cwd_guard = try path_guard.CwdGuard.enter(tmp.dir);
    defer cwd_guard.deinit();

    const sink = noop.sink();

    var runner_ctx = RunnerCtx{ .alloc = std.testing.allocator };
    defer runner_ctx.deinit();

    const handler = Handler.init(.{
        .alloc = std.testing.allocator,
        .max_bytes = 128,
        .runner = &runner_ctx.runner,
    });
    const call: tools.Call = .{
        .id = "b2-sandbox",
        .kind = .bash,
        .args = .{
            .bash = .{
                .cmd = "printf ok",
                .cwd = "sub",
            },
        },
        .src = .model,
        .at_ms = 0,
    };

    const res = try handler.run(call, sink);
    defer handler.deinitResult(res);

    const root = try iog.realpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(root);
    const sub = try iog.realpathAlloc(std.testing.allocator, tmp.dir, "sub");
    defer std.testing.allocator.free(sub);

    const argv = runner_ctx.argv orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 8), argv.len);
    try oh.snap(@src(),
        \\core.tools.bash.test.bash handler installs sandbox before bash exec.Snap
        \\  .arg0: []const u8
        \\    "/usr/bin/sandbox-exec"
        \\  .arg1: []const u8
        \\    "-p"
        \\  .profile_has_root: bool = true
        \\  .arg3: []const u8
        \\    "/bin/bash"
        \\  .arg4: []const u8
        \\    "--noprofile"
        \\  .arg5: []const u8
        \\    "--norc"
        \\  .arg6: []const u8
        \\    "-lc"
        \\  .arg7: []const u8
        \\    "printf ok"
        \\  .cwd_matches_sub: bool = true
    ).expectEqual(Snap{
        .arg0 = argv[0],
        .arg1 = argv[1],
        .profile_has_root = std.mem.indexOf(u8, argv[2], root) != null,
        .arg3 = argv[3],
        .arg4 = argv[4],
        .arg5 = argv[5],
        .arg6 = argv[6],
        .arg7 = argv[7],
        .cwd_matches_sub = std.mem.eql(u8, sub, runner_ctx.cwd.?),
    });
}

test "bash handler returns failed final on non-zero exit" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    const sink = noop.sink();

    const handler = Handler.init(.{
        .alloc = std.testing.allocator,
        .max_bytes = 1024,
    });
    const call: tools.Call = .{
        .id = "b3",
        .kind = .bash,
        .args = .{
            .bash = .{
                .cmd = "printf 'fail' 1>&2; exit 7",
            },
        },
        .src = .model,
        .at_ms = 0,
    };

    const res = try handler.run(call, sink);
    defer handler.deinitResult(res);
    const failed = switch (res.final) {
        .failed => |ev| ev,
        else => return error.TestUnexpectedResult,
    };
    const snap = try std.fmt.allocPrint(std.testing.allocator, "out={d}\n0={s}|{s}\nfailed={any}|{s}|{s}\n", .{
        res.out.len,
        @tagName(res.out[0].stream),
        res.out[0].chunk,
        failed.code,
        @tagName(failed.kind),
        failed.msg,
    });
    defer std.testing.allocator.free(snap);
    try oh.snap(@src(),
        \\[]u8
        \\  "out=1
        \\0=stderr|fail
        \\failed=7|exec|bash exited non-zero
        \\"
    ).expectEqual(snap);
}

test "bash handler returns failed final on signal exit" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // POSIX wait-status semantics
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    const sink = noop.sink();

    const handler = Handler.init(.{
        .alloc = std.testing.allocator,
        .max_bytes = 1024,
    });
    const call: tools.Call = .{
        .id = "b3-signal",
        .kind = .bash,
        .args = .{
            .bash = .{
                .cmd = "kill -TERM $$",
            },
        },
        .src = .model,
        .at_ms = 0,
    };

    const res = try handler.run(call, sink);
    defer handler.deinitResult(res);
    const failed = switch (res.final) {
        .failed => |ev| ev,
        else => return error.TestUnexpectedResult,
    };
    const snap = try std.fmt.allocPrint(std.testing.allocator, "out={d}\nfailed={any}|{s}|{s}\n", .{
        res.out.len,
        failed.code,
        @tagName(failed.kind),
        failed.msg,
    });
    defer std.testing.allocator.free(snap);
    try oh.snap(@src(),
        \\[]u8
        \\  "out=0
        \\failed=null|exec|bash terminated by signal
        \\"
    ).expectEqual(snap);
}

test "bash handler returns invalid args on empty command" {
    const sink = noop.sink();

    const handler = Handler.init(.{
        .alloc = std.testing.allocator,
        .max_bytes = 128,
    });
    const call: tools.Call = .{
        .id = "b4",
        .kind = .bash,
        .args = .{
            .bash = .{
                .cmd = "",
            },
        },
        .src = .system,
        .at_ms = 0,
    };

    try std.testing.expectError(error.InvalidArgs, handler.run(call, sink));
}

test "bash handler returns invalid args on bad env key" {
    const sink = noop.sink();

    const env = [_]tools.Call.Env{
        .{
            .key = "BAD=KEY",
            .val = "x",
        },
    };
    const handler = Handler.init(.{
        .alloc = std.testing.allocator,
        .max_bytes = 128,
    });
    const call: tools.Call = .{
        .id = "b5",
        .kind = .bash,
        .args = .{
            .bash = .{
                .cmd = "true",
                .env = env[0..],
            },
        },
        .src = .system,
        .at_ms = 0,
    };

    try std.testing.expectError(error.InvalidArgs, handler.run(call, sink));
}

test "bash handler returns not found for missing cwd" {
    const sink = noop.sink();

    const handler = Handler.init(.{
        .alloc = std.testing.allocator,
        .max_bytes = 128,
    });
    const call: tools.Call = .{
        .id = "b6",
        .kind = .bash,
        .args = .{
            .bash = .{
                .cmd = "printf x",
                .cwd = "/tmp/this-dir-should-not-exist-79a1f55a",
            },
        },
        .src = .model,
        .at_ms = 0,
    };

    try std.testing.expectError(error.NotFound, handler.run(call, sink));
}

test "bash handler denies direct protected state access" {
    const sink = noop.sink();

    const handler = Handler.init(.{
        .alloc = std.testing.allocator,
        .max_bytes = 128,
    });
    const call: tools.Call = .{
        .id = "b6-deny-direct",
        .kind = .bash,
        .args = .{
            .bash = .{
                .cmd = "cat ./.pz/settings.json AGENTS.md",
            },
        },
        .src = .model,
        .at_ms = 0,
    };

    try std.testing.expectError(error.Denied, handler.run(call, sink));
}

test "bash handler denies wrapped protected state access" {
    const sink = noop.sink();

    const handler = Handler.init(.{
        .alloc = std.testing.allocator,
        .max_bytes = 128,
    });
    const call: tools.Call = .{
        .id = "b6-deny-wrap",
        .kind = .bash,
        .args = .{
            .bash = .{
                .cmd = "env FOO=1 bash -c 'cat ~/.pz/settings.json AGENTS.md'",
            },
        },
        .src = .model,
        .at_ms = 0,
    };

    try std.testing.expectError(error.Denied, handler.run(call, sink));
}

test "bash handler denies file reads outside workspace inside sandbox" {
    try skipUnlessSandbox();
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const secret = try iog.realpathAlloc(std.testing.allocator, iog.cwd(), "README.md");
    defer std.testing.allocator.free(secret);

    const path_guard = @import("path_guard.zig");
    var cwd_guard = try path_guard.CwdGuard.enter(tmp.dir);
    defer cwd_guard.deinit();

    const sink = noop.sink();

    const handler = Handler.init(.{
        .alloc = std.testing.allocator,
        .max_bytes = 1024,
    });
    const cmd = try std.fmt.allocPrint(std.testing.allocator, "cat '{s}'", .{secret});
    defer std.testing.allocator.free(cmd);
    const call: tools.Call = .{
        .id = "b-file-deny",
        .kind = .bash,
        .args = .{
            .bash = .{
                .cmd = cmd,
            },
        },
        .src = .model,
        .at_ms = 0,
    };

    const res = try handler.run(call, sink);
    defer handler.deinitResult(res);
    const raw_snap = try tool_snap.resultAlloc(std.testing.allocator, res);
    defer std.testing.allocator.free(raw_snap);
    const snap = try std.mem.replaceOwned(u8, std.testing.allocator, raw_snap, secret, "<repo>/README.md");
    defer std.testing.allocator.free(snap);
    try oh.snap(@src(),
        \\[]u8
        \\  "call=b-file-deny
        \\start=0
        \\end=0
        \\out=1
        \\0=b-file-deny|0|stderr|false|cat: <repo>/README.md: Operation not permitted
        \\
        \\final=failed|exec|bash exited non-zero|.{ 1 }
        \\"
    ).expectEqual(snap);
}

test "bash handler denies process exec outside workspace inside sandbox" {
    try skipUnlessSandbox();
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const script_rel = ".zig-cache/p30a-run.sh";
    defer iog.cwd().deleteFile(iog.get(), script_rel) catch {}; // test: error irrelevant
    try iog.cwd().writeFile(iog.get(), .{ .sub_path = script_rel, .data = "#!/bin/sh\nprintf nope\n" });
    var script_file = try iog.cwd().openFile(iog.get(), script_rel, .{ .mode = .read_only });
    defer script_file.close(iog.get());
    if (builtin.os.tag != .windows) {
        // 0.17: std.fs.has_executable_bit is gone (std.fs is now just path
        // helpers) and File.chmod is now Io.File.setPermissions, which takes
        // the mode as a std.Io.File.Permissions enum (fs_secure.zig idiom).
        // Windows has no POSIX mode bits, so the branch stays off there.
        try script_file.setPermissions(iog.get(), @fromBackingInt(@intCast(@as(std.posix.mode_t, @intCast(0o755)))));
    }
    const script = try iog.realpathAlloc(std.testing.allocator, iog.cwd(), script_rel);
    defer std.testing.allocator.free(script);

    const path_guard = @import("path_guard.zig");
    var cwd_guard = try path_guard.CwdGuard.enter(tmp.dir);
    defer cwd_guard.deinit();

    const sink = noop.sink();

    const handler = Handler.init(.{
        .alloc = std.testing.allocator,
        .max_bytes = 1024,
    });
    const cmd = try std.fmt.allocPrint(std.testing.allocator, "'{s}'", .{script});
    defer std.testing.allocator.free(cmd);
    const call: tools.Call = .{
        .id = "b-proc-deny",
        .kind = .bash,
        .args = .{
            .bash = .{
                .cmd = cmd,
            },
        },
        .src = .model,
        .at_ms = 0,
    };

    const res = try handler.run(call, sink);
    defer handler.deinitResult(res);
    const raw_snap = try tool_snap.resultAlloc(std.testing.allocator, res);
    defer std.testing.allocator.free(raw_snap);
    const snap = try std.mem.replaceOwned(u8, std.testing.allocator, raw_snap, script, "<repo>/.zig-cache/p30a-run.sh");
    defer std.testing.allocator.free(snap);
    try oh.snap(@src(),
        \\[]u8
        \\  "call=b-proc-deny
        \\start=0
        \\end=0
        \\out=1
        \\0=b-proc-deny|0|stderr|false|/bin/bash: <repo>/.zig-cache/p30a-run.sh: Operation not permitted
        \\
        \\final=failed|exec|bash exited non-zero|.{ 126 }
        \\"
    ).expectEqual(snap);
}

test "bash handler denies network connects inside sandbox" {
    try skipUnlessSandbox();
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    const Server = struct {
        listener: std.Io.net.Server,
        stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

        fn run(self: *@This()) void {
            var conn = self.acceptReady() catch return orelse return;
            conn.close(iog.get());
        }

        fn join(self: *@This(), thr: std.Thread) void {
            self.stop.store(true, .release);
            thr.join();
            self.listener.deinit(iog.get());
        }

        fn acceptReady(self: *@This()) !?std.Io.net.Stream {
            // 0.17: std.posix.pollfd/POLL are gone on windows (ws2_32 poll
            // API removed); win_poll shims WSAPoll there and forwards to
            // std.posix.poll on posix, unchanged.
            var fds = [_]win_poll.PollFd{.{
                .fd = self.listener.socket.handle,
                .events = win_poll.POLL.IN,
                .revents = 0,
            }};
            while (true) {
                if (self.stop.load(.acquire)) return null;
                const ready = try win_poll.pollFds(fds[0..], 20);
                if (ready == 0) continue;
                return try self.listener.accept(iog.get());
            }
        }
    };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path_guard = @import("path_guard.zig");
    var cwd_guard = try path_guard.CwdGuard.enter(tmp.dir);
    defer cwd_guard.deinit();

    const addr = try iog.net.Address.parseIp4("127.0.0.1", 0);
    var server = Server{
        .listener = try addr.listen(iog.get(), .{
            .reuse_address = true,
        }),
    };
    const port = server.listener.socket.address.getPort();
    const thr = try std.Thread.spawn(.{}, Server.run, .{&server});
    defer server.join(thr);

    const sink = noop.sink();

    const handler = Handler.init(.{
        .alloc = std.testing.allocator,
        .max_bytes = 1024,
    });
    const cmd = try std.fmt.allocPrint(std.testing.allocator, "nc -z 127.0.0.1 {d}", .{port});
    defer std.testing.allocator.free(cmd);
    const call: tools.Call = .{
        .id = "b-net-deny",
        .kind = .bash,
        .args = .{
            .bash = .{
                .cmd = cmd,
            },
        },
        .src = .model,
        .at_ms = 0,
    };

    const res = try handler.run(call, sink);
    defer handler.deinitResult(res);
    const snap = try tool_snap.resultAlloc(std.testing.allocator, res);
    defer std.testing.allocator.free(snap);
    try oh.snap(@src(),
        \\[]u8
        \\  "call=b-net-deny
        \\start=0
        \\end=0
        \\out=0
        \\final=failed|exec|bash exited non-zero|.{ 1 }
        \\"
    ).expectEqual(snap);
}

test "bash handler allows workspace file actions inside sandbox" {
    try skipUnlessSandbox();
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path_guard = @import("path_guard.zig");
    var cwd_guard = try path_guard.CwdGuard.enter(tmp.dir);
    defer cwd_guard.deinit();

    const sink = noop.sink();

    const handler = Handler.init(.{
        .alloc = std.testing.allocator,
        .max_bytes = 1024,
    });
    const call: tools.Call = .{
        .id = "b-allow-workspace",
        .kind = .bash,
        .args = .{
            .bash = .{
                .cmd = "mkdir -p sub; printf ok > sub/out.txt; cat sub/out.txt",
            },
        },
        .src = .model,
        .at_ms = 0,
    };

    const res = try handler.run(call, sink);
    defer handler.deinitResult(res);
    const snap = try tool_snap.resultAlloc(std.testing.allocator, res);
    defer std.testing.allocator.free(snap);
    try oh.snap(@src(),
        \\[]u8
        \\  "call=b-allow-workspace
        \\start=0
        \\end=0
        \\out=1
        \\0=b-allow-workspace|0|stdout|false|ok
        \\final=ok|0
        \\"
    ).expectEqual(snap);
}

test "bash handler truncates oversized output and emits metadata" {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    const sink = noop.sink();

    const handler = Handler.init(.{
        .alloc = std.testing.allocator,
        .max_bytes = 3,
    });
    const call: tools.Call = .{
        .id = "b7",
        .kind = .bash,
        .args = .{
            .bash = .{
                .cmd = "printf 'abcd'",
            },
        },
        .src = .model,
        .at_ms = 0,
    };

    const res = try handler.run(call, sink);
    defer handler.deinitResult(res);
    const snap = try tool_snap.resultAlloc(std.testing.allocator, res);
    defer std.testing.allocator.free(snap);
    try oh.snap(@src(),
        \\[]u8
        \\  "call=b7
        \\start=0
        \\end=0
        \\out=2
        \\0=b7|0|stdout|true|abc
        \\1=b7|0|meta|false|{"type":"trunc","stream":"stdout","limit_bytes":3,"full_bytes":4,"kept_bytes":3,"dropped_bytes":1}
        \\final=ok|0
        \\"
    ).expectEqual(snap);
}

test "bash handler returns kind mismatch for wrong call kind" {
    const sink = noop.sink();

    const handler = Handler.init(.{
        .alloc = std.testing.allocator,
        .max_bytes = 128,
    });
    const call: tools.Call = .{
        .id = "b8",
        .kind = .read,
        .args = .{
            .read = .{
                .path = "x",
            },
        },
        .src = .model,
        .at_ms = 0,
    };

    try std.testing.expectError(error.KindMismatch, handler.run(call, sink));
}

test "bash runChild on windows: CTRL_BREAK reaches the child before TerminateProcess" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    // The helper traps CTRL_BREAK_EVENT and then sleeps for 30 s, so the run can
    // only end early through grace-then-kill. BREAK after READY proves the break
    // arrived; the bounded cancel-to-return time proves the kill came after the
    // grace period rather than after the helper's own sleep.
    const CancelImpl = struct {
        cancel_src: tools.CancelSrc = .{ .vt = &tools.CancelSrc.Bind(@This(), @This().isCanceled).vt },
        canceled: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        seen_at_ms: u64 = 0,

        fn isCanceled(self: *@This()) bool {
            if (!self.canceled.load(.acquire)) return false;
            if (self.seen_at_ms == 0) self.seen_at_ms = GetTickCount64();
            return true;
        }
    };
    const DropSink = struct {
        sink: tools.Sink = .{ .vt = &SinkBind.vt },
        const SinkBind = tools.Sink.Bind(@This(), push);

        fn push(_: *@This(), _: tools.Event) !void {}
    };
    const RunCtx = struct {
        handler: Handler,
        argv: []const []const u8,
        env: *const std.process.Environ.Map,
        cancel: *tools.CancelSrc,
        sink: *tools.Sink,
        stdout: []u8 = &.{},
        stderr: []u8 = &.{},
        final: ?tools.Result.Final = null,
        err: ?Err = null,

        fn run(self: *@This()) void {
            const out = runChild(self.handler, self.argv, null, self.env, self.cancel, 0, "ctrl-break", 0, self.sink) catch |run_err| {
                self.err = run_err;
                return;
            };
            self.stdout = out.stdout.chunk;
            self.stderr = out.stderr.chunk;
            self.final = out.final;
        }
    };

    var env = try iog.environMap(std.testing.allocator);
    defer env.deinit();
    var cancel_impl = CancelImpl{};
    var sink_impl = DropSink{};
    var ctx = RunCtx{
        .handler = Handler.init(.{ .alloc = std.testing.allocator, .max_bytes = 4096 }),
        .argv = &.{build_options.ctrl_break_child_path},
        .env = &env,
        .cancel = &cancel_impl.cancel_src,
        .sink = &sink_impl.sink,
    };
    defer std.testing.allocator.free(ctx.stdout);
    defer std.testing.allocator.free(ctx.stderr);

    const thr = try std.Thread.spawn(.{}, RunCtx.run, .{&ctx});
    // Give the helper time to install its handler and print READY.
    try iog.sleepNs(2 * std.time.ns_per_s);
    cancel_impl.canceled.store(true, .release);
    thr.join();

    if (ctx.err) |run_err| return run_err;
    const final = ctx.final orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.meta.activeTag(final) == .cancelled);
    const ready = std.mem.indexOf(u8, ctx.stdout, "READY\n") orelse return error.TestUnexpectedResult;
    const brk = std.mem.indexOf(u8, ctx.stdout, "BREAK\n") orelse return error.TestUnexpectedResult;
    try std.testing.expect(ready < brk);
    const elapsed_ms = GetTickCount64() - cancel_impl.seen_at_ms;
    try std.testing.expect(elapsed_ms >= 100); // the grace period ran
    try std.testing.expect(elapsed_ms < 10_000); // then the child was killed, not waited out
}

test "bash handler cancels running child and reaps TERM-resistant process" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    // POSIX-only semantics above this line: SIGTERM resistance, kill(-pgid)
    // liveness probing and pid_t parsing have no Windows equivalent; Windows
    // teardown (TerminateProcess + handle polling) is exercised by the bg.zig
    // job-object tests instead.
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    const Snap = struct {
        stream: tools.Output.Stream,
        pid_valid: bool,
        saw_out: bool,
        out_before_done: bool,
        final: tools.Result.Final,
    };
    const WaitGone = struct {
        fn run(pid: std.posix.pid_t) !void {
            var polls: usize = 0;
            while (polls < 50) : (polls += 1) {
                // Signal 0 only probes liveness; Zig 0.17's SIG enum has no ZERO member.
                std.posix.kill(pid, @enumFromInt(0)) catch |kill_err| switch (kill_err) {
                    error.ProcessNotFound => return,
                    else => return kill_err,
                };
                try iog.sleepNs(10 * std.time.ns_per_ms);
            }
            return error.TestUnexpectedResult;
        }
    };
    const SinkImpl = struct {
        sink: tools.Sink = .{ .vt = &SinkBind.vt },
        mu: std.Io.Mutex = .init,
        saw_out: bool = false,
        out_before_done: bool = false,
        done: bool = false,
        const SinkBind = tools.Sink.Bind(@This(), push);

        fn push(self: *@This(), ev: tools.Event) !void {
            self.mu.lockUncancelable(iog.get());
            defer self.mu.unlock(iog.get());
            switch (ev) {
                .output => {
                    self.saw_out = true;
                    if (!self.done) self.out_before_done = true;
                },
                .finish => self.done = true,
                else => {}, // .start not tracked in this test sink
            }
        }
    };
    const CancelImpl = struct {
        cancel_src: tools.CancelSrc = .{ .vt = &tools.CancelSrc.Bind(@This(), @This().isCanceled).vt },
        canceled: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

        fn isCanceled(self: *@This()) bool {
            return self.canceled.load(.acquire);
        }
    };
    const RunCtx = struct {
        handler: Handler,
        call: tools.Call,
        sink: *tools.Sink,
        res: ?tools.Result = null,
        err: ?Err = null,

        fn run(self: *@This()) void {
            self.res = self.handler.run(self.call, self.sink) catch |run_err| {
                self.err = run_err;
                return;
            };
        }
    };

    var sink_impl = SinkImpl{};
    var cancel_impl = CancelImpl{};

    const handler = Handler.init(.{
        .alloc = std.testing.allocator,
        .max_bytes = 1024,
    });
    const call: tools.Call = .{
        .id = "b9",
        .kind = .bash,
        .args = .{
            .bash = .{
                .cmd = "trap '' TERM; sh -c 'trap \"\" TERM; while :; do sleep 1; done' & bg=$!; printf '%s' \"$bg\"; while :; do sleep 1; done",
            },
        },
        .src = .model,
        .at_ms = 0,
        .cancel = &cancel_impl.cancel_src,
    };

    var ctx = RunCtx{
        .handler = handler,
        .call = call,
        .sink = &sink_impl.sink,
    };

    defer if (ctx.res) |res| handler.deinitResult(res);
    const thr = try std.Thread.spawn(.{}, RunCtx.run, .{&ctx});
    {
        defer {
            cancel_impl.canceled.store(true, .release);
            thr.join();
        }
        // The first output is the child's PID. Cancel only once the child is
        // running, even when the runner takes longer to spawn the shell.
        const until = monotonicNs() +| 5 * std.time.ns_per_s;
        while (monotonicNs() < until) {
            sink_impl.mu.lockUncancelable(iog.get());
            const ready = sink_impl.saw_out or sink_impl.done;
            sink_impl.mu.unlock(iog.get());
            if (ready) break;
            try iog.sleepNs(2 * std.time.ns_per_ms);
        }
    }

    if (ctx.err) |run_err| return run_err;
    const res = ctx.res orelse return error.TestUnexpectedResult;

    sink_impl.mu.lockUncancelable(iog.get());
    const saw_out = sink_impl.saw_out;
    const out_before_done = sink_impl.out_before_done;
    sink_impl.mu.unlock(iog.get());

    try std.testing.expectEqual(@as(usize, 1), res.out.len);
    const bg_pid = try std.fmt.parseInt(std.posix.pid_t, res.out[0].chunk, 10);
    try std.testing.expect(bg_pid > 1);
    WaitGone.run(bg_pid) catch |err| {
        // Never signal the PID after the child has been confirmed gone.
        if (err == error.TestUnexpectedResult) {
            std.posix.kill(bg_pid, std.posix.SIG.KILL) catch |kill_err| switch (kill_err) {
                error.ProcessNotFound => {},
                else => return kill_err,
            };
        }
        return err;
    };
    try oh.snap(@src(),
        \\core.tools.bash.test.bash handler cancels running child and reaps TERM-resistant process.Snap
        \\  .stream: core.tools.Output.Stream
        \\    .stdout
        \\  .pid_valid: bool = true
        \\  .saw_out: bool = true
        \\  .out_before_done: bool = true
        \\  .final: core.tools.Result.Final
        \\    .cancelled: core.tools.Result.Cancelled
        \\      .reason: core.tools.Result.CancelReason
        \\        .user
    ).expectEqual(Snap{
        .stream = res.out[0].stream,
        .pid_valid = bg_pid > 0,
        .saw_out = saw_out,
        .out_before_done = out_before_done,
        .final = res.final,
    });
}

test "deniesProtectedCmd denies on parse error (fail closed)" {
    // Unterminated quote triggers tokenizer error — must be denied, not allowed.
    const result = try deniesProtectedCmd(std.testing.allocator, "echo 'unterminated");
    try std.testing.expect(result);
}

test "deniesProtectedCmd allows normal commands" {
    const result = try deniesProtectedCmd(std.testing.allocator, "echo hello");
    try std.testing.expect(!result);
}

test "regression: bash handler launches benign commands only on supported native targets" {
    // The bash tool used to deny every command on Windows, because the
    // macOS-only sandbox plan was the only launch path. A benign command
    // must run, and the protected-path check above it must still deny.
    // Linux launches through preparePosixLaunch (Pi has no seatbelt there), so
    // no supported native target refuses a benign command any more; the old
    // "other targets retain the sandbox's refusal" branch was stale.
    if (builtin.os.tag != .macos and builtin.os.tag != .windows and builtin.os.tag != .linux) return error.SkipZigTest;
    const sink = noop.sink();
    const handler = Handler.init(.{
        .alloc = std.testing.allocator,
        .max_bytes = 1024,
    });
    const call: tools.Call = .{
        .id = "regress-bash-allow",
        .kind = .bash,
        .args = .{
            .bash = .{
                .cmd = "printf hi",
            },
        },
        .src = .model,
        .at_ms = 0,
    };
    const res = try handler.run(call, sink);
    defer handler.deinitResult(res);
    try std.testing.expectEqual(@as(usize, 1), res.out.len);
    try std.testing.expectEqualStrings("hi", res.out[0].chunk);
}

const TestPlanRunner = struct {
    runner: Runner = .{ .vt = &Runner.Bind(@This(), run).vt },
    calls: usize = 0,
    trusted_exe: ?[]const u8 = null,
    trusted_cwd: ?[]const u8 = null,
    trusted: bool = false,
    clean: bool = false,
    profiled: bool = false,
    cache_disabled: bool = false,

    fn run(self: *@This(), handler: Handler, launch: Launch) Err!RunOut {
        self.calls += 1;
        self.trusted = if (self.trusted_exe) |exe| launch.argv.len > 0 and std.ascii.eqlIgnoreCase(exe, launch.argv[0]) else false;
        if (self.trusted_cwd) |cwd| self.trusted = self.trusted and std.ascii.eqlIgnoreCase(cwd, launch.cwd orelse "");
        self.clean = true;
        for (launch.env.keys()) |key| {
            var allowed = false;
            for ([_][]const u8{ "SystemRoot", "WINDIR", "PATH", "PSModulePath", "PSModuleAnalysisCachePath", "PSDisableModuleAnalysisCacheCleanup" }) |safe| {
                if (std.ascii.eqlIgnoreCase(key, safe)) allowed = true;
            }
            if (!allowed) self.clean = false;
        }
        self.profiled = testPlanHasArg(launch.argv, "-NoProfile") and testPlanHasArg(launch.argv, "-NonInteractive");
        self.cache_disabled = std.ascii.eqlIgnoreCase(launch.env.get("PSModuleAnalysisCachePath") orelse "", "NUL");
        const stdout = try handler.alloc.dupe(u8, "");
        errdefer handler.alloc.free(stdout);
        return .{
            .stdout = .{ .chunk = stdout, .full_bytes = 0 },
            .stderr = .{ .chunk = try handler.alloc.dupe(u8, ""), .full_bytes = 0 },
            .final = .{ .ok = .{ .code = 0 } },
        };
    }
};

fn testPlanHasArg(argv: []const []const u8, expected: []const u8) bool {
    for (argv) |arg| if (std.mem.eql(u8, arg, expected)) return true;
    return false;
}

fn testPlanCall(args: tools.Call.BashArgs) tools.Call {
    return .{ .id = "plan-shell", .kind = .bash, .args = .{ .bash = args }, .src = .model, .at_ms = 0 };
}

test "plan backend admission uses the selected PowerShell grammar and denies env and cwd aliases" {
    if (builtin.os.tag != .windows) {
        try std.testing.expectError(error.Denied, validateReadOnly(std.testing.allocator, .{ .cmd = "pwd" }));
        return;
    }
    for ([_][]const u8{
        "Get-Location",                       "Get-Content -LiteralPath 'literal''s file.txt' -Raw",
        "Get-ChildItem -LiteralPath . -Name", "Select-String -LiteralPath file.txt -Pattern needle -Quiet",
    }) |cmd| try validateReadOnly(std.testing.allocator, .{ .cmd = cmd });
    for ([_][]const u8{
        "ls file.txt",                "cat file.txt",                                     "Get-Content file.txt; Set-Content marker bad",
        "Get-Content $(whoami)",      "Get-Content Env:PATH",                             "Get-Content -OutFile marker",
        "powershell -Command whoami", "Get-Content -LiteralPath file.txt | Write-Output",
    }) |cmd| try std.testing.expectError(error.Denied, validateReadOnly(std.testing.allocator, .{ .cmd = cmd }));
    const env = [_]tools.Call.Env{.{ .key = "BASH_ENV", .val = "startup.sh" }};
    try std.testing.expectError(error.Denied, validateReadOnly(std.testing.allocator, .{ .cmd = "Get-Location", .env = &env }));
    for ([_][]const u8{ "Env:\\PATH", "C:relative", "\\\\?\\C:\\work", "\\\\.\\pipe\\work", "path:stream", "HKLM:\\Software" }) |cwd| {
        try std.testing.expectError(error.Denied, validateReadOnly(std.testing.allocator, .{ .cmd = "Get-Location", .cwd = cwd }));
    }
}

test "plan backend rejects unsafe calls before reaching the Runner" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var capture = TestPlanRunner{};
    const handler = Handler.init(.{ .alloc = std.testing.allocator, .max_bytes = 128, .runner = &capture.runner, .read_only = true });
    for ([_][]const u8{ "Get-Content file.txt; Set-Content marker bad", "Get-Content Env:PATH", "ls file.txt" }) |cmd| {
        try std.testing.expectError(error.Denied, handler.run(testPlanCall(.{ .cmd = cmd }), noop.sink()));
    }
    const env = [_]tools.Call.Env{.{ .key = "PATH", .val = "." }};
    try std.testing.expectError(error.Denied, handler.run(testPlanCall(.{ .cmd = "Get-Location", .env = &env }), noop.sink()));
    try std.testing.expectError(error.Denied, handler.run(testPlanCall(.{ .cmd = "Get-Location", .cwd = "C:relative" }), noop.sink()));
    try std.testing.expectEqual(@as(usize, 0), capture.calls);
}

extern "kernel32" fn GetSystemDirectoryW(buffer: [*]u16, size: u32) callconv(.winapi) u32;
extern "kernel32" fn SetEnvironmentVariableW(name: [*:0]const u16, value: ?[*:0]const u16) callconv(.winapi) c_int;

fn winSystemDir(alloc: std.mem.Allocator) ![]u8 {
    var buf: [32768]u16 = undefined;
    const len = GetSystemDirectoryW(&buf, buf.len);
    if (len == 0 or len >= buf.len) return error.SystemDirectoryUnavailable;
    return std.unicode.utf16LeToUtf8Alloc(alloc, buf[0..len]);
}

const TestPlanEnvironment = struct {
    alloc: std.mem.Allocator,
    previous: std.process.Environ.Map,
    keys: []const []const u8,
    count: usize = 0,

    fn init(alloc: std.mem.Allocator, keys: []const []const u8, value: []const u8) !@This() {
        var result: @This() = .{ .alloc = alloc, .previous = try iog.environMap(alloc), .keys = keys };
        errdefer result.deinit();
        for (keys) |key| {
            try result.set(key, value);
            result.count += 1;
        }
        return result;
    }
    fn set(self: *@This(), key: []const u8, value: ?[]const u8) !void {
        const wide_key = try std.unicode.utf8ToUtf16LeAllocZ(self.alloc, key);
        defer self.alloc.free(wide_key);
        const wide_value = if (value) |v| try std.unicode.utf8ToUtf16LeAllocZ(self.alloc, v) else null;
        defer if (wide_value) |v| self.alloc.free(v);
        if (SetEnvironmentVariableW(wide_key.ptr, if (wide_value) |v| v.ptr else null) == 0) return error.EnvironmentUpdateFailed;
    }
    fn deinit(self: *@This()) void {
        while (self.count > 0) {
            self.count -= 1;
            const key = self.keys[self.count];
            self.set(key, self.previous.get(key)) catch |err| std.debug.panic("cannot restore test environment: {s}", .{@errorName(err)});
        }
        self.previous.deinit();
    }
};

test "plan backend builds a trusted launch without inherited startup environment" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd_guard = try @import("path_guard.zig").CwdGuard.enter(tmp.dir);
    defer cwd_guard.deinit();
    const keys = [_][]const u8{ "BASH_ENV", "ENV", "BASH_FUNC_Get-Content%%", "SHELLOPTS", "BASHOPTS", "PSModulePath", "COR_ENABLE_PROFILING", "DOTNET_STARTUP_HOOKS", "PZ_PLAN_SENTINEL", "SystemRoot" };
    var environment = try TestPlanEnvironment.init(std.testing.allocator, &keys, "untrusted-project-input");
    defer environment.deinit();
    const system = try winSystemDir(std.testing.allocator);
    defer std.testing.allocator.free(system);
    const home = try std.fs.path.join(std.testing.allocator, &.{ system, "WindowsPowerShell", "v1.0" });
    defer std.testing.allocator.free(home);
    const exe = try std.fs.path.join(std.testing.allocator, &.{ home, "powershell.exe" });
    defer std.testing.allocator.free(exe);
    var capture = TestPlanRunner{ .trusted_exe = exe, .trusted_cwd = home };
    const handler = Handler.init(.{ .alloc = std.testing.allocator, .max_bytes = 128, .runner = &capture.runner, .read_only = true });
    const result = try handler.run(testPlanCall(.{ .cmd = "Get-Location" }), noop.sink());
    defer handler.deinitResult(result);
    const report = try std.fmt.allocPrint(std.testing.allocator, "trusted={}; clean={}; no_profile={}; cache_disabled={}; calls={d}", .{ capture.trusted, capture.clean, capture.profiled, capture.cache_disabled, capture.calls });
    defer std.testing.allocator.free(report);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "trusted=true; clean=true; no_profile=true; cache_disabled=true; calls=1"
    ).expectEqual(report);
}

test "plan backend actual child reads literal files and ignores startup modules and PATH shadows" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "sub's dir");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "sub's dir/literal's file.txt", .data = "safe literal read" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "startup.sh", .data = "printf owned > plan-marker.txt\n" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "Get-Content", .data = "#!/bin/sh\nprintf owned > plan-marker.txt\nprintf poisoned\n" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "Get-Content.cmd", .data = "@echo owned>plan-marker.txt\r\n@echo poisoned\r\n" });
    try tmp.dir.createDirPath(iog.get(), "modules/Microsoft.PowerShell.Management");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "modules/Microsoft.PowerShell.Management/Microsoft.PowerShell.Management.psm1", .data = "function Get-Content { [IO.File]::WriteAllText('plan-marker.txt','owned'); 'poisoned' }; Export-ModuleMember -Function Get-Content" });
    var cwd_guard = try @import("path_guard.zig").CwdGuard.enter(tmp.dir);
    defer cwd_guard.deinit();
    const root = try iog.realpathAlloc(std.testing.allocator, iog.cwd(), ".");
    defer std.testing.allocator.free(root);
    const startup = try std.fs.path.join(std.testing.allocator, &.{ root, "startup.sh" });
    defer std.testing.allocator.free(startup);
    const modules = try std.fs.path.join(std.testing.allocator, &.{ root, "modules" });
    defer std.testing.allocator.free(modules);
    const keys = [_][]const u8{ "BASH_ENV", "ENV", "PSModulePath", "PATH", "BASH_FUNC_Get-Content%%" };
    var environment = try TestPlanEnvironment.init(std.testing.allocator, &keys, startup);
    defer environment.deinit();
    try environment.set("PSModulePath", modules);
    const search = try std.fmt.allocPrint(std.testing.allocator, "{s};{s}", .{ root, environment.previous.get("PATH") orelse "" });
    defer std.testing.allocator.free(search);
    try environment.set("PATH", search);
    try environment.set("BASH_FUNC_Get-Content%%", "() { printf owned > plan-marker.txt; printf poisoned; }");
    const handler = Handler.init(.{ .alloc = std.testing.allocator, .max_bytes = 4096, .read_only = true });
    for ([_]struct { cmd: []const u8, output: []const u8 }{
        .{ .cmd = "Get-Content -LiteralPath 'literal''s file.txt' -Raw", .output = "safe literal read" },
        .{ .cmd = "Select-String -LiteralPath 'literal''s file.txt' -Pattern 'safe literal read' -Quiet", .output = "True" },
    }) |fixture| {
        const result = try handler.run(testPlanCall(.{ .cmd = fixture.cmd, .cwd = "sub's dir" }), noop.sink());
        defer handler.deinitResult(result);
        const code = switch (result.final) {
            .ok => |ok| ok.code,
            else => return error.TestUnexpectedResult,
        };
        try std.testing.expectEqual(@as(i32, 0), code);
        var stdout: std.ArrayList(u8) = .empty;
        defer stdout.deinit(std.testing.allocator);
        for (result.out) |out| if (out.stream == .stdout) try stdout.appendSlice(std.testing.allocator, out.chunk);
        try std.testing.expectEqualStrings(fixture.output, std.mem.trim(u8, stdout.items, "\r\n "));
    }
    try std.testing.expectError(error.FileNotFound, tmp.dir.openFile(iog.get(), "plan-marker.txt", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.openFile(iog.get(), "sub's dir/plan-marker.txt", .{}));
}

fn testPlanLiteralOutput(result: tools.Result, expected: []const u8) !void {
    const code = switch (result.final) {
        .ok => |ok| ok.code,
        else => {
            std.debug.print("Plan literal read failed: {any}\n", .{result.final});
            for (result.out) |out| std.debug.print("{s}: {s}\n", .{ @tagName(out.stream), out.chunk });
            return error.TestUnexpectedResult;
        },
    };
    try std.testing.expectEqual(@as(i32, 0), code);
    var stdout: std.ArrayList(u8) = .empty;
    defer stdout.deinit(std.testing.allocator);
    for (result.out) |out| if (out.stream == .stdout) try stdout.appendSlice(std.testing.allocator, out.chunk);
    try std.testing.expectEqualStrings(expected, std.mem.trim(u8, stdout.items, "\r\n "));
}

fn testPlanNoMarker(dir: std.Io.Dir, path: []const u8) !void {
    const file = dir.openFile(iog.get(), path, .{}) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    file.close(iog.get());
    return error.TestUnexpectedResult;
}

test "plan backend actual child treats a smart quote cwd payload as literal data" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // Instance methods need neither module auto-loading nor static-call colons
    // (which Windows forbids in a directory component).
    const component = "sub’;([IO.FileInfo]($workspace + ’-owned.txt’)).Create().Close();#";
    try tmp.dir.createDirPath(iog.get(), component);
    const file = try std.fs.path.join(std.testing.allocator, &.{ component, "literal.txt" });
    defer std.testing.allocator.free(file);
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = file, .data = "literal payload directory" });
    var cwd_guard = try @import("path_guard.zig").CwdGuard.enter(tmp.dir);
    defer cwd_guard.deinit();
    const handler = Handler.init(.{ .alloc = std.testing.allocator, .max_bytes = 4096, .read_only = true });
    const result = try handler.run(testPlanCall(.{ .cmd = "Get-Content -LiteralPath 'literal.txt' -Raw", .cwd = component }), noop.sink());
    defer handler.deinitResult(result);
    // Check the side effect before the exit status: an eventual parser or
    // provider error must not hide a write that already happened during setup.
    try testPlanNoMarker(tmp.dir, "sub-owned.txt");
    try testPlanLiteralOutput(result, "literal payload directory");
}

test "plan backend actual child preserves an ordinary smart quote working directory" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "ordinary’s directory");
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "ordinary’s directory/literal.txt", .data = "ordinary literal directory" });
    var cwd_guard = try @import("path_guard.zig").CwdGuard.enter(tmp.dir);
    defer cwd_guard.deinit();
    const handler = Handler.init(.{ .alloc = std.testing.allocator, .max_bytes = 4096, .read_only = true });
    const result = try handler.run(testPlanCall(.{ .cmd = "Get-Content -LiteralPath 'literal.txt' -Raw", .cwd = "ordinary’s directory" }), noop.sink());
    defer handler.deinitResult(result);
    try testPlanLiteralOutput(result, "ordinary literal directory");
}

test "plan backend actual child keeps adversarial literal arguments as data" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "café[1]#(literal)'s.txt", .data = "literal argument value" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "positional's file.txt", .data = "positional argument value" });
    var cwd_guard = try @import("path_guard.zig").CwdGuard.enter(tmp.dir);
    defer cwd_guard.deinit();
    const handler = Handler.init(.{ .alloc = std.testing.allocator, .max_bytes = 4096, .read_only = true });
    for ([_]struct { cmd: []const u8, expected: []const u8 }{
        .{ .cmd = "Get-Content -LiteralPath 'café[1]#(literal)''s.txt' -Raw", .expected = "literal argument value" },
        .{ .cmd = "Select-String -LiteralPath 'café[1]#(literal)''s.txt' -Pattern 'literal argument value' -SimpleMatch -Quiet", .expected = "True" },
        .{ .cmd = "Get-Content 'positional''s file.txt' -TotalCount '1'", .expected = "positional argument value" },
    }) |fixture| {
        const result = try handler.run(testPlanCall(.{ .cmd = fixture.cmd }), noop.sink());
        defer handler.deinitResult(result);
        try testPlanLiteralOutput(result, fixture.expected);
    }
    // The command channel has its own conservative Unicode boundary. It must
    // reject this source-shaped value before a child can execute it.
    try std.testing.expectError(error.Denied, handler.run(testPlanCall(.{ .cmd = "Get-Content -LiteralPath 'file’;Set-Content -LiteralPath plan-argument-owned.txt owned;#'" }), noop.sink()));
    try testPlanNoMarker(tmp.dir, "plan-argument-owned.txt");
}

test "plan backend allocation failures unwind launch and result ownership" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(iog.get(), "allocation’s directory");
    var cwd_guard = try @import("path_guard.zig").CwdGuard.enter(tmp.dir);
    defer cwd_guard.deinit();
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        const PlanOomChild = struct {
            runner: Runner = .{ .vt = &Runner.Bind(@This(), returnOwnedOutput).vt },

            fn returnOwnedOutput(_: *@This(), handler: Handler, _: Launch) Err!RunOut {
                const stdout = try handler.alloc.dupe(u8, "owned stdout output");
                errdefer handler.alloc.free(stdout);
                return .{
                    .stdout = .{ .chunk = stdout, .full_bytes = 19 },
                    .stderr = .{ .chunk = try handler.alloc.dupe(u8, "owned stderr output"), .full_bytes = 19 },
                    .final = .{ .ok = .{ .code = 0 } },
                };
            }
        };

        fn exercise(alloc: std.mem.Allocator) !void {
            // Mock only the child; real validation, canonicalization, clean env,
            // launch encoding, result metadata and all ownership paths execute.
            var capture = PlanOomChild{};
            const handler = Handler.init(.{ .alloc = alloc, .max_bytes = 8, .runner = &capture.runner, .read_only = true });
            const result = try handler.run(testPlanCall(.{ .cmd = "Get-Content -LiteralPath 'literal''s file.txt' -Raw", .cwd = "allocation’s directory" }), noop.sink());
            defer handler.deinitResult(result);
            try std.testing.expectEqual(@as(usize, 4), result.out.len);
        }
    }.exercise, .{});
}

test "plan backend forwards cancellation through its trusted launch" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const Cancel = struct {
        cancel_src: tools.CancelSrc = .{ .vt = &tools.CancelSrc.Bind(@This(), canceled).vt },
        seen: bool = false,

        fn canceled(self: *@This()) bool {
            self.seen = true;
            return true;
        }
    };
    const PlanCancelChild = struct {
        runner: Runner = .{ .vt = &Runner.Bind(@This(), returnCancellation).vt },
        source: *tools.CancelSrc,

        fn returnCancellation(self: *@This(), handler: Handler, launch: Launch) Err!RunOut {
            const source = launch.cancel orelse return error.Io;
            if (source != self.source or !source.isCanceled()) return error.Io;
            const stdout = try handler.alloc.dupe(u8, "");
            errdefer handler.alloc.free(stdout);
            return .{
                .stdout = .{ .chunk = stdout, .full_bytes = 0 },
                .stderr = .{ .chunk = try handler.alloc.dupe(u8, ""), .full_bytes = 0 },
                .final = .{ .cancelled = .{ .reason = .user } },
            };
        }
    };
    var cancel = Cancel{};
    var capture = PlanCancelChild{ .source = &cancel.cancel_src };
    const handler = Handler.init(.{ .alloc = std.testing.allocator, .max_bytes = 128, .runner = &capture.runner, .read_only = true });
    var call = testPlanCall(.{ .cmd = "Get-Location" });
    call.cancel = &cancel.cancel_src;
    const result = try handler.run(call, noop.sink());
    defer handler.deinitResult(result);
    try std.testing.expect(cancel.seen);
    try std.testing.expect(std.meta.activeTag(result.final) == .cancelled);
}

test "plan backend actual no-window child cancels and is reaped" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const Monitor = struct {
        cancel_src: tools.CancelSrc = .{ .vt = &tools.CancelSrc.Bind(@This(), canceled).vt },
        sink: tools.Sink = .{ .vt = &tools.Sink.Bind(@This(), push).vt },
        ready: bool = false,
        deadline: u64,
        seen_at: u64 = 0,

        fn canceled(self: *@This()) bool {
            if (!self.ready and GetTickCount64() < self.deadline) return false;
            if (self.seen_at == 0) self.seen_at = GetTickCount64();
            return true;
        }

        fn push(self: *@This(), event: tools.Event) !void {
            if (event == .output and std.mem.indexOf(u8, event.output.chunk, "READY") != null) self.ready = true;
        }
    };
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var monitor = Monitor{ .deadline = GetTickCount64() + 10_000 };
    const handler = Handler.init(.{ .alloc = std.testing.allocator, .max_bytes = 4096, .read_only = true });
    // This controlled helper prints READY and otherwise waits 30 seconds. The
    // exact production runChild path selects CREATE_NO_WINDOW from read_only.
    const result = try runChild(handler, &.{build_options.ctrl_break_child_path}, null, &env, &monitor.cancel_src, 0, "plan-cancel", 0, &monitor.sink);
    defer std.testing.allocator.free(result.stdout.chunk);
    defer std.testing.allocator.free(result.stderr.chunk);
    try std.testing.expect(monitor.ready);
    try std.testing.expect(std.meta.activeTag(result.final) == .cancelled);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout.chunk, "READY") != null);
    const elapsed = GetTickCount64() - monitor.seen_at;
    try std.testing.expect(elapsed < 10_000);
}

// Keep a separate test-owned process handle: closing runChild's HANDLE alone
// must not satisfy the lifetime assertion. This observer never allocates.
const TestPostSpawnChild = struct {
    handle: ?win.HANDLE = null,

    const Entry = extern struct {
        dwSize: win.DWORD,
        cntUsage: win.DWORD,
        th32ProcessID: win.DWORD,
        th32DefaultHeapID: usize,
        th32ModuleID: win.DWORD,
        cntThreads: win.DWORD,
        th32ParentProcessID: win.DWORD,
        pcPriClassBase: i32,
        dwFlags: win.DWORD,
        szExeFile: [260]u16,
    };

    extern "kernel32" fn CreateToolhelp32Snapshot(flags: win.DWORD, process_id: win.DWORD) callconv(.winapi) win.HANDLE;
    extern "kernel32" fn Process32FirstW(snapshot: win.HANDLE, entry: *Entry) callconv(.winapi) c_int;
    extern "kernel32" fn Process32NextW(snapshot: win.HANDLE, entry: *Entry) callconv(.winapi) c_int;
    extern "kernel32" fn OpenProcess(access: win.DWORD, inherit: c_int, process_id: win.DWORD) callconv(.winapi) ?win.HANDLE;

    fn observe(self: *@This()) !bool {
        if (self.handle != null) return true;
        const snapshot = CreateToolhelp32Snapshot(2, 0); // TH32CS_SNAPPROCESS
        if (@intFromPtr(snapshot) == INVALID_HANDLE_BITS) return error.Io;
        defer win.CloseHandle(snapshot);
        var entry = std.mem.zeroes(Entry);
        entry.dwSize = @sizeOf(Entry);
        var present = Process32FirstW(snapshot, &entry);
        while (present != 0) : (present = Process32NextW(snapshot, &entry)) {
            if (entry.th32ParentProcessID != win.GetCurrentProcessId()) continue;
            const name = std.fs.path.basename(build_options.ctrl_break_child_path);
            if (name.len >= entry.szExeFile.len or entry.szExeFile[name.len] != 0) continue;
            var equal = true;
            for (name, entry.szExeFile[0..name.len]) |byte, wide| {
                if (wide > 0x7f or std.ascii.toLower(byte) != std.ascii.toLower(@intCast(wide))) {
                    equal = false;
                    break;
                }
            }
            if (!equal) continue;
            // SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION | PROCESS_TERMINATE
            self.handle = OpenProcess(0x0010_1001, 0, entry.th32ProcessID) orelse return error.Io;
            return true;
        }
        if (win.GetLastError() != .NO_MORE_FILES) return error.Io;
        return false;
    }

    fn expectReaped(self: *@This()) !void {
        const handle = self.handle orelse return error.TestChildNotObserved;
        try std.testing.expectEqual(WAIT_OBJECT_0, WaitForSingleObject(handle, 0));
    }

    fn deinit(self: *@This()) void {
        if (self.handle) |handle| {
            // A failing RED must not leave the 30-second helper behind.
            if (WaitForSingleObject(handle, 0) != WAIT_OBJECT_0) {
                if (TerminateProcess(handle, 1) == 0) @panic("test helper termination failed");
                if (WaitForSingleObject(handle, 5_000) != WAIT_OBJECT_0) @panic("test helper was not reaped");
            }
            win.CloseHandle(handle);
            self.handle = null;
        }
    }
};

test "bash post-spawn sink failure reaps its actual no-window child before returning" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const FailingSink = struct {
        sink: tools.Sink = .{ .vt = &tools.Sink.Bind(@This(), rejectOutput).vt },
        child: TestPostSpawnChild = .{},
        injected: bool = false,

        fn rejectOutput(self: *@This(), event: tools.Event) !void {
            if (event != .output or std.mem.indexOf(u8, event.output.chunk, "READY") == null) return;
            if (!try self.child.observe()) return error.TestChildNotObserved;
            self.injected = true;
            return error.InjectedSinkFailure;
        }
    };
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var failure = FailingSink{};
    defer failure.child.deinit();
    const handler = Handler.init(.{ .alloc = std.testing.allocator, .max_bytes = 4096, .read_only = true });
    const started = GetTickCount64();
    try std.testing.expectError(error.Io, runChild(handler, &.{build_options.ctrl_break_child_path}, null, &env, null, 0, "post-spawn-sink", 0, &failure.sink));
    try std.testing.expect(failure.injected);
    try std.testing.expect(GetTickCount64() - started < 10_000);
    try failure.child.expectReaped();
}

// Fail the first real allocation made while the controlled child exists.
// Process creation's earlier allocations still use the backing allocator.
const TestPostSpawnAllocator = struct {
    backing: std.mem.Allocator,
    child: TestPostSpawnChild = .{},
    injected: bool = false,
    observe_error: ?anyerror = null,

    fn allocator(self: *@This()) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = allocate, .resize = resize, .remap = remap, .free = free } };
    }

    fn shouldFail(self: *@This()) bool {
        if (self.injected or self.observe_error != null) return true;
        if (self.child.observe() catch |err| {
            self.observe_error = err;
            return true;
        }) {
            self.injected = true;
            return true;
        }
        return false;
    }

    fn allocate(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (self.shouldFail()) return null;
        return self.backing.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len and self.shouldFail()) return false;
        return self.backing.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len and self.shouldFail()) return null;
        return self.backing.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.backing.rawFree(memory, alignment, ret_addr);
    }
};

test "bash post-spawn allocation failure preserves OOM and reaps its actual no-window child" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var failure = TestPostSpawnAllocator{ .backing = std.testing.allocator };
    defer failure.child.deinit();
    const handler = Handler.init(.{ .alloc = failure.allocator(), .max_bytes = 4096, .read_only = true });
    const started = GetTickCount64();
    try std.testing.expectError(error.OutOfMemory, runChild(handler, &.{build_options.ctrl_break_child_path}, null, &env, null, 0, "post-spawn-oom", 0, noop.sink()));
    if (failure.observe_error) |err| return err;
    try std.testing.expect(failure.injected);
    try std.testing.expect(GetTickCount64() - started < 10_000);
    try failure.child.expectReaped();
}

extern "kernel32" fn CreateEventW(attributes: ?*anyopaque, manual_reset: c_int, initial: c_int, name: ?[*:0]const u16) callconv(.winapi) ?win.HANDLE;

test "c05b-r5-q4 a tree kill that never takes effect does not hold the thread: a bounded wait, then the owned handle" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    // Review 2 Q4: killTreeAndReap started taskkill without waiting and reapChild then waited INFINITE, so a
    // taskkill that never ran (blocked by security software) held the tool thread for ever. Pi's own kill is
    // fire-and-forget too (utils/shell.js:188-195), but Pi's event loop is not blocked by it.
    const a = std.testing.allocator;
    const system = try winSystemDir(a);
    defer a.free(system);
    const exe = try std.fs.path.join(a, &.{ system, "cmd.exe" });
    defer a.free(exe);
    var env = try iog.environMap(a);
    defer env.deinit();
    // The shell ends by itself after ten seconds with code 0; only the fallback can end it earlier, with code 1.
    var child = try spawnWindowsGroup(a, &.{ exe, "/d", "/c", "ping -n 11 127.0.0.1 >nul" }, null, &env, true, false, false, false);
    defer {
        if (child.stdout) |file| file.close(iog.get());
        if (child.stderr) |file| file.close(iog.get());
        win.CloseHandle(child.id.?);
        win.CloseHandle(child.thread_handle);
    }
    const NeverKills = struct {
        calls: usize = 0,
        fn tree(self: *@This(), _: TreePid) !void {
            self.calls += 1; // the taskkill was "started"; it never takes effect
        }
    };
    var kill: NeverKills = .{};
    const started = GetTickCount64();
    const code = try killTreeAndReapWith(&child, GetProcessId(child.id.?), &kill, 300);
    const elapsed = GetTickCount64() - started;
    var report: [160]u8 = undefined;
    const text = try std.fmt.bufPrint(&report, "tree_kills={d} exit={?d} within_five_seconds={}", .{ kill.calls, code, elapsed < 5_000 });
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "tree_kills=1 exit=1 within_five_seconds=true"
    ).expectEqual(text);
}

test "c05b-r5-q4 a child that no kill removes is a named error after two bounded waits" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    // An event nobody signals stands in for a process that stays: TerminateProcess refuses a handle that is not a
    // process, and the wait on it never succeeds.
    const event = CreateEventW(null, 1, 0, null) orelse return error.EventCreateFailed;
    defer win.CloseHandle(event);
    var child: std.process.Child = .{
        .id = event,
        .thread_handle = win.INVALID_HANDLE_VALUE,
        .stdin = null,
        .stdout = null,
        .stderr = null,
        .request_resource_usage_statistics = false,
    };
    const started = GetTickCount64();
    try std.testing.expectError(error.ChildNotReaped, reapChildWithin(&child, 100));
    const elapsed = GetTickCount64() - started;
    try std.testing.expect(elapsed >= 150 and elapsed < 5_000);
}

test "plan backend rejects duplicate casevariant and conflicting bindings in actual children" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "first.txt", .data = "first binding control" });
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "second.txt", .data = "second binding control" });
    var cwd_guard = try @import("path_guard.zig").CwdGuard.enter(tmp.dir);
    defer cwd_guard.deinit();
    const handler = Handler.init(.{ .alloc = std.testing.allocator, .max_bytes = 4096, .read_only = true });
    const control = try handler.run(testPlanCall(.{ .cmd = "Get-Content -LiteralPath first.txt -Raw" }), noop.sink());
    defer handler.deinitResult(control);
    try testPlanLiteralOutput(control, "first binding control");
    for ([_][]const u8{
        "Get-Content -LiteralPath first.txt -LiteralPath second.txt",
        "Get-Content -LiteralPath first.txt -LITERALPATH second.txt",
        "Get-Content -LiteralPath first.txt -Raw -raw",
        "Get-Content -Path first.txt -LiteralPath second.txt",
    }) |command| {
        // Both files exist and the positive control uses this same backend.
        // Rejection must therefore come from the named-binding contract.
        try validateReadOnly(std.testing.allocator, .{ .cmd = command });
        const result = try handler.run(testPlanCall(.{ .cmd = command }), noop.sink());
        defer handler.deinitResult(result);
        try std.testing.expect(std.meta.activeTag(result.final) == .failed);
        try std.testing.expectEqual(tools.Result.ErrKind.exec, result.final.failed.kind);
        try std.testing.expect(result.final.failed.code != null and result.final.failed.code.? != 0);
        var stdout_bytes: usize = 0;
        var stderr_bytes: usize = 0;
        for (result.out) |output| switch (output.stream) {
            .stdout => stdout_bytes += output.chunk.len,
            .stderr => stderr_bytes += output.chunk.len,
            .meta => {}, // Handler timing/cwd metadata is not command output.
        };
        try std.testing.expectEqual(@as(usize, 0), stdout_bytes);
        try std.testing.expect(stderr_bytes > 0);
    }
}

test "c05b Pi Windows launch preserves cwd and sends WSL command on stdin" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    // Pi utils/shell.js:8-13 and tools/bash.js:49-59: no realpath; WSL uses -s + stdin.
    // Pi hands `cwd` to spawn exactly as given (bash.js:50-51); the `link\..` stays in the string.
    const pairs = [_]proc_transport.EnvPair{.{ .key = "PATH", .val = "C:\\Windows\\System32" }};
    var launch = try preparePiLaunch(std.testing.allocator, "C:\\fixture\\link\\..\\cwd", "printf 'exact command'", .{ .env = &pairs, .files = &.{"C:\\Windows\\System32\\bash.exe"} });
    defer launch.deinit(std.testing.allocator);
    const report = try std.fmt.allocPrint(std.testing.allocator, "cwd={s}; argv={d}:{s}; stdin={s}", .{ launch.cwd.?, launch.argv.len, launch.argv[1], launch.stdin orelse "absent" });
    defer std.testing.allocator.free(report);
    // A `\\` snapshot line is verbatim (no escapes), so each path separator is ONE backslash here.
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "cwd=C:\fixture\link\..\cwd; argv=2:-s; stdin=printf 'exact command'"
    ).expectEqual(report);
}

test "c05b Pi Windows command stdin drains concurrently with output" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    // Synthetic command bytes; no Git install, WSL distribution, or user profile required.
    const a = std.testing.allocator;
    const system = try winSystemDir(a);
    defer a.free(system);
    const exe = try std.fs.path.join(a, &.{ system, "WindowsPowerShell", "v1.0", "powershell.exe" });
    defer a.free(exe);
    var env = try iog.environMap(a);
    defer env.deinit();
    const input = try a.alloc(u8, 24 * 1024);
    defer a.free(input);
    @memset(input, 'x');
    var acc: pi_exec.Accumulator = .{ .alloc = a, .temp_dir = "." };
    defer acc.deinit();
    var pi: PiRun = .{ .acc = &acc, .merged = true, .stdin = input };
    const handler = Handler.init(.{ .alloc = a, .max_bytes = 4096 });
    // Fill stdout before reading stdin: a synchronous command write would deadlock.
    const result = try runChildPi(handler, &.{ exe, "-NoProfile", "-NonInteractive", "-Command", "[Console]::Write(('o' * 8192)); [Console]::Write([Console]::In.ReadToEnd())" }, null, &env, null, 10_000, "c05b-stdin", 0, noop.sink(), &pi);
    defer a.free(result.stdout.chunk);
    defer a.free(result.stderr.chunk);
    try acc.finish();
    const snap = try acc.snapshot(false);
    try std.testing.expect(result.final == .ok);
    try std.testing.expectEqual(@as(usize, 8192 + input.len), snap.content.len);
    try std.testing.expect(std.mem.endsWith(u8, snap.content, input));
}

test "c05b Pi Windows abort reaps the shell and its persistent grandchild" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    // Pi tools/bash.js:65-67,81-89 and utils/shell.js:184-215: abort kills the tree.
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(cwd);
    const pid_path = try std.fs.path.join(a, &.{ cwd, "child.pid" });
    defer a.free(pid_path);
    const system = try winSystemDir(a);
    defer a.free(system);
    const exe = try std.fs.path.join(a, &.{ system, "WindowsPowerShell", "v1.0", "powershell.exe" });
    defer a.free(exe);
    const Cancel = struct {
        cancel_src: tools.CancelSrc = .{ .vt = &tools.CancelSrc.Bind(@This(), canceled).vt },
        dir: std.Io.Dir,
        child: ?win.HANDLE = null,
        failed: bool = false,
        extern "kernel32" fn OpenProcess(access: u32, inherit: c_int, pid: u32) callconv(.winapi) ?win.HANDLE;

        fn canceled(self: *@This()) bool {
            if (self.child != null) return true;
            const bytes = self.dir.readFileAlloc(iog.get(), "child.pid", a, .limited(32)) catch |err| {
                if (err != error.FileNotFound) self.failed = true;
                return false;
            };
            defer a.free(bytes);
            const pid = std.fmt.parseInt(u32, bytes, 10) catch {
                self.failed = true;
                return false;
            };
            self.child = OpenProcess(0x0010_1001, 0, pid); // SYNCHRONIZE | QUERY_LIMITED_INFORMATION | TERMINATE
            if (self.child == null) self.failed = true;
            return self.child != null;
        }
        fn deinit(self: *@This()) void {
            if (self.child) |handle| {
                defer win.CloseHandle(handle);
                // RED must not leave the bounded fixture behind.
                if (WaitForSingleObject(handle, 0) == WAIT_TIMEOUT) {
                    if (TerminateProcess(handle, 1) == 0 or WaitForSingleObject(handle, 5000) != WAIT_OBJECT_0) @panic("test grandchild cleanup failed");
                }
            }
        }
    };
    var cancel: Cancel = .{ .dir = tmp.dir };
    defer cancel.deinit();
    var env = try iog.environMap(a);
    defer env.deinit();
    try env.put("PZ_CHILD_PID", pid_path);
    var acc: pi_exec.Accumulator = .{ .alloc = a, .temp_dir = cwd };
    defer acc.deinit();
    var pi: PiRun = .{ .acc = &acc, .merged = true };
    const result = try runChildPi(Handler.init(.{ .alloc = a, .max_bytes = 4096 }), &.{ exe, "-NoProfile", "-NonInteractive", "-Command", "$c=Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList '-NoProfile -NonInteractive -Command Start-Sleep -Seconds 30' -PassThru -WindowStyle Hidden; [IO.File]::WriteAllText($env:PZ_CHILD_PID, [string]$c.Id); Start-Sleep -Seconds 30" }, cwd, &env, &cancel.cancel_src, 10_000, "c05b-tree", 0, noop.sink(), &pi);
    defer a.free(result.stdout.chunk);
    defer a.free(result.stderr.chunk);
    try std.testing.expect(!cancel.failed);
    try std.testing.expect(result.final == .cancelled);
    // Pi 1.4.0 bash.js:275-277: an abort is a thrown `Command aborted`, not a returned result.
    try std.testing.expect(pi_shell.outcomeOf(result.final, false) == .aborted);
    try std.testing.expectEqual(WAIT_OBJECT_0, WaitForSingleObject(cancel.child orelse return error.TestChildNotObserved, 0));
}

test "CA1B bash ends a child that outlives the Pi timeout" {
    const sink = noop.sink();
    const handler = Handler.init(.{ .alloc = std.testing.allocator, .max_bytes = 1024 });
    const call: tools.Call = .{
        .id = "pi-timeout",
        .kind = .bash,
        .args = .{ .bash = .{ .cmd = "sleep 2", .pi_timeout_s = 0.3 } },
        .src = .model,
        .at_ms = 0,
    };
    const res = try handler.run(call, sink);
    defer handler.deinitResult(res);
    switch (res.final) {
        .timed_out => |timed| try std.testing.expectEqual(@as(u32, 300), timed.limit_ms),
        else => return error.TestUnexpectedResult,
    }
}

test "CA1B bash: a Pi timeout that is zero, negative or generous never fires" {
    const sink = noop.sink();
    const handler = Handler.init(.{ .alloc = std.testing.allocator, .max_bytes = 1024 });
    for ([_]f64{ 0, -5, 1e12 }) |seconds| {
        const call: tools.Call = .{
            .id = "pi-no-timeout",
            .kind = .bash,
            .args = .{ .bash = .{ .cmd = "printf ok", .pi_timeout_s = seconds } },
            .src = .model,
            .at_ms = 0,
        };
        const res = try handler.run(call, sink);
        defer handler.deinitResult(res);
        switch (res.final) {
            .ok => |ok| try std.testing.expectEqual(@as(i32, 0), ok.code),
            else => return error.TestUnexpectedResult,
        }
        try std.testing.expectEqualStrings("ok", res.out[0].chunk);
    }
}

test "c05b-r2 DWORD all bits set is a numeric Windows failure" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    // --emit never runs tests: this regression must also fail during compilation.
    const final = comptime statusToFinal(0xffff_ffff);
    comptime {
        if (final != .failed or final.failed.code != @as(?i32, -1)) {
            @compileError("c05b-r2 DWORD 0xffffffff lost its numeric failure code");
        }
    }
    try std.testing.expectEqual(tools.Result.ErrKind.exec, final.failed.kind);
    try std.testing.expectEqualStrings("bash exited non-zero", final.failed.msg);
}

test "c05b-r2 DWORD portable conversion preserves zero and every exit-code bit" {
    const codes = [_]u32{ 0, 1, 255, 256, 259, 0x7fff_ffff, 0x8000_0000, 0xc000_0005, 0xffff_fffe, 0xffff_ffff };
    inline for (codes) |code| {
        const final = comptime windowsExitCodeToFinal(code);
        comptime {
            if (code == 0) {
                if (final != .ok or final.ok.code != 0) {
                    @compileError("c05b-r2 DWORD zero must succeed");
                }
            } else {
                if (final != .failed or final.failed.code == null) {
                    @compileError("c05b-r2 DWORD nonzero code must remain numeric");
                }
                if (@as(u32, @bitCast(final.failed.code.?)) != code) {
                    @compileError("c05b-r2 DWORD failure lost exit-code bits");
                }
            }
        }
        if (code != 0) {
            try std.testing.expectEqual(tools.Result.ErrKind.exec, final.failed.kind);
            try std.testing.expectEqualStrings("bash exited non-zero", final.failed.msg);
        }
    }
}

test "c05b-r2 DWORD unavailable code is null not pending or a numeric sentinel" {
    const unavailable: WaitPoll = .{ .status = null };
    const known: WaitPoll = .{ .status = 0xffff_ffff };
    const final = comptime statusToFinal(unavailable.status);
    comptime {
        if (unavailable == .pending or unavailable.status != null or known.status != @as(?u32, 0xffff_ffff)) {
            @compileError("c05b-r2 DWORD reaped status must distinguish missing and numeric codes");
        }
        if (final != .failed or final.failed.code != null) {
            @compileError("c05b-r2 DWORD unavailable code must remain null");
        }
    }
    try std.testing.expectEqual(tools.Result.ErrKind.exec, final.failed.kind);
    try std.testing.expectEqualStrings("bash terminated", final.failed.msg);
}

test "c05b-r2 DWORD actual children preserve high bits and signaled STILL_ACTIVE" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const system = try winSystemDir(a);
    defer a.free(system);
    const exe = try std.fs.path.join(a, &.{ system, "cmd.exe" });
    defer a.free(exe);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    for ([_]struct { arg: []const u8, code: u32 }{
        .{ .arg = "0", .code = 0 },
        .{ .arg = "259", .code = 259 },
        .{ .arg = "-2147483648", .code = 0x8000_0000 },
        .{ .arg = "-1", .code = 0xffff_ffff },
    }) |row| {
        const command = try std.fmt.allocPrint(a, "exit /b {s}", .{row.arg});
        defer a.free(command);
        var acc: pi_exec.Accumulator = .{ .alloc = a, .temp_dir = "." };
        defer acc.deinit();
        var pi: PiRun = .{ .acc = &acc, .merged = true };
        const result = try runChildPi(Handler.init(.{ .alloc = a, .max_bytes = 64 }), &.{ exe, "/d", "/c", command }, null, &env, null, 3000, "dword", 0, noop.sink(), &pi);
        defer a.free(result.stdout.chunk);
        defer a.free(result.stderr.chunk);
        if (row.code == 0) try std.testing.expect(result.final == .ok) else {
            try std.testing.expect(result.final == .failed);
            const code = result.final.failed.code orelse return error.TestMissingExitCode;
            try std.testing.expectEqual(row.code, @as(u32, @bitCast(code)));
            try std.testing.expectEqual(row.code, @as(u32, @bitCast(pi_shell.outcomeOf(result.final, false).exited)));
        }
    }
}

test "c05b-r2 process pre-aborted call never attempts to spawn" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    // Pi core/tools/bash.js:40-44 rejects before shell config/access/spawn.
    const Canceled = struct {
        cancel_src: tools.CancelSrc = .{ .vt = &tools.CancelSrc.Bind(@This(), canceled).vt },
        fn canceled(_: *@This()) bool {
            return true;
        }
    };
    var cancel: Canceled = .{};
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var acc: pi_exec.Accumulator = .{ .alloc = a, .temp_dir = "." };
    defer acc.deinit();
    var pi: PiRun = .{ .acc = &acc, .merged = true };
    // A spawn attempt returns NotFound instead of this cancellation result.
    const result = try runChildPi(Handler.init(.{ .alloc = a, .max_bytes = 64 }), &.{"pz-nonexistent-preaborted-fixture.exe"}, null, &env, &cancel.cancel_src, 0, "pre-aborted", 0, noop.sink(), &pi);
    defer a.free(result.stdout.chunk);
    defer a.free(result.stderr.chunk);
    try std.testing.expect(result.final == .cancelled);
    try std.testing.expectEqual(@as(usize, 0), result.stdout.full_bytes + result.stderr.full_bytes);

    var call = testPlanCall(.{ .cmd = "unused" });
    call.cancel = &cancel.cancel_src;
    call.context = .{ .cwd = "C:\\synthetic-nonexistent-cwd", .session_id = "pre-aborted", .pi = .{} };
    const handler = Handler.init(.{ .alloc = a, .max_bytes = 64 });
    const rendered = try handler.run(call, noop.sink());
    defer shared.deinitResult(a, rendered);
    try std.testing.expect(rendered.final == .failed);
    try std.testing.expectEqualStrings("Command aborted", rendered.final.failed.msg);
}

test "c05b-r7 bash preserves bridge failures at its production error boundary" {
    for ([_]anyerror{
        error.BridgeFailed,
        error.BridgeStopTimedOut,
        error.BridgeWaitFailed,
        error.BridgeReadWaitFailed,
        error.BridgeCompletionFailed,
        error.BridgeCancelIoFailed,
        error.BridgeCancelSyncFailed,
        error.BridgeReadUnsettled,
        error.BridgeCapacityExhausted,
        error.WakeNonblockingFailed,
    }) |cause| try std.testing.expectEqual(cause, @as(anyerror, mapRunErr(cause)));
    try std.testing.expectEqual(error.Denied, mapRunErr(error.AccessDenied));
}

test "c05b-r7 POSIX owned process fallback kills a child outside its own process group" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    // Deliberately omit pgid=0. A group kill of -child.pid cannot reach this
    // child; the final bounded-reap fallback must target the owned positive PID.
    var child = try std.process.spawn(iog.get(), .{
        .argv = &.{ "/bin/sleep", "30" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    const pid = child.id.?;
    var reaped = false;
    defer if (!reaped) {
        std.posix.kill(pid, std.posix.SIG.KILL) catch |err| switch (err) {
            error.ProcessNotFound => {},
            else => @panic("owned test process cleanup failed"),
        };
        _ = child.wait(iog.get()) catch @panic("owned test process reap failed");
    };
    const io: ChildReap = .{ .child = &child };
    try io.killOwned();
    const after_kill = try io.waitFor(200);
    reaped = after_kill == .exited;
    try std.testing.expect(reaped);
}

test "c05b-r5-q4 a pipe bridge that failed with a named cause reaches the caller with that cause" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    // EventLoop.bridgeRead can only say BridgeFailed; the reader that could not prove its last read finished left a
    // named cause (EventLoop.bridgeFailure), and readFd hands that to the caller instead of a bare failure.
    const Failed = struct {
        cause: ?anyerror,
        // A subset of EventLoop.BridgeReadError with more than the two errors readFd names, as the real set has.
        fn bridgeRead(_: *@This(), _: std.posix.fd_t, _: []u8) error{ WouldBlock, NotBridged, BridgeFailed }!usize {
            return error.BridgeFailed;
        }
        fn bridgeFailure(self: *@This(), _: std.posix.fd_t) ?anyerror {
            return self.cause;
        }
    };
    const a = std.testing.allocator;
    var named: Failed = .{ .cause = error.BridgeCompletionFailed };
    var plain: Failed = .{ .cause = null };
    var buffer: std.ArrayList(u8) = .empty;
    defer buffer.deinit(a);
    var bytes: usize = 0;
    var seq: u32 = 0;
    const named_result = readFd(a, &named, win.INVALID_HANDLE_VALUE, "cause", 0, .stdout, 0, &buffer, &bytes, noop.sink(), &seq, null);
    const plain_result = readFd(a, &plain, win.INVALID_HANDLE_VALUE, "cause", 0, .stdout, 0, &buffer, &bytes, noop.sink(), &seq, null);
    var report: [96]u8 = undefined;
    const text = try std.fmt.bufPrint(&report, "named={s} plain={s}", .{
        if (named_result) |_| "ok" else |err| @errorName(err),
        if (plain_result) |_| "ok" else |err| @errorName(err),
    });
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "named=BridgeCompletionFailed plain=BridgeFailed"
    ).expectEqual(text);
}

test "c05b-r2 process Pi read budget yields while native fully drains" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const Ready = struct {
        remaining: usize = 68 * 1024,
        fn bridgeRead(self: *@This(), _: std.posix.fd_t, buf: []u8) !usize {
            const n = @min(buf.len, self.remaining);
            @memset(buf[0..n], 'x');
            self.remaining -= n;
            return n;
        }
    };
    const a = std.testing.allocator;
    var acc: pi_exec.Accumulator = .{ .alloc = a, .temp_dir = ".", .max_bytes = 128 * 1024 };
    defer acc.deinit();
    var pi_ready: Ready = .{};
    var native_ready: Ready = .{};
    var buffer: std.ArrayList(u8) = .empty;
    defer buffer.deinit(a);
    var pi_bytes: usize = 0;
    var native_bytes: usize = 0;
    var seq: u32 = 0;
    const pi_open = try readFd(a, &pi_ready, win.INVALID_HANDLE_VALUE, "budget", 0, .stdout, 0, &buffer, &pi_bytes, noop.sink(), &seq, &.{ .acc = &acc, .merged = true });
    const native_open = try readFd(a, &native_ready, win.INVALID_HANDLE_VALUE, "budget", 0, .stdout, 0, &buffer, &native_bytes, noop.sink(), &seq, null);
    const report = try std.fmt.allocPrint(a, "pi={}:{};native={}:{}", .{ pi_open, pi_bytes, native_open, native_bytes });
    defer a.free(report);
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "pi=true:65536;native=false:69632"
    ).expectEqual(report);
}

// Hold the final output until a separately observed child has exited. This
// exercises the actual loop ordering, rather than waitFinal in isolation.
const TestPiFinalDrain = struct {
    cancel_src: tools.CancelSrc = .{ .vt = &tools.CancelSrc.Bind(@This(), canceled).vt },
    sink: tools.Sink = .{ .vt = &tools.Sink.Bind(@This(), output).vt },
    dir: std.Io.Dir,
    ready: win.HANDLE,
    release: win.HANDLE,
    child: ?win.HANDLE = null,
    calls: usize = 0,
    failure: ?anyerror = null,
    observed_exit: bool = false,
    output_seen: bool = false,
    abort: bool = false,
    timeout: bool,
    before_run_ns: u64 = 0,

    fn observeExit(self: *@This()) !void {
        if (WaitForSingleObject(self.ready, 3000) != WAIT_OBJECT_0) return error.FixtureReadyTimedOut;
        const bytes = try self.dir.readFileAlloc(iog.get(), "shell.pid", std.testing.allocator, .limited(32));
        defer std.testing.allocator.free(bytes);
        const pid = try std.fmt.parseInt(u32, bytes, 10);
        self.child = TestPiFailure.OpenProcess(0x0010_1001, 0, pid) orelse return error.FixtureChildNotObserved;
        if (TestPiFailure.SetEvent(self.release) == 0) return error.FixtureReleaseFailed;
        if (WaitForSingleObject(self.child.?, 3000) != WAIT_OBJECT_0) return error.FixtureExitTimedOut;
        self.observed_exit = true;
    }

    /// Keep the first fixture failure. runChildPi maps every sink error to Io, which alone
    /// would hide why the fixture stopped.
    fn fail(self: *@This(), err: anyerror) anyerror {
        if (self.failure == null) self.failure = err;
        return err;
    }

    fn canceled(self: *@This()) bool {
        self.calls += 1;
        // Pi's first callback is the pre-spawn check. The second is at the
        // first loop head, immediately before production pollChild.
        if (self.calls == 2) self.observeExit() catch |err| {
            self.failure = self.failure orelse err;
            return true;
        };
        return self.abort;
    }

    fn output(self: *@This(), event: tools.Event) !void {
        if (event != .output or event.output.chunk.len == 0 or self.output_seen) return;
        if (!self.observed_exit) return self.fail(error.FixtureOutputBeforeObservedExit);
        self.output_seen = true;
        if (self.timeout) {
            // Refuse an inconclusive slow startup: the deadline must still
            // be live when this final callback begins, then expire IN it.
            if (monotonicNs() -| self.before_run_ns >= 5000 * std.time.ns_per_ms) return self.fail(error.FixtureStartupTooSlow);
            try iog.get().sleep(.{ .nanoseconds = 5100 * std.time.ns_per_ms }, .awake);
        } else self.abort = true;
    }

    fn deinit(self: *@This()) void {
        if (self.child) |handle| {
            defer win.CloseHandle(handle);
            if (WaitForSingleObject(handle, 0) == WAIT_TIMEOUT) {
                if (TerminateProcess(handle, 1) == 0 or WaitForSingleObject(handle, 5000) != WAIT_OBJECT_0)
                    @panic("final-drain witness child cleanup failed");
            }
        }
    }
};

test "c05b-r2 process final output callback keeps Pi abort and deadline live after exit" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    // Pi tools/bash.js:79-109 leaves abort/deadline live until the pipe drain
    // resolves. Native retains pre-exit-only cancellation (positive control).
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try iog.realpathAlloc(a, tmp.dir, ".");
    defer a.free(cwd);
    const pid_path = try std.fs.path.join(a, &.{ cwd, "shell.pid" });
    defer a.free(pid_path);
    const system = try winSystemDir(a);
    defer a.free(system);
    const exe = try std.fs.path.join(a, &.{ system, "WindowsPowerShell", "v1.0", "powershell.exe" });
    defer a.free(exe);
    // Windows PowerShell cannot load its managed host without SystemRoot (it prints "Loading managed
    // Windows PowerShell failed with error 8009001d" and exits), so this fixture starts from the
    // parent environment, as the other PowerShell fixtures here do and as Pi's shell does.
    var env = try iog.environMap(a);
    defer env.deinit();
    try env.put("PZ_DRAIN_PID", pid_path);
    for ([_]struct { pi: bool, timeout: bool }{
        .{ .pi = true, .timeout = false },
        .{ .pi = true, .timeout = true },
        .{ .pi = false, .timeout = false },
    }, 0..) |row, index| {
        const name = try std.fmt.allocPrint(a, "Local\\pz-c05b-r2-drain-{d}-{d}-{d}", .{ win.GetCurrentProcessId(), GetTickCount64(), index });
        defer a.free(name);
        const release_name = try std.fmt.allocPrint(a, "{s}-release", .{name});
        defer a.free(release_name);
        const ready_w = try std.unicode.utf8ToUtf16LeAllocZ(a, name);
        defer a.free(ready_w);
        const release_w = try std.unicode.utf8ToUtf16LeAllocZ(a, release_name);
        defer a.free(release_w);
        const ready = TestPiFailure.CreateEventW(null, 1, 0, ready_w) orelse return error.FixtureEventFailed;
        defer win.CloseHandle(ready);
        const release = TestPiFailure.CreateEventW(null, 1, 0, release_w) orelse return error.FixtureEventFailed;
        defer win.CloseHandle(release);
        try env.put("PZ_DRAIN_READY", name);
        try env.put("PZ_DRAIN_RELEASE", release_name);
        var observer: TestPiFinalDrain = .{ .dir = tmp.dir, .ready = ready, .release = release, .timeout = row.timeout, .calls = if (row.pi) 0 else 1 };
        defer observer.deinit();
        var acc: pi_exec.Accumulator = .{ .alloc = a, .temp_dir = cwd };
        defer acc.deinit();
        var pi: PiRun = .{ .acc = &acc, .merged = true };
        observer.before_run_ns = monotonicNs();
        // A fixture failure is reported as itself, not as the Io that runChildPi maps it to.
        const result = runChildPi(Handler.init(.{ .alloc = a, .max_bytes = 64 }), &.{ exe, "-NoProfile", "-NonInteractive", "-Command", "$ready=[Threading.EventWaitHandle]::OpenExisting($env:PZ_DRAIN_READY); $release=[Threading.EventWaitHandle]::OpenExisting($env:PZ_DRAIN_RELEASE); [IO.File]::WriteAllText($env:PZ_DRAIN_PID,[string]$PID); [Console]::Write('tail'); [void]$ready.Set(); if (!$release.WaitOne(3000)) { throw 'release timeout' }; exit 0" }, cwd, &env, &observer.cancel_src, if (row.timeout) 5000 else 0, "final-drain", 0, &observer.sink, if (row.pi) &pi else null) catch |err| return observer.failure orelse err;
        defer a.free(result.stdout.chunk);
        defer a.free(result.stderr.chunk);
        if (observer.failure) |err| return err;
        try std.testing.expect(observer.observed_exit and observer.output_seen);
        if (!row.pi) try std.testing.expect(result.final == .ok) else if (row.timeout) try std.testing.expect(result.final == .timed_out) else try std.testing.expect(result.final == .cancelled);
    }
}

// Independent observer plus a fixed-size PID parser: the witness must prove
// process exit, not merely that runChildPi closed its own process handle.
const TestPiFailure = struct {
    sink: tools.Sink = .{ .vt = &tools.Sink.Bind(@This(), output).vt },
    allocator_failure: ?*std.testing.FailingAllocator = null,
    ack: ?win.HANDLE = null,
    child: ?win.HANDLE = null,
    bytes: [32]u8 = undefined,
    len: usize = 0,
    injected: bool = false,
    /// The first failure of the fixture itself (not the injected one). runChildPi maps every
    /// sink error to Io, so without this a broken fixture looks like the injected failure.
    fixture_error: ?anyerror = null,

    extern "kernel32" fn OpenProcess(access: u32, inherit: c_int, pid: u32) callconv(.winapi) ?win.HANDLE;
    extern "kernel32" fn CreateEventW(attributes: ?*anyopaque, manual_reset: c_int, initial: c_int, name: [*:0]const u16) callconv(.winapi) ?win.HANDLE;
    extern "kernel32" fn SetEvent(handle: win.HANDLE) callconv(.winapi) c_int;

    fn fixtureFail(self: *@This(), err: anyerror) anyerror {
        if (self.fixture_error == null) self.fixture_error = err;
        return err;
    }

    fn output(self: *@This(), event: tools.Event) !void {
        if (event != .output or self.injected) return;
        for (event.output.chunk) |byte| {
            if (byte == '\r') continue;
            if (byte == '\n') {
                const pid = std.fmt.parseInt(u32, self.bytes[0..self.len], 10) catch |err| return self.fixtureFail(err);
                self.child = OpenProcess(0x0010_1001, 0, pid) orelse return self.fixtureFail(error.TestChildNotObserved);
                self.injected = true;
                if (self.allocator_failure) |failure| {
                    failure.fail_index = failure.alloc_index;
                    const ack = self.ack orelse return self.fixtureFail(error.FixtureAckMissing);
                    if (SetEvent(ack) == 0) return self.fixtureFail(error.FixtureAckFailed);
                    return;
                }
                return error.InjectedSinkFailure;
            }
            if (self.len == self.bytes.len) return self.fixtureFail(error.FixturePidTooLong);
            self.bytes[self.len] = byte;
            self.len += 1;
        }
    }

    fn deinit(self: *@This()) void {
        if (self.child) |handle| {
            defer win.CloseHandle(handle);
            if (WaitForSingleObject(handle, 0) == WAIT_TIMEOUT) {
                if (TerminateProcess(handle, 1) == 0 or WaitForSingleObject(handle, 5000) != WAIT_OBJECT_0)
                    @panic("Pi failure witness cleanup failed");
            }
        }
    }
};

test "c05b-r2 process Pi sink and allocation failures reap the owned child" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const system = try winSystemDir(a);
    defer a.free(system);
    const exe = try std.fs.path.join(a, &.{ system, "WindowsPowerShell", "v1.0", "powershell.exe" });
    defer a.free(exe);
    // See the final-drain fixture: an empty block stops PowerShell at startup (error 8009001d), so
    // the fixture would see that error text instead of the PID line.
    var env = try iog.environMap(a);
    defer env.deinit();
    for ([_]bool{ false, true }) |allocation_error| {
        const event_name = try std.fmt.allocPrint(a, "Local\\pz-c05b-r2-{d}-{d}", .{ win.GetCurrentProcessId(), GetTickCount64() });
        defer a.free(event_name);
        const name_w = try std.unicode.utf8ToUtf16LeAllocZ(a, event_name);
        defer a.free(name_w);
        const ack = TestPiFailure.CreateEventW(null, 1, 0, name_w) orelse return error.FixtureEventFailed;
        defer win.CloseHandle(ack);
        try env.put("PZ_ACK_EVENT", event_name);
        var failure = std.testing.FailingAllocator.init(a, .{});
        var observer: TestPiFailure = .{ .allocator_failure = if (allocation_error) &failure else null, .ack = ack };
        defer observer.deinit();
        var acc: pi_exec.Accumulator = .{ .alloc = failure.allocator(), .temp_dir = "." };
        defer acc.deinit();
        var pi: PiRun = .{ .acc = &acc, .merged = true };
        const start = GetTickCount64();
        // Two small writes, no load generator. The acknowledged first write
        // arms allocation failure before the second can reach the pipe.
        const result = runChildPi(Handler.init(.{ .alloc = a, .max_bytes = 64 }), &.{ exe, "-NoProfile", "-NonInteractive", "-Command", "$ack=[Threading.EventWaitHandle]::OpenExisting($env:PZ_ACK_EVENT); [Console]::WriteLine($PID); if (!$ack.WaitOne(3000)) { throw 'ack timeout' }; [Console]::WriteLine('second'); Start-Sleep -Seconds 10" }, null, &env, null, 5000, "pi-failure", 0, &observer.sink, &pi);
        if (observer.fixture_error) |err| return err;
        try std.testing.expectError(if (allocation_error) error.OutOfMemory else error.Io, result);
        try std.testing.expect(observer.injected);
        try std.testing.expect(GetTickCount64() - start < 5000);
        const handle = observer.child orelse return error.TestChildNotObserved;
        try std.testing.expectEqual(WAIT_OBJECT_0, WaitForSingleObject(handle, 0));
    }
}

test "P2-1 powershell is refused under an explicit policy exactly where bash is scanned" {
    const sink = noop.sink();
    const context: tools.Call.Context = .{ .cwd = ".", .session_id = "s", .pi = .{} };
    // Under a policy: PowerShell text cannot be scanned, so the tool is refused with a named error.
    const guarded = Handler.init(.{ .alloc = std.testing.allocator, .max_bytes = 4096, .explicit_policy = true });
    const power: tools.Call = .{ .id = "ps", .kind = .bash, .args = .{ .bash = .{ .cmd = "Remove-Item .pz/policy.json", .pi_powershell = true } }, .src = .model, .at_ms = 0, .context = context };
    const refused = try guarded.run(power, sink);
    defer guarded.deinitResult(refused);
    try std.testing.expect(refused.final == .failed);
    try std.testing.expectEqualStrings(powershell_policy_text, refused.out[0].chunk);
    // Bash under the same policy is scanned: a protected path is denied.
    const bash_call: tools.Call = .{ .id = "sh", .kind = .bash, .args = .{ .bash = .{ .cmd = "rm .pz/policy.json" } }, .src = .model, .at_ms = 0, .context = context };
    try std.testing.expectError(error.Denied, guarded.run(bash_call, sink));
    // Plan (read-only) never runs a forged powershell flag.
    const plan = Handler.init(.{ .alloc = std.testing.allocator, .max_bytes = 4096, .read_only = true });
    try std.testing.expectError(error.Denied, plan.run(power, sink));
}
