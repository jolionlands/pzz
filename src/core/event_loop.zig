//! Platform-native event loop: kqueue (macOS/BSD), epoll (Linux), or a
//! WSAPoll-only loop (Windows) per PORTING-WINDOWS.md "Windows event-loop
//! design":
//!   * WSAPoll is the single blocking wait primitive in the main loop — no
//!     WaitForMultipleObjects mixing. Waitable handles (child process exits)
//!     are waited on by a dedicated reaper *thread* that reports into the
//!     loop through the wake socketpair.
//!   * The wake pipe is a self-connected loopback UDP socketpair
//!     (wake_pair.zig, advisor-reviewed design; byte-identical semantics to
//!     the POSIX pipe2 pair on non-windows targets).
//!   * Timers are a min-heap of QPC deadlines folded into the WSAPoll timeout
//!     parameter (no waitable-timer handles).
//!   * Non-socket handles (child pipes are overlapped named pipes, console
//!     stdin is a record device) cannot be WSAPoll'd. register() classifies
//!     each fd: real sockets are polled directly; anything else gets a
//!     reader thread that drains the handle into a thread-safe queue and
//!     signals the wake socketpair. The loop then reports the ORIGINAL fd as
//!     readable and callers drain bytes via bridgeRead() (pipes) or records
//!     via bridgeTakeConsoleRecords() (console input; the VT translation of
//!     KEY_EVENT / WINDOW_BUFFER_SIZE_EVENT records lives in term.zig).
//!     See PORTING-NOTES-eventloop.md for the exact call sites that must use
//!     these on Windows.
//!
//! The public API (EventLoop.init/deinit, addTimer, cancelTimer,
//! addTimerWithHandler, dispatch, watchSigchld, register, registerHandler,
//! unregister, wait, wake, Interest, Event, max_events, TimerId, Handler,
//! TimerHandler) is unchanged from the POSIX original, so every caller
//! compiles unchanged. watchChild() and the bridge*() readers are additive.
const std = @import("std");
const iog = @import("iog");
const posix = std.posix;
/// Shared WSAPoll shim (windows) and the PollError set it maps WinSock errors to.
const win_poll = @import("win_poll.zig");
/// Re-exported for harnesses/callers that need the raw wake channel
/// (wake_pair.make/signal/drain/close/asSocket/asFd) alongside the loop.
pub const wake_pair = @import("wake_pair.zig");

const native_os = @import("builtin").os.tag;
const is_kqueue = native_os.isDarwin() or native_os == .freebsd or native_os == .netbsd or native_os == .openbsd;
const is_epoll = native_os == .linux;
const is_windows = native_os == .windows;

comptime {
    if (!is_kqueue and !is_epoll and !is_windows) @compileError("unsupported OS: need kqueue, epoll, or WSAPoll (windows)");
}

const win = std.os.windows;

/// fd_t sentinel. On windows fd_t is a HANDLE (pointer), so -1 is not
/// representable; use the real INVALID_HANDLE_VALUE there.
const INVALID_FD: posix.fd_t = if (is_windows) win.INVALID_HANDLE_VALUE else -1;

pub const Interest = enum { read, write };

pub const Event = struct {
    fd: posix.fd_t,
    readable: bool,
    writable: bool,
    timer_id: ?TimerId = null, // set when this event is a timer firing
};

/// Max events returned per wait call.
pub const max_events = 64;

pub const TimerId = u32;
const max_timers = 32;
const timer_id_base: usize = 0x7fff_0000; // distinguish timer idents from fds in kqueue

/// Callback for fd readiness events.
pub const Handler = struct {
    vt: *const Vt,

    pub const Vt = struct {
        on_ready: *const fn (self: *Handler, fd: posix.fd_t, readable: bool, writable: bool) void,
    };

    fn call(self: *Handler, fd: posix.fd_t, readable: bool, writable: bool) void {
        self.vt.on_ready(self, fd, readable, writable);
    }

    pub fn Bind(comptime T: type, comptime on_ready_fn: fn (*T, posix.fd_t, bool, bool) void) type {
        return struct {
            pub const vt = Vt{
                .on_ready = onReadyFn,
            };
            fn onReadyFn(h: *Handler, fd: posix.fd_t, readable: bool, writable: bool) void {
                const self: *T = @fieldParentPtr("handler", h);
                on_ready_fn(self, fd, readable, writable);
            }
        };
    }
};

/// Callback for timer events.
pub const TimerHandler = struct {
    vt: *const Vt,

    pub const Vt = struct {
        on_timer: *const fn (self: *TimerHandler, id: TimerId) void,
    };

    fn call(self: *TimerHandler, id: TimerId) void {
        self.vt.on_timer(self, id);
    }

    pub fn Bind(comptime T: type, comptime on_timer_fn: fn (*T, TimerId) void) type {
        return struct {
            pub const vt = Vt{
                .on_timer = onTimerFn,
            };
            fn onTimerFn(th: *TimerHandler, id: TimerId) void {
                const self: *T = @fieldParentPtr("timer_handler", th);
                on_timer_fn(self, id);
            }
        };
    }
};

const max_handlers = 64;

const FdEntry = struct {
    fd: posix.fd_t,
    handler: *Handler,
};

// ── Windows-only machinery (lazily analyzed; not compiled on posix) ────

/// Console INPUT_RECORD (wincon layout: WORD type + 2 pad + 16-byte union).
/// Exposed for term.zig (phase 3) to translate KEY_EVENT /
/// WINDOW_BUFFER_SIZE_EVENT records out of bridgeTakeConsoleRecords().
pub const KeyEventRecord = extern struct {
    key_down: i32, // BOOL
    repeat_count: u16,
    virtual_key_code: u16,
    virtual_scan_code: u16,
    unicode_char: u16,
    control_key_state: u32,
};

pub const ConsoleInputRecord = extern struct {
    event_type: u16,
    _pad: u16 = 0,
    event: extern union {
        key: KeyEventRecord,
        raw: [16]u8,
    },
};

pub const console_event_key: u16 = 0x0001;
pub const console_event_mouse: u16 = 0x0002;
pub const console_event_buffer_resize: u16 = 0x0004;
pub const console_event_menu: u16 = 0x0008;
pub const console_event_focus: u16 = 0x0010;

// win32 externs not present in std.os.windows (referenced only on windows).
extern "kernel32" fn CreateEventExW(lpEventAttributes: ?*anyopaque, lpName: ?[*:0]const u16, dwFlags: win.DWORD, dwDesiredAccess: win.DWORD) callconv(.winapi) ?win.HANDLE;
const SYNCHRONIZE: win.DWORD = 0x00100000;
const EVENT_MODIFY_STATE: win.DWORD = 0x0002;
extern "kernel32" fn SetEvent(hEvent: win.HANDLE) callconv(.winapi) win.BOOL;
extern "kernel32" fn CancelSynchronousIo(hThread: win.HANDLE) callconv(.winapi) win.BOOL;
extern "kernel32" fn GetCurrentThread() callconv(.winapi) win.HANDLE;
extern "kernel32" fn GetNumberOfConsoleInputEvents(hConsoleInput: win.HANDLE, lpcNumberOfEvents: *win.DWORD) callconv(.winapi) c_int;
extern "kernel32" fn ReadConsoleInputW(hConsoleInput: win.HANDLE, lpBuffer: [*]ConsoleInputRecord, nLength: win.DWORD, lpNumberOfEventsRead: *win.DWORD) callconv(.winapi) c_int;
extern "kernel32" fn ReadFile(hFile: win.HANDLE, lpBuffer: [*]u8, nNumberOfBytesToRead: win.DWORD, lpNumberOfBytesRead: ?*win.DWORD, lpOverlapped: ?*OVERLAPPED) callconv(.winapi) c_int;
extern "kernel32" fn GetOverlappedResult(hFile: win.HANDLE, lpOverlapped: *OVERLAPPED, lpNumberOfBytesTransferred: *win.DWORD, bWait: c_int) callconv(.winapi) c_int;
extern "kernel32" fn GetConsoleMode(hConsoleInput: win.HANDLE, lpMode: *win.DWORD) callconv(.winapi) c_int;
extern "kernel32" fn QueryPerformanceCounter(lpPerformanceCount: *win.LARGE_INTEGER) callconv(.winapi) win.BOOL;
extern "kernel32" fn CancelIoEx(hFile: win.HANDLE, lpOverlapped: ?*OVERLAPPED) callconv(.winapi) win.BOOL;
// 0.17 std.os.windows dropped OVERLAPPED; keep the win32 ABI layout locally.
const OVERLAPPED = extern struct {
    Internal: usize = 0,
    InternalHigh: usize = 0,
    Offset: u32 = 0,
    OffsetHigh: u32 = 0,
    hEvent: ?win.HANDLE = null,
};
extern "kernel32" fn QueryPerformanceFrequency(lpFrequency: *win.LARGE_INTEGER) callconv(.winapi) win.BOOL;
extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
extern "kernel32" fn WaitForSingleObject(hHandle: win.HANDLE, dwMilliseconds: win.DWORD) callconv(.winapi) win.DWORD;
extern "kernel32" fn WaitForMultipleObjectsEx(nCount: win.DWORD, lpHandles: [*]const win.HANDLE, bWaitAll: c_int, dwMilliseconds: win.DWORD, bAlertable: c_int) callconv(.winapi) win.DWORD;
const WAIT_OBJECT_0: win.DWORD = 0;
const WAIT_TIMEOUT: win.DWORD = 0x00000102;
const INFINITE: win.DWORD = 0xFFFFFFFF;

fn winQpcNow() u64 {
    var li: win.LARGE_INTEGER = undefined;
    _ = QueryPerformanceCounter(&li);
    return @intCast(li);
}
fn winQpcFreq() u64 {
    var li: win.LARGE_INTEGER = undefined;
    _ = QueryPerformanceFrequency(&li);
    return @intCast(li);
}

/// Upper bound on bytes queued per pipe bridge; the reader thread blocks on
/// a condition variable when full (same backpressure as a full pipe).
const bridge_buf_max: usize = 1 << 20;
/// Upper bound on queued console INPUT_RECORDs per console bridge.
const console_records_max: usize = 256;
// A quiet inherited writer must not turn teardown into an unbounded join.
// This is a stop watchdog, NOT Pi's post-exit idle-drain grace.
const bridge_stop_timeout_ms: u64 = 2000;
const bridge_stop_slice_ms: win.DWORD = 10;

// Reserve before allocation, including while active: otherwise many concurrent
// loops could all abandon their readers after a quarantine-only limit check.
// Unsafe-to-free storage keeps its reservation until process exit. Repeated
// failures can exhaust admission, but cannot grow reader state without bound.
const bridge_process_max = 64;
var bridge_process_used: std.atomic.Value(usize) = .init(0);

const BridgeKind = enum { pipe_bytes, console_records };

/// Why a bridge failed, when the reader knows more than "a read failed" (EventLoop.bridgeFailure names it).
const BridgeFailCause = enum(u8) { none, read_wait, completion, cancel_io };

/// Reader-thread bridge for a non-socket handle. The thread drains blocking
/// reads (overlapped for zig Child pipes, sync fallback, console records for
/// consoles) into a queue and pokes the loop's wake socketpair; the loop
/// emits readable events for `fd` and callers drain via bridgeRead() /
/// bridgeTakeConsoleRecords().
const Bridge = struct {
    fd: posix.fd_t,
    kind: BridgeKind,
    alloc: std.mem.Allocator,
    wake_w: posix.fd_t,
    wake_mu: std.Io.Mutex = .init,
    budget_held: bool = false,
    mu: std.Io.Mutex = .init,
    space_available: std.Io.Condition = .init,
    bytes: std.ArrayList(u8) = .empty,
    records: std.ArrayList(ConsoleInputRecord) = .empty,
    eof: std.atomic.Value(bool) = .init(false),
    failed: std.atomic.Value(bool) = .init(false),
    stop: std.atomic.Value(bool) = .init(false),
    pending_read: std.atomic.Value(bool) = .init(false),
    /// Loop thread only: the EOF/failure readiness was emitted once (see takeReadable).
    terminal_reported: bool = false,
    // Overlapped-read state (pipe bridges). hEvent = null: the handle itself
    // is signaled on completion (same pattern as std.Io.Poller).
    sync_mode: bool = false,
    ov: OVERLAPPED = std.mem.zeroes(OVERLAPPED),
    thread: ?std.Thread = null,
    /// The bytes of the one read in flight. They live here, not on the reader thread's stack: a reader that
    /// cannot prove its read finished (settleRead) must be free to leave while the kernel may still write into
    /// this buffer and into `ov`, and the bridge is then kept alive for good (unsettled) instead of freed.
    read_buf: [8192]u8 = undefined,
    /// The reader left with a read whose completion it could not prove. Never freed after that.
    unsettled: std.atomic.Value(bool) = .init(false),
    /// Why the reader failed, for EventLoop.bridgeFailure (a BridgeFailCause; none for a plain read failure).
    cause: std.atomic.Value(u8) = .init(@intFromEnum(BridgeFailCause.none)),

    /// Pre-poll check: queued data, or a terminal state not yet reported.
    fn hasPending(b: *Bridge) bool {
        b.mu.lockUncancelable(iog.get());
        defer b.mu.unlock(iog.get());
        if (b.bytes.items.len > 0 or b.records.items.len > 0) return true;
        return !b.terminal_reported and (b.eof.load(.acquire) or b.failed.load(.acquire));
    }

    /// Readiness for waitWindows. Queued bytes or records stay level-triggered
    /// until the consumer drains them. EOF or failure with nothing queued is
    /// reported once and then auto-cleared, so a consumer that never
    /// unregisters cannot keep the loop spinning. The state stays readable:
    /// bridgeRead() returns 0 / BridgeFailed and bridgeConsoleFailed() is true.
    fn takeReadable(b: *Bridge) bool {
        b.mu.lockUncancelable(iog.get());
        defer b.mu.unlock(iog.get());
        if (b.bytes.items.len > 0 or b.records.items.len > 0) return true;
        if (b.terminal_reported or !(b.eof.load(.acquire) or b.failed.load(.acquire))) return false;
        b.terminal_reported = true;
        return true;
    }

    fn signalWake(b: *Bridge) void {
        b.signalWakeWith(wake_pair);
    }

    fn signalWakeWith(b: *Bridge, io: anytype) void {
        b.wake_mu.lockUncancelable(iog.get());
        defer b.wake_mu.unlock(iog.get());
        if (b.wake_w != INVALID_FD) io.signal(b.wake_w);
    }

    fn create(fd: posix.fd_t, kind: BridgeKind, wake_w: posix.fd_t) !*Bridge {
        var used = bridge_process_used.load(.acquire);
        while (true) {
            if (used >= bridge_process_max) return error.BridgeCapacityExhausted;
            used = bridge_process_used.cmpxchgWeak(used, used + 1, .acq_rel, .acquire) orelse break;
        }
        errdefer _ = bridge_process_used.fetchSub(1, .acq_rel);
        const alloc = std.heap.c_allocator;
        const b = try alloc.create(Bridge);
        b.* = .{ .fd = fd, .kind = kind, .alloc = alloc, .wake_w = wake_w, .budget_held = true };
        return b;
    }

    fn destroy(b: *Bridge) void {
        b.deinitQueue();
        const budget_held = b.budget_held;
        const alloc = b.alloc;
        alloc.destroy(b);
        if (budget_held) _ = bridge_process_used.fetchSub(1, .acq_rel);
    }

    /// A bridge that outlives its loop (deinitWindows leaves it behind) must not signal a wake socket the
    /// loop has closed, whose handle value another socket may by then hold.
    fn detachWake(b: *Bridge) void {
        // Invalidation alone cannot revoke a sender's earlier socket snapshot.
        // Return only after any sender has finished using the original socket.
        b.wake_mu.lockUncancelable(iog.get());
        defer b.wake_mu.unlock(iog.get());
        b.wake_w = INVALID_FD;
    }

    fn finish(b: *Bridge, is_eof: bool) void {
        if (is_eof) b.eof.store(true, .release) else b.failed.store(true, .release);
        b.signalWake();
    }

    fn deinitQueue(b: *Bridge) void {
        b.bytes.deinit(b.alloc);
        b.records.deinit(b.alloc);
    }

    fn threadMain(b: *Bridge) void {
        switch (b.kind) {
            .pipe_bytes => b.pipeReader(),
            .console_records => b.consoleReader(),
        }
    }

    /// Blocking read of one chunk. Returns null when the reader should exit
    /// (stop flag, cancellation, or hard failure — failure also sets the
    /// failed flag), 0 on EOF, else the byte count.
    fn readChunkSync(b: *Bridge, buf: []u8) ?usize {
        if (b.stop.load(.acquire)) return null;
        b.pending_read.store(true, .release);
        defer b.pending_read.store(false, .release);
        // Cancellation may precede this publication. Recheck, and let the
        // stopper retry CancelSynchronousIo across the remaining issue race.
        if (b.stop.load(.acquire)) return null;
        var bytes: win.DWORD = 0;
        if (ReadFile(b.fd, @ptrCast(buf.ptr), @intCast(buf.len), &bytes, null) == 0) {
            switch (win.GetLastError()) {
                .BROKEN_PIPE, .HANDLE_EOF => return 0,
                .OPERATION_ABORTED => {
                    if (!b.stop.load(.acquire)) b.finish(false);
                    return null;
                },
                else => {
                    b.finish(false);
                    return null;
                },
            }
        }
        return bytes;
    }

    const ReadPoll = union(enum) { pending, bytes: usize, eof, aborted };

    /// IO_INCOMPLETE and a successful/missed cancellation are not completion.
    /// Only a terminal GetOverlappedResult permits the issuing frame to leave
    /// and release its stack buffer / reuse ov. The small IO adapter also lets
    /// regressions deterministically exercise delayed cancellation completion.
    fn awaitOverlapped(b: *Bridge, io: anytype) !?usize {
        while (true) {
            if (b.stop.load(.acquire)) try io.cancelOverlapped(b.fd, &b.ov);
            switch (try io.pollRead(b.fd, &b.ov)) {
                .pending => try io.waitRead(b.fd, bridge_stop_slice_ms),
                .bytes => |n| return n,
                .eof => return 0,
                .aborted => {
                    if (!b.stop.load(.acquire)) b.finish(false);
                    return null;
                },
            }
        }
    }

    /// Overlapped read for FILE_FLAG_OVERLAPPED handles (zig Child pipes),
    /// with sync fallback. hEvent = null: the handle signals completion.
    fn readChunkOverlapped(b: *Bridge, buf: []u8) ?usize {
        if (b.stop.load(.acquire)) return null;
        b.ov = std.mem.zeroes(OVERLAPPED);
        b.pending_read.store(true, .release);
        // A read that settled lets the frame leave; one that could not be proven finished keeps pending_read set.
        defer if (!b.unsettled.load(.acquire)) b.pending_read.store(false, .release);
        if (b.stop.load(.acquire)) return null;
        if (ReadFile(b.fd, @ptrCast(buf.ptr), @intCast(buf.len), null, &b.ov) == 0) {
            switch (win.GetLastError()) {
                .IO_PENDING => {},
                .BROKEN_PIPE, .HANDLE_EOF => return 0,
                .INVALID_PARAMETER, .ACCESS_DENIED => {
                    b.sync_mode = true;
                    return b.readChunkSync(buf);
                },
                .OPERATION_ABORTED => {
                    if (!b.stop.load(.acquire)) b.finish(false);
                    return null;
                },
                else => {
                    b.finish(false);
                    return null;
                },
            }
        } else {
            // ReadFile succeeded: completion is already terminal.
            return b.ov.InternalHigh;
        }
        return b.settleRead(WinBridgeIo{});
    }

    /// The overlapped read is in flight: wait for its terminal completion. A failure of the wait, of the
    /// cancellation or of the completion query cannot prove that the kernel is done with `read_buf` and `ov`.
    /// The reader then still leaves (a panic would take the whole process down), but it records the named
    /// cause for the consumer (EventLoop.bridgeFailure) and marks the bridge unsettled, so that whoever stops it keeps the
    /// bridge alive instead of freeing storage the kernel may still write.
    fn settleRead(b: *Bridge, io: anytype) ?usize {
        return b.awaitOverlapped(io) catch |err| {
            const cause: BridgeFailCause = switch (@as(anyerror, err)) {
                error.BridgeReadWaitFailed => .read_wait,
                error.BridgeCompletionFailed => .completion,
                error.BridgeCancelIoFailed => .cancel_io,
                else => .none,
            };
            b.cause.store(@intFromEnum(cause), .release);
            b.unsettled.store(true, .release);
            b.finish(false);
            return null;
        };
    }

    fn pipeReader(b: *Bridge) void {
        while (!b.stop.load(.acquire)) {
            const got: ?usize = if (b.sync_mode) b.readChunkSync(&b.read_buf) else b.readChunkOverlapped(&b.read_buf);
            const n = got orelse return; // failed or stopped; stop is not EOF/failure
            if (n == 0) {
                b.finish(true); // EOF: write end closed
                return;
            }
            if (!b.enqueueBytes(b.read_buf[0..n])) return;
        }
    }

    fn consoleReader(b: *Bridge) void {
        // ReadConsoleInputW blocks, so poll availability in 10ms slices to
        // keep the stop flag responsive without cancelling console IO.
        var recs: [16]ConsoleInputRecord = undefined;
        while (!b.stop.load(.acquire)) {
            var avail: win.DWORD = 0;
            if (GetNumberOfConsoleInputEvents(b.fd, &avail) == 0) {
                b.finish(false);
                return;
            }
            if (avail == 0) {
                iog.get().sleep(.{ .nanoseconds = 10 * std.time.ns_per_ms }, .awake) catch {
                    // A failed sleep would make this poll spin; end the reader instead.
                    b.finish(false);
                    return;
                };
                continue;
            }
            var got: win.DWORD = 0;
            if (ReadConsoleInputW(b.fd, &recs, recs.len, &got) == 0) {
                b.finish(false);
                return;
            }
            if (got == 0) continue;
            if (!b.enqueueRecords(recs[0..got])) return;
        }
    }

    fn enqueueBytes(b: *Bridge, chunk: []const u8) bool {
        b.mu.lock(iog.get()) catch {
            b.finish(false);
            return false;
        };
        while (b.bytes.items.len + chunk.len > bridge_buf_max and !b.stop.load(.acquire))
            b.space_available.waitTimeout(iog.get(), &b.mu, .{ .duration = .{ .raw = .{ .nanoseconds = 50 * std.time.ns_per_ms }, .clock = .awake } }) catch |err| switch (err) {
                // Timeout is the normal 50 ms slice. Anything else (Canceled) ends the bridge
                // instead of retrying the wait in a tight loop.
                error.Timeout => {},
                else => {
                    b.mu.unlock(iog.get());
                    b.finish(false);
                    return false;
                },
            };
        if (b.stop.load(.acquire)) {
            b.mu.unlock(iog.get());
            return false;
        }
        b.bytes.appendSlice(b.alloc, chunk) catch {
            b.mu.unlock(iog.get());
            b.finish(false);
            return false;
        };
        b.mu.unlock(iog.get());
        b.signalWake();
        return true;
    }

    fn enqueueRecords(b: *Bridge, recs: []const ConsoleInputRecord) bool {
        b.mu.lock(iog.get()) catch {
            b.finish(false);
            return false;
        };
        while (b.records.items.len + recs.len > console_records_max and !b.stop.load(.acquire))
            b.space_available.waitTimeout(iog.get(), &b.mu, .{ .duration = .{ .raw = .{ .nanoseconds = 50 * std.time.ns_per_ms }, .clock = .awake } }) catch |err| switch (err) {
                // Same contract as enqueueBytes: Timeout retries, anything else ends the bridge.
                error.Timeout => {},
                else => {
                    b.mu.unlock(iog.get());
                    b.finish(false);
                    return false;
                },
            };
        if (b.stop.load(.acquire)) {
            b.mu.unlock(iog.get());
            return false;
        }
        b.records.appendSlice(b.alloc, recs) catch {
            b.mu.unlock(iog.get());
            b.finish(false);
            return false;
        };
        b.mu.unlock(iog.get());
        b.signalWake();
        return true;
    }

    fn checkCancelError(err: @TypeOf(win.GetLastError()), comptime failure: anyerror) !void {
        // It may have completed, or may not have been issued YET. Neither
        // NOT_FOUND nor Cancel* success is permission to free reader state.
        if (err != .NOT_FOUND) return failure;
    }

    fn awaitReader(b: *Bridge, thread_handle: win.HANDLE, io: anytype) !void {
        const start = io.nowMs();
        while (!try io.threadDone(thread_handle, 0)) {
            if (io.nowMs() -| start >= bridge_stop_timeout_ms) return error.BridgeStopTimedOut;
            // Do not inspect sync_mode here: it belongs to the reader thread.
            // A sync ReadFile may also be entered through the overlapped
            // fallback, so retry BOTH targeted cancellations until thread exit.
            if (b.kind == .pipe_bytes and b.pending_read.load(.acquire))
                try io.cancelOverlapped(b.fd, &b.ov);
            try io.cancelSync(thread_handle);
            if (try io.threadDone(thread_handle, bridge_stop_slice_ms)) return;
        }
    }

    fn stopBridge(b: *Bridge) !void {
        return b.stopBridgeWith(WinBridgeIo{});
    }

    fn stopBridgeWith(b: *Bridge, io: anytype) !void {
        b.stop.store(true, .release);
        if (b.thread) |t| {
            try b.awaitReader(t.getHandle(), io);
            // join cannot block on IO: the OS thread is already signaled.
            // On any error above, leave thread/queue/ov ownership untouched.
            t.join();
            b.thread = null;
        }
    }

    /// The named cause of a failure the reader could not recover from, or null (a plain read failure, or none).
    fn failureCause(b: *Bridge) ?anyerror {
        return switch (@as(BridgeFailCause, @enumFromInt(b.cause.load(.acquire)))) {
            .none => null,
            .read_wait => error.BridgeReadWaitFailed,
            .completion => error.BridgeCompletionFailed,
            .cancel_io => error.BridgeCancelIoFailed,
        };
    }

    /// Drains queued bytes: 0 is EOF, WouldBlock means nothing yet, BridgeFailed means the reader failed.
    fn readQueued(b: *Bridge, buf: []u8) EventLoop.BridgeReadError!usize {
        b.mu.lockUncancelable(iog.get());
        defer b.mu.unlock(iog.get());
        if (b.bytes.items.len == 0) {
            if (b.eof.load(.acquire)) return 0;
            if (b.failed.load(.acquire)) return error.BridgeFailed;
            return error.WouldBlock;
        }
        const n = @min(buf.len, b.bytes.items.len);
        @memcpy(buf[0..n], b.bytes.items[0..n]);
        std.mem.copyForwards(u8, b.bytes.items[0 .. b.bytes.items.len - n], b.bytes.items[n..]);
        b.bytes.shrinkRetainingCapacity(b.bytes.items.len - n);
        b.space_available.signal(iog.get());
        return n;
    }
};

/// Checked Win32 operations for bridge lifetime management. Unexpected errors
/// are never mistaken for completion (in particular INVALID_HANDLE on a wait
/// or completion query cannot safely release an outstanding read's memory).
const WinBridgeIo = struct {
    fn nowMs(_: @This()) u64 {
        return GetTickCount64();
    }

    fn threadDone(_: @This(), handle: win.HANDLE, ms: win.DWORD) !bool {
        return switch (WaitForSingleObject(handle, ms)) {
            WAIT_OBJECT_0 => true,
            WAIT_TIMEOUT => false,
            else => error.BridgeWaitFailed,
        };
    }

    fn cancelOverlapped(_: @This(), fd: win.HANDLE, ov: *OVERLAPPED) !void {
        if (CancelIoEx(fd, ov).toBool()) return;
        try Bridge.checkCancelError(win.GetLastError(), error.BridgeCancelIoFailed);
    }

    fn cancelSync(_: @This(), thread_handle: win.HANDLE) !void {
        if (CancelSynchronousIo(thread_handle).toBool()) return;
        try Bridge.checkCancelError(win.GetLastError(), error.BridgeCancelSyncFailed);
    }

    fn pollRead(_: @This(), fd: win.HANDLE, ov: *OVERLAPPED) !Bridge.ReadPoll {
        var bytes: win.DWORD = 0;
        if (GetOverlappedResult(fd, ov, &bytes, 0) != 0) return .{ .bytes = bytes };
        return switch (win.GetLastError()) {
            .IO_INCOMPLETE => .pending,
            .BROKEN_PIPE, .HANDLE_EOF => .eof,
            .OPERATION_ABORTED => .aborted,
            else => error.BridgeCompletionFailed,
        };
    }

    fn waitRead(_: @This(), fd: win.HANDLE, ms: win.DWORD) !void {
        switch (WaitForSingleObject(fd, ms)) {
            WAIT_OBJECT_0, WAIT_TIMEOUT => {},
            else => return error.BridgeReadWaitFailed,
        }
    }
};

/// Max watched child handles: WaitForMultipleObjectsEx wait set is 64 minus
/// the wake event slot.
const max_watched_children = 63;

/// Windows SIGCHLD replacement: one thread waits on the registered child
/// process handles; when one exits it is removed from the set, the pending
/// flag is raised and the wake socketpair is signalled. wait() runs the
/// registered handler on the loop thread (same shape as the signalfd path).
const Reaper = struct {
    loop: *EventLoop,
    wake_event: win.HANDLE,
    thread: ?std.Thread = null,
    stop: std.atomic.Value(bool) = .init(false),
    child_pending: std.atomic.Value(bool) = .init(false),
    /// Set when the wait itself fails (WAIT_FAILED). The thread exits and
    /// waitWindows reports error.ReaperWaitFailed; children are no longer tracked.
    failed: std.atomic.Value(bool) = .init(false),
    mu: std.Io.Mutex = .init,
    handles: [max_watched_children]win.HANDLE = undefined,
    handle_count: usize = 0,

    fn run(r: *Reaper) void {
        var wait_set: [max_watched_children + 1]win.HANDLE = undefined;
        while (true) {
            r.mu.lockUncancelable(iog.get());
            var n: usize = 1;
            wait_set[0] = r.wake_event;
            for (r.handles[0..r.handle_count]) |h| {
                wait_set[n] = h;
                n += 1;
            }
            r.mu.unlock(iog.get());
            const rc = WaitForMultipleObjectsEx(@intCast(n), wait_set[0..n].ptr, 0, INFINITE, 0);
            if (rc == WAIT_OBJECT_0) {
                if (r.stop.load(.acquire)) return;
                continue; // registry changed; rebuild the wait set
            }
            if (rc < WAIT_OBJECT_0 + 1 or rc >= WAIT_OBJECT_0 + @as(u32, @intCast(n))) {
                // WAIT_FAILED: record it and wake the loop so the next wait()
                // reports the error instead of blocking on a dead reaper.
                r.failed.store(true, .release);
                wake_pair.signal(r.loop.wake_w);
                return;
            }
            const fired = wait_set[rc - WAIT_OBJECT_0];
            var found = false;
            r.mu.lockUncancelable(iog.get());
            for (r.handles[0..r.handle_count], 0..) |h, i| {
                if (h == fired) {
                    r.handle_count -= 1;
                    r.handles[i] = r.handles[r.handle_count];
                    found = true;
                    break;
                }
            }
            r.mu.unlock(iog.get());
            if (found) {
                r.child_pending.store(true, .release);
                wake_pair.signal(r.loop.wake_w);
            }
        }
    }
};

/// QPC frequency is constant per boot; benign race on first init.
var win_qpc_freq: u64 = 0;

/// What the WSAPoll probe says about a handle.
///
/// `not_socket` is the kernel-handle answer (WSAENOTSOCK): a pipe, a
/// console or a disk handle cannot be polled, so the reader-thread bridge is
/// the right home for it and its behaviour does not change. `failed` is a
/// real error: a descriptor WSAPoll cannot answer for (WSAEBADF,
/// WSAETIMEDOUT, ...) is not a kernel handle, it is broken, and it has to
/// surface to the caller instead of being parked on a bridge that fails
/// later in a confusing place.
const SocketProbe = union(enum) {
    socket,
    not_socket,
    failed: win_poll.PollError,
};

/// The probe that classifies a handle. It is a field of the Windows state so
/// a test can hand the loop a probe that fails on purpose: Windows cannot be
/// asked for a handle that fails WSAPoll with a code other than WSAENOTSOCK
/// on demand.
const SocketProbeFn = *const fn (posix.fd_t) SocketProbe;

/// WSAPoll and WSAGetLastError are declared locally because std.os.windows
/// dropped them in 0.17 (win_poll.zig declares the same pair). The probe
/// needs the raw WSA error code: win_poll.mapWsaError folds WSAENOTSOCK and
/// WSAEBADF into BadFd, and the two must not be confused here.
extern "ws2_32" fn WSAPoll(fdArray: [*]win_poll.PollFd, fds: u32, timeout: i32) callconv(.winapi) i32;
extern "ws2_32" fn WSAGetLastError() callconv(.winapi) i32;

/// Classify the outcome of a WSAPoll probe: `rc` is the WSAPoll return value
/// and `code` the WSA error code of a failed call.
fn winClassifyProbe(rc: i32, code: i32) SocketProbe {
    if (rc >= 0) return .socket;
    if (code == win_poll.WSA.ENOTSOCK) return .not_socket;
    return .{ .failed = win_poll.mapWsaError(code) };
}

/// Classify a registered handle: WSAPoll-probe it as a socket. Real sockets
/// poll cleanly; kernel handles (pipes, console, disk) fail with WSAENOTSOCK
/// and take the reader-thread bridge. Any other probe error is a real error
/// and is surfaced to the caller.
fn winProbeSocket(fd: posix.fd_t) SocketProbe {
    var probe = [1]win_poll.PollFd{.{
        .fd = wake_pair.asSocket(fd),
        .events = 0,
        .revents = 0,
    }};
    const rc = WSAPoll(&probe, 1, 0);
    if (rc >= 0) return .socket;
    return winClassifyProbe(rc, WSAGetLastError());
}

const TimerEntry = struct {
    deadline_ns: u64,
    id: TimerId,
};

const WinState = struct {
    /// pollfds[0] is always the wake socketpair read end; 1..pollfd_count
    /// are registered sockets. Bridged (non-socket) handles are never
    /// polled — they report readiness via their reader threads.
    pollfds: [max_handlers + 1]win_poll.PollFd = undefined,
    pollfd_count: usize = 1,
    /// The handle classifier. A test swaps it for a probe that fails, so the
    /// "a real probe failure surfaces" rule can be checked without a handle
    /// that fails on purpose.
    probe: SocketProbeFn = &winProbeSocket,
    bridges: [max_handlers]?*Bridge = @splat(null),
    timers: [max_timers]TimerEntry = undefined,
    timer_len: usize = 0,
    qpc_base: u64 = 0,
    reaper: ?*Reaper = null,
};

pub const EventLoop = struct {
    backend: posix.fd_t = INVALID_FD,
    wake_r: posix.fd_t = INVALID_FD,
    wake_w: posix.fd_t = INVALID_FD,
    timer_count: u32 = 0,
    timer_fds: if (is_epoll) [max_timers]posix.fd_t else void =
        if (is_epoll) @as([max_timers]posix.fd_t, @splat(-1)) else {},
    // Fd -> handler dispatch table
    fd_handlers: [max_handlers]FdEntry = @splat(.{ .fd = INVALID_FD, .handler = undefined }),
    fd_handler_count: u32 = 0,
    // Timer handlers
    timer_handlers: [max_timers]?*TimerHandler = @splat(null),
    // SIGCHLD signalfd (Linux) or kqueue EVFILT_SIGNAL; reaper state on windows
    sigchld_fd: posix.fd_t = INVALID_FD,
    sigchld_handler: ?*Handler = null,
    win: if (is_windows) WinState else void = if (is_windows) .{} else {},

    pub fn init() !EventLoop {
        const pair = try wake_pair.make();
        errdefer {
            wake_pair.close(pair[0]);
            wake_pair.close(pair[1]);
        }
        var self = EventLoop{
            .backend = INVALID_FD,
            .wake_r = pair[0],
            .wake_w = pair[1],
        };
        if (is_windows) {
            // detach waits for an in-flight wake send; that send must never
            // wait for socket buffer space while owning the bridge wake lock.
            var nonblocking: c_ulong = 1;
            if (wake_pair.ws2.ioctlsocket(@intFromPtr(pair[1]), -2147195266, &nonblocking) != 0)
                return error.WakeNonblockingFailed;
            if (win_qpc_freq == 0) win_qpc_freq = winQpcFreq();
            self.win.qpc_base = winQpcNow();
            // pollfds[0] is the wake socketpair read end (always polled).
            self.win.pollfds[0] = .{
                .fd = wake_pair.asSocket(self.wake_r),
                .events = win_poll.POLL.IN,
                .revents = 0,
            };
        } else {
            const fd = try backendCreate();
            errdefer _ = std.c.close(fd);
            self.backend = fd;
            try self.registerFd(self.wake_r, .read);
        }
        return self;
    }

    /// Add a one-shot timer that fires after `ms` milliseconds.
    /// Returns a TimerId that appears in Event.timer_id when it fires.
    pub fn addTimer(self: *EventLoop, ms: u32) !TimerId {
        if (self.timer_count >= max_timers) return error.TooManyTimers;
        const id: TimerId = self.timer_count;
        self.timer_count += 1;

        if (is_windows) {
            // Min-heap of QPC deadlines, folded into the WSAPoll timeout in
            // wait(); no waitable-timer handles.
            const now = self.winNowNs();
            self.winHeapPush(.{ .deadline_ns = now + @as(u64, ms) * std.time.ns_per_ms, .id = id });
            return id;
        }
        if (is_kqueue) {
            const changelist = [1]std.posix.Kevent{.{
                .ident = timer_id_base + id,
                .filter = std.posix.system.EVFILT.TIMER,
                .flags = std.posix.system.EV.ADD | std.posix.system.EV.ONESHOT,
                .fflags = 0,
                .data = ms,
                .udata = 0,
            }};
            _ = try kqueueWaitChanges(self.backend, &changelist, &.{}, null);
        } else {
            const tfd = timerfdCreate() catch return error.TimerCreateFailed;
            errdefer _ = posix.system.close(tfd);
            try timerfdSet(tfd, ms);
            var ev = std.os.linux.epoll_event{
                .events = std.os.linux.EPOLL.IN,
                .data = .{ .fd = tfd },
            };
            const rc = std.os.linux.epoll_ctl(@intCast(self.backend), std.os.linux.EPOLL.CTL_ADD, @intCast(tfd), &ev);
            if (std.os.linux.errno(rc) != .SUCCESS) {
                _ = posix.system.close(tfd);
                return error.TimerCreateFailed;
            }
            self.timer_fds[id] = tfd;
        }
        return id;
    }

    /// Cancel a pending timer. No-op if already fired.
    pub fn cancelTimer(self: *EventLoop, id: TimerId) void {
        if (is_windows) {
            _ = self.winHeapRemoveId(id);
            return;
        }
        if (is_kqueue) {
            const changelist = [1]std.posix.Kevent{.{
                .ident = timer_id_base + id,
                .filter = std.posix.system.EVFILT.TIMER,
                .flags = std.posix.system.EV.DELETE,
                .fflags = 0,
                .data = 0,
                .udata = 0,
            }};
            _ = kqueueWaitChanges(self.backend, &changelist, &.{}, null) catch {}; // cleanup: timer may already have fired
        } else {
            if (id < max_timers and self.timer_fds[id] >= 0) {
                _ = std.os.linux.epoll_ctl(@intCast(self.backend), std.os.linux.EPOLL.CTL_DEL, @intCast(self.timer_fds[id]), null);
                _ = posix.system.close(self.timer_fds[id]);
                self.timer_fds[id] = -1;
            }
        }
    }

    /// Add a timer with a handler that's called when it fires.
    pub fn addTimerWithHandler(self: *EventLoop, ms: u32, handler: *TimerHandler) !TimerId {
        const id = try self.addTimer(ms);
        self.timer_handlers[id] = handler;
        return id;
    }

    /// Wait for events and dispatch to registered handlers.
    /// Returns the number of events dispatched. Unhandled fd events
    /// (registered without a handler) are returned in `unhandled`.
    pub fn dispatch(self: *EventLoop, timeout_ms: i32, unhandled: *[max_events]Event) !usize {
        var buf: [max_events]Event = undefined;
        const events = try self.wait(timeout_ms, &buf);
        var uh_count: usize = 0;
        for (events) |ev| {
            if (ev.timer_id) |tid| {
                if (tid < max_timers) {
                    if (self.timer_handlers[tid]) |th| {
                        th.call(tid);
                        self.timer_handlers[tid] = null;
                        continue;
                    }
                }
                // Unhandled timer
                unhandled[uh_count] = ev;
                uh_count += 1;
                continue;
            }
            // Look up fd handler
            var handled = false;
            for (self.fd_handlers[0..self.fd_handler_count]) |entry| {
                if (entry.fd == ev.fd) {
                    entry.handler.call(ev.fd, ev.readable, ev.writable);
                    handled = true;
                    break;
                }
            }
            if (!handled) {
                unhandled[uh_count] = ev;
                uh_count += 1;
            }
        }
        return uh_count;
    }

    /// Register a handler for SIGCHLD (child process exit).
    /// Only one SIGCHLD handler is supported.
    /// Windows: no signals exist; this starts the reaper thread. Register
    /// individual child processes with watchChild(); when one exits, the
    /// handler runs on the loop thread with (INVALID_FD, true, false) —
    /// the same shape as the signalfd/kqueue paths.
    pub fn watchSigchld(self: *EventLoop, handler: *Handler) !void {
        if (self.sigchld_handler != null) return error.AlreadyRegistered;

        if (is_windows) {
            self.sigchld_handler = handler;
            try self.winStartReaper();
            return;
        }

        if (is_kqueue) {
            // kqueue: use EVFILT_SIGNAL for SIGCHLD
            const changelist = [1]std.posix.Kevent{.{
                .ident = std.posix.SIG.CHLD,
                .filter = std.posix.system.EVFILT.SIGNAL,
                .flags = std.posix.system.EV.ADD,
                .fflags = 0,
                .data = 0,
                .udata = 0,
            }};
            _ = try kqueueWaitChanges(self.backend, &changelist, &.{}, null);
            // Block SIGCHLD so kqueue gets the event instead of the default handler
            var mask = std.mem.zeroes(posix.sigset_t);
            sigaddset(&mask, posix.SIG.CHLD);
            _ = std.c.sigprocmask(posix.SIG.BLOCK, &mask, null);
        } else {
            // Linux: use signalfd. Block the signal kernel-side with the
            // kernel-sized sigset ([1]c_ulong) — linux.sigaddset and
            // linux.sigprocmask both operate on that set, and the signalfd
            // reads the kernel mask. (Phase-1 addendum fix: the previous
            // code mixed the libc 1024-bit posix.sigset_t with the
            // kernel-sized sigaddset/sigprocmask expectations.)
            var mask = std.mem.zeroes(std.os.linux.sigset_t);
            std.os.linux.sigaddset(&mask, posix.SIG.CHLD);
            const rc = std.os.linux.sigprocmask(std.os.linux.SIG.BLOCK, &mask, null);
            if (std.os.linux.errno(rc) != .SUCCESS) return error.SignalFdFailed;
            const sfd = std.os.linux.signalfd(-1, &mask, std.os.linux.SFD.NONBLOCK | std.os.linux.SFD.CLOEXEC);
            if (std.os.linux.errno(sfd) != .SUCCESS) return error.SignalFdFailed;
            self.sigchld_fd = @intCast(sfd);
            try self.registerFd(self.sigchld_fd, .read);
        }
        self.sigchld_handler = handler;
    }

    /// Register a child process for exit notification. Windows only (posix is
    /// a no-op: the signalfd already reports every child). `pid` is
    /// std.process.Child.id, which on windows IS the process HANDLE and the
    /// same type as posix.pid_t there. The handle is only waited on (never
    /// closed or duplicated); the caller keeps owning it and reaps via
    /// std.process.Child.wait() when the handler fires.
    pub fn watchChild(self: *EventLoop, pid: posix.pid_t) !void {
        if (!is_windows) return; // posix: signalfd already reports every child
        const r = self.win.reaper orelse return error.NotWatchingSigchld;
        try r.mu.lock(iog.get());
        defer r.mu.unlock(iog.get());
        if (r.handle_count >= max_watched_children) return error.TooManyWatched;
        r.handles[r.handle_count] = pid;
        r.handle_count += 1;
        _ = SetEvent(r.wake_event);
    }

    /// Read queued bytes for a bridged (non-socket) fd.
    /// Windows: drains the bridge reader-thread queue — 0 means EOF,
    /// error.WouldBlock when no data is queued yet, error.BridgeFailed when
    /// the reader hit a hard error (bridgeFailure names the cause when the
    /// reader could not prove a read finished). POSIX: passthrough
    /// posix.read(), so a bridged-fd call site behaves identically to a
    /// direct read there.
    pub const BridgeReadError = error{ WouldBlock, NotBridged, BridgeFailed } || posix.ReadError;

    pub fn bridgeRead(self: *EventLoop, fd: posix.fd_t, buf: []u8) BridgeReadError!usize {
        if (!is_windows) return posix.read(fd, buf);
        const b = self.winBridge(fd) orelse return error.NotBridged;
        return b.readQueued(buf);
    }

    /// Why the reader of a bridged fd failed, when it knows: BridgeReadWaitFailed, BridgeCompletionFailed or
    /// BridgeCancelIoFailed (a read it could not prove finished). Null for no failure, a plain read failure, an
    /// unbridged fd, and on POSIX.
    pub fn bridgeFailure(self: *EventLoop, fd: posix.fd_t) ?anyerror {
        if (!is_windows) return null;
        const b = self.winBridge(fd) orelse return null;
        if (!b.failed.load(.acquire)) return null;
        return b.failureCause();
    }

    /// Take queued console INPUT_RECORDs for a bridged console fd (windows
    /// only; returns 0 on posix or when the queue is empty). Phase 3's
    /// term.zig translates KEY_EVENT / WINDOW_BUFFER_SIZE_EVENT records.
    pub fn bridgeTakeConsoleRecords(self: *EventLoop, fd: posix.fd_t, out: []ConsoleInputRecord) usize {
        if (!is_windows) return 0;
        const b = self.winBridge(fd) orelse return 0;
        b.mu.lockUncancelable(iog.get());
        defer b.mu.unlock(iog.get());
        const n = @min(out.len, b.records.items.len);
        @memcpy(out[0..n], b.records.items[0..n]);
        std.mem.copyForwards(ConsoleInputRecord, b.records.items[0 .. b.records.items.len - n], b.records.items[n..]);
        b.records.shrinkRetainingCapacity(b.records.items.len - n);
        b.space_available.signal(iog.get());
        return n;
    }

    /// True when a bridged console fd hit a hard read error.
    pub fn bridgeConsoleFailed(self: *EventLoop, fd: posix.fd_t) bool {
        if (!is_windows) return false;
        const b = self.winBridge(fd) orelse return true;
        return b.failed.load(.acquire);
    }

    pub fn deinit(self: *EventLoop) void {
        if (is_windows) {
            self.deinitWindows();
        } else {
            // Unblock SIGCHLD if we blocked it via watchSigchld.
            if (self.sigchld_handler != null) {
                var mask = std.mem.zeroes(posix.sigset_t);
                sigaddset(&mask, posix.SIG.CHLD);
                _ = std.c.sigprocmask(@intCast(posix.SIG.UNBLOCK), &mask, null);
            }
            if (is_epoll) {
                for (self.timer_fds) |tfd| {
                    if (tfd >= 0) _ = posix.system.close(tfd);
                }
                if (self.sigchld_fd >= 0) _ = posix.system.close(self.sigchld_fd);
            }
            _ = posix.system.close(self.backend);
        }
        wake_pair.close(self.wake_r);
        wake_pair.close(self.wake_w);
        self.* = undefined;
    }

    fn findTimerId(self: *const EventLoop, fd: posix.fd_t) ?TimerId {
        if (!is_epoll) return null;
        for (self.timer_fds, 0..) |tfd, i| {
            if (tfd == fd) return @intCast(i);
        }
        return null;
    }

    pub fn register(self: *EventLoop, fd: posix.fd_t, interest: Interest) !void {
        try self.registerFd(fd, interest);
    }

    /// Register fd with a handler that's called on readiness.
    pub fn registerHandler(self: *EventLoop, fd: posix.fd_t, interest: Interest, handler: *Handler) !void {
        try self.registerFd(fd, interest);
        if (self.fd_handler_count >= max_handlers) return error.TooManyHandlers;
        self.fd_handlers[self.fd_handler_count] = .{ .fd = fd, .handler = handler };
        self.fd_handler_count += 1;
    }

    pub fn unregister(self: *EventLoop, fd: posix.fd_t) !void {
        try self.unregisterFd(fd);
        // Remove handler entry if present
        var i: u32 = 0;
        while (i < self.fd_handler_count) {
            if (self.fd_handlers[i].fd == fd) {
                self.fd_handlers[i] = self.fd_handlers[self.fd_handler_count - 1];
                self.fd_handler_count -= 1;
            } else {
                i += 1;
            }
        }
    }

    /// Block until fds are ready or timeout expires. Returns ready events.
    /// `timeout_ms`: -1 for infinite, 0 for poll, >0 for ms.
    /// Caller must use returned slice before next call to wait.
    pub fn wait(self: *EventLoop, timeout_ms: i32, buf: *[max_events]Event) ![]Event {
        var n: usize = 0;
        if (is_windows) return self.waitWindows(timeout_ms, buf);
        if (is_kqueue) {
            var kev: [max_events]std.posix.Kevent = undefined;
            const ts: ?*const std.posix.timespec = if (timeout_ms >= 0) &.{
                .sec = @divTrunc(timeout_ms, 1000),
                .nsec = @rem(timeout_ms, 1000) * 1_000_000,
            } else null;
            const count = try kqueueWait(self.backend, &kev, ts);
            for (kev[0..count]) |ev| {
                if (ev.filter == std.posix.system.EVFILT.TIMER) {
                    const tid: TimerId = @intCast(ev.ident - timer_id_base);
                    buf[n] = .{ .fd = INVALID_FD, .readable = false, .writable = false, .timer_id = tid };
                    n += 1;
                    continue;
                }
                if (ev.filter == std.posix.system.EVFILT.SIGNAL) {
                    // SIGCHLD — dispatch to handler if set
                    if (self.sigchld_handler) |h| {
                        h.call(INVALID_FD, true, false);
                    }
                    continue;
                }
                const fd: posix.fd_t = @intCast(ev.ident);
                if (fd == self.wake_r) {
                    wake_pair.drain(self.wake_r);
                    continue;
                }
                buf[n] = .{
                    .fd = fd,
                    .readable = ev.filter == std.posix.system.EVFILT.READ,
                    .writable = ev.filter == std.posix.system.EVFILT.WRITE,
                };
                n += 1;
            }
        } else {
            var epev: [max_events]std.os.linux.epoll_event = undefined;
            const count = try epollWait(self.backend, &epev, timeout_ms);
            for (epev[0..count]) |ev| {
                const fd = ev.data.fd;
                if (fd == self.wake_r) {
                    wake_pair.drain(self.wake_r);
                    continue;
                }
                // Check if this fd is a signalfd
                if (fd == self.sigchld_fd and self.sigchld_fd >= 0) {
                    wake_pair.drain(fd);
                    if (self.sigchld_handler) |h| h.call(-1, true, false);
                    continue;
                }
                // Check if this fd is a timerfd
                const tid = self.findTimerId(fd);
                if (tid != null) {
                    drainTimerfd(fd);
                    buf[n] = .{ .fd = INVALID_FD, .readable = false, .writable = false, .timer_id = tid };
                    n += 1;
                    continue;
                }
                // EPOLLHUP/EPOLLERR: the operation completes immediately (a read returns 0 at EOF or an
                // error) and the level-triggered flag keeps epoll_wait returning at once. Reporting only
                // EPOLL.IN as readable made a waiter that had already drained the pipe ignore the event
                // and spin at 100% CPU until its next timeout (the Linux native-bash run loop, S1).
                const terminal = (ev.events & (std.os.linux.EPOLL.HUP | std.os.linux.EPOLL.ERR)) != 0;
                buf[n] = .{
                    .fd = fd,
                    .readable = (ev.events & std.os.linux.EPOLL.IN) != 0 or terminal,
                    .writable = (ev.events & std.os.linux.EPOLL.OUT) != 0 or terminal,
                };
                n += 1;
            }
        }
        return buf[0..n];
    }

    /// Interrupt a blocking wait() from another thread or signal handler.
    pub fn wake(self: *EventLoop) void {
        wake_pair.signal(self.wake_w); // cleanup: propagation impossible
    }

    // ── windows backend ────────────────────────────────────────────────

    /// Milliseconds from `now_ns` until `deadline_ns` (later than `now_ns`),
    /// rounded up so a wait of that length never ends before the deadline on
    /// its own clock.
    fn winDueMs(deadline_ns: u64, now_ns: u64) i32 {
        const due_ms64 = (deadline_ns - now_ns + (std.time.ns_per_ms - 1)) / std.time.ns_per_ms;
        return @intCast(@min(due_ms64, @as(u64, std.math.maxInt(i32))));
    }

    fn winNowNs(self: *EventLoop) u64 {
        if (win_qpc_freq == 0) win_qpc_freq = winQpcFreq();
        const qpc = winQpcNow();
        if (qpc <= self.win.qpc_base) return 0;
        const delta: u128 = qpc - self.win.qpc_base;
        return @intCast(delta * std.time.ns_per_s / win_qpc_freq);
    }

    fn winHeapPush(self: *EventLoop, entry: TimerEntry) void {
        var i = self.win.timer_len;
        self.win.timers[i] = entry;
        self.win.timer_len += 1;
        while (i > 0) {
            const parent = (i - 1) / 2;
            if (self.win.timers[parent].deadline_ns <= self.win.timers[i].deadline_ns) break;
            std.mem.swap(TimerEntry, &self.win.timers[parent], &self.win.timers[i]);
            i = parent;
        }
    }

    fn winHeapPopMin(self: *EventLoop) ?TimerEntry {
        if (self.win.timer_len == 0) return null;
        const min = self.win.timers[0];
        self.win.timer_len -= 1;
        if (self.win.timer_len > 0) {
            self.win.timers[0] = self.win.timers[self.win.timer_len];
            var j: usize = 0;
            while (true) {
                const l = 2 * j + 1;
                const r = 2 * j + 2;
                var smallest = j;
                if (l < self.win.timer_len and self.win.timers[l].deadline_ns < self.win.timers[smallest].deadline_ns) smallest = l;
                if (r < self.win.timer_len and self.win.timers[r].deadline_ns < self.win.timers[smallest].deadline_ns) smallest = r;
                if (smallest == j) break;
                std.mem.swap(TimerEntry, &self.win.timers[smallest], &self.win.timers[j]);
                j = smallest;
            }
        }
        return min;
    }

    fn winHeapRemoveId(self: *EventLoop, id: TimerId) bool {
        var i: usize = 0;
        while (i < self.win.timer_len) : (i += 1) {
            if (self.win.timers[i].id != id) continue;
            const last = self.win.timer_len - 1;
            self.win.timers[i] = self.win.timers[last];
            self.win.timer_len = last;
            // Restore heap order around position i: sift up, then down.
            var j = i;
            while (j > 0) {
                const parent = (j - 1) / 2;
                if (self.win.timers[parent].deadline_ns <= self.win.timers[j].deadline_ns) break;
                std.mem.swap(TimerEntry, &self.win.timers[parent], &self.win.timers[j]);
                j = parent;
            }
            while (true) {
                const l = 2 * j + 1;
                const r = 2 * j + 2;
                var smallest = j;
                if (l < self.win.timer_len and self.win.timers[l].deadline_ns < self.win.timers[smallest].deadline_ns) smallest = l;
                if (r < self.win.timer_len and self.win.timers[r].deadline_ns < self.win.timers[smallest].deadline_ns) smallest = r;
                if (smallest == j) break;
                std.mem.swap(TimerEntry, &self.win.timers[smallest], &self.win.timers[j]);
                j = smallest;
            }
            return true;
        }
        return false;
    }

    fn winIsConsoleHandle(fd: posix.fd_t) bool {
        var mode: win.DWORD = 0;
        return GetConsoleMode(fd, &mode) != 0;
    }

    fn winAddBridge(self: *EventLoop, fd: posix.fd_t) !void {
        const kind: BridgeKind = if (winIsConsoleHandle(fd)) .console_records else .pipe_bytes;
        const b = try Bridge.create(fd, kind, self.wake_w);
        errdefer b.destroy();
        for (&self.win.bridges) |*slot| {
            if (slot.* == null) {
                slot.* = b;
                b.thread = std.Thread.spawn(.{}, Bridge.threadMain, .{b}) catch |err| {
                    slot.* = null;
                    return err;
                };
                return;
            }
        }
        return error.TooManyHandlers;
    }

    fn winRemoveBridge(self: *EventLoop, fd: posix.fd_t) !bool {
        return self.winRemoveBridgeWith(fd, WinBridgeIo{});
    }

    /// Stops and frees the bridge of `fd`. A stop that fails (BridgeStopTimedOut, BridgeWaitFailed,
    /// BridgeCancelIoFailed, BridgeCancelSyncFailed) is returned with the bridge left registered and untouched,
    /// so the caller can retry or leave it to deinit. A bridge whose reader left an unproven read
    /// (BridgeReadUnsettled) detaches its wake socket and loses its slot, but retains its process admission
    /// and storage: the kernel may still write into it. Repeated abandonment is process-bounded.
    fn winRemoveBridgeWith(self: *EventLoop, fd: posix.fd_t, io: anytype) !bool {
        for (&self.win.bridges) |*slot| {
            if (slot.*) |b| {
                if (b.fd == fd) {
                    try b.stopBridgeWith(io);
                    slot.* = null;
                    if (b.unsettled.load(.acquire)) {
                        b.detachWake();
                        std.log.warn("event loop: an unsettled pipe read is quarantined; its process admission remains reserved", .{});
                        return error.BridgeReadUnsettled;
                    }
                    b.destroy();
                    return true;
                }
            }
        }
        return false;
    }

    fn winBridge(self: *EventLoop, fd: posix.fd_t) ?*Bridge {
        for (self.win.bridges) |maybe_b| {
            if (maybe_b) |b| {
                if (b.fd == fd) return b;
            }
        }
        return null;
    }

    fn winAnyBridgePending(self: *EventLoop) bool {
        for (self.win.bridges) |maybe_b| {
            if (maybe_b) |b| {
                if (b.hasPending()) return true;
            }
        }
        return false;
    }

    fn winReaperPending(self: *EventLoop) bool {
        const r = self.win.reaper orelse return false;
        return r.child_pending.load(.acquire);
    }

    fn winStartReaper(self: *EventLoop) !void {
        if (self.win.reaper != null) return;
        const alloc = std.heap.c_allocator;
        const r = try alloc.create(Reaper);
        errdefer alloc.destroy(r);
        r.* = .{
            .loop = self,
            .wake_event = CreateEventExW(null, null, 0, SYNCHRONIZE | EVENT_MODIFY_STATE) orelse return error.EventCreateFailed,
        };
        errdefer win.CloseHandle(r.wake_event);
        r.thread = std.Thread.spawn(.{}, Reaper.run, .{r}) catch |err| return err;
        self.win.reaper = r;
    }

    fn registerFdWindows(self: *EventLoop, fd: posix.fd_t, interest: Interest) !void {
        const sock = wake_pair.asSocket(fd);
        for (self.win.pollfds[0..self.win.pollfd_count]) |p| {
            if (p.fd == sock) return error.AlreadyRegistered;
        }
        for (self.win.bridges) |maybe_b| {
            if (maybe_b) |b| {
                if (b.fd == fd) return error.AlreadyRegistered;
            }
        }
        switch (self.win.probe(fd)) {
            .socket => {
                if (self.win.pollfd_count >= self.win.pollfds.len) return error.TooManyHandlers;
                self.win.pollfds[self.win.pollfd_count] = .{
                    .fd = sock,
                    .events = switch (interest) {
                        .read => win_poll.POLL.IN,
                        .write => win_poll.POLL.OUT,
                    },
                    .revents = 0,
                };
                self.win.pollfd_count += 1;
                return;
            },
            // A kernel handle: the reader-thread bridge is its home, and its
            // behaviour is unchanged.
            .not_socket => {
                if (interest != .read) return error.InvalidArg; // write-interest bridging unsupported
                try self.winAddBridge(fd);
                return;
            },
            // A real failure: the handle is registered nowhere and the error
            // reaches the caller instead of being swallowed by the bridge.
            .failed => |err| return err,
        }
    }

    fn unregisterFdWindows(self: *EventLoop, fd: posix.fd_t) !void {
        const sock = wake_pair.asSocket(fd);
        var i: usize = 1; // slot 0 is the wake socket; it cannot be unregistered
        while (i < self.win.pollfd_count) : (i += 1) {
            if (self.win.pollfds[i].fd == sock) {
                self.win.pollfd_count -= 1;
                self.win.pollfds[i] = self.win.pollfds[self.win.pollfd_count];
                _ = try self.winRemoveBridge(fd);
                return;
            }
        }
        if (try self.winRemoveBridge(fd)) return;
        return error.NotRegistered;
    }

    fn deinitWindows(self: *EventLoop) void {
        // deinit cannot return an error, and it cannot free what a live reader may still touch. A bridge that
        // will not stop (or whose last read was never proven finished) is therefore left to the process, with
        // its thread, queue and OVERLAPPED intact, and said so. Callers that can act on the failure unregister
        // first: unregister returns the named error (bash.zig does, for every pipe it still has open).
        for (&self.win.bridges) |*slot| {
            const b = slot.* orelse continue;
            slot.* = null;
            b.stopBridge() catch |err| {
                b.detachWake();
                std.log.err("event loop: a pipe bridge did not stop ({s}); its reader state is kept for good", .{@errorName(err)});
                continue;
            };
            if (b.unsettled.load(.acquire)) {
                b.detachWake();
                std.log.err("event loop: a pipe bridge left a read it could not prove finished; its storage is kept for good", .{});
                continue;
            }
            b.destroy();
        }
        if (self.win.reaper) |r| {
            r.stop.store(true, .release);
            _ = SetEvent(r.wake_event);
            if (r.thread) |t| t.join();
            win.CloseHandle(r.wake_event);
            std.heap.c_allocator.destroy(r);
            self.win.reaper = null;
        }
    }

    fn waitWindows(self: *EventLoop, timeout_ms: i32, buf: *[max_events]Event) ![]Event {
        var n: usize = 0;
        var timeout = timeout_ms;
        // The earliest timer, not the caller, set the poll's timeout.
        var timer_bound = false;

        // Fold the earliest timer deadline into the WSAPoll timeout.
        if (self.win.timer_len > 0) {
            const now = self.winNowNs();
            const next_ns = self.win.timers[0].deadline_ns;
            if (next_ns <= now) {
                timeout = 0;
            } else {
                const due_ms = winDueMs(next_ns, now);
                timer_bound = timeout_ms < 0 or due_ms <= timeout_ms;
                timeout = if (timeout_ms < 0) due_ms else @min(timeout_ms, due_ms);
            }
        }
        // Work already queued by bridge/reaper threads must not stall behind
        // a long poll: poll(0) makes this wait return immediately.
        if (timeout != 0 and (self.winReaperPending() or self.winAnyBridgePending())) {
            timeout = 0;
            timer_bound = false;
        }

        // EINTR restarts the wait, as epollWait/kqueueWait do on POSIX. Every
        // other WinSock failure comes back as a mapped PollError.
        var rc: usize = 0;
        while (true) {
            for (self.win.pollfds[0..self.win.pollfd_count]) |*p| p.revents = 0;
            rc = win_poll.pollFds(self.win.pollfds[0..self.win.pollfd_count], timeout) catch |err| switch (err) {
                error.Interrupted => continue,
                else => return err,
            };
            // WSAPoll ends a timeout on the system timer tick, and timers are
            // read on the performance counter: a poll that the earliest timer
            // cut short can end a little before that timer is due. Nothing woke
            // it, so wait out the rest instead of returning no event before
            // both the timer and the caller's timeout.
            if (rc == 0 and timer_bound) {
                const now = self.winNowNs();
                const next_ns = self.win.timers[0].deadline_ns;
                if (next_ns > now) {
                    timeout = winDueMs(next_ns, now);
                    continue;
                }
            }
            break;
        }

        const now = self.winNowNs();

        // 1. Socket/wake events.
        if (rc > 0) {
            var ready_left: usize = rc;
            var i: usize = 0;
            while (i < self.win.pollfd_count and ready_left > 0) : (i += 1) {
                const rev = self.win.pollfds[i].revents;
                if (rev == 0) continue;
                ready_left -= 1;
                if (i == 0) {
                    // Internal wake socket: consume and don't emit.
                    wake_pair.drain(self.wake_r);
                    continue;
                }
                if (n >= max_events) break;
                const fd: posix.fd_t = wake_pair.asFd(self.win.pollfds[i].fd);
                const readable = (rev & (win_poll.POLL.IN | win_poll.POLL.HUP | win_poll.POLL.ERR | win_poll.POLL.NVAL)) != 0;
                const writable = (rev & (win_poll.POLL.OUT | win_poll.POLL.HUP | win_poll.POLL.ERR)) != 0;
                buf[n] = .{ .fd = fd, .readable = readable, .writable = writable };
                n += 1;
            }
        }

        // 2. Due timers (one-shot: popped as they fire).
        while (n < max_events and self.win.timer_len > 0 and self.win.timers[0].deadline_ns <= now) {
            const e = self.winHeapPopMin().?;
            buf[n] = .{ .fd = INVALID_FD, .readable = false, .writable = false, .timer_id = e.id };
            n += 1;
        }

        // 3. Bridged (non-socket) fds with queued data or EOF/failure —
        //    level-triggered, like a pollable fd.
        for (self.win.bridges) |maybe_b| {
            if (n >= max_events) break;
            const b = maybe_b orelse continue;
            if (b.takeReadable()) {
                buf[n] = .{ .fd = b.fd, .readable = true, .writable = false };
                n += 1;
            }
        }

        // 4. Reaped children: run the SIGCHLD handler on the loop thread
        //    (parity with the signalfd path, which calls the handler in wait()).
        if (self.win.reaper) |r| {
            if (r.failed.load(.acquire)) return error.ReaperWaitFailed;
            if (r.child_pending.swap(false, .acq_rel)) {
                if (self.sigchld_handler) |h| h.call(INVALID_FD, true, false);
            }
        }

        return buf[0..n];
    }

    // ── platform impl (posix) ──────────────────────────────────────────

    fn registerFd(self: *EventLoop, fd: posix.fd_t, interest: Interest) !void {
        if (is_windows) return self.registerFdWindows(fd, interest);
        if (is_kqueue) {
            const filter: i16 = switch (interest) {
                .read => std.posix.system.EVFILT.READ,
                .write => std.posix.system.EVFILT.WRITE,
            };
            const changelist = [1]std.posix.Kevent{.{
                .ident = @intCast(fd),
                .filter = filter,
                .flags = std.posix.system.EV.ADD,
                .fflags = 0,
                .data = 0,
                .udata = 0,
            }};
            _ = try kqueueWaitChanges(self.backend, &changelist, &.{}, null);
        } else {
            const events: u32 = switch (interest) {
                .read => std.os.linux.EPOLL.IN,
                .write => std.os.linux.EPOLL.OUT,
            };
            var ev = std.os.linux.epoll_event{
                .events = events,
                .data = .{ .fd = fd },
            };
            const rc = std.os.linux.epoll_ctl(@intCast(self.backend), std.os.linux.EPOLL.CTL_ADD, @intCast(fd), &ev);
            switch (std.os.linux.errno(rc)) {
                .SUCCESS => {},
                .BADF => return error.BadFd,
                .EXIST => return error.AlreadyRegistered,
                .INVAL => return error.InvalidArg,
                .NOMEM => return error.OutOfMemory,
                else => return error.Unexpected,
            }
        }
    }

    fn unregisterFd(self: *EventLoop, fd: posix.fd_t) !void {
        if (is_windows) return self.unregisterFdWindows(fd);
        if (is_kqueue) {
            // Remove both read and write filters; ignore ENOENT for the one not registered.
            inline for ([_]i16{ std.posix.system.EVFILT.READ, std.posix.system.EVFILT.WRITE }) |filter| {
                const changelist = [1]std.posix.Kevent{.{
                    .ident = @intCast(fd),
                    .filter = filter,
                    .flags = std.posix.system.EV.DELETE,
                    .fflags = 0,
                    .data = 0,
                    .udata = 0,
                }};
                _ = kqueueWaitChanges(self.backend, &changelist, &.{}, null) catch {}; // cleanup: propagation impossible
            }
        } else {
            const rc = std.os.linux.epoll_ctl(@intCast(self.backend), std.os.linux.EPOLL.CTL_DEL, @intCast(fd), null);
            switch (std.os.linux.errno(rc)) {
                .SUCCESS => {},
                .BADF => return error.BadFd,
                .NOENT => return error.NotRegistered,
                .INVAL => return error.InvalidArg,
                else => return error.Unexpected,
            }
        }
    }
};

fn backendCreate() !posix.fd_t {
    if (is_kqueue) {
        return try posix.kqueue();
    } else {
        const rc = std.os.linux.epoll_create1(std.os.linux.EPOLL.CLOEXEC);
        switch (std.os.linux.errno(rc)) {
            .SUCCESS => return @intCast(rc),
            .MFILE, .NFILE => return error.ProcessFdQuotaExceeded,
            .NOMEM => return error.OutOfMemory,
            else => return error.Unexpected,
        }
    }
}

fn kqueueWait(kq: posix.fd_t, events: []std.posix.Kevent, ts: ?*const std.posix.timespec) !usize {
    return kqueueWaitChanges(kq, &.{}, events, ts);
}

fn kqueueWaitChanges(kq: posix.fd_t, changelist: []const std.posix.Kevent, events: []std.posix.Kevent, ts: ?*const std.posix.timespec) !usize {
    while (true) {
        const rc = posix.system.kevent(
            kq,
            changelist.ptr,
            @intCast(changelist.len),
            events.ptr,
            @intCast(events.len),
            ts,
        );
        switch (posix.errno(rc)) {
            .SUCCESS => return @intCast(rc),
            .INTR => continue,
            .BADF => return error.BadFd,
            .INVAL => return error.InvalidArg,
            .NOENT => return error.NotRegistered,
            else => |e| return posix.unexpectedErrno(e),
        }
    }
}

fn epollWait(epfd: posix.fd_t, events: []std.os.linux.epoll_event, timeout_ms: i32) !usize {
    const deadline = if (timeout_ms > 0)
        std.Io.Clock.now(.awake, iog.get()).addDuration(.fromMilliseconds(timeout_ms))
    else
        null;
    var remaining = timeout_ms;
    while (true) {
        const rc = std.os.linux.epoll_wait(@intCast(epfd), events.ptr, @intCast(events.len), remaining);
        // This is a raw kernel result, even when pz links against libc.
        switch (std.os.linux.errno(rc)) {
            .SUCCESS => return @intCast(rc),
            .INTR => {
                if (timeout_ms == 0) return 0;
                if (deadline) |end| {
                    const ns = std.Io.Clock.now(.awake, iog.get()).durationTo(end).nanoseconds;
                    if (ns <= 0) return 0;
                    remaining = @intCast(1 + @divTrunc(ns - 1, std.time.ns_per_ms));
                }
            },
            .BADF => return error.BadFd,
            .INVAL => return error.InvalidArg,
            else => |e| return posix.unexpectedErrno(e),
        }
    }
}

fn timerfdCreate() !posix.fd_t {
    const rc = std.os.linux.timerfd_create(std.os.linux.timerfd_clockid_t.MONOTONIC, .{ .NONBLOCK = true, .CLOEXEC = true });
    if (std.os.linux.errno(rc) != .SUCCESS) return error.TimerCreateFailed;
    return @intCast(rc);
}

fn timerfdSet(fd: posix.fd_t, ms: u32) !void {
    const secs: i64 = @divTrunc(ms, 1000);
    const nsecs: i64 = @rem(ms, 1000) * 1_000_000;
    const spec = std.os.linux.itimerspec{
        .it_interval = .{ .sec = 0, .nsec = 0 }, // one-shot
        .it_value = .{ .sec = secs, .nsec = nsecs },
    };
    const rc = std.os.linux.timerfd_settime(@intCast(fd), .{}, &spec, null);
    if (std.os.linux.errno(rc) != .SUCCESS) return error.TimerSetFailed;
}

fn drainTimerfd(fd: posix.fd_t) void {
    if (is_windows) return; // timerfds only exist on the epoll backend
    var buf: [8]u8 = undefined;
    _ = posix.read(fd, &buf) catch {}; // cleanup: drain expiration count
}

fn sigaddset(set: *posix.sigset_t, sig: posix.SIG) void {
    if (is_epoll) {
        // linux-gnu with libc: posix.sigset_t is the 1024-bit glibc/musl set
        // while std.os.linux.sigaddset mutates the kernel's 64-bit set. The
        // first kernel word aliases the first 64 bits of the libc set, which
        // covers every signal this loop blocks (SIGCHLD <= 64).
        const kernel_set: *std.os.linux.sigset_t = @ptrCast(set);
        std.os.linux.sigaddset(kernel_set, sig);
    } else {
        // macOS/BSD: sigset_t is u32, signal bit = 1 << (sig - 1)
        set.* |= @as(u32, 1) << @intCast(@intFromEnum(sig) - 1);
    }
}

// ── Tests ──────────────────────────────────────────────────────────────

// The tests below are portable: wake channels use wake_pair (pipe2 on posix,
// loopback UDP socketpair on windows), so they exercise the kqueue/epoll and
// WSAPoll backends from one source. Windows-specific bridge/reaper scenarios
// live in src/test/event_loop_harness.zig (phase-2 gate).

// Regression fixtures are kept here so process-bridge teardown has no external
// helper executable or environment mutation. Windows receipts are compile-only
// on the Mac; these tests must also be run on Windows to establish behavior.
extern "kernel32" fn Sleep(dwMilliseconds: win.DWORD) callconv(.winapi) void;

fn bridgeTestInit(fd: win.HANDLE) Bridge {
    return .{ .fd = fd, .kind = .pipe_bytes, .alloc = std.testing.allocator, .wake_w = win.INVALID_HANDLE_VALUE };
}

test "c05b-r7 bridge wake detach waits for a sender using the socket" {
    if (!is_windows) return error.SkipZigTest;
    const pair = try wake_pair.make();
    defer wake_pair.close(pair[0]);
    defer wake_pair.close(pair[1]);
    var b = bridgeTestInit(INVALID_FD);
    b.wake_w = pair[1];
    const Gate = struct {
        b: *Bridge,
        entered: win.HANDLE,
        release: win.HANDLE,
        detached: win.HANDLE,
        fn signal(s: *@This(), fd: posix.fd_t) void {
            _ = SetEvent(s.entered);
            _ = WaitForSingleObject(s.release, 3000);
            wake_pair.signal(fd);
        }
        fn send(s: *@This()) void {
            s.b.signalWakeWith(s);
        }
        fn detach(s: *@This()) void {
            s.b.detachWake();
            _ = SetEvent(s.detached);
        }
    };
    const access = SYNCHRONIZE | EVENT_MODIFY_STATE;
    var gate: Gate = .{
        .b = &b,
        .entered = CreateEventExW(null, null, 0, access) orelse return error.EventCreateFailed,
        .release = CreateEventExW(null, null, 0, access) orelse return error.EventCreateFailed,
        .detached = CreateEventExW(null, null, 0, access) orelse return error.EventCreateFailed,
    };
    defer win.CloseHandle(gate.entered);
    defer win.CloseHandle(gate.release);
    defer win.CloseHandle(gate.detached);
    const sender = try std.Thread.spawn(.{}, Gate.send, .{&gate});
    defer sender.join();
    defer _ = SetEvent(gate.release);
    try std.testing.expectEqual(WAIT_OBJECT_0, WaitForSingleObject(gate.entered, 3000));
    const detacher = try std.Thread.spawn(.{}, Gate.detach, .{&gate});
    defer detacher.join();
    // detach is the permission to close/reuse the socket. It must not return
    // while a sender still holds a snapshot which it will use afterward.
    const before_release = WaitForSingleObject(gate.detached, 100);
    _ = SetEvent(gate.release);
    try std.testing.expectEqual(WAIT_TIMEOUT, before_release);
    try std.testing.expectEqual(WAIT_OBJECT_0, WaitForSingleObject(gate.detached, 3000));
}

test "c05b-r7 repeated unsettled unregister has a process wide admission bound" {
    if (!is_windows) return error.SkipZigTest;
    var kept: [65]*Bridge = undefined;
    var count: usize = 0;
    defer for (kept[0..count]) |b| b.destroy(); // synthetic: no kernel read exists
    // Separate loop instances must share the bound. Their wake sockets can
    // disappear after unregister, so orphaned readers must also detach there.
    for (0..64) |_| {
        var el = try EventLoop.init();
        defer el.deinit();
        const b = try Bridge.create(INVALID_FD, .pipe_bytes, el.wake_w);
        kept[count] = b;
        count += 1;
        b.unsettled.store(true, .release);
        b.pending_read.store(true, .release);
        el.win.bridges[0] = b;
        try std.testing.expectError(error.BridgeReadUnsettled, el.unregister(INVALID_FD));
        try std.testing.expectEqual(INVALID_FD, b.wake_w);
    }
    const extra = Bridge.create(INVALID_FD, .pipe_bytes, INVALID_FD);
    if (extra) |b| {
        kept[count] = b;
        count += 1;
        return error.TestExpectedError;
    } else |err| try std.testing.expectEqual(error.BridgeCapacityExhausted, err);
}

// Drive the real Io.Mutex at its contended wait boundary. A cancellable
// acquisition fails while the owner still holds the mutex; an uncancelable
// acquisition resumes only after the owner publishes its state and releases.
const MutexCancelTest = struct {
    mu: *std.Io.Mutex,
    bridge: ?*Bridge = null,
    publish: enum { none, bytes, eof, records } = .none,

    fn io(s: *MutexCancelTest, vt: *std.Io.VTable) std.Io {
        vt.futexWait = wait;
        vt.futexWaitUncancelable = waitUncancelable;
        vt.futexWake = wake;
        return .{ .userdata = s, .vtable = vt };
    }

    fn wait(_: ?*anyopaque, _: *const u32, _: u32, _: std.Io.Timeout) std.Io.Cancelable!void {
        return error.Canceled;
    }

    fn waitUncancelable(ctx: ?*anyopaque, _: *const u32, _: u32) void {
        const s: *MutexCancelTest = @ptrCast(@alignCast(ctx.?));
        switch (s.publish) {
            .none => {},
            .bytes => s.bridge.?.bytes.appendAssumeCapacity('x'),
            .eof => s.bridge.?.eof.store(true, .release),
            .records => s.bridge.?.records.appendAssumeCapacity(.{
                .event_type = console_event_focus,
                .event = .{ .raw = @splat(0) },
            }),
        }
        s.mu.unlock(std.testing.io);
    }

    fn wake(_: ?*anyopaque, _: *const u32, _: u32) void {}
};

test "c05b-r6 mutex cancellation: pending check waits for the queue owner" {
    if (!is_windows) return error.SkipZigTest;
    iog.init(std.testing.io);
    var b = bridgeTestInit(win.INVALID_HANDLE_VALUE);
    defer b.deinitQueue();
    try b.bytes.ensureTotalCapacity(b.alloc, 1);
    try std.testing.expect(b.mu.tryLock());
    var fixture: MutexCancelTest = .{ .mu = &b.mu, .bridge = &b, .publish = .bytes };
    const original = iog.get();
    var vt = original.vtable.*;
    iog.init(fixture.io(&vt));
    defer iog.init(original);
    // Ignoring Canceled sees an empty queue before its owner publishes 'x'.
    try std.testing.expect(b.hasPending());
}

test "c05b-r6 mutex cancellation: readiness waits for the terminal publisher" {
    if (!is_windows) return error.SkipZigTest;
    iog.init(std.testing.io);
    var b = bridgeTestInit(win.INVALID_HANDLE_VALUE);
    try std.testing.expect(b.mu.tryLock());
    var fixture: MutexCancelTest = .{ .mu = &b.mu, .bridge = &b, .publish = .eof };
    const original = iog.get();
    var vt = original.vtable.*;
    iog.init(fixture.io(&vt));
    defer iog.init(original);
    try std.testing.expect(b.takeReadable());
    try std.testing.expect(!b.takeReadable());
}

test "c05b-r6 mutex cancellation: console drain waits for queued records" {
    if (!is_windows) return error.SkipZigTest;
    iog.init(std.testing.io);
    var el = try EventLoop.init();
    defer el.deinit();
    var b = bridgeTestInit(win.INVALID_HANDLE_VALUE);
    defer b.deinitQueue();
    try b.records.ensureTotalCapacity(b.alloc, 1);
    el.win.bridges[0] = &b;
    defer el.win.bridges[0] = null;
    try std.testing.expect(b.mu.tryLock());
    var fixture: MutexCancelTest = .{ .mu = &b.mu, .bridge = &b, .publish = .records };
    const original = iog.get();
    var vt = original.vtable.*;
    iog.init(fixture.io(&vt));
    defer iog.init(original);
    var out: [1]ConsoleInputRecord = undefined;
    try std.testing.expectEqual(@as(usize, 1), el.bridgeTakeConsoleRecords(b.fd, &out));
    try std.testing.expectEqual(console_event_focus, out[0].event_type);
    try std.testing.expectEqual(@as(usize, 0), el.bridgeTakeConsoleRecords(b.fd, &out));
}

test "c05b-r6 mutex cancellation: watchChild propagates cancellation without changing the registry" {
    if (!is_windows) return error.SkipZigTest;
    iog.init(std.testing.io);
    var el = try EventLoop.init();
    defer el.deinit();
    const event = CreateEventExW(null, null, 0, SYNCHRONIZE | EVENT_MODIFY_STATE) orelse return error.EventCreateFailed;
    defer win.CloseHandle(event);
    var r: Reaper = .{ .loop = &el, .wake_event = event };
    el.win.reaper = &r;
    defer el.win.reaper = null;
    try std.testing.expect(r.mu.tryLock());
    var fixture: MutexCancelTest = .{ .mu = &r.mu };
    const original = iog.get();
    var vt = original.vtable.*;
    iog.init(fixture.io(&vt));
    defer iog.init(original);
    try std.testing.expectError(error.Canceled, el.watchChild(win.INVALID_HANDLE_VALUE));
    try std.testing.expectEqual(@as(usize, 0), r.handle_count);
    // Cancellation must not release the registry owner's mutex.
    try std.testing.expect(!r.mu.tryLock());
    r.mu.unlock(original);
}

fn bridgeTestWaitPending(b: *Bridge) !void {
    const start = GetTickCount64();
    while (!b.pending_read.load(.acquire)) {
        if (b.eof.load(.acquire) or b.failed.load(.acquire)) return error.ReaderEndedBeforePending;
        if (GetTickCount64() - start >= 1000) return error.ReaderNeverStarted;
        Sleep(1);
    }
}

test "c05b-r2 process bridge: NOT_FOUND and IO_INCOMPLETE retain overlapped ownership until terminal" {
    if (!is_windows) return error.SkipZigTest;
    const Script = struct {
        b: *Bridge,
        terminal: Bridge.ReadPoll,
        polls: usize = 0,
        cancels: usize = 0,
        waits: usize = 0,

        fn cancelOverlapped(s: *@This(), _: win.HANDLE, ov: *OVERLAPPED) !void {
            try std.testing.expect(ov == &s.b.ov and s.b.pending_read.load(.acquire));
            s.cancels += 1;
            // No matching IRP is NOT a terminal completion receipt.
            try Bridge.checkCancelError(.NOT_FOUND, error.BridgeCancelIoFailed);
        }
        fn pollRead(s: *@This(), _: win.HANDLE, _: *OVERLAPPED) !Bridge.ReadPoll {
            try std.testing.expect(s.b.pending_read.load(.acquire));
            s.polls += 1;
            return if (s.polls <= 2) .pending else s.terminal;
        }
        fn waitRead(s: *@This(), _: win.HANDLE, _: win.DWORD) !void {
            try std.testing.expect(s.b.pending_read.load(.acquire));
            s.waits += 1;
        }
    };
    // Cancellation can lose to success or EOF as well as finish aborted.
    for ([_]Bridge.ReadPoll{ .aborted, .{ .bytes = 7 }, .eof }) |terminal| {
        var b = bridgeTestInit(win.INVALID_HANDLE_VALUE);
        b.stop.store(true, .release);
        b.pending_read.store(true, .release);
        var script = Script{ .b = &b, .terminal = terminal };
        const result = try b.awaitOverlapped(&script);
        switch (terminal) {
            .aborted => try std.testing.expect(result == null),
            .bytes => |n| try std.testing.expectEqual(n, result.?),
            .eof => try std.testing.expectEqual(@as(usize, 0), result.?),
            .pending => unreachable,
        }
        try std.testing.expectEqual(@as(usize, 3), script.cancels);
        try std.testing.expectEqual(@as(usize, 2), script.waits);
        // Only the issuing frame may clear this, after terminal reaping.
        try std.testing.expect(b.pending_read.load(.acquire));
    }
}

test "c05b-r2 process bridge: stop retries cancellation across the cancel-before-read race" {
    if (!is_windows) return error.SkipZigTest;
    const Script = struct {
        b: *Bridge,
        now: u64 = 0,
        sync_cancels: usize = 0,
        ov_cancels: usize = 0,
        done: bool = false,

        fn nowMs(s: *@This()) u64 {
            return s.now;
        }
        fn threadDone(s: *@This(), _: win.HANDLE, ms: win.DWORD) !bool {
            if (ms != 0) {
                s.now += ms;
                // First cancellation ran before ReadFile was issued.
                if (s.sync_cancels == 1) s.b.pending_read.store(true, .release);
                if (s.sync_cancels >= 2) {
                    s.b.pending_read.store(false, .release);
                    s.done = true;
                }
            }
            return s.done;
        }
        fn cancelSync(s: *@This(), _: win.HANDLE) !void {
            s.sync_cancels += 1;
            try Bridge.checkCancelError(.NOT_FOUND, error.BridgeCancelSyncFailed);
        }
        fn cancelOverlapped(s: *@This(), _: win.HANDLE, _: *OVERLAPPED) !void {
            s.ov_cancels += 1;
            try Bridge.checkCancelError(.NOT_FOUND, error.BridgeCancelIoFailed);
        }
    };
    var b = bridgeTestInit(win.INVALID_HANDLE_VALUE);
    b.stop.store(true, .release);
    var script = Script{ .b = &b };
    try b.awaitReader(win.INVALID_HANDLE_VALUE, &script);
    try std.testing.expect(script.done);
    try std.testing.expectEqual(@as(usize, 2), script.sync_cancels);
    try std.testing.expectEqual(@as(usize, 1), script.ov_cancels);
}

test "c05b-r2 process bridge: cancellation errors and deadline cannot retire live state" {
    if (!is_windows) return error.SkipZigTest;
    try Bridge.checkCancelError(.NOT_FOUND, error.BridgeCancelIoFailed);
    try std.testing.expectError(error.BridgeCancelIoFailed, Bridge.checkCancelError(.ACCESS_DENIED, error.BridgeCancelIoFailed));
    try std.testing.expectError(error.BridgeCancelSyncFailed, Bridge.checkCancelError(.INVALID_HANDLE, error.BridgeCancelSyncFailed));
    const Script = struct {
        now: u64 = 0,
        fail_cancel: bool = false,
        fail_sync: bool = false,
        fail_wait: bool = false,
        fail_read_wait: bool = false,
        fail_completion: bool = false,
        fn nowMs(s: *@This()) u64 {
            return s.now;
        }
        fn threadDone(s: *@This(), _: win.HANDLE, ms: win.DWORD) !bool {
            if (s.fail_wait) return error.BridgeWaitFailed;
            s.now += ms;
            return false;
        }
        fn cancelSync(s: *@This(), _: win.HANDLE) !void {
            if (s.fail_sync) return error.BridgeCancelSyncFailed;
        }
        fn cancelOverlapped(s: *@This(), _: win.HANDLE, _: *OVERLAPPED) !void {
            if (s.fail_cancel) return error.BridgeCancelIoFailed;
        }
        fn pollRead(s: *@This(), _: win.HANDLE, _: *OVERLAPPED) !Bridge.ReadPoll {
            if (s.fail_completion) return error.BridgeCompletionFailed;
            return .pending;
        }
        fn waitRead(s: *@This(), _: win.HANDLE, _: win.DWORD) !void {
            if (s.fail_read_wait) return error.BridgeReadWaitFailed;
        }
    };
    var b = bridgeTestInit(win.INVALID_HANDLE_VALUE);
    b.stop.store(true, .release);
    b.pending_read.store(true, .release);
    var script = Script{};
    try std.testing.expectError(error.BridgeStopTimedOut, b.awaitReader(win.INVALID_HANDLE_VALUE, &script));
    try std.testing.expect(b.pending_read.load(.acquire));
    script = .{ .fail_cancel = true };
    try std.testing.expectError(error.BridgeCancelIoFailed, b.awaitReader(win.INVALID_HANDLE_VALUE, &script));
    try std.testing.expect(b.pending_read.load(.acquire));
    try std.testing.expectError(error.BridgeCancelIoFailed, b.awaitOverlapped(&script));
    try std.testing.expect(b.pending_read.load(.acquire));
    script = .{ .fail_sync = true };
    try std.testing.expectError(error.BridgeCancelSyncFailed, b.awaitReader(win.INVALID_HANDLE_VALUE, &script));
    try std.testing.expect(b.pending_read.load(.acquire));
    script = .{ .fail_wait = true };
    try std.testing.expectError(error.BridgeWaitFailed, b.awaitReader(win.INVALID_HANDLE_VALUE, &script));
    try std.testing.expect(b.pending_read.load(.acquire));
    script = .{ .fail_read_wait = true };
    try std.testing.expectError(error.BridgeReadWaitFailed, b.awaitOverlapped(&script));
    try std.testing.expect(b.pending_read.load(.acquire));
    script = .{ .fail_completion = true };
    try std.testing.expectError(error.BridgeCompletionFailed, b.awaitOverlapped(&script));
    try std.testing.expect(b.pending_read.load(.acquire));
}

test "c05b-r2 process bridge: synchronous quiet reader has a bounded checked join" {
    if (!is_windows) return error.SkipZigTest;
    var rd: win.HANDLE = undefined;
    var wr: win.HANDLE = undefined;
    if (!CreatePipe(&rd, &wr, null, 0).toBool()) return error.CreatePipeFailed;
    defer win.CloseHandle(rd);
    defer win.CloseHandle(wr); // deliberately open until AFTER reader teardown
    var b = bridgeTestInit(rd);
    b.sync_mode = true; // publish before starting the reader: no data race
    b.thread = try std.Thread.spawn(.{}, Bridge.threadMain, .{&b});
    defer b.stopBridge() catch @panic("synchronous test reader cleanup failed");
    try bridgeTestWaitPending(&b);
    const start = GetTickCount64();
    try b.stopBridge();
    try std.testing.expect(GetTickCount64() - start < 1000);
    try std.testing.expect(b.thread == null and !b.pending_read.load(.acquire));
}

test "c05b-r2 process bridge: immediate unregister closes a quiet reader without handle leaks" {
    if (!is_windows) return error.SkipZigTest;
    var el = try EventLoop.init();
    defer el.deinit();
    const before = try processHandleCount();
    // Two lifecycle checks, not a scheduling/stress loop. The scripted test
    // above deterministically forces the late-start cancellation race.
    for (0..2) |_| {
        var rd: win.HANDLE = undefined;
        var wr: win.HANDLE = undefined;
        if (!CreatePipe(&rd, &wr, null, 0).toBool()) return error.CreatePipeFailed;
        defer win.CloseHandle(rd);
        defer win.CloseHandle(wr);
        const start = GetTickCount64();
        try el.register(rd, .read);
        try el.unregister(rd); // writer is still quiet and open
        try std.testing.expect(GetTickCount64() - start < 1000);
    }
    try std.testing.expectEqual(before, try processHandleCount());
}

test "c05b-r2 process bridge: overlapped quiet pipe unregister and deinit wait for terminal completion" {
    if (!is_windows) return error.SkipZigTest;
    for ([_]bool{ false, true }) |use_deinit| {
        var child = try std.process.spawn(iog.get(), .{
            .argv = &.{ "powershell.exe", "-NoProfile", "-NonInteractive", "-Command", "Start-Sleep -Seconds 10" },
            .stdin = .ignore,
            .stdout = .pipe, // Zig Child uses FILE_FLAG_OVERLAPPED on Windows.
            .stderr = .ignore,
        });
        defer child.kill(iog.get());
        const out = child.stdout orelse return error.MissingStdout;
        child.stdout = null;
        defer out.close(iog.get());
        var el = try EventLoop.init();
        var live = true;
        defer if (live) el.deinit();
        try el.register(out.handle, .read);
        const b = el.winBridge(out.handle).?;
        try bridgeTestWaitPending(b);
        const start = GetTickCount64();
        if (use_deinit) {
            el.deinit();
            live = false;
        } else {
            try el.unregister(out.handle);
        }
        try std.testing.expect(GetTickCount64() - start < 1000);
    }
}

test "c05b-r2 process bridge: exited child with quiet inherited writer cannot hang teardown" {
    if (!is_windows) return error.SkipZigTest;
    // cmd exits immediately; its background descendant inherits stdout and
    // stays quiet for ten seconds. No fixture file or environment override.
    var child = try std.process.spawn(iog.get(), .{
        .argv = &.{ "cmd.exe", "/d", "/c", "start", "/b", "powershell.exe", "-NoProfile", "-NonInteractive", "-Command", "Start-Sleep", "-Seconds", "10" },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    defer child.kill(iog.get());
    const out = child.stdout orelse return error.MissingStdout;
    child.stdout = null;
    defer out.close(iog.get());
    switch (try child.wait(iog.get())) {
        .exited => |code| try std.testing.expectEqual(@as(u8, 0), code),
        else => return error.FixtureChildFailed,
    }
    var el = try EventLoop.init();
    var live = true;
    defer if (live) el.deinit();
    try el.register(out.handle, .read);
    const b = el.winBridge(out.handle).?;
    try bridgeTestWaitPending(b);
    Sleep(100); // Pi's quiet grace; inherited writer must still prevent EOF.
    try std.testing.expect(!b.eof.load(.acquire) and !b.failed.load(.acquire));
    const start = GetTickCount64();
    el.deinit();
    live = false;
    try std.testing.expect(GetTickCount64() - start < 1000);
}

test "c05b-r5 process bridge: a read that cannot be proven finished fails the bridge with a named cause, not a panic" {
    if (!is_windows) return error.SkipZigTest;
    // Review 2 Q4: awaitOverlapped failed inside the reader thread and the answer was std.debug.panic.
    const Script = struct {
        fn cancelOverlapped(_: *@This(), _: win.HANDLE, _: *OVERLAPPED) !void {}
        fn pollRead(_: *@This(), _: win.HANDLE, _: *OVERLAPPED) !Bridge.ReadPoll {
            return error.BridgeCompletionFailed;
        }
        fn waitRead(_: *@This(), _: win.HANDLE, _: win.DWORD) !void {}
    };
    var b = bridgeTestInit(win.INVALID_HANDLE_VALUE);
    b.pending_read.store(true, .release);
    var script: Script = .{};
    const settled = b.settleRead(&script);
    var buf: [8]u8 = undefined;
    const read = if (b.readQueued(&buf)) |_| "read" else |err| @errorName(err);
    var report: [200]u8 = undefined;
    const text = try std.fmt.bufPrint(&report, "settled={} failed={} unsettled={} pending_read={} bridgeRead={s} cause={s}", .{
        settled != null,               b.failed.load(.acquire), b.unsettled.load(.acquire),
        b.pending_read.load(.acquire), read,                    @errorName(b.failureCause() orelse error.None),
    });
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "settled=false failed=true unsettled=true pending_read=true bridgeRead=BridgeFailed cause=BridgeCompletionFailed"
    ).expectEqual(text);
}

test "c05b-r5 process bridge: a stop that times out is a named error, keeps the bridge registered and can be retried" {
    if (!is_windows) return error.SkipZigTest;
    // Review 2 Q4: a bridge that did not stop within bridge_stop_timeout_ms crashed the process in unregister.
    const Script = struct {
        now: u64 = 0,
        fn nowMs(s: *@This()) u64 {
            return s.now;
        }
        fn threadDone(s: *@This(), _: win.HANDLE, ms: win.DWORD) !bool {
            s.now += ms;
            return false; // the reader never exits
        }
        fn cancelSync(_: *@This(), _: win.HANDLE) !void {}
        fn cancelOverlapped(_: *@This(), _: win.HANDLE, _: *OVERLAPPED) !void {}
    };
    var rd: win.HANDLE = undefined;
    var wr: win.HANDLE = undefined;
    if (!CreatePipe(&rd, &wr, null, 0).toBool()) return error.CreatePipeFailed;
    defer win.CloseHandle(rd);
    defer win.CloseHandle(wr);
    var el = try EventLoop.init();
    defer el.deinit();
    try el.register(rd, .read);
    try bridgeTestWaitPending(el.winBridge(rd).?);
    var script: Script = .{};
    const first = if (el.winRemoveBridgeWith(rd, &script)) |_| "removed" else |err| @errorName(err);
    const still_registered = el.winBridge(rd) != null;
    // The real stop still works afterwards: the failed one left thread, queue and ov untouched.
    try el.unregister(rd);
    var report: [160]u8 = undefined;
    const text = try std.fmt.bufPrint(&report, "first={s} registered_after_failure={} registered_after_retry={}", .{
        first, still_registered, el.winBridge(rd) != null,
    });
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "first=BridgeStopTimedOut registered_after_failure=true registered_after_retry=false"
    ).expectEqual(text);
}

test "c05b-r5 process bridge: unregister never frees a bridge whose read was not proven finished" {
    if (!is_windows) return error.SkipZigTest;
    var rd: win.HANDLE = undefined;
    var wr: win.HANDLE = undefined;
    if (!CreatePipe(&rd, &wr, null, 0).toBool()) return error.CreatePipeFailed;
    defer win.CloseHandle(rd);
    defer win.CloseHandle(wr);
    var el = try EventLoop.init();
    defer el.deinit();
    // The bridge as a reader leaves it after settleRead failed: exited, unsettled, pending_read still set.
    const alloc = std.heap.c_allocator;
    const b = try alloc.create(Bridge);
    b.* = .{ .fd = rd, .kind = .pipe_bytes, .alloc = alloc, .wake_w = el.wake_w };
    b.unsettled.store(true, .release);
    b.pending_read.store(true, .release);
    el.win.bridges[0] = b;
    const result = if (el.unregister(rd)) |_| "unregistered" else |err| @errorName(err);
    var report: [160]u8 = undefined;
    const text = try std.fmt.bufPrint(&report, "unregister={s} registered_after={} still_unsettled={}", .{
        result, el.winBridge(rd) != null, b.unsettled.load(.acquire),
    });
    try (@import("ohsnap"){}).snap(@src(),
        \\[]u8
        \\  "unregister=BridgeReadUnsettled registered_after=false still_unsettled=true"
    ).expectEqual(text);
    alloc.destroy(b); // the product keeps it for good; this test owns it
}

test "windows reaper: WAIT_FAILED surfaces as ReaperWaitFailed instead of going quiet" {
    if (!is_windows) return error.SkipZigTest;
    var el = try EventLoop.init();
    defer el.deinit();
    try el.winStartReaper();
    // A handle the reaper is not allowed to wait on makes
    // WaitForMultipleObjectsEx fail (ERROR_ACCESS_DENIED). The handle stays
    // OPEN on purpose: a closed handle's value can be recycled by another
    // live handle, and then the wait succeeds, the reaper never fails, and
    // this test times out. That is why it passed on its own and failed in
    // the full suite, where handles are created and destroyed constantly.
    const stale = CreateEventExW(null, null, 0, EVENT_MODIFY_STATE) orelse return error.EventCreateFailed;
    defer win.CloseHandle(stale);
    try el.watchChild(stale);
    var buf: [max_events]Event = undefined;
    // The reaper thread notices the stale handle on its own schedule: the
    // loop can wake on the wake event and return before the failure has been
    // recorded. Wait for the failure, not for the first wait.
    var waited_ms: u64 = 0;
    while (waited_ms < 5000) : (waited_ms += 10) {
        const res = el.wait(10, &buf);
        if (res) |_| {
            continue;
        } else |err| {
            if (err == error.ReaperWaitFailed) return;
            return err;
        }
    }
    return error.TestUnexpectedResult;
}

extern "kernel32" fn CreatePipe(hReadPipe: *win.HANDLE, hWritePipe: *win.HANDLE, lpPipeAttributes: ?*anyopaque, nSize: win.DWORD) callconv(.winapi) win.BOOL;
extern "kernel32" fn GetProcessHandleCount(hProcess: win.HANDLE, pdwHandleCount: *win.DWORD) callconv(.winapi) win.BOOL;
extern "kernel32" fn GetCurrentProcess() callconv(.winapi) win.HANDLE;

fn processHandleCount() !win.DWORD {
    var n: win.DWORD = 0;
    if (!GetProcessHandleCount(GetCurrentProcess(), &n).toBool()) return error.HandleCountFailed;
    return n;
}

test "bridged pipe EOF is reported once, then auto-cleared" {
    if (is_windows) {
        var rd: win.HANDLE = undefined;
        var wr: win.HANDLE = undefined;
        if (!CreatePipe(&rd, &wr, null, 0).toBool()) return error.CreatePipeFailed;
        win.CloseHandle(wr); // no writer left, so the first read is EOF
        var el = try EventLoop.init();
        defer el.deinit();
        try el.register(rd, .read);
        var ev_buf: [max_events]Event = undefined;
        const first = try el.wait(1000, &ev_buf);
        try std.testing.expectEqual(@as(usize, 1), first.len);
        try std.testing.expect(first[0].fd == rd and first[0].readable);
        var tmp: [8]u8 = undefined;
        try std.testing.expectEqual(@as(usize, 0), try el.bridgeRead(rd, &tmp));
        // Auto-clear: the EOF is not reported again, so an idle loop blocks
        // instead of returning the same readiness forever.
        const second = try el.wait(0, &ev_buf);
        try std.testing.expectEqual(@as(usize, 0), second.len);
        try el.unregister(rd);
        win.CloseHandle(rd);
    } else {
        return error.SkipZigTest;
    }
}

test "bridged pipe and wake handles are released by unregister and deinit" {
    if (is_windows) {
        // Warm-up: the first loop and Io use may open process-wide handles once.
        {
            var warm = try EventLoop.init();
            warm.deinit();
        }
        const before = try processHandleCount();
        {
            var rd: win.HANDLE = undefined;
            var wr: win.HANDLE = undefined;
            if (!CreatePipe(&rd, &wr, null, 0).toBool()) return error.CreatePipeFailed;
            win.CloseHandle(wr);
            var el = try EventLoop.init();
            try el.register(rd, .read);
            var ev_buf: [max_events]Event = undefined;
            _ = try el.wait(1000, &ev_buf);
            try el.unregister(rd);
            el.deinit();
            win.CloseHandle(rd);
        }
        try std.testing.expectEqual(before, try processHandleCount());
    } else {
        return error.SkipZigTest;
    }
}

test "register pipe, write, wait returns ready" {
    var el = try EventLoop.init();
    defer el.deinit();

    const pair = try wake_pair.make();
    defer {
        wake_pair.close(pair[0]);
        wake_pair.close(pair[1]);
    }

    try el.register(pair[0], .read);

    // Signal the write end so the read end becomes ready.
    wake_pair.signal(pair[1]);

    var buf: [max_events]Event = undefined;
    const events = try el.wait(1000, &buf);
    try std.testing.expect(events.len >= 1);
    try std.testing.expectEqual(pair[0], events[0].fd);
    try std.testing.expect(events[0].readable);
}

test "pipe EOF after its data was drained is reported readable, not as an event to ignore (S1)" {
    // Windows reports a pipe's EOF as read readiness (FD_READ/POLLIN) and kqueue reports it through
    // EVFILT_READ; only the epoll backend has a separate EPOLLHUP that a waiter must translate.
    if (is_windows) return error.SkipZigTest;
    var el = try EventLoop.init();
    defer el.deinit();

    const pair = try wake_pair.make(); // pipe2(NONBLOCK|CLOEXEC) on POSIX
    defer wake_pair.close(pair[0]);
    try el.register(pair[0], .read);
    // No bytes are ever written, so the close is the only readiness the kernel can report.
    wake_pair.close(pair[1]);

    var buf: [max_events]Event = undefined;
    const events = try el.wait(1000, &buf);
    try std.testing.expectEqual(@as(usize, 1), events.len);
    try std.testing.expectEqual(pair[0], events[0].fd);
    // Before the fix the event carried EPOLLHUP but readable == false, so a loop that waits for
    // readable (the native bash run loop) never read, never saw EOF and re-entered wait forever:
    // the level-triggered HUP made epoll_wait return immediately, 99% CPU, no children left.
    try std.testing.expect(events[0].readable);
    var byte: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), try posix.read(pair[0], &byte));
}

test "wait times out with no events" {
    var el = try EventLoop.init();
    defer el.deinit();

    var buf: [max_events]Event = undefined;
    const events = try el.wait(0, &buf);
    try std.testing.expectEqual(@as(usize, 0), events.len);
}

test "UXJ-epoll rejects a closed descriptor" {
    if (!is_epoll) return error.SkipZigTest;
    var events: [1]std.os.linux.epoll_event = undefined;
    try std.testing.expectError(error.BadFd, epollWait(-1, &events, 0));
}

test "UXJ-epoll resize signals preserve the original wait deadline" {
    if (!is_epoll) return error.SkipZigTest;
    const linux = std.os.linux;
    const Signals = struct {
        var received: std.atomic.Value(bool) = .init(false);
        fn handle(_: posix.SIG) callconv(.c) void {
            received.store(true, .release);
        }
        fn run(tid: linux.pid_t, finished: *std.atomic.Value(bool)) void {
            defer finished.store(true, .release);
            for (0..40) |_| {
                iog.sleepNs(10 * std.time.ns_per_ms) catch return;
                if (linux.errno(linux.tgkill(linux.getpid(), tid, .WINCH)) != .SUCCESS) return;
            }
        }
    };
    var el = try EventLoop.init();
    defer el.deinit();
    const action: posix.Sigaction = .{
        .handler = .{ .handler = Signals.handle },
        .mask = std.mem.zeroes(posix.sigset_t),
        .flags = 0,
    };
    var previous: posix.Sigaction = undefined;
    posix.sigaction(.WINCH, &action, &previous);
    defer posix.sigaction(.WINCH, &previous, null);
    Signals.received.store(false, .release);
    var finished: std.atomic.Value(bool) = .init(false);
    const sender = try std.Thread.spawn(.{}, Signals.run, .{ linux.gettid(), &finished });
    defer sender.join();
    var events: [max_events]Event = undefined;
    const begin = std.Io.Clock.now(.awake, iog.get());
    try std.testing.expectEqual(@as(usize, 0), (try el.wait(120, &events)).len);
    try std.testing.expect(begin.durationTo(std.Io.Clock.now(.awake, iog.get())).toMilliseconds() >= 120);
    try std.testing.expect(Signals.received.load(.acquire));
    try std.testing.expect(!finished.load(.acquire));
}

test "wake interrupts blocking wait" {
    var el = try EventLoop.init();
    defer el.deinit();

    // Spawn thread that wakes after short delay.
    var sleep_err: ?anyerror = null;
    const t = try std.Thread.spawn(.{}, struct {
        fn run(loop: *EventLoop, err_out: *?anyerror) void {
            iog.get().sleep(.{ .nanoseconds = 10 * std.time.ns_per_ms }, .awake) catch |err| {
                err_out.* = err;
            };
            loop.wake();
        }
    }.run, .{ &el, &sleep_err });

    var buf: [max_events]Event = undefined;
    // Should return quickly (wake consumed internally), no user events.
    const events = try el.wait(5000, &buf);
    try std.testing.expectEqual(@as(usize, 0), events.len);
    t.join();
    if (sleep_err) |err| return err;
}

test "unregister removes fd" {
    var el = try EventLoop.init();
    defer el.deinit();

    const pair = try wake_pair.make();
    defer {
        wake_pair.close(pair[0]);
        wake_pair.close(pair[1]);
    }

    try el.register(pair[0], .read);
    try el.unregister(pair[0]);

    // Signal the pipe — should NOT appear in events since unregistered.
    wake_pair.signal(pair[1]);

    var buf: [max_events]Event = undefined;
    const events = try el.wait(0, &buf);
    try std.testing.expectEqual(@as(usize, 0), events.len);
}

test "multiple fds" {
    var el = try EventLoop.init();
    defer el.deinit();

    const p1 = try wake_pair.make();
    defer {
        wake_pair.close(p1[0]);
        wake_pair.close(p1[1]);
    }
    const p2 = try wake_pair.make();
    defer {
        wake_pair.close(p2[0]);
        wake_pair.close(p2[1]);
    }

    try el.register(p1[0], .read);
    try el.register(p2[0], .read);

    wake_pair.signal(p1[1]);
    wake_pair.signal(p2[1]);

    var buf: [max_events]Event = undefined;
    const events = try el.wait(1000, &buf);
    try std.testing.expectEqual(@as(usize, 2), events.len);

    // Both fds should be present (order not guaranteed).
    var saw_p1 = false;
    var saw_p2 = false;
    for (events) |ev| {
        if (ev.fd == p1[0]) saw_p1 = true;
        if (ev.fd == p2[0]) saw_p2 = true;
    }
    try std.testing.expect(saw_p1);
    try std.testing.expect(saw_p2);
}

test "timer fires after delay" {
    var el = try EventLoop.init();
    defer el.deinit();

    const tid = try el.addTimer(50); // 50ms

    var buf: [max_events]Event = undefined;
    const events = try el.wait(2000, &buf); // wait up to 2s
    try std.testing.expect(events.len >= 1);
    try std.testing.expectEqual(tid, events[0].timer_id.?);
    try std.testing.expect(events[0].fd == INVALID_FD);
}

test "a short timer fires within the one wait its deadline cut short" {
    // On Windows the poll's timeout runs on the system timer tick and timers
    // on the performance counter, so the poll can end just before the timer
    // is due. That wait gave back no event ("timer fires after delay" failed
    // on a CI runner); the timer must still come back from this one call.
    var el = try EventLoop.init();
    defer el.deinit();
    var buf: [max_events]Event = undefined;
    var delay: u32 = 1;
    while (delay <= 20) : (delay += 1) {
        const tid = try el.addTimer(delay);
        const events = try el.wait(2000, &buf);
        try std.testing.expect(events.len >= 1);
        try std.testing.expectEqual(tid, events[0].timer_id.?);
    }
}

test "cancelled timer does not fire" {
    var el = try EventLoop.init();
    defer el.deinit();

    const tid = try el.addTimer(5000); // 5s — won't fire in time
    _ = tid;
    el.cancelTimer(0);

    var buf: [max_events]Event = undefined;
    const events = try el.wait(100, &buf); // 100ms — timer was cancelled
    // Should get 0 events (timer cancelled, nothing else registered)
    try std.testing.expectEqual(@as(usize, 0), events.len);
}

/// A probe that fails the way a broken descriptor does: the WSAPoll call
/// returns an error that is not WSAENOTSOCK.
fn winProbeAlwaysTimedOut(fd: posix.fd_t) SocketProbe {
    _ = fd;
    return .{ .failed = error.TimedOut };
}

test "windows socket probe: only WSAENOTSOCK means not a socket" {
    if (is_windows) {
        try std.testing.expectEqual(SocketProbe.socket, winClassifyProbe(0, 0));
        try std.testing.expectEqual(SocketProbe.not_socket, winClassifyProbe(-1, win_poll.WSA.ENOTSOCK));
        try std.testing.expectEqual(SocketProbe{ .failed = error.BadFd }, winClassifyProbe(-1, win_poll.WSA.EBADF));
        try std.testing.expectEqual(SocketProbe{ .failed = error.TimedOut }, winClassifyProbe(-1, win_poll.WSA.ETIMEDOUT));
        try std.testing.expectEqual(SocketProbe{ .failed = error.Unexpected }, winClassifyProbe(-1, 4242));
    } else {
        return error.SkipZigTest;
    }
}

test "windows register: a probe failure that is not BadFd surfaces and is not bridged" {
    if (is_windows) {
        var el = try EventLoop.init();
        defer el.deinit();
        el.win.probe = &winProbeAlwaysTimedOut;

        var rd: win.HANDLE = undefined;
        var wr: win.HANDLE = undefined;
        if (!CreatePipe(&rd, &wr, null, 0).toBool()) return error.CreatePipeFailed;
        defer win.CloseHandle(wr);
        defer win.CloseHandle(rd);

        // The handle is broken, not a kernel handle: the error surfaces and
        // the reader-thread bridge never sees it.
        try std.testing.expectError(error.TimedOut, el.register(rd, .read));
        try std.testing.expect(el.winBridge(rd) == null);
    } else {
        return error.SkipZigTest;
    }
}

test "windows register: a kernel handle still takes the reader-thread bridge" {
    if (is_windows) {
        var el = try EventLoop.init();
        defer el.deinit();

        var rd: win.HANDLE = undefined;
        var wr: win.HANDLE = undefined;
        if (!CreatePipe(&rd, &wr, null, 0).toBool()) return error.CreatePipeFailed;
        defer win.CloseHandle(wr);

        // A pipe is not a socket (WSAENOTSOCK), so the bridge takes it.
        try el.register(rd, .read);
        try std.testing.expect(el.winBridge(rd) != null);
        try el.unregister(rd);
        win.CloseHandle(rd);
    } else {
        return error.SkipZigTest;
    }
}

test "timer handler dispatch" {
    var el = try EventLoop.init();
    defer el.deinit();

    const H = struct {
        // TimerHandler.Bind maps the callback through @fieldParentPtr on the
        // "timer_handler" field, so the containing struct names it that way.
        timer_handler: TimerHandler = .{ .vt = &TimerHandler.Bind(@This(), onTimer).vt },
        fired_id: ?TimerId = null,
        fn onTimer(self: *@This(), id: TimerId) void {
            self.fired_id = id;
        }
    };
    var h = H{};
    const tid = try el.addTimerWithHandler(30, &h.timer_handler);

    var buf: [max_events]Event = undefined;
    const deadline = iog.unixMilli() + 2000;
    while (h.fired_id == null and iog.unixMilli() < deadline) {
        _ = try el.dispatch(200, &buf);
    }
    try std.testing.expectEqual(tid, h.fired_id.?);
}
