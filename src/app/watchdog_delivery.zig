//! Session-owned adapter for pinned watchdog custom messages.
//! Install the sink for the outer session and restore it before deinit. The
//! callback only copies, classifies, queues and signals: it never enters a
//! provider or the store. Idle triggerTurn:true reserves a custom run; idle
//! unset/false only persists/renders. Active default delivery is steering and
//! active triggerTurn:false waits for the completed-turn boundary.
//!
//! The same queue carries the `subagent-notify` completion notices of the
//! session's background subagent jobs (`noticeSink`): `triggerTurn:true`,
//! `deliverAs:"followUp"`, as the package's `sendCompletion` sends them
//! (`notify.js:470-496`). An idle session starts a turn with the notice; a
//! running turn takes it at its follow-up boundary. A notice that arrives
//! after that boundary, while the turn is still winding down, wakes the
//! session once the turn is over (`activity`), so no notice waits for the
//! user's next prompt.
const std = @import("std");
const iog = @import("iog");
const loop = @import("../core/loop.zig");
const subagents = @import("../core/subagents.zig");
const cmds = @import("subagents_cmds.zig");
const wd = @import("subagent_watchdog.zig");

pub const Bridge = struct {
    pub const Mode = enum { one_at_a_time, all };
    pub const Notifier = struct { context: ?*anyopaque, notify_fn: *const fn (?*anyopaque) void };
    pub const Claim = struct { id: u64, message: loop.QueuedMessage };
    notifier: ?Notifier = null,
    alloc: std.mem.Allocator,
    steering_mode: Mode = .one_at_a_time,
    follow_up_mode: Mode = .one_at_a_time,
    mutex: std.Io.Mutex = .init,
    first: ?*Node = null,
    last: ?*Node = null,
    draining: bool = false,
    count: usize = 0,
    active_depth: usize = 0,
    next_id: u64 = 0,
    /// The first notice that could not be queued (`noticeSink`'s failure
    /// path); `checkError` hands it to the consumer once. Guarded by `mutex`.
    failure: ?anyerror = null,
    /// A print or JSON run's wait for its background work before its loop
    /// ends (`loop.MessageSource.settle`). Null in an interactive session,
    /// where a notice wakes the session whenever it arrives.
    settle_hook: ?Settle = null,

    /// The wait `loop.MessageSource.settle` runs; `cancel` is the run's.
    pub const Settle = struct {
        context: ?*anyopaque,
        settle_fn: *const fn (context: ?*anyopaque, cancel: ?*loop.CancelSrc) anyerror!void,
    };

    const Origin = enum { active, idle_context, idle_start };
    const Node = struct {
        next: ?*Node = null,
        id: u64,
        origin: Origin,
        claimed: bool = false,
        text: []u8,
        kind: enum { warning, clarification, subagent_notify },
        /// §6 R-07: a finding the child's own watchdog raised.
        source: wd.Delivery.Origin = .main,
        phase: loop.MessagePhase,
        /// A message that must start a turn even when it missed the running
        /// turn's follow-up boundary: a completion notice
        /// (`triggerTurn:true`). Watchdog messages left over by a turn keep
        /// waiting for the next intentional run.
        wake: bool = false,
    };

    pub fn init(alloc: std.mem.Allocator) Bridge {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *Bridge) void {
        // The owner has restored the sink (which waits for callbacks) and the
        // synchronous loop has returned, so no queue consumer remains alive.
        std.debug.assert(!self.draining and self.active_depth == 0 and self.notifier == null);
        while (self.first) |node| {
            self.first = node.next;
            self.freeNode(node);
        }
        self.last = null;
        self.count = 0;
    }

    pub fn sink(self: *Bridge) cmds.WatchdogDeliverySink {
        return .{ .context = self, .send_fn = send };
    }

    /// Independent context: existing P17/AgentHooks callbacks are unchanged.
    pub fn source(self: *Bridge) loop.MessageSource {
        return .{ .context = self, .drain_fn = drain, .check_fn = check, .active_fn = activity, .settle_fn = settleSource };
    }

    /// Where the session's subagent run posts its completion notices
    /// (`core/subagents.zig` `Run.setNoticeSink`). Called on the jobs' worker
    /// threads.
    pub fn noticeSink(self: *Bridge) subagents.NoticeSink {
        return .{ .context = self, .post_fn = postNotice, .fail_fn = failNotice };
    }

    /// Only the run which installed this sink owns the process-global producer
    /// error latch. Call on both success and error paths after restoring the sink.
    /// A notice that could not be queued fails the consumer here too.
    pub fn checkError(self: *Bridge) !void {
        if (cmds.takeWatchdogDeliveryError()) |err| return err;
        self.mutex.lockUncancelable(iog.get());
        const failed = self.failure;
        self.failure = null;
        self.mutex.unlock(iog.get());
        if (failed) |err| return err;
    }

    /// Pi agent.js:141-142 defaults both queues to one-at-a-time. The
    /// runtime may apply the profile's validated modes before installing the sink.
    pub fn setModes(self: *Bridge, steering: Mode, follow_up: Mode) void {
        self.mutex.lockUncancelable(iog.get());
        defer self.mutex.unlock(iog.get());
        self.steering_mode = steering;
        self.follow_up_mode = follow_up;
    }

    /// Swap under the queue mutex; callbacks may only signal a wake source.
    pub fn setNotifier(self: *Bridge, notifier: ?Notifier) ?Notifier {
        self.mutex.lockUncancelable(iog.get());
        defer self.mutex.unlock(iog.get());
        const previous = self.notifier;
        self.notifier = notifier;
        if (self.first != null) self.notify();
        return previous;
    }

    /// Persist only idle-origin non-triggering messages. Active leftovers stay
    /// queued for the next intentional run, including after abort/end/max-turn.
    /// A claim borrows queue text until finishStart; producer callbacks never
    /// reenter the provider or session store.
    pub fn idle(self: *Bridge, consumer: loop.MessageConsumer) !?Claim {
        try self.checkError();
        self.mutex.lockUncancelable(iog.get());
        if (self.active_depth != 0) {
            self.mutex.unlock(iog.get());
            return null;
        }
        if (self.draining) {
            self.mutex.unlock(iog.get());
            return error.MessageDrainAlreadyActive;
        }
        self.draining = true;
        const limit = self.last;
        self.mutex.unlock(iog.get());
        defer self.endDrain();
        while (limit != null) {
            self.mutex.lockUncancelable(iog.get());
            var next = self.first;
            var selected: ?*Node = null;
            while (next) |node| {
                if (node.origin == .idle_context) {
                    selected = node;
                    break;
                }
                if (node == limit) break;
                next = node.next;
            }
            self.mutex.unlock(iog.get());
            const node = selected orelse break;
            const at_limit = node == limit;
            try self.deliver(node, consumer);
            if (at_limit) break;
        }
        self.mutex.lockUncancelable(iog.get());
        defer self.mutex.unlock(iog.get());
        var next = self.first;
        while (next) |node| : (next = node.next) {
            if (node.origin == .idle_start) {
                if (node.claimed) return null;
                node.claimed = true;
                return .{ .id = node.id, .message = message(node) };
            }
        }
        return null;
    }

    /// A failed durable append is retained without an automatic retry loop.
    /// A render failure after commitment must never duplicate the message.
    pub fn finishStart(self: *Bridge, id: u64, committed: bool) !void {
        self.mutex.lockUncancelable(iog.get());
        defer self.mutex.unlock(iog.get());
        var previous: ?*Node = null;
        var next = self.first;
        while (next) |node| : (next = node.next) {
            if (node.id == id and node.origin == .idle_start and node.claimed) {
                if (committed) self.removeLocked(previous, node) else {
                    node.origin = .active;
                    node.claimed = false;
                    // A notice whose start failed waits for the next
                    // intentional run like any other leftover: no automatic
                    // retry loop.
                    node.wake = false;
                }
                return;
            }
            previous = node;
        }
        return error.UnknownIdleStart;
    }

    fn notify(self: *Bridge) void {
        if (self.notifier) |notifier| notifier.notify_fn(notifier.context);
    }

    fn hasStartLocked(self: *Bridge) bool {
        var next = self.first;
        while (next) |node| : (next = node.next) {
            if (node.origin == .idle_start) return true;
        }
        return false;
    }

    fn activity(ctx: ?*anyopaque, active: bool) void {
        const self: *Bridge = @ptrCast(@alignCast(ctx.?));
        self.mutex.lockUncancelable(iog.get());
        defer self.mutex.unlock(iog.get());
        if (active) self.active_depth += 1 else {
            std.debug.assert(self.active_depth > 0);
            self.active_depth -= 1;
            if (self.active_depth == 0) self.wakeLeftoverLocked();
        }
    }

    /// The session went idle with a waking message the turn did not take (it
    /// arrived after the follow-up boundary, or the turn ended early): the
    /// first one becomes the next idle start, and the session is woken for it.
    /// The rest stay queued as follow-ups of the turn that start begins.
    fn wakeLeftoverLocked(self: *Bridge) void {
        if (self.hasStartLocked()) return;
        var next = self.first;
        while (next) |node| : (next = node.next) {
            if (node.origin != .active or !node.wake) continue;
            node.origin = .idle_start;
            node.claimed = false;
            self.notify();
            return;
        }
    }

    fn endDrain(self: *Bridge) void {
        self.mutex.lockUncancelable(iog.get());
        defer self.mutex.unlock(iog.get());
        self.draining = false;
    }

    fn message(node: *const Node) loop.QueuedMessage {
        // §6 R-07: a child's finding keeps its own type, so the parent's
        // transcript shows where it came from (`childWarningDetails` marks the
        // source `child`, `register-child.js:32-39`).
        const custom_type = switch (node.kind) {
            .warning => if (node.source == .child) "subagent_watchdog_child_warning" else "subagent_watchdog_warning",
            .clarification => if (node.source == .child) "subagent_watchdog_child_clarification" else "subagent_watchdog_clarification",
            .subagent_notify => subagents.notice_custom_type,
        };
        return .{
            .custom_type = custom_type,
            .text = node.text,
        };
    }

    fn deliver(self: *Bridge, node: *Node, consumer: loop.MessageConsumer) !void {
        var committed = false;
        consumer.put(message(node), &committed) catch |err| {
            if (committed) self.remove(node);
            return err;
        };
        if (!committed) return error.MessageNotCommitted;
        self.remove(node);
    }

    pub fn pendingCount(self: *Bridge) usize {
        self.mutex.lockUncancelable(iog.get());
        defer self.mutex.unlock(iog.get());
        return self.count;
    }

    fn send(ctx: ?*anyopaque, text: []const u8, how: wd.Delivery) anyerror!void {
        const self: *Bridge = @ptrCast(@alignCast(ctx.?));
        try self.enqueue(text, switch (how.kind) {
            .warning => .warning,
            .clarification => .clarification,
        }, how);
    }

    /// `NoticeSink.post_fn`: the package's `sendMessage({customType:
    /// "subagent-notify"}, {triggerTurn:true, deliverAs:"followUp"})`.
    fn postNotice(ctx: ?*anyopaque, text: []const u8) anyerror!void {
        const self: *Bridge = @ptrCast(@alignCast(ctx.?));
        try self.enqueue(text, .subagent_notify, .{ .deliver_as = .follow_up, .trigger_turn = true });
    }

    /// `NoticeSink.fail_fn`: keeps the first failure for `checkError` and
    /// wakes the session, so the consumer meets it without waiting for input.
    fn failNotice(ctx: ?*anyopaque, err: anyerror) void {
        const self: *Bridge = @ptrCast(@alignCast(ctx.?));
        self.mutex.lockUncancelable(iog.get());
        defer self.mutex.unlock(iog.get());
        if (self.failure == null) self.failure = err;
        self.notify();
    }

    fn enqueue(self: *Bridge, text: []const u8, kind: @FieldType(Node, "kind"), how: wd.Delivery) !void {
        self.mutex.lockUncancelable(iog.get());
        defer self.mutex.unlock(iog.get());
        const id = std.math.add(u64, self.next_id, 1) catch return error.MessageIdOverflow;
        const node = try self.alloc.create(Node);
        errdefer self.alloc.destroy(node);
        const owned = try self.alloc.dupe(u8, text);
        // Pi isStreaming includes preparation; reserve the start before wakeup.
        const active = self.active_depth != 0 or self.hasStartLocked();
        node.* = .{
            .id = id,
            .origin = if (active) .active else if (how.trigger_turn == true) .idle_start else .idle_context,
            .text = owned,
            .kind = kind,
            .source = how.origin,
            .phase = if (how.trigger_turn == false) .context else switch (how.deliver_as) {
                .default, .steer => .steering,
                .follow_up => .follow_up,
            },
            .wake = kind == .subagent_notify,
        };
        if (self.last) |last| last.next = node else self.first = node;
        self.last = node;
        self.next_id = id;
        self.count += 1;
        self.notify();
    }

    /// `loop.MessageSource.settle`: the run's wait for its background work
    /// before the loop's last follow-up check. No hook, no wait.
    fn settleSource(ctx: ?*anyopaque, cancel: ?*loop.CancelSrc) anyerror!void {
        const self: *Bridge = @ptrCast(@alignCast(ctx.?));
        const hook = self.settle_hook orelse return;
        try hook.settle_fn(hook.context, cancel);
    }

    fn drain(ctx: ?*anyopaque, phase: loop.MessagePhase, consumer: loop.MessageConsumer) anyerror!loop.MessageDrain {
        const self: *Bridge = @ptrCast(@alignCast(ctx.?));
        try self.checkError();
        self.mutex.lockUncancelable(iog.get());
        if (self.draining) {
            self.mutex.unlock(iog.get());
            return error.MessageDrainAlreadyActive;
        }
        self.draining = true;
        const limit = self.last;
        const mode: Mode = switch (phase) {
            .steering => self.steering_mode,
            .follow_up => self.follow_up_mode,
            .context => .all,
        };
        self.mutex.unlock(iog.get());
        defer self.endDrain();
        var result: loop.MessageDrain = .{};
        while (limit != null) {
            self.mutex.lockUncancelable(iog.get());
            var next = self.first;
            var selected: ?*Node = null;
            while (next) |node| {
                if (node.origin == .active and node.phase == phase) {
                    selected = node;
                    break;
                }
                if (node == limit) break;
                next = node.next;
            }
            self.mutex.unlock(iog.get());
            const node = selected orelse break;
            const at_limit = node == limit;
            // Appends may enqueue another message. Never hold the queue mutex
            // across this callback or a SessionStore.append would deadlock.
            try self.deliver(node, consumer);
            result.count += 1;
            // PendingMessageQueue drains a snapshot. Messages enqueued by its
            // delivery callbacks belong to the next poll, even in all mode.
            if (at_limit or mode == .one_at_a_time) break;
        }
        try self.checkError();
        return result;
    }

    fn remove(self: *Bridge, target: *Node) void {
        self.mutex.lockUncancelable(iog.get());
        defer self.mutex.unlock(iog.get());
        var previous: ?*Node = null;
        var next = self.first;
        while (next) |node| {
            if (node == target) {
                self.removeLocked(previous, node);
                return;
            }
            previous = node;
            next = node.next;
        }
        unreachable; // only the one active consumer removes nodes
    }

    fn removeLocked(self: *Bridge, previous: ?*Node, node: *Node) void {
        if (previous) |prev| prev.next = node.next else self.first = node.next;
        if (self.last == node) self.last = previous;
        self.count -= 1;
        self.freeNode(node);
    }

    fn freeNode(self: *Bridge, node: *Node) void {
        self.alloc.free(node.text);
        self.alloc.destroy(node);
    }

    fn check(ctx: ?*anyopaque) anyerror!void {
        const self: *Bridge = @ptrCast(@alignCast(ctx.?));
        try self.checkError();
    }
};
