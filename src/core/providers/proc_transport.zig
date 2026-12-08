//! Child-process transport: pipe-based provider for local models.
const builtin = @import("builtin");
const std = @import("std");
const iog = @import("iog");
const sandbox = @import("../sandbox.zig");
const shell = @import("../shell.zig");
const providers = @import("api.zig");
const types = @import("types.zig");

const Err = types.Err;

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
    child: std.process.Child,
    stdout: std.Io.File,
    buf: []u8,
    done: bool = false,
    /// Windows only: resolved shell executable path backing child.argv[0].
    shell_path: ?[]u8 = null,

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
        errdefer if (sh_res) |r| alloc.free(r.path);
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
        };
        if (cwd) |c| spawn_opts.cwd = .{ .path = c };
        if (builtin.os.tag != .windows and builtin.os.tag != .wasi) spawn_opts.pgid = 0;

        var child = std.process.spawn(iog.get(), spawn_opts) catch |spawn_err| return mapProcErr(spawn_err);
        errdefer {
            killAndWait(&child) catch {}; // cleanup: propagation impossible
        }

        var stdin = child.stdin orelse return error.Closed;
        child.stdin = null;
        defer stdin.close(iog.get());
        iog.fileWriteAll(stdin, req_wire) catch |write_err| {
            return mapIoErr(write_err);
        };

        const stdout = child.stdout orelse return error.Closed;
        child.stdout = null;

        const buf = alloc.alloc(u8, chunk_bytes) catch |alloc_err| {
            stdout.close(iog.get());
            return alloc_err;
        };

        return .{
            .alloc = alloc,
            .child = child,
            .stdout = stdout,
            .buf = buf,
            // Own the resolved shell path so deinit frees it exactly once;
            // without this the spawn-success path leaked the resolveShellWindows
            // allocation on every Windows provider spawn.
            .shell_path = if (sh_res) |r| r.path else null,
        };
    }

    pub fn next(self: *ProcChunk) anyerror!?[]const u8 {
        if (self.done) return null;

        // 0.17: readStreaming signals EOF via error.EndOfStream (never n == 0).
        const n = self.stdout.readStreaming(iog.get(), &.{self.buf}) catch |read_err| switch (read_err) {
            error.EndOfStream => 0,
            else => return mapIoErr(read_err),
        };
        if (n != 0) {
            return self.buf[0..n];
        }

        self.stdout.close(iog.get());

        const term = self.child.wait(iog.get()) catch |wait_err| return mapProcErr(wait_err);
        self.done = true;

        switch (term) {
            .exited => |code| {
                if (code == 0) return null;
                return error.BadGateway;
            },
            .signal, .stopped, .unknown => return error.BadGateway,
        }
    }

    pub fn deinit(self: *ProcChunk) void {
        if (!self.done) {
            self.stdout.close(iog.get());
            killAndWait(&self.child) catch {}; // cleanup: propagation impossible from deinit
            self.done = true;
        }

        self.alloc.free(self.buf);
        if (self.shell_path) |p| self.alloc.free(p);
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

fn killAndWait(child: *std.process.Child) !void {
    if (builtin.os.tag == .windows) {
        // No process groups on Windows (kill(-pgid) has no equivalent):
        // TerminateProcess the direct shell and reap. Grandchildren exit when
        // the pipes close; bg.zig uses Job Objects for tree-wide teardown.
        // 0.17: Child.kill terminates, reaps, and nulls child.id; a following
        // Child.wait would hit assert(child.id != null), so kill alone suffices.
        child.kill(iog.get());
        return;
    }
    // POSIX/WASI path, comptime-pruned on Windows (Child.id is a HANDLE there
    // and posix kill/waitpid do not exist).
    if (builtin.os.tag != .windows) {
        if (builtin.os.tag != .wasi) {
            const pid = child.id orelse return;
            // TERM the process group first.
            std.posix.kill(-pid, std.posix.SIG.TERM) catch |err| switch (err) {
                error.ProcessNotFound => {
                    _ = child.wait(iog.get()) catch |wait_err| return mapProcErr(wait_err);
                    return;
                },
                else => return mapProcErr(err),
            };

            // Poll with WNOHANG for ~150ms using posix poll.
            var polls: u32 = 0;
            while (polls < 15) : (polls += 1) {
                // 0.17: posix.waitpid removed; linux.waitpid(pid, *status, flags) returns the pid (0 = still running under WNOHANG).
                var wstatus: i32 = 0;
                const res = std.os.linux.waitpid(pid, &wstatus, std.c.W.NOHANG);
                if (res != 0) {
                    child.id = undefined;
                    return;
                }
                // Use poll with empty fd set as a 10ms sleep replacement.
                iog.sleepNs(10 * std.time.ns_per_ms) catch |err| {
                    // The loop is bounded and escalates to SIGKILL below, so log and keep polling.
                    std.log.warn("proc kill: sleep failed: {s}", .{@errorName(err)});
                };
            }

            // Escalate to KILL on the process group.
            std.posix.kill(-pid, std.posix.SIG.KILL) catch |err| switch (err) {
                error.ProcessNotFound => {},
                else => return mapProcErr(err),
            };
        }
        _ = child.wait(iog.get()) catch |wait_err| return mapProcErr(wait_err);
    }
}

fn mapProcErr(err: anyerror) anyerror {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Closed,
    };
}

fn mapIoErr(err: anyerror) anyerror {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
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

test "proc transport streams stdout frames and exits cleanly" {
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
