//! P20 on Windows: the orphan sweep of a run that started a child.
//!
//! `P20 the run ends every child it started` (`src/core/subagents_test.zig`)
//! proves that the run model cleans up after itself, with the test harness as
//! the child. This test proves the same for the real binary on Windows: the
//! run's turn asks for the `agent` tool, which starts a real `pz --child`
//! process over the child-agent RPC (`core/agent.zig`,
//! `ChildProc.spawnAgent`), the parent is killed the way a crash kills it
//! (`TerminateProcess`), and the sweep shows that the child of that run is
//! gone within a few seconds.
//!
//! The child is found in the process snapshot: the snapshot names the parent
//! of every process, so the child of this run is the entry whose parent is
//! the pid of the run. The name of the entry is the wide name of the binary,
//! so the child is the `pz.exe` among them.
//!
//! The run is killed while the child is still working: the stub answers the
//! run's first turn with the tool call, and the child's own request is never
//! answered, so the child is still running when the parent dies.
//!
//! Windows only: the child tree is owned by a Job Object with
//! `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE` (`src/core/agent_win.zig`), and the
//! sweep is about that. On POSIX the child dies with the process group, and
//! the row's own test covers the run model there.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const build_options = @import("build_options");
const http_mock = @import("http_mock.zig");

/// The Windows process tools the sweep needs. They do not exist on POSIX,
/// so the whole namespace is compiled away there.
const win = if (builtin.os.tag == .windows) struct {
    const win32 = std.os.windows;

    /// One entry of the process snapshot (PROCESSENTRY32W).
    ///
    /// The layout is the one of the Windows header: `th32DefaultHeapID` is a
    /// pointer-sized `ULONG_PTR`, so the entry is 568 bytes on x86_64 and
    /// the snapshot rejects any other size with `ERROR_BAD_LENGTH`. The same
    /// shape is used in `src/core/tools/bash.zig`.
    const PROCESSENTRY32W = extern struct {
        dwSize: win32.DWORD,
        cntUsage: win32.DWORD,
        th32ProcessID: win32.DWORD,
        th32DefaultHeapID: usize,
        th32ModuleID: win32.DWORD,
        cntThreads: win32.DWORD,
        th32ParentProcessID: win32.DWORD,
        pcPriClassBase: i32,
        dwFlags: win32.DWORD,
        szExeFile: [260]u16,
    };

    pub extern "kernel32" fn CreateToolhelp32Snapshot(dwFlags: win32.DWORD, th32ProcessID: win32.DWORD) callconv(.winapi) win32.HANDLE;
    pub extern "kernel32" fn Process32FirstW(hSnapshot: win32.HANDLE, lppe: *PROCESSENTRY32W) callconv(.winapi) c_int;
    pub extern "kernel32" fn Process32NextW(hSnapshot: win32.HANDLE, lppe: *PROCESSENTRY32W) callconv(.winapi) c_int;
    pub extern "kernel32" fn OpenProcess(dwDesiredAccess: win32.DWORD, bInheritHandle: c_int, dwProcessId: win32.DWORD) callconv(.winapi) ?win32.HANDLE;
    pub extern "kernel32" fn TerminateProcess(hProcess: win32.HANDLE, uExitCode: win32.UINT) callconv(.winapi) c_int;
    pub extern "kernel32" fn GetProcessId(hProcess: win32.HANDLE) callconv(.winapi) win32.DWORD;
    pub extern "kernel32" fn GetExitCodeProcess(hProcess: win32.HANDLE, lpExitCode: *win32.DWORD) callconv(.winapi) c_int;

    const TH32CS_SNAPPROCESS: win32.DWORD = 0x0000_0002;
    const PROCESS_QUERY_LIMITED_INFORMATION: win32.DWORD = 0x1000;
    const PROCESS_TERMINATE: win32.DWORD = 0x0001;

    /// The exit code of a process that is still running.
    const STILL_ACTIVE: win32.DWORD = 259;

    /// The handle a failed call returns.
    const INVALID_HANDLE_BITS: usize = std.math.maxInt(usize);

    /// One process of the snapshot.
    pub const Entry = struct {
        pid: u32,
        parent: u32,
        /// The name of the binary, as the wide name of the entry holds it.
        exe: [260]u16,
    };

    /// The pid of the process behind a handle.
    pub fn processId(handle: win32.HANDLE) u32 {
        return GetProcessId(handle);
    }

    /// True when a process with that pid is still running.
    ///
    /// The pid alone cannot answer the question: a terminated process keeps
    /// its pid reserved for a while. The exit code of a running process is
    /// `STILL_ACTIVE`, so that is what this asks.
    pub fn alive(pid: u32) bool {
        const handle = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid) orelse return false;
        defer win32.CloseHandle(handle);
        var code: win32.DWORD = 0;
        if (GetExitCodeProcess(handle, &code) == 0) return false;
        return code == STILL_ACTIVE;
    }

    /// Ends a process by its pid. The sweep only ever kills the processes it
    /// started itself.
    pub fn kill(pid: u32) void {
        const handle = OpenProcess(PROCESS_TERMINATE, 0, pid) orelse return;
        defer win32.CloseHandle(handle);
        _ = TerminateProcess(handle, 1);
    }

    /// The processes of the machine, as many of them as `out` holds.
    pub fn snapshot(out: []Entry) usize {
        const snap = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
        if (@intFromPtr(snap) == INVALID_HANDLE_BITS) return 0;
        defer win32.CloseHandle(snap);
        var entry: PROCESSENTRY32W = std.mem.zeroes(PROCESSENTRY32W);
        entry.dwSize = @sizeOf(PROCESSENTRY32W);
        if (Process32FirstW(snap, &entry) == 0) return 0;
        var count: usize = 0;
        while (true) {
            if (count < out.len) {
                out[count].pid = entry.th32ProcessID;
                out[count].parent = entry.th32ParentProcessID;
                out[count].exe = entry.szExeFile;
            }
            count += 1;
            if (Process32NextW(snap, &entry) == 0) break;
        }
        return @min(count, out.len);
    }

    /// True when the name of a process is this one, compared without regard
    /// to case: the name of a binary is ASCII.
    pub fn named(entry: Entry, name: []const u8) bool {
        if (name.len >= entry.exe.len) return false;
        if (entry.exe[name.len] != 0) return false;
        for (name, entry.exe[0..name.len]) |byte, wide| {
            if (wide > 0x7f or std.ascii.toLower(byte) != std.ascii.toLower(@intCast(wide))) return false;
        }
        return true;
    }
} else struct {};

/// The Anthropic Messages stream of one tool call: the `agent` tool with the
/// agent id of this run.
fn agentCallSse(alloc: std.mem.Allocator, agent: []const u8) ![]u8 {
    // The arguments of the call, as the JSON text the provider streams: the
    // `agent` tool takes the id of the child agent and the task of it.
    const args = try std.fmt.allocPrint(alloc, "{{\"agent_id\":\"{s}\",\"prompt\":\"the orphan sweep\"}}", .{agent});
    defer alloc.free(args);
    // The same text as a JSON string, so it can be the value of the
    // `partial_json` field of the delta.
    const quoted = try std.json.Stringify.valueAlloc(alloc, args, .{});
    defer alloc.free(quoted);
    return std.fmt.allocPrint(alloc,
        \\event: message_start
        \\data: {{"type":"message_start","message":{{"id":"msg_1","model":"stub","usage":{{"input_tokens":3,"output_tokens":1}}}}}}
        \\
        \\event: content_block_start
        \\data: {{"type":"content_block_start","index":0,"content_block":{{"type":"tool_use","id":"toolu_1","name":"agent","input":{{}}}}}}
        \\
        \\event: content_block_delta
        \\data: {{"type":"content_block_delta","index":0,"delta":{{"type":"input_json_delta","partial_json":{s}}}}}
        \\
        \\event: content_block_stop
        \\data: {{"type":"content_block_stop","index":0}}
        \\
        \\event: message_delta
        \\data: {{"type":"message_delta","delta":{{"stop_reason":"tool_use"}},"usage":{{"output_tokens":1}}}}
        \\
        \\event: message_stop
        \\data: {{"type":"message_stop"}}
        \\
    , .{quoted});
}

/// The sweep: start the run, let it start a child, kill the parent and prove
/// that the child is gone.
fn sweep(alloc: std.mem.Allocator) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try iog.makePath(tmp.dir, "home/.pz");
    try iog.makePath(tmp.dir, "cwd");
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const home = try std.fs.path.join(alloc, &.{ root, "home" });
    defer alloc.free(home);
    const cwd = try std.fs.path.join(alloc, &.{ root, "cwd" });
    defer alloc.free(cwd);

    // The marker of this run: the id of the child agent. It is in the
    // command line of the child (`pz --child <agent> ...`), so the process
    // the sweep finds is this run's child and not another `pz`.
    const agent = try std.fmt.allocPrint(alloc, "pz-orphan-{d}", .{iog.unixMilli()});
    defer alloc.free(agent);

    // The stub answers the run's first turn with the tool call that starts
    // the child, and nothing else: the child's own request is never
    // answered, so the child is still working when the parent dies, and the
    // run waits for the tool call to come back.
    const call = try agentCallSse(alloc, agent);
    defer alloc.free(call);
    var server = try http_mock.Server.initSeqOwned(alloc, &.{.{ .status = "200 OK", .headers = &.{
        "Content-Type: text/event-stream",
        "Connection: close",
    }, .body = call }});
    defer server.deinit();
    const url = try server.urlAlloc(alloc, "");
    defer alloc.free(url);

    // The model catalog of the run: the built-in anthropic provider, pointed
    // at the loopback stub. The child reads the same catalog from the same
    // home.
    const models = try std.fmt.allocPrint(alloc, "{{\"providers\":{{\"anthropic\":{{\"baseUrl\":\"{s}\"}}}}}}", .{url});
    defer alloc.free(models);
    try iog.writeFile(tmp.dir, "home/.pz/models.json", models);

    const thr = try server.spawn();
    defer server.join(thr) catch {};

    // The run itself.
    const exe = try iog.realpathAlloc(alloc, iog.cwd(), build_options.pz_bin_path);
    defer alloc.free(exe);
    const argv = [_][]const u8{
        exe,
        "-p",
        "start a child agent",
        "--provider",
        "anthropic",
        "--model",
        "claude-sonnet-4-5",
    };
    var env = try iog.environMap(alloc);
    defer env.deinit();
    try env.put("HOME", home);
    try env.put("ANTHROPIC_API_KEY", "sk-ant-fake");
    try env.put("USERPROFILE", home);
    try env.put("LOCALAPPDATA", home);
    try env.put("APPDATA", home);
    try env.put("TEMP", home);
    try env.put("TMP", home);
    try env.put("PZ_SKIP_VERSION_CHECK", "1");
    const out_file = try tmp.dir.createFile(iog.get(), "stdout.txt", .{ .truncate = true });
    defer out_file.close(iog.get());
    const err_file = try tmp.dir.createFile(iog.get(), "stderr.txt", .{ .truncate = true });
    defer err_file.close(iog.get());

    var parent = try std.process.spawn(iog.get(), .{
        .argv = &argv,
        .cwd = .{ .path = cwd },
        .environ_map = &env,
        .stdin = .ignore,
        .stdout = .{ .file = out_file },
        .stderr = .{ .file = err_file },
    });
    const parent_pid = win.processId(parent.id.?);

    // The child of this run: the `pz` process the parent started.
    var entries: [512]win.Entry = undefined;
    var child_pid: ?u32 = null;
    const started_by = iog.unixMilli() + 20_000;
    while (iog.unixMilli() < started_by) {
        const count = win.snapshot(&entries);
        for (entries[0..count]) |entry| {
            if (entry.parent != parent_pid) continue;
            if (!win.named(entry, "pz.exe")) continue;
            child_pid = entry.pid;
            break;
        }
        if (child_pid != null) break;
        iog.sleepNs(20 * std.time.ns_per_ms) catch {};
    }
    if (child_pid == null) {
        const count = win.snapshot(&entries);
        std.debug.print("P20 orphan sweep: the snapshot holds {d} processes, the run is {d}\n", .{ count, parent_pid });
        for (entries[0..count]) |entry| {
            if (!win.named(entry, "pz.exe")) continue;
            std.debug.print("[pty] a pz.exe is {d}, its parent is {d}\n", .{ entry.pid, entry.parent });
        }
        std.debug.print("[pty] the run is alive: {}\n", .{win.alive(parent_pid)});
        std.debug.print("[pty] the stub served {d} request(s)\n", .{server.requestCount()});
    }
    const child = child_pid orelse {
        const stderr_text = tmp.dir.readFileAlloc(iog.get(), "stderr.txt", alloc, .limited(64 * 1024)) catch "";
        defer alloc.free(stderr_text);
        const stdout_text = tmp.dir.readFileAlloc(iog.get(), "stdout.txt", alloc, .limited(64 * 1024)) catch "";
        defer alloc.free(stdout_text);
        std.debug.print("P20 orphan sweep: the run started no child pz\n[pty] stderr: {s}\n[pty] stdout: {s}\n", .{ stderr_text, stdout_text });
        _ = parent.kill(iog.get());
        return error.TestUnexpectedResult;
    };
    // The child is the test's own: it is killed with the sweep if the sweep
    // fails, so the test never leaves a process behind.
    defer win.kill(child);

    // The child is bound to the job object of the run right after it is
    // started, so the sweep waits for that to have happened before it kills
    // the parent.
    iog.sleepNs(500 * std.time.ns_per_ms) catch {};

    // The child is still working: the sweep is about a child that outlives
    // its parent, so a child that is already gone proves nothing.
    if (!win.alive(child)) {
        std.debug.print("P20 orphan sweep: the child pz {d} of the run {d} was already gone\n", .{ child, parent_pid });
        return error.TestUnexpectedResult;
    }

    // The parent dies the way a crash kills it: no unwinding, no cleanup.
    _ = win.TerminateProcess(parent.id.?, 1);
    _ = parent.wait(iog.get()) catch {};

    // The sweep: within a few seconds the child of that run is gone.
    const gone_by = iog.unixMilli() + 10_000;
    while (iog.unixMilli() < gone_by) {
        if (!win.alive(child)) break;
        iog.sleepNs(50 * std.time.ns_per_ms) catch {};
    }
    if (win.alive(child)) {
        std.debug.print("P20 orphan sweep: the child pz {d} of the run {d} is still running\n", .{ child, parent_pid });
        return error.TestUnexpectedResult;
    }
}

test "P20 a killed run leaves no child pz behind (the Windows orphan sweep)" {
    if (builtin.os.tag == .windows) {
        try sweep(std.testing.allocator);
        return;
    }
    // The sweep is about the Windows Job Object that owns the child tree
    // (`JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`, `src/core/agent_win.zig`): on
    // POSIX the child dies with the process group of the run, and the row's
    // own test (`P20 the run ends every child it started`) covers the run
    // model there.
    return error.SkipZigTest;
}
