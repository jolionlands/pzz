//! The bytes that put a terminal back after a crash, and the write that sends
//! them from a panic, where no allocator, Io or TUI state can be trusted.
const std = @import("std");
const builtin = @import("builtin");

/// Mouse and focus reporting off (every mode the TUI may set), bracketed paste
/// off, the Kitty keyboard flags popped and the cursor shown. The alternate screen is
/// left as it is: in the inline layout leaving it would move the cursor.
pub const sequence = "\x1b[?1000l\x1b[?1002l\x1b[?1003l\x1b[?1006l\x1b[?1004l\x1b[?2004l\x1b[<u\x1b[?25h";

extern "kernel32" fn GetStdHandle(nStdHandle: std.os.windows.DWORD) callconv(.winapi) ?std.os.windows.HANDLE;
extern "kernel32" fn GetConsoleMode(hConsoleHandle: std.os.windows.HANDLE, lpMode: *std.os.windows.DWORD) callconv(.winapi) c_int;
extern "kernel32" fn WriteFile(hFile: std.os.windows.HANDLE, lpBuffer: [*]const u8, nNumberOfBytesToWrite: std.os.windows.DWORD, lpNumberOfBytesWritten: *std.os.windows.DWORD, lpOverlapped: ?*anyopaque) callconv(.winapi) c_int;

/// Writes `sequence` to stdout when stdout is a console whose VT output is on,
/// which is the case while the TUI runs. A pipe, a file or a console without VT
/// processing gets nothing, so `-p` output and redirected runs stay clean.
/// Windows only, like the crash breadcrumb in `app/runtime.zig`.
pub fn write() void {
    if (builtin.os.tag != .windows) return;
    const w = std.os.windows;
    const handle = GetStdHandle(@bitCast(@as(i32, -11))) orelse return; // STD_OUTPUT_HANDLE
    if (handle == w.INVALID_HANDLE_VALUE) return;
    var mode: w.DWORD = 0;
    if (GetConsoleMode(handle, &mode) == 0) return;
    if (mode & 0x0004 == 0) return; // ENABLE_VIRTUAL_TERMINAL_PROCESSING
    var written: w.DWORD = 0;
    _ = WriteFile(handle, sequence.ptr, sequence.len, &written, null);
}
