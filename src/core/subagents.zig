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
//! * `async` runs the child in the background: the call returns a job id at
//!   once and `bg_wait` collects the answer later.
//! * `timeoutMs` is how long the run may take.
//!
//! The run model:
//!
//! * `subagent` starts a child pz agent over pz's child-agent RPC
//!   (`core/agent.zig`). In the foreground the call waits for the child's
//!   final answer; in the background it returns a job id and the child keeps
//!   running.
//! * `bg_wait` waits for a background job, with a timeout.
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
const agent_stat = @import("agent_stat.zig");
const model_tags = @import("model_tags.zig");
const pi_errors = @import("pi_errors.zig");
const workflow = @import("workflow.zig");
const short_text = @import("short_text.zig");
const worktree = @import("worktree.zig");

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
    \\Run one agent on one task in its own context, and get its answer back.
    \\`agent` is a name from {"action":"list"}: call that first. The agent knows only `task`, so write everything it needs into it.
    \\The call waits for the answer. With async:true it returns a job id at once, and bg_wait collects the answer. Several calls in one reply run at the same time.
    \\With worktree:true the agent works in a new git worktree on a new branch from your HEAD, so agents can change the same files at once. Nothing is merged: the answer names the branch, its commits and files. A worktree without changes is removed.
;

/// The line of the tool in the system prompt.
pub const subagent_prompt_snippet = "Run one agent on one task in its own context";

/// When the model may start agents at all.
pub const subagent_prompt_guidelines = [_][]const u8{
    "Start agents only when the user or the project instructions ask for them.",
};

/// The description of the `bg_wait` tool: the three fields pz acts on.
pub const bg_wait_description =
    \\Wait for background jobs and return their outcome: a `subagent` started with async:true, or a `workflow` started with background:true.
    \\{ id: "subagent-1" } or { id: "workflow-1" } waits for that job; { all: true } waits for every background job of this session. timeoutMs (at most 30 minutes, default 30 minutes) stops the wait; the jobs keep running and the answer says which are still active.
;

/// The parameter schema of `subagent`: the fields pz acts on
/// (`supported_subagent_fields`, plus `action` and `capabilities` for
/// `{action:"list"}`). The property texts are the package's where the field is.
pub const subagent_schema_json =
    \\{"type":"object","properties":{
    \\"agent":{"description":"Agent name from {action:\"list\"}.","type":"string"},
    \\"task":{"description":"The task the child works on; requires agent.","type":"string"},
    \\"action":{"description":"Only \"list\": the agents this session can run. Do not combine with agent or task.","type":"string","enum":["list"]},
    \\"model":{"description":"Leave it out to run on your own model. Otherwise tags from {action:\"list\"}, with \"private\" for personal or secret content, or a provider/id. Suffix :off/minimal/low/medium/high/xhigh/max overrides agent thinking default.","type":"string"},
    \\"async":{"description":"Run in the background (default false). Use bg_wait with the returned id to collect the answer.","type":"boolean"},
    \\"timeoutMs":{"minimum":1,"description":"Run deadline in milliseconds, default and maximum 1800000.","type":"integer"},
    \\"toolBudget":{"type":"object","properties":{"soft":{"type":"integer","minimum":1},"hard":{"type":"integer","minimum":1},"block":{"anyOf":[{"type":"array","minItems":1,"items":{"type":"string","minLength":1}},{"type":"string","enum":["*"]}]}},"required":["hard"],"additionalProperties":false,"description":"soft <= hard; after hard block read/grep/find/ls or '*' for all."},
    \\"usageBudget":{"type":"object","properties":{"tokens":{"type":"object","properties":{"soft":{"type":"number","exclusiveMinimum":0},"hard":{"type":"number","exclusiveMinimum":0}},"required":["hard"],"additionalProperties":false},"costUsd":{"type":"object","properties":{"soft":{"type":"number","exclusiveMinimum":0},"hard":{"type":"number","exclusiveMinimum":0}},"required":["hard"],"additionalProperties":false}},"minProperties":1,"additionalProperties":false,"description":"tokens or costUsd; soft <= hard. Root-only reported usage; blocks launches. Running children are not stopped."},
    \\"checkpointBeforeDeadlineMs":{"minimum":1,"maximum":2147483647,"description":"Async single-agent runs only: the runner requests that the child checkpoint and stop this many ms before the run deadline (best-effort; the deadline kill still applies).","type":"integer"},
    \\"worktree":{"description":"Run the child in a new git worktree and branch created from the parent's HEAD. Nothing is merged. A worktree with changes stays; a clean one is removed. The result names the branch, commits and files.","type":"boolean"}
    \\}}
;

/// The parameter schema of `bg_wait`: `id`, `all` and `timeoutMs`
/// (`supported_bg_wait_fields`).
pub const bg_wait_schema_json =
    \\{"type":"object","properties":{
    \\"id":{"description":"The id that the start returned, e.g. subagent-1 or workflow-1. Omit it to wait for every background job.","type":"string"},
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
    /// The package's `async`: the child runs in the background.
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
    /// Run the child in a new git worktree and branch from the parent's HEAD.
    worktree: bool = false,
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
    /// The line that names the task in a list. Empty takes the task's own
    /// first line.
    title: []const u8 = "",
    /// The tool call that starts the child. Empty for a slash command.
    call_id: []const u8 = "",
    /// The workflow the child is an agent of.
    flow: ?*workflow.Flow = null,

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
pub const supported_subagent_fields = [_][]const u8{ "agent", "task", "model", "async", "timeoutMs", "maxRuntimeMs", "toolBudget", "usageBudget", "checkpointBeforeDeadlineMs", "worktree" };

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
    if (try optBool(args.object, "async")) |background| out.background = background;
    if (try optBool(args.object, "worktree")) |flag| out.worktree = flag;
    const timeout = try optNumber(args.object, "timeoutMs");
    const alias = try optNumber(args.object, "maxRuntimeMs");
    if (timeout != null and alias != null and timeout.? != alias.?) return error.InvalidArgs;
    const named = timeout orelse alias;
    if (named) |value| {
        if (!std.math.isFinite(value) or value < 1 or value > max_run_timeout_ms or @floor(value) != value) return error.InvalidArgs;
        out.timeout_ms = @intFromFloat(value);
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
    if (out.id != null and out.all) return error.InvalidArgs;
    if (try optNumber(args.object, "timeoutMs")) |timeout| {
        if (!std.math.isFinite(timeout) or timeout < 1 or timeout > max_wait_timeout_ms or @floor(timeout) != timeout) return error.InvalidArgs;
        out.timeout_ms = @intFromFloat(timeout);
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
    spawn_fn: *const fn (context: ?*const anyopaque, alloc: Allocator, agent_id: []const u8, policy_hash: []const u8, cwd: ?[]const u8) anyerror!rpc.ChildProc,

    pub fn spawn(self: Spawner, alloc: Allocator, agent_id: []const u8, policy_hash: []const u8, cwd: ?[]const u8) !rpc.ChildProc {
        return self.spawn_fn(self.context, alloc, agent_id, policy_hash, cwd);
    }

    /// The production spawner: pz's own binary in its child-agent mode.
    pub const real: Spawner = .{ .spawn_fn = realSpawn };

    fn realSpawn(_: ?*const anyopaque, alloc: Allocator, agent_id: []const u8, policy_hash: []const u8, cwd: ?[]const u8) !rpc.ChildProc {
        return rpc.ChildProc.spawnAgentIn(alloc, agent_id, policy_hash, cwd);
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

/// What a running child does now, for the live UI only.
pub const Live = struct {
    /// The tool it started last, and the argument that says on what.
    tool: short_text.Short(48) = .{},
    detail: short_text.Short(200) = .{},
    /// Tools started so far.
    tools: u32 = 0,
    /// Tokens of its latest provider request.
    tokens: u64 = 0,
};

/// One child agent: its task, what it said and how it ended.
pub const Job = struct {
    /// The line that names the task in a list.
    title: short_text.Short(160) = .{},
    /// The tool call that started the child, so its chat row can follow it.
    /// Empty for a child a slash command started.
    call_id: []u8 = &.{},
    /// The workflow the child works for. Its answer goes there: `bg_wait`
    /// does not collect it.
    flow: ?*workflow.Flow = null,
    /// Guarded by `output_mu`.
    live: Live = .{},
    /// The id the tool hands out: `subagent-1`, `subagent-2`, ...
    id: []u8,
    /// The agent id the child runs under.
    agent_id: []u8,
    /// The models the child may run on, in order (`model_tags.zig`). They do
    /// not change; `model_at` moves on when one refuses the request.
    models: []?[]u8 = &.{},
    model_at: std.atomic.Value(u32) = .init(0),
    /// The session is private, and so is the child.
    private: bool = false,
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
    /// The child's final answer. Written before the state becomes terminal.
    result: ?[]u8 = null,
    /// Why the job failed, when it failed.
    err_msg: ?[]u8 = null,
    /// Everything the child wrote, in order.
    output: std.ArrayListUnmanaged(u8) = .empty,
    /// A short, replaceable excerpt for the live UI only. Never mix it into
    /// the authoritative result, persisted output, usage or watchdog feed.
    preview: std.ArrayListUnmanaged(u8) = .empty,
    replying: std.atomic.Value(bool) = .init(false),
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
    steer_bytes: usize = 0,
    steer_closed: std.atomic.Value(bool) = .init(false),
    /// The worker thread of a background job. Null for a foreground job: it
    /// ran in the calling thread.
    thread: ?std.Thread = null,

    /// Read only after acquiring a terminal state, like ended_ms and err_msg.
    timed_out: bool = false,
    /// The worktree this job's child runs in, when it was launched with
    /// `worktree: true`. Settled when the child ends.
    wt_child: ?worktree.Child = null,
    wt_settled: ?worktree.Settled = null,
    /// Why settling the worktree did not run, when it did not. The worktree
    /// then stays as the child left it.
    wt_error: ?[]u8 = null,

    pub fn cancellationRequested(self: *Job) bool {
        if (self.stop_requested.load(.acquire)) return true;
        self.fg_mu.lockUncancelable(iog.get());
        defer self.fg_mu.unlock(iog.get());
        if (self.fg_cancel) |source| return source.isCanceled();
        return false;
    }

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
    fn updatePreview(self: *Job, alloc: Allocator, bytes: []const u8) !void {
        var start = bytes.len -| 4096;
        while (start < bytes.len and bytes[start] & 0xc0 == 0x80) start += 1;
        const tail = bytes[start..];
        self.output_mu.lockUncancelable(iog.get());
        defer self.output_mu.unlock(iog.get());
        try self.preview.ensureTotalCapacity(alloc, tail.len);
        self.preview.clearRetainingCapacity();
        self.preview.appendSliceAssumeCapacity(tail);
        self.replying.store(self.preview.items.len != 0, .release);
    }

    /// A started tool ends the text before it: the child works again.
    pub fn updateLive(self: *Job, now: rpc.Activity) void {
        self.output_mu.lockUncancelable(iog.get());
        defer self.output_mu.unlock(iog.get());
        if (now.tools > self.live.tools) {
            self.live.tools = now.tools;
            self.replying.store(false, .release);
        }
        if (now.tool.len != 0) {
            self.live.tool.set(now.tool);
            self.live.detail.set(now.detail);
            // Text of an answer that broke off is over.
            if (std.mem.eql(u8, now.tool, rpc.Activity.retrying)) self.replying.store(false, .release);
        } else if (std.mem.eql(u8, self.live.tool.text(), rpc.Activity.retrying)) {
            // The wait is over, and the child thinks again.
            self.live.tool.set("");
            self.live.detail.set("");
        }
        if (now.tokens != 0) self.live.tokens = now.tokens;
    }

    pub fn liveCopy(self: *Job) Live {
        self.output_mu.lockUncancelable(iog.get());
        defer self.output_mu.unlock(iog.get());
        return self.live;
    }

    fn clearPreview(self: *Job, alloc: Allocator) void {
        self.output_mu.lockUncancelable(iog.get());
        defer self.output_mu.unlock(iog.get());
        self.preview.clearAndFree(alloc);
        self.replying.store(false, .release);
    }

    fn appendOutput(self: *Job, alloc: Allocator, text: []const u8) void {
        self.output_mu.lockUncancelable(iog.get());
        defer self.output_mu.unlock(iog.get());
        self.output.appendSlice(alloc, text) catch {};
    }

    /// Whether the child did nothing yet: no tool, no text, no answer.
    fn untouched(self: *Job) bool {
        self.output_mu.lockUncancelable(iog.get());
        defer self.output_mu.unlock(iog.get());
        return self.live.tools == 0 and self.output.items.len == 0 and self.usage.output == 0;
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

    /// The model the child runs on now. Null when nobody knows it.
    pub fn model(self: *const Job) ?[]const u8 {
        const at = self.model_at.load(.acquire);
        return if (at < self.models.len) self.models[at] else null;
    }

    fn deinit(self: *Job, alloc: Allocator) void {
        if (self.wt_child) |*child| child.deinit(alloc);
        if (self.wt_settled) |*settled| settled.deinit(alloc);
        if (self.wt_error) |text| alloc.free(text);
        alloc.free(self.id);
        alloc.free(self.agent_id);
        for (self.models) |one| if (one) |name| alloc.free(name);
        alloc.free(self.models);
        alloc.free(self.call_id);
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
        self.preview.deinit(alloc);
        self.closeSteering(alloc);
    }

    // Close admission before the child leaves RPC. A review may outlive
    // the channel, and the job stays in the session's history after that.
    fn closeSteering(self: *Job, alloc: Allocator) void {
        self.steer_mu.lockUncancelable(iog.get());
        defer self.steer_mu.unlock(iog.get());
        self.steer_closed.store(true, .release);
        for (self.steer_queue.items) |text| alloc.free(text);
        self.steer_queue.clearAndFree(alloc);
        self.steer_bytes = 0;
    }

    /// Only the foreground owner joins a completed, non-detached job.
    pub fn joinForeground(self: *Job) void {
        if (self.thread) |worker| {
            worker.join();
            self.thread = null;
        }
    }

    fn finishErr(self: *Job, alloc: Allocator, err: anyerror) void {
        self.closeSteering(alloc);
        self.timed_out = err == error.Timeout;
        self.err_msg = std.fmt.allocPrint(alloc, "{s}", .{@errorName(err)}) catch null;
        self.publish(.err);
    }

    /// Publishes the terminal state. Everything the job holds is written
    /// before this, so a reader that sees the state sees the result.
    fn publish(self: *Job, state: JobState) void {
        // Detach must either transfer ownership first or observe a finished job.
        self.fg_mu.lockUncancelable(iog.get());
        defer self.fg_mu.unlock(iog.get());
        self.fg_cancel = null;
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
pub const WaitResult = struct {    job: *Job,
    state: JobState,
    /// True when the job was still running when the time was up.
    timed_out: bool,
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
    job_id: []const u8,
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
/// The slices are the definition's or `scratch`'s, so they live as long as the
/// discovery.
///
/// `tools` and `excludeTools` become the child's `--tools` and
/// `--exclude-tools`, so a read-only agent gets only the tools it names.
///
/// Not applied, because the child cannot: `skills` and the three `inherit*`
/// fields. See `subagent_agents.zig`.
pub fn applyDefinition(scratch: Allocator, args: *SubagentArgs, agent: agent_defs.Agent) Allocator.Error!void {
    const named_model = args.model != null;
    if (!named_model and agent.hasModel()) args.model = agent.model;
    if (agent.body.len != 0) {
        args.system_prompt = try childBody(scratch, agent.body);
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

/// The tool through which an agent of Pi's package asks its parent. pz has none,
/// and the package's definitions tell an agent to use it when it is stuck.
const ask_parent = "contact_supervisor";

/// A definition's body, with a word about the tool it names and pz does not have.
fn childBody(scratch: Allocator, body: []const u8) Allocator.Error![]const u8 {
    if (std.mem.indexOf(u8, body, ask_parent) == null) return body;
    return std.fmt.allocPrint(scratch, "{s}\n\nThere is no `" ++ ask_parent ++ "` tool in this run, and nobody answers questions while you work. Decide what is open yourself, and say in your answer what you decided and what stays open.", .{body});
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
            try applyDefinition(scratch, args, agent);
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
    /// The session's current model as `provider/id`, or empty. Guarded by `mu`.
    own_model: []u8 = &.{},
    /// Keeps the session on private models. Null never does.
    lock: ?*const model_tags.Lock = null,
    /// What the root's own provider calls have used so far; the `usageBudget`
    /// of a call is checked against this plus the children's usage. Null
    /// counts the children alone.
    usage_reader: ?UsageReader = null,
    /// The working directory the run's children start in and the git
    /// repository `worktree: true` forks from.
    workdir: []const u8 = ".",
    /// One git call chain on the repository at a time. Never taken with `mu`
    /// held: git can take long, and the screen takes `mu` for every frame.
    worktree_mu: std.Io.Mutex = .init,
    /// The jobs of this run, in the order they started.
    mu: std.Io.Mutex = .init,
    jobs: std.ArrayListUnmanaged(*Job) = .empty,
    next_id: u64 = 1,
    /// The workflows of this run, in the order they started. Guarded by `mu`,
    /// like `jobs`; a flow lives until the run ends.
    flows: std.ArrayListUnmanaged(*workflow.Flow) = .empty,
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

    pub fn init(alloc: Allocator, spawner: Spawner, policy_hash: []const u8) Run {
        return .{
            .alloc = alloc,
            .spawner = spawner,
            .policy_hash = policy_hash,
        };
    }

    /// Stops all workers and watchdogs. Job data survives until deinit.
    /// Every child of the run is dead when this returns.
    /// The parent turn must already have joined. Stop all child callbacks
    /// before releasing the registry, session and watchdog bindings they use.
    pub fn stopAndJoin(self: *Run) void {
        // A workflow starts agents: it ends before they do.
        for (self.flows.items) |flow| flow.stop_requested.store(true, .release);
        for (self.flows.items) |flow| {
            if (flow.thread) |thread| {
                thread.join();
                flow.thread = null;
            }
        }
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
        }
    }

    pub fn deinit(self: *Run) void {
        self.stopAndJoin();
        for (self.jobs.items) |job| {
            job.deinit(self.alloc);
            self.alloc.destroy(job);
        }
        self.jobs.deinit(self.alloc);
        for (self.flows.items) |flow| {
            flow.deinit(self.alloc);
            self.alloc.destroy(flow);
        }
        self.flows.deinit(self.alloc);
        if (self.child_watchdog) |seam| if (seam.deinit_fn) |release| release(seam.context);
        self.child_watchdog = null;
        self.alloc.free(self.own_model);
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

    fn dropRuleVerdict(self: *Run) void {
        self.mu.lockUncancelable(iog.get());
        const previous = self.pending_rule;
        self.pending_rule = null;
        self.mu.unlock(iog.get());
        if (previous) |verdict| self.alloc.free(verdict.text);
    }

    /// The jobs of this run, oldest first. The slices are borrowed.
    pub fn jobList(self: *Run) []const *Job {
        if (!@import("builtin").is_test) @compileError("Readers of a live run must use snapshotJobs");
        return self.jobs.items;
    }

    /// §6 R-07: builds the child's watchdog before the child starts
    /// (`register-child.js:74-82`). A null handle leaves the child unwatched,
    /// which is how the settings say a child has no watchdog
    /// (`resolveChildWatchdogConfig`, `child-status.js:6-30`).
    fn startChildWatchdog(self: *Run, job: *Job) void {
        const seam = self.child_watchdog orelse return;
        const handle = seam.start_fn(seam.context, self.alloc, job) catch null;
        job.fg_mu.lockUncancelable(iog.get());
        defer job.fg_mu.unlock(iog.get());
        job.child_watchdog = handle;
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

    /// Adds a workflow to the run, which owns it from here.
    pub fn addFlow(self: *Run, head: workflow.Flow, call_id: []const u8) !*workflow.Flow {
        const flow = try self.alloc.create(workflow.Flow);
        errdefer self.alloc.destroy(flow);
        flow.* = head;
        flow.call_id = try self.alloc.dupe(u8, call_id);
        errdefer self.alloc.free(flow.call_id);
        self.mu.lockUncancelable(iog.get());
        defer self.mu.unlock(iog.get());
        var buf: [24]u8 = undefined;
        flow.id = .from(std.fmt.bufPrint(&buf, "workflow-{d}", .{self.flows.items.len + 1}) catch unreachable);
        try self.flows.append(self.alloc, flow);
        return flow;
    }

    /// The workflows of the run so far. The caller frees the slice.
    pub fn snapshotFlows(self: *Run, alloc: Allocator) Allocator.Error![]*workflow.Flow {
        self.mu.lockUncancelable(iog.get());
        defer self.mu.unlock(iog.get());
        return alloc.dupe(*workflow.Flow, self.flows.items);
    }

    pub fn findFlow(self: *Run, id: []const u8) ?*workflow.Flow {
        self.mu.lockUncancelable(iog.get());
        defer self.mu.unlock(iog.get());
        for (self.flows.items) |flow| if (std.mem.eql(u8, flow.id.text(), id)) return flow;
        return null;
    }

    /// Whether the session may have one more agent in the background now. With
    /// a limit of none it says yes, and the start says why not.
    pub fn hasRoom(self: *Run) bool {
        const max = self.max_active_async orelse return true;
        return max == 0 or self.activeAsync() < max;
    }

    /// Starts an agent of a workflow (`args.flow`).
    pub fn startMember(self: *Run, args: SubagentArgs) !*Job {
        std.debug.assert(args.flow != null);
        const job = try self.newJob(args, true, null);
        try self.startWorker(job);
        return job;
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

    /// Start a foreground child. The initiating caller owns the join until
    /// detach, when Run.deinit takes it over. Interactive callers keep
    /// rendering while the same worker used by runForeground runs.
    pub fn startForeground(self: *Run, args: SubagentArgs, cancel: ?*tools.CancelSrc) !*Job {
        const job = try self.newJob(args, false, cancel);
        try self.startWorker(job);
        return job;
    }

    fn startWorker(self: *Run, job: *Job) !void {
        // A published job whose worker could not start must still settle.
        const ctx = self.alloc.create(WorkerCtx) catch |err| {
            self.settleWorktree(job);
            job.finishErr(self.alloc, err);
            return err;
        };
        self.startChildWatchdog(job);
        errdefer self.alloc.destroy(ctx);
        ctx.* = .{ .run = self, .job = job };
        job.thread = std.Thread.spawn(.{}, workerMain, .{ctx}) catch |err| {
            self.settleWorktree(job);
            job.finishErr(self.alloc, err);
            return err;
        };
    }

    /// Block the tool call until the child answers or is detached.
    pub fn runForeground(self: *Run, args: SubagentArgs, cancel: ?*tools.CancelSrc) !ForegroundResult {
        const job = try self.startForeground(args, cancel);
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
        job.joinForeground();
        const state = job.getState();
        const text = self.alloc.dupe(u8, job.result orelse "") catch return error.OutOfMemory;
        errdefer self.alloc.free(text);
        const output = job.outputCopy(self.alloc) catch return error.OutOfMemory;
        errdefer self.alloc.free(output);
        var err_msg: ?[]u8 = null;
        if (job.err_msg) |message| {
            err_msg = self.alloc.dupe(u8, message) catch return error.OutOfMemory;
        }
        errdefer if (err_msg) |message| self.alloc.free(message);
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
            .job_id = job.id,
        };
    }

    /// Starts the child in the background and returns the job id. The id is
    /// borrowed from the job; the caller copies it when it needs to keep it.
    pub fn spawnBackground(self: *Run, args: SubagentArgs) ![]const u8 {
        const job = try self.newJob(args, true, null);
        try self.startWorker(job);
        return job.id;
    }

    /// Waits for a background job, up to `timeout_ms`.
    pub fn wait(self: *Run, job_id: []const u8, timeout_ms: i64) !WaitResult {
        return self.waitControlled(job_id, timeout_ms, null);
    }

    fn waitControlled(self: *Run, job_id: []const u8, timeout_ms: i64, cancel: ?*tools.CancelSrc) !WaitResult {
        const job = self.findJob(job_id) orelse return error.UnknownJob;
        if (!job.isBackground()) return error.NotBackground;
        const deadline = iog.unixMilli() + timeout_ms;
        while (true) {
            const state = job.getState();
            if (state.terminal()) return .{ .job = job, .state = state, .timed_out = false };
            if (cancel) |source| if (source.isCanceled()) return error.Canceled;
            if (iog.unixMilli() >= deadline) return .{ .job = job, .state = state, .timed_out = true };
            iog.sleepNs(wait_poll_ns) catch {};
        }
    }

    /// Waits for every background job of the run, up to `timeout_ms`.
    ///
    /// The outcome is the list of the jobs that were waited for, the ones
    /// that finished and the ones that are still running.
    pub fn waitAll(self: *Run, timeout_ms: i64) !WaitAllResult {
        return self.waitAllControlled(timeout_ms, null);
    }

    fn waitAllControlled(self: *Run, timeout_ms: i64, cancel: ?*tools.CancelSrc) !WaitAllResult {
        const started = iog.unixMilli();
        const deadline = started + timeout_ms;
        var waited: std.ArrayListUnmanaged(*Job) = .empty;
        errdefer waited.deinit(self.alloc);
        {
            self.mu.lockUncancelable(iog.get());
            defer self.mu.unlock(iog.get());
            for (self.jobs.items) |job| {
                if (job.isBackground() and job.flow == null) try waited.append(self.alloc, job);
            }
        }
        while (true) {
            var running = false;
            for (waited.items) |job| {
                if (!job.getState().terminal()) running = true;
            }
            if (!running) break;
            if (cancel) |source| if (source.isCanceled()) return error.Canceled;
            if (iog.unixMilli() >= deadline) break;
            iog.sleepNs(wait_poll_ns) catch {};
        }
        var finished: usize = 0;
        for (waited.items) |job| {
            if (job.getState().terminal()) finished += 1;
        }
        const timed_out = finished < waited.items.len;
        return .{
            .jobs = try waited.toOwnedSlice(self.alloc),
            .finished = finished,
            .elapsed_ms = iog.unixMilli() - started,
            .timed_out = timed_out,
        };
    }

    /// Hands a message to a running job's child. The child takes the message
    /// into account and keeps working.
    pub fn steer(self: *Run, job_id: []const u8, text: []const u8) !void {
        if (text.len == 0) return error.InvalidArgs;
        const job = self.findJob(job_id) orelse return error.UnknownJob;
        if (job.getState() != .running or job.stop_requested.load(.acquire)) return error.NotRunning;
        if (job.steer_closed.load(.acquire)) return error.Finishing;
        try rpc.checkSteerSize(job.request_id, text);
        job.steer_mu.lock(iog.get()) catch return error.LockFailed;
        defer job.steer_mu.unlock(iog.get());
        if (job.getState() != .running or job.stop_requested.load(.acquire)) return error.NotRunning;
        if (job.steer_closed.load(.acquire)) return error.Finishing;
        if (job.steer_queue.items.len >= 64 or job.steer_bytes + text.len > 8 * 1024 * 1024) return error.SteerQueueFull;
        const copy = try self.alloc.dupe(u8, text);
        errdefer self.alloc.free(copy);
        try job.steer_queue.append(self.alloc, copy);
        job.steer_bytes += copy.len;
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
        self.mu.lockUncancelable(iog.get());
        defer self.mu.unlock(iog.get());
        if (self.max_active_async) |max| {
            if (self.activeAsyncLocked() >= max) return false;
        }
        job.fg_mu.lockUncancelable(iog.get());
        defer job.fg_mu.unlock(iog.get());
        if (!job.isLiveForeground() or job.stop_requested.load(.acquire)) return false;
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

    /// Whether an agent or a workflow works in the background.
    pub fn works(self: *Run) bool {
        self.mu.lockUncancelable(iog.get());
        defer self.mu.unlock(iog.get());
        for (self.flows.items) |flow| if (flow.background and flow.getState().live()) return true;
        return self.activeAsyncLocked() != 0;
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
            if (job.isBackground() and !job.getState().terminal()) used += 1;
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

    /// A worktree made for a job that does not exist yet.
    const Kid = struct { number: u64, child: worktree.Child };

    /// How many names a new worktree tries.
    const max_names = 1000;

    /// Makes the worktree of a `worktree: true` launch. Every session counts
    /// its agents from 1 and a worktree with work stays, so a name that is
    /// taken gets a suffix.
    fn forkWorktree(self: *Run) !Kid {
        self.mu.lockUncancelable(iog.get());
        const number = self.next_id;
        self.next_id += 1;
        self.mu.unlock(iog.get());

        self.worktree_mu.lockUncancelable(iog.get());
        defer self.worktree_mu.unlock(iog.get());
        var host: worktree.Host = worktree.Host.init(self.alloc, worktree.system_runner);
        defer host.deinit();
        var repo = try worktree.openAt(&host, self.workdir);
        defer repo.deinit();
        try worktree.hide(&host, &repo, "subagent-");
        var buf: [64]u8 = undefined;
        for (1..max_names + 1) |n| {
            const name = (if (n == 1)
                std.fmt.bufPrint(&buf, "subagent-{d}", .{number})
            else
                std.fmt.bufPrint(&buf, "subagent-{d}-{d}", .{ number, n })) catch unreachable;
            const child = worktree.fork(&host, &repo, name) catch |err| {
                if (err == error.Exists) continue;
                return err;
            };
            return .{ .number = number, .child = child };
        }
        return error.Exists;
    }

    /// Ends a worktree whose child is gone: a clean one is removed, one with
    /// changes stays. Nothing is merged.
    fn endWorktree(self: *Run, host: *worktree.Host, child: *const worktree.Child) worktree.Error!worktree.Settled {
        self.worktree_mu.lockUncancelable(iog.get());
        defer self.worktree_mu.unlock(iog.get());
        var repo = try worktree.openAt(host, self.workdir);
        defer repo.deinit();
        return worktree.settle(host, &repo, child);
    }

    /// Takes back the worktree of a launch that was refused after all.
    fn dropWorktree(self: *Run, child: *worktree.Child) void {
        defer child.deinit(self.alloc);
        var host: worktree.Host = worktree.Host.init(self.alloc, worktree.system_runner);
        defer host.deinit();
        var settled = self.endWorktree(&host, child) catch return;
        settled.deinit(self.alloc);
    }

    /// Settles a job's worktree. Once per job, after its child is gone and
    /// before its end is published: from then on others read the outcome.
    fn settleWorktree(self: *Run, job: *Job) void {
        const child = if (job.wt_child) |*child| child else return;
        var host: worktree.Host = worktree.Host.init(self.alloc, worktree.system_runner);
        defer host.deinit();
        job.wt_settled = self.endWorktree(&host, child) catch |err| return noteSettleFailure(job, &host, err);
    }

    /// A settle that could not run leaves the worktree in place, which is the
    /// safe side: its branch still holds whatever the child did. The reason
    /// goes into the job, so the result says the worktree was not checked.
    fn noteSettleFailure(job: *Job, host: *worktree.Host, err: worktree.Error) void {
        const why: []const u8 = if (host.last.len != 0) host.last else @errorName(err);
        job.wt_error = host.alloc.dupe(u8, why) catch null;
    }

    /// Whether any agent works now, also one the turn waits for.
    pub fn agentsRun(self: *Run) bool {
        self.mu.lockUncancelable(iog.get());
        defer self.mu.unlock(iog.get());
        for (self.jobs.items) |job| if (!job.getState().terminal()) return true;
        return false;
    }

    /// Agents that still work and were started before the session was private.
    pub fn openAgents(self: *Run) usize {
        self.mu.lockUncancelable(iog.get());
        defer self.mu.unlock(iog.get());
        var count: usize = 0;
        for (self.jobs.items) |job| count += @intFromBool(!job.private and !job.getState().terminal());
        return count;
    }

    /// The model of the session's turns, which agents without another one use.
    pub fn setOwnModel(self: *Run, provider: []const u8, id: []const u8) Allocator.Error!void {
        const next = try std.fmt.allocPrint(self.alloc, "{s}/{s}", .{ provider, id });
        self.mu.lockUncancelable(iog.get());
        defer self.mu.unlock(iog.get());
        self.alloc.free(self.own_model);
        self.own_model = next;
    }

    fn ownModel(self: *Run, a: Allocator) Allocator.Error![]const u8 {
        self.mu.lockUncancelable(iog.get());
        defer self.mu.unlock(iog.get());
        return a.dupe(u8, self.own_model);
    }

    /// What `{action:"list"}` says about models.
    fn modelsText(self: *Run, a: Allocator, dirs: AgentDirs) ![]const u8 {
        const tags = model_tags.read(a, dirs.agent_dir) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return std.fmt.allocPrint(a, "\n\n{s} cannot be read ({s}).", .{ model_tags.file_name, @errorName(err) }),
        };
        return model_tags.describe(a, tags, try self.ownModel(a), self.isLocked());
    }

    fn isLocked(self: *const Run) bool {
        return if (self.lock) |lock| lock.isOn() else false;
    }

    /// The models of an agent that asks for `asked`, before the launch rules.
    pub fn modelsFor(self: *Run, a: Allocator, asked: ?[]const u8) Allocator.Error!model_tags.Choice {
        const tags = model_tags.read(a, if (self.agent_dirs) |dirs| dirs.agent_dir else null) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{ .refused = try std.fmt.allocPrint(a, "{s} cannot be read ({s}).", .{ model_tags.file_name, @errorName(err) }) },
        };
        return model_tags.choose(a, tags, .{ .own = try self.ownModel(a), .model = asked, .locked = self.isLocked() });
    }

    /// The models a new agent runs on: those the tags give and the launch rules
    /// allow. The refusal, or the warning about the first one, is kept for
    /// `takeRuleVerdict`.
    fn chooseModels(self: *Run, a: Allocator, args: SubagentArgs) ![]const ?[]const u8 {
        const list = switch (try self.modelsFor(a, args.model)) {
            .models => |list| list,
            .refused => |why| {
                self.keepVerdict(.{ .blocked = true, .text = try self.alloc.dupe(u8, why) });
                return error.LaunchRuleBlocked;
            },
        };
        self.dropRuleVerdict();
        const rules = self.rules orelse return list;
        var out: std.ArrayListUnmanaged(?[]const u8) = .empty;
        var first: ?RuleVerdict = null;
        for (list) |name| {
            const verdict = (rules.check_fn(rules.context, self.alloc, args.agentId(), name) catch null) orelse {
                if (out.items.len == 0) if (first) |old| {
                    self.alloc.free(old.text);
                    first = null;
                };
                try out.append(a, name);
                continue;
            };
            // A blocked one is left out. Its text is the answer when no other
            // model is there; the warning of a later one is not worth a word.
            const keep = out.items.len == 0 and (first == null or (first.?.blocked and !verdict.blocked));
            if (!verdict.blocked) try out.append(a, name);
            if (keep) {
                if (first) |old| self.alloc.free(old.text);
                first = verdict;
            } else self.alloc.free(verdict.text);
        }
        if (first) |verdict| self.keepVerdict(verdict);
        return if (out.items.len == 0) error.LaunchRuleBlocked else out.toOwnedSlice(a);
    }

    fn keepVerdict(self: *Run, verdict: RuleVerdict) void {
        self.dropRuleVerdict();
        self.mu.lockUncancelable(iog.get());
        defer self.mu.unlock(iog.get());
        self.pending_rule = verdict;
    }

    fn checkRoom(self: *Run, args: SubagentArgs, background: bool) !void {
        self.mu.lockUncancelable(iog.get());
        defer self.mu.unlock(iog.get());
        return self.checkRoomLocked(args, background);
    }

    /// Whether the budgets and limits leave room for one more launch.
    fn checkRoomLocked(self: *Run, args: SubagentArgs, background: bool) !void {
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
    }

    fn newJob(self: *Run, args: SubagentArgs, background: bool, cancel: ?*tools.CancelSrc) !*Job {
        var scratch = std.heap.ArenaAllocator.init(self.alloc);
        defer scratch.deinit();
        var locked = false;
        var kid: ?Kid = null;
        errdefer if (kid) |*made| self.dropWorktree(&made.child);
        const models = while (true) {
            locked = self.isLocked();
            // §6 R-15: the package checks its launch rules before the child
            // starts (`rules.js:55-64`), so the block leaves no job behind.
            const list = try self.chooseModels(scratch.allocator(), args);
            if (self.gate) |gate| {
                if (!gate.allows(args.agentId())) return error.PolicyDenied;
            }
            if (self.launch_gate) |lg| {
                if (lg.message(self.alloc) catch return error.OutOfMemory) |text| {
                    self.alloc.free(text);
                    return error.UsageBudgetExhausted;
                }
            }
            // A launch that nothing refused so far gets its worktree here,
            // outside the lock. Git takes its time, so every check runs again.
            if (args.worktree and kid == null) {
                try self.checkRoom(args, background);
                kid = try self.forkWorktree();
                continue;
            }
            // The id and the job list are the run's: one lock for both, so two
            // jobs never share an id.
            self.mu.lock(iog.get()) catch return error.LockFailed;
            // `/private` came in between: choose again. From here on it counts
            // this agent among those that already work (`openAgents`).
            if (self.isLocked() == locked) break list;
            self.mu.unlock(iog.get());
        };
        defer self.mu.unlock(iog.get());
        try self.checkRoomLocked(args, background);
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
            .flow = args.flow,
            .fg_cancel = cancel,
            .started_ms = iog.unixMilli(),
        };
        // From here the job owns its slices: a failure frees them.
        errdefer job.deinit(self.alloc);
        job.id = try std.fmt.allocPrint(self.alloc, "subagent-{d}", .{if (kid) |made| made.number else self.next_id});
        if (kid == null) self.next_id += 1;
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
        job.title.set(short_text.title(if (args.title.len != 0) args.title else args.task));
        job.call_id = try self.alloc.dupe(u8, args.call_id);
        job.prompt = try self.alloc.dupe(u8, args.task);
        job.request_id = try self.alloc.dupe(u8, "subagent-0");
        job.private = locked;
        job.models = try self.alloc.alloc(?[]u8, models.len);
        for (job.models) |*slot| slot.* = null;
        for (job.models, models) |*slot, name| if (name) |text| {
            slot.* = try self.alloc.dupe(u8, text);
        };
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
        try self.jobs.ensureUnusedCapacity(self.alloc, 1);
        // Nothing fails from here on, so the worktree is the job's.
        if (kid) |made| job.wt_child = made.child;
        self.jobs.appendAssumeCapacity(job);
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
    /// The caller frees the slice with Run.alloc. Each Job remains borrowed.
    jobs: []const *Job,
    /// How many of them finished.
    finished: usize,
    /// How long the wait took (ms).
    elapsed_ms: i64,
    /// True when the time was up before every job finished.
    timed_out: bool,
};

/// How often a wait checks whether the job is done (ns).
const wait_poll_ns: u64 = 5 * std.time.ns_per_ms;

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
    /// The messages this child got, the one it is getting now last. They are
    /// kept for the child on the next model.
    sent: std.ArrayListUnmanaged([]u8) = .empty,
    control: rpc.RunControl = .{ .vt = &Bind.vt },

    const Bind = rpc.RunControl.Bind(Control, isCanceled, takeSteer);

    fn isCanceled(self: *Control) bool {
        return self.job.cancellationRequested();
    }

    fn takeSteer(self: *Control) ?[]const u8 {
        self.job.steer_mu.lockUncancelable(iog.get());
        defer self.job.steer_mu.unlock(iog.get());
        if (self.job.steer_queue.items.len == 0) return null;
        // Without the room to keep it, it stays in the queue for the next poll.
        self.sent.ensureUnusedCapacity(self.run.alloc, 1) catch return null;
        const text = self.job.steer_queue.orderedRemove(0);
        self.job.steer_bytes -= text.len;
        self.sent.appendAssumeCapacity(text);
        return text;
    }

    /// Puts what this child got back, before what still waits. False without
    /// the memory for it: then the job ends here and nothing is lost unseen.
    fn sendAgain(self: *Control) bool {
        self.job.steer_mu.lockUncancelable(iog.get());
        defer self.job.steer_mu.unlock(iog.get());
        self.job.steer_queue.insertSlice(self.run.alloc, 0, self.sent.items) catch return false;
        for (self.sent.items) |text| self.job.steer_bytes += text.len;
        self.sent.clearRetainingCapacity();
        return true;
    }

    fn freeSent(self: *Control) void {
        for (self.sent.items) |text| self.run.alloc.free(text);
        self.sent.clearAndFree(self.run.alloc);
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
    while (drive(ctx.run, ctx.job, &control) == .next_model) {}
}

/// Whether the agent's run is over, or starts again on the next model.
const Drive = enum { over, next_model };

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
        .model = job.model(),
        .private = job.private,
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
        .activity = true,
    };
}

/// Runs the child to completion and records what it said in the job.
///
/// The child is killed when this returns: `ChildProc.deinit` closes the pipes,
/// kills the process group (on Windows the job object kills the tree) and
/// waits for it. That is the cleanup on cancel, on stop and on exit.
///
/// A model that refuses the request hands the job to the next one with the same
/// tags. Nothing was done by then: the refusal is the answer to a first request.
fn drive(run: *Run, job: *Job, control: *Control) Drive {
    if (control.isCanceled()) {
        control.freeSent();
        job.closeSteering(run.alloc);
        run.settleWorktree(job);
        job.publish(.canceled);
        return .over;
    }
    const deadline = job.started_ms +| job.timeout_ms;
    if (iog.unixMilli() >= deadline) {
        control.freeSent();
        run.settleWorktree(job);
        job.finishErr(run.alloc, error.Timeout);
        return .over;
    }
    var child = run.spawner.spawn(run.alloc, job.agent_id, run.policy_hash, if (job.wt_child) |c| c.path else null) catch |err| {
        control.freeSent();
        run.settleWorktree(job);
        job.finishErr(run.alloc, err);
        return .over;
    };
    const outcome = attempt(run, job, control, &child, deadline);
    const at = job.model_at.load(.acquire);
    if (outcome.state == .err and at + 1 < job.models.len and !control.isCanceled() and
        pi_errors.refusesRequest(outcome.message) and job.untouched() and
        // The session became private: no further model for one that is not.
        (job.private or !run.isLocked()) and control.sendAgain())
    {
        child.deinit();
        job.model_at.store(at + 1, .release);
        return .next_model;
    }
    settle(run, job, control, &child, outcome, deadline);
    return .over;
}

/// Ends the job with what its child did.
fn settle(run: *Run, job: *Job, control: *Control, child: *rpc.ChildProc, result: Outcome, deadline: i64) void {
    var outcome = result;
    // The answer is copied out of the child's arena, the child is killed, and
    // only then does the job publish its terminal state: a waiter that sees
    // the state knows that the child is gone.
    var text: ?[]u8 = null;
    var message: ?[]u8 = null;
    // The RPC error code can borrow the stub. Classify it before deinit.
    job.timed_out = outcome.state == .err and std.mem.eql(u8, outcome.code, "child_timeout");
    switch (outcome.state) {
        .done => text = run.alloc.dupe(u8, outcome.text) catch |err| blk: {
            outcome = failedOutcome(err);
            message = run.alloc.dupe(u8, "Cannot save the child answer (out of memory).") catch null;
            break :blk null;
        },
        .canceled => {},
        else => message = std.fmt.allocPrint(run.alloc, "{s}: {s}", .{ outcome.code, outcome.message }) catch null,
    }
    job.closeSteering(run.alloc);
    control.freeSent();
    job.clearPreview(run.alloc);
    child.deinit();
    // Before the state is published: a waiter that sees the end also sees
    // whether the worktree stayed or was removed.
    run.settleWorktree(job);
    // §6 R-07: the child is gone, so its own watchdog gets the boundary
    // (`register-child.js:104-114`) before the job publishes its state.
    if ((text != null or (outcome.state == .err and !job.timed_out)) and
        !control.isCanceled() and iog.unixMilli() < deadline)
    {
        run.boundaryChildWatchdog(job);
    }
    if (text) |answer| {
        job.result = answer;
        // The package's output contract runs on a child that finished
        // (`execution.js:1471-1494`): the file the child wrote is read
        // back, or the answer is saved, and the display gets the
        // reference.
        applyOutput(run.alloc, job, answer);
        job.publish(.done);
    } else if (message) |why| {
        job.err_msg = why;
        job.publish(.err);
    } else {
        job.publish(outcome.state);
    }
}

/// One run of the child on the job's current model. The outcome borrows from
/// the child.
fn attempt(run: *Run, job: *Job, control: *Control, child: *rpc.ChildProc, deadline: i64) Outcome {
    _ = child.connectControlled(deadline, &control.control) catch |err|
        return if (err == error.Canceled) .{ .state = .canceled } else failedOutcome(err);

    var sink = ProgressSink{ .job = job, .alloc = run.alloc };
    var ps = rpc.ProgressStream.init(&child.stub, job.agent_id, &sink.cb);
    ps.preview_fn = ProgressSink.preview;
    ps.activity_fn = ProgressSink.activity;

    const res = child.runReqControlledUntil(
        requestFor(run.child_profile, job),
        deadline,
        &ps,
        &control.control,
    ) catch |err| return failedOutcome(err);

    if (res.err) |rpc_err| return .{ .state = .err, .code = rpc_err.code, .message = rpc_err.message };
    const done = res.done orelse return .{ .state = .err, .code = "child_no_result", .message = "the child agent sent no terminal frame" };
    return switch (done.stop) {
        .done => .{ .state = .done, .text = if (res.out) |out| out.text else "" },
        .canceled => .{ .state = .canceled },
        .err => .{ .state = .err, .code = "child_error", .message = "the child agent stopped with an error" },
    };
}

/// Records what the child writes while it works.
const ProgressSink = struct {
    job: *Job,
    alloc: Allocator,
    cb: rpc.ProgressCb = .{ .vt = &Bind.vt },

    const Bind = rpc.ProgressCb.Bind(ProgressSink, push);

    fn preview(cb: *rpc.ProgressCb, bytes: []const u8) anyerror!void {
        const self: *ProgressSink = @fieldParentPtr("cb", cb);
        try self.job.updatePreview(self.alloc, bytes);
    }

    fn activity(cb: *rpc.ProgressCb, now: rpc.Activity) anyerror!void {
        const self: *ProgressSink = @fieldParentPtr("cb", cb);
        self.job.updateLive(now);
    }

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

/// The most commits and files an answer names. `git` has the rest.
const max_report_commits = 50;
const max_report_files = 100;

/// What a `worktree: true` child left behind: the branch, the commits, the
/// files it changed, whether the worktree stayed, and whether the parent had
/// uncommitted files the worktree did not see.
pub fn worktreeReport(alloc: Allocator, job: *const Job) ![]u8 {
    const child = job.wt_child orelse return alloc.dupe(u8, "");
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.print(alloc, "\n\nWorktree: {s} ({s})\nBranch: {s} (from {s})", .{ child.name, child.path, child.branch, child.base });
    if (job.wt_settled) |s| {
        try out.appendSlice(alloc, if (s.kept) "\nWorktree kept: it has changes (nothing was merged)." else "\nWorktree removed: it had no changes.");
        try out.appendSlice(alloc, "\nCommits: ");
        if (s.commits.len == 0) try out.appendSlice(alloc, "none");
        for (s.commits[0..@min(s.commits.len, max_report_commits)], 0..) |c, i|
            try out.print(alloc, "{s}{s} {s}", .{ if (i != 0) "; " else "", c.short, c.subject });
        if (s.commits.len > max_report_commits) try out.print(alloc, " and {d} more", .{s.commits.len - max_report_commits});
        try out.appendSlice(alloc, "\nFiles: ");
        if (s.files.len == 0) try out.appendSlice(alloc, "none");
        for (s.files[0..@min(s.files.len, max_report_files)], 0..) |f, i|
            try out.print(alloc, "{s}{s}", .{ if (i != 0) ", " else "", f });
        if (s.files.len > max_report_files) try out.print(alloc, " and {d} more", .{s.files.len - max_report_files});
    } else {
        const why = job.wt_error orelse "out of memory";
        try out.print(alloc, "\nWorktree outcome: not settled ({s}); the worktree is left as the child made it.", .{why});
    }
    if (child.parent_dirty != 0) {
        try out.print(alloc, "\nParent had {d} uncommitted path(s); those changes are not in the worktree.", .{child.parent_dirty});
    }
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
    // `{action:"list"}` is the one action: it carries no task. An action next
    // to a task stays refused below, as the package's own rule says.
    if (args == .object and args.object.get("action") != null and args.object.get("task") == null) {
        return executeList(ctx, run, args);
    }
    if (unsupportedSubagentField(args)) |field| {
        return .{
            .text = try std.fmt.allocPrint(ctx.alloc, "subagent: `{s}` is not supported: this tool runs one agent on one task. For several agents on one task, use the `workflow` tool.", .{field}),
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
    parsed.call_id = ctx.call_id;
    if (parsed.background) {
        const job_id = run.spawnBackground(parsed) catch |err| {
            return .{ .text = try launchFailureText(ctx.alloc, run, err, "did not start", parsed.usage_budget), .is_err = true };
        };
        const text = try ruleWarnedText(ctx.alloc, run, try asyncStartedText(ctx.alloc, parsed.agent, job_id));
        return described(ctx.alloc, run, job_id, text, false);
    }
    const outcome = run.runForeground(parsed, ctx.cancel) catch |err| {
        return .{ .text = try launchFailureText(ctx.alloc, run, err, "did not run", parsed.usage_budget), .is_err = true };
    };
    defer run.alloc.free(outcome.text);
    defer run.alloc.free(outcome.output);
    if (outcome.detached) return described(ctx.alloc, run, outcome.job_id, try detachedText(ctx.alloc, parsed.agent, outcome.job_id), false);
    defer if (outcome.err_msg) |message| run.alloc.free(message);
    defer if (outcome.saved_output_path) |path| run.alloc.free(path);
    defer if (outcome.output_reference) |message| run.alloc.free(message);
    defer if (outcome.output_error) |message| run.alloc.free(message);
    const job = run.findJob(outcome.job_id) orelse return error.UnknownJob;
    const text = switch (outcome.state) {
        .done => try ruleWarnedText(ctx.alloc, run, try answerText(ctx.alloc, outcome.text)),
        .canceled => try ctx.alloc.dupe(u8, "subagent: the child agent was stopped before it answered."),
        else => try failedRunText(ctx.alloc, outcome.err_msg orelse "the child agent failed", outcome.output),
    };
    return described(ctx.alloc, run, outcome.job_id, try withWorktree(ctx.alloc, job, text), outcome.state != .done);
}

/// A foreground answer with what its worktree holds. Takes `text` over.
fn withWorktree(alloc: Allocator, job: *const Job, text: []u8) ![]u8 {
    if (job.wt_child == null) return text;
    defer alloc.free(text);
    const report = try worktreeReport(alloc, job);
    defer alloc.free(report);
    return std.mem.concat(alloc, u8, &.{ text, report });
}

/// A result about one job: its text, which it takes over, and the record the
/// UI draws the row from.
fn described(alloc: Allocator, run: *Run, job_id: []const u8, text: []u8, is_err: bool) !plugin.Outcome {
    errdefer alloc.free(text);
    const job = run.findJob(job_id) orelse return error.UnknownJob;
    return .{ .text = text, .details_json = try agent_stat.json(alloc, &.{job}, false), .is_err = is_err };
}

/// `{action:"list"}`: the agents the run can name. The only action pz acts on;
/// the list is pz's own plain text, since the package's `list` result is not
/// documented in this repository. `capabilities` is accepted and changes
/// nothing.
fn executeList(ctx: *const plugin.Ctx, run: *Run, args: Value) anyerror!plugin.Outcome {
    const action = args.object.get("action").?;
    if (action != .string or !std.mem.eql(u8, action.string, "list")) {
        return .{
            .text = try ctx.alloc.dupe(u8, "subagent: the only action pz's native subagent tool has is {\"action\":\"list\"}."),
            .is_err = true,
        };
    }
    var it = args.object.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        if (std.mem.eql(u8, key, "action") or std.mem.eql(u8, key, "capabilities")) continue;
        return .{
            .text = try std.fmt.allocPrint(ctx.alloc, "subagent: `{s}` is not accepted with action list; pass {{\"action\":\"list\"}} alone.", .{key}),
            .is_err = true,
        };
    }
    const dirs = run.agent_dirs orelse return .{
        .text = try ctx.alloc.dupe(u8, "subagent: this run has no agent definition directories, so there is nothing to list."),
        .is_err = true,
    };
    var scratch = std.heap.ArenaAllocator.init(ctx.alloc);
    defer scratch.deinit();
    const found = try agent_defs.discover(scratch.allocator(), dirs.cwd, dirs.agent_dir);
    const text = try agent_defs.listText(scratch.allocator(), found);
    return .{ .text = try std.mem.concat(ctx.alloc, u8, &.{ text, try run.modelsText(scratch.allocator(), dirs) }) };
}

/// Why a child did not start: the package's own refusal for a launch the rules
/// block (§6 R-15), a launch past the session's spawn limit or active async
/// capacity, else the error's name.
pub fn launchFailureText(alloc: Allocator, run: *Run, err: anyerror, what: []const u8, ub: ?budget.UsageBudget) ![]u8 {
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
        error.NotAGitRepo => return worktreeRefusal(alloc, "not inside a git repository"),
        error.NoHead => return worktreeRefusal(alloc, "the repository has no commits yet"),
        error.GitMissing => return worktreeRefusal(alloc, "git is not on PATH"),
        error.GitFailed => return worktreeRefusal(alloc, "git could not create the worktree"),
        error.Exists => return worktreeRefusal(alloc, "every name for it is taken"),
        else => return std.fmt.allocPrint(alloc, "subagent: the child agent {s} ({s}).", .{ what, @errorName(err) }),
    }
}

fn worktreeRefusal(alloc: Allocator, why: []const u8) ![]u8 {
    return std.fmt.allocPrint(alloc, "subagent: `worktree: true` was refused: {s}.", .{why});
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
/// `formatAsyncStartedMessage`, with the headline of its one-child async
/// path (`Async: <agent> [<id>]`).
///
/// Give the parent a concrete call supported by the native tool.
pub fn asyncStartedText(alloc: Allocator, agent: []const u8, job_id: []const u8) ![]u8 {
    return std.fmt.allocPrint(
        alloc,
        "Async: {s} [{s}]\n" ++
            "\n" ++
            "The async run is detached. Collect its result with bg_wait({{ id: \"{s}\" }}). " ++
            "Set timeoutMs to limit the wait. A shorter wait leaves the worker running.",
        .{ agent, job_id, job_id },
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
            .text = try ctx.alloc.dupe(u8, "bg_wait: choose one job id or all jobs. timeoutMs must be an integer from 1 to 1800000."),
            .is_err = true,
        };
    };
    const started = iog.unixMilli();
    if (parsed.id) |id| {
        if (run.findFlow(id)) |flow| {
            const over = try workflow.wait(flow, started +| parsed.timeout_ms, ctx.cancel);
            const text = if (over)
                try ctx.alloc.dupe(u8, flow.result)
            else
                try std.fmt.allocPrint(ctx.alloc, "{s} still works. Call bg_wait again for its result.", .{id});
            errdefer ctx.alloc.free(text);
            if (over) flow.collected.store(true, .release);
            return .{ .text = text, .details_json = try workflow.json(ctx.alloc, flow), .is_err = over and flow.getState() != .done };
        }
        const waited = run.waitControlled(id, parsed.timeout_ms, ctx.cancel) catch |err| {
            if (err == error.Canceled) return err;
            return .{
                .text = try std.fmt.allocPrint(ctx.alloc, "bg_wait: {s} is not a job of this run ({s}).", .{ id, @errorName(err) }),
                .is_err = true,
            };
        };
        const text = if (waited.timed_out)
            try std.fmt.allocPrint(ctx.alloc, "Wait window elapsed after {d}ms with 1 async run(s) and 0 provider item(s) still active: {s}. The work keeps going. Call bg_wait again for the result.", .{ parsed.timeout_ms, id })
        else
            try bgWaitJobText(ctx.alloc, waited.job);
        errdefer ctx.alloc.free(text);
        return .{ .text = text, .details_json = try agent_stat.json(ctx.alloc, &.{waited.job}, waited.timed_out) };
    }
    var all = run.waitAllControlled(parsed.timeout_ms, ctx.cancel) catch |err| {
        if (err == error.Canceled) return err;
        return .{
            .text = try std.fmt.allocPrint(ctx.alloc, "bg_wait: the background work of this run could not be waited for ({s}).", .{@errorName(err)}),
            .is_err = true,
        };
    };
    defer run.alloc.free(all.jobs);
    // The workflows that run in the background are jobs to wait for as well.
    var arena = std.heap.ArenaAllocator.init(ctx.alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var flows: std.ArrayListUnmanaged(WaitedFlow) = .empty;
    for (try run.snapshotFlows(a)) |flow| {
        if (!flow.background or flow.collected.load(.acquire)) continue;
        // One answer for the text, the row and the mark: the flow can end between two looks.
        const over = try workflow.wait(flow, started +| parsed.timeout_ms, ctx.cancel);
        if (!over) all.timed_out = true;
        try flows.append(a, .{ .flow = flow, .over = over });
    }
    all.elapsed_ms = iog.unixMilli() - started;
    const text = try bgWaitAllText(ctx.alloc, all, flows.items);
    errdefer ctx.alloc.free(text);
    const stats = try a.alloc(agent_stat.FlowStat, flows.items.len);
    for (stats, flows.items) |*stat, waited| {
        const seen = try workflow.record(a, waited.flow, iog.unixMilli());
        stat.* = .{ .id = seen.id, .name = seen.name, .agents = @intCast(seen.agents.len), .state = if (!waited.over) .running else switch (seen.state) {
            .running => unreachable,
            .done => .done,
            .failed => .failed,
            .stopped => .canceled,
        } };
    }
    const details = try agent_stat.waitJson(ctx.alloc, all.jobs, stats, all.timed_out);
    for (flows.items) |waited| if (waited.over) waited.flow.collected.store(true, .release);
    return .{ .text = text, .details_json = details };
}

// A single wait returns the full result. All-job waits share an answer
// budget so history does not multiply the size of one model tool response.
const all_answer_bytes = 64 * 1024;

fn appendWaitResult(alloc: Allocator, out: *std.ArrayListUnmanaged(u8), job: *Job, limit: usize) !void {
    // Terminal publication releases the immutable result and output metadata.
    const state = job.getState();
    const label = switch (state) {
        .running => "running",
        .canceled => "canceled",
        .err => if (job.timed_out) "timed out" else "failed",
        .done => "complete",
    };
    try out.print(alloc, "\n\n{s} [{s}] {s}", .{ job.agent_id, job.id, label });
    // The worktree outcome is settled before the terminal state is published,
    // so a background result names its branch, commits and files too.
    if (state != .running) {
        const report = worktreeReport(alloc, job) catch null;
        defer if (report) |text| alloc.free(text);
        if (report) |text| if (text.len != 0) try out.appendSlice(alloc, text);
    }
    var formatted: ?[]u8 = null;
    defer if (formatted) |text| alloc.free(text);
    const answer = switch (state) {
        .running, .canceled => return,
        .err => job.err_msg orelse "The child agent failed.",
        .done => blk: {
            const raw = job.result orelse "";
            if (job.output_path == null) break :blk raw;
            formatted = try finalizeOutput(alloc, raw, job.output_path, job.output_mode, job.saved_output_path, job.output_reference, job.output_error);
            break :blk formatted.?;
        },
    };
    try out.append(alloc, '\n');
    if (answer.len == 0) return out.appendSlice(alloc, "(no output)");
    if (answer.len <= limit) return out.appendSlice(alloc, answer);
    var end = limit;
    while (end > 0 and (answer[end] & 0xc0) == 0x80) end -= 1;
    try out.appendSlice(alloc, answer[0..end]);
    try out.print(alloc, "\n[Truncated. Get the full result with bg_wait({{ id: \"{s}\" }}).]", .{job.id});
}

fn bgWaitJobText(alloc: Allocator, job: *Job) ![]u8 {
    const elapsed = try formatDuration(alloc, @intCast(@max(0, (job.ended_ms orelse iog.unixMilli()) - job.started_ms)));
    defer alloc.free(elapsed);
    const summary = try terminalSummary(alloc, &.{job});
    defer alloc.free(summary);
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.print(alloc, "Waited {s} for run \"{s}\". Outcome: {s}.", .{ elapsed, job.id, summary });
    try appendWaitResult(alloc, &out, job, std.math.maxInt(usize));
    return out.toOwnedSlice(alloc);
}

/// A workflow a wait for all looked at, and whether it was over then.
const WaitedFlow = struct { flow: *workflow.Flow, over: bool };

fn bgWaitAllText(alloc: Allocator, all: WaitAllResult, flows: []const WaitedFlow) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    const elapsed = try formatDuration(alloc, @intCast(@max(0, all.elapsed_ms)));
    defer alloc.free(elapsed);
    if (all.timed_out) {
        try out.print(alloc, "Wait window elapsed after {s}. Active jobs keep running. Call bg_wait again for their results.", .{elapsed});
    } else {
        const summary = try terminalSummary(alloc, all.jobs);
        defer alloc.free(summary);
        try out.print(alloc, "Waited {s} for {d} async run(s).", .{ elapsed, all.jobs.len + flows.len });
        if (summary.len != 0) try out.print(alloc, " Outcome: {s}.", .{summary});
    }
    const limit = all_answer_bytes / @max(1, all.jobs.len + flows.len);
    for (all.jobs) |job| try appendWaitResult(alloc, &out, job, limit);
    for (flows) |waited| {
        const flow = waited.flow;
        const said = if (waited.over) flow.result else "It still works.";
        var end = @min(said.len, limit);
        while (end > 0 and end < said.len and (said[end] & 0xc0) == 0x80) end -= 1;
        try out.print(alloc, "\n\n{s}: {s}", .{ flow.id.text(), said[0..end] });
        if (end < said.len) try out.print(alloc, "\n[Truncated. Get the full result with bg_wait({{ id: \"{s}\" }}).]", .{flow.id.text()});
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
    .reads = .list,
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
    .reads = .yes,
    .handler = executeBgWait,
};

test "PZZ fleet closing a worker inbox frees queued and in-flight steering before history teardown" {
    const a = std.testing.allocator;
    var run = Run.init(a, .real, "fixture");
    defer run.deinit();
    var job = Job{
        .id = @constCast("subagent-1"),
        .agent_id = @constCast("scout"),
        .prompt = @constCast("task"),
        .request_id = @constCast("request-1"),
    };
    try run.jobs.append(a, &job);
    defer run.jobs.clearRetainingCapacity();
    defer job.closeSteering(a);
    var control = Control{ .run = &run, .job = &job };
    defer control.freeSent();

    for (0..64) |_| try run.steer(job.id, "short");
    try std.testing.expectError(error.SteerQueueFull, run.steer(job.id, "one more"));
    try std.testing.expectEqualStrings("short", control.takeSteer().?);
    job.closeSteering(a);
    control.freeSent();
    try std.testing.expect(control.sent.items.len == 0);
    try std.testing.expectEqual(@as(usize, 0), job.steer_queue.capacity);
    try std.testing.expectEqual(@as(usize, 0), job.steer_bytes);
    try std.testing.expectEqual(JobState.running, job.getState());
    try std.testing.expectError(error.Finishing, run.steer(job.id, "too late"));
    job.publish(.done);
    try std.testing.expectError(error.NotRunning, run.steer(job.id, "too late"));
}

test "PZZ fleet all-job waits clip text on UTF-8 boundaries and respect file-only answers" {
    const a = std.testing.allocator;
    const large = try a.alloc(u8, all_answer_bytes + 7);
    defer a.free(large);
    @memset(large, 'q');
    @memcpy(large[all_answer_bytes - 1 ..][0..3], "\u{65e5}");
    @memcpy(large[large.len - 4 ..], "tail");
    var job = Job{
        .id = @constCast("subagent-5"),
        .agent_id = @constCast("writer"),
        .prompt = @constCast("task"),
        .request_id = @constCast("request-5"),
        .result = large,
    };
    job.publish(.done);
    var jobs = [_]*Job{&job};
    const clipped = try bgWaitAllText(a, .{ .jobs = &jobs, .finished = 1, .elapsed_ms = 40, .timed_out = false }, &.{});
    defer a.free(clipped);
    try std.testing.expect(std.unicode.utf8ValidateSlice(clipped));
    try std.testing.expect(std.mem.indexOf(u8, clipped, "bg_wait({ id: \"subagent-5\" })") != null);
    try std.testing.expect(std.mem.indexOf(u8, clipped, "tail") == null);
    const complete = try bgWaitJobText(a, &job);
    defer a.free(complete);
    try std.testing.expect(std.mem.endsWith(u8, complete, large));

    job.output_mode = .file_only;
    job.output_path = @constCast("answer.txt");
    job.saved_output_path = @constCast("answer.txt");
    job.output_reference = @constCast("Output saved to answer.txt");
    const saved = try bgWaitJobText(a, &job);
    defer a.free(saved);
    try std.testing.expect(std.mem.indexOf(u8, saved, "answer.txt") != null);
    try std.testing.expect(std.mem.indexOf(u8, saved, "tail") == null);
}
