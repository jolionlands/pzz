//! Runs a test binary's tests in several processes at once. Linux only; elsewhere `tools/test_runner.zig` runs them.
//!
//! Zig's own runner takes one test after the other. Many tests here wait for a terminal or a child process, so most of
//! that time is idle. Here every process takes the next test from a shared counter until none is left, so one slow test
//! holds up nobody.
//!
//! A test must pass on its own. One that fails beside others runs again at the end, alone, and that result counts. The
//! run names the tests that passed only then: they rely on something another test can disturb.
//! A test that ends its process (a panic, a signal) has failed as well, and another process takes over.
//! What a passing test prints is dropped; what a failing one prints is shown, and the failed tests are named at the end.
//!
//! PZ_TEST_JOBS sets the number of processes. Without it there are as many as CPUs, at least two and at most eight.
//! PZ_TEST_JOBS=1 runs the tests one after the other in this process and shows everything they print, and so does a run
//! that one of the tests started (`startedByATest`).
const builtin = @import("builtin");
const std = @import("std");
const linux = std.os.linux;
const testing = std.testing;
pub const std_options: std.Options = .{ .logFn = log };

const max_jobs = 32;
const default_max_jobs = 8;
/// How often a run says how far it is. A check that prints nothing for long looks hung.
const progress_every_ms = 30_000;
const poll_ms = 20;
/// More failed tests than this are counted but neither listed nor run again.
const max_listed = 64;
const Outcome = enum(u32) { passed, skipped, failed, _ };

const Worker = extern struct {
    /// The test it runs now, counted from 1. 0 between two tests.
    current: u32,
    /// 1 once it found no more tests. A process that ends without it died inside a test.
    finished: u32,
};

/// Tests by number, counted from 1. `count` can be larger than the list.
const List = extern struct {
    count: u32,
    tests: [max_listed]u32,

    fn add(self: *List, test_number: u32) void {
        const slot = @atomicRmw(u32, &self.count, .Add, 1, .monotonic);
        if (slot < max_listed) @atomicStore(u32, &self.tests[slot], test_number, .release);
    }

    fn print(self: *const List, label: []const u8) void {
        for (self.tests[0..@min(self.count, max_listed)]) |number| {
            std.debug.print("{s}: {s}\n", .{ label, builtin.test_functions[number - 1].name });
        }
        if (self.count > max_listed) std.debug.print("{s}: {d} more\n", .{ label, self.count - max_listed });
    }
};

/// In memory all processes of a run share.
const Shared = extern struct {
    next: u32,
    done: u32,
    passed: u32,
    skipped: u32,
    /// Failed beside others, or in the only process there is.
    failed: List,
    /// What a test that ran alone did.
    alone: Outcome,
    workers: [max_jobs]Worker,

    fn count(self: *Shared, outcome: Outcome, test_number: u32, failures: *List) void {
        switch (outcome) {
            .passed => _ = @atomicRmw(u32, &self.passed, .Add, 1, .monotonic),
            .skipped => _ = @atomicRmw(u32, &self.skipped, .Add, 1, .monotonic),
            else => failures.add(test_number),
        }
    }
};

var log_err_count: u32 = 0;
/// Where this process writes, when that is a log of its own.
var own_log: ?linux.fd_t = null;

pub fn main(init: std.process.Init.Minimal) void {
    @disableInstrumentation();
    var buffer: [8192]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&buffer);
    const args = init.args.toSlice(fba.allocator()) catch @panic("the arguments of the test run could not be read");
    testing.random_seed = clockSeed();
    for (args[1..]) |arg| {
        if (!std.mem.startsWith(u8, arg, "--seed=")) continue;
        testing.random_seed = std.fmt.parseUnsigned(u32, arg["--seed=".len..], 0) catch @panic("--seed takes a number");
    }
    const jobs = jobCount(init);
    if (builtin.os.tag == .linux and jobs > 1) {
        runMany(init, jobs);
    } else {
        var only = std.mem.zeroes(Shared);
        work(init, &only, &only.workers[0]);
        report(&only, &only.failed, &std.mem.zeroes(List));
    }
}

/// Tests that draw random numbers draw others each time. `--seed` repeats a run.
fn clockSeed() u32 {
    if (builtin.os.tag != .linux) return 0;
    var now: linux.timespec = undefined;
    if (linux.errno(linux.clock_gettime(.REALTIME, &now)) != .SUCCESS) return 0;
    return @truncate(@as(u64, @bitCast(@as(i64, now.sec))) *% 1_000_003 +% @as(u64, @bitCast(@as(i64, now.nsec))));
}

fn jobCount(init: std.process.Init.Minimal) usize {
    if (builtin.os.tag != .linux) return 1;
    const wanted = if (init.environ.getPosix("PZ_TEST_JOBS")) |text|
        @min(std.fmt.parseUnsigned(usize, text, 10) catch @panic("PZ_TEST_JOBS takes a number"), max_jobs)
    else
        std.math.clamp(std.Thread.getCpuCount() catch 1, 2, default_max_jobs);
    const jobs = @min(@max(wanted, 1), @max(builtin.test_functions.len, 1));
    return if (jobs == 1 or startedByATest(init)) 1 else jobs;
}

/// The process id of the run, in the environment of everything it starts.
const run_mark = "PZ_TEST_RUN";

/// Some tests start this binary again as their own child, and one of its tests plays the child's part. Such a child must
/// be one process whose output reaches the test that started it, as it is under Zig's runner. The run therefore starts
/// itself once more with its mark in the environment, which its children and theirs inherit: whoever finds the mark of
/// another process was started by a test.
fn startedByATest(init: std.process.Init.Minimal) bool {
    var own_buffer: [16]u8 = undefined;
    const own = std.mem.print(&own_buffer, "{d}", .{linux.getpid()}) catch unreachable;
    if (init.environ.getPosix(run_mark)) |run| return !std.mem.eql(u8, run, own);

    var entry_buffer: [run_mark.len + 1 + own_buffer.len + 1]u8 = undefined;
    const entry = std.mem.printSentinel(&entry_buffer, run_mark ++ "={s}", .{own}, 0) catch unreachable;
    const old = init.environ.block.slice;
    var block: [4096]?[*:0]const u8 = undefined;
    if (old.len + 2 > block.len) @panic("the environment has too many entries for a test run");
    @memcpy(block[0..old.len], old);
    block[old.len] = entry.ptr;
    block[old.len + 1] = null;
    // The kernel ends the argument list of a process with a null, so the list can be handed on as it came.
    const answer = linux.execve("/proc/self/exe", @ptrCast(init.args.vector.ptr), @ptrCast(&block));
    std.debug.panic("starting the test run with its mark: {t}", .{linux.errno(answer)});
}

fn work(init: std.process.Init.Minimal, shared: *Shared, me: *Worker) void {
    while (true) {
        const i = @atomicRmw(u32, &shared.next, .Add, 1, .monotonic);
        if (i >= builtin.test_functions.len) break;
        @atomicStore(u32, &me.current, i + 1, .release);
        shared.count(runOne(init, i), i + 1, &shared.failed);
        @atomicStore(u32, &me.current, 0, .release);
        _ = @atomicRmw(u32, &shared.done, .Add, 1, .monotonic);
    }
    @atomicStore(u32, &me.finished, 1, .release);
}

/// One test, set up and judged the way Zig's runner does it: a leak and a logged error fail it too.
fn runOne(init: std.process.Init.Minimal, i: usize) Outcome {
    @disableInstrumentation();
    const test_fn = builtin.test_functions[i];
    testing.allocator_instance = .init(std.heap.page_allocator, .{
        .canary = 0xc3a701ba,
        .check_write_after_free = true,
    });
    testing.io_instance = .init(testing.allocator, .{
        .argv0 = .init(init.args),
        .environ = init.environ,
    });
    testing.log_level = .warn;
    testing.environ = init.environ;
    log_err_count = 0;

    const log_start = logPosition();
    const said = .{ i + 1, builtin.test_functions.len, test_fn.name };
    std.debug.print("{d}/{d} {s}...", said);
    var outcome: Outcome = .passed;
    if (test_fn.func()) |_| {} else |err| switch (err) {
        error.SkipZigTest => outcome = .skipped,
        else => {
            outcome = .failed;
            std.debug.print("FAIL ({t})\n", .{err});
            if (@errorReturnTrace()) |trace| std.debug.dumpErrorReturnTrace(trace);
        },
    }
    testing.io_instance.deinit();
    if (testing.allocator_instance.deinit() != 0) {
        outcome = .failed;
        std.debug.print("{s} leaked memory\n", .{test_fn.name});
    }
    if (log_err_count != 0) {
        outcome = .failed;
        std.debug.print("{s} logged {d} errors\n", .{ test_fn.name, log_err_count });
    }
    if (outcome == .failed) return outcome;
    if (log_start) |at| {
        dropLogAfter(at);
        std.debug.print("{d}/{d} {s}...", said);
    }
    std.debug.print("{s}\n", .{if (outcome == .passed) "OK" else "SKIP"});
    return outcome;
}

fn logPosition() ?linux.off_t {
    const fd = own_log orelse return null;
    const at = linux.lseek(fd, 0, linux.SEEK.CUR);
    return if (linux.errno(at) == .SUCCESS) @intCast(at) else null;
}

fn dropLogAfter(at: linux.off_t) void {
    _ = linux.ftruncate(own_log.?, at);
    _ = linux.lseek(own_log.?, at, linux.SEEK.SET);
}

fn runMany(init: std.process.Init.Minimal, jobs: usize) void {
    const total = builtin.test_functions.len;
    const shared = sharedMemory();
    var pids: [max_jobs]linux.pid_t = undefined;
    var logs: [max_jobs]linux.fd_t = undefined;
    for (0..jobs) |k| {
        logs[k] = logFile();
        pids[k] = start(init, shared, &shared.workers[k], logs[k]);
    }
    std.debug.print("{d} tests in {d} processes\n", .{ total, jobs });

    var live = jobs;
    var waited_ms: u64 = 0;
    var done_before: u32 = 0;
    while (live != 0) {
        var status: i32 = 0;
        const pid = linux.wait4(-1, &status, linux.W.NOHANG, null);
        if (linux.errno(pid) == .INTR) continue;
        if (linux.errno(pid) != .SUCCESS) std.debug.panic("waiting for the test processes: {t}", .{linux.errno(pid)});
        if (pid == 0) {
            const pause: linux.timespec = .{ .sec = 0, .nsec = poll_ms * std.time.ns_per_ms };
            _ = linux.nanosleep(&pause, null);
            waited_ms += poll_ms;
            if (waited_ms % progress_every_ms == 0) sayProgress(shared, shared.workers[0..jobs], &done_before);
            continue;
        }
        const k = std.mem.findScalar(linux.pid_t, pids[0..jobs], @intCast(pid)) orelse continue;
        const me = &shared.workers[k];
        const current = @atomicLoad(u32, &me.current, .acquire);
        // One that dies without a test of its own is not replaced: it would only die again. What it did not run shows up
        // as tests that did not run.
        if (@atomicLoad(u32, &me.finished, .acquire) == 1 or current == 0) {
            copyLog(logs[k]);
            live -= 1;
            continue;
        }
        copyLog(logs[k]);
        sayCrashed(current, status);
        shared.failed.add(current);
        me.current = 0;
        logs[k] = logFile();
        pids[k] = start(init, shared, me, logs[k]);
    }

    var failed = std.mem.zeroes(List);
    var only_alone = std.mem.zeroes(List);
    if (shared.failed.count > max_listed) {
        // Too many to be about running side by side.
        failed = shared.failed;
    } else for (shared.failed.tests[0..shared.failed.count]) |number| {
        std.debug.print("{s} failed beside others. Once more, alone:\n", .{builtin.test_functions[number - 1].name});
        const outcome = runAlone(init, shared, number);
        shared.count(outcome, number, &failed);
        if (outcome == .passed or outcome == .skipped) only_alone.add(number);
    }
    report(shared, &failed, &only_alone);
}

/// How far the run is. When no test ended since the last time, it also names the ones that run: a test that hangs is known
/// before somebody stops the run, although its own log is lost then.
fn sayProgress(shared: *const Shared, workers: []const Worker, done_before: *u32) void {
    const done = @atomicLoad(u32, &shared.done, .monotonic);
    std.debug.print("{d} of {d} tests done\n", .{ done, builtin.test_functions.len });
    if (done == done_before.*) for (workers) |*worker| {
        const current = @atomicLoad(u32, &worker.current, .acquire);
        if (current != 0) std.debug.print("still running: {s}\n", .{builtin.test_functions[current - 1].name});
    };
    done_before.* = done;
}

/// Starts a process that works through the shared counter and writes to `log_fd`. The caller goes on.
fn start(init: std.process.Init.Minimal, shared: *Shared, me: *Worker, log_fd: linux.fd_t) linux.pid_t {
    if (fork(log_fd)) |pid| return pid;
    work(init, shared, me);
    linux.exit_group(0);
}

fn runAlone(init: std.process.Init.Minimal, shared: *Shared, number: u32) Outcome {
    const log_fd = logFile();
    // What stays there when the test ends its process.
    shared.alone = .failed;
    const pid = fork(log_fd) orelse {
        shared.alone = runOne(init, number - 1);
        linux.exit_group(0);
    };
    var status: i32 = 0;
    while (linux.errno(linux.wait4(pid, &status, 0, null)) == .INTR) {}
    copyLog(log_fd);
    if (status != 0) sayCrashed(number, status);
    return shared.alone;
}

fn sayCrashed(number: u32, status: i32) void {
    std.debug.print("\n{s}...CRASHED (wait status 0x{x})\n", .{ builtin.test_functions[number - 1].name, status });
}

/// Null in the new process, which writes to `log_fd` from here on and does not outlive a run that is stopped.
fn fork(log_fd: linux.fd_t) ?linux.pid_t {
    const set_parent_death_signal = 1;
    const sigkill = 9;
    const parent = linux.getpid();
    const pid = linux.fork();
    if (linux.errno(pid) != .SUCCESS) std.debug.panic("starting a test process: {t}", .{linux.errno(pid)});
    if (pid != 0) return @intCast(pid);
    _ = linux.prctl(set_parent_death_signal, sigkill, 0, 0, 0);
    if (linux.getppid() != parent) linux.exit_group(1);
    _ = linux.dup2(log_fd, 1);
    _ = linux.dup2(log_fd, 2);
    own_log = log_fd;
    return null;
}

fn sharedMemory() *Shared {
    const address = linux.mmap(null, @sizeOf(Shared), .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED, .ANONYMOUS = true }, -1, 0);
    if (linux.errno(address) != .SUCCESS) std.debug.panic("shared memory for the test run: {t}", .{linux.errno(address)});
    return @ptrFromInt(address);
}

/// A process writes here and not to the terminal, so the lines of two tests never mix. It is memory, not a file on disk.
fn logFile() linux.fd_t {
    const close_on_exec = 1;
    const fd = linux.memfd_create("pz-tests", close_on_exec);
    if (linux.errno(fd) != .SUCCESS) std.debug.panic("a log for a test process: {t}", .{linux.errno(fd)});
    return @intCast(fd);
}

fn copyLog(fd: linux.fd_t) void {
    var buffer: [16 * 1024]u8 = undefined;
    var offset: linux.off_t = 0;
    while (true) {
        const n = linux.pread(fd, &buffer, buffer.len, offset);
        if (linux.errno(n) != .SUCCESS or n == 0) break;
        offset += @intCast(n);
        std.debug.print("{s}", .{buffer[0..n]});
    }
    _ = linux.close(fd);
}

fn report(shared: *const Shared, failed: *const List, only_alone: *const List) void {
    const total = builtin.test_functions.len;
    const ran = shared.passed + shared.skipped + failed.count;
    only_alone.print("passed only when it ran alone");
    if (shared.passed == total) {
        std.debug.print("All {d} tests passed.\n", .{total});
    } else {
        std.debug.print("{d} passed; {d} skipped; {d} failed.\n", .{ shared.passed, shared.skipped, failed.count });
    }
    if (ran < total) std.debug.print("{d} tests did not run.\n", .{total - ran});
    if (failed.count == 0 and ran >= total) return;
    failed.print("failed");
    std.debug.print("The seed was 0x{x}.\n", .{testing.random_seed});
    std.process.exit(1);
}

pub fn log(
    comptime message_level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    @disableInstrumentation();
    if (message_level == .err) log_err_count +|= 1;
    if (@backingInt(message_level) <= @backingInt(testing.log_level)) {
        std.debug.print("[" ++ @tagName(scope) ++ "] (" ++ @tagName(message_level) ++ "): " ++ format ++ "\n", args);
    }
}

/// A fuzz test outside fuzz mode: the inputs it names and an empty one, as Zig's own runner does it.
pub fn fuzz(
    context: anytype,
    comptime testOne: fn (context: @TypeOf(context), *testing.Smith) anyerror!void,
    options: testing.FuzzInputOptions,
) anyerror!void {
    @disableInstrumentation();
    for (options.corpus) |input| {
        var smith: testing.Smith = .{ .in = input };
        try testOne(context, &smith);
    }
    var smith: testing.Smith = .{ .in = "" };
    try testOne(context, &smith);
}
