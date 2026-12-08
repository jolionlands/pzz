//! Test helper for the Pi bash environment tests (CB3). It stands in for Git Bash (`bash -c <command>`) and
//! prints the environment it was started with, one NAME=VALUE per line, in the order the system gives it. Its
//! arguments are ignored. Windows only, like the shell it replaces.
const builtin = @import("builtin");
const std = @import("std");
const win = std.os.windows;

extern "kernel32" fn GetStdHandle(nStdHandle: win.DWORD) callconv(.winapi) ?win.HANDLE;
extern "kernel32" fn WriteFile(hFile: win.HANDLE, lpBuffer: [*]const u8, nNumberOfBytesToWrite: win.DWORD, lpNumberOfBytesWritten: ?*win.DWORD, lpOverlapped: ?*anyopaque) callconv(.winapi) c_int;

const STD_OUTPUT_HANDLE: win.DWORD = @bitCast(@as(i32, -11));

fn writeAll(out: win.HANDLE, bytes: []const u8) bool {
    var rest = bytes;
    while (rest.len != 0) {
        var written: win.DWORD = 0;
        if (WriteFile(out, rest.ptr, @intCast(@min(rest.len, 1 << 20)), &written, null) == 0 or written == 0) return false;
        rest = rest[written..];
    }
    return true;
}

pub fn main() u8 {
    if (builtin.os.tag != .windows) return 0;
    const out = GetStdHandle(STD_OUTPUT_HANDLE) orelse return 2;
    const alloc = std.heap.page_allocator;
    // The block is a run of NUL-terminated UTF-16 entries ended by an empty one.
    var entry: [*]const u16 = @ptrCast(win.peb().ProcessParameters.Environment);
    while (entry[0] != 0) {
        var len: usize = 0;
        while (entry[len] != 0) len += 1;
        const line = std.unicode.utf16LeToUtf8Alloc(alloc, entry[0..len]) catch return 3;
        defer alloc.free(line);
        if (!writeAll(out, line) or !writeAll(out, "\n")) return 4;
        entry += len + 1;
    }
    return 0;
}
