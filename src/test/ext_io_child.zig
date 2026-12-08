//! Tiny real Zig child for extension Proc tests. Self-hosted by the scoped
//! test executable, so the Windows runner needs no second compiler invocation.
//! The unnamed entry test must precede the parent tests in its root. Unnamed
//! tests remain selected under narrow Zig test filters.
const std = @import("std");
const iog = @import("iog");
const builtin = @import("builtin");
const ready_stream = @import("ext_io_ready.zig");
pub const marker = "\x1ePZ_EXT_IO_CHILD\x1e";

pub fn main(init: std.process.Init) !void {
    iog.init(init.io);
    try entry();
}

pub fn entry() !void {
    var env = try iog.environMap(std.heap.smp_allocator);
    defer env.deinit();
    const mode = env.get("PZ_EXT_IO_CHILD") orelse return;
    const startup_failure = std.StaticStringMap(enum { before, after, no_connect, signal }).initComptime(.{
        .{ "ready-before-connect-error", .before }, .{ "ready-after-connect-error", .after }, .{ "ready-no-connect", .no_connect }, .{ "ready-before-connect-signal", .signal },
    }).get(mode);
    if (startup_failure) |failure| switch (failure) {
        .before => { try iog.stderrWrite("pre-connect diagnostic\n"); std.process.exit(17); },
        .signal => {
            if (builtin.os.tag == .windows) return error.InvalidFixtureMode;
            try iog.stderrWrite("pre-connect signal diagnostic\n");
            const Signal = struct { extern "c" fn raise(c_int) c_int; };
            if (Signal.raise(@intCast(@intFromEnum(std.posix.SIG.TERM))) != 0) return error.SignalRaiseFailed;
            return error.SignalDidNotTerminate;
        },
        .after, .no_connect => {},
    };
    // Tests can hold startup before even the fixture marker. Only an explicit
    // parent release permits entry; elapsed scheduling time is not readiness.
    const gated = std.StaticStringMap(void).initComptime(.{ .{ "wait", {} }, .{ "descendant", {} }, .{ "term-output", {} }, .{ "ready-after-connect-error", {} } });
    const readiness: ?std.Io.net.Stream = if (gated.has(mode)) (if (env.get("PZ_X2_READY_PORT")) |port| try startupGate(port) else null) else null;
    defer if (readiness) |connection| connection.close(iog.get());
    try iog.stderrWrite(marker);
    if (startup_failure) |failure| switch (failure) {
        .before, .signal => {},
        .after => { try iog.stderrWrite("post-connect diagnostic\n"); std.process.exit(18); },
        .no_connect => { try iog.sleepNs(5 * std.time.ns_per_s); return; },
    };
    const witness = std.StaticStringMap(bool).initComptime(.{ .{ "proxy-witness-race", true }, .{ "proxy-witness-error", false } });
    if (witness.get(mode)) |complete| {
        @import("../core/ext/io_http_extra_test.zig").proxyWitnessRaceFixture(complete) catch |e| fixtureFailure(e);
        return;
    }
    const Mode = enum { output, pipes, wait, descendant, tail, term_output, grace_parent, grace_tail, host_nested, grace_cleanup, host_cross, proxy_cleanup, host_live, proxy_error, registry_overlap, proxy_not_started, factory_unpublished, registry_load_error, registry_spawn_error, factory_load_error, proxy_accept_error };
    const modes = std.StaticStringMap(Mode).initComptime(.{
        .{ "output", .output }, .{ "pipes", .pipes }, .{ "wait", .wait },
        .{ "descendant", .descendant }, .{ "tail", .tail }, .{ "term-output", .term_output },
        .{ "grace-parent", .grace_parent }, .{ "grace-tail", .grace_tail },
        .{ "host-nested", .host_nested }, .{ "grace-cleanup", .grace_cleanup },
        .{ "host-cross", .host_cross }, .{ "proxy-cleanup", .proxy_cleanup },
        .{ "host-live", .host_live }, .{ "proxy-error", .proxy_error },
        .{ "registry-overlap", .registry_overlap },
        .{ "proxy-not-started", .proxy_not_started },
        .{ "factory-unpublished", .factory_unpublished },
        .{ "registry-load-error", .registry_load_error },
        .{ "registry-spawn-error", .registry_spawn_error },
        .{ "factory-load-error", .factory_load_error },
        .{ "proxy-accept-error", .proxy_accept_error },
    });
    switch (modes.get(mode) orelse return error.InvalidFixtureMode) {
        .host_nested => try nestedHosts(),
        .host_cross => try crossHosts(),
        .proxy_cleanup => @import("../core/ext/io_http_extra_test.zig").proxyCleanupFixture() catch |err| fixtureFailure(err),
        .proxy_error => @import("../core/ext/io_http_extra_test.zig").proxyErrorFixture() catch |err| fixtureFailure(err),
        .host_live => liveHandlers() catch |err| fixtureFailure(err),
        .registry_overlap => registryOverlap() catch |err| fixtureFailure(err),
        .proxy_not_started => @import("../core/ext/io_http_extra_test.zig").proxyNotStartedFixture() catch |err| fixtureFailure(err),
        .factory_unpublished => unpublishedFactory(false) catch |err| fixtureFailure(err),
        .registry_load_error => registryCase(true, .load) catch |err| fixtureFailure(err),
        .registry_spawn_error => registryCase(true, .spawn) catch |err| fixtureFailure(err),
        .factory_load_error => unpublishedFactory(true) catch |err| fixtureFailure(err),
        .proxy_accept_error => @import("../core/ext/io_http_extra_test.zig").proxyAcceptErrorFixture() catch |err| fixtureFailure(err),
        .grace_cleanup => try @import("../core/ext/io_test.zig").graceCleanupFixture(),
        .output => {
            try iog.stdoutWrite("hello \xff");
            try iog.stderrWrite("diagnostic");
            std.process.exit(7);
        },
        .pipes => {
            const chunk: [4096]u8 = @splat('x');
            for (0..8) |_| {
                try iog.stdoutWrite(&chunk);
                try iog.stderrWrite(&chunk);
            }
        },
        .wait => {
            try iog.stdoutWrite("ready");
            try acknowledgeReady(readiness);
            try iog.sleepNs(5 * std.time.ns_per_s);
        },
        .descendant => try descendant(&env, readiness),
        .tail => try inheritedTail(&env),
        .grace_parent => {
            const exe = try iog.selfExePathAlloc(std.heap.smp_allocator);
            defer std.heap.smp_allocator.free(exe);
            try env.put("PZ_EXT_IO_CHILD", "grace-tail");
            _ = try std.process.spawn(iog.get(), .{ .argv = &.{exe}, .environ_map = &env, .stdin = .ignore });
        },
        .grace_tail => {
            const port = try std.fmt.parseInt(u16, env.get("PZ_X2_GRACE_PORT") orelse return error.MissingFixturePort, 10);
            var address = try iog.net.parseIp("127.0.0.1", port);
            const connection = try address.connect(iog.get(), .{ .mode = .stream });
            defer connection.close(iog.get());
            var buf: [1]u8 = undefined;
            var reader = connection.reader(iog.get(), &buf);
            try reader.interface.readSliceAll(&buf);
            if (env.get("PZ_X2_LARGE_TAIL") != null) {
                const large: [8192]u8 = @splat('t');
                try iog.stdoutWrite(&large);
            } else try iog.stdoutWrite("late-tail");
        },
        .term_output => {
            if (builtin.os.tag == .windows) return error.InvalidFixtureMode;
            const act: std.posix.Sigaction = .{
                .handler = .{ .handler = termOutput },
                .mask = std.mem.zeroes(std.posix.sigset_t),
                .flags = 0,
            };
            std.posix.sigaction(std.posix.SIG.TERM, &act, null);
            try iog.stdoutWrite("ready");
            try acknowledgeReady(readiness);
            try iog.sleepNs(5 * std.time.ns_per_s);
        },
    }
    std.process.exit(0);
}

fn descendant(env: *std.process.Environ.Map, readiness: ?std.Io.net.Stream) !void {
    var server = try (try iog.net.parseIp("127.0.0.1", 0)).listen(iog.get(), .{ .reuse_address = true });
    defer server.deinit(iog.get());
    var port_buf: [6]u8 = undefined;
    try env.put("PZ_X2_TAIL_PORT", try std.fmt.bufPrint(&port_buf, "{d}", .{server.socket.address.getPort()}));
    try env.put("PZ_EXT_IO_CHILD", "tail");
    const exe = try iog.selfExePathAlloc(std.heap.smp_allocator);
    defer std.heap.smp_allocator.free(exe);
    _ = try std.process.spawn(iog.get(), .{ .argv = &.{exe}, .environ_map = env, .stdin = .ignore });
    const connection = try server.accept(iog.get());
    defer connection.close(iog.get());
    var buf: [1]u8 = undefined;
    var reader = connection.reader(iog.get(), &buf);
    try ready_stream.read(&reader, &buf);
    if (buf[0] != 't') return error.InvalidDescendantReady;
    // Forward the descendant's actual acknowledgement, then acknowledge this
    // child. The parent cannot arm its timeout before both have entered.
    const parent = readiness orelse return error.MissingFixtureReadiness;
    var writer = parent.writer(iog.get(), &buf);
    try writer.interface.writeAll("t");
    try writer.interface.flush();
    try iog.stdoutWrite("ready");
    try acknowledgeReady(readiness);
    // Parent-owned timeout bounds this gate. Keep the socket alive until this
    // direct process is terminated; its EOF releases the inherited-pipe tail.
    var gate: std.Io.Event = .unset;
    try gate.wait(iog.get());
    return error.UnreleasedDescendantGate;
}
fn inheritedTail(env: *const std.process.Environ.Map) !void {
    const port = try std.fmt.parseInt(u16, env.get("PZ_X2_TAIL_PORT") orelse return error.MissingTailPort, 10);
    const address = try iog.net.parseIp("127.0.0.1", port);
    const connection = try address.connect(iog.get(), .{ .mode = .stream });
    defer connection.close(iog.get());
    var buf: [1]u8 = undefined;
    var writer = connection.writer(iog.get(), &buf);
    try writer.interface.writeAll("t");
    try writer.interface.flush();
    var reader = connection.reader(iog.get(), &buf);
    try ready_stream.waitClosed(&reader);
    // FIN or typed peer reset releases this gate after direct-child exit.
    // Cancellation and unrelated failures must not release the tail. All
    // eight inherited-pipe bytes are one bounded write after that boundary.
    try iog.stdoutWrite("xxxxxxxx");
}

fn startupGate(port_text: []const u8) !std.Io.net.Stream {
    const port = try std.fmt.parseInt(u16, port_text, 10);
    const address = try iog.net.parseIp("127.0.0.1", port);
    const connection = try address.connect(iog.get(), .{ .mode = .stream });
    errdefer connection.close(iog.get());
    var buf: [1]u8 = undefined;
    var reader = connection.reader(iog.get(), &buf);
    try ready_stream.read(&reader, &buf);
    if (buf[0] != 'g') return error.InvalidStartupRelease;
    return connection;
}
fn acknowledgeReady(connection: ?std.Io.net.Stream) !void {
    if (connection) |stream| {
        var buf: [1]u8 = undefined;
        var writer = stream.writer(iog.get(), &buf);
        try writer.interface.writeAll("r");
        try writer.interface.flush();
    }
}

fn fixtureFailure(err: anyerror) noreturn {
    iog.stderrWrite(@errorName(err)) catch |write_err| @panic(@errorName(write_err));
    iog.stderrWrite("\n") catch |write_err| @panic(@errorName(write_err));
    std.process.exit(1);
}

fn liveHandlers() !void {
    const host = @import("../core/ext/host.zig");
    const api = @import("../core/ext/api.zig");
    const load = @import("../core/ext/load.zig");
    const State = struct {
        var total: usize = 2;
        const Self = @This();
        const Item = struct { owner: *Self = undefined, id: u8 = 0 };
        pi: api.Api = undefined,
        seen: [32]u8 = @splat(255),
        len: usize = 0,
        added: bool = false,
        errors: usize = 0,
        initial: usize = 1,
        target: usize = 2,
        fn add(self: *@This(), id: u8) !void {
            const item = try self.pi.state(Item);
            item.* = .{ .owner = self, .id = id };
            try self.pi.on(.before_provider_request, Item, item, call);
        }
        fn call(item: *Item, _: *api.BeforeRequest, _: *api.Ctx) !api.Result {
            const self = item.owner;
            self.seen[self.len] = item.id;
            self.len += 1;
            if (!self.added) {
                self.added = true;
                // Exceed the captured list's capacity during the first callback.
                const old_capacity = self.pi.instance.handlers.get(.before_provider_request).capacity;
                const old_address = @intFromPtr(self.pi.instance.handlers.get(.before_provider_request).items.ptr);
                for (self.initial..self.target) |id| try self.add(@intCast(id));
                if (self.target == 32 and self.pi.instance.handlers.get(.before_provider_request).capacity <= old_capacity) return error.NoHandlerGrowth;
                if (self.target == 32 and @intFromPtr(self.pi.instance.handlers.get(.before_provider_request).items.ptr) == old_address) return error.NoHandlerRelocation;
            }
            if (item.id == 0) return error.RegisteringHandlerFailed;
            return .keep;
        }
        fn report(raw: ?*anyopaque, diagnostic: @import("../core/ext/err.zig").ExtError) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (!std.mem.eql(u8, diagnostic.message, "RegisteringHandlerFailed")) return error.UnexpectedHandlerError;
            self.errors += 1;
        }
        fn init(pi: *api.Api) !void {
            const self = try pi.state(@This());
            self.* = .{ .pi = pi.*, .target = total, .initial = if (total == 32) 8 else 1 };
            for (0..self.initial) |id| try self.add(@intCast(id));
        }
    };
    const ext: load.Ext = .{ .id = "live", .pins = &.{}, .init = State.init };
    for ([_]usize{ 2, 32 }) |total| {
    State.total = total;
    var h = host.Host.init(std.heap.smp_allocator, .{});
    defer h.deinit();
    _ = try h.load(&.{.{ .ext = &ext, .resource_path = "live.ts", .display_path = "live.ts" }});
    const first = h.insts.items[0].handlers.get(.before_provider_request).items[0];
    const item: *State.Item = @ptrCast(@alignCast(first.state));
    h.opts.sink = .{ .ptr = item.owner, .reportFn = State.report };
    var payload: @import("../core/ext/value.zig").Value = .null;
    for (0..2) |_| {
        item.owner.len = 0;
        try h.beforeRequest(std.heap.smp_allocator, &payload, null);
        if (item.owner.len != total) return error.CurrentEventSkippedRegistration;
        for (item.owner.seen[0..total], 0..) |id, expected| if (id != expected) return error.HandlerOrderChanged;
    }
    if (item.owner.errors != 2) return error.HandlerErrorOwnershipChanged;
    }
    try iog.stdoutWrite("live handlers=32 current and next event\n");
}

const RegistryProbe = struct {
    const Host = @import("../core/ext/host.zig").Host;
    const api = @import("../core/ext/api.zig");
    const load = @import("../core/ext/load.zig");
    var active: ?*@This() = null;
    h: *Host,
    native_io: std.Io,
    start: std.Io.Event = .unset,
    contended: std.Io.Event = .unset,
    once: std.atomic.Value(bool) = .init(true),
    retired: std.atomic.Value(bool) = .init(false),
    contention_seen: std.atomic.Value(bool) = .init(false),
    watch_retirement: bool = false,
    retired_address: usize,
    reentered: bool = false,
    early_retirement: bool = false,
    failure: ?anyerror = null,
    fail_allocate: bool = false,
    fn observe(raw: *anyopaque) void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (!self.once.swap(false, .acq_rel)) return;
        self.start.set(self.native_io);
        // Only a failed acquisition of this exact registry mutex acknowledges
        // the real publisher. No writer-start event is used as that proof.
        self.contended.waitUncancelable(self.native_io);
        self.early_retirement = self.retired.load(.acquire);
    }
    fn wait(userdata: ?*anyopaque, ptr: *const u32, expected: u32) void {
        const self = active.?;
        if (@intFromPtr(ptr) == @intFromPtr(&self.h.registry_mu.state.raw)) {
            self.contention_seen.store(true, .release);
            self.contended.set(self.native_io);
        }
        self.native_io.vtable.futexWaitUncancelable(userdata, ptr, expected);
    }
    fn writer(self: *@This()) void {
        // Completion releases discovery even when load fails before contention.
        // contention_seen, not this wake, remains the publication witness.
        defer self.contended.set(self.native_io);
        self.start.waitUncancelable(self.native_io);
        const ext: load.Ext = .{ .id = "published", .pins = &.{}, .init = initHandler };
        _ = self.h.load(&.{.{ .ext = &ext, .resource_path = "published.ts", .display_path = "published.ts" }}) catch |err| {
            self.failure = err;
            return;
        };
    }
    fn initHandler(pi: *api.Api) !void {
        try pi.on(.before_provider_request, Dummy, try pi.state(Dummy), call);
    }
    const Dummy = struct {};
    fn call(_: *Dummy, _: *api.BeforeRequest, _: *api.Ctx) !api.Result { return .keep; }
    fn allocator(self: *@This()) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = allocate, .resize = resize, .remap = remap, .free = free } };
    }
    fn allocate(raw: *anyopaque, n: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (self.fail_allocate) return null;
        return std.heap.smp_allocator.rawAlloc(n, alignment, ret);
    }
    fn resize(_: *anyopaque, b: []u8, alignment: std.mem.Alignment, n: usize, ret: usize) bool {
        return std.heap.smp_allocator.rawResize(b, alignment, n, ret);
    }
    fn remap(_: *anyopaque, b: []u8, alignment: std.mem.Alignment, n: usize, ret: usize) ?[*]u8 {
        return std.heap.smp_allocator.rawRemap(b, alignment, n, ret);
    }
    fn free(raw: *anyopaque, b: []u8, alignment: std.mem.Alignment, ret: usize) void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (self.watch_retirement and @intFromPtr(b.ptr) == self.retired_address and !self.retired.swap(true, .acq_rel)) {
            // A real retirement callback must run outside registry ownership.
            self.reentered = self.h.has(.before_provider_request);
        }
        std.heap.smp_allocator.rawFree(b, alignment, ret);
    }
};

fn registryOverlap() !void {
    try registryCase(false, .none);
    try registryCase(true, .none);
    try iog.stdoutWrite("registry scan contended publication; retirement reentered\n");
}
fn registryCase(grow: bool, fault: enum { none, load, spawn }) !void {
    const load = @import("../core/ext/load.zig");
    const Empty = struct { fn init(_: *RegistryProbe.api.Api) !void {} };
    const ext: load.Ext = .{ .id = "empty", .pins = &.{}, .init = Empty.init };
    var h = RegistryProbe.Host.init(std.heap.smp_allocator, .{});
    defer h.deinit();
    // Fill the actual pointer array so the next real load must swap and retire.
    _ = try h.load(&.{.{ .ext = &ext, .resource_path = "empty.ts", .display_path = "empty.ts" }});
    if (grow) {
        while (h.insts.items.len < h.insts.capacity) _ = try h.load(&.{.{ .ext = &ext, .resource_path = "empty.ts", .display_path = "empty.ts" }});
    } else if (h.insts.items.len == h.insts.capacity) return error.NoAppendCapacity;
    const previous_len = h.insts.items.len;
    const native_io = iog.get();
    const old_address = @intFromPtr(h.insts.items.ptr);
    var probe: RegistryProbe = .{ .h = &h, .native_io = native_io, .retired_address = if (grow) old_address else 0 };
    h.alloc = probe.allocator();
    defer {
        // Host.deinit destroys instances before freeing the pointer array.
        // Retirement callbacks must never discover those destroyed instances.
        h.opts.test_hooks = null;
        probe.watch_retirement = false;
    }
    const hooks: @import("../core/ext/host.zig").TestHooks = .{ .context = &probe, .discovery = RegistryProbe.observe };
    var vtable = native_io.vtable.*;
    vtable.futexWaitUncancelable = RegistryProbe.wait;
    RegistryProbe.active = &probe;
    defer RegistryProbe.active = null;
    iog.init(.{ .userdata = native_io.userdata, .vtable = &vtable });
    defer iog.init(native_io);
    probe.fail_allocate = fault == .load;
    // Deterministically inject the resource error at the thread-spawn boundary;
    // exhausting real process/thread resources would not be a safe control.
    const writer = if (fault == .spawn) return error.SystemResources else try std.Thread.spawn(.{}, RegistryProbe.writer, .{&probe});
    // Arm only after a publisher actually exists, and join before inspecting it.
    probe.watch_retirement = true;
    h.opts.test_hooks = &hooks;
    const before = h.has(.before_provider_request);
    writer.join();
    if (probe.failure) |err| return err;
    if (!probe.contention_seen.load(.acquire)) return error.RegistryNotContended;
    if (before or probe.early_retirement) return error.RegistryOwnershipFailed;
    if (grow) {
        if (!probe.retired.load(.acquire) or !probe.reentered or @intFromPtr(h.insts.items.ptr) == old_address) return error.RegistryRetirementFailed;
    } else if (probe.retired.load(.acquire) or @intFromPtr(h.insts.items.ptr) != old_address) return error.RegistryAppendFailed;
    if (h.insts.items.len != previous_len + 1 or !h.has(.before_provider_request)) return error.RegistryPublicationFailed;
}

fn unpublishedFactory(fail_early: bool) !void {
    const host = @import("../core/ext/host.zig");
    const api = @import("../core/ext/api.zig");
    const load = @import("../core/ext/load.zig");
    const Probe = struct {
        var active: ?*@This() = null;
        const Counter = struct { calls: usize = 0 };
        h: *host.Host,
        fail: bool,
        entered: std.Io.Event = .unset,
        release: std.Io.Event = .unset,
        factory_entered: bool = false,
        failure: ?anyerror = null,
        fn init(pi: *api.Api) !void {
            const self = active.?;
            try pi.on(.before_provider_request, Counter, try pi.state(Counter), call);
            self.factory_entered = true;
            self.entered.set(iog.get());
            self.release.waitUncancelable(iog.get());
            if (self.fail) return error.FactoryFailedAfterRegistration;
        }
        fn call(counter: *Counter, _: *api.BeforeRequest, _: *api.Ctx) !api.Result { counter.calls += 1; return .keep; }
        fn writer(self: *@This()) void {
            defer self.entered.set(iog.get()); // also wake on pre-factory failure
            const ext: load.Ext = .{ .id = "factory", .pins = &.{}, .init = init };
            _ = self.h.load(&.{.{ .ext = &ext, .resource_path = "factory.ts", .display_path = "factory.ts" }}) catch |err| { self.failure = err; return; };
        }
    };
    for ([_]bool{ false, true }) |fail| {
        var h = host.Host.init(std.heap.smp_allocator, .{});
        defer h.deinit();
        var failing = std.testing.FailingAllocator.init(std.heap.smp_allocator, .{ .fail_index = 0 });
        if (fail_early) h.alloc = failing.allocator();
        var probe: Probe = .{ .h = &h, .fail = fail };
        Probe.active = &probe;
        defer Probe.active = null;
        const writer = try std.Thread.spawn(.{}, Probe.writer, .{&probe});
        var joined = false;
        defer {
            probe.release.set(iog.get());
            if (!joined) writer.join();
        }
        probe.entered.waitUncancelable(iog.get());
        if (!probe.factory_entered) {
            writer.join();
            joined = true;
            if (probe.failure) |err| return err;
            return error.FactoryDidNotEnter;
        }
        // Registration exists inside the running factory but is not committed.
        const early = h.has(.before_provider_request);
        var payload: @import("../core/ext/value.zig").Value = .null;
        try h.beforeRequest(std.heap.smp_allocator, &payload, null);
        const unchanged = try h.rewrite(std.heap.smp_allocator, "null", null);
        probe.release.set(iog.get());
        writer.join();
        joined = true;
        if (probe.failure) |err| return err;
        if (early or !std.mem.eql(u8, unchanged, "null")) return error.UnpublishedFactoryDiscovered;
        if (fail) {
            if (h.insts.items.len != 0 or h.failures.items.len != 1 or h.has(.before_provider_request)) return error.FailedFactoryPublished;
        } else {
            if (!h.has(.before_provider_request)) return error.CompletedFactoryAbsent;
            try h.beforeRequest(std.heap.smp_allocator, &payload, null);
            const counter: *Probe.Counter = @ptrCast(@alignCast(h.insts.items[0].handlers.get(.before_provider_request).items[0].state));
            if (counter.calls != 1) return error.FactoryDispatchOrderChanged;
        }
    }
    try iog.stdoutWrite("factory absent until publication; failed registration discarded\n");
}

fn nestedHosts() !void {
    const host = @import("../core/ext/host.zig");
    const api = @import("../core/ext/api.zig");
    const load = @import("../core/ext/load.zig");
    const State = struct {
        const Dummy = struct {};
        peer: *host.Host,
        calls: usize = 0,
        fn call(_: *Dummy, _: *api.BeforeRequest, cx: *api.Ctx) !api.Result {
            const self: *@This() = @ptrCast(@alignCast(cx.ports.env.context.?));
            self.calls += 1;
            if (self.calls == 2) try cx.ports.sleep(1); // inner A yields while B remains owned
            if (self.calls == 1) {
                var payload: @import("../core/ext/value.zig").Value = .null;
                try self.peer.beforeRequest(cx.alloc, &payload, null);
            }
            return .keep;
        }
        fn init(pi: *api.Api) !void { try pi.on(.before_provider_request, Dummy, try pi.state(Dummy), call); }
    };
    const alloc = std.heap.smp_allocator;
    var first = host.Host.init(alloc, .{});
    defer first.deinit();
    var second = host.Host.init(alloc, .{});
    defer second.deinit();
    var left: State = .{ .peer = &second };
    var right: State = .{ .peer = &first };
    first.opts.ports.env.context = &left;
    second.opts.ports.env.context = &right;
    const ext: load.Ext = .{ .id = "nested", .pins = &.{}, .init = State.init };
    const loaded: load.Loaded = .{ .ext = &ext, .display_path = "nested.ts", .resource_path = "nested.ts" };
    _ = try first.load(&.{loaded});
    _ = try second.load(&.{loaded});
    var payload: @import("../core/ext/value.zig").Value = .null;
    try first.beforeRequest(alloc, &payload, null);
    if (left.calls != 2 or right.calls != 1 or first.inflight != 0 or second.inflight != 0) return error.BadNestedHost;
    try iog.stdoutWrite("A=2 B=1\n");
}

fn crossHosts() !void {
    const host = @import("../core/ext/host.zig");
    const api = @import("../core/ext/api.zig");
    const load = @import("../core/ext/load.zig");
    const State = struct {
        const Dummy = struct {};
        own: *host.Host,
        peer: *host.Host,
        entered: std.Io.Event = .unset,
        other: *@This(),
        failure: ?anyerror = null,
        found: bool = false,
        fn call(_: *Dummy, _: *api.BeforeRequest, cx: *api.Ctx) !api.Result {
            const self: *@This() = @ptrCast(@alignCast(cx.ports.env.context.?));
            self.entered.set(iog.get());
            self.other.entered.waitUncancelable(iog.get());
            // Both handlers now hold their own execution lock on distinct threads.
            self.found = self.peer.has(.before_provider_request);
            return .keep;
        }
        fn init(pi: *api.Api) !void { try pi.on(.before_provider_request, Dummy, try pi.state(Dummy), call); }
        fn run(self: *@This()) void {
            self.execute() catch |e| { self.failure = e; self.entered.set(iog.get()); };
        }
        fn execute(self: *@This()) !void {
            try self.own.bindLoopThread();
            var payload: @import("../core/ext/value.zig").Value = .null;
            try self.own.beforeRequest(std.heap.smp_allocator, &payload, null);
        }
    };
    const alloc = std.heap.smp_allocator;
    var first = host.Host.init(alloc, .{});
    defer first.deinit();
    var second = host.Host.init(alloc, .{});
    defer second.deinit();
    var left: State = .{ .own = &first, .peer = &second, .other = undefined };
    var right: State = .{ .own = &second, .peer = &first, .other = &left };
    left.other = &right;
    first.opts.ports.env.context = &left;
    second.opts.ports.env.context = &right;
    const ext: load.Ext = .{ .id = "cross", .pins = &.{}, .init = State.init };
    const loaded: load.Loaded = .{ .ext = &ext, .display_path = "cross.ts", .resource_path = "cross.ts" };
    _ = try first.load(&.{loaded});
    _ = try second.load(&.{loaded});
    const thread = try std.Thread.spawn(.{}, State.run, .{&left});
    var joined = false;
    defer if (!joined) thread.join();
    right.run();
    thread.join();
    joined = true;
    if (left.failure) |e| return e;
    if (right.failure) |e| return e;
    if (!left.found or !right.found or first.inflight != 0 or second.inflight != 0) return error.BadCrossDiscovery;
    try iog.stdoutWrite("cross-discovery joined\n");
}

fn termOutput(_: std.posix.SIG) callconv(.c) void {
    // Async-signal-safe C calls only. More than a pipe's capacity makes a
    // cancelled-reader implementation block and lose the known exit status.
    const Signal = struct {
        extern "c" fn write(c_int, [*]const u8, usize) isize;
        extern "c" fn _exit(c_int) noreturn;
    };
    const chunk: [4096]u8 = @splat('t');
    for (0..32) |_| {
        var at: usize = 0;
        while (at < chunk.len) {
            const n = Signal.write(1, chunk[at..].ptr, chunk.len - at);
            if (n <= 0) Signal._exit(91);
            at += @intCast(n);
        }
    }
    Signal._exit(23);
}
