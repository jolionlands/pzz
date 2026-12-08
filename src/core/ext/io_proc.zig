//! Direct argv process port; no shell, tree-kill, native secret scrubbing, or
//! cwd executable search. Uses std.process for ownership and cancellable I/O.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const ports = @import("io.zig");
const decodeLossy = @import("../pi_context.zig").decodeLossy;
const Allocator = std.mem.Allocator;

pub const Proc = struct {
    context: ?*anyopaque = null,
    exec_fn: *const fn (Proc, Allocator, Request) anyerror!Result = nativeExec,
    detached_fn: *const fn (Proc, Allocator, Request) anyerror!Detached = unavailableDetached,
    test_access: if (builtin.is_test) ?*const AccessHook else void = if (builtin.is_test) null else {},
    pub const AccessHook = struct { context: *anyopaque, errno_fn: *const fn (*anyopaque, []const u8, u16) u16 };
    pub const Request = struct {
        command: []const u8,
        args: []const []const u8 = &.{},
        cwd: ?[]const u8 = null,
        env: ?*const std.process.Environ.Map = null,
        timeout_ms: ?u64 = null,
        cancel: ?*const ports.Cancel = null,
        max_output: usize = 16 * 1024 * 1024,
        test_hooks: if (builtin.is_test) ?*const TestHooks else void = if (builtin.is_test) null else {},
    };
    pub const Result = struct {
        stdout: []u8,
        stderr: []u8,
        code: i64,
        killed: bool,
        pub fn deinit(self: Result, alloc: Allocator) void { alloc.free(self.stdout); alloc.free(self.stderr); }
    };
    /// Owned handle: explicitly wait or kill. X2a never leaves a zombie/reaper
    /// thread behind. A real detached backend must supply setsid / the Windows
    /// DETACHED_PROCESS flag, *not* a process group or a shell `start` command.
    pub const Detached = struct {
        child: std.process.Child,
        pub fn wait(self: *Detached) !std.process.Child.Term { return self.child.wait(iog.get()); }
        pub fn kill(self: *Detached) void { self.child.kill(iog.get()); }
    };
    fn unavailableDetached(_: Proc, _: Allocator, _: Request) !Detached {
        return error.DetachedSpawnUnavailable;
    }
    pub fn missingText(alloc: Allocator, command: []const u8) ![]u8 { return std.fmt.allocPrint(alloc, "spawn {s} ENOENT", .{command}); }

    pub fn resolve(self: Proc, alloc: Allocator, command: []const u8, env: *const std.process.Environ.Map) !?[]u8 {
        try validString(command);
        try ports.Env.check(env);
        if (command.len == 0) return null;
        if (absolute(command)) return self.resolveName(alloc, command, env);
        if (std.mem.indexOfAny(u8, command, if (builtin.os.tag == .windows) "/\\:" else "/") != null) return error.RelativeExecutable;
        const path = env.get("PATH") orelse return null;
        if (path.len > ports.Env.max_bytes) return error.EnvironmentTooLarge;
        var entries = std.mem.splitScalar(u8, path, if (builtin.os.tag == .windows) ';' else ':');
        while (entries.next()) |raw| {
            const dir = if (builtin.os.tag == .windows) std.mem.trim(u8, raw, "\"") else raw;
            // Empty and relative PATH entries are deliberately excluded (T11).
            if (!absolute(dir)) continue;
            const candidate = try std.fs.path.join(alloc, &.{ dir, command });
            defer alloc.free(candidate);
            if (try self.resolveName(alloc, candidate, env)) |found| return found;
        }
        return null;
    }
    fn resolveName(self: Proc, alloc: Allocator, path: []const u8, env: *const std.process.Environ.Map) !?[]u8 {
        if (try self.executable(alloc, path)) return try alloc.dupe(u8, path);
        if (builtin.os.tag == .windows and std.fs.path.extension(path).len == 0) {
            var extensions = std.mem.splitScalar(u8, env.get("PATHEXT") orelse ".COM;.EXE;.BAT;.CMD", ';');
            while (extensions.next()) |extension| {
                // Node spawn(shell:false) cannot execute a cmd/bat shim.
                if (!std.ascii.eqlIgnoreCase(extension, ".EXE") and !std.ascii.eqlIgnoreCase(extension, ".COM")) continue;
                const suffixed = try std.fmt.allocPrint(alloc, "{s}{s}", .{ path, extension });
                defer alloc.free(suffixed);
                if (try self.executable(alloc, suffixed)) return try alloc.dupe(u8, suffixed);
            }
        }
        return null;
    }
    fn absolute(path: []const u8) bool {
        if (builtin.os.tag != .windows) return std.fs.path.isAbsolute(path);
        return (path.len >= 3 and std.ascii.isAlphabetic(path[0]) and path[1] == ':' and std.fs.path.isSep(path[2])) or
            (path.len > 2 and std.fs.path.isSep(path[0]) and std.fs.path.isSep(path[1]));
    }
    fn executable(self: Proc, alloc: Allocator, path: []const u8) !bool {
        if (builtin.os.tag == .windows) {
            const extension = std.fs.path.extension(path);
            if (!std.ascii.eqlIgnoreCase(extension, ".exe") and !std.ascii.eqlIgnoreCase(extension, ".com")) return false;
        } else {
            // The pinned Linux stat backend treats a component ENAMETOOLONG as
            // a programmer bug. Reject an unusable candidate before that call;
            // this is an ordinary lookup miss, including in an earlier PATH entry.
            var components = std.mem.splitScalar(u8, path, '/');
            while (components.next()) |component| if (component.len > std.Io.Dir.max_name_bytes) return false;
        }
        const stat = iog.cwd().statFile(iog.get(), path, .{}) catch |err| switch (err) {
            error.FileNotFound, error.NotDir, error.AccessDenied, error.NameTooLong => return false,
            else => return err,
        };
        if (stat.kind != .file) return false;
        if (builtin.os.tag != .windows) {
            const z = try alloc.dupeSentinel(u8, path, 0);
            defer alloc.free(z);
            while (true) {
                const rc = Posix.access(z, 1);
                // Capture libc's thread-local errno immediately after access.
                var code: u16 = @intFromEnum(std.posix.errno(rc));
                if (builtin.is_test) if (self.test_access) |hook| { code = hook.errno_fn(hook.context, path, code); };
                switch (@as(std.posix.E, @enumFromInt(code))) {
                    .SUCCESS => return true,
                    .ACCES, .PERM, .NOENT, .NOTDIR, .NAMETOOLONG, .LOOP => return false,
                    .INTR => try iog.get().checkCancel(),
                    .NOMEM => return error.SystemResources,
                    .IO => return error.InputOutput,
                    else => |err| return std.posix.unexpectedErrno(err),
                }
            }
        }
        return true;
    }
    fn validString(text: []const u8) !void {
        if (text.len > 32767 or std.mem.indexOfScalar(u8, text, 0) != null) return error.InvalidProcessInput;
    }
    fn empty(alloc: Allocator, cancel: ?*const ports.Cancel) !Result {
        const stdout = try alloc.alloc(u8, 0);
        errdefer alloc.free(stdout);
        // Pi checks an already-aborted signal before the async spawn error.
        return .{ .stdout = stdout, .stderr = try alloc.alloc(u8, 0), .code = 1, .killed = if (cancel) |signal| signal.isSet() else false };
    }
    fn nativeExec(self: Proc, alloc: Allocator, request: Request) !Result {
        if (request.args.len > 4096 or request.max_output > 16 * 1024 * 1024) return error.InvalidProcessInput;
        try validString(request.command);
        var argument_bytes: usize = request.command.len;
        for (request.args) |arg| {
            try validString(arg);
            argument_bytes = std.math.add(usize, argument_bytes, arg.len + 1) catch return error.InvalidProcessInput;
            if (argument_bytes > 1024 * 1024) return error.InvalidProcessInput;
        }
        if (request.cwd) |cwd| try validString(cwd);
        const timeout_ns = if (request.timeout_ms) |ms| try deadlineSpan(ms) else null;
        var inherited: ?ports.Env.Snapshot = null;
        defer if (inherited) |*env| env.deinit();
        const env = request.env orelse blk: {
            inherited = try ports.Env.capture(alloc);
            break :blk &inherited.?.map;
        };
        try ports.Env.check(env);
        const path = (try self.resolve(alloc, request.command, env)) orelse return empty(alloc, request.cancel);
        defer alloc.free(path);
        const argv = try alloc.alloc([]const u8, request.args.len + 1);
        defer alloc.free(argv);
        argv[0] = path;
        @memcpy(argv[1..], request.args);
        var options: std.process.SpawnOptions = .{ .argv = argv, .stdin = .ignore, .stdout = .pipe, .stderr = .pipe, .environ_map = env };
        if (request.cwd) |cwd| options.cwd = .{ .path = cwd };
        // All OS spawn failures resolve code=1, not rejection (Pi exec.js:65-72).
        // Resource/input/OOM failures above are explicit native host limits.
        var child = std.process.spawn(iog.get(), options) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return empty(alloc, request.cancel),
        };
        defer if (child.id != null) child.kill(iog.get());
        const stdout = child.stdout orelse return error.MissingProcessPipe;
        child.stdout = null;
        defer stdout.close(iog.get());
        const stderr = child.stderr orelse return error.MissingProcessPipe;
        child.stderr = null;
        defer stderr.close(iog.get());
        // Drain tasks run concurrently. A caller may supply an unsynchronized
        // request arena, so use private thread-safe storage until both tasks
        // have joined, then copy results sequentially into caller ownership.
        const drain_alloc = std.heap.smp_allocator;
        var job: Job = .{ .alloc = drain_alloc, .request = request, .child = &child, .timeout_ns = timeout_ns };
        var out: Drain = .{ .job = &job, .file = stdout, .is_stdout = true };
        if (builtin.is_test) if (request.test_hooks) |hooks| { if (hooks.stdout_allocator) |a| out.alloc = a; };
        defer out.bytes.deinit(out.alloc);
        var err: Drain = .{ .job = &job, .file = stderr };
        defer err.bytes.deinit(err.alloc);
        const killed = try job.run(&out, &err);
        const term = job.term orelse return error.MissingExitStatus;
        const output = try alloc.dupe(u8, out.bytes.items);
        errdefer alloc.free(output);
        return .{ .stdout = output, .stderr = try alloc.dupe(u8, err.bytes.items), .code = switch (term) {
            .exited => |code| @intCast(code),
            // Node's exit event supplies null on a signal, then exec.js:63
            // maps null to zero. Windows TerminateProcess exits with code 1.
            else => 0,
        }, .killed = killed };
    }
};

const Posix = struct { extern "c" fn access([*:0]const u8, c_int) c_int; };
fn now() i64 { return @intCast(std.Io.Clock.now(.awake, iog.get()).nanoseconds); }
pub fn deadlineSpan(ms: u64) !i64 { return std.math.mul(i64, std.math.cast(i64, ms) orelse return error.InvalidDeadline, std.time.ns_per_ms) catch error.InvalidDeadline; }
const Reason = enum { aborted, timeout };
const Completion = union(enum) { out: anyerror!void, err: anyerror!void, exit: anyerror!bool, idle: void };
/// Test-only synchronization at real receive/idle boundaries; absent from the
/// non-test Request layout. Hooks do not replace process, pipe or timer I/O.
pub const TestHooks = struct {
    context: *anyopaque,
    // Runs alongside drains and the child waiter, before timeout/abort polling.
    // It is canceled if the child exits first; never obscure startup stderr.
    before_start: ?*const fn (*anyopaque) anyerror!void = null,
    before_publish: ?*const fn (*anyopaque, bool, []const u8) anyerror!void = null,
    completed: ?*const fn (*anyopaque, bool) void = null,
    stdout_allocator: ?Allocator = null,
    received: *const fn (*anyopaque, bool, []const u8, *Activity) void,
    appended: *const fn (*anyopaque, bool, []const u8) void,
    idle_candidate: *const fn (*anyopaque) void,
    idle_accept: *const fn (*anyopaque) void,
    idle_decision: *const fn (*anyopaque, bool) void,
};
pub const Activity = struct {
    at: std.atomic.Value(i64) = .init(0),
    mu: std.Io.Mutex = .init,
    pending: usize = 0,
    finalizing: bool = false,
    pub fn mark(self: *Activity, timestamp: i64) void { _ = self.at.fetchMax(timestamp, .release); }
    fn received(self: *Activity) bool {
        self.mu.lockUncancelable(iog.get());
        defer self.mu.unlock(iog.get());
        // This is the callback-publication boundary. Like Pi's settled flag,
        // an accepted idle completion may discard an as-yet unpublished read.
        if (self.finalizing) return false;
        self.pending += 1;
        self.mark(now());
        return true;
    }
    fn processed(self: *Activity) void {
        self.mu.lockUncancelable(iog.get());
        defer self.mu.unlock(iog.get());
        self.mark(now());
        self.pending -= 1;
    }
    fn finishIdle(self: *Activity, timestamp: i64) bool {
        self.mu.lockUncancelable(iog.get());
        defer self.mu.unlock(iog.get());
        if (self.pending != 0 or timestamp -| self.at.load(.acquire) < 100 * std.time.ns_per_ms) return false;
        self.finalizing = true;
        return true;
    }
    pub fn idleAt(self: *Activity, timestamp: i64) bool {
        self.mu.lockUncancelable(iog.get());
        defer self.mu.unlock(iog.get());
        return self.pending == 0 and timestamp -| self.at.load(.acquire) >= 100 * std.time.ns_per_ms;
    }
};
const Job = struct {
    alloc: Allocator,
    request: Proc.Request,
    child: *std.process.Child,
    term: ?std.process.Child.Term = null,
    timeout_ns: ?i64,
    total: std.atomic.Value(usize) = .init(0),
    activity: Activity = .{},
    exited: std.atomic.Value(bool) = .init(false),
    // Written before watcher launch; read by run only after reap joins.
    // Null is the test-only readiness interval, not a timeout exemption in Proc.
    started: ?i64 = null,
    fn wait(self: *Job) !void {
        // Zig's POSIX wait cleans its Child even when cancellation interrupts
        // wait4 before reaping. Keep ownership until a successful wait commits
        // the cleaned state; the joined cancellation path still needs the PID.
        // All pipe handles were detached before starting this waiter.
        var waiting = self.child.*;
        self.term = try waiting.wait(iog.get());
        self.child.* = waiting;
    }
    fn interrupted(self: *const Job) ?Reason {
        const started = self.started orelse return null;
        if (self.request.cancel) |cancel| if (cancel.isSet()) return .aborted;
        if (self.timeout_ns) |ns| if (ns != 0 and now() -| started >= ns) return .timeout;
        return null;
    }
    fn watch(self: *Job) Reason {
        while (true) {
            if (self.interrupted()) |reason| return reason;
            std.Io.sleep(iog.get(), .fromMilliseconds(5), .awake) catch return .aborted;
        }
    }
    fn watchIdle(self: *Job) void {
        while (true) {
            if (self.exited.load(.acquire) and self.activity.idleAt(now())) {
                if (builtin.is_test) if (self.request.test_hooks) |hooks| hooks.idle_candidate(hooks.context);
                return;
            }
            std.Io.sleep(iog.get(), .fromMilliseconds(5), .awake) catch return;
        }
    }
    fn prepare(self: *Job) !void {
        if (builtin.is_test) if (self.request.test_hooks) |hooks| {
            if (hooks.before_start) |f| try f(hooks.context);
        };
    }
    fn reap(self: *Job) !bool {
        const Event = union(enum) { exit: anyerror!void, ready: anyerror!void, stop: Reason };
        var events: [3]Event = undefined;
        var selection = std.Io.Select(Event).init(iog.get(), &events);
        defer selection.cancelDiscard();
        try selection.concurrent(.exit, Job.wait, .{self});
        const preparing = if (builtin.is_test) blk: {
            if (self.request.test_hooks) |hooks| if (hooks.before_start != null) {
                try selection.concurrent(.ready, Job.prepare, .{self});
                break :blk true;
            };
            break :blk false;
        } else false;
        if (!preparing) try selection.concurrent(.stop, Job.watch, .{self});
        while (true) switch (try selection.await()) {
            .exit => |result| { try result; return false; },
            .ready => |result| {
                try result;
                self.started = now();
                try selection.concurrent(.stop, Job.watch, .{self});
            },
            .stop => {
                // Join only the waiter before touching Child's OS handle.
                // The outer selection keeps both readers active throughout
                // graceful termination, including a verbose SIGTERM handler.
                selection.cancelDiscard();
                if (self.child.id != null) try self.terminate();
                return true;
            },
        };
    }
    fn run(self: *Job, out: *Drain, err: *Drain) !bool {
        self.started = now();
        if (builtin.is_test) if (self.request.test_hooks) |hooks| {
            if (hooks.before_start != null) self.started = null;
        };
        var events: [4]Completion = undefined;
        var selection = std.Io.Select(Completion).init(iog.get(), &events);
        defer selection.cancelDiscard();
        try selection.concurrent(.out, Drain.run, .{out});
        try selection.concurrent(.err, Drain.run, .{err});
        try selection.concurrent(.exit, Job.reap, .{self});
        try selection.concurrent(.idle, Job.watchIdle, .{self});
        var drained: u8 = 0;
        var reaped = false;
        var killed = false;
        while (true) switch (try selection.await()) {
            .out, .err => |result| {
                try result;
                drained += 1;
                if (reaped and drained == 2) return killed or self.interrupted() != null;
            },
            .exit => |result| {
                killed = try result;
                reaped = true;
                self.activity.mark(now());
                self.exited.store(true, .release);
                if (drained == 2) return killed or self.interrupted() != null;
            },
            // Both ordinary and interrupted exit share an activity-rearmed
            // grace period, rather than truncating a still-writing descendant.
            .idle => {
                if (builtin.is_test) if (self.request.test_hooks) |hooks| hooks.idle_accept(hooks.context);
                // The candidate can have waited in Select's queue while a drain
                // received or appended another chunk. Only a fresh idle check
                // may finalize the inherited pipes.
                const idle = self.activity.finishIdle(now());
                if (builtin.is_test) if (self.request.test_hooks) |hooks| hooks.idle_decision(hooks.context, idle);
                if (idle) {
                    // An idle event can precede a completed drain's error in
                    // Select's queue. Join before inspecting owned drain state;
                    // cancelDiscard alone would silently discard that result.
                    selection.cancelDiscard();
                    for ([_]*Drain{ out, err }) |drain| if (drain.failure) |failure| {
                        if (failure != error.Canceled) return failure;
                    };
                    return killed or self.interrupted() != null;
                }
                try selection.concurrent(.idle, Job.watchIdle, .{self});
            },
        };
    }
    fn terminate(self: *Job) !void {
        if (builtin.os.tag == .windows) {
            // Reuse the direct-PID helper; do not create a Job or taskkill tree.
            @import("../agent_win.zig").terminateProcess(self.child.id orelse return);
            try self.wait();
        } else {
            const pid = self.child.id orelse return;
            std.posix.kill(pid, std.posix.SIG.TERM) catch |err| switch (err) {
                error.ProcessNotFound => {},
                else => return err,
            };
            const Event = union(enum) { exit: anyerror!void, timeout: void };
            var buf: [2]Event = undefined;
            var selection = std.Io.Select(Event).init(iog.get(), &buf);
            defer selection.cancelDiscard();
            try selection.concurrent(.exit, Job.wait, .{self});
            try selection.concurrent(.timeout, forceDelay, .{});
            switch (try selection.await()) {
                .exit => |result| try result,
                .timeout => {
                    selection.cancelDiscard();
                    if (self.child.id) |active_pid| {
                        std.posix.kill(active_pid, std.posix.SIG.KILL) catch |err| switch (err) {
                            error.ProcessNotFound => {},
                            else => return err,
                        };
                        try self.wait();
                    }
                },
            }
        }
    }
    fn forceDelay() void { std.Io.sleep(iog.get(), .fromSeconds(5), .awake) catch return; }
};
const Drain = struct {
    job: *Job,
    file: std.Io.File,
    is_stdout: bool = false,
    bytes: std.ArrayList(u8) = .empty,
    alloc: Allocator = std.heap.smp_allocator,
    failure: ?anyerror = null,
    fn run(self: *Drain) !void {
        defer if (builtin.is_test) if (self.job.request.test_hooks) |hooks| { if (hooks.completed) |f| f(hooks.context, self.is_stdout); };
        self.runInner() catch |err| {
            self.failure = err;
            return err;
        };
    }
    fn runInner(self: *Drain) !void {
        var buf: [8192]u8 = undefined;
        while (true) {
            const count = self.file.readStreaming(iog.get(), &.{&buf}) catch |err| switch (err) { error.EndOfStream => return, else => return err };
            if (count == 0) return;
            if (builtin.is_test) if (self.job.request.test_hooks) |hooks| { if (hooks.before_publish) |f| try f(hooks.context, self.is_stdout, buf[0..count]); };
            if (!self.job.activity.received()) return;
            defer self.job.activity.processed();
            if (builtin.is_test) if (self.job.request.test_hooks) |hooks| hooks.received(hooks.context, self.is_stdout, buf[0..count], &self.job.activity);
            const text = try decodeLossy(self.alloc, buf[0..count]);
            defer self.alloc.free(text);
            const before = self.job.total.fetchAdd(text.len, .monotonic);
            if (before > self.job.request.max_output or text.len > self.job.request.max_output - before) return error.OutputLimit;
            try self.bytes.appendSlice(self.alloc, text);
            self.job.activity.mark(now());
            if (builtin.is_test) if (self.job.request.test_hooks) |hooks| hooks.appended(hooks.context, self.is_stdout, text);
        }
    }
};
