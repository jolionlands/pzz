//! Windows plumbing for the agent-child RPC.
//!
//! POSIX hands the RPC channel to the child as a numbered file descriptor
//! (fd 3) after clearing the child end's close-on-exec flag. Windows has no
//! descriptor numbers for pipes, so the channel is a Win32 pipe pair:
//!
//!   * `CreatePipe` makes the pair. The child end stays inheritable; the
//!     parent end is made non-inheritable with
//!     `SetHandleInformation(read, HANDLE_FLAG_INHERIT, 0)` so it never
//!     leaks into the child.
//!   * The child end's *handle value* travels to the child as the last argv
//!     element. Windows hands an inherited handle to the child under the
//!     same value, so the child parses the same number back and writes to
//!     the same pipe (src/test/agent_child_harness.zig reads argv[4]).
//!   * The child tree is bound to a Job Object with
//!     `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`, so a subagent that outlives its
//!     run dies with the parent instead of leaking.
//!
//! The Win32 calls below are declared locally: Zig 0.17's std.os.windows no
//! longer declares them (same pattern as src/core/win_poll.zig).
const builtin = @import("builtin");
const std = @import("std");
const win = std.os.windows;

pub const is_windows = builtin.os.tag == .windows;

// ── Win32 externs (0.17 std.os.windows dropped these) ────────────────

const ext = struct {
    pub extern "kernel32" fn CreatePipe(
        hReadPipe: ?*win.HANDLE,
        hWritePipe: ?*win.HANDLE,
        lpPipeAttributes: ?*const win.SECURITY_ATTRIBUTES,
        nSize: win.DWORD,
    ) c_int;
    pub extern "kernel32" fn SetHandleInformation(
        hObject: win.HANDLE,
        dwMask: win.DWORD,
        dwFlags: win.DWORD,
    ) c_int;
    pub extern "kernel32" fn GetHandleInformation(
        hObject: win.HANDLE,
        lpdwFlags: *win.DWORD,
    ) c_int;
    pub extern "kernel32" fn PeekNamedPipe(
        hNamedPipe: win.HANDLE,
        lpBuffer: ?*anyopaque,
        nBufferSize: win.DWORD,
        lpBytesRead: ?*win.DWORD,
        lpTotalBytesAvail: ?*win.DWORD,
        lpBytesLeftThisMessage: ?*win.DWORD,
    ) c_int;
    pub extern "kernel32" fn CreateJobObjectW(
        lpJobAttributes: ?*const win.SECURITY_ATTRIBUTES,
        lpName: ?[*:0]const u16,
    ) ?win.HANDLE;
    pub extern "kernel32" fn SetInformationJobObject(
        hJob: win.HANDLE,
        JobObjectInformationClass: win.DWORD,
        lpJobObjectInformation: *anyopaque,
        cbJobObjectInformationLength: win.DWORD,
    ) c_int;
    pub extern "kernel32" fn AssignProcessToJobObject(hJob: win.HANDLE, hProcess: win.HANDLE) c_int;
    pub extern "kernel32" fn TerminateJobObject(hJob: win.HANDLE, uExitCode: win.UINT) c_int;
    pub extern "kernel32" fn GetProcessId(hProcess: win.HANDLE) win.DWORD;
    pub extern "kernel32" fn TerminateProcess(hProcess: win.HANDLE, uExitCode: win.UINT) c_int;
    pub extern "kernel32" fn WaitForSingleObject(hHandle: win.HANDLE, dwMilliseconds: win.DWORD) callconv(.winapi) win.DWORD;
    pub extern "kernel32" fn OpenProcess(dwDesiredAccess: win.DWORD, bInheritHandle: c_int, dwProcessId: win.DWORD) ?win.HANDLE;
};

/// HANDLE_FLAG_INHERIT (winbase.h).
pub const HANDLE_FLAG_INHERIT: win.DWORD = 0x0000_0001;

/// JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE (winnt.h).
pub const JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE: win.DWORD = 0x0000_2000;

/// JobObjectExtendedLimitInformation (JOBOBJECTINFOCLASS).
pub const JobObjectExtendedLimitInformation: win.DWORD = 9;

/// SYNCHRONIZE (winnt.h): the right needed to wait on a process handle.
const SYNCHRONIZE: win.DWORD = 0x0010_0000;

/// WAIT_OBJECT_0 (winbase.h): the waited object is signaled.
const WAIT_OBJECT_0: win.DWORD = 0x0000_0000;

const JOBOBJECT_BASIC_LIMIT_INFORMATION = extern struct {
    PerProcessUserTimeLimit: i64,
    PerJobUserTimeLimit: i64,
    LimitFlags: win.DWORD,
    MinimumWorkingSetSize: usize,
    MaximumWorkingSetSize: usize,
    ActiveProcessLimit: win.DWORD,
    Affinity: usize,
    PriorityClass: win.DWORD,
    SchedulingClass: win.DWORD,
};

const IO_COUNTERS = extern struct {
    ReadOperationCount: u64,
    WriteOperationCount: u64,
    OtherOperationCount: u64,
    ReadTransferCount: u64,
    WriteTransferCount: u64,
    OtherTransferCount: u64,
};

const JOBOBJECT_EXTENDED_LIMIT_INFORMATION = extern struct {
    BasicLimitInformation: JOBOBJECT_BASIC_LIMIT_INFORMATION,
    IoInfo: IO_COUNTERS,
    ProcessMemoryLimit: usize,
    JobMemoryLimit: usize,
    PeakProcessMemoryUsed: usize,
    PeakJobMemoryUsed: usize,
};

// ── test seams ────────────────────────────────────────────────────────

/// Test-only: make the Job Object assignment fail, so the fail-closed path
/// (a setup failure must not leave a half-started child) is reachable.
pub var test_fail_job_assign: bool = false;

/// Test-only: make the pipe creation fail, so the fail-closed path before
/// the child starts is reachable.
pub var test_fail_pipe_create: bool = false;

/// Test-only: the pid of the child the fail-closed path tore down, so a
/// test can prove the child is gone and not orphaned.
pub var test_torn_down_pid: ?u32 = null;

// ── the pipe pair ─────────────────────────────────────────────────────

/// The RPC pipe pair: `read` is the parent's end, `write` the child's end.
pub const Pipe = struct {

    read: ?win.HANDLE = null,

    write: ?win.HANDLE = null,

    /// Create the pair. The child end is inheritable; the parent end is
    /// made non-inheritable so it never leaks into the child.
    pub fn create() !Pipe {

        if (is_windows) {

            if (test_fail_pipe_create) return error.AgentRpcPipeFailed;

            var sa = win.SECURITY_ATTRIBUTES{
                .nLength = @sizeOf(win.SECURITY_ATTRIBUTES),
                .lpSecurityDescriptor = null,
                .bInheritHandle = .TRUE,
            };

            var read_h: win.HANDLE = undefined;

            var write_h: win.HANDLE = undefined;

            if (ext.CreatePipe(&read_h, &write_h, &sa, 0) == 0) return error.AgentRpcPipeFailed;

            errdefer win.CloseHandle(read_h);

            errdefer win.CloseHandle(write_h);

            // The parent end must not be inherited by the child.

            if (ext.SetHandleInformation(read_h, HANDLE_FLAG_INHERIT, 0) == 0) return error.AgentRpcPipeFailed;

            return .{ .read = read_h, .write = write_h };
        }

        return error.AgentRpcPipeFailed;
    }

    pub fn closeRead(self: *Pipe) void {

        if (self.read) |h| {

            win.CloseHandle(h);

            self.read = null;
        }
    }

    pub fn closeWrite(self: *Pipe) void {

        if (self.write) |h| {

            win.CloseHandle(h);

            self.write = null;
        }
    }

    pub fn close(self: *Pipe) void {

        self.closeRead();

        self.closeWrite();
    }
};

// ── the job object ────────────────────────────────────────────────────

/// The Job Object that owns the child process tree.
pub const Job = struct {

    handle: ?win.HANDLE = null,

    /// Create the job with JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE: closing the
    /// job handle kills every process still in the job.
    pub fn create() !Job {

        if (is_windows) {

            const h = ext.CreateJobObjectW(null, null) orelse return error.AgentJobObjectFailed;

            errdefer win.CloseHandle(h);

            var info: JOBOBJECT_EXTENDED_LIMIT_INFORMATION = std.mem.zeroes(JOBOBJECT_EXTENDED_LIMIT_INFORMATION);

            info.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;

            if (ext.SetInformationJobObject(h, JobObjectExtendedLimitInformation, @ptrCast(&info), @sizeOf(JOBOBJECT_EXTENDED_LIMIT_INFORMATION)) == 0) {
                return error.AgentJobObjectFailed;
            }

            return .{ .handle = h };
        }

        return error.AgentJobObjectFailed;
    }

    /// Bind a process to the job. A failure here is fatal for the spawn: a
    /// child that cannot be bound would outlive its run.
    pub fn assign(self: *Job, process: win.HANDLE) !void {

        if (is_windows) {

            if (test_fail_job_assign) return error.AgentJobAssignFailed;

            const h = self.handle orelse return error.AgentJobObjectFailed;

            if (ext.AssignProcessToJobObject(h, process) == 0) return error.AgentJobAssignFailed;

            return;
        }

        return error.AgentJobObjectFailed;
    }

    /// Kill every process in the job.
    pub fn terminate(self: *Job) void {

        if (self.handle) |h| {

            _ = ext.TerminateJobObject(h, 1);
        }
    }

    /// Release the job handle. With JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE this
    /// also tears the child tree down.
    pub fn close(self: *Job) void {

        if (self.handle) |h| {

            win.CloseHandle(h);

            self.handle = null;
        }
    }
};

// ── small helpers ─────────────────────────────────────────────────────

/// True when the handle carries the inherit flag, i.e. CreateProcess with
/// bInheritHandles hands it to a child.
pub fn isInheritable(handle: win.HANDLE) bool {

    if (is_windows) {

        var flags: win.DWORD = 0;

        if (ext.GetHandleInformation(handle, &flags) == 0) return false;

        return (flags & HANDLE_FLAG_INHERIT) != 0;
    }

    return false;
}

/// Bytes waiting in a pipe, or null when the pipe is closed or broken.
///
/// A Windows pipe read blocks until the child writes, so the drain peeks
/// first and only reads what is already buffered.
pub fn peekAvailable(handle: win.HANDLE) ?usize {

    if (is_windows) {

        var avail: win.DWORD = 0;

        if (ext.PeekNamedPipe(handle, null, 0, null, &avail, null) == 0) return null;

        return avail;
    }

    return null;
}

/// Kill a process directly.
///
/// Used when the child is not (yet) bound to a job object, so the job
/// cannot tear it down.
pub fn terminateProcess(handle: win.HANDLE) void {

    if (is_windows) {

        _ = ext.TerminateProcess(handle, 1);
    }
}

/// The pid behind a process handle.
pub fn processId(handle: win.HANDLE) u32 {

    if (is_windows) return ext.GetProcessId(handle);

    return 0;
}

/// True when a process with this pid is still running.
///
/// A terminated process keeps its pid reserved for a while (the console
/// host and other handles still reference it), so the pid alone cannot
/// answer the question: a process handle is signaled once the process has
/// exited, and that is what this asks.
pub fn processAlive(pid: u32) bool {

    if (is_windows) {

        const h = ext.OpenProcess(SYNCHRONIZE, 0, pid) orelse return false;

        defer win.CloseHandle(h);

        // WAIT_OBJECT_0: the process has exited. WAIT_TIMEOUT: still running.

        return ext.WaitForSingleObject(h, 0) != WAIT_OBJECT_0;
    }

    return false;
}
