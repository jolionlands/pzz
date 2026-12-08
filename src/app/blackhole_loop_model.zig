//! P17 loop model seam: the `Transport` callback contract the root runtime
//! implements (one model turn per `next` call) and `FakeModel`, a scripted
//! test adapter that drives the exact same path. No provider is called here.
const std = @import("std");
const bh = @import("blackhole.zig");

const Allocator = std.mem.Allocator;

/// One worker conversation: system prompt, the first user message and the
/// single tool the worker may call (`agents/*/agent.ts`).
pub const Request = struct {
    stage: bh.Stage,
    /// null = the session model (last resort while `sessionFallback` is on).
    model: ?bh.WorkerModel,
    system: []const u8,
    user: []const u8,
    tool_name: []const u8,
    tool_description: []const u8,
    tool_schema_json: []const u8,
    max_tokens: u64,
    /// The run's config, borrowed for the conversation: the transport resolves
    /// the worker thinking level from it (`stageThinkingLevel`,
    /// `src/om/consolidation.ts:365-372`; `findCandidateConfig`,
    /// `src/om/runtime.ts:571-581`).
    config: *const bh.Config,
};

/// `findCandidateConfig(resolved) ?? stageModelConfig(stage)` -> `.thinking`,
/// then `config.model?.thinking`, then `"low"`.
pub fn stageThinkingLevel(cfg: *const bh.Config, stage: bh.Stage, provider: []const u8, id: []const u8) []const u8 {
    const stage_model = findCandidateConfig(cfg, stage, provider, id) orelse bh.candidateList(cfg, stage)[0];
    if (stage_model) |m| if (m.thinking) |t| return t;
    if (cfg.model) |m| if (m.thinking) |t| return t;
    return "low";
}

/// `buildCandidateList(stageModel, stageFallbacks)` searched by provider/id,
/// then `config.model` (`src/om/runtime.ts:347-356,571-581`).
fn findCandidateConfig(cfg: *const bh.Config, stage: bh.Stage, provider: []const u8, id: []const u8) ?bh.WorkerModel {
    if (provider.len == 0 or id.len == 0) return null;
    const base = bh.candidateList(cfg, stage);
    const fb = switch (stage) {
        .observer => cfg.observer_fallback_models,
        .reflector => cfg.reflector_fallback_models,
        .dropper => cfg.dropper_fallback_models,
    };
    if (base[0]) |m| if (same(m, provider, id)) return m;
    for (fb) |m| if (same(m, provider, id)) return m;
    if (cfg.model) |m| if (same(m, provider, id)) return m;
    return null;
}

fn same(m: bh.WorkerModel, provider: []const u8, id: []const u8) bool {
    return std.mem.eql(u8, m.provider, provider) and std.mem.eql(u8, m.id, id);
}

/// What one model turn produced. Slices are BORROWED: valid only until the next
/// `Transport.next`/`begin` call (FakeModel returns script slices; the provider
/// adapter returns slices from its per-conversation arena). The loop never
/// frees them and copies what it keeps. The alloc passed to `next` is scratch.
pub const Turn = union(enum) {
    /// The model called the stage tool with these raw JSON arguments.
    tool_call: []const u8,
    /// An undeclared tool: return this error to the model without executing its arguments.
    tool_error: []const u8,
    /// The model answered in plain text: the conversation is over.
    text: []const u8,
    /// The provider errored (stopReason=error): the attempt failed.
    fail: []const u8,
    /// The user aborted: stop everything, append nothing.
    cancel,
};

/// Callback contract. `begin` starts a conversation; `next` runs one model
/// turn, receiving the previous tool result text (null on the first turn);
/// `generation` returns the session generation, bumped on every session
/// restart, so a stale loop never appends (PR #58 guard).
pub const Usage = struct {
    in_tok: u64 = 0,
    out_tok: u64 = 0,
    tot_tok: u64 = 0,
    cache_read: u64 = 0,
    cache_write: u64 = 0,
};

pub const Transport = struct {
    /// Cumulative usage of this transport (null = not tracked); the loop
    /// persists the delta of each run.
    usage: ?*const fn (ctx: *anyopaque) Usage = null,
    ctx: *anyopaque,
    begin: *const fn (ctx: *anyopaque, req: Request) anyerror!void,
    next: *const fn (ctx: *anyopaque, alloc: Allocator, tool_result: ?[]const u8) anyerror!Turn,
    generation: *const fn (ctx: *anyopaque) u64,
};

pub const Step = union(enum) {
    tool_call: []const u8,
    text: []const u8,
    fail: []const u8,
    cancel,
};

pub const FakeModel = struct {
    script: []const Step,
    repeat_last: bool = false,
    /// 1-based call number after which the session generation is bumped.
    on_call_restart_session: usize = 0,
    pos: usize = 0,
    calls: usize = 0,
    gen: u64 = 0,

    pub fn calls_remaining(self: *const FakeModel) usize {
        return self.script.len - self.pos;
    }

    pub fn transport(self: *FakeModel) Transport {
        return .{ .ctx = self, .begin = begin, .next = next, .generation = generation };
    }

    fn begin(_: *anyopaque, _: Request) anyerror!void {}

    fn generation(ctx: *anyopaque) u64 {
        const self: *FakeModel = @ptrCast(@alignCast(ctx));
        return self.gen;
    }

    fn next(ctx: *anyopaque, _: Allocator, _: ?[]const u8) anyerror!Turn {
        const self: *FakeModel = @ptrCast(@alignCast(ctx));
        if (self.script.len == 0) return error.FakeModelExhausted;
        if (self.pos >= self.script.len and !self.repeat_last) return error.FakeModelExhausted;
        const idx = if (self.pos >= self.script.len) self.script.len - 1 else self.pos;
        if (self.pos < self.script.len) self.pos += 1;
        self.calls += 1;
        if (self.on_call_restart_session != 0 and self.calls == self.on_call_restart_session) self.gen += 1;
        return switch (self.script[idx]) {
            .tool_call => |j| .{ .tool_call = j },
            .text => |t| .{ .text = t },
            .fail => |m| .{ .fail = m },
            .cancel => .cancel,
        };
    }
};
