//! P17 production `loop.Transport` over a native `core.providers.Provider`.
//! One conversation = system + user message and exactly one tool; each tool
//! result is forwarded as the next request. Provider text / tool_call / stop /
//! error / cancel map onto `loop.Turn`. No route logic lives here: the
//! provider's own per-request routing resolves `Request.provider` + `model`.
const std = @import("std");
const iog = @import("iog");
const net = @import("../core/providers/net_connect.zig");
const api = @import("../core/providers/api.zig");
const model = @import("blackhole_loop_model.zig");
const core_loop = @import("../core/loop.zig");

const Allocator = std.mem.Allocator;

pub const CancelHook = struct {
    ctx: ?*anyopaque = null,
    is_canceled: *const fn (ctx: ?*anyopaque) bool,
};

pub const GenerationHook = struct {
    ctx: ?*anyopaque = null,
    get: *const fn (ctx: ?*anyopaque) u64,
};

pub const ProviderAdapter = struct {
    gpa: Allocator,
    provider: *api.Provider,
    /// Used when `Request.model` is null (session fallback).
    session_provider: []const u8,
    session_model: []const u8,
    cancel: ?CancelHook = null,
    idle_timeout_ms: u64 = 0,
    generation_hook: ?GenerationHook = null,
    /// Sum of provider usage over every turn since init.
    usage: api.Usage = .{},
    turns: usize = 0,

    arena: ?std.heap.ArenaAllocator = null,
    req: ?model.Request = null,
    tool: [1]api.Tool = undefined,
    msgs: std.ArrayList(api.Msg) = .empty,
    pending_calls: []const api.ToolCall = &.{},
    pending_index: usize = 0,

    pub fn init(gpa: Allocator, provider: *api.Provider, session_provider: []const u8, session_model: []const u8) ProviderAdapter {
        return .{ .gpa = gpa, .provider = provider, .session_provider = session_provider, .session_model = session_model };
    }

    pub fn deinit(self: *ProviderAdapter) void {
        if (self.arena) |*a| a.deinit();
        self.* = undefined;
    }

    pub fn transport(self: *ProviderAdapter) model.Transport {
        return .{ .ctx = self, .begin = begin, .next = next, .generation = generation, .usage = usageOf };
    }

    fn usageOf(ctx: *anyopaque) model.Usage {
        const self: *ProviderAdapter = @ptrCast(@alignCast(ctx));
        const u = self.usage;
        return .{ .in_tok = u.in_tok, .out_tok = u.out_tok, .tot_tok = u.tot_tok, .cache_read = u.cache_read, .cache_write = u.cache_write };
    }

    fn generation(ctx: *anyopaque) u64 {
        const self: *ProviderAdapter = @ptrCast(@alignCast(ctx));
        const h = self.generation_hook orelse return 0;
        return h.get(h.ctx);
    }

    fn canceled(self: *const ProviderAdapter) bool {
        const h = self.cancel orelse return false;
        return h.is_canceled(h.ctx);
    }

    /// Starts a conversation; Turn slices of the previous one become invalid.
    fn begin(ctx: *anyopaque, req: model.Request) anyerror!void {
        const self: *ProviderAdapter = @ptrCast(@alignCast(ctx));
        if (self.arena) |*a| a.deinit();
        self.arena = std.heap.ArenaAllocator.init(self.gpa);
        const a = self.arena.?.allocator();
        self.msgs = .empty;
        self.pending_calls = &.{};
        self.pending_index = 0;
        var r = req;
        r.system = try a.dupe(u8, req.system);
        r.user = try a.dupe(u8, req.user);
        self.tool[0] = .{
            .name = try a.dupe(u8, req.tool_name),
            .desc = try a.dupe(u8, req.tool_description),
            .schema = try a.dupe(u8, req.tool_schema_json),
        };
        r.tool_name = self.tool[0].name;
        self.req = r;
        const sys = try a.alloc(api.Part, 1);
        sys[0] = .{ .text = r.system };
        const usr = try a.alloc(api.Part, 1);
        usr[0] = .{ .text = r.user };
        try self.msgs.append(a, .{ .role = .system, .parts = sys });
        try self.msgs.append(a, .{ .role = .user, .parts = usr });
    }

    fn next(ctx: *anyopaque, _: Allocator, tool_result: ?[]const u8) anyerror!model.Turn {
        const self: *ProviderAdapter = @ptrCast(@alignCast(ctx));
        const a = (self.arena orelse return error.ConversationNotStarted).allocator();
        const req = self.req orelse return error.ConversationNotStarted;
        if (tool_result) |text| {
            if (self.pending_index >= self.pending_calls.len) return error.ToolResultWithoutCall;
            const call = self.pending_calls[self.pending_index];
            const tp = try a.alloc(api.Part, 1);
            tp[0] = .{ .tool_result = .{
                .id = call.id,
                .output = try a.dupe(u8, text),
                .is_err = !std.mem.eql(u8, call.name, req.tool_name),
            } };
            try self.msgs.append(a, .{ .role = .tool, .parts = tp });
            self.pending_index += 1;
            if (self.pending_index < self.pending_calls.len)
                return self.pendingTurn(a, req);
            self.pending_calls = &.{};
            self.pending_index = 0;
        } else if (self.pending_calls.len != 0) return error.ToolResultRequired;
        if (self.canceled()) return .cancel;
        const wm = req.model;
        const mdl_id = if (wm) |m| m.id else self.session_model;
        const mdl_provider = if (wm) |m| m.provider else self.session_provider;
        // `stageThinkingLevel` (consolidation.ts:365-372) mapped through the
        // native level table `core/loop.zig` `thinkingLevelOpts`.
        const level = model.stageThinkingLevel(req.config, req.stage, mdl_provider, mdl_id);
        const opts = core_loop.thinkingLevelOpts(.{ .max_out = @intCast(@min(req.max_tokens, std.math.maxInt(u32))) }, level);
        // Startup can block in receiveHead, or pause in a retry with no
        // live socket. Keep a single idle budget across startup and the SSE
        // reader, including partial headers and partial event lines.
        var watch = Watch{ .adapter = self, .last = .init(net.awakeMs()) };
        const previous = net.read_progress;
        const previous_idle = net.read_idle_ms;
        net.read_progress = if (self.idle_timeout_ms != 0) &watch.last else null;
        net.read_idle_ms = self.idle_timeout_ms;
        defer {
            net.read_progress = previous;
            net.read_idle_ms = previous_idle;
        }
        const watching = self.idle_timeout_ms != 0 or self.cancel != null;
        const watcher = if (watching) try std.Thread.spawn(.{}, Watch.run, .{&watch}) else null;
        defer if (watcher) |thread| {
            watch.done.set(iog.get());
            thread.join();
        };
        const stream = self.provider.startInterruptibly(.{
            .model = mdl_id,
            .provider = mdl_provider,
            .msgs = self.msgs.items,
            .tools = &self.tool,
            .opts = opts,
        }, .{
            .slot = if (watching) &watch.slot else null,
            .cancel = if (watching) &watch.cancel_src else null,
            .provider_retry = api.start_interrupt.provider_retry,
        }) catch |e| {
            if (watch.outcome()) |turn| return turn;
            return failTurn(a, e);
        };
        defer stream.deinit();
        // AbortSlot holds its lock through abort(). Withdraw the stream
        // before freeing it, even when interruption wins the handoff.
        if (watching) watch.slot.set(stream.aborter());
        defer if (watching) watch.slot.set(null);
        self.turns += 1;
        var text: std.ArrayList(u8) = .empty;
        var calls: std.ArrayList(api.ToolCall) = .empty;
        while (true) {
            if (watch.outcome()) |turn| return turn;
            const read = stream.next();
            // A shutdown can appear as an error, a canceled stop, or EOF.
            if (watch.outcome()) |turn| return turn;
            const ev = (read catch |e| return failTurn(a, e)) orelse break;
            switch (ev) {
                .text => |t| try text.appendSlice(a, t),
                .thinking, .tool_result => {},
                .tool_call => |tc| try calls.append(a, .{
                    .id = try a.dupe(u8, tc.id),
                    .name = try a.dupe(u8, tc.name),
                    .args = try a.dupe(u8, tc.args),
                }),
                .usage => |u| {
                    self.usage.in_tok +|= u.in_tok;
                    self.usage.out_tok +|= u.out_tok;
                    self.usage.tot_tok +|= u.tot_tok;
                    self.usage.cache_read +|= u.cache_read;
                    self.usage.cache_write +|= u.cache_write;
                },
                .stop => |s| switch (s.reason) {
                    .canceled => return .cancel,
                    .err => return .{ .fail = if (text.items.len > 0) text.items else "provider stop reason error" },
                    .done, .max_out, .tool => {},
                },
                .err => |m| return .{ .fail = try a.dupe(u8, m) },
            }
        }
        if (calls.items.len != 0) {
            const text_parts: usize = if (text.items.len == 0) 0 else 1;
            const parts = try a.alloc(api.Part, calls.items.len + text_parts);
            if (text_parts != 0) parts[0] = .{ .text = text.items };
            for (calls.items, parts[text_parts..]) |call, *part| part.* = .{ .tool_call = call };
            try self.msgs.append(a, .{ .role = .assistant, .parts = parts });
            self.pending_calls = calls.items;
            self.pending_index = 0;
            return self.pendingTurn(a, req);
        }
        return .{ .text = text.items };
    }

    // pi-agent-core agent-loop.js:487-494 returns an error tool result for an
    // undeclared name so the same conversation can correct it. Keep the call
    // and its id in the normal result queue, but never execute its arguments.
    fn pendingTurn(self: *ProviderAdapter, a: Allocator, req: model.Request) !model.Turn {
        const call = self.pending_calls[self.pending_index];
        if (std.mem.eql(u8, call.name, req.tool_name)) return .{ .tool_call = call.args };
        return .{ .tool_error = try std.fmt.allocPrint(a, "Tool {s} not found", .{call.name}) };
    }

    fn failTurn(a: Allocator, e: anyerror) anyerror!model.Turn {
        if (e == error.OutOfMemory) return e;
        return .{ .fail = try a.dupe(u8, @errorName(e)) };
    }
};

const Watch = struct {
    adapter: *const ProviderAdapter,
    slot: api.AbortSlot = .{},
    cancel_src: api.CancelSrc = .{ .vt = &api.CancelSrc.Bind(Watch, canceled).vt },
    last: std.atomic.Value(i64),
    done: std.Io.Event = .unset,
    interrupted: std.atomic.Value(Reason) = .init(.none),

    const Reason = enum(u8) { none, timeout, cancel };

    fn remaining(self: *const Watch) u64 {
        const ms = self.adapter.idle_timeout_ms;
        if (ms == 0) return std.math.maxInt(u64);
        const elapsed = net.awakeMs() -| self.last.load(.acquire);
        return ms -| @as(u64, @intCast(@max(0, elapsed)));
    }

    fn outcome(self: *const Watch) ?model.Turn {
        const reason = self.interrupted.load(.acquire);
        if (reason == .cancel or self.adapter.canceled()) return .cancel;
        if (reason == .timeout or self.remaining() == 0) return .{ .fail = "provider idle timeout" };
        return null;
    }

    fn canceled(self: *Watch) bool {
        return self.outcome() != null;
    }

    fn interrupt(self: *Watch, reason: Reason) void {
        self.interrupted.store(reason, .release);
        self.slot.abort();
    }

    fn run(self: *Watch) void {
        // Only a cancel hook needs regular polling. Completion wakes the
        // watcher immediately, including on a fast startup failure.
        const max_wait: u64 = if (self.adapter.cancel != null) 5 else std.time.ms_per_s;
        while (!self.done.isSet()) {
            if (self.adapter.canceled()) return self.interrupt(.cancel);
            const left = self.remaining();
            if (left == 0) return self.interrupt(.timeout);
            const ms: i64 = @intCast(@min(left, max_wait));
            self.done.waitTimeout(iog.get(), .{ .duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake } }) catch |err| switch (err) {
                error.Timeout => continue,
                error.Canceled => return self.interrupt(.cancel),
            };
            return;
        }
    }
};
