//! Row P13 (`P13-MSTORE`): the owner's Pi extension tool `sleep_time`, native.
//!
//! pz cannot run a TypeScript extension, so the tool is ported to Zig and
//! published under its own public name. What the port is exact about, and
//! where that exactness comes from:
//!
//! * The captured inventory (the Pi profile inventory, row P13) records the
//!   tool `sleep_time` and the acceptance "Preserve action=status|kick, daemon
//!   startup/liveness/PID ownership and one-off mstore consolidate
//!   diagnostics/cancellation. Resolve shared-vs-local memory scope and prevent
//!   duplicate/stale PID handling; ordinary sleep or clock lookup does not
//!   implement this extension."
//! * The parameter schema is the captured `plugin:sleep_time.ts:SleepTimeParams`
//!   bytes (`src/core/tools/pi_args_reference.json`, schema
//!   `plugin-sleep_time`). The oracle in this repository
//!   (`tools/mstore_oracle/references/sleep_time_reference.json`, case
//!   `S1-schema-vs-pz-argument-corpus`) records the same bytes and their
//!   sha256, so the schema below is checked against that digest.
//! * The tool's label, description, the PID file's path, the daemon's argv and
//!   every result text are the captured extension's own words: the oracle's
//!   groups S1 (registration and load), S2 (PID file parsing), S3 (liveness),
//!   S4 (PID file paths), S5 (daemon lifecycle) and S6 (the one-off
//!   consolidation) record them. The extension's source itself is captured in
//!   this repository (`tools/mstore_oracle/src/sleep_time.ts`, sha256
//!   `b934b3d7381215362723ce87dd102ca2cfc038e2bf0961c726b9a52a0e3cb901`).
//!
//! What is pz's own:
//! * The extension starts its daemon when Pi loads the extension. pz starts it
//!   when the run's profile loads the extension (`app/runtime.zig`), which is
//!   the same moment in pz's own lifecycle.
//! * The liveness probe is the OS's: the extension asks with
//!   `process.kill(pid, 0)`, pz asks with `std.posix.kill` and, on Windows,
//!   with `OpenProcess`/`GetExitCodeProcess`. A probe the OS refuses (EPERM)
//!   counts as "not alive", the way the extension's `catch` does.
//! * The extension's abort sends `SIGTERM` to the one-off consolidation; pz's
//!   cancellation terminates the child (`pi_proc.runStreaming`), so a
//!   cancelled run reports the exit code of a killed child: `1`, which is the
//!   code the extension's own `code ?? 1` reports when the signal ends the
//!   child.
//! * The memory scope: the extension's PID file belongs to the *shared* Mstore
//!   store next to Pi's agent directory (`<home>/.pi/agent/memory/mstore`), not
//!   to a profile-local directory. pz keeps that path, so the daemon pz owns is
//!   the daemon the extension owns. A `PI_CODING_AGENT_DIR` profile keeps its
//!   own store, exactly as it does under Pi.
const std = @import("std");
const hubnames = @import("../../names.zig");
const builtin = @import("builtin");
const envz = @import("../../../env.zig");
const iog = @import("iog");
const jstext = @import("../../jstext.zig");
const tools = @import("../../tools.zig");
const pi_proc = @import("../pi_proc.zig");
const plugin = @import("../plugin.zig");
/// The stub command the test fixture installs: the `mstore` binary, on
/// Windows the executable the build produced, on POSIX a shell script.
const stub_fixture = @import("../../../test/stub_fixture.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

/// The tool's public name (the captured inventory, row P13).
pub const name: []const u8 = "sleep_time";

/// The label the extension registers the tool with (the captured oracle, S1).
pub const label: []const u8 = "Sleep-time";

/// The extension file that registers the tool. The captured inventory records
/// the name and never the source bytes, so the file matches by its name alone
/// (`plugin.Spec.Ext.unpinned`), the way `ssh_run.ts` does.
pub const extension_file: []const u8 = "sleep_time.ts";

/// The tool's description, the extension's own words (the captured oracle, S1).
pub const description: []const u8 =
    "Manage the mstore background consolidation daemon. " ++
    "action=status: check if daemon is alive (PID from ~/.pi/agent/memory/mstore/daemon.pid). " ++
    "action=kick: run a one-off `mstore consolidate` right now (blocking, returns output).";

/// The parameter schema: the captured `plugin:sleep_time.ts:SleepTimeParams`
/// bytes, key order as the capture has them.
pub const schema_json: []const u8 =
    \\{"type":"object","required":["action"],"properties":{"action":{"type":"string","enum":["status","kick"],"description":"status=show daemon PID + liveness; kick=run mstore consolidate immediately."}}}
;

/// The sha256 of `schema_json`, as the captured oracle records it (S1).
pub const schema_sha256: []const u8 = "f51a59e3683610666b4eb0f3c15dc774bff9513c6edd452caa6d1d9bf4e61e06";

/// The daemon's arguments: the extension spawns `mstore daemon --interval-s
/// 3600` (the captured oracle, S1 and S5).
pub const daemon_argv = [_][]const u8{ "daemon", "--interval-s", "3600" };

/// The one-off consolidation's arguments: `mstore consolidate` (the captured
/// oracle, S6).
pub const consolidate_argv = [_][]const u8{"consolidate"};

/// The environment variable that names the `mstore` binary.
pub var mstore_bin_env: []const u8 = "MSTORE_BIN";

/// The binary's name when the variable is unset or empty (the extension's own
/// rule: `process.env.MSTORE_BIN || "mstore"`; the captured oracle, S5).
pub var default_mstore_bin: []const u8 = "mstore";

/// The shared Mstore store's directory, relative to the run's home: the
/// extension's `PID_DIR`.
pub var memory_dir = [_][]const u8{ ".pi", "agent", "memory", "mstore" };

/// The PID file's name: the extension's `PID_FILE`.
pub const pid_file_name: []const u8 = "daemon.pid";

/// The status text when the PID file names no process (the captured oracle, S2).
pub const no_pid_text: []const u8 = "no PID file found \u{2014} daemon may not be running";

/// The text of a spawn that never started (the captured oracle, S6 records
/// Node's own wording for it).
pub const spawn_failed_text: []const u8 = "Error: spawn {s} ENOENT";

pub const spec: plugin.Spec = .{
    .name = name,
    .label = label,
    .description = description,
    .schema_json = schema_json,
    .ext = .{ .unpinned = .{ .name = extension_file } },
    // Pi's Plan mode calls `setActiveTools(["read","bash","grep","find","ls"])`,
    // which deactivates every extension tool.
    .plan = false,
    // The tool runs the local `mstore` program; it opens no connection of its
    // own, so `--offline` keeps it.
    .network = false,
    .handler = execute,
};

// ---------------------------------------------------------------------------
// The daemon's own files
// ---------------------------------------------------------------------------

/// The PID file's path: the shared Mstore store's directory under the run's
/// home, exactly as the extension spells it (`<home>/.pi/agent/memory/mstore/
/// daemon.pid`).
pub fn pidFilePath(alloc: Allocator, home: []const u8) Allocator.Error![]u8 {
    var parts: [memory_dir.len + 2][]const u8 = undefined;
    parts[0] = home;
    for (memory_dir, 0..) |part, i| parts[i + 1] = part;
    parts[parts.len - 1] = pid_file_name;
    return std.fs.path.join(alloc, &parts);
}

/// The PID the PID file names, in JavaScript's `parseInt(raw, 10)` rules: the
/// text is trimmed, an optional sign is read and the digits that follow are the
/// number (the rest of the text is ignored). A number that is not finite, or
/// not above zero, names no process (the captured oracle, S2: "12abc" is 12,
/// "1e3" is 1, "0x10" is 0 and names nothing, "007" is 7).
pub fn parsePid(raw: []const u8) ?f64 {
    const value = jstext.parseInt10(raw) orelse return null;
    if (!std.math.isFinite(value)) return null;
    if (value <= 0) return null;
    return value;
}

/// Whether a process with that PID is alive.
///
/// The extension asks the OS with `process.kill(pid, 0)` and treats every
/// refusal as "not alive"; pz asks the OS the same way. A PID that is not a
/// process ID the OS could name is not alive either (the captured oracle, S3:
/// a PID above the 32-bit range is never alive).
pub fn isAlive(pid: f64) bool {
    if (!std.math.isFinite(pid)) return false;
    if (pid < 1 or pid > 0xFFFF_FFFF) return false;
    const id: u32 = @intFromFloat(@floor(pid));
    if (builtin.os.tag == .windows) return windowsAlive(id);
    return posixAlive(id);
}

/// The POSIX existence probe: `kill(pid, 0)` asks the kernel whether the
/// process exists and sends it nothing. The extension asks the same question
/// the same way (`process.kill(pid, 0)`), and treats every refusal as "not
/// alive".
///
/// The call is declared here because Zig's own `kill` takes a signal enum,
/// which has no "no signal" member.
extern "c" fn kill(pid: std.posix.pid_t, sig: c_int) c_int;

/// This process's own PID: the liveness probe's own subject.
extern "c" fn getpid() std.posix.pid_t;

fn posixAlive(id: u32) bool {
    return kill(@intCast(id), 0) == 0;
}

fn windowsAlive(id: u32) bool {
    // Zig 0.17's std.os.windows dropped these kernel32 calls, so they are
    // declared here (the same pattern as src/core/tools/bash.zig).
    const PROCESS_QUERY_LIMITED_INFORMATION: std.os.windows.DWORD = 0x1000;
    const STILL_ACTIVE: std.os.windows.DWORD = 259;
    const handle = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, id) orelse return false;
    defer std.os.windows.CloseHandle(handle);
    var code: std.os.windows.DWORD = 0;
    if (GetExitCodeProcess(handle, &code) == 0) return false;
    return code == STILL_ACTIVE;
}

/// The Windows liveness probe's calls. 0.17's std.os.windows declares neither.
extern "kernel32" fn OpenProcess(dwDesiredAccess: std.os.windows.DWORD, bInheritHandle: c_int, dwProcessId: std.os.windows.DWORD) callconv(.winapi) ?std.os.windows.HANDLE;
extern "kernel32" fn GetExitCodeProcess(hProcess: std.os.windows.HANDLE, lpExitCode: *std.os.windows.DWORD) callconv(.winapi) c_int;
/// The pid behind a process handle (Windows keeps the handle, not the pid).
extern "kernel32" fn GetProcessId(hProcess: std.os.windows.HANDLE) callconv(.winapi) std.os.windows.DWORD;
/// Ends a process (Windows has no signal to end one with).
extern "kernel32" fn TerminateProcess(hProcess: std.os.windows.HANDLE, uExitCode: std.os.windows.UINT) callconv(.winapi) c_int;

/// Kills a process by its pid.
///
/// The daemon the run started outlives the call that started it, so the test
/// ends it: POSIX with a signal, Windows with `TerminateProcess`.
fn killProcess(pid: i64) void {
    if (builtin.os.tag == .windows) {
        const PROCESS_TERMINATE: std.os.windows.DWORD = 0x0001;
        const handle = OpenProcess(PROCESS_TERMINATE, 0, @intCast(pid)) orelse return;
        defer std.os.windows.CloseHandle(handle);
        _ = TerminateProcess(handle, 1);
        return;
    }
    std.posix.kill(@intCast(pid), std.posix.SIG.KILL) catch {};
}

/// The status text of a `status` call (the captured oracle, S2 and S3).
pub fn statusText(alloc: Allocator, pid_file: []const u8, pid: ?f64, alive: bool) Allocator.Error![]u8 {
    const value = pid orelse return alloc.dupe(u8, no_pid_text);
    var buffer: [64]u8 = undefined;
    const number = jstext.numberText(&buffer, value) catch "0";
    if (alive) return std.fmt.allocPrint(alloc, "daemon alive (PID {s})", .{number});
    return std.fmt.allocPrint(alloc, "daemon NOT running \u{2014} stale PID {s} in {s}", .{ number, pid_file });
}

/// The `mstore` command: `MSTORE_BIN` when the variable is set and not empty,
/// else `mstore` (the extension's own rule; the captured oracle, S5).
///
/// The value is borrowed from `env.get`: on Windows it lives in a buffer the
/// next read overwrites, so a caller that holds it across another read copies
/// it first (`daemonInputs`, `memory.execute`, `kickOutcome`).
pub fn mstoreBin(env: plugin.Env) []const u8 {
    const raw = env.get(mstore_bin_env) orelse return default_mstore_bin;
    if (raw.len == 0) return default_mstore_bin;
    return raw;
}

/// The command to spawn: the name as the environment gave it, resolved to a
/// file the OS can start.
///
/// pz looks the command up in the PATH itself: Zig's spawn does not search it,
/// and Node's `spawn` does (on Windows only for a name that carries an
/// extension, which is why the owner's `memory.ts` resolves the binary there
/// as well). The name stays as the environment gave it, so a failure names the
/// command the caller asked for.
pub fn resolveBin(alloc: Allocator, command: []const u8, path_env: ?[]const u8) Allocator.Error!?[]u8 {
    if (std.mem.indexOfAny(u8, command, "/\\") != null) return null;
    const value = path_env orelse return null;
    var owned: ?[][]const u8 = null;
    defer if (owned) |list| {
        for (list) |ext| alloc.free(ext);
        alloc.free(list);
    };
    const exts: []const []const u8 = if (builtin.os.tag == .windows) blk: {
        const list = try envExtensions(alloc);
        owned = list;
        break :blk list;
    } else &.{""};
    var it = std.mem.splitScalar(u8, value, if (builtin.os.tag == .windows) ';' else ':');
    while (it.next()) |raw| {
        const entry = if (builtin.os.tag == .windows) std.mem.trim(u8, raw, "\"") else raw;
        if (entry.len == 0 or !isAbsolute(entry)) continue;
        for (exts) |ext| {
            const candidate = try std.fmt.allocPrint(alloc, "{s}{c}{s}{s}", .{ std.mem.trimEnd(u8, entry, "/\\"), std.fs.path.sep, command, ext });
            if (exists(candidate)) return candidate;
            alloc.free(candidate);
        }
    }
    return null;
}

/// An absolute path: the PATH entries pz searches are absolute ones, the way
/// `pi_proc.locate` searches them.
fn isAbsolute(path: []const u8) bool {
    if (builtin.os.tag == .windows) {
        if (path.len >= 3 and std.ascii.isAlphabetic(path[0]) and path[1] == ':' and (path[2] == '\\' or path[2] == '/')) return true;
        return path.len >= 2 and (path[0] == '\\' or path[0] == '/') and (path[1] == '\\' or path[1] == '/');
    }
    return path.len > 0 and path[0] == '/';
}

fn envExtensions(alloc: Allocator) Allocator.Error![][]const u8 {
    // The call frees the list it gets, so the defaults are allocated too:
    // a static array would be freed with the heap.
    const raw = (try envz.getOwned(alloc, "PATHEXT")) orelse {
        var defaults: std.ArrayList([]const u8) = .empty;
        errdefer defaults.deinit(alloc);
        try defaults.append(alloc, ".EXE");
        try defaults.append(alloc, ".CMD");
        try defaults.append(alloc, ".BAT");
        return defaults.toOwnedSlice(alloc);
    };
    defer alloc.free(raw);
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(alloc);
    var it = std.mem.splitScalar(u8, raw, ';');
    while (it.next()) |part| {
        if (part.len == 0) continue;
        try out.append(alloc, try alloc.dupe(u8, part));
    }
    return out.toOwnedSlice(alloc);
}

fn exists(path: []const u8) bool {
    const stat = iog.statFile(iog.cwd(), path) catch return false;
    return stat.kind != .directory;
}

// ---------------------------------------------------------------------------
// The daemon's lifecycle
// ---------------------------------------------------------------------------

/// What the daemon's startup needs.
pub const DaemonOptions = struct {
    /// The run's home directory: the shared Mstore store lives next to Pi's
    /// agent directory under it.
    home: []const u8,
    /// The `mstore` command.
    bin: []const u8 = "mstore",
    /// The PATH the command is looked up in.
    path: ?[]const u8 = null,
};

/// The result of one daemon startup.
pub const DaemonOutcome = struct {
    /// The daemon's PID, when one was started.
    pid: ?i64 = null,
    /// Whether a daemon was started at all.
    started: bool = false,
    /// Whether the PID file was written. A failure to write it is not fatal:
    /// the extension swallows it and the daemon runs untracked (the captured
    /// oracle, S5).
    pid_file_written: bool = false,
    /// Whether the PID file named a live process, so no daemon was started
    /// (the extension's "already running" case; the captured oracle, S5).
    already_running: bool = false,
};

/// The daemon's command and PATH, read through a tool's environment.
///
/// The two values come from one environment read each, and the borrowed read
/// hands out one buffer: on Windows a second read overwrites the first, so
/// reading `MSTORE_BIN` and `PATH` into one `DaemonOptions` made the command the
/// PATH text. Both values are copied here, before the next read. The PATH also
/// has to survive being longer than the borrowed read's kilobyte, which a
/// Windows PATH routinely is, so it is read through `getOwned`.
pub const DaemonInputs = struct {
    alloc: Allocator,
    /// The `mstore` command, owned by this value.
    bin: []u8,
    /// The PATH the command is looked up in, owned by this value.
    path: ?[]u8 = null,

    /// The options of one startup. Both values live as long as `self`.
    pub fn options(self: *const DaemonInputs, home: []const u8) DaemonOptions {
        return .{ .home = home, .bin = self.bin, .path = self.path };
    }

    pub fn deinit(self: *DaemonInputs) void {
        self.alloc.free(self.bin);
        if (self.path) |path| self.alloc.free(path);
        self.* = undefined;
    }
};

/// The environment a Pi-profile run starts the daemon from: `MSTORE_BIN` and
/// the PATH it is looked up in.
pub fn daemonInputs(alloc: Allocator, env: plugin.Env) Allocator.Error!DaemonInputs {
    const bin = try alloc.dupe(u8, mstoreBin(env));
    errdefer alloc.free(bin);
    const path = try env.getOwned(alloc, "PATH");
    return .{ .alloc = alloc, .bin = bin, .path = path };
}

/// Starts the daemon when the PID file names no live process: the extension's
/// load-time side effect.
///
/// A PID file that names a live process is left alone: the daemon is already
/// running and a second one would duplicate it (the extension's "already
/// running — nothing to do"). A PID file that names a dead process, or none
/// at all, is stale: the daemon is started and the PID file is rewritten with
/// the new PID (the captured oracle, S5).
pub fn ensureDaemon(alloc: Allocator, opts: DaemonOptions) Allocator.Error!DaemonOutcome {
    const pid_file = try pidFilePath(alloc, opts.home);
    defer alloc.free(pid_file);
    if (try readPid(alloc, pid_file)) |pid| {
        if (isAlive(pid)) return .{ .already_running = true };
    }
    const resolved = try resolveBin(alloc, opts.bin, opts.path);
    defer if (resolved) |path| alloc.free(path);
    const argv = try alloc.alloc([]const u8, 1 + daemon_argv.len);
    defer alloc.free(argv);
    argv[0] = resolved orelse opts.bin;
    for (daemon_argv, 0..) |arg, i| argv[i + 1] = arg;
    const child = std.process.spawn(iog.get(), .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return .{};
    if (child.id == null) return .{};
    // The pid the PID file names: Windows keeps the child's handle, so the
    // pid is read back from it (0.17's `Child.Id`).
    const child_pid: i64 = if (builtin.os.tag == .windows)
        @intCast(GetProcessId(child.id.?))
    else
        @intCast(child.id.?);
    // The daemon outlives this run: it is detached, and pz does not wait for
    // it (the extension's `unref()` has the same effect).
    const written = writePid(alloc, pid_file, child_pid);
    return .{ .pid = child_pid, .started = true, .pid_file_written = written };
}

/// The PID the PID file names, or null when the file is missing, unreadable or
/// names no process.
pub fn readPid(alloc: Allocator, pid_file: []const u8) Allocator.Error!?f64 {
    const file = iog.openFileAbsolute(pid_file, .{}) catch return null;
    defer iog.close(file);
    const bytes = iog.readFileAllocHandle(alloc, file, 1024 * 1024) catch return null;
    defer alloc.free(bytes);
    return parsePid(bytes);
}

/// Writes the PID file, creating the store's directory when it is not there.
/// A failure is not fatal: the extension swallows it and the daemon runs
/// untracked (the captured oracle, S5).
pub fn writePid(alloc: Allocator, pid_file: []const u8, pid: i64) bool {
    const dir = std.fs.path.dirname(pid_file) orelse return false;
    iog.makePath(iog.cwd(), dir) catch return false;
    const file = iog.createFileAbsolute(pid_file, .{}) catch return false;
    defer iog.close(file);
    const text = std.fmt.allocPrint(alloc, "{d}", .{pid}) catch return false;
    defer alloc.free(text);
    iog.fileWriteAll(file, text) catch return false;
    return true;
}

// ---------------------------------------------------------------------------
// The tool
// ---------------------------------------------------------------------------

/// The two actions the schema names.
pub const Action = enum { status, kick };

/// The action of one call, or null when the arguments are not the schema's
/// shape.
pub fn actionOf(args: Value) ?Action {
    if (args != .object) return null;
    const action = args.object.get("action") orelse return null;
    if (action != .string) return null;
    if (std.mem.eql(u8, action.string, "status")) return .status;
    if (std.mem.eql(u8, action.string, "kick")) return .kick;
    return null;
}

fn execute(ctx: *const plugin.Ctx, args: Value) anyerror!plugin.Outcome {
    return switch (actionOf(args) orelse return invalidArgs(ctx)) {
        .status => statusOutcome(ctx),
        .kick => kickOutcome(ctx),
    };
}

fn invalidArgs(ctx: *const plugin.Ctx) plugin.Outcome {
    return .{
        .text = std.fmt.allocPrint(ctx.alloc, "invalid {s} arguments", .{name}) catch return .{
            .text = @constCast("invalid sleep_time arguments"),
            .is_err = true,
        },
        .is_err = true,
    };
}

/// `action=status`: the daemon's PID, the PID file's path and whether the
/// process is alive (the captured oracle, S2 and S3).
fn statusOutcome(ctx: *const plugin.Ctx) anyerror!plugin.Outcome {
    const home = ctx.home orelse return noHome(ctx);
    const pid_file = try pidFilePath(ctx.alloc, home);
    defer ctx.alloc.free(pid_file);
    const pid = try readPid(ctx.alloc, pid_file);
    const alive = if (pid) |value| isAlive(value) else false;
    const text = try statusText(ctx.alloc, pid_file, pid, alive);
    errdefer ctx.alloc.free(text);
    const details = try statusDetails(ctx.alloc, pid, alive, pid_file);
    return .{ .text = text, .details_json = details };
}

fn statusDetails(alloc: Allocator, pid: ?f64, alive: bool, pid_file: []const u8) Allocator.Error![]u8 {
    var object: std.json.ObjectMap = .empty;
    defer object.deinit(alloc);
    if (pid) |value| {
        const number = try numberValue(alloc, value);
        defer alloc.free(number);
        try object.put(alloc, "pid", .{ .number_string = number });
    } else {
        try object.put(alloc, "pid", .null);
    }
    try object.put(alloc, "alive", .{ .bool = alive });
    try object.put(alloc, "pidFile", .{ .string = pid_file });
    const value: Value = .{ .object = object };
    return std.json.Stringify.valueAlloc(alloc, value, .{});
}

/// A PID as the details carry it: the number JavaScript would print, so a PID
/// above the 53-bit range keeps the digits the captured oracle records.
fn numberValue(alloc: Allocator, value: f64) Allocator.Error![]u8 {
    var buffer: [64]u8 = undefined;
    const text = jstext.numberText(&buffer, value) catch return error.OutOfMemory;
    return alloc.dupe(u8, text);
}

/// `action=kick`: the one-off `mstore consolidate`, run to completion (the
/// captured oracle, S6).
fn kickOutcome(ctx: *const plugin.Ctx) anyerror!plugin.Outcome {
    // The command is copied before the PATH is read, and the PATH is read as
    // owned bytes: on Windows the borrowed read hands out one buffer that the
    // next read overwrites, and a PATH of several kilobytes does not fit it.
    const bin = try ctx.alloc.dupe(u8, mstoreBin(ctx.env));
    defer ctx.alloc.free(bin);
    const path_env = try ctx.env.getOwned(ctx.alloc, "PATH");
    defer if (path_env) |value| ctx.alloc.free(value);
    const resolved = try resolveBin(ctx.alloc, bin, path_env);
    defer if (resolved) |path| ctx.alloc.free(path);
    const argv = try ctx.alloc.alloc([]const u8, 2);
    defer ctx.alloc.free(argv);
    argv[0] = resolved orelse bin;
    argv[1] = consolidate_argv[0];
    const result = ctx.proc.stream(ctx.alloc, argv, .{
        .on_data = keepAll,
        .cancel = ctx.cancel,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // The extension reports a spawn that never started as exit 127 with
        // the error in stderr (the captured oracle, S6).
        error.SpawnFailed => return spawnFailure(ctx, bin),
        error.OutputTooLarge => return fail(ctx, "the consolidation wrote more output than pz holds", .{}),
    };
    defer result.run.deinit(ctx.alloc);
    // A child the signal ended has no exit code of its own; the extension
    // reports 1 for it (`code ?? 1`).
    const code = result.run.code orelse 1;
    const text = try kickText(ctx.alloc, code, result.run.stdout, result.run.stderr);
    errdefer ctx.alloc.free(text);
    const details = try kickDetails(ctx.alloc, code, result.run.stdout, result.run.stderr);
    return .{ .text = text, .details_json = details, .is_err = code != 0 };
}

/// The result text of a one-off consolidation (the captured oracle, S6).
pub fn kickText(alloc: Allocator, code: i32, stdout: []const u8, stderr: []const u8) Allocator.Error![]u8 {
    if (code == 0) {
        const trimmed = jstext.trim(stdout);
        const body = if (trimmed.len == 0) "(no output)" else trimmed;
        return std.fmt.allocPrint(alloc, "consolidate OK\n{s}", .{body});
    }
    const out = if (stdout.len == 0) "(empty)" else stdout;
    const err = if (stderr.len == 0) "(empty)" else stderr;
    return std.fmt.allocPrint(alloc, "consolidate failed (exit {d})\nstdout: {s}\nstderr: {s}", .{ code, out, err });
}

fn kickDetails(alloc: Allocator, code: i32, stdout: []const u8, stderr: []const u8) Allocator.Error![]u8 {
    var object: std.json.ObjectMap = .empty;
    defer object.deinit(alloc);
    try object.put(alloc, "exitCode", .{ .integer = code });
    try object.put(alloc, "stdout", .{ .string = stdout });
    try object.put(alloc, "stderr", .{ .string = stderr });
    const value: Value = .{ .object = object };
    return std.json.Stringify.valueAlloc(alloc, value, .{});
}

/// A consolidation that never started (the captured oracle, S6).
fn spawnFailure(ctx: *const plugin.Ctx, bin: []const u8) plugin.Outcome {
    const text = std.fmt.allocPrint(ctx.alloc, "consolidate failed (exit 127)\nstdout: (empty)\nstderr: " ++ spawn_failed_text, .{bin}) catch return .{
        .text = @constCast("consolidate failed (exit 127)"),
        .is_err = true,
    };
    return .{ .text = text, .is_err = true };
}

fn noHome(ctx: *const plugin.Ctx) plugin.Outcome {
    return fail(ctx, "no home directory: the daemon's PID file cannot be located", .{});
}

fn fail(ctx: *const plugin.Ctx, comptime fmt: []const u8, fmt_args: anytype) plugin.Outcome {
    const text = std.fmt.allocPrint(ctx.alloc, fmt, fmt_args) catch return .{
        .text = @constCast("sleep_time failed"),
        .is_err = true,
    };
    return .{ .text = text, .is_err = true };
}

/// The stream handler of the one-off consolidation: every byte is kept.
fn keepAll(_: ?*anyopaque, _: []const u8) bool {
    return false;
}

// The tests below run the tool against a fake `mstore` in a temp directory.
// The fake is a `#!/bin/sh` script; the Windows path has no script, so the
// process tests are POSIX-only.

// ---------------------------------------------------------------------------
// Tests: a fake `mstore` on a test PATH. No daemon of the owner, no store and
// no network are touched.
// ---------------------------------------------------------------------------

const testing = std.testing;

/// The environment a test hands the tool: the PATH the fixture sets, the
/// `mstore` command when the test names one, and nothing else.
const FakeEnv = struct {
    path_value: ?[]const u8 = null,
    bin: ?[]const u8 = null,

    fn env(self: *const FakeEnv) plugin.Env {
        return .{ .context = self, .get_fn = get };
    }

    fn get(context: ?*const anyopaque, key: []const u8) ?[]const u8 {
        const self: *const FakeEnv = @ptrCast(@alignCast(context.?));
        if (std.mem.eql(u8, key, "PATH")) return self.path_value;
        if (std.mem.eql(u8, key, mstore_bin_env)) return self.bin;
        return null;
    }
};

test "ENV-WIN: the daemon reads MSTORE_BIN and PATH as two values, and keeps a long PATH" {
    const alloc = testing.allocator;

    // 1. Two reads, one buffer: the daemon's options read the command first and
    //    the PATH second, which left the command holding the PATH's bytes.
    var short_env: plugin.WindowsEnv = .{ .entries = &.{
        .{ .key = mstore_bin_env, .value = "C:\\Tools\\mstore\\mstore.exe" },
        .{ .key = "PATH", .value = "C:\\Windows\\System32" },
    } };
    {
        var inputs = try daemonInputs(alloc, short_env.env());
        defer inputs.deinit();
        try testing.expectEqualStrings("C:\\Tools\\mstore\\mstore.exe", inputs.bin);
        try testing.expectEqualStrings("C:\\Windows\\System32", inputs.path.?);
    }

    // 2. A Windows PATH is several kilobytes, longer than the borrowed read's
    //    buffer, which reads such a value as unset.
    var long_path: [2500]u8 = undefined;
    @memset(&long_path, 'p');
    var long_env: plugin.WindowsEnv = .{ .entries = &.{
        .{ .key = mstore_bin_env, .value = "C:\\Tools\\mstore\\mstore.exe" },
        .{ .key = "PATH", .value = &long_path },
    } };
    try testing.expect(long_env.env().get("PATH") == null);
    var inputs = try daemonInputs(alloc, long_env.env());
    defer inputs.deinit();
    try testing.expectEqualStrings("C:\\Tools\\mstore\\mstore.exe", inputs.bin);
    try testing.expectEqualStrings(&long_path, inputs.path.?);
}

/// A temporary directory with a fake `mstore` first on its PATH, and a home
/// directory under it: the shared Mstore store's PID file lives there.
///
/// The fake is a `#!/bin/sh` script that records the arguments it was given
/// and then does what the test asks for. On Windows a script cannot be
/// started without a shell, so the process tests are POSIX-only.
const Fixture = struct {
    alloc: Allocator,
    tmp: std.testing.TmpDir,
    root: []u8,
    home: []u8,
    path_value: []u8,
    log_path: []u8,
    /// The stub executable the build produced. On Windows it is copied into
    /// the fixture's bin directory as `mstore.exe`; on POSIX the fixture
    /// writes a shell script with the same behaviour.
    stub_exe: []u8,
    /// What the stub does when it runs.
    spec: stub_fixture.Spec = .{},

    fn init(alloc: Allocator, stub_exe: []const u8) !Fixture {
        var fixture: Fixture = .{
            .alloc = alloc,
            .tmp = std.testing.tmpDir(.{}),
            .root = &.{},
            .home = &.{},
            .path_value = &.{},
            .log_path = &.{},
            .stub_exe = &.{},
            // The stub records its arguments as one line of space-joined
            // arguments, the way the shell stub did.
            .spec = .{ .log_format = .joined },
        };
        errdefer fixture.tmp.cleanup();
        fixture.root = try iog.realpathAlloc(alloc, fixture.tmp.dir, ".");
        errdefer alloc.free(fixture.root);
        fixture.home = try std.fs.path.join(alloc, &.{ fixture.root, "home" });
        errdefer alloc.free(fixture.home);
        fixture.path_value = try std.fs.path.join(alloc, &.{ fixture.root, "bin" });
        errdefer alloc.free(fixture.path_value);
        fixture.log_path = try std.fs.path.join(alloc, &.{ fixture.root, "mstore.log" });
        errdefer alloc.free(fixture.log_path);
        fixture.stub_exe = try iog.realpathAlloc(alloc, iog.cwd(), stub_exe);
        errdefer alloc.free(fixture.stub_exe);
        try iog.makePath(fixture.tmp.dir, "bin");
        try iog.makePath(fixture.tmp.dir, "home");
        try stub_fixture.install(alloc, fixture.tmp.dir, "bin", fixture.path_value, "mstore", fixture.stub_exe, fixture.log_path, fixture.spec);
        return fixture;
    }

    fn deinit(self: *Fixture) void {
        self.alloc.free(self.stub_exe);
        self.alloc.free(self.log_path);
        self.alloc.free(self.path_value);
        self.alloc.free(self.home);
        self.alloc.free(self.root);
        self.tmp.cleanup();
    }

    /// What the stub does when it runs: the reply it prints, the code it ends
    /// with and how long it stays alive.
    fn setStub(self: *Fixture, behaviour: stub_fixture.Spec) !void {
        self.spec.log_format = .joined;
        self.spec.exit_code = behaviour.exit_code;
        self.spec.stdout = behaviour.stdout;
        self.spec.stderr = behaviour.stderr;
        self.spec.sleep_ms = behaviour.sleep_ms;
        try stub_fixture.update(self.alloc, self.tmp.dir, "bin", self.path_value, "mstore", self.log_path, self.spec);
    }

    /// The PID file's path under the fixture's home.
    fn pidFile(self: *Fixture) ![]u8 {
        return pidFilePath(self.alloc, self.home);
    }

    /// Writes the PID file with `text`.
    fn writePidFile(self: *Fixture, text: []const u8) !void {
        const path = try self.pidFile();
        defer self.alloc.free(path);
        const dir = std.fs.path.dirname(path).?;
        try iog.makePath(self.tmp.dir, self.relative(dir));
        try iog.writeFile(self.tmp.dir, self.relative(path), text);
    }

    /// The path relative to the fixture's root, which is the temp directory
    /// the fixture writes through.
    fn relative(self: *const Fixture, path: []const u8) []const u8 {
        if (std.mem.startsWith(u8, path, self.root) and path.len > self.root.len) return path[self.root.len + 1 ..];
        return path;
    }

    /// The arguments the fake recorded, one per line.
    fn log(self: *Fixture, alloc: Allocator) ![]u8 {
        const file = iog.openFileAbsolute(self.log_path, .{}) catch return try alloc.dupe(u8, "");
        defer iog.close(file);
        return iog.readFileAllocHandle(alloc, file, 1024 * 1024);
    }

    /// The recorded arguments, once the fake has written `needle` into them.
    /// The fake writes its line when it starts, so a test that reads the log
    /// right after the spawn waits for it.
    fn waitForLog(self: *Fixture, alloc: Allocator, needle: []const u8) ![]u8 {
        var attempt: usize = 0;
        while (attempt < 200) : (attempt += 1) {
            const text = try self.log(alloc);
            if (std.mem.indexOf(u8, text, needle) != null) return text;
            alloc.free(text);
            iog.sleepNs(10 * std.time.ns_per_ms) catch {};
        }
        return self.log(alloc);
    }
};

/// The caller's abort, as the tool loop hands it to a tool.
const Cancel = struct {
    flag: bool = false,
    cancel_src: tools.CancelSrc = .{ .vt = &Bind.vt },

    const Bind = tools.CancelSrc.Bind(@This(), isCanceled);

    fn isCanceled(self: *@This()) bool {
        return self.flag;
    }
};

fn argsOf(alloc: Allocator, raw: []const u8) !std.json.Parsed(Value) {
    return std.json.parseFromSlice(Value, alloc, raw, .{ .allocate = .alloc_always, .parse_numbers = false });
}

test "P13 the tool's name, schema and description are the captured ones" {
    try testing.expectEqualStrings("sleep_time", spec.name);
    try testing.expectEqualStrings("sleep_time", name);
    try testing.expectEqualStrings("Sleep-time", label);
    try testing.expectEqualStrings("sleep_time.ts", extension_file);
    try testing.expectEqualStrings(schema_json, spec.schema_json);
    // The captured schema, byte for byte: the oracle records this digest for
    // the extension's own parameters (`S1-schema-vs-pz-argument-corpus`).
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(schema_json, &digest, .{});
    try testing.expectEqualStrings(schema_sha256, &std.fmt.bytesToHex(digest, .lower));
    const parsed = try std.json.parseFromSlice(Value, testing.allocator, schema_json, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("object", parsed.value.object.get("type").?.string);
    const required = parsed.value.object.get("required").?.array.items;
    try testing.expectEqual(@as(usize, 1), required.len);
    try testing.expectEqualStrings("action", required[0].string);
    const action = parsed.value.object.get("properties").?.object.get("action").?.object;
    try testing.expectEqualStrings("string", action.get("type").?.string);
    const values = action.get("enum").?.array.items;
    try testing.expectEqual(@as(usize, 2), values.len);
    try testing.expectEqualStrings("status", values[0].string);
    try testing.expectEqualStrings("kick", values[1].string);
    try testing.expectEqualStrings("status=show daemon PID + liveness; kick=run mstore consolidate immediately.", action.get("description").?.string);
    // The description is the extension's own words.
    try testing.expectEqualStrings(description, spec.description);
    try testing.expect(std.mem.indexOf(u8, spec.description, "mstore consolidate") != null);
    // The extension file matches by its name: the captured inventory records
    // the name and never the file's bytes.
    try testing.expect(spec.ext == .unpinned);
    try testing.expectEqualStrings("sleep_time.ts", spec.ext.unpinned.name);
    // Pi deactivates extension tools in Plan mode.
    try testing.expect(!spec.plan);
    // The tool runs a local program; it opens no connection of its own.
    try testing.expect(!spec.network);
}

test "P13 the PID file is read the way JavaScript's parseInt reads it" {
    // The captured oracle's S2 cases.
    try testing.expectEqual(@as(?f64, 123), parsePid("123"));
    try testing.expectEqual(@as(?f64, 123), parsePid("123\n"));
    try testing.expectEqual(@as(?f64, 123), parsePid("123\r\n"));
    try testing.expectEqual(@as(?f64, 42), parsePid("  42  "));
    try testing.expectEqual(@as(?f64, 7), parsePid("+7"));
    try testing.expectEqual(@as(?f64, 7), parsePid("007"));
    try testing.expectEqual(@as(?f64, 12), parsePid("12abc"));
    try testing.expectEqual(@as(?f64, 1), parsePid("1e3"));
    try testing.expectEqual(@as(?f64, 12), parsePid("12.5"));
    try testing.expectEqual(@as(?f64, 1), parsePid("1_000"));
    try testing.expectEqual(@as(?f64, 1.2345678901234567e19), parsePid("12345678901234567890"));
    // A number that is not above zero, and a file that names no number, name
    // no process.
    try testing.expectEqual(@as(?f64, null), parsePid(""));
    try testing.expectEqual(@as(?f64, null), parsePid("   \n\t "));
    try testing.expectEqual(@as(?f64, null), parsePid("abc"));
    try testing.expectEqual(@as(?f64, null), parsePid("-5"));
    try testing.expectEqual(@as(?f64, null), parsePid("0"));
    try testing.expectEqual(@as(?f64, null), parsePid("+0"));
    try testing.expectEqual(@as(?f64, null), parsePid("-0"));
    try testing.expectEqual(@as(?f64, null), parsePid("0x10"));
}

test "P13 status names a live daemon, a stale PID and a missing PID file" {
    const alloc = testing.allocator;
    const build_options = @import("build_options");
    var fixture = try Fixture.init(alloc, build_options.stub_cli_path);
    defer fixture.deinit();
    var env: FakeEnv = .{ .path_value = fixture.path_value };
    var ctx: plugin.Ctx = .{ .alloc = alloc, .env = env.env(), .home = fixture.home };

    // No PID file at all.
    var args = try argsOf(alloc, "{\"action\":\"status\"}");
    defer args.deinit();
    const first = try statusTextOf(alloc, &ctx, args.value);
    defer alloc.free(first);
    try testing.expectEqualStrings("no PID file found \u{2014} daemon may not be running", first);
    const outcome = try execute(&ctx, args.value);
    defer outcome.deinit(alloc);
    const details = try std.json.parseFromSlice(Value, alloc, outcome.details_json.?, .{});
    defer details.deinit();
    try testing.expect(details.value.object.get("pid").? == .null);
    try testing.expect(!details.value.object.get("alive").?.bool);
    const pid_file = try fixture.pidFile();
    defer alloc.free(pid_file);
    try testing.expectEqualStrings(pid_file, details.value.object.get("pidFile").?.string);

    // A PID file that names a process that is not there.
    try fixture.writePidFile("2147483647");
    const stale_text = try statusTextOf(alloc, &ctx, args.value);
    defer alloc.free(stale_text);
    const stale = try std.fmt.allocPrint(alloc, "daemon NOT running \u{2014} stale PID 2147483647 in {s}", .{pid_file});
    defer alloc.free(stale);
    try testing.expectEqualStrings(stale, stale_text);

    // A PID file that names this very process: the daemon is alive.
    if (comptime builtin.os.tag != .windows) {
        const own = getpid();
        var own_text: [32]u8 = undefined;
        const own_written = try std.fmt.bufPrint(&own_text, "{d}", .{own});
        try fixture.writePidFile(own_written);
        const alive_text = try statusTextOf(alloc, &ctx, args.value);
        defer alloc.free(alive_text);
        const alive = try std.fmt.allocPrint(alloc, "daemon alive (PID {s})", .{own_written});
        defer alloc.free(alive);
        try testing.expectEqualStrings(alive, alive_text);
    }
}

/// The text of one `status` call, owned by the caller.
fn statusTextOf(alloc: Allocator, ctx: *const plugin.Ctx, args: Value) ![]u8 {
    var outcome = try execute(ctx, args);
    defer outcome.deinit(alloc);
    return try alloc.dupe(u8, outcome.text);
}

test "P13 kick runs the one-off consolidation and reports its output" {
    const alloc = testing.allocator;
    const build_options = @import("build_options");
    var fixture = try Fixture.init(alloc, build_options.stub_cli_path);
    try fixture.setStub(.{ .stdout = "consolidated 3 nodes\n" });
    defer fixture.deinit();
    var env: FakeEnv = .{ .path_value = fixture.path_value };
    var ctx: plugin.Ctx = .{ .alloc = alloc, .env = env.env(), .home = fixture.home };

    var args = try argsOf(alloc, "{\"action\":\"kick\"}");
    defer args.deinit();
    var outcome = try execute(&ctx, args.value);
    defer outcome.deinit(alloc);
    try testing.expect(!outcome.is_err);
    try testing.expectEqualStrings("consolidate OK\nconsolidated 3 nodes", outcome.text);
    const details = try std.json.parseFromSlice(Value, alloc, outcome.details_json.?, .{});
    defer details.deinit();
    try testing.expectEqual(@as(i64, 0), details.value.object.get("exitCode").?.integer);
    try testing.expectEqualStrings("consolidated 3 nodes\n", details.value.object.get("stdout").?.string);
    try testing.expectEqualStrings("", details.value.object.get("stderr").?.string);

    // The command is the one-off consolidation, and nothing else.
    const log = try fixture.log(alloc);
    defer alloc.free(log);
    try testing.expectEqualStrings("consolidate\n", log);
}

test "P13 kick reports a failed consolidation with its stdout and stderr" {
    const alloc = testing.allocator;
    const build_options = @import("build_options");
    var fixture = try Fixture.init(alloc, build_options.stub_cli_path);
    try fixture.setStub(.{ .exit_code = 1, .stdout = "partial", .stderr = "boom" });
    defer fixture.deinit();
    var env: FakeEnv = .{ .path_value = fixture.path_value };
    var ctx: plugin.Ctx = .{ .alloc = alloc, .env = env.env(), .home = fixture.home };

    var args = try argsOf(alloc, "{\"action\":\"kick\"}");
    defer args.deinit();
    var outcome = try execute(&ctx, args.value);
    defer outcome.deinit(alloc);
    try testing.expect(outcome.is_err);
    try testing.expectEqualStrings("consolidate failed (exit 1)\nstdout: partial\nstderr: boom", outcome.text);
}

test "P13 a cancelled consolidation stops the child and reports the failure" {
    const alloc = testing.allocator;
    const build_options = @import("build_options");
    var fixture = try Fixture.init(alloc, build_options.stub_cli_path);
    // The stub stays alive until it is killed, so the cancel has a child to
    // end.
    try fixture.setStub(.{ .sleep_ms = 30_000 });
    defer fixture.deinit();
    var env: FakeEnv = .{ .path_value = fixture.path_value };
    var cancel: Cancel = .{};
    cancel.flag = true;
    var ctx: plugin.Ctx = .{ .alloc = alloc, .env = env.env(), .home = fixture.home, .cancel = &cancel.cancel_src };

    var args = try argsOf(alloc, "{\"action\":\"kick\"}");
    defer args.deinit();
    var outcome = try execute(&ctx, args.value);
    defer outcome.deinit(alloc);
    try testing.expect(outcome.is_err);
    // A child the signal ended has no exit code of its own: the extension
    // reports 1 for it (`code ?? 1`).
    try testing.expectEqualStrings("consolidate failed (exit 1)\nstdout: (empty)\nstderr: (empty)", outcome.text);
}

test "P13 the daemon is started once, and a stale PID is replaced" {
    const alloc = testing.allocator;
    const build_options = @import("build_options");
    var fixture = try Fixture.init(alloc, build_options.stub_cli_path);
    // The daemon stays alive until the test ends it.
    try fixture.setStub(.{ .sleep_ms = 30_000 });
    defer fixture.deinit();
    const opts: DaemonOptions = .{ .home = fixture.home, .path = fixture.path_value };

    // No PID file: the daemon is started and its PID is written down.
    const first = try ensureDaemon(alloc, opts);
    try testing.expect(first.started);
    try testing.expect(!first.already_running);
    try testing.expect(first.pid_file_written);
    const pid_file = try fixture.pidFile();
    defer alloc.free(pid_file);
    const written = try iog.openFileAbsolute(pid_file, .{});
    defer iog.close(written);
    const text = try iog.readFileAllocHandle(alloc, written, 1024);
    defer alloc.free(text);
    var pid_text: [32]u8 = undefined;
    try testing.expectEqualStrings(try std.fmt.bufPrint(&pid_text, "{d}", .{first.pid.?}), text);
    defer killProcess(first.pid.?);

    // The PID file names a live daemon: no second one is started.
    const second = try ensureDaemon(alloc, opts);
    try testing.expect(!second.started);
    try testing.expect(second.already_running);

    // The command is the daemon with its interval. The fake writes its log
    // when it starts, so the test waits for the line.
    const log = try fixture.waitForLog(alloc, "daemon");
    defer alloc.free(log);
    try testing.expectEqualStrings("daemon --interval-s 3600\n", log);

    // A stale PID: the daemon is started again and the PID file is rewritten.
    try fixture.writePidFile("2147483647");
    const third = try ensureDaemon(alloc, opts);
    try testing.expect(third.started);
    try testing.expect(!third.already_running);
    try testing.expect(third.pid_file_written);
    defer killProcess(third.pid.?);
    const rewritten = try iog.openFileAbsolute(pid_file, .{});
    defer iog.close(rewritten);
    const rewritten_text = try iog.readFileAllocHandle(alloc, rewritten, 1024);
    defer alloc.free(rewritten_text);
    var third_text: [32]u8 = undefined;
    try testing.expectEqualStrings(try std.fmt.bufPrint(&third_text, "{d}", .{third.pid.?}), rewritten_text);
}

/// The names of the memory store are the user's (`names.zig`): called once after
/// the `hub` block of the settings is read.
pub fn applyNames() void {
    mstore_bin_env = hubnames.real("MSTORE_BIN");
    default_mstore_bin = hubnames.real("mstore");
    memory_dir[3] = hubnames.real("mstore");
}
