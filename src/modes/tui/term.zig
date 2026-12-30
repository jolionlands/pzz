//! Terminal size query and raw mode.
//!
//! POSIX: ioctl(TIOCGWINSZ) + termios + SIGWINCH.
//! Windows: console HANDLEs via GetConsoleScreenBufferInfo, SetConsoleMode
//! (ENABLE_VIRTUAL_TERMINAL_PROCESSING for VT output, record-friendly input
//! mode for the console reader), SetConsoleCtrlHandler for Ctrl+C, and
//! polling for resize (Windows has no SIGWINCH; buffer-size events surface
//! through the console record stream instead).
const std = @import("std");
const iog = @import("iog");
const builtin = @import("builtin");
const win = std.os.windows;
const main_screen = @import("main_screen.zig");

// 0.17 std.os.windows dropped the console externs; local ABI decls.
extern "kernel32" fn GetStdHandle(nStdHandle: win.DWORD) callconv(.winapi) win.HANDLE;
extern "kernel32" fn GetConsoleMode(hConsoleHandle: win.HANDLE, lpMode: *win.DWORD) callconv(.winapi) c_int;
extern "kernel32" fn SetConsoleMode(hConsoleHandle: win.HANDLE, dwMode: win.DWORD) callconv(.winapi) c_int;
extern "kernel32" fn GetConsoleScreenBufferInfo(hConsoleOutput: win.HANDLE, lpConsoleScreenBufferInfo: *CONSOLE_SCREEN_BUFFER_INFO) callconv(.winapi) c_int;
extern "kernel32" fn SetConsoleCtrlHandler(handler: ?*const fn (win.DWORD) callconv(.winapi) c_int, add: c_int) callconv(.winapi) c_int;
extern "kernel32" fn GetConsoleOutputCP() callconv(.winapi) win.DWORD;
extern "kernel32" fn SetConsoleOutputCP(wCodePageID: win.DWORD) callconv(.winapi) c_int;
extern "kernel32" fn GetConsoleCP() callconv(.winapi) win.DWORD;
extern "kernel32" fn SetConsoleCP(wCodePageID: win.DWORD) callconv(.winapi) c_int;
const STD_INPUT_HANDLE: win.DWORD = 0xFFFFFFF6;
const CTRL_C_EVENT: win.DWORD = 0;
const STD_OUTPUT_HANDLE: win.DWORD = 0xFFFFFFF5;
const SMALL_RECT = extern struct { Left: win.WORD, Top: win.WORD, Right: win.WORD, Bottom: win.WORD };
const CONSOLE_SCREEN_BUFFER_INFO = extern struct {
    dwSize: win.COORD,
    dwCursorPosition: win.COORD,
    wAttributes: win.WORD,
    srWindow: SMALL_RECT,
    dwMaximumWindowSize: win.COORD,
};

pub const Size = struct {
    w: usize,
    h: usize,
};

/// Query terminal dimensions.
/// `fd` is a POSIX fd or, on Windows, a console HANDLE (see runtime's
/// stdoutFd). A comptime-int STDxxx_FILENO is tolerated there so callers can
/// stay literal; an invalid handle simply yields null (caller falls back to
/// the 80x24 default).
pub fn size(fd: anytype) ?Size {
    if (builtin.os.tag == .windows) {
        const h: win.HANDLE = switch (@typeInfo(@TypeOf(fd))) {
            .int, .comptime_int => @ptrFromInt(@as(usize, @intCast(fd))),
            else => @ptrCast(fd),
        };
        return sizeWindows(h);
    }
    const f: std.posix.fd_t = fd;
    return sizePosix(f);
}

fn sizePosix(fd: std.posix.fd_t) ?Size {
    var ws: std.posix.winsize = undefined;
    const rc = std.posix.system.ioctl(fd, std.posix.T.IOCGWINSZ, @intFromPtr(&ws));
    if (rc != 0) return null;
    if (ws.col == 0 or ws.row == 0) return null;
    return .{ .w = ws.col, .h = ws.row };
}

fn sizeWindows(h: win.HANDLE) ?Size {
    var csbi: CONSOLE_SCREEN_BUFFER_INFO = undefined;
    if (GetConsoleScreenBufferInfo(h, &csbi) == 0) return null;
    const cols = @as(i32, csbi.srWindow.Right) - @as(i32, csbi.srWindow.Left) + 1;
    const rows = @as(i32, csbi.srWindow.Bottom) - @as(i32, csbi.srWindow.Top) + 1;
    if (cols <= 0 or rows <= 0) return null;
    return .{ .w = @intCast(cols), .h = @intCast(rows) };
}

/// Volatile flag set by SIGWINCH handler.
var resized: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

/// Install SIGWINCH handler (POSIX) or the console ctrl handler (Windows).
/// Returns false if installation fails.
pub fn installSigwinch() bool {
    if (builtin.os.tag == .windows) return installCtrlHandler();
    const act = std.posix.Sigaction{
        .handler = .{ .handler = onWinch },
        .mask = std.mem.zeroes(std.posix.sigset_t),
        .flags = std.posix.SA.RESTART,
    };
    std.posix.sigaction(std.posix.SIG.WINCH, &act, null);
    return true;
}

/// Check and clear the resize flag.
pub fn pollResize() bool {
    if (builtin.os.tag == .windows) return pollResizeWindows();
    return resized.swap(false, .acquire);
}

/// Whether a signal that kills the process should restore the regular-mode
/// terminal on its way out (plan IR-7). Armed for the length of a
/// `--tui-mode regular` Pi-profile run only: fullscreen and native runs keep
/// the behaviour they had.
var exit_restore_armed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

/// Async-signal-safe C calls only: the handler runs on the signal's stack, so
/// it may not allocate, lock or read the renderer's heap.
extern "c" fn write(fd: c_int, buf: [*]const u8, n: usize) isize;
extern "c" fn _exit(status: c_int) noreturn;

/// Pi's signal shutdown (`interactive-mode.js:3444-3452`): `ui.stop()`'s
/// `beforeTerminalStop` block (`tms:140-151`) and then `restoreOnExit`
/// (`tui:229-249`, `term:412-429`). The block is built from the geometry the
/// last frame published, so a SIGTERM leaves the terminal exactly as a normal
/// exit would — minus the resume line, which Pi skips too.
fn onExitSignal(_: std.posix.SIG) callconv(.c) void {
    if (exit_restore_armed.load(.acquire)) {
        const focus_off = @import("input.zig").Focus.off;
        _ = write(1, focus_off, focus_off.len);
        var buf: [64]u8 = undefined;
        const bytes = main_screen.stopAndRestoreBytes(&buf, main_screen.exitLines(), main_screen.exitHwRow());
        _ = write(1, bytes.ptr, bytes.len);
    }
    // 128 + SIGTERM, the status a shell reports for a signalled child.
    _exit(143);
}

pub fn exitRestoreArmed() bool {
    return exit_restore_armed.load(.acquire);
}

/// Install the last-resort restore: SIGTERM writes the stop block and the mode
/// resets before the process dies, because `runTui`'s defer never runs on a
/// signal. Returns false where there is nothing to install — a Windows console
/// goes away with the process, and Ctrl+C there is a key the TUI handles.
pub fn installExitRestore() bool {
    if (builtin.os.tag == .windows) return false;
    const act = std.posix.Sigaction{
        .handler = .{ .handler = onExitSignal },
        .mask = std.mem.zeroes(std.posix.sigset_t),
        .flags = 0,
    };
    std.posix.sigaction(std.posix.SIG.TERM, &act, null);
    exit_restore_armed.store(true, .release);
    return true;
}

/// Take the handler's restore away: the run owns the terminal's exit path
/// again, and its `defer` writes the same bytes in Pi's order.
pub fn disarmExitRestore() void {
    exit_restore_armed.store(false, .release);
}

fn onWinch(_: std.posix.SIG) callconv(.c) void {
    resized.store(true, .release);
}

// -- Windows console state --

const win_enable_line_input: win.DWORD = 0x0002;
const win_enable_echo_input: win.DWORD = 0x0004;
const win_enable_processed_input: win.DWORD = 0x0001;
const win_enable_window_input: win.DWORD = 0x0008;
const win_enable_extended_flags: win.DWORD = 0x0080;
const win_enable_virtual_terminal_input: win.DWORD = 0x0200;

/// Saved console modes: main thread only (enableRaw/restore). The ctrl
/// handler reads `raw_active` atomically from its own thread.
var saved_in_mode: ?win.DWORD = null;
var saved_out_mode: ?win.DWORD = null;
var saved_out_cp: ?win.DWORD = null;
var saved_in_cp: ?win.DWORD = null;
var ctrl_handler_installed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
var raw_active: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

fn consoleCtrlHandler(dwCtrlType: win.DWORD) callconv(.winapi) c_int {
    // Raw mode clears ENABLE_PROCESSED_INPUT, so Ctrl+C is delivered as a
    // KEY_EVENT record to the input reader instead of a console event. Claim
    // Ctrl+C while raw mode is active so the default terminate path does not
    // fire; close/break/shutdown events keep default handling.
    if (dwCtrlType == CTRL_C_EVENT and raw_active.load(.acquire)) return 1;
    return 0;
}

fn installCtrlHandler() bool {
    if (ctrl_handler_installed.swap(true, .acq_rel)) return true;
    if (SetConsoleCtrlHandler(consoleCtrlHandler, 1) == 0) {
        ctrl_handler_installed.store(false, .release);
        return false;
    }
    return true;
}

var last_win_size: ?Size = null;

fn pollResizeWindows() bool {
    const h_out = GetStdHandle(STD_OUTPUT_HANDLE);
    var csbi: CONSOLE_SCREEN_BUFFER_INFO = undefined;
    if (GetConsoleScreenBufferInfo(h_out, &csbi) == 0) return false;
    const cols = @as(i32, csbi.srWindow.Right) - @as(i32, csbi.srWindow.Left) + 1;
    const rows = @as(i32, csbi.srWindow.Bottom) - @as(i32, csbi.srWindow.Top) + 1;
    if (cols <= 0 or rows <= 0) return false;
    const cur = Size{ .w = @intCast(cols), .h = @intCast(rows) };
    const last = last_win_size;
    last_win_size = cur;
    if (last == null) return false; // first successful query: no resize yet
    return last.?.w != cur.w or last.?.h != cur.h;
}

// -- Raw terminal mode --

/// Only accessed from main thread (enableRaw/restore). Not thread-safe by design.
var saved_termios: ?std.posix.termios = null;

/// Plan §7.1 (lane CONHOST-EXIT): the console's original input and output
/// modes must go back **after** the run's last byte is out of the writer, so a
/// legacy console still has VT processing on (pz turned it on in `enableRaw`)
/// when it reads the shutdown sequence — the title reset, the Kitty pop, the
/// cursor back on, paste off, the cursor move and the exit text. That order is
/// a test contract: this seam stands in for the console, so an in-process unit
/// test can see exactly where `restore` falls in the run's byte stream without
/// a console host and without touching the test runner's own terminal.
/// Production leaves both null.
pub const ModeHooks = struct {
    context: *anyopaque,
    /// Answers for `enableRaw`: true when the run may believe it took the
    /// terminal.
    enable: ?*const fn (context: *anyopaque) bool = null,
    /// Runs instead of `restore`: a test records where the console's modes
    /// would have gone back.
    restore: ?*const fn (context: *anyopaque) void = null,
};

pub var mode_hooks: ?ModeHooks = null;

/// Put stdin into raw mode (disable canonical mode, echo, signal chars).
/// Windows: console input mode drops line/echo/processed input (records keep
/// flowing to the reader thread) and enables VT processing on stdout.
/// Returns true on success. Call `restore()` to undo.
pub fn enableRaw(fd: std.posix.fd_t) bool {
    if (mode_hooks) |hooks| if (hooks.enable) |answer| return answer(hooks.context);
    const ok = if (builtin.os.tag == .windows) enableRawWindows(fd) else enableRawPosix(fd);
    // A raw terminal is a terminal the TUI draws on: stderr writes from here
    // on are kept and drawn as transcript lines (`iog.stderrWrite`).
    if (ok) iog.beginStderrCapture();
    return ok;
}

fn enableRawPosix(fd: std.posix.fd_t) bool {
    var orig: std.posix.termios = undefined;
    if (std.posix.system.tcgetattr(fd, &orig) != 0) return false;
    saved_termios = orig;
    var raw = orig;
    raw.lflag.ICANON = false;
    raw.lflag.ECHO = false;
    raw.lflag.ISIG = false;
    raw.lflag.IEXTEN = false;
    raw.iflag.ICRNL = false;
    raw.iflag.IXON = false;
    raw.iflag.ISTRIP = false;
    raw.iflag.INLCR = false;
    raw.iflag.IGNCR = false;
    raw.oflag.OPOST = false;
    // Read returns after 0 bytes available, with 100ms timeout
    raw.cc[@intFromEnum(std.posix.V.MIN)] = 0;
    raw.cc[@intFromEnum(std.posix.V.TIME)] = 1;
    if (std.posix.system.tcsetattr(fd, .FLUSH, &raw) != 0) return false;
    return true;
}

fn enableRawWindows(fd: std.posix.fd_t) bool {
    const h_in: win.HANDLE = @ptrCast(fd);
    var in_mode: win.DWORD = 0;
    if (GetConsoleMode(h_in, &in_mode) == 0) return false;
    const raw_in = (in_mode & ~@as(win.DWORD, win_enable_line_input |
        win_enable_echo_input | win_enable_processed_input)) |
        win_enable_window_input | win_enable_extended_flags |
        win_enable_virtual_terminal_input;
    if (SetConsoleMode(h_in, raw_in) == 0) return false;
    saved_in_mode = in_mode;
    raw_active.store(true, .release);

    // VT processing on stdout: best effort; legacy consoles keep legacy
    // rendering and the renderer's escape sequences degrade gracefully.
    const h_out = GetStdHandle(STD_OUTPUT_HANDLE);
    var out_mode: win.DWORD = 0;
    if (h_out != win.INVALID_HANDLE_VALUE and GetConsoleMode(h_out, &out_mode) != 0) {
        if (SetConsoleMode(h_out, out_mode | win.ENABLE_VIRTUAL_TERMINAL_PROCESSING) != 0) {
            saved_out_mode = out_mode;
        }
    }
    // The renderer writes UTF-8 (box drawing, bullets, text). The default
    // console codepage is the legacy OEM page (e.g. 437/850), which decodes
    // those bytes as mojibake. Switch console OUTPUT to CP_UTF8 for the TUI's
    // lifetime; restoreWindows puts the original page back. ReadConsoleW supplies
    // UTF-16 independently of the console's input code page.
    saved_out_cp = GetConsoleOutputCP();
    if (saved_out_cp != 65001) {
        _ = SetConsoleOutputCP(65001);
    } else {
        saved_out_cp = null;
    }
    _ = installCtrlHandler();
    return true;
}

/// Restore original terminal attributes.
pub fn restore(fd: std.posix.fd_t) void {
    if (mode_hooks) |hooks| if (hooks.restore) |stand_in| {
        stand_in(hooks.context);
        return;
    };
    if (builtin.os.tag == .windows) {
        restoreWindows(fd);
    } else if (saved_termios) |orig| {
        std.posix.tcsetattr(fd, .FLUSH, orig) catch {}; // cleanup: propagation impossible
        saved_termios = null;
    }
    // The terminal is back in its own modes: a stderr line the TUI did not
    // draw is written now, with the terminal's own newline handling.
    iog.endStderrCapture() catch {}; // cleanup: stderr is the channel that failed
}

fn restoreWindows(fd: std.posix.fd_t) void {
    const h_in: win.HANDLE = @ptrCast(fd);
    if (saved_in_mode) |m| {
        _ = SetConsoleMode(h_in, m);
        saved_in_mode = null;
    }
    if (saved_out_mode) |m| {
        const h_out = GetStdHandle(STD_OUTPUT_HANDLE);
        if (h_out != win.INVALID_HANDLE_VALUE) {
            _ = SetConsoleMode(h_out, m);
        }
        saved_out_mode = null;
    }
    if (saved_out_cp) |cp| {
        _ = SetConsoleOutputCP(cp);
        saved_out_cp = null;
    }
    if (ctrl_handler_installed.swap(false, .acq_rel)) {
        _ = SetConsoleCtrlHandler(consoleCtrlHandler, 0);
    }
    raw_active.store(false, .release);
}

/// Whether the terminal decodes UTF-8, which is what the TUI's box-drawing
/// and block glyphs need.
///
/// On Windows `enableRaw` switches the console's *output* code page to UTF-8
/// for the TUI's lifetime (and puts the original back afterwards). A console
/// that refused the switch keeps its legacy OEM page, which turns those bytes
/// into mojibake, so a run asks this and falls back to ASCII glyphs where it
/// has them. Elsewhere the TUI writes UTF-8 into a pty or a pipe that passes
/// it through, so the answer is yes.
pub fn outputUtf8() bool {
    if (builtin.os.tag != .windows) return true;
    return GetConsoleOutputCP() == 65001;
}

test "size returns valid dimensions or null" {
    const fd: std.posix.fd_t = if (builtin.os.tag == .windows)
        std.Io.File.stdout().handle
    else
        std.posix.STDOUT_FILENO;
    const s = size(fd);
    if (s) |sz| {
        try std.testing.expect(sz.w > 0);
        try std.testing.expect(sz.h > 0);
    }
}

test "installSigwinch succeeds" {
    try std.testing.expect(installSigwinch());
}

test "pollResize returns false when no signal" {
    try std.testing.expect(!pollResize());
}
