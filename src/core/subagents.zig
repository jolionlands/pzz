//! Row P20 (`P20-SUBAGENTS`): the owner's `pi-subagents` 0.73.1 tools
//! `subagent` and `bg_wait`, native, and the run model behind them.
//!
//! The two tools are the ones the package's extension registers:
//! `subagent` in `src/extension/index.js:745` and `bg_wait` in
//! `src/runs/background/wait-tool.js:33`. Their names, parameter schemas,
//! descriptions, prompt snippets and result texts are the package's own;
//! the run model behind them is pz's.
//!
//! The package's schema has a field for every feature of the package: the
//! workflows, the missions, the watchdog, the schedules, the lanes and the
//! management actions. pz's native tool runs one child agent, so every field
//! it does not act on is named in the error the tool answers with. The
//! fields it does act on are the ones of the one-child path:
//!
//! * `agent` names the agent the child plays. The parent resolves the name
//!   against the agent definitions (`subagent_agents.zig`: the profile's
//!   `<agent dir>/agents`, the project's `.pi/agents` and `.agents`) before
//!   anything starts; the child gets the definition's system prompt, model and
//!   thinking level over the RPC. An unknown name is a tool error that lists
//!   the agents, and `{action:"list"}` lists them without a call.
//! * `task` is the task the child works on.
//! * `model` names the model the child runs on.
//! * `async` (default true) runs the child in the background: the call
//!   returns a job id at once, and when the child ends its result reaches
//!   the parent's conversation as a `subagent-notify` message (see
//!   `NoticeSink`). `async:false` blocks the turn until the child answers.
//! * `timeoutMs` is how long the run may take.
//!
//! The run model:
//!
//! * `subagent` starts a child pz agent over pz's child-agent RPC
//!   (`core/agent.zig`). In the foreground the call waits for the child's
//!   final answer; in the background it returns a job id and the child keeps
//!   running.
//! * A background job that ends (done, failed, stopped, timed out) posts one
//!   notice through the run's `NoticeSink`: the parent's session records it
//!   as a `custom_message` and wakes the parent, the way the package's
//!   `pi.sendMessage({customType:"subagent-notify"}, {triggerTurn:true})`
//!   does (`notify.js:470-496`).
//! * `bg_wait` waits for background jobs, with a timeout, and returns their
//!   results. A cancelled tool call (Esc) ends the wait.
//! * `subagent({action:"status", id?})` answers one job's state and result,
//!   or the state of every job of the run.
//! * A running job can be steered (a message is handed to the child) and
//!   stopped (the child is asked to stop, then killed).
//! * Every child is cleaned up: when the tool call is cancelled, when the job
//!   is stopped, and when the run ends (`Run.deinit`). On Windows the child
//!   tree is owned by a job object with `KILL_ON_JOB_CLOSE`, so the cleanup
//!   kills the tree and not just the direct child.
//!
//! The child these tools start is pz's own child-agent mode (`pz --child
//! <agent_id> <policy_hash> <fd>`, `app/child.zig`).
const std = @import("std");
const iog = @import("iog");
const rpc = @import("agent.zig");
const plugin = @import("tools/plugin.zig");
const tools = @import("tools.zig");
const fs_secure = @import("fs_secure.zig");
const agent_defs = @import("subagent_agents.zig");

const Allocator = std.mem.Allocator;
const budget = @import("subagent_budget.zig");
const Value = std.json.Value;

/// The exact public tool names the package's extension registers.
pub const subagent_name = "subagent";
pub const bg_wait_name = "bg_wait";

/// The npm package whose extension registers the two tools.
pub const package_name = "pi-subagents";

/// The description of the `subagent` tool: what pz's native tool does and
/// nothing else. The package's own text sends the model to workflows,
/// `{action:"models"}` and `{action:"guide"}`, which this tool refuses.
pub const subagent_description =
    \\Run one child agent on one task. Call {agent,task} with optional model, timeoutMs (alias maxRuntimeMs), toolBudget, usageBudget, checkpointBeforeDeadlineMs and async.
    \\agent must be a name that {action:"list"} returns: call it first to see the agents, their descriptions and models. An unknown name is refused and the answer lists the available ones.
    \\async defaults to true: the child starts in the background, the call returns a job id at once and the turn goes on. When the child ends, its result arrives in this conversation as a message that names the job, so do not sleep, poll or call bg_wait for it. Several subagent calls in one reply run in parallel.
    \\async:false blocks the turn until the child answers or timeoutMs (at most 30 minutes) ends it; use it only when this turn cannot go on without the answer.
    \\{action:"status",id:"subagent-1"} returns one job's state and, once it ended, its result; {action:"status"} lists every job of this session.
    \\Only delegate when the operator asked for it or applicable instructions allow it. This tool has no workflows, chains, lanes, missions, schedules, guides or model listing.
;

/// The snippet the package's `subagent` tool adds to the system prompt
/// (`SUBAGENT_TOOL_PROMPT_SNIPPET`).
pub const subagent_prompt_snippet =
    "For operator-requested delegation, use subagents; list the agents first and use async:true for independent or long tasks.";

/// The guidelines the package's `subagent` tool adds to the system prompt
/// (`SUBAGENT_TOOL_PROMPT_GUIDELINES`).
pub const subagent_prompt_guidelines = [_][]const u8{
    "Do not invoke subagents unless the operator requested delegation directly or through applicable instructions.",
};

/// The description of the `bg_wait` tool: the three fields pz acts on.
pub const bg_wait_description =
    \\Wait for background subagent jobs and return their results. A background job's result already arrives in this conversation on its own when the job ends: call bg_wait only when this turn cannot go on without it.
    \\{ id: "subagent-1" } waits for that job; { all: true } waits for every background job of this session. timeoutMs (at most 30 minutes, default 30 minutes) stops the wait; the jobs keep running and the answer says which are still active. A cancelled call stops the wait at once.
;

/// The parameter schema of `subagent`: the fields pz acts on
/// (`supported_subagent_fields`, plus `action`, `capabilities` and `id` for
/// `{action:"list"}` and `{action:"status"}`). The property texts are the
/// package's where the field is and says what pz does.
pub const subagent_schema_json =
    \\{"type":"object","properties":{
    \\"agent":{"description":"Agent name from {action:\"list\"}.","type":"string"},
    \\"task":{"description":"The task the child works on; requires agent.","type":"string"},
    \\"action":{"description":"\"list\": the agents this session can run. \"status\": one job's state and result (with id), or every job of this session. Do not combine with agent or task.","type":"string","enum":["list","status"]},
    \\"capabilities":{"description":"With action list: accepted and ignored; the list always shows name, source, description and model.","type":"boolean"},
    \\"id":{"description":"With action status: the job id a subagent call returned, e.g. subagent-1. Omit it for every job of this session.","type":"string"},
    \\"model":{"description":"Child model provider/id; bare id only if unique. Suffix :off/minimal/low/medium/high/xhigh/max overrides agent thinking default.","type":"string"},
    \\"async":{"description":"Background, default true: the call returns a job id at once and the result arrives in this conversation when the child ends. false blocks the turn until the child answers.","type":"boolean"},
    \\"timeoutMs":{"minimum":1,"description":"Foreground and single async runs use config timeoutMs, else 30m; async composites have no default parent deadline. Alias maxRuntimeMs; must agree.","type":"integer"},
    \\"maxRuntimeMs":{"minimum":1,"description":"Alias timeoutMs (same defaults).","type":"integer"},
    \\"toolBudget":{"type":"object","properties":{"soft":{"type":"integer","minimum":1},"hard":{"type":"integer","minimum":1},"block":{"anyOf":[{"type":"array","minItems":1,"items":{"type":"string","minLength":1}},{"type":"string","enum":["*"]}]}},"required":["hard"],"additionalProperties":false,"description":"soft <= hard; after hard block read/grep/find/ls or '*' for all."},
    \\"usageBudget":{"type":"object","properties":{"tokens":{"type":"object","properties":{"soft":{"type":"number","exclusiveMinimum":0},"hard":{"type":"number","exclusiveMinimum":0}},"required":["hard"],"additionalProperties":false},"costUsd":{"type":"object","properties":{"soft":{"type":"number","exclusiveMinimum":0},"hard":{"type":"number","exclusiveMinimum":0}},"required":["hard"],"additionalProperties":false}},"minProperties":1,"additionalProperties":false,"description":"tokens or costUsd; soft <= hard. Root-only reported usage; blocks launches. Running children are not stopped."},
    \\"checkpointBeforeDeadlineMs":{"minimum":1,"maximum":2147483647,"description":"Async single-agent runs only: the runner requests that the child checkpoint and stop this many ms before the run deadline (best-effort; the deadline kill still applies).","type":"integer"}
    \\}}
;

/// The parameter schema of `bg_wait`: `id`, `all` and `timeoutMs`
/// (`supported_bg_wait_fields`).
pub const bg_wait_schema_json =
    \\{"type":"object","properties":{
    \\"id":{"description":"Job id from an async:true subagent call, e.g. subagent-1. Omit it to wait for every background job.","type":"string"},
    \\"all":{"description":"Wait for every background job of this session to finish.","type":"boolean"},
    \\"timeoutMs":{"minimum":1,"description":"Give up waiting after this many milliseconds (the jobs keep running). Default and maximum 1800000 (30 minutes).","type":"integer"}
    \\}}
;

/// How long `bg_wait` waits when the caller names no timeout (ms). The
/// package's default: thirty minutes.
pub const default_wait_timeout_ms: i64 = 30 * 60_000;

/// The longest timeout `bg_wait` accepts (ms). A longer wait is a tool call
/// that outlives the turn that made it.
pub const max_wait_timeout_ms: i64 = 30 * 60_000;

/// How long a `subagent` run may take when the caller names no timeout (ms).
/// The package's default for a foreground run: thirty minutes.
pub const default_run_timeout_ms: i64 = 30 * 60_000;

/// The longest timeout a `subagent` run may take (ms).
pub const max_run_timeout_ms: i64 = 30 * 60_000;

// ---------------------------------------------------------------------------
// Arguments
// ---------------------------------------------------------------------------

/// The validated arguments of one `subagent` call.
pub const SubagentArgs = struct {
    /// The agent the child plays: the profile it works in.
    agent: []const u8,
    /// The task the child works on.
    task: []const u8,
    /// The model the child runs on. Null when the caller named none.
    model: ?[]const u8 = null,
    /// The package's `async`: the child runs in the background. The tool's
    /// default is true (`parseSubagentArgs`); a caller that builds the
    /// arguments itself (`/run`, the refine proposal) says what it wants.
    background: bool = false,
    /// How long the run may take (ms).
    timeout_ms: i64 = default_run_timeout_ms,
    /// The file the child's output is written to and read back from: the
    /// package's `output` (`single-output.js:88-111`). Null when the caller
    /// named none.
    output_path: ?[]const u8 = null,
    /// The package's `outputMode` (`single-output.js:1-3`): `inline` shows the
    /// child's answer and the saved file's reference, `file_only` shows the
    /// reference alone.
    output_mode: OutputMode = .inline_answer,
    /// The package's `toolBudget`: sent to the child in the RPC run (hard,
    /// soft); the child counts and blocks.
    tool_budget: ?budget.ToolBudget = null,
    /// The package's `usageBudget`: root-only; gates NEW launches.
    usage_budget: ?budget.UsageBudget = null,
    /// The package's `checkpointBeforeDeadlineMs`.
    checkpoint_ms: ?i64 = null,
    /// The resolved definition: its body, frontmatter removed. Set by
    /// `applyDefinition`; the slices are borrowed until the job copies them.
    system_prompt: ?[]const u8 = null,
    /// `replace` or `append`: how `system_prompt` meets the child's own.
    system_prompt_mode: ?[]const u8 = null,
    /// The definition's thinking level; set only when the call named no model.
    thinking: ?[]const u8 = null,
    /// The definition's `tools` and `excludeTools`: the child's `--tools` and
    /// `--exclude-tools`. Borrowed like `system_prompt`.
    tools: ?[]const u8 = null,
    exclude_tools: ?[]const u8 = null,

    /// The agent id the child runs under: the profile it plays.
    pub fn agentId(self: SubagentArgs) []const u8 {
        return self.agent;
    }
};

/// The package's `outputMode` (`single-output.js:242-247`, `:397-419`).
/// The package's strings are `inline` and `file-only`; `inline` is a Zig
/// keyword, so the field is spelled `inline_answer`.
pub const OutputMode = enum { inline_answer, file_only };

/// The validated arguments of one `bg_wait` call.
pub const BgWaitArgs = struct {
    /// The job id the wait is for. Null waits for every background job.
    id: ?[]const u8 = null,
    /// Wait for every background job of the run.
    all: bool = false,
    /// How long to wait (ms).
    timeout_ms: i64 = default_wait_timeout_ms,
};

pub const ArgsError = error{InvalidArgs};

/// The fields of the package's `subagent` schema that pz's native tool acts
/// on. Every other field of the schema is named in the error the tool
/// answers with.
pub const supported_subagent_fields = [_][]const u8{ "agent", "task", "model", "async", "timeoutMs", "maxRuntimeMs", "toolBudget", "usageBudget", "checkpointBeforeDeadlineMs" };

/// The fields of the package's `bg_wait` schema that pz's native tool acts
/// on.
pub const supported_bg_wait_fields = [_][]const u8{ "id", "all", "timeoutMs" };

/// The arguments of a `subagent` call. The handler refuses a shape the
/// schema does not allow, so a caller that skips validation cannot smuggle
/// one in.
pub fn parseSubagentArgs(args: Value) ArgsError!SubagentArgs {
    if (args != .object) return error.InvalidArgs;
    const agent = args.object.get("agent") orelse return error.InvalidArgs;
    if (agent != .string) return error.InvalidArgs;
    if (agent.string.len == 0) return error.InvalidArgs;
    const task = args.object.get("task") orelse return error.InvalidArgs;
    if (task != .string) return error.InvalidArgs;
    if (task.string.len == 0) return error.InvalidArgs;
    var out: SubagentArgs = .{ .agent = agent.string, .task = task.string };
    if (try optString(args.object, "model")) |model| {
        if (model.len == 0) return error.InvalidArgs;
        out.model = model;
    }
    // The package's `asyncByDefault`: a call that does not say runs in the
    // background, and its result reaches the conversation when it ends.
    out.background = (try optBool(args.object, "async")) orelse true;
    const timeout = try optNumber(args.object, "timeoutMs");
    const alias = try optNumber(args.object, "maxRuntimeMs");
    if (timeout != null and alias != null and timeout.? != alias.?) return error.InvalidArgs;
    const named = timeout orelse alias;
    if (named) |value| {
        if (!std.math.isFinite(value) or value < 1) return error.InvalidArgs;
        const ms: i64 = @intFromFloat(@floor(value));
        if (ms > max_run_timeout_ms) return error.InvalidArgs;
        out.timeout_ms = ms;
    }
    return out;
}

/// The arguments of a `bg_wait` call.
pub fn parseBgWaitArgs(args: Value) ArgsError!BgWaitArgs {
    if (args != .object) return error.InvalidArgs;
    var out: BgWaitArgs = .{};
    if (try optString(args.object, "id")) |id| {
        if (id.len == 0) return error.InvalidArgs;
        out.id = id;
    }
    if (try optBool(args.object, "all")) |all| out.all = all;
    if (try optNumber(args.object, "timeoutMs")) |timeout| {
        if (!std.math.isFinite(timeout) or timeout < 1) return error.InvalidArgs;
        const ms: i64 = @intFromFloat(@floor(timeout));
        if (ms > max_wait_timeout_ms) return error.InvalidArgs;
        out.timeout_ms = ms;
    }
    return out;
}

/// The first field of the call that pz's native tool does not act on, or
/// null when every field is one it acts on.
pub fn unsupportedSubagentField(args: Value) ?[]const u8 {
    if (args != .object) return null;
    var it = args.object.iterator();
    while (it.next()) |entry| {
        if (!isSupported(supported_subagent_fields[0..], entry.key_ptr.*)) return entry.key_ptr.*;
    }
    return null;
}

/// The first field of the call that pz's native `bg_wait` does not act on,
/// or null.
pub fn unsupportedBgWaitField(args: Value) ?[]const u8 {
    if (args != .object) return null;
    var it = args.object.iterator();
    while (it.next()) |entry| {
        if (!isSupported(supported_bg_wait_fields[0..], entry.key_ptr.*)) return entry.key_ptr.*;
    }
    return null;
}

fn isSupported(fields: []const []const u8, name: []const u8) bool {
    for (fields) |field| {
        if (std.mem.eql(u8, field, name)) return true;
    }
    return false;
}

fn optString(obj: std.json.ObjectMap, key: []const u8) ArgsError!?[]const u8 {
    const value = obj.get(key) orelse return null;
    return switch (value) {
        .null => null,
        .string => |text| text,
        else => error.InvalidArgs,
    };
}

fn optBool(obj: std.json.ObjectMap, key: []const u8) ArgsError!?bool {
    const value = obj.get(key) orelse return null;
    return switch (value) {
        .null => null,
        .bool => |flag| flag,
        else => error.InvalidArgs,
    };
}

fn optNumber(obj: std.json.ObjectMap, key: []const u8) ArgsError!?f64 {
    const value = obj.get(key) orelse return null;
    return switch (value) {
        .null => null,
        .integer => |number| @floatFromInt(number),
        .float => |number| number,
        else => error.InvalidArgs,
    };
}

// ---------------------------------------------------------------------------
// The run model
// ---------------------------------------------------------------------------

/// How a child agent is started. The real run starts pz's own child-agent
/// mode; a test hands in pz's child-agent harness, so the whole run model
/// can be exercised without a provider and without a network.
pub const Spawner = struct {
    context: ?*const anyopaque = null,
    spawn_fn: *const fn (context: ?*const anyopaque, alloc: Allocator, agent_id: []const u8, policy_hash: []const u8) anyerror!rpc.ChildProc,

    pub fn spawn(self: Spawner, alloc: Allocator, agent_id: []const u8, policy_hash: []const u8) !rpc.ChildProc {
        return self.spawn_fn(self.context, alloc, agent_id, policy_hash);
    }

    /// The production spawner: pz's own binary in its child-agent mode.
    pub const real: Spawner = .{ .spawn_fn = realSpawn };

    fn realSpawn(_: ?*const anyopaque, alloc: Allocator, agent_id: []const u8, policy_hash: []const u8) !rpc.ChildProc {
        return rpc.ChildProc.spawnAgent(alloc, agent_id, policy_hash);
    }
};

/// Whether the run's policy allows a child agent with this id.
pub const Gate = struct {
    context: ?*const anyopaque = null,
    allows_fn: *const fn (context: ?*const anyopaque, agent_id: []const u8) bool,

    pub fn allows(self: Gate, agent_id: []const u8) bool {
        return self.allows_fn(self.context, agent_id);
    }
};

/// Whether a NEW launch is refused for the root's reported usage
/// (`subagent_budget.launchBlock`; `subagent-executor.js:5488`, `:5804`).
/// Running children are never touched. `message_fn` returns the refusal text
/// (caller frees) or null when the launch may go ahead.
pub const LaunchGate = struct {
    context: ?*const anyopaque = null,
    message_fn: *const fn (context: ?*const anyopaque, alloc: Allocator) anyerror!?[]u8,

    pub fn message(self: LaunchGate, alloc: Allocator) !?[]u8 {
        return self.message_fn(self.context, alloc);
    }
};

/// The root's reported provider usage (`input`, `output`, `cache_*`,
/// `cost_micro_usd`), read when a launch is checked.
pub const UsageReader = struct {
    context: ?*anyopaque = null,
    read_fn: *const fn (context: ?*anyopaque) anyerror!rpc.Usage,

    pub fn read(self: UsageReader) !rpc.Usage {
        return self.read_fn(self.context);
    }
};

/// Where a background job's completion notice goes: the parent session's
/// message queue (`app/watchdog_delivery.zig` `Bridge.noticeSink`), which
/// records it as a `custom_message` of type `notice_custom_type` and wakes an
/// idle parent or queues it behind a running turn, as the package's
/// `pi.sendMessage(message, {triggerTurn:true})` does (`notify.js:470-496`).
///
/// Both functions are called on the job's worker thread, once per job, before
/// the job publishes its terminal state: whoever sees a background job ended
/// knows its notice is already queued. The sink copies the text.
pub const NoticeSink = struct {
    context: ?*anyopaque,
    /// Queues the notice. The text is borrowed for the call.
    post_fn: *const fn (context: ?*anyopaque, text: []const u8) anyerror!void,
    /// A notice that could not be built or queued. The worker thread has no
    /// caller to return the error to, so the sink keeps it for its consumer,
    /// which fails with it (`Bridge.checkError`).
    fail_fn: *const fn (context: ?*anyopaque, err: anyerror) void,

    pub fn post(self: NoticeSink, text: []const u8) !void {
        return self.post_fn(self.context, text);
    }

    pub fn fail(self: NoticeSink, err: anyerror) void {
        self.fail_fn(self.context, err);
    }
};

/// The `customType` of a completion notice (`notify.js:479`).
pub const notice_custom_type = "subagent-notify";

/// The state of a job.
pub const JobState = enum(u8) {
    running,
    done,
    err,
    canceled,

    pub fn terminal(self: JobState) bool {
        return self != .running;
    }

    pub fn name(self: JobState) []const u8 {
        return @tagName(self);
    }

    /// The word the package's `bg_wait` summary uses for this state
    /// (`summarizeTerminalRuns`: "1 complete", "1 failed").
    pub fn summaryWord(self: JobState) []const u8 {
        return switch (self) {
            .done => "complete",
            .err => "failed",
            .canceled => "canceled",
            .running => "running",
        };
    }

    /// The word a completion notice uses for this state
    /// (`buildCompletionDetails`, `notify.js:525-535`: `completed`, `failed`,
    /// `stopped`). A timed-out child is `failed`, and its error says so.
    pub fn noticeWord(self: JobState) []const u8 {
        return switch (self) {
            .done => "completed",
            .err => "failed",
            .canceled => "stopped",
            .running => "running",
        };
    }
};

/// The usage one job reported, in the shape the package's cost report reads a
/// child result (`usageFromValue`, `subagent-cost.js:27-44`): the counters, the
/// cost and the turns. §6 R-06.
pub const JobUsage = struct {
    input: u64 = 0,
    output: u64 = 0,
    cache_read: u64 = 0,
    cache_write: u64 = 0,
    cost_micro_usd: u64 = 0,
    turns: u64 = 0,

    /// `usageHasValue` (`subagent-cost.js:25-27`).
    pub fn hasValue(self: JobUsage) bool {
        return self.input != 0 or self.output != 0 or self.cache_read != 0 or
            self.cache_write != 0 or self.cost_micro_usd != 0 or self.turns != 0;
    }
};

/// One child agent: its task, what it said and how it ended.
pub const Job = struct {
    /// The id the tool hands out: `subagent-1`, `subagent-2`, ...
    id: []u8,
    /// The agent id the child runs under.
    agent_id: []u8,
    /// The model the child runs on, when the caller named one.
    model: ?[]u8 = null,
    /// The task the child works on.
    prompt: []u8,
    /// The resolved definition the child plays (see `SubagentArgs`).
    system_prompt: ?[]u8 = null,
    system_prompt_mode: ?[]u8 = null,
    thinking: ?[]u8 = null,
    tools: ?[]u8 = null,
    exclude_tools: ?[]u8 = null,
    /// The request id on the RPC channel.
    request_id: []u8,
    /// How long the run may take (ms).
    timeout_ms: i64 = default_run_timeout_ms,
    /// What the child's responses cost so far, guarded by `output_mu`.
    usage: rpc.Usage = .{},
    /// How many usage frames the child reported: one per assistant message,
    /// which is the `turns` a Pi child result carries for the cost report
    /// (`usageFromValue(msg.usage, 1)`, `subagent-cost.js:52-55`). Guarded by
    /// `output_mu`, like `usage`.
    usage_frames: u64 = 0,
    /// The file the child's output is written to and read back from (P20,
    /// the package's `output`). Null when the caller named none.
    output_path: ?[]u8 = null,
    /// The package's `outputMode` for this job.
    output_mode: OutputMode = .inline_answer,
    /// How the output file looked before the child ran
    /// (`captureSingleOutputSnapshot`, `single-output.js:290-304`).
    output_snapshot: OutputSnapshot = .{},
    /// The file the answer was saved to, when it was (`resolveSingleOutput`,
    /// `single-output.js:341-372`).
    saved_output_path: ?[]u8 = null,
    /// The package's reference line for the saved file
    /// (`formatSavedOutputReference`, `single-output.js:228-242`).
    output_reference: ?[]u8 = null,
    /// Why the answer could not be saved, in the package's words
    /// (`finalizeSingleOutput`, `single-output.js:397-419`).
    output_error: ?[]u8 = null,
    /// Whether the job runs in the background (a `bg_wait` target).
    background: bool = false,
    /// §6 R-07: this child's own watchdog, when the run has one. Created by
    /// the two launch points, freed with the job.
    child_watchdog: ?*anyopaque = null,
    /// P20-A (`/subagents-detach`): set once the user took the run out of the
    /// foreground. A detached run is a background run from then on.
    detached: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// P20-A: the cancel source of the foreground tool call, until the run is
    /// detached. The worker reads it under `fg_mu`, and a detach clears it
    /// under the same lock, so a worker never reads a source whose tool call
    /// has returned.
    fg_cancel: ?*tools.CancelSrc = null,
    fg_mu: std.Io.Mutex = .init,
    /// The job's state. The worker thread publishes the terminal state with a
    /// release store; a reader acquires it before it reads the result.
    state: std.atomic.Value(u8) = std.atomic.Value(u8).init(@backingInt(JobState.running)),
    /// Set once the job's completion notice went to the run's `NoticeSink`:
    /// a job notifies its parent once.
    notified: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// The child's final answer. Written before the state becomes terminal.
    result: ?[]u8 = null,
    /// Why the job failed, when it failed.
    err_msg: ?[]u8 = null,
    /// Everything the child wrote, in order.
    output: std.ArrayListUnmanaged(u8) = .empty,
    /// The lock of `output`: the worker writes it, a reader copies it.
    output_mu: std.Io.Mutex = .init,
    /// Limits sent to the child in its RPC run (`toolBudget`,
    /// `checkpointBeforeDeadlineMs`).
    tool_budget: ?budget.ToolBudget = null,
    /// The job's own copy of `tool_budget.block.names`.
    owned_block: ?[]const []const u8 = null,
    checkpoint_ms: ?i64 = null,
    started_ms: i64 = 0,
    ended_ms: ?i64 = null,
    /// Set when the job is asked to stop; the worker sees it between reads.
    stop_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// The messages waiting for the child.
    steer_mu: std.Io.Mutex = .init,
    steer_queue: std.ArrayListUnmanaged([]u8) = .empty,
    /// The worker thread of a background job. Null for a foreground job: it
    /// ran in the calling thread.
    thread: ?std.Thread = null,

    pub fn getState(self: *const Job) JobState {
        return @fromBackingInt(@intCast(self.state.load(.acquire)));
    }

    /// True for a job a `bg_wait` may wait for: one that started in the
    /// background, or a foreground run that was detached.
    pub fn isBackground(self: *const Job) bool {
        return self.background or self.detached.load(.acquire);
    }

    /// True while the run is a foreground run that still works: the targets
    /// of `/subagents-detach` (`selectForegroundDetachControl`,
    /// `slash-commands.js:192-205`).
    pub fn isLiveForeground(self: *const Job) bool {
        return !self.isBackground() and !self.getState().terminal();
    }

    /// Records what the child wrote. The worker thread owns the writer.
    fn appendOutput(self: *Job, alloc: Allocator, text: []const u8) void {
        self.output_mu.lockUncancelable(iog.get());
        defer self.output_mu.unlock(iog.get());
        self.output.appendSlice(alloc, text) catch {};
    }

    /// Adds the usage the child reported (`usage` frames); live while it runs.
    pub fn addUsage(self: *Job, u: rpc.Usage) void {
        self.output_mu.lockUncancelable(iog.get());
        defer self.output_mu.unlock(iog.get());
        self.usage.add(u);
        self.usage_frames +|= 1;
    }

    /// The usage the child reported so far.
    pub fn usageSnapshot(self: *Job) rpc.Usage {
        self.output_mu.lockUncancelable(iog.get());
        defer self.output_mu.unlock(iog.get());
        return self.usage;
    }

    /// What a child of this run reported, in the shape `pi-subagents` 0.73.1's
    /// cost report reads a child result (`usageFromValue`,
    /// `subagent-cost.js:27-44`): the counters, the cost and the turns. §6 R-06:
    /// `/subagent-cost` reads pz's own children from here, because a pz child
    /// runs with `--no-session` and so leaves no session entry to collect.
    pub fn usageReport(self: *Job) JobUsage {
        self.output_mu.lockUncancelable(iog.get());
        defer self.output_mu.unlock(iog.get());
        return .{
            .input = self.usage.input,
            .output = self.usage.output,
            .cache_read = self.usage.cache_read,
            .cache_write = self.usage.cache_write,
            .cost_micro_usd = self.usage.cost_micro_usd,
            .turns = self.usage_frames,
        };
    }

    /// A copy of everything the child wrote so far.
    pub fn outputCopy(self: *Job, alloc: Allocator) ![]u8 {
        self.output_mu.lock(iog.get()) catch return error.LockFailed;
        defer self.output_mu.unlock(iog.get());
        return alloc.dupe(u8, self.output.items);
    }

    fn deinit(self: *Job, alloc: Allocator) void {
        alloc.free(self.id);
        alloc.free(self.agent_id);
        if (self.model) |model| alloc.free(model);
        alloc.free(self.prompt);
        if (self.system_prompt) |text| alloc.free(text);
        if (self.system_prompt_mode) |text| alloc.free(text);
        if (self.thinking) |text| alloc.free(text);
        if (self.tools) |text| alloc.free(text);
        if (self.exclude_tools) |text| alloc.free(text);
        alloc.free(self.request_id);
        if (self.output_path) |path| alloc.free(path);
        if (self.saved_output_path) |path| alloc.free(path);
        if (self.output_reference) |message| alloc.free(message);
        if (self.output_error) |message| alloc.free(message);
        if (self.result) |result| alloc.free(result);
        if (self.err_msg) |message| alloc.free(message);
        if (self.owned_block) |own| {
            for (own) |n| if (n.len != 0) alloc.free(n);
            alloc.free(own);
        }
        self.output.deinit(alloc);
        for (self.steer_queue.items) |text| alloc.free(text);
        self.steer_queue.deinit(alloc);
    }

    fn finishErr(self: *Job, alloc: Allocator, err: anyerror) void {
        self.err_msg = std.fmt.allocPrint(alloc, "{s}", .{@errorName(err)}) catch null;
        self.publish(.err);
    }

    /// Publishes the terminal state. Everything the job holds is written
    /// before this, so a reader that sees the state sees the result.
    fn publish(self: *Job, state: JobState) void {
        self.ended_ms = iog.unixMilli();
        self.state.store(@backingInt(state), .release);
    }
};

/// The verdict of the package's watchdog launch rules on one launch
/// (`rules.js:52-64`): `block` refuses it with the package's line, a warning
/// lets it start and says why.
pub const RuleVerdict = struct {
    /// True for `rules?.action === "block"` (`rules.js:60`).
    blocked: bool,
    /// The package's text: `Launch blocked by subagents.watchdog.rules: …` for
    /// a block, the warning with its evidence and recommended action
    /// (`ruleViolationWarning`, `warning-format.js`) for a warn. Owned by the
    /// run's allocator.
    text: []u8,
};

/// The launch rules a run checks (§6 R-15). The package applies them to every
/// launch (`rules.js:55-64`), so they sit in `Run`, which both the `subagent`
/// tool and `/run` build their children through, rather than in one caller.
pub const LaunchRules = struct {
    context: ?*anyopaque = null,
    /// `evaluateLaunchRule` over the run's settings: null lets the launch go on.
    /// The text of a verdict is allocated with the allocator it is given.
    check_fn: *const fn (context: ?*anyopaque, alloc: Allocator, agent: []const u8, model: ?[]const u8) anyerror!?RuleVerdict,
    /// Frees `context` when the run ends.
    deinit_fn: ?*const fn (alloc: Allocator, context: ?*anyopaque) void = null,
};

/// The per-child watchdog a run carries (§6 R-07). `pi-subagents` 0.73.1
/// registers one child runtime per launched child (`register-child.js:74-123`)
/// and folds its `subagent.watchdog.status` events into the child's stream
/// (`child-status.js`). `src/app/` owns that runtime
/// (`subagent_watchdog.zig` `ChildWatchdog`), so this file names no `app` type:
/// the run carries the seam, the way `LaunchRules` carries the launch rules.
pub const ChildWatchdog = struct {
    context: ?*anyopaque = null,
    /// Builds the child's runtime before the child starts
    /// (`register-child.js:74-82`, `session_start`). Null means the settings
    /// give this child no watchdog (`resolveChildWatchdogConfig`,
    /// `child-status.js:6-30`).
    start_fn: *const fn (context: ?*anyopaque, alloc: Allocator, job: *Job) anyerror!?*anyopaque,
    /// The child's boundary: the parent hands over what the child wrote and the
    /// runtime reviews it (`register-child.js:104-114`, `agent_end`).
    boundary_fn: *const fn (context: ?*anyopaque, handle: *anyopaque, feed: []const u8) void,
    /// `session_shutdown` (`register-child.js:119-123`): the child is gone, so
    /// its runtime takes no further findings.
    stop_fn: *const fn (context: ?*anyopaque, handle: *anyopaque) void,
    /// Frees one child's runtime with the job that owned it.
    destroy_fn: *const fn (context: ?*anyopaque, alloc: Allocator, handle: *anyopaque) void,
    /// Frees the seam itself when the run ends.
    deinit_fn: ?*const fn (context: ?*anyopaque) void = null,
};

/// The outcome of a wait.
pub const WaitResult = struct {
    job: *Job,
    state: JobState,
    /// True when the job was still running when the time was up.
    timed_out: bool,
    /// True when the wait's cancel source fired (Esc on the tool call) before
    /// the job ended. The job keeps running.
    canceled: bool = false,
};

/// The outcome of a foreground run.
pub const ForegroundResult = struct {
    /// The child's final answer, owned by the run's allocator.
    text: []u8,
    /// Everything the child wrote, owned by the run's allocator.
    output: []u8,
    state: JobState,
    /// Why the run failed, when it failed.
    err_msg: ?[]u8 = null,
    /// The file the answer was saved to, owned by the run's allocator.
    saved_output_path: ?[]u8 = null,
    /// The package's reference line for the saved file, owned by the run's
    /// allocator.
    output_reference: ?[]u8 = null,
    /// Why the answer could not be saved, owned by the run's allocator.
    output_error: ?[]u8 = null,
    /// The output mode the run was asked for.
    output_mode: OutputMode = .inline_answer,
    /// P20-A: the run was detached (`/subagents-detach`) before the child
    /// answered. The child keeps working as a background job: `text` and
    /// `output` are empty, `job_id` names the job to wait for.
    detached: bool = false,
    /// The id of the job, borrowed from the run.
    job_id: []const u8 = "",
};

/// The pi profile a run's children run with.
pub const ChildProfile = union(enum) {
    /// The child selects as a plain `pz` does (`PI_CODING_AGENT_DIR` or
    /// `~/.pi/agent`). Only runs with no parent run, such as tests, use it.
    default,
    /// The parent run is native, so the child is too.
    native,
    /// The parent's profile directory (absolute; borrowed from the parent run).
    dir: []const u8,
};

/// Where the agent definitions of a run are: the run's working directory
/// (`.pi/agents`, `.agents`) and the profile's agent directory (`agents`).
pub const AgentDirs = struct {
    cwd: []const u8,
    agent_dir: ?[]const u8 = null,
};

/// Puts the resolved definition into the call's arguments: the body and its
/// mode, the model the call did not name, and the thinking level when the call
/// named no model (the call's `model` suffix wins over the agent's default).
/// The slices are the definition's, so they live as long as the discovery.
///
/// `tools` and `excludeTools` become the child's `--tools` and
/// `--exclude-tools`, so a read-only agent gets only the tools it names.
///
/// Not applied, because the child cannot: `skills` and the three `inherit*`
/// fields. See `subagent_agents.zig`.
pub fn applyDefinition(args: *SubagentArgs, agent: agent_defs.Agent) void {
    const named_model = args.model != null;
    if (!named_model and agent.hasModel()) args.model = agent.model;
    if (agent.body.len != 0) {
        args.system_prompt = agent.body;
        args.system_prompt_mode = agent.promptMode();
    }
    if (agent.tools) |list| if (std.mem.trim(u8, list, " \t").len != 0) {
        args.tools = list;
    };
    if (agent.exclude_tools) |list| if (std.mem.trim(u8, list, " \t").len != 0) {
        args.exclude_tools = list;
    };
    if (!named_model) {
        if (agent.thinking_off) {
            args.thinking = "off";
        } else if (agent.thinking) |level| {
            args.thinking = level;
        }
    }
}

/// Why a definition's `tools` list cannot be a child's `--tools`, or null
/// when it can. A list holds plain names and `*` patterns, or only
/// `+name`/`-name` entries, which take exact names (`getToolListError` of
/// Pi v1.4.0 `core/settings-manager.js:45-55`).
fn toolListProblem(list: []const u8) ?[]const u8 {
    var total: usize = 0;
    var modifiers: usize = 0;
    var it = std.mem.splitScalar(u8, list, ',');
    while (it.next()) |part| {
        const name = std.mem.trim(u8, part, " \t\r\n");
        if (name.len == 0) continue;
        total += 1;
        if (name[0] != '+' and name[0] != '-') continue;
        modifiers += 1;
        if (std.mem.indexOfScalar(u8, name, '*') != null) return "+name and -name entries take exact tool names, not patterns";
    }
    if (modifiers != 0 and modifiers < total) return "tool names cannot be mixed with +name or -name entries";
    return null;
}

/// The list with its entries trimmed and the empty ones dropped, joined by
/// commas; null when no entry is left.
fn cleanToolList(scratch: Allocator, list: []const u8) Allocator.Error!?[]const u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    var it = std.mem.splitScalar(u8, list, ',');
    while (it.next()) |part| {
        const name = std.mem.trim(u8, part, " \t\r\n");
        if (name.len == 0) continue;
        if (out.items.len != 0) try out.append(scratch, ',');
        try out.appendSlice(scratch, name);
    }
    if (out.items.len == 0) return null;
    return try out.toOwnedSlice(scratch);
}

/// Resolves `args.agent` and applies the definition. Returns the refusal text
/// (owned by `scratch`) when the name does not resolve, and null when it does.
/// Nothing has started when this returns: no job, no child.
pub fn resolveArgs(scratch: Allocator, dirs: AgentDirs, args: *SubagentArgs) Allocator.Error!?[]u8 {
    const found = try agent_defs.discover(scratch, dirs.cwd, dirs.agent_dir);
    switch (try agent_defs.resolve(scratch, found, args.agent)) {
        .found => |agent| {
            // A list the child's parser refuses is refused here, by name: in a
            // pi-profile child the parser's error ends the process, and the
            // parent would see only a closed channel.
            if (agent.tools) |list| if (toolListProblem(list)) |why| {
                return try std.fmt.allocPrint(scratch, "Agent '{s}' ({s}) has a tools list pz cannot use: {s}.", .{ agent.name, agent.file_path, why });
            };
            applyDefinition(args, agent);
            // Pi drops the empty entries of a list (`cli/args.js:117-120`); a
            // native child would refuse them.
            if (args.tools) |list| args.tools = try cleanToolList(scratch, list);
            if (args.exclude_tools) |list| args.exclude_tools = try cleanToolList(scratch, list);
            return null;
        },
        .missing => {
            const text = try agent_defs.unknownText(scratch, dirs.cwd, args.agent, found);
            return try std.fmt.allocPrint(scratch, "{s}\nCall subagent with {{\"action\":\"list\"}} to see the agents with their descriptions.", .{text});
        },
        .disabled => |agent| return try std.fmt.allocPrint(scratch, "Agent '{s}' is disabled ({s}); it cannot be launched.", .{ agent.name, agent.file_path }),
        .ambiguous => |list| {
            var out: std.ArrayListUnmanaged(u8) = .empty;
            try out.print(scratch, "Agent '{s}' is defined more than once in the same scope; remove one:", .{args.agent});
            for (list) |agent| try out.print(scratch, "\n- {s}: {s}", .{ agent.source.label(), agent.file_path });
            return try out.toOwnedSlice(scratch);
        },
        .invalid => |why| return why,
    }
}

/// The jobs of one run: the subagent tools of row P20.
pub const Run = struct {
    alloc: Allocator,
    spawner: Spawner,
    policy_hash: []const u8,
    /// Whether the run's policy allows a child agent. Null allows every one.
    gate: ?Gate = null,
    /// The root's usage-budget refusal of a new launch. Null never refuses.
    launch_gate: ?LaunchGate = null,
    /// §6 R-15: the package's watchdog launch rules (`rules.js`), checked in
    /// `newJob` — the path `runForeground` and `spawnBackground` share — so the
    /// `subagent` tool obeys them as `/run` does. Null applies no rules.
    rules: ?LaunchRules = null,
    /// The rules' verdict on the last launch attempt, kept until
    /// `takeRuleVerdict` reads it: that is how a block's text and a warning
    /// reach the answer. Owned by the run's allocator.
    pending_rule: ?RuleVerdict = null,
    /// §6 R-07: the package's per-child watchdog (`register-child.js`), built
    /// for every launched child. Null leaves children unwatched.
    child_watchdog: ?ChildWatchdog = null,
    /// Where the run's agent definitions are. The `subagent` tool resolves a
    /// name against them before it starts anything; null refuses every name.
    agent_dirs: ?AgentDirs = null,
    /// The profile the children run with: the parent's, so a child reads the
    /// `models.json`, auth and tool names its agent was resolved against. The
    /// child is a process of its own and does not see the parent's
    /// `--pi-profile`.
    child_profile: ChildProfile = .default,
    /// What the root's own provider calls have used so far; the `usageBudget`
    /// of a call is checked against this plus the children's usage. Null
    /// counts the children alone.
    usage_reader: ?UsageReader = null,
    /// The jobs of this run, in the order they started.
    mu: std.Io.Mutex = .init,
    jobs: std.ArrayListUnmanaged(*Job) = .empty,
    next_id: u64 = 1,
    /// How many children this run started: the package's spawn ledger
    /// (`state.subagentSpawns.count`, `spawn-budget.js:7-24`).
    spawn_count: u64 = 0,
    /// The most children the run may start
    /// (`maxSubagentSpawnsPerSession`, `spawn-budget.js:60-66`). Null is no
    /// limit.
    max_spawns: ?u64 = null,
    /// The most background children that may run at once
    /// (`maxActiveAsyncRunsPerSession`, `active-async-capacity.js`). Null is no
    /// limit.
    max_active_async: ?u64 = null,
    /// Where a background job's completion notice goes. Null posts none: the
    /// answer waits for `bg_wait` or `{action:"status"}`. Guarded by `mu`
    /// (`setNoticeSink`), since the worker threads read it.
    notice: ?NoticeSink = null,

    pub fn init(alloc: Allocator, spawner: Spawner, policy_hash: []const u8) Run {
        return .{
            .alloc = alloc,
            .spawner = spawner,
            .policy_hash = policy_hash,
        };
    }

    /// Stops every running job, joins the worker threads and frees the jobs.
    /// Every child of the run is dead when this returns. The run stops
    /// posting notices first: the jobs it stops here end with the run, and
    /// their parent is going away.
    pub fn deinit(self: *Run) void {
        self.setNoticeSink(null);
        for (self.jobs.items) |job| job.stop_requested.store(true, .release);
        for (self.jobs.items) |job| {
            if (job.thread) |thread| {
                thread.join();
                job.thread = null;
            }
        }
        for (self.jobs.items) |job| {
            if (self.child_watchdog) |seam| {
                if (job.child_watchdog) |handle| {
                    seam.stop_fn(seam.context, handle);
                    seam.destroy_fn(seam.context, self.alloc, handle);
                    job.child_watchdog = null;
                }
            }
            job.deinit(self.alloc);
            self.alloc.destroy(job);
        }
        self.jobs.deinit(self.alloc);
        if (self.child_watchdog) |seam| if (seam.deinit_fn) |release| release(seam.context);
        self.child_watchdog = null;
        if (self.pending_rule) |verdict| self.alloc.free(verdict.text);
        if (self.rules) |rules| if (rules.deinit_fn) |release| release(self.alloc, rules.context);
        self.* = undefined;
    }

    /// The rules' verdict on the run's last launch attempt, which the caller
    /// takes and frees (`takeRuleVerdict().?.text`): the block's text, or the
    /// warning a `warn` action carries (`rules.js:55-64`).
    pub fn takeRuleVerdict(self: *Run) ?RuleVerdict {
        self.mu.lockUncancelable(iog.get());
        defer self.mu.unlock(iog.get());
        const verdict = self.pending_rule;
        self.pending_rule = null;
        return verdict;
    }

    /// `applyWatchdogLaunchRules` (`rules.js:52-64`) before a child starts: a
    /// `block` refuses the launch, a `warn` lets it go on and leaves its text
    /// for the caller. The lookup frees any verdict nobody read, so a long run
    /// keeps none.
    fn checkRules(self: *Run, args: SubagentArgs) anyerror!void {
        const rules = self.rules orelse return;
        self.dropRuleVerdict();
        const verdict = (rules.check_fn(rules.context, self.alloc, args.agentId(), args.model) catch return) orelse return;
        self.mu.lock(iog.get()) catch {
            self.alloc.free(verdict.text);
            return error.LockFailed;
        };
        self.pending_rule = verdict;
        self.mu.unlock(iog.get());
        if (verdict.blocked) return error.LaunchRuleBlocked;
    }

    fn dropRuleVerdict(self: *Run) void {
        self.mu.lockUncancelable(iog.get());
        const previous = self.pending_rule;
        self.pending_rule = null;
        self.mu.unlock(iog.get());
        if (previous) |verdict| self.alloc.free(verdict.text);
    }

    /// The jobs of this run, oldest first. The slices are borrowed.
    pub fn jobList(self: *Run) []const *Job {
        return self.jobs.items;
    }

    /// Sets where completion notices go; null stops them. A job that ends
    /// after this reads the new sink.
    pub fn setNoticeSink(self: *Run, sink: ?NoticeSink) void {
        self.mu.lockUncancelable(iog.get());
        defer self.mu.unlock(iog.get());
        self.notice = sink;
    }

    /// Whether a background job's result reaches the parent's conversation on
    /// its own when the job ends.
    pub fn notifies(self: *Run) bool {
        return self.noticeSink() != null;
    }

    fn noticeSink(self: *Run) ?NoticeSink {
        self.mu.lockUncancelable(iog.get());
        defer self.mu.unlock(iog.get());
        return self.notice;
    }

    /// Ends a job. A background job (one that started in the background, or a
    /// foreground run the user detached) posts its completion notice first,
    /// once, and only then publishes `state`: whoever sees the job ended knows
    /// its notice is queued. `fg_mu` is held across both, so a concurrent
    /// detach either came first (the run is a background run and notifies) or
    /// finds the job ended and is refused.
    fn endJob(self: *Run, job: *Job, state: JobState) void {
        const sink = self.noticeSink();
        job.fg_mu.lockUncancelable(iog.get());
        defer job.fg_mu.unlock(iog.get());
        if (sink) |target| {
            if (job.isBackground() and !job.notified.swap(true, .acq_rel)) postNotice(self.alloc, target, job, state);
        }
        job.publish(state);
    }

    /// §6 R-07: builds the child's watchdog before the child starts
    /// (`register-child.js:74-82`). A null handle leaves the child unwatched,
    /// which is how the settings say a child has no watchdog
    /// (`resolveChildWatchdogConfig`, `child-status.js:6-30`).
    fn startChildWatchdog(self: *Run, job: *Job) void {
        const seam = self.child_watchdog orelse return;
        job.child_watchdog = seam.start_fn(seam.context, self.alloc, job) catch null;
    }

    /// §6 R-07: the child's boundary, before the job publishes its terminal
    /// state. The package's child reviews its own `agent_end` delta
    /// (`register-child.js:104-114`); pz's child reports what it wrote over the
    /// RPC, so that text is the feed.
    fn boundaryChildWatchdog(self: *Run, job: *Job) void {
        const seam = self.child_watchdog orelse return;
        const handle = job.child_watchdog orelse return;
        const feed = job.outputCopy(self.alloc) catch {
            seam.boundary_fn(seam.context, handle, "");
            return;
        };
        defer self.alloc.free(feed);
        seam.boundary_fn(seam.context, handle, feed);
    }

    /// A copy of the job list, taken under the run's lock: the jobs of a
    /// run grow while the tool calls run, so a reader on another thread (a
    /// slash command) takes this instead of `jobList`. The caller frees the
    /// slice with `alloc`; the jobs stay the run's.
    pub fn snapshotJobs(self: *Run, alloc: Allocator) Allocator.Error![]*Job {
        self.mu.lockUncancelable(iog.get());
        defer self.mu.unlock(iog.get());
        return alloc.dupe(*Job, self.jobs.items);
    }

    /// The job with this id, or null.
    pub fn findJob(self: *Run, job_id: []const u8) ?*Job {
        self.mu.lockUncancelable(iog.get());
        defer self.mu.unlock(iog.get());
        for (self.jobs.items) |job| {
            if (std.mem.eql(u8, job.id, job_id)) return job;
        }
        return null;
    }

    /// Runs the child in the calling thread and waits for its answer.
    ///
    /// `cancel` is the tool call's cancel source: when it is cancelled the
    /// child is stopped and killed before this returns.
    pub fn runForeground(self: *Run, args: SubagentArgs, cancel: ?*tools.CancelSrc) !ForegroundResult {
        const job = try self.newJob(args, false);
        // §6 R-07: the child's own watchdog, from the settings as they are at
        // its launch (`register-child.js:74-82`).
        self.startChildWatchdog(job);
        // P20-A: the child is driven by a worker thread, and this thread waits
        // for it, so that `/subagents-detach` can hand the run over to the
        // background while the tool call returns. The worker reads the tool
        // call's cancel source until the run is detached.
        job.fg_cancel = cancel;
        const ctx = try self.alloc.create(WorkerCtx);
        ctx.* = .{ .run = self, .job = job };
        const worker = std.Thread.spawn(.{}, workerMain, .{ctx}) catch |err| {
            self.alloc.destroy(ctx);
            job.finishErr(self.alloc, err);
            return err;
        };
        job.thread = worker;
        while (!job.detached.load(.acquire) and !job.getState().terminal()) iog.sleepNs(wait_poll_ns) catch {};
        if (job.detached.load(.acquire)) {
            // The worker keeps the child; the run joins it when it ends.
            return .{
                .text = try self.alloc.dupe(u8, ""),
                .output = try self.alloc.dupe(u8, ""),
                .state = .running,
                .detached = true,
                .job_id = job.id,
            };
        }
        worker.join();
        job.thread = null;
        const state = job.getState();
        const text = self.alloc.dupe(u8, job.result orelse "") catch return error.OutOfMemory;
        errdefer self.alloc.free(text);
        const output = job.outputCopy(self.alloc) catch return error.OutOfMemory;
        errdefer self.alloc.free(output);
        var err_msg: ?[]u8 = null;
        if (job.err_msg) |message| {
            err_msg = self.alloc.dupe(u8, message) catch return error.OutOfMemory;
        }
        var saved_path: ?[]u8 = null;
        if (job.saved_output_path) |path| saved_path = self.alloc.dupe(u8, path) catch return error.OutOfMemory;
        errdefer if (saved_path) |path| self.alloc.free(path);
        var reference: ?[]u8 = null;
        if (job.output_reference) |message| reference = self.alloc.dupe(u8, message) catch return error.OutOfMemory;
        errdefer if (reference) |message| self.alloc.free(message);
        var save_error: ?[]u8 = null;
        if (job.output_error) |message| save_error = self.alloc.dupe(u8, message) catch return error.OutOfMemory;
        return .{
            .text = text,
            .output = output,
            .state = state,
            .err_msg = err_msg,
            .saved_output_path = saved_path,
            .output_reference = reference,
            .output_error = save_error,
            .output_mode = job.output_mode,
        };
    }

    /// Starts the child in the background and returns the job id. The id is
    /// borrowed from the job; the caller copies it when it needs to keep it.
    pub fn spawnBackground(self: *Run, args: SubagentArgs) ![]const u8 {
        const job = try self.newJob(args, true);
        // §6 R-07: a background child gets the same watchdog as a foreground
        // one.
        self.startChildWatchdog(job);
        const ctx = try self.alloc.create(WorkerCtx);
        ctx.* = .{ .run = self, .job = job };
        job.thread = std.Thread.spawn(.{}, workerMain, .{ctx}) catch |err| {
            // The job never ran: it ends failed, so no wait and no `settle`
            // takes it for a job that is still working. The caller answers
            // the launch failure, so it posts no notice.
            self.alloc.destroy(ctx);
            job.finishErr(self.alloc, err);
            return err;
        };
        return job.id;
    }

    /// Waits for a background job, up to `timeout_ms`. A `cancel` that fires
    /// (Esc on the `bg_wait` call) ends the wait at once with `canceled`; the
    /// job keeps running.
    pub fn wait(self: *Run, job_id: []const u8, timeout_ms: i64, cancel: ?*tools.CancelSrc) !WaitResult {
        const job = self.findJob(job_id) orelse return error.UnknownJob;
        if (!job.isBackground()) return error.NotBackground;
        const deadline = iog.unixMilli() + timeout_ms;
        while (true) {
            const state = job.getState();
            if (state.terminal()) return .{ .job = job, .state = state, .timed_out = false };
            if (canceledBy(cancel)) return .{ .job = job, .state = state, .timed_out = false, .canceled = true };
            if (iog.unixMilli() >= deadline) return .{ .job = job, .state = state, .timed_out = true };
            try iog.sleepNs(wait_poll_ns);
        }
    }

    /// Waits for every background job of the run, up to `timeout_ms`, or
    /// until `cancel` fires.
    ///
    /// The outcome is the list of the jobs that were waited for (owned by
    /// `alloc`: `WaitAllResult.deinit`), how many finished, and whether the
    /// time ran out or the wait was cancelled.
    pub fn waitAll(self: *Run, alloc: Allocator, timeout_ms: i64, cancel: ?*tools.CancelSrc) !WaitAllResult {
        const started = iog.unixMilli();
        const deadline = started + timeout_ms;
        // The job list grows while tool calls run: take it under the lock.
        const all = try self.snapshotJobs(alloc);
        var kept: usize = 0;
        for (all) |job| {
            if (!job.isBackground()) continue;
            all[kept] = job;
            kept += 1;
        }
        const waited = alloc.realloc(all, kept) catch |err| {
            alloc.free(all);
            return err;
        };
        errdefer alloc.free(waited);
        var canceled = false;
        while (true) {
            var running = false;
            for (waited) |job| {
                if (!job.getState().terminal()) running = true;
            }
            if (!running) break;
            if (canceledBy(cancel)) {
                canceled = true;
                break;
            }
            if (iog.unixMilli() >= deadline) break;
            try iog.sleepNs(wait_poll_ns);
        }
        var finished: usize = 0;
        for (waited) |job| {
            if (job.getState().terminal()) finished += 1;
        }
        return .{
            .jobs = waited,
            .finished = finished,
            .elapsed_ms = iog.unixMilli() - started,
            .timed_out = !canceled and finished < waited.len,
            .canceled = canceled,
        };
    }

    /// A print or JSON run's drain before its loop ends (the package's
    /// `drainOutstandingWork` at `agent_end`, `auto-drain.js`): waits until
    /// no background job of the run is running, so every one has queued its
    /// notice, or until `cancel` fires. Jobs started during the wait are
    /// waited for too.
    ///
    /// The wait is bounded by the jobs' own deadlines: a child's run ends at
    /// its start plus its `timeoutMs` (the RPC deadline), and
    /// `settle_grace_ms` covers stopping and reaping it. A job past that is
    /// left to `deinit`, which stops it.
    pub fn settle(self: *Run, cancel: ?*tools.CancelSrc) !Settled {
        while (true) {
            const deadline = self.runningDeadline() orelse return .settled;
            if (canceledBy(cancel)) return .canceled;
            if (iog.unixMilli() >= deadline) return .timed_out;
            try iog.sleepNs(wait_poll_ns);
        }
    }

    /// The latest deadline of the background jobs still running, or null when
    /// none is.
    fn runningDeadline(self: *Run) ?i64 {
        self.mu.lockUncancelable(iog.get());
        defer self.mu.unlock(iog.get());
        var latest: ?i64 = null;
        for (self.jobs.items) |job| {
            if (!job.isBackground() or job.getState().terminal()) continue;
            const ends = job.started_ms +| job.timeout_ms +| settle_grace_ms;
            latest = if (latest) |known| @max(known, ends) else ends;
        }
        return latest;
    }

    /// Hands a message to a running job's child. The child takes the message
    /// into account and keeps working.
    pub fn steer(self: *Run, job_id: []const u8, text: []const u8) !void {
        if (text.len == 0) return error.InvalidArgs;
        const job = self.findJob(job_id) orelse return error.UnknownJob;
        if (job.getState() != .running) return error.NotRunning;
        const copy = try self.alloc.dupe(u8, text);
        errdefer self.alloc.free(copy);
        job.steer_mu.lock(iog.get()) catch return error.LockFailed;
        defer job.steer_mu.unlock(iog.get());
        try job.steer_queue.append(self.alloc, copy);
    }

    /// P20-A, `/subagents-detach`: takes a running foreground run out of the
    /// foreground without terminating its child. The tool call that waits
    /// for it returns the detach receipt, and the job is a background job
    /// (a `bg_wait` target) from then on. Returns false when the run cannot
    /// be detached: it is unknown, it already ended or was detached, it
    /// started in the background, or its tool call was cancelled
    /// (`detachForeground`, `execution.js:491-535`).
    pub fn detach(self: *Run, job_id: []const u8) bool {
        const job = self.findJob(job_id) orelse return false;
        job.fg_mu.lockUncancelable(iog.get());
        defer job.fg_mu.unlock(iog.get());
        if (!job.isLiveForeground()) return false;
        if (job.fg_cancel) |source| {
            if (source.isCanceled()) return false;
        }
        job.fg_cancel = null;
        job.detached.store(true, .release);
        return true;
    }

    /// Asks a running job's child to stop. The worker ends the run and the
    /// child is killed.
    pub fn stop(self: *Run, job_id: []const u8) !void {
        const job = self.findJob(job_id) orelse return error.UnknownJob;
        job.stop_requested.store(true, .release);
    }

    /// How many children this run started (`getSpawnBudgetSnapshot`'s `used`,
    /// `spawn-budget.js:25-40`).
    pub fn spawnCount(self: *Run) u64 {
        self.mu.lockUncancelable(iog.get());
        defer self.mu.unlock(iog.get());
        return self.spawn_count;
    }

    /// The background children running now: the slots the package's
    /// `getActiveAsyncCapacitySnapshot` counts as `used`.
    pub fn activeAsync(self: *Run) u64 {
        self.mu.lockUncancelable(iog.get());
        defer self.mu.unlock(iog.get());
        return self.activeAsyncLocked();
    }

    fn activeAsyncLocked(self: *Run) u64 {
        var used: u64 = 0;
        for (self.jobs.items) |job| {
            if (job.background and !job.getState().terminal()) used += 1;
        }
        return used;
    }

    /// The refusal text for `ub` against the parent's reported usage and
    /// every child's so far (completed and live); null lets a launch go on.
    /// Needs `mu` held.
    fn usageBlockLocked(self: *Run, alloc: Allocator, ub: budget.UsageBudget) !?[]u8 {
        var total: rpc.Usage = .{};
        if (self.usage_reader) |reader| total.add(try reader.read());
        for (self.jobs.items) |job| total.add(job.usageSnapshot());
        return budget.launchBlock(alloc, ub, .{
            .input_tokens = total.input,
            .output_tokens = total.output,
            .cost_usd = @as(f64, @floatFromInt(total.cost_micro_usd)) / 1_000_000.0,
        });
    }

    /// The usage-budget refusal text of a call, for the tool's answer.
    pub fn usageBlock(self: *Run, alloc: Allocator, ub: budget.UsageBudget) !?[]u8 {
        self.mu.lock(iog.get()) catch return error.LockFailed;
        defer self.mu.unlock(iog.get());
        return self.usageBlockLocked(alloc, ub);
    }

    fn newJob(self: *Run, args: SubagentArgs, background: bool) !*Job {
        // §6 R-15: the package checks its launch rules before the child starts
        // (`rules.js:55-64`), so the block leaves no job behind.
        try self.checkRules(args);
        if (self.gate) |gate| {
            if (!gate.allows(args.agentId())) return error.PolicyDenied;
        }
        if (self.launch_gate) |lg| {
            if (lg.message(self.alloc) catch return error.OutOfMemory) |text| {
                self.alloc.free(text);
                return error.UsageBudgetExhausted;
            }
        }
        // The id and the job list are the run's: one lock for both, so two
        // jobs never share an id.
        self.mu.lock(iog.get()) catch return error.LockFailed;
        defer self.mu.unlock(iog.get());
        // The call's own `usageBudget` gates this NEW launch against the
        // root's reported usage plus every child's; running jobs are kept.
        if (args.usage_budget) |ub| {
            if (try self.usageBlockLocked(self.alloc, ub)) |text| {
                self.alloc.free(text);
                return error.UsageBudgetExhausted;
            }
        }
        // The session's spawn budget (`preflightSpawnBudget`,
        // `spawn-budget.js:60-70`) and its active async capacity
        // (`ActiveAsyncCapacityError`, `active-async-capacity.js:20-25`).
        if (self.max_spawns) |max| {
            if (self.spawn_count >= max) return error.SpawnLimit;
        }
        if (background) {
            if (self.max_active_async) |max| {
                if (self.activeAsyncLocked() >= max) return error.AsyncCapacity;
            }
        }
        const job = try self.alloc.create(Job);
        errdefer self.alloc.destroy(job);
        job.* = .{
            .id = "",
            .agent_id = "",
            .prompt = "",
            .request_id = "",
            .timeout_ms = args.timeout_ms,
            .tool_budget = args.tool_budget,
            .checkpoint_ms = args.checkpoint_ms,
            .background = background,
            .started_ms = iog.unixMilli(),
        };
        // From here the job owns its slices: a failure frees them.
        errdefer job.deinit(self.alloc);
        job.id = try std.fmt.allocPrint(self.alloc, "subagent-{d}", .{self.next_id});
        self.next_id += 1;
        // `block.names` lives in the call's scratch arena, which ends with the
        // call: the job keeps its own copy (freed in `Job.deinit`).
        if (args.tool_budget) |tb| switch (tb.block) {
            .names => |names| {
                const own = try self.alloc.alloc([]const u8, names.len);
                job.owned_block = own;
                for (own) |*slot| slot.* = "";
                for (names, 0..) |n, i| own[i] = try self.alloc.dupe(u8, n);
                job.tool_budget.?.block = .{ .names = own };
            },
            .all => {},
        };
        job.agent_id = try self.alloc.dupe(u8, args.agentId());
        job.prompt = try self.alloc.dupe(u8, args.task);
        job.request_id = try self.alloc.dupe(u8, "subagent-0");
        if (args.model) |model| job.model = try self.alloc.dupe(u8, model);
        if (args.system_prompt) |text| job.system_prompt = try self.alloc.dupe(u8, text);
        if (args.system_prompt_mode) |text| job.system_prompt_mode = try self.alloc.dupe(u8, text);
        if (args.thinking) |text| job.thinking = try self.alloc.dupe(u8, text);
        if (args.tools) |text| job.tools = try self.alloc.dupe(u8, text);
        if (args.exclude_tools) |text| job.exclude_tools = try self.alloc.dupe(u8, text);
        if (args.output_path) |path| {
            job.output_path = try self.alloc.dupe(u8, path);
            job.output_mode = args.output_mode;
            job.output_snapshot = captureOutputSnapshot(path);
        }
        try self.jobs.append(self.alloc, job);
        self.spawn_count += 1;
        return job;
    }
};

/// The package's refusal of a launch past the session's spawn limit
/// (`preflightSpawnBudget`, `spawn-budget.js:62-67`).
pub fn spawnLimitText(alloc: Allocator, used: u64, limit: u64, requested: u64) ![]u8 {
    const remaining = if (limit > used) limit - used else 0;
    return std.fmt.allocPrint(alloc, "Subagent spawn limit reached for this session ({d}/{d} used, {d} requested). {d} remaining; the declared run cannot fit, so no children were started. Grant budget explicitly from the root interactive session or start a new session.", .{ used, limit, requested, remaining });
}

/// The package's refusal of a background launch past the session's active
/// async capacity (`ActiveAsyncCapacityError`, `active-async-capacity.js:20-25`).
pub fn asyncCapacityText(alloc: Allocator, used: u64, limit: u64) ![]u8 {
    return std.fmt.allocPrint(alloc, "Active async run capacity exhausted: {d}/{d} used.", .{ used, limit });
}

/// The outcome of a wait for every background job of a run.
pub const WaitAllResult = struct {
    /// The jobs that were waited for. The slice is owned by the allocator
    /// `waitAll` was given; the jobs are the run's.
    jobs: []*Job,
    /// How many of them finished.
    finished: usize,
    /// How long the wait took (ms).
    elapsed_ms: i64,
    /// True when the time was up before every job finished.
    timed_out: bool,
    /// True when the wait's cancel source fired before every job finished.
    canceled: bool = false,

    pub fn deinit(self: *WaitAllResult, alloc: Allocator) void {
        alloc.free(self.jobs);
        self.* = undefined;
    }
};

/// How `Run.settle` ended.
pub const Settled = enum {
    /// No background job is running: each one queued its notice.
    settled,
    /// The cancel source fired.
    canceled,
    /// The jobs' own deadlines passed with a job still running.
    timed_out,
};

/// How long past a job's own deadline `Run.settle` waits for its worker to
/// stop and reap the child (ms).
pub const settle_grace_ms: i64 = 30_000;

/// How often a wait checks whether the job is done (ns).
const wait_poll_ns: u64 = 5 * std.time.ns_per_ms;

fn canceledBy(cancel: ?*tools.CancelSrc) bool {
    const source = cancel orelse return false;
    return source.isCanceled();
}

// ---------------------------------------------------------------------------
// The output contract (`single-output.js`)
// ---------------------------------------------------------------------------

/// How the output file looked before the child ran
/// (`captureSingleOutputSnapshot`, `single-output.js:290-304`).
pub const OutputSnapshot = struct {
    exists: bool = false,
    size: u64 = 0,
    mtime_ns: i128 = 0,
};

/// `captureSingleOutputSnapshot` (`single-output.js:290-304`): the size and
/// modification time of the output file, or `exists = false` when there is no
/// file yet.
pub fn captureOutputSnapshot(path: []const u8) OutputSnapshot {
    const stat = std.Io.Dir.cwd().statFile(iog.get(), path, .{}) catch return .{};
    return .{ .exists = true, .size = stat.size, .mtime_ns = stat.mtime.nanoseconds };
}

/// `inspectSingleOutputChange` (`single-output.js:306-325`): whether the file
/// is new or changed since the snapshot.
fn outputChangedSince(snapshot: OutputSnapshot, path: []const u8) bool {
    const now = captureOutputSnapshot(path);
    if (!now.exists) return false;
    if (!snapshot.exists) return true;
    return now.size != snapshot.size or now.mtime_ns != snapshot.mtime_ns;
}

/// `countLines` (`single-output.js:205-212`): the newline sequences of the
/// text, plus one — unless the text ends with `\r\n`, which is one line.
fn countLines(text: []const u8) usize {
    var lines: usize = 0;
    var index: usize = 0;
    while (index < text.len) {
        if (text[index] == '\r') {
            lines += 1;
            index += if (index + 1 < text.len and text[index + 1] == '\n') 2 else 1;
            continue;
        }
        if (text[index] == '\n') {
            lines += 1;
            index += 1;
            continue;
        }
        index += 1;
    }
    if (std.mem.endsWith(u8, text, "\r\n")) return lines;
    return lines + 1;
}

/// `formatByteSize` (`single-output.js:214-226`): `512 B`, `1.5 KB`.
fn formatByteSize(a: Allocator, bytes: usize) ![]u8 {
    if (bytes < 1024) return std.fmt.allocPrint(a, "{d} B", .{bytes});
    const units = [_][]const u8{ "KB", "MB", "GB", "TB" };
    var value: f64 = @floatFromInt(bytes);
    value /= 1024;
    var unit: usize = 0;
    while (value >= 1024 and unit + 1 < units.len) : (unit += 1) value /= 1024;
    return std.fmt.allocPrint(a, "{d:.1} {s}", .{ value, units[unit] });
}

/// `formatSavedOutputReference` (`single-output.js:228-242`): the message a run
/// shows for a file it saved, in the package's words.
pub fn savedOutputReference(a: Allocator, path: []const u8, full_output: []const u8) ![]u8 {
    const bytes = try formatByteSize(a, full_output.len);
    defer a.free(bytes);
    const lines = countLines(full_output);
    return std.fmt.allocPrint(a, "Output saved to: {s} ({s}, {d} {s}). Read this file if needed.", .{
        path,
        bytes,
        lines,
        if (lines == 1) "line" else "lines",
    });
}

/// `finalizeSingleOutput` (`single-output.js:397-419`): what a run shows.
///
/// A saved file's reference follows the child's answer unless the answer
/// already carries it; a `file-only` run shows the reference alone; a failed
/// save names the file and the error under the answer.
pub fn finalizeOutput(
    a: Allocator,
    answer: []const u8,
    output_path: ?[]const u8,
    output_mode: OutputMode,
    saved_path: ?[]const u8,
    reference: ?[]const u8,
    save_error: ?[]const u8,
) ![]u8 {
    if (saved_path != null) {
        if (reference) |message| {
            if (output_mode == .file_only) return a.dupe(u8, message);
            if (std.mem.indexOf(u8, answer, message) != null) return a.dupe(u8, answer);
            return std.fmt.allocPrint(a, "{s}\n\n{s}", .{ answer, message });
        }
    }
    const path = output_path orelse return a.dupe(u8, answer);
    const reason = save_error orelse return a.dupe(u8, answer);
    return std.fmt.allocPrint(a, "{s}\n\nOutput file error: {s}\n{s}", .{ answer, path, reason });
}

/// `resolveSingleOutput` (`single-output.js:341-372`), for a finished child:
/// a file the child wrote is read back as the run's output, and otherwise the
/// child's answer is written to the path. Records the file and the reference
/// the display uses, or why the answer could not be saved.
fn applyOutput(alloc: Allocator, job: *Job, answer: []const u8) void {
    const path = job.output_path orelse return;
    var full: []const u8 = answer;
    var owned: ?[]u8 = null;
    defer if (owned) |bytes| alloc.free(bytes);
    if (outputChangedSince(job.output_snapshot, path)) {
        const bytes = iog.openFileAbsolute(path, .{ .mode = .read_only }) catch |err| {
            job.output_error = std.fmt.allocPrint(alloc, "Failed to read changed output file: {s}", .{@errorName(err)}) catch null;
            return;
        };
        defer iog.close(bytes);
        owned = iog.readFileAllocHandle(alloc, bytes, 64 * 1024 * 1024) catch |err| {
            job.output_error = std.fmt.allocPrint(alloc, "Failed to read changed output file: {s}", .{@errorName(err)}) catch null;
            return;
        };
        full = owned.?;
    } else {
        // The parent saves the answer itself: the directory first, the way the
        // package's `persistSingleOutput` does (`single-output.js:327-340`).
        if (std.fs.path.dirname(path)) |dir| {
            fs_secure.ensureDirPath(dir) catch |err| {
                job.output_error = std.fmt.allocPrint(alloc, "{s}", .{@errorName(err)}) catch null;
                return;
            };
        }
        const file = iog.createFileAbsolute(path, .{ .truncate = true }) catch |err| {
            job.output_error = std.fmt.allocPrint(alloc, "{s}", .{@errorName(err)}) catch null;
            return;
        };
        iog.fileWriteAll(file, full) catch |err| {
            iog.close(file);
            job.output_error = std.fmt.allocPrint(alloc, "{s}", .{@errorName(err)}) catch null;
            return;
        };
        iog.close(file);
    }
    job.saved_output_path = alloc.dupe(u8, path) catch return;
    job.output_reference = savedOutputReference(alloc, path, full) catch null;
}

/// What the controlled run asks while the child works.
const Control = struct {
    run: *Run,
    job: *Job,
    /// The message the run is sending to the child right now. It is owned
    /// until the next one replaces it.
    pending: ?[]u8 = null,
    control: rpc.RunControl = .{ .vt = &Bind.vt },

    const Bind = rpc.RunControl.Bind(Control, isCanceled, takeSteer);

    fn isCanceled(self: *Control) bool {
        if (self.job.stop_requested.load(.acquire)) return true;
        // The foreground tool call's cancel source, until the run is detached
        // (`Run.detach` clears it under the same lock).
        self.job.fg_mu.lockUncancelable(iog.get());
        defer self.job.fg_mu.unlock(iog.get());
        if (self.job.fg_cancel) |source| return source.isCanceled();
        return false;
    }

    fn takeSteer(self: *Control) ?[]const u8 {
        self.job.steer_mu.lockUncancelable(iog.get());
        defer self.job.steer_mu.unlock(iog.get());
        if (self.job.steer_queue.items.len == 0) return null;
        if (self.pending) |text| {
            self.run.alloc.free(text);
            self.pending = null;
        }
        const text = self.job.steer_queue.orderedRemove(0);
        self.pending = text;
        return text;
    }

    fn deinit(self: *Control) void {
        if (self.pending) |text| {
            self.run.alloc.free(text);
            self.pending = null;
        }
    }
};

/// The worker of a job: a background job, or the foreground run whose tool
/// call waits for it.
const WorkerCtx = struct {
    run: *Run,
    job: *Job,
};

fn workerMain(ctx: *WorkerCtx) void {
    defer ctx.run.alloc.destroy(ctx);
    var control = Control{ .run = ctx.run, .job = ctx.job };
    drive(ctx.run, ctx.job, &control);
}

/// What the child did, before it is copied out of the child's arena.
const Outcome = struct {
    state: JobState,
    /// The child's answer, borrowed from the child.
    text: []const u8 = "",
    /// The child's error code. Never empty on a failure: the job's error reads
    /// `<code>: <message>`.
    code: []const u8 = "child_failed",
    message: []const u8 = "",
};

/// The code of a failure the parent met on the child's channel.
fn failureCode(err: anyerror) []const u8 {
    return switch (err) {
        error.EndOfStream, error.BrokenPipe, error.WriteFailed => "child_exited",
        error.Timeout => "child_timeout",
        else => "child_rpc",
    };
}

/// What a channel failure means, in words. `ChildProc` does not keep the
/// child's exit status (`deinit` reaps it) and starts the child with stderr
/// ignored, so neither can be reported.
fn failureMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.EndOfStream, error.BrokenPipe, error.WriteFailed => "the child agent closed its channel before it sent a result (its exit status and stderr are not captured)",
        error.Timeout => "the child agent did not answer in time",
        else => @errorName(err),
    };
}

fn failedOutcome(err: anyerror) Outcome {
    return .{ .state = .err, .code = failureCode(err), .message = failureMessage(err) };
}

/// The RPC request of a job: the resolved definition travels with the name,
/// and the run's profile with it.
pub fn requestFor(profile: ChildProfile, job: *const Job) rpc.Request {
    return .{
        .id = job.request_id,
        .prompt = job.prompt,
        .profile = job.agent_id,
        .model = job.model,
        .system_prompt = job.system_prompt,
        .system_prompt_mode = job.system_prompt_mode,
        .thinking = job.thinking,
        .tools = job.tools,
        .exclude_tools = job.exclude_tools,
        .pi_profile = switch (profile) {
            .dir => |dir| dir,
            .default, .native => null,
        },
        .native = profile == .native,
        .tool_budget_hard = if (job.tool_budget) |b| b.hard else null,
        .tool_budget_soft = if (job.tool_budget) |b| b.soft else null,
        .tool_budget_block = if (job.tool_budget) |b| b.block else null,
        .deadline_ms = job.timeout_ms,
        .checkpoint_ms = job.checkpoint_ms,
    };
}

/// Runs the child to completion and records what it said in the job.
///
/// The child is killed when this returns: `ChildProc.deinit` closes the pipes,
/// kills the process group (on Windows the job object kills the tree) and
/// waits for it. That is the cleanup on cancel, on stop and on exit.
fn drive(run: *Run, job: *Job, control: *Control) void {
    defer control.deinit();
    var child = run.spawner.spawn(run.alloc, job.agent_id, run.policy_hash) catch |err| {
        job.err_msg = std.fmt.allocPrint(run.alloc, "{s}", .{@errorName(err)}) catch null;
        run.endJob(job, .err);
        return;
    };

    // The answer is copied out of the child's arena, the child is killed, and
    // only then does the job publish its terminal state: a waiter that sees
    // the state knows that the child is gone.
    var outcome: Outcome = .{ .state = .err, .code = "child_failed", .message = "the child agent failed" };
    defer {
        var text: ?[]u8 = null;
        var message: ?[]u8 = null;
        switch (outcome.state) {
            .done => text = run.alloc.dupe(u8, outcome.text) catch null,
            .canceled => {},
            else => message = std.fmt.allocPrint(run.alloc, "{s}: {s}", .{ outcome.code, outcome.message }) catch null,
        }
        child.deinit();
        // §6 R-07: the child is gone, so its own watchdog gets the boundary
        // (`register-child.js:104-114`) before the job publishes its state.
        run.boundaryChildWatchdog(job);
        if (text) |answer| {
            job.result = answer;
            // The package's output contract runs on a child that finished
            // (`execution.js:1471-1494`): the file the child wrote is read
            // back, or the answer is saved, and the display gets the
            // reference.
            applyOutput(run.alloc, job, answer);
            run.endJob(job, .done);
        } else if (message) |why| {
            job.err_msg = why;
            run.endJob(job, .err);
        } else {
            run.endJob(job, outcome.state);
        }
    }

    _ = child.connect() catch |err| {
        outcome = failedOutcome(err);
        return;
    };

    var sink = ProgressSink{ .job = job, .alloc = run.alloc };
    var ps = rpc.ProgressStream.init(&child.stub, job.agent_id, &sink.cb);

    const res = child.runReqControlled(
        requestFor(run.child_profile, job),
        job.timeout_ms,
        &ps,
        &control.control,
    ) catch |err| {
        outcome = failedOutcome(err);
        return;
    };

    if (res.err) |rpc_err| {
        outcome = .{ .state = .err, .code = rpc_err.code, .message = rpc_err.message };
        return;
    }
    const done = res.done orelse {
        outcome = .{ .state = .err, .code = "child_no_result", .message = "the child agent sent no terminal frame" };
        return;
    };
    switch (done.stop) {
        .done => outcome = .{ .state = .done, .text = if (res.out) |out| out.text else "" },
        .canceled => outcome = .{ .state = .canceled },
        .err => outcome = .{ .state = .err, .code = "child_error", .message = "the child agent stopped with an error" },
    }
}

/// Records what the child writes while it works.
const ProgressSink = struct {
    job: *Job,
    alloc: Allocator,
    cb: rpc.ProgressCb = .{ .vt = &Bind.vt },

    const Bind = rpc.ProgressCb.Bind(ProgressSink, push);

    fn push(self: *ProgressSink, ev: rpc.ProgressEvent) void {
        switch (ev) {
            .out => |out| self.job.appendOutput(self.alloc, out.text),
            .usage => |u| self.job.addUsage(u),
            else => {},
        }
    }
};

// ---------------------------------------------------------------------------
// The result texts
// ---------------------------------------------------------------------------

/// The text of a duration, the way the package's `formatDuration` writes it:
/// `250ms`, `1.2s`, `3m4s`.
pub fn formatDuration(alloc: Allocator, ms: i64) ![]u8 {
    if (ms < 1000) return std.fmt.allocPrint(alloc, "{d}ms", .{ms});
    if (ms < 60_000) return std.fmt.allocPrint(alloc, "{d:.1}s", .{@as(f64, @floatFromInt(ms)) / 1000.0});
    return std.fmt.allocPrint(alloc, "{d}m{d}s", .{ @divTrunc(ms, 60_000), @divTrunc(@rem(ms, 60_000), 1000) });
}

/// The text of a failed child, in the package's shape: the error, and what
/// the child wrote below it (`formatFailedSingleRunOutput`).
pub fn failedRunText(alloc: Allocator, message: []const u8, output: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, output, " \t\r\n");
    if (trimmed.len == 0) return alloc.dupe(u8, message);
    if (std.mem.eql(u8, trimmed, std.mem.trim(u8, message, " \t\r\n"))) return alloc.dupe(u8, message);
    return std.fmt.allocPrint(alloc, "{s}\n\nOutput:\n{s}", .{ message, trimmed });
}

/// The text of a successful child: the answer of the child, or the package's
/// `(no output)` when the child said nothing.
pub fn answerText(alloc: Allocator, text: []const u8) ![]u8 {
    if (text.len == 0) return alloc.dupe(u8, "(no output)");
    return alloc.dupe(u8, text);
}

/// The line the package ends a waking completion notice with
/// (`COMPLETION_ACTION`, `shared/parent-wake.js:2`; `sendCompletion`,
/// `notify.js:472-474`).
pub const completion_action = "Read the saved results above and resume the already-authorized parent task, or report completion. If approval is required, explicitly ask the user. Do not silently yield, rerun completed work, or infer new authorization.";

/// How many bytes of a job's result (or of what a failed child wrote) a
/// notice and a `bg_wait` answer carry. `{action:"status", id}` returns the
/// whole text.
pub const preview_max_bytes: usize = 16 * 1024;

/// The longest error line a notice carries (`ERROR_LINE_MAX_BYTES`,
/// `notify.js:21`).
const error_line_max_bytes: usize = 300;

/// What a notice, a `bg_wait` answer and a status answer say about a job
/// that ended. The slices are borrowed.
pub const JobView = struct {
    id: []const u8,
    agent: []const u8,
    state: JobState,
    /// A foreground run the user detached: the package's `Detached
    /// foreground task` (`notify.js:221`).
    detached: bool = false,
    /// The child's answer, when it finished.
    result: ?[]const u8 = null,
    /// Why the job failed.
    err_msg: ?[]const u8 = null,
    /// What the child wrote while it worked.
    output: []const u8 = "",
};

/// The view of a job that ends with `state`. `output` is what the child
/// wrote, read by the caller (the worker owns it; another thread copies it
/// under `output_mu`).
fn viewOf(job: *Job, state: JobState, output: []const u8) JobView {
    return .{
        .id = job.id,
        .agent = job.agent_id,
        .state = state,
        .detached = !job.background and job.detached.load(.acquire),
        .result = job.result,
        .err_msg = job.err_msg,
        .output = output,
    };
}

/// The completion notice of a job: the package's `formatSingleCompletion`
/// (`notify.js:217-245`) for one child — the headline, the result preview, or
/// the error line and what the child wrote — then the `Parent action:` line
/// of a notice that wakes the parent. The preview is bounded by
/// `preview_max_bytes`, and a cut preview says where the whole text is.
pub fn noticeText(alloc: Allocator, view: JobView) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.print(alloc, "{s} {s}: **{s}** ({s})\n\n", .{
        if (view.detached) "Detached foreground task" else "Background task",
        view.state.noticeWord(),
        view.agent,
        view.id,
    });
    try writeBody(alloc, &out, view, preview_max_bytes);
    try out.print(alloc, "\n\nParent action: {s}", .{completion_action});
    return out.toOwnedSlice(alloc);
}

/// Builds and posts a job's notice on its worker thread. A failure goes to
/// the sink's consumer (`NoticeSink.fail`); this thread has no caller.
fn postNotice(alloc: Allocator, sink: NoticeSink, job: *Job, state: JobState) void {
    // The worker is the only writer of `output`, and it is done writing.
    const text = noticeText(alloc, viewOf(job, state, job.output.items)) catch |err| return sink.fail(err);
    defer alloc.free(text);
    sink.post(text) catch |err| sink.fail(err);
}

/// The body of a report on a job that ended: the answer of a finished job,
/// or the error line and what the child wrote. Each is cut at `max` bytes on
/// a UTF-8 boundary.
fn writeBody(alloc: Allocator, out: *std.ArrayListUnmanaged(u8), view: JobView, max: usize) !void {
    switch (view.state) {
        .running => {},
        .done => try writeCut(alloc, out, view.id, view.result orelse "", max),
        .err, .canceled => {
            if (view.err_msg) |message| {
                const line = std.mem.trim(u8, firstLine(message), " \t\r");
                try out.print(alloc, "Error: {s}\n\n", .{utf8Prefix(line, error_line_max_bytes)});
            }
            try writeCut(alloc, out, view.id, std.mem.trim(u8, view.output, " \t\r\n"), max);
        },
    }
}

fn writeCut(alloc: Allocator, out: *std.ArrayListUnmanaged(u8), id: []const u8, text: []const u8, max: usize) !void {
    if (text.len == 0) return out.appendSlice(alloc, "(no output)");
    const shown = utf8Prefix(text, max);
    try out.appendSlice(alloc, shown);
    if (shown.len == text.len) return;
    try out.print(alloc, "\n\n[Preview: the first {d} of {d} bytes. subagent({{ action: \"status\", id: \"{s}\" }}) returns the whole text.]", .{ shown.len, text.len, id });
}

fn firstLine(text: []const u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, text, '\n') orelse text.len;
    return text[0..end];
}

/// The longest prefix of `text` of at most `max` bytes that does not end
/// inside a UTF-8 sequence.
pub fn utf8Prefix(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var end = max;
    // A continuation byte (10xxxxxx) at the cut belongs to a sequence that
    // starts before it: cut before that sequence's lead byte.
    while (end > 0 and (text[end] & 0xC0) == 0x80) end -= 1;
    return text[0..end];
}

/// How a job runs: `background`, `detached` (a foreground run the user took
/// out of the foreground) or `foreground`.
fn modeWord(job: *const Job) []const u8 {
    if (job.background) return "background";
    if (job.detached.load(.acquire)) return "detached";
    return "foreground";
}

/// One job's line: `subagent-1 · scout · background · completed in 4.1s`.
fn writeJobLine(alloc: Allocator, out: *std.ArrayListUnmanaged(u8), job: *Job) !void {
    const state = job.getState();
    const now = iog.unixMilli();
    // `ended_ms` is written before the terminal state is published.
    const end = if (state.terminal()) job.ended_ms orelse now else now;
    const elapsed = try formatDuration(alloc, @max(0, end - job.started_ms));
    defer alloc.free(elapsed);
    try out.print(alloc, "{s} \u{00B7} {s} \u{00B7} {s} \u{00B7} {s} {s} {s}", .{
        job.id,
        job.agent_id,
        modeWord(job),
        state.noticeWord(),
        if (state.terminal()) "in" else "for",
        elapsed,
    });
}

/// A job's line and the body of its report, cut at `max` bytes, for a job
/// another thread may still read: what the child wrote is copied under its
/// lock.
fn writeJobReport(alloc: Allocator, out: *std.ArrayListUnmanaged(u8), job: *Job, max: usize) !void {
    try writeJobLine(alloc, out, job);
    const state = job.getState();
    if (!state.terminal()) return;
    const output = try job.outputCopy(alloc);
    defer alloc.free(output);
    try out.append(alloc, '\n');
    try writeBody(alloc, out, viewOf(job, state, output), max);
}

/// `{action:"status", id}`: the job's line, its task, and the whole result
/// once it ended; while it runs, where the result will go.
pub fn jobStatusText(alloc: Allocator, run: *Run, job: *Job) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    try writeJobLine(alloc, &out, job);
    const task = firstLine(job.prompt);
    const shown = utf8Prefix(task, 200);
    try out.print(alloc, "\nTask: {s}{s}\n\n", .{ shown, if (shown.len < job.prompt.len) " [...]" else "" });
    const state = job.getState();
    if (state.terminal()) {
        const output = try job.outputCopy(alloc);
        defer alloc.free(output);
        try writeBody(alloc, &out, viewOf(job, state, output), std.math.maxInt(usize));
    } else if (!job.isBackground()) {
        try out.appendSlice(alloc, "It is the foreground run of a subagent call; its answer goes to that call.");
    } else if (run.notifies()) {
        try out.appendSlice(alloc, "It has not ended. When it does, its result arrives in this conversation; do not poll for it.");
    } else {
        try out.print(alloc, "It has not ended. bg_wait({{ id: \"{s}\" }}) waits for it.", .{job.id});
    }
    return out.toOwnedSlice(alloc);
}

/// `{action:"status"}`: one line per job of the run, oldest first.
pub fn runStatusText(alloc: Allocator, run: *Run) ![]u8 {
    const jobs = try run.snapshotJobs(alloc);
    defer alloc.free(jobs);
    if (jobs.len == 0) return alloc.dupe(u8, "No subagent jobs in this session.");
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.print(alloc, "Subagent jobs of this session ({d}):", .{jobs.len});
    for (jobs) |job| {
        try out.appendSlice(alloc, "\n- ");
        try writeJobLine(alloc, &out, job);
    }
    try out.appendSlice(alloc, "\nsubagent({ action: \"status\", id: \"...\" }) returns one job's result.");
    return out.toOwnedSlice(alloc);
}

/// `input.warn?.(violation)` (`rules.js:62`): a warning rule lets the launch go
/// on, and the answer opens with the warning so the model sees what the rule
/// said. `text` is owned by `alloc` and is freed here; the answer is the
/// caller's.
fn ruleWarnedText(alloc: Allocator, run: *Run, text: []u8) ![]u8 {
    errdefer alloc.free(text);
    const verdict = run.takeRuleVerdict() orelse return text;
    defer run.alloc.free(verdict.text);
    if (verdict.blocked) return text;
    const joined = try std.fmt.allocPrint(alloc, "{s}\n{s}", .{ verdict.text, text });
    alloc.free(text);
    return joined;
}

/// The summary of the jobs that finished, the way the package's
/// `summarizeTerminalRuns` writes it: `1 complete`, `1 failed`.
pub fn terminalSummary(alloc: Allocator, jobs: []const *Job) ![]u8 {
    var complete: usize = 0;
    var failed: usize = 0;
    var canceled: usize = 0;
    for (jobs) |job| {
        switch (job.getState()) {
            .done => complete += 1,
            .err => failed += 1,
            .canceled => canceled += 1,
            .running => {},
        }
    }
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    if (complete > 0) try out.print(alloc, "{d} complete", .{complete});
    if (failed > 0) {
        if (out.items.len > 0) try out.appendSlice(alloc, ", ");
        try out.print(alloc, "{d} failed", .{failed});
    }
    if (canceled > 0) {
        if (out.items.len > 0) try out.appendSlice(alloc, ", ");
        try out.print(alloc, "{d} canceled", .{canceled});
    }
    return out.toOwnedSlice(alloc);
}

// ---------------------------------------------------------------------------
// The tool handlers
// ---------------------------------------------------------------------------

/// Validates `toolBudget`, `usageBudget` and `checkpointBeforeDeadlineMs`
/// with the package's rules and stores them in `parsed`. Returns the
/// package's error text (owned by `out`) when one is invalid.
fn applyLimitFields(scratch: Allocator, out: Allocator, args: Value, parsed: *SubagentArgs) !?[]u8 {
    const obj = args.object;
    if (obj.get("toolBudget")) |v| {
        if (v != .null) {
            const r = try budget.validateTool(scratch, v, "toolBudget", 1);
            if (r.err) |m| return try std.fmt.allocPrint(out, "subagent: {s}", .{m});
            parsed.tool_budget = r.budget;
        }
    }
    if (obj.get("usageBudget")) |v| {
        if (v != .null) {
            const r = try budget.validateUsage(scratch, v, "usageBudget");
            if (r.err) |m| return try std.fmt.allocPrint(out, "subagent: {s}", .{m});
            parsed.usage_budget = r.budget;
        }
    }
    if (obj.get("checkpointBeforeDeadlineMs")) |v| {
        if (v != .null) {
            const ms: i64 = switch (v) {
                .integer => |i| i,
                .float => |f| if (std.math.isFinite(f) and @floor(f) == f and @abs(f) < 1e15) @as(i64, @intFromFloat(f)) else 0,
                else => 0,
            };
            if (ms < 1) return try out.dupe(u8, "subagent: checkpointBeforeDeadlineMs must be a positive integer.");
            parsed.checkpoint_ms = ms;
        }
    }
    return null;
}

/// The `subagent` tool: start a child pz agent.
pub fn executeSubagent(ctx: *const plugin.Ctx, args: Value) anyerror!plugin.Outcome {
    const run = ctx.subagents orelse return error.SubagentsUnavailable;
    // `{action:"list"}` and `{action:"status"}` carry no task. An action next
    // to a task stays refused below, as the package's own rule says.
    if (args == .object and args.object.get("action") != null and args.object.get("task") == null) {
        return executeAction(ctx, run, args);
    }
    if (unsupportedSubagentField(args)) |field| {
        return .{
            .text = try std.fmt.allocPrint(ctx.alloc, "subagent: `{s}` is not supported by pz's native subagent tool, which runs one child agent with no workflow, mission or management action.", .{field}),
            .is_err = true,
        };
    }
    var parsed = parseSubagentArgs(args) catch {
        return .{
            .text = try ctx.alloc.dupe(u8, "subagent: `agent` and `task` are required, and `model`, `async` and `timeoutMs` are the other fields pz acts on."),
            .is_err = true,
        };
    };
    var limits_arena = std.heap.ArenaAllocator.init(ctx.alloc);
    defer limits_arena.deinit();
    if (try applyLimitFields(limits_arena.allocator(), ctx.alloc, args, &parsed)) |refusal| {
        return .{ .text = refusal, .is_err = true };
    }
    // The name resolves here, before anything starts: an unknown one leaves no
    // job and no child. The definition's strings live in `resolve_arena`,
    // which outlives the launch (a job copies them).
    var resolve_arena = std.heap.ArenaAllocator.init(ctx.alloc);
    defer resolve_arena.deinit();
    const dirs = run.agent_dirs orelse return .{
        .text = try ctx.alloc.dupe(u8, "subagent: this run has no agent definition directories, so no agent name can be resolved."),
        .is_err = true,
    };
    if (try resolveArgs(resolve_arena.allocator(), dirs, &parsed)) |refusal| {
        return .{ .text = try ctx.alloc.dupe(u8, refusal), .is_err = true };
    }
    if (parsed.background) {
        const job_id = run.spawnBackground(parsed) catch |err| {
            return .{ .text = try launchFailureText(ctx.alloc, run, err, "did not start", parsed.usage_budget), .is_err = true };
        };
        return .{ .text = try ruleWarnedText(ctx.alloc, run, try asyncStartedText(ctx.alloc, parsed.agent, job_id, run.notifies())) };
    }
    const outcome = run.runForeground(parsed, ctx.cancel) catch |err| {
        return .{ .text = try launchFailureText(ctx.alloc, run, err, "did not run", parsed.usage_budget), .is_err = true };
    };
    defer run.alloc.free(outcome.text);
    defer run.alloc.free(outcome.output);
    if (outcome.detached) return .{ .text = try detachedText(ctx.alloc, parsed.agent, outcome.job_id) };
    defer if (outcome.err_msg) |message| run.alloc.free(message);
    defer if (outcome.saved_output_path) |path| run.alloc.free(path);
    defer if (outcome.output_reference) |message| run.alloc.free(message);
    defer if (outcome.output_error) |message| run.alloc.free(message);
    switch (outcome.state) {
        .done => return .{ .text = try ruleWarnedText(ctx.alloc, run, try answerText(ctx.alloc, outcome.text)) },
        .canceled => return .{
            .text = try ctx.alloc.dupe(u8, "subagent: the child agent was stopped before it answered."),
            .is_err = true,
        },
        else => {
            return .{
                .text = try failedRunText(ctx.alloc, outcome.err_msg orelse "the child agent failed", outcome.output),
                .is_err = true,
            };
        },
    }
}

/// One action of the `subagent` tool: the fields it accepts, the call it
/// takes, and its handler.
const Action = struct {
    fields: []const []const u8,
    usage: []const u8,
    handler: *const fn (ctx: *const plugin.Ctx, run: *Run, args: Value) anyerror!plugin.Outcome,
};

/// The actions pz acts on. Every other one is refused by name.
const actions = std.StaticStringMap(Action).initComptime(.{
    .{ "list", Action{ .fields = &.{ "action", "capabilities" }, .usage = "{\"action\":\"list\"} alone", .handler = executeList } },
    .{ "status", Action{ .fields = &.{ "action", "id" }, .usage = "{\"action\":\"status\"} with an optional id", .handler = executeStatus } },
});

/// `{action:...}` without a task: looks the action up and checks its fields.
fn executeAction(ctx: *const plugin.Ctx, run: *Run, args: Value) anyerror!plugin.Outcome {
    const value = args.object.get("action").?;
    const name = if (value == .string) value.string else "";
    const action = actions.get(name) orelse return .{
        .text = try ctx.alloc.dupe(u8, "subagent: pz's native subagent tool has two actions: {\"action\":\"list\"} and {\"action\":\"status\",\"id\":\"subagent-1\"} (id optional)."),
        .is_err = true,
    };
    var it = args.object.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        if (isSupported(action.fields, key)) continue;
        return .{
            .text = try std.fmt.allocPrint(ctx.alloc, "subagent: `{s}` is not accepted with action {s}; pass {s}.", .{ key, name, action.usage }),
            .is_err = true,
        };
    }
    return action.handler(ctx, run, args);
}

/// `{action:"status", id?}`: one job's state and, once it ended, its whole
/// result (`jobStatusText`); without an id, one line per job of the run
/// (`runStatusText`). A one-shot look: it never waits.
fn executeStatus(ctx: *const plugin.Ctx, run: *Run, args: Value) anyerror!plugin.Outcome {
    const id: ?[]const u8 = if (args.object.get("id")) |value| switch (value) {
        .null => null,
        .string => |text| if (text.len == 0) null else text,
        else => return .{
            .text = try ctx.alloc.dupe(u8, "subagent: `id` must be a job id string, e.g. \"subagent-1\"."),
            .is_err = true,
        },
    } else null;
    const job_id = id orelse return .{ .text = try runStatusText(ctx.alloc, run) };
    const job = run.findJob(job_id) orelse return .{
        .text = try std.fmt.allocPrint(ctx.alloc, "subagent: {s} is not a job of this session; {{\"action\":\"status\"}} lists them.", .{job_id}),
        .is_err = true,
    };
    return .{ .text = try jobStatusText(ctx.alloc, run, job) };
}

/// `{action:"list"}`: the agents the run can name. The list is pz's own plain
/// text, since the package's `list` result is not documented in this
/// repository. `capabilities` is accepted and changes nothing.
fn executeList(ctx: *const plugin.Ctx, run: *Run, _: Value) anyerror!plugin.Outcome {
    const dirs = run.agent_dirs orelse return .{
        .text = try ctx.alloc.dupe(u8, "subagent: this run has no agent definition directories, so there is nothing to list."),
        .is_err = true,
    };
    var scratch = std.heap.ArenaAllocator.init(ctx.alloc);
    defer scratch.deinit();
    const found = try agent_defs.discover(scratch.allocator(), dirs.cwd, dirs.agent_dir);
    const text = try agent_defs.listText(scratch.allocator(), found);
    return .{ .text = try ctx.alloc.dupe(u8, text) };
}

/// Why a child did not start: the package's own refusal for a launch the rules
/// block (§6 R-15), a launch past the session's spawn limit or active async
/// capacity, else the error's name.
fn launchFailureText(alloc: Allocator, run: *Run, err: anyerror, what: []const u8, ub: ?budget.UsageBudget) ![]u8 {
    switch (err) {
        // `rules.js:60`: the block's own line, built where the rules live.
        error.LaunchRuleBlocked => {
            if (run.takeRuleVerdict()) |verdict| {
                defer run.alloc.free(verdict.text);
                return alloc.dupe(u8, verdict.text);
            }
            return alloc.dupe(u8, "Launch blocked by subagents.watchdog.rules.");
        },
        error.SpawnLimit => return spawnLimitText(alloc, run.spawnCount(), run.max_spawns orelse 0, 1),
        error.UsageBudgetExhausted => {
            if (ub) |b| if (try run.usageBlock(alloc, b)) |text| return text;
            if (run.launch_gate) |lg| if (try lg.message(alloc)) |text| return text;
            return alloc.dupe(u8, "Usage budget exhausted.");
        },
        error.AsyncCapacity => return asyncCapacityText(alloc, run.activeAsync(), run.max_active_async orelse 0),
        else => return std.fmt.allocPrint(alloc, "subagent: the child agent {s} ({s}).", .{ what, @errorName(err) }),
    }
}

/// The receipt of a run the user detached: the package's text for a detach
/// at the user's request (`subagent-executor.js:3833`). The package names
/// `bg_wait({ nonBlocking: true })` and the `status` action for the way back;
/// pz carries neither, so the receipt names `bg_wait`, which waits for the
/// job.
pub fn detachedText(alloc: Allocator, agent: []const u8, job_id: []const u8) ![]u8 {
    return std.fmt.allocPrint(alloc, "Detached at user request: {s}. The child continues independently. Wait for it with bg_wait({{ id: \"{s}\" }}) to recover the result; do not resume or launch a replacement while it remains detached.", .{ agent, job_id });
}

/// The text of a run that started in the background: the package's
/// `formatAsyncStartedMessage` (`async-execution.js:150-159`), with the
/// headline of its one-child async path (`Async: <agent> [<id>]`).
///
/// `notifies` says whether the run posts the job's completion notice into the
/// conversation (`Run.notifies`). When it does, the guidance is the package's
/// interactive one: return control, the result wakes the parent. When it does
/// not, the receipt names the two ways pz has to collect the result.
pub fn asyncStartedText(alloc: Allocator, agent: []const u8, job_id: []const u8, notifies: bool) ![]u8 {
    if (notifies) return std.fmt.allocPrint(
        alloc,
        "Async: {s} [{s}]\n" ++
            "\n" ++
            "Detached. Return control now: when the child ends, its result arrives in this conversation as a message and wakes you, so do not sleep, poll, or call bg_wait for it.\n" ++
            "One-shot check: subagent({{ action: \"status\", id: \"{s}\" }}).",
        .{ agent, job_id, job_id },
    );
    return std.fmt.allocPrint(
        alloc,
        "Async: {s} [{s}]\n" ++
            "\n" ++
            "Detached. This run does not post the result into the conversation: collect it with bg_wait({{ id: \"{s}\" }}) when you need it. Do not run sleep timers or polling loops.\n" ++
            "One-shot check: subagent({{ action: \"status\", id: \"{s}\" }}).",
        .{ agent, job_id, job_id, job_id },
    );
}

/// The `bg_wait` tool: wait for a background job.
pub fn executeBgWait(ctx: *const plugin.Ctx, args: Value) anyerror!plugin.Outcome {
    const run = ctx.subagents orelse return error.SubagentsUnavailable;
    if (unsupportedBgWaitField(args)) |field| {
        return .{
            .text = try std.fmt.allocPrint(ctx.alloc, "bg_wait: `{s}` is not supported by pz's native bg_wait, which waits for the background jobs of this run.", .{field}),
            .is_err = true,
        };
    }
    const parsed = parseBgWaitArgs(args) catch {
        return .{
            .text = try ctx.alloc.dupe(u8, "bg_wait: `id`, `all` and `timeoutMs` are the fields pz acts on."),
            .is_err = true,
        };
    };
    if (parsed.id) |id| {
        const waited = run.wait(id, parsed.timeout_ms, ctx.cancel) catch |err| switch (err) {
            error.UnknownJob, error.NotBackground => return .{
                .text = try std.fmt.allocPrint(ctx.alloc, "bg_wait: {s} is not a background job of this run ({s}).", .{ id, @errorName(err) }),
                .is_err = true,
            },
            else => return err,
        };
        if (waited.canceled) return .{
            .text = try std.fmt.allocPrint(ctx.alloc, "bg_wait: the wait was cancelled; {s} keeps running. {s}", .{ id, laterText(run) }),
            .is_err = true,
        };
        if (waited.timed_out) return .{
            .text = try std.fmt.allocPrint(ctx.alloc, "Wait window elapsed after {d}ms with 1 async run(s) and 0 provider item(s) still active: {s}. The work keeps going. {s}", .{ parsed.timeout_ms, id, laterText(run) }),
        };
        return .{ .text = try bgWaitJobText(ctx.alloc, waited.job) };
    }
    var all = try run.waitAll(ctx.alloc, parsed.timeout_ms, ctx.cancel);
    defer all.deinit(ctx.alloc);
    return .{ .text = try bgWaitAllText(ctx.alloc, run, all, parsed.timeout_ms), .is_err = all.canceled };
}

/// Where a background job's result goes when a wait ends before the job does.
fn laterText(run: *Run) []const u8 {
    if (run.notifies()) return "Its result arrives in this conversation when it ends; subagent({ action: \"status\", id: \"...\" }) shows a job now.";
    return "Call bg_wait again, or subagent({ action: \"status\", id: \"...\" }) to see a job now.";
}

/// The text of a wait for one job that ended: the package's summary line,
/// then the job's line and its result, cut at `preview_max_bytes`.
fn bgWaitJobText(alloc: Allocator, job: *Job) ![]u8 {
    const elapsed = try formatDuration(alloc, @max(0, (job.ended_ms orelse iog.unixMilli()) - job.started_ms));
    defer alloc.free(elapsed);
    const summary = try terminalSummary(alloc, &.{job});
    defer alloc.free(summary);
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.print(alloc, "Waited {s} for run \"{s}\"; {s}. Outcome: {s}.\n\n", .{
        elapsed,
        job.id,
        if (job.getState() == .err) "attention required" else "done",
        summary,
    });
    try writeJobReport(alloc, &out, job, preview_max_bytes);
    return out.toOwnedSlice(alloc);
}

/// The text of a wait for every background job of the run: the summary line
/// (or why the wait ended early, and which jobs still run), then the line and
/// the result of each job that ended, cut at `preview_max_bytes`.
fn bgWaitAllText(alloc: Allocator, run: *Run, all: WaitAllResult, timeout_ms: i64) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    if (all.canceled or all.timed_out) {
        var ids: std.ArrayListUnmanaged(u8) = .empty;
        defer ids.deinit(alloc);
        for (all.jobs) |job| {
            if (job.getState().terminal()) continue;
            if (ids.items.len > 0) try ids.appendSlice(alloc, ", ");
            try ids.appendSlice(alloc, job.id);
        }
        if (all.canceled) {
            try out.print(alloc, "bg_wait: the wait was cancelled; {d} async run(s) keep running: {s}. {s}", .{ all.jobs.len - all.finished, ids.items, laterText(run) });
        } else {
            try out.print(alloc, "Wait window elapsed after {d}ms with {d} async run(s) and 0 provider item(s) still active: {s}. The work keeps going. {s}", .{ timeout_ms, all.jobs.len - all.finished, ids.items, laterText(run) });
        }
    } else {
        const elapsed = try formatDuration(alloc, @max(0, all.elapsed_ms));
        defer alloc.free(elapsed);
        const summary = try terminalSummary(alloc, all.jobs);
        defer alloc.free(summary);
        try out.print(alloc, "Waited {s} for {d} async run(s); done.", .{ elapsed, all.jobs.len });
        if (summary.len > 0) try out.print(alloc, " Outcome: {s}.", .{summary});
    }
    for (all.jobs) |job| {
        if (!job.getState().terminal()) continue;
        try out.appendSlice(alloc, "\n\n");
        try writeJobReport(alloc, &out, job, preview_max_bytes);
    }
    return out.toOwnedSlice(alloc);
}

/// The `subagent` tool of row P20.
pub const subagent_spec: plugin.Spec = .{
    .name = subagent_name,
    .label = "Subagent",
    .description = subagent_description,
    .schema_json = subagent_schema_json,
    .ext = .{ .package_tool = package_name },
    // Pi's Plan mode calls `setActiveTools(["read","bash","grep","find","ls"])`,
    // which deactivates every extension tool.
    .plan = false,
    // The child agent talks to a provider: `--offline` removes the tool.
    .network = true,
    .handler = executeSubagent,
};

/// The `bg_wait` tool of row P20.
pub const bg_wait_spec: plugin.Spec = .{
    .name = bg_wait_name,
    .label = "Background Wait",
    .description = bg_wait_description,
    .schema_json = bg_wait_schema_json,
    .ext = .{ .package_tool = package_name },
    .plan = false,
    // Waiting for a job opens no connection.
    .network = false,
    .handler = executeBgWait,
};
