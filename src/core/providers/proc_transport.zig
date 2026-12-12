//! Child-process transport: pipe-based provider for local models.
const builtin = @import("builtin");
const std = @import("std");
const iog = @import("iog");
const sandbox = @import("../sandbox.zig");
const shell = @import("../shell.zig");
const providers = @import("api.zig");
const types = @import("types.zig");

const Err = types.Err;
const windows = builtin.os.tag == .windows;

pub const Transport = struct {
    alloc: std.mem.Allocator,
    cmd: []u8,
    cwd: ?[]u8 = null,
    chunk_bytes: usize = 4096,

    pub const Init = struct {
        alloc: std.mem.Allocator,
        cmd: []const u8,
        cwd: ?[]const u8 = null,
        chunk_bytes: usize = 4096,
    };

    pub fn init(cfg: Init) !Transport {
        if (cfg.cmd.len == 0) return error.InvalidCommand;
        if (cfg.chunk_bytes == 0) return error.InvalidChunkSize;
        if (try shell.touchesProtectedPath(cfg.alloc, cfg.cmd)) return error.InvalidCommand;

        return .{
            .alloc = cfg.alloc,
            .cmd = try cfg.alloc.dupe(u8, cfg.cmd),
            .cwd = if (cfg.cwd) |cwd| try cfg.alloc.dupe(u8, cwd) else null,
            .chunk_bytes = cfg.chunk_bytes,
        };
    }

    pub fn deinit(self: *Transport) void {
        self.alloc.free(self.cmd);
        if (self.cwd) |cwd| self.alloc.free(cwd);
        self.* = undefined;
    }

    pub fn start(self: *Transport, req_wire: []const u8) !ProcChunk {
        return try ProcChunk.init(self.alloc, self.cmd, self.cwd, self.chunk_bytes, req_wire);
    }
};

pub const ProcChunk = struct {
    alloc: std.mem.Allocator,
    // The iterator moves by value through the client. Its published aborter
    // must stay at the same address from the first write to the final wait.
    proc: *Process,
    buf: []u8,

    fn init(
        alloc: std.mem.Allocator,
        cmd: []const u8,
        cwd: ?[]const u8,
        chunk_bytes: usize,
        req_wire: []const u8,
    ) !ProcChunk {
        var env = iog.environMap(alloc) catch |err| return mapProcErr(err);
        defer env.deinit();
        sandbox.scrubEnv(&env);

        // Shell + argv. POSIX: /bin/bash -lc (unchanged). Windows: resolve a
        // shell via resolveShellWindows (bash.exe on PATH, Git-for-Windows
        // defaults, then PowerShell fallback) and build the argv for it.
        const sh_res: ?ResolvedShell = if (builtin.os.tag == .windows) try resolveShellWindows(alloc) else null;
        defer if (sh_res) |r| alloc.free(r.path);
        const argv: []const []const u8 = if (builtin.os.tag == .windows) blk: {
            const sh = sh_res orelse return error.Closed;
            if (sh.kind == .powershell) {
                break :blk @as([]const []const u8, &.{ sh.path, "-NoProfile", "-NonInteractive", "-Command", cmd });
            }
            break :blk @as([]const []const u8, &.{ sh.path, "-lc", cmd });
        } else &[_][]const u8{ "/bin/bash", "-lc", cmd };

        var spawn_opts: std.process.SpawnOptions = .{
            .argv = argv,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
            .environ_map = &env,
            .start_suspended = windows,
            .create_no_window = true,
        };
        if (cwd) |c| spawn_opts.cwd = .{ .path = c };
        if (builtin.os.tag != .windows and builtin.os.tag != .wasi) spawn_opts.pgid = 0;

        const buf = try alloc.alloc(u8, chunk_bytes);
        errdefer alloc.free(buf);
        const proc = try alloc.create(Process);
        errdefer alloc.destroy(proc);
        if (providers.start_interrupt.cancel) |src| if (src.isCanceled()) return error.Canceled;
        proc.* = .{
            .child = std.process.spawn(iog.get(), spawn_opts) catch |err| return mapProcErr(err),
        };
        errdefer proc.close();
        try proc.attach();
        const stdin = proc.child.stdin orelse {
            try proc.finish();
            return error.Closed;
        };
        iog.fileWriteAll(stdin, req_wire) catch |err| {
            try proc.finish();
            return mapIoErr(err);
        };
        stdin.close(iog.get());
        proc.child.stdin = null;
        try proc.checkCanceled();
        return .{ .alloc = alloc, .proc = proc, .buf = buf };
    }

    pub fn next(self: *ProcChunk) anyerror!?[]const u8 {
        const proc = self.proc;
        if (proc.child.id == null) return null;
        try proc.checkCanceled();
        const stdout = proc.child.stdout orelse {
            try proc.finish();
            return error.Closed;
        };

        // 0.17: readStreaming signals EOF via error.EndOfStream (never n == 0).
        const n = stdout.readStreaming(iog.get(), &.{self.buf}) catch |read_err| switch (read_err) {
            error.EndOfStream => 0,
            else => {
                try proc.finish();
                return mapIoErr(read_err);
            },
        };
        try proc.checkCanceled();
        if (n != 0) return self.buf[0..n];

        stdout.close(iog.get());
        proc.child.stdout = null;
        const term = proc.wait() catch |err| {
            try proc.finish();
            return mapProcErr(err);
        };
        try proc.finish();

        switch (term) {
            .exited => |code| {
                if (code == 0) return null;
                return error.BadGateway;
            },
            .signal, .stopped, .unknown => return error.BadGateway,
        }
    }

    pub fn deinit(self: *ProcChunk) void {
        self.proc.close();
        self.alloc.destroy(self.proc);
        self.alloc.free(self.buf);
    }
};

/// Windows shell resolution for the provider transport.
///
/// PZ_PROVIDER_CMD Windows behavior: the command string is handed to the
/// resolved shell verbatim as a single argument. Resolution order:
///   1. bash.exe on PATH (Git for Windows / MSYS2 land there),
///   2. Git-for-Windows default install locations: Git/bin/bash.exe and
///      Git/usr/bin/bash.exe under %ProgramFiles%, %ProgramFiles(x86)%,
///      plus %LocalAppData%/Programs/Git/bin/bash.exe,
///   3. Windows PowerShell (PATH, then
///      %SystemRoot%/System32/WindowsPowerShell/v1.0/powershell.exe),
///      invoked as: powershell -NoProfile -NonInteractive -Command <cmd>.
/// Under bash the command runs exactly like the POSIX "bash -lc" path (login
/// shell, wire protocol on stdin/stdout). Under the PowerShell fallback,
/// POSIX-isms in the command (>/dev/null, printf, command substitution) will
/// fail, so provider scripts should be PowerShell-compatible when no bash
/// exists. Env scrubbing (sandbox.scrubEnv) applies on both platforms.
pub const ShellKind = enum { bash, powershell };
/// Where resolveShellWindows found the shell, so the choice can be reported.
pub const ShellSource = enum { path_bash, git_default, path_powershell, system_powershell };
pub const ResolvedShell = struct { path: []u8, kind: ShellKind, source: ShellSource };

/// Also used by bg.zig for background job shells on Windows. A bash.exe under
/// SystemRoot (the WSL launcher in System32) is never chosen: it runs a Linux
/// distro, not the Git for Windows bash the provider contract assumes.
pub fn resolveShellWindows(alloc: std.mem.Allocator) !?ResolvedShell {
    return resolveShellWith(alloc, .{});
}

/// One environment entry, for the test seams.
pub const EnvPair = struct { key: []const u8, val: []const u8 };

/// Test seam for the path lookups. A null `env` reads the real environment
/// and a null `files` the real filesystem.
pub const CommandProbe = struct {
    env: ?[]const EnvPair = null,
    files: ?[]const []const u8 = null,
};

fn resolveShellWith(alloc: std.mem.Allocator, probe: CommandProbe) !?ResolvedShell {
    const sys_root = (try probeEnv(alloc, probe, "SystemRoot")) orelse try alloc.dupe(u8, "C:\\Windows");
    defer alloc.free(sys_root);

    // 1. bash.exe on PATH, skipping PATH entries under SystemRoot.
    if (try findOnPath(alloc, probe, "bash.exe", sys_root)) |path| {
        return .{ .path = path, .kind = .bash, .source = .path_bash };
    }
    // 2. Git for Windows default install locations.
    const git_subs = [_][]const u8{
        "Git" ++ std.fs.path.sep_str ++ "bin" ++ std.fs.path.sep_str ++ "bash.exe",
        "Git" ++ std.fs.path.sep_str ++ "usr" ++ std.fs.path.sep_str ++ "bin" ++ std.fs.path.sep_str ++ "bash.exe",
        "Programs" ++ std.fs.path.sep_str ++ "Git" ++ std.fs.path.sep_str ++ "bin" ++ std.fs.path.sep_str ++ "bash.exe",
    };
    const root_keys = [_][]const u8{ "ProgramFiles", "ProgramFiles(x86)", "LocalAppData" };
    for (root_keys) |root_key| {
        const root = (try probeEnv(alloc, probe, root_key)) orelse continue;
        defer alloc.free(root);
        for (git_subs) |sub| {
            const cand = try std.fs.path.join(alloc, &.{ root, sub });
            if (probeExists(probe, cand)) return .{ .path = cand, .kind = .bash, .source = .git_default };
            alloc.free(cand);
        }
    }
    // 3. Windows PowerShell: PATH, then SystemRoot.
    if (try findOnPath(alloc, probe, "powershell.exe", null)) |path| {
        return .{ .path = path, .kind = .powershell, .source = .path_powershell };
    }
    const ps_cand = try std.fs.path.join(alloc, &.{
        sys_root, "System32" ++ std.fs.path.sep_str ++ "WindowsPowerShell" ++ std.fs.path.sep_str ++ "v1.0" ++ std.fs.path.sep_str ++ "powershell.exe",
    });
    if (probeExists(probe, ps_cand)) return .{ .path = ps_cand, .kind = .powershell, .source = .system_powershell };
    alloc.free(ps_cand);
    return null;
}

/// The separator PATH uses on this platform: `;` on Windows, `:` on POSIX.
const path_separator: u8 = if (builtin.os.tag == .windows) ';' else ':';

/// First `name` on PATH. PATH entries under skip_root are passed over.
fn findOnPath(alloc: std.mem.Allocator, probe: CommandProbe, name: []const u8, skip_root: ?[]const u8) !?[]u8 {
    const path_env = (try probeEnv(alloc, probe, "PATH")) orelse return null;
    defer alloc.free(path_env);
    var it = std.mem.splitScalar(u8, path_env, path_separator);
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        if (skip_root) |root| {
            if (underRoot(dir, root)) continue;
        }
        const cand = try std.fs.path.join(alloc, &.{ dir, name });
        if (probeExists(probe, cand)) return cand;
        alloc.free(cand);
    }
    return null;
}

/// The first `name` on PATH, with the platform's own executable name tried
/// as well (`gh` and `gh.exe` on Windows). Null when PATH holds no such
/// command. The caller owns the returned slice.
pub fn findCommandOnPath(alloc: std.mem.Allocator, name: []const u8) !?[]u8 {
    return findCommandOnPathWith(alloc, .{}, name);
}

/// findCommandOnPath with a test seam: `probe.env` replaces the
/// environment and `probe.files` the filesystem.
pub fn findCommandOnPathWith(alloc: std.mem.Allocator, probe: CommandProbe, name: []const u8) !?[]u8 {
    if (try findOnPath(alloc, probe, name, null)) |path| return path;
    if (builtin.os.tag == .windows) {
        const exe = try std.fmt.allocPrint(alloc, "{s}.exe", .{name});
        defer alloc.free(exe);
        if (try findOnPath(alloc, probe, exe, null)) |path| return path;
    }
    return null;
}

/// The value of the environment variable `key`, or null. `probe.env`
/// replaces the real environment.
pub fn envValue(alloc: std.mem.Allocator, probe: CommandProbe, key: []const u8) !?[]u8 {
    return probeEnv(alloc, probe, key);
}

/// True when `path` exists. `probe.files` replaces the real filesystem.
pub fn pathExists(probe: CommandProbe, path: []const u8) bool {
    const files = probe.files orelse return fileExists(path);
    for (files) |f| {
        if (std.ascii.eqlIgnoreCase(f, path)) return true;
    }
    return false;
}

/// True when dir is root or a directory below it (case-insensitive, trailing separators ignored).
fn underRoot(dir: []const u8, root: []const u8) bool {
    const d = std.mem.trimEnd(u8, dir, "\\/");
    const r = std.mem.trimEnd(u8, root, "\\/");
    if (r.len == 0 or d.len < r.len) return false;
    if (!std.ascii.eqlIgnoreCase(d[0..r.len], r)) return false;
    return d.len == r.len or d[r.len] == '\\' or d[r.len] == '/';
}

fn probeEnv(alloc: std.mem.Allocator, probe: CommandProbe, key: []const u8) !?[]u8 {
    const pairs = probe.env orelse return getEnvOpt(alloc, key);
    for (pairs) |pair| {
        if (std.ascii.eqlIgnoreCase(pair.key, key)) return try alloc.dupe(u8, pair.val);
    }
    return null;
}

/// WSL's bash.exe launchers (System32 and the WindowsApps alias) start a Linux
/// shell inside WSL. They are not the Git Bash that provider commands expect,
/// so the PATH lookup skips them and falls through to Git for Windows.
/// The System32 copy is already excluded by the SystemRoot skip in
/// resolveShellWith; this also covers the WindowsApps alias, which lives
/// outside SystemRoot and would otherwise win the PATH race.
fn isWslBashLauncher(path: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(path, "\\System32\\bash.exe") or
        std.ascii.endsWithIgnoreCase(path, "\\WindowsApps\\bash.exe");
}

fn probeExists(probe: CommandProbe, path: []const u8) bool {
    if (isWslBashLauncher(path)) return false;
    const files = probe.files orelse return fileExists(path);
    for (files) |f| {
        if (std.ascii.eqlIgnoreCase(f, path)) return true;
    }
    return false;
}

test "isWslBashLauncher skips WSL bash but keeps Git Bash" {
    try std.testing.expect(isWslBashLauncher("C:\\Windows\\System32\\bash.exe"));
    try std.testing.expect(isWslBashLauncher("C:\\Users\\me\\AppData\\Local\\Microsoft\\WindowsApps\\bash.exe"));
    try std.testing.expect(!isWslBashLauncher("C:\\Program Files\\Git\\bin\\bash.exe"));
    try std.testing.expect(!isWslBashLauncher("C:\\Program Files\\Git\\usr\\bin\\bash.exe"));
}

test "resolveShellWindows skips the WSL bash.exe in System32 in favour of Git for Windows bash" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const env = [_]EnvPair{
        .{ .key = "PATH", .val = "C:\\Windows\\System32;C:\\Program Files\\Git\\bin" },
        .{ .key = "SystemRoot", .val = "C:\\Windows" },
    };
    const files = [_][]const u8{
        "C:\\Windows\\System32\\bash.exe",
        "C:\\Program Files\\Git\\bin\\bash.exe",
    };
    const got = (try resolveShellWith(std.testing.allocator, .{ .env = &env, .files = &files })) orelse return error.TestUnexpectedResult;
    defer std.testing.allocator.free(got.path);
    try std.testing.expectEqualStrings("C:\\Program Files\\Git\\bin\\bash.exe", got.path);
    try std.testing.expectEqual(ShellKind.bash, got.kind);
    try std.testing.expectEqual(ShellSource.path_bash, got.source);
}

test "resolveShellWindows uses Git for Windows defaults when only the WSL bash.exe is on PATH" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const env = [_]EnvPair{
        .{ .key = "PATH", .val = "C:\\Windows\\System32" },
        .{ .key = "SystemRoot", .val = "C:\\Windows" },
        .{ .key = "ProgramFiles", .val = "C:\\Program Files" },
    };
    const files = [_][]const u8{
        "C:\\Windows\\System32\\bash.exe",
        "C:\\Program Files\\Git\\bin\\bash.exe",
    };
    const got = (try resolveShellWith(std.testing.allocator, .{ .env = &env, .files = &files })) orelse return error.TestUnexpectedResult;
    defer std.testing.allocator.free(got.path);
    try std.testing.expectEqualStrings("C:\\Program Files\\Git\\bin\\bash.exe", got.path);
    try std.testing.expectEqual(ShellSource.git_default, got.source);
}

test "resolveShellWindows falls back to PowerShell rather than the WSL bash.exe" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const env = [_]EnvPair{
        .{ .key = "PATH", .val = "C:\\Windows\\System32" },
        .{ .key = "SystemRoot", .val = "C:\\Windows" },
    };
    const files = [_][]const u8{
        "C:\\Windows\\System32\\bash.exe",
        "C:\\Windows\\System32\\WindowsPowerShell\\v1.0\\powershell.exe",
    };
    const got = (try resolveShellWith(std.testing.allocator, .{ .env = &env, .files = &files })) orelse return error.TestUnexpectedResult;
    defer std.testing.allocator.free(got.path);
    try std.testing.expectEqual(ShellKind.powershell, got.kind);
    try std.testing.expectEqual(ShellSource.system_powershell, got.source);
    try std.testing.expectEqualStrings("C:\\Windows\\System32\\WindowsPowerShell\\v1.0\\powershell.exe", got.path);
}

test "W5J: the command lookup finds a command on PATH" {
    const alloc = std.testing.allocator;
    const dir = if (builtin.os.tag == .windows) "C:\\tools" else "/usr/local/tools";
    const exe = if (builtin.os.tag == .windows) "C:\\tools\\gh.exe" else "/usr/local/tools/gh";
    const env = [_]EnvPair{
        .{ .key = "PATH", .val = dir },
    };
    const files = [_][]const u8{exe};

    const got = (try findCommandOnPathWith(alloc, .{ .env = &env, .files = &files }, "gh")) orelse
        return error.TestUnexpectedResult;
    defer alloc.free(got);
    try std.testing.expectEqualStrings(exe, got);
}

test "W5J: the command lookup tries the Windows executable name" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    // The command is on PATH only under its Windows name, so the lookup has
    // to try `gh.exe` as well as `gh`.
    const env = [_]EnvPair{
        .{ .key = "PATH", .val = "C:\\Program Files\\GitHub CLI" },
    };
    const files = [_][]const u8{"C:\\Program Files\\GitHub CLI\\gh.exe"};

    const got = (try findCommandOnPathWith(alloc, .{ .env = &env, .files = &files }, "gh")) orelse
        return error.TestUnexpectedResult;
    defer alloc.free(got);
    try std.testing.expectEqualStrings("C:\\Program Files\\GitHub CLI\\gh.exe", got);
}

test "W5J: the command lookup reports no command when PATH has none" {
    const alloc = std.testing.allocator;
    const env = [_]EnvPair{
        .{ .key = "PATH", .val = "C:\\tools" },
    };
    const files = [_][]const u8{"C:\\tools\\other.exe"};

    const got = try findCommandOnPathWith(alloc, .{ .env = &env, .files = &files }, "gh");
    try std.testing.expect(got == null);
}

fn getEnvOpt(alloc: std.mem.Allocator, key: []const u8) !?[]u8 {
    return @import("../../env.zig").getOwned(alloc, key);
}

fn fileExists(path: []const u8) bool {
    iog.access(iog.cwd(), path) catch return false;
    return true;
}

const Job = struct {
    const W = std.os.windows;
    extern "kernel32" fn CreateJobObjectW(attributes: ?*const W.SECURITY_ATTRIBUTES, name: ?[*:0]const u16) callconv(.winapi) ?W.HANDLE;
    extern "kernel32" fn AssignProcessToJobObject(job: W.HANDLE, process: W.HANDLE) callconv(.winapi) W.BOOL;
    extern "kernel32" fn TerminateJobObject(job: W.HANDLE, exit_code: u32) callconv(.winapi) W.BOOL;
};

const Process = struct {
    child: std.process.Child,
    job: ?std.os.windows.HANDLE = null,
    slot: ?*providers.AbortSlot = null,
    aborter: providers.Aborter = .{ .vt = &providers.Aborter.Bind(Process, abort).vt },
    aborted: std.atomic.Value(bool) = .init(false),
    reap: std.Io.Mutex = .init,

    fn attach(self: *Process) !void {
        if (windows) {
            // The shell cannot launch a grandchild before joining our job.
            const job = Job.CreateJobObjectW(null, null) orelse return error.JobCreationFailed;
            self.job = job;
            if (!Job.AssignProcessToJobObject(job, self.child.id.?).toBool()) return error.JobAssignmentFailed;
        } else if (self.child.id.? <= 1) return error.InvalidProcessGroup;

        self.slot = providers.start_interrupt.slot;
        if (self.slot) |slot| slot.set(&self.aborter);
        // A cancellation between the pre-spawn check and publication must
        // win even when the request is already too big for the stdin pipe.
        try self.checkCanceled();
        if (windows) {
            const status = std.os.windows.ntdll.NtResumeThread(self.child.thread_handle, null);
            if (status != .SUCCESS) {
                // The job may have been terminated just before resume.
                try self.finish();
                return std.os.windows.unexpectedStatus(status);
            }
        }
    }

    fn checkCanceled(self: *Process) error{Canceled}!void {
        if (self.aborted.load(.acquire)) return error.Canceled;
        if (providers.start_interrupt.cancel) |src| if (src.isCanceled()) return error.Canceled;
    }

    fn retire(self: *Process) void {
        // AbortSlot holds its mutex throughout the callback. Clearing it
        // joins any in-flight abort before the job or this storage is freed.
        if (self.slot) |slot| slot.set(null);
        self.slot = null;
    }

    fn finish(self: *Process) error{Canceled}!void {
        // A slot-only abort may still be in flight when I/O fails on its
        // own. Join it before deciding whether a pipe failure can be retried.
        self.retire();
        try self.checkCanceled();
    }

    fn abort(self: *Process) void {
        if (self.aborted.swap(true, .acq_rel)) return;
        // Only signal here. The worker owns every pipe and reaps the child.
        self.terminate() catch |err| {
            std.log.err("provider process interruption failed: {s}", .{@errorName(err)});
        };
    }

    fn terminate(self: *Process) !void {
        if (windows) {
            // This handle outlives child.wait(), which closes the process handle.
            if (self.job) |job| if (!Job.TerminateJobObject(job, 1).toBool()) return error.JobTerminationFailed;
            return;
        }
        self.reap.lockUncancelable(iog.get());
        defer self.reap.unlock(iog.get());
        const pid = self.child.id orelse return;
        if (pid <= 1) return error.InvalidProcessGroup;
        std.posix.kill(-pid, .KILL) catch |err| switch (err) {
            error.ProcessNotFound => return,
            else => return err,
        };
    }

    fn wait(self: *Process) !std.process.Child.Term {
        if (windows) return self.child.wait(iog.get());
        // POSIX Child.wait drops child.id even when the I/O task is canceled.
        // Keep ownership until a successful reap, including without a slot.
        while (true) {
            try self.checkCanceled();
            if (try self.pollExit()) |term| return term;
            try iog.sleepNs(5 * std.time.ns_per_ms);
        }
    }

    fn pollExit(self: *Process) !?std.process.Child.Term {
        // Reaping frees the numeric PGID for reuse. Exclude signals across
        // waitpid AND invalidation, without a blocking wait under the lock.
        self.reap.lockUncancelable(iog.get());
        defer self.reap.unlock(iog.get());
        var status: c_int = undefined;
        const rc = std.posix.system.waitpid(self.child.id.?, &status, std.posix.W.NOHANG);
        switch (std.posix.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return null;
                self.child.id = null;
                return std.Io.Threaded.statusToTerm(@bitCast(status));
            },
            .INTR => return null,
            .CHILD => {
                self.child.id = null;
                return error.ProcessNotFound;
            },
            else => |err| return std.posix.unexpectedErrno(err),
        }
    }

    fn close(self: *Process) void {
        self.retire();
        if (self.child.id != null) {
            self.abort();
            // Also covers setup errors before Windows job assignment. kill
            // waits and closes any stdin/stdout handles still owned by Child.
            self.child.kill(iog.get());
        }
        if (windows) if (self.job) |job| std.os.windows.CloseHandle(job);
    }
};

fn mapProcErr(err: anyerror) anyerror {
    return switch (err) {
        error.OutOfMemory, error.Canceled => err,
        else => error.Closed,
    };
}

fn mapIoErr(err: anyerror) anyerror {
    return switch (err) {
        error.OutOfMemory, error.Canceled => err,
        else => error.WireBreak,
    };
}

// --- Request wire serialization ---

pub fn buildReq(alloc: std.mem.Allocator, req: providers.Request) Err![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();

    var js: std.json.Stringify = .{
        .writer = &out.writer,
        .options = .{},
    };

    writeReq(&js, req) catch return error.OutOfMemory;

    return out.toOwnedSlice() catch return error.OutOfMemory;
}

fn writeReq(js: *std.json.Stringify, req: providers.Request) std.Io.Writer.Error!void {
    try js.beginObject();

    try js.objectField("model");
    try js.write(req.model);

    if (req.provider) |provider| {
        try js.objectField("provider");
        try js.write(provider);
    }

    try js.objectField("msgs");
    try js.beginArray();
    for (req.msgs) |msg| {
        try js.beginObject();

        try js.objectField("role");
        try js.write(@tagName(msg.role));

        try js.objectField("parts");
        try js.beginArray();
        for (msg.parts) |part| {
            try writePart(js, part);
        }
        try js.endArray();

        try js.endObject();
    }
    try js.endArray();

    try js.objectField("tools");
    try js.beginArray();
    for (req.tools) |tool| {
        try js.beginObject();
        try js.objectField("name");
        try js.write(tool.name);
        try js.objectField("desc");
        try js.write(tool.desc);
        try js.objectField("schema");
        try js.write(tool.schema);
        try js.endObject();
    }
    try js.endArray();

    try js.objectField("opts");
    try js.beginObject();

    if (req.opts.temp) |temp| {
        try js.objectField("temp");
        try js.write(temp);
    }
    if (req.opts.top_p) |top_p| {
        try js.objectField("top_p");
        try js.write(top_p);
    }
    if (req.opts.max_out) |max_out| {
        try js.objectField("max_out");
        try js.write(max_out);
    }

    try js.objectField("stop");
    try js.beginArray();
    for (req.opts.stop) |stop_tok| {
        try js.write(stop_tok);
    }
    try js.endArray();

    if (req.opts.thinking != .adaptive) {
        try js.objectField("thinking");
        try js.write(@tagName(req.opts.thinking));
    }
    if (req.opts.thinking_budget != 0) {
        try js.objectField("thinking_budget");
        try js.write(req.opts.thinking_budget);
    }

    try js.endObject();

    try js.endObject();
}

fn writePart(js: *std.json.Stringify, part: providers.Part) std.Io.Writer.Error!void {
    try js.beginObject();

    switch (part) {
        .text => |txt| {
            try js.objectField("type");
            try js.write("text");
            try js.objectField("text");
            try js.write(txt);
        },
        .tool_call => |tc| {
            try js.objectField("type");
            try js.write("tool_call");
            try js.objectField("id");
            try js.write(tc.id);
            try js.objectField("name");
            try js.write(tc.name);
            try js.objectField("args");
            try js.write(tc.args);
        },
        .tool_result => |tr| {
            try js.objectField("type");
            try js.write("tool_result");
            try js.objectField("id");
            try js.write(tr.id);
            try js.objectField("out");
            try js.write(tr.output);
            try js.objectField("is_err");
            try js.write(tr.is_err);
        },
        .image => |img| {
            try js.objectField("type");
            try js.write("image");
            try js.objectField("mime_type");
            try js.write(img.mime_type);
            try js.objectField("data");
            try js.write(img.data);
        },
    }

    try js.endObject();
}

fn expectSnap(comptime src: std.builtin.SourceLocation, got: []u8, comptime want: []const u8) !void {
    const OhSnap = @import("ohsnap");
    const oh = OhSnap{};
    try oh.snap(src, want).expectEqual(got);
}

// --- Tests ---

test "proc cancellation from the I/O backend stays distinct from retryable pipe errors" {
    try std.testing.expectEqual(error.Canceled, mapIoErr(error.Canceled));
    try std.testing.expectEqual(error.Canceled, mapProcErr(error.Canceled));
}

test "proc transport streams stdout frames and exits cleanly" {
    var slot = providers.AbortSlot{};
    const previous = providers.start_interrupt;
    providers.start_interrupt = .{ .slot = &slot, .cancel = null };
    defer providers.start_interrupt = previous;
    var tr = try Transport.init(.{
        .alloc = std.testing.allocator,
        .cmd = "cat >/dev/null; printf 'text:ok\\nstop:done\\n'",
        .chunk_bytes = 5,
    });
    defer tr.deinit();

    var raw = try tr.start("{\"model\":\"m\"}");
    defer raw.deinit();

    var out: [128]u8 = undefined;
    var at: usize = 0;
    while (try raw.next()) |chunk| {
        if (at + chunk.len > out.len) return error.TestUnexpectedResult;
        @memcpy(out[at .. at + chunk.len], chunk);
        at += chunk.len;
    }

    try std.testing.expectEqualStrings("text:ok\nstop:done\n", out[0..at]);
    // A late abort after EOF must already be harmless before iterator deinit.
    try std.testing.expect(slot.cur == null);
    slot.abort();
}

test "proc cancellation by slot alone suppresses buffered output and retires on deinit" {
    var slot = providers.AbortSlot{};
    const previous = providers.start_interrupt;
    providers.start_interrupt = .{ .slot = &slot, .cancel = null };
    defer providers.start_interrupt = previous;
    var tr = try Transport.init(.{
        .alloc = std.testing.allocator,
        .cmd = "cat >/dev/null; printf 'text:early\\nstop:done\\n'",
        .chunk_bytes = 1,
    });
    defer tr.deinit();

    {
        var raw = try tr.start("{}");
        defer raw.deinit();
        try std.testing.expect((try raw.next()) != null);
        // The command can have exited already. Cancellation still owns the
        // outcome and unread bytes must not reach the parser.
        slot.abort();
        slot.abort();
        try std.testing.expectError(error.Canceled, raw.next());
    }
    try std.testing.expect(slot.cur == null);
    slot.abort();
}

test "proc transport rejects protected commands" {
    try std.testing.expectError(error.InvalidCommand, Transport.init(.{
        .alloc = std.testing.allocator,
        .cmd = "env FOO=1 bash -c 'cat ~/.pz/settings.json'",
    }));
}

test "proc transport reports bad gateway on non-zero exit" {
    var tr = try Transport.init(.{
        .alloc = std.testing.allocator,
        .cmd = "cat >/dev/null; printf 'text:ok\\n'; exit 9",
    });
    defer tr.deinit();

    var raw = try tr.start("{\"model\":\"m\"}");
    defer raw.deinit();

    // The child writes its frames and then exits non-zero, which is BadGateway.
    // The frames are read until the failure rather than counted: on Windows the
    // login shell (`resolveShellWindows`) writes a clear-screen sequence when it
    // exits non-zero, and a PowerShell fallback writes nothing at all.
    var frames: usize = 0;
    while (true) {
        const chunk = raw.next() catch |err| {
            try std.testing.expectEqual(error.BadGateway, err);
            break;
        };
        if (chunk == null) return error.TestUnexpectedResult;
        frames += 1;
    }
    if (builtin.os.tag != .windows) try std.testing.expectEqual(@as(usize, 1), frames);
}

// --- buildReq tests ---

test "buildReq emits request fixture JSON" {
    const user_parts = [_]providers.Part{
        .{ .text = "hello" },
        .{ .tool_call = .{ .id = "c1", .name = "read", .args = "{\"path\":\"/tmp\"}" } },
    };
    const tool_parts = [_]providers.Part{
        .{ .tool_result = .{ .id = "c1", .output = "ok", .is_err = false } },
    };
    const msgs = [_]providers.Msg{
        .{ .role = .user, .parts = user_parts[0..] },
        .{ .role = .tool, .parts = tool_parts[0..] },
    };
    const tools = [_]providers.Tool{
        .{ .name = "read", .desc = "Read file", .schema = "{}" },
    };
    const stops = [_][]const u8{ "DONE", "ERR" };

    const req: providers.Request = .{
        .model = "first-model",
        .msgs = msgs[0..],
        .tools = tools[0..],
        .opts = .{
            .temp = 0.25,
            .top_p = 0.9,
            .max_out = 128,
            .stop = stops[0..],
        },
    };

    const raw = try buildReq(std.testing.allocator, req);
    defer std.testing.allocator.free(raw);
    try expectSnap(@src(), raw,
        \\[]u8
        \\  "{"model":"first-model","msgs":[{"role":"user","parts":[{"type":"text","text":"hello"},{"type":"tool_call","id":"c1","name":"read","args":"{\"path\":\"/tmp\"}"}]},{"role":"tool","parts":[{"type":"tool_result","id":"c1","out":"ok","is_err":false}]}],"tools":[{"name":"read","desc":"Read file","schema":"{}"}],"opts":{"temp":0.25,"top_p":0.8999999761581421,"max_out":128,"stop":["DONE","ERR"]}}"
    );
}

test "buildReq includes provider field when set" {
    const msgs = [_]providers.Msg{
        .{ .role = .user, .parts = &.{.{ .text = "hi" }} },
    };
    const req: providers.Request = .{
        .model = "m1",
        .provider = "anthropic",
        .msgs = msgs[0..],
    };

    const raw = try buildReq(std.testing.allocator, req);
    defer std.testing.allocator.free(raw);
    try expectSnap(@src(), raw,
        \\[]u8
        \\  "{"model":"m1","provider":"anthropic","msgs":[{"role":"user","parts":[{"type":"text","text":"hi"}]}],"tools":[],"opts":{"stop":[]}}"
    );
}

test "buildReq emits thinking budget mode" {
    const req: providers.Request = .{
        .model = "m1",
        .msgs = &.{},
        .opts = .{
            .thinking = .budget,
            .thinking_budget = 4096,
        },
    };

    const raw = try buildReq(std.testing.allocator, req);
    defer std.testing.allocator.free(raw);
    try expectSnap(@src(), raw,
        \\[]u8
        \\  "{"model":"m1","msgs":[],"tools":[],"opts":{"stop":[],"thinking":"budget","thinking_budget":4096}}"
    );
}

test "buildReq omits thinking when adaptive (default)" {
    const req: providers.Request = .{
        .model = "m1",
        .msgs = &.{},
        .opts = .{
            .thinking = .adaptive,
        },
    };

    const raw = try buildReq(std.testing.allocator, req);
    defer std.testing.allocator.free(raw);
    try expectSnap(@src(), raw,
        \\[]u8
        \\  "{"model":"m1","msgs":[],"tools":[],"opts":{"stop":[]}}"
    );
}

test "buildReq emits thinking off mode" {
    const req: providers.Request = .{
        .model = "m1",
        .msgs = &.{},
        .opts = .{
            .thinking = .off,
        },
    };

    const raw = try buildReq(std.testing.allocator, req);
    defer std.testing.allocator.free(raw);
    try expectSnap(@src(), raw,
        \\[]u8
        \\  "{"model":"m1","msgs":[],"tools":[],"opts":{"stop":[],"thinking":"off"}}"
    );
}
