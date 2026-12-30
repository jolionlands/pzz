//! One child agent as the UI shows it: who works on what, how far it is and
//! how it ended. The `subagent` and `bg_wait` tools put these records in their
//! result's details, so a chat row reads the same after a resume. The live strip
//! above the editor draws them straight from the jobs.
const std = @import("std");
const iog = @import("iog");
const subagents = @import("subagents.zig");
const short_text = @import("short_text.zig");

const Allocator = std.mem.Allocator;

pub const State = enum {
    running,
    /// Writing text, which is its answer unless another tool follows.
    replying,
    /// The answer is done; the parent's own checks still run.
    finishing,
    stopping,
    done,
    failed,
    timed_out,
    canceled,

    pub fn live(self: State) bool {
        return switch (self) {
            .running, .replying, .finishing, .stopping => true,
            else => false,
        };
    }
};

pub const Stat = struct {
    agent: []const u8 = "",
    id: []const u8 = "",
    title: []const u8 = "",
    state: State = .running,
    background: bool = false,
    model: []const u8 = "",
    /// The tool it started last, and what that tool works on.
    tool: []const u8 = "",
    detail: []const u8 = "",
    tools: u32 = 0,
    tokens: u64 = 0,
    ms: u64 = 0,
    /// Why it failed.
    err: []const u8 = "",
};

/// One workflow of a wait for all jobs.
pub const FlowStat = struct { id: []const u8 = "", name: []const u8 = "", state: State = .running, agents: u32 = 0 };

/// The details of a `subagent` or `bg_wait` result.
pub const Details = struct {
    agents: []const Stat = &.{},
    /// Pi's own row for these tools takes the length of `results`, so a session
    /// that is opened there needs the list. pz's records are in `agents`.
    results: []const bool = &.{},
    /// The workflows a wait for all jobs waited for.
    workflows: []const FlowStat = &.{},
    /// `bg_wait` stopped waiting while these agents kept working.
    gave_up: bool = false,
};

pub fn stateOf(job: *const subagents.Job) State {
    return switch (job.getState()) {
        .running => if (job.stop_requested.load(.acquire))
            .stopping
        else if (job.steer_closed.load(.acquire))
            .finishing
        else if (job.replying.load(.acquire)) .replying else .running,
        .done => .done,
        .err => if (job.timed_out) .timed_out else .failed,
        .canceled => .canceled,
    };
}

/// Borrows the job's fixed strings and copies what the worker still writes
/// into `live`, which must outlive the record.
pub fn of(job: *subagents.Job, live: *subagents.Live, now_ms: i64) Stat {
    const state = stateOf(job);
    live.* = job.liveCopy();
    const usage = job.usageSnapshot();
    const spent = usage.input +| usage.output +| usage.cache_read +| usage.cache_write;
    const end = if (state.live()) now_ms else job.ended_ms orelse now_ms;
    return .{
        .agent = job.agent_id,
        .id = job.id,
        .title = job.title.text(),
        .state = state,
        .background = job.isBackground(),
        .model = job.model() orelse "",
        .tool = live.tool.text(),
        .detail = live.detail.text(),
        .tools = live.tools,
        .tokens = if (live.tokens != 0) live.tokens else spent,
        .ms = @intCast(@max(0, end - job.started_ms)),
        .err = if (state == .failed or state == .timed_out) firstLine(job.err_msg orelse "") else "",
    };
}

fn firstLine(text: []const u8) []const u8 {
    const line = text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len];
    if (line.len <= 200) return line;
    var end: usize = 200;
    while (end > 0 and (line[end] & 0xC0) == 0x80) end -= 1;
    return line[0..end];
}

/// The details JSON of a result about `jobs`, owned by `alloc`.
pub fn json(alloc: Allocator, jobs: []const *subagents.Job, gave_up: bool) Allocator.Error![]u8 {
    return waitJson(alloc, jobs, &.{}, gave_up);
}

pub fn waitJson(alloc: Allocator, jobs: []const *subagents.Job, flows: []const FlowStat, gave_up: bool) Allocator.Error![]u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const stats = try arena.allocator().alloc(Stat, jobs.len);
    const now = iog.unixMilli();
    for (jobs, stats) |job, *stat| {
        const live = try arena.allocator().create(subagents.Live);
        stat.* = of(job, live, now);
        // What it does this second is for the live strip, not for a record.
        stat.tool = "";
        stat.detail = "";
    }
    return std.json.Stringify.valueAlloc(alloc, Details{ .agents = stats, .workflows = flows, .gave_up = gave_up }, .{});
}
