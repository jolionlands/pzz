//! A new session in a window of its own, so the session the user leaves
//! keeps running.
//!
//! pz runs one session per process. The command center's "new session" used
//! to replace the session in this process (refused while a turn ran) or end
//! the run to start over in another folder, so the session left behind
//! stopped. It now starts a second pz: the same executable, the same
//! environment (the launcher's hub and profile variables reach it because a
//! child inherits them) and the same command line, in the chosen folder,
//! behind `fresh_flag`. That flag makes the new process start a new session
//! whatever session flags the command line carries, by the rule a project
//! switch applies (`cli.ProjectSwitch.Session.fresh`). Windows hands a new
//! console to the default terminal, Windows Terminal on Windows 11.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const bash = @import("../core/tools/bash.zig");

/// The first argument of a process this module starts. It is not a command
/// line a person writes: `app.run` takes it off before the parser sees the
/// rest, as it does `--child`.
pub const fresh_flag = "--fresh-session";

pub const Args = struct {
    fresh: bool,
    args: []const []const u8,
};

/// The run's own arguments, without `fresh_flag` when it leads them.
pub fn takeFreshFlag(args: []const []const u8) Args {
    if (args.len > 0 and std.mem.eql(u8, args[0], fresh_flag)) return .{ .fresh = true, .args = args[1..] };
    return .{ .fresh = false, .args = args };
}

/// The command line of the new session's process: the executable,
/// `fresh_flag`, then the run's own arguments, quoted for CreateProcessW.
pub fn commandLine(alloc: std.mem.Allocator, exe: []const u8, args: []const []const u8) ![]u8 {
    var cmd: std.ArrayList(u8) = .empty;
    errdefer cmd.deinit(alloc);
    try bash.appendWinArg(alloc, &cmd, exe);
    try cmd.append(alloc, ' ');
    try cmd.appendSlice(alloc, fresh_flag);
    for (args) |arg| {
        try cmd.append(alloc, ' ');
        try bash.appendWinArg(alloc, &cmd, arg);
    }
    return cmd.toOwnedSlice(alloc);
}

/// Starts a new session of this pz in `project`, in a new console window.
/// The session that calls it is not touched.
pub fn open(alloc: std.mem.Allocator, project: []const u8, args: []const []const u8) !void {
    if (builtin.os.tag != .windows) return error.SessionWindowUnsupported;
    const exe = try iog.selfExePathAlloc(alloc);
    defer alloc.free(exe);
    const line = try commandLine(alloc, exe, args);
    defer alloc.free(line);
    const line_w = try std.unicode.utf8ToUtf16LeAllocZ(alloc, line);
    defer alloc.free(line_w);
    const dir_w = try std.unicode.utf8ToUtf16LeAllocZ(alloc, project);
    defer alloc.free(dir_w);
    try spawn(line_w, dir_w);
}

const win = std.os.windows;

const ProcessInfo = extern struct {
    hProcess: win.HANDLE,
    hThread: win.HANDLE,
    dwProcessId: win.DWORD,
    dwThreadId: win.DWORD,
};

const create_new_console: win.DWORD = 0x0000_0010;

extern "kernel32" fn CreateProcessW(
    lpApplicationName: ?[*:0]const u16,
    lpCommandLine: [*:0]u16,
    lpProcessAttributes: ?*anyopaque,
    lpThreadAttributes: ?*anyopaque,
    bInheritHandles: c_int,
    dwCreationFlags: win.DWORD,
    lpEnvironment: ?*anyopaque,
    lpCurrentDirectory: ?[*:0]const u16,
    lpStartupInfo: *win.STARTUPINFOW,
    lpProcessInformation: *ProcessInfo,
) callconv(.winapi) c_int;

fn spawn(line: [:0]u16, dir: [:0]const u16) !void {
    var startup = std.mem.zeroes(win.STARTUPINFOW);
    startup.cb = @sizeOf(win.STARTUPINFOW);
    var info: ProcessInfo = undefined;
    // No handles are inherited, and a null environment is this process's
    // own: the new session reads the same hub, profile and MCP settings.
    if (CreateProcessW(null, line.ptr, null, null, 0, create_new_console, null, dir.ptr, &startup, &info) == 0)
        return error.SessionWindowSpawnFailed;
    win.CloseHandle(info.hThread);
    win.CloseHandle(info.hProcess);
}

test "a new session's command line is pz, the fresh flag, then the run's own arguments" {
    const alloc = std.testing.allocator;
    const line = try commandLine(alloc, "C:\\Program Files\\pz\\pz.exe", &.{ "--model", "hub/host/lane", "--append-system-prompt", "say \"hi\"", "C:\\dir with space\\" });
    defer alloc.free(line);
    try std.testing.expectEqualStrings(
        "\"C:\\Program Files\\pz\\pz.exe\" --fresh-session --model hub/host/lane --append-system-prompt \"say \\\"hi\\\"\" \"C:\\dir with space\\\\\"",
        line,
    );
}

test "the fresh flag is taken off only when it leads the arguments" {
    const led = takeFreshFlag(&.{ "--fresh-session", "-c", "--model", "m" });
    try std.testing.expect(led.fresh);
    try std.testing.expectEqual(@as(usize, 3), led.args.len);
    try std.testing.expectEqualStrings("-c", led.args[0]);

    const later = takeFreshFlag(&.{ "--model", "--fresh-session" });
    try std.testing.expect(!later.fresh);
    try std.testing.expectEqual(@as(usize, 2), later.args.len);

    const none = takeFreshFlag(&.{});
    try std.testing.expect(!none.fresh);
}
