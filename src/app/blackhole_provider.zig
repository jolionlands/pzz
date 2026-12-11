//! P17 production `loop.Transport` over a native `core.providers.Provider`.
//! One conversation = system + user message and exactly one tool; each tool
//! result is forwarded as the next request. Provider text / tool_call / stop /
//! error / cancel map onto `loop.Turn`. No route logic lives here: the
//! provider's own per-request routing resolves `Request.provider` + `model`.
const std = @import("std");
const iog = @import("iog");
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
    generation_hook: ?GenerationHook = null,
    /// Body-idle cap (ms) for worker streams, resolved in
    /// `blackhole_live.zig` from `providerIdleTimeoutMs` (unset inherits
    /// pi's 300 s `httpIdleTimeoutMs` default). 0 = disabled. The cap
    /// restarts on every stream event, so a trickling stream of any total
    /// duration passes while a silent one is interrupted.
    idle_timeout_ms: u64 = 300_000,
    idle_timed_out: bool = false,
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
        const stream = self.provider.start(.{
            .model = mdl_id,
            .provider = mdl_provider,
            .msgs = self.msgs.items,
            .tools = &self.tool,
            .opts = opts,
        }) catch |e| return failTurn(a, e);
        defer stream.deinit();
        self.turns += 1;
        var text: std.ArrayList(u8) = .empty;
        var calls: std.ArrayList(api.ToolCall) = .empty;
        while (true) {
            if (self.canceled()) {
                if (stream.aborter()) |ab| ab.abort();
                return .cancel;
            }
            const ev = (nextEvent(self, stream) catch |e| return failTurn(a, e)) orelse break;
            if (self.canceled()) {
                if (stream.aborter()) |ab| ab.abort();
                return .cancel;
            }
            if (self.idle_timed_out) {
                self.idle_timed_out = false;
                if (text.items.len > 0) return .{ .text = text.items };
                return .{ .fail = try std.fmt.allocPrint(a, "provider idle timeout after {d}ms", .{self.idle_timeout_ms}) };
            }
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

    /// One stream read, interrupted from a watcher thread on cancel or on
    /// body-idle expiry. A provider stream's `next` blocks in the body read
    /// (the SSE reader has no deadline of its own), so checking between
    /// events can never interrupt a silent stream; the watcher aborts the
    /// socket instead (`stream.aborter()`), exactly as a user cancel does.
    /// The idle deadline is armed before the read and re-armed only when an
    /// event actually arrives, so progress — not elapsed time — is what
    /// keeps a trickling stream alive. With the cap disabled and no cancel
    /// hook there is nothing to interrupt with, and the read stays direct.
    fn nextEvent(self: *ProviderAdapter, stream: *api.Stream) !?api.Event {
        if (self.idle_timeout_ms == 0 and self.cancel == null) return stream.next();
        var job: ReadJob = .{
            .self = self,
            .stream = stream,
            .deadline_ns = idleDeadline(iog.get(), self.idle_timeout_ms),
        };
        var thread = std.Thread.spawn(.{}, ReadJob.run, .{&job}) catch return error.ThreadSpawnFailed;
        defer thread.join();
        const io = iog.get();
        while (!job.done.load(.acquire)) {
            if (self.canceled()) {
                if (stream.aborter()) |ab| ab.abort();
                break;
            }
            if (self.idle_timeout_ms != 0 and job.deadline_ns.load(.acquire) <= nowNs(io)) {
                self.idle_timed_out = true;
                if (stream.aborter()) |ab| ab.abort();
                break;
            }
            if (job.done.load(.acquire)) break;
            std.Io.sleep(io, .fromNanoseconds(2 * std.time.ns_per_ms), .awake) catch break;
        }
        if (job.err) |e| return e;
        return job.result;
    }

    const ReadJob = struct {
        self: *ProviderAdapter,
        stream: *api.Stream,
        result: ?api.Event = null,
        err: ?anyerror = null,
        done: std.atomic.Value(bool) = .init(false),
        deadline_ns: std.atomic.Value(i64),

        fn run(job: *ReadJob) void {
            job.result = job.stream.next() catch |e| {
                job.err = e;
                job.done.store(true, .release);
                return;
            };
            const io = iog.get();
            job.deadline_ns.store(idleDeadline(io, job.self.idle_timeout_ms), .release);
            job.done.store(true, .release);
        }
    };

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

/// Awake-clock deadline `ms` from now; 0 (disabled) never expires.
fn idleDeadline(io: std.Io, ms: u64) i64 {
    if (ms == 0) return std.math.maxInt(i64);
    const span = std.math.mul(i64, std.math.cast(i64, ms) orelse std.math.maxInt(i64), std.time.ns_per_ms) catch std.math.maxInt(i64);
    return nowNs(io) +% span;
}

fn nowNs(io: std.Io) i64 {
    return std.math.cast(i64, std.Io.Clock.now(.awake, io).nanoseconds) orelse std.math.maxInt(i64);
}
