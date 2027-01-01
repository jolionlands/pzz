//! Windows ConPTY harness: drives the real `pz` binary on a REAL console.
//!
//! `pty_win.zig` hands the child a pipe pair, so `GetConsoleMode` fails on
//! its stdin and the console branches of pz's input and output paths are
//! never exercised. Here the child is attached to a pseudo console
//! (CreatePseudoConsole + PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE): its stdin and
//! stdout are genuine console handles, exactly as under Windows Terminal. We
//! feed keystrokes into the pseudo console's input pipe and parse the VT
//! stream from its output pipe with the shared vscreen.
//!
//! Self-contained: same public API as pty_win.zig.
const std = @import("std");
const win = std.os.windows;
const build_options = @import("build_options");
const iog = @import("iog");
const pty_screen_mod = @import("pty_screen.zig");

pub const PtyScreen = pty_screen_mod.PtyScreen;

/// Initial pseudo console size for the next runPtyInteractive (tests set it).
pub var screen_cols: usize = 120;
pub var screen_rows: usize = 40;

/// SIGTERM as POSIX numbers it. A console process has no SIGTERM: the `signal`
/// step is accepted so the shared IR-7 tests compile, and it does nothing.
pub const sig_term: i32 = 15;

pub const InteractiveStep = union(enum) {
    inject: []const u8,
    wait_for: struct { text: []const u8, timeout_ms: u64 = 5000 },
    /// Waits until `text` is no longer on the screen: a selector or a menu
    /// that a key closed.
    wait_gone: struct { text: []const u8, timeout_ms: u64 = 5000 },
    /// Waits until the console wrote nothing for `quiet_ms`: the frame a
    /// snapshot reads is finished. Fails after `timeout_ms` of output that
    /// never stops.
    settle: struct { quiet_ms: u64 = 300, timeout_ms: u64 = 10000 },
    /// Waits until `check` holds for the screen's text grid (one row per
    /// line): the condition a snapshot asserts when no single text marks it.
    /// `what` names it in the failure.
    wait_until: struct { what: []const u8, check: *const fn ([]const u8) bool, timeout_ms: u64 = 10000 },
    snapshot: []const u8,
    extract_ast: []const u8,
    sleep: u64,
    resize: struct { cols: u16, rows: u16 },
    signal: i32,
    /// Store the child's committed private memory, in KiB, as a snapshot.
    sample_private: []const u8,
};

pub const InteractiveOut = struct {
    output: []u8,
    stderr: []u8,
    snapshots: []Snapshot,
    term: ?std.process.Child.Term,

    pub const Snapshot = struct {
        label: []const u8,
        grid: []u8,
    };

    pub fn deinit(self: *InteractiveOut, alloc: std.mem.Allocator) void {
        alloc.free(self.output);
        alloc.free(self.stderr);
        for (self.snapshots) |snap| alloc.free(snap.grid);
        alloc.free(self.snapshots);
        self.* = undefined;
    }
};

const HANDLE = win.HANDLE;
const DWORD = u32;
const BOOL = i32;
const HPCON = *anyopaque;
const COORD = extern struct { x: i16, y: i16 };

const STARTUPINFOW = extern struct {
    cb: DWORD,
    lpReserved: ?[*:0]u16 = null,
    lpDesktop: ?[*:0]u16 = null,
    lpTitle: ?[*:0]u16 = null,
    dwX: DWORD = 0,
    dwY: DWORD = 0,
    dwXSize: DWORD = 0,
    dwYSize: DWORD = 0,
    dwXCountChars: DWORD = 0,
    dwYCountChars: DWORD = 0,
    dwFillAttribute: DWORD = 0,
    dwFlags: DWORD = 0,
    wShowWindow: u16 = 0,
    cbReserved2: u16 = 0,
    lpReserved2: ?*u8 = null,
    hStdInput: ?HANDLE = null,
    hStdOutput: ?HANDLE = null,
    hStdError: ?HANDLE = null,
};
const STARTUPINFOEXW = extern struct {
    StartupInfo: STARTUPINFOW,
    lpAttributeList: ?*anyopaque = null,
};
const PROCESS_INFORMATION = extern struct {
    hProcess: ?HANDLE = null,
    hThread: ?HANDLE = null,
    dwProcessId: DWORD = 0,
    dwThreadId: DWORD = 0,
};

const PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE: usize = 0x00020016;
const EXTENDED_STARTUPINFO_PRESENT: DWORD = 0x00080000;
const CREATE_UNICODE_ENVIRONMENT: DWORD = 0x00000400;
const WAIT_OBJECT_0: DWORD = 0;
const STARTF_USESTDHANDLES: DWORD = 0x00000100;
/// A live child must put bytes on the console pipe within this long.
const first_output_ms: i64 = 5000;

// PROCESS_MEMORY_COUNTERS_EX from psapi.h. WorkingSetSize alone can
// fall under pressure as Windows trims a process without freeing memory.
const ProcessMemoryCounters = extern struct {
    cb: DWORD,
    page_faults: DWORD,
    peak_working_set: usize,
    working_set: usize,
    peak_paged_pool: usize,
    paged_pool: usize,
    peak_nonpaged_pool: usize,
    nonpaged_pool: usize,
    pagefile: usize,
    peak_pagefile: usize,
    private_usage: usize,
};

extern "kernel32" fn K32GetProcessMemoryInfo(process: HANDLE, info: *ProcessMemoryCounters, bytes: DWORD) callconv(.winapi) BOOL;

extern "kernel32" fn CreatePipe(r: *HANDLE, w: *HANDLE, attrs: ?*anyopaque, size: DWORD) callconv(.winapi) BOOL;
extern "kernel32" fn CreatePseudoConsole(size: COORD, in: HANDLE, out: HANDLE, flags: DWORD, hpc: *HPCON) callconv(.winapi) i32;
extern "kernel32" fn ResizePseudoConsole(hpc: HPCON, size: COORD) callconv(.winapi) i32;
extern "kernel32" fn ClosePseudoConsole(hpc: HPCON) callconv(.winapi) void;
extern "kernel32" fn InitializeProcThreadAttributeList(list: ?*anyopaque, count: DWORD, flags: DWORD, size: *usize) callconv(.winapi) BOOL;
extern "kernel32" fn UpdateProcThreadAttribute(list: *anyopaque, flags: DWORD, attr: usize, value: ?*anyopaque, size: usize, prev: ?*anyopaque, ret: ?*usize) callconv(.winapi) BOOL;
extern "kernel32" fn DeleteProcThreadAttributeList(list: *anyopaque) callconv(.winapi) void;
extern "kernel32" fn CreateProcessW(
    app: ?[*:0]const u16,
    cmd: ?[*:0]u16,
    pattrs: ?*anyopaque,
    tattrs: ?*anyopaque,
    inherit: BOOL,
    flags: DWORD,
    env: ?*anyopaque,
    cwd: ?[*:0]const u16,
    si: *STARTUPINFOEXW,
    pi: *PROCESS_INFORMATION,
) callconv(.winapi) BOOL;
extern "kernel32" fn PeekNamedPipe(h: HANDLE, buf: ?[*]u8, n: DWORD, read: ?*DWORD, avail: ?*DWORD, left: ?*DWORD) callconv(.winapi) BOOL;
extern "kernel32" fn ReadFile(h: HANDLE, buf: [*]u8, n: DWORD, read: *DWORD, ov: ?*anyopaque) callconv(.winapi) BOOL;
extern "kernel32" fn WriteFile(h: HANDLE, buf: [*]const u8, n: DWORD, written: *DWORD, ov: ?*anyopaque) callconv(.winapi) BOOL;
extern "kernel32" fn CloseHandle(h: HANDLE) callconv(.winapi) BOOL;
extern "kernel32" fn WaitForSingleObject(h: HANDLE, ms: DWORD) callconv(.winapi) DWORD;
extern "kernel32" fn TerminateProcess(h: HANDLE, code: u32) callconv(.winapi) BOOL;
extern "kernel32" fn GetExitCodeProcess(h: HANDLE, code: *DWORD) callconv(.winapi) BOOL;

pub fn baseEnv(alloc: std.mem.Allocator, home_abs: []const u8) !std.process.Environ.Map {
    var env = try iog.environMap(alloc);
    errdefer env.deinit();
    const drop = [_][]const u8{
        "HTTP_PROXY",          "http_proxy", "HTTPS_PROXY", "https_proxy",
        "ALL_PROXY",           "all_proxy",  "NO_PROXY",    "no_proxy",
        // D-12, as in the POSIX harness: these two decide whether a plain
        // `pz` starts in Pi mode, so a developer's own value must not leak
        // into a test run.
        "PI_CODING_AGENT_DIR", "PZ_NATIVE",
    };
    for (drop) |key| _ = env.swapRemove(key);
    // Nor does the terminal the tests are started from decide how pz notifies.
    for ([_][]const u8{ "WT_SESSION", "TMUX", "TERM_PROGRAM", "LC_TERMINAL", "KITTY_WINDOW_ID", "GHOSTTY_RESOURCES_DIR", "WEZTERM_PANE" }) |key| _ = env.swapRemove(key);
    try env.put("HOME", home_abs);
    try env.put("USERPROFILE", home_abs);
    try env.put("TERM", "xterm-256color");
    try env.put("COLUMNS", "100");
    try env.put("LINES", "32");
    try env.put("PZ_SKIP_VERSION_CHECK", "1");
    // The startup crest's intro is off for the walkthroughs: their screens
    // and their `settle` steps do not depend on the terminal's colours (the
    // build runner's environment closes the crest's gate on one host and
    // not on another). The crest's own tests remove it.
    try env.put("PZ_NO_ANIM", "1");
    return env;
}

fn sleepMs(ms: u64) void {
    iog.sleepNs(ms * std.time.ns_per_ms) catch {};
}

fn appendQuoted(alloc: std.mem.Allocator, out: *std.ArrayList(u8), arg: []const u8) !void {
    try out.append(alloc, '"');
    var backslashes: usize = 0;
    for (arg) |c| {
        if (c == '\\') {
            backslashes += 1;
            continue;
        }
        if (c == '"') {
            try out.appendNTimes(alloc, '\\', backslashes * 2 + 1);
        } else {
            try out.appendNTimes(alloc, '\\', backslashes);
        }
        backslashes = 0;
        try out.append(alloc, c);
    }
    try out.appendNTimes(alloc, '\\', backslashes * 2);
    try out.append(alloc, '"');
}

extern "kernel32" fn GetLastError() callconv(.winapi) DWORD;
extern "kernel32" fn CancelIoEx(h: HANDLE, ov: ?*anyopaque) callconv(.winapi) BOOL;

fn watchdogBudgetMs(steps: []const InteractiveStep) i64 {
    // The memory workload streams 34 saved turns. At 60 seconds the ARM
    // debug runner was still making progress through turn 20. Preserve the
    // ordinary watchdog and each step's individual timeout.
    for (steps) |step| if (step == .sample_private) return 180_000;
    return 60_000;
}
const close_grace_ms: i64 = 10_000;

const Spin = struct {
    f: std.atomic.Value(bool) = .init(false),
    fn lock(s: *Spin) void {
        while (s.f.swap(true, .acquire)) std.atomic.spinLoopHint();
    }
    fn unlock(s: *Spin) void {
        s.f.store(false, .release);
    }
};

/// State shared by the main thread, the reader thread and the watchdog.
const Shared = struct {
    alloc: std.mem.Allocator,
    lock: Spin = .{},
    screen: *PtyScreen,
    raw: std.ArrayList(u8) = .empty,
    total_read: usize = 0,
    out_r: HANDLE,
    in_w: HANDLE,
    proc: HANDLE,
    // What the creation calls returned, for the diagnostic dump.
    create_hr: i32 = 0,
    create_proc_ok: bool = false,
    create_proc_err: DWORD = 0,
    pid: DWORD = 0,
    reader_done: std.atomic.Value(bool) = .init(false),
    reader_failed: std.atomic.Value(bool) = .init(false),
    reader_err: std.atomic.Value(u32) = .init(0),
    finished: std.atomic.Value(bool) = .init(false),
    timed_out: std.atomic.Value(bool) = .init(false),
    dumped: std.atomic.Value(bool) = .init(false),
    dump_path: [520:0]u16 = @splat(0),
    dump_path_len: usize = 0,
    dump_path8: [520]u8 = undefined,
    dump_path8_len: usize = 0,

    fn exited(self: *const Shared) bool {
        return WaitForSingleObject(self.proc, 0) == WAIT_OBJECT_0;
    }

    fn write(self: *Shared, data: []const u8) !void {
        var off: usize = 0;
        while (off < data.len) {
            var n: DWORD = 0;
            if (WriteFile(self.in_w, data[off..].ptr, @intCast(data.len - off), &n, null) == 0) return error.ConPtyWriteFailed;
            off += n;
        }
    }

    /// Dump everything needed to diagnose a dead or stuck console child, to
    /// the dump file always and to stderr when `to_stderr`.
    fn dump(self: *Shared, why: []const u8, to_stderr: bool) void {
        self.lock.lock();
        defer self.lock.unlock();
        var t = std.ArrayList(u8).empty;
        defer t.deinit(self.alloc);
        self.render(&t, why) catch return;
        writeDumpFile(self.dump_path[0..self.dump_path_len :0], t.items);
        if (!to_stderr) return;
        std.debug.print("{s}[conpty] dump file: {s}\n", .{ t.items, self.dump_path8[0..self.dump_path8_len] });
    }

    fn render(self: *Shared, t: *std.ArrayList(u8), why: []const u8) !void {
        const a = self.alloc;
        var code: DWORD = 0;
        const got = GetExitCodeProcess(self.proc, &code) != 0;
        try t.print(a, "\n[conpty] ===== {s} =====\n", .{why});
        try t.print(a, "[conpty] CreatePseudoConsole hr=0x{x}; CreateProcessW ok={} GetLastError={} pid={}\n", .{ @as(u32, @bitCast(self.create_hr)), self.create_proc_ok, self.create_proc_err, self.pid });
        try t.print(a, "[conpty] child exited={} exit_code={} (GetExitCodeProcess ok={}, 259=still active)\n", .{ self.exited(), code, got });
        try t.print(a, "[conpty] bytes read from console output pipe: {d}; reader_failed={} reader_err={}\n", .{ self.total_read, self.reader_failed.load(.acquire), self.reader_err.load(.acquire) });
        if (diag_hook) |hook| hook(a, t);
        const tail = self.raw.items[self.raw.items.len -| 2048..];
        try t.print(a, "[conpty] last {d} raw bytes (escaped):\n", .{tail.len});
        for (tail) |c| switch (c) {
            0x1b => try t.appendSlice(a, "\\e"),
            '\r' => try t.appendSlice(a, "\\r"),
            '\n' => try t.appendSlice(a, "\\n\n"),
            0x20...0x7e => try t.append(a, c),
            else => try t.print(a, "\\x{x:0>2}", .{c}),
        };
        try t.appendSlice(a, "\n[conpty] screen grid:\n");
        if (self.screen.textGrid()) |grid| {
            defer a.free(grid);
            try t.print(a, "{s}\n", .{grid});
        } else |err| try t.print(a, "(textGrid failed: {s})\n", .{@errorName(err)});
        try t.appendSlice(a, "[conpty] ===== end =====\n");
    }
};

/// Optional extra diagnostics from the test (e.g. the stub's counters),
/// appended to every dump.
pub var diag_hook: ?*const fn (std.mem.Allocator, *std.ArrayList(u8)) void = null;

extern "kernel32" fn GetTempPathW(n: DWORD, buf: [*]u16) callconv(.winapi) DWORD;
extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: DWORD, share: DWORD, sa: ?*anyopaque, disp: DWORD, flags: DWORD, tmpl: ?HANDLE) callconv(.winapi) HANDLE;
extern "kernel32" fn FlushFileBuffers(h: HANDLE) callconv(.winapi) BOOL;
extern "kernel32" fn GetCurrentProcess() callconv(.winapi) HANDLE;

/// Overwrite the dump file and flush it, so it survives a kill.
fn writeDumpFile(path: [:0]const u16, data: []const u8) void {
    const h = CreateFileW(path.ptr, 0x40000000, 3, null, 2, 0x80, null); // GENERIC_WRITE, share r/w, CREATE_ALWAYS
    if (h == win.INVALID_HANDLE_VALUE) return;
    defer _ = CloseHandle(h);
    var off: usize = 0;
    while (off < data.len) {
        var n: DWORD = 0;
        if (WriteFile(h, data[off..].ptr, @intCast(data.len - off), &n, null) == 0 or n == 0) break;
        off += n;
    }
    _ = FlushFileBuffers(h);
}

/// When non-empty, runPtyInteractive writes the raw VT bytes it read to
/// `%TEMP%\pz-conpty-cap\<raw_name>.raw.vt` (the test sets it per scenario).
pub var raw_name: []const u8 = "";
extern "kernel32" fn CreateDirectoryW(name: [*:0]const u16, sa: ?*anyopaque) callconv(.winapi) BOOL;

fn writeRawVt(alloc: std.mem.Allocator, data: []const u8) void {
    if (raw_name.len == 0) return;
    var tmp16: [400]u16 = undefined;
    const n = GetTempPathW(tmp16.len, &tmp16);
    if (n == 0 or n >= tmp16.len) return;
    const dir8 = std.unicode.utf16LeToUtf8Alloc(alloc, tmp16[0..n]) catch return;
    defer alloc.free(dir8);
    const d = std.fmt.allocPrint(alloc, "{s}pz-conpty-cap", .{dir8}) catch return;
    defer alloc.free(d);
    const d16 = std.unicode.utf8ToUtf16LeAllocZ(alloc, d) catch return;
    defer alloc.free(d16);
    _ = CreateDirectoryW(d16.ptr, null); // exists already is fine
    const f = std.fmt.allocPrint(alloc, "{s}\\{s}.raw.vt", .{ d, raw_name }) catch return;
    defer alloc.free(f);
    const w16 = std.unicode.utf8ToUtf16LeAllocZ(alloc, f) catch return;
    defer alloc.free(w16);
    writeDumpFile(w16, data);
    std.debug.print("[conpty] raw vt: {s}\n", .{f});
}

/// Blocking reads live here only: the main thread never calls ReadFile.
fn readerMain(sh: *Shared) void {
    defer sh.reader_done.store(true, .release);
    var buf: [8192]u8 = undefined;
    while (true) {
        var n: DWORD = 0;
        if (ReadFile(sh.out_r, &buf, buf.len, &n, null) == 0) {
            const err = GetLastError();
            // 109 broken pipe, 995 aborted by CancelIoEx: the normal ends.
            if (err != 109 and err != 995) {
                sh.reader_err.store(err, .release);
                sh.reader_failed.store(true, .release);
            }
            return;
        }
        if (n == 0) return;
        var cpr = false;
        {
            sh.lock.lock();
            defer sh.lock.unlock();
            const before = sh.raw.items.len;
            sh.raw.appendSlice(sh.alloc, buf[0..n]) catch {
                sh.reader_failed.store(true, .release);
                return;
            };
            sh.total_read += n;
            sh.screen.feed(buf[0..n]) catch {
                sh.reader_failed.store(true, .release);
                return;
            };
            const from = before -| 3;
            cpr = std.mem.indexOfPos(u8, sh.raw.items, from, "\x1b[6n") != null;
        }
        // conhost asks the terminal for the cursor position at startup and
        // waits for the answer, as Windows Terminal does.
        if (cpr) sh.write("\x1b[1;1R") catch {};
    }
}

fn watchdogMain(sh: *Shared, budget_ms: i64) void {
    const deadline = iog.unixMilli() + budget_ms;
    var next_snap = iog.unixMilli() + 1000;
    while (!sh.finished.load(.acquire)) {
        // Rolling state file, so a hang anywhere still leaves evidence.
        if (iog.unixMilli() >= next_snap) {
            sh.dump("rolling state", false);
            next_snap = iog.unixMilli() + 1000;
        }
        if (iog.unixMilli() >= deadline) {
            sh.timed_out.store(true, .release);
            if (!sh.dumped.swap(true, .acq_rel)) sh.dump("overall deadline exceeded", true);
            _ = TerminateProcess(sh.proc, 0xdead);
            _ = CancelIoEx(sh.out_r, null);
            // The main thread must now unwind. If it is stuck anyway, end the
            // process rather than hang the test run.
            const hard = iog.unixMilli() + close_grace_ms + 5000;
            while (!sh.finished.load(.acquire)) {
                if (iog.unixMilli() >= hard) {
                    std.debug.print("[conpty] harness stuck after deadline; exiting process\n", .{});
                    sh.dump("harness stuck: terminating test process", false);
                    _ = TerminateProcess(GetCurrentProcess(), 3);
                }
                sleepMs(50);
            }
            return;
        }
        sleepMs(50);
    }
}

const CloseCtx = struct {
    hpc: HPCON,
    done: std.atomic.Value(bool) = .init(false),
    fn run(self: *CloseCtx) void {
        ClosePseudoConsole(self.hpc);
        self.done.store(true, .release);
    }
};

pub fn runPtyInteractive(
    alloc: std.mem.Allocator,
    cwd: []const u8,
    env: *const std.process.Environ.Map,
    pz_args: []const []const u8,
    steps: []const InteractiveStep,
) !InteractiveOut {
    const pz_bin = try iog.realpathAlloc(alloc, iog.cwd(), build_options.pz_bin_path);
    defer alloc.free(pz_bin);
    return runBinaryInteractive(alloc, cwd, env, pz_bin, pz_args, steps);
}

/// Same genuine console transport for an explicit test executable. Keeping the
/// real-pz wrapper above separate prevents fixture coverage from impersonating
/// packaged-entrypoint coverage.
pub fn runBinaryInteractive(
    alloc: std.mem.Allocator,
    cwd: []const u8,
    env: *const std.process.Environ.Map,
    binary: []const u8,
    argv: []const []const u8,
    steps: []const InteractiveStep,
) !InteractiveOut {
    var cmd8 = std.ArrayList(u8).empty;
    defer cmd8.deinit(alloc);
    try appendQuoted(alloc, &cmd8, binary);
    for (argv) |a| {
        try cmd8.append(alloc, ' ');
        try appendQuoted(alloc, &cmd8, a);
    }
    return runCommandLineInteractive(alloc, cwd, env, cmd8.items, steps);
}

/// The same pseudo console for a **command line that is already quoted for the
/// host that runs it**: `"<shell>" -Command "& '<pz>' '<a>'; …"` or
/// `"<cmd>" /d /s /c ""<pz>" "<a>" & echo AFTER-PZ"`. Item 8 of the Windows
/// checklist needs a shell between the console and pz, and a shell's own
/// quoting rules are not the CRT's: a command line built by `runBinaryInteractive`
/// arrives with the shell's quotes escaped, which no shell understands.
pub fn runCommandLineInteractive(
    alloc: std.mem.Allocator,
    cwd: []const u8,
    env: *const std.process.Environ.Map,
    command_line: []const u8,
    steps: []const InteractiveStep,
) !InteractiveOut {
    var cmd8: std.ArrayList(u8) = .empty;
    defer cmd8.deinit(alloc);
    try cmd8.appendSlice(alloc, command_line);
    const cmd16 = try std.unicode.utf8ToUtf16LeAllocZ(alloc, cmd8.items);
    defer alloc.free(cmd16);
    const cwd16 = try std.unicode.utf8ToUtf16LeAllocZ(alloc, cwd);
    defer alloc.free(cwd16);

    // Environment block: "k=v\0...k=v\0\0" (UTF-16).
    var env8 = std.ArrayList(u8).empty;
    defer env8.deinit(alloc);
    for (env.keys(), env.values()) |k, v| {
        try env8.appendSlice(alloc, k);
        try env8.append(alloc, '=');
        try env8.appendSlice(alloc, v);
        try env8.append(alloc, 0);
    }
    try env8.append(alloc, 0);
    const env16 = try std.unicode.utf8ToUtf16LeAlloc(alloc, env8.items);
    defer alloc.free(env16);

    var in_r: HANDLE = undefined;
    var in_w: HANDLE = undefined;
    var out_r: HANDLE = undefined;
    var out_w: HANDLE = undefined;
    if (CreatePipe(&in_r, &in_w, null, 0) == 0) return error.ConPtyPipeFailed;
    if (CreatePipe(&out_r, &out_w, null, 0) == 0) return error.ConPtyPipeFailed;
    var hpc: HPCON = undefined;
    const hr = CreatePseudoConsole(.{ .x = @intCast(screen_cols), .y = @intCast(screen_rows) }, in_r, out_w, 0, &hpc);
    _ = CloseHandle(in_r);
    _ = CloseHandle(out_w);
    if (hr < 0) {
        std.debug.print("[conpty] CreatePseudoConsole failed hr=0x{x}\n", .{@as(u32, @bitCast(hr))});
        return error.CreatePseudoConsoleFailed;
    }

    var attr_size: usize = 0;
    _ = InitializeProcThreadAttributeList(null, 1, 0, &attr_size);
    const attr_mem = try alloc.alignedAlloc(u8, .@"16", attr_size);
    defer alloc.free(attr_mem);
    if (InitializeProcThreadAttributeList(attr_mem.ptr, 1, 0, &attr_size) == 0) return error.ConPtyAttrFailed;
    defer DeleteProcThreadAttributeList(attr_mem.ptr);
    if (UpdateProcThreadAttribute(attr_mem.ptr, 0, PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE, hpc, @sizeOf(HPCON), null, null) == 0)
        return error.ConPtyAttrFailed;

    // bInheritHandles FALSE, and STARTF_USESTDHANDLES with all three std
    // handles NULL: without it a child inherits THIS process's std handle
    // values when they are redirected (e.g. under `zig build`, where stdout is
    // the build-runner pipe) and writes its TUI there instead of to the
    // pseudo console. NULL handles make it fall back to the console.
    var si = STARTUPINFOEXW{
        .StartupInfo = .{ .cb = @sizeOf(STARTUPINFOEXW), .dwFlags = STARTF_USESTDHANDLES },
        .lpAttributeList = attr_mem.ptr,
    };
    var pi = PROCESS_INFORMATION{};
    const ok = CreateProcessW(null, cmd16.ptr, null, null, 0, EXTENDED_STARTUPINFO_PRESENT | CREATE_UNICODE_ENVIRONMENT, env16.ptr, cwd16.ptr, &si, &pi);
    if (ok == 0) {
        std.debug.print("[conpty] CreateProcessW failed GetLastError={} cmd={s}\n", .{ GetLastError(), cmd8.items });
        return error.CreateProcessFailed;
    }
    _ = CloseHandle(pi.hThread.?);

    var screen = try PtyScreen.init(alloc, screen_cols, screen_rows);
    defer screen.deinit();
    // ConPTY drives a VT terminal with newline mode off: a bare LF is its
    // cursor-down and keeps the column.
    screen.vs.lf_resets_col = false;
    var sh = Shared{
        .alloc = alloc,
        .screen = &screen,
        .out_r = out_r,
        .in_w = in_w,
        .proc = pi.hProcess.?,
        .create_hr = hr,
        .create_proc_ok = true,
        .pid = pi.dwProcessId,
    };
    defer sh.raw.deinit(alloc);
    {
        var tmp16: [400]u16 = undefined;
        const n = GetTempPathW(tmp16.len, &tmp16);
        const name = try std.fmt.allocPrint(alloc, "pz-conpty-dump-{d}.txt", .{pi.dwProcessId});
        defer alloc.free(name);
        const p16 = try std.unicode.utf8ToUtf16LeAlloc(alloc, name);
        defer alloc.free(p16);
        if (n > 0 and n < tmp16.len and n + p16.len < sh.dump_path.len) {
            @memcpy(sh.dump_path[0..n], tmp16[0..n]);
            @memcpy(sh.dump_path[n .. n + p16.len], p16);
            sh.dump_path_len = n + p16.len;
            const l8 = std.unicode.utf16LeToUtf8(&sh.dump_path8, sh.dump_path[0..sh.dump_path_len]) catch 0;
            sh.dump_path8_len = l8;
            std.debug.print("[conpty] dump file: {s}\n", .{sh.dump_path8[0..l8]});
            sh.dump("started", false);
        }
    }
    var snaps = std.ArrayList(InteractiveOut.Snapshot).empty;
    defer {
        for (snaps.items) |snap| alloc.free(snap.grid);
        snaps.deinit(alloc);
    }

    const reader = std.Thread.spawn(.{}, readerMain, .{&sh}) catch |err| {
        _ = TerminateProcess(sh.proc, 1);
        return err;
    };
    const watchdog = std.Thread.spawn(.{}, watchdogMain, .{ &sh, watchdogBudgetMs(steps) }) catch |err| {
        _ = TerminateProcess(sh.proc, 1);
        return err;
    };

    var close_hung = false;
    var term: ?std.process.Child.Term = null;
    var steps_err: ?anyerror = null;

    runSteps(&sh, alloc, hpc, steps, &snaps) catch |err| {
        steps_err = err;
    };

    // Shutdown, in the order that cannot hang: let the child quit, kill it if
    // it does not, close the pseudo console on its own thread while the reader
    // thread keeps draining, then end the reader and close the handles.
    {
        var waited: i64 = 0;
        while (waited < 2000 and !sh.exited()) : (waited += 10) sleepMs(10);
        if (sh.exited()) {
            var code: DWORD = 0;
            const got_exit_code = GetExitCodeProcess(sh.proc, &code) != 0;
            term = exitTerm(got_exit_code, code);
        } else {
            _ = TerminateProcess(sh.proc, 1);
            _ = WaitForSingleObject(sh.proc, 2000);
        }
        var cc = CloseCtx{ .hpc = hpc };
        const ct = std.Thread.spawn(.{}, CloseCtx.run, .{&cc}) catch null;
        if (ct) |t| {
            const until = iog.unixMilli() + close_grace_ms;
            while (!cc.done.load(.acquire) and iog.unixMilli() < until) sleepMs(5);
            if (cc.done.load(.acquire)) {
                t.join();
            } else {
                close_hung = true;
                t.detach();
                sh.dump("ClosePseudoConsole did not return", true);
            }
        }
        // After ClosePseudoConsole the output pipe breaks and the reader ends;
        // cancel its pending read if conhost is slow to do so.
        const until = iog.unixMilli() + 2000;
        while (!sh.reader_done.load(.acquire) and iog.unixMilli() < until) sleepMs(5);
        if (!sh.reader_done.load(.acquire)) _ = CancelIoEx(sh.out_r, null);
        reader.join();
        sh.finished.store(true, .release);
        watchdog.join();
        _ = CloseHandle(sh.proc);
        _ = CloseHandle(sh.in_w);
        _ = CloseHandle(sh.out_r);
    }

    writeRawVt(alloc, sh.raw.items);
    if (steps_err) |err| return err;
    if (close_hung) return error.ClosePseudoConsoleHung;
    if (sh.reader_failed.load(.acquire)) return error.ConPtyReaderFailed;

    return .{
        .output = try sh.raw.toOwnedSlice(alloc),
        .stderr = try alloc.alloc(u8, 0),
        .snapshots = try snaps.toOwnedSlice(alloc),
        .term = term,
    };
}

// Child.Term.exited is eight bits. Preserve wider Windows status codes
// and never count a failed query or a status like 0x100 as success.
fn exitTerm(ok: bool, code: DWORD) ?std.process.Child.Term {
    if (!ok) return null;
    if (code > std.math.maxInt(u8)) return .{ .unknown = code };
    return .{ .exited = @intCast(code) };
}

test "MEM-PTY: a missing or wide Windows exit code cannot report a clean exit" {
    try std.testing.expect(exitTerm(false, 0) == null);
    try std.testing.expect(exitTerm(true, 0).?.success());
    try std.testing.expectEqual(@as(u8, 255), exitTerm(true, 255).?.exited);
    for ([_]DWORD{ 256, 0xc0000005 }) |code| {
        const term = exitTerm(true, code).?;
        try std.testing.expect(!term.success());
        try std.testing.expectEqual(code, term.unknown);
    }
}

fn runSteps(
    sh: *Shared,
    alloc: std.mem.Allocator,
    hpc: HPCON,
    steps: []const InteractiveStep,
    snaps: *std.ArrayList(InteractiveOut.Snapshot),
) !void {
    for (steps) |step| {
        if (sh.timed_out.load(.acquire)) return error.HarnessDeadline;
        switch (step) {
            .inject => |data| {
                sh.write(data) catch |err| {
                    if (!sh.dumped.swap(true, .acq_rel)) sh.dump("inject failed", true);
                    return err;
                };
            },
            .wait_for => |w| {
                const deadline = iog.unixMilli() + @as(i64, @intCast(w.timeout_ms));
                var dead_seen: ?i64 = null;
                const wait_start = iog.unixMilli();
                while (true) {
                    sh.lock.lock();
                    const has = sh.screen.hasText(w.text);
                    const got_bytes = sh.total_read;
                    sh.lock.unlock();
                    if (try has) break;
                    // Self-check: a live child that wrote nothing to the console
                    // is writing somewhere else (inherited std handles).
                    if (got_bytes == 0 and iog.unixMilli() - wait_start > first_output_ms and !sh.exited()) {
                        if (!sh.dumped.swap(true, .acq_rel)) sh.dump("child alive but 0 bytes on console pipe (output not going to the pseudo console)", true);
                        return error.ConPtyNoConsoleOutput;
                    }
                    if (sh.timed_out.load(.acquire)) return error.HarnessDeadline;
                    if (sh.exited()) {
                        // Let the reader deliver what is already buffered.
                        const now = iog.unixMilli();
                        if (dead_seen == null) dead_seen = now;
                        if (now - dead_seen.? > 300) {
                            if (!sh.dumped.swap(true, .acq_rel)) sh.dump("child exited while waiting for text", true);
                            std.debug.print("[conpty] was waiting for: {s}\n", .{w.text});
                            return error.ChildExited;
                        }
                    }
                    if (iog.unixMilli() >= deadline) {
                        if (!sh.dumped.swap(true, .acq_rel)) sh.dump("wait_for timed out", true);
                        std.debug.print("[conpty] was waiting for: {s}\n", .{w.text});
                        return error.WaitForTimedOut;
                    }
                    sleepMs(10);
                }
            },
            .wait_gone => |w| {
                const deadline = iog.unixMilli() + @as(i64, @intCast(w.timeout_ms));
                while (true) {
                    sh.lock.lock();
                    const has = sh.screen.hasText(w.text);
                    sh.lock.unlock();
                    if (!try has) break;
                    if (sh.timed_out.load(.acquire)) return error.HarnessDeadline;
                    if (iog.unixMilli() >= deadline) {
                        if (!sh.dumped.swap(true, .acq_rel)) sh.dump("wait_gone timed out", true);
                        std.debug.print("[conpty] was waiting for this to go: {s}\n", .{w.text});
                        return error.WaitGoneTimedOut;
                    }
                    sleepMs(10);
                }
            },
            .settle => |s| {
                const start = iog.unixMilli();
                const deadline = start + @as(i64, @intCast(s.timeout_ms));
                sh.lock.lock();
                var seen = sh.total_read;
                sh.lock.unlock();
                var since = start;
                while (true) {
                    sleepMs(10);
                    if (sh.timed_out.load(.acquire)) return error.HarnessDeadline;
                    sh.lock.lock();
                    const now_read = sh.total_read;
                    sh.lock.unlock();
                    const now = iog.unixMilli();
                    if (now_read != seen) {
                        seen = now_read;
                        since = now;
                    } else if (now - since >= @as(i64, @intCast(s.quiet_ms))) break;
                    if (now >= deadline) {
                        if (!sh.dumped.swap(true, .acq_rel)) sh.dump("settle timed out: the console kept writing", true);
                        return error.SettleTimedOut;
                    }
                }
            },
            .wait_until => |w| {
                const deadline = iog.unixMilli() + @as(i64, @intCast(w.timeout_ms));
                while (true) {
                    sh.lock.lock();
                    const taken = sh.screen.textGrid();
                    sh.lock.unlock();
                    const grid = try taken;
                    const holds = w.check(grid);
                    alloc.free(grid);
                    if (holds) break;
                    if (sh.timed_out.load(.acquire)) return error.HarnessDeadline;
                    if (iog.unixMilli() >= deadline) {
                        if (!sh.dumped.swap(true, .acq_rel)) sh.dump("wait_until timed out", true);
                        std.debug.print("[conpty] was waiting until: {s}\n", .{w.what});
                        return error.WaitUntilTimedOut;
                    }
                    sleepMs(20);
                }
            },
            .snapshot, .extract_ast => |label| {
                sh.lock.lock();
                defer sh.lock.unlock();
                const grid = try sh.screen.textGrid();
                errdefer alloc.free(grid);
                try snaps.append(alloc, .{ .label = label, .grid = grid });
            },
            .sample_private => |label| {
                if (sh.exited()) return error.ChildExited;
                var info = std.mem.zeroes(ProcessMemoryCounters);
                info.cb = @sizeOf(ProcessMemoryCounters);
                if (K32GetProcessMemoryInfo(sh.proc, &info, info.cb) == 0 or info.cb != @sizeOf(ProcessMemoryCounters))
                    return error.MissingProcessStatus;
                const grid = try std.fmt.allocPrint(alloc, "{d}", .{info.private_usage / 1024});
                errdefer alloc.free(grid);
                try snaps.append(alloc, .{ .label = label, .grid = grid });
            },
            .sleep => |ms| sleepMs(ms),
            .resize => |r| {
                _ = ResizePseudoConsole(hpc, .{ .x = @intCast(r.cols), .y = @intCast(r.rows) });
                // The emulator mirrors the console size; conhost repaints.
                sh.lock.lock();
                defer sh.lock.unlock();
                try sh.screen.resize(r.cols, r.rows);
            },
            // A console process has no SIGTERM to send; the shared IR-7 test
            // skips itself on this host, and the step compiles anyway.
            .signal => |sig| {
                _ = sig;
                sleepMs(20);
            },
        }
    }
}
