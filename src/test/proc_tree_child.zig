//! Test helper for the P23-TREE process-tree tests on Windows: the leader,
//! child and grandchild of the fixture tree, started in milliseconds.
//!
//! The PowerShell scripts it replaces cost three cold `powershell.exe` starts.
//! Under the full suite's load on a GitHub runner that outlasted the request's
//! deadline: the tree was stopped before it was up, and the rows that judge
//! "stops descendants" failed reading a pid file no process had written.
//!
//! `proc-tree-child print <stdout> <stderr> <code>` writes the two ASCII words
//! (no newline) and exits with the code; `proc-tree-child sleep` sleeps 20 s.
//! They replace single `powershell.exe -Command` starts, which outlasted a 5 s
//! request deadline on the same runner.
//!
//! `proc-tree-child leader|child|grand <root> [silent|flood]`
//!   leader: starts `child`, writes `<root>\leader.pid`, waits until
//!           `<root>\grand.pid` exists, writes 20 bytes to stdout in `flood`
//!           mode, then waits for the child.
//!   child:  starts `grand`, writes `<root>\child.pid`, then waits for it.
//!   grand:  writes `<root>\grand.pid`, then sleeps 20 s.
//! A process is started without a console and without inherited handles, so it
//! holds none of its parent's pipes, and it stays in the job its parent is in.
//! A pid file is written under a temporary name and renamed, so a reader never
//! sees a partial number. `<root>` must not end in a backslash or hold a quote.
const builtin = @import("builtin");
const std = @import("std");
const win = std.os.windows;

const StartupInfo = extern struct {
    cb: win.DWORD,
    reserved: ?[*:0]u16 = null,
    desktop: ?[*:0]u16 = null,
    title: ?[*:0]u16 = null,
    x: win.DWORD = 0,
    y: win.DWORD = 0,
    x_size: win.DWORD = 0,
    y_size: win.DWORD = 0,
    x_chars: win.DWORD = 0,
    y_chars: win.DWORD = 0,
    fill_attribute: win.DWORD = 0,
    flags: win.DWORD = 0,
    show_window: u16 = 0,
    reserved2_len: u16 = 0,
    reserved2: ?*u8 = null,
    std_input: ?win.HANDLE = null,
    std_output: ?win.HANDLE = null,
    std_error: ?win.HANDLE = null,
};

const ProcessInfo = extern struct {
    process: win.HANDLE,
    thread: win.HANDLE,
    process_id: win.DWORD,
    thread_id: win.DWORD,
};

extern "kernel32" fn GetCommandLineW() callconv(.winapi) [*:0]u16;
extern "kernel32" fn GetModuleFileNameW(module: ?*anyopaque, name: [*]u16, size: win.DWORD) callconv(.winapi) win.DWORD;
extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) win.DWORD;
extern "kernel32" fn CreateProcessW(app: ?[*:0]const u16, cmd: ?[*:0]u16, process_attrs: ?*anyopaque, thread_attrs: ?*anyopaque, inherit: c_int, flags: win.DWORD, env: ?*anyopaque, cwd: ?[*:0]const u16, startup: *StartupInfo, info: *ProcessInfo) callconv(.winapi) c_int;
extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: win.DWORD, share: win.DWORD, attrs: ?*anyopaque, disposition: win.DWORD, flags: win.DWORD, template: ?win.HANDLE) callconv(.winapi) win.HANDLE;
extern "kernel32" fn WriteFile(file: win.HANDLE, bytes: [*]const u8, len: win.DWORD, written: ?*win.DWORD, overlapped: ?*anyopaque) callconv(.winapi) c_int;
extern "kernel32" fn MoveFileExW(from: [*:0]const u16, to: [*:0]const u16, flags: win.DWORD) callconv(.winapi) c_int;
extern "kernel32" fn GetFileAttributesW(name: [*:0]const u16) callconv(.winapi) win.DWORD;
extern "kernel32" fn GetStdHandle(which: win.DWORD) callconv(.winapi) ?win.HANDLE;
extern "kernel32" fn WaitForSingleObject(handle: win.HANDLE, ms: win.DWORD) callconv(.winapi) win.DWORD;
extern "kernel32" fn CloseHandle(handle: win.HANDLE) callconv(.winapi) c_int;
extern "kernel32" fn Sleep(ms: win.DWORD) callconv(.winapi) void;

const max_path = 1024;
const generic_write: win.DWORD = 0x40000000;
const create_always: win.DWORD = 2;
const file_attribute_normal: win.DWORD = 0x80;
const movefile_replace_existing: win.DWORD = 0x1;
const create_no_window: win.DWORD = 0x08000000;
const invalid_attributes: win.DWORD = 0xFFFFFFFF;
const infinite: win.DWORD = 0xFFFFFFFF;
const std_output_handle: win.DWORD = @bitCast(@as(i32, -11));
const std_error_handle: win.DWORD = @bitCast(@as(i32, -12));

/// The words of the command line: split on spaces, a `"…"` run kept whole
/// without its quotes. The fixture's arguments carry no quotes of their own.
fn words(out: *[8][]const u16) usize {
    const line = std.mem.span(GetCommandLineW());
    var n: usize = 0;
    var i: usize = 0;
    while (n < out.len) {
        while (i < line.len and line[i] == ' ') i += 1;
        if (i >= line.len) break;
        if (line[i] == '"') {
            const start = i + 1;
            i = start;
            while (i < line.len and line[i] != '"') i += 1;
            out[n] = line[start..i];
            if (i < line.len) i += 1;
        } else {
            const start = i;
            while (i < line.len and line[i] != ' ') i += 1;
            out[n] = line[start..i];
        }
        n += 1;
    }
    return n;
}

fn eql(word: []const u16, comptime ascii: []const u8) bool {
    if (word.len != ascii.len) return false;
    inline for (ascii, 0..) |c, k| if (word[k] != c) return false;
    return true;
}

/// Appends UTF-16 units to `buf` at `len.*`; exits when they do not fit.
fn put(buf: []u16, len: *usize, units: []const u16) void {
    if (len.* + units.len >= buf.len) std.process.exit(9);
    @memcpy(buf[len.* .. len.* + units.len], units);
    len.* += units.len;
}

fn putAscii(buf: []u16, len: *usize, comptime ascii: []const u8) void {
    const units = comptime blk: {
        var w: [ascii.len]u16 = undefined;
        for (ascii, 0..) |c, k| w[k] = c;
        break :blk w;
    };
    put(buf, len, &units);
}

/// `<root>\<name>`, NUL-terminated, in `buf`.
fn pathZ(buf: *[max_path]u16, root: []const u16, comptime name: []const u8) [*:0]const u16 {
    var len: usize = 0;
    put(buf, &len, root);
    putAscii(buf, &len, "\\" ++ name);
    buf[len] = 0;
    return buf[0..len :0];
}

/// Writes this process's id to `<root>\<name>`: first to `<name>.tmp`, then a
/// rename, so the file is either absent or whole.
fn writePid(root: []const u16, comptime name: []const u8) void {
    var tmp_buf: [max_path]u16 = undefined;
    var final_buf: [max_path]u16 = undefined;
    const tmp = pathZ(&tmp_buf, root, name ++ ".tmp");
    const final = pathZ(&final_buf, root, name);
    const file = CreateFileW(tmp, generic_write, 0, null, create_always, file_attribute_normal, null);
    if (@intFromPtr(file) == std.math.maxInt(usize)) std.process.exit(4); // INVALID_HANDLE_VALUE
    var digits: [16]u8 = undefined;
    const text = std.fmt.bufPrint(&digits, "{d}\n", .{GetCurrentProcessId()}) catch std.process.exit(5);
    var written: win.DWORD = 0;
    const ok = WriteFile(file, text.ptr, @intCast(text.len), &written, null) != 0 and written == text.len;
    _ = CloseHandle(file);
    if (!ok) std.process.exit(6);
    if (MoveFileExW(tmp, final, movefile_replace_existing) == 0) std.process.exit(7);
}

/// Starts this program again as `role` for `root`, without a console and
/// without inherited handles, and returns the new process's handle.
fn spawn(root: []const u16, comptime role: []const u8) win.HANDLE {
    var exe: [max_path]u16 = undefined;
    const exe_len = GetModuleFileNameW(null, &exe, max_path);
    if (exe_len == 0 or exe_len >= max_path) std.process.exit(10);
    var cmd: [3 * max_path:0]u16 = undefined;
    var len: usize = 0;
    putAscii(&cmd, &len, "\"");
    put(&cmd, &len, exe[0..exe_len]);
    putAscii(&cmd, &len, "\" " ++ role ++ " \"");
    put(&cmd, &len, root);
    putAscii(&cmd, &len, "\"");
    cmd[len] = 0;
    var startup: StartupInfo = .{ .cb = @sizeOf(StartupInfo) };
    var info: ProcessInfo = undefined;
    if (CreateProcessW(null, cmd[0..len :0].ptr, null, null, 0, create_no_window, null, null, &startup, &info) == 0) std.process.exit(11);
    _ = CloseHandle(info.thread);
    return info.process;
}

/// Writes an ASCII word to a standard handle, one byte per UTF-16 unit.
fn writeWord(which: win.DWORD, word: []const u16) bool {
    const out = GetStdHandle(which) orelse return false;
    var bytes: [256]u8 = undefined;
    if (word.len > bytes.len) return false;
    for (word, 0..) |unit, k| {
        if (unit > 0x7f) return false;
        bytes[k] = @intCast(unit);
    }
    var written: win.DWORD = 0;
    return WriteFile(out, &bytes, @intCast(word.len), &written, null) != 0 and written == word.len;
}

pub fn main() u8 {
    if (builtin.os.tag != .windows) return 0;
    var argv: [8][]const u16 = undefined;
    const n = words(&argv);
    if (n < 2) return 2;
    // `print <stdout> <stderr> <code>`: the two words, no newline, then the
    // exit code. `sleep`: 20 s and nothing else. Neither starts a process.
    if (eql(argv[1], "print")) {
        if (n < 5) return 2;
        if (!writeWord(std_output_handle, argv[2])) return 3;
        if (!writeWord(std_error_handle, argv[3])) return 3;
        var code: u8 = 0;
        for (argv[4]) |unit| {
            if (unit < '0' or unit > '9') return 2;
            code = code *% 10 +% @as(u8, @intCast(unit - '0'));
        }
        return code;
    }
    if (eql(argv[1], "sleep")) {
        Sleep(20_000);
        return 0;
    }
    if (n < 3) return 2;
    const role = argv[1];
    const root = argv[2];
    if (eql(role, "leader")) {
        const child = spawn(root, "child");
        writePid(root, "leader.pid");
        var grand_buf: [max_path]u16 = undefined;
        const grand = pathZ(&grand_buf, root, "grand.pid");
        while (GetFileAttributesW(grand) == invalid_attributes) Sleep(10);
        if (n > 3 and eql(argv[3], "flood")) {
            const out = GetStdHandle(std_output_handle) orelse return 3;
            const bytes = "01234567890123456789";
            var written: win.DWORD = 0;
            _ = WriteFile(out, bytes.ptr, bytes.len, &written, null);
        }
        _ = WaitForSingleObject(child, infinite);
        return 0;
    }
    if (eql(role, "child")) {
        const grand = spawn(root, "grand");
        writePid(root, "child.pid");
        _ = WaitForSingleObject(grand, infinite);
        return 0;
    }
    if (eql(role, "grand")) {
        writePid(root, "grand.pid");
        Sleep(20_000);
        return 0;
    }
    return 2;
}
