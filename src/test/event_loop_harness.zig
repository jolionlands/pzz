//! Standalone event-loop harness — phase-2 gate (PORTING-WINDOWS.md):
//! covers timer-fires, wake-wakes, socket-readable, child-exit-reaped on
//! every target, plus a windows-only pipe-bridge scenario (reader-thread
//! bridge over a zig std.process.Child overlapped pipe).
//!
//! Run (host target):      zig build test-eventloop
//! Compile-only (cross):   zig build eventloop-harness -Dtarget=x86_64-linux-gnu

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const el_mod = @import("event_loop");
const iog = @import("iog");
const wake_pair = el_mod.wake_pair;

const EventLoop = el_mod.EventLoop;

extern "kernel32" fn Sleep(dwMilliseconds: u32) callconv(.winapi) void;

const SOCKET_ERROR: i32 = -1;
extern "ws2_32" fn recv(s: std.posix.fd_t, buf: [*]u8, len: c_int, flags: c_int) callconv(.winapi) c_int;
extern "ws2_32" fn send(s: std.posix.fd_t, buf: [*]const u8, len: c_int, flags: c_int) callconv(.winapi) c_int;

fn nowMs() i64 {
    return iog.unixMilli();
}

fn testTimerFires(alloc: std.mem.Allocator) !void {
    _ = alloc;
    var el = try EventLoop.init();
    defer el.deinit();
    const tid = try el.addTimer(40);
    var buf: [el_mod.max_events]el_mod.Event = undefined;
    const t0 = nowMs();
    const events = try el.wait(2000, &buf);
    if (events.len < 1) return error.NoTimerEvent;
    if (events[0].timer_id == null) return error.NotATimerEvent;
    if (events[0].timer_id.? != tid) return error.WrongTimerId;
    const elapsed = nowMs() - t0;
    if (elapsed < 30) return error.TimerFiredTooEarly;
    if (elapsed > 1500) return error.TimerFiredTooLate;
}

fn testTimerCancel(alloc: std.mem.Allocator) !void {
    _ = alloc;
    var el = try EventLoop.init();
    defer el.deinit();
    const tid = try el.addTimer(50_000);
    el.cancelTimer(tid);
    var buf: [el_mod.max_events]el_mod.Event = undefined;
    const events = try el.wait(150, &buf);
    if (events.len != 0) return error.CancelledTimerFired;
}

const Waker = struct {
    el: *EventLoop,
    delay_ms: u64,
    fn run(self: *Waker) void {
        threadSleepMs(self.delay_ms);
        self.el.wake();
    }
};

// Raw thread sleep: iog.get().sleep() routes through the Threaded Io backend,
// which can deadlock when called from a foreign (non-io) thread while the main
// thread sits in a blocking WSAPoll. Use the OS sleep directly.
fn threadSleepMs(ms: u64) void {
    if (builtin.os.tag == .windows) {
        Sleep(@intCast(ms));
    } else {
        // 0.17: std.Thread.sleep removed; Io.sleep via the global facade.
        iog.sleepNs(ms * std.time.ns_per_ms) catch |err| {
            // threadSleepMs runs on foreign threads and returns nothing, so log the failure.
            std.log.err("threadSleepMs: sleep failed: {s}", .{@errorName(err)});
        };
    }
}

fn testWakeWakes(alloc: std.mem.Allocator) !void {
    _ = alloc;
    var el = try EventLoop.init();
    defer el.deinit();
    var waker = Waker{ .el = &el, .delay_ms = 30 };
    const t = try std.Thread.spawn(.{}, Waker.run, .{&waker});
    defer t.join();
    var buf: [el_mod.max_events]el_mod.Event = undefined;
    const t0 = nowMs();
    const events = try el.wait(10_000, &buf);
    const elapsed = nowMs() - t0;
    if (events.len != 0) return error.WakeEmittedUserEvent;
    if (elapsed > 3000) return error.WakeDidNotInterrupt;
}

fn readFdRaw(fd: posix.fd_t, buf: []u8) !usize {
    if (builtin.os.tag == .windows) {
        // Sockets on windows: recv via ws2_32 (fd_t is a SOCKET cast).
        const n = recv(wake_pair.asSocket(fd), buf.ptr, @intCast(buf.len), 0);
        if (n == SOCKET_ERROR) return error.SocketReadFailed;
        return @intCast(n);
    }
    return posix.read(fd, buf) catch |err| switch (err) {
        error.WouldBlock => return 0,
        else => return err,
    };
}

fn testSocketReadable(alloc: std.mem.Allocator) !void {
    _ = alloc;
    var el = try EventLoop.init();
    defer el.deinit();

    // A real pollable socket fd: wake_pair's connected nonblocking UDP
    // loopback socketpair on windows, pipe2 on posix. p[0] is registered with
    // the loop; a thread sends a datagram on p[1]; wait() must report p[0]
    // readable and readFdRaw must return the payload. (std.net TCP connect
    // hangs on this host, and a TCP listener adds nothing over a UDP socket
    // for EventLoop coverage: what matters is a real WSAPoll-able fd.)
    const p = try wake_pair.make();
    defer wake_pair.close(p[0]);
    defer wake_pair.close(p[1]);

    try el.register(p[0], .read);

    const Sender = struct {
        fn run(fd: posix.fd_t) void {
            if (builtin.os.tag == .windows) {
                _ = send(wake_pair.asSocket(fd), "ping", 4, 0);
            } else {
                _ = std.c.write(fd, "ping", 4); // libc write: isize return, no error union
            }
        }
    };
    const t = try std.Thread.spawn(.{}, Sender.run, .{p[1]});
    defer t.join();

    var buf: [el_mod.max_events]el_mod.Event = undefined;
    var got_readable = false;
    const deadline = nowMs() + 5000;
    while (nowMs() < deadline) {
        const events = try el.wait(500, &buf);
        for (events) |ev| {
            if (ev.fd == p[0] and ev.readable) {
                got_readable = true;
                break;
            }
        }
        if (got_readable) break;
    }
    if (!got_readable) return error.SocketNeverReadable;

    var rbuf: [16]u8 = undefined;
    const n = try readFdRaw(p[0], &rbuf);
    if (n != 4) return error.SocketBadLength;
    if (!std.mem.eql(u8, rbuf[0..4], "ping")) return error.SocketBadData;
}

const SigchldHandler = struct {
    handler: el_mod.Handler = .{ .vt = &el_mod.Handler.Bind(@This(), onReady).vt },
    fired: std.atomic.Value(bool) = .init(false),
    fn onReady(self: *SigchldHandler, _: posix.fd_t, _: bool, _: bool) void {
        self.fired.store(true, .release);
    }
};

fn spawnQuickExitChild(alloc: std.mem.Allocator) !std.process.Child {
    const exe = try iog.selfExePathAlloc(alloc);
    defer alloc.free(exe);
    const spawn_opts: std.process.SpawnOptions = .{
        .argv = &.{ exe, "child-quick-exit" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    };
    return std.process.spawn(iog.get(), spawn_opts);
}

fn testChildExitReaped(alloc: std.mem.Allocator) !void {
    var el = try EventLoop.init();
    defer el.deinit();

    var sh = SigchldHandler{};
    try el.watchSigchld(&sh.handler);

    var child = try spawnQuickExitChild(alloc);
    if (builtin.os.tag == .windows) {
        // windows: posix.pid_t IS the process HANDLE here; the reaper waits on it.
        try el.watchChild(child.id.?);
    }
    // posix: the signalfd installed by watchSigchld reports every child exit.

    const deadline = nowMs() + 5000;
    while (!sh.fired.load(.acquire) and nowMs() < deadline) {
        var buf: [el_mod.max_events]el_mod.Event = undefined;
        _ = el.wait(200, &buf) catch return error.WaitFailed;
    }
    if (!sh.fired.load(.acquire)) return error.ChildExitNeverSignalled;

    // Reap: the child already exited, so wait() returns immediately.
    const term = child.wait(iog.get()) catch return error.ReapFailed;
    switch (term) {
        .exited => |code| if (code != 0) return error.BadExitCode,
        else => return error.BadExitCode,
    }
}

fn testPipeBridge(alloc: std.mem.Allocator) !void {
    if (builtin.os.tag != .windows) return; // bridge machinery is windows-only
    var el = try EventLoop.init();
    defer el.deinit();

    const spawn_opts: std.process.SpawnOptions = .{
        .argv = &.{ "cmd", "/c", "echo", "bridge-hello" },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    };
    var child = std.process.spawn(iog.get(), spawn_opts) catch return error.NoPipe;
    const out = child.stdout orelse return error.NoPipe;
    child.stdout = null;
    defer out.close(iog.get());

    // The child's stdout is an overlapped named pipe handle — register()
    // must classify it as non-socket and bridge it with a reader thread.
    try el.register(out.handle, .read);

    var buf: [el_mod.max_events]el_mod.Event = undefined;
    var collected = std.ArrayList(u8).empty;
    defer collected.deinit(alloc);
    var eof = false;
    const deadline = nowMs() + 10_000;
    while (!eof and nowMs() < deadline) {
        const events = try el.wait(500, &buf);
        std.debug.print("[bridge] wait -> {d} events\n", .{events.len});
        for (events) |ev| {
            std.debug.print("[bridge] ev fd={x} readable={} timer_id={any}\n", .{ @intFromPtr(ev.fd), ev.readable, ev.timer_id });
            if (ev.fd != out.handle or !ev.readable) continue;
            while (true) {
                var rbuf: [4096]u8 = undefined;
                const n = el.bridgeRead(out.handle, &rbuf) catch |err| switch (err) {
                    error.WouldBlock => break,
                    else => return error.BridgeReadFailed,
                };
                if (n == 0) {
                    eof = true;
                    break;
                }
                try collected.appendSlice(alloc, rbuf[0..n]);
            }
        }
    }
    _ = child.wait(iog.get()) catch {};
    std.debug.print("[bridge] eof={} len={d} bytes={any}\n", .{ eof, collected.items.len, collected.items });
    if (!eof) return error.BridgeNeverEof;
    if (std.mem.indexOf(u8, collected.items, "bridge-hello") == null) return error.BridgeBadData;
}

const TestCase = struct {
    name: []const u8,
    run: *const fn (std.mem.Allocator) anyerror!void,
    windows_only: bool = false,
};

pub fn main(init: std.process.Init) !void {
    iog.init(init.io);
    const alloc = init.gpa;
    var args_arena = std.heap.ArenaAllocator.init(alloc);
    defer args_arena.deinit();
    const args = try init.minimal.args.toSlice(args_arena.allocator());
    const which: []const u8 = if (args.len > 1) args[1] else "all";
    if (std.mem.eql(u8, which, "child-quick-exit")) return; // spawned by testChildExitReaped

    const tests = [_]TestCase{
        .{ .name = "timer-fires", .run = testTimerFires },
        .{ .name = "timer-cancel", .run = testTimerCancel },
        .{ .name = "wake-wakes", .run = testWakeWakes },
        .{ .name = "socket-readable", .run = testSocketReadable },
        .{ .name = "child-exit-reaped", .run = testChildExitReaped },
        .{ .name = "pipe-bridge", .run = testPipeBridge, .windows_only = true },
    };

    var failures: u32 = 0;
    var ran: u32 = 0;
    for (tests) |t| {
        if (!std.mem.eql(u8, which, "all") and !std.mem.eql(u8, which, t.name)) continue;
        if (t.windows_only and builtin.os.tag != .windows) {
            std.debug.print("SKIP {s} (windows-only)\n", .{t.name});
            continue;
        }
        ran += 1;
        t.run(alloc) catch |err| {
            std.debug.print("FAIL {s}: {s}\n", .{ t.name, @errorName(err) });
            failures += 1;
            continue;
        };
        std.debug.print("PASS {s}\n", .{t.name});
    }
    if (failures != 0) {
        std.debug.print("eventloop-harness: {d}/{d} FAILED\n", .{ failures, ran });
        std.process.exit(1);
    }
    std.debug.print("eventloop-harness: all {d} scenarios passed ({s})\n", .{ ran, @tagName(builtin.os.tag) });
}
