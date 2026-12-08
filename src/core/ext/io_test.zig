//! X2a scoped root. The first test is also the real child executable's entry.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const io = @import("io.zig");
const child = @import("../../test/ext_io_child.zig");
const ready_stream = @import("../../test/ext_io_ready.zig");
const Oh = @import("ohsnap");
const alloc = std.testing.allocator;

// Unnamed tests are selected even by narrow filters (Zig 0.17 langref).
test {
    try child.entry();
}

test "EHIO Fs bounded relative and absolute reads and atomic replacement" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);
    const ports: io.Ports = .{ .fs = .{ .cwd = cwd } };
    try ports.write(alloc, "state", "first");
    try ports.write(alloc, "state", "second");
    const text = try ports.read(alloc, "state", 6);
    defer alloc.free(text);
    try std.testing.expectEqualStrings("second", text);
    try std.testing.expectError(error.FileTooLarge, ports.read(alloc, "state", 5));
    const absolute = try std.fs.path.join(alloc, &.{ cwd, "state" });
    defer alloc.free(absolute);
    const abs_text = try ports.read(alloc, absolute, 6);
    defer alloc.free(abs_text);
    try std.testing.expectEqualStrings(text, abs_text);
    try std.testing.expect(try ports.exists(alloc, "state"));
    try std.testing.expect(!try ports.exists(alloc, "missing"));
    try std.testing.expect(!try ports.exists(alloc, "state/child"));
}

test "EHIO Env snapshot owns values and Home uses the platform variable" {
    var map = std.process.Environ.Map.init(alloc);
    defer map.deinit();
    try map.put("HOME", "/synthetic/posix");
    try map.put("USERPROFILE", "C:\\synthetic\\profile");
    var snapshot = try io.Env.freeze(alloc, &map);
    defer snapshot.deinit();
    try map.put("HOME", "/changed");
    try std.testing.expectEqualStrings("/synthetic/posix", snapshot.get("HOME").?);
    const home = try (io.Home{}).fromEnv(alloc, &snapshot.map);
    defer alloc.free(home);
    try std.testing.expectEqualStrings(if (builtin.os.tag == .windows) "C:\\synthetic\\profile" else "/synthetic/posix", home);
    const long: [4000]u8 = @splat('x');
    try map.put("PZ_X2_LONG", &long);
    var large = try io.Env.freeze(alloc, &map);
    defer large.deinit();
    try std.testing.expectEqual(@as(usize, 4000), large.get("PZ_X2_LONG").?.len);
}

const Lease = struct {
    held: bool = true,
    gen: u64 = 7,
    releases: usize = 0,
    acquires: usize = 0,
    fn release(ctx: *anyopaque) !void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        try std.testing.expect(self.held);
        self.held = false;
        self.releases += 1;
    }
    fn acquire(ctx: *anyopaque) void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.held = true;
        self.acquires += 1;
    }
    fn generation(ctx: *anyopaque) u64 {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        return self.gen;
    }
    fn port(self: *@This()) io.Yield {
        return .{ .context = self, .generation = 7, .release_fn = release, .acquire_fn = acquire, .generation_fn = generation };
    }
};

test "EHIO R5 synchronous action validates without yielding execution" {
    var lease: Lease = .{};
    const ports: io.Ports = .{ .phase = .runtime, .yield = lease.port() };
    var handler = io.Yield.handler();
    defer handler.end();
    try ports.action();
    try std.testing.expect(lease.held);
    try std.testing.expectEqual(@as(usize, 0), lease.releases);
    try std.testing.expectEqual(@as(usize, 0), lease.acquires);
    lease.gen += 1;
    try std.testing.expectError(error.Stale, ports.action());
    try std.testing.expectError(error.YieldRequired, (io.Ports{ .phase = .runtime }).action());
    try std.testing.expectError(error.NotInitialized, (io.Ports{ .phase = .factory }).action());
}

test "EHIO Yield reacquires on I/O error and detects replacement after wait" {
    var lease: Lease = .{};
    const ports: io.Ports = .{ .phase = .runtime, .yield = lease.port() };
    var handler = io.Yield.handler();
    defer handler.end();
    try std.testing.expectError(error.FileNotFound, ports.read(alloc, "pz-x2-nonexistent-file", 10));
    try std.testing.expect(lease.held);
    var guard = try ports.begin();
    try std.testing.expect(!lease.held);
    lease.gen += 1;
    try std.testing.expectError(error.Stale, guard.end());
    try std.testing.expect(lease.held);
    const summary = try std.fmt.allocPrint(alloc, "release={d};acquire={d}", .{ lease.releases, lease.acquires });
    defer alloc.free(summary);
    try (Oh{}).snap(@src(),
        \\[]u8
        \\  "release=2;acquire=2"
    ).expectEqual(summary);
    try std.testing.expectError(error.Stale, ports.begin());
    const unbound: io.Ports = .{ .phase = .runtime };
    try std.testing.expectError(error.YieldRequired, unbound.read(alloc, "irrelevant", 10));
}

test "EHIO Yield guard ends once after success and stale return" {
    var lease: Lease = .{};
    const ports: io.Ports = .{ .yield = lease.port() };
    var guard = try ports.begin();
    try guard.end();
    try guard.end();
    try std.testing.expectEqual(@as(usize, 1), lease.acquires);
    var stale = try ports.begin();
    lease.gen += 1;
    try std.testing.expectError(error.Stale, stale.end());
    try stale.end();
    try std.testing.expectEqual(@as(usize, 2), lease.acquires);
    try std.testing.expect(lease.held);
}

test "EHIO factory phase permits local I/O but no actions; offline is startup only" {
    const loading: io.Ports = .{ .offline = true };
    try std.testing.expectError(error.NotInitialized, loading.action());
    try std.testing.expectError(error.StartupNetworkSkipped, loading.fetch(alloc, .{ .url = "http://127.0.0.1:1" }));
    const runtime = loading.bound(null);
    try runtime.action();
    try std.testing.expect(runtime.networkAllowed());
}

test "EHIO Clock samples wall and monotonic separately and normalizes Node timers" {
    const clock: io.Clock = .{};
    const a = clock.sample();
    try (io.Ports{}).sleep(1.9);
    const b = clock.sample();
    try std.testing.expect(b.monotonic_ns > a.monotonic_ns);
    // Wall time is an epoch timestamp, not an elapsed-time clock; it may jump.
    try std.testing.expect(a.wall_ms > 0);
    for ([_]f64{ -1, 0, std.math.nan(f64), 2147483648.0 }) |ms| try std.testing.expectEqual(@as(u32, 1), io.Clock.timerDelay(ms));
    try std.testing.expectEqual(@as(u32, 12), io.Clock.timerDelay(12.9));
}

fn fixtureEnv(mode: []const u8) !std.process.Environ.Map {
    var env = try iog.environMap(alloc);
    errdefer env.deinit();
    // Bound any adapter regression to one child generation, even under a
    // filter that accidentally excludes the fixture entry.
    if (env.get("PZ_EXT_IO_CHILD") != null) return error.FixtureRecursionPrevented;
    try env.put("PZ_EXT_IO_CHILD", mode);
    return env;
}

// A real descendant keeps the output pipe open until the idle watcher has
// selected a candidate. Events then hold a received chunk across that candidate.
const GraceRace = struct {
    server: std.Io.net.Server,
    stop: std.atomic.Value(bool) = .init(false),
    failed: std.atomic.Value(bool) = .init(false),
    candidate_once: std.atomic.Value(bool) = .init(false),
    accept_once: std.atomic.Value(bool) = .init(false),
    decision_once: std.atomic.Value(bool) = .init(false),
    busy_idle: std.atomic.Value(bool) = .init(true),
    accepted: std.atomic.Value(bool) = .init(true),
    idle_ready: std.Io.Event = .unset,
    received_ready: std.Io.Event = .unset,
    release_read: std.Io.Event = .unset,
    appended_ready: std.Io.Event = .unset,
    drain_done: std.Io.Event = .unset,
    before_publication: bool = false,
    error_mode: bool = false,
    cancelled_read: std.atomic.Value(bool) = .init(false),

    fn wait(self: *@This(), event: *std.Io.Event) bool {
        const deadline = (std.Io.Timeout{ .duration = .{ .raw = .fromSeconds(3), .clock = .awake } }).toDeadline(iog.get());
        while (!event.isSet()) event.waitTimeout(iog.get(), deadline) catch |err| {
            if (err == error.Timeout and std.Io.Clock.now(.awake, iog.get()).nanoseconds < deadline.deadline.raw.nanoseconds) continue;
            self.failed.store(true, .release);
            return false;
        };
        return true;
    }
    fn drive(self: *@This()) void {
        const connection = self.server.accept(iog.get()) catch {
            self.failed.store(true, .release);
            return;
        };
        defer connection.close(iog.get());
        if (self.stop.load(.acquire) or !self.wait(&self.idle_ready)) return;
        var buf: [1]u8 = undefined;
        var writer = connection.writer(iog.get(), &buf);
        writer.interface.writeAll("x") catch { self.failed.store(true, .release); return; };
        writer.interface.flush() catch { self.failed.store(true, .release); };
    }
    fn finish(self: *@This(), task: *std.Io.Future(void)) void {
        self.stop.store(true, .release);
        self.idle_ready.set(iog.get());
        self.received_ready.set(iog.get());
        self.release_read.set(iog.get());
        self.appended_ready.set(iog.get());
        // Cancellation owns and joins the accept operation directly. Cleanup
        // cannot depend on allocating/connecting a second socket successfully.
        task.cancel(iog.get());
    }
    fn beforePublish(raw: *anyopaque, stdout: bool, bytes: []const u8) !void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (!self.before_publication or !stdout or !std.mem.eql(u8, bytes, "late-tail")) return;
        self.received_ready.set(iog.get());
        self.release_read.wait(iog.get()) catch |e| {
            if (e == error.Canceled) self.cancelled_read.store(true, .release);
            return e;
        };
    }
    fn completed(raw: *anyopaque, stdout: bool) void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (stdout) self.drain_done.set(iog.get());
    }
    fn received(raw: *anyopaque, stdout: bool, bytes: []const u8, activity: *@import("io_proc.zig").Activity) void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (!stdout or !(std.mem.eql(u8, bytes, "late-tail") or (bytes.len != 0 and bytes[0] == 't'))) return;
        self.busy_idle.store(activity.idleAt(@intCast(std.Io.Clock.now(.awake, iog.get()).nanoseconds + std.time.ns_per_s)), .release);
        self.received_ready.set(iog.get());
        _ = self.wait(&self.release_read);
    }
    fn appended(raw: *anyopaque, stdout: bool, bytes: []const u8) void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (stdout and std.mem.eql(u8, bytes, "late-tail")) self.appended_ready.set(iog.get());
    }
    fn candidate(raw: *anyopaque) void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (self.candidate_once.swap(true, .acq_rel)) return;
        self.idle_ready.set(iog.get());
        _ = self.wait(&self.received_ready);
    }
    fn accept(raw: *anyopaque) void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (self.accept_once.swap(true, .acq_rel)) return;
        if (self.before_publication) return;
        self.release_read.set(iog.get());
        if (self.error_mode) {
            if (self.wait(&self.drain_done)) std.Io.sleep(iog.get(), .fromMilliseconds(110), .awake) catch { self.failed.store(true, .release); };
        } else _ = self.wait(&self.appended_ready);
    }
    fn decision(raw: *anyopaque, accepted: bool) void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (!self.decision_once.swap(true, .acq_rel)) self.accepted.store(accepted, .release);
    }
};

fn graceRace(check_pending: bool) !void {
    var race: GraceRace = .{ .server = try (try iog.net.parseIp("127.0.0.1", 0)).listen(iog.get(), .{ .reuse_address = true }) };
    defer race.server.deinit(iog.get());
    var driver = try std.Io.concurrent(iog.get(), GraceRace.drive, .{&race});
    defer race.finish(&driver);
    const exe = try iog.selfExePathAlloc(alloc);
    defer alloc.free(exe);
    var env = try fixtureEnv("grace-parent");
    defer env.deinit();
    var port_buf: [8]u8 = undefined;
    try env.put("PZ_X2_GRACE_PORT", try std.fmt.bufPrint(&port_buf, "{d}", .{race.server.socket.address.getPort()}));
    const hooks: @import("io_proc.zig").TestHooks = .{
        .context = &race, .received = GraceRace.received, .appended = GraceRace.appended,
        .idle_candidate = GraceRace.candidate, .idle_accept = GraceRace.accept, .idle_decision = GraceRace.decision,
    };
    const result = try (io.Ports{}).exec(alloc, .{ .command = exe, .env = &env, .timeout_ms = 4000, .test_hooks = &hooks });
    defer result.deinit(alloc);
    try std.testing.expect(!race.failed.load(.acquire));
    try std.testing.expect(race.received_ready.isSet());
    try std.testing.expect(race.decision_once.load(.acquire));
    try std.testing.expectEqualStrings("late-tail", result.stdout);
    try std.testing.expectEqual(@as(i64, 0), result.code);
    try std.testing.expect(!result.killed);
    if (check_pending) try std.testing.expect(!race.busy_idle.load(.acquire)) else try std.testing.expect(!race.accepted.load(.acquire));
}

test "EHIO R5 received output remains active before decode and append" { try graceRace(true); }
test "EHIO R5 queued idle candidate rechecks newly appended output" { try graceRace(false); }

// This child intentionally has no peer. The preceding control routes its wake
// to port zero (actual refusal); a parent watchdog bounds its blocked join.
pub fn graceCleanupFixture() !void {
    var race: GraceRace = .{ .server = try (try iog.net.parseIp("127.0.0.1", 0)).listen(iog.get(), .{}) };
    defer race.server.deinit(iog.get());
    var driver = try std.Io.concurrent(iog.get(), GraceRace.drive, .{&race});
    race.finish(&driver);
    var buf: [32]u8 = undefined;
    var writer = std.Io.File.stdout().writer(iog.get(), &buf);
    try writer.interface.writeAll("cleanup joined\n");
    try writer.interface.flush();
}

test "EHIO R6 failed grace wakeup still joins owned accept task" {
    const result = try runFixture("grace-cleanup", 2000, null);
    defer result.deinit(alloc);
    try std.testing.expect(!result.killed);
    try std.testing.expectEqual(@as(i64, 0), result.code);
    try std.testing.expectEqualStrings("cleanup joined\n", result.stdout);
}

fn graceCompletion(kind: enum { limit, oom, unpublished }) !void {
    var race: GraceRace = .{ .server = try (try iog.net.parseIp("127.0.0.1", 0)).listen(iog.get(), .{ .reuse_address = true }), .error_mode = kind != .unpublished, .before_publication = kind == .unpublished };
    defer race.server.deinit(iog.get());
    var driver = try std.Io.concurrent(iog.get(), GraceRace.drive, .{&race});
    defer race.finish(&driver);
    const exe = try iog.selfExePathAlloc(alloc);
    defer alloc.free(exe);
    var env = try fixtureEnv("grace-parent");
    defer env.deinit();
    var port_buf: [8]u8 = undefined;
    try env.put("PZ_X2_GRACE_PORT", try std.fmt.bufPrint(&port_buf, "{d}", .{race.server.socket.address.getPort()}));
    if (kind == .limit) try env.put("PZ_X2_LARGE_TAIL", "1");
    var storage: [0]u8 = .{};
    var fail_alloc = std.heap.FixedBufferAllocator.init(&storage);
    const hooks: @import("io_proc.zig").TestHooks = .{
        .context = &race, .received = GraceRace.received, .appended = GraceRace.appended,
        .before_publish = GraceRace.beforePublish, .completed = GraceRace.completed,
        .stdout_allocator = if (kind == .oom) fail_alloc.allocator() else null,
        .idle_candidate = GraceRace.candidate, .idle_accept = GraceRace.accept, .idle_decision = GraceRace.decision,
    };
    const outcome = (io.Ports{}).exec(alloc, .{ .command = exe, .env = &env, .timeout_ms = 4000, .max_output = if (kind == .limit) 1024 else 4096, .test_hooks = &hooks });
    if (kind == .unpublished) {
        const result = try outcome;
        defer result.deinit(alloc);
        try std.testing.expectEqualStrings("", result.stdout);
        try std.testing.expect(!result.killed);
        try std.testing.expect(race.cancelled_read.load(.acquire));
        // `accepted` records the idle decision when one fires. For an
        // unpublished read the drain thread is still holding the read
        // (`pending != 0`), so `finishIdle` correctly refuses and stores
        // false; when the child exits first no decision fires and it stays
        // at its initial true. Either way the read was cancelled, which is
        // what this test is about, so the decision value is not asserted.
    } else {
        if (outcome) |result| { result.deinit(alloc); return error.DrainFailureDiscarded; } else |e| {
            try std.testing.expectEqual(if (kind == .limit) error.OutputLimit else error.OutOfMemory, e);
        }
    }
    try std.testing.expect(!race.failed.load(.acquire));
    try std.testing.expect(race.received_ready.isSet());
}

test "EHIO R6 queued idle preserves actual output-limit failure" { try graceCompletion(.limit); }
test "EHIO R6 queued idle preserves actual decode allocation failure" { try graceCompletion(.oom); }
test "EHIO R6 unpublished physical read may be cancelled at Pi callback boundary" { try graceCompletion(.unpublished); }

test "EHIO R4 activity keeps the newest chunk and exit timestamp" {
    var activity: @import("io_proc.zig").Activity = .{};
    const ms = std.time.ns_per_ms;
    activity.mark(200 * ms); // new chunk publishes before an older drain resumes
    activity.mark(150 * ms);
    try std.testing.expect(!activity.idleAt(299 * ms));
    try std.testing.expect(activity.idleAt(300 * ms));
    activity.mark(250 * ms); // exit observation can also be published out of order
    activity.mark(220 * ms);
    try std.testing.expect(!activity.idleAt(349 * ms));
    try std.testing.expect(activity.idleAt(350 * ms));
}

test "EHIO R4 trace missing-parent text is discarded on stale without leaking" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    const missing = try std.fs.path.join(alloc, &.{dir, "missing", "trace"});
    defer alloc.free(missing);
    var lease: Lease = .{};
    var token = lease.port();
    const Replace = struct {
        fn acquire(raw: *anyopaque) void {
            Lease.acquire(raw);
            const l: *Lease = @ptrCast(@alignCast(raw));
            l.gen += 1;
        }
    };
    token.acquire_fn = Replace.acquire;
    try std.testing.expectError(error.Stale, (io.Ports{ .yield = token }).appendTrace(alloc, missing, "x"));
    try std.testing.expect(lease.held);
}

const CheckedAllocator = struct {
    owner: std.Thread.Id,
    active: std.atomic.Value(usize) = .init(0),
    overlap: std.atomic.Value(bool) = .init(false),
    foreign: std.atomic.Value(bool) = .init(false),
    fn enter(self: *@This()) void {
        if (self.active.fetchAdd(1, .seq_cst) != 0) self.overlap.store(true, .release);
        if (std.Thread.getCurrentId() != self.owner) {
            self.foreign.store(true, .release);
            // Widen the overlap deterministically without making the backing
            // testing allocator unsafe. Every wait is bounded.
            iog.sleepNs(10 * std.time.ns_per_ms) catch {};
        }
    }
    fn leave(self: *@This()) void { _ = self.active.fetchSub(1, .seq_cst); }
    fn allocator(self: *@This()) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = allocate, .resize = resize, .remap = remap, .free = free } };
    }
    fn allocate(raw: *anyopaque, n: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        const self: *@This() = @ptrCast(@alignCast(raw)); self.enter(); defer self.leave();
        return alloc.rawAlloc(n, alignment, ret);
    }
    fn resize(raw: *anyopaque, b: []u8, alignment: std.mem.Alignment, n: usize, ret: usize) bool {
        const self: *@This() = @ptrCast(@alignCast(raw)); self.enter(); defer self.leave();
        return alloc.rawResize(b, alignment, n, ret);
    }
    fn remap(raw: *anyopaque, b: []u8, alignment: std.mem.Alignment, n: usize, ret: usize) ?[*]u8 {
        const self: *@This() = @ptrCast(@alignCast(raw)); self.enter(); defer self.leave();
        return alloc.rawRemap(b, alignment, n, ret);
    }
    fn free(raw: *anyopaque, b: []u8, alignment: std.mem.Alignment, ret: usize) void {
        const self: *@This() = @ptrCast(@alignCast(raw)); self.enter(); defer self.leave();
        alloc.rawFree(b, alignment, ret);
    }
};

test "EHIO R4 simultaneous process streams do not share the caller allocator" {
    const exe = try iog.selfExePathAlloc(alloc);
    defer alloc.free(exe);
    var env = try fixtureEnv("pipes");
    defer env.deinit();
    var checked: CheckedAllocator = .{ .owner = std.Thread.getCurrentId() };
    const ca = checked.allocator();
    const result = try (io.Ports{}).exec(ca, .{ .command = exe, .env = &env, .timeout_ms = 3000 });
    defer result.deinit(ca);
    try std.testing.expectEqual(@as(usize, 32768), result.stdout.len);
    try std.testing.expect(!checked.overlap.load(.acquire));
    try std.testing.expect(!checked.foreign.load(.acquire));
}

fn runFixture(mode: []const u8, timeout_ms: ?u64, cancel: ?*const io.Cancel) !io.Proc.Result {
    const exe = try iog.selfExePathAlloc(alloc);
    defer alloc.free(exe);
    var env = try fixtureEnv(mode);
    defer env.deinit();
    return stripFixture(try (io.Ports{}).exec(alloc, .{ .command = exe, .env = &env, .timeout_ms = timeout_ms, .cancel = cancel }));
}
fn stripFixture(result: io.Proc.Result) !io.Proc.Result {
    errdefer result.deinit(alloc);
    // Only remove a known fixture prefix. A setup failure or signal can occur
    // before the marker; preserve its complete result and raw diagnostics.
    const at = std.mem.indexOf(u8, result.stderr, child.marker) orelse return result;
    const stderr = try alloc.dupe(u8, result.stderr[at + child.marker.len ..]);
    alloc.free(result.stderr);
    return .{ .stdout = result.stdout, .stderr = stderr, .code = result.code, .killed = result.killed };
}

const FixtureReady = struct {
    const Step = enum { accept, release, ack, validate };
    server: std.Io.net.Server,
    cancel: ?*io.Cancel,
    read_io: ?std.Io = null,
    acknowledged: bool = false,
    descendant_acknowledged: bool = false,
    sleep_fn: *const fn () anyerror!void = sleep,
    step_fn: *const fn (Step) anyerror!void = noStep,
    handshake_failure: ?anyerror = null,
    handshake_done: std.Io.Event = .unset,
    fail_clock_after_handshake: bool = false,
    prepared: std.Io.Event = .unset,
    failure: ?anyerror = null,
    fn noStep(_: Step) !void {}
    fn probe(self: *@This()) !void {
        defer self.handshake_done.set(iog.get());
        self.handshake() catch |err| {
            if (err != error.Canceled) self.handshake_failure = err;
            return err;
        };
    }
    fn handshake(self: *@This()) !void {
        try self.step_fn(.accept);
        const connection = try self.server.accept(iog.get());
        defer connection.close(iog.get());
        var buf: [1]u8 = undefined;
        var writer = connection.writer(iog.get(), &buf);
        try self.step_fn(.release);
        try writer.interface.writeAll("g");
        try writer.interface.flush();
        // The reader may append read-ahead storage to its destination vectors.
        // Keep it separate so a coalesced "tr" cannot overwrite its first byte.
        var read_buf: [1]u8 = undefined;
        var reader = connection.reader(self.read_io orelse iog.get(), &read_buf);
        try self.step_fn(.ack);
        try ready_stream.read(&reader, &buf);
        if (buf[0] == 't') {
            self.descendant_acknowledged = true;
            try ready_stream.read(&reader, &buf);
        }
        try self.step_fn(.validate);
        if (buf[0] != 'r') return error.InvalidFixtureReady;
        self.acknowledged = true;
        if (self.cancel) |cancel| cancel.set();
    }
    fn sleep() !void { try std.Io.sleep(iog.get(), .fromSeconds(5), .awake); }
    fn watchdog(self: *@This()) !void {
        if (self.fail_clock_after_handshake) {
            try self.handshake_done.wait(iog.get());
            return error.WatchdogClockFailed;
        }
        try self.sleep_fn();
    }
    fn start(raw: *anyopaque) !void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        const Event = union(enum) { ready: anyerror!void, timeout: anyerror!void };
        var buf: [2]Event = undefined;
        var selection = std.Io.Select(Event).init(iog.get(), &buf);
        defer selection.cancelDiscard();
        try selection.concurrent(.ready, probe, .{self});
        try selection.concurrent(.timeout, watchdog, .{self});
        switch (try selection.await()) {
            .ready => |result| try result,
            .timeout => |result| {
                // Join before reading the probe's stored error. A clock error
                // selected just after a handshake failure cannot replace it.
                selection.cancelDiscard();
                if (self.handshake_failure) |err| return err;
                try result;
                return error.FixtureReadinessTimeout;
            },
        }
    }
    fn prepare(raw: *anyopaque) !void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        start(raw) catch |err| {
            if (err == error.Canceled) return err;
            self.failure = err;
            self.prepared.set(iog.get());
            // Readiness and natural process completion are independent. Keep
            // Job unready, not successful, until the owning runner cancels us
            // or the child waiter wins. No request timeout is armed here.
            var pending: std.Io.Event = .unset;
            try pending.wait(iog.get());
            return error.UnexpectedFixtureWake;
        };
        self.prepared.set(iog.get());
    }
    fn outcome(self: *@This()) !void {
        try self.prepared.wait(iog.get());
        if (self.failure) |err| return err;
    }
    fn received(_: *anyopaque, _: bool, _: []const u8, _: *@import("io_proc.zig").Activity) void {}
    fn appended(_: *anyopaque, _: bool, _: []const u8) void {}
    fn idle(_: *anyopaque) void {}
    fn decision(_: *anyopaque, _: bool) void {}
};
test "EHIO readiness preserves coalesced descendant and direct acknowledgements" {
    const OperateResult = @typeInfo(@typeInfo(@FieldType(std.Io.VTable, "operate")).pointer.child).@"fn".return_type.?;
    const Coalesced = struct {
        pending: []const u8 = "tr",
        reads: usize = 0,
        coalesced: bool = false,
        fn operate(raw: ?*anyopaque, operation: std.Io.Operation) OperateResult {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (operation != .net_read) return std.Io.failing.vtable.operate(null, operation);
            self.reads += 1;
            var count: usize = 0;
            var vectors: usize = 0;
            // Deliver both ordered bytes in one read, including any read-ahead
            // vector supplied by the real Stream.Reader.
            for (operation.net_read.data) |bytes| {
                const n = @min(bytes.len, self.pending.len);
                @memcpy(bytes[0..n], self.pending[0..n]);
                self.pending = self.pending[n..];
                count += n;
                if (n != 0) vectors += 1;
                if (self.pending.len == 0) break;
            }
            self.coalesced = count == 2 and vectors == 2;
            return .{ .net_read = .{ .data_len = count, .control_len = 0, .control_truncated = false } };
        }
    };
    const native_io = iog.get();
    var probe: Coalesced = .{};
    // This reader-only Io never passes probe state to native backend callbacks.
    // All other entries retain the standard failing defaults.
    var vtable = std.Io.failing.vtable.*;
    vtable.operate = Coalesced.operate;
    var ready: FixtureReady = .{
        .server = try (try iog.net.parseIp("127.0.0.1", 0)).listen(native_io, .{}),
        .cancel = null,
        .read_io = .{ .userdata = &probe, .vtable = &vtable },
    };
    defer ready.server.deinit(native_io);
    const connection = try ready.server.socket.address.connect(native_io, .{ .mode = .stream });
    defer connection.close(native_io);
    try ready.handshake();
    const summary = try std.fmt.allocPrint(alloc, "descendant={};direct={};reads={d};coalesced={}", .{ ready.descendant_acknowledged, ready.acknowledged, probe.reads, probe.coalesced });
    defer alloc.free(summary);
    try (Oh{}).snap(@src(),
        \\[]u8
        \\  "descendant=true;direct=true;reads=1;coalesced=true"
    ).expectEqual(summary);
}
const ReadyOptions = struct {
    sleep_fn: *const fn () anyerror!void = FixtureReady.sleep,
    step_fn: *const fn (FixtureReady.Step) anyerror!void = FixtureReady.noStep,
    fail_clock_after_handshake: bool = false,
    observe_exit: bool = false,
};
const ReadyObservation = struct {
    result: io.Proc.Result,
    acknowledged: bool,
    readiness_error: ?anyerror,
};
const ReadyProcess = struct {
    request: io.Proc.Request,
    result: ?io.Proc.Result = null,
    fn run(self: *@This()) !void {
        self.result = try (io.Ports{}).exec(alloc, self.request);
    }
    fn deadline() !void { try std.Io.sleep(iog.get(), .fromSeconds(10), .awake); }
};
fn runReadyFixture(mode: []const u8, timeout_ms: ?u64, cancel: ?*io.Cancel) !io.Proc.Result {
    return runReadyWith(mode, timeout_ms, cancel, .{});
}
fn runReadyWith(mode: []const u8, timeout_ms: ?u64, cancel: ?*io.Cancel, options: ReadyOptions) !io.Proc.Result {
    return (try observeReady(mode, timeout_ms, cancel, options)).result;
}
fn observeReady(mode: []const u8, timeout_ms: ?u64, cancel: ?*io.Cancel, options: ReadyOptions) !ReadyObservation {
    const exe = try iog.selfExePathAlloc(alloc);
    defer alloc.free(exe);
    var env = try fixtureEnv(mode);
    defer env.deinit();
    var ready: FixtureReady = .{
        .server = try (try iog.net.parseIp("127.0.0.1", 0)).listen(iog.get(), .{ .reuse_address = true }),
        .cancel = cancel, .sleep_fn = options.sleep_fn, .step_fn = options.step_fn,
        .fail_clock_after_handshake = options.fail_clock_after_handshake,
    };
    defer ready.server.deinit(iog.get());
    var port_buf: [6]u8 = undefined;
    const port = try std.fmt.bufPrint(&port_buf, "{d}", .{ready.server.socket.address.getPort()});
    try env.put("PZ_X2_READY_PORT", port);
    const hooks: @import("io_proc.zig").TestHooks = .{
        .context = &ready, .before_start = FixtureReady.prepare,
        .received = FixtureReady.received, .appended = FixtureReady.appended,
        .idle_candidate = FixtureReady.idle, .idle_accept = FixtureReady.idle, .idle_decision = FixtureReady.decision,
    };
    var process: ReadyProcess = .{ .request = .{
        .command = exe, .env = &env, .timeout_ms = timeout_ms, .cancel = cancel, .test_hooks = &hooks,
    } };
    // Select transports only completion, never an owned Result that a canceled
    // selection could discard. Join every task before inspecting/freeing it.
    defer if (process.result) |result| result.deinit(alloc);
    const Event = union(enum) { process: anyerror!void, readiness: anyerror!void, deadline: anyerror!void };
    var events: [3]Event = undefined;
    var selection = std.Io.Select(Event).init(iog.get(), &events);
    defer selection.cancelDiscard();
    try selection.concurrent(.process, ReadyProcess.run, .{&process});
    try selection.concurrent(.readiness, FixtureReady.outcome, .{&ready});
    try selection.concurrent(.deadline, ReadyProcess.deadline, .{});
    while (true) switch (try selection.await()) {
        .readiness => |result| result catch |err| {
            // Diagnostic tests explicitly await natural exit even if EOF wins
            // the socket/wait race. Normal readiness callers fail immediately.
            if (!options.observe_exit) return err;
        },
        .process => |result| {
            try result;
            selection.cancelDiscard();
            if (!options.observe_exit) if (ready.failure) |err| return err;
            if (std.mem.eql(u8, mode, "descendant") and ready.acknowledged and !ready.descendant_acknowledged)
                return error.DescendantReadinessNotAcknowledged;
            const owned = process.result orelse return error.MissingFixtureResult;
            process.result = null;
            return .{ .result = try stripFixture(owned), .acknowledged = ready.acknowledged, .readiness_error = ready.failure };
        },
        .deadline => |result| {
            try result;
            return error.FixtureResultTimeout;
        },
    };
}
test "EHIO R3 readiness observes exit and stderr before connection" {
    const observed = try observeReady("ready-before-connect-error", 150, null, .{ .observe_exit = true });
    const result = observed.result;
    defer result.deinit(alloc);
    try std.testing.expect(!observed.acknowledged);
    try std.testing.expect(observed.readiness_error == null);
    // Before the marker, raw stderr also retains the Zig child-runner preamble.
    const summary = try std.fmt.allocPrint(alloc, "code={d};killed={};stdout={d};diagnostic={}", .{ result.code, result.killed, result.stdout.len, std.mem.endsWith(u8, result.stderr, "pre-connect diagnostic\n") });
    defer alloc.free(summary);
    try (Oh{}).snap(@src(),
        \\[]u8
        \\  "code=17;killed=false;stdout=0;diagnostic=true"
    ).expectEqual(summary);
}
test "EHIO R3 readiness observes exit and stderr after connection" {
    const observed = try observeReady("ready-after-connect-error", 150, null, .{ .observe_exit = true });
    const result = observed.result;
    defer result.deinit(alloc);
    try std.testing.expect(!observed.acknowledged);
    // Closing a TCP gate by process exit can send FIN or reset. Cancellation
    // by the child waiter remains distinct, not a recorded ReadFailed envelope.
    // Neither schedule may discard code18 or stderr or acknowledge readiness.
    if (observed.readiness_error) |err| if (!ready_stream.peerClosed(err)) return err;
    try (Oh{}).snap(@src(),
        \\core.ext.io_proc.Proc.Result
        \\  .stdout: []u8
        \\    ""
        \\  .stderr: []u8
        \\    "post-connect diagnostic
        \\"
        \\  .code: i64 = 18
        \\  .killed: bool = false
    ).expectEqual(result);
}
test "EHIO R4 pre-marker fixture diagnostics survive absent marker" {
    const result = try runFixture("ready-before-connect-error", 3000, null);
    defer result.deinit(alloc);
    const summary = try std.fmt.allocPrint(alloc, "code={d};killed={};diagnostic={}", .{ result.code, result.killed, std.mem.endsWith(u8, result.stderr, "pre-connect diagnostic\n") });
    defer alloc.free(summary);
    try (Oh{}).snap(@src(),
        \\[]u8
        \\  "code=17;killed=false;diagnostic=true"
    ).expectEqual(summary);
}
test "EHIO R4 POSIX pre-ack signal retains code zero and stderr" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const observed = try observeReady("ready-before-connect-signal", 150, null, .{ .observe_exit = true });
    const result = observed.result;
    defer result.deinit(alloc);
    try std.testing.expect(!observed.acknowledged);
    try std.testing.expect(observed.readiness_error == null);
    const summary = try std.fmt.allocPrint(alloc, "code={d};killed={};diagnostic={}", .{ result.code, result.killed, std.mem.endsWith(u8, result.stderr, "pre-connect signal diagnostic\n") });
    defer alloc.free(summary);
    try (Oh{}).snap(@src(),
        \\[]u8
        \\  "code=0;killed=false;diagnostic=true"
    ).expectEqual(summary);
}

fn handshakeFailure(comptime step: FixtureReady.Step) !void {
    const Failure = struct {
        fn inject(at: FixtureReady.Step) !void {
            if (at == step) return error.HandshakeStepFailed;
        }
    };
    // The live child cannot exit on its own before readiness. The second task
    // fails its clock only after the handshake failed, never as a timing race.
    try std.testing.expectError(error.HandshakeStepFailed, runReadyWith("wait", 150, null, .{
        .step_fn = Failure.inject, .fail_clock_after_handshake = true,
    }));
}
test "EHIO R4 readiness preserves accept failure before later watchdog error" { try handshakeFailure(.accept); }
test "EHIO R4 readiness preserves release-write failure before later watchdog error" { try handshakeFailure(.release); }
test "EHIO R4 readiness preserves ack-read failure before later watchdog error" { try handshakeFailure(.ack); }
test "EHIO R4 readiness preserves validation failure before later watchdog error" { try handshakeFailure(.validate); }

test "EHIO R3 readiness watchdog preserves sleep errors" {
    const Failure = struct { fn sleep() !void { return error.WatchdogClockFailed; } };
    try std.testing.expectError(error.WatchdogClockFailed, runReadyWith("ready-no-connect", 150, null, .{ .sleep_fn = Failure.sleep }));
}

test "EHIO triage timeout waits for acknowledged fixture readiness" {
    const result = try runReadyFixture("wait", 150, null);
    defer result.deinit(alloc);
    try std.testing.expect(result.killed);
    try std.testing.expectEqualStrings("ready", result.stdout);
}
test "EHIO triage abort waits for acknowledged fixture readiness" {
    var cancel: io.Cancel = .{};
    const result = try runReadyFixture("wait", 500, &cancel);
    defer result.deinit(alloc);
    try std.testing.expect(cancel.isSet());
    try std.testing.expect(result.killed);
    try std.testing.expectEqualStrings("ready", result.stdout);
}

test "EHIO R6 nested Hosts A B A retain execution lock ownership" {
    // The preceding implementation deadlocks in the innermost A. Keep that
    // real control in an owned child, where the existing timeout reaps it.
    const result = try runFixture("host-nested", 2000, null);
    defer result.deinit(alloc);
    try std.testing.expect(!result.killed);
    try std.testing.expectEqual(@as(i64, 0), result.code);
    try std.testing.expectEqualStrings("A=2 B=1\n", result.stdout);
}

test "EHIO R7 concurrent Hosts discover each other while both execute" {
    const result = try runFixture("host-cross", 2000, null);
    defer result.deinit(alloc);
    if (result.code != 0) try iog.stderrWrite(result.stderr);
    try std.testing.expect(!result.killed);
    try std.testing.expectEqual(@as(i64, 0), result.code);
    try std.testing.expectEqualStrings("cross-discovery joined\n", result.stdout);
}

test "EHIO R7 proxy cleanup joins despite a refused rescue connection" {
    // The pending-accept witness is implemented only for these OS backends.
    if (builtin.os.tag != .linux and builtin.os.tag != .windows) return error.SkipZigTest;
    const result = try runFixture("proxy-cleanup", 2000, null);
    defer result.deinit(alloc);
    if (result.code != 0) try iog.stderrWrite(result.stderr);
    try std.testing.expect(!result.killed);
    try std.testing.expectEqual(@as(i64, 0), result.code);
    try std.testing.expectEqualStrings("proxy-cleanup joined\n", result.stdout);
}

test "EHIO R8 synchronous registration visits grown handler storage in the current event" {
    const result = try runFixture("host-live", 2000, null);
    defer result.deinit(alloc);
    if (result.code != 0 or result.stdout.len == 0) try iog.stderrWrite(result.stderr);
    try std.testing.expect(!result.killed);
    try std.testing.expectEqual(@as(i64, 0), result.code);
    try std.testing.expectEqualStrings("live handlers=32 current and next event\n", result.stdout);
}

test "EHIO R8 Proxy cleanup preserves a completed non-cancellation worker error" {
    const result = try runFixture("proxy-error", 2000, null);
    defer result.deinit(alloc);
    if (result.code != 0 or result.stdout.len == 0) try iog.stderrWrite(result.stderr);
    try std.testing.expect(!result.killed);
    try std.testing.expectEqual(@as(i64, 0), result.code);
    try std.testing.expectEqualStrings("proxy worker error preserved\n", result.stdout);
}

test "EHIO R8 discovery overlaps actual publication and allocator retirement" {
    const result = try runFixture("registry-overlap", 2000, null);
    defer result.deinit(alloc);
    if (result.code != 0 or result.stdout.len == 0) try iog.stderrWrite(result.stderr);
    try std.testing.expect(!result.killed);
    try std.testing.expectEqual(@as(i64, 0), result.code);
    try std.testing.expectEqualStrings("registry scan contended publication; retirement reentered\n", result.stdout);
}

test "EHIO R8 Proxy cancellation joins before native accept submission" {
    const result = try runFixture("proxy-not-started", 2000, null);
    defer result.deinit(alloc);
    if (result.code != 0 or result.stdout.len == 0) try iog.stderrWrite(result.stderr);
    try std.testing.expect(!result.killed);
    try std.testing.expectEqual(@as(i64, 0), result.code);
    try std.testing.expectEqualStrings("proxy accept not submitted; cancellation joined\n", result.stdout);
}

test "EHIO R8 discovery observes committed instances while a first factory is running" {
    const result = try runFixture("factory-unpublished", 2000, null);
    defer result.deinit(alloc);
    if (result.code != 0 or result.stdout.len == 0) try iog.stderrWrite(result.stderr);
    try std.testing.expect(!result.killed);
    try std.testing.expectEqual(@as(i64, 0), result.code);
    try std.testing.expectEqualStrings("factory absent until publication; failed registration discarded\n", result.stdout);
}

fn expectGateFailure(mode: []const u8, failure: []const u8) !void {
    const result = try runFixture(mode, 2000, null);
    defer result.deinit(alloc);
    try std.testing.expect(!result.killed);
    try std.testing.expectEqual(@as(i64, 1), result.code);
    try std.testing.expectEqualStrings(failure, result.stderr);
}
test "EHIO triage registry load failure releases the discovery gate" {
    try expectGateFailure("registry-load-error", "OutOfMemory\n");
}
test "EHIO triage registry spawn failure disarms cleanup reentry" {
    try expectGateFailure("registry-spawn-error", "SystemResources\n");
}
test "EHIO triage unpublished load failure releases the entry gate" {
    try expectGateFailure("factory-load-error", "OutOfMemory\n");
}
test "EHIO triage accept worker failure is reported before witness polling" {
    try expectGateFailure("proxy-accept-error", "SystemResources\n");
}

test "EHIO R3 witness failure prefers a worker completing inside the probe" {
    try expectGateFailure("proxy-witness-race", "SystemResources\n");
}
test "EHIO R3 witness failure remains visible while the worker is pending" {
    try expectGateFailure("proxy-witness-error", "WitnessProbeFailed\n");
}

test "EH30 missing executable resolves code one with empty output and Node spawn text" {
    const result = try (io.Ports{}).exec(alloc, .{ .command = "pz-x2-command-that-does-not-exist" });
    defer result.deinit(alloc);
    try (Oh{}).snap(@src(),
        \\core.ext.io_proc.Proc.Result
        \\  .stdout: []u8
        \\    ""
        \\  .stderr: []u8
        \\    ""
        \\  .code: i64 = 1
        \\  .killed: bool = false
    ).expectEqual(result);
    const text = try io.Proc.missingText(alloc, "missing");
    defer alloc.free(text);
    try std.testing.expectEqualStrings("spawn missing ENOENT", text);
}

test "EH30 pre-aborted missing spawn preserves the killed flag" {
    var cancel: io.Cancel = .{};
    cancel.set();
    const result = try (io.Ports{}).exec(alloc, .{ .command = "pz-x2-command-that-does-not-exist", .cancel = &cancel });
    defer result.deinit(alloc);
    try (Oh{}).snap(@src(),
        \\core.ext.io_proc.Proc.Result
        \\  .stdout: []u8
        \\    ""
        \\  .stderr: []u8
        \\    ""
        \\  .code: i64 = 1
        \\  .killed: bool = true
    ).expectEqual(result);
}

test "EHIO R5 overlong absolute executable exhausts lookup with empty code one" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const component: [300]u8 = @splat('x');
    const command = try std.fs.path.join(alloc, &.{ root, &component, "missing.exe" });
    defer alloc.free(command);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    const result = try (io.Ports{}).exec(alloc, .{ .command = command, .env = &env });
    defer result.deinit(alloc);
    try (Oh{}).snap(@src(),
        \\core.ext.io_proc.Proc.Result
        \\  .stdout: []u8
        \\    ""
        \\  .stderr: []u8
        \\    ""
        \\  .code: i64 = 1
        \\  .killed: bool = false
    ).expectEqual(result);
}

test "EHIO R5 bad absolute PATH entry cannot hide a later executable" {
    const exe = try iog.selfExePathAlloc(alloc);
    defer alloc.free(exe);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const component: [300]u8 = @splat('x');
    const bad = try std.fs.path.join(alloc, &.{ root, &component });
    defer alloc.free(bad);
    const path = try std.fmt.allocPrint(alloc, "{s}{c}{s}", .{ bad, @as(u8, if (builtin.os.tag == .windows) ';' else ':'), std.fs.path.dirname(exe).? });
    defer alloc.free(path);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("PATH", path);
    const found = (try (io.Proc{}).resolve(alloc, std.fs.path.basename(exe), &env)) orelse return error.TestUnexpectedResult;
    defer alloc.free(found);
    try std.testing.expectEqualStrings(exe, found);
    var fail = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, (io.Proc{}).resolve(fail.allocator(), exe, &env));
}

test "EH30 resolve uses absolute PATH entries never cwd relative entries or cmd shims" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const name = if (builtin.os.tag == .windows) "x2.exe" else "x2";
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = name, .data = "not actually executable" });
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("PATH", if (builtin.os.tag == .windows) ";.;relative" else ":.:relative");
    try std.testing.expect((try (io.Proc{}).resolve(alloc, "x2", &env)) == null);
    try env.put("PATH", root);
    if (builtin.os.tag == .windows) {
        const found = (try (io.Proc{}).resolve(alloc, "x2", &env)) orelse return error.TestUnexpectedResult;
        defer alloc.free(found);
        try std.testing.expect(std.fs.path.isAbsolute(found));
        const absolute_base = try std.fs.path.join(alloc, &.{ root, "x2" });
        defer alloc.free(absolute_base);
        const absolute_found = (try (io.Proc{}).resolve(alloc, absolute_base, &env)) orelse return error.TestUnexpectedResult;
        defer alloc.free(absolute_found);
        try std.testing.expectEqualStrings(found, absolute_found);
        try tmp.dir.writeFile(iog.get(), .{ .sub_path = "shim.cmd", .data = "@echo off" });
        try env.put("PATHEXT", ".CMD;.EXE");
        try std.testing.expect((try (io.Proc{}).resolve(alloc, "shim", &env)) == null);
    } else {
        try std.testing.expect((try (io.Proc{}).resolve(alloc, "x2", &env)) == null); // not executable
    }
    try std.testing.expectError(error.RelativeExecutable, (io.Proc{}).resolve(alloc, "./x2", &env));
}

test "EH30 real child drains both streams decodes output and preserves exit status" {
    const result = try runFixture("output", 3000, null);
    defer result.deinit(alloc);
    const summary = try std.fmt.allocPrint(alloc, "{s}|{s}|{d}|{}", .{ result.stdout, result.stderr, result.code, result.killed });
    defer alloc.free(summary);
    try (Oh{}).snap(@src(),
        \\[]u8
        \\  "hello �|diagnostic|7|false"
    ).expectEqual(summary);
    const pipes = try runFixture("pipes", 3000, null);
    defer pipes.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 32768), pipes.stdout.len);
    try std.testing.expectEqual(@as(usize, 32768), pipes.stderr.len);
}

test "EH30 real child timeout and abort return partial output" {
    const timed = try runReadyFixture("wait", 150, null);
    defer timed.deinit(alloc);
    try std.testing.expect(timed.killed);
    try std.testing.expectEqual(@as(i64, if (builtin.os.tag == .windows) 1 else 0), timed.code);
    try std.testing.expectEqualStrings("ready", timed.stdout);
    var cancel: io.Cancel = .{};
    // The readiness callback sets cancel only after the child's acknowledgement.
    const aborted = try runReadyFixture("wait", null, &cancel);
    defer aborted.deinit(alloc);
    try std.testing.expect(aborted.killed);
    try std.testing.expectEqualStrings("ready", aborted.stdout);
}

test "EHIO R4 descendant readiness precedes the direct child acknowledgement" {
    const result = try runReadyFixture("descendant", 150, null);
    defer result.deinit(alloc);
    try std.testing.expect(result.killed);
    try std.testing.expectEqualStrings("readyxxxxxxxx", result.stdout);
}

test "EH30 timeout keeps draining active inherited pipes until their idle grace" {
    const result = try runReadyFixture("descendant", 150, null);
    defer result.deinit(alloc);
    try std.testing.expect(result.killed);
    try std.testing.expectEqualStrings("readyxxxxxxxx", result.stdout);
}

test "EH30 POSIX SIGTERM output drains during graceful termination" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const result = try runReadyFixture("term-output", 150, null);
    defer result.deinit(alloc);
    try std.testing.expect(result.killed);
    try std.testing.expectEqual(@as(i64, 23), result.code);
    try std.testing.expectEqual(@as(usize, 5 + 32 * 4096), result.stdout.len);
}

test "EH30 output cap is a named failure not silent truncation" {
    const exe = try iog.selfExePathAlloc(alloc);
    defer alloc.free(exe);
    var env = try fixtureEnv("pipes");
    defer env.deinit();
    try std.testing.expectError(error.OutputLimit, (io.Ports{}).exec(alloc, .{ .command = exe, .env = &env, .max_output = 32, .timeout_ms = 3000 }));
}

test "EHIO Home and per-call Env reads yield and own their results" {
    var lease: Lease = .{};
    var map = std.process.Environ.Map.init(alloc);
    defer map.deinit();
    try map.put("VALUE", "load");
    var frozen = try io.Env.freeze(alloc, &map);
    defer frozen.deinit();
    const Read = struct {
        lease: *Lease,
        env: *std.process.Environ.Map,
        fn get(ctx: ?*anyopaque, a: std.mem.Allocator, key: []const u8) !?[]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            try std.testing.expect(!self.lease.held);
            return if (self.env.get(key)) |value| try a.dupe(u8, value) else null;
        }
        fn home(ctx: ?*anyopaque, a: std.mem.Allocator) ![]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            try std.testing.expect(!self.lease.held);
            return a.dupe(u8, "account-home");
        }
    };
    var read: Read = .{ .lease = &lease, .env = &map };
    const ports: io.Ports = .{
        .yield = lease.port(),
        .env = .{ .context = &read, .get_fn = Read.get },
        .home = .{ .context = &read, .get_fn = Read.home },
    };
    var handler = io.Yield.handler();
    defer handler.end();
    try map.put("VALUE", "runtime");
    const value = (try ports.getenv(alloc, "VALUE")) orelse return error.TestUnexpectedResult;
    defer alloc.free(value);
    try map.put("VALUE", "changed-again");
    try std.testing.expectEqualStrings("runtime", value);
    try std.testing.expectEqualStrings("load", frozen.get("VALUE").?);
    const home = try ports.homePath(alloc);
    defer alloc.free(home);
    try std.testing.expectEqualStrings("account-home", home);
    try std.testing.expect(lease.held);
    try std.testing.expectEqual(@as(usize, 2), lease.acquires);
}

test "EHIO Home empty override uses the account profile not the other platform variable" {
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put(if (builtin.os.tag == .windows) "HOME" else "USERPROFILE", "not-the-platform-home");
    try env.put(if (builtin.os.tag == .windows) "USERPROFILE" else "HOME", "");
    const home = try (io.Home{}).fromEnv(alloc, &env);
    defer alloc.free(home);
    try std.testing.expect(home.len != 0);
    try std.testing.expect(std.fs.path.isAbsolute(home));
}

test "EH30 POSIX resolver requires executable permission" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const f = try tmp.dir.createFile(iog.get(), "owned", .{});
    defer f.close(iog.get());
    try f.setPermissions(iog.get(), @fromBackingInt(0o700));
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("PATH", root);
    const found = (try (io.Proc{}).resolve(alloc, "owned", &env)) orelse return error.TestUnexpectedResult;
    defer alloc.free(found);
    try std.testing.expect(std.fs.path.isAbsolute(found));
    try f.setPermissions(iog.get(), @fromBackingInt(0o600));
    try std.testing.expect((try (io.Proc{}).resolve(alloc, "owned", &env)) == null);
}

test "EHIO bounded inputs fail before I/O or environment copying" {
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    const huge = try alloc.alloc(u8, io.Env.max_bytes + 1);
    defer alloc.free(huge);
    @memset(huge, 'x');
    try env.put("OVERSIZED", huge);
    try std.testing.expectError(error.EnvironmentTooLarge, io.Env.freeze(alloc, &env));
    try std.testing.expectError(error.InvalidEnvironment, (io.Env{}).get(alloc, "bad\x00key"));
    const ports: io.Ports = .{};
    try std.testing.expectError(error.FileTooLarge, ports.read(alloc, "not-opened", io.Fs.max_bytes + 1));
    try std.testing.expectError(error.InvalidPath, ports.write(alloc, "", "data"));
    try std.testing.expectError(error.InvalidDeadline, ports.exec(alloc, .{ .command = "not-spawned", .timeout_ms = std.math.maxInt(u64) }));
    try std.testing.expectError(error.InvalidHttpInput, ports.fetch(alloc, .{ .url = "http://127.0.0.1:1/", .max_body = io.Http.max_bytes + 1 }));
}

test "EHIO owned Env Home Fs and proxy results survive allocation failures" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(iog.get(), .{ .sub_path = "payload", .data = "content" });
    const cwd = try iog.realpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(cwd);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", "/synthetic/home");
    try env.put("USERPROFILE", "C:\\synthetic\\profile");
    try env.put("HTTP_PROXY", "http://127.0.0.1:1");
    const Check = struct {
        fn run(a: std.mem.Allocator, source: *const std.process.Environ.Map, root: []const u8) !void {
            var snapshot = try io.Env.freeze(a, source);
            defer snapshot.deinit();
            const home = try (io.Home{}).fromEnv(a, &snapshot.map);
            defer a.free(home);
            const body = try (io.Ports{ .fs = .{ .cwd = root } }).read(a, "payload", 7);
            defer a.free(body);
            const proxy = (try io.Http.proxyFor(a, "http://example.com/", &snapshot.map)) orelse return error.TestUnexpectedResult;
            defer a.free(proxy);
        }
    };
    try std.testing.checkAllAllocationFailures(alloc, Check.run, .{ &env, cwd });
}

test "EHIO unsupported detached backend fails explicitly and reacquires the lease" {
    var lease: Lease = .{};
    const ports: io.Ports = .{ .yield = lease.port() };
    var handler = io.Yield.handler();
    defer handler.end();
    try std.testing.expectError(error.DetachedSpawnUnavailable, ports.detached(alloc, .{ .command = "unused" }));
    try std.testing.expect(lease.held);
    try std.testing.expectEqual(@as(usize, 1), lease.acquires);
}

comptime {
    _ = @import("io_http_test.zig");
    _ = @import("io_http_extra_test.zig");
    _ = @import("io_http_cancel_test.zig");
}

const AccessProbe = struct {
    code: u16,
    calls: usize = 0,
    fn override(raw: *anyopaque, _: []const u8, actual: u16) u16 {
        const self: *@This() = @ptrCast(@alignCast(raw));
        std.debug.assert(actual == 0); // the actual running executable passed stat and access
        self.calls += 1;
        return self.code;
    }
};
fn accessFailure(code: std.posix.E, expected: ?anyerror) !void {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const exe = try iog.selfExePathAlloc(alloc);
    defer alloc.free(exe);
    var env = try iog.environMap(alloc);
    defer env.deinit();
    var probe: AccessProbe = .{ .code = @intFromEnum(code) };
    const hook: io.Proc.AccessHook = .{ .context = &probe, .errno_fn = AccessProbe.override };
    const outcome = (io.Proc{ .test_access = &hook }).resolve(alloc, exe, &env);
    if (expected) |e| {
        if (outcome) |path| { if (path) |p| alloc.free(p); return error.AccessResourceFailureDiscarded; } else |err| try std.testing.expectEqual(e, err);
    } else try std.testing.expect((try outcome) == null);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    probe.calls = 0;
    const executed = (io.Ports{ .proc = .{ .test_access = &hook } }).exec(alloc, .{ .command = exe, .env = &env });
    if (expected) |e| {
        if (executed) |result| {
            result.deinit(alloc);
            return error.AccessResourceFailureDiscarded;
        } else |err| try std.testing.expectEqual(e, err);
    } else {
        const result = try executed;
        defer result.deinit(alloc);
        try (Oh{}).snap(@src(),
            \\core.ext.io_proc.Proc.Result
            \\  .stdout: []u8
            \\    ""
            \\  .stderr: []u8
            \\    ""
            \\  .code: i64 = 1
            \\  .killed: bool = false
        ).expectEqual(result);
    }
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
}
test "EHIO R6 access resource errno is not a lookup miss" { try accessFailure(.NOMEM, error.SystemResources); }
test "EHIO R6 access denied remains a lookup miss" { try accessFailure(.ACCES, null); }
// Deliberate host contract: path/name misses continue; resource and I/O errors do not.
test "EHIO triage NameTooLong lookup contract" { try accessFailure(.NAMETOOLONG, null); }
test "EHIO triage lookup IO errors propagate" { try accessFailure(.IO, error.InputOutput); }
