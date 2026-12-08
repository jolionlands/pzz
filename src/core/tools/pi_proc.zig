//! Slice C: finding and running ripgrep and fd the way Pi's `grep` and `find` do.
//!
//! Owner ruling T11 (D1, D2, D10): run the same binaries Pi runs, from `<profile>/bin` first, then
//! the PATH; never download; never search the working directory (the PATH scan keeps only absolute
//! entries and the result is an absolute path). `getToolPath` of `dist/utils/tools-manager.js:75-93`
//! is the model: `<bin>/<name>(.exe)` if it exists, else `rg` / `fd` then `fdfind` on the PATH. pz checks
//! existence only (Pi also runs `--version`: DV13). A missing tool is reported by the tool with Pi's own
//! text (`grep.js:52-56`, `find.js:119-127`).
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const tools = @import("../tools.zig");

const Allocator = std.mem.Allocator;
const is_windows = builtin.os.tag == .windows;

pub const Tool = enum {
    rg,
    fd,

    fn names(self: Tool) []const []const u8 {
        return switch (self) {
            .rg => &.{"rg"},
            .fd => &.{ "fd", "fdfind" },
        };
    }
};

fn exists(path: []const u8) bool {
    const stat = iog.statFile(iog.cwd(), path) catch return false;
    return stat.kind != .directory;
}

/// An absolute path (drive, UNC or `/`); a relative PATH entry is never searched.
fn isAbsolutePath(path: []const u8) bool {
    if (is_windows) {
        if (path.len >= 3 and std.ascii.isAlphabetic(path[0]) and path[1] == ':' and (path[2] == '\\' or path[2] == '/')) return true;
        return path.len >= 2 and (path[0] == '\\' or path[0] == '/') and (path[1] == '\\' or path[1] == '/');
    }
    return path.len > 0 and path[0] == '/';
}

/// `PATH` text of an environment map; the key is found case-insensitively on Windows.
pub fn pathValue(env: *const std.process.Environ.Map) ?[]const u8 {
    if (!is_windows) return env.get("PATH");
    var it = env.iterator();
    while (it.next()) |entry| {
        if (std.ascii.eqlIgnoreCase(entry.key_ptr.*, "PATH")) return entry.value_ptr.*;
    }
    return null;
}

/// The executable of `tool`: `<bin_dir>/<name>` first, then each absolute PATH entry. Owned absolute path,
/// or null when none exists.
pub fn locate(alloc: Allocator, bin_dir: ?[]const u8, path_env: ?[]const u8, tool: Tool) Allocator.Error!?[]u8 {
    const ext = if (is_windows) ".exe" else "";
    if (bin_dir) |dir| {
        const candidate = try std.fmt.allocPrint(alloc, "{s}{c}{s}{s}", .{ dir, std.fs.path.sep, @tagName(tool), ext });
        if (exists(candidate)) return candidate;
        alloc.free(candidate);
    }
    const value = path_env orelse return null;
    for (tool.names()) |name| {
        var it = std.mem.splitScalar(u8, value, if (is_windows) ';' else ':');
        while (it.next()) |raw| {
            const entry = if (is_windows) std.mem.trim(u8, raw, "\"") else raw;
            if (entry.len == 0 or !isAbsolutePath(entry)) continue;
            const candidate = try std.fmt.allocPrint(alloc, "{s}{c}{s}{s}", .{ std.mem.trimEnd(u8, entry, "/\\"), std.fs.path.sep, name, ext });
            if (exists(candidate)) return candidate;
            alloc.free(candidate);
        }
    }
    return null;
}

pub const RunResult = struct {
    stdout: []u8,
    stderr: []u8,
    /// The exit code; null when the child did not exit normally (signal, kill).
    code: ?i32,

    pub fn deinit(self: RunResult, alloc: Allocator) void {
        alloc.free(self.stdout);
        alloc.free(self.stderr);
    }
};

pub const RunError = error{
    OutOfMemory,
    /// The process could not be started; `message` text for Pi's `Failed to run ...: <message>`.
    SpawnFailed,
    /// stdout or stderr exceeded the cap (DV10).
    OutputTooLarge,
};

/// A child request with bounded capture. A supplied map replaces inheritance at spawn.
/// By default interruption terminates/reaps only the directly spawned process.
/// `tree` owns a new POSIX process group or Windows Job Object during errors and
/// interruption. A POSIX group is not a new session; deliberate group escapes
/// are outside its scope. Normal completion retains the existing wait behavior.
pub const Request = struct {
    argv: []const []const u8,
    cwd: std.process.Child.Cwd = .inherit,
    env_map: ?*const std.process.Environ.Map = null,
    /// Capture caps are ignored when discard_output is true.
    stdout_limit: usize = 16_385,
    stderr_limit: usize = 16_385,
    timeout_ms: ?u64 = null,
    cancel: ?*tools.CancelSrc = null,
    /// Own the spawned process group/job during interruption cleanup.
    tree: bool = false,
    /// Send both output streams to the OS null device and return empty output.
    discard_output: bool = false,
};
/// Preserve the operating system and I/O cause; cancellation and limits have explicit meanings.
pub const RequestError = anyerror;

/// Output caps (DV10): Pi holds any amount in memory.
pub const max_stdout_bytes: usize = 256 * 1024 * 1024;
pub const max_stderr_bytes: usize = 4 * 1024 * 1024;

/// How a tool runs its child. The real one is `std_runner`; tests hand the tools canned results.
pub const Runner = struct {
    ctx: ?*anyopaque = null,
    run_fn: *const fn (ctx: ?*anyopaque, alloc: Allocator, argv: []const []const u8) RunError!RunResult,
    request_fn: ?*const fn (?*anyopaque, Allocator, Request) RequestError!RunResult = null,

    /// The message of the last `SpawnFailed` (borrowed, static or owned by ctx); null for a generic one.
    spawn_message_fn: ?*const fn (ctx: ?*anyopaque) []const u8 = null,
    /// Streaming run (see `runStreaming`); null runs to completion and hands the data over once.
    stream_fn: ?*const fn (ctx: ?*anyopaque, alloc: Allocator, argv: []const []const u8, control: StreamControl) RunError!StreamResult = null,

    pub fn request(self: Runner, alloc: Allocator, req: Request) RequestError!RunResult {
        const call = self.request_fn orelse return error.RequestUnsupported;
        return call(self.ctx, alloc, req);
    }

    pub fn stream(self: Runner, alloc: Allocator, argv: []const []const u8, control: StreamControl) RunError!StreamResult {
        if (self.stream_fn) |f| return f(self.ctx, alloc, argv, control);
        const ran = try self.run_fn(self.ctx, alloc, argv);
        const stop = control.on_data(control.data, ran.stdout);
        return .{ .run = ran, .end = if (stop) .stopped else .finished };
    }

    pub fn run(self: Runner, alloc: Allocator, argv: []const []const u8) RunError!RunResult {
        return self.run_fn(self.ctx, alloc, argv);
    }

    pub fn spawnMessage(self: Runner) []const u8 {
        return if (self.spawn_message_fn) |f| f(self.ctx) else "spawn failed";
    }
};

fn stdRun(_: ?*anyopaque, alloc: Allocator, argv: []const []const u8) RunError!RunResult {
    const result = std.process.run(alloc, iog.get(), .{
        .argv = argv,
        .stdout_limit = .limited(max_stdout_bytes),
        .stderr_limit = .limited(max_stderr_bytes),
        .create_no_window = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => return error.OutputTooLarge,
        else => return error.SpawnFailed,
    };
    const code: ?i32 = switch (result.term) {
        .exited => |c| c,
        else => null,
    };
    return .{ .stdout = result.stdout, .stderr = result.stderr, .code = code };
}

const RequestStop = enum { aborted, timeout };
const RequestEvent = union(enum) { done: void, interrupted: RequestStop };

/// The watcher owns the deadline, independently of pipe traffic or callbacks.
const RequestJob = struct {
    alloc: Allocator,
    req: Request,
    until: i96,
    result: ?RunResult = null,
    err: ?RequestError = null,
    cleanup_error: ?RequestError = null,

    fn run(job: *RequestJob) void {
        job.result = capture(job.alloc, job.req, &job.cleanup_error) catch |err| {
            job.err = err;
            return;
        };
    }

    fn watch(job: *RequestJob, io: std.Io) RequestStop {
        while (true) {
            if (job.req.cancel) |src| if (src.isCanceled()) return .aborted;
            const left = job.until -| requestNow(io);
            if (left <= 0) return .timeout;
            std.Io.sleep(io, .fromNanoseconds(@min(left, 10 * std.time.ns_per_ms)), .awake) catch return .aborted;
        }
    }
};

fn requestNow(io: std.Io) i96 {
    return std.Io.Clock.awake.now(io).nanoseconds;
}

fn stdRequest(_: ?*anyopaque, alloc: Allocator, req: Request) RequestError!RunResult {
    if (req.cancel) |src| if (src.isCanceled()) return error.Aborted;
    const io = iog.get();
    const until = if (req.timeout_ms) |ms| until: {
        const span = @as(i96, ms) * std.time.ns_per_ms;
        break :until requestNow(io) +| span;
    } else std.math.maxInt(i96);
    var job: RequestJob = .{ .alloc = alloc, .req = req, .until = until };
    // A completed run may lose the race to the watcher. Its output is still
    // owned here and is released only after every task has joined.
    defer if (job.result) |result| result.deinit(alloc);
    const winner = awaitRequest(&job, io) catch |err| {
        if (job.cleanup_error) |cause| return cause;
        return requestError(err);
    };
    if (job.cleanup_error) |cause| return cause;
    switch (winner) {
        .interrupted => |why| return switch (why) {
            .aborted => error.Aborted,
            .timeout => error.TimedOut,
        },
        .done => {},
    }
    if (job.err) |err| return err;
    const result = job.result.?;
    job.result = null;
    return result;
}

fn awaitRequest(job: *RequestJob, io: std.Io) !RequestEvent {
    var events: [2]RequestEvent = undefined;
    var select = std.Io.Select(RequestEvent).init(io, &events);
    defer select.cancelDiscard();
    try select.concurrent(.done, RequestJob.run, .{job});
    try select.concurrent(.interrupted, RequestJob.watch, .{ job, io });
    const winner = try select.await();
    select.cancelDiscard();
    return winner;
}

/// Capture both streams concurrently, or send both to the OS null device.
/// All error paths terminate the owned
/// process before releasing pending Windows reads, then reap it and close its
/// handles. The Select cancellation also interrupts wait after pipes reach EOF.
fn capture(alloc: Allocator, req: Request, cleanup_error: *?RequestError) RequestError!RunResult {
    const io = iog.get();
    var tree = try OwnedTree.init(req.tree);
    defer tree.deinit();
    var child = std.process.spawn(io, .{
        .argv = req.argv,
        .cwd = req.cwd,
        .environ_map = req.env_map,
        .pgid = if (req.tree and !is_windows) 0 else null,
        .start_suspended = req.tree and is_windows,
        .stdin = .ignore,
        .stdout = if (req.discard_output) .ignore else .pipe,
        .stderr = if (req.discard_output) .ignore else .pipe,
        .create_no_window = true,
    }) catch |err| return requestError(err);
    var alive = true;
    var multi_live = false;
    var multi: std.Io.File.MultiReader = undefined;
    defer {
        if (alive) {
            tree.terminate(io) catch |err| {
                cleanup_error.* = err;
            };
            if (req.tree or req.discard_output) {
                forceOwned(&child) catch |err| {
                    if (cleanup_error.* == null) cleanup_error.* = err;
                };
            } else terminateNow(&child);
        }
        if (multi_live) multi.deinit();
        if (alive) {
            if (req.tree or req.discard_output) {
                if (child.id != null) reapOwned(&child, io, cleanup_error);
            } else child.kill(io);
        }
    }
    try tree.attach(&child);
    if (req.discard_output) {
        // There are no pipe readers in this mode. Keep the native PID/handle
        // until wait completes so interruption can still terminate and reap it.
        const stdout = try alloc.alloc(u8, 0);
        errdefer alloc.free(stdout);
        const stderr = try alloc.alloc(u8, 0);
        errdefer alloc.free(stderr);
        const term = waitOwned(&child, io, null) catch |err| return requestError(err);
        try tree.release();
        alive = false;
        return .{
            .stdout = stdout,
            .stderr = stderr,
            .code = switch (term) {
                .exited => |code| code,
                else => null,
            },
        };
    }
    var reader_buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
    multi.init(alloc, io, reader_buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    multi_live = true;
    const stdout_reader = multi.reader(0);
    const stderr_reader = multi.reader(1);
    while (multi.fill(64, .none)) |_| {
        if (stdout_reader.buffered().len > req.stdout_limit or stderr_reader.buffered().len > req.stderr_limit)
            return error.OutputTooLarge;
    } else |err| switch (err) {
        error.EndOfStream => {},
        else => {
            multi.checkAnyError() catch |cause| return requestError(cause);
            return requestError(err);
        },
    }
    multi.checkAnyError() catch |err| return requestError(err);
    // Finish every fallible output allocation while the owned leader is still
    // unreaped; an allocation failure must also clean its live group/job.
    const stdout = try multi.toOwnedSlice(0);
    errdefer alloc.free(stdout);
    const stderr = try multi.toOwnedSlice(1);
    errdefer alloc.free(stderr);
    const term = (if (req.tree) waitOwned(&child, io, null) else child.wait(io)) catch |err| return requestError(err);
    try tree.release();
    alive = false;
    return .{
        .stdout = stdout,
        .stderr = stderr,
        .code = switch (term) {
            .exited => |code| code,
            else => null,
        },
    };
}

// Only the directly spawned PID is waitable by this process. The group/job
// receives termination before reads are released; the direct leader is kept
// unreaped until escalation ends so its numeric PGID cannot be reused.
const OwnedTree = struct {
    enabled: bool,
    pgid: i32 = 0,
    job: ?std.os.windows.HANDLE = null,

    fn init(enabled: bool) !OwnedTree {
        var tree: OwnedTree = .{ .enabled = enabled };
        if (is_windows and enabled) {
            tree.job = WinJob.CreateJobObjectW(null, null) orelse return WinJob.lastError();
            errdefer tree.deinit();
            try tree.killOnClose(true);
        }
        return tree;
    }

    fn deinit(tree: *OwnedTree) void {
        if (is_windows) {
            if (tree.job) |job| std.os.windows.CloseHandle(job);
        }
    }

    fn attach(tree: *OwnedTree, child: *std.process.Child) !void {
        if (!tree.enabled) return;
        if (is_windows) {
            if (!WinJob.AssignProcessToJobObject(tree.job.?, child.id.?).toBool()) return WinJob.lastError();
            const status = std.os.windows.ntdll.NtResumeThread(child.thread_handle, null);
            if (status != .SUCCESS) return std.os.windows.unexpectedStatus(status);
        } else {
            tree.pgid = child.id.?;
            if (tree.pgid <= 1) return error.InvalidOwnedProcessGroup;
        }
    }

    fn killOnClose(tree: *OwnedTree, enabled: bool) !void {
        var info: WinJob.ExtendedLimit = std.mem.zeroes(WinJob.ExtendedLimit);
        info.basic.limit_flags = if (enabled) 0x2000 else 0;
        if (!WinJob.SetInformationJobObject(tree.job.?, 9, &info, @sizeOf(WinJob.ExtendedLimit)).toBool()) return WinJob.lastError();
    }

    fn release(tree: *OwnedTree) !void {
        // The source only terminates on failure/interruption. A successful
        // direct child may intentionally leave a background process behind.
        if (is_windows and tree.job != null) try tree.killOnClose(false);
    }

    fn terminate(tree: *OwnedTree, io: std.Io) !void {
        if (!tree.enabled) return;
        const old = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(old);
        if (is_windows) {
            if (!WinJob.TerminateJobObject(tree.job.?, 1).toBool()) return WinJob.lastError();
            const until = requestNow(io) + 5000 * std.time.ns_per_ms;
            while (try tree.windowsRunning(io, until)) {
                if (requestNow(io) >= until) return error.ProcessTreeCleanupTimedOut;
                try std.Io.sleep(io, .fromMilliseconds(10), .awake);
            }
        } else if (tree.pgid != 0) {
            var cause: ?anyerror = null;
            tree.signal(.TERM) catch |err| {
                cause = err;
            };
            // github-extract.ts:500-535 gives helpers three seconds, including
            // helpers that ignore TERM. This scope retains the leader PID.
            if (cause == null) std.Io.sleep(io, .fromMilliseconds(3000), .awake) catch |err| {
                cause = err;
            };
            // Escalation is still attempted if TERM or the grace sleep fails.
            tree.signal(.KILL) catch |err| {
                if (cause == null) cause = err;
            };
            if (cause) |err| return err;
        }
    }

    fn windowsRunning(tree: *OwnedTree, io: std.Io, until: i96) !bool {
        // ActiveProcesses includes terminated objects with retained handles.
        // Inspect actual process states instead; our own leader handle remains
        // owned until the direct reap, and callers may retain descendant handles.
        const header_words = @divExact(@offsetOf(WinJob.ProcessIds, "pids"), @sizeOf(usize));
        var stack: [64 + header_words]usize = undefined;
        var storage: []usize = &stack;
        var heap: ?[]usize = null;
        defer if (heap) |bytes| std.heap.page_allocator.free(bytes);
        while (true) {
            if (requestNow(io) >= until) return error.ProcessTreeCleanupTimedOut;
            const info: *WinJob.ProcessIds = @ptrCast(storage.ptr);
            info.assigned = 0;
            info.returned = 0;
            const ok = WinJob.QueryInformationJobObject(tree.job.?, 3, info, @intCast(storage.len * @sizeOf(usize)), null).toBool();
            if (!ok and std.os.windows.GetLastError() != .MORE_DATA) return WinJob.lastError();
            const capacity = storage.len - header_words;
            if (!ok or info.returned < info.assigned) {
                const count = @max(@as(usize, info.assigned), capacity * 2);
                if (count > std.math.maxInt(u32) / @sizeOf(usize) - header_words) return error.ProcessTreeTooLarge;
                const words = header_words + count;
                const grown = try std.heap.page_allocator.alloc(usize, words);
                if (heap) |bytes| std.heap.page_allocator.free(bytes);
                heap = grown;
                storage = grown;
                continue;
            }
            if (info.returned > capacity) return error.InvalidProcessList;
            const ids = storage[header_words..][0..info.returned];
            for (ids) |pid| {
                const id = std.math.cast(u32, pid) orelse return error.InvalidProcessId;
                if (id == 0) return error.InvalidProcessId;
                const process = WinJob.OpenProcess(0x00101000, .FALSE, id) orelse switch (std.os.windows.GetLastError()) {
                    .INVALID_PARAMETER => continue, // The listed process has gone.
                    else => |err| return WinJob.codeError(err),
                };
                defer std.os.windows.CloseHandle(process);
                // A listed PID may exit and be reused before OpenProcess. Never
                // wait on a different process that no longer belongs to our job.
                var belongs: std.os.windows.BOOL = undefined;
                if (!WinJob.IsProcessInJob(process, tree.job.?, &belongs).toBool()) return WinJob.lastError();
                if (!belongs.toBool()) continue;
                switch (WinJob.WaitForSingleObject(process, 0)) {
                    0 => {},
                    0x102 => return true,
                    else => return WinJob.lastError(),
                }
            }
            return false;
        }
    }

    fn signal(tree: *OwnedTree, sig: std.posix.SIG) !void {
        if (tree.pgid <= 1) return error.InvalidOwnedProcessGroup;
        std.posix.kill(-tree.pgid, sig) catch |err| switch (err) {
            error.ProcessNotFound => return, // The owned group is already empty.
            else => return err,
        };
    }
};

fn forceOwned(child: *std.process.Child) !void {
    const id = child.id orelse return;
    if (is_windows) {
        const status = std.os.windows.ntdll.NtTerminateProcess(id, @fromBackingInt(@intCast(1)));
        switch (status) {
            .SUCCESS, .PROCESS_IS_TERMINATING => {}, // A terminated job already stopped it.
            else => return std.os.windows.unexpectedStatus(status),
        }
    } else {
        std.posix.kill(id, .KILL) catch |err| switch (err) {
            error.ProcessNotFound => return,
            else => return err,
        };
    }
}

fn reapOwned(child: *std.process.Child, io: std.Io, cleanup_error: *?RequestError) void {
    const old = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(old);
    _ = waitOwned(child, io, requestNow(io) + 5000 * std.time.ns_per_ms) catch |err| {
        if (cleanup_error.* == null) cleanup_error.* = err;
        closeOwned(child, io);
        return;
    };
}

fn closeOwned(child: *std.process.Child, io: std.Io) void {
    if (child.stdin) |file| file.close(io);
    if (child.stdout) |file| file.close(io);
    if (child.stderr) |file| file.close(io);
    if (is_windows) {
        if (child.id) |handle| {
            std.os.windows.CloseHandle(handle);
            std.os.windows.CloseHandle(child.thread_handle);
        }
    }
    child.stdin = null;
    child.stdout = null;
    child.stderr = null;
    child.id = null;
}

fn waitOwned(child: *std.process.Child, io: std.Io, until: ?i96) !std.process.Child.Term {
    while (true) {
        try io.checkCancel();
        if (is_windows) {
            switch (WinJob.WaitForSingleObject(child.id.?, 0)) {
                0 => {
                    // The handle is signaled; std's wait can no longer block.
                    // Its cleanup must not discard the handle on cancellation.
                    const old = io.swapCancelProtection(.blocked);
                    defer _ = io.swapCancelProtection(old);
                    return child.wait(io);
                },
                0x102 => {},
                else => return WinJob.lastError(),
            }
        } else {
            var status: c_int = undefined;
            const rc = std.posix.system.waitpid(child.id.?, &status, std.posix.W.NOHANG);
            switch (std.posix.errno(rc)) {
                .SUCCESS => if (rc != 0) {
                    if (rc != child.id.?) return error.UnexpectedChildExit;
                    closeOwned(child, io);
                    return std.Io.Threaded.statusToTerm(@bitCast(status));
                },
                .INTR => continue,
                .CHILD => return error.ProcessNotFound,
                else => |err| return std.posix.unexpectedErrno(err),
            }
        }
        if (until) |deadline_ns| if (requestNow(io) >= deadline_ns) return error.ProcessTreeCleanupTimedOut;
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    }
}

// Native job APIs are absent from pinned std's public spawn surface. Keep the
// ABI declarations here; containment is established while the child is suspended.
const WinJob = struct {
    const W = std.os.windows;
    extern "kernel32" fn CreateJobObjectW(attributes: ?*const W.SECURITY_ATTRIBUTES, name: ?[*:0]const u16) callconv(.winapi) ?W.HANDLE;
    extern "kernel32" fn AssignProcessToJobObject(job: W.HANDLE, process: W.HANDLE) callconv(.winapi) W.BOOL;
    extern "kernel32" fn TerminateJobObject(job: W.HANDLE, exit_code: u32) callconv(.winapi) W.BOOL;
    extern "kernel32" fn SetInformationJobObject(job: W.HANDLE, info_class: c_int, info: *anyopaque, size: u32) callconv(.winapi) W.BOOL;
    extern "kernel32" fn QueryInformationJobObject(job: W.HANDLE, info_class: c_int, info: *anyopaque, size: u32, returned: ?*u32) callconv(.winapi) W.BOOL;
    extern "kernel32" fn WaitForSingleObject(handle: W.HANDLE, milliseconds: u32) callconv(.winapi) u32;
    extern "kernel32" fn OpenProcess(access: u32, inherit: W.BOOL, pid: u32) callconv(.winapi) ?W.HANDLE;
    extern "kernel32" fn IsProcessInJob(process: W.HANDLE, job: W.HANDLE, result: *W.BOOL) callconv(.winapi) W.BOOL;

    const BasicLimit = extern struct {
        process_user_time: i64,
        job_user_time: i64,
        limit_flags: u32,
        minimum_working_set: usize,
        maximum_working_set: usize,
        active_process_limit: u32,
        affinity: usize,
        priority_class: u32,
        scheduling_class: u32,
    };
    const IoCounters = extern struct { read_ops: u64, write_ops: u64, other_ops: u64, read_bytes: u64, write_bytes: u64, other_bytes: u64 };
    const ExtendedLimit = extern struct {
        basic: BasicLimit,
        io: IoCounters,
        process_memory_limit: usize,
        job_memory_limit: usize,
        peak_process_memory: usize,
        peak_job_memory: usize,
    };
    const ProcessIds = extern struct {
        assigned: u32,
        returned: u32,
        pids: [1]usize,
    };

    fn lastError() anyerror {
        return codeError(W.GetLastError());
    }

    fn codeError(code: W.Win32Error) anyerror {
        return switch (code) {
            .ACCESS_DENIED => error.AccessDenied,
            .NOT_ENOUGH_MEMORY, .OUTOFMEMORY => error.OutOfMemory,
            else => |err| W.unexpectedError(err),
        };
    }
};

fn requestError(err: anyerror) RequestError {
    return switch (err) {
        error.Canceled => error.Aborted,
        else => err,
    };
}

fn stdMessage(_: ?*anyopaque) []const u8 {
    return if (is_windows) "spawn UNKNOWN" else "spawn EACCES";
}

/// Ends the process without touching its pipe handles (Windows: `NtTerminateProcess`; elsewhere `Child.kill`
/// does the whole job and the reader release follows it).
fn terminateNow(child: *std.process.Child) void {
    if (is_windows) {
        if (child.id) |handle| _ = std.os.windows.ntdll.NtTerminateProcess(handle, @fromBackingInt(@intCast(1)));
    }
}

/// What a streaming run reports to its owner while the child is still running.
pub const StreamControl = struct {
    data: ?*anyopaque = null,
    /// Called with ALL the stdout received so far (and again whenever more arrives); true stops and kills the child.
    on_data: *const fn (data: ?*anyopaque, stdout: []const u8) bool,
    /// Polled about every 50 ms while the child runs; true kills the child.
    cancel: ?*tools.CancelSrc = null,
};

pub const StreamEnd = enum { finished, stopped, canceled };

pub const StreamResult = struct { run: RunResult, end: StreamEnd };

/// Pi's `grep` reads rg's stdout as it arrives and kills rg at the match limit (`grep.js:114-119,154-173`); an
/// abort kills it too (`:182-185`). This runs the child the same way: stdout and stderr are read together, every
/// arrival is offered to `control.on_data`, the child is killed when that answers true or `control.cancel` fires,
/// and the exit status of a killed child is null.
pub fn runStreaming(alloc: Allocator, argv: []const []const u8, control: StreamControl) RunError!StreamResult {
    var child = std.process.spawn(iog.get(), .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .create_no_window = true,
    }) catch return error.SpawnFailed;
    var alive = true;
    var multi_live = false;
    var multi: std.Io.File.MultiReader = undefined;
    // One order on every path, deferred so errors take it too: end the process (its pipe ends close, so the pending
    // overlapped reads complete), release the reader (no read is pending on a live handle), then reap the child and
    // close its handles. Killing through `Child.kill` first closed the pipe handles under pending reads and hung
    // intermittently on x86_64 (review P2-2); cancelling reads while the child lives waits on a child that may
    // never write.
    defer {
        if (alive) terminateNow(&child);
        if (multi_live) multi.deinit();
        multi_live = false;
        if (alive) child.kill(iog.get());
    }

    var reader_buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
    multi.init(alloc, iog.get(), reader_buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    multi_live = true;
    const out_reader = multi.reader(0);
    const err_reader = multi.reader(1);

    var end: StreamEnd = .finished;
    while (true) {
        if (control.cancel) |src| if (src.isCanceled()) {
            end = .canceled;
            break;
        };
        if (multi.fill(64, .{ .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake } })) |_| {
            if (out_reader.buffered().len > max_stdout_bytes or err_reader.buffered().len > max_stderr_bytes) return error.OutputTooLarge;
            if (control.on_data(control.data, out_reader.buffered())) {
                end = .stopped;
                break;
            }
        } else |err| switch (err) {
            error.EndOfStream => break,
            error.Timeout => continue,
            else => return error.SpawnFailed,
        }
    }
    const stdout = try alloc.dupe(u8, out_reader.buffered());
    errdefer alloc.free(stdout);
    const stderr = try alloc.dupe(u8, err_reader.buffered());
    errdefer alloc.free(stderr);
    var code: ?i32 = null;
    if (end == .finished) {
        multi.checkAnyError() catch return error.SpawnFailed;
        const term = child.wait(iog.get()) catch return error.SpawnFailed;
        alive = false;
        code = switch (term) {
            .exited => |c| c,
            else => null,
        };
    }
    return .{ .run = .{ .stdout = stdout, .stderr = stderr, .code = code }, .end = end };
}

/// Runs the child with stdin closed, stdout and stderr captured, no console window.
pub const std_runner: Runner = .{ .run_fn = stdRun, .request_fn = stdRequest, .spawn_message_fn = stdMessage, .stream_fn = stdStream };

fn stdStream(_: ?*anyopaque, alloc: Allocator, argv: []const []const u8, control: StreamControl) RunError!StreamResult {
    return runStreaming(alloc, argv, control);
}
