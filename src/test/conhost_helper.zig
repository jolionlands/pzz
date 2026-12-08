//! IR8-HOST: the eyes and hands on a **legacy conhost** console.
//!
//! A classic console (`conhost.exe cmd.exe …`) has no VT stream a test can
//! read: the console host keeps the screen in its own buffer and never emits
//! the child's bytes. The only way to see what the child drew, and to type
//! into it, is to *be* a process of that console: `FreeConsole`,
//! `AttachConsole(<pid>)`, then `CONOUT$` / `CONIN$`.
//!
//! The test runner must never do that itself — `FreeConsole` on the runner
//! would detach the build's own stdio — so this small program is spawned per
//! action and exits at once. `build.zig` compiles it (Windows targets only)
//! and hands its path to the PTY test root as `build_options.conhost_helper_path`.
//!
//! Commands (pid = a process of the console, i.e. the `cmd.exe` the test
//! started; the helper finds the console through it):
//!
//!   attach  <pid>                     attach only; 0 when the console is reachable
//!   info    <pid>                     one line of console geometry, to stdout
//!   wait    <pid> <timeout_ms> <text> poll the whole buffer until `text` appears
//!   snapshot <pid> <file>             write the buffer (above the window too) to `file`
//!   keys    <pid> <spec>              type into the console
//!   resize  <pid> <cols> <rows>       resize the console window
//!   find    <parent_pid> <exe_name>   print the pid of a child process
//!   kill    <pid>                     terminate a process (last-resort cleanup)
//!
//! `keys` specs: `enter`, `esc`, `slash`, `ctrlc`, `ctrlo`, `text:<utf8>`.
//!
//! Exit codes: 0 ok, 2 timed out / not found, 4 the console call failed (the
//! failing call and `GetLastError` go to stderr), 5 resize refused (same
//! report). Every command ends by detaching, so the helper never keeps a
//! console alive.
const std = @import("std");
const builtin = @import("builtin");
const win = std.os.windows;

const HANDLE = win.HANDLE;
const DWORD = u32;
const BOOL = i32;
const WORD = u16;
const COORD = extern struct { X: i16, Y: i16 };
const SMALL_RECT = extern struct { Left: i16, Top: i16, Right: i16, Bottom: i16 };
const CONSOLE_SCREEN_BUFFER_INFO = extern struct {
    dwSize: COORD,
    dwCursorPosition: COORD,
    wAttributes: WORD,
    srWindow: SMALL_RECT,
    dwMaximumWindowSize: COORD,
};
const KEY_EVENT_RECORD = extern struct {
    bKeyDown: BOOL,
    wRepeatCount: WORD,
    wVirtualKeyCode: WORD,
    wVirtualScanCode: WORD,
    UnicodeChar: u16,
    dwControlKeyState: DWORD,
};
const INPUT_RECORD = extern struct {
    EventType: WORD,
    Event: extern union {
        KeyEvent: KEY_EVENT_RECORD,
        pad: [16]u8,
    },
};
const PROCESSENTRY32W = extern struct {
    dwSize: DWORD,
    cntUsage: DWORD,
    th32ProcessID: DWORD,
    th32DefaultHeapID: usize,
    th32ModuleID: DWORD,
    cntThreads: DWORD,
    th32ParentProcessID: DWORD,
    pcPriClassBase: i32,
    dwFlags: DWORD,
    szExeFile: [260]u16,
};

extern "kernel32" fn FreeConsole() callconv(.winapi) BOOL;
extern "kernel32" fn AttachConsole(pid: DWORD) callconv(.winapi) BOOL;
extern "kernel32" fn GetLastError() callconv(.winapi) DWORD;
extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: DWORD, share: DWORD, sa: ?*anyopaque, disp: DWORD, flags: DWORD, tmpl: ?HANDLE) callconv(.winapi) HANDLE;
extern "kernel32" fn ReadConsoleOutputCharacterW(h: HANDLE, buf: [*]u16, n: DWORD, at: COORD, read: *DWORD) callconv(.winapi) BOOL;
extern "kernel32" fn GetConsoleMode(h: HANDLE, mode: *DWORD) callconv(.winapi) BOOL;
extern "kernel32" fn GetConsoleOutputCP() callconv(.winapi) DWORD;
extern "kernel32" fn GetConsoleScreenBufferInfo(h: HANDLE, info: *CONSOLE_SCREEN_BUFFER_INFO) callconv(.winapi) BOOL;
extern "kernel32" fn WriteConsoleInputW(h: HANDLE, recs: [*]const INPUT_RECORD, n: DWORD, written: *DWORD) callconv(.winapi) BOOL;
extern "kernel32" fn SetConsoleScreenBufferSize(h: HANDLE, size: COORD) callconv(.winapi) BOOL;
extern "kernel32" fn SetConsoleWindowInfo(h: HANDLE, absolute: BOOL, rect: *const SMALL_RECT) callconv(.winapi) BOOL;
extern "kernel32" fn WriteFile(h: HANDLE, buf: [*]const u8, n: DWORD, written: *DWORD, ov: ?*anyopaque) callconv(.winapi) BOOL;
extern "kernel32" fn CloseHandle(h: HANDLE) callconv(.winapi) BOOL;
extern "kernel32" fn Sleep(ms: DWORD) callconv(.winapi) void;
extern "kernel32" fn GetStdHandle(which: DWORD) callconv(.winapi) ?HANDLE;
extern "kernel32" fn CreateToolhelp32Snapshot(flags: DWORD, pid: DWORD) callconv(.winapi) HANDLE;
extern "kernel32" fn Process32FirstW(snap: HANDLE, entry: *PROCESSENTRY32W) callconv(.winapi) BOOL;
extern "kernel32" fn Process32NextW(snap: HANDLE, entry: *PROCESSENTRY32W) callconv(.winapi) BOOL;
extern "kernel32" fn OpenProcess(access: DWORD, inherit: BOOL, pid: DWORD) callconv(.winapi) ?HANDLE;
extern "kernel32" fn TerminateProcess(h: HANDLE, code: DWORD) callconv(.winapi) BOOL;
extern "kernel32" fn GetExitCodeProcess(h: HANDLE, code: *DWORD) callconv(.winapi) BOOL;

const GENERIC_READ: DWORD = 0x80000000;
const GENERIC_WRITE: DWORD = 0x40000000;
const FILE_SHARE_READ: DWORD = 1;
const FILE_SHARE_WRITE: DWORD = 2;
const OPEN_EXISTING: DWORD = 3;
const CREATE_ALWAYS: DWORD = 2;
const FILE_ATTRIBUTE_NORMAL: DWORD = 0x80;
const STD_OUTPUT_HANDLE: DWORD = @bitCast(@as(i32, -11));
const KEY_EVENT: WORD = 1;
const LEFT_CTRL_PRESSED: DWORD = 0x0008;
const ENHANCED_KEY: DWORD = 0x0100;
const TH32CS_SNAPPROCESS: DWORD = 0x00000002;
const PROCESS_TERMINATE: DWORD = 0x0001;
const STILL_ACTIVE: DWORD = 259;

/// `conhost.exe` is reached through `CONOUT$` / `CONIN$`: a name with no
/// directory. `[NUL]` width so the literal is NUL-terminated.
const conout_name: [7:0]u16 = .{ 'C', 'O', 'N', 'O', 'U', 'T', '$' };
const conin_name: [6:0]u16 = .{ 'C', 'O', 'N', 'I', 'N', '$' };

var g_failed: bool = false;

fn fail(what: []const u8, err: DWORD) void {
    std.debug.print("[conhost-helper] {s} failed, GetLastError={d}\n", .{ what, err });
    g_failed = true;
}

/// Attach to the console of `pid`. The helper may have been started with the
/// runner's console (or with none at all): detach first either way.
///
/// The console is created with the process it belongs to, and for a moment
/// after `CreateProcessW` it is not attachable yet (`AttachConsole` answers
/// ERROR_GEN_FAILURE, 31), so the attempt is retried for two seconds.
fn attach(pid: DWORD) bool {
    _ = FreeConsole();
    var waited: u32 = 0;
    while (true) {
        if (AttachConsole(pid) != 0) return true;
        const err = GetLastError();
        if (err != 31 or waited >= 2000) {
            fail("AttachConsole", err);
            return false;
        }
        Sleep(25);
        waited += 25;
    }
}

fn openConsole(name: [*:0]const u16, access: DWORD) ?HANDLE {
    const h = CreateFileW(name, access, FILE_SHARE_READ | FILE_SHARE_WRITE, null, OPEN_EXISTING, 0, null);
    if (h == win.INVALID_HANDLE_VALUE) {
        fail("CreateFile(CONOUT$/CONIN$)", GetLastError());
        return null;
    }
    return h;
}

fn screenInfo(h: HANDLE) ?CONSOLE_SCREEN_BUFFER_INFO {
    var info: CONSOLE_SCREEN_BUFFER_INFO = undefined;
    if (GetConsoleScreenBufferInfo(h, &info) == 0) {
        fail("GetConsoleScreenBufferInfo", GetLastError());
        return null;
    }
    return info;
}

/// One row of the buffer as UTF-8, trailing blanks trimmed.
fn readRow(alloc: std.mem.Allocator, h: HANDLE, y: i16, width: i16) ![]u8 {
    const n: usize = @intCast(width);
    const buf = try alloc.alloc(u16, n);
    defer alloc.free(buf);
    var read: DWORD = 0;
    @memset(buf, ' ');
    if (ReadConsoleOutputCharacterW(h, buf.ptr, @intCast(n), .{ .X = 0, .Y = y }, &read) == 0) {
        fail("ReadConsoleOutputCharacterW", GetLastError());
        return error.ReadFailed;
    }
    var end: usize = @min(@as(usize, read), n);
    while (end > 0 and (buf[end - 1] == ' ' or buf[end - 1] == 0)) end -= 1;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < end) {
        const unit = buf[i];
        if (unit >= 0xd800 and unit <= 0xdbff and i + 1 < end and buf[i + 1] >= 0xdc00 and buf[i + 1] <= 0xdfff) {
            const cp: u21 = 0x10000 + ((@as(u21, unit) - 0xd800) << 10) + (@as(u21, buf[i + 1]) - 0xdc00);
            var enc: [4]u8 = undefined;
            const m = std.unicode.utf8Encode(cp, &enc) catch 0;
            try out.appendSlice(alloc, enc[0..m]);
            i += 2;
            continue;
        }
        var enc: [3]u8 = undefined;
        const m = std.unicode.utf8Encode(@intCast(unit), &enc) catch 1;
        try out.appendSlice(alloc, enc[0..m]);
        i += 1;
    }
    return out.toOwnedSlice(alloc);
}

/// The whole buffer, from row 0 to the cursor: this is where a legacy conhost
/// keeps its scrollback, so a line that left the window is still here. The
/// first line is a `META:` line with the geometry, which the test strips.
fn dumpBuffer(alloc: std.mem.Allocator, h: HANDLE, info: CONSOLE_SCREEN_BUFFER_INFO) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    const cols = @as(i32, info.srWindow.Right) - @as(i32, info.srWindow.Left) + 1;
    const win_rows = @as(i32, info.srWindow.Bottom) - @as(i32, info.srWindow.Top) + 1;
    try out.print(alloc, "META cols={d} rows={d} top={d} bottom={d} cursor={d} width={d} height={d}\n", .{
        cols,
        win_rows,
        info.srWindow.Top,
        info.srWindow.Bottom,
        info.dwCursorPosition.Y,
        info.dwSize.X,
        info.dwSize.Y,
    });
    // Down to the window's last row and a little beyond: pz leaves the
    // hardware cursor in the editor, and the footer is drawn *below* it, so
    // stopping at the cursor would cut the frame off.
    const beyond: i32 = @as(i32, info.srWindow.Bottom) + 2;
    const last: i32 = @min(@as(i32, info.dwSize.Y) - 1, @max(@as(i32, info.dwCursorPosition.Y) + 1, beyond));
    var y: i32 = 0;
    while (y <= last) : (y += 1) {
        const row = try readRow(alloc, h, @intCast(y), info.dwSize.X);
        defer alloc.free(row);
        try out.appendSlice(alloc, row);
        try out.append(alloc, '\n');
    }
    return out.toOwnedSlice(alloc);
}

fn writeAll(h: HANDLE, data: []const u8) bool {
    var off: usize = 0;
    while (off < data.len) {
        var n: DWORD = 0;
        if (WriteFile(h, data[off..].ptr, @intCast(data.len - off), &n, null) == 0 or n == 0) return false;
        off += n;
    }
    return true;
}

fn writeFileUtf8(path: []const u8, data: []const u8) bool {
    var buf: [1024]u16 = undefined;
    const len = std.unicode.utf8ToUtf16Le(&buf, path) catch return false;
    if (len >= buf.len) return false;
    buf[len] = 0;
    const h = CreateFileW(buf[0..len :0].ptr, GENERIC_WRITE, FILE_SHARE_READ, null, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, null);
    if (h == win.INVALID_HANDLE_VALUE) {
        fail("CreateFile(snapshot)", GetLastError());
        return false;
    }
    defer _ = CloseHandle(h);
    if (!writeAll(h, data)) {
        fail("WriteFile(snapshot)", GetLastError());
        return false;
    }
    return true;
}

fn keyRecord(ch: u16, vk: u16, scan: u16, ctrl: DWORD, down: BOOL) INPUT_RECORD {
    return .{
        .EventType = KEY_EVENT,
        .Event = .{ .KeyEvent = .{
            .bKeyDown = down,
            .wRepeatCount = 1,
            .wVirtualKeyCode = vk,
            .wVirtualScanCode = scan,
            .UnicodeChar = ch,
            .dwControlKeyState = ctrl,
        } },
    };
}

fn pushKey(h: HANDLE, ch: u16, vk: u16, scan: u16, ctrl: DWORD) bool {
    const recs = [2]INPUT_RECORD{
        keyRecord(ch, vk, scan, ctrl, 1),
        keyRecord(ch, vk, scan, ctrl, 0),
    };
    var written: DWORD = 0;
    if (WriteConsoleInputW(h, &recs, recs.len, &written) == 0) {
        fail("WriteConsoleInputW", GetLastError());
        return false;
    }
    return true;
}

fn typeText(h: HANDLE, text: []const u8) bool {
    var view = std.unicode.Utf8View.init(text) catch return false;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp > 0xffff) continue;
        const unit: u16 = @intCast(cp);
        // The virtual key code is informational for a raw-mode reader (it
        // keeps the UTF-16 character); a printable one gets its own code.
        const vk: u16 = if (cp >= 'a' and cp <= 'z') @intCast(cp - 0x20) else unit;
        if (!pushKey(h, unit, vk, 0, 0)) return false;
        // A console app that reads fast enough sees the two records back to
        // back; conhost needs a moment between keys for the VT translation.
        Sleep(15);
    }
    return true;
}

fn keys(h: HANDLE, spec: []const u8) bool {
    if (std.mem.eql(u8, spec, "enter")) return pushKey(h, '\r', 0x0d, 0x1c, 0);
    if (std.mem.eql(u8, spec, "esc")) return pushKey(h, 0x1b, 0x1b, 0x01, 0);
    if (std.mem.eql(u8, spec, "left")) return pushKey(h, 0, 0x25, 0x4b, ENHANCED_KEY);
    if (std.mem.eql(u8, spec, "slash")) return pushKey(h, '/', 0xbf, 0x35, 0);
    if (std.mem.eql(u8, spec, "ctrlc")) return pushKey(h, 0x03, 'C', 0x2e, LEFT_CTRL_PRESSED);
    if (std.mem.eql(u8, spec, "ctrlo")) return pushKey(h, 0x0f, 'O', 0x18, LEFT_CTRL_PRESSED);
    if (std.mem.startsWith(u8, spec, "text:")) return typeText(h, spec["text:".len..]);
    std.debug.print("[conhost-helper] unknown key spec: {s}\n", .{spec});
    g_failed = true;
    return false;
}

fn findChild(parent: DWORD, exe_name: []const u8) ?DWORD {
    const snap = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
    if (snap == win.INVALID_HANDLE_VALUE) {
        fail("CreateToolhelp32Snapshot", GetLastError());
        return null;
    }
    defer _ = CloseHandle(snap);
    var entry: PROCESSENTRY32W = undefined;
    entry.dwSize = @sizeOf(PROCESSENTRY32W);
    if (Process32FirstW(snap, &entry) == 0) {
        fail("Process32FirstW", GetLastError());
        return null;
    }
    var buf: [260]u8 = undefined;
    while (true) {
        const units = std.mem.sliceTo(&entry.szExeFile, 0);
        const name_len = std.unicode.utf16LeToUtf8(&buf, units) catch 0;
        const name = buf[0..name_len];
        if (entry.th32ParentProcessID == parent and std.ascii.eqlIgnoreCase(name, exe_name))
            return entry.th32ProcessID;
        if (Process32NextW(snap, &entry) == 0) return null;
    }
}

fn say(data: []const u8) void {
    const h = GetStdHandle(STD_OUTPUT_HANDLE) orelse return;
    _ = writeAll(h, data);
}

fn usage() noreturn {
    std.debug.print("usage: conhost-helper <attach|info|wait|snapshot|keys|resize|find|kill> …\n", .{});
    std.process.exit(64);
}

pub fn main(init: std.process.Init) !void {
    if (builtin.os.tag != .windows) return;
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const argv = try init.minimal.args.toSlice(alloc);
    if (argv.len < 3) usage();
    const cmd = argv[1];

    if (std.mem.eql(u8, cmd, "find")) {
        // `find <parent_pid> <exe_name>`: conhost.exe starts its client, so
        // the test only knows the console host's pid and must look the
        // client up. Retried for a moment: the child appears asynchronously.
        if (argv.len < 4) usage();
        const parent = std.fmt.parseInt(DWORD, argv[2], 10) catch usage();
        var waited: u32 = 0;
        while (waited < 5000) : (waited += 25) {
            if (findChild(parent, argv[3])) |pid| {
                var line: [32]u8 = undefined;
                const text = std.fmt.bufPrint(&line, "{d}\n", .{pid}) catch "?\n";
                say(text);
                std.process.exit(0);
            }
            Sleep(25);
        }
        std.debug.print("[conhost-helper] no child '{s}' of process {d} appeared\n", .{ argv[3], parent });
        std.process.exit(2);
    }

    const pid = std.fmt.parseInt(DWORD, argv[2], 10) catch usage();

    if (std.mem.eql(u8, cmd, "kill")) {
        const h = OpenProcess(PROCESS_TERMINATE, 0, pid);
        if (h == null or h == win.INVALID_HANDLE_VALUE) {
            fail("OpenProcess", GetLastError());
            std.process.exit(4);
        }
        defer _ = CloseHandle(h);
        _ = TerminateProcess(h.?, 1);
        std.process.exit(0);
    }

    if (!attach(pid)) std.process.exit(4);
    defer _ = FreeConsole();

    const out = openConsole(&conout_name, GENERIC_READ | GENERIC_WRITE) orelse std.process.exit(4);
    defer _ = CloseHandle(out);
    const info = screenInfo(out) orelse std.process.exit(4);

    if (std.mem.eql(u8, cmd, "attach")) {
        say("attached\n");
        std.process.exit(0);
    }

    if (std.mem.eql(u8, cmd, "info")) {
        var line: [256]u8 = undefined;
        const text = std.fmt.bufPrint(&line, "cols={d} rows={d} top={d} bottom={d} cursor={d} width={d} height={d}\n", .{
            @as(i32, info.srWindow.Right) - @as(i32, info.srWindow.Left) + 1,
            @as(i32, info.srWindow.Bottom) - @as(i32, info.srWindow.Top) + 1,
            info.srWindow.Top,
            info.srWindow.Bottom,
            info.dwCursorPosition.Y,
            info.dwSize.X,
            info.dwSize.Y,
        }) catch "?\n";
        say(text);
        std.process.exit(0);
    }

    if (std.mem.eql(u8, cmd, "outmode")) {
        // The console's *output* mode: `SetConsoleMode` is a property of the
        // console, so this is what the client's VT processing flag is.
        var mode: DWORD = 0;
        if (GetConsoleMode(out, &mode) == 0) {
            fail("GetConsoleMode(CONOUT$)", GetLastError());
            std.process.exit(4);
        }
        var line: [64]u8 = undefined;
        const text = std.fmt.bufPrint(&line, "outmode=0x{x} cp={d}\n", .{ mode, GetConsoleOutputCP() }) catch "?\n";
        say(text);
        std.process.exit(0);
    }

    if (std.mem.eql(u8, cmd, "wait")) {
        if (argv.len < 5) usage();
        const timeout = std.fmt.parseInt(u32, argv[3], 10) catch usage();
        const needle = argv[4];
        var waited: u32 = 0;
        while (true) {
            const dump = dumpBuffer(alloc, out, screenInfo(out) orelse std.process.exit(4)) catch std.process.exit(4);
            defer alloc.free(dump);
            if (std.mem.indexOf(u8, dump, needle) != null) std.process.exit(0);
            if (waited >= timeout) {
                std.debug.print("[conhost-helper] wait timed out after {d} ms for '{s}'\n", .{ timeout, needle });
                std.process.exit(2);
            }
            Sleep(20);
            waited += 20;
        }
    }

    if (std.mem.eql(u8, cmd, "snapshot")) {
        if (argv.len < 4) usage();
        const dump = dumpBuffer(alloc, out, info) catch std.process.exit(4);
        defer alloc.free(dump);
        if (!writeFileUtf8(argv[3], dump)) std.process.exit(4);
        std.process.exit(0);
    }

    if (std.mem.eql(u8, cmd, "keys")) {
        if (argv.len < 4) usage();
        const in = openConsole(&conin_name, GENERIC_READ | GENERIC_WRITE) orelse std.process.exit(4);
        defer _ = CloseHandle(in);
        if (!keys(in, argv[3])) std.process.exit(4);
        std.process.exit(0);
    }

    if (std.mem.eql(u8, cmd, "resize")) {
        if (argv.len < 5) usage();
        const cols = std.fmt.parseInt(i16, argv[3], 10) catch usage();
        const rows = std.fmt.parseInt(i16, argv[4], 10) catch usage();
        // A window must fit in the buffer, so the order depends on the
        // direction: growing needs the buffer first, shrinking needs the
        // window first (SetConsoleScreenBufferSize answers
        // ERROR_INVALID_PARAMETER, 87, while the window is wider than the
        // requested buffer).
        const buf_h: i16 = @max(info.dwSize.Y, rows);
        if (SetConsoleScreenBufferSize(out, .{ .X = cols, .Y = buf_h }) == 0) {
            const err = GetLastError();
            if (err != 87) {
                fail("SetConsoleScreenBufferSize", err);
                std.process.exit(5);
            }
            var clamp = info.srWindow;
            clamp.Left = 0;
            clamp.Right = @min(clamp.Right, cols - 1);
            clamp.Bottom = @min(clamp.Bottom, clamp.Top + rows - 1);
            if (SetConsoleWindowInfo(out, 1, &clamp) == 0) {
                fail("SetConsoleWindowInfo(clamp)", GetLastError());
                std.process.exit(5);
            }
            if (SetConsoleScreenBufferSize(out, .{ .X = cols, .Y = buf_h }) == 0) {
                fail("SetConsoleScreenBufferSize(retry)", GetLastError());
                std.process.exit(5);
            }
        }
        const now = screenInfo(out) orelse std.process.exit(5);
        // Keep the visible rows the ones the child last wrote: the window's
        // bottom row is the cursor's row.
        const top: i16 = @max(0, now.dwCursorPosition.Y - rows + 1);
        const rect = SMALL_RECT{ .Left = 0, .Top = top, .Right = cols - 1, .Bottom = top + rows - 1 };
        if (SetConsoleWindowInfo(out, 1, &rect) == 0) {
            fail("SetConsoleWindowInfo", GetLastError());
            std.process.exit(5);
        }
        std.process.exit(0);
    }

    std.debug.print("[conhost-helper] unknown command: {s}\n", .{cmd});
    std.process.exit(64);
}
