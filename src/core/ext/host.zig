//! X0 loop-thread host. No runtime import and no effects without explicit construction.
const std = @import("std");
const builtin = @import("builtin");
const iog = @import("iog");
const api = @import("api.zig");
const inst = @import("inst.zig");
const kinds = @import("kinds.zig");
const io = @import("io.zig");
const errors = @import("err.zig");
const load_mod = @import("load.zig");
const value = @import("value.zig");
threadlocal var current: ?*Host = null;
// A synchronous native handler can reenter an earlier Host through another
// Host. Track every mutex this thread owns, rather than just its current one.
// Nodes live in stable Hosts and are linked only while that mutex is owned.
threadlocal var held: ?*Host = null;

pub const TestHooks = struct { context: *anyopaque, discovery: *const fn (*anyopaque) void };
pub const Options = struct {
    sink: errors.Sink = .{}, ports: io.Ports = .{},
    test_hooks: if (builtin.is_test) ?*const TestHooks else void = if (builtin.is_test) null else {},
};
pub const Host = struct {
    alloc: std.mem.Allocator,
    insts: std.ArrayList(*inst.Instance) = .empty,
    diag: std.heap.ArenaAllocator,
    failures: std.ArrayList(errors.LoadError) = .empty,
    opts: Options,
    mu: std.Io.Mutex = .init,
    // Protects only instance-pointer publication/discovery. Never retained
    // across factories, handlers, or acquisition of an execution lock.
    registry_mu: std.Io.Mutex = .init,
    held_next: ?*Host = null,
    loop_thread: std.Thread.Id,
    depth: u8 = 0,
    inflight: u16 = 0,
    gen: u64 = 0,
    next_lease: u64 = 0,
    // One slot per already-permitted in-flight dispatch. Slots and their
    // context pointers live until Host.deinit; token IDs are never reused.
    parks: [16]Park = @splat(.{}),

    pub fn init(a: std.mem.Allocator, opts: Options) Host {
        return .{ .alloc = a, .diag = .init(a), .opts = opts, .loop_thread = std.Thread.getCurrentId() };
    }
    pub fn deinit(self: *Host) void {
        std.debug.assert(self.inflight == 0);
        for (self.insts.items) |i| i.destroy(self.alloc);
        self.insts.deinit(self.alloc);
        self.diag.deinit();
        self.* = undefined;
    }
    /// TUI calls this on the turn thread before entering loop.run; never during dispatch.
    pub fn bindLoopThread(self: *Host) !void {
        if (self.ownsLock()) return error.ExtBusy;
        const acquired = self.lockOwned();
        std.debug.assert(acquired);
        defer self.unlockOwned();
        if (self.inflight != 0) return error.ExtBusy;
        self.loop_thread = std.Thread.getCurrentId();
    }
    /// A factory Api remains borrowed only if its instance is published. A
    /// factory success followed by publication failure still destroys it.
    /// Synchronous invalidate during loading expires previously published
    /// instances only: this not-yet-published factory remains active and can
    /// publish into the new generation. This is not concurrent Api mutation.
    pub fn load(self: *Host, loaded: []const load_mod.Loaded) !errors.Report {
        if (self.ownsLock()) return error.ExtBusy;
        const acquired = self.lockOwned();
        std.debug.assert(acquired);
        defer self.unlockOwned();
        if (self.inflight != 0) return error.ExtBusy;
        if (loaded.len > load_mod.max_extensions - self.insts.items.len) return error.ExtExtensionLimit;
        for (loaded) |l| {
            const instance = try inst.Instance.create(self.alloc, l.display_path);
            var owned = true;
            defer if (owned) instance.destroy(self.alloc);
            var pi: api.Api = .{ .instance = instance };
            l.ext.init(&pi) catch |e| {
                if (e == error.OutOfMemory) return error.OutOfMemory;
                const a = self.diag.allocator();
                try self.failures.append(a, .{
                    .path = try a.dupe(u8, l.display_path),
                    .message = try a.dupe(u8, instance.failure orelse @errorName(e)),
                });
                continue;
            };
            instance.phase = .bound;
            try self.publish(instance);
            owned = false;
        }
        return .{ .failures = self.failures.items };
    }
    // Called with execution ownership, so another load cannot change insts.
    // Prepare growth and release the retired allocation outside registry_mu:
    // allocator callbacks, like factory/handler callbacks, may discover Hosts.
    fn publish(self: *Host, instance: *inst.Instance) !void {
        if (self.insts.items.len < self.insts.capacity) {
            self.registry_mu.lockUncancelable(iog.get());
            defer self.registry_mu.unlock(iog.get());
            self.insts.appendAssumeCapacity(instance);
            return;
        }
        var grown: std.ArrayList(*inst.Instance) = .empty;
        try grown.ensureTotalCapacity(self.alloc, self.insts.items.len + 1);
        grown.appendSliceAssumeCapacity(self.insts.items);
        grown.appendAssumeCapacity(instance);
        self.registry_mu.lockUncancelable(iog.get());
        var retired = self.insts;
        self.insts = grown;
        self.registry_mu.unlock(iog.get());
        retired.deinit(self.alloc);
    }
    /// Loop-thread only, including yielded backends. X4 owns instance replacement.
    pub fn invalidate(self: *Host) !void {
        const acquired = self.lockOwned();
        defer if (acquired) self.unlockOwned();
        if (std.Thread.getCurrentId() != self.loop_thread) return error.ExtWrongThread;
        self.gen = std.math.add(u64, self.gen, 1) catch return error.ExtGenerationLimit;
        // Captured factory APIs borrow these still-live instances. Expire them
        // at the same boundary as yielded Ctx leases, not only at destruction.
        for (self.insts.items) |i| i.invalidated = true;
    }
    pub fn has(self: *Host, comptime k: kinds.Kind) bool {
        self.registry_mu.lockUncancelable(iog.get());
        defer self.registry_mu.unlock(iog.get());
        for (self.insts.items) |i| {
            // Pause an actual scan only in tests, after taking the pointer.
            if (builtin.is_test) if (self.opts.test_hooks) |hooks| hooks.discovery(hooks.context);
            if (i.present.getPtr(k).load(.acquire)) return true;
        }
        return false;
    }
    fn ownsLock(self: *Host) bool {
        var node = held;
        while (node) |h| : (node = h.held_next) if (h == self) return true;
        return false;
    }
    /// True only when this call acquires a previously unowned mutex.
    fn lockOwned(self: *Host) bool {
        if (self.ownsLock()) return false;
        self.mu.lockUncancelable(iog.get());
        self.held_next = held;
        held = self;
        return true;
    }
    fn unlockOwned(self: *Host) void {
        var link = &held;
        while (link.*) |h| {
            if (h == self) {
                link.* = h.held_next;
                self.held_next = null;
                self.mu.unlock(iog.get());
                return;
            }
            link = &h.held_next;
        }
        unreachable;
    }
    const Entry = struct { prior: ?*Host, acquired: bool };
    fn enter(self: *Host) !Entry {
        const acquired = self.lockOwned();
        errdefer if (acquired) self.unlockOwned();
        if (std.Thread.getCurrentId() != self.loop_thread) return error.ExtWrongThread;
        const prior = current;
        // Yield releases execution ownership, not the suspended call stack.
        if (self.depth >= 16 or self.inflight >= 16) return error.ExtDepthLimit;
        self.depth += 1;
        self.inflight += 1;
        current = self;
        return .{ .prior = prior, .acquired = acquired };
    }
    fn leave(self: *Host, entry: Entry) void {
        self.depth -= 1;
        self.inflight -= 1;
        current = entry.prior;
        if (entry.acquired) self.unlockOwned();
    }
    const Park = struct {
        host: ?*Host = null,
        depth: u8 = 0,
        active: bool = false,
        token: u64 = 0,
        session_gen: u64 = 0,
        fn begin(raw: *anyopaque) !void {
            const p: *Park = @ptrCast(@alignCast(raw));
            const h = p.host.?;
            if (current != h or h.depth == 0 or p.depth != 0) return error.ExtInvalidYield;
            p.depth = h.depth;
            h.depth = 0;
            current = null;
            h.unlockOwned();
        }
        fn acquire(raw: *anyopaque) void {
            const p: *Park = @ptrCast(@alignCast(raw));
            const h = p.host.?;
            const acquired = h.lockOwned();
            std.debug.assert(acquired);
            h.depth = p.depth;
            p.depth = 0;
            current = h;
        }
        fn generation(raw: *anyopaque) u64 {
            const p: *Park = @ptrCast(@alignCast(raw));
            // current is thread-local. Outside execution ownership, reject the
            // lease before reading mutable Host or slot state protected by mu.
            const h = current orelse return 0;
            var owned = false;
            for (&h.parks) |*slot| if (slot == p) { owned = true; break; };
            if (!owned) return 0;
            if (std.Thread.getCurrentId() != h.loop_thread) return 0;
            if (!p.active or h.gen != p.session_gen) return 0;
            return p.token;
        }
    };
    /// Payload and all replacements are borrowed from the caller's request arena.
    /// A throw keeps the previous replacement, NOT a rollback of in-place mutations (H0 host-mut).
    pub fn beforeRequest(self: *Host, a: std.mem.Allocator, payload: *value.Value, model: ?api.Model) !void {
        if (!self.has(.before_provider_request)) return;
        const prior = try self.enter();
        defer self.leave(prior);
        var handler = io.Yield.handler();
        defer handler.end();
        self.next_lease = std.math.add(u64, self.next_lease, 1) catch return error.ExtGenerationLimit;
        const park = &self.parks[self.inflight - 1];
        std.debug.assert(!park.active);
        park.* = .{ .host = self, .active = true, .token = self.next_lease, .session_gen = self.gen };
        defer park.active = false;
        const lease: io.Yield = .{
            .context = park, .generation = park.token,
            .release_fn = Park.begin, .acquire_fn = Park.acquire,
            .generation_fn = Park.generation,
        };
        var cx: api.Ctx = .{
            .alloc = a, .model = model, .ports = self.opts.ports.bound(lease),
        };
        for (self.insts.items) |i| {
            var index: usize = 0;
            while (index < i.handlers.get(.before_provider_request).items.len) : (index += 1) {
                // Bound APIs may append during this callback, as Pi's live array
                // does. Copy the handler; no slice or element pointer survives
                // a callback that can grow the backing allocation.
                const h = i.handlers.get(.before_provider_request).items[index];
                cx.clearFailure();
                defer cx.clearFailure();
                // The event is fresh per handler. Rebinding event.payload is ignored;
                // shared nested object/array mutations survive even a throw, like Pi.
                var invocation_payload = payload.*;
                var ev: api.BeforeRequest = .{ .payload = &invocation_payload };
                const called = h.call(h.state, &ev, &cx);
                // A handler can catch a port's Stale error. Its dispatch still
                // cannot accept a replacement or continue into later handlers.
                if (self.gen != park.session_gen) {
                    try self.opts.sink.report(.{ .path = i.display_path, .event = "before_provider_request", .message = errors.stale });
                    return error.Stale;
                }
                const result = called catch |e| {
                    if (e == error.OutOfMemory) return error.OutOfMemory;
                    try self.opts.sink.report(.{
                        .path = i.display_path, .event = "before_provider_request",
                        .message = if (e == error.Stale) errors.stale else if (e == error.ExtensionFailed) cx.failure orelse @errorName(e) else @errorName(e),
                    });
                    if (e == error.Stale) return error.Stale;
                    continue;
                };
                switch (result) {
                    .keep => {},
                    .replace => |v| {
                        value.check(v) catch |e| {
                            try self.opts.sink.report(.{ .path = i.display_path, .event = "before_provider_request", .message = @errorName(e) });
                            continue;
                        };
                        payload.* = v;
                    },
                }
            }
        }
    }
    /// Convenience adapter. X0b may instead adapt public pi_wire.Fields to beforeRequest directly.
    /// Empty hosts return `body` itself without validation, allocation or serialization.
    pub fn rewrite(self: *Host, a: std.mem.Allocator, body: []const u8, model: ?api.Model) ![]const u8 {
        if (!self.has(.before_provider_request)) return body;
        var payload = try value.parse(a, body);
        try self.beforeRequest(a, &payload, model);
        return value.stringify(a, payload);
    }
};
