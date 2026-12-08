//! Slice C increment 2: how Pi 0.85.1 starts a PowerShell command, as a module the bash machinery calls.
//! Source: `dist/core/tools/powershell.js` over `bash.js` and `dist/utils/shell.js` (line numbers below).
//!
//!   * the command text is `try { [Console]::OutputEncoding=[System.Text.Encoding]::UTF8 } catch {}` and a
//!     real newline, then the model's command (`powershell.js:4,12`);
//!   * the shell is the first `pwsh.exe`, else the first `powershell.exe`, found on the PATH (`shell.js:103-114`;
//!     Pi asks `where`, which also looks in the working directory first; pz scans absolute PATH entries only,
//!     owner ruling T11/D10), the arguments `-NoProfile -NonInteractive -ExecutionPolicy Bypass -Command <text>`;
//!   * the order of refusals (`bash.js:38-48`): `Invalid timeout: ...` before anything, an aborted call, the shell
//!     resolution errors (`The powershell tool is only available on Windows.`, `No PowerShell executable found. ...`),
//!     then `Working directory does not exist: <cwd>\nCannot execute PowerShell commands.`;
//!   * the child gets the working directory as given (no `realpath`), stdin ignored, stdout and stderr piped into one
//!     accumulator whose spill file is `pi-powershell-<hex>.log` (`bash.js:49-56,158`); the environment is
//!     `pi_shell.prepareEnv` plus the five `PI_*` names (`bash.zig putPiEnv`).
//! Everything after the child starts (exit code text, `(no output)`, truncation notices, timeout and abort kills)
//! is the shared bash machinery with the shell name `PowerShell`.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");

const Allocator = std.mem.Allocator;
const is_windows = builtin.os.tag == .windows;

pub const shell_name = "PowerShell";
pub const temp_prefix = "pi-powershell";
pub const utf8_prefix = "try { [Console]::OutputEncoding=[System.Text.Encoding]::UTF8 } catch {}\n";
pub const fixed_args = [_][]const u8{ "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-Command" };
pub const max_timeout_ms: f64 = 2_147_483_647;

pub const not_windows_text = "The powershell tool is only available on Windows.";
pub const no_shell_text = "No PowerShell executable found. Install PowerShell or add powershell.exe/pwsh.exe to PATH.";

/// `resolveTimeoutMs` (`bash.js:12-25`): null `timeout` is no timeout.
pub const Timeout = union(enum) {
    none,
    ms: f64,
    /// Pi's error message.
    invalid: []const u8,
};

pub fn resolveTimeout(timeout: ?f64) Timeout {
    const seconds = timeout orelse return .none;
    if (!std.math.isFinite(seconds) or seconds <= 0) return .{ .invalid = "Invalid timeout: must be a finite number of seconds" };
    const ms = seconds * 1000;
    if (ms > max_timeout_ms) return .{ .invalid = "Invalid timeout: maximum is 2147483.647 seconds" };
    return .{ .ms = ms };
}

/// The text handed to `-Command`.
pub fn commandText(alloc: Allocator, command: []const u8) Allocator.Error![]u8 {
    return std.mem.concat(alloc, u8, &.{ utf8_prefix, command });
}

fn isAbsolutePath(path: []const u8) bool {
    if (path.len >= 3 and std.ascii.isAlphabetic(path[0]) and path[1] == ':' and (path[2] == '\\' or path[2] == '/')) return true;
    return path.len >= 2 and (path[0] == '\\' or path[0] == '/') and (path[1] == '\\' or path[1] == '/');
}

fn exists(path: []const u8) bool {
    const stat = iog.statFile(iog.cwd(), path) catch return false;
    return stat.kind != .directory;
}

/// The first `name` (for example `pwsh.exe`) in an absolute entry of `path_env`; owned, or null.
pub fn findOnPath(alloc: Allocator, path_env: []const u8, name: []const u8) Allocator.Error!?[]u8 {
    var it = std.mem.splitScalar(u8, path_env, ';');
    while (it.next()) |raw| {
        const entry = std.mem.trim(u8, raw, "\"");
        if (entry.len == 0 or !isAbsolutePath(entry)) continue;
        const candidate = try std.fmt.allocPrint(alloc, "{s}\\{s}", .{ std.mem.trimEnd(u8, entry, "/\\"), name });
        if (exists(candidate)) return candidate;
        alloc.free(candidate);
    }
    return null;
}

pub const Request = struct {
    command: []const u8,
    /// `ctx.cwd`, as given.
    cwd: []const u8,
    timeout: ?f64 = null,
    /// The `PATH` text of the process environment.
    path_env: ?[]const u8 = null,
    /// Pi runs on Windows only; false answers `not_windows_text` (tests set it on any host).
    windows: bool = is_windows,
    aborted: bool = false,
};

pub const Plan = union(enum) {
    /// The command to run.
    run: Run,
    /// A refusal: the exact message of the error Pi throws (the tool turns it into an error result).
    refused: Refusal,

    pub fn deinit(self: Plan, alloc: Allocator) void {
        switch (self) {
            .run => |run| {
                for (run.argv) |item| alloc.free(item);
                alloc.free(run.argv);
            },
            .refused => |refusal| alloc.free(refusal.text),
        }
    }
};

pub const Run = struct {
    /// `[shell, -NoProfile, -NonInteractive, -ExecutionPolicy, Bypass, -Command, <prefix + command>]`.
    argv: [][]u8,
    timeout_ms: ?f64,
};

pub const Refusal = struct {
    text: []u8,
    /// `aborted` is the one refusal bash.js raises as a bare `aborted`, which the tool reports as `Command aborted`.
    aborted: bool = false,
};

fn refuse(alloc: Allocator, comptime fmt: []const u8, args: anytype) Allocator.Error!Plan {
    return .{ .refused = .{ .text = try std.fmt.allocPrint(alloc, fmt, args) } };
}

/// What Pi does before the shell starts, in Pi's order (`bash.js:38-48`, `shell.js:103-114`).
pub fn plan(alloc: Allocator, request: Request) Allocator.Error!Plan {
    const timeout_ms: ?f64 = switch (resolveTimeout(request.timeout)) {
        .none => null,
        .ms => |ms| ms,
        .invalid => |text| return refuse(alloc, "{s}", .{text}),
    };
    if (request.aborted) return .{ .refused = .{ .text = try alloc.dupe(u8, "aborted"), .aborted = true } };
    if (!request.windows) return refuse(alloc, "{s}", .{not_windows_text});
    const path_env = request.path_env orelse "";
    const shell = (try findOnPath(alloc, path_env, "pwsh.exe")) orelse (try findOnPath(alloc, path_env, "powershell.exe")) orelse
        return refuse(alloc, "{s}", .{no_shell_text});
    var shell_owned = true;
    errdefer if (shell_owned) alloc.free(shell);
    // `fsAccess(cwd, F_OK)`: any failure is "does not exist".
    if (!pathExists(request.cwd)) {
        shell_owned = false;
        alloc.free(shell);
        return refuse(alloc, "Working directory does not exist: {s}\nCannot execute {s} commands.", .{ request.cwd, shell_name });
    }
    const argv = try alloc.alloc([]u8, fixed_args.len + 2);
    var made: usize = 0;
    errdefer {
        for (argv[0..made]) |item| alloc.free(item);
        alloc.free(argv);
    }
    argv[0] = shell;
    shell_owned = false;
    made = 1;
    for (fixed_args, 1..) |arg, i| {
        argv[i] = try alloc.dupe(u8, arg);
        made += 1;
    }
    argv[fixed_args.len + 1] = try commandText(alloc, request.command);
    return .{ .run = .{ .argv = argv, .timeout_ms = timeout_ms } };
}

fn pathExists(path: []const u8) bool {
    if (path.len == 0 or std.mem.indexOfScalar(u8, path, 0) != null) return false;
    _ = iog.statFile(iog.cwd(), path) catch return false;
    return true;
}

/// The name Pi's spill file gets: `pi-powershell-<16 hex>.log` (the hex is random per call).
pub fn spillName(buf: *[40]u8, random: [8]u8) []const u8 {
    const hex = std.fmt.bytesToHex(random, .lower);
    return std.fmt.bufPrint(buf, "{s}-{s}.log", .{ temp_prefix, &hex }) catch unreachable;
}
