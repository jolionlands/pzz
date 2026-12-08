//! Test helper for the bash cancel tests: a child that traps CTRL_BREAK_EVENT.
//! It prints READY once its handler is installed, prints BREAK for each break it
//! receives and ignores it, then sleeps. Only a kill ends it early.
const builtin = @import("builtin");
const std = @import("std");
const win = std.os.windows;

extern "kernel32" fn SetConsoleCtrlHandler(handler: ?*const fn (win.DWORD) callconv(.winapi) c_int, add: c_int) callconv(.winapi) c_int;
extern "kernel32" fn GetStdHandle(nStdHandle: win.DWORD) callconv(.winapi) ?win.HANDLE;
extern "kernel32" fn WriteFile(hFile: win.HANDLE, lpBuffer: [*]const u8, nNumberOfBytesToWrite: win.DWORD, lpNumberOfBytesWritten: ?*win.DWORD, lpOverlapped: ?*anyopaque) callconv(.winapi) c_int;
extern "kernel32" fn Sleep(dwMilliseconds: win.DWORD) callconv(.winapi) void;

const CTRL_BREAK_EVENT: win.DWORD = 1;
const STD_OUTPUT_HANDLE: win.DWORD = @bitCast(@as(i32, -11));

fn say(msg: []const u8) void {
    const out = GetStdHandle(STD_OUTPUT_HANDLE) orelse return;
    var written: win.DWORD = 0;
    _ = WriteFile(out, msg.ptr, @intCast(msg.len), &written, null);
}

fn onCtrl(ctrl: win.DWORD) callconv(.winapi) c_int {
    if (ctrl != CTRL_BREAK_EVENT) return 0;
    say("BREAK\n");
    return 1; // trapped: the default handler, which exits the process, does not run
}

pub fn main() void {
    if (builtin.os.tag != .windows) return;
    if (SetConsoleCtrlHandler(&onCtrl, 1) == 0) std.process.exit(3);
    say("READY\n");
    // Sleep up to 30 s; the parent kills this process long before that.
    var waited: u32 = 0;
    while (waited < 30_000) : (waited += 100) Sleep(100);
}
